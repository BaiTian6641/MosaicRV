#!/usr/bin/env python3
"""Guest-side NEMU reference replay driver (NemuDutReferenceAdapter).

Runs INSIDE the x86_64 Lima guest (`mosaic-x86`) against the pinned, live
V004-verified NEMU difftest library:

    nemu commit f39e3077d7bac3cd9a3a853a9300a5f8f0293a2c
    .so sha256 7418e2eacffdc2729a855e2feaf860fe417d63d6f2c579dda8e141498f26eb42
    DIFFTEST_REG_SIZE 1400 (143 fields, offsets from results/v004/abi_manifest.json)

Transport contract (no guest files are ever written):
    ssh <guest> python3 -c "<base64 exec payload>" --job-stdin   < job.json
The job (initial architectural state, RAM windows, DUT event stream or
program-level plan, readback windows) arrives on stdin; the single result is
one line on stdout:

    @@NEMU_REPLAY_RESULT@@ { ... }

Everything else the .so prints is C-level stdout noise and is redirected to
stderr for the duration of the replay, so stdout carries exactly one sentinel
line.  A guest process that dies (illegal instruction in the reference, abort)
produces no sentinel line; the HOST driver turns that into a named
REF_CRASH failure - a reference that cannot execute the program is a finding,
never a pass.

Comparison performed here (the reference's own state is only readable in this
process):
  * trace mode - one `difftest_exec(1)` per DUT event; the reference pc must
    walk the DUT's committed pc sequence exactly; written rd, written CSR,
    committed store (`difftest_store_commit`) and trap cause/epc/tval are
    compared field by field, by name, at the event they happened.
  * program mode - bounded per-instruction stepping toward the DUT's stop pc
    and tohost observation; memory readback comparison happens on the host.

This driver imports nothing from the DUT and knows no MosaicRV types: the job
carries the ABI manifest offsets and every expectation explicitly.  Every
refusal is named (MISSING_SYMBOL, REG_SIZE_MISMATCH, SO_SHA_MISMATCH,
ILLEGAL_PADDR, REGCPY_ARITY, JOB_MALFORMED, TRACE_PC_MISMATCH, FIELD_MISMATCH,
STORE_COMMIT_MISMATCH, TRAP_MISMATCH, UNSUPPORTED_FEATURE, PC_STALL, BUDGET).
"""
import base64
import ctypes
import hashlib
import json
import os
import sys

DIFFTEST_TO_DUT = 0
DIFFTEST_TO_REF = 1

SENTINEL = "@@NEMU_REPLAY_RESULT@@"

REQUIRED_SYMBOLS = [
    "difftest_init",
    "difftest_init_v2",
    "difftest_memcpy",
    "difftest_memcpy_init",
    "difftest_regcpy",
    "difftest_exec",
    "difftest_raise_intr",
    "difftest_csrcpy",
    "difftest_store_commit",
]

CSR_ARRAY_ENTRIES = 4096  # rtlreg_t csr_array[4096], 8 bytes each (RV64_FULL_DIFF)
CSR_ARRAY_BYTES = CSR_ARRAY_ENTRIES * 8

# Standard CSRs compared at end state. mip (0x344) is environment input and is
# never compared; identity CSRs (0xF11..0xF13) name the machine, not the run;
# counters (0xB00/0xB02, 0xB03..0xB1F, 0xC00..0xC02, 0x320 mcountinhibit)
# are platform-time quantities with no frozen value (declared, not patched).
END_STATE_CSR_COMPARE = [0x180, 0x300, 0x304, 0x305, 0x340, 0x341, 0x342, 0x343]
END_STATE_CSR_EXCLUDED = (
    [0x301, 0x320, 0x344, 0xF11, 0xF12, 0xF13]
    + list(range(0xB00, 0xB20))
    + list(range(0xC00, 0xC03))
)

SIZE_CODE_BYTES = {0: 1, 1: 2, 2: 4, 3: 8}

# NEMU's physical window (pinned build): CONFIG_MBASE..+MSIZE. Anything below
# MBASE is MMIO/device space and must never reach difftest_memcpy (the .so
# asserts guest_to_host() != NULL and would abort the process).
DEFAULT_MBASE = 0x80000000
DEFAULT_MSIZE = 0x7FF80000000


class Refused(Exception):
    """Named, fail-closed refusal. `reason` is a stable string."""

    def __init__(self, reason, detail):
        super().__init__("%s: %s" % (reason, detail))
        self.reason = reason
        self.detail = detail


def fail_result(reason, detail, **extra):
    out = {
        "driver": "nemu_ref_replay",
        "verdict": "FAIL",
        "error_reason": reason,
        "error_detail": detail,
    }
    out.update(extra)
    return out


def emit(result):
    sys.stdout.write(SENTINEL + " " + json.dumps(result, sort_keys=True) + "\n")
    sys.stdout.flush()


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def _int(value):
    """Job fields arrive as JSON numbers; standalone jobs may carry 0x..
    strings. Both are accepted, everything else is a job error."""
    if isinstance(value, str):
        return int(value, 16) if value.lower().startswith("0x") else int(value, 10)
    return int(value)


def load_job():
    if "--job-file" in sys.argv:
        path = sys.argv[sys.argv.index("--job-file") + 1]
        with open(path, "rb") as handle:
            return json.loads(handle.read().decode("utf-8"))
    raw = sys.stdin.buffer.read()
    if not raw:
        raise Refused("JOB_MALFORMED", "no job on stdin")
    return json.loads(raw.decode("utf-8"))


class QuietStdout(object):
    """Move C-level fd 1 to fd 2 while the .so runs, so its prints cannot
    corrupt the one sentinel JSON line this driver owns."""

    def __enter__(self):
        sys.stdout.flush()
        self.saved = os.dup(1)
        os.dup2(2, 1)
        return self

    def __exit__(self, *exc):
        sys.stdout.flush()
        os.dup2(self.saved, 1)
        os.close(self.saved)
        return False


