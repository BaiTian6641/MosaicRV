"""Record/check flow for the 64-program vector consumer corpus.

    python3 tools/host_oracle.py --record --vector
    python3 tools/host_oracle.py --all --vector
    python3 tools/host_oracle.py --check-golden-only --vector

--record --vector generates under tests/programs/vec/generated/ (or --vec-dir):

    src/<name>.S        self-checking program in the style of
                        tests/programs/vec/src (vec.h macros, TOHOST
                        protocol, exp arrays from the oracle)
    inputs/<name>.json  the declared inputs of that program
    golden/<name>.json  the oracle-derived expectations: signature words,
                        defined result blocks, agnostic regions with
                        reasons, captured architectural state, traps
    manifest.json       the program/source/input/golden bindings and the
                        exact build/run/check commands
    Makefile            build rules mirroring tests/programs/vec/Makefile

The 19 shipped programs and their goldens are never touched: every write
lands inside --vec-dir, and the record refuses to run with --vec-dir inside
tools/ (this lane never writes its own outputs into the tool tree).

Programs are generated only by --record; definitions alone (vec_corpus.py)
never write anything.
"""

from __future__ import annotations

import json
import os

from mosaic.vec_oracle import OracleError

CSR_NAMES = {"vstart": 0x008, "vxsat": 0x009, "vxrm": 0x00A,
             "vcsr": 0x00F, "vl": 0xC20, "vtype": 0xC21}
SEW_CODE = {8: 0, 16: 1, 32: 2, 64: 3}
LMUL_NAME = {0: "m1", 1: "m2", 2: "m4", 3: "m8", 5: "mf8", 6: "mf4",
             7: "mf2"}


class RecordError(Exception):
    pass


def _vtypei(defn: dict, step: dict) -> int:
    cfg = defn.get("config", {})
    vma = step.get("vma", cfg.get("vma", 0)) & 1
    vta = step.get("vta", cfg.get("vta", 0)) & 1
    sew = SEW_CODE[step.get("sew", cfg.get("sew", 8))]
    lmul = step.get("lmul", cfg.get("lmul", 0)) & 7
    return (vma << 7) | (vta << 6) | (sew << 3) | lmul


def _region_label(step: dict) -> str:
    if step["region"] == "res":
        return "res+%d" % step.get("offset", 0)
    return step["region"] if not step.get("offset") else \
        "%s+%d" % (step["region"], step["offset"])


def collect_li(defn: dict) -> dict:
    """Values the op stream assigns via li, so .vx operands can reference
    either declared x values or earlier li results."""
    li = dict(defn.get("inputs", {}).get("x", {}))
    for step in defn["ops"]:
        if step.get("op") == "li":
            li[step["x"]] = int(step["value"]) & ((1 << 64) - 1)
    return li


def _asm_operand(li: dict, defn: dict, step: dict) -> list:
    """Lines that materialise the scalar operand of a .vx op."""
    xname = step.get("x")
    if xname is None:
        raise RecordError("%s: .vx op without x operand" % defn["name"])
    if xname not in li:
        raise RecordError("%s: x operand %r not declared" % (defn["name"],
                                                             xname))
    return ["    li      %s, %d" % (xname, li[xname])]


