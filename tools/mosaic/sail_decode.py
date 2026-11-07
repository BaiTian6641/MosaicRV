"""Bounded RISC-V instruction decoder for the Sail difftest lane.

The decoder answers exactly the four questions the comparison needs:

  * is the encoding inside the declared supported intersection?
  * does it define an architectural scalar destination, and is that
    destination a GPR (x0 discards) or an FPR (f0 is real)?
  * does it define an explicit CSR access (which address, read and/or
    write)?
  * does it store to memory, and at what byte width (scalar or
    unit-stride vector store)?

Everything else (destinations that stay inside the VRF, memory reads,
next-pc shape) is deliberately NOT decoded: those are either compared
directly from the trace/DUT events or are declared boundaries.  Any
encoding outside the tables raises UnsupportedInsn with a named reason;
there is no unknown-encoding fallthrough.

Encodings are transcribed from the pinned reference source
(riscv/sail-riscv @ e4b243f4eb5d1ed05bbbc030ad338c2a32c45d72,
model/extensions/V/vext_vset_insts.sail, vext_arith_insts.sail) and the
standard scalar encodings, so classification cannot drift from the model
that executes the ELF.
"""
from __future__ import annotations


class UnsupportedInsn(Exception):
    """Named refusal with a stable reason string for the run record."""

    def __init__(self, reason, detail):
        super().__init__("%s: %s" % (reason, detail))
        self.reason = reason
        self.detail = detail


def _bits(insn, hi, lo):
    return (insn >> lo) & ((1 << (hi - lo + 1)) - 1)


def _unsupported(reason, detail):
    raise UnsupportedInsn(reason, detail)


def _decode_op_imm(insn, word, is_word):
    rd = _bits(insn, 11, 7)
    funct3 = _bits(insn, 14, 12)
    if funct3 == 0 or (not is_word and funct3 in (2, 3, 4, 6, 7)):
        return _dest_gpr(rd, word)
    # RV64 shifts use shamt[5:0]; bit25 is data, not a reserved funct bit.
    # W shifts instead use shamt[4:0] and require imm[5] == 0.
    selector = _bits(insn, 31, 25 if is_word else 26)
    arithmetic = 0x20 if is_word else 0x10
    if funct3 == 1 and selector == 0:
        return _dest_gpr(rd, word)
    if funct3 == 5 and selector in (0, arithmetic):
        return _dest_gpr(rd, word)
    _unsupported("INSN_RESERVED_ENCODING",
                 "%s funct3 %d shift-selector 0x%x" % (word, funct3, selector))


def _decode_op(insn, word, is_word):
    rd = _bits(insn, 11, 7)
    funct3 = _bits(insn, 14, 12)
    funct7 = _bits(insn, 31, 25)
    if funct7 == 0x00 and funct3 in (0, 1, 2, 3, 4, 5, 6, 7):
        # add sll slt sltu xor srl or and (+W forms)
        return _dest_gpr(rd, word)
    if funct7 == 0x20 and funct3 in (0, 5):
        return _dest_gpr(rd, word)  # sub / sra (+W forms)
    if funct7 == 0x01 and funct3 in (0, 1, 2, 3, 4, 5, 6, 7):
        return _dest_gpr(rd, word)  # M extension
    _unsupported("INSN_UNSUPPORTED_CLASS",
                 "%s opcode 0x%02x funct3 %d funct7 0x%02x outside base+M"
                 % (word, insn & 0x7F, funct3, funct7))


