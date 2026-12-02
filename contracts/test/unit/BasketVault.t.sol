// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {BasketVault} from "../../src/core/BasketVault.sol";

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
}