def asm_line(defn: dict, step: dict, li: dict) -> list:
    """One op -> the .S text that runs it (1:1 with the oracle's execution)."""
    op = step.get("op", "")
    if op == "vsetvli":
        vti = _vtypei(defn, step)
        avl = step.get("avl", "vlmax")
        if avl == "vlmax":
            return ["    vsetvli t0, x0, 0x%02x                  "
                    "/* vl = VLMAX */" % vti]
        return ["    li      t0, %d" % int(avl),
                "    vsetvli t1, t0, 0x%02x" % vti]
    if op == "li":
        return ["    li      %s, %d" % (step["x"], int(step["value"]))]
    if op == "csrw":
        csr = CSR_NAMES[step["csr"]]
        return ["    li      t0, %d" % int(step["value"]),
                "    csrw    0x%03X, t0" % csr]
    if op == "csrr":
        csr = CSR_NAMES[step["csr"]]
        return ["    csrr    t0, 0x%03X" % csr,
                "    la      t1, state+%d" % (8 * step["_state_index"]),
                "    sd      t0, 0(t1)"]
    if op.startswith("vle") or op.startswith("vse"):
        suffix = ", v0.t" if step.get("mask") else ""
        return ["    la      t0, %s" % _region_label(step),
                "    %s v%s, (t0)%s" % (op.ljust(8), step.get(
                    "vd", step.get("vs3")), suffix)]
    if op.endswith(".vv"):
        line = "%s v%d, v%d, v%d" % (op, step["vd"], step["vs2"],
                                     step["vs1"])
    elif op.endswith(".vx"):
        lines = _asm_operand(li, defn, step)
        tail = "    %s v%d, v%d, %s" % (op, step["vd"], step["vs2"],
                                        step["x"])
        if step.get("mask"):
            tail += ", v0.t"
        lines.append(tail)
        return lines
    elif op.endswith(".vi"):
        line = "%s v%d, v%d, %d" % (op, step["vd"], step["vs2"],
                                    step["imm"])
    elif op.endswith(".mm"):
        line = "%s v%d, v%d, v%d" % (op, step["vd"], step["vs2"],
                                     step["vs1"])
    elif op.endswith(".vs"):
        line = "%s v%d, v%d, v%d" % (op, step["vd"], step["vs2"],
                                     step["vs1"])
    elif op in ("vmsbf.m", "vmsif.m", "vmsof.m"):
        line = "%s v%d, v%d" % (op, step["vd"], step["vs2"])
    elif op == "vcompress.vm":
        line = "vcompress.vm v%d, v%d, v0" % (step["vd"], step["vs2"])
    else:
        raise RecordError("cannot emit op %r" % op)
    if step.get("mask"):
        line += ", v0.t"
    return ["    " + line]


def _policy_check_lines(run, idx: int, entry: dict) -> list:
    """Code verifying one legal-choice region.

    Whole element (vta/vma agnostic on element lanes): the stored element
    must be the retained old value, all-ones, or -- where the definition
    makes the computed value provably one of those two -- they coincide.
    Mask byte (mask-producing destination tail, per bit): each bit may hold
    the retained old bit, 1, or the value the mask-producing operation
    would have calculated with vl = VLMAX (v-spec.adoc L452-456, pin
    3570f998).  A bit violates that iff it is 0 while both the retained old
    bit and the computed bit are 1, so the byte test is (~b & old & c) == 0
    -- a third value fails with the check index and byte offset."""
    off = entry["offset"]
    esize = entry["esize"]
    old = int.from_bytes(bytes.fromhex(entry["old"]), "little")
    ones = (1 << (8 * esize)) - 1
    ok = ".Lpol%d" % idx
    if entry["why"] == "mask-policy" and esize == 1:
        comp = int.from_bytes(bytes.fromhex(entry.get("comp", "00")), "little")
        return [
            "    la      t0, res+%d" % off,
            "    lbu     t2, 0(t0)",
            "    not     t2, t2",
            "    li      t3, %d" % old,
            "    and     t2, t2, t3",
            "    li      t3, %d" % comp,
            "    and     t2, t2, t3",
            "    beqz    t2, %s" % ok,
            "    li      a0, %d" % idx,
            "    li      a1, %d" % (off + 1),
            "    j       vec_fail",
            "%s:" % ok,
            "",
        ]
    load = {1: "lbu", 2: "lhu", 4: "lwu", 8: "ld"}[esize]
    return [
        "    la      t0, res+%d" % off,
        "    %s t2, 0(t0)" % load,
        "    li      t3, %d" % old,
        "    beq     t2, t3, %s" % ok,
        "    li      t3, %d" % ones,
        "    beq     t2, t3, %s" % ok,
        "    li      a0, %d" % idx,
        "    li      a1, %d" % (off + 1),
        "    j       vec_fail",
        "%s:" % ok,
        "",
    ]


