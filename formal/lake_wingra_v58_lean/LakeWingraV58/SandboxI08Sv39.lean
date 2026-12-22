-- SPDX-License-Identifier: Apache-2.0
-- LakeWingraV58/SandboxI08Sv39.lean
--
-- Machine-checked unbounded proofs for Lake Wingra (W1.5) v5.8 Security & Isolation:
--   1. Exact 66-bit signed/unsigned `I08` linear-memory bounds guard (`v32_linmem_oob`)
--      proving ZERO 64-bit integer wraparound bypass for unsigned Wasm `u32` offsets AND
--      ZERO signed underflow/wraparound bypass for eBPF `off16` offsets (`[R10 - off]`),
--      plus arbitrary-width `(W + 2)`-bit generalization and 65-bit `CSR_CHIM_SP_BOUND`
--      stack spill/fill bounds exactness.
--   2. `Sv39` permission monotonicity, `U`/`S`-mode isolation (SMEP/SUM/MXR), and
--      canonical `PMP` final-PA guard composition (`P0-CORE-01` + `Svpbmt=IO` exec deny).
--
-- RTL anchor modules (manual cutpoint correspondence documented in FORMAL_FRAMING_LEDGER.md):
--   - `rtl/chimera_v32/mosaic_chimera_v32_pkg.sv` (`v32_linmem_oob`, `v32_sp_spill_oob`, `v32_sp_fill_oob`)
--   - `rtl/mcu_core/mcu_chimera_v32_nano_wrap.sv` (lines 879-884)
--   - `rtl/mcu_core/mcu_mmu_wrap.sv` + `rtl/core/mosaic_tlb.sv` + `rtl/core/mosaic_pmp.sv`

namespace LakeWingraV58.SandboxI08Sv39

/-! ## Part 1: 66-Bit Wrap-Safe `I08` Linear-Memory Bounds (`v32_linmem_oob`) -/

/-- Two's-complement signed interpretation of a `B`-bit arithmetic result for `x : Int`.
    If `-2^(B-1) <= x < 2^(B-1)`, two's-complement truncation is the exact identity! -/
def fitsSignedBits (B : Nat) (x : Int) : Prop :=
  -((2 ^ (B - 1) : Nat) : Int) <= x ∧ x < ((2 ^ (B - 1) : Nat) : Int)

/-- Mathematical specification of an in-bounds linear-memory access `[start, start + accessSz)`
    strictly within `[0, limit]` with nonzero access size and ZERO wraparound/underflow. -/
def linmemInBoundsSpec (effOff : Nat) (staticOff : Int) (accessSz limit : Nat) : Prop :=
  0 < accessSz ∧
  0 <= (effOff : Int) + staticOff ∧
  (effOff : Int) + staticOff + (accessSz : Int) <= (limit : Int)

/-- Exact RTL 66-bit signed `v32_linmem_oob` model (`mosaic_chimera_v32_pkg.sv:730-742`):
    `start66 = $signed({2'b00, eff_off}) + $signed({{33{static_off33[32]}}, static_off33})`
    `end66   = start66 + $signed({61'd0, access_sz})`
    `return linmem_en && (start66[65] || (end66 > $signed({2'b00, limit})) || (access_sz == 0))` -/
def v32LinmemOob66 (linmemEn : Bool) (effOff : Nat) (staticOff33 : Int)
    (accessSz limit : Nat) : Bool :=
  let start66 : Int := (effOff : Int) + staticOff33
  let end66   : Int := start66 + (accessSz : Int)
  linmemEn && (decide (start66 < 0) || decide (end66 > (limit : Int)) || decide (accessSz = 0))

/-- Theorem 1 (Zero Signed Overflow in 66-Bit Hardware Arithmetic):
    For ALL 64-bit unsigned `effOff < 2^64`, ALL 33-bit signed `staticOff33 in [-2^32, 2^32 - 1]`,
    ALL 5-bit `accessSz < 32`, and ALL 64-bit `limit < 2^64`, `start66`, `end66`, and `limit`
    lie strictly inside signed 66-bit two's-complement range `[-2^65, 2^65 - 1]`.
    Hence bit `65` of `start66` equals `start66 < 0`, and signed `>` on 66-bit vectors is exact! -/
