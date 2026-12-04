import { Address, BigInt, Bytes } from "@graphprotocol/graph-ts";
import {
  Minted,
  NavCheckpoint,
  Paused,
  Redeemed,
  RedemptionCancelled,
  RedemptionFilled,
  RedemptionFillSkipped,
  RedemptionQueued,
  Swept,
} from "../generated/templates/BasketVault/BasketVault";
import { CashRedemption, Motif, NavPoint, Trade } from "../generated/schema";
import { eventId, getDailyStat, getHolder, getPosition } from "./helpers";

function addNavPoint(
  id: Bytes,
  motif: Motif,
  source: string,
  nav: BigInt,
  price: BigInt | null,
  supply: BigInt | null,
  fresh: boolean,
  timestamp: BigInt,
  block: BigInt
): void {
  let p = new NavPoint(id);
  p.motif = motif.id;
  p.source = source;
  p.navPerToken = nav;
  p.price = price;
  p.supply = supply;
  p.fresh = fresh;
  p.timestamp = timestamp;
  p.blockNumber = block;
  p.save();
}

export function handleMinted(event: Minted): void {
  let motif = Motif.load(event.address);
  if (motif == null) return;
  let p = event.params;
  let id = eventId(event);

  let t = new Trade(id);
  t.motif = motif.id;
  t.kind = "MINT";
  t.account = getHolder(p.payer).id;
  t.receiver = p.receiver;
  t.tokens = p.tokensOut;
  t.usdcIn = p.usdcIn;
  t.fee = p.fee;
  t.pricePerToken = p.pricePerToken;
  t.navPerToken = p.navPerToken;
  t.supplyAfter = p.supplyAfter;
  t.timestamp = event.block.timestamp;
  t.blockNumber = event.block.number;
  t.txHash = event.transaction.hash;
  t.save();

  // Payer-side cost basis. The receiver's balance is tracked by the token's Transfer handler.
  let pos = getPosition(motif.id, p.receiver);
  pos.usdcPaid = pos.usdcPaid.plus(p.usdcIn);
  pos.feesPaid = pos.feesPaid.plus(p.fee);
  pos.tokensMinted = pos.tokensMinted.plus(p.tokensOut);
  pos.updatedAt = event.block.timestamp;
  pos.save();

  motif.navPerToken = p.navPerToken;
  motif.lastPrice = p.pricePerToken;
  motif.totalSupply = p.supplyAfter;
  motif.tradeCount += 1;
  motif.volumeUsdc = motif.volumeUsdc.plus(p.usdcIn);
  motif.updatedAt = event.block.timestamp;
  motif.save();

  let s = getDailyStat(motif, event.block.timestamp);
  s.mintCount += 1;
  s.volumeUsdc = s.volumeUsdc.plus(p.usdcIn);
  s.tokensMinted = s.tokensMinted.plus(p.tokensOut);
  s.navClose = p.navPerToken;
  s.priceClose = p.pricePerToken;
  s.save();

  addNavPoint(id, motif, "MINT", p.navPerToken, p.pricePerToken, p.supplyAfter, true, event.block.timestamp, event.block.number);
}

export function handleRedeemed(event: Redeemed): void {
  let motif = Motif.load(event.address);
  if (motif == null) return;
  let p = event.params;

  let t = new Trade(eventId(event));
  t.motif = motif.id;
  t.kind = "REDEEM";
  t.account = getHolder(p.owner).id;
  t.receiver = p.receiver;
  t.tokens = p.tokens;
  let assets = new Array<Bytes>();
  for (let i = 0; i < p.assets.length; i++) assets.push(p.assets[i] as Bytes);
  t.redeemAssets = assets;
  t.redeemAmounts = p.amounts;
  t.redeemFees = p.fees;
  t.supplyAfter = p.supplyAfter;
  t.timestamp = event.block.timestamp;
  t.blockNumber = event.block.number;
  t.txHash = event.transaction.hash;
  t.save();

  let pos = getPosition(motif.id, p.owner);
  pos.tokensRedeemed = pos.tokensRedeemed.plus(p.tokens);
  pos.updatedAt = event.block.timestamp;
  pos.save();

  // In-kind redemption at the pro-rata share never lowers NAV per token, so the last NAV still stands.
  motif.totalSupply = p.supplyAfter;
  motif.tradeCount += 1;
  motif.updatedAt = event.block.timestamp;
  motif.save();

  let s = getDailyStat(motif, event.block.timestamp);
  s.redeemCount += 1;
  s.tokensRedeemed = s.tokensRedeemed.plus(p.tokens);
  s.save();
}

