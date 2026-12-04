// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Fixture} from "../utils/Fixture.sol";
import {VaultHandler} from "./VaultHandler.sol";

/// @notice BasketVault invariants 1–6 (BuildPlan §6).
contract VaultInvariantsTest is Fixture {
    VaultHandler internal handler;

    function setUp() public override {
        super.setUp();
        // Start from a live motif: holders, a swept basket and some buffer.
        mintAs(alice, 50_000e6);
        mintAs(bob, 20_000e6);
        sweepAll();
        mintAs(bob, 5_000e6);

        address[] memory actors = new address[](4);
        (actors[0], actors[1], actors[2], actors[3]) = (alice, bob, makeAddr("carol"), makeAddr("dave"));
        handler = new VaultHandler(vault, feeds, admin, keeper, actors, dex);
        targetContract(address(handler));
    }

    /// 1. redeemInKind succeeds for healthy assets whatever the pause, oracle or automation state is.
    function invariant_redeemNeverBlocked() public view {
        assertFalse(handler.redeemReverted(), "a valid redeem reverted");
    }

    /// 2. A redeemer receives exactly their pro-rata amount of each holding, after the fee.
    function invariant_redeemIsExactProRata() public view {
        assertFalse(
            handler.redeemNotProRata(), "redeem paid other than floor(holding x tokens / supply) - fee"
        );
    }

    /// 3. Neither mint nor redeemInKind lowers navPerToken for the remaining holders.
    function invariant_mintAndRedeemNeverLowerNav() public view {
        assertFalse(handler.navLowered(), "mint or redeem lowered NAV per token");
    }

    /// 4. Total supply is never unbacked: the sum of all claims <= the vault's holdings.
    function invariant_supplyIsBacked() public view {
        address[] memory actors = handler.actors();
        uint256 supply = token.totalSupply();
        uint256 sumBalances;
        for (uint256 a; a < actors.length; ++a) {
            sumBalances += token.balanceOf(actors[a]);
        }
        // Tokens escrowed for queued cash redemptions sit in the vault.
        sumBalances += token.balanceOf(address(vault));
        assertEq(sumBalances, supply, "tokens exist outside the holders and the queue escrow");
        assertEq(factory.totalNetDepositsUsdc(), vault.netDepositsUsdc(), "factory TVL total = the vault's");
        if (supply == 0) return;

        (address[] memory assets, uint256[] memory holdings,) = vault.holdings();
        for (uint256 i; i < assets.length; ++i) {
            uint256 claims;
            for (uint256 a; a < actors.length; ++a) {
                claims += holdings[i] * token.balanceOf(actors[a]) / supply;
            }
            claims += holdings[i] * token.balanceOf(address(vault)) / supply;
            assertLe(claims, holdings[i], "claims exceed holding");
            assertLe(
                vault.totalDeferred(assets[i]) + vault.holdingFeeOwed(assets[i]),
                IERC20(assets[i]).balanceOf(address(vault)),
                "deferred or booked fee unbacked"
            );
        }
    }

    /// 5. Vault assets move only through mint, redeem, sweep, queued fills and fee accrual.
    function invariant_assetsMoveOnlyThroughVaultPaths() public view {
        address[] memory assets = handler.assets();
        for (uint256 i; i < assets.length; ++i) {
            assertEq(
                IERC20(assets[i]).balanceOf(address(vault)),
                handler.expectedBalance(assets[i]),
                "vault balance moved outside mint, redeem, sweep and fees"
            );
        }
        assertFalse(handler.sweepWrongWay(), "a sweep took stocks out or USDC in");
        assertFalse(handler.holdingFeeWrong(), "a holding fee payout broke the rate or missed the router");
    }

    /// Queued cash redemption: a fill never pays above the NAV locked at request (minus the cash-out fee).
    function invariant_cashFillWithinLockedNav() public view {
        assertFalse(handler.fillWrong(), "a fill paid above its cap or moved stocks the wrong way");
    }

    /// 6. A sweep never trades outside the oracle band, above the per-sweep cap or above the float cap.
    function invariant_sweepStaysInBounds() public view {
        assertFalse(handler.sweepOutOfBounds(), "a sweep traded outside the band or above a cap");
    }
}
