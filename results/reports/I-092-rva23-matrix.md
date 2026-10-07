# I-092 — Ratified RVA23S64 mandatory clause matrix

**Scope.** The RVA23S64 **mandatory** obligations as `docs/implementation-plan.md`
§3.2.1 defines them, one row per comma-separated item (Sha expanded to its eight
sub-items), each with the plan's three-way requirement (implemented RTL / a
negative case / software discovery), its current status, **one evidence pointer
that can be followed**, and the exact next action when the row is not closed.
RVA23S64 inherits **all** of RVA23U64; the U64 rows are therefore listed first
and are also S64 obligations.

**This is the matrix, not the implementation.** No RTL or config was changed by
this work package.

- Sources frozen for this matrix: `docs/implementation-plan.md` §3.2/§3.2.1/§3.3
  (I-092, I-093, I-098), `docs/validation-plan.md` §V-085–V-087/V-090,
  `config/capability_ladder.json`, `config/status/implementation_status.json`,
  `config/profiles/p{0,1,2,3}.json`, `config/csr/{mode_m,mode_su,mode_pmp,hypervisor}.json`,
  `config/csr/rule_ledger.json`, `config/validation/exclusion_ledger.json`,
  `tests/unit/registry.json`, `results/v043/*`, `results/reports/*`.
- Profile text quoted per row is the §3.2.1 cell for that group.
- Original matrix snapshot taken 2026-10-03; later same-day source/evidence reconciliation
  supersedes the old Zihpm and H/Sha absence statements below. `I-076` now records
  `pmu.zihpm_counts`; live H CSR/two-stage/V=1 candidates exist. This refresh does not
  deliver I-092/I-093/V-085 or establish same-build full-profile acceptance.

## Status vocabulary (strict)

| status | means |
|---|---|
| **Verified** | A **registered case** or a **recorded report** demonstrates this item's own required behaviour — including a negative/control — on the profile that claims it. The item's `spec_clause`, an independent oracle or model, and a failing control are cited. Citations are to the item, never to a broader test. |
| **Impl., unverified** | RTL/CSR for the item exists (or a delivered package covers it) but no case/report at the item's clause level exists, or the only record is on a profile where the item is inapplicable/vacuous. The pointer names the nearest evidence and the missing piece. |
| **Not implemented** | No RTL behaviour and no delivered owner task; includes items whose `isa_target` claims them but whose implementation tasks are not delivered (an **advertisement defect** when the manifest would publish them). |
| **Blocked** | Implementable, but closure waits on an artifact the plan names and the project does not have (an independent controllable coherent agent for V-086; a ratified differential oracle; the V-085/V-086/V-087 verifier packages). |

**An item is never marked Verified because the RTL file exists, because a parent
group passed, or because ACT4/a Linux boot passed.** Two consequences of that
rule are already visible in the record and are called out per row:
`results/v043/dut_results.json` records `core.act_dut` **PASS 127/127** while the
narrative report `results/reports/V-043-act4.md` still says 122/127 (five
divergences) — the machine verdicts are the later record. (`results/unit/core.act_dut/result.json`
was separately rewritten to **FAIL 0/127** after those verdicts; it contradicts the
14:49 machine run and is flagged for the lead, not treated as a DUT regression here.)
`results/unit/{sv39.walk_and_faults,tlb.sfence_vma}/result.json` record **PASS
`profile has no supervisor mode`, checks=1** — a vacuous p0 pass where the case
must run with `--profile p1`, because the campaign ran p0 only (`EX-015`).

### Advertisement is not implementation (U64/S64 mandatory)

`python3 tools/check_profile.py --all` (advertising gated by
`implementation_status.delivered_tasks` for **both** `impl_tasks` and
`verify_tasks`; `tools/mosaic/config_check.py::advertised_capabilities`):

| profile | advertised ISA string | claimed but **not** advertised |
|---|---|---|
| p0 | I, M, Zicsr, Zifencei, **Zicntr, Zihpm** | — |
| p1 | + A, C, Zaamo, Zalrsc | Zicond, Zmmul, CMO, Zicbom, Zicbop |
| p2 | + (none) | F, D, V, Zve64d, Zkt, Zvkt |
| p3 | + (none) | Zimop, Zcmop |

The Zve64d false advertisement is removed: it now requires the complete declared
V/F/D acceptance and I-082, rather than treating cache-coalescer V-062 as vector
ISA proof. F/D use V-050/V-051; V uses V-050–V-060. The final V/RVA23 scope is unchanged.
Zihpm's earlier zero-counter finding is fixed in the `I-076` evidence. Other mandatory
items span accepted base behavior, live candidates and unimplemented/blocked work;
their individual rows and same-build V-085/V-086/V-087 gates remain decisive.

---

## 1. RVA23U64 — base/scalar

Plan text: *"RV64I little-endian、M/A/F/D/C、B（Zba/Zbb/Zbs）、Zicsr、Zihintpause/Zihintntl、Zicond/Zimop/Zcmop/Zcb、Zfa/Zfhmin/Zawrs；逐 opcode/CSR 覆盖正常、边界、异常和软件发现"* (owner I-001/I-093, verify V-085). Negative/observation: *remote FU/redirect/flush must not corrupt architectural values, CSR/fflags, x0 or trap priority; HINT/MOP semantics separated from unsupported encodings.*

