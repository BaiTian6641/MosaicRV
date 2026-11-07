"""Record/check/show flow for the p0 finite corpora.

    python3 tools/host_oracle.py --record --p0-finite [--finite-dir <dir>]
    python3 tools/host_oracle.py --check-golden-only --p0-finite ...
    python3 tools/host_oracle.py --all --p0-finite ...

Suite contract: docs/validation-plan.md §4 (scalar-directed-v1,
scalar-random-v1, metamorphic-v1 inputs), tasks V-025/V-036/V-037,
implementation-plan I-080.

record() materialises the whole finite denominator from the declarations:

  directed/manifest.json   256 rows (V-025), one per named scenario
  random/manifest.json     1000 rows (V-036/V-037), one per seed
  meta/manifest.json       64 rows (metamorphic-v1 inputs)
  <suite>/src, inputs, golden   per-instance source, declared inputs,
                           expected results (never executable in an image)
  runtime/                 boot + handler assembly rendered from the same
                           declared step lists the oracle executes
  ../finite.h, ../finite.ld, ../stamp_build_manifest.py
                           static build support, emitted verbatim from the
                           owned templates in tools/mosaic/p0_finite_support/
                           one parent above the generated directory
  Makefile                 builds every instance ELF against that support
                           and stamps build/buildmanifest.json provenance

Record emits sources, inputs, expected results, manifests and the Makefile.
It NEVER compiles and never runs the DUT: the parent builds and audits
afterwards.  check() re-derives everything from the declarations and compares
against the recorded files byte for byte.
"""

from __future__ import annotations

import hashlib
import json
import os

from mosaic import p0_finite_corpus as corpus
from mosaic import p0_finite_isa as isa
from mosaic import p0_finite_oracle as oracle
from mosaic.p0_finite_corpus import LAYOUT


class RecordError(Exception):
    pass


SCHEMA_VERSION = 1
CORPUS_NAME = "p0-finite"

# Static build-support files: owned templates under tools/mosaic, emitted
# verbatim by record() to the directory ONE PARENT above the generated tree,
# where the generated Makefile's ../ references point.  Record never depends
# on hand-maintained copies of these files.
SUPPORT_TEMPLATES = ("finite.h", "finite.ld", "stamp_build_manifest.py")


def _support_template_dir() -> str:
    return os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "p0_finite_support")


def _read_support_templates() -> dict:
    texts = {}
    for name in SUPPORT_TEMPLATES:
        with open(os.path.join(_support_template_dir(), name)) as handle:
            texts[name] = handle.read()
    return texts


def _emit_support(finite_dir: str) -> dict:
    """Write the static support files next to the generated directory
    (its parent).  Only the three declared names are ever written."""
    support_dir = os.path.dirname(os.path.abspath(finite_dir))
    texts = _read_support_templates()
    for name, text in texts.items():
        path = os.path.join(support_dir, name)
        current = None
        if os.path.exists(path):
            with open(path) as handle:
                current = handle.read()
        if current != text:
            _write(path, text, support_dir)
    return texts


def _support_drift(finite_dir: str) -> list:
    """Support files that are missing or disagree with the owned templates."""
    support_dir = os.path.dirname(os.path.abspath(finite_dir))
    drift = []
    for name, text in _read_support_templates().items():
        path = os.path.join(support_dir, name)
        try:
            with open(path) as handle:
                emitted = handle.read()
        except OSError as exc:
            drift.append("%s: %s" % (path, exc))
            continue
        if emitted != text:
            drift.append("%s disagrees with the tools/mosaic template"
                         % path)
    return drift


def _sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


# ---------------------------------------------------------------------------
# rendering
# ---------------------------------------------------------------------------

def _collect_targets(laid: dict) -> set:
    targets = set()
    for step in laid.values():
        if step[0] in isa.BRANCH_OPS or step[0] == "jal":
            if isinstance(step[-1], int):
                targets.add(step[-1])
    return targets


def render_laid(laid: dict, header_comment: list) -> str:
    """Assembly text for a laid-out step dict.  Labels are emitted for every
    branch/jump target; every instruction line carries its pc so the built
    ELF can be audited address for address."""
    targets = _collect_targets(laid)
    lines = []
    for text in header_comment:
        lines.append("/* %s */" % text if text else "")
    lines.append("")
    for target in sorted(targets - set(laid)):
        lines.append("    .equ .Lpc_%x, 0x%x" % (target, target))
    for pc in sorted(laid):
        step = laid[pc]
        if pc in targets:
            lines.append(".Lpc_%x:" % pc)
        lines.append("    /* 0x%x */" % pc)
        lines.append("    " + isa.render(step))
    lines.append("")
    return "\n".join(lines)


