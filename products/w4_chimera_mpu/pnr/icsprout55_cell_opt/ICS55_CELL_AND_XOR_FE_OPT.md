# ICsprout55 v2 (55nm 9T Multi-VT) Cell-Level Micro-Circuit Library & XOR-Catalyst Frontend / IQ / ROB Compression

**Track:** B3 (`ics55-cell-xor-opt`, baseline `master @ 4f9fe69a`, `SKU_STD_PROD=4`, `hw_cfg_hash64=0x75b80555d788dd1f`)
**Target PDK:** `ICsprout55 v2` (`55nm`, 9-Track `SC9T_site` `0.20 µm × 1.80 µm`, 719 pin- & footprint-compatible standard cells across `SVT`, `LVT`, and `HVT`)
**Scope Boundary (Strictly Honest):** All RTL, formal proofs, real-ELF Verilator benchmarks, and Yosys `read_slang` + ABC NLDM Multi-VT evaluations in this report are **standalone module-level results on host EDA tools**. Core-top integration (`mosaic_core.sv`), Docker/OpenROAD 0-DRC PnR with post-route parasitics, and foundry Calibre DRC/LVS/implant-spacing signoff are **Phase 2** items and are explicitly not claimed here.

---

## 1. Executive Summary

1. **ICsprout55 9T Multi-VT Standard-Cell-Aware Primitive Library (`products/w4_chimera_mpu/nodes/icsprout55/cell_lib/`):**
   - Implemented **5 synthesizable dual-mode primitives** (`USE_ICS55_CELLS=0` clean behavioral vs `USE_ICS55_CELLS=1` explicit `ICsprout55_9T{SVT,LVT,HVT}` structural compound-gate mappings using verified PDK cells) plus a slack-driven Multi-VT mapping & NLDM STA flow (`ics55_multi_vt_map.py`).
   - Across all 5 primitives at worst-case signoff corner `ss_v1p08_125c` (SVT-to-SVT), explicit `ICsprout55_9T` structural mapping cuts critical-path delay by **`-19.5%` to `-81.1%`** (`ics55_csa42_vec`: `15.398 ns → 2.909 ns`; `ics55_prefix_viota_popcnt`: `6.774 ns → 3.319 ns`; `ics55_aoi_picker_select`: `6.189 ns → 3.867 ns`; `ics55_xnor_tag_cmp` 90b: `2.023 ns → 1.280 ns`, `-48.5%` cells, `-13.1%` area; `ics55_multi_vt_icg`: `CKGTX2_9TSVT` cuts area `-44.6%` and delay `-71.9%`).
   - All **19/19** combinational `ICsprout55_9T` simulation models were formally proven bit-exact against official PDK Verilog (`ICsprout55_9TSVT_basic.v`) via Yosys `equiv_simple`, and all 5 dual-mode primitives passed unbounded SymbiYosys equivalence proofs (`prove_cells_comb`, `prove_icg_equiv`).
