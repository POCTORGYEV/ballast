# BallastVault ⚓

**A hardened ERC-4626 staking vault with reward emissions.**

Solidity 0.8.26 · zero external dependencies · Foundry-tested (unit + fuzz + differential vectors + invariants) · Slither-analyzed in CI.

BallastVault is a production-grade tokenized vault: deposit any standard ERC-20, receive transferable shares, optionally earn time-based reward emissions, and withdraw at any time with exact, overflow-safe math. Every primitive — the arithmetic library, SafeERC20, ownership, pausability, reentrancy guard — is implemented from scratch in this repository (no OpenZeppelin, no third-party code to audit).

## Features

- **Full ERC-4626** — `deposit`, `mint`, `withdraw`, `redeem`, all four previews, `totalAssets`; the vault itself is the share token (ERC-20 surface with allowances and events)
- **Reward emissions** — owner-configurable rate (asset wei/second), Compound-style cumulative per-share accounting, pull-based `claimRewards()`; accrual is proportional to holdings and settles correctly on redeem
- **First-depositor attack mitigation** — a `minInitialDeposit` gate protects the empty-vault share rate
- **Rounding-dust protection** — floor/ceil conventions guarantee the vault never pays out more than it holds; residual dust accretes to existing holders
- **Reentrancy-safe** — every state-changing entry point is guarded (verified against a malicious reentrant asset mock)
- **Two-step ownership transfer** + pausable emergency stop for user-facing operations
- **Overflow-proof math** — `Math.mulDiv` computes `floor(x·y/d)` exactly for 256-bit operands via base-2¹²⁸ digit expansion and binary long division; reverts with a clear reason when the result does not fit

## Threat model (what we defend against, and how)

| Attack / failure mode | Mitigation |
|---|---|
| First-depositor attack (attacker sets an unfavorable share rate on an empty vault) | `minInitialDeposit` gate + floor rounding of minted shares — the initial deposit must be large enough that extractable dust is negligible |
| Rounding / dust extraction across many users | Shares mint with `floor(assets)`, redeem burns `ceil(shares)`; invariant `totalSupply ≤ totalAssets` fuzz-verified over ~128k random action sequences |
| Overflow in `x·y` during conversions | Full-precision `mulDiv`; 109 differential vectors against exact Python big integers, including the exactly-2²⁵⁶ boundary and 28 overflow cases |
| Reentrancy via malicious ERC-20 callbacks | `nonReentrant` on all state-changing entry points; verified with a reentering asset mock that attempts to drain mid-operation |
| Non-standard ERC-20 return values | `SafeERC20` validates low-level call results (accepts empty or `true`, rejects `false` and garbage) |
| Owner key compromise / accidental handover | Two-step ownership transfer; the owner has **no direct withdrawal path** — assets only ever move through the standard vault interface |
| Reward-accounting overflow over long horizons | `MAX_REWARD_RATE = 1e30` cap + monotonic accumulator bounded by total emissions |
| Unfunded reward claims | Claims are paid from the vault's asset balance and revert loudly when unfunded — no silent underpayment |

## Architecture

```
src/
├── BallastVault.sol          # Vault: ERC-4626 + share ERC-20 + rewards (~420 lines)
└── utils/
    ├── Math.sol              # mulDiv (base 2^128 digits + binary long division), divUp
    ├── SafeERC20.sol         # IERC20 interface + low-level call validation
    ├── Ownable2Step.sol      # Two-step ownership handover
    ├── Pausable.sol          # Emergency stop for user-facing operations
    └── ReentrancyGuard.sol   # Checks-effects-interactions guard
```

## Testing & CI

**35 tests, all green:**

- `test/BallastVault.t.sol` — constructor defaults, first-deposit gate, donations accreting to holders, dust guards (zero-share reverts), reward accrual / claim / proportional split / settle-on-redeem / rate cap / onlyOwner, pause semantics, two-step ownership, full ERC-20 surface, reentrancy mock, fuzzed preview consistency
- `test/MathVectors.t.sol` — 109 `mulDiv` vectors + 53 `divUp` vectors with expected values computed by exact Python big integers (including the exactly-2²⁵⁶ boundary and 28 overflow cases that must revert)
- `test/Invariants.t.sol` — 3 invariants × 256 random action sequences (~128k calls): `totalSupply ≤ totalAssets`, sum of redeemable amounts bounded by vault assets, holder balances always sum to supply

**CI** (`.github/workflows/ci.yml`) runs on every push and PR:

1. `forge build --sizes` + `forge test -vv`
2. Slither static analysis over `src/`

## Deploying

```bash
export ASSET=0xYourAssetToken...
forge script script/Deploy.s.sol:Deploy --broadcast --rpc-url <url> --private-key <key>
```

Post-deploy (owner):

```solidity
vault.setRewardRate(rate);                    // optional emissions — funded from the vault's asset balance
vault.transferOwnership(newOwner);            // step 1 of two-step handover
// newOwner: acceptOwnership();               // step 2
```

## Design notes & honest caveats

- **Rewards are paid from the vault's asset balance**: the operator must fund emissions (transfer or mint rewards into the vault). Unfunded claims revert — by design, no silent underpayment.
- `minInitialDeposit` defaults to `1000e18`, tuned for 18-decimal assets; adjust per deployment via `setMinInitialDeposit`.
- The share token is intentionally minimal (no `permit`, no extra metadata) — smaller surface area is a security feature here.

## License

MIT — see [LICENSE](LICENSE).