class Reference(object):
    """The pinned .so, bound fail-closed."""

    def __init__(self, so_path, expect_sha256, reg_size, offsets):
        if not os.path.exists(so_path):
            raise Refused("SO_MISSING", so_path)
        with open(so_path, "rb") as handle:
            observed = sha256_bytes(handle.read())
        if expect_sha256 and observed != expect_sha256:
            raise Refused(
                "SO_SHA_MISMATCH",
                "observed %s want %s (%s)" % (observed, expect_sha256, so_path),
            )
        try:
            self.so = ctypes.CDLL(so_path)
        except OSError as exc:
            raise Refused("DLOPEN_REFUSED", str(exc))
        missing = [name for name in REQUIRED_SYMBOLS if not hasattr(self.so, name)]
        if missing:
            raise Refused("MISSING_SYMBOL", ",".join(missing))

        # Arity check before any call: a 3-argument LightQS regcpy bound here
        # would corrupt the stack on a 2-argument call. ctypes enforces
        # argtypes and raises TypeError, which the callers turn into
        # REGCPY_ARITY.
        self.so.difftest_regcpy.restype = None
        self.so.difftest_regcpy.argtypes = [ctypes.c_void_p, ctypes.c_bool]
        self.so.difftest_memcpy.restype = None
        self.so.difftest_memcpy.argtypes = [
            ctypes.c_uint64, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_bool,
        ]
        self.so.difftest_exec.restype = None
        self.so.difftest_exec.argtypes = [ctypes.c_uint64]
        self.so.difftest_init.restype = None
        self.so.difftest_init.argtypes = []
        self.so.difftest_csrcpy.restype = None
        self.so.difftest_csrcpy.argtypes = [ctypes.c_void_p, ctypes.c_bool]
        self.so.difftest_store_commit.restype = ctypes.c_int
        self.so.difftest_store_commit.argtypes = [
            ctypes.POINTER(ctypes.c_uint64),
            ctypes.POINTER(ctypes.c_uint64),
            ctypes.POINTER(ctypes.c_uint8),
        ]

        try:
            live = ctypes.c_uint.in_dll(self.so, "DIFFTEST_REG_SIZE").value
        except ValueError:
            raise Refused("MISSING_SYMBOL", "DIFFTEST_REG_SIZE not exported")
        self.reg_size_live = live
        if live != reg_size:
            raise Refused(
                "REG_SIZE_MISMATCH",
                "reference exports %d, ABI manifest derives %d" % (live, reg_size),
            )
        self.offsets = offsets
        self.reg_size = reg_size
        with QuietStdout():
            self.so.difftest_init()

    def _buf(self, size):
        return (ctypes.c_char * size).from_buffer(bytearray(size))

    def regcpy_to_ref(self, blob):
        buf = self._buf(len(blob))
        buf[:len(blob)] = blob
        try:
            with QuietStdout():
                self.so.difftest_regcpy(buf, DIFFTEST_TO_REF)
        except TypeError as exc:
            raise Refused("REGCPY_ARITY", str(exc))
        return buf  # ctypes view shares memory: keep alive at the call site

    def regcpy_from_ref(self):
        blob = bytearray(self.reg_size)
        buf = (ctypes.c_char * self.reg_size).from_buffer(blob)
        try:
            with QuietStdout():
                self.so.difftest_regcpy(buf, DIFFTEST_TO_DUT)
        except TypeError as exc:
            raise Refused("REGCPY_ARITY", str(exc))
        return blob

    def state_get(self, blob, field):
        off = self.offsets[field]
        return int.from_bytes(blob[off:off + 8], "little")

    def state_set(self, blob, field, value):
        off = self.offsets[field]
        blob[off:off + 8] = (int(value) & 0xFFFFFFFFFFFFFFFF).to_bytes(8, "little")

    def check_paddr(self, addr, length):
        mbase = DEFAULT_MBASE
        msize = DEFAULT_MSIZE
        if addr < mbase or length <= 0 or addr - mbase + length > msize:
            raise Refused(
                "ILLEGAL_PADDR",
                "window %#x..%#x is outside backed RAM %#x..%#x"
                % (addr, addr + length, mbase, mbase + msize),
            )

    def mem_write(self, addr, data):
        self.check_paddr(addr, len(data))
        buf = (ctypes.c_char * len(data)).from_buffer_copy(bytes(data))
        try:
            with QuietStdout():
                self.so.difftest_memcpy(addr, buf, len(data), DIFFTEST_TO_REF)
        except TypeError as exc:
            raise Refused("MEMCPY_ARITY", str(exc))

    def mem_read(self, addr, length):
        self.check_paddr(addr, length)
        blob = bytearray(length)
        buf = (ctypes.c_char * length).from_buffer(blob)
        try:
            with QuietStdout():
                self.so.difftest_memcpy(addr, buf, length, DIFFTEST_TO_DUT)
        except TypeError as exc:
            raise Refused("MEMCPY_ARITY", str(exc))
        return bytes(blob)

    def csrcpy_from_ref(self):
        blob = bytearray(CSR_ARRAY_BYTES)
        buf = (ctypes.c_char * CSR_ARRAY_BYTES).from_buffer(blob)
        try:
            with QuietStdout():
                self.so.difftest_csrcpy(buf, DIFFTEST_TO_DUT)
        except TypeError as exc:
            raise Refused("CSRCPY_ARITY", str(exc))
        return blob

    def csrcpy_to_ref(self, blob):
        if len(blob) != CSR_ARRAY_BYTES:
            raise Refused("CSR_INIT_SIZE", "full native CSR array required")
        buf = (ctypes.c_char * CSR_ARRAY_BYTES).from_buffer(blob)
        with QuietStdout():
            self.so.difftest_csrcpy(buf, DIFFTEST_TO_REF)

    def csr_get(self, blob, addr):
        if addr < 0 or addr >= CSR_ARRAY_ENTRIES:
            raise Refused("ILLEGAL_CSR", "%#x" % addr)
        off = addr * 8
        return int.from_bytes(blob[off:off + 8], "little")

    def exec_steps(self, n):
        with QuietStdout():
            self.so.difftest_exec(n)

    def store_commit(self, addr, data, mask):
        """Returns (rc, nemu_addr, nemu_data, nemu_mask); the out params carry
        NEMU's queue entry whenever rc != 0 (paddr.c check_store_commit)."""
        a = ctypes.c_uint64(addr)
        d = ctypes.c_uint64(data)
        m = ctypes.c_uint8(mask)
        with QuietStdout():
            rc = self.so.difftest_store_commit(
                ctypes.byref(a), ctypes.byref(d), ctypes.byref(m))
        return rc, a.value, d.value, m.value


