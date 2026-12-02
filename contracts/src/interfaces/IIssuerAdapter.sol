// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Hides one issuer's differences (split multipliers, holder policies, execution routes).
/// One adapter per issuer, not per ticker. Every buy/sell must be executable onchain.
interface IIssuerAdapter {
    function issuerId() external view returns (bytes32);

    /// @notice USD value (18 decimals) of `amount` raw units of `asset`, per the issuer's price semantics.
    /// @return usdValue value in USD, 18 decimals
    /// @return asOf oracle timestamp the value is based on
    /// @return fresh false when the price is older than the registry's staleness limit
    function valueOf(address asset, uint256 amount)
        external
        view
        returns (uint256 usdValue, uint64 asOf, bool fresh);

    /// @notice Oracle-implied raw units of `asset` that `usdcAmount` (6 decimals) buys at the reference price.
    function quoteBuy(address asset, uint256 usdcAmount) external view returns (uint256 rawOut, bool fresh);

    /// @notice Whether `account` may hold `asset` under the issuer's holder policy.
    function canHold(address asset, address account) external view returns (bool);

    /// @notice Pulls `usdcIn` USDC from the caller and sends at least `minOut` raw units of `asset` to `recipient`.
    function buy(address asset, uint256 usdcIn, uint256 minOut, address recipient)
        external
        returns (uint256 out);

    /// @notice Pulls `amountIn` raw units of `asset` from the caller and sends at least `minUsdc` USDC to `recipient`.
    function sell(address asset, uint256 amountIn, uint256 minUsdc, address recipient)
        external
        returns (uint256 usdcOut);
}
