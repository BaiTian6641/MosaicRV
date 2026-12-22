# Wave 26 Final Polish — Unified Frozen RTL Sign-Off Report

- **Date:** `2026-12-12`
- **Phase:** Phase 3 — Unified Frozen RTL Cross-Integration & Full `RVA23S64` `60/60` Re-Sign (`w26-rva23-signoff-neon`)
- **Commit Lineage (`master @ 65bdea06` → Frozen Unified RTL `9db1df72`):**
  - Wave 25.5 baseline freeze: `a401b040` (`w25.5-freeze-a401b040`)
  - Mid-wave `master` baseline (`W26-2` II=1 MUL + `W26-4` SRAM BTB/RAS + `W26-3` standalone WCB): `65bdea06e56f984a75b541a35bc95cda253a20f3` (`w26-midwave-ab-65bdea06`)
  - Rescued runner & doc-hygiene base: `df3175b925cf0388b100a739b1914064fb1a4529`
  - Track 2A closure (Cluster / MoXOR-L2 / AXI4 P0+P1): `5e954aa3858722702416e5a2ce2c35576fac30c1` ([w26_track_a_clamp_closure.md](w26_track_a_clamp_closure.md))
  - Track 2B closure + Frozen Unified RTL (Core / W2 Pod / Chimera Pack-Lock / `ELAB_CFG_HASH`): `9db1df72e4b2e793c8c5b800a238a830a7cad292` ([w26_track_b_core_pod_closure.md](w26_track_b_core_pod_closure.md))
- **RTL Freeze Discipline:** **Zero RTL modifications** in Phase 3 — every RVA23 receipt, control record, clause reference, and regression below is bound verbatim to frozen unified RTL `9db1df72e4b2e793c8c5b800a238a830a7cad292`.
- **Design Identities (`9db1df72`):**
  - `p1` `design_build_id`: `aafc5725f2b2e04baa895d3efce76e1b8035400d79a63ab799bc6c54623e78a0`
  - `p3` `design_build_id`: `8042b443b5685b1908dbc779ddd1923269ed773a62903e07e7cffc6a852bfb88`
  - `W4_STD` `ELAB_CFG_HASH`: `0xb2113c9f3f0dc8f0` (`cfg_hash=0xd25c18226498cb01`)
  - `W4_STD_PROD` `ELAB_CFG_HASH`: `0x5bb15599ff778996` (`cfg_hash=0xcda80334ed543e62`)
- **Tooling:** `Verilator 5.052 2026-09-05 rev vUNKNOWN-built20260905`
- **Overall Verdict:** **ALL WAVE 26 FINAL POLISH PHASE 3 ACCEPTANCE GATES PASSED (`0` open Phase 3 blockers)**

---

## 1. Master Sign-Off Matrix (Unified Frozen RTL `9db1df72`)

