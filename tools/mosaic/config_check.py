"""Load and check the frozen MosaicRV profile/ISA/PMA/CSR/geometry configuration.

Three layers of checking, all of which must pass:

1. **Schema** — each document validates against its JSON Schema
   (`config/schema/*.json`) using the dependency-free subset validator.
2. **Semantic** — rules a schema cannot express: PMA legality, region overlap,
   CSR field legality, geometry consistency, and the rule that a profile may
   never claim a capability above its own rung.
3. **Derivation** — `misa`, the ISA string and the build manifest are *derived*
   from the same profile + ladder + implementation-status inputs, so the DUT,
   the compiler flags and the reference model can never disagree.

Nothing here consults the implementation. A profile declares a target; whether
that target may be *advertised* is decided by
`config/status/implementation_status.json`, which records delivered work
packages. Advertising a capability whose implementation tasks have not delivered
is a hard failure, not a warning.
"""

from __future__ import annotations

import hashlib
import json
import os
from typing import Any, Dict, List, Optional, Tuple

from . import jsonschema_mini

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
CONFIG_ROOT = os.path.join(REPO_ROOT, "config")
SCHEMA_ROOT = os.path.join(CONFIG_ROOT, "schema")

PROFILE_ORDER = ["p0", "p1", "p2", "p3"]

# Devices the SoC actually implements. A memory map naming any other device is
# rejected: an unimplemented device must not appear in a published map, or the
# platform contract silently becomes a lie (docs/implementation-plan.md I-001).
KNOWN_DEVICES = frozenset(["uart", "test_harness", "clint", "msip"])

# RISC-V misa extension bit assignments (ISA manual, "misa" register table).
# Zicsr/Zifencei/Zicntr/Zihpm are deliberately absent: since those extensions were
# split out of the base ISA they have no misa bit.
MISA_BITS = {
    "A": 0,
    "B": 1,
    "C": 2,
    "D": 3,
    "F": 5,
    "H": 6,
    "I": 8,
    "J": 9,
    "M": 12,
    "N": 13,
    "P": 15,
    "Q": 16,
    "S": 18,
    "U": 20,
    "V": 21,
    "W": 22,
}
MISA_MXL_SHIFT = 62

# Architectural integer register count for RV64; x0 is never renamed.
ARCH_INT_REGS = 32

# Registers that hold a program counter. Their low bits are the instruction-
# address alignment (IALIGN) rule's, and IALIGN is a property of the profile:
# Priv v1.12 says "The low bit of mepc (mepc[0]) is always zero. On
# implementations that support only IALIGN=32, the two low bits (mepc[1:0]) are
# always zero", and the same for sepc. The alignment bits of these registers are
# therefore *derived* from the profile's claimed extensions (see `ialign`) and
# declared as such in the table (`ialign_bits`), never frozen as writable or
# unmodifiable -- freezing them is exactly the EX-034 defect.
PC_VALUED_CSRS = ("mepc", "sepc")

# What a CSR *is*, as opposed to where it lives: the behavioural role its entry
# declares in `config/csr/*.json`. Two registers can share a role across
# privilege levels -- mstatus and sstatus are both `status`, mepc and sepc are
# both `trap-pc` -- because the machinery that reads and writes them is the same
# and only the address decides which one an access selects. The role is what
# lets a tool or a model reason about a register it has never seen; a CSR that
# declares no role, or one outside this set, is a CSR nobody can reason about, so
# `_check_csr` rejects it here rather than letting it reach a unit case and fail
# there with a decode error (the class of defect that `generated table row
# sstatus has no known role` was).
CSR_ROLES = frozenset((
    "status",              # mstatus, sstatus
    "isa",                 # misa
    "delegation",          # medeleg, mideleg
    "intr-enable",         # mie, sie
    "intr-pending",        # mip, sip
    "trap-vector",         # mtvec, stvec
    "counter-enable",      # mcounteren, scounteren
    "scratch",             # mscratch, sscratch
    "trap-pc",             # mepc, sepc
    "trap-cause",          # mcause, scause
    "trap-value",          # mtval, stval
    "machine-id",          # mvendorid, marchid, mimpid, mhartid
    "cycle-counter",       # mcycle
    "instret-counter",     # minstret
    "counter-shadow",      # cycle, time, instret
    "address-translation",  # satp
    "env-config",          # senvcfg
    "pmp-config",          # pmpcfg0, pmpcfg2
    "pmp-address",         # pmpaddr0..pmpaddr15
    "vector-state",        # vstart, vxsat, vxrm, vcsr, vl, vtype, vlenb
    "fp-state",            # fflags, frm, fcsr (work package I-050)
    "timer-compare",       # stimecmp (Sstc)
    "hpm-counter",         # mhpmcounter3..7, the writable backing of the
                           # hpmcounter read-only shadows
    "counter-event",       # mhpmevent3..7 (Sscofpmf OF/MINH/SINH/UINH)
    "counter-overflow",    # scountovf (Sscofpmf)
    "state-enable",        # mstateen0..3, sstateen0..3, hstateen0..3 (Smstateen/
                           # Ssstateen): one gate bit per unit of extension state,
                           # controlled at each level for the levels below it
))


class Problem(object):
    __slots__ = ("where", "message")

    def __init__(self, where: str, message: str) -> None:
        self.where = where
        self.message = message

    def __str__(self) -> str:
        return "%s: %s" % (self.where, self.message)

    def as_dict(self) -> Dict[str, str]:
        return {"where": self.where, "message": self.message}


class Bundle(object):
    """Everything one profile needs, plus every problem found while gathering it."""

    def __init__(self, name: str) -> None:
        self.name = name
        self.problems: List[Problem] = []
        self.profile: Optional[Dict[str, Any]] = None
        self.ladder: Optional[Dict[str, Any]] = None
        self.memory: Optional[Dict[str, Any]] = None
        self.geometry: Optional[Dict[str, Any]] = None
        self.csr_tables: List[Dict[str, Any]] = []
        self.csr_rules: Optional[Dict[str, Any]] = None
        self.status: Optional[Dict[str, Any]] = None
        self.input_hashes: Dict[str, str] = {}

    def fail(self, where: str, message: str) -> None:
        self.problems.append(Problem(where, message))

    @property
    def ok(self) -> bool:
        return not self.problems

    @property
    def csr_count(self) -> int:
        return sum(len(block["csrs"]) for table in self.csr_tables for block in table["modes"])


# ---------------------------------------------------------------------------
# loading
# ---------------------------------------------------------------------------


def _load_json(path: str, bundle: Bundle, where: str) -> Optional[Dict[str, Any]]:
    try:
        with open(path, "r") as handle:
            raw = handle.read()
    except OSError as exc:
        bundle.fail(where, "cannot read %s: %s" % (os.path.relpath(path, REPO_ROOT), exc))
        return None
    bundle.input_hashes[os.path.relpath(path, REPO_ROOT)] = hashlib.sha256(
        raw.encode("utf-8")
    ).hexdigest()
    try:
        return json.loads(raw)
    except ValueError as exc:
        bundle.fail(where, "invalid JSON in %s: %s" % (os.path.relpath(path, REPO_ROOT), exc))
        return None


def _validate(bundle: Bundle, document: Any, schema_name: str, where: str) -> None:
    schema = _load_json(os.path.join(SCHEMA_ROOT, schema_name), bundle, "%s schema" % where)
    if schema is None:
        return
    for path, message in jsonschema_mini.validate(document, schema):
        bundle.fail("%s%s" % (where, path), message)


