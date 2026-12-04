// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IIssuerAdapter} from "../interfaces/IIssuerAdapter.sol";
import {INavOracle} from "../interfaces/INavOracle.sol";

/// @notice Coinbase B20 stock token (a precompile at 0xb200…): the policy each transfer scope uses.
interface IB20Token {
    function policyId(bytes32 scope) external view returns (uint64);
}

/// @notice The B20 policy registry (0x8453…0002).
interface IB20PolicyRegistry {
    function isAuthorized(uint64 policyId, address account) external view returns (bool);
}

/// @notice A concentrated-liquidity pool: Aerodrome Slipstream or Uniswap v3. Both call
/// `uniswapV3SwapCallback` on the swapper.
interface IConcentratedPool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @notice Adapter for Coinbase's tokenized stocks on Base (issuer D9). Findings it relies on are in
/// docs/coinbase-probe.md:
///
/// - Valuation: Coinbase feeds report the total-return value of one whole token (multiplier already applied),
///   so value = raw balance × feed price. Tokens have 8 decimals.
/// - Holding: a B20 token checks each transfer scope against a policy in the policy registry. `canHold` asks
///   the registry whether `account` passes the receiver policy.
/// - Trading: primary mint/redeem is for Authorized Participants only, so every trade goes through a USDC pool.
///   Each stock has one configured pool (the deepest one the probe found); the adapter swaps on it directly.
///   The vault bounds every trade against the oracle (band, caps) and checks what actually moved.
contract CoinbaseB20Adapter is IIssuerAdapter, AccessControl {
    using SafeERC20 for IERC20;

    bytes32 public constant ROUTE_ROLE = keccak256("ROUTE_ROLE");
    bytes32 public constant RECEIVER_SCOPE = keccak256("TRANSFER_RECEIVER_POLICY");

    // TickMath bounds: a swap may run to any price; the caller's minimum output is the real limit.
    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE = 1461446703485210103287273052203988822378723970341;

    struct Route {
        address pool;
        bool usdcIsToken0;
    }

    error NoRoute(address asset);
    error PoolMismatch(address pool);
    error NotActivePool();
    error InsufficientOutput(uint256 out, uint256 minOut);

    event RouteSet(address indexed asset, address indexed pool, bool usdcIsToken0);

    IERC20 public immutable usdc;
    INavOracle public immutable oracle;
    IB20PolicyRegistry public immutable policyRegistry;

    mapping(address => Route) public routes;
    /// The pool currently swapping; its callback is the only one accepted. Cleared after each swap.
    address internal _activePool;

    constructor(address admin, IERC20 usdc_, INavOracle oracle_, IB20PolicyRegistry policyRegistry_) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ROUTE_ROLE, admin);
        usdc = usdc_;
        oracle = oracle_;
        policyRegistry = policyRegistry_;
    }

    /// @notice Route `asset` through `pool`, which must pair it with USDC.
    function setRoute(address asset, address pool) external onlyRole(ROUTE_ROLE) {
        address t0 = IConcentratedPool(pool).token0();
        address t1 = IConcentratedPool(pool).token1();
        bool usdcIsToken0 = t0 == address(usdc);
        if (!(usdcIsToken0 ? t1 == asset : (t1 == address(usdc) && t0 == asset))) revert PoolMismatch(pool);
        routes[asset] = Route(pool, usdcIsToken0);
        emit RouteSet(asset, pool, usdcIsToken0);
    }

    // ---------------------------------------------------------------- IIssuerAdapter

    function issuerId() external pure returns (bytes32) {
        return "COINBASE_B20";
    }

    /// @inheritdoc IIssuerAdapter
    function valueOf(address asset, uint256 amount)
        external
        view
        returns (uint256 usdValue, uint64 asOf, bool fresh)
    {
        uint256 p;
        (p, asOf, fresh) = oracle.price(asset);
        usdValue = Math.mulDiv(amount, p, 10 ** IERC20Metadata(asset).decimals());
    }

    /// @inheritdoc IIssuerAdapter
    function quoteBuy(address asset, uint256 usdcAmount) external view returns (uint256 rawOut, bool fresh) {
        uint256 p;
        (p,, fresh) = oracle.price(asset);
        if (p == 0) return (0, false);
        rawOut = Math.mulDiv(usdcAmount * 1e12, 10 ** IERC20Metadata(asset).decimals(), p);
    }

    /// @inheritdoc IIssuerAdapter
    /// @dev False (never a revert) when the token or the registry can't answer.
    function canHold(address asset, address account) external view returns (bool) {
        try IB20Token(asset).policyId(RECEIVER_SCOPE) returns (uint64 id) {
            try policyRegistry.isAuthorized(id, account) returns (bool ok) {
                return ok;
            } catch {
                return false;
            }
        } catch {
            return false;
        }
    }

    /// @inheritdoc IIssuerAdapter
    function buy(address asset, uint256 usdcIn, uint256 minOut, address recipient)
        external
        returns (uint256 out)
    {
        usdc.safeTransferFrom(msg.sender, address(this), usdcIn);
        out = _swap(asset, true, usdcIn, recipient);
        if (out < minOut) revert InsufficientOutput(out, minOut);
    }

    /// @inheritdoc IIssuerAdapter
    function sell(address asset, uint256 amountIn, uint256 minUsdc, address recipient)
        external
        returns (uint256 usdcOut)
    {
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amountIn);
        usdcOut = _swap(asset, false, amountIn, recipient);
        if (usdcOut < minUsdc) revert InsufficientOutput(usdcOut, minUsdc);
    }

    // ---------------------------------------------------------------- swap

    /// Exact-input swap of `amountIn` (USDC when `buyStock`, else the stock) on the asset's pool. The output
    /// goes to `recipient`; input the pool didn't take (it ran out of liquidity) goes back to the caller.
    function _swap(address asset, bool buyStock, uint256 amountIn, address recipient)
        internal
        returns (uint256)
    {
        Route memory r = routes[asset];
        if (r.pool == address(0)) revert NoRoute(asset);
        // Paying USDC in means selling token0 when USDC is token0.
        bool zeroForOne = buyStock == r.usdcIsToken0;
        _activePool = r.pool;
        (int256 a0, int256 a1) = IConcentratedPool(r.pool)
            .swap(
                recipient,
                zeroForOne,
                SafeCast.toInt256(amountIn),
                zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE,
                abi.encode(asset)
            );
        _activePool = address(0);
        (int256 paid, int256 received) = zeroForOne ? (a0, a1) : (a1, a0);
        uint256 unused = amountIn - uint256(paid);
        if (unused > 0) IERC20(buyStock ? address(usdc) : asset).safeTransfer(msg.sender, unused);
        return uint256(-received);
    }

    /// @notice Pool callback: pay what the swap owes. Only the pool this adapter is swapping on may call it.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        if (msg.sender != _activePool || msg.sender == address(0)) revert NotActivePool();
        address asset = abi.decode(data, (address));
        Route memory r = routes[asset];
        if (amount0Delta > 0) {
            IERC20(r.usdcIsToken0 ? address(usdc) : asset).safeTransfer(msg.sender, uint256(amount0Delta));
        }
        if (amount1Delta > 0) {
            IERC20(r.usdcIsToken0 ? asset : address(usdc)).safeTransfer(msg.sender, uint256(amount1Delta));
        }
    }
}
