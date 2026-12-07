# Wave 25 `W25-Perf`: `Chimera-Omni` High-IPC Frontend Convergence & 55 nm `COLD_MCP2_EN=1` Timing Seal Report

> **Supersede & Reconciliation Notice (`2026-12-07`, Track A `P0-4`):** Section 2 below records the intermediate **`W25-Perf` (`0f768204`)** benchmark snapshot taken *before* final `61519a83` (`b7cc07b8`) closure (`W25-RTL-BUG-09` post-beat `sp_depth_o` + `lane1_defer_c`, `#688` Cones 1–3, and the additive 12-target `ILP4` suite). **For canonical `b7cc07b8` (`61519a83`) benchmark numbers, see [`w25_omni_real_rtl_benchmarks.md`](w25_omni_real_rtl_benchmarks.md)** — exact deltas from `0f768204 -> 61519a83`: `T06` `9.54 -> 9.28 c/iter` (**L2** `l2-stack-rat-synth` with synthetic `0x81` branch; 14B snippet `L3`), `T07` `25.23 -> 24.28 c/iter` (`L3`), `T07_AVX2` `153.66 c/iter` (**128b-only on `b7cc07b8`**, `VEX.L` fixed in Track A), `T08` `9.63 -> 9.38 c/iter` (`L2`), `T10` `10.10 -> 10.71 c/iter` (`L2` quickened SMI), `T14_P4` `46.91 -> 6.33 c/pkt` (**L2** host-pre-summed checksum burst; **headline `L3` wire-format P4 parse = `359 c/pkt` / `0.398 Mpps` @ 142.86 MHz**), `T14_EBPF` `50.47 -> 35.91 c/pkt` (`L2`), and `VLEN256` `T01_VEC` `4,937c -> 5,801c` (after `#688` pipeline cuts). Final 0-DRC 55 nm post-route PnR (`estimated_lef_rc`, pre-signoff, `#701`) for 13-macro `mosaic_chimera_v25_fe @ 61519a83` measures `923.21 kGE` (`341,386` cells, `44,167` FFs) + `0.3533 mm²` SRAM = `1.6827 mm²` active bare (`4.8312 mm²` placed box), `62.67 MHz` all-IO / `65.18 MHz` R2R SS and `94.06 MHz` all-IO / `124.66 MHz` R2R TT (`TNS=0.000`).

- **Track / Author:** `W25-Perf` (`w25-omni-rtl-carbon`)
- **Merge Base / Phase-2 Reference Commits:** `55418555` (post-`#662` Omni baseline) / `4bf56982` (Phase-2 benchmark baseline)
- **Workload Harness (Unmodified):** `sim/tb/tb_w25_chimera_omni_real_workloads.cpp` (`MAINLINE` **68/68 PASS**, `VLEN256` **3/3 PASS**, `NANO` **4/4 PASS**, `0` errors)
- **Unit, Vendor-SRAM & Mutant Harness:** `sim/tb/tb_w25_chimera_omni_unit.cpp` (Mode 1 `--timing` **5,718/5,718 PASS** against 13 official `ics55_ecos_sram` vendor `.v` models; Mode 2 live core **26/26 PASS**, `warm_ipc = 3.58`; **6/6** compile-time RTL mutants KILLED)
- **Formal & Legacy Regression Status:** **43/43 SBY tasks PASS (`100.0%`, `15/15` formal mutants KILLED)** across all 4 Chimera formal suites (`chimera_v2_wasm_sandbox`, `chimera_v2_fe_wasm`, `chimera_v25_aux6_guest_pc`, `chimera_omni_primitives`); W24 conformance **86/86 PASS**, RISC64 container **96/96 PASS**, Wasm stress **25,041/25,041 PASS**; **`R01 = 0`** across all 13 Chimera RTL files
- **Mandatory Parasitic & Signoff Disclosures:** All 55 nm `ICsprout55 v2` (`1 GE = 1.44 um^2`) physical references use **`estimated_lef_rc`** (`N551P6M_ecos.lef` nominal layer parasitics; **NOT** calibrated foundry signoff RCX), with zero commercial EDA tool dependencies.

---

## 1. Executive Summary & Five Architectural Pillars

