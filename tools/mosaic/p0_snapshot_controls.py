#!/usr/bin/env python3
"""Negative input controls for the V-039 mid-run snapshot resume path.

Parent contract: `run_snapshot_input_controls` is called only after a full
reset/snapshot replay has already succeeded, so the snapshot under test is a
known-good capture. This module never captures, never resumes a good snapshot
and never falls back to a reset replay: every control mutates one field of a
fresh copy of the caller's snapshot bytes and runs the real compiled binary
once with `--checkpoint-load` in its own process. A control is CAUGHT only when
the binary exits nonzero, names the expected refusal in its output, and never
prints '[checkpoint] resumed'. A timeout or an unrecognized crash is NOT caught.

The snapshot file layout mirrored here is the one written by
`Checkpoint::WriteSnapshot` (sim/unit/tb_core_prototype.cpp) and read back by
`Checkpoint::LoadCheckpoint`:

    "verilatorsave02\\n"          native VerilatedSave header
    ... generated full-model state (--savable) ...
    uint64_le envelope_length     length of the portable envelope
    ... portable envelope ...     starts with magic 0x4D4F534149435043
    ... native trailer ...        VerilatedSave end-of-file signature

The envelope is the portable little-endian primitive stream of
sim/common/memory_model.h (CheckpointWriter/CheckpointReader). This module
locates the unique envelope magic with framing/bounds checks and decodes only
the bounded metadata, retire-stream count, table counts, trace-condition
framing and the three section lengths needed to find mutation offsets -- with
the reader's strict counts (kMaxIdentityString = 1<<12, kMaxDetailString =
1<<16, kMaxRetireRecords = 1<<24, kMaxNamedTable = 1<<16). No STL or native
object representation is ever guessed at.

The original snapshot file is opened read-only and its bytes are preserved;
every mutated fixture is a fresh file under the caller's out_dir.
"""

from __future__ import annotations

import hashlib
import json
import os
import resource
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import run_core_controls as controls  # noqa: E402

REPO_ROOT = controls.REPO_ROOT
CASE = "p0.prototype_gate"

NATIVE_HEADER = b"verilatorsave02\n"

ENVELOPE_MAGIC = 0x4D4F534149435043  # "MOSAICPC"
ENVELOPE_VERSION = 3
MAX_ENVELOPE_LENGTH = 1 << 30  # kMaxEnvelope in LoadCheckpoint

# Strict bounds mirrored from the reader (no guesses).
MAX_IDENTITY_STRING = 1 << 12
MAX_DETAIL_STRING = 1 << 16
MAX_RETIRE_RECORDS = 1 << 24
MAX_NAMED_TABLE = 1 << 16

RETIRE_REC_SIZE = 19 * 8 + 4  # 19x U64 + 1x I32, little-endian

RESUMED_MARKER = "[checkpoint] resumed"

RUN_TIMEOUT_SECONDS = 600


class SnapshotFormatError(Exception):
    """The snapshot does not match the framing this module can attest."""


# ---------------------------------------------------------------------------
# Envelope framing and bounded decoding
# ---------------------------------------------------------------------------


