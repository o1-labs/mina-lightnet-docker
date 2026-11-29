#!/usr/bin/env bash

# Prints the minimina network spec of the container's network, from the
# container's environment (NETWORK_TYPE, RUN_ARCHIVE_NODE, LOG_LEVEL,
# SLOT_TIME, POSTGRES_DB, HARDFORK_*). spinup-testnet.sh creates the network
# from it.
#
# Ports are those of the network mina-local-network.sh used to start:
#   single-node: one daemon, GraphQL on 3085; mina-archive on 3089
#   multi-node:  seed 3101, whales 4001 and 4006, fish 5001, plain node 6001,
#                snark coordinator 7001 (GraphQL ports)
# and the services: accounts manager on 8181, Archive-Node-API on 8282.

set -euo pipefail
# a failure in $(...) stops the script too
shopt -s inherit_errexit

NETWORK_TYPE="${NETWORK_TYPE:-single-node}"
RUN_ARCHIVE_NODE="${RUN_ARCHIVE_NODE:-true}"
LOG_LEVEL="${LOG_LEVEL:-Trace}"
SLOT_TIME="${SLOT_TIME:-20000}"
POSTGRES_DB="${POSTGRES_DB:-archive}"
# The accounts of the genesis ledger and their key files (see the Dockerfile).
LIGHTNET_DIR="${LIGHTNET_DIR:-${HOME}/lightnet}"
# The profile the image's daemon runs with: the one the image wrote, else the deb's.
PROFILE="${PROFILE:-$(cat /etc/coda/build_config/PROFILE 2>/dev/null || echo devnet)}"
# Hard fork mode: HARDFORK_IN (30m, 1h, 1800s; a bare number is minutes) or
# HARDFORK_AT (an RFC 3339 date) plans a fork of the network to the postfork
# binaries, by default the image's own (a fork to the same version).
HARDFORK_IN="${HARDFORK_IN:-}"
HARDFORK_AT="${HARDFORK_AT:-}"
HARDFORK_TX_END_BEFORE="${HARDFORK_TX_END_BEFORE:-}"
HARDFORK_GENESIS_DELTA="${HARDFORK_GENESIS_DELTA:-}"
HARDFORK_POSTFORK_BIN_PATH="${HARDFORK_POSTFORK_BIN_PATH:-$(dirname "$(command -v mina)")}"
# k of the lightnet profile; the devnet profile's 290 would put the earliest
# fork about 1 h 45 min after the start
HARDFORK_K=30
# The image's own builds; empty: minimina installs its release.
ACCOUNTS_MANAGER_BIN="${ACCOUNTS_MANAGER_BIN-$(command -v accounts-manager || true)}"
ARCHIVE_NODE_API_BIN="${ARCHIVE_NODE_API_BIN-$(command -v mina-archive-node-graphql || true)}"

bin() {
  if [[ -n "${1}" ]]; then
    echo "bin = \"${1}\""
  fi
}

die() {
  echo "lightnet-spec.sh: $*" >&2
  exit 1
}

# HARDFORK_IN as seconds
duration_seconds() {
  local value="${1}"
  if [[ "${value}" =~ ^([0-9]+)([smh]?)$ ]]; then
    local number="${BASH_REMATCH[1]}"
    case "${BASH_REMATCH[2]}" in
    s) echo "${number}" ;;
    h) echo $((number * 3600)) ;;
    *) echo $((number * 60)) ;;
    esac
  else
    die "HARDFORK_IN='${value}' is not a duration: use 30m, 1h, 1800s or a number of minutes"
  fi
}

# the [hardfork] `at` of HARDFORK_IN or HARDFORK_AT: the slot_chain_end
hardfork_at() {
  if [[ -n "${HARDFORK_IN}" && -n "${HARDFORK_AT}" ]]; then
    die "set HARDFORK_IN or HARDFORK_AT, not both"
  fi
  if [[ -n "${HARDFORK_IN}" ]]; then
    local seconds
    seconds=$(duration_seconds "${HARDFORK_IN}")
    # the first slot at or after HARDFORK_IN from the genesis (the first start)
    echo "{ slot = $(((seconds * 1000 + SLOT_TIME - 1) / SLOT_TIME)) }"
  else
    echo "\"${HARDFORK_AT}\""
  fi
}

for setting in HARDFORK_TX_END_BEFORE HARDFORK_GENESIS_DELTA; do
  if [[ -n "${!setting}" && ! "${!setting}" =~ ^[0-9]+$ ]]; then
    die "${setting}='${!setting}' is not a number of slots"
  fi
done

cat <<EOF
profile = "${PROFILE}"
log_level = "${LOG_LEVEL}"

# block producers and libp2p keys: the same on every start
[keys]
seed = "lightnet"

[ledger]
# the 1000 prefunded accounts, with their private keys
file = "${LIGHTNET_DIR}/accounts.json"

[runtime_config.proof]
block_window_duration_ms = ${SLOT_TIME}
EOF

if [[ -n "${HARDFORK_IN}${HARDFORK_AT}" ]]; then
  AT=$(hardfork_at)
  cat <<EOF

[runtime_config.genesis]
k = ${HARDFORK_K}

# a fork to the postfork binaries; spinup-testnet.sh drives it
[hardfork]
mode = "manual"
at = ${AT}
EOF
  if [[ -n "${HARDFORK_TX_END_BEFORE}" ]]; then
    echo "tx_end_before = ${HARDFORK_TX_END_BEFORE}"
  fi
  if [[ -n "${HARDFORK_GENESIS_DELTA}" ]]; then
    echo "genesis_slot_delta = ${HARDFORK_GENESIS_DELTA}"
  fi
  cat <<EOF

[hardfork.postfork]
bin_path = "${HARDFORK_POSTFORK_BIN_PATH}"
EOF
fi

if [[ "${NETWORK_TYPE}" == "single-node" ]]; then
  GRAPHQL_NODE="single-node"
  cat <<EOF

# seed, block producer and snark worker in one daemon
[[nodes]]
role = "standalone"
name = "single-node"
client_port = 3084
EOF
else
  GRAPHQL_NODE="whale_1"
  cat <<EOF

[[nodes]]
role = "seed"
name = "seed"
client_port = 3100

[[nodes]]
role = "block-producer"
name = "whale_0"
client_port = 4000

[[nodes]]
role = "block-producer"
name = "whale_1"
client_port = 4005

[[nodes]]
role = "block-producer"
name = "fish_0"
client_port = 5000
balance = "65500"

[[nodes]]
role = "plain"
name = "node_0"
client_port = 6000

[[nodes]]
role = "snark-coordinator"
name = "snark_coordinator"
client_port = 7000
workers = 2
EOF
fi

if [[ "${RUN_ARCHIVE_NODE}" == "true" ]]; then
  cat <<EOF

[[nodes]]
role = "archive"
name = "archive"
database = "${POSTGRES_DB}"
archive_port = 3089
EOF
  if [[ "${NETWORK_TYPE}" != "single-node" ]]; then
    echo "client_port = 3110"
  fi
  cat <<EOF

[[nodes]]
role = "archive-node-api"
name = "archive-node-api"
client_port = 8282
$(bin "${ARCHIVE_NODE_API_BIN}")
EOF
fi

cat <<EOF

# o1js Lightnet.acquireKeyPair: hands out the accounts of [ledger] file
[[nodes]]
role = "accounts-manager"
name = "accounts-manager"
client_port = 8181
node = "${GRAPHQL_NODE}"
keys = "${LIGHTNET_DIR}/key-pairs"
$(bin "${ACCOUNTS_MANAGER_BIN}")
EOF
