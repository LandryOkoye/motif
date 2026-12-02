# Motif — one entry point for everything. Run `just` to list recipes.

set dotenv-load := true

rpc := env_var_or_default("RPC_URL", "http://127.0.0.1:8545")
deployment := "deployments/31337.json"

default:
    @just --list

# Install submodules and JS dependencies.
install:
    git submodule update --init --recursive
    pnpm install

# ---------------------------------------------------------------- contracts

build:
    cd contracts && forge build

test *args:
    cd contracts && forge test {{args}}

fmt:
    cd contracts && forge fmt

fmt-check:
    cd contracts && forge fmt --check

# Coinbase probe (BuildPlan §9): fork tests, then the pool-depth survey into docs/probe/. Read-only.
probe:
    cd contracts && forge test --match-path 'test/fork/*' -vv
    contracts/script/probe/coinbase-probe.sh "${BASE_RPC_URL:-https://base-rpc.publicnode.com}"

# ---------------------------------------------------------------- local stack

# Start a clean Anvil, deploy, seed the 3 demo motifs and deploy the subgraph locally.
dev: down up deploy seed subgraph-deploy
    @echo ""
    @echo "Motif local stack is up."
    @echo "  RPC       {{rpc}} (chain 31337)"
    @echo "  Subgraph  http://localhost:8000/subgraphs/name/motif"
    @echo "  Addresses {{deployment}}"

up:
    docker compose up -d
    @just _wait-rpc
    @just _wait-graph

down:
    docker compose down -v --remove-orphans

logs service="graph-node":
    docker compose logs -f {{service}}

deploy:
    cd contracts && forge script script/Deploy.s.sol --rpc-url {{rpc}} --broadcast --slow -q
    @echo "wrote {{deployment}}"

seed:
    cd contracts && forge script script/Seed.s.sol --rpc-url {{rpc}} --broadcast --slow -q
    @echo "seeded \$ONCHAIN, \$ROBOTAXI, \$AISUPER"

# Set a mock stock price, e.g. `just price COIN 312.50`. The floor moves on the next read.
price symbol usd:
    @cast send --rpc-url {{rpc}} --private-key "$(just _anvil-key 0)" \
        "$(jq -r '.assets.{{symbol}}.feed' {{deployment}})" "setPrice(int256)" "$(cast parse-units {{usd}} 8)" > /dev/null
    @echo "{{symbol}} = \${{usd}}"

# Re-stamp every mock feed at its current price (keeps a long-running Anvil fresh).
prices-refresh:
    #!/usr/bin/env bash
    set -euo pipefail
    key="$(just _anvil-key 0)"
    for feed in $(jq -r '.assets[].feed' {{deployment}}); do
        answer="$(cast call --rpc-url {{rpc}} "$feed" 'answer()(int256)' | awk '{print $1}')"
        cast send --rpc-url {{rpc}} --private-key "$key" "$feed" 'setPrice(int256)' "$answer" > /dev/null
    done
    echo "refreshed $(jq '.assets | length' {{deployment}}) feeds"

# Do what Chainlink Automation does: run MotifUpkeep's sweep and checkpoint jobs as the forwarder (wallet 9).
keep:
    #!/usr/bin/env bash
    set -euo pipefail
    key="$(just _anvil-key 9)"
    upkeep="$(jq -r '.contracts.MotifUpkeep' {{deployment}})"
    for job in 0 1; do
        out="$(cast call --rpc-url {{rpc}} "$upkeep" 'checkUpkeep(bytes)(bool,bytes)' "$(cast abi-encode 'f(uint8,uint256,uint256)' "$job" 0 100)")"
        needed="$(echo "$out" | sed -n 1p)"
        data="$(echo "$out" | sed -n 2p)"
        if [ "$needed" = "true" ]; then
            cast send --rpc-url {{rpc}} --private-key "$key" "$upkeep" 'performUpkeep(bytes)' "$data" > /dev/null
            echo "job $job: performed"
        else
            echo "job $job: nothing due"
        fi
    done

# ---------------------------------------------------------------- subgraph

subgraph-build:
    cd subgraph && node scripts/abis.mjs && node scripts/networks.mjs && pnpm exec graph codegen && pnpm exec graph build --network anvil

subgraph-deploy: subgraph-build
    cd subgraph && pnpm exec graph create --node http://localhost:8020/ motif
    cd subgraph && pnpm exec graph deploy --node http://localhost:8020/ --ipfs http://localhost:5001 --network anvil --version-label "v$(date +%s)" motif

# After `just dev`: check the indexed subgraph against the chain (every entity filled, totals match).
subgraph-check:
    node subgraph/scripts/check-seed.mjs {{deployment}}

# ---------------------------------------------------------------- CI

# Fails if regenerating committed generated files produces a diff.
gen-check: build
    cd subgraph && node scripts/abis.mjs
    git diff --exit-code -- subgraph/abis

# ---------------------------------------------------------------- internals

_anvil-key index:
    @cast wallet private-key "test test test test test test test test test test test junk" {{index}}

_wait-rpc:
    #!/usr/bin/env bash
    for i in $(seq 1 60); do cast block-number --rpc-url {{rpc}} > /dev/null 2>&1 && exit 0; sleep 1; done
    echo "anvil did not start" >&2; exit 1

_wait-graph:
    #!/usr/bin/env bash
    for i in $(seq 1 120); do
        curl -sf -X POST -H 'content-type: application/json' --data '{"jsonrpc":"2.0","id":1,"method":"subgraph_list","params":{}}' http://localhost:8020 > /dev/null 2>&1 && exit 0
        sleep 1
    done
    echo "graph-node did not start" >&2; exit 1
