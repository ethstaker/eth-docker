#!/usr/bin/env bash
# Sourced by the validator client entrypoints when the validator client runs behind Charon, with the client name as $1.
# Every operator's validator client has to sign the values in Charon's proposer config.
# Unsigned, Charon creates that file from .env, so use .env. Signed, the file overrides .env.
# shortcut: a cluster lock of v1.12 or later seeds an unsigned file, not .env. That needs a lost signed file, and
#   "charon alpha proposer fetch" brings it back. Handle it here if such clusters turn out to exist
# shellcheck disable=SC2034  # The entrypoints use the EPBS_ variables

__pc_file="${PROPOSER_CONFIG_FILE:-/var/lib/charon/vc-config/proposer-config.json}"
__pc_gas_limit=200000000  # Charon's default
__pc_max_payment=0        # Charon's default

# Flags set by the user in VC_EXTRAS win, as some clients refuse to start with a duplicate flag
__pc_add_flag() {
  if [[ " ${VC_EXTRAS:-}" =~ [[:space:]]"$1"([[:space:]=]|$) ]]; then
    echo "WARNING: $1 is set in VC_EXTRAS. It must match all other operators in the cluster"
  else
    VC_EXTRAS="$1${2:+=$2} ${VC_EXTRAS:-}"
  fi
}

if [[ ! -f "${__pc_file}" ]]; then
  __pc_signed=false
elif ! __pc_signed=$(jq -er 'if .default_config then .revision > 0 | tostring else error("no default_config") end' "${__pc_file}"); then
  echo "WARNING: Cannot read Charon's proposer config. Charon ignores it as well, using the EPBS_ settings in .env"
  __pc_signed=false
fi

if [[ "${__pc_signed}" = "true" ]]; then
  echo "Charon's proposer config is signed, it overrides the EPBS_ settings in .env"
  __pc_gas_limit=$(jq -r '.default_config.gas_limit' "${__pc_file}")
  EPBS_BUILDER_URLS=$(jq -r '[.default_config.builder.builders[]?.url] | join(",")' "${__pc_file}")
  if [[ -n "${EPBS_BUILDER_URLS}" ]]; then
    EPBS_BUILDERS=true
    EPBS_BUILD_FACTOR=$(jq -r '.default_config.builder.builder_boost_factor // "100"' "${__pc_file}")
    # The entrypoints expect ETH, the file has gwei
    EPBS_MIN_BID=$(jq -r '.default_config.builder.min_bid // "0"' "${__pc_file}" | awk '{printf "%.9f", $1 / 1000000000}')
    __pc_max_payment=$(jq -r '.default_config.builder.max_execution_payment // "0"' "${__pc_file}")
  fi
  if ! jq -e --arg fee "${FEE_RECIPIENT:-}" \
      'all(.default_config, .proposer_config[]?; (.fee_recipient | ascii_downcase) == ($fee | ascii_downcase))' "${__pc_file}" >/dev/null; then
    echo "WARNING: FEE_RECIPIENT in .env differs from the fee recipient in Charon's proposer config."
    echo "Validators with a different fee recipient cannot take part in block proposals"
  fi
else
  echo "Using the EPBS_ settings in .env with Charon. They must be the same for all operators in the cluster"
  if [[ "${EPBS_BUILD_FACTOR:-}" =~ ^(0+|local)$ ]]; then
    EPBS_BUILDER_URLS=""  # Charon does not support this together with builder URLs
  elif [[ "${EPBS_BUILD_FACTOR:-}" = "always" ]]; then
    EPBS_BUILD_FACTOR=18446744073709551615  # Lodestar needs to use maxprofit with Charon, not builderalways
  elif [[ -z "${EPBS_BUILD_FACTOR:-}" ]]; then
    EPBS_BUILD_FACTOR=100  # Charon's default, client defaults differ
  fi
fi
EPBS_BUILDER_URLS="${EPBS_BUILDER_URLS:-}"
EPBS_BUILDER_URLS="${EPBS_BUILDER_URLS//[[:space:]]/}"
EPBS_BUILDER_URLS="${EPBS_BUILDER_URLS%,}"

case "$1" in
  lighthouse)
    __pc_add_flag --gas-limit "${__pc_gas_limit}"
    __pc_add_flag --builder-max-execution-payment "${__pc_max_payment}"
    ;;
  lodestar)
    __pc_add_flag --defaultGasLimit "${__pc_gas_limit}"
    __pc_add_flag --builder.maxExecutionPayment "${__pc_max_payment}"
    if [[ "${__pc_max_payment}" != "0" ]]; then
      __pc_add_flag --allowDangerousTrustedPayments
    fi
    __pc_add_flag --payloadLocal true  # Charon only supports block production where the beacon node keeps the payload
    ;;
  nimbus)
    __pc_add_flag --suggested-gas-limit "${__pc_gas_limit}"
    __pc_add_flag --builder-max-execution-payment "${__pc_max_payment}"
    ;;
  prysm)
    __pc_add_flag --suggested-gas-limit "${__pc_gas_limit}"
    __pc_add_flag --builder-max-execution-payment "${__pc_max_payment}"
    __pc_add_flag --beacon-rest-api-provider "${CL_NODE}"  # Charon has no gRPC. This also enables REST
    ;;
  teku)
    __pc_add_flag --validators-builder-registration-default-gas-limit "${__pc_gas_limit}"
    __pc_add_flag --builder-max-execution-payment "${__pc_max_payment}"
    ;;
esac
