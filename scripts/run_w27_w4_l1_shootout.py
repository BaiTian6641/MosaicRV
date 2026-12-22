#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Wave 27 Phase 27.2 Track 27.2A: Standalone W4 L1 Area-Efficiency Shootout,
Extended Large-Footprint Benchmarks, Hard-SRAM Elaboration Guard Proof, and
Real ICsprout55 Vendor `.v` SRAM Simulation Driver.

Configs evaluated (fixed ROB128 / PRF160 / IQ 2x16 / MSHR 4 / BTB 128 / RAS 16):
  - I64_D64       : L1I 64 KiB (256x4), L1D 64 KiB (256x4)  [136 macros, 1.52698 mm^2 L1]
  - I32_D64       : L1I 32 KiB (256x2), L1D 64 KiB (256x4)  [126 macros, 1.22619 mm^2 L1, -0.30079]
  - I32_D32_2WAY  : L1I 32 KiB (256x2), L1D 32 KiB (256x2)  [ 86 macros, 0.76349 mm^2 L1, -0.76349]
"""

from __future__ import annotations

import argparse
import json
import math
import os
import pathlib
import re
import shlex
import shutil
import subprocess
import sys
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
PROD_DIR = REPO_ROOT / "products/w4_chimera_mpu"
BUILD_ROOT = REPO_ROOT / "build/w27_272a"

GCC_BIN = "/opt/homebrew/bin/riscv64-elf-gcc"
NM_BIN = "/opt/homebrew/bin/riscv64-elf-nm"
SPIKE_BIN = "/Users/flare/mosaic-ref/install/bin/spike"
YOSYS_BIN = "/opt/homebrew/bin/yosys"
SLANG_SO = "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so"
ICS55_SRAM_ROOT = pathlib.Path(
    os.environ.get("SRAM", "/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros")
)

ICS55_MODEL_IDS = (
    "64x128_m4",
    "256x128_m4",
    "256x64_m4_ww",
    "128x64_m4_vt2",
    "128x32_m4_ww",
)

L1_CONFIGS = [
    {"id": "I64_D64",      "l1i_ways": 4, "l1d_ways": 4, "desc": "I64/D64 (256x4 / 256x4)"},
    {"id": "I32_D64",      "l1i_ways": 2, "l1d_ways": 4, "desc": "I32/D64 (256x2 / 256x4)"},
    {"id": "I32_D32_2WAY", "l1i_ways": 2, "l1d_ways": 2, "desc": "I32/D32 2-way (256x2 / 256x2)"},
]

GCC_FLAGS_SCALAR = [
    "-O2",
    "-march=rv64imac_zicsr_zifencei_zba_zbb_zbs_zicond_zcb",
    "-mabi=lp64",
    "-mcmodel=medany",
    "-mno-relax",
    "-ffreestanding",
    "-fno-builtin",
    "-nostdlib",
    "-Wl,--gc-sections",
    "-Wl,--build-id=none",
    f"-I{REPO_ROOT / 'tests/benchmarks/port'}",
    f"-T{REPO_ROOT / 'tests/benchmarks/port/bench.ld'}",
]
SPIKE_ISA_SCALAR = "rv64gc_zicntr_zba_zbb_zbs_zicond_zcb"


def run_cmd(argv: list[str], log_path: pathlib.Path | None = None, check: bool = True) -> subprocess.CompletedProcess:
    proc = subprocess.run(argv, cwd=str(REPO_ROOT), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if log_path is not None:
        log_path.parent.mkdir(parents=True, exist_ok=True)
        log_path.write_text(proc.stdout, encoding="utf-8")
    if check and proc.returncode != 0:
        sys.stderr.write(f"COMMAND FAILED (rc={proc.returncode}): {shlex.join(argv)}\n")
        sys.stderr.write(proc.stdout[-2000:] + "\n")
        raise SystemExit(proc.returncode)
    return proc


def spike_verify(elf_path: pathlib.Path, isa: str = SPIKE_ISA_SCALAR) -> list[str]:
    sig_path = elf_path.with_suffix(".spike.sig")
    run_cmd([
        SPIKE_BIN,
        f"--isa={isa}",
        "--pc=0x80000000",
        "-m0x80000000:0x200000",
        f"+signature={sig_path}",
        "+signature-granularity=8",
        str(elf_path),
    ])
    lines = [ln.strip() for ln in sig_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
    if len(lines) < 4:
        raise RuntimeError(f"Spike signature too short for {elf_path}: {lines}")
    return [f"0x{int(ln, 16):016x}" for ln in lines[:4]]


def elf_symbols(elf_path: pathlib.Path) -> dict[str, int]:
    proc = run_cmd([NM_BIN, "-n", str(elf_path)])
    syms = {}
    for line in proc.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 3:
            try:
                syms[parts[2]] = int(parts[0], 16)
            except ValueError:
                pass
    return syms


def compile_and_verify(name: str, src_files: list[pathlib.Path], out_dir: pathlib.Path) -> dict:
    elf_path = out_dir / f"{name}.elf"
    cmd = [
        GCC_BIN,
        *GCC_FLAGS_SCALAR,
        str(REPO_ROOT / "tests/benchmarks/port/start.S"),
        *[str(p) for p in src_files],
        "-o",
        str(elf_path),
    ]
    run_cmd(cmd, log_path=out_dir / f"{name}.build.log")
    sig = spike_verify(elf_path)
    return {"name": name, "elf": str(elf_path.relative_to(REPO_ROOT)), "golden_sig": sig}


# ---------------------------------------------------------------------------
# Benchmark Source Generators
# ---------------------------------------------------------------------------

def gen_ilp4_bench(out_dir: pathlib.Path) -> dict:
    c_path = out_dir / "ilp4_matvec_rva23.c"
    c_path.write_text(r"""// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

static int64_t g_mat[32][32];
static int64_t g_vec[32];
static int64_t g_out[32];
static int64_t g_conflict_lut[5][512] __attribute__((aligned(4096)));

__attribute__((noinline)) static void init_data(void) {
  for (int i = 0; i < 32; ++i) {
    g_vec[i] = (int64_t)((i * 13 + 7) & 63) - 31;
    g_out[i] = 0;
    for (int j = 0; j < 32; ++j) {
      g_mat[i][j] = (int64_t)(((i * 17 + j * 29 + 5) & 127) - 63);
    }
  }
  for (int w = 0; w < 5; ++w) {
    for (int k = 0; k < 512; ++k) {
      g_conflict_lut[w][k] = (int64_t)(((w * 37 + k * 19 + 11) & 255) - 127);
    }
  }
}

__attribute__((noinline)) static uint64_t kernel_ilp4_matvec_and_mix(int rounds) {
  uint64_t m0 = 0x9e3779b97f4a7c15ULL;
  uint64_t m1 = 0xd1b54a32d192ed03ULL;
  uint64_t m2 = 0x94d049bb133111ebULL;
  uint64_t m3 = 0xbf58476d1ce4e5b9ULL;

  for (int r = 0; r < rounds; ++r) {
    for (int i = 0; i < 32; ++i) {
      int64_t a0 = 0, a1 = 0, a2 = 0, a3 = 0;
      const int64_t* row = g_mat[i];
      for (int j = 0; j < 32; j += 4) {
        a0 += row[j + 0] * g_vec[j + 0];
        a1 += row[j + 1] * g_vec[j + 1];
        a2 += row[j + 2] * g_vec[j + 2];
        a3 += row[j + 3] * g_vec[j + 3];
      }
      const int sb = (i & 3) * 16;
      int64_t c_ev = g_conflict_lut[0][sb] + g_conflict_lut[1][sb] +
                     g_conflict_lut[2][sb] + g_conflict_lut[3][sb] +
                     g_conflict_lut[4][sb];
      int64_t c_od = g_conflict_lut[0][sb + 8] + g_conflict_lut[1][sb + 8] +
                     g_conflict_lut[2][sb + 8] + g_conflict_lut[3][sb + 8] +
                     g_conflict_lut[4][sb + 8];
      int64_t s = (a0 + a1) + (a2 + a3) + (c_ev ^ c_od);
      g_out[i] = s;
      m0 = (m0 ^ (uint64_t)(a0 + c_ev)) * 0xbf58476d1ce4e5b9ULL + 0x11ULL;
      m1 = (m1 ^ (uint64_t)(a1 + c_od)) * 0x94d049bb133111ebULL + 0x23ULL;
      m2 = ((m2 + (uint64_t)a2) ^ (m2 >> 17)) * 0xd6e8feb86659fd93ULL;
      m3 = ((m3 + (uint64_t)a3) ^ (m3 << 13)) * 0xa0761d6478bd642fULL;
      m0 ^= (m0 >> 27);
      m1 ^= (m1 >> 31);
      m2 ^= (m2 >> 29);
      m3 ^= (m3 >> 23);
    }
    g_vec[r & 31] ^= (g_out[(r * 7) & 31] & 0x3f);
  }

  uint64_t h = 0xcbf29ce484222325ULL;
  for (int i = 0; i < 32; ++i) h = bench_fnv1a_update(h, (uint64_t)g_out[i]);
  h = bench_fnv1a_update(h, m0 ^ m1);
  h = bench_fnv1a_update(h, m2 ^ m3);
  return h;
}

