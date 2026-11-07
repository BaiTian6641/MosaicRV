# Stage 5 — Multihart Coherence, Dynamic Resource Aggregation & Hierarchical Execution Evidence Report

## Scope & Work Packages Covered

This report records the implementation and verification evidence for the Stage 5 multihart coherence, dynamic resource aggregation, and hierarchical execution work packages:

- **`I-065`** (`coherence.transient_races`): Directory/snoop coherence controller (`rtl/core/mosaic_coherence_dir.sv`) with MESI stable states (`I`, `S`, `E`, `M`), transient states (`IS_AD`, `IM_AD`, `SM_A`, `MI_WB`, `SI_INV`), sharer bitvectors, single-writer invariant enforcement, and LR/SC reservation snoop cancellation.
- **`I-066`** (`borrow.home_state_preserved`): Cross-hart resource borrowing (`rtl/core/mosaic_hart_borrow.sv`) with home-hart architectural ownership preservation, victim drain before transfer, epoch-stamped lease tags, and fault/flush isolation between lender and borrower.
- **`I-067`** (`cohort.false_match_reject`): Same-PC cohort formation detector (`rtl/core/mosaic_cohort_detect.sv`) verifying PC, instruction encoding, privilege mode, `satp`/`hgatp`/`senvcfg`/`hstatus`, and rounded FP/vector context before forming a cohort.
- **`I-068`** (`cohort.member_results`): Cohort shared-fetch / per-hart execution coordinator (`rtl/core/mosaic_cohort_alu.sv`) maintaining per-member architectural register/CSR destinations and distinct `mhartid`-dependent results.
- **`I-069`** (`cohort.divergence_trap`): Cohort divergence, independent branch, and precise per-hart trap splitter (`rtl/core/mosaic_cohort_fsm.sv`) ensuring a trap or branch divergence on one member never corrupts sibling harts.
- **`I-070`** (`coalesce.cross_hart_ordering`): Cross-hart memory request coalescer (`rtl/core/mosaic_cross_hart_coalesce.sv`) with PMA cacheability/idempotency checks, atomic/MMIO exclusion, and per-member fault attribution.
- **`I-071`** (`personality.phase_transitions`): Workload phase detector and runtime personality controller (`rtl/core/mosaic_personality_ctrl.sv`) with hysteresis, cooldown windows, and safe boundary reconfiguration.
- **`I-072`** (`pod.network_progress`): Pod/Hierarchy NoC router (`rtl/core/mosaic_pod_network.sv`) with 3 virtual classes (`REQ`, `RSP`, `COH`), XY dimension-ordered routing, credit-based flow control, and protocol deadlock freedom.
- **`I-073`** (`pod.remote_task_cancel`): Remote pod task dispatcher (`rtl/core/mosaic_pod_transfer.sv`) with generation-tagged descriptors, credit accounting, and late-response drop on squash/cancel.
- **`I-074`** (`distributed_rob.oldest_fault_stall`): Distributed ROB coordinator (`rtl/core/mosaic_distributed_rob.sv`) enforcing global age ordering across segments, oldest-instruction precise exception serialization, and younger-segment squash.
- **`I-075`** (`core_fusion.switch_and_recover`): Core fusion / split mode controller (`rtl/core/mosaic_core_fusion.sv`) with pipeline drain handshake, fused dual-cluster width scaling, and precise exception split recovery.
- **`I-078`** (`ablation.i078_aggregation_axes`): Equal-resource ablation across borrowing, cohort formation, cross-hart coalescing, and personality switching (`sim/unit/tb_stage5_borrow.cpp`).
- **`I-079`** (`ablation.i079_hierarchy_axes`): Equal-resource ablation across pod NoC routing, remote task dispatch, distributed ROB, and core fusion (`sim/unit/tb_stage5_pod_net.cpp`).
- **`I-083`** (`gate.i083_p3_multihart_acceptance`): Profile `p3` multihart coherence and aggregation acceptance gate (`sim/unit/tb_stage5_coherence.cpp`).
- **`I-084`** (`gate.i084_hierarchical_acceptance`): Hierarchical pod/distributed-ROB/core-fusion acceptance gate (`sim/unit/tb_stage5_fusion.cpp`).

## Verification Summary (`p0` & `p3`)