theorem i08_66bit_no_signed_overflow
    (effOff accessSz limit : Nat) (staticOff33 : Int)
    (heff : effOff < 2 ^ 64)
    (hoffLo : -(2 ^ 32 : Int) <= staticOff33)
    (hoffHi : staticOff33 < (2 ^ 32 : Int))
    (hsz : accessSz < 32)
    (hlim : limit < 2 ^ 64) :
    let start66 : Int := (effOff : Int) + staticOff33
    let end66   : Int := start66 + (accessSz : Int)
    fitsSignedBits 66 start66 ∧
    fitsSignedBits 66 end66 ∧
    fitsSignedBits 66 (limit : Int) := by
  unfold fitsSignedBits
  omega

/-- Theorem 2 (Exact Equivalence of `v32_linmem_oob` and Mathematical Bounds Spec):
    When `linmemEn = true`, `v32LinmemOob66` permits an access (`false`) IF AND ONLY IF
    the access satisfies `linmemInBoundsSpec` with zero wraparound and zero underflow! -/
theorem i08_v32_linmem_oob_iff_spec
    (effOff accessSz limit : Nat) (staticOff33 : Int) :
    v32LinmemOob66 true effOff staticOff33 accessSz limit = false ↔
      linmemInBoundsSpec effOff staticOff33 accessSz limit := by
  unfold v32LinmemOob66 linmemInBoundsSpec
  simp only [Bool.true_and, Bool.or_eq_false_iff, decide_eq_false_iff_not]
  omega

/-- Theorem 3 (Zero 64-Bit Wraparound Bypass for Unsigned Wasm `u32` Offsets):
    Suppose an attacker supplies `effOff < 2^64` and unsigned Wasm offset `0 <= u32Off < 2^32`
    such that the 64-bit modular end `(effOff + u32Off + accessSz) % 2^64 <= limit` wraps around
    past `2^64` (i.e. `effOff + u32Off + accessSz >= 2^64`). Even though a naive 64-bit check
    would accept it, `v32LinmemOob66` ALWAYS returns `true` (trap!) for every valid 64-bit `limit < 2^64`. -/
theorem i08_zero_wraparound_bypass_unsigned
    (effOff u32Off accessSz limit : Nat)
    (_heff : effOff < 2 ^ 64)
    (_hu32 : u32Off < 2 ^ 32)
    (_hsz : accessSz < 32)
    (hlim : limit < 2 ^ 64)
    (hwrap : 2 ^ 64 <= effOff + u32Off + accessSz) :
    v32LinmemOob66 true effOff (u32Off : Int) accessSz limit = true := by
  unfold v32LinmemOob66
  simp only [Bool.true_and, Bool.or_eq_true, decide_eq_true_eq]
  omega

/-- Theorem 4 (Zero Signed Underflow / Wraparound Bypass for eBPF `off16` `[R10 - off]`):
    For any signed 16-bit eBPF offset `-32768 <= off16 <= 32767`:
    (a) If `(effOff : Int) + off16 < 0` (negative underflow below sandbox base 0), `v32LinmemOob66 = true`.
    (b) If `(effOff : Int) + off16 + accessSz > limit` (including 64-bit positive wraparound),
        `v32LinmemOob66 = true`.
    (c) If `accessSz = 0`, `v32LinmemOob66 = true` (fail-closed zero-size guard). -/
theorem i08_zero_underflow_bypass_signed_ebpf
    (effOff accessSz limit : Nat) (off16 : Int)
    (_hoffLo : -32768 <= off16) (_hoffHi : off16 <= 32767)
    (hbad : (effOff : Int) + off16 < 0 ∨
            (effOff : Int) + off16 + (accessSz : Int) > (limit : Int) ∨
            accessSz = 0) :
    v32LinmemOob66 true effOff off16 accessSz limit = true := by
  unfold v32LinmemOob66
  simp only [Bool.true_and, Bool.or_eq_true, decide_eq_true_eq]
  omega

