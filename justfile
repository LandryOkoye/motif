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
    cd contracts && FOUNDRY_PROFILE=fork forge test --match-path 'test/fork/CoinbaseProbe.t.sol' -vv
    contracts/script/probe/coinbase-probe.sh "${BASE_RPC_URL:-https://base-rpc.publicnode.com}"

# CoinbaseB20Adapter against the real Coinbase stocks and pools on Base mainnet (read-only eth_calls).
fork-test:
    cd contracts && FOUNDRY_PROFILE=fork forge test --match-path 'test/fork/*' -vv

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

# Scripts estimate gas with every transaction in one block, where the holding fee was just booked; on chain time
# passes between blocks and each transaction books it again, so the seed sends with 2x the estimate.
seed:
    cd contracts && forge script script/Seed.s.sol --rpc-url {{rpc}} --broadcast --slow -q --gas-estimate-multiplier 200
    @echo "seeded \$ONCHAIN, \$ROBOTAXI, \$AISUPER"

# Set a mock stock price, e.g. `just price COIN 312.50`. The floor moves on the next read.
price symbol usd:
    @cast send --rpc-url {{rpc}} --private-key "$(just _anvil-key 0)" \
        "$(jq -r '.assets.{{symbol}}.feed' {{deployment}})" "setPrice(int256)" "$(cast parse-units {{usd}} 8)" > /dev/null
    @echo "{{symbol}} = \${{usd}}"

# Re-stamp every mock feed at its current price (keeps a long-running chain fresh). net: anvil | base-sepolia
prices-refresh net="anvil":
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just _net {{net}} 0)"
    for feed in $(jq -r '.assets[].feed' "$dep"); do
        answer="$(cast call --rpc-url "$rpc" "$feed" 'answer()(int256)' | awk '{print $1}')"
        cast send --rpc-url "$rpc" --private-key "$key" "$feed" 'setPrice(int256)' "$answer" > /dev/null
    done
    echo "refreshed $(jq '.assets | length' "$dep") feeds"

# Run MotifUpkeep's sweep and checkpoint jobs as Chainlink would (wallet 9 / the deployer). net: anvil | base-sepolia
keep net="anvil":
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just _net {{net}} 9)"
    RPC_URL="$rpc" KEEPER_KEY="$key" UPKEEP_ADDRESS="$(jq -r '.contracts.MotifUpkeep' "$dep")" automation/keeper/keep.sh

# Run the keeper bot every 5 minutes (Ctrl-C to stop): the same loop the Render worker runs (render.yaml).
keep-loop net="base-sepolia":
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just _net {{net}} 9)"
    RPC_URL="$rpc" KEEPER_KEY="$key" UPKEEP_ADDRESS="$(jq -r '.contracts.MotifUpkeep' "$dep")" KEEP_INTERVAL=300 \
        automation/keeper/keep.sh

# ---------------------------------------------------------------- base sepolia (chain 84532)

# Deploy to Base Sepolia with DEPLOYER_KEY from .env and write deployments/84532.json.
deploy-sepolia:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${DEPLOYER_KEY:?set DEPLOYER_KEY in .env}" "${BASE_SEPOLIA_RPC_URL:?set BASE_SEPOLIA_RPC_URL in .env}"
    cd contracts && forge script script/Deploy.s.sol --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast --slow -q
    echo "wrote deployments/84532.json"

# Re-runnable: once $ONCHAIN exists it only buys more. The keeper sweeps the USDC (100 or more) on its next round.
# Demo data: launch $ONCHAIN (COIN, CRCL, MSTR) from the deployer and buy it with mock USDC.
demo-sepolia usdc="1000": (_demo "base-sepolia" usdc)

_demo net usdc:
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just _net {{net}} 0)"
    f="$(jq -r .contracts.MotifFactory "$dep")"; usdc="$(jq -r .contracts.USDC "$dep")"
    me="$(cast wallet address --private-key "$key")"
    asset() { jq -r ".assets.$1.token" "$dep"; }
    tx() { cast send -q --rpc-url "$rpc" --private-key "$key" "$@"; }
    just prices-refresh {{net}}
    if [ "$(cast call --rpc-url "$rpc" "$f" 'symbolTaken(bytes32)(bool)' "$(cast keccak ONCHAIN)")" = "false" ]; then
        tx "$f" 'createMotif((string,string,string,string,address[],uint16[],uint8,uint8))' \
            "(\"Onchain Economy\",\"ONCHAIN\",\"The companies building the rails: an exchange, a stablecoin issuer and the biggest corporate bitcoin treasury.\",\"crypto\",[$(asset COIN),$(asset CRCL),$(asset MSTR)],[4000,3000,3000],0,0)"
        echo "launched \$ONCHAIN"
    fi
    vault=""
    for v in $(cast call --rpc-url "$rpc" "$f" 'motifs(uint256,uint256)(address[])' 0 1000 | tr -d '[],'); do
        t="$(cast call --rpc-url "$rpc" "$v" 'token()(address)')"
        [ "$(cast call --rpc-url "$rpc" "$t" 'symbol()(string)')" = '"ONCHAIN"' ] && vault="$v" && break
    done
    [ -n "$vault" ] || { echo "\$ONCHAIN not found" >&2; exit 1; }
    amount="$(cast parse-units "{{usdc}}" 6)"
    tx "$usdc" 'mint(address,uint256)' "$me" "$amount"
    tx "$usdc" 'approve(address,uint256)' "$vault" "$amount"
    quote="$(cast call --rpc-url "$rpc" "$vault" 'previewMint(uint256)(uint256,uint256,uint256)' "$amount" | sed -n 1p | awk '{print $1}')"
    tx "$vault" 'mint(uint256,uint256,address)' "$amount" "$(echo "$quote * 99 / 100" | bc)" "$me"
    echo "bought \$ONCHAIN with {{usdc}} USDC (vault $vault)"
    echo "sweepable now: $(cast call --rpc-url "$rpc" "$vault" 'sweepableUsdc()(uint256)' | awk '{print $1}') (6 decimals); the keeper sweeps it at 100 USDC or more"

