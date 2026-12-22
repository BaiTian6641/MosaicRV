# MosaicRV Historical Archive (`archive/`)

This directory isolates retired Gen-1/v2/v2.5 prototypes, superseded design drafts, legacy simulation harnesses, and compact historical reports so that the active W4 Chimera-Omni v3.1 production tree stays clean, shallow, and fast to navigate.

## Directory Layout

| Directory / File | Contents | Policy |
|---|---|---|
| `archive/rtl_legacy_chimera/` | 16 retired Gen-1/v2/v2.5 Chimera & legacy RTL files (`mosaic_chimera_parsevm.sv`, `mosaic_chimera_emitter.sv`, `mosaic_chimera_v2_fe.sv`, `mosaic_chimera_v25_fe.sv`, `mosaic_chimera_microvm.sv`, `mosaic_chimera_cbc.sv`, `mosaic_chimera_ctrl.sv`, `mosaic_chimera_emit_policy.svh`, `mosaic_chimera_peephole.sv`, `mosaic_chimera_pod_fe.sv`, `mosaic_chimera_top.sv`, `mosaic_chimera_complex.sv`, `mosaic_chimera_vm_fetch.sv`, `mosaic_core_chimera_legacy_fe.sv`, `mosaic_core_unconv_legacy.sv`, `mosaic_pod_legacy_engine.sv`). | Not active under default `CHIMERA_V31_FE_EN=1, LEGACY_PVM_FE_EN=0, GENERATE_UNCONV=0, TRUE_POD_EN=1`. Included via `rtl/w4_v31_legacy_compat.f` / `rtl/w4_v31_legacy_vlib.f` for `-GLEGACY_PVM_FE_EN=1`, `-GGENERATE_UNCONV=1`, and `-GTRUE_POD_EN=0` regression compatibility. Continues to satisfy `R01 == 0`. |
| `archive/sim_prototypes/` | 71 Wave 1..27 / v1 / v2 / v2.5 standalone prototype testbenches and `wave17_stress/` benchmark sources. | Preserved for historical reference; active W4 v3.1 and cluster/OS testbenches live under `sim/tb/w4_v31/`. |
| `archive/docs_history/` | 21 early September 2026 planning drafts (`stage-0..10`, `architecture-review.md`, `implementation-plan.md`, etc.) and 4 root research notes. | Replaced by current engineering docs in `docs/` (`ARCHITECTURE_W4_V31.md`, `ARCHITECTURE_W15_V56.md`, `DIRECTORY_AND_BRANCH_GUIDE.md`, `VERIFICATION_AND_FPGA_GUIDE.md`) and root `README.md`. |
| `archive/results_history/` | Compact historical wave reports, `PROGRESS.md`, `REVISION.md`, and early `p0/p1/p2/v004` JSON artifacts (~8.5 MiB). | Active canonical signoff ledgers live in `results/signoff/`. |
| `archive/tag_historical_milestones.sh` | Non-destructive annotated Git tag generator (`--dry-run` default, `--apply` local-only) pinning all certified W4 and W1.5 milestone SHAs. | Never deletes branches or pushes automatically. |

## Recovery of Removed Raw v0.43 Bring-Up Trace Dumps (Option A)

During repository consolidation (`release/w4-v3.1-unified`), `2.79 GiB` (`3,691` files) of duplicated raw v0.43/bring-up `events.txt`, `capture.json`, and `.elf` dumps under `results/unit/`, `results/suites/`, `results/reference/`, `results/replays/`, `results/controls/`, and `results/v043/` were removed from `HEAD` to reduce fresh checkout size from `2.90 GiB` to `~120 MiB` (24x smaller). All of those historical dumps remain 100% preserved in Git history and can be inspected or extracted at any time from commit `46a84965` (tagged `archive/w4-v3.1-core-unified`):

```bash
git ls-tree -r --name-only 46a84965 -- results/unit results/suites results/reference
git show 46a84965:results/v043/suite_manifest.json
```