int main(void) {
  init_data();
  __asm__ volatile("fence" : : : "memory");
  const uint64_t c0 = bench_read_mcycle();
  const uint64_t i0 = bench_read_minstret();
  const uint64_t h  = kernel_ilp4_matvec_and_mix(6);
  const uint64_t c1 = bench_read_mcycle();
  const uint64_t i1 = bench_read_minstret();
  __asm__ volatile("fence" : : : "memory");

  *(volatile uint64_t*)BENCH_TELEM_CYCLES  = (c1 - c0);
  *(volatile uint64_t*)BENCH_TELEM_INSTRET = (i1 - i0);
  *(volatile uint64_t*)BENCH_TELEM_ITERS   = 6ULL;

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x494c503400060000ULL;
  sig[1] = h;
  sig[2] = 0x0000000600000030ULL;
  sig[3] = 0x494c50344d564543ULL;
  return 0;
}
""", encoding="utf-8")
    return compile_and_verify("ilp4_matvec_rva23", [c_path], out_dir)


def gen_ifoot_bench(size_kib: int, passes: int, out_dir: pathlib.Path) -> dict:
    """Generate an exact `size_kib` KiB RV64 uncompressed code loop (64B/block,
    16 real ALU/shift/mix instructions per block, 1 warmup pass + `passes` timed passes)."""
    name = f"ifoot_{size_kib}k"
    n_lines = (size_kib * 1024) // 64
    s_path = out_dir / f"{name}_asm.S"
    c_path = out_dir / f"{name}.c"

    asm_lines = [
        "/* Auto-generated exact-footprint RV64 instruction stream */",
        "    .section .text.ifoot, \"ax\", @progbits",
        "    .option push",
        "    .option norvc",
        "    .option norelax",
        "    .balign 4096",
        "    .globl ifoot_kernel",
        "    .type ifoot_kernel, @function",
        "ifoot_kernel:",
        "    /* a0 = passes, a1 = seed0, a2 = seed1, a3 = seed2, a4 = seed3 */",
        "    mv t0, a0",
        "    mv a0, a1",
        "    mv a1, a2",
        "    mv a2, a3",
        "    mv a3, a4",
        "    .balign 64",
        "    .globl ifoot_loop_start",
        "ifoot_loop_start:",
    ]
    for blk in range(n_lines):
        k0 = ((blk * 37 + 13) & 0x7FF) - 0x400
        k1 = ((blk * 53 + 29) & 0x7FF) - 0x400
        k2 = ((blk * 71 + 41) & 0x7FF) - 0x400
        k3 = ((blk * 97 + 61) & 0x7FF) - 0x400
        sh0 = (blk % 13) + 1
        sh1 = ((blk * 3) % 15) + 1
        sh2 = ((blk * 5) % 11) + 1
        sh3 = ((blk * 7) % 17) + 1
        if blk < n_lines - 1:
            # Exactly 16 uncompressed 4-byte instructions = 64 bytes
            asm_lines.extend([
                f"    addi t1, a0, {k0}",
                f"    addi t2, a1, {k1}",
                f"    addi t3, a2, {k2}",
                f"    addi t4, a3, {k3}",
                f"    slli t5, t1, {sh0}",
                f"    srli t6, t2, {sh1}",
                f"    xor  a0, t1, t6",
                f"    add  a1, t2, t5",
                f"    slli t5, t3, {sh2}",
                f"    srli t6, t4, {sh3}",
                f"    xor  a2, t3, t6",
                f"    add  a3, t4, t5",
                f"    add  a0, a0, a2",
                f"    xor  a1, a1, a3",
                f"    sub  a2, a2, a1",
                f"    xor  a3, a3, a0",
            ])
        else:
            # Final 64B line: 12 compute insts + loop control (4 insts) = 16 insts = 64B
            asm_lines.extend([
                f"    addi t1, a0, {k0}",
                f"    addi t2, a1, {k1}",
                f"    addi t3, a2, {k2}",
                f"    addi t4, a3, {k3}",
                f"    xor  a0, t1, t2",
                f"    add  a1, t2, t3",
                f"    xor  a2, t3, t4",
                f"    add  a3, t4, t1",
                f"    add  a0, a0, a1",
                f"    xor  a0, a0, a2",
                f"    add  a0, a0, a3",
                f"    xor  a1, a1, a0",
                f"    addi t0, t0, -1",
                f"    beqz t0, 1f",
                f"    j    ifoot_loop_start",
                f"1:",
                f"    ret",
            ])
    asm_lines.extend([
        "    .globl ifoot_loop_end",
        "ifoot_loop_end:",
        "    .option pop",
        "    .size ifoot_kernel, . - ifoot_kernel",
    ])
    s_path.write_text("\n".join(asm_lines) + "\n", encoding="utf-8")

    c_path.write_text(f"""// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

extern uint64_t ifoot_kernel(uint64_t passes, uint64_t s0, uint64_t s1, uint64_t s2, uint64_t s3);

int main(void) {{
  uint64_t warm = ifoot_kernel(1, 0x123456789abcdef0ULL, 0xfedcba9876543210ULL,
                               0x9e3779b97f4a7c15ULL, 0xd1b54a32d192ed03ULL);
  __asm__ volatile("fence" : : : "memory");
  const uint64_t c0 = bench_read_mcycle();
  const uint64_t i0 = bench_read_minstret();
  uint64_t res = ifoot_kernel({passes}ULL, warm ^ 0x1111ULL, warm + 0x2222ULL,
                              warm ^ 0x3333ULL, warm + 0x4444ULL);
  const uint64_t c1 = bench_read_mcycle();
  const uint64_t i1 = bench_read_minstret();
  __asm__ volatile("fence" : : : "memory");

  *(volatile uint64_t*)BENCH_TELEM_CYCLES  = (c1 - c0);
  *(volatile uint64_t*)BENCH_TELEM_INSTRET = (i1 - i0);
  *(volatile uint64_t*)BENCH_TELEM_ITERS   = {passes}ULL;

  uint64_t h = bench_fnv1a_update(0xcbf29ce484222325ULL, warm);
  h = bench_fnv1a_update(h, res);

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x49464f5400000000ULL | ({size_kib}ULL << 16) | {passes}ULL;
  sig[1] = h;
  sig[2] = res;
  sig[3] = 0x49464f4f544f4b31ULL;
  return 0;
}}
""", encoding="utf-8")
    res = compile_and_verify(name, [s_path, c_path], out_dir)
    syms = elf_symbols(REPO_ROOT / res["elf"])
    actual_sz = syms["ifoot_loop_end"] - syms["ifoot_loop_start"]
    if actual_sz != size_kib * 1024:
        raise RuntimeError(f"{name}: expected {size_kib*1024} B loop footprint, got {actual_sz} B")
    res["exact_code_bytes"] = actual_sz
    return res


def gen_interp_48k_bench(out_dir: pathlib.Path) -> dict:
    """Generate a real threaded-code bytecode interpreter with 256 handlers x 192B = 48 KiB
    handler footprint (>32 KiB, <64 KiB) and dense indirect `jalr` dispatch (>BTB 128)."""
    name = "interp_48k_jalr"
    n_handlers = 256
    bytes_per_handler = 192  # 48 x 4B uncompressed insts = 3 cache lines per handler -> 48 KiB
    s_path = out_dir / f"{name}_asm.S"
    c_path = out_dir / f"{name}.c"

    asm = [
        "/* 256-handler x 192B = 48 KiB threaded bytecode interpreter */",
        "    .section .text.interp, \"ax\", @progbits",
        "    .option push",
        "    .option norvc",
        "    .option norelax",
        "    .balign 4096",
        "    .globl interp_run",
        "    .type interp_run, @function",
        "interp_run:",
        "    /* a0=bytecode_ptr, a1=bytecode_end, a2=vm_regs[16], a3=handler_tbl[256] */",
        "    addi sp, sp, -48",
        "    sd   ra,  0(sp)",
        "    sd   s0,  8(sp)",
        "    sd   s1, 16(sp)",
        "    sd   s2, 24(sp)",
        "    sd   s3, 32(sp)",
        "    mv   s0, a2          /* vm_regs base */",
        "    mv   s1, a0          /* bc cursor */",
        "    mv   s2, a1          /* bc end */",
        "    mv   s3, a3          /* handler table */",
        "    ld   a0,  0(s0)",
        "    ld   a1,  8(s0)",
        "    ld   a2, 16(s0)",
        "    ld   a3, 24(s0)",
        "    bgeu s1, s2, interp_exit",
        "    lbu  t1, 0(s1)",
        "    addi s1, s1, 1",
        "    slli t2, t1, 3",
        "    add  t2, s3, t2",
        "    ld   t6, 0(t2)",
        "    jalr zero, 0(t6)",
        "interp_exit:",
        "    sd   a0,  0(s0)",
        "    sd   a1,  8(s0)",
        "    sd   a2, 16(s0)",
        "    sd   a3, 24(s0)",
        "    xor  a0, a0, a1",
        "    add  a0, a0, a2",
        "    xor  a0, a0, a3",
        "    ld   ra,  0(sp)",
        "    ld   s0,  8(sp)",
        "    ld   s1, 16(sp)",
        "    ld   s2, 24(sp)",
        "    ld   s3, 32(sp)",
        "    addi sp, sp, 48",
        "    ret",
        "    .balign 64",
        "    .globl interp_handlers_start",
        "interp_handlers_start:",
    ]

    for op in range(n_handlers):
        r_off_a = ((op * 3) & 15) * 8
        r_off_b = ((op * 5 + 1) & 15) * 8
        r_off_d = ((op * 7 + 3) & 15) * 8
        imm0 = ((op * 43 + 17) & 0x7FF) - 0x400
        imm1 = ((op * 67 + 31) & 0x7FF) - 0x400
        imm2 = ((op * 89 + 59) & 0x7FF) - 0x400
        imm3 = ((op * 101 + 73) & 0x7FF) - 0x400
        sh_a = (op % 11) + 1
        sh_b = ((op * 3) % 13) + 1
        sh_c = ((op * 5) % 9) + 1
        h_insts = [
            f"    ld   t3, {r_off_a}(s0)",
            f"    ld   t4, {r_off_b}(s0)",
            f"    addi t5, a0, {imm0}",
            f"    addi t6, a1, {imm1}",
            f"    xor  t3, t3, t5",
            f"    add  t4, t4, t6",
            f"    slli t5, t3, {sh_a}",
            f"    srli t6, t4, {sh_b}",
            f"    xor  a0, t3, t6",
            f"    add  a1, t4, t5",
            f"    addi t5, a2, {imm2}",
            f"    addi t6, a3, {imm3}",
            f"    sub  a2, t5, t3",
            f"    xor  a3, t6, t4",
            f"    slli t5, a2, {sh_c}",
            f"    srli t6, a3, {sh_a}",
            f"    add  a0, a0, t5",
            f"    xor  a1, a1, t6",
            f"    add  t3, a0, a1",
            f"    xor  t4, a2, a3",
            f"    slli t5, t3, {sh_b}",
            f"    srli t6, t4, {sh_c}",
            f"    xor  a2, t3, t6",
            f"    add  a3, t4, t5",
            f"    addi t5, a0, {imm1}",
            f"    addi t6, a2, {imm0}",
            f"    xor  t3, t5, a3",
            f"    add  t4, t6, a1",
            f"    slli t5, t3, {sh_c}",
            f"    srli t6, t4, {sh_b}",
            f"    add  a0, a0, t6",
            f"    xor  a1, a1, t5",
            f"    sub  a2, a2, a0",
            f"    add  a3, a3, a1",
            f"    xor  t3, a0, a2",
            f"    add  t4, a1, a3",
            f"    addi t3, t3, {imm3}",
            f"    addi t4, t4, {imm2}",
            f"    xor  t5, t3, t4",
            f"    sd   t5, {r_off_d}(s0)",
            f"    bltu s1, s2, 1f",
            f"    j    interp_exit",
            f"1:",
            f"    lbu  t1, 0(s1)",
            f"    addi s1, s1, 1",
            f"    slli t2, t1, 3",
            f"    add  t2, s3, t2",
            f"    ld   t6, 0(t2)",
            f"    jalr zero, 0(t6)",
        ]
        assert len(h_insts) == 49  # Wait: 48 instructions + 1 label line `1:`!
        asm.append(f"interp_h_{op}:")
        asm.extend(h_insts)

    asm.extend([
        "    .globl interp_handlers_end",
        "interp_handlers_end:",
        "    .option pop",
        "    .section .rodata",
        "    .balign 64",
        "    .globl g_interp_tbl",
        "g_interp_tbl:",
    ])
    for op in range(n_handlers):
        asm.append(f"    .quad interp_h_{op}")

    s_path.write_text("\n".join(asm) + "\n", encoding="utf-8")

    c_path.write_text(r"""// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

