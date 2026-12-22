# Wave 27 Phase 27.4A Unified Frozen-RTL Signoff Report (`002ec0db`)

- **Date:** `2026-12-13`
- **Owner:** `w27-signoff-neon` | **Branch:** `w27-phase274-signoff`
- **Frozen Unified RTL Commit:** `002ec0dbf05b8b9fc042e4b4b51c6f7912462078` (`002ec0db`)
- **RTL Freeze Discipline:** **Zero RTL modifications (`0` files under `rtl/` touched)**; every gate, RVA23 receipt, control record, and regression below was freshly executed on unified `002ec0db`.
- **Refreshed Design Identities (`002ec0db`):**
  - `p1` `design_build_id`: `bdf503ca325d2fbd4c21b9dbf291feb43721d8f2f9b59fcf12ad797dd9864537`
  - `p3` `design_build_id`: `833b612e7dc56c099d9ff1b2420e5f5a1c6141de5e9af4acc5e6a57119cbfd2a`
  - `W4_STD_PROD` `ELAB_CFG_HASH`: `0x5bb15599ff778996` (`W4_STD`: `0xb2113c9f3f0dc8f0`, `W2_CHIMERA_MCU`: `0x25e0f0f38406598b`)
  - AWS F2 Profiles (`GIT_SHA=0x002EC0DB`): `W4_F2_BRINGUP=0x973884ab40498894` | `W4_POD_F2=0xe66267ed02327886` | `W8_POD_F2=0xcff5c5a5a727ea35`
- **Overall Verdict:** **`PASS_ALL_25_PHASE_27_4A_GATES` (Zero waivers, zero functional regressions, zero faked hashes)**
- **Companion Artifacts:**
  - Scorecards: `results/reports/w27_closure/w27_signoff_scorecards.md` and `w27_signoff_scorecards.json`
  - Signoff Ledger JSON: `results/reports/w27_closure/w27_phase274a_signoff_report.json`
  - External Reference Harness: `scripts/run_w27_external_ref_bench.py` (`--self-test` 10/10 PASS)

---

## 1. Complete Phase 27.4A Gate Ledger (Unified Frozen RTL `002ec0db`)