| Verification Gate | Command / Harness | Verdict | Key Observed Metrics |
| :--- | :--- | :---: | :--- |
| **Unified AXI4 Bridge + Core** | `make -C products/w4_chimera_mpu BUILD_JOBS=2 sim-axi4` | **PASS (`7/7`)** | `SKU=W4_STD` `hw_hash=0xb2113c9f3f0dc8f0`; `AXI4_excl_okay_exokay_err`: `cycles=898 exok=1 ok_fail=1 slverr=1 decerr=1 traps=2 proto_err=0` |
| **Unified Cluster NC/IO + Clamp-Flight (4:4 & 4:2)** | `python3 -B scripts/run_w26_nc_io.py --jobs 2 --parallel 1` | **PASS (`rc=0`)** | `open: []`, **`12/12` `--clamp-flight`**, `T9 9/9`, `T4-T11 33/33`, `clamp-local 18/18`, `dirty 2/2`, `nc-lanes ar_bad=0 aw_bad=0 proto=0`, `nc-misaligned in=0`, `C8 48/48` (`c8_matched=true`), `C1-C8 275/275`, `pre_build_hash_verified=true` on BOTH `4:4` and `4:2` |
| **`RVA23S64` Release Gate (Positive)** | `python3 -B tools/check_rva23_acceptance.py --require-claim` | **PASS (`rc=0`)** | **`60/60 RELEASE_CLAIM_ACCEPTED`** (`0` missing, `0` integrity defects, `0` advertisement defects, `23` options deferred), bound to `p3` `design_build_id=8042b443...` |
| **`RVA23S64` Release Gate (Negative)** | `python3 -B tools/check_rva23_acceptance.py --negative` | **PASS (`rc=0`)** | **`39/39` negative controls caught** |
| **W4 / W8 Pod Dirty-Origin & Tri-Mode** | `python3 -B scripts/run_w26_pod_dirty_origin.py --jobs 2` | **PASS (`rc=0`)** | 3 models (`w4`, `w8`, `w8-cl`): **`48/48` origin cases**, **`384/384` writes/beats**, **`0` drops**, `24/24` DMA controls, **`18/18` transitions**, `195/195` dirty-line checks ([w26_pod_dirty_origin.json](w26_pod_dirty_origin.json)) |
| **`W4_STD_PROD` 5-Benchmark Perf + Spike** | `python3 -B scripts/run_w26_w4_perf.py --jobs 2` | **PASS (`rc=0`)** | 5/5 Spike 4-word signatures matched, `100%` TMA slot conservation, **`+14.50%` geomean IPC** vs `w25.5-freeze-a401b040` (`ilp4=3.100 IPC`, `coremark=2.316 IPC`, `dhrystone=2.366 IPC`) |
| **AWS EC2 F2 4-Profile Co-Sim + `sim-neg`** | `make -C products/w4_chimera_mpu/fpga/aws_f2 BUILD_JOBS=2 ...` | **PASS (`4/4`)** | `W4_STD_PROD` (`0x5bb15599ff778996`, `test-hdk` + `6/6` + `4/4` killed), `W4_F2_BRINGUP` (`6/6` + `4/4`), `W4_POD_F2` (`7/7` + `4/4`), `W8_POD_F2` (`7/7` + `4/4`); all `AXI_VIOL=0` |
| **ICS55 16-Macro Vendor Hard-SRAM Sim** | `bash products/w4_chimera_mpu/pnr/icsprout55_w4_prod/run_prod_tile_l0_16macro_sim.sh` | **PASS (`3/3`)** | 116 real vendor ICS55 SRAM macros (`w4_chimera_sram_ics55.sv`, `0x5bb15599ff778996`) 100% bit-exact & cycle-exact vs behavioral (`kernel_cache_en1`, `kernel_cache_en0`, `coremark_rva23`) |
| **Repo Docs / Records / Isolation / R01** | `make check-docs check-records check-isolation` + `check_r01` | **PASS** | `check-docs` PASS (`git_whitespace: PASS`, `DOCS_DIFF == 0`), `check-records` PASS (`186` pkgs / `271` cases / `8/8` controls), `check-isolation` PASS (`11/11`), `R01 == 0` (`14/14` files) |

---

## 2. Full `RVA23S64` `60/60` Re-Sign Provenance (`P1-VER-01`)

All required `p1` and `p3` unit cases, independent clause references, and mutation controls were cleanly rebuilt and re-verified on frozen unified RTL `9db1df72`:

1. **Provenance-Bound Unit Cases (`9/9` PASS, `JOBS=2 BUILD_JOBS=2 SIM_THREADS=1`):**
   - `p1`: `alu.boundaries` (`design_build_id=aafc5725f2b2e04baa895d3efce76e1b8035400d79a63ab799bc6c54623e78a0`)
   - `p3` (`design_build_id=8042b443b5685b1908dbc779ddd1923269ed773a62903e07e7cffc6a852bfb88`):
     - `core.discovery`
     - `decode.rv64im_reserved`
     - `hypervisor.csr_block`
     - `rva23.v085_mandatory_isa_diel`
     - `rva23.v086_cmo_mop_zicond_pma`
     - `rva23.v087_pointer_masking_vm`
     - `rvv.integer_mask_permute`
     - `vrf.mapping_aliases`
