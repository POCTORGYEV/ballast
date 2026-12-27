// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BallastVault} from "../src/BallastVault.sol";
import {Math} from "../src/utils/Math.sol";
import {MockAsset} from "./mocks/MockAsset.sol";
import {ReentrantAsset} from "./mocks/ReentrantAsset.sol";

/// @title BallastVaultTest
/// @notice Unit + fuzz test suite for the hardened ERC-4626 vault.
contract BallastVaultTest is Test {
    MockAsset internal asset;
    BallastVault internal vault;

    // Note: the test contract itself is the vault owner (it deploys it in setUp).
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 constant MIN_DEPOSIT = 1_000e18;

    // Local event declarations for expectEmit (must match the vault's signatures).
    event Deposit(address indexed sender, address indexed owner_, uint256 assets, uint256 shares);
    event Withdraw(address indexed sender, address indexed receiver, uint256 assets, uint256 shares);
    event RewardsClaimed(address indexed account, uint256 amount);
    event Transfer(address indexed from, address indexed to, uint256 value);

    function setUp() public {
        asset = new MockAsset("Mock DAI", "mDAI");
        vault = new BallastVault(asset, "Ballast Share", "shMOCK");

        asset.mint(alice, 10_000e18);
        asset.mint(bob, 10_000e18);
    }

    function _approveAndDeposit(address user, uint256 amount) internal {
        vm.prank(user);
        asset.approve(address(vault), amount);
        vm.prank(user);
        vault.deposit(amount, user);
    }

    // ------------------------------------------------------------------
    // Constructor & metadata
    // ------------------------------------------------------------------

    function test_Constructor_Defaults() public view {
        assertEq(vault.minInitialDeposit(), MIN_DEPOSIT);
        assertEq(vault.rewardRate(), 0);
        assertGt(vault.lastUpdateTime(), 0);
        assertEq(vault.decimals(), 18);
        assertEq(vault.name(), "Ballast Share");
        assertEq(vault.symbol(), "shMOCK");
        assertEq(address(vault.asset()), address(asset));
    }

    function test_Constructor_ZeroAsset_Reverts() public {
        vm.expectRevert(bytes("Vault: zero asset"));
        new BallastVault(MockAsset(address(0)), "X", "x");
    }

    // ------------------------------------------------------------------
    // Empty-vault conversions (1:1) & preview consistency
    // ------------------------------------------------------------------

    function test_EmptyVault_Conversions_AreOneToOne() public view {
        assertEq(vault.convertToShares(5e18), 5e18);
        assertEq(vault.convertToAssets(7e18), 7e18);
        assertEq(vault.previewDeposit(5e18), 5e18);
        assertEq(vault.previewMint(7e18), 7e18);
        assertEq(vault.previewWithdraw(5e18), 5e18);
        assertEq(vault.previewRedeem(7e18), 7e18);
    }

    // ------------------------------------------------------------------
    // First-deposit gate (first-depositor attack mitigation)
    // ------------------------------------------------------------------

    function test_FirstDeposit_BelowMinimum_Reverts() public {
        vm.prank(alice);
        asset.approve(address(vault), MIN_DEPOSIT - 1);
        vm.expectRevert(bytes("Vault: below minimum initial deposit"));
        vm.prank(alice);
        vault.deposit(MIN_DEPOSIT - 1, alice);
    }

    function test_FirstDeposit_AtMinimum_MintsOneToOne() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        assertEq(vault.balanceOf(alice), MIN_DEPOSIT);
        assertEq(vault.totalSupply(), MIN_DEPOSIT);
        assertEq(asset.balanceOf(address(vault)), MIN_DEPOSIT);
    }

    function test_Mint_BelowMinimum_Reverts() public {
        vm.prank(bob);
        asset.approve(address(vault), 1);
        vm.expectRevert(bytes("Vault: below minimum initial deposit"));
        vm.prank(bob);
        vault.mint(1, bob);
    }

    // ------------------------------------------------------------------
    // Second depositor & unsolicited donations
    // ------------------------------------------------------------------

    function test_SecondDepositor_RatesReflectDonation() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);

        // Unsolicited donation accretes to existing shareholders.
        asset.mint(address(vault), 100e18);
        assertEq(vault.totalAssets(), 1_100e18);

        uint256 bobShares = vault.previewDeposit(1_000e18);
        // floor(assets * supply / totalAssets) with the donation in place:
        assertEq(bobShares, (1_000e18 * MIN_DEPOSIT) / 1_100e18);

        _approveAndDeposit(bob, 1_000e18);
        assertEq(vault.balanceOf(bob), bobShares);
    }

    // ------------------------------------------------------------------
    // Withdraw / redeem math & events
    // ------------------------------------------------------------------

    function test_Deposit_EmitsEvent() public {
        // Approve first so the Approval event does not interfere with expectEmit.
        vm.prank(alice);
        asset.approve(address(vault), MIN_DEPOSIT);

        vm.expectEmit(true, true, false, true, address(vault));
        emit Deposit(alice, alice, MIN_DEPOSIT, MIN_DEPOSIT);
        vm.prank(alice);
        vault.deposit(MIN_DEPOSIT, alice);
    }

    function test_Withdraw_PaysOutAndBurns() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        uint256 before = asset.balanceOf(alice);

        vm.expectEmit(true, true, false, true, address(vault));
        emit Withdraw(alice, alice, 400e18, 400e18);
        vm.prank(alice);
        vault.withdraw(400e18, alice);

        assertEq(asset.balanceOf(alice), before + 400e18);
        assertEq(vault.balanceOf(alice), MIN_DEPOSIT - 400e18);
    }

    function test_Redeem_AllShares_ReturnsFullAmount() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        uint256 before = asset.balanceOf(alice);

        vm.prank(alice);
        vault.redeem(MIN_DEPOSIT, alice);

        assertEq(asset.balanceOf(alice), before + MIN_DEPOSIT);
        assertEq(vault.totalSupply(), 0);
    }

    // ------------------------------------------------------------------
    // Dust guards (EIP-4626: nonzero return for nonzero input)
    // ------------------------------------------------------------------

    function test_Deposit_RoundingToZeroShares_Reverts() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        asset.mint(address(vault), 1e30); // make the rate extremely favorable

        vm.prank(bob);
        asset.approve(address(vault), 1);
        vm.expectRevert(bytes("Vault: deposit amount too small"));
        vm.prank(bob);
        vault.deposit(1, bob);
    }

    function test_Withdraw_RoundingToZeroShares_Reverts() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        asset.mint(address(vault), 1e30);

        vm.expectRevert(bytes("Vault: withdraw amount too small"));
        vault.withdraw(1, alice);
    }

    // ------------------------------------------------------------------
    // Rewards (Compound-style cumulative accounting)
    // ------------------------------------------------------------------

    function test_Rewards_SoleHolder_ClaimsAll() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        asset.mint(address(vault), 10_000e18); // operator funds the reward pool
        vault.setRewardRate(1e18); // 1 token per second (test contract is the owner)

        skip(3_600);
        assertEq(vault.pendingRewards(alice), 3_600e18);

        uint256 before = asset.balanceOf(alice);
        vm.expectEmit(true, false, false, true, address(vault));
        emit RewardsClaimed(alice, 3_600e18);
        vm.prank(alice);
        vault.claimRewards();

        assertEq(asset.balanceOf(alice), before + 3_600e18);
        assertEq(vault.pendingRewards(alice), 0);
    }

    function test_Rewards_DoubleClaim_Reverts() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        vault.setRewardRate(1e18);
        skip(100);

        vm.prank(alice);
        vault.claimRewards();

        vm.expectRevert(bytes("Vault: no rewards to claim"));
        vm.prank(alice);
        vault.claimRewards();
    }

    function test_Rewards_ProportionalSplit() public {
        _approveAndDeposit(alice, MIN_DEPOSIT); // 1000e18 (ratio 1:2)
        _approveAndDeposit(bob, 2_000e18);      // 2000e18

        vault.setRewardRate(3e18); // 3 tokens per second (owner: test contract)
        skip(100);                 // total emissions = 300e18

        assertEq(vault.pendingRewards(alice), 100e18);
        assertEq(vault.pendingRewards(bob), 200e18);
    }

    function test_Rewards_SettleOnRedeem_StillClaimable() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        vault.setRewardRate(1e18);
        skip(50); // 50e18 accrued but unsettled

        uint256 before = asset.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(MIN_DEPOSIT / 2, alice); // redeem half; unsettled rewards settle to claimable

        assertEq(vault.pendingRewards(alice), 50e18); // now stored in the claimable bucket

        vm.prank(alice);
        vault.claimRewards();

        assertEq(asset.balanceOf(alice) - before, MIN_DEPOSIT / 2 + 50e18);
    }

    // ------------------------------------------------------------------
    // Audit-fix regressions (expert review findings C-1, H-1, L-2)
    // ------------------------------------------------------------------

    /// @dev C-1: a recipient of transferred shares must not inherit the emission
    ///      history of those shares, and bouncing shares between accounts must
    ///      never allow re-claiming the same emissions.
    function test_Rewards_TransferSettlesBothSides_NoDoubleClaim() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);

        // Operator funds emissions, then starts them at 2 tokens/sec.
        asset.mint(address(this), 10_000e18);
        asset.approve(address(vault), 10_000e18);
        vault.fundRewards(10_000e18);
        vault.setRewardRate(2e18);

        skip(3_600); // window 1: alice (sole holder) accrues 7_200e18
        assertEq(vault.pendingRewards(alice), 7_200e18);

        // Bob receives half of the shares AFTER emissions have accrued.
        vm.prank(alice);
        vault.transfer(bob, MIN_DEPOSIT / 2);

        // The transfer settles both sides: bob starts from a clean snapshot and
        // must NOT be credited with alice's pre-transfer emission history...
        assertEq(vault.pendingRewards(bob), 0);
        // ...while alice keeps exactly what she earned while holding the shares.
        assertEq(vault.rewards(alice), 7_200e18);

        // Bounce the same shares back and forth across two more emission windows:
        // total claims must never exceed what was actually emitted (no re-claim).
        skip(3_600); // window 2: split 50/50 -> alice +3_600e18, bob +3_600e18
        vm.prank(bob);
        vault.transfer(alice, MIN_DEPOSIT / 2);
        skip(3_600); // window 3: alice holds everything again -> +7_200e18 live

        assertEq(vault.pendingRewards(alice), 10_800e18 + 7_200e18);
        assertEq(vault.rewards(bob), 3_600e18);

        // Hard invariant: claimable across all accounts <= total emissions.
        uint256 totalEmitted = 2e18 * (3 * 3_600);
        assertLe(vault.pendingRewards(alice) + vault.rewards(bob), totalEmitted);
    }

    /// @dev M-1: changing the emission rate mid-stream applies the old rate to the
    ///      elapsed window and the new rate only from now on — no retroactive
    ///      re-pricing in either direction (increase or decrease).
    function test_Rewards_RateChange_MidStream_NoRetroactiveRepricing() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);

        asset.mint(address(this), 10_000e18);
        asset.approve(address(vault), 10_000e18);
        vault.fundRewards(10_000e18);

        vault.setRewardRate(2e18); // window A at 2 tokens/sec
        skip(3_600);              // alice accrues exactly 7_200e18

        vault.setRewardRate(4e18); // double the rate mid-stream (owner)
        skip(3_600);               // window B at the new rate: +14_400e18

        assertEq(vault.pendingRewards(alice), 7_200e18 + 14_400e18);

        vault.setRewardRate(1e18); // halve it again — earlier windows keep their value
        skip(3_600);               // window C at the reduced rate: +3_600e18

        assertEq(vault.pendingRewards(alice), 7_200e18 + 14_400e18 + 3_600e18);
    }

    /// @dev H-1: funding the reward reserve must not inflate the share price —
    ///      funded assets are set aside for claims and excluded from totalAssets(),
    ///      so they cannot be distributed twice (once as rewards, once via rate).
    function test_RewardFunding_DoesNotInflateSharePrice() public {
        _approveAndDeposit(alice, MIN_DEPOSIT); // first deposit at 1:1

        asset.mint(address(this), 5_000e18);
        asset.approve(address(vault), 5_000e18);
        vault.fundRewards(5_000e18);

        assertEq(vault.rewardReserve(), 5_000e18);
        // The reserve is excluded: alice's shares are still worth exactly MIN_DEPOSIT.
        assertEq(vault.totalAssets(), MIN_DEPOSIT);
        assertEq(vault.convertToAssets(MIN_DEPOSIT), MIN_DEPOSIT);

        // A second depositor gets a fair 1:1 rate — not diluted by the funding.
        _approveAndDeposit(bob, 2_000e18);
        assertEq(vault.balanceOf(bob), 2_000e18);
    }

    /// @dev L-2: the emergency stop must freeze the share-token surface as well,
    ///      otherwise paused users could still move (and settle) shares.
    function test_Pause_BlocksShareTransfers() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        vm.prank(alice);
        vault.transfer(bob, 100e18);

        vm.prank(alice);
        vault.approve(bob, 100e18); // allowance setup is not gated by pause

        vault.pause();

        vm.expectRevert(bytes("Pausable: paused"));
        vm.prank(alice);
        vault.transfer(bob, 100e18);

        vm.expectRevert(bytes("Pausable: paused"));
        vm.prank(bob);
        vault.transferFrom(alice, bob, 100e18);

        vault.unpause();
        vm.prank(alice);
        vault.transfer(bob, 100e18); // works again after resume
        assertEq(vault.balanceOf(bob), 200e18);
    }

    function test_Rewards_RateCap() public {
        uint256 maxRate = BallastVault(address(vault)).MAX_REWARD_RATE();

        vault.setRewardRate(maxRate); // exactly at the cap: ok (owner: test contract)
        assertEq(vault.rewardRate(), maxRate);

        vm.expectRevert(bytes("Vault: reward rate too high"));
        vault.setRewardRate(maxRate + 1);
    }

    function test_Rewards_OnlyOwner() public {
        vm.expectRevert(bytes("Ownable: caller is not the owner"));
        vm.prank(alice);
        vault.setRewardRate(1e18); // alice is not the owner
    }

    // ------------------------------------------------------------------
    // Pause semantics
    // ------------------------------------------------------------------

    function test_Pause_BlocksUserOps_AllowsOwnerParams() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);

        vault.pause(); // owner (test contract) pauses
        assertTrue(vault.paused());

        vm.expectRevert(bytes("Pausable: paused"));
        vault.deposit(1e18, alice);

        vm.expectRevert(bytes("Pausable: paused"));
        vault.withdraw(1e18, alice);

        // Owner operations remain available while paused.
        vault.setRewardRate(1e18);
        vault.unpause();
        assertFalse(vault.paused());

        _approveAndDeposit(bob, 1_000e18); // works again after unpause
    }

    // ------------------------------------------------------------------
    // Two-step ownership
    // ------------------------------------------------------------------

    function test_Ownership_TwoStep() public {
        address newOwner = makeAddr("newOwner");

        vault.transferOwnership(newOwner); // owner (test contract) proposes
        assertEq(vault.pendingOwner(), newOwner);
        assertEq(vault.owner(), address(this));

        vm.prank(newOwner);
        vault.acceptOwnership();

        assertEq(vault.owner(), newOwner);
        assertEq(vault.pendingOwner(), address(0));
    }

    function test_Ownership_AcceptByWrongCaller_Reverts() public {
        vault.transferOwnership(makeAddr("newOwner"));
        vm.expectRevert(bytes("Ownable: caller is not the pending owner"));
        vault.acceptOwnership(); // wrong caller (test contract)
    }

    function test_Ownership_TransferByNonOwner_Reverts() public {
        vm.expectRevert(bytes("Ownable: caller is not the owner"));
        vm.prank(alice);
        vault.transferOwnership(alice);
    }

    // ------------------------------------------------------------------
    // Share-token ERC-20 surface
    // ------------------------------------------------------------------

    function test_ShareToken_Transfer() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);

        vm.expectEmit(true, true, false, true, address(vault));
        emit Transfer(alice, bob, 100e18);
        vm.prank(alice);
        vault.transfer(bob, 100e18);

        assertEq(vault.balanceOf(bob), 100e18);
        assertEq(vault.balanceOf(alice), MIN_DEPOSIT - 100e18);
    }

    function test_ShareToken_TransferZeroRecipient_Reverts() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        vm.expectRevert(bytes("Vault: zero recipient"));
        vm.prank(alice);
        vault.transfer(address(0), 1e18);
    }

    function test_ShareToken_TransferInsufficient_Reverts() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);
        vm.expectRevert(bytes("Vault: insufficient balance"));
        vm.prank(bob);
        vault.transfer(alice, 1e18);
    }

    function test_ShareToken_AllowanceFlow() public {
        _approveAndDeposit(alice, MIN_DEPOSIT);

        // alice authorizes the spender (test contract) to move 300e18 shares.
        vm.prank(alice);
        vault.approve(address(this), 300e18);
        assertEq(vault.allowance(alice, address(this)), 300e18);

        // Spender moves the full allowance in one go (decrease-then-transfer).
        vault.transferFrom(alice, bob, 300e18);
        assertEq(vault.balanceOf(bob), 300e18);
        assertEq(vault.allowance(alice, address(this)), 0);

        // Exceeding the (now zero) allowance reverts.
        vm.expectRevert(bytes("Vault: allowance exceeded"));
        vault.transferFrom(alice, bob, 1);
    }

    // ------------------------------------------------------------------
    // Reentrancy (malicious asset re-entering mid-transfer)
    // ------------------------------------------------------------------

    function test_Reentrancy_GuardHolds() public {
        ReentrantAsset evil = new ReentrantAsset("Evil", "EVIL");
        BallastVault v2 = new BallastVault(evil, "Ballast Share", "shEVIL");

        address attacker = makeAddr("attacker");
        evil.mint(attacker, 10_000e18);
        evil.setVault(v2);

        vm.startPrank(attacker);
        evil.approve(address(v2), type(uint256).max);
        v2.deposit(1_000e18, attacker); // first deposit at the minimum
        vm.stopPrank();

        uint256 supplyBefore = v2.totalSupply();
        uint256 balBefore = evil.balanceOf(attacker);

        evil.setAttacking(true);
        vm.startPrank(attacker);
        v2.withdraw(100e18, attacker); // re-entrancy attempts fire inside the asset (caught by the mock)
        vm.stopPrank();

        // No double-mint / no state corruption: exactly one withdrawal applied.
        assertEq(v2.totalSupply(), supplyBefore - 100e18);
        assertEq(evil.balanceOf(attacker), balBefore + 100e18);
    }

    // ------------------------------------------------------------------
    // Fuzz
    // ------------------------------------------------------------------

    function testFuzz_MulDiv_SmallOperands(uint256 x, uint256 y, uint256 d) public {
        x = bound(x, 0, type(uint128).max);
        y = bound(y, 0, type(uint128).max);
        d = bound(d, 1, type(uint128).max);

        // Product fits in uint256, so the naive reference is exact.
        assertEq(Math.mulDiv(x, y, d), (x * y) / d);
    }

    function testFuzz_Previews_MatchConversions(uint256 assets, uint256 shares) public view {
        assertEq(vault.previewDeposit(assets), vault.convertToShares(assets));
        assertEq(vault.previewMint(shares), vault.convertToAssets(shares));
        assertEq(vault.previewWithdraw(assets), vault.convertToShares(assets));
        assertEq(vault.previewRedeem(shares), vault.convertToAssets(shares));
    }

    function testFuzz_DepositThenRedeem_SoleDepositorGetsAllBack(uint256 amount) public {
        amount = bound(amount, MIN_DEPOSIT, 10_000e18);
        _approveAndDeposit(alice, amount);

        uint256 before = asset.balanceOf(alice);
        // Capture the share amount BEFORE pranking: argument evaluation would
        // otherwise consume the prank on the balanceOf view call.
        uint256 shares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(shares, alice);
        assertEq(asset.balanceOf(alice) - before, amount); // 1:1 for a sole depositor
    }
}
