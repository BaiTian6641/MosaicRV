# Lake Wingra v5.8 Dual Formal Verification & Trust-Boundary Framing Ledger

This ledger defines the exact mathematical claims, real-RTL formal proof scope, manual cutpoint boundaries, assumptions, non-vacuity mutant-kill evidence, and simulation/silicon boundaries for **MosaicRV Lake Wingra (W1.5) v5.8** (`Chimera-Nano v3.2` + `HyperPIO v2.1` + `Linux-RT` CLINT/PLIC/NS16550A + `128-bit VPU` isolation).

Every claim below corresponds to a live, mechanically reproduced artifact under `formal/lake_wingra_v58_lean/` (Layer 1: Lean 4.19.0) and `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/formal_w15_v58/` (Layer 2: SymbiYosys + `yosys-slang` + Bitwuzla/Z3/ABC). Re-run the entire verification pipeline with:

```bash
python3 -B products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/formal_w15_v58/run_w15_v58_formal.py
```

---

## Executive Scorecard

| Verification Layer | Artifact / Suite | Verified Result | Proof Strength | Non-Vacuity / Audit |
| --- | --- | --- | --- | --- |
| **Layer 1: Lean 4.19.0** | `formal/lake_wingra_v58_lean/` (`3` theorem modules + `AxiomAudit.lean`) | **51 / 51 theorems PASS** | Parameterized, unbounded (`forall K >= 1`, `forall L`, `forall N`, `forall W`) | `0` Mathlib, `0` `sorry`, `0` `ofReduceBool`/`bv_decide`, `#print axioms` strictly subset of `{propext, Classical.choice, Quot.sound}` (`1` pure-kernel theorem with `0` axioms) |
| **Layer 2a: v5.8 New SBY Suites** | `verify/formal_w15_v58/` (`4` `.sby` suites on real SystemVerilog RTL via `read_slang`) | **29 / 29 tasks PASS** (`rc=0`) | `7` unbounded k-induction (`prove`), `1` universal `2^112`-uop proof, `2` finite BMC (`depth 16`, `depth 8`), `6` cover tasks, `13` negative-control mutants | **21 / 21** non-vacuity cover traces reached (`5+5+5+2+3+1`); **13 / 13** real-RTL staged-copy mutants KILLED (`DONE (FAIL, rc=0)`) |
| **Layer 2b: W1.5 SBY Regression** | `formal_w15_a0`, `formal_w15_mmu_a0`, `formal_v56_snoop`, `formal_w15_v57_nano` (`11` `.sby` suites) | **71 / 71 tasks PASS** (`rc=0`) | Preserved across all v5.8 core/MMU/L1D/Nano RTL updates (strict superset of v5.7 `66`-task count) | Existing mutants & covers re-verified on live v5.8 RTL |
| **Static Governance** | `isa_oracles.py --check-r01` + Yosys `read_slang` (`tang_console_138k_soc_top`) | **PASS** | `R01 == 0` (`66` Chimera + `82` local RTL files); `0` `$dlatch`/`$adlatch`/`$dlatchsr`, `0` `$div`/`$mod` | `0` `U+00B7`, `0` path/internal leaks, clean worktree (caches in `/tmp/v58_formal_build`) |

---

## Trust-Boundary Framing Red Lines (4 Explicit Boundaries)

To eliminate any ambiguity between machine-checked mathematical models, real-RTL model checking, and simulation/silicon testing, every verification claim in Lake Wingra v5.8 is framed strictly within four non-overlapping red lines:

### Red Line 1: What Lean 4 Proves vs. Where the Manual RTL-to-Model Cutpoint Sits

**What Layer 1 (Lean 4.19.0) PROVES unconditionally:**
Parameterized, unbounded mathematical, algebraic, and protocol-level theorems that finite-width SMT bit-blasting cannot quantify over (arbitrary register-window size `K >= 1`, arbitrary call/stack recursion depth, arbitrary micro-op sequence length `L`, arbitrary bit-width `W`, arbitrary PLIC source count `N`, arbitrary byte-stream lengths):

