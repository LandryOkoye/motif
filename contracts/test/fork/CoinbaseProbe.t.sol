// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {AssetRegistry} from "../../src/registry/AssetRegistry.sol";
import {NavOracle} from "../../src/oracle/NavOracle.sol";
import {IAssetRegistry} from "../../src/interfaces/IAssetRegistry.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";

/// @notice Coinbase probe (BuildPlan §9) as fork tests against Base mainnet. Run with `just probe`.
///
/// Coinbase stocks are B20 precompiles: they have no EVM bytecode, so a local fork can't execute them.
/// Questions 1 and 2 therefore send `eth_call` to the real Base node through `vm.rpc`, which runs the
/// precompile (and accepts a state override to give a fresh address contract code). The feeds are ordinary
/// contracts, so NavOracle is tested against them on the local fork.
contract CoinbaseProbeTest is Test {
    address constant NVDA = 0xb20000000000000000000078ee7ce2fE4908108C;
    address constant NVDA_USDC_POOL = 0xF668e21993f0ACd7ab00BB1cFbAeD0df28A3C8EC; // a contract holding NVDAc
    address constant POLICY_REGISTRY = 0x8453000000000000000000000000000000000002;
    // Minimal runtime code, so the override makes the address a contract.
    string constant CONTRACT_CODE = "0x6080604052348015600e575f80fd5b00";

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_RPC_URL", string("https://base-rpc.publicnode.com")));
    }

    // ---------------------------------------------------------------- Q1: can a vault contract hold them?

    function test_q1_freshContractCanReceiveCoinbaseStock() public {
        address freshContract = makeAddr("fresh-vault");
        bytes memory ret = _simulateTransfer(NVDA_USDC_POOL, freshContract, 1e8, true);
        assertTrue(abi.decode(ret, (bool)), "transfer to a fresh contract succeeds");
    }

    function test_q1_contractCanSendCoinbaseStock() public {
        // The sender here is a contract (the pool), so transfer-sender and transfer-executor policies
        // accept contracts too: a vault can pay out in kind.
        bytes memory ret = _simulateTransfer(NVDA_USDC_POOL, makeAddr("receiver"), 1e8, false);
        assertTrue(abi.decode(ret, (bool)));
    }

    // ---------------------------------------------------------------- Q2: can an ordinary holder receive?

    function test_q2_freshEoaCanReceiveCoinbaseStock() public {
        bytes memory ret = _simulateTransfer(NVDA_USDC_POOL, makeAddr("ordinary-holder"), 1e8, false);
        assertTrue(abi.decode(ret, (bool)));
    }

    function test_q2_policyAuthorizesStrangers() public {
        for (uint256 i; i < 4; ++i) {
            bytes32 scope = keccak256(bytes(_scopes()[i]));
            uint64 id =
                abi.decode(_rpcCall(NVDA, abi.encodeWithSignature("policyId(bytes32)", scope)), (uint64));
            address stranger = address(uint160(uint256(keccak256(abi.encode("stranger", i)))));
            bool ok = abi.decode(
                _rpcCall(
                    POLICY_REGISTRY, abi.encodeWithSignature("isAuthorized(uint64,address)", id, stranger)
                ),
                (bool)
            );
            assertTrue(ok, _scopes()[i]);
        }
    }

    // ---------------------------------------------------------------- feeds through NavOracle

    function test_navOracleReadsEveryCoinbaseFeed() public {
        AssetRegistry registry = new AssetRegistry(address(this));
        NavOracle oracle = new NavOracle(registry);
        (address[14] memory tokens, address[14] memory feeds) = _tickers();
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(IAggregatorV3(feeds[i]).decimals(), 8, "Coinbase feeds use 8 decimals");
            assertEq(tokens[i].code.length < 10, true, "token is a precompile stub, not EVM code");
            registry.list(
                tokens[i],
                IAssetRegistry.AssetConfig({
                    adapter: address(1),
                    feed: feeds[i],
                    stalenessLimit: 4 days, // the 24h heartbeat plus a weekend
                    floatCapBps: 1_000,
                    bandBps: 100,
                    perSweepCapUsdc: 0,
                    status: IAssetRegistry.Status.Active
                })
            );
            (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(feeds[i]).latestRoundData();
            (uint256 price, uint64 asOf, bool fresh) = oracle.price(tokens[i]);
            assertEq(price, uint256(answer) * 1e10, "8 -> 18 decimals");
            assertEq(asOf, updatedAt);
            assertTrue(fresh, "fresh within 4 days");
        }
    }

    // ---------------------------------------------------------------- helpers

    function _simulateTransfer(address from, address to, uint256 amount, bool giveToCode)
        internal
        returns (bytes memory)
    {
        string memory call = string.concat(
            '{"from":"',
            vm.toString(from),
            '","to":"',
            vm.toString(NVDA),
            '","data":"',
            vm.toString(abi.encodeWithSignature("transfer(address,uint256)", to, amount)),
            '"}'
        );
        string memory overrides =
            giveToCode ? string.concat(',{"', vm.toString(to), '":{"code":"', CONTRACT_CODE, '"}}') : "";
        return vm.rpc("eth_call", string.concat("[", call, ',"latest"', overrides, "]"));
    }

    function _rpcCall(address to, bytes memory data) internal returns (bytes memory) {
        string memory call = string.concat('{"to":"', vm.toString(to), '","data":"', vm.toString(data), '"}');
        return vm.rpc("eth_call", string.concat("[", call, ',"latest"]'));
    }

    function _scopes() internal pure returns (string[4] memory) {
        return [
            "TRANSFER_SENDER_POLICY",
            "TRANSFER_RECEIVER_POLICY",
            "TRANSFER_EXECUTOR_POLICY",
            "MINT_RECEIVER_POLICY"
        ];
    }

    /// AAPL AMZN ANT COIN CRCL GOOGL INTC META MSFT MSTR NVDA SNDK SPCX TSLA (script/probe/coinbase-tickers.json)
    function _tickers() internal pure returns (address[14] memory t, address[14] memory f) {
        t = [
            0xb200000000000000000000C2e324d24d7eEcd1fb,
            0xb200000000000000000000d9192b6B456483C2E8,
            0xb20000000000000000000016e38FD364d271Ba28,
            0xb200000000000000000000c85a31389D71F3ecfb,
            0xB20000000000000000000019f6E7C675b73C2e4D,
            0xb2000000000000000000002D0BA3164cc74f58B7,
            0xB2000000000000000000004AFF16039bA04bdFBc,
            0xb2000000000000000000008bC8786B856E61707C,
            0xB200000000000000000000Ab99cFa739E253872B,
            0xb2000000000000000000004884b426556b92883d,
            0xb20000000000000000000078ee7ce2fE4908108C,
            0xb200000000000000000000397293Cb8cda9a10c5,
            0xb2000000000000000000007b9fcbd005511aCBd5,
            0xb2000000000000000000001e800a7f5189430cD0
        ];
        f = [
            0x787f13dEa48Db0897CbCDD985de77809D837F988,
            0x06A8E4b3aBB3B7543d8396FB2B763d22820cB295,
            0xeEDc7412E991a3F2BD693eb2aC7fB0F27d4660dA,
            0x408e44f504A7371a345F03a73dDC96A4b48e8aa7,
            0x0231cF2635D1E17bB5c2462cc7504Ba1fBd61f33,
            0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2,
            0xAB657C39bac0D5886250D70849e2E3E008F2EECB,
            0x6526aE6797A76123638b863AeE4dD27Ba4E4b27D,
            0xeB10A6c9aa7E537aEd766C08c35Dae35B321b18c,
            0xB3cE282CD188b35DA0E38D8Bc7d58e33173D202a,
            0x04689a41629776563E6822F76f2e57D148d28513,
            0x388b0dC46C0Fb05A74BeE0994fa5b02c6Fcca2eA,
            0x6A634B235903C4ad6376892180d6fF8612e3Fa68,
            0xFaf869185383a24F8cb00e27BdA6b63B9905DCb4
        ];
    }
}
