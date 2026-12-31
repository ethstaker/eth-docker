#!/usr/bin/env bash
# Regression tests for the .env migration in "ethd update".
#
# These guard the ENV_VERSION 53 -> 54 split of COMPOSE_FILE into CORE_FILES plus CUSTOM_FILES.
# Copying COMPOSE_FILE into CORE_FILES when COMPOSE_FILE already refers to CORE_FILES makes that
# variable self-referential, which empties COMPOSE_FILE and loses the client choice.
# They also cover later value migrations, such as the EPBS_BUILD_FACTOR meaning of 100, and the
# move from MEV_BOOST and MEV_RELAYS to EPBS_BUILDERS and EPBS_BUILDER_URLS after Glamsterdam.
# Mainnet gets EPBS_BUILDER_URLS before Glamsterdam, and keeps MEV Boost.
# That move happens for Sepolia below ENV_VERSION 73 and for Hoodi below ENV_VERSION 81.
# Compose file renames are covered too, and each runs once only, so a file the user adds back stays:
# mev-boost.yml and commit-boost-pbs.yml leave Sepolia for a .env from before ENV_VERSION 77 and
# Hoodi for one from before ENV_VERSION 81, and
# grandine-plugin.yml becomes grandine-plugin-cl-only.yml for a .env from before ENV_VERSION 79.
# The stale ethlambda beacon image tag becomes latest for a .env from before ENV_VERSION 80, and
# latest-minimal, which ethlambda v3 no longer has, becomes latest for one from before ENV_VERSION 83.
# TRAEFIK_TAG becomes v3.8 for a .env from before ENV_VERSION 80, so the post-quantum tls.yml loads.
# Pinned Traefik v3.8.0 and v3.8.1 become v3.8 for a .env from before ENV_VERSION 85.
# The default Hoodi checkpoint sync URL changes for a .env from before ENV_VERSION 85.
# Ethrex nodes that start to backfill history get a warning for a .env from before ENV_VERSION 82, on Hoodi 85.
# Lido Obol stacks get lido-obol-vc.yml and a message about Charon v2 for a .env from before ENV_VERSION 84.
#
# Run from the root of an eth-docker checkout. It replaces .env while it runs, and puts the original
# .env and its backups back when it exits. Only run this in CI or in a checkout without a live node.

set -uo pipefail

if [[ ! -f ./ethd || ! -f ./default.env ]]; then
  echo "Run this from the root of an eth-docker checkout"
  exit 1
fi

__pass=0
__fail=0
# shellcheck disable=SC2016
__literal='${CORE_FILES}${CUSTOM_FILES:+:${CUSTOM_FILES}}'

set_in_env() {  # set_in_env <variable> <value>, appends when the variable is not there yet
  local name="$1"
  local value="$2"
  local line
  local found=0

  : > .env.new
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" = "${name}="* ]]; then
      printf '%s=%s\n' "${name}" "${value}" >> .env.new
      found=1
    else
      printf '%s\n' "${line}" >> .env.new
    fi
  done < .env
  if [[ "${found}" -eq 0 ]]; then
    printf '%s=%s\n' "${name}" "${value}" >> .env.new
  fi
  mv .env.new .env
}

