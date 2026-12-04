// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {BasketVault} from "../../src/core/BasketVault.sol";
import {MotifUpkeep} from "../../src/automation/MotifUpkeep.sol";

/// @notice Queued cash redemption (BuildPlan §6, D3): requested at a locked NAV, filled by `fillQueued` once
/// prices are fresh and the sales stay in the oracle band. The locked NAV caps the payout.
contract CashRedeemTest is Fixture {
    event RedemptionQueued(uint256 indexed id, address indexed owner, uint256 tokens, uint256 lockedNav);
    event RedemptionFilled(uint256 indexed id, address indexed receiver, uint256 usdcOut);
    event RedemptionFillSkipped(uint256 indexed id);

    address internal carol = makeAddr("carol");

    function setUp() public override {
        super.setUp();
        mintAs(alice, 50_000e6);
        mintAs(bob, 20_000e6);
        sweepAll();
    }

    function _request(address who, uint256 tokens) internal returns (uint256 id) {
        vm.prank(who);
        id = vault.requestCashRedeem(tokens, who);
    }

    function _fill() internal {
        vm.prank(keeper);
        vault.fillQueued(10);
    }

    function _setPrices(uint256 pct) internal {
        for (uint256 i; i < feeds.length; ++i) {
            feeds[i].setPrice(feeds[i].answer() * int256(pct) / 100);
        }
    }

    // ---------------------------------------------------------------- request and cancel

    function test_request_escrowsTokensAndLocksNav() public {
        uint256 tokens = token.balanceOf(alice) / 4;
        uint256 supply = token.totalSupply();
        (uint256 nav,,) = vault.navPerToken();

        vm.expectEmit(address(vault));
        emit RedemptionQueued(0, alice, tokens, nav);
        uint256 id = _request(alice, tokens);

        assertEq(token.balanceOf(address(vault)), tokens, "escrowed");
        assertEq(token.totalSupply(), supply, "still in supply until the fill");
        assertEq(vault.queueLength(), 1);
        BasketVault.CashRedemption memory r = vault.queuedRedemption(id);
        assertEq(r.owner, alice);
        assertEq(r.tokens, tokens);
        assertEq(r.lockedNav, nav);
    }

    function test_request_doesNotMoveNavForOthers() public {
        (uint256 before,,) = vault.navPerToken();
        _request(alice, token.balanceOf(alice) / 2);
        (uint256 afterRequest,,) = vault.navPerToken();
        assertEq(afterRequest, before);
    }

    function test_cancel_returnsTheTokens() public {
        uint256 bal = token.balanceOf(alice);
        uint256 id = _request(alice, bal / 2);
        vm.prank(alice);
        vault.cancelCashRedeem(id);
        assertEq(token.balanceOf(alice), bal);
        assertEq(token.balanceOf(address(vault)), 0);
    }

    function test_cancel_onlyTheOwner() public {
        uint256 id = _request(alice, 1e18);
        vm.prank(bob);
        vm.expectRevert(BasketVault.NotQueueOwner.selector);
        vault.cancelCashRedeem(id);
    }

    function test_cancel_notTwice() public {
        uint256 id = _request(alice, 1e18);
        vm.startPrank(alice);
        vault.cancelCashRedeem(id);
        vm.expectRevert(BasketVault.NotQueued.selector);
        vault.cancelCashRedeem(id);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- fill

    /// Prices unchanged: the redeemer gets their share's value in USDC, minus the cash-out fee.
    function test_fill_paysTheShareInUsdc() public {
        uint256 tokens = token.balanceOf(alice) / 4;
        (, uint256 maxOut) = vault.previewCashRedeem(tokens);
        uint256 id = _request(alice, tokens);
        uint256 before = usdc.balanceOf(alice);
        uint256 supply = token.totalSupply();

        vm.expectEmit(true, true, false, false, address(vault));
        emit RedemptionFilled(id, alice, 0);
        _fill();

        uint256 paid = usdc.balanceOf(alice) - before;
        assertApproxEqRel(paid, maxOut, 1e15, "about the locked value");
        assertLe(paid, maxOut, "never above it");
        assertEq(token.totalSupply(), supply - tokens, "escrow burned");
        assertEq(token.balanceOf(address(vault)), 0);
        assertEq(vault.queueLength(), 0);
    }

    /// Prices rose: the payout stops at the locked value and the rest stays with the remaining holders.
    function test_fill_cappedAtTheLockedNav() public {
        uint256 tokens = token.balanceOf(alice) / 4;
        (, uint256 maxOut) = vault.previewCashRedeem(tokens);
        _request(alice, tokens);
        _setPrices(120);
        (uint256 navBefore,,) = vault.navPerToken();

        uint256 before = usdc.balanceOf(alice);
        _fill();
        assertEq(usdc.balanceOf(alice) - before, maxOut, "paid the locked value");
        (uint256 navAfter,,) = vault.navPerToken();
        assertGt(navAfter, navBefore, "the excess stays with remaining holders");
    }

    /// Prices fell: the redeemer gets the value at fill time, so remaining holders don't cover the drop.
    function test_fill_paysLessWhenPricesFell() public {
        uint256 tokens = token.balanceOf(alice) / 4;
        (, uint256 maxOut) = vault.previewCashRedeem(tokens);
        _request(alice, tokens);
        _setPrices(80);
        (uint256 navBefore,,) = vault.navPerToken();

        uint256 before = usdc.balanceOf(alice);
        _fill();
        uint256 paid = usdc.balanceOf(alice) - before;
        assertLt(paid, maxOut * 85 / 100, "fill-time value, not the locked one");
        (uint256 navAfter,,) = vault.navPerToken();
        assertGe(navAfter + 10, navBefore, "remaining holders' NAV doesn't fall");
    }

    /// Market closed (stale prices): the request waits, then fills once prices are fresh.
    function test_fill_waitsForFreshPrices() public {
        uint256 id = _request(alice, 1e21);
        vm.warp(vm.getBlockTimestamp() + STALENESS + 1);

        vm.expectEmit(address(vault));
        emit RedemptionFillSkipped(id);
        _fill();
        assertEq(vault.queueLength(), 1, "still queued");

        refreshFeeds();
        _fill();
        assertEq(vault.queueLength(), 0, "filled");
    }

    /// A sale outside the oracle band rolls the fill back; nothing moved.
    function test_fill_waitsWhenTheSaleIsOutOfBand() public {
        _request(alice, 1e21);
        dex.setSkew(address(stocks[0]), -500); // 5% below the oracle; the band is 1%
        uint256 before = usdc.balanceOf(alice);
        uint256 held = stocks[0].balanceOf(address(vault));
        _fill();
        assertEq(usdc.balanceOf(alice), before, "nothing paid");
        assertEq(stocks[0].balanceOf(address(vault)), held, "nothing sold");
        assertEq(vault.queueLength(), 1);
    }

    /// First in, first out; `maxCount` bounds one call; cancelled requests are passed over.
    function test_fill_inOrderAndBounded() public {
        uint256 a = _request(alice, 1e21);
        uint256 b = _request(bob, 1e21);
        uint256 c = _request(alice, 1e21);
        vm.prank(bob);
        vault.cancelCashRedeem(b);

        vm.prank(keeper);
        vault.fillQueued(1);
        assertEq(vault.queuedRedemption(a).tokens, 0, "first filled");
        assertEq(vault.queuedRedemption(c).tokens, 1e21, "third waits");

        vm.prank(keeper);
        vault.fillQueued(1);
        assertEq(vault.queuedRedemption(c).tokens, 0, "cancelled one skipped, third filled");
        assertEq(vault.queueLength(), 0);
    }

    /// The fill takes the redeemer's share of the USDC buffer before the stock sales add to it. Prices fall so
    /// the cap doesn't bind, and the payout must equal the share's value computed here independently.
    function test_fill_doesNotShareInItsOwnSaleProceeds() public {
        mintAs(bob, 5_000e6); // leave a buffer
        uint256 tokens = token.balanceOf(alice) / 2;
        _request(alice, tokens);
        _setPrices(80);

        uint256 supply = token.totalSupply();
        (address[] memory assets, uint256[] memory held,) = vault.holdings();
        uint256 expected;
        for (uint256 i; i < assets.length; ++i) {
            uint256 gross = held[i] * tokens / supply;
            uint256 net = gross - (gross * CASH_OUT_FEE_BPS + 9_999) / 10_000;
            if (i == assets.length - 1) {
                expected += net;
            } else {
                (uint256 v,,) = adapter.valueOf(assets[i], net);
                expected += v / 1e12;
            }
        }
        uint256 before = usdc.balanceOf(alice);
        _fill();
        assertApproxEqAbs(
            usdc.balanceOf(alice) - before, expected, assets.length, "exactly the share's value"
        );
    }

    function test_fill_onlyKeeperBeforeGrace() public {
        _request(alice, 1e21);
        vm.prank(carol);
        vm.expectRevert(BasketVault.NotKeeper.selector);
        vault.fillQueued(10);
    }

    function test_executeFill_onlyTheVault() public {
        uint256 id = _request(alice, 1e21);
        vm.prank(keeper);
        vm.expectRevert(BasketVault.NotKeeper.selector);
        vault.executeFill(id);
    }

    /// In-kind redemption stays instant while requests wait.
    function test_inKindStillWorksWhileQueued() public {
        _request(alice, token.balanceOf(alice) / 2);
        vm.warp(vm.getBlockTimestamp() + STALENESS + 1); // market closed
        redeemAs(bob, token.balanceOf(bob));
        assertEq(token.balanceOf(bob), 0);
    }

    // ---------------------------------------------------------------- upkeep

    function test_upkeep_fillsWhenQueuedAndPricesFresh() public {
        MotifUpkeep upkeep = new MotifUpkeep(admin, factory, 1 hours, 10, 100e6);
        vm.startPrank(admin);
        upkeep.setForwarder(keeper, true);
        factory.setKeeper(address(upkeep), GRACE);
        vm.stopPrank();
        bytes memory checkData = abi.encode(uint8(2), uint256(0), uint256(10));

        (bool needed,) = upkeep.checkUpkeep(checkData);
        assertFalse(needed, "empty queue");

        _request(alice, 1e21);
        vm.warp(vm.getBlockTimestamp() + STALENESS + 1);
        (needed,) = upkeep.checkUpkeep(checkData);
        assertFalse(needed, "market closed");

        refreshFeeds();
        bytes memory data;
        (needed, data) = upkeep.checkUpkeep(checkData);
        assertTrue(needed);
        vm.prank(keeper);
        upkeep.performUpkeep(data);
        assertEq(vault.queueLength(), 0);
    }
}
