# I-082 — vector half-conversion integration evidence

**Scope: verified conversion behavior; I-082 and full V/RVA23 are NOT delivered.**
The unit and actual p2/p3 core execute the two Zvfhmin conversions at SEW=16:
`vfwcvt.f.f.v` (binary16 to binary32) and `vfncvt.f.f.w` (binary32 to binary16).
This is not half-precision arithmetic or a full Zve32f/V acceptance claim.

## Implementation and independent expectations

`mosaic_vec_fp.sv` reuses the scalar FPU's `FP_CVT_S_H`/`FP_CVT_H_S` operations.
Only the two existing widening/narrowing conversion operations become legal at
SEW=16; other half arithmetic remains refused. Public interfaces and packed
structures did not change. The common scalar/half rounders detect tininess after
rounding, as required by RISC-V F; the earlier host-matching policy was incorrect.

The core's conversion selector is not its executor operation ID. The decode now
maps widening selectors 0x08..0x0C to 0..4, RTZ selectors 0x0E/0x0F to 5/6, and
narrowing RTZ selectors 0x16/0x17 to 5/6. The ordinary narrowing 0x10..0x14 mapping
stays 0..4. The currently unimplemented round-to-odd selector 0x15 stays refused;
that remains a full-V gap, not an accepted round-to-odd implementation.

The unit oracle computes conversion bits/flags independently and visits all 65536
half encodings. The core driver uses a separate scale/round model and real encoded
instructions, memory results and architectural fflags. It covers zeros, subnormals,
min-normal and rounding ties, overflow/infinity/NaNs, RNE versus RTZ dynamic frm,
active/masked sNaNs, preserved destinations, and multi-register groups. Raw 16-bit
memory chunks avoid hiding the separate unresolved EEW>SEW memory limitation.

## Parent-observed verification

All shipping builds below started from deleted build directories.

| Command | Actual result |
|---|---|
| `python3 tools/run_unit.py --profile p2 --case rvv.fp_half_conversions` | PASS; 172645 checks, 65536 half encodings, 707794 cycles |
| `python3 tools/run_unit.py --profile p2 --case rvv.fp_half_core` | PASS; 115 behavioral checks, 116 including final harness check; wide-m1/m2 cycles 329/531, flags 0/16 |
| `python3 tools/run_unit.py --profile p3 --case rvv.fp_half_core` | PASS; same behavioral count and reported phase observations |
| `python3 tools/run_zvfhmin_controls.py --profile p2` | Shipping PASS; six distinct mutant binaries, each exit 1 with its named failure |
| `python3 tools/run_vec_half_core_controls.py --profile p2` | Shipping PASS; five distinct mutant binaries, each exit 1 with its named failure |

The unit's tininess-before mutant fails `zvfhmin min-normal rm0`: UF set when only
NX is permitted. The core raw-selector mutant restores the original bug and fails
`wide-m1: no trap is taken` with mcause=2. Other core controls catch dropped committed
NV, forced RNE under RTZ, inactive sNaN flag pollution and incorrectly allowed half
arithmetic. SHA256 and actual `-D` command records are emitted by both runners into
their per-mutant build directories; no control's PASS is inherited from a worker.

Shipping core SHA256 for the p2 control run:
`92f9632728ea348128e102039e630f9b63f17c685a5966d8ff91a7a53c4c17d8`.
Raw-selector mutant SHA256:
`58034e6d5e729c1d0f9e2060631880433688c506341f3a49875283c09ce5fad2`.

## Remaining acceptance

The conversion cases may supply evidence to I-082/V-085, but software discovery,
complete F/D/vector instruction and state coverage, independent full-state reference,
true lane configurations and same-build mandatory acceptance remain open. No ISA
advertisement or runnable MR-* profile was added. Worker-only p0 experiments are not
used as p2/p3 acceptance evidence.
