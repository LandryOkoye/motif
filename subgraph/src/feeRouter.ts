import { Address, Bytes } from "@graphprotocol/graph-ts";
import { Claimed, FeeAccrued } from "../generated/FeeRouter/FeeRouter";
import { Creator, CreatorEarning } from "../generated/schema";
import { ZERO } from "./helpers";

function getEarning(creator: Address, token: Bytes): CreatorEarning | null {
  if (Creator.load(creator) == null) return null; // protocol treasury or another non-creator
  let id = creator.concat(token);
  let e = CreatorEarning.load(id);
  if (e == null) {
    e = new CreatorEarning(id);
    e.creator = creator;
    e.token = token;
    e.accrued = ZERO;
    e.claimed = ZERO;
  }
  return e;
}

export function handleFeeAccrued(event: FeeAccrued): void {
  let e = getEarning(event.params.recipient, event.params.token);
  if (e == null) return;
  e.accrued = e.accrued.plus(event.params.amount);
  e.save();
}

export function handleClaimed(event: Claimed): void {
  let e = getEarning(event.params.recipient, event.params.token);
  if (e == null) return;
  e.claimed = e.claimed.plus(event.params.amount);
  e.save();
}
