// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IFeeRouter} from "../interfaces/IFeeRouter.sol";

/// @notice Holds fees per recipient (creator, protocol); recipients pull with `claim`.
/// Fees arrive in whatever token they were taken in: USDC for mint and launch fees, stocks for in-kind fees.
contract FeeRouter is IFeeRouter, AccessControl {
    using SafeERC20 for IERC20;

    bytes32 public constant PARAM_ROLE = keccak256("PARAM_ROLE");
    bytes32 public constant SOURCE_ROLE = keccak256("SOURCE_ROLE"); // vaults and the factory
    bytes32 public constant SOURCE_ADMIN_ROLE = keccak256("SOURCE_ADMIN_ROLE"); // the factory

    error Unbacked(address token, uint256 needed, uint256 available);
    error InvalidBps();

    event TreasurySet(address treasury);
    event CreatorShareSet(FeeKind kind, uint16 bps);

    address public treasury;
    mapping(FeeKind => uint16) public creatorShareBps;
    mapping(address => mapping(address => uint256)) public claimable;
    mapping(address => uint256) public accounted; // per token: sum of unclaimed credits

    constructor(address admin, address treasury_) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(PARAM_ROLE, admin);
        _setRoleAdmin(SOURCE_ROLE, SOURCE_ADMIN_ROLE);
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /// @notice Lets `factory` accrue launch fees and grant SOURCE_ROLE to the vaults it deploys.
    function registerFactory(address factory) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _grantRole(SOURCE_ADMIN_ROLE, factory);
        _grantRole(SOURCE_ROLE, factory);
    }

    function setTreasury(address t) external onlyRole(PARAM_ROLE) {
        treasury = t;
        emit TreasurySet(t);
    }

    function setCreatorShare(FeeKind kind, uint16 bps) external onlyRole(PARAM_ROLE) {
        if (bps > 10_000) revert InvalidBps();
        creatorShareBps[kind] = bps;
        emit CreatorShareSet(kind, bps);
    }

    /// @inheritdoc IFeeRouter
    function accrue(address token, address creator, uint256 amount, FeeKind kind)
        external
        onlyRole(SOURCE_ROLE)
    {
        if (amount == 0) return;
        uint256 newAccounted = accounted[token] + amount;
        uint256 bal = IERC20(token).balanceOf(address(this));
        if (newAccounted > bal) revert Unbacked(token, newAccounted, bal);
        accounted[token] = newAccounted;

        uint256 toCreator = creator == address(0) ? 0 : amount * creatorShareBps[kind] / 10_000;
        uint256 toProtocol = amount - toCreator;
        if (toCreator > 0) {
            claimable[creator][token] += toCreator;
            emit FeeAccrued(msg.sender, token, creator, toCreator, kind);
        }
        if (toProtocol > 0) {
            claimable[treasury][token] += toProtocol;
            emit FeeAccrued(msg.sender, token, treasury, toProtocol, kind);
        }
    }

    /// @inheritdoc IFeeRouter
    function claim(address token) external returns (uint256) {
        return claimTo(token, msg.sender);
    }

    /// @notice Claim to another address, e.g. when the recipient can't hold an in-kind stock fee.
    function claimTo(address token, address to) public returns (uint256 amount) {
        amount = claimable[msg.sender][token];
        if (amount == 0) return 0;
        claimable[msg.sender][token] = 0;
        accounted[token] -= amount;
        IERC20(token).safeTransfer(to, amount);
        emit Claimed(msg.sender, token, amount);
    }
}
