# Wave 13 Roadmap: High-Frequency Silicon Closure (`45nm` / `130nm`) & Tiny Tapeout Strategy

> **Scope & Honesty Boundary (`docs/validation-plan.md` §10.3):** Baseline physical area, timing, and power numbers cited in this roadmap are **measured** from real `yosys 0.69` (`yosys-slang`) synthesis and real OpenROAD (`openroad/orfs:latest`) Place & Route / OpenRCX SPEF extraction on **`Nangate45`** (45nm) and **`Sky130HD`** (130nm) documented in [wave12e-physical-synth-pnr.md](wave12e-physical-synth-pnr.md). All Wave 13 post-refactor area/Fmax numbers, `IHP SG13G2` estimates, `7nm` projections, and Tiny Tapeout budgets are **engineering targets and projections** until verified by post-Wave-13 OpenROAD P&R and signoff STA.

---

## 1. Current Pipeline Depth & Why Today's RTL Caps Frequency

### 1.1 Exact Current Pipeline Depth (Wave 12F Baseline: **6 Stages** on `fe_lbuf` Hit)

On the active fast-fetch path (`fe_fast_fetch_en_i = 1`, `fe_lbuf` or `LB_REPLAY` hit), `mosaic_core.sv` executes scalar instructions through a **6-stage** macro-pipeline:

```text
  [F1] Fetch + BPU + Predec + Decode + Chimera 2-to-1 Fuse  ──► u_iqueue (idec FIFO)
    │
  [RN] Rename (RAT + Free-List + Branch Ckpt) + ROB Alloc
    │
  [DP] Dispatch + Cluster Steering + PRF Bank Read + IQ/LQ/SQ Alloc
    │
  [IS+EX] Cluster IQ Wakeup/Select + ALU1 / Branch / AGU / Chained ALU2 / DTCM-L0 Hit
    │
  [WB] WB Arbiter + PRF Write + Wakeup Broadcast + ROB Mark-Done
    │
  [CM] In-Order ROB Retire + Arch RAT Commit + Store Queue Drain
```

| Path / Metric | Current Wave 12F Latency | Measured Silicon Bottleneck (`Nangate45` / `Sky130HD`) |
| :--- | :---: | :--- |
| **Minimum pipeline depth (`fe_lbuf` hit → retire)** | **6 stages** (`F1 → RN → DP → IS+EX → WB → CM`) | Too few stages for high Fmax: `F1` and `IS+EX` each pack `2–3` full logic stages into 1 cycle |
| **Branch mispredict penalty (`CORE_BR_EXEC_RECOVER`)** | **~4–5 cycles** (execute-time checkpoint redirect) | `RN` (`mosaic_rename.sv:464-480`) has a dead 64-stage serial unwind loop (`51.2 MHz` N45 / `10.4 MHz` Sky130) |
| **Load-to-use latency (MCU tiers, `SYNC_DATA_RD=0`)** | **1–2 cycles** (combinational DTCM L0 hit) | `mosaic_tile_l0` async reads map to `87k` FFs (`~1,949 kGE`) |
| **Load-to-use latency (`W4`–`W10`, `SYNC_DATA_RD=1`)** | **2–3 cycles** (sync 4-bank L0 / 2-bank L1D hit) | `mosaic_load_queue` triple-nested 64-bit `covers()` CAM (`110.7 MHz` N45 / `29.7 MHz` Sky130) |
| **Scalar ALU + Chained Chimera ALU2 (`u_alu_fus`)** | **1 cycle** (inside `IS+EX`) | **#1 Fmax killer:** Data-capture IQ select + ALU1 + chained ALU2 = **`47.8 MHz` N45 / `10.1 MHz` Sky130** |
| **Scalar FP (`mosaic_fpu.sv`)** | **4 cycles** (FMA/ADD/MUL), radix-16 FDIV/FSQRT | Unshared ~10 FMA/MUL + ~15 rounders (`563 kGE`, `146.3 MHz` N45 / `38.4 MHz` Sky130) |
| **L1I miss refill** | **+4–6 cycles** (`fe_lbuf` miss → `mosaic_icache`) | `mosaic_cache_bank` 2D `[SET][WAY]` + `g_legacy` blocks clean 1RW SRAM compilation |

### 1.2 Why 6 Stages Cannot Hit High Frequency on 130nm or 45nm

Even *after* deleting the accidental synthesis bloat (Defects `#1–#14`), a 6-stage pipeline leaves **four fundamental mega-combinational chains** that exceed a high-frequency FO4 budget (`22–26 FO4` per cycle):

