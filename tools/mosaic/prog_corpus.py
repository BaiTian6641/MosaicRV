"""The programs-v1 workload corpus definitions (12 programs x 3 inputs).

Suite `programs-v1`, task V-074: insertion-sort, heapsort, CRC-32, SHA-256,
linked-list, binary-search, integer matmul, memcpy, overlapping memmove,
finite-state parser, prime-sieve, byte-RLE.  Each program runs exactly three
frozen inputs -- normal, boundary, adversarial -- for the finite denominator
of 36 instances.

This module is the declarative source of truth for the instance inputs.
tools/mosaic/prog_oracle.py derives every expectation from these inputs;
tools/mosaic/prog_emit.py turns the same inputs into the generated C sources
and the record-time manifest.  Nothing here is derived from DUT output.

Instance conventions
  * `a`, `b`, `c` are exact 64-bit words, compiled into each ELF as
    PROG_INPUT0/1/2 and mirrored by the oracle models.
  * `kind` is normal (i0), boundary (i1) or adversarial (i2), in that order.
  * `expect` pins the workload-parameter encoding the instance claims to
    exercise (shape selector, length field, offsets, ...); record-time
    validation decodes the same fields back out of the literal words, so a
    typo in a constant fails the record instead of silently weakening a case.
"""

from __future__ import annotations

MASK64 = (1 << 64) - 1


def _w(name, title, oracle, covers, inputs):
    kinds = [row[0] for row in inputs]
    if kinds != ["normal", "boundary", "adversarial"]:
        raise ValueError("%s: inputs must be normal/boundary/adversarial "
                         "in order, got %r" % (name, kinds))
    return {
        "name": name,
        "title": title,
        "oracle": oracle,
        "covers": covers,
        "inputs": [
            {"kind": kind, "a": a, "b": b, "c": c, "expect": expect}
            for (kind, a, b, c, expect) in inputs
        ],
    }


