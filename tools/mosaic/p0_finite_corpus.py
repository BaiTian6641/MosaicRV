"""Declarative corpus for the p0 finite suites.

Suites (docs/validation-plan.md §4, tasks V-025/V-036/V-037; I-080):
  * scalar-directed-v1 -- exactly 256 individually named consumer-visible
    scenarios: 64 integer boundaries, 32 M, 32 branch/fetch, 32 load/store,
    32 CSR/trap, 32 rename/flush, 32 completion/backpressure.  Every scenario
    declares its own invariant, its own inputs, and its own independent
    expected result (a closed-form expression over the inputs) that the host
    model must reproduce from ISA semantics before the record will accept it.
  * scalar-random-v1   -- seeds 0..999, each exactly 2048 executed target
    instructions (the tracked setup plus the generated body), with the
    checkpoint folds, the trap handler and the termination epilogue
    separately accounted; legal and directed-illegal mix, terminating
    control flow, safe address discipline, register-dependency and exception
    bins required for every seed, and one of four deterministic memory-delay
    schedules (seed mod 4).
  * metamorphic-v1 inputs -- 64 distinct deterministic programs from the same
    definitions plus a manifest identifying them.  The four schedule modes
    (fixed/local/remote/reconfigured) are the PARENT's consumer contract; this
    module only freezes the programs, inputs and expected results.

Nothing in this module is derived from DUT output, RTL or assembler output.
The single source of executable truth for the declared steps is
p0_finite_oracle.Machine; this module owns the frozen platform layout, the
boot/handler/epilogue step lists both the oracle and the emitter share, and
the declarations themselves.
"""

from __future__ import annotations

from mosaic import p0_finite_isa as isa
from mosaic.p0_finite_isa import MASK64, MASK32, u64, sext, reg
from mosaic import p0_finite_oracle as oracle

MASK = MASK64
MIN64 = 1 << 63
MAX64 = MASK64
MAXS64 = (1 << 63) - 1
MIN32S = 1 << 31
MAX32S = (1 << 31) - 1

# ---------------------------------------------------------------------------
# frozen platform layout for the finite corpora (one ELF per instance)
# ---------------------------------------------------------------------------
LAYOUT = {
    "BOOT_BASE":    0x80000000,          # crt0 + zero_region  (RX)
    "BOOT_LIMIT":   0x800001C0,
    "INPUTS_BASE":  0x800001C0,          # 4 x u64 declared inputs  (R)
    "HANDLER_BASE": 0x80000200,          # trap handler (mtvec, direct mode)
    "HANDLER_END":  0x80000400,
    "SIGNATURE":    0x80000400,          # 4 x u64, frozen p0 test protocol
    "TOHOST":       0x80001000,
    "FROMHOST":     0x80001008,
    "LEDGER_COUNT": 0x80001100,          # u64 trap count (.bss head)
    "PROG_STATUS":  0x80001108,          # u64, 0 on a clean run
    "BSS_END":      0x80001110,
    "GUARD_LO":     0x80001140,          # 64 bytes, 0xA5 fill
    "OBS":          0x80001180,          # 128 bytes = 16 u64 words
    "GPR_SCRATCH":  0x80001200,          # 256 bytes
    "LEDGER":       0x80001300,          # 64 slots x 32 bytes
    "LEDGER_END":   0x80001B00,
    "GUARD_HI":     0x80001B00,          # 64 bytes, 0x5A fill
    "RAMDATA_END":  0x80001B40,
    "PROGTEXT":     0x80002000,          # case entry, frozen
    "PROGTEXT_END": 0x8000A000,
    "STACK_TOP":    0x8000C000,          # 8 KiB stack below, 2 KiB above
    "SAFE_BASE":    0x80010000,          # 32 KiB random scratch window
    "SAFE_SIZE":    0x8000,
    "HANDLER_COUNT_ADDR": 0x80001180 + 8 * isa.OBS_HANDLER_COUNT,
}
LAYOUT["FOLD_PRIME"] = isa.FOLD_PRIME

PRIME_A = isa.FOLD_PRIME
PRIME_B = 0xD1B54A32D192ED03

# Per-suite signature fold windows: sig0 = (base, bytes, prime) over the
# observation+GPR image; sig1 over the suite's second window.
FOLD_WINDOWS = {
    "directed": [(LAYOUT["OBS"], 384, PRIME_A),
                 (LAYOUT["LEDGER"], 256, PRIME_B)],
    "random":   [(LAYOUT["OBS"], 384, PRIME_A),
                 (LAYOUT["SAFE_BASE"], LAYOUT["SAFE_SIZE"], PRIME_B)],
    "meta":     [(LAYOUT["OBS"], 384, PRIME_A),
                 (LAYOUT["LEDGER"], 256, PRIME_B)],
}

GUARD_BYTES = 64               # guard regions must stay zero for a whole run

# Handler recovery target register (s9); the handler reroutes a cause-1 trap
# to whatever address the scenario left there.
RECOVERY_REG = 25
TERM_MARKER = 0xC0FFEE01

# Declared input words live at INPUTS_BASE as four little-endian u64s.
def inputs_bytes(a, b, c, d) -> bytes:
    return b"".join(u64(v).to_bytes(8, "little") for v in (a, b, c, d))


# ---------------------------------------------------------------------------
# layout: expand compound steps, assign addresses, resolve labels
# ---------------------------------------------------------------------------

def hi20(value: int) -> int:
    return ((u64(value) - sext(value & 0xFFF, 12)) >> 12) & 0xFFFFF


def lo12(value: int) -> int:
    return sext(value & 0xFFF, 12)


def layout_steps(steps: list, base: int, extra_labels: dict = None) -> dict:
    """Expand compounds, lay steps out from `base`, resolve ("L", name)
    targets.  Returns {pc: step} with absolute targets.  Labels are declared
    with ("label", name) list entries."""
    flat = []
    for index, step in enumerate(steps):
        flat.extend(isa.expand_step(step, LAYOUT,
                                   ".Lfinite_fold_%x_%d" % (base, index)))
    labels = dict(extra_labels or {})
    pcs = []
    pc = base
    for item in flat:
        if item[0] == "label":
            labels[item[1]] = pc
            continue
        pcs.append(pc)
        pc += 4
    resolved = {}
    index = 0
    for item in flat:
        if item[0] == "label":
            continue
        step = _resolve_targets(item, labels)
        if step[0] != "word":
            # A declared-illegal raw word has no encoding; the machine
            # refuses it at execution time instead.
            isa.encode(step, pcs[index])  # encoding errors refuse the record
        resolved[pcs[index]] = step
        index += 1
    return resolved


def _resolve_targets(step: tuple, labels: dict) -> tuple:
    if not isinstance(step, tuple):
        raise ValueError("step is not a tuple: %r" % (step,))
    out = []
    for field in step:
        if isinstance(field, tuple) and len(field) == 2 and field[0] == "L":
            name = field[1]
            if name not in labels:
                raise ValueError("unresolved label %r" % name)
            out.append(labels[name])
        else:
            out.append(field)
    return tuple(out)


def build_boot() -> dict:
    steps = [
        ("const", 2, LAYOUT["STACK_TOP"]),
        ("const", 5, LAYOUT["HANDLER_BASE"]),
        ("csrrw", 0, 0x305, 5),                 # csrw mtvec, t0
        ("const", 10, LAYOUT["LEDGER_COUNT"]),
        ("const", 11, LAYOUT["BSS_END"]),
        ("jal", 1, ("L", "zero_region")),
        ("jal", 0, ("L", "case_entry")),
        # Falling out of the body without terminating is a firmware bug:
        # record a non-zero, bit-0-clear TOHOST word and park.
        ("const", 31, LAYOUT["TOHOST"]),
        ("addi", 6, 0, 2),
        ("sd", 6, 31, 0),
        ("label", "boot_park"),
        ("jal", 0, ("L", "boot_park")),
        ("label", "zero_region"),
        ("label", "zloop"),
        ("bgeu", 10, 11, ("L", "zdone")),
        ("sd", 0, 10, 0),
        ("addi", 10, 10, 8),
        ("jal", 0, ("L", "zloop")),
        ("label", "zdone"),
        ("jalr", 0, 1, 0),
    ]
    return layout_steps(steps, LAYOUT["BOOT_BASE"],
                        {"case_entry": LAYOUT["PROGTEXT"]})


def _counter_block(addr_const, delta) -> list:
    return [
        ("const", 29, addr_const),
        ("ld", 30, 29, 0),
        ("addi", 30, 30, delta),
        ("sd", 30, 29, 0),
    ]


def build_handler(recover_len: int, ff_len: int, term_len: int) -> list:
    """The declared trap handler.  Paths are padded so every recoverable
    cause executes the same number of instructions into the shared tail, and
    each path adds its own exact dynamic length to the handler counter.
    validate() re-derives all three lengths by dry-running the handler, so a
    constant that disagrees with the declared list refuses the record."""
    lead = [
        ("csrrw", 5, 0x340, 5),            # t0 <-> mscratch
        ("csrrs", 6, 0x342, 0),            # t1 = mcause
        ("csrrs", 7, 0x343, 0),            # t2 = mtval
        ("csrrs", 28, 0x341, 0),           # t3 = mepc
        ("const", 29, LAYOUT["LEDGER_COUNT"]),
        ("ld", 30, 29, 0),                 # t5 = count
        ("const", 31, LAYOUT["LEDGER"]),
        ("slli", 30, 30, 5),               # t5 = count * 32
        ("add", 31, 31, 30),               # t6 = slot address
        ("sd", 6, 31, 0),
        ("sd", 7, 31, 8),
        ("sd", 28, 31, 16),
        ("sd", 0, 31, 24),
        ("ld", 30, 29, 0),
        ("addi", 30, 30, 1),
        ("sd", 30, 29, 0),                 # count += 1
    ]
    dispatch = [
        ("addi", 29, 6, -11),
        ("bne", 29, 0, ("L", "h_not_ecall")),
        ("const", 29, TERM_MARKER),
        ("beq", 29, 26, ("L", "h_term")),
        ("jal", 0, ("L", "h_rec")),
        # cause != 11 lands here having executed 2 instructions of dispatch;
        # the no-marker ecall path executed 5 before its tail jump.  Pad so
        # both reach h_rec having executed exactly 6.
        ("label", "h_not_ecall"),
        ("addi", 0, 0, 0),
        ("addi", 0, 0, 0),
        ("addi", 0, 0, 0),
        ("addi", 0, 0, 0),
    ]
    recover = [
        ("label", "h_rec"),
        ("addi", 28, 28, 4),               # epc += 4 (default recovery)
        ("addi", 29, 6, -1),               # instruction fetch fault?
        ("bne", 29, 0, ("L", "h_std")),
        ("add", 28, 0, 25),                # fetch fault: mepc = s9
    ] + _counter_block(LAYOUT["HANDLER_COUNT_ADDR"], ff_len) + [
        ("jal", 0, ("L", "h_tail")),
        ("label", "h_std"),
    ] + _counter_block(LAYOUT["HANDLER_COUNT_ADDR"], recover_len) + [
        ("label", "h_tail"),
        ("csrrw", 0, 0x341, 28),           # csrw mepc, t3
        ("csrrw", 5, 0x340, 5),            # restore t0
        ("mret",),
    ]
    term = [
        ("label", "h_term"),
    ] + _counter_block(LAYOUT["HANDLER_COUNT_ADDR"], term_len) + [
        ("const", 29, LAYOUT["TOHOST"]),
        ("addi", 30, 0, 1),
        ("sd", 30, 29, 0),                 # TOHOST = 1: frozen pass word
        ("label", "h_park"),
        ("jal", 0, ("L", "h_park")),
    ]
    return lead + dispatch + recover + term


def build_handler_laid(lengths) -> dict:
    return layout_steps(build_handler(*lengths), LAYOUT["HANDLER_BASE"])


def handler_lengths() -> dict:
    """Recover/fetch-fault/terminate dynamic lengths, derived by dry-running
    the laid-out handler with every counter delta zeroed.  Counter deltas do
    not change instruction counts, so one dry pass fixes all three constants;
    validate() re-asserts them against the final handler."""
    laid = layout_steps(build_handler(0, 0, 0), LAYOUT["HANDLER_BASE"])

    def dry(cause: int, marker: bool) -> int:
        machine = oracle.Machine(dict(laid), LAYOUT["HANDLER_BASE"],
                                 collect_events=False)
        machine.pc = LAYOUT["HANDLER_BASE"]
        machine.regs[6] = cause            # mcause, as the handler reads it
        machine.regs[26] = TERM_MARKER if marker else 0
        guard = 0
        while (LAYOUT["HANDLER_BASE"] <= machine.pc < LAYOUT["HANDLER_END"]
               and not machine.mem.finished and guard < 200):
            machine.step()
            guard += 1
        return machine.dynamic["handler"]

    return {
        "recover": dry(2, False),
        "ff": dry(1, False),
        "term": dry(11, True),
    }


# ---------------------------------------------------------------------------
# body protocol shared by every suite
# ---------------------------------------------------------------------------

DATA_REGS = [1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17,
             18, 19, 20, 21, 22, 23, 24, 25, 28, 29]
INPUTS_BASE_REG = 4
PRIMARY_WORD = 13            # observation word holding the primary result
LEDGER_SLOTS = 64
DIRECTED_LEDGER_FOLD_SLOTS = 8   # fixed 8-slot window folded into sig1
RANDOM_MAX_TRAPS = 48

TARGET_COUNT = 2048          # executed target instructions per random seed
CHECKPOINT_STRIDE = 512      # GPR folds at executed targets 512/1024/1536/2048
MAX_CHUNK_TARGETS = 16       # one generated chunk adds at most 4x4 ALU slots

BUDGET_DIRECTED = {"cycles": 200000, "retires": 50000}
BUDGET_RANDOM = {"cycles": 5000000, "retires": 200000}
BUDGET_META = {"cycles": 1000000, "retires": 200000}


def prologue(with_inputs: bool) -> list:
    steps = [("const", 30, LAYOUT["OBS"])]
    if with_inputs:
        steps.append(("const", INPUTS_BASE_REG, LAYOUT["INPUTS_BASE"]))
    return steps


def load_input(rd, index: int) -> list:
    return [("ld", reg(rd), INPUTS_BASE_REG, 8 * index)]


def epilogue(suite: str, id_word_value: int, seed_word: int) -> list:
    """Termination protocol: re-establish the observation base (any earlier
    trap clobbers x30), snapshot the accounting words, fold the two suite
    signature windows, store the four signature words, set the termination
    marker and ECALL into the handler's terminate path."""
    window0, window1 = FOLD_WINDOWS[suite]
    return [
        ("const", 30, LAYOUT["OBS"]),
        ("obs_write", isa.OBS_TERM_COUNT, 27),
        ("fold_gprs", isa.OBS_GPR_FOLD),
        ("obs_write", isa.OBS_STEP_COUNT, 27),
        ("const", 29, LAYOUT["LEDGER_COUNT"]),
        ("ld", 28, 29, 0),
        ("obs_write", isa.OBS_TRAP_COUNT, 28),
        ("obs_write_imm", isa.OBS_ID_WORD, id_word_value),
        ("obs_write_imm", isa.OBS_SEED_WORD, seed_word),
        ("obs_write_imm", isa.OBS_RESERVED, 0),
        ("obs_write_imm", isa.OBS_SPARE_B, 0),
        ("obs_write_imm", isa.OBS_SPARE_C, 0),
        ("foldw", window0[2], window0[0], window0[1], 28),
        ("const", 29, LAYOUT["SIGNATURE"]),
        ("sd", 28, 29, 0),
        ("foldw", window1[2], window1[0], window1[1], 28),
        ("const", 29, LAYOUT["SIGNATURE"]),
        ("sd", 28, 29, 8),
        ("ld", 28, 30, 8 * isa.OBS_GPR_FOLD),
        ("sd", 28, 29, 16),
        ("sd", 27, 29, 24),
        ("const", 26, TERM_MARKER),
        ("ecall",),
    ]


def counted(steps: list) -> list:
    """Attach one step-counter increment per emitted instruction slot.  Every
    body instruction the core can retire carries its own `addi s11, s11, 1`,
    so dead slots skipped by a taken branch contribute nothing and a trapping
    slot is consumed by the increment that follows it (the handler resumes at
    epc+4, which is that increment)."""
    out = []
    for step in steps:
        if step[0] == "label":
            out.append(step)
            continue
        out.append(step)
        out.append(("addi", 27, 27, 1))
    return out


def build_program(body_steps: list, suite: str, case_id: str,
                  inputs=(0, 0, 0, 0), seed_word: int = 0) -> dict:
    """Lay out boot + handler + body into the frozen map and derive the
    record-time oracle results for the whole program."""
    lengths = handler_lengths()
    boot = build_boot()
    handler = build_handler_laid((lengths["recover"], lengths["ff"],
                                  lengths["term"]))
    body = layout_steps(body_steps, LAYOUT["PROGTEXT"],
                        {"case_entry": LAYOUT["PROGTEXT"]})
    overlap = (set(boot) & set(handler)) | (set(boot) & set(body)) \
        | (set(handler) & set(body))
    if overlap:
        raise ValueError("layout overlap at %s" % sorted(hex(p) for p in overlap))
    last_body = LAYOUT["PROGTEXT"] + 4 * (len(body) - 1)
    if last_body >= LAYOUT["PROGTEXT_END"]:
        raise ValueError("%s: body ends at 0x%x, past the frozen program "
                         "window" % (case_id, last_body))
    steps = {}
    steps.update(boot)
    steps.update(handler)
    steps.update(body)
    # The park loop is the handler's last laid instruction; the core may
    # retire one or two of its iterations after the TOHOST store, and the
    # consumer checks every post-trace event against this pc.
    park_pc = max(handler)
    machine = oracle.Machine(steps, LAYOUT["BOOT_BASE"],
                             regions={
                                 "BOOT_END": LAYOUT["HANDLER_BASE"],
                                 "HANDLER_BASE": LAYOUT["HANDLER_BASE"],
                                 "HANDLER_END": LAYOUT["HANDLER_END"],
                                 "PROGTEXT": LAYOUT["PROGTEXT"],
                             })
    machine.mem.load_bytes(LAYOUT["INPUTS_BASE"], inputs_bytes(*inputs))
    # The guard regions flanking the observation/ledger window stay ZERO for
    # the whole run in both models: any stray store into [guard_lo,
    # guard_hi) is a byte-level mismatch, which is the stray-store detector.
    return {
        "steps": steps,
        "body": body,
        "machine": machine,
        "lengths": lengths,
        "body_len": len(body),
        "case_id": case_id,
        "suite": suite,
        "inputs": inputs,
        "seed_word": seed_word,
        "park_pc": park_pc,
    }


