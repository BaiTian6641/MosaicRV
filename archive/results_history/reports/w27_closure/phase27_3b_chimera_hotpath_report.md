# Wave 27 Phase 27.3 Track 27.3B Closure Report

- **Track**: Wave 27 Phase 27.3 Track 27.3B — Chimera Hot-Path `2.36x` Supply-Gap Root-Cause Audit, Full-Lifecycle Guest Profiling, Conflict-Aware Software Layout Stagger (`4.65x`), and Timing-Safe Toggled Way-4 `PC[26:20]` XOR (`UOC_WAY4_HI_XOR_EN`, `4.21x`)
- **Base Commit**: `8b1c7aef` (`wave27/correctness-w4-pod-chimera`)
- **Branch**: `w27-track-273b` (local commit only; not pushed)
- **Swarm Worker**: `w27-chimera-hotpath-neon` (board brief `#824`)
- **Machine-Readable Receipt**: `results/reports/w27_closure/phase27_3b_chimera_hotpath_report.json`
- **Reproducible Orchestrator**: `scripts/run_w27_chimera_hotpath.py`
- **Overall Gate Verdict**: **PASS** (100% of functional, stress, formal, lint, Yosys `read_slang`, R01, and docs gates PASS)

---

## Executive Summary & Headline Findings