# Hex checkData for MotifUpkeep.checkUpkeep: job 0 = sweep, 1 = checkpoint (first 100 motifs).
upkeep-checkdata job:
    @cast abi-encode 'f(uint8,uint256,uint256)' {{job}} 0 100

# Allow a forwarder to run MotifUpkeep jobs (e.g. the CRE forwarder for the deployed workflow).
upkeep-forwarder forwarder net="base-sepolia":
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(just _net {{net}} 0)"
    cast send --rpc-url "$rpc" --private-key "$key" "$(jq -r '.contracts.MotifUpkeep' "$dep")" \
        'setForwarder(address,bool)' {{forwarder}} true > /dev/null
    echo "forwarder {{forwarder}} allowed"

# Build the subgraph for Base Sepolia and deploy it to Subgraph Studio (GRAPH_DEPLOY_KEY in .env).
subgraph-deploy-sepolia slug="motif":
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GRAPH_DEPLOY_KEY:?set GRAPH_DEPLOY_KEY in .env}"
    cd subgraph
    node scripts/abis.mjs && node scripts/networks.mjs
    pnpm exec graph codegen && pnpm exec graph build --network base-sepolia
    pnpm exec graph deploy {{slug}} --node https://api.studio.thegraph.com/deploy/ \
        --deploy-key "$GRAPH_DEPLOY_KEY" --version-label "v$(date +%s)"
    git checkout -- subgraph.yaml # `graph build --network` rewrites the committed (Anvil) manifest

# Swap the live MotifUpkeep for one built from the current source (vaults untouched; the factory re-points).
upkeep-replace-sepolia:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${DEPLOYER_KEY:?set DEPLOYER_KEY in .env}" "${BASE_SEPOLIA_RPC_URL:?set BASE_SEPOLIA_RPC_URL in .env}"
    cd contracts && forge script script/ReplaceUpkeep.s.sol --rpc-url "$BASE_SEPOLIA_RPC_URL" --broadcast --slow -q
    echo "MotifUpkeep = $(jq -r .contracts.MotifUpkeep ../deployments/84532.json)"

# Record the Studio query URL (shown on the subgraph's Studio page) in deployments/84532.json.
subgraph-url-sepolia url:
    #!/usr/bin/env bash
    set -euo pipefail
    f=deployments/84532.json
    jq --arg u '{{url}}' '.subgraphUrl = $u' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    echo "subgraphUrl = {{url}}"

# ---------------------------------------------------------------- chainlink cre (automation/cre)

# Point the motif-keep workflow at the deployed MotifUpkeep and install its dependencies.
cre-setup:
    #!/usr/bin/env bash
    set -euo pipefail
    f=automation/cre/motif-keep/config.base-sepolia.json
    jq --arg a "$(jq -r .contracts.MotifUpkeep deployments/84532.json)" '.upkeepAddress = $a' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    cd automation/cre/motif-keep && bun install --silent
    echo "upkeepAddress = $(jq -r .upkeepAddress ../../../$f)"

# Offline tests for the workflow (mocked chain).
cre-test:
    cd automation/cre/motif-keep && bun test && bun run typecheck

# Run one workflow round locally against Base Sepolia; add --broadcast to send the reports on-chain.
cre-simulate *flags:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${DEPLOYER_KEY:?set DEPLOYER_KEY in .env}"
    export PATH="$HOME/.cre/bin:$PATH"
    cd automation/cre && CRE_ETH_PRIVATE_KEY="$DEPLOYER_KEY" cre workflow simulate motif-keep --target staging-settings --non-interactive --trigger-index 0 {{flags}}

# The same loop runs as the Render worker (render.yaml) until the workflow is deployed to the CRE network.
# Run the workflow every 5 minutes with --broadcast, as the deployed workflow would (Ctrl-C to stop).
cre-run:
    #!/usr/bin/env bash
    set -euo pipefail
    export PATH="$HOME/.cre/bin:$PATH"
    : "${DEPLOYER_KEY:?set DEPLOYER_KEY in .env}"
    CRE_ETH_PRIVATE_KEY="$DEPLOYER_KEY" automation/cre/keep-loop.sh

# Deploy the workflow to the CRE network (needs `cre login` and Deploy Access on the CRE account).
cre-deploy:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${DEPLOYER_KEY:?set DEPLOYER_KEY in .env}"
    cd automation/cre && CRE_ETH_PRIVATE_KEY="$DEPLOYER_KEY" cre workflow deploy motif-keep --target staging-settings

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

# Prints `rpc=… dep=… key=…` for a network; the key is the Anvil wallet `index` locally, DEPLOYER_KEY elsewhere.
_net net index:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{net}}" in
        anvil) echo "rpc={{rpc}} dep=deployments/31337.json key=$(just _anvil-key {{index}})" ;;
        base-sepolia)
            : "${DEPLOYER_KEY:?set DEPLOYER_KEY in .env}" "${BASE_SEPOLIA_RPC_URL:?set BASE_SEPOLIA_RPC_URL in .env}"
            echo "rpc=$BASE_SEPOLIA_RPC_URL dep=deployments/84532.json key=$DEPLOYER_KEY" ;;
        *) echo "unknown net {{net}} (anvil | base-sepolia)" >&2; exit 1 ;;
    esac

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
