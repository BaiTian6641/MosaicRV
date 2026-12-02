# Wave 16D — Chimera v2.5 & 128-bit VPU Zero-Bloat Vector, 3-Source, Atomic & Macro-Framing Hardening

**Date:** 2026-12-02  
**Scope:** Strictly `R01`/`I09`-compliant generic hardware hardening of MosaicRV's Chimera v2.5 frontend (`mosaic_chimera_uop_cache.sv`, `mosaic_chimera_v25_fe.sv`, `mosaic_chimera_emitter.sv`) and 128-bit pipelined VPU (`mosaic_vpu_pipe128.sv`) for multi-ISA scalar, floating-point, 128b/256b vector, and multi-thread atomic workloads — enforced under a strict **anti-bloat silicon budget**.

---

## 1. Motivation & Anti-Bloat Engineering Discipline

Cross-checking broad scalar, floating-point, 128-bit/256-bit SIMD/vector, atomic, and bit-manipulation instruction spectra against Chimera v2.5 (`mosaic_chimera_v25_fe.sv` + `mosaic_chimera_uop_cache.sv` + `mosaic_chimera_emitter.sv`) and `mosaic_vpu_pipe128.sv` exposed **three silent warm-path semantic drops** on Uop-Cache hits, **two zero-SRAM-bit emitter opportunities**, and **two ultra-lean VPU vector primitives**.

Every candidate change was gated against strict **anti-bloat discipline**:

| Candidate | Decision | Architectural Rationale & Silicon Cost |
| :--- | :---: | :--- |
| **UOC `rs3[5:0]` + `{is_amo, amo_aq, amo_rl, store_auth}` + `{mcont_prev, mcont_next}` (`UOP_W`: `75b -> 87b`)** | **ACCEPTED** | Fixes silent semantic loss on warm Uop-Cache hits for all 3-source ops (Wasm `v128.bitselect`/`i8x16.shuffle`, FMA, conditional select, CAS), atomic RMW ordering, 128b/256b `UOP_VEC` stores, and `I04–I06` multi-µop AtomicMacro framing (e.g. 256b ops cracked into `2×128b` even/odd vector pairs). Cost: **`+0.14 kGE`** (130nm), **`+1.50 KiB`** SRAM (`256-UOC`), **`0` timing hit** (Fmax improved). |
| **Emitter `MSZ_32B` (`3'd5`, 32B) + `w_v[31:28]` decoupled `aux[2:0]` + Zero-Imm `CMP #0 + Bcc` fusion** | **ACCEPTED** | Reuses 4 already-unused bits `w_v[31:28]` of the 64-bit template SRAM (**`0` extra SRAM bits**!) to carry decoupled `Zba`-backed scaled-index `{idx_en, scale[1:0]}` or vector SEW/FP metadata alongside `msz[2:0]` (now up to 32B for paired/wide-vector sandbox bounds checks), and fuses zero-immediate compare+branch (`CMP reg, #0 + Bcc`) into 1 native branch against `x0`. |
| **VPU `VOP_BITMASK` (`6'd54`)** | **ACCEPTED** | ~40 gates (`< 0.05 kGE`, `II = 1.00`, `0` timing hit) inside existing `ln_logic_c`; extracts lane MSBs across `SEW = 8/16/32/64` into both `rsp_data_o[15:0]` and `rsp_mask_o[15:0]`, replacing 8–12 µops in Wasm `*.bitmask` and SIMD byte-scan loops. |
| **VPU `VOP_DOT_I8{S,U,SU}` (`6'd55..57`)** | **ACCEPTED** | **Zero new multipliers, zero new adders, zero new halfword mux inputs**: reuses the existing `4×25×25` Radix-4 Booth array (4 beats of 4× `8×8` accumulating into `ln_mul_acc_q` + EX3 `exec_seg_mac128` 32b `vd_old` add), replacing 7-µop widen+mul+add chains with 1 µop. |
| Duplicate 256-bit VPU datapath | **REJECTED** | Avoids `+180 kGE` area bloat; 256-bit vector ops crack cleanly into `2×128b` `I04–I06` AtomicMacros on even/odd RVV register pairs `(v[2r], v[2r+1])` inside one 4-wide UOC superblock (`4 × 128b = 2 × 256b/cyc` frontend issue rate). |
| Dedicated horizontal reduction tree / SAD unit / hardcoded external ISA decoders | **REJECTED** | Violates anti-bloat and/or `R01` ISA-agnostic rules; epilogue reductions execute in 2–3 µops via existing `VOP_SHUFFLE` + `VOP_ADD`, and all guest decoding remains 100% pack-driven. |

---

## 2. Exact RTL & Formal Changes

