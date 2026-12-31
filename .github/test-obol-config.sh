#!/usr/bin/env bash
# Checks that Charon and every validator client that works with it get the same proposer settings, from .env
# while Charon's proposer config is unsigned, and from that file once it is signed. Needs jq, but not Docker
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

failures=0
tmp=$(mktemp -d)
trap 'rm -rf "${tmp}"' EXIT
export PROPOSER_CONFIG_FILE="${tmp}/proposer-config.json"
export CHARON_PROPOSER_CONFIG_FILE="${PROPOSER_CONFIG_FILE}"
export NETWORK=hoodi MEV_BOOST=false EPBS_BUILDERS=true FEE_RECIPIENT=0xAb CL_NODE=http://charon:3600 CHARON_VC=true
export ENABLE_DIST_ATTESTATION_AGGR=true DEFAULT_GRAFFITI=true DOPPELGANGER=false WEB3SIGNER=false BEACON_STATS_API=""

mkdir "${tmp}/bin"
# shellcheck disable=SC2016  # The stub expands these
printf '#!/usr/bin/env bash\necho "ARGS $*"\nenv | grep ^CHARON_PROPOSER_CONFIG_BUILDER || true\n' >"${tmp}/bin/charon"
chmod +x "${tmp}/bin/charon"

for client in lighthouse lodestar nimbus prysm teku; do
  # What comes before this needs the client's image: file permissions, API tokens and network configuration
  {
    echo 'set -Ee; __network=""; __w3s_url=""; __doppel=""; __att_aggr=""; __graffiti_args=()'
    sed -n '/^__normalize_int() {/,/^}/p; /^__normalize_float() {/,/^}/p' "${client}/docker-entrypoint-vc.sh"
    sed -n '/^# Behind Charon/,$p' "${client}/docker-entrypoint-vc.sh" | sed 's|/usr/local/bin/vc-prop|./obol/vc-prop|'
  } >"${tmp}/${client}.sh"
done

fail() {
  echo "FAIL - $1"
  failures=$(( failures + 1 ))
}

config() {  # config <revision> [builder JSON]
  echo '{"version": "v1.0.0", "revision": '"$1"', "proposer_config": {"0x1": {"fee_recipient": "0xab"}},
    "default_config": {"fee_recipient": "0xab", "gas_limit": "150000000"'"${2:+, \"builder\": $2}"'}, "signatures": []}' >"${PROPOSER_CONFIG_FILE}"
}

# check_charon <name> <kept|gone> <urls> <boost factor> <min bid>, empty when Charon must not get the setting
check_charon() {
  local out
  local name
  local want

  out=$(PATH="${tmp}/bin:${PATH}" ./obol/docker-entrypoint.sh run)
  [[ "${out}" = *"ARGS run"* ]] || fail "$1: Charon did not start"
  if [[ "$2" = "kept" && ! -f "${PROPOSER_CONFIG_FILE}" ]]; then fail "$1: the proposer config was deleted"; fi
  if [[ "$2" = "gone" && -f "${PROPOSER_CONFIG_FILE}" ]]; then fail "$1: the unsigned proposer config was kept"; fi
  for name in BUILDER_URLS BUILDER_BOOST_FACTOR BUILDER_MIN_BID; do
    case "${name}" in
      BUILDER_URLS) want=$3;;
      BUILDER_BOOST_FACTOR) want=$4;;
      BUILDER_MIN_BID) want=$5;;
    esac
    if [[ "$(sed -n "s/^CHARON_PROPOSER_CONFIG_${name}=//p" <<<"${out}")" != "${want}" ]]; then
      fail "$1: Charon ${name} is not \"${want}\""
    fi
  done
  echo "checked - $1: Charon"
}

# check_vcs <name> <urls> <boost factor> <min bid> <gas limit> <max execution payment>
check_vcs() {
  local client
  local args
  local flag
  local flags
  local url

  for client in lighthouse lodestar nimbus prysm teku; do
    if ! args=$(bash "${tmp}/${client}.sh" echo ARGS | grep '^ARGS'); then
      fail "$1: ${client} did not start"
      continue
    fi
    args=" ${args//=/ } "
    case "${client}" in
      lighthouse) flags=("--gas-limit $5" "--builder-max-execution-payment $6");;
      lodestar) flags=("--defaultGasLimit $5" "--builder.maxExecutionPayment $6" "--payloadLocal true");;
      nimbus) flags=("--suggested-gas-limit $5" "--builder-max-execution-payment $6");;
      prysm) flags=("--suggested-gas-limit $5" "--builder-max-execution-payment $6" "--beacon-rest-api-provider http://charon:3600");;
      teku) flags=("--validators-builder-registration-default-gas-limit $5" "--builder-max-execution-payment $6");;
    esac
    if [[ "${client}" = "lodestar" ]]; then
      if [[ "$3" = "0" ]]; then
        flags+=("--builder.selection executionalways")
      else
        flags+=("--builder.selection maxprofit --builder.boostFactor $3")
      fi
      if [[ -n "$4" ]]; then flags+=("--builder.minBid $4"); fi
      if [[ -n "$2" ]]; then flags+=("--builder.urls $2"); fi
      if [[ "$6" != "0" ]]; then flags+=("--allowDangerousTrustedPayments"); fi
    else
      flags+=("--builder-boost-factor $3")
      if [[ -n "$4" ]]; then flags+=("--builder-min-bid $4"); fi
      if [[ -n "$2" && "${client}" = "nimbus" ]]; then
        for url in ${2//,/ }; do flags+=("--payload-builder-url ${url}"); done
      elif [[ -n "$2" ]]; then
        flags+=("--builder-urls $2")
      fi
    fi
    for flag in "${flags[@]}"; do
      [[ "${args}" = *" ${flag} "* ]] || fail "$1: ${client} lacks \"${flag}\" in${args}"
    done
    if [[ -z "$2" && "${args}" =~ (builder-urls|builder\.urls|builder-url) ]]; then fail "$1: ${client} has builder URLs"; fi
  done
  echo "checked - $1: validator clients"
}