def load(name: str, config_root: Optional[str] = None) -> Bundle:
    """Gather and check every configuration input for profile `name`."""
    bundle = Bundle(name)
    if name not in PROFILE_ORDER:
        bundle.fail(
            "profile",
            "unknown profile %r; known profiles are %s" % (name, ", ".join(PROFILE_ORDER)),
        )
        return bundle

    root = config_root or CONFIG_ROOT

    profile = _load_json(os.path.join(root, "profiles", "%s.json" % name), bundle, "profile")
    if profile is None:
        return bundle
    bundle.profile = profile
    _validate(bundle, profile, "profile.schema.json", "profile")

    bundle.ladder = _load_json(
        os.path.join(root, "capability_ladder.json"), bundle, "capability ladder"
    )

    memory_rel = profile.get("memory_map_file")
    if memory_rel:
        bundle.memory = _load_json(os.path.join(root, memory_rel), bundle, "memory map")
        if bundle.memory is not None:
            _validate(bundle, bundle.memory, "memory_map.schema.json", "memory map")

    geometry_rel = profile.get("geometry_file")
    if geometry_rel:
        bundle.geometry = _load_json(os.path.join(root, geometry_rel), bundle, "geometry")
        if bundle.geometry is not None:
            _validate(bundle, bundle.geometry, "geometry.schema.json", "geometry")

    for csr_rel in profile.get("csr_files", []):
        table = _load_json(os.path.join(root, csr_rel), bundle, "csr table %s" % csr_rel)
        if table is None:
            continue
        bundle.csr_tables.append(table)
        _validate(bundle, table, "csr.schema.json", "csr table %s" % csr_rel)

    status_path = os.path.join(root, "status", "implementation_status.json")
    if os.path.exists(status_path):
        bundle.status = _load_json(status_path, bundle, "implementation status")

    # The CSR legality-relationship rule ledger (V-017). It is additive to the
    # implementation table: the table says which bits are writable, the ledger
    # says which *relationship* each bit obeys, which clause licenses it, and the
    # positive and negative example the comparator is checked by. The case
    # csr.rule_ledger is generated from this file and must visit every rule, so a
    # rule with no reachable stimulus is a failure rather than a skip.
    ledger_path = os.path.join(root, "csr", "rule_ledger.json")
    if os.path.exists(ledger_path):
        ledger = _load_json(ledger_path, bundle, "csr rule ledger")
        if ledger is not None:
            bundle.csr_rules = ledger
            _validate(bundle, ledger, "csr_rules.schema.json", "csr rule ledger")

    _check_capabilities(bundle)
    _check_memory(bundle, name)
    _check_reservation(bundle, name)
    _check_geometry(bundle, name)
    _check_csr(bundle, name)
    _check_csr_rules(bundle, name)
    _check_cross_references(bundle)
    return bundle


# ---------------------------------------------------------------------------
# capability ladder
# ---------------------------------------------------------------------------


def _ladder_index(bundle: Bundle) -> Dict[str, Any]:
    caps: Dict[str, Any] = {}
    if bundle.ladder:
        for cap in bundle.ladder.get("capabilities", []):
            caps[cap["name"]] = cap
    return caps


def _check_capabilities(bundle: Bundle) -> None:
    if not bundle.profile or not bundle.ladder:
        return
    caps = _ladder_index(bundle)
    profile_name = bundle.name
    profile_rank = PROFILE_ORDER.index(profile_name)
    claimed = bundle.profile["isa_target"]["extensions"]
    modes = bundle.profile["privilege_modes"]
    isa = bundle.profile["isa_target"]

    for name in claimed:
        cap = caps.get(name)
        if cap is None:
            bundle.fail(
                "profile %s" % profile_name,
                "claims capability %r which has no row in config/capability_ladder.json" % name,
            )
            continue
        if PROFILE_ORDER.index(cap["min_profile"]) > profile_rank:
            bundle.fail(
                "profile %s" % profile_name,
                "claims %r but that capability first exists at %s; advertising ahead of "
                "implementation is the exact failure docs/implementation-plan.md#1.1 forbids"
                % (name, cap["min_profile"]),
            )
        if not cap.get("impl_tasks"):
            bundle.fail("capability %s" % name, "has no implementation task; unbacked claim")
        if not cap.get("verify_tasks"):
            bundle.fail("capability %s" % name, "has no verification task; unbacked claim")

    for mode in modes:
        cap = caps.get(mode)
        if cap is None:
            bundle.fail(
                "profile %s" % profile_name,
                "claims privilege mode %r with no capability ladder row" % mode,
            )
            continue
        if PROFILE_ORDER.index(cap["min_profile"]) > profile_rank:
            bundle.fail(
                "profile %s" % profile_name,
                "claims privilege mode %r but that mode first exists at %s"
                % (mode, cap["min_profile"]),
            )

    # Zicsr and Zifencei are a pair in RVA23; neither may appear alone.
    has_zicsr = "Zicsr" in claimed
    has_zifencei = "Zifencei" in claimed
    if has_zicsr != has_zifencei:
        bundle.fail(
            "profile %s" % profile_name,
            "Zicsr and Zifencei must be claimed together (RVA23U64 mandatory pair), got "
            "zicsr=%s zifencei=%s" % (has_zicsr, has_zifencei),
        )

    has_v = "V" in claimed
    if has_v and not isinstance(isa["vlen"], int):
        bundle.fail("profile %s" % profile_name, "claims V but vlen is not an integer")
    if not has_v and isa["vlen"] is not None:
        bundle.fail("profile %s" % profile_name, "declares vlen without claiming V")
    if has_v and isa["elen"] not in (32, 64):
        bundle.fail("profile %s" % profile_name, "claims V but elen must be 32 or 64")
    if isinstance(isa["vlen"], int) and isa["vlen"] < 128:
        bundle.fail("profile %s" % profile_name, "VLEN must be at least 128 for RVA23")

    table_modes = set()
    for table in bundle.csr_tables:
        for block in table.get("modes", []):
            table_modes.add(block["mode"])
    for mode in modes:
        if mode not in table_modes:
            bundle.fail(
                "profile %s" % profile_name,
                "privilege mode %r is claimed but no CSR table defines it" % mode,
            )


# ---------------------------------------------------------------------------
# PMA / memory map
# ---------------------------------------------------------------------------


def _check_memory(bundle: Bundle, profile_name: str) -> None:
    memory = bundle.memory
    if memory is None:
        return

    regions = memory["regions"]
    seen_names = set()
    for index, region in enumerate(regions):
        where = "memory map region[%d] %s" % (index, region.get("name", "?"))
        name = region.get("name")
        if name in seen_names:
            bundle.fail(where, "duplicate region name %r" % name)
        seen_names.add(name)

        base = region["base"]
        size = region["size"]
        if base + size > (1 << 64):
            bundle.fail(where, "region wraps the 64-bit physical address space")
        if size & (size - 1) != 0:
            bundle.fail(where, "region size %d is not a power of two" % size)
        if base % size != 0:
            bundle.fail(where, "region base 0x%x is not aligned to its size 0x%x" % (base, size))

        # PMA legality from the RISC-V privileged specification: an
        # implementation must not treat non-idempotent memory as cacheable, must
        # not execute a region it cannot read, and must not promise atomicity it
        # cannot hold.
        if region["cacheable"] and not region["idempotent"]:
            bundle.fail(where, "cacheable region is not idempotent; illegal PMA combination")
        if region["executable"] and not region["readable"]:
            bundle.fail(where, "executable region is not readable; instruction fetch cannot work")
        if region["kind"] == "rom" and region["writable"]:
            bundle.fail(where, "rom region is writable")
        if region["kind"] == "mmio" and region["cacheable"]:
            bundle.fail(where, "mmio region must not be cacheable")
        if not (region["readable"] or region["writable"]) and region["error_response"] == "none":
            bundle.fail(where, "region denies both read and write but declares no error response")

        granule = region["atomic_granule"]
        if granule:
            if granule & (granule - 1) != 0:
                bundle.fail(where, "atomic_granule %d is not a power of two" % granule)
            elif granule > 8:
                bundle.fail(
                    where,
                    "atomic_granule %d exceeds the 8-byte maximum naturally aligned RISC-V "
                    "access; declare a smaller guarantee or serialize externally" % granule,
                )
            elif base % granule != 0:
                bundle.fail(
                    where,
                    "atomic_granule %d but base 0x%x is not aligned to it" % (granule, base),
                )
            elif size % granule != 0:
                bundle.fail(
                    where,
                    "atomic_granule %d but size 0x%x is not a multiple of it" % (granule, size),
                )

        if region["kind"] == "mmio":
            device = region.get("device")
            if not device:
                bundle.fail(where, "mmio region does not name a device")
            elif device not in KNOWN_DEVICES:
                bundle.fail(
                    where,
                    "mmio region names device %r which the SoC does not implement (known: %s)"
                    % (device, ", ".join(sorted(KNOWN_DEVICES))),
                )
        elif region.get("device"):
            bundle.fail(where, "non-mmio region must not name a device")

    ordered = sorted(regions, key=lambda r: r["base"])
    for left, right in zip(ordered, ordered[1:]):
        if left["base"] + left["size"] > right["base"]:
            bundle.fail(
                "memory map",
                "regions %s [0x%x,0x%x) and %s [0x%x,0x%x) overlap"
                % (
                    left["name"], left["base"], left["base"] + left["size"],
                    right["name"], right["base"], right["base"] + right["size"],
                ),
            )