def emit_source(defn: dict, run, blocks) -> str:
    """The .S text for one definition."""
    cfg = defn.get("config", {})
    name = defn["name"]
    lines = []
    ap = lines.append
    ap("/* %s.S -- generated by tools/host_oracle.py --record --vector." % name)
    ap(" *")
    ap(" * %s" % defn["title"])
    ap(" *")
    ap(" * Capability: %s.  VLEN = 128, ELEN = 64." % defn["family"])
    ap(" * Configuration: vsetvli 0x%02x (SEW = %d, LMUL = %s%s%s); the"
       % ((SEW_CODE[cfg.get("sew", 8)] << 3) | (cfg.get("lmul", 0) & 7) |
          ((cfg.get("vta", 0) & 1) << 6) | ((cfg.get("vma", 0) & 1) << 7),
          cfg.get("sew", 8),
          LMUL_NAME.get(cfg.get("lmul", 0) & 7, "?"),
          ", vta = %d" % cfg.get("vta", 0) if cfg.get("vta", 0) else "",
          ", vma = %d" % cfg.get("vma", 0) if cfg.get("vma", 0) else ""))
    ap(" * oracle derived every expected constant below independently of the")
    ap(" * DUT.  Covers: %s." % ", ".join(defn["covers"]))
    ap(" *")
    ap(" * Derivation (from the declared inputs, per the RVV 1.0 spec):")
    for line in run.derivation:
        ap(" *   %s" % line)
    ap(" *")
    if run.policy:
        ap(" * Legal-choice verification (tail/mask agnostic elements are")
        ap(" * NOT skipped): each stored agnostic element must hold a value")
        ap(" * the norm permits -- retained old or all-ones whole element;")
        ap(" * a mask-producing tail byte per bit: retained old, 1, or the")
        ap(" * value the operation would have calculated at vl = VLMAX")
        ap(" * (v-spec.adoc L452-456, pin 3570f998).  Anything else fails")
        ap(" * the run:")
        for entry in run.policy:
            if entry["why"] == "mask-policy":
                ap(" *   res+%d (1 byte, %s): per-bit legal = {old=0x%s,"
                   % (entry["offset"], entry["why"], entry["old"]))
                ap(" *      computed=0x%s, 1}"
                   % entry.get("comp", "00"))
            else:
                ap(" *   res+%d (%d byte(s), %s): legal = {0x%s, all-ones}"
                   % (entry["offset"], entry["count"], entry["why"],
                      entry["old"]))
    if run.fill:
        ap(" * Unstored result bytes (%s) are .bss fill, not computed"
          % ", ".join(str(g["offset"]) for g in run.fill))
        ap(" * values: excluded from every check and from the signature.")
    if not run.policy and not run.fill:
        ap(" * Every stored byte is architecturally defined; no agnostic")
        ap(" * ranges exist in this program.")
    ap(" *")
    ap(" * Result layout: res+%d .. +%d, checked as %d block(s); state in"
       % (blocks[0]["offset"],
          blocks[-1]["offset"] + len(blocks[-1]["bytes"]) // 2 - 1,
          len(blocks)))
    ap(" * `state` (%d CSR word(s)), checked the same way." % len(run.state))
    ap(" */")
    ap("")
    ap('#include "vec.h"')
    ap("")
    ap("    .section .text, \"ax\", @progbits")
    ap("    .balign 4")
    ap("    .globl  main")
    ap("    .type   main, @function")
    ap("main:")
    li = collect_li(defn)
    for step in defn["ops"]:
        for line in asm_line(defn, step, li):
            ap(line)
    ap("")
    ap("    fence   rw, rw")
    idx = 0
    exp_off = 0
    for block in blocks:
        idx += 1
        n = len(block["bytes"]) // 2
        ap("    VEC_CHECK res+%d, exp+%d, %d, %d"
           % (block["offset"], exp_off, n, idx))
        exp_off += n
    for entry in run.policy:
        idx += 1
        lines.extend(_policy_check_lines(run, idx, entry))
    for i in range(len(run.state)):
        idx += 1
        ap("    VEC_CHECK state+%d, exp+%d, 8, %d"
           % (8 * i, exp_off, idx))
        exp_off += 8
    ap("    VEC_PASS")
    ap("    .size   main, . - main")
    ap("")
    ap("    .section .rodata, \"a\", @progbits")
    ap("    .balign 8")
    for rname in sorted(defn.get("inputs", {}).get("regions", {})):
        seed = defn["inputs"]["regions"][rname]
        ap("%s:" % rname)
        for i in range(0, len(seed), 8):
            ap("    .byte  " + ", ".join("0x%02x" % b for b in seed[i:i + 8]))
    ap("")
    ap("exp:")
    for block in blocks:
        data = bytes.fromhex(block["bytes"])
        ap("    /* res+%d, %d byte(s) */" % (block["offset"], len(data)))
        for i in range(0, len(data), 8):
            ap("    .byte  " + ", ".join("0x%02x" % b for b in data[i:i + 8]))
    state_order = list(run.state)
    if state_order:
        ap("    /* captured state: %s */" % ", ".join(state_order))
        blob = b"".join(
            int(run.state[k]).to_bytes(8, "little") for k in state_order)
        for i in range(0, len(blob), 8):
            ap("    .byte  " + ", ".join("0x%02x" % b for b in blob[i:i + 8]))
    ap("")
    ap("    .section .bss, \"aw\", @nobits")
    ap("    .balign 8")
    ap("res:")
    ap("    .space  %d, 0" % defn.get("res_bytes", 0))
    if state_order:
        ap("state:")
        ap("    .space  %d, 0" % (8 * len(state_order)))
    ap("")
    return "\n".join(lines)