def build_initial_state(job, ref):
    state = bytearray(ref.reg_size)
    init = job.get("state_init", {})
    for field, value in sorted(init.items()):
        if field not in ref.offsets:
            raise Refused("JOB_MALFORMED", "state_init names unknown field %r" % field)
        ref.state_set(state, field, _int(value))
    if "pc" not in init:
        raise Refused("JOB_MALFORMED", "state_init must set pc")
    if "mode" not in init:
        # The probe's rule: M-mode (3). PMP default-deny faults U-mode fetch.
        ref.state_set(state, "mode", 3)
    return state


def apply_initial_csrs(job, ref):
    init = job.get("reference_only_csr_init", {})
    if not init:
        return {}
    blob = ref.csrcpy_from_ref()
    for address, value in init.items():
        address, value = _int(address), _int(value)
        ref.csr_get(blob, address)  # bounds check before indexing the ABI array
        if value < 0 or value > 0xFFFFFFFFFFFFFFFF:
            raise Refused("CSR_INIT_VALUE", "CSR reset value is outside uint64")
        blob[address * 8:address * 8 + 8] = value.to_bytes(8, "little")
    ref.csrcpy_to_ref(blob)
    observed = ref.csrcpy_from_ref()
    for address, value in init.items():
        if ref.csr_get(observed, _int(address)) != _int(value):
            raise Refused("CSR_RESET_UNBOUND", "native CSR reset input was not applied")
    return init


def load_memory_windows(ref, windows):
    for index, window in enumerate(windows):
        try:
            data = base64.b64decode(window["data_b64"])
            addr = _int(window["addr"])
        except Exception as exc:
            raise Refused("JOB_MALFORMED", "memory window %d: %s" % (index, exc))
        ref.mem_write(addr, data)


def readback_windows(ref, specs):
    out = []
    for spec in specs:
        addr = _int(spec["addr"])
        length = int(spec["len"])
        ref.check_paddr(addr, length)
        out.append({
            "addr": addr,
            "len": length,
            "data_b64": base64.b64encode(ref.mem_read(addr, length)).decode("ascii"),
        })
    return out


def pc_chain(records):
    digest = hashlib.sha256()
    for pc in records:
        digest.update(int(pc).to_bytes(8, "little"))
    return digest.hexdigest()


MAJOR_OPCODE_MASK = 0x7F
MAJOR_AMO = 0x2F
MAJOR_VECTOR = 0x57


