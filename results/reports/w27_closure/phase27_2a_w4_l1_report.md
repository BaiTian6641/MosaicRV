# Wave 27 Phase 27.2 Track 27.2A: Standalone W4 L1 Area-Efficiency Shootout, Hard-SRAM Guard & ICsprout55 Vendor Simulation Report

- **Track:** Wave 27 Phase 27.2 Track 27.2A (Standalone W4 L1 Macro Shootout)
- **Base Commit:** `774d8acd` (`wave27/correctness-w4-pod-chimera`)
- **Branch:** `w27-track-272a`
- **Fixed W4 Microarchitecture:** 4-wide (`decode/rename/dispatch/retire = 4`), `ROB128`, `PRF160`, `IQ 2x16`, `LQ32 / SQ24`, `LSU3`, `MSHR 4`, `BTB 128`, `RAS 16`, `L1 256 sets x 64 B line`, `SYNC_PRED_SRAM=1`, `ENABLE_TMA_PMU=1`
- **Machine-readable companion:** `results/reports/w27_closure/phase27_2a_w4_l1_report.json`
- **Reproducible runner:** `scripts/run_w27_w4_l1_shootout.py`

---

## 1. Executive Summary & Honest Promotion Verdict (Astra Gate Applied Strictly)

**Astra Promotion Gate:** Geomean throughput `>= 99%`, worst critical-task regression `<= 5%`, confirmed vendor hard-macro count and bare SRAM area drop.

| L1 Configuration | Total / L1 Hard Macros (`ICsprout55`) | L1 Bare SRAM Area (Delta) | Canonical 5-Bench Geomean (Worst) | Extended 15-Bench Geomean (Worst @ `dmem=18`) | All-20 Geomean | Data-Only 7-Bench Geomean (Worst) | Vendor `.v` SRAM Match | Astra Gate Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`I64/D64`** (`256x4 / 256x4`, Baseline) | `136` / `100` (`20I + 80D`) | `1.52698 mm²` (`—`) | **`100.00%`** (`+0.00%`) | **`100.00%`** (`+0.00%`) | **`100.00%`** | **`100.00%`** (`+0.00%`) | **PASS** (2/2) | **KEEP as Default Flagship W4 MPU** |
| **`I32/D64`** (`256x2 / 256x4`) | `126` / `90` (`10I + 80D`, `-10`) | `1.22619 mm²` (**`-0.30079 mm²`**, `-19.7%`) | **`100.00%`** (`+0.00%`) | **`75.89%`** (**`+379.23%`** `ifoot_48k`) | `81.31%` | **`100.00%`** (`+0.00%`) | **PASS** (2/2) | **FAILS General-MPU Gate; CONDITIONAL Secondary PnR SKU Only** |
| **`I32/D32 2-way`** (`256x2 / 256x2`) | `86` / `50` (`10I + 40D`, `-50`) | `0.76349 mm²` (**`-0.76349 mm²`**, `-50.0%`) | **`99.37%`** (`+3.48%`) | **`45.08%`** (**`+763.99%`** `d_conflict_4way_16k`) | `54.93%` | **`32.58%`** (**`+763.99%`**) | **PASS** (2/2) | **REJECT for General-Purpose W4 MPU Promotion** |

### Phase 27.2-PnR 55nm OpenROAD Recommendation

1. **Keep `I64/D64` (`W4_STD_PROD`, `136` hard macros) as the default flagship standalone W4 MPU.** The canonical 5-kernel suite (`<16 KiB` hot code) previously masked severe `(32 KiB, 64 KiB]` working-set cliffs. Neither `I32/D64` nor `I32/D32 2-way` passes Astra's `>= 99%` geomean / `<= 5%` worst-task gate on realistic multi-context, interpreter, or large-footprint MPU workloads.
2. **Carry `I32/D64` (`126` macros, `-0.30079 mm²` bare L1 SRAM) into Phase 27.2-PnR ONLY as a secondary, area-optimized A/B SKU candidate (`W4_STD_PROD_I32D64`) for bounded-code (`<= 32 KiB` hot text) embedded deployments.** It achieves **100.00%** throughput across all 5 canonical kernels and all 7 data-side benchmarks (zero L1D capacity, associativity, or SQ-drain regression at both `dmem_latency=18` and `40`), with regression strictly bounded to `(32 KiB, 64 KiB]` code footprints (`+56.5%` on `ctx_switch_4x12k`, `+75.3%` on `interp_48k_jalr`, `+371–379%` on `ifoot_48k/64k`, worsening to `+70–718%` under realistic L2 first-beat I-refill latency). Its net value must be judged by post-PnR whole-core area and SS Fmax (`G × r`).
3. **Do NOT promote `I32/D32 2-way` (`86` macros, `-0.76349 mm²` bare L1 SRAM) for Phase 27.2-PnR signoff.** Cutting L1D associativity from 4-way to 2-way introduces catastrophic **pure associativity-conflict thrashing even on `12–16 KiB` working sets (`37.5–50%` of D32 capacity)**: `+334.48%` (`d_conflict_3way_12k`) and `+763.99%` (`d_conflict_4way_16k`) at `dmem_latency=18`, exploding to `+592.16%` and `+1,124.28%` at `dmem_latency=40`, plus SQ-drain collapse (`phys_sq_full > 96%`) on `64 KiB` / `128 KiB` dirty reuse (`+742.79%` / `+131.86%`). If an ultra-compact 32 KiB L1D SKU is required later, it must use a genuine `128-set 4-way` hard-SRAM macro mapping rather than `256-set 2-way`.

