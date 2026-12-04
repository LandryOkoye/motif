// Checks the locally indexed subgraph against the chain after `just dev` (BuildPlan M2: "a test re-indexes
// the seed data with the expected totals"). Every schema entity must have rows, and the subgraph's totals
// must match what the contracts and their event logs say. Exits non-zero on the first mismatch.
//
// Needs `cast` (Foundry) on PATH. Usage: node scripts/check-seed.mjs [deployments/31337.json]
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const root = join(import.meta.dirname, "..", "..");
const dep = JSON.parse(readFileSync(process.argv[2] ?? join(root, "deployments", "31337.json"), "utf8"));
const rpc = process.env.RPC_URL ?? "http://127.0.0.1:8545";
const url = dep.subgraphUrl;

const MINTED = "Minted(address,address,uint256,uint256,uint256,uint256,uint256,uint256)";
const REDEEMED = "Redeemed(address,address,uint256,address[],uint256[],uint256[],uint256)";
const FILLED = "RedemptionFilled(uint256,address,uint256)";
const ENTITIES = [
  "motifs", "basketComponents", "assets", "trades", "navPoints",
  "holders", "positions", "creators", "creatorEarnings", "dailyMotifStats", "cashRedemptions",
];

let failures = 0;
function check(ok, what, detail = "") {
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${detail ? `  (${detail})` : ""}`);
  if (!ok) failures++;
}

const cast = (...args) => execFileSync("cast", args, { encoding: "utf8" }).trim();
const call = (to, sig, ...args) => cast("call", "--rpc-url", rpc, to, sig, ...args).split(" ")[0];
const logCount = (address, sig) =>
  JSON.parse(cast("logs", "--rpc-url", rpc, "--json", "--from-block", String(dep.startBlock), "--address", address, sig)).length;

async function query(q) {
  const res = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ query: q }),
  });
  const body = await res.json();
  if (body.errors) throw new Error(JSON.stringify(body.errors));
  return body.data;
}

// Wait until the subgraph has indexed up to the chain head as it is now.
const head = Number(cast("block-number", "--rpc-url", rpc));
for (let i = 0; ; i++) {
  const { _meta } = await query("{ _meta { block { number } hasIndexingErrors } }");
  if (_meta.block.number >= head) {
    check(!_meta.hasIndexingErrors, "no indexing errors");
    break;
  }
  if (i === 60) throw new Error(`subgraph stuck at block ${_meta.block.number}, chain at ${head}`);
  await new Promise((r) => setTimeout(r, 1000));
}

// 1. Every entity type in the schema is filled.
for (const e of ENTITIES) {
  const data = await query(`{ ${e}(first: 1) { id } }`);
  check(data[e].length > 0, `${e} has rows`);
}

// 2. Motif totals match the chain.
const { motifs } = await query(`{ motifs(first: 1000) {
  id symbol token totalSupply holderCount tradeCount queuedCount
  cashRedemptions(first: 1000) { requestId status tokens lockedNav usdcOut }
  positions(first: 1000) { holder { id } balance }
  dailyStats(first: 1000) { mintCount redeemCount }
} }`);
check(motifs.length === Number(call(dep.contracts.MotifFactory, "motifCount()(uint256)")), "motif count", `${motifs.length}`);

for (const m of motifs) {
  const supply = call(m.token, "totalSupply()(uint256)");
  check(m.totalSupply === supply, `$${m.symbol} totalSupply`, supply);

  const trades = logCount(m.id, MINTED) + logCount(m.id, REDEEMED) + logCount(m.id, FILLED);
  check(m.tradeCount === trades, `$${m.symbol} tradeCount = Minted + Redeemed + RedemptionFilled logs`, `${trades}`);

  // Queued cash redemptions: every request's status, tokens and locked NAV match the vault.
  const tail = Number(call(m.id, "queueTail()(uint256)"));
  check(m.cashRedemptions.length === tail, `$${m.symbol} one CashRedemption per request`, `${tail}`);
  let waiting = 0;
  for (const r of m.cashRedemptions) {
    const [, , tokens, lockedNav] = cast("call", "--rpc-url", rpc, m.id,
      "queuedRedemption(uint256)((address,address,uint256,uint256))", r.requestId)
      .replace(/[()]/g, "").split(",").map((x) => x.trim().split(" ")[0]);
    const pending = tokens !== "0";
    if (pending) waiting++;
    check(pending === (r.status === "QUEUED"), `$${m.symbol} request ${r.requestId} is ${r.status}`);
    if (pending) {
      check(r.tokens === tokens && r.lockedNav === lockedNav, `$${m.symbol} request ${r.requestId} tokens and locked NAV`);
    }
    if (r.status === "FILLED") check(r.usdcOut !== null && r.usdcOut !== "0", `$${m.symbol} request ${r.requestId} paid USDC`, r.usdcOut);
  }
  check(m.queuedCount === waiting, `$${m.symbol} queuedCount`, `${waiting}`);

  const daily = m.dailyStats.reduce((n, d) => n + d.mintCount + d.redeemCount, 0);
  check(daily === trades, `$${m.symbol} daily stats add up to the trades`, `${daily}`);

  let holders = 0;
  for (const p of m.positions) {
    const onchain = call(m.token, "balanceOf(address)(uint256)", p.holder.id);
    check(p.balance === onchain, `$${m.symbol} balance of ${p.holder.id.slice(0, 10)}`, onchain);
    if (onchain !== "0") holders++;
  }
  check(m.holderCount === holders, `$${m.symbol} holderCount`, `${holders}`);
}

// 3. Creator earnings match the FeeRouter: accrued - claimed = claimable.
const { creatorEarnings } = await query("{ creatorEarnings(first: 1000) { creator { id } token accrued claimed } }");
for (const e of creatorEarnings) {
  const claimable = call(dep.contracts.FeeRouter, "claimable(address,address)(uint256)", e.creator.id, e.token);
  const owed = (BigInt(e.accrued) - BigInt(e.claimed)).toString();
  check(owed === claimable, `creator ${e.creator.id.slice(0, 10)} earnings = FeeRouter.claimable`, claimable);
}

console.log(failures ? `\n${failures} check(s) failed` : "\nsubgraph matches the chain");
process.exit(failures ? 1 : 0);
