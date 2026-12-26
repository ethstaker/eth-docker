#!/bin/bash
set -Eeuo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R nethermind:nethermind /var/lib/nethermind
  chown -R nethermind:nethermind /var/lib/grandine
  exec gosu nethermind "${BASH_SOURCE[0]}" "$@"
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
  echo -n "${JWT_SECRET}" > /var/lib/nethermind/ee-secret/jwtsecret
  echo "JWT secret was supplied in .env"
fi

if [[ ! -f /var/lib/nethermind/ee-secret/jwtsecret ]]; then
  echo "Generating JWT secret"
  secret1=$(head -c 8 /dev/urandom | od -A n -t u8 | tr -d '[:space:]' | sha256sum | head -c 32)
  secret2=$(head -c 8 /dev/urandom | od -A n -t u8 | tr -d '[:space:]' | sha256sum | head -c 32)
  echo -n "${secret1}""${secret2}" > /var/lib/nethermind/ee-secret/jwtsecret
fi

if [[ -O /var/lib/nethermind/ee-secret ]]; then
  # In case someone specifies JWT_SECRET but it's not a distributed setup
  chmod 777 /var/lib/nethermind/ee-secret
fi
if [[ -O /var/lib/nethermind/ee-secret/jwtsecret ]]; then
  chmod 666 /var/lib/nethermind/ee-secret/jwtsecret
fi

# This will be set by custom network code or named network node type code
__prune=""

config_dir_path=""
if [[ "${NETWORK}" = "ephemery" ]]; then
  config_dir_path="$(ephemery-config.sh /var/lib/nethermind/testnet/ephemery)"
  # Ephemery ships no chainspec.json; Nethermind reads the Geth genesis.json just as well
  __chainspec="${config_dir_path}/genesis.json"
  # A new iteration has a new genesis, and the chain data of the old one is for a dead chain.
  # ee-secret is the JWT secret volume and testnet holds the Ephemery configs; both stay.
  __iteration="$(basename "$(dirname "${config_dir_path}")")"
  if [[ -f /var/lib/nethermind/ephemery-iteration ]]; then
    __old_iteration="$(cat /var/lib/nethermind/ephemery-iteration)"
    if [[ ! "${__old_iteration}" = "${__iteration}" ]]; then
      echo "Ephemery reset from ${__old_iteration} to ${__iteration}, removing the old chain data"
      find /var/lib/nethermind -mindepth 1 -maxdepth 1 ! -name ee-secret ! -name testnet \
        ! -name ephemery-iteration -exec rm -rf {} +
    fi
  fi
  echo "${__iteration}" > /var/lib/nethermind/ephemery-iteration
elif [[ "${NETWORK}" =~ ^https?:// ]]; then
  echo "Custom testnet at ${NETWORK}"
  repo=$(awk -F'/tree/' '{print $1}' <<< "${NETWORK}")
  branch=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f1)
  config_dir=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f2-)
  echo "This appears to be the ${repo} repo, branch ${branch} and config directory ${config_dir}."
  if [[ ! -d "/var/lib/nethermind/testnet/${config_dir}" ]]; then
    mkdir -p /var/lib/nethermind/testnet
    cd /var/lib/nethermind/testnet
    git init --initial-branch="${branch}"
    git remote add origin "${repo}"
    git config core.sparseCheckout true
    echo "${config_dir}" > .git/info/sparse-checkout
    git pull origin "${branch}"
  fi
  config_dir_path="/var/lib/nethermind/testnet/${config_dir}"
  __chainspec="${config_dir_path}/chainspec.json"
