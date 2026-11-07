"""Instruction vocabulary for the p0 finite corpora (scalar-directed-v1,
scalar-random-v1, metamorphic-v1 inputs).

Suite contract: docs/validation-plan.md §4, tasks V-025/V-036/V-037,
implementation-plan.md I-080.  Everything in this module is the SINGLE SOURCE
OF TRUTH for how a declared semantic step is

  * encoded into its exact 32-bit RV64IM_Zicsr word (the consumer compares the
    core's own retire-stream instruction bits against these words, so a
    disagreement between this encoder and the real assembler fails loudly at
    the first affected retirement instead of silently weakening a case), and
  * rendered as the assembly text the record flow emits.

The SEMANTICS of every op live in tools/mosaic/p0_finite_oracle.py (the
independent host model); this module deliberately knows nothing about them.
Emitter and oracle never re-implement encoding: both import it from here.

A declared step is a tuple whose first element is the mnemonic.  Branch and
jump targets are ("L", name) symbolic labels until a layout pass assigns
addresses; after layout they are absolute ints.  Compound steps (constant
materialisation, observation writes, GPR folds, signature folds) are expanded
by expand_step() before layout, so the machine and the renderer only ever see
primitive steps.

Reserved registers, shared by every body the corpus generates:
  x0  zero      x2 sp (boot stack, never moved)
  x26 s10       termination marker read by the trap handler
  x27 s11       in-body step counter (bookkeeping, not a data register)
  x30 t5        observation-region base (set up by the prologue; CLOBBERED by
                any trap: the handler uses x30, so bodies re-establish it
                after every trapping slot)
  x31 t6        compound-step scratch
Compound expansions additionally clobber x5-x7, x28, x29, x31 (t0-t2, t3, t4,
t6): the CLOBBER_SET below.  No data value may live in those registers across
a compound step or a trap.
"""

from __future__ import annotations

MASK64 = (1 << 64) - 1
MASK32 = (1 << 32) - 1

# Registers a compound step may leave with a new value.
CLOBBER_SET = frozenset({5, 6, 7, 28, 29, 31})
# Registers the trap handler may leave with a new value (t0 is restored
# through the mscratch exchange; the rest are handler scratch).
TRAP_CLOBBER_SET = frozenset({6, 7, 28, 29, 30, 31})

OBS_BASE_REG = 30
SCRATCH_REG = 31
MARKER_REG = 26
STEP_REG = 27


class StepError(Exception):
    pass


def u64(value: int) -> int:
    return value & MASK64


def sext(value: int, bits: int) -> int:
    sign = 1 << (bits - 1)
    value &= (1 << bits) - 1
    if value & sign:
        value -= 1 << bits
    return value


# ---------------------------------------------------------------------------
# operand tables
# ---------------------------------------------------------------------------

# R-type, opcode OP (0x33): (funct7, funct3)
R_OPS = {
    "add": (0x00, 0), "sub": (0x20, 0), "sll": (0x00, 1), "slt": (0x00, 2),
    "sltu": (0x00, 3), "xor": (0x00, 4), "srl": (0x00, 5), "sra": (0x20, 5),
    "or": (0x00, 6), "and": (0x00, 7),
}
# R-type, opcode OP-32 (0x3B)
R32_OPS = {
    "addw": (0x00, 0), "subw": (0x20, 0), "sllw": (0x00, 1),
    "srlw": (0x00, 5), "sraw": (0x20, 5),
}
# R-type with funct7 = 0000001 (M): (opcode, funct3)
M_OPS = {
    "mul": (0x33, 0), "mulh": (0x33, 1), "mulhsu": (0x33, 2),
    "mulhu": (0x33, 3), "div": (0x33, 4), "divu": (0x33, 5),
    "rem": (0x33, 6), "remu": (0x33, 7),
    "mulw": (0x3B, 0), "divw": (0x3B, 4), "divuw": (0x3B, 5),
    "remw": (0x3B, 6), "remuw": (0x3B, 7),
}
# I-type arithmetic, opcode OP-IMM (0x13)
I_OPS = {
    "addi": 0, "slti": 2, "sltiu": 3, "xori": 4, "ori": 6, "andi": 7,
}
# RV64 word-immediate arithmetic used by exact constant construction.
I32_OPS = {"addiw": 0}
# Shifts: funct3 and the funct6 the immediate's top bits carry
SHIFT_OPS = {"slli": (1, 0x00), "srli": (5, 0x00), "srai": (5, 0x10)}
LOAD_OPS = {"lb": 0, "lh": 1, "lw": 2, "ld": 3, "lbu": 4, "lhu": 5, "lwu": 6}
STORE_OPS = {"sb": 0, "sh": 1, "sw": 2, "sd": 3}
BRANCH_OPS = {"beq": 0, "bne": 1, "blt": 4, "bge": 5, "bltu": 6, "bgeu": 7}
CSR_OPS = {"csrrw": (1, False), "csrrs": (2, False), "csrrc": (3, False),
           "csrrwi": (5, True), "csrrsi": (6, True), "csrrci": (7, True)}

