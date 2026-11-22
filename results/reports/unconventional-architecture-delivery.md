# MosaicRV Unconventional Architecture Delivery Report (Waves 1–4)

## 1. Executive Summary & Provenance Baseline

Building atop commit `25dc2339` (61 commits downstream of the GPT-6 Pro baseline `dd216720`, `2026-10-02 22:41:55 -0500`), Waves 1–4 fixed six live RTL/lint/synthesis defects in the core & memory subsystem, implemented 16 new hardware RTL modules (`10,244` lines across `rtl/core/` plus `2,425` lines across `mosaic_accel_port.sv` and `mosaic_system_top.sv`), added 10 SymbiYosys formal proofs (`10/10 DONE PASS rc=0`), integrated the `B0..B4` unconventional microarchitecture stack into `mosaic_core`, implemented the Project Chimera v0.3 L1 generic frontend MVP, delivered a 2-hart coherent SMP + LoomRV accelerator SoC (`mosaic_system_top`), and registered and verified all **18** new testbench cases in [`tests/unit/registry.json`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/tests/unit/registry.json) (`253` total registered cases across `186` delivered packages).

All RVA23S64 acceptance obligations (`60/60 ACCEPTED`, `0 missing`) and negative controls (`35/35 caught`) pass at profile `p3` after Wave 3C instrumentation of real `Require()` assertion checks in [`sim/unit/tb_csr_h.cpp`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/sim/unit/tb_csr_h.cpp) (`1,409` real checks on `hypervisor.csr_block`), with zero QEMU usage anywhere.

---

## 2. Six Live RTL / Lint / Synthesis Bug Fixes (Waves 1–2)

