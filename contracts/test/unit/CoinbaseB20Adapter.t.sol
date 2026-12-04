// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CoinbaseB20Adapter, IB20PolicyRegistry} from "../../src/adapters/CoinbaseB20Adapter.sol";
import {INavOracle} from "../../src/interfaces/INavOracle.sol";
import {MockUSDC} from "../../src/mocks/MockUSDC.sol";

/// A B20 stock as the adapter sees it: an ERC20 with a policy per transfer scope.
contract FakeB20 is MockUSDC {
    uint64 public receiverPolicy = 5;

    function policyId(bytes32) external view returns (uint64) {
        return receiverPolicy;
    }
}

contract FakePolicyRegistry is IB20PolicyRegistry {
    mapping(address => bool) public blocked;

    function block_(address a) external {
        blocked[a] = true;
    }

    function isAuthorized(uint64 id, address a) external view returns (bool) {
        return id == 5 && !blocked[a];
    }
}

/// A concentrated-liquidity pool reduced to what the adapter relies on: pays out at a fixed rate, takes at most
/// `maxIn` (then stops, as a real pool does at its price limit), and checks it was paid in the callback.
contract FakePool {
    address public token0;
    address public token1;
    uint256 public maxIn = type(uint256).max;

    constructor(address t0, address t1) {
        (token0, token1) = (t0, t1);
    }

    function setMaxIn(uint256 m) external {
        maxIn = m;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        uint256 amountIn = uint256(amountSpecified) < maxIn ? uint256(amountSpecified) : maxIn;
        (address tIn, address tOut) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 out = amountIn; // 1:1, both sides 6 decimals here
        IERC20(tOut).transfer(recipient, out);
        (a0, a1) = zeroForOne ? (int256(amountIn), -int256(out)) : (-int256(out), int256(amountIn));
        uint256 before = IERC20(tIn).balanceOf(address(this));
        CoinbaseB20Adapter(msg.sender).uniswapV3SwapCallback(a0, a1, data);
        require(IERC20(tIn).balanceOf(address(this)) >= before + amountIn, "not paid");
    }
}

/// @notice CoinbaseB20Adapter's own guards (routes, callback, roles, canHold). The real stocks and pools are
/// covered by the fork tests (test/fork/CoinbaseAdapter.t.sol, `just fork-test`).
contract CoinbaseB20AdapterTest is Test {
    MockUSDC internal usdc = new MockUSDC();
    FakeB20 internal stock = new FakeB20();
    FakePolicyRegistry internal policies = new FakePolicyRegistry();
    CoinbaseB20Adapter internal adapter;
    FakePool internal pool;
    address internal admin = makeAddr("admin");
    address internal vault = makeAddr("vault");

    function setUp() public {
        adapter = new CoinbaseB20Adapter(admin, usdc, INavOracle(address(0)), policies);
        pool = new FakePool(address(usdc), address(stock));
        vm.prank(admin);
        adapter.setRoute(address(stock), address(pool));
        usdc.mint(address(pool), 1_000_000e6);
        stock.mint(address(pool), 1_000_000e6);
        usdc.mint(vault, 10_000e6);
        vm.startPrank(vault);
        usdc.approve(address(adapter), type(uint256).max);
        stock.approve(address(adapter), type(uint256).max);
        vm.stopPrank();
    }

    function test_buyAndSell_settleThroughThePool() public {
        vm.prank(vault);
        uint256 out = adapter.buy(address(stock), 1_000e6, 1_000e6, vault);
        assertEq(out, 1_000e6);
        assertEq(stock.balanceOf(vault), 1_000e6);

        vm.prank(vault);
        uint256 usdcOut = adapter.sell(address(stock), 400e6, 400e6, vault);
        assertEq(usdcOut, 400e6);
        assertEq(usdc.balanceOf(vault), 9_400e6);
        assertEq(usdc.balanceOf(address(adapter)), 0, "nothing left in the adapter");
        assertEq(stock.balanceOf(address(adapter)), 0);
    }

    /// The pool takes only part of the input (it hit its price limit): the rest goes back to the caller.
    function test_partialFill_refundsTheUnusedInput() public {
        pool.setMaxIn(300e6);
        vm.prank(vault);
        uint256 out = adapter.buy(address(stock), 1_000e6, 0, vault);
        assertEq(out, 300e6);
        assertEq(usdc.balanceOf(vault), 9_700e6, "700 back");
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    function test_minOut_reverts() public {
        vm.prank(vault);
        vm.expectRevert(
            abi.encodeWithSelector(CoinbaseB20Adapter.InsufficientOutput.selector, 1_000e6, 1_001e6)
        );
        adapter.buy(address(stock), 1_000e6, 1_001e6, vault);
    }

    function test_noRoute_reverts() public {
        FakeB20 other = new FakeB20();
        vm.prank(vault);
        vm.expectRevert(abi.encodeWithSelector(CoinbaseB20Adapter.NoRoute.selector, address(other)));
        adapter.buy(address(other), 1e6, 0, vault);
    }

    /// Nobody but the pool mid-swap can make the adapter pay: a direct call would drain anything it holds.
    function test_callback_onlyTheActivePool() public {
        usdc.mint(address(adapter), 1e6);
        vm.expectRevert(CoinbaseB20Adapter.NotActivePool.selector);
        adapter.uniswapV3SwapCallback(1e6, 0, abi.encode(address(stock)));

        vm.prank(address(pool)); // the routed pool too, outside a swap
        vm.expectRevert(CoinbaseB20Adapter.NotActivePool.selector);
        adapter.uniswapV3SwapCallback(1e6, 0, abi.encode(address(stock)));
    }

    function test_setRoute_rejectsAPoolWithoutTheAssetAndUsdc() public {
        FakeB20 other = new FakeB20();
        FakePool wrong = new FakePool(address(other), address(usdc));
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(CoinbaseB20Adapter.PoolMismatch.selector, address(wrong)));
        adapter.setRoute(address(stock), address(wrong));
    }

    /// USDC as token1 works too.
    function test_setRoute_eitherTokenOrder() public {
        FakePool flipped = new FakePool(address(stock), address(usdc));
        usdc.mint(address(flipped), 1_000e6);
        stock.mint(address(flipped), 1_000e6);
        vm.prank(admin);
        adapter.setRoute(address(stock), address(flipped));
        (, bool usdcIsToken0) = adapter.routes(address(stock));
        assertFalse(usdcIsToken0);
        vm.prank(vault);
        assertEq(adapter.buy(address(stock), 100e6, 100e6, vault), 100e6);
    }

    function test_setRoute_onlyRouteRole() public {
        vm.prank(vault);
        vm.expectRevert();
        adapter.setRoute(address(stock), address(pool));
    }

    function test_canHold_followsTheReceiverPolicy() public {
        assertTrue(adapter.canHold(address(stock), vault));
        policies.block_(vault);
        assertFalse(adapter.canHold(address(stock), vault));
    }

    /// A token without B20 policies answers false instead of reverting the vault's call.
    function test_canHold_falseForANonB20Token() public view {
        assertFalse(adapter.canHold(address(usdc), vault));
    }
}
