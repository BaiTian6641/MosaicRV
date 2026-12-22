# I-093 / I-082 — implemented scalar and vector DIEL evidence

## Claim boundary

Scalar case `diel.scalar_core` exercises the actual p2/p3 core's implemented
normative Zkt intersection plus Zicond's DATA-independent behavior. Vector case
`diel.zvkt_executor` exercises the implemented executor intersection only.
Core vector admission, arbitration and completion/retirement timing are NOT
attested by the vector case. I-093, I-082, V-085 and full RVA23 remain undelivered.

Contracts: [ratified v20260120 Zkt](https://docs.riscv.org/reference/isa/v20260120/unpriv/scalar-crypto.html#crypto_scalar_zkt),
[Zvkt](https://docs.riscv.org/reference/isa/v20260120/unpriv/vector-crypto.html#zvkt),
[V agnostic policy](https://docs.riscv.org/reference/isa/v20260120/unpriv/v-st-ext.html#sec-agnostic)
and [inactive/tail definitions](https://docs.riscv.org/reference/isa/v20260120/unpriv/v-st-ext.html#sec-inactive-defs).
The tests freeze instruction/control/competition and vary DATA; they do not
turn excluded numeric FP, storage, branches, CSR/fence or divide into DIEL cases.
Specified gather/slide control operands and immediates remain frozen.

## Scalar actual-core boundary

145 instruction/control records, including rolw/rorw/roriw, 281 register-DATA
pairs and two routes:81490 reset/execution phases and81200 exact comparisons.
Every retirement's PC, instruction bits/length, sequence and architectural value
is checked against independently computed RV64 results. Retirement timestamps,
issue/route/writeback identities and terminal cycles must match across DATA
variants; no histogram average substitutes for exact equality. Cycle diagnostics
are not additions to the architectural event interface.

Parent B/threading-stage p3 PASS:25567050 checks,5799278 host cycles.
`MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT` returns the correct zero multiply result
early. Its binary differs and exits 1 at
`scalar-diel latency invariant mul route=fixed sweep=12`.
Current commands/hashes/results are preserved in `results/controls/scalar_diel/p3/`.
The image loader writes instruction bytes, permitting a legal 32-bit instruction
following a compressed instruction at PC mod4=2; data-write alignment is not
mistaken for instruction-image alignment.

The pinned v20260120 §31.1.5.5 lists the B cryptographic subset, not all of B:
implemented rotates/word rotates, inverted logic and rev8 are swept. CLZ/counts,
min/max, SH*ADD/UW and Zbs are not added to Zkt's list by their implementation.
Optional unimplemented scalar crypto/pack/brev8/Zkr remain outside this
implemented intersection; no optional ISA implementation is implied.

## Vector executor boundary

58 operations,119 executor forms,12005 control cells; SEW/LMUL/VL/vstart,
mask/tail policy and deterministic port competition remain fixed within each
cell. Accepted-packet-to-done latency and every cycle's actual VRF grants,
responses/tags, source-element identity and progress must match DATA variants.
Transfers are sampled before the consuming edge, not inferred from aggregate
counters. The acceptance sample's old cursor is explicitly invalid until setup
initializes the current packet; subsequent cursors remain compared.

Independent review found and repaired three acceptance defects in the original
88053-packet pass: invariant old destination DATA, unswept fractional SOURCE
padding, and an incomplete legal mask-tail output set. That original pass remains
historical evidence only. The expanded case has 21 possible variants selected by
each cell's actual operands/regions: source patterns, independent fractional
padding, old-vd RMW regions/neighbors and complete old-vd patterns. v0 execution
mask and gather indices never become secret DATA sweeps. Old-vd-only variants
freeze source DATA, preventing a source change from masquerading as old-vd proof.

Every physical destination word is read. Ordinary agnostic elements accept
exactly whole retained value or full destination-EEW ones. Applicable mask tails
also accept independently calculated hypothetical results allowed by V; mask
logical tails may calculate throughout the register. Active, prestart and
undisturbed regions remain bit-exact, and partial source-SEW overwrites of a wider
destination remain illegal.

Parent current clean p3 PASS:9545299checks/121409packets/42655611cycles.
The earlier54-operation p2/p3 PASS9406035checks is historical, not the expanded scope.
The packet count is observed, not repinned in a text/wiring test. Coverage checks
require each control cell's complete planned/reached region bitmap and preserve
those same records under mutation.

Earlier-scope separate timing controls differ and exit1 on p2/p3 while preserving
results, response credits/tags and full semantic coverage:

| Control | Latency failures | Progress failures | Non-timing failures |
|---|---:|---:|---:|
| Correct-result zero-vadd bubble | 1650 | 1650 | 0 |
| Correct-result old-destination RMW bubble | 15847 | 19257 | 0 |

The latter must also fail a source-frozen old-vd variant. Its first reported
latency failure is `vmseq form0 sew8 lmul-3 scenario0 variant1`; the independent
old-destination requirement is checked separately, not inferred from that first
source variant. Actual commands, exits, source/binary hashes and coverage records
are stored by `run_vector_diel_controls.py` in each profile's vector control root
and copied to `results/controls/vector_diel/` for retention.

## Widening wide-source cutover and actual Core reference

The four .wv/.wx add/subtract operations use family1 ops5..8; vs2/destination
consume2*SEW and2*LMUL while vs1/scalar remain narrow. Actual per-cell DATA sweeps
expand the normative intersection; no table-size/count pin substitutes for coverage.
Three current clean/distinct/exit1 controls name the first upper-source-bit,
narrow-sign or packet-EEW failure at `results/controls/vector_wide_source/controls/`.

Pinned V1.0 operand rules expose illegal old descriptor assumptions:
integral narrow sources may overlap only the high destination registers,
fractional overlaps and two source EEWs in one register are reserved, and wide
groups must be aligned. Real before-failure and the current354-check/9284-combination
descriptor consumer are retained. Scalar moves have no phantom vector destination.

The unchanged independently assembled ELF initially times out at Core's explicit
EEW>SEW memory refusal. Descriptor/LSU now derive the complete memory effective
group and reject out-of-range/unaligned groups before access. Actual pinned NEMU
then PASS61events/4strictRAMwindows/824bytes, including288bytes of nine vector
results: all8 .wv/.wx forms, in-place wide source and legal high narrow-source
overlap. Initial capture/failure is preserved; no code input is weakened.
This is bounded Core semantic/reference evidence, not Core vector DIEL or full V.

The existing FP Core fixture also used reserved overlapping wide/narrow sources
and a handler that incremented mcause rather than mepc. The legal disjoint source
and true mepc handler are migrated; actual six-phase FP regression passes again.
Evidence: `results/reference/p3_vector_wide_source_after/`,
`results/replays/vector_wide_memory/`, `results/replays/vector_wide_fp_alias/`.

## FP raw slides — semantics independently compared, timing still open

FP slide1up/down now decode to existing FP family13 ops7/8 and use the real
FP scalar namespace/NaN boxing. Parent leaf/Core consumers pass, including
raw sNaNs, masked insertion, in-place down, vstart/VL0/group bounds and FS-Off.
Three actual RTL controls fail the intended first semantic check.
The no-op rule vstart>=vl preserves agnostic tails after29observed old failures.

The unchanged ELF first catches a CSR event-producer defect (generic CSR bank
instead of selected architectural view), then NEMU's permitted arithmetic-
restart refusal. No input or comparison is weakened. Actual pinned Sail with
matching declared restart policy PASS76instructions/948strictRAMbytes/endfcsr;
all7 independently exercised comparator calibrations bite.
This proves semantics, not the full FP-slide DATA timing matrix or Core Zvkt.
Evidence: `results/controls/vector_fp_slide/`,
`results/reference/sail_vector_fp_slide_after/`, `results/controls/sail_reference/`.

## Remaining acceptance

Executor forms outside decoded core forms, missing V operations, full FP-slide
and Core DATA timing, all-configuration vector scaling, independent full-vector
reference, software discovery and same-build V-085 acceptance remain open. No Zkt/Zvkt or
full-V advertisement is enabled from this report alone.