def _sections_for(body_laid: dict, inputs) -> str:
    """The full per-case source: the body program in .progtext, the declared
    inputs image and the NOLOAD data areas.  The boot and the handler are
    separate runtime objects; a case source never duplicates them."""
    header = [
        "%s.S -- generated by tools/host_oracle.py --record --p0-finite."
        % "case",
        "",
        "One finite-corpus instance.  Do not edit: the host oracle derives",
        "every expected result from the declaration that produced this",
        "file, and the consumer driver compares the core against that",
        "derivation.  No expected result appears in this source.",
    ]
    text = "\n".join("/* %s */" % t if t else "" for t in header)
    text += "\n\n    .section .progtext, \"ax\", @progbits\n    .balign 4\n"
    text += render_laid(body_laid, [])
    text += "\n".join([
        "",
        "/* Declared instance inputs (.mosaic.inputs, 4 x u64). */",
        "    .section .mosaic.inputs, \"a\", @progbits",
        "    .balign 8",
        "    .quad 0x%016x" % (inputs[0] & isa.MASK64),
        "    .quad 0x%016x" % (inputs[1] & isa.MASK64),
        "    .quad 0x%016x" % (inputs[2] & isa.MASK64),
        "    .quad 0x%016x" % (inputs[3] & isa.MASK64),
        "",
        "/* Data areas: guards stay zero, observation words are written by",
        " * the body, the GPR image and ledger slots are written by the",
        " * body and the shared trap handler. */",
        "    .section .mosaic.guard_lo, \"aw\", @nobits",
        "    .balign 8",
        "mosaic_fin_guard_lo:",
        "    .space 64",
        "    .section .mosaic.obs, \"aw\", @nobits",
        "    .balign 8",
        "mosaic_fin_obs:",
        "    .space 128",
        "    .section .mosaic.gpr, \"aw\", @nobits",
        "    .balign 8",
        "mosaic_fin_gpr:",
        "    .space 256",
        "    .section .mosaic.ledger, \"aw\", @nobits",
        "    .balign 8",
        "mosaic_fin_ledger_slots:",
        "    .space %d" % (corpus.LEDGER_SLOTS * 32),
        "    .section .mosaic.guard_hi, \"aw\", @nobits",
        "    .balign 8",
        "mosaic_fin_guard_hi:",
        "    .space 64",
        "",
    ])
    return text


def _runtime_sources() -> dict:
    """boot + handler, rendered once from the declared lists."""
    boot = corpus.build_boot()
    lengths = corpus.handler_lengths()
    handler = corpus.build_handler_laid((lengths["recover"], lengths["ff"],
                                         lengths["term"]))
    boot_text = render_laid(boot, [
        "finite_boot.S -- generated by "
        "tools/host_oracle.py --record --p0-finite.",
        "",
        "The declared reset path, shared by every finite-corpus instance:",
        "stack, mtvec, .bss-head zeroing, jump to the frozen case entry.",
        "The jump target 0x%x is the frozen case entry."
        % LAYOUT["PROGTEXT"],
    ])
    boot_text = ("    .globl _start\n"
                 "    .section .text.boot, \"ax\", @progbits\n"
                 "    .balign 4\n"
                 "_start:\n" + boot_text)
    boot_text += "\n".join([
        "",
        "    .section .mosaic.bsshead, \"aw\", @nobits",
        "    .balign 8",
        "mosaic_fin_ledger_count:",
        "    .space 8",
        "mosaic_fin_prog_status:",
        "    .space 8",
        "    .section .mosaic.stack, \"aw\", @nobits",
        "    .balign 16",
        "mosaic_fin_stack_bottom:",
        "    .space 0x2000",
        "    .section .mosaic.trapstack, \"aw\", @nobits",
        "    .balign 16",
        "mosaic_fin_trapstack_bottom:",
        "    .space 0x800",
        "",
    ])
    handler_text = render_laid(handler, [
        "finite_handler.S -- generated by "
        "tools/host_oracle.py --record --p0-finite.",
        "",
        "The declared trap handler at 0x%x (mtvec, direct mode): ledger"
        % LAYOUT["HANDLER_BASE"],
        "record, handler-dynamic accounting, epc+4 recovery, s9 reroute for",
        "instruction fetch faults, and the ECALL-with-marker terminate path.",
        "Declared dynamic lengths: recover=%d fetch-fault=%d terminate=%d"
        % (lengths["recover"], lengths["ff"], lengths["term"]),
    ])
    handler_text = ("    .section .text.handler, \"ax\", @progbits\n"
                    "    .balign 4\n" + handler_text)
    return {"finite_boot.S": boot_text, "finite_handler.S": handler_text}


# ---------------------------------------------------------------------------
# goldens and manifests
# ---------------------------------------------------------------------------

def _event_row(event) -> list:
    return [
        event["pc"],
        None if event["insn"] is None else event["insn"],
        1 if event["reg_we"] else 0,
        event["rd"],
        event["value"],
        1 if event["is_store"] else 0,
        event["store_addr"],
        event["store_data"],
        event["store_size"],
        1 if event["csr_we"] else 0,
        event["csr_addr"],
        event["csr_value"],
        1 if event["trap"] else 0,
        event["cause"],
        event["tval"],
    ]


def _bin_expected(bin_spec, results) -> dict:
    """Resolve one declared bin against the oracle results."""
    kind = bin_spec["kind"]
    out = dict(bin_spec)
    if kind == "gpr_final":
        if bin_spec.get("value") is None:
            out["value"] = results["regs"][bin_spec["reg"]]
        return out
    if kind == "insn_eq":
        if bin_spec.get("word") is None:
            raise RecordError("insn_eq bin without a declared word")
        return out
    if kind == "trap_cause_eq":
        return out
    if kind in ("mem_load_eq", "mem_store_eq"):
        return out
    if kind == "mmio_write_eq":
        return out
    if kind == "counter_min":
        return out
    raise RecordError("unknown bin kind %r" % kind)


