// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Mimics a Coinbase B20 tokenized stock closely enough to build against (see docs/coinbase-probe.md):
/// - 8 decimals, like every Coinbase stock token
/// - a multiplier (dividends and splits; ERC-8056 UI balance = raw × multiplier / 1e18). Informational only:
///   Coinbase's feeds already price one raw token including the multiplier, so valuation never applies it
/// - a holder policy, switchable between allowlist and blocklist
/// Admin functions are open: this is a local/test mock only.
contract MockB20Stock is ERC20 {
    enum PolicyMode {
        Blocklist,
        Allowlist
    }

    event MultiplierUpdated(uint256 multiplier);
    event PolicyModeSet(PolicyMode mode);
    event Listed(address indexed account, bool listed);

    uint256 public multiplier = 1e18;
    PolicyMode public policyMode = PolicyMode.Blocklist;
    /// allowlist mode: true = may hold. blocklist mode: true = may not hold.
    mapping(address => bool) public listed;

    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function decimals() public pure override returns (uint8) {
        return 8;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setMultiplier(uint256 m) external {
        multiplier = m;
        emit MultiplierUpdated(m);
    }

    function setPolicyMode(PolicyMode m) external {
        policyMode = m;
        emit PolicyModeSet(m);
    }

    function setListed(address account, bool on) external {
        listed[account] = on;
        emit Listed(account, on);
    }

    function canHold(address account) public view returns (bool) {
        return policyMode == PolicyMode.Allowlist ? listed[account] : !listed[account];
    }
}