# ---------------------------------------------------------------------------
# CSR tables
# ---------------------------------------------------------------------------


def _parse_bit_ranges(spec: List[str], width: int, field: str, where: str,
                      bundle: Bundle) -> List[Tuple[int, int]]:
    ranges: List[Tuple[int, int]] = []
    for item in spec:
        if ":" in item:
            msb_text, lsb_text = item.split(":", 1)
        else:
            msb_text = lsb_text = item
        try:
            msb = int(msb_text, 10)
            lsb = int(lsb_text, 10)
        except ValueError:
            bundle.fail(where, "field %s has non-numeric bit range %r" % (field, item))
            continue
        if msb < lsb:
            msb, lsb = lsb, msb
        if lsb < 0 or msb >= width:
            bundle.fail(
                where,
                "field %s range %r lies outside the declared width %d" % (field, item, width),
            )
            continue
        ranges.append((msb, lsb))
    return ranges


def _ranges_overlap(a: List[Tuple[int, int]], b: List[Tuple[int, int]]) -> bool:
    for a_hi, a_lo in a:
        for b_hi, b_lo in b:
            if a_lo <= b_hi and b_lo <= a_hi:
                return True
    return False


def _check_csr(bundle: Bundle, profile_name: str) -> None:
    claimed_modes = set(bundle.profile["privilege_modes"]) if bundle.profile else set()

    # A profile may leave a CSR address range deliberately unimplemented. That is a
    # legitimate, common state -- a profile that does not implement two-stage
    # translation has no hypervisor CSRs at all -- but it must be *declared*, so
    # the absence can be checked rather than merely asserted in prose, and so the
    # CSR unit can be told which numbers must raise illegal instruction.
    absent = []
    for table in bundle.csr_tables:
        for span in table.get("absent_csr_ranges", []):
            first, last = span["first"], span["last"]
            if first > last:
                bundle.fail("csr table absent range",
                            "range 0x%03x..0x%03x has first > last" % (first, last))
                continue
            absent.append((first, last, span.get("reason", "")))

    for table in bundle.csr_tables:
        if profile_name not in table.get("profiles", []):
            bundle.fail(
                "csr table",
                "table does not list profile %r in its `profiles` array, so it may not be "
                "used by that profile" % profile_name,
            )
        if not table["modes"] and not table.get("absent_csr_ranges"):
            bundle.fail(
                "csr table",
                "defines no CSRs and declares no absent ranges; an empty table must say "
                "what it is deliberately leaving out and why",
            )
        for mode_block in table["modes"]:
            mode = mode_block["mode"]
            if mode not in claimed_modes:
                bundle.fail(
                    "csr table mode %s" % mode,
                    "profile %r does not claim privilege mode %s, so this table may not "
                    "define it" % (profile_name, mode),
                )
            by_address: Dict[int, Any] = {}
            for csr in mode_block["csrs"]:
                where = "csr %s.%s" % (mode, csr.get("name", "?"))
                address = csr["address"]
                width = csr["width"]
                behavior = csr["behavior"]
                access = csr["access"]

                if address in by_address:
                    bundle.fail(
                        where,
                        "address 0x%03x already used by %r in the same privilege mode"
                        % (address, by_address[address]),
                    )
                by_address[address] = csr.get("name")

                if csr["reset"] >= (1 << width):
                    bundle.fail(
                        where,
                        "reset value 0x%x does not fit in the declared %d-bit width"
                        % (csr["reset"], width),
                    )
                if access == "reserved":
                    bundle.fail(where, "a published CSR table may not declare a reserved address")
                if behavior == "fixed" and access != "ro":
                    bundle.fail(where, "fixed-behaviour CSR must be read-only, got %r" % access)
                if behavior == "fixed" and csr.get("writable_fields"):
                    bundle.fail(where, "fixed-behaviour CSR must not declare writable fields")

                writable = _parse_bit_ranges(
                    csr.get("writable_fields", []), width, "writable_fields", where, bundle
                )
                wpri = _parse_bit_ranges(
                    csr.get("wpri_fields", []), width, "wpri_fields", where, bundle
                )
                fixed = _parse_bit_ranges(
                    csr.get("unmodifiable_bits", []), width, "unmodifiable_bits", where, bundle
                )
                ialign_bits = _parse_bit_ranges(
                    csr.get("ialign_bits", []), width, "ialign_bits", where, bundle
                )
                if _ranges_overlap(writable, wpri):
                    bundle.fail(where, "writable_fields and wpri_fields overlap")
                if _ranges_overlap(writable, fixed) or _ranges_overlap(wpri, fixed):
                    bundle.fail(where, "declared fields overlap unmodifiable_bits")
                if _ranges_overlap(ialign_bits, writable) or _ranges_overlap(ialign_bits, wpri) \
                        or _ranges_overlap(ialign_bits, fixed):
                    bundle.fail(
                        where,
                        "ialign_bits overlaps a declared writable, WPRI or unmodifiable "
                        "field; a bit's writability is either declared here or derived "
                        "from the profile's IALIGN, never both",
                    )

                # The IALIGN rule. A program-counter register must say which of
                # its low bits follow the profile's instruction-address alignment,
                # and the generator widens or masks them from the profile's
                # claimed extensions. Freezing bit 1 either way in the table is
                # the inconsistency EX-034 recorded: a profile that claims C has
                # IALIGN=16 and mepc[1]/sepc[1] writable, one that does not has
                # IALIGN=32 and both low bits read-only zero.
                if csr.get("name") in PC_VALUED_CSRS:
                    if sorted(ialign_bits) != [(1, 0)]:
                        bundle.fail(
                            where,
                            "a program-counter register must declare ialign_bits "
                            '["1:0"] so its low bits follow the profile\'s IALIGN '
                            "instead of being frozen in the table",
                        )
                    if (1, 1) in fixed or (1, 1) in writable:
                        bundle.fail(
                            where,
                            "bit 1 of a program-counter register is IALIGN-derived "
                            "(read-only zero exactly when the profile does not claim C) "
                            "and must not be declared writable or unmodifiable",
                        )

                if behavior == "warl_wpri" and not (writable and wpri):
                    bundle.fail(
                        where,
                        "behavior warl_wpri requires both writable_fields and wpri_fields "
                        "to be non-empty",
                    )
                if behavior in ("warl", "warl_wpri") and access == "ro":
                    bundle.fail(where, "WARL behaviour requires a writable CSR")
                if behavior == "wpri" and not wpri:
                    bundle.fail(where, "behavior wpri requires a non-empty wpri_fields")
                if not csr.get("spec_clause"):
                    bundle.fail(where, "missing spec_clause; an unproven CSR must not ship")

                # The role: what this register *is*. Declared, not derived from
                # the name, because the name is an instance ("pmpaddr7") while
                # the role is the machinery ("pmp-address"), and because the
                # closed set is what lets every consumer classify a register --
                # including one added after it was written. A CSR with no role,
                # or with one outside CSR_ROLES, is rejected here so the failure
                # is a configuration gate failure rather than a decode failure
                # inside a unit case.
                role = csr.get("role")
                if not role:
                    bundle.fail(
                        where,
                        "missing role; a CSR with no declared role is a CSR nobody "
                        "can reason about (declared roles: %s)"
                        % ", ".join(sorted(CSR_ROLES)),
                    )
                elif role not in CSR_ROLES:
                    bundle.fail(
                        where,
                        "unknown role %r; declared roles are %s"
                        % (role, ", ".join(sorted(CSR_ROLES))),
                    )

                # Extension-state fields. The privileged specification states that
                # mstatus.FS shall not be read-only zero when the F extension is
                # implemented, and the same for VS and the V extension. Only that
                # direction is enforced: these CSR tables are shared across all four
                # profiles, so a field that is writable but reads zero in a profile
                # without F is the correct single description of "no floating-point
                # state exists", not a violation. The reverse -- claiming F while
                # declaring FS read-only zero -- hides real dirty state and is rejected.
                #
                # `writable` and `fixed` above are *parsed* (msb, lsb) tuples, so
                # membership against declared field names must use the raw lists.
                declared_fixed = csr.get("unmodifiable_bits", [])
                for field, capability in (("14:13", "F"), ("10:9", "V")):
                    if field not in declared_fixed:
                        continue
                    if capability in bundle.profile["isa_target"]["extensions"]:
                        bundle.fail(
                            where,
                            "field %s is read-only zero but this profile claims %s; the "
                            "specification requires the field not to be read-only zero "
                            "when the extension is implemented" % (field, capability),
                        )

                for first, last, reason in absent:
                    if first <= address <= last:
                        bundle.fail(
                            where,
                            "address 0x%03x lies inside a range this profile declares "
                            "unimplemented (%s)" % (address, reason),
                        )


