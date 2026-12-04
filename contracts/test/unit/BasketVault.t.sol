// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {BasketVault} from "../../src/core/BasketVault.sol";
import {MockB20Stock} from "../../src/mocks/MockB20Stock.sol";
import {IAssetRegistry} from "../../src/interfaces/IAssetRegistry.sol";

contract BasketVaultMintTest is Fixture {
    function test_firstMint_paysInitialNavPlusFee() public {
        (uint256 out, uint256 fee, uint256 price) = vault.previewMint(101e6);
        assertEq(fee, 1e6, "1% fee on top");
        // At supply 0 the order pays the curve premium at its own midpoint: m(50 tokens) ~ 1.00005.
        assertApproxEqRel(out, 100e18, 0.0001e18, "~100 tokens at $1");
        assertLt(out, 100e18, "premium is never zero once supply grows");
        assertApproxEqRel(price, 1.01e18, 0.0001e18, "gross price per token");

        uint256 minted = mintAs(alice, 101e6);
        assertEq(minted, out, "mint matches preview");
        assertEq(token.balanceOf(alice), out);
        assertEq(usdc.balanceOf(address(vault)), 100e6, "net USDC buffered");
        assertEq(usdc.balanceOf(address(router)), 1e6, "fee at router");
        assertEq(router.claimable(creator, address(usdc)), 0.5e6, "creator half of mint fee");
        assertEq(router.claimable(treasury, address(usdc)), 0.5e6, "protocol half of mint fee");
    }

    function test_mint_priceIsAtLeastNav() public {
        mintAs(alice, 1_000_000e6);
        (uint256 nav,,) = vault.navPerToken();
        (,, uint256 gross) = vault.previewMint(1e6);
        uint256 net = gross * 10_000 / (10_000 + MINT_FEE_BPS);
        assertGe(net, nav, "price before fee >= NAV");
    }

    function test_mint_premiumIsBoundedByAlpha() public {
        mintAs(alice, 100_000_000e6); // huge supply, multiplier near 1 + alpha
        (uint256 nav,,) = vault.navPerToken();
        (,, uint256 gross) = vault.previewMint(1e6);
        uint256 net = gross * 10_000 / (10_000 + MINT_FEE_BPS);
        assertLe(net, nav * 2 + 1, "price <= (1 + alpha) * NAV");
    }

    function test_mint_doesNotLowerNav() public {
        mintAs(alice, 10_000e6);
        (uint256 before,,) = vault.navPerToken();
        mintAs(bob, 5_000e6);
        (uint256 afterNav,,) = vault.navPerToken();
        assertGe(afterNav, before);
    }

    function test_mint_revertsWhenOracleStale() public {
        mintAs(alice, 1_000e6);
        sweepAll(); // vault now holds stocks, so NAV depends on prices
        vm.warp(block.timestamp + STALENESS + 1);
        fund(bob, 100e6);
        vm.prank(bob);
        vm.expectRevert(BasketVault.StaleOracle.selector);
        vault.mint(100e6, 0, bob);
    }

    function test_mint_revertsWhenPaused() public {
        vm.prank(admin);
        vault.setMintPaused(true);
        fund(alice, 100e6);
        vm.prank(alice);
        vm.expectRevert(BasketVault.MintIsPaused.selector);
        vault.mint(100e6, 0, alice);
    }

    function test_mint_revertsBelowMinTokensOut() public {
        fund(alice, 101e6);
        vm.prank(alice);
        vm.expectRevert(BasketVault.Slippage.selector);
        vault.mint(101e6, 100e18 + 1, alice);
    }

    function test_setMintPaused_onlyGuardian() public {
        vm.prank(alice);
        vm.expectRevert(BasketVault.NotGuardian.selector);
        vault.setMintPaused(true);
    }

    /// Coinbase feeds price one raw token with the multiplier already applied, so a multiplier update on its
    /// own (dividend reinvested, split) must not move NAV; the feed update that accompanies it does.
    function test_multiplierChangeAloneDoesNotMoveNav() public {
        mintAs(alice, 10_000e6);
        sweepAll();
        (uint256 before,,) = vault.navPerToken();
        stocks[0].setMultiplier(2e18);
        (uint256 afterNav,,) = vault.navPerToken();
        assertEq(afterNav, before);
    }

    function test_navMovesWithStockPrice() public {
        mintAs(alice, 10_000e6);
        sweepAll();
        (uint256 before,,) = vault.navPerToken();
        feeds[0].setPrice(500e8); // COIN doubles
        (uint256 afterNav,,) = vault.navPerToken();
        assertGt(afterNav, before);
    }
}

