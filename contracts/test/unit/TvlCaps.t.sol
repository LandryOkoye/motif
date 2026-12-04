// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {BasketVault} from "../../src/core/BasketVault.sol";
import {MotifFactory} from "../../src/core/MotifFactory.sol";
import {MotifToken} from "../../src/core/MotifToken.sol";

/// @notice Per-motif and global TVL caps (BuildPlan M3). Caps only stop new mints: redemption never
/// depends on them.
contract TvlCapsTest is Fixture {
    BasketVault internal other;

    function setUp() public override {
        super.setUp();
        address[] memory a = new address[](2);
        uint16[] memory w = new uint16[](2);
        (a[0], a[1]) = (address(stocks[0]), address(stocks[3]));
        (w[0], w[1]) = (5_000, 5_000);
        (, address v) = factory.createMotif(motifParams("OTHER", a, w));
        other = BasketVault(v);
    }

    function _caps(uint256 motifCap, uint256 globalCap) internal {
        vm.prank(admin);
        factory.setTvlCaps(motifCap, globalCap);
    }

    function _mintOther(address who, uint256 usdcIn) internal {
        usdc.mint(who, usdcIn);
        vm.startPrank(who);
        usdc.approve(address(other), usdcIn);
        other.mint(usdcIn, 0, who);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- per-motif cap

    function test_motifCap_stopsTheMintThatWouldPassIt() public {
        _caps(60_000e6, 0);
        mintAs(alice, 50_000e6);
        fund(bob, 15_000e6);
        vm.prank(bob);
        vm.expectPartialRevert(BasketVault.MotifTvlCapReached.selector);
        vault.mint(15_000e6, 0, bob);
    }

    /// maxMintUsdc is what still fits, mint fee included; a mint of that size goes through.
    function test_motifCap_maxMintFits() public {
        _caps(60_000e6, 0);
        mintAs(alice, 50_000e6);
        uint256 room = vault.maxMintUsdc();
        // 50k gross is 49,504.95 net of the 1% fee, so 10,495.05 net fits, or 10,600 gross.
        assertApproxEqAbs(room, 10_600e6, 1e6, "room under the cap, mint fee included");
        mintAs(bob, room);
        assertLe(vault.maxMintUsdc(), 2, "full");
    }

    /// The motif cap counts value at oracle prices, so a rally can fill it without any new mint.
    function test_motifCap_countsValueNotDeposits() public {
        _caps(60_000e6, 0);
        mintAs(alice, 50_000e6);
        sweepAll();
        for (uint256 i; i < feeds.length; ++i) {
            feeds[i].setPrice(feeds[i].answer() * 2);
        }
        assertEq(vault.maxMintUsdc(), 0);
        fund(bob, 100e6);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.MotifTvlCapReached.selector, 0));
        vault.mint(100e6, 0, bob);
    }

    /// Lowering the cap below the current TVL never stops holders from leaving.
    function test_motifCap_neverBlocksRedemption() public {
        mintAs(alice, 50_000e6);
        sweepAll();
        _caps(1e6, 1e6);
        redeemAs(alice, token.balanceOf(alice));
        assertEq(token.balanceOf(alice), 0);
    }

    // ---------------------------------------------------------------- global cap

    function test_globalCap_spansAllMotifs() public {
        _caps(0, 30_000e6);
        mintAs(alice, 20_000e6);
        usdc.mint(bob, 15_000e6);
        vm.startPrank(bob);
        usdc.approve(address(other), 15_000e6);
        vm.expectPartialRevert(BasketVault.GlobalTvlCapReached.selector);
        other.mint(15_000e6, 0, bob);
        vm.stopPrank();
        _mintOther(bob, 5_000e6); // what fits still goes through
    }

    /// Redemptions free room under the global cap, in kind or cash.
    function test_globalCap_redemptionsFreeRoom() public {
        _caps(0, 30_000e6);
        mintAs(alice, 29_000e6);
        uint256 before = other.maxMintUsdc();
        redeemAs(alice, token.balanceOf(alice) / 2);
        assertGt(other.maxMintUsdc(), before + 14_000e6, "half the deposits released");

        sweepAll();
        uint256 mid = other.maxMintUsdc();
        uint256 half = token.balanceOf(alice) / 2;
        vm.prank(alice);
        vault.requestCashRedeem(half, alice);
        assertEq(other.maxMintUsdc(), mid, "a queued request holds its room until the fill");
        vm.prank(keeper);
        vault.fillQueued(1);
        assertGt(other.maxMintUsdc(), mid, "the fill releases it");
    }

    // ---------------------------------------------------------------- net deposits

    function test_netDeposits_trackMintsAndRedemptions() public {
        mintAs(alice, 10_000e6);
        _mintOther(bob, 4_000e6);
        uint256 net = vault.netDepositsUsdc() + other.netDepositsUsdc();
        assertEq(factory.totalNetDepositsUsdc(), net, "factory total = sum of vaults");
        assertApproxEqAbs(net, uint256(14_000e6) * 100 / 101, 2, "net of the mint fee");

        redeemAs(alice, token.balanceOf(alice));
        MotifToken t = MotifToken(other.token());
        uint256 bobs = t.balanceOf(bob);
        vm.prank(bob);
        other.redeemInKind(bobs, new uint256[](3), bob);
        assertEq(factory.totalNetDepositsUsdc(), 0, "all released");
        assertEq(vault.netDepositsUsdc(), 0);
    }

    function test_noCaps_unlimited() public view {
        assertEq(vault.maxMintUsdc(), type(uint256).max);
    }

    // ---------------------------------------------------------------- access

    function test_onlyVaultsRecordDeposits() public {
        vm.prank(alice);
        vm.expectRevert(MotifFactory.NotMotifVault.selector);
        factory.recordNetDeposits(1e6);
    }

    function test_onlyParamRoleSetsCaps() public {
        vm.prank(alice);
        vm.expectRevert();
        factory.setTvlCaps(1, 1);
    }
}
