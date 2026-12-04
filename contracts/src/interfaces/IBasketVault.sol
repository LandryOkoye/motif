// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Seam v0 vault ABI. See docs/seams.md.
interface IBasketVault {
    event Minted(
        address indexed payer,
        address indexed receiver,
        uint256 usdcIn,
        uint256 fee,
        uint256 tokensOut,
        uint256 pricePerToken,
        uint256 navPerToken,
        uint256 supplyAfter
    );
    event Redeemed(
        address indexed owner,
        address indexed receiver,
        uint256 tokens,
        address[] assets,
        uint256[] amounts,
        uint256[] fees,
        uint256 supplyAfter
    );
    /// @notice A redeemer's share of `asset` couldn't be delivered (issuer halt or holder policy); it is held for them.
    event InKindDeferred(address indexed receiver, address indexed asset, uint256 amount);
    event DeferredClaimed(address indexed receiver, address indexed asset, address to, uint256 amount);
    event Swept(address indexed asset, uint256 usdcIn, uint256 amountOut, uint256 navPerToken);
    event SweepSkipped(address indexed asset, uint256 usdcAmount, uint8 reason);
    event NavCheckpoint(uint256 navPerToken, uint256 totalValue, uint256 supply, bool fresh, uint64 asOf);
    event FeeAccrued(address indexed token, uint256 amount, uint8 kind);
    event Paused(bool mintPaused);
    event RedemptionQueued(uint256 indexed id, address indexed owner, uint256 tokens, uint256 lockedNav);
    event RedemptionFilled(uint256 indexed id, address indexed receiver, uint256 usdcOut);
    event RedemptionCancelled(uint256 indexed id);
    /// @notice The request at the head of the queue couldn't fill now (stale prices, sale out of band); it stays.
    event RedemptionFillSkipped(uint256 indexed id);

    function token() external view returns (address);
    function creator() external view returns (address);

    function previewMint(uint256 usdcIn)
        external
        view
        returns (uint256 tokensOut, uint256 fee, uint256 pricePerToken);
    function mint(uint256 usdcIn, uint256 minTokensOut, address receiver) external returns (uint256 tokensOut);
    function previewRedeem(uint256 tokens)
        external
        view
        returns (address[] memory assets, uint256[] memory amounts, uint256 fee);
    function redeemInKind(uint256 tokens, uint256[] calldata minAmounts, address receiver) external;
    function navPerToken() external view returns (uint256 nav, uint64 asOf, bool fresh);
    function holdings()
        external
        view
        returns (address[] memory assets, uint256[] memory amounts, uint16[] memory targetBps);
    function status()
        external
        view
        returns (uint64 lastSweepAt, uint64 lastCheckpointAt, uint256 bufferUsdc, bool isMintPaused);

    function requestCashRedeem(uint256 tokens, address receiver) external returns (uint256 id);
    function cancelCashRedeem(uint256 id) external;
    function previewCashRedeem(uint256 tokens) external view returns (uint256 lockedNav, uint256 maxUsdcOut);
    function queueLength() external view returns (uint256);

    function sweep(uint256 maxUsdc) external;
    function checkpoint() external;
    function fillQueued(uint256 maxCount) external;
}
