import { Address, BigInt, dataSource } from "@graphprotocol/graph-ts";
import { Transfer } from "../generated/templates/MotifToken/MotifToken";
import { Motif } from "../generated/schema";
import { getDailyStat, getPosition } from "./helpers";

/// Balances (and holder counts) come from Transfer, so plain wallet-to-wallet transfers are counted too.
export function handleTransfer(event: Transfer): void {
  let vault = dataSource.context().getBytes("vault");
  let motif = Motif.load(vault);
  if (motif == null) return;
  let p = event.params;
  let delta = 0;

  if (p.from != Address.zero()) {
    let from = getPosition(vault, p.from);
    let wasHolder = from.balance.gt(BigInt.zero());
    from.balance = from.balance.minus(p.value);
    from.updatedAt = event.block.timestamp;
    from.save();
    if (wasHolder && from.balance.isZero()) delta -= 1;
  }
  if (p.to != Address.zero()) {
    let to = getPosition(vault, p.to);
    let wasEmpty = to.balance.isZero();
    to.balance = to.balance.plus(p.value);
    to.updatedAt = event.block.timestamp;
    to.save();
    if (wasEmpty && !p.value.isZero()) delta += 1;
  }

  if (delta != 0) {
    motif.holderCount += delta;
    motif.save();
    let s = getDailyStat(motif, event.block.timestamp);
    s.save();
  }
}
