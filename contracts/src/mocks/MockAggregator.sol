// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";

/// @notice Chainlink feed with a settable price and age. 8 decimals like Chainlink's USD equity feeds.
contract MockAggregator is IAggregatorV3 {
    uint8 public constant decimals = 8;
    string public description;
    int256 public answer;
    uint256 public updatedAt;
    uint80 public roundId;

    event PriceSet(int256 answer, uint256 updatedAt);

    constructor(string memory description_, int256 answer_) {
        description = description_;
        _set(answer_, block.timestamp);
    }

    /// @notice Set the price (8 decimals) and mark it fresh now.
    function setPrice(int256 answer_) external {
        _set(answer_, block.timestamp);
    }

    /// @notice Set the price with an explicit timestamp (to simulate a stale feed).
    function setPriceAt(int256 answer_, uint256 updatedAt_) external {
        _set(answer_, updatedAt_);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (roundId, answer, updatedAt, updatedAt, roundId);
    }

    function _set(int256 a, uint256 t) internal {
        answer = a;
        updatedAt = t;
        roundId++;
        emit PriceSet(a, t);
    }
}
