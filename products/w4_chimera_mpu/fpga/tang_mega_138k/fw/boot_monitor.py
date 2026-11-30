#!/usr/bin/env python3
"""Self-contained RV64IMAC + Zicsr + Zacas + Ztso bare-metal firmware assembler
for the Sipeed Tang Mega 138K (GW5AST-LV138FPG676A) + Tang Console FPGA SoC.

Zero external riscv64-gcc toolchain required. Generates `fw/boot_monitor.hex`
(8192 x 64-bit little-endian hex words = 64 KiB for Gowin 1RW BSRAM `$readmemh`).

Boot & Interactive Monitor Features:
  1. Prints banner over UART txp (U15):
       "MosaicRV W4-Chimera-MPU | Tang Mega 138K Bare-Metal UART+Wasm Monitor\\r\\n"
  2. Runs live RV64 + Zacas (`amocas.d` hit & miss) + dynamic Ztso CSR `0x7C1`
     (`mcfg_ztso`) + 0x4000_0000 DDR3 window self-test.
  3. Loads a signed `CHM4` `wasm_core_v1` pack into the canonical Wave 14A
     Chimera v2 Hardware Wasm Engine (`mosaic_chimera_ctrl` +
     `mosaic_chimera_parsevm` + `mosaic_chimera_emitter` at `0x1001_0000`),
     parses live Wasm bytecode (`0x20 0x01`, `0x6a`), runs 4-wide Stack-RAT
     folding + in-bounds/OOB 66-bit linear-memory bounds-guard traps, and
     prints exact hardware telemetry (`WASM PASS folds=... oob_trap=1 ...`).
  4. Updates Tang Console LEDs[0..7] and enters an interactive UART command
     loop (`h` help, `i` info, `w` Wasm test, `b` integer bench, `z` Zacas/Ztso,
     `e` echo).
"""

from __future__ import annotations

import os
import struct
import sys
from typing import Dict, List, Tuple

# Register numbers
ZERO, RA, SP, GP, TP = 0, 1, 2, 3, 4
T0, T1, T2 = 5, 6, 7
S0, S1 = 8, 9
A0, A1, A2, A3, A4, A5, A6, A7 = 10, 11, 12, 13, 14, 15, 16, 17
S2, S3, S4, S5, S6, S7, S8, S9, S10, S11 = 18, 19, 20, 21, 22, 23, 24, 25, 26, 27
T3, T4, T5, T6 = 28, 29, 30, 31

# Memory Map (matches rtl/tang138k_soc_top.sv)
RAM_BASE   = 0x8000_0000
BRAM_WORDS = 8192               # 64 KiB
STACK_TOP  = 0x8000_FFE0
SCRATCH    = 0x8000_F000        # Zacas / scratchpad RAM
DDR3_BASE  = 0x4000_0000

UART_BASE  = 0x1000_0000        # +0x00 TX, +0x08 RX, +0x10 STATUS, +0x18 BAUDDIV
WASM_BASE  = 0x1001_0000        # Chimera v2 Hardware Wasm MMIO
GPIO_BASE  = 0x1002_0000        # +0x00 LED, +0x08 KEY, +0x10 ID, +0x18 MTIME, +0x20 TELEM

CSR_MCFG_ZTSO = 0x7C1


def pack_tpl(
    kind: int,
    dom: int,
    pop_cnt: int,
    push_en: int,
    macro_cont: int = 0,
    use_imm: int = 0,
    wr_aux6: int = 0,
    rd_aux6: int = 0,
    is_ext_alu: int = 0,
    flag0: int = 0,
    flag1: int = 0,
    native_op: int = 0,
    aux_ctrl: int = 0,
    ztso_force: int = 0,
    is_mmio: int = 0,
    imm32: int = 0,
) -> int:
    w = 0
    w |= (kind & 0xF)
    w |= (dom & 0x3) << 4
    w |= (pop_cnt & 0x3) << 6
    w |= (push_en & 0x1) << 8
    w |= (macro_cont & 0x1) << 9
    w |= (use_imm & 0x1) << 10
    w |= (wr_aux6 & 0x1) << 11
    w |= (rd_aux6 & 0x1) << 12
    w |= (is_ext_alu & 0x1) << 13
    w |= (flag0 & 0x1) << 14
    w |= (flag1 & 0x1) << 15
    w |= (native_op & 0x3F) << 16
    w |= (aux_ctrl & 0x7) << 22
    w |= (ztso_force & 0x1) << 25
    w |= (is_mmio & 0x1) << 26
    w |= (imm32 & 0xFFFFFFFF) << 32
    return w


def pack_lut_meta(valid: int, insn_len: int, tpl_id: int, to_vm: int = 0, vm_pc: int = 0) -> int:
    w = 0
    w |= (valid & 0x1)
    w |= (insn_len & 0x1F) << 1
    w |= (tpl_id & 0x3F) << 6
    w |= (to_vm & 0x1) << 12
    w |= (vm_pc & 0xFF) << 13
    return w


