"""Parser for the pinned Sail RISC-V 0.14.1 execution trace grammar.

This module owns the ONLY accepted record grammar of the Sail lane. It is
derived from the actual trace the pinned model emits with
``--trace-instr --trace-gpr --trace-fpr --trace-csr --trace-mem`` (see
build/vector_fp_slide_sail.log) and from the pinned source at commit
e4b243f4eb5d1ed05bbbc030ad338c2a32c45d72 (c_emulator/riscv_callbacks_log.cpp
is the printer).  Anything the grammar does not cover is a named refusal,
never a skipped line.

Grammar (one record per line):

  instruction header
    [INDEX] [PRIV]: 0xPC (0xINSN)<disasm text>
  register writes (architectural, post-state value)
    xN <- 0xVALUE
    fN <- 0xVALUE
  CSR access (write value is the POST-WRITE state, read value is the value
  returned to rd -- the core event schema's csr_value is the post state, so
  writes compare against csr_value and reads against rd_value)
    CSR name (0xADDR) <- 0xVALUE
    CSR name (0xADDR) -> 0xVALUE
  memory accesses
    mem[X,0xADDR] -> 0xVALUE      instruction fetch (precedes its header)
    mem[R,0xADDR] -> 0xVALUE      load read (width = hex digit count / 2)
    mem[W,0xADDR] <- 0xVALUE      store write (width = hex digit count / 2)

Grouping: every record between one header and the next fetch line belongs to
the earlier instruction; the fetch line immediately before a header is that
instruction's fetch and must carry the header's pc and instruction bits.
Consecutive identical CSR post-writes (the model re-prints mstatus/vstart
while stepping through vector elements) collapse to one record.

Traces end at the declared stop; records after the last instruction are that
instruction's effects. A fetch without a following header, or any line
outside the grammar, is refused.
"""
from __future__ import annotations

import re


class TraceError(Exception):
    """Named refusal with a stable reason string for the run record."""

    def __init__(self, reason, detail):
        super().__init__("%s: %s" % (reason, detail))
        self.reason = reason
        self.detail = detail


_GPR_RE = re.compile(r"^x([0-9]|[12][0-9]|3[01]) <- 0x([0-9a-fA-F]{1,16})$")
_FPR_RE = re.compile(r"^f([0-9]|[12][0-9]|3[01]) <- 0x([0-9a-fA-F]{1,16})$")
_CSR_WRITE_RE = re.compile(
    r"^CSR ([a-z0-9_]+) \(0x([0-9a-fA-F]{1,4})\) <- 0x([0-9a-fA-F]{1,16})$")
_CSR_READ_RE = re.compile(
    r"^CSR ([a-z0-9_]+) \(0x([0-9a-fA-F]{1,4})\) -> 0x([0-9a-fA-F]{1,16})$")
_MEM_RE = re.compile(
    r"^mem\[([XRW]),0x([0-9a-fA-F]{1,16})\] (->|<-) 0x([0-9a-fA-F]{1,16})$")
_HEADER_RE = re.compile(
    r"^\[(\d+)\] \[([A-Za-z]+)\]: 0x([0-9a-fA-F]{1,16}) "
    r"\(0x([0-9a-fA-F]{1,8})\)(?:\s+(.*?))?\s*$")

SUPPORTED_PRIV = "M"


def _mem_record(match, line_no):
    kind_ch, addr_text, arrow, value_text = match.groups()
    if len(value_text) % 2:
        raise TraceError(
            "SAIL_TRACE_AMBIGUOUS_WIDTH",
            "line %d: memory value 0x%s has an odd digit count; the byte "
            "width of the access is not derivable" % (line_no, value_text))
    record = {
        "kind": {"X": "fetch", "R": "mem_r", "W": "mem_w"}[kind_ch],
        "addr": int(addr_text, 16),
        "value": int(value_text, 16),
        "width": len(value_text) // 2,
        "line": line_no,
    }
    expect = {"fetch": "->", "mem_r": "->", "mem_w": "<-"}[record["kind"]]
    if arrow != expect:
        raise TraceError(
            "SAIL_TRACE_UNKNOWN_RECORD",
            "line %d: memory %s record with %r arrow" % (line_no, record["kind"], arrow))
    return record


def _parse_line(line, line_no):
    match = _GPR_RE.match(line)
    if match:
        return {"kind": "gpr", "reg": int(match.group(1)),
                "value": int(match.group(2), 16), "line": line_no}
    match = _FPR_RE.match(line)
    if match:
        return {"kind": "fpr", "reg": int(match.group(1)),
                "value": int(match.group(2), 16), "line": line_no}
    match = _CSR_WRITE_RE.match(line)
    if match:
        return {"kind": "csr_w", "name": match.group(1),
                "addr": int(match.group(2), 16),
                "value": int(match.group(3), 16), "line": line_no}
    match = _CSR_READ_RE.match(line)
    if match:
        return {"kind": "csr_r", "name": match.group(1),
                "addr": int(match.group(2), 16),
                "value": int(match.group(3), 16), "line": line_no}
    match = _MEM_RE.match(line)
    if match:
        return _mem_record(match, line_no)
    match = _HEADER_RE.match(line)
    if match:
        index, priv, pc, insn, disasm = match.groups()
        if len(insn) % 2:
            raise TraceError(
                "SAIL_TRACE_AMBIGUOUS_WIDTH",
                "line %d: instruction encoding 0x%s has an odd digit count"
                % (line_no, insn))
        return {"kind": "header", "index": int(index), "priv": priv,
                "pc": int(pc, 16), "insn": int(insn, 16),
                "insn_len": len(insn) // 2, "disasm": (disasm or "").strip(),
                "line": line_no}
    return None


