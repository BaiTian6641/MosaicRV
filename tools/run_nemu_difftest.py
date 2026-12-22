#!/usr/bin/env python3
"""Host-side MosaicRV vs NEMU difftest driver (NemuDutReferenceAdapter).

End to end, one command:

    python3 tools/run_nemu_difftest.py --profile p2 \
        --elf tests/programs/vec/build/v01_addsub_e64.elf \
        --case-id nemu.difftest_capture

Phases:
  1. bind the reference identity (results/v004/abi_manifest.json: the
     live-verified V004 build, commit f39e3077..., .so sha256 7418e2ea...,
     reg_size 1400) and the design identity (tools/mosaic/build_identity.py,
     owned by the gate lane; absent helper = named failure, never a fallback
     id);
  2. build the DUT capture case (sim/unit/tb_core_nemu.cpp behind
     sim/tb/unit_sv/mosaic_core_tb.sv) with Verilator under exactly the run_unit
     conventions -- same flags, same include paths, same stale-build stamp
     rule -- from the recorded vec.selfcheck_corpus core inventory;
  3. run the DUT over an EXISTING immutable ELF (used as input, never
     mutated) and read its capture: per-event retire/trap stream (canonical
     event_codec schema v2 records) plus final RAM windows;
  4. stream a job (initial architectural state, RAM windows, the DUT event
     stream) over SSH stdin into the guest driver tools/nemu_ref_replay.py,
     which dlopens the pinned NEMU difftest .so inside the x86_64 guest,
     replays the program through `difftest_exec(1)` per event, compares the
     reference's own state field by field, and returns its state and memory
     readback as one sentinel JSON line on stdout. No file is ever written in
     the guest.
  5. compare memory windows byte for byte, name the first difference by
     address/offset/byte, and write run.json in the gate lane's binding
     shape under results/reference/.

Verdicts are fail-closed by named reason; the run.json carries the explicit
not-compared list (no VRF read-all, no implicit fcsr flags, unsynchronised
counters, excluded mip/identity/counters CSRs, aligned stores only, no AMO,
interrupt-free environment) so a PASS is never read as full-profile closure.
This tool never writes corpus, golden, registry or status files.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import shlex
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE)

ABI_MANIFEST_DEFAULT = os.path.join(REPO, "results", "v004", "abi_manifest.json")
GUEST_DRIVER = os.path.join(REPO, "tools", "nemu_ref_replay.py")

SENTINEL = "@@NEMU_REPLAY_RESULT@@"
REF_SOURCE_DEFAULT = "nemu_v004"
NEMU_COMMIT = "f39e3077d7bac3cd9a3a853a9300a5f8f0293a2c"
NEMU_BUILD_SHA256 = "7418e2eacffdc2729a855e2feaf860fe417d63d6f2c579dda8e141498f26eb42"
NEMU_STRICT_SOURCE = "nemu_p0_strict_v004"
NEMU_STRICT_BUILD_SHA256 = "acb61a98561f4859e19ce15d38bf72a68a70f78ce9766fdfe4543b29a87b63a9"
CAPTURE_CASE = "vec.selfcheck_corpus"  # the registered inventory this case derives from

RUNNER_SHARED_CPP = ["sim/common/sim_common.cpp"]


class Blocked(Exception):
    """Named refusal with a stable reason string for run.json."""

    def __init__(self, reason, detail):
        super().__init__("%s: %s" % (reason, detail))
        self.reason = reason
        self.detail = detail


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


# ---------------------------------------------------------------------------
# Profile / ABI binding
# ---------------------------------------------------------------------------
def load_profile(profile):
    path = os.path.join(REPO, "config", "profiles", "%s.json" % profile)
    if not os.path.exists(path):
        raise Blocked("PROFILE_MISSING", path)
    with open(path) as handle:
        return json.load(handle)


def load_memory_map(profile):
    with open(os.path.join(REPO, "config", "profiles", "%s.json" % profile)) as handle:
        source = json.load(handle)
    rel = source["memory_map_file"]  # e.g. "memory/p0.json", relative to config/
    with open(os.path.join(REPO, "config", rel)) as handle:
        return json.load(handle)


def load_abi_manifest(path):
    if not os.path.exists(path):
        raise Blocked("ABI_MANIFEST_MISSING", path)
    with open(path) as handle:
        manifest = json.load(handle)
    for key in ("reg_size", "offsets", "reference_so", "reference_so_sha256",
                "nemu_commit"):
        if key not in manifest:
            raise Blocked("ABI_MANIFEST_INCOMPLETE", "missing %s in %s" % (key, path))
    return manifest


def bind_reference(manifest, source_key):
    """Bind one explicitly verified artifact; never trust a manifest's arbitrary hash."""
    if source_key not in (REF_SOURCE_DEFAULT, NEMU_STRICT_SOURCE):
        raise Blocked("REF_SOURCE_UNKNOWN", "unbound reference source %r" % source_key)
    expected_sha = NEMU_STRICT_BUILD_SHA256 if source_key == NEMU_STRICT_SOURCE \
        else NEMU_BUILD_SHA256
    if manifest["nemu_commit"] != NEMU_COMMIT:
        raise Blocked(
            "REF_COMMIT_MISMATCH",
            "manifest pins %s, adapter binds %s" % (manifest["nemu_commit"], NEMU_COMMIT),
        )
    if manifest["reference_so_sha256"] != expected_sha:
        raise Blocked(
            "REF_SHA_MISMATCH",
            "manifest pins %s, source %s binds %s; artifact substitution is refused"
            % (manifest["reference_so_sha256"], source_key, expected_sha),
        )
    if source_key == NEMU_STRICT_SOURCE:
        flags = set(manifest.get("config_flags", []))
        if "CONFIG_AC_SOFT" not in flags or flags & {"CONFIG_AC_NONE", "CONFIG_AC_HOST"}:
            raise Blocked("REF_ALIGNMENT_MISMATCH", "strict artifact must declare scalar cause4/6 traps")
    return {
        "source": source_key,
        "commit": NEMU_COMMIT,
        "build_sha256": expected_sha,
        "reg_size": int(manifest["reg_size"]),
        "guest_so_path": manifest["reference_so"],
    }