# ---------------------------------------------------------------------------
# CSR rule ledger (V-017)
# ---------------------------------------------------------------------------


_RULE_KINDS = frozenset(["strict", "warl_allowed", "read_only", "alias", "permission"])
_EXAMPLE_OPS = frozenset(["csrrw", "csrrs", "csrrc", "csrr"])


def _ledger_bits_mask(spec: str, width: int, where: str, bundle: Bundle) -> Optional[int]:
    """Parse a ledger `bits` string ("3", "14:13", "63,35:32") into a mask."""
    mask = 0
    for item in spec.split(","):
        if ":" in item:
            hi_text, lo_text = item.split(":", 1)
        else:
            hi_text = lo_text = item
        try:
            hi, lo = int(hi_text, 10), int(lo_text, 10)
        except ValueError:
            bundle.fail(where, "bit spec %r is not numeric" % item)
            return None
        if hi < lo:
            hi, lo = lo, hi
        if lo < 0 or hi >= width:
            bundle.fail(where, "bit spec %r lies outside the %d-bit register" % (item, width))
            return None
        mask |= ((1 << (hi - lo + 1)) - 1) << lo
    return mask


def _check_csr_rules(bundle: Bundle, profile_name: str) -> None:
    """Cross-check the V-017 rule ledger against the profile's implementation table.

    The schema says the ledger is well-formed. This says it is *about this
    profile*: every rule names a CSR the table implements (or is explicitly about
    an address it does not), every implemented CSR carries at least one rule, the
    example's target addresses exist and are writable where a write is expected,
    every rule states the adjacent illegal result it rejects, and the address
    encoded permission of every implemented CSR agrees with the profile's mode
    list -- the part of the permission rule that no M-only stimulus can reach.
    """
    ledger = bundle.csr_rules
    if ledger is None:
        return
    if ledger.get("profile") != profile_name:
        # The ledger is written against one profile's implementation table; it is
        # loaded (and schema-checked) for every profile so a malformed file cannot
        # hide, but its addresses are only cross-checked against the table it names.
        return

    where = "csr rule ledger"
    merged: Dict[str, Dict[str, Any]] = {}
    by_address: Dict[int, str] = {}
    for table in bundle.csr_tables:
        for block in table.get("modes", []):
            for csr in block["csrs"]:
                merged.setdefault(csr["name"], csr)
                by_address[csr["address"]] = csr["name"]

    # The address-encoded permission rule: csr[9:8] is the lowest privilege level
    # that may access the register and csr[11:10] == 3 marks a read-only register,
    # so a write needs csr[9:8] (or M when the address is read-only). No
    # implemented CSR may require a privilege the profile does not implement.
    claimed = set(bundle.profile["privilege_modes"]) if bundle.profile else set()
    least = min(({ "U": 0, "S": 1, "H": 2, "M": 3 }[m] for m in claimed), default=3)
    for name, csr in sorted(merged.items()):
        address = csr["address"]
        min_r = (address >> 8) & 0x3
        min_w = 3 if ((address >> 10) & 0x3) == 0x3 else min_r
        if min_r > least:
            bundle.fail(
                "csr %s" % name,
                "address 0x%03x encodes a minimum privilege %d above the least mode "
                "profile %s implements (%d); the permission precondition is unmet"
                % (address, min_r, profile_name, least),
            )
        if csr["access"] != "ro" and min_w > least:
            bundle.fail(
                "csr %s" % name,
                "address 0x%03x requires privilege %d to write but profile %s implements "
                "only down to %d" % (address, min_w, profile_name, least),
            )

    seen_ids = set()
    covered: Dict[str, int] = {}
    for index, rule in enumerate(ledger["rules"]):
        rid = rule["id"]
        rule_where = "%s rule %s" % (where, rid)
        if rid in seen_ids:
            bundle.fail(rule_where, "duplicate rule id")
        seen_ids.add(rid)

        kind = rule["kind"]
        if kind not in _RULE_KINDS:
            bundle.fail(rule_where, "unknown rule kind %r" % kind)

        csr_name = rule["csr"]
        csr = merged.get(csr_name)
        if csr_name == "unimplemented":
            if rule["address"] in by_address:
                bundle.fail(
                    rule_where,
                    "declared 'unimplemented' but address 0x%03x implements %s"
                    % (rule["address"], by_address[rule["address"]]),
                )
            width = 64
        else:
            if csr is None:
                bundle.fail(rule_where, "names CSR %r which profile %s does not implement"
                            % (csr_name, profile_name))
                continue
            if csr["address"] != rule["address"]:
                bundle.fail(
                    rule_where,
                    "address 0x%03x disagrees with the table's 0x%03x for %s"
                    % (rule["address"], csr["address"], csr_name),
                )
            width = csr["width"]
            covered[csr_name] = covered.get(csr_name, 0) + 1

        mask = _ledger_bits_mask(rule["bits"], width, rule_where, bundle)

        for tag in ("positive", "negative"):
            example = rule[tag]
            ex_where = "%s %s" % (rule_where, tag)
            if example["op"] not in _EXAMPLE_OPS:
                bundle.fail(ex_where, "unknown op %r" % example["op"])
            target = int(example.get("target", "0x%03x" % rule["address"]), 16)
            write_target = int(example.get("write_target", "0x%03x" % target), 16)
            if example["op"] != "csrr":
                if write_target not in by_address:
                    # Only a permission rule may write an address the table does
                    # not implement, and it must expect the write to trap.
                    if kind != "permission" or example["traps"] < 1:
                        bundle.fail(
                            ex_where,
                            "write target 0x%03x is not an implemented CSR and the rule "
                            "does not expect a trap" % write_target,
                        )
                else:
                    written = merged[by_address[write_target]]
                    if written["access"] == "ro" and example["traps"] < 1:
                        bundle.fail(
                            ex_where,
                            "writes read-only CSR %s without expecting a trap"
                            % written["name"],
                        )
                    if csr is not None and written["name"] != csr_name and kind != "alias":
                        bundle.fail(
                            ex_where,
                            "writes %s but the rule is about %s (only an alias rule may "
                            "write a different register)" % (written["name"], csr_name),
                        )
            if target not in by_address:
                # Only a permission rule may aim at an address the table does not
                # implement, and it must expect the access to trap.
                if kind != "permission" or example["traps"] < 1:
                    bundle.fail(
                        ex_where,
                        "read target 0x%03x is not implemented and the rule does not "
                        "expect a trap" % target,
                    )

        # The card's central requirement: every rule carries the adjacent illegal
        # result it rejects, or it is not a rule the comparator can be wrong about.
        if "forbid" not in rule["positive"] and "forbid" not in rule["negative"]:
            bundle.fail(
                rule_where,
                "neither example names the adjacent illegal result (no `forbid`); the "
                "comparator would accept every difference, which is the auto-waiver "
                "fail mode",
            )

    for name in sorted(merged):
        if name not in covered:
            bundle.fail(
                where,
                "implemented CSR %s has no rule; the ledger must cover every implemented "
                "CSR, not only the interesting ones" % name,
            )


