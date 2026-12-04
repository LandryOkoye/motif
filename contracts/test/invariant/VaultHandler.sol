// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BasketVault} from "../../src/core/BasketVault.sol";
import {MotifToken} from "../../src/core/MotifToken.sol";
import {MockUSDC} from "../../src/mocks/MockUSDC.sol";
import {MockAggregator} from "../../src/mocks/MockAggregator.sol";
import {MockDex} from "../../src/mocks/MockDex.sol";
import {IAssetRegistry} from "../../src/interfaces/IAssetRegistry.sol";
import {AssetRegistry} from "../../src/registry/AssetRegistry.sol";
import {IIssuerAdapter} from "../../src/interfaces/IIssuerAdapter.sol";

/// @notice Drives one motif through random mints, redemptions, sweeps, price moves, time jumps, mint pauses
/// and hostile calls. Every check that needs a before/after view is done here and recorded in a ghost
/// variable; the invariant contract asserts on them (BuildPlan §6, invariants 1–6).
contract VaultHandler is Test {
    BasketVault public immutable vault;
    MotifToken public immutable token;
    MockUSDC public immutable usdc;
    address public immutable admin;
    address public immutable keeper;
    uint16 public immutable cashOutFeeBps;
    MockDex public immutable dex;
    IAssetRegistry public immutable registry;

    MockAggregator[] internal _feeds;
    address[] internal _actors;
    /// every asset the vault can hold: components, then USDC (same order as holdings())
    address[] internal _assets;

    // ---------------------------------------------------------------- ghosts

    /// Invariant 1: a redeem of a valid amount reverted.
    bool public redeemReverted;
    /// Invariant 2: a redeemer didn't receive exactly floor(holding × tokens / supply) minus the fee.
    bool public redeemNotProRata;
    /// Invariant 3: a mint or redeem lowered navPerToken by more than valuation rounding.
    bool public navLowered;
    /// Invariant 5: what the vault should hold, updated only by the legitimate paths' expected deltas.
    mapping(address => uint256) public expectedBalance;
    /// Invariant 5: a sweep moved value the wrong way (USDC in, or stocks out).
    bool public sweepWrongWay;
    /// Invariant 6: a sweep trade broke the oracle band, the per-sweep cap or the float cap.
    bool public sweepOutOfBounds;
    /// Invariant 5: a holding-fee payout differed from the annual rate × time elapsed, or didn't reach the router.
    bool public holdingFeeWrong;
    /// Total holding fee paid per asset (checked against the FeeRouter's accounting).
    mapping(address => uint256) public holdingFeePaid;
    uint16 public immutable holdingFeeBps;
    /// Queued cash redemption: a fill paid more than the locked cap or than its sales raised, or sold the
    /// wrong way.
    bool public fillWrong;
    uint256[] internal _queued;
    uint64 internal _lastAccrual;

    mapping(bytes32 => uint256) public calls;

    constructor(
        BasketVault vault_,
        MockAggregator[] memory feeds_,
        address admin_,
        address keeper_,
        address[] memory actors_,
        MockDex dex_
    ) {
        dex = dex_;
        registry = vault_.registry();
        vault = vault_;
        token = MotifToken(vault_.token());
        usdc = MockUSDC(address(vault_.usdc()));
        admin = admin_;
        keeper = keeper_;
        (,,, uint16 fee,,, uint16 holdFee) = vault_.params();
        cashOutFeeBps = fee;
        holdingFeeBps = holdFee;
        _lastAccrual = vault_.lastFeeAccrual();
        _feeds = feeds_;
        _actors = actors_;
        (_assets,,) = vault_.holdings();
        for (uint256 i; i < _assets.length; ++i) {
            expectedBalance[_assets[i]] = IERC20(_assets[i]).balanceOf(address(vault_));
        }
        for (uint256 i; i < actors_.length; ++i) {
            vm.prank(actors_[i]);
            usdc.approve(address(vault_), type(uint256).max);
        }
    }

    function actors() external view returns (address[] memory) {
        return _actors;
    }

    function assets() external view returns (address[] memory) {
        return _assets;
    }

    // ---------------------------------------------------------------- legitimate paths

    function mint(uint256 actorSeed, uint256 usdcIn) external {
        calls["mint"]++;
        _payHoldingFee();
        address who = _actor(actorSeed);
        usdcIn = bound(usdcIn, 1, 2_000_000e6);
        usdc.mint(who, usdcIn);

        (uint256 navBefore,,) = vault.navPerToken();
        uint256 supplyBefore = token.totalSupply();
        vm.prank(who);
        try vault.mint(usdcIn, 0, who) returns (uint256) {
            expectedBalance[address(usdc)] += usdcIn - _mintFee(usdcIn);
            (uint256 navAfter,,) = vault.navPerToken();
            // From zero supply the NAV is the configured initial NAV, not a function of holdings.
            if (supplyBefore > 0 && navAfter + _navTolerance(token.totalSupply()) < navBefore) {
                navLowered = true;
            }
        } catch {
            // Mint may refuse (paused, stale price, zero output). Nothing moved.
        }
    }

    function redeem(uint256 actorSeed, uint256 fractionBps) external {
        calls["redeem"]++;
        _payHoldingFee();
        address who = _actor(actorSeed);
        uint256 balance = token.balanceOf(who);
        if (balance == 0) return;
        uint256 tokens = bound(fractionBps, 1, 10_000) * balance / 10_000;
        if (tokens == 0) tokens = 1;

        uint256 supply = token.totalSupply();
        (, uint256[] memory holdings,) = vault.holdings();
        uint256 n = _assets.length;
        uint256[] memory owed = new uint256[](n);
        uint256[] memory fees = new uint256[](n);
        uint256[] memory before = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            uint256 gross = holdings[i] * tokens / supply;
            fees[i] = (gross * cashOutFeeBps + 9_999) / 10_000;
            owed[i] = gross - fees[i];
            before[i] = IERC20(_assets[i]).balanceOf(who);
        }
        (uint256 navBefore,,) = vault.navPerToken();

        vm.prank(who);
        try vault.redeemInKind(tokens, new uint256[](n), who) {
            for (uint256 i; i < n; ++i) {
                if (IERC20(_assets[i]).balanceOf(who) - before[i] != owed[i]) redeemNotProRata = true;
                expectedBalance[_assets[i]] -= owed[i] + fees[i];
            }
            uint256 supplyAfter = token.totalSupply();
            (uint256 navAfter,,) = vault.navPerToken();
            if (supplyAfter > 0 && navAfter + _navTolerance(supplyAfter) < navBefore) navLowered = true;
        } catch {
            redeemReverted = true;
        }
    }

    function sweep(uint256 maxUsdc) external {
        calls["sweep"]++;
        _payHoldingFee();
        uint256 n = _assets.length;
        uint256[] memory before = new uint256[](n);
        uint256[] memory supplyBefore = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            before[i] = IERC20(_assets[i]).balanceOf(address(vault));
            supplyBefore[i] = IERC20(_assets[i]).totalSupply();
        }
        vm.recordLogs();
        vm.prank(keeper);
        try vault.sweep(bound(maxUsdc, 0, type(uint128).max)) {} catch {}
        _checkSweptTrades(before, supplyBefore);
        for (uint256 i; i < n; ++i) {
            uint256 nowBal = IERC20(_assets[i]).balanceOf(address(vault));
            bool isUsdc = i == n - 1;
            if (isUsdc ? nowBal > before[i] : nowBal < before[i]) sweepWrongWay = true;
            // A sweep converts USDC into stocks through the adapter; take what it actually did.
            expectedBalance[_assets[i]] = expectedBalance[_assets[i]] + nowBal - before[i];
        }
    }

    // ---------------------------------------------------------------- queued cash redemption

    function requestCash(uint256 actorSeed, uint256 fractionBps) external {
        calls["requestCash"]++;
        address who = _actor(actorSeed);
        uint256 balance = token.balanceOf(who);
        if (balance == 0) return;
        uint256 tokens = bound(fractionBps, 1, 10_000) * balance / 10_000;
        if (tokens == 0) return;
        _payHoldingFee();
        vm.prank(who);
        _queued.push(vault.requestCashRedeem(tokens, who));
    }

    function cancelCash(uint256 seed) external {
        calls["cancelCash"]++;
        if (_queued.length == 0) return;
        uint256 id = _queued[seed % _queued.length];
        BasketVault.CashRedemption memory r = vault.queuedRedemption(id);
        if (r.tokens == 0) return;
        _payHoldingFee();
        vm.prank(r.owner);
        vault.cancelCashRedeem(id);
    }

    /// The keeper fills the queue. Each fill pays at most the locked cap and at most what the share raised,
    /// stocks only leave the vault, and remaining holders' NAV doesn't fall.
    function fill(uint256 maxCount, bool marketOpen) external {
        calls["fill"]++;
        // Half the time the market has just opened: fresh prices, no DEX skew, so fills can go through.
        if (marketOpen) {
            for (uint256 i; i < _feeds.length; ++i) {
                int256 p = _feeds[i].answer();
                _feeds[i].setPrice(p == 0 ? int256(100e8) : p);
            }
            for (uint256 i; i < _assets.length - 1; ++i) {
                dex.setSkew(_assets[i], 0);
            }
        }
        _payHoldingFee();
        uint256 n = _assets.length;
        uint256[] memory before = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            before[i] = IERC20(_assets[i]).balanceOf(address(vault));
        }
        uint256 headBefore = vault.queueHead();
        (uint256 navBefore,, bool fresh) = vault.navPerToken();
        uint256[] memory caps = new uint256[](vault.queueTail() - headBefore);
        for (uint256 id = headBefore; id < vault.queueTail(); ++id) {
            BasketVault.CashRedemption memory r = vault.queuedRedemption(id);
            uint256 value = r.tokens * r.lockedNav / 1e18 / 1e12;
            caps[id - headBefore] = value - (value * cashOutFeeBps + 9_999) / 10_000;
        }

        vm.recordLogs();
        vm.prank(keeper);
        try vault.fillQueued(bound(maxCount, 1, 5)) {} catch {}
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 filled = keccak256("RedemptionFilled(uint256,address,uint256)");
        for (uint256 l; l < logs.length; ++l) {
            if (logs[l].emitter != address(vault) || logs[l].topics[0] != filled) continue;
            calls["filled"]++;
            uint256 id = uint256(logs[l].topics[1]);
            uint256 paid = abi.decode(logs[l].data, (uint256));
            if (paid > caps[id - headBefore]) fillWrong = true;
        }
        for (uint256 i; i < n; ++i) {
            uint256 nowBal = IERC20(_assets[i]).balanceOf(address(vault));
            if (i < n - 1 && nowBal > before[i]) fillWrong = true;
            expectedBalance[_assets[i]] = expectedBalance[_assets[i]] + nowBal - before[i];
        }
        uint256 supplyAfter = token.totalSupply();
        (uint256 navAfter,,) = vault.navPerToken();
        if (fresh && supplyAfter > 0 && navAfter + _navTolerance(supplyAfter) < navBefore) navLowered = true;
    }

    /// Anyone may pay out the holding fee.
    function accrueHoldingFee() external {
        calls["accrueHoldingFee"]++;
        _payHoldingFee();
    }

    // ---------------------------------------------------------------- environment

    /// Move a component's price between 0 and 3× (a 0 answer makes the feed unusable).
    function movePrice(uint256 feedSeed, uint256 pctOfCurrent) external {
        calls["movePrice"]++;
        MockAggregator f = _feeds[feedSeed % _feeds.length];
        int256 p = f.answer() * int256(bound(pctOfCurrent, 0, 300)) / 100;
        f.setPrice(p);
    }

    function refreshPrices() external {
        calls["refreshPrices"]++;
        for (uint256 i; i < _feeds.length; ++i) {
            int256 p = _feeds[i].answer();
            _feeds[i].setPrice(p == 0 ? int256(100e8) : p);
        }
    }

    /// Time passes: feeds go stale, the keeper grace period lapses.
    function warp(uint256 secs) external {
        calls["warp"]++;
        vm.warp(block.timestamp + bound(secs, 1, 3 days));
    }

    function toggleMintPause() external {
        calls["toggleMintPause"]++;
        (,,, bool paused) = vault.status();
        vm.prank(admin);
        vault.setMintPaused(!paused);
    }

    /// Push a component's DEX price up to 5% away from the oracle, either way (the band is 1%).
    function skewDex(uint256 assetSeed, int256 bps) external {
        calls["skewDex"]++;
        dex.setSkew(_assets[assetSeed % (_assets.length - 1)], bound(bps, -500, 500));
    }

    /// Tighten or loosen a component's per-sweep cap, float cap and band.
    function setCaps(uint256 assetSeed, uint256 perSweepUsdc, uint256 floatBps, uint256 bandBps) external {
        calls["setCaps"]++;
        address asset = _assets[assetSeed % (_assets.length - 1)];
        IAssetRegistry.AssetConfig memory c = registry.config(asset);
        c.perSweepCapUsdc = uint128(bound(perSweepUsdc, 0, 2_000_000e6));
        c.floatCapBps = uint16(bound(floatBps, 1, 10_000));
        c.bandBps = uint16(bound(bandBps, 1, 500));
        vm.prank(admin);
        AssetRegistry(address(registry)).update(asset, c);
    }

    // ---------------------------------------------------------------- hostile calls (must not move vault assets)

    function attack(uint256 actorSeed, uint256 which, uint256 amount) external {
        calls["attack"]++;
        address who = _actor(actorSeed);
        address asset = _assets[which % _assets.length];
        vm.startPrank(who);
        try IERC20(asset).transferFrom(address(vault), who, amount) {} catch {}
        try token.mint(who, amount) {} catch {}
        try token.burn(address(vault), amount) {} catch {}
        try vault.claimDeferred(asset, who) {} catch {}
        try vault.setMintPaused(true) {} catch {}
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- internals

    /// Pays the holding fee and checks it: each holding shrinks by exactly floor(held × rate × elapsed / year),
    /// recomputed here independently, and the FeeRouter receives that amount. Run before every vault action,
    /// so the action itself starts with nothing pending and its own checks see only its own effects.
    function _payHoldingFee() internal {
        uint256 n = _assets.length;
        address router = address(vault.feeRouter());
        uint256 elapsed = block.timestamp - _lastAccrual;
        uint256[] memory due = new uint256[](n);
        uint256[] memory before = new uint256[](n);
        uint256[] memory routerBefore = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            before[i] = IERC20(_assets[i]).balanceOf(address(vault));
            routerBefore[i] = IERC20(_assets[i]).balanceOf(router);
            // Every action is preceded by this payout, so nothing is booked yet: the fee is all still accruing.
            if (vault.holdingFeeOwed(_assets[i]) != 0) holdingFeeWrong = true;
            uint256 held = before[i] - vault.totalDeferred(_assets[i]);
            due[i] = held * holdingFeeBps * elapsed / (10_000 * 365 days);
        }
        vault.accrueHoldingFee();
        _lastAccrual = uint64(block.timestamp);
        for (uint256 i; i < n; ++i) {
            uint256 paid = before[i] - IERC20(_assets[i]).balanceOf(address(vault));
            // The vault computes the rate in WAD first, so it may round down by a unit more than this.
            if (paid > due[i] || paid + 1 < due[i]) holdingFeeWrong = true;
            if (IERC20(_assets[i]).balanceOf(router) - routerBefore[i] != paid) holdingFeeWrong = true;
            expectedBalance[_assets[i]] -= paid;
            holdingFeePaid[_assets[i]] += paid;
        }
    }

    /// Invariant 6, per Swept event: the stocks received are within the band of the oracle quote for the USDC
    /// spent, the USDC spent is within the per-sweep cap, and the holding stays within the float cap measured
    /// against the asset's supply before the sweep.
    function _checkSweptTrades(uint256[] memory before, uint256[] memory supplyBefore) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 swept = keccak256("Swept(address,uint256,uint256,uint256)");
        for (uint256 l; l < logs.length; ++l) {
            if (logs[l].emitter != address(vault) || logs[l].topics[0] != swept) continue;
            calls["swept"]++;
            address asset = address(uint160(uint256(logs[l].topics[1])));
            (uint256 usdcIn, uint256 amountOut,) = abi.decode(logs[l].data, (uint256, uint256, uint256));
            IAssetRegistry.AssetConfig memory c = registry.config(asset);
            (uint256 quote,) = IIssuerAdapter(c.adapter).quoteBuy(asset, usdcIn);
            uint256 i = _indexOf(asset);
            uint256 cap = supplyBefore[i] * c.floatCapBps / 10_000;
            if (amountOut * 10_000 < quote * (10_000 - c.bandBps)) sweepOutOfBounds = true;
            if (c.perSweepCapUsdc > 0 && usdcIn > c.perSweepCapUsdc) sweepOutOfBounds = true;
            if (before[i] + amountOut > cap + 1) sweepOutOfBounds = true;
        }
    }

    function _indexOf(address asset) internal view returns (uint256 i) {
        while (_assets[i] != asset) ++i;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return _actors[seed % _actors.length];
    }

    /// Mint fee for `usdcIn`, recomputed independently: charged on top of the net amount, rounded up.
    function _mintFee(uint256 usdcIn) internal view returns (uint256) {
        (,, uint16 mintFeeBps,,,,) = vault.params();
        uint256 d = 10_000 + uint256(mintFeeBps);
        return (usdcIn * mintFeeBps + d - 1) / d;
    }

    /// NAV is the sum of per-asset values, each rounded down. Shrinking holdings can lose up to 1 wei of value
    /// per asset to that rounding, which is (assets × 1e18 / supply) wei of NAV, plus 1 for the final division.
    function _navTolerance(uint256 supply) internal view returns (uint256) {
        return _assets.length * 1e18 / supply + 1;
    }
}
