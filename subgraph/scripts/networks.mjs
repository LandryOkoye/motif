// Writes subgraph/networks.json from deployments/<chainId>.json so `graph build --network <name>` uses
// the deployed addresses and start block.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const networks = { anvil: 31337, "base-sepolia": 84532, base: 8453 };
const result = {};
for (const [network, chainId] of Object.entries(networks)) {
  const file = join(root, "..", "deployments", `${chainId}.json`);
  if (!existsSync(file)) continue;
  const d = JSON.parse(readFileSync(file, "utf8"));
  const entry = (address) => ({ address, startBlock: d.startBlock });
  result[network] = {
    MotifFactory: entry(d.contracts.MotifFactory),
    AssetRegistry: entry(d.contracts.AssetRegistry),
    FeeRouter: entry(d.contracts.FeeRouter),
  };
}
writeFileSync(join(root, "networks.json"), JSON.stringify(result, null, 2) + "\n");
console.log(`networks.json: ${Object.keys(result).join(", ") || "(no deployments)"}`);
