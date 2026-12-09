#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R geth:geth /var/lib/geth
  exec su-exec geth docker-entrypoint.sh "$@"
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


__download_ere_files() {
# Copyright (c) 2025 Status Research & Development GmbH and 2026 Eth Docker maintainers.
# Licensed under either of:
# - Apache License, version 2.0
# - MIT license
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

# Usage: __download_ere_files <download_url> <download_path>

  local download_url
  local download_dir
  local base_url
  local completed
  local percent
  local total_files
  local aria_pid

  if [[ $# -ne 2 ]]; then
    echo "__download_ere_files called without <download_url> <download_path>. This is a bug."
    exit 70
  fi

  download_url="$1"
  download_dir="$2"

  mkdir -p "${download_dir}"
  pushd "${download_dir}" > /dev/null || { echo "Could not change directory to ${download_dir}. This is a bug."; exit 70; }

  # 🔧 Normalize base URL (handle trailing slash)
  case "${download_url}" in
    */)           base_url="${download_url%/}" ;;
    *)            base_url="${download_url}" ;;
  esac

  curl -fsS -O "${base_url}/urls.txt"
  total_files=$(wc -l < urls.txt)
  aria2c -x 8 -j 5 -c -i urls.txt \
    --dir="." \
    --console-log-level=warn \
    --quiet=true \
    --summary-interval=0 \
    --continue=true \
    > /dev/null 2>&1 &

  aria_pid=$!

  echo "Downloading EraE history files"
  echo "📥 Starting download of ${total_files} files..."
  while kill -0 "${aria_pid}" 2> /dev/null; do
    completed=$(find . -type f \( -name '*.erae' -o -name '*.ere' \) | wc -l)
    percent=$(awk "BEGIN { printf \"%.1f\", (${completed}/${total_files})*100 }")
    echo "📦 Download Progress: ${percent}% complete (${completed} / ${total_files} files)"
    sleep 10
  done

  wait "${aria_pid}" && exitstatus=0 || exitstatus=$?
  if [[ "${exitstatus}" -ne 0 ]]; then
    echo "EraE download failed with exit code ${exitstatus}"
    exit "${exitstatus}"
  fi

  completed=$(find . -type f \( -name '*.erae'  -o -name '*.ere' \) | wc -l)
  echo "📦 Download Progress: 100% complete (${completed} / ${total_files} files)"

  echo "✅ All files downloaded to: ${download_dir}"

  echo "Verifying checksums"
  curl -fsS -O "${base_url}/checksums.txt"
  curl -fsS -O "${base_url}/checksums_sha256.txt"
  sha256sum -c checksums_sha256.txt --ignore-missing
  echo "✅ All checksums verified"

  popd > /dev/null
}


if [[ -n "${JWT_SECRET}" ]]; then
  echo -n "${JWT_SECRET}" > /var/lib/geth/ee-secret/jwtsecret
  echo "JWT secret was supplied in .env"
fi

if [[ ! -f /var/lib/geth/ee-secret/jwtsecret ]]; then
  echo "Generating JWT secret"
  __secret1=$(head -c 8 /dev/urandom | od -A n -t u8 | tr -d '[:space:]' | sha256sum | head -c 32)
  __secret2=$(head -c 8 /dev/urandom | od -A n -t u8 | tr -d '[:space:]' | sha256sum | head -c 32)
  echo -n "${__secret1}""${__secret2}" > /var/lib/geth/ee-secret/jwtsecret
fi

if [[ -O /var/lib/geth/ee-secret ]]; then
  # In case someone specifies JWT_SECRET but it's not a distributed setup
  chmod 777 /var/lib/geth/ee-secret
fi
if [[ -O /var/lib/geth/ee-secret/jwtsecret ]]; then
  chmod 666 /var/lib/geth/ee-secret/jwtsecret
fi

__ancient=""

if [[ -n "${ANCIENT_DIR}" && ! "${ANCIENT_DIR}" = ".nada" ]]; then
  echo "Using separate ancient directory at ${ANCIENT_DIR}."
  __ancient="--datadir.ancient /var/lib/ancient"
fi

