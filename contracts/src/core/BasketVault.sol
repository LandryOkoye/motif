// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IBasketVault} from "../interfaces/IBasketVault.sol";
import {IAssetRegistry} from "../interfaces/IAssetRegistry.sol";
import {IIssuerAdapter} from "../interfaces/IIssuerAdapter.sol";
import {IFeeRouter} from "../interfaces/IFeeRouter.sol";
import {IMotifFactory} from "../interfaces/IMotifFactory.sol";
import {MotifToken} from "./MotifToken.sol";

/// @notice Holds one motif's basket (stocks plus a USDC buffer). Deployed as an EIP-1167 clone.
///
/// The floor: `redeemInKind` pays every holder exactly their pro-rata share of every holding, minus the
/// cash-out fee. It reads balances and supply only: no oracle, no keeper, no pause flag.
///
/// Assets leave the vault only through: redeemInKind, claimDeferred (assets already owed to a
/// redeemer), sweep (USDC → stocks via the adapter), and fees sent to the FeeRouter.
contract BasketVault is IBasketVault, Initializable {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant USDC_TO_WAD = 1e12; // USDC has 6 decimals

    struct Params {
        uint64 alpha; // premium cap, WAD (1e18 = price ≤ 2× NAV)
        uint128 k; // curve half-saturation supply, 18 decimals
        uint16 mintFeeBps;
        uint16 cashOutFeeBps;
        uint16 bufferTargetBps; // share of NAV kept as USDC after a sweep
        uint128 initialNav; // NAV per token at zero supply, WAD
    }

    struct InitArgs {
        MotifToken token;
        IERC20 usdc;
        IAssetRegistry registry;
        IFeeRouter feeRouter;
        IMotifFactory factory;
        address creator;
        address[] components;
        uint16[] targetBps;
        Params params;
    }

    error LengthMismatch();

    MotifToken internal _token;
    IERC20 public usdc;
    IAssetRegistry public registry;
    IFeeRouter public feeRouter;
    IMotifFactory public factory;
    address public creator;
    Params public params;

    address[] internal _components;
    uint16[] internal _targetBps;

    constructor() {
        _disableInitializers();
    }

    function initialize(InitArgs calldata a) external initializer {
        if (a.components.length != a.targetBps.length) revert LengthMismatch();
        _token = a.token;
        usdc = a.usdc;
        registry = a.registry;
        feeRouter = a.feeRouter;
        factory = a.factory;
        creator = a.creator;
        params = a.params;
        _components = a.components;
        _targetBps = a.targetBps;
    }

    // ---------------------------------------------------------------- views

    function navPerToken() public view returns (uint256 nav, uint64 asOf, bool fresh) {
        uint256 value;
        (value, asOf, fresh) = totalValue();
        nav = _navFrom(value, Math.Rounding.Floor);
    }

    /// @notice USD value (18 decimals) of everything the vault holds, the oldest price used, and whether all were fresh.
    function totalValue() public view returns (uint256 value, uint64 asOf, bool fresh) {
        fresh = true;
        asOf = uint64(block.timestamp);
        uint256 n = _components.length;
        for (uint256 i; i < n; ++i) {
            address asset = _components[i];
            uint256 amount = _holdingOf(asset);
            if (amount == 0) continue;
            (uint256 v, uint64 t, bool f) = _adapter(asset).valueOf(asset, amount);
            value += v;
            if (t < asOf) asOf = t;
            if (!f) fresh = false;
        }
        value += _holdingOf(address(usdc)) * USDC_TO_WAD;
    }

    // ---------------------------------------------------------------- internals

    function _holdingOf(address asset) internal view returns (uint256) {
        return IERC20(asset).balanceOf(address(this));
    }

    function _adapter(address asset) internal view returns (IIssuerAdapter) {
        return IIssuerAdapter(registry.config(asset).adapter);
    }

    function _navFrom(uint256 value, Math.Rounding r) internal view returns (uint256) {
        uint256 supply = _token.totalSupply();
        if (supply == 0) return params.initialNav;
        return Math.mulDiv(value, WAD, supply, r);
    }
}
