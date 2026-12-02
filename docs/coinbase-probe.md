# Coinbase probe (BuildPlan §9)

**Run:** 2 December 2026, Base mainnet block 65,084,625 (Wed 10:28 UTC, before the US market opened)
**Reproduce:** `just probe` (read-only; `BASE_RPC_URL` defaults to a public node)
**Evidence:** `contracts/test/fork/CoinbaseProbe.t.sol` (questions 1–2 and the feeds), `contracts/script/probe/coinbase-probe.sh` + `contracts/test/fork/DepthProbe.sol` (question 3), raw output in `docs/probe/coinbase-probe.json`

## Verdict

| # | Question | Answer |
|---|---|---|
| 1 | Can a vault contract hold Coinbase stock tokens? | **Yes.** |
| 2 | Can an ordinary holder receive stocks through in-kind redemption? | **Yes.** In-kind redemption can stay the floor for the Open class. |
| 3 | Is there enough onchain depth? | **Yes for 13 of 14 tickers, but thin:** $34k–$186k moves the price 1%. COIN has no supply and no pools. |

Nothing here blocks the design, so there is no "no" to escalate on questions 1 or 2. The findings below still change some assumptions in the plan.

## How the probe works, and why not a plain fork test

Coinbase stocks are **B20 native precompiles**: the token addresses (`0xb200…`) have no EVM bytecode. A local Foundry fork can't execute them, so a normal fork test would fail on any transfer. The probe instead sends `eth_call` to a real Base node, which does run the precompile:

- **Questions 1–2:** Forge fork tests call the node through `vm.rpc("eth_call", …)`. A state override gives a fresh address contract code, so "a freshly deployed contract" is tested without deploying anything.
- **Question 3:** `DepthProbe` is injected the same way (`cast call --override-code`). It finds every USDC pool for a stock and quotes swaps to ±1% and ±2% with the revert-in-callback trick, so nothing is paid or settled.
- **Feeds** are ordinary Chainlink contracts, so `NavOracle` itself is tested against them on the local fork.

## Question 1: can a vault contract hold them?

- Every token uses **policy ID 5 for all four transfer scopes** (sender, receiver, executor, mint receiver). Random fresh addresses pass `isAuthorized(5, addr)` on the policy registry (`0x8453…0002`), and policy 5 has no children, so it behaves as a blocklist: everyone is allowed unless listed.
- Simulated `NVDAc.transfer` to a fresh address given contract code returns `true` (`test_q1_freshContractCanReceiveCoinbaseStock`).
- Simulated transfer *from* a contract (the NVDA/USDC pool) returns `true`, so contracts pass the sender and executor checks too. A vault can pay out in kind (`test_q1_contractCanSendCoinbaseStock`).
- Base's docs agree: "Holding and trading on the secondary market is permissionless. KYC only happens during mint and redeem flows taken by Authorized Participants."
- Policy checks look only at the address. The B20 docs describe no contract-vs-EOA distinction.

## Question 2: can an ordinary holder receive them?

- Simulated transfer to a fresh EOA returns `true` (`test_q2_freshEoaCanReceiveCoinbaseStock`). Strangers pass every scope (`test_q2_policyAuthorizesStrangers`).
- So in-kind redemption works for anyone not on Coinbase's blocklist, and motifs don't have to be Verified-class. M3 scope stays as planned.
- Someone who *is* blocklisted can't receive in kind. `BasketVault` already handles that: the share is recorded in `deferred` and can be claimed to another address.

## Question 3: depth, feeds and supply

USDC needed to move the stock price by ±1% / ±2%, summed across every USDC pool found. Pools come from two Slipstream-style concentrated-liquidity factories (`0x9CB2…7a76` and `0xf8f2…61Ef`; likely Aerodrome, brand not verified onchain) and Uniswap v3 (`0x3312…FDfD`). Pool mid prices were within ±0.5% of the feed for every ticker.

| Ticker | Feed price | Supply (tokens) | Supply ($) | Buy +1% | Buy +2% | Sell −1% | Sell −2% | Feed age | Suggested per-sweep cap |
|---|---|---|---|---|---|---|---|---|---|
| AAPL | 352.61 | 6,247 | 2.20M | 103k | 136k | 175k | 217k | 11.6h | $25k |
| AMZN | 262.14 | 8,561 | 2.24M | 122k | 208k | 143k | 240k | 10.9h | $30k |
| ANT | 107.14 | 11,787 | 1.26M | 78k | 145k | 52k | 105k | 0.3h | $19k |
| **COIN** | 107.19 | **0** | **0** | 0 | 0 | 0 | 0 | 0.3h | **not listable** |
| CRCL | 48.40 | 3,549 | 0.17M | 41k | 94k | 41k | 96k | 0.3h | $10k |
| GOOGL | 295.45 | 36,937 | 10.91M | 77k | 135k | 135k | 218k | 0.1h | $19k |
| INTC | 59.88 | 2,942 | 0.18M | 51k | 94k | 35k | 90k | 0.7h | $12k |
| META | 645.05 | 9,200 | 5.93M | 110k | 189k | 108k | 183k | 1.1h | $27k |
| MSFT | 476.24 | 2,637 | 1.26M | 167k | 180k | 145k | 152k | 16.3h | $41k |
| MSTR | 83.16 | 23,789 | 1.98M | 34k | 57k | 27k | 34k | 0.8h | $8k |
| NVDA | 153.08 | 71,893 | 11.01M | 186k | 312k | 134k | 215k | 0.9h | $46k |
| SNDK | 701.68 | 2,953 | 2.07M | 44k | 82k | 55k | 80k | 0.2h | $10k |
| SPCX | 135.53 | 30,679 | 4.16M | 97k | 169k | 121k | 203k | 1.2h | $24k |
| TSLA | 419.78 | 6,288 | 2.64M | 108k | 134k | 102k | 131k | 2.3h | $26k |

