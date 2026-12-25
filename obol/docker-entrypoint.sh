#!/usr/bin/env bash
set -Eeuo pipefail

# Charon 2.x writes the proposer config from CHARON_PROPOSER_CONFIG_* only if it doesn't exist yet. Until all
# operators have signed it, .env is in charge, so have Charon write it again on every start

__proposer_config="${PROPOSER_CONFIG_FILE:-/opt/charon/.charon/vc-config/proposer-config.json}"

__normalize_int() {
  local v=$1
  # Strip leading zeros as text. Arithmetic would overflow on the largest boost factors
  if [[ "${v}" =~ ^0*([0-9]+)$ ]]; then
    v="${BASH_REMATCH[1]}"
  fi
  printf '%s' "${v}"
}

if [[ "${1:-}" != "run" ]]; then
  exec charon "$@"
fi

# Revision 0 is the unsigned one. A signed or unreadable file belongs to the operators
if grep -qsE '"revision":[[:space:]]*0[[:space:]]*(,|$)' "${__proposer_config}"; then
  echo "The proposer config is unsigned, creating it again from .env"
  if ! rm -f "${__proposer_config}"; then
    echo "WARNING: Could not remove ${__proposer_config}. Charon keeps using it, and changes in .env have no effect."
    echo "The user with UID $(id -u) needs write access to .eth/vc-config"
  fi
elif [[ -f "${__proposer_config}" ]]; then
  echo "Found a proposer config that is not unsigned. It overrides the EPBS_ settings in .env"
fi

# Adjust RIGHT after each network's Glamsterdam hardfork
# Same condition as in the validator client entrypoints
builder_urls=""
if [[ "${EPBS_BUILDERS:-}" = "true" || ( "${MEV_BOOST:-}" = "true" && "${NETWORK:-}" =~ ^(mainnet)$ ) ]]; then
  # Compose keeps the newlines of a multi-line EPBS_BUILDER_URLS, and Charon rejects the empty entry of a trailing comma
  builder_urls="${EPBS_BUILDER_URLS:-}"
  builder_urls="${builder_urls//[[:space:]]/}"
  builder_urls="${builder_urls%,}"
fi

build_factor="$(__normalize_int "${EPBS_BUILD_FACTOR:-}")"
if [[ "${build_factor}" =~ ^(0|local)$ && -n "${builder_urls}" ]]; then
  echo "EPBS_BUILD_FACTOR is ${build_factor}, which Charon does not support. Not using EPBS_BUILDER_URLS"
  builder_urls=""
fi

if [[ -n "${builder_urls}" ]]; then
  export CHARON_PROPOSER_CONFIG_BUILDER_URLS="${builder_urls}"
  case "${build_factor}" in
    ""|maxprofit)  # Charon's default, 100
      ;;
    always)
      export CHARON_PROPOSER_CONFIG_BUILDER_BOOST_FACTOR=18446744073709551615
      ;;
    *)
      if [[ "${build_factor}" =~ ^[1-9][0-9]{0,19}$ ]]; then
        # Compare as text, bash arithmetic cannot hold uint64. Equal length makes this a numeric comparison
        # shellcheck disable=SC2071
        if [[ ${#build_factor} -eq 20 && "${build_factor}" > "18446744073709551615" ]]; then
          build_factor=18446744073709551615
        fi
        export CHARON_PROPOSER_CONFIG_BUILDER_BOOST_FACTOR="${build_factor}"
      else
        echo "WARNING: EPBS_BUILD_FACTOR has an invalid value of \"${build_factor}\", ignoring"
      fi
      ;;
  esac
  if [[ "${EPBS_MIN_BID:-}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    CHARON_PROPOSER_CONFIG_BUILDER_MIN_BID=$(awk -v v="${EPBS_MIN_BID}" 'BEGIN{printf "%.0f", v * 1000000000}')
    export CHARON_PROPOSER_CONFIG_BUILDER_MIN_BID
  elif [[ -n "${EPBS_MIN_BID:-}" ]]; then
    echo "WARNING: EPBS_MIN_BID has an invalid value of \"${EPBS_MIN_BID}\", ignoring"
  fi
elif [[ -n "${EPBS_MIN_BID:-}${build_factor}" ]]; then
  # Charon refuses to start when it gets these without builder URLs
  echo "Charon only supports EPBS_MIN_BID and EPBS_BUILD_FACTOR together with builder URLs. Not passing them to Charon"
fi

exec charon "$@"