del_from_env() {  # del_from_env <variable>, also drops the continuation lines of a multi-line quoted value
  awk -v var="$1" '
    skip { if ($0 ~ /"$/) { skip = 0 } next }
    index($0, var "=") == 1 {
      value = substr($0, length(var) + 2)
      if (value ~ /^"/ && (value == "\"" || value !~ /"$/)) { skip = 1 }
      next
    }
    { print }
  ' .env > .env.new
  mv .env.new .env
}

get_value() {
  grep -m1 "^$1=" .env | cut -d= -f2-
}

get_raw_value() {  # get_raw_value <variable>, prints the value as written, with the quotes and newlines of a multi-line value
  awk -v var="$1" '
    inside { out = out "\n" $0; if ($0 ~ /"$/) { print out; exit } next }
    index($0, var "=") == 1 {
      out = substr($0, length(var) + 2)
      if (out ~ /^"/ && (out == "\"" || out !~ /"$/)) { inside = 1; next }
      print out
      exit
    }
  ' .env
}

check_equals() {  # check_equals <description> <expected> <actual>
  if [[ "$2" = "$3" ]]; then
    echo "  PASS  $1"
    __pass=$((__pass + 1))
  else
    echo "  FAIL  $1"
    echo "        expected: [$2]"
    echo "        actual:   [$3]"
    __fail=$((__fail + 1))
  fi
}

check_output() {  # check_output <description> <needle> <haystack>
  if grep -qF -- "$2" <<< "$3"; then
    echo "  PASS  $1"
    __pass=$((__pass + 1))
  else
    echo "  FAIL  $1 - output did not contain \"$2\""
    __fail=$((__fail + 1))
  fi
}

check_no_output() {  # check_no_output <description> <needle> <haystack>
  if grep -qF -- "$2" <<< "$3"; then
    echo "  FAIL  $1 - output contained \"$2\""
    __fail=$((__fail + 1))
  else
    echo "  PASS  $1"
    __pass=$((__pass + 1))
  fi
}

restore_env() {
  rm -f .env .env.new .env.source .env.partial .env.tmp .env.bak.*
  find "${__saved}" -mindepth 1 -maxdepth 1 -exec mv {} . \;
  rmdir "${__saved}"
}

# The tests need to start without backups, as ethd repairs .env from the most recent one
__saved=$(mktemp -d .env.saved.XXXXXX) || exit 1
for __file in .env .env.new .env.source .env.partial .env.tmp .env.bak.*; do
  if [[ -e "${__file}" ]]; then
    mv "${__file}" "${__saved}/" || { echo "Could not move ${__file} aside. Files already moved are in ${__saved}"; exit 1; }
  fi
done
trap restore_env EXIT  # Only now, as it deletes any .env and backups that were not moved

fresh_env() {
  rm -f .env .env.new .env.source .env.partial .env.tmp .env.bak.*
  cp default.env .env
}

make_pre_54() {  # a .env from before ENV_VERSION 54 had neither, COMPOSE_FILE held the yml files
  del_from_env CORE_FILES
  del_from_env CUSTOM_FILES
}

run_update() {  # ETHDSECUNDO skips the git and screen handling, leaving the migration itself
  ETHDSECUNDO=1 ./ethd update --debug --non-interactive "$@" 2>&1
}

sepolia_mev_env() {  # sepolia_mev_env <env_version>, a Sepolia .env that used MEV Boost before ePBS
  fresh_env
  set_in_env ENV_VERSION "$1"
  set_in_env NETWORK sepolia
  set_in_env MEV_BOOST true
  set_in_env EPBS_BUILDERS false
  set_in_env EPBS_BUILDER_URLS ""
}

set_relays() {  # set_relays <value>, replaces the multi-line default MEV_RELAYS
  del_from_env MEV_RELAYS
  set_in_env MEV_RELAYS "$1"
}

echo "== A pre-54 .env is still split into CORE_FILES and COMPOSE_FILE =="
fresh_env
set_in_env ENV_VERSION 42
set_in_env COMPOSE_FILE teku.yml:besu.yml
make_pre_54
output=$(run_update)
check_equals "CORE_FILES taken from the old COMPOSE_FILE" "teku.yml:besu.yml" "$(get_value CORE_FILES)"
check_equals "COMPOSE_FILE combines the two" "${__literal}" "$(get_value COMPOSE_FILE)"

echo "== A stale ENV_VERSION does not clobber a current CORE_FILES =="
fresh_env
set_in_env ENV_VERSION 42
set_in_env CORE_FILES lighthouse.yml:nethermind.yml
output=$(run_update)
check_equals "CORE_FILES is left alone" "lighthouse.yml:nethermind.yml" "$(get_value CORE_FILES)"
check_equals "COMPOSE_FILE combines the two" "${__literal}" "$(get_value COMPOSE_FILE)"
check_output "it says ethd did not write this .env" "does not create that combination" "${output}"
check_output "it points at staging tooling" "such as Ansible" "${output}"

echo "== A missing ENV_VERSION is detected instead of read as 0 =="
fresh_env
set_in_env CORE_FILES lighthouse.yml:nethermind.yml
del_from_env ENV_VERSION
output=$(run_update)
check_equals "CORE_FILES is left alone" "lighthouse.yml:nethermind.yml" "$(get_value CORE_FILES)"
check_output "it warns about ENV_VERSION" "no readable ENV_VERSION" "${output}"
check_output "it works the version out from CORE_FILES" "Assuming version 54" "${output}"

echo "== A CORE_FILES corrupted by an earlier update is repaired from a backup =="
fresh_env
set_in_env CORE_FILES lighthouse.yml:nethermind.yml
cp .env .env.bak.1700000000
set_in_env CORE_FILES "${__literal}"
set_in_env ENV_VERSION 69
output=$(run_update)
check_equals "CORE_FILES is recovered" "lighthouse.yml:nethermind.yml" "$(get_value CORE_FILES)"
check_output "it says what it repaired" "Repaired a corrupted CORE_FILES" "${output}"

echo "== A corrupted CORE_FILES with no backup stops the update =="
fresh_env
set_in_env CORE_FILES "${__literal}"
set_in_env ENV_VERSION 69
output=$(run_update)
check_output "it says there is no backup" "no usable backup" "${output}"
check_output "it points at ethd config" "to choose your clients again" "${output}"
check_equals "the .env is rolled back, not half migrated" "${__literal}" "$(get_value CORE_FILES)"

echo "== Version gated migrations that test COMPOSE_FILE still fire for a pre-54 .env =="
fresh_env
set_in_env ENV_VERSION 42
set_in_env COMPOSE_FILE lighthouse.yml:nethermind.yml
set_in_env CL_NODE_TYPE archive
set_in_env EL_EXTRAS ""
make_pre_54
output=$(run_update)
check_equals "CL_NODE_TYPE becomes blob-archive" "blob-archive" "$(get_value CL_NODE_TYPE)"
check_equals "Nethermind gets its log index" "--LogIndex.Enabled true" "$(get_value EL_EXTRAS)"

echo "== EPBS_BUILD_FACTOR 100 meant always before ENV_VERSION 72, and now means maxprofit =="
fresh_env
set_in_env ENV_VERSION 71
set_in_env EPBS_BUILD_FACTOR 100
output=$(run_update)
check_equals "100 becomes always" "always" "$(get_value EPBS_BUILD_FACTOR)"
set_in_env EPBS_BUILD_FACTOR 100
output=$(run_update)
check_equals "a 100 set after the migration stays 100" "100" "$(get_value EPBS_BUILD_FACTOR)"
fresh_env
set_in_env ENV_VERSION 71
set_in_env EPBS_BUILD_FACTOR 90
output=$(run_update)
check_equals "90 stays 90" "90" "$(get_value EPBS_BUILD_FACTOR)"
fresh_env
set_in_env ENV_VERSION 60
del_from_env EPBS_BUILD_FACTOR
set_in_env MEV_BUILD_FACTOR 100
output=$(run_update)
check_equals "an old MEV_BUILD_FACTOR 100 becomes always" "always" "$(get_value EPBS_BUILD_FACTOR)"

# Adjust RIGHT after each network's Glamsterdam hardfork
__titan_relay="https://0xabc@sepolia.titanrelay.xyz"
__titan_urls=$'"\nhttps://sepolia.titanrelay.xyz\n"'

echo "== MEV Boost on Sepolia before ENV_VERSION 73 moves to ePBS builders =="
sepolia_mev_env 72
set_relays "${__titan_relay}"
output=$(run_update)
check_equals "MEV_BOOST is turned off" "false" "$(get_value MEV_BOOST)"
check_equals "MEV_RELAYS is emptied" "" "$(get_raw_value MEV_RELAYS)"
check_equals "EPBS_BUILDERS is turned on" "true" "$(get_value EPBS_BUILDERS)"
check_equals "EPBS_BUILDER_URLS holds the builder matching the relay" "${__titan_urls}" "$(get_raw_value EPBS_BUILDER_URLS)"
check_output "it says MEV Boost was disabled" "Disabled MEV Boost on sepolia" "${output}"
check_output "it says ePBS was enabled" "Enabled ePBS on sepolia" "${output}"
check_output "it says builder URLs were set" "Set ePBS builder URLs on sepolia" "${output}"

echo "== A relay without a matching Sepolia builder falls back to all builders =="
sepolia_mev_env 72
set_relays "https://0xabc@boost-relay-sepolia.flashbots.net"
output=$(run_update)
__urls="$(get_raw_value EPBS_BUILDER_URLS)"
check_output "EPBS_BUILDER_URLS has Titan" "https://sepolia.titanrelay.xyz" "${__urls}"
check_output "EPBS_BUILDER_URLS has NFlaig Dev" "https://builder-sepolia.nflaig.dev" "${__urls}"

echo "== A .env from before ePBS gets EPBS_BUILDERS and EPBS_BUILDER_URLS on Sepolia =="
sepolia_mev_env 60
del_from_env EPBS_BUILDERS
del_from_env EPBS_BUILDER_URLS
set_relays "${__titan_relay}"
output=$(run_update)
check_equals "EPBS_BUILDERS is turned on" "true" "$(get_value EPBS_BUILDERS)"
check_equals "EPBS_BUILDER_URLS holds the builder matching the relay" "${__titan_urls}" "$(get_raw_value EPBS_BUILDER_URLS)"
check_output "it says ePBS was enabled" "Enabled ePBS on sepolia" "${output}"

echo "== Builder URLs the user set are kept =="
sepolia_mev_env 72
set_in_env EPBS_BUILDER_URLS https://example.builder
set_relays "${__titan_relay}"
output=$(run_update)
check_equals "EPBS_BUILDER_URLS is left alone" "https://example.builder" "$(get_raw_value EPBS_BUILDER_URLS)"
check_equals "EPBS_BUILDERS is turned on" "true" "$(get_value EPBS_BUILDERS)"

echo "== Sepolia without MEV Boost keeps ePBS builders off =="
sepolia_mev_env 72
set_in_env MEV_BOOST false
output=$(run_update)
check_equals "EPBS_BUILDERS stays false" "false" "$(get_value EPBS_BUILDERS)"
check_equals "EPBS_BUILDER_URLS stays empty" "" "$(get_raw_value EPBS_BUILDER_URLS)"

# Adjust RIGHT after each network's Glamsterdam hardfork
__hoodi_urls=$'"\nhttps://hoodi.aestus.live,\nhttps://boost-relay-hoodi.flashbots.net,\nhttps://hoodi.titanrelay.xyz,\nhttps://relay-hoodi.ultrasound.money\n"'

echo "== MEV Boost on Hoodi before ENV_VERSION 81 moves to ePBS builders, keeping the URLs set at 74 =="
sepolia_mev_env 80
set_in_env NETWORK hoodi
set_in_env EPBS_BUILDER_URLS https://hoodi.titanrelay.xyz
output=$(run_update)
check_equals "MEV_BOOST is turned off" "false" "$(get_value MEV_BOOST)"
check_equals "MEV_RELAYS is emptied" "" "$(get_raw_value MEV_RELAYS)"
check_equals "EPBS_BUILDERS is turned on" "true" "$(get_value EPBS_BUILDERS)"
check_equals "EPBS_BUILDER_URLS is left alone" "https://hoodi.titanrelay.xyz" "$(get_raw_value EPBS_BUILDER_URLS)"
check_output "it says MEV Boost was disabled" "Disabled MEV Boost on hoodi" "${output}"
check_output "it says ePBS was enabled" "Enabled ePBS on hoodi" "${output}"

echo "== A Hoodi .env from before ENV_VERSION 74 also gets builder URLs =="
sepolia_mev_env 73
set_in_env NETWORK hoodi
output=$(run_update)
check_equals "MEV_BOOST is turned off" "false" "$(get_value MEV_BOOST)"
check_equals "EPBS_BUILDERS is turned on" "true" "$(get_value EPBS_BUILDERS)"
check_equals "EPBS_BUILDER_URLS holds the builders matching the relays" "${__hoodi_urls}" "$(get_raw_value EPBS_BUILDER_URLS)"
check_output "it says builder URLs were set" "Set ePBS builder URLs on hoodi" "${output}"

echo "== Hoodi builder URLs the user set are kept =="
sepolia_mev_env 73
set_in_env NETWORK hoodi
set_in_env EPBS_BUILDER_URLS https://example.builder
output=$(run_update)
check_equals "EPBS_BUILDER_URLS is left alone" "https://example.builder" "$(get_raw_value EPBS_BUILDER_URLS)"

echo "== Hoodi without MEV Boost keeps ePBS builders off =="
sepolia_mev_env 80
set_in_env NETWORK hoodi
set_in_env MEV_BOOST false
output=$(run_update)
check_equals "EPBS_BUILDERS stays false" "false" "$(get_value EPBS_BUILDERS)"
check_equals "EPBS_BUILDER_URLS stays empty" "" "$(get_raw_value EPBS_BUILDER_URLS)"

echo "== A Hoodi .env already at ENV_VERSION 81 is not migrated again =="
sepolia_mev_env 81
set_in_env NETWORK hoodi
output=$(run_update --refresh-targets)  # Runs the migration although ENV_VERSION is current
check_equals "MEV_BOOST stays true" "true" "$(get_value MEV_BOOST)"
check_equals "EPBS_BUILDERS stays false" "false" "$(get_value EPBS_BUILDERS)"
check_equals "EPBS_BUILDER_URLS stays empty" "" "$(get_raw_value EPBS_BUILDER_URLS)"
check_no_output "it does not set builder URLs" "Set ePBS builder URLs" "${output}"

# Adjust RIGHT after each network's Glamsterdam hardfork
__mainnet_relays="https://0xabc@global.titanrelay.xyz,https://0xabc@boost-relay.flashbots.net"
__mainnet_list="https://ethstaker.org/epbs-relay-list"

mainnet_mev_env() {  # mainnet_mev_env <env_version> <relays>
  sepolia_mev_env "$1"
  set_in_env NETWORK mainnet
  set_relays "$2"
}

echo "== MEV Boost on mainnet before ENV_VERSION 85 gets builder URLs and stays on =="
mainnet_mev_env 84 "${__mainnet_relays},https://0xabc@relay-filtered.ultrasound.money"
output=$(run_update)
check_equals "EPBS_BUILDER_URLS holds the builders matching the relays, without unfiltered Ultra Sound" \
  $'"\nhttps://boost-relay.flashbots.net,\nhttps://relay-filtered.ultrasound.money\n"' "$(get_raw_value EPBS_BUILDER_URLS)"
check_equals "MEV_BOOST stays true" "true" "$(get_value MEV_BOOST)"
check_output "MEV_RELAYS is kept" "${__mainnet_relays}" "$(get_raw_value MEV_RELAYS)"
check_output "it links the relay list" "${__mainnet_list}" "${output}"
output=$(run_update --refresh-targets)  # Runs the migration although ENV_VERSION is current
check_no_output "it does not repeat the message at ENV_VERSION 85" "${__mainnet_list}" "${output}"

echo "== A mainnet .env from before ePBS also gets builder URLs =="
mainnet_mev_env 60 "https://0xabc@relay.ultrasound.money"
del_from_env EPBS_BUILDERS
del_from_env EPBS_BUILDER_URLS
output=$(run_update)
check_equals "EPBS_BUILDER_URLS holds the builder matching the relay" \
  $'"\nhttps://relay.ultrasound.money\n"' "$(get_raw_value EPBS_BUILDER_URLS)"
check_equals "MEV_BOOST stays true" "true" "$(get_value MEV_BOOST)"

echo "== Mainnet builder URLs the user set are kept =="
mainnet_mev_env 84 "${__mainnet_relays}"
set_in_env EPBS_BUILDER_URLS https://example.builder
output=$(run_update)
check_equals "EPBS_BUILDER_URLS is left alone" "https://example.builder" "$(get_raw_value EPBS_BUILDER_URLS)"
check_no_output "it does not say URLs were set" "${__mainnet_list}" "${output}"

echo "== Mainnet without MEV Boost gets no builder URLs =="
mainnet_mev_env 84 "${__mainnet_relays}"
set_in_env MEV_BOOST false
output=$(run_update)
check_equals "EPBS_BUILDER_URLS stays empty" "" "$(get_raw_value EPBS_BUILDER_URLS)"

echo "== Lido Obol on mainnet gets no builder URLs, as all operators need the same ones =="
mainnet_mev_env 84 "${__mainnet_relays}"
set_in_env CORE_FILES lighthouse.yml:geth.yml:lido-obol.yml:lido-obol-vc.yml:mev-boost.yml
output=$(run_update)
check_equals "EPBS_BUILDER_URLS stays empty" "" "$(get_raw_value EPBS_BUILDER_URLS)"
check_output "it asks to agree on builder URLs" "Agree on builder URLs" "${output}"

echo "== A Sepolia .env already at ENV_VERSION 73 is not migrated again =="
sepolia_mev_env 73
set_relays "${__titan_relay}"
output=$(run_update)
check_equals "MEV_BOOST stays true" "true" "$(get_value MEV_BOOST)"
check_equals "MEV_RELAYS is kept" "${__titan_relay}" "$(get_raw_value MEV_RELAYS)"
check_equals "EPBS_BUILDERS stays false" "false" "$(get_value EPBS_BUILDERS)"
check_equals "EPBS_BUILDER_URLS stays empty" "" "$(get_raw_value EPBS_BUILDER_URLS)"
check_no_output "it does not set builder URLs" "Set ePBS builder URLs" "${output}"

echo "== A Sepolia .env migrated to ePBS at ENV_VERSION 73 keeps its builder URLs =="
sepolia_mev_env 73
set_in_env MEV_BOOST false
set_relays ""
set_in_env EPBS_BUILDERS true
del_from_env EPBS_BUILDER_URLS
printf 'EPBS_BUILDER_URLS="\nhttps://sepolia.titanrelay.xyz,\nhttps://builder-sepolia.nflaig.dev\n"\n' >> .env
__urls="$(get_raw_value EPBS_BUILDER_URLS)"
output=$(run_update)
check_equals "MEV_BOOST stays false" "false" "$(get_value MEV_BOOST)"
check_equals "EPBS_BUILDERS stays true" "true" "$(get_value EPBS_BUILDERS)"
check_equals "EPBS_BUILDER_URLS is unchanged" "${__urls}" "$(get_raw_value EPBS_BUILDER_URLS)"
check_no_output "it does not set builder URLs" "Set ePBS builder URLs" "${output}"

# Remove after Hegotá
echo "== mev-boost.yml and commit-boost-pbs.yml are dropped on Sepolia before ENV_VERSION 77 =="
fresh_env
set_in_env ENV_VERSION 76
set_in_env NETWORK sepolia
set_in_env CORE_FILES lighthouse.yml:nethermind.yml:mev-boost.yml
set_in_env CUSTOM_FILES commit-boost-pbs.yml:grafana.yml
output=$(run_update)
check_equals "CORE_FILES loses mev-boost.yml" "lighthouse.yml:nethermind.yml" "$(get_value CORE_FILES)"
check_equals "CUSTOM_FILES loses commit-boost-pbs.yml" "grafana.yml" "$(get_value CUSTOM_FILES)"
check_output "it says how to use Commit-Boost with ePBS" "To use it with ePBS" "${output}"

echo "== mev-boost.yml and commit-boost-pbs.yml brought back on Sepolia from ENV_VERSION 77 stay =="
fresh_env
set_in_env ENV_VERSION 77
set_in_env NETWORK sepolia
set_in_env CORE_FILES lighthouse.yml:nethermind.yml:mev-boost.yml
set_in_env CUSTOM_FILES commit-boost-pbs.yml:grafana.yml
output=$(run_update)
check_equals "CORE_FILES keeps mev-boost.yml" "lighthouse.yml:nethermind.yml:mev-boost.yml" "$(get_value CORE_FILES)"
check_equals "CUSTOM_FILES keeps commit-boost-pbs.yml" "commit-boost-pbs.yml:grafana.yml" "$(get_value CUSTOM_FILES)"
check_no_output "it does not repeat the Commit-Boost message" "To use it with ePBS" "${output}"

echo "== mev-boost.yml and commit-boost-pbs.yml are dropped on Hoodi before ENV_VERSION 81 =="
fresh_env
set_in_env ENV_VERSION 80
set_in_env NETWORK hoodi
set_in_env CORE_FILES lighthouse.yml:nethermind.yml:mev-boost.yml
set_in_env CUSTOM_FILES commit-boost-pbs.yml:grafana.yml
output=$(run_update)
check_equals "CORE_FILES loses mev-boost.yml" "lighthouse.yml:nethermind.yml" "$(get_value CORE_FILES)"
check_equals "CUSTOM_FILES loses commit-boost-pbs.yml" "grafana.yml" "$(get_value CUSTOM_FILES)"
check_output "it says how to use Commit-Boost with ePBS" "To use it with ePBS" "${output}"

echo "== mev-boost.yml brought back on Hoodi from ENV_VERSION 81 stays =="
fresh_env
set_in_env NETWORK hoodi
set_in_env CORE_FILES lighthouse.yml:nethermind.yml:mev-boost.yml
output=$(run_update --refresh-targets)  # Runs the migration although ENV_VERSION is current
check_equals "CORE_FILES keeps mev-boost.yml" "lighthouse.yml:nethermind.yml:mev-boost.yml" "$(get_value CORE_FILES)"

echo "== mev-boost.yml is kept on networks before their Glamsterdam =="
fresh_env
set_in_env ENV_VERSION 76
set_in_env NETWORK mainnet
set_in_env CORE_FILES lighthouse.yml:nethermind.yml:mev-boost.yml
output=$(run_update)
check_equals "CORE_FILES keeps mev-boost.yml" "lighthouse.yml:nethermind.yml:mev-boost.yml" "$(get_value CORE_FILES)"

# Remove after Glamsterdam
echo "== grandine-plugin.yml before ENV_VERSION 79 becomes grandine-plugin-cl-only.yml =="
fresh_env
set_in_env ENV_VERSION 78  # 26.11.1 shipped 78 with the old grandine-plugin.yml
set_in_env NETWORK mainnet
set_in_env CORE_FILES grandine-plugin.yml:reth.yml:mev-boost.yml
output=$(run_update)
check_equals "grandine-plugin.yml is renamed" "grandine-plugin-cl-only.yml:reth.yml:mev-boost.yml" "$(get_value CORE_FILES)"
set_in_env CORE_FILES grandine-plugin.yml:reth.yml:mev-boost.yml
output=$(run_update)
check_equals "a grandine-plugin.yml set after the migration stays" "grandine-plugin.yml:reth.yml:mev-boost.yml" "$(get_value CORE_FILES)"

echo "== grandine-plugin.yml at ENV_VERSION 79 is left alone =="
fresh_env
set_in_env ENV_VERSION 79
set_in_env CORE_FILES grandine-plugin.yml:reth.yml
output=$(run_update --refresh-targets)  # Runs the migration although ENV_VERSION is current
check_equals "CORE_FILES keeps grandine-plugin.yml" "grandine-plugin.yml:reth.yml" "$(get_value CORE_FILES)"

echo "== A pre-54 COMPOSE_FILE with grandine-plugin.yml is split and renamed =="
fresh_env
set_in_env ENV_VERSION 42
set_in_env COMPOSE_FILE grandine-plugin.yml:reth.yml
make_pre_54
output=$(run_update)
check_equals "CORE_FILES has grandine-plugin-cl-only.yml" "grandine-plugin-cl-only.yml:reth.yml" "$(get_value CORE_FILES)"

echo "== Sepolia drops mev-boost.yml and renames grandine-plugin.yml in one update =="
fresh_env
set_in_env ENV_VERSION 76
set_in_env NETWORK sepolia
set_in_env CORE_FILES grandine-plugin.yml:reth.yml:mev-boost.yml
output=$(run_update)
check_equals "both changes are applied" "grandine-plugin-cl-only.yml:reth.yml" "$(get_value CORE_FILES)"

# Remove after Glamsterdam
echo "== ETHLAMBDA_DOCKER_TAG beacon before ENV_VERSION 80 becomes latest =="
fresh_env
set_in_env ENV_VERSION 79
set_in_env ETHLAMBDA_DOCKER_TAG beacon
output=$(run_update)
check_equals "beacon becomes latest" "latest" "$(get_value ETHLAMBDA_DOCKER_TAG)"
check_output "it says so" "Changed ETHLAMBDA_DOCKER_TAG from beacon to latest" "${output}"

echo "== Other ETHLAMBDA_DOCKER_TAG values before ENV_VERSION 80 stay =="
fresh_env
set_in_env ENV_VERSION 79
set_in_env ETHLAMBDA_DOCKER_TAG 2.0.0
output=$(run_update)
check_equals "a pinned tag stays" "2.0.0" "$(get_value ETHLAMBDA_DOCKER_TAG)"

echo "== ETHLAMBDA_DOCKER_TAG beacon at ENV_VERSION 80 is left alone =="
fresh_env
set_in_env ETHLAMBDA_DOCKER_TAG beacon
output=$(run_update)
check_equals "beacon set after the migration stays" "beacon" "$(get_value ETHLAMBDA_DOCKER_TAG)"

# Remove after Hegotá
echo "== ETHLAMBDA_DOCKER_TAG latest-minimal before ENV_VERSION 83 becomes latest =="
fresh_env
set_in_env ENV_VERSION 82
set_in_env ETHLAMBDA_DOCKER_TAG latest-minimal
output=$(run_update)
check_equals "latest-minimal becomes latest" "latest" "$(get_value ETHLAMBDA_DOCKER_TAG)"
check_output "it says so" "Changed ETHLAMBDA_DOCKER_TAG from latest-minimal to latest" "${output}"

echo "== A pinned minimal ETHLAMBDA_DOCKER_TAG before ENV_VERSION 83 stays =="
fresh_env
set_in_env ENV_VERSION 82
set_in_env ETHLAMBDA_DOCKER_TAG 2.0.1-minimal
output=$(run_update)
check_equals "a pinned minimal tag stays" "2.0.1-minimal" "$(get_value ETHLAMBDA_DOCKER_TAG)"

echo "== TRAEFIK_TAG before ENV_VERSION 80 becomes v3.8, with a warning for Traefik users =="
fresh_env
set_in_env ENV_VERSION 79
set_in_env CORE_FILES traefik-cf.yml:reth.yml
set_in_env TRAEFIK_TAG v3.6
output=$(run_update)
check_equals "v3.6 becomes v3.8" "v3.8" "$(get_value TRAEFIK_TAG)"
check_output "it warns about old clients" "Old clients may no longer" "${output}"

echo "== A pinned v3.8.x TRAEFIK_TAG before ENV_VERSION 80 stays =="
fresh_env
set_in_env ENV_VERSION 79
set_in_env TRAEFIK_TAG v3.8.2
output=$(run_update)
check_equals "v3.8.2 stays" "v3.8.2" "$(get_value TRAEFIK_TAG)"

echo "== A pinned v3.8.1 TRAEFIK_TAG before ENV_VERSION 85 becomes v3.8 =="
fresh_env
set_in_env ENV_VERSION 84
set_in_env TRAEFIK_TAG v3.8.1
output=$(run_update)
check_equals "v3.8.1 is changed" "v3.8" "$(get_value TRAEFIK_TAG)"

echo "== The old default Hoodi CHECKPOINT_SYNC_URL before ENV_VERSION 85 is replaced =="
fresh_env
set_in_env ENV_VERSION 84
set_in_env CHECKPOINT_SYNC_URL https://hoodi.checkpoint.sigp.io
output=$(run_update)
check_equals "the URL is changed" "https://beaconstate-hoodi.chainsafe.io" "$(get_value CHECKPOINT_SYNC_URL)"

echo "== TRAEFIK_TAG at ENV_VERSION 80 is left alone =="
fresh_env
set_in_env TRAEFIK_TAG v3.7
output=$(run_update)
check_equals "v3.7 set after the migration stays" "v3.7" "$(get_value TRAEFIK_TAG)"

# Remove after Hegotá
__ethrex_warning="Ethrex now backfills block history"

echo "== Ethrex with pre-merge-expiry before ENV_VERSION 82 gets a warning about backfill =="
fresh_env
set_in_env ENV_VERSION 81
set_in_env NETWORK mainnet
set_in_env CORE_FILES lighthouse.yml:ethrex.yml
set_in_env EL_NODE_TYPE pre-merge-expiry
output=$(run_update)
check_equals "EL_NODE_TYPE is left alone" "pre-merge-expiry" "$(get_value EL_NODE_TYPE)"
check_output "it warns about backfill" "${__ethrex_warning}" "${output}"
output=$(run_update --refresh-targets)  # Runs the migration although ENV_VERSION is current
check_no_output "it does not repeat the warning at ENV_VERSION 82" "${__ethrex_warning}" "${output}"

echo "== Ethrex with pre-merge-expiry on Hoodi before ENV_VERSION 85 gets a warning about backfill =="
fresh_env
set_in_env ENV_VERSION 84
set_in_env NETWORK hoodi
set_in_env CORE_FILES lighthouse.yml:ethrex.yml
set_in_env EL_NODE_TYPE pre-merge-expiry
output=$(run_update)
check_output "it warns about backfill" "${__ethrex_warning}" "${output}"

echo "== Ethrex with rolling-expiry gets no warning about backfill =="
fresh_env
set_in_env ENV_VERSION 81
set_in_env NETWORK mainnet
set_in_env CORE_FILES lighthouse.yml:ethrex.yml
set_in_env EL_NODE_TYPE rolling-expiry
output=$(run_update)
check_no_output "it does not warn" "${__ethrex_warning}" "${output}"

echo "== Other clients with pre-merge-expiry get no warning about backfill =="
fresh_env
set_in_env ENV_VERSION 81
set_in_env NETWORK mainnet
set_in_env CORE_FILES lighthouse.yml:nethermind.yml
set_in_env EL_NODE_TYPE pre-merge-expiry
output=$(run_update)
check_no_output "it does not warn" "${__ethrex_warning}" "${output}"

# Remove after Hegotá
__obol_message="Every node in your cluster has to run Charon v2"

echo "== Lido Obol before ENV_VERSION 84 gets lido-obol-vc.yml and a message, once =="
fresh_env
set_in_env ENV_VERSION 83
set_in_env CORE_FILES teku-cl-only.yml:lighthouse-vc-only.yml:reth.yml:lido-obol.yml:lido-obol-alloy.yml
output=$(run_update)
check_equals "lido-obol-vc.yml is added" \
  "teku-cl-only.yml:lighthouse-vc-only.yml:reth.yml:lido-obol.yml:lido-obol-vc.yml:lido-obol-alloy.yml" "$(get_value CORE_FILES)"
check_output "it asks to upgrade the cluster" "${__obol_message}" "${output}"
output=$(run_update --refresh-targets)
check_equals "lido-obol-vc.yml is not added twice" \
  "teku-cl-only.yml:lighthouse-vc-only.yml:reth.yml:lido-obol.yml:lido-obol-vc.yml:lido-obol-alloy.yml" "$(get_value CORE_FILES)"
check_no_output "it does not repeat the message" "${__obol_message}" "${output}"

echo "== Lido Obol without a validator client keeps its files =="
fresh_env
set_in_env ENV_VERSION 83
set_in_env CORE_FILES teku-cl-only.yml:reth.yml:lido-obol.yml
mkdir -p .eth/vc-config
echo '{"revision": 1}' > .eth/vc-config/proposer-config.json
__new_lock=0
if [[ ! -e .eth/cluster-lock.json ]]; then
  touch .eth/cluster-lock.json
  __new_lock=1
fi
output=$(run_update)
if [[ "${__new_lock}" -eq 1 ]]; then rm -f .eth/cluster-lock.json; fi
check_equals "Charon can write to obol/vc-config" "obol/vc-config" \
  "$(find obol/vc-config -maxdepth 0 \( -user 1000 -o -group 1000 -perm -g+rwx \))"
check_equals "a proposer config from the DKG moves out of .eth" '{"revision": 1}' "$(cat obol/vc-config/proposer-config.json)"
rm -f obol/vc-config/proposer-config.json
check_equals "CORE_FILES stays" "teku-cl-only.yml:reth.yml:lido-obol.yml" "$(get_value CORE_FILES)"
check_output "it says what to add" "add lido-obol-vc.yml to CUSTOM_FILES" "${output}"

echo
echo "passed: ${__pass}   failed: ${__fail}"
[[ "${__fail}" -eq 0 ]]
