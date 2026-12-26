// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Ownable2Step
/// @notice Ownership with a two-step transfer to prevent accidental loss of control.
/// @dev The current owner proposes a new owner via `transferOwnership`; the candidate
///      must then call `acceptOwnership`. A second `transferOwnership` cancels the
///      pending proposal. Single-owner, no renounce (the vault always needs an operator).
abstract contract Ownable2Step {
    address private _owner;
    address private _pendingOwner;

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor() {
        _owner = msg.sender;
        emit OwnershipTransferred(address(0), _owner);
    }

    /// @notice The current owner.
    function owner() public view returns (address) {
        return _owner;
    }

    /// @notice The pending owner, if a transfer is in progress.
    function pendingOwner() public view returns (address) {
        return _pendingOwner;
    }

    modifier onlyOwner() {
        require(msg.sender == _owner, "Ownable: caller is not the owner");
        _;
    }

    /// @notice Starts a two-step ownership transfer to `newOwner`.
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "Ownable: zero address");
        emit OwnershipTransferStarted(_owner, newOwner);
        _pendingOwner = newOwner;
    }

    /// @notice Completes a pending ownership transfer. Only callable by the candidate.
    function acceptOwnership() external {
        require(msg.sender == _pendingOwner, "Ownable: caller is not the pending owner");
        emit OwnershipTransferred(_owner, _pendingOwner);
        _owner = _pendingOwner;
        _pendingOwner = address(0);
    }
}