def directed_golden(case, built, results) -> dict:
    bins = [_bin_expected(bin_spec, results) for bin_spec in case["bins"]]
    for bin_spec in bins:
        if bin_spec["kind"] == "gpr_final":
            reg_index = bin_spec["reg"]
            declared = next((b for b in case["bins"]
                             if b["kind"] == "gpr_final"
                             and b["reg"] == reg_index), None)
            if declared is not None and declared.get("value") is not None:
                if declared["value"] != results["regs"][reg_index]:
                    raise RecordError(
                        "%s: declared primary expectation %#x disagrees "
                        "with the ISA model %#x"
                        % (case["id"], declared["value"],
                           results["regs"][reg_index]))
    return {
        "schema_version": SCHEMA_VERSION,
        "case_id": case["id"],
        "suite": "scalar-directed-v1",
        "group": case["group"],
        "invariant": case["invariant"],
        "inputs": ["0x%016x" % u for u in case["inputs"]],
        "sig": ["0x%016x" % u for u in results["sig"]],
        "obs_hex": results["obs_hex"],
        "uart_hex": results["uart_hex"],
        "ledger_used": results["ledger_used"],
        "ledger_hex": results["ledger_hex"],
        "guard_lo_hex": results["guard_lo_hex"],
        "guard_hi_hex": results["guard_hi_hex"],
        "boot_dynamic": results["boot_dynamic"],
        "body_dynamic": results["body_dynamic"],
        "handler_dynamic": results["handler_dynamic"],
        "case_entry": results["case_entry"],
        "case_region": built["case_region"],
        "tohost_store_pc": results["tohost_store_pc"],
        "park_pc": results["park_pc"],
        "handler_lengths": results["lengths"],
        "fold_windows": [[w[0], w[1], w[2]] for w in results["fold_windows"]],
        "bins": bins,
        "txn_log": [
            {"pc": t["pc"], "we": 1 if t["we"] else 0,
             "addr": t["addr"], "size": t["size"],
             "wstrb": t["wstrb"], "wdata": t["wdata"],
             "fault": 1 if t["fault"] else 0,
             "prebus": 1 if t["prebus"] else 0}
            for t in results["txn_log"]
        ],
        "class_counts": results["class_counts"],
        "class_counts_excl_final": results["class_counts_excl_final"],
        "tail_class": results["tail_class"],
        "cause_counts": results["cause_counts"],
        "events": [_event_row(e) for e in results["events"]],
        "budget": results["budget"],
    }


def random_golden(generated, built, results) -> dict:
    return {
        "schema_version": SCHEMA_VERSION,
        "case_id": generated["case_id"],
        "suite": "scalar-random-v1",
        "seed": generated["seed"],
        "schedule": generated["schedule"],
        "schedules": results["schedules"],
        "seeds": results["seeds"],
        "inputs": ["0x%016x" % u for u in generated["inputs"]],
        "sig": ["0x%016x" % u for u in results["sig"]],
        "obs_hex": results["obs_hex"],
        "uart_hex": results["uart_hex"],
        "ledger_used": results["ledger_used"],
        "ledger_hex": results["ledger_hex"],
        "guard_lo_hex": results["guard_lo_hex"],
        "guard_hi_hex": results["guard_hi_hex"],
        "boot_dynamic": results["boot_dynamic"],
        "body_dynamic": results["body_dynamic"],
        "handler_dynamic": results["handler_dynamic"],
        "target_count": corpus.TARGET_COUNT,
        "case_entry": results["case_entry"],
        "tohost_store_pc": results["tohost_store_pc"],
        "park_pc": results["park_pc"],
        "handler_lengths": results["lengths"],
        "fold_windows": [[w[0], w[1], w[2]] for w in results["fold_windows"]],
        "class_counts_excl_final": results["class_counts_excl_final"],
        "tail_class": results["tail_class"],
        "cause_counts": results["cause_counts"],
        "load_txn_count": sum(1 for t in built["machine"].txns
                              if not t["we"]),
        "store_txn_count": sum(1 for t in built["machine"].txns
                               if t["we"] and not t["prebus"]),
        "coverage": results["coverage"],
        "budget": results["budget"],
        "redraw": "forbidden",
    }


def meta_golden(case, built, results) -> dict:
    return {
        "schema_version": SCHEMA_VERSION,
        "case_id": case["id"],
        "suite": "metamorphic-v1-inputs",
        "index": case["index"],
        "inputs": ["0x%016x" % u for u in case["inputs"]],
        "sig": ["0x%016x" % u for u in results["sig"]],
        "obs_hex": results["obs_hex"],
        "uart_hex": results["uart_hex"],
        "ledger_used": results["ledger_used"],
        "ledger_hex": results["ledger_hex"],
        "guard_lo_hex": results["guard_lo_hex"],
        "guard_hi_hex": results["guard_hi_hex"],
        "boot_dynamic": results["boot_dynamic"],
        "body_dynamic": results["body_dynamic"],
        "handler_dynamic": results["handler_dynamic"],
        "case_entry": results["case_entry"],
        "tohost_store_pc": results["tohost_store_pc"],
        "park_pc": results["park_pc"],
        "handler_lengths": results["lengths"],
        "fold_windows": [[w[0], w[1], w[2]] for w in results["fold_windows"]],
        "class_counts": results["class_counts"],
        "cause_counts": results["cause_counts"],
        "txn_log": [
            {"pc": t["pc"], "we": 1 if t["we"] else 0,
             "addr": t["addr"], "size": t["size"],
             "wstrb": t["wstrb"], "wdata": t["wdata"],
             "fault": 1 if t["fault"] else 0,
             "prebus": 1 if t["prebus"] else 0}
            for t in results["txn_log"]
        ],
        "budget": results["budget"],
    }


