// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IERC20
/// @notice Minimal ERC-20 interface (non-standard return values tolerated by SafeERC20).
interface IERC20 {
    function totalSupply() external view returns (uint256);

    function balanceOf(address account) external view returns (uint256);

    function transfer(address to, uint256 value) external returns (bool);

    function allowance(address owner, address spender) external view returns (uint256);

    function approve(address spender, uint256 value) external returns (bool);

    function transferFrom(address from, address to, uint256 value) external returns (bool);

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
}

/// @title SafeERC20
/// @notice Wraps ERC-20 calls with low-level `call` and validates return data.
/// @dev Tolerates non-standard tokens that omit the boolean return value, while
///      still rejecting tokens that explicitly return `false`.
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        _call(token, abi.encodeCall(IERC20.transfer, (to, value)));
    }

    function safeTransferFrom(IERC20 token, address from, address to, uint256 value) internal {
        _call(token, abi.encodeCall(IERC20.transferFrom, (from, to, value)));
    }

    function safeApprove(IERC20 token, address spender, uint256 value) internal {
        _call(token, abi.encodeCall(IERC20.approve, (spender, value)));
    }

    /// @dev Executes the call and checks the return data: either empty (non-standard
    ///      token) or a single `true` boolean. Reverts on failure or bad encoding.
    function _call(IERC20 token, bytes memory data) private {
        (bool ok, bytes memory ret) = address(token).call(data);
        require(ok, "SafeERC20: low-level call failed");
        if (ret.length == 32) {
            require(abi.decode(ret, (bool)), "SafeERC20: operation returned false");
        } else if (ret.length != 0) {
            revert("SafeERC20: unexpected return data length");
        }
    }
}