# ---------------------------------------------------------------------------
# geometry
# ---------------------------------------------------------------------------


def _strip_json_comments(text: str) -> str:
    """Remove // and /* */ comments from a JSON document, honoring strings.

    The ACT reference platform declaration (tests/act4/mosaic-*/sail.json) is
    JSON with comments, the form Sail's own config uses. Stripping comments --
    and only comments -- makes it readable by the same strict parser everything
    else uses; a document that needs more than that is a generation failure, not
    something to guess at.
    """
    out: List[str] = []
    i, n = 0, len(text)
    in_string = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _check_reservation(bundle: Bundle, profile_name: str) -> None:
    """The platform's LR/SC reservation-set declaration.

    The reservation set size is a *platform* property, so it is declared in
    config/profiles/<profile>.json and reaches the RTL and the cases as the
    generated constant MOSAIC_RESERVATION_SET_SIZE_EXP -- never from the RTL's
    own granule constant, which is the value being checked. For a profile that
    also ships an ACT reference platform declaration
    (tests/act4/mosaic-<profile>/sail.json), the two copies of this one fact are
    cross-checked here, so the case's expectation and the reference model's
    cannot drift while the RTL matches neither.
    """
    profile = bundle.profile
    if profile is None:
        return
    declared = profile.get("reservation")
    if declared is None:
        bundle.fail(
            "profile %s reservation" % profile_name,
            "no reservation declaration; the LR/SC reservation set size is a platform "
            "property and must be stated rather than read back from the RTL",
        )
        return

    exp = declared.get("set_size_exp")
    if not isinstance(exp, int) or isinstance(exp, bool) or not 3 <= exp <= 12:
        bundle.fail(
            "profile %s reservation" % profile_name,
            "set_size_exp %r is not an integer in 3..12 (RV64 requires at least 8 "
            "bytes and the ISA caps the set at 4096)" % (exp,),
        )
        return

    act_path = os.path.join(REPO_ROOT, "tests", "act4", "mosaic-%s" % profile_name,
                            "sail.json")
    if not os.path.exists(act_path):
        # No reference declaration ships for this profile; the profile's own
        # declaration is the only source and is checked above.
        return
    try:
        with open(act_path, "r", encoding="utf-8") as handle:
            act = json.loads(_strip_json_comments(handle.read()))
        reservation = act["platform"]["reservation"]
        act_exp = reservation["reservation_set_size_exp"]
        act_exact = reservation["require_exact_reservation_addr"]
    except (OSError, ValueError, KeyError, TypeError) as exc:
        bundle.fail(
            "profile %s reservation" % profile_name,
            "cannot read the ACT platform declaration %s: %s"
            % (os.path.relpath(act_path, REPO_ROOT), exc),
        )
        return

    if act_exp != exp:
        bundle.fail(
            "profile %s reservation" % profile_name,
            "declares set_size_exp %r but the ACT platform declaration %s declares %r; the "
            "case and the reference model would disagree about the reservation set"
            % (exp, os.path.relpath(act_path, REPO_ROOT), act_exp),
        )
    if bool(act_exact) != bool(declared.get("require_exact_addr")):
        bundle.fail(
            "profile %s reservation" % profile_name,
            "declares require_exact_addr %r but the ACT platform declaration %s declares %r"
            % (declared.get("require_exact_addr"), os.path.relpath(act_path, REPO_ROOT),
               act_exact),
        )