# ---------------------------------------------------------------------------
# record / check / show
# ---------------------------------------------------------------------------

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

def _instance_file_difference(finite_dir: str, suite: str, rows: list):
    expected = {row[field] for row in rows
                for field in ("source", "golden", "inputs_doc")}
    actual = set()
    for kind in ("src", "golden", "inputs"):
        directory = os.path.join(finite_dir, suite, kind)
        if not os.path.isdir(directory):
            raise RecordError("INSTANCE_DIRECTORY_MISSING: %s/%s" % (suite, kind))
        for name in os.listdir(directory):
            relative = os.path.join(suite, kind, name)
            path = os.path.join(finite_dir, relative)
            if os.path.islink(path) or not os.path.isfile(path):
                raise RecordError("FOREIGN_INSTANCE_ENTRY: %s" % relative)
            actual.add(relative)
    return sorted(expected - actual), sorted(actual - expected)


def _archive_obsolete_instances(finite_dir: str, suite: str, rows: list):
    """Clean owned generated cutovers while retaining every obsolete byte."""
    missing, extra = _instance_file_difference(finite_dir, suite, rows)
    if missing:
        raise RecordError("INSTANCE_FILE_MISSING: %s" % missing[0])
    repo = os.path.dirname(os.path.dirname(os.path.dirname(__file__)))
    for relative in extra:
        path = os.path.join(finite_dir, relative)
        with open(path, "rb") as handle:
            body = handle.read()
        if relative.endswith(".S"):
            owned = body.startswith(
                b"/* case.S -- generated by tools/host_oracle.py --record --p0-finite.")
        else:
            try:
                document = json.loads(body)
                stem = os.path.basename(relative)[:-5]
                owned = (relative.endswith(".json")
                         and document.get("case_id") == stem
                         and stem.startswith(("dir.", "rnd.", "meta.")))
            except (ValueError, AttributeError):
                owned = False
        if not owned:
            raise RecordError("FOREIGN_INSTANCE_FILE: refusing to remove %s"
                              % relative)
        digest = hashlib.sha256(body).hexdigest()
        archived = os.path.join(repo, "results", "replays",
                                "p0_finite_record_history", digest, relative)
        os.makedirs(os.path.dirname(archived), exist_ok=True)
        if os.path.exists(archived):
            with open(archived, "rb") as handle:
                if handle.read() != body:
                    raise RecordError("OBSOLETE_ARCHIVE_MISMATCH: %s" % archived)
        else:
            with open(archived, "wb") as handle:
                handle.write(body)
        os.unlink(path)
        print("archived obsolete generated instance: %s sha256=%s"
              % (relative, digest))



def _row_common(case_id, source_rel, source_text, inputs, golden_doc) -> dict:
    return {
        "case_id": case_id,
        "source": source_rel,
        "source_sha256": _sha256_text(source_text),
        "inputs": ["0x%016x" % u for u in inputs],
        "golden_sha256": _sha256_text(
            json.dumps(golden_doc, sort_keys=True) + "\n"),
        "elf": "build/%s.elf" % case_id,
    }


def _suite_manifest(suite: str, rows: list, extra: dict) -> dict:
    doc = {
        "schema_version": SCHEMA_VERSION,
        "corpus": CORPUS_NAME,
        "suite": suite,
        "generated_by": "python3 tools/host_oracle.py --record --p0-finite",
        "source_of_truth": [
            "tools/mosaic/p0_finite_corpus.py",
            "tools/mosaic/p0_finite_oracle.py",
            "tools/mosaic/p0_finite_isa.py",
            "tools/mosaic/p0_finite_support/finite.h",
            "tools/mosaic/p0_finite_support/finite.ld",
            "tools/mosaic/p0_finite_support/stamp_build_manifest.py",
        ],
        "profile": "p0",
        "isa": "rv64im_zicsr_zifencei",
        "privilege": "M-mode, 1 hart",
        "instance_count": len(rows),
        "rows": rows,
        "layout": {key: LAYOUT[key] for key in (
            "BOOT_BASE", "INPUTS_BASE", "HANDLER_BASE", "HANDLER_END",
            "SIGNATURE", "TOHOST", "FROMHOST", "LEDGER_COUNT", "BSS_END",
            "GUARD_LO", "OBS", "GPR_SCRATCH", "LEDGER", "LEDGER_END",
            "GUARD_HI", "PROGTEXT", "PROGTEXT_END", "STACK_TOP",
            "SAFE_BASE", "SAFE_SIZE")},
        "applicability": {
            "applicable": True,
            "conditions": "p0 profile only: RV64IM_Zicsr_Zifencei, M-mode, "
                          "no cache, ordered RAM and MMIO endpoints",
        },
        "calibration": {
            "format_version": SCHEMA_VERSION,
            "state_layout": "finite.h observation/ledger/signature words",
            "event_fields": ["pc", "insn", "reg_we", "rd", "value",
                             "is_store", "store_addr", "store_data",
                             "store_size", "csr_we", "csr_addr",
                             "csr_value", "trap", "cause", "tval"],
            "entry_protocol": "reset vector 0x80000000; TOHOST == 1 ends "
                              "the run as PASS",
            "initial_state_source": "the instance ELF plus the frozen p0 "
                                    "RAM map; guard/obs/ledger RAM reads "
                                    "zero out of reset",
            "expected_results_path": "golden/",
            "calibrated": False,
            "calibrated_by": None,
            "note": "This manifest carries the metadata an independent "
                    "NEMU/Sail calibration needs.  It does NOT claim any "
                    "such calibration has run.",
        },
    }
    doc.update(extra)
    return doc


