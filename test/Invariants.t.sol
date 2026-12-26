// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BallastVault} from "../src/BallastVault.sol";
import {MockAsset} from "./mocks/MockAsset.sol";

/// @title VaultHarness
/// @notice Action surface for the invariant fuzzer.
/// @dev State is initialized in the constructor (the canonical Foundry harness
///      pattern); `deployer` captures the caller so owner-only calls can be pranked.
contract VaultHarness is Test {
    MockAsset public asset;
    BallastVault public vault;
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");

    /// @dev The contract that constructed this harness (becomes the vault owner).
    address public deployer;

    constructor() {
        deployer = msg.sender;

        asset = new MockAsset("Mock DAI", "mDAI");
        vault = new BallastVault(asset, "Ballast Share", "shMOCK");
        asset.mint(alice, 10_000e18);
        asset.mint(bob, 10_000e18);

        // Pre-approve so fuzzed deposits never fail on allowance.
        vm.prank(alice);
        asset.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        asset.approve(address(vault), type(uint256).max);
    }

    function depositAsAlice(uint256 amount) public {
        amount = bound(amount, 0, 10_000e18);
        vm.prank(alice);
        vault.deposit(amount, alice);
    }

    function depositAsBob(uint256 amount) public {
        amount = bound(amount, 0, 10_000e18);
        vm.prank(bob);
        vault.deposit(amount, bob);
    }

    function withdrawAsAlice(uint256 assets) public {
        assets = bound(assets, 0, 10_000e18);
        vm.prank(alice);
        vault.withdraw(assets, alice);
    }

    function redeemAsBob(uint256 shares) public {
        shares = bound(shares, 0, 10_000e18);
        vm.prank(bob);
        vault.redeem(shares, bob);
    }

    /// @dev Transfers are routed only between the two tracked holders so that
    ///      `balanceOf(alice) + balanceOf(bob) == totalSupply` stays invariant.
    function transferShares(uint256 which, uint256 amount) public {
        address to = which % 2 == 0 ? alice : bob;
        amount = bound(amount, 0, 10_000e18);
        vm.prank(alice);
        vault.transfer(to, amount);
    }

    /// @dev Unsolicited donation: accretes to existing shareholders.
    function donate(uint256 amount) public {
        asset.mint(address(vault), bound(amount, 0, 1e36));
    }

    function setRewardRate(uint256 rate) public {
        // The deployer constructed the harness and is therefore the vault owner.
        // Bound to the vault's MAX_REWARD_RATE (1e30) to avoid revert noise.
        vm.prank(deployer);
        vault.setRewardRate(bound(rate, 0, 1e30));
    }

    function warpAndClaim() public {
        skip(100);
        vm.prank(alice);
        try vault.claimRewards() {} catch {}
    }
}

/// @title InvariantTest
/// @notice State invariants that must hold after any sequence of actions.
contract InvariantTest is Test {
    VaultHarness internal h;

    function setUp() public {
        h = new VaultHarness(); // constructor performs all initialization
        targetContract(address(h));
    }

    /// Shares are minted with floor rounding against vault assets, so the total
    /// supply can never exceed the underlying asset balance (no over-minting).
    function invariant_TotalSupply_BoundedByTotalAssets() public {
        assertLe(h.vault().totalSupply(), h.vault().totalAssets());
    }

    /// Sum of what each tracked holder can redeem must not exceed vault assets
    /// (floor is subadditive: sum of floors <= floor of the sum).
    function invariant_Redeemable_Sum_BoundedByVaultAssets() public {
        if (h.vault().totalSupply() == 0) return;
        uint256 aliceRedeemable = h.vault().convertToAssets(h.vault().balanceOf(h.alice()));
        uint256 bobRedeemable = h.vault().convertToAssets(h.vault().balanceOf(h.bob()));
        assertLe(aliceRedeemable + bobRedeemable, h.vault().totalAssets());
    }

    /// Share accounting must be drift-free: holder balances always sum to supply.
    function invariant_HolderBalances_SumToTotalSupply() public {
        assertEq(h.vault().balanceOf(h.alice()) + h.vault().balanceOf(h.bob()), h.vault().totalSupply());
    }
}
