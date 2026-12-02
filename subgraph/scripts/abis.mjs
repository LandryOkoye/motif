// Copies the ABIs the subgraph indexes from Foundry's build output (contracts/out) into subgraph/abis,
// one compact line per file (generated; CI checks they match the build).
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const out = join(root, "..", "contracts", "out");
const names = ["MotifFactory", "BasketVault", "MotifToken", "AssetRegistry", "FeeRouter", "ERC20"];

mkdirSync(join(root, "abis"), { recursive: true });
for (const name of names) {
  const artifact = JSON.parse(readFileSync(join(out, `${name}.sol`, `${name}.json`), "utf8"));
  writeFileSync(join(root, "abis", `${name}.json`), JSON.stringify(artifact.abi) + "\n");
}
console.log(`copied ${names.length} ABIs`);
