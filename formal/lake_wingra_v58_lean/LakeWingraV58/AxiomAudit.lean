-- SPDX-License-Identifier: Apache-2.0
-- LakeWingraV58/AxiomAudit.lean
-- Automated `#print axioms` audit target for EVERY theorem in LakeWingraV58.
-- Run via `audit_axioms.py`, which fails CI if ANY `sorryAx`, `Lean.ofReduceBool`,
-- `Lean.trustCompiler`, or custom axiom appears!

import LakeWingraV58

-- Part 1: ChimeraRtAndStack (15 theorems)
#print axioms LakeWingraV58.ChimeraRtAndStack.mod_add_ne_self
#print axioms LakeWingraV58.ChimeraRtAndStack.regWindowPrefix_length
#print axioms LakeWingraV58.ChimeraRtAndStack.regWindow_length
#print axioms LakeWingraV58.ChimeraRtAndStack.regWindowPrefix_congr
#print axioms LakeWingraV58.ChimeraRtAndStack.regWindowPrefix_cons_shift
#print axioms LakeWingraV58.ChimeraRtAndStack.spill_conserves_arch_stack
#print axioms LakeWingraV58.ChimeraRtAndStack.fill_conserves_arch_stack
#print axioms LakeWingraV58.ChimeraRtAndStack.flush_steps_conserves_arch_stack
#print axioms LakeWingraV58.ChimeraRtAndStack.push_refines_spec
#print axioms LakeWingraV58.ChimeraRtAndStack.pop_refines_spec
#print axioms LakeWingraV58.ChimeraRtAndStack.push_auto_refines_spec
#print axioms LakeWingraV58.ChimeraRtAndStack.regWindowPrefix_getElem
#print axioms LakeWingraV58.ChimeraRtAndStack.uoc_tos_relative_resolution_exact
#print axioms LakeWingraV58.ChimeraRtAndStack.uoc_tos_hdr_ok_bounds
#print axioms LakeWingraV58.ChimeraRtAndStack.stack_trace_refinement
#print axioms LakeWingraV58.ChimeraRtAndStack.take_succ_eq_append
#print axioms LakeWingraV58.ChimeraRtAndStack.execPrefix_succ
#print axioms LakeWingraV58.ChimeraRtAndStack.upcInv_init
#print axioms LakeWingraV58.ChimeraRtAndStack.upcInv_step
#print axioms LakeWingraV58.ChimeraRtAndStack.upc_preempt_resume_exact_once
#print axioms LakeWingraV58.ChimeraRtAndStack.upc_preempt_resume_exact_once_hw8
#print axioms LakeWingraV58.ChimeraRtAndStack.wcet_preempt_le_8
#print axioms LakeWingraV58.ChimeraRtAndStack.wcet_hook_inline_1_cycle
#print axioms LakeWingraV58.ChimeraRtAndStack.wcet_preempt_vpu_non_aborting

-- Part 2: SandboxI08Sv39 (13 theorems)
#print axioms LakeWingraV58.SandboxI08Sv39.i08_66bit_no_signed_overflow
#print axioms LakeWingraV58.SandboxI08Sv39.i08_v32_linmem_oob_iff_spec
#print axioms LakeWingraV58.SandboxI08Sv39.i08_zero_wraparound_bypass_unsigned
#print axioms LakeWingraV58.SandboxI08Sv39.i08_zero_underflow_bypass_signed_ebpf
#print axioms LakeWingraV58.SandboxI08Sv39.i08_parameterized_width_general
#print axioms LakeWingraV58.SandboxI08Sv39.sp_spill_fill_65bit_exact
#print axioms LakeWingraV58.SandboxI08Sv39.sv39_invalid_pte_rejects
#print axioms LakeWingraV58.SandboxI08Sv39.sv39_u_mode_isolation
#print axioms LakeWingraV58.SandboxI08Sv39.sv39_s_mode_smep_and_sum
#print axioms LakeWingraV58.SandboxI08Sv39.sv39_permission_monotonicity
#print axioms LakeWingraV58.SandboxI08Sv39.pmp_default_deny_su
#print axioms LakeWingraV58.SandboxI08Sv39.pmp_first_match_locked_enforces_all_privs
#print axioms LakeWingraV58.SandboxI08Sv39.p0_core_01_composed_sandbox_safety

-- Part 3: HyperPioRtContract (14 theorems)
#print axioms LakeWingraV58.HyperPioRtContract.open_drain_zero_contention
#print axioms LakeWingraV58.HyperPioRtContract.reset_clamps_all_pins_tristate
#print axioms LakeWingraV58.HyperPioRtContract.sticky_w1c_no_lost_irq_edge
#print axioms LakeWingraV58.HyperPioRtContract.plicScan_spec
#print axioms LakeWingraV58.HyperPioRtContract.plic_claim_priority_and_tiebreak
#print axioms LakeWingraV58.HyperPioRtContract.plic_claim_starvation_free_highest_prio
#print axioms LakeWingraV58.HyperPioRtContract.plic_atomic_claim_isolation
#print axioms LakeWingraV58.HyperPioRtContract.plic_context_isolation
#print axioms LakeWingraV58.HyperPioRtContract.hyperpio_plic_core_e2e_rt_bound
#print axioms LakeWingraV58.HyperPioRtContract.hyperpio_usb_e2e_framing_exact
#print axioms LakeWingraV58.HyperPioRtContract.manchester_frame_dc_balanced_and_exact
#print axioms LakeWingraV58.HyperPioRtContract.clkdiv_n_steps_bounded
#print axioms LakeWingraV58.HyperPioRtContract.crc_stream_append_hom
#print axioms LakeWingraV58.HyperPioRtContract.hyperpio_crc_golden_vectors_pure_kernel