def decode_dest(insn):
    """Architectural destination of ONE instruction, decoded against the
    PINNED STANDARD encoding sources -- NEMU commit
    f39e3077d7bac3cd9a3a853a9300a5f8f0293a2c (MulanPSL-2.0)
    src/isa/riscv64/instr/rvf/decode.h, rvd/decode.h, rvzfa/decode.h,
    rvv/decode.h -- the same independent reference this difftest replays
    against, NOT the DUT's decoder; a disagreement fails by name here.

    Normative rows (def_INSTR patterns, abbreviated):

      0000111  f3 001/010/011          flh/flw/fld     -> FPR
               (I-type immediate is arbitrary: no funct7/rs2 constraint)
               f3 000/101/110/111      vload family    -> VRF
      0100111  fsw/fsd/vse*                            -> no arch write
      10010??  fmt bits[26:25] 00/01    fmadd family    -> FPR (f0 real)
      1010011  fmt = bits[26:25] (00=S, 01=D), hi = bits[31:26]:
        000000/1/2/3                    fadd/fsub/fmul/fdiv    -> FPR
        000100 f3 0/1/2                 fsgnj/n/x              -> FPR
        000101 f3 0/1                   fmin/fmax              -> FPR
                f3 4/5 (Zfa)            fminm/fmaxm            -> FPR
        001010 rs2 0                    fsqrt                  -> FPR
               rs2 4/5 (Zfa)            fround(nx)             -> FPR
        101000 f3 0/1/2                 fle/flt/feq            -> GPR
               f3 4/5 (Zfa)             fleq/fltq              -> GPR
        110000 rs2 0..3                 fcvt.[w|wu|l|lu]       -> GPR
               (fmt 01) rs2 8 f3 1      fcvtmod.w.d            -> GPR
        110100 rs2 0..3                 fcvt.[s|d].[w|wu|l|lu] -> FPR
        111000 rs2 0 f3 0               fmv.x.w / fmv.x.d      -> GPR
               rs2 0 f3 1               fclass.s / fclass.d    -> GPR
        111100 f3 0 rs2 0               fmv.w.x / fmv.d.x      -> FPR
               f3 0 rs2 1               fli.s / fli.d (Zfa)    -> FPR
        010000 fmt 00 rs2 1             fcvt.s.d               -> FPR
               fmt 01 rs2 0             fcvt.d.s               -> FPR
               rs2 4/5 (Zfa)            fround(nx)             -> FPR
      1010111  f3 111, bit25==0        vsetvli                -> GPR (vl)
               f3 111, bits[31:30]==11  vsetivli               -> GPR
               f3 111, funct7 1000000   vsetvl                 -> GPR
               (rvv/decode.h vsetvl_dispatch; every other f3 = vector op)
      integer majors (lui/auipc/jal/jalr/load/OP/OP-32)  -> GPR (x0 rule)
      branches / stores / FENCE / non-CSR SYSTEM           -> no write

    Unknown or reserved encodings return class "illegal": the caller fails
    named instead of guessing. x0 discard applies to GPR destinations only;
    f0 is a real register.
    """
    opcode = insn & MAJOR_OPCODE_MASK
    rd = (insn >> 7) & 0x1F
    f3 = (insn >> 12) & 0x7
    rs2 = (insn >> 20) & 0x1F
    x0_rule = rd != 0

    if opcode == 0x57:
        if f3 == 0b111:
            if ((insn >> 25) & 1) == 0:
                return ("gpr", rd, x0_rule)            # vsetvli
            if ((insn >> 30) & 0b11) == 0b11:
                return ("gpr", rd, x0_rule)            # vsetivli
            if ((insn >> 25) & 0x7F) == 0b1000000:
                return ("gpr", rd, x0_rule)            # vsetvl
            return ("illegal", None, False)
        return ("vector", None, False)                 # vopi/vopf/vopm ops
    if opcode == 0x07:
        if f3 in (0b001, 0b010, 0b011):
            return ("fpr", rd, True)                   # flh / flw / fld
        if f3 in (0b000, 0b101, 0b110, 0b111):
            return ("vector", None, False)             # vload family
        return ("illegal", None, False)
    if opcode == 0x27:
        return (None, None, False)                     # fsw / fsd / vse*
    if opcode in (0x43, 0x47, 0x4B, 0x4F):
        if ((insn >> 25) & 0b11) in (0b00, 0b01):
            return ("fpr", rd, True)                   # fmadd family S/D
        return ("illegal", None, False)
    if opcode == 0x53:
        fmt = (insn >> 25) & 0b11
        hi = (insn >> 26) & 0b111111
        if fmt not in (0b00, 0b01):
            return ("illegal", None, False)            # H/Q not claimed
        # The rm-bearing forms carry the rounding mode in funct3: 0..4 are
        # the defined modes and 7 is DYN; 5/6 are reserved and fail closed
        # (fp_rm_bad_c on the DUT, rsvd in the standard tables).
        if hi in (0b000000, 0b000001, 0b000010, 0b000011, 0b001010,
                  0b110000, 0b110100, 0b010000) and f3 in (0b101, 0b110):
            return ("illegal", None, False)
        if hi in (0b000000, 0b000001, 0b000010, 0b000011):
            return ("fpr", rd, True)                   # fadd/fsub/fmul/fdiv
        if hi == 0b000100:
            if f3 in (0b000, 0b001, 0b010):
                return ("fpr", rd, True)               # fsgnj/n/x
            return ("illegal", None, False)
        if hi == 0b000101:
            if f3 in (0b000, 0b001):
                return ("fpr", rd, True)               # fmin/fmax
            if f3 in (0b100, 0b101):
                return ("fpr", rd, True)               # fminm/fmaxm (Zfa)
            return ("illegal", None, False)
        if hi == 0b001010:
            if rs2 == 0:
                return ("fpr", rd, True)               # fsqrt
            if rs2 in (0b100, 0b101):
                return ("fpr", rd, True)               # fround(nx) (Zfa)
            return ("illegal", None, False)
        if hi == 0b101000:
            if f3 in (0b000, 0b001, 0b010):
                return ("gpr", rd, x0_rule)            # fle/flt/feq
            if f3 in (0b100, 0b101):
                return ("gpr", rd, x0_rule)            # fleq/fltq (Zfa)
            return ("illegal", None, False)
        if hi == 0b110000:
            if rs2 <= 3:
                return ("gpr", rd, x0_rule)            # fcvt.[w|wu|l|lu]
            if fmt == 0b01 and rs2 == 0b01000 and f3 == 0b001:
                return ("gpr", rd, x0_rule)            # fcvtmod.w.d (Zfa)
            return ("illegal", None, False)
        if hi == 0b110100:
            if rs2 <= 3:
                return ("fpr", rd, True)               # fcvt.[s|d].[w|wu|l|lu]
            return ("illegal", None, False)
        if hi == 0b111000:
            if rs2 == 0 and f3 in (0b000, 0b001):
                return ("gpr", rd, x0_rule)            # fmv.x.[w|d] / fclass
            return ("illegal", None, False)
        if hi == 0b111100:
            if f3 == 0b000 and rs2 == 0:
                return ("fpr", rd, True)               # fmv.w.x / fmv.d.x
            if f3 == 0b000 and rs2 == 1:
                return ("fpr", rd, True)               # fli.s / fli.d (Zfa)
            return ("illegal", None, False)
        if hi == 0b010000:
            if (fmt == 0b00 and rs2 == 0b001) or \
               (fmt == 0b01 and rs2 == 0b000):
                return ("fpr", rd, True)               # fcvt.s.d / fcvt.d.s
            if rs2 in (0b100, 0b101):
                return ("fpr", rd, True)               # fround(nx) (Zfa)
            return ("illegal", None, False)
        return ("illegal", None, False)
    if opcode in (0x37, 0x17, 0x6F, 0x67, 0x03, 0x13, 0x1B, 0x33, 0x3B):
        return ("gpr", rd, x0_rule)              # lui/auipc/jal/jalr/load/imm/op
    if opcode == 0x73:
        if f3 in (0b001, 0b010, 0b011, 0b101, 0b110, 0b111):
            return ("gpr", rd, x0_rule)          # csrrw/i, csrrs/c variants
        return (None, None, False)               # ecall/ebreak/mret/wfi...
    if opcode in (0x63, 0x23, 0x0F):
        return (None, None, False)               # branches, stores, fence
    return ("illegal", None, False)              # unassigned/custom space


