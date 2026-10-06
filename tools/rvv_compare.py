#!/usr/bin/env python3
"""RVV result comparison policies (NemuDutReferenceAdapter).

A byte-exact memcmp of vector state is unsound: with RVV_AGNOSTIC both the
DUT and NEMU may fill tail and masked-off elements with either the previous
register value or all ones, and that freedom is specified, not sloppy. This
module is the one comparator for such results, with the freedom bounded
exactly as the spec bounds it.

The comparison is differential with three registers:

    pre -- the destination register's pre-state (both machines agree on it:
           in trace replay any earlier disagreement already failed);
    ref -- the pinned reference's result (NEMU), trusted to be spec-legal;
    got -- the DUT's result, the candidate under test.

and per element:

  * active, unmasked elements [vstart, vl): got must equal ref exactly --
    both machines computed this element;
  * an element the implementation may leave agnostic (vta=1 tail, vma=1
    masked-off): got must be EITHER the pre-state value OR all ones --
    accepting anything else is a bug, and so is accepting an arbitrary
    don't-care. (The reference's own choice in such an element is not
    policed here: it is the pinned reference.)
  * vta=0 tail and vma=0 masked-off elements: undisturbed -- got must equal
    the pre-state exactly;
  * elements below vstart: never re-executed, exactly the pre-state value;
  * vl=0: no destination element is written at all for ordinary ALU/mask
    ops -- the register must still equal its pre-state, and tail logic must
    not be applied as if vl>0;
  * instruction families with their own rules (mask-logical results written
    at bit granularity with one-filled tails, vmsbf/vmsif/vmsof's no-set-bit
    asymmetry, vcompress/vslideup element ranges, integer reductions' exact
    element 0) are encoded per family in POLICIES, sourced from the ratified
    V text -- a family with no policy entry is REFUSED, never defaulted to
    plain equality;
  * vector floating point is NOT_CLAIMED by the DUT: an FP family is
    refused outright rather than compared with an invented tolerance. There
    is no float-tolerance path in this module at all.

No DUT and no NEMU code is imported: the comparator takes pre-state bytes,
reference bytes, candidate bytes and instruction metadata, so it serves the
host-side difftest driver today (memory effects) and a per-instruction VRF
comparison the day the core exposes a VRF read-all port (that readout is a
proposal to the core owner, not an edit by this lane).

Self-test controls (the mutations the policy must catch / accept):

    python3 tools/rvv_compare.py --selftest
"""
from __future__ import annotations

import argparse
import json
import sys

VLEN_BYTES = 128 // 8  # the frozen intersection: VLEN=128


class FamilyRefused(Exception):
    """The instruction's family has no comparison policy or is not claimed."""

    def __init__(self, family, detail):
        super().__init__("%s: %s" % (family, detail))
        self.family = family
        self.detail = detail


# ---------------------------------------------------------------------------
# Family policy table
# ---------------------------------------------------------------------------
# kind:
#   element      -- per-element destination write; active region got==ref,
#                   tail/masked-off per vta/vma against the pre-state,
#                   below-vstart undisturbed
#   mask         -- mask-register result: bits [0,vl) got==ref, bits
#                   [vl,VLEN) must be one-filled
#   mask_prefix  -- vmsbf/vmsif/vmsof: bits [0,vl) got==ref (the reference
#                   carries the no-set-bit asymmetry), bits [vl,VLEN) one
#   reduction    -- integer reduction: element 0 got==ref exactly (the fold
#                   is exactly defined and associative for the integer ops),
#                   elements 1.. follow the vta/vma tail policy
#   compress     -- [0, popcount(mask&[0,vl))) got==ref, the rest tail
#   slide        -- vslideup/vslidedown: [0,offset) undisturbed, written
#                   window got==ref, tail per vta/vma
POLICIES = {
    # arithmetic (vrsub is deliberately absent: not advertised)
    "addsub": {"kind": "element"},
    "logic": {"kind": "element"},
    "shift": {"kind": "element"},
    "minmax": {"kind": "element"},
    "cmp": {"kind": "mask"},          # compares write a mask register
    "sat": {"kind": "element"},       # vsadd*/vssub* families
    "mul": {"kind": "element"},
    "mulw": {"kind": "element"},      # widening multiply (SEW*2 results)
    "wide": {"kind": "element"},      # widening add/sub (SEW*2 results)
    "masked_addsub": {"kind": "element"},
    "masklog": {"kind": "mask"},      # vand/vor/vxor.mm mask results
    "maskpfx": {"kind": "mask_prefix"},
    "reduce": {"kind": "reduction"},
    "redwide": {"kind": "reduction"},
    "compress": {"kind": "compress"},
    "slide": {"kind": "slide"},
    "gather": {"kind": "slide"},      # same element-range shape as slides
    "loadstore": {"kind": "element"},  # unit-stride only in the intersection
}

