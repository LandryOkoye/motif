// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IIssuerAdapter} from "../interfaces/IIssuerAdapter.sol";
import {INavOracle} from "../interfaces/INavOracle.sol";
import {MockB20Stock} from "../mocks/MockB20Stock.sol";
import {MockDex} from "../mocks/MockDex.sol";

/// @notice Adapter for MockB20Stock tokens, routing trades through MockDex.
/// Same shape the CoinbaseB20Adapter will have (M3). Valuation follows Coinbase's feeds, which report the
/// price of one whole token with the multiplier already applied (docs/coinbase-probe.md): value = raw × price.
contract MockIssuerAdapter is IIssuerAdapter {
    using SafeERC20 for IERC20;

    IERC20 public immutable usdc;
    INavOracle public immutable oracle;
    MockDex public immutable dex;

    constructor(IERC20 usdc_, INavOracle oracle_, MockDex dex_) {
        usdc = usdc_;
        oracle = oracle_;
        dex = dex_;
    }

    function issuerId() external pure returns (bytes32) {
        return "MOCK_B20";
    }

    function valueOf(address asset, uint256 amount)
        external
        view
        returns (uint256 usdValue, uint64 asOf, bool fresh)
    {
        uint256 p;
        (p, asOf, fresh) = oracle.price(asset);
        usdValue = Math.mulDiv(amount, p, 10 ** MockB20Stock(asset).decimals());
    }

    function quoteBuy(address asset, uint256 usdcAmount) external view returns (uint256 rawOut, bool fresh) {
        uint256 p;
        (p,, fresh) = oracle.price(asset);
        if (p == 0) return (0, false);
        rawOut = Math.mulDiv(usdcAmount * 1e12, 10 ** MockB20Stock(asset).decimals(), p);
    }

    function canHold(address asset, address account) external view returns (bool) {
        return MockB20Stock(asset).canHold(account);
    }

    function buy(address asset, uint256 usdcIn, uint256 minOut, address recipient)
        external
        returns (uint256)
    {
        usdc.safeTransferFrom(msg.sender, address(this), usdcIn);
        usdc.forceApprove(address(dex), usdcIn);
        return dex.buy(asset, usdcIn, minOut, recipient);
    }

    function sell(address asset, uint256 amountIn, uint256 minUsdc, address recipient)
        external
        returns (uint256)
    {
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(asset).forceApprove(address(dex), amountIn);
        return dex.sell(asset, amountIn, minUsdc, recipient);
    }
}