def _decode_op_fp(insn, word):
    rd = _bits(insn, 11, 7)
    funct3 = _bits(insn, 14, 12)
    funct7 = _bits(insn, 31, 25)
    fmt = _bits(insn, 26, 25)
    rs2 = _bits(insn, 24, 20)
    if fmt not in (0, 1):  # F and D only; H/Q declined
        _unsupported("INSN_UNSUPPORTED_FP_FORMAT",
                     "%s fmt %d outside F/D" % (word, fmt))
    if funct3 in (0, 1, 2, 3):  # FMADD/FMSUB/FNMSUB/FNMADD
        return _dest_fpr(rd, word)
    if funct3 != 4:
        _unsupported("INSN_RESERVED_ENCODING", "%s funct3 %d" % (word, funct3))
    group, variant = funct7 >> 2, funct7 & 0x3
    if group in (0b00000, 0b00001, 0b00010, 0b00011):  # FADD..FDIV
        return _dest_fpr(rd, word)
    if group == 0b00100 and variant in (0, 1, 2):  # FSGNJ/JN/JX
        return _dest_fpr(rd, word)
    if group == 0b00101 and variant in (0, 1):  # FMIN/FMAX
        return _dest_fpr(rd, word)
    if group == 0b01011:  # FSQRT (variant 0)
        if variant:
            _unsupported("INSN_RESERVED_ENCODING", "%s funct7 0x%02x" % (word, funct7))
        return _dest_fpr(rd, word)
    if group == 0b11000:  # FCVT int <- fp: rs2 0 w, 1 wu, 2 l, 3 lu
        if rs2 > 3:
            _unsupported("INSN_RESERVED_ENCODING", "%s fcvt rs2 %d" % (word, rs2))
        if rs2 in (2, 3) and variant:
            _unsupported("INSN_RESERVED_ENCODING",
                         "%s fcvt.l on a 32-bit format" % word)
        return _dest_gpr(rd, word)
    if group == 0b11010:  # FCVT fp <- int: rs2 0 w, 1 wu, 2 l, 3 lu
        if rs2 > 3:
            _unsupported("INSN_RESERVED_ENCODING", "%s fcvt rs2 %d" % (word, rs2))
        return _dest_fpr(rd, word)
    if group == 0b11100:  # FMV.X.* / FCLASS
        if rs2 != 0:
            _unsupported("INSN_UNSUPPORTED_ZFA",
                         "%s fmvh/fclass with rs2 %d is Zfa" % (word, rs2))
        if funct3 == 0:
            if fmt != 0:
                _unsupported("INSN_UNSUPPORTED_ZFA",
                             "%s fmv.x.d is Zfa; plain D has fmv.x.w" % word)
            return _dest_gpr(rd, word)
        if funct3 == 1:
            return _dest_gpr(rd, word)  # FCLASS
        _unsupported("INSN_RESERVED_ENCODING", "%s funct3 %d" % (word, funct3))
    if group == 0b11110:  # FMV.*.X
        if rs2 != 0 or funct3 != 0:
            _unsupported("INSN_RESERVED_ENCODING", "%s fmv.w.x form" % word)
        return _dest_fpr(rd, word)
    _unsupported("INSN_UNSUPPORTED_CLASS",
                 "%s F opcode funct7 0x%02x funct3 %d" % (word, funct7, funct3))


def _decode_load_fp(insn, word):
    rd = _bits(insn, 11, 7)
    funct3 = _bits(insn, 14, 12)
    mop = _bits(insn, 27, 26)
    if funct3 in (2, 3):  # FLW / FLD
        return {"dest": ("fpr", rd), "store": None, "csr": None,
                "cls": "flw" if funct3 == 2 else "fld"}
    if funct3 in (0, 5, 6, 7):  # vector unit-stride widths
        return _decode_vector_access(insn, word)
    _unsupported("INSN_UNSUPPORTED_CLASS",
                 "%s load-fp funct3 %d (FLH/FLB and vector whole-register/"
                 "indexed forms are outside the intersection)" % (word, funct3))


def _decode_store_fp(insn, word):
    funct3 = _bits(insn, 14, 12)
    if funct3 in (2, 3):  # FSW / FSD
        return {"dest": None, "store": 4 if funct3 == 2 else 8, "csr": None,
                "cls": "fsw" if funct3 == 2 else "fsd", "vector_store": False}
    if funct3 in (0, 5, 6, 7):
        return _decode_vector_access(insn, word)
    _unsupported("INSN_UNSUPPORTED_CLASS",
                 "%s store-fp funct3 %d (FSH/FSB and vector whole-register/"
                 "indexed forms are outside the intersection)" % (word, funct3))


