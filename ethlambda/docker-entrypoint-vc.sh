#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R ethlambdavalidator:ethlambdavalidator /var/lib/ethlambda-vc
  exec gosu ethlambdavalidator docker-entrypoint-vc.sh "$@"
fi

if [[ "$(uname -m)" = "x86_64" ]] && ! grep -qw avx2 /proc/cpuinfo; then
  echo "ERROR: ethlambda requires a CPU with AVX2 on x86_64, and this CPU does not have it."
  sleep 30
  exit 1
fi


__normalize_int() {
  local v=$1
  # Strip leading zeros as text. Arithmetic would overflow on the largest boost factors
  if [[ "${v}" =~ ^0*([0-9]+)$ ]]; then
    v="${BASH_REMATCH[1]}"
  fi
  printf '%s' "${v}"
}

__normalize_float() {
  local v=$1
  local int_part
  local frac_part

  if [[ "${v}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    int_part="${v%%.*}"
    frac_part=""
    if [[ "${v}" == *.* ]]; then
      frac_part="${v#*.}"
    fi
    # Strip leading zeros as text, as in __normalize_int
    [[ "${int_part}" =~ ^0*([0-9]+)$ ]] && int_part="${BASH_REMATCH[1]}"
    if [[ -n "${frac_part}" ]]; then
      v="${int_part}.${frac_part}"
    else
      v="${int_part}"
    fi
  fi
  printf '%s' "${v}"
}


__validators_dir=/var/lib/ethlambda-vc/validators
mkdir -p "${__validators_dir}" /var/lib/ethlambda-vc/secrets

__init_slashing=""
if [[ "${NETWORK}" = "ephemery" ]]; then
  config_dir_path="$(ephemery-config.sh /var/lib/ethlambda-vc/testnet/ephemery)"
  # Keeps the VC off a beacon node that is still on the old iteration
  __network="--network ${config_dir_path}"
  # A new iteration has a new genesis, and slashing protection for the old one is for a dead chain
  __iteration="$(basename "$(dirname "${config_dir_path}")")"
  if [[ -f /var/lib/ethlambda-vc/ephemery-iteration ]]; then
    __old_iteration="$(cat /var/lib/ethlambda-vc/ephemery-iteration)"
    if [[ ! "${__old_iteration}" = "${__iteration}" ]]; then
      echo "Ephemery reset from ${__old_iteration} to ${__iteration}, removing the old slashing protection DB"
      # The JSON file says that there is a DB, and ethlambda refuses to start when only one of them is there
      rm -f "${__validators_dir}"/slashing_protection.sqlite* "${__validators_dir}/slashing_protection.json"
    fi
  fi
  echo "${__iteration}" > /var/lib/ethlambda-vc/ephemery-iteration
  # Keys without a slashing protection record stop ethlambda, and after a reset none has one.
  # Ephemery only: On any other network, a missing DB has to stay an error
  if [[ ! -e "${__validators_dir}/slashing_protection.sqlite" \
        && ! -e "${__validators_dir}/slashing_protection.json" ]]; then
    __init_slashing="--init-slashing-protection"
  fi
elif [[ "${NETWORK}" =~ ^https?:// ]]; then
  echo "Custom testnet at ${NETWORK}"
  repo=$(awk -F'/tree/' '{print $1}' <<< "${NETWORK}")
  branch=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f1)
  config_dir=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f2-)
  echo "This appears to be the ${repo} repo, branch ${branch} and config directory ${config_dir}."
  if [[ ! -d "/var/lib/ethlambda-vc/testnet/${config_dir}" ]]; then
    mkdir -p /var/lib/ethlambda-vc/testnet
    cd /var/lib/ethlambda-vc/testnet
    git init --initial-branch="${branch}"
    git remote add origin "${repo}"
    git config core.sparseCheckout true
    echo "${config_dir}" > .git/info/sparse-checkout
    git pull origin "${branch}"
  fi
  __network="--network /var/lib/ethlambda-vc/testnet/${config_dir}"
elif [[ "${NETWORK}" =~ ^(mainnet|hoodi|sepolia|plataberget)$ ]]; then
  __network="--network ${NETWORK}"
  if [[ "${NETWORK}" = "mainnet" ]]; then
    echo "WARNING: The ethlambda validator client is experimental in Eth Docker, and only meant for testnets."
  fi
else
  echo "ERROR: ethlambda does not support the network ${NETWORK}."
  sleep 30
  exit 1
fi

if [[ "${MEV_BOOST}" = "true" ]]; then
  echo "WARNING: MEV_BOOST is true, but Eth Docker does not use MEV Boost with the ethlambda validator client. Ignoring it."
fi

# Check whether we should use ePBS
__epbs=""
if [[ "${EPBS_BUILDERS}" = "true" ]]; then
  echo "ePBS builders enabled"

  build_factor="$(__normalize_int "${EPBS_BUILD_FACTOR}")"
  if [[ "${build_factor}" = "maxprofit" ]]; then
    build_factor=100  # 100 means profit maximization, as in the keymanager API
  fi
  case "${build_factor}" in
    0|local)
      __epbs="--builder-boost-factor 0"
      echo "Build blocks locally, use ePBS builders as fallback. EPBS_BUILD_FACTOR is ${build_factor}."
      ;;
    always)
      __epbs="--builder-boost-factor 18446744073709551615"
      echo "Always prefer ePBS builder blocks, EPBS_BUILD_FACTOR always"
      ;;
    "")
      echo "Use default --builder-boost-factor"
      ;;
    *)
      if [[ "${build_factor}" =~ ^[1-9][0-9]{0,19}$ ]]; then
        # Compare as text, bash arithmetic cannot hold uint64. Equal length makes this a numeric comparison
        # shellcheck disable=SC2071
        if [[ ${#build_factor} -eq 20 && "${build_factor}" > "18446744073709551615" ]]; then
          echo "EPBS_BUILD_FACTOR ${build_factor} exceeds the 64-bit maximum, capping it to 18446744073709551615"
          build_factor=18446744073709551615
        fi
        __epbs="--builder-boost-factor ${build_factor}"
        echo "Enabled ePBS Build Factor of ${build_factor}"
      else
        echo "WARNING: EPBS_BUILD_FACTOR has an invalid value of \"${build_factor}\""
      fi
      ;;
  esac
  if [[ -n "${EPBS_MIN_BID}" ]]; then
    min_bid="$(__normalize_float "${EPBS_MIN_BID}")"
    if [[ "${min_bid}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
      min_bid_gwei=$(awk -v v="${min_bid}" 'BEGIN{printf "%.0f", v * 1000000000}')
      __epbs+=" --builder-min-bid ${min_bid_gwei}"
    else
      echo "WARNING: EPBS_MIN_BID has an invalid value of \"${EPBS_MIN_BID}\", ignoring"
    fi
  fi
  if [[ -n "${EPBS_BUILDER_URLS//[[:space:]]/}" ]]; then
    echo "WARNING: ethlambda has no parameter for builder URLs. Ignoring EPBS_BUILDER_URLS, only p2p bids are used."
    echo "Builder URLs can be set for each key with the keymanager API."
  fi
else
  __epbs="--builder-boost-factor 0"
  echo "Build blocks locally, use ePBS builders as fallback"
fi

if [[ "${DOPPELGANGER}" = "true" && "${ENABLE_DIST_ATTESTATION_AGGR}" = "true" ]]; then
  echo "ERROR: ethlambda does not support doppelganger protection with distributed attestation aggregation."
  echo "Please set either DOPPELGANGER or ENABLE_DIST_ATTESTATION_AGGR to false in \".env\"."
  sleep 30
  exit 1
fi

# Check whether we should enable doppelganger protection
if [[ "${DOPPELGANGER}" = "true" ]]; then
  __doppel="--enable-doppelganger-protection"
  echo "Doppelganger protection enabled, VC will pause for 2 to 3 epochs"
else
  __doppel=""
fi

# Distributed attestation aggregation
if [[ "${ENABLE_DIST_ATTESTATION_AGGR}" = "true" ]]; then
  __att_aggr="--distributed"
else
  __att_aggr=""
fi

# Web3signer note: ethlambda uses the URL given to it by the keymanager remote registration

if [[ "${DEFAULT_GRAFFITI}" = "true" ]]; then
  __graffiti_args=()
else
  __graffiti_args=(--graffiti "${GRAFFITI}")
fi

# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
exec "$@" ${__network} "${__graffiti_args[@]}" ${__epbs} ${__doppel} ${__att_aggr} ${__init_slashing} ${VC_EXTRAS}
