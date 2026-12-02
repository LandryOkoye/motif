import { Address, BigInt } from "@graphprotocol/graph-ts";
import {
  AssetListed,
  AssetListedConfigStruct,
  AssetUpdated,
} from "../generated/AssetRegistry/AssetRegistry";
import { ERC20 } from "../generated/AssetRegistry/ERC20";
import { Asset } from "../generated/schema";

const STATUS = ["Unlisted", "Active", "Paused", "WindDown"];

function apply(address: Address, c: AssetListedConfigStruct): void {
  let a = Asset.load(address);
  if (a == null) {
    a = new Asset(address);
    let erc20 = ERC20.bind(address);
    let symbol = erc20.try_symbol();
    let name = erc20.try_name();
    a.symbol = symbol.reverted ? "?" : symbol.value;
    a.name = name.reverted ? "?" : name.value;
  }
  a.adapter = c.adapter;
  a.feed = c.feed;
  a.status = STATUS[c.status];
  a.stalenessLimit = c.stalenessLimit;
  a.floatCapBps = c.floatCapBps;
  a.bandBps = c.bandBps;
  a.perSweepCapUsdc = c.perSweepCapUsdc;
  a.save();
}

export function handleAssetListed(event: AssetListed): void {
  apply(event.params.asset, event.params.config);
}

export function handleAssetUpdated(event: AssetUpdated): void {
  apply(event.params.asset, changetype<AssetListedConfigStruct>(event.params.config));
}