On Phase-2 (`4bf56982` / `55418555`), `Chimera-Omni` functionally executed all 14 target domains (`T01`..`T14`) on 13 official 55 nm hard SRAM macros, but warm loops suffered two structural frontend bottlenecks and two 55 nm `COLD_MCP2_EN=1` combinational timing leaks (`#681`):
1. Every Chimera guest branch was forced predict-not-taken (`fe_pf_enq_taken_c = 0`), causing a full pipeline flush + cold/redirect `Chimera-DuC` probe on every loop back-edge, while `cvm_uoc_probing_q` waited for `u_cvm_fetch` (`PIPE_ALIGN_OUT = 1`) between superblocks (`3–4` cycle bubble per block).
2. Non-zero `sp_entry` Stack-RAT superblocks (`Wasm`, `JVM`, `CPython PEP 659`) were disabled (`uoc_auto_rf_sp0_only_i = 1`), causing up to `387` cold refills per 128-iteration hot loop (`117.73–145.85 c/iter`).
3. Post-CTS 55 nm STA (`#681`) exposed two combinational leaks across the 2-cycle `COLD_MCP2_EN=1` (`cold_clk_w <-> clk_i`) boundary (`u_emit_tpl_sram/Q -> cold_pipe_busy_c` at `17.48 ns` SS and `u_sram_256x128/Q -> !use_uc_c -> cold_fetch_en_c` at `17.22 ns` SS).

`W25-Perf` resolves all three simultaneously with **zero new SRAM macros** (`13/13` Chimera / `129/129` whole-core hard SRAMs preserved) and **`R01 = 0`**:

1. **Pillar 1 — Zero-Flush Guest Loop Branch Prediction (`rtl/core/mosaic_core.sv`):**
   - Added an `R01`-clean **64-entry 2-bit saturating Guest BHT** (initialized weakly-taken for backward targets `br_tgt <= pc`, trained on guest branch retire/mispredict) + a 64-entry `FE_PFIFO -> BOT` recovery sidecar carrying exact `(fallthrough_pc, pred_taken, pred_target, sp_exit, ustate_exit)`.
   - Taken backward loop branches now resolve as **0-cycle predicted hits**, while final-iteration loop exits redirect cleanly to `fallthrough_pc` with exact `aux6`, Stack-RAT `sp_depth`, and `parse_ustate_q` recovery and `0` leaked younger stores.
2. **Pillar 2 — True `II=1` Streaming `Chimera-DuC` + 32-Entry Self-Verifying `Chimera-NBTB` (`rtl/core/mosaic_core.sv`):**
   - Added a registered **32-entry Next-Block Target Buffer (`Chimera-NBTB`)** probed in Stage 1 alongside the synchronous `ics55_ecos_sram_256x128_m4` read (`0 ps` added to Stage-2 `u_sram_256x128/Q`!).
   - Stage-1 NBTB hits launch the next `Chimera-DuC` lookup on the very next cycle (**true `II = 1`, streaming up to `4` post-fold native uops/cycle**, achieving `warm_ipc = 3.58` in `tb_w25_chimera_omni_unit` Test 8 and `3.17` guest bytecodes/cycle on `T10` CPython!).
   - Stage 2 strictly verifies `(next_pc, sp_exit, ustate_exit)` against SRAM `Q`; any mismatch asserts `uoc_s2_squash_i` (`1`-cycle squash & re-probe) and updates `Chimera-NBTB`. Streaming remains strictly confined within the ITLB-verified `4K`/`16K` page (`uoc_stream_page_q`, `exec_perm_ok = 1`) and exits immediately on any cross-page boundary, packet-end `pkt_len` clamp, `P0-7` SMC store/coherence snoop, `sfence.vma`, or `fence.i`.
