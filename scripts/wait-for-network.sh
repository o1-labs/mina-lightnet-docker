#!/usr/bin/env bash
# set -x

if [[ $# -ne 1 && ! ($# -eq 3 && "${2}" == "--phase") ]]; then
  echo "Usage: $0 <Mina Daemon GraphQL port> [--phase prefork|tx-end|chain-end|fork-genesis]"
  echo ""
  echo "  --phase  hard fork mode: first wait for this phase of the fork; with"
  echo "           fork-genesis, also for the fork to be applied"
  exit 1
fi

START=$(date +%s)
CURRENT_DIR="$(pwd)"

MINA_DAEMON_GRAPHQL_PORT=${1}
MINA_DAEMON_GRAPHQL_URL="http://127.0.0.1:${MINA_DAEMON_GRAPHQL_PORT}/graphql"
QUERY='{"query": "{ syncStatus }"}'
PHASE="${3:-}"
# hard fork mode: lightnet-hardfork.sh writes the fork's status here
HARDFORK_STATUS="${HARDFORK_STATUS_DIR:-/usr/share/nginx/hardfork}/status.json"
HARDFORK_PHASES=(not-started before-genesis prefork tx-end chain-end fork-genesis)
# the fork is applied before the postfork genesis; how long after it to wait
HARDFORK_APPLY_LATE_SECONDS=600
MAX_ATTEMPTS=60
SLEEP_DURATION=10
attempt=1
synced=false

# The position of a phase in HARDFORK_PHASES.
phase_rank() {
  local i
  for i in "${!HARDFORK_PHASES[@]}"; do
    if [[ "${HARDFORK_PHASES[$i]}" == "${1}" ]]; then
      echo "${i}"
      return 0
    fi
  done
  return 1
}

# Waits for PHASE or a later phase of the fork; for fork-genesis, also for
# the fork to be applied.
wait_for_phase() {
  local target current phase state next rank late=0 last=""
  target=$(phase_rank "${PHASE}")
  echo "Waiting for the ${PHASE} phase of the hard fork..."
  while true; do
    current=$(cat "${HARDFORK_STATUS}" 2>/dev/null)
    phase=$(jq -r '.phase // empty' <<<"${current}" 2>/dev/null)
    state=$(jq -r '.state // empty' <<<"${current}" 2>/dev/null)
    rank=$(phase_rank "${phase}") || rank=-1
    if [[ ${rank} -ge ${target} ]]; then
      if [[ "${PHASE}" != "fork-genesis" || "${state}" == "applied" ]]; then
        echo "Hard fork: ${phase}, ${state}."
        return 0
      fi
      late=$((late + 5))
      if [[ ${late} -ge ${HARDFORK_APPLY_LATE_SECONDS} ]]; then
        echo "Hard fork: ${phase}, but the fork is not applied (${state}). See the container log: grep -A3 '^==> \[hardfork\] FAILED'"
        return 1
      fi
    fi
    if [[ "${phase}, ${state}" != "${last}" ]]; then
      next=$(jq -r '.next // empty | "; \(.phase) at \(.time)"' <<<"${current}" 2>/dev/null)
      echo "Hard fork: ${phase:-no status yet}${state:+, ${state}}${next}"
      last="${phase}, ${state}"
    fi
    sleep 5
  done
}

if [[ -n "${PHASE}" ]]; then
  if ! rank=$(phase_rank "${PHASE}") || [[ ${rank} -lt $(phase_rank prefork) ]]; then
    echo "Unknown phase '${PHASE}': prefork, tx-end, chain-end or fork-genesis"
    exit 1
  fi
  if [[ -z "${HARDFORK_IN:-}${HARDFORK_AT:-}" ]]; then
    echo "--phase needs hard fork mode: this container runs without HARDFORK_IN or HARDFORK_AT"
    exit 1
  fi
fi

if [[ -n "${PHASE}" ]] && ! wait_for_phase; then
  exit 1
fi

while ! nc -z 127.0.0.1 ${MINA_DAEMON_GRAPHQL_PORT}; do
  sleep 1
done

echo ""
echo "Mina Daemon GraphQL port is ready."
echo "Waiting for network to sync..."
echo ""

while [ $attempt -le $MAX_ATTEMPTS ] && [ "$synced" = false ]; do
  response=$(curl -s -X POST -H "Content-Type: application/json" -d "$QUERY" "$MINA_DAEMON_GRAPHQL_URL")

  if [[ -z "$response" ]]; then
    echo "Empty response received. Retrying in $SLEEP_DURATION seconds..."
    sleep $SLEEP_DURATION
  elif [[ $response == *"\"syncStatus\":\"SYNCED\""* ]]; then
    synced=true
    echo "Network is synced."
  else
    echo "Network is not synced. Retrying in $SLEEP_DURATION seconds..."
    sleep $SLEEP_DURATION
  fi

  attempt=$((attempt + 1))
done

if [ "$synced" = false ]; then
  echo ""
  echo "Maximum number of attempts reached. Network is not synced."
else
  echo ""
  echo "Network is ready to use."
fi

END=$(date +%s)
cd ${CURRENT_DIR}
RUNTIME=$(($(date +%s) - START))

echo ""
echo "[INFO] Done. Runtime: ${RUNTIME} seconds"
echo ""

if [ "$synced" = false ]; then
  exit 1
fi