extern uint64_t interp_run(const uint8_t* bc, const uint8_t* bc_end,
                           uint64_t* vm_regs, const uint64_t* tbl);
extern const uint64_t g_interp_tbl[256];

static uint8_t  g_bytecode[2048] __attribute__((aligned(64)));
static uint64_t g_vm_regs[16]    __attribute__((aligned(64)));

static void init_vm(void) {
  uint64_t rng = 0x517cc1b727220a95ULL;
  for (int i = 0; i < 2048; ++i) {
    rng ^= rng >> 12;
    rng ^= rng << 25;
    rng ^= rng >> 27;
    uint64_t v = rng * 0x2545f4914f6cdd1dULL;
    // Mix of full-256 handler coverage (62.5%) and hot-64 cluster (37.5%)
    // so both BTB-128 and L1I 32K-vs-64K experience realistic interpreter pressure.
    if ((i & 7) < 5) {
      g_bytecode[i] = (uint8_t)((v >> 32) & 0xFFu);
    } else {
      g_bytecode[i] = (uint8_t)(((v >> 40) & 0x3Fu) + ((i >> 7) & 3u) * 64u);
    }
  }
  for (int i = 0; i < 16; ++i) {
    g_vm_regs[i] = 0x9e3779b97f4a7c15ULL * (uint64_t)(i + 1) ^ 0xa5a55a5a12345678ULL;
  }
}

int main(void) {
  init_vm();
  // Short warmup of 256 ops (hits partial handlers; steady-state full 256-op table
  // spans 48 KiB > I32 and > BTB 128 across 2 full timed passes = 4096 JALRs).
  uint64_t w = interp_run(g_bytecode, g_bytecode + 256, g_vm_regs, g_interp_tbl);
  __asm__ volatile("fence" : : : "memory");
  const uint64_t c0 = bench_read_mcycle();
  const uint64_t i0 = bench_read_minstret();
  uint64_t r0 = interp_run(g_bytecode, g_bytecode + 2048, g_vm_regs, g_interp_tbl);
  uint64_t r1 = interp_run(g_bytecode, g_bytecode + 2048, g_vm_regs, g_interp_tbl);
  const uint64_t c1 = bench_read_mcycle();
  const uint64_t i1 = bench_read_minstret();
  __asm__ volatile("fence" : : : "memory");

  *(volatile uint64_t*)BENCH_TELEM_CYCLES  = (c1 - c0);
  *(volatile uint64_t*)BENCH_TELEM_INSTRET = (i1 - i0);
  *(volatile uint64_t*)BENCH_TELEM_ITERS   = 4096ULL;

  uint64_t h = bench_fnv1a_update(0xcbf29ce484222325ULL, w);
  h = bench_fnv1a_update(h, r0);
  h = bench_fnv1a_update(h, r1);
  for (int i = 0; i < 16; ++i) h = bench_fnv1a_update(h, g_vm_regs[i]);

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x494e545200301000ULL;
  sig[1] = h;
  sig[2] = r0 ^ r1;
  sig[3] = 0x494e5452504f4b31ULL;
  return 0;
}
""", encoding="utf-8")
    res = compile_and_verify(name, [s_path, c_path], out_dir)
    syms = elf_symbols(REPO_ROOT / res["elf"])
    actual_sz = syms["interp_handlers_end"] - syms["interp_handlers_start"]
    if actual_sz != n_handlers * bytes_per_handler:
        raise RuntimeError(f"{name}: expected {n_handlers*bytes_per_handler} B handlers, got {actual_sz} B")
    res["exact_code_bytes"] = actual_sz
    return res


def gen_ctx_switch_bench(out_dir: pathlib.Path) -> dict:
    """Multi-context / address-space switch stress:
    4 contexts placed at 16 KiB stride in BOTH code (4 x 12 KiB = 48 KiB) and
    private data (4 x 12 KiB = 48 KiB), measuring cold-start + conflict misses
    across rapid context switches + 1 mid-run fence.i invalidation."""
    name = "ctx_switch_4x12k"
    n_ctx = 4
    lines_per_ctx = 192  # 192 * 64B = 12 KiB code per context
    s_path = out_dir / f"{name}_asm.S"
    c_path = out_dir / f"{name}.c"

    asm = [
        "/* 4 contexts x 12 KiB code aligned at 16 KiB (0x4000) stride */",
        "    .section .text.ctx, \"ax\", @progbits",
        "    .option push",
        "    .option norvc",
        "    .option norelax",
    ]
    for cid in range(n_ctx):
        asm.extend([
            "    .balign 16384",
            f"    .globl ctx_exec_{cid}",
            f"    .type ctx_exec_{cid}, @function",
            f"ctx_exec_{cid}:",
            "    /* a0 = data_base (12 KiB = 192 x 64B lines), a1 = state_in */",
            "    mv   t0, a0",
            "    mv   a0, a1",
            "    xor  a2, a1, t0",
            "    slli a3, a1, 5",
            "    .balign 64",
            f"    .globl ctx_body_start_{cid}",
            f"ctx_body_start_{cid}:",
        ])
        for blk in range(lines_per_ctx):
            # Each 64B code line touches 1 cache line of this context's 12 KiB private data!
            # Advance t0 by 64 bytes every line (keep exact 16 4B instructions/line).
            k0 = (((cid * 193 + blk * 31 + 11) & 0x7FF) - 0x400)
            k1 = (((cid * 227 + blk * 47 + 23) & 0x7FF) - 0x400)
            sh = ((cid + blk) % 11) + 1
            if blk < lines_per_ctx - 1:
                insts = [
                    "    ld   t1,  0(t0)",
                    "    ld   t2, 24(t0)",
                    f"    addi t3, t1, {k0}",
                    f"    addi t4, t2, {k1}",
                    f"    slli t5, t3, {sh}",
                    f"    srli t6, t4, {sh}",
                    "    xor  a0, a0, t5",
                    "    add  a2, a2, t6",
                    "    xor  t3, t3, a0",
                    "    add  t4, t4, a2",
                    "    add  a3, a3, t3",
                    "    xor  a3, a3, t4",
                    "    sd   t3,  8(t0)",
                    "    sd   t4, 32(t0)",
                    "    addi t0, t0, 64",
                    "    xor  a0, a0, a3",
                ]
            else:
                insts = [
                    "    ld   t1,  0(t0)",
                    "    ld   t2, 24(t0)",
                    f"    addi t3, t1, {k0}",
                    f"    addi t4, t2, {k1}",
                    f"    slli t5, t3, {sh}",
                    f"    srli t6, t4, {sh}",
                    "    xor  a0, a0, t5",
                    "    add  a2, a2, t6",
                    "    xor  t3, t3, a0",
                    "    add  t4, t4, a2",
                    "    sd   t3,  8(t0)",
                    "    sd   t4, 32(t0)",
                    "    add  a0, a0, a2",
                    "    xor  a0, a0, a3",
                    "    nop",
                    "    ret",
                ]
            assert len(insts) == 16
            asm.extend(insts)
        asm.extend([
            f"    .globl ctx_body_end_{cid}",
            f"ctx_body_end_{cid}:",
            f"    .size ctx_exec_{cid}, . - ctx_exec_{cid}",
        ])
    asm.append("    .option pop")
    s_path.write_text("\n".join(asm) + "\n", encoding="utf-8")

    c_path.write_text(r"""// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

typedef uint64_t (*ctx_fn_t)(uint64_t* data, uint64_t state);
extern uint64_t ctx_exec_0(uint64_t* data, uint64_t state);
extern uint64_t ctx_exec_1(uint64_t* data, uint64_t state);
extern uint64_t ctx_exec_2(uint64_t* data, uint64_t state);
extern uint64_t ctx_exec_3(uint64_t* data, uint64_t state);

// 4 contexts x 16 KiB stride (12 KiB active data per context = 48 KiB total).
// Stride 16 KiB = exact 2-way L1D way size (256 sets x 64B)!
static uint64_t g_ctx_mem[4][2048] __attribute__((aligned(16384)));

