#!/usr/bin/env bash
# Coinbase probe (BuildPlan §9). Read-only: every call is an eth_call against Base mainnet.
# Coinbase stocks are B20 precompiles, which a local Foundry fork can't execute, so the probe asks a real
# Base node instead and injects the DepthProbe helper with a state override (it is never deployed).
#
# Usage: coinbase-probe.sh [rpc-url] [out.json]     (run from anywhere; `just probe` wraps it)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
RPC="${1:-${BASE_RPC_URL:-https://base-rpc.publicnode.com}}"
OUT="${2:-$root/docs/probe/coinbase-probe.json}"
CFG="$here/coinbase-tickers.json"

[ "$(cast chain-id --rpc-url "$RPC")" = "8453" ] || { echo "RPC is not Base mainnet" >&2; exit 1; }
ARTIFACT="$root/contracts/out/DepthProbe.sol/DepthProbe.json"
[ -f "$ARTIFACT" ] || (cd "$root/contracts" && forge build -q)
PROBE_CODE="$(jq -r '.deployedBytecode.object' "$ARTIFACT")"
PROBE="0x$(openssl rand -hex 20)"

USDC="$(jq -r .usdc "$CFG")"
PR="$(jq -r .policyRegistry "$CFG")"
TSF="$(jq -c .tickSpacingFactories "$CFG" | tr -d '"')"
TS="$(jq -c .tickSpacings "$CFG")"
UNI="$(jq -r .uniswapV3Factory "$CFG")"
FEES="$(jq -c .uniswapV3Fees "$CFG")"
SIG='probe(address,address,address[],int24[],address,uint24[])((address,address,int24,bool,uint256,uint256,uint128,uint160,uint256,uint256,uint256,uint256)[])'
SCOPES=(TRANSFER_SENDER_POLICY TRANSFER_RECEIVER_POLICY TRANSFER_EXECUTOR_POLICY MINT_RECEIVER_POLICY)

block="$(cast block-number --rpc-url "$RPC")"
now="$(cast block --rpc-url "$RPC" "$block" -f timestamp)"
call() { cast call --rpc-url "$RPC" --block "$block" "$@" | awk 'NR==1{print $1}'; }

rows=()
for row in $(jq -c '.tickers[]' "$CFG"); do
  sym="$(jq -r .symbol <<<"$row")"; token="$(jq -r .token <<<"$row")"; feed="$(jq -r .feed <<<"$row")"
  echo "probing $sym" >&2

  onchain_symbol="$(cast call --rpc-url "$RPC" --block "$block" "$token" 'symbol()(string)' | tr -d '"')"
  decimals="$(call "$token" 'decimals()(uint8)')"
  supply="$(call "$token" 'totalSupply()(uint256)')"
  multiplier="$(call "$token" 'multiplier()(uint256)')"
  feed_desc="$(cast call --rpc-url "$RPC" --block "$block" "$feed" 'description()(string)' | tr -d '"')"
  feed_dec="$(call "$feed" 'decimals()(uint8)')"
  read -r answer updated < <(cast call --rpc-url "$RPC" --block "$block" "$feed" 'latestRoundData()(uint80,int256,uint256,uint256,uint80)' | awk 'NR==2{a=$1} NR==4{u=$1} END{print a, u}')

  policies="{}"
  for scope in "${SCOPES[@]}"; do
    id="$(call "$token" 'policyId(bytes32)(uint64)' "$(cast keccak "$scope")")"
    stranger="0x$(openssl rand -hex 20)"
    ok="$(call "$PR" 'isAuthorized(uint64,address)(bool)' "$id" "$stranger")"
    policies="$(jq -c --arg s "$scope" --arg id "$id" --arg ok "$ok" '. + {($s): {policyId: ($id|tonumber), strangerAuthorized: ($ok == "true")}}' <<<"$policies")"
  done

  raw="$(cast call --rpc-url "$RPC" --block "$block" --gas-limit 300000000 --override-code "$PROBE:$PROBE_CODE" \
    "$PROBE" "$SIG" "$token" "$USDC" "$TSF" "$TS" "$UNI" "$FEES" --json)"
  pools="$(jq -c '.[0] | map({factory: .[0], pool: .[1], param: (.[2]|tonumber), usdcIsToken0: .[3],
      usdcBalance: .[4], stockBalance: .[5], liquidity: .[6], sqrtPriceX96: .[7],
      buyUsdc1: .[8], buyUsdc2: .[9], sellUsdc1: .[10], sellUsdc2: .[11]})' <<<"$raw")"

  rows+=("$(jq -n -c --arg sym "$sym" --arg osym "$onchain_symbol" --arg token "$token" --arg feed "$feed" \
    --arg fdesc "$feed_desc" --argjson fdec "$feed_dec" --arg answer "$answer" --argjson updated "$updated" \
    --argjson now "$now" --argjson dec "$decimals" --arg supply "$supply" --arg mult "$multiplier" \
    --argjson policies "$policies" --argjson pools "$pools" \
    '{symbol: $sym, onchainSymbol: $osym, token: $token, decimals: $dec, totalSupply: $supply, multiplier: $mult,
      feed: {address: $feed, description: $fdesc, decimals: $fdec, answer: $answer, updatedAt: $updated, ageSeconds: ($now - $updated)},
      policies: $policies, pools: $pools}')")
done

# One ticker per line keeps the committed file small and diffable.
{
  printf '{"chainId":8453,"block":%s,"timestamp":%s,"tickers":[\n' "$block" "$now"
  last=$((${#rows[@]} - 1))
  for i in "${!rows[@]}"; do
    sep=","; [ "$i" -eq "$last" ] && sep=""
    printf '%s%s\n' "${rows[$i]}" "$sep"
  done
  printf ']}\n'
} > "$OUT"
echo "wrote $OUT" >&2