def changed_registers(ref, before, after):
    """Every GPR/FPR whose value changed across one step. This is a
    SPURIOUS-WRITE check only: a defined destination may legally rewrite
    its old value (addi x5, x0, 0 into a zeroed x5), so absence of a change
    never implies absence of a write."""
    changed = []
    for k in range(1, 32):
        field = "gpr%d" % k
        if field in ref.offsets and \
                ref.state_get(before, field) != ref.state_get(after, field):
            changed.append(("gpr", k))
    for k in range(0, 32):
        field = "fpr%d" % k
        if field in ref.offsets and \
                ref.state_get(before, field) != ref.state_get(after, field):
            changed.append(("fpr", k))
    return changed


def compare_trace(ref, job):
    """One difftest_exec(1) per DUT event; field-by-field compare by name.

    Checked per event: pre-step pc; post-step pc for EVERY event (the last
    via the observed continuation final_pc_after); the destination write,
    with class and index taken from what the reference actually changed --
    so FCMP/FCVT-to-int/FMV.X.* compare the GPR they really write and FL/
    FMA compare the FPR, f0 included -- held against the DUT's captured rd
    write (index must agree; an observed write the capture did not record
    is a named failure, never skipped); the written CSR; the committed
    store beat; trap cause/epc/mtval."""
    events = job.get("events")
    if not events:
        raise Refused("JOB_MALFORMED", "trace mode requires events")
    final_pc_after = job.get("final_pc_after")
    if final_pc_after is None:
        raise Refused(
            "PC_AFTER_UNOBSERVED",
            "job carries no observed next pc for the last event; the host "
            "must supply the DUT's own continuation or refuse the run",
        )
    final_pc_after = _int(final_pc_after)
    pcs = []
    mismatch = None
    compared = 0
    vector_dest_events = 0
    gpr_dest_events = 0
    fpr_dest_events = 0
    ebreak_mtval_choices = []

    for position, event in enumerate(events):
        idx = int(event["idx"])
        pc_before = _int(event["pc"])
        if "insn" not in event or event["insn"] is None:
            raise Refused(
                "JOB_MALFORMED",
                "event %s carries no insn bits; the AMO class is derived "
                "from the captured instruction" % event.get("idx"),
            )
        insn = _int(event["insn"]) & 0xFFFFFFFF
        state = ref.regcpy_from_ref()
        got_pc = ref.state_get(state, "pc")
        pcs.append(got_pc)
        if got_pc != pc_before:
            mismatch = {
                "event_index": idx,
                "field": "pc",
                "dut": pc_before,
                "ref": got_pc,
                "kind": "TRACE_PC_MISMATCH",
            }
            break

        kind = str(event.get("kind", "RETIRE"))
        is_trap = kind == "TRAP"
        is_store = bool(event.get("is_store", False)) and not is_trap
        software_ebreak = (
            job.get("software_ebreak_mtval_choices") is True and is_trap
            and insn == 0x00100073
            and ref.mem_read(got_pc, 4) == b"\x73\x00\x10\x00")
        if (insn & MAJOR_OPCODE_MASK) == MAJOR_AMO:
            raise Refused(
                "UNSUPPORTED_FEATURE",
                "captured AMO instruction %08x at event %s: atomics are "
                "outside the difftest intersection (NEMU's store-commit "
                "queue carries no AMO stores)" % (insn, event.get("idx")),
            )

        ref.exec_steps(1)
        compared += 1
        after = ref.regcpy_from_ref()

        # The post-step PC transition is checked for EVERY event, last one
        # included.
        expected_after = _int(event["pc_after"]) if "pc_after" in event \
            else final_pc_after
        got_after = ref.state_get(after, "pc")
        pcs.append(got_after)
        if got_after != expected_after:
            mismatch = {
                "event_index": idx, "field": "pc_after",
                "dut": expected_after, "ref": got_after,
                "kind": "TRACE_PC_MISMATCH",
            }
            break

        # A trap suppresses every architectural destination, including a
        # reserved encoding. The native step's PC, trap CSRs and absence of
        # register effects are still checked; a nontrapping unknown fails closed.
        dest_class, dest_index, reg_write = (
            (None, None, False) if is_trap else decode_dest(insn))
        if dest_class == "illegal":
            raise Refused(
                "UNSUPPORTED_FEATURE",
                "event %s carries instruction %08x: unknown or reserved "
                "encoding outside the difftest intersection"
                % (event.get("idx"), insn),
            )
        expected_changed = set()
        if is_trap:
            # A trapping instruction writes no architectural register; its
            # decoded destination is suppressed by the trap.
            changed = changed_registers(ref, state, after)
            if changed:
                mismatch = {
                    "event_index": idx, "field": "dest_write",
                    "dut": None, "ref": changed,
                    "kind": "TRAP_DEST_WRITE",
                }
                break
        else:
            if reg_write and not event.get("has_rd"):
                mismatch = {
                    "event_index": idx,
                    "field": "%s%d" % (dest_class, dest_index),
                    "dut": None, "ref": "architectural destination write "
                    "not captured (has_rd=false)",
                    "kind": "DEST_WRITE_UNCAPTURED",
                }
                break
            if event.get("has_rd") and not (dest_class in ("gpr", "fpr")
                                            and reg_write):
                mismatch = {
                    "event_index": idx, "field": "dest_class",
                    "dut": {"has_rd": True, "rd": int(event.get("rd", 0))},
                    "ref": {"class": dest_class, "write": reg_write},
                    "kind": "DEST_CLASS_CONFLICT",
                }
                break
            if dest_class in ("gpr", "fpr") and reg_write:
                field = "%s%d" % (dest_class, dest_index)
                want = _int(event["rd_value"])
                got = ref.state_get(after, field)
                expected_changed.add((dest_class, dest_index))
                if dest_class == "fpr":
                    fpr_dest_events += 1
                else:
                    gpr_dest_events += 1
                if got != want:
                    mismatch = {
                        "event_index": idx, "field": field,
                        "dut": want, "ref": got, "kind": "FIELD_MISMATCH",
                    }
                    break
            if dest_class == "vector":
                vector_dest_events += 1
            changed = changed_registers(ref, state, after)
            extra = [c for c in changed if c not in expected_changed]
            if extra:
                mismatch = {
                    "event_index": idx, "field": "spurious_write",
                    "dut": None,
                    "ref": {"changed": [list(c) for c in extra],
                            "expected": [list(c) for c in expected_changed]},
                    "kind": "SPURIOUS_WRITE_REF",
                }
                break

        if not is_trap and event.get("csr_we"):
            csr_addr = int(event["csr_addr"])
            want = _int(event["csr_value"])
            csr_blob = ref.csrcpy_from_ref()
            got = ref.csr_get(csr_blob, csr_addr)
            if got != want:
                mismatch = {
                    "event_index": idx, "field": "csr%#x" % csr_addr,
                    "dut": want, "ref": got, "kind": "FIELD_MISMATCH",
                }
                break

        width = (insn >> 12) & 7
        if (insn & 0x7f) == 0x27 and width in (0, 5, 6, 7):
            if "vector_store_beats" not in event:
                raise Refused("VECTOR_STORES_UNOBSERVED",
                              "vector-store macro carries no accepted DUT bus beats")
            dut_bytes = {}
            for beat in event["vector_store_beats"]:
                address, data, mask = _int(beat["addr"]), _int(beat["data"]), _int(beat["mask"])
                for byte in range(8):
                    if mask & (1 << byte):
                        dut_bytes[address + byte] = (data >> (8 * byte)) & 255
            ref_bytes = {}
            # Pinned check_store_commit pops even on mismatch and returns the
            # actual tuple. An empty queue leaves the zero mask untouched.
            # 32 architectural registers * VLEN128/8 bound one instruction.
            for _ in range(513):
                _, address, data, mask = ref.store_commit(0, 0, 0)
                if mask == 0:
                    break
                for byte in range(8):
                    if mask & (1 << byte):
                        ref_bytes[address + byte] = (data >> (8 * byte)) & 255
            else:
                raise Refused("VECTOR_STORE_QUEUE_UNBOUNDED",
                              "reference vector-store queue exceeds architectural VRF bytes")
            if dut_bytes != ref_bytes:
                first = next(address for address in sorted(set(dut_bytes) | set(ref_bytes))
                             if dut_bytes.get(address) != ref_bytes.get(address))
                mismatch = {
                    "event_index": idx, "kind": "VECTOR_STORE_COMMIT_MISMATCH",
                    "field": "vector_store_byte", "addr": first,
                    "dut": dut_bytes.get(first), "ref": ref_bytes.get(first),
                }
                break

        if is_store:
            size_code = int(event.get("store_size_code", 3))
            if size_code not in SIZE_CODE_BYTES:
                raise Refused("JOB_MALFORMED", "store size code %d" % size_code)
            nbytes = SIZE_CODE_BYTES[size_code]
            addr = _int(event["store_addr"])
            data = _int(event["store_data"])
            if addr & (nbytes - 1):
                raise Refused(
                    "UNSUPPORTED_FEATURE",
                    "misaligned store at event %d: the difftest intersection is "
                    "aligned stores only (one 8B-window beat per retired store)"
                    % idx,
                )
            beat_addr = addr & ~0x7
            offset = addr & 0x7
            size_mask = (1 << (nbytes * 8)) - 1
            beat_data = ((data & size_mask) << (offset * 8)) & 0xFFFFFFFFFFFFFFFF
            beat_mask = (((1 << nbytes) - 1) << offset) & 0xFF
            rc, naddr, ndata, nmask = ref.store_commit(beat_addr, beat_data, beat_mask)
            if rc != 0:
                mismatch = {
                    "event_index": idx, "kind": "STORE_COMMIT_MISMATCH",
                    "field": "store_commit",
                    "dut": {"addr": beat_addr, "data": beat_data, "mask": beat_mask},
                    "ref": {"addr": naddr, "data": ndata, "mask": nmask},
                }
                break

        if is_trap:
            checks = [("mcause", "trap_cause"), ("mepc", "trap_epc"),
                      ("mtval", "trap_tval")]
            for ref_field, dut_field in checks:
                if dut_field not in event:
                    raise Refused("TRAP_FIELD_UNOBSERVED",
                                  "event %s lacks %s" % (idx, dut_field))
                want = _int(event[dut_field])
                got = ref.state_get(after, ref_field)
                if ref_field == "mtval" and software_ebreak and ref.state_get(after, "mcause") == 3:
                    allowed = (0, got_pc)  # independently observed native pre-step PC
                    if got in allowed and want in allowed:
                        if got != want:
                            ref.state_set(after, "mtval", want)
                            ref.regcpy_to_ref(after)
                            ebreak_mtval_choices.append(
                                {"event_index": idx, "pc": got_pc, "dut": want, "ref": got})
                        continue
                    mismatch = {
                        "event_index": idx, "field": ref_field,
                        "dut": want, "ref": got, "kind": "TRAP_MISMATCH",
                    }
                    break
                if got != want:
                    mismatch = {
                        "event_index": idx, "field": ref_field,
                        "dut": want, "ref": got, "kind": "TRAP_MISMATCH",
                    }
                    break
            if mismatch:
                break

    state = ref.regcpy_from_ref()
    if "tohost_addr" not in job.get("stop", {}):
        raise Refused("JOB_MALFORMED", "missing tohost observation address")
    tohost_addr = _int(job["stop"]["tohost_addr"])
    tohost_observed = int.from_bytes(ref.mem_read(tohost_addr, 8), "little")
    result = {
        "mode": "trace",
        "events_total": len(events),
        "events_compared": compared,
        "pc_transitions_compared": len(pcs),
        "gpr_dest_events_compared": gpr_dest_events,
        "fpr_dest_events_compared": fpr_dest_events,
        "vector_dest_events_not_compared": vector_dest_events,
        "software_ebreak_mtval_choice_policy": bool(job.get("software_ebreak_mtval_choices")),
        "software_ebreak_mtval_choices": ebreak_mtval_choices,
        "tohost_observed": tohost_observed,
        "pc_sha256": pc_chain(pcs),
        "pc_first": pcs[:8],
        "pc_last": pcs[-8:],
        "state_blob_sha256": sha256_bytes(bytes(state)),
        "state_final_b64": base64.b64encode(bytes(state)).decode("ascii"),
    }
    if mismatch is not None:
        result["verdict"] = "FAIL"
        result["error_reason"] = mismatch.pop("kind")
        result["error_detail"] = "first difference by named field"
        result["first_mismatch"] = mismatch
    else:
        result["verdict"] = "PASS"
        result["first_mismatch"] = None
        csr_blob = ref.csrcpy_from_ref()
        end_state = {}
        for addr in END_STATE_CSR_COMPARE:
            end_state["%#05x" % addr] = ref.csr_get(csr_blob, addr)
        result["csr_end_state"] = end_state
        result["csr_excluded"] = ["%#05x" % a for a in END_STATE_CSR_EXCLUDED]
    return result


