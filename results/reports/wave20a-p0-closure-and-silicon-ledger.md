# MosaicRV Wave 20A Closure & 3-Corner Silicon Verification Ledger

> **Baseline:** `fd674478` (Post-Wave 19B & 4-Way Holistic PPA/RTL Review)  
> **Wave 20A Commit Chain:** `5d505fb9` (Track 4) → `c51c88e5` (Track 1) → `898d9690` (Track 2) → `545e806a` (Track 3) → `2c1990fa` (Product Top Inline Wiring)  
> **Scope:** Clear all 14 P0 architecture/correctness blockers (`ARCH-P0-01..14`, including Wave 17 tapeout blockers `P0-NEW-1..4`), add generic `Sv48`/`Sv48x4` + parameterized hardware `16 KiB` page granule (`ENABLE_PG16K`), add deterministic 4-bit `uoc_way_lock_mask_i` with SBY formal proof, wire product tops inline, and land universal multi-node zero-IPC-loss PPA wins (`W20-T1`, `PMP-in-TLB`, `CSR` counter bypass, `OI-1/3/5/6/7`, `L1D Store-Skip`).  
> **Compliance:** `DOCS_DIFF=0`, `R01`/`I09` clean, `make check-docs` PASS, `make check-records` PASS (`186/271`), `make check-isolation` PASS (`11/11`).

---

## 1. Wave 20A P0 Closure & Architectural Delivery Matrix