# ---------------------------------------------------------------------------
# ELF (read-only) -- ELF64 little-endian RISC-V executable
# ---------------------------------------------------------------------------
class ElfRefused(Blocked):
    pass


def parse_elf64(path):
    if not os.path.exists(path):
        raise Blocked("ELF_MISSING", path)
    with open(path, "rb") as handle:
        blob = handle.read()
    try:
        return _parse_elf64_blob(path, blob)
    except struct.error as exc:
        raise Blocked("ELF_TRUNCATED", "%s: %s" % (path, exc))


def _parse_elf64_blob(path, blob):
    if blob[:4] != b"\x7fELF":
        raise Blocked("ELF_BAD_MAGIC", path)
    if blob[4] != 2:
        raise Blocked("ELF_NOT_ELF64", path)
    if blob[5] != 1:
        raise Blocked("ELF_NOT_LITTLE_ENDIAN", path)
    if blob[6] != 1:
        raise Blocked("ELF_BAD_VERSION", path)
    if blob[7] != 0 or blob[8] != 0:
        raise Blocked("ELF_NOT_SYSV", path)
    (e_type, e_machine) = _unpack("<HH", blob, 16)
    if e_type != 2:
        raise Blocked("ELF_NOT_EXEC", "e_type=%d (a PIE image has no fixed load address)" % e_type)
    if e_machine != 243:
        raise Blocked("ELF_NOT_RISCV", "e_machine=%d" % e_machine)
    (e_entry, e_phoff) = _unpack("<QQ", blob, 24)
    # ELF64 header: e_phentsize@54, e_phnum@56 (e_shoff occupies 40..47,
    # e_flags 48..51, e_ehsize 52..53).
    (e_phentsize, e_phnum) = _unpack("<HH", blob, 54)
    if e_phentsize < 56:
        raise Blocked("ELF_BAD_PROGRAM_HEADER", "e_phentsize=%d" % e_phentsize)
    segments = []
    for index in range(e_phnum):
        at = e_phoff + index * e_phentsize
        (p_type, p_flags) = _unpack("<II", blob, at)
        (p_offset, p_vaddr, _p_paddr, p_filesz, p_memsz) = _unpack("<QQQQQ", blob, at + 8)
        if p_type != 1:  # PT_LOAD
            continue
        if p_filesz > p_memsz:
            raise Blocked("ELF_BAD_SEGMENT", "filesz > memsz in segment %d" % index)
        if p_offset + p_filesz > len(blob):
            raise Blocked("ELF_TRUNCATED", "segment %d data past EOF" % index)
        segments.append({
            "vaddr": p_vaddr,
            "filesz": p_filesz,
            "memsz": p_memsz,
            "flags": p_flags,
            "data": blob[p_offset:p_offset + p_filesz],
        })
    if not segments:
        raise Blocked("ELF_NO_LOADABLE_SEGMENT", path)
    entry_segment = None
    for seg in segments:
        if seg["vaddr"] <= e_entry and (e_entry - seg["vaddr"]) < seg["memsz"]:
            entry_segment = seg
            break
    if entry_segment is None:
        raise Blocked("ELF_ENTRY_NOT_MAPPED", "entry %#x" % e_entry)
    if not entry_segment["flags"] & 1:
        raise Blocked("ELF_ENTRY_NOT_EXECUTABLE", "entry %#x" % e_entry)
    return {"entry": e_entry, "segments": segments, "sha256": hashlib.sha256(blob).hexdigest()}


def _unpack(fmt, blob, offset):
    return struct.unpack_from(fmt, blob, offset)


HEX_FIELDS = ("pc", "pc_after", "insn", "rd_value", "csr_value", "store_addr",
              "store_data", "trap_cause", "trap_tval", "trap_epc")


