// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IMotifFactory} from "../interfaces/IMotifFactory.sol";
import {IAssetRegistry} from "../interfaces/IAssetRegistry.sol";
import {IFeeRouter} from "../interfaces/IFeeRouter.sol";
import {ITransferPolicy} from "../interfaces/ITransferPolicy.sol";
import {MotifToken} from "./MotifToken.sol";
import {BasketVault} from "./BasketVault.sol";

/// @notice Validates a basket and deploys a motif: an EIP-1167 clone of MotifToken and of BasketVault.
contract MotifFactory is IMotifFactory, AccessControl {
    using SafeERC20 for IERC20;

    bytes32 public constant PARAM_ROLE = keccak256("PARAM_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    uint256 public constant MIN_COMPONENTS = 2;
    uint256 public constant MAX_COMPONENTS = 10;
    uint256 public constant MIN_SYMBOL_LENGTH = 2;
    uint256 public constant MAX_SYMBOL_LENGTH = 10;

    error ComponentCount(uint256 count);
    error LengthMismatch();
    error AssetNotActive(address asset);
    error DuplicateAsset(address asset);
    error ZeroWeight();
    error WeightsSum(uint256 sum);
    error InvalidSymbol();
    error SymbolTaken(string symbol);
    error SymbolBlocked(string symbol);
    error UnsupportedClass(uint8 motifClass);
    error UnsupportedDividendMode(uint8 mode);
    error EmptyName();
    error InvalidParams();
    error NotMotifVault();

    event DefaultsSet(BasketVault.Params params);
    event LaunchFeeSet(uint256 usdcAmount);
    event KeeperSet(address forwarder, uint64 gracePeriod);
    event SymbolBlocklistSet(bytes32 indexed symbolHash, string symbol, bool blocked);
    event TvlCapsSet(uint256 motifCapUsdc, uint256 globalCapUsdc);

    address public immutable tokenImplementation;
    address public immutable vaultImplementation;
    IERC20 public immutable usdc;
    IAssetRegistry public immutable registry;
    IFeeRouter public immutable feeRouter;

    /// The holding fee may never exceed 5% a year.
    uint16 public constant MAX_HOLDING_FEE_BPS = 500;
    BasketVault.Params public defaults;
    uint256 public launchFeeUsdc;
    address public keeperForwarder;
    uint64 public keeperGracePeriod;

    address[] internal _vaults;
    mapping(address => bool) public isMotifVault;
    mapping(address => address) public tokenOfVault;
    /// keccak256(symbol) => taken by an existing motif
    mapping(bytes32 => bool) public symbolTaken;
    /// keccak256(symbol) => blocked (real stock tickers, offensive terms)
    mapping(bytes32 => bool) public symbolBlocked;

    /// @inheritdoc IMotifFactory
    uint256 public motifTvlCapUsdc;
    /// @inheritdoc IMotifFactory
    uint256 public globalTvlCapUsdc;
    /// @inheritdoc IMotifFactory
    uint256 public totalNetDepositsUsdc;

    constructor(
        address admin,
        IERC20 usdc_,
        IAssetRegistry registry_,
        IFeeRouter feeRouter_,
        BasketVault.Params memory defaults_,
        uint64 keeperGracePeriod_
    ) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(PARAM_ROLE, admin);
        _grantRole(GUARDIAN_ROLE, admin);
        usdc = usdc_;
        registry = registry_;
        feeRouter = feeRouter_;
        tokenImplementation = address(new MotifToken());
        vaultImplementation = address(new BasketVault());
        _setDefaults(defaults_);
        keeperGracePeriod = keeperGracePeriod_;
        emit KeeperSet(address(0), keeperGracePeriod_);
    }

    // ---------------------------------------------------------------- launch

    /// @inheritdoc IMotifFactory
    function createMotif(MotifParams calldata p) external returns (address token, address vault) {
        _validate(p);
        bytes32 symbolHash = keccak256(bytes(p.symbol));
        symbolTaken[symbolHash] = true;

        uint256 fee = launchFeeUsdc;
        if (fee > 0) {
            usdc.safeTransferFrom(msg.sender, address(feeRouter), fee);
            feeRouter.accrue(address(usdc), address(0), fee, IFeeRouter.FeeKind.Launch);
        }

        token = Clones.clone(tokenImplementation);
        vault = Clones.clone(vaultImplementation);
        MotifToken(token).initialize(p.name, p.symbol, vault, ITransferPolicy(address(0)));
        BasketVault(vault)
            .initialize(
                BasketVault.InitArgs({
                    token: MotifToken(token),
                    usdc: usdc,
                    registry: registry,
                    feeRouter: feeRouter,
                    factory: IMotifFactory(address(this)),
                    creator: msg.sender,
                    components: p.assets,
                    targetBps: p.weightsBps,
                    params: defaults
                })
            );

        uint256 index = _vaults.length;
        _vaults.push(vault);
        isMotifVault[vault] = true;
        tokenOfVault[vault] = token;
        // The factory holds SOURCE_ADMIN_ROLE on the router, so it can let each vault accrue fees.
        AccessControl(address(feeRouter)).grantRole(keccak256("SOURCE_ROLE"), vault);

        _emitCreated(vault, token, index, p);
    }

    // ---------------------------------------------------------------- views

    /// @inheritdoc IMotifFactory
    function motifCount() external view returns (uint256) {
        return _vaults.length;
    }

    /// @inheritdoc IMotifFactory
    function motifs(uint256 offset, uint256 limit) external view returns (address[] memory vaults) {
        uint256 total = _vaults.length;
        if (offset >= total) return new address[](0);
        uint256 end = offset + limit > total ? total : offset + limit;
        vaults = new address[](end - offset);
        for (uint256 i = offset; i < end; ++i) {
            vaults[i - offset] = _vaults[i];
        }
    }

    /// @inheritdoc IMotifFactory
    function isGuardian(address account) external view returns (bool) {
        return hasRole(GUARDIAN_ROLE, account);
    }

    /// @notice Checks `symbol` the same way `createMotif` does. Returns 0 if usable, else a reason code:
    /// 1 invalid format, 2 blocked, 3 taken.
    function symbolStatus(string calldata symbol) external view returns (uint8) {
        if (!_validSymbol(bytes(symbol))) return 1;
        bytes32 h = keccak256(bytes(symbol));
        if (symbolBlocked[h]) return 2;
        if (symbolTaken[h]) return 3;
        return 0;
    }

    // ---------------------------------------------------------------- params

    function setDefaults(BasketVault.Params calldata d) external onlyRole(PARAM_ROLE) {
        _setDefaults(d);
    }

    function setLaunchFee(uint256 usdcAmount) external onlyRole(PARAM_ROLE) {
        launchFeeUsdc = usdcAmount;
        emit LaunchFeeSet(usdcAmount);
    }

    /// @notice Set the TVL caps (USDC, 6 decimals; 0 = no cap). Caps only stop new mints; lowering one below
    /// the current TVL never touches existing holders or redemptions.
    function setTvlCaps(uint256 motifCapUsdc, uint256 globalCapUsdc) external onlyRole(PARAM_ROLE) {
        motifTvlCapUsdc = motifCapUsdc;
        globalTvlCapUsdc = globalCapUsdc;
        emit TvlCapsSet(motifCapUsdc, globalCapUsdc);
    }

    /// @inheritdoc IMotifFactory
    /// @dev Removals saturate at zero, so a report can never revert a redemption.
    function recordNetDeposits(int256 delta) external {
        if (!isMotifVault[msg.sender]) revert NotMotifVault();
        if (delta >= 0) {
            totalNetDepositsUsdc += uint256(delta);
        } else {
            uint256 d = uint256(-delta);
            totalNetDepositsUsdc = d >= totalNetDepositsUsdc ? 0 : totalNetDepositsUsdc - d;
        }
    }

    function setKeeper(address forwarder, uint64 gracePeriod) external onlyRole(PARAM_ROLE) {
        keeperForwarder = forwarder;
        keeperGracePeriod = gracePeriod;
        emit KeeperSet(forwarder, gracePeriod);
    }

    function setSymbolBlocked(string[] calldata symbols, bool blocked) external onlyRole(PARAM_ROLE) {
        for (uint256 i; i < symbols.length; ++i) {
            bytes32 h = keccak256(bytes(symbols[i]));
            symbolBlocked[h] = blocked;
            emit SymbolBlocklistSet(h, symbols[i], blocked);
        }
    }

    // ---------------------------------------------------------------- internals

    function _emitCreated(address vault, address token, uint256 index, MotifParams calldata p) internal {
        emit MotifCreated(
            vault,
            token,
            msg.sender,
            index,
            p.name,
            p.symbol,
            p.story,
            p.theme,
            p.assets,
            p.weightsBps,
            p.motifClass,
            p.dividendMode
        );
    }

    function _setDefaults(BasketVault.Params memory d) internal {
        if (
            d.mintFeeBps > 1_000 || d.cashOutFeeBps > 1_000 || d.bufferTargetBps > 10_000 || d.initialNav == 0
                || d.holdingFeeBps > MAX_HOLDING_FEE_BPS
        ) {
            revert InvalidParams();
        }
        if (d.alpha > 0 && d.k == 0) revert InvalidParams();
        defaults = d;
        emit DefaultsSet(d);
    }

    function _validate(MotifParams calldata p) internal view {
        if (bytes(p.name).length == 0) revert EmptyName();
        if (!_validSymbol(bytes(p.symbol))) revert InvalidSymbol();
        bytes32 h = keccak256(bytes(p.symbol));
        if (symbolBlocked[h]) revert SymbolBlocked(p.symbol);
        if (symbolTaken[h]) revert SymbolTaken(p.symbol);
        if (p.motifClass != 0) revert UnsupportedClass(p.motifClass);
        if (p.dividendMode != 0) revert UnsupportedDividendMode(p.dividendMode);

        uint256 n = p.assets.length;
        if (n < MIN_COMPONENTS || n > MAX_COMPONENTS) revert ComponentCount(n);
        if (p.weightsBps.length != n) revert LengthMismatch();
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            address a = p.assets[i];
            if (!registry.isActive(a)) revert AssetNotActive(a);
            for (uint256 j; j < i; ++j) {
                if (p.assets[j] == a) revert DuplicateAsset(a);
            }
            if (p.weightsBps[i] == 0) revert ZeroWeight();
            sum += p.weightsBps[i];
        }
        if (sum != 10_000) revert WeightsSum(sum);
    }

    /// 2–10 characters, A–Z and 0–9 only (so no case or Unicode look-alikes).
    function _validSymbol(bytes memory s) internal pure returns (bool) {
        if (s.length < MIN_SYMBOL_LENGTH || s.length > MAX_SYMBOL_LENGTH) return false;
        for (uint256 i; i < s.length; ++i) {
            bytes1 c = s[i];
            if (!((c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39))) return false;
        }
        return true;
    }
}