| Track / Commit | Key Closures & Deliverables | Primary Files |
| :--- | :--- | :--- |
| **Track 1** (`c51c88e5`) | **`ARCH-P0-01/02/P2-05`**: Full compact 1-elem aux engine in `g_compact_pipe128` covering all 12 missing RVV 1.0 families + strict fail-closed `in_illegal_c`; fixed `C_RD_MASK` right-shift (`>> c_elem_base_c[3:0]`), 16-bit `C_WR_LO` mask RMW accumulation, `vl==0`/`vstart>=vl` write-skip (RVV §5.3), `c_elems_q` clamp (`217/217` PASS). **`ARCH-P0-05/06/P1-01/P2-01`**: `mosaic_wb_arbiter` O(log N) per-bank rotating fairness mask + Bank-0 `nodst_urgent_q` anti-starvation (`53/53` PASS, bounded wait `<= 2c`), fixed `o_collision_ctr` & `g_legacy_sel` X-prop. **`ARCH-P0-07/OI-7/P2-03`**: `mosaic_trimode_dcls_ctrl` staggered `s0/s1_admit_hold_o`, `FS_LOCKSTEP_EXIT` `EFF_SKEW`-cycle drain preserving all in-flight $D=2$ stores, `FS_LOCKSTEP_SYNC` `both_idle_c` gate, parameterized `RET_W` (verified `1` & `4`), non-lockstep pipe/comparator gating (`OI-7`), `STEP_W` sizing (`2,179/2,179` + `64/64` PASS). **`ARCH-P1-02`**: `mosaic_tile_l0_pod_coh` unified `eff_mode_fused_c`. | `mosaic_vec_exec_pool.sv`, `mosaic_wb_arbiter.sv`, `mosaic_trimode_dcls_ctrl.sv`, `mosaic_tile_l0_pod_coh.sv`, `formal/trimode_dcls_safety_harness.sv`, `sim/tb/tb_trimode_dcls.cpp` |
| **Track 2** (`898d9690`) | **`ARCH-P0-03/09/P2-02`**: `mosaic_chimera_uop_bridge` strictly restricts `mem_size=3'd4` to aligned `amocas.q` (zero `cbo.inval` collision), maps `UOP_FP(6)`/`UOP_VEC(7)` with fail-closed `CAUSE_ILLEGAL_INSN`, fixes trap priority & `!op_v[5]` intercept guard, adds optional `REG_OUT_EN` 1-cycle output slice & `$bits(decode_ctl_t)` check. **Deterministic UOC Way-Locking (`uoc_way_lock_mask_i`)**: 4-bit static way-locking in `mosaic_chimera_uop_cache` + `mosaic_chimera_v25_fe` with SBY zero-eviction proof (`4/4` PASS, mutant KILLED) + Tag SRAM `RE` gate (`Power #7`). **`ARCH-P0-04/OI-3`**: Fixed `SYNC_UOC_RD=1` native 1-cycle alignment (`nat_s2_*_q`), added `nat_af_*_i` auto-fill hook, lane-`k` precise intercept PC, and gated `cold_tick_c`/`fetch_bytes_i` in native & warm-UOC modes. **`ARCH-P1-03/P1-06/P2-06`**: Acyclic `mosaic_dual_fe_arb` `ready`, fixed `QOS_WEIGHTED` initial quota, `pod_fe` `fused_guest_en_c` rename & `mode_key`/`pack_hash` lock. **Pack Hardening**: `wasm_core_v1.json` div-by-0 / `INT_MIN / -1` traps across all 8 `div/rem` ops + `0xFC` Tier-3 ParseVM escalation (`pack_hash=0x4e873878`). | `mosaic_chimera_uop_bridge.sv`, `mosaic_chimera_uop_cache.sv`, `mosaic_chimera_v25_fe.sv`, `mosaic_dual_fe_arb.sv`, `mosaic_chimera_pod_fe.sv`, `formal/chimera_uoc_waylock.*`, `tools/chimera/packs/wasm_core_v1.json`, `sim/tb/tb_{chimera_v25_features,dual_fe_coexec}.cpp` |
| **Track 3** (`545e806a`) | **`ARCH-P0-08`**: Completed `pmm_data_addr` `2'b11` (`PMLEN=16`) + forwarded `PMM_PMLEN16_EN`. **Generic `Sv48`/`Sv48x4` + `ENABLE_PG16K` (16 KiB Hardware Page Granule)**: 4-level `Sv48` walk (48b canonical VA / 50b GPA), 36b VPN in `mosaic_tlb`, `14b` page offset / `11b` PTE index (`2048×8B` PTE/page) / `14b,25b,36b,47b` superpages controlled via M-mode `CSR_MCFG_MMU` (`0x7C2[0]`, reset `0`). **`P0-NEW-1..4` (`ARCH-P0-10..13`)**: RVV-LSU VA→PA translation + PMP (`g_vec_mmu`); D-PTW & I-PTW 0-beat PMP enforcement + wired `u_itlb` `pbmt`; 64B cache-line LR/SC snoop + `loc_snoop_all_i`; closed-loop Ztso ROB-head replay + L1D-hit export + younger-only branch flush. **`PMP-in-TLB`**: Collapsed 6× 16-entry combinational PMP engines to **1 shared 16-entry comparator** + TLB/4-entry Bare uniform-page cache (preserving 4B NA4/TOR fine-grain PMP). **`CSR` Bypass & Hygiene**: Parallel 64b counter increment + post-adder 2:1 CSR write MUX; completed `o_inflight_busy` (`ARCH-P1-05`) & `SKU_GEOM_MATCH` (`ARCH-P1-09`). (`tb_mmu_sv48_pg16k_pmp` `9/9`, `125` checks; `14/14` unit regressions.) | `mosaic_pkg.sv`, `mosaic_csr.sv`, `mosaic_tlb.sv`, `mosaic_ptw.sv`, `mosaic_ptw2.sv`, `mosaic_pmp.sv`, `mosaic_reservation.sv`, `mosaic_core.sv`, `w4_chimera_mpu_top.sv`, `sim/tb/tb_mmu_sv48_pg16k_pmp.cpp` |
| **Track 4** (`5d505fb9`) | **Universal Multi-Node Zero-IPC-Loss PPA Wins**: **`W20-T1`**: Replaced `mosaic_fp_unit` 16-slot serial `wr_idx` compactor with stationary zero-shift circular FIFO + O(log 16) rotate/priority trees. **`OI-1`**: Fixed `mosaic_fpu` missing `req_valid_i` / prev-stage valid gates (`idle_en_violations=0` over 20k cycles, `432/432` FPU PASS). **`OI-5`**: Isolated `mosaic_muldiv` entry operands and 82b Booth-Wallace CSA tree across all 64 `ST_DIV` cycles. **`OI-6`**: Operand-isolated `mosaic_cluster` (`fp_req`, `md_req`, `u_alu_fus`) & `mosaic_alu` (`clmul64`/`cpop64`/`lzc64`/`zbkx`). **`Power #5`**: Split `mosaic_cache_bank` `sram_tag_re_c`/`sram_data_re_c` to suppress 4-way 512b Data SRAM reads on Store lookups & clean-victim evictions. (`13/13` unit tests PASS.) | `mosaic_fp_unit.sv`, `mosaic_fpu.sv`, `mosaic_muldiv.sv`, `mosaic_cache_bank.sv`, `mosaic_cluster.sv`, `mosaic_alu.sv` |
| **Product Top Wiring** (`2c1990fa`) | **`ARCH-P0-14` & `ARCH-P1-04`**: Exposed inline `chimera_inj_*` ports on `w4_chimera_mpu_top`; upgraded `w4_chimera_v2_complex_top` from legacy v2.0 FE to live **`mosaic_chimera_v25_fe` + `mosaic_chimera_uop_bridge`** (with `uoc_way_lock_mask_i`, `SYNC_UOC_RD`/`REG_OUT_EN` parameterized by SKU, and `chimera_ztso_req_o -> ztso_force_en_i`); wired `h0/h1_chimera_ztso_en_i` & optional **`mosaic_dual_fe_arb`** into `mosaic_smt_core`/`w4_chimera_mpu_smt_top`; wired optional **`mosaic_trimode_dcls_ctrl`** driving `u_tile_l0_coh.lockstep_mode_i` & staggered `s0/s1_admit_hold_o` into `mosaic_fused_dualcore`; fixed `MOSAIC_CSR_HAS_S=0` `UNUSEDPARAM` lint cleanly. | `w4_chimera_mpu_top.sv`, `w4_chimera_v2_complex_top.sv`, `w4_chimera_mpu_smt_top.sv`, `w4_chimera_mpu_{axi4,tilelink,wishbone}_top.sv`, `mosaic_smt_core.sv`, `mosaic_fused_dualcore.sv`, `mosaic_csr.sv` |