Suggested per-sweep cap = about 25% of the +1% buy depth, so one sweep moves a pool roughly 0.25%. These are starting points from one pre-market snapshot. Re-run the probe during market hours and over a weekend before setting the M3 caps.

## Findings that change the plan or the code

1. **Feeds price one token, not one share.** Coinbase feeds report a *total return value*: equity price × the token's multiplier. SNDKc proves it: its multiplier is 8 and its feed ($701.68) matches its pool price within 0.46%. So **value = raw balance × feed price, with no multiplier.** *Done:* the mocks now value this way, and `test_multiplierChangeAloneDoesNotMoveNav` covers it. Dividends arrive as multiplier increases, not cash, so D1's "dividend mode" has nothing to distribute; reinvest is the only behaviour.
2. **Tokens have 8 decimals.** *Done:* `MockB20Stock` uses 8.
3. **COIN can't be in a basket.** COINc exists and has a live feed, but its supply is 0 and it has no pools. The `$ONCHAIN` seed motif (COIN, CRCL, MSTR) can't exist on mainnet until COINc is issued. **Needs a decision:** keep `$ONCHAIN` as a mock-only demo, or swap COIN for a covered ticker.
4. **The catalog is larger than the plan says, but feeds are the limit.** Coinbase's API lists 100 tokenized stocks. Only the 14 above have Chainlink NAV feeds, and `NavOracle` needs one. ANT (Anthropic) is a 14th feed-covered ticker the plan doesn't list. AAPL, AMZN, COIN and MSFT have feeds and tokens but are missing from Coinbase's token API.
5. **Supply is small, so float caps bite.** Total supply ranges from $0.17M (CRCL) to $11M (NVDA). A 10% per-motif float cap on CRCL is about $17k. The float cap is per motif, so several motifs together could still corner a ticker. **Recommend** a global per-asset cap across all motifs in M3.
6. **Staleness vs the weekend.** Feeds update on a 0.5% move or at least every 24h during market hours, and hold their last value when the market is closed. MSFT was 16.3h old on a Wednesday morning. A 24h staleness limit would halt minting every weekend. **Needs a decision:** a ~4-day limit (what the fork test uses) keeps minting open on weekends at Friday's price. Alternatively, accept weekend mint halts until `NavOracle` gets market-hours awareness. Redemption is unaffected either way.
7. **Coinbase controls the policy and the pause.** Coinbase can repoint `policyId` for any scope, or pause transfers (`isPaused(feature)`), at any time. A pause blocks in-kind delivery of that stock. The vault records the share in `deferred`, so it isn't lost. This is the accepted single-issuer risk (§9) and belongs in every motif's disclosures.
8. **Primary mint/redeem is Authorized Participants only.** Every buy has to go through a DEX pool, which confirms the "Dropped for this setup" note in BuildPlan §2.

## Addresses (Base mainnet)

Token and feed addresses are in `contracts/script/probe/coinbase-tickers.json`.

| What | Address |
|---|---|
| USDC | `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` |
| B20 policy registry | `0x8453000000000000000000000000000000000002` |
| B20 factory | `0xB20f000000000000000000000000000000000000` |
| Coinbase oracle registry (multiplier, pause flag) | `0x3f3E8cf41cdd3b1D118c16471aB0113DfDDd5CaD` |
| Deepest NVDA pool (CL, tick spacing 10) | `0xF668e21993f0ACd7ab00BB1cFbAeD0df28A3C8EC` |

## Sources

- [Tokenized Stocks on Base, Base docs](https://docs.base.org/base-chain/asset-issuance/tokenized-stocks-on-base)
- [B20 policies](https://docs.base.org/specifications/b20/concepts/policies.md) and [B20 constants](https://docs.base.org/specifications/b20/reference/constants.md)
- Coinbase token list: `https://api.coinbase.com/v1/tokenized-stocks` and `/nav-feeds`
- [Coinbase debuts tokenized stocks on Base (CoinDesk)](https://www.coindesk.com/business/2026/08/24/coinbase-debuts-tokenized-stocks-on-base-network-joining-race-to-bring-equities-on-blockchain)
