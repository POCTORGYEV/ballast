// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ReentrancyGuard
/// @notice Classic nonReentrant guard (single level) for functions that perform
///        external calls after mutating state.
abstract contract ReentrancyGuard {
    uint256 private constant _STATUS_IDLE = 1;
    uint256 private constant _STATUS_ENTERED = 2;

    uint256 private _status = _STATUS_IDLE;

    modifier nonReentrant() {
        require(_status == _STATUS_IDLE, "ReentrancyGuard: reentrant call");
        _status = _STATUS_ENTERED;
        /// @solidity memory-safe-next-line
        _;
        _status = _STATUS_IDLE;
    }
}
