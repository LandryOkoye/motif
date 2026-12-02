// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Bounded premium multiplier over NAV: m(s) = 1 + α·s/(s+k), 18-decimal fixed point.
/// m(0) = 1 and m(s) < 1 + α for every s, so the mint price never exceeds (1 + α) × NAV.
library PremiumCurve {
    uint256 internal constant WAD = 1e18;

    /// @param supply motif token supply (18 decimals)
    /// @param alpha premium cap (WAD; 1e18 = 100%)
    /// @param k half-saturation supply (18 decimals); at s = k the premium is α/2
    function multiplier(uint256 supply, uint256 alpha, uint256 k) internal pure returns (uint256) {
        if (supply == 0 || alpha == 0) return WAD;
        // Round the premium up so the price errs high (favours the vault).
        return WAD + Math.mulDiv(alpha, supply, supply + k, Math.Rounding.Ceil);
    }

    /// @notice Price per token for an order of roughly `usdValue` (18 decimals) at current `supply`.
    /// Uses m at the midpoint of the order's expected supply range, so one large order can't buy
    /// the whole size at the pre-order premium. Always ≥ nav.
    function price(uint256 nav, uint256 supply, uint256 usdValue, uint256 alpha, uint256 k)
        internal
        pure
        returns (uint256)
    {
        uint256 p0 = Math.mulDiv(nav, multiplier(supply, alpha, k), WAD, Math.Rounding.Ceil);
        if (p0 == 0) return 0;
        uint256 estimate = Math.mulDiv(usdValue, WAD, p0);
        return Math.mulDiv(nav, multiplier(supply + estimate / 2, alpha, k), WAD, Math.Rounding.Ceil);
    }
}
