#!/usr/bin/env bash

set -euo pipefail

# Integration test of the hard fork mode of a Mina Lightnet Docker image: the
# container forks HARDFORK_IN after its start (to the image's own version), and
# the network keeps its accounts and takes payments on both sides of the fork.
# Takes about 30 min with the default HARDFORK_IN.
#
# Usage: ./scripts/test-hardfork.sh <docker-image-name> [proof-level]
#   proof-level   none (default, lightnet images) or full (devnet images)
#   NETWORK_TYPE  single-node (default) or multi-node
#   HARDFORK_IN   default 20m (the earliest fork with 20 s slots is about 19.5 min)
#
# Example:
#   ./scripts/test-hardfork.sh test-local/mina-local-network:4.0.4-lightnet
#   ./scripts/test-hardfork.sh test-local/mina-local-network:4.0.4-devnet full

CONTAINER_NAME="mina-lightnet-hardfork-test"
DAEMON_PORT=8080
ACCOUNTS_MANAGER_PORT=8181
ARCHIVE_API_PORT=8282

DAEMON_URL="http://127.0.0.1:${DAEMON_PORT}/graphql"
STATUS_URL="http://127.0.0.1:${DAEMON_PORT}/hardfork/status.json"
ACCOUNTS_MANAGER_URL="http://127.0.0.1:${ACCOUNTS_MANAGER_PORT}"

PROOF_LEVEL="${2:-none}"
NETWORK_TYPE="${NETWORK_TYPE:-single-node}"
HARDFORK_IN="${HARDFORK_IN:-20m}"
# from the start to the postfork chain: HARDFORK_IN, the restart window
# (20 slots) and the apply
FORK_MAX_SECONDS=$((60 * 60))
SYNC_MAX_SECONDS=$((15 * 60))
TX_MAX_SECONDS=$((10 * 60))
# full proofs: daemons start and prove blocks much slower
if [[ "${PROOF_LEVEL}" == "full" ]]; then
  SYNC_MAX_SECONDS=$((30 * 60))
  TX_MAX_SECONDS=$((20 * 60))
fi
PAYMENT_NANOMINA=1000000000
FEE_NANOMINA=100000000

TESTS_PASSED=0
TESTS_FAILED=0

# --- Helpers ---

cleanup() {
  local status=$?
  if [[ ${status} -ne 0 || ${TESTS_FAILED} -gt 0 ]]; then
    echo ""
    echo "=== Hard fork log of the container ==="
    docker logs "${CONTAINER_NAME}" 2>&1 | grep -E '^==> \[hardfork\]|^    ' | tail -60 || true
    echo "=== Container logs (last 100 lines) ==="
    docker logs --tail 100 "${CONTAINER_NAME}" 2>&1 || true
  fi
  echo ""
  echo "=== Cleanup ==="
  docker rm -f "${CONTAINER_NAME}" 2>/dev/null || true
}

trap cleanup EXIT

pass() {
  TESTS_PASSED=$((TESTS_PASSED + 1))
  echo "  PASS: $1"
}

fail() {
  TESTS_FAILED=$((TESTS_FAILED + 1))
  echo "  FAIL: $1"
}

results() {
  echo ""
  echo "=== Results ==="
  echo "Passed: ${TESTS_PASSED}"
  echo "Failed: ${TESTS_FAILED}"
  if [[ ${TESTS_FAILED} -gt 0 ]]; then
    echo ""
    echo "HARD FORK TEST FAILED"
    exit 1
  fi
  echo ""
  echo "ALL HARD FORK TESTS PASSED"
  exit 0
}

graphql_query() {
  local payload
  payload=$(jq -nc --arg q "$1" '{query: $q}')
  curl -s -m 10 -X POST -H "Content-Type: application/json" -d "${payload}" "${DAEMON_URL}" 2>/dev/null || echo ""
}

hardfork_status() {
  curl -s -m 5 "${STATUS_URL}" 2>/dev/null || echo "{}"
}

wait_synced() {
  local waited=0
  while [[ ${waited} -lt ${SYNC_MAX_SECONDS} ]]; do
    if [[ "$(graphql_query "{ syncStatus }")" == *'"syncStatus":"SYNCED"'* ]]; then
      echo "  synced after ${waited}s"
      return 0
    fi
    sleep 10
    waited=$((waited + 10))
  done
  return 1
}

# Acquires an account the accounts manager imports into the daemon and
# unlocks; prints its JSON (pk, sk).
acquire() {
  curl -s -m 30 "${ACCOUNTS_MANAGER_URL}/acquire-account?unlockAccount=true" 2>/dev/null || echo ""
}

release() {
  curl -s -m 10 -X PUT -H "Content-Type: application/json" \
    -d "$(jq -c '{pk, sk}' <<<"$1")" "${ACCOUNTS_MANAGER_URL}/release-account" >/dev/null 2>&1 || true
}

