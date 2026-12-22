# Stage G2 Verification Report (`V-044`..`V-049`)

## 1. Scope & Summary

This report records the independent Stage G2 (`p1` ISA/privilege/virtual-memory) acceptance verification across work packages `V-044`, `V-045`, `V-046`, `V-047`, `V-048`, and `V-049`. All six acceptance cases are registered in `tests/unit/registry.json`, executed across profiles `p1`, `p2`, and `p3` (`18/18` passing runs), and calibrated against `28/28` production RTL negative mutant controls (`results/p1/stage_g2_negative_controls.json`).

| Task | Registered Case | Profiles | Production RTL Modules Under Test | Negative Controls Caught | Verdict |
|---|---|---|---|---|---|
| `V-044` | `compressed.v044_acceptance` | `p1`, `p2`, `p3` | `mosaic_fetch`, `mosaic_decoder`, `mosaic_alu`, `mosaic_branch_cmp`, `mosaic_branch_target`, `mosaic_csr`, `mosaic_ptw` | `5 / 5` | `PASS` |
| `V-045` | `amo.v045_acceptance` | `p1`, `p2`, `p3` | `mosaic_decoder`, `mosaic_amo_alu`, `mosaic_lsu_endpoint` | `4 / 4` | `PASS` |
| `V-046` | `lrsc.v046_acceptance` | `p1`, `p2`, `p3` | `mosaic_decoder`, `mosaic_reservation`, `mosaic_lsu_endpoint` | `4 / 4` | `PASS` |
| `V-047` | `privilege.v047_acceptance` | `p1`, `p2`, `p3` | `mosaic_csr`, `mosaic_interrupt`, `mosaic_pmp` | `5 / 5` | `PASS` |
| `V-048` | `sv39.v048_acceptance` | `p1`, `p2`, `p3` | `mosaic_ptw` | `5 / 5` | `PASS` |
| `V-049` | `tlb.v049_acceptance` | `p1`, `p2`, `p3` | `mosaic_tlb`, `mosaic_ptw2`, `mosaic_ptw` | `5 / 5` | `PASS` |

---

## 2. Per-Task Verification Evidence

### 2.1 `V-044` — RVC 16/32-Bit Fetch, Decode, and Boundary Faults (`compressed.v044_acceptance`)

- **Harness & Testbench**: `sim/tb/mosaic_stage_g2_tb.sv`, `sim/unit/tb_v044_compressed_fetch.cpp`
- **Covered Obligations**:
  1. **Quadrant 0/1/2 Legal & Reserved RVC Matrix (`64` encodings)**: Exhaustive check of Q0 (`c.addi4spn`, `c.lw`, `c.ld`, `c.sw`, `c.sd`), Q1 (`c.nop`, `c.addi`, `c.addiw`, `c.li`, `c.addi16sp`, `c.lui`, `c.srli`, `c.srai`, `c.andi`, `c.sub`, `c.xor`, `c.or`, `c.and`, `c.subw`, `c.addw`, `c.j`, `c.beqz`, `c.bnez`), Q2 (`c.slli`, `c.lwsp`, `c.ldsp`, `c.jr`, `c.mv`, `c.ebreak`, `c.jalr`, `c.add`, `c.swsp`, `c.sdsp`), and illegal/reserved encodings (`0x0000`, `c.addi4spn nzuimm=0`, `c.addi16sp nzimm=0`, `c.lui nzimm=0`, `c.jr rs1=0`, `c.addiw rd=0`, `c.ldsp rd=0`, `0xFFFF`).
  2. **2-Byte Aligned 32-Bit Link/Target Semantics**: Verifies 32-bit `JAL` and `JALR` at `PC = 0x1002` produce `link = PC + 4 = 0x1006` (not `PC + 2`) and clear bit 0 of the `JALR` target.
  3. **Mixed 16/32-Bit Fetch Stream**: Exercises `mosaic_fetch` across consecutive 16-bit and 32-bit instructions, 2-byte aligned 32-bit parcels (`0x2002`, `0x2006`, `0x200A`), and redirection into halfword offsets (`0x200E`).
  4. **Cross-Page 32-Bit Split Fault Attribution**: A 32-bit parcel starting at `VA = 0x3FFE` spanning into an unmapped second page at `VA = 0x4000` faults on the second page walk while preserving EPC attribution at the instruction start `0x3FFE`.

