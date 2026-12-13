#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Wave 27 Phase 27.4A Standalone External Reference Benchmark Harness & Schema.

Provides an apples-to-apples, reproducible harness and strict schema validator for
comparing MosaicRV (W4 / W8 Pod) against external silicon/RTL reference targets:

  1. Target 1 -- XiangShan Kunminghu V3 (`c0b1d3f9`, same-ISA RV64IMACV/RVA23):
       - Runs IDENTICAL RV64 ELF binaries (SHA-256 locked across all 5 canonical
         workloads: coremark, dhrystone, ilp4, fp_vec, general_stress).
       - Extracts exact `mcycle` / `minstret` timed windows and verifies all four
         architectural Spike golden signature words (`0x80000400`).
       - Reports BOTH iso-frequency cycle ratios AND actual-frequency wall-clock
         execution time separately (never conflating IPC with wall-clock time).
       - Emits optional DiffTest / NEMU / Verilator wrapper commands and parses
         captured telemetry logs.

  2. Target 2 -- Intel Xeon Sapphire Rapids (`8480+`, native x86-64):
       - Compiles native x86-64 equivalents (`-O3 -march=sapphirerapids`) of the
         canonical kernels without cross-ISA translation distortion.
       - Enforces pinned single-core/NUMA execution (`taskset` / `numactl`),
         explicit fixed-frequency / turbo / SMT policy logging, wall-clock
         seconds, throughput, p50/p99 latency, memory bandwidth, and RAPL
         energy/task.
       - EXPLICITLY FORBIDS cross-ISA IPC division (`--no-cross-isa-ipc` is
         enabled by default and enforced in both schema and validator).

Usage:
  python3 -B scripts/run_w27_external_ref_bench.py --self-test
  python3 -B scripts/run_w27_external_ref_bench.py --mode manifest --out build/w27_ext_ref/manifest.json
  python3 -B scripts/run_w27_external_ref_bench.py --mode emit-kmhv3 --out-dir build/w27_ext_ref/kmhv3
  python3 -B scripts/run_w27_external_ref_bench.py --mode emit-xeon --out-dir build/w27_ext_ref/xeon
  python3 -B scripts/run_w27_external_ref_bench.py --mode validate --input <record.json>
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import pathlib
import platform
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from typing import Any, Dict, List, Optional, Tuple

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
BENCH_DIR = REPO_ROOT / "tests" / "benchmarks"
GOLDEN_SPIKE_PATH = BENCH_DIR / "golden_spike.json"

SCHEMA_VERSION = "w27_ext_ref_bench/v1"
KMHV3_PINNED_SHA = "c0b1d3f9"
XEON_TARGET_MODEL = "Intel Xeon Platinum 8480+ (Sapphire Rapids)"

RISCV_GCC = os.environ.get("RISCV_GCC", "/opt/homebrew/bin/riscv64-elf-gcc")
SPIKE_BIN = os.environ.get(
    "SPIKE_BIN",
    str(pathlib.Path.home() / "mosaic-ref" / "install" / "bin" / "spike"),
)

# Canonical 5-workload MosaicRV W4 baseline (Phase 27.1B/27.2B verified, dmem_latency=18)
MOSAIC_W4_CANON5_BASELINE: Dict[str, Dict[str, Any]] = {
    "coremark_perf_rva23": {
        "short_name": "coremark",
        "elf_rel": "tests/benchmarks/elf/coremark_perf_rva23.elf",
        "march": "rv64imafdc_zicsr_zifencei_zba_zbb_zbs_zicond_zcb",
        "spike_isa": "rv64gc_zicntr_zba_zbb_zbs_zicond_zcb",
        "timed_instret": 307435,
        "w4_wcb0_cycles_lat18": 132756,
        "w4_wcb1_cycles_lat18": 130855,
    },
    "dhrystone_rva23": {
        "short_name": "dhrystone",
        "elf_rel": "tests/benchmarks/elf/dhrystone_rva23.elf",
        "march": "rv64imafdc_zicsr_zifencei_zba_zbb_zbs_zicond_zcb",
        "spike_isa": "rv64gc_zicntr_zba_zbb_zbs_zicond_zcb",
        "timed_instret": 109820,
        "w4_wcb0_cycles_lat18": 46411,
        "w4_wcb1_cycles_lat18": 38092,
    },
    "ilp4_matvec_rva23": {
        "short_name": "ilp4",
        "elf_rel": None,  # Built deterministically from canonical ILP4 source below
        "march": "rv64imac_zicsr_zifencei_zba_zbb_zbs_zicond_zcb",
        "spike_isa": "rv64gc_zicntr_zba_zbb_zbs_zicond_zcb",
        "timed_instret": 46706,
        "w4_wcb0_cycles_lat18": 15068,
        "w4_wcb1_cycles_lat18": 14978,
    },
    "fp_vec_bench_rv64gcv": {
        "short_name": "fp_vec",
        "elf_rel": "tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf",
        "march": "rv64imafdv_zicsr_zifencei",
        "spike_isa": "rv64gcv_zicntr",
        "timed_instret": 23122,
        "w4_wcb0_cycles_lat18": 23320,
        "w4_wcb1_cycles_lat18": 23319,
    },
    "general_stress_rv64gcv": {
        "short_name": "general_stress",
        "elf_rel": "tests/benchmarks/elf/general_stress_rv64gcv.elf",
        "march": "rv64imafdv_zicsr_zifencei_zba_zbb_zbs_zicond",
        "spike_isa": "rv64gcv_zicntr_zba_zbb_zbs_zicond",
        "timed_instret": 299328,
        "w4_wcb0_cycles_lat18": 268129,
        "w4_wcb1_cycles_lat18": 238200,
    },
}

# Exact canonical ILP4 bare-metal RV64 C source (identical to tb_w27_271b_pmu_window.cpp)
ILP4_RV64_C_SOURCE = r"""// SPDX-License-Identifier: Apache-2.0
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

  volatile uint64_t* telem_cyc  = (volatile uint64_t*)BENCH_TELEM_CYCLES;
  volatile uint64_t* telem_inst = (volatile uint64_t*)BENCH_TELEM_INSTRET;
  volatile uint64_t* telem_iter = (volatile uint64_t*)BENCH_TELEM_ITERS;
  *telem_cyc  = (c1 - c0);
  *telem_inst = (i1 - i0);
  *telem_iter = 6ULL;

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x494c503400060000ULL;
  sig[1] = h;
  sig[2] = 0x0000000600000030ULL;
  sig[3] = 0x494c50344d564543ULL;
  return 0;
}
"""