balance() {
  graphql_query "{ account(publicKey: \"$1\") { balance { total } } }" |
    jq -r '.data.account.balance.total // empty'
}

# Sends a payment from a fresh account to another and waits for it in the
# archive; prints the receiver's public key.
payment_round() {
  local label="$1" sender receiver sender_pk receiver_pk response hash waited=0
  sender=$(acquire)
  receiver=$(acquire)
  sender_pk=$(jq -r '.pk // empty' <<<"${sender}" 2>/dev/null || true)
  receiver_pk=$(jq -r '.pk // empty' <<<"${receiver}" 2>/dev/null || true)
  if [[ -z "${sender_pk}" || -z "${receiver_pk}" ]]; then
    fail "${label}: accounts manager gave no accounts: ${sender} ${receiver}"
    return 0
  fi
  pass "${label}: acquired and unlocked ${sender_pk:0:20}... and ${receiver_pk:0:20}..."

  response=$(graphql_query "mutation { sendPayment(input: { from: \"${sender_pk}\", to: \"${receiver_pk}\", amount: \"${PAYMENT_NANOMINA}\", fee: \"${FEE_NANOMINA}\" }) { payment { hash } } }")
  hash=$(jq -r '.data.sendPayment.payment.hash // empty' <<<"${response}" 2>/dev/null || true)
  if [[ -z "${hash}" ]]; then
    fail "${label}: sendPayment failed: ${response}"
    return 0
  fi
  pass "${label}: payment sent, hash ${hash}"

  while [[ ${waited} -lt ${TX_MAX_SECONDS} ]]; do
    count=$(docker exec "${CONTAINER_NAME}" psql -U postgres -d archive -t -c \
      "SELECT count(*) FROM user_commands WHERE hash = '${hash}';" 2>/dev/null | tr -d ' \n' || echo 0)
    if [[ "${count}" =~ ^[0-9]+$ && "${count}" -gt 0 ]]; then
      pass "${label}: payment is in the archive after ${waited}s"
      break
    fi
    sleep 10
    waited=$((waited + 10))
  done
  if [[ ${waited} -ge ${TX_MAX_SECONDS} ]]; then
    fail "${label}: payment not in the archive within ${TX_MAX_SECONDS}s"
  fi
  release "${sender}"
  release "${receiver}"
  RECEIVER_PK="${receiver_pk}"
}

# --- Main ---

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <docker-image-name> [proof-level]"
  exit 1
fi
IMAGE="$1"

echo "=== Mina Lightnet Docker Hard Fork Test ==="
echo "Image: ${IMAGE}"
echo "Proof level: ${PROOF_LEVEL}"
echo "Network type: ${NETWORK_TYPE}"
echo "HARDFORK_IN: ${HARDFORK_IN}"
echo ""

docker rm -f "${CONTAINER_NAME}" 2>/dev/null || true
docker run -d \
  --name "${CONTAINER_NAME}" \
  -p "${DAEMON_PORT}:${DAEMON_PORT}" \
  -p "${ACCOUNTS_MANAGER_PORT}:${ACCOUNTS_MANAGER_PORT}" \
  -p "${ARCHIVE_API_PORT}:${ARCHIVE_API_PORT}" \
  --env NETWORK_TYPE="${NETWORK_TYPE}" \
  --env PROOF_LEVEL="${PROOF_LEVEL}" \
  --env RUN_ARCHIVE_NODE=true \
  --env LOG_LEVEL=Info \
  --env HARDFORK_IN="${HARDFORK_IN}" \
  "${IMAGE}"

echo "=== Prefork ==="
if wait_synced; then
  pass "daemon is synced on the prefork chain"
else
  fail "daemon did not sync within ${SYNC_MAX_SECONDS}s"
  results
fi

status=$(hardfork_status)
if [[ "$(jq -r '.state // empty' <<<"${status}")" == "planned" ]]; then
  pass "status.json: $(jq -r '"\(.phase), \(.state); chain end at slot \(.slot_chain_end.slot), postfork genesis at slot \(.fork_genesis.slot)"' <<<"${status}")"
else
  fail "status.json is not a planned fork: ${status}"
fi
page=$(curl -s "http://127.0.0.1:${DAEMON_PORT}/hardfork/" || true)
if [[ "${page}" == *"<h1>Hard Fork</h1>"* ]]; then
  pass "the status page is serving at :${DAEMON_PORT}/hardfork/"
else
  fail "no status page at :${DAEMON_PORT}/hardfork/"
fi
if out=$(docker exec "${CONTAINER_NAME}" /root/wait-for-network.sh 8080 --phase prefork 2>&1) &&
  [[ "${out}" == *"Network is ready to use."* ]]; then
  pass "wait-for-network.sh --phase prefork: $(grep '^Hard fork:' <<<"${out}" | tail -1)"