| # | Clause | Requirement (impl / negative / discovery) | Status | Evidence pointer | Next action |
|---|---|---|---|---|---|
| M01 | **RV64I little-endian** | per-opcode normal/boundary/exception; endianness; discovery | **Verified** | ACT4 `I` 51/51 — `results/v043/dut_results.json` (verdict PASS 127/127), per-suite in `results/reports/V-043-act4.md` §2; cases `decode.rv64im_reserved` (166734 instr, 0 mismatches), `alu.boundaries`; discovery `tests/programs/audit/check_p0_isa.py` (wired `tests/programs/Makefile:139`); negative = reserved-encoding mutants, `results/reports/I-010-011-decode-alu.md` | Fold into the V-085 per-clause manifest (I-098); add the §3.2.1 remote-FU pairing |
| M02 | **M** | mul/div incl. W-forms, edges, div-by-zero | **Verified** | case `muldiv.kill_and_edges` (76192 shadow comparisons, `results/reports/I-012-muldiv.md`); ACT4 `M` 13/13 (`results/v043/dut_results.json`) | V-085 manifest; independent (non-DUT) oracle for the three unreachable W high-half combos |
| M03 | **A** (AMO + LR/SC) | linearization, reservation progress, main-memory atomics | **Verified** | cases `amo.linearization`, `lrsc.reservation_progress` (`results/reports/I-039-amo.md`, `I-040-lrsc.md`); ACT4 `Zaamo` 18/18, `Zalrsc` 4/4 (`results/v043/dut_results.json`) | V-086 (Ziccamoa/Za64rs closure with an independent agent) |
| M04 | **F** | single-precision op matrix, flags, boxes, NaN/rounding | **Impl., unverified** | cases `fp.operation_matrix`, `fp.precise_flags_and_boxing` (`results/reports/I-049-fpu.md`, `I-050-fp-state.md`); ACT4 F/D/Zfa* **skipped**, `EX-005`; verify task **V-060 not delivered** so F is not advertised (`check_profile.py --all`) | Deliver V-060 independent F/D corpus; add to V-085 |
| M05 | **D** | double-precision op matrix, flags, boxes | **Impl., unverified** | as M04 — `results/reports/I-049-fpu.md`, `I-050-fp-state.md`; ACT4 D skipped `EX-005`; V-060 not delivered | Deliver V-060; V-085 manifest |
| M06 | **C** | 16-bit encodings, boundaries, cross-boundary fetch | **Verified** | case `compressed.cross_boundary` (`results/reports/I-041-compressed.md`); ACT4 `Zca` 32/32; the recorded `mepc[1:0]` IALIGN defect `EX-034` is fixed and covered | V-085 manifest; keep EX-034's fix under the profile/CSR/harness triple |
| M07 | **Zba** (B) | address-generation ops, encodings, negative | **Bounded implementation verified; V-085 open** | Current p3 `core.b_program` PASS778checks/62events/11reserved phases includes SH1/2/3ADD.UW, ADD.UW and SLLI.UW; independent ALU references cover59 operations. The full-width SH*ADD.UW mutant rebuilds/differs/exits1 with a named result mismatch. GNU assembler audits actual encodings; earlier mirrored fixture evidence is superseded. [Current controls](../controls/bitmanip_core/summary.json). | Same-build complete family reference/discovery and V-085 closure |
| M08 | **Zbb** (B) | counts/min/max/rev8/andn/orc/rotates, including RV64 word forms | **Bounded implementation verified; V-085 open** | Current p3 Core and ALU cover standard OP-IMM unary/ORC.B, RV64 OP-32 ZEXT.H, register ROL boundaries, word rotates/counts and reserved selectors. Eight current controls distinguish zero counts, rotate wrap, ORC.B selector, ROL aliases, reserved RORIW bit5, word rotate width/sign and word count width; all clean/different/exit1/named. Earlier nonstandard aliases are removed. Pinned NEMU B smoke compares56 events/4 strict RAM windows, supporting only the bounded subset. | Same-build complete family reference/discovery and V-085 closure |
| M09 | **Zbs** (B) | bset/bclr/binv/bext + immediates | **Bounded implementation verified; V-085 open** | Current p3 Core/ALU cases and high-index mutant retain RV64 shamt32..63 as legal; actual control exits1 at the high-index result mismatch. [Current controls](../controls/bitmanip_core/summary.json). This does not substitute for the full per-instruction V-085 manifest. | Same-build complete family reference/discovery and V-085 closure |
| M10 | **Zicsr** | CSR read/write semantics, legality, trap precision, discovery | **Verified** | case `csr.precise_trap_mret` (21 CSRs, `results/reports/I-019-csr.md`); `csr.rule_ledger` 86 rules/172 examples (`results/reports/V-017-csr.md`); ACT4 `Zicsr` 6/6 | V-085 per-CSR manifest |
| M11 | **Zihintpause** | PAUSE as a defined hint, discovery; HINT vs unsupported encoding | **Impl., unverified** | case `core.zihint_program` (`pause` = the `fence` encoding `0x0100000F`); controls `MOSAIC_CORE_MUTANT_HINT_RD_IGNORED` (a real `add` treated as a HINT) and `_HINT_ILLEGAL` (`pause` refused) -- both observed exit 1. The HINT-versus-illegal split is controlled: a neighbouring non-HINT encoding still traps. **V-085 not delivered**. | V-085 evidence; keep the HINT/illegal split controlled |
| M12 | **Zihintntl** | NTL hints; Zicond-style negative | **Impl., unverified** | case `core.zihint_program` (the four NTL hints are `add x0,x0,x2..x5`; ratified names p1/pall/s1/all); the same two controls. Encodings confirmed against `riscv/riscv-opcodes` `rv_zihintntl`. **V-085 not delivered**. | V-085 evidence |
| M13 | **Zicond** | `czero.eqz/nez`, encodings, negative | **Impl., unverified** | cases `core.zicond_program` (`checks=298`, `reserved_phases=6`); controls `MOSAIC_ALU_MUTANT_6` (`czero.eqz` testing only the low word) and `MOSAIC_CORE_MUTANT_ZICOND_FUNCT3` (funct3 test dropped, so a reserved funct3 executes as `czero.eqz`) -- both observed exit 1. **The ladder's `impl_tasks` was corrected from I-011 to I-093**: it had credited a delivered package with RTL that does not exist, which would have advertised Zicond on V-086 alone. **V-086 not delivered**. | V-086; encoding confirmed against `riscv/riscv-opcodes` `rv_zicond` |
| M14 | **Zimop** | MOP semantics (defined no-op), unsupported-encoding split | **Impl., unverified** | case `core.zimop_program` (`mop.r.0/31`, `mop.rr.0/7` write zero; `rd=x0` discarded); control `MOSAIC_CORE_MUTANT_MOP_RESERVED_LEGAL` observed exit 1 (a reserved sub-encoding accepted). **V-085/V-086 not delivered**. | V-085/V-086 evidence |
| M15 | **Zcmop** | compressed MOP semantics | **Impl., unverified** | case `core.zcmop_program` (`c.mop.1..15` retire writing nothing; even N traps); control `MOSAIC_CORE_MUTANT_ZCMOP_EVEN_LEGAL` observed exit 1. **V-086 not delivered**. | V-086 evidence |
| M16 | **Zcb** | extra compressed loads/stores/bit ops | **Impl., unverified** | case `core.zcb_program` (`retires=36`, `reserved_phases=6`); **six controls** observed exit 1, including `quad1-f3-100-unary-c4-2-110 (reserved) is refused as an illegal decode`. Every instruction reuses an existing path (`c.zext.w`->`add.uw` with a zero addend, `c.not`->`xori -1`, `c.sext.h`->the existing Zbb op). **The field trap was real**: `c.lbu`/`c.sb` take `uimm[1]=encoding[5], uimm[0]=encoding[6]`, reversed relative to the plain `c[6:5]` slice. `compressed.cross_boundary`'s reserved list moved (`0x8000`, `0x9C41` are now `c.lbu`/`c.mul`). **V-085 not delivered**. | V-085 evidence |
| M17 | **Zfa** | scalar FP additions (fli/fminm/rounding-modifier forms) | **Impl., unverified** | cases `core.zfa_program` (p2/p3) + 11 controls observed exit 1 (`tools/run_zfa_controls.py`), incl. `MOSAIC_CORE_MUTANT_FP_RM_RESERVED_LEGAL`. The **FLI constant table is quoted in full** for single and double. Traps found: `fmvh.x.d`/`fmvp.d.x` are **RV32-only and therefore reserved here** (the task card wrongly listed them as forms to implement); `fcvtmod.w.d` is funct7 `0x61`, not `0x31` -- the lane's first encoder used 0x31 and its own case caught it; `fminm`/`fmaxm` NaN the **opposite** way from `fmin`/`fmax`; `fleq`/`fltq` give zero with no invalid flag on a quiet NaN; `fli` shares funct7 with `fmv`. **V-085 not delivered**. | V-085 per-instruction evidence; the reserved RV32-only forms stay reserved |
| M18 | **Zfhmin** | half-precision load/store/convert minimum | **Impl., unverified** | case `core.zfhmin_program` (p2/p3); `flh`/`fsh`/`fmv.x.h`/`fmv.h.x` and the four half conversions. `fmv.x.h` fills the upper XLEN-16 bits with copies of the sign bit and `flh` NaN-boxes, per the manual. **V-085 not delivered**. | V-085 per-instruction evidence |
| M19 | **Zawrs** | `wrs.nto`/`wrs.sto`, wait-reservation semantics | **Impl., unverified** | case `core.zawrs_program` (`wrs.nto`/`wrs.sto` retire without trapping); control `MOSAIC_CORE_MUTANT_WRS_RESERVED_LEGAL` observed exit 1. **The spec permits completing the wait for any reason**, so completing immediately is conformant -- recorded because the opposite is the intuitive reading. **V-085 not delivered**. | V-085 evidence; keep the reserved-funct-field control |