def _decode_vector_access(insn, word):
    """Vector unit-stride load/store sharing the LOAD/STORE-FP opcodes."""
    mop = _bits(insn, 27, 26)
    if mop != 0:
        _unsupported("INSN_UNSUPPORTED_VECTOR_ACCESS",
                     "%s mop %d: only unit-stride is in the intersection"
                     % (word, mop))
    if _bits(insn, 25, 25) == 0:
        _unsupported("INSN_MASKED_VECTOR_UNDECLARED",
                     "%s is v0.t-masked; masked vector effects are an "
                     "explicit not-compared boundary, not compared" % word)
    width = {0: 1, 5: 2, 6: 4, 7: 8}[_bits(insn, 14, 12)]
    if insn & 0x7F == 0x07:
        return {"dest": ("vrf", _bits(insn, 11, 7)), "store": None,
                "csr": None, "cls": "vload", "vector_store": False}
    return {"dest": None, "store": None, "csr": None, "cls": "vstore",
            "vector_store": True, "vector_store_width": width}


def _decode_op_v(insn, word):
    """OP-V: vset*/scalar moves name scalar destinations; every other
    vector operation keeps its destination inside the VRF."""
    rd = _bits(insn, 11, 7)
    funct3 = _bits(insn, 14, 12)
    funct6 = _bits(insn, 31, 26)
    funct7 = _bits(insn, 31, 25)
    if funct3 == 7:
        if funct7 == 0x40:
            return _dest_gpr(rd, "vsetvl")  # funct7 1000000, rs2 = register
        if _bits(insn, 31, 30) == 0b11:
            return _dest_gpr(rd, "vsetivli")
        if _bits(insn, 31, 31) == 0:
            return _dest_gpr(rd, "vsetvli")
        _unsupported("INSN_RESERVED_ENCODING", "%s OP-V funct3 7 header" % word)
    if funct3 == 6:
        if _bits(insn, 31, 30) == 0b11:
            return _dest_gpr(rd, "vsetivli")
        if funct6 == 0b010000 and _bits(insn, 24, 20) == 0:
            return {"dest": ("vrf", rd), "store": None, "csr": None,
                    "cls": "vmv.s.x", "vector_store": False}
        _unsupported("INSN_UNSUPPORTED_CLASS", "%s OP-V funct3 6" % word)
    if funct3 == 4:
        if funct6 == 0b010000 and _bits(insn, 19, 15) == 0:
            return _dest_gpr(rd, "vmv.x.s")
        return {"dest": ("vrf", rd), "store": None, "csr": None,
                "cls": "opmvv", "vector_store": False}
    if funct3 == 3:
        if funct6 == 0b010000 and _bits(insn, 19, 15) == 0:
            return _dest_fpr(rd, "vfmv.f.s")
        return {"dest": ("vrf", rd), "store": None, "csr": None,
                "cls": "opfvf", "vector_store": False}
    if funct3 == 5:
        return {"dest": ("vrf", rd), "store": None, "csr": None,
                "cls": "opmvf", "vector_store": False}
    # 0 (OPIVV), 1 (OPFVV), 2 (OPIVI): VRF destinations
    return {"dest": ("vrf", rd), "store": None, "csr": None,
            "cls": "opvi-vv", "vector_store": False}


def _dest_gpr(rd, word):
    return {"dest": ("gpr", rd), "store": None, "csr": None, "cls": word,
            "vector_store": False}


def _dest_fpr(rd, word):
    return {"dest": ("fpr", rd), "store": None, "csr": None, "cls": word,
            "vector_store": False}


_SCALAR_LOADS = {0: "lb", 1: "lh", 2: "lw", 3: "ld", 4: "lbu", 5: "lhu", 6: "lwu"}
_SCALAR_STORES = {0: ("sb", 1), 1: ("sh", 2), 2: ("sw", 4), 3: ("sd", 8)}
_SYSTEM_FUNCT3 = {
    1: "csrrw", 2: "csrrs", 3: "csrrc",
    5: "csrrwi", 6: "csrrsi", 7: "csrrci",
}