def run_program(ref, job):
    """Bounded per-instruction stepping toward tohost / the DUT's stop pc.
    Only the configured pass code is a successful exit: a nonzero tohost
    with any other value is a completed replay of a FAILING program and is
    reported as such (TOHOST_FAILURE_CODE), never as PASS."""
    stop = job.get("stop", {})
    tohost_addr = _int(stop["tohost_addr"])
    stop_pc = _int(stop.get("stop_pc", 0))
    pass_code = _int(job.get("stop", {}).get("pass_code", 1))
    budget = int(job.get("budget_steps", 0))
    if budget <= 0:
        raise Refused("JOB_MALFORMED", "program mode requires budget_steps > 0")
    poll_every = max(1, int(job.get("tohost_poll_every", 64)))

    pcs = []
    stall_run = 0
    prev_pc = None
    tohost_value = 0
    verdict = None
    reason = None
    steps = 0
    while steps < budget:
        state = ref.regcpy_from_ref()
        pc = ref.state_get(state, "pc")
        pcs.append(pc)
        if pc == stop_pc:
            # The DUT parked here; one confirmation step then stop.
            ref.exec_steps(1)
            steps += 1
            state = ref.regcpy_from_ref()
            if ref.state_get(state, "pc") != stop_pc:
                verdict, reason = "FAIL", "PC_DIVERGED_AT_STOP"
            break
        if prev_pc is not None and pc == prev_pc:
            stall_run += 1
            if stall_run >= 16:
                verdict, reason = "FAIL", "PC_STALL"
                break
        else:
            stall_run = 0
        prev_pc = pc
        ref.exec_steps(1)
        steps += 1
        if steps % poll_every == 0:
            tohost_value = int.from_bytes(ref.mem_read(tohost_addr, 8), "little")
            if tohost_value != 0:
                break
    # A park may be reached between polls. Observe the actual exit word after
    # the last executed instruction; a matching PC is never a substitute.
    tohost_value = int.from_bytes(ref.mem_read(tohost_addr, 8), "little")
    if verdict is None:
        if steps > 0 and tohost_value == pass_code:
            verdict, reason = "PASS", None
        elif tohost_value == 0:
            verdict, reason = "FAIL", "TOHOST_UNOBSERVED"
        else:
            verdict, reason = "FAIL", "TOHOST_FAILURE_CODE"

    state = ref.regcpy_from_ref()
    result = {
        "mode": "program",
        "steps_executed": steps,
        "pc_sha256": pc_chain(pcs),
        "pc_first": pcs[:8],
        "pc_last": pcs[-8:],
        "tohost_observed": tohost_value,
        "pass_code": pass_code,
        "state_blob_sha256": sha256_bytes(bytes(state)),
        "state_final_b64": base64.b64encode(bytes(state)).decode("ascii"),
        "verdict": verdict,
    }
    if reason:
        result["error_reason"] = reason
        result["error_detail"] = (
            "the reference finished the program with tohost=%#x, not the "
            "configured pass code" % tohost_value
            if reason == "TOHOST_FAILURE_CODE"
            else "program-level replay did not reach its exit")
    return result

