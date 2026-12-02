// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Hook a MotifToken consults on every balance change (D4).
/// address(0) as the policy means the Open class: no checks.
interface ITransferPolicy {
    /// @dev Must revert to block the transfer. `from == 0` on mint, `to == 0` on burn.
    function checkTransfer(address token, address from, address to, uint256 amount) external view;
}