def convert_event(raw, index):
    """capture.json carries 64-bit values as 0x.. strings; the guest job
    carries them as JSON numbers, the shape nemu_ref_replay.py compares."""
    event = {
        "idx": int(raw.get("idx", index)),
        "kind": str(raw.get("kind", "RETIRE")),
        "pc": int(raw["pc"], 16),
        "insn_len": int(raw.get("insn_len", 4)),
        "has_rd": bool(raw.get("has_rd")),
        "rd": int(raw.get("rd", 0)),
        "rd_value": int(raw.get("rd_value", "0x0"), 16),
        "csr_we": bool(raw.get("csr_we")),
        "csr_addr": int(raw.get("csr_addr", 0)),
        "csr_value": int(raw.get("csr_value", "0x0"), 16),
        "is_store": bool(raw.get("is_store")),
        "store_addr": int(raw.get("store_addr", "0x0"), 16),
        "store_data": int(raw.get("store_data", "0x0"), 16),
        "store_size_code": int(raw.get("store_size_code", 0)),
        "is_trap": str(raw.get("kind", "RETIRE")) == "TRAP",
    }
    for field in HEX_FIELDS:
        if field in raw and raw[field] is not None:
            value = raw[field]
            event[field] = int(value, 16) if isinstance(value, str) else int(value)
    if "vector_store_beats" in raw:
        event["vector_store_beats"] = [
            {"addr": int(beat["addr"], 16), "data": int(beat["data"], 16),
             "mask": int(beat["mask"])}
            for beat in raw["vector_store_beats"]
        ]
    return event


def load_case_inventory(case_id, capture_case):
    """Derive the DUT-case source inventory from the REGISTERED core case in
    tests/unit/registry.json (parent-owned, read here, never edited): the
    registered entry's rtl/sv lists verbatim, its driver .cpp replaced by
    this lane's capture driver and its tap serialiser by the canonical
    codec. Copied path lists cannot drift from the registered inventory."""
    registry_path = os.path.join(REPO, "tests", "unit", "registry.json")
    if not os.path.exists(registry_path):
        raise Blocked("REGISTRY_MISSING", registry_path)
    with open(registry_path) as handle:
        registry = json.load(handle)
    entry = registry.get("cases", {}).get(capture_case)
    if entry is None:
        raise Blocked("REGISTRY_ENTRY_MISSING", capture_case)
    replaced = {"sim/unit/tb_core_nemu.cpp", "sim/common/event_codec.cpp"}
    removed = {"sim/unit/tb_core_vecselfcheck.cpp", "sim/common/event_tap.cpp"}
    cpp = [p for p in entry.get("cpp", []) if p not in removed] + [
        "sim/unit/tb_core_nemu.cpp", "sim/common/event_codec.cpp"]
    return {
        "rtl": list(entry.get("rtl", [])),
        "sv": list(entry.get("sv", [])),
        "cpp": cpp,
        "derived_from": "tests/unit/registry.json:%s" % capture_case,
        "replaced": sorted(replaced),
    }


# ---------------------------------------------------------------------------
# DUT case build (run_unit conventions)
# ---------------------------------------------------------------------------
VERILATOR_FLAGS = [
    "--cc", "--exe", "--build", "-j", "0", "-O2",
    "-CFLAGS", "-O2 -std=c++17 -Wall",
    "--x-assign", "unique", "--x-initial", "unique",
]


def build_dut_case(profile, case_id, inventory):
    build_dir = os.path.join(REPO, "build", profile, "nemu_difftest", case_id)
    binary = os.path.join(build_dir, case_id)
    gen_rtl = os.path.join(REPO, "build", profile, "rtl")
    gen_sim = os.path.join(REPO, "build", profile, "sim")
    for required in (os.path.join(gen_rtl, "mosaic_cfg_pkg.svh"),
                     os.path.join(gen_sim, "mosaic_platform.h")):
        if not os.path.exists(required):
            raise Blocked(
                "GENERATED_CONFIG_MISSING",
                "%s absent; run: make manifest PROFILE=%s" % (required, profile),
            )
    os.makedirs(build_dir, exist_ok=True)

    sources = [os.path.join(REPO, p)
               for p in (inventory["rtl"] + inventory["sv"] + inventory["cpp"]
                         + RUNNER_SHARED_CPP)]
    missing = [p for p in sources if not os.path.exists(p)]
    if missing:
        raise Blocked("CASE_SOURCES_MISSING", ", ".join(missing))

    cmd = ["verilator"] + VERILATOR_FLAGS
    cmd += ["--top-module", "mosaic_core_tb",
            "-Mdir", os.path.join(build_dir, "obj_dir")]
    cmd += ["-I%s" % gen_sim]
    cmd += ["-I%s" % os.path.join(REPO, "rtl", "core")]
    cmd += ["-I%s" % os.path.join(REPO, "rtl", "common")]
    cmd += ["-I%s" % gen_rtl]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO, "sim", "common")]
    cmd += ["-CFLAGS", "-I%s" % gen_sim]
    cmd += ["-o", binary]
    cmd += sources

    # The reuse rule: a cached binary is accepted only when BOTH the command
    # and every source file's hash match the recorded build-time identity.
    # Otherwise the directory is stale and is wiped -- a run must never
    # attribute an old binary to a new design.
    stamp_path = os.path.join(build_dir, "build_stamp.json")
    try:
        from mosaic import build_identity as _bi
    except ImportError as exc:
        raise Blocked("BUILD_IDENTITY_HELPER_MISSING", str(exc))
    try:
        build_id_at_build = _bi.design_build_id(REPO, profile)
    except _bi.BuildIdentityError as exc:
        raise Blocked("BUILD_IDENTITY_ERROR", str(exc))
    source_sha = {os.path.relpath(p, REPO): sha256_file(p) for p in sources}
    stamp = {
        "schema_version": 1,
        "command": " ".join(cmd),
        "source_sha256": source_sha,
        "design_build_id": build_id_at_build,
    }
    previous = None
    if os.path.exists(stamp_path):
        try:
            with open(stamp_path) as handle:
                previous = json.load(handle)
        except (json.JSONDecodeError, OSError):
            previous = None
    reusable = (
        previous is not None
        and previous.get("command") == stamp["command"]
        and previous.get("source_sha256") == stamp["source_sha256"]
        and previous.get("design_build_id") == stamp["design_build_id"]
        and os.path.exists(binary)
    )
    if not reusable:
        import shutil
        shutil.rmtree(os.path.join(build_dir, "obj_dir"), ignore_errors=True)
        if os.path.exists(binary):
            os.remove(binary)
        proc = subprocess.run(cmd, cwd=REPO, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT)
        if proc.returncode != 0 or not os.path.exists(binary):
            raise Blocked(
                "DUT_BUILD_FAILED",
                (proc.stdout or b"").decode("utf-8", "replace")[-4000:],
            )
        with open(stamp_path, "w") as handle:
            json.dump(stamp, handle, indent=2, sort_keys=True)
            handle.write("\n")
    return {
        "binary": binary,
        "build_command": stamp["command"],
        "rebuilt": not reusable,
        "test_binary_sha256": sha256_file(binary),
        "design_build_id_at_build": stamp["design_build_id"],
        "source_files": (inventory["rtl"] + inventory["sv"] + inventory["cpp"]
                         + RUNNER_SHARED_CPP),
    }