---

## 2. Deliverable 1: Build-Time Hard-SRAM Elaboration Guards & Exact Macro Proof

### 2.1 RTL Guard Closure (`rtl/core/mosaic_mshr.sv`, `rtl/core/mosaic_cache_bank.sv`)

Previously, requesting `USE_ICS55_HARD_SRAM=1` on unsupported L1 geometries such as `128-set 4-way` silently fell through `if (USE_ICS55_HARD_SRAM && (SETS == 256) ...)` (`mosaic_mshr.sv`) and `if (USE_ICS55_HARD_SRAM && (BANK_SETS == 128) ...)` (`mosaic_cache_bank.sv`) into behavioral arrays (`0` L1 hard macros).

Added compile-time elaboration guards in both modules forbidding silent fallback whenever `USE_ICS55_HARD_SRAM == 1` outside verified `ICsprout55` mappings:
- **`rtl/core/mosaic_mshr.sv`:** requires `SETS == 256`, `LINE_BITS == 512`, `WAYS in {2, 4}`, `SYNC_TAG_EN == 1`, `TAG_WIDTH <= 64`.
- **`rtl/core/mosaic_cache_bank.sv`:** requires `BANK_SETS == 128` (`256` total sets across 2 banks), `LINE_BYTES == 64`, `CPU_DATA_WIDTH == 64`, `WAYS in {2, 4}`, and `TAG_WIDTH <= 64` when `USE_ICS55_TAG_SRAM == 1`.
- **Un-waivable Enforcement:** Each guard emits a descriptive IEEE 1800-2017 elaboration `$error(...)`, instantiates the module's existing unresolved `*_contract_violation` sentinel (so even Verilator `-Wno-fatal` scripts like `area.sh` fail fast with non-zero exit code!), and includes an `` `ifndef SYNTHESIS `` `initial $fatal(1, ...)` simulation-time safeguard. When `USE_ICS55_HARD_SRAM == 0` or on supported `256x4`/`256x2` geometries, the generate block is uninstantiated (`0` overhead, `0` warnings).
- **Manifest CLI (`products/w4_chimera_mpu/scripts/gen_product_manifest.py`):** Added optional `--l1i-ways` / `--l1d-ways` overrides while preserving 100% bit-exact default SKU hashes:
  - `W4_STD_PROD`: `cfg_hash64 = 0xcda80334ed543e62`, `hw_cfg_hash64 = 0x5bb15599ff778996` (exact match)
  - `W2_CHIMERA_MCU`: `cfg_hash64 = 0x115c12c94b2a236a`, `hw_cfg_hash64 = 0x25e0f0f38406598b` (exact match)

### 2.2 Positive & Negative Elaboration Verification (`w4_chimera_mpu_top`, `ENABLE_TILE_L0=1`, `USE_ICS55_HARD_SRAM=1`)