/-- Theorem 5 (Parameterized Arbitrary-Width `(W + 2)`-Bit Generalization):
    For ANY address width `W >= 4`, any unsigned base `effOff < 2^W`, any signed offset
    `staticOff in [-2^(W-2), 2^(W-2) - 1]`, and any `accessSz < 2^(W-2)`, `(W + 2)`-bit
    signed arithmetic is ALWAYS overflow-free (`start` and `end` lie strictly in `[-2^(W+1), 2^(W+1)-1]`). -/
theorem i08_parameterized_width_general
    (W effOff accessSz : Nat) (staticOff : Int)
    (hW : 4 <= W)
    (heff : effOff < 2 ^ W)
    (hoffLo : -((2 ^ (W - 2) : Nat) : Int) <= staticOff)
    (hoffHi : staticOff < ((2 ^ (W - 2) : Nat) : Int))
    (hsz : accessSz < 2 ^ (W - 2)) :
    fitsSignedBits (W + 2) ((effOff : Int) + staticOff) ∧
    fitsSignedBits (W + 2) ((effOff : Int) + staticOff + (accessSz : Int)) := by
  have hpow1 : (2 ^ (W - 2) : Nat) * 4 = 2 ^ W := by
    have hsplit : W = (W - 2) + 2 := by omega
    conv => rhs; rw [hsplit, Nat.pow_add]
  have hpow2 : (2 ^ W : Nat) * 2 = 2 ^ (W + 1) := by
    rw [Nat.pow_succ]
  have hpowPos : (1 : Nat) <= 2 ^ (W - 2) := Nat.two_pow_pos (W - 2)
  unfold fitsSignedBits
  have hsub : W + 2 - 1 = W + 1 := by omega
  rw [hsub]
  omega

/-- Exact RTL 65-bit `v32_sp_spill_oob` & `v32_sp_fill_oob` (`mosaic_chimera_v32_pkg.sv:699-725`). -/
def v32SpSpillOob65 (boundEn : Bool) (sp spillBytes spLo spHi : Nat) : Bool :=
  let effHi := if spHi = 0 then (2 ^ 64 - 1) else spHi
  boundEn && (decide ((sp : Int) - (spillBytes : Int) < 0) ||
              decide (sp - spillBytes < spLo) ||
              decide (sp > effHi))

def v32SpFillOob65 (boundEn : Bool) (sp fillBytes spLo spHi : Nat) : Bool :=
  let effHi := if spHi = 0 then (2 ^ 64 - 1) else spHi
  boundEn && (decide (sp + fillBytes >= 2 ^ 64) ||
              decide (sp + fillBytes > effHi) ||
              decide (sp < spLo))

/-- Theorem 6 (Exact 65-Bit Stack Spill & Fill Bounds Safety):
    When `boundEn = true` and `spLo <= effHi < 2^64`:
    - `v32SpSpillOob65 = false` iff `spLo <= sp - spillBytes` (no underflow!) and `sp <= effHi`.
    - `v32SpFillOob65 = false` iff `spLo <= sp` and `sp + fillBytes <= effHi` (no 64-bit overflow!). -/
theorem sp_spill_fill_65bit_exact (sp spillBytes fillBytes spLo spHi : Nat)
    (hhi : spHi < 2 ^ 64) :
    let effHi := if spHi = 0 then (2 ^ 64 - 1) else spHi
    (v32SpSpillOob65 true sp spillBytes spLo spHi = false ↔
      spillBytes <= sp ∧ spLo <= sp - spillBytes ∧ sp <= effHi) ∧
    (v32SpFillOob65 true sp fillBytes spLo spHi = false ↔
      spLo <= sp ∧ sp + fillBytes <= effHi) := by
  unfold v32SpSpillOob65 v32SpFillOob65
  simp only [Bool.true_and, Bool.or_eq_false_iff, decide_eq_false_iff_not]
  constructor
  . omega
  . split <;> omega


/-! ## Part 2: `Sv39` Permission Monotonicity & `PMP` Final-PA Guard (`P0-CORE-01`) -/

/-- RISC-V architectural privilege level. -/
inductive Priv where
  | U
  | S
  | M
  deriving DecidableEq, Repr

