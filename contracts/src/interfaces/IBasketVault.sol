// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Seam v0 vault ABI. See docs/seams.md.
interface IBasketVault {
    function creator() external view returns (address);

    function navPerToken() external view returns (uint256 nav, uint64 asOf, bool fresh);
}
