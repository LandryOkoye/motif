// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ITransferPolicy} from "../interfaces/ITransferPolicy.sol";

/// @notice The motif coin. Deployed as an EIP-1167 clone; only its vault can mint or burn.
contract MotifToken is ERC20, Initializable {
    error OnlyVault();

    string private _name;
    string private _symbol;
    address public vault;
    ITransferPolicy public transferPolicy; // address(0) = Open class

    constructor() ERC20("", "") {
        _disableInitializers();
    }

    function initialize(
        string calldata name_,
        string calldata symbol_,
        address vault_,
        ITransferPolicy policy_
    ) external initializer {
        _name = name_;
        _symbol = symbol_;
        vault = vault_;
        transferPolicy = policy_;
    }

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != vault) revert OnlyVault();
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        if (msg.sender != vault) revert OnlyVault();
        _burn(from, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        // Burns skip the policy: no policy may block redemption (invariant 1).
        ITransferPolicy p = transferPolicy;
        if (address(p) != address(0) && to != address(0)) p.checkTransfer(address(this), from, to, value);
        super._update(from, to, value);
    }
}
