# MosaicRV Wave 16B & Chimera v2.5: Same-Source Hardware WebAssembly Horizontal Comparison & Near-Native Frontend Verification

**Status:** PASS (100% Bit-Exact Across All Standard W3C Engines; 32/32 Same-PDK Synthesis & 24/24 Buffered OpenROAD STA PASS; 12/12 SymbiYosys Formal PASS; 71/71 Chimera v2.5 QEMU/KVM/Docker Contract Checks PASS)  
**Scope:** Wave 16B + Chimera v2.5 (`mosaic_chimera_v25_fe` + `mosaic_chimera_uop_cache` + `mosaic_chimera_v2_fe` + `mosaic_chimera_emitter` + `mosaic_chimera_cbc`)  
**Reproducibility Pipeline:** [`tools/chimera/build_wasm_std_benchmarks.py`](../../tools/chimera/build_wasm_std_benchmarks.py) -> [`tools/chimera/synth_wasm_hw_compare.py`](../../tools/chimera/synth_wasm_hw_compare.py) -> [`tools/chimera/repro_wasm_hw_eval.py`](../../tools/chimera/repro_wasm_hw_eval.py)  
**Machine-Readable Artifacts:** [`wave16b_wasm_eval_data.json`](wave16b_wasm_eval_data.json), [`wave16b_wasm_eval_data.csv`](wave16b_wasm_eval_data.csv)  
**Publication Figures:**
- [`products/w4_chimera_mpu/diagrams/chimera_v2_wasm_coremark_dhrystone_comparison.svg`](../../products/w4_chimera_mpu/diagrams/chimera_v2_wasm_coremark_dhrystone_comparison.svg)
- [`products/w4_chimera_mpu/diagrams/chimera_v2_wasm_silicon_pareto.svg`](../../products/w4_chimera_mpu/diagrams/chimera_v2_wasm_silicon_pareto.svg)

---

## 1. Executive Summary

Wave 16B establishes a **strictly comparable, 100% bit-exact, same-binary, same-PDK horizontal evaluation** of MosaicRV's strictly `R01`-compliant programmable Chimera frontend against external open-source hardware WebAssembly CPUs, a real compiled `-O3` RV64 software WebAssembly interpreter running on live `W4_STD` AXI4 RTL, live Node.js V8, and peer-reviewed hardware WebAssembly literature — and introduces **Project Chimera v2.5 (`mosaic_chimera_v25_fe` + `mosaic_chimera_uop_cache`)** to close the per-MHz performance gap toward native RVA23 while strengthening hardware acceleration for **QEMU-TCG DBT, KVM hypervisors, and Docker/OCI sandboxes**.

### Headline Verified Results (Same Frozen W3C `.wasm` Binaries & Same Buffered 4-PDK Flow)

1. **Same-Source, Frozen Standard W3C `.wasm` Artifacts (100% Bit-Exact vs Spike & Node.js v26.13.1 V8):**
   - [`tests/benchmarks/wasm/coremark_w3c.wasm`](../../tests/benchmarks/wasm/coremark_w3c.wasm) (`17,746 B`, SHA-256 `9ebc60f0...e9e14015`, `781,060` dynamic Wasm ops, exact Spike-matched signature `0xe9f5e7141fd78e3a`).
   - [`tests/benchmarks/wasm/dhrystone_w3c.wasm`](../../tests/benchmarks/wasm/dhrystone_w3c.wasm) (`7,468 B`, SHA-256 `8d8d4309...858ba820`, `267,051` dynamic Wasm ops, exact Spike-matched signature `0x6b705f33111484ff`).
   - Union of distinct MVP opcodes across both standard benchmarks = `61/61` (`100%` covered dynamically by `tools/chimera/packs/wasm_core_v1.json`, strictly zero hardcoded opcodes in RTL).
