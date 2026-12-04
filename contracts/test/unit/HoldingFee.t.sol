// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Fixture} from "../utils/Fixture.sol";
import {BasketVault} from "../../src/core/BasketVault.sol";
import {MotifFactory} from "../../src/core/MotifFactory.sol";

/// @notice The holding fee (BuildPlan §6, D5): an annual % of every holding, taken in kind, split between
/// the creator and the protocol through the FeeRouter.
contract HoldingFeeTest is Fixture {
    address[] internal assets;

    function setUp() public override {
        super.setUp();
        mintAs(alice, 50_000e6);
        sweepAll();
        mintAs(bob, 5_000e6); // leave some USDC above the buffer target, so every holding is non-zero
        (assets,,) = vault.holdings();
    }

    function _balances(address who) internal view returns (uint256[] memory b) {
        b = new uint256[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            b[i] = IERC20(assets[i]).balanceOf(who);
        }
    }

    /// After a year, 1% of every holding (stocks and USDC) has gone to the FeeRouter: 70% to the creator,
    /// the rest to the treasury.
    function test_paysTheAnnualRateInKindFromEveryHolding() public {
        uint256[] memory before = _balances(address(vault));
        uint256[] memory creatorBefore = new uint256[](assets.length);
        uint256[] memory treasuryBefore = new uint256[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            // USDC already holds mint fees; compare the change.
            creatorBefore[i] = router.claimable(creator, assets[i]);
            treasuryBefore[i] = router.claimable(treasury, assets[i]);
        }
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vault.accrueHoldingFee();

        uint256[] memory afterFee = _balances(address(vault));
        for (uint256 i; i < assets.length; ++i) {
            uint256 fee = before[i] * HOLDING_FEE_BPS / 10_000;
            assertGt(fee, 0, "every holding pays");
            assertApproxEqAbs(before[i] - afterFee[i], fee, 1, "1% of the holding");
            uint256 paid = before[i] - afterFee[i];
            uint256 toCreator = paid * HOLDING_CREATOR_BPS / 10_000;
            assertEq(router.claimable(creator, assets[i]) - creatorBefore[i], toCreator, "creator share");
            assertEq(
                router.claimable(treasury, assets[i]) - treasuryBefore[i], paid - toCreator, "protocol share"
            );
        }
    }

    function test_streamsProRataToTime() public {
        uint256 before = stocks[0].balanceOf(address(vault));
        vm.warp(vm.getBlockTimestamp() + 365 days / 4);
        vault.accrueHoldingFee();
        uint256 paid = before - stocks[0].balanceOf(address(vault));
        assertApproxEqAbs(paid, before * HOLDING_FEE_BPS / 4 / 10_000, 1, "a quarter of the annual fee");
    }

    /// The creator collects the fee in the stocks themselves.
    function test_creatorClaimsTheStocks() public {
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vault.accrueHoldingFee();
        uint256 owed = router.claimable(creator, address(stocks[0]));
        vm.prank(creator);
        router.claim(address(stocks[0]));
        assertEq(stocks[0].balanceOf(creator), owed);
    }

    function test_paysOncePerPeriod() public {
        vm.warp(vm.getBlockTimestamp() + 30 days);
        vault.accrueHoldingFee();
        uint256[] memory once = _balances(address(vault));
        vault.accrueHoldingFee();
        uint256[] memory twice = _balances(address(vault));
        for (uint256 i; i < assets.length; ++i) {
            assertEq(twice[i], once[i], "nothing more due in the same block");
        }
    }

    /// Views deduct the fee accrued so far, so a preview matches what the transaction pays out.
    function test_previewRedeemIncludesThePendingFee() public {
        vm.warp(vm.getBlockTimestamp() + 90 days);
        refreshFeeds();
        uint256 tokens = token.balanceOf(alice) / 2;
        (, uint256[] memory preview,) = vault.previewRedeem(tokens);
        uint256[] memory before = _balances(alice);

        uint256[] memory mins = new uint256[](assets.length);
        vm.prank(alice);
        vault.redeemInKind(tokens, mins, alice);

        uint256[] memory got = _balances(alice);
        for (uint256 i; i < assets.length; ++i) {
            assertEq(got[i] - before[i], preview[i], "preview = payout");
        }
    }

    function test_pendingHoldingFeeMatchesThePayout() public {
        vm.warp(vm.getBlockTimestamp() + 200 days);
        (, uint256[] memory pending) = vault.pendingHoldingFee();
        uint256[] memory before = _balances(address(vault));
        vault.accrueHoldingFee();
        uint256[] memory afterFee = _balances(address(vault));
        for (uint256 i; i < assets.length; ++i) {
            assertEq(before[i] - afterFee[i], pending[i]);
        }
    }

    /// With prices unchanged, NAV per token falls by the fee: about 1% over a year.
    function test_navFallsByTheFeeRate() public {
        (uint256 navBefore,,) = vault.navPerToken();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        refreshFeeds();
        (uint256 navAfter,,) = vault.navPerToken();
        assertApproxEqRel(navAfter, navBefore * (10_000 - HOLDING_FEE_BPS) / 10_000, 1e12);
    }

    /// Every vault interaction pays the fee first.
    /// Mint and redeem only book the fee (no transfers, to keep user gas low); sweep and checkpoint pay it out.
    function test_mintAndRedeemBookTheFeeKeeperJobsPayIt() public {
        address r = address(router);
        address s0 = address(stocks[0]);
        uint256 routerBefore = stocks[0].balanceOf(r);

        vm.warp(vm.getBlockTimestamp() + 10 days);
        refreshFeeds();
        mintAs(bob, 100e6);
        uint256 booked = vault.holdingFeeOwed(s0);
        assertGt(booked, 0, "mint books");
        assertEq(stocks[0].balanceOf(r), routerBefore, "mint pays nothing out");

        vm.warp(vm.getBlockTimestamp() + 10 days);
        redeemAs(bob, token.balanceOf(bob) / 2);
        assertGt(vault.holdingFeeOwed(s0), booked, "redeem books (its cash-out fee still goes to the router)");

        vm.warp(vm.getBlockTimestamp() + 10 days);
        refreshFeeds();
        sweepAll();
        assertEq(vault.holdingFeeOwed(s0), 0, "sweep pays everything booked");
        uint256 afterSweep = stocks[0].balanceOf(r);
        assertGt(afterSweep, routerBefore, "sweep");

        vm.warp(vm.getBlockTimestamp() + 10 days);
        vm.prank(keeper);
        vault.checkpoint();
        assertGt(stocks[0].balanceOf(r), afterSweep, "checkpoint");
    }

    /// Booking the fee doesn't change what holders own: holdings already excluded it.
    function test_bookingDoesNotMoveHoldings() public {
        vm.warp(vm.getBlockTimestamp() + 100 days);
        refreshFeeds();
        (, uint256[] memory before,) = vault.holdings();
        mintAs(bob, 1e6); // any interaction books the fee; a mint only adds USDC
        (, uint256[] memory afterBook,) = vault.holdings();
        for (uint256 i; i < assets.length - 1; ++i) {
            assertEq(afterBook[i], before[i], "stock holdings unchanged");
        }
    }

    /// A stock the issuer has paused can't move: its fee stays booked (still excluded from holdings) and is
    /// paid once the stock moves again. The other fees are paid, and redemption still works.
    function test_pausedStockStaysBookedAndRedeemStillWorks() public {
        stocks[0].setIssuerPaused(true);
        uint256 held = stocks[0].balanceOf(address(vault));
        uint256 usdcToRouter = usdc.balanceOf(address(router));
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vault.accrueHoldingFee();
        assertEq(stocks[0].balanceOf(address(vault)), held, "paused stock stays");
        uint256 booked = vault.holdingFeeOwed(address(stocks[0]));
        assertGt(booked, 0, "its fee stays booked");
        assertGt(usdc.balanceOf(address(router)), usdcToRouter, "USDC fee still paid");

        redeemAs(alice, token.balanceOf(alice) / 3);

        stocks[0].setIssuerPaused(false);
        vault.accrueHoldingFee();
        assertEq(vault.holdingFeeOwed(address(stocks[0])), 0, "paid once the stock moves");
        assertGe(stocks[0].balanceOf(address(router)), booked);
    }

    function test_factoryCapsTheRateAtFivePercent() public {
        BasketVault.Params memory p = defaultParams();
        p.holdingFeeBps = 501;
        vm.prank(admin);
        vm.expectRevert(MotifFactory.InvalidParams.selector);
        factory.setDefaults(p);

        p.holdingFeeBps = 500;
        vm.prank(admin);
        factory.setDefaults(p);
    }

    function test_zeroRateChargesNothing() public {
        BasketVault.Params memory p = defaultParams();
        p.holdingFeeBps = 0;
        vm.prank(admin);
        factory.setDefaults(p);
        address[] memory a = new address[](2);
        uint16[] memory w = new uint16[](2);
        (a[0], a[1]) = (address(stocks[0]), address(stocks[3]));
        (w[0], w[1]) = (5_000, 5_000);
        (, address v) = factory.createMotif(motifParams("NOFEE", a, w));
        BasketVault free = BasketVault(v);

        usdc.mint(alice, 1_000e6);
        vm.startPrank(alice);
        usdc.approve(v, 1_000e6);
        free.mint(1_000e6, 0, alice);
        vm.stopPrank();
        uint256 before = usdc.balanceOf(v);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        free.accrueHoldingFee();
        assertEq(usdc.balanceOf(v), before);
    }
}