def design_identity(profile, inventory):
    try:
        from mosaic import build_identity  # tools/mosaic (gate lane owned)
    except ImportError as exc:
        raise Blocked("BUILD_IDENTITY_HELPER_MISSING", str(exc))
    try:
        entry = {"rtl": inventory["rtl"], "sv": inventory["sv"],
                 "cpp": inventory["cpp"]}
        return {
            "design_build_id": build_identity.design_build_id(REPO, profile),
            "source_sha256": build_identity.case_source_hashes(
                REPO, entry, extra=RUNNER_SHARED_CPP),
        }
    except build_identity.BuildIdentityError as exc:
        raise Blocked("BUILD_IDENTITY_ERROR", str(exc))


# ---------------------------------------------------------------------------
# DUT run + capture
# ---------------------------------------------------------------------------
def run_dut(binary, case_id, elf_path, out_dir, max_cycles):
    os.makedirs(out_dir, exist_ok=True)
    cmd = [binary, "--case", case_id, "--image", elf_path,
           "--out", out_dir, "--max-cycles", str(max_cycles)]
    proc = subprocess.run(cmd, cwd=REPO, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE)
    capture_path = os.path.join(out_dir, "capture.json")
    if not os.path.exists(capture_path):
        raise Blocked(
            "DUT_NO_CAPTURE",
            "no capture.json; exit=%d stdout=%r stderr=%r"
            % (proc.returncode,
               proc.stdout.decode("utf-8", "replace")[-2000:],
               proc.stderr.decode("utf-8", "replace")[-2000:]),
        )
    with open(capture_path) as handle:
        capture = json.load(handle)
    result_path = os.path.join(out_dir, "result.json")
    capture_result = None
    if os.path.exists(result_path):
        with open(result_path) as handle:
            capture_result = json.load(handle)
    return {
        "observed_exit": proc.returncode,
        "result_line": proc.stdout.decode("utf-8", "replace").strip().splitlines()[-1:]
                       or [""],
        "capture": capture,
        "capture_result": capture_result,
    }


def capture_self_check_ok(dut):
    """The DUT capture is evidence only when its own harness accepted it:
    exit 0 and a PASS result line. A capture whose commit-counter, illegal
    or encoder checks failed can still match the reference by luck and must
    never be the basis of an overall PASS."""
    observed = dut["observed_exit"]
    result = dut.get("capture_result") or {}
    verdict = result.get("verdict", "PASS" if observed == 0 else "FAIL")
    failures = int(result.get("failures", 0 if observed == 0 else 1))
    return observed == 0 and verdict == "PASS" and failures == 0


def term_of(capture):
    return capture.get("termination", {})


def events_of(capture, max_events):
    """The captured event stream, park-loop trimmed. A trace that hit the
    replay bound is REFUSED, never silently truncated: a dropped suffix could
    hide a divergence that changed no memory byte."""
    events = capture.get("events", [])
    if len(events) > max_events:
        raise Blocked(
            "TRACE_TRUNCATED",
            "capture has %d events, replay bound is %d; raise --max-events "
            "instead of replaying a prefix" % (len(events), max_events),
        )
    # Park-loop trim: a repeated identical pc is the program's park loop; the
    # replay needs it twice, not forever.
    trimmed = list(events)
    while len(trimmed) >= 10 and all(
            trimmed[-1 - k]["pc"] == trimmed[-1]["pc"] for k in range(8)):
        trimmed = trimmed[:-1]
    if len(trimmed) >= 2 and trimmed[-1]["pc"] == trimmed[-2]["pc"]:
        pass  # keep the two-event park evidence
    return trimmed