| Test Case | Tool | L1I Macros (`256x128` / `256x64`) | L1D Macros (`128x64` / `128x32`) | Tile-L0 + Chimera | Total Macros | L1 Bare Area (`mm²`) | Delta vs `I64/D64` | Result |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`I64/D64` (256x4 / 256x4)** | Verilator `--json-only` | `20` (`16` / `4`) | `80` (`64` / `16`) | `16 + 20 = 36` | **`136`** | `1.52698` | — | **PASS** |
| **`I32/D64` (256x2 / 256x4)** | Verilator `--json-only` | `10` (`8` / `2`) | `80` (`64` / `16`) | `16 + 20 = 36` | **`126`** | `1.22619` | **`-0.30079`** | **PASS** |
| **`I32/D32 2-way` (256x2 / 256x2)** | Verilator `--json-only` | `10` (`8` / `2`) | `40` (`32` / `8`) | `16 + 20 = 36` | **`86`** | `0.76349` | **`-0.76349`** | **PASS** |
| **Neg: `128-set 4-way` (`hard=1`)** | Verilator `-Wno-fatal` | Guard fired (`mosaic_mshr`) | Guard fired (`mosaic_cache_bank`) | — | Rejected (`rc=1`) | N/A | N/A | **PASS (Fast-Fail)** |
| **Neg: `L1I-only 128x4` / `L1D-only 128x4` / `256x1`** | Verilator `-Wno-fatal` | Guard fired | Guard fired | — | Rejected (`rc=1`) | N/A | N/A | **PASS (Fast-Fail)** |
| **Pos: `128-set 4-way` (`hard=0` behavioral)** | Verilator & Yosys `read_slang` | Behavioral | Behavioral | — | `0` hard macros (intended) | N/A | N/A | **PASS (`rc=0`)** |
| **Yosys `read_slang` (`-DSYNTHESIS`, `0 $dlatch/$div/$mod`)** | `mosaic_mshr` & `mosaic_cache_bank` | `256x4`/`256x2` PASS; `128x4`/`256x1` FAIL | `128x4`/`128x2` PASS; `64x4`/`128x1` FAIL | — | 6/6 matrix exact | N/A | N/A | **PASS (6/6)** |

---

## 3. Deliverable 2: 20-Benchmark Extended Working-Set Shootout

All 20 benchmarks compile cleanly with `/opt/homebrew/bin/riscv64-elf-gcc` against `tests/benchmarks/port/bench.ld`, are verified against `/Users/flare/mosaic-ref/install/bin/spike` 4-word golden signatures, and pass exact `mcycle`-edge timed-window extraction (`sim/tb/mosaic_timed_window.hpp`) with exact Top-Down L1 slot conservation and all 24 orthogonal diagnostic PMU invariants on every run (`120/120` total shootout runs PASS).

### 3.1 Full 20-Benchmark Results (`dmem_latency=18`, `imem_latency=1`, `ENABLE_TILE_L0=0`)

All 15 canonical cycle counts across `I64/D64`, `I32/D64`, and `I32/D32 2-way` reproduce the frozen Wave 26 / Phase 27.1B baseline to the exact cycle (`+0` drift).