### 2.2 `V-045` — AMO Atomicity, Width/Sign Extension, Alignment & PMA (`amo.v045_acceptance`)

- **Harness & Testbench**: `sim/tb/mosaic_stage_g2_tb.sv`, `sim/unit/tb_v045_amo_atomicity.cpp`
- **Covered Obligations**:
  1. **All 9 RV64A Operations x `.W`/`.D` x `aq`/`rl` (`72` decode points)**: Verifies `AMOSWAP`, `AMOADD`, `AMOXOR`, `AMOAND`, `AMOOR`, `AMOMIN`, `AMOMAX`, `AMOMINU`, and `AMOMAXU`.
  2. **72-Operation Functional & RMW Serialization Sweep**: Verifies every `.W` (both lower and upper 32-bit lane offsets, sign-extended from bit 31 to 64 bits) and `.D` operation against the independent C++ reference oracle (`ref_amo_compute`), verifies non-split RMW lock retention (`lsu_busy_o == 1` continuously between read and write beats against a competing agent), and checks downstream `aq`/`rl` propagation.
  3. **Misaligned, PMP, and Non-Idempotent Device Faults**: Verifies misaligned `.W` (`+1`, `+2`, `+3`) and `.D` (`+1`, `+2`, `+4`) trap with `EXC_STORE_MISALIGN (6)`, PMP write denial traps with `EXC_STORE_ACCESS (7)`, and non-idempotent MMIO device regions trap with `EXC_STORE_ACCESS (7)` with zero memory beats issued.

### 2.3 `V-046` — LR/SC Reservation Granule, Coherence & Forward Progress (`lrsc.v046_acceptance`)

- **Harness & Testbench**: `sim/tb/mosaic_stage_g2_tb.sv`, `sim/unit/tb_v046_lrsc_progress.cpp`
- **Covered Obligations**:
  1. **Single-Hart LR/SC Lifecycle**: Verifies `SC` without prior `LR` fails (`rd = 1`, `write_beats = 0`), paired `LR.W`/`SC.W` and `LR.D`/`SC.D` succeed (`rd = 0`, `write_beats = 1`), back-to-back `SC` fails, `LR(A) -> LR(B) -> SC(A)` fails while `LR(A) -> LR(B) -> SC(B)` succeeds, and trap/flush clears the reservation.
  2. **8-Byte Reservation Granule & External Coherence Invalidation**: Verifies external writes to the same 8B granule (including different 4B word in the same 8B granule or partial byte overlap) invalidate the reservation, whereas external writes to an adjacent 8B granule preserve the reservation.
  3. **Bounded CAS Retry Forward Progress**: Simulates a 4-round contended compare-and-swap retry loop and verifies guaranteed termination and architectural state convergence.
  4. **Misaligned, PMP, and Device Faults**: Verifies misaligned `LR` (`EXC_LOAD_MISALIGN = 4`), misaligned `SC` (`EXC_STORE_MISALIGN = 6`), non-zero `rs2` on `LR` (`illegal = 1`), and device/PMP faults with zero memory corruption.

### 2.4 `V-047` — M/S/U Privilege Transitions, Delegation, WFI & PMP (`privilege.v047_acceptance`)

