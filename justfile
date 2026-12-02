# Motif — one entry point for everything. Run `just` to list recipes.

set dotenv-load := true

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
