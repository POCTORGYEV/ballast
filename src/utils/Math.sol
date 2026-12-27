// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Math
/// @notice Full-precision integer arithmetic for 256-bit operands.
/// @dev Self-contained (no external dependencies). `mulDiv` computes
///      floor(x * y / denominator) exactly even when x * y overflows uint256:
///      the product is expanded into base-2^128 digits with overflow-safe
///      carry handling, then divided via binary long division.
library Math {
    /// @dev Low 128-bit mask (base B = 2^128).
    uint256 internal constant MASK_128 = type(uint128).max;

    /// @notice Returns floor(x * y / denominator) with full precision.
    /// @param x Numerator factor A.
    /// @param y Numerator factor B.
    /// @param denominator Divisor (must be non-zero).
    /// @return result floor(x*y/denominator), which must fit in uint256.
    /// @dev Reverts with "Math: division by zero" if denominator == 0 and
    ///      with "Math: overflow" when the exact quotient does not fit in uint256.
    function mulDiv(uint256 x, uint256 y, uint256 denominator) internal pure returns (uint256 result) {
        require(denominator > 0, "Math: division by zero");

        (uint256 n_hi, uint256 n_lo) = _mul512(x, y);

        // Overflow guard: floor(P/d) < B^2 (= 2^256) iff the high part of P is < d.
        require(n_hi < denominator, "Math: overflow");

        result = _divByProbe(n_hi, n_lo, denominator);
    }

    /// @notice Returns ceil(x * y / denominator) with full precision.
    /// @param x Numerator factor A.
    /// @param y Numerator factor B.
    /// @param denominator Divisor (must be non-zero).
    /// @return result ceil(x*y/denominator), which must fit in uint256.
    /// @dev Reverts with "Math: division by zero" if denominator == 0 and
    ///      with "Math: overflow" when the exact ceiling does not fit in uint256.
    function mulDivCeil(uint256 x, uint256 y, uint256 denominator) internal pure returns (uint256 result) {
        require(denominator > 0, "Math: division by zero");
        if (x == 0 || y == 0) return 0;

        (uint256 n_hi, uint256 n_lo) = _mul512(x, y);

        // Ceiling overflow guard: ceil(P/d) fits in 256 bits iff P <= d*(2^256 - 1),
        // equivalently P + d <= d*2^256 (all values integral). Compute P + d as a
        // base-2^256 digit pair and compare against the bound exactly.
        uint256 s_lo = n_lo + denominator;
        bool carryLo = s_lo < n_lo;
        uint256 s_hi = n_hi + (carryLo ? 1 : 0);
        bool carryHi = s_hi < n_hi; // true only when n_hi == max and carryLo: S >= 2^512
        require(
            !carryHi && (s_hi < denominator || (s_hi == denominator && s_lo == 0)),
            "Math: overflow"
        );

        result = _divByProbe(n_hi, n_lo, denominator); // floor(P/d)

        // Round up when the division is inexact: P % d > 0 iff P != q*d.
        (uint256 t_hi, uint256 t_lo) = _mul512(result, denominator);
        if (!(t_hi == n_hi && t_lo == n_lo)) {
            require(result < type(uint256).max, "Math: overflow"); // guard above implies it fits
            result += 1;
        }
    }

    /// @notice Returns ceil(x / y).
    function divUp(uint256 x, uint256 y) internal pure returns (uint256) {
        require(y > 0, "Math: division by zero");
        return x == 0 ? 0 : (x - 1) / y + 1;
    }

    // ---------------------------------------------------------------------
    // Internal helpers
    // ---------------------------------------------------------------------

    /// @dev Computes the exact 512-bit product of two 256-bit values, returned as
    ///      (hi, lo) with value = hi * 2^256 + lo. Both halves fit in uint256.
    ///
    /// Split x = Xh*B + Xl and y = Yh*B + Yl with B = 2^128. The true product is
    ///   P = (Xh*Yh)*B^2 + (Xh*Yl + Xl*Yh)*B + (Xl*Yl)          (*)
    /// and every term shown fits in 256 bits, so each line below is exact:
    function _mul512(uint256 x, uint256 y) private pure returns (uint256 hi, uint256 lo) {
        uint256 Xh = x >> 128;
        uint256 Xl = x & MASK_128;
        uint256 Yh = y >> 128;
        uint256 Yl = y & MASK_128;

        // Low digit of P and its carry. Xl*Yl < B^2, so this is exact in one word.
        uint256 p0 = Xl * Yl;
        uint256 c1 = p0 >> 128;

        // Cross terms (each < B^2, hence exact).
        uint256 t1 = Xh * Yl;
        uint256 t2 = Xl * Yh;

        // Middle digit of P. Reduce each summand to its base-B residue first so
        // the addition is exact under checked arithmetic: the raw sum can reach
        // ~3*B^2 > 2^256 and would panic (0x11), while residues (< B) cannot.
        // Residues preserve the low base-B digit exactly, since a ≡ a mod B.
        uint256 P1 = ((t1 & MASK_128) + (t2 & MASK_128) + c1) & MASK_128;

        // Carry into the next digit, computed exactly without overflow:
        //   floor((t1 + t2 + c1)/B) = floor(t1/B) + floor(t2/B)
        //                         + floor(((t1 mod B) + (t2 mod B) + c1)/B)
        uint256 c2 = (t1 >> 128) + (t2 >> 128) + (((t1 & MASK_128) + (t2 & MASK_128) + c1) >> 128);

        // High part T = Xh*Yh + c2. Mathematically T < B^2 always holds
        // (because x*y < B^4), but the EVM addition may wrap mod 2^256 in an
        // extreme corner case — detect it and restore the lost base-B digit.
        uint256 t3 = Xh * Yh;
        uint256 T = t3 + c2;
        bool wrapped = T < t3;
        uint256 P3 = (T >> 128) + (wrapped ? MASK_128 + 1 : 0); // add B when wrapped
        uint256 P2 = T & MASK_128;

        // Reassemble the two 256-bit halves from base-B digits. `p0` is masked to
        // its low base-B digit: any bits above bit 127 are the carry c1, which has
        // already been folded into P1/c2 (OR-ing them in again would corrupt lo).
        hi = (P3 << 128) | P2;
        lo = (P1 << 128) | (p0 & MASK_128);
    }

    /// @dev Binary long division of N = n_hi*2^256 + n_lo by d, where n_hi < d.
    ///      The precondition guarantees the quotient fits in uint256.
    function _divByProbe(uint256 n_hi, uint256 n_lo, uint256 d) private pure returns (uint256 q) {
        // Bits are decided from most to least significant. At iteration `probe`
        // (= 2^j), q contains only bits strictly above j, so candidate = q | probe
        // never re-sets a bit and candidate * d < 2^512 always holds.
        for (uint256 probe = 1 << 255; probe != 0; probe >>= 1) {
            uint256 candidate = q | probe;
            (uint256 t_hi, uint256 t_lo) = _mul512(candidate, d);
            if (n_hi > t_hi || (n_hi == t_hi && n_lo >= t_lo)) {
                q = candidate;
            }
        }
    }
}