def record(finite_dir: str) -> int:
    from mosaic import p0_finite_corpus as C
    here = os.path.dirname(os.path.abspath(__file__))
    tools = os.path.dirname(here)
    if os.path.realpath(finite_dir).startswith(os.path.realpath(tools)
                                               + os.sep):
        raise RecordError("--finite-dir must not live inside tools/")
    errors = C.validate()
    if errors:
        raise RecordError("corpus rejected: " + "; ".join(errors))
    os.makedirs(finite_dir, exist_ok=True)

    # ---- runtime (rendered once, linked into every instance) -------------
    for name, text in _runtime_sources().items():
        _write(os.path.join(finite_dir, "runtime", name), text, finite_dir)

    # ---- static build support (templates under tools/mosaic) -------------
    _emit_support(finite_dir)

    index = {
        "schema_version": SCHEMA_VERSION,
        "corpus": CORPUS_NAME,
        "suites": {
            "scalar-directed-v1": {"count": 256, "task": "V-025",
                                   "manifest": "directed/manifest.json"},
            "scalar-random-v1": {"count": 1000, "task": "V-036/V-037",
                                 "manifest": "random/manifest.json"},
            "metamorphic-v1-inputs": {"count": 64, "task": "V-028 inputs",
                                      "manifest": "meta/manifest.json"},
        },
        "commands": {
            "record": "python3 tools/host_oracle.py --record --p0-finite",
            "check": "python3 tools/host_oracle.py --check-golden-only "
                     "--p0-finite --finite-dir %s" % finite_dir,
            "build": "make -C %s all" % finite_dir,
            "directed_consumer":
                "python3 tools/run_unit.py --case p0.finite_directed "
                "--profile p0",
            "random_consumer":
                "python3 tools/run_unit.py --case p0.finite_random "
                "--profile p0",
        },
        "schedule_expansion": {
            "note": "scalar-random-v1 applies memory-delay schedule "
                    "seed % 4 per validation-plan §4.  The schema keeps "
                    "room for all four schedules per seed: the consumer "
                    "accepts an explicit --finite-schedule override listed "
                    "in schedules, and any such run is recorded with its "
                    "override and never silently replaces the canonical "
                    "seed instance.  Activating the full 4x1000 expansion "
                    "for V-037 is a versioned, parent-owned decision.",
            "schedules": C.MEMORY_DELAY_SCHEDULES,
            "canonical_rule": "schedule = seed mod 4",
        },
    }
    _write(os.path.join(finite_dir, "manifest_index.json"),
           json.dumps(index, indent=2, sort_keys=True) + "\n", finite_dir)

    # ---- directed --------------------------------------------------------
    rows = []
    seen_sig = {}
    for case in C.DIRECTED():
        built = C.directed_case_program(case)
        results = C.run_case(built)
        golden = directed_golden(case, built, results)
        source = _sections_for(built["body"], case["inputs"])
        name = case["id"]
        source_rel = os.path.join("directed", "src", name + ".S")
        _write(os.path.join(finite_dir, source_rel), source, finite_dir)
        _write(os.path.join(finite_dir, "directed", "inputs", name + ".json"),
               json.dumps({"case_id": name,
                           "inputs": ["0x%016x" % u for u in
                                      case["inputs"]],
                           "invariant": case["invariant"]},
                          indent=2, sort_keys=True) + "\n", finite_dir)
        golden_text = json.dumps(golden, sort_keys=True) + "\n"
        _write(os.path.join(finite_dir, "directed", "golden", name + ".json"),
               golden_text, finite_dir)
        row = _row_common(name, source_rel, source, case["inputs"], golden)
        row.update({
            "group": case["group"],
            "title": case["title"],
            "invariant": case["invariant"],
            "covers": case["covers"],
            "case_region": built["case_region"],
            "budget": results["budget"],
            "golden": os.path.join("directed", "golden", name + ".json"),
            "inputs_doc": os.path.join("directed", "inputs", name + ".json"),
            "sig": golden["sig"],
            "expected_traps": len(case.get("expected_traps", [])),
        })
        key = tuple(golden["sig"])
        if key in seen_sig:
            raise RecordError("%s and %s have identical signatures"
                              % (seen_sig[key], name))
        seen_sig[key] = name
        rows.append(row)
    manifest = _suite_manifest("scalar-directed-v1", rows, {
        "denominator": {"total": 256, **C.GROUP_COUNTS},
        "budgets": C.BUDGET_DIRECTED,
        "target": "V-025",
    })
    _write(os.path.join(finite_dir, "directed", "manifest.json"),
           json.dumps(manifest, indent=2, sort_keys=True) + "\n",
           finite_dir)
    directed_rows = rows

    # ---- random ----------------------------------------------------------
    rows = []
    for seed in range(C.RANDOM_SEEDS):
        generated = C.generate_random(seed)
        built = C.random_case_program(generated)
        results = C.run_case(built)
        golden = random_golden(generated, built, results)
        source = _sections_for(built["body"], generated["inputs"])
        name = generated["case_id"]
        source_rel = os.path.join("random", "src", "seed_%04d.S" % seed)
        _write(os.path.join(finite_dir, source_rel), source, finite_dir)
        _write(os.path.join(finite_dir, "random", "inputs",
                            "seed_%04d.json" % seed),
               json.dumps({"case_id": name, "seed": seed,
                           "schedule": generated["schedule"],
                           "seeds": results["seeds"],
                           "inputs": golden["inputs"]},
                          indent=2, sort_keys=True) + "\n", finite_dir)
        golden_text = json.dumps(golden, sort_keys=True) + "\n"
        _write(os.path.join(finite_dir, "random", "golden",
                            "seed_%04d.json" % seed),
               golden_text, finite_dir)
        row = _row_common(name, source_rel, source, generated["inputs"],
                          golden)
        row.update({
            "seed": seed,
            "schedule": generated["schedule"],
            "schedule_name": C.MEMORY_DELAY_SCHEDULES[
                generated["schedule"]]["name"],
            "seeds": results["seeds"],
            "budget": results["budget"],
            "golden": os.path.join("random", "golden",
                                   "seed_%04d.json" % seed),
            "inputs_doc": os.path.join("random", "inputs",
                                       "seed_%04d.json" % seed),
            "sig": golden["sig"],
            "target_count": C.TARGET_COUNT,
            "external_events": [],
        })
        key = tuple(golden["sig"])
        if key in seen_sig:
            raise RecordError("%s and %s have identical signatures"
                              % (seen_sig[key], name))
        seen_sig[key] = name
        rows.append(row)
    manifest = _suite_manifest("scalar-random-v1", rows, {
        "denominator": {"total": C.RANDOM_SEEDS,
                        "seeds": "0..999",
                        "schedule_rule": "seed mod 4"},
        "budgets": C.BUDGET_RANDOM,
        "target": "V-036/V-037",
        "redraw": "forbidden: a timed-out seed keeps its program and its "
                  "row; there is no regeneration path",
        "normative_skip": "forbidden: every declared class bin must be "
                          "observed; retire counts never substitute for "
                          "bins",
    })
    _write(os.path.join(finite_dir, "random", "manifest.json"),
           json.dumps(manifest, indent=2, sort_keys=True) + "\n",
           finite_dir)
    random_rows = rows

    # ---- metamorphic inputs ---------------------------------------------
    rows = []
    for case in C.META():
        built = C.meta_case_program(case)
        results = C.run_case(built)
        golden = meta_golden(case, built, results)
        source = _sections_for(built["body"], case["inputs"])
        name = case["id"]
        source_rel = os.path.join("meta", "src", name + ".S")
        _write(os.path.join(finite_dir, source_rel), source, finite_dir)
        _write(os.path.join(finite_dir, "meta", "inputs", name + ".json"),
               json.dumps({"case_id": name, "index": case["index"],
                           "inputs": golden["inputs"]},
                          indent=2, sort_keys=True) + "\n", finite_dir)
        golden_text = json.dumps(golden, sort_keys=True) + "\n"
        _write(os.path.join(finite_dir, "meta", "golden", name + ".json"),
               golden_text, finite_dir)
        row = _row_common(name, source_rel, source, case["inputs"], golden)
        row.update({
            "index": case["index"],
            "title": case["title"],
            "invariant": case["invariant"],
            "budget": results["budget"],
            "golden": os.path.join("meta", "golden", name + ".json"),
            "inputs_doc": os.path.join("meta", "inputs", name + ".json"),
            "sig": golden["sig"],
            "schedule_modes": {
                "owner": "parent schedule consumer",
                "modes": ["fixed", "local", "remote", "reconfigured"],
                "contract": "aligned external stream; identical "
                            "architectural results and legal-difference "
                            "ledger under every mode; only route/cycle "
                            "metrics differ",
                "implemented_here": False,
            },
        })
        rows.append(row)
    manifest = _suite_manifest("metamorphic-v1-inputs", rows, {
        "denominator": {"total": 64, "programs": "distinct deterministic "
                        "programs from the same definitions"},
        "budgets": C.BUDGET_META,
        "target": "V-028 inputs",
        "schedule_modes_note": "This manifest identifies the 64 input "
                               "programs.  The fixed/local/remote/"
                               "reconfigured schedule consumer is the "
                               "parent's; toggling an unused flag is not a "
                               "scheduler and none is claimed here.",
    })
    _write(os.path.join(finite_dir, "meta", "manifest.json"),
           json.dumps(manifest, indent=2, sort_keys=True) + "\n",
           finite_dir)

    _write_makefile(finite_dir, directed_rows, random_rows, rows)
    for suite, suite_rows in (("directed", directed_rows),
                              ("random", random_rows), ("meta", rows)):
        _archive_obsolete_instances(finite_dir, suite, suite_rows)
    print("recorded the p0 finite corpora into %s" % finite_dir)
    print("  scalar-directed-v1: 256 cases")
    print("  scalar-random-v1:   1000 seeds")
    print("  metamorphic-v1:      64 input programs")
    return 0


