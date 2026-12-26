// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockAsset} from "./MockAsset.sol";
import {BallastVault} from "../../src/BallastVault.sol";

/// @title ReentrantAsset
/// @notice A malicious ERC-20 that re-enters the vault during transfer/transferFrom,
///         used to prove the reentrancy guard keeps state consistent.
contract ReentrantAsset is MockAsset {
    BallastVault public vault;
    bool public attacking = false;

    constructor(string memory name_, string memory symbol_) MockAsset(name_, symbol_) {}

    function setVault(BallastVault v) external {
        vault = v;
    }

    /// @notice Enables/disables the re-entrancy attempt.
    function setAttacking(bool on) external {
        attacking = on;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (attacking && address(vault) != address(0)) {
            // Try to re-enter a state-changing vault call mid-transfer.
            try vault.claimRewards() {} catch {}
            try vault.withdraw(value, address(this)) {} catch {}
        }
        return super.transfer(to, value);
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (attacking && address(vault) != address(0)) {
            try vault.deposit(value, address(this)) {} catch {}
            try vault.claimRewards() {} catch {}
        }
        return super.transferFrom(from, to, value);
    }
}