def _assign_state_indices(defn: dict) -> int:
    idx = 0
    for step in defn["ops"]:
        if step.get("op") == "csrr":
            step["_state_index"] = idx
            idx += 1
    return idx


def program_case(defn: dict) -> dict:
    """Oracle execution + signature for one definition.  Refusals name the
    program and the underlying reason (unsupported op, illegal condition)."""
    import mosaic.vec_oracle as vec_oracle
    name = defn["name"]
    try:
        run = vec_oracle.run_program(defn)
    except vec_oracle.OracleError as exc:
        raise RecordError("%s: refused: %s" % (name, exc)) from exc
    if run.traps:
        raise RecordError("%s: would trap %s; the recorded corpus must be "
                          "trap-free" % (name, run.traps))
    blocks = run.defined_blocks()
    if not blocks:
        raise RecordError("%s: no defined result bytes" % name)
    sig = vec_oracle.signature_words(defn, run)
    if len(set(sig)) < 2:
        raise RecordError("%s: all four signature words are equal" % name)
    return {"defn": defn, "run": run, "blocks": blocks, "sig": sig}


def golden_document(case: dict) -> dict:
    run = case["run"]
    return {
        "program": case["defn"]["name"],
        "input": 0,
        "sig": ["0x%016x" % w for w in case["sig"]],
        "defined_blocks": case["blocks"],
        "policy": run.policy,
        "fill": run.fill,
        "state": {k: int(v) for k, v in run.state.items()},
        "traps": run.traps,
        "vl": run.config_log[0]["vl"] if run.config_log else 0,
        "vlmax": run.config_log[0]["vlmax"] if run.config_log else 0,
        "vtype": run.config_log[0]["vtype"] if run.config_log else 0,
        "derivation": run.derivation,
        "source_of_truth": "tools/mosaic/vec_oracle.py run_program",
    }


def inputs_document(defn: dict) -> dict:
    inputs = defn.get("inputs", {})
    return {
        "program": defn["name"],
        "config": defn.get("config", {}),
        "regions": inputs.get("regions", {}),
        "x": inputs.get("x", {}),
        "vxrm": inputs.get("vxrm"),
    }


