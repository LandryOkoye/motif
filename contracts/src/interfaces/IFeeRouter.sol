// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IFeeRouter {
    enum FeeKind {
        Launch,
        Mint,
        Holding,
        CashOut,
        KeeperBounty
    }

    event FeeAccrued(
        address indexed vault, address indexed token, address indexed recipient, uint256 amount, FeeKind kind
    );
    event Claimed(address indexed recipient, address indexed token, uint256 amount);

    /// @notice Credits `amount` of `token`, already transferred to the router, split between `creator` and the protocol.
    function accrue(address token, address creator, uint256 amount, FeeKind kind) external;

    function claimable(address recipient, address token) external view returns (uint256);
    function claim(address token) external returns (uint256);
}