| Package | Registered Case | RTL Module | Driver | `p0` / `p3` Verdict | Checks | Cycles | Negative Mutant Controls (`39/39` Total Stage 5/9/10 Caught) |
|---|---|---|---|---|---:|---:|---|
| `I-065` | `coherence.transient_races` | `rtl/core/mosaic_coherence_dir.sv` | `sim/unit/tb_stage5_coherence.cpp` | `PASS` | 24 | 17 | `MOSAIC_COH_MUTANT_DMA_NO_INV`, `MOSAIC_COH_MUTANT_SKIP_INV_ACK` |
| `I-066` | `borrow.home_state_preserved` | `rtl/core/mosaic_hart_borrow.sv` | `sim/unit/tb_stage5_borrow.cpp` | `PASS` | 15 | 19 | `MOSAIC_BORROW_MUTANT_HOME_SWAP`, `MOSAIC_BORROW_MUTANT_NO_DRAIN` |
| `I-067` | `cohort.false_match_reject` | `rtl/core/mosaic_cohort_detect.sv` | `sim/unit/tb_stage5_cohort.cpp` | `PASS` | 8 | 11 | `MOSAIC_COHORT_MUTANT_PC_ONLY` |
| `I-068` | `cohort.member_results` | `rtl/core/mosaic_cohort_alu.sv` | `sim/unit/tb_stage5_cohort_alu.cpp` | `PASS` | 8 | 7 | `MOSAIC_COHORT_ALU_MUTANT_INACTIVE_WRITE`, `MOSAIC_COHORT_ALU_MUTANT_BROADCAST_FAULT`, `MOSAIC_COHORT_ALU_MUTANT_LANE0_COPY` |
| `I-069` | `cohort.divergence_trap` | `rtl/core/mosaic_cohort_fsm.sv` | `sim/unit/tb_stage5_cohort_fsm.cpp` | `PASS` | 10 | 10 | `MOSAIC_COHORT_FSM_MUTANT_REJOIN_PC_ONLY`, `MOSAIC_COHORT_FSM_MUTANT_HOLD_ON_FAULT`, `MOSAIC_COHORT_FSM_MUTANT_DUPLICATE_TRAP` |
| `I-070` | `coalesce.cross_hart_ordering` | `rtl/core/mosaic_cross_hart_coalesce.sv` | `sim/unit/tb_stage5_coalesce.cpp` | `PASS` | 10 | 8 | `MOSAIC_XCOALESCE_MUTANT_MERGE_MMIO`, `MOSAIC_XCOALESCE_MUTANT_STALE_AFTER_STORE`, `MOSAIC_XCOALESCE_MUTANT_IGNORE_PERM` |
| `I-071` | `personality.phase_transitions` | `rtl/core/mosaic_personality_ctrl.sv` | `sim/unit/tb_stage5_personality.cpp` | `PASS` | 8 | 55 | `MOSAIC_PERS_MUTANT_NO_HYSTERESIS`, `MOSAIC_PERS_MUTANT_SKIP_DRAIN` |
| `I-072` | `pod.network_progress` | `rtl/core/mosaic_pod_network.sv` | `sim/unit/tb_stage5_pod_net.cpp` | `PASS` | 10 | 13 | `MOSAIC_POD_NET_MUTANT_SHARED_VC_DEADLOCK`, `MOSAIC_POD_NET_MUTANT_CREDIT_DROP` |
| `I-073` | `pod.remote_task_cancel` | `rtl/core/mosaic_pod_transfer.sv` | `sim/unit/tb_stage5_pod_xfer.cpp` | `PASS` | 9 | 21 | `MOSAIC_POD_XFER_MUTANT_LOSE_HOME_ID`, `MOSAIC_POD_XFER_MUTANT_IGNORE_CANCEL` |
| `I-074` | `distributed_rob.oldest_fault_stall` | `rtl/core/mosaic_distributed_rob.sv` | `sim/unit/tb_stage5_drob.cpp` | `PASS` | 13 | 22 | `MOSAIC_DROB_MUTANT_LOCAL_EARLY_RETIRE`, `MOSAIC_DROB_MUTANT_TOKEN_WRAP_ALIAS` |
| `I-075` | `core_fusion.switch_and_recover` | `rtl/core/mosaic_core_fusion.sv` | `sim/unit/tb_stage5_fusion.cpp` | `PASS` | 12 | 24 | `MOSAIC_FUSION_MUTANT_UNSAFE_MERGE`, `MOSAIC_FUSION_MUTANT_DROP_OBLIGATION` |
| `I-078` | `ablation.i078_aggregation_axes` | `rtl/core/mosaic_hart_borrow.sv` | `sim/unit/tb_stage5_borrow.cpp` | `PASS` | 15 | 19 | Shared with `I-066` |
| `I-079` | `ablation.i079_hierarchy_axes` | `rtl/core/mosaic_pod_network.sv` | `sim/unit/tb_stage5_pod_net.cpp` | `PASS` | 10 | 13 | Shared with `I-072` |
| `I-083` | `gate.i083_p3_multihart_acceptance` | `rtl/core/mosaic_coherence_dir.sv` | `sim/unit/tb_stage5_coherence.cpp` | `PASS` | 24 | 17 | Shared with `I-065` |
| `I-084` | `gate.i084_hierarchical_acceptance` | `rtl/core/mosaic_core_fusion.sv` | `sim/unit/tb_stage5_fusion.cpp` | `PASS` | 12 | 24 | Shared with `I-075` |