def run_program(built: dict) -> dict:
    """Execute to the frozen exit protocol and derive every expected value
    the consumer checks.  Reads no DUT output."""
    machine = built["machine"]
    machine.run()
    mem = machine.mem
    if not mem.finished or not mem.passed:
        raise ValueError("%s: program ended with TOHOST=%s passed=%s"
                         % (built["case_id"], mem.exit_code, mem.passed))
    events = machine.events or []
    if machine.dynamic["boot"] < 4 or machine.dynamic["body"] < 1:
        raise ValueError("%s: implausible region accounting %s"
                         % (built["case_id"], machine.dynamic))
    tohost_store_pc = None
    for event in reversed(events):
        if event["is_store"] and event["store_addr"] == LAYOUT["TOHOST"]:
            tohost_store_pc = event["pc"]
            break
    if tohost_store_pc is None:
        raise ValueError("%s: no TOHOST store in the expected event trace"
                         % built["case_id"])
    return {
        "events": events,
        "regs": list(machine.regs),
        "csrs": dict(machine.csrs),
        "dynamic": dict(machine.dynamic),
        "txns": list(machine.txns),
        "traps": list(machine.traps),
        "sig": [mem.read_word(LAYOUT["SIGNATURE"] + 8 * i) for i in range(4)],
        "obs_hex": _range_hex(LAYOUT["OBS"], 128, mem),
        "ledger_used": _ledger_used(machine),
        "ledger_hex": _range_hex(LAYOUT["LEDGER"],
                                 32 * _ledger_used(machine), mem),
        "guard_lo_hex": _range_hex(LAYOUT["GUARD_LO"], 64, mem),
        "guard_hi_hex": _range_hex(LAYOUT["GUARD_HI"], 64, mem),
        "tohost_store_pc": tohost_store_pc,
        "park_pc": built["park_pc"],
        "exit_code": mem.exit_code,
        "device_events": list(mem.device_events),
        "uart_hex": bytes(mem.uart).hex(),
        "safe_hex": _range_hex(LAYOUT["SAFE_BASE"], LAYOUT["SAFE_SIZE"], mem)
        if built["suite"] == "random" else None,
    }


def _range_hex(base: int, length: int, mem) -> str:
    data = bytearray()
    for offset in range(length):
        cause, value = mem.read(base + offset, 1)
        if cause is not None:
            raise ValueError("expected byte at 0x%x faulted" % (base + offset))
        data.append(value)
    return data.hex()


def _ledger_used(machine) -> int:
    return int(machine.mem.read_word(LAYOUT["LEDGER_COUNT"]))


def insn_class(word) -> str:
    """The consumer shares this exact taxonomy for per-class counts."""
    if word is None:
        return "fetch_fault"
    opcode = word & 0x7F
    f3 = (word >> 12) & 7
    f7 = (word >> 25) & 0x7F
    if opcode == 0x33:
        return "muldiv" if f7 == 1 else "alu_rr"
    if opcode == 0x3B:
        return "muldiv" if f7 == 1 else "alu_w"
    if opcode == 0x1B:
        return "alu_w"
    if opcode == 0x13:
        return "shift" if f3 in (1, 5) else "alu_ri"
    if opcode == 0x37:
        return "lui"
    if opcode == 0x17:
        return "auipc"
    if opcode == 0x63:
        return "branch"
    if opcode == 0x6F:
        return "jal"
    if opcode == 0x67:
        return "jalr"
    if opcode == 0x03:
        return "load"
    if opcode == 0x23:
        return "store"
    if opcode == 0x73:
        return "system" if f3 == 0 else "csr"
    return "other"


def class_counts(events) -> dict:
    counts = {}
    for event in events:
        counts[insn_class(event["insn"])] = \
            counts.get(insn_class(event["insn"]), 0) + 1
    return counts


def cause_counts(events) -> dict:
    counts = {}
    for event in events:
        if event["trap"]:
            key = "cause_%d" % event["cause"]
            counts[key] = counts.get(key, 0) + 1
    return counts


# ---------------------------------------------------------------------------
# scalar-directed-v1: exactly 256 individually named scenarios
# ---------------------------------------------------------------------------
#
# Standard register map inside a directed body:
#   x10..x13 hold inputs a..d (loaded from the frozen .mosaic.inputs image),
#   x14 receives the scenario result, x30 is the observation base.
# The primary result always lands in observation word 13.

def _std_loads() -> list:
    return [step for i, rd in enumerate((10, 11, 12, 13))
            for step in load_input(rd, i)]


def _row(name, group, title, invariant, covers, inputs, build, primary=None,
         bins=None, expected_traps=None):
    return {
        "id": "dir.%s.%s" % (group, name),
        "group": group,
        "title": title,
        "invariant": invariant,
        "covers": covers,
        "inputs": tuple(inputs),
        "build": build,
        "primary": primary,          # (reg, expr) closed form over inputs
        "bins": list(bins or []),
        "expected_traps": expected_traps or [],
    }


def _simple_group_rows():
    """64 integer-boundary + 32 M rows: one declared op on the standard map."""
    def mk(name, invariant, covers, inputs, step, expr, extra_bins=None):
        def build(inp):
            return _std_loads() + [step]
        bins = [{"kind": "gpr_final", "reg": 14, "value": None}]
        bins.extend(extra_bins or [])
        return _row(name, "int", "one declared boundary op", invariant,
                    covers, inputs, build, primary=(14, expr), bins=bins)

    def mkm(name, invariant, covers, inputs, step, expr, extra_bins=None):
        def build(inp):
            return _std_loads() + [step]
        bins = [{"kind": "gpr_final", "reg": 14, "value": None}]
        bins.extend(extra_bins or [])
        return _row(name, "m", "one declared M op with its edge operands",
                    invariant, covers, inputs, build, primary=(14, expr),
                    bins=bins)

    rows = []
    add = rows.append
    # ---- 64 integer boundaries -------------------------------------------
    add(mk("add.00_plus_00", "0 + 0 produces 0 without artefacts",
           ["ADD"], (0, 0, 0, 0), ("add", 14, 10, 11),
           lambda a, b, c, d: u64(a + b)))
    add(mk("add.00_plus_m1", "0 + -1 is the all-ones word",
           ["ADD"], (0, MASK64, 0, 0), ("add", 14, 10, 11),
           lambda a, b, c, d: u64(a + b)))
    add(mk("add.max_wrap", "max + 1 wraps to 0",
           ["ADD"], (MAX64, 1, 0, 0), ("add", 14, 10, 11),
           lambda a, b, c, d: u64(a + b)))
    add(mk("add.min_doubles", "min + min wraps to 0",
           ["ADD"], (MIN64, MIN64, 0, 0), ("add", 14, 10, 11),
           lambda a, b, c, d: u64(a + b)))
    add(mk("add.min_plus_m1", "min + -1 wraps to max",
           ["ADD"], (MIN64, MASK64, 0, 0), ("add", 14, 10, 11),
           lambda a, b, c, d: u64(a + b)))
    add(mk("add.max_plus_max", "max + max wraps to -2",
           ["ADD"], (MAX64, MAX64, 0, 0), ("add", 14, 10, 11),
           lambda a, b, c, d: u64(a + b)))
    add(mk("add.mixed_signs", "sign-crossing addition keeps the wrap",
           ["ADD"], (MAXS64, 1, 0, 0), ("add", 14, 10, 11),
           lambda a, b, c, d: u64(a + b)))
    add(mk("sub.00_minus_00", "0 - 0 is 0",
           ["SUB"], (0, 0, 0, 0), ("sub", 14, 10, 11),
           lambda a, b, c, d: u64(a - b)))
    add(mk("sub.00_minus_01", "0 - 1 borrows to all-ones",
           ["SUB"], (0, 1, 0, 0), ("sub", 14, 10, 11),
           lambda a, b, c, d: u64(a - b)))
    add(mk("sub.min_minus_min", "min - min is 0",
           ["SUB"], (MIN64, MIN64, 0, 0), ("sub", 14, 10, 11),
           lambda a, b, c, d: u64(a - b)))
    add(mk("sub.max_minus_max", "max - max is 0",
           ["SUB"], (MAX64, MAX64, 0, 0), ("sub", 14, 10, 11),
           lambda a, b, c, d: u64(a - b)))
    add(mk("sub.max_minus_m1", "max - -1 overflows to min",
           ["SUB"], (MAX64, MASK64, 0, 0), ("sub", 14, 10, 11),
           lambda a, b, c, d: u64(a - b)))
    add(mk("addi.plus_2047", "immediate boundary +2047",
           ["ADDI"], (7, 0, 0, 0), ("addi", 14, 10, 2047),
           lambda a, b, c, d: u64(a + 2047)))
    add(mk("addi.minus_2048", "immediate boundary -2048",
           ["ADDI"], (7, 0, 0, 0), ("addi", 14, 10, -2048),
           lambda a, b, c, d: u64(a - 2048)))
    add(mk("addi.zero", "immediate 0 moves the register unchanged",
           ["ADDI"], (0xDEADBEEFCAFEBABE, 0, 0, 0), ("addi", 14, 10, 0),
           lambda a, b, c, d: u64(a + 0)))
    add(mk("addi.on_zero_reg", "addi from x0 materialises the immediate",
           ["ADDI"], (0, 0, 0, 0), ("addi", 14, 0, -1),
           lambda a, b, c, d: MASK64))
    add(mk("slti.m1_lt_0", "-1 < 0 signed is true",
           ["SLTI"], (MASK64, 0, 0, 0), ("slti", 14, 10, 0),
           lambda a, b, c, d: 1 if sext(a, 64) < 0 else 0))
    add(mk("slti.max_lt_m1", "max < -1 signed is false",
           ["SLTI"], (MAXS64, 0, 0, 0), ("slti", 14, 10, -1),
           lambda a, b, c, d: 1 if sext(a, 64) < -1 else 0))
    add(mk("slti.min_lt_0", "min < 0 signed is true",
           ["SLTI"], (MIN64, 0, 0, 0), ("slti", 14, 10, 0),
           lambda a, b, c, d: 1 if sext(a, 64) < 0 else 0))
    add(mk("sltiu.m1_vs_2047", "-1 unsigned exceeds 2047",
           ["SLTIU"], (MASK64, 0, 0, 0), ("sltiu", 14, 10, 2047),
           lambda a, b, c, d: 1 if u64(a) < u64(sext(2047, 12)) else 0))
    add(mk("sltiu.0_vs_m1imm", "0 unsigned is below the sign-extended "
           "-1 immediate", ["SLTIU"], (0, 0, 0, 0), ("sltiu", 14, 10, -1),
           lambda a, b, c, d: 1 if 0 < MASK64 else 0))
    add(mk("sltu.0_vs_m1", "0 < all-ones unsigned",
           ["SLTU"], (0, MASK64, 0, 0), ("sltu", 14, 10, 11),
           lambda a, b, c, d: 1 if u64(a) < u64(b) else 0))
    add(mk("sltu.m1_vs_0", "all-ones < 0 unsigned is false",
           ["SLTU"], (MASK64, 0, 0, 0), ("sltu", 14, 10, 11),
           lambda a, b, c, d: 1 if u64(a) < u64(b) else 0))
    add(mk("slt.m1_vs_0", "-1 < 0 signed",
           ["SLT"], (MASK64, 0, 0, 0), ("slt", 14, 10, 11),
           lambda a, b, c, d: 1 if sext(a, 64) < sext(b, 64) else 0))
    add(mk("xor.all_ones", "all-ones XOR all-ones clears",
           ["XOR"], (MASK64, MASK64, 0, 0), ("xor", 14, 10, 11),
           lambda a, b, c, d: u64(a ^ b)))
    add(mk("xor.self_mask", "value XOR its own mask keeps high bits",
           ["XOR"], (0xA5A5A5A5A5A5A5A5, 0x0F0F0F0F0F0F0F0F, 0, 0),
           ("xor", 14, 10, 11), lambda a, b, c, d: u64(a ^ b)))
    add(mk("or.all_ones", "all-ones OR anything stays all-ones",
           ["OR"], (MASK64, 0x123456789ABCDEF0, 0, 0), ("or", 14, 10, 11),
           lambda a, b, c, d: u64(a | b)))
    add(mk("and.all_ones", "AND with all-ones is identity",
           ["AND"], (0x13579BDF2468ACE0, MASK64, 0, 0), ("and", 14, 10, 11),
           lambda a, b, c, d: u64(a & b)))
    add(mk("andi.sign_ext_m1", "ANDI -1 keeps everything",
           ["ANDI"], (MASK64, 0, 0, 0), ("andi", 14, 10, -1),
           lambda a, b, c, d: u64(a & u64(-1))))
    add(mk("andi.low_byte", "ANDI 0x0F keeps one nibble",
           ["ANDI"], (0xFEDCBA9876543210, 0, 0, 0), ("andi", 14, 10, 0x0F),
           lambda a, b, c, d: u64(a & 0x0F)))
    add(mk("ori.high_bits", "ORI -2048 sign-extends the immediate's top bit",
           ["ORI"], (0, 0, 0, 0), ("ori", 14, 10, -2048),
           lambda a, b, c, d: u64(-2048)))
    add(mk("xori.m1", "XORI -1 inverts every bit",
           ["XORI"], (0x00F0F0F0F0F0F0F0, 0, 0, 0), ("xori", 14, 10, -1),
           lambda a, b, c, d: u64(a ^ MASK64)))
    add(mk("sll.by_0", "shift by 0 is identity",
           ["SLL"], (0x123456789ABCDEF0, 0, 0, 0), ("sll", 14, 10, 11),
           lambda a, b, c, d: u64(a << (b & 63))))
    add(mk("sll.by_63", "shift by 63 keeps one bit",
           ["SLL"], (1, 63, 0, 0), ("sll", 14, 10, 11),
           lambda a, b, c, d: u64(a << (b & 63))))
    add(mk("sll.by_64_wraps", "shift amount 64 masks to 0",
           ["SLL"], (MASK64, 64, 0, 0), ("sll", 14, 10, 11),
           lambda a, b, c, d: u64(a << (b & 63))))
    add(mk("srl.max_by_63", "logical shift drops the sign bit",
           ["SRL"], (MASK64, 63, 0, 0), ("srl", 14, 10, 11),
           lambda a, b, c, d: u64(a >> (b & 63))))
    add(mk("srl.min_by_1", "logical right of min is not arithmetic",
           ["SRL"], (MIN64, 1, 0, 0), ("srl", 14, 10, 11),
           lambda a, b, c, d: u64(a >> (b & 63))))
    add(mk("sra.min_by_63", "arithmetic shift of min by 63 is all-ones",
           ["SRA"], (MIN64, 63, 0, 0), ("sra", 14, 10, 11),
           lambda a, b, c, d: u64(sext(a, 64) >> (b & 63))))
    add(mk("sra.m1_by_1", "arithmetic shift of -1 stays -1",
           ["SRA"], (MASK64, 1, 0, 0), ("sra", 14, 10, 11),
           lambda a, b, c, d: u64(sext(a, 64) >> (b & 63))))
    add(mk("srai.min_by_63", "immediate arithmetic shift of min",
           ["SRAI"], (MIN64, 0, 0, 0), ("srai", 14, 10, 63),
           lambda a, b, c, d: u64(sext(a, 64) >> 63)))
    add(mk("srli.max_by_63", "immediate logical shift of max",
           ["SRLI"], (MASK64, 0, 0, 0), ("srli", 14, 10, 63),
           lambda a, b, c, d: u64(a >> 63)))
    add(mk("slli.one_to_top", "immediate shift 1 into the sign position",
           ["SLLI"], (1, 0, 0, 0), ("slli", 14, 10, 63),
           lambda a, b, c, d: u64(a << 63)))
    add(mk("lui.zero", "lui 0 is 0",
           ["LUI"], (0, 0, 0, 0), ("lui", 14, 0),
           lambda a, b, c, d: 0))
    add(mk("lui.max_nibble", "lui 0xFFFFF sign-extends to the top",
           ["LUI"], (0, 0, 0, 0), ("lui", 14, 0xFFFFF),
           lambda a, b, c, d: u64(sext(0xFFFFF000, 32))))
    add(mk("lui.sign_bit", "lui 0x80000 produces the min word",
           ["LUI"], (0, 0, 0, 0), ("lui", 14, 0x80000),
           lambda a, b, c, d: u64(sext(0x80000000, 32))))
    add(mk("auipc.zero_page", "auipc 0 returns its own pc",
           ["AUIPC"], (0, 0, 0, 0), ("auipc", 14, 0),
           lambda a, b, c, d: None))
    add(mk("auipc.page_offset", "auipc adds its 4 KiB page",
           ["AUIPC"], (0, 0, 0, 0), ("auipc", 14, 1),
           lambda a, b, c, d: None))
    add(mk("addw.max_plus_1", "32-bit wrap: 0x7fffffff + 1",
           ["ADDW"], (MAX32S, 1, 0, 0), ("addw", 14, 10, 11),
           lambda a, b, c, d: u64(sext(u64(a + b) & MASK32, 32))))
    add(mk("addw.min_plus_min", "32-bit wrap: 0x80000000 doubled",
           ["ADDW"], (MIN32S, MIN32S, 0, 0), ("addw", 14, 10, 11),
           lambda a, b, c, d: u64(sext(u64(a + b) & MASK32, 32))))
    add(mk("subw.0_minus_1", "32-bit borrow",
           ["SUBW"], (0, 1, 0, 0), ("subw", 14, 10, 11),
           lambda a, b, c, d: u64(sext(u64(a - b) & MASK32, 32))))
    add(mk("subw.minw_minus_maxw", "32-bit underflow to sign bit",
           ["SUBW"], (MIN32S, MAX32S, 0, 0), ("subw", 14, 10, 11),
           lambda a, b, c, d: u64(sext(u64(a - b) & MASK32, 32))))
    add(mk("sllw.shift_31", "32-bit shift keeps bit 31 as sign",
           ["SLLW"], (1, 31, 0, 0), ("sllw", 14, 10, 11),
           lambda a, b, c, d: u64(sext((a << (b & 31)) & MASK32, 32))))
    add(mk("srlw.sign_out", "SRLW of 0x80000000 zero-fills",
           ["SRLW"], (MIN32S, 31, 0, 0), ("srlw", 14, 10, 11),
           lambda a, b, c, d: u64(sext((a & MASK32) >> (b & 31), 32))))
    add(mk("sraw.sign_keeps", "SRAW of 0x80000000 sign-fills",
           ["SRAW"], (MIN32S, 31, 0, 0), ("sraw", 14, 10, 11),
           lambda a, b, c, d: u64(sext(sext(a & MASK32, 32) >> (b & 31),
                                       32))))
    add(mk("sllw.amount_32_masks", "SLLW shift 32 masks to 0",
           ["SLLW"], (MASK32, 32, 0, 0), ("sllw", 14, 10, 11),
           lambda a, b, c, d: u64(sext((a << (b & 31)) & MASK32, 32))))
    add(mk("addw.high_words_ignored", "ADDW ignores the upper 32 input bits",
           ["ADDW"], (u64(0xFFFFFFFF00000005), u64(0xFFFFFFFF00000006), 0, 0),
           ("addw", 14, 10, 11),
           lambda a, b, c, d: u64(sext((a + b) & MASK32, 32))))
    add(_multi("chain_two", "int", "one declared boundary op",
               "two dependent adds keep both carries", ["ADD"],
               (0x7FFFFFFFFFFFFFFF, 1, 1, 0),
               [("add", 14, 10, 11), ("add", 14, 14, 12)],
               (14, lambda a, b, c, d: u64(a + b + c))))
    add(mk("xor.mixed_operands", "XOR of distinct masks",
           ["XOR"], (0xAAAAAAAAAAAAAAAA, 0x5555555555555555, 0, 0),
           ("xor", 14, 10, 11), lambda a, b, c, d: u64(a ^ b)))
    add(mk("sub.equal_operands", "x - x is 0 for any x",
           ["SUB"], (0xCAFEBABEDEADBEEF, 0xCAFEBABEDEADBEEF, 0, 0),
           ("sub", 14, 10, 11), lambda a, b, c, d: 0))
    add(mk("or.disjoint_masks", "OR of disjoint nibbles",
           ["OR"], (0x0F0F0F0F0F0F0F0F, 0xF0F0F0F0F0F0F0F0, 0, 0),
           ("or", 14, 10, 11), lambda a, b, c, d: u64(a | b)))
    add(mk("and.disjoint_masks", "AND of disjoint masks clears",
           ["AND"], (0x0F0F0F0F0F0F0F0F, 0xF0F0F0F0F0F0F0F0, 0, 0),
           ("and", 14, 10, 11), lambda a, b, c, d: u64(a & b)))
    add(mk("addi.sext_boundary", "ADDI -1 on a small value sign-extends",
           ["ADDI"], (0, 0, 0, 0), ("addi", 14, 10, -1),
           lambda a, b, c, d: MASK64))
    add(mk("slt.equal_operands", "x < x is false",
           ["SLT"], (MIN64, MIN64, 0, 0), ("slt", 14, 10, 11),
           lambda a, b, c, d: 0))
    add(mk("sltu.equal_operands", "unsigned x < x is false",
           ["SLTU"], (MAX64, MAX64, 0, 0), ("sltu", 14, 10, 11),
           lambda a, b, c, d: 0))
    return rows