MAKEFILE = """# generated/Makefile -- generated by tools/host_oracle.py --record --vector.
#
# Builds the 64 generated consumer programs with the same toolchain rules as
# tests/programs/vec/Makefile, reusing that directory's crt0.S, vec.h and
# linker script.  The ELFs land in generated/build/.

PYTHON  ?= python3
CROSS   ?= riscv64-elf-
CC      := $(CROSS)gcc
OBJDUMP := $(CROSS)objdump
READELF := $(CROSS)readelf

ARCHFLAGS := -march=rv64imv_zicsr_zifencei -mabi=lp64 -mcmodel=medany
INCLUDES  := -I .. -I ../../src

CFLAGS := $(ARCHFLAGS) -nostdlib -nostartfiles -ffreestanding -fno-builtin \\
          -fno-pic -mno-relax -fno-asynchronous-unwind-tables \\
          -fno-stack-protector -fno-common $(INCLUDES) -Wall -Wa,--fatal-warnings

LDSCRIPT := ../vec_selfcheck.ld
LDFLAGS  := $(ARCHFLAGS) -nostdlib -nostartfiles \\
            -Wl,--no-relax -Wl,--build-id=none \\
            -Wl,-T,$(LDSCRIPT) -Wl,--fatal-warnings -Wl,--no-warn-rwx-segments

SRCDIR   := src
BUILDDIR := build

PROGRAMS := %s

ELFS := $(addprefix $(BUILDDIR)/,$(addsuffix .elf,$(PROGRAMS)))

.PHONY: all dis clean
.DELETE_ON_ERROR:
.SECONDARY:

all: $(ELFS)

$(BUILDDIR)/%%.o: $(SRCDIR)/%%.S ../vec.h ../crt0.S $(LDSCRIPT)
\t@mkdir -p $(BUILDDIR)
\t$(CC) $(CFLAGS) -c $< -o $@

$(BUILDDIR)/crt0.o: ../crt0.S ../vec.h $(LDSCRIPT)
\t@mkdir -p $(BUILDDIR)
\t$(CC) $(CFLAGS) -c $< -o $@

$(BUILDDIR)/%%.elf: $(BUILDDIR)/%%.o $(BUILDDIR)/crt0.o $(LDSCRIPT)
\t$(CC) $(LDFLAGS) -o $@ $(BUILDDIR)/$*.o $(BUILDDIR)/crt0.o

dis: $(ELFS)
\t@for elf in $(ELFS); do \\
\t    echo "--- $$elf ---"; \\
\t    $(OBJDUMP) -d --no-show-raw-insn $$elf | sed -n '/<_start>:/,/^$$/p'; \\
\tdone

clean:
\trm -rf $(BUILDDIR)
"""


def _write(path: str, text: str, root: str) -> None:
    """Write only inside the generated tree, never outside it."""
    full = os.path.realpath(path)
    root = os.path.realpath(root)
    if not full.startswith(root + os.sep):
        raise RecordError("refusing to write %s outside %s" % (path, root))
    directory = os.path.dirname(full)
    if directory and not os.path.isdir(directory):
        os.makedirs(directory)
    with open(full, "w") as handle:
        handle.write(text)