# CSRs the corpus may touch.  Everything else is refused at declaration time:
# an unimplemented CSR access is an illegal instruction, and a WARL register
# whose written value differs from its read-back value would turn a scenario
# into a bet on microarchitectural behaviour.
CSR_WHITELIST = {
    0x300: "mstatus",   # trap entry/exit only (cases never read it back)
    0x305: "mtvec",
    0x340: "mscratch",
    0x341: "mepc",
    0x342: "mcause",
    0x343: "mtval",
}

ECALL_WORD = 0x00000073
EBREAK_WORD = 0x00100073
MRET_WORD = 0x30200073

# The foldw multiplier every generated fold uses (odd; the corpus may pass
# other odd primes for a second independent signature pass).
FOLD_PRIME = 0x9E3779B97F4A7C15

COMPOUND_OPS = ("const", "obs_write_imm", "obs_write", "foldw",
                "fold_gprs")


def reg(name_or_num) -> int:
    """Accept x0..x31 numbers (int or 'x5' spelling)."""
    if isinstance(name_or_num, int):
        if not 0 <= name_or_num <= 31:
            raise StepError("register out of range: %r" % (name_or_num,))
        return name_or_num
    text = str(name_or_num).lower()
    if text.startswith("x") and text[1:].isdigit():
        return reg(int(text[1:]))
    raise StepError("unsupported register spelling %r" % (name_or_num,))


# ---------------------------------------------------------------------------
# encoding
# ---------------------------------------------------------------------------

def _enc_r(f7: int, rs2: int, rs1: int, f3: int, rd: int, opcode: int) -> int:
    return ((f7 & 0x7F) << 25) | ((rs2 & 0x1F) << 20) | ((rs1 & 0x1F) << 15) \
        | ((f3 & 0x7) << 12) | ((rd & 0x1F) << 7) | (opcode & 0x7F)


def _enc_i(imm: int, rs1: int, f3: int, rd: int, opcode: int) -> int:
    imm &= 0xFFF
    return (imm << 20) | ((rs1 & 0x1F) << 15) | ((f3 & 0x7) << 12) \
        | ((rd & 0x1F) << 7) | (opcode & 0x7F)


def _enc_s(imm: int, rs2: int, rs1: int, f3: int, opcode: int) -> int:
    imm &= 0xFFF
    return ((imm >> 5) << 25) | ((rs2 & 0x1F) << 20) | ((rs1 & 0x1F) << 15) \
        | ((f3 & 0x7) << 12) | ((imm & 0x1F) << 7) | (opcode & 0x7F)


def _enc_b(imm: int, rs2: int, rs1: int, f3: int) -> int:
    imm &= 0x1FFF
    return (((imm >> 12) & 0x1) << 31) | (((imm >> 5) & 0x3F) << 25) \
        | ((rs2 & 0x1F) << 20) | ((rs1 & 0x1F) << 15) | ((f3 & 0x7) << 12) \
        | (((imm >> 1) & 0xF) << 8) | (((imm >> 11) & 0x1) << 7) | 0x63


def _enc_u(imm20: int, rd: int, opcode: int) -> int:
    return ((imm20 & 0xFFFFF) << 12) | ((rd & 0x1F) << 7) | (opcode & 0x7F)


def _enc_j(imm: int, rd: int) -> int:
    imm &= 0x1FFFFF
    return (((imm >> 20) & 0x1) << 31) | (((imm >> 1) & 0x3FF) << 21) \
        | (((imm >> 11) & 0x1) << 20) | (((imm >> 12) & 0xFF) << 12) \
        | ((rd & 0x1F) << 7) | 0x6F


