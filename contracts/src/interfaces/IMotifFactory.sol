// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IMotifFactory {
    struct MotifParams {
        string name;
        string symbol; // 2–10 chars, A–Z and 0–9 only
        string story;
        string theme;
        address[] assets; // 2–10 assets, each Active in the AssetRegistry, no duplicates
        uint16[] weightsBps; // each > 0, summing to 10_000
        uint8 motifClass; // 0 = Open (only class in v1)
        uint8 dividendMode; // 0 = reinvest (only mode in v1)
    }

    event MotifCreated(
        address indexed vault,
        address indexed token,
        address indexed creator,
        uint256 index,
        string name,
        string symbol,
        string story,
        string theme,
        address[] assets,
        uint16[] weightsBps,
        uint8 motifClass,
        uint8 dividendMode
    );

    function createMotif(MotifParams calldata p) external returns (address token, address vault);
    function motifCount() external view returns (uint256);
    function motifs(uint256 offset, uint256 limit) external view returns (address[] memory vaults);
    function isMotifVault(address vault) external view returns (bool);

    // protocol-wide settings vaults read
    function keeperForwarder() external view returns (address);
    function keeperGracePeriod() external view returns (uint64);
    function isGuardian(address account) external view returns (bool);

    // TVL caps (USDC, 6 decimals; 0 = no cap)
    /// Most a single motif may hold, valued at oracle prices.
    function motifTvlCapUsdc() external view returns (uint256);
    /// Most net deposits all motifs together may hold.
    function globalTvlCapUsdc() external view returns (uint256);
    /// Net USDC deposited across all motifs: mints add, redemptions remove their pro-rata share.
    function totalNetDepositsUsdc() external view returns (uint256);
    /// Vaults report changes to their net deposits.
    function recordNetDeposits(int256 delta) external;
}