| Gate ID | Verification Gate | Verdict | Exit | Key Observed Pass Counts, Hashes & Metrics |
| :---: | :--- | :---: | :---: | :--- |
| `G01` | **RVA23S64 Acceptance (Positive)** | **PASS** | `0` | 60/60 RELEASE_CLAIM_ACCEPTED (0 missing, 0 integrity/advertisement defects, 23 deferred), bound to p3 design_build_id=833b612e7dc56c099d9ff1b2420e5f5a1c6141de5e9af4acc5e6a57119cbfd2a and p1 design_build_id=bdf503ca325d2fbd4c21b9dbf291feb43721d8f2f9b59fcf12ad797dd9864537 (9/9 unit cases + 60/60 clause refs + M25 + M53 5/5 controls refreshed) |
| `G02` | **RVA23S64 Acceptance (Negative)** | **PASS** | `0` | 39/39 negative controls caught |
| `G03` | **ELAB_CFG_HASH Completeness** | **PASS** | `0` | 7/7 PASS; W4_STD_PROD kHwCfgHash64 == 0x5bb15599ff778996, geom_sku_match_o == 1, SYNC_PRED_SRAM=1, ENABLE_TILE_L0=1, BTB=128, RAS=16 |
| `G04` | **Core Fullstack Security/MMU/Crypto/CFI/MMIO** | **PASS** | `0` | 95/95 PASS (0 FAIL) on default W27_CORE_WCB_EN=0 |
| `G05` | **Unified AXI4 Bridge + Core** | **PASS** | `0` | 7/7 PASS; SKU=W4_STD hw_hash=0xb2113c9f3f0dc8f0 cfg_hash=0xd25c18226498cb01; AXI4_excl_okay_exokay_err cycles=898 exok=1 ok_fail=1 slverr=1 decerr=1 traps=2 proto_err=0 |
| `G06` | **Cluster NC/IO + Clamp-Flight (4:4 and 4:2)** | **PASS_ON_HEAD_WITH_HISTORICAL_BEFORE_NOTE** | `0` | Unified 002ec0db after 4:4 and 4:2: 16/16 live suites rc=0, C1-C8 550/550 (275/275 each), C8 96/96 (48/48 each), clamp-flight 12/12 (open=[]), clamp-local 36/36, clamp-dirty 4/4, T9 18/18, T4-T11 66/66, nc-lanes 120/120 (ar_bad=0 aw_bad=0 proto=0), nc-misaligned in=0, pre_build_hash_verified=True. Note: Wave 26 script's historical 'before' leg fails Verilator elaboration because HISTORICAL substitutes Wave 26 mosaic_core.sv beneath Wave 27 mosaic_fused_dualcore.sv (Track 27.1B added backward-compatible ports). |
| `G07` | **W8 Pod Recovery & Tri-Mode Replay** | **PASS** | `0` | 4/4 PASS: hole fused (interior=1, 00780001, tohost=1/0, count=0/0), hole dual (RING hart=0/1 recoveries=1, tohost=1/1), dhry fused (timed=49,187c, inst=109,820, recoveries=372), cm fused (timed=144,337c, inst=307,435, recoveries=2,189) |
| `G08` | **W4/W8 Pod Dirty-Origin & Transitions** | **PASS** | `0` | 48/48 origin cases (w4, w8, w8-cl), 384/384 target writes, 0 drops, 24/24 DMA controls, 18/18 tri-mode transitions, 195/195 dirty-line checks |
| `G09` | **MCU Family Regression (W2_CHIMERA_MCU)** | **PASS** | `0` | 13/13 PASS (0 failed) on W2_CHIMERA_MCU (DEC_W=2, VLEN=128 mandatory, Chimera-Nano EMIT_W=2 UOC32, RVFI x1=1 2x + x2=2 2x) |
| `G10` | **Chimera Omni 14-Target Real Workloads** | **PASS** | `0` | 107/107 PASS (0 errors) on W4_STD_PROD default UOC_WAY4_HI_XOR_EN=0 (incl. T01 omni_rva23.elf Spike-exact + T02..T14 + ILP4 + DuC ablation) |
| `G11` | **AWS EC2 F2 4-Profile Co-Sim + Strict sim-neg** | **PASS** | `0` | 4/4 profiles PASS (GIT_SHA=0x002EC0DB, AXI_VIOL=0) + test-hdk PASS + 16/16 negative OCL identity controls KILLED (W4_STD_PROD=0x5bb15599ff778996, W4_F2_BRINGUP=0x973884ab40498894, W4_POD_F2=0xe66267ed02327886, W8_POD_F2=0xcff5c5a5a727ea35) |
| `G12` | **W27 Smoke: tb_w27_271a_w2_mcu** | **PASS** | `0` | 46/46 PASS (23/23 at DEC_W=2 + 23/23 at DEC_W=1 hold register) |
| `G13` | **W27 Smoke: tb_w27_271a_autofill** | **PASS** | `0` | 82/82 PASS (23 + 23 + 18 + 18, 0 failed) |
| `G14` | **W27 Smoke: tb_w27_271a_bridge** | **PASS** | `0` | 26/26 PASS (6 + 7 + 6 + 7, 0 failed) |
| `G15` | **W27 Smoke: tb_w27_271a_a64_longbr** | **PASS** | `0` | 24/24 PASS (0 failed; 16 MiB stride 0x16FFFFFE UOC ON/OFF, +/-128 MiB boundaries, BL fail-closed cause=2) |
| `G16` | **W27 Smoke: tb_w27_271b_ctrl_handshake** | **PASS** | `0` | 41/41 PASS (33/33 VM_ON with 0 contract violations / 1,685 cyc + 8/8 VM_OFF) |
| `G17` | **W27 Smoke: tb_w27_271b_pod_pack** | **PASS** | `0` | 62/62 PASS (W4_POD 31/31 PASS (0 violations / 1,507 cyc, Hot 63c vs Cold 220c = 3.49x, cvm_feed_starve_cyc=0); W8_POD 31/31 PASS (0 violations / 1,546 cyc, Hot 65c vs Cold 223c = 3.43x, cvm_feed_starve_cyc=327)) |
| `G18` | **W27 Smoke: tb_w27_271b_pmu_window** | **PASS** | `0` | 22/22 PASS; bit-exact Canon-5 cycles 132,756 / 46,411 / 15,068 / 23,320 / 268,129, 5/5 Spike golden match, exact slot conservation & orthogonal PMU invariants |
| `G19` | **W27 Smoke: tb_w27_272b_drain_wcb** | **PASS** | `0` | 21/21 PASS (0 FAIL; STLF, partial hazard, misaligned, AMO/LR-SC/fence.i/Zalasr, MMIO 4/4, PBMT NC 3/3 + IO 3/3, ext_snoop+snoop_all glitches=0, dynamic Ztso viol=0) |
| `G20` | **W27 Smoke: tb_w27_273b_hotpath_audit** | **PASS** | `0` | 49/49 PASS (0 failed; 100% cycle conservation across 29 full-lifecycle guest runs) |
| `G21` | **W27 Smoke: tb_w27_273b_uoc_stress** | **PASS** | `0` | 132/132 PASS (66/66 stock_xor0 + 66/66 way4_xor1; 0 failed across S1-S4 stride/ASLR/hotspot/SMC/ASID) |
| `G22` | **Static: Chimera R01 Zero-Hardcoded-ISA** | **PASS** | `0` | R01 == 0 across 14 Chimera RTL files |
| `G23` | **Static: Yosys read_slang -DSYNTHESIS (4 Tops)** | **PASS** | `0` | 4/4 PASS (0 $dlatch / $adlatch / $dlatchsr / $div / $mod / $divfloor / $modfloor; 17s / 40s / 62s / 68s) |
| `G24` | **Repo Integrity: Docs / Records / Isolation** | **PASS** | `0` | check-docs PASS (git_whitespace=PASS, 330 local links), check-records PASS (186 pkgs, 271 cases, 8/8 controls), check-isolation PASS (11/11) |
| `G25` | **External Reference Benchmark Harness Self-Test** | **PASS** | `0` | 10/10 PASS (5/5 RV64 ELF SHA-256 + Spike golden, Kunminghu V3 iso/wall separation, native C ilp4 hash parity 0x5e0602627085d77e, 4/4 negative --no-cross-isa-ipc and tamper controls caught) |

