#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R lsconsensus:lsconsensus /var/lib/lodestar
  exec gosu lsconsensus docker-entrypoint.sh "$@"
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


if [[ ! -f /var/lib/lodestar/consensus/api-token.txt ]]; then
  token=api-token-0x$(head -c 8 /dev/urandom | od -A n -t u8 | tr -d '[:space:]' | sha256sum | head -c 32)$(head -c 8 /dev/urandom | od -A n -t u8 | tr -d '[:space:]' | sha256sum | head -c 32)
  echo "$token" > /var/lib/lodestar/consensus/api-token.txt
fi

if [[ -n "${JWT_SECRET}" ]]; then
  echo -n "${JWT_SECRET}" > /var/lib/lodestar/consensus/ee-secret/jwtsecret
  echo "JWT secret was supplied in .env"
fi

if [[ -O /var/lib/lodestar/consensus/ee-secret ]]; then
  # In case someone specifies JWT_SECRET but it's not a distributed setup
  chmod 777 /var/lib/lodestar/consensus/ee-secret
fi
if [[ -O /var/lib/lodestar/consensus/ee-secret/jwtsecret ]]; then
  chmod 666 /var/lib/lodestar/consensus/ee-secret/jwtsecret
fi

if [[ "${NETWORK}" =~ ^https?:// ]]; then
  echo "Custom testnet at ${NETWORK}"
  repo=$(awk -F'/tree/' '{print $1}' <<< "${NETWORK}")
  branch=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f1)
  config_dir=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f2-)
  echo "This appears to be the ${repo} repo, branch ${branch} and config directory ${config_dir}."
  if [[ ! -d "/var/lib/lodestar/consensus/testnet/${config_dir}" ]]; then
    mkdir -p /var/lib/lodestar/consensus/testnet
    cd /var/lib/lodestar/consensus/testnet
    git init --initial-branch="${branch}"
    git remote add origin "${repo}"
    git config core.sparseCheckout true
    echo "${config_dir}" > .git/info/sparse-checkout
    git pull origin "${branch}"
  fi
  config_dir_path="/var/lib/lodestar/consensus/testnet/${config_dir}"
  if [[ -f "${config_dir_path}/bootstrap_nodes.txt" ]]; then
    bootnodes="$(paste -sd, "${config_dir_path}/bootstrap_nodes.txt")"
  else
    bootnodes="$(awk -F'- ' '!/^#/ && NF>1 { split($2, a, /[ \t#]/); if (a[1] != "") printf (first++ ? "," : "") a[1] } END { print "" }' "${config_dir_path}/bootstrap_nodes.yaml")"
  fi
  __network="--paramsFile=${config_dir_path}/config.yaml --genesisStateFile=${config_dir_path}/genesis.ssz --bootnodes=${bootnodes} --network.connectToDiscv5Bootnodes --rest.namespace=*"
else
  __network="--network ${NETWORK}"
fi

# Check whether we should use MEV Boost
# Adjust RIGHT after each network's Glamsterdam hardfork
if [[ "${MEV_BOOST}" = "true" && "${NETWORK}" =~ ^(hoodi|mainnet)$ ]]; then
  __mev_boost="--builder --builder.url=${MEV_NODE:-http://mev-boost:18550}"
  echo "MEV Boost enabled"
else
  if [[ "${MEV_BOOST}" = "true" ]]; then
    echo "MEV_BOOST is true, but MEV Boost is not used on ${NETWORK}. Ignoring it."
  fi
  __mev_boost=""
fi

# Check whether we should send stats to beaconcha.in
if [[ -n "${BEACON_STATS_API}" ]]; then
  __beacon_stats="--monitoring.endpoint https://beaconcha.in/api/v1/client/metrics?apikey=${BEACON_STATS_API}&machine=${BEACON_STATS_MACHINE}"
  echo "Beacon stats API enabled"
else
  __beacon_stats=""
fi

case "${NODE_TYPE}" in
  archive)
    echo "Lodestar archive node without history pruning"
    __prune="--serveHistoricalState --chain.pruneHistory=false"
    ;;
  blob-archive)
    echo "Lodestar archive node without blob or history pruning"
    __prune="--chain.archiveBlobEpochs Infinity --serveHistoricalState --chain.pruneHistory=false"
    ;;
  full)
    __prune="--chain.pruneHistory=false"
    ;;
  pruned)
    echo "Lodestar pruned node"
    __prune="--chain.pruneHistory"
    ;;
  *)
    echo "ERROR: The node type ${NODE_TYPE} is not known to Eth Docker's Lodestar implementation."
    sleep 30
    exit 1
    ;;
esac

# Check whether we should rapid sync
if [[ -n "${CHECKPOINT_SYNC_URL}" ]]; then
  if [[ ! "${NODE_TYPE}" =~ archive$ ]]; then
    __checkpoint_sync="--checkpointSyncUrl=${CHECKPOINT_SYNC_URL}"
    echo "Checkpoint sync enabled"
  else
    echo "Lodestar does not support checkpoint sync for an archive node. Syncing from genesis."
    __checkpoint_sync=""
  fi
else
  __checkpoint_sync=""
fi

if [[ "${IPV6}" = "true" ]]; then
  echo "Configuring Lodestar to listen on IPv6 ports"
  echo "IPv6 ENR will be auto-discovered. Please make sure the v6 P2P ports are reachable \"from Internet\""
  __ipv6="--listenAddress 0.0.0.0 --listenAddress6 :: --port6 ${CL_P2P_PORT:-9000} --quicPort6 ${CL_QUIC_PORT:-9001}"
else
  __ipv6="--listenAddress 0.0.0.0"
fi

__strip_empty_args "$@"
set -- "${__args[@]}"

i=0
while true; do
  if [ -f /var/lib/lodestar/consensus/ee-secret/jwtsecret ]; then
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

# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
exec "$@" ${__ipv6} ${__network} ${__mev_boost} ${__beacon_stats} ${__checkpoint_sync} ${__prune} ${CL_EXTRAS}