1. **[`rtl/core/mosaic_chimera_uop_cache.sv`](../../rtl/core/mosaic_chimera_uop_cache.sv)** (`UOP_W: 75 -> 87` bits/lane, strictly `I09`-clean — zero PRF/ROB/SpecEpoch tags):
   - Stores `{mcont_next, mcont_prev, store_auth, amo_rl, amo_aq, is_amo, rs3[5:0]}` alongside existing symbolic µop fields (`+12` bits/lane).
   - Enforces strict **`I05`** mid-macro store suppression on warm hits: `lk_uop_store_auth_o[k] = lk_uop_valid_o[k] && (u_v[84] || ((cls == 3'd4) && !u_v[86]))`, preserving backward compatibility for legacy zero-default callers while authorizing both `UOP_VEC` 128b/256b stores and atomic RMW stores.
   - Extends live fail-closed 66-bit wrap-safe Linear-Memory Bounds Guard (`I08`) to **`MSZ_32B` (`3'd5` -> `6'd32` bytes)**, trapping `(msz_v >= 3'd6)` or `(imm32 + acc_bytes > linmem_limit_i)` with `FAULT_LINMEM_OOB (24)` without requiring a UOC flush.
2. **[`rtl/core/mosaic_chimera_v25_fe.sv`](../../rtl/core/mosaic_chimera_v25_fe.sv)**:
   - Exposes optional zero-defaulted `uoc_rf_uop_{rs3,is_amo,amo_aq,amo_rl,store_auth,macro_cont_prev,macro_cont_next}_i` refill inputs and wires all 7 warm Uop-Cache outputs directly into the `use_uc_c` fast-path output mux (eliminating the previous hardwired `'0` / `uc_uop_valid_w` overrides).
3. **[`rtl/core/mosaic_chimera_emitter.sv`](../../rtl/core/mosaic_chimera_emitter.sv)**:
   - Adds `MSZ_32B = 3'd5` (`mem_access_bytes = 6'd32`).
   - Decouples `l_aux_c[2:0]` from `l_msz_c[2:0]` using previously unused template bits `w_v[31:28]` (`p_aux_ext_en_c = w_v[31]`, `p_aux_ext_c = w_v[30:28]`), 100% bit-exact when `w_v[31] == 0`.
   - Extends `p_cmp_br_fuse_c` with FF-parallel zero-immediate detection (`p_zero_imm_w[b]`), fusing `CMP/TEST rs1, #0` (`wr_aux6=1, use_imm=1, imm==0`) + adjacent `TPL_BRANCH` (`rd_aux6=1`) into 1 native conditional branch against `x0` (`rs2 = 6'd0`).
4. **[`rtl/core/mosaic_vpu_pipe128.sv`](../../rtl/core/mosaic_vpu_pipe128.sv)**:
   - Adds `VOP_BITMASK` (`6'd54`) inside `ln_logic_c` (`II = 1.00`, bypasses partial-`vl` tail corruption via 3-FF `ex{0,1,2}_is_bitmask_q`, populates both `rsp_data_o[15:0]` and `rsp_mask_o[15:0]` with `rsp_is_mask_o = 1`).
   - Adds `VOP_DOT_I8S` (`6'd55`), `VOP_DOT_I8U` (`6'd56`), and `VOP_DOT_I8SU` (`6'd57`), reusing the existing `4×25×25` Booth multiplier array (4 beats), reusing `mk_x0_sa_q[0]` / `mk_x0_sb_q[0]` when `s8==1` for odd-byte selection (**`0` extra control FFs**), and forcing 32-bit segmented EX3 MAC links (`ex2_lnk_v = 3'b011`) for exact `vd[k] + Σ a[4k+j]*b[4k+j]`.
5. **Formal Reference Oracles Updated for `MSZ_32B`:**
   - [`formal/chimera_v2_wasm_sandbox_harness.sv`](../../formal/chimera_v2_wasm_sandbox_harness.sv), [`formal/chimera_v2_fe_wasm_harness.sv`](../../formal/chimera_v2_fe_wasm_harness.sv), and [`formal/chimera_pod_isolation_harness.sv`](../../formal/chimera_pod_isolation_harness.sv) updated with `3'd5: 6'd32` so unbounded k-induction proves 66-bit wrap-safe bounds safety across all 6 access sizes (`1B..32B`).

---

## 3. Anti-Bloat Silicon Verification (Exact Same Wave 16B Flow: Yosys 0.69 `read_slang` + ABC + OpenROAD STA)

