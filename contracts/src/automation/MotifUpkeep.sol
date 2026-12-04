// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

import {IAutomationCompatible} from "../interfaces/IAutomationCompatible.sol";
import {IReceiver} from "../interfaces/IReceiver.sol";
import {IMotifFactory} from "../interfaces/IMotifFactory.sol";
import {BasketVault} from "../core/BasketVault.sol";

/// @notice The single keeper entry point. It is the factory's registered keeper, so vaults accept `sweep` and
/// `checkpoint` from it (and from anyone once no keeper job has succeeded for the grace period: the protocol
/// never depends on its automation staying up).
///
/// Driven by a Chainlink CRE workflow (automation/cre): on a cron schedule the workflow reads `checkUpkeep` and,
/// when work is due, delivers the performData as a report through the CRE forwarder to `onReport`. An allowed
/// forwarder may also call `performUpkeep` directly (the deployer, by hand, via `just keep`).
///
/// `checkData` is
/// `abi.encode(uint8 job, uint256 offset, uint256 limit)`: job 0 sweeps vaults with buffer to spend, job 1
/// checkpoints vaults whose last checkpoint is at least `checkpointInterval` old, and job 2 fills queued cash
/// redemptions in vaults whose prices are fresh (the market is open). A sweep is due only once
/// the vault can spend at least `minSweepUsdc`, so rounding dust never keeps an upkeep firing.
contract MotifUpkeep is IAutomationCompatible, IReceiver, AccessControl {
    bytes32 public constant PARAM_ROLE = keccak256("PARAM_ROLE");

    uint8 public constant JOB_SWEEP = 0;
    uint8 public constant JOB_CHECKPOINT = 1;
    uint8 public constant JOB_FILL = 2;
    /// Most queued redemptions one vault fills per job.
    uint256 public constant FILLS_PER_VAULT = 10;

    error NotForwarder();
    error UnknownJob(uint8 job);
    error ZeroBatch();
    error WrongWorkflowOwner(address owner);

    event ForwarderSet(address indexed forwarder, bool allowed);
    event WorkflowOwnerSet(address indexed owner);
    event SettingsSet(uint64 checkpointInterval, uint16 maxBatch, uint256 minSweepUsdc);
    /// One vault's job ran (`ok`) or reverted (the rest of the batch still runs).
    event JobPerformed(uint8 indexed job, address indexed vault, bool ok);

    IMotifFactory public immutable factory;
    /// Callers allowed to run jobs: CRE forwarders (through `onReport`) and keeper accounts (`performUpkeep`).
    mapping(address => bool) public isForwarder;
    /// If set, `onReport` only accepts reports from workflows owned by this address. A testnet mock forwarder
    /// relays reports from anyone, so set this as soon as the workflow is deployed.
    address public workflowOwner;
    uint64 public checkpointInterval;
    /// Most vaults one performUpkeep handles, to stay inside the upkeep's gas limit.
    uint16 public maxBatch;
    /// Smallest buffer excess (USDC, 6 decimals) worth a sweep; below it the upkeep waits.
    uint256 public minSweepUsdc;

    constructor(
        address admin,
        IMotifFactory factory_,
        uint64 checkpointInterval_,
        uint16 maxBatch_,
        uint256 minSweepUsdc_
    ) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(PARAM_ROLE, admin);
        factory = factory_;
        _setSettings(checkpointInterval_, maxBatch_, minSweepUsdc_);
    }

    // ---------------------------------------------------------------- automation

    /// @notice Simulated offchain by Chainlink. Returns the vaults in the slice that have work for `job`.
    function checkUpkeep(bytes calldata checkData)
        external
        view
        returns (bool upkeepNeeded, bytes memory performData)
    {
        (uint8 job, uint256 offset, uint256 limit) = abi.decode(checkData, (uint8, uint256, uint256));
        if (job > JOB_FILL) revert UnknownJob(job);
        address[] memory slice = factory.motifs(offset, limit);
        address[] memory due = new address[](slice.length < maxBatch ? slice.length : maxBatch);
        uint256 n;
        for (uint256 i; i < slice.length && n < due.length; ++i) {
            if (_isDue(job, slice[i])) due[n++] = slice[i];
        }
        assembly {
            mstore(due, n)
        }
        return (n > 0, abi.encode(job, due));
    }

    /// @notice Called by a registered forwarder with `checkUpkeep`'s performData. Re-checks each vault,
    /// since state may have moved since the simulation; one vault reverting doesn't stop the others.
    function performUpkeep(bytes calldata performData) external {
        if (!isForwarder[msg.sender]) revert NotForwarder();
        _perform(performData);
    }

    /// @notice CRE delivery: `report` is `checkUpkeep`'s performData, signed by the workflow's DON.
    function onReport(bytes calldata metadata, bytes calldata report) external {
        if (!isForwarder[msg.sender]) revert NotForwarder();
        if (workflowOwner != address(0)) {
            // metadata = workflowId (32) ++ workflowName (10) ++ workflowOwner (20) ++ ...
            address owner = address(bytes20(metadata[42:62]));
            if (owner != workflowOwner) revert WrongWorkflowOwner(owner);
        }
        _perform(report);
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(AccessControl, IERC165)
        returns (bool)
    {
        return interfaceId == type(IReceiver).interfaceId || super.supportsInterface(interfaceId);
    }

    function _perform(bytes calldata performData) internal {
        (uint8 job, address[] memory vaults) = abi.decode(performData, (uint8, address[]));
        if (job > JOB_FILL) revert UnknownJob(job);
        uint256 n = vaults.length < maxBatch ? vaults.length : maxBatch;
        for (uint256 i; i < n; ++i) {
            BasketVault v = BasketVault(vaults[i]);
            if (!_isDue(job, address(v))) continue;
            bool ok;
            if (job == JOB_SWEEP) {
                try v.sweep(type(uint256).max) {
                    ok = true;
                } catch {}
            } else if (job == JOB_CHECKPOINT) {
                try v.checkpoint() {
                    ok = true;
                } catch {}
            } else {
                try v.fillQueued(FILLS_PER_VAULT) {
                    ok = true;
                } catch {}
            }
            emit JobPerformed(job, address(v), ok);
        }
    }

    // ---------------------------------------------------------------- admin

    function setForwarder(address forwarder, bool allowed) external onlyRole(PARAM_ROLE) {
        isForwarder[forwarder] = allowed;
        emit ForwarderSet(forwarder, allowed);
    }

    function setWorkflowOwner(address owner) external onlyRole(PARAM_ROLE) {
        workflowOwner = owner;
        emit WorkflowOwnerSet(owner);
    }

    function setSettings(uint64 checkpointInterval_, uint16 maxBatch_, uint256 minSweepUsdc_)
        external
        onlyRole(PARAM_ROLE)
    {
        _setSettings(checkpointInterval_, maxBatch_, minSweepUsdc_);
    }

    // ---------------------------------------------------------------- internals

    /// Only vaults the factory created get called, so performData can't point the upkeep at anything else.
    function _isDue(uint8 job, address vault) internal view returns (bool) {
        if (!factory.isMotifVault(vault)) return false;
        if (job == JOB_SWEEP) {
            uint256 usdc = BasketVault(vault).sweepableUsdc();
            return usdc > 0 && usdc >= minSweepUsdc;
        }
        if (job == JOB_CHECKPOINT) {
            (, uint64 lastCheckpointAt,,) = BasketVault(vault).status();
            return block.timestamp >= uint256(lastCheckpointAt) + checkpointInterval;
        }
        if (BasketVault(vault).queueLength() == 0) return false;
        (,, bool fresh) = BasketVault(vault).navPerToken();
        return fresh;
    }

    function _setSettings(uint64 checkpointInterval_, uint16 maxBatch_, uint256 minSweepUsdc_) internal {
        if (maxBatch_ == 0) revert ZeroBatch();
        checkpointInterval = checkpointInterval_;
        maxBatch = maxBatch_;
        minSweepUsdc = minSweepUsdc_;
        emit SettingsSet(checkpointInterval_, maxBatch_, minSweepUsdc_);
    }
}
