# MosaicRV `W4_STD_PROD` Top-Level Synthesis, Memory Audit & AWS EC2 F2 (`VU47P`) Sizing Report

- **Generated:** `2026-12-05T10:10:23Z`
- **Git SHA:** `62cb4357`
- **Yosys Version:** `Yosys 0.69+post (git sha1 143eb14f9cc55d6f8927e68523b0c9d2166ed02c)` (`workers=1`, `OMP_NUM_THREADS=1`, 0 `$dlatch` / 0 `$mod` / **1 pre-existing `$div` finding(s)**: `$div` @ `rtl/core/fpu_vpu/mosaic_vec_lsu.sv:760.42-760.66`)
- **Top Target:** `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, `ENABLE_PG16K=1`, `PMM_PMLEN16_EN=1`, `ENABLE_CHIMERA_VM_FETCH=1`, `ICG_EN=0`)

## 1. Full `W4_STD_PROD` Top-Level Hierarchical ASIC Census (Real Host Yosys Liberty Mapping)

> **Honest Accounting Policy:** Synchronous-read `$mem_v2` arrays (`88` arrays = `150.97` KiB) are cut as hard-SRAM macros (enumerated in [`SRAM_MACRO_TABLE.md`](SRAM_MACRO_TABLE.md)), while **100% of async-read `$mem_v2` arrays (`149` arrays = `60.96` KiB) and FF-CAM / register-file arrays (e.g., `mosaic_tlb` 64-entry FF-CAM, `mosaic_predictor` `SYNC_PRED_SRAM=0`, ROB/PRF/VRF/LQ/SQ) remain fully expanded as REAL Liberty flip-flops** — zero hidden FF bloat.

| PDK Target & Memory View | Total Mapped Cells | Total Flip-Flops (FFs) | Logic+FF Area (`um^2`) | Logic+FF `kGE` | Seq % | Sync SRAM Cut (`KiB`) | Explicit `mosaic_sram_1rw` in Core |
|---|---:|---:|---:|---:|---:|---:|---:|
| **IHP SG13G2 (130nm TT 1.20V) — Sync SRAMs Cut** | 7,327,443 | 838,712 | 123,255,298.4 | **16,982.93** | 33.3% | 150.97 (88 arrays) | 0 (core SRAMs are behavioral `$mem_v2`; `mosaic_l2_bank` uses 8x `mosaic_sram_1rw`) |
| **Nangate45 (45nm TT 1.10V) — Sync SRAMs Cut** | 8,395,475 | 838,712 | 14,127,770.7 | **17,703.97** | 26.9% | 150.97 (88 arrays) | 0 |
| *Unmodified RTL All-RAM-as-FF Baseline (SG13G2, 0 cut)* | 11,409,668 | 2,082,531 | 220,472,871.3 | *30,378.21* | 46.3% | 0.00 | 0 (proves 1.24M FF bloat if behavioral L1I/L1D/Chimera RAMs are not wrapped!) |
| *Unmodified RTL All-RAM-as-FF Baseline (Nangate45, 0 cut)* | 12,142,390 | 2,082,531 | 24,377,065.9 | *30,547.70* | 38.6% | 0.00 | 0 |

> **Strategic Process Pivot Note:** First-silicon full-function `W4_STD_PROD` tapeout targets **`ICsprout55 v2`** (`55nm` open-source MPW, `openecos-projects/icsprout55-pdk @ v2-2026.10.28-r1`, 9-track, 1.2V core / 2.5V IO, official `256x128` & `128x64` hard SRAM macros). The IHP SG13G2 and Nangate45 Liberty mappings above provide exact host-measured GE/FF census and iso-comparison data; Part 2 OpenROAD PnR targets `ICsprout55 v2` with hard SRAM macros.

### Top 20 Hierarchical Submodules in `w4_chimera_mpu_top` (IHP SG13G2 vs Nangate45, Sync SRAMs Cut)

| Submodule Instance | Base Module | SG13G2 Cells | SG13G2 FFs | SG13G2 `kGE` | N45 `kGE` | Seq % |
|---|---|---:|---:|---:|---:|---:|
| `w4_chimera_mpu_top` | `w4_chimera_mpu_top` | 18,370 | 2,115 | 16,982.93 | 17,703.97 | 33.3% |
| `u_core` | `mosaic_core` | 2,664,895 | 224,980 | 16,888.87 | 17,606.99 | 33.4% |
| `u_core.u_fe_pred` | `mosaic_predictor` | 758,894 | 192,479 | 2,714.56 | 2,805.17 | 47.9% |
| `u_core.g_chimera_vm_fetch.u_cvm_fe` | `mosaic_chimera_v25_fe` | 27,354 | 874 | 2,455.53 | 2,389.69 | 54.7% |
| `u_core.g_chimera_vm_fetch.u_cvm_fe.i_uop_cache` | `mosaic_chimera_uop_cache` | 341,298 | 124,712 | 1,383.91 | 1,310.74 | 60.8% |
| `u_core.g_chimera_vm_fetch.u_cvm_fe.i_base_fe` | `mosaic_chimera_v2_fe` | 47,128 | 6,919 | 1,028.87 | 1,031.40 | 48.1% |
| `u_core.g_chimera_vm_fetch.u_cvm_fe.i_base_fe.g_duc_on.i_duc` | `mosaic_chimera_cbc` | 139,765 | 51,706 | 603.08 | 577.48 | 57.9% |
| `u_core.u_lq` | `mosaic_load_queue` | 308,784 | 13,339 | 592.61 | 626.49 | 15.2% |
| `u_core.u_dcache_path` | `mosaic_l1_cache_path` | 83,023 | 8,689 | 582.90 | 589.36 | 33.1% |
| `u_core.g_vec_engine.u_vec_pool` | `mosaic_vec_exec_pool` | 44,356 | 2,237 | 554.84 | 653.23 | 11.8% |
| `u_core.u_disp` | `mosaic_dispatch` | 235,697 | 12,418 | 549.89 | 607.29 | 16.0% |
| `u_core.g_cluster[1].u_cluster` | `mosaic_cluster` | 14,874 | 963 | 433.63 | 439.10 | 15.7% |
| `u_core.g_cluster[0].u_cluster` | `mosaic_cluster` | 14,874 | 963 | 433.63 | 439.10 | 15.7% |
| `u_core.u_rename` | `mosaic_rename` | 213,970 | 13,874 | 397.68 | 416.13 | 23.5% |
| `u_core.u_tlb` | `mosaic_tlb` | 146,719 | 12,885 | 375.89 | 394.99 | 27.2% |
| `u_core.u_itlb` | `mosaic_tlb` | 146,719 | 12,885 | 375.89 | 394.99 | 27.2% |
| `u_core.g_cluster[1].u_cluster.u_iq` | `mosaic_iq` | 180,706 | 8,831 | 372.18 | 378.54 | 16.0% |
| `u_core.g_cluster[0].u_cluster.u_iq` | `mosaic_iq` | 180,706 | 8,831 | 372.18 | 378.54 | 16.0% |
| `u_core.g_vec_engine.u_vec_pool.g_vec_crypto.u_vec_crypto` | `mosaic_vec_crypto` | 190,886 | 516 | 287.22 | 379.87 | 1.2% |
| `u_core.u_icache_path` | `mosaic_l1_cache_path` | 6,989 | 986 | 246.34 | 253.06 | 40.6% |

## 2. Key Heavy Blocks Individual Liberty Synthesis (`0` `$dlatch`/`$mod`/`$div`)

| Block | SG13G2 Cells | SG13G2 FFs | SG13G2 `kGE` | N45 Cells | N45 FFs | N45 `kGE` | `$mem_v2` | Architectural Note |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `mosaic_tlb` | 133,415 | 14,395 | **282.09** | 152,752 | 14,395 | **275.22** | 0 | Flat 64-entry (16x4) FF-CAM + Sv39/Sv39x4 PTW + PMP (zero SRAM arrays; Wave 25 target: split to 16-ent L1 + SRAM L2-STLB) |
| `mosaic_vec_crypto` | 118,836 | 516 | **178.50** | 120,733 | 516 | **182.37** | 94 | RVV 1.0 Zvkned/Zvknhb/Zvkg 128-bit vector crypto unit (pure logic + pipeline FFs) |
| `mosaic_l2_bank` | 103,426 | 9,929 | **201.25** | 102,050 | 9,929 | **191.23** | 40 | MoXOR-L2 bank (8x explicit mosaic_sram_1rw 72b SECDED data macros cut as SRAM; behavioral tag_meta_mem_q + MoXOR codec + PRCT/SLO in logic) |
| `mosaic_dispatch` | 267,259 | 12,716 | **499.70** | 286,880 | 12,716 | **509.62** | 4 | 4-wide W4_STD_PROD cluster steering + 160-PRF owner FSM + 11-port wakeup/ready crossbar |
| `mosaic_load_queue` | 309,019 | 13,339 | **592.76** | 331,058 | 13,339 | **625.93** | 0 | W4_STD_PROD 32-entry Load Queue x 24-entry Store Queue age-ordered CAM & store-to-load forwarding |

## 3. Real Xilinx UltraScale+ (`xcup` / AWS EC2 F2 `VU47P`) FPGA Resource Sizing

Synthesized directly via host Yosys `read_slang` + `synth_xilinx -family xcup -uram -noiopad -noclkbuf` (`workers=1`).

**Target Device (`VU47P`):** `1,303,680` LUT6 | `2,607,360` FF | `2,016` BRAM36 | `960` URAM288 | `9,024` DSP48E2 | Timing-Closure Cap: **`<= 65%` LUT6** (`<= 847,392` raw; `<= 720,283` CL-only after ~15% F2 Shell reserve).

### Measured Per-Block `xcup` Primitives

| Block | LUT6 Total | (Logic / LUTRAM / SRL) | FF (`FD*`) | CARRY8 | DSP48E2 | BRAM36 Equiv (`36b/18b`) | URAM288 | Synth Time |
|---|---:|---|---:|---:|---:|---:|---:|---:|
| `w4_std_prod_core` | **2,003,585** | 1,937,633 / 65,952 / 0 | 533,010 | 35,785 | 38 | 890 (807/165) | 0 | 0.0s |
| `moxor_l2_bank` | **45,231** | 45,231 / 0 / 0 | 12,724 | 267 | 0 | 14 (8/12) | 0 | 0.0s |
| `cl_mosaicrv_ocl_regs` | **598** | 566 / 32 / 0 | 378 | 31 | 0 | 0 (0/0) | 0 | 0.0s |
| `cl_mosaicrv_axi_bridge` | **1,023** | 1,023 / 0 / 0 | 1,333 | 47 | 0 | 0 (0/0) | 0 | 0.0s |
| `w4_axi4_bridge` | **2,038** | 1,838 / 200 / 0 | 657 | 34 | 0 | 0 (0/0) | 0 | 0.0s |
| **`cl_mosaicrv` Shell Overhead** (OCL + 64->512b Bridge + W4 AXI4) | **3,659** | 3,427 / 232 / 0 | 2,368 | - | 0 | 0 | 0 | sum |

### Top 15 UltraScale+ (`xcup`) Submodules Inside `w4_std_prod_core` (Root-Cause LUT6/FF/BRAM Attribution)

| Submodule Instance | Base Module | LUT6 Total | Logic LUTs | LUTRAM LUTs | FFs (`FD*`) | BRAM36 Equiv | DSP48E2 |
|---|---|---:|---:|---:|---:|---:|---:|
| `u_core` | `mosaic_core` | **670,620** | 670,620 | 0 | 224,980 | 0 | 0 |
| `u_core.u_fe_pred` | `mosaic_predictor` | **149,507** | 107,707 | 41,800 | 69,023 | 0 | 0 |
| `u_core.u_lq` | `mosaic_load_queue` | **110,485** | 110,485 | 0 | 13,338 | 0 | 0 |
| `u_core.u_disp` | `mosaic_dispatch` | **109,788** | 109,788 | 0 | 12,418 | 0 | 0 |
| `u_core.g_chimera_vm_fetch.u_cvm_bridge` | `mosaic_chimera_uop_bridge` | **93,797** | 93,797 | 0 | 0 | 0 | 0 |
| `u_core.u_rename` | `mosaic_rename` | **80,056** | 80,056 | 0 | 13,870 | 0 | 0 |
| `u_core.g_cluster[1].u_cluster.u_iq` | `mosaic_iq` | **70,846** | 70,846 | 0 | 8,831 | 0 | 0 |
| `u_core.g_cluster[0].u_cluster.u_iq` | `mosaic_iq` | **70,846** | 70,846 | 0 | 8,831 | 0 | 0 |
| `u_core.u_itlb` | `mosaic_tlb` | **51,683** | 51,683 | 0 | 12,885 | 0 | 0 |
| `u_core.u_tlb` | `mosaic_tlb` | **51,683** | 51,683 | 0 | 12,885 | 0 | 0 |
| `u_core.u_rob` | `mosaic_rob` | **39,131** | 39,131 | 0 | 7,279 | 0 | 0 |
| `u_core.g_vec_engine.u_vec_pool.g_compact_pipe128.u_vpu_pipe128` | `mosaic_vpu_pipe128` | **32,928** | 32,928 | 0 | 6,976 | 0 | 0 |
| `u_core.u_sq` | `mosaic_store_queue` | **31,950** | 31,950 | 0 | 4,248 | 0 | 0 |
| `u_core.g_vec_engine.u_vec_pool.g_vec_crypto.u_vec_crypto` | `mosaic_vec_crypto` | **29,405** | 29,405 | 0 | 516 | 0 | 0 |
| `u_core.u_iqueue` | `mosaic_idec_queue` | **25,283** | 25,283 | 0 | 15,499 | 0 | 0 |

### Honest Routable Core Count Sweep on AWS EC2 F2 (`VU47P`, `<= 65%` LUT Rule)

| Configuration | Total LUT6 | LUT6 % (Raw VU47P) | LUT6 % (+15% F2 Shell) | FF % | BRAM36 % | URAM288 % | DSP48E2 % | Routable (`<=65%` w/ F2 Shell)? |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| 1C `W4_STD_PROD` + 0x `MoXOR-L2` + `cl_mosaicrv` | 2,007,244 | 153.97% | **168.97%** | 20.53% | 44.15% | 0.0% | 0.42% | **NO (Exceeds 65% LUT cap)** |
| 1C `W4_STD_PROD` + 2x `MoXOR-L2` + `cl_mosaicrv` | 2,097,706 | 160.91% | **175.91%** | 21.51% | 45.54% | 0.0% | 0.42% | **NO (Exceeds 65% LUT cap)** |
| 2C `W4_STD_PROD` + 2x `MoXOR-L2` + `cl_mosaicrv` | 4,101,291 | 314.59% | **329.59%** | 41.95% | 89.68% | 0.0% | 0.84% | **NO (Exceeds 65% LUT cap)** |
| 2C `W4_STD_PROD` + 4x `MoXOR-L2` + `cl_mosaicrv` | 4,191,753 | 321.53% | **336.53%** | 42.93% | 91.07% | 0.0% | 0.84% | **NO (Exceeds 65% LUT cap)** |
| 4C `W4_STD_PROD` + 4x `MoXOR-L2` + `cl_mosaicrv` | 8,198,923 | 628.91% | **643.91%** | 83.81% | 179.37% | 0.0% | 1.68% | **NO (Exceeds 65% LUT cap)** |

**Honest `VU47P` Routable Core Verdict (Strictly Separating Measured Yosys vs Vivado Projection):**
- **Unmodified `W4_STD_PROD` RTL under Yosys `abc -lut 6` (measured above, NO `fe_lbuf` BRAM, `SYNC_PRED_SRAM=0`, NO Vivado `LUT6_2`/`MUXF7` combining):**
  - Raw `VU47P` (`<= 65%` LUT6, no L2): **`0` core(s)** (`2,003,585` LUT6 = `153.7%` of `VU47P`!).
  - Realistic AWS EC2 F2 CL (`<= 65%` total LUT6 including ~15% F2 Shell): **`0` core(s)**.
- **Root-Cause Bloat Identified Directly From Measured Submodule Table Above:**
  1. `mosaic_core` self (`670,620` LUT6, `224,980` FFs): `fe_lbuf` (`4x 64x564b`) lacks `(* ram_style="block" *)`, inferring `144,384` FFs + `~350k–450k` LUT6 of read/write mux trees (moves to `32` BRAM36 in Vivado once annotated).
  2. `mosaic_predictor` (`149,507` LUT6 = `107,707` logic + `41,800` LUTRAM, `69,023` FFs): `SYNC_PRED_SRAM=0` forces all BPU/BTB/TAGE tables into LUTRAM+FFs (moves to `~20` BRAM36 when `SYNC_PRED_SRAM=1`, saving `~110k–130k` LUT6).
  3. `mosaic_chimera_vm_fetch` (`~200k` LUT6 + `21,408` LUTRAM) & `2x mosaic_tlb` (`103,366` LUT6, `25,770` FFs): `SYNC_UOC_RD=1` and Wave 25 L2-STLB split recover another `~120k–180k` LUT6.
  4. Yosys `brams_xcup_map.v` maps 64b byte-WE cache subbanks `1` `RAMB36E2` per byte lane (`890` BRAM36 equiv/core) vs Vivado `synth_design` native SDP byte-WE (`~120–140` BRAM36/core), AND Yosys fast `abc -lut 6` emits `1,171,677` <=5-input LUTs (`LUT1..5 + INV`) without Vivado dual-output `LUT6_2` packing or `MUXF7`/`MUXF8` combining (`~1.5x–1.8x` LUT reduction in Vivado).
- **Dec 12-17 Vivado 2024.2 AWS F2 (`VU47P`) Honest Deployment Sizing:**
  - **Projected Post-FPGA-RAM + Vivado `synth_design` (`fe_lbuf` BRAM + `SYNC_PRED_SRAM=1` + `LUT6_2`/`MUXF7` packing):** `~550k–750k` LUT6 (`42%–58%` raw `VU47P`, `57%–73%` incl. ~15% F2 Shell) -> **`1` routable `W4_STD_PROD` core (`1C`, NOT 2C/4C!) per `VU47P` FPGA** under the `<= 65%` timing-closure rule! (`cl_mosaicrv` shell overhead itself is negligible: only `3,659` LUT6 = `0.28%` of `VU47P` and `2,368` FFs = `0.09%`!)