def capture_scalar_reference(ref, job):
    """Generate expected effects from NEMU alone; no DUT events or values."""
    if job.get("events"):
        raise Refused("JOB_MALFORMED", "reference capture cannot consume DUT events")
    stop = job["stop"]
    tohost = _int(stop["tohost_addr"])
    pass_code = _int(stop["pass_code"])
    budget = _int(job["budget_steps"])
    if budget <= 0:
        raise Refused("JOB_MALFORMED", "reference capture needs a positive bound")
    events = []
    for index in range(budget):
        before = ref.regcpy_from_ref()
        pc = ref.state_get(before, "pc")
        word = int.from_bytes(ref.mem_read(pc, 4), "little")
        opcode = word & 0x7F
        if word & 3 != 3 or opcode not in (
                0x03, 0x13, 0x1B, 0x33, 0x3B, 0x37, 0x17,
                0x6F, 0x67, 0x63, 0x23, 0x0F, 0x73):
            raise Refused("REFERENCE_CAPTURE_UNSUPPORTED",
                          "scalar RV64IM/Zicsr word %#x at %#x" % (word, pc))
        f3 = (word >> 12) & 7
        if opcode == 0x73 and f3 not in (1, 2, 3, 5, 6, 7):
            raise Refused("REFERENCE_CAPTURE_SYSTEM_BOUNDARY",
                          "trap/privileged SYSTEM word %#x at %#x" % (word, pc))
        kind, rd, writes = decode_dest(word)
        if kind not in (None, "gpr"):
            raise Refused("REFERENCE_CAPTURE_UNSUPPORTED",
                          "destination class %r at %#x" % (kind, pc))
        store = opcode == 0x23
        address = data = 0
        if store:
            if f3 not in SIZE_CODE_BYTES:
                raise Refused("REFERENCE_CAPTURE_RESERVED", "STORE funct3 %d" % f3)
            immediate = ((word >> 25) << 5) | ((word >> 7) & 31)
            if immediate & 0x800:
                immediate -= 0x1000
            rs1, rs2 = (word >> 15) & 31, (word >> 20) & 31
            address = (ref.state_get(before, "gpr%d" % rs1) + immediate) & \
                      0xFFFFFFFFFFFFFFFF
            data = ref.state_get(before, "gpr%d" % rs2)
        ref.exec_steps(1)
        after = ref.regcpy_from_ref()
        next_pc = ref.state_get(after, "pc")
        csr_we = opcode == 0x73 and (f3 in (1, 5) or ((word >> 15) & 31) != 0)
        csr_addr = word >> 20 if csr_we else 0
        csr_value = ref.csr_get(ref.csrcpy_from_ref(), csr_addr) if csr_we else 0
        event = {
            "pc": pc, "pc_after": next_pc, "insn": word,
            "reg_we": bool(writes), "rd": rd if writes else 0,
            "rd_value": ref.state_get(after, "gpr%d" % rd) if writes else 0,
            "is_store": store, "store_addr": address, "store_data": data,
            "store_size_code": f3 if store else 0,
            "csr_we": bool(csr_we), "csr_addr": csr_addr, "csr_value": csr_value,
            "is_trap": False,
        }
        if store:
            width = SIZE_CODE_BYTES[f3]
            actual = ref.mem_read(address, width)
            expected = (data & ((1 << (8 * width)) - 1)).to_bytes(width, "little")
            if actual != expected:
                raise Refused("REFERENCE_CAPTURE_STORE_MISMATCH",
                              "NEMU store at %#x did not produce its own bytes" % pc)
        events.append(event)
        exit_word = int.from_bytes(ref.mem_read(tohost, 8), "little")
        if exit_word != 0:
            return {
                "mode": "reference_capture", "verdict": "PASS" if exit_word == pass_code else "FAIL",
                "error_reason": None if exit_word == pass_code else "TOHOST_FAILURE_CODE",
                "steps_executed": len(events), "events": events,
                "tohost_observed": exit_word, "pass_code": pass_code,
                "stop_pc": next_pc,
                "state_final_b64": base64.b64encode(bytes(after)).decode("ascii"),
                "state_blob_sha256": sha256_bytes(bytes(after)),
                "reference_values_source": "pinned NEMU state/memory after real difftest_exec(1)",
                "dut_events_consumed": False,
            }
    raise Refused("REFERENCE_CAPTURE_BOUND", "reference did not reach the exit protocol")



