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

deploy:
    cd contracts && forge script script/Deploy.s.sol --rpc-url {{rpc}} --broadcast --slow -q
    @echo "wrote {{deployment}}"