/-- Memory access type. -/
inductive AccessKind where
  | Fetch
  | Load
  | Store
  | Amo
  deriving DecidableEq, Repr

/-- `Svpbmt` page-based memory types (`00` PMA, `01` NC, `10` IO, `11` reserved). -/
inductive Pbmt where
  | PMA
  | NC
  | IO
  | Reserved
  deriving DecidableEq, Repr

/-- `Sv39` leaf Page Table Entry (PTE) permission bits. -/
structure Sv39LeafPte where
  v    : Bool
  r    : Bool
  w    : Bool
  x    : Bool
  u    : Bool
  a    : Bool
  d    : Bool
  pbmt : Pbmt
  deriving DecidableEq, Repr

/-- RISC-V `Sv39` + `Svade` + `Svpbmt` leaf PTE permission check (for `U` and `S` effective priv). -/
def sv39Allow (priv : Priv) (kind : AccessKind) (sum mxr : Bool) (pte : Sv39LeafPte) : Bool :=
  match priv with
  | .M => true -- Bare/M-mode bypasses Sv39 (still strictly checked by PMP below!)
  | .U =>
    pte.v && !( !pte.r && pte.w ) && (pte.pbmt != .Reserved) &&
    pte.u && pte.a &&
    match kind with
    | .Fetch => pte.x && (pte.pbmt != .IO)
    | .Load  => pte.r || (mxr && pte.x)
    | .Store => pte.w && pte.d
    | .Amo   => pte.r && pte.w && pte.d
  | .S =>
    pte.v && !( !pte.r && pte.w ) && (pte.pbmt != .Reserved) &&
    pte.a &&
    match kind with
    | .Fetch => (!pte.u) && pte.x && (pte.pbmt != .IO)
    | .Load  => ((!pte.u) || sum) && (pte.r || (mxr && pte.x))
    | .Store => ((!pte.u) || sum) && pte.w && pte.d
    | .Amo   => ((!pte.u) || sum) && pte.r && pte.w && pte.d

/-- Permission strengthening order on `Sv39` PTEs (`pte1 <= pte2` means `pte1` is strictly
    no more permissive than `pte2`, with identical `u` ownership and `pbmt`). -/
def pteLe (a b : Sv39LeafPte) : Prop :=
  (a.v = true -> b.v = true) ∧
  (a.r = true -> b.r = true) ∧
  (a.w = true -> b.w = true) ∧
  (a.x = true -> b.x = true) ∧
  (a.a = true -> b.a = true) ∧
  (a.d = true -> b.d = true) ∧
  a.u = b.u ∧
  a.pbmt = b.pbmt

/-- Theorem 7 (`Sv39` Reserved/Invalid PTE Fail-Closed):
    An invalid PTE (`v = false`), reserved encoding (`r = false, w = true`), or reserved PBMT
    ALWAYS faults in `U` and `S` mode for every access kind. -/
theorem sv39_invalid_pte_rejects (priv : Priv) (kind : AccessKind) (sum mxr : Bool)
    (pte : Sv39LeafPte) (hsu : priv = .U ∨ priv = .S)
    (hbad : pte.v = false ∨ (pte.r = false ∧ pte.w = true) ∨ pte.pbmt = .Reserved) :
    sv39Allow priv kind sum mxr pte = false := by
  rcases hsu with rfl | rfl <;>
  rcases hbad with hv | ⟨hr, hw⟩ | hpb <;>
  cases kind <;> simp_all [sv39Allow]

/-- Theorem 8 (`Sv39` `U`-Mode Supervisor-Page Isolation):
    In `U`-mode, accessing ANY supervisor page (`u = false`) ALWAYS faults. -/
theorem sv39_u_mode_isolation (kind : AccessKind) (sum mxr : Bool) (pte : Sv39LeafPte)
    (hsup : pte.u = false) :
    sv39Allow .U kind sum mxr pte = false := by
  cases kind <;> simp [sv39Allow, hsup]

/-- Theorem 9 (`Sv39` `S`-Mode SMEP & `SUM = 0` Isolation):
    (a) In `S`-mode, fetching from a `U`-mode page (`u = true`) ALWAYS faults even if `SUM = true`.
    (b) In `S`-mode with `SUM = false`, loading/storing/AMO on a `U`-mode page ALWAYS faults. -/