def _check_geometry(bundle: Bundle, profile_name: str) -> None:
    geometry = bundle.geometry
    if geometry is None or bundle.profile is None:
        return

    if geometry.get("profile") != profile_name:
        bundle.fail(
            "geometry",
            "geometry declares profile %r but is used by %r"
            % (geometry.get("profile"), profile_name),
        )

    rob = geometry["rob"]
    prf = geometry["int_prf"]
    frontend = geometry["frontend"]
    fabric = geometry["fabric"]
    rename = geometry["rename"]
    lsu = geometry["lsu"]

    def power_of_two(value: int) -> bool:
        return value > 0 and (value & (value - 1)) == 0

    if not power_of_two(rob["entries"]):
        bundle.fail(
            "geometry",
            "rob.entries=%d is not a power of two; the ROB pointer and wrap comparison "
            "would need an explicit terminator" % rob["entries"],
        )
    # The PRF is allocated from an explicit free list rather than a wrapping
    # pointer, so its depth need not be a power of two; docs/implementation-plan.md
    # section 1.2 deliberately picks 96. What must hold is that a bank index can be
    # decoded from a physical tag without ambiguity.
    if prf["entries"] % prf["banks"] != 0:
        bundle.fail(
            "geometry",
            "int_prf.entries=%d does not divide evenly into %d banks; bank index decoding "
            "would be ambiguous" % (prf["entries"], prf["banks"]),
        )
    if prf["entries"] <= ARCH_INT_REGS:
        bundle.fail(
            "geometry",
            "int_prf.entries=%d leaves no room for renaming above the %d architectural "
            "registers" % (prf["entries"], ARCH_INT_REGS),
        )
    if rename["rename_width"] > rename["dispatch_width"]:
        bundle.fail(
            "geometry",
            "rename_width=%d exceeds dispatch_width=%d; a macro could be allocated a "
            "physical register it can never issue" % (rename["rename_width"], rename["dispatch_width"]),
        )
    if fabric["iq_entries_per_cluster"] < rename["dispatch_width"]:
        bundle.fail(
            "geometry",
            "iq_entries_per_cluster=%d cannot hold one cycle of dispatch_width=%d"
            % (fabric["iq_entries_per_cluster"], rename["dispatch_width"]),
        )
    if lsu["lq_entries"] < 2 or lsu["sq_entries"] < 2:
        bundle.fail("geometry", "LQ and SQ must hold at least two entries to make progress")
    if fabric["result_fifo_per_cluster"] < fabric["alu_per_cluster"]:
        bundle.fail(
            "geometry",
            "result_fifo_per_cluster=%d cannot accept completions from %d ALUs in one cycle"
            % (fabric["result_fifo_per_cluster"], fabric["alu_per_cluster"]),
        )

    xlen = bundle.profile["xlen"]
    # The fetch target buffer is sized in bits and must be able to hold at least
    # one instruction of the widest supported length.
    quantum = frontend["target_quantum"]
    if quantum % 16 != 0 or quantum > xlen or quantum < 16:
        bundle.fail(
            "geometry",
            "frontend.target_quantum=%d bits is not a 16-bit-aligned window no wider than "
            "XLEN=%d" % (quantum, xlen),
        )

    # The rename stage holds as many physical registers in flight as the PRF has
    # allocatable entries, and its undo journal is bounded by how many allocations
    # can be outstanding at once, which is the ROB. For that bound to be sound
    # rather than hopeful:
    #
    #     allocatable tags  >=  ROB entries
    #
    # At p0 this is 96 - 32 = 64 = ROB_ENTRIES exactly, with nothing to spare. A
    # deeper ROB on the same PRF makes the journal the limiting structure and
    # reports spurious overflow on a machine that squashes correctly, so the
    # relationship is checked rather than assumed.
    allocatable = prf["entries"] - ARCH_INT_REGS
    if allocatable < rob["entries"]:
        bundle.fail(
            "geometry",
            "int_prf.entries=%d leaves %d allocatable tags after %d architectural "
            "registers, fewer than rob.entries=%d; the rename undo journal would "
            "overflow on a correctly-squashing machine. Deepen the PRF or shrink the ROB"
            % (prf["entries"], allocatable, ARCH_INT_REGS, rob["entries"]),
        )

    if bundle.profile.get("clusters") != fabric["clusters"]:
        bundle.fail(
            "geometry",
            "profile declares %r clusters but the fabric geometry declares %d"
            % (bundle.profile.get("clusters"), fabric["clusters"]),
        )

    # -- the scalable-axis constraint rules (docs/scalability-plan.md section 3) --
    #
    # S-4: every combination below is impossible for a reason that is stated in
    # the message, and it is rejected here by the key names it involves rather
    # than discovered later as a simulation symptom. A key that is *absent*
    # means the RTL's literal for that axis (the schema descriptions say which),
    # not zero; where the gate can model that literal it does, and where it
    # cannot (decode width, before S-1) the rule is decided only once the axis
    # is actually declared.
    if rename["rename_width"] < 1:
        bundle.fail(
            "geometry",
            "rename.rename_width=%d is not at least 1; a rename stage of width zero "
            "allocates no physical register and is not a pipeline stage" % rename["rename_width"],
        )

    # The rename/dispatch RTL implements one or two lanes and no more:
    # rtl/core/mosaic_rename.sv and rtl/core/mosaic_dispatch.sv are parameterised
    # over MOSAIC_RENAME_WIDTH / MOSAIC_DISPATCH_WIDTH and refuse any other width
    # at elaboration. The machine cannot sustain a wider lane count either -- the
    # decoded-instruction queue pops two lanes, the ROB has two allocation ports
    # and the retire path is two wide -- so a geometry that declared 6 would be
    # exactly the lie the schema enum exists to stop, told from the configuration
    # side. Rejected here by name as well as by the schema, so the two gates agree
    # on the same set.
    if rename["rename_width"] > 2:
        bundle.fail(
            "geometry",
            "rename.rename_width=%d is wider than the 2 lanes mosaic_rename.sv "
            "implements; the decoded-instruction queue, the ROB allocation ports and "
            "the retire path are all two wide, so the extra lanes could never be fed"
            % rename["rename_width"],
        )
    if rename["dispatch_width"] > 2:
        bundle.fail(
            "geometry",
            "rename.dispatch_width=%d is wider than the 2 decoded lanes "
            "mosaic_dispatch.sv implements; the decoded-instruction queue pops two "
            "lanes and the ROB has two allocation ports, so the extra lanes could "
            "never be dispatched" % rename["dispatch_width"],
        )

    # A one-wide rename/dispatch is supported by the RTL, but the core's retire
    # path is two wide, so a geometry that narrows allocation must keep the
    # retire width at two explicitly: otherwise the generated MOSAIC_RETIRE_WIDTH
    # defaults to the one-wide dispatch width and the core's two-lane retire
    # connection does not build. Verified: a one-wide rename/dispatch with
    # rob.commit_width=2 elaborates and passes the corpus with the same
    # retirement stream; the same geometry without the explicit key does not
    # build. Rejected by name so the configuration cannot derive a retire width
    # the RTL does not implement.
    effective_commit = rob.get("commit_width", rename["dispatch_width"])
    if effective_commit < 2:
        bundle.fail(
            "geometry",
            "rob.commit_width=%d (defaulting to rename.dispatch_width=%d) is narrower "
            "than the core's two-wide retire path; a one-wide rename/dispatch geometry "
            "must declare rob.commit_width=2 explicitly"
            % (effective_commit, rename["dispatch_width"]),
        )

    if "decode_width" in frontend:
        decode_width = frontend["decode_width"]
        if decode_width < 1:
            bundle.fail(
                "geometry",
                "frontend.decode_width=%d is not at least 1; a decoder that produces no "
                "control word per cycle cannot feed the queue" % decode_width,
            )
        if decode_width < rename["rename_width"]:
            bundle.fail(
                "geometry",
                "frontend.decode_width=%d is narrower than rename.rename_width=%d; you "
                "cannot rename more uops than the decoder delivers, and the extra rename "
                "ports would be starved every cycle"
                % (decode_width, rename["rename_width"]),
            )

    # S-2/S-4. The decoded-instruction queue must be able to hold one decode
    # group, or the decoder produces control words the queue can never accept and
    # the front end stalls every cycle by construction. An absent key means the
    # historical literal 8, matching what the generator emits.
    if "idec_queue_entries" in frontend:
        idec_queue_entries = frontend["idec_queue_entries"]
        decode_width = frontend.get("decode_width", 1)
        if idec_queue_entries < decode_width:
            bundle.fail(
                "geometry",
                "frontend.idec_queue_entries=%d cannot hold one decode group of "
                "frontend.decode_width=%d; the decoder would stall every cycle"
                % (idec_queue_entries, decode_width),
            )

    if rob["entries"] < rob["max_uops_per_macro"]:
        bundle.fail(
            "geometry",
            "rob.entries=%d cannot hold one macro of rob.max_uops_per_macro=%d uops; the "
            "largest macro the front end can present would never fit, so allocation of it "
            "could never complete" % (rob["entries"], rob["max_uops_per_macro"]),
        )

    if rob["entries"] < 2 * rename["rename_width"]:
        bundle.fail(
            "geometry",
            "rob.entries=%d is less than two allocation cycles (2 * rename.rename_width=%d); "
            "the window would be smaller than the allocator fills in two cycles, so the "
            "second allocation port never has room and the width is nominal"
            % (rob["entries"], 2 * rename["rename_width"]),
        )

    commit_width = rob.get("commit_width", rename["dispatch_width"])
    if commit_width < 1:
        bundle.fail(
            "geometry",
            "rob.commit_width=%d is not at least 1; a machine that can never retire an "
            "instruction makes no forward progress" % commit_width,
        )
    if commit_width > 2 * rob["max_uops_per_macro"]:
        bundle.fail(
            "geometry",
            "rob.commit_width=%d exceeds 2 * rob.max_uops_per_macro=%d; retire bandwidth "
            "beyond twice the largest macro retires more uops than the front end can ever "
            "present in a window, so the extra lanes are unexercisable"
            % (commit_width, 2 * rob["max_uops_per_macro"]),
        )

    if lsu["lq_entries"] < lsu["units"]:
        bundle.fail(
            "geometry",
            "lsu.lq_entries=%d is smaller than lsu.units=%d; a load unit with no queue entry "
            "can never be occupied, so it is dead hardware"
            % (lsu["lq_entries"], lsu["units"]),
        )
    if lsu["sq_entries"] < lsu["units"]:
        bundle.fail(
            "geometry",
            "lsu.sq_entries=%d is smaller than lsu.units=%d; a store unit with no queue entry "
            "can never be occupied, so it is dead hardware"
            % (lsu["sq_entries"], lsu["units"]),
        )

    # The load/store unit count is a configuration key, but it is not a knob the
    # machine can turn: mosaic_core.sv instantiates exactly one memory endpoint
    # (mosaic_lsu_endpoint u_lsu) with one load queue and one store queue behind
    # it, and MOSAIC_LSU_UNITS reaches the RTL only as mosaic_result_fifo's
    # producer count. A count above 1 would make the result FIFO expect results
    # from load/store units that do not exist -- bookkeeping sized for hardware
    # the core does not build. So 1 is the only count either gate accepts, and it
    # is named here as well as by the schema enum, so the two gates agree.
    if lsu["units"] > 1:
        bundle.fail(
            "geometry",
            "lsu.units=%d exceeds the 1 memory endpoint mosaic_core.sv instantiates "
            "(mosaic_lsu_endpoint u_lsu, with one load queue and one store queue); "
            "MOSAIC_LSU_UNITS only sizes mosaic_result_fifo's producer count, so a "
            "second load/store unit would be scheduled against hardware that does not "
            "exist" % lsu["units"],
        )

    if fabric["clusters"] < 1:
        bundle.fail(
            "geometry",
            "fabric.clusters=%d is zero; there is no issue fabric to schedule onto"
            % fabric["clusters"],
        )
    # The cluster count is a configuration key, but the core instantiates exactly
    # two clusters as fixed instances (u_c0 and u_c1), and MOSAIC_CLUSTERS reaches
    # the RTL only as the redirect arbiter's per-cluster port set and
    # mosaic_lease_alloc's port/result-bookkeeping sizes. A different count would
    # size those for a fabric the core does not build: one cluster leaves the
    # arbiter a port no cluster drives, and more than two leaves clusters with no
    # instance. So 2 is the only count either gate accepts, and it is named here
    # as well as by the schema enum.
    if fabric["clusters"] != 2:
        bundle.fail(
            "geometry",
            "fabric.clusters=%d but mosaic_core.sv instantiates exactly 2 clusters "
            "(u_c0 and u_c1); MOSAIC_CLUSTERS sizes the redirect arbiter's per-cluster "
            "ports and the lease allocator's bookkeeping, not the cluster hardware, so "
            "a fabric sized for %d clusters would be scheduled onto the 2 the core "
            "builds" % (fabric["clusters"], fabric["clusters"]),
        )
    if fabric["alu_per_cluster"] < 1 and fabric["mul_div_units"] < 1:
        bundle.fail(
            "geometry",
            "fabric.alu_per_cluster=%d and fabric.mul_div_units=%d are both zero; a fabric "
            "with no integer execution unit can never issue or complete a uop"
            % (fabric["alu_per_cluster"], fabric["mul_div_units"]),
        )
    # The per-cluster ALU count and the shared MUL/DIV count are configuration
    # keys, but neither names hardware the machine can add: mosaic_cluster.sv
    # instantiates exactly one mosaic_alu (u_alu) behind a single grant port, and
    # mosaic_core.sv exactly one mosaic_muldiv (u_muldiv) with one latched result
    # identity. MOSAIC_ALU_PER_CLUSTER and MOSAIC_MULDIV_UNITS reach the RTL only
    # as mosaic_lease_alloc's pool sizes and mosaic_result_fifo's producer counts.
    # A count above 1 would size that bookkeeping for execution units the fabric
    # does not instantiate, so 1 is the only count either gate accepts for each.
    if fabric["alu_per_cluster"] > 1:
        bundle.fail(
            "geometry",
            "fabric.alu_per_cluster=%d exceeds the 1 integer ALU mosaic_cluster.sv "
            "instantiates per cluster (u_alu); MOSAIC_ALU_PER_CLUSTER sizes the lease "
            "allocator's ALU bookkeeping and the result FIFO's producer count, so a "
            "count of %d would size those for ALUs the cluster does not instantiate and "
            "has no second issue port to feed"
            % (fabric["alu_per_cluster"], fabric["alu_per_cluster"]),
        )
    if fabric["mul_div_units"] > 1:
        bundle.fail(
            "geometry",
            "fabric.mul_div_units=%d exceeds the 1 shared MUL/DIV unit mosaic_core.sv "
            "instantiates (u_muldiv); MOSAIC_MULDIV_UNITS sizes the lease allocator's "
            "request ports and the result FIFO's producer count, but the unit has one "
            "request port and one latched result identity, so a second unit has no "
            "request source and no result path" % fabric["mul_div_units"],
        )

    if geometry.get("caches"):
        caches = geometry["caches"]
        line_bytes = caches["line_bytes"]
        if line_bytes < 8:
            bundle.fail(
                "geometry",
                "caches.line_bytes=%d is smaller than 8, the narrowest RISC-V access width "
                "a line must hold" % line_bytes,
            )
        if not power_of_two(line_bytes):
            bundle.fail(
                "geometry",
                "caches.line_bytes=%d is not a power of two; set indexing and refill beating "
                "would need a divide or an explicit mask" % line_bytes,
            )
        if caches["l1i_ways"] > caches["l1i_sets"]:
            bundle.fail(
                "geometry",
                "caches.l1i_ways=%d exceeds caches.l1i_sets=%d; more ways than sets leaves "
                "part of the tag array unreachable by any index"
                % (caches["l1i_ways"], caches["l1i_sets"]),
            )
        if caches["l1d_ways"] > caches["l1d_sets"]:
            bundle.fail(
                "geometry",
                "caches.l1d_ways=%d exceeds caches.l1d_sets=%d; more ways than sets leaves "
                "part of the tag array unreachable by any index"
                % (caches["l1d_ways"], caches["l1d_sets"]),
            )

    # S-3/S-4. FP and vector unit counts are configuration keys and the RTL now
    # consumes them: mosaic_core.sv instantiates exactly one FP unit and one
    # vector engine and refuses any other value at elaboration. So 1 is the only
    # count either gate accepts, and both directions are named here as well as by
    # the schema's enum, so the two gates agree.
    #
    # Zero is a machine that cannot execute what an F/D build advertises -- and
    # the FP unit is instantiated in *every* build, advertised or not, so the
    # zero case is impossible in every profile. More than one names execution
    # resources the fabric has no second route or port for: every OP-FP macro
    # reaches the shared unit through cluster 0's single issue-queue grant port
    # and the one FP completion shares writeback port 2 with the MUL/DIV unit; the
    # vector engine resolves the one macro at the ROB head over one descriptor,
    # one integer lane, one packetizer and a register file with a single read slot
    # and a single write port.
    claimed_ext = bundle.profile["isa_target"]["extensions"]
    fp_units = fabric.get("fp_units", 1)
    if fp_units < 1:
        bundle.fail(
            "geometry",
            "fabric.fp_units=%d but mosaic_core.sv instantiates one FP unit in every "
            "build%s; the FP capability and the unit count must agree, or the build "
            "describes a machine that cannot execute what it advertises"
            % (fp_units,
               " and the profile advertises %s" % ("F" if "F" in claimed_ext else "D")
               if ("F" in claimed_ext or "D" in claimed_ext) else ""),
        )
    if fp_units > 1:
        bundle.fail(
            "geometry",
            "fabric.fp_units=%d exceeds the 1 FP unit mosaic_core.sv implements; every "
            "OP-FP macro reaches the shared unit through cluster 0's single issue-queue "
            "grant port and the one FP completion shares writeback port 2 with the "
            "MUL/DIV unit, so a second unit would have no route in and no port out"
            % fp_units,
        )

    vec_units = fabric.get("vec_units", 1)
    if vec_units > 1:
        bundle.fail(
            "geometry",
            "fabric.vec_units=%d exceeds the 1 vector engine mosaic_core.sv implements; "
            "the engine resolves the one macro at the ROB head over one descriptor, one "
            "integer lane, one packetizer and a vector register file with a single read "
            "slot and a single write port, so a second engine could not be fed" % vec_units,
        )

    if "V" in bundle.profile["isa_target"]["extensions"]:
        vector = geometry.get("vector")
        if vector is None:
            bundle.fail("geometry", "profile claims V but the geometry has no vector block")
        else:
            isa = bundle.profile["isa_target"]
            if vec_units < 1:
                bundle.fail(
                    "geometry",
                    "fabric.vec_units=%d with V advertised; the generated constant would "
                    "describe a machine with no vector execution at all"
                    % vec_units,
                )
            if vector["vlen"] != isa["vlen"]:
                bundle.fail(
                    "geometry",
                    "vector.vlen=%d disagrees with the profile's isa_target.vlen=%s"
                    % (vector["vlen"], isa["vlen"]),
                )
            if vector["elen"] != isa["elen"]:
                bundle.fail(
                    "geometry",
                    "vector.elen=%d disagrees with the profile's isa_target.elen=%s"
                    % (vector["elen"], isa["elen"]),
                )
            # A vector register group is LMUL*VLEN bits wide. The VRF as a whole is
            # vrf_banks * vrf_bank_bytes * 8 bits, which is the total architectural
            # state; the group is the widest window any one instruction can name.
            group_capacity_bits = vector["vrf_banks"] * vector["vrf_bank_bytes"] * 8
            widest_group_bits = vector["vlen"] * vector["lane_groups_large"]
            if group_capacity_bits < widest_group_bits:
                bundle.fail(
                    "geometry",
                    "vector register file holds %d bits but the widest register group "
                    "(LMUL=%d over VLEN=%d) needs %d bits"
                    % (group_capacity_bits, vector["lane_groups_large"], vector["vlen"],
                       widest_group_bits),
                )
            expected_groups = (vector["vrf_banks"] * vector["vrf_bank_bytes"] * 8) // vector["vlen"]
            if expected_groups < vector["lane_groups_large"]:
                bundle.fail(
                    "geometry",
                    "vector register file provides LMUL up to %d but the largest lane "
                    "quota claims %d" % (expected_groups, vector["lane_groups_large"]),
                )
            if not (
                vector["lane_groups_small"] <= vector["lane_groups_medium"]
                <= vector["lane_groups_large"]
            ):
                bundle.fail(
                    "geometry",
                    "lane group quotas must be ordered small <= medium <= large, got %d/%d/%d"
                    % (
                        vector["lane_groups_small"],
                        vector["lane_groups_medium"],
                        vector["lane_groups_large"],
                    ),
                )
    elif geometry.get("vector"):
        bundle.fail("geometry", "geometry declares vector resources but the profile does not claim V")

    if geometry.get("caches"):
        if not bundle.memory:
            return
        cacheable = [r for r in bundle.memory["regions"] if r["cacheable"]]
        if not cacheable:
            bundle.fail(
                "geometry",
                "profile declares caches but its memory map has no cacheable region",
            )


