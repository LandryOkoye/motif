// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface INavOracle {
    /// @notice Price of one whole token of `asset` (10^decimals raw units) in USD, 18 decimals.
    /// For Coinbase stocks this is the feed's total-return value, which already includes the multiplier.
    function price(address asset) external view returns (uint256 usdPrice, uint64 asOf, bool fresh);
}