# Not claimed by the DUT (vector FP): refused before any value comparison.
NOT_CLAIMED_FAMILIES = (
    "vfred", "vfwred", "vector_fp", "vfadd", "vfsub", "vfmul", "vfdiv",
    "vfsqrt", "vfmin", "vfmax", "vfcvt", "vfwcvt", "vfncvt",
)


def classify(family):
    """Return the policy entry for `family`, refusing the unadvertised and
    the unmodelled. Unknown is a refusal, never a default to equality."""
    for marker in NOT_CLAIMED_FAMILIES:
        if family == marker or family.startswith(marker):
            raise FamilyRefused(
                family,
                "vector FP is NOT_CLAIMED by the DUT; no tolerance may be "
                "invented for it",
            )
    policy = POLICIES.get(family)
    if policy is None:
        raise FamilyRefused(
            family,
            "family has no comparison policy; extend POLICIES from the "
            "ratified V text before comparing it",
        )
    return policy


# ---------------------------------------------------------------------------
# Element machinery
# ---------------------------------------------------------------------------
def element_width_bytes(spec):
    sew = int(spec.get("sew_bits", 32))
    if sew % 8 != 0 or not 8 <= sew <= 64:
        raise FamilyRefused("sew", "unsupported SEW %d" % sew)
    return sew // 8


def reg_element(reg, index, width):
    return reg[index * width:(index + 1) * width]


def is_all_ones(value):
    return value == b"\xff" * len(value)


def agnostic_ok(candidate, pre_state):
    return candidate == pre_state or is_all_ones(candidate)


def diff_of(vreg, index, got_elem, ref_elem, spec, policy, extra=None):
    entry = {
        "vreg": vreg,
        "element": index,
        "byte_offset": None if index is None else index * len(got_elem),
        "got": got_elem.hex(),
        "ref": None if ref_elem is None else ref_elem.hex(),
        "policy": policy,
        "family": spec.get("family"),
        "vtype_vsew": spec.get("sew_bits"),
        "vta": spec.get("vta"),
        "vma": spec.get("vma"),
        "vl": spec.get("vl"),
        "vstart": spec.get("vstart"),
    }
    if extra:
        entry.update(extra)
    return entry