# ---------------------------------------------------------------------------
# cross references
# ---------------------------------------------------------------------------


def _check_cross_references(bundle: Bundle) -> None:
    if not bundle.profile or bundle.memory is None:
        return
    regions = bundle.memory["regions"]
    reset_vector = bundle.profile["reset"]["reset_vector"]
    boot_bytes = bundle.profile["reset"]["boot_rom_bytes"]

    executable = [r for r in regions if r["executable"] and r["readable"]]
    if not any(r["base"] <= reset_vector < r["base"] + r["size"] for r in executable):
        bundle.fail(
            "profile reset",
            "reset vector 0x%x is not inside any readable+executable region" % reset_vector,
        )

    protocol = bundle.profile.get("test_protocol")
    if protocol:
        def region_of(address):
            for r in regions:
                if r["base"] <= address < r["base"] + r["size"]:
                    return r
            return None

        for key in ("tohost", "fromhost"):
            address = protocol[key]
            region = region_of(address)
            if region is None:
                bundle.fail("test protocol", "%s address 0x%x is not inside any mapped region"
                            % (key, address))
            elif address % 8 != 0:
                bundle.fail("test protocol", "%s address 0x%x is not 8-byte aligned" % (key, address))
            elif not region["writable"] or region.get("device"):
                # HTIF, and therefore Spike, can only poll a tohost that is real
                # memory; a device address cannot be used as one.
                bundle.fail(
                    "test protocol",
                    "%s address 0x%x is in region %r, which is %s; the test protocol must "
                    "be an ordinary writable memory word so an external reference model "
                    "can poll it" % (key, address, region["name"],
                                     "a device" if region.get("device") else "not writable"),
                )
        if abs(protocol["fromhost"] - protocol["tohost"]) < 8:
            bundle.fail("test protocol", "fromhost at 0x%x overlaps tohost at 0x%x"
                        % (protocol["fromhost"], protocol["tohost"]))
        signature = protocol["signature"]
        region = region_of(signature)
        if region is None:
            bundle.fail("test protocol", "signature address 0x%x is not inside any mapped region"
                        % signature)
        elif not region["writable"]:
            bundle.fail("test protocol", "signature address 0x%x is in region %r which is not "
                        "writable; the program could never record its result"
                        % (signature, region["name"]))
        span = protocol["signature_words"] * 8
        if region is not None and signature + span > region["base"] + region["size"]:
            bundle.fail("test protocol", "signature area of %d words at 0x%x runs past the end "
                        "of region %r" % (protocol["signature_words"], signature, region["name"]))

    roms = [r for r in regions if r["kind"] == "rom"]
    if not roms:
        bundle.fail("profile reset", "memory map declares no rom region to hold the boot vector")
    elif not any(r["size"] == boot_bytes for r in roms):
        bundle.fail(
            "profile reset",
            "reset.boot_rom_bytes=%d matches no rom region size (%s)"
            % (boot_bytes, ", ".join(str(r["size"]) for r in roms)),
        )


