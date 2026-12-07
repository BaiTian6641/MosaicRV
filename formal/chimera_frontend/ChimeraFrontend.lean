import Std

/-!
# Chimera front-end boundary & multi-ISA conformance contracts

Bit-level models of selected equations in `mosaic_chimera_vm_fetch.sv`,
`mosaic_chimera_v2_fe.sv`, `mosaic_chimera_v25_fe.sv`, `mosaic_fetch.sv`,
`mosaic_decoder.sv`, `mosaic_chimera_parsevm.sv`, and `mosaic_chimera_emitter.sv`.
The decoder-pack fixtures below are checked against all five signed manifests
and both Wasm compiler paths by `check_pack_fixtures.py`.
-/

namespace ChimeraFrontend

/-- mode_key == 0 and no effective quiesce forward native lanes, including ready. -/
def nativeLane {n : Nat} (mode : BitVec 8) (quiesce : Bool)
    (payload : BitVec n) : BitVec n :=
  if mode == 0 && !quiesce then payload else 0

theorem native_identity (payload : BitVec n) :
    nativeLane 0 false payload = payload := rfl

theorem native_quiesced (mode : BitVec 8) (payload : BitVec n) :
    nativeLane mode true payload = 0 := by simp [nativeLane]

theorem guest_isolated (mode : BitVec 8) (hm : mode ≠ 0) (p : BitVec n) (q : Bool) :
    nativeLane mode q p = 0 := by
  simp [nativeLane]
  intro h
  exact False.elim (hm h)

/-- Low five bits suffice for distinguishing 16-bit, 32-bit and longer first parcels. -/
inductive Parcel | short16 | normal32 | longer deriving DecidableEq, Repr

def parcel (lo : Fin 32) : Parcel :=
  if lo.val % 4 != 3 then .short16 else if lo.val != 31 then .normal32 else .longer

/-- mosaic_fetch reports 2 or 4 from bits 1:0. Longer encodings also reach the 4 arm. -/
def fetchLength (lo : Fin 32) : Nat := if lo.val % 4 != 3 then 2 else 4

theorem native_parcel_partition : ∀ lo : Fin 32,
    ((parcel lo = .short16) ↔ fetchLength lo = 2) ∧
    ((parcel lo = .normal32) ↔ fetchLength lo = 4 ∧ lo.val ≠ 31) ∧
    ((parcel lo = .longer) ↔ lo.val = 31) := by decide

theorem longer_prefix_witness :
    parcel 31 = .longer ∧ fetchLength 31 = 4 := by decide

/-- Native RISC-V >32b encoding prefixes (`bits[4:0] == 5'b11111`) carry no RV64GCV/RVA23
    32-bit major opcode match in `mosaic_decoder.sv`, so every such parcel raises precise
    `EXC_ILLEGAL_INSN` (`mcause = 2`) at `mepc = pc` with zero register or memory writes. -/
structure NativeRetireOutcome where
  illegalTrap : Bool
  mcause : Nat
  mepc : BitVec 64
  regWrite : Bool
  memWrite : Bool
  deriving DecidableEq, Repr

def nativeLongerPrefixRetire (pc : BitVec 64) (lo : Fin 32) : Option NativeRetireOutcome :=
  if parcel lo == .longer then
    some { illegalTrap := true, mcause := 2, mepc := pc, regWrite := false, memWrite := false }
  else none

theorem longer_parcel_traps_illegal_no_side_effects (pc : BitVec 64) :
    nativeLongerPrefixRetire pc ⟨31, by decide⟩ =
      some { illegalTrap := true, mcause := 2, mepc := pc, regWrite := false, memWrite := false } := rfl

/-- Native JALR target formation clears bit 0 (`(rs1 + imm) & ~1`). -/
def jalrTarget (base offset : BitVec 64) : BitVec 64 :=
  (base + offset) &&& ~~~(1 : BitVec 64)

theorem jalr_target_clears_lsb (base offset : BitVec 64) :
    (jalrTarget base offset).getLsbD 0 = false ∧
    ((jalrTarget base offset) ||| ((base + offset) &&& 1)) = base + offset := by
  constructor
  · simp [jalrTarget]
  · ext i hi
    simp only [jalrTarget, BitVec.getElem_or, BitVec.getElem_and, BitVec.getElem_not]
    cases (base + offset)[i] <;> cases (1 : BitVec 64)[i] <;> rfl

/-- VM fetch offers a 128-bit window. Legacy 4-bit `Fin 16` could not express 16;
    upgraded 5-bit `Fin 17` (`0..16`, `consume_len_i[4:0]`) cleanly advances 1..16 bytes. -/
def visibleBytes (queued : Nat) : Nat := min 16 queued

def canConsume4 (queued : Nat) (request : Fin 16) : Prop :=
  request.val ≠ 0 ∧ request.val ≤ queued

theorem full_window_no_single_consume4 :
    visibleBytes 16 = 16 ∧ ∀ request : Fin 16, request.val ≠ visibleBytes 16 := by decide

def canConsume5 (queued : Nat) (request : Fin 17) : Prop :=
  request.val ≠ 0 ∧ request.val ≤ queued

def advanceWindow5 (pc : BitVec 64) (queued : Nat) (request : Fin 17) : BitVec 64 × Nat :=
  if request.val ≠ 0 && request.val ≤ queued then
    (pc + BitVec.ofNat 64 request.val, queued - request.val)
  else (pc, queued)

theorem consumed5_within_window (queued : Nat) (req : Fin 17)
    (h : canConsume5 queued req) : 0 < req.val ∧ req.val ≤ visibleBytes queued := by
  rcases h with ⟨hn, hq⟩
  have hr := req.isLt
  unfold visibleBytes
  omega

theorem full_window_single_consume16 (startPc : BitVec 64) (queued : Nat) (hq : 16 ≤ queued) :
    canConsume5 queued ⟨16, by decide⟩ ∧
    advanceWindow5 startPc queued ⟨16, by decide⟩ = (startPc + 16, queued - 16) := by
  constructor
  · exact ⟨by decide, hq⟩
  · have hcond : ((16 : Nat) != 0 && decide (16 ≤ queued)) = true := by
      simp [hq]
    simp [advanceWindow5, hq]

/-- Explicit 4-way frontend architectural outcome contract:
    `accept(length)` | `needMore` | `illegal` | `preciseFetchFault(cause, faultVa)`. -/
inductive FrontendOutcome where
  | accept (totalLen : Nat)
  | needMore
  | illegal
  | preciseFetchFault (cause : Nat) (faultVa : BitVec 64)
  deriving DecidableEq, Repr

/-- Exact `mosaic_chimera_vm_fetch` + `mosaic_chimera_v2_fe` fault & completion priority:
    - Lead-byte fault (`firstBeatFault` with `validBytes == 0`) faults immediately;
    - Tail-beat cross-page fault (`tailFault` with `validBytes > 0`) faults ONLY when
      the decoder demands bytes beyond `validBytes` (`needMoreBytes == true`), avoiding
      false faults when a shorter instruction completes on the resident executable page! -/
def evalFrontendContract
    (firstBeatFault tailFault needMoreBytes parseAccept parseReject : Bool)
    (totalLen : Nat) (faultCause : Nat) (faultVa : BitVec 64) : FrontendOutcome :=
  if firstBeatFault || (tailFault && needMoreBytes) then
    .preciseFetchFault faultCause faultVa
  else if parseAccept then
    .accept totalLen
  else if needMoreBytes then
    .needMore
  else if parseReject then
    .illegal
  else
    .needMore

theorem tail_fault_suppressed_when_insn_fits (len cause : Nat) (fva : BitVec 64) :
    evalFrontendContract false true false true false len cause fva = .accept len := rfl

theorem tail_fault_precise_when_more_bytes_demanded (len cause : Nat) (fva : BitVec 64) :
    evalFrontendContract false true true false false len cause fva = .preciseFetchFault cause fva := rfl

/-- Bounded multi-chunk streaming continuation (`MAX_STREAM_BYTES = 64`):
    sliding window chunks accumulate total guest length while committing at most once
    at `startPc` and performing zero architectural updates on `illegal` or `preciseFetchFault`. -/
structure ArchCommitState where
  pc : BitVec 64
  retiredCount : Nat
  regWrites : Nat
  memWrites : Nat
  trapCause : Option Nat
  trapEpc : Option (BitVec 64)
  deriving DecidableEq, Repr

def applyFrontendOutcome (s : ArchCommitState) (out : FrontendOutcome)
    (uopRegWrites uopMemWrites : Nat) : ArchCommitState :=
  match out with
  | .accept totalLen =>
    { s with
      pc := s.pc + BitVec.ofNat 64 totalLen,
      retiredCount := s.retiredCount + 1,
      regWrites := s.regWrites + uopRegWrites,
      memWrites := s.memWrites + uopMemWrites,
      trapCause := none,
      trapEpc := none }
  | .needMore => s
  | .illegal =>
    { s with trapCause := some 2, trapEpc := some s.pc }
  | .preciseFetchFault cause _ =>
    { s with trapCause := some cause, trapEpc := some s.pc }

theorem stream_accept_single_retire_and_pc_advance
    (s : ArchCommitState) (c1 c2 rw mw : Nat) :
    let out := FrontendOutcome.accept (c1 + c2)
    let s' := applyFrontendOutcome s out rw mw
    s'.retiredCount = s.retiredCount + 1 ∧
    s'.pc = s.pc + BitVec.ofNat 64 (c1 + c2) := by
  simp [applyFrontendOutcome]

theorem stream_fault_zero_partial_updates
    (s : ArchCommitState) (cause : Nat) (fva : BitVec 64) (rw mw : Nat) :
    let sFault := applyFrontendOutcome s (.preciseFetchFault cause fva) rw mw
    let sIll   := applyFrontendOutcome s .illegal rw mw
    sFault.retiredCount = s.retiredCount ∧ sFault.regWrites = s.regWrites ∧
    sFault.memWrites = s.memWrites ∧ sFault.pc = s.pc ∧ sFault.trapEpc = some s.pc ∧
    sIll.retiredCount = s.retiredCount ∧ sIll.regWrites = s.regWrites ∧
    sIll.memWrites = s.memWrites ∧ sIll.pc = s.pc ∧ sIll.trapCause = some 2 := by
  simp [applyFrontendOutcome]

/-- CAM_MATCH_W is parameterized; this law applies to both the 32- and 64-bit CAM. -/
theorem masked_prefix_determines_match {n : Nat} (x y mask visible : BitVec n)
    (hMask : visible &&& mask = mask) (hPrefix : x &&& visible = y &&& visible) :
    x &&& mask = y &&& mask := by
  calc
    x &&& mask = (x &&& visible) &&& mask := by rw [BitVec.and_assoc, hMask]
    _ = (y &&& visible) &&& mask := by rw [hPrefix]
    _ = y &&& mask := by rw [BitVec.and_assoc, hMask]

/-- Length/mode CAM gate, with entry valid and mode match already true. -/
def camByteHit (window mask pattern : BitVec n) (declared available : Nat) : Bool :=
  decide (0 < declared ∧ declared ≤ 16 ∧ declared ≤ available) && ((window &&& mask) == pattern)

theorem cam_equal_valid_prefix (x y mask pattern visible : BitVec n) (len avail : Nat)
    (inside : visible &&& mask = mask) (same : x &&& visible = y &&& visible) :
    camByteHit x mask pattern len avail = camByteHit y mask pattern len avail := by
  simp only [camByteHit, masked_prefix_determines_match x y mask visible inside same]

theorem unchecked_cam_lookahead :
    ((0 : BitVec 64) &&& 0xff) = (0x100 &&& 0xff) ∧
    camByteHit (0 : BitVec 64) 0x100 0x100 1 1 = false ∧
    camByteHit (0x100 : BitVec 64) 0x100 0x100 1 1 = true := by decide

inductive IntEncoding | u32 | s32 | u64 | s64 deriving DecidableEq, Repr

def maxLebBytes : IntEncoding → Nat
  | .u32 | .s32 => 5
  | .u64 | .s64 => 10