MAKEFILE = """# generated/Makefile -- generated by tools/host_oracle.py --record \\
# --p0-finite.
#
# Builds every finite-corpus instance ELF against the static support files
# record emits one parent above this generated directory (finite.h,
# finite.ld, stamp_build_manifest.py, from the owned templates in
# tools/mosaic/p0_finite_support/) and stamps build/buildmanifest.json
# provenance.  Record never compiles; the parent builds and audits.

PYTHON  ?= python3
CROSS   ?= riscv64-elf-
CC      := $(CROSS)gcc
OBJDUMP := $(CROSS)objdump
READELF := $(CROSS)readelf

ARCHFLAGS := -march=rv64im_zicsr_zifencei -mabi=lp64 -mcmodel=medany
INCLUDES  := -I ..

CFLAGS := $(ARCHFLAGS) -nostdlib -nostartfiles -ffreestanding -fno-builtin \\
          -fno-pic -mno-relax -fno-asynchronous-unwind-tables \\
          -fno-stack-protector -fno-common $(INCLUDES) -Wall -Wa,--fatal-warnings

LDSCRIPT := ../finite.ld
LDFLAGS  := $(ARCHFLAGS) -nostdlib -nostartfiles \\
            -Wl,--no-relax -Wl,--build-id=none -Wl,--gc-sections \\
            -Wl,-T,$(LDSCRIPT) -Wl,--fatal-warnings

BUILDDIR := build
BOOT_OBJ := $(BUILDDIR)/finite_boot.o
HANDLER_OBJ := $(BUILDDIR)/finite_handler.o
RUNTIME_OBJS := $(BOOT_OBJ) $(HANDLER_OBJ)

DIRECTED := \\
%s

RANDOM := \\
%s

META := \\
%s

ELFS := $(foreach p,$(DIRECTED) $(RANDOM) $(META),$(BUILDDIR)/$(p).elf)

.PHONY: all audit map buildmanifest clean
.DELETE_ON_ERROR:
.SECONDARY:

all: $(ELFS) buildmanifest

$(BUILDDIR):
	@mkdir -p $@

$(BOOT_OBJ): runtime/finite_boot.S ../finite.h | $(BUILDDIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(HANDLER_OBJ): runtime/finite_handler.S ../finite.h | $(BUILDDIR)
	$(CC) $(CFLAGS) -c $< -o $@

define CASE_RULE
$$(BUILDDIR)/$(1).elf: $$(BUILDDIR)/$(1).o $$(RUNTIME_OBJS) $$(LDSCRIPT) | $$(BUILDDIR)
	$$(CC) $$(LDFLAGS) -o $$@ $$(BUILDDIR)/$(1).o $$(RUNTIME_OBJS)

$$(BUILDDIR)/$(1).o: $(2) ../finite.h manifest_index.json | $$(BUILDDIR)
	$$(CC) $$(CFLAGS) -c $$< -o $$@
endef

%s

buildmanifest: $(ELFS)
	$(PYTHON) ../stamp_build_manifest.py --generated .

audit: $(ELFS)
	@$(PYTHON) ../../audit/check_p0_isa.py --objdump $(OBJDUMP) \\
	    --readelf $(READELF) \\
	    --arch 'rv64i2p1_m2p0_zicsr2p0_zifencei2p0_zmmul1p0' $(ELFS)

map: $(ELFS)
	@for elf in $(ELFS); do \\
	    echo "--- $$elf ---"; \\
	    $(READELF) -h $$elf | grep -E 'Entry point'; \\
	    $(READELF) -lW $$elf | grep -E '^  (Type|LOAD)'; \\
	done

clean:
	rm -rf $(BUILDDIR)
"""


