// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";

import {MotifFactory} from "../src/core/MotifFactory.sol";
import {BasketVault} from "../src/core/BasketVault.sol";
import {MotifToken} from "../src/core/MotifToken.sol";
import {MockUSDC} from "../src/mocks/MockUSDC.sol";
import {MotifUpkeep} from "../src/automation/MotifUpkeep.sol";
import {IMotifFactory} from "../src/interfaces/IMotifFactory.sol";

/// @notice Seeds the 3 demo motifs (BuildPlan §5) with buys and redemptions from 5 test wallets.
/// Reads addresses from deployments/<chainId>.json. Anvil only: it uses the well-known test mnemonic.
///
/// Wallets (Anvil mnemonic indices): creators 6, 7, 8; buyers 1–5; keeper 9. Buyers 1, 3 and 4 also queue cash
/// redemptions: wallet 3's is filled, wallet 4 cancels, wallet 1's waits for the keeper.
contract Seed is Script {
    string internal constant ANVIL_MNEMONIC = "test test test test test test test test test test test junk";

    string internal json;
    MotifFactory internal factory;
    MockUSDC internal usdc;
    MotifUpkeep internal upkeep;

    function run() external {
        require(block.chainid == 31337, "Seed: Anvil only");
        json = vm.readFile(string.concat(vm.projectRoot(), "/../deployments/31337.json"));
        factory = MotifFactory(vm.parseJsonAddress(json, ".contracts.MotifFactory"));
        usdc = MockUSDC(vm.parseJsonAddress(json, ".contracts.USDC"));
        upkeep = MotifUpkeep(vm.parseJsonAddress(json, ".contracts.MotifUpkeep"));

        string[] memory a1 = new string[](3);
        (a1[0], a1[1], a1[2]) = ("COIN", "CRCL", "MSTR");
        uint16[] memory w1 = new uint16[](3);
        (w1[0], w1[1], w1[2]) = (4_000, 3_000, 3_000);
        BasketVault onchain = _create(
            6,
            "Onchain Economy",
            "ONCHAIN",
            "The companies building the rails: an exchange, a stablecoin issuer and the biggest corporate bitcoin treasury.",
            "crypto",
            a1,
            w1
        );

        string[] memory a2 = new string[](3);
        (a2[0], a2[1], a2[2]) = ("TSLA", "GOOGL", "NVDA");
        uint16[] memory w2 = new uint16[](3);
        (w2[0], w2[1], w2[2]) = (4_000, 3_500, 2_500);
        BasketVault robotaxi = _create(
            7,
            "Robotaxi",
            "ROBOTAXI",
            "Nobody drives in 2030. The fleets, the self-driving software and the chips that run them.",
            "autonomy",
            a2,
            w2
        );

        string[] memory a3 = new string[](4);
        (a3[0], a3[1], a3[2], a3[3]) = ("NVDA", "MSFT", "META", "AMZN");
        uint16[] memory w3 = new uint16[](4);
        (w3[0], w3[1], w3[2], w3[3]) = (3_000, 2_500, 2_500, 2_000);
        BasketVault aisuper = _create(
            8,
            "AI Supercycle",
            "AISUPER",
            "Picks and shovels of the AI boom: the GPU maker and the hyperscalers buying every one of them.",
            "ai",
            a3,
            w3
        );

        // Buys from 5 test wallets.
        _buy(1, onchain, 5_000e6);
        _buy(2, onchain, 2_500e6);
        _buy(3, onchain, 1_200e6);
        _buy(1, robotaxi, 3_000e6);
        _buy(4, robotaxi, 8_000e6);
        _buy(5, robotaxi, 750e6);
        _buy(2, aisuper, 10_000e6);
        _buy(3, aisuper, 4_000e6);
        _buy(4, aisuper, 1_500e6);
        _buy(5, aisuper, 600e6);

        // The keeper moves buffers into stocks and records a NAV point.
        _keep(onchain);
        _keep(robotaxi);
        _keep(aisuper);

        // A few more buys after the sweep, then redemptions.
        _buy(5, onchain, 900e6);
        _buy(1, aisuper, 2_000e6);
        _redeem(2, onchain, 3); // a third of wallet 2's $ONCHAIN
        _redeem(4, robotaxi, 4); // a quarter of wallet 4's $ROBOTAXI
        _redeem(5, aisuper, 1); // all of wallet 5's $AISUPER

        // Queued cash redemptions, one of each outcome: filled, cancelled, still waiting.
        _requestCash(3, onchain, 4); // a quarter of wallet 3's $ONCHAIN, filled below
        uint256 cancelled = _requestCash(4, aisuper, 10);
        vm.broadcast(_key(4));
        aisuper.cancelCashRedeem(cancelled);
        _requestCash(1, robotaxi, 5); // waits for the keeper's next fill job
        address[] memory one = new address[](1);
        one[0] = address(onchain);
        bytes memory fillJob = abi.encode(upkeep.JOB_FILL(), one);
        vm.broadcast(_key(9));
        upkeep.performUpkeep(fillJob);

        console2.log("seeded 3 motifs; motifCount =", factory.motifCount());
    }

    function _key(uint32 i) internal pure returns (uint256) {
        return vm.deriveKey(ANVIL_MNEMONIC, i);
    }

    function _create(
        uint32 who,
        string memory name,
        string memory symbol,
        string memory story,
        string memory theme,
        string[] memory tickers,
        uint16[] memory weights
    ) internal returns (BasketVault) {
        address[] memory assets = new address[](tickers.length);
        for (uint256 i; i < tickers.length; ++i) {
            assets[i] = vm.parseJsonAddress(json, string.concat(".assets.", tickers[i], ".token"));
        }
        vm.startBroadcast(_key(who));
        uint256 fee = factory.launchFeeUsdc();
        if (fee > 0) {
            usdc.mint(vm.addr(_key(who)), fee);
            usdc.approve(address(factory), fee);
        }
        (, address vault) = factory.createMotif(
            IMotifFactory.MotifParams({
                name: name,
                symbol: symbol,
                story: story,
                theme: theme,
                assets: assets,
                weightsBps: weights,
                motifClass: 0,
                dividendMode: 0
            })
        );
        vm.stopBroadcast();
        console2.log(symbol, vault);
        return BasketVault(vault);
    }

    function _buy(uint32 who, BasketVault vault, uint256 usdcIn) internal {
        address me = vm.addr(_key(who));
        vm.startBroadcast(_key(who));
        usdc.mint(me, usdcIn);
        usdc.approve(address(vault), usdcIn);
        (uint256 quote,,) = vault.previewMint(usdcIn);
        vault.mint(usdcIn, quote * 99 / 100, me);
        vm.stopBroadcast();
    }

    function _redeem(uint32 who, BasketVault vault, uint256 divisor) internal {
        address me = vm.addr(_key(who));
        uint256 tokens = MotifToken(vault.token()).balanceOf(me) / divisor;
        (, uint256[] memory amounts,) = vault.previewRedeem(tokens);
        // The holding fee keeps streaming until the transaction lands, so leave 1% room.
        for (uint256 i; i < amounts.length; ++i) {
            amounts[i] = amounts[i] * 99 / 100;
        }
        vm.broadcast(_key(who));
        vault.redeemInKind(tokens, amounts, me);
    }

    function _requestCash(uint32 who, BasketVault vault, uint256 divisor) internal returns (uint256 id) {
        address me = vm.addr(_key(who));
        uint256 tokens = MotifToken(vault.token()).balanceOf(me) / divisor;
        vm.broadcast(_key(who));
        id = vault.requestCashRedeem(tokens, me);
    }

    /// What Chainlink Automation does: the forwarder (wallet 9 locally) runs both upkeep jobs for the vault.
    function _keep(BasketVault vault) internal {
        address[] memory one = new address[](1);
        one[0] = address(vault);
        vm.startBroadcast(_key(9));
        upkeep.performUpkeep(abi.encode(upkeep.JOB_SWEEP(), one));
        upkeep.performUpkeep(abi.encode(upkeep.JOB_CHECKPOINT(), one));
        vm.stopBroadcast();
    }
}