| # | Commit | Module(s) | Defect Root Cause & Applied Fix | Verification Proof / Mutant |
|---|---|---|---|---|
| 1 | `877d9c6d` | [`mosaic_core.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/core/mosaic_core.sv) | `slang-tidy` `--single-unit` flagged forward wire/signal references across `p0..p3`. Reordered declarations and resolved single-unit ordering cleanly. | `make PROFILE=p0..p3 lint-slang` |
| 2 | `f8e33378` | [`mosaic_tlb.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/core/mosaic_tlb.sv) | Lookup hit logic (`tag0_c`/`tag1_c`) compared `xl_va_i[38:12]` without validating Sv39 canonicality (`xl_va_i[63:39] == {25{xl_va_i[38]}}`), allowing non-canonical VA aliases to hit warmed TLB entries. Added `va_canon_c` gate. | `tb_v048_sv39_faults.cpp`, `tb_v049_tlb_shootdown.cpp`, mutant `MOSAIC_TLB_MUTANT_NONCANON_HIT` |
| 3 | `f8e33378` | [`mosaic_ptw.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/core/mosaic_ptw.sv) | Cancelling (`xl_cancel_i`) during `ST_READ` could drop an offered/in-flight PTE read beat without draining `pte_rsp_valid_i`. Added `cancel_pending_q` drain, kept `pte_req_valid_o = !beat_sent_q && (state_q == ST_READ)` valid until `pte_req_ready_i`, and absorbed cancelled responses before returning to `ST_IDLE`. | [`formal/ptw_cancel.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/ptw_cancel.sby) (`PASS`), mutant `MOSAIC_PTW_MUTANT_CANCEL_DROP` |
| 4 | `f8e33378` | [`mosaic_owner_fsm.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/core/mosaic_owner_fsm.sv) | Two races: (a) simultaneous admit+settle at `CNT_MAX` clamped debt before subtracting (`MOSAIC_OWNER_MUTANT_SAT_LOSS`); (b) late admit arriving during `S_ACK` published `owner_gen` with unsettled old-owner debt (`MOSAIC_OWNER_MUTANT_ACK_LATE_PUBLISH`). Added explicit simultaneous up/down handling and `!next_drained_c` bounce back to `S_DRAIN`. | [`formal/owner_fsm.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/owner_fsm.sby) (`PASS`), `tb_owner_fsm.cpp` |
| 5 | `f8e33378` | [`mosaic_vec_alu.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/core/mosaic_vec_alu.sv), [`mosaic_cache.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/core/mosaic_cache.sv) | Yosys elaboration failures on `width_mask(...)[63:0]` call part-selects, uninitialized `hi128`/`lo128` latches, and `int'(...)` signed bit-slicing in `mosaic_cache`. Added `width_mask64` helper + explicit zero initialization (`mosaic_vec_alu`) and `typedef int unsigned cache_uint_t` (`mosaic_cache`). | Yosys elaboration inside formal `sby` flows |
| 6 | `621b808f` | [`mosaic_coherence_dir.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/core/mosaic_coherence_dir.sv) | Fixed `return res` -> `apply_wstrb = res` for Yosys compatibility, added `llb_inv_valid_o`/`llb_inv_addr_o` invalidations on cold-miss and hit memory-modifying ops (including `OP_DMA_WRITE`), and preserved monotonic `line_version_q + 16'd1` across cold slot reuse. | [`formal/coherence_swmr.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/coherence_swmr.sby) (`PASS`), `MOSAIC_COH_MUTANT_DMA_NO_INV` |

*Note (Wave 3C)*: [`sim/unit/tb_csr_h.cpp`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/sim/unit/tb_csr_h.cpp) was also updated so `Require()` registers every passing assertion with `mosaic::Reporter::Check(true, where)`, raising reported `hypervisor.csr_block` checks from `1` to `1,409` real checks and passing `M53 (H)` honestly without editing counts manually.

---

## 3. Delivered Wave 2–4 Hardware Modules & Unit Verification (`p0` / `p1`)

All **18** new unit cases are registered in [`tests/unit/registry.json`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/tests/unit/registry.json) and mapped into [`config/status/implementation_status.json`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/config/status/implementation_status.json). Every case executed under `tools/run_unit.py --profile p0` with `PASS` and `0` failures:

| Domain | Module (LOC) | Case ID (`Task`) | Observed Result (`p0`, `0` failures) |
|---|---|---|---|
| Execution Fabric (`B1`) | `mosaic_lt_classifier.sv` (`395`) | `ef.lt_classifier` (`I-030`) | `PASS checks=23 cycles=49` |
| Execution Fabric (`B1`) | `mosaic_tile_rc.sv` (`486`) | `ef.tile_rc` (`I-025`) | `PASS checks=60 cycles=100` |
| Execution Fabric (`B1`) | `mosaic_dataflow_fusion.sv` (`803`) | `ef.dataflow_fusion` (`I-027`) | `PASS checks=52 cycles=42` |
| Memory Preview (`B2`) | `mosaic_mpp_gate.sv` (`828`) | `mp.mpp_gate` (`I-046`) | `PASS checks=58 cycles=40` |
| Memory Preview (`B2`) | `mosaic_imc.sv` (`910`) | `mp.imc_qos` (`I-043`) | `PASS checks=224 cycles=53` |
| Memory Preview (`B2`) | `mosaic_preview_token.sv` (`471`) | `mp.preview_token` (`I-035`) | `PASS checks=86 cycles=33` |
| Memory Preview (`B2`) | `mosaic_tile_l0.sv` (`437`) | `mp.tile_l0` (`I-060`) | `PASS checks=37 cycles=35` |
| Runahead / Vector / Control (`B3/B4`) | `mosaic_shadow_dvr.sv` (`642`) | `vx.shadow_dvr` (`I-063`) | `PASS checks=676 cycles=110` |
| Runahead / Vector / Control (`B3/B4`) | `mosaic_vec_rep.sv` (`537`) | `vx.vec_rep` (`I-053`) | `PASS checks=4819 cycles=249` |
| Runahead / Vector / Control (`B3/B4`) | `mosaic_bottleneck_ctrl.sv` (`668`) | `vx.bottleneck_ctrl` (`I-071`) | `PASS checks=4470 cycles=738` |
| Core Unconv Integration | `mosaic_core.sv` (`B0..B4`) | `unconv.core_ablation` (`V-076`) | `PASS checks=120` (`workloads=6`, see [ablation report](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/results/reports/unconventional-ablation-b0-b4.md)) |
| Core Unconv Safety | `mosaic_core.sv` (`B0..B4`) | `unconv.core_safety` (`I-035`) | `PASS checks=16 failed=0` |
| I-Cache / LoomRV / SMP SoC | `mosaic_icache.sv` (`433`) | `mem.icache_post_mmu` (`I-042`) | `PASS checks=30 cycles=246` |
| I-Cache / LoomRV / SMP SoC | `mosaic_accel_port.sv` (`368`) | `soc.loomrv_accel_port` (`I-047`) | `PASS checks=45 cycles=36` |
| I-Cache / LoomRV / SMP SoC | `mosaic_system_top.sv` (`2057`) | `soc.system_coherence_smp` (`I-065`) | `p0`: `PASS checks=3 ext=0` (`cyc=8367/8509`); `p1`: `PASS checks=3 ext=1` (`sc=1/1`, `ext_inv=1`) |
| I-Cache / LoomRV / SMP SoC | `mosaic_system_top.sv` (`2057`) | `soc.system_loomrv_accel` (`I-076`) | `p0`: `PASS checks=3 ext=0` (`dma_wr=7`, `reshape_gen=1`); `p1`: `PASS checks=4 ext=1` (`res_inval=1`, `sc_fail=1`) |
| Chimera v0.3 L1 Frontend | `mosaic_chimera_{parsevm,cbc,microvm,ctrl,top}.sv` (`3634`) | `chimera.core_units` (`I-009`) | `PASS checks=51 cycles=459` |
| Chimera v0.3 L1 Frontend | `mosaic_chimera_*` | `chimera.dual_isa_mvp` (`I-010`) | `PASS checks=69 cycles=62888` |

---

## 4. Formal Verification Results (All 10 `.sby` Proofs Verified)

Every `.sby` specification in `formal/` was executed directly via `sby -f` and exited cleanly with `DONE (PASS, rc=0)`:

| Formal Proof | Engine / Mode / Depth | Verified Invariants |
|---|---|---|
| [`formal/accel_guard.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/accel_guard.sby) | `prove`, `depth 16`, `smtbmc --nopresat z3` | Epoch/hart match on accepted & forwarded commands, `active_tickets_o <= 8`, `reshape_state_o <= RS_INSTALL`, zero live tickets during `RS_EXPORT..RS_INSTALL`, `coh_req_op_o == 3'd3`. |
| [`formal/chimera_invariants.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/chimera_invariants.sby) | `prove`, `depth 16`, `smtbmc --nopresat z3` | MicroVM commit authorization / zero partial commit on fault, CBC invalidation isolation, ctrl quiesce-before-epoch bump, ParseVM bounded step caps (`128` full, `8` small). |
| [`formal/coherence_swmr.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/coherence_swmr.sby) | `bmc`, `depth 10`, `smtbmc z3` | SWMR exclusivity (`resp_sharers_o != 2'b11`), monotonic directory `resp_version_o`, mandatory `llb_inv_valid_o` on `OP_DMA_WRITE` and coherent writes. |
| [`formal/dataflow_fusion.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/dataflow_fusion.sby) | `prove`, `depth 16`, `smtbmc --nopresat z3` | Distinct per-member ROB identities, intermediate value preservation, non-atomic packet exclusion. |
| [`formal/imc_qos.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/imc_qos.sby) | `prove`, `depth 16`, `smtbmc z3` | MSHR state bounds (`<= 2`), zero-waiter conservation across idle/issued MSHRs, demand priority preservation. |
| [`formal/mpp_security.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/mpp_security.sby) | `prove`, `depth 12`, `smtbmc --nopresat z3` | `ptw_trigger_o == 0`, `ad_update_o == 0`, zero `preview_req_valid_o` on MMIO or failing checks, canonical output VA. |
| [`formal/owner_fsm.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/owner_fsm.sby) | `prove`, `depth 16`, `smtbmc --nopresat z3` | Zero `uop`/`res`/`crd` debt when `S_PUBLISH` asserts, no early publish in `S_ACK`, simultaneous admit+settle invariance at `CNT_MAX`. |
| [`formal/ptw_cancel.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/ptw_cancel.sby) | `bmc`, `depth 16`, `smtbmc --nopresat z3` | `pte_req_valid_o` persistence until `pte_req_ready_i`, `cancel_pending_q` drain of in-flight PTE response with `!xl_rsp_valid_o`. |
| [`formal/shadow_isolation.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/shadow_isolation.sby) | `prove`, `depth 16`, `smtbmc --nopresat z3` | Zero architectural PRF/store/trap outputs (`o_arch_wr_en_o == 0`, `o_store_req_o == 0`, `o_arch_trap_o == 0`), `o_pending_credits_o <= 8`, zero prefetch under `spec_off_i`. |
| [`formal/tile_rc.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/tile_rc.sby) | `prove`, `depth 16`, `smtbmc --nopresat z3` | `{hart, prf_tag, prf_gen, owner_gen}` match on hit and drain gating (`!o_drain_ready_o`) when unacknowledged entries remain. |

---

## 5. Active Negative-Control Mutants in Wave 2–4 Modules

Each new hardware engine ships negative-control `` `ifdef MOSAIC_*_MUTANT_* `` defect hooks verified against testbenches/formal checks:
- **Execution Fabric**: `MOSAIC_LT_MUTANT_{BYPASS_CAP,STALE_PROV,NO_ESCAPE}`, `MOSAIC_RC_MUTANT_{IGNORE_GEN,DROP_UNDURABLE}`, `MOSAIC_FUSION_MUTANT_{EARLY_STORE,DROP_MIDVAL,ATOMIC_UPGRADE,MERGE_ROB}`.
- **Memory Preview**: `MOSAIC_MPP_MUTANT_{ALLOW_MMIO,LAUNCH_PTW,IGNORE_PERM}`, `MOSAIC_IMC_MUTANT_{STARVE_DEMAND,VA_MERGE,DROP_WAITER}`, `MOSAIC_TOK_MUTANT_{TAG_ONLY,SKIP_SQ_CHECK}`, `MOSAIC_L0_MUTANT_{IGNORE_INV,STALE_VER}`.
- **Runahead / VecRep / Bottleneck**: `MOSAIC_SHADOW_MUTANT_{IGNORE_POISON,ARCH_WRITE,ALLOW_STORE}`, `MOSAIC_VREP_MUTANT_{SEW_WRAP,SAMPLE_ONLY,DROP_OLD_DEST}`, `MOSAIC_BCTRL_MUTANT_{UNWIRED_CTR,NO_COOLDOWN,EARLY_PUBLISH}`.
- **I-Cache / Coherence / SoC**: `MOSAIC_ICACHE_MUTANT_STALE_FENCEI`, `MOSAIC_COH_MUTANT_{DMA_NO_INV,SKIP_INV_ACK,STALE_DIRTY}`, `MOSAIC_ACCEL_MUTANT_{STALE_EPOCH,CREDIT_LEAK}`, `MOSAIC_SYS_MUTANT_NO_COH_SNOOP`.
- **Chimera**: `MOSAIC_CHIMERA_MUTANT_{NO_STEP_CAP,IGNORE_MODE,CBC_SKIP_PERM,CBC_STALE_PAGE,PARTIAL_COMMIT,SPEC_MMIO,BAD_ACTIVATE}`.

---

## 6. Explicitly Deferred Post-Baseline Items & Non-Claims

Per [`docs/stage-3-memory-system.md`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/docs/stage-3-memory-system.md) §8.8, [`docs/stage-5-multihart-aggregation.md`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/docs/stage-5-multihart-aggregation.md) §8.2, [`docs/validation-plan.md`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/docs/validation-plan.md) §10.3, and [`results/reports/chimera-v0.3-architecture-evolution.md`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/results/reports/chimera-v0.3-architecture-evolution.md):
1. **`MP-07` (Optional Store Ownership / RFO Preparation)** — **BLOCKED / Deferred**: No speculative store ownership or RFO requests are emitted by `mosaic_core`; MPP/IMC operates strictly read-only (`preview-only`).
2. **`MP-08` (Early Consume / Value-Availability Speculation)** — **BLOCKED / Deferred**: Real AGU, LSQ forwarding, Sv39/PMP/PMA, and Tile-L0 freshness still gate architectural consumption; no speculative value wakeup occurs.
3. **`VX-04.dual` (Selective Alternate Branch Path Execution)** — **BLOCKED / Deferred**: Not wired into fetch/rename/recovery.
4. **`VX-04.value` (Arbitrary Load Value Prediction)** — **BLOCKED / Deferred**: No transitive dependent speculative value replay path exists.
5. **Project Chimera v0.3 Explicit Non-Claims**: L1 MVP does not implement or claim IEEE-754 F/D/x87, RVV/AVX vector decode, intra-frontend hardware coherence across harts, OS page-table walking/privilege-ring CSR traps, `MOSAIC_CHIMERA_MUTANT_NO_STEP_CAP` detection under `tb_chimera_dual_isa` (covered instead by `chimera.core_units` and `chimera_invariants.sby`), or full Linux/SPEC ISA completeness.
6. **Physical Flow (Stages 7–8)**: FPGA post-route Fmax/WNS/LUT/BRAM/URAM and ASIC cell area/PVT power remain **UNMEASURED** in this non-physical workspace.
