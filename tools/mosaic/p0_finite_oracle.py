"""Independent host semantics for the p0 finite corpora.

Suite contract: docs/validation-plan.md §4, tasks V-025 (directed), V-036
(manifests/seeds), V-037 (constrained fuzz); implementation-plan I-080.

This module is the corpus's reference model.  It executes the DECLARED step
map -- the same layout the emitter renders to assembly -- on a host model of
RV64IM_Zicsr in M-mode and of the frozen p0 platform, and produces

  * the exact per-instruction retire/trap event trace (pc, instruction bits,
    rd/value, store address, CSR effect, trap cause/tval) the consumer
    compares against the core's retire stream,
  * the expected final RAM bytes (observation region, ledger, guards,
    signatures), the architectural memory-attempt log, and
  * the per-class/per-cause accounting the random suite pins.

Nothing here reads DUT output, RTL, assembler output or linker output.  The
platform rules (region map, fault precedence, device behaviour) mirror the
FROZEN harness in sim/common/memory_model.cpp and the LSU endpoint contract
in rtl/core/lsu_cache/mosaic_lsu_endpoint.sv: misalignment is refused before a bus
request, loads reach the endpoint's memory response, and store PMA refusals
are decided before queue admission. Protocol stores land in the device
window rather than in RAM; load/store bus interleaving is not ISA order.
"""

from __future__ import annotations

from mosaic import p0_finite_isa as isa
from mosaic.p0_finite_isa import MASK64, MASK32, u64, sext, reg

# Frozen platform map (config/memory/p0.json, profile p0; same transcription
# as sim/common/memory_model.cpp).
BOOT_ROM_BASE, BOOT_ROM_SIZE = 0x00000000, 0x00001000
UART_BASE, UART_SIZE = 0x00100000, 0x00000100
TEST_HARNESS_BASE, TEST_HARNESS_SIZE = 0x00102000, 0x00000010
CLINT_BASE, CLINT_SIZE = 0x02000000, 0x00001000
RAM_BASE, RAM_SIZE = 0x80000000, 0x00200000
TOHOST, FROMHOST = 0x80001000, 0x80001008

# Trap causes (rtl/common/mosaic_pkg.sv).
CAUSE_INSN_MISALIGNED = 0
CAUSE_INSN_ACCESS = 1
CAUSE_ILLEGAL = 2
CAUSE_BREAKPOINT = 3
CAUSE_LOAD_MISALIGNED = 4
CAUSE_LOAD_ACCESS = 5
CAUSE_STORE_MISALIGNED = 6
CAUSE_STORE_ACCESS = 7
CAUSE_ECALL_M = 11

K_ROM, K_UART, K_HARNESS, K_CLINT, K_RAM = \
    "rom", "uart", "harness", "clint", "ram"

REGIONS = [
    (BOOT_ROM_BASE, BOOT_ROM_SIZE, K_ROM, False, True),
    (UART_BASE, UART_SIZE, K_UART, True, False),
    (TEST_HARNESS_BASE, TEST_HARNESS_SIZE, K_HARNESS, True, False),
    (CLINT_BASE, CLINT_SIZE, K_CLINT, True, False),
    (RAM_BASE, RAM_SIZE, K_RAM, True, True),
]


class MachineError(Exception):
    pass


class MachineStuck(MachineError):
    pass


def _lookup(address: int):
    for base, size, kind, writable, executable in REGIONS:
        if base <= address < base + size:
            return base, size, kind, writable, executable
    return None

def _store_prebus_refused(address: int, size: int) -> bool:
    """Frozen p0 store-admission rule, including undefined device registers."""
    region = _lookup(address)
    if region is None:
        return True
    base, extent, kind, writable, _executable = region
    return (not writable or kind == K_HARNESS
            or address + size > base + extent)



def rotl64(value: int, amount: int) -> int:
    value &= MASK64
    return ((value << amount) | (value >> (64 - amount))) & MASK64


