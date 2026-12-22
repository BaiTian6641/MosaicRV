# Wave 27 Phase 27.1 Track 27.1A Closure Report

- **Track**: Wave 27 Phase 27.1 Track 27.1A — P0/P1 Correctness (`P0-W2-01`, `P0-CHIM-W8-01`, `P1-BRIDGE-01`, `P1-A64-01`)
- **Base Commit**: `c3fc7be5` (`c3fc7be56c7efc99db245f685e487d7afddaf6a3`)
- **Branch**: `w27-track-271a` (local commit only; not pushed)
- **Swarm Worker**: `w27-w2-bridge-pack-neon` (board brief `#810`, scope approvals `#813`)
- **Overall Gate Verdict**: **PASS** (all 4 P0/P1 items closed with Verilator, SBY formal, Yosys `read_slang`, R01, and `check_docs.py` proofs)

---

## Executive Summary & Pass/Fail Matrix

| ID | Severity | Defect Summary | Fix Summary | Verification Proofs | Status |
|---|---|---|---|---|---|
| **P0-W2-01** | **P0** | W2-MCU silent 2nd-uop drop (`p2.json` omits `decode_width` -> `DEC_W=1`; `w2_geom_match_o` ignores `MOSAIC_DECODE_WIDTH`; `g_inj_w1` drops `nano_emit_bits_w[63:32]`) | (a) Added canonical `W2_CHIMERA_MCU` SKU (`decode_width=2`, leaving `p2.json` untouched & `W4_STD_PROD` hashes bit-exact) + tightened `w2_geom_match_o` (`MOSAIC_DECODE_WIDTH >= 2`). (b) Added 1-entry `pend_uop1_*_q` hold register + `emit_ready_i` backpressure + flush/redirect/trap/xcmd synchronization in `g_inj_w1`. | Astra `replay.py w2` (`x1=2 x2=2 geometry_ok=0`) & `w2_d2` (`11/11 PASS`, `geometry_ok=1`); upgraded `tb_w25_5_mcu_family.cpp` (`13/13 PASS`); `tb_w27_271a_w2_mcu.cpp` (`23/23 PASS` at `DEC_W=2`, `23/23 PASS` at `DEC_W=1`); SBY `formal/w27_271a_w2_hold.sby` (`bmc` depth 14 PASS + `cover` 5/5 PASS) | **PASS** |
| **P0-CHIM-W8-01** | **P0** | `mosaic_chimera_v25_fe.sv` auto-fill used `3'(EMIT_W)` (`8 -> 0` truncation), `cnt_v[1:0]` slot wrap (`4..7 -> 0..3`), and `{1'b0, cnt_v}` `gops` truncation; `mosaic_chimera_uop_cache.sv` behavioral lane storage was hardcoded to 4 lanes | Parameterized `AF_CNT_W = $clog2(EMIT_W + 1)` and `AF_IDX_W = $clog2(EMIT_W)` across auto-fill/checkpoint/commit paths in `mosaic_chimera_v25_fe.sv`, and added parameterized high-lane behavioral storage (`gl = 4..EMIT_W-1`, both `SYNC_UOC_RD=0/1`) in `mosaic_chimera_uop_cache.sv` while keeping `EMIT_W <= 4`, `lane0..3_mem_q`, and `HARD_SRAM_ACTIVE` 100% bit-exact. | `tb_w27_271a_autofill.cpp` (`82/82 PASS` across W8/W4 × COLD=2/4 × SYNC=0/1, exhaustive `N=0..8` cold==hot bit-exact); `tb_chimera_v25_features.cpp` (`125/125 PASS`, `hits_4b=256/256`); SBY `formal/w27_271a_autofill.sby` (`bmc_w8`, `cover_w8`, `bmc_w4`, `cover_w4` PASS) | **PASS** |
| **P1-BRIDGE-01** | **P1** | `mosaic_chimera_uop_bridge.sv` indexed `comb_inj_macro_first_c`, `comb_inj_macro_last_c`, `comb_inj_wr_aux6_c`, `comb_inj_rd_aux6_c` (plus `sys_intercept` and `cfi_trap` paths) by `cnt_v[1:0]`, failing `93/256` masks at `EMIT_W=8` | Replaced all 12 `cnt_v[1:0]` indexing sites (`:365-368`, `:384-385`, `:842-843`, `:865-868`) with full-width `int'(cnt_v)`. | Astra `replay.py bridge` (`W4 16/16`, `W8 candidate 256/256`, `W8 fixed 256/256`, 0 errors); `tb_w27_271a_bridge.cpp` (`26/26 PASS` across W4/W8 × `REG_OUT_EN=0/1` with AUX6, guest meta, faults, `sys_intercept`, `cfi_trap`, and backpressure) | **PASS** |
| **P1-A64-01** | **P1** | `aarch64_v82a_v1.json` only mapped `0x14` and `0x17` for `B imm26`, trapping (`cause=2`) on 16 MiB stride back-edge `0x16FFFFFE` (`x28=3`, `15` uops) | Added `0x15` (`a64_b_fwd_hi`) and `0x16` (`a64_b_bwd_hi`) entries in `tools/chimera/multi_isa_packs.py` and regenerated signed `tools/chimera/packs/aarch64_v82a_v1.json` (`pack_hash=0x74b1ea0d`), documenting full `B imm26` `[-128 MiB, +128 MiB - 4]` and unmapped `BL` fail-closed range. | `tb_w27_271a_a64_longbr.cpp` on live `Vw4_chimera_mpu_top` (`24/24 PASS`: 16 MiB 5-block dot `0x16FFFFFE` UOC ON/OFF -> `x28=129,856`, `1,920` uops; 1 MiB control; `0x14`/`0x15`/`0x16`/`0x17` boundaries; `BL` fail-closed `cause=2` exact EPC); `pack_compiler.py --self-test`, `multi_isa_packs.py --self-test`, `check_pack_fixtures.py`, `reference_vectors.py` PASS | **PASS** |