| Design (Top Module) | Nangate45 Logic (kGE) | N45 Delta vs Wave 16B | N45 TT Fmax (MHz) | IHP SG13G2 Logic (kGE) | Ext. SRAM (KiB) | IHP SG13G2 `TT 25°C` (`repair_timing`) | IHP SG13G2 `SS 125°C` (`repair_timing`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`mosaic_chimera_uop_cache`** (`256-UOC 4W`, `UOP_W=87b`) | **`17.18`** | **`-0.26 kGE` (`-1.5%`)** | **`781.80`** (`+5.9`) | **`17.52`** (`+0.14`) | `13.83` (`+1.50`) | **`247.35 MHz`** (`4.04 ns`) | **`156.35 MHz`** (`6.40 ns`) |
| **`mosaic_chimera_v25_fe`** (`256-UOC 4W`) | **`229.03`** | **`+0.86 kGE` (`+0.4%`)** | `276.55` | `369.66` (`+2.55`) | `34.51` (`+1.50`) | **`92.54 MHz`** (`+3.4 vs 89.1`) | **`57.56 MHz`** (`17.37 ns`) |
| **`mosaic_chimera_v25_fe_512`** (`512-UOC 4W`) | **`232.87`** | **`-0.69 kGE` (`-0.3%`)** | **`290.00`** (`+2.6`) | `380.61` (`+4.87`) | `48.01` (`+3.00`) | **`94.92 MHz`** (`+1.0 vs 93.9`) | **`58.97 MHz`** (`16.96 ns`) |
| **`mosaic_vpu_pipe128`** (`L1M1`, +`BITMASK` +`DOT_I8*`) | **`102.27`** (`4,538` FFs) | **Zero Bloat** | **`472.68`** | **`180.55`** (`-3.55 vs 16C`) | **`0.87`** (`+0.00`!) | **`202.96 MHz`** (`+21.5 vs 181.5`) | **`132.24 MHz`** (`+14.4 vs 117.8`) |

**Anti-Bloat Gate Verdict:** **PASS** — every single module maintains sub-1% (or negative) standard-cell logic delta and **higher** post-`repair_timing` IHP 130nm SG13G2 Fmax across both `TT 1.20V 25°C` and `SS 1.08V 125°C` corners.

---

## 4. End-to-End Verification Gate Ledger

| Gate / Suite | Scope | Result |
| :--- | :--- | :---: |
| **Verilator `-Wall` Lint** | `mosaic_chimera_v25_fe`, `mosaic_chimera_uop_cache`, `mosaic_chimera_emitter`, `mosaic_vpu_pipe128` | **PASS** (`0` warnings) |
| **`tb_chimera_v25_features`** | `T1–T11` (incl. `T8` warm `rs3`, `T9` `is_amo`/`aq`/`rl` + 32B `UOP_VEC` `store_auth` + `MSZ_32B` live `I08`, `T10` `I04–I06` 2×128b AtomicMacro + `I05` store gate, `T11` `w_v[31:28]` decoupled `msz`/`aux` + zero-imm `CMP #0 + Bcc` fusion + non-zero negative control) | **PASS** (**`88/88` checks**, `errors=0`, `256/256` XOR hash) |
| **`tb_chimera_v25_std_benchmarks`** | Frozen standard W3C CoreMark (`0xe9f5e7141fd78e3a`) & Dhrystone (`0x6b705f33111484ff`) on live `Vmosaic_chimera_v25_fe` | **PASS** (`errors=0`, `6.4530 CM/MHz`, `2.1737 DMIPS/MHz`, `0.423` µops/Wasm) |
| **`tb_vpu_pipe128` Matrix** | `L1M1` (`391/391`), `L2M1` (`393/393`), `L1M0` (`382/382`) incl. `VOP_BITMASK` (4 SEWs × Wasm/RVV partial-`vl`) & `VOP_DOT_I8{S,U,SU}` (`-128/127/255/0` corners × `vsew=0,2`) | **PASS** (`1,166/1,166`, `errors=0`, `II=1.00` Int32/FP32/BF16) |
| **Chimera v2 / Pod / `W4_STD` Regressions** | `tb_chimera_v2_emitter` (`0.3155`), `tb_chimera_v2_os_packs` (`214/214`), `tb_chimera_v2_wasm_bench` (`5/5` + `8/8`), `tb_chimera_pod_fe` (`5/5`, `1.72×`), `W4_STD` `lint` + `sim-chimera-complex` (`412c, hash=0xf12bb9db`) | **PASS** (`0` regressions) |
| **SymbiYosys Formal Proofs (`12/12`)** | `chimera_v2_wasm_sandbox.sby` (`4/4`), `chimera_v2_fe_wasm.sby` (`4/4`), `chimera_pod_isolation.sby` (`4/4`) — `bmc`, unbounded `k-induction`, `cover`, and active negative-control mutants KILLED | **PASS** (`12/12`, `MSZ_32B` proved) |
| **Nangate45 & IHP 130nm SG13G2 STA** | Same-flow Yosys 0.69 `read_slang` + OpenROAD `repair_timing` (`TT 25°C` & `SS 125°C`) on all 4 modules | **PASS** (zero area bloat, zero Fmax regression) |
| **Repository Policy Gates** | `make check-docs && make check-records` + `docs/` untouched + strict `R01` / zero commercial brand names | **PASS** |
