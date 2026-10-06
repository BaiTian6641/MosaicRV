"""Independent RVV integer / state / memory oracle for the MosaicRV vector
corpus.  Standard library only, like the rest of tools/mosaic.

    from mosaic import vec_oracle
    result = vec_oracle.run_program(vec_corpus.PROGRAMS[0])

INDEPENDENCE

This module is a model of the RISC-V "V" vector extension, version 1.0,
specialised to the machine the delivered engine wires today:

  * VLEN = 128, ELEN = 64 (config/geometry/p2.json, CORE_VEC_VLEN),
  * the sixteen ALU families advertised by VEC_ALU_CAPS -- ADDSUB (0),
    WIDE (1), MUL (2), MULW (3), SHIFT (4), LOGIC (6), MINMAX (7), CMP (8),
    SAT (9), MASKLOG (10), MASKPFX (11), SLIDE (12), GATHER (13), COMPRESS
    (14), REDUCE (15), REDWIDE (16) -- plus unit-stride vector load/store
    (VEC_LSU_CAPS = 1),
  * legal LMULs: integer 1/2/4/8 and fractional 1/2, 1/4, 1/8 under the
    SEW <= LMUL*ELEN constraint, with vlmul == 4 reserved -> vill.

Its only input is a declared program definition (ops + input regions).  It
never imports or parses the RTL, the assembler output, an ELF or a Nemu
trace.  Anything outside the implemented op table raises VecUnsupported
naming the mnemonic -- an unsupported op is never echoed, never a no-op.
Conditions the architecture defines as illegal-instruction traps raise
VecIllegal naming the reason; --record refuses to emit such a program.

TWO INDEPENDENT DERIVATIONS

Where a result is not a one-liner it is computed twice, by structurally
different methods, and the two must agree before the oracle reports a value
(the scalar tools/host_oracle.py follows the same rule):

  * vmul/vmulh/vmulhu/vmulhsu: big-integer product vs 16-bit limb schoolbook.
  * vwadd/vwsub: big-integer sum vs bit-serial ripple-carry over 2*SEW bits.
  * vadd/vsub: masked-word sum vs the same ripple-carry at SEW bits.
  * shifts: Python shift vs binary-string slicing.
  * saturating add/sub: clamp-by-comparison vs sign/borrow overflow
    detection then saturate-to-extreme.
  * averaging (vaadd/vasub): exact-value rounding vs a binary-string
    quotient derivation of the same vxrm table.
  * reductions: sequential left fold vs pairwise tree fold.
  * mask prefix (vmsbf/vmsif/vmsof): per-element scan vs first-set-index
    arithmetic.
  * slide: per-element index arithmetic vs whole-image byte copy.
  * gather: element indexing vs byte-slice extraction from the source image.
  * compress: append loop vs popcount-of-lower-mask positioning.

NORM ANCHORS

Each op carries the semantic line from the ratified spec as its anchor, e.g.
"# vadd: vd[i] = (vs2[i] + vs1[i])".  The derivations implement those lines,
not a copy of any implementation in this repository.

LEGAL-CHOICE (AGNOSTIC) TRACKING

Three kinds of architectural value are classified separately:

  * DEFINED -- the spec fixes the value; checked byte-exactly and hashed
    into the signature.
  * POLICY (vta/vma agnostic) -- the norm allows the implementation to
    retain the old value or write all-ones, whole element (per bit
    retained-or-set for a mask-register byte, with the instruction-specific
    mask-tail rules).  Policy elements are never hashed into a signature
    (the value is choice-dependent), but they are NOT skipped: the generated
    program verifies each stored policy element against its legal set
    {retained old, all-ones}, so an invalid third value fails the run.  The
    retained-old alternative is recorded only when the old value was itself
    architecturally defined.
  * POWER-ON -- initial VRF contents are unconstrained and are a different
    category from policy freedom.  A store of a power-on byte is refused at
    record time (definitions must seed the destination or trim the store);
    it is never hashed and never checked.

Prestart elements (vstart > 0) are not executed: they retain their old
value, which is defined exactly when the register was seeded.  vstart itself
is permissive: a value >= vl simply executes no elements and clears after
the instruction; it is not generically illegal.
"""

from __future__ import annotations

import json

MASK64 = (1 << 64) - 1

VLEN = 128
ELEN = 64
VBYTES = VLEN // 8
NVREG = 32

SEW_FROM_CODE = {0: 8, 1: 16, 2: 32, 3: 64}
SEW_TO_CODE = {sew: code for code, sew in SEW_FROM_CODE.items()}
LMUL_EXP = {0: 0, 1: 1, 2: 2, 3: 3, 5: -3, 6: -2, 7: -1}

FAMILY_NAMES = {
    0: "ADDSUB", 1: "WIDE", 2: "MUL", 3: "MULW", 4: "SHIFT", 5: "NARROW",
    6: "LOGIC", 7: "MINMAX", 8: "CMP", 9: "SAT", 10: "MASKLOG",
    11: "MASKPFX", 12: "SLIDE", 13: "GATHER", 14: "COMPRESS", 15: "REDUCE",
    16: "REDWIDE",
}


class OracleError(Exception):
    pass


class VecUnsupported(OracleError):
    """Raised for any operation outside the implemented table.  Names the op."""

    def __init__(self, mnemonic: str, why: str):
        super().__init__("%s: %s" % (mnemonic, why))
        self.mnemonic = mnemonic


class VecIllegal(OracleError):
    """A condition the architecture defines as an illegal-instruction trap."""


class CrosscheckError(OracleError):
    """Two independent derivations disagreed: fail loudly, never guess."""


def _check(condition: bool, what: str) -> None:
    if not condition:
        raise CrosscheckError(what)


# --------------------------------------------------------------------------
# bit helpers
# --------------------------------------------------------------------------

def sewn(value: int, sew: int) -> int:
    """Truncate to sew bits (modulo 2^SEW arithmetic)."""
    return value & ((1 << sew) - 1)


def sgn(value: int, sew: int) -> int:
    """Interpret the low sew bits as a two's-complement integer."""
    value &= (1 << sew) - 1
    return value - (1 << sew) if value & (1 << (sew - 1)) else value


def zext_to64(value: int, sew: int) -> int:
    return value & ((1 << sew) - 1)