# ---------------------------------------------------------------------------
# NEMU job + guest transport
# ---------------------------------------------------------------------------
def final_pc_after_of(events_kept):
    """The observed next pc after the last replayed event. The capture
    contract guarantees every event carries a real pc_after (the tb
    backfills from the retire order and grounds the last one from the
    observed park, refusing the capture otherwise), so the kept trace's
    final pc_after IS the value; zero or missing means an old/incomplete
    capture and is refused, never fabricated."""
    if not events_kept:
        raise Blocked("PC_AFTER_UNOBSERVED", "no events captured")
    raw = events_kept[-1].get("pc_after")
    if raw in (None, "", "0x0", 0):
        raise Blocked(
            "PC_AFTER_UNOBSERVED",
            "last captured event carries no observed next pc; refusing "
            "instead of comparing an unchecked final transition",
        )
    return int(raw, 16) if isinstance(raw, str) else int(raw)


def build_job(profile_config, elf, events_raw, mode, max_events,
              final_pc_after):
    protocol = profile_config["test_protocol"]
    reset_vector = int(profile_config["reset"]["reset_vector"])
    segments = elf["segments"]
    if elf["entry"] != reset_vector:
        raise Blocked("ENTRY_NOT_RESET_VECTOR",
                      "entry %#x, reset vector %#x" % (elf["entry"], reset_vector))
    for seg in segments:
        if seg["vaddr"] < 0x80000000:
            raise Blocked(
                "ELF_SEGMENT_NOT_IN_GUEST_RAM",
                "segment at %#x is below NEMU's CONFIG_MBASE" % seg["vaddr"],
            )

    windows = []
    for seg in segments:
        if seg["memsz"] == 0:
            continue
        # ELF BSS/NOLOAD bytes belong to the reset image too. Seed the entire
        # nonempty load span; never send a zero-byte memcpy to the native ABI.
        data = seg["data"]
        data += b"\0" * (seg["memsz"] - len(data))
        windows.append({"addr": seg["vaddr"], "data_b64":
                        base64.b64encode(data).decode("ascii")})

    readback = []
    for seg in segments:
        if seg["memsz"] > 0:
            readback.append({"addr": seg["vaddr"], "len": seg["memsz"]})
    readback.append({"addr": int(protocol["signature"]),
                     "len": int(protocol["signature_words"]) * 8})
    readback.append({"addr": int(protocol["tohost"]), "len": 16})

    events = [convert_event(raw, index) for index, raw in enumerate(events_raw)]
    if events and events[0]["pc"] != reset_vector:
        raise Blocked(
            "TRACE_NOT_FROM_RESET",
            "first captured pc %#x, reset vector %#x" % (events[0]["pc"], reset_vector),
        )
    if mode == "trace":
        if final_pc_after is None:
            raise Blocked(
                "PC_AFTER_UNOBSERVED",
                "no observed next pc after the last captured event; refusing "
                "instead of comparing an unchecked final transition",
            )
        if events:
            events[-1]["pc_after"] = final_pc_after

    # Reset MPP is a platform input, not an instruction result. Seed the
    # independent model from the same declared reset that generates the DUT;
    # an all-zero reference blob otherwise invents a different initial mstatus.
    mstatus_reset = None
    for rel in profile_config["csr_files"]:
        with open(os.path.join(REPO, "config", rel)) as handle:
            csr_file = json.load(handle)
        for csr_mode in csr_file["modes"]:
            for csr in csr_mode["csrs"]:
                if csr["name"] == "mstatus":
                    mstatus_reset = int(csr["reset"])
    if mstatus_reset is None:
        raise Blocked("RESET_STATE_UNBOUND", "profile declares no mstatus reset")

    # This pinned model also implements Smrnmi. Mosaic's current intersection
    # does not: RNMI is absent/tied low, so ordinary traps must not inherit the
    # model's NMIE=0 reset gate. This is an explicit reference-only reset input,
    # independent of DUT events; no instruction, trap value or comparison changes.
    reference_csrs = {} if "Smrnmi" in profile_config["isa_target"]["extensions"] \
        else {"0x744": 1 << 3}

    job = {
        "mode": mode,
        "final_pc_after": final_pc_after,
        "state_init": {"pc": reset_vector, "mode": 3, "mstatus": mstatus_reset},
        "reference_only_csr_init": reference_csrs,
        "reference_reset_contract": (
            "Smrnmi outside target ISA: no RNMI input; enable ordinary traps with mnstatus.NMIE=1"
            if reference_csrs else "Target declares Smrnmi: no reference-only NMIE override"),
        "software_ebreak_mtval_choices": profile_config["profile"] == "p0",
        "memory_windows": windows,
        "readback_windows": readback,
        "stop": {
            "tohost_addr": int(protocol["tohost"]),
            "pass_code": int(protocol["pass_code"]),
            "stop_pc": (events[-1]["pc"] if events else reset_vector),
        },
        "budget_steps": max(max_events, 2 * len(events) + 64),
        "tohost_poll_every": 64,
        "events": events,
    }
    return job