class Reader:
    """Little-endian reader over the portable envelope, mirroring
    CheckpointReader's bounds. Offsets of interesting fields are recorded for
    the mutation builders."""

    def __init__(self, data: bytes):
        self.data = data
        self.at = 0

    def need(self, count: int) -> None:
        if count < 0 or self.at + count > len(self.data):
            raise SnapshotFormatError(
                "envelope truncated at offset %d (need %d bytes)" % (self.at, count))

    def u8(self) -> int:
        self.need(1)
        value = self.data[self.at]
        self.at += 1
        return value

    def u32(self) -> int:
        self.need(4)
        value = int.from_bytes(self.data[self.at:self.at + 4], "little")
        self.at += 4
        return value

    def u64(self) -> int:
        self.need(8)
        value = int.from_bytes(self.data[self.at:self.at + 8], "little")
        self.at += 8
        return value

    def i32(self) -> int:
        raw = self.u32()
        return raw - (1 << 32) if raw >= (1 << 31) else raw

    def i64(self) -> int:
        raw = self.u64()
        return raw - (1 << 64) if raw >= (1 << 63) else raw

    def boolean(self) -> bool:
        raw = self.u8()
        if raw > 1:
            raise SnapshotFormatError(
                "boolean byte is not 0 or 1 at offset %d" % (self.at - 1))
        return raw != 0

    def raw(self, count: int) -> bytes:
        self.need(count)
        value = self.data[self.at:self.at + count]
        self.at += count
        return value

    def string(self, max_len: int) -> str:
        start = self.at
        length = self.u64()
        if length > max_len:
            raise SnapshotFormatError(
                "string length %d exceeds its bound %d at offset %d"
                % (length, max_len, start))
        return self.raw(length).decode("utf-8", "replace")

    def count(self, max_count: int) -> int:
        start = self.at
        value = self.u64()
        if value > max_count:
            raise SnapshotFormatError(
                "container length %d exceeds its bound %d at offset %d"
                % (value, max_count, start))
        return value

    def skip(self, count: int) -> None:
        self.need(count)
        self.at += count

    @property
    def remaining(self) -> int:
        return len(self.data) - self.at


def locate_envelope(data: bytes) -> dict:
    """Locate the unique portable envelope inside the native snapshot file
    with framing and bounds checks. Returns the prefix (native model state),
    the envelope bytes, the preserved suffix (native trailer) and offsets."""
    if len(data) < len(NATIVE_HEADER) * 2:
        raise SnapshotFormatError("snapshot is too small to be a capture")
    if data[:len(NATIVE_HEADER)] != NATIVE_HEADER:
        raise SnapshotFormatError("snapshot lacks the VerilatedSave header")

    magic_bytes = ENVELOPE_MAGIC.to_bytes(8, "little")
    positions = []
    start = 0
    while True:
        found = data.find(magic_bytes, start)
        if found < 0:
            break
        positions.append(found)
        start = found + 1
        if len(positions) > 1:
            raise SnapshotFormatError(
                "envelope magic is not unique in the snapshot (%d occurrences)"
                % len(positions))
    if not positions:
        raise SnapshotFormatError("snapshot has no portable envelope magic")
    magic_offset = positions[0]
    if magic_offset < len(NATIVE_HEADER):
        raise SnapshotFormatError("envelope magic overlaps the native header")

    length_offset = magic_offset - 8
    if length_offset < len(NATIVE_HEADER):
        raise SnapshotFormatError("envelope length field overlaps the native header")
    envelope_length = int.from_bytes(
        data[length_offset:magic_offset], "little")
    if envelope_length == 0 or envelope_length > MAX_ENVELOPE_LENGTH:
        raise SnapshotFormatError(
            "envelope length %d is outside the 1..%d bound"
            % (envelope_length, MAX_ENVELOPE_LENGTH))
    envelope_end = magic_offset + envelope_length
    if envelope_end > len(data):
        raise SnapshotFormatError(
            "envelope length %d runs past the end of the file "
            "(file holds %d bytes from the magic)" % (envelope_length,
                                                      len(data) - magic_offset))

    prefix = data[:length_offset]
    envelope = data[magic_offset:envelope_end]
    suffix = data[envelope_end:]
    if not suffix:
        raise SnapshotFormatError("snapshot has no native trailer after the envelope")
    return {
        "magic_offset": magic_offset,
        "length_offset": length_offset,
        "envelope_length": envelope_length,
        "prefix": prefix,
        "envelope": envelope,
        "suffix": suffix,
    }


