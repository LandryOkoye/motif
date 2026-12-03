# Deploying to Base Sepolia (chain 84532)

Coinbase has no tokenized stocks on Base Sepolia, so the testnet runs on the same mocks as Anvil: mock B20
stocks, mock price feeds, mock USDC and a mock DEX. They are permissionless on purpose (anyone can mint
mock USDC or set a mock price), so testnet prices are demo values, not market data.

## What you need

| Item | Where | `.env` |
|---|---|---|
| A **fresh** test wallet. Never one that holds real funds. | `cast wallet new` | `DEPLOYER_KEY=` |
| ~0.05 Base Sepolia ETH for that wallet | portal.cdp.coinbase.com/products/faucet (Base Sepolia) | |
| A cre.chain.link account | cre.chain.link | |
| A subgraph named `motif` and its deploy key | thegraph.com/studio | `GRAPH_DEPLOY_KEY=` |
| An RPC URL. Avoid `sepolia.base.org`: it is load-balanced and reports stale nonces mid-deploy. | `https://base-sepolia-rpc.publicnode.com` | `BASE_SEPOLIA_RPC_URL=` |

## 1. Deploy the contracts

```
just deploy-sepolia
```

This writes `deployments/84532.json`. Until Chainlink is set up, the deployer is the only address allowed to
run the keeper jobs, and it can run them by hand:

```
just keep base-sepolia            # sweep and checkpoint, as Automation would
just prices-refresh base-sepolia  # re-stamp the mock feeds; they go stale after 1 day
```

## 2. Automate the keeper jobs with Chainlink CRE

Chainlink Automation stopped taking new upkeeps in 2026. Its replacement, the Chainlink Runtime Environment
(CRE), runs our workflow `automation/cre/motif-keep`. Every 5 minutes it reads `MotifUpkeep.checkUpkeep` for
both jobs, and when one is due it delivers the performData as a signed report to `MotifUpkeep.onReport`
through Chainlink's forwarder.

One-time setup:

1. Install the CLI with `curl -sSL https://app.chain.link/install.sh | bash`. To check the installer first,
   follow `install/README.md` in github.com/smartcontractkit/cre-cli. Then run `cre login` with your
   cre.chain.link account.
2. Install bun (bun.sh). CRE compiles TypeScript workflows with it.
3. Point the workflow at the upkeep: `just cre-setup`.

Try it locally:

```
just cre-test                  # offline tests, mocked chain
just cre-simulate              # one round against Base Sepolia, read-only
just cre-simulate --broadcast  # same, and send the reports through Chainlink's simulation forwarder
```

### Keep it running

Deploying a workflow to the CRE network needs **Deploy Access** on the CRE account, which Chainlink grants on
request and which takes a while. Until then, run the workflow on a timer yourself. Each round is a
`simulate --broadcast`, so the reports are real Base Sepolia transactions delivered through Chainlink's
simulation forwarder (already allowed on `MotifUpkeep`). The keeper wallet pays their gas.

```
just cre-run   # every 5 minutes, until Ctrl-C
```

To keep it running without your machine, deploy the same loop as a Render background worker. Render's free
plan has no background workers; the Starter plan is enough.

1. Create a **separate keeper wallet** for the server (`cast wallet new`), fund it with ~0.02 Base Sepolia ETH,
   and allow it on the upkeep: `just upkeep-forwarder 0x<keeper address>`. Keep the deployer key off servers.
2. Create a CRE API key: app.chain.link > Account Settings > API keys. The server can't run `cre login`.
3. In Render: **New > Blueprint**, pick this repo. It reads `render.yaml` and asks for `CRE_ETH_PRIVATE_KEY`
   (the keeper wallet's key) and `CRE_API_KEY`.
4. The worker's logs show one line per job and round, such as `sweep: nothing due` or
   `checkpoint: performed in 0x…`.

The image (`automation/cre/Dockerfile`) pins the CRE CLI and checks its sha256. To try it locally:

```
docker build -t motif-keep automation/cre
docker run --rm -e CRE_ETH_PRIVATE_KEY -e CRE_API_KEY motif-keep
```

Watch the keeper wallet's balance on a block explorer; rounds with nothing due cost nothing.

### Deploy it to the CRE network

Once Deploy Access is granted:

```
just cre-deploy
```

Then stop the Render worker (or `just cre-run`), so jobs don't run twice. The forwarder that delivers reports from a deployed workflow differs from the simulation forwarder. Find it
with `cre workflow supported-chains` or in the CRE docs, then allow it:

```
just upkeep-forwarder 0x<cre forwarder>
```

Finally, lock `onReport` to your workflow, because the simulation forwarder relays reports from anyone. The
owner is the address `cre whoami` shows as the workflow owner:

```
cast send --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_KEY" \
  "$(jq -r .contracts.MotifUpkeep deployments/84532.json)" 'setWorkflowOwner(address)' 0x<workflow owner>
```

A deployment made before CRE support can be upgraded in place with `just upkeep-replace-sepolia`. It deploys
a new upkeep, re-points the factory and updates `deployments/84532.json`; vaults and balances are untouched.
The vaults never depend on CRE: `just keep base-sepolia` runs the same jobs by hand, and if no keeper job
succeeds for 6 hours, anyone may call `sweep` and `checkpoint`.

## 3. Deploy the subgraph

```
just subgraph-deploy-sepolia
```

Copy the query URL from the subgraph's Studio page into the deployment file, so the frontend picks it up:

```
just subgraph-url-sepolia https://api.studio.thegraph.com/query/<id>/motif/version/latest
```

## 4. Commit the deployment

Commit `deployments/84532.json`. It holds addresses only, no keys. The raw broadcast logs in
`contracts/broadcast/` stay local.