def encode(step: tuple, pc: int = 0) -> int:
    """The exact 32-bit word for one PRIMITIVE step at address `pc`."""
    op = step[0]
    if op == "ecall":
        return ECALL_WORD
    if op == "ebreak":
        return EBREAK_WORD
    if op == "mret":
        return MRET_WORD
    if op in R_OPS:
        _, rd, rs1, rs2 = step
        f7, f3 = R_OPS[op]
        return _enc_r(f7, reg(rs2), reg(rs1), f3, reg(rd), 0x33)
    if op in R32_OPS:
        _, rd, rs1, rs2 = step
        f7, f3 = R32_OPS[op]
        return _enc_r(f7, reg(rs2), reg(rs1), f3, reg(rd), 0x3B)
    if op in M_OPS:
        _, rd, rs1, rs2 = step
        opcode, f3 = M_OPS[op]
        return _enc_r(0x01, reg(rs2), reg(rs1), f3, reg(rd), opcode)
    if op in I_OPS or op in I32_OPS:
        _, rd, rs1, imm = step
        if not -2048 <= int(imm) <= 2047:
            raise StepError("%s immediate out of range: %r" % (op, imm))
        f3 = I_OPS[op] if op in I_OPS else I32_OPS[op]
        return _enc_i(int(imm), reg(rs1), f3, reg(rd),
                      0x13 if op in I_OPS else 0x1B)
    if op in SHIFT_OPS:
        _, rd, rs1, sh = step
        f3, f6 = SHIFT_OPS[op]
        if not 0 <= int(sh) <= 63:
            raise StepError("%s shift amount out of range: %r" % (op, sh))
        return _enc_i((f6 << 6) | int(sh), reg(rs1), f3, reg(rd), 0x13)
    if op in LOAD_OPS:
        _, rd, rs1, imm = step
        if not -2048 <= int(imm) <= 2047:
            raise StepError("%s offset out of range: %r" % (op, imm))
        return _enc_i(int(imm), reg(rs1), LOAD_OPS[op], reg(rd), 0x03)
    if op in STORE_OPS:
        _, rs2, rs1, imm = step
        if not -2048 <= int(imm) <= 2047:
            raise StepError("%s offset out of range: %r" % (op, imm))
        return _enc_s(int(imm), reg(rs2), reg(rs1), STORE_OPS[op], 0x23)
    if op in BRANCH_OPS:
        _, rs1, rs2, target = step
        if not isinstance(target, int):
            raise StepError("branch target must be absolute after layout")
        off = int(target) - pc
        if not -4096 <= off <= 4094 or off % 4:
            raise StepError("branch offset out of range: %d" % off)
        return _enc_b(off, reg(rs2), reg(rs1), BRANCH_OPS[op])
    if op == "jal":
        _, rd, target = step
        if not isinstance(target, int):
            raise StepError("jal target must be absolute after layout")
        off = int(target) - pc
        if not -(1 << 20) <= off < (1 << 20) or off % 4:
            raise StepError("jal offset out of range: %d" % off)
        return _enc_j(off, reg(rd))
    if op == "jalr":
        _, rd, rs1, imm = step
        if not -2048 <= int(imm) <= 2047:
            raise StepError("jalr offset out of range: %r" % (imm,))
        return _enc_i(int(imm), reg(rs1), 0, reg(rd), 0x67)
    if op == "lui":
        _, rd, imm20 = step
        if not 0 <= int(imm20) <= 0xFFFFF:
            raise StepError("lui immediate out of range: %r" % (imm20,))
        return _enc_u(int(imm20), reg(rd), 0x37)
    if op == "auipc":
        _, rd, imm20 = step
        if not 0 <= int(imm20) <= 0xFFFFF:
            raise StepError("auipc immediate out of range: %r" % (imm20,))
        return _enc_u(int(imm20), reg(rd), 0x17)
    if op in CSR_OPS:
        _, rd, csr, src = step
        f3, is_imm = CSR_OPS[op]
        if int(csr) not in CSR_WHITELIST:
            raise StepError("CSR 0x%03x is not in the corpus whitelist"
                            % int(csr))
        rs1 = (int(src) & 0x1F) if is_imm else reg(src)
        return _enc_i(int(csr), rs1, f3, reg(rd), 0x73)
    raise StepError("cannot encode step %r" % (step,))


