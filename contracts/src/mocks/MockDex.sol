// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {INavOracle} from "../interfaces/INavOracle.sol";
import {MockB20Stock} from "./MockB20Stock.sol";
import {MockUSDC} from "./MockUSDC.sol";

/// @notice Stands in for Aerodrome: swaps USDC <-> mock stocks at the oracle price, shifted by a settable
/// skew so tests can push execution outside the band. Mints and burns mock tokens instead of holding inventory.
contract MockDex {
    using SafeERC20 for IERC20;

    MockUSDC public immutable usdc;
    INavOracle public immutable oracle;
    /// asset => skew in bps applied to the price (positive = stocks cost more)
    mapping(address => int256) public skewBps;

    error Slippage();

    constructor(MockUSDC usdc_, INavOracle oracle_) {
        usdc = usdc_;
        oracle = oracle_;
    }

    function setSkew(address asset, int256 bps) external {
        skewBps[asset] = bps;
    }

    /// @notice Price of one whole token (USD, 18 decimals) this dex trades `asset` at. Ignores staleness.
    function priceOf(address asset) public view returns (uint256) {
        (uint256 p,,) = oracle.price(asset);
        return uint256(int256(p) * (10_000 + skewBps[asset]) / 10_000);
    }

    function buy(address asset, uint256 usdcIn, uint256 minOut, address to) external returns (uint256 out) {
        IERC20(address(usdc)).safeTransferFrom(msg.sender, address(this), usdcIn);
        MockB20Stock s = MockB20Stock(asset);
        // Coinbase feeds price one whole token (multiplier already included), so raw = usd / price.
        out = Math.mulDiv(usdcIn * 1e12, 10 ** s.decimals(), priceOf(asset));
        if (out < minOut) revert Slippage();
        s.mint(to, out);
    }

    function sell(address asset, uint256 amountIn, uint256 minUsdc, address to)
        external
        returns (uint256 usdcOut)
    {
        MockB20Stock s = MockB20Stock(asset);
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amountIn);
        usdcOut = Math.mulDiv(amountIn, priceOf(asset), 10 ** s.decimals()) / 1e12;
        if (usdcOut < minUsdc) revert Slippage();
        usdc.mint(to, usdcOut);
    }
}