def guest_call(args, job):
    with open(GUEST_DRIVER, "rb") as handle:
        driver_b64 = base64.b64encode(handle.read()).decode("ascii")
    payload = ("import base64,sys;exec(base64.b64decode('%s')"
               ".decode('utf-8'))" % driver_b64)
    remote = "python3 -c %s --job-stdin" % shlex.quote(payload)
    if args.transport == "ssh":
        cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
               args.ssh_target, remote]
    else:
        cmd = ["limactl", "shell", args.guest, "--", "sh", "-c", remote]
    proc = None
    try:
        proc = subprocess.run(cmd, input=json.dumps(job).encode("utf-8"),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              timeout=args.guest_timeout)
    except subprocess.TimeoutExpired:
        raise Blocked(
            "REF_TIMEOUT",
            "guest replay exceeded %ds; the reference did not finish the "
            "program within the bound" % args.guest_timeout,
        )
    stdout = proc.stdout.decode("utf-8", "replace")
    stderr = proc.stderr.decode("utf-8", "replace")
    line = None
    for candidate in stdout.splitlines():
        if candidate.startswith(SENTINEL):
            line = candidate[len(SENTINEL):].strip()
    if line is None:
        raise Blocked(
            "REF_CRASH" if proc.returncode != 0 else "REF_NO_RESULT",
            "guest rc=%d stderr_tail=%r stdout_tail=%r"
            % (proc.returncode, stderr[-1500:], stdout[-500:]),
        )
    try:
        result = json.loads(line)
    except json.JSONDecodeError as exc:
        raise Blocked("REF_MALFORMED_OUTPUT", "%s (%r)" % (exc, line[:200]))
    result["_guest_rc"] = proc.returncode
    result["_guest_stderr_tail"] = stderr[-500:]
    return result


# ---------------------------------------------------------------------------
# Host-side comparison
# ---------------------------------------------------------------------------


def window_address(window):
    value = window["addr"]
    return int(value, 0) if isinstance(value, str) else int(value)


def compare_memory(dut_windows, ref_windows, requested_windows):
    """Compare actual DUT RAM against independently executed reference RAM.

    A vector-store retirement names one macro, not every written element.
    Reconstructing RAM from scalar retirement beats therefore omits legal
    vector effects. No byte or agnostic-value exception is permitted here.
    """
    expected = {(int(w["addr"]), int(w["len"])) for w in requested_windows}
    if not expected:
        raise Blocked("MEMORY_UNOBSERVED", "no architectural RAM windows requested")
    observed = []
    for who, windows in (("dut", dut_windows), ("ref", ref_windows)):
        by_range = {}
        for window in windows:
            raw = base64.b64decode(window["data_b64"])
            key = (window_address(window), len(raw))
            if key in by_range:
                raise Blocked("MEMORY_UNOBSERVED",
                              "%s returned a duplicate RAM readback range" % who)
            by_range[key] = raw
        if set(by_range) != expected:
            raise Blocked("MEMORY_UNOBSERVED",
                          "%s readback ranges differ from the requested windows" % who)
        observed.append(by_range)
    first = None
    for address, size in sorted(expected):
        actual = observed[0][(address, size)]
        reference = observed[1][(address, size)]
        if actual != reference and first is None:
            for offset, (dut_byte, ref_byte) in enumerate(zip(actual, reference)):
                if dut_byte != ref_byte:
                    first = {"addr": address + offset, "dut_byte": dut_byte,
                             "ref_byte": ref_byte}
                    break
    return {"strict": True, "windows_compared": len(expected),
            "bytes_compared": sum(size for _, size in expected),
            "first_mismatch": first}


def compare_tohost(capture, ref_result, protocol, ref_windows):
    """The reference's tohost comes from an actual observation: the guest's
    traced read (trace mode) or its memory readback window. There is no
    zero default -- a missing observation is a named refusal, because a
    silent 0 would fail every nonzero-pass DUT run and silently pass every
    zero-exit one."""
    protocol_tohost = int(protocol["tohost"])
    ref_tohost = ref_result.get("tohost_observed")
    ref_tohost_source = "trace_read"
    if ref_tohost is None:
        for window in ref_windows or []:
            if window_address(window) == protocol_tohost:
                raw = base64.b64decode(window["data_b64"])
                ref_tohost = int.from_bytes(raw[0:8], "little")
                ref_tohost_source = "readback_window"
                break
    if ref_tohost is None:
        raise Blocked(
            "REF_TOHOST_UNOBSERVED",
            "the reference result carries neither a traced tohost read nor a "
            "readback window at %#x" % protocol_tohost,
        )
    dut_tohost = int(capture["tohost"], 16)
    return {
        "dut": dut_tohost,
        "ref": int(ref_tohost),
        "ref_source": ref_tohost_source,
        "match": dut_tohost == int(ref_tohost),
        "pass_code": int(protocol["pass_code"]),
    }


