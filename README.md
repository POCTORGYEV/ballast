# BallastVault ⚓

**A hardened ERC-4626 staking vault with reward emissions.**

Solidity 0.8.26 · zero external dependencies · **39 Foundry tests green** (unit + fuzz + differential vectors + invariants over ~128k random actions) · Slither-analyzed in CI · expert-reviewed — every finding fixed and locked in with a named regression test.

BallastVault is a production-grade tokenized vault: deposit any standard ERC-20, receive transferable shares, optionally earn time-based reward emissions, and withdraw at any time with exact, overflow-safe math. Every primitive — the arithmetic library, SafeERC20, ownership, pausability, reentrancy guard — is implemented from scratch in this repository (no OpenZeppelin, no third-party code to audit or inherit).

## Security guarantees

What we promise, and how each promise is enforced:

| # | Guarantee | Enforced by | Verified by |
|---|-----------|-------------|-------------|
| 1 | **No account can ever claim more than it deposited plus rewards actually emitted** — not via rounding, reentrancy, transfers, or timing tricks | Full-precision math + checks-effects-interactions + invariant suite | `test/Invariants.t.sol` — 3 invariants × 256 random action sequences (~128k calls), all green |
| 2 | **Reward claims are exact and can never be re-claimed** — a recipient of transferred shares inherits no one else's emission history; bouncing shares between accounts yields nothing extra | Compound-style cumulative accounting with both parties' snapshots settled inside every share transfer (finding C-1) | `test_Rewards_TransferSettlesBothSides_NoDoubleClaim` + invariant fuzzing |
| 3 | **Funding rewards never dilutes existing holders** — funded emissions are set aside for claims and excluded from the share price, so they cannot be distributed twice (finding H-1) | `rewardReserve` tracked separately; `totalAssets()` excludes it; dedicated `fundRewards()` entry point | `test_RewardFunding_DoesNotInflateSharePrice` |
| 4 | **Rate changes never re-price the past** — the old rate applies to the elapsed window, the new rate only from now on, in both directions (finding M-1) | `setRewardRate()` settles the elapsed window at the old rate before switching | `test_Rewards_RateChange_MidStream_NoRetroactiveRepricing` |
| 5 | **No rounding exploit in either direction** — conversions are exact for 256-bit operands; dust always accretes to existing holders, never minted or paid out of thin air | `Math.mulDiv` / `Math.mulDivCeil`: base-2¹²⁸ digit expansion + binary long division with an *exact* ceiling-overflow guard; EIP-4626 rounding conventions (floor for deposit/withdraw/redeem, ceil for mint) | 109+53 differential vectors against exact Python big integers (incl. the exactly-2²⁵⁶ boundary and overflow cases that must revert), `testFuzz_Previews_MatchConversions`, dust-guard tests |
| 6 | **First-depositor attack blocked** — an empty vault cannot be seeded with a dust deposit to set an unfavorable share rate | `minInitialDeposit` gate (decimals-aware: 1000 tokens in the asset's own units) + floor rounding of minted shares | `test_FirstDeposit_*`, `test_Mint_BelowMinimum_Reverts` |
| 7 | **Reentrancy-safe** — malicious ERC-20 callbacks cannot drain or corrupt state mid-operation | `nonReentrant` on every state-changing entry point; CEI ordering in reward claims and transfers | `test_Reentrancy_GuardHolds` against a reentering asset mock that attempts to drain mid-call |
| 8 | **The owner cannot drain the vault** — no privileged withdrawal path exists; assets only ever move through the standard ERC-4626 interface | Design: owner can set parameters and pause, nothing else touches balances | `test_Ownership_TwoStep` + code review of the single asset-movement surface (`SafeERC20`) |
| 9 | **The emergency stop actually stops** — pausing freezes deposits, withdrawals, claims *and* the share-token transfer surface (finding L-2) | `whenNotPaused` on all user-facing entry points including `transfer`/`transferFrom` | `test_Pause_BlocksUserOps_AllowsOwnerParams`, `test_Pause_BlocksShareTransfers` |
| 10 | **Zero third-party code** — no upstream dependency can introduce a vulnerability or a silent upgrade | Every utility implemented and tested in-repo (`src/utils/`) | Full test suite + Slither over the entire `src/` tree |

## Audit trail (December 2026)

The vault went through an independent expert review. Findings, fixes, and the regression tests that now make each fix permanent:

| Finding | What was wrong | Fix | Regression test |
|---------|----------------|-----|-----------------|
| **C-1** (reward accounting) | A fresh recipient of transferred shares could be credited with the emission history those shares had already generated — and bouncing shares between accounts could re-claim the same emissions repeatedly | `_transfer` now settles both parties' reward snapshots (`_accrue` + `_settle(from)` + `_settle(to)`) *before* moving balances | `test_Rewards_TransferSettlesBothSides_NoDoubleClaim` |
| **H-1** (funding flow) | Funding rewards into the vault balance inflated `totalAssets()`, so emissions were effectively distributed twice — once as claims, once via a higher share price for new depositors | New `rewardReserve` state + `fundRewards()` entry point; reserve excluded from `totalAssets()` | `test_RewardFunding_DoesNotInflateSharePrice` |
| **M-1** (rate changes) | Changing the emission rate mid-stream risked retroactive re-pricing of already-accrued windows | `setRewardRate()` settles the elapsed window at the old rate first; new rate applies only forward | `test_Rewards_RateChange_MidStream_NoRetroactiveRepricing` |
| **M-2** (rounding) | `previewWithdraw` rounded up, so a dust-sized withdrawal could burn an entire high-value share to pay out 1 wei; `previewMint` needed exact ceiling math that plain `mulDiv` cannot express | EIP-4626 conventions restored: withdraw rounds **down**, mint rounds **up** via new full-precision `Math.mulDivCeil` with exact overflow guard | `test_Withdraw_RoundingToZeroShares_Reverts`, `testFuzz_Previews_MatchConversions` |
| **L-2** (emergency stop) | Pausing left the share-token transfer surface live — paused users could still move and settle shares | `whenNotPaused` added to `transfer` / `transferFrom` | `test_Pause_BlocksShareTransfers` |

Every fix is covered by a named test that fails if the regression returns. The full suite (39 tests) runs on every push in CI, alongside Slither static analysis.

## Features

- **Full ERC-4626** — `deposit`, `mint`, `withdraw`, `redeem`, all four previews, `totalAssets`; the vault itself is the share token (ERC-20 surface with allowances and events)
- **Reward emissions** — owner-configurable rate (asset wei/second), Compound-style cumulative per-share accounting, pull-based `claimRewards()`, operator funding via `fundRewards()`; accrual is proportional to holdings and settles correctly on redeem *and* on every share transfer
- **First-depositor attack mitigation** — a decimals-aware `minInitialDeposit` gate protects the empty-vault share rate (1000 tokens in the asset's own units, so 6-decimal assets like USDC are not locked out by an 18-decimal default)
- **Rounding-dust protection** — EIP-4626 floor/ceil conventions guarantee the vault never pays out more than it holds; residual dust accretes to existing holders
- **Reentrancy-safe** — every state-changing entry point is guarded (verified against a malicious reentrant asset mock)
- **Two-step ownership transfer** + pausable emergency stop covering *all* user-facing operations, including share transfers
- **Overflow-proof math** — `Math.mulDiv` computes `floor(x·y/d)` and `Math.mulDivCeil` computes `ceil(x·y/d)` exactly for 256-bit operands via base-2¹²⁸ digit expansion and binary long division; both revert with a clear reason when the result does not fit
- **Real-token guard** — the constructor rejects codeless "assets" (EOAs), which would otherwise make every `SafeERC20` call trivially succeed

## Threat model (what we defend against, and how)

| Attack / failure mode | Mitigation |
|---|---|
| First-depositor attack (attacker sets an unfavorable share rate on an empty vault) | `minInitialDeposit` gate + floor rounding of minted shares — the initial deposit must be large enough that extractable dust is negligible |
| Rounding / dust extraction across many users | EIP-4626 rounding conventions; invariant `totalSupply ≤ totalAssets` fuzz-verified over ~128k random action sequences |
| Reward double-claim via share transfers or account bouncing | Both parties' snapshots settled inside `_transfer` before balances move (C-1) — regression-tested with a 3-window bounce scenario |
| Reward funding inflating the share price / double distribution | `rewardReserve` excluded from `totalAssets()`; dedicated `fundRewards()` flow (H-1) — regression-tested |
| Retroactive re-pricing when the emission rate changes mid-stream | Elapsed window settled at the old rate before switching (M-1) — regression-tested in both directions |
| Dust-sized withdrawal burning a whole high-value share | `previewWithdraw` rounds down per EIP-4626; zero-share withdrawals revert as "amount too small" |
| Overflow in `x·y` during conversions | Full-precision `mulDiv`/`mulDivCeil`; 109 differential vectors against exact Python big integers, including the exactly-2²⁵⁶ boundary and overflow cases that must revert |
| Reentrancy via malicious ERC-20 callbacks | `nonReentrant` on all state-changing entry points; verified with a reentering asset mock that attempts to drain mid-operation |
| Non-standard ERC-20 return values | `SafeERC20` validates low-level call results (accepts empty or `true`, rejects `false` and garbage) |
| EOA / codeless address passed as the underlying asset | Constructor requires `code.length > 0` — shares can never be minted for nothing |
| Owner key compromise / accidental handover | Two-step ownership transfer; the owner has **no direct withdrawal path** — assets only ever move through the standard vault interface |
| Reward-accounting overflow over long horizons | `MAX_REWARD_RATE = 1e30` cap + monotonic accumulator bounded by total emissions |
| Unfunded reward claims | Claims are paid from the vault's asset balance and revert loudly when unfunded — no silent underpayment |
| Emergency stop bypassed via share transfers | `transfer`/`transferFrom` gated by `whenNotPaused` (L-2) — regression-tested |

## Architecture

```
src/
├── BallastVault.sol          # Vault: ERC-4626 + share ERC-20 + rewards (~510 lines)
└── utils/
    ├── Math.sol              # mulDiv, mulDivCeil (base 2^128 digits + binary long division), divUp
    ├── SafeERC20.sol         # IERC20 interface + low-level call validation
    ├── Ownable2Step.sol      # Two-step ownership handover
    ├── Pausable.sol          # Emergency stop for user-facing operations
    └── ReentrancyGuard.sol   # Checks-effects-interactions guard
```

## Testing & CI

**39 tests, all green:**

- `test/BallastVault.t.sol` (34) — constructor defaults + real-token guard, first-deposit gate, donations accreting to holders, dust guards (zero-share reverts), reward accrual / claim / proportional split / settle-on-redeem / rate cap / onlyOwner, **audit-fix regressions** (transfer settlement & no double-claim, reserve-aware share price, mid-stream rate changes, pause on the transfer surface), pause semantics, two-step ownership, full ERC-20 surface incl. allowance flows and revert paths, reentrancy mock, fuzzed preview consistency
- `test/MathVectors.t.sol` (4) — 109 `mulDiv` vectors + 53 `divUp` vectors with expected values computed by exact Python big integers (including the exactly-2²⁵⁶ boundary and overflow cases that must revert), plus zero-denominator reverts
- `test/Invariants.t.sol` (1) — 3 invariants × 256 random action sequences (~128k calls): `totalSupply ≤ totalAssets`, sum of redeemable amounts bounded by vault assets, holder balances always sum to supply

**CI** (`.github/workflows/ci.yml`) runs on every push and PR:

1. `forge build --sizes` + `forge test -vv`
2. Slither static analysis over `src/` (gated on Medium+ impact)

## Deploying

```bash
export ASSET=0xYourAssetToken...
forge script script/Deploy.s.sol:Deploy --broadcast --rpc-url <url> --private-key <key>
```

Post-deploy (owner):

```solidity
vault.fundRewards(amount);                    // fund emissions — excluded from the share price by design
vault.setRewardRate(rate);                    // start emissions (asset wei/second, capped at 1e30)
vault.transferOwnership(newOwner);            // step 1 of two-step handover
// newOwner: acceptOwnership();               // step 2
```

## Design notes & honest caveats

- **Rewards are paid from the vault's asset balance**: use `fundRewards()` to top up emissions — funded amounts are tracked in `rewardReserve` and excluded from `totalAssets()`, so they never inflate the share price. Unfunded claims revert loudly — by design, no silent underpayment.
- **Direct (unsolicited) transfers into the vault** count as donations: they accrete to existing shareholders via a higher share rate, standard ERC-4626 behavior. Use `fundRewards()` when you intend the assets as emissions.
- `minInitialDeposit` defaults to 1000 tokens in the asset's own decimals (decimals-aware); adjust per deployment via `setMinInitialDeposit`.
- The share token is intentionally minimal (no `permit`, no extra metadata) — smaller surface area is a security feature here.

## License

MIT — see [LICENSE](LICENSE).

---

🌐 **Portfolio:** [poctorgyev.github.io](https://poctorgyev.github.io) — all projects, tech stack & contact.
