// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CoinbaseB20Adapter, IB20PolicyRegistry} from "../../src/adapters/CoinbaseB20Adapter.sol";
import {AssetRegistry} from "../../src/registry/AssetRegistry.sol";
import {NavOracle} from "../../src/oracle/NavOracle.sol";
import {FeeRouter} from "../../src/core/FeeRouter.sol";
import {MotifFactory} from "../../src/core/MotifFactory.sol";
import {BasketVault} from "../../src/core/BasketVault.sol";
import {MotifToken} from "../../src/core/MotifToken.sol";
import {IAssetRegistry} from "../../src/interfaces/IAssetRegistry.sol";
import {IMotifFactory} from "../../src/interfaces/IMotifFactory.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {CoinbaseListings} from "../../script/CoinbaseListings.sol";

/// @notice Fork-test harness for CoinbaseB20Adapter (BuildPlan M3). Never deployed: CoinbaseAdapter.t.sol runs
/// it inside one `eth_call` against Base mainnet, with its code injected by a state override and USDC credited
/// by a storage override, because Coinbase stocks are B20 precompiles a local Foundry fork can't execute
/// (docs/coinbase-probe.md). Nothing is sent or settled.
contract CoinbaseHarness is CoinbaseListings {
    struct Stock {
        address token;
        address feed;
        address pool;
    }

    struct AdapterResult {
        uint256 quoteOut; // oracle-implied stock for usdcIn
        uint256 bought; // stock actually received
        uint256 soldFor; // USDC back from selling everything bought
        uint256 boughtValueUsdc; // oracle value of what was bought (6 decimals)
        bool harnessCanHold;
        bool strangerCanHold;
    }

    struct VaultResult {
        uint256 tokensMinted;
        uint256 navAfterMint; // WAD
        uint256 bufferAfterSweep; // USDC
        uint256[] heldAfterSweep; // per component
        uint256 navAfterSweep;
        uint256[] inKindToStranger; // per holding, delivered to a fresh EOA
        uint256 cashPaid; // USDC from a queued cash redemption filled by the keeper
        uint256 cashCap;
        uint256 navAfterRedemptions;
        uint256 queueAfterFill;
    }

    struct ListingResult {
        string onchainSymbol; // the token's own symbol(), e.g. "NVDAc"
        uint8 decimals;
        bool active;
        bool fresh;
        uint256 quoteOut; // oracle-implied stock for the test buy
        uint256 bought; // what the route pool delivered
        bool contractCanHold;
    }

    IERC20 internal constant USDC = IERC20(0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
    IB20PolicyRegistry internal constant POLICY_REGISTRY =
        IB20PolicyRegistry(0x8453000000000000000000000000000000000002);

    AssetRegistry internal registry;
    NavOracle internal oracle;
    CoinbaseB20Adapter internal adapter;

    /// Plain CREATE. Forge's dynamic test linking rewrites `new X` in test files into a cheatcode that only works
    /// inside forge's own EVM, and this code runs on a real Base node.
    function _deploy(bytes memory creationCode, bytes memory args) internal returns (address a) {
        bytes memory code = bytes.concat(creationCode, args);
        assembly ("memory-safe") {
            a := create(0, add(code, 0x20), mload(code))
        }
        require(a != address(0), "deploy failed");
    }

    function _setUp(Stock[] calldata stocks) internal {
        registry = AssetRegistry(_deploy(type(AssetRegistry).creationCode, abi.encode(address(this))));
        oracle = NavOracle(_deploy(type(NavOracle).creationCode, abi.encode(registry)));
        adapter = CoinbaseB20Adapter(
            _deploy(
                type(CoinbaseB20Adapter).creationCode,
                abi.encode(address(this), USDC, oracle, POLICY_REGISTRY)
            )
        );
        for (uint256 i; i < stocks.length; ++i) {
            registry.list(
                stocks[i].token,
                IAssetRegistry.AssetConfig({
                    adapter: address(adapter),
                    feed: stocks[i].feed,
                    // Feeds hold their last value while the market is closed (probe finding 6).
                    stalenessLimit: 4 days,
                    floatCapBps: 1_000,
                    bandBps: 200,
                    perSweepCapUsdc: 25_000e6,
                    status: IAssetRegistry.Status.Active
                })
            );
            adapter.setRoute(stocks[i].token, stocks[i].pool);
        }
    }

    /// Lists every stock from CoinbaseListings, then buys `usdcEach` of each through its route.
    function runListings(uint256 usdcEach) external returns (ListingResult[] memory r) {
        registry = AssetRegistry(_deploy(type(AssetRegistry).creationCode, abi.encode(address(this))));
        oracle = NavOracle(_deploy(type(NavOracle).creationCode, abi.encode(registry)));
        adapter = CoinbaseB20Adapter(
            _deploy(
                type(CoinbaseB20Adapter).creationCode,
                abi.encode(address(this), USDC, oracle, POLICY_REGISTRY)
            )
        );
        _listCoinbaseStocks(registry, adapter);
        USDC.approve(address(adapter), type(uint256).max);

        Listing[] memory l = _coinbaseListings();
        r = new ListingResult[](l.length);
        for (uint256 i; i < l.length; ++i) {
            address t = l[i].token;
            r[i].onchainSymbol = IERC20Metadata(t).symbol();
            r[i].decimals = IERC20Metadata(t).decimals();
            r[i].active = registry.isActive(t);
            (,, r[i].fresh) = oracle.price(t);
            (r[i].quoteOut,) = adapter.quoteBuy(t, usdcEach);
            r[i].bought = adapter.buy(t, usdcEach, 0, address(this));
            r[i].contractCanHold = adapter.canHold(t, address(this));
        }
    }

    /// Buys `usdcIn` of one stock through the adapter, then sells everything bought.
    function runAdapter(Stock[] calldata stocks, uint256 usdcIn, address stranger)
        external
        returns (AdapterResult memory r)
    {
        _setUp(stocks);
        address stock = stocks[0].token;
        (r.quoteOut,) = adapter.quoteBuy(stock, usdcIn);
        USDC.approve(address(adapter), usdcIn);
        r.bought = adapter.buy(stock, usdcIn, 0, address(this));
        require(IERC20(stock).balanceOf(address(this)) == r.bought, "bought != balance");
        (uint256 v,,) = adapter.valueOf(stock, r.bought);
        r.boughtValueUsdc = v / 1e12;
        r.harnessCanHold = adapter.canHold(stock, address(this));
        r.strangerCanHold = adapter.canHold(stock, stranger);

        IERC20(stock).approve(address(adapter), r.bought);
        uint256 before = USDC.balanceOf(address(this));
        r.soldFor = adapter.sell(stock, r.bought, 0, address(this));
        require(USDC.balanceOf(address(this)) - before == r.soldFor, "soldFor != received");
    }

    /// The whole journey on real Coinbase stocks: launch a motif, mint, sweep into the stocks through the pools,
    /// redeem part in kind to a fresh EOA, and queue part as a cash redemption that the keeper fills.
    function runVault(Stock[] calldata stocks, uint16[] calldata weights, uint256 usdcIn, address stranger)
        external
        returns (VaultResult memory r)
    {
        _setUp(stocks);
        FeeRouter router =
            FeeRouter(_deploy(type(FeeRouter).creationCode, abi.encode(address(this), address(this))));
        BasketVault.Params memory defaults = BasketVault.Params({
            alpha: 1e18,
            k: 1_000_000e18,
            mintFeeBps: 100,
            cashOutFeeBps: 50,
            bufferTargetBps: 200,
            initialNav: 1e18,
            holdingFeeBps: 100
        });
        MotifFactory factory = MotifFactory(
            _deploy(
                type(MotifFactory).creationCode,
                abi.encode(address(this), USDC, registry, router, defaults, uint64(6 hours))
            )
        );
        router.registerFactory(address(factory));
        factory.setKeeper(address(this), 6 hours);

        address[] memory assets = new address[](stocks.length);
        for (uint256 i; i < stocks.length; ++i) {
            assets[i] = stocks[i].token;
        }
        (address t, address v) = factory.createMotif(
            IMotifFactory.MotifParams({
                name: "Fork Test",
                symbol: "FORK",
                story: "",
                theme: "",
                assets: assets,
                weightsBps: weights,
                motifClass: 0,
                dividendMode: 0
            })
        );
        BasketVault vault = BasketVault(v);
        MotifToken token = MotifToken(t);

        USDC.approve(v, usdcIn);
        r.tokensMinted = vault.mint(usdcIn, 0, address(this));
        (r.navAfterMint,,) = vault.navPerToken();

        vault.sweep(type(uint256).max);
        (,, r.bufferAfterSweep,) = vault.status();
        r.heldAfterSweep = new uint256[](stocks.length);
        for (uint256 i; i < stocks.length; ++i) {
            r.heldAfterSweep[i] = IERC20(stocks[i].token).balanceOf(v);
        }
        (r.navAfterSweep,,) = vault.navPerToken();

        // A quarter in kind, delivered straight to a fresh EOA.
        uint256 quarter = r.tokensMinted / 4;
        (address[] memory held,,) = vault.holdings();
        uint256[] memory before = new uint256[](held.length);
        for (uint256 i; i < held.length; ++i) {
            before[i] = IERC20(held[i]).balanceOf(stranger);
        }
        vault.redeemInKind(quarter, new uint256[](held.length), stranger);
        r.inKindToStranger = new uint256[](held.length);
        for (uint256 i; i < held.length; ++i) {
            r.inKindToStranger[i] = IERC20(held[i]).balanceOf(stranger) - before[i];
        }

        // A quarter as queued cash, filled by the keeper (this harness) through the pools.
        (, r.cashCap) = vault.previewCashRedeem(quarter);
        vault.requestCashRedeem(quarter, address(this));
        uint256 usdcBefore = USDC.balanceOf(address(this));
        vault.fillQueued(1);
        r.cashPaid = USDC.balanceOf(address(this)) - usdcBefore;
        r.queueAfterFill = vault.queueLength();
        (r.navAfterRedemptions,,) = vault.navPerToken();
        require(token.balanceOf(address(this)) == r.tokensMinted - 2 * quarter, "token balance");
    }
}
