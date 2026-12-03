// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";

import {MotifFactory} from "../src/core/MotifFactory.sol";
import {MotifUpkeep} from "../src/automation/MotifUpkeep.sol";
import {UpkeepSetup} from "./UpkeepSetup.sol";

/// @notice Swaps a live deployment's MotifUpkeep for a freshly built one (e.g. to add CRE `onReport`) and
/// records it in deployments/<chainId>.json. Vaults, tokens and balances are untouched: the factory just
/// points its keeper at the new upkeep. Env: DEPLOYER_KEY (the factory admin).
contract ReplaceUpkeep is Script, UpkeepSetup {
    function run() external {
        string memory path =
            string.concat(vm.projectRoot(), "/../deployments/", vm.toString(block.chainid), ".json");
        string memory json = vm.readFile(path);
        MotifFactory factory = MotifFactory(vm.parseJsonAddress(json, ".contracts.MotifFactory"));
        address keeper = vm.parseJsonAddress(json, ".keeper");
        uint256 key = vm.envUint("DEPLOYER_KEY");

        vm.startBroadcast(key);
        MotifUpkeep upkeep = _setUpUpkeep(factory, vm.addr(key), keeper);
        vm.stopBroadcast();

        vm.writeJson(vm.toString(address(upkeep)), path, ".contracts.MotifUpkeep");
        console2.log("MotifUpkeep", address(upkeep));
    }
}
