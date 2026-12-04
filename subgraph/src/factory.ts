import { BigInt, DataSourceContext } from "@graphprotocol/graph-ts";
import { MotifCreated } from "../generated/MotifFactory/MotifFactory";
import { BasketVault, MotifToken } from "../generated/templates";
import { BasketComponent, Creator, Motif } from "../generated/schema";
import { ZERO } from "./helpers";

const INITIAL_NAV = BigInt.fromString("1000000000000000000"); // vault Params.initialNav on every deployment so far

export function handleMotifCreated(event: MotifCreated): void {
  let p = event.params;

  let creator = Creator.load(p.creator);
  if (creator == null) {
    creator = new Creator(p.creator);
    creator.motifCount = 0;
  }
  creator.motifCount += 1;
  creator.save();

  let m = new Motif(p.vault);
  m.index = p.index;
  m.vault = p.vault;
  m.token = p.token;
  m.creator = p.creator;
  m.name = p.name;
  m.symbol = p.symbol;
  m.story = p.story;
  m.theme = p.theme;
  m.motifClass = p.motifClass;
  m.dividendMode = p.dividendMode;
  m.totalSupply = ZERO;
  m.navPerToken = INITIAL_NAV;
  m.lastPrice = INITIAL_NAV;
  m.mintPaused = false;
  m.holderCount = 0;
  m.queuedCount = 0;
  m.tradeCount = 0;
  m.volumeUsdc = ZERO;
  m.createdAt = event.block.timestamp;
  m.createdBlock = event.block.number;
  m.updatedAt = event.block.timestamp;
  m.save();

  let assets = p.assets;
  let weights = p.weightsBps;
  for (let i = 0; i < assets.length; i++) {
    let c = new BasketComponent(p.vault.concat(assets[i]));
    c.motif = p.vault;
    c.asset = assets[i];
    c.position = i;
    c.targetBps = weights[i];
    c.save();
  }

  BasketVault.create(p.vault);
  let ctx = new DataSourceContext();
  ctx.setBytes("vault", p.vault);
  MotifToken.createWithContext(p.token, ctx);
}