1. **`F1` Mega-Path:** `fe_lbuf` tag/data lookup → RVC length scan (`fe_span_blk`) → BPU/TAGE/BTB/SRAS prediction (`u_fe_pred`) → Block-B target stitch (`fe_stitch_blk`) → `mosaic_decoder × FE_PREFUS_W` → 2-to-1 Chimera pattern fuser (`u_fuser`) → `u_iqueue` push (`~45–55 FO4`).
2. **`IS+EX` Mega-Path:** Tag wakeup → age-matrix select → 64-bit operand mux → 64-bit `mosaic_alu` (`~18 FO4` even after sharing) → dependent chained `u_alu_fus` ALU2 (`~16 FO4`) → branch compare/target (`~48–60 FO4`).
3. **`AGU + LQ/SQ STLF` Mega-Path:** Base+imm 64-bit AGU → Tile-L0 tag+data lookup + 16-entry SQ forwarding CAM + byte merge (`~40–50 FO4`).
4. **Combinational FMA/Rounding Mega-Path:** `mosaic_fpu.sv` packs 53×53 multiply + alignment shift + 161-bit CSA/CPA + LZA + normalization + IEEE-754 rounding into a shallow combinational cone (`~65+ FO4`).

---

## 2. Wave 13 Target Architecture: Re-Pipelining (`6 → 8–9` Stages) & Multi-Node Fmax Budget

### 2.1 Clean `8–9`-Stage High-Frequency Pipeline

Splitting the four mega-paths above moves MosaicRV into the classic `7–10`-stage high-frequency out-of-order / flagship-MCU sweet spot:

```text
  [F1]  Next-PC + BPU (TAGE/BTB/SRAS) + L1I/fe_lbuf Tag & Data Read
    │   ── (Fetch Packet Reg: 64B raw line + pred target/taken) ──
  [F2]  RVC Length Scan + Decoder × N + Chimera 2-to-1 Macro-Op Fuse ──► u_iqueue
    │
  [RN]  O(1) Rename (RAT + Circular Free-List + Br Ckpt) + ROB Alloc (FTQ-idx PC)
    │
  [DP]  Slim Dispatch + Bank-Local Steering + Tag-Only IQ / Word-Aligned LQ / SQ Alloc
    │
  [IS]  Tag-Only IQ Wakeup + Age-Matrix Select (zero data payloads in IQ!)
    │   ── (Issued Tag + Control Reg; 0-bubble tag wakeup loop!) ──
  [RF]  Bank-Local PRF Read + Bypass Network *(merged with IS on ultra-tiny W0/W1)*
    │
  [EX1] Shared 64b ALU1 (1 adder + 1 funnel shifter) | Branch Cmp | AGU | MulDiv S1 | FPU S1
    │   ── (EX1→EX1 full bypass for normal ALU ops: 1-cycle back-to-back!) ──
  [EX2] Chained Chimera ALU2 (u_alu_fus) | Sync 1RW L0 Hit & Word-Aligned STLF | MulDiv S2-4 | FPU S2-3
    │
  [WB]  Conditional-Sub WB Arbiter (0 $mod) + Bank-Local PRF Write + ROB Done
    │
  [CM]  In-Order ROB Retire + Arch RAT Commit + Store Queue Drain
```

**Why IPC Stays Nearly Unchanged (`≤ 2–4%` delta) While Fmax Jumps `15×–18×`:**
- **Back-to-back dependent ALU latency stays 1 cycle** (`EX1 → EX1` bypass + `IS` tag wakeup loop).
- **Dependent Chimera 2-to-1 ALU+ALU fusion (`u_alu_fus`)** stays single-uop through `F2/RN/DP/IS/RF/ROB` and executes `ALU1` in `EX1` and `ALU2` in `EX2` (with `EX2 → EX1` bypass), eliminating the dual-ALU critical path while keeping 100% of rename/ROB/IQ compression.
- **Branch mispredict penalty** increases by only `+2 cycles` (`~4–5c → ~6–7c`). On `W4-Chimera-MCU` CoreMark (`5.35 MPKI`, `0.387 CPI`), `+2 cycles × 0.00535` adds only `+0.0107 CPI` (**`-2.7%` IPC**: `8.40 → ~8.17 CM/MHz`), while Fmax climbs **~15×** on `Sky130HD` (`10.1 → 145–180 MHz`) and **~18×** on `Nangate45` (`47.8 → 800–1,000 MHz`)!

### 2.2 Stage-by-Stage FO4 Gate Budget & Multi-Node Frequency Targets