fi
if [[ -n "${config_dir_path}" ]]; then
  if [[ -f "${config_dir_path}/enodes.txt" ]]; then
    bootnodes="$(paste -sd, "${config_dir_path}/enodes.txt")"
  else
    bootnodes="$(awk -F'- ' '!/^#/ && NF>1 { split($2, a, /[ \t#]/); if (a[1] != "") printf (first++ ? "," : "") a[1] } END { print "" }' "${config_dir_path}/enodes.yaml")"
  fi
  if [[ -f "${config_dir_path}/bootstrap_nodes.txt" ]]; then
    v5_bootnodes="$(paste -sd, "${config_dir_path}/bootstrap_nodes.txt")"
  else
    v5_bootnodes="$(awk -F'- ' '!/^#/ && NF>1 { split($2, a, /[ \t#]/); if (a[1] != "") printf (first++ ? "," : "") a[1] } END { print "" }' "${config_dir_path}/bootstrap_nodes.yaml")"
  fi
  if [[ -n "${bootnodes}" && -n "${v5_bootnodes}" ]]; then
    bootnodes+=",${v5_bootnodes}"
  elif [[ -n "${v5_bootnodes}" ]]; then
    bootnodes="${v5_bootnodes}"
  fi
  __network="--config none.cfg --Init.ChainSpecPath=${__chainspec} --Discovery.Bootnodes=${bootnodes}"
  if [[ ! "${NODE_TYPE}" = "archive" ]]; then
    __prune="--Pruning.Mode=None"
  fi
else
  __network="--config ${NETWORK}"
fi

# Replace this logic when Patricia is gone entirely. At that point detect Patricia and warn, or just let NM fail
# Determine the state DB layout. Flat is the Nethermind 2.0 default for a fresh DB; an existing
# DB keeps the layout it was created with. A fresh sync that opts out of flat counts as Patricia.
__patricia=0
if [[ ! -f /var/lib/nethermind/flatdb ]]; then
  if [[ -d /var/lib/nethermind/nethermind_db || -d /var/lib/nethermind-og/nethermind_db ]]; then
    if [[ -z "$(find /var/lib/nethermind/nethermind_db /var/lib/nethermind-og/nethermind_db \
                -mindepth 3 -maxdepth 3 -path '*/flat/*' -name '*.sst' -print -quit 2>/dev/null)" ]]; then
      __patricia=1
    else
      touch /var/lib/nethermind/flatdb  # Pre-existing flat DB, might not have a marker file yet
    fi
  elif [[ "${EL_EXTRAS,,}" =~ (flatdb\.enabled|flatdb-enabled)[[:space:]=]+false ]]; then  # Fresh sync, opts out of flat
    __patricia=1
  else
    touch /var/lib/nethermind/flatdb  # Fresh sync, default to flat
  fi
fi

# Only configure prune parameters for named networks, non-archive and Patricia DB
if [[ -z "${config_dir_path}" && "${NODE_TYPE}" != "archive" && "${__patricia}" -eq 1 ]]; then
  memtotal=$(awk '/MemTotal/ {printf "%d", int($2/1024/1024)}' /proc/meminfo)
  parallel=$(($(nproc)/4))
  if [[ "${parallel}" -lt 2 ]]; then
    parallel=2
  fi
  __prune="--Pruning.FullPruningMaxDegreeOfParallelism=${parallel} --Pruning.FullPruningCompletionBehavior=AlwaysShutdown --JsonRpc.AdditionalRpcUrls=http://127.0.0.1:1337|http|admin"
  if [[ "${AUTOPRUNE_NM}" = true ]]; then
    __prune+=" --Pruning.FullPruningTrigger=VolumeFreeSpace"
    if [[ "${NETWORK}" =~ (mainnet|gnosis) ]]; then
      __prune+=" --Pruning.FullPruningThresholdMb=375810"
    else
      __prune+=" --Pruning.FullPruningThresholdMb=51200"
    fi
  fi
  if [[ "${memtotal}" -ge 30 ]]; then
    __prune+=" --Pruning.FullPruningMemoryBudgetMb=16384 --Init.StateDbKeyScheme=HalfPath"
  fi
fi

