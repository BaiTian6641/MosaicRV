#!/usr/bin/env python3
"""Host-side MosaicRV vs Sail difftest driver (SailDutReferenceAdapter).

End to end, one command (the vector FP-slide case, reusing the parent's
cached capture build):

    python3 tools/run_sail_difftest.py --profile p3 \
        --elf build/vector_fp_slide_reference.elf \
        --case-id nemu.vector_fp_slide \
        --out-dir results/reference/sail_vector_fp_slide

Phases:
  1. bind the Sail reference identity: the pinned Mac-arm64 release binary
     (sha256 848d8013..., ``--version`` 0.14.1, source commit
     e4b243f4eb5d1ed05bbbc030ad338c2a32c45d72). An explicit --sail-bin is
     accepted only when it IS the pinned binary; there is no model fallback;
  2. validate the config override (config/capability/sail_trace.json):
     VLEN exp 7 == the profile's declared vlen 128 == the generated
     MOSAIC_VEC_VLEN, the declared arithmetic/scalar-move restart choice
     (both refusal paths disabled), CLINT supported (Zicntr requires a time
     source), instructions_per_tick 2**31-1 (time stays frozen across the
     bound), interrupt generator disabled (interrupt-free environment);
  3. build + run the DUT capture case through tools/run_nemu_difftest.py's
     own machinery (same tb_core_nemu capture driver, same run_unit build
     conventions, same build-stamp reuse rule) and read its event stream;
  4. derive the stop protocol from the DUT's own defined termination: the
     trailing park suffix (>= 4 stable self-loop events at one pc) names the
     stop pc; the model is run with --stop-at-pc <stop pc> and an
     --inst-limit sanity bound. An instruction-bound exit, a trap loop or a
     nonzero exit is never PASS;
  5. parse the trace with the tools/mosaic/sail_trace.py grammar and compare
     against the DUT capture with tools/mosaic/sail_decode.py classification:
     per-instruction pc/insn-bits/next-pc, defined scalar GPR/FPR
     destinations (f0 real, x0 discard, write-validity from the decoded
     class -- never from the value changing), explicit CSR effects under the
     declared per-field mstatus WARL/reset policy and the core event
     schema's post-state csr_value, actual scalar and vector store byte
     effects per macro instruction, the full final RAM windows (from the
     model's own --dump-memory image), tohost, and end-state fcsr/flags
     where observable;
  6. write run.json (fail-closed, named reasons) with the complete
     provenance and the explicit refused/not-compared boundaries. The NEMU
     lane's records are never touched: its failures stay there, this lane
     records its own.

Verdicts are fail-closed by named reason; a PASS here means the DUT and the
independently executed Sail model agreed on every compared effect of this
ELF under the declared capability intersection -- it is NOT full-profile
closure (see LIMITS).

This tool never writes corpus, golden, registry or status files.
"""
from __future__ import annotations

import argparse
import base64
import glob
import hashlib
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE)

import run_nemu_difftest as nemu  # noqa: E402  (parent lane, reused verbatim)
from mosaic import sail_decode  # noqa: E402
from mosaic import sail_trace  # noqa: E402

# ---------------------------------------------------------------------------
# Pinned Sail reference identity
# ---------------------------------------------------------------------------
SAIL_RELEASE = "0.14.1"
SAIL_SOURCE_COMMIT = "e4b243f4eb5d1ed05bbbc030ad338c2a32c45d72"
SAIL_BIN_SHA256 = "848d80137e24642ce41926eed1e35168596c4b76c4fb40cb00357ec758ec0b1e"
SAIL_BIN_DEFAULT = os.path.join(
    os.path.expanduser("~"), "mosaic-ref", "sail-riscv-0.14.1", "bin",
    "sail_riscv_sim")
SAIL_LICENCE = "Other (see upstream LICENCE)"
SAIL_CONFIG_OVERRIDE_DEFAULT = os.path.join(REPO, "config", "capability",
                                            "sail_trace.json")
TRACE_FLAGS = ["--trace-instr", "--trace-gpr", "--trace-fpr", "--trace-csr",
               "--trace-mem"]
DUMP_PREFIX = "sail_mem"
DUMP_FILE_RE = re.compile(r"^sail_mem\.0x([0-9a-fA-F]+)\.bin$")

# The declared restart choice (V1.0 §30.1.3.7: an arithmetic restart refusal
# would be legal, but this core produces the restarted elements, so the model
# must not refuse). Bound verbatim against the override file.
DECLARED_ZERO_REQUIRED = {"arith": False, "scalar_move": False}
DECLARED_INSTRUCTIONS_PER_TICK = 2147483647  # time CSR frozen over the run

# Declared model-side reset mstatus for the pinned default RV64 config:
# SXL=10 / UXL=10 (the model hardwires the 64-bit encodings) and all other
# bits zero. The DUT-side reset (MPP=M) comes from the profile's csr file.
REF_MSTATUS_RESET = 0x0000000A00000000

# Per-field mstatus policy. Writable reset-divergent fields may differ only
# before an instruction targets them, even when that write leaves Sail's value
# unchanged. Written fields stay bound on subsequent CSR observations.
#   sxl/uxl: Sail hardwires RV64; the DUT profile declares these fields
#     unmodifiable. Their declared reset values may remain different.
#   mpp/vs: platform reset divergence, never an explicit write-result exemption.
MSTATUS_DIVERGENT_FIELDS = {"sxl": (34, 35), "uxl": (32, 33),
                            "mpp": (11, 12), "vs": (9, 10)}
MSTATUS_FIELD_BITS = {
    "sd": (63, 63), "mbe": (37, 37), "sbe": (36, 36), "sxl": (35, 34),
    "uxl": (33, 32), "tsr": (22, 22), "tw": (21, 21), "tvm": (20, 20),
    "mxr": (19, 19), "sum": (18, 18), "mprv": (17, 17), "xs": (16, 15),
    "fs": (14, 13), "mpp": (12, 11), "vs": (10, 9), "spp": (8, 8),
    "mpie": (7, 7), "ube": (6, 6), "spie": (5, 5), "mie": (3, 3),
    "sie": (1, 1),
}

CSR_NAMES = {0x300: "mstatus", 0x008: "vstart", 0xC20: "vl", 0xC21: "vtype",
             0x001: "fflags", 0x002: "frm", 0x003: "fcsr", 0x344: "mip",
             0x341: "mepc", 0x342: "mcause", 0x343: "mtval", 0x305: "mtvec",
             0x340: "mscratch"}

VECTOR_CSR_ADDRS = {0x008, 0xC20, 0xC21}
FP_FLAG_CSR_ADDRS = {0x001, 0x002, 0x003}
PARK_MIN_EVENTS = 4  # same stable-park rule as the NEMU lane


def sha256_bytes(blob):
    return hashlib.sha256(blob).hexdigest()


def field_of_bit(bit):
    for name, (hi, lo) in MSTATUS_FIELD_BITS.items():
        if lo <= bit <= hi:
            return name
    return None


# ---------------------------------------------------------------------------
# Reference binding
# ---------------------------------------------------------------------------
def bind_sail_reference(sail_bin):
    """Accept only the pinned binary: file hash first, then the model's own
    --version output. Any explicit --sail-bin must BE the pinned build."""
    if not os.path.exists(sail_bin):
        raise nemu.Blocked("SAIL_BIN_MISSING", sail_bin)
    digest = nemu.sha256_file(sail_bin)
    if digest != SAIL_BIN_SHA256:
        raise nemu.Blocked(
            "SAIL_BIN_MISMATCH",
            "%s sha256 %s, pinned %s; a substituted reference is never "
            "executed" % (sail_bin, digest, SAIL_BIN_SHA256))
    try:
        proc = subprocess.run([sail_bin, "--version"], stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=60)
    except subprocess.TimeoutExpired:
        raise nemu.Blocked("SAIL_BIN_MISMATCH", "--version timed out")
    version = proc.stdout.decode("utf-8", "replace").strip()
    if proc.returncode != 0 or version != SAIL_RELEASE:
        raise nemu.Blocked(
            "SAIL_BIN_MISMATCH",
            "--version reported %r (rc=%d), pinned %r"
            % (version, proc.returncode, SAIL_RELEASE))
    return {"source": "sail_native", "release": SAIL_RELEASE,
            "commit": SAIL_SOURCE_COMMIT, "licence": SAIL_LICENCE,
            "binary": sail_bin, "build_sha256": digest,
            "reported_version": version}