---

## 2. RVA23S64 `60/60` + `39/39` Re-Sign Summary (`002ec0db`)

Because Wave 27 legitimately updated `rtl/core/backend/mosaic_core.sv`, `mosaic_mshr.sv`, `mosaic_cache_bank.sv`, `mosaic_wcb.sv`, `mosaic_fused_dualcore.sv`, and `mosaic_chimera_*`, the live profile design build identities advanced from Wave 26 (`9db1df72`) to `p1=bdf503ca325d2fbd...` and `p3=833b612e7dc56c09...`. All underlying verification proofs were cleanly re-executed on `002ec0db`:

1. **Provenance-Bound Unit Cases (`9/9` PASS):** `p1: alu.boundaries` + `p3: core.discovery, decode.rv64im_reserved, hypervisor.csr_block, rva23.v085_mandatory_isa_diel, rva23.v086_cmo_mop_zicond_pma, rva23.v087_pointer_masking_vm, rvv.integer_mask_permute, vrf.mapping_aliases`.
2. **Independent Clause-Level Reference Oracle (`60/60` PASS):** Regenerated and `--verify` checked `results/reference/rva23_host_oracle_p3/{result.json,clauses/M01.json..M60.json}` bound verbatim to `p3` `design_build_id`.
3. **Observed Build-Bound Mutation Controls (`scripts/refresh_w26_rva23_controls.py`):** `M25` (`diel.scalar_core`, `MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT` caught at `exit=1`) and `M53` (`hypervisor.csr_block`, `5/5` VS timer mutants caught at `exit=1`, shipping `2056` cycles PASS).
4. **Final Acceptance Gates:** `check_rva23_acceptance.py --require-claim` -> **`60/60 RELEASE_CLAIM_ACCEPTED (exit 0)`**; `check_rva23_acceptance.py --negative` -> **`39/39 negative controls caught (exit 0)`**.

---

## 3. Promotion Recommendations & `W27_CORE_WCB_EN=1` Trade-Off Summary

