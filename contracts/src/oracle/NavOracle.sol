// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";
import {IAssetRegistry} from "../interfaces/IAssetRegistry.sol";
import {INavOracle} from "../interfaces/INavOracle.sol";

/// @notice Chainlink reads with staleness bounds. Used for minting, sweeps and display, never for redemption.
contract NavOracle is INavOracle {
    IAssetRegistry public immutable registry;

    constructor(IAssetRegistry registry_) {
        registry = registry_;
    }

    /// @inheritdoc INavOracle
    /// @dev Returns fresh = false (never reverts) for a missing feed, a non-positive answer or a stale round.
    function price(address asset) external view returns (uint256 usdPrice, uint64 asOf, bool fresh) {
        IAssetRegistry.AssetConfig memory c = registry.config(asset);
        if (c.feed == address(0)) return (0, 0, false);
        try IAggregatorV3(c.feed).latestRoundData() returns (
            uint80, int256 answer, uint256, uint256 updatedAt, uint80
        ) {
            if (answer <= 0) return (0, uint64(updatedAt), false);
            uint8 dec = IAggregatorV3(c.feed).decimals();
            usdPrice = dec <= 18 ? uint256(answer) * 10 ** (18 - dec) : uint256(answer) / 10 ** (dec - 18);
            asOf = uint64(updatedAt);
            fresh = updatedAt <= block.timestamp && block.timestamp - updatedAt <= c.stalenessLimit;
        } catch {
            return (0, 0, false);
        }
    }
}
