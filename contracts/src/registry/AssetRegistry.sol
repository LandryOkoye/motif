// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IAssetRegistry} from "../interfaces/IAssetRegistry.sol";

/// @notice The approved list of stocks a basket may hold, with each one's adapter, feed and limits.
contract AssetRegistry is IAssetRegistry, AccessControl {
    bytes32 public constant REGISTRAR_ROLE = keccak256("REGISTRAR_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    error InvalidConfig();
    error AlreadyListed(address asset);
    error NotListed(address asset);

    mapping(address => AssetConfig) internal _configs;
    address[] internal _assets;

    constructor(address admin) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(REGISTRAR_ROLE, admin);
        _grantRole(GUARDIAN_ROLE, admin);
    }

    function list(address asset, AssetConfig calldata c) external onlyRole(REGISTRAR_ROLE) {
        if (_configs[asset].status != Status.Unlisted) revert AlreadyListed(asset);
        _validate(asset, c);
        _configs[asset] = c;
        _assets.push(asset);
        emit AssetListed(asset, c);
    }

    function update(address asset, AssetConfig calldata c) external onlyRole(REGISTRAR_ROLE) {
        if (_configs[asset].status == Status.Unlisted) revert NotListed(asset);
        _validate(asset, c);
        _configs[asset] = c;
        emit AssetUpdated(asset, c);
    }

    /// @notice Guardian shortcut: pause or resume an asset without touching its other settings.
    function setStatus(address asset, Status s) external onlyRole(GUARDIAN_ROLE) {
        if (_configs[asset].status == Status.Unlisted || s == Status.Unlisted) revert NotListed(asset);
        _configs[asset].status = s;
        emit AssetUpdated(asset, _configs[asset]);
    }

    function config(address asset) external view returns (AssetConfig memory) {
        return _configs[asset];
    }

    function isActive(address asset) external view returns (bool) {
        return _configs[asset].status == Status.Active;
    }

    function assets() external view returns (address[] memory) {
        return _assets;
    }

    function _validate(address asset, AssetConfig calldata c) internal pure {
        if (
            asset == address(0) || c.adapter == address(0) || c.feed == address(0) || c.stalenessLimit == 0
                || c.floatCapBps == 0 || c.floatCapBps > 10_000 || c.bandBps == 0 || c.bandBps > 10_000
                || c.status == Status.Unlisted
        ) revert InvalidConfig();
    }
}