def bind_sail_config(path, profile_config, memory_map):
    """The override file declares the capability intersection this lane
    compares under. Its required facts are bound to named constants and to
    the profile; anything else in the file is recorded, not trusted."""
    if not os.path.exists(path):
        raise nemu.Blocked("SAIL_CONFIG_MISSING", path)
    with open(path) as handle:
        blob = handle.read()
    try:
        config = json.loads(blob)
    except json.JSONDecodeError as exc:
        raise nemu.Blocked("SAIL_CONFIG_MALFORMED", "%s: %s" % (path, exc))
    extensions = config.get("extensions", {})
    v_ext = extensions.get("V", {})
    vlen_exp = v_ext.get("vlen_exp")
    declared_vlen = profile_config["isa_target"]["vlen"]
    if vlen_exp != 7 or (declared_vlen is not None and declared_vlen != 128):
        raise nemu.Blocked(
            "SAIL_CONFIG_MISMATCH",
            "override vlen_exp %r vs profile vlen %r" % (vlen_exp, declared_vlen))
    if v_ext.get("vstart", {}).get("zero_required") != DECLARED_ZERO_REQUIRED:
        raise nemu.Blocked(
            "SAIL_CONFIG_MISMATCH",
            "override vstart.zero_required %r vs declared restart choice %r"
            % (v_ext.get("vstart", {}).get("zero_required"),
               DECLARED_ZERO_REQUIRED))
    platform = config.get("platform", {})
    if platform.get("clint", {}).get("supported") is not True:
        raise nemu.Blocked(
            "SAIL_CONFIG_MISMATCH",
            "override platform.clint.supported must be true (Zicntr requires "
            "a time source)")
    if platform.get("instructions_per_tick") != DECLARED_INSTRUCTIONS_PER_TICK:
        raise nemu.Blocked(
            "SAIL_CONFIG_MISMATCH",
            "override instructions_per_tick %r vs declared %d"
            % (platform.get("instructions_per_tick"),
               DECLARED_INSTRUCTIONS_PER_TICK))
    if platform.get("simple_interrupt_generator", {}).get("supported") is not False:
        raise nemu.Blocked(
            "SAIL_CONFIG_MISMATCH",
            "override simple_interrupt_generator must be disabled (the "
            "compared environment is interrupt-free)")
    declared_elen = profile_config["isa_target"]["elen"]
    if (declared_elen is not None and declared_elen != 64) \
            or v_ext.get("elen_exp") != 6:
        raise nemu.Blocked(
            "SAIL_CONFIG_MISMATCH",
            "profile elen %r; vector comparisons require declared ELEN64"
            % declared_elen)
    # Dump only the actual declared RAM, not Sail's multi-gigabyte default.
    main_regions = [region for region in config.get("memory", {}).get("regions", [])
                    if region.get("attributes", {}).get("mem_type") == "MainMemory"]
    declared_ram = [region for region in memory_map["regions"] if region["kind"] == "ram"]
    try:
        model_ranges = sorted((int(region["base"]["value"], 0),
                               int(region["size"]["value"], 0)) for region in main_regions)
    except (KeyError, ValueError, TypeError):
        raise nemu.Blocked("SAIL_CONFIG_MISMATCH", "invalid bounded main-memory declaration")
    declared_ranges = sorted((int(region["base"]), int(region["size"]))
                             for region in declared_ram)
    if model_ranges != declared_ranges:
        raise nemu.Blocked("SAIL_CONFIG_MISMATCH",
                           "Sail main-memory ranges must exactly match declared DUT RAM")
    return {"path": os.path.relpath(path, REPO), "sha256": sha256_bytes(blob.encode()),
            "vlen": 128, "elen": 64,
            "dut_vlen": declared_vlen, "dut_elen": declared_elen,
            "vector_scope": "declared" if declared_vlen is not None else "unclaimed",
            "restart_choice": dict(DECLARED_ZERO_REQUIRED),
            "instructions_per_tick": DECLARED_INSTRUCTIONS_PER_TICK,
            "interrupt_generator": "disabled"}


def bind_generated_geometry(profile, config_binding):
    """Cross-check the override's VLEN against the generated RTL package the
    DUT was configured from, so the two sides cannot run different vector
    geometries while both claiming VLEN 128."""
    pkg_path = os.path.join(REPO, "build", profile, "rtl", "mosaic_cfg_pkg.svh")
    if not os.path.exists(pkg_path):
        raise nemu.Blocked("GENERATED_CONFIG_MISSING", pkg_path)
    with open(pkg_path) as handle:
        text = handle.read()
    match = re.search(r"MOSAIC_VEC_VLEN\s*=\s*(\d+)", text)
    if match is None:
        raise nemu.Blocked("GEOMETRY_UNBOUND",
                           "%s declares no MOSAIC_VEC_VLEN" % pkg_path)
    generated_vlen = int(match.group(1))
    if config_binding["dut_vlen"] is None:
        return {"generated_vlen": generated_vlen,
                "generated_pkg": os.path.relpath(pkg_path, REPO),
                "comparison_scope": "scalar; no architectural vector geometry claimed"}
    if generated_vlen != config_binding["vlen"]:
        raise nemu.Blocked(
            "GEOMETRY_MISMATCH",
            "generated MOSAIC_VEC_VLEN %d vs profile/override vlen %d"
            % (generated_vlen, config_binding["vlen"]))
    return {"generated_vlen": generated_vlen,
            "generated_pkg": os.path.relpath(pkg_path, REPO)}


# ---------------------------------------------------------------------------
# Stop protocol from the DUT's own defined termination
# ---------------------------------------------------------------------------
def split_park(events, max_events):
    """Split the capture into program events + the trailing park suffix and
    derive the stop pc. The park is the DUT's own observed termination
    mechanics: >= PARK_MIN_EVENTS stable self-loop events at one pc. The
    reference is then stopped at that pc by --stop-at-pc, and its final
    next-pc is the stop pc by the model's own construction -- never an
    arbitrary truncation."""
    if len(events) > max_events:
        raise nemu.Blocked(
            "TRACE_TRUNCATED",
            "capture has %d events, comparison bound is %d; raise "
            "--max-events instead of comparing a prefix" % (len(events), max_events))
    if not events:
        raise nemu.Blocked("PARK_NOT_OBSERVED", "capture has no events")
    stop_pc = events[-1].get("pc_after")
    if stop_pc in (None, "", "0x0", 0):
        raise nemu.Blocked(
            "PC_AFTER_UNOBSERVED",
            "last captured event carries no observed next pc; refusing "
            "instead of comparing an unchecked final transition")
    stop_pc = int(stop_pc, 16) if isinstance(stop_pc, str) else int(stop_pc)
    park_len = 0
    for event in reversed(events):
        if event["pc"] != stop_pc:
            break
        park_len += 1
    if park_len < PARK_MIN_EVENTS:
        raise nemu.Blocked(
            "PARK_NOT_OBSERVED",
            "only %d trailing events at pc %#x; a stable park of >= %d "
            "events is required to define the stop"
            % (park_len, stop_pc, PARK_MIN_EVENTS))
    program = events[:-park_len]
    if not program:
        raise nemu.Blocked("PARK_NOT_OBSERVED", "capture is all park loop")
    for event in events[-park_len:]:
        pc_after = event["pc_after"]
        if pc_after != stop_pc:
            raise nemu.Blocked(
                "PARK_MALFORMED",
                "park event at pc %#x continues to %#x" % (stop_pc, pc_after))
    for event in program:
        if event["pc"] == stop_pc:
            raise nemu.Blocked(
                "STOP_PC_NOT_EXCLUSIVE",
                "program event at %#x executes the stop pc itself; "
                "--stop-at-pc cannot isolate termination" % stop_pc)
    if any(event["is_trap"] for event in program):
        raise nemu.Blocked(
            "TRAP_OUT_OF_SCOPE",
            "the capture contains trap events; traps are an explicit "
            "not-compared boundary for this lane")
    return program, events[-park_len:], stop_pc