else
  fail "wait-for-network.sh --phase prefork: ${out}"
fi

RECEIVER_PK=""
payment_round "prefork"
PREFORK_RECEIVER="${RECEIVER_PK}"
prefork_balance=""
if [[ -n "${PREFORK_RECEIVER}" ]]; then
  # the payment is in a block; give the daemon a slot to apply it
  sleep 20
  prefork_balance=$(balance "${PREFORK_RECEIVER}")
  echo "  receiver balance before the fork: ${prefork_balance}"
fi

echo ""
echo "=== Fork ==="
# Until the fork is applied, watch GraphQL on :8080: while no daemon
# answers, it must answer 503 with status.json.
seen_503=""
waited=0
while [[ ${waited} -lt ${FORK_MAX_SECONDS} ]]; do
  status=$(hardfork_status)
  phase=$(jq -r '.phase // empty' <<<"${status}" 2>/dev/null || true)
  state=$(jq -r '.state // empty' <<<"${status}" 2>/dev/null || true)
  if [[ "${state}" == "applied" && "${phase}" == "fork-genesis" ]]; then
    break
  fi
  if [[ "${phase}" == "chain-end" ]]; then
    code=$(curl -s -m 5 -o /tmp/hardfork-graphql.json -w '%{http_code}' -X POST \
      -H 'Content-Type: application/json' -d '{"query":"{ syncStatus }"}' "${DAEMON_URL}" || true)
    if [[ "${code}" == "503" ]] && jq -e '.phase' /tmp/hardfork-graphql.json >/dev/null 2>&1; then
      seen_503="$(jq -r '"\(.phase), \(.state)"' /tmp/hardfork-graphql.json)"
    fi
    sleep 1
    waited=$((waited + 1))
  else
    sleep 10
    waited=$((waited + 10))
  fi
done
if [[ "${state}" == "applied" && "${phase}" == "fork-genesis" ]]; then
  pass "fork applied after ${waited}s more (status.json: ${phase}, ${state})"
else
  fail "fork not applied within ${FORK_MAX_SECONDS}s: ${status}"
  results
fi
if [[ -n "${seen_503}" ]]; then
  pass "GraphQL on :8080 answered 503 with status.json during the restart (${seen_503})"
elif docker exec "${CONTAINER_NAME}" grep -q 'error_page 502 504 =503 /hardfork/status.json;' /etc/nginx/nginx.conf; then
  # the postfork daemons can answer within a second or two of the stop
  pass "nginx maps a daemon that does not answer to 503 with status.json (the restart was shorter than the poll)"
else
  fail "GraphQL on :8080 never answered 503 during the restart, and nginx has no 503 rule"
fi

# docker logs can lag behind the container a moment
for attempt in $(seq 1 30); do
  log=$(docker logs "${CONTAINER_NAME}" 2>&1)
  grep -q '^==> \[hardfork\] FORK-GENESIS ' <<<"${log}" && break
  sleep 1
done
for banner in PREFORK TX-END CHAIN-END PREPARE APPLY APPLIED FORK-GENESIS; do
  if grep -q "^==> \[hardfork\] ${banner} " <<<"${log}"; then
    pass "container log has the ${banner} banner"
  else
    fail "container log has no ${banner} banner"
  fi
done
if grep -q '^==> \[hardfork\] FAILED' <<<"${log}"; then
  fail "container log reports a failure: $(grep -A3 '^==> \[hardfork\] FAILED' <<<"${log}")"
fi

echo ""
echo "=== Postfork ==="
if out=$(docker exec "${CONTAINER_NAME}" /root/wait-for-network.sh 8080 --phase fork-genesis 2>&1) &&
  [[ "${out}" == *"Network is ready to use."* ]]; then
  pass "wait-for-network.sh --phase fork-genesis: $(grep '^Hard fork:' <<<"${out}" | tail -1)"
else
  fail "wait-for-network.sh --phase fork-genesis: ${out}"
fi
if wait_synced; then
  pass "daemon is synced on the postfork chain"
else
  fail "daemon did not sync on the postfork chain within ${SYNC_MAX_SECONDS}s"
  results
fi

if [[ -n "${PREFORK_RECEIVER}" ]]; then
  postfork_balance=$(balance "${PREFORK_RECEIVER}")
  if [[ -n "${postfork_balance}" && "${postfork_balance}" == "${prefork_balance}" ]]; then
    pass "the prefork payment's receiver kept its balance: ${postfork_balance}"
  else
    fail "the prefork payment's receiver had ${prefork_balance} before the fork, ${postfork_balance} after"
  fi
fi

payment_round "postfork"

results