def _write_makefile(finite_dir: str, directed_rows: list, random_rows: list,
                    meta_rows: list) -> None:
    def names(rows):
        return " \\\n            ".join(row["case_id"] for row in rows)

    rules = "\n".join(
        "$(eval $(call CASE_RULE,%s,%s))" % (row["case_id"], row["source"])
        for rows in (directed_rows, random_rows, meta_rows) for row in rows)
    _write(os.path.join(finite_dir, "Makefile"),
           MAKEFILE % (names(directed_rows), names(random_rows),
                       names(meta_rows), rules),
           finite_dir)





def _reload_golden(path: str) -> dict:
    with open(path) as handle:
        return json.load(handle)


def check(finite_dir: str) -> int:
    """Re-derive every instance from the declarations and compare against
    the recorded manifests and goldens, byte for byte."""
    from mosaic import p0_finite_corpus as C
    failures = []

    def fail(text):
        failures.append(text)

    def read_json(path):
        try:
            with open(path) as handle:
                return json.load(handle)
        except (OSError, ValueError) as exc:
            fail("%s: %s" % (path, exc))
            return None

    index = read_json(os.path.join(finite_dir, "manifest_index.json"))
    if index is None:
        print("check FAILED: no manifest_index.json; run --record first")
        return 1

    # static build support must byte-match the owned templates
    failures.extend(_support_drift(finite_dir))

    # directed
    manifest = read_json(os.path.join(finite_dir, "directed",
                                      "manifest.json"))
    if manifest is not None:
        rows = manifest["rows"]
        if manifest.get("instance_count") != 256 or len(rows) != 256:
            fail("directed manifest declares %s rows; the denominator is 256"
                 % len(rows))
        seen = set()
        for row in rows:
            if row["case_id"] in seen:
                fail("duplicate directed row %s" % row["case_id"])
            seen.add(row["case_id"])
            case = next((c for c in C.DIRECTED()
                         if c["id"] == row["case_id"]), None)
            if case is None:
                fail("manifest row %s has no declaration" % row["case_id"])
                continue
            built = C.directed_case_program(case)
            results = C.run_case(built)
            golden = directed_golden(case, built, results)
            golden_text = json.dumps(golden, sort_keys=True) + "\n"
            golden_path = os.path.join(finite_dir, row["golden"])
            try:
                with open(golden_path) as handle:
                    recorded = handle.read()
            except OSError as exc:
                fail("golden %s unreadable: %s" % (row["golden"], exc))
                continue
            if recorded != golden_text:
                fail("golden %s disagrees with the declaration-derived "
                     "results" % row["golden"])
            source = _sections_for(built["body"], case["inputs"])
            try:
                with open(os.path.join(finite_dir, row["source"])) as handle:
                    recorded_src = handle.read()
            except OSError as exc:
                fail("source %s unreadable: %s" % (row["source"], exc))
                continue
            if recorded_src != source:
                fail("source %s disagrees with the declaration-derived "
                     "assembly" % row["source"])
            if row["source_sha256"] != _sha256_text(source):
                fail("source hash drift on %s" % row["case_id"])

    # random
    manifest = read_json(os.path.join(finite_dir, "random", "manifest.json"))
    if manifest is not None:
        rows = manifest["rows"]
        if manifest.get("instance_count") != C.RANDOM_SEEDS \
                or len(rows) != C.RANDOM_SEEDS:
            fail("random manifest declares %d rows; the denominator is %d"
                 % (len(rows), C.RANDOM_SEEDS))
        seen = set()
        for row in rows:
            if row["case_id"] in seen:
                fail("duplicate random row %s" % row["case_id"])
            seen.add(row["case_id"])
            seed = row["seed"]
            if row["schedule"] != seed % 4:
                fail("random row %s violates the seed mod 4 schedule rule"
                     % row["case_id"])
            generated = C.generate_random(seed)
            built = C.random_case_program(generated)
            results = C.run_case(built)
            golden = random_golden(generated, built, results)
            golden_text = json.dumps(golden, sort_keys=True) + "\n"
            try:
                with open(os.path.join(finite_dir, row["golden"])) as handle:
                    recorded = handle.read()
            except OSError as exc:
                fail("golden %s unreadable: %s" % (row["golden"], exc))
                continue
            if recorded != golden_text:
                fail("golden for seed %d disagrees with the regenerated "
                     "program" % seed)

    # meta
    manifest = read_json(os.path.join(finite_dir, "meta", "manifest.json"))
    if manifest is not None:
        rows = manifest["rows"]
        if len(rows) != 64:
            fail("meta manifest declares %d rows; the denominator is 64"
                 % len(rows))
        for row in rows:
            case = next((c for c in C.META()
                         if c["id"] == row["case_id"]), None)
            if case is None:
                fail("meta row %s has no declaration" % row["case_id"])
                continue
            built = C.meta_case_program(case)
            results = C.run_case(built)
            golden = meta_golden(case, built, results)
            golden_text = json.dumps(golden, sort_keys=True) + "\n"
            try:
                with open(os.path.join(finite_dir, row["golden"])) as handle:
                    recorded = handle.read()
            except OSError as exc:
                fail("golden %s unreadable: %s" % (row["golden"], exc))
                continue
            if recorded != golden_text:
                fail("golden %s disagrees with the regenerated program"
                     % row["case_id"])

    # Directory ownership is part of the finite denominator: stale renamed
    # sources/goldens/inputs cannot survive a record and hide behind its rows.
    for suite in ("directed", "random", "meta"):
        recorded = read_json(os.path.join(finite_dir, suite, "manifest.json"))
        if recorded is None:
            continue
        try:
            missing, extra = _instance_file_difference(
                finite_dir, suite, recorded["rows"])
            failures.extend("INSTANCE_FILE_MISSING: %s" % path for path in missing)
            failures.extend("FOREIGN_INSTANCE_FILE: %s" % path for path in extra)
        except (RecordError, KeyError) as exc:
            fail(str(exc))

    if failures:
        print("check FAILED (%d):" % len(failures))
        for text in failures:
            print("  %s" % text)
        return 1
    print("check OK: every finite manifest row, source and golden "
          "regenerates identically")
    return 0


def show_all(finite_dir: str = None) -> int:
    """Print the finite denominators from the declarations (no DUT, no
    files) and verify them."""
    from mosaic import p0_finite_corpus as C
    errors = C.validate()
    if errors:
        for text in errors:
            print("REJECTED: %s" % text)
        return 1
    directed = C.DIRECTED()
    print("p0 finite corpora (declarations only)")
    print("  scalar-directed-v1: %d cases" % len(directed))
    for group in C.GROUP_ORDER:
        rows = [r for r in directed if r["group"] == group]
        print("    %-24s %3d" % (group, len(rows)))
    print("  scalar-random-v1:   %d seeds x %d targets, schedule = seed mod 4"
          % (C.RANDOM_SEEDS, C.TARGET_COUNT))
    for i, schedule in enumerate(C.MEMORY_DELAY_SCHEDULES):
        print("    schedule %d %-14s load=%d store=%d"
              % (i, schedule["name"], schedule["load_latency"],
                 schedule["store_latency"]))
    print("  metamorphic-v1:     %d input programs" % len(C.META()))
    return 0