def foldw(words, prime: int) -> int:
    """The fold the generated firmware computes word by word:
    h = (rotl64(h ^ w, 31) + prime) mod 2^64, starting from h = 0."""
    h = 0
    prime &= MASK64
    for word in words:
        h = u64(rotl64(h ^ word, 31) + prime)
    return h


def id_word(text: str, prime: int) -> int:
    """The identity word a body writes into its observation region: foldw of
    the case id's UTF-8 bytes with the corpus prime.  Binds a result record to
    the declaration that produced it."""
    data = text.encode("utf-8")
    padded = data + b"\x00" * ((8 - len(data) % 8) % 8)
    words = [int.from_bytes(padded[i:i + 8], "little")
             for i in range(0, len(padded), 8)]
    return foldw(words, prime)


class Memory:
    """Sparse RAM/ROM with the frozen device rules (memory_model.cpp)."""

    def __init__(self):
        self.pages = {}
        self.uart = bytearray()
        self.device_events = []
        self.input_word = 0
        self.finished = False
        self.passed = False
        self.exit_code = 0
        self.access_faults = 0

    def _byte_ptr(self, address: int):
        page = self.pages.get(address >> 12)
        if page is None:
            page = self.pages[address >> 12] = bytearray(4096)
        return page

    def load_bytes(self, address: int, data: bytes):
        for offset, value in enumerate(data):
            self._byte_ptr(address + offset)[(address + offset) & 0xFFF] = value

    def read(self, address: int, size: int):
        """Returns (cause_or_None, value)."""
        if size not in (1, 2, 4, 8) or address % size:
            return CAUSE_LOAD_MISALIGNED, 0
        region = _lookup(address)
        if region is None:
            self.access_faults += 1
            return CAUSE_LOAD_ACCESS, 0
        base, rsize, kind, _writable, _executable = region
        if address + size > base + rsize:
            self.access_faults += 1
            return CAUSE_LOAD_ACCESS, 0
        if address == FROMHOST:
            return None, self.input_word
        if kind == K_HARNESS:
            self.access_faults += 1
            return CAUSE_LOAD_ACCESS, 0
        if kind == K_CLINT:
            return None, 0
        value = 0
        for index in range(size):
            value |= self._byte_ptr(address + index)[
                (address + index) & 0xFFF] << (8 * index)
        return None, value

    def write(self, address: int, size: int, value: int):
        """Returns (cause_or_None, side_effect_tag)."""
        if size not in (1, 2, 4, 8) or address % size:
            return CAUSE_STORE_MISALIGNED, None
        region = _lookup(address)
        if region is None:
            self.access_faults += 1
            return CAUSE_STORE_ACCESS, None
        base, rsize, kind, writable, _executable = region
        if not writable:
            self.access_faults += 1
            return CAUSE_STORE_ACCESS, None
        if address + size > base + rsize:
            self.access_faults += 1
            return CAUSE_STORE_ACCESS, None
        if kind == K_HARNESS:
            self.access_faults += 1
            return CAUSE_STORE_ACCESS, None
        if address == FROMHOST:
            self.device_events.append(
                (address, value & ((1 << (8 * size)) - 1), True))
            self.input_word = value
            return None, "fromhost"
        self.device_events.append(
            (address, value & ((1 << (8 * size)) - 1), True))
        if address == TOHOST:
            if value != 0:
                self.finished = True
                self.passed = bool(value & 1)
                self.exit_code = u64(value)
            return None, "tohost"
        if kind == K_UART:
            if size == 1:
                self.uart.append(value & 0xFF)
            elif address == UART_BASE:
                for index in range(size):
                    self.uart.append((value >> (8 * index)) & 0xFF)
            return None, "uart"
        for index in range(size):
            self._byte_ptr(address + index)[(address + index) & 0xFFF] = \
                (value >> (8 * index)) & 0xFF
        return None, "ram"

    def read_word(self, address: int) -> int:
        cause, value = self.read(address, 8)
        if cause is not None:
            raise MachineError("expected-word read faulted at 0x%x" % address)
        return value


def _trunc_div(a, b):
    q = abs(a) // abs(b)
    return q if (a < 0) == (b < 0) else -q