struct CtxFrame {
  uint64_t state;
  uint64_t saved[7];
};
static struct CtxFrame g_frames[4] __attribute__((aligned(64)));

static void init_contexts(void) {
  for (int c = 0; c < 4; ++c) {
    g_frames[c].state = 0x9e3779b97f4a7c15ULL * (uint64_t)(c + 1);
    for (int k = 0; k < 7; ++k) g_frames[c].saved[k] = (uint64_t)(c * 17 + k * 31 + 1);
    for (int i = 0; i < 1536; ++i) {  // 1536 * 8B = 12 KiB
      g_ctx_mem[c][i] = ((uint64_t)(c + 1) << 40) ^ ((uint64_t)i * 0x100000001b3ULL) ^ 0x55aa33ccULL;
    }
  }
}

int main(void) {
  init_contexts();
  const ctx_fn_t fns[4] = {ctx_exec_0, ctx_exec_1, ctx_exec_2, ctx_exec_3};
  // Flush I-cache before timed window so round 0 captures authentic cold-start,
  // rounds 1..3 capture steady-state multi-context conflict, and mid-run fence.i
  // captures a cold instruction-cache reload event.
  __asm__ volatile("fence; fence.i" : : : "memory");
  const uint64_t c0 = bench_read_mcycle();
  const uint64_t i0 = bench_read_minstret();

  uint64_t acc = 0xcbf29ce484222325ULL;
  for (int round = 0; round < 4; ++round) {
    if (round == 2) {
      __asm__ volatile("fence.i" : : : "memory");
    }
    for (int c = 0; c < 4; ++c) {
      // Simulate context-frame load & save around quantum execution
      uint64_t s = g_frames[c].state ^ g_frames[c].saved[round & 3];
      uint64_t r = fns[c](g_ctx_mem[c], s);
      g_frames[c].state = r;
      g_frames[c].saved[(round + 1) & 3] ^= r;
      acc ^= r;
    }
  }

  const uint64_t c1 = bench_read_mcycle();
  const uint64_t i1 = bench_read_minstret();
  __asm__ volatile("fence" : : : "memory");

  *(volatile uint64_t*)BENCH_TELEM_CYCLES  = (c1 - c0);
  *(volatile uint64_t*)BENCH_TELEM_INSTRET = (i1 - i0);
  *(volatile uint64_t*)BENCH_TELEM_ITERS   = 16ULL;

  uint64_t h = bench_fnv1a_update(0xcbf29ce484222325ULL, acc);
  for (int c = 0; c < 4; ++c) {
    h = bench_fnv1a_update(h, g_frames[c].state);
    h = bench_fnv1a_update(h, g_ctx_mem[c][1]);
    h = bench_fnv1a_update(h, g_ctx_mem[c][1532]);
  }

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x4354585300040010ULL;
  sig[1] = h;
  sig[2] = acc;
  sig[3] = 0x43545853574f4b31ULL;
  return 0;
}
""", encoding="utf-8")
    res = compile_and_verify(name, [s_path, c_path], out_dir)
    syms = elf_symbols(REPO_ROOT / res["elf"])
    for cid in range(n_ctx):
        sz = syms[f"ctx_body_end_{cid}"] - syms[f"ctx_body_start_{cid}"]
        addr = syms[f"ctx_exec_{cid}"]
        if sz != lines_per_ctx * 64 or (addr & 0x3FFF) != 0:
            raise RuntimeError(f"{name}: ctx {cid} sz={sz} addr=0x{addr:x}")
    res["exact_code_bytes"] = n_ctx * lines_per_ctx * 64
    return res


def gen_d_reuse_bench(size_kib: int, passes: int, out_dir: pathlib.Path) -> dict:
    """Data reuse-distance capacity sweep (`32/48/64/96/128 KiB`).
    Mixed 75% load / 25% dirty store across all cache lines with 4-way unrolled
    coprime-stride line traversal (exercises MLP + writebacks, isolates D32 vs D64 capacity)."""
    name = f"d_reuse_{size_kib}k"
    n_lines = (size_kib * 1024) // 64
    c_path = out_dir / f"{name}.c"
    c_path.write_text(f"""// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

#define N_LINES {n_lines}u
#define PASSES  {passes}u

struct CacheLine {{
  uint64_t w[8];
}};

static struct CacheLine g_buf[N_LINES] __attribute__((aligned(4096)));

__attribute__((noinline)) static void init_buf(void) {{
  for (uint32_t i = 0; i < N_LINES; ++i) {{
    for (uint32_t j = 0; j < 8; ++j) {{
      g_buf[i].w[j] = ((uint64_t)(i + 1) * 0x9e3779b97f4a7c15ULL) ^ ((uint64_t)j * 0x100000001b3ULL);
    }}
  }}
}}

__attribute__((noinline)) static uint64_t kernel_reuse(uint32_t passes) {{
  uint64_t a0 = 0x1111222233334445ULL;
  uint64_t a1 = 0x5555666677778889ULL;
  uint64_t a2 = 0x9999aaaabbbbcccdULL;
  uint64_t a3 = 0xddddeeeeffff0001ULL;
  // Coprime stride 19 visits every single cache line exactly once per pass.
  // 4 independent streams (offset by N_LINES/4) keep MSHRs/LSU active.
  const uint32_t q = N_LINES / 4u;
  for (uint32_t p = 0; p < passes; ++p) {{
    uint32_t i0 = (p * 7u) % N_LINES;
    uint32_t i1 = (i0 + q) % N_LINES;
    uint32_t i2 = (i1 + q) % N_LINES;
    uint32_t i3 = (i2 + q) % N_LINES;
    for (uint32_t k = 0; k < q; ++k) {{
      struct CacheLine* l0 = &g_buf[i0];
      struct CacheLine* l1 = &g_buf[i1];
      struct CacheLine* l2 = &g_buf[i2];
      struct CacheLine* l3 = &g_buf[i3];

      uint64_t v0 = l0->w[0] + l0->w[3] + l0->w[6];
      uint64_t v1 = l1->w[0] + l1->w[3] + l1->w[6];
      uint64_t v2 = l2->w[0] + l2->w[3] + l2->w[6];
      uint64_t v3 = l3->w[0] + l3->w[3] + l3->w[6];

      a0 = (a0 ^ v0) + (v0 >> 11);
      a1 = (a1 ^ v1) + (v1 >> 13);
      a2 = (a2 ^ v2) + (v2 >> 17);
      a3 = (a3 ^ v3) + (v3 >> 19);

      // 1 store per 3 loads (25% dirty store traffic -> tests real writeback pressure)
      l0->w[1] = a0;
      l1->w[1] = a1;
      l2->w[1] = a2;
      l3->w[1] = a3;

      i0 += 19u; if (i0 >= N_LINES) i0 -= N_LINES;
      i1 += 19u; if (i1 >= N_LINES) i1 -= N_LINES;
      i2 += 19u; if (i2 >= N_LINES) i2 -= N_LINES;
      i3 += 19u; if (i3 >= N_LINES) i3 -= N_LINES;
    }}
  }}
  return (a0 ^ a1) + (a2 ^ a3);
}}

int main(void) {{
  init_buf();
  uint64_t warm = kernel_reuse(1u);
  __asm__ volatile("fence" : : : "memory");
  const uint64_t c0 = bench_read_mcycle();
  const uint64_t i0 = bench_read_minstret();
  uint64_t res = kernel_reuse(PASSES);
  const uint64_t c1 = bench_read_mcycle();
  const uint64_t i1 = bench_read_minstret();
  __asm__ volatile("fence" : : : "memory");

  *(volatile uint64_t*)BENCH_TELEM_CYCLES  = (c1 - c0);
  *(volatile uint64_t*)BENCH_TELEM_INSTRET = (i1 - i0);
  *(volatile uint64_t*)BENCH_TELEM_ITERS   = PASSES;

  uint64_t h = bench_fnv1a_update(0xcbf29ce484222325ULL, warm);
  h = bench_fnv1a_update(h, res);
  for (uint32_t i = 0; i < N_LINES; i += (N_LINES / 16u)) {{
    h = bench_fnv1a_update(h, g_buf[i].w[1]);
  }}

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x4452455500000000ULL | ({size_kib}ULL << 16) | PASSES;
  sig[1] = h;
  sig[2] = res;
  sig[3] = 0x44524555534f4b31ULL;
  return 0;
}}
""", encoding="utf-8")
    return compile_and_verify(name, [c_path], out_dir)


def gen_d_conflict_bench(ways_needed: int, passes: int, out_dir: pathlib.Path) -> dict:
    """Strided 16 KiB-aligned associativity conflict benchmark (`ways_needed` in {3, 4}).
    Total live data = ways_needed * 4 KiB (12 KiB or 16 KiB, <= 50% of D32 capacity!),
    isolating pure 2-way vs 4-way associativity conflict thrashing from capacity."""
    total_kib = ways_needed * 4
    name = f"d_conflict_{ways_needed}way_{total_kib}k"
    c_path = out_dir / f"{name}.c"
    c_path.write_text(f"""// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

#define WAYS_N {ways_needed}u
#define PASSES {passes}u
#define LINES_PER_STREAM 64u   // 64 * 64B = 4 KiB per stream

// 16 KiB stride = 256 sets * 64B = exact way-aliasing stride of 256-set L1D!
static uint64_t g_arena[WAYS_N][2048] __attribute__((aligned(16384)));

__attribute__((noinline)) static void init_arena(void) {{
  for (uint32_t w = 0; w < WAYS_N; ++w) {{
    for (uint32_t i = 0; i < LINES_PER_STREAM * 8u; ++i) {{
      g_arena[w][i] = ((uint64_t)(w + 1) << 36) ^ ((uint64_t)i * 0x9e3779b97f4a7c15ULL);
    }}
  }}
}}