2. **Independent Clause-Level Reference Oracle (`60/60` PASS):**
   - Regenerated and verified `results/reference/rva23_host_oracle_p3/{result.json,clauses/M01.json..M60.json}` via `scripts/gen_rva23_clause_reference.py --profile p3` (`--verify` PASS) bound to `design_build_id=8042b443b5685b1908dbc779ddd1923269ed773a62903e07e7cffc6a852bfb88`.
3. **Observed Build-Bound Mutation Controls (`scripts/refresh_w26_rva23_controls.py`):**
   - `M25` (`results/controls/scalar_diel/p3/summary.json`): `diel.scalar_core` shipping PASS, mutant `MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT` caught (`different_binary=true`, `mutant_exit=1`, `named_latency_check=true`).
   - `M53` (`results/controls/hypervisor_vs_timer/summary.json`): `hypervisor.csr_block` shipping PASS (`2056` cycles), **`5/5`** VS timer mutants (`ALIAS_TO_HS`, `IGNORE_HGATE`, `IGNORE_OFFSET`, `SIGNED_COMPARE`, `MANUAL_CLOBBER`) caught at `exit=1` on their exact named first mismatch.
4. **Acceptance Gate Verdicts:**
   - `python3 -B tools/check_rva23_acceptance.py --require-claim` → **`verdict: RELEASE_CLAIM_ACCEPTED (exit 0)`** (`60/60` mandatory clauses accepted; `0` missing; `23/23` ratified options cleanly deferred).
   - `python3 -B tools/check_rva23_acceptance.py --negative` → **`negative controls: 39/39 caught (exit 0)`**.

---

## 3. Unified Cross-Integration & Product / Performance / FPGA / SRAM Details

### 3.1 Track 2A + Track 2B Cross-Integration (`9db1df72`)
- **Track 2A (`5e954aa3`)** closed `P0` clamp-flight via Option 1 Committed-Offer Drain + `AXW_L2_ABORT`, L2 multi-beat burst clamp (`36/36`), `P1-L2-03` end-to-end Bank→Directory→NC/SBA quarantine, `P1-L2-05` AXI `RID`/`BID`/`RLAST` response hygiene, `P1-CORE-03b` standalone AXI4 bridge exclusive write `EXOKAY`/`OKAY`/`SLVERR`/`DECERR` semantics, and `P1-VER-01` pre-build source hash verification in `scripts/run_w26_moxor_cluster.py`.
- **Track 2B (`9db1df72`)** closed `P1-CORE-03a` single-stage `Svadu` 2-beat atomic CAS, `P0-CORE-01` final-PA PMP/PMA fetch authorization across Legacy/Fast/Chimera-VM fetch, `P0-CORE-02` LSQ ROB-age STLF cross-wrap retirement lifetime, `P0-POD-02`/`P0-POD-03` W2 Pod DCLS fault-clamped authorized side-effect port & live obligation / `FUSED` Slice-1 park, `P0-CHIM-01` Chimera Omni/Nano write-lock/TOCTOU/CRC/init-bitmap hardening (`R01 == 0`), and `P1-VER-01` `ELAB_CFG_HASH` completeness (`W4_STD_PROD=0x5bb15599ff778996`).
- Re-running `make -C products/w4_chimera_mpu BUILD_JOBS=2 sim-axi4` (**7/7 PASS**) and `scripts/run_w26_nc_io.py --jobs 2 --parallel 1` (**exit 0**, `open: []`, **12/12 `--clamp-flight`**, `T9 9/9`, `T4-T11 33/33`, `clamp-local 18/18`, `dirty 2/2`, `C8 48/48`, `C1-C8 275/275`, `pre_build_hash_verified=true` on both `4:4` and `4:2`) on the combined RTL confirms **zero cross-track regressions**.