theorem sv39_s_mode_smep_and_sum (sum mxr : Bool) (pte : Sv39LeafPte) (hu : pte.u = true) :
    sv39Allow .S .Fetch sum mxr pte = false ∧
    sv39Allow .S .Load  false mxr pte = false ∧
    sv39Allow .S .Store false mxr pte = false ∧
    sv39Allow .S .Amo   false mxr pte = false := by
  simp [sv39Allow, hu]

/-- Theorem 10 (`Sv39` Permission Monotonicity):
    If `pte1 <= pte2` (every granted permission bit of `pte1` is also set in `pte2`, with
    identical `u` and `pbmt`), `pte2` is non-reserved (`pte2.w = true -> pte2.r = true`),
    and `sum1 <= sum2`, `mxr1 <= mxr2`, then ANY access allowed under `(pte1, sum1, mxr1)`
    is also allowed under `(pte2, sum2, mxr2)`!
    Contrapositively, revoking `r`/`w`/`x`/`a`/`d`/`v` or clearing `SUM`/`MXR` NEVER widens access! -/
theorem sv39_permission_monotonicity (priv : Priv) (kind : AccessKind)
    (sum1 sum2 mxr1 mxr2 : Bool) (pte1 pte2 : Sv39LeafPte)
    (hpte : pteLe pte1 pte2)
    (hwf2 : pte2.w = true -> pte2.r = true)
    (hsum : sum1 = true -> sum2 = true)
    (hmxr : mxr1 = true -> mxr2 = true)
    (hok : sv39Allow priv kind sum1 mxr1 pte1 = true) :
    sv39Allow priv kind sum2 mxr2 pte2 = true := by
  rcases hpte with ⟨hv, hr, hw, hx, ha, hd, hu, hpb⟩
  have hnotRes : (!pte1.r && pte1.w) = false -> (!pte2.r && pte2.w) = false := by
    cases hr2 : pte2.r <;> cases hw2 : pte2.w <;> simp_all
  cases priv with
  | M => rfl
  | U =>
    cases kind <;>
    simp only [sv39Allow, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at hok ⊢
    . exact ⟨⟨⟨⟨⟨hv hok.1.1.1.1.1, hnotRes hok.1.1.1.1.2⟩, by rw [← hpb]; exact hok.1.1.1.2⟩,
               by rw [← hu]; exact hok.1.1.2⟩, ha hok.1.2⟩,
             ⟨hx hok.2.1, by rw [← hpb]; exact hok.2.2⟩⟩
    . exact ⟨⟨⟨⟨⟨hv hok.1.1.1.1.1, hnotRes hok.1.1.1.1.2⟩, by rw [← hpb]; exact hok.1.1.1.2⟩,
               by rw [← hu]; exact hok.1.1.2⟩, ha hok.1.2⟩,
             hok.2.elim (fun h => Or.inl (hr h)) (fun ⟨hm, hx1⟩ => Or.inr ⟨hmxr hm, hx hx1⟩)⟩
    . exact ⟨⟨⟨⟨⟨hv hok.1.1.1.1.1, hnotRes hok.1.1.1.1.2⟩, by rw [← hpb]; exact hok.1.1.1.2⟩,
               by rw [← hu]; exact hok.1.1.2⟩, ha hok.1.2⟩,
             ⟨hw hok.2.1, hd hok.2.2⟩⟩
    . exact ⟨⟨⟨⟨⟨hv hok.1.1.1.1.1, hnotRes hok.1.1.1.1.2⟩, by rw [← hpb]; exact hok.1.1.1.2⟩,
               by rw [← hu]; exact hok.1.1.2⟩, ha hok.1.2⟩,
             ⟨⟨hr hok.2.1.1, hw hok.2.1.2⟩, hd hok.2.2⟩⟩
  | S =>
    cases kind <;>
    simp only [sv39Allow, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at hok ⊢
    . exact ⟨⟨⟨⟨hv hok.1.1.1.1, hnotRes hok.1.1.1.2⟩, by rw [← hpb]; exact hok.1.1.2⟩, ha hok.1.2⟩,
             ⟨⟨by rw [← hu]; exact hok.2.1.1, hx hok.2.1.2⟩, by rw [← hpb]; exact hok.2.2⟩⟩
    . exact ⟨⟨⟨⟨hv hok.1.1.1.1, hnotRes hok.1.1.1.2⟩, by rw [← hpb]; exact hok.1.1.2⟩, ha hok.1.2⟩,
             ⟨hok.2.1.elim (fun h => Or.inl (by rw [← hu]; exact h)) (fun h => Or.inr (hsum h)),
              hok.2.2.elim (fun h => Or.inl (hr h)) (fun ⟨hm, hx1⟩ => Or.inr ⟨hmxr hm, hx hx1⟩)⟩⟩
    . exact ⟨⟨⟨⟨hv hok.1.1.1.1, hnotRes hok.1.1.1.2⟩, by rw [← hpb]; exact hok.1.1.2⟩, ha hok.1.2⟩,
             ⟨⟨hok.2.1.1.elim (fun h => Or.inl (by rw [← hu]; exact h)) (fun h => Or.inr (hsum h)),
               hw hok.2.1.2⟩, hd hok.2.2⟩⟩
    . exact ⟨⟨⟨⟨hv hok.1.1.1.1, hnotRes hok.1.1.1.2⟩, by rw [← hpb]; exact hok.1.1.2⟩, ha hok.1.2⟩,
             ⟨⟨⟨hok.2.1.1.1.elim (fun h => Or.inl (by rw [← hu]; exact h)) (fun h => Or.inr (hsum h)),
                hr hok.2.1.1.2⟩, hw hok.2.1.2⟩, hd hok.2.2⟩⟩

/-- Canonical PMP entry rule (first-match-wins over arbitrary `N` entries). -/
structure PmpEntry where
  matchesPa : Nat -> Bool
  locked    : Bool
  r         : Bool
  w         : Bool
  x         : Bool

def pmpPermOk (e : PmpEntry) (kind : AccessKind) : Bool :=
  match kind with
  | .Fetch => e.x
  | .Load  => e.r
  | .Store => e.w
  | .Amo   => e.r && e.w

/-- Canonical RISC-V PMP first-match-wins evaluation over arbitrary entry list `entries`:
    - First matching entry governs `U/S` unconditionally, and governs `M` iff `locked = true`.
    - No matching entry: default-ALLOW for `M`, default-DENY for `S/U`! -/
def pmpAllow (entries : List PmpEntry) (priv : Priv) (kind : AccessKind) (pa : Nat) : Bool :=
  match entries with
  | [] => priv == .M
  | e :: rest =>
    if e.matchesPa pa then
      match priv with
      | .M => if e.locked then pmpPermOk e kind else true
      | .S => pmpPermOk e kind
      | .U => pmpPermOk e kind
    else
      pmpAllow rest priv kind pa

/-- Theorem 11 (PMP Default-Deny on `S/U`-Mode & Locked `M`-Mode Enforcement):
    (a) If no PMP entry matches `pa`, `S` and `U` mode are ALWAYS denied.
    (b) If the first matching entry is `locked = true` and denies `kind`, even `M`-mode is denied! -/
theorem pmp_default_deny_su (entries : List PmpEntry) (priv : Priv) (kind : AccessKind) (pa : Nat)
    (hsu : priv = .S ∨ priv = .U)
    (hnomatch : ∀ e ∈ entries, e.matchesPa pa = false) :
    pmpAllow entries priv kind pa = false := by
  induction entries with
  | nil =>
    rcases hsu with rfl | rfl <;> rfl
  | cons e rest ih =>
    have hm : e.matchesPa pa = false := hnomatch e (List.Mem.head rest)
    simp only [pmpAllow, hm, Bool.false_eq_true, ↓reduceIte]
    exact ih (fun e' he' => hnomatch e' (List.Mem.tail e he'))

theorem pmp_first_match_locked_enforces_all_privs (e : PmpEntry) (rest : List PmpEntry)
    (priv : Priv) (kind : AccessKind) (pa : Nat)
    (hm : e.matchesPa pa = true) (hlock : e.locked = true) :
    pmpAllow (e :: rest) priv kind pa = pmpPermOk e kind := by
  cases priv <;> simp [pmpAllow, hm, hlock]

/-- Composed End-to-End Guest Sandbox Access Predicate (`I08` + `Sv39` + `PMP` + `P0-CORE-01`):
    Combines linear-memory `I08` bounds (for data accesses), `Sv39` translation permissions,
    and final-PA `PMP` check (enforcing `P0-CORE-01` on every guest fetch and load/store!). -/
def composedGuestAccessAllow
    (linmemEn : Bool) (effOff : Nat) (staticOff33 : Int) (accessSz limit : Nat)
    (priv : Priv) (kind : AccessKind) (sum mxr : Bool) (pte : Sv39LeafPte)
    (pmpEntries : List PmpEntry) (finalPa : Nat) : Bool :=
  let i08Ok := match kind with
    | .Fetch => true
    | _      => !v32LinmemOob66 linmemEn effOff staticOff33 accessSz limit
  let sv39Ok := sv39Allow priv kind sum mxr pte
  let pmpOk  := pmpAllow pmpEntries priv kind finalPa
  let ioExecOk := match kind with
    | .Fetch => pte.pbmt != .IO
    | _      => true
  i08Ok && sv39Ok && pmpOk && ioExecOk

/-- Theorem 12 (`P0-CORE-01` + `I08` + `Sv39` + `PMP` Composed Sandbox Safety):
    Whenever `composedGuestAccessAllow` permits an access (`true`):
      1. For any data access with `linmemEn = true`, `linmemInBoundsSpec` holds unconditionally
         (zero 64-bit wraparound or signed underflow bypass),
      2. `Sv39` permissions hold (`sv39Allow = true`),
      3. Final-PA `PMP` authorization holds (`pmpAllow = true`),
      4. For any instruction fetch, `pte.pbmt ≠ .IO` (`P0-CORE-01` IO fetch deny!). -/
theorem p0_core_01_composed_sandbox_safety
    (effOff : Nat) (staticOff33 : Int) (accessSz limit : Nat)
    (priv : Priv) (kind : AccessKind) (sum mxr : Bool) (pte : Sv39LeafPte)
    (pmpEntries : List PmpEntry) (finalPa : Nat)
    (hok : composedGuestAccessAllow true effOff staticOff33 accessSz limit
             priv kind sum mxr pte pmpEntries finalPa = true) :
    (kind ≠ .Fetch -> linmemInBoundsSpec effOff staticOff33 accessSz limit) ∧
    sv39Allow priv kind sum mxr pte = true ∧
    pmpAllow pmpEntries priv kind finalPa = true ∧
    (kind = .Fetch -> pte.pbmt ≠ .IO) := by
  unfold composedGuestAccessAllow at hok
  cases kind with
  | Fetch =>
    simp only [Bool.true_and, Bool.and_eq_true, bne_iff_ne] at hok
    exact ⟨by intro h; exact absurd rfl h, hok.1.1, hok.1.2, fun _ => hok.2⟩
  | Load =>
    simp only [Bool.and_true, Bool.and_eq_true, Bool.not_eq_true'] at hok
    exact ⟨fun _ => (i08_v32_linmem_oob_iff_spec effOff accessSz limit staticOff33).mp hok.1.1,
           hok.1.2, hok.2, by intro h; cases h⟩
  | Store =>
    simp only [Bool.and_true, Bool.and_eq_true, Bool.not_eq_true'] at hok
    exact ⟨fun _ => (i08_v32_linmem_oob_iff_spec effOff accessSz limit staticOff33).mp hok.1.1,
           hok.1.2, hok.2, by intro h; cases h⟩
  | Amo =>
    simp only [Bool.and_true, Bool.and_eq_true, Bool.not_eq_true'] at hok
    exact ⟨fun _ => (i08_v32_linmem_oob_iff_spec effOff accessSz limit staticOff33).mp hok.1.1,
           hok.1.2, hok.2, by intro h; cases h⟩

end LakeWingraV58.SandboxI08Sv39
