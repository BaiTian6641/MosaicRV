import Std

/-!
# Chimera front-end boundary contracts

Bit-level models of selected equations in mosaic_chimera_vm_fetch.sv,
mosaic_chimera_v2_fe.sv, mosaic_fetch.sv and mosaic_chimera_parsevm.sv.
The decoder-pack fixtures below are checked by check_pack_fixtures.py.
These proofs do not elaborate SystemVerilog or step an architectural guest.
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

/-- VM fetch offers a 128-bit window. Its consume_len input is four bits. -/
def visibleBytes (queued : Nat) : Nat := min 16 queued

def canConsume (queued : Nat) (request : Fin 16) : Prop :=
  request.val ≠ 0 ∧ request.val ≤ queued

theorem consumed_within_window (queued : Nat) (req : Fin 16)
    (h : canConsume queued req) : 0 < req.val ∧ req.val ≤ visibleBytes queued := by
  rcases h with ⟨hn, hq⟩
  have hr := req.isLt
  unfold visibleBytes
  omega

theorem full_window_no_single_consume :
    visibleBytes 16 = 16 ∧ ∀ request : Fin 16, request.val ≠ visibleBytes 16 := by decide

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

/-- Mathematical value of exactly one accepted encoding. Does not model the RTL accumulator. -/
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


/-- Fields physically sliced by mosaic_decoder after the optional compressed expansion.
    The natural-number expression is the unsigned value of the 32-bit concatenation. -/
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
-- The checker compares this projection against the signed manifests, pack_compiler and
-- the dedicated Wasm hardware-lowering routine. An absent slot is checked by looking
-- it up in the entire corresponding table, not inferred from unlisted samples.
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
def wasmConstCam : Nat × Nat × String := (0xcfd, 0x10, "p_fd_const128")
def genericS64 : Nat := 0x2800b
def dedicatedS32 : Nat := 0x90000a
def dedicatedS64 : Nat := 0xb0000a
def outsideCamMasks : Nat × Nat × Nat := (0x0, 0x0, 0x0)
-- END checked pack fixtures

def fixedKey (word : BitVec 32) : BitVec 8 :=
  word.extractLsb' riscShift 8 &&& riscMask

theorem fixed_key_ignores_all_low24 (major : BitVec 8) (rest : BitVec 24) :
    fixedKey (major ++ rest) = major := by
  change (major ++ rest).extractLsb' 24 8 &&& (BitVec.allOnes 8) = major
  rw [BitVec.and_allOnes, BitVec.extractLsb'_append_eq_of_le (by decide : 24 ≤ 24)]
  exact BitVec.extractLsb'_eq_self

/-- Canonical A64 instruction words, little-endian byte order at fetch.
    The 8B row delegates to ParseVM with a declared vector template.
    The D5 row directly emits a system-intercept template. -/
theorem a64_words_dispatch :
    riscMode = 9 ∧
    fixedKey 0xD503201F = 0xD5 ∧ riscD5 = ("emit", "T_R64_BRK", "SYS_INTERCEPT", 4) ∧
    fixedKey 0x8B020020 = 0x8B ∧ risc8B = ("parsevm", "T_R64_VFMACC", "RVV_VFMACC_VV", 4) ∧
    fixedKey 0x91000420 = 0x91 ∧ risc91 = ("absent", "", "", 0) ∧
    riscFallback = ("REJECT", 0) := by decide

/-- A real x86-64 form: BSR EAX,ECX. For nonzero 32-bit source the index of
    its highest set bit is floor(log2 x). Zero leaves the destination undefined. -/
def bsr32 (x : BitVec 32) : Option Nat :=
  if x = 0 then none else some x.toNat.log2

def clz64 (x : BitVec 64) : Nat :=
  if x = 0 then 64 else 63 - x.toNat.log2

theorem x86_forms_and_arithmetic :
    cisc90 = ("emit", "T_CISC_NOP", "ALU_ADD", 1) ∧ cisc0F.1 = "cam" ∧
    camByteHit (0xC1BD0F : BitVec 64) ciscBsrCamMask ciscBsrCamPattern ciscBsrCamLen 3 = true ∧
    ciscBsrCamTarget = ("T_CISC_CLZ", "ALU_CLZ", "64b") ∧
    bsr32 1 = some 0 ∧ clz64 1 = 63 ∧ bsr32 1 ≠ some (clz64 1) := by
  have hlog : Nat.log2 1 = 0 := Nat.log2_two_pow (n := 0)
  have b : bsr32 1 = some 0 := by simp [bsr32, hlog]
  have c : clz64 1 = 63 := by simp [clz64, hlog]
  rw [b, c]
  decide

theorem current_checked_packs_cam_mask_ranges :
    outsideCamMasks = (0, 0, 0) := by decide

theorem wasm_named_routes :
    wasm01 = ("emit", "T_NOP", "BR_NOP", 1) ∧
    wasm6A = ("emit", "T_I32_ADD", "ALU_ADDW", 1) := by decide

/-- Return (strict, integer interpretation) from opcode and cond_mode bits of
    PVM_VARINT7 or PVM_VARINT7_S. The instruction's width field is not read by those RTL opcodes. -/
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

theorem wasm_lowerings_disagree_on_width :
    lebWordMode genericS64 = some (false, .s32) ∧
    lebWordMode dedicatedS64 = some (false, .s64) ∧
    scanWord genericS64 [0x80,0x80,0x80,0x80,0x80,0x01] = some .malformed ∧
    scanWord dedicatedS64 [0x80,0x80,0x80,0x80,0x80,0x01] = some (.accepted 6) ∧
    specScan .s64 [0x80,0x80,0x80,0x80,0x80,0x01] = .accepted 6 ∧
    lebValue true [0x80,0x80,0x80,0x80,0x80,0x01] = 34359738368 := by decide

theorem wasm_dedicated_permits_invalid_s32_terminal :
    lebWordMode dedicatedS32 = some (false, .s32) ∧
    scanWord dedicatedS32 [0x80,0x80,0x80,0x80,0x08] = some (.accepted 5) ∧
    specScan .s32 [0x80,0x80,0x80,0x80,0x08] = .malformed := by decide

/-- 0xfd, u32(12) in shortest form, then 16 immediate bytes. Longer permitted
    subopcode encodings increase this length. This rules out single-window recognition
    of both entire immediates, irrespective of the two hidden bytes. -/
theorem wasm_v128_const_window (lo hi : Fin 256) :
    wasmConstCam = (0x0cfd, 16, "p_fd_const128") ∧
    ([0xfd,0x0c] ++ List.replicate 14 (0 : Fin 256) ++ [lo, hi]).length = 18 ∧
    ([0xfd,0x0c] ++ List.replicate 14 (0 : Fin 256) ++ [lo, hi]).take 16 =
      [0xfd,0x0c] ++ List.replicate 14 (0 : Fin 256) ∧ 18 > visibleBytes 18 := by
  exact ⟨rfl, rfl, rfl, by decide⟩

end Pack
end ChimeraFrontend

#print axioms ChimeraFrontend.jalr_funct3_and_all_registers
#print axioms ChimeraFrontend.Pack.fixed_key_ignores_all_low24
#print axioms ChimeraFrontend.strict_status_length_matches
#print axioms ChimeraFrontend.accepted_length_bounds