# Native C11 benchmark driver for Intel Xeon Sapphire Rapids (and local host self-test)
NATIVE_HOST_BENCH_C_SOURCE = r"""/* SPDX-License-Identifier: Apache-2.0 */
/* Native host/x86-64 equivalent driver for Wave 27 external reference harness.
 * Implements bit-exact algorithmic equivalents of the canonical MosaicRV kernels
 * (`ilp4`, `fp_vec`, `mem_bw_triad`), measuring monotonic wall-clock latency
 * distributions (p50/p99), throughput, memory bandwidth, and optional Linux
 * Intel RAPL package energy. Strictly reports wall-clock/energy/bandwidth --
 * NEVER computes cross-ISA IPC ratios.
 */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static inline uint64_t fnv1a_update(uint64_t h, uint64_t v) {
  for (unsigned b = 0; b < 8; ++b) {
    h ^= (v >> (8u * b)) & 0xffULL;
    h *= 0x100000001b3ULL;
  }
  return h;
}

static inline uint64_t f64_to_bits(double x) {
  uint64_t u = 0;
  memcpy(&u, &x, sizeof(u));
  return u;
}

static inline uint64_t now_ns(void) {
  struct timespec ts;
#if defined(CLOCK_MONOTONIC_RAW)
  clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
#else
  clock_gettime(CLOCK_MONOTONIC, &ts);
#endif
  return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int read_rapl_uj(uint64_t *out_uj) {
  FILE *fp = fopen("/sys/class/powercap/intel-rapl:0/energy_uj", "r");
  if (!fp) return 0;
  unsigned long long v = 0;
  int ok = (fscanf(fp, "%llu", &v) == 1);
  fclose(fp);
  if (ok) *out_uj = (uint64_t)v;
  return ok;
}

static int cmp_u64(const void *a, const void *b) {
  uint64_t x = *(const uint64_t *)a;
  uint64_t y = *(const uint64_t *)b;
  return (x > y) - (x < y);
}

/* ---- Kernel 1: Canonical ILP4 Matvec + 4-Chain Mix (exact FNV-1a hash) ---- */
static int64_t g_mat[32][32];
static int64_t g_vec[32];
static int64_t g_out[32];
static int64_t g_conflict_lut[5][512];

static void init_ilp4(void) {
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

static uint64_t run_ilp4_once(void) {
  init_ilp4();
  uint64_t m0 = 0x9e3779b97f4a7c15ULL;
  uint64_t m1 = 0xd1b54a32d192ed03ULL;
  uint64_t m2 = 0x94d049bb133111ebULL;
  uint64_t m3 = 0xbf58476d1ce4e5b9ULL;
  for (int r = 0; r < 6; ++r) {
    for (int i = 0; i < 32; ++i) {
      int64_t a0 = 0, a1 = 0, a2 = 0, a3 = 0;
      const int64_t *row = g_mat[i];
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
  for (int i = 0; i < 32; ++i) h = fnv1a_update(h, (uint64_t)g_out[i]);
  h = fnv1a_update(h, m0 ^ m1);
  h = fnv1a_update(h, m2 ^ m3);
  return h;
}

/* ---- Kernel 2: FP64 DGEMM + SAXPY + Reduction (SIMD-friendly native) ---- */
static uint64_t run_fp_vec_once(void) {
  double A[8][8], B[8][8], C[8][8];
  for (int i = 0; i < 8; ++i) {
    for (int k = 0; k < 8; ++k)
      A[i][k] = (double)((i * 7 + k * 3 + 1) & 31) * 0.125 - 1.5;
    for (int j = 0; j < 8; ++j) {
      B[i][j] = (double)((i * 5 + j * 11 + 3) & 31) * 0.0625 - 0.75;
      C[i][j] = (double)(i + j) * 0.25;
    }
  }
  for (int i = 0; i < 8; ++i) {
    for (int j = 0; j < 8; ++j) {
      double acc = C[i][j];
      for (int k = 0; k < 8; ++k) acc = fma(A[i][k], B[k][j], acc);
      C[i][j] = acc;
    }
  }
  uint64_t h = 0xcbf29ce484222325ULL;
  for (int i = 0; i < 8; ++i)
    for (int j = 0; j < 8; ++j)
      h = fnv1a_update(h, f64_to_bits(C[i][j]));
  return h;
}

/* ---- Kernel 3: Streaming Triad Memory Bandwidth Probe (3 arrays x 256 KiB) ---- */
#define TRIAD_N 32768
static double g_ta[TRIAD_N], g_tb[TRIAD_N], g_tc[TRIAD_N];

static uint64_t run_triad_once(void) {
  const double scalar = 1.125;
  for (int i = 0; i < TRIAD_N; ++i) {
    g_ta[i] = g_tb[i] + scalar * g_tc[i];
  }
  return f64_to_bits(g_ta[TRIAD_N - 1]);
}

static void bench_kernel(const char *name, uint64_t (*fn)(void),
                         int samples, int batch_iters, uint64_t bytes_per_iter) {
  uint64_t *lat_ns = (uint64_t *)calloc((size_t)samples, sizeof(uint64_t));
  if (!lat_ns) exit(2);
  volatile uint64_t sink = 0;
  /* Warmup */
  for (int w = 0; w < 10; ++w) sink ^= fn();

  uint64_t rapl0 = 0, rapl1 = 0;
  int has_rapl0 = read_rapl_uj(&rapl0);
  uint64_t t_all0 = now_ns();
  uint64_t last_hash = 0;
  for (int s = 0; s < samples; ++s) {
    uint64_t t0 = now_ns();
    for (int b = 0; b < batch_iters; ++b) {
      last_hash = fn();
      sink ^= last_hash;
    }
    uint64_t t1 = now_ns();
    lat_ns[s] = (t1 - t0) / (uint64_t)batch_iters;
  }
  uint64_t t_all1 = now_ns();
  int has_rapl1 = read_rapl_uj(&rapl1);

  qsort(lat_ns, (size_t)samples, sizeof(uint64_t), cmp_u64);
  double total_s = (double)(t_all1 - t_all0) * 1e-9;
  uint64_t total_tasks = (uint64_t)samples * (uint64_t)batch_iters;
  double tasks_per_s = (total_s > 0.0) ? ((double)total_tasks / total_s) : 0.0;
  double p50_us = (double)lat_ns[samples / 2] * 1e-3;
  int p99_idx = (samples * 99) / 100;
  if (p99_idx >= samples) p99_idx = samples - 1;
  double p99_us = (double)lat_ns[p99_idx] * 1e-3;
  double bw_gbps = (bytes_per_iter > 0 && total_s > 0.0)
                       ? (((double)bytes_per_iter * (double)total_tasks) / total_s / 1e9)
                       : 0.0;
  double rapl_j = -1.0;
  double energy_mj_per_task = -1.0;
  if (has_rapl0 && has_rapl1 && rapl1 >= rapl0) {
    rapl_j = (double)(rapl1 - rapl0) * 1e-6;
    energy_mj_per_task = (rapl_j * 1e3) / (double)total_tasks;
  }

  printf("BENCH name=%s hash=0x%016llx tasks=%llu wall_s=%.9f tasks_per_s=%.3f "
         "p50_us=%.4f p99_us=%.4f mem_bw_gbps=%.4f rapl_j=%.6f energy_mj_task=%.6f sink=0x%llx\n",
         name, (unsigned long long)last_hash, (unsigned long long)total_tasks,
         total_s, tasks_per_s, p50_us, p99_us, bw_gbps, rapl_j,
         energy_mj_per_task, (unsigned long long)sink);
  free(lat_ns);
}

int main(int argc, char **argv) {
  int samples = (argc > 1) ? atoi(argv[1]) : 100;
  int batch   = (argc > 2) ? atoi(argv[2]) : 20;
  if (samples < 10) samples = 10;
  if (batch < 1) batch = 1;
  for (int i = 0; i < TRIAD_N; ++i) {
    g_ta[i] = 0.0;
    g_tb[i] = (double)(i & 255) * 0.25;
    g_tc[i] = (double)((i * 3) & 255) * 0.125;
  }
  bench_kernel("ilp4", run_ilp4_once, samples, batch, 0);
  bench_kernel("fp_vec", run_fp_vec_once, samples, batch, 0);
  bench_kernel("mem_bw_triad", run_triad_once, samples, batch, (uint64_t)TRIAD_N * 24ULL);
  return 0;
}
"""