def decode_envelope(envelope: bytes) -> dict:
    """Decode only the bounded framing the controls need, with the reader's
    strict counts. Returns decoded values plus absolute mutation offsets into
    the envelope bytes."""
    r = Reader(envelope)
    fields = {}

    if r.u64() != ENVELOPE_MAGIC:
        raise SnapshotFormatError("envelope does not start with the MOSAICPC magic")
    version_offset = r.at
    fields["version"] = r.u32()
    fields["tool_version"] = r.string(MAX_IDENTITY_STRING)
    fields["build_id"] = r.string(MAX_IDENTITY_STRING)
    fields["injection"] = r.string(MAX_IDENTITY_STRING)
    fields["elf_sha256"] = r.raw(32).hex()
    fields["program"] = r.string(MAX_IDENTITY_STRING)
    fields["program_index"] = r.u32()
    fields["phase"] = r.u8()
    fields["events"] = r.u64()
    fields["cycle"] = r.u64()
    fab_dyn_offset = r.at
    fields["fab_dyn"] = r.boolean()
    seed_offset = r.at
    fields["seed"] = r.u64()
    fields["max_cycles_offset"] = r.at
    fields["max_cycles"] = r.u64()

    # Geometry (written field-for-field like the reader reads it).
    for name in ("xlen", "clusters", "retire_width", "rob_entries",
                 "rob_index_w", "rob_gen_w", "uop_index_w"):
        fields[name] = r.u32()
    fields["reset_vector"] = r.u64()
    fields["seq_w"] = r.u32()
    fields["ret_id_w"] = r.u32()

    # Harness cursors.
    r.u64()  # context time
    r.u64()  # cycles
    r.u64()  # violations
    r.u64()  # last_commit
    r.u64()  # last_alloc
    r.u64()  # last_progress
    r.string(MAX_DETAIL_STRING)  # invariant_first
    r.u32()  # seq_width
    r.u32()  # ret_id_width

    # Retire stream: strict count, then skip exactly the fixed-size records.
    retire_count = r.count(MAX_RETIRE_RECORDS)
    r.skip(retire_count * RETIRE_REC_SIZE)

    # Tables: each is a strict count against the build's sizes, which the
    # binary re-checks against its elaborated geometry at load.
    cluster_count = r.count(MAX_NAMED_TABLE)
    r.skip(cluster_count * 4)  # I32 per ROB entry
    grant_count = r.count(MAX_NAMED_TABLE)
    r.skip(grant_count * 8)  # U64 per ROB entry
    inflight_count = r.count(MAX_NAMED_TABLE)
    r.skip(inflight_count * 8)  # I64 per cluster

    _skip_trace_conditions(r)

    # Instruction-port / data-port / memory sections: length-prefixed, each
    # bounded by what remains of the envelope (the reader's own check).
    sections = []
    for name in ("instruction_port", "data_port", "memory"):
        length_offset = r.at
        length = r.u64()
        if length > r.remaining:
            raise SnapshotFormatError(
                "%s section length %d exceeds the %d remaining envelope bytes"
                % (name, length, r.remaining))
        sections.append({"name": name, "length_offset": length_offset,
                         "length": length})
        r.skip(length)

    # Bus-reset knobs/counters, gate trace conditions, schedule accumulators,
    # fixed-run record, tail signature: framing only, nothing is guessed.
    r.u8()  # observe_reset_traffic
    r.u8()  # accept_during_reset_control
    r.u64()  # presented_during_reset
    r.u64()  # accepted_during_reset
    _skip_trace_conditions(r)
    r.string(MAX_IDENTITY_STRING)  # remote_route_program
    r.u64()  # remote_route_pos
    _skip_run_record(r)
    if r.u64() != 0x4D4F534149435054:  # kEnvelopeTailMagic "MOSAICPT"
        raise SnapshotFormatError("envelope tail signature missing or wrong")
    if r.remaining != 0:
        raise SnapshotFormatError(
            "envelope has %d trailing bytes" % r.remaining)

    fields["fab_dyn_offset"] = fab_dyn_offset
    fields["seed_offset"] = seed_offset
    fields["version_offset"] = version_offset
    fields["sections"] = sections
    fields["retire_count"] = retire_count
    return fields


def _skip_observation(r: Reader) -> None:
    r.boolean()
    r.u64()
    r.u64()
    r.string(MAX_DETAIL_STRING)


def _skip_trace_conditions(r: Reader) -> None:
    for _ in range(5):
        _skip_observation(r)
    r.boolean()
    r.u64()
    r.string(MAX_DETAIL_STRING)