### 3.2 `W4_STD_PROD` 5-Benchmark Performance (`dmem_latency=18`, Spike-Exact)

| Benchmark | `w25.5-freeze` (`a401b040`) | Frozen Unified RTL (`9db1df72`) | IPC Delta vs `a401b040` | Spike 4-Word Signature |
| :--- | :---: | :---: | :---: | :---: |
| `coremark_perf_rva23` | `131,102c` (`2.345` IPC) | `132,756c` (`2.316` IPC) | `-1.25%` | **MATCH** |
| `dhrystone_rva23` | `45,997c` (`2.388` IPC) | `46,411c` (`2.366` IPC) | `-0.89%` | **MATCH** |
| `ilp4_matvec_rva23` | `23,216c` (`2.012` IPC) | **`15,068c` (`3.100` IPC)** | **`+54.07%`** | **MATCH** |
| `fp_vec_bench_rv64gcv` | `28,789c` (`0.803` IPC) | **`23,320c` (`0.992` IPC)** | **`+23.45%`** | **MATCH** |
| `general_stress_rv64gcv` | `283,464c` (`1.056` IPC) | **`268,129c` (`1.116` IPC)** | **`+5.72%`** | **MATCH** |
| **Geomean IPC (5 workloads)** | `1.0000×` | **`1.1450×`** | **`+14.50%`** | **`5/5` EXACT** |

*Attribution note:* The slight `-1.25%` CoreMark and `-0.89%` Dhrystone cycle deltas relative to `w25.5-freeze-a401b040` come from commit `065eb0d4` (already on `master @ 65bdea06`: 2-way SRAM BTB + 3-stage II=1 DIEL multiplier), which simultaneously delivered `+54.07%` on `ilp4_matvec_rva23`, `+23.45%` on `fp_vec_bench_rv64gcv`, and `+5.72%` on `general_stress_rv64gcv`. Track 2A and Track 2B introduced zero functional or IPC regressions.

### 3.3 AWS EC2 F2 4-Profile Local Co-Sim & Strict `sim-neg` (`cl_mosaicrv`, `GIT_SHA=0x9DB1DF72`)

| Profile | Profile Tag | `HW_CFG_HASH64` | `SKU_ID` | Local Co-Sim | Strict `sim-neg` (exit `1`) |
| :--- | :---: | :---: | :---: | :--- | :--- |
| `W4_STD_PROD` | `0x50524F44` | `0x5bb15599ff778996` | `0x01404004` | `test-hdk` PASS; `6/6` PASS (`494` commits, `1471c`, `AXI_VIOL=0`) | `4/4` KILLED (`REG_CL_GIT_SHA`, `HW_CFG_HASH64`, `REG_FEATURE_FLAGS`, `REG_SKU_ID`) |
| `W4_F2_BRINGUP` | `0x46324255` | `0x973884ab40498894` | `0x01413003` | `6/6` PASS (`519` commits, `1547c`, `AXI_VIOL=0`) | `4/4` KILLED |
| `W4_POD_F2` | `0x57345044` | `0xe66267ed02327886` | `0x02423003` | `7/7` PASS (`SPLIT→FUSED W=4→LOCKSTEP+FAULT_INJ escaped_stores=0→FLR`, `AXI_VIOL=0`) | `4/4` KILLED |
| `W8_POD_F2` | `0x57385044` | `0xcff5c5a5a727ea35` | `0x02433003` | `7/7` PASS (`SPLIT→FUSED W=8→LOCKSTEP+FAULT_INJ escaped_stores=0→FLR`, `AXI_VIOL=0`) | `4/4` KILLED |