Using standard process FO4 inverter delays (including ~25% post-route wire + CTS skew margin):
- **`Sky130HD` (130nm):** `~220–260 ps / FO4` → `24 FO4` + `0.5 ns` flop/CTS ≈ **`5.8–6.8 ns` (`145–175 MHz`)** (`20 FO4` tight target: up to **`~195 MHz`**)
- **`IHP SG13G2` (130nm, Tiny Tapeout IHP PDK):** `~155–185 ps / FO4` → `24 FO4` + `0.4 ns` flop/CTS ≈ **`4.2–4.9 ns` (`200–235 MHz`)**
- **`Nangate45` (45nm):** `~40–46 ps / FO4` → `24 FO4` + `0.12 ns` flop/CTS ≈ **`1.08–1.22 ns` (`820–925 MHz`)** (`20 FO4` tight target: **`~1,050 MHz`**)
- **`7nm` (commercial projection, §10.3):** `~12–15 ps / FO4` → `24 FO4` + `0.04 ns` ≈ **`0.33–0.40 ns` (`2.5–3.0 GHz`)**

| Stage | Key Critical Cone (Post-Wave 13) | Target FO4 | `Sky130HD` (ns) | `IHP SG13G2` (ns) | `Nangate45` (ns) | Wave 12E Baseline (`N45` / `Sky130`) |
| :--- | :--- | :---: | :---: | :---: | :---: | :--- |
| **F1** | `fe_lbuf` 1RW SRAM / BPU TAGE+BTB | `18–22` | `4.8–5.8` | `3.4–4.2` | `0.85–1.05` | `predictor`: `0.79 ns` / `4.56 ns` *(already green!)* |
| **F2** | RVC span + `decoder` (`0.9 kGE`) + 2-to-1 fuser | `20–24` | `5.3–6.3` | `3.8–4.6` | `0.95–1.15` | `decoder`: `0.93 ns` / `3.84 ns` *(already green!)* |
| **RN** | O(1) RAT + circular free-list + ckpt write | `18–22` | `4.8–5.8` | `3.4–4.2` | `0.85–1.05` | `19.5 ns` / `96.2 ns` (**Defect #5**) |
| **DP** | Slim steering + bank-local alloc (`0 $mod`) | `18–22` | `4.8–5.8` | `3.4–4.2` | `0.85–1.05` | `8.1 ns` / `51.8 ns` (**Defect #4**) |
| **IS** | Tag-only IQ wakeup CAM + age-matrix select | `20–24` | `5.3–6.3` | `3.8–4.6` | `0.95–1.15` | `20.9 ns` / `99.0 ns` (**Defect #6**) |
| **RF** | Bank-local 2R PRF read + bypass mux | `16–20` | `4.3–5.3` | `3.1–3.9` | `0.78–0.95` | `1.38 ns` / `5.61 ns` (**Defect #8**) |
| **EX1** | Shared ALU1 (`1 adder`, `1 shifter`, tree `cpop`) / AGU | `20–24` | `5.3–6.3` | `3.8–4.6` | `0.95–1.15` | `alu`: `2.39 ns` / `16.7 ns` (**Defect #14**) |
| **EX2** | `u_alu_fus` ALU2 / sync-L0 + word-aligned LQ-SQ | `20–24` | `5.3–6.3` | `3.8–4.6` | `0.95–1.15` | `lq`: `9.0 ns` / `33.7 ns` (**Defect #2, #3**) |
| **WB/CM** | Cond-sub WB arb + PRF wr / FTQ-idx ROB retire | `18–22` | `4.8–5.8` | `3.4–4.2` | `0.85–1.05` | `wb/rob`: `3.64 ns` / `22.8 ns` (**Defect #10, #11**) |
| **Full Core** | **Target Post-Route Frequency (`W4-Chimera-MCU`)** | **`≤24 FO4`** | **`145–175 MHz`** | **`200–230 MHz`** | **`820–1,000 MHz`** | **`47.8 MHz` N45 / `10.1 MHz` Sky130 AS-IS** |

---

## 3. Phased Wave 13 Execution Plan (`Wave 13A` → `13D`)

Every sub-wave maps directly to the 14 defects measured in [wave12e-physical-synth-pnr.md](wave12e-physical-synth-pnr.md), with mandatory **functional (Spike-golden, ZERO QEMU)** + **physical (Yosys + OpenROAD P&R on `Nangate45` AND `Sky130HD`)** exit gates.

### Wave 13A — Zero-Risk Structural Pruning & Synthesis Hygiene (`~65%` of Total Area Reduction, `0%` IPC Delta)

| Item | Defect # | Exact RTL Files & Action | `W4-MCU` Area Delta | `N45` / `Sky130` Fmax Unlock |
| :--- | :---: | :--- | :---: | :--- |
| **13A-1** | **#1** | Add `MOSAIC_VEC_ENABLE` parameter/profile gate in `config/schema/geometry.schema.json`, `tools/gen_config.py`, and `rtl/core/mosaic_core.sv` (`u_vec_pool`, `u_vec_lsu`, `u_vec_restart`, `uc_vrf_mirror_q`, `vec_chain` gated off on MCU profiles `W1`/`W1.5`/`W4-MCU`); convert `mosaic_vec_alu.sv:429-475` dynamic `input int w` loop bounds to static constants so `vec_alu` is 100% ASIC-synthesizable on `W4`–`W10`. | **`-5,000+ kGE`** on MCU tiers | Unblocks full-core ASIC Yosys synthesis |
| **13A-2** | **#5** | Delete dead 32–512-stage combinational journal-unwind loop in `rtl/core/mosaic_rename.sv:464-480` (Wave 11A already executes O(1) branch checkpoint restore; rare trap flush walks 1–4 entries/cycle or restores committed arch-RAT); replace free-list scan with circular FIFO. | **`-590 kGE`** (`634 → ~40 kGE`) | `rename`: **`51 → 650+ MHz`** N45 / **`10.4 → 150+ MHz`** Sky130 |
| **13A-3** | **#10** | Gate debug-only `stash_value_q[ROB_N×64b]` with `` `ifndef SYNTHESIS `` in `rtl/core/mosaic_wb_arbiter.sv:877`; replace all `(rr + k) % SOURCES` `$mod` operators (`1,244` dividers on `W4-MCU`/`W10`!) with conditional subtract `if (s >= N) s - N`. | **`-110 kGE`** (`W4-MCU`) / **`-1,660 kGE`** (`W10`) | `wb_arb`: **`275 → 600+ MHz`** N45 / **`49 → 135+ MHz`** Sky130 |
| **13A-4** | **#12** | Pre-compute `lower_q[i]`/`upper_q[i]` on CSR write (or 3-gate NAPOT mask `~(a ^ (a+1))`) in `rtl/core/mosaic_pmp.sv:246-298`. | **`-165 kGE`** (`173 → ~7 kGE`) | `pmp`: **`371 → 900+ MHz`** N45 / **`69 → 180+ MHz`** Sky130 |
| **13A-5** | **#8** | Restrict slot `s` in `rtl/core/mosaic_prf.sv:269,437,516` to read **only its home bank `s`** (dispatch already bank-routes!) and trim `gen_q` width from 16b to 6b. | **`-330 kGE`** (`W4-MCU`) / **`-1,680 kGE`** (`W10`) | `prf`: **`747 → 950+ MHz`** N45 / **`178 → 210+ MHz`** Sky130 |
| **13A-6** | **#13b** | Strip bulk data-array `if (rst)` loops in `mosaic_core.sv` (`valid_q` reset only); gate unused `preview_token` (`71 kGE`), `shadow_dvr`, and `mpp_gate` on MCU profiles; share one predictor (`u_fe_pred`) instead of duplicating `u_fetch`'s predictor (`-34 kGE`). | **`-220+ kGE`** core glue | Eliminates `WR=33..40` reset ports |

**Wave 13A Exit Gate:** `0%` IPC regression across `102/102` Spike-golden sweeps; `W4-Chimera-MCU` bottom-up logic drops from `12,627 kGE → ~4,800 kGE`; `rename`, `wb_arbiter`, `pmp`, and `prf` all clear **`≥600 MHz` (`N45`) / `≥135 MHz` (`Sky130HD`)** in OpenROAD P&R.

---

### Wave 13B — Memory, LSU & Dispatch Silicon Realism (`~30%` of Total Area Reduction, SRAM Compiler Closure)

| Item | Defect # | Exact RTL Files & Action | `W4-MCU` Area Delta | `N45` / `Sky130` Fmax Unlock |
| :--- | :---: | :--- | :---: | :--- |
| **13B-1** | **#3** | Rewrite `rtl/core/mosaic_load_queue.sv:241-247,392-473` and `rtl/core/mosaic_store_queue.sv` to store pre-computed word-aligned `pa[63:3]` + 8-bit `byte_mask` (zero `base+imm` inside CAM; single 61-bit compare per `(LQ, SQ)` pair + 8-bit AND overlap + narrow exported interface instead of flat `2,774`-pin array!). | **`-1,660 kGE`** (`1,720 → ~55 kGE`) | `lq`/`sq`: **`111 → 650+ MHz`** N45 / **`30 → 145+ MHz`** Sky130 |
| **13B-2** | **#2, #9** | Convert `mosaic_tile_l0_bank.sv` and `mosaic_cache_bank.sv` to **1D per-way `1RW` synchronous SRAM wrappers** (`genvar w` SRAM macro instances) + **4-way set-associative tag SRAM** (4 tag compares/cycle instead of `RD=74` full-bank `pa_line_q` CAM and `RD=773` async `data_mem_q`!). On `W4-MCU`, keep 1-cycle synchronous DTCM SRAM (`EX1` addr → `EX2` data = 2-cycle load-to-use, zero FFs!). | **`-2,190 kGE`** (`2,319 → ~115 kGE` ctrl + clean `82 KiB` 1RW SRAMs) | `tile_l0`/`cache_bank`: **`98 → 700+ MHz`** N45 / **`15 → 150+ MHz`** Sky130 |
| **13B-3** | **#4** | Slim `disp_ent_t` in `rtl/core/mosaic_dispatch.sv:881,1767-1876` (drop duplicate `64b` operand values once tag-only IQ lands; split rare vector/FP side-payload); replace `tag_const_val_q[PRF_N×64b]` with an 8-entry constant table; eliminate all `% DSP_CLUSTERS` / `% DSP_BANKS` `$mod` dividers. | **`-680 kGE`** (`833 → ~145 kGE`) | `dispatch`: **`123 → 650+ MHz`** N45 / **`19 → 145+ MHz`** Sky130 |
| **13B-4** | **#11** | Replace `64b slot_pc` flip-flops in `rtl/core/mosaic_rob.sv:421` with `10–12b` FTQ block-ID + intra-block offset (full 64-bit PCs read from 32-entry FTQ SRAM/RF only on trap/redirect/retire). | **`-115 kGE`** (`190 → ~75 kGE`) | `rob`: **`305 → 650+ MHz`** N45 / **`44 → 150+ MHz`** Sky130 |

**Wave 13B Exit Gate:** `W4-Chimera-MCU` bottom-up logic drops from `~4,800 kGE → ~1,100 kGE`; `100%` of L1I, L1D, and Tile-L0 data/tag banks cleanly infer standard `1RW` SRAM macros (`0` async-read FF arrays); all memory/LSU/dispatch/ROB blocks clear **`≥600 MHz` (`N45`) / `≥140 MHz` (`Sky130HD`)** in OpenROAD P&R.

---

### Wave 13C — Datapath Sharing, Tag-Only IQ & `8–9`-Stage Re-Pipelining (Full High-Fmax Closure!)

| Item | Defect # | Exact RTL Files & Action | `W4-MCU` Area Delta | `N45` / `Sky130` Fmax Unlock |
| :--- | :---: | :--- | :---: | :--- |
| **13C-1** | **#7** | Refactor `rtl/core/mosaic_fpu.sv:1934+` into **one unified 3-stage pipelined FMA datapath** (`FADD = a×1+b`, `FMUL = a×b+0`, `FMA = a×b+c`) + **one shared IEEE-754 `fp_round_pack`** (replacing ~10 duplicate multipliers and ~15 duplicate rounders; retain radix-16 iterative `FDIV/FSQRT` sharing the FMA's normalizer). | **`-505 kGE`** (`563 → ~58 kGE`) | `fpu`: **`146 → 800+ MHz`** N45 / **`38 → 165+ MHz`** Sky130 |
| **13C-2** | **#14** | Refactor `rtl/core/mosaic_alu.sv` to **1 shared 64-bit carry-select/Kogge-Stone adder + 1 shared 64-bit funnel shifter + 6-level CSA tree `cpop`/`clz`** (`11.5 → ~3.5 kGE`), and `rtl/core/mosaic_muldiv.sv:515` from `128×16b` to **pipelined `64×16b` Booth-CSA** (`33.5 → ~12 kGE`) while keeping DIEL constant-time execution. | **`-105 kGE`** across `8` ALUs + `2` MulDivs | `alu`/`muldiv`: **`418 → 900+ MHz`** N45 / **`60 → 180+ MHz`** Sky130 |
| **13C-3** | **#6 + Split** | Convert `mosaic_cluster.sv` / `mosaic_iq.sv` from data-capture IQ (`3×64b`/slot) to **tag-only IQ** + **post-issue `RF` stage (PRF read + bypass)**; split `F1 → F1 + F2` (fetch-packet register between BPU/`fe_lbuf` and decode/fuser); split dependent Chimera `u_alu_fus` (`ALU1` in `EX1` → `ALU2` in `EX2` with `EX2→EX1` bypass). | **`-400 kGE`** (`566 → ~160 kGE`) | `cluster`: **`47.8 → 820+ MHz`** N45 / **`10.1 → 155+ MHz`** Sky130 |
| **13C-4** | **RVV (`W4`–`W10`)** | Replace serial element-handshake `mosaic_vec_fp` / `mosaic_vec_alu` copies (`8×583 kGE`) with a **shared 2–4-lane pipelined VPU** reusing the Wave 13C unified 3-stage FMA (`~60 kGE/lane` instead of `583 kGE/lane` — **10× smaller** and **2×–3× higher `fp_vec_bench`/`general_stress` IPC**!). | **`-4,400 kGE`** on `W4`–`W10` RVV tiers | `vec_pool`: **`65 → 750+ MHz`** N45 |

**Wave 13C Exit Gate:** Full **`W4-Chimera-MCU`** logic reaches **`~420–540 kGE`** + `~82 KiB` SRAM; every sub-block AND integrated core hits **`800–1,000 MHz` (`Nangate45`) / `145–175 MHz` (`Sky130HD`) / `200–230 MHz` (`IHP SG13G2`)** with **`≥8.0 CM/MHz`** Spike-golden CoreMark (yielding **`~6,500–8,200` CoreMark** @ 45nm and **`~1,180–1,880` CoreMark** @ 130nm!).

---

### Wave 13D — Full-Core OpenROAD P&R Signoff & 130nm Tiny Tapeout Bring-Up

1. **Full `W4-Chimera-MCU` Hierarchical/Flattened OpenROAD P&R** (`0 DRC`, OpenRCX SPEF post-route STA, IR-drop & power report) on **`Nangate45`**, **`Sky130HD`**, and **`IHP SG13G2`**.
2. **Tiny Tapeout `W0-TinyTT` Bring-Up & GDSII Tapeout Flow** (see §4 below) through `OpenLane 2` / `LibreLane` with `tt_um_mosaic_tinytt` wrapper, QSPI PMOD co-simulation, and post-P&R gate-level simulation (GLS) on CoreMark & Dhrystone!

---

## 4. 130nm Tiny Tapeout Strategy (Honest Area Math + 3 Realizable Tracks)

### 4.1 Real Tiny Tapeout Physical Constraints (No Guesswork!)

Before taping out on **Tiny Tapeout**, the design **must fit the exact physical tile geometry and pin envelope** of the shuttle:

| Tiny Tapeout Parameter | **SkyWater `Sky130` (`sky130A`)** | **IHP `SG13G2` (`ihp-sg13g2`) — Recommended!** | **130nm Caravel / OpenFrame / IHP MPW** |
| :--- | :---: | :---: | :---: |
| **1×1 Tile Area** | `161 × 112 µm` (`~18,000 µm²`) | `202 × 155 µm` (`~31,300 µm²`) | User area `~10.0 mm²` (`2.92 × 3.52 mm`) |
| **1×1 Usable Logic Capacity** | `~1.0 kGE` (`sky130_fd_sc_hd`) | **`~1.5–2.0 kGE`** (`sg13g2_stdcell`) | `~500–800 kGE` + compiled SRAM macros |
| **Max Standard Multi-Tile (`8×2` = 16 tiles)** | **`~16–20 kGE`** (`~1,280 × 224 µm`) | **`~24–32 kGE`** (`~1,616 × 310 µm`) | Full SoC / chiplet |
| **Pin Envelope** | `8` in (`ui_in`), `8` out (`uo_out`), `8` bidir (`uio`), `clk`, `rst_n` | Same (`24` user I/O + `clk`/`rst_n`) | `38` GPIO + Wishbone + Mgmt SoC |
| **Practical External Memory** | External QSPI PMOD (`W25Q128` Flash + `APS6404L` PSRAM on `uio[7:0]`) | Same QSPI PMOD (or tiny 256–512B RF/latch cache) | On-chip `64–128 KiB` SRAM (IHP `RM_IHPSG13_1P` / OpenRAM) |
| **Typical Shuttle Cost** | `~$500` (`1×1`) to `~$1.5k–$2.5k` (`8×2`) | `~$500` (`1×1`) to `~$1.5k–$2.5k` (`8×2`) | `$10k–$25k` (or sponsored open-silicon grant) |
| **Realistic Core Clock (`130nm`)** | `64–100 MHz` board (`100–160 MHz` internal STA) | **`64–100 MHz` board (`150–210 MHz` internal STA)** | **`140–230 MHz`** (with on-chip SRAM) |

**The Key Physical Reality Check:**
- Even after Wave 13 removes **96% of current bloat**, a full 64-bit OoO `W1` (`~130 kGE` + `24 KiB` SRAM) or `W4-Chimera-MCU` (`~450 kGE` + `82 KiB` SRAM) is **8×–25× too large for a Tiny Tapeout `8×2` tile** (`16–32 kGE` max, no on-chip multi-KiB SRAM macros).
- **Therefore, MosaicRV should run a clean 3-Track 130nm Tapeout Ladder** — starting on Tiny Tapeout immediately while scaling up to full `W4-Chimera-MCU` on a 130nm MPW!

---

### 4.2 Track TT-1: `W0-TinyTT` — Real MosaicRV Chimera CPU on Tiny Tapeout (`8×2`, `IHP SG13G2` or `Sky130`)

Design a **dedicated Tiny Tapeout profile `W0-TinyTT`** inside the MosaicRV family that fits cleanly inside **`8×2` tiles (`~16–22 kGE`)** while preserving MosaicRV's signature **Chimera 2-to-1 Macro-Op Fusion** DNA (so it is *not* another boring plain RV32I core!):

| `W0-TinyTT` Sub-Block | Architecture & Silicon Strategy | Est. Area (`kGE`) | Target Fmax (`Sky130` / `IHP`) |
| :--- | :--- | :---: | :---: |
| **ISA & Pipeline** | **`RV32IMC` (or `RV32EMC` + `Zba`/`Zbb` subset)**, **5-stage in-order** (`F1 → F2/Dec/Fuse → EX1 → EX2/Mem → WB`) with full forwarding | — | `120–150 MHz` / `170–210 MHz` |
| **Register File** | `32×32b` (`RV32I`, `~5.2 kGE`) or **`16×32b` latch-based RF (`RV32E`, `~2.4 kGE`)** — latch RF saves ~50% FF area on 130nm! | `2.4 – 5.2` | `>200 MHz` |
| **Shared 32-bit `mosaic_alu` + Mini-Chimera Fuser** | Wave 13C shared single-adder + funnel-shifter 32b ALU (`~1.8 kGE`) + **Chimera 2-to-1 fusion** for `lui+addi`, `sh1/2/3add+load`, `alu+branch` (`~1.8 kGE`) | `3.6` | `150–200 MHz` |
| **Iterative MulDiv (`M` ext)** | 32×4b radix-16 iterative multiplier/divider (8 cycles MUL, 16 cycles DIV, DIEL-clean) | `2.2` | `160–220 MHz` |
| **Mini Loop-Buffer / 128B Line Prefetch Buffer** | 2-line (64B) instruction fetch buffer + 8-entry loop buffer (hides QSPI latency on tight loops like CoreMark CRC/matrix!) | `3.2` | `160–220 MHz` |
| **Pipeline Control + CSRs + Forwarding** | 5-stage hazard/bypass, `mcycle`/`minstret`, trap/IRQ, UART/GPIO MMIO | `2.8` | `150–200 MHz` |
| **Shared QSPI Flash + PSRAM Controller** | Compatible with the standard Tiny Tapeout QSPI PMOD (`W25Q128` + `APS6404L` on `uio[7:0]`), 4-bit DDR/SDR streaming burst | `2.2` | `64–100 MHz` I/O (`÷2` QSPI clk) |
| **Total `W0-TinyTT`** | **Fits `8×2` `Sky130` (`~16.4 kGE` `RV32E`) or `8×2` `IHP SG13G2` (`~19.2 kGE` full `RV32IMC`)!** | **`16.4 – 19.2 kGE`** | **`120–150 MHz` Sky130 / `170–210 MHz` IHP** *(64–100 MHz board)* |

**Why `W0-TinyTT` Stands Out on Tiny Tapeout:**
- Most Tiny Tapeout RISC-V cores (like `TinyQV`, `4-bit` serial ALU in `2×2`–`3×2`) execute at `~0.15–0.35 IPC`.
- `W0-TinyTT` brings a **full 32-bit single-cycle shared ALU + Chimera 2-to-1 macro-op fusion + 64B loop-buffer** into `8×2` tiles: on tight loops hitting the loop buffer, it targets **`~1.15–1.35 IPC` (`~3.0–3.5 CM/MHz` burst)** — **4×–6× faster per MHz than serial TT cores**, while running real compiled RV32IMC/RV32EMC C binaries straight off the standard Tiny Tapeout QSPI PMOD!

**Exact `tt_um_mosaic_tinytt` Pin Map (Tiny Tapeout Standard 24-Pin Interface):**
- `uio[0]`: `qspi_cs_flash_n` (out)
- `uio[1]`: `qspi_io[0]` / MOSI (bidir)
- `uio[2]`: `qspi_io[1]` / MISO (bidir)
- `uio[3]`: `qspi_sclk` (out)
- `uio[4]`: `qspi_io[2]` (bidir)
- `uio[5]`: `qspi_io[3]` (bidir)
- `uio[6]`: `qspi_cs_psram_n` (out)
- `uio[7]`: `qspi_cs_aux_n` / debug trigger (out)
- `uo_out[0]`: `uart_tx` (`115200` / `921600` baud console for CoreMark printout!)
- `uo_out[1]`: `spi_debug_miso` / heartbeat LED
- `uo_out[7:2]`: `gpio_out[5:0]` / retired-PC / Chimera-fusion live LED activity counter
- `ui_in[0]`: `uart_rx`
- `ui_in[1]`: `boot_mode` (`0` = QSPI Flash XIP, `1` = UART/SPI SRAM boot)
- `ui_in[2]`: `chimera_fuse_en` (live hardware A/B toggle for 2-to-1 fusion right on the demo board!)
- `ui_in[7:3]`: `gpio_in[4:0]` / clock-divider & QSPI latency straps

---

### 4.3 Track TT-2: Fast Low-Cost Sub-Block Silicon Proof (`4×2`–`8×2` Tiles, `~$600–$1,200`)

If you want to verify **64-bit MosaicRV Wave 13C datapath Fmax on real 130nm silicon first** before committing to a full chiplet MPW:
- Tape out the Wave 13C **64-bit shared `mosaic_alu` (`~3.5 kGE`) + `64×16` CSA `mosaic_muldiv` (`~12 kGE`) + BIST LFSR & on-chip PLL/ring-oscillator frequency sweep wrapper (`~2.5 kGE`)** = **`~18 kGE`** (`8×2` Sky130 or `6×2` IHP SG13G2).
- On the lab bench, sweep an internal ring-oscillator clock (bypassing the 66 MHz external pin limit!) to **directly measure silicon Fmax (`160–220 MHz`)** and correlate it 1-to-1 against our OpenROAD + OpenRCX SPEF STA predictions!

---

### 4.4 Track TT-3: Full `W4-Chimera-MCU` (`8.40 CM/MHz`) on 130nm MPW (`IHP SG13G2` / `Sky130` Caravel)

Once Wave 13A–13C closes `W4-Chimera-MCU` at **`~420–540 kGE` logic + `~64–82 KiB` SRAM**, it fits cleanly inside a standard **130nm MPW (`~10–12 mm²` die)**:

| Metric | `W4-Chimera-MCU` on `Sky130HD` 130nm MPW | `W4-Chimera-MCU` on `IHP SG13G2` 130nm MPW | `W4-Chimera-MCU` on `Nangate45` 45nm (Reference) |
| :--- | :---: | :---: | :---: |
| **CoreMark/MHz (Post-8-Stage Target)** | `~8.15 – 8.25` | `~8.15 – 8.25` | `~8.15 – 8.25` |
| **Stdcell Logic Area** | `~420–540 kGE` (`~1.6–2.0 mm²` cell) | `~420–540 kGE` (`~2.1–2.7 mm²` cell) | `~420–540 kGE` (`~0.34–0.43 mm²` cell) |
| **On-Chip SRAM (`64–82 KiB`)** | OpenRAM (`~6.2–7.9 mm²`) | **IHP `RM_IHPSG13_1P` (`~3.2–4.2 mm²` — 2× denser!)** | `fakeram45` (`~0.35 mm²`) |
| **Est. Routed Core Die (incl. SRAM)** | `~10.2–11.8 mm²` | **`~7.0–8.5 mm²`** *(fits comfortably in 10 mm² MPW!)* | `~0.95–1.15 mm²` |
| **Post-Route Fmax Target** | **`145–175 MHz`** | **`200–230 MHz`** | **`820–1,000 MHz`** |
| **Absolute CoreMark (`CM/MHz × Fmax`)** | **`1,180 – 1,440`** | **`1,630 – 1,900`** | **`6,680 – 8,250`** |

> **Why `IHP SG13G2` is the #1 130nm Foundry Target for MosaicRV:** Compared to `Sky130HD`, IHP's open-source 130nm BiCMOS/CMOS PDK (`ihp-sg13g2`) offers **~1.5–2× higher Tiny Tapeout tile capacity**, **~25–35% higher Fmax**, **2× denser foundry-qualified open-source SRAM macros (`RM_IHPSG13_1P_*`)**, and active Tiny Tapeout + EU/open-silicon MPW shuttles.

---

## 5. Summary Milestone Checklist (Recommended Starting Sequence)

1. **Immediate Next Milestone — Wave 13A (`~1–2` engineering iterations):** Prune Defects `#1, #5, #8, #10, #12, #13b` (`-6.4M kGE` on `W4-MCU`, `rename` `51 → 650+ MHz`, `0%` IPC loss, full `102/102` Spike-golden + OpenROAD re-check).
2. **Wave 13B (`~2` iterations):** Word-aligned `LQ/SQ`, `1RW` SRAM `tile_l0` & `cache_bank`, slim `dispatch`, FTQ-indexed `rob` (`W4-MCU` drops to `~1.1M GE`, `100%` SRAM compiler closure).
3. **Wave 13C (`~2–3` iterations):** Unified 3-stage FMA `mosaic_fpu`, shared `mosaic_alu`/`mosaic_muldiv`, tag-only IQ + `8–9`-stage pipeline split (`F1/F2`, `IS/RF`, `EX1/EX2`) → **`W4-Chimera-MCU` `~450 kGE`, `820–1,000 MHz` (`45nm`) / `145–175 MHz` (`Sky130HD`) / `200–230 MHz` (`IHP SG13G2`)**.
4. **Parallel or Follow-On — Track TT-1 (`W0-TinyTT`):** Instantiate the `~16–19 kGE` Chimera-fused RV32IMC/RV32EMC Tiny Tapeout core using Wave 13C's shared `mosaic_alu`, iterative `muldiv`, and Chimera 2-to-1 fuser, and close GDSII on **`IHP SG13G2` `8×2` Tiny Tapeout**!