1. **`LakeWingraV58/ChimeraRtAndStack.lean` (24 theorems):**
   - **Architectural Stack Conservation (`K >= 1`):** `spill_conserves_arch_stack`, `fill_conserves_arch_stack`, `flush_steps_conserves_arch_stack`, `push_refines_spec`, `pop_refines_spec`, `push_auto_refines_spec`, `stack_trace_refinement` prove that the hardware circular register window (`RegWindow`) + backing memory stack (`MemStack`) maintains exact list equality `archStack == memStack ++ regWindow` across arbitrary push/pop/spill/fill/flush traces.
   - **I09 UOC ToS-Relative Resolution:** `uoc_tos_relative_resolution_exact`, `uoc_tos_hdr_ok_bounds` prove exact bijection between modulo-`K` ToS-relative tokens and architectural stack offsets.
   - **Mid-Sequence `upc` Preemption / Resume Exact-Once Equivalence:** `upcInv_init`, `upcInv_step`, `upc_preempt_resume_exact_once`, `upc_preempt_resume_exact_once_hw8` prove that under arbitrary asynchronous IRQ or page-fault preemption mid-sequence (`0 <= upc < L`), every micro-op executes **exactly once** across preempt/resume with zero duplication or skip.
   - **Bounded Worst-Case Preemption Latency (HONEST TWO-PART BOUND):**
     - `wcet_preempt_le_8`: For the **Chimera-Nano v3.2 frontend + single-cycle/bounded-beat scalar backend**, worst-case preemption latency is strictly `<= 8` cycles (`<= 1` active uop + bounded bus beat) regardless of sequence length, and `wcet_hook_inline_1_cycle` (pure kernel, `0` axioms) proves 1-cycle Slot-0 hook entry.
     - `wcet_preempt_vpu_non_aborting` (added to close Red-Team finding `[P1-FORMAL-WCET-VPU-BOUND]`): Explicitly frames the **non-aborting backend `CORE_WAIT_VPU` tail**! In `mcu_core_top.sv` (`CORE_WAIT_VPU`), an already-launched multi-beat `mcu_vpu_128` instruction runs to completion before `irq_take_o` redirects PC. Thus total core-level IRQ latency when a vector op is in flight is bounded by `wcet_preempt_frontend + T_vpu` (where `T_vpu` is the bounded VPU beat count, e.g., `<= 20` cycles for 128-bit integer/FP32 stream or non-blocking div/sqrt completion), NOT `8` cycles! The `<= 8`-cycle bound applies strictly to scalar/Chimera-Nano execution without an in-flight VPU operation (or when Linux RT tasks keep `sstatus.VS == Off`).

2. **`LakeWingraV58/SandboxI08Sv39.lean` (13 theorems):**
   - **66-Bit Wrap-Safe Linear-Memory Bounds (`I08`):** `i08_66bit_no_signed_overflow`, `i08_v32_linmem_oob_iff_spec`, `i08_zero_wraparound_bypass_unsigned`, `i08_zero_underflow_bypass_signed_ebpf`, `i08_parameterized_width_general` prove exact mathematical equivalence between the 66-bit two's-complement hardware formula (`v32_linmem_oob`) and exact unbounded integer bounds `0 <= eff_off + static_off` and `eff_off + static_off + size <= limit` -- proving **zero 64-bit unsigned wraparound bypass** (Wasm `u32` offsets) and **zero negative underflow bypass** (eBPF signed `off16` `[R10 - off]`), generalized to arbitrary bit-width `(W+2)`.
   - **65-Bit `SP_BOUND` Guard:** `sp_spill_fill_65bit_exact` proves zero 64-bit wraparound across spill/fill stack-pointer bounds checks.
   - **`Sv39` + `PMP` (`P0-CORE-01`) Composed Safety:** `sv39_invalid_pte_rejects`, `sv39_u_mode_isolation`, `sv39_s_mode_smep_and_sum`, `sv39_permission_monotonicity` (requiring well-formed `pte2.w -> pte2.r` per RISC-V Sv39 reserved-encoding rule), `pmp_default_deny_su`, `pmp_first_match_locked_enforces_all_privs`, `p0_core_01_composed_sandbox_safety` prove that every guest memory access must pass `I08` linear bounds, `Sv39` VA->PA permission checks, AND final-PA `PMP` enforcement.

