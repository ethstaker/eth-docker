#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R gdconsensus:gdconsensus /var/lib/grandine
  exec gosu gdconsensus docker-entrypoint.sh "$@"
fi

if [[ "${IPV6:-false}" = "true" && -n "${HOST_IP:-}" && "${HOST_IP}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
  echo "WARNING: IPV6 is true, but HOST_IP is set to the IPv4 address ${HOST_IP}."
  echo "IPv6 traffic should work outbound, but cannot work inbound, as P2P ports are only published on ${HOST_IP}."
fi


# Because we're oh-so-clever with + substitution and maxpeers, we may have empty args. Remove them
__strip_empty_args() {
  local arg
  __args=()
  for arg in "$@"; do
    if [[ -n "${arg}" ]]; then
      __args+=("${arg}")
    fi
  done
}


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


if [[ -n "${JWT_SECRET}" ]]; then
  echo -n "${JWT_SECRET}" > /var/lib/grandine/ee-secret/jwtsecret
  echo "JWT secret was supplied in .env"
fi

if [[ -O /var/lib/grandine/ee-secret ]]; then
  # In case someone specifies JWT_SECRET but it's not a distributed setup
  chmod 777 /var/lib/grandine/ee-secret
fi
if [[ -O /var/lib/grandine/ee-secret/jwtsecret ]]; then
  chmod 666 /var/lib/grandine/ee-secret/jwtsecret
fi

if [[ "${EMBEDDED_VC}" = "true" && ! -f /var/lib/grandine/wallet-password.txt ]]; then
  echo "Creating password for Grandine key wallet"
  head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1 > /var/lib/grandine/wallet-password.txt
fi

if [[ "${NETWORK}" = "ephemery" ]]; then
  config_dir_path="$(ephemery-config.sh /var/lib/grandine/testnet/ephemery)"
  # Grandine names its data directory after CONFIG_NAME, which Ephemery sets to testnet. ephemery matches
  # the /var/lib/grandine/${NETWORK} paths of wipe-cl-db and the keymanager
  sed -i 's/^CONFIG_NAME:.*/CONFIG_NAME: ephemery/' "${config_dir_path}/config.yaml"
  __network="--configuration-directory=${config_dir_path} --network=custom"
  # A new iteration has a new genesis, and the beacon DB of the old one is for a dead chain
  __iteration="$(basename "$(dirname "${config_dir_path}")")"
  if [[ -f /var/lib/grandine/ephemery-iteration ]]; then
    __old_iteration="$(cat /var/lib/grandine/ephemery-iteration)"
    if [[ ! "${__old_iteration}" = "${__iteration}" ]]; then
      echo "Ephemery reset from ${__old_iteration} to ${__iteration}, removing the old beacon chain data"
      rm -rf /var/lib/grandine/ephemery/beacon
      if [[ "${EMBEDDED_VC}" = "true" ]]; then
        echo "Removing the old slashing protection DB of the embedded validator client"
        rm -f /var/lib/grandine/ephemery/validator/slashing_protection.sqlite*
      fi
    fi
  fi
  echo "${__iteration}" > /var/lib/grandine/ephemery-iteration
elif [[ "${NETWORK}" =~ ^https?:// ]]; then
  echo "Custom testnet at ${NETWORK}"
  repo=$(awk -F'/tree/' '{print $1}' <<< "${NETWORK}")
  branch=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f1)
  config_dir=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f2-)
  echo "This appears to be the ${repo} repo, branch ${branch} and config directory ${config_dir}."
  if [[ ! -d "/var/lib/grandine/testnet/${config_dir}" ]]; then
    mkdir -p /var/lib/grandine/testnet
    cd /var/lib/grandine/testnet
    git init --initial-branch="${branch}"
    git remote add origin "${repo}"
    git config core.sparseCheckout true
    echo "${config_dir}" > .git/info/sparse-checkout
    git pull origin "${branch}"
  fi
  config_dir_path="/var/lib/grandine/testnet/${config_dir}"
  __network="--configuration-directory=${config_dir_path} --network=custom"
else
  __network="--network=${NETWORK}"
fi

case "${NODE_TYPE}" in
  archive)
    echo "Grandine archive node without history pruning"
    __prune="--back-sync --archive-storage"
    ;;
  pruned)
    __prune=""
    ;;
  aggressive-pruned)
    __prune="--prune-storage"
    ;;
  full)
    __prune="--back-sync"
    ;;
  *)
    echo "ERROR: The node type ${NODE_TYPE} is not known to Eth Docker's Grandine implementation."
    sleep 30
    exit 1
    ;;
esac

# Check whether we should rapid sync
if [[ -n "${CHECKPOINT_SYNC_URL}" ]]; then
  __checkpoint_sync="--checkpoint-sync-url=${CHECKPOINT_SYNC_URL}"
  echo "Checkpoint sync enabled"
else
  __checkpoint_sync=""
fi

# Check whether we should send stats to beaconcha.in
if [[ -n "${BEACON_STATS_API}" ]]; then
  __beacon_stats="--remote-metrics-url https://beaconcha.in/api/v1/client/metrics?apikey=${BEACON_STATS_API}&machine=${BEACON_STATS_MACHINE}"
  echo "Beacon stats API enabled"
else
  __beacon_stats=""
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
  __mev_boost="--builder-url ${MEV_NODE:-http://mev-boost:18550}"
  echo "MEV Boost enabled"
else
  __mev_boost=""
fi

