// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface ICLFactoryTickSpacing {
    function getPool(address a, address b, int24 tickSpacing) external view returns (address);
}

interface ICLFactoryFee {
    function getPool(address a, address b, uint24 fee) external view returns (address);
}

interface ICLPool {
    function token0() external view returns (address);
    function liquidity() external view returns (uint128);
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256, int256);
}

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
}

/// @notice Coinbase probe helper (BuildPlan §9, question 3). Never deployed: it runs inside one `eth_call`
/// against Base mainnet with its code injected by a state override (`cast call --override-code`), because
/// Coinbase stocks are B20 precompiles that a local Foundry fork can't execute.
///
/// For a stock, it finds every USDC pool on the given concentrated-liquidity factories and measures how much
/// USDC it takes to move the stock price up 1% / 2% and how much USDC selling yields before it moves down 1% / 2%.
/// Each measurement is a swap whose callback reverts with the deltas, so nothing is ever paid or settled.
contract DepthProbe {
    error Deltas(int256 amount0, int256 amount1);

    struct PoolDepth {
        address factory;
        address pool;
        int24 param; // tick spacing (Slipstream-style) or fee (Uniswap v3)
        bool usdcIsToken0;
        uint256 usdcBalance;
        uint256 stockBalance;
        uint128 liquidity;
        uint160 sqrtPriceX96;
        uint256 buyUsdc1; // USDC in to move the stock price +1%
        uint256 buyUsdc2; // +2%
        uint256 sellUsdc1; // USDC out when selling moves the stock price -1%
        uint256 sellUsdc2; // -2%
    }

    function probe(
        address stock,
        address usdc,
        address[] calldata tickSpacingFactories,
        int24[] calldata tickSpacings,
        address feeFactory,
        uint24[] calldata fees
    ) external returns (PoolDepth[] memory out) {
        PoolDepth[] memory tmp = new PoolDepth[](
            tickSpacingFactories.length * tickSpacings.length + fees.length
        );
        uint256 n;
        for (uint256 f; f < tickSpacingFactories.length; ++f) {
            for (uint256 i; i < tickSpacings.length; ++i) {
                address pool = _tryGetPoolTs(tickSpacingFactories[f], usdc, stock, tickSpacings[i]);
                if (pool != address(0)) {
                    tmp[n++] = _measure(tickSpacingFactories[f], pool, tickSpacings[i], stock, usdc);
                }
            }
        }
        if (feeFactory != address(0)) {
            for (uint256 i; i < fees.length; ++i) {
                address pool = _tryGetPoolFee(feeFactory, usdc, stock, fees[i]);
                if (pool != address(0)) {
                    tmp[n++] = _measure(feeFactory, pool, int24(uint24(fees[i])), stock, usdc);
                }
            }
        }
        out = new PoolDepth[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = tmp[i];
        }
    }

    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata) external pure {
        revert Deltas(amount0, amount1);
    }

    function _measure(address factory, address pool, int24 param, address stock, address usdc)
        internal
        returns (PoolDepth memory d)
    {
        d.factory = factory;
        d.pool = pool;
        d.param = param;
        d.usdcIsToken0 = ICLPool(pool).token0() == usdc;
        d.usdcBalance = IERC20Min(usdc).balanceOf(pool);
        d.stockBalance = IERC20Min(stock).balanceOf(pool);
        d.liquidity = ICLPool(pool).liquidity();
        (bool ok, bytes memory s) = pool.staticcall(abi.encodeWithSignature("slot0()"));
        if (!ok || s.length < 32) return d;
        d.sqrtPriceX96 = uint160(uint256(bytes32(s)));
        if (d.liquidity == 0) return d;
        d.buyUsdc1 = _swapUsdc(d, 100, true);
        d.buyUsdc2 = _swapUsdc(d, 200, true);
        d.sellUsdc1 = _swapUsdc(d, 100, false);
        d.sellUsdc2 = _swapUsdc(d, 200, false);
    }

    /// Swaps until the stock's USDC price has moved `bps` up (buy) or down (sell) and returns the USDC leg.
    function _swapUsdc(PoolDepth memory d, uint256 bps, bool buyStock) internal returns (uint256) {
        // Pool price P = token1 per token0. The stock's USDC price is P when the stock is token0, else 1/P.
        // Target stock-price ratio r = 1 ± x; target pool-price ratio k = r, or 1/r when USDC is token0.
        uint256 rWad = (buyStock ? 10_000 + bps : 10_000 - bps) * 1e14;
        uint256 kWad = d.usdcIsToken0 ? 1e36 / rWad : rWad;
        uint160 limit = uint160(Math.mulDiv(d.sqrtPriceX96, Math.sqrt(kWad * 1e18), 1e18));
        bool zeroForOne = kWad < 1e18; // selling token0 lowers P

        try ICLPool(d.pool).swap(address(this), zeroForOne, type(int128).max, limit, "") {
            return 0;
        } catch (bytes memory r) {
            if (r.length != 68 || bytes4(r) != Deltas.selector) return 0;
            (int256 a0, int256 a1) = abi.decode(_slice4(r), (int256, int256));
            int256 u = d.usdcIsToken0 ? a0 : a1;
            return u < 0 ? uint256(-u) : uint256(u);
        }
    }

    function _tryGetPoolTs(address f, address a, address b, int24 ts) internal view returns (address) {
        try ICLFactoryTickSpacing(f).getPool(a, b, ts) returns (address p) {
            return p;
        } catch {
            return address(0);
        }
    }

    function _tryGetPoolFee(address f, address a, address b, uint24 fee) internal view returns (address) {
        try ICLFactoryFee(f).getPool(a, b, fee) returns (address p) {
            return p;
        } catch {
            return address(0);
        }
    }

    function _slice4(bytes memory r) internal pure returns (bytes memory out) {
        out = new bytes(r.length - 4);
        for (uint256 i; i < out.length; ++i) {
            out[i] = r[i + 4];
        }
    }
}