export function handleSwept(event: Swept): void {
  let motif = Motif.load(event.address);
  if (motif == null) return;
  motif.navPerToken = event.params.navPerToken;
  motif.lastSweepAt = event.block.timestamp;
  motif.updatedAt = event.block.timestamp;
  motif.save();
  addNavPoint(eventId(event), motif, "SWEEP", event.params.navPerToken, null, null, true, event.block.timestamp, event.block.number);
}

export function handleNavCheckpoint(event: NavCheckpoint): void {
  let motif = Motif.load(event.address);
  if (motif == null) return;
  let p = event.params;
  motif.navPerToken = p.navPerToken;
  motif.lastCheckpointAt = event.block.timestamp;
  motif.updatedAt = event.block.timestamp;
  motif.save();

  let s = getDailyStat(motif, event.block.timestamp);
  s.navClose = p.navPerToken;
  s.save();

  addNavPoint(eventId(event), motif, "CHECKPOINT", p.navPerToken, null, p.supply, p.fresh, event.block.timestamp, event.block.number);
}

export function handlePaused(event: Paused): void {
  let motif = Motif.load(event.address);
  if (motif == null) return;
  motif.mintPaused = event.params.mintPaused;
  motif.updatedAt = event.block.timestamp;
  motif.save();
}

// ---------------------------------------------------------------- queued cash redemption

function cashRedemptionId(vault: Address, requestId: BigInt): Bytes {
  return vault.concatI32(requestId.toI32());
}

export function handleRedemptionQueued(event: RedemptionQueued): void {
  let motif = Motif.load(event.address);
  if (motif == null) return;
  let p = event.params;
  let r = new CashRedemption(cashRedemptionId(event.address, p.id));
  r.motif = motif.id;
  r.requestId = p.id;
  r.owner = getHolder(p.owner).id;
  r.status = "QUEUED";
  r.tokens = p.tokens;
  r.lockedNav = p.lockedNav;
  r.skipCount = 0;
  r.requestedAt = event.block.timestamp;
  r.requestTx = event.transaction.hash;
  r.save();

  motif.queuedCount += 1;
  motif.updatedAt = event.block.timestamp;
  motif.save();
}

export function handleRedemptionFilled(event: RedemptionFilled): void {
  let motif = Motif.load(event.address);
  if (motif == null) return;
  let p = event.params;
  let r = CashRedemption.load(cashRedemptionId(event.address, p.id));
  if (r == null) return;
  r.status = "FILLED";
  r.receiver = p.receiver;
  r.usdcOut = p.usdcOut;
  r.closedAt = event.block.timestamp;
  r.closeTx = event.transaction.hash;
  r.save();

  // The escrowed tokens are burned now; the request moved them out of the owner's balance already.
  let supplyAfter = motif.totalSupply.minus(r.tokens);
  let t = new Trade(eventId(event));
  t.motif = motif.id;
  t.kind = "CASH_REDEEM";
  t.account = r.owner;
  t.receiver = p.receiver;
  t.tokens = r.tokens;
  t.usdcOut = p.usdcOut;
  t.cashRedemption = r.id;
  t.supplyAfter = supplyAfter;
  t.timestamp = event.block.timestamp;
  t.blockNumber = event.block.number;
  t.txHash = event.transaction.hash;
  t.save();

  let pos = getPosition(motif.id, Address.fromBytes(r.owner));
  pos.tokensRedeemed = pos.tokensRedeemed.plus(r.tokens);
  pos.updatedAt = event.block.timestamp;
  pos.save();

  motif.totalSupply = supplyAfter;
  motif.tradeCount += 1;
  motif.queuedCount -= 1;
  motif.updatedAt = event.block.timestamp;
  motif.save();

  let s = getDailyStat(motif, event.block.timestamp);
  s.redeemCount += 1;
  s.tokensRedeemed = s.tokensRedeemed.plus(r.tokens);
  s.save();
}

export function handleRedemptionCancelled(event: RedemptionCancelled): void {
  let motif = Motif.load(event.address);
  if (motif == null) return;
  let r = CashRedemption.load(cashRedemptionId(event.address, event.params.id));
  if (r == null) return;
  r.status = "CANCELLED";
  r.closedAt = event.block.timestamp;
  r.closeTx = event.transaction.hash;
  r.save();
  motif.queuedCount -= 1;
  motif.updatedAt = event.block.timestamp;
  motif.save();
}

export function handleRedemptionFillSkipped(event: RedemptionFillSkipped): void {
  let r = CashRedemption.load(cashRedemptionId(event.address, event.params.id));
  if (r == null) return;
  r.skipCount += 1;
  r.lastSkippedAt = event.block.timestamp;
  r.save();
}