__attribute__((noinline)) static uint64_t kernel_conflict(uint32_t passes) {{
  uint64_t acc = 0xcbf29ce484222325ULL;
  for (uint32_t p = 0; p < passes; ++p) {{
    for (uint32_t line = 0; line < LINES_PER_STREAM; ++line) {{
      const uint32_t idx = line * 8u;
      uint64_t s0 = g_arena[0][idx] + g_arena[0][idx + 4];
      uint64_t s1 = g_arena[1][idx] + g_arena[1][idx + 4];
      uint64_t sum = s0 ^ s1;
#if WAYS_N == 3
      uint64_t s2 = g_arena[2][idx];
      sum = (sum + s2) ^ (acc >> 7);
      g_arena[2][idx + 1] = sum;
#else
      uint64_t s2 = g_arena[2][idx] + g_arena[2][idx + 4];
      uint64_t s3 = g_arena[3][idx];
      sum = (sum + s2 + s3) ^ (acc >> 7);
      g_arena[3][idx + 1] = sum;
#endif
      acc = (acc ^ sum) + (sum >> 13) + (uint64_t)p;
    }}
  }}
  return acc;
}}

int main(void) {{
  init_arena();
  uint64_t warm = kernel_conflict(1u);
  __asm__ volatile("fence" : : : "memory");
  const uint64_t c0 = bench_read_mcycle();
  const uint64_t i0 = bench_read_minstret();
  uint64_t res = kernel_conflict(PASSES);
  const uint64_t c1 = bench_read_mcycle();
  const uint64_t i1 = bench_read_minstret();
  __asm__ volatile("fence" : : : "memory");

  *(volatile uint64_t*)BENCH_TELEM_CYCLES  = (c1 - c0);
  *(volatile uint64_t*)BENCH_TELEM_INSTRET = (i1 - i0);
  *(volatile uint64_t*)BENCH_TELEM_ITERS   = PASSES;

  uint64_t h = bench_fnv1a_update(0xcbf29ce484222325ULL, warm);
  h = bench_fnv1a_update(h, res);
  for (uint32_t line = 0; line < LINES_PER_STREAM; line += 4u) {{
    h = bench_fnv1a_update(h, g_arena[WAYS_N - 1][line * 8u + 1]);
  }}

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x44434f4e00000000ULL | (WAYS_N << 16) | PASSES;
  sig[1] = h;
  sig[2] = res;
  sig[3] = 0x44434f4e464f4b31ULL;
  return 0;
}}
""", encoding="utf-8")
    return compile_and_verify(name, [c_path], out_dir)


def build_all_benchmarks() -> dict:
    bench_dir = BUILD_ROOT / "benches"
    bench_dir.mkdir(parents=True, exist_ok=True)
    golden = json.loads((REPO_ROOT / "tests/benchmarks/golden_spike.json").read_text(encoding="utf-8"))["benchmarks"]

    canonical = [
        {"name": "coremark_perf_rva23",    "group": "canonical", "elf": golden["coremark_perf_rva23"]["elf"],    "golden_sig": golden["coremark_perf_rva23"]["signature_words"]},
        {"name": "dhrystone_rva23",        "group": "canonical", "elf": golden["dhrystone_rva23"]["elf"],        "golden_sig": golden["dhrystone_rva23"]["signature_words"]},
        {**gen_ilp4_bench(bench_dir),      "group": "canonical"},
        {"name": "fp_vec_bench_rv64gcv",   "group": "canonical", "elf": golden["fp_vec_bench_rv64gcv"]["elf"],   "golden_sig": golden["fp_vec_bench_rv64gcv"]["signature_words"]},
        {"name": "general_stress_rv64gcv", "group": "canonical", "elf": golden["general_stress_rv64gcv"]["elf"], "golden_sig": golden["general_stress_rv64gcv"]["signature_words"]},
    ]

    ifoot = [
        {**gen_ifoot_bench(16,  12, bench_dir), "group": "ifoot_sweep", "size_kib": 16},
        {**gen_ifoot_bench(32,   8, bench_dir), "group": "ifoot_sweep", "size_kib": 32},
        {**gen_ifoot_bench(48,   6, bench_dir), "group": "ifoot_sweep", "size_kib": 48},
        {**gen_ifoot_bench(64,   5, bench_dir), "group": "ifoot_sweep", "size_kib": 64},
        {**gen_ifoot_bench(128,  3, bench_dir), "group": "ifoot_sweep", "size_kib": 128},
        {**gen_ifoot_bench(256,  2, bench_dir), "group": "ifoot_sweep", "size_kib": 256},
    ]

    frontend_ctx = [
        {**gen_interp_48k_bench(bench_dir), "group": "indirect_interp", "size_kib": 48},
        {**gen_ctx_switch_bench(bench_dir), "group": "ctx_switch",      "size_kib": 48},
    ]

    d_reuse = [
        {**gen_d_reuse_bench(32,  12, bench_dir), "group": "d_reuse_sweep", "size_kib": 32},
        {**gen_d_reuse_bench(48,   8, bench_dir), "group": "d_reuse_sweep", "size_kib": 48},
        {**gen_d_reuse_bench(64,   6, bench_dir), "group": "d_reuse_sweep", "size_kib": 64},
        {**gen_d_reuse_bench(96,   4, bench_dir), "group": "d_reuse_sweep", "size_kib": 96},
        {**gen_d_reuse_bench(128,  3, bench_dir), "group": "d_reuse_sweep", "size_kib": 128},
    ]

    d_conflict = [
        {**gen_d_conflict_bench(3, 24, bench_dir), "group": "d_conflict_2way", "size_kib": 12},
        {**gen_d_conflict_bench(4, 20, bench_dir), "group": "d_conflict_2way", "size_kib": 16},
    ]

    all_benches = canonical + ifoot + frontend_ctx + d_reuse + d_conflict
    manifest = {"count": len(all_benches), "benchmarks": all_benches}
    (bench_dir / "bench_manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    for b in all_benches:
        print(f"  [SPIKE OK] {b['name']:24s} ({b['group']:16s}) sig={b['golden_sig'][1]}")
    return manifest


# ---------------------------------------------------------------------------
# Hard-SRAM Elaboration Proof (Positive + Negative, Verilator + Yosys slang)
# ---------------------------------------------------------------------------

def ics55_model_paths() -> list[str]:
    paths = []
    for mid in ICS55_MODEL_IDS:
        n = f"ics55_ecos_sram_{mid}"
        p = ICS55_SRAM_ROOT / n / n / "verilog" / f"{n}.v"
        if not p.is_file():
            raise FileNotFoundError(f"Missing official ICsprout55 SRAM model: {p}")
        paths.append(str(p))
    return paths


def write_obs_vlt(path: pathlib.Path) -> pathlib.Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("""`verilator_config
// Read-only visibility into mcycle-edge probe & L1/L0 event counters inside w4_chimera_mpu_top.u_core.
public_flat_rd -module "mosaic_core" -var "sys_wb_valid"
public_flat_rd -module "mosaic_core" -var "sys_csr_reads_q"
public_flat_rd -module "mosaic_core" -var "sys_csr_addr_q"
public_flat_rd -module "mosaic_core" -var "ic_miss_p"
public_flat_rd -module "mosaic_core" -var "dc_hit_p"
public_flat_rd -module "mosaic_core" -var "dc_miss_p"
public_flat_rd -module "mosaic_core" -var "dc_refill_p"
public_flat_rd -module "mosaic_core" -var "dc_wb_p"
public_flat_rd -module "mosaic_core" -var "o_unconv_l0_hit_cnt"
public_flat_rd -module "mosaic_csr"  -var "mcycle_q"
""", encoding="utf-8")
    return path


def gen_sku_dir(cfg: dict, out_dir: pathlib.Path) -> pathlib.Path:
    sku_dir = out_dir / "sku"
    cmd = [
        "python3", "-B", str(PROD_DIR / "scripts/gen_product_manifest.py"),
        "--sku", "W4_STD_PROD", "--out", str(sku_dir),
    ]
    if cfg["l1i_ways"] != 4:
        cmd += ["--l1i-ways", str(cfg["l1i_ways"])]
    if cfg["l1d_ways"] != 4:
        cmd += ["--l1d-ways", str(cfg["l1d_ways"])]
    run_cmd(cmd, log_path=out_dir / "sku_gen.log")
    return sku_dir


def run_elaboration_proof() -> dict:
    elab_dir = BUILD_ROOT / "elab"
    elab_dir.mkdir(parents=True, exist_ok=True)
    models = ics55_model_paths()
    macro_manifest = json.loads(
        (PROD_DIR / "pnr/icsprout55_w4_prod/prod_core_macro_manifest.json").read_text(encoding="utf-8")
    )
    bare_area_um2 = {
        m["macro_cell"]: m["bare_area_um2"]
        for m in macro_manifest["hard_sram_proof"]["instances"]
    }

    positive = {}
    for cfg in L1_CONFIGS:
        d = elab_dir / cfg["id"]
        sku_dir = gen_sku_dir(cfg, d)
        area_dir = d / "area"
        area_dir.mkdir(parents=True, exist_ok=True)
        run_cmd([
            "verilator", "--json-only", "--timing", "-Wno-fatal", "-Wno-lint",
            "-Wno-SPECIFYIGN", "-Wno-BLKSEQ", "-Wno-WIDTH", "-Wno-UNOPTFLAT",
            "-Wno-INITIALDLY", "-Wno-SYNCASYNCNET", "-Wno-MULTIDRIVEN", "-Wno-TIMESCALEMOD",
            "-Wno-DECLFILENAME", "-Wno-VARHIDDEN", "-DNO_MESSAGE", "-DW4_DEFAULT_SKU_STD_PROD",
            "-GUSE_ICS55_HARD_SRAM=1", "-GENABLE_TILE_L0=1",
            f"-I{sku_dir}/rtl", "-Irtl/common", "-Irtl/core", f"-I{PROD_DIR}/rtl",
            f"-I{PROD_DIR}/nodes/icsprout55",
            "-y", "rtl/core", "-y", "rtl/common", "-y", str(PROD_DIR / "nodes/icsprout55"),
            str(PROD_DIR / "verify/mosaic_core_lint.vlt"),
            "--top-module", "w4_chimera_mpu_top", "--Mdir", str(area_dir),
            *models,
            "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv",
            str(PROD_DIR / "rtl/w4_chimera_mpu_pkg.sv"),
            str(PROD_DIR / "nodes/icsprout55/w4_sram_1rw_ics55.sv"),
            str(PROD_DIR / "nodes/icsprout55/w4_chimera_sram_ics55.sv"),
            str(PROD_DIR / "nodes/icsprout55/w4_tile_l0_data_ics55.sv"),
            "rtl/core/lsu_cache/mosaic_ztso_snoop.sv", "rtl/core/backend/mosaic_core.sv",
            str(PROD_DIR / "rtl/w4_chimera_mpu_top.sv"),
        ], log_path=d / "elab.log")

        mods, cells, counts = {}, defaultdict(list), defaultdict(Counter)
        with (area_dir / "Vw4_chimera_mpu_top.tree.json").open(encoding="utf-8") as fh:
            mod = None
            for line in fh:
                if '"type":"MODULE"' in line:
                    m = re.search(r'^  \{"type":"MODULE","name":"([^"]+)".*?"origName":"([^"]+)"', line)
                    if m:
                        mod = m.group(1)
                        mods[mod] = m.group(2)
                elif '"type":"CELL"' in line and mod is not None:
                    c = re.search(r'"type":"CELL","name":"([^"]+)".*?"modName":"([^"]+)"', line)
                    if c:
                        cells[mod].append((c.group(1), c.group(2)))

        def visit(mname: str, path: str) -> None:
            orig = mods.get(mname, mname)
            if orig.startswith("ics55_ecos_sram_"):
                grp = next((g for g in ("u_icache_path", "u_dcache_path", "u_cvm_fe") if g in path), "tile_l0")
                counts[grp][orig] += 1
                return
            for ch, un in cells[mname]:
                visit(un, path + "." + ch)

        visit("w4_chimera_mpu_top", "")
        n_l1 = counts["u_icache_path"] + counts["u_dcache_path"]
        l1_mm2 = sum(bare_area_um2[k] * v for k, v in n_l1.items()) / 1e6
        positive[cfg["id"]] = {
            "l1i_macros": sum(counts["u_icache_path"].values()),
            "l1d_macros": sum(counts["u_dcache_path"].values()),
            "tile_l0_macros": sum(counts["tile_l0"].values()),
            "chimera_macros": sum(counts["u_cvm_fe"].values()),
            "l1_macros": sum(n_l1.values()),
            "total_macros": sum(sum(c.values()) for c in counts.values()),
            "l1_bare_mm2": round(l1_mm2, 6),
            "by_hierarchy": {k: dict(v) for k, v in counts.items()},
        }
        print(
            f"  [ELAB POS] {cfg['id']:14s}: total={positive[cfg['id']]['total_macros']} "
            f"(I={positive[cfg['id']]['l1i_macros']}, D={positive[cfg['id']]['l1d_macros']}, "
            f"L0={positive[cfg['id']]['tile_l0_macros']}, CVM={positive[cfg['id']]['chimera_macros']}) "
            f"L1_bare={positive[cfg['id']]['l1_bare_mm2']:.5f} mm^2"
        )

    base_mm2 = positive["I64_D64"]["l1_bare_mm2"]
    for cid, entry in positive.items():
        entry["delta_l1_bare_mm2"] = round(entry["l1_bare_mm2"] - base_mm2, 6)

    # Negative elaboration test: 128-set 4-way with USE_ICS55_HARD_SRAM=1 MUST fail fast!
    neg_dir = elab_dir / "neg_128x4"
    if neg_dir.exists():
        shutil.rmtree(neg_dir)
    neg_dir.mkdir(parents=True)
    ref_sku = neg_dir / "ref"
    run_cmd(["python3", "-B", str(PROD_DIR / "scripts/gen_product_manifest.py"),
             "--sku", "W4_STD_PROD", "--out", str(ref_sku)])
    g = json.loads((ref_sku / "manifest.json").read_text(encoding="utf-8"))["geometry"]
    g["caches"].update(l1i_sets=128, l1i_ways=4, l1d_sets=128, l1d_ways=4)
    ov_cfg = neg_dir / "config"
    shutil.copytree(REPO_ROOT / "config", ov_cfg)
    (ov_cfg / "geometry/p3.json").write_text(json.dumps(g, indent=2) + "\n", encoding="utf-8")
    neg_sku = neg_dir / "sku"
    run_cmd(["python3", "-B", "tools/gen_manifest.py", "--profile", "p3",
             "--config-root", str(ov_cfg), "--out", str(neg_sku)])

    neg_v = run_cmd([
        "verilator", "--json-only", "--timing", "-Wno-fatal", "-Wno-lint",
        "-Wno-SPECIFYIGN", "-Wno-BLKSEQ", "-Wno-WIDTH", "-Wno-UNOPTFLAT",
        "-Wno-INITIALDLY", "-Wno-SYNCASYNCNET", "-Wno-MULTIDRIVEN", "-Wno-TIMESCALEMOD",
        "-Wno-DECLFILENAME", "-Wno-VARHIDDEN", "-DNO_MESSAGE", "-DW4_DEFAULT_SKU_STD_PROD",
        "-GUSE_ICS55_HARD_SRAM=1", "-GENABLE_TILE_L0=1",
        f"-I{neg_sku}/rtl", "-Irtl/common", "-Irtl/core", f"-I{PROD_DIR}/rtl",
        f"-I{PROD_DIR}/nodes/icsprout55",
        "-y", "rtl/core", "-y", "rtl/common", "-y", str(PROD_DIR / "nodes/icsprout55"),
        str(PROD_DIR / "verify/mosaic_core_lint.vlt"),
        "--top-module", "w4_chimera_mpu_top", "--Mdir", str(neg_dir / "v_obj"),
        *models,
        "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv",
        str(PROD_DIR / "rtl/w4_chimera_mpu_pkg.sv"),
        str(PROD_DIR / "nodes/icsprout55/w4_sram_1rw_ics55.sv"),
        str(PROD_DIR / "nodes/icsprout55/w4_chimera_sram_ics55.sv"),
        str(PROD_DIR / "nodes/icsprout55/w4_tile_l0_data_ics55.sv"),
        "rtl/core/lsu_cache/mosaic_ztso_snoop.sv", "rtl/core/backend/mosaic_core.sv",
        str(PROD_DIR / "rtl/w4_chimera_mpu_top.sv"),
    ], log_path=neg_dir / "verilator_neg.log", check=False)

    if neg_v.returncode == 0:
        raise RuntimeError("NEGATIVE TEST FAILED: 128-set 4-way elaborated with rc=0!")
    has_mshr_err = "mosaic_mshr: USE_ICS55_HARD_SRAM=1 forbids silent" in neg_v.stdout
    has_bank_err = "mosaic_cache_bank: USE_ICS55_HARD_SRAM=1 forbids silent" in neg_v.stdout
    if not (has_mshr_err and has_bank_err):
        raise RuntimeError("Negative elaboration failed without both expected guard diagnostics!")
    print(f"  [ELAB NEG VERILATOR PASS] 128-set 4-way rejected fast (rc={neg_v.returncode}, both L1I & L1D guards fired)")

    # Yosys read_slang positive (256x4, 256x2) & negative (128x4) on mosaic_mshr & mosaic_cache_bank
    stub_v = elab_dir / "ics55_stubs.sv"
    stub_v.write_text("""
(* blackbox *) module ics55_ecos_sram_256x128_m4 (input logic CLK, CEB, GWEB, input logic [127:0] WEB, input logic [7:0] A, input logic [127:0] D, output logic [127:0] Q, input logic MARE, input logic [3:0] MAR); endmodule
(* blackbox *) module ics55_ecos_sram_256x64_m4_ww (input logic CLK, CEB, GWEB, input logic [7:0] A, input logic [63:0] D, output logic [63:0] Q, input logic MARE, input logic [3:0] MAR); endmodule
(* blackbox *) module ics55_ecos_sram_128x64_m4_vt2 (input logic CLK, CEB, GWEB, input logic [63:0] WEB, input logic [6:0] A, input logic [63:0] D, output logic [63:0] Q, input logic MARE, input logic [3:0] MAR); endmodule
(* blackbox *) module ics55_ecos_sram_128x32_m4_ww (input logic CLK, CEB, GWEB, input logic [6:0] A, input logic [31:0] D, output logic [31:0] Q, input logic MARE, input logic [3:0] MAR); endmodule
(* blackbox *) module ics55_ecos_sram_512x64_m4 (input logic CLK, CEB, GWEB, input logic [63:0] WEB, input logic [8:0] A, input logic [63:0] D, output logic [63:0] Q, input logic MARE, input logic [3:0] MAR); endmodule
(* blackbox *) module ics55_ecos_sram_256x32_m4_lp (input logic CLK, CEB, GWEB, input logic [31:0] WEB, input logic [7:0] A, input logic [31:0] D, output logic [31:0] Q, input logic MARE, input logic [3:0] MAR, input logic PWD, RET, NAP, output logic PRDYB); endmodule
""", encoding="utf-8")

    slang_results = {}
    slang_matrix = [
        ("mshr_256x4_hard1", "mosaic_mshr",       "-GCPU_DATA_WIDTH=64 -GLINE_BYTES=64 -GSETS=256 -GWAYS=4 -GADDR_WIDTH=64 -GSYNC_TAG_EN=1 -GUSE_ICS55_HARD_SRAM=1", "rtl/core/lsu_cache/mosaic_mshr.sv",       True),
        ("mshr_256x2_hard1", "mosaic_mshr",       "-GCPU_DATA_WIDTH=64 -GLINE_BYTES=64 -GSETS=256 -GWAYS=2 -GADDR_WIDTH=64 -GSYNC_TAG_EN=1 -GUSE_ICS55_HARD_SRAM=1", "rtl/core/lsu_cache/mosaic_mshr.sv",       True),
        ("mshr_128x4_hard1", "mosaic_mshr",       "-GCPU_DATA_WIDTH=64 -GLINE_BYTES=64 -GSETS=128 -GWAYS=4 -GADDR_WIDTH=64 -GSYNC_TAG_EN=1 -GUSE_ICS55_HARD_SRAM=1", "rtl/core/lsu_cache/mosaic_mshr.sv",       False),
        ("bank_128x4_hard1", "mosaic_cache_bank", "-GCPU_DATA_WIDTH=64 -GLINE_BYTES=64 -GBANK_SETS=128 -GWAYS=4 -GADDR_WIDTH=64 -GUSE_ICS55_HARD_SRAM=1",           "rtl/core/lsu_cache/mosaic_cache_bank.sv", True),
        ("bank_128x2_hard1", "mosaic_cache_bank", "-GCPU_DATA_WIDTH=64 -GLINE_BYTES=64 -GBANK_SETS=128 -GWAYS=2 -GADDR_WIDTH=64 -GUSE_ICS55_HARD_SRAM=1",           "rtl/core/lsu_cache/mosaic_cache_bank.sv", True),
        ("bank_64x4_hard1",  "mosaic_cache_bank", "-GCPU_DATA_WIDTH=64 -GLINE_BYTES=64 -GBANK_SETS=64  -GWAYS=4 -GADDR_WIDTH=64 -GUSE_ICS55_HARD_SRAM=1",           "rtl/core/lsu_cache/mosaic_cache_bank.sv", False),
    ]
    for cname, mod, params, svf, expect_ok in slang_matrix:
        ys = (
            f"read_slang --std 1800-2017 --single-unit --libraries-inherit-macros --keep-hierarchy "
            f"--no-implicit-memories --unroll-limit=65536 -DSYNTHESIS -DICS55_SRAM_STUB "
            f"-Irtl/core -Irtl/common -I{PROD_DIR}/nodes/icsprout55 {params} "
            f"{stub_v} {PROD_DIR}/nodes/icsprout55/w4_sram_1rw_ics55.sv {svf}; "
            f"hierarchy -check -top {mod}; proc; "
            f"select -assert-none t:\\$dlatch t:\\$adlatch t:\\$dlatchsr t:\\$div t:\\$mod t:\\$divfloor t:\\$modfloor;"
        )
        r = run_cmd([YOSYS_BIN, "-q", "-m", SLANG_SO, "-p", ys], log_path=elab_dir / f"slang_{cname}.log", check=False)
        ok = (r.returncode == 0) == expect_ok
        slang_results[cname] = {"rc": r.returncode, "expect_ok": expect_ok, "pass": ok}
        if not ok:
            raise RuntimeError(f"Yosys slang test {cname} failed: rc={r.returncode} expect_ok={expect_ok}")
        print(f"  [YOSYS SLANG PASS] {cname:20s}: rc={r.returncode} expect_ok={expect_ok}")

    out = {
        "positive_elaboration": positive,
        "negative_verilator_128x4": {
            "rc": neg_v.returncode,
            "mshr_guard_fired": has_mshr_err,
            "cache_bank_guard_fired": has_bank_err,
            "pass": (neg_v.returncode != 0) and has_mshr_err and has_bank_err,
        },
        "yosys_slang_matrix": slang_results,
    }
    (elab_dir / "elab_summary.json").write_text(json.dumps(out, indent=2) + "\n", encoding="utf-8")
    return out


# ---------------------------------------------------------------------------
# Shootout Simulation Builder & Runner
# ---------------------------------------------------------------------------

def build_shootout_bin(cfg: dict, jobs: int) -> pathlib.Path:
    sim_dir = BUILD_ROOT / "shootout" / cfg["id"]
    mdir = sim_dir / "obj"
    bin_path = mdir / f"sim_{cfg['id']}"
    tb_src = REPO_ROOT / "archive/sim_prototypes/tb_w27_272a_w4_l1_shootout.cpp"
    if bin_path.is_file() and bin_path.stat().st_mtime >= tb_src.stat().st_mtime:
        return bin_path
    sku_dir = gen_sku_dir(cfg, sim_dir)
    obs_vlt = write_obs_vlt(BUILD_ROOT / "obs.vlt")
    run_cmd([
        "verilator", "--cc", "--exe", "--build",
        "-j", str(jobs), "--build-jobs", str(jobs),
        "--output-split", "18000", "--output-split-cfuncs", "500",
        "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0",
        "-Wno-fatal", "-Wno-DECLFILENAME", "-Wno-VARHIDDEN",
        "-DW4_DEFAULT_SKU_STD_PROD",
        "-GENABLE_TILE_L0=0", "-GENABLE_TMA_PMU=1", "-GUSE_ICS55_HARD_SRAM=0",
        f"-I{sku_dir}/rtl", "-Irtl/common", "-Irtl/core", f"-I{PROD_DIR}/rtl",
        "-y", "rtl/core", "-y", "rtl/common", "-y", str(PROD_DIR / "rtl"),
        str(PROD_DIR / "verify/mosaic_core_lint.vlt"), str(obs_vlt),
        "-CFLAGS", f"-O1 -std=c++17 -I{REPO_ROOT / 'sim/tb'}",
        "--top-module", "w4_chimera_mpu_top", "--Mdir", str(mdir), "-o", f"sim_{cfg['id']}",
        "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv",
        str(PROD_DIR / "rtl/w4_chimera_mpu_pkg.sv"),
        "rtl/core/lsu_cache/mosaic_ztso_snoop.sv", "rtl/core/backend/mosaic_core.sv",
        str(PROD_DIR / "rtl/w4_chimera_mpu_top.sv"),
        str(REPO_ROOT / "archive/sim_prototypes/tb_w27_272a_w4_l1_shootout.cpp"),
    ], log_path=sim_dir / "build.log")
    return bin_path


def run_shootout_suite(bench_manifest: dict, jobs: int) -> dict:
    benches = bench_manifest["benchmarks"]
    bench_args_all = [
        tok
        for b in benches
        for tok in ("--bench", f"{b['name']}={b['elf']}:{','.join(b['golden_sig'])}")
    ]
    key_lat40_names = {
        "coremark_perf_rva23",
        "general_stress_rv64gcv",
        "ifoot_48k",
        "ifoot_64k",
        "interp_48k_jalr",
        "ctx_switch_4x12k",
        "d_reuse_48k",
        "d_reuse_64k",
        "d_conflict_3way_12k",
        "d_conflict_4way_16k",
    }
    bench_args_lat40 = [
        tok
        for b in benches if b["name"] in key_lat40_names
        for tok in ("--bench", f"{b['name']}={b['elf']}:{','.join(b['golden_sig'])}")
    ]
    # Realistic L2-burst first-beat latency=18 on I-cache refill for I-footprint + interpreter + ctx_switch
    icache_l2_names = {
        "coremark_perf_rva23",
        "general_stress_rv64gcv",
        "ifoot_16k",
        "ifoot_32k",
        "ifoot_48k",
        "ifoot_64k",
        "ifoot_128k",
        "ifoot_256k",
        "interp_48k_jalr",
        "ctx_switch_4x12k",
    }
    bench_args_l2i = [
        tok
        for b in benches if b["name"] in icache_l2_names
        for tok in ("--bench", f"{b['name']}={b['elf']}:{','.join(b['golden_sig'])}")
    ]

    results = {"lat18_canonical": {}, "lat40_dmem_sens": {}, "lat18_l2_iburst_sens": {}}
    bins = {}
    for cfg in L1_CONFIGS:
        cid = cfg["id"]
        print(f"=== Ensuring shootout binary for {cid} ===", flush=True)
        bins[cid] = build_shootout_bin(cfg, jobs)

    tasks = []
    for cfg in L1_CONFIGS:
        cid = cfg["id"]
        sim_bin = bins[cid]
        tasks.append((
            "lat18_canonical", cid,
            [str(sim_bin), "--label", cid, "--dmem-latency", "18", "--imem-latency", "1",
             "--json-out", str(BUILD_ROOT / "shootout" / f"{cid}_lat18.json"), *bench_args_all],
            BUILD_ROOT / "shootout" / f"{cid}_lat18.json",
            BUILD_ROOT / "shootout" / f"{cid}_lat18.log",
        ))
        tasks.append((
            "lat40_dmem_sens", cid,
            [str(sim_bin), "--label", f"{cid}_lat40", "--dmem-latency", "40", "--imem-latency", "1",
             "--json-out", str(BUILD_ROOT / "shootout" / f"{cid}_lat40.json"), *bench_args_lat40],
            BUILD_ROOT / "shootout" / f"{cid}_lat40.json",
            BUILD_ROOT / "shootout" / f"{cid}_lat40.log",
        ))
        tasks.append((
            "lat18_l2_iburst_sens", cid,
            [str(sim_bin), "--label", f"{cid}_l2iburst", "--dmem-latency", "18",
             "--imem-latency", "1", "--imem-line-first-lat", "18",
             "--json-out", str(BUILD_ROOT / "shootout" / f"{cid}_l2iburst.json"), *bench_args_l2i],
            BUILD_ROOT / "shootout" / f"{cid}_l2iburst.json",
            BUILD_ROOT / "shootout" / f"{cid}_l2iburst.log",
        ))

    def _run_one(item):
        bucket, cid, argv, jpath, lpath = item
        r = run_cmd(argv, log_path=lpath)
        return bucket, cid, jpath, r.stdout

    max_sim_workers = min(5, len(tasks))
    print(f"=== Executing {len(tasks)} shootout runs with {max_sim_workers} parallel workers ===", flush=True)
    with ThreadPoolExecutor(max_workers=max_sim_workers) as pool:
        futs = [pool.submit(_run_one, t) for t in tasks]
        for fut in as_completed(futs):
            bucket, cid, jpath, out = fut.result()
            print(f"--- DONE {bucket} / {cid} ---\n{out}", flush=True)
            results[bucket][cid] = json.loads(jpath.read_text(encoding="utf-8"))

    (BUILD_ROOT / "shootout/shootout_all.json").write_text(
        json.dumps(results, indent=2) + "\n", encoding="utf-8"
    )
    return results


# ---------------------------------------------------------------------------
# Real ICsprout55 Vendor `.v` SRAM Simulation (CoreMark + general_stress)
# ---------------------------------------------------------------------------

def build_vendor_sram_bin(cfg: dict, hard_sram: int, jobs: int) -> pathlib.Path:
    tag = f"{cfg['id']}_hard{hard_sram}"
    vdir = BUILD_ROOT / "vendor_sram" / tag
    mdir = vdir / "obj"
    bin_path = mdir / f"sim_{tag}"
    tb_src = REPO_ROOT / "archive/sim_prototypes/tb_w27_272a_vendor_sram.cpp"
    if bin_path.is_file() and bin_path.stat().st_mtime >= tb_src.stat().st_mtime:
        return bin_path
    sku_dir = gen_sku_dir(cfg, vdir)
    obs_vlt = write_obs_vlt(BUILD_ROOT / "obs.vlt")
    models = ics55_model_paths() if hard_sram == 1 else []
    run_cmd([
        "verilator", "--cc", "--exe", "--build", "--timing",
        "-j", str(jobs), "--build-jobs", str(jobs),
        "--output-split", "15000", "--output-split-cfuncs", "500",
        "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0",
        "-Wno-lint", "-Wno-SPECIFYIGN", "-Wno-BLKSEQ", "-Wno-WIDTH", "-Wno-UNOPTFLAT",
        "-Wno-INITIALDLY", "-Wno-SYNCASYNCNET", "-Wno-MULTIDRIVEN", "-Wno-TIMESCALEMOD",
        "-Wno-DECLFILENAME", "-Wno-VARHIDDEN",
        "-DNO_MESSAGE", "-DW4_DEFAULT_SKU_STD_PROD",
        f"-GUSE_ICS55_HARD_SRAM={hard_sram}", "-GENABLE_TILE_L0=1", "-GENABLE_TMA_PMU=1",
        f"-I{sku_dir}/rtl", "-Irtl/common", "-Irtl/core", f"-I{PROD_DIR}/rtl",
        f"-I{PROD_DIR}/nodes/icsprout55",
        "-y", "rtl/core", "-y", "rtl/common", "-y", str(PROD_DIR / "nodes/icsprout55"),
        str(PROD_DIR / "verify/mosaic_core_lint.vlt"), str(obs_vlt),
        "-CFLAGS", f"-O1 -std=c++17 -I{REPO_ROOT / 'sim/tb'}",
        "--top-module", "w4_chimera_mpu_top", "--Mdir", str(mdir), "-o", f"sim_{tag}",
        *models,
        "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv",
        str(PROD_DIR / "rtl/w4_chimera_mpu_pkg.sv"),
        str(PROD_DIR / "nodes/icsprout55/w4_sram_1rw_ics55.sv"),
        str(PROD_DIR / "nodes/icsprout55/w4_chimera_sram_ics55.sv"),
        str(PROD_DIR / "nodes/icsprout55/w4_tile_l0_data_ics55.sv"),
        "rtl/core/lsu_cache/mosaic_ztso_snoop.sv", "rtl/core/backend/mosaic_core.sv",
        str(PROD_DIR / "rtl/w4_chimera_mpu_top.sv"),
        str(REPO_ROOT / "archive/sim_prototypes/tb_w27_272a_vendor_sram.cpp"),
    ], log_path=vdir / "build.log")
    return mdir / f"sim_{tag}"


def run_vendor_sram_proof(bench_manifest: dict, jobs: int) -> dict:
    target_names = ("coremark_perf_rva23", "general_stress_rv64gcv")
    benches = [b for b in bench_manifest["benchmarks"] if b["name"] in target_names]
    bench_args = [
        tok
        for b in benches
        for tok in ("--bench", f"{b['name']}={b['elf']}:{','.join(b['golden_sig'])}")
    ]
    summary = {"verdict": "PASS", "configs": {}}
    v_tasks = []
    for cfg in L1_CONFIGS:
        cid = cfg["id"]
        print(f"=== Ensuring Vendor ICsprout55 SRAM binaries for {cid} ===", flush=True)
        bin_h1 = build_vendor_sram_bin(cfg, 1, jobs)
        bin_h0 = build_vendor_sram_bin(cfg, 0, jobs)
        v_tasks.append((cid, 1, bin_h1, BUILD_ROOT / "vendor_sram" / f"{cid}_hard1.json", BUILD_ROOT / "vendor_sram" / f"{cid}_hard1.log"))
        v_tasks.append((cid, 0, bin_h0, BUILD_ROOT / "vendor_sram" / f"{cid}_behav0.json", BUILD_ROOT / "vendor_sram" / f"{cid}_behav0.log"))

    def _run_v(item):
        cid, h, bpath, jpath, lpath = item
        lbl = f"{cid}_HARD1" if h == 1 else f"{cid}_BEHAV0"
        r = run_cmd([str(bpath), "--label", lbl, "--dmem-latency", "18",
                     "--json-out", str(jpath), *bench_args], log_path=lpath)
        return cid, h, r.stdout

    print(f"=== Running {len(v_tasks)} vendor-SRAM simulations in parallel (max 4) ===", flush=True)
    with ThreadPoolExecutor(max_workers=4) as pool:
        futs = [pool.submit(_run_v, t) for t in v_tasks]
        for fut in as_completed(futs):
            cid, h, out = fut.result()
            print(f"--- DONE vendor {cid} hard={h} ---\n{out}", flush=True)

    for cfg in L1_CONFIGS:
        cid = cfg["id"]
        j1 = BUILD_ROOT / "vendor_sram" / f"{cid}_hard1.json"
        j0 = BUILD_ROOT / "vendor_sram" / f"{cid}_behav0.json"
        d1 = json.loads(j1.read_text(encoding="utf-8"))
        d0 = json.loads(j0.read_text(encoding="utf-8"))
        pair_checks = {}
        for x1, x0 in zip(d1["runs"], d0["runs"], strict=True):
            assert x1["bench"] == x0["bench"]
            bit_exact = (
                x1["sig_ok"] and x0["sig_ok"] and x1["win_ok"] and x0["win_ok"]
                and x1["sig"] == x0["sig"]
                and x1["timed_instret"] == x0["timed_instret"]
                and x1["commits"] == x0["commits"]
            )
            timed_cyc_exact = (
                x1["start_mcycle"] == x0["start_mcycle"]
                and x1["end_mcycle"] == x0["end_mcycle"]
                and x1["timed_cycles"] == x0["timed_cycles"]
                and x1["legacy_tma"] == x0["legacy_tma"]
                and x1["diag_pmu"] == x0["diag_pmu"]
            )
            full_sim_exact = (
                x1["sim_cycles"] == x0["sim_cycles"]
                and x1["l0_hits"] == x0["l0_hits"]
            )
            if not (bit_exact and timed_cyc_exact):
                summary["verdict"] = "FAIL"
            pair_checks[x1["bench"]] = {
                "bit_exact": bit_exact,
                "timed_window_cycle_exact": timed_cyc_exact,
                "full_sim_cycle_exact": full_sim_exact,
                "start_mcycle": x1["start_mcycle"],
                "end_mcycle": x1["end_mcycle"],
                "hard1_timed_cycles": x1["timed_cycles"],
                "behav0_timed_cycles": x0["timed_cycles"],
                "hard1_sim_cycles": x1["sim_cycles"],
                "behav0_sim_cycles": x0["sim_cycles"],
                "post_timer_sim_cycle_delta": x1["sim_cycles"] - x0["sim_cycles"],
                "timed_instret": x1["timed_instret"],
                "commits": x1["commits"],
                "hard1_l0_hits": x1["l0_hits"],
                "behav0_l0_hits": x0["l0_hits"],
                "sig": x1["sig"],
            }
            print(
                f"  [VENDOR MATCH] {cid:12s} {x1['bench']:24s}: "
                f"bit_exact={bit_exact} timed_cyc_exact={timed_cyc_exact} "
                f"timed_cyc={x1['timed_cycles']} (behav={x0['timed_cycles']}) "
                f"sim_cyc={x1['sim_cycles']} (behav={x0['sim_cycles']}, delta={x1['sim_cycles']-x0['sim_cycles']:+d}) "
                f"l0_hits={x1['l0_hits']} (behav={x0['l0_hits']})"
            )
        summary["configs"][cid] = pair_checks

    (BUILD_ROOT / "vendor_sram/vendor_sram_summary.json").write_text(
        json.dumps(summary, indent=2) + "\n", encoding="utf-8"
    )
    if summary["verdict"] != "PASS":
        raise RuntimeError("Vendor SRAM bit-exact / cycle-exact equivalence check FAILED!")
    return summary


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--phase", choices=("bench", "elab", "shootout", "vendor", "all"), default="all")
    ap.add_argument("-j", "--jobs", type=int, default=3)
    args = ap.parse_args()

    BUILD_ROOT.mkdir(parents=True, exist_ok=True)
    bench_manifest_path = BUILD_ROOT / "benches/bench_manifest.json"

    if args.phase in ("bench", "all"):
        print("=== Phase 1: Building & Spike-Verifying 20-Benchmark Matrix ===")
        bench_manifest = build_all_benchmarks()
    elif bench_manifest_path.is_file():
        bench_manifest = json.loads(bench_manifest_path.read_text(encoding="utf-8"))
    else:
        bench_manifest = build_all_benchmarks()

    if args.phase in ("elab", "all"):
        print("=== Phase 2: Hard-SRAM Positive & Negative Elaboration Guard Proof ===")
        run_elaboration_proof()

    if args.phase in ("shootout", "all"):
        print("=== Phase 3: Extended Working-Set Shootout (I64/D64 vs I32/D64 vs I32/D32 2-way) ===")
        run_shootout_suite(bench_manifest, args.jobs)

    if args.phase in ("vendor", "all"):
        print("=== Phase 4: Real ICsprout55 Vendor `.v` SRAM Core Simulation ===")
        run_vendor_sram_proof(bench_manifest, args.jobs)

    print("ALL REQUESTED PHASES COMPLETED SUCCESSFULLY.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
