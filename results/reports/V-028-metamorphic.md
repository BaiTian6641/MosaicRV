# V-028 — Metamorphic Comparison Across `fixed`/`local`/`remote`/`reconfigured` Schedules (`metamorphic-v1`)

## 1. Scope and Specification Alignment
Work package **V-028** (`docs/validation-plan.md` §4 & §5) requires executing all **64 deterministic programs** of the `metamorphic-v1` finite corpus (`tests/programs/p0_finite/generated/meta/manifest.json`) across **4 distinct execution-topology schedules**:
1. **`fixed` (`fab_dyn_i = 0, fab_sched_mode_i = 2'd0`)**: Static affinity-alternating cluster steering (`mosaic_dispatch.sv` alternates target cluster on each insert; `mosaic_steering.sv` routes statically to the affinity cluster).
2. **`local` (`fab_dyn_i = 1, fab_sched_mode_i = 2'd1`)**: Dynamic producer-locality-guided steering (`mosaic_steering.sv` selects the producer's home cluster when capacity is available and falls back on congestion).
3. **`remote` (`fab_dyn_i = 1, fab_sched_mode_i = 2'd2`)**: Dynamic anti-affinity / remote cluster steering (`mosaic_dispatch.sv` inverts the producer-locality hint `~s1_home_cluster_c`, forcing cross-cluster remote routing and exercising cross-cluster writeback and bypass).
4. **`reconfigured` (`fab_dyn_i = 1, fab_sched_mode_i = 2'd3`)**: Dynamic runtime schedule reconfiguration (`mosaic_dispatch.sv` toggles between `local` and `remote` steering every 16 inserts via `reconfig_ctr_q[4]`, incrementing `o_fab_reconfig_ctr_o` on each phase transition).

Across all $64 \times 4 = 256$ runs on the integrated out-of-order `mosaic_core`:
- Architectural retire streams (`PC`, `rd`, `value`, `kind`, `cause`) must be **byte-for-byte identical** across all 4 schedules for every program (`CheckMetaRetireStreamEq`).
- Every run must independently satisfy the host-oracle golden specification (`TOHOST == 1`, 4-word signature, final memory bytes, instruction-class counts, MMIO transaction log, and trap handler events).
- Microarchitectural topology metrics must demonstrably differ across schedules: `local` vs. `remote` cluster execution counts (`c0_alu_counter`, `c1_alu_counter`, `c0_br_counter`, `c1_br_counter`) and locality grant counts (`fab_reason_counter`) differ on every program, and `reconfigured` records positive reconfiguration transitions (`reconfigs = 135..136` per program).

## 2. RTL and Testbench Implementation
- **[rtl/core/mosaic_dispatch.sv](file:///Users/flare/MosaicRV/rtl/core/mosaic_dispatch.sv)**:
  - Added `input logic [1:0] i_fab_sched_mode_i` and `output logic [31:0] o_fab_reconfig_ctr_o`.
  - Implemented 4-mode schedule selection (`eff_dyn_c`, `force_remote_c`) and a 16-insert reconfiguration counter (`reconfig_ctr_q`, `reconfig_phase_q`) that counts active topology transitions on `o_fab_reconfig_ctr_o`.
- **[rtl/core/mosaic_core.sv](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv)**, **[rtl/core/mosaic_multihart.sv](file:///Users/flare/MosaicRV/rtl/core/mosaic_multihart.sv)**, **[sim/tb/mosaic_core_tb.sv](file:///Users/flare/MosaicRV/sim/tb/mosaic_core_tb.sv)**, **[sim/tb/mosaic_dispatch_tb.sv](file:///Users/flare/MosaicRV/sim/tb/mosaic_dispatch_tb.sv)**:
  - Plumbed `fab_sched_mode_i` and `o_fab_reconfig_ctr_o` through the single-hart core, multi-hart wrapper, and Verilator testbench tops while maintaining 100% Verilator lint cleanliness (`73/73` files clean).
- **[sim/unit/tb_core_finite.cpp](file:///Users/flare/MosaicRV/sim/unit/tb_core_finite.cpp)**:
  - Added `CASE=p0.finite_metamorphic` driving all 64 `meta` programs across all 4 schedule modes (`256` runs total).
  - Verified `CheckCommon`, `CheckCounts`, `CheckTxnLog`, `handler_events`, `CheckMetaRetireStreamEq`, and schedule distinctness (`local_vs_remote_diff` and `outs[3].fab_reconfig_counter > 0`).
- **[tests/unit/registry.json](file:///Users/flare/MosaicRV/tests/unit/registry.json)** & **[tests/suites/registry.json](file:///Users/flare/MosaicRV/tests/suites/registry.json)**:
  - Registered unit case `p0.finite_metamorphic` (`task: "V-028"`) and finite verification suite `metamorphic-v1`.

## 3. Verification Evidence
Executed from a clean build via both the unit runner and the suite verifier:
```sh
python3 tools/run_unit.py --profile p0 --case p0.finite_metamorphic
python3 tools/verify.py --profile p0 --suite metamorphic-v1 --seed 1
```
- **Unit result**: [results/unit/p0.finite_metamorphic/result.json](file:///Users/flare/MosaicRV/results/unit/p0.finite_metamorphic/result.json) — `verdict: "PASS"`, `64/64 meta instances reached TOHOST == 1 with the declared events, bytes and bins` (`256` total core runs).
- **Suite manifest**: [results/suites/metamorphic-v1/manifest.json](file:///Users/flare/MosaicRV/results/suites/metamorphic-v1/manifest.json) — `verdict: "PASS"`.
- Sample per-program cycle and reconfiguration observations from [results/unit/p0.finite_metamorphic/run.log](file:///Users/flare/MosaicRV/results/unit/p0.finite_metamorphic/run.log):
  - `meta.01.alu_orbit`: `fixed=4747 local=4629 remote=4753 reconf=4630 (reconfigs=136)`
  - `meta.07.div_windmill`: `fixed=4765 local=4643 remote=4767 reconf=4644 (reconfigs=136)`
  - `meta.34.matrix_mesa`: `fixed=4760 local=4642 remote=4765 reconf=4643 (reconfigs=136)`
  - `meta.64.close_clef`: `fixed=4762 local=4641 remote=4766 reconf=4642 (reconfigs=136)`