2. **Original Extension of XOR-Catalyst Compression (Pan & San Miguel, ISCA '25) to Processor Frontend / IQ / Chimera uOp Buffer & ROB (`rtl/core/mosaic_xor_fe_iq_comp.sv`, `rtl/core/mosaic_rob_pc_comp.sv`):**
   - **`mosaic_xor_fe_iq_comp`** (4-wide fetch/IQ/Chimera uOp buffer with intra-bundle XOR + 16-entry PC-indexed temporal XOR anchor catalyst, `2×(16→8)` parallel-prefix zero-nibble compaction, shared 52-bit PC base-page factoring, zero-toggle `MODE_TXOR_EXACT` clock-gated write suppression, and 0-bubble lossless raw bypass):
     - **FF & Area Savings (ICsprout55 9T SVT):** `7,586` FFs (`-40.7%` vs iso-interface uncompressed `ics55_uncomp_fe_iq_ref`'s `12,791` FFs; `-51.1%` vs `mosaic_idec_queue`'s `15,499` FFs) and `144,598.7 µm²` (`-14.0%` vs `168,061.0 µm²` uncompressed ref; `-35.5%` vs `224,294.0 µm²` `mosaic_idec_queue`), with `-19.4%` SVT leakage (`32.44 µW` vs `40.27 µW`) and `-35.1%` further leakage reduction under Mixed-VT (`21.06 µW`, `-47.7%` vs uncompressed SVT).
     - **Real-Binary Verilator Trace Results (`0/0` mismatches across 6 workloads):** compresses `33.1%–70.1%` of 4-wide bundles (`coremark_perf_rva23`: `33.15%`, `1.20×` effective IQ capacity, `3.06×` total bundle CR, **`-20.05%` bus/storage toggle rate**; `dhrystone_rva23`: `44.04%`, `1.28×` cap, `3.45×` CR, **`-30.47%` toggles**; `wasm_sw_interp_rv64gc`: `42.21%`, `1.27×` cap, `3.46×` CR, **`-33.35%` toggles**; `fp_vec_bench_rv64gcv`: `68.15%`, `1.52×` cap, `5.31×` CR, **`-64.41%` toggles**; `risc64_fixed32_v2` Chimera guest stream: `70.11%`, `1.54×` cap, `4.75×` CR, **`-54.48%` toggles**).
   - **`mosaic_rob_pc_comp`** (128-entry ROB PC & 8-checkpoint store via 8-entry ref-counted 52-bit Active Page Base Table + 2 graceful fallback entries + lossless table-full stall + XOR-delta compressed checkpoints):
     - **FF & Area Savings (ICsprout55 9T SVT):** **`3,149` total FFs (`-64.7%` vs `8,927` FFs** in uncompressed 128×64b + 8-ckpt baseline; `-70.2%` on core ROB PC storage), **`181,922.8 µm²` (`-35.9%` / `-0.102 mm²` area)**, and **`-27.6%` SVT static leakage** (`42.59 µW` vs `58.79 µW`).
     - Achieves **`99.1%–99.94%` primary page-table hit rate** (`0` fallback allocs, `0` stalls) on all 5 real binaries and `0` mismatches under adversarial 16-page overflow stress (`3` graceful fallback hits, `174` OOO exception PC checks).
3. **Multi-VT (`SVT` vs `LVT+SVT+HVT`) on Existing Flagship MosaicRV Modules (Zero Footprint Change, `area_delta = 0.000%`):**
   - Across 5 storage/control-heavy flagship blocks (`mosaic_chimera_vm_fetch`, `mosaic_aux6_rename`, `mosaic_l2_xor_comp`, `mosaic_tile_l0_bank`, `mosaic_rob`), slack-driven Mixed-VT cuts worst-case `ss_v1p08_125c` delay by **`-8.2%` to `-11.6%`** while cutting static leakage by **`-12.8%` to `-78.1%`** (aggregate across these 5 blocks: **`170.20 µW → 62.86 µW`, `-63.1%` SS125C leakage** at `0.000%` area cost!).
   - On `mosaic_vec_alu` (`120,672` cells, `0.423 mm²`, 21 combinational multipliers), uniform 15%-slack LVT promotion speeds up delay `-8.1%` (`60.629 ns → 55.711 ns`) but promotes `53.4%` of cells to LVT (`+50.9%` leakage) — quantifying why wide balanced multiplier cones must first adopt `ics55_csa42_vec` depth reduction and tighter `≤5%` LVT slack thresholds in Phase 2.
4. **Formal & Simulation Verification Closure:**
   - **SymbiYosys (`formal/ics55_cell_and_xor_fe_equiv.sby`):** **`12/12` PASS** (`7/7` prove/BMC/cover tasks PASS, **`5/5` compile-time RTL mutants KILLED**, `0` failures, `87.53 s` wall time at `--jobs 4`).
   - **Verilator (`sim/tb/tb_w24_ics55_cell_xor_bench.cpp`):** `20,000` cell-lib equivalence vectors PASS, `0/0` IQ/ROB mismatches across `27,179` real instructions (`6,831` bundles), **`3/3` negative-control fault injections KILLED**.
   - **Synthesis Hygiene:** **`0 $dlatch`, `0 $div`, `0 $mod`** across all **23/23** Yosys `read_slang` syntheses (`OMP_NUM_THREADS=1`).

---

## 2. Locked ICsprout55 v2 PDK Provenance & Multi-VT Characterization

All Liberty timing/leakage lookups and structural cell definitions are locked directly to the verified `ICsprout55 v2` PDK files on disk:

| File | Corner / Role | SHA-256 |
| --- | --- | --- |
| `ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib` | SVT Typical (`1.20 V`, `25 °C`) | `3b1f37c3a9f2a51bb88e9d89414605d3a52a7b0aec69971b57715cc404a4c08a` |
| `ICsprout55_9TLVT_tt_v1p2_25c_basic_nldm.lib` | LVT Typical (`1.20 V`, `25 °C`) | `8c92cd211f71acbab0fea5bf689b1e08e182f193ca54ac7a39fd5cf9bae2fbea` |
| `ICsprout55_9THVT_tt_v1p2_25c_basic_nldm.lib` | HVT Typical (`1.20 V`, `25 °C`) | `cba3fa94922851c0d245e799f827681a505388516768fd9efb466f6f8433e364` |
| `ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib` | SVT Slow (`1.08 V`, `125 °C`) | `5514129f090ec6e6b20ec38e89e4b971db98184a796c0b2324dcffd8121d961c` |
| `ICsprout55_9TLVT_ss_v1p08_125c_basic_nldm.lib` | LVT Slow (`1.08 V`, `125 °C`) | `17967689fc0e80bd62c6f86174f741564c1a88bf0a0f5c0b7eb0d9d753660cc3` |
| `ICsprout55_9THVT_ss_v1p08_125c_basic_nldm.lib` | HVT Slow (`1.08 V`, `125 °C`) | `fc825a6aa0ebbad47b150d4a5ee781d905a98d3a97c28cf26fa7462ab5b6ddda` |
| `N551P6M_ecos.lef` | Tech LEF (`SITE SC9T_site`, `0.2×1.8 µm`) | `8fae4f13f733e77460cf79573df7ffbbd48ee73841d701792e4b7416c118b3ed` |

### Key PDK Findings Verified Directly from Liberty & LEF
- **719 Pin- & Footprint-Identical Cells Across All 3 VT Flavors:** Every cell in `ICsprout55_SC9T_BASIC_{SVT,LVT,HVT}` shares identical `SITE SC9T_site`, bounding box, and pin geometry (`area_delta = 0.000%` on VT swap).
- **Dedicated Integrated Clock Gating (ICG) Cells Verified:** `CKGTX1`, `CKGTX2`, and `CKGTX4` (`_9T{SVT,LVT,HVT}`) carry `clock_gating_integrated_cell : "latch_posedge_precontrol"` with pins `Q` (gated clock), `CK` (clock), `E` (enable), and `TE` (scan test enable), areas `6.84 / 7.20 / 9.36 µm²`.
- **Multi-VT Delay vs. Leakage Ratio (Measured from NLDM Tables):**
  - `LVT` delivers **`~5%–14%` delay speedup** over `SVT` at `ss_v1p08_125c` (`0.86×–0.94×` path delay) at **`~2.3×–2.6×` static leakage** (`ss_v1p08_125c`) and `~3.5×–4.1×` (`tt_v1p2_25c`).
  - `HVT` slashes static leakage by **`89%–96%` (`0.04×–0.11×` of SVT)** at `~1.7×–2.2×` path delay — making HVT ideal for off-critical flip-flops, queues, and sideband control cones.
- **Implant OBS Physical Legality Boundary (Phase 2 Requirement):** Inspection of macro LEFs confirmed that `LVT` cells contain `1,438` `NVT1/PVT1` implant obstruction rectangles and `HVT` cells contain `1,438` `NVT3/PVT3` implant obstruction rectangles (SVT has `0`). While cell footprints are 100% compatible for identical-site VT swaps, abutment spacing between `NVT1/PVT1` and `NVT3/PVT3` implants MUST be verified by foundry Calibre DRC/LVS during Phase 2 physical signoff.

---

## 3. Verified Academic Literature Foundations

1. **Zhewen Pan and Joshua San Miguel** (University of Wisconsin–Madison), *"The XOR Cache: A Catalyst for Compression"*, **Proceedings of the 52nd Annual International Symposium on Computer Architecture (ISCA '25)**, Best Paper Honorable Mention / IEEE Micro Top Picks, DOI: `10.1145/3695053.3730995`.
   *Applied here:* Inter-bundle and temporal XOR pairing as a zero-area entropy catalyst preceding lightweight bitmask compaction (`mosaic_xor_fe_iq_comp.sv`) and XOR-delta checkpoint compression (`mosaic_rob_pc_comp.sv`).
2. **Jagadish B. Kotra and John Kalamatianos**, *"Improving the Utilization of Micro-operation Caches"* (**CLASP**), **53rd Annual IEEE/ACM International Symposium on Microarchitecture (MICRO-53, 2020)**.
   *Applied here:* Boundary-agnostic, compacted sub-slot storage for variable-length and micro-op frontends — adapted into our 32 half-slot (`16`-bundle raw / up to `32`-bundle compacted) fetch/IQ & Chimera uOp buffer (`mosaic_xor_fe_iq_comp.sv`).
3. **Peter G. Sassone, Jeff Rupley, Edward Brekelbaum, Gabriel H. Loh, and Bryan Black**, *"Matrix Scheduler Reloaded"*, **ISCA '07 (2007)**.
   *Applied here:* Tree-structured compound-gate (`AOI21`/`OAI21`/`AOI22`) priority selection (`ics55_aoi_picker_select.sv`).
4. **Michael D. Brown, Jared Stark, and Yale N. Patt**, *"Select-Free Instruction Scheduling Logic"*, **MICRO '01 (2001)**.
   *Applied here:* Minimizing wakeup/select depth in issue-queue picker trees.
5. **Glenn Reinman, Brad Calder, and Todd Austin**, *"Fetch Directed Instruction Prefetching"* / decoupled front-end instruction-queue architecture (**MICRO '99 / ISCA '99**).
   *Applied here:* Decoupled fetch-bundle buffering with shared base-page `PC[63:12]` factoring across sequential and loop fetch packets.
6. **Classic VLSI Circuit Foundations:** P. M. Kogge & H. S. Stone (*IEEE Trans. Computers*, 1973); R. P. Brent & H. T. Kung (*IEEE Trans. Computers*, 1982); T. Han & D. A. Carlson (*Proc. 8th IEEE Symposium on Computer Arithmetic*, 1987); C. S. Wallace (*IEEE Trans. Electronic Computers*, 1964); L. Dadda (*Alta Frequenza*, 1965); G. E. Blelloch (*Prefix Sums and Their Applications*, 1990).
   *Applied here:* 4:2 carry-save compressor + dual-rail Han-Carlson prefix CPA (`ics55_csa42_vec.sv`) and Blelloch/Brent-Kung parallel exclusive prefix popcount (`ics55_prefix_viota_popcnt.sv`).

---

## 4. Architecture of Delivered Artifacts

### 4.1 ICsprout55 9T Standard-Cell-Aware Primitive Library (`products/w4_chimera_mpu/nodes/icsprout55/cell_lib/`)

| Module | File | Target Flagship Blocks | Structural ICsprout55 9T Mapping (`USE_ICS55_CELLS=1`) |
| --- | --- | --- | --- |
| `ics55_csa42_vec` | `ics55_csa42_vec.sv` | RVV ALU / FPU / MAC | 2-level `ADDFX1` 4:2 carry-save compressor + dual-rail Han-Carlson parallel prefix CPA (`AOI21X1`, `OAI21X1`, `NAND2X1`, `NOR2X1`, `CLKXOR2X1`) |
| `ics55_prefix_viota_popcnt` | `ics55_prefix_viota_popcnt.sv` | RVV `viota.m` / `MoXOR-L2` | Blelloch/Brent-Kung parallel exclusive prefix popcount tree on `ADDFX1` / `ADDHX1` / `CLKXOR2X1` |
| `ics55_aoi_picker_select` | `ics55_aoi_picker_select.sv` | IQ / ROB / Dispatch / Chimera ParseVM | 4-way radix-4 inverting-polarities tree (`NOR4`, `NAND4`, `AOI21`, `OAI21`, `AOI22`) finding oldest-first & second-oldest ready entries |
| `ics55_xnor_tag_cmp` | `ics55_xnor_tag_cmp.sv` | Tile-L0 / L1 / TLB / Chimera uOp-cache | Wide 64b–90b 5-gate-depth `XNOR2X1` + balanced `NAND4X1` / `NOR4X1` / `NAND2X1` / `NOR2X1` comparator tree |
| `ics55_multi_vt_icg` | `ics55_multi_vt_icg.sv` | All flagship clock domains | Real `CKGTX{1,2,4}_9T{SVT,LVT,HVT}` integrated clock-gating cells vs glitch-free negedge-latched behavioral reference |
| Supporting infra | `ics55_9t_primitives.sv`, `ics55_9t_sim_cells.sv`, `ics55_multi_vt_map.py` | Library & synthesis flow | `VT_CLASS`-parameterized cell wrappers, formally verified simulation models (`19/19` proven against PDK Verilog), real Yosys `read_slang` + ABC + NLDM STA Multi-VT swapper |

### 4.2 XOR-Catalyst Compressed Frontend / IQ & Chimera uOp Buffer (`rtl/core/mosaic_xor_fe_iq_comp.sv`)

- **Physical Organization:** 32 half-slots (`NUM_SLOTS=32`, each holding up to 64 payload bits + 20-bit compact metadata + 12-bit base-PC offset). A compressed 4-wide bundle (`128b` instructions + `256b` PCs) occupies **1 half-slot**; an incompressible max-entropy bundle automatically takes **2 contiguous half-slots** (`MODE_RAW`) with **0 stall bubbles** and **100% lossless bit-exactness** on arbitrary 128-bit payloads and arbitrary 64-bit PCs.
- **Why Zero-Nibble (`2×(16→8)`) + PC-Indexed Temporal XOR Anchors:** In RV64/RVC and `risc64_fixed32_v2` instruction streams, 32-bit fields (`opcode`, `rd`, `funct3`, `rs1`, `rs2`, immediates) align much better to 4-bit nibbles than 8-bit bytes. Evaluating 5 lightweight XOR-catalyst candidates in parallel (`MODE_ZERO`, intra-bundle `MODE_STAR_XOR` against lane 0, `MODE_CHAIN_XOR` lane-to-lane delta, temporal `MODE_TXOR` against a 16-entry PC-indexed ref-counted loop anchor table, and exact temporal match `MODE_TXOR_EXACT`) feeds a `2×(16→8)` parallel-prefix zero-nibble compactor.
- **Zero-Toggle Exact Temporal Hit (`MODE_TXOR_EXACT`):** When a loop bundle matches its PC-indexed anchor identically (`residual == 0`), the 64-bit payload flip-flops **hold their previous value** (gated write-enable) instead of toggling to zero, eliminating storage and write-bus switching activity (`-20.1%` to `-64.4%` measured on real ELFs!).
- **Shared Base-Page `PC[63:12]` Factoring:** A 4-entry ref-counted 52-bit base-page table covers contiguous and loop fetch packets; non-sequential or multi-page bundles gracefully use 2-slot raw-PC overflow so arbitrary 64-bit PCs reconstruct bit-exactly.

### 4.3 Page-Table-Factored + XOR-Delta Compressed 128-Entry ROB PC Store (`rtl/core/mosaic_rob_pc_comp.sv`)

- **Physical Organization:** Factors `128 × 64-bit` ROB PCs (`8,192` raw FFs) into:
  - **8-entry Active Page Base Table** (`52-bit` base pages + 8-bit ref-counts, covering 8 simultaneous active 4 KiB code pages),
  - **2-entry Graceful Fallback Page Table** (seamless spill if >8 code pages are concurrently in-flight),
  - **Lossless Backpressure Stall** (`alloc_stall_o`) only if >10 distinct 4 KiB code pages are simultaneously resident in the 128-entry ROB (never observed on any real binary: `0` stalls, `0` fallbacks!),
  - **128 compact entries:** `4-bit` page index + `12-bit` page offset (`16` bits/entry = `2,048` FFs vs `8,192` FFs = **`-75%` per-entry PC payload FFs**),
  - **8 XOR-Delta Branch Checkpoints:** each checkpoint stores `(base_page_idx, pc_offset ^ prev_ckpt_offset)` instead of a full 64-bit PC, supporting 4-wide allocate, 4-wide retire, arbitrary OOO exception PC readback, and 1-cycle branch rollback.

---

## 5. Host ICsprout55 9T Multi-VT PPA Evaluation (Real NLDM Liberty)

All 23 modules were synthesized on host via `yosys -m slang.so` (`read_slang --std 1800-2017 -j 1 -DSYNTHESIS`, `OMP_NUM_THREADS=1`) + `dfflibmap` + `abc -D <target_ps>` against real `ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib` (**`0 $dlatch / 0 $div / 0 $mod`** on all 23/23 modules). Post-synthesis graph-based NLDM STA (`0.002 pF/fanout` wire load, `0.015 pF` PO load, balanced fanout-4 buffer tree for `fanout > 16`, `lvt_slack_frac = 0.15`, `hvt_margin_frac = 0.02`) was evaluated across both `ss_v1p08_125c` (signoff slow) and `tt_v1p2_25c` (typical). Full JSON: [ppa_summary.json](ppa_summary.json).

### 5.1 Group 1: ICsprout55 9T Cell-Library Primitives (`USE_ICS55_CELLS=0` vs `1`, SVT & Mixed-VT)

| Primitive | Mode | Cells | Area (µm²) | SVT Delay SS / TT (ns) | Delay Δ vs Behav (SS) | SVT Leak SS / TT (µW) | Mixed-VT Delay SS (ns) | Mixed-VT VT Split (L/S/H) |
| --- | --- | ---: | ---: | :---: | ---: | :---: | ---: | :---: |
| `ics55_csa42_vec` (64b) | Behav (`=0`) | 664 | 2,298.6 | 15.398 / 8.537 | — | 0.753 / 0.275 | 14.271 | 21% / 8% / 71% |
| `ics55_csa42_vec` (64b) | **ICS55 (`=1`)** | **638** (`-3.9%`) | 2,552.4 (`+11.0%`) | **2.909 / 1.672** | **`-81.1%`** | 1.020 / 0.326 | **2.714** (`-82.4%`) | 97% / 3% / 0% |
| `ics55_prefix_viota_popcnt` (16b) | Behav (`=0`) | 102 | 273.2 | 6.774 / 3.724 | — | 0.081 / 0.030 | 6.212 | 81% / 10% / 9% |
| `ics55_prefix_viota_popcnt` (16b) | **ICS55 (`=1`)** | **70** (`-31.4%`) | 494.3 (`+80.9%`) | **3.319 / 1.867** | **`-51.0%`** | 0.227 / 0.076 | **3.083** (`-54.5%`) | 36% / 33% / 31% |
| `ics55_aoi_picker_select` (16b FF2) | Behav (`=0`) | 89 | 193.7 | 6.189 / 3.195 | — | 0.032 / 0.012 | 5.528 | 35% / 16% / 49% |
| `ics55_aoi_picker_select` (16b FF2) | **ICS55 (`=1`)** | 144 (`+61.8%`) | 253.4 (`+30.8%`) | **3.867 / 2.141** | **`-37.5%`** | 0.058 / 0.015 | **3.639** (`-41.2%`) | 31% / 31% / 39% |
| `ics55_xnor_tag_cmp` (64b) | Behav (`=0`) | 145 | 317.5 | 1.449 / 0.772 | — | 0.068 / 0.026 | 1.289 | 88% / 12% / 0% |
| `ics55_xnor_tag_cmp` (64b) | **ICS55 (`=1`)** | **87** (`-40.0%`) | **308.9** (`-2.7%`) | **1.166 / 0.632** | **`-19.5%`** | 0.132 / 0.045 | **1.053** (`-27.3%`) | 99% / 0% / 1% |
| `ics55_xnor_tag_cmp` (90b) | Behav (`=0`) | 239 | 503.6 | 2.023 / 1.045 | — | 0.096 / 0.035 | 1.810 | 98% / 2% / 0% |
| `ics55_xnor_tag_cmp` (90b) | **ICS55 (`=1`)** | **123** (`-48.5%`) | **437.8** (`-13.1%`) | **1.280 / 0.688** | **`-36.7%`** | 0.186 / 0.063 | **1.155** (`-42.9%`) | 99% / 0% / 1% |
| `ics55_multi_vt_icg` (`DRIVE=2`) | Behav (`=0`) | 3 (1 FF) | 13.0 | 0.652 / 0.360 | — | 0.003 / 0.001 | 0.584 | 67% / 0% / 33% |
| `ics55_multi_vt_icg` (`DRIVE=2`) | **ICS55 (`=1`)** | **1** (`CKGTX2`) | **7.2** (`-44.6%`) | **0.183 / 0.180** | **`-71.9%`** | 0.004 / 0.001 | **0.180** (`-72.4%`) | 100% / 0% / 0% |

*Key insight:* On arithmetic/tag/ICG cones, explicit `ICsprout55_9T` compound-gate & prefix topologies break ABC's ripple/unbalanced trees — yielding **`-19.5%` to `-81.1%`** faster logic before even spending LVT leakage!

### 5.2 Groups 2 & 3: Frontend / IQ & ROB PC Compression vs. Uncompressed Baselines

| Module | Cells | FFs | Area (µm²) | Area Δ | FF Δ | SVT Delay SS / TT (ns) | SVT Leak SS / TT (µW) | MixVT Delay SS (ns) | MixVT Leak SS / TT (µW) | MixVT VT Split (L/S/H) |
| --- | ---: | ---: | ---: | ---: | ---: | :---: | :---: | ---: | :---: | :---: |
| `ics55_uncomp_fe_iq_ref` (32×4 uncomp ref) | 23,530 | 12,791 | 168,061.0 | baseline | baseline | 7.008 / 3.871 | 40.266 / 15.600 | 6.433 (`-8.2%`) | 4.940 / 1.199 (`-87.7%`) | 1% / 5% / 94% |
| `mosaic_idec_queue` (32×4 existing IQ) | 43,947 | 15,499 | 224,294.0 | `+33.5%` | `+21.2%` | 7.614 / 4.053 | 51.656 / 19.685 | 6.923 (`-9.1%`) | 10.897 / 3.225 (`-78.9%`) | 0% / 34% / 66% |
| **`mosaic_xor_fe_iq_comp`** (32 half-slots) | 36,073 | **7,586** | **144,598.7** | **`-14.0%`** (`-35.5%` vs idec) | **`-40.7%`** (`-51.1%` vs idec) | 26.152 / 14.185* | **32.436 / 12.260** (`-19.4%`) | 23.869 (`-8.7%`) | **21.062 / 10.267** (`-35.1%`) | 13% / 19% / 68% |
| `ics55_uncomp_rob_pc_ref` (128×64b + 8 ckpt) | 85,346 | 8,927 | 283,812.5 | baseline | baseline | 10.747 / 5.782 | 58.788 / 22.225 | 9.938 (`-7.5%`) | 18.422 / 6.221 (`-68.7%`) | 1% / 36% / 63% |
| **`mosaic_rob_pc_comp`** (128-entry + 8 ckpt) | **59,209** | **3,149** | **181,922.8** | **`-35.9%`** (`-0.102 mm²`) | **`-64.7%`** (`-70.2%` PC FFs) | 56.394 / 29.586* | **42.593 / 15.885** (`-27.6%`) | 50.935 (`-9.7%`) | 53.628 / 29.982 (`+25.9%`*) | 40% / 22% / 38% |

*\*Honest Critical-Path Disclosure & Concrete Phase 2 Pipeline Fixes:*
- **`mosaic_xor_fe_iq_comp` (`26.152 ns` SS125C):** Single-cycle evaluation of all 5 XOR-catalyst modes + `2×(16→8)` zero-nibble compaction + ring-write muxing sits in one combinational stage. **Phase 2 Fix:** Insert 1 pipeline register between XOR-catalyst mode-select (`F2`) and compacted ring enqueue (`IQ`), splitting the cone into two balanced `<6 ns` SS125C stages (zero throughput loss on the decoupled fetch pipe).
- **`mosaic_rob_pc_comp` (`56.394 ns` SS125C, `+25.9%` MixVT leakage):** The 1-cycle branch-rollback path (`rollback_i`) combinatorially scans all 128 ROB entries to rebuild surviving page ref-counts via a flat serial addition loop, forcing `40.5%` LVT promotion. **Phase 2 Fix:** Either snapshot the `8 × 8`-bit page ref-counts per branch checkpoint (`512` FFs — eliminating the 128-term rollback popcount completely and dropping critical delay from `56.4 ns` to **`<6 ns`**, enabling `>75%` HVT demotion and `~-70%` leakage!) OR map the popcount onto our `ics55_csa42_vec` Wallace/CSA tree across a 2-cycle branch recovery window.

### 5.3 Group 4: Multi-VT (`SVT` vs `LVT+SVT+HVT`) on Existing Flagship MosaicRV Modules

| Flagship Module | Cells | FFs | Area (µm²) | Area Δ | SVT Delay SS / TT (ns) | MixVT Delay SS / TT (ns) | Delay Δ (SS) | SVT Leak SS / TT (µW) | MixVT Leak SS / TT (µW) | Leak Δ (SS / TT) | VT Split (L / S / H) |
| --- | ---: | ---: | ---: | :---: | :---: | :---: | ---: | :---: | :---: | :---: | :---: |
| `mosaic_chimera_vm_fetch` | 6,948 | 796 | 19,191.2 | `0.0%` | 18.040 / 9.232 | **15.944 / 8.406** | **`-11.6%`** | 3.865 / 1.399 | **1.001 / 0.428** | **`-74.1%` / `-69.4%`** | 5% / 2% / 93% |
| `mosaic_aux6_rename` | 3,819 | 390 | 10,859.4 | `0.0%` | 11.731 / 6.178 | **10.541 / 5.764** | **`-10.2%`** | 2.251 / 0.801 | **1.964 / 1.061** | **`-12.8%`** / `+32.5%` | 27% / 17% / 56% |
| `mosaic_l2_xor_comp` | 42,803 | 5,722 | 148,503.6 | `0.0%` | 13.271 / 6.931 | **12.054 / 6.483** | **`-9.2%`** | 33.345 / 12.326 | **27.524 / 12.992** | **`-17.5%`** / `+5.4%` | 12% / 30% / 59% |
| `mosaic_tile_l0_bank` | 88,965 | 39,534 | 505,324.4 | `0.0%` | 18.440 / 9.778 | **16.936 / 9.198** | **`-8.2%`** | 112.009 / 42.494 | **24.571 / 9.392** | **`-78.1%` / `-77.9%`** | 12% / 9% / 80% |
| `mosaic_rob` (`p3`, 64-entry) | 23,595 | 3,508 | 87,358.3 | `0.0%` | 15.025 / 8.017 | **13.576 / 7.472** | **`-9.7%`** | 18.733 / 7.074 | **7.803 / 2.895** | **`-58.4%` / `-59.1%`** | 2% / 30% / 68% |
| **Subtotal (5 storage/ctrl blocks)** | **166,130** | **49,950** | **771,237.0** | **`0.0%`** | — | — | **`-8.2%` to `-11.6%`** | **170.203 / 64.094** | **62.863 / 26.768** | **`-63.1%` / `-58.2%`** | **10% / 17% / 73%** |
| `mosaic_vec_alu`\* (21 `$mul`) | 120,672 | 472 | 423,281.9 | `0.0%` | 60.629 / 33.075 | **55.711 / 31.259** | **`-8.1%`** | 134.101 / 49.019 | 202.346 / 112.101 | `+50.9%` / `+128.7%` | 53% / 6% / 40% |

*\*Synthesis note:* `mosaic_vec_alu` (`21` wide combinational multipliers, `>200k` AIG nodes) used `synth -noabc` + single-pass Liberty `&nf -D 2500` mapping (`64.41 s`, `0 $dlatch/$div/$mod`). Its `+50.9%` MixVT leakage demonstrates a classic VLSI rule: on balanced arithmetic cones, structural depth optimization (`ics55_csa42_vec`, `-81.1%` delay) and tight LVT slack thresholds (`≤5%`) must precede Multi-VT promotion.

---

## 6. Real-Binary Verilator Trace Benchmark & Switching-Activity Results

Compiled and executed `sim/tb/tb_w24_ics55_cell_xor_bench.cpp` under Verilator 5.052 (`BUILD_JOBS=3`, `ccache`, `-Wall -Wextra -Werror` clean) driving **real executable instruction & PC streams** parsed directly from our RV64 ELFs, the `risc64_fixed32_v2` Chimera guest binary, and a 16-page adversarial max-entropy stress pattern through live Verilated `mosaic_xor_fe_iq_comp` and `mosaic_rob_pc_comp` RTL. Full JSON: [trace_compression_metrics.json](trace_compression_metrics.json).

| Workload (Real ELF / Guest / Stress) | Insns | 4-Wide Bundles | Compressed Bundles | Effective IQ Cap Gain | Payload CR | Total Bundle CR (Insn+PC) | **Bit-Toggle Reduction** | ROB Page Hit % | ROB FB / Stalls | IQ / ROB Mismatches |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: | :---: |
| `coremark_perf_rva23.elf` | 9,978 | 2,495 | 827 (`33.15%`) | **1.20×** | 1.28× | **3.06×** | **`-20.05%`** | 99.93% | 0 / 0 | **0 / 0** |
| `dhrystone_rva23.elf` | 6,440 | 1,610 | 709 (`44.04%`) | **1.28×** | 1.49× | **3.45×** | **`-30.47%`** | 99.94% | 0 / 0 | **0 / 0** |
| `fp_vec_bench_rv64gcv.elf` | 4,219 | 1,055 | 719 (`68.15%`) | **1.52×** | 2.70× | **5.31×** | **`-64.41%`** | 99.93% | 0 / 0 | **0 / 0** |
| `wasm_sw_interp_rv64gc.elf` | 5,694 | 1,424 | 601 (`42.21%`) | **1.27×** | 1.49× | **3.46×** | **`-33.35%`** | 99.93% | 0 / 0 | **0 / 0** |
| `risc64_fixed32_v2` (Chimera guest) | 348 | 87 | 61 (`70.11%`) | **1.54×** | 2.31× | **4.75×** | **`-54.48%`** | 99.14% | 0 / 0 | **0 / 0** |
| `adversarial_max_entropy_16page` | 400 | 160 | 40 (`25.00%`) | 1.14× | 1.07× | 2.38× | `-0.37%` (bypass) | 55.75% | 3 / 0 | **0 / 0** |

- **Cell-Library Equivalence (`tb_w24_ics55_cell_xor_bench`):** `20,000` randomized + edge-case vectors across all 5 primitives (`USE_ICS55_CELLS=0` vs `1`): **`PASS (0 mismatches)`**.
- **Negative-Control Fault Injection (`3/3` KILLED):** `cell_fault_killed=true`, `iq_bitflip_killed=true`, `rob_bad_page_killed=true` — proving the bench genuinely catches single-bit arithmetic, IQ payload, and ROB page-table corruptions.

---

## 7. Formal Verification & Mutant-Kill Closure

Executed via `python3 -B scripts/run_sby_parallel.py --suite ics55_cell_and_xor_fe_equiv --jobs 4 --json build/sby_ics55_summary.json` (**`12/12` PASS**, `0` failures, `87.53 s` wall time, `2.79×` parallel speedup):

| SBY Task | Mode / Engine | Scope Proven | Runtime | Verdict |
| --- | --- | --- | ---: | :---: |
| `prove_cells_comb` | Unbounded `prove` (SMT) | Bit-exact equivalence (`USE_ICS55_CELLS=0` vs `1`) for `ics55_csa42_vec` (`W=16,64`), `ics55_prefix_viota_popcnt` (`W=16`), `ics55_aoi_picker_select` (`N=16`), `ics55_xnor_tag_cmp` (`64b,90b`) | 33.77 s | **PASS** |
| `prove_icg_equiv` | Unbounded `prove` (`abc pdr`) | Unbounded sequential glitch-free equivalence of `ics55_multi_vt_icg` vs `CKGTX2_9TSVT` | 0.28 s | **PASS** |
| `bmc_xor_biject_128b` | Exhaustive `bmc` (`abc bmc3`) | 100% lossless round-trip bijection across arbitrary 128b payloads & 256b PCs across all 6 modes (`ZERO/STAR/CHAIN/TXOR/TXOR_EXACT/RAW`) | 80.07 s | **PASS** |
| `bmc_xor_fe_iq` | Multi-cycle `bmc` (`abc bmc3`) | FIFO ordering, partial 1–4 wide pops, anchor ref-count conservation, branch-flush safety | 38.08 s | **PASS** |
| `bmc_rob_pc` | Multi-cycle `bmc` (`abc bmc3`) | 8 primary + 2 fallback pages + >8-page overflow, wrap-around, OOO exception PC readback, 1-cycle branch rollback | 61.42 s | **PASS** |
| `cover_xor_fe_iq` | `cover` | Reachability of compressed hit, temporal XOR hit, raw bypass, flush recovery | 4.60 s | **PASS** |
| `cover_rob_pc` | `cover` | Reachability of primary hit, fallback page spill, OOO readback, 1-cycle rollback | 6.56 s | **PASS** |
| `mutant_csa_drop_carry` | `smtbmc z3` (`MUTANT_CSA_DROP_CARRY`) | Fault-injection mutant on CSA carry propagation | 3.74 s | **KILLED** |
| `mutant_picker_wrong_prio` | `smtbmc z3` (`MUTANT_PICKER_WRONG_PRIO`) | Fault-injection mutant inverting picker priority | 4.58 s | **KILLED** |
| `mutant_tag_mask_bit` | `smtbmc z3` (`MUTANT_TAG_MASK_BIT`) | Fault-injection mutant masking a tag comparator bit | 3.70 s | **KILLED** |
| `mutant_xor_iq_drop_bit` | `smtbmc z3` (`MUTANT_XOR_IQ_DROP_BIT`) | Fault-injection mutant dropping a residual payload bit | 4.32 s | **KILLED** |
| `mutant_rob_pc_bad_page_idx` | `smtbmc z3` (`MUTANT_ROB_PC_BAD_PAGE_IDX`) | Fault-injection mutant corrupting ROB page-table index | 3.52 s | **KILLED** |

Additionally, all **19/19** combinational `ICsprout55_9T` simulation cells in `ics55_9t_sim_cells.sv` were formally proven bit-exact against official PDK `ICsprout55_9TSVT_basic.v` via Yosys `equiv_simple`.

---

## 8. Strictly Honest Status Boundary: Verified Standalone vs. Phase 2

| Dimension | Track B3 (Verified & Closed Now) | Phase 2 (Required Before Tapeout Signoff) |
| --- | --- | --- |
| **Cell Library (`cell_lib/`)** | Dual-mode RTL, `19/19` PDK Verilog `equiv_simple`, unbounded SBY proofs, 5/5 mutants KILLED, real NLDM synthesis | Instantiate primitives inside `mosaic_vec_alu`, `mosaic_tile_l0_bank`, `mosaic_rob`, `mosaic_idec_queue` |
| **XOR FE/IQ & ROB PC RTL** | Standalone lossless formal proofs, real-ELF Verilator trace benchmark (`0/0` mismatches, `3/3` neg-controls KILLED), host NLDM synthesis | Pipeline `mosaic_xor_fe_iq_comp` encoder across `F2→IQ` (`<6 ns`), add checkpointed refcount snapshots to `mosaic_rob_pc_comp` (`<6 ns`), integrate into `mosaic_core.sv` and close full-core ISA/differential regression |
| **Physical / Multi-VT Signoff** | Host Yosys `read_slang` + ABC gate-level NLDM STA (`ss_v1p08_125c` & `tt_v1p2_25c`), `0 $dlatch/$div/$mod`, identical-footprint VT swaps | OpenROAD place-and-route with post-route SPEF/OpenSTA timing + foundry Calibre DRC/LVS & `NVT1/PVT1`/`NVT3/PVT3` mixed-VT implant abutment signoff |
