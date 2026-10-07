# I-093 — timer/overflow retirement and H interrupt-bank evidence

**Scope: registered p1 boundary cases and p3 IRQ/CSR unit behavior. I-093, H and
complete RVA23S64 are NOT delivered.** Scratch-tree worker runs are not counted.

## Non-vacuous p1 retirement boundaries

`tb_sstc_cofpmf.cpp` now places a long divide ahead of the arming operation so a
younger instruction is already dispatched and complete at the boundary. A twin
program differs only in the arming data (time versus time+1, or overflow versus
one short of overflow). Its trace must show the exact eligible pair dual-retiring;
the interrupting run must hold the younger member and name its PC in EPC.
No hard-coded retirement cycle substitutes for that observed opportunity.

The overflow competitor is a posted store drain, not the original trigger load.
A load had not completed at its hit/overflow edge, making the previous lane-1 check
vacuous. Posted drain can coincide with two completed ROB heads. The test compares
retirement histories and EPC/handler logs against the assembled program boundaries.

Parent runs from deleted build directories:

| Command | Observed result |
|---|---|
| `run_unit.py --profile p1 --case sstc.supervisor_timer` | PASS; 65 behavioral checks, 66 including final harness check |
| `run_unit.py --profile p1 --case sscofpmf.count_overflow` | PASS; 42 behavioral checks, 43 including final harness check |
| `run_sstc_controls.py --profile p1` | Shipping PASS; all seven distinct mutants exit 1 with named failures |
| `run_sscofpmf_controls.py --profile p1` | Shipping PASS; all seven distinct mutants exit 1 with named failures |

Sstc's whole-boundary and pending-half mutants report mepc=0x800000dc instead of
0x800000d8, after the arming write at 0x800000d4. The imminent-only mutant remains
redundant for this source and is not counted as its negative control.

For overflow, both whole-boundary and imminent-half mutants let the exact pair
0x800000f4/0x800000f8 retire at edge cycle 479. The named failure is
`cof-compete: ... exactly lane 0 retires at the edge`. Existing CSR gate, level,
sticky-OF, write-versus-overflow and supervisor read-view controls remain active.
Both runners preserve actual `-D` build commands. Shipping hash prefix is
`66f53f084196`; the whole-boundary mutant is `c5662ed33134`, and the pending-half
Sstc mutant is `9f661d81fd0f`.

This closes the original p1 non-vacuity finding. H-coupled compare/access behavior
is now verified below; end-to-end virtual-source retirement boundaries remain open.

## H CSR aliases and interrupt selector

The VS aliases used to clear the destination's entire writable mask. A vsip.SSIP
write therefore cleared unrelated hvip.VSEIP, or cleared a pending bit hidden by
hideleg. The merge now changes only hideleg-selected writable alias bits, including
the V=1 sip/sie views, preserving all other pending/enabled state. Original
preservation assertions were restored rather than repinned to the wrong value.

H-specific mideleg bits 10/6/2 are read-only one. The existing capability-derived
CSR convention now emits reset=0x444 and write mask=0x22 on p3 in both the SV package
and host table. Observed non-H reset/masks remain p0 0/0 and p1/p2 0/0x22. H-only
interrupt declarations are compiled out of non-H profiles instead of suppressing
unused warnings. All 66 RTL files lint clean at p0/p1/p2/p3.

Parent runs from deleted build directories:

| Command | Observed result |
|---|---|
| `run_unit.py --profile p3 --case hypervisor.csr_block` | PASS; reported 594 cycles, all driver assertions hold |
| `run_unit.py --profile p3 --case hypervisor.interrupt_virtualisation` | PASS; 44179 checks |
| `run_irq_virt_controls.py` | Both shipping cases PASS; all eight distinct mutants exit 1 with named first failures |

The clobber mutant fails `vs: a vsip write must not touch hvip while hideleg is
clear`. Other controls reject missing HIE/HIDELEG/VS-SIE gates, offering virtual
interrupts in M, broken VSIE aliases, writable mideleg read-only-one bits and
untranslated vscause (6 instead of 5 for VSTI). Actual command records are retained.

## H virtual-time offset

