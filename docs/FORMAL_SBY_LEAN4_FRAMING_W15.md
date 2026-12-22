# Lake Wingra v5.8 Dual Formal Verification (`SymbiYosys` + `Lean 4`) & Trust-Boundary Framing Guide

This document presents the publication-grade **Layered Formal Verification Pyramid** for **MosaicRV `Lake Wingra` (W1.5) v5.8**, recording every Layer 1 `Lean 4.19.0` unbounded theorem (`51/51 PASS`, `0` `sorry`, `0` Mathlib, `0` `ofReduceBool`/`bv_decide`), every Layer 2 `SymbiYosys` real-RTL proof (`100/100 PASS`, `39` real-RTL mutants KILLED), every audited cutpoint and `assume`, and the four explicit **Trust-Boundary Framing Redlines** separating formal guarantees from simulation and physical implementation.

Canonical machine-readable receipts & ledger:
- [`products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/formal_w15_v58/receipts_w15_v58_formal.json`](../products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/formal_w15_v58/receipts_w15_v58_formal.json) (`overall_pass = true`)
- [`formal/lake_wingra_v58_lean/FORMAL_FRAMING_LEDGER.md`](../formal/lake_wingra_v58_lean/FORMAL_FRAMING_LEDGER.md)

---

## 1. Layered Formal Verification Pyramid

Neither `SymbiYosys` nor `Lean 4` alone eliminates every verification blind spot:
- **`SymbiYosys` (`yosys-slang` `read_slang` + `Bitwuzla` / `Z3` / `ABC`)** operates directly on unmodified, synthesizable SystemVerilog RTL (zero manual RTL-to-model translation drift), but cannot quantify over unbounded architectural parameters (`forall K >= 1`, arbitrary recursion depth, arbitrary PLIC source count `N`, arbitrary frame length).
- **`Lean 4.19.0`** proves unbounded, universally quantified algebraic and protocol theorems inside a small trusted kernel with automated `#print axioms` verification, but proves properties of formal models rather than raw SystemVerilog syntax.

`Lake Wingra` v5.8 pairs both layers with reachable non-vacuity covers and compile-time negative-control real-RTL mutant killing:

```mermaid
flowchart TB
    L1["Layer 1: Lean 4.19.0 Machine-Checked Unbounded Theorems (formal/lake_wingra_v58_lean/)\n51/51 Theorems PASS | 0 Mathlib | 0 sorry | 0 ofReduceBool\nAxioms strictly subset of {propext, Classical.choice, Quot.sound} (1 pure-kernel 0-axiom theorem)\nChimeraRtAndStack (24) | SandboxI08Sv39 (13) | HyperPioRtContract (14) | AxiomAudit"]
    L2["Layer 2: SymbiYosys Real Synthesizable SV RTL Proofs (100/100 Tasks PASS, 39 Mutants KILLED)\nNew v5.8 Suites (29/29 PASS, 21/21 Covers, 13/13 Mutants KILLED):\n  hyperpio_wb_bridge_v58 (7/7) | w15_clint_plic_rt_v58 (6/6)\n  w15_vpu_linux_chimera_iso_v58 (11/11) | hyperpio_vendored_4invariants (5/5)\nExisting W1.5 Regression Sweep on v5.8 RTL (71/71 PASS, 26 Mutants KILLED)"]
    L3["Layer 3: Verilator Cycle-Accurate Full-Core & Full-SoC Co-Sim + Static Governance\nSuite A (Edge-IoT + 128b VPU) | Suite B (HyperPIO Wire BFMs) | Suite C (Sv39 Linux-RT)\nR01 == 0 (66 Chimera + 82 Local RTL) | Yosys read_slang 0 Latches / 0 $div-$mod"]

    L1 -->|"Explicit Audited Cutpoint Correspondence\n(FORMAL_FRAMING_LEDGER.md)"| L2
    L2 -->|"21/21 Non-Vacuity Cover Witnesses +\n39/39 Killed Real-RTL Mutants"| L3
```

---

## 2. Explicit Four-Redline Trust-Boundary Framing

