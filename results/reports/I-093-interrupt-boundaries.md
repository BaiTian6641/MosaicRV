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

`henvcfg` (0x60A) implements STCE; unrelated environment fields remain read-only
zero and are not claimed. `vstimecmp` (0x24D) stores all 64 bits. VS `stimecmp`
reads and RW/RS/RC writes select this independent guest bank, not HS `stimecmp`.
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

The selector and CSR cases are not a core virtual-source retirement-boundary case.
That end-to-end proof and the full H instruction/CSR/environment surface remain
open: HFENCE/HLV/HLVX/HSV, VTVM/VTW/VTSR/HU/SPVP use, guest PBMT/CMO/masking
and state-enable controls, software discovery and V-085 acceptance.
HIP/HIE supplement SIP/SIE; no unproved MIP/MIE aliasing convention is imposed.
No H/profile advertisement follows from this report.