3. **`LakeWingraV58/HyperPioRtContract.lean` (14 theorems):**
   - **HyperPIO Pin/Reset/IRQ Safety:** `open_drain_zero_contention`, `reset_clamps_all_pins_tristate`, `sticky_w1c_no_lost_irq_edge`.
   - **Parameterized `N`-Source PLIC Real-Time Arbitration:** `plicScan_spec`, `plic_claim_priority_and_tiebreak`, `plic_claim_starvation_free_highest_prio`, `plic_atomic_claim_isolation`, `plic_context_isolation`, `hyperpio_plic_core_e2e_rt_bound` (end-to-end HyperPIO -> PLIC -> core worst-case RT latency composition).
   - **Wire-Protocol & CRC Algebra (Zero-Mathlib Pure-Kernel / Standard Axioms):** `hyperpio_usb_e2e_framing_exact` (USB bit-stuffing + NRZI encode/decode invertibility), `manchester_frame_dc_balanced_and_exact` (10BASE-T Manchester DC balance and exact recovery), `clkdiv_n_steps_bounded` (`16.8` fractional clock-divider monotonic error `< 1` tick), `crc_stream_append_hom` (arbitrary-length stream homomorphism), `hyperpio_crc_golden_vectors_pure_kernel` (CRC-32-IEEE `0xCBF43926` and CRC-16-USB `0xB4C8` on `"123456789"`).

**Manual Cutpoint Correspondence (What Layer 1 Does NOT Automatically Bridge):**
There is **no automated Verilog-to-Lean extractor** in this repository. The correspondence between the Lean 4 functional models and the SystemVerilog RTL is established at explicit, auditable cutpoints bridged by **Layer 2 SymbiYosys proofs on real RTL** and manual code review:

| Lean 4 Model / Theorem Group | Corresponding Real SystemVerilog RTL Cutpoint | Mechanically Cross-Checked in Layer 2 SBY? |
| --- | --- | --- |
| `v32_linmem_oob` (`SandboxI08Sv39.lean`) | `rtl/mcu_core/mcu_chimera_v32_nano_wrap.sv` (`v32_linmem_oob`) & `rtl/mcu_core/mcu_ex_stage.sv` | **YES** (`w15_nano_v32_wrap.sby:prove_i08_signed_unsigned`, `i08_sandbox_agu_a0.sby`) |
| `Sv39` + `PMP` (`SandboxI08Sv39.lean`) | `rtl/mcu_core/mcu_mmu_wrap.sv`, `rtl/core/mosaic_ptw.sv`, `rtl/core/mosaic_pmp.sv` | **YES** (`w15_mmu_a0.sby`, `w15_mmu_wrap_a0.sby`) |
| `open_drain`, `reset_tristate`, `sticky_w1c` (`HyperPioRtContract.lean`) | `rtl/periph/hyperpio/tang_hyperpio_wb_bridge.sv`, `pio_core.sv` | **YES** (`hyperpio_wb_bridge_v58.sby`, `hyperpio_vendored_4invariants.sby`) |
| `plicScan`, `plic_claim_*`, `plic_ctx_iso` (`HyperPioRtContract.lean`) | `rtl/linux_soc/w15_plic.sv`, `rtl/linux_soc/w15_clint.sv` | **YES** (`w15_clint_plic_rt_v58.sby`) |
| `RegWindow` / `upc` / `wcet_preempt` (`ChimeraRtAndStack.lean`) | `rtl/chimera_v32/mosaic_chimera_microstate_v32.sv`, `mcu_chimera_v32_nano_wrap.sv`, `mcu_core_top.sv` (`CORE_WAIT_VPU`) | **Partial** (`w15_nano_v32_wrap.sby` covers finite `bmc_wrap_live_e2e` depth 8 + `prove_warm_clk_and_pmu`; full `mcu_core_top` `CORE_WAIT_VPU` tail is inspected + Verilator-tested) |
| `USB bit-stuff/NRZI`, `Manchester`, `16.8 clkdiv`, `CRC-32/16` (`HyperPioRtContract.lean`) | `rtl/periph/hyperpio/pio_sm.sv` + `tools/hyperpio/programs/*.pio` | **Cross-checked via `pioasm.py --verify-wcet` + Verilator Suite B** (not bit-blasted end-to-end in SBY) |

---

