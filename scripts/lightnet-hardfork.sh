#!/usr/bin/env bash

# Hard fork mode: drives the fork lightnet-spec.sh plans ([hardfork], from
# HARDFORK_IN or HARDFORK_AT) and logs each phase. spinup-testnet.sh runs it
# in the background after `minimina network start`.
#
# Every few seconds it writes `minimina network hardfork status` to
# ${HARDFORK_STATUS_DIR}/status.json: nginx serves it at
# :8080/hardfork/status.json, and as the body of the 503 that GraphQL on :8080
# answers while no daemon does (the restart of the fork). After
# slot_chain_end it runs `minimina network hardfork prepare --wait` and
# `minimina network hardfork apply`, which stops the network, upgrades the
# archive and starts the network on the postfork binaries.

set -euo pipefail
shopt -s inherit_errexit

NETWORK="${NETWORK:-lightnet}"
HARDFORK_STATUS_DIR="${HARDFORK_STATUS_DIR:-/usr/share/nginx/hardfork}"
# the daemon behind :8080, whose sync is reported after the fork
GRAPHQL_PORT="${GRAPHQL_PORT:-3085}"
POLL_SECONDS="${POLL_SECONDS:-5}"

log() {
  echo "==> [hardfork] $*"
}

note() {
  echo "    $*"
}

status() {
  minimina network hardfork status -n "${NETWORK}" 2>/dev/null
}

# Replaces status.json at once: a reader never gets half of it.
publish() {
  local tmp="${HARDFORK_STATUS_DIR}/.status.json"
  echo "${1}" >"${tmp}"
  mv "${tmp}" "${HARDFORK_STATUS_DIR}/status.json"
}

field() {
  jq -r "${2}" <<<"${1}"
}

# "slot 90 (2026-11-24T14:30:00Z)" of a point of the status
point() {
  jq -r --arg name "${2}" \
    '.[$name] | "slot \(.slot)" + (if .time then " (\(.time))" else "" end)' <<<"${1}"
}

banner() {
  local status="${1}" phase
  phase=$(field "${status}" .phase)
  log "${phase^^}  slot $(field "${status}" '.slot // "-"')  $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  case "${phase}" in
  not-started | before-genesis)
    note "the network has not reached its genesis yet"
    ;;
  prefork)
    note "transactions are accepted until $(point "${status}" slot_tx_end)"
    note "the chain ends at $(point "${status}" slot_chain_end)"
    note "the postfork chain starts at $(point "${status}" fork_genesis)"
    ;;
  tx-end)
    note "transactions are rejected from now on; blocks go on without them"
    note "the chain ends at $(point "${status}" slot_chain_end)"
    ;;
  chain-end)
    note "no more blocks: the fork block is final"
    note "the postfork chain starts at $(point "${status}" fork_genesis)"
    ;;
  fork-genesis)
    note "the postfork chain has started"
    ;;
  esac
}

synced() {
  curl -s -m 5 -X POST -H 'Content-Type: application/json' \
    -d '{"query":"{ daemonStatus { syncStatus blockchainLength } }"}' \
    "http://127.0.0.1:${GRAPHQL_PORT}/graphql" 2>/dev/null |
    jq -er 'select(.data.daemonStatus.syncStatus == "SYNCED") | .data.daemonStatus.blockchainLength' 2>/dev/null
}

fork() {
  log "PREPARE  the fork config of the daemons, the postfork ledgers and their checks"
  if ! minimina network hardfork prepare -n "${NETWORK}" --wait; then
    log "FAILED  hardfork prepare: the network stays on the prefork chain, which has ended"
    return 1
  fi
  log "APPLY  stops the prefork network, upgrades the archive and starts the postfork network"
  note "until the postfork daemons answer, GraphQL on :8080 answers 503 with status.json"
  note "the accounts manager restarts: the accounts acquired from it are released"
  if ! minimina network hardfork apply -n "${NETWORK}"; then
    log "FAILED  hardfork apply"
    return 1
  fi
  log "APPLIED  the network runs on the postfork binaries"
}

mkdir -p "${HARDFORK_STATUS_DIR}"

last_phase=""
forking=false
reported=false
while true; do
  if current=$(status); then
    phase=$(field "${current}" .phase)
    state=$(field "${current}" .state)
    # the banner first: whoever reads a phase in status.json finds its banner
    if [[ "${phase}" != "${last_phase}" ]]; then
      banner "${current}"
      last_phase="${phase}"
    fi
    publish "${current}"
    if [[ "${phase}" == "chain-end" && "${state}" == "planned" && "${forking}" == "false" ]]; then
      forking=true
      fork &
    fi
    if [[ "${state}" == "applied" && "${phase}" == "fork-genesis" && "${reported}" == "false" ]] &&
      height=$(synced); then
      log "POSTFORK  the daemon behind :8080 is synced on the postfork chain, height ${height}"
      reported=true
    fi
  fi
  sleep "${POLL_SECONDS}"
done
