# Seams

The files where the backend and frontend meet (BuildPlan §5). The backend owns all of them.

- **Frontend:** to ask for a change, add an entry under [Requested](#requested).
- **Backend:** check Requested at the start of every session, make the change, move the entry to [Done](#done), and note anything that breaks.
- After **S0**, every breaking change gets an entry here *before* the code lands.

**Status: Seam v0 — DRAFT, not frozen.** It freezes at S0, once the frontend has read it and agreed.

---

## Seam v0

### Where things live

| Seam | File | Regenerate with |
|---|---|---|
| Contract ABIs | `contracts/out/<Name>.sol/<Name>.json` (Foundry) | `just build` → frontend runs `pnpm gen` (`@wagmi/cli` Foundry plugin) |
| Addresses | `deployments/<chainId>.json` | `just deploy` (Anvil: `just dev`) |
| Subgraph schema | `subgraph/schema.graphql` | frontend runs `graphql-codegen` |
| Subgraph endpoint | `subgraphUrl` in `deployments/<chainId>.json` | — |
| Local stack | `just dev` | — |
| Demo data | `contracts/script/Seed.s.sol` | `just seed` |

### Units (everywhere: contracts, events, subgraph)

| Quantity | Type | Decimals |
|---|---|---|
| USDC amounts (`usdcIn`, fees in USDC, buffer, launch fee) | `uint256` | **6** |
| Motif token amounts (supply, balances, `tokensOut`) | `uint256` | **18** |
| Stock amounts (Coinbase B20 and the mocks) | `uint256` | **8** (read `decimals()`; don't hard-code) |
| `navPerToken`, `pricePerToken`, oracle prices, USD values | `uint256` | **18** (1e18 = $1.00) |
| Weights and fees | `uint16` bps | 10,000 = 100% |
| Timestamps | `uint64` | seconds |

### Contract ABI

These are the frontend-facing functions. Full ABIs are in `contracts/out/`.

**MotifFactory**

```solidity
struct MotifParams {
    string name;
    string symbol;          // 2–10 chars, A–Z and 0–9 only
    string story;
    string theme;
    address[] assets;       // 2–10, each Active in AssetRegistry, no duplicates
    uint16[] weightsBps;    // each > 0, sum = 10_000
    uint8 motifClass;       // 0 = Open (only value in v1)
    uint8 dividendMode;     // 0 = reinvest (only value in v1)
}
function createMotif(MotifParams calldata p) external returns (address token, address vault);
function motifCount() external view returns (uint256);
function motifs(uint256 offset, uint256 limit) external view returns (address[] memory vaults);
function tokenOfVault(address vault) external view returns (address);
function symbolStatus(string calldata symbol) external view returns (uint8); // 0 ok, 1 bad format, 2 blocked, 3 taken
function launchFeeUsdc() external view returns (uint256); // approve this much USDC to the factory before createMotif
function defaults() external view returns (uint64 alpha, uint128 k, uint16 mintFeeBps, uint16 cashOutFeeBps, uint16 bufferTargetBps, uint128 initialNav);
```

Launch wizard validation should mirror the factory's custom errors: `ComponentCount`, `WeightsSum`, `ZeroWeight`, `DuplicateAsset`, `AssetNotActive`, `InvalidSymbol`, `SymbolBlocked`, `SymbolTaken`, `EmptyName`. Every real stock ticker is blocklisted as a motif symbol.

**BasketVault** (one per motif; `motifs()` returns vault addresses, and the vault is the motif's id everywhere)

```solidity
function token() external view returns (address);
function creator() external view returns (address);
function components() external view returns (address[] memory);

// Quotes. Use these (not subgraph numbers) on confirm screens.
function previewMint(uint256 usdcIn) external view returns (uint256 tokensOut, uint256 fee, uint256 pricePerToken);
function previewRedeem(uint256 tokens) external view returns (address[] memory assets, uint256[] memory amounts, uint256 fee);

// Writes
function mint(uint256 usdcIn, uint256 minTokensOut, address receiver) external returns (uint256 tokensOut); // approve usdcIn to the vault first
function redeemInKind(uint256 tokens, uint256[] calldata minAmounts, address receiver) external;           // no approval needed
function claimDeferred(address asset, address to) external;

// Live values
function navPerToken() external view returns (uint256 nav, uint64 asOf, bool fresh);
function totalValue() external view returns (uint256 value, uint64 asOf, bool fresh);
function holdings() external view returns (address[] memory assets, uint256[] memory amounts, uint16[] memory targetBps);
function status() external view returns (uint64 lastSweepAt, uint64 lastCheckpointAt, uint256 bufferUsdc, bool isMintPaused);
function params() external view returns (uint64 alpha, uint128 k, uint16 mintFeeBps, uint16 cashOutFeeBps, uint16 bufferTargetBps, uint128 initialNav, uint16 holdingFeeBps);
function deferred(address asset, address receiver) external view returns (uint256);

// TVL caps
function maxMintUsdc() external view returns (uint256); // most one mint can take now (gross, fee included); max uint = no cap
function netDepositsUsdc() external view returns (uint256);

// Holding fee (annual holdingFeeBps, taken in kind from every holding)
function pendingHoldingFee() external view returns (address[] memory assets, uint256[] memory amounts); // not yet paid to the FeeRouter
function accrueHoldingFee() external; // anyone; pays the fee to the FeeRouter (sweep and checkpoint do it too)

// Cash redemption (queued; in-kind stays instant). No approval needed: the vault escrows the tokens itself.
function requestCashRedeem(uint256 tokens, address receiver) external returns (uint256 id);
function cancelCashRedeem(uint256 id) external; // owner only, any time before the fill
function previewCashRedeem(uint256 tokens) external view returns (uint256 lockedNav, uint256 maxUsdcOut);
function queuedRedemption(uint256 id) external view returns (CashRedemption memory); // (owner, receiver, tokens, lockedNav); tokens = 0 once filled or cancelled
function queueLength() external view returns (uint256);
function queueHead() external view returns (uint256); // ids below this are done

// Automation (MotifUpkeep only; anyone after keeperGracePeriod with no keeper success)
function sweep(uint256 maxUsdc) external;
function checkpoint() external;
function fillQueued(uint256 maxCount) external; // fills queued cash redemptions in order
function executeSweepTrade(address asset, uint256 alloc) external; // internal plumbing: only the vault may call it
```

Rules the UI depends on:

- **Ordering:** `holdings()`, `previewRedeem()` and `minAmounts` all use the same order: **components in basket order, then USDC last**. USDC's `targetBps` is 0.
- **`previewMint` reverts with `StaleOracle()`** when any held stock's price is stale. Show "minting paused: prices stale". Redemption is never affected.
- **`mint` reverts with `MintIsPaused()`** when a guardian paused minting. Check `status().isMintPaused` first.
- **TVL caps:** `mint` reverts with `MotifTvlCapReached(roomUsdc)` or `GlobalTvlCapReached(roomUsdc)` past a cap. Cap the Buy input at `maxMintUsdc()` and show "this motif is full" at 0. The motif cap counts value at oracle prices, so a rally can fill it without new mints. Redemption is never capped. Factory views: `motifTvlCapUsdc()`, `globalTvlCapUsdc()`, `totalNetDepositsUsdc()` (demo deployments: $1M per motif, $5M in total).
- **`pricePerToken` includes the mint fee.** Floor and max loss to hype (BuildPlan §6):
  - `floor = navPerToken × (1 − cashOutFeeBps / 10_000)`
  - `maxLossToHype = 1 − floor / pricePerToken`
- **`previewRedeem().fee` is informational:** it's the cash-out fee in motif tokens. The fee is actually taken in kind from each asset, and `amounts` are already net of it.
- **Deferred delivery:** if a stock can't be delivered (issuer paused it, or the receiver is on Coinbase's blocklist), the redeem still succeeds. That share goes to `deferred(asset, receiver)` and an `InKindDeferred` event fires. Show a "Claim" button that calls `claimDeferred(asset, to)`.
- **Slippage:** set `minTokensOut` and `minAmounts` from the preview minus your tolerance. Both revert with `Slippage()`. The holding fee keeps streaming between the preview and the block, so a redeem with `minAmounts` equal to the preview can revert: always leave some tolerance.
- **Holding fee:** `params().holdingFeeBps` a year (1% on the demo deployments), taken from every holding, 70% to the creator. NAV, `holdings()` and the previews already deduct it, so show them as they are. Show the rate in the disclosures.
- **Cash redemption:** `requestCashRedeem` moves the tokens into escrow and locks today's NAV. The keeper fills it once the market is open (prices fresh) and the sales stay within the oracle band, usually within minutes in market hours. The payout is the share's value at fill time, **capped** at `previewCashRedeem().maxUsdcOut`: show "up to X USDC", and explain that if prices fall before the fill, they get less. Show pending requests with a Cancel button (`RedemptionQueued` by owner, then `queuedRedemption(id).tokens > 0`). `RedemptionFillSkipped` means it is waiting for the market.
- **Gas:** the first mint or redeem after a quiet period also books the holding fee for each holding, so add headroom to gas estimates (viem's estimate × 1.3 is enough).

**Events** (all indexed by the subgraph)

| Contract | Event |
|---|---|
| MotifFactory | `MotifCreated(vault indexed, token indexed, creator indexed, index, name, symbol, story, theme, assets, weightsBps, motifClass, dividendMode)` |
| BasketVault | `Minted(payer indexed, receiver indexed, usdcIn, fee, tokensOut, pricePerToken, navPerToken, supplyAfter)` |
| BasketVault | `Redeemed(owner indexed, receiver indexed, tokens, assets, amounts, fees, supplyAfter)` |
| BasketVault | `Swept(asset indexed, usdcIn, amountOut, navPerToken)`, `SweepSkipped(asset indexed, usdcAmount, reason)` (reason 1 inactive, 2 stale, 3 float cap, 4 trade failed or rolled back after a post-trade check) |
| BasketVault | `NavCheckpoint(navPerToken, totalValue, supply, fresh, asOf)`, `Paused(mintPaused)` |
| BasketVault | `InKindDeferred(receiver indexed, asset indexed, amount)`, `DeferredClaimed(receiver indexed, asset indexed, to, amount)` |
| BasketVault | `FeeAccrued(token indexed, amount, kind)`; M3: `RedemptionQueued`, `RedemptionFilled` |
| FeeRouter | `FeeAccrued(vault indexed, token indexed, recipient indexed, amount, kind)`, `Claimed(recipient indexed, token indexed, amount)` |
| AssetRegistry | `AssetListed(asset indexed, config)`, `AssetUpdated(asset indexed, config)` |

**FeeRouter** (creator dashboard)

```solidity
function claimable(address recipient, address token) external view returns (uint256);
function claim(address token) external returns (uint256);
function claimTo(address token, address to) external returns (uint256);
```

Fee kinds: 0 Launch, 1 Mint, 2 Holding, 3 CashOut, 4 KeeperBounty. Creators earn in USDC (mint fee) and, from M3, in stocks (holding fee).

**AssetRegistry** (basket builder)

```solidity
function assets() external view returns (address[] memory);
function isActive(address asset) external view returns (bool);
function config(address asset) external view returns (AssetConfig memory); // adapter, feed, stalenessLimit, floatCapBps, bandBps, perSweepCapUsdc, status
```

`status`: 0 Unlisted, 1 Active, 2 Paused, 3 WindDown. Read a stock's ticker and name from the token's own `symbol()` / `name()`. Company names and sectors are in `deployments/<chainId>.json`.

### `deployments/<chainId>.json`

```json
{
  "chainId": 31337,
  "startBlock": 0,
  "deployer": "0x…",
  "keeper": "0x…",
  "treasury": "0x…",
  "mockIssuer": true,
  "subgraphUrl": "http://localhost:8000/subgraphs/name/motif",
  "contracts": {
    "MotifFactory": "0x…", "AssetRegistry": "0x…", "NavOracle": "0x…", "FeeRouter": "0x…",
    "USDC": "0x…", "IssuerAdapter": "0x…", "MockDex": "0x…", "MotifUpkeep": "0x…",
    "MotifTokenImpl": "0x…", "BasketVaultImpl": "0x…"
  },
  "assets": {
    "NVDA": { "token": "0x…", "feed": "0x…", "name": "NVIDIA", "sector": "Semiconductors" }
  }
}
```

`MockDex` exists only while `mockIssuer` is true. Anvil addresses are deterministic, and `deployments/31337.json` is committed.

### Subgraph

The schema is `subgraph/schema.graphql`: `Motif`, `BasketComponent`, `Asset`, `Trade`, `NavPoint`, `Holder`, `Position`, `Creator`, `CreatorEarning`, `DailyMotifStat`, `CashRedemption`. Ids are the vault address for `Motif`, and byte concatenations for composite entities (each type's description says which).

**M0 mapping coverage:** every entity is filled from events. Known gaps until M2:
- `Motif.navPerToken` only updates on mint, sweep and checkpoint.
- `DailyMotifStat.navOpen` is the NAV at the first event of the day.
- `Position.usdcPaid` is credited to the mint *receiver*.

### Local stack (`just dev`)

- Anvil at `http://127.0.0.1:8545`, chain 31337, 1-second blocks.
- graph-node at `http://localhost:8000/subgraphs/name/motif`.
- Wallets come from Anvil's standard mnemonic:
  - **0** deployer and guardian
  - **1–5** test buyers
  - **6–8** creators of the three seed motifs
  - **9** keeper: the forwarder `MotifUpkeep` accepts locally (Chainlink's forwarder on testnet and mainnet)
- `just price NVDA 200` changes a mock stock price, and the floor moves on the next read.
- `just keep` runs `MotifUpkeep`'s sweep and checkpoint jobs once, as the keeper bot (`automation/keeper`) does every 5 minutes.
- `just subgraph-check` checks the indexed subgraph against the chain.
- `just prices-refresh` re-stamps all feeds.

### Demo data (`Seed.s.sol`)

| Motif | Basket | Creator |
|---|---|---|
| `$ONCHAIN` Onchain Economy | COIN 40%, CRCL 30%, MSTR 30% | wallet 6 |
| `$ROBOTAXI` Robotaxi | TSLA 40%, GOOGL 35%, NVDA 25% | wallet 7 |
| `$AISUPER` AI Supercycle | NVDA 30%, MSFT 25%, META 25%, AMZN 20% | wallet 8 |

Wallets 1–5 then buy into all three. The keeper sweeps and checkpoints each motif. Wallet 2 redeems a third of its `$ONCHAIN`, wallet 4 a quarter of its `$ROBOTAXI`, and wallet 5 all of its `$AISUPER`. Then three cash redemptions are queued: wallet 3's `$ONCHAIN` request is filled, wallet 4 cancels its `$AISUPER` request, and wallet 1's `$ROBOTAXI` request waits for the keeper's next fill (`just keep`).

---

## Requested

*(Frontend: add requests here, newest first, with what you need and why.)*

## Done

- **2026-12-04:** Mainnet listing table (backend, M3): `contracts/script/CoinbaseListings.sol` lists the 13 Coinbase stocks with a feed and a pool (COIN left out: no supply or pools, but its ticker stays blocked for motif symbols), with name, sector, route pool and per-sweep cap ($8k–$45k). Fork-tested against the live chain. A mainnet `deployments/8453.json` will carry the same `assets` entries. Nothing changes for the frontend yet.
- **2026-12-04:** `CoinbaseB20Adapter` added (backend, M3): the real issuer adapter, the same `IIssuerAdapter` shape as `MockIssuerAdapter`. Each stock trades on one configured USDC pool (`routes(asset)`), and `canHold` asks Coinbase's policy registry. On mainnet, `issuerId()` is `COINBASE_B20` and `mockIssuer` is false. Fork tests run it on the real stocks and pools (`just fork-test`, read-only). Nothing changes for the frontend until a mainnet deploy.
- **2026-12-04:** TVL caps (backend, M3). New vault views `maxMintUsdc()` and `netDepositsUsdc()`, new mint errors `MotifTvlCapReached` and `GlobalTvlCapReached`, and factory views for the caps and total (see Rules). Non-breaking.
- **2026-12-04:** Subgraph indexes queued cash redemption (backend). New entity `CashRedemption` (status `QUEUED | FILLED | CANCELLED`, tokens, `lockedNav`, `usdcOut`, `skipCount`), `Motif.queuedCount`, and `Motif.cashRedemptions`. A fill also adds a `Trade` of the new kind `CASH_REDEEM` with `usdcOut` and `cashRedemption`, and counts in `tradeCount` and the daily `redeemCount`. Tokens in escrow leave the owner's `Position.balance` at request; the vault never appears as a holder. List a wallet's pending requests with `cashRedemptions(where: { owner: $wallet, status: QUEUED })`. Additive.
- **2026-12-04:** Queued cash redemption (backend, M3). New vault functions listed under "Cash redemption"; `fillQueued` now works. Events: `RedemptionQueued` and `RedemptionFilled` as in Seam v0, plus `RedemptionCancelled(id)` and `RedemptionFillSkipped(id)`. `MotifUpkeep` gains job 2 (fill). The subgraph indexes it as `CashRedemption` (see the next entry). The locked NAV is a cap, not a guarantee (see Rules). Non-breaking.
- **2026-12-04:** Holding fee (backend, M3). `params()` gains a 7th field, `holdingFeeBps` (appended, so existing decoders still read the first six). New views `pendingHoldingFee()` and `accrueHoldingFee()`. Holding fees reach creators in stocks through `FeeRouter` (`FeeAccrued` kind 2), so `CreatorEarning` rows appear per stock. Redeem `minAmounts` need tolerance (see Rules). Non-breaking.
- **2026-12-04:** Keeper runs from a Render worker until CRE Deploy Access is granted (backend). This is the
  project's only server, and it's temporary: a keeper bot (`automation/keeper/keep.sh`) calls
  `MotifUpkeep.checkUpkeep` every 5 minutes and sends `performUpkeep` from an allowed wallet when a job is due.
  The CRE workflow stays in the repo for when the workflow can be deployed; then the worker is shut down. If it
  stops, nothing breaks: after 6 hours without a keeper run anyone may call `sweep` and `checkpoint`. Nothing
  changes for the frontend.
- **2026-12-03:** Keeper automation moved from Chainlink Automation (retired) to Chainlink CRE (backend). `MotifUpkeep` gains `onReport(bytes,bytes)` and `setWorkflowOwner(address)`; the workflow lives in `automation/cre/motif-keep`. Live deployments get a new `contracts.MotifUpkeep` address through `just upkeep-replace-sepolia`. The frontend doesn't call the upkeep, so nothing changes for it.
- **2026-12-02:** Base Sepolia deploy path added (backend). `just deploy-sepolia` writes `deployments/84532.json` in the same shape as `31337.json`, with `subgraphUrl` set to the Studio query URL. Runbook: `docs/deploy-base-sepolia.md`. Non-breaking.
- **2026-12-03:** Base Sepolia is live (backend). `deployments/84532.json` holds the addresses and the Studio query URL; the frontend can point at chain 84532 now. No motifs exist there yet.
- **2026-12-02:** `MotifUpkeep` added (backend). It is the factory's keeper, so vaults take `sweep`/`checkpoint` from it. `deployments/<chainId>.json` gains `contracts.MotifUpkeep`, and `keeper` is now the address the upkeep accepts. `BasketVault.sweepNeeded()` became `sweepableUsdc()` (not used by the frontend), and `IMotifFactory` gains `isMotifVault(address)`. Non-breaking for the frontend.
- **2026-12-02:** `BasketVault.executeSweepTrade` added (backend). Each sweep trade now runs in its own call, so one trade failing a post-trade check is rolled back alone (`SweepSkipped` reason 4) instead of reverting the whole sweep. The frontend never calls it. Non-breaking.
- **2026-12-02:** Seam v0 drafted (backend). Waiting for frontend review before freezing at S0.
