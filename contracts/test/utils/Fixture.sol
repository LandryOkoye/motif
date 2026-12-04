// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {MotifFactory} from "../../src/core/MotifFactory.sol";
import {BasketVault} from "../../src/core/BasketVault.sol";
import {MotifToken} from "../../src/core/MotifToken.sol";
import {FeeRouter} from "../../src/core/FeeRouter.sol";
import {AssetRegistry} from "../../src/registry/AssetRegistry.sol";
import {NavOracle} from "../../src/oracle/NavOracle.sol";
import {MockIssuerAdapter} from "../../src/adapters/MockIssuerAdapter.sol";
import {MockUSDC} from "../../src/mocks/MockUSDC.sol";
import {MockB20Stock} from "../../src/mocks/MockB20Stock.sol";
import {MockAggregator} from "../../src/mocks/MockAggregator.sol";
import {MockDex} from "../../src/mocks/MockDex.sol";
import {IAssetRegistry} from "../../src/interfaces/IAssetRegistry.sol";
import {IMotifFactory} from "../../src/interfaces/IMotifFactory.sol";
import {IFeeRouter} from "../../src/interfaces/IFeeRouter.sol";

/// @notice Deploys the full protocol against mocks, lists four stocks and launches one 3-asset motif.
abstract contract Fixture is Test {
    uint32 internal constant STALENESS = 1 hours;
    uint64 internal constant GRACE = 6 hours;
    uint16 internal constant MINT_FEE_BPS = 100; // 1%
    uint16 internal constant CASH_OUT_FEE_BPS = 50; // 0.5%
    uint16 internal constant HOLDING_FEE_BPS = 100; // 1% a year
    uint16 internal constant HOLDING_CREATOR_BPS = 7_000;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal creator = makeAddr("creator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");

    MockUSDC internal usdc;
    AssetRegistry internal registry;
    NavOracle internal oracle;
    MockDex internal dex;
    MockIssuerAdapter internal adapter;
    FeeRouter internal router;
    MotifFactory internal factory;

    MockB20Stock[] internal stocks;
    MockAggregator[] internal feeds;

    BasketVault internal vault;
    MotifToken internal token;

    function setUp() public virtual {
        vm.warp(1_750_000_000);
        vm.startPrank(admin);
        usdc = new MockUSDC();
        registry = new AssetRegistry(admin);
        oracle = new NavOracle(registry);
        dex = new MockDex(usdc, oracle);
        adapter = new MockIssuerAdapter(usdc, oracle, dex);
        router = new FeeRouter(admin, treasury);
        router.setCreatorShare(IFeeRouter.FeeKind.Mint, 5_000);
        router.setCreatorShare(IFeeRouter.FeeKind.CashOut, 0);
        router.setCreatorShare(IFeeRouter.FeeKind.Holding, HOLDING_CREATOR_BPS);
        factory = new MotifFactory(admin, usdc, registry, router, defaultParams(), GRACE);
        router.registerFactory(address(factory));
        factory.setKeeper(keeper, GRACE);

        _listStock("Coinbase Global (Mock)", "COIN", 250e8);
        _listStock("Circle Internet (Mock)", "CRCL", 90e8);
        _listStock("Strategy (Mock)", "MSTR", 300e8);
        _listStock("NVIDIA (Mock)", "NVDA", 180e8);
        vm.stopPrank();

        address[] memory assets = new address[](3);
        uint16[] memory weights = new uint16[](3);
        (assets[0], assets[1], assets[2]) = (address(stocks[0]), address(stocks[1]), address(stocks[2]));
        (weights[0], weights[1], weights[2]) = (4_000, 3_000, 3_000);
        vm.prank(creator);
        (address t, address v) = factory.createMotif(motifParams("ONCHAIN", assets, weights));
        token = MotifToken(t);
        vault = BasketVault(v);
    }

    function defaultParams() internal pure returns (BasketVault.Params memory) {
        return BasketVault.Params({
            alpha: 1e18,
            k: 1_000_000e18,
            mintFeeBps: MINT_FEE_BPS,
            cashOutFeeBps: CASH_OUT_FEE_BPS,
            bufferTargetBps: 200,
            initialNav: 1e18,
            holdingFeeBps: HOLDING_FEE_BPS
        });
    }

    function motifParams(string memory symbol, address[] memory assets, uint16[] memory weights)
        internal
        pure
        returns (IMotifFactory.MotifParams memory)
    {
        return IMotifFactory.MotifParams({
            name: string.concat("Motif ", symbol),
            symbol: symbol,
            story: "A story",
            theme: "crypto",
            assets: assets,
            weightsBps: weights,
            motifClass: 0,
            dividendMode: 0
        });
    }

    function _listStock(string memory name, string memory symbol, int256 price) internal {
        MockB20Stock s = new MockB20Stock(name, symbol);
        MockAggregator f = new MockAggregator(string.concat(symbol, " / USD"), price);
        // Give each stock some outside float so float caps have a base.
        s.mint(address(0xdead), 1_000_000e8);
        registry.list(
            address(s),
            IAssetRegistry.AssetConfig({
                adapter: address(adapter),
                feed: address(f),
                stalenessLimit: STALENESS,
                floatCapBps: 1_000,
                bandBps: 100,
                perSweepCapUsdc: 1_000_000e6,
                status: IAssetRegistry.Status.Active
            })
        );
        stocks.push(s);
        feeds.push(f);
    }

    // ---------------------------------------------------------------- helpers

    function fund(address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.prank(who);
        usdc.approve(address(vault), type(uint256).max);
    }

    function mintAs(address who, uint256 usdcIn) internal returns (uint256 out) {
        fund(who, usdcIn);
        vm.prank(who);
        out = vault.mint(usdcIn, 0, who);
    }

    function redeemAs(address who, uint256 tokens) internal {
        uint256[] memory mins = new uint256[](vault.components().length + 1);
        vm.prank(who);
        vault.redeemInKind(tokens, mins, who);
    }

    function sweepAll() internal {
        vm.prank(keeper);
        vault.sweep(type(uint256).max);
    }

    /// Refresh every feed's timestamp at its current price.
    function refreshFeeds() internal {
        for (uint256 i; i < feeds.length; ++i) {
            feeds[i].setPrice(feeds[i].answer());
        }
    }
}
