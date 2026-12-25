#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R vero:vero /var/lib/vero
  exec gosu vero docker-entrypoint.sh "$@"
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


# Set keymanager API token permissions
if [[ -f /var/lib/vero/keymanager-api-token.txt ]]; then
  chmod 600 /var/lib/vero/keymanager-api-token.txt
fi

if [[ "${NETWORK}" =~ ^https?:// ]]; then
  echo "Custom testnet at ${NETWORK}"
  repo=$(awk -F'/tree/' '{print $1}' <<< "${NETWORK}")
  branch=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f1)
  config_dir=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f2-)
  echo "This appears to be the ${repo} repo, branch ${branch} and config directory ${config_dir}."
  if [[ ! -d "/var/lib/vero/testnet/${config_dir}" ]]; then
    mkdir -p /var/lib/vero/testnet
    cd /var/lib/vero/testnet
    git init --initial-branch="${branch}"
    git remote add origin "${repo}"
    git config core.sparseCheckout true
    echo "${config_dir}" > .git/info/sparse-checkout
    git pull origin "${branch}"
  fi
  __network="--network-custom-config-path=/var/lib/vero/testnet/${config_dir}/config.yaml"
else
  __network="--network ${NETWORK}"
fi

# Adjust RIGHT after each network's Glamsterdam hardfork
# MEV Boost implies ePBS builders only on networks that haven't forked yet
if [[ "${MEV_BOOST}" = "true" && "${NETWORK}" =~ ^(mainnet)$ ]]; then
  __mev_active=1
else
  if [[ "${MEV_BOOST}" = "true" ]]; then
    echo "MEV_BOOST is true, but MEV Boost is not used on ${NETWORK}. Ignoring it."
  fi
  __mev_active=0
fi

# Check whether we should use MEV Boost
if [[ "${__mev_active}" -eq 1 ]]; then
  __mev_boost="--use-external-builder"
  echo "MEV Boost enabled"
else
  __mev_boost=""
fi

# Check whether we should use ePBS
__epbs=""
if [[ "${__mev_active}" -eq 1 || "${EPBS_BUILDERS}" = "true" ]]; then
  if [[ "${__mev_active}" -eq 1 ]]; then
    if [[ "${EPBS_BUILDERS}" = "false" ]]; then
      echo "ePBS builders are meant to be disabled, but MEV Boost is true, which will enable them anyway."
      echo "Update Eth Docker again after ${NETWORK}'s Glamsterdam hard fork on January 26th 2027 to fix this."
    else
      echo "Update Eth Docker again after mainnet Glamsterdam hard fork on January 26th 2027 to remove MEV Boost."
    fi
  fi
  if [[ "${EPBS_BUILDERS}" = "true" ]]; then
    echo "ePBS builders enabled"
  fi

  build_factor="$(__normalize_int "${EPBS_BUILD_FACTOR}")"
  if [[ "${build_factor}" = "maxprofit" ]]; then
    build_factor=100  # 100 means profit maximization, as in the keymanager API
  fi
  case "${build_factor}" in
    0|local)
      if [[ "${__mev_active}" -eq 1 ]]; then
        __mev_boost=""
        echo "Disabled MEV Boost because EPBS_BUILD_FACTOR is ${build_factor}."
        echo "WARNING: This conflicts with MEV_BOOST true. Set a factor above 0, or maxprofit or always"
      fi
      __mev_factor="--builder-boost-factor 0"
      echo "Build blocks locally, use ePBS builders as fallback. EPBS_BUILD_FACTOR is ${build_factor}."
      ;;
    always)
      __mev_factor="--builder-boost-factor 18446744073709551615"
      echo "Always prefer ePBS builder blocks, EPBS_BUILD_FACTOR always"
      ;;
    "")
      __mev_factor=""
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
        __mev_factor="--builder-boost-factor ${build_factor}"
        echo "Enabled ePBS Build Factor of ${build_factor}"
      else
        __mev_factor=""
        echo "WARNING: EPBS_BUILD_FACTOR has an invalid value of \"${build_factor}\""
      fi
      ;;
  esac
  # Compose keeps the newlines of a multi-line EPBS_BUILDER_URLS
  builder_urls="${EPBS_BUILDER_URLS//[[:space:]]/}"
  # Vero before 1.5.0 exits on these flags. Remove this check once a 1.5.0+ GA release has them
  __help="$("$@" --help 2>&1 || true)"
  if [[ "${__help}" != *--builder-urls* ]]; then
    if [[ -n "${builder_urls}" || -n "${EPBS_MIN_BID}" ]]; then
      echo "This Vero version does not support ePBS CLI parameters for builder URLs or minimum bid. Ignoring EPBS_BUILDER_URLS and EPBS_MIN_BID."
      echo "Use \"./ethd keys set-builder\" to configure ePBS builders."
    fi
  else
    if [[ -n "${EPBS_MIN_BID}" ]]; then
      min_bid="$(__normalize_float "${EPBS_MIN_BID}")"
      if [[ "${min_bid}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        min_bid_gwei=$(awk -v v="${min_bid}" 'BEGIN{printf "%.0f", v * 1000000000}')
        __epbs+=" --builder-min-bid ${min_bid_gwei}"
      else
        echo "WARNING: EPBS_MIN_BID has an invalid value of \"${EPBS_MIN_BID}\", ignoring"
      fi
    fi
    if [[ -n "${builder_urls}" ]]; then
      __epbs+=" --builder-urls ${builder_urls}"
    fi
  fi
else
  __mev_factor="--builder-boost-factor 0"
  echo "Build blocks locally, use ePBS builders as fallback"
fi

# Check whether we should send stats to beaconcha.in
#if [[ -n "${BEACON_STATS_API}" ]]; then
#  __beacon_stats="--monitoring.endpoint https://beaconcha.in/api/v1/client/metrics?apikey=${BEACON_STATS_API}&machine=${BEACON_STATS_MACHINE}"
#  echo "Beacon stats API enabled"
#else
#  __beacon_stats=""
#fi

# Check whether we should enable doppelganger protection
if [[ "${DOPPELGANGER}" = "true" ]]; then
  __doppel="--enable-doppelganger-detection"
  echo "Doppelganger protection enabled, VC will pause for 2 epochs"
else
  __doppel=""
fi

# Web3signer URL
if [[ ! "${WEB3SIGNER}" = "true" ]]; then
  echo "Vero requires the use of web3signer.yml and WEB3SIGNER=true. Please reconfigure to use Web3Signer and start again"
  sleep 60
  exit 1
fi

# Uppercase log level
__log_level="--log-level ${LOG_LEVEL^^}"

# Traces
if [[ "${COMPOSE_FILE}" =~ (grafana\.yml|grafana-rootless\.yml) ]]; then
  export OTEL_EXPORTER_OTLP_PROTOCOL=grpc
  export OTEL_EXPORTER_OTLP_ENDPOINT=http://tempo:4317
  export OTEL_EXPORTER_OTLP_INSECURE=true
  export OTEL_SERVICE_NAME=vero
fi

if [[ "${DEFAULT_GRAFFITI}" = "true" ]]; then
  __graffiti_args=()
else
  __graffiti_args=(--graffiti "${GRAFFITI}")
fi

# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
exec "$@" ${__network} "${__graffiti_args[@]}" ${__mev_boost} ${__mev_factor} ${__epbs} ${__log_level} ${__doppel} ${VC_EXTRAS}