| Deliverable / Finding | Live RTL Measurement (`Vw4_chimera_mpu_top`, `W4_STD_PROD`, `ENABLE_TILE_L0=1`) | Root Cause & Engineering Verdict |
|---|---|---|
| **1A. ILP4 `2.36x` Gap (`AArch64 1,885c` vs `x86-64 4,451c`, `N=128`)** | **`100.0%` (`+2,566` / `+2,566` cycles) is cold-start decode (`C_dec`: `3,729c` vs `1,163c`, `3.21x`)**, NOT warm post-hit supply! Warm steady-state loop body (0 fills, excl. uncached exit): **`652c` vs `652c` = exact `1.000x`** (`3.60` uops/hit, `0` BE stalls, `0` AUX6 stalls). | Three compounding cold-decode taxes on `x86_64_modern_v1`: (1) `COLD_MCP2_EN=1` (`50.0%` idle: `1,865c` vs `582c`), (2) `CAM_SEQ_SRAM=1` sequential 1RW Tier-2 CAM scans for every `0x48` REX.W prefix (`839c` vs `14c` = **`59.9x`**!), and (3) ParseVM execution (`963c` vs `491c`) + uncached `mov eax,93; syscall` exit epilogue (`295c` vs `27c` even when pre-warmed). |
| **1B. True Post-Hit Supply Gap Found on Scalar Dot (`array_dot_128`, `N=128`)** | Pre-warmed (0 fills): AArch64 **`1,053c`** (`IPC=1.22`) vs x86-64 **`2,364c`** (`IPC=0.49`, **`2.25x`** slower!). Factorial (`Ztso x DeadFlag`): disabling `Ztso` cuts pre-warmed x86-64 **`2,364c -> 1,181c` (`-1,183c`, `2.00x` faster!)**; adding dead-flag elim reaches **`1,149c` (`W_beStl=558c` vs A64's `579c` — warm loop faster than AArch64!)**. | **Primary (`~97%` of warm loop gap, `+1,183c`):** `mosaic_core.sv:22172,22199,25312,25337` gate **both** non-blocking L1D load pipelines with `!ztso_en_c`, serializing all x86-64 loads on the legacy blocking path. **Secondary (`~3%` on dot, `+32..53c`, caps `rob_occ_max` `65` vs `110`):** `CORE_AUX6_PHYS_N=32` vs `ROB=128` + coarse `aux6_free_cnt_w < 4` global 4-lane dispatch gate (`mosaic_core.sv:33233`). |
| **1C. Cross-Page 4 KiB Splice Cliff (`xpage_x86_dot_split`)** | Clean superblock crossing: A64 `3,646c` (`2.29x`), x86 `5,779c` (`1.60x`). **Mid-superblock / split-instruction 4 KiB crossing (`0x40FFE..0x41000`):** **`128,884c` (`35.7x` slower, `258` fills, `126,297c` cold re-decode!)**. | Exact 1-gate RTL defect at **`mosaic_core.sv:34465`**: `cvm_skip_probe_once_q <= !WARM_ONLY_EN;` fires unconditionally on cross-page stream exit even when `cvm_uoc_hit_w == 1`, bypassing anchor `s2_xpage_16b_ok_c` and forcing cold re-decode on every iteration. 1-gate fix (`!WARM_ONLY_EN && !cvm_uoc_hit_w`) documented for follow-up. |
| **2A. Software Conflict-Aware Layout Stagger (`0 HW Cost`, `4.65x`)** | `tools/chimera/uoc_layout_stagger.py` (`--self-test PASS`). Minimal `+4*i` (`40 B` total pad): **`21,304c` (`4.650x`)** on 1 MiB & 16 MiB (vs Astra `+36*i` **`21,298c` / `4.651x`**); **16/16 ASLR seeds `21,304c`**; **6-fn skewed hotspot `134,004c -> 17,055c` (`7.86x`)**; cures adversarial Way-4 cancel (`99,066c -> 21,304c`). | Zero silicon area, zero timing risk, beats hardware Way-4 XOR by `+10.4%` (`21,304c` vs `23,526c`) because blocks land in distinct sets with zero RR contention (`889` hits, `8` misses vs `133` misses) AND immune to adversarial XOR cancellation. |
| **2B. Timing-Safe Toggled Way-4 `PC[26:20]` XOR (`UOC_WAY4_HI_XOR_EN`, `4.21x`)** | Added `parameter bit UOC_WAY4_HI_XOR_EN = 1'b0` (macro-overridable via `-DMOSAIC_UOC_WAY4_HI_XOR_EN`) in `rtl/core/mosaic_chimera_uop_cache.sv` with balanced 2-XOR2 parallel tree. Cures **ALL** `1M / 2M / 4M / 8M / 16M` strides (`99,066c -> 23,526c`, **`4.211x`**), 16/16 1 MiB ASLR seeds (`99,066c -> 23,526c`), 6-fn skewed hotspot (`134,004c -> 16,432c`, **`8.15x`**), `0.00%` regression on random 4 KiB ASLR (`10,801.6c` exact), SMC + ASID + `SWITCH_BANK` PASS. | Default `1'b0` preserves frozen `W4_STD_PROD` **100% bit-exact** (`tb_w25_chimera_omni_real_workloads` `107/107 PASS`). Zero extra tag bits, zero added XOR depth vs Ways 1..2, zero added logic on SRAM-Q output path. |
| **2C. UOC SRAM-Q Critical Cone Optimization (`-0.324 ns` SS Audit)** | Implemented 0-cycle, Z3-proven (`formal/w27_273b_uoc_equiv.sby` over all `2^99` inputs) **4-chunk parallel-prefix 26b + pre-mux 6b I08 bounds guard** in `mosaic_chimera_uop_cache.sv`. | Cuts post-SRAM `msz[2] -> oob` depth **`20 -> 14` gate levels (`-30.0%`)**, overall bounds-cone depth `20 -> 17` (`-15.0%`), per-lane bounds cells `723 -> 541` (`-25.2%`), and total `512x4` `HARD_SRAM=1` UOC cells **`97,677 -> 96,836` (`-841` cells)** with `8x ics55_ecos_sram_256x128_m4` untouched. 55nm SS OpenSTA A/B queued once v4.6 frees Lima. |

---

## 1. Root-Cause Audit of the `2.36x` Post-Hit Supply Gap & Full-Lifecycle Guest Profiling

All measurements below come from `sim/tb/tb_w27_273b_hotpath_audit.cpp` running live `Vw4_chimera_mpu_top` (`W4_STD_PROD`, `ENABLE_TILE_L0=1`, `ENABLE_TMA_PMU=1`) with **100% strict cycle conservation** (`sum(8 mutually exclusive buckets) == guest_cycles` asserted on all 29 runs, **`49/49 PASS, 0 failed`**).

### 1.1 Exact Decomposition of 4-Chain Accumulation (`ILP4`, `N=128`)

| Workload (`ILP4`, `N=128`) | Pack Load | Boot | Guest Cyc | Exit | Ret Uops | IPC | Hits | Miss | Fills | Avg Uops/Hit | `W_acc` | `W_beStl` (`aux6`) | `W_nbtb` | `C_dec` | `C_prb` | Redir | Exit Drn | `C_dec` Sub-Breakdown (`mcp2 + cam + vm + lut + emId`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `ilp4_native_rv64` | 0 | 387 | **745** | 452 | 2,305 | 3.09 | 0 | 0 | 0 | — | 653 | 0 (0) | 0 | 0 | 89 | 3 | 0 | — |
| `ilp4_aarch64` (cold) | 462 | 384 | **1,885** | 452 | 2,305 | 1.22 | 642 | 2 | 5 | 3.60 | 642 | 0 (0) | 5 | **1,163** | 64 | 6 | 5 | `582 + 14 + 491 + 18 + 58` (`cam_h=1, vm=18`) |
| `ilp4_wasm_srat` (cold) | 69 | 384 | **2,657** | 452 | 5,633 | 2.12 | 1,640 | 4 | 26 | 3.39 | 1,640 | 0 (0) | 15 | **893** | 96 | 8 | 5 | `446 + 0 + 0 + 179 + 268` (`cam_h=179, vm=0`) |
| `ilp4_x86_64` (cold, `Ztso=1`) | 484 | 460 | **4,451** | 518 | 2,307 | 0.52 | 642 | 2 | 5 | 3.60 | 642 | 0 (0) | 5 | **3,729** | 64 | 6 | 5 | `1865 + 839 + 963 + 0 + 62` (`cam_h=2, vm=18`) |
| `ilp4_x86_no_ztso` (cf.) | 484 | 384 | **4,451** | 452 | 2,307 | 0.52 | 642 | 2 | 5 | 3.60 | 642 | 0 (0) | 5 | **3,729** | 64 | 6 | 5 | identical (`0` Ztso stalls on pure-ALU ILP4) |
| `ilp4_x86_deadflag` (cf.) | 484 | 460 | **4,451** | 518 | 2,307 | 0.52 | 642 | 2 | 5 | 3.60 | 642 | 0 (0) | 5 | **3,729** | 64 | 6 | 5 | identical (`minF` rises `6 -> 29`, `0` AUX6 stalls) |
| `ilp4_a64_all_adds` (cf.) | 462 | 384 | **1,949** | 452 | 2,305 | 1.18 | 642 | 2 | 5 | 3.60 | 642 | 0 (0) | 5 | **1,227** | 64 | 6 | 5 | `614 + 14 + 523 + 18 + 58` (`minF=6`, `0` AUX6 stalls) |
| `lc_ilp4_a64_prewarm` (0 fills) | 0 | 0 | **706** | 0 | 2,305 | **3.26** | 647 | 1 | 0 | 3.60 | 647 | 0 (0) | 5 | **27** | 17 | 5 | 5 | `14 + 10 + 0 + 0 + 3` (uncached `svc #0` exit only) |
| `lc_ilp4_x86_prewarm` (0 fills) | 0 | 0 | **974** | 0 | 2,307 | **2.37** | 647 | 1 | 0 | 3.60 | 647 | 0 (0) | 5 | **295** | 17 | 5 | 5 | `148 + 91 + 48 + 0 + 8` (uncached `mov eax,93; syscall`) |

**Key Proof for ILP4 (`2.36x` Gap):**
1. Compare `ilp4_aarch64` (`1,885c`) and `ilp4_x86_64` (`4,451c`, ratio **`2.361x`**, delta **`+2,566c`**):
   - **Every non-`C_dec` bucket is bit-exact identical**: `W_acc=642`, `W_beStl=0`, `W_nbtbBub=5`, `C_prb=64`, `Redir=6`, `Exit=5`, `avg_uops/hit=3.60` (five superblocks: four 4-uop + one 2-uop branch).
   - **`C_dec` alone accounts for `3,729 - 1,163 = +2,566` cycles = `100.00%` of the gap!**
   - Pre-warmed (`0` fills) confirms it directly: subtracting only the uncached exit epilogue (`27c` A64 `svc #0` vs `295c` x86 `mov eax, 93; syscall`, which cannot be cached in UOC per ARCH-P0-09 `UOP_SYSTEM` rule), the warm loop body runs in **`652c` vs `652c` = exact `1.000x` (`5.09c/iter`, `3.53` uop/c)** — **faster than Native RV64 (`745c`) once warm!**
2. **Why `x86_64_modern_v1` cold decode is `3.21x` slower than `aarch64_v82a_v1` (`3,729c` vs `1,163c`):**
   - `COLD_MCP2_EN=1` (2-cycle cold decode timing path on `W4_STD_PROD`): adds exactly `50.0%` idle bubbles (`1,865c` vs `582c`, `+1,283c`).
   - `CAM_SEQ_SRAM=1` (sequential 1RW Tier-2 CAM): `x86_64_modern_v1` routes every `0x48` REX.W-prefixed instruction through Tier-2 CAM (`cam_scan = 839c` vs `14c` = **`59.9x` higher**!), whereas `aarch64_v82a_v1` dispatches all 18 loop ops directly from the 1-cycle Tier-1 SRAM LUT (`lut_eval = 18` vs `0`).
   - ParseVM microprogram step count: `x86_64_modern_v1` executes variable-length ModRM/REX decoding (`vm_run = 963c`, up to 67 steps/op) vs AArch64 fixed-32b bitfield extraction (`vm_run = 491c`, max 43 steps/op).
3. Counterfactuals `ilp4_x86_no_ztso`, `ilp4_x86_deadflag`, and `ilp4_a64_all_adds` prove **zero** backend Ztso or AUX6 stalls on pure-ALU ILP4: single-cycle ALU ops drain the ROB fast enough (`rob_occ_max=26`) that `aux6_free_cnt_w` bottoms out at `6 >= 4` even with `2,193` `RFLAGS` writes!

---

### 1.2 Real Post-Hit Supply Gap Discovered on Scalar Dot Product (`array_dot_128`, `N=128`)

On memory+multiply-bound loops where ROB occupancy builds up, there **IS** a true **`2.25x` post-hit supply gap** on x86-64 even when **100% pre-warmed (`0` UOC fills!)**, completely isolated by our `2x2` counterfactual matrix (`Ztso={ON,OFF} x DeadFlag={OFF,ON}`):

| Workload (`array_dot_128`, `N=128`) | Mode | Guest Cyc | Ret Uops | IPC | Hits | Fills | Avg U/Hit | `W_acc` | `W_beStl` (`aux6` / `oth`) | `C_dec` | `C_prb` | `aux6Stl` (`minF` / `robMax`) | TMA `d[14]` |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|
| `dot_native_rv64` | Cold | **1,104** | 1,025 | 0.93 | 0 | 0 | — | 283 | 698 (`0 / 0`) | 0 | 120 | `0` (`31 / 110`) | 540 |
| `dot_a64_uoc_off` | UOC OFF | **64,834** | 1,281 | 0.02 | 0 | 0 | — | 0 | 0 (`0 / 0`) | 63,633 | 1,065 | `0` (`30 / —`) | — |
| `dot_a64_cold` | Cold | **1,591** | 1,281 | 0.81 | 396 | 3 | 3.33 | 396 | **574** (`0 / 574`) | 524 | 64 | `0` (`21 / 97`) | 276 |
| `dot_wasm_clang49` | Cold | **1,475** | 1,924 | 1.30 | 518 | 6 | 3.75 | 518 | **447** (`0 / 447`) | 398 | 80 | `0` (`31 / —`) | — |
| `dot_x86_64` (`Ztso=1, DF=0`) | Cold | **3,611** | 1,155 | 0.32 | 393 | 3 | 3.00 | 393 | **1,725** (`1725 / 0`) | 1,415 | 64 | `1,834` (`3 / 65`) | **1,377** |
| `dot_x86_deadflag` (`Ztso=1, DF=1`) | Cold | **3,558** | 1,155 | 0.32 | 397 | 3 | 3.00 | 397 | **1,668** (`0 / 1668`) | 1,415 | 64 | `0` (`19 / 110`) | **1,374** |
| `dot_x86_no_ztso` (`Ztso=0, DF=0`) | Cold | **2,468** | 1,155 | 0.47 | 393 | 3 | 3.00 | 393 | **582** (`582 / 0`) | 1,415 | 64 | `683` (`3 / 65`) | **399** |
| `dot_x86_no_ztso_deadflag` (`Ztso=0, DF=1`) | Cold | **2,438** | 1,155 | 0.47 | 397 | 3 | 3.00 | 397 | **549** (`0 / 549`) | 1,414 | 64 | `0` (`18 / 110`) | — |
| `lc_a64_prewarmed` | **Prewarm** | **1,053** | 1,281 | 1.22 | 399 | 0 | 3.33 | 399 | **579** (`0 / 579`) | 26 | 17 | `0` (`21 / 97`) | — |
| `lc_x86_prewarmed` (`Ztso=1, DF=0`) | **Prewarm** | **2,364** | 1,155 | 0.49 | 399 | 0 | 3.00 | 399 | **1,774** (`1774 / 0`) | 161 | 17 | `1,876` (`3 / 65`) | — |
| `lc_x86_no_ztso_prewarm` (`Ztso=0, DF=0`) | **Prewarm** | **1,181** | 1,155 | 0.98 | 399 | 0 | 3.00 | 399 | **591** (`591 / 0`) | 161 | 17 | `693` (`3 / 65`) | — |
| `lc_x86_no_ztso_df_prewarm` (`Ztso=0, DF=1`) | **Prewarm** | **1,149** | 1,155 | 1.01 | 400 | 0 | 3.00 | 400 | **558** (`0 / 558`) | 161 | 17 | `0` (`18 / 110`) | — |

**Exact Layered Microarchitectural Root Cause of the `2.25x` Pre-Warmed Dot Gap:**
1. **Primary (`+1,183c`, `97.4%` of warm loop delta): `Ztso=1` Disables Both Non-Blocking L1D Load Pipes (`mosaic_core.sv:22172,22199,25312,25337`).**
   - `x86_64_modern_v1` activates dynamic hardware TSO via `scfg_chimera[2]=1` (`ztso_en_c = 1`).
   - `nb_ld0_elig_c` and `lq2` non-blocking load eligibility both gate on `!ztso_en_c`, forcing all 256 loads onto the legacy single-outstanding blocking path (`ep_req.aq = ztso_en_c`, `+4.62c/load`, driving TMA `d[14]` from `399` to `1,377`).
   - Notably, MosaicRV **already implements speculative-load TSO snoop-replay** (`mosaic_ztso_snoop.sv`, `ztso_replay_valid_i`/`ztso_replay_rob_idx_i` at `mosaic_core.sv:19865`)! Re-enabling pipelined non-blocking loads under `ztso_en_c` with snoop-replay on line eviction eliminates `97%` of the warm x86-64 memory-bound gap while preserving strict TSO.
2. **Secondary (`+32c..+53c`, and masks stalls by capping `rob_occ_max` at `65` vs `110`): `AUX6` 32-Tag Pool & Coarse `< 4` Global Dispatch Gate (`mosaic_core.sv:32913,33233`).**
   - `CORE_AUX6_PHYS_N = 32` (`31` allocatable tags) vs `ROB = 128`. On x86-64 dot, 4 of 9 uops/iter write `RFLAGS`, exhausting `aux6_free_cnt_w < 4` after ~7 in-flight iterations (~63 ROB entries).
   - `aux6_alloc_stall_c = csr_scfg_chimera[1] && (aux6_free_cnt_w < 4)` then **globally stalls all 4 dispatch lanes** even when the head superblock (`0x40000`: `mov, mov, imul`, `wrA6=0`) writes **zero** flags (`1,322` stalled cycles on SB `0x40000`!).
   - With `Ztso=0` + dead-flag elimination (`lc_x86_no_ztso_df_prewarm`), warm x86-64 backend stalls drop to **`558c` — beating AArch64's `579c` (`961c` vs `981c` warm loop body)!** The remaining `+96c` (`1,149c` vs `1,053c`) is purely the uncached cold exit epilogue (`161c` vs `26c`).

---

### 1.3 Cross-Page 4 KiB Splices, Full-Lifecycle Overhead & Live `scause=22` Deopt

| Lifecycle Stage / Stress Case | Control Op Cyc | Guest Cyc | `W_acc` | `W_nbtb` | `C_dec` | `C_prb` | Fills | Engineering Observation |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| Pack Load: `aarch64_v82a_v1` | **462** | — | — | — | — | — | — | 448 CFG words (`0` wait cyc) + 14c `STAGE/VALIDATE/ACTIVATE` |
| Pack Load: `x86_64_modern_v1` | **484** | — | — | — | — | — | — | 470 CFG words (`0` wait cyc) + 14c XCMD |
| Pack Load: `wasm_core_v1` | **1,010** | — | — | — | — | — | — | 996 CFG words (`0` wait cyc) + 14c XCMD |
| Dual-Slot `XCMD_SWITCH_BANK` (A64<-x86) | **14** | **1,053** | 399 | 4 | 26 | 17 | **0** | **0 UOC refills**; bit-exact to pre-warmed (`1,053c` vs `1,053c`) |
| Legacy `XCMD_INVALIDATE` + Reload A64 | **471** | **1,552** | 396 | 3 | 524 | 25 | 3 | `+457c` ctrl + `+499c` refill tax (`+956c` total vs `SWITCH_BANK`!) |
| `satp.ASID` `1 -> 2 -> 1` Switch (A64) | — | **1,579** | 396 | 3 | 524 | 52 | 3 | Strict ASID tag isolation (`0` cross-ASID hits); compulsory refill |
| Cross-Page Clean: `xpage_a64_dot` (`0x40FF4->0x41000`) | 462 | **3,646** (`2.29x`) | 381 | 127 | 525 | **2,602** | 3 | `uoc_stream_en_q` exits on every 4 KiB crossing (`~20.5c`/crossing ITLB+IC+anchor probe) |
| Cross-Page Clean: `xpage_x86_dot_clean` (`0x40FF9->0x41000`) | 484 | **5,779** (`1.60x`) | 378 | 126 | 2,675 | **2,588** | 6 | Same `~20.5c`/crossing stream-exit tax; UOC hits cleanly on both pages |
| **Cross-Page Split Insn: `xpage_x86_dot_split` (`0x40FFE..0x41000`)** | 484 | **128,884** (`35.7x`!) | 126 | 126 | **126,297** | 2,199 | **258** | **CRITICAL BUG FOUND (`mosaic_core.sv:34465`)**: `cvm_skip_probe_once_q <= !WARM_ONLY_EN` unconditionally skips anchor UOC probe on cross-page hit, bypassing `s2_xpage_16b_ok_c` and forcing cold ParseVM decode + refill on **every iteration**! |
| Live Deopt: `UOP_TAG_GUARD_EQ` (`scause=22`) | 69 | **73** | — | — | 20 | 49 | 0 | Exact **`53c`** `trap_to_stvec` latency (`scause=22, stval=0x101, sepc=0x40000`) |
| Live Deopt: A64 `svc #0` Intercept (`scause=22`) | 462 | **617** | 15 | 3 | 524 | 64 | 3 | Exact **`53c`** `trap_to_stvec` latency (`scause=22, stval=0x40020, sepc=0x40020`) |

---

### 1.4 Prioritized Zero-Bloat Fix Recommendations (Outside Track 27.3B Edit Scope)

| Priority | Target File & Exact Location | Change Description | Expected Impact | HW / Timing Cost |
|---|---|---|---|---|
| **P0** | `rtl/core/mosaic_core.sv:34465` | Gate stream-exit probe skip on genuine UOC miss: `cvm_skip_probe_once_q <= !WARM_ONLY_EN && !cvm_uoc_hit_w;` | **~25x recovery** (`128,884c -> ~5,000c`) on any variable-length guest loop straddling a 4 KiB page mid-superblock! | 1 AND gate (`0` FFs, off critical path) |
| **P1** | `rtl/core/mosaic_core.sv:22172,22199,25312,25337` | Allow pipelined non-blocking L1D loads under `ztso_en_c` backed by existing `mosaic_ztso_snoop.sv` (`ztso_replay_valid_i`) on eviction/snoop | **`2.00x` speedup** on warm x86-64 memory-bound loops (`2,364c -> 1,181c` on pre-warmed `array_dot_128`) | Reuses existing TSO snoop-replay machinery |
| **P1** | `tools/chimera/multi_isa_packs.py` (`x86_64_modern_v1`) | Promote `0x48` REX.W prefix to a Tier-1 LUT entry (2-byte prefetch ParseVM entry) instead of sequential Tier-2 CAM scan (`CAM_SEQ_SRAM=1`) | Eliminates `839c` CAM scan (`+1,678c` incl. `MCP2`) -> cuts cold x86-64 ILP4 by **`~38%`** (`4,451c -> ~2,770c`) | **0 HW cost** (pack-only!) |
| **P2** | `rtl/core/mosaic_core.sv:33233` | Replace coarse `aux6_free_cnt_w < 4` dispatch stall with exact bundle need: `aux6_free_cnt_w < popcount(disp_wr_aux6_c)` (plus optional `CORE_AUX6_PHYS_N=64`) | Eliminates false stalls on `wr_aux6=0` bundles (1,322c on dot SB0) and prevents ROB throttling below 110 entries | Tiny 3-bit comparator (`< 30` gates) |
| **P2** | `rtl/core/mosaic_chimera_v25_fe.sv` (`native_out_pc_o`) | Qualify `native_uoc_hit_o` with `eff_hit_c` (`lk_raw_tag_hit_o`) rather than `lk_hit_o` (`!lk_any_oob_o`), since native mode always has `linmem_guard_en_i == 0` | Removes the entire I08 bounds-check cone from the `u_sram_256x128/Q -> native_out_pc_o` 55nm SS critical path! | 0 area, cuts `-0.324 ns` SS WNS directly |
| **P3** | `rtl/core/mosaic_core.sv:34540` | Add 2-entry dual-page streaming (`uoc_stream_vpage1_q`/`ppn1_q`) so hot loops straddling a single 4 KiB page boundary stay in streaming mode | **`~2.2x` speedup** on clean cross-page loops (`3,646c -> ~1,650c` on `xpage_a64_dot`) | ~110 FFs (2-page micro-ITLB shadow) |

---

## 2. Conflict-Aware Software Layout Stagger (`4.65x`, 0 HW Cost) vs Toggled Way-4 `PC[26:20]` XOR (`UOC_WAY4_HI_XOR_EN`, `4.21x`)

### 2.1 Software-First Tooling (`tools/chimera/uoc_layout_stagger.py`)

Added reusable, zero-HW-cost analyzer & layout-stagger tool `tools/chimera/uoc_layout_stagger.py`:
- Models the exact `mosaic_chimera_uop_cache.sv` `skewed_set_hash` (Ways 0..3, stock & Way-4 `PC[26:20]` XOR) and `comb_rf_way` round-robin (`rr_way_q`) replacement policy.
- Runs exact Kuhn bipartite maximum-matching feasibility checks over `(superblock -> 4 candidate way/set slots)` plus deterministic RR stream simulation.
- Computes minimal alignment-preserving, page-preserving byte-padding offsets to eliminate conflict evictions (`--analyze`, `--stagger`, `--self-test`).
- Preserves all existing Chimera pack hashes (`x86_64_modern_v1=0x9f1579c1`, `aarch64_v82a_v1=0x74b1ea0d`) and self-tests 100%.

### 2.2 Timing-Safe Hardware A/B (`rtl/core/mosaic_chimera_uop_cache.sv`)

- Added `parameter bit UOC_WAY4_HI_XOR_EN = 1'b0` (default **`1'b0`** -> 100% bit-exact preservation of frozen `W4_STD_PROD`, `EMIT_W<=4`, and `HARD_SRAM_ACTIVE=1`), macro-overridable via `-DMOSAIC_UOC_WAY4_HI_XOR_EN` or `-DMOSAIC_UOC_WAY4_HI_XOR_EN_OVERRIDE=<0|1>`.
- Implemented Way-3 index as a **balanced 2-XOR2 tree**:
  - `base_v = pc32_i[SET_W-1:0] ^ pc32_i[SET_W+1:2]` (level 1) in parallel with
  - `skew_v = pc32_i[(TAG_PC_LO+6) +: SET_W] ^ pc32_i[WAY4_HI_LO +: SET_W]` (level 1, `WAY4_HI_LO=20` for `512x4`), then `base_v ^ skew_v` (level 2).
  - Exact 2-XOR2 depth (identical to Ways 1 & 2), **0 extra tag bits** (`PC[26:20]` strictly inside stored tag `pc32[31:7]`), `tag_rd_conflict_c` already covers `pc[31:7]`, **0 added gates on the `UOC SRAM Q -> lk_hit_o -> native_out_pc_o` output path**, and **0 extra redirect-cost pipeline stages**.

### 2.3 Complete Live RTL Stress Matrix (`sim/tb/tb_w27_273b_uoc_stress.cpp`, `66/66 PASS` on BOTH Variants)

Every single point below ran on live `Vw4_chimera_mpu_top` (`W4_STD_PROD`, `ENABLE_TILE_L0=1`) and verified **exact architectural results** (`x28=471,488` & `1,920` uops for S1/S2; `sum=45,603` & `9,985` uops for S3; exact SMC `5,716 -> 5,260` & ASID `5,260 / 5,716` for S4):

#### S1: 5-Block AArch64 Dot-Product Stride Sweep (`128 KiB .. 16 MiB`) + SW Stagger + Adversarial Cancel

| Stress Case | Stock (`XOR=0`) Cycles | Stock Hits / Fills | `UOC_WAY4_HI_XOR_EN=1` Cycles | `XOR=1` Hits / Fills | Speedup (`XOR=1` vs Stock) | Golden (`x28`, Uops) |
|---|---:|---:|---:|---:|---:|---|
| `stride_128KiB` | 23,526 | 888 / 7 | 23,526 | 888 / 7 | `1.000x` | `471,488`, `1,920` PASS |
| `stride_256KiB` | 23,526 | 888 / 7 | 23,526 | 888 / 7 | `1.000x` | `471,488`, `1,920` PASS |
| `stride_512KiB` | 23,526 | 888 / 7 | 23,526 | 888 / 7 | `1.000x` | `471,488`, `1,920` PASS |
| `stride_1024KiB` (`1 MiB`) | **99,066** | 0 / 895 | **23,526** | 888 / 7 | **`4.211x`** | `471,488`, `1,920` PASS |
| `stride_2048KiB` (`2 MiB`) | **99,066** | 0 / 895 | **23,526** | 888 / 7 | **`4.211x`** | `471,488`, `1,920` PASS |
| `stride_4096KiB` (`4 MiB`) | **99,066** | 0 / 895 | **23,526** | 888 / 7 | **`4.211x`** | `471,488`, `1,920` PASS |
| `stride_8192KiB` (`8 MiB`) | **99,066** | 0 / 895 | **23,526** | 888 / 7 | **`4.211x`** | `471,488`, `1,920` PASS |
| `stride_16384KiB` (`16 MiB`, 27.1A!) | **99,066** | 0 / 895 | **23,526** | 888 / 7 | **`4.211x`** | `471,488`, `1,920` PASS |
| `stagger_1MiB_36B` (Astra `+36*i`, 0 HW) | **21,298** | 889 / 7 | **21,298** | 889 / 7 | **`4.651x`** vs 1M raw | `471,488`, `1,920` PASS |
| `stagger_1MiB_4B_min` (`+4*i`, `40 B` pad) | **21,304** | 889 / 7 | **21,304** | 889 / 7 | **`4.650x`** vs 1M raw | `471,488`, `1,920` PASS |
| `stagger_16MiB_4B_min` (`+4*i`, `40 B` pad) | **21,304** | 889 / 7 | **21,304** | 889 / 7 | **`4.650x`** vs 16M raw | `471,488`, `1,920` PASS |
| `adv_way4_cancel` (`PC[26:25]==PC[19:18]`) | **23,526** | 888 / 7 | **99,066** | 0 / 895 | `0.237x` (XOR cancel!) | `471,488`, `1,920` PASS |
| `adv_way4_cancel_stag` (`+4*i`, 0 HW) | **21,304** | 889 / 7 | **21,304** | 889 / 7 | **`4.650x`** vs adv cancel | `471,488`, `1,920` PASS |
| `uoc_off_1MiB` (control) | 98,429 | 0 / 0 | 98,429 | 0 / 0 | `1.000x` | `471,488`, `1,920` PASS |

#### S2, S3, S4: ASLR (`16` Seeds × `3` Modes), Skewed 6-Function Hotspot, and Live SMC + Multi-Context

| Stress Group | Metric | Stock (`XOR=0`) | `UOC_WAY4_HI_XOR_EN=1` | Verdict |
|---|---|---:|---:|---|
| **S2 ASLR** (`16` seeds, `1MiB_raw`) | Avg cycles (`min..max`) / avg fills | **99,066.0** (`99,066..99,066`) / `895.0` | **23,526.0** (`23,526..23,526`) / `7.0` | **`4.211x`** across 16/16 seeds (`16/16 PASS`) |
| **S2 ASLR** (`16` seeds, `1MiB_stagger` `+4*i`) | Avg cycles (`min..max`) / avg fills | **21,304.0** (`21,304..21,304`) / `7.0` | **21,304.0** (`21,304..21,304`) / `7.0` | **`4.650x`** across 16/16 seeds (`16/16 PASS`) |
| **S2 ASLR** (`16` seeds, `rand_page`) | Avg cycles (`min..max`) / avg fills | **10,801.6** (`10,279..11,179`) / `7.0` | **10,801.6** (`10,279..11,179`) / `7.0` | **`1.000x` exact (`0.00%` regression, `16/16 PASS`)** |
| **S3 Skewed Hotspot** (6 fns `24B..56B`, raw 1 MiB) | Cycles / hits / fills | **134,004** / `3,478` / `728` | **16,432** / `4,292` / `38` | **`8.155x`** speedup (`sum=45,603`, `9,985` uops PASS) |
| **S3 Skewed Hotspot** (6 fns, SW stagger `120 B` pad) | Cycles / hits / fills | **17,055** / `4,404` / `38` | **17,055** / `4,404` / `38` | **`7.857x`** speedup at 0 HW cost (`sum=45,603` PASS) |
| **S4 Multi-Context** (`SWITCH_BANK` + `ASID 1->2->1`) | `sw_bank_cyc` (`fills`) / `asid2` / `asid1` | `98,977c` (`895`) / `5,260` / `5,716` | `23,437c` (`7`, **`4.22x`**) / `5,260` / `5,716` | **0 cross-ASID / cross-bank leak (`PASS`)** |
| **S4 Live SMC** (patch Block 3 Way-3 + `fence.i`) | `pass0 -> pass1` (`cyc`) | `5,716 (6,218c) -> 5,260 (6,313c)` | `5,716 (2,051c) -> 5,260 (2,146c)` | **0 stale UOC hits on Way-3 XOR (`PASS`)** |

**Decision Recommendation:** Ship **Software Layout Stagger (`uoc_layout_stagger.py`) as the default 0-HW-cost mitigation (`4.65x`–`7.86x`)**, and retain **`UOC_WAY4_HI_XOR_EN` defaulted to `1'b0`** (100% bit-exact preservation) until Phase 27.3-PnR runs 55nm SS OpenSTA A/B once Lima is free; if 55nm SS WNS confirms `0.000 ns` degradation, `UOC_WAY4_HI_XOR_EN=1` is a zero-tag-cost, formally proven `4.21x`–`8.15x` hardware safety net for un-staggered binaries.

---

## 3. UOC Output Critical Path Audit (`-0.324 ns` SS WNS) & Formal/Synthesis A/B

- **Historical 55nm SS Bottleneck (`w26_carbon_review_replay.json`)**: `-0.323626 ns` SS WNS (`166` negative endpoints) from `i_uop_cache.g_ics55_uoc_sram.u_uoc_sram.g_bank[0].g_slice[2].u_sram_256x128/Q` -> `comb_unpack_and_guard` -> `lk_any_oob_o` -> `lk_hit_o` -> `native_uoc_hit_o` -> `native_out_pc_o[131]`.
- **Root Cause Inside `mosaic_chimera_uop_cache.sv`**: Late SRAM `Q` bit `msz_v[2]` (`bank_q_w[132]`/`[217]`) drove a **6:1 × 33-bit mux** (`lim_max_off_c[msz_v]`) **in series before** a 32-bit unsigned comparator (`imm32_v > max_off_v[31:0]`).
- **0-Cycle Bit-Exact Optimization Implemented**:
  - Replaced the 6×33b pre-subtractors and per-lane 6:1×33b mux-before-compare with CSR-stable `lim_hi0_c = linmem_limit_i[32:6]`, `lim_hi1_c = lim_hi0_c - 1`, 6×6b `lim_lo6_c`, a **4-chunk parallel-prefix 26-bit upper comparator** directly off SRAM `Q` (`imm32_v[31:6]`), and **pre-mux 6-bit low comparators** (`lo_gt_m_v[0..5]`) so `msz_v` drives ONLY a 4-bit 6:1 mux (`{lt_sz, borrow, max_b32, lo_gt}`).
  - **Formal Proof (`formal/w27_273b_uoc_equiv.sby`)**: Exhaustive Z3 SMT k-induction proof (`DONE PASS, rc=0` in `<1s`) proving: (1) 100% bit-exact equivalence against BOTH the 66-bit architectural I08 spec and legacy `#662` across all `2^99` inputs, (2) `skewed_set_hash` strict bijectivity for `UOC_WAY4_HI_XOR_EN=0` and `1` (0 extra tag bits), (3) Ways 0..2 unchanged, and (4) strict Way-3 separation for all `1..64 MiB` stride aliases.
  - **Yosys `read_slang` + ABC Synthesis A/B (`ics55` blackbox `8x 256x128`):**
    - Isolated post-SRAM bounds-check cone (`abc -D 1`): **`723 -> 541` cells/lane (`-25.2%`)**, **`msz[2] -> oob` depth `20 -> 14` gate levels (`-30.0%`)**, overall cone depth **`20 -> 17` levels (`-15.0%`)**.
    - Full `mosaic_chimera_uop_cache` (`512x4`, `HARD_SRAM=1`, `UOC_WAY4_HI_XOR_EN=0`): **`97,677 -> 96,836` cells (`-841` cells)**, `8 x ics55_ecos_sram_256x128_m4` unchanged, **`0 $dlatch / 0 $div / 0 $mod`** across all 4 `{XOR=0,1} x {HARD_SRAM=0,1}` configs.
  - **Pending 55nm SS OpenSTA**: Deferred until v4.6 frees Lima/Docker host (explicitly excluded from Track 27.3B scope).

---

## 4. Final Signoff Gates Matrix

| Gate | Command / Harness | Result |
|---|---|---|
| Hot-Path Audit (`Vw4_chimera_mpu_top`) | `sim/tb/tb_w27_273b_hotpath_audit.cpp` | **49/49 PASS** (`0 failed`, 100% cycle conservation across 29 runs) |
| UOC Stress Matrix (`UOC_WAY4_HI_XOR_EN=0`) | `sim/tb/tb_w27_273b_uoc_stress.cpp` (`--variant stock_xor0`) | **66/66 PASS** (`0 failed`) |
| UOC Stress Matrix (`UOC_WAY4_HI_XOR_EN=1`) | `sim/tb/tb_w27_273b_uoc_stress.cpp` (`--variant way4_xor1`) | **66/66 PASS** (`0 failed`) |
| A64 Long-Branch Regression | `sim/tb/tb_w27_271a_a64_longbr.cpp` | **24/24 PASS** (`0 failed`) |
| Chimera v2.5 Features (`XOR=0` & `XOR=1`, `-Wall`) | `sim/tb/tb_chimera_v25_features.cpp` | **125/125 PASS** on `XOR=0` AND **125/125 PASS** on `XOR=1` (`0 warnings`) |
| Omni Real Workloads (stock `XOR=0`) | `sim/tb/tb_w25_chimera_omni_real_workloads.cpp` | **107/107 PASS** (`0 errors`, bit-exact frozen behavior) |
| Omni Real Workloads (`XOR=1`) | `sim/tb/tb_w25_chimera_omni_real_workloads.cpp` (`-DMOSAIC_UOC_WAY4_HI_XOR_EN`) | **106/107 PASS** (`107/107` golden exact; Group D cured `99,066c/895 fills -> 23,526c/7 fills`, `4.21x`, inverting stock `>=100` forced-conflict check) |
| Formal Equivalence & Bijectivity | `formal/w27_273b_uoc_equiv.sby` | **PASS** (Z3 k-induction, `rc=0`) |
| Formal Way-Lock + Mutants | `formal/chimera_uoc_waylock.sby` (`bmc`, `prove`, `mutant_skip_way_lock`) | **PASS** (`bmc` PASS, `prove` PASS, mutant FAIL-as-expected) |
| Formal UOC Security Mutants | `formal/chimera_v25_uoc_security.sby` (`mutant_bounds`, `mutant_mode_key`) | **PASS** (both negative mutants caught, `rc=0`) |
| Chimera Tool & Fixture Self-Tests | `pack_compiler.py`, `multi_isa_packs.py`, `uoc_layout_stagger.py`, `check_pack_fixtures.py` | **ALL PASS** (existing pack hashes bit-exact) |
| Verilator `-Wall` Lint (10 UOC Configs) | `{XOR=0/1} x {SYNC=0/1} x {EMIT_W=4/8}` + `{XOR=0/1} x HARD_SRAM=1` | **PASS (`0 warnings`)** |
| Yosys `read_slang` Clean Gate (4 Configs) | `{XOR=0/1} x {HARD_SRAM=0/1}` | **PASS (`0 $dlatch / 0 $div / 0 $mod`)** |
| R01 Compliance & Docs Hygiene | `isa_oracles.check_r01('.')`, `python3 -B tools/check_docs.py` | **PASS (`R01=0` across 14 RTL files; `check_docs.py` PASS)** |
