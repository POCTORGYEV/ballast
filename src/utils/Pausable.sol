// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Pausable
/// @notice Emergency stop for user-facing operations, controlled by the owner.
abstract contract Pausable {
    bool private _paused;

    event Paused(address account);
    event Unpaused(address account);

    modifier whenNotPaused() {
        require(!_paused, "Pausable: paused");
        _;
    }

    /// @notice The current pause state.
    function paused() public view returns (bool) {
        return _paused;
    }

    /// @dev Emits a Paused event.
    function _pause() internal {
        _paused = true;
        emit Paused(msg.sender);
    }

    /// @dev Emits an Unpaused event.
    function _unpause() internal {
        _paused = false;
        emit Unpaused(msg.sender);
    }
}