---

## 2. Integrated Post-Merge Verification Gate (100% PASS)

- **Lint (`0` warnings / `0` errors):** `make lint` (`125/125` RTL files + latch self-test PASS), `make -C products/w4_chimera_mpu lint` on BOTH `SKU=W4_STD` AND `SKU=W4_130NM` (Verilator `-Wall` + `slang-tidy` + `-DW4_ENFORCE_SKU_GEOM` PASS).
- **Live Product Top Simulations:**
  - `sim-chimera-complex` (`w4_chimera_v2_complex_top` wrapping `v25_fe + uop_bridge`): **PASS** (`cycles=475, commits=349, hash=0xf12bb9db, ztso_couple=0->3->0, duc_hits=1, smc_inv=3->5, emit_uops=2, oob_traps=1`).
  - `sim-smt` (`w4_chimera_mpu_smt_top`): **PASS** (`SKU=W4_SMT, threads=2, cycles=420, agg_commits=1136, pers_switches=3, traps=0`).
  - `sim-axi4` (`W4_STD` & `W4_130NM`): **6/6 + 6/6 PASS**, `ztso_replays=1`, `proto_err=0`.
- **Formal Verification (`sby -f`, 5 suites — 24/24 tasks PASS, 9/9 negative mutants KILLED):**
  - `formal/trimode_dcls_safety.sby`: `bmc`, `prove`, `cover` PASS; `mutant_bypass_gate` KILLED.
  - `formal/pod_tile_l0_coherency.sby`: `bmc`, `prove`, `cover` PASS; `mutant_no_snoop` KILLED.
  - `formal/dual_fe_coexec_isolation.sby`: `bmc`, `prove`, `cover` PASS; `4/4` mutants KILLED.
  - `formal/chimera_uoc_waylock.sby`: `bmc`, `prove`, `cover` PASS; `mutant_skip_way_lock` KILLED.
  - `formal/chimera_v25_uoc_security.sby`: `bmc`, `prove`, `cover` PASS; `2/2` mutants KILLED.

### Dual-SKU Spike-Golden 4×ELF Regression (Wave 19B → Wave 20A)

| SKU (`cfg_hash`) | CoreMark (cyc / IPC) | Dhrystone (cyc / IPC) | FP-Vec (cyc / IPC) | Wasm-SW (cyc / IPC) | CoreMark Delta |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **`W4_STD`** (`0x5199984f4dbc41e4`) | **`159,466` (`2.387`)** *(was `160,282`/`2.374`)* | `65,216` (`1.833`) | `56,960` (`0.735`) | `239,328` (`1.347`) | **`+0.51%` (New Record!)** |
| **`W4_130NM`** (`0x33b7fd84c8fb2f01`) | **`162,950` (`2.336`)** *(was `164,421`/`2.315`)* | `68,037` (`1.757`) | `57,088` (`0.733`) | `236,895` (`1.361`) | **`+0.90%` (New Record!)** |

*(Both CoreMark speedups are driven by `mosaic_wb_arbiter` anti-starvation fairness reducing writeback bank and ROB-head no-dest drain stalls with `proto_err=0` and exact 4/4 Spike-golden signature match.)*

---

## 3. Real 3-Corner Yosys + OpenROAD STA Silicon Deltas (`workers=1`, Honest FF)

Measured on `Nangate45` (`45nm TT`), `IHP SG13G2 TT (1.20V 25°C)`, and `IHP SG13G2 SS (1.08V 125°C)` via `build/wave20a_synth/wave20a_sta_summary.json`:

| Block (`Top`) | N45 Area (`kGE`) | SG13G2 Area (`kGE`, vs W19B) | FFs | N45 TT (`MHz`) | SG13G2 TT (`MHz`) | **SG13G2 SS (`MHz`, vs W19B)** | Wave 20A Engineering Outcome |
| :--- | ---: | ---: | ---: | ---: | ---: | :---: | :--- |
| **`pmp_16`** (`mosaic_pmp`) | `46.81` | **`50.73`** (**`-111.5 kGE, -68.7%`**) | `2,000` | **`807.88`** | **`231.96`** | **`146.36` R2R / `104.67` ALL** *(was `76.8` ALL)* | **6→1 shared PMP + PMP-in-TLB**, removed from 4 core critical paths |
| **`fp_unit_x1`** (`mosaic_fp_unit`, `abc=fast`) | `121.79` | **`185.92`** (**`-33.6 kGE, -15.3%`**) | `4,990` | **`625.08`** *(+72.9%)* | **`151.55`** *(+51.9%)* | **`95.31`** *(was `63.8`, **`+49.4%`**!)* | Eliminated 16-slot serial `wr_idx` compactor; `abc=std` in 20B pushes `>125 MHz SS` |
| **`csr_rva23`** (`mosaic_csr`) | `42.04` | `45.41` *(+1.9)* | `2,852` | **`515.78`** | **`143.53`** | **`89.45`** *(was `79.5`, **`+12.5%`**)* | Parallel counter bypass + `Sv48`/`PG16K`/`PMM16`; 32b split carry queued in 20B for `140+ MHz` |
| **`trimode_dcls_w4`** (`RET_W=4, SKEW=2`) | `22.59` | **`22.67`** | `2,036` | **`1,074.92`** | **`357.44`** | **`225.17`** | Upgraded to full 4-wide retire + $D=2$ exit drain + `OI-7` gating |
| **`v25_seqcam32_1w_256`** (`mosaic_chimera_v25_fe`) | `123.60` | `201.43` (`24.39 KiB` SRAM) | `6,559` | **`542.80`w / `645.70`c** | **`170.29`w / `154.76`c** | **`106.93`w / `97.60`c** | Warm-1c remains `>100 MHz SS` with `uoc_way_lock_mask_i`, `SYNC_UOC_RD=1` align & `OI-3` |
| **`vec_pool_compact`** (`mosaic_vec_exec_pool`) | `195.51` | `314.51` | `7,675` | `575.64` | `145.64` | `91.83` | Full RVV 1.0 12-family compact aux engine + 3 semantic P0 fixes |
| **`wb_arb_w4`** (`USE_BANK_ARB=1`) | `79.93` | `119.56` | `3,047` | `510.23` | `137.15` | `86.58` | Bounded anti-starvation fairness (boosted CoreMark IPC); 1-stage mask opt queued in 20B to regain `125+ MHz SS` |

---

## 4. Next Phase: Wave 20B (Multi-Node Core PPA Closure)
With all 14 P0 correctness blockers closed and record dual-SKU CoreMark IPC locked in, Wave 20B proceeds directly to four-in-one core slimming, timing closure (`110–125 MHz SG13G2 SS` / `550+ MHz N45`), and ICG power reduction while strictly enforcing the Multi-Node Anti-Over-Specialization Policy:
1. **Track 20B-1:** `mosaic_core` inline FF iceberg slimming (`-1.75M GE`: `fe_lbuf`, ROB sidecars → 8-entry BOT, 64→1 oldest `exc_*`, `lb_mem`, `vec_chain` scoreboard-only, `vec_restart` live `$div`).
2. **Track 20B-2:** `mosaic_rename` drop 12 tied-0 read ports + `2b` parity gen (`-428 kGE`) + Tag-Only zero-shift `Dispatch` & `IQ` (`-992 kGE`, `19.5 → 120+ MHz SS`) + `wb_arb_w4`/`csr_rva23` `>125 MHz SS` polish.
3. **Track 20B-3:** Zero-shift circular `LQ` & `SQ` (`-923 kGE`, `26.4 → 120+ MHz SS`) + parameterized `L1_REG_DOUT_EN` (`1` for 130nm 41-macro SRAM packing `5.88 mm²`, `0` for advanced nodes).
4. **Track 20B-4:** Full-core `mosaic_icg` deployment (WFI / VPU / FPU / Chimera-Cold / MulDiv / bank ICGs) + UPF fix + first true flat top-level `W4_130NM` Yosys synthesis & 3-Corner OpenROAD STA!