def main():
    try:
        job = load_job()
    except Refused as exc:
        emit(fail_result(exc.reason, exc.detail))
        return 1
    except Exception as exc:
        emit(fail_result("JOB_MALFORMED", str(exc)))
        return 1

    try:
        ref_so = job["ref_so"]
        reg_size = int(job["reg_size"])
        offsets = job["offsets"]
    except (KeyError, TypeError, ValueError) as exc:
        emit(fail_result("JOB_MALFORMED", "missing core field: %s" % exc))
        return 1
    if not os.path.isabs(ref_so):
        home = os.environ.get("HOME", "/root")
        ref_so = os.path.join(home, ref_so)

    try:
        ref = Reference(
            ref_so, job.get("ref_so_sha256"), reg_size, offsets)
        state = build_initial_state(job, ref)
        state_view = ref.regcpy_to_ref(state)
        del state_view
        initial_csrs = apply_initial_csrs(job, ref)
        load_memory_windows(ref, job.get("memory_windows", []))
        if job.get("mode", "trace") == "trace":
            result = compare_trace(ref, job)
        elif job.get("mode") == "program":
            result = run_program(ref, job)
        elif job.get("mode") == "reference_capture":
            result = capture_scalar_reference(ref, job)
        else:
            raise Refused("JOB_MALFORMED", "unknown replay mode")
        result["reg_size_live"] = ref.reg_size_live
        result["reference_only_csr_init"] = initial_csrs
        result["reference_reset_contract"] = job.get("reference_reset_contract")
        result["ref_so"] = ref_so
        result["readback_windows"] = readback_windows(
            ref, job.get("readback_windows", []))
        if result.get("verdict") == "PASS":
            expected_fcsr = job.get("expected_fcsr_end_state")
            if expected_fcsr is None:
                raise Refused("JOB_MALFORMED", "missing observed end-state fcsr")
            observed_fcsr = ref.state_get(ref.regcpy_from_ref(), "fcsr")
            result["fcsr_end_state"] = observed_fcsr
            if observed_fcsr != _int(expected_fcsr):
                result["verdict"] = "FAIL"
                result["error_reason"] = "FCSR_END_STATE_MISMATCH"
                result["first_mismatch"] = {
                    "field": "fcsr", "dut": _int(expected_fcsr),
                    "ref": observed_fcsr,
                }
    except Refused as exc:
        emit(fail_result(exc.reason, exc.detail))
        return 1
    except Exception as exc:  # unexpected: still named, never silent
        emit(fail_result("REF_INTERNAL_ERROR", repr(exc)))
        return 1

    emit(result)
    return 0 if result.get("verdict") == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
