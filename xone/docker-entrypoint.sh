#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R xone:xone /var/lib/xone
  exec gosu xone "${BASH_SOURCE[0]}" "$@"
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

if [[ -n "${MAX_BLOBS:-}" ]]; then
  echo "WARNING: MAX_BLOBS is set to ${MAX_BLOBS}, but xOne cannot limit blobs in built blocks; or Eth Docker doesn't know how. Ignoring it."
fi

case "${LOG_LEVEL:-info}" in
  error) __verbosity="--verbosity 1" ;;
  warn) __verbosity="--verbosity 2" ;;
  debug) __verbosity="--verbosity 4" ;;
  trace) __verbosity="--verbosity 5" ;;
  *) __verbosity="--verbosity 3" ;;
esac

config_dir_path=""
if [[ "${NETWORK}" = "ephemery" ]]; then
  config_dir_path="$(ephemery-config.sh /var/lib/xone/testnet/ephemery)"
  # A new iteration has a new genesis, and the chain data of the old one is for a dead chain.
  # testnet holds the Ephemery configs and stays.
  __iteration="$(basename "$(dirname "${config_dir_path}")")"
  if [[ -f /var/lib/xone/ephemery-iteration ]]; then
    __old_iteration="$(cat /var/lib/xone/ephemery-iteration)"
    if [[ ! "${__old_iteration}" = "${__iteration}" ]]; then
      echo "Ephemery reset from ${__old_iteration} to ${__iteration}, removing the old chain data"
      find /var/lib/xone -mindepth 1 -maxdepth 1 ! -name testnet ! -name ephemery-iteration -exec rm -rf {} +
    fi
  fi
  echo "${__iteration}" > /var/lib/xone/ephemery-iteration
elif [[ "${NETWORK}" =~ ^https?:// ]]; then
  echo "Custom testnet at ${NETWORK}"
  repo=$(awk -F'/tree/' '{print $1}' <<< "${NETWORK}")
  branch=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f1)
  config_dir=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f2-)
  echo "This appears to be the ${repo} repo, branch ${branch} and config directory ${config_dir}."
  if [[ ! -d "/var/lib/xone/testnet/${config_dir}" ]]; then
    mkdir -p /var/lib/xone/testnet
    cd /var/lib/xone/testnet
    git init --initial-branch="${branch}"
    git remote add origin "${repo}"
    git config core.sparseCheckout true
    echo "${config_dir}" > .git/info/sparse-checkout
    git pull origin "${branch}"
  fi
  config_dir_path="/var/lib/xone/testnet/${config_dir}"
fi
if [[ -n "${config_dir_path}" ]]; then
  if [[ -f "${config_dir_path}/enodes.yaml" ]]; then
    bootnodes="$(awk -F'- ' '!/^#/ && NF>1 { split($2, a, /[ \t#]/); if (a[1] != "") printf (first++ ? "," : "") a[1] } END { print "" }' "${config_dir_path}/enodes.yaml")"
  else
    bootnodes="$(paste -sd, "${config_dir_path}/enodes.txt")"
  fi
  networkid="$(jq -r '.config.chainId' "${config_dir_path}/genesis.json")"
  __network="--override.genesis ${config_dir_path}/genesis.json --networkid ${networkid} --bootnodes ${bootnodes}"
else
  case "${NETWORK}" in
    mainnet|sepolia|hoodi)
      __network="--chain ${NETWORK}"
      ;;
    *)
      echo "ERROR: xOne does not support the ${NETWORK} network; or Eth Docker doesn't know how"
      sleep 30
      exit 1
      ;;
  esac
fi

case "${NODE_TYPE}" in
  archive)
    echo "xOne archive node"
    __prune="--prune archive"
    ;;
  full)
    echo "xOne full node: every body and receipt is kept"
    __prune="--prune full"
    ;;
  pre-merge-expiry)
    __prune="--prune full"
    case "${NETWORK}" in
      mainnet|sepolia)
        echo "xOne full node with pre-merge history expiry and snap sync"
        # Snap sync never fetches pre-merge bodies and receipts; it only applies to an empty datadir.
        # Its pivot is the finalized block of this node's own consensus client: the first of a CL_NODE list.
        # With Prysm, CL_NODE is its gRPC address, so use its REST API
        if [[ "${COMPOSE_FILE:-}" =~ (^|:)prysm(-cl-only)?\.yml($|:) ]]; then
          __beacon="http://consensus:${CL_REST_PORT:-5052}"
        else
          __beacon="${CL_NODE%%,*}"
        fi
        __prune+=" --history.pre-merge drop --syncmode snap --snap.beacon ${__beacon}"
        ;;
      *)
        echo "There is no pre-merge history for ${NETWORK} network, \"pre-merge-expiry\" has no effect."
        ;;
    esac
    ;;
  rolling-expiry)
    echo "ERROR: xOne does not support rolling-expiry yet, or Eth Docker doesn't know how to configure it."
    echo "Until it does, set \"EL_NODE_TYPE=pre-merge-expiry\" in \".env\""
    sleep 30
    exit 1
    ;;
  custom)
    echo "xOne default block retention; adjust as desired by \"EL_EXTRAS\" in \".env\""
    __prune=""
    ;;
  use-cl-zkproofs)
    echo "ERROR: The node type ${NODE_TYPE} is designed to not run an execution layer client"
    echo "Remove \"xone.yml\" from configuration, or change the node type"
    sleep 30
    exit 1
    ;;
  *)
    echo "ERROR: The node type ${NODE_TYPE} is not known to Eth Docker's xOne implementation."
    sleep 30
    exit 1
    ;;
esac

if [[ "${IPV6:-false}" = "true" ]]; then
  echo "Configuring xOne to listen on IPv6 as well as IPv4"
  __ipv6="--p2p.addr ::"
else
  __ipv6=""
fi

# A private copy: xOne refuses a JWT secret that others can read, and the shared one is 666 for the CL
install -m 600 /var/lib/ee-secret/jwtsecret /var/lib/xone/jwtsecret

__strip_empty_args "$@"
set -- "${__args[@]}"

# Traces
if [[ "${COMPOSE_FILE:-}" =~ (grafana\.yml|grafana-rootless\.yml) ]]; then
  __trace="--tracing.otlp http://tempo:4318"
else
  __trace=""
fi

# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
exec "$@" ${__network} ${__prune} ${__ipv6} ${__trace} ${__verbosity} ${EL_EXTRAS}