# As "ethd config" writes it
multi_line="
https://a.example,
https://b.example,
"
urls=https://a.example,https://b.example
max=18446744073709551615
signed='{"min_bid": "20000000", "builder_boost_factor": "120", "max_execution_payment": "7", "builders": [{"url": "https://s.example"}]}'

export EPBS_BUILDER_URLS="${multi_line}" EPBS_MIN_BID=0.05 EPBS_BUILD_FACTOR=90
check_charon "no file" gone "${urls}" 90 50000000
check_vcs "no file" "${urls}" 90 50000000 200000000 0
config 0
check_vcs "unsigned" "${urls}" 90 50000000 200000000 0
check_charon "unsigned" gone "${urls}" 90 50000000
config 1 "${signed}"
check_charon "signed" kept "${urls}" 90 50000000  # Charon ignores these when the file is signed
check_vcs "signed" https://s.example 120 20000000 150000000 7
config 10 "${signed}"
check_charon "signed, revision 10" kept "${urls}" 90 50000000
config 2
check_vcs "signed without builders" "" 90 50000000 150000000 0
echo '{"revision": ' >"${PROPOSER_CONFIG_FILE}"
check_charon "broken file" kept "${urls}" 90 50000000
check_vcs "broken file" "${urls}" 90 50000000 200000000 0
: >"${PROPOSER_CONFIG_FILE}"
check_charon "empty file" kept "${urls}" 90 50000000
check_vcs "empty file" "${urls}" 90 50000000 200000000 0
rm "${PROPOSER_CONFIG_FILE}"

while read -r factor charon vc; do
  if [[ "${factor}" = "empty" ]]; then factor=""; fi
  if [[ "${charon}" = "default" ]]; then charon=""; fi
  EPBS_BUILD_FACTOR="${factor}"
  check_charon "factor \"${factor}\"" gone "${urls}" "${charon}" 50000000
  check_vcs "factor \"${factor}\"" "${urls}" "${vc}" 50000000 200000000 0
done <<EOF
empty default 100
maxprofit default 100
always ${max} ${max}
0110 110 110
99999999999999999999 ${max} ${max}
EOF
for EPBS_BUILD_FACTOR in 0 local; do
  check_charon "factor \"${EPBS_BUILD_FACTOR}\"" gone "" "" ""
  check_vcs "factor \"${EPBS_BUILD_FACTOR}\"" "" 0 50000000 200000000 0
done

EPBS_BUILD_FACTOR=90 EPBS_BUILDER_URLS=""
check_charon "no URLs" gone "" "" ""
check_vcs "no URLs" "" 90 50000000 200000000 0
EPBS_BUILDER_URLS="${multi_line}" EPBS_MIN_BID=""
check_charon "no minimum bid" gone "${urls}" 90 ""
check_vcs "no minimum bid" "${urls}" 90 "" 200000000 0
EPBS_BUILDERS=false
check_charon "builders off" gone "" "" ""
check_vcs "builders off" "" 0 "" 200000000 0
config 1 "${signed}"
check_vcs "builders off, but signed" https://s.example 120 20000000 150000000 7
EPBS_BUILDERS=true

export VC_EXTRAS="--gas-limit=1 --other"
args=$(bash "${tmp}/lighthouse.sh" echo ARGS | grep '^ARGS')
if [[ "$(grep -o -- '--gas-limit' <<<"${args}" | wc -l)" -ne 1 || "${args}" != *"--other"* ]]; then
  fail "VC_EXTRAS: ${args}"
fi

config 0
out=$(PATH="${tmp}/bin:${PATH}" ./obol/docker-entrypoint.sh alpha proposer edit)
if [[ "${out}" != "ARGS alpha proposer edit" || ! -f "${PROPOSER_CONFIG_FILE}" ]]; then
  fail "Other Charon commands do not pass straight through"
fi

echo
if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} Obol proposer config assertion(s) failed"
  exit 1
fi
echo "All Obol proposer config assertions passed"