### 3.4 ICsprout55 16-Macro Vendor Hard-SRAM Simulation (`w4_chimera_mpu_top`, `W4_STD_PROD`)
- Host vendor SRAM library `/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros` is present; compiled `USE_ICS55_HARD_SRAM=1` (116 real vendor SRAM macros: `16×` Tile-L0 + `20×` L1I + `80×` L1D, with `w4_chimera_sram_ics55.sv` and `ELAB_CFG_HASH=0x5bb15599ff778996`) under Verilator `--timing` against `USE_ICS55_HARD_SRAM=0` behavioral reference:
  - `kernel_cache_en1`: **bit-exact & cycle-exact PASS** (`1766c`, `2874` commits, `630` L0 hits, `4` L0 invs)
  - `kernel_cache_en0`: **bit-exact & cycle-exact PASS** (`2042c`, `2890` commits, `0` L0 hits)
  - `coremark_rva23`: **bit-exact & cycle-exact PASS** (`166,714c`, `380,578` commits, `4,218` L0 hits, `1` L0 inv, exact 4-word Spike signature)
  - Updated live receipt: `products/w4_chimera_mpu/pnr/icsprout55_w4_prod/prod_tile_l0_16macro_sim_summary.json`.

---

## 4. Honest Residual Post-Merge Tracks (Explicit Non-Claims)

The following items remain explicitly **open post-merge tracks** and are **not** claimed closed by this sign-off:

1. **ICsprout55 55 nm Full-FE Physical Timing Closure (`166` SS setup endpoints):** Pre-signoff OpenROAD GRT (`estimated_lef_rc` from `N551P6M_ecos.lef`, NOT calibrated foundry signoff RCX/DRC/LVS; see `results/reports/w26_carbon_review_replay.json`) retains `166` negative setup endpoints in SS (`1.08 V / 125 °C`, `WNS = -0.3236 ns`, `TNS = -18.196 ns`, worst path `i_uop_cache.g_ics55_uoc_sram... -> native_out_pc_o[131]`; TT `WNS = +4.772 ns`). Closing SS timing and completing foundry signoff RCX/DRC/LVS is a dedicated post-merge physical track.
2. **W8 Chimera 8-Wide Frontend & W8 Default Fusion:** W8 Pod remains a server-class candidate with SPLIT-first scheduling (`0.985×` single-task fused geomean in [w26_w8_recovery.md](w26_w8_recovery.md)); W8 Chimera 8-wide pack connection/fill and optional bridge metadata remain post-merge roadmap items.
3. **Standalone WCB Integration (`rtl/core/lsu_cache/mosaic_wcb.sv`) & Track C Early-LSQ:** `rtl/core/lsu_cache/mosaic_wcb.sv` is verified standalone (`9/9` SBY + `300,869` Verilator checks + 55 nm PPA on `master @ 65bdea06`), but is not yet integrated into `mosaic_core.sv` (`st_fifo` drain); Track C (`w26-track-c-wip @ 26d4a98c`) early-LSQ Dhrystone recovery remains unmerged.
4. **AWS EC2 F2 Vivado DCP / AFI Cloud Build & Hardware Bring-Up:** All AWS F2 checks here are local Verilator co-simulations, HDK entrypoint/XDC/TCL dry-run unit tests, and strict negative identity controls; no Vivado DCP synthesis, AFI registration, on-board FPGA execution, or tapeout silicon measurement was performed in Wave 26.
5. **Two-Stage `mosaic_ptw2.sv` `Svadu` & Core-Side AXI4 Contended-AMO Retry:** `P1-CORE-03a` closes single-stage `Svadu` atomic CAS in `mosaic_ptw.sv`/`mosaic_core.sv` while two-stage hypervisor walks (`mosaic_ptw2.sv`) remain governed by `Svade`; `P1-CORE-03b` cleanly distinguishes `EXOKAY`/`OKAY`/`SLVERR`/`DECERR` in `w4_chimera_mpu_axi4_bridge.sv` without adding a hardware core-side retry loop for contended `AWLOCK=1` `OKAY` responses.

Machine-readable sign-off archive: [w26_final_signoff_report.json](w26_final_signoff_report.json).