def _skip_u32_vector(r: Reader) -> None:
    r.skip(r.count(MAX_NAMED_TABLE) * 4)


def _skip_run_record(r: Reader) -> None:
    r.string(MAX_IDENTITY_STRING)
    r.i32()  # input
    r.boolean()  # fab_dyn
    r.boolean()  # finished
    r.boolean()  # passed
    for _ in range(7):
        r.u64()
    r.string(MAX_DETAIL_STRING)  # invariant_first
    r.boolean()  # signature_readable
    for _ in range(4):
        r.u64()  # signature
    _skip_u32_vector(r)  # cluster_alu
    _skip_u32_vector(r)  # cluster_br
    r.u32()  # muldiv
    _skip_u32_vector(r)  # unit_issues
    for _ in range(6):
        r.u32()  # wb_collision_ctr plus five cache counters
    fixed_retires = r.count(MAX_RETIRE_RECORDS)
    r.skip(fixed_retires * RETIRE_REC_SIZE)
    _skip_trace_conditions(r)


# ---------------------------------------------------------------------------
# Fixture builders
# ---------------------------------------------------------------------------


def rebuild_snapshot(prefix: bytes, envelope: bytes, suffix: bytes) -> bytes:
    """Reassemble a snapshot file: native prefix, length, envelope, trailer."""
    return prefix + len(envelope).to_bytes(8, "little") + envelope + suffix


def patched_envelope(envelope: bytes, offset: int, new_bytes: bytes) -> bytes:
    if offset < 0 or offset + len(new_bytes) > len(envelope):
        raise SnapshotFormatError("patch offset outside the envelope")
    return envelope[:offset] + new_bytes + envelope[offset + len(new_bytes):]


def patched_u32(envelope: bytes, offset: int, value: int) -> bytes:
    return patched_envelope(envelope, offset, value.to_bytes(4, "little"))


def patched_u64(envelope: bytes, offset: int, value: int) -> bytes:
    return patched_envelope(envelope, offset, value.to_bytes(8, "little"))


def patched_string(envelope: bytes, envelope_offset: int, value: str) -> bytes:
    """Replace a length-prefixed string with a same-slot string. The writer
    stores U64 length + bytes; a different length shifts everything after it,
    so the replacement rewrites length and bytes without moving the tail:
    the new encoding must occupy exactly the same byte span. Callers therefore
    pass strings of equal encoded size to the original."""
    raw = value.encode("utf-8")
    r = Reader(envelope)
    r.at = envelope_offset
    length = r.u64()
    span = 8 + length
    if len(raw) + 8 != span:
        raise SnapshotFormatError(
            "replacement string must occupy the original %d-byte slot" % span)
    encoded = len(raw).to_bytes(8, "little") + raw
    return patched_envelope(envelope, envelope_offset, encoded)


# ---------------------------------------------------------------------------
# Control runner
# ---------------------------------------------------------------------------


def _no_core_dumps() -> None:
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def run_load(binary: str, out_dir: str, seed: int, max_cycles: int,
             program: str, program_index: int, snapshot: str,
             replay_args=None) -> subprocess.CompletedProcess:
    """One fresh process with the exact identity argv the replay controller
    uses, loading the given snapshot file."""
    os.makedirs(out_dir, exist_ok=True)
    cmd = [binary, "--case", CASE, "--out", out_dir, "--seed", str(seed),
           "--max-cycles", str(max_cycles),
           "--checkpoint-load", snapshot,
           "--checkpoint-program", program,
           "--checkpoint-index", str(program_index)]
    cmd += list(replay_args or [])
    try:
        return subprocess.run(cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=RUN_TIMEOUT_SECONDS,
                              preexec_fn=_no_core_dumps)
    except subprocess.TimeoutExpired as exc:
        return subprocess.CompletedProcess(
            cmd, returncode=None,
            stdout=(exc.stdout or b"") + b"\n[controls] timed out after %ds"
            % RUN_TIMEOUT_SECONDS)