Every formal claim in `Lake Wingra` v5.8 obeys four strict, non-overlapping framing redlines:

1. **Redline 1 — Explicit Manual Cutpoint Between `Lean 4` and Hand-Written SV RTL (No Overclaimed End-to-End Extraction):**
   - Production RTL is hand-written synthesizable SystemVerilog rather than code extracted from a single unified Lean/HDL AST. `Lean 4` proves unbounded algebraic/protocol properties of explicit functional models, while `SymbiYosys` proves concrete bit-exact invariants directly on unmodified SV RTL modules. The mapping between RTL cutpoints and Lean 4 models is an explicit audited manual correspondence boundary within the TCB (alongside `yosys-slang`, `Bitwuzla`/`Z3`/`ABC`, and the `Lean 4.19.0` kernel).
   - **Explicit `CORE_WAIT_VPU` Preemption Boundary:** `wcet_preempt_le_8` strictly bounds the Chimera-Nano v3.2 frontend + scalar/Hook backend (`<= 8` cycles when `busBeat <= 6`, with `CORE_WAIT_MD` aborting `DIV/REM` in `1` cycle and `wcet_hook_inline_1_cycle` proved with `0` axioms). In contrast, `mcu_core_top.sv` (`CORE_WAIT_VPU`) executes an already-launched multi-beat `mcu_vpu_128` instruction to completion (`vpu_rsp_v_w`) before taking an IRQ; this non-aborting tail is explicitly formalized as `wcet_preempt_vpu_non_aborting` (`wcet_preempt_frontend + T_vpu`) rather than hidden behind an overclaimed `<= 8`-cycle global bound.
2. **Redline 2 — Exact SBY Proof Strength (`k-induction` vs Finite `BMC`) & Audited `assume` Ledger:**
   - Every `.sby` suite explicitly separates unbounded `k-induction` (`prove`), universal `2^112`-uop 1-step proofs, and finite-depth `bmc`, enumerates every environmental `assume` (including Classic + Pipelined Wishbone B4 master stability and explicit HyperPIO `sm_slot_isolation` cross-SM `XFER`/`IRQ` partitioning), and requires reachable `cover` witnesses (`21/21` reached) proving no `assume` vacuously eliminates failure states.
3. **Redline 3 — Binary Synchronous Scope (Orthogonal to Simulation, STA & Analog Signoff):**
   - Formal proofs operate strictly under two-state synchronous digital semantics. Multi-million-cycle Edge-IoT/Linux-RT workloads, end-to-end VPU IEEE-754 numerical rounding across GEMV/FIR/Softmax kernels, `.pio` wire waveforms, multi-corner STA, CDC metastability MTBF, DRC/LVS, and physical power/EM side channels lie outside formal scope and are verified by Suites A/B/C, `pioasm.py --verify-wcet`, `slang -Werror`, Yosys, and hardware `SYSMONE4` thermal guards.
   - Note on `mtimecmp` U-mode isolation: `w15_clint.sv` is a memory-mapped Wishbone slave without privilege wires; U-mode isolation of `0x0200_4000` is enforced at the `Sv39` + `PMP` layer (proved in `SandboxI08Sv39.lean` + `w15_mmu_a0.sby` / `w15_mmu_wrap_a0.sby`), while `CSR_TIME` (`0xC01`) read-only enforcement is proved directly in `w15_vpu_linux_chimera_iso_v58.sby`.
4. **Redline 4 — Mandatory Negative-Control Mutant Killing & Live Bug-Catch Proof-in-Action:**
   - Every new v5.8 SBY suite includes staged-copy real-RTL fault injections (`expect fail`) — **`13/13` v5.8 mutants KILLED** (`39/39` combined with regression suites) — proving the assertions catch real defects rather than passing vacuously.

---

## 3. Layer 1 — `Lean 4.19.0` Unbounded Theorem & Axiom Audit (`51 / 51 PASS`)

