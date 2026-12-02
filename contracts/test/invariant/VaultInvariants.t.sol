// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {VaultHandler} from "./VaultHandler.sol";

/// @notice BasketVault invariants 1–5 (BuildPlan §6). Invariant 6 (sweep bounds) arrives with M2.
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
        handler = new VaultHandler(vault, feeds, admin, keeper, actors);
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
}