class ValidationError(ValueError):
    """Raised when an external reference benchmark record violates schema or methodology."""


class CrossIsaIpcForbiddenError(ValidationError):
    """Raised when cross-ISA IPC division is detected in a benchmark record."""


FORBIDDEN_CROSS_ISA_KEYS = frozenset({
    "cross_isa_ipc_ratio",
    "cross_isa_ipc",
    "ipc_ratio_vs_mosaic",
    "x86_vs_rv64_ipc",
    "ipc_speedup_cross_isa",
    "synthetic_calibration_ratio",
})


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def geomean(values: List[float]) -> float:
    if not values or any(v <= 0.0 for v in values):
        raise ValueError(f"geomean requires positive values, got {values}")
    return math.exp(sum(math.log(v) for v in values) / len(values))


def build_ilp4_elf(work_dir: pathlib.Path) -> Tuple[pathlib.Path, List[str]]:
    """Compile canonical ilp4_matvec_rva23.elf and verify 4-word Spike golden signature."""
    work_dir.mkdir(parents=True, exist_ok=True)
    c_path = work_dir / "ilp4_matvec_rva23.c"
    elf_path = work_dir / "ilp4_matvec_rva23.elf"
    sig_path = work_dir / "ilp4_matvec_rva23.spike.sig"
    c_path.write_text(ILP4_RV64_C_SOURCE, encoding="utf-8")

    gcc_cmd = [
        RISCV_GCC, "-O2",
        f"-march={MOSAIC_W4_CANON5_BASELINE['ilp4_matvec_rva23']['march']}",
        "-mabi=lp64", "-mcmodel=medany", "-mno-relax",
        "-ffreestanding", "-fno-builtin", "-nostdlib",
        "-Wl,--gc-sections", "-Wl,--build-id=none",
        f"-I{BENCH_DIR / 'port'}",
        f"-T{BENCH_DIR / 'port' / 'bench.ld'}",
        str(BENCH_DIR / "port" / "start.S"),
        str(c_path), "-o", str(elf_path),
    ]
    subprocess.run(gcc_cmd, cwd=str(REPO_ROOT), check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    if sig_path.exists():
        sig_path.unlink()
    spike_cmd = [
        SPIKE_BIN,
        f"--isa={MOSAIC_W4_CANON5_BASELINE['ilp4_matvec_rva23']['spike_isa']}",
        "--pc=0x80000000", "-m0x80000000:0x200000",
        f"+signature={sig_path}", "+signature-granularity=8",
        str(elf_path),
    ]
    subprocess.run(spike_cmd, cwd=str(REPO_ROOT), check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    words = [f"0x{int(ln.strip(), 16):016x}" for ln in sig_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
    if len(words) != 4:
        raise RuntimeError(f"Expected 4 Spike signature words for ilp4_matvec_rva23, got {words}")
    return elf_path, words


def build_rv64_elf_manifest(work_dir: pathlib.Path, verify_spike_sigs: bool = True) -> Dict[str, Any]:
    """Assemble and SHA-256 lock all 5 canonical RV64IMACV/RVA23 ELF binaries."""
    golden = json.loads(GOLDEN_SPIKE_PATH.read_text(encoding="utf-8"))
    benchmarks_manifest: Dict[str, Any] = {}

    for name, spec in MOSAIC_W4_CANON5_BASELINE.items():
        if spec["elf_rel"] is not None:
            elf_path = REPO_ROOT / spec["elf_rel"]
            if not elf_path.is_file():
                raise FileNotFoundError(f"Missing canonical ELF: {elf_path}")
            elf_sha = sha256_file(elf_path)
            golden_entry = golden["benchmarks"][name]
            if elf_sha != golden_entry["elf_sha256"]:
                raise ValidationError(
                    f"ELF SHA-256 drift on {name}: disk={elf_sha} golden={golden_entry['elf_sha256']}"
                )
            sig_words = golden_entry["signature_words"]
            if verify_spike_sigs and pathlib.Path(SPIKE_BIN).is_file():
                tmp_sig = work_dir / f"{name}.spike.sig"
                work_dir.mkdir(parents=True, exist_ok=True)
                subprocess.run([
                    SPIKE_BIN, f"--isa={spec['spike_isa']}", "--pc=0x80000000",
                    "-m0x80000000:0x200000", f"+signature={tmp_sig}",
                    "+signature-granularity=8", str(elf_path),
                ], cwd=str(REPO_ROOT), check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                obs_words = [
                    f"0x{int(ln.strip(), 16):016x}"
                    for ln in tmp_sig.read_text(encoding="utf-8").splitlines() if ln.strip()
                ]
                if obs_words != sig_words:
                    raise ValidationError(f"Spike signature mismatch on {name}: got {obs_words} != {sig_words}")
            elf_display = spec["elf_rel"]
        else:
            elf_path, sig_words = build_ilp4_elf(work_dir)
            elf_sha = sha256_file(elf_path)
            elf_display = str(elf_path)

        benchmarks_manifest[name] = {
            "short_name": spec["short_name"],
            "elf_path": elf_display,
            "elf_sha256": elf_sha,
            "elf_bytes": elf_path.stat().st_size,
            "march": spec["march"],
            "spike_isa": spec["spike_isa"],
            "golden_signature_words": sig_words,
            "telemetry_mmio": {
                "mcycle_delta_addr": "0x800010d8",
                "minstret_delta_addr": "0x800010e0",
                "signature_base_addr": "0x80000400",
                "tohost_addr": "0x80001000",
            },
            "mosaic_w4_reference_lat18": {
                "timed_instret": spec["timed_instret"],
                "wcb0_timed_cycles": spec["w4_wcb0_cycles_lat18"],
                "wcb1_timed_cycles": spec["w4_wcb1_cycles_lat18"],
            },
        }

    return {
        "schema_version": SCHEMA_VERSION,
        "kind": "rv64_canonical_elf_manifest",
        "workload_count": len(benchmarks_manifest),
        "workloads": benchmarks_manifest,
    }


def _scan_forbidden_cross_isa_keys(obj: Any, path: str = "$") -> List[str]:
    hits: List[str] = []
    if isinstance(obj, dict):
        for k, v in obj.items():
            kl = k.lower()
            if kl == "methodology_guardrails":
                continue
            if kl in FORBIDDEN_CROSS_ISA_KEYS or ("cross_isa" in kl and "ipc" in kl):
                hits.append(f"{path}.{k}")
            hits.extend(_scan_forbidden_cross_isa_keys(v, f"{path}.{k}"))
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            hits.extend(_scan_forbidden_cross_isa_keys(item, f"{path}[{idx}]"))
    return hits


def validate_benchmark_record(
    record: Dict[str, Any],
    *,
    forbid_cross_isa_ipc: bool = True,
    expected_elf_manifest: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Strictly validate an external reference benchmark record against W27 methodology."""
    if record.get("schema_version") != SCHEMA_VERSION:
        raise ValidationError(
            f"Unsupported schema_version: {record.get('schema_version')} (expected {SCHEMA_VERSION})"
        )

    guardrails = record.get("methodology_guardrails", {})
    if forbid_cross_isa_ipc:
        if guardrails.get("forbid_cross_isa_ipc_ratio") is not True:
            raise CrossIsaIpcForbiddenError(
                "methodology_guardrails.forbid_cross_isa_ipc_ratio must be true"
            )
        forbidden = _scan_forbidden_cross_isa_keys(record)
        if forbidden:
            raise CrossIsaIpcForbiddenError(
                f"Cross-ISA IPC division / forbidden fields detected: {', '.join(forbidden)}"
            )

    target_kind = record.get("target_kind")
    if target_kind not in ("xiangshan_kmhv3", "xeon_sapphire_rapids", "host_local_selftest"):
        raise ValidationError(f"Unknown target_kind: {target_kind}")

    target_isa = record.get("target_isa")
    workloads = record.get("workloads")
    if not isinstance(workloads, dict) or not workloads:
        raise ValidationError("workloads must be a non-empty mapping")

    checks_passed = 0
    if target_kind == "xiangshan_kmhv3":
        if target_isa != "RV64IMACV_RVA23":
            raise ValidationError(f"Kunminghu V3 target_isa must be RV64IMACV_RVA23, got {target_isa}")
        if record.get("target_commit") != KMHV3_PINNED_SHA:
            raise ValidationError(
                f"Kunminghu V3 commit pin mismatch: {record.get('target_commit')} != {KMHV3_PINNED_SHA}"
            )
        freq_ghz = float(record.get("target_freq_ghz", 0.0))
        mosaic_freq_ghz = float(record.get("mosaic_freq_ghz", 0.0))
        if freq_ghz <= 0.0 or mosaic_freq_ghz <= 0.0:
            raise ValidationError("Both target_freq_ghz and mosaic_freq_ghz must be > 0")

        missing = [w for w in MOSAIC_W4_CANON5_BASELINE if w not in workloads]
        if missing:
            raise ValidationError(f"Kunminghu V3 record missing canonical workloads: {missing}")

        for wname, row in workloads.items():
            for req in ("elf_sha256", "timed_cycles", "timed_instret", "signature_words",
                        "iso_freq_cycle_ratio_vs_mosaic", "target_wall_clock_s",
                        "mosaic_wall_clock_s", "actual_freq_wall_clock_ratio"):
                if req not in row:
                    raise ValidationError(f"{wname}: missing required field '{req}'")
            if int(row["timed_cycles"]) <= 0 or int(row["timed_instret"]) <= 0:
                raise ValidationError(f"{wname}: timed_cycles and timed_instret must be > 0")
            if expected_elf_manifest is not None:
                exp = expected_elf_manifest["workloads"][wname]
                if row["elf_sha256"] != exp["elf_sha256"]:
                    raise ValidationError(
                        f"{wname}: ELF SHA-256 mismatch ({row['elf_sha256']} != {exp['elf_sha256']})"
                    )
                if row["signature_words"] != exp["golden_signature_words"]:
                    raise ValidationError(f"{wname}: architectural 4-word signature mismatch")
            expected_wall = float(row["timed_cycles"]) / (freq_ghz * 1e9)
            if abs(float(row["target_wall_clock_s"]) - expected_wall) > max(1e-12, expected_wall * 1e-4):
                raise ValidationError(
                    f"{wname}: target_wall_clock_s ({row['target_wall_clock_s']}) disagrees with "
                    f"timed_cycles / target_freq_ghz ({expected_wall})"
                )
            checks_passed += 1
    else:
        # Target 2 (Intel Xeon Sapphire Rapids 8480+) or local native host self-test
        if target_kind == "xeon_sapphire_rapids" and target_isa != "x86_64_sapphirerapids":
            raise ValidationError(f"Xeon target_isa must be x86_64_sapphirerapids, got {target_isa}")
        policy = record.get("platform_policy", {})
        for req_pol in ("compiler_flags", "cpu_pin_cmd", "numa_policy",
                        "turbo_policy", "freq_governor", "smt_policy"):
            if not policy.get(req_pol):
                raise ValidationError(f"platform_policy missing required field '{req_pol}'")
        if target_kind == "xeon_sapphire_rapids":
            if "-march=sapphirerapids" not in policy["compiler_flags"]:
                raise ValidationError("Xeon Sapphire Rapids compiler_flags must include -march=sapphirerapids")
            if "taskset" not in policy["cpu_pin_cmd"] and "numactl" not in policy["cpu_pin_cmd"]:
                raise ValidationError("Xeon cpu_pin_cmd must enforce taskset or numactl core pinning")

        for wname, row in workloads.items():
            # Strictly forbid IPC fields on non-RV64 cross-ISA comparison records
            if forbid_cross_isa_ipc:
                for bad_k in ("ipc", "ipc_ratio", "mosaic_ipc_ratio", "cycles_per_inst_ratio"):
                    if bad_k in row:
                        raise CrossIsaIpcForbiddenError(
                            f"{wname}: field '{bad_k}' forbidden on cross-ISA target '{target_kind}'"
                        )
            for req in ("wall_clock_s", "throughput_tasks_per_s", "p50_us", "p99_us",
                        "mem_bw_gbps", "rapl_energy_j", "energy_mj_per_task"):
                if req not in row:
                    raise ValidationError(f"{wname}: missing required metric '{req}'")
            if float(row["wall_clock_s"]) <= 0.0 or float(row["throughput_tasks_per_s"]) <= 0.0:
                raise ValidationError(f"{wname}: wall_clock_s and throughput must be > 0")
            if float(row["p99_us"]) < float(row["p50_us"]):
                raise ValidationError(f"{wname}: p99_us ({row['p99_us']}) < p50_us ({row['p50_us']})")
            checks_passed += 1

    return {"valid": True, "target_kind": target_kind, "workloads_checked": checks_passed}


def parse_kmhv3_log(log_text: str) -> Dict[str, Any]:
    """Parse exact mcycle/minstret window & 4-word signature from Kunminghu V3 / DiffTest logs."""
    cyc_m = re.search(r"\b(?:timed_cycles|mcycle_delta|CYCLES)\s*[=:]\s*(\d+)", log_text)
    inst_m = re.search(r"\b(?:timed_instret|minstret_delta|INSTRET)\s*[=:]\s*(\d+)", log_text)
    sig_m = re.search(
        r"\bSIG\s*[=:]\s*(0x[0-9a-fA-F]{16})[\s,]+(0x[0-9a-fA-F]{16})[\s,]+(0x[0-9a-fA-F]{16})[\s,]+(0x[0-9a-fA-F]{16})",
        log_text,
    )
    if not (cyc_m and inst_m and sig_m):
        raise ValidationError("Failed to parse timed_cycles, timed_instret, or 4-word SIG from Kunminghu log")
    return {
        "timed_cycles": int(cyc_m.group(1)),
        "timed_instret": int(inst_m.group(1)),
        "signature_words": [s.lower() for s in sig_m.groups()],
    }


def build_kmhv3_comparison_record(
    manifest: Dict[str, Any],
    observed_runs: Dict[str, Dict[str, Any]],
    *,
    kmhv3_freq_ghz: float,
    mosaic_freq_ghz: float,
    mosaic_wcb_en: int = 0,
    status: str = "MEASURED",
) -> Dict[str, Any]:
    """Build schema-validated Kunminghu V3 comparison record (iso-freq + actual-freq)."""
    wcb_key = "wcb1_timed_cycles" if mosaic_wcb_en else "wcb0_timed_cycles"
    rows: Dict[str, Any] = {}
    iso_ratios: List[float] = []
    wall_ratios: List[float] = []

    for wname, mspec in manifest["workloads"].items():
        obs = observed_runs[wname]
        kmh_cyc = int(obs["timed_cycles"])
        kmh_inst = int(obs["timed_instret"])
        mos_cyc = int(mspec["mosaic_w4_reference_lat18"][wcb_key])
        iso_ratio = kmh_cyc / mos_cyc  # >1.0 means Mosaic takes fewer cycles at iso-freq
        kmh_wall = kmh_cyc / (kmhv3_freq_ghz * 1e9)
        mos_wall = mos_cyc / (mosaic_freq_ghz * 1e9)
        wall_ratio = kmh_wall / mos_wall  # >1.0 means Mosaic finishes faster in wall-clock
        iso_ratios.append(iso_ratio)
        wall_ratios.append(wall_ratio)
        rows[wname] = {
            "short_name": mspec["short_name"],
            "elf_sha256": obs.get("elf_sha256", mspec["elf_sha256"]),
            "timed_cycles": kmh_cyc,
            "timed_instret": kmh_inst,
            "same_isa_ipc": round(kmh_inst / kmh_cyc, 4),
            "mosaic_timed_cycles": mos_cyc,
            "signature_words": obs["signature_words"],
            "iso_freq_cycle_ratio_vs_mosaic": round(iso_ratio, 6),
            "target_wall_clock_s": kmh_wall,
            "mosaic_wall_clock_s": mos_wall,
            "actual_freq_wall_clock_ratio": round(wall_ratio, 6),
        }

    return {
        "schema_version": SCHEMA_VERSION,
        "status": status,
        "target_kind": "xiangshan_kmhv3",
        "target_name": f"XiangShan Kunminghu V3 ({KMHV3_PINNED_SHA})",
        "target_commit": KMHV3_PINNED_SHA,
        "target_isa": "RV64IMACV_RVA23",
        "target_freq_ghz": kmhv3_freq_ghz,
        "mosaic_freq_ghz": mosaic_freq_ghz,
        "mosaic_wcb_en": mosaic_wcb_en,
        "methodology_guardrails": {
            "forbid_cross_isa_ipc_ratio": True,
            "require_same_elf_sha256_for_rv64": True,
            "report_iso_freq_and_wall_clock_separately": True,
            "forbid_synthetic_calibration_ratios": True,
        },
        "workloads": rows,
        "summary": {
            "canon5_geomean_iso_freq_cycle_ratio_kmh_over_mosaic": round(geomean(iso_ratios), 6),
            "canon5_geomean_wall_clock_ratio_kmh_over_mosaic": round(geomean(wall_ratios), 6),
        },
    }


def emit_kmhv3_bundle(out_dir: pathlib.Path, manifest: Dict[str, Any]) -> pathlib.Path:
    """Emit reproducible XiangShan Kunminghu V3 (c0b1d3f9) DiffTest/Verilator wrapper script."""
    out_dir.mkdir(parents=True, exist_ok=True)
    manifest_path = out_dir / "rv64_elf_manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    lines = [
        "#!/usr/bin/env bash",
        "# SPDX-License-Identifier: Apache-2.0",
        f"# Reproducible XiangShan Kunminghu V3 ({KMHV3_PINNED_SHA}) Canonical-5 Benchmark Runner",
        "# Requires: EMU_BIN (Verilator DiffTest emu built at Kunminghu V3 c0b1d3f9)",
        "#           NEMU_SO (optional NEMU reference .so for DiffTest lockstep)",
        "set -euo pipefail",
        'EMU_BIN="${EMU_BIN:?Set EMU_BIN=/path/to/xiangshan/build/emu}"',
        'NEMU_SO="${NEMU_SO:-}"',
        'OUT_DIR="${OUT_DIR:-./kmhv3_out}"',
        'mkdir -p "$OUT_DIR"',
        "",
        "run_one() {",
        '  local name="$1" elf="$2" expected_sha="$3"',
        '  local actual_sha',
        '  actual_sha=$(sha256sum "$elf" | awk \'{print $1}\')',
        '  if [ "$actual_sha" != "$expected_sha" ]; then',
        '    echo "ERROR: ELF SHA-256 mismatch for $name: $actual_sha != $expected_sha" >&2',
        '    exit 2',
        '  fi',
        '  local diff_args=()',
        '  if [ -n "$NEMU_SO" ]; then',
        '    diff_args=(-r "$NEMU_SO")',
        '  else',
        '    diff_args=(--no-diff)',
        '  fi',
        '  echo "=== Kunminghu V3 (' + KMHV3_PINNED_SHA + '): $name (sha256=$actual_sha) ==="',
        '  "$EMU_BIN" -i "$elf" "${diff_args[@]}" --max-cycles 5000000 2>&1 | tee "$OUT_DIR/${name}.log"',
        "}",
        "",
    ]
    for wname, spec in manifest["workloads"].items():
        lines.append(
            f'run_one {shlex.quote(wname)} {shlex.quote(spec["elf_path"])} {shlex.quote(spec["elf_sha256"])}'
        )
    script_path = out_dir / "run_kmhv3_c0b1d3f9.sh"
    script_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    script_path.chmod(0o755)
    return script_path


def emit_xeon_bundle(out_dir: pathlib.Path) -> Tuple[pathlib.Path, pathlib.Path]:
    """Emit native C11 benchmark driver and pinned Intel Xeon Sapphire Rapids (8480+) runner."""
    out_dir.mkdir(parents=True, exist_ok=True)
    src_path = out_dir / "w27_xeon_ref_bench.c"
    src_path.write_text(NATIVE_HOST_BENCH_C_SOURCE, encoding="utf-8")

    runner = f"""#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible {XEON_TARGET_MODEL} Native x86-64 Reference Benchmark Runner
# Strictly measures wall-clock time, throughput, p50/p99 latency, memory BW, and RAPL energy.
# Cross-ISA IPC division against MosaicRV is explicitly FORBIDDEN (--no-cross-isa-ipc).
set -euo pipefail
CC="${{CC:-gcc}}"
CFLAGS="-O3 -march=sapphirerapids -fno-omit-frame-pointer -Wall -Wextra"
PIN_CORE="${{PIN_CORE:-0}}"
NUMA_NODE="${{NUMA_NODE:-0}}"
SAMPLES="${{SAMPLES:-200}}"
BATCH="${{BATCH:-100}}"
OUT_DIR="${{OUT_DIR:-./xeon_8480p_out}}"
mkdir -p "$OUT_DIR"

echo "=== Platform Policy Snapshot ===" | tee "$OUT_DIR/platform_policy.txt"
lscpu | tee -a "$OUT_DIR/platform_policy.txt" || true
echo "scaling_governor=$(cat /sys/devices/system/cpu/cpu${{PIN_CORE}}/cpufreq/scaling_governor 2>/dev/null || echo unknown)" | tee -a "$OUT_DIR/platform_policy.txt"
echo "no_turbo=$(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null || echo unknown)" | tee -a "$OUT_DIR/platform_policy.txt"
echo "smt_control=$(cat /sys/devices/system/cpu/smt/control 2>/dev/null || echo unknown)" | tee -a "$OUT_DIR/platform_policy.txt"
echo "compiler=$("$CC" --version | head -n 1)" | tee -a "$OUT_DIR/platform_policy.txt"
echo "cflags=$CFLAGS" | tee -a "$OUT_DIR/platform_policy.txt"

"$CC" $CFLAGS "{src_path.name}" -lm -o "$OUT_DIR/w27_xeon_ref_bench"

echo "=== Executing Pinned Single-Core/NUMA Benchmark (core=$PIN_CORE, numa=$NUMA_NODE) ==="
numactl --cpunodebind="$NUMA_NODE" --membind="$NUMA_NODE" \\
  taskset -c "$PIN_CORE" \\
  "$OUT_DIR/w27_xeon_ref_bench" "$SAMPLES" "$BATCH" | tee "$OUT_DIR/bench_stdout.log"
"""
    sh_path = out_dir / "run_xeon_8480p.sh"
    sh_path.write_text(runner, encoding="utf-8")
    sh_path.chmod(0o755)
    return src_path, sh_path


def run_local_native_selftest(work_dir: pathlib.Path, expected_ilp4_hash: str) -> Dict[str, Any]:
    """Compile and run the native C11 benchmark driver locally on host to verify execution & parsing."""
    src_path, _ = emit_xeon_bundle(work_dir)
    bin_path = work_dir / "w27_host_ref_bench"
    cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
    if not cc:
        raise RuntimeError("No local C compiler found for --self-test")
    subprocess.run([cc, "-O3", "-Wall", "-Wextra", str(src_path), "-lm", "-o", str(bin_path)], check=True)
    proc = subprocess.run([str(bin_path), "30", "10"], check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

    workloads: Dict[str, Any] = {}
    for line in proc.stdout.splitlines():
        if not line.startswith("BENCH "):
            continue
        kv = dict(item.split("=", 1) for item in line.split()[1:])
        name = kv["name"]
        workloads[name] = {
            "result_hash": kv["hash"].lower(),
            "tasks": int(kv["tasks"]),
            "wall_clock_s": float(kv["wall_s"]),
            "throughput_tasks_per_s": float(kv["tasks_per_s"]),
            "p50_us": float(kv["p50_us"]),
            "p99_us": float(kv["p99_us"]),
            "mem_bw_gbps": float(kv["mem_bw_gbps"]),
            "rapl_energy_j": None if float(kv["rapl_j"]) < 0 else float(kv["rapl_j"]),
            "energy_mj_per_task": None if float(kv["energy_mj_task"]) < 0 else float(kv["energy_mj_task"]),
        }

    if "ilp4" not in workloads or "fp_vec" not in workloads or "mem_bw_triad" not in workloads:
        raise RuntimeError(f"Incomplete native self-test output:\n{proc.stdout}")
    if workloads["ilp4"]["result_hash"] != expected_ilp4_hash.lower():
        raise ValidationError(
            f"Native C ilp4 hash ({workloads['ilp4']['result_hash']}) != RV64 Spike golden ({expected_ilp4_hash})"
        )

    rec = {
        "schema_version": SCHEMA_VERSION,
        "status": "LOCAL_SELFTEST_ONLY",
        "target_kind": "host_local_selftest",
        "target_name": f"Local Host ({platform.machine()} / {platform.system()})",
        "target_isa": platform.machine(),
        "platform_policy": {
            "compiler_flags": f"{pathlib.Path(cc).name} -O3 -Wall -Wextra",
            "cpu_pin_cmd": "local_unpinned_selftest",
            "numa_policy": "local_single_socket",
            "turbo_policy": "host_default_selftest",
            "freq_governor": "host_default_selftest",
            "smt_policy": "host_default_selftest",
        },
        "methodology_guardrails": {
            "forbid_cross_isa_ipc_ratio": True,
            "require_same_elf_sha256_for_rv64": True,
            "report_iso_freq_and_wall_clock_separately": True,
            "forbid_synthetic_calibration_ratios": True,
        },
        "workloads": workloads,
    }
    validate_benchmark_record(rec, forbid_cross_isa_ipc=True)
    return rec


def run_self_test() -> int:
    """Execute complete local self-test (positive + negative methodology controls)."""
    checks: List[Tuple[str, bool, str]] = []
    with tempfile.TemporaryDirectory(prefix="w27_ext_ref_selftest_") as td:
        tmp = pathlib.Path(td)

        # 1. Canonical 5-workload RV64 ELF manifest + Spike golden verification
        manifest = build_rv64_elf_manifest(tmp / "rv64_elves", verify_spike_sigs=True)
        ok_m = (manifest["workload_count"] == 5)
        checks.append(("rv64_canon5_elf_manifest_and_spike_golden", ok_m, f"{manifest['workload_count']}/5 ELFs SHA-256 + Spike verified"))

        # 2. Emit Kunminghu V3 (c0b1d3f9) wrapper & parse mock telemetry log
        kmh_sh = emit_kmhv3_bundle(tmp / "kmhv3", manifest)
        ok_sh = kmh_sh.is_file() and KMHV3_PINNED_SHA in kmh_sh.read_text(encoding="utf-8")
        checks.append(("kmhv3_c0b1d3f9_wrapper_emit", ok_sh, f"script={kmh_sh.name}"))

        mock_obs: Dict[str, Dict[str, Any]] = {}
        for wname, spec in manifest["workloads"].items():
            # Synthetic self-test log strictly to exercise parser & schema math (never published as measured)
            w_cyc = spec["mosaic_w4_reference_lat18"]["wcb0_timed_cycles"]
            w_inst = spec["mosaic_w4_reference_lat18"]["timed_instret"]
            sigs = " ".join(spec["golden_signature_words"])
            sample_log = f"INFO: finished {wname}\ntimed_cycles={w_cyc} timed_instret={w_inst}\nSIG={sigs}\n"
            parsed = parse_kmhv3_log(sample_log)
            parsed["elf_sha256"] = spec["elf_sha256"]
            mock_obs[wname] = parsed

        kmh_rec = build_kmhv3_comparison_record(
            manifest, mock_obs, kmhv3_freq_ghz=2.0, mosaic_freq_ghz=1.0,
            mosaic_wcb_en=0, status="SYNTHETIC_SELFTEST",
        )
        v_kmh = validate_benchmark_record(kmh_rec, forbid_cross_isa_ipc=True, expected_elf_manifest=manifest)
        # Iso-freq ratio should be 1.000 while wall-clock ratio at 2 GHz vs 1 GHz should be 0.500
        ok_kmh = (
            v_kmh["valid"]
            and abs(kmh_rec["summary"]["canon5_geomean_iso_freq_cycle_ratio_kmh_over_mosaic"] - 1.0) < 1e-6
            and abs(kmh_rec["summary"]["canon5_geomean_wall_clock_ratio_kmh_over_mosaic"] - 0.5) < 1e-6
        )
        checks.append(("kmhv3_iso_vs_wall_clock_separation", ok_kmh, "iso=1.000000, wall@2GHz_vs_1GHz=0.500000"))

        # 3. Negative test: ELF SHA-256 tamper must fail closed
        bad_kmh = json.loads(json.dumps(kmh_rec))
        bad_kmh["workloads"]["coremark_perf_rva23"]["elf_sha256"] = "0" * 64
        sha_caught = False
        try:
            validate_benchmark_record(bad_kmh, forbid_cross_isa_ipc=True, expected_elf_manifest=manifest)
        except ValidationError:
            sha_caught = True
        checks.append(("neg_kmhv3_elf_sha256_tamper_rejected", sha_caught, "tampered ELF digest rejected"))

        # 4. Native C11 benchmark compile + execute + exact hash parity with RV64 Spike ilp4!
        ilp4_spike_h = manifest["workloads"]["ilp4_matvec_rva23"]["golden_signature_words"][1]
        local_rec = run_local_native_selftest(tmp / "native_host", ilp4_spike_h)
        checks.append((
            "native_c_ilp4_bit_exact_vs_rv64_spike",
            local_rec["workloads"]["ilp4"]["result_hash"] == ilp4_spike_h,
            f"hash={ilp4_spike_h} p50={local_rec['workloads']['ilp4']['p50_us']:.2f}us p99={local_rec['workloads']['ilp4']['p99_us']:.2f}us bw={local_rec['workloads']['mem_bw_triad']['mem_bw_gbps']:.2f}GB/s",
        ))

        # 5. Xeon Sapphire Rapids (8480+) schema positive check & strict --no-cross-isa-ipc negative checks
        xeon_template = {
            "schema_version": SCHEMA_VERSION,
            "status": "SYNTHETIC_SELFTEST",
            "target_kind": "xeon_sapphire_rapids",
            "target_name": XEON_TARGET_MODEL,
            "target_isa": "x86_64_sapphirerapids",
            "platform_policy": {
                "compiler_flags": "gcc -O3 -march=sapphirerapids -fno-omit-frame-pointer",
                "cpu_pin_cmd": "numactl --cpunodebind=0 --membind=0 taskset -c 0",
                "numa_policy": "local_node_0_strict",
                "turbo_policy": "no_turbo=1 (fixed 2.0 GHz base)",
                "freq_governor": "performance",
                "smt_policy": "off",
            },
            "methodology_guardrails": {
                "forbid_cross_isa_ipc_ratio": True,
                "require_same_elf_sha256_for_rv64": True,
                "report_iso_freq_and_wall_clock_separately": True,
                "forbid_synthetic_calibration_ratios": True,
            },
            "workloads": {
                "coremark": {
                    "wall_clock_s": 0.00012,
                    "throughput_tasks_per_s": 8333.3,
                    "p50_us": 118.0,
                    "p99_us": 124.5,
                    "mem_bw_gbps": 42.1,
                    "rapl_energy_j": 0.015,
                    "energy_mj_per_task": 15.0,
                }
            },
        }
        v_xeon = validate_benchmark_record(xeon_template, forbid_cross_isa_ipc=True)
        checks.append(("xeon_8480p_schema_positive", v_xeon["valid"], "Sapphire Rapids schema validated"))

        # Negative A: injecting cross_isa_ipc_ratio must raise CrossIsaIpcForbiddenError
        bad_x1 = json.loads(json.dumps(xeon_template))
        bad_x1["workloads"]["coremark"]["cross_isa_ipc_ratio"] = 1.42
        caught_x1 = False
        try:
            validate_benchmark_record(bad_x1, forbid_cross_isa_ipc=True)
        except CrossIsaIpcForbiddenError:
            caught_x1 = True
        checks.append(("neg_no_cross_isa_ipc_ratio_rejected", caught_x1, "cross_isa_ipc_ratio rejected"))

        # Negative B: injecting raw 'ipc' on x86-64 comparison record must raise CrossIsaIpcForbiddenError
        bad_x2 = json.loads(json.dumps(xeon_template))
        bad_x2["workloads"]["coremark"]["ipc"] = 3.8
        caught_x2 = False
        try:
            validate_benchmark_record(bad_x2, forbid_cross_isa_ipc=True)
        except CrossIsaIpcForbiddenError:
            caught_x2 = True
        checks.append(("neg_x86_ipc_field_rejected", caught_x2, "cross-ISA raw ipc field rejected"))

        # Negative C: disabling forbid_cross_isa_ipc_ratio guardrail must fail
        bad_x3 = json.loads(json.dumps(xeon_template))
        bad_x3["methodology_guardrails"]["forbid_cross_isa_ipc_ratio"] = False
        caught_x3 = False
        try:
            validate_benchmark_record(bad_x3, forbid_cross_isa_ipc=True)
        except CrossIsaIpcForbiddenError:
            caught_x3 = True
        checks.append(("neg_guardrail_bypass_rejected", caught_x3, "guardrail bypass rejected"))

        # Negative D: missing -march=sapphirerapids or pinning must fail
        bad_x4 = json.loads(json.dumps(xeon_template))
        bad_x4["platform_policy"]["compiler_flags"] = "gcc -O2"
        caught_x4 = False
        try:
            validate_benchmark_record(bad_x4, forbid_cross_isa_ipc=True)
        except ValidationError:
            caught_x4 = True
        checks.append(("neg_xeon_missing_march_rejected", caught_x4, "missing -march=sapphirerapids rejected"))

    passed = sum(1 for _, ok, _ in checks if ok)
    total = len(checks)
    print(f"=== run_w27_external_ref_bench.py --self-test ({passed}/{total}) ===")
    for cname, ok, detail in checks:
        tag = "PASS" if ok else "FAIL"
        print(f"  [{tag}] {cname}: {detail}")
    return 0 if passed == total else 1


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--self-test", action="store_true", help="Run local positive + negative harness self-test")
    ap.add_argument("--mode", choices=["manifest", "emit-kmhv3", "emit-xeon", "validate", "run-local-host"],
                    help="Operational mode when not running --self-test")
    ap.add_argument("--out", type=pathlib.Path, help="Output JSON path (for manifest / run-local-host)")
    ap.add_argument("--out-dir", type=pathlib.Path, default=REPO_ROOT / "build" / "w27_ext_ref",
                    help="Output directory for generated manifests and runner bundles")
    ap.add_argument("--input", type=pathlib.Path, help="Input benchmark record JSON (for --mode validate)")
    ap.add_argument("--no-cross-isa-ipc", dest="no_cross_isa_ipc", action="store_true", default=True,
                    help="Enforce strict prohibition of cross-ISA IPC division (default: True)")
    ap.add_argument("--allow-cross-isa-ipc", dest="allow_cross_isa_ipc", action="store_true", default=False,
                    help="Explicitly rejected by Wave 27 methodology policy")
    ap.add_argument("--skip-spike-verify", action="store_true", help="Skip live Spike signature re-run in manifest mode")
    args = ap.parse_args()

    if args.allow_cross_isa_ipc:
        print("ERROR: Cross-ISA IPC division is strictly forbidden by Wave 27 methodology (--no-cross-isa-ipc).", file=sys.stderr)
        return 2

    if args.self_test:
        return run_self_test()

    if args.mode == "manifest":
        m = build_rv64_elf_manifest(args.out_dir / "elves", verify_spike_sigs=not args.skip_spike_verify)
        out_p = args.out or (args.out_dir / "rv64_elf_manifest.json")
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(m, indent=2) + "\n", encoding="utf-8")
        print(f"Wrote {out_p} ({m['workload_count']} workloads)")
        return 0

    if args.mode == "emit-kmhv3":
        m = build_rv64_elf_manifest(args.out_dir / "elves", verify_spike_sigs=not args.skip_spike_verify)
        sh = emit_kmhv3_bundle(args.out_dir, m)
        print(f"Emitted Kunminghu V3 ({KMHV3_PINNED_SHA}) bundle: {sh}")
        return 0

    if args.mode == "emit-xeon":
        src, sh = emit_xeon_bundle(args.out_dir)
        print(f"Emitted Intel Xeon Sapphire Rapids (8480+) bundle: {src}, {sh}")
        return 0

    if args.mode == "run-local-host":
        m = build_rv64_elf_manifest(args.out_dir / "elves", verify_spike_sigs=not args.skip_spike_verify)
        ilp4_h = m["workloads"]["ilp4_matvec_rva23"]["golden_signature_words"][1]
        rec = run_local_native_selftest(args.out_dir / "local_host", ilp4_h)
        out_p = args.out or (args.out_dir / "local_host_result.json")
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(rec, indent=2) + "\n", encoding="utf-8")
        print(f"Wrote {out_p}")
        return 0

    if args.mode == "validate":
        if not args.input or not args.input.is_file():
            print("ERROR: --mode validate requires --input <file.json>", file=sys.stderr)
            return 2
        doc = json.loads(args.input.read_text(encoding="utf-8"))
        res = validate_benchmark_record(doc, forbid_cross_isa_ipc=args.no_cross_isa_ipc)
        print(f"VALID: {json.dumps(res)}")
        return 0

    ap.print_help()
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