2. **Chimera v2.5 Near-Native Hardware Wasm Breakthrough (Live Verilator `Vmosaic_chimera_v25_fe` RTL + Calibrated `W4_STD` Backend & Shared `6×1024` TAGE):**
   - **`W4-Chimera-v2.5-MPU (512-UOC 4-Way)`:** **`6.4530 CoreMark/MHz`** (`154,967` cyc = **`0.198` cyc/Wasm-op**, **`70.4%`** of bare-metal Native RVA23 C `9.1613` / **`79.1%`** of AXI4-kernel Native RVA23 C `8.1551`; **`11.15×`** faster than `Millillion/wasmetal`, **`70.6×`** faster than compiled `-O3` RVA23 SW interpreter, **`4.91×`** faster than Chimera v2.0 `512-DuC`!) and **`2.1737 DMIPS/MHz`** (`52,367` cyc, **`64.1%`** of Native RVA23 C `3.3925`; **`11.90×`** faster than `wasmetal`, **`73.4×`** faster than SW interpreter!).
   - **`W4-Chimera-v2.5-MPU (256-UOC 4-Way, Default SKU)`:** **`6.1999 CoreMark/MHz`** (**`67.7%`** of bare Native RVA23, **`10.72×`** vs `wasmetal`, **`67.9×`** vs SW interp) and **`2.1732 DMIPS/MHz`** (`99.82%` UOC hit, **`11.90×`** vs `wasmetal`).
   - **`W2-Pod-v2.5 (128-UOC 4-Way, 2A/1M/1L/1S, `FRAME_WIN=4`)`:** **`5.3395 CoreMark/MHz`** (**`9.23×`** vs `wasmetal`, **`58.4×`** vs SW interp) and **`1.2377 DMIPS/MHz`** (**`6.78×`** vs `wasmetal`, **`41.8×`** vs SW interp).
   - **Micro-Op Compression:** Compresses `781,060` guest Wasm ops down to **`330,195` native RVA23 µops (`0.423` µops/Wasm-op — `80.0×` fewer native ops than the `26.42M`-insn SW interpreter, and within `7.4%` of hand-compiled Native RVA23 C's `307,435` instructions!)** via Stack-RAT folding, extended immediate folding, zero-µop structural label elision, and **`35,379` hardware `p_cmp_br_fuse_c` compare+branch macro-op fusions**.
3. **Same-PDK 4-Target Buffered Synthesis & OpenROAD STA (`32/32` Synth PASS, `24/24` STA PASS, `0` Undriven Nets):**
   - Standalone **`mosaic_chimera_uop_cache` (256-entry, 4-way 1R1W tag SRAMs, 8-window call stack):** only **`17.44 kGE` Nangate45 (`775.86 MHz`) / `17.38 kGE` IHP 130nm (`238.62 MHz`)**, `634` FFs, `12.33 KiB` SRAM.
   - Full **`mosaic_chimera_v25_fe` (256-UOC 4-Way + 128-CBC):** **`228.17 kGE` Nangate45 (`284.62 MHz`) / `367.11 kGE` IHP SG13G2 & SG13CMOS5L (`61.10 MHz`)**, `33.01 KiB` SRAM (`5.7×` less SRAM than `wasmetal_core`'s `188.31 KiB`!) — **smaller logic area than `wasmetal_core`** (`241.07 kGE` N45 / `390.44 kGE` 130nm) while delivering **`30.5×` higher real-time CoreMark on Nangate45 (`1,764.6` vs `57.8 CM`)** and **`35.1×` on 130nm IHP SG13G2 (`378.8` vs `10.8 CM`)**!
   - Full **`mosaic_chimera_v25_fe_512` (512-UOC 4-Way + 128-CBC):** **`233.56 kGE` Nangate45 (`287.36 MHz`) / `375.74 kGE` IHP 130nm (`71.91 MHz`)**, `45.01 KiB` SRAM (`4.2×` less SRAM than `wasmetal_core`), Gowin GW5A **`60,445` LUT4+ALU (`43.72%`, still smaller than `wasmetal`'s `72,385`), `15` BSRAM (`4.41%`, `6.5×` less than `wasmetal`'s `98`), `0` DSP** — delivering **`32.1×` higher real-time CoreMark on Nangate45 (`1,854.3` vs `57.8 CM`)** and **`43.0×` on 130nm IHP SG13G2 (`464.0` vs `10.8 CM`)**!

---

## 2. Measurement Honesty & Methodology Boundaries (`docs/validation-plan.md` §10.3)

Every metric in this report and in [`wave16b_wasm_eval_data.json`](wave16b_wasm_eval_data.json) is explicitly labeled by its exact verification domain:

| Evidence Tier | Exact Systems & Scope | What Is Measured vs Modeled |
| :--- | :--- | :--- |
| **Live Full-Core Cycle-Accurate RTL** | Native RVA23 C (`W4_STD`), Compiled `-O3` RVA23 SW Wasm Interpreter (`w4_chimera_mpu_axi4_top`), External `Millillion/wasmetal` (`Vwasmetal_core`, 0-wait SRAM), `w4_chimera_v2_complex_top` (`412` cyc E2E) | 100% cycle-accurate full-processor Verilator RTL execution against Spike & Node.js V8 golden checksums. |
| **Live Frontend RTL + Calibrated OoO Backend** | `Vmosaic_chimera_v25_fe` (`W4-Chimera-v2.5-MPU` 256/512-UOC, `W2-Pod-v2.5` 128-UOC) & `Vmosaic_chimera_v2_fe` (`64/128/256/512-DuC`) | 100% live Verilator `-Wall` frontend RTL (`mosaic_chimera_v25_fe` / `mosaic_chimera_uop_cache` / `mosaic_chimera_v2_fe`) driving calibrated `W4_STD` (`4 ALU / 2 MD / 2 LD / 1 ST`, 2c load / 3c mul / 12c div, `6×1024` TAGE with honest 6-cycle mispredict flushes, honest L0 call-frame spills when depth > `FRAME_WIN`, live 66-bit bounds check on every hit). |
| **Same-Flow Buffered Synthesis & OpenROAD STA** | All 8 RTL designs (`mosaic_chimera_v25_fe{,_512}`, `mosaic_chimera_uop_cache`, `mosaic_chimera_v2_fe{,_mcu}`, `mosaic_chimera_pod_fe_w2`, `wasmetal_core`, `the_web`) | Identical Yosys 0.69 `read_slang` + symmetric 1R1W `$mem_v2` SRAM macro cut + identical ABC `buffer -N 16 -c; topo; upsize -c; dnsize -c` + OpenROAD `report_checks` across Nangate45, IHP SG13G2, IHP SG13CMOS5L, and Gowin GW5A-138K (`0` undriven nets). |
| **Published Peer-Reviewed Literature** | `WPU` (ASP-DAC 2026), `Wasm-Accel` (MDPI 2024), `WASM-Subset Stack CPU` (arXiv 2025) | Cited strictly from published papers with original FPGA platforms and benchmarks explicitly distinguished from same-flow measurements. |

---

## 3. Same-Binary Standard W3C CoreMark 1.0 & Dhrystone 2.2 Results

All Wasm engines execute the **exact byte-identical frozen binaries** (`coremark_w3c.wasm` & `dhrystone_w3c.wasm`) compiled from unmodified EEMBC CoreMark 1.0 and Dhrystone 2.2 C vendor sources (`Apple clang 21.0.0 --target=wasm32 -mcpu=mvp -O2`). Every single passing engine matches Spike & Node.js V8 bit-for-bit (`0xe9f5e7141fd78e3a` / `0x6b705f33111484ff`, `errors = 0`).

| Execution Engine | Measurement Tier | CoreMark/MHz (Warm / Cold) | CoreMark Cycles | Cyc / Wasm-Op | Native Ops / Wasm | vs `wasmetal` | vs SW Interp | Dhrystone DMIPS/MHz | Dhrystone Cycles | vs `wasmetal` |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Native RVA23 C (`W4_STD`)** | Live Full-Core RTL | **`9.1613`** (`8.1551` AXI4) | `109,155` | — | `307,435` insns | `15.84×` | `100.3×` | **`3.3925`** | `33,554` | `18.58×` |
| **Chimera v2.5 `W4-MPU` (`512-UOC 4W`)** | Live `v25_fe` RTL + W4 OoO | **`6.4530`** / `6.2786` | `154,967` | **`0.198`** | **`0.423`** (`330,195`) | **`11.15×`** | **`70.6×`** | **`2.1737`** | `52,367` | **`11.90×`** |
| **Chimera v2.5 `W4-MPU` (`256-UOC 4W`)** | Live `v25_fe` RTL + W4 OoO | **`6.1999`** / `6.0673` | `161,294` | **`0.207`** | **`0.423`** (`330,195`) | **`10.72×`** | **`67.9×`** | **`2.1732`** | `52,378` | **`11.90×`** |
| **Chimera v2.5 `W2-Pod` (`128-UOC 4W`)** | Live `v25_fe` RTL + W2 OoO | **`5.3395`** / `5.2444` | `187,285` | **`0.240`** | **`0.423`** (`330,195`) | **`9.23×`** | **`58.4×`** | **`1.2377`** | `91,970` | **`6.78×`** |
| Chimera v2.0 `W4-MPU` (`512-DuC`) | Live `v2_fe` RTL + W4 OoO | `1.3145` / `1.2981` | `760,769` | `0.974` | `0.540` (`421,827`) | `2.27×` | `14.39×` | `0.3192` | `356,598` | `1.75×` |
| Chimera v2.0 `W4-MPU` (`256-DuC`) | Live `v2_fe` RTL + W4 OoO | `1.1435` / `1.1292` | `874,485` | `1.120` | `0.540` (`421,827`) | `1.98×` | `12.52×` | `0.2007` | `567,196` | `1.10×` |
| Chimera v2.0 `W2-Pod` (`128-DuC`) | Live `v2_fe` RTL + W2 OoO | `0.8159` / `0.8087` | `1,225,650` | `1.569` | `0.540` (`421,827`) | `1.41×` | `8.93×` | `0.1583` | `718,939` | `0.87×` |
| Chimera v2.0 `W2-Pod` (`64-DuC`) | Live `v2_fe` RTL + W2 OoO | `0.4963` / `0.4936` | `2,014,912` | `2.580` | `0.540` (`421,827`) | `0.86×` | `5.43×` | `0.1440` | `790,516` | `0.79×` |
| **`Millillion/wasmetal` (MIT, 0-wait)** | Live External Full RTL | **`0.5785`** | `1,728,639` | `2.213` | `1.000` (`781,060`) | `1.00×` | `6.33×` | **`0.1826`** | `623,400` | `1.00×` |
| **Compiled `-O3` RV64 SW Interp (`W4_STD`)** | Live Full-Core AXI4 RTL | **`0.0914`** | `10,945,263` | `14.013` | `33.83` (`26.42M`) | `0.16×` | `1.00×` | **`0.0296`** | `3,840,784` | `0.16×` |
| *Node.js v26.13.1 V8 JIT (Host Ref)* | *Host JIT Reference* | *45.03 µs warm* | — | — | *bit-exact* | — | — | *12.41 µs warm* | — | — |

---

## 4. Chimera v2.5 Architecture & QEMU / KVM / Docker Hardware Synergy (Strictly `R01`)

Chimera v2.5 ([`mosaic_chimera_v25_fe.sv`](../../rtl/core/mosaic_chimera_v25_fe.sv) + [`mosaic_chimera_uop_cache.sv`](../../rtl/core/mosaic_chimera_uop_cache.sv) + upgraded [`mosaic_chimera_emitter.sv`](../../rtl/core/mosaic_chimera_emitter.sv) + [`mosaic_chimera_cbc.sv`](../../rtl/core/mosaic_chimera_cbc.sv)) introduces five strictly `R01`-compliant (zero hardcoded external ISA opcodes) & `I09`-compliant (zero PRF/ROB/SpecEpoch cached) architectural upgrades:

1. **`Peek-15 -> Emit-4` Post-Fold Native Superblock Micro-Op Cache (`mosaic_chimera_uop_cache.sv`):**
   - Stores already-folded `<=4`-uop native RVA23 superblocks spanning up to `15` guest instructions (`127` bytes) across physically realizable **4-way 1R1W per-way tag SRAM banks** (`17.4 kGE`, `12.3 KiB` SRAM at 256 entries; `238.6 MHz` 130nm / `775.9 MHz` 45nm standalone STA).
   - **Alignment-Agnostic Bijective 8-Gate XOR Set Hash (`pc[SET_W-1:0] ^ pc[SET_W+1:2]`):** Mathematically bijective given `tag = pc[31:SET_W]` (`0` extra tag bits!), ensuring **100% SRAM set utilization** across 1B-aligned (Wasm/variable-length), 2B-aligned (compressed), and 4B-aligned (fixed-32b) guest ISAs (verified `256/256` zero-eviction fill in `tb_chimera_v25_features`).
2. **Hardware Compare+Branch Macro-Op Fusion (`p_cmp_br_fuse_c`) & Extended Immediate Folding (`mosaic_chimera_emitter.sv`):**
   - Fuses pack-tagged reg-reg flag producers (`wr_aux6=1`) with adjacent conditional branches (`rd_aux6=1`) into **1 native RVA23 branch µop** while preserving branch target immediates and `I04–I06` `AtomicMacro` framing in both Stack-RAT and Register-Direct modes (`35,379` fusions on CoreMark, `5,401` on Dhrystone).
3. **Hardware 8-Window Call-Frame Stack (`FRAME_WIN=8`, `CALL_DEPTH=32`):**
   - Eliminates software call/return trampolines with 1-cycle window push/pop up to depth 8, honestly asserting mutually exclusive `frame_spill_req_o` / `frame_fill_req_o` for real Tile-L0 spill/fill whenever nesting exceeds `FRAME_WIN`, and clearing on context switch (zero cross-VMID/ASID return-PC leakage).
4. **KVM Hypervisor, QEMU-TCG DBT & Docker/OCI Hardware Hardening (71/71 Verified in [`sim/tb/tb_chimera_v25_features.cpp`](../../sim/tb/tb_chimera_v25_features.cpp)):**
   - **KVM Hypervisors:** Full `{VMID, ASID, pack_hash, decode_epoch, code_gen, VA[63:32]}` context tagging + `I10` live `fetch_exec_perm_ok_i` enforcement + `I11` `PACK_QUIESCING` / `flush` / `rollback` gating + `R16` epoch-committed `stack_rat_en_o` stability.
   - **QEMU-TCG DBT & SMC:** 1-cycle flash-invalidation on `coh_inv_valid_i` & `fence_i_i` (covering intra-superblock and 4KB physical-page self-modifying code and blocking same-cycle hit/refill races) + dynamic hardware **`Ztso` (`CSR 0x7C1`)** propagation on warm Uop-Cache hits (eliminating software memory-ordering fences for strongly-ordered guest memory models).
   - **Docker / OCI Wasm & eBPF Sandboxes:** Live **fail-closed 66-bit wrap-safe Linear-Memory Bounds Guard (`I08`)** re-evaluated on every warm Uop-Cache hit against live `{linmem_guard_en, linmem_en, linmem_base, linmem_limit}` — dynamically shrinking a sandbox limit traps immediately with `FAULT=24`, suppresses `uoc_hit_o` and `emit_valid_o`, and reports exact offending `trap_tval_o` without requiring a Uop-Cache flush.
5. **130nm Timing & Synthesis Integrity Hardening:**
   - Split `tag_mem_q` into per-way 1R1W banks (`0` undriven nets vs 120 previously in pre-hardening audit), flipped `mosaic_chimera_cbc.sv` `read_ent_pg`/`read_set_bit` to MSB-first and decoupled `lk_set_c` FF-array reads from `refill_valid_i`, and applied uniform ABC `buffer -N 16 -c` fanout buffering across all 8 synthesized designs — lifting `mosaic_chimera_v25_fe_512` 130nm IHP SG13G2/SG13CMOS5L OpenROAD STA from `27.09 MHz` -> **`71.91 MHz` (`2.65×`)** and Nangate45 from `171.48 MHz` -> **`287.36 MHz` (`+67.6%`)**!

---

## 5. Same-PDK 4-Target Synthesis & Buffered OpenROAD STA Matrix (`32/32` Synth + `24/24` STA PASS)

All 8 designs synthesized under the **exact same** Yosys 0.69 `read_slang` + symmetric `$mem_v2` 1R1W SRAM cut + ABC `buffer -N 16 -c; topo; upsize -c; dnsize -c` + OpenROAD `report_checks` flow (and `synth_gowin -family gw5a -nowidelut` for Tang Mega 138K):

| Design (Top Module) | N45 Logic (kGE) | N45 STA Fmax (MHz) | IHP SG13G2 / 5L Logic (kGE) | IHP 130nm STA Fmax (MHz) | Ext. SRAM (KiB) | GW5A LUT4+ALU (% 138K) | GW5A BSRAM (% 340) | Same-Flow N45 Real-Time CM | Same-Flow 130nm Real-Time CM |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`mosaic_chimera_v25_fe_512`** (`512-UOC 4W`) | **`233.56`** | **`287.36`** | `375.74` | **`71.91`** | **`45.01`** | `60,445` (`43.72%`) | **`15`** (`4.41%`) | **`1,854.3`** (**`32.1×`**) | **`464.0`** (**`43.0×`**) |
| **`mosaic_chimera_v25_fe`** (`256-UOC 4W`) | **`228.17`** | **`284.62`** | `367.11` | **`61.10`** | **`33.01`** | `56,160` (`40.62%`) | **`15`** (`4.41%`) | **`1,764.6`** (**`30.5×`**) | **`378.8`** (**`35.1×`**) |
| **`mosaic_chimera_uop_cache`** (Standalone) | **`17.44`** | **`775.86`** | **`17.38`** | **`238.62`** | `12.33` | `8,718` (`6.31%`) | `0` (`0.00%`) | Submodule | Submodule |
| `mosaic_chimera_v2_fe` (`v2.0 256-DuC`) | `227.88` | `295.24` | `366.81` | `50.17` | `25.54` | `51,612` (`37.34%`) | `15` (`4.41%`) | `337.6` (`5.8×`) | `57.4` (`5.3×`) |
| `mosaic_chimera_v2_fe_mcu` (`2W 64-DuC`) | `137.46` | `325.30` | `221.46` | `87.60` | `13.07` | `27,858` (`20.15%`) | `11` (`3.24%`) | `161.4` (`2.8×`) | `43.5` (`4.0×`) |
| `mosaic_chimera_pod_fe_w2` (`1+1 Split/Fuse`) | `324.26` | `303.13` | `533.73` | `27.46` | `25.48` | `62,392` (`45.13%`) | `20` (`5.88%`) | `247.3` (`4.3×`) | `22.4` (`2.1×`) |
| **`wasmetal_core`** (`Millillion/wasmetal`, MIT) | `241.07` | `99.91` | `390.44` | `18.68` | **`188.31`** | `72,385` (`52.36%`) | **`98`** (`28.82%`) | `57.8` (`1.0×` ref) | `10.8` (`1.0×` ref) |
| `the_web` (`DavidVentura/the-web`, 12-op FSM) | `5.90` | `803.41` | `6.17` | `260.54` | `8.81` | `1,132` (`0.82%`) | `2` (`0.59%`) | N/A (12 ops) | N/A (12 ops) |

*(Note: All 8 designs use `0` DSPs on Gowin GW5A. IHP SG13G2 and IHP SG13CMOS5L yield identical cell counts/area/STA because both share the identical `1.20V 25C` standard-cell library; SG13CMOS5L reduces mask count from 7M BiCMOS to 5M pure CMOS.)*

---

## 6. Broad Hardware WebAssembly Literature Comparison

| System / Work | Venue / License | Architecture Type | ISA Coverage | Footprint & Clock (Same-Flow or Published) | Standard Benchmarks |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **MosaicRV Chimera v2.5 (`W4-MPU`)** | **Wave 16B (2026), Apache-2.0** | **Inline R01 4W Programmable FE + Post-Fold UOC + 8-Win Stack** | **210 Wasm ops (`61/61` CM+DH MVP) + R01 multi-ISA + QEMU/KVM/Docker** | **`228–234 kGE` N45 (`285–287 MHz`), `33–45 KiB` SRAM; GW5A `56–60K` LUT, `15` BSRAM** | **`6.20–6.45 CM/MHz` (`70%` Native), `2.17 DMIPS/MHz` (Live RTL)** |
| **MosaicRV Chimera v2.0 / W2-Pod** | Wave 16B (2026), Apache-2.0 | Inline R01 4W / 1+1 Split-Fuse FE | 210 Wasm ops (swappable RV<->Wasm) | `137–324 kGE` N45, `13–26 KiB` SRAM; GW5A `11–20` BSRAM | `0.50–1.31 CM/MHz` (v2.0) / `5.34 CM/MHz` (W2-Pod v2.5) |
| **`Millillion/wasmetal`** (SHA `f03043ae`) | GitHub (2026), MIT | Standalone 1W Wasm Core 3.0 CPU (FPU+SIMD128) | Wasm Core 3.0 (`255/259` spec suites) | Same-flow: `241 kGE` N45 (`99.9 MHz`), **`188.3 KiB` SRAM**; GW5A `72.4K` LUT, `98` BSRAM; ECP5 `3.24 MHz` | `0.5785 CM/MHz`, `0.1826 DMIPS/MHz` (Live RTL, 0-wait) |
| **WPU** (Kim et al., SeoulTech) | ASP-DAC 2026 (9A-3), Closed | 5-stage pipelined dedicated Wasm soft-core | 94 int/mem/ctrl ops (no FPU/SIMD) | Published: Zynq UltraScale+ `16.7–22.0K` LUT6, `2–8` BRAM, `100–200 MHz` | Published: PolyBench ~40% native C (no CoreMark/Dhrystone) |
| **Wasm-Accel** (Kim et al., SeoulTech) | MDPI Electronics (2024), Closed | SPI-coupled Wasm co-processor | Integer MVP subset | Published: Cyclone IV `6,246` LUT4, `50 MHz` | Published: up to 142× vs MCU SW interp on micro-kernels |
| **WASM-Subset Stack CPU** (Chakrabarti) | arXiv (Nov 2025) | Compact 32-bit stack CPU (SPI XIP) | 32-bit integer subset | Published: Gowin GW1NR-9 `~2K` LUT4, `27 MHz` | Published: PoC micro-kernels only |
| **`DavidVentura/the-web`** (SHA `040ea93c`) | GitHub (2024), MIT | Minimal 12-op Wasm FSM | 12 opcodes (misses `49/61` CM+DH ops) | Same-flow: `5.9 kGE` N45 (`803 MHz`), `8.8 KiB` SRAM; GW5A `1,132` LUT, `2` BSRAM | Cannot execute CoreMark or Dhrystone |
| **`piranna/wasmachine`** | GitHub, MIT | Partial Wasm CPU prototype | ~30 opcodes (no load/store/mul/div) | Audited: fails `read_slang` (12 elab errors, missing submodule) | Cannot execute CoreMark or Dhrystone |

---

## 7. Complete Verification Gate Ledger

| Gate / Suite | Command / Target | Result |
| :--- | :--- | :---: |
| **Verilator `-Wall` Lint** | `mosaic_chimera_v25_fe` (`UOC=512, WAYS=4, FRAME_WIN=8`) + `mosaic_chimera_uop_cache` | **PASS** (`0` warnings) |
| **Chimera v2.5 QEMU/KVM/Docker Feature TB** | `sim/tb/tb_chimera_v25_features.cpp` (`T1–T7`: 0c bypass, VMID/ASID, I10 exec_perm, I13/I15 SMC/FENCE.I, fail-closed I08 + exact `trap_tval_o`, `>4GB` VA, `store_auth`, `Ztso`, `256/256` 4B-aligned XOR hash, 8-Win stack) | **PASS** (`71/71` checks, `errors=0`) |
| **Chimera v2.5 Standard W3C Benchmarks** | `sim/tb/tb_chimera_v25_std_benchmarks.cpp` (`W4-512`, `W4-256`, `W2-Pod-128`) | **PASS** (`errors=0`, 100% bit-exact vs Spike & V8) |
| **Chimera v2.0 & Pod Regressions** | `tb_chimera_v2_wasm_bench` (5/5 + 8/8 spec), `tb_chimera_v2_os_packs` (`214/214`), `tb_chimera_v2_emitter`, `tb_chimera_pod_fe` (W2 Split/Fuse), `sim-chimera-complex` (`412` cyc, `hash=0xf12bb9db`) | **PASS** (100% zero regressions) |
| **SymbiYosys Formal Proofs (12/12)** | `sby -f formal/chimera_v2_fe_wasm.sby && sby -f formal/chimera_pod_isolation.sby && sby -f formal/chimera_v2_wasm_sandbox.sby` (`bmc`, `prove` k-induction, `cover`, active negative-control mutants) | **PASS** (`12/12`, exit `0`) |
| **4-PDK Fair Buffered Synthesis & OpenROAD STA** | `python3 tools/chimera/synth_wasm_hw_compare.py` (8 designs × 4 PDKs + 24 OpenROAD STA) | **PASS** (`32/32` synth, `24/24` STA, `0` undriven nets) |
| **Repository Policy & Record Gates** | `make check-docs && make check-records` + `repro_wasm_hw_eval.py` | **PASS** (`0` `docs/` edits, strict `R01`, zero commercial brand names) |