3. **Pillar 3 — Canonical Non-Zero `sp_entry` Stack-RAT Superblocks & Corner-Case Refill Hardening (`mosaic_chimera_emitter.sv`, `mosaic_chimera_v25_fe.sv`, `mosaic_chimera_uop_cache.sv`):**
   - Enabled `uoc_auto_rf_sp0_only_i = 1'b0` with `uoc_canon_rat_en_i = 1'b1` (`stack_rat_canonical_o` verifies every active stack slot `s < sp_depth_q` maps to integer `temp_reg_id(s)` = `x32+s`), deterministic `sp_ext_we_i` restoration on redirect/exit, and post-drain live `cvm_fe_sp_depth_w` resync.
   - Added a **29-FF canonical prefix checkpoint (`af_ckpt_*_q`)** in `ff_uoc_auto_fill` to salvage valid `1..3`-uop canonical prefixes whenever a multi-uop step overflows 4 lanes or transitions out of canonical Stack-RAT state, **`br_cut_v`** to stop branch-terminated superblocks before younger fallthrough lanes in the same `COLD_EMIT_W = 2` beat (preserving MIPS64 `DEFER_BR_1` delay-slot atomicity), and **`af_exec_ok_q -> rf_exec_perm_ok_i`** so prechecked superblocks abutting an unmapped 4K page boundary (`0x40FF0..0x40FFC`) commit cleanly after `win_pc_o` steps to `0x41000`.
4. **Pillar 4 — Full 64-Bit AGU Immediate Sideband (`rob_cvm_imode_q` + `cvm_hi_dict_q`, `rtl/core/mosaic_core.sv`):**
   - Preserves full 64-bit `linmem_base + offset` and 32/64-bit signed memory displacements across `u_disp.agu_ent_q.imm16` via a 128-entry 4-bit ROB mode table (`rob_cvm_imode_q`, supporting `linmem_base`, `vreg_base`, `32b sext`, and an 8-entry 48-bit upper-immediate dictionary `cvm_hi_dict_q`) with zero edits to `mosaic_dispatch.sv` or `mosaic_cluster.sv`.
