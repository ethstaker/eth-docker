#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R ethrex:ethrex /var/lib/ethrex
  exec gosu ethrex "${BASH_SOURCE[0]}" "$@"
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


if [[ -d /var/lib/ethrex/ee-secret ]]; then
  rm -rf /var/lib/ethrex/ee-secret/  # Remove legacy dir
fi

if [[ -n "${JWT_SECRET}" ]]; then
  echo -n "${JWT_SECRET}" > /var/lib/ee-secret/jwtsecret
  echo "JWT secret was supplied in .env"
fi

if [[ ! -f /var/lib/ee-secret/jwtsecret ]]; then
  echo "Generating JWT secret"
  secret1=$(head -c 8 /dev/urandom | od -A n -t u8 | tr -d '[:space:]' | sha256sum | head -c 32)
  secret2=$(head -c 8 /dev/urandom | od -A n -t u8 | tr -d '[:space:]' | sha256sum | head -c 32)
  echo -n "${secret1}""${secret2}" > /var/lib/ee-secret/jwtsecret
fi

if [[ -O /var/lib/ee-secret ]]; then
  # In case someone specifies JWT_SECRET but it's not a distributed setup
  chmod 777 /var/lib/ee-secret
fi
if [[ -O /var/lib/ee-secret/jwtsecret ]]; then
  chmod 666 /var/lib/ee-secret/jwtsecret
fi

config_dir_path=""
if [[ "${NETWORK}" = "ephemery" ]]; then
  config_dir_path="$(ephemery-config.sh /var/lib/ethrex/testnet/ephemery)"
  # A new iteration has a new genesis, and the chain data of the old one is for a dead chain.
  # testnet holds the Ephemery configs and stays.
  __iteration="$(basename "$(dirname "${config_dir_path}")")"
  if [[ -f /var/lib/ethrex/ephemery-iteration ]]; then
    __old_iteration="$(cat /var/lib/ethrex/ephemery-iteration)"
    if [[ ! "${__old_iteration}" = "${__iteration}" ]]; then
      echo "Ephemery reset from ${__old_iteration} to ${__iteration}, removing the old chain data"
      find /var/lib/ethrex -mindepth 1 -maxdepth 1 ! -name testnet ! -name ephemery-iteration -exec rm -rf {} +
    fi
  fi
  echo "${__iteration}" > /var/lib/ethrex/ephemery-iteration
elif [[ "${NETWORK}" =~ ^https?:// ]]; then
  echo "Custom testnet at ${NETWORK}"
  repo=$(awk -F'/tree/' '{print $1}' <<< "${NETWORK}")
  branch=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f1)
  config_dir=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f2-)
  echo "This appears to be the ${repo} repo, branch ${branch} and config directory ${config_dir}."
  if [[ ! -d "/var/lib/ethrex/testnet/${config_dir}" ]]; then
    mkdir -p /var/lib/ethrex/testnet
    cd /var/lib/ethrex/testnet
    git init --initial-branch="${branch}"
    git remote add origin "${repo}"
    git config core.sparseCheckout true
    echo "${config_dir}" > .git/info/sparse-checkout
    git pull origin "${branch}"
  fi
  config_dir_path="/var/lib/ethrex/testnet/${config_dir}"
fi
if [[ -n "${config_dir_path}" ]]; then
  if [[ -f "${config_dir_path}/enodes.yaml" ]]; then
    bootnodes="$(awk -F'- ' '!/^#/ && NF>1 { split($2, a, /[ \t#]/); if (a[1] != "") printf (first++ ? "," : "") a[1] } END { print "" }' "${config_dir_path}/enodes.yaml")"
  else
    bootnodes="$(paste -sd, "${config_dir_path}/enodes.txt")"
  fi
  __network="--network ${config_dir_path}/genesis.json --bootnodes ${bootnodes}"
else
  __network="--network ${NETWORK}"
fi

case "${NODE_TYPE}" in
  archive)
    echo "Ethrex archive node without pruning"
    # The snapshots are sparse, and the mode can't change once the archive exists. Sparse serves all historical RPC calls
    __archive="--storage-backend ethrexdb --archive --archive.mode sparse"
    __sync="--syncmode full ${__archive} --archive.bulk-ingest"
    ;;
  full)
    echo "Ethrex full node without history expiry, using full sync from genesis"
    __sync="--syncmode full"
    ;;
  pre-merge-expiry)
    echo "Ethrex minimal node with pre-merge history expiry and snap sync"
    __sync="--syncmode snap --history.chain postmerge"
    ;;
  rolling-expiry)
    echo "Ethrex minimal node with snap sync. Blocks since the sync are kept, and do not expire"
    __sync="--syncmode snap"
    ;;
  custom)
    echo "Ethrex default block retention; adjust as desired by \"EL_EXTRAS\" in \".env\""
    __sync=""
    ;;
  use-cl-zkproofs)
    echo "ERROR: The node type ${NODE_TYPE} is designed to not run an execution layer client"
    echo "Remove \"ethrex.yml\" from configuration, or change the node type"
    sleep 30
    exit 1
    ;;
  *)
    echo "ERROR: The node type ${NODE_TYPE} is not known to Eth Docker's Ethrex implementation."
    sleep 30
    exit 1
    ;;
esac

# Amount of block history to restore with the snapshot. Snapshots are only published for mainnet
case "${ETHREX_SNAPSHOT}" in
  ""|false) __history="";;
  true) __history="all";;
  *) __history="${ETHREX_SNAPSHOT}";;
esac

# Restore a snapshot if this is a fresh sync, or continue an interrupted restore. The container restarts when it is done
if [[ "${NODE_TYPE}" = "archive" && "${NETWORK}" = "mainnet" ]]; then
  if [[ -d /var/lib/ethrex/mainnet/.snapshot_sync && -z "${__history}" ]]; then
    echo "ERROR: An Ethrex snapshot restore was interrupted, and \"ETHREX_SNAPSHOT\" is now disabled in \".env\""
    echo "Set it again to continue the restore, or run \"./ethd resync-execution\" to sync without a snapshot"
    sleep 30
    exit 1
  fi
  if [[ -n "${__history}" ]] \
      && [[ -d /var/lib/ethrex/mainnet/.snapshot_sync || ! -f /var/lib/ethrex/mainnet/ethrexdb.dat ]]; then
    echo "Restoring Ethrex archive snapshot with block history \"${__history}\""
# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
    exec ethrex archive snapshot-sync --manifest-url https://snapshots.ethrex.xyz/mainnet/v1/manifest.json \
      ${__network} --datadir /var/lib/ethrex ${__archive} --history "${__history}"
  fi
fi

__strip_empty_args "$@"
set -- "${__args[@]}"

# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
exec "$@" ${__network} ${__sync} ${EL_EXTRAS}