# ---------------------------------------------------------------------------
# rendering
# ---------------------------------------------------------------------------

REG_NAMES = [
    "zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2",
    "s0", "s1", "a0", "a1", "a2", "a3", "a4", "a5",
    "a6", "a7", "s2", "s3", "s4", "s5", "s6", "s7",
    "s8", "s9", "s10", "s11", "t3", "t4", "t5", "t6",
]


def _rn(r) -> str:
    return REG_NAMES[reg(r)]


def _csr_name(addr) -> str:
    return CSR_WHITELIST.get(int(addr), "%d" % int(addr))


def _target_text(target) -> str:
    if isinstance(target, int):
        return ".Lpc_%x" % target
    if isinstance(target, tuple) and len(target) == 2 and target[0] == "L":
        return ".L%s" % target[1]
    raise StepError("bad branch target %r" % (target,))


def render(step: tuple) -> str:
    """Assembly text for one PRIMITIVE step (GNU as, rv64im_zicsr)."""
    op = step[0]
    if op == "word":
        # A declared-illegal encoding, emitted as data-in-text so the audit
        # sees exactly the word the spec refuses.
        return ".word 0x%08x" % (int(step[1]) & 0xFFFFFFFF)
    if op == "ecall":
        return "ecall"
    if op == "ebreak":
        return "ebreak"
    if op == "mret":
        return "mret"
    if op in R_OPS or op in R32_OPS or op in M_OPS:
        return "%s %s, %s, %s" % (op, _rn(step[1]), _rn(step[2]), _rn(step[3]))
    if op in I_OPS or op in I32_OPS or op in SHIFT_OPS:
        return "%s %s, %s, %d" % (op, _rn(step[1]), _rn(step[2]), step[3])
    if op in LOAD_OPS:
        return "%s %s, %d(%s)" % (op, _rn(step[1]), step[3], _rn(step[2]))
    if op in STORE_OPS:
        return "%s %s, %d(%s)" % (op, _rn(step[1]), step[3], _rn(step[2]))
    if op in BRANCH_OPS:
        return "%s %s, %s, %s" % (op, _rn(step[1]), _rn(step[2]),
                                  _target_text(step[3]))
    if op == "jal":
        if reg(step[1]) == 0:
            return "j %s" % _target_text(step[2])
        return "jal %s, %s" % (_rn(step[1]), _target_text(step[2]))
    if op == "jalr":
        if reg(step[1]) == 0:
            return "jr %d(%s)" % (step[3], _rn(step[2]))
        return "jalr %s, %d(%s)" % (_rn(step[1]), step[3], _rn(step[2]))
    if op == "lui":
        return "lui %s, 0x%x" % (_rn(step[1]), step[2])
    if op == "auipc":
        return "auipc %s, 0x%x" % (_rn(step[1]), step[2])
    if op in CSR_OPS:
        _, rd, csr, src = step
        _, is_imm = CSR_OPS[op]
        if is_imm:
            return "%s %s, %s, %d" % (op, _rn(rd), _csr_name(csr),
                                      int(src) & 0x1F)
        return "%s %s, %s, %s" % (op, _rn(rd), _csr_name(csr), _rn(src))
    raise StepError("cannot render step %r" % (step,))


# ---------------------------------------------------------------------------
# compound steps: expanded BEFORE layout, shared by machine and emitter
# ---------------------------------------------------------------------------

# Observation-region word indices (frozen layout: p0_finite_corpus.LAYOUT).
OBS_STEP_COUNT = 0
OBS_SETUP_COUNT = 1
OBS_HANDLER_COUNT = 2
OBS_TERM_COUNT = 3
OBS_TRAP_COUNT = 4
OBS_ID_WORD = 5
OBS_SEED_WORD = 6
OBS_RESERVED = 7
OBS_CKPT0 = 8
OBS_CKPT1 = 9
OBS_CKPT2 = 10
OBS_CKPT3 = 11
OBS_GPR_FOLD = 12
OBS_SPARE_A = 13
OBS_SPARE_B = 14
OBS_SPARE_C = 15
OBS_WORDS = 16