### Red Line 2: What SymbiYosys Proves on Real RTL (Unbounded k-Induction vs. Finite BMC + Exact `assume` List)

All Layer 2 proofs elaborate **real, unmodified tracked SystemVerilog RTL** via `yosys-slang` (`read_slang --std 1800-2017 --single-unit`, zero `sv2v` `assume`-stripping!). Where negative-control mutants are tested, SBY mutates only its temporary staged copy inside `/tmp/v58_formal_build/`.

#### Layer 2a: New Lake Wingra v5.8 SBY Suites (`29 / 29` PASS)

| Suite (`.sby`) | Task | Mode / Depth | Real RTL Modules Under Proof | Exact Non-Trivial `assume`s (All Audited Non-Vacuous) |
| --- | --- | --- | --- | --- |
| `hyperpio_wb_bridge_v58.sby` | `prove_bridge` | **Unbounded k-induction** (`depth 6`) | `tang_hyperpio_wb_bridge.sv` + `pio_core.sv` + `pio_sm.sv` + `pio_fifo.sv` | Classic + Pipelined WB B4 master stability (`cyc && stb && stall -> stable(stb,we,adr,dat,sel)`; `!cyc -> !stb`); `setundef -undriven -anyseq` for portable SRAM read port |
| `hyperpio_wb_bridge_v58.sby` | `bmc_bridge` | Finite BMC (`depth 16`, `-DFORMAL_DMEM_EXACT`) | Same + exact DMEM read-back model | Same WB B4 contract; proves zero-hang, open-drain, W1C, POR exit across 16 cycles |
| `hyperpio_wb_bridge_v58.sby` | `cover_bridge` | Cover (`depth 16`) | Same | Reaches `5/5` covers (bridge/core ACK, open-drain active low, simultaneous W1C set+clear, cycle abort recovery, soft-reset clamp) |
| `hyperpio_wb_bridge_v58.sby` | `4` mutants (`mutant_*`) | BMC (`expect fail`) | Staged copy of `tang_hyperpio_wb_bridge.sv` | **4 / 4 KILLED** (`wb_ack_no_cyc_gate`, `od_drive_high`, `w1c_beats_set`, `abort_hang`) |
| `w15_clint_plic_rt_v58.sby` | `prove_clint_plic` | **Unbounded k-induction** (`depth 8`) | `w15_clint.sv` + `w15_plic.sv` | Classic + Pipelined WB B4 master contract; word-aligned addresses `wb_adr_i[1:0] == 2'b00`. Proves `mtime` monotonic `+1`, exact `mtip_o == (mtime >= mtimecmp)` across 64b split writes, `+0x0004` non-aliasing to `msip_q` (real RTL bug caught & closed!), PLIC highest-prio > threshold + lowest-ID tie-break, atomic claim clears pending, zero lost re-asserted edge, M/S context isolation |
| `w15_clint_plic_rt_v58.sby` | `cover_clint_plic` | Cover (`depth 12`) | Same | Reaches `5/5` covers (MTIP rise/clear, MSIP set, PLIC tie-break, atomic claim/complete & re-pend, S-mode vs M-mode simultaneous distinct claims) |
| `w15_clint_plic_rt_v58.sby` | `4` mutants (`mutant_*`) | BMC (`expect fail`) | Staged copies of `w15_clint.sv` & `w15_plic.sv` | **4 / 4 KILLED** (`clint_stale_mtip`, `clint_msip_alias`, `plic_tiebreak_hi_id`, `plic_lose_repend`) |
| `w15_vpu_linux_chimera_iso_v58.sby` | `prove_csr_linux_iso` | **Unbounded k-induction** (`depth 4`) | `mcu_csr_pmu_trap.sv` (`MMU_EN=1, PMP_EN=1, CHIMERA_V32_NANO_EN=1`) | Core CSR-commit contract (`csr_wr_en_i -> csr_writes_i`; valid `CSR_RW/RS/RC`; single-cycle commit mutex `!(mret && sret)` and `!(trap && (mret \|\| sret))`). Proves `MISA.D == 0 && MISA.V == 0`, `sstatus.VS == Off` blocks all 7 RVV CSRs, `sstatus.FS == Off` blocks all 3 FP CSRs, `[P0-CORE-VFP-FS]` dirtying, `[P1-CORE-VS-DIRTY]` non-spurious clean preservation, U-mode isolation on ALL M/S CSRs + `CSR_TIME` + `[P2-CORE-UCSR-SANDBOX]` (`0x805..0x808`), and Priv Spec 3.1.9 `mip.SEIP` separation |
| `w15_vpu_linux_chimera_iso_v58.sby` | `cover_csr_linux_iso` | Cover (`depth 6`) | Same | Reaches `5/5` covers (steps 3..4) |
| `w15_vpu_linux_chimera_iso_v58.sby` | `prove_vpu_fp64_trap` | **Unbounded k-induction** (`depth 3`) | `mcu_vpu_128.sv` + `mcu_fp_lane.sv` + `mcu_fp_divsqrt.sv` (`ICG_EN=0`, `-DGOWIN_FPGA_FIT`) | Decoder cutpoint contract from `mcu_id_rf_stage.sv:1283`: `req_is_fp_i && req_vsew_i == 3'd3 -> req_fp_fmt_i == 2'd0 (FP_FMT_D)`. Proves 1-cycle `rsp_valid_o && rsp_illegal_o && rsp_fp64_trap_o` with `int_vrf_we_c == 0`, universal `!int_vrf_we_c` on any illegal op, widening-op illegal trap, and Zero-Dark-Silicon `vpu_fp_clken_o == 0` when `FS=VS=Off` and idle |
| `w15_vpu_linux_chimera_iso_v58.sby` | `cover_vpu_fp64_trap` | Cover (`depth 4`) | Same | Reaches `2/2` covers (steps 2..3) |
| `w15_vpu_linux_chimera_iso_v58.sby` | `prove_nano_fp64_zero` | **Universal 1-step over all `2^112` uops** (`depth 1`) | `mcu_chimera_v32_nano_wrap.sv` (`UOC_KB=8, OUT_W=2`) + `mosaic_chimera_v32_fe_top_anyseq.sv` | None beyond `setundef -undriven -anyseq` (full unconstrained `2^112` symbolic frontend uop space). Proves `pmu_fp64_insns_o == 0`, `!is_rv64d_fp64` on EVERY output lane and UOC hit, and fail-closed `fp64_blocked_trap_o` for non-trap FP64 uops |
| `w15_vpu_linux_chimera_iso_v58.sby` | `cover_nano_fp64_zero` | Cover (`depth 1`) | Same | Reaches `3/3` covers (`out_valid_o[0]`, `fp64_blocked_trap_o`, `uoc_hit_o`) |
| `w15_vpu_linux_chimera_iso_v58.sby` | `5` mutants (`mutant_*`) | BMC (`expect fail`) | Staged copies of `mcu_csr_pmu_trap.sv`, `mcu_vpu_128.sv`, `mcu_chimera_v32_nano_wrap.sv` | **5 / 5 KILLED** (`csr_vs_off_allow`, `csr_umode_bypass`, `csr_ucsr_sandbox_drop`, `vpu_allow_fp64`, `nano_allow_fp64`) |
| `hyperpio_vendored_4invariants.sby` | `pin_conflict_arb`, `reset_x_clean`, `wb_csr_bridge_proto` | **Unbounded k-induction** (`depth 12`) | Integrated `pio_core.sv` + `tang_hyperpio_wb_bridge.sv` | Priority arbitration (`FORMAL_PIN_ARB`), quiet-state POR reset, WB-to-CSR alignment/stability |
| `hyperpio_vendored_4invariants.sby` | `sm_slot_isolation` + `_cover` | Two-copy relational miter **BMC `depth 8`** + cover | Two instances of integrated `pio_core.sv` (`NUM_SM=2, PIO_PINS=8, IMEM_DEPTH=8, HYPER_V2_EN=1, DMEM_WORDS=4, FIFO_DEPTH=2`) | **Explicitly documented HyperPIO partition assumptions:** (a) SM0 IMEM `[0..3]` identical across copies and excludes intentional shared channels (`IRQ=0xB`, `XFER/DMEM=0xE`, `ADV_IO=0xF`, `WAIT=0x1`, `JMP=0x0`, `CALL=0xD`, `MOV dst=PC/EXEC`); (b) SM1 IMEM `[4..7]` and `sm_inj_i_q[1]` exclude cross-SM `IRQ=0xB` and `XFER=0xE` (note: Bitwuzla discovered a real SM1 self-modifying gadget `MOV EXEC, INWIN -> XFER` that reaches SM0's TX FIFO if `sm_inj_i_q[1]` is unconstrained — proving why `XFER` is an explicit cross-SM channel!); (c) active SM0 sets `in_base == 0, 1 <= in_count <= 4` (since `in_count == 0` selects all 8 pins in HyperPIO); (d) SM1 does not drive SM0's pin slice `[3:0]`. Non-vacuity cover reached at **step 7** (`sm0_tick_a && sm_en_q[0] && pio_o_a[7:4] != pio_o_b[7:4]`) |

#### Layer 2b: Existing W1.5 SBY Regression Sweep (`71 / 71` PASS on Integrated v5.8 RTL)

| Suite Directory | `.sby` Files | Task Count | Verified Status on v5.8 RTL |
| --- | --- | --- | --- |
| `verify/formal_w15_a0/` | `asic_hybrid_rf_a0`, `axi4_smarthub_a0`, `i08_sandbox_agu_a0`, `mcu_amo_alu_a0`, `mcu_muldiv_karatsuba_a0`, `tang_l2_flush_a0` | `41` tasks | **41 / 41 PASS (`rc=0`)** |
| `verify/formal_w15_mmu_a0/` | `w15_mmu_a0`, `w15_mmu_wrap_a0` | `12` tasks | **12 / 12 PASS (`rc=0`)** |
| `verify/formal_v56_snoop/` | `v56_l0_snoop`, `v56_l1d_snoop` | `11` tasks | **11 / 11 PASS (`rc=0`)** |
| `verify/formal_w15_v57_nano/` | `w15_nano_v32_wrap` | `7` tasks | **7 / 7 PASS (`rc=0`)** |
| **Regression Total** | **11 `.sby` files** | **71 tasks** | **71 / 71 PASS (`rc=0`)** (superset of v5.7 `66`-task baseline) |

---

### Red Line 3: What Is Covered by Simulation, Differential Fuzz, & FPGA/ASIC Flows (Outside Formal Scope)

Layer 1 and Layer 2 **do NOT prove** the following properties, which are owned by simulation, synthesis, and hardware verification suites:

1. **Multi-million-cycle full-chip integration & software workloads:** Full `tang_console_138k_soc_top` Linux-RT boot sequences, eBPF XDP 16-frame datapath (`verify/v58_edge_stress` Suite A), HyperPIO full-duplex UART / I2C / SPI / WS2812 / USB-LS / 10BASE-T wire-protocol bit-exact traces (Suite B), and S-mode Linux-RT CLINT + PLIC + NS16550A + Sv39 + lazy VPU context-switch firmware (Suite C).
2. **End-to-end 128-bit VPU & scalar FP32/FP16/BF16 numerical accuracy:** IEEE-754 rounding bit-exactness across GEMV / FIR / Softmax / widening `vwmacc*` kernels (covered by Verilator differential reference checks in `verify/v58_edge_stress`).
3. **HyperPIO `.pio` firmware schedule / WCET assembly checks:** Verified statically by `tools/hyperpio/pioasm.py --verify-wcet` (`7/7` programs) and dynamically in Suite B.
4. **Physical implementation, STA, CDC metastability MTBF, and silicon power/thermal:** Covered by `slang -Werror`, Verilator `-Wall`, Yosys `read_slang` (`0` latches, `0` `$div`/`$mod`), Gowin GW5A / Vivado VU9P synthesis & STA, and hardware `SYSMONE4` over-temperature protection (`OT_UPPER <= 95 C`, soft alarm `>= 85 C` with 8-cycle synchronous reset flush before `BUFGCE` freeze).
5. **External `mtimecmp` U-mode isolation:** `w15_clint.sv` is a memory-mapped Wishbone slave without privilege wires; U-mode isolation of `0x0200_4000` (`mtimecmp`) relies on the `Sv39` page table + `PMP` configuration (proved at the MMU/PMP layer in `SandboxI08Sv39.lean` + `w15_mmu_a0.sby` / `w15_mmu_wrap_a0.sby`), while `CSR_TIME` (`0xC01`) read-only protection is proved directly in `w15_vpu_linux_chimera_iso_v58.sby`.

---

### Red Line 4: Non-Vacuity & Negative-Control Mutant-Kill Ledger

Every new v5.8 SBY suite pairs positive proofs with (a) reachable `cover` witnesses and (b) negative-control real-RTL mutants (`expect fail`) applied to SBY's staged copies. **All 13 / 13 mutants were KILLED (`DONE (FAIL, rc=0)`):**

| # | Suite | Mutant Task Name | Injected Real-RTL Fault | Kill Result |
| --- | --- | --- | --- | --- |
| 1 | `hyperpio_wb_bridge_v58` | `mutant_wb_ack_no_cyc_gate` | Drop `wb_cyc_i` gate on `wb_ack_o` in `tang_hyperpio_wb_bridge.sv` | **KILLED** (`FAIL, rc=0`) |
| 2 | `hyperpio_wb_bridge_v58` | `mutant_od_drive_high` | Drive `uio_out` high when `OPEN_DRAIN` active in `tang_hyperpio_wb_bridge.sv` | **KILLED** (`FAIL, rc=0`) |
| 3 | `hyperpio_wb_bridge_v58` | `mutant_w1c_beats_set` | Let W1C clear beat simultaneous IRQ set edge in `tang_hyperpio_wb_bridge.sv` | **KILLED** (`FAIL, rc=0`) |
| 4 | `hyperpio_wb_bridge_v58` | `mutant_abort_hang` | Hold `wb_pend_q` sticky after `wb_cyc_i` drop in `tang_hyperpio_wb_bridge.sv` | **KILLED** (`FAIL, rc=0`) |
| 5 | `w15_clint_plic_rt_v58` | `mutant_clint_stale_mtip` | Delay `mtip_o` behind `mtime >= mtimecmp` in `w15_clint.sv` | **KILLED** (`FAIL, rc=0`) |
| 6 | `w15_clint_plic_rt_v58` | `mutant_clint_msip_alias` | Remove `+0x0004` byte-lane guard on `msip_q` in `w15_clint.sv` (reproduces live SBY bug!) | **KILLED** (`FAIL, rc=0`) |
| 7 | `w15_clint_plic_rt_v58` | `mutant_plic_tiebreak_hi_id` | Reverse PLIC equal-priority tie-break from lowest-ID to highest-ID in `w15_plic.sv` | **KILLED** (`FAIL, rc=0`) |
| 8 | `w15_clint_plic_rt_v58` | `mutant_plic_lose_repend` | Block pending re-latch during `complete` in `w15_plic.sv` | **KILLED** (`FAIL, rc=0`) |
| 9 | `w15_vpu_linux_chimera_iso_v58` | `mutant_csr_vs_off_allow` | Bypass `mstatus_vs_on_c` gate on `CSR_VSTART..CSR_VLENB` in `mcu_csr_pmu_trap.sv` | **KILLED** (`FAIL, rc=0`) |
| 10 | `w15_vpu_linux_chimera_iso_v58` | `mutant_csr_umode_bypass` | Force `priv_ok_v = 1'b1` in `mcu_csr_pmu_trap.sv` (U-mode writes M/S CSRs) | **KILLED** (`FAIL, rc=0`) |
| 11 | `w15_vpu_linux_chimera_iso_v58` | `mutant_csr_ucsr_sandbox_drop` | Drop `[P2-CORE-UCSR-SANDBOX]` guard on `0x805..0x808` in `mcu_csr_pmu_trap.sv` | **KILLED** (`FAIL, rc=0`) |
| 12 | `w15_vpu_linux_chimera_iso_v58` | `mutant_vpu_allow_fp64` | Drop `(req_fp_fmt_i == FP_FMT_D)` in `mcu_vpu_128.sv` | **KILLED** (`FAIL, rc=0`) |
| 13 | `w15_vpu_linux_chimera_iso_v58` | `mutant_nano_allow_fp64` | Disable `is_fp64_req_v` fail-closed trap in `mcu_chimera_v32_nano_wrap.sv` | **KILLED** (`FAIL, rc=0`) |

**Real Bugs Caught During Formal Verification (Non-Vacuity Proof-in-Action):**
1. **Real RTL Bug Found & Closed (`w15_clint.sv:79-85`):** `w15_clint_plic_rt_v58.sby` produced a live Bitwuzla counterexample showing that a 64-bit Wishbone write to `+0x0004` with `wb_sel_i = 8'b1000_1111` leaked `wb_sel_i[0]` into `msip_q` (`+0x0000`). Reported immediately, fixed in RTL (`eff_sel_c[3:0]` masked to `4'h0` when `wb_adr_i[2] == 1`), and permanently locked with negative-control mutant `mutant_clint_msip_alias`.
2. **Real Harness Vacuity Caught by Negative-Control Mutant (`mutant_nano_allow_fp64`):** During development of `formal_v58_nano_fp64_zero`, `mutant_nano_allow_fp64` initially passed because `depth 1` combined with `if (!f_past_valid) assume (rst_i)` only evaluated step 0 under reset! Removing the reset assumption and adding fail-closed trap assertions + 3 reachability covers closed the vacuity immediately.
3. **HyperPIO Self-Modifying Cross-SM Gadget Characterized (`sm_slot_isolation`):** Bitwuzla synthesized a 6-cycle trace where SM1 executed `MOV EXEC, INWIN` (`0x5810`) to dynamically inject `0xEC00` (`XFER`), writing into SM0's TX FIFO without `0xE` ever appearing in SM1's static IMEM. This proved the exact hardware security boundary of HyperPIO's `XFER` channel and led to explicitly framing `sm_inj_i_q[1]` alongside `imem_q[4..7]`.

---

## Complete Lean 4 Theorem Inventory (51 Theorems, 0 `sorry`, 0 Mathlib)

Exact output verified by `python3 -B formal/lake_wingra_v58_lean/audit_axioms.py`:

- **`LakeWingraV58.ChimeraRtAndStack` (24 theorems):** `mod_add_ne_self`, `regWindowPrefix_length`, `regWindow_length`, `regWindowPrefix_congr`, `regWindowPrefix_cons_shift`, `spill_conserves_arch_stack`, `fill_conserves_arch_stack`, `flush_steps_conserves_arch_stack`, `push_refines_spec`, `pop_refines_spec`, `push_auto_refines_spec`, `regWindowPrefix_getElem`, `uoc_tos_relative_resolution_exact`, `uoc_tos_hdr_ok_bounds`, `stack_trace_refinement`, `take_succ_eq_append`, `execPrefix_succ`, `upcInv_init`, `upcInv_step`, `upc_preempt_resume_exact_once`, `upc_preempt_resume_exact_once_hw8`, `wcet_preempt_le_8`, `wcet_hook_inline_1_cycle` *(pure kernel: `[]` axioms)*, `wcet_preempt_vpu_non_aborting`.
- **`LakeWingraV58.SandboxI08Sv39` (13 theorems):** `i08_66bit_no_signed_overflow`, `i08_v32_linmem_oob_iff_spec`, `i08_zero_wraparound_bypass_unsigned`, `i08_zero_underflow_bypass_signed_ebpf`, `i08_parameterized_width_general`, `sp_spill_fill_65bit_exact`, `sv39_invalid_pte_rejects`, `sv39_u_mode_isolation`, `sv39_s_mode_smep_and_sum`, `sv39_permission_monotonicity`, `pmp_default_deny_su`, `pmp_first_match_locked_enforces_all_privs`, `p0_core_01_composed_sandbox_safety`.
- **`LakeWingraV58.HyperPioRtContract` (14 theorems):** `open_drain_zero_contention`, `reset_clamps_all_pins_tristate`, `sticky_w1c_no_lost_irq_edge`, `plicScan_spec`, `plic_claim_priority_and_tiebreak`, `plic_claim_starvation_free_highest_prio`, `plic_atomic_claim_isolation`, `plic_context_isolation`, `hyperpio_plic_core_e2e_rt_bound`, `hyperpio_usb_e2e_framing_exact`, `manchester_frame_dc_balanced_and_exact`, `clkdiv_n_steps_bounded`, `crc_stream_append_hom`, `hyperpio_crc_golden_vectors_pure_kernel`.