def compare_element_range(diff, vreg, pre, ref, got, spec, width, start, stop,
                          masked_fn):
    """Compare [start, stop) under the active/tail/masked-off policy."""
    vl = int(spec.get("vl", 0))
    vstart = int(spec.get("vstart", 0))
    vta = bool(spec.get("vta", 0))
    vma = bool(spec.get("vma", 0))
    limit = min(stop, VLEN_BYTES // width)
    for index in range(start, limit):
        got_elem = reg_element(got, index, width)
        ref_elem = reg_element(ref, index, width)
        pre_elem = reg_element(pre, index, width)
        if index < vstart:
            if got_elem != pre_elem:
                diff.append(diff_of(vreg, index, got_elem, ref_elem, spec,
                                    "below_vstart_must_be_undisturbed"))
            continue
        if index >= vl:
            if vta:
                if not agnostic_ok(got_elem, pre_elem):
                    diff.append(diff_of(vreg, index, got_elem, ref_elem, spec,
                                        "tail_agnostic_pre_or_ones"))
            else:
                if got_elem != pre_elem:
                    diff.append(diff_of(vreg, index, got_elem, ref_elem, spec,
                                        "tail_undisturbed"))
            continue
        if masked_fn is not None and masked_fn(index):
            if vma:
                if not agnostic_ok(got_elem, pre_elem):
                    diff.append(diff_of(vreg, index, got_elem, ref_elem, spec,
                                        "masked_off_agnostic_pre_or_ones"))
            else:
                if got_elem != pre_elem:
                    diff.append(diff_of(vreg, index, got_elem, ref_elem, spec,
                                        "masked_off_undisturbed"))
            continue
        if got_elem != ref_elem:
            diff.append(diff_of(vreg, index, got_elem, ref_elem, spec,
                                "active_element_exact"))


def mask_bits(mask, index):
    return (mask[index // 8] >> (index % 8)) & 1


def whole_reg(vreg, reg, spec, policy, want):
    return diff_of(vreg, None, reg, None, spec, policy,
                   {"want": want.hex()})


# ---------------------------------------------------------------------------
# The comparator
# ---------------------------------------------------------------------------
def compare_vreg(pre, ref, got, spec):
    """Compare one destination vector register differentially.

    pre, ref, got -- 16 bytes each (VLEN=128): pre-state, reference result,
                     DUT candidate.
    spec          -- {family, sew_bits, vl, vstart, vta, vma, vd,
                      mask (bytes, when the family consumes one),
                      offset (slides)}.

    Returns (ok, first_difference_or_None); every difference names the
    element, byte offset, metadata and the policy that refused it.
    """
    for name, reg in (("pre", pre), ("ref", ref), ("got", got)):
        if len(reg) != VLEN_BYTES:
            raise FamilyRefused(name, "registers must be %d bytes" % VLEN_BYTES)
    family = spec.get("family", "")
    policy = classify(family)
    width = element_width_bytes(spec)
    diff = []

    vl = int(spec.get("vl", 0))
    vstart = int(spec.get("vstart", 0))
    vta = bool(spec.get("vta", 0))
    vma = bool(spec.get("vma", 0))
    vd = spec.get("vd")

    if policy["kind"] == "element":
        if vl == 0:
            if got != pre:
                diff.append(whole_reg(vd, got, spec,
                                      "vl0_no_destination_write", pre))
            return not diff, (diff[0] if diff else None)
        mask = spec.get("mask")
        masked_fn = None
        if mask is not None and vma:
            masked_fn = lambda index: mask_bits(mask, index) == 0
        compare_element_range(diff, vd, pre, ref, got, spec, width,
                              0, VLEN_BYTES // width, masked_fn)
        return not diff, (diff[0] if diff else None)

    if policy["kind"] in ("mask", "mask_prefix"):
        for bit in range(VLEN_BYTES * 8):
            got_bit = mask_bits(got, bit)
            ref_bit = mask_bits(ref, bit)
            # Prestart before tail: a bit below vstart was never executed and
            # must stay undisturbed, even when vstart >= vl would otherwise
            # make every bit tail.
            if bit < vstart:
                if got_bit != mask_bits(pre, bit):
                    diff.append(diff_of(vd, bit, bytes([got_bit]),
                                        bytes([ref_bit]), spec,
                                        "below_vstart_must_be_undisturbed",
                                        {"bit": bit}))
                    break
                continue
            if bit >= vl:
                if got_bit != 1:
                    diff.append(diff_of(vd, bit, bytes([got_bit]),
                                        bytes([ref_bit]), spec,
                                        "mask_tail_bits_must_be_one",
                                        {"bit": bit}))
                    break
                continue
            if got_bit != ref_bit:
                diff.append(diff_of(vd, bit, bytes([got_bit]),
                                    bytes([ref_bit]), spec,
                                    "mask_bit_exact", {"bit": bit}))
                break
        return not diff, (diff[0] if diff else None)

    if policy["kind"] == "reduction":
        # The accumulator element is 2*SEW for the widening reductions: the
        # whole 2*SEW field is element 0, and the remaining destination
        # elements are 2*SEW-wide too. Agnostic freedom applies to the whole
        # widened element, never to independently legal halves.
        width0 = width * (2 if family == "redwide" else 1)
        got0 = got[0:width0]
        ref0 = ref[0:width0]
        if got0 != ref0:
            diff.append(diff_of(vd, 0, got0, ref0, spec,
                                "reduction_element0_exact"))
            return False, diff[0]
        tail_spec = dict(spec, vl=1, vstart=0)
        compare_element_range(diff, vd, pre, ref, got, tail_spec, width0,
                              1, VLEN_BYTES // width0, None)
        return not diff, (diff[0] if diff else None)

    if policy["kind"] == "compress":
        mask = spec.get("mask")
        if mask is None:
            raise FamilyRefused(family, "compress requires the mask register")
        selected = sum(mask_bits(mask, bit) for bit in range(vl))
        compare_element_range(diff, vd, pre, ref, got, spec, width,
                              0, selected, None)
        tail_spec = dict(spec, vl=min(selected, vl), vstart=0)
        compare_element_range(diff, vd, pre, ref, got, tail_spec, width,
                              selected, VLEN_BYTES // width, None)
        return not diff, (diff[0] if diff else None)

    if policy["kind"] == "slide":
        offset = int(spec.get("offset", 0))
        mask = spec.get("mask")
        # vslideup's [0,offset) prefix is undisturbed regardless of the mask;
        # inside and beyond the prefix the ordinary vta/vma rules apply, so a
        # masked-off active element may legally be pre-state or all ones.
        masked_fn = None
        if mask is not None and vma:
            masked_fn = lambda index: mask_bits(mask, index) == 0
        compare_element_range(diff, vd, pre, ref, got, spec, width,
                              0, offset, None)  # [0,offset): undisturbed
        active_spec = dict(spec, vstart=max(vstart, offset))
        compare_element_range(diff, vd, pre, ref, got, active_spec, width,
                              offset, VLEN_BYTES // width, masked_fn)
        return not diff, (diff[0] if diff else None)

    raise FamilyRefused(family, "policy kind %r not implemented" % policy["kind"])


# ---------------------------------------------------------------------------
# Memory comparison (byte-exact: stores carry no agnostic freedom)
# ---------------------------------------------------------------------------
def compare_memory_bytes(dut_bytes, ref_bytes, base_addr=0):
    if len(dut_bytes) != len(ref_bytes):
        return {
            "verdict": "FAIL", "reason": "LENGTH_MISMATCH",
            "dut_len": len(dut_bytes), "ref_len": len(ref_bytes),
            "base_addr": base_addr,
        }
    for offset, (a, b) in enumerate(zip(dut_bytes, ref_bytes)):
        if a != b:
            return {
                "verdict": "FAIL", "reason": "BYTE_MISMATCH",
                "base_addr": base_addr, "offset": offset,
                "addr": base_addr + offset,
                "dut_byte": a, "ref_byte": b,
            }
    return {"verdict": "PASS", "bytes": len(dut_bytes), "base_addr": base_addr}


# ---------------------------------------------------------------------------
# Self-test controls
# ---------------------------------------------------------------------------
def _selftest():
    import copy
    checks = []

    def expect(name, accepted_expected, ok, note=""):
        checks.append({
            "control": name,
            "expected": "accepted" if accepted_expected else "FAIL",
            "got": "accepted" if ok else "FAIL",
            "ok": ok == accepted_expected,
            "note": note,
        })

    def expect_refusal(name, refused_family, note=""):
        checks.append({
            "control": name,
            "expected": "REFUSED",
            "got": "REFUSED" if refused_family else "ACCEPTED",
            "ok": refused_family is not None,
            "note": note,
        })

    width = 4
    prev = bytes(range(VLEN_BYTES))          # pre-state with distinct bytes
    ref = bytes(range(VLEN_BYTES))           # reference computed the same
    base = dict(family="addsub", sew_bits=32, vd=3)

    # defined active element changed -> FAIL
    got = bytearray(prev)
    got[0] ^= 0xFF
    ok, d = compare_vreg(prev, ref, bytes(got), dict(base, vl=4, vta=1, vma=0))
    expect("perturb_defined_element", False, ok, str(d))

    # vta=1 tail: pre and ones both accepted; another value refused
    got = bytearray(prev)
    ok, _ = compare_vreg(prev, ref, bytes(got), dict(base, vl=3, vta=1, vma=0))
    expect("tail_prestate_vta1", True, ok)
    got = bytearray(prev)
    got[12:16] = b"\xff" * 4
    ok, _ = compare_vreg(prev, ref, bytes(got), dict(base, vl=3, vta=1, vma=0))
    expect("tail_allones_vta1", True, ok)
    got = bytearray(prev)
    got[14] = 0xAA
    ok, _ = compare_vreg(prev, ref, bytes(got), dict(base, vl=3, vta=1, vma=0))
    expect("tail_other_value_vta1", False, ok)

    # vma=1 masked-off: mask 0b0101 masks off element 1 only.
    got = bytearray(prev)
    ok, _ = compare_vreg(prev, ref, bytes(got),
                         dict(base, vl=3, vta=1, vma=1, mask=bytes([0b0101] + [0xFF] * 15)))
    expect("masked_off_pre_vma1", True, ok)
    got = bytearray(prev)
    got[4:8] = b"\xff" * 4
    ok, _ = compare_vreg(prev, ref, bytes(got),
                         dict(base, vl=3, vta=1, vma=1, mask=bytes([0b0101] + [0xFF] * 15)))
    expect("masked_off_ones_vma1", True, ok)
    got = bytearray(prev)
    got[4:8] = b"\x5a" * 4
    ok, _ = compare_vreg(prev, ref, bytes(got),
                         dict(base, vl=3, vta=1, vma=1, mask=bytes([0b0101] + [0xFF] * 15)))
    expect("masked_off_other_vma1", False, ok)
    # vma=0: masked-off must stay pre-state; ones refused
    got = bytearray(prev)
    got[4:8] = b"\xff" * 4
    ok, _ = compare_vreg(prev, ref, bytes(got),
                         dict(base, vl=3, vta=1, vma=0, mask=bytes([0b0101] + [0xFF] * 15)))
    expect("masked_off_ones_vma0", False, ok)

    # vta=0 tail changed -> FAIL
    got = bytearray(prev)
    got[13] ^= 0x01
    ok, _ = compare_vreg(prev, ref, bytes(got), dict(base, vl=3, vta=0, vma=0))
    expect("tail_changed_vta0", False, ok)

    # active element must equal the reference, not merely be agnostic-legal:
    # element 0 (mask bit 0 = 1) is active; ones differ from the reference
    got = bytearray(prev)
    got[0:4] = b"\xff" * 4
    ok, d = compare_vreg(prev, ref, bytes(got),
                         dict(base, vl=3, vta=1, vma=1, mask=bytes([0b0101] + [0xFF] * 15)))
    expect("active_must_match_ref", False, ok, str(d))

    # vl=0: destination changed -> FAIL; unchanged -> accepted
    got = bytearray(prev)
    got[4] ^= 0x01
    ok, _ = compare_vreg(prev, ref, bytes(got), dict(base, vl=0, vta=1, vma=1))
    expect("vl0_destination_changed", False, ok)
    ok, _ = compare_vreg(prev, ref, prev, dict(base, vl=0, vta=1, vma=1))
    expect("vl0_unchanged", True, ok)

    # below vstart changed -> FAIL
    got = bytearray(prev)
    got[0] ^= 0x01
    ok, _ = compare_vreg(prev, ref, bytes(got),
                         dict(base, vl=4, vstart=1, vta=1, vma=0))
    expect("below_vstart_changed", False, ok)

    # integer reduction: element 0 equals the reference; tail pre/ones accepted
    red = dict(family="reduce", sew_bits=32, vd=5, vl=4, vta=1, vma=0)
    zero = bytes(VLEN_BYTES)
    ref_fold = bytearray(zero)
    ref_fold[0:4] = b"\x2a\x00\x00\x00"
    ok, _ = compare_vreg(zero, bytes(ref_fold), bytes(ref_fold), red)
    expect("reduction_elem0_exact", True, ok)
    got_fold = bytearray(ref_fold)
    got_fold[0] = 0x2B
    ok, _ = compare_vreg(zero, bytes(ref_fold), bytes(got_fold), red)
    expect("reduction_elem0_wrong", False, ok)
    got_fold = bytearray(ref_fold)
    got_fold[4:8] = b"\xff" * 4  # tail element may be pre or ones
    ok, _ = compare_vreg(zero, bytes(ref_fold), bytes(got_fold), red)
    expect("reduction_tail_ones", True, ok)

    # mask-logical family: exact result with one-filled tail accepted;
    # zero tail bits refused
    mk = dict(family="masklog", sew_bits=8, vd=1, vl=10)
    mask_ref = bytes([0b0000110011] + [0xFF] * 15)
    ok, _ = compare_vreg(mask_ref, mask_ref, mask_ref, mk)
    expect("mask_result_exact", True, ok)
    mask_zero_tail = bytearray(mask_ref)
    mask_zero_tail[1] = 0x00  # bits 8..15, ten of which are tail bits
    ok, _ = compare_vreg(mask_ref, mask_ref, bytes(mask_zero_tail), mk)
    expect("mask_tail_bits_zero", False, ok)

    # vector FP refused outright
    refused = None
    try:
        compare_vreg(prev, ref, prev, dict(family="vfredosum", sew_bits=32,
                                           vd=2, vl=4))
    except FamilyRefused as exc:
        refused = exc.family
    expect_refusal("vector_fp_refused", refused, "FamilyRefused(%s)" % refused)

    # unknown family refused, never defaulted to equality
    refused = None
    try:
        compare_vreg(prev, ref, prev, dict(family="vsesus", sew_bits=8, vl=4))
    except FamilyRefused as exc:
        refused = exc.family
    expect_refusal("unknown_family_refused", refused,
                   "FamilyRefused(%s)" % refused)

    # prestart before tail: mask op with vstart >= vl -- bits below vstart
    # must stay undisturbed (even though they are >= vl), bits from vstart
    # up are one-filled tail
    mkps = dict(family="masklog", sew_bits=8, vd=1, vl=4, vstart=8)
    ps_prev = bytes(VLEN_BYTES)  # all mask bits 0 below
    ps_ok = bytearray(ps_prev)
    for bit in range(8, 128):
        ps_ok[bit // 8] |= 1 << (bit % 8)
    ok, _ = compare_vreg(ps_prev, ps_prev, bytes(ps_ok), mkps)
    expect("mask_prestart_ge_vl_undisturbed", True, ok)
    ps_bad = bytearray(ps_ok)
    ps_bad[0] |= 0b11110000  # bits 4..7: >=vl but <vstart, forced to one
    ok, d = compare_vreg(ps_prev, ps_prev, bytes(ps_bad), mkps)
    expect("mask_prestart_ge_vl_forced_ones_refused", False, ok, str(d))

    # widening reduction: tail elements are 2*SEW wide; a tail element
    # assembled from independently legal halves is refused
    rw = dict(family="redwide", sew_bits=16, vd=5, vl=4, vta=1, vma=0)
    rw_zero = bytes(VLEN_BYTES)
    rw_ref = bytearray(VLEN_BYTES)
    rw_ref[0:4] = b"\x11\x22\x33\x44"  # 2*SEW accumulator
    ok, _ = compare_vreg(rw_zero, bytes(rw_ref), bytes(rw_ref), rw)
    expect("redwide_elem0_exact", True, ok)
    rw_half = bytearray(rw_ref)
    rw_half[8:10] = b"\x00\x00"        # low half of widened tail elem 1
    rw_half[10:12] = b"\xff\xff"       # high half all-ones: half-legal mix
    ok, d = compare_vreg(rw_zero, bytes(rw_ref), bytes(rw_half), rw)
    expect("redwide_tail_half_legal_refused", False, ok, str(d))
    rw_whole = bytearray(rw_ref)
    rw_whole[8:12] = b"\xff" * 4       # whole widened tail element all-ones
    ok, _ = compare_vreg(rw_zero, bytes(rw_ref), bytes(rw_whole), rw)
    expect("redwide_tail_whole_ones_accepted", True, ok)

    # masked slide: a masked-off active element inside the written window
    # may be pre-state or all ones (vma=1), not forced to the reference.
    # Mask byte 0b11111001 clears bit 1, so element 1 is masked-off while
    # elements 2..3 stay active.
    sl = dict(family="slide", sew_bits=32, vd=2, vl=4, vta=1, vma=1,
              offset=1, mask=bytes([0b11111001] + [0xFF] * 15))
    sl_pre = bytes(range(VLEN_BYTES))
    sl_ref = bytearray(sl_pre)
    sl_ref[4:8] = b"\xaa\xbb\xcc\xdd"  # reference's computed element
    got = bytearray(sl_ref)
    got[4:8] = sl_pre[4:8]             # masked-off (bit1=0): pre-state legal
    ok, _ = compare_vreg(sl_pre, bytes(sl_ref), bytes(got), sl)
    expect("masked_slide_prestate_accepted", True, ok)
    got = bytearray(sl_ref)
    got[4:8] = b"\xff\xff\xff\xff"     # masked-off: all ones also legal
    ok, _ = compare_vreg(sl_pre, bytes(sl_ref), bytes(got), sl)
    expect("masked_slide_ones_accepted", True, ok)
    got = bytearray(sl_ref)
    got[4:8] = b"\x5a\x5a\x5a\x5a"     # masked-off: anything else refused
    ok, d = compare_vreg(sl_pre, bytes(sl_ref), bytes(got), sl)
    expect("masked_slide_other_refused", False, ok, str(d))
    # slide prefix [0,offset) stays undisturbed regardless of the mask
    got = bytearray(sl_ref)
    got[0:4] = b"\x11\x11\x11\x11"
    ok, d = compare_vreg(sl_pre, bytes(sl_ref), bytes(got), sl)
    expect("slide_prefix_undisturbed", False, ok, str(d))

    # memory compare controls
    mem = compare_memory_bytes(b"\x01\x02", b"\x01\x03", 0x80000400)
    expect("memory_first_byte_named", False, mem["verdict"] == "PASS", str(mem))
    mem = compare_memory_bytes(b"\x01\x02", b"\x01\x02", 0x80000400)
    expect("memory_equal", True, mem["verdict"] == "PASS")

    failed = [c for c in checks if not c["ok"]]
    print(json.dumps({"controls": len(checks), "failed": len(failed),
                      "details": checks}, indent=2, sort_keys=True))
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--selftest", action="store_true",
                        help="run the policy controls")
    args = parser.parse_args()
    if args.selftest:
        return _selftest()
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
