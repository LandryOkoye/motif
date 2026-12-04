// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CoinbaseHarness} from "./CoinbaseHarness.sol";

/// @notice Shared by the Coinbase fork tests: the Base fork and the one-`eth_call` runner for CoinbaseHarness.
abstract contract CoinbaseForkBase is Test {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    uint256 constant USDC_BALANCE_SLOT = 9; // FiatToken v2 `balances` mapping
    address constant HARNESS = 0x00000000000000000000000000000000000c0ffe;

    // From docs/probe/coinbase-probe.json: each ticker's deepest USDC pool (Slipstream-style, tick spacing 10).
    address constant NVDA = 0xb20000000000000000000078ee7ce2fE4908108C;
    address constant NVDA_FEED = 0x04689a41629776563E6822F76f2e57D148d28513;
    address constant NVDA_POOL = 0xF668e21993f0ACd7ab00BB1cFbAeD0df28A3C8EC;
    address constant TSLA = 0xb2000000000000000000001e800a7f5189430cD0;
    address constant TSLA_FEED = 0xFaf869185383a24F8cb00e27BdA6b63B9905DCb4;
    address constant TSLA_POOL = 0x7A33000372f3F028f074182CCb9d16cBEEfBF920;
    address constant META = 0xb2000000000000000000008bC8786B856E61707C;
    address constant META_FEED = 0x6526aE6797A76123638b863AeE4dD27Ba4E4b27D;
    address constant META_POOL = 0xd072410fa13D242e1d53721Bcf7AF02e3455DC96;

    string internal rpcUrl;

    function setUp() public {
        rpcUrl = vm.envOr("BASE_RPC_URL", string("https://base-rpc.publicnode.com"));
        vm.createSelectFork(rpcUrl);
    }

    // ---------------------------------------------------------------- helpers

    /// One `eth_call` on the Base node: `data` against the harness code at HARNESS, holding `usdc` USDC.
    function _run(bytes memory data, uint256 usdc) internal returns (bytes memory) {
        string memory call = string.concat(
            '{"to":"', vm.toString(HARNESS), '","data":"', vm.toString(data), '","gas":"0x5f5e100"}'
        );
        bytes memory code = vm.getDeployedCode("CoinbaseHarness.sol:CoinbaseHarness");
        // With dynamic test linking the harness deploys through a cheatcode the node doesn't have.
        require(code.length > 24_000, "run with FOUNDRY_PROFILE=fork (just fork-test)");
        bytes32 slot = keccak256(abi.encode(HARNESS, USDC_BALANCE_SLOT));
        string memory overrides = string.concat(
            '{"',
            vm.toString(HARNESS),
            '":{"code":"',
            vm.toString(code),
            '"},"',
            vm.toString(USDC),
            '":{"stateDiff":{"',
            vm.toString(slot),
            '":"',
            vm.toString(bytes32(usdc)),
            '"}}}'
        );
        return vm.rpc(rpcUrl, "eth_call", string.concat("[", call, ',"latest",', overrides, "]"));
    }
}