config_dir_path=""
if [[ "${NETWORK}" = "ephemery" ]]; then
  config_dir_path="$(ephemery-config.sh /var/lib/geth/testnet/ephemery)"
  # A new iteration has a new genesis, and the chain data of the old one is for a dead chain
  __iteration="$(basename "$(dirname "${config_dir_path}")")"
  if [[ -d /var/lib/geth/geth/chaindata/ && -f /var/lib/geth/ephemery-iteration ]]; then
    __old_iteration="$(cat /var/lib/geth/ephemery-iteration)"
    if [[ ! "${__old_iteration}" = "${__iteration}" ]]; then
      echo "Ephemery reset from ${__old_iteration} to ${__iteration}, removing the old chain data"
      rm -rf /var/lib/geth/geth/chaindata /var/lib/geth/geth/nodes
      # A separate ancient dir holds the old chain's freezer, which Geth rejects as a genesis mismatch
      if [[ -n "${__ancient}" ]]; then
        find /var/lib/ancient -mindepth 1 -maxdepth 1 -exec rm -rf {} +
      fi
    fi
  fi
elif [[ "${NETWORK}" =~ ^https?:// ]]; then
  echo "Custom testnet at ${NETWORK}"
  repo=$(awk -F'/tree/' '{print $1}' <<< "${NETWORK}")
  branch=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f1)
  config_dir=$(awk -F'/tree/' '{print $2}' <<< "${NETWORK}" | cut -d'/' -f2-)
  echo "This appears to be the ${repo} repo, branch ${branch} and config directory ${config_dir}."
  if [[ ! -d "/var/lib/geth/testnet/${config_dir}" ]]; then
    mkdir -p /var/lib/geth/testnet
    cd /var/lib/geth/testnet
    git init --initial-branch="${branch}"
    git remote add origin "${repo}"
    git config core.sparseCheckout true
    echo "${config_dir}" > .git/info/sparse-checkout
    git pull origin "${branch}"
  fi
  config_dir_path="/var/lib/geth/testnet/${config_dir}"
fi
if [[ -n "${config_dir_path}" ]]; then
  if [[ -f "${config_dir_path}/enodes.yaml" ]]; then
    bootnodes="$(awk -F'- ' '!/^#/ && NF>1 { split($2, a, /[ \t#]/); if (a[1] != "") printf (first++ ? "," : "") a[1] } END { print "" }' "${config_dir_path}/enodes.yaml")"
  else
    bootnodes="$(paste -sd, "${config_dir_path}/enodes.txt")"
  fi
  networkid="$(jq -r '.config.chainId' "${config_dir_path}/genesis.json")"
  __network="--bootnodes=${bootnodes} --networkid=${networkid}"
  if [[ ! -d /var/lib/geth/geth/chaindata/ ]]; then
    # shellcheck disable=SC2086
    geth init --datadir /var/lib/geth ${__ancient} "${config_dir_path}/genesis.json"
  fi
  if [[ -n "${__iteration:-}" ]]; then
    echo "${__iteration}" > /var/lib/geth/ephemery-iteration
  fi
else
  __network="--${NETWORK}"
fi

# New or old datadir
if [[ -d /var/lib/goethereum/geth/chaindata ]]; then
  __datadir="--datadir /var/lib/goethereum"
else
  __datadir="--datadir /var/lib/geth"
fi

# Set verbosity
shopt -s nocasematch
case ${LOG_LEVEL} in
  error)
    __verbosity="--verbosity 1"
    ;;
  warn)
    __verbosity="--verbosity 2"
    ;;
  info)
    __verbosity="--verbosity 3"
    ;;
  debug)
    __verbosity="--verbosity 4"
    ;;
  trace)
    __verbosity="--verbosity 5"
    ;;
  *)
    echo "LOG_LEVEL ${LOG_LEVEL} not recognized"
    __verbosity=""
    ;;
esac