contract BasketVaultRedeemTest is Fixture {
    function setUp() public override {
        super.setUp();
        mintAs(alice, 10_100e6);
        mintAs(bob, 5_000e6);
        sweepAll();
    }

    function test_redeem_paysExactProRataOfEveryHolding() public {
        (address[] memory assets, uint256[] memory holdings,) = vault.holdings();
        uint256 supply = token.totalSupply();
        uint256 tokens = token.balanceOf(alice) / 3;
        uint256[] memory before = new uint256[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            before[i] = MockB20Stock(assets[i]).balanceOf(alice);
        }

        (, uint256[] memory preview,) = vault.previewRedeem(tokens);
        redeemAs(alice, tokens);

        for (uint256 i; i < assets.length; ++i) {
            uint256 gross = holdings[i] * tokens / supply;
            uint256 fee = (gross * CASH_OUT_FEE_BPS + 9_999) / 10_000;
            uint256 got = MockB20Stock(assets[i]).balanceOf(alice) - before[i];
            assertEq(got, gross - fee, "exact pro-rata minus fee");
            assertEq(got, preview[i], "matches preview");
            assertGt(got, 0);
        }
    }

    function test_redeem_succeedsWhenOracleStale() public {
        vm.warp(block.timestamp + 30 days);
        (,, bool fresh) = vault.navPerToken();
        assertFalse(fresh);
        redeemAs(alice, token.balanceOf(alice));
        assertEq(token.balanceOf(alice), 0);
    }

    function test_redeem_succeedsWhenMintPaused() public {
        vm.prank(admin);
        vault.setMintPaused(true);
        redeemAs(alice, 1e18);
    }

    function test_redeem_succeedsWhenKeeperAbsentAndFeedsZero() public {
        for (uint256 i; i < feeds.length; ++i) {
            feeds[i].setPrice(0);
        }
        redeemAs(bob, token.balanceOf(bob));
        assertEq(token.balanceOf(bob), 0);
    }

    function test_redeem_haltedAsset_defersThatShareAndPaysTheRest() public {
        MockB20Stock halted = stocks[1];
        uint256 holding = halted.balanceOf(address(vault));
        uint256 tokens = token.balanceOf(alice);
        uint256 supply = token.totalSupply();
        halted.setIssuerPaused(true);

        redeemAs(alice, tokens);

        uint256 gross = holding * tokens / supply;
        uint256 owed = gross - (gross * CASH_OUT_FEE_BPS + 9_999) / 10_000;
        assertEq(vault.deferred(address(halted), alice), owed, "share recorded");
        assertEq(halted.balanceOf(alice), 0);
        assertGt(stocks[0].balanceOf(alice), 0, "other assets still paid");

        // Bob's later pro-rata excludes Alice's deferred amount.
        (, uint256[] memory h,) = vault.holdings();
        assertEq(h[1], halted.balanceOf(address(vault)) - owed);

        halted.setIssuerPaused(false);
        vm.prank(alice);
        vault.claimDeferred(address(halted), alice);
        assertEq(halted.balanceOf(alice), owed);
        assertEq(vault.totalDeferred(address(halted)), 0);
    }

    function test_redeem_receiverFailingPolicy_defersAndCanClaimElsewhere() public {
        MockB20Stock s = stocks[0];
        s.setListed(alice, true); // blocklisted
        redeemAs(alice, 1_000e18);
        uint256 owed = vault.deferred(address(s), alice);
        assertGt(owed, 0);

        address other = makeAddr("other");
        vm.prank(alice);
        vm.expectRevert(BasketVault.CannotHold.selector);
        vault.claimDeferred(address(s), alice);

        vm.prank(alice);
        vault.claimDeferred(address(s), other);
        assertEq(s.balanceOf(other), owed);
    }

    function test_redeem_feeGoesToRouterInKind() public {
        uint256 before = stocks[0].balanceOf(address(router));
        redeemAs(alice, 1_000e18);
        uint256 fee = stocks[0].balanceOf(address(router)) - before;
        assertGt(fee, 0);
        assertEq(router.claimable(treasury, address(stocks[0])), fee);
    }

    function test_redeem_doesNotLowerNav() public {
        (uint256 before,,) = vault.navPerToken();
        redeemAs(alice, token.balanceOf(alice) / 2);
        (uint256 afterNav,,) = vault.navPerToken();
        assertGe(afterNav, before);
    }

    function test_redeem_revertsBelowMinAmounts() public {
        (, uint256[] memory amounts,) = vault.previewRedeem(1e18);
        amounts[0] += 1;
        vm.prank(alice);
        vm.expectRevert(BasketVault.Slippage.selector);
        vault.redeemInKind(1e18, amounts, alice);
    }

    function test_redeem_revertsWhenTokensExceedBalance() public {
        uint256 bal = token.balanceOf(alice);
        uint256[] memory mins = new uint256[](4);
        vm.prank(alice);
        vm.expectRevert();
        vault.redeemInKind(bal + 1, mins, alice);
    }

    function test_redeem_lastHolderTakesEverythingMinusFee() public {
        redeemAs(bob, token.balanceOf(bob));
        redeemAs(alice, token.balanceOf(alice));
        assertEq(token.totalSupply(), 0);
        (, uint256[] memory h,) = vault.holdings();
        for (uint256 i; i < h.length; ++i) {
            assertEq(h[i], 0, "vault emptied (fees went to router)");
        }
    }
}