/// @notice CoinbaseB20Adapter against the real Coinbase stocks, feeds and pools on Base mainnet (BuildPlan M3).
/// Run with `just fork-test`. Read-only: nothing is sent.
///
/// Coinbase stocks are B20 precompiles a local fork can't execute (docs/coinbase-probe.md), so each test sends
/// one `eth_call` to the real Base node. The call runs CoinbaseHarness, injected as code at a fresh address, with
/// USDC credited to it by a storage override. Inside that call the harness deploys the adapter (and, for the
/// vault test, the whole protocol) and trades on the live pools; the node discards everything afterwards.
contract CoinbaseAdapterTest is CoinbaseForkBase {
    // ---------------------------------------------------------------- adapter

    /// $1,000 of NVDA through the live pool: the fill lands within 1% of the oracle quote, the oracle values it
    /// at about $1,000, and selling it all back returns about $1,000 (two pool fees and a little impact).
    function test_buyAndSellThroughTheLivePool() public {
        CoinbaseHarness.Stock[] memory s = new CoinbaseHarness.Stock[](1);
        s[0] = CoinbaseHarness.Stock(NVDA, NVDA_FEED, NVDA_POOL);
        bytes memory ret =
            _run(abi.encodeCall(CoinbaseHarness.runAdapter, (s, 1_000e6, makeAddr("stranger"))), 1_000e6);
        CoinbaseHarness.AdapterResult memory r = abi.decode(ret, (CoinbaseHarness.AdapterResult));

        emit log_named_decimal_uint("NVDA quoted", r.quoteOut, 8);
        emit log_named_decimal_uint("NVDA bought", r.bought, 8);
        emit log_named_decimal_uint("sold back for USDC", r.soldFor, 6);
        assertApproxEqRel(r.bought, r.quoteOut, 0.01e18, "fill within 1% of the oracle");
        assertApproxEqRel(r.boughtValueUsdc, 1_000e6, 0.01e18, "worth about what was paid");
        assertApproxEqRel(r.soldFor, 1_000e6, 0.02e18, "round trip loses under 2%");
        assertLt(r.soldFor, 1_000e6, "a round trip never makes money");
        assertTrue(r.harnessCanHold, "a contract may hold");
        assertTrue(r.strangerCanHold, "a fresh EOA may receive");
    }

    // ---------------------------------------------------------------- full vault journey

    /// Launch a 3-stock motif on the real stocks, mint $3,000, sweep into the pools, redeem a quarter in kind to
    /// a fresh EOA and a quarter as queued cash. NAV holds within the fees and pool costs at every step.
    function test_vaultJourneyOnRealStocks() public {
        CoinbaseHarness.Stock[] memory s = new CoinbaseHarness.Stock[](3);
        s[0] = CoinbaseHarness.Stock(NVDA, NVDA_FEED, NVDA_POOL);
        s[1] = CoinbaseHarness.Stock(TSLA, TSLA_FEED, TSLA_POOL);
        s[2] = CoinbaseHarness.Stock(META, META_FEED, META_POOL);
        uint16[] memory w = new uint16[](3);
        (w[0], w[1], w[2]) = (4_000, 3_000, 3_000);
        address stranger = makeAddr("stranger");

        bytes memory ret = _run(abi.encodeCall(CoinbaseHarness.runVault, (s, w, 3_000e6, stranger)), 3_000e6);
        CoinbaseHarness.VaultResult memory r = abi.decode(ret, (CoinbaseHarness.VaultResult));

        emit log_named_decimal_uint("NAV after mint", r.navAfterMint, 18);
        emit log_named_decimal_uint("NAV after sweep", r.navAfterSweep, 18);
        emit log_named_decimal_uint("NAV after redemptions", r.navAfterRedemptions, 18);
        emit log_named_decimal_uint("cash paid", r.cashPaid, 6);
        emit log_named_decimal_uint("cash cap", r.cashCap, 6);

        assertGt(r.tokensMinted, 0);
        for (uint256 i; i < 3; ++i) {
            assertGt(r.heldAfterSweep[i], 0, "every stock bought");
            assertGt(r.inKindToStranger[i], 0, "every stock delivered in kind");
        }
        assertLt(r.bufferAfterSweep, 3_000e6 * 5 / 100, "the sweep spent all but the buffer");
        assertApproxEqRel(r.navAfterSweep, r.navAfterMint, 0.01e18, "buying through the pools costs under 1%");
        assertApproxEqRel(r.navAfterRedemptions, r.navAfterSweep, 0.01e18, "redeemers don't move NAV much");
        assertEq(r.queueAfterFill, 0, "the cash request filled");
        assertLe(r.cashPaid, r.cashCap, "never above the locked NAV");
        assertApproxEqRel(r.cashPaid, r.cashCap, 0.02e18, "about the locked value");
    }
}
