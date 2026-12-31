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
    echo "Ethrex does not support running an archive node; or Eth Docker doesn't know how"
    sleep 30
    exit 1
    ;;
  full)
    case ${NETWORK} in
      mainnet|sepolia)
        echo "Ethrex does not support full sync on ${NETWORK}. Running a snap sync node with best-effort backfill"
        echo "On mainnet, Ethrex can backfill to the Byzantium hard fork, not to genesis"
        __sync="--syncmode snap --history.chain all --history.retention all"
        ;;
      *)
        echo "There is no pre-merge history for ${NETWORK} network, running a full sync as requested"
        # Without an explicit retention, Ethrex defaults to rolling expiry
        __sync="--syncmode full --history.retention all"
        ;;
    esac
    ;;
  pre-merge-expiry)
    echo "Ethrex minimal node with pre-merge history expiry and snap sync"
    __sync="--syncmode snap --history.chain postmerge --history.retention all"
    ;;
  rolling-expiry)
    # cl-window is 33,024 epochs. It conflicts with --history.chain, so there is no backfill
    echo "Ethrex minimal node with rolling history expiry, keeps ~5 months"
    __sync="--syncmode snap --history.retention cl-window"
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

__strip_empty_args "$@"
set -- "${__args[@]}"

# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
exec "$@" ${__network} ${__sync} ${EL_EXTRAS}