def _collapse_csr_writes(effects):
    """Collapse consecutive identical CSR post-writes. The model re-prints
    the same (csr, post-value) line while stepping one vector element at a
    time; the post-state is idempotent, so the repeat carries no extra fact.
    Non-consecutive repeats are kept: they are separate architectural
    writes (e.g. vstart returning to 0 after element iteration)."""
    collapsed = []
    for record in effects:
        if (record["kind"] == "csr_w" and collapsed
                and collapsed[-1]["kind"] == "csr_w"
                and collapsed[-1]["addr"] == record["addr"]
                and collapsed[-1]["value"] == record["value"]
                and collapsed[-1]["name"] == record["name"]):
            collapsed[-1]["repeat_count"] += 1
            continue
        collapsed.append(dict(record, repeat_count=1))
    return collapsed


class SailInstruction(dict):
    """One traced instruction: header facts, its fetch, its grouped effects
    (dict key "effects")."""


def parse_sail_trace(text):
    """Parse a full trace into leading platform records + instructions.

    Raises TraceError with a named reason on ANY record outside the grammar,
    any ordering violation, or any priv mode outside SUPPORTED_PRIV."""
    leading = []
    instructions = []
    staged_fetch = None
    effects = []
    seen_header = False

    for line_no, raw in enumerate(text.splitlines(), start=1):
        line = raw.rstrip()
        if not line.strip():
            continue
        record = _parse_line(line, line_no)
        if record is None:
            raise TraceError(
                "SAIL_TRACE_UNKNOWN_RECORD",
                "line %d outside the accepted grammar: %r" % (line_no, line[:200]))
        kind = record["kind"]
        if kind == "header":
            if record["priv"] != SUPPORTED_PRIV:
                raise TraceError(
                    "SAIL_TRACE_PRIV_OUT_OF_SCOPE",
                    "line %d: instruction %d runs in priv %r; the supported "
                    "intersection is %s-mode only"
                    % (line_no, record["index"], record["priv"], SUPPORTED_PRIV))
            if staged_fetch is None:
                raise TraceError(
                    "SAIL_TRACE_FETCH_MISSING",
                    "line %d: header %d has no fetch record"
                    % (line_no, record["index"]))
            fetch, staged_fetch = staged_fetch, None
            if fetch["addr"] != record["pc"] or fetch["value"] != record["insn"]:
                raise TraceError(
                    "SAIL_TRACE_FETCH_MISMATCH",
                    "line %d: fetch mem[X,0x%x] -> 0x%x does not match header "
                    "pc 0x%x insn 0x%x"
                    % (line_no, fetch["addr"], fetch["value"],
                       record["pc"], record["insn"]))
            expected = len(instructions)
            if record["index"] != expected:
                raise TraceError(
                    "SAIL_TRACE_INDEX_SEQUENCE",
                    "line %d: header index %d, expected %d"
                    % (line_no, record["index"], expected))
            if instructions:
                instructions[-1]["effects"] = _collapse_csr_writes(effects)
            instructions.append(SailInstruction(
                index=record["index"], priv=record["priv"], pc=record["pc"],
                insn=record["insn"], insn_len=record["insn_len"],
                disasm=record["disasm"], line=record["line"],
                fetch_line=fetch["line"], effects=[]))
            seen_header = True
            effects = []
            continue
        if kind == "fetch":
            if staged_fetch is not None:
                raise TraceError(
                    "SAIL_TRACE_AMBIGUOUS_FETCH",
                    "line %d: second fetch record before a header" % line_no)
            staged_fetch = record
            continue
        if not seen_header:
            if staged_fetch is not None:
                raise TraceError(
                    "SAIL_TRACE_AMBIGUOUS_RECORD",
                    "line %d: record between the first fetch and its header"
                    % line_no)
            if record["kind"] != "csr_w":
                raise TraceError(
                    "SAIL_TRACE_PLATFORM_INIT_UNEXPECTED",
                    "line %d: %s record before the first instruction header; "
                    "only CSR post-writes (platform init, e.g. mip) are "
                    "accepted there" % (line_no, record["kind"]))
            leading.append(record)
            continue
        effects.append(record)

    if staged_fetch is not None:
        raise TraceError(
            "SAIL_TRACE_TRUNCATED",
            "trace ends with a fetch record at line %d and no header; the "
            "run stopped mid-fetch" % staged_fetch["line"])
    if seen_header:
        instructions[-1]["effects"] = _collapse_csr_writes(effects)
    elif leading:
        raise TraceError(
            "SAIL_TRACE_NO_INSTRUCTIONS",
            "trace carries %d platform records and no instruction" % len(leading))
    for instruction in instructions:
        instruction["effects"] = _collapse_csr_writes(instruction["effects"])
    return {"leading": _collapse_csr_writes(leading),
            "instructions": instructions}
