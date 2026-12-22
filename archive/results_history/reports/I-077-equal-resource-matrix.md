# I-077 — Equal-Resource Fixed/Dynamic Experiment Matrix (`CASE=perf.equal_resource_compare`)

## Summary
- **Work Package:** `I-077`
- **Registered Case:** `perf.equal_resource_compare` (`p1`, `p2`)
- **RTL & Harness:** [`rtl/core/mosaic_core.sv`](file:///Users/flare/MosaicRV/rtl/core/mosaic_core.sv), [`sim/unit/tb_core_perf.cpp`](file:///Users/flare/MosaicRV/sim/unit/tb_core_perf.cpp), [`tools/run_perf_controls.py`](file:///Users/flare/MosaicRV/tools/run_perf_controls.py)
- **Verdict:** **PASS** on both `p1` (singleton vector pool `lanes=1`) and `p2` (8-lane vector pool `lanes=8`), with all 3 negative controls (`MOSAIC_PERF_MUTANT_RESOURCE_DRIFT`, `MOSAIC_PERF_MUTANT_ARCH_DRIFT`, `MOSAIC_FAB_MUTANT_NO_DELTA`) mutating the binary, exiting `1`, and naming the exact check they break.

## Experiment Matrix (14 Workloads × 7 Single-Variable Configurations = 98 Cells)

All 98 cells run on the identical elaborated core per profile (`rob=64 iq=8 prf=96 banks=4 clusters=2 l1=64B/32sets/4way vlenb=16`, with `lanes=1 reset=1` on `p1` and `lanes=8 reset=8` on `p2`). Because physical FPGA/ASIC synthesis is deferred (`H-001`..`H-051`), physical synthesis columns are explicitly reported as `UNAVAILABLE (no physical synthesis)` rather than fabricated.

| Workload ID | Harness Name | Signature Word 0 | `baseline` Cycles (IPC) | `+steering` Cycles ($\Delta$) | `+locality` Cycles ($\Delta$) | `+prefetch` Cycles ($\Delta$) | `+both` Cycles ($\Delta$) | `+coalescing` Cycles ($\Delta$) | `+lanequota` Cycles ($\Delta$) | `actual_clock` / `useful_work_per_second` / `LUT` / `BRAM` |
|---|---|---|---|---|---|---|---|---|---|---|
| `ALU_CHAIN` | `alu_chain` | `0x0000084000000480` | `3860` (`0.138`) | `3860` (`0`, `grants=493`) | `3860` (`0`) | `3860` (`0`) | `3860` (`0`) | `3860` (`0`) | `3860` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `stream` | `stream` | `0x0000000000000398` | `3747` (`0.096`) | `3740` (`-7`, `grants=258`) | `3747` (`0`) | `3747` (`0`, `dmem=+104`, `pf=0/13 useful`) | `3456` (`-291`, `pf=13/13 useful`) | `3747` (`0`) | `3747` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `vec_stream` | `vec_stream` | `0x0000000000000008` | `1477` (`0.044`) | `1477` (`0`, `grants=56`) | `1477` (`0`) | `1477` (`0`) | `1477` (`0`) | `1462` (`-15`, `merged=6`) | `1477` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `pair_burst` | `pair_burst` | `0x000000a46547ce31` | `2782` (`0.036`) | `2780` (`-2`, `grants=95`) | `2782` (`0`) | `2782` (`0`) | `2782` (`0`) | `2782` (`0`) | `2782` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `ILP_8` | `ILP_8` | `0xffffffffffffff38` | `2575` (`0.119`) | `2575` (`0`, `grants=308`) | `2575` (`0`) | `2575` (`0`) | `2575` (`0`) | `2575` (`0`) | `2575` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `WB_COLLISION` | `WB_COLLISION` | `0x02116545850051e4` | `3360` (`0.081`) | `3347` (`-13`, `grants=272`) | `3360` (`0`) | `3360` (`0`) | `3360` (`0`) | `3360` (`0`) | `3360` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `BANK_CONFLICT` | `BANK_CONFLICT` | `0x0000000000018761` | `2331` (`0.107`) | `2331` (`0`, `grants=275`) | `2331` (`0`) | `2331` (`0`) | `2331` (`0`) | `2331` (`0`) | `2331` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `REMOTE_CHAIN` | `REMOTE_CHAIN` | `0x0006ed7862b33335` | `3015` (`0.065`) | `3012` (`-3`, `grants=193`) | `3015` (`0`) | `3015` (`0`) | `3015` (`0`) | `3015` (`0`) | `3015` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `LOAD_MLP_1` | `LOAD_MLP_1` | `0x00000000000000c8` | `1452` (`0.065`) | `1452` (`0`, `grants=85`) | `1452` (`0`) | `1452` (`0`) | `1452` (`0`) | `1452` (`0`) | `1452` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `LOAD_MLP_2` | `LOAD_MLP_2` | `0xffffffffffffff64` | `1523` (`0.072`) | `1523` (`0`, `grants=93`) | `1523` (`0`) | `1523` (`0`) | `1523` (`0`) | `1523` (`0`) | `1523` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `LOAD_MLP_4` | `LOAD_MLP_4` | `0xfffffffffffffedc` | `1703` (`0.083`) | `1702` (`-1`, `grants=111`) | `1703` (`0`) | `1703` (`0`) | `1703` (`0`) | `1703` (`0`) | `1703` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `LOAD_MLP_8` | `LOAD_MLP_8` | `0xfffffffffffffdcc` | `2065` (`0.100`) | `2064` (`-1`, `grants=160`) | `2065` (`0`) | `2065` (`0`) | `2065` (`0`) | `2065` (`0`) | `2065` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `LOAD_MLP_16` | `LOAD_MLP_16` | `0xfffffffffffffbac` | `2789` (`0.120`) | `2788` (`-1`, `grants=209`) | `2789` (`0`) | `2789` (`0`) | `2789` (`0`) | `2789` (`0`) | `2789` (`0`) | `UNAVAILABLE (no physical synthesis)` |
| `BRANCH_RANDOM` | `BRANCH_RANDOM` | `0xb85c0feef151fad6` | `3551` (`0.110`) | `3551` (`0`, `grants=415`) | `3551` (`0`) | `3551` (`0`) | `3551` (`0`) | `3551` (`0`) | `3551` (`0`) | `UNAVAILABLE (no physical synthesis)` |

## Generated Artifacts & Replay Manifests
- `build/p1/perf_controls/out-shipping/experiment_matrix.json`
- `build/p1/perf_controls/out-shipping/replay_manifest.json`
- `build/p2/perf_controls/out-shipping/experiment_matrix.json`
- `build/p2/perf_controls/out-shipping/replay_manifest.json`

## Negative Controls (`tools/run_perf_controls.py`)

| Mutant Define | Kind | Shipping vs Mutant SHA-256 (`p1`) | Exit Code | First Failure Caught |
|---|---|---|---|---|
| `MOSAIC_PERF_MUTANT_RESOURCE_DRIFT` | `driver` | `045d3ad1...` vs `f975cc96...` | `1` | `CHECK FAILED: every configuration runs on the same resources: +steering on alu_chain reads back the same ROB/IQ/PRF/L1/lane geometry` |
| `MOSAIC_PERF_MUTANT_ARCH_DRIFT` | `driver` | `045d3ad1...` vs `95e9b91b...` | `1` | `CHECK FAILED: +steering on alu_chain: retires the same architecture as the baseline, field by field through the park` |
| `MOSAIC_FAB_MUTANT_NO_DELTA` | `rtl` | `045d3ad1...` vs `6fdf64d0...` | `1` | `CHECK FAILED: +steering actually engaged: the steering variable did work on alu_chain (fabric grants=0)` |