# Check whether we should use ePBS
if [[ "${EMBEDDED_VC}" = "true" ]]; then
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
        __mev_factor="--default-builder-boost-factor 0"
        echo "Build blocks locally, use ePBS builders as fallback. EPBS_BUILD_FACTOR is ${build_factor}."
        ;;
      always)
        __mev_factor="--default-builder-boost-factor 18446744073709551615"
        echo "Always prefer ePBS builder blocks, EPBS_BUILD_FACTOR always"
        ;;
      "")
        __mev_factor=""
        echo "Use default --default-builder-boost-factor"
        ;;
      *)
        if [[ "${build_factor}" =~ ^[1-9][0-9]{0,19}$ ]]; then
          # Compare as text, bash arithmetic cannot hold uint64. Equal length makes this a numeric comparison
          # shellcheck disable=SC2071
          if [[ ${#build_factor} -eq 20 && "${build_factor}" > "18446744073709551615" ]]; then
            echo "EPBS_BUILD_FACTOR ${build_factor} exceeds the 64-bit maximum, capping it to 18446744073709551615"
            build_factor=18446744073709551615
          fi
          __mev_factor="--default-builder-boost-factor ${build_factor}"
          echo "Enabled ePBS Build Factor of ${build_factor}"
        else
          __mev_factor=""
          echo "WARNING: EPBS_BUILD_FACTOR has an invalid value of \"${build_factor}\""
        fi
        ;;
    esac
    if [[ -n "${EPBS_MIN_BID}" ]]; then
      min_bid="$(__normalize_float "${EPBS_MIN_BID}")"
      if [[ "${min_bid}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        min_bid_gwei=$(awk -v v="${min_bid}" 'BEGIN{printf "%.0f", v * 1000000000}')
        __mev_factor+=" --default-builder-min-bid ${min_bid_gwei}"
      else
        echo "WARNING: EPBS_MIN_BID has an invalid value of \"${EPBS_MIN_BID}\", ignoring"
      fi
    fi
    # Compose keeps the newlines of a multi-line EPBS_BUILDER_URLS, which would create an empty entry from "url,<newline>"
    builder_urls="${EPBS_BUILDER_URLS//[[:space:]]/}"
    if [[ -n "${builder_urls}" ]]; then
      __mev_factor+=" --payload-builder-urls ${builder_urls}"
    fi
  else
    __mev_factor="--default-builder-boost-factor 0"
    echo "Build blocks locally, use ePBS builders as fallback"
  fi
else
  __mev_factor=""
fi

if [[ "${IPV6}" = "true" ]]; then
  echo "Configuring Grandine to listen on IPv6 ports"
  echo "IPv6 ENR will be auto-discovered. Please make sure the v6 P2P ports are reachable \"from Internet\""
  __ipv6="--listen-address-ipv6 :: --libp2p-port-ipv6 ${CL_P2P_PORT:-9000} --discovery-port-ipv6 ${CL_P2P_PORT:-9000} \
--quic-port-ipv6 ${CL_QUIC_PORT:-9001}"
else
  __ipv6=""
fi

# Check whether we should enable doppelganger protection
if [[ "${EMBEDDED_VC}" = "true" && "${DOPPELGANGER}" = "true" ]]; then
  __doppel="--detect-doppelgangers"
  echo "Doppelganger protection enabled"
else
  __doppel=""
fi


# Web3signer URL
if [[ "${EMBEDDED_VC}" = "true" && "${WEB3SIGNER}" = "true" ]]; then
  __w3s_url="--web3signer-urls ${W3S_NODE}"
  __w3s_wait=300
  __w3s_deadline=$(( SECONDS + __w3s_wait ))
  while true; do
    if curl -sf -m 5 "${W3S_NODE}/upcheck" &> /dev/null; then
      echo "Web3signer is up, starting Grandine"
      break
    fi
    if (( SECONDS >= __w3s_deadline )); then
      echo "Web3signer at ${W3S_NODE} is not reachable after ${__w3s_wait} seconds, starting Grandine anyway"
      break
    fi
    echo "Waiting for Web3signer to be reachable..."
    sleep 5
  done
else
  __w3s_url=""
fi

# Traces
if [[ "${COMPOSE_FILE}" =~ (grafana\.yml|grafana-rootless\.yml) ]]; then
  __trace="--telemetry-metrics-url http://tempo:4317 --telemetry-service-name grandine --telemetry-level ${LOG_LEVEL:-info}"
# These may become default in future. Here so Grandine doesn't murder itself in the meantime
  export OTEL_TRACES_SAMPLER=parentbased_traceidratio
  export OTEL_TRACES_SAMPLER_ARG=0.01
  export OTEL_EXPORTER_OTLP_INSECURE=true
  export OTEL_EXPORTER_OTLP_PROTOCOL=grpc
else
  __trace=""
fi

if [[ "${EMBEDDED_VC}" = "true" && "${DEFAULT_GRAFFITI}" != "true" ]]; then
  __graffiti_args=(--graffiti "${GRAFFITI}")
else
  __graffiti_args=()
fi

__strip_empty_args "$@"
set -- "${__args[@]}"

i=0
while true; do
  if [ -f /var/lib/grandine/ee-secret/jwtsecret ]; then
    break
  else
    if [[ "$i" -eq 5 ]]; then
      echo "Did not see the JWT secret file six times in a row. This is either a bug or a very slow execution layer client startup."
      echo "Starting consensus layer client anyway: It may fail."
      break
    else
      echo "Waiting for JWT secret file to be created by execution layer client"
      sleep 5
      ((++i))
    fi
  fi
done

# Belt and suspenders. Already blanked in the compose yaml, but be sure
[[ "${EMBEDDED_VC}" = "true" ]] || VC_EXTRAS=""

# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086,SC2153
exec "$@" ${__network} ${__w3s_url} "${__graffiti_args[@]}" ${__mev_boost} ${__mev_factor} ${__checkpoint_sync} ${__prune} ${__beacon_stats} ${__ipv6} ${__doppel} ${__trace} ${CL_EXTRAS} ${VC_EXTRAS}