| Module (`formal/lake_wingra_v58_lean/LakeWingraV58/`) | Theorems | SHA-256 Prefix | Proved Unbounded Invariants | `#print axioms` Audit |
| :--- | :---: | :---: | :--- | :--- |
| **`ChimeraRtAndStack.lean`** | **`24`** | `198eca2c` | Arbitrary `K >= 1` stack conservation (`archStack == memStack ++ regWindow` across spill/fill/flush/push/pop), `I09` ToS-relative UOC bijection, exact-once `upc` preempt/resume equivalence (`0 <= upc < L`), two-part RT bound (`wcet_preempt_le_8`, `wcet_hook_inline_1_cycle`, `wcet_preempt_vpu_non_aborting`) | Strictly subset of `{propext, Classical.choice, Quot.sound}`; **`wcet_hook_inline_1_cycle` = `[]` (`0` axioms)** |
| **`SandboxI08Sv39.lean`** | **`13`** | `5b8aa7f7` | 66-bit `v32_linmem_oob` zero unsigned wraparound (Wasm) & zero signed underflow (eBPF `[R10 - off]`), parameterized `(W+2)` generalization, 65-bit `SP_BOUND` exactness, `Sv39` U/S/SMEP/SUM permission monotonicity, `PMP` default-deny/locked first-match, `P0-CORE-01` composed sandbox safety | Strictly subset of `{propext, Classical.choice, Quot.sound}` (`0` `sorry`, `0` `ofReduceBool`) |
| **`HyperPioRtContract.lean`** | **`14`** | `919cfa3e` | Hardware open-drain zero contention `(oe & out) == 0`, reset tri-state clamp, sticky W1C no-lost-edge, parameterized `N`-source PLIC priority + lowest-ID tie-break + highest-priority starvation freedom + context isolation, HyperPIO->PLIC->Core RT latency composition, USB bit-stuff/NRZI invertibility, Manchester DC balance, `16.8` clkdiv error `< 1` tick, CRC stream homomorphism & golden CRC-32-IEEE `0xCBF43926` / CRC-16-USB `0xB4C8` | Strictly subset of `{propext, Classical.choice, Quot.sound}` (`0` `sorry`, `0` `ofReduceBool`) |
| **`AxiomAudit.lean`** | **CI Gate** | `a94d01a5` | Builds with `-DwarningAsError=true`, audits all `51/51` theorems via `#print axioms`, fails on any `sorryAx`, `ofReduceBool`, or custom axiom (`1.19s` elapsed, `rc=0`) | **PASS (`forbidden_axioms = []`)** |

### Cutpoint Correspondence Matrix (Layer 1 Lean 4 <-> Layer 2 Real SV RTL)

| Lean 4 Model Group | Real SystemVerilog RTL Cutpoint | Mechanically Cross-Checked in Layer 2 SBY? |
| :--- | :--- | :--- |
| `v32_linmem_oob` (`SandboxI08Sv39.lean`) | `rtl/mcu_core/mcu_chimera_v32_nano_wrap.sv`, `rtl/mcu_core/mcu_ex_stage.sv` | **YES** (`w15_nano_v32_wrap.sby`, `i08_sandbox_agu_a0.sby`) |
| `Sv39` + `PMP` (`SandboxI08Sv39.lean`) | `rtl/mcu_core/mcu_mmu_wrap.sv`, `mosaic_ptw.sv`, `mosaic_pmp.sv` | **YES** (`w15_mmu_a0.sby`, `w15_mmu_wrap_a0.sby`) |
| `open_drain`, `reset_tristate`, `sticky_w1c` (`HyperPioRtContract.lean`) | `rtl/periph/hyperpio/tang_hyperpio_wb_bridge.sv`, `pio_core.sv` | **YES** (`hyperpio_wb_bridge_v58.sby`, `hyperpio_vendored_4invariants.sby`) |
| `plicScan`, `plic_claim_*`, `plic_ctx_iso` (`HyperPioRtContract.lean`) | `rtl/linux_soc/w15_plic.sv`, `rtl/linux_soc/w15_clint.sv` | **YES** (`w15_clint_plic_rt_v58.sby`) |
| `RegWindow`, `upc`, `wcet_preempt*` (`ChimeraRtAndStack.lean`) | `rtl/chimera_v32/mosaic_chimera_microstate_v32.sv`, `mcu_chimera_v32_nano_wrap.sv`, `mcu_core_top.sv` | **Partial** (`bmc_wrap_live_e2e` depth 8 + `prove_warm_clk_and_pmu`; `CORE_WAIT_VPU` tail inspected + Verilator-verified) |
| USB bit-stuff/NRZI, Manchester, `16.8` clkdiv, CRC (`HyperPioRtContract.lean`) | `rtl/periph/hyperpio/pio_sm.sv`, `tools/hyperpio/programs/*.pio` | **Cross-checked via `pioasm.py --verify-wcet` (`7/7`) + Verilator Suite B** |