def PROGRAMS() -> list:
    return [
        _w(
            "w01_insertion_sort",
            "insertion sort of 16 u64 elements; work = element comparisons",
            "w01_insertion_sort",
            ["ADD", "ADDI", "LD/SD", "BLTU", "branches"],
            [
                ("normal",
                 0x0123456789ABCDEF, 0xFEDCBA9876543212, 0x1000,
                 {"shape": 0}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x1003,
                 {"shape": 3}),
                ("adversarial",
                 0xFFFFFFFFFFFFFFFF, 0x0000000000000001, 0x1002,
                 {"shape": 2}),
            ],
        ),
        _w(
            "w02_heapsort",
            "max-heap heapsort of 24 u64 elements; work = sift comparisons",
            "w02_heapsort",
            ["LD/SD", "ADD", "BLTU", "shifts", "JAL/JALR"],
            [
                ("normal",
                 0x8D3FA1C2E4B65709, 0x1F2E3D4C5B6A7988, 0x1000,
                 {"shape": 0}),
                ("boundary",
                 0x8000000000000000, 0x0000000000000000, 0x1003,
                 {"shape": 3}),
                ("adversarial",
                 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF, 0x1002,
                 {"shape": 2}),
            ],
        ),
        _w(
            "w03_crc32",
            "bitwise CRC-32 (reflected 0xEDB88320) over a 64..95-byte "
            "message; work = bits processed",
            "w03_crc32",
            ["XOR", "SRL", "ANDI", "LD", "loop"],
            [
                ("normal",
                 0xDEADBEEFCAFEBABE, 0x1234567890ABCDEF, 0x1000,
                 {"shape": 0, "len_field": 16}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x0001,
                 {"shape": 1, "len_field": 0}),
                ("adversarial",
                 0xFFFFFFFFFFFFFFFF, 0x5555555555555555, 0x1F02,
                 {"shape": 2, "len_field": 31}),
            ],
        ),
        _w(
            "w04_sha256",
            "one-block SHA-256 over a 16..46-byte message (hand "
            "compression, hashlib-checked truth); work = bytes + rounds",
            "w04_sha256",
            ["ADD", "XOR", "SRL/SRA", "ROR-pattern", "LD/LWU"],
            [
                ("normal",
                 0x0FEDCBA987654321, 0xA5A5A5A5A5A5A5A5, 0x0800,
                 {"shape": 0, "len_field": 8}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x0001,
                 {"shape": 1, "len_field": 0}),
                ("adversarial",
                 0xFFFFFFFFFFFFFFFF, 0x0123456789ABCDEF, 0x1E02,
                 {"shape": 2, "len_field": 30}),
            ],
        ),
        _w(
            "w05_linked_list",
            "sorted insert into an index-pool linked list, single deletion "
            "pass ((v&3)==2), traversal; work = comparisons + steps",
            "w05_linked_list",
            ["LD/SD", "ADD", "BEQ", "JALR", "pointer chase"],
            [
                ("normal",
                 0x2468ACE13579BD02, 0x9753186420FECADF, 0x1000,
                 {"shape": 0}),
                ("boundary",
                 0xFFFFFFFFFFFFFFFE, 0x0000000000000000, 0x1003,
                 {"shape": 3}),
                ("adversarial",
                 0xFFFFFFFFFFFFFFFF, 0x0000000000000003, 0x1002,
                 {"shape": 2}),
            ],
        ),
        _w(
            "w06_binary_search",
            "binary search over a 32-entry increasing table; six keys: "
            "first/last/middle present, between/below/above absent; "
            "work = probes",
            "w06_binary_search",
            ["ADDI", "SRL", "BLT", "BGE", "JAL"],
            [
                ("normal",
                 0x1122334455667788, 0x00FFEEDDCCBBAA99, 0x0005,
                 {"mid_index": 13}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x0000,
                 {"mid_index": 8}),
                ("adversarial",
                 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, 0x000F,
                 {"mid_index": 23}),
            ],
        ),
        _w(
            "w07_matmul",
            "4x4 integer matrix multiply mod 2^64; work = non-zero-B "
            "multiply-accumulates",
            "w07_matmul",
            ["MUL", "ADD", "ADDI", "LD/SD", "branches"],
            [
                ("normal",
                 0x0F1E2D3C4B5A6978, 0x96785A4C3B2D1F0E, 0x1000,
                 {"shape": 0}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x1001,
                 {"shape": 1}),
                ("adversarial",
                 0x0000000000000000, 0x0000000000000000, 0x1002,
                 {"shape": 2}),
            ],
        ),
        _w(
            "w08_memcpy",
            "non-overlapping byte copy, possibly unaligned offsets; "
            "in-program identity check; work = bytes copied",
            "w08_memcpy",
            ["LB/SB", "ADDI", "BGEU", "ANDI"],
            [
                ("normal",
                 0x05123456789ABCDE, 0x03EDCBA987654321, 0x2800,
                 {"shape": 0, "len_field": 40, "src_off": 3, "dst_off": 5}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x0001,
                 {"shape": 1, "len_field": 0, "src_off": 0, "dst_off": 0}),
                ("adversarial",
                 0x06FFFFFFFFFFFFFF, 0x07FFFFFFFFFFFFFF, 0x3F02,
                 {"shape": 2, "len_field": 63, "src_off": 7, "dst_off": 6}),
            ],
        ),
        _w(
            "w09_memmove",
            "overlapping memmove inside one buffer: forward overlap, "
            "full-overlap no-op, maximal backward overlap; work = bytes "
            "moved",
            "w09_memmove",
            ["LB/SB", "BLTU", "SUB", "ADDI", "overlap ordering"],
            [
                ("normal",
                 0x7C0FFEC0A5D31B92, 0x0015000000000000, 0x0800,
                 {"shape": 0, "len_field": 8, "shift": 21, "direction": 0}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x0001,
                 {"shape": 1, "len_field": 0, "shift": 0, "direction": 0}),
                ("adversarial",
                 0xFFFFFFFFFFFFFFFF, 0x003F100000000000, 0x1F02,
                 {"shape": 2, "len_field": 31, "shift": 63, "direction": 1}),
            ],
        ),
        _w(
            "w10_fsm_parser",
            "4-state finite-state parser over a 32..63-byte stream; work = "
            "transitions",
            "w10_fsm_parser",
            ["ANDI", "SRLI", "LD", "JAL", "computed branch target"],
            [
                ("normal",
                 0x15AF03C88D92E147, 0x8E3BC91D6A54F207, 0x0800,
                 {"shape": 0, "len_field": 8, "accept_state": 1}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x0001,
                 {"shape": 1, "len_field": 0, "accept_state": 0}),
                ("adversarial",
                 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, 0x1F02,
                 {"shape": 2, "len_field": 31, "accept_state": 3}),
            ],
        ),
        _w(
            "w11_sieve",
            "sieve of Eratosthenes over N = 192 + (a&63); work = "
            "crossing-out stores",
            "w11_sieve",
            ["MUL", "ADD", "BLTU", "LD/SD", "inner/outer loops"],
            [
                ("normal",
                 0x0000000000000008, 0x0DDA0DDA0DDA0DDA, 0x0000000000000000,
                 {"n": 200}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x0000000000000000,
                 {"n": 192}),
                ("adversarial",
                 0xFFFFFFFFFFFFFFFB, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF,
                 {"n": 251}),
            ],
        ),
        _w(
            "w12_rle",
            "byte run-length encode with a 16..31 count cap over an "
            "80-byte stream; work = bytes consumed + pairs",
            "w12_rle",
            ["LB", "SB", "ADDI", "BEQ", "BLTU"],
            [
                ("normal",
                 0x9CE802B71D54A6F3, 0x0050000000000000, 0x0000,
                 {"shape": 0, "cap": 21}),
                ("boundary",
                 0x0000000000000000, 0x0000000000000000, 0x0001,
                 {"shape": 1, "cap": 16}),
                ("adversarial",
                 0x00000000000000FF, 0x00F0000000000000, 0x0003,
                 {"shape": 3, "cap": 31}),
            ],
        ),
    ]