/-- ParseVM's bit slices and replicated sign bit at the width limit. -/
def rtlLast (enc : IntEncoding) (p : Fin 128) : Bool :=
  match enc with
  | .u32 => p.val / 16 == 0
  | .s32 => p.val / 16 == if p.val / 8 % 2 == 1 then 7 else 0
  | .u64 => p.val / 2 == 0
  | .s64 => p.val / 2 == if p.val % 2 == 1 then 63 else 0

/-- WebAssembly binary grammar for the final four or one remaining payload bits. -/
def specLast (enc : IntEncoding) (p : Fin 128) : Bool :=
  match enc with
  | .u32 => p.val < 16
  | .s32 => p.val < 8 || p.val ≥ 120
  | .u64 => p.val < 2
  | .s64 => p.val == 0 || p.val == 127

theorem strict_last_bits_match_spec (enc : IntEncoding) (p : Fin 128) :
    rtlLast enc p = specLast enc p := by
  cases enc <;> revert p <;> decide

inductive Scan | accepted (bytes : Nat) | truncated | malformed deriving Repr, DecidableEq

def Scan.withContinuation : Scan → Scan
  | .accepted n => .accepted (n + 1)
  | .truncated => .truncated
  | .malformed => .malformed

/-- The list contains exactly the visible bytes from the immediate start. This models
    the varint opcode's status and length, independent of the surrounding program budget. -/
def scan (lastOK : Fin 128 → Bool) : Nat → List (Fin 256) → Scan
  | 0, _ => .malformed
  | _ + 1, [] => .truncated
  | fuel + 1, b :: tail =>
    if b.val ≥ 128 then
      if fuel = 0 then .malformed else (scan lastOK fuel tail).withContinuation
    else if fuel = 0 && !lastOK ⟨b.val % 128, Nat.mod_lt _ (by decide)⟩ then
      .malformed
    else .accepted 1

def rtlScan (strict : Bool) (enc : IntEncoding) (bytes : List (Fin 256)) : Scan :=
  scan (fun p => !strict || rtlLast enc p) (maxLebBytes enc) bytes

def specScan (enc : IntEncoding) (bytes : List (Fin 256)) : Scan :=
  scan (specLast enc) (maxLebBytes enc) bytes

theorem strict_status_length_matches (enc : IntEncoding) (bytes : List (Fin 256)) :
    rtlScan true enc bytes = specScan enc bytes := by
  simp only [rtlScan, specScan, Bool.not_true, Bool.false_or]
  have e : rtlLast enc = specLast enc := funext (strict_last_bits_match_spec enc)
  rw [e]

theorem accepted_length_bounds (lastOK : Fin 128 → Bool) (fuel : Nat)
    (bytes : List (Fin 256)) (used : Nat) (h : scan lastOK fuel bytes = .accepted used) :
    0 < used ∧ used ≤ fuel ∧ used ≤ bytes.length := by
  induction fuel generalizing bytes used with
  | zero => simp [scan] at h
  | succ fuel ih =>
    cases bytes with
    | nil => simp [scan] at h
    | cons b tail =>
      simp only [scan] at h
      split at h
      · split at h
        · contradiction
        · cases hrest : scan lastOK fuel tail with
          | malformed => simp [hrest, Scan.withContinuation] at h
          | truncated => simp [hrest, Scan.withContinuation] at h
          | accepted prev =>
            have hp := ih tail prev hrest
            simp [hrest, Scan.withContinuation] at h
            simp [List.length_cons]
            omega
      · split at h
        · contradiction
        · simp at h
          simp [List.length_cons]
          omega

theorem strict_s32_good_and_bad :
    rtlScan true .s32 [0xff,0xff,0xff,0xff,0x07] = .accepted 5 ∧
    rtlScan true .s32 [0x80,0x80,0x80,0x80,0x78] = .accepted 5 ∧
    rtlScan true .s32 [0x80,0x80,0x80,0x80,0x08] = .malformed ∧
    rtlScan false .s32 [0x80,0x80,0x80,0x80,0x08] = .accepted 5 := by decide

theorem u64_and_s64_boundaries :
    rtlScan true .u64 ((List.replicate 9 0xff) ++ [0x01]) = .accepted 10 ∧
    rtlScan true .u64 ((List.replicate 9 0x80) ++ [0x02]) = .malformed ∧
    rtlScan true .s64 ((List.replicate 9 0x80) ++ [0x7f]) = .accepted 10 ∧
    rtlScan true .s64 ((List.replicate 9 0x80) ++ [0x01]) = .malformed ∧
    rtlScan true .s64 (List.replicate 10 0x80) = .malformed ∧
    rtlScan true .s64 (List.replicate 9 0x80) = .truncated := by decide

/-- Mathematical value of exactly one accepted encoding. -/
def lebValue (signed : Bool) : List (Fin 256) → Int
  | [] => 0
  | b :: bs =>
    let p : Int := b.val % 128
    if b.val < 128 then
      if signed && b.val ≥ 64 then p - 128 else p
    else p + 128 * lebValue signed bs

theorem accepted_padding_and_value :
    specScan .u32 [0x83,0x00] = .accepted 2 ∧ lebValue false [0x83,0x00] = 3 ∧
    specScan .s32 [0xff,0x7f] = .accepted 2 ∧ lebValue true [0xff,0x7f] = -1 ∧
    specScan .s32 [0x7f,0x00] = .accepted 1 ∧ lebValue true [0x7f,0x00] = -1 := by decide

/-- Fields physically sliced by mosaic_decoder after the optional compressed expansion. -/
def jalrDecode (word : Nat) : Bool :=
  word % 128 == 0x67 && word / 4096 % 8 == 0

theorem jalr_funct3_and_all_registers (imm : Fin 4096) (rs1 rd : Fin 32) (f : Fin 8) :
    let word := imm.val * 1048576 + rs1.val * 32768 + f.val * 4096 + rd.val * 128 + 0x67
    jalrDecode word = (f.val == 0) ∧
    word / 128 % 32 = rd.val ∧ word / 32768 % 32 = rs1.val ∧
    word / 1048576 = imm.val ∧ word < 2 ^ 32 := by
  let w := imm.val * 1048576 + rs1.val * 32768 + f.val * 4096 + rd.val * 128 + 103
  change jalrDecode w = (f.val == 0) ∧ w / 128 % 32 = rd.val ∧
    w / 32768 % 32 = rs1.val ∧ w / 1048576 = imm.val ∧ w < 4294967296
  have hi := imm.isLt
  have hr := rs1.isLt
  have hd := rd.isLt
  have hf := f.isLt
  have opc : w % 128 = 103 := by dsimp [w]; omega
  have fn : w / 4096 % 8 = f.val := by dsimp [w]; omega
  simp only [jalrDecode, opc, fn, beq_self_eq_true, Bool.true_and, true_and]
  dsimp [w]
  omega

namespace Pack
-- The checker compares this projection against all five signed manifests, pack_compiler,
-- and the dedicated Wasm hardware-lowering routine.
-- BEGIN checked pack fixtures
def riscShift : Nat := 0x18
def riscMask : BitVec 8 := 0xff
def riscMode : Nat := 0x9
def risc00 : String × String × String × Nat := ("emit", "T_R64_NOP", "ALU_ADD", 0x4)
def riscD5 : String × String × String × Nat := ("emit", "T_R64_BRK", "SYS_INTERCEPT", 0x4)
def risc8B : String × String × String × Nat := ("parsevm", "T_R64_VFMACC", "RVV_VFMACC_VV", 0x4)
def risc91 : String × String × String × Nat := ("absent", "", "", 0x0)
def riscFallback : String × Nat := ("REJECT", 0x0)
def cisc90 : String × String × String × Nat := ("emit", "T_CISC_NOP", "ALU_ADD", 0x1)
def cisc0F : String × String × String × Nat := ("cam", "", "", 0x2)
def ciscBsrCamMask : BitVec 64 := 0xffff
def ciscBsrCamPattern : BitVec 64 := 0xbd0f
def ciscBsrCamLen : Nat := 0x3
def ciscBsrCamTarget : String × String × String := ("T_CISC_CLZ", "ALU_CLZ", "64b")
def wasm01 : String × String × String × Nat := ("emit", "T_NOP", "BR_NOP", 0x1)
def wasm6A : String × String × String × Nat := ("emit", "T_I32_ADD", "ALU_ADDW", 0x1)
def wasmConstCam : Nat × Nat × Bool × String := (0xcfd, 0x2, true, "p_fd_const128")
def genericU32 : Nat := 0x41400a
def genericS32 : Nat := 0x51400b
def genericS64 : Nat := 0x72800b
def dedicatedS32 : Nat := 0xd0000a
def dedicatedS64 : Nat := 0xf0000a
def x86Mode : Nat := 0xa
def x86Nop90 : String × String × String × Nat := ("emit", "T_X86_NOP", "ALU_ADD", 0x1)
def x86Evex62 : String × String × String × Nat := ("trap", "", "", 0x1)
def x86Bsr32Spec : String × String × Bool := ("ALU_CLZW", "32b", true)
def x86Add32Spec : String × String × Bool := ("ALU_ADDS", "32b", true)
def a64Mode : Nat := 0xb
def a64NopCam : BitVec 64 × BitVec 64 × String × String × Nat := (0xffffffff, 0xd503201f, "T_A64_NOP", "ALU_ADD", 0x4)
def a64Add8B : String × String × String × Nat := ("parsevm", "T_A64_ADD_X", "ALU_ADD", 0x4)
def a64Addi91 : String × String × String × Nat := ("parsevm", "T_A64_ADDI_X", "ALU_ADD", 0x4)
def outsideCamMasks : Nat × Nat × Nat × Nat × Nat := (0x0, 0x0, 0x0, 0x0, 0x0)
-- END checked pack fixtures

def fixedKey (word : BitVec 32) : BitVec 8 :=
  word.extractLsb' riscShift 8 &&& riscMask