## 2. RVA23U64 — vector and counters

Plan text: *"V（VLEN≥128、ELEN≥64、完整指令/状态）、Zvfhmin/Zvbb、Zicntr/Zihpm；每组追踪 vl/vtype/vstart、FP flags、计数权限/归属"*. Observation: *physical lane migration must not change VLEN/VRF; partial vector trap must be restartable; a uOP/element must not stand in for a per-hart architectural retirement/counter.*

| # | Clause | Requirement | Status | Evidence pointer | Next action |
|---|---|---|---|---|---|
| M20 | **V** VLEN≥128, ELEN≥64, full ISA+state | full instruction/state matrix; vl/vtype/vstart tracking; lane migration invariants; discovery | **Impl., unverified** | Canonical implementation I-049–I-059; verification V-050–V-060. `vec.integrated` is supporting I-082 evidence, not a locally invented work package. Core vector-FP integration exists, but sqrt/FMA/widen/move coverage, independent full-state reference and actual parallel lane configurations remain incomplete; older p0-only results do not establish p2/p3 acceptance. | Full V-050–V-060 matrix, I-082 discovery/core gate and V-085 same-build evidence; memory QoS remains its separate V-063 obligation |
| M21 | **Zvfhmin** | `vfwcvt.f.f.v` f16→f32 and `vfncvt.f.f.w` f32→f16 at SEW=16 | **Impl., unverified** | Parent unit PASS over all 65536 half encodings; `rvv.fp_half_core` PASS at p2/p3 with 115 behavioral checks. Executor six and core five distinct mutants exit 1 with named failures, including the original selector bug and before-rounding UF defect. Report: `results/reports/I-082-zvfhmin.md`. This is verified conversion behavior, not complete Zve32f/V/I-082 or same-build profile discovery. | Complete FP/vector dependencies, discovery/reference and V-085 acceptance |
| M22 | **Zvbb** | vector basic bit-manipulation | **Impl., unverified** | case `core.zvbb_program` (p1/p2/p3) with its controls; encodings confirmed against `riscv/riscv-opcodes` `rv_zvbb`. **V-085 not delivered**. | V-085 per-instruction evidence including the reserved direction |
| M23 | **Zicntr** | mcycle/minstret/cycle/instret increment, permission, per-hart ownership | **Verified** | `csr.precise_trap_mret` counters phase (`results/reports/I-019-csr.md` §counters: write+tick, exact writes); `pmu.trace_accounting` reconciles `minstret` to the retire trace (`results/reports/pmu.trace_accounting.md`); advertised p0–p3; **ACT4 Zicntr skipped `EX-009`/`EX-012`** (no independent corpus) | Add the ACT4 Zicntr corpus or another independent oracle; V-085 |
| M24 | **Zihpm** (hpmcounter3..31) | a counter that **counts a real event**; mhpmevent/mcountinhibit ownership; read-only-zero only where no counter **is** implemented; discovery | **Impl., unverified** | `hpmcounter3..7` count five real events (`dcache_hit`/`miss`/`refill`/`writeback`, `icache_miss`) in the order `config/pmu/p1.json` declares them; `hpmcounter8..31` remain read-only zero and are **recorded as unimplemented**. Case `pmu.zihpm_counts` PASS from a deleted build directory (8 checks, hand-derivable deltas hpm3 0->1, hpm4 0->1, hpm5 0->1, hpm6 0->0, hpm7 1->2, hpm8 0->0); two mutants exit 1. Checked against the specification rather than assumed: Zihpm "comprises **up to** 29" counters and an unimplemented one "may return a constant value". Access controls preserved (`csr.precise_trap_mret`, `privilege.permission_matrix` both PASS). **V-019/V-085 not delivered**. | V-085; the event-to-counter mapping is hardwired (no mhpmevent), which the config records |

