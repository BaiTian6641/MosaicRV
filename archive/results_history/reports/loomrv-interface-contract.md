# LoomRV / MosaicRV SoC Interface Contract & System Comparison

## 1. Scope & Verified Artifacts

This document specifies the RTL contract between the 2-hart coherent `mosaic_system_top` SoC wrapper, `mosaic_accel_port` heterogeneous accelerator bridge, and `mosaic_coherence_dir` coherence directory, and compares that contract factually against the external LoomRV reference tree at `/Users/flare/Downloads/fpga_accelerator` and the pre-Wave baseline commit `dd216720` (`2026-10-02 22:41:55 -0500`, 61 commits prior to `25dc2339` and 71 commits prior to `9af85c5b`).

Observed source files:
- [`rtl/soc/mosaic_accel_port.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/soc/mosaic_accel_port.sv) (368 lines)
- [`rtl/soc/mosaic_system_top.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/soc/mosaic_system_top.sv) (2057 lines)
- [`rtl/core/mosaic_coherence_dir.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/core/mosaic_coherence_dir.sv)
- [`formal/accel_guard.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/accel_guard.sby) & [`formal/coherence_swmr.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/coherence_swmr.sby)
- [`sim/unit/tb_accel_port.cpp`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/sim/unit/tb_accel_port.cpp), [`sim/unit/tb_system_loomrv_accel.cpp`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/sim/unit/tb_system_loomrv_accel.cpp), [`sim/unit/tb_system_coherence_smp.cpp`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/sim/unit/tb_system_coherence_smp.cpp)

---

## 2. `mosaic_accel_port` Pinout & Protocol Contract

### 2.1 Parameters
Default parameterization in [`mosaic_accel_port.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/soc/mosaic_accel_port.sv#L23-L31):
- `HART_W = 2`, `EPOCH_W = 16`, `MAX_CREDITS = 8`, `TARGET_W = 4`, `OPCODE_W = 8`, `ADDR_WIDTH = 64`, `DATA_WIDTH = 64` (compile-time elaboration check `g_bad_credits` enforces `MAX_CREDITS >= 1`).
- Derived widths: `CREDIT_W = $clog2(MAX_CREDITS + 1)` (`4` bits for `8` credits), `TICKET_W = $clog2(MAX_CREDITS)` (`3` bits for `8` slots).

### 2.2 Signal Groups

| Group | Direction | Signals | Contract |
|---|---|---|---|
| Control & Ceiling | `in` | `clk`, `rst_n` (active-low sync reset), `max_credits_i [CREDIT_W-1:0]` | `eff_max_credits_c = min(max_credits_i, MAX_CREDITS)`; reset binds `owner_hart_q = 0`, `owner_epoch_q = 0`, `active_tickets_q = 0`. |
| Command Ingress | `in` / `out` | `cmd_valid_i`, `cmd_ready_o`, `cmd_hart_i [1:0]`, `cmd_epoch_i [15:0]`, `cmd_opcode_i [7:0]`, `cmd_ext_amo_i`, `cmd_addr_i [63:0]`, `cmd_arg_i [63:0]`, `cmd_reject_o` | Combinational guard `dispatch_ok_c` requires `cmd_hart_i == owner_hart_q`, `cmd_epoch_i == owner_epoch_q`, `active_tickets_q < eff_max_credits_c`, `!reshape_blocking_c`, and free bit in `ticket_busy_q`. Wrong hart or stale epoch asserts `reject_c`, raises `cmd_ready_o = 1` to sink the beat, pulses `cmd_reject_o` on next clock, and increments `reject_epoch_ctr_o` with zero downstream dispatch. |
| Accelerator Egress | `out` / `in` | `ext_cmd_valid_o`, `ext_cmd_ready_i`, `ext_cmd_hart_o`, `ext_cmd_epoch_o`, `ext_cmd_ticket_o`, `ext_cmd_opcode_o`, `ext_cmd_amo_o`, `ext_cmd_addr_o`, `ext_cmd_arg_o` | Forwards latched owner hart (`owner_hart_q`), live epoch (`owner_epoch_q`), lowest free ticket ID (`alloc_slot_c`), opcode, `EXTERNAL_ATOMICS` flag (`ext_cmd_amo_o = cmd_ext_amo_i`), address, and argument. |
| Completion Return | `in` / `out` | `done_valid_i`, `done_ready_o` (tied `1'b1`), `done_epoch_i`, `done_ticket_i` | Retires `ticket_busy_q[done_slot_c]` strictly when `done_epoch_i == owner_epoch_q && ticket_busy_q[done_ticket_i] && active_tickets_q > 0`. Stale-epoch or inactive-slot completions are consumed (`done_ready_o = 1`) without corrupting live credits and increment `stale_done_ctr_o`. Simultaneous `alloc_fire_c && done_fire_c` holds `active_tickets_q` invariant. |
| Quiescent Reshape | `in` / `out` | `reshape_req_i`, `reshape_ready_o`, `reshape_new_hart_i`, `reshape_target_mask_i`, `reshape_export_req_o/ack_i`, `reshape_scrub_req_o/ack_i`, `reshape_import_req_o/ack_i`, `reshape_state_o [2:0]`, `reshape_gen_o [31:0]`, `reshape_active_mask_o [3:0]`, `reshape_done_o` | 6-state FSM: `RS_IDLE (0) -> RS_DRAIN (1) -> RS_EXPORT (2) -> RS_SCRUB (3) -> RS_IMPORT (4) -> RS_INSTALL (5) -> RS_IDLE (0)`. Closes `dispatch_ok_c` on the cycle `reshape_req_i && !ext_stalled_q` is asserted (`reshape_blocking_c`), drains until `active_tickets_q == 0` in `RS_DRAIN`, runs sequential export/scrub/import barriers, then atomically commits `owner_hart_q`, `owner_epoch_q + 1`, `active_mask_q`, and `reshape_gen_q + 1` in `RS_INSTALL` with 1-cycle `reshape_done_o` pulse. |
| Coherent DMA Ingress | `in` / `out` | `dma_wr_valid_i`, `dma_wr_ready_o`, `dma_wr_addr_i`, `dma_wr_data_i`, `dma_wr_wstrb_i`, `dma_wr_ack_o` <-> `coh_req_*`, `coh_resp_valid_i` | Translates external accelerator DMA writes directly to `coh_req_op_o = COH_OP_DMA_WRITE (3'd3)` with `coh_req_hart_o = owner_hart_q[0]` toward `mosaic_system_top` / `mosaic_coherence_dir`. Increments `dma_wr_ctr_o` on `coh_req_valid_o && coh_req_ready_i`. |
| Observability | `out` | `owner_hart_o`, `owner_epoch_o`, `active_tickets_o`, `cmd_accept_ctr_o`, `reject_epoch_ctr_o`, `stale_done_ctr_o`, `dma_wr_ctr_o` | Exposed verbatim on `mosaic_system_top` with `o_accel_*` prefix. |

---

## 3. `mosaic_system_top` Integration, Coherence & `EXTERNAL_ATOMICS`

[`mosaic_system_top.sv`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/rtl/soc/mosaic_system_top.sv) wraps two RVA23-configured `mosaic_core` instances (`HART_ID=0, 1`), independent instruction cache adapters (`mosaic_icache`), a shared `mosaic_coherence_dir`, `mosaic_accel_port`, and `mosaic_soc`:

1. **Unified 4-Source Data Sequencer (`DM_IDLE`..`DM_DELIVER`)**:
   - Round-robin arbitration (`dm_rr_q`) across `SRC_HOST (0)`, `SRC_DMA (1)`, `SRC_H0 (2)`, and `SRC_H1 (3)` (with `h0`/`h1` gated by `hart_en_i[1:0]`).
   - **RMW `amo_lock_q` Serialization**: When a hart completes Beat 1 (read, `dm_lat_amo_q && !dm_lat_we_q && !m0_rsp_fault`) of an atomic RMW, `amo_lock_q` blocks `SRC_HOST`, `SRC_DMA`, and the peer hart from entering `DM_COH_REQ`/`DM_SOC_REQ` until Beat 2 commits (or a 32-cycle `amo_lock_timer_q` failsafe expires).
   - **Directory Coherence & Cache/LLB/Tile-L0/LR Snoop Forwarding**: RAM requests (`is_ram_addr`) from `SRC_DMA`, `SRC_H0`, or `SRC_H1` traverse `DM_COH_REQ` -> `DM_COH_WAIT` before accessing `mosaic_soc` `m0`. During `DM_COH_WAIT`, `coh_snoop_inv_valid` and `coh_llb_inv_valid` (including on `COH_OP_DMA_WR` / `OP_DMA_WRITE = 3'd3` for `dm_lat_src_q == SRC_DMA`) drive `h0_ext_write_valid/addr/bytes` and `h1_ext_write_valid/addr/bytes` into both cores, invalidating L1 D-cache, LLB, Tile-L0, and LR/SC reservations.
   - **SoC Structural Hazard Guard**: `soc_any_dlv_c` prevents `m0` and `m1` request handshakes in any cycle where either `m0` or `m1` retires a response from `mosaic_soc`, keeping `mosaic_soc` `outstanding_q` conservation exact.
2. **Profile & `EXTERNAL_ATOMICS` Behavior**:
   - Under `p0` (`I-064/065` base ISA without A extension), `ext=0` is expected (`res_inval=0`, `sc_fail=0`).
   - Under `p1` (`Zaamo`/`Zalrsc` enabled), `ext=1` exercises hardware coherence invalidation of a held `LR.D` reservation via `OP_DMA_WRITE` and cross-hart stores (`res_inval=1`, `sc_fail=1` in both `soc.system_coherence_smp` and `soc.system_loomrv_accel`).
   - External accelerators do not implement architectural memory inside `mosaic_accel_port`; commands requesting external atomics carry `ext_cmd_amo_o = cmd_ext_amo_i` across the guard boundary for downstream execution engines.

---

## 4. Formal, Mutant & Simulation Verification Results

| Evidence Leg | Target | Observed Result |
|---|---|---|
| Formal (`prove`, `depth 16`, `smtbmc --nopresat z3`) | [`formal/accel_guard.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/accel_guard.sby) | `DONE (PASS, rc=0)`: epoch/hart guard (`cmd_epoch_i == owner_epoch_o`, `cmd_hart_i == owner_hart_o`), `active_tickets_o <= 8`, `reshape_state_o <= RS_INSTALL`, zero live tickets and `!ext_cmd_valid_o` during `RS_EXPORT..RS_INSTALL`, `coh_req_op_o == 3'd3`. |
| Formal (`bmc`, `depth 10`, `smtbmc z3`) | [`formal/coherence_swmr.sby`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/formal/coherence_swmr.sby) | `DONE (PASS, rc=0)`: SWMR single-writer exclusivity (`resp_sharers_o != 2'b11`), monotonic `resp_version_o` on eviction/replacement, mandatory `llb_inv_valid_o` on `OP_DMA_WRITE` and coherent writes. |
| Unit Guard Test (`p0`) | `soc.loomrv_accel_port` | `PASS` (`checks=45`, `cycles=36`). |
| Full SoC LoomRV (`p0`) | `soc.system_loomrv_accel` | `PASS` (`checks=3`, `profile=p0 ext=0 cyc=3138 dma_wr=7 accept=5 reject=4 stale_done=1 reshape_gen=1 l0_hit=12 l0_inv=1 coh_snoop=5 coh_llb=14 res_inval=0 sc_fail=0 uart=RP`). |
| Full SoC LoomRV (`p1`) | `soc.system_loomrv_accel` | `PASS` (`checks=4`, `profile=p1 ext=1 cyc=3268 dma_wr=7 accept=5 reject=4 stale_done=1 reshape_gen=1 l0_hit=10 l0_inv=2 coh_snoop=4 coh_llb=15 res_inval=1 sc_fail=1 uart=RP`). |
| Full SoC SMP Coherence (`p0`) | `soc.system_coherence_smp` | `PASS` (`checks=3`, `profile=p0 ext=0 digest=0x8f0b413c01df863f base(cyc=8367 ic0_hit=895 ic1_hit=879 coh=199 inv=72/94) unconv(cyc=8509 h1_l0_hit=5 h1_l0_inv=5 ext_inv=0 sc=0/0 irq=0)`). |
| Full SoC SMP Coherence (`p1`) | `soc.system_coherence_smp` | `PASS` (`checks=3`, `profile=p1 ext=1 digest=0x50328bc210ac7988 base(cyc=14079 ic0_hit=1582 ic1_hit=1536 coh=406 inv=217/254) unconv(cyc=14318 h1_l0_hit=10 h1_l0_inv=4 ext_inv=1 sc=1/1 irq=1)`). |
| Defined Negative Mutants | `mosaic_accel_port.sv`, `mosaic_coherence_dir.sv`, `mosaic_system_top.sv` | `MOSAIC_ACCEL_MUTANT_STALE_EPOCH`, `MOSAIC_ACCEL_MUTANT_CREDIT_LEAK`, `MOSAIC_COH_MUTANT_DMA_NO_INV`, `MOSAIC_COH_MUTANT_SKIP_INV_ACK`, `MOSAIC_COH_MUTANT_STALE_DIRTY`, `MOSAIC_SYS_MUTANT_NO_COH_SNOOP`. |

---

## 5. Comparison Against GPT-6 Pro Baseline (`dd216720`) & External LoomRV (`/Users/flare/Downloads/fpga_accelerator`)

| Axis | Baseline `dd216720` (`MosaicRV` prior to Waves 1–4) | External LoomRV Reference (`/Users/flare/Downloads/fpga_accelerator`) | Wave 3/4 Delivery (`mosaic_accel_port` + `mosaic_system_top`) |
|---|---|---|---|
| SoC & SMP Top | Single-core `mosaic_core` / `mosaic_soc` without coherent SMP wrapper or I-cache directory bridge. (`dd216720` predates `25dc2339` by 61 commits and `9af85c5b` by 71 commits.) | `fa_ultimate_soc` instantiates `CPUS=4` `fa_mosaic_ooo_core` (`EXTERNAL_ATOMICS=1'b1`, `EXTERNAL_ALU=1'b0`), `fa_safety_island`, `fa_work_scheduler`, NPU (`fa_npu_dispatch`), openTPU (`fa_opentpu`), `GPUS=2` Vortex arrays (`fa_vortex_pool`), `fa_gdma_axi`, and `fa_system_memory` (`NX=4, NY=4`). | `mosaic_system_top` couples `2` full RVA23-capable `mosaic_core` harts + per-hart `mosaic_icache` + `mosaic_coherence_dir` + `mosaic_accel_port` + 64-bit `mosaic_soc` (BootROM, RAM, UART, CLINT, MSIP). |
| Command Guard & Concurrency | Not present. | `fa_mosaic_guard` (`IDLE -> ISSUE -> EXEC -> RESULT`) holds **one** outstanding transaction at a time (`CMD_W=1024`, `OWNER_W=4`, `EPOCH_W=8`, `TICKET_W=16` non-wrapping until `reassign_valid`; error codes `BAD_OWNER=8'h81`, `TICKETS_EXHAUSTED=8'h82`). | `mosaic_accel_port` supports **multi-credit** out-of-order dispatch/completion via `MAX_CREDITS=8` bitmap, 16-bit `EPOCH_W`, runtime `max_credits_i` cap, and `cmd_ext_amo_i -> ext_cmd_amo_o` propagation. |
| Quiescent Cluster Reshape | Not present. | Separate `fa_cluster_reshape` module (`HARTS=24`, 5 topology modes `0..4`, cross-group `context_domain` compatibility enforcement, `rsp_status` 0..3, external `{export,scrub,import}_done` epoch checks). | 6-state `RS_IDLE..RS_INSTALL` FSM integrated directly inside `mosaic_accel_port` against live `active_tickets_q == 0`, driving `export/scrub/import` handshakes and atomically incrementing `owner_epoch_q` + `reshape_gen_o`. |
| Coherent External DMA | Not present. | `fa_gdma_axi` accesses `fa_system_memory` over AXI4 with `dma_pause`/`dma_paused` arbitration against `cpu_valid` and `clear_reservation`. | `dma_wr_*` converts external accelerator writes into `COH_OP_DMA_WRITE (3'd3)` in `mosaic_coherence_dir`, emitting `snoop_inv_valid` + `llb_inv_valid` -> `h0/h1_ext_write_valid` to invalidate L1 D-cache, LLB, Tile-L0, and LR reservations across both cores. |
| Physical Engines Attached | None. | Concrete `fa_npu_dispatch`, `fa_opentpu`, `fa_vortex_pool`, `fa_gdma_axi` RTL blocks wired in-tree. | `mosaic_accel_port` exposes the standardized LoomRV guard/DMA port boundary at `mosaic_system_top`; concrete NPU/TPU/Vortex datapaths remain external to MosaicRV and are driven by [`tb_system_loomrv_accel.cpp`](file:///Users/flare/.gemini/antigravity/worktrees/51e8bbf8-fe87-4033-8b31-645697aea78e/swarm-w3-docs-gate-4d67b622/sim/unit/tb_system_loomrv_accel.cpp). |
