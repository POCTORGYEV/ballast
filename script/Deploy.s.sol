// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {BallastVault} from "../src/BallastVault.sol";
import {IERC20} from "../src/utils/SafeERC20.sol";

/// @title Deploy
/// @notice Deploys BallastVault against a chosen ERC-20 asset.
/// @dev Usage:
///   ASSET=0xYourAssetToken... forge script script/Deploy.s.sol:Deploy \
///     --broadcast --rpc-url <url> --private-key <key>
contract Deploy is Script {
    function run() external returns (BallastVault vault) {
        address asset = vm.envAddress("ASSET");

        vm.startBroadcast();
        vault = new BallastVault(IERC20(asset), "Ballast Share", "shBALLAST");
        vm.stopBroadcast();

        console.log("BallastVault:", address(vault));
        console.log("Asset:       ", asset);
    }
}
