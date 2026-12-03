// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

/// @notice Chainlink CRE report receiver (chainlink-evm contracts/cre/src/v1/interfaces/IReceiver.sol).
/// A CRE workflow's signed report is delivered by the network's forwarder through `onReport`.
interface IReceiver is IERC165 {
    /// @param metadata abi.encodePacked(bytes32 workflowId, bytes10 workflowName, address workflowOwner, ...)
    /// @param report the workflow's payload
    function onReport(bytes calldata metadata, bytes calldata report) external;
}