def record(vec_dir: str) -> int:
    from mosaic import vec_corpus
    here = os.path.dirname(os.path.abspath(__file__))       # tools/mosaic
    tools = os.path.dirname(here)
    if os.path.realpath(vec_dir).startswith(os.path.realpath(tools) + os.sep):
        raise RecordError("--vec-dir must not live inside tools/")
    programs = vec_corpus.PROGRAMS()
    _, errors = vec_corpus.validate(programs)
    if errors:
        raise RecordError("corpus rejected: " + "; ".join(errors))
    cases = []
    for defn in programs:
        _assign_state_indices(defn)
        try:
            cases.append(program_case(defn))
        except OracleError as exc:
            raise RecordError("%s: refused: %s" % (defn["name"], exc))
    if len(cases) != 64:
        raise RecordError("expected 64 programs, computed %d" % len(cases))
    seen = {}
    for case in cases:
        key = tuple(case["sig"])
        if key in seen:
            raise RecordError("%s and %s have identical signatures"
                              % (seen[key], case["defn"]["name"]))
        seen[key] = case["defn"]["name"]
    os.makedirs(vec_dir, exist_ok=True)
    entries = []
    for case in cases:
        name = case["defn"]["name"]
        source = os.path.join(vec_dir, "src", name + ".S")
        inputs_path = os.path.join(vec_dir, "inputs", name + ".json")
        golden_path = os.path.join(vec_dir, "golden", name + ".json")
        _write(source, emit_source(case["defn"], case["run"],
                                   case["blocks"]), vec_dir)
        _write(inputs_path, json.dumps(inputs_document(case["defn"]),
                                       indent=2, sort_keys=True) + "\n",
               vec_dir)
        _write(golden_path, json.dumps(golden_document(case),
                                       indent=2, sort_keys=True) + "\n",
               vec_dir)
        entries.append({
            "name": name,
            "family": case["defn"]["family"],
            "covers": case["defn"]["covers"],
            "sew": case["defn"]["config"]["sew"],
            "lmul": case["defn"]["config"]["lmul"],
            "vl": case["run"].config_log[0]["vl"],
            "source": os.path.relpath(source, vec_dir),
            "inputs": os.path.relpath(inputs_path, vec_dir),
            "golden": os.path.relpath(golden_path, vec_dir),
            "sig": ["0x%016x" % w for w in case["sig"]],
        })
    names = " \\\n            ".join(e["name"] for e in entries)
    _write(os.path.join(vec_dir, "Makefile"), MAKEFILE % names, vec_dir)
    def _rel(path: str) -> str:
        repo = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        real = os.path.realpath(path)
        if real.startswith(os.path.realpath(repo) + os.sep):
            return os.path.relpath(real, os.path.realpath(repo))
        return path
    manifest = {
        "schema_version": 1,
        "corpus": "vec-consumer-64",
        "generated_by": "python3 tools/host_oracle.py --record --vector",
        "source_of_truth": ["tools/mosaic/vec_corpus.py",
                            "tools/mosaic/vec_oracle.py"],
        "profile": "p2",
        "isa": "rv64imv_zicsr_zifencei",
        "vlen": 128,
        "elen": 64,
        "program_count": len(entries),
        "protocol": {
            "tohost_pass": 1,
            "tohost_fail_nonzero_bit0_clear": 2,
            "status_symbol": "vec_status",
            "check": "VEC_CHECK got, want, nbytes, index (vec.h)",
            "expected_values": "exp label inside each generated .S",
            "state_area": "8 bytes per captured CSR, checked like results",
            "legal_choice": "agnostic elements verified against {retained "
                            "old, all-ones}; mask tails additionally permit "
                            "computed-at-VLMAX bits; constraints in policy[]",
            "signature": "4 digest words per program over defined bytes, "
                         "state trajectory+traps, inputs, identity; "
                         "choice-dependent policy bytes are never hashed",
        },
        "commands": {
            "record": "python3 tools/host_oracle.py --record --vector",
            "build": "make -C %s all" % _rel(vec_dir),
            "check": "python3 tools/host_oracle.py --check-golden-only --vector"
                     " --vec-dir %s" % _rel(vec_dir),
            "build_case_driver": "python3 tools/run_unit.py --case "
                                 "vec.selfcheck_corpus --profile p2",
        },
        "consumer_abi": {
            "case": "vec.selfcheck_corpus",
            "driver": "sim/unit/tb_core_vecselfcheck.cpp",
            "driver_flags": [
                "--vec-dir %s/build" % _rel(vec_dir),
                "--programs %s" % ",".join(e["name"] for e in entries),
            ],
            "pass_condition": "every program reaches vec_status == 1 and "
                              "TOHOST == 1; a mismatch names check index and "
                              "the first differing byte offset",
        },
        "programs": entries,
    }
    _write(os.path.join(vec_dir, "manifest.json"),
           json.dumps(manifest, indent=2, sort_keys=True) + "\n", vec_dir)
    print("recorded %d program(s) under %s" % (len(entries), vec_dir))
    print("build:  make -C %s all" % vec_dir)
    print("check:  python3 tools/host_oracle.py --check-golden-only --vector "
          "--vec-dir %s" % vec_dir)
    return 0