def _m_group_rows():
    """32 M rows (V-026): sign combinations, divide-by-zero, overflow,
    W semantics, and same-unit reuse."""
    def mk(name, invariant, inputs, step, expr, extra_bins=None):
        def build(inp):
            return _std_loads() + [step]
        bins = [{"kind": "gpr_final", "reg": 14, "value": None}]
        bins.extend(extra_bins or [])
        return _row(name, "m", "one declared M op with its edge operands",
                    invariant, ["M"], inputs, build, primary=(14, expr),
                    bins=bins)

    rows = []
    add = rows.append
    add(mk("mul.zero", "0 * anything is 0", (0, 0x123456789ABCDEF0, 0, 0),
           ("mul", 14, 10, 11), lambda a, b, c, d: u64(a * b)))
    add(mk("mul.max_max_low", "low half of max * max",
           (MAX64, MAX64, 0, 0), ("mul", 14, 10, 11),
           lambda a, b, c, d: u64(a * b)))
    add(mk("mul.m1_m1", "-1 * -1 is 1", (MASK64, MASK64, 0, 0),
           ("mul", 14, 10, 11), lambda a, b, c, d: u64(a * b)))
    add(mk("mulh.min_min", "high half of min * min is positive",
           (MIN64, MIN64, 0, 0), ("mulh", 14, 10, 11),
           lambda a, b, c, d: u64((sext(a, 64) * sext(b, 64)) >> 64)))
    add(mk("mulh.min_m1", "high half of min * -1",
           (MIN64, MASK64, 0, 0), ("mulh", 14, 10, 11),
           lambda a, b, c, d: u64((sext(a, 64) * sext(b, 64)) >> 64)))
    add(mk("mulh.max_max", "high half of max * max",
           (MAX64, MAX64, 0, 0), ("mulh", 14, 10, 11),
           lambda a, b, c, d: u64((sext(a, 64) * sext(b, 64)) >> 64)))
    add(mk("mulhu.max_max", "unsigned high of max * max",
           (MAX64, MAX64, 0, 0), ("mulhu", 14, 10, 11),
           lambda a, b, c, d: u64((a * b) >> 64)))
    add(mk("mulhu.min_min", "unsigned high of min * min",
           (MIN64, MIN64, 0, 0), ("mulhu", 14, 10, 11),
           lambda a, b, c, d: u64((a * b) >> 64)))
    add(mk("mulhsu.min_max", "signed*unsigned high of min * max",
           (MIN64, MAX64, 0, 0), ("mulhsu", 14, 10, 11),
           lambda a, b, c, d: u64((sext(a, 64) * b) >> 64)))
    add(mk("mulhsu.m1_m1", "signed*unsigned high of -1 * -1",
           (MASK64, MASK64, 0, 0), ("mulhsu", 14, 10, 11),
           lambda a, b, c, d: u64((sext(a, 64) * b) >> 64)))
    add(mk("mulw.wrap", "MULW wraps to 32 bits and sign-extends",
           (0x1234567800000005, 0x9ABCDEF000000003, 0, 0),
           ("mulw", 14, 10, 11),
           lambda a, b, c, d: u64(sext((sext(a & MASK32, 32) *
                                        sext(b & MASK32, 32)) & MASK32, 32))))
    add(mk("mulw.neg_neg", "MULW of two negatives is positive",
           (u64(0xFFFFFFFFFFFFFFFB), u64(0xFFFFFFFFFFFFFFFD), 0, 0),
           ("mulw", 14, 10, 11),
           lambda a, b, c, d: u64(sext((sext(a & MASK32, 32) *
                                        sext(b & MASK32, 32)) & MASK32, 32))))
    add(mk("div.exact", "exact division", (100, 4, 0, 0),
           ("div", 14, 10, 11),
           lambda a, b, c, d: u64(int(a / b)) if b else MASK64))
    add(mk("div.zero_dividend", "0 / 5 is 0", (0, 5, 0, 0),
           ("div", 14, 10, 11), lambda a, b, c, d: 0))
    add(mk("div.by_zero", "x / 0 is all-ones", (12345, 0, 0, 0),
           ("div", 14, 10, 11), lambda a, b, c, d: MASK64))
    # "0 / 0" is the same divide-by-zero invariant as "x / 0" (the spec's
    # zero-divisor rule covers both), so the unsigned 0/0 row below carries
    # the 0/0 form and no signed repeat is declared.
    add(mk("div.min_by_m1", "min / -1 saturates to min",
           (MIN64, MASK64, 0, 0), ("div", 14, 10, 11),
           lambda a, b, c, d: u64(MIN64)))
    add(mk("div.neg_by_pos", "truncation toward zero",
           (-7 & MASK64, 2, 0, 0), ("div", 14, 10, 11),
           lambda a, b, c, d: u64(int(sext(a, 64) / b))))
    add(mk("div.pos_by_neg", "negative quotient truncates up",
           (7, u64(-2), 0, 0), ("div", 14, 10, 11),
           lambda a, b, c, d: u64(int(sext(a, 64) / sext(b, 64)))))
    add(mk("divu.by_zero", "unsigned x / 0 is all-ones", (99, 0, 0, 0),
           ("divu", 14, 10, 11), lambda a, b, c, d: MASK64))
    add(mk("divu.0_by_0", "unsigned 0 / 0 is all-ones", (0, 0, 0, 0),
           ("divu", 14, 10, 11), lambda a, b, c, d: MASK64))
    add(mk("divu.max_by_1", "unsigned max / 1", (MAX64, 1, 0, 0),
           ("divu", 14, 10, 11), lambda a, b, c, d: a // b))
    add(mk("rem.by_zero", "x % 0 is x", (0xDEADBEEF, 0, 0, 0),
           ("rem", 14, 10, 11), lambda a, b, c, d: a))
    add(mk("rem.min_by_m1", "min % -1 is 0", (MIN64, MASK64, 0, 0),
           ("rem", 14, 10, 11), lambda a, b, c, d: 0))
    add(mk("rem.negative", "remainder keeps the dividend sign",
           (u64(-7), 2, 0, 0), ("rem", 14, 10, 11),
           lambda a, b, c, d: u64(sext(a, 64) % -abs(sext(b, 64))
                                  if sext(a, 64) < 0
                                  else sext(a, 64) % abs(sext(b, 64)))))
    add(mk("remu.by_zero", "unsigned x % 0 is x", (MAX64, 0, 0, 0),
           ("remu", 14, 10, 11), lambda a, b, c, d: a))
    add(mk("remu.small", "unsigned remainder", (17, 5, 0, 0),
           ("remu", 14, 10, 11), lambda a, b, c, d: a % b))
    add(mk("divw.by_zero", "word x / 0 sign-extends all-ones", (55, 0, 0, 0),
           ("divw", 14, 10, 11), lambda a, b, c, d: MASK64))
    add(mk("divw.minw_by_m1", "word min / -1 saturates", (MIN32S, MASK32, 0, 0),
           ("divw", 14, 10, 11), lambda a, b, c, d: u64(sext(MIN32S, 32))))
    add(mk("divuw.by_zero", "uword x / 0 sign-extends all-ones",
           (MAX32S, 0, 0, 0), ("divuw", 14, 10, 11), lambda a, b, c, d: MASK64))
    add(mk("remw.minw_by_m1", "word min % -1 is 0", (MIN32S, MASK32, 0, 0),
           ("remw", 14, 10, 11), lambda a, b, c, d: 0))
    add(mk("remuw.neg_dividend", "uword remainder sign-extends",
           (u64(0xFFFFFFFFFFFFFFFB), 3, 0, 0), ("remuw", 14, 10, 11),
           lambda a, b, c, d: u64(sext((a & MASK32) % b, 32))))
    # same-unit reuse: a dependent MUL immediately consuming a DIV result
    def reuse_build(inp):
        return _std_loads() + [("div", 14, 10, 11), ("mul", 14, 14, 12)]
    add(_row("muldiv.same_unit_reuse", "m",
             "a DIV result consumed as a MUL operand retires both values",
             "same execution tag reused across M ops with dependent result",
             ["MUL", "DIV"], (1000, 7, 3, 0), reuse_build,
             primary=(14, lambda a, b, c, d: u64(int(a / b) * c)),
             bins=[{"kind": "gpr_final", "reg": 14, "value": None},
                   {"kind": "counter_min", "counter": "muldiv", "value": 2}]))
    return rows


def _multi(name, group, title, invariant, covers, inputs, ops, primary,
           bins=None, expected_traps=None):
    """Generic scenario: declared input loads + an explicit op list."""
    def build(inp):
        return _std_loads() + ops
    all_bins = [{"kind": "gpr_final", "reg": primary[0], "value": None}]
    all_bins.extend(bins or [])
    return _row(name, group, title, invariant, covers, inputs, build,
                primary=primary, bins=all_bins, expected_traps=expected_traps)


def _branch_group_rows():
    """32 branch/fetch rows: every compare, both polarities, link rules,
    loopback, and fetch-boundary shapes."""
    N = MASK64  # all-ones constant for the not-taken marker

    def br(name, invariant, cmp_op, a, b, expect_taken, taken_v, nt_v,
           extra_bins=None):
        def build(inp):
            return _std_loads() + [
                (cmp_op, 10, 11, ("L", "yes")),
                ("addi", 14, 0, nt_v),
                ("jal", 0, ("L", "join")),
                ("label", "yes"),
                ("addi", 14, 0, taken_v),
                ("label", "join"),
            ]
        def expr(a_, b_, c_, d_):
            compare = {
                "beq": a_ == b_, "bne": a_ != b_,
                "blt": sext(a_, 64) < sext(b_, 64),
                "bge": sext(a_, 64) >= sext(b_, 64),
                "bltu": a_ < b_, "bgeu": a_ >= b_,
            }[cmp_op]
            return taken_v if compare else nt_v
        bins = [{"kind": "gpr_final", "reg": 14, "value": None}]
        bins.extend(extra_bins or [])
        return _row(name, "branch_fetch", "one declared compare, both "
                    "polarities reachable", invariant, [cmp_op.upper()],
                    (a, b, 0, 0), build, primary=(14, expr), bins=bins)

    rows = []
    add = rows.append
    add(br("beq.taken", "equal operands take BEQ", "beq", 5, 5, True, 1, 2))
    add(br("beq.not_taken", "differing operands fall through BEQ", "beq",
           5, 6, False, 1, 2))
    add(br("bne.taken", "differing operands take BNE", "bne", 5, 6, True,
           3, 4))
    add(br("bne.not_taken", "equal operands fall through BNE", "bne", 0, 0,
           False, 3, 4))
    add(br("blt.taken", "signed less-than takes BLT", "blt",
           u64(-5), 4, True, 5, 6))
    add(br("blt.not_taken", "signed greater-or-equal falls through BLT",
           "blt", 4, u64(-5), False, 5, 6))
    add(br("bge.taken", "signed greater takes BGE", "bge", 9, u64(-1), True,
           7, 8))
    add(br("bge.equal", "equal operands take BGE", "bge", MIN64, MIN64, True,
           7, 8))
    add(br("bltu.taken", "unsigned wrap compare takes BLTU", "bltu", 0,
           MASK64, True, 9, 10))
    add(br("bltu.not_taken", "unsigned all-ones is not below 0", "bltu",
           MASK64, 0, False, 9, 10))
    add(br("bgeu.taken", "unsigned all-ones >= 0 takes BGEU", "bgeu",
           MASK64, 1, True, 11, 12))
    add(br("bgeu.not_taken", "unsigned 0 >= 1 falls through", "bgeu", 0, 1,
           False, 11, 12))
    add(br("beq.x0_compare", "BEQ against x0 on an all-ones register", "beq",
           MASK64, 0, False, 13, 14))
    add(br("bge.self_equal", "BGE of a register with itself", "bge",
           MAXS64, MAXS64, True, 15, 16))

    def skipped(name, invariant, cmp_op, a, b, expect_taken):
        """A taken branch must skip its declared poison slots entirely."""
        def build(inp):
            return _std_loads() + [
                (cmp_op, 10, 11, ("L", "yes")),
                ("addi", 14, 10, 1),          # poison: only on fall-through
                ("addi", 15, 15, 1),
                ("label", "yes"),
            ]
        def expr(a_, b_, c_, d_):
            compare = {"beq": a_ == b_, "bltu": a_ < b_, "bne": a_ != b_,
                       "bgeu": a_ >= b_}[cmp_op]
            return u64(a_ + 1) if not compare else 0
        return _row(name, "branch_fetch",
                    "a taken branch skips its poison slots",
                    invariant, [cmp_op.upper()], (a, b, 0, 0), build,
                    primary=(14, expr),
                    bins=[{"kind": "gpr_final", "reg": 14, "value": None},
                          {"kind": "gpr_final", "reg": 15, "value": None}])
    add(skipped("beq.skips_poison", "taken BEQ leaves the fall-through addi "
        "unexecuted", "beq", 3, 3, True))
    add(skipped("bltu.skips_poison", "taken BLTU leaves the fall-through "
        "unexecuted", "bltu", 1, 9, True))
    add(skipped("bne.falls_into_poison", "not-taken BNE executes the "
        "fall-through", "bne", 8, 8, False))

    def chain(name, invariant, a, b, c, d):
        """Branch deciding on a 4-deep ALU chain."""
        def build(inp):
            return _std_loads() + [
                ("add", 20, 10, 11),
                ("xor", 20, 20, 12),
                ("add", 20, 20, 13),
                ("sub", 20, 20, 10),
                ("bne", 20, 0, ("L", "nz")),
                ("addi", 14, 0, 100),
                ("jal", 0, ("L", "join")),
                ("label", "nz"),
                ("add", 14, 20, 0),
                ("label", "join"),
            ]
        def expr(a_, b_, c_, d_):
            value = u64(((u64(a_ + b_) ^ c_) + d_) - a_)
            return u64(value + 0) if value != 0 else 100
        return _row(name, "branch_fetch", "branch decides on a 4-deep "
                    "dependency chain", invariant, ["ADD", "XOR", "SUB",
                    "BNE"], (a, b, c, d), build, primary=(14, expr),
                    bins=[{"kind": "gpr_final", "reg": 14, "value": None},
                          {"kind": "counter_min", "counter": "redirect",
                           "value": 0}])
    add(chain("bne.on_chain", "BNE consumes a four-op chain",
              0x1111111111111111, 0x2222222222222222,
              0x3333333333333333, 0x4444444444444444))
    add(chain("bne.on_chain_zero", "the same chain collapsing to zero takes "
              "the fall-through", MAX64, 1, MAX64, 0))

    def loop3(name, invariant, a, b):
        """A declared backward branch executing exactly three iterations."""
        def build(inp):
            return _std_loads() + [
                ("addi", 15, 0, 0),
                ("label", "loop"),
                ("addi", 15, 15, 1),
                ("add", 14, 14, 10),
                ("blt", 15, 11, ("L", "loop")),
            ]
        return _row(name, "branch_fetch",
                    "a backward branch executes a declared trip count",
                    invariant, ["BLT", "loop-back"], (a, b, 0, 0), build,
                    primary=(14, lambda a_, b_, c_, d_: u64(a_ * b_)),
                    bins=[{"kind": "gpr_final", "reg": 14, "value": None},
                          {"kind": "gpr_final", "reg": 15, "value": None},
                          {"kind": "counter_min", "counter": "redirect",
                           "value": 2}])
    add(loop3("blt.trip3", "three loop iterations", 3, 3))
    add(loop3("blt.trip7", "seven loop iterations", 7, 7))

    def jal_link(name, invariant):
        def build(inp):
            return [("addi", 15, 0, 7),
                    ("jal", 14, ("L", "tgt")),
                    ("addi", 15, 0, 99),           # poison: only a wrong
                                                   # link executes this
                    ("label", "tgt")]
        return _row(name, "branch_fetch", "JAL writes its own link value",
                    invariant, ["JAL"], (0, 0, 0, 0), build,
                    primary=(15, lambda a_, b_, c_, d_: 7),
                    bins=[{"kind": "gpr_final", "reg": 15, "value": 7},
                          {"kind": "gpr_final", "reg": 14, "value": None}])
    add(jal_link("jal.link_value", "the JAL link register skips the "
                 "following slot"))

    def fetch_fault(name, invariant):
        """JALR into an unmapped, 4-aligned pc: the harness's instruction
        port must report an honest access fault (cause 1, mtval = the
        faulting pc) -- never a fabricated instruction -- and the declared
        handler resumes at s9.  Every step before the resume point is a
        single instruction, and counted() gives each its own counter, so
        the resume slot (the one after the jalr) sits exactly four declared
        slots (32 bytes) past the auipc: no layout knowledge beyond the
        counted rule is needed."""
        def build(inp):
            return [
                ("addi", 9, 0, 0x77),          # trap-surviving sentinel
                ("auipc", 25, 0),              # s9 = pc(auipc)
                ("addi", 25, 25, 4 * 8),       # resume four slots later
                                               # (the slot after the jalr)
                ("lui", 20, 0x30000),          # unmapped, 4-aligned target
                ("jalr", 0, 20, 0),            # instruction access fault
                ("addi", 15, 15, 1),           # the resume lands here
                ("const", 30, LAYOUT["OBS"]),  # re-establish the obs base
            ]
        return _row(name, "branch_fetch",
                    "an unmapped fetch faults honestly and the handler "
                    "reroutes to s9", invariant, ["JALR", "fetch-fault"],
                    (0, 0, 0, 0), build, primary=(9, None),
                    bins=[{"kind": "trap_cause_eq", "cause": 1, "count": 1},
                          {"kind": "gpr_final", "reg": 9, "value": None}],
                    expected_traps=[1])
    add(fetch_fault("jalr.fetch_fault_resume", "JALR to an unmapped pc "
                    "traps cause 1 and resumes at the declared point"))

    def jalr_shapes(name, invariant, base_off, jump_off):
        """Both rows land on the slot labelled tgt (two declared slots past
        the jalr; counted() pads each slot with its counter, so the landing
        is 4 x 8 bytes past the auipc).  They differ only in which operand
        carries the displacement: the base register's addi, or the jalr's
        own immediate."""
        def build(inp):
            return [("auipc", 20, 0),
                    ("addi", 20, 20, base_off),
                    ("addi", 14, 0, 0),
                    ("jalr", 14, 20, jump_off),
                    ("addi", 15, 15, 1),
                    ("label", "tgt")]
        return _row(name, "branch_fetch", "JALR computes and links",
                    invariant, ["JALR"], (0, 0, 0, 0), build,
                    primary=(15, lambda a_, b_, c_, d_: 1),
                    bins=[{"kind": "gpr_final", "reg": 15, "value": 1},
                          {"kind": "gpr_final", "reg": 14, "value": None}])
    add(jalr_shapes("jalr.link_skip", "the base register alone carries the "
                    "JALR displacement", 4 * 8, 0))
    add(jalr_shapes("jalr.offset_zero", "a zero-adjusted base with the "
                    "displacement in the JALR itself", 0, 4 * 8))

    def seq_br(name, invariant, a, b):
        """Two adjacent branches on the same operands, opposite outcomes."""
        def build(inp):
            return _std_loads() + [
                ("beq", 10, 11, ("L", "first")),
                ("addi", 14, 0, 1),
                ("jal", 0, ("L", "second")),
                ("label", "first"),
                ("addi", 14, 0, 2),
                ("label", "second"),
                ("bne", 10, 11, ("L", "third")),
                ("addi", 15, 0, 3),
                ("jal", 0, ("L", "done")),
                ("label", "third"),
                ("addi", 15, 0, 4),
                ("label", "done"),
            ]
        def expr(a_, b_, c_, d_):
            if a_ == b_:
                first = 2
            else:
                first = 1
            second = 4 if a_ != b_ else 3
            return u64(first)
        def expr15(a_, b_, c_, d_):
            return 4 if a_ != b_ else 3
        return _row(name, "branch_fetch",
                    "two adjacent branches resolve in opposite directions",
                    invariant, ["BEQ", "BNE"], (a, b, 0, 0), build,
                    primary=(14, expr),
                    bins=[{"kind": "gpr_final", "reg": 14, "value": None},
                          {"kind": "gpr_final", "reg": 15, "value": None},
                          {"kind": "counter_min", "counter": "redirect",
                           "value": 1}])
    add(seq_br("beq_bne.opp", "BEQ taken then BNE not-taken", 5, 5))
    add(seq_br("beq_bne.opp2", "BEQ not-taken then BNE taken", 5, 6))

    def load_use_br(name, invariant, a, b):
        def build(inp):
            return [("const", 20, LAYOUT["SAFE_BASE"]),
                    ("sd", 10, 20, 0),
                    ("ld", 21, 20, 0),
                    ("beq", 21, 11, ("L", "eq")),
                    ("addi", 14, 0, 1),
                    ("jal", 0, ("L", "join")),
                    ("label", "eq"),
                    ("addi", 14, 0, 2),
                    ("label", "join")]
        def expr(a_, b_, c_, d_):
            return 2 if u64(a_) == u64(b_) else 1
        return _row(name, "branch_fetch",
                    "a branch decides on a freshly loaded value",
                    invariant, ["LD", "BEQ"], (a, b, 0, 0), build,
                    primary=(14, expr),
                    bins=[{"kind": "gpr_final", "reg": 14, "value": None}])
    add(load_use_br("beq.load_use", "load-to-branch dependency", 0x55, 0x55))
    add(load_use_br("bne.load_use_miss", "load-to-branch dependency, "
                    "not-taken side", 0x55, 0x66))

    def br(name, invariant, cmp_op, a, b, expect_taken, taken_v, nt_v,
           extra_bins=None):
        def build(inp):
            return _std_loads() + [
                (cmp_op, 10, 11, ("L", "yes")),
                ("addi", 14, 0, nt_v),
                ("jal", 0, ("L", "join")),
                ("label", "yes"),
                ("addi", 14, 0, taken_v),
                ("label", "join"),
            ]
        def expr(a_, b_, c_, d_):
            compare = {
                "beq": a_ == b_, "bne": a_ != b_,
                "blt": sext(a_, 64) < sext(b_, 64),
                "bge": sext(a_, 64) >= sext(b_, 64),
                "bltu": a_ < b_, "bgeu": a_ >= b_,
            }[cmp_op]
            return taken_v if compare else nt_v
        bins = [{"kind": "gpr_final", "reg": 14, "value": None}]
        bins.extend(extra_bins or [])
        return _row(name, "branch_fetch", "one declared compare, both "
                    "polarities reachable", invariant, [cmp_op.upper()],
                    (a, b, 0, 0), build, primary=(14, expr), bins=bins)

    add(br("beq.x0_vs_x0", "BEQ of x0 with x0 takes the branch", "beq", 0,
           0, True, 21, 22))
    add(br("blt.min_vs_max", "signed min < max takes BLT", "blt", MIN64,
           MAX64, True, 23, 24))
    add(br("bgeu.wrap_pair", "unsigned pair (0, all-ones) orders by BGEU",
           "bgeu", MASK64, 0, True, 25, 26))
    return rows


def _loadstore_group_rows():
    """32 load/store rows: sizes, sign rules, partial windows, overlap,
    forwarding, guard/ledger neighbourhoods, and every recoverable fault."""
    rows = []
    add = rows.append

    def mem(name, invariant, covers, inputs, ops, primary, bins=None,
            traps=None):
        return _multi(name, "load_store",
                      "declared memory stimulus on the safe window",
                      invariant, covers, inputs, ops, primary, bins, traps)

    S = LAYOUT["SAFE_BASE"]
    add(mem("ld_sd.roundtrip", "a stored doubleword loads back exactly",
            ["LD", "SD"], (0x0123456789ABCDEF, 0, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("ld", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(a))))
    add(mem("lb.sign_80", "LB of 0x80 sign-extends",
            ["LB"], (0x80, 0, 0, 0),
            [("const", 20, S), ("sb", 10, 20, 0), ("lb", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(sext(a & 0xFF, 8)))))
    add(mem("lbu.80_unsigned", "LBU of 0x80 zero-extends",
            ["LBU"], (0x80, 0, 0, 0),
            [("const", 20, S), ("sb", 10, 20, 0), ("lbu", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(a & 0xFF))))
    add(mem("lh.sign_8000", "LH of 0x8000 sign-extends",
            ["LH"], (0x8000, 0, 0, 0),
            [("const", 20, S), ("sh", 10, 20, 0), ("lh", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(sext(a & 0xFFFF, 16)))))
    add(mem("lhu.8000_unsigned", "LHU zero-extends",
            ["LHU"], (0x8000, 0, 0, 0),
            [("const", 20, S), ("sh", 10, 20, 0), ("lhu", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(a & 0xFFFF))))
    add(mem("lw.sign_80000000", "LW of the 32-bit sign pattern",
            ["LW"], (MIN32S, 0, 0, 0),
            [("const", 20, S), ("sw", 10, 20, 0), ("lw", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(sext(a & MASK32, 32)))))
    add(mem("lwu.80000000", "LWU zero-extends the same pattern",
            ["LWU"], (MIN32S, 0, 0, 0),
            [("const", 20, S), ("sw", 10, 20, 0), ("lwu", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(a & MASK32))))
    add(mem("sb.into_sd_window", "SB overwrites byte 0 of a stored word",
            ["SB", "SD"], (0x1122334455667788, 0xAA, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("sb", 11, 20, 0),
             ("ld", 14, 20, 0)],
            (14, lambda a, b, c, d: u64((u64(a) & u64(~0xFF & MASK64)) |
                                        (b & 0xFF)))))
    add(mem("sh.into_sd_window", "SH overwrites bytes 2..3 of a stored word",
            ["SH", "SD"], (0x1122334455667788, 0xBEEF, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("sh", 11, 20, 2),
             ("ld", 14, 20, 0)],
            (14, lambda a, b, c, d: u64((u64(a) & u64(~0xFFFF0000 & MASK64))
                                        | u64((b & 0xFFFF) << 16)))))
    add(mem("sw.then_sd_rewrites", "SW then SD: the doubleword wins",
            ["SW", "SD"], (0xDEADBEEF, 0x0F0F0F0F0F0F0F0F, 0, 0),
            [("const", 20, S), ("sw", 10, 20, 0), ("sd", 11, 20, 0),
             ("lwu", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(b & MASK32))))
    add(mem("sd_forward.load_after", "a load right after its own store reads "
            "the new value", ["SD", "LD"], (0xFEEDFACECAFE, 0, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("ld", 14, 20, 0),
             ("ld", 15, 20, 0)],
            (15, lambda a, b, c, d: u64(a))))
    add(mem("overlap.two_stores_last_wins", "two stores to one address: the "
            "second wins", ["SD"], (0x1111111111111111, 0x2222222222222222,
                                    0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("sd", 11, 20, 0),
             ("ld", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(b))))
    add(mem("guards.stay_zero", "the low guard region still reads zero",
            ["LD"], (0, 0, 0, 0),
            [("const", 20, LAYOUT["GUARD_LO"]),
             ("lbu", 14, 20, 0), ("lbu", 15, 20, 63)],
            (15, lambda a, b, c, d: 0),
            [{"kind": "gpr_final", "reg": 14, "value": 0}]))
    add(mem("obs_neighbour.load_status", "the program-status neighbour still "
            "reads zero", ["LD"], (0, 0, 0, 0),
            [("const", 20, LAYOUT["PROG_STATUS"]), ("ld", 14, 20, 0)],
            (14, lambda a, b, c, d: 0)))
    add(mem("misaligned.ld_trap", "LD at offset +1 traps misaligned and "
            "resumes", ["LD"], (0x5A5A5A5A5A5A5A5A, 0, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0),
             ("ld", 14, 20, 1),
             ("const", 30, LAYOUT["OBS"]),
             ("ld", 15, 20, 0)],
            (15, lambda a, b, c, d: u64(a)),
            bins=[{"kind": "trap_cause_eq", "cause": 4, "count": 1}],
            traps=[4]))
    add(mem("misaligned.sd_trap", "SD at offset +2 traps and leaves the "
            "window intact", ["SD"], (0x3C3C3C3C3C3C3C3C, 0, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0),
             ("sd", 10, 20, 2),
             ("const", 30, LAYOUT["OBS"]),
             ("ld", 15, 20, 0)],
            (15, lambda a, b, c, d: u64(a)),
            bins=[{"kind": "trap_cause_eq", "cause": 6, "count": 1}],
            traps=[6]))
    add(mem("unmapped.ld_trap", "LD from an unmapped, aligned address traps "
            "access-fault", ["LD"], (0, 0, 0, 0),
            [("const", 20, 0x30000000), ("ld", 14, 20, 0),
             ("const", 30, LAYOUT["OBS"])],
            (14, None),
            bins=[{"kind": "trap_cause_eq", "cause": 5, "count": 1}],
            traps=[5]))
    add(mem("unmapped.sd_trap", "SD to an unmapped, aligned address traps "
            "and stores nothing", ["SD"], (0xABABABABABABABAB, 0, 0, 0),
            [("const", 20, 0x30000000), ("sd", 10, 20, 0),
             ("const", 30, LAYOUT["OBS"]),
             ("const", 20, S), ("sd", 15, 20, 0), ("ld", 14, 20, 0)],
            (14, lambda a, b, c, d: 0),
            bins=[{"kind": "trap_cause_eq", "cause": 7, "count": 1}],
            traps=[7]))
    add(mem("bootrom.sd_trap", "a store into the read-only boot ROM traps "
            "access-fault", ["SD"], (0x77, 0, 0, 0),
            [("const", 20, 0x100), ("sd", 10, 20, 0),
             ("const", 30, LAYOUT["OBS"])],
            (14, None),
            bins=[{"kind": "trap_cause_eq", "cause": 7, "count": 1}],
            traps=[7]))
    add(mem("uart.sb_device", "a byte store to the UART reaches the device "
            "once", ["SB"], (0x4D, 0, 0, 0),
            [("const", 20, oracle.UART_BASE), ("sb", 10, 20, 0),
             ("const", 30, LAYOUT["OBS"])],
            (14, None),
            bins=[{"kind": "mmio_write_eq", "addr": oracle.UART_BASE,
                   "count": 1}]))
    add(mem("uart.sw_base", "a word store at the UART base streams four "
            "bytes", ["SW"], (0x6F736D6F, 0, 0, 0),
            [("const", 20, oracle.UART_BASE), ("sw", 10, 20, 0),
             ("const", 30, LAYOUT["OBS"])],
            (14, None),
            bins=[{"kind": "mmio_write_eq", "addr": oracle.UART_BASE,
                   "count": 1}]))
    add(mem("stack.sp_relative", "the boot stack is a normal RAM window",
            ["SD", "LD"], (0x5151515151515151, 0, 0, 0),
            [("sd", 10, 2, -8), ("ld", 14, 2, -8)],
            (14, lambda a, b, c, d: u64(a))))
    add(mem("chain.store_load_store", "store-load-store through one address",
            ["SD", "LD"], (1, 2, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("ld", 21, 20, 0),
             ("add", 21, 21, 11), ("sd", 21, 20, 0), ("ld", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(a + b))))
    add(mem("pointer_chase.two_deep", "a loaded pointer feeds the next load",
            ["LD"], (8, 0xC0DEC0DEC0DEC0DE, 0, 0),
            [("const", 20, S), ("sd", 11, 20, 8), ("sd", 20, 20, 0),
             ("ld", 21, 20, 0), ("ld", 14, 21, 0)],
            (14, lambda a, b, c, d: u64(b))))
    add(mem("multi.loads_same_addr", "four loads of one address all agree",
            ["LD"], (0x9876543210ABCD, 0, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("ld", 21, 20, 0),
             ("ld", 22, 20, 0), ("ld", 23, 20, 0), ("ld", 24, 20, 0),
             ("add", 14, 21, 22), ("add", 14, 14, 23), ("add", 14, 14, 24)],
            (14, lambda a, b, c, d: u64(4 * a))))
    add(mem("multi.four_stores", "four stores land in order in one window",
            ["SD"], (0x0102030405060708, 0, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("sd", 10, 20, 8),
             ("sd", 10, 20, 16), ("sd", 10, 20, 24),
             ("ld", 14, 20, 24)],
            (14, lambda a, b, c, d: u64(a)),
            bins=[{"kind": "mem_store_eq", "count": 4},
                  {"kind": "mem_load_eq", "count": 1}]))
    add(mem("sb.neighbors_kept", "SB leaves its neighbour bytes intact",
            ["SD", "SB"], (0xFFFFFFFFFFFFFFFF, 0x00, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("sb", 11, 20, 3),
             ("ld", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(0xFFFFFFFFFF00FFFF))))
    add(mem("lh.store_then_load", "LH reads back the halfword a SH wrote",
            ["SD", "LH"], (0x0001000200030004, 0, 0, 0),
            [("const", 20, S + 16), ("sh", 10, 20, 0),
             ("lh", 14, 20, 0)],
            (14, lambda a, b, c, d: u64(sext(a & 0xFFFF, 16)))))
    add(mem("sw.high_half", "SW writes the high half of a window word",
            ["SD", "SW", "LWU"], (0, 0xDEADBEEF, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("sw", 11, 20, 4),
             ("lwu", 14, 20, 4)],
            (14, lambda a, b, c, d: u64(b & MASK32))))
    add(mem("three_deep.chain", "three dependent window words",
            ["SD", "LD"], (3, 0, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0),
             ("ld", 21, 20, 0), ("addi", 21, 21, 1), ("sd", 21, 20, 8),
             ("ld", 22, 20, 8), ("addi", 22, 22, 1), ("sd", 22, 20, 16),
             ("ld", 14, 20, 16)],
            (14, lambda a, b, c, d: u64(a + 2))))
    add(mem("store.then_two_loads", "one store feeds two loads of different "
            "widths", ["SD", "LD", "LBU"], (0x8899AABBCCDDEEFF, 0, 0, 0),
            [("const", 20, S), ("sd", 10, 20, 0), ("ld", 21, 20, 0),
             ("lbu", 14, 20, 7)],
            (14, lambda a, b, c, d: u64(a >> 56))))
    add(mem("misaligned.lh_trap", "LH at +2 from an 8-aligned base is "
            "aligned; at +1 it traps", ["LH"], (0x7FFE, 0, 0, 0),
            [("const", 20, S), ("sh", 10, 20, 0),
             ("lh", 14, 20, 1),
             ("const", 30, LAYOUT["OBS"])],
            (14, None),
            bins=[{"kind": "trap_cause_eq", "cause": 4, "count": 1}],
            traps=[4]))
    return rows


def _csr_trap_group_rows():
    """32 CSR/trap rows: the whitelisted CSR set, x0 discard forms,
    deliberate illegal encodings, and trap-bookkeeping observations."""
    rows = []
    add = rows.append

    def csr(name, invariant, covers, inputs, ops, primary, bins=None):
        return _multi(name, "csr_trap", "declared CSR stimulus",
                      invariant, covers, inputs, ops, primary, bins)

    add(csr("csrrw.mscratch_roundtrip", "CSRRW writes mscratch and returns "
            "its old value", ["CSRRW", "mscratch"], (0x1111222233334444, 0, 0, 0),
            [("csrrw", 14, 0x340, 10), ("csrrs", 15, 0x340, 0)],
            (15, lambda a, b, c, d: u64(a))))
    add(csr("csrrs.set_bits", "CSRRS sets only the masked bits",
            ["CSRRS"], (0x000000000000F0F0, 0x0000000000000F0F, 0, 0),
            [("csrrw", 0, 0x340, 10), ("csrrs", 14, 0x340, 11),
             ("csrrs", 15, 0x340, 0)],
            (15, lambda a, b, c, d: u64(a | b))))
    add(csr("csrrc.clear_bits", "CSRRC clears only the masked bits",
            ["CSRRC"], (0xFFFFFFFFFFFFFFFF, 0x000000000000FFFF, 0, 0),
            [("csrrw", 0, 0x340, 10), ("csrrc", 14, 0x340, 11),
             ("csrrs", 15, 0x340, 0)],
            (15, lambda a, b, c, d: u64(a & ~b & MASK64))))
    add(csr("csrrs.x0_no_write", "CSRRS with x0 reads without writing",
            ["CSRRS", "x0"], (0x1234, 0, 0, 0),
            [("csrrw", 0, 0x340, 10), ("csrrs", 14, 0x340, 0),
             ("csrrw", 15, 0x340, 0)],
            (15, lambda a, b, c, d: u64(a))))
    add(csr("csrrwi.immediate", "CSRRWI writes the 5-bit immediate",
            ["CSRRWI"], (0, 0, 0, 0),
            [("csrrwi", 14, 0x340, 0x15), ("csrrs", 15, 0x340, 0)],
            (15, lambda a, b, c, d: 0x15)))
    add(csr("csrrsi.set_imm", "CSRRSI ORs the immediate",
            ["CSRRSI"], (0xF0, 0, 0, 0),
            [("csrrw", 0, 0x340, 10), ("csrrsi", 14, 0x340, 0x0F),
             ("csrrs", 15, 0x340, 0)],
            (15, lambda a, b, c, d: u64(a | 0x0F))))
    add(csr("csrrci.clear_imm", "CSRRCI ANDs the inverted immediate",
            ["CSRRCI"], (0xFF, 0, 0, 0),
            [("csrrw", 0, 0x340, 10), ("csrrci", 14, 0x340, 0x0F),
             ("csrrs", 15, 0x340, 0)],
            (15, lambda a, b, c, d: u64(a & ~0x0F & MASK64))))
    add(csr("csrrw.rd_x0", "CSRRW with rd=x0 discards the old value but "
            "writes", ["CSRRW", "x0"], (0x77, 0, 0, 0),
            [("csrrw", 0, 0x340, 10), ("csrrw", 0, 0x340, 0),
             ("csrrs", 14, 0x340, 0)],
            (14, lambda a, b, c, d: 0)))
    add(csr("mtvec.write_readback", "mtvec stores the handler base",
            ["CSRRW", "mtvec"], (0, 0, 0, 0),
            [("const", 20, LAYOUT["HANDLER_BASE"]),
             ("csrrw", 14, 0x305, 20), ("csrrs", 15, 0x305, 0)],
            (15, lambda a, b, c, d: LAYOUT["HANDLER_BASE"])))
    add(csr("mscratch.survives_alu", "mscratch is a full 64-bit register",
            ["CSRRW"], (MASK64, 0, 0, 0),
            [("csrrw", 0, 0x340, 10), ("csrrs", 14, 0x340, 0)],
            (14, lambda a, b, c, d: u64(a))))

    def ecall_recover(name, invariant, sentinel):
        def build(inp):
            return [("addi", 9, 0, sentinel),
                    ("const", 26, 0),
                    ("ecall",),
                    ("const", 30, LAYOUT["OBS"])]
        return _row(name, "csr_trap", "ECALL traps, the handler resumes at "
                    "epc+4, and the body continues",
                    invariant, ["ECALL", "MRET"], (0, 0, 0, 0), build,
                    primary=(9, None),
                    bins=[{"kind": "trap_cause_eq", "cause": 11, "count": 1},
                          {"kind": "gpr_final", "reg": 9, "value": None}],
                    expected_traps=[11])
    add(ecall_recover("ecall.recover", "a markerless ECALL recovers", 0x5A))
    add(_row("ecall.recover_second", "csr_trap", "ECALL traps, the handler "
             "resumes at epc+4, and the body continues",
             "a second ECALL after one recovery also recovers",
             ["ECALL", "MRET"], (0, 0, 0, 0),
             lambda inp: [("addi", 9, 0, 0x22), ("const", 26, 0),
                          ("ecall",), ("ecall",),
                          ("const", 30, LAYOUT["OBS"])],
             primary=(9, None),
             bins=[{"kind": "trap_cause_eq", "cause": 11, "count": 2},
                   {"kind": "gpr_final", "reg": 9, "value": None}],
             expected_traps=[11, 11]))

    def ebreak_recover(name, invariant, sentinel):
        def build(inp):
            return [("addi", 9, 0, sentinel),
                    ("ebreak",),
                    ("const", 30, LAYOUT["OBS"])]
        return _row(name, "csr_trap", "EBREAK traps cause 3 and recovers",
                    invariant, ["EBREAK"], (0, 0, 0, 0), build,
                    primary=(9, None),
                    bins=[{"kind": "trap_cause_eq", "cause": 3, "count": 1}],
                    expected_traps=[3])
    add(ebreak_recover("ebreak.recover", "breakpoint recovery", 0x11))
    add(_row("ebreak.after_ecall", "csr_trap", "EBREAK traps cause 3 and "
             "recovers", "ECALL then EBREAK occupy two ledger slots",
             ["EBREAK", "ECALL"], (0, 0, 0, 0),
             lambda inp: [("addi", 9, 0, 0x33), ("const", 26, 0),
                          ("ecall",), ("ebreak",),
                          ("const", 30, LAYOUT["OBS"])],
             primary=(9, None),
             bins=[{"kind": "trap_cause_eq", "cause": 11, "count": 1},
                   {"kind": "trap_cause_eq", "cause": 3, "count": 1}],
             expected_traps=[11, 3]))

    def illegal(name, invariant, raw_word, cause_note):
        def build(inp):
            return [("addi", 9, 0, 0x2A),
                    ("word", raw_word),
                    ("const", 30, LAYOUT["OBS"])]
        return _row(name, "csr_trap", "a declared illegal encoding traps "
                    "cause 2 with mtval = the word",
                    invariant, ["ILLEGAL"], (0, 0, 0, 0), build,
                    primary=(9, None),
                    bins=[{"kind": "trap_cause_eq", "cause": 2, "count": 1}],
                    expected_traps=[2])
    add(illegal("illegal.custom0", "custom-0 opcode 0x0B is illegal",
                0x0000000B, "custom-0"))
    add(illegal("illegal.custom1", "custom-1 opcode 0x2B is illegal",
                0x0000002B, "custom-1"))
    # RV64 STORE funct3: 0=SB 1=SH 2=SW 3=SD; 4..7 are reserved (unimp).
    # 0x00004023 = imm 0, rs1 0, rs2 0, funct3 4, opcode 0x23.
    add(illegal("illegal.store_f3_4", "STORE funct3=4 is reserved",
                0x00004023, "store funct3"))
    add(illegal("illegal.load_f3_7", "LOAD funct3=7 is reserved",
                0x0000F383, "load funct3"))
    add(illegal("illegal.custom3_opcode", "opcode 0x7F decodes to nothing "
                "and is illegal at dispatch", 0x0000007F, "opcode 0x7F"))
    add(illegal("illegal.word_zero", "the all-zero word is illegal",
                0x00000000, "zero word"))
    # OP-IMM-32 funct3=0 (ADDIW) accepts any sign-extended immediate, so no
    # funct7 in that lane is reserved.  The genuinely reserved lane is
    # funct3=1 (SLLIW): imm[11:5] must be zero in RV64I.
    # 0x0400101B has funct7=0000010, rd=rs1=0, funct3=1 and imm=0x040;
    # unlike funct7=0000100 (SLLI.UW in Zba), this encoding is reserved.
    add(illegal("illegal.slliw_funct7", "SLLIW with funct7=0000010 is "
                "reserved", 0x0400101B, "op-imm-32 funct7"))

    def two_traps(name, invariant):
        def build(inp):
            return [("addi", 9, 0, 0x33),
                    ("word", 0x0000000B),
                    ("const", 20, 0x30000000),
                    ("ld", 14, 20, 0),
                    ("const", 30, LAYOUT["OBS"]),
                    ("csrrs", 15, 0x342, 0)]
        return _row(name, "csr_trap", "two traps in one body occupy two "
                    "ledger slots; mcause names the latest",
                    invariant, ["ILLEGAL", "LD"], (0, 0, 0, 0), build,
                    primary=(15, None),
                    bins=[{"kind": "trap_cause_eq", "cause": 2, "count": 1},
                          {"kind": "trap_cause_eq", "cause": 5, "count": 1}],
                    expected_traps=[2, 5])
    add(two_traps("two_traps.illegal_then_fault", "illegal, then load fault"))

    def mcause_after(name, invariant, trap_cause):
        def build(inp):
            return [("word", 0x0000000B),
                    ("const", 30, LAYOUT["OBS"]),
                    ("csrrs", 14, 0x342, 0)]
        return _row(name, "csr_trap", "mcause read back after recovery names "
                    "the trap",
                    invariant, ["CSRRS", "mcause"], (0, 0, 0, 0), build,
                    primary=(14, lambda a, b, c, d: trap_cause),
                    bins=[{"kind": "gpr_final", "reg": 14, "value": None}],
                    expected_traps=[trap_cause])
    add(mcause_after("mcause.readback_illegal", "mcause = 2 after an "
                     "illegal trap", 2))

    def mtval_after(name, invariant, raw_word):
        def build(inp):
            return [("word", raw_word),
                    ("const", 30, LAYOUT["OBS"]),
                    ("csrrs", 14, 0x343, 0)]
        return _row(name, "csr_trap", "mtval holds the illegal word",
                    invariant, ["CSRRS", "mtval"], (0, 0, 0, 0), build,
                    primary=(14, lambda a, b, c, d: raw_word),
                    bins=[{"kind": "gpr_final", "reg": 14, "value": None}],
                    expected_traps=[2])
    add(mtval_after("mtval.readback_illegal", "mtval = the declared illegal "
                    "word", 0x0000000B))

    def mepc_after(name, invariant):
        def build(inp):
            return [("word", 0x0000000B),
                    ("const", 30, LAYOUT["OBS"]),
                    ("csrrs", 14, 0x341, 0)]
        return _row(name, "csr_trap", "mepc names the trapping instruction",
                    invariant, ["CSRRS", "mepc"], (0, 0, 0, 0), build,
                    primary=(14, None),
                    bins=[{"kind": "gpr_final", "reg": 14, "value": None}],
                    expected_traps=[2])
    add(mepc_after("mepc.readback_illegal", "mepc = the illegal instruction "
                   "pc"))

    def mscratch_after_trap(name, invariant, preset):
        def build(inp):
            return [("csrrw", 0, 0x340, 10),
                    ("addi", 9, 0, 0x44),
                    ("ecall",),
                    ("const", 30, LAYOUT["OBS"]),
                    ("csrrw", 0, 0x340, 10),
                    ("csrrs", 14, 0x340, 0)]
        return _row(name, "csr_trap", "the handler's mscratch exchange is "
                    "declared: mscratch reads back only what the body "
                    "re-writes", invariant, ["ECALL", "mscratch"],
                    (preset, 0, 0, 0), build,
                    primary=(14, lambda a, b, c, d: u64(a)),
                    bins=[{"kind": "trap_cause_eq", "cause": 11, "count": 1}],
                    expected_traps=[11])
    add(mscratch_after_trap("mscratch.rewritten_after_trap", "the body re-"
                            "establishes mscratch after recovery", 0xBEEF))

    def ledger_obs(name, invariant, expected_count):
        def build(inp):
            return [("const", 20, LAYOUT["LEDGER_COUNT"]),
                    ("ld", 14, 20, 0),
                    ("word", 0x0000002B),
                    ("const", 30, LAYOUT["OBS"])]
        return _row(name, "csr_trap", "the ledger count is observable from "
                    "the body",
                    invariant, ["ledger"], (0, 0, 0, 0), build,
                    primary=(14, lambda a, b, c, d: expected_count),
                    bins=[{"kind": "trap_cause_eq", "cause": 2, "count": 1}],
                    expected_traps=[2])
    add(ledger_obs("ledger.count_before_trap", "the body reads the ledger "
                   "count before its own trap", 0))

    add(csr("mtval.write_readback", "mtval stores an explicit body write",
            ["CSRRW", "mtval"], (0x123456789ABCDEF0, 0, 0, 0),
            [("csrrw", 14, 0x343, 10), ("csrrs", 15, 0x343, 0)],
            (15, lambda a, b, c, d: u64(a))))
    add(csr("mcause.write_readback", "mcause stores an explicit body write",
            ["CSRRW", "mcause"], (0x2A, 0, 0, 0),
            [("csrrw", 14, 0x342, 10), ("csrrs", 15, 0x342, 0)],
            (15, lambda a, b, c, d: u64(a))))
    add(csr("mtvec.readback_handler_base", "mtvec reads back the handler "
            "base the boot installed", ["CSRRS", "mtvec"],
            (0, 0, 0, 0),
            [("csrrs", 14, 0x305, 0)],
            (14, lambda a, b, c, d: LAYOUT["HANDLER_BASE"])))
    add(csr("csrrsi.zimm0_clears", "CSRRSI with zimm 0 still writes zero",
            ["CSRRSI"], (0xFF, 0, 0, 0),
            [("csrrw", 0, 0x340, 10), ("csrrsi", 0, 0x340, 0),
             ("csrrs", 14, 0x340, 0)],
            (14, lambda a, b, c, d: 0)))
    add(csr("csrrc.x0_no_write", "CSRRC with x0 reads without writing",
            ["CSRRC", "x0"], (0x5A5A, 0, 0, 0),
            [("csrrw", 0, 0x340, 10), ("csrrc", 14, 0x340, 0),
             ("csrrw", 15, 0x340, 0)],
            (15, lambda a, b, c, d: u64(a))))
    return rows


def _rename_group_rows():
    """32 rename/flush rows: WAW/WAR/RAW hazards, same-cycle destination
    reuse, window pressure, and recovery across control flow."""
    rows = []
    add = rows.append

    def rn(name, invariant, covers, inputs, ops, primary, bins=None):
        return _multi(name, "rename_flush", "declared hazard stimulus",
                      invariant, covers, inputs, ops, primary, bins)

    add(rn("waw.back_to_back", "two writes to one register: the younger "
           "wins", ["WAW", "ADDI"], (0, 0, 0, 0),
           [("addi", 14, 0, 1), ("addi", 14, 0, 2)],
           (14, lambda a, b, c, d: 2)))
    add(rn("waw.three_deep", "three writes to one register", ["WAW"],
           (0, 0, 0, 0),
           [("addi", 14, 0, 1), ("addi", 14, 0, 2), ("addi", 14, 0, 3)],
           (14, lambda a, b, c, d: 3)))
    add(rn("waw.split_by_independent", "an independent op between two WAW "
           "writes", ["WAW"], (5, 7, 0, 0),
           [("addi", 14, 0, 1), ("add", 15, 10, 11), ("addi", 14, 0, 2),
            ("add", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(2 + a + b))))
    add(rn("waw.x0_writes", "writes to x0 leave reads at zero", ["x0"],
           (MAX64, 0, 0, 0),
           [("addi", 0, 0, 1), ("add", 14, 10, 0), ("addi", 0, 0, 2),
            ("add", 14, 14, 0)],
           (14, lambda a, b, c, d: u64(a))))
    add(rn("raw.chain6", "a six-deep RAW chain carries every value",
           ["RAW"], (3, 5, 0, 0),
           [("add", 14, 10, 11), ("add", 14, 14, 10), ("add", 14, 14, 11),
            ("add", 14, 14, 10), ("add", 14, 14, 11), ("addi", 14, 14, 1)],
           (14, lambda a, b, c, d: u64(3 * a + 3 * b + 1))))
    add(rn("war.overwrite_between_reads", "a WAR pair keeps both reads "
           "correct", ["WAR"], (10, 20, 0, 0),
           [("add", 14, 10, 0), ("add", 10, 11, 0), ("sub", 15, 10, 14)],
           (15, lambda a, b, c, d: u64(b - a))))
    add(rn("war.same_cycle_swap", "a register rewritten and re-read in one "
           "window", ["WAR"], (100, 55, 0, 0),
           [("add", 20, 10, 0), ("add", 10, 11, 0), ("add", 21, 10, 20),
            ("sub", 14, 21, 20)],
           (14, lambda a, b, c, d: u64(b))))
    add(rn("raw.far_producer", "a consumer thirty slots after its producer",
           ["RAW"], (0x1234, 0, 0, 0),
           [("addi", 20, 10, 0)] +
           [("addi", 21, 21, 1) for _ in range(29)] +
           [("add", 14, 20, 21)],
           (14, lambda a, b, c, d: u64(a + 29))))
    add(rn("window.twelve_serial", "twelve serial ops keep the issue window "
           "busy", ["RAW"], (1, 0, 0, 0),
           [("addi", 14, 10, 0)] +
           [("addi", 14, 14, 1) for _ in range(11)],
           (14, lambda a, b, c, d: u64(a + 11))))
    add(rn("window.eight_independent", "eight independent destinations",
           ["alloc"], (2, 3, 5, 7),
           [("add", 14, 10, 11), ("add", 15, 12, 13), ("add", 16, 10, 12),
            ("add", 17, 11, 13), ("add", 18, 14, 15), ("add", 19, 16, 17),
            ("add", 20, 14, 16), ("add", 21, 18, 20), ("add", 14, 21, 19)],
           (14, lambda a, b, c, d: u64(4 * a + 3 * b + 3 * c + 2 * d))))
    add(rn("waw.round_robin", "four destinations overwritten round-robin "
           "three times", ["WAW"], (1, 2, 3, 4),
           [("add", 14, 10, 10), ("add", 15, 11, 11), ("add", 16, 12, 12),
            ("add", 17, 13, 13)] * 1 +
           [("add", 14, 15, 15), ("add", 15, 14, 14), ("add", 16, 17, 17),
            ("add", 17, 16, 16)] * 1 +
           [("add", 14, 16, 0)],
           (14, lambda a, b, c, d: u64(4 * d))))
    add(rn("raw.cross_branch", "a RAW chain crossing a taken branch",
           ["RAW", "BEQ"], (7, 0, 0, 0),
           [("addi", 20, 10, 0), ("beq", 20, 10, ("L", "eq")),
            ("addi", 21, 0, 99), ("jal", 0, ("L", "join")),
            ("label", "eq"), ("addi", 21, 20, 1), ("label", "join"),
            ("add", 14, 21, 20)],
           (14, lambda a, b, c, d: u64(2 * a + 1))))
    add(rn("raw.across_mispredict_shape", "values survive alternating "
           "branches", ["BEQ", "RAW"], (5, 5, 9, 0),
           [("addi", 20, 10, 0), ("beq", 20, 11, ("L", "a")),
            ("addi", 21, 0, 1), ("jal", 0, ("L", "b")),
            ("label", "a"), ("addi", 21, 0, 2), ("label", "b"),
            ("add", 22, 21, 12), ("add", 14, 22, 20)],
           (14, lambda a, b, c, d: u64(2 + c + a))))
    add(rn("flush.recovery_values", "a not-taken branch leaves all values "
           "in place", ["BNE"], (4, 6, 0, 0),
           [("addi", 20, 10, 0), ("bne", 20, 11, ("L", "no")),
            ("addi", 21, 0, 111), ("jal", 0, ("L", "j")),
            ("label", "no"), ("addi", 21, 0, 222), ("label", "j"),
            ("add", 14, 21, 20)],
           (14, lambda a, b, c, d: u64(222 + a))))
    add(rn("flush.two_checkpoint_branches", "two nested taken branches",
           ["BEQ"], (6, 6, 3, 0),
           [("beq", 10, 11, ("L", "outer")),
            ("addi", 21, 0, 1), ("jal", 0, ("L", "done")),
            ("label", "outer"),
            ("beq", 12, 12, ("L", "inner")),
            ("addi", 21, 0, 2), ("jal", 0, ("L", "done")),
            ("label", "inner"), ("addi", 21, 0, 3), ("label", "done"),
            ("add", 14, 21, 21)],
           (14, lambda a, b, c, d: 6)))
    add(rn("waw.after_branch_both_arms", "the executed arm's write wins",
           ["WAW", "BEQ"], (2, 2, 0, 0),
           [("beq", 10, 11, ("L", "arm")),
            ("addi", 14, 0, 10), ("jal", 0, ("L", "join")),
            ("label", "arm"), ("addi", 14, 0, 20), ("label", "join"),
            ("addi", 14, 14, 1)],
           (14, lambda a, b, c, d: 21)))
    add(rn("raw.three_consumers", "one producer, three consumers", ["RAW"],
           (9, 0, 0, 0),
           [("addi", 20, 10, 0), ("add", 14, 20, 20), ("add", 15, 20, 21),
            ("add", 16, 15, 14), ("add", 14, 16, 20)],
           (14, lambda a, b, c, d: u64(4 * a))))
    add(rn("window.double_rename_pressure", "sixteen consecutive "
           "destinations then one consumer", ["alloc"],
           (1, 2, 3, 4),
           [("addi", 14, 10, 0), ("addi", 15, 11, 0), ("addi", 16, 12, 0),
            ("addi", 17, 13, 0), ("addi", 18, 10, 1), ("addi", 19, 11, 1),
            ("addi", 20, 12, 1), ("addi", 21, 13, 1), ("addi", 22, 10, 2),
            ("addi", 23, 11, 2), ("addi", 24, 12, 2), ("addi", 25, 13, 2),
            ("add", 14, 14, 15), ("add", 14, 14, 16), ("add", 14, 14, 17),
            ("add", 14, 14, 18), ("add", 14, 14, 19), ("add", 14, 14, 20),
            ("add", 14, 14, 21), ("add", 14, 14, 22), ("add", 14, 14, 23),
            ("add", 14, 14, 24), ("add", 14, 14, 25)],
           (14, lambda a, b, c, d: u64(3 * a + 3 * b + 3 * c + 3 * d + 12))))
    add(rn("flush.branch_into_waw", "a branch landing on a WAW pair",
           ["BEQ", "WAW"], (1, 1, 0, 0),
           [("beq", 10, 11, ("L", "t")), ("addi", 20, 0, 0),
            ("label", "t"), ("addi", 14, 0, 5), ("addi", 14, 0, 6),
            ("add", 14, 14, 20)],
           (14, lambda a, b, c, d: 6)))
    add(rn("war.load_store_shape", "a WAR through the load/store path",
           ["SD", "LD"], (0x77, 0x88, 0, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("add", 21, 10, 0),
            ("sd", 11, 20, 0), ("ld", 14, 20, 0), ("sub", 14, 14, 21)],
           (14, lambda a, b, c, d: u64(b - a))))
    add(rn("flush.redirect_then_chain", "a taken branch followed by a "
           "five-deep chain", ["BEQ", "RAW"], (3, 3, 0, 0),
           [("beq", 10, 11, ("L", "t")), ("addi", 10, 0, 0),
            ("label", "t"), ("add", 14, 10, 10), ("add", 14, 14, 10),
            ("add", 14, 14, 10), ("add", 14, 14, 10), ("add", 14, 14, 10)],
           (14, lambda a, b, c, d: u64(5 * a))))
    add(rn("window.alternating_pairs", "alternating producer/consumer pairs "
           "on four registers", ["RAW"], (2, 3, 0, 0),
           [("add", 14, 10, 11), ("add", 15, 14, 14), ("add", 16, 10, 15),
            ("add", 17, 16, 16), ("add", 18, 11, 17), ("add", 14, 18, 14)],
           (14, lambda a, b, c, d: u64(7 * a + 6 * b))))
    add(rn("waw.obs_word_preserved", "an overwritten destination still "
           "publishes its older value through another register",
           ["WAW"], (8, 0, 0, 0),
           [("addi", 14, 10, 0), ("addi", 15, 14, 0), ("addi", 14, 0, 1),
            ("add", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(a + 1))))
    add(rn("flush.dual_branch_sequence", "four branches alternating outcomes",
           ["BEQ", "BNE"], (5, 6, 7, 7),
           [("beq", 10, 11, ("L", "p1")), ("addi", 20, 0, 1),
            ("jal", 0, ("L", "q1")), ("label", "p1"), ("addi", 20, 0, 2),
            ("label", "q1"),
            ("bne", 12, 13, ("L", "p2")), ("addi", 21, 0, 3),
            ("jal", 0, ("L", "q2")), ("label", "p2"), ("addi", 21, 0, 4),
            ("label", "q2"),
            ("add", 14, 20, 21)],
           (14, lambda a, b, c, d: 4)))
    add(rn("raw.long_and_shift", "a chain mixing logic and shifts", ["RAW"],
           (0x00FF, 4, 0, 0),
           [("slli", 14, 10, 4), ("xor", 14, 14, 11), ("srai", 14, 14, 2),
            ("andi", 14, 14, 0xFF), ("ori", 14, 14, 0x100)],
           (14, lambda a, b, c, d: u64((((u64(a << 4) ^ b) >> 2) & 0xFF)
                                       | 0x100))))
    add(rn("flush.branch_after_waw", "a branch reading a just-overwritten "
           "register", ["WAW", "BEQ"], (9, 9, 0, 0),
           [("addi", 14, 10, 1), ("addi", 14, 14, 1), ("beq", 14, 11, ("L", "e")),
            ("addi", 15, 0, 1), ("jal", 0, ("L", "j")), ("label", "e"),
            ("addi", 15, 0, 2), ("label", "j"), ("add", 14, 15, 14)],
           (14, lambda a, b, c, d: u64(a + 3))))
    add(rn("war.three_generations", "a register rewritten three times with a "
           "consumer in each generation", ["WAR"], (1, 2, 3, 0),
           [("add", 20, 10, 0), ("add", 14, 20, 20), ("add", 10, 11, 0),
            ("add", 15, 20, 10), ("add", 10, 12, 0), ("add", 16, 15, 10),
            ("add", 14, 16, 14)],
           (14, lambda a, b, c, d: u64(3 * a + b + c))))
    add(rn("raw.load_result_chain", "a chain through two loaded values",
           ["SD", "LD", "RAW"], (0x40, 0x20, 0, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("sd", 10, 20, 0),
            ("sd", 11, 20, 8), ("ld", 21, 20, 0), ("ld", 22, 20, 8),
            ("add", 14, 21, 22), ("xor", 14, 14, 21)],
           (14, lambda a, b, c, d: u64((a + b) ^ a))))
    add(rn("flush.br_then_jalr_back", "a branch, a JALR round trip, and a "
           "consumer", ["BEQ", "JALR"], (4, 4, 0, 0),
           [("auipc", 20, 0), ("beq", 10, 11, ("L", "t")),
            ("addi", 15, 0, 1), ("jal", 0, ("L", "j")),
            ("label", "t"), ("addi", 21, 20, 20), ("jalr", 0, 21, 0),
            ("label", "j"), ("add", 14, 15, 10)],
           (14, lambda a, b, c, d: u64(a))))

    add(rn("raw.two_independent_chains", "two interleaved RAW chains stay "
           "separate", ["RAW"], (3, 10, 0, 0),
           [("add", 20, 10, 10), ("add", 21, 11, 11), ("add", 20, 20, 20),
            ("add", 21, 21, 21), ("add", 14, 20, 21)],
           (14, lambda a, b, c, d: u64(4 * a + 4 * b))))
    add(rn("waw.dest_read_between", "a WAW pair with a reader between the "
           "writes", ["WAW", "RAW"], (6, 0, 0, 0),
           [("addi", 14, 10, 0), ("add", 15, 14, 14), ("addi", 14, 0, 1),
            ("add", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(1 + 2 * a))))
    add(rn("window.sixteen_dest_reverse", "sixteen destinations consumed "
           "youngest-first", ["alloc"], (1, 1, 1, 1),
           [("addi", 14, 10, 1), ("addi", 15, 10, 2), ("addi", 16, 10, 3),
            ("addi", 17, 10, 4), ("addi", 18, 10, 5), ("addi", 19, 10, 6),
            ("addi", 20, 10, 7), ("addi", 21, 10, 8), ("addi", 22, 10, 9),
            ("addi", 23, 10, 10), ("addi", 24, 10, 11), ("addi", 25, 10, 12),
            ("add", 14, 25, 24), ("add", 14, 14, 23), ("add", 14, 14, 22),
            ("add", 14, 14, 21), ("add", 14, 14, 20), ("add", 14, 14, 19),
            ("add", 14, 14, 18), ("add", 14, 14, 17), ("add", 14, 14, 16),
            ("add", 14, 14, 15), ("add", 14, 14, 14)],
           (14, lambda a, b, c, d: u64(22 * a + 154))))
    return rows


def _completion_group_rows():
    """32 completion/backpressure rows: long-latency ops, same-unit reuse,
    store/load ordering, and queue-pressure shapes."""
    rows = []
    add = rows.append

    def cp(name, invariant, covers, inputs, ops, primary, bins=None):
        return _multi(name, "completion_backpressure",
                      "declared completion/backpressure stimulus",
                      invariant, covers, inputs, ops, primary, bins)

    add(cp("mul.back_to_back", "two independent MULs complete out of order "
           "with both results exact", ["MUL"], (5, 7, 11, 0),
           [("mul", 14, 10, 11), ("mul", 15, 12, 13), ("add", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(a * b + c * d))))
    add(cp("div.immediate_consumer", "a DIV result consumed by the next "
           "slot", ["DIV"], (81, 9, 4, 0),
           [("div", 14, 10, 11), ("add", 14, 14, 12)],
           (14, lambda a, b, c, d: u64(a // b + c))))
    # "a MUL immediately reusing the DIV destination" is the m group's
    # muldiv.same_unit_reuse invariant; this group carries the same
    # DIV-into-MUL shape with the min/-1 saturation edge instead
    # (muldiv.minus1_div_first below).
    add(cp("muldiv.minus1_div_first", "min/-1 division feeding a MUL",
           ["DIV", "MUL"], (MIN64, MASK64, 2, 0),
           [("div", 14, 10, 11), ("mul", 14, 14, 12)],
           (14, lambda a, b, c, d: u64(sext(a, 64) * c))))
    add(cp("mul.mulh_pair", "low and high halves of one product",
           ["MUL", "MULH"], (0xDEADBEEFCAFEBABE, 0x1234567890ABCDEF, 0, 0),
           [("mulh", 14, 10, 11), ("mul", 15, 10, 11),
            ("xor", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(((sext(a, 64) * sext(b, 64)) >> 64)
                                       ^ (a * b)))))
    add(cp("div.rem_pair", "DIV and REM of the same operands", ["DIV",
           "REM"], (100, 7, 0, 0),
           [("div", 14, 10, 11), ("rem", 15, 10, 11),
            ("add", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(a // b + a % b))))
    add(cp("muldiv.three_mul_chain", "three serial MULs", ["MUL"],
           (3, 5, 7, 0),
           [("mul", 14, 10, 11), ("mul", 14, 14, 12), ("mul", 14, 14, 13)],
           (14, lambda a, b, c, d: u64(a * b * c))))
    add(cp("muldiv.div_then_rem_same_dest", "DIV and REM sharing a "
           "destination", ["DIV", "REM"], (144, 12, 0, 0),
           [("div", 14, 10, 11), ("rem", 14, 10, 11)],
           (14, lambda a, b, c, d: u64(a % b))))
    add(cp("mulw.divw_interleave", "word-multiply and word-divide "
           "interleaved", ["MULW", "DIVW"], (0x10000, 0x100, 2, 0),
           [("mulw", 14, 10, 11), ("divw", 15, 10, 11),
            ("add", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(sext((a & MASK32) * (b & MASK32), 32)
                                       + int(sext(a & MASK32, 32) /
                                             sext(b & MASK32, 32))))))
    add(cp("muldiv.divuw_by_zero", "a dividing-by-zero word op completes "
           "with its defined value", ["DIVUW"], (5, 0, 0, 0),
           [("divuw", 14, 10, 11), ("addi", 14, 14, 0)],
           (14, lambda a, b, c, d: MASK64)))
    add(cp("load.four_parallel", "four independent loads complete together",
           ["LD"], (0x10, 0x20, 0x30, 0x40),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("sd", 10, 20, 0),
            ("sd", 11, 20, 8), ("sd", 12, 20, 16), ("sd", 13, 20, 24),
            ("ld", 21, 20, 0), ("ld", 22, 20, 8), ("ld", 23, 20, 16),
            ("ld", 24, 20, 24),
            ("add", 14, 21, 22), ("add", 14, 14, 23), ("add", 14, 14, 24)],
           (14, lambda a, b, c, d: u64(a + b + c + d)),
           bins=[{"kind": "mem_load_eq", "count": 4}]))
    add(cp("store.six_then_loads", "six stores drain in order, then three "
           "loads verify", ["SD", "LD"], (0x55, 0, 0, 0),
           [("const", 20, LAYOUT["SAFE_BASE"])] +
           [("sd", 10, 20, 8 * i) for i in range(6)] +
           [("ld", 21, 20, 0), ("ld", 22, 20, 24), ("ld", 23, 20, 40),
            ("add", 14, 21, 22), ("add", 14, 14, 23)],
           (14, lambda a, b, c, d: u64(3 * a)),
           bins=[{"kind": "mem_store_eq", "count": 6},
                 {"kind": "mem_load_eq", "count": 3}]))
    add(cp("store.forward_after_three", "a load immediately after the third "
           "of three stores", ["SD", "LD"], (0xAB, 0xCD, 0xEF, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("sd", 10, 20, 0),
            ("sd", 11, 20, 8), ("sd", 12, 20, 16), ("ld", 14, 20, 16)],
           (14, lambda a, b, c, d: u64(c))))
    add(cp("load.use_next_slot", "a load consumed by the very next slot",
           ["LD"], (0x7777, 0, 0, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("sd", 10, 20, 0),
            ("ld", 14, 20, 0), ("addi", 14, 14, 1)],
           (14, lambda a, b, c, d: u64(a + 1))))
    add(cp("muldiv.mixed_with_loads", "two MULs and two loads interleaved",
           ["MUL", "LD"], (6, 7, 0x1111, 0x2222),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("sd", 12, 20, 0),
            ("sd", 13, 20, 8), ("mul", 14, 10, 11), ("ld", 21, 20, 0),
            ("mul", 15, 11, 10), ("ld", 22, 20, 8),
            ("add", 14, 14, 15), ("add", 14, 14, 21), ("add", 14, 14, 22)],
           (14, lambda a, b, c, d: u64(2 * a * b + c + d))))
    add(cp("rob.fill_twentyfour", "twenty-four independent ops then one "
           "consumer", ["alloc"], (1, 0, 0, 0),
           [("addi", 14, 10, 0)] +
           [("addi", 20, 10, 1), ("addi", 21, 10, 2), ("addi", 22, 10, 3),
            ("addi", 23, 10, 4), ("addi", 24, 10, 5), ("addi", 25, 10, 6)] * 4
           + [("add", 14, 14, 25)],
           (14, lambda a, b, c, d: u64(a + a + 6))))
    add(cp("muldiv.branch_on_mul", "a branch waiting on a MUL result",
           ["MUL", "BEQ"], (7, 6, 0, 0),
           [("mul", 14, 10, 11), ("beq", 14, 0, ("L", "z")),
            ("addi", 15, 0, 1), ("jal", 0, ("L", "j")), ("label", "z"),
            ("addi", 15, 0, 2), ("label", "j"), ("add", 14, 15, 14)],
           (14, lambda a, b, c, d: u64(a * b + 1))))
    add(cp("muldiv.branch_on_div", "a branch waiting on a DIV result",
           ["DIV", "BNE"], (50, 10, 0, 0),
           [("div", 14, 10, 11), ("bne", 14, 10, ("L", "n")),
            ("addi", 15, 0, 1), ("jal", 0, ("L", "j")), ("label", "n"),
            ("addi", 15, 0, 2), ("label", "j"), ("add", 14, 15, 14)],
           (14, lambda a, b, c, d: u64(2 + a // b))))
    add(cp("muldiv.two_consumers_one_div", "one DIV feeding two consumers",
           ["DIV"], (200, 40, 0, 0),
           [("div", 14, 10, 11), ("add", 15, 14, 14), ("sub", 16, 15, 14),
            ("add", 14, 16, 14)],
           (14, lambda a, b, c, d: u64(2 * (2 * (a // b)) - a // b + a // b))))
    add(cp("store.load_pingpong", "three store/load pairs to one address",
           ["SD", "LD"], (1, 2, 3, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("sd", 10, 20, 0),
            ("ld", 21, 20, 0), ("add", 21, 21, 11), ("sd", 21, 20, 0),
            ("ld", 22, 20, 0), ("add", 22, 22, 12), ("sd", 22, 20, 0),
            ("ld", 14, 20, 0)],
           (14, lambda a, b, c, d: u64(a + b + c))))
    add(cp("muldiv.long_div_min", "the longest-latency division with a "
           "consumer", ["DIV"], (MIN64, 3, 0, 0),
           [("div", 14, 10, 11), ("addi", 14, 14, 0)],
           (14, lambda a, b, c, d: u64(sext(a, 64) // 3))))
    add(cp("load.x0_destination", "loads with x0 destinations still issue",
           ["LD", "x0"], (0x99, 0, 0, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("sd", 10, 20, 0),
            ("ld", 0, 20, 0), ("ld", 14, 20, 0)],
           (14, lambda a, b, c, d: u64(a))))
    add(cp("muldiv.mul_to_x0", "a MUL to x0 completes without a writeback",
           ["MUL", "x0"], (3, 4, 0, 0),
           [("mul", 0, 10, 11), ("addi", 14, 10, 0)],
           (14, lambda a, b, c, d: u64(a))))
    add(cp("completion.two_units_then_merge", "MUL and DIV on separate "
           "units merged by one ADD", ["MUL", "DIV"], (12, 4, 9, 0),
           [("mul", 14, 10, 11), ("div", 15, 10, 11), ("add", 15, 15, 12),
            ("add", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(a * b + a // b + c))))
    add(cp("completion.interleave_four_units", "ALU, MUL, load and store "
           "results interleaved", ["MUL", "SD", "LD"], (10, 20, 30, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("add", 14, 10, 11),
            ("mul", 15, 10, 11), ("sd", 12, 20, 0), ("ld", 16, 20, 0),
            ("add", 14, 14, 15), ("add", 14, 14, 16)],
           (14, lambda a, b, c, d: u64(a + b + a * b + c))))
    add(cp("backpressure.wide_issue_eight", "eight independent ADDs in one "
           "window", ["alloc"], (2, 0, 0, 0),
           [("addi", 14, 10, 1), ("addi", 15, 10, 2), ("addi", 16, 10, 3),
            ("addi", 17, 10, 4), ("addi", 18, 10, 5), ("addi", 19, 10, 6),
            ("addi", 20, 10, 7), ("addi", 21, 10, 8),
            ("add", 14, 14, 15), ("add", 14, 14, 16), ("add", 14, 14, 17),
            ("add", 14, 14, 18), ("add", 14, 14, 19), ("add", 14, 14, 20),
            ("add", 14, 14, 21)],
           (14, lambda a, b, c, d: u64(8 * a + 28))))
    add(cp("completion.div_behind_alus", "a DIV issued behind a wall of "
           "ALU ops", ["DIV", "RAW"], (90, 9, 0, 0),
           [("div", 14, 10, 11)] +
           [("addi", 15, 15, 1) for _ in range(8)] +
           [("add", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(a // b + 8))))
    add(cp("completion.mul_consumer_pair", "two MULs each consumed once",
           ["MUL"], (3, 5, 2, 0),
           [("mul", 14, 10, 11), ("mul", 15, 11, 12), ("sub", 14, 14, 15)],
           (14, lambda a, b, c, d: u64(a * b - b * c))))
    add(cp("completion.load_after_mul", "a load whose address depends on a "
           "MUL", ["MUL", "LD"], (4, 2, 0xBEEF, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("sd", 12, 20, 64),
            ("slli", 21, 10, 3), ("mul", 21, 21, 11), ("ld", 14, 21, 0)],
           (14, lambda a, b, c, d: u64(c))))
    add(cp("completion.store_after_mul", "a store whose address depends on "
           "a MUL", ["MUL", "SD", "LD"], (4, 2, 0x5A5A, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]),
            ("slli", 21, 10, 3), ("mul", 21, 21, 11), ("sd", 12, 21, 0),
            ("ld", 14, 21, 0)],
           (14, lambda a, b, c, d: u64(c))))
    add(cp("completion.three_dep_loads", "three address-dependent loads",
           ["LD"], (8, 0x1112131415161718, 0, 0),
           [("const", 20, LAYOUT["SAFE_BASE"]), ("sd", 11, 20, 8),
            ("sd", 20, 20, 0), ("ld", 21, 20, 0), ("ld", 22, 21, 0),
            ("ld", 14, 22, 0)],
           (14, lambda a, b, c, d: u64(LAYOUT["SAFE_BASE"]))))
    add(cp("completion.remw_negative", "a word remainder of a negative "
           "dividend completes", ["REMW"], (u64(0xFFFFFFFFFFFFFFFB), 3, 0, 0),
           [("remw", 14, 10, 11), ("addi", 14, 14, 0)],
           (14, lambda a, b, c, d: u64(sext(-((a & MASK32) % b), 32)))))
    add(cp("completion.mulhsu_pair", "two mixed-sign multiplies merged",
           ["MULHSU", "MULHU"], (MIN64, MAX64, 0, 0),
           [("mulhsu", 14, 10, 11), ("mulhu", 15, 10, 11),
            ("sub", 14, 15, 14)],
           (14, lambda a, b, c, d: u64(((a * b) >> 64) -
                                       ((sext(a, 64) * b) >> 64)))))
    return rows


# ---------------------------------------------------------------------------
# scalar-random-v1: seeds 0..999, exactly 2048 executed target instructions
# ---------------------------------------------------------------------------

RANDOM_SEEDS = 1000
GENERATOR_SEED = 0x6A09E667F3BCC909
MEMORY_SEED_DOMAIN = 0xBB67AE8584CAA73B
EXTERNAL_SEED_DOMAIN = 0x3C6EF372FE94F82B

# The four deterministic memory-delay schedules (docs/validation-plan.md §4:
# four memory-delay classes chosen by seed mod 4).  The consumer maps a
# schedule to its data-port latencies; the oracle's architectural result is
# identical under all four because the p0 memory is ordered.
MEMORY_DELAY_SCHEDULES = [
    {"name": "s0_short", "load_latency": 1, "store_latency": 1},
    {"name": "s1_load_heavy", "load_latency": 3, "store_latency": 1},
    {"name": "s2_store_heavy", "load_latency": 1, "store_latency": 3},
    {"name": "s3_heavy", "load_latency": 6, "store_latency": 6},
]

# Directed-illegal encodings the generator rotates through (cause 2).
_ILLEGAL_WORDS = [0x0000000B, 0x0000002B, 0x00004023, 0x0000F383,
                  0xFFFFFFFF, 0x00000000, 0x0400101B]
_BOUNDARY_VALUES = [0, 1, 2, MASK64, MIN64, MAXS64, u64(-2), MIN32S,
                    0x5555555555555555, 0xAAAAAAAAAAAAAAAA,
                    0x0123456789ABCDEF, 0xFEDCBA9876543210]


def _mix(a: int, b: int) -> int:
    z = u64(a + b * 0x9E3779B97F4A7C15)
    z = u64((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9)
    z = u64((z ^ (z >> 27)) * 0x94D049BB133111EB)
    return z ^ (z >> 31)


class _Rng:
    """splitmix64 stream, same construction as the C++ Rng in sim_common.h."""

    def __init__(self, seed: int):
        self.state = u64(seed) or 0x9E3779B97F4A7C15

    def next(self) -> int:
        self.state ^= (self.state >> 12)
        self.state = u64(self.state ^ (self.state << 25))
        self.state ^= (self.state >> 27)
        return u64(self.state * 0x2545F4914F6CDD1D)

    def below(self, bound: int) -> int:
        if bound <= 0:
            return 0
        limit = (1 << 64) - ((1 << 64) % bound)
        value = self.next()
        while value >= limit:
            value = self.next()
        return value % bound

    def pick(self, items):
        return items[self.below(len(items))]



# Random chunk builders.  Each returns its declared semantic step list; the
# generator lays the chunk, executes it on the scratch machine and derives
# the accounted target slots from the laid steps themselves.  Working
# registers are x10..x21 only, so no
# compound step or trap can clobber a live value except through a trap, after
# which the next chunk re-establishes x30.

def _chunk_alu(gen, working):
    ops = []
    n = 2 + gen.below(3)
    for _ in range(n):
        rd = working[gen.below(len(working))]
        r1 = working[gen.below(len(working))]
        if gen.below(2):
            ops.append((gen.pick(("add", "xor", "or", "and", "sub",
                                   "slt", "sltu")), rd, r1,
                        working[gen.below(len(working))]))
        else:
            ops.append((gen.pick(("addi", "xori", "ori", "andi", "slti",
                                  "sltiu")), rd, r1, gen.below(100) - 50))
    return ops


def _chunk_muldiv(gen, working):
    ops = []
    n = 1 + gen.below(2)
    for _ in range(n):
        rd = working[gen.below(len(working))]
        r1 = working[gen.below(len(working))]
        r2 = working[gen.below(len(working))]
        ops.append((gen.pick(("mul", "mulh", "mulhu", "mulhsu", "mulw",
                              "div", "divu", "rem", "remu")), rd, r1, r2))
    return ops


def _chunk_load(gen, working):
    offset = gen.below(512) * 8
    ops = [("const", 20, LAYOUT["SAFE_BASE"] + offset),
           (gen.pick(("ld", "lw", "lwu", "lh", "lhu", "lb", "lbu")),
            working[gen.below(len(working))], 20, 0)]
    return ops


def _chunk_store(gen, working):
    offset = gen.below(512) * 8
    ops = [("const", 20, LAYOUT["SAFE_BASE"] + offset),
           (gen.pick(("sd", "sw", "sh", "sb")),
            working[gen.below(len(working))], 20, 0)]
    return ops


def _chunk_branch(gen, working):
    r1 = working[gen.below(len(working))]
    r2 = working[gen.below(len(working))]
    op = gen.pick(("beq", "bne", "blt", "bge", "bltu", "bgeu"))
    filler1 = ("xori", working[gen.below(len(working))], r2, 1)
    filler2 = ("addi", working[gen.below(len(working))], r2, 1)
    ops = [(op, r1, r2, ("L", "skip")), filler1, filler2, ("label", "skip")]
    return ops


def _chunk_jal(gen, working):
    rd = working[gen.below(len(working))]
    filler = ("addi", working[gen.below(len(working))], 0, 3)
    ops = [("jal", rd, ("L", "land")), filler, ("label", "land")]
    return ops


def _chunk_jalr(gen, working):
    ptr = working[gen.below(len(working))]
    rd = working[gen.below(len(working))]
    # counted() pads every semantic slot with its own `addi x27` counter, so
    # the four declared slots occupy 2 instructions each.  The landing is 3
    # declared slots past the auipc (24 bytes): the post-jalr filler.  The
    # previous +12 landed on the counter increment in front of the jalr
    # itself and re-executed the jump forever; a jalr always reads its base
    # before writing rd, so rd == ptr stays safe as well.
    ops = [("auipc", ptr, 0), ("addi", ptr, ptr, 3 * 8),
           ("jalr", rd, ptr, 0), ("addi", working[0], 0, 1)]
    return ops


def _chunk_csr(gen, working):
    rd = working[gen.below(len(working))]
    r1 = working[gen.below(len(working))]
    kind = gen.below(3)
    if kind == 0:
        ops = [("csrrw", 0, 0x340, r1), ("csrrs", rd, 0x340, 0)]
    elif kind == 1:
        ops = [("csrrsi", 0, 0x340, gen.below(32)), ("csrrs", rd, 0x340, 0)]
    else:
        ops = [("csrrw", rd, 0x340, r1)]
    return ops


_RANDOM_CHUNKS = [
    (34, _chunk_alu), (12, _chunk_muldiv), (12, _chunk_load),
    (10, _chunk_store), (12, _chunk_branch), (6, _chunk_jal),
    (6, _chunk_jalr), (8, _chunk_csr),
]


def _pick_chunk(gen):
    total = sum(weight for weight, _ in _RANDOM_CHUNKS)
    pick = gen.below(total)
    for weight, builder in _RANDOM_CHUNKS:
        if pick < weight:
            return builder
        pick -= weight
    return _chunk_alu


def _slot_semantics(step: tuple):
    """(source registers, destination register) of one PRIMITIVE step,
    mirroring exactly the register fields the consumer decodes from the
    encoded word: R/op-32/M read rs1+rs2 and write rd, I-arith/shift/load
    read rs1 and write rd, stores and branches read rs1+rs2, jalr reads
    rs1 and writes rd, lui/auipc/jal only write rd, register-form CSRs
    read rs1, immediate-form CSRs read no register (the zimm is not a
    register), and word/ecall/ebreak touch no architectural register."""
    op = step[0]
    if op in isa.R_OPS or op in isa.R32_OPS or op in isa.M_OPS:
        return (reg(step[2]), reg(step[3])), reg(step[1])
    if op in isa.I_OPS or op in isa.I32_OPS or op in isa.SHIFT_OPS \
            or op in isa.LOAD_OPS:
        return (reg(step[2]),), reg(step[1])
    if op in isa.STORE_OPS:
        return (reg(step[1]), reg(step[2])), None
    if op in isa.BRANCH_OPS:
        return (reg(step[1]), reg(step[2])), None
    if op == "jal":
        return (), reg(step[1])
    if op == "jalr":
        return (reg(step[2]),), reg(step[1])
    if op in ("lui", "auipc"):
        return (), reg(step[1])
    if op in isa.CSR_OPS:
        _f3, is_imm = isa.CSR_OPS[op]
        return (() if is_imm else (reg(step[3]),)), reg(step[1])
    return (), None


def generate_random(seed: int) -> dict:
    """Constrained fuzz for one seed.  The body is generated against a
    scratch machine: legal and directed-illegal mix, terminating control
    flow, safe addresses, register-dependency tracking, and the exception
    bins required for every seed.  There is no redraw: whatever this function
    builds once is the seed's program.  Alongside the program it freezes the
    TARGET coverage metadata -- complete target-slot inventory, the ordered
    executed-target trace with instruction bits, RAW def-use distance over
    that trace, required trap causes and checkpoint landmarks -- derived
    only from the declared ISA model and the laid-out counted steps, never
    from DUT output."""
    gen = _Rng(_mix(seed, GENERATOR_SEED))
    inputs = tuple(_mix(seed, 0x1111 + k * 0x1000) for k in range(4))
    steps = {}
    steps.update(build_boot())
    lengths = handler_lengths()
    steps.update(build_handler_laid((lengths["recover"], lengths["ff"],
                                     lengths["term"])))
    machine = oracle.Machine(steps, LAYOUT["BOOT_BASE"],
                             regions={
                                 "BOOT_END": LAYOUT["HANDLER_BASE"],
                                 "HANDLER_BASE": LAYOUT["HANDLER_BASE"],
                                 "HANDLER_END": LAYOUT["HANDLER_END"],
                                 "PROGTEXT": LAYOUT["PROGTEXT"],
                             }, collect_events=False)
    machine.mem.load_bytes(LAYOUT["INPUTS_BASE"], inputs_bytes(*inputs))
    # Run the declared boot on the scratch machine: it installs mtvec and
    # leaves the pc at the frozen case entry, which is where every generated
    # chunk is laid.  Executing the entry jump here is scratch-only; the
    # record's oracle run re-executes the whole program cleanly.
    while machine.pc < LAYOUT["PROGTEXT"]:
        machine.step()

    body_chunks = []
    target_pcs = set()        # complete distinct target-slot inventory
    target_trace = []         # (pc, insn) per executed target, in order
    last_def = {}             # register -> target-trace index of its def
    raw_pairs = 0
    min_distance = None
    working = [10 + i for i in range(12)]

    def emit_steps(chunk_steps, tracked):
        """Lay one chunk at the machine's pc and execute it.  When tracked,
        every executed non-counter instruction EXECUTION becomes one target
        trace entry in execution order (a fold loop or any repeated slot
        execution appears once per execution); semantics come from the LAID
        steps -- i.e. after compound expansion -- so the accounted executions
        always match the emitted counted instruction layout: a const
        materialised in two instructions is two accounted slots, and the
        counter increments are never semantic slots."""
        nonlocal raw_pairs, min_distance
        base = machine.pc
        laid = layout_steps(chunk_steps, base)
        steps.update(laid)
        traps_before = len(machine.traps)
        before = len(machine.executed_pcs)
        while machine.pc < base + 4 * len(laid):
            machine.step()
        if not tracked:
            body_chunks.append(laid)
            return
        trapped = {t["pc"] for t in machine.traps[traps_before:]}
        for pc in machine.executed_pcs[before:]:
            step = laid.get(pc)
            if step is None:
                continue            # handler slot executed inside the window
            if step[0] == "addi" and step[1:] == (27, 27, 1):
                continue            # the machine-counter increment
            if step[0] == "word":
                insn = int(step[1]) & 0xFFFFFFFF    # the raw refused word
            else:
                insn = isa.encode(step, pc)
            # RAW accounting over the target trace: uses first (an op
            # reading its own new destination pairs against the previous
            # def), then the def.  A trapping slot performs no register
            # writeback, so it never registers a def; its operand reads
            # still count as uses.
            srcs, dst = _slot_semantics(step)
            for src in srcs:
                def_index = last_def.get(src)
                if def_index is not None:
                    raw_pairs += 1
                    distance = len(target_trace) - def_index
                    if min_distance is None or distance < min_distance:
                        min_distance = distance
            if dst and pc not in trapped:
                last_def[dst] = len(target_trace)
            target_pcs.add(pc)
            target_trace.append((pc, insn))
        body_chunks.append(laid)

    def emit_tracked(chunk_steps):
        emit_steps(chunk_steps, True)

    causes_seen = {}
    counted_traps = 0

    def note_causes():
        nonlocal counted_traps
        # Each real trap contributes once, not once per generator iteration.
        for index in range(counted_traps, len(machine.traps)):
            cause = machine.traps[index]["cause"]
            causes_seen[cause] = causes_seen.get(cause, 0) + 1
        counted_traps = len(machine.traps)

    def executed_targets() -> int:
        return len(target_trace)

    # ---- setup -----------------------------------------------------------
    setup_ops = [("const", 30, LAYOUT["OBS"]),
                 ("const", 4, LAYOUT["INPUTS_BASE"])]
    for slot, rd in enumerate(working):
        if slot < 4:
            setup_ops.extend([("ld", rd, 4, 8 * slot), ("addi", rd, rd, 0)])
        else:
            value = _BOUNDARY_VALUES[(slot + seed) % len(_BOUNDARY_VALUES)]
            setup_ops.extend(isa.const_seq(rd, value))
    setup_ops.append(("obs_write", isa.OBS_SETUP_COUNT, 27))
    emit_tracked(counted(setup_ops))

    # ---- fault/exception requirement chunks ------------------------------
    def solo(ops):
        emit_tracked(counted(list(ops)))

    def chunk_illegal():
        solo([("word", _ILLEGAL_WORDS[gen.below(len(_ILLEGAL_WORDS))])])

    def chunk_ecall_recover():
        solo([("const", 26, 0), ("ecall",)])

    def chunk_ebreak():
        solo([("ebreak",)])

    def chunk_load_misaligned():
        solo([("const", 20, LAYOUT["SAFE_BASE"] + 8), ("ld", 20, 20, 1)])

    def chunk_store_misaligned():
        solo([("const", 20, LAYOUT["SAFE_BASE"] + 16),
              ("sd", working[0], 20, 2)])

    def chunk_load_unmapped():
        solo([("const", 20, 0x30000000), ("ld", 20, 20, 0)])

    def chunk_store_rom():
        solo([("const", 20, 0x100), ("sd", working[1], 20, 0)])

    REQUIRED_CAUSES = {2: 2, 4: 1, 6: 1, 5: 1, 7: 2, 11: 1}
    FAULT_CHUNKS = {2: chunk_illegal, 4: chunk_load_misaligned,
                    6: chunk_store_misaligned, 5: chunk_load_unmapped,
                    7: chunk_store_rom, 11: chunk_ecall_recover}

    def missing_requirements():
        return [cause for cause, needed in sorted(REQUIRED_CAUSES.items())
                if causes_seen.get(cause, 0) < needed]

    ebreak_done = False
    checkpoints_done = set()
    checkpoint_landmarks = []

    def _fire_checkpoint(word):
        # Checkpoint folds are separately accounted machinery (like the
        # handler and the termination epilogue), NOT targets: their loop
        # executes each slot 32 times, which could never fit the 512-target
        # stride inside the 2048 budget if counted.  The fold's obs-word
        # store is landmarked by the number of target executions strictly
        # before it.
        checkpoints_done.add(word)
        emit_steps([("const", 30, LAYOUT["OBS"]), ("fold_gprs", word)],
                   False)
        checkpoint_landmarks.append({
            "obs_word": word,
            "target_index": len(target_trace),
        })

    def maybe_checkpoint():
        for threshold, word in ((512, isa.OBS_CKPT0), (1024, isa.OBS_CKPT1),
                                (1536, isa.OBS_CKPT2), (2048, isa.OBS_CKPT3)):
            if len(target_trace) >= threshold \
                    and word not in checkpoints_done:
                _fire_checkpoint(word)
                return True
        return False

    # ---- main generation loop --------------------------------------------
    while True:
        if executed_targets() >= TARGET_COUNT:
            break
        note_causes()
        missing = missing_requirements()
        if missing and executed_targets() < TARGET_COUNT - 24:
            FAULT_CHUNKS[missing[0]]()
        elif not ebreak_done and executed_targets() >= 128:
            chunk_ebreak()
            ebreak_done = True
        elif TARGET_COUNT - executed_targets() <= MAX_CHUNK_TARGETS:
            solo([("add", working[gen.below(len(working))],
                   working[gen.below(len(working))],
                   working[gen.below(len(working))])])
        else:
            emit_tracked(counted(_pick_chunk(gen)(gen, working)))
        if maybe_checkpoint():
            continue
        note_causes()

    note_causes()
    if executed_targets() != TARGET_COUNT:
        raise ValueError("seed %d: generated %d executed targets, expected "
                         "%d" % (seed, executed_targets(), TARGET_COUNT))
    missing = missing_requirements()
    if missing:
        raise ValueError("seed %d: exception bins unmet for causes %s"
                         % (seed, missing))
    if ebreak_done and causes_seen.get(3, 0) < 1:
        raise ValueError("seed %d: ebreak bin unmet" % seed)

    # ---- epilogue --------------------------------------------------------
    case_id = "rnd.%04d" % seed
    suite_id_word = oracle.id_word(case_id, isa.FOLD_PRIME)
    body_chunks.append(layout_steps(
        counted(epilogue("random", suite_id_word, seed)), machine.pc))

    body_steps = []
    for laid in body_chunks:
        for pc in sorted(laid):
            body_steps.append(laid[pc])

    coverage = {
        "schema": 1,
        "meaning": "target slots = the semantic instruction slots registered "
                   "by emit_tracked (setup + body chunks, including "
                   "const-expansion primitives), one trace row per executed "
                   "target-slot execution; NOT targets: boot, trap handler, "
                   "machine-counter increments (addi x27,x27,1), checkpoint "
                   "fold machinery (landmarked separately below by the "
                   "target executions immediately before its obs-word "
                   "store), termination epilogue",
        "target_count": len(target_trace),
        "target_pcs": sorted(target_pcs),
        "target_trace": [[pc, insn] for pc, insn in target_trace],
        "raw_pairs": raw_pairs,
        "min_def_use_distance": min_distance,
        "required_causes": {"%d" % cause: needed
                            for cause, needed in
                            sorted(REQUIRED_CAUSES.items())},
        "checkpoints": checkpoint_landmarks,
    }
    return {
        "seed": seed,
        "case_id": case_id,
        "inputs": inputs,
        "body_steps": body_steps,
        "generator_seed": _mix(seed, GENERATOR_SEED),
        "memory_delay_seed": _mix(seed, MEMORY_SEED_DOMAIN),
        "external_seed": _mix(seed, EXTERNAL_SEED_DOMAIN),
        "schedule": seed % 4,
        "coverage": coverage,
    }


# ---------------------------------------------------------------------------
# directed assembly, metamorphic definitions, validation
# ---------------------------------------------------------------------------

GROUP_ORDER = ["int", "m", "branch_fetch", "load_store", "csr_trap",
               "rename_flush", "completion_backpressure"]
GROUP_COUNTS = {"int": 64, "m": 32, "branch_fetch": 32, "load_store": 32,
                "csr_trap": 32, "rename_flush": 32,
                "completion_backpressure": 32}


def DIRECTED() -> list:
    rows = (_simple_group_rows() + _m_group_rows() + _branch_group_rows()
            + _loadstore_group_rows() + _csr_trap_group_rows()
            + _rename_group_rows() + _completion_group_rows())
    errors = _directed_errors(rows)
    if errors:
        raise ValueError("directed corpus rejected: " + "; ".join(errors))
    return rows


def _directed_errors(rows) -> list:
    errors = []
    counts = {}
    seen_ids = {}
    seen_invariants = {}
    for row in rows:
        counts[row["group"]] = counts.get(row["group"], 0) + 1
        if row["id"] in seen_ids:
            errors.append("duplicate id %s" % row["id"])
        seen_ids[row["id"]] = True
        if row["invariant"] in seen_invariants:
            errors.append("%s and %s share the invariant %r"
                          % (seen_invariants[row["invariant"]], row["id"],
                             row["invariant"]))
        seen_invariants[row["invariant"]] = row["id"]
        if not row["covers"]:
            errors.append("%s declares no coverage" % row["id"])
        if len(row["inputs"]) != 4:
            errors.append("%s must declare four input words" % row["id"])
        if len(row.get("expected_traps", [])) > DIRECTED_LEDGER_FOLD_SLOTS:
            errors.append("%s declares more traps than the folded ledger "
                          "window holds" % row["id"])
    for group, wanted in GROUP_COUNTS.items():
        got = counts.get(group, 0)
        if got != wanted:
            errors.append("group %s has %d rows, the suite denominator is %d"
                          % (group, got, wanted))
    if len(rows) != 256:
        errors.append("directed suite has %d rows, the denominator is 256"
                      % len(rows))
    return errors


def _expanded_slots(steps: list, base: int) -> int:
    """Laid instruction slots (labels excluded) a step list expands to,
    using the exact expansion layout_steps applies."""
    total = 0
    for index, step in enumerate(steps):
        for item in isa.expand_step(step, LAYOUT,
                                    ".Lfinite_fold_%x_%d" % (base, index)):
            if item[0] != "label":
                total += 1
    return total


def _is_input_load(step: tuple) -> bool:
    """True for a standard declared input load: load_input(rd, i)."""
    return step[0] == "ld" and step[2] == INPUTS_BASE_REG \
        and step[3] % 8 == 0


def directed_case_program(case: dict) -> dict:
    """Lay out one directed scenario and derive its oracle results.  The
    scenario's own build is called exactly once; the w1 observation word
    closes the setup region between the input loads and the scenario body.

    The case_region metadata is derived from the actual expanded layout,
    never from hardcoded primitive lengths: it begins after the prologue
    and the scenario's leading standard input loads (helper std loads are
    excluded; meaningful setup such as address construction stays inside)
    and ends where the setup-closing observation store begins.  The trap
    handler and the termination epilogue lie outside by construction."""
    pro_steps = counted(prologue(with_inputs=True))
    build_steps = counted(case["build"](case["inputs"]))
    steps = pro_steps + build_steps \
        + counted([("obs_write", isa.OBS_SETUP_COUNT, 27)]) \
        + counted(epilogue("directed",
                           oracle.id_word(case["id"], isa.FOLD_PRIME), 0))
    built = build_program(steps, "directed", case["id"],
                          inputs=case["inputs"])
    base = LAYOUT["PROGTEXT"]
    begin_slot = _expanded_slots(pro_steps, base)
    rest = build_steps
    while len(rest) >= 2 and _is_input_load(rest[0]) \
            and rest[1] == ("addi", 27, 27, 1):
        begin_slot += 2                       # the load and its counter
        rest = rest[2:]
    end_slot = begin_slot + _expanded_slots(rest, base)
    built["case_region"] = {"begin": base + 4 * begin_slot,
                            "end": base + 4 * end_slot}
    built["case"] = case
    return built


# 64 metamorphic-v1 input programs: distinct deterministic mixes over the
# same step vocabulary, fault-free and terminating.  The four schedule modes
# (fixed/local/remote/reconfigured) are the parent's consumer contract; this
# corpus freezes only the programs, inputs, budgets and expected results.

META_NAMES = [
    "alu_orbit", "shift_lattice", "branch_weave", "load_stride",
    "store_window", "mul_cascade", "div_windmill", "csr_keep",
    "waw_fan", "raw_plait", "warp_pair", "loop_loom",
    "lui_aurora", "auipc_drift", "slu_gate", "byte_braid",
    "half_harbor", "word_warden", "dual_dial", "treble_chain",
    "quartet", "quintet_key", "sextet_run", "septet_fold",
    "octave_press", "nonet_bridge", "decade_turn", "undecode_span",
    "duodecim_rail", "baker_cycle", "dozen_dome", "prime_path",
    "sieve_shade", "matrix_mesa", "hash_hollow", "checksum_chase",
    "pointer_piano", "stack_stanza", "guard_gantry", "ledger_lintel",
    "mask_mosaic", "carry_canyon", "sign_summit", "wrap_wicket",
    "carry_ladder", "logic_lockstep", "shuffle_shale", "rotate_ridge",
    "wordwheel", "byte_bench", "half_pipe", "full_fence",
    "true_turnstile", "false_fork", "taken_terrace", "fall_fjord",
    "link_lagoon", "chain_chapel", "sweep_slate", "drift_dune",
    "press_pillar", "steady_stair", "final_form", "close_clef",
]


def META() -> list:
    cases = []
    for index, name in enumerate(META_NAMES):
        if len(META_NAMES) != 64:
            raise ValueError("the metamorphic denominator is 64 programs")
        cases.append(_meta_case(index, name))
    return cases


def _meta_case(index: int, name: str) -> dict:
    gen = _Rng(_mix(index, 0x3E617A))
    a = _mix(index, 0xA0)
    b = _mix(index, 0xA1)
    c = _mix(index, 0xA2)
    d = _mix(index, 0xA3)
    ops = []
    # A deterministic per-program mix: an arithmetic ridge, a store/load
    # window pass, a branch comb, and a long-latency tail.  No faults: these
    # programs must be contention-free under every schedule mode.
    for k in range(6):
        rd = working_index = 10 + (k % 12)
        ops.append((gen.pick(("add", "xor", "or", "and", "sub")), rd,
                    working_index, 10 + ((k + 5) % 12)))
    ops.append(("const", 20, LAYOUT["SAFE_BASE"] + 64 * (index % 32)))
    for k in range(4):
        ops.append(("sd", 10 + ((index + k) % 12), 20, 8 * k))
    for k in range(4):
        ops.append(("ld", 10 + ((index + 2 * k) % 12), 20, 8 * k))
    for k in range(3):
        r1 = 10 + ((index + k) % 12)
        ops.append((gen.pick(("beq", "bne", "bltu")), r1, r1,
                    ("L", "m_%d_%d" % (index, k))))
        ops.append(("addi", 10 + ((index + 3 * k) % 12),
                    10 + ((index + 3 * k) % 12), 1))
        ops.append(("label", "m_%d_%d" % (index, k)))
    ops.append(("mul", 14, 10, 11))
    ops.append(("div", 15, 12, 10 + 1 + (index % 11)))
    ops.append(("add", 14, 14, 15))
    case = {
        "id": "meta.%02d.%s" % (index + 1, name),
        "index": index,
        "name": name,
        "title": "metamorphic input program %d (%s)" % (index + 1, name),
        "invariant": "identical architectural results under every schedule "
                     "mode; only route/cycle metrics may differ",
        "covers": ["metamorphic-v1", "deterministic-program"],
        "inputs": (a, b, c, d),
        "ops": ops,
        "budget": BUDGET_META,
    }
    return case


def meta_case_program(case: dict) -> dict:
    steps = counted(prologue(with_inputs=True)) \
        + counted(case["ops"]) \
        + counted([("obs_write", isa.OBS_SETUP_COUNT, 27)]) \
        + counted(epilogue("meta", oracle.id_word(case["id"], isa.FOLD_PRIME),
                           case["index"]))
    built = build_program(steps, "meta", case["id"], inputs=case["inputs"])
    built["case"] = case
    return built


def random_case_program(generated: dict) -> dict:
    """Lay out one generated seed and derive its oracle results.  The body
    steps are already resolved (the generator laid them); re-laying them in
    order reproduces the identical map."""
    built = build_program(list(generated["body_steps"]), "random",
                          generated["case_id"], inputs=generated["inputs"],
                          seed_word=generated["seed"])
    built["generated"] = generated
    return built


def run_case(built: dict) -> dict:
    results = run_program(built)
    suite = built["suite"]
    events = results["events"]
    results["class_counts"] = class_counts(events)
    results["cause_counts"] = cause_counts(events)
    results["boot_dynamic"] = built["machine"].dynamic["boot"]
    results["body_dynamic"] = built["machine"].dynamic["body"]
    results["handler_dynamic"] = built["machine"].dynamic["handler"]
    results["case_entry"] = LAYOUT["PROGTEXT"]
    results["lengths"] = built["lengths"]
    results["budget"] = {"directed": BUDGET_DIRECTED,
                         "random": BUDGET_RANDOM,
                         "meta": BUDGET_META}[suite]
    results["fold_windows"] = FOLD_WINDOWS[suite]
    # Class counts must exclude the final TOHOST store event for EVERY
    # suite: whether the consumer samples that event before the run ends is
    # a race, so every golden counts everything before it and the consumer
    # subtracts the tail event when it did observe one.
    tail = events[-1] if events else None
    if tail is None or not tail["is_store"] \
            or tail["store_addr"] != LAYOUT["TOHOST"]:
        raise ValueError("%s: the last expected event is not the TOHOST "
                         "store" % built["case_id"])
    results["class_counts_excl_final"] = class_counts(events[:-1])
    results["tail_class"] = insn_class(tail["insn"])
    if suite == "random":
        gen = built["generated"]
        results["schedule"] = gen["schedule"]
        results["schedules"] = MEMORY_DELAY_SCHEDULES
        results["coverage"] = gen["coverage"]
        for cause, needed in gen["coverage"]["required_causes"].items():
            actual = results["cause_counts"].get("cause_%s" % cause, 0)
            if actual < needed:
                raise ValueError("seed %d: independent full execution saw "
                                 "%d cause-%s traps, required %d"
                                 % (gen["seed"], actual, cause, needed))
        results["seeds"] = {
            "generator": gen["generator_seed"],
            "memory_delay": gen["memory_delay_seed"],
            "external": gen["external_seed"],
        }
        results["external_events"] = []
    else:
        # directed/meta: exact transaction log and exact per-class counts
        results["txn_log"] = results["txns"]
        results["txns"] = None
    results["load_txn_count"] = sum(1 for t in
                                    (results["txn_log"] or []) if not t["we"]) \
        if results.get("txn_log") else None
    return results


def validate() -> list:
    """Record-time structural validation.  Generation failures raise; this
    covers the checks that must hold before any emission happens."""
    errors = []
    rows = DIRECTED()
    errors.extend(_directed_errors(rows))
    if len(META_NAMES) != 64:
        errors.append("metamorphic suite must name exactly 64 programs")
    if len(META()) != 64:
        errors.append("metamorphic suite must build exactly 64 programs")
    if len(MEMORY_DELAY_SCHEDULES) != 4:
        errors.append("exactly four memory-delay schedules are declared")
    if RANDOM_SEEDS != 1000:
        errors.append("scalar-random-v1 covers seeds 0..999")
    if TARGET_COUNT != 2048:
        errors.append("every random seed carries exactly 2048 target "
                      "instructions")
    if CHECKPOINT_STRIDE != 512:
        errors.append("checkpoints land every 512 executed targets")
    # The handler's declared constants must reproduce on the final handler.
    lengths = handler_lengths()
    laid = build_handler_laid((lengths["recover"], lengths["ff"],
                               lengths["term"]))
    if len(laid) * 4 + LAYOUT["HANDLER_BASE"] > LAYOUT["HANDLER_END"]:
        errors.append("the handler outgrew its frozen window")
    for group, wanted in GROUP_COUNTS.items():
        got = sum(1 for row in rows if row["group"] == group)
        if got != wanted:
            errors.append("group %s holds %d of %d rows"
                          % (group, got, wanted))
    return errors