case "${NODE_TYPE}" in
  archive)
    if [[ "${__patricia}" -eq 1 ]]; then
      __prune="--Sync.DownloadBodiesInFastSync=false --Sync.DownloadReceiptsInFastSync=false --Sync.FastSync=false --Sync.SnapSync=false --Sync.FastBlocks=false --Pruning.Mode=None --Sync.PivotNumber=0 --Receipt.TxLookupLimit=0"
      echo "Nethermind legacy archive node without pruning"
      echo "Consider a FlatDB archive node instead"
    else
      case "${NETWORK}" in
        mainnet|gnosis)
          echo "Nethermind FlatDB archive node without pruning. A new node will sync from snapshot."
          __network="--config ${NETWORK}_archive"
          __prune="--Init.BaseDbPath=nethermind_db/${NETWORK} --Snapshot.Enabled true"
          ;;
        *)
          echo "Nethermind FlatDB archive node without pruning"
          __prune="--Sync.DownloadBodiesInFastSync=false --Sync.DownloadReceiptsInFastSync=false --Sync.FastSync=false --Sync.SnapSync=false --Sync.FastBlocks=false --Pruning.Mode=None --Sync.PivotNumber=0 --Receipt.TxLookupLimit=0 --FlatDb.HistoryEnabled=true --FlatDb.PersistenceWriteBufferFloor=67108864"
          ;;
      esac
    fi
    __ere_from=0
    ;;
  full)
    echo "Nethermind full node without history expiry"
    __prune+=" --Sync.AncientBodiesBarrier=0 --Sync.AncientReceiptsBarrier=0"
    __ere_from=0
    ;;
  pre-merge-expiry)
    case "${NETWORK}" in
      mainnet)
        echo "Nethermind minimal node with pre-merge history expiry"
        __prune+=" --Sync.AncientBodiesBarrier=15537394 --Sync.AncientReceiptsBarrier=15537394 --History.Pruning=UseAncientBarriers"
        __ere_from=15537394
        ;;
      sepolia)
        echo "Nethermind minimal node with pre-merge history expiry"
        __prune+=" --Sync.AncientBodiesBarrier=1450408 --Sync.AncientReceiptsBarrier=1450408 --History.Pruning=UseAncientBarriers"
        __ere_from=1450408
        ;;
      *)
        echo "There is no pre-merge history for ${NETWORK} network, \"pre-merge-expiry\" has no effect."
        __ere_from=0
        ;;
    esac
    ;;
  pre-prague-expiry)
    case "${NETWORK}" in
      mainnet)
        echo "Nethermind minimal node with pre-Prague history expiry"
        __prune+=" --Sync.AncientBodiesBarrier=22431084 --Sync.AncientReceiptsBarrier=22431084 --History.Pruning=UseAncientBarriers"
        __ere_from=22431084
        ;;
      sepolia)
        echo "Nethermind minimal node with pre-Prague history expiry"
        __prune+=" --Sync.AncientBodiesBarrier=7836331 --Sync.AncientReceiptsBarrier=7836331 --History.Pruning=UseAncientBarriers"
        __ere_from=7836331
        ;;
      hoodi)
        echo "Nethermind minimal node with pre-Prague history expiry"
        __prune+=" --Sync.AncientBodiesBarrier=60412 --Sync.AncientReceiptsBarrier=60412 --History.Pruning=UseAncientBarriers"
        __ere_from=60412
        ;;
      *)
        echo "There is no pre-Prague history for ${NETWORK} network, \"pre-prague-expiry\" has no effect."
        __ere_from=0
        ;;
    esac
    ;;
  stakewise-expiry)
    case "${NETWORK}" in
      mainnet)
        echo "Nethermind minimal node with Stakewise history expiry"
        __prune+=" --Sync.AncientBodiesBarrier=25900000 --Sync.AncientReceiptsBarrier=25900000 --History.Pruning=UseAncientBarriers"
        __ere_from=25900000
        ;;
      hoodi)
        echo "Nethermind minimal node with Stakewise history expiry"
        __prune+=" --Sync.AncientBodiesBarrier=3580000 --Sync.AncientReceiptsBarrier=3580000 --History.Pruning=UseAncientBarriers"
        __ere_from=3580000
        ;;
      *)
        echo "There is no Stakewise expiry config for ${NETWORK} network, \"stakewise-expiry\" has no effect."
        __ere_from=0
        ;;
    esac
    ;;
  rolling-expiry)
    echo "Nethermind minimal node with rolling history expiry, keeps ~5 months"
    __prune+=" --History.Pruning=Rolling --History.RetentionEpochs=33024"
    ;;
  custom)
    echo "Nethermind default block retention; adjust as desired by \"EL_EXTRAS\" in \".env\""
    __prune=""
    __ere_from=0
    ;;
  use-cl-zkproofs)
    echo "ERROR: The node type ${NODE_TYPE} is designed to not run an execution layer client"
    echo "Remove \"nethermind.yml\" from configuration, or change the node type"
    sleep 30
    exit 1
    ;;
  *)
    echo "ERROR: The node type ${NODE_TYPE} is not known to Eth Docker's Nethermind implementation."
    sleep 30
    exit 1
    ;;