LIMITS = {
    "vector_state": "VRF/vl/vtype are NOT compared per instruction: mosaic_vrf "
                    "has no read-all port. A vector instruction's GPR "
                    "destination (vsetvli's vl write, vmv.x.s-type moves when "
                    "delivered) IS compared -- the reference state diff sees "
                    "it; only writes that stay inside the VRF are counted in "
                    "vector_dest_events_not_compared. Vector correctness is "
                    "compared at the strict defined-memory level and by the "
                    "full pc-transition sequence. Per-instruction full-state "
                    "vector difftest needs the RTL readout that is with the "
                    "core owner as a proposal.",
    "fp_state": "FP destinations ARE compared by architectural class decoded "
                "from pinned independent NEMU standard encoding tables: "
                "FCMP, FCVT float->int, "
                "fcvtmod and FMV.X.* write the GPR named by rd (x0 discard); "
                "FP loads, FMA and the arithmetic/convert-to-FP forms write "
                "the FPR named by rd, f0 included with no discard. The "
                "defined destination is compared against the reference's "
                "register value EVEN WHEN the written value equals the old "
                "one (a rewrite of an unchanged value is still a defined "
                "write). The reference state diff is used only as a "
                "spurious-write check (a changed register the decode does "
                "not name fails SPURIOUS_WRITE_REF), never as a "
                "write-validity oracle. End-state fcsr is compared against "
                "the reference ABI state; implicit flag changes are not "
                "captured per instruction.",
    "counters": "cycle/instret/time/mhpmcoders are unsynchronised between DUT "
                "and reference; a program that branches on them is outside the "
                "supported intersection.",
    "csr_exclusions": "mip (environment input), misa and mvendorid/marchid/"
                      "mimpid (machine identity), mcountinhibit and the "
                      "counter CSRs are never compared field-by-field.",
    "memory_effects": "Every requested architectural RAM window is read from "
                      "the DUT and independently executed reference and compared "
                      "byte-for-byte. Vector stores additionally compare actual "
                      "accepted DUT bus-beat byte effects against the pinned "
                      "reference's vector store-commit queue, grouped by macro "
                      "instruction; ordinary scalar stores retain per-event "
                      "store-commit comparison. There is no agnostic RAM "
                      "tolerance: choice-dependent agnostic stores are outside "
                      "this strict intersection. Canonical per-element "
                      "MEM_VISIBLE wire events are not emitted.",
    "environment": "interrupt inputs and mtime tied low on both sides of the "
                   "capture; a replay with interrupt inputs must state its own "
                   "rule.",
    "fence_i": "FENCE.I adjudication is not usable against this reference "
               "(EX-042); programs relying on it are out of scope.",
    "pc_transitions": "every event's post-step pc is compared, including the "
                      "last: its expected value is the DUT's own observed "
                      "continuation (first trimmed event, or a >=4-event "
                      "stable park pc); if neither is observable the run is "
                      "refused PC_AFTER_UNOBSERVED, never passed unchecked.",
    "scope": "current scalar corpus plus the VLEN=128 integer-RVV vec programs "
             "only; no full RVA23 profile, H, or VM closure is claimed.",
}


