// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IAssetRegistry {
    enum Status {
        Unlisted,
        Active,
        Paused,
        WindDown
    }

    struct AssetConfig {
        address adapter; // IIssuerAdapter handling this asset
        address feed; // Chainlink AggregatorV3 for one whole token, USD
        uint32 stalenessLimit; // seconds after which the feed is stale
        uint16 floatCapBps; // max share of the asset's total supply one motif may hold
        uint16 bandBps; // max deviation of an execution price from the oracle price
        uint128 perSweepCapUsdc; // max USDC (6 decimals) spent on this asset in one sweep
        Status status;
    }

    event AssetListed(address indexed asset, AssetConfig config);
    event AssetUpdated(address indexed asset, AssetConfig config);

    function config(address asset) external view returns (AssetConfig memory);
    function isActive(address asset) external view returns (bool);
    function assets() external view returns (address[] memory);
}
