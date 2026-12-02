// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IBasketVault} from "../interfaces/IBasketVault.sol";
import {IAssetRegistry} from "../interfaces/IAssetRegistry.sol";
import {IIssuerAdapter} from "../interfaces/IIssuerAdapter.sol";
import {IFeeRouter} from "../interfaces/IFeeRouter.sol";
import {IMotifFactory} from "../interfaces/IMotifFactory.sol";
import {MotifToken} from "./MotifToken.sol";
import {PremiumCurve} from "./PremiumCurve.sol";

/// @notice Holds one motif's basket (stocks plus a USDC buffer). Deployed as an EIP-1167 clone.
///
/// The floor: `redeemInKind` pays every holder exactly their pro-rata share of every holding, minus the
/// cash-out fee. It reads balances and supply only: no oracle, no keeper, no pause flag.
///
/// Assets leave the vault only through: redeemInKind, claimDeferred (assets already owed to a
/// redeemer), sweep (USDC → stocks via the adapter), and fees sent to the FeeRouter.
contract BasketVault is IBasketVault, Initializable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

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

    error StaleOracle();
    error MintIsPaused();
    error ZeroAmount();
    error ZeroAddress();
    error Slippage();
    error LengthMismatch();
    error NotGuardian();

    MotifToken internal _token;
    IERC20 public usdc;
    IAssetRegistry public registry;
    IFeeRouter public feeRouter;
    IMotifFactory public factory;
    address public creator;
    Params public params;

    address[] internal _components;
    uint16[] internal _targetBps;

    bool public mintPaused;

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

    // ---------------------------------------------------------------- modifiers

    modifier onlyGuardian() {
        if (!factory.isGuardian(msg.sender)) revert NotGuardian();
        _;
    }

    // ---------------------------------------------------------------- views

    function token() external view returns (address) {
        return address(_token);
    }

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

    /// @inheritdoc IBasketVault
    function previewMint(uint256 usdcIn)
        public
        view
        returns (uint256 tokensOut, uint256 fee, uint256 pricePerToken)
    {
        (uint256 value,, bool fresh) = totalValue();
        if (!fresh) revert StaleOracle();
        uint256 price;
        (tokensOut, fee, price) = _quoteMint(usdcIn, value);
        pricePerToken = Math.mulDiv(price, BPS + params.mintFeeBps, BPS, Math.Rounding.Ceil);
    }

    // ---------------------------------------------------------------- mint

    /// @inheritdoc IBasketVault
    function mint(uint256 usdcIn, uint256 minTokensOut, address receiver)
        external
        nonReentrant
        returns (uint256 tokensOut)
    {
        if (mintPaused) revert MintIsPaused();
        if (usdcIn == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();

        (uint256 value,, bool fresh) = totalValue();
        if (!fresh) revert StaleOracle();
        uint256 fee;
        uint256 price;
        (tokensOut, fee, price) = _quoteMint(usdcIn, value);
        if (tokensOut == 0 || tokensOut < minTokensOut) revert Slippage();

        IERC20 u = usdc;
        u.safeTransferFrom(msg.sender, address(this), usdcIn - fee);
        if (fee > 0) {
            u.safeTransferFrom(msg.sender, address(feeRouter), fee);
            feeRouter.accrue(address(u), creator, fee, IFeeRouter.FeeKind.Mint);
            emit FeeAccrued(address(u), fee, uint8(IFeeRouter.FeeKind.Mint));
        }
        _token.mint(receiver, tokensOut);

        uint256 supplyAfter = _token.totalSupply();
        uint256 navAfter = Math.mulDiv(value + (usdcIn - fee) * USDC_TO_WAD, WAD, supplyAfter);
        uint256 grossPrice = Math.mulDiv(price, BPS + params.mintFeeBps, BPS, Math.Rounding.Ceil);
        emit Minted(msg.sender, receiver, usdcIn, fee, tokensOut, grossPrice, navAfter, supplyAfter);
    }

    // ---------------------------------------------------------------- guardian

    /// @notice Pause or resume minting. There is deliberately no way to pause redemption.
    function setMintPaused(bool paused) external onlyGuardian {
        mintPaused = paused;
        emit Paused(paused);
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

    /// Mint quote. NAV is rounded up and the token amount down, so a mint never lowers NAV per token.
    function _quoteMint(uint256 usdcIn, uint256 value)
        internal
        view
        returns (uint256 tokensOut, uint256 fee, uint256 price)
    {
        Params memory p = params;
        fee = Math.mulDiv(usdcIn, p.mintFeeBps, BPS + p.mintFeeBps, Math.Rounding.Ceil);
        uint256 netWad = (usdcIn - fee) * USDC_TO_WAD;
        uint256 supply = _token.totalSupply();
        uint256 nav = _navFrom(value, Math.Rounding.Ceil);
        price = PremiumCurve.price(nav, supply, netWad, p.alpha, p.k);
        tokensOut = price == 0 ? 0 : Math.mulDiv(netWad, WAD, price);
    }
}