# ---------------------------------------------------------------------------
# validation
# ---------------------------------------------------------------------------

def validate(programs: list) -> list:
    """Structural validation, run before anything is emitted.  Returns a list
    of human-readable errors; empty means the corpus is sound."""
    errors = []
    if len(programs) != 12:
        errors.append("expected 12 programs, got %d" % len(programs))
    names = set()
    for program in programs:
        name = program["name"]
        if name in names:
            errors.append("duplicate program name %r" % name)
        names.add(name)
        if program["oracle"] != name:
            errors.append("%s: oracle must be the same-named model" % name)
        if len(program["inputs"]) != 3:
            errors.append("%s: expected exactly 3 inputs" % name)
        for index, row in enumerate(program["inputs"]):
            word = row.get("expect")
            if not isinstance(word, dict):
                errors.append("%s.i%d: missing expect map" % (name, index))
    _validate_expectations(programs, errors)
    return errors


def _decode_errors(program: dict, index: int, row: dict, got: dict) -> list:
    """Compare an instance's declared `expect` map with the parameters the
    oracle actually decodes out of (a, b, c)."""
    errors = []
    name = program["name"]
    for key, want in row["expect"].items():
        if key not in got:
            errors.append("%s.i%d: no decoded parameter %r (declared %r)"
                          % (name, index, key, want))
        elif got[key] != want:
            errors.append("%s.i%d: %s decodes to %r, declared %r -- the "
                          "constant does not encode the claimed case"
                          % (name, index, key, got[key], want))
    return errors


def _validate_expectations(programs: list, errors: list) -> None:
    for program in programs:
        for index, row in enumerate(program["inputs"]):
            a, b, c = u64_of(row["a"]), u64_of(row["b"]), u64_of(row["c"])
            got = {}
            shape = c & 3
            if program["name"] in ("w01_insertion_sort", "w02_heapsort",
                                   "w05_linked_list", "w07_matmul"):
                got["shape"] = shape
            if program["name"] in ("w03_crc32",):
                got["shape"] = shape
                got["len_field"] = (c >> 8) & 31
            if program["name"] in ("w04_sha256",):
                got["shape"] = shape
                got["len_field"] = (c >> 8) & 31
            if program["name"] in ("w06_binary_search",):
                got["mid_index"] = 8 + (c & 15)
            if program["name"] in ("w08_memcpy",):
                got["shape"] = shape
                got["len_field"] = (c >> 8) & 63
                got["src_off"] = (b >> 56) & 7
                got["dst_off"] = (a >> 56) & 7
            if program["name"] in ("w09_memmove",):
                got["shape"] = shape
                got["len_field"] = (c >> 8) & 31
                got["shift"] = (b >> 48) & 63
                got["direction"] = (b >> 44) & 1
            if program["name"] in ("w10_fsm_parser",):
                got["shape"] = shape
                got["len_field"] = (c >> 8) & 31
                got["accept_state"] = (a >> 56) & 3
            if program["name"] in ("w11_sieve",):
                got["n"] = 192 + (a & 63)
            if program["name"] in ("w12_rle",):
                got["shape"] = shape
                got["cap"] = 16 + ((b >> 52) & 15)
            errors.extend(_decode_errors(program, index, row, got))


def u64_of(value) -> int:
    if isinstance(value, str):
        return int(value, 0) & MASK64
    return int(value) & MASK64