def run(args):
    profile_config = load_profile(args.profile)
    memory_map = load_memory_map(args.profile)
    manifest = load_abi_manifest(args.abi_manifest)
    reference = bind_reference(manifest, args.ref_source)
    elf = parse_elf64(args.elf)

    ram = next(r for r in memory_map["regions"] if r["kind"] == "ram")
    for seg in elf["segments"]:
        if not (int(ram["base"]) <= seg["vaddr"] and
                seg["vaddr"] + seg["memsz"] <= int(ram["base"]) + int(ram["size"])):
            raise Blocked("ELF_SEGMENT_OUT_OF_RAM",
                          "segment %#x..%#x outside RAM %s"
                          % (seg["vaddr"], seg["vaddr"] + seg["memsz"], ram["name"]))

    case_id = args.case_id
    inventory = load_case_inventory(case_id, CAPTURE_CASE)
    build = build_dut_case(args.profile, case_id, inventory)
    identity = design_identity(args.profile, inventory)
    if identity["design_build_id"] != build["design_build_id_at_build"]:
        raise Blocked(
            "DESIGN_DRIFT",
            "design identity changed between build and stamp: %s vs %s"
            % (identity["design_build_id"], build["design_build_id_at_build"]),
        )

    out_dir = args.out_dir or os.path.join(
        REPO, "results", "reference", "%s.%s" % (case_id.replace(".", "_"),
                                                 os.path.splitext(
                                                     os.path.basename(args.elf))[0]))
    dut = run_dut(build["binary"], case_id, args.elf, out_dir,
                  args.max_cycles)
    capture = dut["capture"]
    term = term_of(capture)

    run_record = {
        "schema_version": 1,
        "case": case_id,
        "profile": args.profile,
        "mode": args.mode,
        "elf": os.path.relpath(args.elf, REPO),
        "elf_sha256": elf["sha256"],
        "provenance": {
            "schema_version": 1,
            "tool": "tools/run_nemu_difftest.py",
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
        "reference": dict(reference,
                          abi_manifest=os.path.relpath(args.abi_manifest, REPO)),
        "dut_run": {
            "observed_exit": dut["observed_exit"],
            "termination": term,
            "cycles": capture.get("cycles"),
            "event_count": capture.get("event_count"),
            "counters": capture.get("counters"),
            "signature_words": capture.get("signature_words"),
        },
        "limits": LIMITS,
    }
    failures = []

    # A failing DUT capture bars an overall PASS even when everything else
    # happens to agree: the capture is the evidence this run is about.
    if not capture_self_check_ok(dut):
        failures.append({
            "reason": "DUT_CAPTURE_FAILED",
            "detail": "observed_exit=%d result=%s"
                      % (dut["observed_exit"],
                         json.dumps(dut.get("capture_result") or {})),
        })

    if not term.get("defined"):
        failures.append({
            "reason": "DUT_UNDEFINED_TERMINATION",
            "detail": "termination reason %r (tohost=%s cycles=%s)"
                      % (term.get("reason"), capture.get("tohost"),
                         capture.get("cycles")),
        })
    else:
        events = events_of(capture, args.max_events)
        final_pc_after = final_pc_after_of(events)
        job = build_job(profile_config, elf, events, args.mode, args.max_events,
                        final_pc_after)
        run_record["reference_reset"] = {
            "cpu": job["state_init"],
            "reference_only_csrs": job["reference_only_csr_init"],
            "contract": job["reference_reset_contract"],
        }
        if "fcsr_end_state" not in capture:
            raise Blocked("DUT_FCSR_UNOBSERVED", "capture has no end-state fcsr")
        job["expected_fcsr_end_state"] = int(capture["fcsr_end_state"], 16)
        job["ref_so"] = reference["guest_so_path"]
        job["ref_so_sha256"] = reference["build_sha256"]
        job["reg_size"] = int(manifest["reg_size"])
        job["offsets"] = manifest["offsets"]

        try:
            ref_result = guest_call(args, job)
        except Blocked as exc:
            failures.append({"reason": exc.reason, "detail": exc.detail})
            ref_result = None

        if ref_result is not None:
            run_record["reference_run"] = {
                k: v for k, v in ref_result.items()
                if not k.startswith("_") and k not in
                ("state_final_b64", "readback_windows")
            }
            run_record["reference_run"]["guest_rc"] = ref_result.get("_guest_rc")
            if ref_result.get("verdict") != "PASS":
                failures.append({
                    "reason": ref_result.get("error_reason", "REF_FAIL"),
                    "detail": ref_result.get("error_detail", ""),
                    "first_mismatch": ref_result.get("first_mismatch"),
                    "event_index": (ref_result.get("first_mismatch") or {}).get("event_index"),
                })
            else:
                try:
                    ref_windows = ref_result["readback_windows"]
                    memory = compare_memory(capture.get("windows", []), ref_windows,
                                            job["readback_windows"])
                    run_record["memory_compare"] = memory
                    if memory["first_mismatch"] is not None:
                        failures.append({
                            "reason": "MEMORY_MISMATCH",
                            "detail": json.dumps(memory["first_mismatch"],
                                                 sort_keys=True),
                        })
                    tohost = compare_tohost(capture, ref_result,
                                            profile_config["test_protocol"],
                                            ref_windows)
                    run_record["tohost_compare"] = tohost
                    if not tohost["match"]:
                        failures.append({
                            "reason": "TOHOST_MISMATCH",
                            "detail": json.dumps(tohost, sort_keys=True),
                        })
                    if tohost["dut"] != tohost["pass_code"]:
                        # A finished-but-failing program (e.g. the vec
                        # negative control's tohost=2) is not a passing
                        # difftest record, even if both machines agreed.
                        failures.append({
                            "reason": "PROGRAM_EXIT_NOT_PASS",
                            "detail": "tohost=%#x, configured pass code %#x "
                                      "(dut and ref agreement recorded above)"
                                      % (tohost["dut"], tohost["pass_code"]),
                        })
                except Blocked as exc:
                    failures.append({"reason": exc.reason, "detail": exc.detail})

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
        "events=%s memory_windows=%s" % (
            capture.get("event_count"),
            len(capture.get("windows", []))),
    ))
    print(summary)
    with open(run_path) as handle:
        print("run.json: %s" % run_path)
    return 0 if run_record["verdict"] == "PASS" else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--profile", required=True,
                        help="DUT profile (p0 scalar corpus, p2 vector programs)")
    parser.add_argument("--elf", required=True,
                        help="existing immutable program ELF, used as input only")
    parser.add_argument("--case-id", default="nemu.difftest_capture")
    parser.add_argument("--mode", choices=("trace", "program"), default="trace",
                        help="trace: per-event field compare; program: bounded "
                             "replay to tohost/stop pc (memory compare always "
                             "runs)")
    parser.add_argument("--guest", default="mosaic-x86")
    parser.add_argument("--transport", choices=("ssh", "limactl"), default="limactl")
    parser.add_argument("--ssh-target", default=None,
                        help="ssh destination for the guest (default: --guest "
                             "value, resolved via ~/.ssh/config)")
    parser.add_argument("--guest-timeout", type=int, default=1800)
    parser.add_argument("--max-cycles", type=lambda v: int(v, 0), default=2000000)
    parser.add_argument("--max-events", type=int, default=262144,
                        help="replay bound on the trace; a capture larger "
                             "than this fails TRACE_TRUNCATED (named) rather "
                             "than replaying a prefix. The corpus crt0's "
                             "NOLOAD zero-fill alone produces ~103K retire "
                             "events for p01, so the default covers the full "
                             "scalar corpus.")
    parser.add_argument("--abi-manifest", default=ABI_MANIFEST_DEFAULT)
    parser.add_argument("--ref-source", default=REF_SOURCE_DEFAULT,
                        help="ledger reference_sources key this run binds to")
    parser.add_argument("--out-dir", default=None,
                        help="default: results/reference/<case>.<elf-stem>")
    args = parser.parse_args()
    if args.ssh_target is None:
        args.ssh_target = args.guest
    try:
        return run(args)
    except Blocked as exc:
        print("BLOCKED %s: %s" % (exc.reason, exc.detail), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