def observed_result(result: subprocess.CompletedProcess, log: str) -> dict:
    observed = {
        "exit": result.returncode,
        "resumed_seen": RESUMED_MARKER in log,
    }
    if result.returncode is not None and result.returncode < 0:
        observed["signal"] = -result.returncode
    for line in log.splitlines():
        if line.startswith("RESULT"):
            observed["result_line"] = line
            break
    return observed


def caught_check(expected_refusal: str, observed: dict, log: str) -> tuple:
    """A control is caught only when the run exited nonzero, named the exact
    expected refusal, and never resumed. A timeout (exit None) or a signal
    death without the explicit refusal text is NOT caught; the truncated
    native format may only abort together with its explicit Verilator
    read/signature error, which the refusal-text requirement enforces."""
    if observed["exit"] is None:
        return False, "timed out"
    if observed["exit"] == 0:
        return False, "exited 0"
    if observed["resumed_seen"]:
        return False, "printed the resumed marker"
    if expected_refusal not in log:
        return False, "refusal text not printed"
    if observed["exit"] < 0 and "signal" in observed:
        return True, "named the refusal but died on signal %d" % observed["signal"]
    return True, "refused"


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------


def run_snapshot_input_controls(binary: str, snapshot_path: str,
                                binary_sha256: str, out_dir: str,
                                replay_args=None) -> dict:
    """Run every snapshot input control against one known-good capture.

    Returns a JSON-serializable record with the decoded envelope identity, one
    entry per control (the actual command, the mutated fixture's sha256, the
    observed exit/named refusal) and the all_caught verdict. The original
    snapshot file is never modified; its bytes are re-hashed afterwards and
    the record attests that they are unchanged.
    """
    actual_binary_sha = controls.sha256_of(binary)
    if actual_binary_sha != binary_sha256:
        return {
            "accepted": False,
            "error": "binary sha256 %s does not match the caller's %s"
                     % (actual_binary_sha, binary_sha256),
            "all_caught": False,
        }

    with open(snapshot_path, "rb") as handle:
        original = handle.read()
    original_sha = hashlib.sha256(original).hexdigest()

    framing = locate_envelope(original)
    envelope = framing["envelope"]
    fields = decode_envelope(envelope)

    program = fields["program"]
    program_index = fields["program_index"]
    seed = fields["seed"]
    max_cycles = fields["max_cycles"]

    os.makedirs(out_dir, exist_ok=True)
    fixture_dir = os.path.join(out_dir, "snapshot_input_controls")
    os.makedirs(fixture_dir, exist_ok=True)

    section_offsets = {s["name"]: s["length_offset"] for s in fields["sections"]}
    build_id_offset = None
    injection_offset = None
    elf_offset = None
    # Recover the string-slot offsets the decoder consumed in order.
    cursor = 8 + 4  # magic + version
    for slot in ("tool_version", "build_id", "injection"):
        length = int.from_bytes(envelope[cursor:cursor + 8], "little")
        if slot == "build_id":
            build_id_offset = cursor
        elif slot == "injection":
            injection_offset = cursor
        cursor += 8 + length
    elf_offset = cursor

    def fixture(name: str, data: bytes) -> tuple:
        path = os.path.join(fixture_dir, name + ".snapshot")
        with open(path, "wb") as handle:
            handle.write(data)
        return path, hashlib.sha256(data).hexdigest()

    # Each control: name, defect description, expected named refusal, builder.
    truncated_native = original[:len(original) // 2]
    wrong_version_env = patched_u32(envelope, fields["version_offset"],
                                    ENVELOPE_VERSION - 1)
    wrong_build_env = patched_string(envelope, build_id_offset,
                                     "0" * len(fields["build_id"]))
    injection = fields["injection"]
    if not injection:
        raise SnapshotFormatError("snapshot injection identity is empty")
    wrong_token = ("X" if injection[0] != "X" else "Y") + injection[1:]
    wrong_injection_env = patched_string(envelope, injection_offset, wrong_token)
    wrong_elf_env = patched_envelope(
        envelope, elf_offset,
        bytes([envelope[elf_offset] ^ 0xFF]) + envelope[elf_offset + 1:elf_offset + 32])
    malformed_boolean_env = patched_envelope(envelope, fields["fab_dyn_offset"],
                                             b"\x02")
    wrong_seed_env = patched_u64(envelope, fields["seed_offset"],
                                 (fields["seed"] + 1) % (1 << 64))
    wrong_budget_env = patched_u64(
        envelope, fields["max_cycles_offset"], (max_cycles + 1) % (1 << 64))
    oversized_outer = rebuild_snapshot(
        framing["prefix"], envelope, framing["suffix"])
    oversized_outer = (oversized_outer[:framing["length_offset"]]
                       + (MAX_ENVELOPE_LENGTH + 1).to_bytes(8, "little")
                       + oversized_outer[framing["length_offset"] + 8:])
    oversized_sections = {}
    for name in ("instruction_port", "data_port", "memory"):
        oversized_sections[name] = rebuild_snapshot(
            framing["prefix"],
            patched_u64(envelope, section_offsets[name], 0xFFFFFFFFFFFFFFFF),
            framing["suffix"])

    control_specs = [
        ("truncated_native_stream",
         "the native file is cut in half, truncating its envelope and trailer",
         lambda: fixture("truncated_native_stream", truncated_native),
         "Can't deserialize; file has wrong end-of-file signature:",
         ["Can't deserialize; file has wrong end-of-file signature:"]),
        ("wrong_envelope_version",
         "the portable envelope declares version 2 instead of 3",
         lambda: fixture("wrong_envelope_version",
                         rebuild_snapshot(framing["prefix"], wrong_version_env,
                                          framing["suffix"])),
         "is not the supported version 3",
         ["snapshot envelope version 2 is not the supported version 3"]),
        ("wrong_build_identity",
         "the snapshot's compiled source/config build id is replaced with a "
         "non-matching one",
         lambda: fixture("wrong_build_identity",
                         rebuild_snapshot(framing["prefix"], wrong_build_env,
                                          framing["suffix"])),
         "source/config/build or injection identity mismatch",
         ["snapshot source/config/build or injection identity mismatch"]),
        ("wrong_injection_identity",
         "the snapshot's compiled injection token is replaced with a token "
         "this binary was not built with",
         lambda: fixture("wrong_injection_identity",
                         rebuild_snapshot(framing["prefix"], wrong_injection_env,
                                          framing["suffix"])),
         "source/config/build or injection identity mismatch",
         ["snapshot source/config/build or injection identity mismatch"]),
        ("wrong_elf_digest",
         "the snapshot's recorded program image hash is flipped",
         lambda: fixture("wrong_elf_digest",
                         rebuild_snapshot(framing["prefix"], wrong_elf_env,
                                          framing["suffix"])),
         "ELF hash mismatch",
         ["snapshot was taken over a different program image (ELF hash mismatch)"]),
        ("malformed_boolean",
         "the dynamic-configuration boolean byte is 2, which the portable "
         "reader refuses outright",
         lambda: fixture("malformed_boolean",
                         rebuild_snapshot(framing["prefix"], malformed_boolean_env,
                                          framing["suffix"])),
         "boolean byte is not 0 or 1",
         ["snapshot envelope header truncated: boolean byte is not 0 or 1"]),
        ("wrong_seed",
         "the snapshot's recorded seed is off by one from this run's",
         lambda: fixture("wrong_seed",
                         rebuild_snapshot(framing["prefix"], wrong_seed_env,
                                          framing["suffix"])),
         "do not match this run's",
         ["snapshot seed/max-cycles ("]),
        ("wrong_budget",
         "the snapshot's recorded cycle budget differs from this run's",
         lambda: fixture("wrong_budget",
                         rebuild_snapshot(framing["prefix"], wrong_budget_env,
                                          framing["suffix"])),
         "do not match this run's",
         ["snapshot seed/max-cycles ("]),
        ("oversized_outer_envelope_length",
         "the length prefix before the envelope exceeds the 1 GiB bound",
         lambda: fixture("oversized_outer_envelope_length", oversized_outer),
         "exceeds the 1073741824 byte bound",
         ["snapshot envelope length 1073741825 exceeds the 1073741824 byte "
          "bound"]),
        ("oversized_instruction_port_section",
         "the instruction-port sub-section length exceeds the envelope",
         lambda: fixture("oversized_instruction_port_section",
                         oversized_sections["instruction_port"]),
         "instruction-port section length is out of bounds",
         ["snapshot instruction-port section length is out of bounds"]),
        ("oversized_data_port_section",
         "the data-port sub-section length exceeds the envelope",
         lambda: fixture("oversized_data_port_section",
                         oversized_sections["data_port"]),
         "data-port section length is out of bounds",
         ["snapshot data-port section length is out of bounds"]),
        ("oversized_memory_section",
         "the memory sub-section length exceeds the envelope",
         lambda: fixture("oversized_memory_section",
                         oversized_sections["memory"]),
         "memory section length is out of bounds",
         ["snapshot memory section length is out of bounds"]),
    ]

    control_records = []
    all_caught = True
    for name, defect, build, expected_refusal, accepted_refusals in control_specs:
        path, mutated_sha = build()
        out = os.path.join(fixture_dir, name + "_out")
        result = run_load(binary, out, seed, max_cycles, program, program_index,
                          path, replay_args)
        log = result.stdout.decode("utf-8", "replace") if result.stdout else ""
        log_path = os.path.join(out, "run.log")
        with open(log_path, "w") as handle:
            handle.write(log)
        observed = observed_result(result, log)
        caught, note = caught_check(expected_refusal, observed, log)
        named = next((text for text in accepted_refusals if text in log), None)
        all_caught = all_caught and caught
        control_records.append({
            "name": name,
            "defect": defect,
            "command": result.args,
            "mutated_snapshot": os.path.relpath(path, REPO_ROOT),
            "mutated_snapshot_sha256": mutated_sha,
            "log": os.path.relpath(log_path, REPO_ROOT),
            "log_sha256": hashlib.sha256(result.stdout or b"").hexdigest(),
            "expected_refusal": expected_refusal,
            "observed": observed,
            "named_refusal": named,
            "caught": caught,
            "note": note,
        })

    with open(snapshot_path, "rb") as handle:
        after = handle.read()
    snapshot_intact = hashlib.sha256(after).hexdigest() == original_sha

    return {
        "accepted": True,
        "case": CASE,
        "binary": binary,
        "binary_sha256": actual_binary_sha,
        "binary_sha256_ok": True,
        "snapshot_path": snapshot_path,
        "original_snapshot_sha256": original_sha,
        "snapshot_intact": snapshot_intact,
        "envelope": {
            "version": fields["version"],
            "tool_version": fields["tool_version"],
            "program": program,
            "program_index": program_index,
            "seed": seed,
            "max_cycles": max_cycles,
            "events": fields["events"],
            "cycle": fields["cycle"],
            "fab_dyn": fields["fab_dyn"],
            "elf_sha256": fields["elf_sha256"],
            "envelope_length": framing["envelope_length"],
            "envelope_length_at": framing["length_offset"],
            "magic_at": framing["magic_offset"],
        },
        "controls": control_records,
        "all_caught": all_caught and snapshot_intact,
    }


def main() -> int:
    """Standalone entry: `python3 tools/mosaic/p0_snapshot_controls.py
    <binary> <snapshot> <binary_sha256> <out_dir>`. The parent's entry point
    is run_snapshot_input_controls; this main only prints the JSON record."""
    if len(sys.argv) != 5:
        print("usage: p0_snapshot_controls.py <binary> <snapshot> "
              "<binary_sha256> <out_dir>", file=sys.stderr)
        return 2
    record = run_snapshot_input_controls(sys.argv[1], sys.argv[2], sys.argv[3],
                                         sys.argv[4])
    with open(os.path.join(out_dir := sys.argv[4], "snapshot_input_controls.json"),
              "w") as handle:
        json.dump(record, handle, indent=1)
    print(json.dumps({"all_caught": record["all_caught"],
                      "controls": len(record["controls"])}))
    return 0 if record["all_caught"] else 1


if __name__ == "__main__":
    sys.exit(main())