| Benchmark | Group | Timed Instret | `I64/D64` Cycles (IPC) | `I32/D64` Cycles (Delta) | `I32/D32 2-way` Cycles (Delta) | L1I Misses (`64/32/2W`) | L1D Misses (`64/32/2W`) | L1D WBs (`64/2W`) |
| :--- | :--- | ---: | ---: | ---: | ---: | :---: | :---: | :---: |
| `coremark_perf_rva23` | `canonical` | 307,435 | 132,756 (`2.316`) | 132,756 (+0.00%) | 132,756 (+0.00%) | `124` / `124` / `124` | `13` / `13` / `13` | `0` / `0` |
| `dhrystone_rva23` | `canonical` | 109,820 | 46,411 (`2.366`) | 46,411 (+0.00%) | 46,411 (+0.00%) | `19` / `19` / `19` | `8` / `8` / `8` | `0` / `0` |
| `ilp4_matvec_rva23` | `canonical` | 46,706 | 15,068 (`3.100`) | 15,068 (+0.00%) | 15,030 (-0.25%) | `18` / `18` / `19` | `3` / `3` / `11` | `0` / `5` |
| `fp_vec_bench_rv64gcv` | `canonical` | 23,122 | 23,320 (`0.992`) | 23,320 (+0.00%) | 23,320 (+0.00%) | `44` / `44` / `44` | `53` / `53` / `53` | `74` / `74` |
| `general_stress_rv64gcv` | `canonical` | 299,328 | 268,129 (`1.116`) | 268,129 (+0.00%) | 277,447 (+3.48%) | `78` / `78` / `78` | `4035` / `4035` / `5060` | `4192` / `3970` |
| `ifoot_16k` | `ifoot_sweep` | 49,172 | 12,356 (`3.980`) | 12,356 (+0.00%) | 12,356 (+0.00%) | `1` / `1` / `1` | `0` / `0` / `0` | `0` / `0` |
| `ifoot_32k` | `ifoot_sweep` | 65,560 | 20,537 (`3.192`) | 20,778 (+1.17%) | 20,778 (+1.17%) | `1` / `15` / `15` | `0` / `0` / `0` | `0` / `0` |
| `ifoot_48k` | `ifoot_sweep` | 73,754 | 23,099 (`3.193`) | 110,697 (**+379.23%**) | 110,697 (**+379.23%**) | `1` / `4613` / `4613` | `0` / `0` / `0` | `0` / `0` |
| `ifoot_64k` | `ifoot_sweep` | 81,947 | 26,091 (`3.141`) | 122,986 (**+371.37%**) | 122,986 (**+371.37%**) | `25` / `5125` / `5125` | `0` / `0` / `0` | `0` / `0` |
| `ifoot_128k` | `ifoot_sweep` | 98,333 | 147,564 (`0.666`) | 147,564 (+0.00%) | 147,564 (+0.00%) | `6149` / `6149` / `6149` | `0` / `0` / `0` | `0` / `0` |
| `ifoot_256k` | `ifoot_sweep` | 131,102 | 196,717 (`0.666`) | 196,717 (+0.00%) | 196,717 (+0.00%) | `8197` / `8197` / `8197` | `0` / `0` / `0` | `0` / `0` |
| `interp_48k_jalr` | `indirect_interp` | 192,595 | 105,596 (`1.824`) | 185,058 (**+75.25%**) | 185,058 (**+75.25%**) | `226` / `5125` / `5125` | `2` / `2` / `2` | `0` / `0` |
| `ctx_switch_4x12k` | `ctx_switch` | 49,743 | 51,441 (`0.967`) | 80,483 (**+56.46%**) | 77,529 (**+50.71%**) | `1585` / `3115` / `3116` | `4205` / `4209` / `8035` | `817` / `2705` |
| `d_reuse_32k` | `d_reuse_sweep` | 95,146 | 23,452 (`4.057`) | 23,452 (+0.00%) | 23,560 (+0.46%) | `0` / `0` / `0` | `5` / `5` / `33` | `0` / `12` |
| `d_reuse_48k` | `d_reuse_sweep` | 95,194 | 23,061 (`4.128`) | 23,061 (+0.00%) | 64,865 (**+181.28%**) | `0` / `0` / `0` | `3` / `3` / `7815` | `0` / `2736` |
| `d_reuse_64k` | `d_reuse_sweep` | 95,218 | 23,584 (`4.037`) | 23,584 (+0.00%) | 198,763 (**+742.79%**) | `0` / `0` / `0` | `63` / `63` / `15034` | `27` / `6135` |
| `d_reuse_96k` | `d_reuse_sweep` | 95,242 | 94,369 (`1.009`) | 94,369 (+0.00%) | 116,844 (**+23.82%**) | `0` / `0` / `0` | `13344` / `13344` / `18436` | `4682` / `6146` |
| `d_reuse_128k` | `d_reuse_sweep` | 95,254 | 93,729 (`1.016`) | 93,729 (+0.00%) | 217,321 (**+131.86%**) | `0` / `0` / `0` | `13393` / `13393` / `21527` | `4634` / `6134` |
| `d_conflict_3way_12k` | `d_conflict_2way` | 30,929 | 8,467 (`3.653`) | 8,467 (+0.00%) | 36,787 (**+334.48%**) | `0` / `0` / `0` | `0` / `0` / `4440` | `0` / `843` |
| `d_conflict_4way_16k` | `d_conflict_2way` | 32,217 | 7,982 (`4.036`) | 7,982 (+0.00%) | 68,964 (**+763.99%**) | `0` / `0` / `0` | `0` / `0` / `8540` | `0` / `1280` |

### 3.2 Aggregate Geomeans & Worst-Case Regressions (`dmem_latency=18`)

| Benchmark Slice | Count | `I32/D64` Geomean Throughput | `I32/D64` Worst Regression | `I32/D32 2-way` Geomean Throughput | `I32/D32 2-way` Worst Regression |
| :--- | :---: | :---: | :--- | :---: | :--- |
| **Canonical 5 Kernels** | 5 | `100.00%` | `+0.00%` (`coremark_perf_rva23`) | `99.37%` | `+3.48%` (`general_stress_rv64gcv`) |
| **Extended 15 Large-Footprint** | 15 | `75.89%` | `+379.23%` (`ifoot_48k`) | `45.08%` | `+763.99%` (`d_conflict_4way_16k`) |
| **All 20 Benchmarks** | 20 | `81.31%` | `+379.23%` (`ifoot_48k`) | `54.93%` | `+763.99%` (`d_conflict_4way_16k`) |
| **Instruction Footprint Sweep (`16–256 KiB`)** | 6 | `59.36%` | `+379.23%` (`ifoot_48k`) | `59.36%` | `+379.23%` (`ifoot_48k`) |
| **All I-Stressed (`ifoot` + `interp` + `ctx`)** | 8 | `59.62%` | `+379.23%` (`ifoot_48k`) | `59.90%` | `+379.23%` (`ifoot_48k`) |
| **Data Reuse-Distance Sweep (`32–128 KiB`)** | 5 | `100.00%` | `+0.00%` (`d_reuse_32k`) | `42.96%` | `+742.79%` (`d_reuse_64k`) |
| **Data 2-Way Conflict (`12–16 KiB` total)** | 2 | `100.00%` | `+0.00%` (`d_conflict_3way_12k`) | `16.32%` | `+763.99%` (`d_conflict_4way_16k`) |
| **All 7 Data Benchmarks** | 7 | `100.00%` | `+0.00%` (`d_reuse_32k`) | `32.58%` | `+763.99%` (`d_conflict_4way_16k`) |