- **Harness & Testbench**: `sim/tb/mosaic_stage_g2_tb.sv`, `sim/unit/tb_v047_priv_delegation.cpp`
- **Covered Obligations**:
  1. **M/S/U Transitions & `medeleg`/`mideleg`**: Verifies `M -> S -> U` return chains (`MRET`/`SRET`), delegated vs non-delegated `ECALL` from U-mode and S-mode, `mstatus`/`sstatus` alias consistency, and `mideleg`/`mip`/`sip` interrupt priority arbitration.
  2. **Privilege Violation Negative Traps**: Verifies U-mode CSR access traps, S-mode M-CSR access traps, S-mode `MRET` traps (`mret_illegal_o = 1`), U-mode `SRET` traps (`sret_illegal_o = 1`), `TSR=1` S-mode `SRET` traps, `TVM=1` S-mode `satp` access traps, and `TW=1` S-mode/U-mode `WFI` traps.
  3. **WFI Wake Under `mstatus.MIE = 0`**: Verifies `wfi_halt_o` wakes when `mie & mip != 0` even while `mstatus.MIE == 0` without taking a trap until `MIE` is enabled.
  4. **PMP Priority, Lock, Boundary & `MPRV`**: Verifies lowest-numbered PMP entry priority on overlapping TOR/NAPOT/NA4 entries, locked entry (`L=1`) write protection and M-mode enforcement, straddling boundary rejection, and `MPRV=1` effective privilege enforcement (`MPP=S`).

### 2.5 `V-048` — Sv39 Multi-Level Walk, Superpages, Permissions & Svade (`sv39.v048_acceptance`)

- **Harness & Testbench**: `sim/tb/mosaic_stage_g2_tb.sv`, `sim/unit/tb_v048_sv39_faults.cpp`
- **Covered Obligations**:
  1. **Valid Sv39 Translations**: 4 KiB (`L2 -> L1 -> L0`, 3 PTE reads), 2 MiB mega-page (`L2 -> L1`, 2 PTE reads), and 1 GiB giga-page (`L2`, 1 PTE read), plus M-mode and Bare-mode bypass (`0` PTE reads).
  2. **Structural Fault Matrix**: Non-canonical high bits (`VA[63:39] != sext(VA[38])`, `0` PTE reads), invalid `V=0` PTE, reserved `W=1, R=0` PTE, non-zero reserved high bits `[60:54]`, misaligned 2 MiB (`PPN[8:0] != 0`) and 1 GiB (`PPN[17:0] != 0`) superpages, non-leaf `R=0, W=0, X=0` at level 0, and physical bus error during PTE fetch (`EXC_LOAD_ACCESS = 5`, `EXC_STORE_ACCESS = 7`, `EXC_INSN_ACCESS = 1`).
  3. **Privilege & `SUM`/`MXR` Matrix**: U-mode access to `U=0` page faults; S-mode load/store to `U=1` page faults when `SUM=0` and succeeds when `SUM=1`; S-mode instruction fetch from `U=1` page always faults (`EXC_INSN_PAGE = 12`) even when `SUM=1`; load from execute-only (`X=1, R=0`) page faults when `MXR=0` and succeeds when `MXR=1`.
  4. **Svade `A=0` / `D=0` Faults**: Verifies `A=0` faults on load/store/fetch and `A=1, D=0` allows load/fetch but faults on store (`EXC_STORE_PAGE = 15`), with `o_ptw_ad_fault_ctr_o` incrementing and zero hardware PTE writes (`pte_writes_ptw == 0`).

### 2.6 `V-049` — TLB Caching, `SFENCE.VMA` Selectivity, Cancellation & Shootdown (`tlb.v049_acceptance`)

- **Harness & Testbench**: `sim/tb/mosaic_stage_g2_tb.sv`, `sim/unit/tb_v049_tlb_shootdown.cpp`
- **Covered Obligations**:
  1. **Cache Hit vs `SFENCE.VMA` Re-Walk**: Proves warm TLB hits perform `0` PTE reads, modifying a PTE in memory without `SFENCE.VMA` continues to hit the cached translation, and issuing `SFENCE.VMA` invalidates the entry and forces a 3-read PTW re-walk.
  2. **All 4 `SFENCE.VMA` (`rs1`, `rs2`) Forms, `G=1` Global & ASID Isolation**: Verifies `(va, asid)`, `(x0, asid)`, `(va, x0)`, and `(x0, x0)` selectivity across `ASID 1`, `ASID 2`, and `G=1` global pages.
  3. **Cached `D=0` Store Fault & `satp` Flush**: Proves a clean (`A=1, D=0`) entry installed by a load faults with `EXC_STORE_PAGE (15)` on a subsequent store, and `satp_write_i` flushes all cached entries.
  4. **In-Flight Walk Cancellation & Cross-`SFENCE.VMA` Stale Walk Drop**: Proves pulsing `xl_cancel_i` aborts an in-flight PTW walk without installing a TLB entry (`o_tlb0_cancel_ctr_o` increments), and an `SFENCE.VMA` during an in-flight walk bumps `gen_q` so the late walk completion is not installed (`o_tlb0_stale_ctr_o` increments).
  5. **Multi-Hart TLB Shootdown (`u_tlb0` & `u_tlb1`)**: Exercises dual-hart TLB shootdown synchronization where Hart 0 updates a shared page table, flushes `u_tlb0`, and triggers an IPI shootdown `SFENCE.VMA` on Hart 1 (`u_tlb1`).