`config/csr/hypervisor.json` now declares the RV64 read/write `htimedelta` CSR
at 0x605, using the existing generated CSR reset/write-mask/address convention.
`mosaic_csr` stores all 64 bits. A permitted VS/VU `time` read returns
`mtime + htimedelta` modulo 2^64; M/HS/U reads remain unadjusted.
The pinned [H time-offset rule](https://raw.githubusercontent.com/riscv/riscv-isa-manual/98964261c931d51884f733664b22efe43de93033/src/hypervisor.tex)
requires the offset, including negative values and overflow wrapping.

The CSR consumer exercises all five execution modes with full-width, positive
and negative offsets at zero, ordinary time and the overflow boundary. It also
checks guest refusal of direct host-offset reads/writes, preservation after a
refused write, and mcounteren/hcounteren/scounteren permission gates.
Parent clean p3 CSR case PASS: 776 cycles, all driver assertions hold. Its first
fixture attempt used an unused observation member; the corrected fixture reads
the actual pre-edge virtual-instruction output, with no RTL exception waiver.

Two clean controls have distinct binaries and exit 1:
`TIME_OFFSET_IGNORED` fails `VS time offset` (zero instead of
0x8123456789abcdef); `TIME_OFFSET_IN_HOST` fails `M time offset`
(0x8123456789abcdef instead of zero). Actual `-D` build commands, hashes and
result JSON are retained in `results/controls/hypervisor_time_offset/summary.json`.
This is CSR virtual-time evidence, not virtual timer interrupt delivery.

## H-coupled Sstc compare and permission hierarchy

`henvcfg` (0x60A) implements STCE and the PBMTE/PMM/CBO/FIOM register fields;
their Core execution effects still require separate acceptance. `vstimecmp`
(0x24D) stores all 64 bits. VS `stimecmp` reads and RW/RS/RC writes select
the independent guest bank, not HS `stimecmp`.
Machine TM/STCE gates apply below M; indirect VS/VU access additionally requires
H TM/STCE. Machine-denied accesses raise illegal instruction; guest-only denial
raises virtual instruction only when the access is otherwise HS-qualified.
`mstateen0.ENVCFG` gates HS access to `henvcfg`. M disabling STCE hides H STCE and
ignores its writes without destroying the retained H setting.

The automatic VSTIP source uses the unsigned comparison
`(mtime + htimedelta) mod 2^64 >= vstimecmp`, gated by both STCE levels.
It ORs with independent software `hvip.VSTIP`; future compares do not erase
manual injection. `hideleg` controls the shifted read-only VSIP/SIP views.
Accepted compare, STCE and time-offset writes predict imminent pending from
their operands without a CSR next-state combinational cycle. Trap preemption
rejects the losing write.

Parent clean p3 `hypervisor.csr_block` PASS: **1812 cycles**, all driver assertions
hold. The consumer covers all 16 gate combinations, HS/VS/VU/U qualification,
refused-write preservation, full-width/positive/negative/wrapping guest time,
bit-63 unsigned ordering, independent alias banks, manual/automatic pending,
read-only views and write-edge arming.

`python3 tools/run_vs_timer_controls.py`: shipping PASS; **five distinct
binaries, exit 1, named first failure**. Alias-to-HS, ignored H STCE, ignored
offset, signed comparison and manual-pending clobber fail their respective
consumer checks. Exact build commands, SHA-256, logs, results and parent-observed
exit status are retained in `results/controls/hypervisor_vs_timer/summary.json`.
The pinned [Sstc specification](https://raw.githubusercontent.com/riscv/riscv-isa-manual/1e0debba4a909dba7cce7a0e6879fd79b3b6e2b9/src/priv/sstc.adoc)
defines the coupled hierarchy; the implemented access and pending transitions
are measured CSR behavior, not a core virtual-interrupt-delivery verdict.

## Remaining H/profile work

The selector and CSR cases do not close the full Core virtual-source retirement
boundary. Basic HFENCE/HLV/HLVX/HSV and captured guest context now have bounded
Core evidence in `I-093-h-core-guest-access.md`; the complete guest PBMT/CMO/
masking/permission matrix, software discovery and V-085 acceptance remain open.
HIP/HIE supplement SIP/SIE; no unproved MIP/MIE aliasing convention is imposed.
No H/profile advertisement follows from this report.

## Machine and HS guest-fault metadata boundary

Parent clean p3 `hypervisor.csr_block` PASS: **1896 cycles**. Machine
`mtinst` (0x34A) and `mtval2` (0x34B) now have software-visible storage,
reset, access restrictions and M-trap capture. An implicit VS PTE read
guest-page fault records pseudoinstruction **0x3000** and nonzero GPA>>2;
an ordinary subsequent M trap clears both. HS delivery exposes the
corresponding `htinst`/`htval` bank, and VS cannot access M-only registers
as an HS-qualified virtual instruction.

The first regression run failed because the observer entered M with a new
ordinary trap and then expected the old machine metadata. That observation
cannot measure pre-trap preservation: the observation trap itself overwrites
both registers. The invalid assertion was removed; the consumer now verifies
the real M-trap clearing boundary. Reproduction is retained in
`results/replays/machine_guest_trap_metadata/`.

`python3 tools/run_hypervisor_controls.py --only MTINST_NO_TRAP_WRITE`
rebuilt shipping and control from empty directories: shipping PASS, control
has a different binary, contains the `-D` in its build command, exits **1**
and names the missing implicit-read `mtinst` value on the first mismatch.
Exact commands, hashes and results:
`results/controls/machine_guest_trap_metadata/summary.json`.
This is bounded CSR acceptance, not full H, Sha or Core interrupt delivery.

## VU interrupt entry privilege correction

An actual cached pre-topology Core diagnostic reached VU0x80006000 and offered
virtual software interrupt2 to VS handler0x80002400. Trap3 at cycle502 retained
privilegeU after entry; interrupts then repeated at the handler address. The
CSR VS-entry branch incorrectly used `priv_d = priv_q`. SelectingSupervisor
is required even when the interrupted mode wasVU; SPP still recordsVU.

The permanent CSR regression covers delegated virtual sources2/6/10: software
in the VS handler reads the translated interrupt causes1/5/9 and savedVU PC,
sees SPP=VU/SIE=0, and SRET returns toVU. Parent clean
`hypervisor.csr_block` PASSes1959cycles. The exact old-privilege defect control
rebuilds independently, differs, records its-D, exits1 and first fails
`VU interrupt must enter VS privilege (v=1 priv=0)`.
Evidence: `results/controls/vu_trap_privilege/summary.json`.

This closes that CSR state transition, not the still-open complete Core
interrupt-boundary case or fullH/Sha/profile acceptance.

## Extension-state summary, guest mirrors and Off-state CSR access

Parent reproduced software FS=Dirty with SD reading0, then corrected the
status read views: SD summarizes FS/VS/XS independently for HS and VS state.
FP state modification whileV=1 dirties both HS and guest FS; vector modifier
pulses dirty both VS fields. FP CSR access is illegal-instruction2 when
either effective FS bank isOff, never virtual-instruction22; refused writes
preserve explicitly seeded FP state. The guest experiment checks actual
VS entry before measuring state, not just an assumed mode.

Parent clean CSR consumer PASSes **2056 cycles**. All **19** current controls
independently differ, carry their-D, exit1 and name the first failure.
The previously late HS-access control now names the actual refused Hstatus
write used to arm SRET, rather than repinning a downstream mode symptom.
Evidence: `results/controls/extension_state/summary.json`;
failing-before proof: `results/replays/extension_state/before.json`.
Legacy p0 CSR shadow now derives the architectural status view rather than
pinning the stored rawword; the p0 registered CSR consumer also PASSes.
This remains bounded CSR evidence, not full Core F/D/V/H/Sha.


## Actual Core virtual-source boundary accepted

Parent shipping consumer PASS **26698 checks / 10 scenarios**:
VS software enable/injection, VU→VS entry/return, automatic/manual timer,
STCE hierarchy, delegated VS and undelegated HS external sources, M-mode
masking and unsigned time-delta wrap. Software trap frames and original source
privilege are checked separately from post-edge landing state.

All10 source controls have recorded `-D`, distinct binaries, exit1 and the
intended first semantic failure:
`results/controls/virtual_irq_core/summary.json`. Bad route/VS-SIE decisions
are diagnosed at the first live trap rather than counted as generic timeouts.
The hideleg mutation changes enable-gate selection, not the CSR destination
state; its actual masked-VS re-entry failure is the intended gate defect.

The old CSR-only suppression controls and a surviving special-head-isolation
control are removed, not counted or forced to bite by illegal stimulus.
Architectural CSR isolation remains checked positively. The distinct ordinary
counter-overflow prefix gate remains necessary: parent shipping and all6
Sscofpmf controls PASS; removing that gate retires the younger competitor at
the wrong boundary. Full H/Sha, discovery/reference/PMA and I-093 package
delivery remain open.

## Scalar extension architectural consumers revalidated

Parent clean p2 runs:

| Case | Checks | Main cycles | Real reserved phases |
|---|---:|---:|---:|
| `core.zicond_program` | 4097 | 128 | 6 |
| `core.zfa_program` | 6188 | 631 | 9 |
| `core.zfhmin_program` | 5269 | 493 | 8 |

The fixtures now execute fresh reserved programs, form positive RV64 addresses,
write CSRs from real registers, distinguish RETIRE from TRAP counters and use
exact architectural effects instead of physical reset/WB/decode-counter pins.
The FP handler's enum-shadowed MRET and x25 probe-pointer collision are fixed.
Instruction responses latch their actual data/fault; invalid reads no longer
manufacture ECALL. Phase selection excludes startup/handler events without
discarding global architectural sequence checks.

Parent independently rebuilds two Zicond, seven Zfa and four Zfhmin defects:
distinct binaries, recorded `-D`, exit1, intended first semantic failure.
Canonical control-consumer checks accept all13 bindings in M13/M17/M18.
Evidence: `results/controls/{zicond_core,zfa_core}/`; retained failed attempts:
`results/replays/scalar_extension_fixtures/`. These are p2 component results,
not I093 delivery or p3 discovery/independent-reference closure.

The actual p3 scalar DIEL consumer initially exposed a sign-extended trap
vector. Its PC-relative AUIPC preamble preserves the intended positive address;
completion now uses retired WFI rather than physical ROB occupancy. Parent
PASS24704400checks/78680phases/78400comparisons. Its real zero-MUL early-out
control differs, exits1 and first fails the intended latency invariant after
correct ISA results; the source-bound p3 record is accepted in M25. All6 current
Zcb controls likewise accept through canonical M16 bindings. The p3 vector
executor PASS9406035checks/11405cells remains explicitly executor-only:
reported missing forms/Core timing gaps and full Zkt/Zvkt closure stay open.

## Standard B opcode placement and RV64 word forms

Parent extended word-rotate DIEL first fails `rolw` architectural identity.
The independent assembler audit also proves existing Core/fixture aliases
wrong: CLZ/CTZ/CPOP/SEXT and ORC.B are OP-IMM forms, not the R-form ROL
selectors; RV64 ZEXT.H uses OP-32. Core now accepts the real forms, ROL reads
every RS2 normally (including x0/x1/x2/x4/x5), and reserved selector/shamt bits
still trap precisely. Stable6-bit ALU IDs50..58 add word rotates/counts and
SH*ADD.UW without renumbering existing operations or truncating source data.

Actual parent p3 results: ALU PASS361506checks/59operations; B Core
PASS778checks/62events/11reservedphases; scalar DIEL
PASS25567050checks/145controlrecords/81490phases/81200comparisons.
All10 B controls rebuild clean, differ, exit1 and name their first intended
architectural failure. Strict shipping Core lint passes at p0/p1/p2/p3.
Evidence: `results/controls/bitmanip_core/`; failing-before inputs:
`results/replays/bitmanip_conformance/before/`.

Real pinned NEMU f39e/7418 independently compares56events and4 strictRAM
windows/428bytes for21 corrected B effects in an immutable smokeELF.
This is supporting bounded reference evidence, not allB or fullRVA23.
The adapter's record now emits canonical `reference.commit`, not an unbound
`nemu_commit` output key; actual reference-consumer checking passes.
Evidence: `results/reference/p3_bitmanip_conformance/`.

The actual pinned Zkt/Zvkt specification lists are now read directly from the
frozen v20260120 URLs. Scalar145records cover the implemented listed scalar
intersection plus Zicond; wordcounts/SH*ADD/Zbs are not silently added to Zkt.
Vector missing carry/MACC/moves/extensions/wide-source/gather16/Core timing
remain real gaps; optional unimplemented crypto is not a mandatory ISA demand.
