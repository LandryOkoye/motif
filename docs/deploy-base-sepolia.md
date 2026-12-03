# Deploying to Base Sepolia (chain 84532)

Coinbase has no tokenized stocks on Base Sepolia, so the testnet runs on the same mocks as Anvil: mock B20
stocks, mock price feeds, mock USDC and a mock DEX. They are permissionless on purpose (anyone can mint
mock USDC or set a mock price), so testnet prices are demo values, not market data.

## What you need

| Item | Where | `.env` |
|---|---|---|
| A **fresh** test wallet. Never one that holds real funds. | `cast wallet new` | `DEPLOYER_KEY=` |
| ~0.05 Base Sepolia ETH for that wallet | portal.cdp.coinbase.com/products/faucet (Base Sepolia) | |
| ~10 testnet LINK for that wallet | faucets.chain.link (Base Sepolia) | |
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

## 2. Register the Chainlink upkeeps

Register two upkeeps at automation.chain.link, connected with the deployer wallet on Base Sepolia:

1. Choose **Custom logic** as the trigger.
2. For **Target contract**, use `contracts.MotifUpkeep` from `deployments/84532.json`.
3. Set **Gas limit** to `5000000`.
4. Set **Starting balance** to 5 LINK.
5. For **checkData**, use `just upkeep-checkdata 0` for the sweep upkeep and `just upkeep-checkdata 1` for
   the checkpoint upkeep.

After each upkeep is registered, copy the **Forwarder address** from its page and allow it:

```
just upkeep-forwarder 0x<forwarder>
```

Chainlink then runs the jobs. The vaults never depend on it: if no keeper job succeeds for 6 hours, anyone
may call `sweep` and `checkpoint`.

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
