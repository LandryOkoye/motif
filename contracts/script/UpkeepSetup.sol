// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MotifFactory} from "../src/core/MotifFactory.sol";
import {MotifUpkeep} from "../src/automation/MotifUpkeep.sol";

/// @notice Deploys and wires the MotifUpkeep the same way for Deploy and ReplaceUpkeep.
abstract contract UpkeepSetup {
    /// CRE forwarder that delivers `cre workflow simulate --broadcast` reports on Base Sepolia (cre-cli
    /// cmd/workflow/simulate/chain/evm/supported_chains.go). The forwarder for deployed workflows is added with
    /// `just upkeep-forwarder` once CRE shows it.
    address internal constant CRE_SIMULATION_FORWARDER_BASE_SEPOLIA =
        0x82300bd7c3958625581cc2F77bC6464dcEcDF3e5;

    /// Must run inside a broadcast by the factory admin. `keeper` may call performUpkeep directly (`just keep`).
    function _setUpUpkeep(MotifFactory factory, address admin, address keeper)
        internal
        returns (MotifUpkeep upkeep)
    {
        upkeep = new MotifUpkeep(admin, factory, 1 hours, 10, 100e6);
        upkeep.setForwarder(keeper, true);
        if (block.chainid == 84532) upkeep.setForwarder(CRE_SIMULATION_FORWARDER_BASE_SEPOLIA, true);
        // Vaults take keeper jobs from the upkeep from now on.
        factory.setKeeper(address(upkeep), 6 hours);
    }
}