### 3.3 Latency Sensitivity Sweeps (`dmem_latency=40` & Realistic L2 First-Beat I-Refill `imem_first=18`)

Because the canonical profiler (`imem_latency=1` per sequential 64-bit beat on `PIPE_BRIDGE_EN=0` L1I) models a ~16-cycle 64B I-cache refill while real shared-L2 / DRAM buses incur additional first-beat latency, we measured BOTH `dmem_latency=40` on 10 key benchmarks AND a realistic L2-burst I-refill sensitivity (`imem_line_first_lat=18`, `dmem_latency=18`) on the 10 instruction-sensitive benchmarks:

#### A. High Data-Memory Latency (`dmem_latency=40`, `imem_latency=1`)

| Benchmark | `I64/D64` Cycles | `I32/D64` Cycles (Delta) | `I32/D32 2-way` Cycles (Delta) |
| :--- | ---: | ---: | ---: |
| `coremark_perf_rva23` | 135,506 | 135,506 (`+0.00%`) | 135,506 (`+0.00%`) |
| `general_stress_rv64gcv` | 340,896 | 340,896 (`+0.00%`) | 356,744 (`+4.65%`) |
| `ifoot_48k` | 23,099 | 110,697 (`+379.23%`) | 110,697 (`+379.23%`) |
| `ifoot_64k` | 26,091 | 122,986 (`+371.37%`) | 122,986 (`+371.37%`) |
| `interp_48k_jalr` | 105,541 | 185,474 (`+75.74%`) | 185,474 (`+75.74%`) |
| `ctx_switch_4x12k` | 60,365 | 89,190 (`+47.75%`) | 95,963 (`+58.97%`) |
| `d_reuse_48k` | 23,158 | 23,158 (`+0.00%`) | 94,900 (`+309.79%`) |
| `d_reuse_64k` | 23,729 | 23,729 (`+0.00%`) | 312,886 (`+1218.58%`) |
| `d_conflict_3way_12k` | 8,468 | 8,468 (`+0.00%`) | 58,612 (`+592.16%`) |
| `d_conflict_4way_16k` | 8,030 | 8,030 (`+0.00%`) | 98,310 (`+1124.28%`) |

#### B. Realistic L2-Burst Instruction Refill (`dmem_latency=18`, `imem_line_first_lat=18`)

| Benchmark | `I64/D64` Cycles | `I32/D64` Cycles (Delta) | `I32/D32 2-way` Cycles (Delta) |
| :--- | ---: | ---: | ---: |
| `coremark_perf_rva23` | 133,972 | 133,972 (`+0.00%`) | 133,972 (`+0.00%`) |
| `general_stress_rv64gcv` | 269,010 | 269,010 (`+0.00%`) | 278,440 (`+3.51%`) |
| `ifoot_16k` | 12,390 | 12,390 (`+0.00%`) | 12,390 (`+0.00%`) |
| `ifoot_32k` | 20,571 | 21,033 (`+2.25%`) | 21,033 (`+2.25%`) |
| `ifoot_48k` | 23,133 | 189,118 (`+717.52%`) | 189,118 (`+717.52%`) |
| `ifoot_64k` | 26,516 | 210,111 (`+692.39%`) | 210,111 (`+692.39%`) |
| `ifoot_128k` | 252,097 | 252,097 (`+0.00%`) | 252,097 (`+0.00%`) |
| `ifoot_256k` | 336,066 | 336,066 (`+0.00%`) | 336,066 (`+0.00%`) |
| `interp_48k_jalr` | 109,262 | 267,932 (`+145.22%`) | 267,932 (`+145.22%`) |
| `ctx_switch_4x12k` | 78,308 | 133,352 (`+70.29%`) | 130,280 (`+66.37%`) |

### 3.4 Orthogonal 24-Counter TMA PMU Decomposition & Architectural Findings

