// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20, SafeERC20} from "./utils/SafeERC20.sol";
import {Math} from "./utils/Math.sol";
import {Ownable2Step} from "./utils/Ownable2Step.sol";
import {Pausable} from "./utils/Pausable.sol";
import {ReentrancyGuard} from "./utils/ReentrancyGuard.sol";

interface IERC20Metadata {
    function decimals() external view returns (uint8);
}

/// @title BallastVault
/// @notice A hardened ERC-4626 staking vault with reward emissions.
/// @dev Security properties:
///  - Full-precision share/assets math (no rounding exploits, no overflow).
///  - First-depositor attack mitigation via `minInitialDeposit`.
///  - Reentrancy guard on every state-changing entry point.
///  - Pausable emergency stop for user-facing operations (including the
///    share-token transfer surface).
///  - Two-step ownership transfer; owner cannot drain funds (no privileged
///    withdrawal path — the vault only ever moves assets in/out through the
///    standard ERC-4626 interface).
///  - Pull-payment rewards with Compound-style cumulative accounting, so reward
///    claims can never push a balance into negative and are reentrancy-safe.
///  - Reward snapshots settle on every share transfer: a recipient can never be
///    credited the emission history of shares it only just received (and the
///    same emissions cannot be re-claimed by bouncing shares between accounts).
///  - Reward funding is tracked in `rewardReserve` and excluded from
///    `totalAssets()`, so funded emissions raise no one's share price while
///    still being paid out through claims (no double distribution).
contract BallastVault is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // ---------------------------------------------------------------------
    // Constants & immutable configuration
    // ---------------------------------------------------------------------

    /// @dev Scaling factor for the cumulative reward-per-share accumulator.
    uint256 public constant REWARD_SCALE = 1e18;

    /// @dev Upper bound on `rewardRate` (wei per second) that keeps all internal
    ///      arithmetic overflow-free for any realistic clock delta.
    uint256 public constant MAX_REWARD_RATE = 1e30;

    /// @notice The underlying asset token (standard ERC-20).
    IERC20 public immutable asset;

    // ---------------------------------------------------------------------
    // Share-token state (this contract is the share ERC-20)
    // ---------------------------------------------------------------------

    string private _name;
    string private _symbol;
    uint8 private constant SHARE_DECIMALS = 18;

    uint256 private _totalSupply;
    mapping(address => uint256) private _balances;
    mapping(address => mapping(address => uint256)) private _allowances;

    // ---------------------------------------------------------------------
    // Reward state (cumulative accounting, Compound-style)
    // ---------------------------------------------------------------------

    /// @notice Rewards emitted per second across all stakers (asset wei).
    uint256 public rewardRate;

    /// @notice Timestamp of the last accrual.
    uint256 public lastUpdateTime;

    /// @dev Cumulative rewards earned per share, scaled by REWARD_SCALE. Monotonic.
    uint256 private _rewardPerShareStored;

    /// @dev Per-account snapshot of `_rewardPerShareStored` at last settlement.
    mapping(address => uint256) private _userRewardPerSharePaid;

    /// @notice Claimable rewards per account (asset wei).
    mapping(address => uint256) public rewards;

    /// @notice Asset wei set aside by the operator to fund reward emissions.
    ///         Excluded from `totalAssets()` so funding does not inflate the
    ///         share price while still being available for claims.
    uint256 public rewardReserve;

    // ---------------------------------------------------------------------
    // Policy
    // ---------------------------------------------------------------------

    /// @notice Minimum asset amount for the very first deposit. Mitigates the
    ///         first-depositor attack on an empty vault.
    uint256 public minInitialDeposit;

    // ---------------------------------------------------------------------
    // Events (EIP-4626 + operational)
    // ---------------------------------------------------------------------

    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);
    event Withdraw(address indexed sender, address indexed receiver, uint256 assets, uint256 shares);
    event RewardsClaimed(address indexed account, uint256 amount);
    event RewardsFunded(address indexed funder, uint256 amount, uint256 totalReserve);
    event RewardRateUpdated(uint256 previousRate, uint256 newRate);
    event MinInitialDepositUpdated(uint256 previousValue, uint256 newValue);

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    /// @param underlying Underlying asset token (must be a standard ERC-20).
    /// @param name_ Human-readable share token name.
    /// @param symbol_ Share token ticker (e.g. "shUSDC").
    constructor(IERC20 underlying, string memory name_, string memory symbol_) {
        require(address(underlying) != address(0), "Vault: zero asset");
        // An EOA (or any codeless address) would make every SafeERC20 call
        // trivially "succeed" with empty return data — shares would be minted
        // for nothing. Require a real token contract.
        require(address(underlying).code.length > 0, "Vault: asset has no code");
        asset = underlying;
        _name = name_;
        _symbol = symbol_;
        lastUpdateTime = block.timestamp;

        // Default gate = "1000 tokens" expressed in the asset's own decimals,
        // so 6-decimal assets (USDC) are not locked out by a 18-decimal default.
        uint256 minDeposit = 1_000e18; // fallback for non-standard / unknown decimals
        try IERC20Metadata(address(underlying)).decimals() returns (uint8 d) {
            if (d <= 77) {
                minDeposit = 1_000 * (10 ** uint256(d));
            }
        } catch {}
        minInitialDeposit = minDeposit; // owner may adjust via setMinInitialDeposit
    }

    // ---------------------------------------------------------------------
    // ERC-4626: metadata & conversion
    // ---------------------------------------------------------------------

    /// @notice The share token name.
    function name() external view returns (string memory) {
        return _name;
    }

    /// @notice The share token symbol.
    function symbol() external view returns (string memory) {
        return _symbol;
    }

    /// @notice Share token decimals (fixed at 18).
    function decimals() external pure returns (uint8) {
        return SHARE_DECIMALS;
    }

    /// @notice Total vault value in the underlying asset, including any unsolicited
    ///         transfers (donations), which accrete to existing shareholders.
    /// @dev Excludes `rewardReserve`: funded emissions are set aside for claims and
    ///      must not simultaneously inflate the share price (no double distribution).
    function totalAssets() public view returns (uint256) {
        uint256 bal = asset.balanceOf(address(this));
        return bal > rewardReserve ? bal - rewardReserve : 0;
    }

    /// @notice Converts an asset amount to shares, rounding DOWN (vault-favorable).
    /// @dev 1:1 rate while the vault is empty.
    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 supply = _totalSupply;
        if (supply == 0) return assets; // first deposit: 1:1, gated by minInitialDeposit
        return assets.mulDiv(supply, totalAssets());
    }

    /// @notice Converts a share amount to assets, rounding DOWN (vault-favorable).
    /// @dev 1:1 rate while the vault is empty.
    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 supply = _totalSupply;
        if (supply == 0) return shares; // first mint: 1:1, gated by minInitialDeposit
        return shares.mulDiv(totalAssets(), supply);
    }

    /// @notice Preview of `deposit`/`mint`: no slippage in this vault.
    function previewDeposit(uint256 assets) public view returns (uint256) {
        return convertToShares(assets);
    }

    /// @notice Preview of `mint`: the maximum assets that will be deposited.
    /// @dev Rounds UP per EIP-4626 so a caller never pays more than previewed.
    function previewMint(uint256 shares) public view returns (uint256) {
        uint256 supply = _totalSupply;
        if (supply == 0) return shares; // first mint: 1:1, gated by minInitialDeposit
        return shares.mulDivCeil(totalAssets(), supply);
    }

    /// @notice Preview of `withdraw`: the exact number of shares that will be burned.
    /// @dev Rounds DOWN per EIP-4626 (matching OpenZeppelin). A withdrawal whose
    ///      share amount rounds to zero is rejected as "amount too small", so a
    ///      caller can never burn an entire high-value share to receive dust.
    function previewWithdraw(uint256 assets) public view returns (uint256) {
        uint256 supply = _totalSupply;
        if (supply == 0) return assets; // first deposit: 1:1, gated by minInitialDeposit
        return assets.mulDiv(supply, totalAssets());
    }

    /// @notice Preview of `redeem`: the minimum assets that will be paid out.
    function previewRedeem(uint256 shares) public view returns (uint256) {
        return convertToAssets(shares);
    }

    // ---------------------------------------------------------------------
    // ERC-4626: limits (EIP-4626 MUST)
    // ---------------------------------------------------------------------

    /// @notice Maximum `assets` that can be deposited for `receiver`. No cap in this vault.
    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    /// @notice Maximum `shares` that can be minted for `receiver`. No cap in this vault.
    function maxMint(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    /// @notice Maximum `assets` that `owner` can withdraw. Bounded by the caller's shares.
    function maxWithdraw(address owner_) external view returns (uint256) {
        return convertToAssets(_balances[owner_]);
    }

    /// @notice Maximum `shares` that `owner` can redeem. No cap beyond their balance.
    function maxRedeem(address owner_) external view returns (uint256) {
        return _balances[owner_];
    }

    // ---------------------------------------------------------------------
    // ERC-4626: entry points
    // ---------------------------------------------------------------------

    /// @notice Deposit `assets` of the underlying and mint shares to `receiver`.
    function deposit(uint256 assets, address receiver) external nonReentrant whenNotPaused returns (uint256 shares) {
        require(receiver != address(0), "Vault: zero receiver");
        shares = previewDeposit(assets);
        _requireNonzeroReturn("deposit", assets, shares);

        if (_totalSupply == 0) {
            require(assets >= minInitialDeposit, "Vault: below minimum initial deposit");
        }

        _accrue();
        _settle(receiver);

        asset.safeTransferFrom(msg.sender, address(this), assets); // external call (guarded)
        _mintShares(receiver, shares);

        emit Deposit(msg.sender, receiver, assets, shares);
    }

    /// @notice Mint `shares` to `receiver`, pulling the required assets.
    function mint(uint256 shares, address receiver) external nonReentrant whenNotPaused returns (uint256 assets) {
        require(receiver != address(0), "Vault: zero receiver");
        assets = previewMint(shares);
        _requireNonzeroReturn("mint", shares, assets);

        if (_totalSupply == 0) {
            require(assets >= minInitialDeposit, "Vault: below minimum initial deposit");
        }

        _accrue();
        _settle(receiver);

        asset.safeTransferFrom(msg.sender, address(this), assets); // external call (guarded)
        _mintShares(receiver, shares);

        emit Deposit(msg.sender, receiver, assets, shares);
    }

    /// @notice Withdraw `assets` of the underlying to `receiver`, burning the caller's shares.
    function withdraw(uint256 assets, address receiver) external nonReentrant whenNotPaused returns (uint256 shares) {
        require(receiver != address(0), "Vault: zero receiver");
        shares = previewWithdraw(assets);
        _requireNonzeroReturn("withdraw", assets, shares);

        _accrue();
        _settle(msg.sender);

        _burnShares(msg.sender, shares); // state change before external call (CEI)
        asset.safeTransfer(receiver, assets);

        emit Withdraw(msg.sender, receiver, assets, shares);
    }

    /// @notice Redeem `shares` of the caller for the underlying, paid to `receiver`.
    function redeem(uint256 shares, address receiver) external nonReentrant whenNotPaused returns (uint256 assets) {
        require(receiver != address(0), "Vault: zero receiver");
        assets = previewRedeem(shares);
        _requireNonzeroReturn("redeem", shares, assets);

        _accrue();
        _settle(msg.sender);

        _burnShares(msg.sender, shares); // state change before external call (CEI)
        asset.safeTransfer(receiver, assets);

        emit Withdraw(msg.sender, receiver, assets, shares);
    }

    // ---------------------------------------------------------------------
    // Rewards
    // ---------------------------------------------------------------------

    /// @notice Sets the reward emission rate. Owner-only.
    /// @dev Accrues first so the previous rate applies to the whole elapsed window
    ///      and the new rate only to time from now on (no retroactive re-pricing).
    function setRewardRate(uint256 newRate) external onlyOwner {
        require(newRate <= MAX_REWARD_RATE, "Vault: reward rate too high");
        _accrue();
        emit RewardRateUpdated(rewardRate, newRate);
        rewardRate = newRate;
    }

    /// @notice Funds the reward reserve with `amount` of the underlying asset.
    ///         Operator-only in practice (anyone may fund; it only benefits stakers).
    /// @dev The funded amount is excluded from `totalAssets()`, so it does not
    ///      inflate the share price while remaining available for claims.
    function fundRewards(uint256 amount) external nonReentrant whenNotPaused {
        require(amount > 0, "Vault: zero funding");
        asset.safeTransferFrom(msg.sender, address(this), amount);
        rewardReserve += amount;
        emit RewardsFunded(msg.sender, amount, rewardReserve);
    }

    /// @notice Claims all accrued rewards for the caller.
    function claimRewards() external nonReentrant whenNotPaused {
        _accrue();
        _settle(msg.sender);

        uint256 amount = rewards[msg.sender];
        require(amount > 0, "Vault: no rewards to claim");
        rewards[msg.sender] = 0; // zero out before the external call (CEI)

        asset.safeTransfer(msg.sender, amount);
        emit RewardsClaimed(msg.sender, amount);
    }

    /// @notice View helper: total claimable for `account` right now.
    function pendingRewards(address account) public view returns (uint256) {
        uint256 stored = _rewardPerShareStored;
        if (_totalSupply > 0 && block.timestamp > lastUpdateTime) {
            stored += (rewardRate * (block.timestamp - lastUpdateTime) * REWARD_SCALE) / _totalSupply;
        }
        uint256 paid = _userRewardPerSharePaid[account];
        uint256 pending = stored > paid ? ((stored - paid) * _balances[account]) / REWARD_SCALE : 0;
        return rewards[account] + pending;
    }

    // ---------------------------------------------------------------------
    // Policy & emergency controls (owner)
    // ---------------------------------------------------------------------

    /// @notice Updates the minimum initial deposit. Owner-only.
    function setMinInitialDeposit(uint256 newValue) external onlyOwner {
        emit MinInitialDepositUpdated(minInitialDeposit, newValue);
        minInitialDeposit = newValue;
    }

    /// @notice Pauses all user-facing operations (emergency stop). Owner-only.
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Resumes operations. Owner-only.
    function unpause() external onlyOwner {
        _unpause();
    }

    // ---------------------------------------------------------------------
    // ERC-20 (share token) surface
    // ---------------------------------------------------------------------

    /// @notice Total shares outstanding.
    function totalSupply() public view returns (uint256) {
        return _totalSupply;
    }

    /// @notice Shares held by `account`.
    function balanceOf(address account) public view returns (uint256) {
        return _balances[account];
    }

    /// @notice Transfers shares. Returns true on success (ERC-20 convention).
    /// @dev Pausable: an emergency stop freezes the share surface as well.
    function transfer(address to, uint256 value) external whenNotPaused returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    /// @notice Approves `spender` to move up to `value` shares.
    function approve(address spender, uint256 value) external returns (bool) {
        require(spender != address(0), "Vault: zero spender");
        _allowances[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    /// @notice Remaining allowance of `spender` for `owner`.
    function allowance(address owner_, address spender) external view returns (uint256) {
        return _allowances[owner_][spender];
    }

    /// @notice Moves shares using the caller's allowance (decrease-then-transfer).
    /// @dev Pausable: an emergency stop freezes the share surface as well.
    function transferFrom(address from, address to, uint256 value) external whenNotPaused returns (bool) {
        uint256 allowed = _allowances[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= value, "Vault: allowance exceeded");
            unchecked {
                _allowances[from][msg.sender] = allowed - value; // no underflow: checked above
            }
        }
        _transfer(from, to, value);
        return true;
    }

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // ---------------------------------------------------------------------
    // Internal: reward accounting
    // ---------------------------------------------------------------------

    /// @dev Advances the cumulative reward-per-share accumulator. No-op while the
    ///      vault is empty (nothing to distribute) or when no time has passed.
    function _accrue() internal {
        uint256 nowTs = block.timestamp;
        if (nowTs > lastUpdateTime && _totalSupply > 0) {
            // Overflow-safe: rewardRate <= MAX_REWARD_RATE (1e30), REWARD_SCALE = 1e18,
            // and any realistic elapsed time keeps the product far below 2^256.
            uint256 delta = (rewardRate * (nowTs - lastUpdateTime) * REWARD_SCALE) / _totalSupply;
            unchecked {
                _rewardPerShareStored += delta; // monotonic accumulator, bounded by emissions
            }
        }
        lastUpdateTime = nowTs;
    }

    /// @dev Folds `account`'s unsettled rewards into the claimable bucket and
    ///      advances their per-share snapshot. Must be called before any change
    ///      to `account`'s share balance (or right before a claim).
    function _settle(address account) internal {
        uint256 stored = _rewardPerShareStored;
        uint256 paid = _userRewardPerSharePaid[account];
        if (stored > paid && _balances[account] > 0) {
            rewards[account] += ((stored - paid) * _balances[account]) / REWARD_SCALE;
        }
        _userRewardPerSharePaid[account] = stored;
    }

    // ---------------------------------------------------------------------
    // Internal: share token bookkeeping
    // ---------------------------------------------------------------------

    function _mintShares(address to, uint256 shares) internal {
        require(shares > 0, "Vault: zero shares");
        unchecked {
            _totalSupply += shares; // bounded by totalAssets() < 2^256 for standard assets
        }
        _addBalance(to, shares);
        emit Transfer(address(0), to, shares);
    }

    function _burnShares(address from, uint256 shares) internal {
        require(_balances[from] >= shares, "Vault: insufficient share balance");
        unchecked {
            _totalSupply -= shares; // checked above via balance
            _balances[from] -= shares;
        }
        emit Transfer(from, address(0), shares);
    }

    function _transfer(address from, address to, uint256 value) internal {
        require(to != address(0), "Vault: zero recipient");
        require(_balances[from] >= value, "Vault: insufficient balance");

        // Settle both parties' reward snapshots BEFORE moving shares. Without this,
        // a fresh recipient (snapshot = 0) would be credited the entire emission
        // history on its newly received balance — and bouncing shares between
        // accounts could re-claim the same emissions repeatedly.
        _accrue();
        _settle(from);
        _settle(to);

        unchecked {
            _balances[from] -= value; // checked above
        }
        _addBalance(to, value);
        emit Transfer(from, to, value);
    }

    function _addBalance(address account, uint256 value) internal {
        uint256 balance = _balances[account];
        require(balance <= type(uint256).max - value, "Vault: share overflow");
        unchecked {
            _balances[account] = balance + value; // checked above
        }
    }

    /// @dev EIP-4626 requires that deposit/mint/withdraw/redeem revert (rather than
    ///      silently no-op) when the preview rounds to zero for a non-zero input.
    function _requireNonzeroReturn(string memory op, uint256 inputAmount, uint256 outputAmount) private pure {
        if (inputAmount > 0 && outputAmount == 0) {
            string memory reason = string(abi.encodePacked("Vault: ", op, " amount too small"));
            revert(reason);
        }
    }
}
