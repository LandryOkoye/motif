// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AssetRegistry} from "../src/registry/AssetRegistry.sol";
import {CoinbaseB20Adapter} from "../src/adapters/CoinbaseB20Adapter.sol";
import {IAssetRegistry} from "../src/interfaces/IAssetRegistry.sol";

/// @notice The Coinbase stocks Motif lists on Base mainnet (BuildPlan M3), from the probe in docs/coinbase-probe.md
/// (block 65,084,625). Checked against the live chain by test/fork/CoinbaseListings.t.sol (`just fork-test`).
///
/// - Tickers: every stock with a Chainlink feed and a USDC pool. COIN is left out: it has a feed but no supply
///   and no pools. Its ticker is still blocked for motif symbols (`blockedSymbols`).
/// - Route: the deepest USDC pool the probe found (all are Slipstream-style, tick spacing 10, 0.05% fee).
/// - Per-sweep cap: 25% of the USDC that moves the route pool's price +1%, so one sweep moves it about 0.25%.
///   Starting values from one pre-market snapshot; re-run `just probe` in market hours before mainnet.
/// - Band 1%: pool prices sat within 0.5% of the feeds, a capped trade adds about 0.3% with the fee.
/// - Staleness 4 days: feeds hold Friday's value over the weekend (probe finding 6).
/// - Float cap 10% of a stock's supply per motif.
abstract contract CoinbaseListings {
    struct Listing {
        string symbol;
        string name;
        string sector;
        address token;
        address feed;
        address pool;
        uint128 perSweepCapUsdc;
    }

    uint32 internal constant STALENESS_LIMIT = 4 days;
    uint16 internal constant FLOAT_CAP_BPS = 1_000;
    uint16 internal constant BAND_BPS = 100;

    function _coinbaseListings() internal pure returns (Listing[] memory l) {
        l = new Listing[](13);
        l[0] = Listing(
            "AAPL",
            "Apple",
            "Consumer Tech",
            0xb200000000000000000000C2e324d24d7eEcd1fb,
            0x787f13dEa48Db0897CbCDD985de77809D837F988,
            0xF5FCB9CDAFcE67d50AfEf298F88E709d2B946BA6,
            24_000e6
        );
        l[1] = Listing(
            "AMZN",
            "Amazon",
            "E-commerce & Cloud",
            0xb200000000000000000000d9192b6B456483C2E8,
            0x06A8E4b3aBB3B7543d8396FB2B763d22820cB295,
            0x532e0F46d1e528507FC9454d5847C231f23bDDf6,
            30_000e6
        );
        l[2] = Listing(
            "ANT",
            "Anthropic",
            "AI",
            0xb20000000000000000000016e38FD364d271Ba28,
            0xeEDc7412E991a3F2BD693eb2aC7fB0F27d4660dA,
            0x599C4225FE90214795a0be228D20d7680f8CED15,
            19_000e6
        );
        l[3] = Listing(
            "CRCL",
            "Circle",
            "Fintech",
            0xB20000000000000000000019f6E7C675b73C2e4D,
            0x0231cF2635D1E17bB5c2462cc7504Ba1fBd61f33,
            0x294666AD6a415E8C33Af801225c04079BB4f1133,
            10_000e6
        );
        l[4] = Listing(
            "GOOGL",
            "Alphabet",
            "Internet",
            0xb2000000000000000000002D0BA3164cc74f58B7,
            0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2,
            0x16c70F04C3080a127486Cdf5a4C33c066bBF47C3,
            18_000e6
        );
        l[5] = Listing(
            "INTC",
            "Intel",
            "Semiconductors",
            0xB2000000000000000000004AFF16039bA04bdFBc,
            0xAB657C39bac0D5886250D70849e2E3E008F2EECB,
            0x3D384288fA79B51De882B06B617aB7989CcAd4f3,
            12_000e6
        );
        l[6] = Listing(
            "META",
            "Meta Platforms",
            "Internet",
            0xb2000000000000000000008bC8786B856E61707C,
            0x6526aE6797A76123638b863AeE4dD27Ba4E4b27D,
            0xd072410fa13D242e1d53721Bcf7AF02e3455DC96,
            27_000e6
        );
        l[7] = Listing(
            "MSFT",
            "Microsoft",
            "Software",
            0xB200000000000000000000Ab99cFa739E253872B,
            0xeB10A6c9aa7E537aEd766C08c35Dae35B321b18c,
            0x2740C0faAb738F6e346e545fDE02aEF9B1A01ee7,
            41_000e6
        );
        l[8] = Listing(
            "MSTR",
            "Strategy",
            "Bitcoin Treasury",
            0xb2000000000000000000004884b426556b92883d,
            0xB3cE282CD188b35DA0E38D8Bc7d58e33173D202a,
            0x66DCd42E6314B287110922AE36cB2a8bdEECc153,
            8_000e6
        );
        l[9] = Listing(
            "NVDA",
            "NVIDIA",
            "Semiconductors",
            0xb20000000000000000000078ee7ce2fE4908108C,
            0x04689a41629776563E6822F76f2e57D148d28513,
            0xF668e21993f0ACd7ab00BB1cFbAeD0df28A3C8EC,
            45_000e6
        );
        l[10] = Listing(
            "SNDK",
            "Sandisk",
            "Semiconductors",
            0xb200000000000000000000397293Cb8cda9a10c5,
            0x388b0dC46C0Fb05A74BeE0994fa5b02c6Fcca2eA,
            0x2836e062a3fe75943a7F4A552E2365b98E414E75,
            10_000e6
        );
        l[11] = Listing(
            "SPCX",
            "SpaceX",
            "Aerospace",
            0xb2000000000000000000007b9fcbd005511aCBd5,
            0x6A634B235903C4ad6376892180d6fF8612e3Fa68,
            0x880dB7Dda4407D99508574E680d067D1164B3cFE,
            24_000e6
        );
        l[12] = Listing(
            "TSLA",
            "Tesla",
            "Automotive",
            0xb2000000000000000000001e800a7f5189430cD0,
            0xFaf869185383a24F8cb00e27BdA6b63B9905DCb4,
            0x7A33000372f3F028f074182CCb9d16cBEEfBF920,
            26_000e6
        );
    }

    /// Lists every stock as Active behind `adapter` and routes it through its pool. The caller needs
    /// REGISTRAR_ROLE on the registry and ROUTE_ROLE on the adapter.
    function _listCoinbaseStocks(AssetRegistry registry, CoinbaseB20Adapter adapter) internal {
        Listing[] memory l = _coinbaseListings();
        for (uint256 i; i < l.length; ++i) {
            registry.list(
                l[i].token,
                IAssetRegistry.AssetConfig({
                    adapter: address(adapter),
                    feed: l[i].feed,
                    stalenessLimit: STALENESS_LIMIT,
                    floatCapBps: FLOAT_CAP_BPS,
                    bandBps: BAND_BPS,
                    perSweepCapUsdc: l[i].perSweepCapUsdc,
                    status: IAssetRegistry.Status.Active
                })
            );
            adapter.setRoute(l[i].token, l[i].pool);
        }
    }

    /// Every Coinbase ticker, listed or not: motif symbols may not copy a real stock ticker.
    function _blockedSymbols() internal pure returns (string[] memory s) {
        Listing[] memory l = _coinbaseListings();
        s = new string[](l.length + 1);
        for (uint256 i; i < l.length; ++i) {
            s[i] = l[i].symbol;
        }
        s[l.length] = "COIN";
    }
}
