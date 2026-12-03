// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {MotifUpkeep} from "../../src/automation/MotifUpkeep.sol";
import {BasketVault} from "../../src/core/BasketVault.sol";
import {IReceiver} from "../../src/interfaces/IReceiver.sol";

contract MotifUpkeepTest is Fixture {
    MotifUpkeep internal upkeep;
    address internal forwarder = makeAddr("chainlink-forwarder");

    function setUp() public override {
        super.setUp();
        upkeep = new MotifUpkeep(admin, factory, 1 hours, 10, 100e6);
        vm.startPrank(admin);
        upkeep.setForwarder(forwarder, true);
        factory.setKeeper(address(upkeep), GRACE);
        vm.stopPrank();
    }

    function _check(uint8 job) internal view returns (bool needed, bytes memory data) {
        return upkeep.checkUpkeep(abi.encode(job, uint256(0), uint256(100)));
    }

    function _vaultsIn(bytes memory data) internal pure returns (address[] memory vaults) {
        (, vaults) = abi.decode(data, (uint8, address[]));
    }

    // ---------------------------------------------------------------- sweep job

    function test_checkUpkeep_sweep_listsVaultsWithBufferToSpend() public {
        (bool needed,) = _check(0);
        assertFalse(needed, "nothing to sweep before any mint");
        mintAs(alice, 10_000e6);
        bytes memory data;
        (needed, data) = _check(0);
        assertTrue(needed);
        assertEq(_vaultsIn(data)[0], address(vault));
    }

    function test_performUpkeep_sweep_buysStocks() public {
        mintAs(alice, 10_000e6);
        (, bytes memory data) = _check(0);
        vm.prank(forwarder);
        upkeep.performUpkeep(data);
        assertGt(stocks[0].balanceOf(address(vault)), 0);
        (bool needed,) = _check(0);
        assertFalse(needed, "buffer spent down to target");
    }

    function test_performUpkeep_onlyRegisteredForwarders() public {
        mintAs(alice, 10_000e6);
        (, bytes memory data) = _check(0);
        vm.prank(alice);
        vm.expectRevert(MotifUpkeep.NotForwarder.selector);
        upkeep.performUpkeep(data);
    }

    function test_vault_acceptsUpkeepNotTheOldKeeper() public {
        mintAs(alice, 10_000e6);
        vm.prank(keeper);
        vm.expectRevert(BasketVault.NotKeeper.selector);
        vault.sweep(type(uint256).max);
    }

    // ---------------------------------------------------------------- checkpoint job

    function test_checkpoint_dueOncePerInterval() public {
        (bool needed, bytes memory data) = _check(1);
        assertTrue(needed, "never checkpointed");
        vm.prank(forwarder);
        upkeep.performUpkeep(data);
        (, uint64 last,,) = vault.status();
        assertEq(last, block.timestamp);

        (needed,) = _check(1);
        assertFalse(needed, "just checkpointed");
        vm.warp(block.timestamp + 1 hours);
        (needed,) = _check(1);
        assertTrue(needed, "interval passed");
    }

    // ---------------------------------------------------------------- safety and batching

    /// performData comes from an offchain simulation; anything not created by the factory is ignored.
    function test_performUpkeep_ignoresAddressesTheFactoryDidNotCreate() public {
        address[] memory bogus = new address[](1);
        bogus[0] = address(usdc);
        vm.recordLogs();
        vm.prank(forwarder);
        upkeep.performUpkeep(abi.encode(uint8(0), bogus));
        assertEq(vm.getRecordedLogs().length, 0, "nothing called");
    }

    /// State can move between simulation and execution; a vault no longer due is skipped.
    function test_performUpkeep_rechecksBeforeActing() public {
        mintAs(alice, 10_000e6);
        (, bytes memory data) = _check(0);
        vm.prank(forwarder);
        upkeep.performUpkeep(data);
        vm.recordLogs();
        vm.prank(forwarder);
        upkeep.performUpkeep(data); // same data again: nothing left to sweep
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_checkUpkeep_respectsMaxBatchAndSlices() public {
        _launch("TWO");
        _launch("THREE");
        vm.prank(admin);
        upkeep.setSettings(1 hours, 2, 100e6);
        (, bytes memory data) = _check(1);
        assertEq(_vaultsIn(data).length, 2, "capped at maxBatch");

        (, data) = upkeep.checkUpkeep(abi.encode(uint8(1), uint256(2), uint256(10)));
        address[] memory slice = _vaultsIn(data);
        assertEq(slice.length, 1);
        assertEq(slice[0], factory.motifs(2, 1)[0], "offset selects the third motif");
    }

    function test_checkUpkeep_sweep_waitsForMinimum() public {
        mintAs(alice, 10_000e6);
        _performSweep();
        mintAs(bob, 50e6); // below the 100 USDC minimum
        (bool needed,) = _check(0);
        assertFalse(needed, "small buffer waits");
        mintAs(bob, 200e6);
        (needed,) = _check(0);
        assertTrue(needed, "minimum reached");
    }

    function _performSweep() internal {
        (, bytes memory data) = _check(0);
        vm.prank(forwarder);
        upkeep.performUpkeep(data);
    }

    function test_checkUpkeep_rejectsUnknownJob() public {
        vm.expectRevert(abi.encodeWithSelector(MotifUpkeep.UnknownJob.selector, uint8(2)));
        upkeep.checkUpkeep(abi.encode(uint8(2), uint256(0), uint256(10)));
    }

    function test_settings_onlyParamRole() public {
        vm.prank(alice);
        vm.expectRevert();
        upkeep.setForwarder(alice, true);
    }

    // ---------------------------------------------------------------- CRE delivery

    function _metadata(address owner) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes32(uint256(1)), bytes10("motif-keep"), owner, bytes2(0));
    }

    function test_onReport_runsTheJobFromTheForwarder() public {
        mintAs(alice, 10_000e6);
        (, bytes memory data) = _check(0);
        vm.prank(forwarder);
        upkeep.onReport(_metadata(alice), data);
        assertGt(stocks[0].balanceOf(address(vault)), 0);
    }

    function test_onReport_onlyAllowedForwarders() public {
        mintAs(alice, 10_000e6);
        (, bytes memory data) = _check(0);
        vm.prank(alice);
        vm.expectRevert(MotifUpkeep.NotForwarder.selector);
        upkeep.onReport(_metadata(alice), data);
    }

    /// Once the workflow owner is set, reports from any other workflow are rejected.
    function test_onReport_checksTheWorkflowOwner() public {
        address owner = makeAddr("workflow-owner");
        vm.prank(admin);
        upkeep.setWorkflowOwner(owner);
        mintAs(alice, 10_000e6);
        (, bytes memory data) = _check(0);

        vm.prank(forwarder);
        vm.expectRevert(abi.encodeWithSelector(MotifUpkeep.WrongWorkflowOwner.selector, alice));
        upkeep.onReport(_metadata(alice), data);

        vm.prank(forwarder);
        upkeep.onReport(_metadata(owner), data);
        assertGt(stocks[0].balanceOf(address(vault)), 0);
    }

    function test_supportsReceiverInterface() public view {
        assertTrue(upkeep.supportsInterface(type(IReceiver).interfaceId));
        assertTrue(upkeep.supportsInterface(0x01ffc9a7), "ERC165");
    }

    function _launch(string memory symbol) internal {
        address[] memory a = new address[](2);
        uint16[] memory w = new uint16[](2);
        (a[0], a[1]) = (address(stocks[0]), address(stocks[3]));
        (w[0], w[1]) = (5_000, 5_000);
        factory.createMotif(motifParams(symbol, a, w));
    }
}