| Benchmark (`Config`) | `FE% / BE%` | `ic_miss` (`MPKI`) / `ic_cyc` | `dc_miss` (`MPKI`) / `wb` | `phys_sq` / `eff_sq` | `phys_mshr_b` / `eff_mshr` | `cmt_blk` (`st` / `ld`) | `redir_jalr` / `btb_miss` / `ftq_empty` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `general_stress_rv64gcv` (`I64_D64`) | `15.0%` / `52.5%` | `78` (`0.3`) / `507` | `4035` (`13.5`) / `4192` | `89176` / `85013` | `5830` / `684` | `83242` / `25804` | `1555` / `1945` / `61817` |
| `general_stress_rv64gcv` (`I32_D32_2WAY`) | `13.8%` / `54.9%` | `78` (`0.3`) / `507` | `5060` (`16.9`) / `3970` | `85970` / `82799` | `11922` / `661` | `82940` / `36588` | `1555` / `1945` / `59223` |
| `ifoot_48k` (`I64_D64`) | `35.1%` / `0.0%` | `1` (`0.0`) / `14` | `0` (`0.0`) / `0` | `0` / `0` | `0` / `0` | `0` / `0` | `1` / `2` / `6` |
| `ifoot_48k` (`I32_D64`) | `86.5%` / `0.0%` | `4613` (`62.5`) / `41510` | `0` (`0.0`) / `0` | `0` / `0` | `0` / `0` | `0` / `0` | `1` / `2` / `6` |
| `interp_48k_jalr` (`I64_D64`) | `33.7%` / `1.6%` | `226` (`1.2`) / `1774` | `2` (`0.0`) / `0` | `0` / `0` | `0` / `0` | `51` / `6800` | `4082` / `7404` / `4223` |
| `interp_48k_jalr` (`I32_D64`) | `63.8%` / `1.5%` | `5125` (`26.6`) / `42199` | `2` (`0.0`) / `0` | `0` / `0` | `0` / `0` | `205` / `8551` | `4082` / `7377` / `4224` |
| `ctx_switch_4x12k` (`I64_D64`) | `76.5%` / `0.4%` | `1585` (`31.9`) / `14197` | `4205` (`84.5`) / `817` | `0` / `0` | `172` / `12` | `6` / `24541` | `16` / `4` / `6249` |
| `ctx_switch_4x12k` (`I32_D64`) | `85.1%` / `0.2%` | `3115` (`62.6`) / `27967` | `4209` (`84.6`) / `817` | `0` / `0` | `84` / `40` | `12` / `26284` | `16` / `6` / `6249` |
| `ctx_switch_4x12k` (`I32_D32_2WAY`) | `84.4%` / `0.3%` | `3116` (`62.6`) / `27977` | `8035` (`161.5`) / `2705` | `0` / `0` | `136` / `42` | `0` / `48820` | `16` / `10` / `3181` |
| `d_reuse_48k` (`I64_D64`) | `1.2%` / `7.1%` | `0` (`0.0`) / `0` | `3` (`0.0`) / `0` | `0` / `0` | `0` / `0` | `1` / `131` | `1` / `0` / `9806` |
| `d_reuse_48k` (`I32_D32_2WAY`) | `0.4%` / `67.1%` | `0` (`0.0`) / `0` | `7815` (`82.1`) / `2736` | `0` / `0` | `22674` / `0` | `1` / `37452` | `1` / `0` / `34562` |
| `d_reuse_64k` (`I64_D64`) | `1.2%` / `9.0%` | `0` (`0.0`) / `0` | `63` (`0.7`) / `27` | `239` / `181` | `0` / `0` | `83` / `580` | `1` / `0` / `11384` |
| `d_reuse_64k` (`I32_D32_2WAY`) | `0.1%` / `89.4%` | `0` (`0.0`) / `0` | `15034` (`157.9`) / `6135` | `191829` / `185591` | `43973` / `7032` | `91944` / `77123` | `1` / `0` / `93862` |
| `d_conflict_3way_12k` (`I64_D64`) | `3.6%` / `14.0%` | `0` (`0.0`) / `1` | `0` (`0.0`) / `0` | `0` / `0` | `0` / `0` | `0` / `3` | `1` / `0` / `7383` |
| `d_conflict_3way_12k` (`I32_D32_2WAY`) | `0.1%` / `80.8%` | `0` (`0.0`) / `0` | `4440` (`143.6`) / `843` | `0` / `0` | `14993` / `10152` | `0` / `23288` | `1` / `0` / `25783` |
| `d_conflict_4way_16k` (`I64_D64`) | `3.8%` / `6.6%` | `0` (`0.0`) / `0` | `0` (`0.0`) / `0` | `0` / `0` | `0` / `0` | `0` / `3` | `1` / `0` / `420` |
| `d_conflict_4way_16k` (`I32_D32_2WAY`) | `0.1%` / `89.5%` | `0` (`0.0`) / `0` | `8540` (`265.1`) / `1280` | `0` / `0` | `33291` / `8577` | `0` / `53398` | `1` / `0` / `3484` |