def elem_bytes(value: int, sew: int) -> bytes:
    return (value & ((1 << sew) - 1)).to_bytes(sew // 8, "little")


def elems_txt(values: list, sew: int) -> str:
    return "[" + ", ".join("0x%0*x" % (sew // 4, v) for v in values) + "]"


def fnv1a64(data: bytes) -> int:
    """FNV-1a 64: the corpus signature digest (a convention, not a claim)."""
    h = 0xCBF29CE484222325
    for byte in data:
        h = ((h ^ byte) * 0x100000001B3) & MASK64
    return h


# --------------------------------------------------------------------------
# second derivations
# --------------------------------------------------------------------------

def _limbs(value: int, sew: int, is_signed: bool) -> list:
    """Split a sew-bit value into 16-bit limbs, sign-adjusting the top limb."""
    n16 = max(sew // 16, 1)
    raw = [(value >> (16 * i)) & 0xFFFF for i in range(n16)]
    if is_signed and raw[n16 - 1] & 0x8000:
        raw[n16 - 1] -= 0x10000
    return raw


def mul_limb_product(a: int, b: int, sew: int, signed_a: bool,
                     signed_b: bool) -> int:
    """2*SEW-bit product from a 16-bit limb schoolbook multiply.

    A different decomposition of the same problem than the big-integer path:
    agreement between the two is evidence, not a tautology (the scalar
    oracle applies the same rule to MULH).
    """
    n16 = max(sew // 16, 1)
    la = _limbs(a, sew, signed_a)
    lb = _limbs(b, sew, signed_b)
    product = 0
    for i in range(n16):
        for j in range(n16):
            product += la[i] * lb[j] << (16 * (i + j))
    return product & ((1 << (2 * sew)) - 1)


def ripple_add(a: int, b: int, bits: int, subtract: bool = False) -> int:
    """Bit-serial ripple-carry add over `bits` bits (sub: two's complement).

    The second derivation for add/sub and widening add/sub: an explicit
    carry chain rather than Python integer arithmetic.
    """
    result = 0
    carry = 1 if subtract else 0
    mask = (1 << bits) - 1
    a &= mask
    b &= mask
    if subtract:
        b = (~b) & mask
    for i in range(bits):
        total = ((a >> i) & 1) + ((b >> i) & 1) + carry
        result |= (total & 1) << i
        carry = total >> 1
    return result


def shift_by_string(value: int, sew: int, amount: int, direction: str) -> int:
    """Shift via binary-string slicing (second derivation for SHIFT)."""
    sh = amount & (sew - 1)
    bits = format(value & ((1 << sew) - 1), "0%db" % sew)
    if sh == 0:
        return int(bits, 2)
    if direction == "left":
        return int(bits[sh:] + "0" * sh, 2)
    if direction == "right_logical":
        return int("0" * sh + bits[:sew - sh], 2)
    if direction == "right_arith":
        fill = "1" if bits[0] == "1" else "0"
        return int(fill * sh + bits[:sew - sh], 2)
    raise OracleError("bad shift direction %r" % direction)


def sat_add_sub(a: int, b: int, sew: int, sub: bool, unsigned: bool) -> tuple:
    """Saturating add/sub, primary derivation: exact math then clamp.

    # vsadd: "saturating add of vs2 and vs1" -- overflow clamps to the
    largest/smallest representable value and sets vxsat.
    Returns (result_word, saturated).
    """
    max_u = (1 << sew) - 1
    if unsigned:
        av, bv = zext_to64(a, sew), zext_to64(b, sew)
        if sub:
            return (av - bv, 0) if av >= bv else (0, 1)
        total = av + bv
        return (max_u, 1) if total > max_u else (total, 0)
    av, bv = sgn(a, sew), sgn(b, sew)
    total = (av - bv) if sub else (av + bv)
    if total > (1 << (sew - 1)) - 1:
        return (1 << (sew - 1)) - 1, 1
    if total < -(1 << (sew - 1)):
        return 1 << (sew - 1), 1
    return total & max_u, 0


def sat_add_sub_overflow(a: int, b: int, sew: int, sub: bool,
                         unsigned: bool) -> tuple:
    """Saturating add/sub, second derivation: detect overflow by sign /
    borrow analysis on the wrapped result, then clamp to the extreme."""
    mask = (1 << sew) - 1
    max_u, min_s = mask, 1 << (sew - 1)
    max_s = (1 << (sew - 1)) - 1
    av, bv = a & mask, b & mask
    r = ((av - bv) if sub else (av + bv)) & mask
    if unsigned:
        if sub:
            return (r, 0) if av >= bv else (0, 1)
        return (r, 0) if r >= av else (max_u, 1)
    sa = (av >> (sew - 1)) & 1
    sb = (bv >> (sew - 1)) & 1
    sr = (r >> (sew - 1)) & 1
    overflow = ((sa != sb) and (sr != sa)) if sub else \
               ((sa == sb) and (sr != sa))
    if not overflow:
        return r, 0
    return (min_s if sa else max_s), 1


def average_round(full: int, sew: int, vxrm: int, signed: bool) -> int:
    """Averaging, primary derivation: exact value, drop one bit per vxrm.

    # vaadd: "shift right by one, rounding per vxrm" (rnu/rne/rdn/rod).
    """
    dropped = full & 1
    shifted = full >> 1
    if vxrm == 0:                       # rnu: round to nearest, ties up
        adj = dropped
    elif vxrm == 1:                     # rne: round to nearest, ties to even
        adj = dropped & (shifted & 1)
    elif vxrm == 2:                     # rdn: round down (truncate)
        adj = 0
    elif vxrm == 3:                     # rod: round to odd
        adj = dropped & ((~shifted) & 1)
    else:
        raise OracleError("bad vxrm %d" % vxrm)
    return sewn(shifted + adj, sew)


def average_round_string(full: int, sew: int, vxrm: int) -> int:
    """Averaging, second derivation: binary-string quotient.

    The exact sum is rendered as a (sew+1)-bit two's-complement string, the
    dropped bit sliced off, the quotient re-read as a sew-bit word, and the
    same vxrm table applied from (dropped, quotient lsb).  Handles negative
    sums because the string is the two's-complement image, so agreement with
    average_round is evidence about the arithmetic, not about shared code.
    """
    width = sew + 1
    word = full & ((1 << width) - 1)
    bits = format(word, "0%db" % width)
    dropped = int(bits[-1])
    qbits = bits[:-1]
    q = int(qbits, 2)
    if qbits[0] == "1":
        q -= 1 << sew
    qlsb = q & 1
    if vxrm == 0:
        adj = dropped
    elif vxrm == 1:
        adj = dropped & qlsb
    elif vxrm == 2:
        adj = 0
    elif vxrm == 3:
        adj = dropped & (qlsb ^ 1)
    else:
        raise OracleError("bad vxrm %d" % vxrm)
    return sewn(q + adj, sew)


def fold_seq(elements: list, sew: int, op: str) -> int:
    """Sequential left fold (primary derivation for reductions)."""
    acc = elements[0]
    for value in elements[1:]:
        acc = _reduce_pair(acc, value, sew, op)
    return sewn(acc, sew)


def fold_tree(elements: list, sew: int, op: str) -> int:
    """Pairwise tree fold (second derivation): a different association
    order than fold_seq."""
    layer = list(elements)
    while len(layer) > 1:
        nxt = []
        for i in range(0, len(layer) - 1, 2):
            nxt.append(_reduce_pair(layer[i], layer[i + 1], sew, op))
        if len(layer) & 1:
            nxt.append(layer[-1])
        layer = nxt
    return sewn(layer[0], sew)


def _reduce_pair(x: int, y: int, sew: int, op: str) -> int:
    if op == "sum":
        return x + y
    if op == "and":
        return x & y
    if op == "or":
        return x | y
    if op == "xor":
        return x ^ y
    if op == "minu":
        return x if (x & ((1 << sew) - 1)) <= (y & ((1 << sew) - 1)) else y
    if op == "maxu":
        return x if (x & ((1 << sew) - 1)) >= (y & ((1 << sew) - 1)) else y
    if op == "min":
        return x if sgn(x, sew) <= sgn(y, sew) else y
    if op == "max":
        return x if sgn(x, sew) >= sgn(y, sew) else y
    raise OracleError("bad reduce op %r" % op)


def prefix_by_scan(src_bits: list, kind: str) -> list:
    """Mask prefix, primary derivation: per-element scan of the spec rule.

    # vmsbf: dest[i] = 1 when no set bit exists in source[0..i)
    # vmsif: dest[i] = 1 up to and including the first set bit
    # vmsof: dest[i] = 1 only at the first set bit
    """
    out = []
    for i in range(len(src_bits)):
        before = any(src_bits[j] for j in range(i))
        here = bool(src_bits[i])
        if kind == "bf":
            out.append(0 if (before or here) else 1)
        elif kind == "if":
            out.append(0 if (before or here) else 1)
        elif kind == "of":
            out.append(1 if (not before) and here else 0)
        else:
            raise OracleError("bad prefix kind %r" % kind)
    if kind == "if":                     # inclusive of the first set bit
        for i, bit in enumerate(src_bits):
            if bit:
                out[i] = 1
                break
    return out


def prefix_by_first_set(src_bits: list, kind: str) -> list:
    """Mask prefix, second derivation: arithmetic on the first-set index."""
    n = len(src_bits)
    k = n
    for i, bit in enumerate(src_bits):
        if bit:
            k = i
            break
    if kind == "bf":
        return [1 if i < k else 0 for i in range(n)]
    if kind == "if":
        return [1 if i <= k else 0 for i in range(n)]
    if kind == "of":
        return [1 if i == k < n else 0 for i in range(n)]
    raise OracleError("bad prefix kind %r" % kind)


# --------------------------------------------------------------------------
# register file / state
# --------------------------------------------------------------------------

class VReg:
    """One 128-bit vector register.

    Per byte: value, defined flag, reason, and -- for policy-marked bytes --
    the two snapshots the agnostic policy legally admits: the retained old
    value (pold) and the value the operation would have computed over the
    full width (pcomp).  A stored policy byte must be old, all-ones, or the
    computed value per bit; anything else is a mutant.
    """

    __slots__ = ("value", "defined", "why", "pold", "pcomp")

    def __init__(self):
        self.value = bytearray(VBYTES)
        self.defined = [False] * VBYTES
        self.why = ["power-on"] * VBYTES
        self.pold = bytearray(VBYTES)
        self.pcomp = bytearray(VBYTES)


class VecState:
    def __init__(self):
        self.vreg = [VReg() for _ in range(NVREG)]
        self.vsew_code = 0
        self.vlmul_code = 0
        self.vta = 0
        self.vma = 0
        self.vill = True
        self.vl = 0
        self.vstart = 0
        self.vxrm = 0
        self.vxsat = 0
        self.mem = {}

    # ---------------- vtype / vl ----------------

    @property
    def sew(self) -> int:
        return SEW_FROM_CODE[self.vsew_code]

    @property
    def lmul_exp(self) -> int:
        return LMUL_EXP[self.vlmul_code]

    @property
    def vlmax(self) -> int:
        # VLMAX = LMUL * VLEN / SEW (exact for integer and fractional LMUL)
        if self.lmul_exp >= 0:
            return ((1 << self.lmul_exp) * VLEN) // self.sew
        return (VLEN >> -self.lmul_exp) // self.sew

    def vtype_word(self) -> int:
        return ((self.vill & 1) << 8) | ((self.vma & 1) << 7) | \
               ((self.vta & 1) << 6) | (self.vsew_code << 3) | self.vlmul_code

    def set_vtype(self, vtypei: int, avl) -> None:
        """vsetvli: vl = min(avl, VLMAX); vill on reserved/illegal vtype."""
        vlmul = vtypei & 7
        vsew = (vtypei >> 3) & 7
        vta = (vtypei >> 6) & 1
        vma = (vtypei >> 7) & 1
        if vlmul == 4 or vsew not in SEW_FROM_CODE:
            raise VecIllegal("vsetvli: vtypei=%#x is reserved (vlmul=4 / "
                             "vsew > ELEN)" % vtypei)
        sew_bits = SEW_FROM_CODE[vsew]
        e = LMUL_EXP[vlmul]
        # SEW <= LMUL*ELEN must hold; the descriptor refuses the rest.
        limit = (1 << e) * ELEN if e >= 0 else ELEN >> -e
        if sew_bits > limit or sew_bits > ELEN:
            raise VecIllegal("vsetvli: SEW=%d exceeds LMUL*ELEN=%d "
                             "(vtypei=%#x reserved)" % (sew_bits, limit,
                                                        vtypei))
        self.vill = 0
        self.vsew_code, self.vlmul_code = vsew, vlmul
        self.vta, self.vma = vta, vma
        vlmax = self.vlmax
        self.vl = vlmax if avl is None else min(int(avl), vlmax)

    # ---------------- group element plumbing ----------------

    def group_regs(self, lmul_exp: int) -> int:
        return 1 if lmul_exp < 0 else 1 << lmul_exp

    def check_group(self, base: int, lmul_exp: int, what: str) -> None:
        n = self.group_regs(lmul_exp)
        if base % n or base + n > NVREG:
            raise VecIllegal("%s: register group v%d..v%d misaligned or "
                             "past v31" % (what, base, base + n - 1))

    def read_elem(self, base: int, lmul_exp: int, sew: int, i: int) -> int:
        esize = sew // 8
        reg = base + (i * esize) // VBYTES
        off = (i * esize) % VBYTES
        return int.from_bytes(self.vreg[reg].value[off:off + esize], "little")

    def write_elem(self, base: int, lmul_exp: int, sew: int, i: int,
                   value: int, why: str) -> None:
        esize = sew // 8
        reg = base + (i * esize) // VBYTES
        off = (i * esize) % VBYTES
        vr = self.vreg[reg]
        vr.value[off:off + esize] = elem_bytes(value, sew)
        for k in range(esize):
            vr.defined[off + k] = True
            vr.why[off + k] = why

    def touch_elem(self, base: int, lmul_exp: int, sew: int, i: int,
                   reason: str) -> None:
        """Mark an element policy-agnostic (tail/mask agnostic): the DUT may
        retain the old element value or write all-ones, whole element.  The
        retained-old alternative is only a verifiable constraint when the
        old value was itself architecturally defined (seeded, loaded or
        computed); over a power-on old value nothing is constrained, so the
        element is marked unconstrained and any store of it is refused."""
        esize = sew // 8
        reg = base + (i * esize) // VBYTES
        off = (i * esize) % VBYTES
        vr = self.vreg[reg]
        old_defined = all(vr.defined[off:off + esize])
        for k in range(esize):
            if old_defined:
                vr.pold[off + k] = vr.value[off + k]
                vr.defined[off + k] = False
                vr.why[off + k] = reason
            else:
                vr.defined[off + k] = False
                vr.why[off + k] = reason + "+power-on-old"

    def read_mask_bits(self, base: int, count: int) -> list:
        return [(self.vreg[base].value[i >> 3] >> (i & 7)) & 1
                for i in range(count)]

    def write_mask_bits_status(self, base: int, bits: list,
                               status: list, computed: list = None,
                               computed_avail: list = None) -> None:
        """Apply per-bit statuses (see _write_mask_dest) at byte granularity.

        'w'/'k' bytes are defined: computed bits written, retained bits kept.
        'p' bytes keep their old value (pold) and the value the operation
        would have computed over the full width (pcomp, where the operation
        defines one; where it does not, the old bit), so a stored policy
        byte verifies against {retained old, all-ones, computed} per bit.
        'u' bytes stay power-on.  A byte mixing 'p' with 'w'/'k' is refused
        (the corpus never produces it).
        """
        vr = self.vreg[base]
        if computed is None:
            computed = [0] * VLEN
            computed_avail = [False] * VLEN
        for k in range(VBYTES):
            lanes = range(8 * k, 8 * k + 8)
            kinds = {status[i] for i in lanes}
            if "p" in kinds:
                if kinds - {"p"}:
                    raise VecIllegal(
                        "mask destination byte %d mixes policy bits with "
                        "defined bits (keep vl a multiple of 8)" % k)
                old_byte = vr.value[k]
                comp_byte = 0
                for i in lanes:
                    bit = 1 << (i & 7)
                    # a bit the operation does not define falls back to the
                    # retained old bit, keeping the byte check exact for it
                    if computed_avail[i]:
                        if computed[i]:
                            comp_byte |= bit
                    elif old_byte & bit:
                        comp_byte |= bit
                vr.pold[k] = old_byte
                vr.pcomp[k] = comp_byte
                vr.defined[k] = False
                vr.why[k] = "mask-policy"
                continue
            if "u" in kinds:
                vr.defined[k] = False
                vr.why[k] = "power-on"
                continue
            byte = 0
            for i in lanes:
                if bits[i]:
                    byte |= 1 << (i & 7)
            vr.value[k] = byte
            vr.defined[k] = True

    # ---------------- group overlap ----------------

    def groups_overlap(self, a: int, b: int, lmul_exp: int = None) -> bool:
        if lmul_exp is None:
            lmul_exp = self.lmul_exp
        n = self.group_regs(lmul_exp)
        return not (a + n <= b or b + n <= a)


# --------------------------------------------------------------------------
# the interpreter
# --------------------------------------------------------------------------

class RunResult:
    def __init__(self):
        self.res = bytearray()
        self.res_defined = []
        self.res_why = []
        self.state = {}            # name -> value, from csrr steps
        self.traps = []
        self.derivation = []       # lines for the emitted .S header
        self.config_log = []       # vsetvli outcomes
        self.policy = []           # legal-choice regions the DUT must satisfy
        self.fill = []             # never-stored res gaps (.bss fill)

    def finalise(self) -> None:
        gap = 0
        for i, dfn in enumerate(self.res_defined):
            if not dfn and self.res_why[i] == "bss-fill":
                gap += 1
            else:
                if gap:
                    self.fill.append({"offset": i - gap, "count": gap,
                                      "reason": "bss-fill"})
                gap = 0
        if gap:
            self.fill.append({"offset": len(self.res_defined) - gap,
                              "count": gap, "reason": "bss-fill"})

    def defined_blocks(self) -> list:
        blocks = []
        i = 0
        n = len(self.res_defined)
        while i < n:
            if self.res_defined[i]:
                j = i
                while j < n and self.res_defined[j]:
                    j += 1
                blocks.append({"offset": i,
                               "bytes": bytes(self.res[i:j]).hex()})
                i = j
            else:
                i += 1
        return blocks


OP_BY_NAME = {}


def op(*names):
    def register(fn):
        for name in names:
            OP_BY_NAME[name] = fn
        return fn
    return register


def refuse_family(mnemonic: str, family_no: int, why: str):
    def handler(state: VecState, step: dict, run: "RunResult", inputs: dict):
        raise VecUnsupported(
            mnemonic, "%s (family %d %s) is not implemented by this oracle: %s"
            % (mnemonic, family_no, FAMILY_NAMES[family_no], why))
    return handler


def _xval(inputs: dict, step: dict) -> int:
    xname = step.get("x")
    if xname is None:
        raise OracleError("op needs an x operand: %r" % (step,))
    regs = inputs.get("x", {})
    if xname not in regs:
        raise OracleError("input x register %r not declared" % xname)
    return int(regs[xname]) & MASK64


def _imm(step: dict) -> int:
    imm = step.get("imm")
    if imm is None:
        raise OracleError("op needs an immediate: %r" % (step,))
    if not -16 <= imm <= 31:
        raise OracleError("immediate out of the 5-bit encodeable range: %d"
                          % imm)
    return imm


def _active_range(state: VecState) -> tuple:
    """Prestart applies: elements [0, vstart) are not executed."""
    return min(state.vstart, state.vl), state.vl


def _sew_operands(state: VecState, step: dict, inputs: dict,
                  forms: str) -> list:
    """Read the vs1 / scalar / immediate operand as a per-element list."""
    sew = state.sew
    if forms.endswith(".vv"):
        vs1 = step["vs1"]
        return [state.read_elem(vs1, state.lmul_exp, sew, i)
                for i in range(state.vl)]
    if forms.endswith(".vx"):
        return [_xval(inputs, step)] * state.vl
    return [sewn(_imm(step), sew)] * state.vl


def _apply_elementwise(state: VecState, step: dict, vd: int, values: list,
                       sew: int, why: str, lmul_exp: int = None) -> None:
    """Write computed elements with mask / vstart / tail policy applied."""
    if lmul_exp is None:
        lmul_exp = state.lmul_exp
    state.check_group(vd, lmul_exp, "destination")
    masked = bool(step.get("mask"))
    mask = state.read_mask_bits(0, state.vl) if masked else [1] * state.vl
    lo, _hi = _active_range(state)
    for i in range(state.vl):
        if i < lo:
            continue                                   # prestart: untouched
        if not mask[i]:
            if state.vma:
                state.touch_elem(vd, lmul_exp, sew, i,
                                 "mask-off-agnostic(vma=1)")
            continue
        state.write_elem(vd, lmul_exp, sew, i, values[i], why)
    vlmax = (state.group_regs(lmul_exp) * VLEN) // sew
    for i in range(state.vl, vlmax):
        if state.vta:
            state.touch_elem(vd, lmul_exp, sew, i, "tail-agnostic(vta=1)")


def _no_op_when_vl0(state: VecState, run: RunResult, name: str) -> bool:
    """Element ops with vl = 0 execute no elements: a defined no-op."""
    if state.vl == 0:
        run.derivation.append("%s: vl = 0, no elements executed" % name)
        return True
    return False


# ---------------- ADDSUB (family 0) ----------------------------------------

@op("vadd.vv", "vadd.vx", "vadd.vi", "vsub.vv", "vsub.vx",
    "vrsub.vx", "vrsub.vi")
def _op_addsub(state, step, run, inputs):
    """# vadd: vd[i] = vs2[i] + vs1[i]
    # vsub: vd[i] = vs2[i] - vs1[i]
    # vrsub: vd[i] = x[i] - vs2[i].  All modulo 2^SEW."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    vs2 = step["vs2"]
    src2 = [state.read_elem(vs2, state.lmul_exp, sew, i)
            for i in range(state.vl)]
    operand = _sew_operands(state, step, inputs, name)
    if name.startswith("vadd"):
        kind = "add"
    elif name.startswith("vsub"):
        kind = "sub"
    else:
        kind = "rsub"
    values = []
    for i in range(state.vl):
        a, b = src2[i], operand[i]
        if kind == "add":
            value = sewn(a + b, sew)
            _check(ripple_add(a, b, sew) == value,
                   "addsub ripple mismatch at %d" % i)
        elif kind == "sub":
            value = sewn(a - b, sew)
            _check(ripple_add(a, b, sew, subtract=True) == value,
                   "subsub ripple mismatch at %d" % i)
        else:
            value = sewn(b - a, sew)
            _check(ripple_add(b, a, sew, subtract=True) == value,
                   "vrsub ripple mismatch at %d" % i)
        values.append(value)
    _apply_elementwise(state, step, step["vd"], values, sew, "computed")
    glyph = {"add": "+", "sub": "-", "rsub": "scalar - A[i]"}[kind]
    run.derivation.append("%s: vd[i] = A[i] %s B, mod 2^%d -> %s"
                          % (name, glyph, sew, elems_txt(values, sew)))


# ---------------- WIDE (family 1) ------------------------------------------

@op("vwaddu.vv", "vwaddu.vx", "vwaddu.vi", "vwadd.vv", "vwadd.vx", "vwadd.vi",
    "vwsubu.vv", "vwsubu.vx", "vwsubu.vi", "vwsub.vv", "vwsub.vx", "vwsub.vi")
def _op_wide(state, step, run, inputs):
    """# vwadd(u): vd[i] = extend(vs2[i]) +/- extend(vs1[i]) at 2*SEW,
    destination EMUL = 2*LMUL."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    sew2 = sew * 2
    if sew2 > ELEN:
        raise VecIllegal("%s: 2*SEW=%d exceeds ELEN=%d (refused)"
                         % (name, sew2, ELEN))
    signed = "vwaddu" not in name and "vwsubu" not in name
    sub = "vwsub" in name
    vs2 = step["vs2"]
    src2 = [state.read_elem(vs2, state.lmul_exp, sew, i)
            for i in range(state.vl)]
    src1 = _sew_operands(state, step, inputs, name)
    values = []
    for i in range(state.vl):
        a, b = src2[i], src1[i]
        if signed:
            av, bv = sgn(a, sew), sgn(b, sew)
        else:
            av, bv = zext_to64(a, sew), zext_to64(b, sew)
        total = (av - bv) if sub else (av + bv)
        value = sewn(total, sew2)
        # second derivation: ripple-carry over 2*SEW bits on extended words
        wide_mask = (1 << sew2) - 1
        aa = av & wide_mask
        bb = bv & wide_mask
        total2 = ripple_add(aa, bb, sew2, subtract=sub)
        _check(total2 == value, "wide ripple mismatch at %d" % i)
        values.append(value)
    _apply_elementwise(state, step, step["vd"], values, sew2,
                       "computed-wide", lmul_exp=state.lmul_exp + 1)
    run.derivation.append(
        "%s: vd[i] = %s(A[i]) %s %s(B) at 2*SEW=%d -> %s"
        % (name, "sext" if signed else "zext", "-" if sub else "+",
           "sext" if signed else "zext", sew2, elems_txt(values, sew2)))


# ---------------- MUL (family 2) -------------------------------------------

@op("vmul.vv", "vmul.vx", "vmulh.vv", "vmulh.vx", "vmulhu.vv", "vmulhu.vx",
    "vmulhsu.vv", "vmulhsu.vx")
def _op_mul(state, step, run, inputs):
    """# vmul: vd[i] = low SEW bits of the product
    # vmulh/vmulhu/vmulhsu: high half, signed / unsigned / signed-unsigned."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    vs2 = step["vs2"]
    src2 = [state.read_elem(vs2, state.lmul_exp, sew, i)
            for i in range(state.vl)]
    src1 = _sew_operands(state, step, inputs, name)
    sa = "vmulhu" not in name
    sb = sa and "vmulhsu" not in name
    low = name.startswith("vmul.")
    values = []
    for i in range(state.vl):
        a, b = src2[i], src1[i]
        product = (sgn(a, sew) if sa else zext_to64(a, sew)) * \
                  (sgn(b, sew) if sb else zext_to64(b, sew))
        full = product & ((1 << (2 * sew)) - 1)
        limb_full = mul_limb_product(a, b, sew, sa, sb)
        _check(limb_full == full, "mul limb mismatch at %d" % i)
        values.append((full & ((1 << sew) - 1)) if low else (full >> sew))
    _apply_elementwise(state, step, step["vd"], values, sew, "computed")
    run.derivation.append("%s: %s half of the SEW-bit product -> %s"
                          % (name, "low" if low else "high",
                             elems_txt(values, sew)))


# ---------------- MULW (family 3) ------------------------------------------

@op("vwmul.vv", "vwmul.vx", "vwmulu.vv", "vwmulu.vx", "vwmulsu.vv",
    "vwmulsu.vx")
def _op_mulw(state, step, run, inputs):
    """# vwmul(u/su): vd[i] = widening product at 2*SEW; EMUL = 2*LMUL."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    sew2 = sew * 2
    if sew2 > ELEN:
        raise VecIllegal("%s: 2*SEW=%d exceeds ELEN=%d (refused)"
                         % (name, sew2, ELEN))
    sa = "vwmulu" not in name
    sb = sa and "vwmulsu" not in name
    vs2 = step["vs2"]
    src2 = [state.read_elem(vs2, state.lmul_exp, sew, i)
            for i in range(state.vl)]
    src1 = _sew_operands(state, step, inputs, name)
    values = []
    for i in range(state.vl):
        a, b = src2[i], src1[i]
        av = sgn(a, sew) if sa else zext_to64(a, sew)
        bv = sgn(b, sew) if sb else zext_to64(b, sew)
        full = (av * bv) & ((1 << sew2) - 1)
        # second derivation: sign-magnitude composition
        negative = (av < 0) ^ (bv < 0)
        magnitude = (abs(av) * abs(bv)) & ((1 << sew2) - 1)
        alt = sewn(-magnitude, sew2) if negative else magnitude
        _check(alt == full, "mulw sign-magnitude mismatch at %d" % i)
        values.append(full)
    _apply_elementwise(state, step, step["vd"], values, sew2,
                       "computed-wide", lmul_exp=state.lmul_exp + 1)
    run.derivation.append("%s: widening product at 2*SEW=%d -> %s"
                          % (name, sew2, elems_txt(values, sew2)))


# ---------------- SHIFT (family 4) ------------------------------------------

@op("vsll.vv", "vsll.vx", "vsll.vi", "vsrl.vv", "vsrl.vx", "vsrl.vi",
    "vsra.vv", "vsra.vx", "vsra.vi")
def _op_shift(state, step, run, inputs):
    """# vsll/vsrl/vsra: vd[i] = vs2[i] shifted by the low log2(SEW) bits of
    the shift operand."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    vs2 = step["vs2"]
    src2 = [state.read_elem(vs2, state.lmul_exp, sew, i)
            for i in range(state.vl)]
    if name.endswith(".vi"):
        src1 = [_imm(step) & 0x1F] * state.vl
    else:
        src1 = _sew_operands(state, step, inputs, name)
    direction = ("left" if "vsll" in name else
                 "right_logical" if "vsrl" in name else "right_arith")
    values = []
    for i in range(state.vl):
        amount = src1[i] & (sew - 1)
        word = src2[i] & ((1 << sew) - 1)
        if direction == "left":
            direct = sewn(word << amount, sew)
        elif direction == "right_logical":
            direct = word >> amount
        else:
            direct = sewn(sgn(word, sew) >> amount, sew)
        alt = shift_by_string(word, sew, amount, direction)
        _check(alt == direct, "shift string-derivation mismatch at %d" % i)
        values.append(direct)
    _apply_elementwise(state, step, step["vd"], values, sew, "computed")
    run.derivation.append("%s: %s by the low log2(SEW) amount bits -> %s"
                          % (name, direction.replace("_", " "),
                             elems_txt(values, sew)))


# ---------------- NARROW (family 5): refused -------------------------------

def _refuse(mnemonic: str, why: str):
    OP_BY_NAME[mnemonic] = refuse_family(mnemonic, 5, why)


_refuse("vnsrl.vv", "NARROW is deliberately not advertised by VEC_ALU_CAPS")
_refuse("vnsrl.vx", "NARROW is deliberately not advertised by VEC_ALU_CAPS")
_refuse("vnsra.vv", "NARROW is deliberately not advertised by VEC_ALU_CAPS")
_refuse("vnsra.vx", "NARROW is deliberately not advertised by VEC_ALU_CAPS")
_refuse("vnclipu.vv", "NARROW is deliberately not advertised by VEC_ALU_CAPS")
_refuse("vnclip.vv", "NARROW is deliberately not advertised by VEC_ALU_CAPS")


# ---------------- LOGIC (family 6) ------------------------------------------

@op("vand.vv", "vand.vx", "vand.vi", "vor.vv", "vor.vx", "vor.vi",
    "vxor.vv", "vxor.vx", "vxor.vi", "vnot.v")
def _op_logic(state, step, run, inputs):
    """# vand/vor/vxor: bitwise on SEW-bit elements; vnot: vd[i] = ~vs2[i]."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    vs2 = step["vs2"]
    src2 = [state.read_elem(vs2, state.lmul_exp, sew, i)
            for i in range(state.vl)]
    if name == "vnot.v":
        operand = [0] * state.vl
    else:
        operand = _sew_operands(state, step, inputs, name)
    fn = {"vand": lambda a, b: a & b, "vor": lambda a, b: a | b,
          "vxor": lambda a, b: a ^ b, "vnot": lambda a, b: ~a}[
              name.split(".")[0]]
    values = [sewn(fn(src2[i], operand[i]), sew) for i in range(state.vl)]
    _apply_elementwise(state, step, step["vd"], values, sew, "computed")
    run.derivation.append("%s: bitwise -> %s" % (name, elems_txt(values, sew)))


# ---------------- MINMAX (family 7) -----------------------------------------

@op("vminu.vv", "vminu.vx", "vmin.vv", "vmin.vx", "vmaxu.vv", "vmaxu.vx",
    "vmax.vv", "vmax.vx")
def _op_minmax(state, step, run, inputs):
    """# vminu/vmin/vmaxu/vmax: element-wise min/max, unsigned or signed."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    vs2 = step["vs2"]
    src2 = [state.read_elem(vs2, state.lmul_exp, sew, i)
            for i in range(state.vl)]
    src1 = _sew_operands(state, step, inputs, name)
    is_min = name.startswith("vmin")
    unsigned = name[4] == "u"
    values = []
    for i in range(state.vl):
        a, b = src2[i], src1[i]
        ka = (a & ((1 << sew) - 1)) if unsigned else sgn(a, sew)
        kb = (b & ((1 << sew) - 1)) if unsigned else sgn(b, sew)
        pick_a = (ka < kb) if is_min else (ka >= kb)
        # second derivation: the reversed comparison must agree
        pick_a2 = (not (kb < ka)) if is_min else (not (kb >= ka))
        _check(pick_a == pick_a2, "minmax compare mismatch at %d" % i)
        values.append(a if pick_a else b)
    _apply_elementwise(state, step, step["vd"], values, sew, "computed")
    run.derivation.append("%s: %s %s -> %s"
                          % (name, "min" if is_min else "max",
                             "unsigned" if unsigned else "signed",
                             elems_txt(values, sew)))


# ---------------- CMP (family 8) --------------------------------------------

def _write_mask_dest(state: VecState, step: dict, vd: int, bits: list,
                     run: RunResult, name: str,
                     computed_tail=(None, None)) -> None:
    """Write a destination mask register over [0, vl) with legal-choice
    classification per bit:
      'w'  computed this op (defined),
      'k'  retained old bit (defined only where the old byte was defined),
      'p'  policy: per bit the DUT may retain the old bit, set 1, or -- for
           the bits the operation itself defines over the full width --
           write the value the mask-producing operation would have
           calculated with vl = VLMAX (v-spec.adoc L452-456, pin 3570f998),
      'u'  power-on (no architectural constraint; a store of such a byte is
           refused at record time -- definitions must seed or trim).
    `computed_tail` carries the full-width computed bits and per-bit
    availability.  A byte mixing policy bits with computed/retained bits is
    refused: the corpus keeps vl a multiple of 8 for mask results so every
    byte is uniformly classified."""
    lo, _hi = _active_range(state)
    masked = bool(step.get("mask"))
    mask = state.read_mask_bits(0, state.vl) if masked else [1] * state.vl
    cur = state.read_mask_bits(vd, VLEN)
    old_defined = state.vreg[vd].defined          # per byte
    vta = state.vta
    newbits = list(cur)
    status = []
    computed, computed_avail = computed_tail  # (bits, availability) or (None,..)
    if computed is None:
        computed = [0] * VLEN
        computed_avail = [False] * VLEN

    def bit_status(i: int, written: bool) -> str:
        if written:
            return "w"
        if not old_defined[i >> 3]:
            return "u"                             # power-on old
        if i >= state.vl:
            return "p" if vta else "k"             # tail: agnostic or old
        if i < lo:
            return "k"                             # prestart: not executed
        if not mask[i]:
            return "p" if state.vma else "k"       # masked off
        return "w"

    for i in range(VLEN):
        written = (lo <= i < state.vl and mask[i])
        st = bit_status(i, written)
        status.append(st)
        if written:
            newbits[i] = bits[i]
    state.write_mask_bits_status(vd, newbits, status, computed,
                                 computed_avail)
    run.derivation.append("%s: mask result over %d element(s)"
                          % (name, state.vl))


def _cmp_register(mnemonic):
    base = mnemonic.split(".")[0]

    def handler(state, step, run, inputs):
        """# vmseq/vmsltu/vmsgt/...: write 1 or 0 to the destination mask."""
        if _no_op_when_vl0(state, run, mnemonic):
            return
        sew = state.sew
        vs2 = step["vs2"]
        vlmax = state.vlmax
        src2 = [state.read_elem(vs2, state.lmul_exp, sew, i)
                for i in range(vlmax)]
        if mnemonic.endswith(".vv"):
            src1 = [state.read_elem(step["vs1"], state.lmul_exp, sew, i)
                    for i in range(vlmax)]
        elif mnemonic.endswith(".vx"):
            src1 = [_xval(inputs, step)] * vlmax
        else:
            src1 = [sewn(_imm(step), sew)] * vlmax
        def cmp1(ka, kb):
            ka &= (1 << sew) - 1
            kb &= (1 << sew) - 1
            if base == "vmseq":
                return 1 if ka == kb else 0
            if base == "vmsne":
                return 1 if ka != kb else 0
            if base == "vmsltu":
                return 1 if ka < kb else 0
            if base == "vmslt":
                return 1 if sgn(ka, sew) < sgn(kb, sew) else 0
            if base == "vmsleu":
                return 1 if ka <= kb else 0
            if base == "vmsle":
                return 1 if sgn(ka, sew) <= sgn(kb, sew) else 0
            if base == "vmsgtu":
                return 1 if ka > kb else 0
            return 1 if sgn(ka, sew) > sgn(kb, sew) else 0    # vmsgt

        bits = [cmp1(src2[i], src1[i]) for i in range(state.vl)]
        # computed at vl = VLMAX: defined for the group's own elements
        computed = [cmp1(src2[i], src1[i]) for i in range(vlmax)]
        computed_avail = [True] * vlmax + [False] * (VLEN - vlmax)
        _write_mask_dest(state, step, step["vd"], bits, run, mnemonic,
                         (computed, computed_avail))
    OP_BY_NAME[mnemonic] = handler


for _m in ("vmseq", "vmsne", "vmsltu", "vmslt", "vmsleu", "vmsle",
           "vmsgtu", "vmsgt"):
    for _f in (".vv", ".vx"):
        _cmp_register(_m + _f)
for _m in ("vmseq", "vmsne", "vmsleu", "vmsle", "vmsgtu", "vmsgt"):
    _cmp_register(_m + ".vi")


# ---------------- SAT (family 9) --------------------------------------------

SAT_OPS = ("vsaddu", "vsadd", "vssubu", "vssub")
AVG_OPS = ("vaaddu", "vaadd", "vasubu", "vasub")


def _sat_register(mnemonic):
    base = mnemonic.split(".")[0]

    def handler(state, step, run, inputs):
        """# vsadd/vssub: saturating (set vxsat on saturation).
        # vaadd/vasub: averaging, shift right by one per vxrm."""
        if _no_op_when_vl0(state, run, mnemonic):
            return
        sew = state.sew
        vs2 = step["vs2"]
        src2 = [state.read_elem(vs2, state.lmul_exp, sew, i)
                for i in range(state.vl)]
        src1 = _sew_operands(state, step, inputs, mnemonic)
        values = []
        sat_any = 0
        sub = base in ("vssub", "vssubu", "vasub", "vasubu")
        if base in SAT_OPS:
            unsigned = base in ("vsaddu", "vssubu")
            for i in range(state.vl):
                value, sat = sat_add_sub(src2[i], src1[i], sew, sub, unsigned)
                value2, sat2 = sat_add_sub_overflow(src2[i], src1[i], sew,
                                                    sub, unsigned)
                _check((value, sat) == (value2, sat2),
                       "sat derivation mismatch at %d" % i)
                sat_any |= sat
                values.append(value)
            state.vxsat |= sat_any
            note = "saturating (vxsat=%d)" % state.vxsat
        else:
            unsigned = base in ("vaaddu", "vasubu")
            for i in range(state.vl):
                a, b = src2[i], src1[i]
                if unsigned:
                    av, bv = zext_to64(a, sew), zext_to64(b, sew)
                else:
                    av, bv = sgn(a, sew), sgn(b, sew)
                full = (av - bv) if sub else (av + bv)
                value = average_round(full, sew, state.vxrm, not unsigned)
                value2 = average_round_string(full, sew, state.vxrm)
                _check(value == value2, "average derivation mismatch at %d"
                       % i)
                values.append(value)
            note = "averaging vxrm=%d" % state.vxrm
        _apply_elementwise(state, step, step["vd"], values, sew, "computed")
        run.derivation.append("%s: %s -> %s"
                              % (mnemonic, note, elems_txt(values, sew)))
    OP_BY_NAME[mnemonic] = handler


for _m in SAT_OPS + AVG_OPS:
    for _f in (".vv", ".vx"):
        _sat_register(_m + _f)


# ---------------- MASKLOG (family 10) ---------------------------------------

def _masklog_register(mnemonic):
    base = mnemonic.split(".")[0]

    def handler(state, step, run, inputs):
        """# vmand/vmnand/vmor/vmnor/vmxor/vmxnor/vmandn/vmorn: bitwise on
        the first vl mask bits; the tail bits follow vta and may also hold
        the value computed over the whole single mask register."""
        if _no_op_when_vl0(state, run, mnemonic):
            return
        vs1, vs2 = step["vs1"], step["vs2"]
        a = state.read_mask_bits(vs1, state.vl)
        b = state.read_mask_bits(vs2, state.vl)

        # operand roles per the spec: vmandn = vs2 & ~vs1 and
        # vmorn = vs2 | ~vs1 -- x is the vs2 bit, y the vs1 bit; the other
        # six are symmetric so the roles only show on these two.
        def f(x, y):
            if base == "vmand":
                return x & y
            if base == "vmnand":
                return 1 - (x & y)
            if base == "vmor":
                return x | y
            if base == "vmnor":
                return 1 - (x | y)
            if base == "vmxor":
                return x ^ y
            if base == "vmxnor":
                return 1 - (x ^ y)
            if base == "vmandn":
                return x & (1 - y)
            return x | (1 - y)                  # vmorn

        bits = [f(b[i], a[i]) for i in range(state.vl)]
        # a mask-logical op is a bit op on one whole register: the computed
        # value is defined for every bit of the 128-bit register
        a_full = state.read_mask_bits(vs1, VLEN)
        b_full = state.read_mask_bits(vs2, VLEN)
        computed = [f(b_full[i], a_full[i]) for i in range(VLEN)]
        computed_avail = [True] * VLEN
        _write_mask_dest(state, step, step["vd"], bits, run, mnemonic,
                         (computed, computed_avail))
    OP_BY_NAME[mnemonic] = handler


for _m in ("vmand", "vmnand", "vmor", "vmnor", "vmxor", "vmxnor",
           "vmandn", "vmorn"):
    _masklog_register(_m + ".mm")


# ---------------- MASKPFX (family 11) ---------------------------------------

def _maskpfx_register(mnemonic):
    kind = {"vmsbf.m": "bf", "vmsif.m": "if", "vmsof.m": "of"}[mnemonic]

    def handler(state, step, run, inputs):
        """# vmsbf/vmsif/vmsof: destination must not overlap the source.
        Tail bits follow vta and may also hold the value the mask-producing
        operation would have calculated with vl = VLMAX."""
        if _no_op_when_vl0(state, run, mnemonic):
            return
        vd, vs2 = step["vd"], step["vs2"]
        if vd == vs2:
            raise VecIllegal("%s: vd overlaps vs2 (illegal)" % mnemonic)
        vlmax = state.vlmax
        src_vl = state.read_mask_bits(vs2, state.vl)
        scan = prefix_by_scan(src_vl, kind)
        first = prefix_by_first_set(src_vl, kind)
        _check(scan == first, "prefix derivation mismatch (%s)" % mnemonic)
        if step.get("mask"):            # masked lanes keep their old bits
            active = state.read_mask_bits(0, state.vl)
            cur = state.read_mask_bits(vd, state.vl)
            scan = [cur[i] if not active[i] else scan[i]
                    for i in range(state.vl)]
        # computed at vl = VLMAX over the source group's own elements
        src_full = state.read_mask_bits(vs2, vlmax)
        computed = prefix_by_scan(src_full, kind) + [0] * (VLEN - vlmax)
        computed_avail = [True] * vlmax + [False] * (VLEN - vlmax)
        _write_mask_dest(state, step, vd, scan, run, mnemonic,
                         (computed, computed_avail))
    OP_BY_NAME[mnemonic] = handler


for _m in ("vmsbf.m", "vmsif.m", "vmsof.m"):
    _maskpfx_register(_m)


# ---------------- SLIDE (family 12) -----------------------------------------

@op("vslideup.vx", "vslideup.vi", "vslidedown.vx", "vslidedown.vi")
def _op_slide(state, step, run, inputs):
    """# vslideup: vd[i] = vs2[i-off] for off <= i < vl; vd[0..off) untouched.
    # vslidedown: vd[i] = vs2[i+off] if i+off < vl else 0."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    up = "vslideup" in name
    vd, vs2 = step["vd"], step["vs2"]
    off = _xval(inputs, step) if name.endswith(".vx") else _imm(step)
    if not 0 <= off <= 0x1F:
        raise VecIllegal("%s: offset %d out of range" % (name, off))
    state.check_group(vd, state.lmul_exp, "slide destination")
    state.check_group(vs2, state.lmul_exp, "slide source")
    src_elems = [state.read_elem(vs2, state.lmul_exp, sew, i)
                 for i in range(state.vl)]
    mask = state.read_mask_bits(0, state.vl) if step.get("mask") else \
        [1] * state.vl
    lo, _hi = _active_range(state)
    esize = sew // 8
    # derivation 1: per-element index arithmetic
    values = [0] * state.vl
    writes = [False] * state.vl
    for i in range(state.vl):
        if up:
            if i < off:
                continue                       # never written
            values[i] = src_elems[i - off]
            writes[i] = True
        else:
            j = i + off
            values[i] = src_elems[j] if j < state.vl else 0
            writes[i] = True
    # derivation 2: whole-image byte copy
    image = bytearray()
    for e in src_elems:
        image += elem_bytes(e, sew)
    img = bytearray(state.vl * esize)
    for i in range(state.vl):
        if up and i >= off:
            j = i - off
            img[i * esize:(i + 1) * esize] = image[j * esize:(j + 1) * esize]
        elif not up:
            j = i + off
            if j < state.vl:
                img[i * esize:(i + 1) * esize] = \
                    image[j * esize:(j + 1) * esize]
    for i in range(state.vl):
        if writes[i]:
            got = int.from_bytes(img[i * esize:(i + 1) * esize], "little")
            _check(got == values[i], "slide byte-copy mismatch at %d" % i)
    for i in range(state.vl):
        if i < lo or not writes[i]:
            continue
        if not mask[i]:
            if state.vma:
                state.touch_elem(vd, state.lmul_exp, sew, i,
                                 "mask-off-agnostic(vma=1)")
            continue
        state.write_elem(vd, state.lmul_exp, sew, i, values[i],
                         "computed-slide")
    for i in range(state.vl, state.vlmax):
        if state.vta:
            state.touch_elem(vd, state.lmul_exp, sew, i, "tail-agnostic(vta=1)")
    run.derivation.append("%s: offset %d; %s"
                          % (name, off, "prefix untouched" if up else
                             "past-source elements zero-filled"))


# ---------------- GATHER (family 13) ----------------------------------------

@op("vrgather.vv", "vrgather.vx", "vrgather.vi")
def _op_gather(state, step, run, inputs):
    """# vrgather.vv: vd[i] = (vs1[i] >= VLMAX) ? 0 : vs2[vs1[i]]
    # vrgather.vx/vi: scalar index for every element."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    vd, vs2 = step["vd"], step["vs2"]
    if state.groups_overlap(vd, vs2):
        raise VecIllegal("vrgather: vd overlaps vs2 (index hazard)")
    if name.endswith(".vv"):
        vs1 = step["vs1"]
        indices = [state.read_elem(vs1, state.lmul_exp, sew, i)
                   for i in range(state.vl)]
    elif name.endswith(".vx"):
        idx = _xval(inputs, step)
        indices = [idx] * state.vl
    else:
        indices = [_imm(step) & 0x1F] * state.vl
    src_elems = [state.read_elem(vs2, state.lmul_exp, sew, i)
                 for i in range(state.vl)]
    esize = sew // 8
    image = bytearray()
    for i in range(state.vlmax):
        image += elem_bytes(src_elems[i] if i < state.vl else 0, sew)
    values = []
    for i in range(state.vl):
        idx = indices[i]
        valid = idx < state.vlmax
        value = src_elems[idx] if valid else 0
        if valid:                           # derivation 2: byte slice
            got = int.from_bytes(image[idx * esize:(idx + 1) * esize], "little")
            _check(got == value, "gather image mismatch at %d" % i)
        values.append(value)
    _apply_elementwise(state, step, vd, values, sew, "computed")
    run.derivation.append("%s: index >= VLMAX -> 0 -> %s"
                          % (name, elems_txt(values, sew)))


# ---------------- COMPRESS (family 14) --------------------------------------

@op("vcompress.vm")
def _op_compress(state, step, run, inputs):
    """# vcompress: vd[0..pc) = packed active elements; [pc, vl) is tail."""
    name = "vcompress.vm"
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    vd, vs2 = step["vd"], step["vs2"]
    if state.groups_overlap(vd, vs2):
        raise VecIllegal("vcompress.vm: vd overlaps vs2 (illegal)")
    active = state.read_mask_bits(0, state.vl)
    src_elems = [state.read_elem(vs2, state.lmul_exp, sew, i)
                 for i in range(state.vl)]
    packed = [src_elems[i] for i in range(state.vl) if active[i]]
    pc = len(packed)
    # derivation 2: position of element i = popcount of the mask below it
    for pos, i in enumerate([i for i in range(state.vl) if active[i]]):
        _check(sum(active[:i]) == pos,
               "compress popcount positioning mismatch at %d" % i)
    lo, _hi = _active_range(state)
    state.check_group(vd, state.lmul_exp, "compress destination")
    for i in range(state.vl):
        if i < lo:
            continue
        if i < pc:
            state.write_elem(vd, state.lmul_exp, sew, i, packed[i],
                             "computed-compress")
        elif state.vta:
            state.touch_elem(vd, state.lmul_exp, sew, i, "tail-agnostic(vta=1)")
    for i in range(state.vl, state.vlmax):
        if state.vta:
            state.touch_elem(vd, state.lmul_exp, sew, i, "tail-agnostic(vta=1)")
    run.derivation.append("vcompress.vm: packed %d element(s) -> %s"
                          % (pc, elems_txt(packed, sew)))


# ---------------- REDUCE (family 15) ----------------------------------------

def _reduce_register(mnemonic):
    kind = {"vredsum.vs": "sum", "vredand.vs": "and", "vredor.vs": "or",
            "vredxor.vs": "xor", "vredminu.vs": "minu", "vredmin.vs": "min",
            "vredmaxu.vs": "maxu", "vredmax.vs": "max"}[mnemonic]

    def handler(state, step, run, inputs):
        """# vred*.vs: vd[0] = vs1[0] op vs2[0] op ... op vs2[vl-1]; only
        element 0 of vd is written, the rest follows the tail policy."""
        if _no_op_when_vl0(state, run, mnemonic):
            return
        sew = state.sew
        vd, vs2, vs1 = step["vd"], step["vs2"], step["vs1"]
        acc = state.read_elem(vs1, 0, sew, 0)
        elems = [state.read_elem(vs2, state.lmul_exp, sew, i)
                 for i in range(state.vl)]
        if step.get("mask"):        # inactive lanes drop out of the fold
            active = state.read_mask_bits(0, state.vl)
            elems = [e for i, e in enumerate(elems) if active[i]]
        seq = fold_seq([acc] + elems, sew, kind)
        tree = fold_tree([acc] + elems, sew, kind)
        _check(seq == tree, "reduction fold mismatch (%s)" % mnemonic)
        state.check_group(vd, 0, "reduce destination")
        state.write_elem(vd, 0, sew, 0, seq, "computed-reduce")
        for i in range(1, VLEN // sew):
            if state.vta:
                state.touch_elem(vd, 0, sew, i, "tail-agnostic(vta=1)")
        run.derivation.append("%s: vd[0] = vs1[0] %s %d element(s) -> %#0*x"
                              % (mnemonic, {"sum": "+", "and": "&",
                                            "or": "|", "xor": "^",
                                            "minu": "umin", "min": "smin",
                                            "maxu": "umax", "max": "smax"}[
                                                  kind], len(elems),
                                  sew // 4, seq))
    OP_BY_NAME[mnemonic] = handler


for _m in ("vredsum.vs", "vredand.vs", "vredor.vs", "vredxor.vs",
           "vredminu.vs", "vredmin.vs", "vredmaxu.vs", "vredmax.vs"):
    _reduce_register(_m)


# ---------------- REDWIDE (family 16) ---------------------------------------

@op("vwredsumu.vs", "vwredsum.vs")
def _op_redwide(state, step, run, inputs):
    """# vwredsum(u).vs: widening reduction; accumulator and result at 2*SEW,
    source at SEW.  Only element 0 of vd is written."""
    name = step["op"]
    if _no_op_when_vl0(state, run, name):
        return
    sew = state.sew
    sew2 = sew * 2
    if sew2 > ELEN:
        raise VecIllegal("%s: 2*SEW=%d exceeds ELEN=%d (refused)"
                         % (name, sew2, ELEN))
    signed = "vwredsumu" not in name
    vd, vs2, vs1 = step["vd"], step["vs2"], step["vs1"]
    acc = state.read_elem(vs1, 0, sew2, 0)
    acc_v = sgn(acc, sew2) if signed else acc
    elems = [state.read_elem(vs2, state.lmul_exp, sew, i)
             for i in range(state.vl)]
    vals = [sgn(e, sew) if signed else zext_to64(e, sew) for e in elems]
    seq = fold_seq([acc_v] + vals, sew2, "sum")
    tree = fold_tree([acc_v] + vals, sew2, "sum")
    _check(seq == tree, "redwide fold mismatch (%s)" % name)
    state.check_group(vd, 0, "redwide destination")
    state.write_elem(vd, 0, sew2, 0, seq, "computed-redwide")
    for i in range(1, VLEN // sew2):
        if state.vta:
            state.touch_elem(vd, 0, sew2, i, "tail-agnostic(vta=1)")
    run.derivation.append("%s: widening fold at 2*SEW=%d -> %#0*x"
                          % (name, sew2, sew2 // 4, seq))


# ---------------- LSU: unit-stride load/store -------------------------------

def _lsu_register(mnemonic):
    sew = int(mnemonic[3:mnemonic.index(".")])      # vle32.v -> 32

    def handler(state, step, run, inputs):
        """# vle<sew>.v / vse<sew>.v: unit-stride; EEW must equal SEW."""
        if state.sew != sew:
            raise VecIllegal("%s: EEW %d != current SEW %d (refused)"
                             % (mnemonic, sew, state.sew))
        vreg = step.get("vd", step.get("vs3"))
        state.check_group(vreg, state.lmul_exp, mnemonic)
        region_name = step["region"]
        if region_name == "res":
            buf = run.res
        elif region_name in state.mem:
            buf = state.mem[region_name]
        else:
            raise OracleError("region %r not declared" % region_name)
        off = int(step.get("offset", 0))
        esize = sew // 8
        if off + state.vl * esize > len(buf):
            raise OracleError("region %r too small for %s"
                              % (region_name, mnemonic))
        mask = state.read_mask_bits(0, state.vl) if step.get("mask") else \
            [1] * state.vl
        lo, _hi = _active_range(state)
        if mnemonic.startswith("vle"):
            for i in range(state.vl):
                if i < lo:
                    continue
                if not mask[i]:
                    if state.vma:
                        state.touch_elem(vreg, state.lmul_exp, sew, i,
                                         "mask-off-agnostic(vma=1)")
                    continue
                data = bytes(buf[off + i * esize:off + (i + 1) * esize])
                state.write_elem(vreg, state.lmul_exp, sew, i,
                                 int.from_bytes(data, "little"), "loaded")
            for i in range(state.vl, state.vlmax):
                if state.vta:
                    state.touch_elem(vreg, state.lmul_exp, sew, i,
                                     "tail-agnostic(vta=1)")
            run.derivation.append("%s: %d element(s) from %s+%d"
                                  % (mnemonic, state.vl, region_name, off))
        else:
            policy_whys = {"mask-off-agnostic(vma=1)", "tail-agnostic(vta=1)",
                           "mask-policy"}
            for i in range(state.vl):
                if i < lo or not mask[i]:
                    continue
                reg = vreg + (i * esize) // VBYTES
                roff = (i * esize) % VBYTES
                vr = state.vreg[reg]
                kinds = set()
                for k in range(esize):
                    if vr.defined[roff + k]:
                        kinds.add("d")
                    elif vr.why[roff + k] in policy_whys:
                        kinds.add("p")
                    else:
                        kinds.add("u")
                dst = off + i * esize
                data = bytes(vr.value[roff:roff + esize])
                buf[dst:dst + esize] = data
                if region_name != "res":
                    continue
                if "u" in kinds:
                    raise OracleError(
                        "%s stores element %d of v%d whose value is "
                        "power-on (never written, never seeded); seed the "
                        "destination or trim the store -- power-on bytes "
                        "carry no architectural constraint to verify"
                        % (mnemonic, i, vreg))
                if kinds == {"d"}:
                    for k in range(esize):
                        run.res_defined[dst + k] = True
                        run.res_why[dst + k] = "stored-defined"
                elif kinds == {"p"}:
                    # legal-choice region: per bit the DUT may retain the
                    # old value, set all-ones, or write the value the
                    # mask-producing operation would have calculated with
                    # vl = VLMAX.  Never hashed into a signature.
                    why = vr.why[roff]
                    run.res_defined[dst] = False
                    for k in range(esize):
                        run.res_why[dst + k] = "policy"
                    run.policy.append({
                        "offset": dst, "count": esize, "esize": esize,
                        "old": bytes(vr.pold[roff:roff + esize]).hex(),
                        "comp": bytes(vr.pcomp[roff:roff + esize]).hex(),
                        "why": why})
                else:
                    raise OracleError(
                        "%s stores element %d of v%d mixing defined and "
                        "policy bytes; restructure the definition so every "
                        "stored element is uniformly defined or uniformly "
                        "policy" % (mnemonic, i, vreg))
            run.derivation.append("%s: %d active element(s) to %s+%d"
                                  % (mnemonic, sum(mask[lo:state.vl]),
                                     region_name, off))
    OP_BY_NAME[mnemonic] = handler


for _w in (8, 16, 32, 64):
    _lsu_register("vle%d.v" % _w)
    _lsu_register("vse%d.v" % _w)


# refused: everything beyond the unit-stride / advertised surface
for _r in ("vlse8.v", "vlse16.v", "vlse32.v", "vlse64.v",
           "vsse8.v", "vsse16.v", "vsse32.v", "vsse64.v",
           "vsuxb.v", "vsuxh.v", "vsuxw.v", "vsuxd.v",
           "vluxb.v", "vluxh.v", "vluxw.v", "vluxd.v",
           "vloxb.v", "vloxh.v", "vloxw.v", "vloxd.v",
           "vlseg2e8.v", "vsseg2e8.v", "vsm.v", "vmv1r.v", "vmv2r.v",
           "vmv.v.v", "vmv.v.i", "vmv.v.x", "vmv.x.s", "vmv.s.x",
           "vslide1up.vx", "vslide1down.vx", "vrgatherei16.vv",
           "vid.v", "viota.m", "vpopc.m", "vfirst.m",
           "vsetivli", "vsetvl"):
    OP_BY_NAME[_r] = refuse_family(
        _r, 5 if _r.startswith("vn") else 0,
        "outside the advertised unit-stride LSU / modelled surface")


# --------------------------------------------------------------------------
# program driver
# --------------------------------------------------------------------------

def canonical_inputs(defn: dict) -> bytes:
    """The declared inputs, encoded canonically for the input signature."""
    payload = json.dumps({
        "config": defn.get("config", {}),
        "regions": defn.get("inputs", {}).get("regions", {}),
        "x": defn.get("inputs", {}).get("x", {}),
        "vxrm": defn.get("inputs", {}).get("vxrm", 0),
    }, sort_keys=True, separators=(",", ":"))
    return payload.encode("utf-8")


def signature_words(defn: dict, run: RunResult) -> list:
    """Four signature words, each reflecting defined computed values:
      sig0: digest of the defined result bytes (offset order),
      sig1: digest of the architectural state trajectory (vsetvli outcomes,
            captured CSRs) plus traps,
      sig2: digest of the declared inputs,
      sig3: digest of the program identity mixed with the other three.
    """
    defined = b"".join(bytes.fromhex(block["bytes"])
                       for block in run.defined_blocks())
    state_blob = json.dumps({"config": run.config_log, "state": run.state,
                             "traps": run.traps},
                            sort_keys=True, separators=(",", ":")).encode()
    sig0 = fnv1a64(defined)
    sig1 = fnv1a64(state_blob)
    sig2 = fnv1a64(canonical_inputs(defn))
    sig3 = fnv1a64(("%s|%s|%016x%016x%016x"
                    % (defn["name"], ",".join(defn.get("covers", [])),
                       sig0, sig1, sig2)).encode())
    return [sig0, sig1, sig2, sig3]


def semantic_key(defn: dict) -> str:
    """A canonical key for duplicate-path detection: identical (family, op
    sequence, sew, lmul, mask policy) definitions cannot be distinct tests."""
    ops = [json.dumps({k: v for k, v in step.items() if k != "op"},
                      sort_keys=True) + "|" + step.get("op", "?")
           for step in defn["ops"]]
    cfg = defn.get("config", {})
    return json.dumps({"family": defn.get("family"), "sew": cfg.get("sew"),
                       "lmul": cfg.get("lmul"), "vta": cfg.get("vta"),
                       "vma": cfg.get("vma"), "ops": ops},
                      sort_keys=True)


def run_program(defn: dict) -> RunResult:
    """Execute a declared definition on the model.  Illegal conditions raise
    VecIllegal (the record flow refuses such definitions by name); an op
    outside the table raises VecUnsupported naming the mnemonic."""
    state = VecState()
    run = RunResult()
    declared = defn.get("inputs", {})
    for name, seed in declared.get("regions", {}).items():
        state.mem[name] = bytearray(int(byte) for byte in seed)
    xregs = dict(declared.get("x", {}))
    inputs = {"x": xregs}
    res_bytes = int(defn.get("res_bytes", 0))
    run.res = bytearray([defn.get("res_fill", 0)] * res_bytes)
    run.res_defined = [False] * res_bytes
    run.res_why = ["bss-fill"] * res_bytes
    if declared.get("vxrm") is not None:
        state.vxrm = int(declared["vxrm"]) & 3
    for step in defn["ops"]:
        op_name = step.get("op")
        if op_name == "vsetvli":
            cfg = defn.get("config", {})
            sew = step.get("sew", cfg.get("sew", 8))
            vtypei = ((step.get("vma", cfg.get("vma", 0)) & 1) << 7) | \
                     ((step.get("vta", cfg.get("vta", 0)) & 1) << 6) | \
                     (SEW_TO_CODE[sew] << 3) | \
                     (step.get("lmul", cfg.get("lmul", 0)) & 7)
            avl = step.get("avl", "vlmax")
            state.set_vtype(vtypei, None if avl == "vlmax" else int(avl))
            state.vstart = 0                    # vsetvli clears vstart
            run.config_log.append({"vl": state.vl,
                                   "vtype": state.vtype_word(),
                                   "vlmax": state.vlmax})
            run.derivation.append("vsetvli: vtypei=%#04x avl=%s -> vl=%d "
                                  "(vlmax=%d)"
                                  % (vtypei, str(avl), state.vl, state.vlmax))
        elif op_name == "li":
            xregs[step["x"]] = int(step["value"]) & MASK64
        elif op_name == "csrw":
            csr = step["csr"]
            if "value" in step:
                value = int(step["value"]) & MASK64
            else:
                value = xregs.get(step.get("x"), 0) & MASK64
            if csr == "vstart":
                # vstart is not generically illegal at high values: an
                # ordinary vstart >= vl simply executes no elements and
                # clears after the instruction
                state.vstart = value
            elif csr == "vcsr":
                # vcsr = {vxsat[0], vxrm[2:1]}: the rounding mode lives in
                # bits [2:1], not bits [2:0]
                state.vxrm = (value >> 1) & 3
                state.vxsat = value & 1
            elif csr == "vxrm":
                state.vxrm = value & 3
            elif csr == "vxsat":
                state.vxsat = value & 1
            else:
                raise VecUnsupported("csrw %s" % csr, "CSR not modeled")
        elif op_name == "csrr":
            csr = step["csr"]
            table = {"vl": state.vl, "vtype": state.vtype_word(),
                     "vstart": state.vstart, "vxrm": state.vxrm,
                     "vxsat": state.vxsat,
                     "vcsr": (state.vxrm << 1) | state.vxsat}
            if csr not in table:
                raise VecUnsupported("csrr %s" % csr, "CSR not modeled")
            run.state[step.get("to", csr)] = table[csr]
        elif op_name in OP_BY_NAME:
            OP_BY_NAME[op_name](state, step, run, inputs)
            state.vstart = 0                    # cleared after every vector op
        else:
            raise VecUnsupported(op_name, "unknown op")
    run.finalise()
    return run