- **`W4_I64_D64_default`:** KEEP as default flagship standalone W4 MPU (`W4_STD_PROD`, `136` ICS55 hard macros, `0` regressions across 20-bench working-set sweep).
- **`W4_I32_D64_secondary`:** Carry ONLY as a conditional secondary bounded-code (`<=32 KiB` hot text) SKU into Track 27.4B 55 nm PnR evaluation (`-0.30079 mm^2` bare L1 SRAM, `100.00%` Canon-5 & Data-7, fails general-MPU gate due to `+379%` `ifoot_48k` cliff).
- **`W4_I32_D32_2way`:** REJECT for general-purpose W4 MPU (`+334%..+764%` conflict thrashing on 12-16 KiB data sets).
- **`W27_CORE_WCB_EN`:** KEEP default `1'b0` in frozen Wave 27 RTL; RECOMMEND default-on promotion in Wave 28 after Track 27.4B 55 nm ICS55 STA/area check. Delivers `+6.96%/+8.25%/+9.62%` Canon-5 GM (`+9.19%/+11.47%/+12.73%` All-7 GM), Dhrystone `-17.92%`, `general_stress` `-11.16%..-17.67%`, `stream_write_burst` `-24.79%..-31.97%`, `84/84` Spike exact, `0` LQ violations, `0` ROB-head replays, with only a `+1..+2c` 1RW-bank S1 p99 shift on `dhrystone`/`w27_ldst_mix_tail` (while improving `general_stress` p99 by `-10c/-8c/+0c` and `coremark` p99 by `-2c`).
- **`W27_CONFLICT_ST_ARB_EN`:** KEEP default `1'b0` (DO NOT PROMOTE; `+0.00%` store-miss relief, `+5.13%..+5.43%` Dhrystone regression).
- **`W8_Pod_mode_and_remote_alu`:** KEEP `SPLIT` as default Pod mode (`1.38x-2.06x` faster than serial `FUSED`; shared-L2 break-even `<1.869x W4` @18c / `<1.862x W4` @40c); use hysteresis+cooldown fusion only when H1 is idle and `f_fused >= 0.96*f_split`; KEEP `W27_POD_REMOTE_ALU_EN=1'b0` (`-0.003%` priv / `+0.031%` L2, `loc_iq_stall=0`, `2.59x-2.86x` squashed work).
- **`Chimera_UOC_stagger_and_XOR`:** Ship 0-HW-cost software layout stagger (`tools/chimera/uoc_layout_stagger.py`, `4.65x-7.86x`) as default; keep `UOC_WAY4_HI_XOR_EN=1'b0` pending Track 27.4B 55 nm SS STA (`0.000 ns` check).
- **`W2_CHIMERA_MCU`:** SHIP canonical `W2_CHIMERA_MCU` SKU (`DEC_W=2`, `hw_hash=0x25e0f0f38406598b`) + `DEC_W=1` hold-register defense-in-depth.

---

## 4. Findings, Tooling Notes & Track 27.4B Handoff

1. scripts/run_w26_nc_io.py historical-before coupling: Unified 002ec0db ('after' 4:4 & 4:2) passed 16/16 live suites with 0 failures, but the Wave 26 script's historical 'before' leg pulls only 4 files (including mosaic_core.sv) from Wave 26 BEFORE while keeping Wave 27 mosaic_fused_dualcore.sv at HEAD, causing Verilator PINNOTFOUND on Track 27.1B ports (chimera_cfg_ready_o, tma_diag_pmu_flat_o, COLD_SHADOW_BANK_EN). Recommended cleanup in a non-frozen script pass: add mosaic_fused_dualcore.sv (and w4_pod_top.sv if needed) to HISTORICAL or support --after-only.
2. scripts/run_w27_chimera_hotpath.py standalone invocation: (1) line 47 references tools/gen_sku_manifest.py instead of products/w4_chimera_mpu/scripts/gen_product_manifest.py, and (2) audit_obs.vlt omits cvm_hi_dict_room_c and s2_hold_c required by tb_w27_273b_hotpath_audit.cpp. Both TBs passed 100% (49/49 and 132/132) once those two signals were included in the Verilator .vlt file.
3. Wave 28 Chimera follow-ups already isolated in Track 27.3B (frozen RTL untouched here): (a) 1-gate cross-page split-insn fix at rtl/core/backend/mosaic_core.sv:34465 (~25x recovery on split-4KiB loops), (b) re-enable non-blocking L1D loads under ztso_en_c backed by mosaic_ztso_snoop.sv (2.00x warm x86-64 dot speedup), (c) promote x86 0x48 REX.W prefix to Tier-1 LUT (-38% cold x86-64 ILP4).
4. Track 27.4B Physical Signoff Handoff: 55 nm ICS55 SS/TT Fmax, full-core+macro area, power, and energy/task measurements remain explicitly marked PENDING_TRACK_27_4B_ICS55 until mosaic-rosetta / Lima is freed.
