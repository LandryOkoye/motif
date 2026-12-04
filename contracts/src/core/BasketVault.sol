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
///
/// Cash redemption is queued (D3): `requestCashRedeem` escrows the tokens and locks the NAV per token, and
/// the keeper's `fillQueued` sells the redeemer's share of every stock for USDC once prices are fresh (the
/// market is open) and the sale stays in the oracle band. The locked NAV caps the payout: if prices fell in
/// between, the redeemer gets the value at fill time, so remaining holders never cover the difference. The
/// owner may cancel any time before the fill; in-kind redemption is always available.
///
/// Holding fee: an annual rate (`params.holdingFeeBps`) that streams out of every holding, in kind, so it
/// needs no oracle. Mint and redeem book it in `holdingFeeOwed` (storage only, to keep user gas low); sweep,
/// checkpoint and `accrueHoldingFee` pay the booked fee to the FeeRouter. Booked and still-accruing fees are
/// excluded from every view, so quotes match what a transaction will see.
contract BasketVault is IBasketVault, Initializable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant USDC_TO_WAD = 1e12; // USDC has 6 decimals
    uint256 internal constant YEAR = 365 days;

    // SweepSkipped reasons
    uint8 internal constant SKIP_NOT_ACTIVE = 1;
    uint8 internal constant SKIP_STALE = 2;
    uint8 internal constant SKIP_FLOAT_CAP = 3;
    uint8 internal constant SKIP_TRADE_FAILED = 4;

    struct CashRedemption {
        address owner;
        address receiver;
        uint256 tokens; // escrowed in the vault; 0 once filled or cancelled
        uint256 lockedNav; // NAV per token at request, WAD; caps the payout
    }

    struct Params {
        uint64 alpha; // premium cap, WAD (1e18 = price ≤ 2× NAV)
        uint128 k; // curve half-saturation supply, 18 decimals
        uint16 mintFeeBps;
        uint16 cashOutFeeBps;
        uint16 bufferTargetBps; // share of NAV kept as USDC after a sweep
        uint128 initialNav; // NAV per token at zero supply, WAD
        uint16 holdingFeeBps; // annual, taken in kind from every holding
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
    error NotKeeper();
    error NothingDeferred();
    error CannotHold();
    error SweepBandBreached();
    error NotQueueOwner();
    error NotQueued();
    error SaleOutOfBand(address asset);
    /// A mint would take the motif above its TVL cap; `roomUsdc` is what still fits (net of the mint fee).
    error MotifTvlCapReached(uint256 roomUsdc);
    /// A mint would take all motifs together above the global TVL cap.
    error GlobalTvlCapReached(uint256 roomUsdc);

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
    uint64 public lastSweep;
    uint64 public lastCheckpoint;
    uint64 public lastKeeperAction;
    /// When the holding fee was last booked; everything since is still accruing.
    uint64 public lastFeeAccrual;

    /// asset => receiver => amount owed from a redemption that couldn't be delivered
    mapping(address => mapping(address => uint256)) public deferred;
    /// asset => total owed (excluded from holdings)
    mapping(address => uint256) public totalDeferred;
    /// asset => holding fee booked but not yet paid to the FeeRouter (excluded from holdings)
    mapping(address => uint256) public holdingFeeOwed;

    /// Queued cash redemptions, filled first in, first out: ids in [queueHead, queueTail) are pending.
    mapping(uint256 => CashRedemption) internal _queue;
    uint256 public queueHead;
    uint256 public queueTail;

    /// USDC deposited into this motif net of redemptions (each removes its pro-rata share). Feeds the
    /// factory's global TVL cap.
    uint256 public netDepositsUsdc;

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
        lastKeeperAction = uint64(block.timestamp);
        lastFeeAccrual = uint64(block.timestamp);
    }

    // ---------------------------------------------------------------- modifiers

    modifier onlyGuardian() {
        if (!factory.isGuardian(msg.sender)) revert NotGuardian();
        _;
    }

    /// Automation forwarder only, unless no keeper job has succeeded for `keeperGracePeriod`.
    modifier onlyKeeper() {
        if (
            msg.sender != factory.keeperForwarder()
                && block.timestamp < uint256(lastKeeperAction) + factory.keeperGracePeriod()
        ) revert NotKeeper();
        _;
        lastKeeperAction = uint64(block.timestamp);
    }

    // ---------------------------------------------------------------- views

    function token() external view returns (address) {
        return address(_token);
    }

    function components() external view returns (address[] memory) {
        return _components;
    }

    /// @inheritdoc IBasketVault
    function holdings()
        external
        view
        returns (address[] memory assets, uint256[] memory amounts, uint16[] memory targetBps)
    {
        uint256 n = _components.length;
        assets = new address[](n + 1);
        amounts = new uint256[](n + 1);
        targetBps = new uint16[](n + 1);
        for (uint256 i; i < n; ++i) {
            assets[i] = _components[i];
            amounts[i] = _holdingOf(_components[i]);
            targetBps[i] = _targetBps[i];
        }
        assets[n] = address(usdc);
        amounts[n] = _holdingOf(address(usdc));
    }

    /// @inheritdoc IBasketVault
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

    /// @notice Exact in-kind amounts `tokens` would receive now, net of the cash-out fee.
    /// `fee` is the cash-out fee expressed in motif tokens (informational; it is taken in kind).
    function previewRedeem(uint256 tokens)
        external
        view
        returns (address[] memory assets, uint256[] memory amounts, uint256 fee)
    {
        uint256 supply = _token.totalSupply();
        uint256 n = _components.length;
        assets = new address[](n + 1);
        amounts = new uint256[](n + 1);
        for (uint256 i; i <= n; ++i) {
            address asset = i < n ? _components[i] : address(usdc);
            assets[i] = asset;
            if (supply == 0 || tokens > supply) continue;
            (uint256 net,) = _redeemSplit(_holdingOf(asset), tokens, supply);
            amounts[i] = net;
        }
        fee = Math.mulDiv(tokens, params.cashOutFeeBps, BPS, Math.Rounding.Ceil);
    }

    /// @inheritdoc IBasketVault
    function status()
        external
        view
        returns (uint64 lastSweepAt, uint64 lastCheckpointAt, uint256 bufferUsdc, bool isMintPaused)
    {
        return (lastSweep, lastCheckpoint, _holdingOf(address(usdc)), mintPaused);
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
        _bookHoldingFee();

        (uint256 value,, bool fresh) = totalValue();
        if (!fresh) revert StaleOracle();
        uint256 fee;
        uint256 price;
        (tokensOut, fee, price) = _quoteMint(usdcIn, value);
        if (tokensOut == 0 || tokensOut < minTokensOut) revert Slippage();
        _checkTvlCaps(value, usdcIn - fee);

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

    // ---------------------------------------------------------------- redeem (the floor)

    /// @inheritdoc IBasketVault
    /// @dev `minAmounts` is ordered like `holdings()`: components, then USDC.
    /// Never reads an oracle, never checks a pause flag. If one asset can't be delivered (issuer halt or
    /// the receiver failing the holder policy), that share is recorded in `deferred` for the receiver
    /// and every other asset still pays out.
    function redeemInKind(uint256 tokens, uint256[] calldata minAmounts, address receiver)
        external
        nonReentrant
    {
        if (tokens == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        uint256 n = _components.length;
        if (minAmounts.length != n + 1) revert LengthMismatch();
        _bookHoldingFee();

        uint256 supply = _token.totalSupply();
        address[] memory assets = new address[](n + 1);
        uint256[] memory amounts = new uint256[](n + 1);
        uint256[] memory fees = new uint256[](n + 1);
        for (uint256 i; i <= n; ++i) {
            address asset = i < n ? _components[i] : address(usdc);
            assets[i] = asset;
            (amounts[i], fees[i]) = _redeemSplit(_holdingOf(asset), tokens, supply);
            if (amounts[i] < minAmounts[i]) revert Slippage();
        }

        // Effects before interactions: the burn reverts if the caller holds fewer than `tokens`.
        _token.burn(msg.sender, tokens);
        _releaseDeposits(tokens, supply);

        for (uint256 i; i <= n; ++i) {
            if (amounts[i] > 0) _deliver(assets[i], receiver, amounts[i]);
            if (fees[i] > 0) _payFeeInKind(assets[i], fees[i], IFeeRouter.FeeKind.CashOut);
        }
        emit Redeemed(msg.sender, receiver, tokens, assets, amounts, fees, supply - tokens);
    }

    /// @notice Collect an in-kind share that couldn't be delivered at redemption time.
    function claimDeferred(address asset, address to) external nonReentrant {
        uint256 amount = deferred[asset][msg.sender];
        if (amount == 0) revert NothingDeferred();
        if (asset != address(usdc) && !_canHold(asset, to)) revert CannotHold();
        deferred[asset][msg.sender] = 0;
        totalDeferred[asset] -= amount;
        IERC20(asset).safeTransfer(to, amount);
        emit DeferredClaimed(msg.sender, asset, to, amount);
    }

    // ---------------------------------------------------------------- cash redemption (queued)

    /// @notice Queue a cash redemption of `tokens` for `receiver`. The tokens move into escrow (they stay in the
    /// supply until the fill) and the current NAV per token is locked as the most the fill will pay.
    function requestCashRedeem(uint256 tokens, address receiver) external nonReentrant returns (uint256 id) {
        if (tokens == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        _bookHoldingFee();
        (uint256 nav,,) = navPerToken();
        // Escrow without an approval: the vault is the token's only minter and burner.
        _token.burn(msg.sender, tokens);
        _token.mint(address(this), tokens);
        id = queueTail++;
        _queue[id] = CashRedemption(msg.sender, receiver, tokens, nav);
        emit RedemptionQueued(id, msg.sender, tokens, nav);
    }

    /// @notice Cancel a queued cash redemption and get the escrowed tokens back.
    function cancelCashRedeem(uint256 id) external nonReentrant {
        CashRedemption memory r = _queue[id];
        if (r.tokens == 0) revert NotQueued();
        if (msg.sender != r.owner) revert NotQueueOwner();
        delete _queue[id];
        _token.burn(address(this), r.tokens);
        _token.mint(r.owner, r.tokens);
        emit RedemptionCancelled(id);
    }

    function queuedRedemption(uint256 id) external view returns (CashRedemption memory) {
        return _queue[id];
    }

    /// @notice Pending cash redemptions (cancelled ones included until the keeper passes them).
    function queueLength() external view returns (uint256) {
        return queueTail - queueHead;
    }

    /// @notice The NAV per token a request now would lock, and the most USDC (6 decimals) its fill could pay.
    function previewCashRedeem(uint256 tokens) external view returns (uint256 lockedNav, uint256 maxUsdcOut) {
        (lockedNav,,) = navPerToken();
        maxUsdcOut = _cashCap(tokens, lockedNav);
    }

    // ---------------------------------------------------------------- automation

    /// @inheritdoc IBasketVault
    /// @dev Spends buffer USDC above the target on components, filling the largest weight deficits first
    /// (pro-rata to deficit). Each trade is bounded by the oracle band, the asset's per-sweep cap and its
    /// float cap. When a check fails the USDC stays in the buffer, which is still part of NAV.
    function sweep(uint256 maxUsdc) external nonReentrant onlyKeeper {
        lastSweep = uint64(block.timestamp);
        _payHoldingFee();
        (uint256 spendable, uint256[] memory deficits, uint256 deficitSum) = _sweepPlan(maxUsdc);
        if (spendable == 0 || deficitSum == 0) return;

        uint256 n = _components.length;
        for (uint256 i; i < n; ++i) {
            if (deficits[i] == 0) continue;
            uint256 alloc =
                Math.min(Math.mulDiv(spendable, deficits[i], deficitSum), deficits[i] / USDC_TO_WAD);
            if (alloc == 0) continue;
            // Each trade runs in its own call frame: if its post-trade checks fail, only that trade is
            // rolled back and the other components still buy.
            address asset = _components[i];
            try this.executeSweepTrade(asset, alloc) {}
            catch {
                emit SweepSkipped(asset, alloc, SKIP_TRADE_FAILED);
            }
        }
    }

    /// @inheritdoc IBasketVault
    function checkpoint() external nonReentrant onlyKeeper {
        lastCheckpoint = uint64(block.timestamp);
        _payHoldingFee();
        (uint256 value, uint64 asOf, bool fresh) = totalValue();
        uint256 supply = _token.totalSupply();
        emit NavCheckpoint(_navFrom(value, Math.Rounding.Floor), value, supply, fresh, asOf);
    }

    /// @inheritdoc IBasketVault
    /// @dev Fills up to `maxCount` requests in order. When one can't fill (stale prices, a sale outside the
    /// band, an issuer halt) it stops there, so later requests never jump the queue; the next call retries.
    function fillQueued(uint256 maxCount) external nonReentrant onlyKeeper {
        _payHoldingFee();
        uint256 head = queueHead;
        uint256 tail = queueTail;
        uint256 filled;
        while (head < tail && filled < maxCount) {
            if (_queue[head].tokens == 0) {
                ++head; // cancelled
                continue;
            }
            try this.executeFill(head) {
                ++head;
                ++filled;
            } catch {
                emit RedemptionFillSkipped(head);
                break;
            }
        }
        queueHead = head;
    }

    /// @notice One fill. Callable only by the vault itself, from `fillQueued`, so a failed fill rolls back alone.
    /// Sells the request's pro-rata share of every stock (net of the cash-out fee, taken in kind), adds its
    /// share of the USDC buffer, and pays the lower of that cash and the locked value. Any excess stays in the
    /// vault for the remaining holders.
    function executeFill(uint256 id) external {
        if (msg.sender != address(this)) revert NotKeeper();
        CashRedemption memory r = _queue[id];
        delete _queue[id];
        uint256 supply = _token.totalSupply();
        IERC20 u = usdc;
        uint256 n = _components.length;
        // Take every share before selling anything: the sales add USDC that isn't the redeemer's to share in.
        uint256[] memory nets = new uint256[](n + 1);
        uint256[] memory fees = new uint256[](n + 1);
        for (uint256 i; i <= n; ++i) {
            (nets[i], fees[i]) =
                _redeemSplit(_holdingOf(i < n ? _components[i] : address(u)), r.tokens, supply);
        }
        uint256 cash = nets[n];
        for (uint256 i; i <= n; ++i) {
            address asset = i < n ? _components[i] : address(u);
            if (fees[i] > 0) _payFeeInKind(asset, fees[i], IFeeRouter.FeeKind.CashOut);
            if (i < n && nets[i] > 0) cash += _sell(asset, nets[i]);
        }
        _token.burn(address(this), r.tokens);
        _releaseDeposits(r.tokens, supply);
        uint256 paid = Math.min(cash, _cashCap(r.tokens, r.lockedNav));
        if (paid > 0) u.safeTransfer(r.receiver, paid);
        emit RedemptionFilled(id, r.receiver, paid);
    }

    /// @notice One sweep trade. Callable only by the vault itself, from `sweep`.
    function executeSweepTrade(address asset, uint256 alloc) external {
        if (msg.sender != address(this)) revert NotKeeper();
        _buyComponent(asset, alloc);
    }

    /// @notice Most USDC (gross, including the mint fee) one mint can take now under the TVL caps;
    /// type(uint256).max when no cap applies.
    function maxMintUsdc() external view returns (uint256) {
        uint256 room = type(uint256).max;
        uint256 motifCap = factory.motifTvlCapUsdc();
        if (motifCap > 0) {
            (uint256 value,,) = totalValue();
            uint256 tvl = value / USDC_TO_WAD;
            room = motifCap > tvl ? motifCap - tvl : 0;
        }
        uint256 globalCap = factory.globalTvlCapUsdc();
        if (globalCap > 0) {
            uint256 total = factory.totalNetDepositsUsdc();
            room = Math.min(room, globalCap > total ? globalCap - total : 0);
        }
        if (room == type(uint256).max) return room;
        return Math.mulDiv(room, BPS + params.mintFeeBps, BPS);
    }

    /// @notice USDC `sweep` would spend now (0 if prices are stale or no component is under target).
    /// MotifUpkeep compares it with its minimum so rounding dust doesn't trigger an upkeep every block.
    function sweepableUsdc() external view returns (uint256) {
        (uint256 spendable,, uint256 deficitSum) = _sweepPlan(type(uint256).max);
        return deficitSum > 0 ? spendable : 0;
    }

    /// @notice Pay the holding fee accrued so far to the FeeRouter. Anyone may call it; sweep and checkpoint
    /// do it anyway.
    function accrueHoldingFee() external nonReentrant {
        _payHoldingFee();
    }

    /// @notice Holding fee not yet paid to the FeeRouter, booked or still accruing, per holding (ordered
    /// like `holdings()`).
    function pendingHoldingFee() external view returns (address[] memory assets, uint256[] memory amounts) {
        uint256 n = _components.length;
        uint256 f = _pendingFeeFraction();
        assets = new address[](n + 1);
        amounts = new uint256[](n + 1);
        for (uint256 i; i <= n; ++i) {
            assets[i] = i < n ? _components[i] : address(usdc);
            amounts[i] = holdingFeeOwed[assets[i]] + Math.mulDiv(_heldBeforeFee(assets[i]), f, WAD);
        }
    }

    // ---------------------------------------------------------------- guardian

    /// @notice Pause or resume minting. There is deliberately no way to pause redemption.
    function setMintPaused(bool paused) external onlyGuardian {
        mintPaused = paused;
        emit Paused(paused);
    }

    // ---------------------------------------------------------------- internals

    /// Mint-side TVL caps: the motif's value at oracle prices, and all motifs' net deposits, may not pass their
    /// caps. Records the deposit with the factory.
    function _checkTvlCaps(uint256 value, uint256 netUsdc) internal {
        uint256 motifCap = factory.motifTvlCapUsdc();
        if (motifCap > 0) {
            uint256 tvl = value / USDC_TO_WAD;
            if (tvl + netUsdc > motifCap) revert MotifTvlCapReached(motifCap > tvl ? motifCap - tvl : 0);
        }
        uint256 globalCap = factory.globalTvlCapUsdc();
        if (globalCap > 0) {
            uint256 total = factory.totalNetDepositsUsdc();
            if (total + netUsdc > globalCap) {
                revert GlobalTvlCapReached(globalCap > total ? globalCap - total : 0);
            }
        }
        netDepositsUsdc += netUsdc;
        factory.recordNetDeposits(int256(netUsdc));
    }

    /// A redemption of `tokens` out of `supply` releases its pro-rata share of net deposits. Never reverts: the
    /// report to the factory is best-effort, so caps can't block redemption.
    function _releaseDeposits(uint256 tokens, uint256 supply) internal {
        uint256 released = Math.mulDiv(netDepositsUsdc, tokens, supply);
        if (released == 0) return;
        netDepositsUsdc -= released;
        try factory.recordNetDeposits(-int256(released)) {} catch {}
    }

    /// Most USDC a cash redemption of `tokens` locked at `nav` may pay: their value at `nav`, minus the
    /// cash-out fee, rounded down.
    function _cashCap(uint256 tokens, uint256 nav) internal view returns (uint256) {
        uint256 value = Math.mulDiv(tokens, nav, WAD) / USDC_TO_WAD;
        return value - Math.mulDiv(value, params.cashOutFeeBps, BPS, Math.Rounding.Ceil);
    }

    /// Sells `amount` of `asset` for USDC through its adapter, within the oracle band; returns the USDC received.
    /// Reverts (rolling back the fill) on a stale price or a sale outside the band.
    function _sell(address asset, uint256 amount) internal returns (uint256 received) {
        IAssetRegistry.AssetConfig memory c = registry.config(asset);
        IIssuerAdapter adapter = IIssuerAdapter(c.adapter);
        (uint256 value,, bool fresh) = adapter.valueOf(asset, amount);
        if (!fresh) revert StaleOracle();
        uint256 minUsdc = Math.mulDiv(value / USDC_TO_WAD, BPS - c.bandBps, BPS, Math.Rounding.Ceil);
        IERC20 u = usdc;
        uint256 before = u.balanceOf(address(this));
        IERC20(asset).forceApprove(address(adapter), amount);
        adapter.sell(asset, amount, minUsdc, address(this));
        IERC20(asset).forceApprove(address(adapter), 0);
        // Don't trust the adapter's return value: check what actually arrived.
        received = u.balanceOf(address(this)) - before;
        if (received < minUsdc) revert SaleOutOfBand(asset);
    }

    /// What holders own of `asset`: the balance, minus shares owed to past redeemers, minus the holding fee
    /// booked or accrued and not yet paid.
    function _holdingOf(address asset) internal view returns (uint256) {
        uint256 held = _heldBeforeFee(asset);
        return held - Math.mulDiv(held, _pendingFeeFraction(), WAD);
    }

    function _heldBeforeFee(address asset) internal view returns (uint256) {
        return IERC20(asset).balanceOf(address(this)) - totalDeferred[asset] - holdingFeeOwed[asset];
    }

    /// Share of every holding (WAD) the holding fee has claimed since it was last booked.
    function _pendingFeeFraction() internal view returns (uint256) {
        uint256 elapsed = block.timestamp - lastFeeAccrual;
        if (elapsed == 0 || params.holdingFeeBps == 0) return 0;
        return Math.min(Math.mulDiv(uint256(params.holdingFeeBps) * elapsed, WAD, BPS * YEAR), WAD);
    }

    /// Books the holding fee accrued since the last booking, from every holding. Storage only: no transfers.
    /// Rounds down, so dust stays with holders.
    function _bookHoldingFee() internal {
        uint256 f = _pendingFeeFraction();
        lastFeeAccrual = uint64(block.timestamp);
        if (f == 0) return;
        uint256 n = _components.length;
        for (uint256 i; i <= n; ++i) {
            address asset = i < n ? _components[i] : address(usdc);
            uint256 fee = Math.mulDiv(_heldBeforeFee(asset), f, WAD);
            if (fee > 0) holdingFeeOwed[asset] += fee;
        }
    }

    /// Books the fee, then sends everything booked to the FeeRouter. An asset that can't move (issuer halt)
    /// stays booked and is paid on a later call.
    function _payHoldingFee() internal {
        _bookHoldingFee();
        uint256 n = _components.length;
        for (uint256 i; i <= n; ++i) {
            address asset = i < n ? _components[i] : address(usdc);
            uint256 owed = holdingFeeOwed[asset];
            if (owed == 0) continue;
            holdingFeeOwed[asset] = 0;
            if (!_payFeeInKind(asset, owed, IFeeRouter.FeeKind.Holding)) holdingFeeOwed[asset] = owed;
        }
    }

    function _adapter(address asset) internal view returns (IIssuerAdapter) {
        return IIssuerAdapter(registry.config(asset).adapter);
    }

    function _canHold(address asset, address account) internal view returns (bool) {
        address adapter = registry.config(asset).adapter;
        if (adapter == address(0)) return false;
        try IIssuerAdapter(adapter).canHold(asset, account) returns (bool ok) {
            return ok;
        } catch {
            return false;
        }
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

    /// Pro-rata share of `holding` for `tokens` out of `supply`, rounded down, then the fee rounded up.
    function _redeemSplit(uint256 holding, uint256 tokens, uint256 supply)
        internal
        view
        returns (uint256 net, uint256 fee)
    {
        uint256 gross = Math.mulDiv(holding, tokens, supply);
        fee = Math.mulDiv(gross, params.cashOutFeeBps, BPS, Math.Rounding.Ceil);
        net = gross - fee;
    }

    function _deliver(address asset, address to, uint256 amount) internal {
        bool ok = (asset == address(usdc) || _canHold(asset, to)) && IERC20(asset).trySafeTransfer(to, amount);
        if (!ok) {
            deferred[asset][to] += amount;
            totalDeferred[asset] += amount;
            emit InKindDeferred(to, asset, amount);
        }
    }

    /// Sends a fee to the FeeRouter; false if the asset can't move (issuer halt). An unpaid cash-out fee
    /// stays in the vault, which only benefits remaining holders.
    function _payFeeInKind(address asset, uint256 amount, IFeeRouter.FeeKind kind) internal returns (bool) {
        if (!IERC20(asset).trySafeTransfer(address(feeRouter), amount)) return false;
        feeRouter.accrue(asset, creator, amount, kind);
        emit FeeAccrued(asset, amount, uint8(kind));
        return true;
    }

    function _sweepPlan(uint256 maxUsdc)
        internal
        view
        returns (uint256 spendable, uint256[] memory deficits, uint256 deficitSum)
    {
        uint256 n = _components.length;
        deficits = new uint256[](n);
        uint256 buffer = _holdingOf(address(usdc));
        if (buffer == 0) return (0, deficits, 0);

        // Value each component; a stale price makes that component's deficit 0 (it is skipped).
        uint256[] memory values = new uint256[](n);
        uint256 total = buffer * USDC_TO_WAD;
        for (uint256 i; i < n; ++i) {
            address asset = _components[i];
            uint256 amount = _holdingOf(asset);
            if (amount == 0) continue;
            (uint256 v,, bool f) = _adapter(asset).valueOf(asset, amount);
            if (!f) return (0, deficits, 0); // can't size trades without fresh prices
            values[i] = v;
            total += v;
        }

        uint256 targetBuffer = Math.mulDiv(total, params.bufferTargetBps, BPS) / USDC_TO_WAD;
        if (buffer <= targetBuffer) return (0, deficits, 0);
        spendable = Math.min(buffer - targetBuffer, maxUsdc);

        uint256 investable = total - targetBuffer * USDC_TO_WAD;
        for (uint256 i; i < n; ++i) {
            if (!registry.isActive(_components[i])) continue;
            uint256 want = Math.mulDiv(investable, _targetBps[i], BPS);
            if (want > values[i]) {
                deficits[i] = want - values[i];
                deficitSum += deficits[i];
            }
        }
    }

    function _buyComponent(address asset, uint256 alloc) internal {
        IAssetRegistry.AssetConfig memory c = registry.config(asset);
        if (c.status != IAssetRegistry.Status.Active) {
            emit SweepSkipped(asset, alloc, SKIP_NOT_ACTIVE);
            return;
        }
        if (c.perSweepCapUsdc > 0 && alloc > c.perSweepCapUsdc) alloc = c.perSweepCapUsdc;

        IIssuerAdapter adapter = IIssuerAdapter(c.adapter);
        (uint256 expected, bool fresh) = adapter.quoteBuy(asset, alloc);
        if (!fresh || expected == 0) {
            emit SweepSkipped(asset, alloc, SKIP_STALE);
            return;
        }

        // Float cap: the vault may hold at most floatCapBps of the asset's total supply.
        uint256 held = _holdingOf(asset);
        uint256 cap = Math.mulDiv(IERC20(asset).totalSupply(), c.floatCapBps, BPS);
        uint256 room = cap > held ? cap - held : 0;
        // Size against the room minus a band-sized margin, so a fill better than the oracle still fits.
        uint256 target = Math.mulDiv(room, BPS - c.bandBps, BPS);
        if (expected > target) {
            if (target == 0) {
                emit SweepSkipped(asset, alloc, SKIP_FLOAT_CAP);
                return;
            }
            alloc = Math.mulDiv(alloc, target, expected);
            expected = target;
            if (alloc == 0) {
                emit SweepSkipped(asset, alloc, SKIP_FLOAT_CAP);
                return;
            }
        }
        uint256 minOut = Math.mulDiv(expected, BPS - c.bandBps, BPS, Math.Rounding.Ceil);

        IERC20 u = usdc;
        uint256 usdcBefore = u.balanceOf(address(this));
        uint256 assetBefore = IERC20(asset).balanceOf(address(this));
        u.forceApprove(address(adapter), alloc);
        try adapter.buy(asset, alloc, minOut, address(this)) {}
        catch {
            u.forceApprove(address(adapter), 0);
            emit SweepSkipped(asset, alloc, SKIP_TRADE_FAILED);
            return;
        }
        u.forceApprove(address(adapter), 0);

        // Don't trust the adapter's return values: check what actually moved.
        uint256 spent = usdcBefore - u.balanceOf(address(this));
        uint256 received = IERC20(asset).balanceOf(address(this)) - assetBefore;
        if (spent > alloc || received < minOut || held + received > cap) revert SweepBandBreached();

        (uint256 nav,,) = navPerToken();
        emit Swept(asset, spent, received, nav);
    }
}