def _trunc_rem(a, b):
    r = abs(a) % abs(b)
    return r if a >= 0 else -r


class Machine:
    """RV64IM_Zicsr M-mode interpreter over a laid-out step map.

    The step map maps absolute pc -> primitive step tuple.  The machine is
    the ONLY component that gives the declared steps architectural meaning;
    the emitter only prints them.
    """

    def __init__(self, steps: dict, entry_pc: int, regions: dict = None,
                 collect_events: bool = True):
        self.steps = steps
        self.pc = entry_pc
        self.entry_pc = entry_pc
        self.regs = [0] * 32
        self.csrs = {addr: 0 for addr in isa.CSR_WHITELIST}
        self.mem = Memory()
        self.events = [] if collect_events else None
        self.txns = []
        self.traps = []
        self.dynamic = {"boot": 0, "handler": 0, "body": 0}
        self.executed_pcs = []
        self.steps_taken = 0
        self.max_steps = 400000
        self._last_region = "boot"
        if regions:
            self.boot_end = regions["BOOT_END"]
            self.handler_base = regions["HANDLER_BASE"]
            self.handler_end = regions["HANDLER_END"]
            self.body_base = regions["PROGTEXT"]
        else:
            self.boot_end = 0x80000200
            self.handler_base = 0x80000200
            self.handler_end = 0x80000400
            self.body_base = 0x80002000

    # ------------------------------------------------------------- helpers
    def _region_of(self, pc: int) -> str:
        if pc < self.boot_end:
            return "boot"
        if self.handler_base <= pc < self.handler_end:
            return "handler"
        if pc >= self.body_base:
            return "body"
        raise MachineError("pc 0x%x is in no declared region" % pc)

    def _count(self, pc: int):
        try:
            region = self._region_of(pc)
        except MachineError:
            # A fetch fault at an unmapped pc retires against the region the
            # core was executing in when it fetched there.
            region = self._last_region
        self._last_region = region
        self.dynamic[region] += 1

    def _event(self, insn=None, **fields):
        if self.events is None:
            return
        self.events.append({
            "pc": u64(self.pc),
            "insn": insn,
            "reg_we": bool(fields.get("reg_we", False)),
            "rd": int(fields.get("rd", 0)),
            "value": u64(fields.get("value", 0)),
            "is_store": bool(fields.get("is_store", False)),
            "store_addr": u64(fields.get("store_addr", 0)),
            "store_data": u64(fields.get("store_data", 0)),
            "store_size": int(fields.get("store_size", 0)),
            "csr_we": bool(fields.get("csr_we", False)),
            "csr_addr": int(fields.get("csr_addr", 0)),
            "csr_value": u64(fields.get("csr_value", 0)),
            "trap": bool(fields.get("trap", False)),
            "cause": int(fields.get("cause", 0)),
            "tval": u64(fields.get("tval", 0)),
        })

    def _trap(self, cause: int, tval: int, insn=None):
        self.csrs[0x341] = u64(self.pc)   # mepc
        self.csrs[0x342] = cause          # mcause
        self.csrs[0x343] = u64(tval)      # mtval
        self.traps.append({"pc": u64(self.pc), "cause": cause,
                           "tval": u64(tval)})
        self._event(insn=insn, trap=True, cause=cause, tval=u64(tval))
        self.pc = self.csrs[0x305] & ~3   # mtvec, direct mode

    def _write_reg(self, rd, value):
        rd = reg(rd)
        if rd != 0:
            self.regs[rd] = u64(value)

    # -------------------------------------------------------------- memory
    def _log_txn(self, we, addr, size, wstrb, wdata, prebus=False):
        self.txns.append({"pc": u64(self.pc), "we": bool(we),
                          "addr": u64(addr), "size": size,
                          "wstrb": wstrb, "wdata": u64(wdata),
                          "fault": False, "prebus": bool(prebus)})

    def _load(self, word, rd, base_reg, offset, size, signed):
        address = u64(self.regs[reg(base_reg)] + int(offset))
        if address % size:
            # The LSU endpoint refuses a misaligned access before the memory
            # system sees it: no transaction, cause 4, no writeback.
            self._trap(CAUSE_LOAD_MISALIGNED, address, insn=word)
            return
        self._log_txn(False, address, size, 0, 0)
        cause, value = self.mem.read(address, size)
        if cause is not None:
            self.txns[-1]["fault"] = True
            self._trap(CAUSE_LOAD_ACCESS, address, insn=word)
            return
        if signed and size < 8:
            value = sext(value, 8 * size)
        self._write_reg(rd, value)
        self._event(insn=word, reg_we=reg(rd) != 0, rd=reg(rd),
                    value=self.regs[reg(rd)])

    def _store(self, word, rs2, base_reg, offset, size):
        address = u64(self.regs[reg(base_reg)] + int(offset))
        value = self.regs[reg(rs2)]
        window = u64(value << ((address & 7) * 8))
        mask = (((1 << size) - 1) << (address & 7)) & 0xFF
        if address % size:
            # Endpoint rule: misaligned never becomes a memory transaction.
            self._trap(CAUSE_STORE_MISALIGNED, address, insn=word)
            return
        self._log_txn(True, address, size, mask, window,
                      prebus=_store_prebus_refused(address, size))
        cause, _side = self.mem.write(address, size, value)
        if cause is not None:
            self.txns[-1]["fault"] = True
            self._trap(CAUSE_STORE_ACCESS, address, insn=word)
            return
        self._event(insn=word, is_store=True, store_addr=address,
                    store_data=window, store_size=size)

    # --------------------------------------------------------------- steps
    def step(self) -> bool:
        """Execute one instruction; returns False once the memory model says
        the run is finished (a non-zero TOHOST word was written)."""
        pc = u64(self.pc)
        if self.steps_taken >= self.max_steps:
            raise MachineStuck("machine exceeded %d steps at pc 0x%x"
                               % (self.max_steps, pc))
        step = self.steps.get(pc)
        if step is None:
            self.steps_taken += 1
            self._count(pc)
            self._fetch_refused(pc)
            return not self.mem.finished
        self.steps_taken += 1
        self._count(pc)
        self.executed_pcs.append(pc)
        next_pc = pc + 4
        traps_before = len(self.traps)
        op = step[0]
        word = None if op == "word" else isa.encode(step, pc)

        if op == "word":
            # Raw-word steps explicitly declare illegal instruction stimuli.
            raw = int(step[1]) & MASK32
            self._trap(CAUSE_ILLEGAL, raw, insn=raw)
            return not self.mem.finished
        if op == "ecall":
            self._trap(CAUSE_ECALL_M, 0, insn=word)
        elif op == "ebreak":
            self._trap(CAUSE_BREAKPOINT, 0, insn=word)
        elif op == "mret":
            self._event(insn=word)
            self.pc = u64(self.csrs[0x341])
            return not self.mem.finished
        elif op in isa.R_OPS or op in isa.R32_OPS or op in isa.M_OPS:
            _, rd, rs1, rs2 = step
            value = self._alu(op, self.regs[reg(rs1)], self.regs[reg(rs2)])
            self._write_reg(rd, value)
            self._event(insn=word, reg_we=reg(rd) != 0, rd=reg(rd), value=value)
        elif op in isa.I_OPS or op in isa.I32_OPS or op in isa.SHIFT_OPS:
            _, rd, rs1, imm = step
            value = self._alu_imm(op, self.regs[reg(rs1)], int(imm))
            self._write_reg(rd, value)
            self._event(insn=word, reg_we=reg(rd) != 0, rd=reg(rd), value=value)
        elif op == "lui":
            _, rd, imm20 = step
            value = sext((int(imm20) & 0xFFFFF) << 12, 32)
            self._write_reg(rd, value)
            self._event(insn=word, reg_we=reg(rd) != 0, rd=reg(rd), value=value)
        elif op == "auipc":
            _, rd, imm20 = step
            value = u64(pc + sext((int(imm20) & 0xFFFFF) << 12, 32))
            self._write_reg(rd, value)
            self._event(insn=word, reg_we=reg(rd) != 0, rd=reg(rd), value=value)
        elif op in isa.LOAD_OPS:
            _, rd, rs1, offset = step
            size = {"lb": 1, "lh": 2, "lw": 4, "ld": 8,
                    "lbu": 1, "lhu": 2, "lwu": 4}[op]
            self._load(word, rd, rs1, offset, size,
                       op in ("lb", "lh", "lw"))
        elif op in isa.STORE_OPS:
            _, rs2, rs1, offset = step
            size = {"sb": 1, "sh": 2, "sw": 4, "sd": 8}[op]
            self._store(word, rs2, rs1, offset, size)
        elif op in isa.BRANCH_OPS:
            _, rs1, rs2, target = step
            taken = self._branch(op, self.regs[reg(rs1)], self.regs[reg(rs2)])
            self._event(insn=word)
            if taken:
                next_pc = int(target)
        elif op == "jal":
            _, rd, target = step
            self._write_reg(rd, pc + 4)
            self._event(insn=word, reg_we=reg(rd) != 0, rd=reg(rd),
                        value=pc + 4)
            next_pc = int(target)
        elif op == "jalr":
            _, rd, rs1, imm = step
            target = u64(self.regs[reg(rs1)] + int(imm)) & ~1
            if target % 4:
                raise MachineError("jalr target 0x%x is not 4-byte aligned; "
                                   "the corpus never generates 2-mod-4 "
                                   "fetches" % target)
            self._write_reg(rd, pc + 4)
            self._event(insn=word, reg_we=reg(rd) != 0, rd=reg(rd),
                        value=pc + 4)
            next_pc = target
        elif op in isa.CSR_OPS:
            _, rd, csr, src = step
            _f3, is_imm = isa.CSR_OPS[op]
            if is_imm:
                operand = int(src) & 0x1F
                write = op == "csrrwi" or operand != 0
            else:
                operand = self.regs[reg(src)]
                write = reg(src) != 0 or op == "csrrw"
            old = self.csrs.get(int(csr))
            if old is None:
                self._trap(CAUSE_ILLEGAL, word, insn=word)
            else:
                if op in ("csrrs", "csrrsi"):
                    new = u64(old | operand)
                elif op in ("csrrc", "csrrci"):
                    new = u64(old & ~u64(operand))
                else:
                    new = u64(operand)
                if write:
                    self.csrs[int(csr)] = new
                self._write_reg(rd, old)
                self._event(insn=word, reg_we=reg(rd) != 0, rd=reg(rd),
                            value=old, csr_we=write,
                            csr_addr=int(csr) if write else 0,
                            csr_value=self.csrs[int(csr)] if write else 0)
        else:
            raise MachineError("no semantics for step %r" % (step,))

        if len(self.traps) == traps_before:
            self.pc = u64(next_pc)
        return not self.mem.finished

    def _fetch_refused(self, pc: int):
        """An unmapped fetch is an honest instruction access fault with
        mtval = the faulting pc (rtl/core/backend/mosaic_core.sv: sys_trap_tval_q <=
        rob_head_pc); a mapped fetch with no declared step is a declaration
        bug and refuses the record."""
        region = _lookup(pc)
        if region is None or not region[4]:
            self._trap(CAUSE_INSN_ACCESS, pc, insn=None)
            return
        raise MachineError("mapped pc 0x%x has no declared step; the corpus "
                           "never fetches undeclared words" % pc)

    # ------------------------------------------------------------ semantics
    def _alu(self, op, a, b):
        a, b = u64(a), u64(b)
        sa = a - (1 << 64) if a >> 63 else a
        sb = b - (1 << 64) if b >> 63 else b
        if op == "add":
            return u64(a + b)
        if op == "sub":
            return u64(a - b)
        if op == "sll":
            return u64(a << (b & 63))
        if op == "slt":
            return 1 if sa < sb else 0
        if op == "sltu":
            return 1 if a < b else 0
        if op == "xor":
            return a ^ b
        if op == "srl":
            return a >> (b & 63)
        if op == "sra":
            return u64(sa >> (b & 63))
        if op == "or":
            return a | b
        if op == "and":
            return a & b
        if op == "addw":
            return u64(sext(a + b, 32))
        if op == "subw":
            return u64(sext(a - b, 32))
        if op == "sllw":
            return u64(sext(a << (b & 31), 32))
        if op == "srlw":
            return u64(sext((a & MASK32) >> (b & 31), 32))
        if op == "sraw":
            return u64(sext(sext(a & MASK32, 32) >> (b & 31), 32))
        if op == "mul":
            return u64(a * b)
        if op == "mulh":
            return u64((sa * sb) >> 64)
        if op == "mulhsu":
            return u64((sa * b) >> 64)
        if op == "mulhu":
            return u64((a * b) >> 64)
        if op == "div":
            if b == 0:
                return MASK64
            if sa == -(1 << 63) and sb == -1:
                return u64(-(1 << 63))
            return u64(_trunc_div(sa, sb))
        if op == "divu":
            if b == 0:
                return MASK64
            return a // b
        if op == "rem":
            if b == 0:
                return a
            if sa == -(1 << 63) and sb == -1:
                return 0
            return u64(_trunc_rem(sa, sb))
        if op == "remu":
            if b == 0:
                return a
            return a % b
        if op == "mulw":
            product = sext(a & MASK32, 32) * sext(b & MASK32, 32)
            return u64(sext(product & MASK32, 32))
        if op == "divw":
            wa, wb = sext(a & MASK32, 32), sext(b & MASK32, 32)
            if wb == 0:
                return MASK64
            if wa == -(1 << 31) and wb == -1:
                return u64(sext(-(1 << 31), 32))
            return u64(sext(_trunc_div(wa, wb) & MASK32, 32))
        if op == "divuw":
            wa, wb = a & MASK32, b & MASK32
            if wb == 0:
                return MASK64
            return u64(sext((wa // wb) & MASK32, 32))
        if op == "remw":
            wa, wb = sext(a & MASK32, 32), sext(b & MASK32, 32)
            if wb == 0:
                return u64(sext(a & MASK32, 32))
            if wa == -(1 << 31) and wb == -1:
                return 0
            return u64(sext(_trunc_rem(wa, wb) & MASK32, 32))
        if op == "remuw":
            wa, wb = a & MASK32, b & MASK32
            if wb == 0:
                return u64(sext(a & MASK32, 32))
            return u64(sext((wa % wb) & MASK32, 32))
        raise MachineError("no ALU semantics for %r" % op)

    def _alu_imm(self, op, a, imm):
        a = u64(a)
        sa = a - (1 << 64) if a >> 63 else a
        if op == "addi":
            return u64(a + sext(int(imm), 12))
        if op == "addiw":
            return u64(sext(a + sext(int(imm), 12), 32))
        if op == "slti":
            return 1 if sa < sext(int(imm), 12) else 0
        if op == "sltiu":
            return 1 if a < u64(sext(int(imm), 12)) else 0
        if op == "xori":
            return a ^ u64(sext(int(imm), 12))
        if op == "ori":
            return a | u64(sext(int(imm), 12))
        if op == "andi":
            return a & u64(sext(int(imm), 12))
        if op == "slli":
            return u64(a << (int(imm) & 63))
        if op == "srli":
            return a >> (int(imm) & 63)
        if op == "srai":
            return u64(sa >> (int(imm) & 63))
        raise MachineError("no ALU-imm semantics for %r" % op)

    @staticmethod
    def _branch(op, a, b):
        a, b = u64(a), u64(b)
        sa = a - (1 << 64) if a >> 63 else a
        sb = b - (1 << 64) if b >> 63 else b
        if op == "beq":
            return a == b
        if op == "bne":
            return a != b
        if op == "blt":
            return sa < sb
        if op == "bge":
            return sa >= sb
        if op == "bltu":
            return a < b
        if op == "bgeu":
            return a >= b
        raise MachineError("no branch semantics for %r" % op)

    # --------------------------------------------------------------- entry
    def run(self, max_steps: int = None):
        if max_steps:
            self.max_steps = max_steps
        while self.step():
            pass
        return self