---

## Detailed Engineering Closure Per Deliverable

### 1. [P0-W2-01] W2-MCU Silent 2nd-uop Drop

- **Root Cause**:
  1. `config/geometry/p2.json` does not set `decode_width`, defaulting `MOSAIC_DECODE_WIDTH` to `1`.
  2. `products/w4_chimera_mpu/rtl/w2_chimera_mcu_top.sv` checked `RENAME`, `DISPATCH`, `RETIRE`, `ROB`, and `VLEN` in `w2_geom_match_o`, omitting `MOSAIC_DECODE_WIDTH >= 2`.
  3. Under `DEC_W == 1` (`g_inj_w1`), `w2_chimera_mcu_top.sv` acknowledged `u_chimera_nano` (`EMIT_W=2`) in 1 cycle and injected only `nano_emit_bits_w[31:0]`, silently dropping uop 1 (`nano_emit_bits_w[63:32]`).
- **Defense-in-Depth Fixes**:
  - `products/w4_chimera_mpu/scripts/gen_product_manifest.py` & `products/w4_chimera_mpu/config/w2_chimera_mcu.json`: Added canonical SKU `W2_CHIMERA_MCU` (`sku_enum_val=5`, `profile="p2"`, `decode_width=2`, `rename_width=2`, `dispatch_width=2`, `retire_width=2`, `rob_entries=64`, `vec_vlen=128`, `idec_queue_entries=16`, `cfg_hash64=0x115c12c94b2a236a`, `hw_cfg_hash64=0x25e0f0f38406598b`). Shared `config/geometry/p2.json` is untouched, and `W4_STD_PROD` hashes are bit-exact preserved (`cfg_hash64=0xcda80334ed543e62`, `hw_cfg_hash64=0x5bb15599ff778996`).
  - `products/w4_chimera_mpu/rtl/w2_chimera_mcu_top.sv`:
    - Tightened `w2_geom_match_o` to require `(mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH >= 2)`.
    - Wired `o_fe_br_mispred_ctr` (`br_mispred_ctr_w`) from `u_core` to detect speculative branch redirects cleanly.
    - Implemented 1-entry `pend_uop1_*_q` hold register + `nano_emit_ready_c` backpressure + `inj_flush_c` / `pend_flush_q` / `xcmd_pause_c` handling in `g_inj_w1` (`DEC_W == 1`), plus `!chim_xcmd_valid_i && chim_active_o` gating in `g_inj_w2p` (`DEC_W >= 2`).
