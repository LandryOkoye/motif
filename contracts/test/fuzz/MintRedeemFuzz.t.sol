// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Fixture} from "../utils/Fixture.sol";
import {PremiumCurve} from "../../src/core/PremiumCurve.sol";

/// @notice Fuzz tests on the mint and redeem math (BuildPlan §6).
contract MintRedeemFuzzTest is Fixture {
    // ---------------------------------------------------------------- premium curve

    function testFuzz_multiplier_isBoundedAndRisesWithSupply(uint256 s1, uint256 s2, uint256 alpha, uint256 k)
        public
        pure
    {
        s1 = bound(s1, 0, 1e30);
        s2 = bound(s2, s1, 1e30);
        alpha = bound(alpha, 0, 10e18);
        k = bound(k, 1, 1e30);
        uint256 m1 = PremiumCurve.multiplier(s1, alpha, k);
        uint256 m2 = PremiumCurve.multiplier(s2, alpha, k);
        assertGe(m1, 1e18, "never below NAV");
        assertLe(m2, 1e18 + alpha, "premium never above alpha");
        assertLe(m1, m2, "premium rises with supply");
    }

    function testFuzz_price_isAtLeastNav(uint256 nav, uint256 supply, uint256 usd, uint256 alpha, uint256 k)
        public
        pure
    {
        nav = bound(nav, 1, 1e30);
        supply = bound(supply, 0, 1e30);
        usd = bound(usd, 0, 1e30);
        alpha = bound(alpha, 0, 10e18);
        k = bound(k, 1, 1e30);
        uint256 p = PremiumCurve.price(nav, supply, usd, alpha, k);
        assertGe(p, nav, "price >= NAV");
        assertLe(p, nav * (1e18 + alpha) / 1e18 + 2, "price <= (1 + alpha) x NAV, plus rounding");
    }

    // ---------------------------------------------------------------- mint

    function testFuzz_mint_matchesPreviewAndNeverLowersNav(uint256 seedUsdc, uint256 usdcIn, uint256 pricePct)
        public
    {
        mintAs(alice, bound(seedUsdc, 1e6, 5_000_000e6));
        sweepAll();
        _movePrice(pricePct);
        usdcIn = bound(usdcIn, 1e6, 5_000_000e6);

        (uint256 navBefore,,) = vault.navPerToken();
        (uint256 preview,, uint256 grossPrice) = vault.previewMint(usdcIn);
        uint256 out = mintAs(bob, usdcIn);
        (uint256 navAfter,,) = vault.navPerToken();

        assertEq(out, preview, "mint matches preview");
        assertGe(navAfter, navBefore, "mint never lowers NAV");
        assertGe(grossPrice * 10_000 / (10_000 + MINT_FEE_BPS) + 1, navBefore, "price before fee >= NAV");
    }

    // ---------------------------------------------------------------- redeem

    function testFuzz_redeem_paysExactProRata(
        uint256 aliceUsdc,
        uint256 bobUsdc,
        uint256 fractionBps,
        uint256 pricePct
    ) public {
        mintAs(alice, bound(aliceUsdc, 1e6, 5_000_000e6));
        sweepAll();
        mintAs(bob, bound(bobUsdc, 1e6, 5_000_000e6));
        _movePrice(pricePct);

        uint256 tokens = token.balanceOf(alice) * bound(fractionBps, 1, 10_000) / 10_000;
        vm.assume(tokens > 0);
        uint256 supply = token.totalSupply();
        (address[] memory assets, uint256[] memory holdings,) = vault.holdings();
        uint256[] memory before = new uint256[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            before[i] = IERC20(assets[i]).balanceOf(alice);
        }

        redeemAs(alice, tokens);

        for (uint256 i; i < assets.length; ++i) {
            uint256 gross = holdings[i] * tokens / supply;
            uint256 fee = (gross * CASH_OUT_FEE_BPS + 9_999) / 10_000;
            assertEq(IERC20(assets[i]).balanceOf(alice) - before[i], gross - fee, "exact pro-rata minus fee");
        }
    }

    /// A buyer who mints and immediately redeems gets back no more value than they paid.
    function testFuzz_mintThenRedeem_neverProfits(uint256 seedUsdc, uint256 usdcIn, uint256 pricePct) public {
        mintAs(alice, bound(seedUsdc, 1e6, 5_000_000e6));
        sweepAll();
        _movePrice(pricePct);
        usdcIn = bound(usdcIn, 1e6, 5_000_000e6);

        uint256 out = mintAs(bob, usdcIn);
        redeemAs(bob, out);

        (address[] memory assets,,) = vault.holdings();
        uint256 valueBack = usdc.balanceOf(bob) * 1e12;
        for (uint256 i; i < assets.length - 1; ++i) {
            (uint256 v,,) = adapter.valueOf(assets[i], IERC20(assets[i]).balanceOf(bob));
            valueBack += v;
        }
        assertLe(valueBack, usdcIn * 1e12, "round trip is never profitable");
    }

    // ---------------------------------------------------------------- helpers

    /// Move the first component's price to 10–300% of its current value, keeping every feed fresh.
    function _movePrice(uint256 pricePct) internal {
        feeds[0].setPrice(feeds[0].answer() * int256(bound(pricePct, 10, 300)) / 100);
        refreshFeeds();
    }
}