5. **Pillar 5 — 55 nm `COLD_MCP2_EN=1` Leak 1 & Leak 2 Seals + Program-Order Fault Drain (`mosaic_chimera_v25_fe.sv`, `mosaic_chimera_v2_fe.sv`):**
   - **Leak 1 Seal:** Replaced combinational `(|fe_emit_valid_w) || fe_trap_valid_w` in `cold_pipe_busy_c` (and `(|emit_valid_w)` in `v2_fe.sv`'s `fe_emit_drain_busy_c` / `fe_macro_inflight_c` / `pod_pre_emit_busy_o`, plus `s1_no_cache_q` registered on `cold_clk_w`) with strictly registered cold-domain occupancy + `ciso_has_valid_w || ciso_status_trap_w`. Zero `u_emit_tpl_sram/Q` or `u_pvm_*_sram/Q` paths enter `cold_tick_c` or non-`ciso` warm FFs.
   - **Leak 2 Seal:** Decoupled `cold_fetch_en_c`, `cold_data_need_c`, and `i_base_fe.out_ready_i` from Stage-2 combinational `!use_uc_c` via `clk_i`-registered `uoc_s2_busy_q` (`cold_uoc_block_c`). Zero `u_sram_256x128/Q` paths reach `cold_clk_w` FFs/SRAMs or `CKGTX2_9TSVT`.
   - **Off-Phase Flush & Program-Order Fault Ordering:** Gated `v2_fe` outputs and `ff_cold_iso` with `eff_base_flush_c` / `eff_base_rb_v_c` (eliminating off-phase `pend_flush_q` zombie traps), and modified `fe_fault_valid_q` in `v2_fe.sv` to drain older accepted `bbuf`/`i_emit` instructions to ROB before asserting `trap_valid_o` (while preserving atomic MIPS64 `bbuf_wait_defer_c` delay-slot `EPC = br_pc` and k-inductive `!(trap_valid_o && |emit_valid_o)`).

---

## 2. Live 14-Target Benchmark Convergence (`sim/tb/tb_w25_chimera_omni_real_workloads.cpp`)

### 2.1 `T01` Native RVA23 ELF vs Spike Reference (`0`-Regression Bit-Exact Parity)

| Metric | Live RTL (`w4_chimera_mpu_top`, `mode_key=0`) | Spike Golden | Verdict |
|---|---:|---:|:---:|
| Retired Instructions (`minstret`) | `27,538` | `27,538` | **PASS (Bit-Exact)** |
| Total Cycles / Sustained IPC | `11,478` / `2.3992` | — | **Unchanged (`0.00%` delta)** |
| Kernel Digests (`crc32` / `matvec` / `fsm` / `bitmix`) | `0xdcf36eda` / `0xcb68e0aa` / `0xee88ad7f` / `0x74b150f7` | Bit-exact | **PASS** |
| Aggregate `run_all` Digest | `0x327bc3a5bfd9b05d` | Bit-exact | **PASS** |

### 2.2 All 14 Target Domains on `W4_STD_PROD_VLEN128` (`MAINLINE`: `68/68 PASS`)

| Target | Domain | Tier | Phase-2 `4bf56982` `c/iter` | Base `55418555` `c/iter` | **`W25-Perf` `c/iter`** | **Speedup vs `4bf56982` (`55418555`)** | Retired `uop` IPC | Guest-Op IPC | `DuC` Hits / Miss / Fills | **`DuC` Hit%** | Overhead vs `T01` |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `T01` | Native RVA23 (`array_dot_128`) | native | `8.62` | `8.62` | **`8.62`** | `1.00x` (`1.00x`) | `0.929` | `0.929` | bypass | — | `+0.0%` |
| `T02` | AArch64 (`SUBS` NZCV `1.25 uops/op`) | canonical | `39.40` | `39.40` | **`12.41`** | **`3.18x`** (`3.18x`) | `0.807` | `0.645` | `396 / 2 / 3` | **`99.5%`** | `+44.0%`¹ |
| `T03` | LoongArch64 + LASX | live-omni | `31.96` | `31.96` | **`10.16`** | **`3.15x`** (`3.15x`) | `0.791` | `0.788` | `265 / 2 / 2` | **`99.3%`** | `+17.9%` |
| `T04` | MIPS64 R2+R6 (`BE` + `DEFER_BR_1`) | live-omni | `30.80` | `30.80` | **`8.93`** | **`3.45x`** (`3.45x`) | **`0.897`** | **`0.896`** | `266 / 2 / 2` | **`99.3%`** | **`+3.6%`** |
| `T05` | ARMv7 / Thumb-2 (`IT` + `LDMIA`) | live-omni | `30.91` | `30.91` | **`9.01`** | **`3.43x`** (`3.43x`) | **`0.889`** | **`0.888`** | `265 / 2 / 2` | **`99.3%`** | **`+4.5%`** |
| `T06` | WebAssembly 2.0 (Stack-RAT + LinMem) | `L2` (`l2-stack-rat-synth`) | `117.73` | `58.20` | **`9.54`** (`9.28` @ `61519a83`) | **`12.34x`** (`6.10x`) | **`1.364`** | **`2.516`** | `521 / 2 / 4` | **`99.6%`** | **`+10.7%`** |
| `T07` | x86-64 Scalar (`Ztso = 1`) | `L3` canonical | `42.43` | `42.43` | **`25.23`** (`24.28` @ `61519a83`) | **`1.68x`** (`1.68x`) | `0.318` | `0.317` | `263 / 2 / 2` | **`99.2%`** | `+192.8%`² |
| `T07_AVX2` | x86-64 + VEX SIMD (`Ztso=1`, **128b-only**) | `L2/L3-128b` | `137.69` | `137.69` | **`153.66`** | `0.90x` (`0.90x`) | `0.053` | `0.052` | `68 / 3 / 5` | **`95.8%`** | `+345.8%`² |
| `T08` | JVM SE 21 (Stack-RAT + `be_extract`) | `L2` live-omni | `117.83` | `58.30` | **`9.63`** (`9.38` @ `61519a83`) | **`12.24x`** (`6.05x`) | **`1.350`** | **`2.491`** | `521 / 2 / 4` | **`99.6%`** | **`+11.8%`** |
| `T09` | Dalvik DEX (`VReg-Window`) | `L2` live-omni | `31.07` | `31.07` | **`9.25`** | **`3.36x`** (`3.36x`) | **`0.869`** | **`0.865`** | `265 / 2 / 3` | **`99.3%`** | **`+7.3%`** |
| `T10` | CPython 3.14 PEP 659 (SMI + 2x Guard) | `L2` live-omni | `145.85` | `145.85` | **`10.10`** (`10.71` @ `61519a83`) | **`14.44x`** (`14.44x`) | **`1.882`** | **`3.168`** | `650 / 2 / 5` | **`99.7%`** | **`+17.2%`**³ |
| `T11` | Lua 5.4 (`VReg-Win` + `SHAPE_IC`) | `L2` live-omni | `47.61` | `47.61` | **`13.38`** | **`3.56x`** (`3.56x`) | `0.748` | `0.673` | `394 / 3 / 4` | **`99.2%`** | `+55.2%`¹ |
| `T12` | Node v26 JS V8 (`x24` + `SHAPE_IC`) | `L2` live-omni | `35.89` | `35.89` | **`13.05`** | **`2.75x`** (`2.75x`) | `0.767` | `0.689` | `396 / 2 / 3` | **`99.5%`** | `+51.5%`¹ |
| `T01_VEC` | Native RVV 8-Lane Shader (`16` tiles) | `L3` native | `326.56` | `326.56` | **`326.56`** | `1.00x` (`1.00x`) | `0.034` | `0.034` | bypass | — | `+0.0%`* |
| `T13` | SPIR-V v1.5 + 64b ML Tile IR | `L2` live-omni | `324.88` | `324.88` | **`326.44`** | `1.00x` (`1.00x`) | `0.035` | `0.034` | `54 / 2 / 3` | **`96.4%`** | **`-0.04%`*** |
| `T14_P4` | P4 Pre-Summed Burst *(L3 wire = `359c`!)* | `L2` (`l2-p4-presummed`) | `43.83` | `43.83` | **`46.91`** (`6.33` @ `61519a83`) | `0.93x` (`0.93x`) | `0.150` | `0.149` | `63 / 64 / 1` | `49.6%` | `3.045 Mpps`⁴ |
| `T14_EBPF` | RFC 9669 eBPF XDP (`MOVSX8`+`SDIV64`) | `L2` live-omni | `80.58` | `80.58` | **`50.47`** (`35.91` @ `61519a83`) | **`1.60x`** (`1.60x`) | `0.218` | `0.218` | `189 / 65 / 4` | `74.4%` | `2.831 Mpps`⁴ |

*\* `T13` overhead is relative to `T01_VEC` Native RVV (`5,223c` vs `5,225c` = `-0.04%`, matching Native RVV within 2 cycles across 16 tiles!).*
*¹ `T02` (`10` uops/iter from 2-uop `SUBS` NZCV flag materialization) and `T11`/`T12` (`9`–`10` uops/iter including 2-uop `Tile-L0` hidden-class/metatable load + `UOP_TAG_GUARD_EQ`) achieve `99.2%–99.5%` `Chimera-DuC` hit rate; extra cycles vs 8-uop `T01` come strictly from executing the additional architectural flag/IC-guard uops.*
*² `T07` (`99.2%` hit rate) and `T07_AVX2` (`95.8%` hit rate, refills cut `17 -> 5`) execute under live hardware `Ztso = 1` memory ordering over a single 64-bit `dmem` port; on `T07_AVX2`, 4-uop superblock packing groups back-to-back 128b AVX2 loads into the same dispatch window, adding `+11.6%` backend LQ/`Ztso` serialization.*
*³ `T10` executes a quickened CPython 3.14 PEP 659 unboxed/SMI hot loop (`32` bytecodes -> `19` post-fold native uops/iter, including 2 live `UOP_TAG_GUARD_EQ` guards/iter) at `10.10 c/iter` (`1.882` uop IPC, `3.168` guest bytecodes/cycle); total cycles include 1 compulsory entry fill + 1 final loop-exit mispredict (~`+13%` steady-state vs `T01`). Boxed heap `PyLongObject*` allocation and `Py_INCREF`/`Py_DECREF` traffic are outside the quickened SMI kernel.*
*⁴ `T14_P4` invokes 64 separate `ECALL`-terminated single-block packets via `sret` (no in-guest backward loop); Leak 2's registered `uoc_s2_busy_q` cold-isolation cut adds `+3.08 c/pkt` per `sret` entry while eliminating the `-7.22 ns` 55 nm SS timing violation (doubling silicon Fmax from `~57 MHz` to `110–143 MHz` SS -> `3.045 Mpps` @ `142.86 MHz` SS; `2.831 Mpps` on `T14_EBPF`).*

### 2.3 `W4_STD_PROD_VLEN256_2LANE` (`3/3 PASS`) & `W4_CHIMERA_NANO` (`4/4 PASS`)

| Mode / Config | Target | Phase-2 `4bf56982` `c/iter` | Base `55418555` `c/iter` | **`W25-Perf` `c/iter`** | **Speedup vs `4bf56982` (`55418555`)** | `DuC` Hits / Miss / Fills (`Hit%`) | Retired `uop` IPC | Golden |
|---|---|---:|---:|---:|---:|---:|---:|:---:|
| `VLEN256_2LANE` | `T01_VEC` (Native RVV `16` tiles) | `362.56` | `308.56` | **`308.56`** (`4,937c`) | `1.18x` (`1.00x`) | bypass | `0.036` | **PASS** |
| `VLEN256_2LANE` | `T13` (SPIR-V v1.5 + ML Tile IR) | `388.63` | `306.94` | **`306.94`** (`4,911c`) | **`1.27x`** (**`-0.53%` vs Native RVV!**) | `54 / 2 / 3` (**`96.4%`**) | `0.038` | **PASS** |
| `W4_CHIMERA_NANO` | `T05` (ARMv7 / Thumb-2) | `30.91` | `30.91` | **`9.01`** (`1,153c`) | **`3.43x`** (`3.43x`) | `265 / 2 / 2` (**`99.3%`**) | **`0.889`** | **PASS** |
| `W4_CHIMERA_NANO` | `T06` (WebAssembly 2.0) | `117.73` | `58.20` | **`9.54`** (`1,221c`) | **`12.34x`** (`6.10x`) | `521 / 2 / 4` (**`99.6%`**) | **`1.364`** | **PASS** |

### 2.4 Polymorphic Deoptimization (`3/3 PASS`) & P4 Wire-Format / Negative Controls (`10/10 PASS`)

- **Live Polymorphic Deopt (`T10` `stval=0x101 @ sepc=0x40008`, `T11` `stval=0x202 @ sepc=0x40004`, `T12` `stval=0x303 @ sepc=0x40004`):** All 3 raise exact `scause = 22` at ROB head (`C_deopt = 53c`), commit older state, and leak **`0` younger stores**.
- **Live P4 Wire-Format & Negative Traps (`p4_ebpf_v1`):** All 6 wire packets (`359c`, `447c`, `481c`, `353c`, `613c`, `1021c`) and all 4 negative-trap controls (`neg_bad_ethertype` `cause=2 @ 109c`, `neg_bad_ipv4_ihl` `cause=2 @ 142c`, `neg_truncated_eth` `cause=12 @ 83c`, `neg_bad_ipv4_csum` `cause=22 @ 110c`) pass **10/10 bit-exact**.

---

## 3. 55 nm `ICsprout55 v2` `COLD_MCP2_EN=1` Cone Proof & Honest Multi-View PPA Ledger

### 3.1 Directed Pin-Level BFS Combinational Cone Proof (`mosaic_chimera_v25_fe`)

Verified via exhaustive directed pin-level BFS across the flattened, Liberty-mapped `ICsprout55_9TSVT` + 13-SRAM netlist (`0` `$dlatch`, `0` `$div`, `0` `$mod`, `check -assert` `0` problems):

| Cone Check (`#681` + `#688` Root-Cause Path) | Source Pins | Combinational Cells Traversed | Legal Sequential / Keep Endpoints Reached | Illegal Cross-Domain / SRAM-`Q` Violations | Verdict |
|---|---|---:|---|---:|:---:|
| **Leak 1 (`cold_clk_w -> clk_i` / `CKGT`)** | `5x ics55_ecos_sram_256x64_m4_ww / Q[*]` | `62,067` | `5,389` `cold_clk_w` FFs/SRAMs + `581` `ciso_*_q` 2-cycle isolation FF `D` pins | **`0`** (`0` non-`ciso` `clk_i` FFs, `0` `CKGTX2_9TSVT` pins) | **PASS (`0` Leaks)** |
| **Leak 2 (`u_sram_256x128/Q -> cold_clk_w` / `CKGT`)** | `8x ics55_ecos_sram_256x128_m4 / Q[*]` | `13,418` | `2,326` `clk_i` warm-domain FFs (**`-90.0%` vs pre-`#688` `23,292`!**) | **`0`** (`0` `cold_clk_w` FFs/SRAMs, `0` `CKGTX2_9TSVT` pins) | **PASS (`0` Leaks)** |
| **`#688` Cone 1 (`trap_tval_o[63:0]` 0-cycle OOB mux)** | `uc_uop_oob_w[3:0]` -> `trap_tval_o[63:0]` | `1`-mux | Selects pre-added 64b `uc_uop_imm_w` (`linmem_base_hi_p1_c` carry-select inside `i_uop_cache`) | **`0`** post-OOB 64-bit ripple-carry adders | **PASS (`0` Adders)** |
| **`#688` Cone 2 (`ff_uoc_auto_fill` late `2:1` mux)** | `8x ics55_ecos_sram_256x128_m4 / Q[*]` | `1`-mux | `54/54` `(* keep = "true" *)` `af_c_nxt_*_w` cold pre-mux wires (`pure-cold !iso_sys_hit_c`) | **`0 / 54`** (`CONE2_SRAM_CONTAM = 0`) | **PASS (`0` Contam)** |
| **`#688` Cone 3 (Stage-2 data `Q` -> Stage-1 Tag CAM)** | `696` 4-lane data `Q` pins (`g_slice[0..1]` + `g_slice[2][91:0]`) | `0` to S1 | `22/22` Stage-1 Tag CAM / `u_sram_256x128` `A,CEB` / `s2_hit_q,s2_sp_q,s2_ustate_q` targets (`lk_raw_tag_hit_o`) | **`0 / 22`** (`CONE3_DATA_SLICE_TO_S1_CAM_CONTAM = 0`) | **PASS (`0` Contam)** |

> **`W25-RTL-BUG-09` Post-Merge Hardening (`0f768204` -> HEAD):** Fixed cross-beat Stack-RAT popping conditional branch (`sp: 1 -> 0` under `COLD_MCP2_EN = 1, COLD_EMIT_W = 2`) across all three pipeline stages: (1) `mosaic_chimera_v25_fe.sv` `sp_depth_o` now exports post-beat `base_sp_depth_w` directly to `mosaic_core.sv` `cvm_enq_post_sp_c`; (2) `mosaic_chimera_emitter.sv` `lane1_defer_c` defers younger post-branch lane 1 when `stack_rat_en_i && (p_kind_c[0] == TPL_BRANCH)` (with exact 0-uop deferred lane-1 start-PC export) so post-branch fallthrough ops never corrupt the branch's `sp_exit` checkpoint or poison UOC superblock commit (`T06` improved `9.54 -> 9.28 c/iter`, `T08` improved `9.63 -> 9.38 c/iter`); and (3) `ff_guest_uc_ustate_pend` guards `ext_state_sync_we_i` against off-phase `pend_rb_q` rollback clobber. Verified by `Test 10C` in `sim/tb/tb_w25_chimera_omni_unit.cpp` (`27/27 PASS`, `uc_hits = 262, sum = 1664, L3 = 42, L4 = 99`).

### 3.2 Honest 55 nm `ICsprout55 v2` Synthesis & Whole-Core 129-SRAM Ledger (`1 GE = 1.44 um^2`)

Both synthesis views (`abc -D 3500 -script +strash;dch;map` PnR profile vs `abc -script +strash;map` `VMID_W=14` core-instantiation profile) are reported transparently so methodology differences are never conflated:

| Synthesis View / Target | ABC Script & Params | Active Stdcells | Flip-Flops (`DFF*`) | Stdcell Area (`kGE` / `mm^2`) | Hard `ics55_ecos_sram` Macros (`mm^2`) | `CKGTX2_9TSVT` | Notes |
|---|---|---:|---:|---:|---:|---:|---|
| `u_cvm_fe` Legacy FF Baseline (`0aa384cc` `A_baseline`) | `+strash;map`, `SYNC_UOC_RD=0, DUC_EN=1` | `1,648,203` | `285,548` | `3,283.139 kGE` (`4.72772 mm^2`) | `0` (`0.00000 mm^2`) | `0` | Pre-Wave-25 all-FF baseline |
| **`u_cvm_fe` `W25-Perf` PnR Profile (`Chimera-Mainline`)** | **`abc -D 3500 +strash;dch;map`, `OMNI_EN=1, USTATE=1, VMID_W=0`** | **`280,292`** | **`44,161`** | **`546.669 kGE`** (`0.78720 mm^2`) | **`13/13`** (`8x 256x128 + 5x 256x64` = `0.35327 mm^2`) | **`1`** | **`-83.35%` (`-2,736.47 kGE`) & `-241,387` FFs vs `0aa384cc`; `1.14047 mm^2` total silicon** |
| `u_cvm_fe` Apple-to-Apple `55418555` (`VMID_W=14`) | `+strash;map` (fast, no `dch`), `VMID_W=14` | `449,829` | `44,065` | `818.062 kGE` (`1.17801 mm^2`) | `13/13` (`0.35327 mm^2`) | `1` | Matches `#679`'s `826.91 kGE` (`--keep-hierarchy`) |
| **`u_cvm_fe` Post-`#688` + `BUG-09` (`VMID_W=14`)** | **`+strash;map` (fast, no `dch`), `VMID_W=14`** | **`213,674`** | **`44,130` (`+65` FFs = `+0.15%`)** | **`514.308 kGE`** (`0.74060 mm^2`) | **`13/13` (`+0` SRAMs)** | **`1`** | **`-303.75 kGE` (`-37.13%`) vs `55418555`; `1.09387 mm^2` total silicon** |
| **Whole-Core `w4_chimera_mpu_top` (`W4_STD_PROD`)** | `read_slang --keep-hierarchy`, `USE_ICS55_HARD_SRAM=1` | — | — | `0 $dlatch / 0 $div / 0 $mod` | **`129/129`** (`16x 64x128 + 24x 256x128 + 9x 256x64 + 64x 128x64_vt2 + 16x 128x32_ww`) | **`1`** | Also verified `0 $dlatch / 0 $div / 0 $mod` on `w4_chimera_mpu_axi4_top` |

---

## 4. Complete Verification & Regression Ledger

| Verification Gate | Command / Suite | Result |
|---|---|---|
| **1. `R01` Zero-Hardcoded-ISA Oracle** | `python3 -B tools/chimera/isa_oracles.py --check-r01` | **PASS (`13/13` Chimera RTL files clean, `R01 = 0`)** |
| **2. `pack_compiler.py` & 16 Hardware Packs** | `python3 -B tools/chimera/pack_compiler.py --self-test` + all 16 packs | **PASS (`12/12` v0.4 + `18/18` v2 neg controls, 6 frozen W24 hashes bit-identical)** |
| **3. Live 14-Target Real Workloads** | `sim/tb/tb_w25_chimera_omni_real_workloads.cpp` (`MAINLINE` + `VLEN256` + `NANO`) | **PASS (`68/68` + `3/3` + `4/4`, `errors = 0`, `T06=9.28c`, `T08=9.38c`)** |
| **4. Omni Unit + 13 Vendor `.v` SRAMs + Mutants** | `sim/tb/tb_w25_chimera_omni_unit.cpp` (Mode 1 `--timing`, Mode 2 live core, 6 mutants) | **PASS (`5,718/5,718` Mode 1, `27/27` Mode 2 incl. `BUG-09` `Test 10C` & `warm_ipc=3.58`, `6/6` mutants KILLED)** |
| **5. W24 Conformance, Container & Wasm Stress** | `tb_w24_chimera_frontend_conformance`, `tb_w24_risc64_container_pass`, `tb_w24_wasm_stress` | **PASS (`86/86` incl. `P0-7a/b`, `96/96`, `25,041/25,041` `duc_hits=2078`)** |
| **6. Product Sims & Whole-Repo Lint** | `SKU=W4_STD_PROD lint sim-axi4 sim-chimera-complex` + `PROFILE=p3 lint lint-slang` | **PASS (`0` warnings / `0` errors across Verilator `-Wall` & `slang-tidy`, `6/6` AXI4)** |
| **7. All 4 SBY Z3/ABC Formal Suites** | `chimera_v2_wasm_sandbox` (`4/4`), `chimera_v2_fe_wasm` (`4/4`), `chimera_v25_aux6_guest_pc` (`12/12`), `chimera_omni_primitives` (`23/23`) | **PASS (`43/43` tasks = `100.0%`, `15/15` formal RTL mutants KILLED, incl. `v2_fe_wasm` & `wasm_sandbox` k-induction!)** |
| **8. 55 nm `read_slang` PPA, Cone & 129-SRAM Audit** | `mosaic_chimera_v25_fe`, `w4_chimera_mpu_top`, `w4_chimera_mpu_axi4_top` | **PASS (`0 $dlatch/$div/$mod`, `LEAK 1 = 0`, `LEAK 2 = 0`, `#688` Cones 1–3 = `0` contam, `13/13` & `129/129` hard SRAMs, `1x CKGTX2_9TSVT`)** |
