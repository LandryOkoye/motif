import { Address, BigInt, Bytes, ethereum } from "@graphprotocol/graph-ts";
import { DailyMotifStat, Holder, Motif, Position } from "../generated/schema";

export const ZERO = BigInt.zero();
const SECONDS_PER_DAY = 86400;

export function eventId(event: ethereum.Event): Bytes {
  return event.transaction.hash.concatI32(event.logIndex.toI32());
}

export function getHolder(address: Address): Holder {
  let h = Holder.load(address);
  if (h == null) {
    h = new Holder(address);
    h.save();
  }
  return h;
}

export function getPosition(motif: Bytes, holder: Address): Position {
  let id = motif.concat(holder);
  let p = Position.load(id);
  if (p == null) {
    getHolder(holder);
    p = new Position(id);
    p.motif = motif;
    p.holder = holder;
    p.balance = ZERO;
    p.usdcPaid = ZERO;
    p.feesPaid = ZERO;
    p.tokensMinted = ZERO;
    p.tokensRedeemed = ZERO;
    p.updatedAt = ZERO;
  }
  return p;
}

export function getDailyStat(motif: Motif, timestamp: BigInt): DailyMotifStat {
  let day = timestamp.toI32() / SECONDS_PER_DAY;
  let id = motif.id.concatI32(day);
  let s = DailyMotifStat.load(id);
  if (s == null) {
    s = new DailyMotifStat(id);
    s.motif = motif.id;
    s.day = day;
    s.date = BigInt.fromI32(day * SECONDS_PER_DAY);
    s.mintCount = 0;
    s.redeemCount = 0;
    s.volumeUsdc = ZERO;
    s.tokensMinted = ZERO;
    s.tokensRedeemed = ZERO;
    s.navOpen = motif.navPerToken;
    s.navClose = motif.navPerToken;
    s.priceClose = motif.lastPrice;
  }
  s.holderCount = motif.holderCount;
  return s;
}
