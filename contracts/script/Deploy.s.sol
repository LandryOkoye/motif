// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";

import {MotifFactory} from "../src/core/MotifFactory.sol";
import {BasketVault} from "../src/core/BasketVault.sol";
import {FeeRouter} from "../src/core/FeeRouter.sol";
import {MotifUpkeep} from "../src/automation/MotifUpkeep.sol";
import {UpkeepSetup} from "./UpkeepSetup.sol";
import {AssetRegistry} from "../src/registry/AssetRegistry.sol";
import {NavOracle} from "../src/oracle/NavOracle.sol";
import {MockIssuerAdapter} from "../src/adapters/MockIssuerAdapter.sol";
import {MockUSDC} from "../src/mocks/MockUSDC.sol";
import {MockB20Stock} from "../src/mocks/MockB20Stock.sol";
import {MockAggregator} from "../src/mocks/MockAggregator.sol";
import {MockDex} from "../src/mocks/MockDex.sol";
import {IAssetRegistry} from "../src/interfaces/IAssetRegistry.sol";
import {IFeeRouter} from "../src/interfaces/IFeeRouter.sol";

/// @notice Deploys the protocol against mock Coinbase B20 stocks and writes deployments/<chainId>.json.
/// Runs on Anvil (31337) and Base Sepolia (84532). Coinbase has no tokenized stocks on Base Sepolia, so the
/// stocks, feeds, USDC and DEX are the same open mocks as locally.
///
/// Env (all optional on Anvil):
///   DEPLOYER_KEY   private key, required off Anvil. Ignored on Anvil, which always deploys from account 0:
///                  `just` loads .env, so the testnet key would otherwise sign local deploys with no Anvil ETH.
///   KEEPER         address allowed to call MotifUpkeep.performUpkeep until the Chainlink forwarders are
///                  added; defaults to Anvil account 9, or to the deployer on other chains
///   TREASURY       protocol fee recipient; defaults to the deployer
///   SUBGRAPH_URL   written into the deployment file
contract Deploy is Script, UpkeepSetup {
    string internal constant ANVIL_MNEMONIC = "test test test test test test test test test test test junk";

    struct Ticker {
        string symbol;
        string name;
        string sector;
        int256 price; // 8 decimals. Mock prices only, not market data.
    }

    MockUSDC internal usdc;
    AssetRegistry internal registry;
    NavOracle internal oracle;
    MockDex internal dex;
    MockIssuerAdapter internal adapter;
    FeeRouter internal router;
    MotifFactory internal factory;
    MotifUpkeep internal upkeep;

    string internal assetsJson;

    function run() external {
        bool local = block.chainid == 31337;
        require(local || block.chainid == 84532, "Deploy: Anvil or Base Sepolia only");
        // Off Anvil the well-known test mnemonic would hand the admin roles to anyone, so a key is required.
        uint256 deployerKey = local ? vm.deriveKey(ANVIL_MNEMONIC, 0) : vm.envUint("DEPLOYER_KEY");
        address deployer = vm.addr(deployerKey);
        address keeper = vm.envOr("KEEPER", local ? vm.addr(vm.deriveKey(ANVIL_MNEMONIC, 9)) : deployer);
        address treasury = vm.envOr("TREASURY", deployer);
        uint256 startBlock = block.number;

        vm.startBroadcast(deployerKey);
        usdc = new MockUSDC();
        registry = new AssetRegistry(deployer);
        oracle = new NavOracle(registry);
        dex = new MockDex(usdc, oracle);
        adapter = new MockIssuerAdapter(usdc, oracle, dex);
        router = new FeeRouter(deployer, treasury);
        router.setCreatorShare(IFeeRouter.FeeKind.Mint, 5_000);
        router.setCreatorShare(IFeeRouter.FeeKind.Holding, 7_000);
        factory = new MotifFactory(
            deployer,
            usdc,
            registry,
            router,
            BasketVault.Params({
                alpha: 1e18, // D7: price <= 2x NAV
                k: 1_000_000e18,
                mintFeeBps: 100,
                cashOutFeeBps: 50,
                bufferTargetBps: 200,
                initialNav: 1e18,
                holdingFeeBps: 100 // 1% a year, 70% to the creator
            }),
            6 hours
        );
        router.registerFactory(address(factory));
        // Launch-stage risk limits (BuildPlan M3): $1M per motif at oracle value, $5M net deposits in total.
        factory.setTvlCaps(1_000_000e6, 5_000_000e6);
        upkeep = _setUpUpkeep(factory, deployer, keeper);

        Ticker[] memory tickers = _tickers();
        string[] memory blocked = new string[](tickers.length);
        for (uint256 i; i < tickers.length; ++i) {
            _listStock(tickers[i], deployer);
            blocked[i] = tickers[i].symbol;
        }
        // Motif tickers may not copy a real stock ticker.
        factory.setSymbolBlocked(blocked, true);
        vm.stopBroadcast();

        _write(deployer, keeper, treasury, startBlock);
    }

    function _listStock(Ticker memory t, address floatHolder) internal {
        MockB20Stock s = new MockB20Stock(string.concat(t.name, " (Mock B20)"), t.symbol);
        MockAggregator f = new MockAggregator(string.concat(t.symbol, " / USD"), t.price);
        s.mint(floatHolder, 1_000_000e8); // outside float, so float caps have a base
        registry.list(
            address(s),
            IAssetRegistry.AssetConfig({
                adapter: address(adapter),
                feed: address(f),
                // Generous on local chains so the demo doesn't go stale over lunch. `just prices-refresh` re-stamps feeds.
                stalenessLimit: block.chainid == 31337 ? 3 days : 1 days,
                floatCapBps: 1_000,
                bandBps: 100,
                perSweepCapUsdc: 100_000e6,
                status: IAssetRegistry.Status.Active
            })
        );

        string memory key = t.symbol;
        vm.serializeAddress(key, "token", address(s));
        vm.serializeAddress(key, "feed", address(f));
        vm.serializeString(key, "name", t.name);
        string memory obj = vm.serializeString(key, "sector", t.sector);
        assetsJson = vm.serializeString("assets", t.symbol, obj);
    }

    function _write(address deployer, address keeper, address treasury, uint256 startBlock) internal {
        string memory c = "contracts";
        vm.serializeAddress(c, "MotifFactory", address(factory));
        vm.serializeAddress(c, "AssetRegistry", address(registry));
        vm.serializeAddress(c, "NavOracle", address(oracle));
        vm.serializeAddress(c, "FeeRouter", address(router));
        vm.serializeAddress(c, "USDC", address(usdc));
        vm.serializeAddress(c, "IssuerAdapter", address(adapter));
        vm.serializeAddress(c, "MockDex", address(dex));
        vm.serializeAddress(c, "MotifUpkeep", address(upkeep));
        vm.serializeAddress(c, "MotifTokenImpl", factory.tokenImplementation());
        string memory contractsJson = vm.serializeAddress(c, "BasketVaultImpl", factory.vaultImplementation());

        string memory r = "root";
        vm.serializeUint(r, "chainId", block.chainid);
        vm.serializeUint(r, "startBlock", startBlock);
        vm.serializeAddress(r, "deployer", deployer);
        vm.serializeAddress(r, "keeper", keeper);
        vm.serializeAddress(r, "treasury", treasury);
        vm.serializeBool(r, "mockIssuer", true);
        vm.serializeString(
            r, "subgraphUrl", vm.envOr("SUBGRAPH_URL", string("http://localhost:8000/subgraphs/name/motif"))
        );
        vm.serializeString(r, "contracts", contractsJson);
        string memory out = vm.serializeString(r, "assets", assetsJson);

        string memory path =
            string.concat(vm.projectRoot(), "/../deployments/", vm.toString(block.chainid), ".json");
        vm.writeJson(out, path);
        console2.log("wrote", path);
    }

    /// The 13 Coinbase Tokenized Stocks tickers live on Base as of Dec 2026 (BuildPlan §1).
    function _tickers() internal pure returns (Ticker[] memory t) {
        t = new Ticker[](13);
        t[0] = Ticker("AAPL", "Apple", "Technology", 280e8);
        t[1] = Ticker("AMZN", "Amazon", "Consumer", 230e8);
        t[2] = Ticker("COIN", "Coinbase Global", "Crypto", 300e8);
        t[3] = Ticker("CRCL", "Circle Internet Group", "Crypto", 100e8);
        t[4] = Ticker("GOOGL", "Alphabet Class A", "Technology", 300e8);
        t[5] = Ticker("INTC", "Intel", "Semiconductors", 40e8);
        t[6] = Ticker("META", "Meta Platforms", "Technology", 650e8);
        t[7] = Ticker("MSFT", "Microsoft", "Technology", 480e8);
        t[8] = Ticker("MSTR", "Strategy", "Crypto", 250e8);
        t[9] = Ticker("NVDA", "NVIDIA", "Semiconductors", 180e8);
        t[10] = Ticker("SNDK", "Sandisk", "Semiconductors", 200e8);
        t[11] = Ticker("SPCX", "SPCX", "Unknown", 150e8); // company and sector to confirm in the probe
        t[12] = Ticker("TSLA", "Tesla", "Automotive", 420e8);
    }
}
