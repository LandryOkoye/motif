// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {CoinbaseListings} from "../../script/CoinbaseListings.sol";
import {CoinbaseHarness} from "./CoinbaseHarness.sol";
import {CoinbaseForkBase} from "./CoinbaseAdapter.t.sol";

/// @notice script/CoinbaseListings.sol against Base mainnet (BuildPlan M3): every listed address is the stock,
/// feed and pool it claims to be. A $100 buy of each fills near the oracle; tickers whose pool is outside the band
/// right now are logged, since then the vault correctly waits (INTC traded 3% above its feed pre-market). Read-only, run with
/// `just fork-test`.
contract CoinbaseListingsTest is CoinbaseForkBase, CoinbaseListings {
    uint256 constant USDC_EACH = 100e6;

    /// Feeds are ordinary contracts, so they're checked on the local fork.
    function test_feedsAreCoinbaseFeedsForTheirTicker() public view {
        Listing[] memory l = _coinbaseListings();
        for (uint256 i; i < l.length; ++i) {
            IAggregatorV3 f = IAggregatorV3(l[i].feed);
            // "Coinbase NVDA", or "Coinbase ANT / USD"
            string memory d = f.description();
            string memory want = string.concat("Coinbase ", l[i].symbol);
            assertTrue(
                _eq(d, want) || _eq(d, string.concat(want, " / USD")), string.concat(l[i].symbol, ": ", d)
            );
            (, int256 answer,,,) = f.latestRoundData();
            assertGt(answer, 0, l[i].symbol);
        }
    }

    /// Lists every stock on a fresh registry and adapter on the real chain, then buys $100 of each.
    function test_everyListingTradesOnItsRoute() public {
        bytes memory ret = _run(abi.encodeCall(CoinbaseHarness.runListings, (USDC_EACH)), USDC_EACH * 20);
        CoinbaseHarness.ListingResult[] memory r = abi.decode(ret, (CoinbaseHarness.ListingResult[]));
        Listing[] memory l = _coinbaseListings();
        assertEq(r.length, l.length);
        for (uint256 i; i < l.length; ++i) {
            string memory s = l[i].symbol;
            assertEq(r[i].onchainSymbol, string.concat(s, "c"), "the token is that stock");
            assertEq(r[i].decimals, 8, s);
            assertTrue(r[i].active, s);
            assertTrue(r[i].fresh, string.concat(s, ": feed within the staleness limit"));
            assertTrue(r[i].contractCanHold, s);
            // More than 5% off the oracle would mean the wrong pool, not a passing price gap.
            assertApproxEqRel(
                r[i].bought, r[i].quoteOut, 0.05e18, string.concat(s, ": the route pool trades it")
            );
            int256 bps = (int256(r[i].bought) - int256(r[i].quoteOut)) * 10_000 / int256(r[i].quoteOut);
            // Under-delivery past the band makes the vault skip the trade and wait.
            bool inBand = bps >= -int256(uint256(BAND_BPS));
            emit log_named_int(
                string.concat(s, inBand ? " fill vs oracle (bps)" : " OUT OF BAND now (bps)"), bps
            );
        }
    }

    function test_capsCoverEveryListingAndBlockCoin() public pure {
        Listing[] memory l = _coinbaseListings();
        string[] memory b = _blockedSymbols();
        assertEq(b.length, l.length + 1);
        assertEq(b[l.length], "COIN");
        for (uint256 i; i < l.length; ++i) {
            assertGt(l[i].perSweepCapUsdc, 0, l[i].symbol);
            assertLe(l[i].perSweepCapUsdc, 50_000e6, l[i].symbol);
        }
    }

    function _eq(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