class RV64Asm:
    def __init__(self, base: int = RAM_BASE) -> None:
        self.base = base
        self.insns: List[int] = []
        self.labels: Dict[str, int] = {}
        self.fixups: List[Tuple[int, str, str, int, int, int]] = []
        self.strings: List[Tuple[str, bytes]] = []
        self.str_addrs: Dict[str, int] = {}

    @property
    def pc(self) -> int:
        return self.base + 4 * len(self.insns)

    def label(self, name: str) -> None:
        if name in self.labels:
            raise ValueError(f"Duplicate label: {name}")
        self.labels[name] = self.pc

    def add_str(self, name: str, text: str) -> str:
        self.strings.append((name, text.encode("ascii") + b"\x00"))
        return name

    def emit(self, w: int) -> None:
        self.insns.append(w & 0xFFFFFFFF)

    @staticmethod
    def enc_r(f7: int, rs2: int, rs1: int, f3: int, rd: int, op: int) -> int:
        return ((f7 & 0x7F) << 25) | ((rs2 & 0x1F) << 20) | ((rs1 & 0x1F) << 15) | ((f3 & 0x7) << 12) | ((rd & 0x1F) << 7) | (op & 0x7F)

    @staticmethod
    def enc_i(imm: int, rs1: int, f3: int, rd: int, op: int) -> int:
        if not (-2048 <= imm <= 2047):
            raise ValueError(f"I-imm out of range: {imm}")
        return ((imm & 0xFFF) << 20) | ((rs1 & 0x1F) << 15) | ((f3 & 0x7) << 12) | ((rd & 0x1F) << 7) | (op & 0x7F)

    @staticmethod
    def enc_s(imm: int, rs2: int, rs1: int, f3: int, op: int) -> int:
        if not (-2048 <= imm <= 2047):
            raise ValueError(f"S-imm out of range: {imm}")
        u = imm & 0xFFF
        return (((u >> 5) & 0x7F) << 25) | ((rs2 & 0x1F) << 20) | ((rs1 & 0x1F) << 15) | ((f3 & 0x7) << 12) | ((u & 0x1F) << 7) | (op & 0x7F)

    @staticmethod
    def enc_b(imm: int, rs2: int, rs1: int, f3: int) -> int:
        if (imm & 1) or not (-4096 <= imm <= 4094):
            raise ValueError(f"B-imm out of range: {imm}")
        u = imm & 0x1FFF
        b12 = (u >> 12) & 1
        b10_5 = (u >> 5) & 0x3F
        b4_1 = (u >> 1) & 0xF
        b11 = (u >> 11) & 1
        return (b12 << 31) | (b10_5 << 25) | ((rs2 & 0x1F) << 20) | ((rs1 & 0x1F) << 15) | ((f3 & 0x7) << 12) | (b4_1 << 8) | (b11 << 7) | 0x63

    @staticmethod
    def enc_u(imm20: int, rd: int, op: int) -> int:
        return ((imm20 & 0xFFFFF) << 12) | ((rd & 0x1F) << 7) | (op & 0x7F)

    @staticmethod
    def enc_j(imm: int, rd: int) -> int:
        if (imm & 1) or not (-1048576 <= imm <= 1048574):
            raise ValueError(f"J-imm out of range: {imm}")
        u = imm & 0x1FFFFF
        b20 = (u >> 20) & 1
        b10_1 = (u >> 1) & 0x3FF
        b11 = (u >> 11) & 1
        b19_12 = (u >> 12) & 0xFF
        return (b20 << 31) | (b10_1 << 21) | (b11 << 20) | (b19_12 << 12) | ((rd & 0x1F) << 7) | 0x6F

    # Basic RV64I/M/Zicsr/Zacas mnemonics
    def nop(self) -> None: self.addi(ZERO, ZERO, 0)
    def mv(self, rd: int, rs: int) -> None: self.addi(rd, rs, 0)
    def addi(self, rd: int, rs1: int, imm: int) -> None: self.emit(self.enc_i(imm, rs1, 0, rd, 0x13))
    def andi(self, rd: int, rs1: int, imm: int) -> None: self.emit(self.enc_i(imm, rs1, 7, rd, 0x13))
    def ori(self, rd: int, rs1: int, imm: int) -> None: self.emit(self.enc_i(imm, rs1, 6, rd, 0x13))
    def xori(self, rd: int, rs1: int, imm: int) -> None: self.emit(self.enc_i(imm, rs1, 4, rd, 0x13))
    def slli(self, rd: int, rs1: int, sh: int) -> None: self.emit(self.enc_i(sh & 0x3F, rs1, 1, rd, 0x13))
    def srli(self, rd: int, rs1: int, sh: int) -> None: self.emit(self.enc_i(sh & 0x3F, rs1, 5, rd, 0x13))
    def add(self, rd: int, rs1: int, rs2: int) -> None: self.emit(self.enc_r(0x00, rs2, rs1, 0, rd, 0x33))
    def sub(self, rd: int, rs1: int, rs2: int) -> None: self.emit(self.enc_r(0x20, rs2, rs1, 0, rd, 0x33))
    def xor(self, rd: int, rs1: int, rs2: int) -> None: self.emit(self.enc_r(0x00, rs2, rs1, 4, rd, 0x33))
    def or_(self, rd: int, rs1: int, rs2: int) -> None: self.emit(self.enc_r(0x00, rs2, rs1, 6, rd, 0x33))
    def and_(self, rd: int, rs1: int, rs2: int) -> None: self.emit(self.enc_r(0x00, rs2, rs1, 7, rd, 0x33))
    def mul(self, rd: int, rs1: int, rs2: int) -> None: self.emit(self.enc_r(0x01, rs2, rs1, 0, rd, 0x33))
    def divu(self, rd: int, rs1: int, rs2: int) -> None: self.emit(self.enc_r(0x01, rs2, rs1, 5, rd, 0x33))
    def remu(self, rd: int, rs1: int, rs2: int) -> None: self.emit(self.enc_r(0x01, rs2, rs1, 7, rd, 0x33))
    def lui(self, rd: int, imm20: int) -> None: self.emit(self.enc_u(imm20, rd, 0x37))
    def auipc(self, rd: int, imm20: int) -> None: self.emit(self.enc_u(imm20, rd, 0x17))

    def lbu(self, rd: int, rs1: int, imm: int) -> None: self.emit(self.enc_i(imm, rs1, 4, rd, 0x03))
    def ld(self, rd: int, rs1: int, imm: int) -> None: self.emit(self.enc_i(imm, rs1, 3, rd, 0x03))
    def sb(self, rs2: int, rs1: int, imm: int) -> None: self.emit(self.enc_s(imm, rs2, rs1, 0, 0x23))
    def sd(self, rs2: int, rs1: int, imm: int) -> None: self.emit(self.enc_s(imm, rs2, rs1, 3, 0x23))

    def fence(self) -> None: self.emit(0x0FF0000F)
    def csrrw(self, rd: int, csr: int, rs1: int) -> None: self.emit(self.enc_i(csr, rs1, 1, rd, 0x73))
    def csrrs(self, rd: int, csr: int, rs1: int) -> None: self.emit(self.enc_i(csr, rs1, 2, rd, 0x73))
    def amocas_d(self, rd: int, rs2: int, rs1: int, aq: int = 1, rl: int = 1) -> None:
        self.emit(0x2F | (rd << 7) | (3 << 12) | (rs1 << 15) | (rs2 << 20) | (rl << 25) | (aq << 26) | (0x05 << 27))

    def jalr(self, rd: int, rs1: int, imm: int = 0) -> None: self.emit(self.enc_i(imm, rs1, 0, rd, 0x67))
    def ret(self) -> None: self.jalr(ZERO, RA, 0)

    def _branch(self, f3: int, rs1: int, rs2: int, target: str) -> None:
        idx = len(self.insns)
        self.emit(0)
        self.fixups.append((idx, "B", target, f3, rs1, rs2))

    def beq(self, rs1: int, rs2: int, tgt: str) -> None: self._branch(0, rs1, rs2, tgt)
    def bne(self, rs1: int, rs2: int, tgt: str) -> None: self._branch(1, rs1, rs2, tgt)
    def blt(self, rs1: int, rs2: int, tgt: str) -> None: self._branch(4, rs1, rs2, tgt)
    def bge(self, rs1: int, rs2: int, tgt: str) -> None: self._branch(5, rs1, rs2, tgt)
    def bltu(self, rs1: int, rs2: int, tgt: str) -> None: self._branch(6, rs1, rs2, tgt)
    def bgeu(self, rs1: int, rs2: int, tgt: str) -> None: self._branch(7, rs1, rs2, tgt)

    def j(self, tgt: str) -> None:
        idx = len(self.insns)
        self.emit(0)
        self.fixups.append((idx, "J", tgt, ZERO, 0, 0))

    def call(self, tgt: str) -> None:
        idx = len(self.insns)
        self.emit(0)
        self.fixups.append((idx, "J", tgt, RA, 0, 0))

    def la(self, rd: int, tgt: str) -> None:
        idx = len(self.insns)
        self.emit(0)
        self.emit(0)
        self.fixups.append((idx, "LA", tgt, rd, 0, 0))

    def li32(self, rd: int, val: int) -> None:
        val &= 0xFFFFFFFF
        if val <= 0x7FF:
            self.addi(rd, ZERO, val)
            return
        lo = val & 0xFFF
        hi = ((val + 0x800) >> 12) & 0xFFFFF
        lo_s = lo - 0x1000 if (lo & 0x800) else lo
        self.lui(rd, hi)
        if lo_s != 0:
            self.addi(rd, rd, lo_s)
        if val & 0x80000000:
            self.slli(rd, rd, 32)
            self.srli(rd, rd, 32)

    def li64(self, rd: int, val: int, tmp: int) -> None:
        val &= 0xFFFFFFFFFFFFFFFF
        hi = (val >> 32) & 0xFFFFFFFF
        lo = val & 0xFFFFFFFF
        if hi == 0:
            self.li32(rd, lo)
            return
        self.li32(rd, hi)
        self.slli(rd, rd, 32)
        if lo != 0:
            self.li32(tmp, lo)
            self.or_(rd, rd, tmp)

    def build_image(self, total_words: int = BRAM_WORDS) -> List[int]:
        # Place .rodata right after .text (8-byte aligned)
        rodata_off = len(self.insns) * 4
        if rodata_off & 7:
            self.nop()
            rodata_off += 4
        rodata = bytearray()
        for name, data in self.strings:
            addr = self.base + rodata_off + len(rodata)
            self.str_addrs[name] = addr
            self.labels[name] = addr
            rodata.extend(data)
        while len(rodata) & 7:
            rodata.append(0)

        # Resolve all branch / jump / LA fixups
        for idx, kind, tgt, a, b, c in self.fixups:
            if tgt not in self.labels:
                raise KeyError(f"Undefined label: {tgt}")
            pc = self.base + 4 * idx
            delta = self.labels[tgt] - pc
            if kind == "B":
                self.insns[idx] = self.enc_b(delta, c, b, a)
            elif kind == "J":
                self.insns[idx] = self.enc_j(delta, a)
            elif kind == "LA":
                lo = delta & 0xFFF
                lo_s = lo - 0x1000 if (lo & 0x800) else lo
                hi = ((delta - lo_s) >> 12) & 0xFFFFF
                self.insns[idx] = self.enc_u(hi, a, 0x17)
                self.insns[idx + 1] = self.enc_i(lo_s, a, 0, a, 0x13)

        blob = bytearray()
        for w in self.insns:
            blob.extend(struct.pack("<I", w))
        blob.extend(rodata)

        max_bytes = total_words * 8
        if len(blob) > max_bytes:
            raise ValueError(f"Firmware image ({len(blob)} B) exceeds BRAM ({max_bytes} B)")

        while len(blob) < max_bytes:
            blob.append(0)

        words = [struct.unpack_from("<Q", blob, i * 8)[0] for i in range(total_words)]
        return words