---

## 4. Layer 2 — `SymbiYosys` Real RTL Proofs & Negative-Control Mutant Kill Ledger (`100 / 100 PASS`)

### 4.1 New `Lake Wingra` v5.8 SBY Suites (`verify/formal_w15_v58/`: `29 / 29 PASS`, `21 / 21` Covers, `13 / 13` Mutants KILLED)

| Suite (`.sby`) | Target Real RTL | Tasks | Proof Strength & Audited `assume`s | Covers & Mutants |
| :--- | :--- | :---: | :--- | :--- |
| **`hyperpio_wb_bridge_v58.sby`** | `tang_hyperpio_wb_bridge.sv` + `pio_core.sv` + `pio_sm.sv` + `pio_fifo.sv` | **`7/7 PASS`** | `prove_bridge`: **Unbounded k-induction** (`depth 6`); `bmc_bridge`: BMC (`depth 16`, `-DFORMAL_DMEM_EXACT`). Assumes Classic + Pipelined WB B4 master stability (`cyc && stb && stall -> stable(...)`, `!cyc -> !stb`). Proves `ack` gating, `<= 2c` DMEM response, abort recovery, POR tri-state clamp, open-drain `(uio_oe & uio_out) == 0`, sticky W1C set-wins-over-clear | **`5/5` covers** reached; **`4/4` mutants KILLED** (`wb_ack_no_cyc_gate`, `od_drive_high`, `w1c_beats_set`, `abort_hang`) |
| **`w15_clint_plic_rt_v58.sby`** | `w15_clint.sv` + `w15_plic.sv` | **`6/6 PASS`** | `prove_clint_plic`: **Unbounded k-induction** (`depth 8`). Assumes Classic + Pipelined WB B4 contract + word-aligned `wb_adr_i[1:0] == 2'b00`. Proves monotonic `+1` `mtime`, exact `mtip_o == (mtime >= mtimecmp)` across 64b split writes, `+0x0004` non-aliasing to `msip_q`, PLIC highest-prio > threshold + lowest-ID tie-break, atomic claim clear, level re-pend on complete, M/S context isolation | **`5/5` covers** reached; **`4/4` mutants KILLED** (`clint_stale_mtip`, `clint_msip_alias`, `plic_tiebreak_hi_id`, `plic_lose_repend`) |
| **`w15_vpu_linux_chimera_iso_v58.sby`** | `mcu_csr_pmu_trap.sv` + `mcu_vpu_128.sv` + `mcu_chimera_v32_nano_wrap.sv` | **`11/11 PASS`** | `prove_csr_linux_iso`: **Unbounded k-induction** (`depth 4`: `MISA.D==0 && MISA.V==0`, `VS/FS==Off` traps, VFP `FS` dirtying, `vse*` non-spurious `VS` clean, U-mode isolation on M/S CSRs + `CSR_TIME` + `0x805..0x808`, Priv 3.1.9 `mip.SEIP`); `prove_vpu_fp64_trap`: **Unbounded k-induction** (`depth 3`, `mcu_vpu_128` 1c `SEW=64` FP64 trap + `int_vrf_we_c==0` + `vpu_fp_clken_o==0` when idle & `FS=VS=Off`); `prove_nano_fp64_zero`: **Universal `2^112`-uop proof** (`depth 1`) | **`10/10` covers** (`5+2+3`) reached; **`5/5` mutants KILLED** (`csr_vs_off_allow`, `csr_umode_bypass`, `csr_ucsr_sandbox_drop`, `vpu_allow_fp64`, `nano_allow_fp64`) |
| **`hyperpio_vendored_4invariants.sby`** | Integrated `rtl/periph/hyperpio/pio_core.sv` + `tang_hyperpio_wb_bridge.sv` | **`5/5 PASS`** | `pin_conflict_arb`, `reset_x_clean`, `wb_csr_bridge_proto`: **Unbounded k-induction** (`depth 12`); `sm_slot_isolation`: 2-copy relational miter **BMC `depth 8`** over unconstrained initial IMEM with explicit cross-SM `IRQ`/`XFER`/`sm_inj_i_q[1]` partition assumptions | **`1/1` cover** reached at step 7 (`sm0_tick_a && sm_en_q[0] && pio_o_a[7:4] != pio_o_b[7:4]`) |