Key root-cause insights directly established by the orthogonal PMU:
1. **Exact `(32 KiB, 64 KiB]` L1I Cliff (`I32/D64`):** `ifoot_16k` (`+0.00%`) and `ifoot_32k` (`+1.17%`) fit in `I32`; `ifoot_128k/256k` (`+0.00%`) overflow both `I32` and `I64`. Inside `(32 KiB, 64 KiB]`, `ifoot_48k/64k` jump from `1–25` misses (`IPC 3.19`) on `I64` to `4,613–5,125` misses (`62.5 MPKI`, `IPC 0.666`, `FE=86.5%`, `+379%` at `imem=1` and `+718%` at `imem_first=18`) on `I32`.
2. **Indirect-Branch Interpreter (`interp_48k_jalr`):** Exercises `4,082` true non-return indirect `jalr x0, 0(t6)` redirects (strictly avoiding RISC-V alternate link register `x5/t0` RAS hint) and `7,404` BTB128 misses across 256 × 192 B (`48 KiB`) handlers. Even under heavy BTB-miss pressure, shrinking L1I to `32 KiB` raises `ic_miss` from `226 -> 5,125` (`fe_icache_miss_cyc` `1,792 -> 42,199`), costing **`+75.25%`** (`+145.22%` under `imem_first=18`).
3. **Multi-Context Switching (`ctx_switch_4x12k`):** Four `12 KiB` contexts placed at `16 KiB` stride (exact 2-way way size) double L1I misses (`1,585 -> 3,115`, `+56.46%` on `I32/D64`, `+70.29%` at `imem_first=18`). On `I32/D32 2-way`, L1D misses also nearly double (`4,205 -> 8,035`) and dirty writebacks triple (`817 -> 2,705`); at `dmem=18`, those D-misses partly hide under the heavy `84.4%` FE I-miss shadow (`cmt_blk_load_miss` rises `26,284 -> 48,820`), but at `dmem=40` they break out (`BE` surges `36.5% -> 76.3%`, `cmt_ld=62,933`, net `+58.97%` vs `+47.75%` for `I32/D64`).
4. **Clean Separation of `D32 2-way` Capacity vs Associativity Cliffs:**
   - **Pure Capacity Cliff (`d_reuse_48k`, non-power-of-2 12 KiB stream spacing):** `dc_miss` jumps `3 -> 7,815` (`82.1 MPKI`, `2,736` dirty WBs, `phys_sq=0`), regressing **`+181.28%`** (`lat18`) and **`+309.79%`** (`lat40`).
   - **Pure 2-Way Associativity Cliff (`d_conflict_3way_12k`, `d_conflict_4way_16k`):** Total live data is only **`12–16 KiB` (`37.5–50%` of D32 capacity!)** spaced at `16 KiB` stride. `D64 4-way` incurs **0 L1D misses** (`IPC 3.65–4.04`), whereas `D32 2-way` incurs `4,440–8,540` conflict misses (`144–265 MPKI`, `eff_blk_mshr=8.6–10.2k`, `cmt_ld=23.3–53.4k`), regressing **`+334.48%` to `+763.99%`** at `lat18` and **`+592.16%` to `+1,124.28%`** at `lat40`!
   - **Coupled Capacity + Conflict + SQ-Drain Collapse (`d_reuse_64k`, `d_reuse_128k`):** With 4 streams spaced `16 KiB`/`32 KiB` apart (power-of-2 aliasing into the same 2-way sets), `D32 2-way` triggers `6,135` dirty evictions that saturate the 24-entry SQ for **`96.5–96.8%` of all cycles** (`phys_sq_full=191,829 / 198,763` on `d_reuse_64k`, `+742.79%` at `lat18` and `+1,218.58%` at `lat40`!).

---

## 4. Deliverable 2 (cont.): Real `ICsprout55` Vendor `.v` SRAM Core Simulation

Compiled `w4_chimera_mpu_top` (`ENABLE_TILE_L0=1`, `ENABLE_TMA_PMU=1`, `dmem_latency=18`, Verilator `--timing`) directly against all 5 unmodified official vendor `ics55_ecos_sram_*.v` timing models (`USE_ICS55_HARD_SRAM=1`: `136 / 126 / 86` real hard macros) and compared against `USE_ICS55_HARD_SRAM=0` behavioral SRAM across `CoreMark` and `general_stress`:

| L1 Config (Vendor Macros) | Benchmark | `hard=1` Timed Cycles | `behav=0` Timed Cycles | Timed Instret / Commits | All 4 Spike Sig Words | All 52 TMA+Diag PMU Exact | `hard=1` vs `behav=0` Full `sim_cyc` (Delta) | Verdict |
| :--- | :--- | ---: | ---: | :---: | :---: | :---: | :---: | :---: |
| `I64_D64` (`136`) | `coremark_perf_rva23` | **`132,699`** | **`132,699`** | `307,435` / `380,578` | **4/4 EXACT** | **52/52 EXACT** | `168,967` vs `168,967` (`+0`) | **PASS** |
| `I64_D64` (`136`) | `general_stress_rv64gcv` | **`268,115`** | **`268,115`** | `299,328` / `371,592` | **4/4 EXACT** | **52/52 EXACT** | `399,914` vs `399,871` (`+43`) | **PASS** |
| `I32_D64` (`126`) | `coremark_perf_rva23` | **`132,699`** | **`132,699`** | `307,435` / `380,578` | **4/4 EXACT** | **52/52 EXACT** | `168,967` vs `168,967` (`+0`) | **PASS** |
| `I32_D64` (`126`) | `general_stress_rv64gcv` | **`268,115`** | **`268,115`** | `299,328` / `371,592` | **4/4 EXACT** | **52/52 EXACT** | `399,914` vs `399,871` (`+43`) | **PASS** |
| `I32_D32_2WAY` (`86`) | `coremark_perf_rva23` | **`132,699`** | **`132,699`** | `307,435` / `380,578` | **4/4 EXACT** | **52/52 EXACT** | `168,967` vs `168,967` (`+0`) | **PASS** |
| `I32_D32_2WAY` (`86`) | `general_stress_rv64gcv` | **`277,446`** | **`277,446`** | `299,328` / `371,592` | **4/4 EXACT** | **52/52 EXACT** | `409,796` vs `409,754` (`+42`) | **PASS** |

> [!NOTE]
> **Post-Timer `sim_cycles` Transparency (`+42/+43` cycles on `general_stress` with `ENABLE_TILE_L0=1`):** On all 6 vendor-vs-behavioral pairs, `start_mcycle`, `end_mcycle`, `timed_cycles`, `timed_instret`, total `commits`, all 4 Spike signature words, and all 52 hardware TMA/diag PMU counters are **100% cycle-exact and bit-exact** (`0` cycle drift across the entire timed kernel). The small `+42/+43` cycle delta occurs strictly *after* `end_mcycle` during program teardown (`381,490 -> 399,914`) and is caused by `rtl/core/mosaic_tile_l0_bank.sv:845-851`, which intentionally switches the 16x Tile-L0 macros from legacy behavioral `1R1W` (`USE_ICS55_HARD_SRAM=0`) to strict single-port `1RW` hard-SRAM arbitration (`upd_fire_c > scrub_fire_c > lk_hit_o > fill_ok_c`) under `USE_ICS55_HARD_SRAM=1`. All L1I (`mosaic_mshr.sv`) and L1D (`mosaic_cache_bank.sv`) vendor macros are 100% cycle-identical to behavioral arrays.

---

## 5. Final Verification, Lint, Synthesis & Hygiene Gates

| Gate | Scope | Result |
| :--- | :--- | :---: |
| **Verilator `-Wall` Lint** | `mosaic_mshr.sv`, `mosaic_cache_bank.sv`, `w4_chimera_mpu_top` (`I64/D64`, `I32/D64`, `I32/D32 2-way`) | **PASS (0 warnings)** |
| **Yosys `read_slang` (`--std 1800-2017 -DSYNTHESIS`)** | `mosaic_mshr` (`256x4`, `256x2`, neg `128x4`), `mosaic_cache_bank` (`128x4`, `128x2`, neg `64x4`), `w4_chimera_mpu_top` | **PASS (`0 $dlatch/$div/$mod`)** |
| **R01 Oracle Check** (`tools/chimera/isa_oracles.py --check-r01`) | 14 Chimera RTL files | **PASS (`R01 == 0`)** |
| **Docs & Whitespace Gate** (`tools/check_docs.py`) | Plan graph, 330 local links, git whitespace | **PASS (`git_whitespace: PASS`)** |
| **File Isolation Gate** (`git diff --stat`) | Strictly inside Track 27.2A allow-list | **PASS** |

## 6. Reproducible Commands

```bash
# 1. Build & Spike-verify all 20 benchmarks
python3 -B scripts/run_w27_w4_l1_shootout.py --phase bench

# 2. Positive (136 / 126 / 86 macros) & negative (128x4 fast-fail) elaboration proof
python3 -B scripts/run_w27_w4_l1_shootout.py --phase elab

# 3. Full 20-benchmark W4 L1 shootout (dmem=18, dmem=40, imem_first=18)
python3 -B scripts/run_w27_w4_l1_shootout.py --phase shootout -j 3

# 4. Real ICsprout55 vendor .v SRAM simulation (CoreMark + general_stress, all 3 L1 configs)
python3 -B scripts/run_w27_w4_l1_shootout.py --phase vendor -j 3
```