esac

# New or old datadir
if [[ -d /var/lib/nethermind-og/nethermind_db ]]; then
  __datadir="--data-dir /var/lib/nethermind-og"
else
  __datadir="--data-dir /var/lib/nethermind"
fi

# EraE import
__ere=""
if [[ -n "${ERE_URL}" && -z "${config_dir_path}" ]]; then  # Named network
  if [[ "${NODE_TYPE}" = "rolling-expiry" || ( "${NODE_TYPE}" = "archive" && "${NETWORK}" =~ ^(mainnet|gnosis)$ && "${__patricia}" -eq 0 ) ]]; then
    echo "Nethermind is configured for ${NODE_TYPE} on ${NETWORK}, skipping EraE import."
  else
    __ere="--erae-importdirectory /var/lib/nethermind/ere --erae-remotebaseurl ${ERE_URL} --erae-from ${__ere_from}"
    __prune=${__prune//--History.Pruning=UseAncientBarriers/}  # Not compatible with EraE import
  fi
fi

echo "Using pruning parameters:"
echo "${__prune}"
if [[ -n "${__ere}" ]]; then
  echo "Using EraE import parameters:"
  echo "${__ere}"
fi

if [[ "${COMPOSE_FILE}" =~ grandine-plugin(-allin1|-cl-only)?\.yml ]]; then
  if [[ "${EMBEDDED_VC}" = "true" && ! -f /var/lib/grandine/wallet-password.txt ]]; then
    echo "Creating password for Grandine key wallet"
    head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1 > /var/lib/grandine/wallet-password.txt
  fi
  __grandine="--grandine-disable-upnp --grandine-data-dir /var/lib/grandine --grandine-http-address 0.0.0.0 --grandine-http-port ${CL_REST_PORT:-5052}"
  __grandine+=" --grandine-http-allowed-origins=* --grandine-listen-address 0.0.0.0 --grandine-libp2p-port ${CL_P2P_PORT:-9000} --grandine-discovery-port ${CL_P2P_PORT:-9000}"
  __grandine+=" --grandine-quic-port ${CL_QUIC_PORT:-9001} ${CL_MAX_PEER_COUNT:+--grandine-target-peers} ${CL_MAX_PEER_COUNT:+${CL_MAX_PEER_COUNT}}"
  __grandine+=" --grandine-metrics --grandine-metrics-address 0.0.0.0 --grandine-metrics-port 8008 --grandine-suggested-fee-recipient ${FEE_RECIPIENT}"
  __grandine+=" --grandine-track-liveness"

  if [[ "${EMBEDDED_VC}" = "true" ]]; then
    __grandine+=" --grandine-keystore-storage-password-file /var/lib/grandine/wallet-password.txt  --grandine-enable-validator-api"
    __grandine+=" --grandine-validator-api-address 0.0.0.0 --grandine-validator-api-port ${KEY_API_PORT:-7500} --grandine-validator-api-allowed-origins=*"
  fi

  if [[ "${NETWORK}" = "ephemery" ]]; then
    config_dir_path="$(ephemery-config.sh /var/lib/grandine/testnet/ephemery)"
    # Grandine names its data directory after CONFIG_NAME, which Ephemery sets to testnet. ephemery matches
    # the /var/lib/grandine/${NETWORK} paths of wipe-cl-db and the keymanager
    sed -i 's/^CONFIG_NAME:.*/CONFIG_NAME: ephemery/' "${config_dir_path}/config.yaml"
    __grandine+=" --grandine-configuration-directory=${config_dir_path} --grandine-network=custom"
    # A new iteration has a new genesis, and the beacon DB of the old one is for a dead chain
    __iteration="$(basename "$(dirname "${config_dir_path}")")"
    if [[ -f /var/lib/grandine/ephemery-iteration ]]; then
      __old_iteration="$(cat /var/lib/grandine/ephemery-iteration)"
      if [[ ! "${__old_iteration}" = "${__iteration}" ]]; then
        echo "Ephemery reset from ${__old_iteration} to ${__iteration}, removing the old Grandine beacon chain data"
        rm -rf /var/lib/grandine/ephemery/beacon
        if [[ "${EMBEDDED_VC}" = "true" ]]; then
          echo "Removing the old slashing protection DB of the embedded Grandine validator client"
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
    __grandine+=" --grandine-configuration-directory=${config_dir_path} --grandine-network=custom"
  else
    __grandine+=" --grandine-network=${NETWORK}"
  fi

  case "${CL_NODE_TYPE}" in
    archive)
      echo "Grandine archive node without history pruning"
      __grandine+=" --grandine-back-sync --grandine-archive-storage"
      ;;
    pruned)
      ;;
    aggressive-pruned)
      __grandine+=" --grandine-prune-storage"
      ;;
    full)
      __grandine+=" --grandine-back-sync"
      ;;
    *)
      echo "ERROR: The node type ${CL_NODE_TYPE} is not known to Eth Docker's Grandine implementation."
      sleep 30
      exit 1
      ;;
  esac