case "${NODE_TYPE}" in
  archive)
    echo "Geth archive node without pruning"
    if [[ ! -d /var/lib/geth/geth/chaindata && ! -d /var/lib/goethereum/geth/chaindata ]]; then
      touch /var/lib/geth/path-archive
    fi
    if [[ -f /var/lib/geth/path-archive ]]; then
      __prune="--syncmode=full --state.scheme=path --history.state=0"
    else
      __prune="--syncmode=full --gcmode=archive"
    fi
    ;;
  full)
    echo "Geth full node without history expiry"
    __prune=""
    ;;
  pre-merge-expiry )
    case "${NETWORK}" in
      mainnet|sepolia)
         echo "Geth minimal node with pre-merge history expiry"
        __prune="--history.chain postmerge"
        ;;
      *)
        echo "There is no pre-merge history for ${NETWORK} network, \"pre-merge-expiry\" has no effect."
        __prune=""
        ;;
    esac
    ;;
  pre-prague-expiry)
    case "${NETWORK}" in
      mainnet|sepolia|hoodi)
         echo "Geth minimal node with pre-Prague history expiry"
        __prune="--history.chain postprague"
        ;;
      *)
        echo "There is no pre-Prague history for ${NETWORK} network, \"pre-prague-expiry\" has no effect."
        __prune=""
        ;;
    esac
    ;;
  pre-osaka-expiry)
    case "${NETWORK}" in
      mainnet|sepolia|hoodi)
         echo "Geth minimal node with pre-Osaka history expiry"
        __prune="--history.chain postosaka"
        ;;
      *)
        echo "There is no pre-Osaka history for ${NETWORK} network, \"pre-osaka-expiry\" has no effect."
        __prune=""
        ;;
    esac
    ;;
  stakewise-expiry)
    case "${NETWORK}" in
      mainnet)
        echo "Geth minimal node with Stakewise history expiry"
        __prune="--history.chain 25900000:0x2f9b90496c4accc7b18b0b162237478e0b0640b429ade1b5024635976b9f1fc9"
        ;;
      hoodi)
        echo "Geth minimal node with Stakewise history expiry"
        __prune="--history.chain 3580000:0x348a6d3910618b07365d0b994171d39a0e9859899230bd0a087386590eb21035"
        ;;
      *)
        echo "There is no Stakewise expiry config for ${NETWORK} network, \"stakewise-expiry\" has no effect."
        __prune=""
        ;;
    esac
    ;;
  rolling-expiry)
    echo "ERROR: Geth does not support rolling-expiry yet, or Eth Docker doesn't know how to configure it."
    echo "Until it does, set \"EL_NODE_TYPE=pre-osaka-expiry\" in \".env\""
    sleep 30
    exit 1
    ;;
  custom)
    echo "Geth default block retention; adjust as desired by \"EL_EXTRAS\" in \".env\""
    __prune=""
    ;;
  use-cl-zkproofs)
    echo "ERROR: The node type ${NODE_TYPE} is designed to not run an execution layer client"
    echo "Remove \"geth.yml\" from configuration, or change the node type"
    sleep 30
    exit 1
    ;;
  *)
    echo "ERROR: The node type ${NODE_TYPE} is not known to Eth Docker's Geth implementation."
    sleep 30
    exit 1
    ;;
esac

# EraE import
if [[ -n "${ERE_URL}" && ! -f /var/lib/geth/ere-import-complete && ! "${NETWORK}" =~ ^https?:// \
    && ! "${NETWORK}" = "ephemery" ]]; then  # Fresh sync and named network
  if [[ "${NODE_TYPE}" =~ ^(full|archive|custom)$ ]]; then
    echo "Starting EraE history import from ${ERE_URL}"
    if [[ ! -f /var/lib/geth/ere-download-complete ]]; then
      __download_ere_files "${ERE_URL}" /var/lib/geth/ere
      touch /var/lib/geth/ere-download-complete
    fi
    # Rename legacy erae files. This can be removed once pandaops publishes .ere
    find /var/lib/geth/ere -type f -name '*.erae' -exec sh -c '
      for f; do
        mv -- "$f" "${f%.erae}-noproofs.ere"
      done
    ' sh {} +
    # shellcheck disable=SC2086
    geth --datadir /var/lib/geth ${__ancient} ${__network} import-history --era.format ere /var/lib/geth/ere
    touch /var/lib/geth/ere-import-complete
    rm -rf /var/lib/geth/ere
  else
    echo "Geth is neither a full nor archive node, it uses ${NODE_TYPE}. Skipping EraE import."
  fi
fi

# Traces
if [[ "${COMPOSE_FILE}" =~ (grafana\.yml|grafana-rootless\.yml) ]]; then
  __trace="--rpc.telemetry=true --rpc.telemetry.endpoint http://tempo:4318 --rpc.telemetry.instance-id geth --rpc.telemetry.sample-ratio 0.1"
  export OTEL_EXPORTER_OTLP_INSECURE=true
else
  __trace=""
fi

__strip_empty_args "$@"
set -- "${__args[@]}"

# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
if [[ -f /var/lib/geth/prune-marker ]]; then
  rm -f /var/lib/geth/prune-marker
  if [[ "${NODE_TYPE}" = "archive" ]]; then
    echo "Geth is an archive node. Not attempting to prune: Aborting."
    exit 1
  fi
# Word splitting is desired for the command line parameters
# shellcheck disable=SC2086
  exec "$@" ${__datadir} ${__ancient} ${__network} ${__prune} ${EL_EXTRAS} prune-history
elif [[ -f /var/lib/geth/migrate-v2 ]]; then
  rm -f /var/lib/geth/migrate-v2
  exec geth db pebble-upgrade ${__datadir} ${__ancient} ${__network}
else
  exec "$@" ${__datadir} ${__ancient} ${__network} ${__prune} ${__trace} ${__verbosity} ${EL_EXTRAS}
fi
