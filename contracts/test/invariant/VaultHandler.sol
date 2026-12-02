// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BasketVault} from "../../src/core/BasketVault.sol";
import {MotifToken} from "../../src/core/MotifToken.sol";
import {MockUSDC} from "../../src/mocks/MockUSDC.sol";
import {MockAggregator} from "../../src/mocks/MockAggregator.sol";

/// @notice Drives one motif through random mints, redemptions, sweeps, price moves, time jumps, mint pauses
/// and hostile calls. Every check that needs a before/after view is done here and recorded in a ghost
/// variable; the invariant contract asserts on them (BuildPlan §6, invariants 1–5).
contract VaultHandler is Test {
    BasketVault public immutable vault;
    MotifToken public immutable token;
    MockUSDC public immutable usdc;
    address public immutable admin;
    address public immutable keeper;
    uint16 public immutable cashOutFeeBps;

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

    mapping(bytes32 => uint256) public calls;

    constructor(
        BasketVault vault_,
        MockAggregator[] memory feeds_,
        address admin_,
        address keeper_,
        address[] memory actors_
    ) {
        vault = vault_;
        token = MotifToken(vault_.token());
        usdc = MockUSDC(address(vault_.usdc()));
        admin = admin_;
        keeper = keeper_;
        (,,, uint16 fee,,) = vault_.params();
        cashOutFeeBps = fee;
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
        uint256 n = _assets.length;
        uint256[] memory before = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            before[i] = IERC20(_assets[i]).balanceOf(address(vault));
        }
        vm.prank(keeper);
        try vault.sweep(bound(maxUsdc, 0, type(uint128).max)) {} catch {}
        for (uint256 i; i < n; ++i) {
            uint256 nowBal = IERC20(_assets[i]).balanceOf(address(vault));
            bool isUsdc = i == n - 1;
            if (isUsdc ? nowBal > before[i] : nowBal < before[i]) sweepWrongWay = true;
            // A sweep converts USDC into stocks through the adapter; take what it actually did.
            expectedBalance[_assets[i]] = expectedBalance[_assets[i]] + nowBal - before[i];
        }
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

    function _actor(uint256 seed) internal view returns (address) {
        return _actors[seed % _actors.length];
    }

    /// Mint fee for `usdcIn`, recomputed independently: charged on top of the net amount, rounded up.
    function _mintFee(uint256 usdcIn) internal view returns (uint256) {
        (,, uint16 mintFeeBps,,,) = vault.params();
        uint256 d = 10_000 + uint256(mintFeeBps);
        return (usdcIn * mintFeeBps + d - 1) / d;
    }

    /// NAV is the sum of per-asset values, each rounded down. Shrinking holdings can lose up to 1 wei of value
    /// per asset to that rounding, which is (assets × 1e18 / supply) wei of NAV, plus 1 for the final division.
    function _navTolerance(uint256 supply) internal view returns (uint256) {
        return _assets.length * 1e18 / supply + 1;
    }
}