### 4.2 Full Combined SBY Regression Sweep (`100 / 100 PASS`, `39` Real-RTL Mutants KILLED)

| Suite Family | `.sby` Files | Tasks Passed | Real-RTL Mutants KILLED | Status |
| :--- | :---: | :---: | :---: | :---: |
| **New `verify/formal_w15_v58/`** | `4` | **`29 / 29`** | **`13`** | **PASS (`rc=0`)** |
| **`verify/formal_w15_a0/`** | `6` | **`41 / 41`** | `14` | **PASS (`rc=0`)** |
| **`verify/formal_w15_mmu_a0/`** | `2` | **`12 / 12`** | `6` | **PASS (`rc=0`)** |
| **`verify/formal_v56_snoop/`** | `2` | **`11 / 11`** | `6` | **PASS (`rc=0`)** |
| **`verify/formal_w15_v57_nano/`** | `1` | **`7 / 7`** | `0` | **PASS (`rc=0`)** |
| **Combined W1.5 v5.8 SBY Total** | **`15`** | **`100 / 100`** | **`39`** | **PASS (`rc=0`)** |

### 4.3 Real Bugs & Vacuities Caught Live by Formal Verification (Non-Vacuity Proof-in-Action)

1. **Real RTL Bug Caught & Closed (`w15_clint.sv:79-85`):** `w15_clint_plic_rt_v58.sby` (`prove_clint_plic`, step 3) produced a live Bitwuzla counterexample proving that a Wishbone write to `+0x0004` (`wb_adr_i[2] == 1`) with `wb_sel_i = 8'b1000_1111` leaked `wb_sel_i[0]` into `msip_q` (`+0x0000`). Patched immediately by masking `eff_sel_c[3:0] = 4'h0` whenever `wb_adr_i[2] == 1`, and locked permanently by `mutant_clint_msip_alias`.
2. **Real Harness Vacuity Caught by Negative-Control Mutant (`mutant_nano_allow_fp64`):** During harness bring-up, `mutant_nano_allow_fp64` initially passed because `depth 1` plus `if (!f_past_valid) assume (rst_i)` evaluated only step 0 under reset. Removing the reset assumption and adding fail-closed trap assertions + 3 reachability covers closed the vacuity immediately.
3. **HyperPIO Self-Modifying Cross-SM Gadget Characterized (`sm_slot_isolation`):** Bitwuzla synthesized a 6-cycle trace where SM1 executed `MOV EXEC, INWIN` (`0x5810`) to dynamically inject `0xEC00` (`XFER`), writing into SM0's TX FIFO without `0xE` appearing in SM1's static IMEM — pinpointing the exact hardware security boundary of HyperPIO's `XFER` channel and motivating explicit framing of `sm_inj_i_q[1]` alongside `imem_q[4..7]`.

---

## 5. Reproducible Formal Commands

```bash
# 1. Build Lean 4.19.0 unbounded proofs & run automated #print axioms audit (51/51 PASS, 0 sorry)
python3 -B formal/lake_wingra_v58_lean/audit_axioms.py --build-dir /tmp/v58_formal_build/lean_lake

# 2. Run ALL v5.8 SymbiYosys RTL proofs (29/29), W1.5 regressions (71/71), R01 & Yosys checks
python3 -B products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/formal_w15_v58/run_w15_v58_formal.py
```