## 3. RVA23U64 — timing (DIEL)

Plan text: *"**Zkt 与 Zvkt 均 mandatory**；按各自规范枚举实际已实现且在 DIEL 清单内的标量/向量指令… operand 值不得选择 FU 快慢、route、lease、replay、融合或不同完成策略"* (owner I-093/I-082, verify V-085).

| # | Clause | Requirement | Status | Evidence pointer | Next action |
|---|---|---|---|---|---|
| M25 | **Zkt** (mandatory) | DIEL for the implemented normative scalar subset; fixed opcode/control/competition, vary secret data | **Implemented-scope timing verified; V-085 open** | Current p3 `diel.scalar_core` PASS25567050checks:145 instruction/control records,281 DATA pairs,two routes,81490 phases/81200 comparisons. Independent RV64 results and exact issue/writeback/retire timing include ROLW/RORW/RORIW control variants; current correct-result MUL early-out control rebuilds/differs/exits1 at the intended latency invariant. [DIEL evidence](I-093-diel.md). Optional unimplemented crypto/Zkr and complete normative/profile discovery closure are not claimed. | Same-build full mandatory discovery/reference and V-085 closure |
| M26 | **Zvkt** (mandatory) | DIEL for implemented instructions in the normative list, including inactive/prestart/tail DATA | **Executor timing verified; core boundary open** | Expanded `diel.zvkt_executor` p2/p3 PASS:54 ops/111 forms/11405 cells/116537 packets,9406035 checks. Independent old-vd RMW and fractional source padding sweeps; normative mask-tail allowed calculations. Both correct-result timing controls differ/exit1 and preserve all results/credits/semantic coverage. [DIEL evidence](I-093-diel.md). | Core vector admission/arbitration/completion timing, missing V forms and V-085 full acceptance |

## 4. RVA23U64 — memory (PMA, CMO, atomics)

Plan text: *"Ziccif/Ziccrse/Ziccamoa/Zicclsm/Za64rs、Zic64b/Zicbom/Zicbop/Zicboz；外部 coherent agent、跨 line/page、错误权限/非幂等负例逐项"* (owner I-039/040/042/093, verify V-045/046/086).

