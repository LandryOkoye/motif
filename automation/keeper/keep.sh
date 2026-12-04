#!/usr/bin/env bash
# Keeper bot: runs MotifUpkeep's jobs from a plain wallet, no Chainlink account needed. For each job
# (0 = sweep, 1 = checkpoint, 2 = fill queued cash redemptions) it calls checkUpkeep and, when work is due,
# sends performUpkeep with the returned performData. MotifUpkeep re-checks every vault before acting, so a stale or repeated call is harmless.
#
# Env:
#   RPC_URL         JSON-RPC endpoint
#   KEEPER_KEY      private key of a wallet allowed on the upkeep (`just upkeep-forwarder <address>`); pays gas
#   UPKEEP_ADDRESS  MotifUpkeep (deployments/<chainId>.json .contracts.MotifUpkeep)
#   KEEP_INTERVAL   seconds between rounds; 0 runs one round and exits (default 0)
#   MAX_MOTIFS      motifs checked per job, from index 0 (default 100)
#   KEEP_RETRIES    tries per round when the RPC fails (default 3)
#   KEEP_GAS_LIMIT  gas limit per performUpkeep (default 5000000); only the gas used is paid
set -uo pipefail
: "${RPC_URL:?set RPC_URL}" "${KEEPER_KEY:?set KEEPER_KEY}" "${UPKEEP_ADDRESS:?set UPKEEP_ADDRESS}"
interval="${KEEP_INTERVAL:-0}"
max="${MAX_MOTIFS:-100}"
retries="${KEEP_RETRIES:-3}"
# Each vault runs inside try/catch, so an estimated gas limit is too tight: the estimate only needs the outer
# call to succeed, and the heaviest vault's job then runs out of gas, is caught, and stays due every round.
gas="${KEEP_GAS_LIMIT:-5000000}"
jobs=(sweep checkpoint fill)
UNKNOWN_JOB="$(cast sig 'UnknownJob(uint8)' | cut -c3-)"

log() { echo "$(date -u +%FT%TZ) $*"; }

# One job: check, and perform if due. Fails only on RPC or transaction errors.
job() {
  local id="$1" out needed data tx
  if ! out="$(cast call --rpc-url "$RPC_URL" "$UPKEEP_ADDRESS" 'checkUpkeep(bytes)(bool,bytes)' \
    "$(cast abi-encode 'f(uint8,uint256,uint256)' "$id" 0 "$max")" 2>&1)"; then
    # An upkeep deployed before this job existed reverts with UnknownJob(uint8): nothing to do.
    if grep -q "$UNKNOWN_JOB" <<<"$out"; then
      log "${jobs[$id]}: not supported by this upkeep"
      return 0
    fi
    return 1
  fi
  needed="$(sed -n 1p <<<"$out")"
  data="$(sed -n 2p <<<"$out")"
  if [ "$needed" != "true" ]; then
    log "${jobs[$id]}: nothing due"
    return 0
  fi
  tx="$(cast send --rpc-url "$RPC_URL" --private-key "$KEEPER_KEY" --gas-limit "$gas" "$UPKEEP_ADDRESS" 'performUpkeep(bytes)' "$data" \
    | awk '$1 == "transactionHash" { print $2 }')" || return 1
  [ -n "$tx" ] || return 1
  log "${jobs[$id]}: performed in $tx"
}

round() {
  local id try
  for id in 0 1 2; do
    for ((try = 1; try <= retries; try++)); do
      job "$id" && break
      log "${jobs[$id]}: failed (try $try of $retries)"
      # Public RPCs drop connections now and then; the next try usually works.
      sleep 5
    done
  done
}

if [ "$interval" = "0" ]; then
  round
  exit 0
fi

log "keeper $(cast wallet address --private-key "$KEEPER_KEY") on upkeep $UPKEEP_ADDRESS, every ${interval}s"
trap 'log "stopping"; exit 0' INT TERM
while true; do
  start=$(date +%s)
  round
  # Sleep out the rest of the interval in short steps so a stop signal is handled promptly.
  until (($(date +%s) - start >= interval)); do sleep 5; done
done