# ---------------------------------------------------------------------------
# derivation
# ---------------------------------------------------------------------------


def misa_value(claimed: List[str], xlen: int) -> int:
    """Compute the misa reset value for a set of claimed extensions."""
    value = {32: 1, 64: 2, 128: 3}[xlen] << MISA_MXL_SHIFT
    for name in claimed:
        if name in MISA_BITS:
            value |= 1 << MISA_BITS[name]
    return value


def _ladder_tokens(config_root: Optional[str] = None) -> Dict[str, str]:
    root = config_root or CONFIG_ROOT
    path = os.path.join(root, "capability_ladder.json")
    if not os.path.exists(path):
        return {}
    with open(path) as handle:
        ladder = json.load(handle)
    return {
        cap["name"]: cap["isa_string_token"]
        for cap in ladder.get("capabilities", [])
        if cap.get("isa_string_token")
    }


def isa_string(claimed: List[str], xlen: int, config_root: Optional[str] = None) -> str:
    """Build the compiler/reference/DUT ISA string from one capability list.

    Single-letter extensions come first in sorted order, then multi-letter ones
    in sorted order, so `rv64imafdc_zicsr_zifencei`-style strings come out
    identical from the manifest generator, the Makefile and the test corpora.
    """
    tokens = _ladder_tokens(config_root)
    singles = []
    multis = []
    for name in claimed:
        token = tokens.get(name, name.lower())
        (singles if len(token) == 1 else multis).append(token)
    singles = sorted(set(singles))
    multis = sorted(set(multis))
    body = "".join(singles) + ("_" + "_".join(multis) if multis else "")
    return "rv%d%s" % (xlen, body)


def advertised_capabilities(bundle: Bundle) -> Tuple[List[str], List[str]]:
    """Split claimed capabilities into (advertised, not-yet-implemented).

    Advertising is gated on `config/status/implementation_status.json`: a
    capability is publishable in `misa` / compiler `-march` / reference
    capability only once **both** the implementation tasks and the verification
    tasks the ladder names for it have delivered.

    Both halves matter and they are not interchangeable: the implementation tasks
    say the feature exists, and the verification tasks are where its independent
    positive and negative cases live. Gating on implementation alone is how a
    capability gets published with no evidence that it behaves, which is the
    class of claim this project exists to refuse. A capability that names no
    verification task at all is likewise not advertisable -- that is a gap in the
    ladder to fix, not a licence to publish.
    """
    if not bundle.profile or not bundle.ladder:
        return [], []
    caps = _ladder_index(bundle)
    delivered = set()
    if bundle.status:
        delivered = set(bundle.status.get("delivered_tasks", []))

    advertised: List[str] = []
    pending: List[str] = []
    for name in bundle.profile["isa_target"]["extensions"]:
        cap = caps.get(name)
        impl_tasks = list(cap.get("impl_tasks", [])) if cap else []
        verify_tasks = list(cap.get("verify_tasks", [])) if cap else []
        if (impl_tasks and verify_tasks
                and all(task in delivered for task in impl_tasks)
                and all(task in delivered for task in verify_tasks)):
            advertised.append(name)
        else:
            pending.append(name)
    return advertised, pending


def ialign(bundle: Bundle) -> int:
    """The instruction-address alignment the profile's claimed extensions imply.

    IALIGN is a property of the profile, not of one CSR: an implementation that
    supports the C extension executes 16-bit instructions and has IALIGN=16, and
    one that does not has IALIGN=32 (RISC-V Unprivileged ISA, "Instruction
    Length"; Priv v1.12 mepc/sepc: the two low bits are read-only zero "on
    implementations that support only IALIGN=32"). This is the one place the
    choice is made, and it is derived from the claimed extension list rather than
    held in a second flag that can drift from the capability ladder -- a drift
    that produced EX-034. tools/gen_manifest.py widens the generated write masks
    of the PC-valued CSRs from it, and tools/check_profile.py's table check
    rejects a profile that claims C while its table freezes the alignment bits.
    """
    extensions = bundle.profile["isa_target"]["extensions"] if bundle.profile else []
    return 16 if "C" in extensions else 32