# ---------------------------------------------------------------------------
# Sail execution
# ---------------------------------------------------------------------------
def run_sail(sail, config_binding, elf_path, stop_pc, inst_limit,
             trace_path, dump_dir, timeout):
    os.makedirs(dump_dir, exist_ok=True)
    dump_prefix = os.path.join(dump_dir, DUMP_PREFIX)
    cmd = [sail["binary"], "--config-override",
           os.path.join(REPO, config_binding["path"]),
           "--stop-at-pc", "0x%08x" % stop_pc,
           "--inst-limit", str(inst_limit)]
    cmd += TRACE_FLAGS
    cmd += ["--dump-memory", dump_prefix, "--trace-output", trace_path, elf_path]
    try:
        proc = subprocess.run(cmd, cwd=REPO, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise nemu.Blocked(
            "REF_TIMEOUT",
            "the Sail run exceeded its wall-clock bound; the model did not "
            "reach the declared stop")
    stdout = proc.stdout.decode("utf-8", "replace")
    if "possible trap loop detected" in stdout:
        raise nemu.Blocked(
            "SAIL_TRAP_LOOP",
            "the model's trap-loop detector fired: %s" % stdout[-400:])
    if "FAILURE" in stdout:
        raise nemu.Blocked(
            "SAIL_FAILURE_EXIT",
            "the model reported failure: %s" % stdout[-400:])
    if proc.returncode != 0:
        raise nemu.Blocked(
            "SAIL_EXIT_NONZERO",
            "rc=%d stdout_tail=%r stderr_tail=%r"
            % (proc.returncode, stdout[-400:],
               proc.stderr.decode("utf-8", "replace")[-400:]))
    if not os.path.exists(trace_path):
        raise nemu.Blocked("SAIL_TRACE_MISSING", trace_path)
    with open(trace_path) as handle:
        trace_text = handle.read()
    dumps = []
    for path in sorted(glob.glob(os.path.join(dump_dir, DUMP_PREFIX + ".0x*.bin"))):
        name = os.path.basename(path)
        match = DUMP_FILE_RE.match(name)
        if match is None:
            raise nemu.Blocked("SAIL_MEMORY_DUMP_UNPARSEABLE", name)
        dumps.append({"path": path, "base": int(match.group(1), 16),
                      "size": os.path.getsize(path),
                      "sha256": nemu.sha256_file(path)})
    if not dumps:
        raise nemu.Blocked(
            "SAIL_MEMORY_DUMP_MISSING",
            "--dump-memory produced no region file under %s" % dump_dir)
    return {"command": cmd, "observed_exit": proc.returncode,
            "stdout_tail": stdout[-400:], "trace_text": trace_text,
            "trace_path": trace_path,
            "trace_sha256": hashlib.sha256(
                trace_text.encode("utf-8")).hexdigest(),
            "dumps": dumps}


def dump_slice(dumps, addr, size):
    for region in dumps:
        if region["base"] <= addr and addr + size <= region["base"] + region["size"]:
            with open(region["path"], "rb") as handle:
                handle.seek(addr - region["base"])
                return handle.read(size)
    raise nemu.Blocked(
        "SAIL_MEMORY_WINDOW_UNBOUND",
        "requested window %#x..%#x is inside no Sail main-memory region"
        % (addr, addr + size))


# ---------------------------------------------------------------------------
# Comparison helpers
# ---------------------------------------------------------------------------
def byte_map_from_records(records, side, index):
    """Actual accepted byte effects of one instruction: {addr: byte}.
    An intra-instruction double write to the same byte is ambiguous and is
    refused -- grouping must never guess ordering inside a macro."""
    mapping = {}
    for record in records:
        for offset in range(record["width"]):
            addr = record["addr"] + offset
            byte = (record["value"] >> (8 * offset)) & 0xFF
            if addr in mapping:
                raise nemu.Blocked(
                    "EFFECT_MAP_AMBIGUOUS",
                    "%s instruction %d writes byte %#x twice" % (side, index, addr))
            mapping[addr] = byte
    return mapping


def byte_map_from_dut_store(event):
    size = {0: 1, 1: 2, 2: 4, 3: 8}.get(event["store_size_code"])
    if size is None:
        raise nemu.Blocked(
            "DUT_STORE_SIZE_UNKNOWN",
            "store_size_code %d at event %d" % (event["store_size_code"], event["idx"]))
    return {event["store_addr"] + offset:
            (event["store_data"] >> (8 * offset)) & 0xFF
            for offset in range(size)}


def byte_map_from_dut_beats(beats):
    mapping = {}
    for beat in beats:
        for offset in range(8):
            if not (beat["mask"] >> offset) & 1:
                continue
            addr = beat["addr"] + offset
            byte = (beat["data"] >> (8 * offset)) & 0xFF
            if addr in mapping and mapping[addr] != byte:
                raise nemu.Blocked(
                    "EFFECT_MAP_AMBIGUOUS",
                    "dut vector beat writes byte %#x inconsistently" % addr)
            mapping[addr] = byte
    return mapping


def first_map_mismatch(dut_map, ref_map):
    for addr in sorted(set(dut_map) | set(ref_map)):
        dut_byte = dut_map.get(addr)
        ref_byte = ref_map.get(addr)
        if dut_byte != ref_byte:
            return {"addr": addr,
                    "dut_byte": None if dut_byte is None else dut_byte,
                    "ref_byte": None if ref_byte is None else ref_byte}
    return None


def mstatus_field(hi, lo, value):
    return (value >> lo) & ((1 << (hi - lo + 1)) - 1)


def compare_mstatus_post(dut_post, ref_post, written_mask, dut_reset, ref_reset):
    """Compare targeted writable bits exactly, not merely changed bits."""
    for bit in range(64):
        dut_bit = (dut_post >> bit) & 1
        ref_bit = (ref_post >> bit) & 1
        if dut_bit == ref_bit:
            continue
        if (written_mask >> bit) & 1:
            return "bit %d targeted by a write but the sides disagree" % bit
        name = field_of_bit(bit)
        if name in MSTATUS_DIVERGENT_FIELDS:
            lo = MSTATUS_FIELD_BITS[name][1]
            hi = MSTATUS_FIELD_BITS[name][0]
            if (mstatus_field(hi, lo, dut_post) == mstatus_field(hi, lo, dut_reset)
                    and mstatus_field(hi, lo, ref_post) == mstatus_field(hi, lo, ref_reset)):
                continue
        return ("bit %d (%s) differs outside the declared WARL/reset policy"
                % (bit, name or "wpri"))


class Boundary:
    """Explicit not-compared / reference-declared boundaries. Nothing is
    skipped silently: every record class here is counted and reported."""

    def __init__(self):
        self.counts = {}
        self.examples = {}

    def add(self, name, detail):
        self.counts[name] = self.counts.get(name, 0) + 1
        self.examples.setdefault(name, detail)

    def report(self):
        return [{"boundary": name, "records": count,
                 "first": self.examples.get(name)}
                for name, count in sorted(self.counts.items())]


class FlagModel:
    """End-state fcsr/flags, anchored on observations the trace actually
    carries: CSR reads of fflags/fcsr and explicit writes to
    fflags/frm/fcsr. frm is only known if a record names it; with no FP
    status records at all the reference end state is the zero reset and a
    nonzero DUT fcsr is a refusal, never a silent pass."""

    def __init__(self):
        self.flags = None
        self.frm = None
        self.observed = False

    def apply_write(self, addr, value):
        if addr == 0x001:
            self.flags = value & 0x1F
        elif addr == 0x002:
            self.frm = value & 0x7
        elif addr == 0x003:
            self.frm = (value >> 5) & 0x7
            self.flags = value & 0x1F

    def apply_read(self, addr, value):
        self.observed = True
        if addr == 0x001:
            self.flags = value & 0x1F
        elif addr == 0x003:
            self.frm = (value >> 5) & 0x7
            self.flags = value & 0x1F

    def end_fcsr(self):
        if self.flags is None and self.frm is None:
            return None
        return ((self.frm or 0) << 5) | (self.flags or 0)


# ---------------------------------------------------------------------------
# Per-instruction comparison
# ---------------------------------------------------------------------------
def compare_instruction(index, event, instruction, state):
    """Compare one DUT retire event against one Sail instruction group.
    Appends named failures to state["failures"]; increments the boundary
    ledger."""
    failures = state["failures"]
    boundary = state["boundary"]
    flags = state["flags"]

    def fail(reason, detail, **extra):
        entry = {"reason": reason, "detail": detail, "event_index": index}
        entry.update(extra)
        failures.append(entry)

    try:
        decoded = sail_decode.decode(event["insn"])
    except sail_decode.UnsupportedInsn as exc:
        fail(exc.reason, "insn 0x%08x: %s" % (event["insn"], exc.detail))
        return False
    state["classes"][decoded["cls"]] = state["classes"].get(decoded["cls"], 0) + 1

    for record in instruction["effects"]:
        kind = record["kind"]
        if kind == "mem_r":
            boundary.add("reference_memory_reads",
                         "instruction %d read %#x" % (index, record["addr"]))
        elif kind == "csr_w":
            name = record["name"]
            if record["addr"] in CSR_NAMES and CSR_NAMES[record["addr"]] != name:
                fail("SAIL_CSR_NAME_MISMATCH",
                     "csr 0x%03x traced as %r" % (record["addr"], name))
        elif kind == "csr_r":
            name = record["name"]
            if record["addr"] in CSR_NAMES and CSR_NAMES[record["addr"]] != name:
                fail("SAIL_CSR_NAME_MISMATCH",
                     "csr 0x%03x traced as %r" % (record["addr"], name))

    csr_class = decoded["csr"]
    csr_writes = [r for r in instruction["effects"] if r["kind"] == "csr_w"]
    csr_reads = [r for r in instruction["effects"] if r["kind"] == "csr_r"]

    # --- explicit CSR effects -------------------------------------------
    if event["csr_we"]:
        if not csr_class or not csr_class["write"]:
            fail("DUT_CSR_WRITE_UNDECLARED_BY_DECODE",
                 "event declares csr 0x%03x but 0x%08x decodes to %s"
                 % (event["csr_addr"], event["insn"], decoded["cls"]))
        else:
            if csr_class["addr"] != event["csr_addr"]:
                fail("CSR_EFFECT_MISMATCH",
                     "dut writes csr 0x%03x, decode names 0x%03x"
                     % (event["csr_addr"], csr_class["addr"]))
            matching = [r for r in csr_writes if r["addr"] == event["csr_addr"]]
            for record in csr_writes:
                if record["addr"] == event["csr_addr"]:
                    continue
                if record["addr"] == 0x300:
                    # The model re-prints an mstatus post-write under vector
                    # steps; a CHANGED value under a CSR instruction would be
                    # an mstatus side effect this instruction cannot have.
                    if record["value"] == state["ref_mstatus"]:
                        boundary.add("reference_mstatus_side_effects",
                                     "instruction %d idempotent mstatus "
                                     "reprint 0x%016x" % (index, record["value"]))
                        continue
                fail("REF_UNDECLARED_CSR_EFFECT",
                     "trace groups csr write 0x%03x under CSR instruction "
                     "0x%08x whose decoded csr is 0x%03x"
                     % (record["addr"], event["insn"], event["csr_addr"]))
            if len(matching) != 1:
                fail("REF_MISSING_DECLARED_EFFECT",
                     "dut declares one post-write of csr 0x%03x, trace groups %d"
                     % (event["csr_addr"], len(matching)))
            else:
                ref_post = matching[0]["value"]
                if event["csr_addr"] == 0x300:
                    if csr_class["op"] in ("csrrw", "csrrwi"):
                        targeted = state["mstatus_writable_mask"]
                    else:
                        source = (event["insn"] >> 15) & 31
                        value = source if csr_class["op"].endswith("i") \
                            else state["ref_gprs"][source]
                        if value is None:
                            fail("REF_CSR_SOURCE_UNOBSERVED",
                                 "mstatus bit operation reads unobserved x%d"
                                 % source)
                            return False
                        targeted = value & state["mstatus_writable_mask"]
                    state["mstatus_written_mask"] |= targeted
                    state["ref_mstatus"] = ref_post
                    problem = compare_mstatus_post(
                        event["csr_value"], ref_post,
                        state["mstatus_written_mask"],
                        state["dut_mstatus_reset"], REF_MSTATUS_RESET)
                    if problem:
                        fail("CSR_MSTATUS_FIELD_MISMATCH",
                             "%s (dut post 0x%016x, ref post 0x%016x)"
                             % (problem, event["csr_value"], ref_post))
                elif event["csr_value"] != ref_post:
                    fail("CSR_EFFECT_MISMATCH",
                         "csr 0x%03x post-state dut 0x%016x ref 0x%016x"
                         % (event["csr_addr"], event["csr_value"], ref_post))
                if event["csr_addr"] in FP_FLAG_CSR_ADDRS:
                    flags.apply_write(event["csr_addr"], event["csr_value"])
    else:
        if csr_class and csr_class["write"]:
            fail("REF_MISSING_DECLARED_EFFECT",
                 "%s decodes a csr write but the event declares none"
                 % decoded["cls"])
        for record in csr_writes:
            addr = record["addr"]
            if addr == 0x300:
                # FS/VS dirt (FP/vector steps) and idempotent reprints: the
                # DUT captures no per-instruction mstatus, so the effect is
                # a declared boundary -- but the reference's own mstatus
                # progression is kept for subsequent CSR observations.
                state["ref_mstatus"] = record["value"]
                boundary.add("reference_mstatus_side_effects",
                             "instruction %d mstatus post 0x%016x "
                             "(FS/VS dirt or reprint; no per-instruction DUT "
                             "observation)" % (index, record["value"]))
            elif addr in VECTOR_CSR_ADDRS:
                boundary.add("reference_vector_csr_writes",
                             "instruction %d %s <- 0x%x" % (index, record["name"],
                                                            record["value"]))
            elif addr in FP_FLAG_CSR_ADDRS:
                boundary.add("reference_fp_flag_csr_writes",
                             "instruction %d %s <- 0x%x" % (index, record["name"],
                                                            record["value"]))
                flags.apply_write(addr, record["value"])
            else:
                fail("REF_UNDECLARED_CSR_EFFECT",
                     "trace groups csr write 0x%03x under non-CSR instruction "
                     "0x%08x" % (addr, event["insn"]))
        if not (csr_class and csr_class["read"] and event["has_rd"]
                and event["rd"] != 0):
            for record in csr_reads:
                fail("REF_SPURIOUS_CSR_READ",
                     "trace groups csr read of 0x%03x under instruction "
                     "0x%08x with no architectural read"
                     % (record["addr"], event["insn"]))
    # vector geometry legality on the reference-declared vtype/vl effects
    _check_vector_csr_legality(index, csr_writes, state, fail)

    if csr_class:
        if csr_class["read"]:
            if event["has_rd"] and event["rd"] != 0:
                matching = [r for r in csr_reads if r["addr"] == csr_class["addr"]]
                if len(matching) != 1:
                    fail("REF_MISSING_DECLARED_EFFECT",
                         "csrr*-to-x%d expects one read of csr 0x%03x, trace "
                         "groups %d" % (event["rd"], csr_class["addr"],
                                        len(matching)))
                elif matching[0]["value"] != event["rd_value"]:
                    fail("CSR_READ_MISMATCH",
                         "csr 0x%03x read-return dut 0x%016x ref 0x%016x"
                         % (csr_class["addr"], event["rd_value"],
                            matching[0]["value"]))
            elif csr_reads:
                fail("REF_SPURIOUS_CSR_READ",
                     "trace groups csr reads under %s with rd=x0"
                     % decoded["cls"])
            if csr_class["addr"] in FP_FLAG_CSR_ADDRS and csr_reads:
                flags.apply_read(csr_class["addr"],
                                 csr_reads[0]["value"])
        else:
            if csr_reads:
                fail("REF_SPURIOUS_CSR_READ",
                     "trace groups csr reads under %s with rd=x0"
                     % decoded["cls"])

    # --- scalar destinations --------------------------------------------
    dest = decoded["dest"]
    gpr_records = [r for r in instruction["effects"] if r["kind"] == "gpr"]
    fpr_records = [r for r in instruction["effects"] if r["kind"] == "fpr"]
    if dest is None or dest[0] == "vrf":
        if gpr_records or fpr_records:
            fail("REF_SPURIOUS_WRITE",
                 "%s has no scalar destination; trace writes %s"
                 % (decoded["cls"],
                    ", ".join(("x%d" % r["reg"] for r in gpr_records)
                              + ("f%d" % r["reg"] for r in fpr_records))))
        if dest is not None and event["has_rd"]:
            fail("DUT_DEST_UNDECLARED_BY_DECODE",
                 "event claims x%d but %s keeps the result in the VRF"
                 % (event["rd"], decoded["cls"]))
    elif dest[0] == "gpr":
        rd = dest[1]
        if rd == 0:
            if event["has_rd"]:
                fail("DUT_DEST_UNDECLARED_BY_DECODE",
                     "event claims a write to x0 (discard) for %s"
                     % decoded["cls"])
            if gpr_records:
                fail("REF_SPURIOUS_WRITE",
                     "x0 discards; trace writes x%d" % gpr_records[0]["reg"])
        else:
            if not event["has_rd"] or event["rd"] != rd:
                fail("DUT_DEST_UNDECLARED_BY_DECODE",
                     "decode names x%d, event has_rd=%s rd=%d"
                     % (rd, event["has_rd"], event["rd"]))
            if len(gpr_records) != 1 or gpr_records[0]["reg"] != rd:
                fail("REF_MISSING_DECLARED_EFFECT",
                     "expect exactly one x%d write, trace groups %r"
                     % (rd, [r["reg"] for r in gpr_records]))
            elif gpr_records[0]["value"] != event["rd_value"]:
                fail("GPR_DEST_MISMATCH",
                     "x%d dut 0x%016x ref 0x%016x"
                     % (rd, event["rd_value"], gpr_records[0]["value"]))
        if fpr_records:
            fail("REF_SPURIOUS_WRITE",
                 "%s writes no FPR; trace writes f%d"
                 % (decoded["cls"], fpr_records[0]["reg"]))
    else:  # fpr: f0 is a real register, never discarded
        rd = dest[1]
        if not event["has_rd"] or event["rd"] != rd:
            fail("DUT_DEST_UNDECLARED_BY_DECODE",
                 "decode names f%d, event has_rd=%s rd=%d"
                 % (rd, event["has_rd"], event["rd"]))
        if len(fpr_records) != 1 or fpr_records[0]["reg"] != rd:
            fail("REF_MISSING_DECLARED_EFFECT",
                 "expect exactly one f%d write, trace groups %r"
                 % (rd, [r["reg"] for r in fpr_records]))
        elif fpr_records[0]["value"] != event["rd_value"]:
            fail("FPR_DEST_MISMATCH",
                 "f%d dut 0x%016x ref 0x%016x"
                 % (rd, event["rd_value"], fpr_records[0]["value"]))
        if gpr_records:
            fail("REF_SPURIOUS_WRITE",
                 "%s writes no GPR; trace writes x%d"
                 % (decoded["cls"], gpr_records[0]["reg"]))
    for record in gpr_records:
        state["ref_gprs"][record["reg"]] = record["value"]


    # --- store byte effects ---------------------------------------------
    mem_writes = [r for r in instruction["effects"] if r["kind"] == "mem_w"]
    ref_map = byte_map_from_records(mem_writes, "ref", index)
    beats = event.get("vector_store_beats")
    if beats:
        # Vector store retirement: the DUT names accepted bus beats, not
        # is_store; the macro's full byte effect must match the trace.
        if not decoded.get("vector_store"):
            fail("DUT_STORE_UNDECLARED_BY_DECODE",
                 "event carries vector beats but 0x%08x decodes to %s"
                 % (event["insn"], decoded["cls"]))
        else:
            mismatch = first_map_mismatch(byte_map_from_dut_beats(beats), ref_map)
            if mismatch:
                fail("VECTOR_STORE_MISMATCH",
                     "accepted byte effects differ: %s"
                     % json.dumps(mismatch, sort_keys=True))
    elif event["is_store"]:
        if decoded.get("vector_store") or not decoded["store"]:
            fail("DUT_STORE_UNDECLARED_BY_DECODE",
                 "event declares a scalar store but 0x%08x decodes to %s"
                 % (event["insn"], decoded["cls"]))
        else:
            mismatch = first_map_mismatch(byte_map_from_dut_store(event), ref_map)
            if mismatch:
                fail("STORE_EFFECT_MISMATCH",
                     "accepted byte effects differ: %s"
                     % json.dumps(mismatch, sort_keys=True))
    else:
        if decoded["store"] or decoded.get("vector_store"):
            fail("REF_MISSING_DECLARED_EFFECT",
                 "%s stores by decode but the event declares no store"
                 % decoded["cls"])
        if ref_map:
            fail("REF_SPURIOUS_STORE",
                 "trace groups %d store bytes under non-store instruction 0x%08x"
                 % (len(ref_map), event["insn"]))
    return True


def _check_vector_csr_legality(index, csr_writes, state, fail):
    """The DUT never captures per-instruction vtype/vl, so those reference
    effects are a declared boundary -- but they are still checked against
    the declared geometry: no vill, SEW within ELEN 64, integer LMUL only,
    and vl within VLMAX for VLEN 128. This is what makes a VLEN/SEW
    mismatch bite instead of hiding behind the boundary."""
    vtype = None
    vl = None
    for record in csr_writes:
        if record["addr"] == 0xC21:
            vtype = record["value"]
        elif record["addr"] == 0xC20:
            vl = record["value"]
    if vtype is None:
        return
    if (vtype >> 63) & 1 or (vtype >> 7) & 1:
        fail("REF_VILL_SET", "instruction %d sets vtype.vill" % index)
        return
    sew_code = (vtype >> 3) & 0x7
    lmul_code = vtype & 0x7
    if sew_code > 3:
        fail("REF_SEW_OUT_OF_ELEN",
             "instruction %d vsew code %d exceeds the declared ELEN 64"
             % (index, sew_code))
    if lmul_code > 3:
        fail("REF_FRACTIONAL_LMUL",
             "instruction %d uses fractional LMUL code %d, outside the "
             "intersection" % (index, lmul_code))
        return
    if vl is not None:
        vlmax = (state["vlen"] * (1 << lmul_code)) >> sew_code
        if vl > vlmax:
            fail("REF_VL_OUT_OF_VLMAX",
                 "instruction %d vl %d > VLMAX %d (VLEN %d, SEW %d, LMUL %d)"
                 % (index, vl, vlmax, state["vlen"], 8 << sew_code, 1 << lmul_code))


# ---------------------------------------------------------------------------
# Memory / tohost / fcsr
# ---------------------------------------------------------------------------
def requested_windows(elf, protocol):
    windows = []
    for seg in elf["segments"]:
        if seg["memsz"] > 0:
            windows.append({"addr": seg["vaddr"], "len": seg["memsz"]})
    windows.append({"addr": int(protocol["signature"]),
                    "len": int(protocol["signature_words"]) * 8})
    windows.append({"addr": int(protocol["tohost"]), "len": 16})
    return windows


def compare_reference_memory(elf, capture, dumps, protocol):
    requested = requested_windows(elf, protocol)
    ref_windows = []
    for window in requested:
        blob = dump_slice(dumps, window["addr"], window["len"])
        ref_windows.append({"addr": window["addr"],
                            "data_b64": base64.b64encode(blob).decode("ascii")})
    memory = nemu.compare_memory(capture.get("windows", []), ref_windows,
                                 requested)
    return memory, ref_windows


# ---------------------------------------------------------------------------
# Negative calibration entry points
# ---------------------------------------------------------------------------
def apply_calibration(what, events, capture):
    """Deterministically corrupt one captured fact so the parent can prove
    each comparison bites. Returns the record for run.json; the calibration
    targets the FIRST event that carries the field, so runs are stable.
    Guards are class predicates, never value truthiness (a defined
    destination may legitimately carry 0)."""
    def flip(field, mask, predicate):
        for event in events:
            if not predicate(event):
                continue
            event[field] ^= mask
            return {"event_index": event["idx"], "field": field,
                    "mask": "0x%x" % mask}
        raise nemu.Blocked("CALIBRATION_TARGET_MISSING",
                           "no event carries %s" % field)

    if what == "memory_byte":
        windows = sorted(capture.get("windows", []),
                         key=lambda w: int(w["addr"], 0))
        if not windows:
            raise nemu.Blocked("CALIBRATION_TARGET_MISSING", "no RAM windows")
        window = windows[0]
        blob = bytearray(base64.b64decode(window["data_b64"]))
        blob[0] ^= 0xFF
        window["data_b64"] = base64.b64encode(bytes(blob)).decode("ascii")
        return {"window_addr": window["addr"], "offset": 0, "mask": "0xff"}
    if what == "rd_value":
        return flip("rd_value", 1,
                    lambda e: e["has_rd"] and e["rd"] != 0)
    if what == "pc":
        return flip("pc", 0x10, lambda e: True)
    if what == "insn_bits":
        return flip("insn", 0x800, lambda e: True)
    if what == "pc_after":
        return flip("pc_after", 0x4, lambda e: True)
    if what == "csr_value":
        for event in events:
            if event["csr_we"]:
                mask = 0x8 if event["csr_addr"] == 0x300 else 0x1
                event["csr_value"] ^= mask
                return {"event_index": event["idx"], "field": "csr_value",
                        "mask": "0x%x" % mask}
        raise nemu.Blocked("CALIBRATION_TARGET_MISSING", "no CSR write event")
    if what == "mstatus_reset_retained":
        for event in events:
            funct3 = (event["insn"] >> 12) & 7
            if event["csr_we"] and event["csr_addr"] == 0x300 \
                    and funct3 in (1, 5) and event["csr_value"] & 0x1800 == 0:
                event["csr_value"] |= 0x1800
                return {"event_index": event["idx"], "field": "csr_value",
                        "mask": "0x1800",
                        "effect": "retain reset MPP=M after an explicit clear"}
        raise nemu.Blocked("CALIBRATION_TARGET_MISSING",
                           "no mstatus replacement write with MPP=U")
    if what == "store_data":
        return flip("store_data", 0xFF, lambda e: e["is_store"])
    raise nemu.Blocked("CALIBRATION_UNKNOWN", what)


CALIBRATION_EXPECTATION = {
    "memory_byte": "MEMORY_MISMATCH",
    "rd_value": "GPR_DEST_MISMATCH",
    "pc": "PC_MISMATCH",
    "insn_bits": "INSN_MISMATCH",
    "pc_after": "PC_TRANSITION_MISMATCH",
    "csr_value": "CSR_EFFECT_MISMATCH",
    "mstatus_reset_retained": "CSR_MSTATUS_FIELD_MISMATCH",
    "store_data": "STORE_EFFECT_MISMATCH",
}


# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------
SAIL_LIMITS = {
    "vector_state": "VRF contents, per-element vector register writes and "
                    "per-instruction vtype/vl/vstart effects are NOT compared "
                    "(the DUT captures none, --trace-vreg is off): they are "
                    "counted as reference-declared boundaries, and the "
                    "vtype/vl records are legality-checked against the "
                    "declared VLEN 128 / ELEN 64 geometry (no vill, SEW <= "
                    "ELEN, integer LMUL, vl <= VLMAX). Vector correctness is "
                    "compared at the accepted-byte level (vector store beats "
                    "vs traced stores) and by the strict final RAM windows.",
    "fp_state": "FPR destinations ARE compared by decoded architectural "
                "class; f0 is real, x0 discards, write-validity comes from "
                "the decode, never from the value changing. Per-instruction "
                "implicit fflags/frm changes are an explicit boundary; the "
                "END fcsr is compared through the trace's own fflags/fcsr "
                "read/write records.",
    "counters": "cycle/instret/time are unsynchronised; "
                "instructions_per_tick is pinned so time stays frozen, and a "
                "program that branches on counters is outside the "
                "intersection.",
    "csr_exclusions": "mip appears only as the model's platform-init record "
                      "before the first instruction (environment input) and "
                      "is counted, not compared. Identity/counters CSRs are "
                      "never compared.",
    "memory": "Scalar and vector stores are compared per macro instruction "
              "as accepted byte maps, and every requested architectural RAM "
              "window is compared byte-for-byte against the model's own "
              "--dump-memory image. Load DATA is not traced, so reference "
              "memory reads are counted as boundaries; wrong loaded values "
              "surface through downstream effects and the final windows.",
    "environment": "interrupt-free (interrupt generator disabled), mtime "
                   "frozen, M-mode only; a trace leaving M-mode is refused.",
    "fence_i": "FENCE.I is refused outright (EX-042).",
    "pc_transitions": "every instruction's next pc is the next header's pc; "
                      "the final transition is the declared stop protocol: "
                      "the model is run with --stop-at-pc at the DUT's own "
                      "observed park pc, so its last next-pc is the stop pc "
                      "by construction, and a trace that executed the stop "
                      "pc, hit the instruction bound, or exited nonzero is "
                      "never PASS.",
    "masked_vector": "v0.t-masked vector accesses are refused "
                     "(INSN_MASKED_VECTOR_UNDECLARED), not ignored.",
    "scope": "the scalar corpus and VLEN=128 ELEN=64 unit-stride vector "
             "programs under the pinned 0.14.1 model and declared restart "
             "policy; no full RVA23 profile, H, VM or masked-vector closure "
             "is claimed.",
}


def run(args):
    profile_config = nemu.load_profile(args.profile)
    memory_map = nemu.load_memory_map(args.profile)
    sail = bind_sail_reference(args.sail_bin)
    config_binding = bind_sail_config(args.sail_config_override, profile_config, memory_map)
    geometry = bind_generated_geometry(args.profile, config_binding)
    elf = nemu.parse_elf64(args.elf)

    reset_vector = int(profile_config["reset"]["reset_vector"])
    if elf["entry"] != reset_vector:
        raise nemu.Blocked("ENTRY_NOT_RESET_VECTOR",
                           "entry %#x, reset vector %#x"
                           % (elf["entry"], reset_vector))
    ram = next(r for r in memory_map["regions"] if r["kind"] == "ram")
    for seg in elf["segments"]:
        if not (int(ram["base"]) <= seg["vaddr"] and
                seg["vaddr"] + seg["memsz"] <= int(ram["base"]) + int(ram["size"])):
            raise nemu.Blocked("ELF_SEGMENT_OUT_OF_RAM",
                               "segment %#x..%#x outside RAM %s"
                               % (seg["vaddr"], seg["vaddr"] + seg["memsz"], ram["name"]))

    case_id = args.case_id
    inventory = nemu.load_case_inventory(case_id, nemu.CAPTURE_CASE)
    build = nemu.build_dut_case(args.profile, case_id, inventory)
    identity = nemu.design_identity(args.profile, inventory)
    if identity["design_build_id"] != build["design_build_id_at_build"]:
        raise nemu.Blocked(
            "DESIGN_DRIFT",
            "design identity changed between build and stamp: %s vs %s"
            % (identity["design_build_id"], build["design_build_id_at_build"]))

    out_dir = args.out_dir or os.path.join(
        REPO, "results", "reference", "%s.%s" % (case_id.replace(".", "_"),
                                                 os.path.splitext(
                                                     os.path.basename(args.elf))[0]))
    dut = nemu.run_dut(build["binary"], case_id, args.elf, out_dir,
                       args.max_cycles)
    capture = dut["capture"]
    term = nemu.term_of(capture)

    failures = []
    if not nemu.capture_self_check_ok(dut):
        failures.append({
            "reason": "DUT_CAPTURE_FAILED",
            "detail": "observed_exit=%d result=%s"
                      % (dut["observed_exit"],
                         json.dumps(dut.get("capture_result") or {})),
        })

    if capture.get("image") != os.path.relpath(args.elf, REPO):
        raise nemu.Blocked(
            "DUT_CAPTURE_IDENTITY_MISMATCH",
            "capture image %r vs requested %r"
            % (capture.get("image"), os.path.relpath(args.elf, REPO)))
    if int(capture.get("entry", "0x0"), 16) != elf["entry"] \
            or int(capture.get("reset_vector", "0x0"), 16) != reset_vector \
            or capture.get("profile") != args.profile \
            or capture.get("geometry", {}).get("xlen") != profile_config["xlen"]:
        raise nemu.Blocked(
            "DUT_CAPTURE_IDENTITY_MISMATCH",
            "capture entry/reset/profile/xlen do not match this run")
    if "fcsr_end_state" not in capture:
        raise nemu.Blocked("DUT_FCSR_UNOBSERVED", "capture has no end-state fcsr")

    run_record = {
        "schema_version": 1,
        "case": case_id,
        "profile": args.profile,
        "elf": os.path.relpath(args.elf, REPO),
        "elf_sha256": elf["sha256"],
        "provenance": {
            "schema_version": 1,
            "tool": "tools/run_sail_difftest.py",
            "design_build_id": identity["design_build_id"],
            "profile": args.profile,
            "case": case_id,
            "inventory_derived_from": inventory["derived_from"],
            "inventory_replaced": inventory["replaced"],
            "source_sha256": identity["source_sha256"],
            "design_build_id_at_build": build["design_build_id_at_build"],
            "test_binary_sha256": build["test_binary_sha256"],
            "build_command": build["build_command"],
            "observed_exit": dut["observed_exit"],
        },
        "reference": dict(
            sail,
            config=config_binding,
            geometry=dict(geometry, profile_vlen=config_binding["vlen"],
                          profile_elen=config_binding["elen"]),
        ),
        "dut_run": {
            "observed_exit": dut["observed_exit"],
            "termination": term,
            "cycles": capture.get("cycles"),
            "event_count": capture.get("event_count"),
            "counters": capture.get("counters"),
            "signature_words": capture.get("signature_words"),
        },
        "limits": SAIL_LIMITS,
    }

    if not term.get("defined"):
        failures.append({
            "reason": "DUT_UNDEFINED_TERMINATION",
            "detail": "termination reason %r (tohost=%s cycles=%s)"
                      % (term.get("reason"), capture.get("tohost"),
                         capture.get("cycles")),
        })
    else:
        events = [nemu.convert_event(raw, index)
                  for index, raw in enumerate(capture.get("events", []))]
        program, park, stop_pc = split_park(events, args.max_events)
        protocol = profile_config["test_protocol"]
        dut_mstatus_reset = None
        mstatus_writable_mask = 0
        for rel in profile_config["csr_files"]:
            with open(os.path.join(REPO, "config", rel)) as handle:
                csr_file = json.load(handle)
            for csr_mode in csr_file["modes"]:
                for csr in csr_mode["csrs"]:
                    if csr["name"] == "mstatus":
                        dut_mstatus_reset = int(csr["reset"])
                        mstatus_writable_mask = 0
                        for field in csr["writable_fields"]:
                            bounds = [int(bit) for bit in field.split(":")]
                            hi, lo = (bounds[0], bounds[-1])
                            mstatus_writable_mask |= (
                                ((1 << (hi - lo + 1)) - 1) << lo)
        if dut_mstatus_reset is None:
            raise nemu.Blocked("RESET_STATE_UNBOUND",
                               "profile declares no mstatus reset")

        calibration = None
        if args.calibrate:
            calibration = apply_calibration(args.calibrate, program, capture)
            run_record["calibration"] = dict(
                calibration, what=args.calibrate,
                expected_failure=CALIBRATION_EXPECTATION[args.calibrate])

        trace_path = os.path.join(out_dir, "sail_trace.log")
        sail_run = run_sail(sail, config_binding, args.elf, stop_pc,
                            args.max_events, trace_path, out_dir,
                            args.sail_timeout)
        try:
            trace = sail_trace.parse_sail_trace(sail_run["trace_text"])
        except sail_trace.TraceError as exc:
            # A trace outside the grammar is published evidence of a
            # refused comparison, never a skipped line or a silent pass.
            trace = None
            failures.append({"reason": exc.reason, "detail": exc.detail})
        if trace is None:
            instructions = []
        else:
            instructions = trace["instructions"]

        run_record["reference_run"] = {
            "release": sail["release"],
            "commit": sail["commit"],
            "licence": sail["licence"],
            "binary": sail["binary"],
            "build_sha256": sail["build_sha256"],
            "reported_version": sail["reported_version"],
            "config": config_binding,
            "command": sail_run["command"],
            "observed_exit": sail_run["observed_exit"],
            "stdout_tail": sail_run["stdout_tail"],
            "trace_path": os.path.relpath(sail_run["trace_path"], REPO),
            "trace_sha256": sail_run["trace_sha256"],
            "trace_instruction_count": len(instructions),
            "trace_leading_platform_records":
                len(trace["leading"]) if trace else None,
            "dut_program_event_count": len(program),
            "park_event_count": len(park),
            "memory_dumps": [
                {"path": os.path.relpath(d["path"], REPO), "base": "0x%x" % d["base"],
                 "size": d["size"], "sha256": d["sha256"]}
                for d in sail_run["dumps"]],
            "stop_protocol": {
                "kind": "stop_at_pc",
                "pc": "0x%08x" % stop_pc,
                "derived_from": "dut park suffix of %d stable events" % len(park),
                "inst_limit": args.max_events,
                "executed_stop_pc": any(i["pc"] == stop_pc for i in instructions),
            },
        }
        if any(i["pc"] == stop_pc for i in instructions):
            failures.append({
                "reason": "STOP_PC_EXECUTED",
                "detail": "the trace contains an instruction at the stop pc "
                          "%#x; the model ran past the declared stop" % stop_pc,
            })
        if len(instructions) >= args.max_events:
            failures.append({
                "reason": "SAIL_INSTRUCTION_BOUND",
                "detail": "trace reached the %d-instruction bound; an "
                          "instruction-bound exit is never PASS" % args.max_events,
            })

        if len(instructions) != len(program):
            failures.append({
                "reason": "TRACE_LENGTH_MISMATCH",
                "detail": "dut program events %d, sail instructions %d"
                          % (len(program), len(instructions)),
            })

        compared = min(len(instructions), len(program))
        state = {
            "failures": failures,
            "boundary": Boundary(),
            "flags": FlagModel(),
            "classes": {},
            "ref_mstatus": REF_MSTATUS_RESET,
            "mstatus_writable_mask": mstatus_writable_mask,
            "mstatus_written_mask": 0,
            "ref_gprs": [0] + [None] * 31,
            "dut_mstatus_reset": dut_mstatus_reset,
            "vlen": config_binding["vlen"],
        }
        aborted_at = None
        for index in range(compared):
            event = program[index]
            instruction = instructions[index]
            if isinstance(event["pc"], str):
                dut_pc = int(event["pc"], 16)
            else:
                dut_pc = event["pc"]
            if dut_pc != instruction["pc"]:
                failures.append({
                    "reason": "PC_MISMATCH",
                    "detail": "event %d pc 0x%016x, trace pc 0x%016x"
                              % (index, dut_pc, instruction["pc"]),
                    "event_index": index,
                })
                aborted_at = index
                break
            if event["insn"] != instruction["insn"]:
                failures.append({
                    "reason": "INSN_MISMATCH",
                    "detail": "pc 0x%016x dut insn 0x%08x, trace insn 0x%08x"
                              % (dut_pc, event["insn"], instruction["insn"]),
                    "event_index": index,
                })
                aborted_at = index
                break
            if index + 1 < len(instructions):
                ref_next = instructions[index + 1]["pc"]
            else:
                ref_next = stop_pc  # declared stop protocol; see LIMITS
            if event["pc_after"] != ref_next:
                failures.append({
                    "reason": "PC_TRANSITION_MISMATCH",
                    "detail": "pc 0x%016x dut next 0x%016x, ref next 0x%016x"
                              % (dut_pc, event["pc_after"], ref_next),
                    "event_index": index,
                })
                aborted_at = index
                break
            try:
                if not compare_instruction(index, event, instruction, state):
                    aborted_at = index
                    break
            except nemu.Blocked as exc:
                failures.append({"reason": exc.reason, "detail": exc.detail,
                                 "event_index": index})
                aborted_at = index
                break
        for record in (trace["leading"] if trace else []):
            state["boundary"].add(
                "platform_init_csr_writes",
                "leading %s (0x%03x) <- 0x%x" % (record["name"], record["addr"],
                                                 record["value"]))
        run_record["instruction_compare"] = {
            "compared": compared if aborted_at is None else aborted_at,
            "aborted_at": aborted_at,
            "classes": state["classes"],
            "reference_declared_boundaries": state["boundary"].report(),
        }

        memory, ref_windows = compare_reference_memory(elf, capture,
                                                       sail_run["dumps"],
                                                       protocol)
        run_record["memory_compare"] = memory
        if memory["first_mismatch"] is not None:
            failures.append({
                "reason": "MEMORY_MISMATCH",
                "detail": json.dumps(memory["first_mismatch"], sort_keys=True),
            })

        sail_tohost = int.from_bytes(
            dump_slice(sail_run["dumps"], int(protocol["tohost"]), 8), "little")
        tohost = nemu.compare_tohost(capture, {"tohost_observed": sail_tohost},
                                     protocol, ref_windows)
        run_record["tohost_compare"] = tohost
        if not tohost["match"]:
            failures.append({
                "reason": "TOHOST_MISMATCH",
                "detail": json.dumps(tohost, sort_keys=True),
            })
        if tohost["dut"] != tohost["pass_code"]:
            failures.append({
                "reason": "PROGRAM_EXIT_NOT_PASS",
                "detail": "tohost=%#x, configured pass code %#x (dut and ref "
                          "agreement recorded above)"
                          % (tohost["dut"], tohost["pass_code"]),
            })

        dut_fcsr = int(capture["fcsr_end_state"], 16)
        flags = state["flags"]
        ref_fcsr = flags.end_fcsr()
        if ref_fcsr is None:
            if dut_fcsr != 0:
                failures.append({
                    "reason": "FCSR_FLAGS_UNOBSERVED",
                    "detail": "dut end fcsr 0x%x but the trace carries no "
                              "fcsr/fflags record to anchor the reference end "
                              "state" % dut_fcsr,
                })
        else:
            run_record["fcsr_compare"] = {"dut": dut_fcsr, "ref": ref_fcsr,
                                          "anchored": flags.observed}
            if dut_fcsr != ref_fcsr:
                failures.append({
                    "reason": "FCSR_END_MISMATCH",
                    "detail": "dut 0x%016x, ref 0x%016x%s"
                              % (dut_fcsr, ref_fcsr,
                                 "" if flags.observed
                                 else " (unanchored: writes only, no read "
                                      "observation)"),
                })

        if args.calibrate and not failures:
            failures.append({
                "reason": "CALIBRATION_NOT_BITING",
                "detail": "calibration %r produced no mismatch" % args.calibrate,
            })

    run_record["verdict"] = "PASS" if not failures else "FAIL"
    run_record["failures"] = len(failures)
    run_record["failure_reasons"] = failures
    os.makedirs(out_dir, exist_ok=True)
    run_path = os.path.join(out_dir, "run.json")
    with open(run_path, "w") as handle:
        json.dump(run_record, handle, indent=2, sort_keys=True)
        handle.write("\n")

    summary = ("RESULT %s %s %s" % (
        run_record["verdict"], case_id,
        "first_failure=%s" % failures[0]["reason"] if failures else
        "instructions=%s boundaries=%s" % (
            run_record.get("reference_run", {}).get("trace_instruction_count"),
            len(run_record.get("instruction_compare", {})
                .get("reference_declared_boundaries", []))),
    ))
    print(summary)
    print("run.json: %s" % run_path)
    return 0 if run_record["verdict"] == "PASS" else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--profile", required=True,
                        help="DUT profile (p0 scalar corpus, p3 vector FP programs)")
    parser.add_argument("--elf", required=True,
                        help="existing immutable program ELF, used as input only")
    parser.add_argument("--case-id", default="sail.difftest_capture",
                        help="DUT capture case; reuse an existing nemu.* "
                             "case-id to hit that lane's cached build stamp")
    parser.add_argument("--out-dir", default=None,
                        help="default: results/reference/<case>.<elf-stem>")
    parser.add_argument("--max-cycles", type=lambda v: int(v, 0), default=2000000)
    parser.add_argument("--max-events", type=int, default=262144,
                        help="comparison bound on the trace AND the model's "
                             "--inst-limit sanity bound; hitting it is never "
                             "PASS")
    parser.add_argument("--sail-bin", default=SAIL_BIN_DEFAULT,
                        help="only the pinned 0.14.1 binary (hash-checked) is "
                             "accepted; there is no model fallback")
    parser.add_argument("--sail-config-override",
                        default=SAIL_CONFIG_OVERRIDE_DEFAULT,
                        help="capability-intersection override file, "
                             "hash-recorded and value-checked")
    parser.add_argument("--sail-timeout", type=int, default=1800,
                        help="wall-clock bound on the Sail run")
    parser.add_argument("--calibrate",
                        choices=sorted(CALIBRATION_EXPECTATION),
                        default=None,
                        help="deterministically corrupt one captured fact "
                             "(byte/register/pc/csr/store) to prove the "
                             "comparison bites; the run then must FAIL")
    args = parser.parse_args()
    try:
        return run(args)
    except nemu.Blocked as exc:
        print("BLOCKED %s: %s" % (exc.reason, exc.detail), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