| # | Clause | Requirement | Status | Evidence pointer | Next action |
|---|---|---|---|---|---|
| M27 | **Ziccif** | naturally aligned 16/32-bit instruction fetch is single-copy atomic under concurrent modification | **Blocked** | V-086 (owner) **not delivered**; no registered case; needs the independent coherent agent V-086 names; the only fetch visibility evidence is DUT-internal (`V-016`, `results/reports/V-016-pc.md`) | Deliver V-086 + independent agent case |
| M28 | **Ziccrse** | RsrvEventual for fair LR/SC loops in main memory | **Blocked** | `lrsc.reservation_progress` is the DUT's own model (`results/reports/I-040-lrsc.md`); V-086 absent; profile reservation set 8 B (`config/profiles/p1.json`) | V-086 with an independent memory/agent |
| M29 | **Ziccamoa** | atomicity of AMOs to cacheable+coherent main memory (incl. misaligned load/store, ≤64 B reservation) | **Blocked** | V-086 requires an independent controllable coherent agent (V-086 inputs; `EX-019` single-hart); only `amo.linearization` (own model) exists | V-086 |
| M30 | **Zicclsm** | misaligned **load/store** supported in main memory | **Impl., unverified** | case `core.zicclsm_misaligned` PASS from a deleted build directory (the case was blocked by a sibling lane's in-flight edit and re-verified by the integration lead after it landed) and `lsu.misaligned_access` at **779 checks over 472 cycles**, with four controls exiting 1 (`TRAP_ALL_MISALIGN`, `MISALIGN_NO_SPLIT`, `NO_MISALIGN_CHECK`, and the core-level `TRAP_MISALIGN_STORE`). Mechanism: two naturally aligned 8-byte beats, chosen because the memory port's contract is one byte-strobed beat -- **so the 64-byte cache-block boundary falls out for free, since 64 is a multiple of 8**. Still faults: a misaligned access to a non-cacheable or unmapped region (cause 4/6, `tval` = the access address, memory never asked) and a misaligned AMO/LR/SC (cause 6/4/6, the A-extension rule; optional Zama16b not claimed). **p1/p2/p3's `misalignment` config changed from `trap` to `support`** -- a recorded behavioural change -- and p0 is unchanged. **V-085 not delivered**. | V-085; the non-cacheable and misaligned-atomic faults stay as they are |
| M31 | **Za64rs** | reservation set ≤ 64 B and eventually successful | **Impl., unverified** | reservation set 2^3 = 8 B, `require_exact_addr:false` (`config/profiles/p1.json`); `lrsc.reservation_progress` (own model); no Ziccrse/RsrvEventual case | V-086 |
| M32 | **Zic64b** | consistent 64 B cache block | **Impl., unverified** | L1D "64 B line" (`config/pmu/p1.json` source note); no Zic64b case | Add case / V-086 |
| M33 | **Zicbom** | CBO.INVAL/CLEAN/FLUSH/ZAO(+`cbo.*` legality) | **Impl., unverified** | impl I-042/I-043 (ladder), cases `cache.refill_evict_fault`, `cache.integrated_path` (`results/reports/I-042-cache.md`), `mmio.side_effect_model` (`V-019`); ACT4 CMO/`Zicbom` skipped `EX-012`; V-085/V-086 not delivered | V-085/V-086 closure; ACT4 CMO corpus |
| M34 | **Zicbop** | prefetch hints as hints | **Impl., unverified** | impl I-042/I-043; case `prefetch.fault_and_pollution` (`results/reports/I-063-prefetch.md`); ACT4 `Zicbop` skipped `EX-012`; V-086 absent | V-086 |
| M35 | **Zicboz** | CBO.ZERO | **Impl., unverified** | `cbo.zero` implemented with the other CBO instructions; case `core.cbo_program` PASS in the working tree (not only the scratch copy the lane used while the shared tree was broken) and all five controls exit 1 with distinct hashes. Semantics from `cmo.adoc`: `cbo.zero` zeroes a resident line in place and dirties it, and **writes a whole block of zeros to memory when the line is absent**; it is **store-class** for faults (a PMP/PMA refusal is cause 7 with the effective address in `tval`) and **may never raise an address-misaligned exception**. The CBO address goes through `pmm_data_addr`. Control `MOSAIC_CACHE_MUTANT_CBO_ZERO_NOP` exits 1. **V-085 not delivered**. | V-085 evidence |

## 5. RVA23U64/S64 — pointer masking

Plan text: *"Supm 与 Ssnpm 的有效权限配置，至少 PMLEN=0/7，检查 senvcfg.PME/henvcfg.PME、CPU 显式 MMIO、向量/CMO 与 DMA/隐式取指/PTW 反例"* (owner I-094, verify V-087).

| # | Clause | Requirement | Status | Evidence pointer | Next action |
|---|---|---|---|---|---|
| M36 | **Supm** | U-mode PMLEN=0 and 7, senvcfg.PME, CPU-explicit incl. MMIO; implicit/DMA must not mask | **Impl., unverified** | case `pointer_mask.supm_ssnpm` (`scenarios=4 checks=21`, p3) + 3 controls observed exit 1, incl. the WARL one (`writing PMM=11 reads back disabled`). Field is **`senvcfg.PMM`** bits 33:32 WARL, not the draft-era `PME` the plan text uses; PMLEN=0/7 implemented, reserved `01` and unimplemented `11` canonicalise to 00. Transform sits at the data effective-address formation, so the transformed address enters both queues and the trap value follows (PMM=10 with a tagged `0xFE000000DEADB000` faults with `mtval=0x00000000DEADB000`). **Gap, being closed**: `mosaic_core.sv:5406` has `vec_lsu_base = vec_src1_q`, so the **vector** LSU bypasses the transform; CMO addresses unverified. **V-087 not delivered**. | Close the vector (and CMO) address path through the same single transform point, then V-087's origin x access x mode x PMLEN matrix |
| M37 | **Ssnpm** | S-mode PMLEN=0/7, henvcfg.PME, translation-order/privilege correctness | **Impl., unverified** | Per the ratified text `Ssnpm` installs masking for the next lower mode, so `senvcfg.PMM` is the existing U-mode obligation. The partial H CSR implementation now has `henvcfg.STCE`, but not `henvcfg.PMM`; `menvcfg.PMM` (Smnpm, S/HS) and `mseccfg.PMM` (Smmpm, M) are separate unclaimed extensions. **V-087 not delivered**. | V-087; H/Smnpm/Smmpm PMM consumers and controls remain NOT_CLAIMED |

## 6. RVA23S64 — privileged

Plan text: *"Zifencei、Ss1p13、Svbare/Sv39/Svade/Svpbmt/Svinval/Svnapot、Ssccptr/Sstvecd/Sstvala/Sscounterenw/Sstc/Sscofpmf/Ssu64xl；guest/non-guest CSR 与 fault/translation 正反例"* (owner I-044–I-046/I-093, verify V-047–V-049/V-085).

| # | Clause | Requirement | Status | Evidence pointer | Next action |
|---|---|---|---|---|---|
| M38 | **Zifencei** | `fence.i` makes self-modification visible | **Verified** | case `fence.code_and_data_order` (`results/reports/I-037-fence.md`); ACT4 `Zifencei` 1/1 (`results/v043/dut_results.json`) | V-085 manifest |
| M39 | **Ss1p13** | supervisor privilege v1.13 baseline (CSR/permission/trap clauses) | **Impl., unverified** | impl I-044 (rep. `results/reports/I-044-privilege.md`; append "D5 fixed" → passes p0 **and p1**), V-017 (`results/reports/V-017-csr.md`); no Ss1p13-specific case | V-085 per-clause; record the p1 run of `privilege.permission_matrix` (currently `results/unit/…` is the p0 run) |
| M40 | **Svbare** | `satp.MODE=Bare` passthrough | **Impl., unverified** | cell `bare` + `priv-m` in `results/reports/I-045-sv39.md`; no separate case | V-085 |
| M41 | **Sv39** | 3-level walk, permissions, superpages, fault priority, ASID/TLB | **Verified** | `results/reports/I-045-sv39.md` (p1 run: 36 asserted cells, independent `ModelWalk`, 5 failing controls) and `results/reports/I-046-tlb.md` (p1: 33 comparisons, 5 failing controls); **caveat:** currently recorded unit results are p0-vacuous (`profile has no supervisor mode`, checks=1) | Re-record the p1 results into `results/unit/`; V-085 |
| M42 | **Svade** | A=0 / store-with-D=0 **faults** (mandatory; Svadu optional and must not displace it) | **Impl., unverified** | **Svade implemented by REMOVING the hardware A/D update path, not disabling it** -- no `ST_AD_READ`/`ST_AD_WRITE`, `pte_req_we_o` tied to zero, the counter renamed `o_ad_upd_ctr` -> `o_ad_fault_ctr` and the retry counter gone. Svadu stays NOT_CLAIMED. Cases `sv39.walk_and_faults` and `tlb.sfence_vma` PASS from deleted build directories; `tlb.sfence_vma`'s ad-dirty scenario was **re-pinned deliberately** (a store to `D=0` now walks and faults with cause 15) with the reason recorded in each profile's `derived_notes`. Control `AD_HW_UPDATE` exits 1 naming 'expected fault=1, got fault=0'. **V-085 not delivered**. | V-085; Svadu stays NOT_CLAIMED |
| M43 | **Svpbmt** | PTE PBMT bits NCIO/IO semantics | **Impl., unverified** | case `mmu.rva23_extensions` (49 comparisons) PASS: PBMT 0/1/2/3 on leaves at levels 0/1/2, non-leaf non-zero faulting, and the attribute reaching the DUT output. **The PTE's bits 62:61 are the only source of the override**; the platform's PMAs stay configured and PBMT=0 means 'these PMAs decide'. NC and IO reach the L1 data cache path as a per-transaction sideband and are bypassed -- **and IO's stronger ordering is not additionally applied to the serializer, only cacheability is** (stated limitation). Control `PBMT_RESERVED_OK` exits 1. **V-085 not delivered**. | V-085; IO ordering is not claimed |
| M44 | **Svinval** | `sinval.vma`/`sfence.w.inval`/`sfence.inval.ir` | **Impl., unverified** | case `core.svinval_program` PASS from a deleted build directory (task re-attributed from I-092 to **I-093**, which the ladder and plan line 247 both name). Encodings from `svinval.adoc` + `riscv-opcodes`: `SINVAL.VMA` funct7 0x0B, `SFENCE.W.INVAL`/`SFENCE.INVAL.IR` funct7 0x0C rs2=0/1. **The two SFENCEs are unaffected by TVM/VTVM while SINVAL.VMA is not** -- the asymmetry a plausible implementation flattens. Ordering: the spec's 'simpler implementation' -- performed at its own point in program order exactly as an SFENCE.VMA, never skipped or reordered (stronger than required, conforming). Controls in **both** directions: `SVINVAL_NOOP` and `SVINVAL_WINDOW_ONLY` (the forbidden direction). Both TLBs invalidated with direct evidence. **V-085 not delivered**. | V-085 evidence |
| M45 | **Svnapot** | NAPOT PTE (64 KiB) translation | **Impl., unverified** | case `mmu.rva23_extensions` PASS: NAPOT chunks map with correct offsets, N+PBMT together, and reserved `ppn[3:0]` values, N on a non-leaf and N at level 1 all fault. Only the 64 KiB encoding is legal (`ppn[3:0]==4'b1000`), **cross-checked against QEMU's accepted rule**. Control `NAPOT_ANY_PPN` exits 1. **V-085 not delivered**. | V-085 evidence |
| M46 | **Ssccptr** | page-table reads are cacheable and coherent | **Impl., unverified** | PTW reads through the cacheable path but no Ssccptr case; V-085/V-086 not delivered | V-086 |
| M47 | **Sstvecd** | direct (`MODE=0`) trap-vector entry supported | **Impl., unverified** | `stvec` MODE encoding pinned by `csr.rule_ledger` (`results/reports/V-017-csr.md`); direct-mode **use** exercised incidentally, not as a clause case | V-085 |
| M48 | **Sstvala** | `stval` written for all address/access faults | **Impl., unverified** | `trap.precise_state` (`V-014`) and `sf39` fault-`tval` cells (`I-045`); no exhaustive Sstvala clause case | V-085 |
| M49 | **Sscounterenw** | `scounteren` WARL; nonzero hpmcounter-enable bits writable | **Impl., unverified** | `config/csr/mode_su.json` `scounteren` (`warl`); no case; nonzero HPM enable not observed | V-085 |
| M50 | **Sstc** | supervisor/VS timer compare and enable/permission rules | **Impl., unverified** | Historical p1 ready-competitor boundary: 66 total checks and seven controls. Parent p3 H CSR case now PASS1812 cycles: henvcfg.STCE/vstimecmp bank/access hierarchy, modulo64 htimedelta comparison, unsigned/manual/automatic pending and write-edge arming; five different-binary exit1 controls. `results/reports/I-093-interrupt-boundaries.md` and `results/controls/hypervisor_vs_timer/summary.json`. Wide cutover isolates CSR heads, so obsolete dual-CSR controls are not re-pinned. | Core virtual-source retirement boundary plus same-build V-085 discovery/reference acceptance |
| M51 | **Sscofpmf** | HPM overflow/interrupt/filtering and precise boundary | **Impl., unverified** | Parent p1 `sscofpmf.count_overflow` PASS: 42 behavioral/43 total checks; seven distinct controls exit 1. Posted-store overflow and a nonoverflow twin establish a real dual-retire opportunity; whole-boundary/imminent-half mutants release the younger member. OF/gate/read-view controls remain active. Report `results/reports/I-093-interrupt-boundaries.md`. This is not exhaustive guest filtering/discovery/profile evidence. | Guest/privilege filtering and same-build V-085 acceptance |
| M52 | **Ssu64xl** | UXL reports 64-bit U-mode | **Impl., unverified** | XLEN=64 and `privilege_modes [M,S,U]` (`config/profiles/p1.json`); no UXL case | V-085 |

## 7. RVA23S64 — Sha (eight sub-items, each separately accepted)

Plan text: *"Sha=H+Ssstateen+Shcounterenw+Shvstvala+Shtvala+Shvstvecd+Shvsatpa+Shgatpa；VS/VU/HS 下 guest two-stage fault、CSR WARL/权限、vsatp 与 satp 各模式匹配、hgatp SvNNx4 与 Bare 逐条测"*. Observation: *host Linux or host Sv39 does **not** prove Sha.* Owner I-093, verify V-085. The earlier all-absent snapshot is superseded: `config/csr/hypervisor.json` now contains H CSR definitions and live virtualization/mode-parity state. The registered CSR, two-stage, SRET and V=1 translation candidates have recorded p3 results. All rows remain **Impl., unverified** at the complete-profile gate: I-093/V-085 are not delivered; remaining H instructions/source delivery, per-clause controls/discovery and same-build acceptance must be closed. InterruptVirtualisation owns the current interrupt candidate; its unfinished work is not inherited as PASS.

| # | Clause | Requirement | Status | Evidence pointer | Next action |
|---|---|---|---|---|---|
| M53 | **H** | full hypervisor instruction/CSR/translation/trap/interrupt environment | **Impl., unverified** | Parent H CSR/IRQ selector evidence includes aliases, htimedelta and H-coupled Sstc; the latest CSR consumer PASS1812 cycles with five timer controls. HFENCE/HLV/HLVX/HSV, VTVM/VTW/VTSR/HU/SPVP consumers and guest PBMT/CMO/masking controls remain incomplete. Core virtual-source retirement-boundary proof and complete discovery are open. `results/reports/I-093-interrupt-boundaries.md`. | Close missing H/coupled clauses; core boundary/discovery/reference and V-085; never infer complete H from selector/CSR tests |
| M54 | **Ssstateen** | state-enable CSRs (`mstateen*`/`sstateen*`) WARL and masking | **Impl., unverified** | `config/csr/stateen.json`; `hypervisor.csr_block` candidate covers WARL/gating. I-093/V-085 remain undelivered. | Per-clause controls/discovery and same-build V-085 |
| M55 | **Shcounterenw** | `hcounteren` WARL, nonzero bits writable / guest counter permission | **Impl., unverified** | Live `hcounteren` definition in `config/csr/hypervisor.json`; `hypervisor.csr_block` candidate. | Guest permission/writable-bit controls and V-085 |
| M56 | **Shvstvala** | `vstval` written for guest address/fault | **Impl., unverified** | `hypervisor.csr_block` candidate records VS trap delivery and `vstval`; no complete-profile verdict. | Complete address/fault matrix and V-085 |
| M57 | **Shtvala** | `htval` written for guest two-stage faults | **Impl., unverified** | `hypervisor.v1_translation` p3 result records load cause 21/`htval=0x10001400`, store cause 23, implicit VS-PTE `htval=0x10001800`; `results/unit/hypervisor.v1_translation.HTVAL_ZERO/result.json` records the corresponding named faulting-GPA mismatch. This is recorded candidate evidence, not a fresh run or full I-093/V-085 acceptance. | Same-build clause/discovery/control bundle and V-085 |
| M58 | **Shvstvecd** | guest direct trap vector (`vstvec.MODE=0`) | **Impl., unverified** | Live `vstvec` definition; `hypervisor.csr_block` candidate covers direct-mode support. | Explicit direct-target/control/discovery evidence and V-085 |
| M59 | **Shvsatpa** | `vsatp` supports the same modes as `satp` | **Impl., unverified** | Live Bare/Sv39 mode parity in `config/csr/hypervisor.json`; CSR-block and V=1 translation candidates. | Parity/WARL/translation controls and V-085 |
| M60 | **Shgatpa** | `hgatp` SvNNx4 for each supported mode **and** Bare | **Impl., unverified** | Live Bare/Sv39x4 mode support; `hypervisor.csr_block` and `hypervisor.two_stage` p3 candidate records. | Mode parity, root alignment/GPA/fault controls, discovery and V-085 |

---

## 8. Options ledger (I-092 output, **not** mandatory Core)

The complete ratified-option allocation from §3.2.1. None of these is mandatory
for Core; each is `NOT_CLAIMED` today because its owner task is not delivered.
`NOT_CLAIMED` is not an implementation PASS and does not block the mandatory
Core — but it must not be presented as supported either.

| class | option | impl owner | verify owner | status |
|---|---|---|---|---|
| Localized (U64) | Zvkng, Zvksg | I-096 | V-089 | NOT_CLAIMED — I-096/V-089 not delivered |
| Development (U64) | Zabha, Zacas, Ziccamoc, Zama16b | I-039/I-040/I-093 | V-045/V-086 | NOT_CLAIMED; `Ziccamoc` PMA only if `Zacas` is also claimed |
| Development (U64) | Zvbc (`vclmul[h]`) | I-096 | V-089 | NOT_CLAIMED (Zvkng/Zvksg GHASH must not stand in) |
| U expansion | Zfh, Zbc, Zfbfmin | I-050/I-093 | V-050/V-085 | NOT_CLAIMED |
| U expansion | Zicfilp, Zicfiss | I-095 | V-088 | NOT_CLAIMED — ladder p3, neither delivered |
| U expansion | Zvfh, Zvfbfmin, Zvfbfwma | I-082 | V-052–V-059/V-085 | NOT_CLAIMED — I-082 not delivered |
| S expansion | Sv48, Sv57, Svadu, Svvptc | I-093 VM | V-085 | NOT_CLAIMED; `Svadu` may not displace mandatory Svade (see M42) |
| S expansion | Sspm (PMLEN=16) | I-094 | V-087 | NOT_CLAIMED |
| S expansion | Zkr, Sdtrig, Ssstrict | I-097 | V-090 | NOT_CLAIMED; `Ssstrict` forbids custom-encoding reliance, not custom encodings |
| Server Platform v1.0 | AIA, secure boot, RoT/TPM, IOPMP | (system) | V-090/V-073 | NOT_CLAIMED — **not** a ratified RVA23 optional extension; needs its own SoC/software owner |

---

## 9. The smallest set whose closure moves the most capability

Ranked by capability unlocked per unit of work, with the dependency reason:

1. **I-093 — RVA23 mandatory implementation** (one package). It is the sole
   undelivered `impl_task` for **19 mandatory rows**: M07–M09, M11, M13–M15,
   M17–M19, M21–M22, M25–M26, M35, M42–M45, M50–M51 and all of M53–M60
   (Sha). Closing it — plus the already-partial I-082 for Zvfhmin/Zvbb — is what
   turns the claimed-but-unimplemented mandatory set into real RTL. Nothing else
   in the matrix unlocks as many rows.
2. **V-085 — the mandatory verification manifest/clause checker** (one package).
   It is the `verify_task` for essentially every mandatory row and is what makes
   "Verified" mean "one clause, one oracle, one negative" rather than a group
   verdict. Without it the project will keep producing per-package green lines
   that cannot be rolled up (this report had to reconstruct status from 20+
   files). V-085 alone converts the many *Impl., unverified* rows into either
   passes or named failures.
3. **The Zihpm/Zicntr counter close-out** (rows M23–M24, and M51 Sscofpmf). This
   is the one *advertised* mandatory defect: p0–p3 publish `Zihpm` while every
   `hpmcounter3..31` is a read-only zero shadow. Either implement real counters
   (I-093) or remove `Zihpm` from the advertised set — but the two must be
   decided, because today the advertisement is unconditional and the
   implementation is absent.
4. **I-094 + V-087 — pointer masking** (M36–M37). Self-contained (AGU/packetizer
   transform + matrix), mandatory and currently entirely absent; it is the only
   p3-class mandatory item whose implementation surface does not depend on Sha.
5. **V-086 + an independent coherent agent** (M27–M29, M31–M34, M46). This is the
   only way the memory/PMA/CMO rows move off *Blocked*; several RTL pieces
   (Zicbom/Zicbop/Za64rs/Zic64b) already exist and are waiting only on an oracle
   that is not the DUT itself.
6. **A differential oracle** (Sail/NEMU, `EX-041`/`EX-043`). Not a clause, but it
   is the multiplier: F/D (M04–M05), V (M20), Sv39 (M41) and the ACT4-only rows
   currently rest on the DUT's own models, and `results/unit/*` shows how easily a
   p0-vacuous PASS ("profile has no supervisor mode") can be mistaken for
   evidence. One working differential adapter would let V-085 issue per-clause
   verdicts with an external oracle.

Deliberately **not** in the minimal set: the optional ledger (M§8). It is
required output for I-092, but no option blocks a mandatory Core claim, and
implementing crypto/CFI/Server Platform before B, Zkt/Zvkt, Sha, PMA and masking
would be exactly the substitution §3.2.1 forbids.

---

## 10. For the integration lead to record (not recorded here)

`config/status/implementation_status.json` and `results/PROGRESS.md` are the
lead's to maintain. Recommended entries from this snapshot:

- **I-092 evidence**: this file, 60 mandatory rows (M01–M60) + options appendix.
- **Conflicts to resolve, not average**: `results/reports/V-043-act4.md` (122/127)
  vs `results/v043/dut_results.json` (127/127); `I-044-privilege.md` head ("not
  delivered") vs its append ("D5 fixed, p1 passes"); `sv39/tlb` unit results
  (vacuous p0) vs their p1 reports.
- **Advertisement decision (blocking a false claim)**: `Zihpm` is advertised on
  p0–p3 with zero counters (M24). Either the counter implementation lands with a
  registered case + report, or the ladder/profile advertisement must be withdrawn.
- Cross-check gaps in `config/capability_ladder.json` vs §3.2.1: no entries for
  Zba/Zbb/Zbs, Zihintpause/ntl, Zfa, Zfhmin, Zawrs, Zvfhmin, Zvbb,
  Ziccif/Ziccrse/Ziccamoa/Zicclsm/Za64rs/Zic64b/Zicboz, Supm/Ssnpm (only PMLEN0/7
  tokens), Ss1p13, Svbare/Svade/Svpbmt/Svinval/Svnapot,
  Ssccptr/Sstvecd/Sstvala/Sscounterenw/Sstc/Sscofpmf/Ssu64xl, and the eight Sha
  sub-items — the ladder is smaller than the §3.2.1 obligation set it claims to
  derive from.

**Row count: 60 mandatory rows (M01–M60); 10 option rows in §8.**

## 11. Build-bound release gate — 2026-10-05 integration evidence

The preceding matrix is a historical inventory, not a current full-profile
acceptance claim. `tools/check_rva23_acceptance.py` now checks the canonical
60 mandatory clauses and 23 separately selectable options. Parent execution
of `--negative` rejects all 34 malformed evidence scenarios, including stale
design/source/binary identities, wrong profiles, absent discovery observations,
undelivered implementation owners, self-replay references, and controls without
the exact define, distinct binary, exit 1, or expected first failure.

`tools/run_unit.py` captures the design and case inputs before compilation.
Reuse requires the recorded command, complete production RTL snapshot, generated
packages, normalized configuration, case sources, simulation headers, and
binary digest to match. Run records retain that build snapshot and report drift;
they do not describe an old binary using the current sources.

Parent isolated real-Verilator smoke exercised the completion consumer, not a
mock compiler: initial compile/run PASS, unchanged cache hit, post-build config
drift, config change after compiler return but before persistence, forced rebuild
after input changes, and forced rebuild after cached-binary corruption. Every
rebuilt consumer ran successfully. Evidence:
`results/controls/build_provenance/summary.json`. The throwaway tree was removed.

The new 188-observation firmware case `core.discovery` is registered for p3 but
not accepted. Its first run rejected misaligned handler-resume preloads; its
second run exhausted the M-program cycle bound. Clause discovery bindings remain
unaccepted until actual same-build affirmative observations exist. The pinned
NEMU ABI smoke does not substitute for a completed DUT/reference comparison.
Neither these gate negatives nor provenance smoke closes I-092/V-085.