contract BasketVaultKeeperTest is Fixture {
    function setUp() public override {
        super.setUp();
        mintAs(alice, 100_000e6);
    }

    function test_sweep_rejectsRandomCallerBeforeGracePeriod() public {
        vm.prank(alice);
        vm.expectRevert(BasketVault.NotKeeper.selector);
        vault.sweep(type(uint256).max);
    }

    function test_sweep_acceptsAnyoneAfterGracePeriod() public {
        vm.warp(block.timestamp + GRACE);
        refreshFeeds();
        vm.prank(alice);
        vault.sweep(type(uint256).max);
        (uint64 lastSweep,,,) = vault.status();
        assertEq(lastSweep, block.timestamp);
    }

    function test_keeperSuccess_resetsGracePeriod() public {
        vm.warp(block.timestamp + GRACE - 1);
        sweepAll();
        vm.warp(block.timestamp + GRACE - 1);
        vm.prank(alice);
        vm.expectRevert(BasketVault.NotKeeper.selector);
        vault.checkpoint();
    }

    function test_sweep_buysTowardTargetWeightsAndKeepsBuffer() public {
        sweepAll();
        (address[] memory assets, uint256[] memory h, uint16[] memory w) = vault.holdings();
        (uint256 total,,) = vault.totalValue();
        uint256 buffer = h[h.length - 1];
        assertApproxEqRel(buffer * 1e12, total * 200 / 10_000, 0.01e18, "~2% buffer");
        for (uint256 i; i < assets.length - 1; ++i) {
            (uint256 v,,) = adapter.valueOf(assets[i], h[i]);
            assertApproxEqRel(v, total * w[i] / 10_000 * 98 / 100, 0.01e18, "component near target");
        }
    }

    function test_sweep_holdsUsdcWhenBandBreached() public {
        dex.setSkew(address(stocks[0]), 200); // 2% above oracle, band is 1%
        uint256 bufferBefore = usdc.balanceOf(address(vault));
        sweepAll();
        assertEq(stocks[0].balanceOf(address(vault)), 0, "no COIN bought outside band");
        assertGt(stocks[1].balanceOf(address(vault)), 0, "others still bought");
        assertGt(usdc.balanceOf(address(vault)), bufferBefore * 40 / 100, "COIN's share stays as USDC");
    }

    function test_sweep_respectsPerSweepCap() public {
        IAssetRegistry.AssetConfig memory c = registry.config(address(stocks[0]));
        c.perSweepCapUsdc = 1_000e6;
        vm.prank(admin);
        registry.update(address(stocks[0]), c);
        sweepAll();
        (uint256 v,,) = adapter.valueOf(address(stocks[0]), stocks[0].balanceOf(address(vault)));
        assertLe(v, 1_000e18 + 1e18);
    }

    function test_sweep_respectsFloatCap() public {
        IAssetRegistry.AssetConfig memory c = registry.config(address(stocks[0]));
        c.floatCapBps = 1; // 0.01% of supply
        vm.prank(admin);
        registry.update(address(stocks[0]), c);
        sweepAll();
        uint256 cap = stocks[0].totalSupply() * 1 / 10_000;
        assertLe(stocks[0].balanceOf(address(vault)), cap + 1);
    }

    /// A fill better than the oracle near the float cap must not overshoot the cap or block the other trades.
    function test_sweep_favourableFillNearFloatCapStaysUnderCapAndOthersStillBuy() public {
        IAssetRegistry.AssetConfig memory c = registry.config(address(stocks[0]));
        c.floatCapBps = 1;
        vm.prank(admin);
        registry.update(address(stocks[0]), c);
        dex.setSkew(address(stocks[0]), -50); // 0.5% better than the oracle, inside the 1% band
        uint256 cap = stocks[0].totalSupply() * 1 / 10_000;
        sweepAll();
        assertGt(stocks[0].balanceOf(address(vault)), 0, "bought up to the cap");
        assertLe(stocks[0].balanceOf(address(vault)), cap, "never above the cap");
        assertGt(stocks[1].balanceOf(address(vault)), 0, "other components still bought");
    }

    /// A trade whose fill breaks a check after the fact is rolled back on its own.
    function test_sweep_fillFarBetterThanOracleIsRolledBackAlone() public {
        IAssetRegistry.AssetConfig memory c = registry.config(address(stocks[0]));
        c.floatCapBps = 1;
        vm.prank(admin);
        registry.update(address(stocks[0]), c);
        dex.setSkew(address(stocks[0]), -500); // 5% better: overshoots even the margin
        sweepAll();
        assertEq(stocks[0].balanceOf(address(vault)), 0, "overshooting trade rolled back");
        assertGt(stocks[1].balanceOf(address(vault)), 0, "other components still bought");
    }

    function test_executeSweepTrade_onlyTheVault() public {
        vm.prank(keeper);
        vm.expectRevert(BasketVault.NotKeeper.selector);
        vault.executeSweepTrade(address(stocks[0]), 1e6);
    }

    function test_sweep_skipsWhenOracleStale() public {
        mintAs(bob, 1_000e6);
        vm.warp(block.timestamp + STALENESS + 1);
        // The buffer holders own (net of the holding fee due so far) is untouched: nothing was bought.
        (,, uint256 before,) = vault.status();
        sweepAll();
        (,, uint256 afterSweep,) = vault.status();
        assertEq(afterSweep, before);
    }

    function test_checkpoint_emitsNav() public {
        vm.expectEmit(false, false, false, false, address(vault));
        emit NavCheckpoint(0, 0, 0, true, 0);
        vm.prank(keeper);
        vault.checkpoint();
    }

    event NavCheckpoint(uint256 navPerToken, uint256 totalValue, uint256 supply, bool fresh, uint64 asOf);
}