def decode(insn):
    """Classify one instruction; raises UnsupportedInsn outside the
    intersection. insn must be the instruction bits, 16 or 32 bits."""
    if insn & 0xFFFF == insn and insn & 0b11 != 0b11:
        _unsupported("COMPRESSED_INSN_UNSUPPORTED",
                     "16-bit compressed encoding 0x%04x is outside the "
                     "supported intersection" % insn)
    if insn >> 32:
        _unsupported("INSN_RESERVED_ENCODING",
                     "bits above 32 set: 0x%08x" % insn)
    opcode = insn & 0x7F
    rd = _bits(insn, 11, 7)
    word = {0x37: "lui", 0x17: "auipc", 0x6F: "jal", 0x67: "jalr",
            0x63: "branch", 0x03: "load", 0x23: "store", 0x13: "op-imm",
            0x1B: "op-imm-32", 0x33: "op", 0x3B: "op-32", 0x0F: "fence",
            0x73: "system"}.get(opcode)
    if opcode == 0x37 or opcode == 0x17 or opcode == 0x6F or opcode == 0x67:
        return _dest_gpr(rd, word)
    if opcode == 0x63:
        return {"dest": None, "store": None, "csr": None, "cls": "branch",
                "vector_store": False}
    if opcode == 0x03:
        funct3 = _bits(insn, 14, 12)
        if funct3 == 7:
            _unsupported("INSN_RESERVED_ENCODING", "load funct3 7")
        return _dest_gpr(rd, _SCALAR_LOADS[funct3])
    if opcode == 0x07:
        return _decode_load_fp(insn, "vector-load")
    if opcode == 0x23:
        pair = _SCALAR_STORES.get(_bits(insn, 14, 12))
        if pair is None:
            _unsupported("INSN_RESERVED_ENCODING", "store funct3 %d"
                         % _bits(insn, 14, 12))
        return {"dest": None, "store": pair[1], "csr": None, "cls": pair[0],
                "vector_store": False}
    if opcode == 0x27:
        return _decode_store_fp(insn, "vector-store")
    if opcode == 0x13:
        return _decode_op_imm(insn, word, is_word=False)
    if opcode == 0x1B:
        return _decode_op_imm(insn, word, is_word=True)
    if opcode == 0x33:
        return _decode_op(insn, word, is_word=False)
    if opcode == 0x3B:
        return _decode_op(insn, word, is_word=True)
    if opcode == 0x43 or opcode == 0x47 or opcode == 0x4B or opcode == 0x4F:
        return _decode_op_fp(insn, "fma")
    if opcode == 0x53:
        return _decode_op_fp(insn, "fp")
    if opcode == 0x2F:
        _unsupported("AMO_UNSUPPORTED",
                     "atomics are outside the declared intersection")
    if opcode == 0x0F:
        if _bits(insn, 14, 12) == 1:
            _unsupported("FENCE_I_UNSUPPORTED_PAIR",
                         "FENCE.I adjudication is out of scope for this "
                         "reference pair")
        return {"dest": None, "store": None, "csr": None, "cls": "fence",
                "vector_store": False}
    if opcode == 0x73:
        funct3 = _bits(insn, 14, 12)
        if funct3 == 0:
            _unsupported("SYSTEM_TRAP_OPS_UNSUPPORTED",
                         "ecall/ebreak/mret/wfi and friends are outside the "
                         "declared intersection")
        csr_addr = _bits(insn, 31, 20)
        read = rd != 0
        if funct3 in (1, 5):
            write = True  # CSRRW/CSRRWI always write (x0/zimm 0 writes zero)
        else:
            # CSRRS/CSRRC and immediate forms with rs1=0/zimm=0 read only
            write = _bits(insn, 19, 15) != 0
        return {"dest": ("gpr", rd) if read else None, "store": None,
                "csr": {"addr": csr_addr, "read": read, "write": write,
                        "op": _SYSTEM_FUNCT3[funct3]},
                "cls": _SYSTEM_FUNCT3[funct3], "vector_store": False}
    if opcode == 0x57:
        return _decode_op_v(insn, "vector")
    _unsupported("INSN_UNSUPPORTED_OPCODE",
                 "opcode 0x%02x is outside the declared intersection" % opcode)