# Check whether we should rapid sync
  if [[ -n "${CHECKPOINT_SYNC_URL}" ]]; then
    __grandine+=" --grandine-checkpoint-sync-url=${CHECKPOINT_SYNC_URL}"
    echo "Grandine checkpoint sync enabled"
  fi

# Check whether we should send stats to beaconcha.in
  if [[ -n "${BEACON_STATS_API}" ]]; then
    __grandine+=" --grandine-remote-metrics-url https://beaconcha.in/api/v1/client/metrics?apikey=${BEACON_STATS_API}&machine=${BEACON_STATS_MACHINE}"
    echo "Grandine beacon stats API enabled"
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
    __mev_boost=" --grandine-builder-url ${MEV_NODE:-http://mev-boost:18550}"
    echo "Grandine MEV Boost enabled"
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
          __mev_factor=" --grandine-default-builder-boost-factor 0"
          echo "Build blocks locally, use ePBS builders as fallback. EPBS_BUILD_FACTOR is ${build_factor}."
          ;;
        always)
          __mev_factor=" --grandine-default-builder-boost-factor 18446744073709551615"
          echo "Always prefer ePBS builder blocks, EPBS_BUILD_FACTOR always"
          ;;
        "")
          __mev_factor=""
          echo "Use default --grandine-default-builder-boost-factor"
          ;;
        *)
          if [[ "${build_factor}" =~ ^[1-9][0-9]{0,19}$ ]]; then
            # Compare as text, bash arithmetic cannot hold uint64. Equal length makes this a numeric comparison
            # shellcheck disable=SC2071
            if [[ ${#build_factor} -eq 20 && "${build_factor}" > "18446744073709551615" ]]; then
              echo "EPBS_BUILD_FACTOR ${build_factor} exceeds the 64-bit maximum, capping it to 18446744073709551615"
              build_factor=18446744073709551615
            fi
            __mev_factor=" --grandine-default-builder-boost-factor ${build_factor}"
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
          __mev_factor+=" --grandine-default-builder-min-bid ${min_bid_gwei}"
        else
          echo "WARNING: EPBS_MIN_BID has an invalid value of \"${EPBS_MIN_BID}\", ignoring"
        fi
      fi
      # Compose keeps the newlines of a multi-line EPBS_BUILDER_URLS, which would create an empty entry from "url,<newline>"
      builder_urls="${EPBS_BUILDER_URLS//[[:space:]]/}"
      if [[ -n "${builder_urls}" ]]; then
        __mev_factor+=" --grandine-payload-builder-urls ${builder_urls}"
      fi
    else
      __mev_factor=" --grandine-default-builder-boost-factor 0"
      echo "Build blocks locally, use ePBS builders as fallback"
    fi
  else
    __mev_factor=""
  fi
  __grandine+="${__mev_boost}${__mev_factor}"

  if [[ "${IPV6}" = "true" ]]; then
    echo "Configuring Grandine to listen on IPv6 ports"
    __grandine+=" --grandine-listen-address-ipv6 :: --grandine-libp2p-port-ipv6 ${CL_P2P_PORT:-9000} --grandine-discovery-port-ipv6 ${CL_P2P_PORT:-9000} \
  --grandine-quic-port-ipv6 ${CL_QUIC_PORT:-9001}"
  fi

# Check whether we should enable doppelganger protection
  if [[ "${EMBEDDED_VC}" = "true" && "${DOPPELGANGER}" = "true" ]]; then
    __grandine+=" --grandine-detect-doppelgangers"
    echo "Grandine Doppelganger protection enabled"
  fi

# Web3signer URL
  if [[ "${EMBEDDED_VC}" = "true" && "${WEB3SIGNER}" = "true" ]]; then
    __grandine+=" --grandine-web3signer-urls ${W3S_NODE}"
    while true; do
      if curl -s -m 5 "${W3S_NODE}" &> /dev/null; then
          echo "web3signer is up, starting Grandine"
          break
      else
          echo "Waiting for web3signer to be reachable..."
          sleep 5
      fi
    done
  fi

  if [[ "${EMBEDDED_VC}" = "true" && "${DEFAULT_GRAFFITI}" != "true" ]]; then
    __grandine_graffiti_args=(--grandine-graffiti "${GRAFFITI}")
  fi

# Traces
  if [[ "${COMPOSE_FILE}" =~ (grafana\.yml|grafana-rootless\.yml) ]]; then
    __grandine+=" --grandine-telemetry-metrics-url http://tempo:4317 --grandine-telemetry-service-name grandine --grandine-telemetry-level ${LOG_LEVEL:-info}"
  # These may become default in future. Here so Grandine doesn't murder itself in the meantime
    export OTEL_TRACES_SAMPLER=parentbased_traceidratio
    export OTEL_TRACES_SAMPLER_ARG=0.01
    export OTEL_EXPORTER_OTLP_INSECURE=true
  export OTEL_EXPORTER_OTLP_PROTOCOL=grpc
  fi

  __grandine+=" ${CL_EXTRAS}"
  # VC_EXTRAS belongs to a separate VC unless Grandine runs its embedded one
  if [[ "${EMBEDDED_VC}" = "true" ]]; then
    __grandine+=" ${VC_EXTRAS}"
  fi
  echo "Grandine plugin will be launched with these parameters: ${__grandine}" "${__grandine_graffiti_args[@]}"
else
  __grandine=""
  __grandine_graffiti_args=()
fi

# Remove when Nethermind drops Patricia support
# Set by "ethd migrate-nethermind". Nethermind exits when the import is done, and restarts on FlatDB
__migrate=""
if [[ -f /var/lib/nethermind/migrate-flatdb ]]; then
  rm -f /var/lib/nethermind/migrate-flatdb  # Remove first, so a failed migration doesn't loop
  echo "Migrating Nethermind database to FlatDB. Nethermind will stop when done, and restart on FlatDB."
  __migrate="--FlatDb.ImportFromPruningTrieState=true --FlatDb.DropPruningTrieState=true"
fi

__strip_empty_args "$@"
set -- "${__args[@]}"

# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
exec "$@" ${__datadir} ${__network} ${__prune} ${__ere} ${__grandine} "${__grandine_graffiti_args[@]}" ${__migrate} ${EL_EXTRAS}
