#!/usr/bin/env bash
# Runs the motif-keep workflow on a timer until it is deployed to the CRE network. Each round is a
# `cre workflow simulate --broadcast`: it reads MotifUpkeep.checkUpkeep on Base Sepolia and, when a job is
# due, sends the report through Chainlink's simulation forwarder to MotifUpkeep.onReport. The transactions
# are real; the wallet in CRE_ETH_PRIVATE_KEY pays their gas.
#
# Env: CRE_ETH_PRIVATE_KEY (required), CRE_API_KEY (or a prior `cre login`),
#      KEEP_INTERVAL seconds between rounds (default 300, the workflow's cron), KEEP_RETRIES (default 3).
set -uo pipefail
: "${CRE_ETH_PRIVATE_KEY:?set CRE_ETH_PRIVATE_KEY (the keeper wallet, allowed on MotifUpkeep)}"
interval="${KEEP_INTERVAL:-300}"
retries="${KEEP_RETRIES:-3}"
cd "$(dirname "$0")"

round() {
  cre workflow simulate motif-keep --target staging-settings --non-interactive --trigger-index 0 --broadcast 2>&1 \
    | grep -E '\[USER LOG\]|Simulation Result|^"|✗|failed|error' | grep -vi 'private key'
  return "${PIPESTATUS[0]}"
}

trap 'echo "stopping"; exit 0' INT TERM
while true; do
  start=$(date +%s)
  for ((try = 1; try <= retries; try++)); do
    echo "$(date -u +%FT%TZ) round (try $try)"
    if round; then break; fi
    # Public RPCs drop connections now and then; the next try usually works.
    sleep 10
  done
  # Sleep out the rest of the interval in short steps so a stop signal is handled promptly.
  until (($(date +%s) - start >= interval)); do sleep 5; done
done