GPR_COUNT = 32


def const_seq(rd: int, value: int) -> list:
    """Materialise an exact RV64 bit pattern without clobbering other GPRs."""
    rd = reg(rd)
    value = sext(value, 64)
    if -(1 << 11) <= value < (1 << 11):
        return [("addi", rd, 0, value)]
    if -(1 << 31) <= value < (1 << 31):
        return const_seq_32(rd, value)
    lo = sext(value, 12)
    out = const_seq(rd, (value - lo) >> 12)
    out.append(("slli", rd, rd, 12))
    if lo:
        out.append(("addi", rd, rd, lo))
    return out


def const_seq_32(rd: int, value32: int) -> list:
    """Materialise a sign-extended 32-bit value, including LUI rounding."""
    rd = reg(rd)
    value32 = value32 & MASK32
    lo = value32 & 0xFFF
    lo_signed = sext(lo, 12)
    hi = ((value32 - lo_signed) >> 12) & 0xFFFFF
    out = [("lui", rd, hi)]
    if lo_signed:
        out.append(("addiw", rd, rd, lo_signed))
    return out


def expand_step(step: tuple, layout: dict, fold_label: str) -> list:
    """Expand one compound step into primitives.

    `layout` is the frozen address table from p0_finite_corpus.  Every
    expansion here is executed by the oracle machine AND rendered by the
    emitter from this one function, so the two cannot drift.
    """
    op = step[0]
    if op not in COMPOUND_OPS:
        return [step]

    if op == "const":
        return const_seq(reg(step[1]), step[2])

    if op == "obs_write_imm":
        word, value = int(step[1]), u64(step[2])
        out = const_seq(SCRATCH_REG, value)
        out.append(("sd", SCRATCH_REG, OBS_BASE_REG, 8 * word))
        return out

    if op == "obs_write":
        word, rs = int(step[1]), reg(step[2])
        return [("sd", rs, OBS_BASE_REG, 8 * word)]

    if op == "foldw":
        # ("foldw", prime, base, length, dst): foldw over [base, base+length)
        # into the accumulator x7, then copy it to dst.  h = 0 at entry.
        prime, base, length, dst = step[1], step[2], step[3], reg(step[4])
        if length <= 0 or length % 8 or length > (1 << 20):
            raise StepError("foldw length invalid: %d" % length)
        out = const_seq(5, base)             # t0: window pointer
        out.extend(const_seq(6, length))     # t1: remaining bytes
        out.append(("addi", 7, 0, 0))        # t2: accumulator h = 0
        out.extend(const_seq(SCRATCH_REG, prime | 1))  # t6: PRIME
        out.extend(fold_loop_steps(fold_label))
        if dst != 7:
            out.append(("addi", dst, 7, 0))
        return out

    if op == "fold_gprs":
        word = int(step[1])
        if not 0 <= word < 16:
            raise StepError("fold_gprs observation word out of range: %d"
                            % word)
        out = const_seq(5, layout["GPR_SCRATCH"])
        for index in range(GPR_COUNT):
            out.append(("sd", index, 5, 8 * index))
        out.extend(const_seq(6, 8 * GPR_COUNT))
        out.append(("addi", 7, 0, 0))
        out.extend(const_seq(SCRATCH_REG, layout["FOLD_PRIME"] | 1))
        out.extend(fold_loop_steps(fold_label))
        out.append(("sd", 7, OBS_BASE_REG, 8 * word))
        return out

    raise StepError("unknown compound step %r" % (step,))


def fold_loop_steps(label: str) -> list:
    """Fold one window with a label unique to this expansion site.

    h = (rotl64(h ^ w, 31) + PRIME) mod 2^64.
    """
    return [
        ("label", label),
        ("ld", 28, 5, 0),      # t3 = word
        ("xor", 29, 7, 28),    # t4 = h ^ w
        ("slli", 7, 29, 31),   # h<<31
        ("srli", 29, 29, 33),  # h>>33
        ("or", 7, 7, 29),      # h = rotl64(h ^ w, 31)
        ("add", 7, 7, SCRATCH_REG),  # h += PRIME (wrap)
        ("addi", 5, 5, 8),
        ("addi", 6, 6, -8),
        ("bne", 6, 0, ("L", label)),
    ]