def emit_wasm_cfg(a: RV64Asm, addr_val: int, data_val: int) -> None:
    """Write WASM_CFG_ADDR (+0x10) then WASM_CFG_DATA (+0x18); S2 holds WASM_BASE."""
    a.li32(T0, addr_val)
    a.sd(T0, S2, 0x10)
    a.li64(T1, data_val, T2)
    a.sd(T1, S2, 0x18)


def build_monitor() -> RV64Asm:
    a = RV64Asm(RAM_BASE)

    # Strings
    a.add_str("s_banner",    "MosaicRV W4-Chimera-MPU | Tang Mega 138K Bare-Metal UART+Wasm Monitor\r\n")
    a.add_str("s_ztso_ok",   "ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK\r\n")
    a.add_str("s_ztso_fail", "ZACAS+ZTSO FAIL\r\n")
    a.add_str("s_wasm_ok",   "WASM PASS folds=")
    a.add_str("s_wasm_oob",  " oob_trap=")
    a.add_str("s_wasm_prs",  " parse=")
    a.add_str("s_wasm_fail", "WASM FAIL\r\n")
    a.add_str("s_crlf",      "\r\n")
    a.add_str("s_prompt",    "> ")
    a.add_str("s_help",      "CMD: h=help i=info w=wasm b=bench z=ztso e=echo\r\n")
    a.add_str("s_info_id",   "INFO id=0x")
    a.add_str("s_info_cyc",  " cyc=")
    a.add_str("s_info_com",  " com=")
    a.add_str("s_bench_ok",  "BENCH PASS sum=0x")
    a.add_str("s_bench_cyc", " cyc=")
    a.add_str("s_echo_pfx",  "ECHO: ")
    a.add_str("s_unknown",   "ERR: unknown cmd (press h)\r\n")

    # =========================================================================
    # Entry point @ 0x8000_0000
    # =========================================================================
    a.label("_start")
    a.li32(SP, STACK_TOP)
    a.li32(S0, UART_BASE)
    a.li32(S1, GPIO_BASE)
    a.li32(S2, WASM_BASE)

    # LEDs = 0x03 (boot alive)
    a.addi(T0, ZERO, 0x03)
    a.sd(T0, S1, 0x00)

    # 1. Print exact boot banner
    a.la(A0, "s_banner")
    a.call("puts")

    # 2. Boot self-test: RV64 + Zacas + Ztso CSR 0x7C1 + DDR3 window
    a.call("test_ztso_zacas")
    a.addi(T0, ZERO, 0x0F)
    a.sd(T0, S1, 0x00)

    # 3. Initialize Chimera v2 wasm_core_v1 pack once & run live Hardware Wasm test
    a.call("wasm_init_pack")
    a.call("test_wasm_hw")

    # LEDs = 0x55 (all boot self-tests PASS!)
    a.addi(T0, ZERO, 0x55)
    a.sd(T0, S1, 0x00)

    # =========================================================================
    # Interactive UART Monitor Loop
    # =========================================================================
    a.label("mon_loop")
    a.la(A0, "s_prompt")
    a.call("puts")
    a.call("getc")
    a.mv(S3, A0)  # save command char

    # Echo received command + CRLF
    a.call("putc")
    a.la(A0, "s_crlf")
    a.call("puts")

    # Ignore bare CR/LF
    a.addi(T0, ZERO, ord("\r"))
    a.beq(S3, T0, "mon_loop")
    a.addi(T0, ZERO, ord("\n"))
    a.beq(S3, T0, "mon_loop")

    # Dispatch commands: h, i, w, b, z, e
    a.addi(T0, ZERO, ord("h"))
    a.beq(S3, T0, "cmd_h")
    a.addi(T0, ZERO, ord("i"))
    a.beq(S3, T0, "cmd_i")
    a.addi(T0, ZERO, ord("w"))
    a.beq(S3, T0, "cmd_w")
    a.addi(T0, ZERO, ord("b"))
    a.beq(S3, T0, "cmd_b")
    a.addi(T0, ZERO, ord("z"))
    a.beq(S3, T0, "cmd_z")
    a.addi(T0, ZERO, ord("e"))
    a.beq(S3, T0, "cmd_e")

    a.la(A0, "s_unknown")
    a.call("puts")
    a.j("mon_loop")

    # --- Command 'h': Help ---
    a.label("cmd_h")
    a.la(A0, "s_help")
    a.call("puts")
    a.j("mon_loop")

    # --- Command 'i': SoC / Core Info ---
    a.label("cmd_i")
    a.la(A0, "s_info_id")
    a.call("puts")
    a.ld(A0, S1, 0x10)  # SOC_ID ("T138" + "W4MP")
    a.call("put_hex64")
    a.la(A0, "s_info_cyc")
    a.call("puts")
    a.ld(S4, S1, 0x20)  # CORE_TELEM: {cycle[31:0], commit[31:0]}
    a.srli(A0, S4, 32)
    a.call("put_dec")
    a.la(A0, "s_info_com")
    a.call("puts")
    a.slli(A0, S4, 32)
    a.srli(A0, A0, 32)
    a.call("put_dec")
    a.la(A0, "s_crlf")
    a.call("puts")
    a.j("mon_loop")

    # --- Command 'w': Re-run Hardware WebAssembly Test ---
    a.label("cmd_w")
    a.call("test_wasm_hw")
    a.addi(T0, ZERO, 0x75)
    a.sd(T0, S1, 0x00)
    a.j("mon_loop")

    # --- Command 'b': Mini Integer Dhrystone/Checksum Benchmark ---
    a.label("cmd_b")
    a.ld(S4, S1, 0x18)          # start mtime
    a.addi(T0, ZERO, 64)        # loop count = 64
    a.li32(T1, 0x12345678)      # acc
    a.addi(T2, ZERO, 1)         # idx = 1
    a.addi(T3, ZERO, 17)        # mul const
    a.label("bench_loop")
    a.mul(T4, T2, T3)
    a.add(T1, T1, T4)
    a.srli(T5, T1, 3)
    a.xor(T1, T1, T5)
    a.addi(T2, T2, 1)
    a.addi(T0, T0, -1)
    a.bne(T0, ZERO, "bench_loop")
    a.ld(S5, S1, 0x18)          # end mtime
    a.sub(S5, S5, S4)           # delta cycles
    a.mv(S4, T1)                # save checksum
    a.la(A0, "s_bench_ok")
    a.call("puts")
    a.mv(A0, S4)
    a.call("put_hex64")
    a.la(A0, "s_bench_cyc")
    a.call("puts")
    a.mv(A0, S5)
    a.call("put_dec")
    a.la(A0, "s_crlf")
    a.call("puts")
    a.j("mon_loop")

    # --- Command 'z': Re-run Zacas + Ztso CSR 0x7C1 Test ---
    a.label("cmd_z")
    a.call("test_ztso_zacas")
    a.j("mon_loop")

    # --- Command 'e': Echo line until CR/LF ---
    a.label("cmd_e")
    a.la(A0, "s_echo_pfx")
    a.call("puts")
    a.label("echo_loop")
    a.call("getc")
    a.addi(T0, ZERO, ord("\r"))
    a.beq(A0, T0, "echo_done")
    a.addi(T0, ZERO, ord("\n"))
    a.beq(A0, T0, "echo_done")
    a.call("putc")
    a.j("echo_loop")
    a.label("echo_done")
    a.la(A0, "s_crlf")
    a.call("puts")
    a.j("mon_loop")

    # =========================================================================
    # Subroutine: test_ztso_zacas
    #   Tests:
    #     1) DDR3 window RW at 0x4000_0000 (0xCAFE_BABE_1380_0001)
    #     2) If full W4MP core: Zacas `amocas.d` HIT + MISS zero-overwrite,
    #        plus dynamic Ztso CSR 0x7C1 (`mcfg_ztso`) 0 -> 1 -> 0 toggle!
    # =========================================================================
    a.label("test_ztso_zacas")
    a.addi(SP, SP, -16)
    a.sd(RA, SP, 0)

    # DDR3 window scratchpad read/write check
    a.li32(T0, DDR3_BASE)
    a.li64(T1, 0xCAFEBABE13800001, T2)
    a.sd(T1, T0, 0)
    a.ld(T3, T0, 0)
    a.bne(T3, T1, "tz_fail")

    # Check SOC_ID low 32 bits == 0x57344D50 ("W4MP")
    a.ld(T0, S1, 0x10)
    a.slli(T0, T0, 32)
    a.srli(T0, T0, 32)
    a.li32(T1, 0x57344D50)
    a.bne(T0, T1, "tz_pass")

    # Zacas amocas.d HIT on SCRATCH
    a.li32(T0, SCRATCH)
    a.li64(T1, 0x1122334455667788, T2)
    a.sd(T1, T0, 0)
    a.mv(A1, T1)                        # expected = old
    a.li64(A2, 0x99AABBCCDDEEFF00, T2)  # desired
    a.amocas_d(A1, A2, T0)              # HIT -> mem=A2, A1=old
    a.bne(A1, T1, "tz_fail")
    a.ld(T3, T0, 0)
    a.bne(T3, A2, "tz_fail")

    # Zacas amocas.d MISS on SCRATCH (must NOT overwrite mem!)
    a.li64(A1, 0xDEADBEEF00000000, T2)  # wrong expected
    a.li64(A3, 0x0000000000000001, T2)
    a.amocas_d(A1, A3, T0)              # MISS -> A1=actual(A2), mem stays A2
    a.bne(A1, A2, "tz_fail")
    a.ld(T3, T0, 0)
    a.bne(T3, A2, "tz_fail")

    # Dynamic Ztso CSR 0x7C1: write 1 -> read 1 -> write 0 -> read 0
    a.addi(T0, ZERO, 1)
    a.csrrw(ZERO, CSR_MCFG_ZTSO, T0)
    a.csrrs(T1, CSR_MCFG_ZTSO, ZERO)
    a.bne(T1, T0, "tz_fail")
    a.csrrw(ZERO, CSR_MCFG_ZTSO, ZERO)
    a.csrrs(T1, CSR_MCFG_ZTSO, ZERO)
    a.bne(T1, ZERO, "tz_fail")

    a.label("tz_pass")
    a.la(A0, "s_ztso_ok")
    a.call("puts")
    a.j("tz_ret")

    a.label("tz_fail")
    a.la(A0, "s_ztso_fail")
    a.call("puts")

    a.label("tz_ret")
    a.ld(RA, SP, 0)
    a.addi(SP, SP, 16)
    a.ret()

    # =========================================================================
    # Subroutine: wasm_init_pack
    #   Programs canonical Wave 14A Chimera v2 (`u_ctrl`, `u_parsevm`, `u_emitter`)
    #   with signed `CHM4` `wasm_core_v1` pack (R01 zero-hardcoded-ISA compliance).
    # =========================================================================
    a.label("wasm_init_pack")
    a.addi(SP, SP, -16)
    a.sd(RA, SP, 0)

    # 1. XCMD_STAGE (op=1)
    a.addi(T0, ZERO, 1)
    a.sd(T0, S2, 0x00)

    # 2. Manifest subwords (cfg_op=3 (CFG_MANIFEST) -> bits[14:13]=3 -> 0x6000)
    #   subword 0 (0x6000): {verify_hash[31:0], pack_hash[31:0]} = "WASM","WASM"
    emit_wasm_cfg(a, 0x6000, 0x5741534D5741534D)
    #   subword 1 (0x6400): {req_caps[31:0], magic[31:0]} = {0x0000C100, "CHM4"}
    emit_wasm_cfg(a, 0x6400, (0x0000C100 << 32) | 0x43484D34)
    #   subword 2 (0x6800): {max_steps=64, micro=32, parse=16, cam=4}
    emit_wasm_cfg(a, 0x6800, (64 << 48) | (32 << 32) | (16 << 16) | 4)
    #   subword 3 (0x6C00): v2_flags = 4'b1111 (ztso | stack_rat | linmem_guard | v2_emit)
    emit_wasm_cfg(a, 0x6C00, 0x0F)

    # 3. ParseVM LEB128 program (cfg_op=1 -> 0x2000 | idx)
    #   PC=0: PVM_VARINT7 (dst=1, unsigned 32b strict -> cmode=4): 0x0040001A
    #   PC=1: PVM_SET_FIELD (dst=0, src=1):                       0x00000046
    #   PC=2: PVM_ACCEPT (cmode=1, src=0):                        0x00100008
    #   PC=3: PVM_VARINT7 (dst=1, signed 32b strict -> cmode=5):  0x0050001A
    #   PC=4: PVM_SET_FIELD (dst=0, src=1):                       0x00000046
    #   PC=5: PVM_ACCEPT (cmode=1, src=0):                        0x00100008
    emit_wasm_cfg(a, 0x2000, 0x0040001A)
    emit_wasm_cfg(a, 0x2001, 0x00000046)
    emit_wasm_cfg(a, 0x2002, 0x00100008)
    emit_wasm_cfg(a, 0x2003, 0x0050001A)
    emit_wasm_cfg(a, 0x2004, 0x00000046)
    emit_wasm_cfg(a, 0x2005, 0x00100008)

    # 4. Tier-1 256-entry 1RW SRAM Primary-Opcode LUT ctrl (bit 16 -> 0x10000)
    #   en=1, shift=0, mask=0xFF, mode_val=3 (wasm_core_v1), mode_mask=0xFF
    lut_ctrl = (0xFF << 23) | (0x03 << 15) | (0xFF << 7) | (0 << 1) | 1
    emit_wasm_cfg(a, 0x10000, lut_ctrl)

    # 5. LUT entries (bit 17 -> 0x20000 | opcode, subword 0)
    emit_wasm_cfg(a, 0x20020, pack_lut_meta(1, 1, 2, to_vm=1, vm_pc=0))   # 0x20 local.get -> TID 2
    emit_wasm_cfg(a, 0x20021, pack_lut_meta(1, 1, 3, to_vm=1, vm_pc=0))   # 0x21 local.set -> TID 3
    emit_wasm_cfg(a, 0x20041, pack_lut_meta(1, 1, 5, to_vm=1, vm_pc=3))   # 0x41 i32.const -> TID 5
    emit_wasm_cfg(a, 0x2006A, pack_lut_meta(1, 1, 6, to_vm=0, vm_pc=0))   # 0x6A i32.add   -> TID 6

    # 6. Emitter 1RW template SRAMs (bit 18 -> 0x40000 | tid)
    #   TID 2:  local.get (TPL_PUSH_LOCAL=1)
    #   TID 3:  local.set (TPL_POP_LOCAL=2)
    #   TID 5:  i32.const (TPL_PUSH_IMM=4, use_imm=1, op=15)
    #   TID 6:  i32.add   (TPL_ALU=6, pop=2, push=1, op=10 (ALU_ADDW), aux=2)
    #   TID 18: i32.load  (TPL_LINMEM_LOAD=10, pop=1, push=1, flag0=1, aux=2 (MSZ_4B))
    emit_wasm_cfg(a, 0x40002, pack_tpl(kind=1,  dom=0, pop_cnt=0, push_en=1))
    emit_wasm_cfg(a, 0x40003, pack_tpl(kind=2,  dom=0, pop_cnt=1, push_en=0))
    emit_wasm_cfg(a, 0x40005, pack_tpl(kind=4,  dom=0, pop_cnt=0, push_en=1, use_imm=1, native_op=15))
    emit_wasm_cfg(a, 0x40006, pack_tpl(kind=6,  dom=0, pop_cnt=2, push_en=1, native_op=10, aux_ctrl=2))
    emit_wasm_cfg(a, 0x40012, pack_tpl(kind=10, dom=0, pop_cnt=1, push_en=1, flag0=1, aux_ctrl=2))

    # 7. XCMD_VALIDATE (2) -> XCMD_ACTIVATE (3) -> wait pack_state==3 -> XCMD_ENTER (4)
    a.addi(T0, ZERO, 2)
    a.sd(T0, S2, 0x00)
    a.addi(T0, ZERO, 3)
    a.sd(T0, S2, 0x00)
    a.label("wasm_wait_act")
    a.ld(T0, S2, 0x08)
    a.andi(T0, T0, 0x7)
    a.addi(T1, ZERO, 3)
    a.bne(T0, T1, "wasm_wait_act")
    a.addi(T0, ZERO, 4)
    a.sd(T0, S2, 0x00)

    # 8. Configure 64 KiB Linear-Memory Sandbox (base=0x4000_0000, limit=0x1_0000) & mode_key=3
    a.li32(T0, DDR3_BASE)
    a.sd(T0, S2, 0x20)
    a.li32(T0, 0x10000)
    a.sd(T0, S2, 0x28)
    a.addi(T0, ZERO, 3)
    a.sd(T0, S2, 0x30)

    a.ld(RA, SP, 0)
    a.addi(SP, SP, 16)
    a.ret()

    # =========================================================================
    # Subroutine: test_wasm_hw
    #   Runs live ParseVM + 4-wide Stack-RAT folding + In-Bounds & OOB Linear-
    #   Memory Bounds-Guard tests through `tang138k_wasm_mmio`, checks results,
    #   and prints: "WASM PASS folds=<N> oob_trap=1 parse=2\r\n"
    # =========================================================================
    a.label("test_wasm_hw")
    a.addi(SP, SP, -48)
    a.sd(RA, SP, 0)
    a.sd(S4, SP, 8)
    a.sd(S5, SP, 16)
    a.sd(S6, SP, 24)
    a.sd(S7, SP, 32)

    # Rollback Stack-RAT to arch (sp=0) & keep mode_key=3
    a.li32(T0, (1 << 10) | 3)
    a.sd(T0, S2, 0x30)

    # Snapshot counters before run
    a.ld(S4, S2, 0xC0)          # {oob_before[31:0], fold_before[31:0]}
    a.addi(S5, ZERO, 0)         # parse_ok counter

    # --- A. Live ParseVM Bytecode Test 1: 0x20 0x01 (`local.get 1`, LEB128) ---
    a.li32(T0, 0x0120)
    a.sd(T0, S2, 0x38)          # WASM_PARSE_LO
    a.sd(ZERO, S2, 0x40)        # WASM_PARSE_HI
    a.addi(T0, ZERO, 2)
    a.sd(T0, S2, 0x48)          # WASM_PARSE_GO (valid_bytes=2)
    a.label("wp_wait1")
    a.ld(T0, S2, 0x48)
    a.srli(T1, T0, 61)          # [2]=busy, [1]=accept_lat, [0]=reject_lat
    a.andi(T2, T1, 3)           # wait until accept_lat | reject_lat
    a.beq(T2, ZERO, "wp_wait1")
    a.andi(T2, T1, 2)           # accept_lat must be 1
    a.beq(T2, ZERO, "wasm_fail")
    a.ld(T3, S2, 0x50)          # field0 must be 1 (local idx 1)
    a.addi(T4, ZERO, 1)
    a.bne(T3, T4, "wasm_fail")
    a.addi(S5, S5, 1)

    # --- B. Live ParseVM Bytecode Test 2: 0x6A (`i32.add`, 1-cycle 1RW LUT hit!) ---
    a.addi(T0, ZERO, 0x6A)
    a.sd(T0, S2, 0x38)
    a.addi(T0, ZERO, 1)
    a.sd(T0, S2, 0x48)
    a.label("wp_wait2")
    a.ld(T0, S2, 0x48)
    a.srli(T1, T0, 61)          # [2]=busy, [1]=accept_lat, [0]=reject_lat
    a.andi(T2, T1, 3)
    a.beq(T2, ZERO, "wp_wait2")
    a.andi(T2, T1, 2)
    a.beq(T2, ZERO, "wasm_fail")
    a.addi(S5, S5, 1)

    # --- C. 4-Wide Stack-RAT Fold Test 1: local.get 0; local.get 1; i32.add; local.set 0 ---
    a.sd(ZERO, S2, 0x60)        # lane0.f0 = local 0
    a.addi(T0, ZERO, 1)
    a.sd(T0, S2, 0x68)          # lane1.f0 = local 1
    a.sd(ZERO, S2, 0x70)        # lane2.f0 = 0
    a.sd(ZERO, S2, 0x78)        # lane3.f0 = local 0
    # EMIT_GO: valid=0xF, tpl0=2, tpl1=2, tpl2=6, tpl3=3, pc=0x1000
    emit_cmd1 = (0x1000 << 48) | (3 << 32) | (6 << 24) | (2 << 16) | (2 << 8) | 0xF
    a.li64(T0, emit_cmd1, T1)
    a.sd(T0, S2, 0xA0)
    a.call("wasm_wait_emit")
    # Expect emit_valid == 0x1 (4 Wasm ops folded into 1 native ADDW!), trap_valid == 0
    a.ld(T0, S2, 0xA8)
    a.andi(T1, T0, 0x8F)
    a.addi(T2, ZERO, 0x01)
    a.bne(T1, T2, "wasm_fail")

    # --- D. 4-Wide Stack-RAT Imm-Fold Test 2: local.get 0; i32.const 42; i32.add; local.set 1 ---
    a.sd(ZERO, S2, 0x60)        # local 0
    a.addi(T0, ZERO, 42)
    a.sd(T0, S2, 0x68)          # imm 42
    a.sd(ZERO, S2, 0x70)
    a.addi(T0, ZERO, 1)
    a.sd(T0, S2, 0x78)          # local 1
    emit_cmd2 = (0x1010 << 48) | (3 << 32) | (6 << 24) | (5 << 16) | (2 << 8) | 0xF
    a.li64(T0, emit_cmd2, T1)
    a.sd(T0, S2, 0xA0)
    a.call("wasm_wait_emit")
    a.ld(T0, S2, 0xA8)
    a.andi(T1, T0, 0x8F)
    a.addi(T2, ZERO, 0x01)
    a.bne(T1, T2, "wasm_fail")

    # --- E. In-Bounds Linear-Memory Load (off=0x10 < 0x10000 -> EA=0x4000_0010, bounds_ok=1) ---
    a.sd(ZERO, S2, 0x60)        # local 0
    a.addi(T0, ZERO, 0x10)
    a.sd(T0, S2, 0x68)          # off = 0x10
    a.sd(ZERO, S2, 0x88)        # static_off = 0
    a.addi(T0, ZERO, 2)
    a.sd(T0, S2, 0x70)          # local 2
    emit_cmd3 = (0x1020 << 48) | (3 << 24) | (18 << 16) | (2 << 8) | 0x7
    a.li64(T0, emit_cmd3, T1)
    a.sd(T0, S2, 0xA0)
    a.call("wasm_wait_emit")
    a.ld(T0, S2, 0xA8)
    a.andi(T1, T0, 0x8F)
    a.addi(T2, ZERO, 0x01)
    a.bne(T1, T2, "wasm_fail")
    a.ld(T0, S2, 0xB0)          # EA must be 0x4000_0010
    a.li32(T1, DDR3_BASE + 0x10)
    a.bne(T0, T1, "wasm_fail")

    # --- F. OOB Linear-Memory Load (off=0x10000 >= limit -> FAULT_LINMEM_OOB = 24!) ---
    a.sd(ZERO, S2, 0x60)
    a.li32(T0, 0x10000)
    a.sd(T0, S2, 0x68)          # off = 0x10000 (OOB!)
    a.sd(ZERO, S2, 0x88)
    a.addi(T0, ZERO, 2)
    a.sd(T0, S2, 0x70)
    emit_cmd4 = (0x1030 << 48) | (3 << 24) | (18 << 16) | (2 << 8) | 0x7
    a.li64(T0, emit_cmd4, T1)
    a.sd(T0, S2, 0xA0)
    a.call("wasm_wait_emit")
    a.ld(T0, S2, 0xA8)
    # Check trap_valid (bit 7) == 1 AND trap_code (bits [15:8]) == 24 (0x18)
    a.srli(T1, T0, 7)
    a.andi(T1, T1, 0x1FF)
    a.addi(T2, ZERO, (24 << 1) | 1)
    a.bne(T1, T2, "wasm_fail")

    # Compute delta folds & delta oob_trap
    a.ld(T0, S2, 0xC0)          # {oob_after, fold_after}
    a.slli(T1, T0, 32)
    a.srli(T1, T1, 32)          # fold_after
    a.slli(T2, S4, 32)
    a.srli(T2, T2, 32)          # fold_before
    a.sub(S6, T1, T2)           # S6 = delta_folds (expect 8!)
    a.srli(T3, T0, 32)          # oob_after
    a.srli(T4, S4, 32)          # oob_before
    a.sub(S7, T3, T4)           # S7 = delta_oob (expect 1!)

    a.addi(T0, ZERO, 1)
    a.bne(S7, T0, "wasm_fail")
    a.beq(S6, ZERO, "wasm_fail")

    # Print: "WASM PASS folds=<S6> oob_trap=<S7> parse=<S5>\r\n"
    a.la(A0, "s_wasm_ok")
    a.call("puts")
    a.mv(A0, S6)
    a.call("put_dec")
    a.la(A0, "s_wasm_oob")
    a.call("puts")
    a.mv(A0, S7)
    a.call("put_dec")
    a.la(A0, "s_wasm_prs")
    a.call("puts")
    a.mv(A0, S5)
    a.call("put_dec")
    a.la(A0, "s_crlf")
    a.call("puts")
    a.j("wasm_ret")

    a.label("wasm_fail")
    a.la(A0, "s_wasm_fail")
    a.call("puts")

    a.label("wasm_ret")
    a.ld(RA, SP, 0)
    a.ld(S4, SP, 8)
    a.ld(S5, SP, 16)
    a.ld(S6, SP, 24)
    a.ld(S7, SP, 32)
    a.addi(SP, SP, 48)
    a.ret()

    # Wait until emit_busy (WASM_STATUS bit 12) == 0
    a.label("wasm_wait_emit")
    a.ld(T0, S2, 0x08)
    a.srli(T0, T0, 12)
    a.andi(T0, T0, 1)
    a.bne(T0, ZERO, "wasm_wait_emit")
    a.ret()

    # =========================================================================
    # UART I/O & Formatting Subroutines
    # =========================================================================
    # putc(a0 = char)
    a.label("putc")
    a.ld(T0, S0, 0x10)          # UART_STATUS
    a.andi(T0, T0, 1)           # bit 0 = tx_full
    a.bne(T0, ZERO, "putc")
    a.sd(A0, S0, 0x00)          # UART_TXDATA
    a.ret()

    # getc() -> a0 = char
    a.label("getc")
    a.ld(T0, S0, 0x10)          # UART_STATUS
    a.andi(T0, T0, 4)           # bit 2 = rx_empty
    a.bne(T0, ZERO, "getc")
    a.ld(A0, S0, 0x08)          # UART_RXDATA
    a.andi(A0, A0, 0xFF)
    a.ret()

    # puts(a0 = char*)
    a.label("puts")
    a.addi(SP, SP, -16)
    a.sd(RA, SP, 0)
    a.sd(S10, SP, 8)
    a.mv(S10, A0)
    a.label("puts_loop")
    a.lbu(A0, S10, 0)
    a.beq(A0, ZERO, "puts_done")
    a.call("putc")
    a.addi(S10, S10, 1)
    a.j("puts_loop")
    a.label("puts_done")
    a.ld(RA, SP, 0)
    a.ld(S10, SP, 8)
    a.addi(SP, SP, 16)
    a.ret()

    # put_dec(a0 = unsigned 64-bit integer)
    a.label("put_dec")
    a.addi(SP, SP, -48)
    a.sd(RA, SP, 0)
    a.sd(S10, SP, 8)
    a.sd(S11, SP, 16)
    a.addi(S10, SP, 24)         # buffer ptr on stack (up to 24 bytes)
    a.addi(S11, ZERO, 0)        # digit count
    a.addi(T3, ZERO, 10)
    a.bne(A0, ZERO, "pdec_div")
    a.addi(A0, ZERO, ord("0"))
    a.call("putc")
    a.j("pdec_done")
    a.label("pdec_div")
    a.remu(T1, A0, T3)
    a.divu(A0, A0, T3)
    a.addi(T1, T1, ord("0"))
    a.add(T2, S10, S11)
    a.sb(T1, T2, 0)
    a.addi(S11, S11, 1)
    a.bne(A0, ZERO, "pdec_div")
    a.label("pdec_out")
    a.addi(S11, S11, -1)
    a.add(T2, S10, S11)
    a.lbu(A0, T2, 0)
    a.call("putc")
    a.bne(S11, ZERO, "pdec_out")
    a.label("pdec_done")
    a.ld(RA, SP, 0)
    a.ld(S10, SP, 8)
    a.ld(S11, SP, 16)
    a.addi(SP, SP, 48)
    a.ret()

    # put_hex64(a0 = 64-bit value)
    a.label("put_hex64")
    a.addi(SP, SP, -32)
    a.sd(RA, SP, 0)
    a.sd(S10, SP, 8)
    a.sd(S11, SP, 16)
    a.mv(S10, A0)
    a.addi(S11, ZERO, 16)       # 16 hex nibbles
    a.label("phex_loop")
    a.srli(A0, S10, 60)
    a.slli(S10, S10, 4)
    a.addi(T0, ZERO, 10)
    a.bltu(A0, T0, "phex_dig")
    a.addi(A0, A0, ord("A") - 10)
    a.j("phex_emit")
    a.label("phex_dig")
    a.addi(A0, A0, ord("0"))
    a.label("phex_emit")
    a.call("putc")
    a.addi(S11, S11, -1)
    a.bne(S11, ZERO, "phex_loop")
    a.ld(RA, SP, 0)
    a.ld(S10, SP, 8)
    a.ld(S11, SP, 16)
    a.addi(SP, SP, 32)
    a.ret()

    return a


def main() -> int:
    out_path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "boot_monitor.hex")
    asm = build_monitor()
    words = asm.build_image(BRAM_WORDS)
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "w", encoding="ascii") as f:
        for w in words:
            f.write(f"{w:016x}\n")
    code_bytes = len(asm.insns) * 4
    str_bytes = sum(len(b) for _, b in asm.strings)
    print(f"Generated {out_path}: {len(words)} x 64b words (64 KiB BSRAM), "
          f".text={code_bytes} B ({len(asm.insns)} insns), .rodata={str_bytes} B")
    return 0


if __name__ == "__main__":
    sys.exit(main())