- **Verification**:
  - Before fix (Astra `w26_width_review.md`): `p2` (`DEC_W=1`) retired `x1=2, x2=0` (`geometry_ok=1` false-positive).
  - After fix on Astra `replay.py w2` (stock `p2` `DEC_W=1`, run against baseline `tb_w25_5_mcu_family.cpp` before upgrading TB): `guest x1=2 x2=2 hits=1 geometry_ok=0` (both uops retired across 2 beats, and `w2_geom_match_o == 0` flags undersized `p2`).
  - After fix on Astra `replay.py w2_d2` (`DEC_W=2`): `guest x1=2 x2=2 hits=1 geometry_ok=1`, **11 passed, 0 failed**.
  - Upgraded `sim/tb/tb_w25_5_mcu_family.cpp` on `W2_CHIMERA_MCU` (`DEC_W=2`): **13 passed, 0 failed** (natively verifies `BEGIN_LOAD`/`VALIDATE`/`ACTIVATE` ok and RVFI `x1=1` 2x + `x2=2` 2x; note that because `tb_w25_5_mcu_family.cpp` now natively includes the RVFI check, Astra's historical `w2_guest.patch` no longer needs to be applied on top of it).
  - Dedicated `sim/tb/tb_w27_271a_w2_mcu.cpp`:
    - `DEC_W=2` (`W2_CHIMERA_MCU`): **23/23 PASS** (`w2_geom_match_o==1`, cold+hot `0x55`, same-rd RAW `0x56`, 0-uop fold `0x57`, 16-op DMEM-stalled backpressure burst with 18 stall cycles, 2nd-uop exception `0x58`, 1st-uop exception `0x59`, post-flush recovery).
    - `DEC_W=1` (stock `p2`): **23/23 PASS** (`w2_geom_match_o==0`, cold+hot `0x55`, same-rd RAW `0x56`, 0-uop fold `0x57`, 16-op backpressure burst with 33 stall cycles, 2nd-uop exception `0x58`, 1st-uop exception `0x59`, Beat-1 `chim_cstack_flush_i` suppression, post-flush recovery).
  - Formal SBY `formal/w27_271a_w2_hold.sby` (`w27_271a_w2_hold.sv` on real `w2_chimera_mcu_top.sv` `DEC_W=1`): **`bmc` PASS (depth 14, 1s)** + **`cover` PASS (5/5 witnesses, 0s)**.

### 2. [P0-CHIM-W8-01] `mosaic_chimera_v25_fe.sv` W8 Auto-Fill Truncation & UOC High-Lane Storage

- **Root Cause**:
  1. `mosaic_chimera_v25_fe.sv` declared `af_uop_cnt_q`, `af_ckpt_cnt_q`, and `cnt_v` as 3-bit `logic [2:0]`, compared against `3'(EMIT_W)` (which truncates `8 -> 3'd0`, blocking all slot captures at W8), indexed slots by `cnt_v[1:0]` (wrapping slots `4..7` back onto `0..3`), and widened `{1'b0, cnt_v}` into 4-bit `gops` (truncating at `AF_CNT_W=4`).
  2. `mosaic_chimera_uop_cache.sv` behavioral storage allocated only `lane0_mem_q..lane3_mem_q` and iterated `0..3`, discarding lanes `4..7` during W8 warm UOC refill/readback.
- **Fixes**:
  - `rtl/core/mosaic_chimera_v25_fe.sv`: Parameterized `AF_CNT_W = $clog2(EMIT_W + 1)` and `AF_IDX_W = (EMIT_W <= 1) ? 1 : $clog2(EMIT_W)` across all auto-fill capture, checkpoint salvage, and commit logic; replaced `3'(EMIT_W)` with `AF_CNT_W'(EMIT_W)`, `cnt_v[1:0]` with `cnt_v[AF_IDX_W-1:0]`, and `{1'b0, cnt_v}` with `4'(cnt_v)`.
  - `rtl/core/mosaic_chimera_uop_cache.sv` (approved in board `#813`): Preserved `lane0_mem_q..lane3_mem_q` and `HARD_SRAM_ACTIVE` 100% bit-exact for `EMIT_W <= 4`, and added `if (EMIT_W > 4) g_behav_uoc_hi_lanes` (`lane_hi_mem_q` for `gl = 4..EMIT_W-1`, supporting both `SYNC_UOC_RD=0` and `SYNC_UOC_RD=1`) plus parameterized `comb_pack_rf`, `comb_unpack_and_guard`, and `f_hit_imm32_o`.
- **Verification**:
  - Dedicated `sim/tb/tb_w27_271a_autofill.cpp` (Verilator `-Wall`, 0 warnings): **82/82 PASS** across all 4 matrix points:
    - `EMIT_W=8, COLD_EMIT_W=4, SYNC_UOC_RD=0`: **23/23 PASS** (`N=0..8` bit-exact cold==hot across lanes `0..7`, `mask=0x00..0xFF`, `bytes=0..32`, multi-beat AtomicMacro crossing slot `3->4`, overflow checkpoint salvage at `cnt=5`, branch cuts at slots `1/5/7`, `UOP_SYSTEM`, `TPL_TRAP`, NX `exec_perm_ok=0`, mid-burst backpressure, mid-accumulation flush).
    - `EMIT_W=8, COLD_EMIT_W=2, SYNC_UOC_RD=1`: **23/23 PASS**.
    - `EMIT_W=4, COLD_EMIT_W=4, SYNC_UOC_RD=0`: **18/18 PASS**.
    - `EMIT_W=4, COLD_EMIT_W=2, SYNC_UOC_RD=1`: **18/18 PASS**.
  - Existing regression `sim/tb/tb_chimera_v25_features.cpp` (`EMIT_W=4`): **125/125 checks PASS, 0 errors, `hits_4b=256/256`**.
  - Formal SBY `formal/w27_271a_autofill.sby` (`w27_271a_autofill.sv` on real `mosaic_chimera_v25_fe.sv` + real `mosaic_chimera_uop_cache.sv`): **`bmc_w8` PASS (depth 5, 381s)**, **`cover_w8` PASS (9/9 witnesses incl. `cnt=5..8`, full `8'hFF` warm UOC hit, and macro crossing slot `3->4`, 21s)**, **`bmc_w4` PASS (depth 6, 194s)**, **`cover_w4` PASS (4/4 witnesses)**.

### 3. [P1-BRIDGE-01] `mosaic_chimera_uop_bridge.sv` Boundary Mask Indexing

- **Root Cause**: 12 sites in `rtl/core/mosaic_chimera_uop_bridge.sv` (`:365-368` `sys_intercept`, `:384-385` `cfi_trap`, `:842-843` and `:865-868` normal compaction) indexed output mask vectors by `cnt_v[1:0]`, wrapping slots `4..7` onto `0..3` and failing `93/256` masks at `EMIT_W=8`.
- **Fix**: Replaced all 12 `cnt_v[1:0]` sites with full-width `int'(cnt_v)` (matching `comb_inj_pc_c` and `comb_inj_tag_valid_c`).
- **Verification**:
  - Astra `replay.py bridge`: W4 `16/16` (0 errors), W8 candidate `256/256` (0 errors), W8 fixed `256/256` (0 errors).
  - Dedicated `sim/tb/tb_w27_271a_bridge.cpp`: **26/26 PASS** across `W4 REG_OUT=0` (`6/6`), `W4 REG_OUT=1` (`7/7`), `W8 REG_OUT=0` (`6/6`), `W8 REG_OUT=1` (`7/7`), covering all `256/256` valid masks, AUX6 flags, embedded guest metadata consistency, `sys_intercept`, `cfi_trap`, `trap_valid`, and `REG_OUT_EN=1` backpressure stability.

### 4. [P1-A64-01] AArch64 16 MiB Long-Branch Encoding (`0x16FFFFFE`)

- **Root Cause**: `tools/chimera/packs/aarch64_v82a_v1.json` (generated by `tools/chimera/multi_isa_packs.py`) mapped only high bytes `0x14` (`[0, +64 MiB - 4]`) and `0x17` (`[-64 MiB, -4]`) for `B imm26`, omitting `0x15` (`[+64 MiB, +128 MiB - 4]`) and `0x16` (`[-128 MiB, -64 MiB - 4]`).
- **Fix**:
  - `tools/chimera/multi_isa_packs.py` (approved in board `#813`) & `tools/chimera/packs/aarch64_v82a_v1.json`: Added `0x15` (`a64_b_fwd_hi`) and `0x16` (`a64_b_bwd_hi`) pointing to the existing `B imm26` ParseVM entry (`vm_pc=12`), documented exact `B_UNCOND_IMM26` (`[-128 MiB, +128 MiB - 4]`) and unmapped `BL_IMM26` (`0x94..0x97`, fail-closed `EXC_ILLEGAL_INSN`) ranges in `spec_provenance`, added 9 boundary + 4 `BL` fail-closed self-tests, and regenerated the signed pack (`pack_hash=0x74b1ea0d`, `crc32=0x300a257b`, `sha256=0deab174cc78dfdadaec54088c66c5d785905dcdd6e280a6adec336b8ed2ce95`; `x86_64_modern_v1.json` untouched).
  - **Pack Hash Pinning Audit**: Audited repo for old hashes (`0x20c282a6`, `0x0b560340`, `a682c220...`, `0f49dd35...`); none are pinned in any active TB, formal fixture checker, or RVA23 signoff gate (`formal/chimera_frontend/check_pack_fixtures.py` PASS, `reference_vectors.py` PASS, `pack_compiler.py --self-test` PASS, `multi_isa_packs.py --self-test` PASS).
- **Verification**:
  - Live full-core `sim/tb/tb_w27_271a_a64_longbr.cpp` on `Vw4_chimera_mpu_top` (`W4_STD_PROD`, Sv48): **24/24 PASS**:
    - 5-block A64 dot-product at **16 MiB stride** (`0x16FFFFFE` @ `0x04040008` -> `0x00040000`):
      - UOC ON: `halted=1`, `cause=8`, `epc=0x0404000C`, `x[28]=129,856`, `retired_uops=1,920`, `guest_cycles=99,066` (before fix: trapped `cause=2` @ `0x04040008`, `x[28]=3`, `15` uops).
      - UOC OFF: `halted=1`, `cause=8`, `epc=0x0404000C`, `x[28]=129,856`, `retired_uops=1,920`, `guest_cycles=98,429`.
    - 5-block A64 dot-product at **1 MiB stride control** (`0x17EFFFFE`): UOC ON (`99,066` cyc) & OFF (`98,429` cyc), `x[28]=129,856`, `retired_uops=1,920`.
    - Positive boundaries (`0x14FFFFFF`, `0x15000000`, `0x15800000`, `0x15FFFFFF`) UOC ON & OFF: **8/8 PASS**.
    - Negative boundaries (`0x17000000`, `0x16FFFFFF`, `0x16800000`, `0x16000001`) UOC ON & OFF: **8/8 PASS**.
    - Unmapped `BL` fail-closed (`0x94000001`, `0x96FFFFFE`) UOC ON & OFF: **4/4 PASS** (`cause=2`, exact `epc == guest_pc`, older op retires, younger op never commits).

---

## Final Signoff Gates

| Gate | Scope | Result |
|---|---|---|
| **R01 Zero-Hardcoded-ISA Compliance** | `isa_oracles.check_r01(".")` across 14 Chimera RTL files + manual check of `w2_chimera_mcu_top.sv` | **PASS** (`R01 == 0`) |
| **Verilator `-Wall` Lint** | `mosaic_chimera_uop_bridge`, `mosaic_chimera_uop_cache`, `mosaic_chimera_v25_fe` (18 configs W2/W4/W8 × opts) + `w2_chimera_mcu_top` (`DEC_W=2` and `DEC_W=1`) | **PASS** (`0` warnings) |
| **Yosys `read_slang` Synthesis Check** | `bridge_w4_r0`, `bridge_w8_r1`, `uop_cache_w4`, `uop_cache_w8`, `v25_fe_w4`, `v25_fe_w8`, `w2_mcu_d1`, `w2_mcu_d2` | **PASS** (`0 $dlatch`, `0 $div`, `0 $mod`) |
| **Plan / Docs Integrity** | `python3 -B tools/check_docs.py` | **PASS** (`git_whitespace: PASS`, `330` local links ok) |
| **File Ownership Isolation** | `git diff --stat` strictly inside Track 27.1A allow-list + `#813` approved files (`config/geometry/p2.json`, `x86_64_modern_v1.json`, `mosaic_core.sv`, `w4_chimera_mpu_top.sv`, `w4_pod_top.sv`, `w8_pod_top.sv`, `docs/**` untouched) | **PASS** |