def check(vec_dir: str) -> int:
    from mosaic import vec_corpus
    manifest_path = os.path.join(vec_dir, "manifest.json")
    if not os.path.exists(manifest_path):
        print("no manifest at %s; run --record --vector" % manifest_path)
        return 1
    with open(manifest_path) as handle:
        manifest = json.load(handle)
    failures = []
    programs = {d["name"]: d for d in vec_corpus.PROGRAMS()}
    declared = manifest["programs"]
    if manifest.get("program_count") != 64 or len(declared) != 64:
        failures.append("manifest declares %s program(s), expected 64"
                        % manifest.get("program_count"))
    for entry in declared:
        name = entry["name"]
        if name not in programs:
            failures.append("manifest program %r has no definition" % name)
            continue
        defn = programs[name]
        _assign_state_indices(defn)
        try:
            case = program_case(defn)
        except RecordError as exc:
            failures.append(str(exc))
            continue
        golden_path = os.path.join(vec_dir, entry["golden"])
        with open(golden_path) as handle:
            golden = json.load(handle)
        want = ["0x%016x" % w for w in case["sig"]]
        if golden["sig"] != want:
            for slot, (got, exp) in enumerate(zip(want, golden["sig"])):
                if got != exp:
                    failures.append("%s sig%d: oracle %s, golden %s"
                                    % (name, slot, got, exp))
        if golden["defined_blocks"] != case["blocks"]:
            failures.append("%s: defined result blocks differ from golden"
                            % name)
        if golden["policy"] != case["run"].policy:
            failures.append("%s: legal-choice constraints differ from golden"
                            % name)
        if golden["fill"] != case["run"].fill:
            failures.append("%s: .bss-fill regions differ from golden" % name)
        if golden["state"] != {k: int(v) for k, v in
                               case["run"].state.items()}:
            failures.append("%s: captured state differs from golden" % name)
        if golden["traps"] != case["run"].traps:
            failures.append("%s: traps differ from golden" % name)
    if failures:
        print("=== vector golden check FAILED (%d) ===" % len(failures))
        for item in failures:
            print("  %s" % item)
        return 1
    print("oracle agrees with the golden file for all 64 program(s).")
    return 0


def show_all(vec_dir: str = None) -> int:
    from mosaic import vec_corpus
    cases = []
    for defn in vec_corpus.PROGRAMS():
        _assign_state_indices(defn)
        cases.append(program_case(defn))
    print("MosaicRV vector host oracle -- %d expected program signatures"
          % len(cases))
    print("VLEN=128 ELEN=64, sixteen ALU families + unit-stride LSU")
    print()
    header = ("program", "family", "sew", "lmul", "vl", "bytes",
              "sig0", "sig1", "sig2", "sig3", "agn")
    print("%-34s %-8s %3s %4s %3s %5s %-18s %-18s %-18s %-18s %3s" % header)
    for case in cases:
        defn, run = case["defn"], case["run"]
        print("%-34s %-8s %3d m%-3d %3d %5d %-18s %-18s %-18s %-18s %3d"
              % (defn["name"], defn["family"], defn["config"]["sew"],
                 defn["config"]["lmul"], run.config_log[0]["vl"],
                 sum(len(b["bytes"]) for b in case["blocks"]) // 2,
                 *["0x%016x" % w for w in case["sig"]],
                 len(run.policy)))
    print()
    print("%d program(s) computed; every definition's four signature words "
          "derive from defined values." % len(cases))
    return 0