---

## 3. Negative Mutant Control Matrix (`28 / 28` Caught)

Executed via `python3 tools/run_stage_g2_controls.py` -> `results/p1/stage_g2_negative_controls.json`:

| # | Task | RTL Mutant Macro | Binary SHA-256 (Prefix) | Exit | Observed Failure Diagnostic |
|---|---|---|---|---|---|
| 01 | `V-044` | `MOSAIC_DECODER_MUTANT_C_RESERVED_EXEC` | `d6a71387b75e` | `1` | `V-044 Phase 1 [illegal.zero_0000]: dec_illegal_o=0 expected=1` |
| 02 | `V-044` | `MOSAIC_DECODER_MUTANT_C_LUI_IMM` | `64e32bf8a488` | `1` | `V-044 Phase 1 [q1.c_lui_pos]: imm=16777216 expected=4096` |
| 03 | `V-044` | `MOSAIC_FETCH_MUTANT_DELIVER_16BIT` | `55ab5d0f1421` | `1` | `V-044 Phase 2: mosaic_fetch o_rsp_live/o_rsp_len mismatch` |
| 04 | `V-044` | `MOSAIC_BRANCH_TARGET_MUTANT_1` | `305c85f3cb91` | `1` | `V-044 Phase 1 [q2.c_jr]: JALR target bit-0 clear mismatch` |
| 05 | `V-044` | `MOSAIC_BRANCH_TARGET_MUTANT_2` | `3e974d963209` | `1` | `V-044 Phase 1: 32-bit JALR at 2-byte aligned PC link/target mismatch` |
| 06 | `V-045` | `MOSAIC_AMO_MUTANT_MINMAX_SIGNED` | `1af1f9fd84f8` | `1` | `V-045 Phase 2: standalone mosaic_amo_alu .W mismatch` |
| 07 | `V-045` | `MOSAIC_AMO_MUTANT_SPLIT` | `0b96d8d82e1e` | `1` | `V-045 Phase 2: AMO.W lost RMW serialization / split across beats` |
| 08 | `V-045` | `MOSAIC_AMO_MUTANT_IGNORE_AQR` | `3fdfd7ff4e39` | `1` | `V-045 Phase 2: AMO.W downstream aq/rl/amo_op attribute mismatch` |
| 09 | `V-045` | `MOSAIC_LSU_MUTANT_NO_SIGN_EXTEND` | `dcad2f9c3efa` | `1` | `V-045 Phase 2: AMO.W op=0 returned 0x80000000 expected sign-extended 0xffffffff80000000` |
| 10 | `V-046` | `MOSAIC_LRSC_MUTANT_SC_WRITES_ON_FAIL` | `b029190b283d` | `1` | `V-046 Phase 1: SC without prior LR must return 1 and not write memory` |
| 11 | `V-046` | `MOSAIC_LRSC_MUTANT_SC_DOUBLE_WRITE` | `ceb6ab66db90` | `1` | `V-046 Phase 1: back-to-back SC.W must fail and leave memory unchanged` |
| 12 | `V-046` | `MOSAIC_LRSC_MUTANT_GRANULE_OVERINVALIDATE` | `c3a5467d390a` | `1` | `V-046 Phase 2b: external write to neighboring 8B granule over-invalidated reservation` |
| 13 | `V-046` | `MOSAIC_LRSC_MUTANT_NO_EXT_INVAL` | `449118a73929` | `1` | `V-046 Phase 2c: partial overlap external write failed to invalidate reservation` |
| 14 | `V-047` | `MOSAIC_CSR_MUTANT_MPP_CLEARED` | `dd64c7120620` | `1` | `V-047 Phase 1: non-delegated S-mode ECALL trap to M-mode failed` |
| 15 | `V-047` | `MOSAIC_CSR_MUTANT_MRET_NO_RESTORE` | `e29d310ae4b4` | `1` | `V-047 Phase 1: MRET M->S transition failed (priv/MIE/MPP mismatch)` |
| 16 | `V-047` | `MOSAIC_PMP_MUTANT_LOCK_IGNORED` | `2836e82ac71c` | `1` | `V-047 Phase 4a: locked PMP entry 2 was overwritten in M-mode` |
| 17 | `V-047` | `MOSAIC_PMP_MUTANT_OVERLAP_INVERTED` | `99a0f431bbab` | `1` | `V-047 Phase 4d: MPRV=1 with MPP=S failed to enforce S-mode PMP on Entry 0` |
| 18 | `V-047` | `MOSAIC_PMP_MUTANT_M_MODE_ENFORCED` | `36ba18bcbfb1` | `1` | `V-047 Phase 4c: unlocked PMP entry 0 must allow M-mode write when MPRV=0` |
| 19 | `V-048` | `MOSAIC_PTW_MUTANT_ALLOW_NONCANONICAL` | `e2709dbcbfeb` | `1` | `V-048 Phase 3a: non-canonical VA must fault immediately with 0 PTE reads` |
| 20 | `V-048` | `MOSAIC_PTW_MUTANT_PTE_ERROR_OK` | `c7aa7e0c9aed` | `1` | `V-048 Phase 3b: V=0 PTE must fault with EXC_LOAD_PAGE` |
| 21 | `V-048` | `MOSAIC_PTW_MUTANT_SUPERPAGE_UNALIGNED` | `af0e0545daa4` | `1` | `V-048 Phase 3e: misaligned 2 MiB superpage (PPN[8:0]!=0) must fault` |
| 22 | `V-048` | `MOSAIC_PTW_MUTANT_SUM_IGNORED` | `744f7db35c11` | `1` | `V-048 Phase 4b: S-mode U-page SUM=0/SUM=1/fetch permission mismatch` |
| 23 | `V-048` | `MOSAIC_PTW_MUTANT_AD_HW_UPDATE` | `c154f56787c2` | `1` | `V-048 Phase 5: Svade A=0/D=0 fault or hardware PTE write violation` |
| 24 | `V-049` | `MOSAIC_TLB_MUTANT_SFENCE_NOOP` | `e26a5d6c794e` | `1` | `V-049 Phase 1: SFENCE.VMA failed to invalidate stale TLB entry` |
| 25 | `V-049` | `MOSAIC_TLB_MUTANT_FENCE_WRONG_ADDR` | `be051ac43f55` | `1` | `V-049 Phase 1: SFENCE.VMA failed to invalidate stale TLB entry` |
| 26 | `V-049` | `MOSAIC_TLB_MUTANT_CANCEL_IGNORED` | `da2aae1e559f` | `1` | `V-049 Phase 4a: cancelled PTW walk was not aborted or installed an entry` |
| 27 | `V-049` | `MOSAIC_TLB_MUTANT_SATP_NO_FLUSH` | `da59d619ee51` | `1` | `V-049 Phase 3b: satp_write_i failed to flush TLB` |
| 28 | `V-049` | `MOSAIC_TLB_MUTANT_STORE_IGNORES_DIRTY` | `79bfc1bd5638` | `1` | `V-049 Phase 3a: store to cached D=0 TLB entry must fault with EXC_STORE_PAGE` |

---

## 4. Reproducible Commands

```bash
for p in p1 p2 p3; do
  python3 tools/run_unit.py --profile $p \
    --case compressed.v044_acceptance \
    --case amo.v045_acceptance \
    --case lrsc.v046_acceptance \
    --case privilege.v047_acceptance \
    --case sv39.v048_acceptance \
    --case tlb.v049_acceptance \
    --jobs 2 --build-jobs 8
done
python3 tools/run_stage_g2_controls.py
```