theorem fixed_key_ignores_all_low24 (major : BitVec 8) (rest : BitVec 24) :
    fixedKey (major ++ rest) = major := by
  change (major ++ rest).extractLsb' 24 8 &&& (BitVec.allOnes 8) = major
  rw [BitVec.and_allOnes, BitVec.extractLsb'_append_eq_of_le (by decide : 24 ≤ 24)]
  exact BitVec.extractLsb'_eq_self

/-- Preserved generic fixed-32b pack (`risc64_fixed32_v2`, mode=9) vs dedicated
    standards-aligned ARMv8.2-A A64 pack (`aarch64_v82a_v1`, mode=11). -/
theorem legacy_risc64_preserved :
    riscMode = 9 ∧
    fixedKey 0xD503201F = 0xD5 ∧ riscD5 = ("emit", "T_R64_BRK", "SYS_INTERCEPT", 4) ∧
    fixedKey 0x8B020020 = 0x8B ∧ risc8B = ("parsevm", "T_R64_VFMACC", "RVV_VFMACC_VV", 4) ∧
    fixedKey 0x91000420 = 0x91 ∧ risc91 = ("absent", "", "", 0) ∧
    riscFallback = ("REJECT", 0) := by decide

theorem a64_v82a_resolves_all_audited_conflicts :
    a64Mode = 0x0b ∧ a64Mode ≠ riscMode ∧
    camByteHit (0xD503201F : BitVec 64) a64NopCam.1 a64NopCam.2.1 a64NopCam.2.2.2.2 4 = true ∧
    a64NopCam.2.2.1 = "T_A64_NOP" ∧ a64NopCam.2.2.2.1 = "ALU_ADD" ∧
    fixedKey 0x8B020020 = 0x8B ∧ a64Add8B = ("parsevm", "T_A64_ADD_X", "ALU_ADD", 4) ∧
    fixedKey 0x91000420 = 0x91 ∧ a64Addi91 = ("parsevm", "T_A64_ADDI_X", "ALU_ADD", 4) := by decide

/-- ARMv8.2-A A64 context-sensitive register specifier 31 (`SP -> x31` vs `XZR -> x0`),
    with `X0 -> x28` and `X1..X27 -> x1..x27` strictly injective and disjoint from `x0`/`x31`. -/
def mapA64Reg (allowSp : Bool) (r : Fin 32) : Fin 32 :=
  if r.val == 31 then (if allowSp then ⟨31, by decide⟩ else ⟨0, by decide⟩)
  else if r.val == 0 then ⟨28, by decide⟩
  else r

theorem a64_sp_vs_xzr_and_gpr_injective :
    mapA64Reg true ⟨31, by decide⟩ = ⟨31, by decide⟩ ∧
    mapA64Reg false ⟨31, by decide⟩ = ⟨0, by decide⟩ ∧
    (∀ (s : Bool) (a b : Fin 28),
      mapA64Reg s ⟨a.val, by omega⟩ = mapA64Reg s ⟨b.val, by omega⟩ → a = b) ∧
    (∀ (s : Bool) (a : Fin 28),
      mapA64Reg s ⟨a.val, by omega⟩ ≠ ⟨0, by decide⟩ ∧
      mapA64Reg s ⟨a.val, by omega⟩ ≠ ⟨31, by decide⟩) := by
  refine ⟨by decide, by decide, ?_, ?_⟩
  · intro s a b
    revert s a b
    decide
  · intro s a
    revert s a
    decide

/-- x86-64 `BSR EAX, ECX`: for nonzero 32-bit source, highest set bit index is `31 - clz32(x) = 31 ^^^ clz32(x)`. -/
def bsr32 (x : BitVec 32) : Option Nat :=
  if x = 0 then none else some x.toNat.log2

def clz32 (x : BitVec 32) : Nat :=
  if x = 0 then 32 else 31 - x.toNat.log2

def rtlBsr32 (x : BitVec 32) : Nat :=
  Nat.xor 31 (clz32 x)

def clz64 (x : BitVec 64) : Nat :=
  if x = 0 then 64 else 63 - x.toNat.log2

theorem x86_modern_bsr32_and_legacy_cisc_preserved :
    cisc90 = ("emit", "T_CISC_NOP", "ALU_ADD", 1) ∧ cisc0F.1 = "cam" ∧
    camByteHit (0xC1BD0F : BitVec 64) ciscBsrCamMask ciscBsrCamPattern ciscBsrCamLen 3 = true ∧
    ciscBsrCamTarget = ("T_CISC_CLZ", "ALU_CLZ", "64b") ∧
    x86Mode = 0x0a ∧ x86Nop90 = ("emit", "T_X86_NOP", "ALU_ADD", 1) ∧
    x86Evex62 = ("trap", "", "", 1) ∧
    x86Bsr32Spec = ("ALU_CLZW", "32b", true) ∧
    x86Add32Spec = ("ALU_ADDS", "32b", true) ∧
    bsr32 1 = some 0 ∧ rtlBsr32 1 = 0 ∧ clz64 1 = 63 ∧ bsr32 1 ≠ some (clz64 1) := by
  have hlog : Nat.log2 1 = 0 := Nat.log2_two_pow (n := 0)
  have b : bsr32 1 = some 0 := by simp [bsr32, hlog]
  have r : rtlBsr32 1 = 0 := by simp [rtlBsr32, clz32, hlog]; decide
  have c : clz64 1 = 63 := by simp [clz64, hlog]
  rw [b, r, c]
  decide

theorem rtl_bsr32_exact_on_all_powers_of_two (k : Fin 32) :
    rtlBsr32 ((1 : BitVec 32) <<< k.val) = k.val := by
  have hnz : ((1 : BitVec 32) <<< k.val) ≠ 0 := by revert k; decide
  have hto : ((1 : BitVec 32) <<< k.val).toNat = 2 ^ k.val := by revert k; decide
  have hlog : ((1 : BitVec 32) <<< k.val).toNat.log2 = k.val := by rw [hto, Nat.log2_two_pow]
  unfold rtlBsr32 clz32
  rw [if_neg hnz, hlog]
  clear hnz hto hlog
  revert k
  decide

/-- 32-bit x86 `EAX` and A64 `W`-register writes emit `ALU_ADD_UW rd, rd, x0` (`zext32`),
    zeroing architectural bits `[63:32]` regardless of prior upper-half contents. -/
def zext32Write (raw64 : BitVec 64) : BitVec 64 :=
  BitVec.zeroExtend 64 (raw64.truncate 32)

theorem zext32_clears_upper32 (raw64 : BitVec 64) :
    (zext32Write raw64).extractLsb' 32 32 = 0 ∧
    (zext32Write raw64).truncate 32 = raw64.truncate 32 := by
  constructor
  · ext i hi
    simp [zext32Write]
  · ext i hi
    simp [zext32Write, hi]

/-- Modern x86-64 AVX/AVX2 `YMM0..YMM15` -> RVV `v0..v15` (`LMUL=1`) injective 1:1 mapping
    under `VLEN = 256` (and `XMM0..XMM15 -> v0..v15` under `VLEN = 128`), with `EVEX` (`0x62`)
    absent/trapping on AMD Zen 3+ and Intel Alder Lake N100 / Core Ultra 105UL & 125H. -/
def mapYmmVlen256 (ymm : Fin 16) : Fin 32 := ⟨ymm.val, by omega⟩

theorem ymm_vlen256_injective_and_evex_traps :
    x86Evex62.1 = "trap" ∧
    (∀ a b : Fin 16, mapYmmVlen256 a = mapYmmVlen256 b → a = b) ∧
    (∀ a : Fin 16, (mapYmmVlen256 a).val < 16) := by
  refine ⟨rfl, ?_, ?_⟩
  · intro a b
    revert a b
    decide
  · intro a
    exact a.isLt

theorem all_five_packs_cam_mask_ranges :
    outsideCamMasks = (0, 0, 0, 0, 0) := by decide

theorem wasm_named_routes :
    wasm01 = ("emit", "T_NOP", "BR_NOP", 1) ∧
    wasm6A = ("emit", "T_I32_ADD", "ALU_ADDW", 1) := by decide

/-- Return `(strict, IntEncoding)` from opcode and `cond_mode` bits of `PVM_VARINT7` / `PVM_VARINT7_S`. -/
def lebWordMode (word : Nat) : Option (Bool × IntEncoding) :=
  if word % 16 = 10 || word % 16 = 11 then
    let cmode := word / 2 ^ 20 % 16
    let signed := word % 16 == 11 || cmode % 2 == 1
    let wide := cmode / 2 % 2 == 1
    let kind := if wide then (if signed then .s64 else .u64)
                else (if signed then .s32 else .u32)
    some (cmode / 4 % 2 == 1, kind)
  else none

def scanWord (word : Nat) (bytes : List (Fin 256)) : Option Scan :=
  (lebWordMode word).map (fun cfg => rtlScan cfg.1 cfg.2 bytes)

/-- Both generic `pack_compiler.py` (`genericU32/genericS32/genericS64`) and dedicated
    `emit_wasm_std_chimera_header.py` (`dedicatedS32/dedicatedS64`) now agree 100% on
    width, signedness, and strict terminal high-bit validation. -/
theorem wasm_lowerings_unified_strict :
    lebWordMode genericU32 = some (true, .u32) ∧
    lebWordMode genericS32 = some (true, .s32) ∧
    lebWordMode dedicatedS32 = some (true, .s32) ∧
    lebWordMode genericS64 = some (true, .s64) ∧
    lebWordMode dedicatedS64 = some (true, .s64) ∧
    scanWord genericS64 [0x80,0x80,0x80,0x80,0x80,0x01] = some (.accepted 6) ∧
    scanWord dedicatedS64 [0x80,0x80,0x80,0x80,0x80,0x01] = some (.accepted 6) ∧
    lebValue true [0x80,0x80,0x80,0x80,0x80,0x01] = 34359738368 ∧
    scanWord genericS32 [0x80,0x80,0x80,0x80,0x08] = some .malformed ∧
    scanWord dedicatedS32 [0x80,0x80,0x80,0x80,0x08] = some .malformed ∧
    scanWord genericS64 ((List.replicate 9 0x80) ++ [0x01]) = some .malformed ∧
    scanWord dedicatedS64 ((List.replicate 9 0x80) ++ [0x01]) = some .malformed := by decide

theorem wasm_lowerings_universal_equivalence (bytes : List (Fin 256)) :
    scanWord genericS32 bytes = some (specScan .s32 bytes) ∧
    scanWord dedicatedS32 bytes = some (specScan .s32 bytes) ∧
    scanWord genericS64 bytes = some (specScan .s64 bytes) ∧
    scanWord dedicatedS64 bytes = some (specScan .s64 bytes) := by
  have hs32 := strict_status_length_matches .s32 bytes
  have hs64 := strict_status_length_matches .s64 bytes
  have hg32 : lebWordMode genericS32 = some (true, .s32) := by decide
  have hd32 : lebWordMode dedicatedS32 = some (true, .s32) := by decide
  have hg64 : lebWordMode genericS64 = some (true, .s64) := by decide
  have hd64 : lebWordMode dedicatedS64 = some (true, .s64) := by decide
  simp [scanWord, hg32, hd32, hg64, hd64, hs32, hs64]

/-- Two-chunk streaming reconstruction of 18-byte `v128.const` (`0xfd, 0x0c` + 16 immediate bytes):
    Chunk 0 consumes 10 bytes (`0xfd, 0x0c` + low 64-bit half), slides window by 10, and
    Chunk 1 consumes 8 bytes (high 64-bit half including bytes 16..17), preserving distinct
    `i32x4.extract_lane 3` results (`0` vs `65536`) across identical 16-byte prefixes! -/
def extractI32Lane3FromStream (bytes18 : List (Fin 256)) : Option Nat :=
  if bytes18.length == 18 && bytes18.take 2 == [0xfd, 0x0c] then
    let chunk1 := bytes18.drop 10
    match chunk1 with
    | [_, _, _, _, b12, b13, b14, b15] =>
      some (b12.val + 256 * b13.val + 65536 * b14.val + 16777216 * b15.val)
    | _ => none
  else none

theorem wasm_v128_const_stream18_distinct :
    wasmConstCam = (0x0cfd, 2, true, "p_fd_const128") ∧
    let m0 : List (Fin 256) := [0xfd, 0x0c] ++ List.replicate 14 0 ++ [0x00, 0x00]
    let m1 : List (Fin 256) := [0xfd, 0x0c] ++ List.replicate 14 0 ++ [0x01, 0x00]
    m0.take 16 = m1.take 16 ∧
    m0.length = 18 ∧ m1.length = 18 ∧
    extractI32Lane3FromStream m0 = some 0 ∧
    extractI32Lane3FromStream m1 = some 65536 ∧
    extractI32Lane3FromStream m0 ≠ extractI32Lane3FromStream m1 := by decide

/-- Bounded streaming varint-vector scan for variable-length scalar `br_table` (`16B` & `17B+`). -/
def scanLebVec : Nat → List (Fin 256) → Option Nat
  | 0, _ => some 0
  | k + 1, bytes =>
    match specScan .u32 bytes with
    | .accepted used =>
      match scanLebVec k (bytes.drop used) with
      | some rest => some (used + rest)
      | none => none
    | _ => none

def scanBrTable (bytes : List (Fin 256)) : Option Nat :=
  match bytes with
  | b0 :: tail =>
    if b0.val == 0x0e then
      match specScan .u32 tail with
      | .accepted nLen =>
        let count := (lebValue false (tail.take nLen)).toNat
        match scanLebVec (count + 1) (tail.drop nLen) with
        | some vecBytes =>
          let total := 1 + nLen + vecBytes
          if total ≤ 64 then some total else none
        | none => none
      | _ => none
    else none
  | [] => none

theorem wasm_br_table_16_and_17_accepted :
    scanBrTable ([0x0e, 0x0d] ++ List.replicate 14 0x00) = some 16 ∧
    scanBrTable ([0x0e, 0x0e] ++ List.replicate 15 0x00) = some 17 := by decide

end Pack

/-!
## Wave 25 Chimera-Omni Mechanized Metatheory

Formal bit-level and architectural soundness proofs for the six orthogonal Wave 25
`Chimera-Omni` hardware primitives:
1. Unified 8-bit checkpointed `parse_ustate_q[7:0]` 4-mode state machine (`PRED_SHIFT`,
   `DEFER_BR_1`, `PREFIX_SCALE`, `HDR_STATE`) and O(1) checkpoint/rollback isomorphism;
2. `(PC, sp, parse_ustate)` `Chimera-DµC` non-aliasing & post-fold semantic soundness;
3. `VReg-Window` (`v0..15 -> x8..x23`, `Temp_Acc = x24`, `v16..255 -> Tile-L0`) bijection
   and 8-byte aligned frame-slot isolation;
4. `UOP_TAG_GUARD_EQ` and `UOP_SHAPE_IC_GUARD` non-bypassability & exact guest `PC_k` deopt;
5. `USEQ_LOOP_BOUNDED` (`I16`, `≤ 16` steps) termination & `I08` packet-end truncation safety.
-/
namespace Omni

-- =============================================================================
-- 1. `parse_ustate_q[7:0]` 4-Mode Soundness & Checkpoint Isomorphism
-- =============================================================================

/-- Mode A (`PRED_SHIFT` / Thumb-2 `IT` block): one accepted instruction advances
    `mask[3:0] <= {mask[2:0], 1'b0}` and propagates `mask[3]` into `cond[0]`,
    clearing `parse_ustate_q` to `0` once `mask[3:0]` becomes `0`. -/
def predShiftStep (u : BitVec 8) : BitVec 8 :=
  let mask4 := u.toNat % 16
  if mask4 = 0 then 0
  else
    let newMask := (mask4 * 2) % 16
    if newMask = 0 then 0
    else
      let condHi := (u.toNat / 32) * 32
      let cond0  := (mask4 / 8) % 2
      BitVec.ofNat 8 (condHi + cond0 * 16 + newMask)

def predShiftN : Nat → BitVec 8 → BitVec 8
  | 0, u => u
  | k + 1, u => predShiftN k (predShiftStep u)

/-- Every 8-bit `PRED_SHIFT` state (all 256 bit patterns) unconditionally drains to `0`
    in at most 4 accepted instructions (`IT` block bound). -/
theorem ustate_pred_shift_terminates_le4 (u : BitVec 8) :
    predShiftN 4 u = 0 := by
  revert u
  decide

/-- Exact IT-block length characterization: 1-op (`mask=8`), 2-op (`mask=4/12`),
    3-op (`mask=2/6/10/14`), and 4-op (`odd mask`) drain at their exact step count. -/
theorem ustate_pred_shift_exact_block_lengths (cond : Fin 16) :
    let u1 : BitVec 8 := BitVec.ofNat 8 (cond.val * 16 + 0b1000)
    let u2 : BitVec 8 := BitVec.ofNat 8 (cond.val * 16 + 0b0100)
    let u3 : BitVec 8 := BitVec.ofNat 8 (cond.val * 16 + 0b0010)
    let u4 : BitVec 8 := BitVec.ofNat 8 (cond.val * 16 + 0b0001)
    predShiftN 1 u1 = 0 ∧
    predShiftN 1 u2 ≠ 0 ∧ predShiftN 2 u2 = 0 ∧
    predShiftN 2 u3 ≠ 0 ∧ predShiftN 3 u3 = 0 ∧
    predShiftN 3 u4 ≠ 0 ∧ predShiftN 4 u4 = 0 := by
  revert cond
  decide

/-- 4-slot O(1) checkpoint bank for `parse_ustate_q[7:0]` (matching `CKPT_N = 4`). -/
structure UStateCkptBank where
  spec : BitVec 8
  arch : BitVec 8
  ckpt : Fin 4 → BitVec 8

def saveUStateCkpt (s : UStateCkptBank) (id : Fin 4) : UStateCkptBank :=
  { s with ckpt := fun j => if j = id then s.spec else s.ckpt j }

def applySpecSteps (s : UStateCkptBank) (steps : List (BitVec 8 → BitVec 8)) : UStateCkptBank :=
  { s with spec := steps.foldl (fun acc f => f acc) s.spec }

def rollbackUStateToCkpt (s : UStateCkptBank) (id : Fin 4) : UStateCkptBank :=
  { s with spec := s.ckpt id }

def rollbackUStateToArch (s : UStateCkptBank) : UStateCkptBank :=
  { s with spec := s.arch }

/-- Checkpoint/rollback isomorphism: saving checkpoint `id`, advancing through ANY
    arbitrary sequence of mid-`IT` / prefix / delay-slot speculative transitions,
    and rolling back to `id` (or to `arch` on exception) restores the exact saved
    `parse_ustate_q` value without loss. -/
theorem ustate_ckpt_rollback_isomorphism
    (s : UStateCkptBank) (id : Fin 4) (steps : List (BitVec 8 → BitVec 8)) :
    (rollbackUStateToCkpt (applySpecSteps (saveUStateCkpt s id) steps) id).spec = s.spec ∧
    (rollbackUStateToArch (applySpecSteps s steps)).spec = s.arch := by
  simp [rollbackUStateToCkpt, rollbackUStateToArch, applySpecSteps, saveUStateCkpt]

/-- Mode B (`DEFER_BR_1` / MIPS64 1-slot branch delay): atomic `{branch, delay_slot}`
    macro execution vs precise `EPC = br_pc` recovery on delay-slot fault. -/
structure DeferBrOutcome where
  archRegs : Fin 32 → BitVec 64
  nextPc : BitVec 64
  ustate : BitVec 8
  deferActive : Bool
  trapCause : Option Nat
  trapEpc : Option (BitVec 64)

def execDeferBrMacro
    (regs : Fin 32 → BitVec 64)
    (brPc deferTgt : BitVec 64)
    (brTaken : Bool)
    (slotUpdate : (Fin 32 → BitVec 64) → (Fin 32 → BitVec 64))
    (slotFault : Option Nat) : DeferBrOutcome :=
  match slotFault with
  | some cause =>
    -- AtomicMacro rollback: zero partial commit of branch redirect or delay-slot write;
    -- exact architectural EPC = brPc and deferred ustate cleared on trap entry.
    { archRegs := regs, nextPc := brPc, ustate := 0, deferActive := false,
      trapCause := some cause, trapEpc := some brPc }
  | none =>
    -- Atomic commit of delay-slot effect followed by deferred branch redirect.
    { archRegs := slotUpdate regs,
      nextPc := if brTaken then deferTgt else brPc + 8,
      ustate := 0, deferActive := false,
      trapCause := none, trapEpc := none }

/-- Mode B soundness: fault-free `{branch, delay_slot}` matches exact architectural
    delay-slot commit & target selection while clearing `ustate`; any delay-slot fault
    leaves architectural registers invariant and reports exact `EPC = brPc`. -/
theorem ustate_defer_br1_atomic_equiv_and_fault_epc
    (regs : Fin 32 → BitVec 64) (brPc deferTgt : BitVec 64) (brTaken : Bool)
    (slotUpdate : (Fin 32 → BitVec 64) → (Fin 32 → BitVec 64)) (cause : Nat) :
    let okRes := execDeferBrMacro regs brPc deferTgt brTaken slotUpdate none
    let fltRes := execDeferBrMacro regs brPc deferTgt brTaken slotUpdate (some cause)
    (okRes.archRegs = slotUpdate regs ∧
     okRes.nextPc = (if brTaken then deferTgt else brPc + 8) ∧
     okRes.ustate = 0 ∧ okRes.deferActive = false ∧ okRes.trapCause = none) ∧
    (fltRes.archRegs = regs ∧
     fltRes.nextPc = brPc ∧
     fltRes.ustate = 0 ∧ fltRes.deferActive = false ∧
     fltRes.trapCause = some cause ∧ fltRes.trapEpc = some brPc) := by
  simp [execDeferBrMacro]

/-- Mode C (`PREFIX_SCALE` — x86/JVM `wide`/V8 `Wide`/`ExtraWide`) & Mode D (`HDR_STATE` — P4). -/
def prefixScaleFactor (ustate : BitVec 8) : Nat :=
  match ustate.toNat % 4 with
  | 0 => 1
  | 1 => 2
  | 2 => 4
  | _ => 8

def consumePrefixScale (ustate : BitVec 8) (baseBytes : Nat) : Nat × BitVec 8 :=
  (baseBytes * prefixScaleFactor ustate, 0)

def p4HdrTransition (state : BitVec 8) (proto : BitVec 16) : BitVec 8 :=
  if state == 0x3F || state == 0xFF then state
  else if state == 0x00 then
    if proto == 0x0800 then 0x10      -- IPv4
    else if proto == 0x8100 then 0x11 -- 802.1Q VLAN
    else if proto == 0x86DD then 0x12 -- IPv6
    else if proto == 0x8847 then 0x13 -- MPLS
    else 0xFF                         -- Reject
  else if state == 0x11 then
    if proto == 0x0800 then 0x10
    else if proto == 0x86DD then 0x12
    else 0xFF
  else if state == 0x10 || state == 0x12 then
    if proto == 17 then 0x20          -- UDP
    else if proto == 6 then 0x21      -- TCP
    else if proto == 43 then 0x18     -- SRv6
    else 0xFF
  else if state == 0x18 then
    if proto == 6 then 0x21
    else if proto == 17 then 0x20
    else 0xFF
  else if state == 0x20 || state == 0x21 then
    0x3F                              -- HDR_ACCEPT
  else
    0xFF

/-- Mode C (`PREFIX_SCALE`) strictly scales operands by `1x/2x/4x/8x` and resets `ustate`
    to `0`; Mode D (`HDR_STATE`) has absorbing `HDR_ACCEPT (0x3F)` / `HDR_REJECT (0xFF)`
    states and deterministically parses ETH->VLAN->IPv6->UDP->Accept & ETH->IPv6->SRv6->TCP->Accept. -/
theorem ustate_mode_cd_deterministic_and_bounded (u : BitVec 8) (baseBytes : Nat)
    (proto : BitVec 16) :
    let (scaled, uNext) := consumePrefixScale u baseBytes
    baseBytes ≤ scaled ∧ scaled ≤ 8 * baseBytes ∧ uNext = 0 ∧
    p4HdrTransition 0x3F proto = 0x3F ∧
    p4HdrTransition 0xFF proto = 0xFF ∧
    p4HdrTransition (p4HdrTransition (p4HdrTransition (p4HdrTransition 0x00 0x8100) 0x86DD) 17) 0 = 0x3F ∧
    p4HdrTransition (p4HdrTransition (p4HdrTransition (p4HdrTransition 0x00 0x86DD) 43) 6) 0 = 0x3F := by
  have hsf : 1 ≤ prefixScaleFactor u ∧ prefixScaleFactor u ≤ 8 := by
    revert u; decide
  refine ⟨?_, ?_, rfl, by simp [p4HdrTransition], by simp [p4HdrTransition], by decide, by decide⟩
  · simpa [consumePrefixScale] using Nat.le_mul_of_pos_right baseBytes (by omega : 0 < prefixScaleFactor u)
  · calc baseBytes * prefixScaleFactor u ≤ baseBytes * 8 := Nat.mul_le_mul_left baseBytes hsf.2
      _ = 8 * baseBytes := Nat.mul_comm baseBytes 8

-- =============================================================================
-- 2. `(PC, sp, parse_ustate)` `Chimera-DµC` Lookup Soundness Theorem
-- =============================================================================

/-- Full `Chimera-DµC` lookup tag key (includes `parse_ustate` alongside `pc`, `sp`,
    `mode`, `vmid`, and `asid`). -/
structure DucKey where
  pc : BitVec 64
  sp : Fin 17
  ustate : BitVec 8
  mode : BitVec 8
  vmid : BitVec 8
  asid : BitVec 16
  deriving DecidableEq, Repr

structure DucEntry (State : Type) where
  valid : Bool
  key : DucKey
  exitSp : Fin 17
  exitUstate : BitVec 8
  sem : State → State

def ducEntryMatches {State : Type} (q : DucKey) (e : DucEntry State) : Bool :=
  e.valid && (e.key == q)

def ducLookup {State : Type} (q : DucKey) : List (DucEntry State) → Option (DucEntry State)
  | [] => none
  | e :: rest => if ducEntryMatches q e then some e else ducLookup q rest

/-- Two `Chimera-DµC` keys at the exact same guest `PC`, `sp`, `mode`, `vmid`, and `asid`
    but different `parse_ustate` NEVER alias, so an entry cached under `u1` can never
    satisfy a lookup under `u2 ≠ u1`. -/
theorem duc_distinct_ustate_never_aliases {State : Type}
    (pc : BitVec 64) (sp : Fin 17) (u1 u2 mode vmid : BitVec 8) (asid : BitVec 16)
    (hne : u1 ≠ u2) (e : DucEntry State)
    (he : e.key = { pc := pc, sp := sp, ustate := u1, mode := mode, vmid := vmid, asid := asid }) :
    let q : DucKey := { pc := pc, sp := sp, ustate := u2, mode := mode, vmid := vmid, asid := asid }
    ducEntryMatches q e = false := by
  intro q
  simp only [ducEntryMatches, he, Bool.and_eq_false_iff, beq_eq_false_iff_ne]
  right
  intro heq
  exact hne (congrArg DucKey.ustate heq)

/-- Well-formedness invariant: every valid `Chimera-DµC` entry carries the exact post-fold
    superblock semantics `coldEval` for its own `(PC, sp, parse_ustate)` key. -/
def ducCacheSound {State : Type}
    (coldEval : DucKey → (State → State) × Fin 17 × BitVec 8)
    (cache : List (DucEntry State)) : Prop :=
  ∀ e ∈ cache, e.valid = true →
    e.sem = (coldEval e.key).1 ∧
    e.exitSp = (coldEval e.key).2.1 ∧
    e.exitUstate = (coldEval e.key).2.2

/-- `Chimera-DµC` lookup soundness: whenever a lookup on a sound cache hits for query `q`,
    the returned entry matches `q` (exact `PC`, `sp`, `parse_ustate`, `mode`, `vmid`, `asid`)
    and produces the exact post-fold semantics and exit `(sp, ustate)` of the cold path. -/
theorem duc_lookup_soundness {State : Type}
    (coldEval : DucKey → (State → State) × Fin 17 × BitVec 8)
    (cache : List (DucEntry State)) (q : DucKey) (e : DucEntry State)
    (hsound : ducCacheSound coldEval cache)
    (hhit : ducLookup q cache = some e) :
    e.valid = true ∧ e.key = q ∧
    e.sem = (coldEval q).1 ∧
    e.exitSp = (coldEval q).2.1 ∧
    e.exitUstate = (coldEval q).2.2 := by
  induction cache with
  | nil => simp [ducLookup] at hhit
  | cons hd tl ih =>
    simp only [ducLookup] at hhit
    cases hm : ducEntryMatches q hd with
    | true =>
      rw [hm] at hhit
      simp only [ite_true, Option.some.injEq] at hhit
      subst hhit
      simp only [ducEntryMatches, Bool.and_eq_true, beq_iff_eq] at hm
      rcases hm with ⟨hv, hkey⟩
      have hspec := hsound hd (List.Mem.head tl) hv
      rw [hkey] at hspec
      exact ⟨hv, hkey, hspec⟩
    | false =>
      rw [hm] at hhit
      simp only [Bool.false_eq_true, ite_false] at hhit
      have htl : ducCacheSound coldEval tl :=
        fun x hx hv => hsound x (List.Mem.tail hd hx) hv
      exact ih htl hhit

-- =============================================================================
-- 3. `VReg-Window` Bijection & Frame Isolation Theorem
-- =============================================================================

/-- Target location mapped by Stage-2 `VReg-Window` for `v_idx ∈ 0..255`:
    - `v_idx < 16`  -> physical GPR `x8..x23` (`0` cycle, disjoint from `x0..x7` and `Temp_Acc = x24`)
    - `v_idx ≥ 16`  -> 8-byte aligned `Tile-L0` frame slot `[frameBase + 8 * v_idx]`. -/
inductive VRegTarget where
  | prf (reg : Fin 32)
  | tileL0 (addr : BitVec 64)
  deriving DecidableEq, Repr

def tempAccReg : Fin 32 := ⟨24, by decide⟩

def mapVRegWindow (frameBase : BitVec 64) (vIdx : Fin 256) : VRegTarget :=
  if h : vIdx.val < 16 then
    .prf ⟨8 + vIdx.val, by omega⟩
  else
    .tileL0 (frameBase + BitVec.ofNat 64 (8 * vIdx.val))

/-- Hot window (`v_idx < 16`) maps injectively into `x8..x23`, strictly disjoint from
    reserved `x0..x7` and `Temp_Acc = x24` (and `x25..x31`). -/
theorem vreg_window_hot16_injective_and_disjoint (frameBase : BitVec 64) :
    (∀ a : Fin 256, a.val < 16 →
      ∃ r : Fin 32, mapVRegWindow frameBase a = .prf r ∧
        8 ≤ r.val ∧ r.val ≤ 23 ∧ r ≠ tempAccReg) ∧
    (∀ a b : Fin 256, a.val < 16 → b.val < 16 →
      mapVRegWindow frameBase a = mapVRegWindow frameBase b → a = b) := by
  constructor
  · intro a ha
    refine ⟨⟨8 + a.val, by omega⟩, ?_, by dsimp; omega, by dsimp; omega, ?_⟩
    · simp [mapVRegWindow, ha]
    · intro heq
      have hv := congrArg Fin.val heq
      simp [tempAccReg] at hv
      omega
  · intro a b ha hb heq
    simp [mapVRegWindow, ha, hb] at heq
    exact Fin.ext (by omega)

/-- Spill tier (`v_idx ≥ 16`) maps injectively into distinct 8-byte aligned `Tile-L0`
    addresses `[frameBase + 8 * v_idx]` with strictly non-overlapping 8-byte slots. -/
theorem vreg_window_spill_aligned_and_non_overlapping
    (frameBase : BitVec 64)
    (hAlign : frameBase.toNat % 8 = 0)
    (hNoWrap : frameBase.toNat + 2048 < 2 ^ 64) :
    (∀ a : Fin 256, 16 ≤ a.val →
      ∃ addr : BitVec 64, mapVRegWindow frameBase a = .tileL0 addr ∧
        addr.toNat = frameBase.toNat + 8 * a.val ∧
        addr.toNat % 8 = 0) ∧
    (∀ a b : Fin 256, 16 ≤ a.val → 16 ≤ b.val → a ≠ b →
      ∀ addrA addrB : BitVec 64,
        mapVRegWindow frameBase a = .tileL0 addrA →
        mapVRegWindow frameBase b = .tileL0 addrB →
        addrA.toNat + 8 ≤ addrB.toNat ∨ addrB.toNat + 8 ≤ addrA.toNat) := by
  have hAddrVal : ∀ x : Fin 256, (frameBase + BitVec.ofNat 64 (8 * x.val)).toNat = frameBase.toNat + 8 * x.val := by
    intro x
    have hx := x.isLt
    rw [BitVec.toNat_add, BitVec.toNat_ofNat]
    have h1 : 8 * x.val < 2 ^ 64 := by omega
    rw [Nat.mod_eq_of_lt h1]
    exact Nat.mod_eq_of_lt (by omega)
  constructor
  · intro a ha
    have hnot : ¬ a.val < 16 := by omega
    refine ⟨frameBase + BitVec.ofNat 64 (8 * a.val), ?_, hAddrVal a, ?_⟩
    · simp [mapVRegWindow, hnot]
    · rw [hAddrVal a]
      omega
  · intro a b ha hb hne addrA addrB hA hB
    have hna : ¬ a.val < 16 := by omega
    have hnb : ¬ b.val < 16 := by omega
    simp [mapVRegWindow, hna] at hA
    simp [mapVRegWindow, hnb] at hB
    subst hA; subst hB
    rw [hAddrVal a, hAddrVal b]
    have hneVal : a.val ≠ b.val := fun h => hne (Fin.ext h)
    omega

/-- Global bijection/injectivity of `VReg-Window` across all 256 virtual registers
    for ANY 64-bit frame base (even mod `2^64`): no hot register ever collides with
    a `Tile-L0` spill slot and no two distinct virtual registers share a target. -/
theorem vreg_window_global_injective
    (frameBase : BitVec 64)
    (a b : Fin 256)
    (heq : mapVRegWindow frameBase a = mapVRegWindow frameBase b) :
    a = b := by
  by_cases ha : a.val < 16 <;> by_cases hb : b.val < 16
  · simp [mapVRegWindow, ha, hb] at heq
    exact Fin.ext (by omega)
  · simp [mapVRegWindow, ha, hb] at heq
  · simp [mapVRegWindow, ha, hb] at heq
  · simp [mapVRegWindow, ha, hb] at heq
    have haLt := a.isLt
    have hbLt := b.isLt
    have hNat := congrArg BitVec.toNat heq
    simp only [BitVec.toNat_ofNat] at hNat
    rw [Nat.mod_eq_of_lt (by omega), Nat.mod_eq_of_lt (by omega)] at hNat
    exact Fin.ext (by omega)

-- =============================================================================
-- 4. `UOP_TAG_GUARD_EQ` & `UOP_SHAPE_IC_GUARD` Non-Bypassability Theorem
-- =============================================================================

structure GuardArchState where
  pc : BitVec 64
  gpr : Fin 32 → BitVec 64
  mem : BitVec 64 → BitVec 64
  sqReleased : Nat
  deoptCause : Option Nat
  deoptTval : Option Nat
  deoptEpc : Option (BitVec 64)

def evalTagGuardEq (rs1Val maskImm expectImm : BitVec 64) : Bool :=
  (rs1Val &&& maskImm) == expectImm

def evalShapeIcGuard (mem : BitVec 64 → BitVec 64) (objPtr shapeOff expectShape : BitVec 64) : Bool :=
  mem (objPtr + shapeOff) == expectShape

def execGuardedAtomicMacro
    (s : GuardArchState)
    (guestPcK : BitVec 64)
    (guardPass : Bool)
    (deoptId : Nat)
    (bodyCommit : GuardArchState → GuardArchState) : GuardArchState :=
  if guardPass then
    let s' := bodyCommit s
    { s' with deoptCause := none, deoptTval := none, deoptEpc := none }
  else
    -- Non-bypassable ROB-head deoptimization: zero GPR write, zero memory write,
    -- zero store-queue release, exact guest PC_k in sepc, scause=22, stval=deopt_id.
    { s with deoptCause := some 22, deoptTval := some deoptId, deoptEpc := some guestPcK }

/-- `UOP_TAG_GUARD_EQ` non-bypassability: whenever `(rs1 & mask_imm) ≠ expect_imm`,
    committed GPRs, architectural memory, and store-queue release counter remain
    strictly invariant (zero speculative leak) and deopt reports `scause = 22`,
    `stval = deoptId`, `sepc = guestPcK`. -/
theorem tag_guard_eq_non_bypassable
    (s : GuardArchState) (guestPcK rs1Val maskImm expectImm : BitVec 64)
    (deoptId : Nat) (bodyCommit : GuardArchState → GuardArchState)
    (hFail : (rs1Val &&& maskImm) ≠ expectImm) :
    let out := execGuardedAtomicMacro s guestPcK (evalTagGuardEq rs1Val maskImm expectImm) deoptId bodyCommit
    out.gpr = s.gpr ∧ out.mem = s.mem ∧ out.sqReleased = s.sqReleased ∧ out.pc = s.pc ∧
    out.deoptCause = some 22 ∧ out.deoptTval = some deoptId ∧ out.deoptEpc = some guestPcK := by
  have hFalse : evalTagGuardEq rs1Val maskImm expectImm = false := by
    simp [evalTagGuardEq, hFail]
  simp [execGuardedAtomicMacro, hFalse]

/-- `UOP_SHAPE_IC_GUARD` non-bypassability & pass soundness: if `mem[obj + shape_off] ≠ expect_shape`,
    all committed architectural state and store-queue release remain strictly invariant with
    exact deopt `scause = 22, sepc = guestPcK`; if equal, the body commits cleanly with no trap. -/
theorem shape_ic_guard_non_bypassable_and_pass_sound
    (s : GuardArchState) (guestPcK objPtr shapeOff expectShape : BitVec 64)
    (deoptId : Nat) (bodyCommit : GuardArchState → GuardArchState) :
    (s.mem (objPtr + shapeOff) ≠ expectShape →
      let out := execGuardedAtomicMacro s guestPcK (evalShapeIcGuard s.mem objPtr shapeOff expectShape) deoptId bodyCommit
      out.gpr = s.gpr ∧ out.mem = s.mem ∧ out.sqReleased = s.sqReleased ∧ out.pc = s.pc ∧
      out.deoptCause = some 22 ∧ out.deoptTval = some deoptId ∧ out.deoptEpc = some guestPcK) ∧
    (s.mem (objPtr + shapeOff) = expectShape →
      let out := execGuardedAtomicMacro s guestPcK (evalShapeIcGuard s.mem objPtr shapeOff expectShape) deoptId bodyCommit
      out.gpr = (bodyCommit s).gpr ∧ out.mem = (bodyCommit s).mem ∧
      out.sqReleased = (bodyCommit s).sqReleased ∧ out.deoptCause = none) := by
  constructor
  · intro hFail
    have hFalse : evalShapeIcGuard s.mem objPtr shapeOff expectShape = false := by
      simp [evalShapeIcGuard, hFail]
    simp [execGuardedAtomicMacro, hFalse]
  · intro hOk
    have hTrue : evalShapeIcGuard s.mem objPtr shapeOff expectShape = true := by
      simp [evalShapeIcGuard, hOk]
    simp [execGuardedAtomicMacro, hTrue]

-- =============================================================================
-- 5. `USEQ_LOOP_BOUNDED` Termination (`I16`) & `I08` Packet-End Truncation Safety
-- =============================================================================

/-- One step of the 16-bit register-list `ctz` bit-scanner (`loop_bitmask`): clears the
    lowest set bit `mask &&& (mask - 1)`. -/
def clearLowestBit (m : Nat) : Nat :=
  if m = 0 then 0 else m &&& (m - 1)

def bitmaskScanN : Nat → Nat → Nat
  | 0, m => m
  | k + 1, m => bitmaskScanN k (clearLowestBit m)

/-- Bitwise count of set bits in the low `w` bits of `m`. -/
def popcountW : Nat → Nat → Nat
  | 0, _ => 0
  | w + 1, m => (m % 2) + popcountW w (m / 2)

private theorem popcountW_zero_iff (w m : Nat) (hLt : m < 2 ^ w) :
    popcountW w m = 0 ↔ m = 0 := by
  induction w generalizing m with
  | zero =>
    simp [popcountW]
    omega
  | succ w ih =>
    simp only [popcountW]
    have hHalf : m / 2 < 2 ^ w := by
      rw [Nat.pow_succ] at hLt
      omega
    have hih := ih (m / 2) hHalf
    constructor
    · intro h
      have h0 : m % 2 = 0 := by omega
      have h1 : popcountW w (m / 2) = 0 := by omega
      have h2 : m / 2 = 0 := hih.mp h1
      omega
    · intro hm
      subst hm
      simp [hih.mpr rfl]

private theorem clearLowestBit_popcount_lt (w m : Nat) (hPos : 0 < m) (hLt : m < 2 ^ w) :
    popcountW w (m &&& (m - 1)) + 1 = popcountW w m ∧ (m &&& (m - 1)) < 2 ^ w := by
  induction w generalizing m with
  | zero =>
    simp at hLt; omega
  | succ w ih =>
    have hHalfLt : m / 2 < 2 ^ w := by rw [Nat.pow_succ] at hLt; omega
    by_cases hOdd : m % 2 = 1
    · have hSub : (m - 1) / 2 = m / 2 := by omega
      have hSubMod : (m - 1) % 2 = 0 := by omega
      have hAndMod : (m &&& (m - 1)) % 2 = 0 := by
        rw [Nat.and_mod_two_pow (n := 1)]
        simp [hOdd, hSubMod]
      have hAndDiv : (m &&& (m - 1)) / 2 = m / 2 := by
        rw [Nat.and_div_two_pow (n := 1)]
        simp [hSub, Nat.and_self]
      constructor
      · simp only [popcountW, hAndMod, hAndDiv, hOdd]
        omega
      · rw [Nat.pow_succ]; omega
    · have hEven : m % 2 = 0 := by omega
      have hHalfPos : 0 < m / 2 := by omega
      have hSubDiv : (m - 1) / 2 = m / 2 - 1 := by omega
      have hSubMod : (m - 1) % 2 = 1 := by omega
      have hAndMod : (m &&& (m - 1)) % 2 = 0 := by
        rw [Nat.and_mod_two_pow (n := 1)]
        simp [hEven, hSubMod]
      have hAndDiv : (m &&& (m - 1)) / 2 = (m / 2) &&& (m / 2 - 1) := by
        rw [Nat.and_div_two_pow (n := 1)]
        simp [hSubDiv]
      have hRec := ih (m / 2) hHalfPos hHalfLt
      constructor
      · simp only [popcountW, hAndMod, hAndDiv, hEven]
        omega
      · rw [Nat.pow_succ]; omega

private theorem popcountW_le_w (w m : Nat) : popcountW w m ≤ w := by
  induction w generalizing m with
  | zero => simp [popcountW]
  | succ w ih =>
    simp only [popcountW]
    have := ih (m / 2)
    omega

private theorem bitmaskScanN_terminates_by_popcount (k w m : Nat) (hLt : m < 2 ^ w)
    (hFuel : popcountW w m ≤ k) : bitmaskScanN k m = 0 := by
  induction k generalizing m with
  | zero =>
    have hp0 : popcountW w m = 0 := by omega
    exact (popcountW_zero_iff w m hLt).mp hp0
  | succ k ih =>
    by_cases hm : m = 0
    · subst hm
      simp [bitmaskScanN, clearLowestBit]
      exact ih 0 hLt (by rw [(popcountW_zero_iff w 0 hLt).mpr rfl]; omega)
    · have hPos : 0 < m := by omega
      have hStep := clearLowestBit_popcount_lt w m hPos hLt
      simp only [bitmaskScanN, clearLowestBit, hm, ite_false]
      exact ih (m &&& (m - 1)) hStep.2 (by omega)

/-- Bounded `loop_tile_mac` hardware micro-sequencer step count (clamped to `1..16`). -/
def tileMacBoundedSteps (reqIters : Nat) : Nat :=
  min reqIters 16

/-- `I16` `USEQ_LOOP_BOUNDED` termination theorem:
    1. Every 16-bit `loop_bitmask` register mask (`0..65535`, e.g., Thumb-2 `PUSH/POP/LDM/STM`)
       unconditionally drains to `0` in `≤ 16` steps;
    2. Every `loop_tile_mac` micro-sequence terminates in `≤ 16` steps. -/
theorem useq_loop_bounded_terminates_le16 (mask : BitVec 16) (tileIters : Nat) :
    bitmaskScanN 16 mask.toNat = 0 ∧ tileMacBoundedSteps tileIters ≤ 16 := by
  constructor
  · exact bitmaskScanN_terminates_by_popcount 16 16 mask.toNat mask.isLt (popcountW_le_w 16 mask.toNat)
  · exact Nat.min_le_right tileIters 16

/-- `I08` Packet-buffer mode (`pkt_buf_mode_en = 1`): visible window bytes are capped
    simultaneously by the 16-byte fetch window AND remaining `pktLen - pktOffset`. -/
def pktVisibleBytes (pktLen pktOffset : Nat) : Nat :=
  min 16 (pktLen - pktOffset)

def pktExtractChecked (pktLen pktOffset readOff readLen : Nat) : Option (Nat × Nat) :=
  if 0 < readLen ∧ readOff + readLen ≤ pktVisibleBytes pktLen pktOffset then
    some (pktOffset + readOff, readLen)
  else
    none

/-- `I08` Packet-End Truncation Safety Theorem:
    1. Every accepted packet-mode field extraction strictly satisfies `start + len ≤ pktLen`
       and `readOff + len ≤ 16` (zero out-of-bounds read past packet end or fetch window);
    2. Any extraction demanding bytes past `pktLen` fails closed (`none` -> `FAULT_PARSE_TRUNCATED`). -/
theorem i08_packet_end_truncation_safety
    (pktLen pktOffset readOff readLen : Nat) :
    (∀ start len, pktExtractChecked pktLen pktOffset readOff readLen = some (start, len) →
      start + len ≤ pktLen ∧ readOff + len ≤ 16 ∧ 0 < len) ∧
    (pktLen < pktOffset + readOff + readLen →
      pktExtractChecked pktLen pktOffset readOff readLen = none) := by
  constructor
  · intro start len hSome
    simp only [pktExtractChecked, pktVisibleBytes] at hSome
    split at hSome
    · rename_i hCond
      simp only [Option.some.injEq, Prod.mk.injEq] at hSome
      rcases hSome with ⟨rfl, rfl⟩
      omega
    · contradiction
  · intro hOob
    simp only [pktExtractChecked, pktVisibleBytes]
    split
    · rename_i hCond
      omega
    · rfl

-- =============================================================================
-- 6. Unified R16 Transactional Switch Formal Model (`COLD_SHADOW_BANK_EN`)
--    Mainline (A/B Cold Shadow + Dual-Slot Warm `Chimera-DµC` + CRC-32C/Count +
--    `m2_wbq_busy` + `mchimera_cfg_lock`) & Nano (Phase-1 Prevalidate +
--    Fail-Closed `LOADING`/`PACK_INVALID`)
-- =============================================================================

/-- Cold-table storage domains subject to transactional hot-load programming
    (`LUT`, `PVM`, `TPL`, `CAM`, `LUT_CTRL`). -/
inductive ColdDomain where
  | lut
  | pvm
  | tpl
  | cam
  | lutCtrl
  deriving DecidableEq, Repr

/-- Unified cold-table address `(domain, entry index)`. -/
structure ColdAddr where
  dom : ColdDomain
  idx : Nat
  deriving DecidableEq, Repr

/-- Banked cold-decode table state mapping addresses to 64-bit configuration words. -/
abbrev ColdTable := ColdAddr → BitVec 64

/-- Update a single cold-table entry at `addr` with `val`. -/
def coldTableWrite (tbl : ColdTable) (addr : ColdAddr) (val : BitVec 64) : ColdTable :=
  fun a => if a = addr then val else tbl a

/-- Dual-slot warm `Chimera-DµC` entry tagged with physical slot (`bank : Bool`)
    and `packHash` so A↔B bank switches preserve idle-slot warmth while preventing
    stale entries from ever matching a new or replaced pack. -/
structure R16DucEntry (State : Type) where
  valid : Bool
  slot : Bool
  packHash : BitVec 32
  key : DucKey
  sem : State → State
  exitSp : Fin 17
  exitUstate : BitVec 8

/-- Full R16 transactional hot-load controller state parameterized by
    `coldShadowEn` (`true` = Mainline A/B Cold-Shadow, `false` = Nano single-bank). -/
structure R16State (State : Type) where
  coldShadowEn : Bool
  activeBank : Bool
  bankTables : Bool → ColdTable
  activePackHash : BitVec 32
  activeValid : Bool
  loading : Bool
  cfgLock : Bool
  wbqBusy : Bool
  stagedPackHash : BitVec 32
  stagedWords : List (BitVec 64)
  expectedCount : Nat
  expectedCrc : BitVec 32
  ducCache : List (R16DucEntry State)

/-- Transactional R16 configuration operations issued via MMIO/XCMD. -/
inductive R16Op where
  | prevalidate (hdrOk : Bool)
  | beginLoad (newHash : BitVec 32) (expCnt : Nat) (expCrc : BitVec 32)
  | writeCold (addr : ColdAddr) (val : BitVec 64)
  | abortLoad
  | commitLoad
  | setWbqBusy (busy : Bool)
  | lockCfg
  deriving DecidableEq, Repr

/-- Active decode always reads from `st.bankTables st.activeBank`. -/
def r16ActiveTable {State : Type} (st : R16State State) : ColdTable :=
  st.bankTables st.activeBank

/-- Shadow bank is strictly the complement of `st.activeBank`. -/
def r16ShadowBank {State : Type} (st : R16State State) : Bool :=
  !st.activeBank

/-- Exact hardware commit precondition gate (`R16`):
    active load in progress, config unlocked, `m2_wbq` drained (`!wbqBusy`),
    exact staged word count match, and exact rolling CRC-32C digest match. -/
def r16CommitAllowed {State : Type} (crc32c : List (BitVec 64) → BitVec 32)
    (st : R16State State) : Bool :=
  st.loading && !st.cfgLock && !st.wbqBusy &&
  (st.stagedWords.length == st.expectedCount) &&
  (crc32c st.stagedWords == st.expectedCrc)

/-- Selective dual-slot `Chimera-DµC` invalidation on slot activation:
    invalidates entries in `targetSlot` whose `packHash ≠ newHash`, while
    preserving entries in `targetSlot` matching `newHash` AND all entries in
    the alternate slot `!targetSlot` (zero-flush A↔B warm retention). -/
def r16InvalidateSlotMismatch {State : Type} (targetSlot : Bool) (newHash : BitVec 32)
    (cache : List (R16DucEntry State)) : List (R16DucEntry State) :=
  cache.map fun e =>
    if e.slot == targetSlot && e.packHash != newHash then
      { e with valid := false }
    else
      e

/-- Full `Chimera-DµC` invalidation (used on Nano single-bank load entry). -/
def r16InvalidateAllDuc {State : Type} (cache : List (R16DucEntry State)) :
    List (R16DucEntry State) :=
  cache.map fun e => { e with valid := false }

/-- Single-step R16 state transition parameterized by any deterministic `crc32c`
    digest function. -/
def r16Step {State : Type} (crc32c : List (BitVec 64) → BitVec 32)
    (st : R16State State) (op : R16Op) : R16State State :=
  match op with
  | .prevalidate _ =>
      -- Phase-1 manifest/header check never mutates active tables, bank, or activeValid.
      st
  | .beginLoad newHash expCnt expCrc =>
      if st.cfgLock then
        st
      else if st.coldShadowEn then
        { st with
          loading := true
          stagedPackHash := newHash
          stagedWords := []
          expectedCount := expCnt
          expectedCrc := expCrc }
      else
        -- Nano (`COLD_SHADOW_BANK_EN = 0`): fail closed immediately before single-bank overwrite.
        { st with
          activeValid := false
          loading := true
          stagedPackHash := newHash
          stagedWords := []
          expectedCount := expCnt
          expectedCrc := expCrc
          ducCache := r16InvalidateAllDuc st.ducCache }
  | .writeCold addr val =>
      if st.loading && !st.cfgLock then
        let dstBank := if st.coldShadowEn then !st.activeBank else st.activeBank
        { st with
          bankTables := fun b =>
            if b = dstBank then coldTableWrite (st.bankTables b) addr val else st.bankTables b
          stagedWords := st.stagedWords ++ [val] }
      else
        st
  | .abortLoad =>
      if st.coldShadowEn then
        { st with loading := false, stagedWords := [] }
      else
        -- Nano single-bank abort stays fail-closed (`PACK_INVALID`) if load was entered.
        { st with
          activeValid := if st.loading then false else st.activeValid
          loading := false
          stagedWords := [] }
  | .commitLoad =>
      if r16CommitAllowed crc32c st then
        if st.coldShadowEn then
          let nextBank := !st.activeBank
          { st with
            activeBank := nextBank
            activePackHash := st.stagedPackHash
            activeValid := true
            loading := false
            stagedWords := []
            ducCache := r16InvalidateSlotMismatch nextBank st.stagedPackHash st.ducCache }
        else
          { st with
            activePackHash := st.stagedPackHash
            activeValid := true
            loading := false
            stagedWords := []
            ducCache := r16InvalidateSlotMismatch st.activeBank st.stagedPackHash st.ducCache }
      else
        -- Rejected commit (`CRC`/count mismatch, `wbqBusy`, `cfgLock`, or not loading):
        -- Mainline preserves Pack A untouched; Nano stays fail-closed (`PACK_INVALID`).
        if st.coldShadowEn then
          st
        else
          { st with activeValid := if st.loading then false else st.activeValid }
  | .setWbqBusy busy =>
      { st with wbqBusy := busy }
  | .lockCfg =>
      { st with cfgLock := true }

/-- Multi-step execution of a sequence of R16 operations. -/
def r16Run {State : Type} (crc32c : List (BitVec 64) → BitVec 32)
    (st : R16State State) : List R16Op → R16State State
  | [] => st
  | op :: rest => r16Run crc32c (r16Step crc32c st op) rest

/-- Predicate characterizing operations that do NOT execute a valid commit
    (arbitrary prevalidations, load starts, conflicting cold writes across
    LUT/PVM/TPL/CAM/LUT_CTRL, aborts, WBQ toggles, config locks, or rejected commits). -/
def r16NonCommittingTrace {State : Type} (crc32c : List (BitVec 64) → BitVec 32) :
    R16State State → List R16Op → Prop
  | _, [] => True
  | st, op :: rest =>
      (op = .commitLoad → r16CommitAllowed crc32c st = false) ∧
      r16NonCommittingTrace crc32c (r16Step crc32c st op) rest

private theorem r16Step_preserves_coldShadowEn {State : Type}
    (crc32c : List (BitVec 64) → BitVec 32) (st : R16State State) (op : R16Op) :
    (r16Step crc32c st op).coldShadowEn = st.coldShadowEn := by
  cases op with
  | prevalidate _ => rfl
  | beginLoad _ _ _ =>
      simp only [r16Step]
      split
      · rfl
      · split <;> rfl
  | writeCold _ _ =>
      simp only [r16Step]
      split <;> rfl
  | abortLoad =>
      simp only [r16Step]
      split <;> rfl
  | commitLoad =>
      simp only [r16Step]
      split
      · split <;> rfl
      · split <;> rfl
  | setWbqBusy _ => rfl
  | lockCfg => rfl

private theorem r16Step_mainline_noncommit_preserves {State : Type}
    (crc32c : List (BitVec 64) → BitVec 32) (st : R16State State) (op : R16Op)
    (hMain : st.coldShadowEn = true)
    (hNoCommit : op = .commitLoad → r16CommitAllowed crc32c st = false) :
    let st' := r16Step crc32c st op
    st'.activeBank = st.activeBank ∧
    st'.activePackHash = st.activePackHash ∧
    st'.activeValid = st.activeValid ∧
    r16ActiveTable st' = r16ActiveTable st := by
  cases op with
  | prevalidate _ =>
      simp [r16Step, r16ActiveTable]
  | beginLoad _ _ _ =>
      simp only [r16Step, hMain, ite_true]
      split <;> simp [r16ActiveTable]
  | writeCold addr val =>
      simp only [r16Step, hMain, ite_true]
      split
      · refine ⟨rfl, rfl, rfl, ?_⟩
        funext a
        have hNe : st.activeBank ≠ !st.activeBank := by cases st.activeBank <;> decide
        simp [r16ActiveTable, hNe]
      · simp [r16ActiveTable]
  | abortLoad =>
      simp [r16Step, hMain, r16ActiveTable]
  | commitLoad =>
      have hFail := hNoCommit rfl
      simp [r16Step, hFail, hMain, r16ActiveTable]
  | setWbqBusy _ =>
      simp [r16Step, r16ActiveTable]
  | lockCfg =>
      simp [r16Step, r16ActiveTable]

/-- **R16 Theorem 1 (`r16_data_preservation`):**
    On `Chimera-Mainline` (`COLD_SHADOW_BANK_EN = true`), across ANY arbitrary
    multi-step sequence of staging operations (`prevalidate`, `beginLoad`,
    conflicting `writeCold` to `LUT`/`PVM`/`TPL`/`CAM`/`LUT_CTRL`, `abortLoad`,
    `setWbqBusy`, `lockCfg`, and rejected/tampered `commitLoad`), the active bank
    selector, active pack hash, active validity, and every single entry of the
    active cold table remain 100% bit-for-bit identical (zero corruption of
    running Pack A). -/
theorem r16_data_preservation {State : Type}
    (crc32c : List (BitVec 64) → BitVec 32)
    (st : R16State State) (ops : List R16Op)
    (hMain : st.coldShadowEn = true)
    (hTrace : r16NonCommittingTrace crc32c st ops) :
    let st' := r16Run crc32c st ops
    st'.activeBank = st.activeBank ∧
    st'.activePackHash = st.activePackHash ∧
    st'.activeValid = st.activeValid ∧
    r16ActiveTable st' = r16ActiveTable st := by
  induction ops generalizing st with
  | nil =>
      simp [r16Run]
  | cons op rest ih =>
      rcases hTrace with ⟨hNoCommit, hRest⟩
      have hStep := r16Step_mainline_noncommit_preserves crc32c st op hMain hNoCommit
      have hMain' : (r16Step crc32c st op).coldShadowEn = true := by
        rw [r16Step_preserves_coldShadowEn]; exact hMain
      have hTail := ih (r16Step crc32c st op) hMain' hRest
      rcases hStep with ⟨hB1, hH1, hV1, hT1⟩
      rcases hTail with ⟨hB2, hH2, hV2, hT2⟩
      exact ⟨hB2.trans hB1, hH2.trans hH1, hV2.trans hV1, hT2.trans hT1⟩

/-- **R16 Theorem 2 (`r16_atomic_flip`):**
    On `Chimera-Mainline` (`COLD_SHADOW_BANK_EN = true`), `commitLoad` executes
    an atomic bank flip (`activeBank' = !activeBank`, `activePackHash' = stagedPackHash`,
    `activeValid' = true`, `loading' = false`, active table switched to staged shadow)
    if and only if ALL five hardware preconditions hold simultaneously
    (`loading = true`, `cfgLock = false`, `wbqBusy = false`,
    `stagedWords.length = expectedCount`, and `crc32c stagedWords = expectedCrc`).
    Violating ANY precondition leaves active execution state completely unchanged. -/
theorem r16_atomic_flip {State : Type}
    (crc32c : List (BitVec 64) → BitVec 32)
    (st : R16State State)
    (hMain : st.coldShadowEn = true) :
    let st' := r16Step crc32c st .commitLoad
    ((st.loading = true ∧ st.cfgLock = false ∧ st.wbqBusy = false ∧
      st.stagedWords.length = st.expectedCount ∧ crc32c st.stagedWords = st.expectedCrc) →
      st'.activeBank = !st.activeBank ∧
      st'.activePackHash = st.stagedPackHash ∧
      st'.activeValid = true ∧
      st'.loading = false ∧
      r16ActiveTable st' = st.bankTables (r16ShadowBank st)) ∧
    ((st'.activeBank ≠ st.activeBank) →
      st.loading = true ∧ st.cfgLock = false ∧ st.wbqBusy = false ∧
      st.stagedWords.length = st.expectedCount ∧ crc32c st.stagedWords = st.expectedCrc) ∧
    (¬(st.loading = true ∧ st.cfgLock = false ∧ st.wbqBusy = false ∧
      st.stagedWords.length = st.expectedCount ∧ crc32c st.stagedWords = st.expectedCrc) →
      st' = st) := by
  have hCondIff :
      r16CommitAllowed crc32c st = true ↔
      (st.loading = true ∧ st.cfgLock = false ∧ st.wbqBusy = false ∧
       st.stagedWords.length = st.expectedCount ∧ crc32c st.stagedWords = st.expectedCrc) := by
    simp [r16CommitAllowed, Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq, and_assoc]
  refine ⟨?_, ?_, ?_⟩
  · intro hPre
    have hOk : r16CommitAllowed crc32c st = true := hCondIff.mpr hPre
    simp [r16Step, hOk, hMain, r16ActiveTable, r16ShadowBank]
  · intro hFlip
    cases hAllow : r16CommitAllowed crc32c st with
    | true => exact hCondIff.mp hAllow
    | false =>
        simp [r16Step, hAllow, hMain] at hFlip
  · intro hNotPre
    have hFail : r16CommitAllowed crc32c st = false := by
      cases hAllow : r16CommitAllowed crc32c st with
      | false => rfl
      | true => exact False.elim (hNotPre (hCondIff.mp hAllow))
    simp [r16Step, hFail, hMain]

/-- Dual-slot `Chimera-DµC` entry match condition gated by active bank slot AND
    active pack hash AND `activeValid = true`. -/
def r16DucEntryMatches {State : Type} (st : R16State State) (q : DucKey)
    (e : R16DucEntry State) : Bool :=
  st.activeValid && e.valid && (e.slot == st.activeBank) &&
  (e.packHash == st.activePackHash) && (e.key == q)

/-- Dual-slot `Chimera-DµC` lookup under current R16 controller state. -/
def r16DucLookup {State : Type} (st : R16State State) (q : DucKey) :
    List (R16DucEntry State) → Option (R16DucEntry State)
  | [] => none
  | e :: rest => if r16DucEntryMatches st q e then some e else r16DucLookup st q rest

/-- Soundness invariant for dual-slot `Chimera-DµC`: every valid entry matches
    the cold-path semantics indexed by `(e.packHash, e.key)`. -/
def r16DucCacheSound {State : Type}
    (packColdEval : BitVec 32 → DucKey → (State → State) × Fin 17 × BitVec 8)
    (cache : List (R16DucEntry State)) : Prop :=
  ∀ e ∈ cache, e.valid = true →
    e.sem = (packColdEval e.packHash e.key).1 ∧
    e.exitSp = (packColdEval e.packHash e.key).2.1 ∧
    e.exitUstate = (packColdEval e.packHash e.key).2.2

private theorem r16DucLookup_mem_and_match {State : Type}
    (st : R16State State) (q : DucKey) (cache : List (R16DucEntry State))
    (e : R16DucEntry State) (hHit : r16DucLookup st q cache = some e) :
    e ∈ cache ∧ r16DucEntryMatches st q e = true := by
  induction cache with
  | nil => simp [r16DucLookup] at hHit
  | cons hd tl ih =>
      simp only [r16DucLookup] at hHit
      cases hm : r16DucEntryMatches st q hd with
      | true =>
          rw [hm] at hHit
          simp only [ite_true, Option.some.injEq] at hHit
          subst hHit
          exact ⟨List.Mem.head tl, hm⟩
      | false =>
          rw [hm] at hHit
          simp only [Bool.false_eq_true, ite_false] at hHit
          rcases ih hHit with ⟨hMem, hMatch⟩
          exact ⟨List.Mem.tail hd hMem, hMatch⟩

private theorem r16InvalidateSlotMismatch_preserves_sound {State : Type}
    (packColdEval : BitVec 32 → DucKey → (State → State) × Fin 17 × BitVec 8)
    (slot : Bool) (hHash : BitVec 32) (cache : List (R16DucEntry State))
    (hSound : r16DucCacheSound packColdEval cache) :
    r16DucCacheSound packColdEval (r16InvalidateSlotMismatch slot hHash cache) := by
  intro e hMem hVal
  simp only [r16InvalidateSlotMismatch, List.mem_map] at hMem
  rcases hMem with ⟨orig, hOrigMem, hEq⟩
  subst hEq
  by_cases hCond : (orig.slot == slot && orig.packHash != hHash) = true
  · simp [hCond] at hVal
  · simp [hCond] at hVal ⊢
    exact hSound orig hOrigMem hVal

/-- **R16 Theorem 3 (`r16_no_stale_duc`):**
    Under the dual-slot `Chimera-DµC` lookup contract:
    1. No entry belonging to the inactive slot (`e.slot ≠ st.activeBank`), carrying
       a mismatched pack hash (`e.packHash ≠ st.activePackHash`), or looked up while
       `st.activeValid = false` can ever hit;
    2. Across ANY `commitLoad` transition (whether Mainline bank-flip or Nano
       single-bank commit), cache soundness is strictly preserved and any subsequent
       warm hit returns exact post-fold semantics for the newly active
       `(st'.activeBank, st'.activePackHash)` — while entries belonging to the
       alternate bank slot remain intact for zero-flush A↔B switch-back. -/
theorem r16_no_stale_duc {State : Type}
    (crc32c : List (BitVec 64) → BitVec 32)
    (packColdEval : BitVec 32 → DucKey → (State → State) × Fin 17 × BitVec 8)
    (st : R16State State) (q : DucKey)
    (hSound : r16DucCacheSound packColdEval st.ducCache) :
    (∀ e : R16DucEntry State,
      (st.activeValid = false ∨ e.slot ≠ st.activeBank ∨ e.packHash ≠ st.activePackHash) →
      r16DucEntryMatches st q e = false) ∧
    (let st' := r16Step crc32c st .commitLoad
     r16DucCacheSound packColdEval st'.ducCache ∧
     (∀ e, r16DucLookup st' q st'.ducCache = some e →
       st'.activeValid = true ∧
       e.valid = true ∧
       e.slot = st'.activeBank ∧
       e.packHash = st'.activePackHash ∧
       e.key = q ∧
       e.sem = (packColdEval st'.activePackHash q).1 ∧
       e.exitSp = (packColdEval st'.activePackHash q).2.1 ∧
       e.exitUstate = (packColdEval st'.activePackHash q).2.2)) ∧
    (∀ e ∈ st.ducCache, e.slot = st.activeBank → st.coldShadowEn = true →
      r16CommitAllowed crc32c st = true →
      e ∈ (r16Step crc32c st .commitLoad).ducCache) := by
  refine ⟨?_, ?_, ?_⟩
  · intro e hDisj
    rcases hDisj with hInv | hSlot | hHash
    · simp [r16DucEntryMatches, hInv]
    · simp only [r16DucEntryMatches, Bool.and_eq_false_iff, beq_eq_false_iff_ne]
      left; left; right; exact hSlot
    · simp only [r16DucEntryMatches, Bool.and_eq_false_iff, beq_eq_false_iff_ne]
      left; right; exact hHash
  · dsimp only
    have hSound' : r16DucCacheSound packColdEval (r16Step crc32c st .commitLoad).ducCache := by
      simp only [r16Step]
      split
      · split
        · exact r16InvalidateSlotMismatch_preserves_sound packColdEval (!st.activeBank)
            st.stagedPackHash st.ducCache hSound
        · exact r16InvalidateSlotMismatch_preserves_sound packColdEval st.activeBank
            st.stagedPackHash st.ducCache hSound
      · split
        · exact hSound
        · exact hSound
    refine ⟨hSound', ?_⟩
    intro e hHit
    rcases r16DucLookup_mem_and_match (r16Step crc32c st .commitLoad) q
      (r16Step crc32c st .commitLoad).ducCache e hHit with ⟨hMem, hMatch⟩
    simp only [r16DucEntryMatches, Bool.and_eq_true, beq_iff_eq] at hMatch
    rcases hMatch with ⟨⟨⟨⟨hActV, hEV⟩, hSlot⟩, hHash⟩, hKey⟩
    have hSem := hSound' e hMem hEV
    rw [hHash, hKey] at hSem
    exact ⟨hActV, hEV, hSlot, hHash, hKey, hSem⟩
  · intro e hMem hSlot hMain hOk
    simp only [r16Step, hOk, hMain, ite_true, r16InvalidateSlotMismatch, List.mem_map]
    refine ⟨e, hMem, ?_⟩
    have hNe : (e.slot == !st.activeBank) = false := by
      rw [hSlot]; cases st.activeBank <;> decide
    simp [hNe]

private theorem r16Run_nano_stays_invalid {State : Type}
    (crc32c : List (BitVec 64) → BitVec 32)
    (st : R16State State) (ops : List R16Op)
    (hNano : st.coldShadowEn = false)
    (hInv : st.activeValid = false)
    (hTrace : r16NonCommittingTrace crc32c st ops) :
    (r16Run crc32c st ops).activeValid = false := by
  induction ops generalizing st with
  | nil => exact hInv
  | cons op rest ih =>
      rcases hTrace with ⟨hNoCommit, hRest⟩
      have hNano' : (r16Step crc32c st op).coldShadowEn = false := by
        rw [r16Step_preserves_coldShadowEn]; exact hNano
      have hInv' : (r16Step crc32c st op).activeValid = false := by
        cases op with
        | prevalidate _ => exact hInv
        | beginLoad _ _ _ =>
            simp only [r16Step, hNano, Bool.false_eq_true, ite_false]
            split
            · exact hInv
            · rfl
        | writeCold _ _ =>
            simp only [r16Step]
            split <;> exact hInv
        | abortLoad =>
            simp only [r16Step, hNano, Bool.false_eq_true, ite_false]
            split
            · rfl
            · exact hInv
        | commitLoad =>
            have hFail := hNoCommit rfl
            simp only [r16Step, hFail, hNano, Bool.false_eq_true, ite_false]
            split
            · rfl
            · exact hInv
        | setWbqBusy _ => exact hInv
        | lockCfg => exact hInv
      exact ih (r16Step crc32c st op) hNano' hInv' hRest

/-- **R16 Theorem 4 (`r16_nano_fail_closed`):**
    On `Chimera-Nano` (`COLD_SHADOW_BANK_EN = false`, single cold SRAM bank):
    1. Phase-1 `prevalidate` NEVER modifies `activeBank`, `activeValid`, or
       `r16ActiveTable` (Pack A is 100% preserved if manifest pre-check rejects
       before entering `LOADING`);
    2. Once `beginLoad` enters `LOADING` (with `cfgLock = false`), `activeValid`
       immediately drops to `false` (`PACK_INVALID`) and all `Chimera-DµC` entries
       are invalidated, and `activeValid` stays strictly `false` across ANY
       sequence of in-place `writeCold`, `abortLoad`, or failed/tampered
       `commitLoad` operations (never falsely executing a partially overwritten
       or corrupted bank);
    3. `activeValid` can only transition back to `true` via a `commitLoad` that
       passes ALL R16 CRC-32C, write-count, `wbqBusy`, and `cfgLock` gates. -/
theorem r16_nano_fail_closed {State : Type}
    (crc32c : List (BitVec 64) → BitVec 32)
    (st : R16State State)
    (hNano : st.coldShadowEn = false) :
    (∀ hdrOk, r16Step crc32c st (.prevalidate hdrOk) = st) ∧
    (∀ newHash expCnt expCrc ops,
      st.cfgLock = false →
      let stLoad := r16Step crc32c st (.beginLoad newHash expCnt expCrc)
      r16NonCommittingTrace crc32c stLoad ops →
      stLoad.activeValid = false ∧
      (∀ q, r16DucLookup stLoad q stLoad.ducCache = none) ∧
      (r16Run crc32c stLoad ops).activeValid = false) ∧
    (∀ stMid : R16State State,
      stMid.coldShadowEn = false →
      stMid.activeValid = false →
      (r16Step crc32c stMid .commitLoad).activeValid = true →
      r16CommitAllowed crc32c stMid = true) := by
  refine ⟨?_, ?_, ?_⟩
  · intro hdrOk; rfl
  · intro newHash expCnt expCrc ops hUnlocked stLoad hTrace
    have hLoadInv : stLoad.activeValid = false := by
      simp [stLoad, r16Step, hUnlocked, hNano]
    have hLoadNano : stLoad.coldShadowEn = false := by
      simp [stLoad, r16Step, hUnlocked, hNano]
    refine ⟨hLoadInv, ?_, r16Run_nano_stays_invalid crc32c stLoad ops hLoadNano hLoadInv hTrace⟩
    intro q
    cases hLook : r16DucLookup stLoad q stLoad.ducCache with
    | none => rfl
    | some e =>
        have hM := (r16DucLookup_mem_and_match stLoad q stLoad.ducCache e hLook).2
        simp [r16DucEntryMatches, hLoadInv] at hM
  · intro stMid hMidNano hMidInv hCommitTrue
    cases hAllow : r16CommitAllowed crc32c stMid with
    | true => rfl
    | false =>
        simp only [r16Step, hAllow, hMidNano, Bool.false_eq_true, ite_false] at hCommitTrue
        split at hCommitTrue
        · exact absurd hCommitTrue (by decide)
        · exact absurd (hMidInv.symm.trans hCommitTrue) (by decide)

end Omni
end ChimeraFrontend
