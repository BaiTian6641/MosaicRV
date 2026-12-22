# Wave 25 Track W25-3A Forensic Audit, Real-Workload Pack Hardening & Lean 4.19 Proof Report

> **Verification Scope Classification (`2026-12-07`, Track A `P0-4` `L1–L4` Attribution):** All **`100.0%`** decode/coverage numbers reported in this audit (`324/324` `x86_64_omni_v2`, `276/276` `aarch64_omni_v2`, and all 10 Wave 25 Omni packs) represent **`L1` (Pack-Decode & Host-Oracle Reference Execution)** validation using the RTL-exact `omni_pack_validator.py` + host compilers/interpreters (`clang`, `Spike`, `CPython`, `Node v26 V8`, `Lua 5.4`, `JVM`, `DEX`). They do **NOT** claim full compiled-binary `L3`/`L4` live-RTL execution across all 12 packs; live full-core Verilator `L2`/`L3` execution results and exact per-target tiers are reported separately in [`w25_omni_real_rtl_benchmarks.md`](w25_omni_real_rtl_benchmarks.md). Additionally, `formal/chimera_frontend/ChimeraFrontend.lean` has since been extended from **`52 -> 56`** mechanized theorems (`0 sorry`, `{propext, Classical.choice, Quot.sound}`) with 4 Unified `R16` transactional-switch theorems (`r16_data_preservation`, `r16_atomic_flip`, `r16_no_stale_duc`, `r16_nano_fail_closed`).

- **Auditor:** `w25-audit-formal-neon` (Gemini 4 Neon XHigh)
- **Audited Baseline:** `master @ f2241992` (Track W25-3A real-workload corpus + 10 initial Chimera-Omni packs)
- **Contract Alignment:** Synchronized bit-for-bit with Wave 25 RTL / `pack_compiler.py` (`@w25-omni-rtl-carbon`, board `#634`–`#636`)
- **Frozen Pack Integrity:** All 6 frozen W24 packs (`wasm_core_v1`, `cisc_varlen_reg_v2`, `risc64_fixed32_v2`, `x86_64_modern_v1`, `aarch64_v82a_v1`, `ebpf_core_v1`), `rtl/`, `tools/chimera/pack_compiler.py`, and `docs/` remain **100% untouched** (`DOCS_DIFF = 0`, `R01 = 0`).

---

## 1. Executive Summary

A principal-architect forensic audit of commit `f2241992` uncovered **10 material defects** across the validator (`omni_pack_validator.py`), all 10 initial Wave 25 packs (`pack_builders.py`), the Lua 5.4 VM corpus (`managed_vm_builders.py`), and the negative-control harness (`build_omni_real_workloads.py`). While the live compiler/oracle harnesses (`riscv64-elf-gcc`+Spike, Apple Clang x86-64/AArch64/Thumb-2/Wasm32, live CPython 3.14, live Node v26 V8 Ignition, JVM `.class`, Dalvik `.dex`, Lua 5.4 `.luac`, SPIR-V/TOSA, and P4/eBPF) were genuine and bit-exact on execution outputs, the **pack validation and decode layer contained severe RTL-fidelity shortcuts and silent template-clobbering bugs** that would have failed or mis-executed on real `mosaic_chimera_parsevm.sv` hardware.

Every defect has been root-caused, hardened, and regression-locked:
1. **Validator Hardened to True RTL Semantics:** Rewrote `tools/chimera/omni_workloads/omni_pack_validator.py` to match real `mosaic_chimera_parsevm.sv` / `mosaic_chimera_v2_fe.sv` AND the locked Wave 25 binary encoding (`op=13` `PVM_PREFIX_ACC` with `cmode=0x8` `USTATE_SET`, `0x9` `USTATE_CMP`, `0xA` `USTATE_SHIFT`, `0xB` `SUB_LUT`; 16B single fetch window with multi-chunk sliding continuation up to 64B; exact `ACCEPT` `f3[8]` / `acc[0]` template selection; REX.WRXB capture + 4-prefix cap; byte-by-byte strict LEB128; `cam_prefix_sound` visibility-mask checking; `I08` `pkt_len` truncation guard; `SEC_DISPATCH` CFG checking). Also caught and resolved a `cmode=0x9` encoding collision in the Wave 25 draft contract with `@w25-omni-rtl-carbon`.
2. **All 10 Track W25-3A Packs Hardened + Lua 5.4 Hot-Loop Upgraded:** Fixed silent template-0 clobbering across 7/10 packs, authentic 2-chunk 20B CPython 3.14 `LOAD_ATTR_INSTANCE_VALUE` and 20B/28B SPIR-V streaming, severe ISA misclassifications in LoongArch64/Thumb-2/MIPS64/P4, unmapped-opcode silent acceptance, duplicate emitter ops, and hardcoded `bad_ipv4_csum`. Upgraded `table_field_sum_lua` from a 6-op straight-line snippet to a genuine 64-iteration `FORPREP`/`FORLOOP` + `GETTABLE`/`GETFIELD` hot loop (`>=450` dynamic ops, returning `10464`).
3. **Closed Real Clang `-O2 -mavx2` (x86-64) & `-O2` (AArch64) Coverage to `100.0%`:** Authored two NEW Wave 25 packs — `tools/chimera/packs/x86_64_omni_v2.json` (`0x1A`) and `tools/chimera/packs/aarch64_omni_v2.json` (`0x1B`) — without touching any frozen W24 pack:
   - **x86-64 Clang `-O2 -msse4.2 -mavx2`:** `197/324` (`55.72%`, frozen `x86_64_modern_v1`) $\rightarrow$ **`324/324` (`1249/1249` bytes, `100.0%`, `42` unique templates)** on `x86_64_omni_v2` (EVEX `0x62` strictly traps).
   - **AArch64 Clang `-O2`:** `135/276` (`48.91%`, frozen `aarch64_v82a_v1`) $\rightarrow$ **`276/276` (`1104/1104` bytes, `100.0%`, `60` unique templates)** on `aarch64_omni_v2` (`UDOT 0x4E809400` and `UDF 0x00000000` strictly reject).
4. **Extended Lean 4.19 Mechanized Metatheory (`38` $\rightarrow$ `52` Theorems):** Added 14 public theorems in `formal/chimera_frontend/ChimeraFrontend.lean` (`namespace Omni`), verified live with Lean 4.19.0 (`-DwarningAsError=true`, `0 sorry`, foundations strictly `{propext, Classical.choice, Quot.sound}`).

---

## 2. Forensic Audit Ledger of `f2241992` (Defects Found & Fixed)

| # | Severity | Component in `f2241992` | Root Cause Found in Audit | Fix Applied & Verified Result |
|---:|:---:|---|---|---|
| **F1** | **CRITICAL** | `omni_pack_validator.py:46-95` | Invented non-existent **5-bit** ParseVM opcodes `16..18` (`USTATE_SET`/`CMP`/`SHIFT`) and shifted all ParseVM fields left by 1 bit (truncating `imm32` to 31b). Real `mosaic_chimera_parsevm.sv` decodes **4-bit** `op_v = insn_v[3:0]`, so opcodes `16/17/18` would corrupt every ParseVM instruction and execute as `PEEK`/`CONSUME`/`EXTRACT` on RTL. | Locked 4-bit hardware encoding via `pack_compiler.pack_pvm_insn(op=13)` (`PVM_PREFIX_ACC`, `cmode=0x8/0x9/0xA/0xB`) + exact 5-bit Wave 25 emitter op layout + bit-24 `idx31_is_zero` + canonical `omni_config` hash tail; verified 1:1 parity on all 6 frozen W24 packs. |
| **F2** | **CRITICAL** | `omni_pack_validator.py:1154` & `pack_builders.py` (7/10 packs) | **Silent Template-0 Clobbering:** Validator set `fields[3] = tid \| 0x100` without `f3_wr = True`, while `pack_builders.py` emitted bare `ACCEPT` (`cm=0, aux8=0`). As a result: `mips64_v1` collapsed **109/111** insns to `T_MIPS_NOP` (only 2 unique templates); `p4_ebpf_v1` collapsed **15/15** eBPF insns to `T_P4_ETH`; `spirv_ml_v1` collapsed **20/20** ParseVM ops to `T_SPV_HDR`; `js_v8_v1` collapsed **13/13** ParseVM ALU/bit ops to `T_JS_WIDE_PFX`; `loongarch64_v1` collapsed 32 imm ops to `T_LA_NOP`; `jvm_se21_v1` & `lua54_v1` collapsed ParseVM ops to template 0. | Restored authentic RTL LUT$\to$ParseVM handoff (`acc[0] = lut_tpl_id & 0x3F`, `f3_wr = False`) and `ACCEPT` selection (`f3[8] ? f3[7:0] : (cm[0] ? acc[src][5:0] : aux8[5:0])`). Fixed all 10 packs to preserve `acc[0]` or write explicit `SET_FIELD f3 = tid \| 0x100`. Enforced minimum unique-template semantic assertions in `--verify-all` (e.g., `mips64_v1` `2` $\to$ `27`, `p4_ebpf_v1` eBPF `1` $\to$ `5`/`7`, `spirv_ml_v1` `4` $\to$ `11`, `js_v8_v1` $\to$ `15/12/13`). |
| **F3** | **CRITICAL** | `omni_pack_validator.py:1068, 1261-1268` | **Fake 32B Single Fetch Window:** Validator set `valid_bytes = 32` to bypass `mosaic_chimera_parsevm.sv`'s strict `<= 16B` window (`SET_LEN`/`ACCEPT` `cand > 16`), masking multi-chunk streaming bugs. | Enforced strict `valid_bytes <= 16` single-window cap with authentic multi-chunk sliding continuation (`chunk_req_o`, `stream_bytes_q <= 64`, `max_chunks` tracking). Verified in validator self-test and on live 20B Python (`max_chunks=2`) and 20B/28B SPIR-V (`max_chunks=2`). |
| **F4** | **HIGH** | `omni_pack_validator.py:1347-1356` | **Missing RTL Decode Invariants:** Dropped `PREFIX_ACC` REX.WRXB capture (`cmode[0]`) and 4-prefix cap (`cmode[1]`), dropped `SEC_DISPATCH cmode[0]==1`, allowed non-RTL `PEEK` sign-ext/field-write, lacked `cam_prefix_sound` visibility-mask partial-truncation checking, and counted multi-byte LEB128 as 1 step instead of 1 step/byte. | Implemented exact RTL semantics for every ParseVM opcode, byte-by-byte strict LEB128 step accounting, visibility-mask CAM prefix soundness checks, `I08` `pkt_len` bounds guard, and `SEC_DISPATCH` CFG verification; added live self-test invoked on every `--verify-all`. |
| **F5** | **HIGH** | `pack_builders.py:724` (`python_pep659_v1`) | **CPython 3.14 20B $\to$ 16B Truncation:** Real CPython 3.14 `LOAD_ATTR_INSTANCE_VALUE` (`0xB4`) is **20 bytes** (2B op + 9$\times$2B inline `CACHE`). `f2241992` truncated it to 16B, leaking 4 trailing cache bytes as **4 phantom `T_PY_CACHE` instructions** (`27` decoded vs `23` real instructions in `point_attr_sum_py`). | Implemented authentic 2-chunk 20B ParseVM decode (`CONSUME 14` + `CONSUME 4`, `max_chunks=2`). `point_attr_sum_py` now decodes **23/23** real instructions with **0** phantom `T_PY_CACHE` ops (`109` total Python insns across all 4 functions, matching CPython `dis` 1:1). |
| **F6** | **HIGH** | `pack_builders.py` (`loongarch64_v1`, `thumb2_v1`, `mips64_v1`) | **Severe ISA Semantic Misclassifications:** In `loongarch64_v1`: `0x2A ld.wu` decoded as `T_LA_ST_W` (store!), `0x2C xvst` as `T_LA_XVLD` (load!), `0x6C bgeu` as `T_LA_XVADD_W` (vector add!), `0x6B bltu` as `T_LA_BGE`, `bstrpick.d` as `T_LA_BSTRINS_D`, and 8 `0x00` ALU/shift/bitmanip ops fell through to `T_LA_MUL_W`. In `thumb2_v1`: `0xF0` ignored `hw1[15]` so 3 `beq.w`/`bne.w` branches decoded as ALU; `0xE9` decoded `ldrd` (load!) as `MEM_STP` (store!); `0xF8` decoded `str` (store!) as `MEM_LW` (load!). In `mips64_v1`: `SPECIAL2` hardcoded `T_MIPS_MUL` ignoring `clz` (`0x20`), and `SPECIAL` ignored all funct codes except `jr`. | Added exact sub-opcode ParseVM dispatch for all LA64 `op10`/`op17`/`op22`/LASX ops (`33` unique templates), all MIPS64 `SPECIAL`/`SPECIAL2` functs + branch-in-delay-slot reject (`27` unique templates), and Thumb-2 `0xE9`/`0xF0..0xF7`/`0xF8`/`0xFA`/`0xFB` (`31` unique templates, verified 1:1 against every Clang mnemonic). |
| **F7** | **HIGH** | `pack_builders.py` (`p4_ebpf_v1`) & `build_omni_real_workloads.py:223` | **P4 Parser Shortcuts & Fake Negative Control:** `_s_ipv4_a` discarded IPv4 `proto` (routing TCP to UDP!); `_s_udp` peeked byte 8 before checking `dport == 443` (falsely truncating payloadless 8B UDP); `p_ebpf_gate` at `pc=0` accepted arbitrary illegal bytes at `ustate=0` as `T_P4_ETH`; `bad_ipv4_csum` negative control was a hardcoded string `"RFC1071_FOLD_MISMATCH"`. | Added `p_root_miss` at `pc=0`, real IPv4 `proto` (`17=UDP` vs `6=TCP`) branching (verified on IPv4+TCP packet), `dport == 443` gate before QUIC byte peek (verified on 42B payloadless UDP:53), and live `T_P4_IPV4_B_CSUM` + `rfc1071_verify()==False` execution in `--verify-all`. |
| **F8** | **MEDIUM** | `pack_builders.py` (`dalvik_dex_v1`, `python_pep659_v1`, `p4_ebpf_v1`) | **Unmapped-Opcode Silent Acceptance:** Entry `pc=0` accepted unmapped opcodes instead of rejecting. | Placed strict `p_root_reject` (`REJECT aux=2`) at `pc=0` across packs; verified live illegal-opcode rejection on `p4_ebpf_v1`, `python_pep659_v1`, `dalvik_dex_v1`, `jvm_se21_v1`, `x86_64_omni_v2`, and `aarch64_omni_v2`. |
| **F9** | **MEDIUM** | `pack_builders.py` (`_tpl()`) | **Duplicate Primary Emitter Ops:** `T_T2_PUSH16`/`POP16`, `T_TOSA_*`, and `T_P4_IPV4_B_CSUM` emitted duplicate `loop_bitmask`/`loop_tile_mac`/`fold_csum` ops in `ops[]`. | Parameterized `_tpl(..., op0_kind=..., op0_extra=...)` so each macro emits exactly one primary hardware uop. |
| **F10** | **MEDIUM** | `managed_vm_builders.py` (`table_field_sum_lua`) | **Non-Loop Dynamic VM Kernel:** `table_field_sum_lua` was a 6-op straight-line snippet instead of a multi-iteration hot loop suitable for measuring warm-loop `Chimera-DµC` hit rate (`>=95%`). | Upgraded to a genuine 64-iteration `FORPREP`/`FORLOOP` + `GETTABLE (0x0C)` + `GETFIELD (0x0E)` hot loop (`14` static insns, `>=450` dynamic ops, returning `10464` matching JVM/DEX/Python/JS bit-for-bit, preserving `DEOPT_SHAPE_MT` `scause=22`). |
| **Bonus** | **HIGH** | Cross-agent contract sync (`#634` $\to$ `#636`) | Caught a `cmode=0x9` encoding collision between `USTATE_SET imm` and `USTATE_CMP` in the initial Wave 25 `pack_compiler.py` draft. | Coordinated with `@w25-omni-rtl-carbon` to lock clean 1:1 `cmode=0x8` (`offset[1]=imm_sel, offset[0]=to_field`) / `0x9` (`offset[0]=inv`) / `0xA` / `0xB`. |

---

## 3. Real Clang `-O2 -mavx2` (x86-64) & `-O2` (AArch64) Coverage Closure (`100.0%`)

Without touching the 6 frozen W24 packs, two new Wave 25 Chimera-Omni packs were authored in `tools/chimera/omni_workloads/omni_native_v2_builders.py`:

| Target | Pack | Mode | Frozen W24 Coverage (Untouched) | New Wave 25 Omni Coverage | ParseVM Insns / Worst Steps | Unique Templates | Negative Controls Verified |
|---|---|---:|---:|---:|---:|---:|---|
| **T07 x86-64** (`clang -O2 -msse4.2 -mavx2`) | `x86_64_omni_v2` | `0x1A` | `197/324` (`55.72%`, `696/1249B`) | **`324/324` (`100.0%`, `1249/1249B`)** | `230 / 71` (`max_live=54`) | **`42`** | `EVEX 0x62` (`reject` trap), `0x06` (`reject`) |
| **T02 AArch64** (`clang -O2`) | `aarch64_omni_v2` | `0x1B` | `135/276` (`48.91%`, `540/1104B`) | **`276/276` (`100.0%`, `1104/1104B`)** | `177 / 23` (`max_live=23`) | **`60`** | `UDOT 0x4E809400` (`reject`), `UDF 0x00000000` (`reject`) |

Architectural highlights:
- **`x86_64_omni_v2` (`0x1A`, `pack_req_ztso=1`, `vec_vlen256=True`, `ustate_mode=3`):** Uses hardware `PREFIX_ACC` (up to 5$\times$ `0x66` + `0x2E` + `0xF2/0xF3` + `REX 0x40..0x4F` with REX.WRXB nibble capture), Wave 25 `SUB_LUT` (`cmode=0xB`) for the full 8-opcode architectural ALU column (`01..39`) and `push`/`pop` (`50..5F`), an authentic Intel SDM Table 2-2/2-3 shared ModR/M + SIB + disp8/disp32/RIP-relative + imm0/1/4 decoder, `0F` 2-byte escapes (`0F 1F` up to 14B `nopw`, `cmovcc`, `jcc rel32`, `setcc`, `movzbl`, `popcntl`), and VEX2 (`0xC5`, incl. 3B ModR/M-less `vzeroupper`) + VEX3 (`0xC4` maps 1/2/3, incl. RIP-relative `vpbroadcastd` and map-3 `+imm8` permutes/blends).
- **`aarch64_omni_v2` (`0x1B`, `op_shift=24, op_mask=0xFF`, `idx31_is_zero=True` on XZR/WZR templates):** Combines 31 single-cycle Tier-1 SRAM LUT entries with 13 exact ARMv8-A sub-opcode `PEEK_LE` chains (`0x0E`, `0x13`, `0x1A`, `0x2A`, `0x4E`, `0x53`, `0x6E`, `0x6F`, `0x71`, `0x72`, `0xA9`, `0xAD`, `0xF9`), preserving `idx31_is_zero: False` on SP-capable memory/add-imm templates and rejecting unsupported encodings (`UDOT`, `UDF`).

---

## 4. Complete 12-Pack Chimera-Omni Corpus Scoreboard

| Target | Pack | Mode | `pack_hash` | LUT | PVM | Tpls | Worst Steps | Max Chunks | Decoded Insns | Decoded Bytes (Cov) | Unique Templates / Stream |
|---|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---|
| `T02_aarch64` | `aarch64_omni_v2` | `0x1b` | `0x862ccb47` | 44 | 177 | 61 | 23 | 1 | 276 | `1104/1104 (100.0%)` | `60` |
| `T03_loongarch64` | `loongarch64_v1` | `0x10` | `0xd6e0134e` | 41 | 179 | 49 | 43 | 1 | 118 | `472/472 (100.0%)` | `33` |
| `T04_mips64` | `mips64_v1` | `0x11` | `0x89e65969` | 12 | 112 | 28 | 38 | 1 | 111 | `444/444 (100.0%)` | `27` |
| `T05_thumb2` | `thumb2_v1` | `0x12` | `0x7b65b343` | 141 | 63 | 31 | 8 | 1 | 565 | `1552/1552 (100.0%)` | `31` |
| `T07_x86_64` | `x86_64_omni_v2` | `0x1a` | `0xb39732de` | 89 | 230 | 45 | 71 | 1 | 324 | `1249/1249 (100.0%)` | `42` |
| `T08_jvm_se21` | `jvm_se21_v1` | `0x13` | `0xc065f184` | 53 | 30 | 19 | 8 | 1 | 104 | `155/155 (100.0%)` | `12/12/12` |
| `T09_dalvik_dex` | `dalvik_dex_v1` | `0x14` | `0x20068401` | 52 | 1 | 17 | 1 | 1 | 54 | `174/174 (100.0%)` | `9/9/10` |
| `T10_python_pep659` | `python_pep659_v1` | `0x15` | `0x1afeefb1` | 23 | 5 | 18 | 4 | 2 | 109 | `542/542 (100.0%)` | `16/14/13/4` |
| `T11_lua54` | `lua54_v1` | `0x16` | `0x6425642a` | 23 | 10 | 13 | 9 | 1 | 45 | `180/180 (100.0%)` | `10/9` |
| `T12_js_v8` | `js_v8_v1` | `0x17` | `0xef3f98a2` | 40 | 52 | 17 | 8 | 1 | 101 | `219/219 (100.0%)` | `15/12/13` |
| `T13_spirv_ml` | `spirv_ml_v1` | `0x18` | `0xe72db905` | 29 | 43 | 18 | 18 | 2 | 38 | `476/476 (100.0%)` | `11/7` |
| `T14_p4_ebpf` | `p4_ebpf_v1` | `0x19` | `0x1499bf56` | 21 | 163 | 21 | 40 | 1 | 50 | `467/467 (100.0%)` | `4/7/9/5/7` |

*(Plus `T01_rva23_baseline`: `278` insns / `814B`, Spike `minstret=27538`; and `T06_wasm32`: frozen `wasm_core_v1` `0x000a7be1`, `0` missing opcodes, live Node V8 verified.)*

---

## 5. Lean 4.19 Mechanized Metatheory Extension (`38` $\rightarrow$ `52` Theorems)

Verified live with `Lean 4.19.0` (`lean -DwarningAsError=true --stdin`, **`0 sorry`**, **`0` warnings**), plus `python3 -B formal/chimera_frontend/check_pack_fixtures.py` (`PASS`). Every single one of all **52** theorems depends strictly on standard Lean foundations **`{propext, Classical.choice, Quot.sound}`** (`bad = []`).

| # | Theorem (`formal/chimera_frontend/ChimeraFrontend.lean`) | Property Proved | Axioms |
|---:|---|---|---|
| 39 | `ChimeraFrontend.Omni.ustate_pred_shift_terminates_le4` | Mode A (`PRED_SHIFT` / Thumb-2 `IT`) always reaches `0` in `<= 4` steps for all `u : BitVec 8`. | `propext, Quot.sound` |
| 40 | `ChimeraFrontend.Omni.ustate_pred_shift_exact_block_lengths` | Exact 1-, 2-, 3-, and 4-instruction `IT` block lengths & predicate bits match ARMv7-M semantics. | `propext` |
| 41 | `ChimeraFrontend.Omni.ustate_ckpt_rollback_isomorphism` | Mid-`IT` exception/mispredict checkpoint-rollback restores exact `(pc, parse_ustate_q)` across arbitrary speculative steps. | `propext` |
| 42 | `ChimeraFrontend.Omni.ustate_defer_br1_atomic_equiv_and_fault_epc` | Mode B (`DEFER_BR_1` / MIPS64 delay slot) `{branch, delay_slot}` atomic macro equivalence & exact `EPC = br_pc` recovery on delay-slot fault. | `propext` |
| 43 | `ChimeraFrontend.Omni.ustate_mode_cd_deterministic_and_bounded` | Mode C (`PREFIX_SCALE`) & Mode D (`HDR_STATE` P4) deterministic state transitions and bounded header-graph acceptance/rejection. | `propext, Quot.sound` |
| 44 | `ChimeraFrontend.Omni.duc_distinct_ustate_never_aliases` | Two `Chimera-DµC` entries at the same `(PC, sp)` with `u1 != u2` never alias. | `propext` |
| 45 | `ChimeraFrontend.Omni.duc_lookup_soundness` | Matching `(PC, sp, parse_ustate)` in `Chimera-DµC` returns exact post-fold semantics. | `propext` |
| 46 | `ChimeraFrontend.Omni.vreg_window_hot16_injective_and_disjoint` | `VReg-Window` hot slots `v_idx < 16` map injectively to `x8..x23`, strictly disjoint from `x0..x7` and `Temp_Acc = x24`. | `propext, Quot.sound` |
| 47 | `ChimeraFrontend.Omni.vreg_window_spill_aligned_and_non_overlapping` | Spill slots `v_idx >= 16` map injectively to 8-byte aligned `Tile-L0` addresses `[base + 8*v_idx]` with zero byte overlap. | `propext, Quot.sound` |
| 48 | `ChimeraFrontend.Omni.vreg_window_global_injective` | Global `VReg-Window` bijection across hot register window and spill frame for all `v1 != v2`. | `propext, Quot.sound` |
| 49 | `ChimeraFrontend.Omni.tag_guard_eq_non_bypassable` | Failed `UOP_TAG_GUARD_EQ` preserves committed architectural state & store-queue release strictly invariant (`0` speculative leak) with exact deopt `PC_k`. | `propext, Quot.sound` |
| 50 | `ChimeraFrontend.Omni.shape_ic_guard_non_bypassable_and_pass_sound` | `UOP_SHAPE_IC_GUARD` non-bypassability on hidden-class mismatch & exact property-slot soundness on hit. | `propext` |
| 51 | `ChimeraFrontend.Omni.useq_loop_bounded_terminates_le16` | `USEQ_LOOP_BOUNDED` (`I16`) bitmask/tile micro-sequences terminate in `<= 16` steps for all masks/counts. | `propext, Quot.sound` |
| 52 | `ChimeraFrontend.Omni.i08_packet_end_truncation_safety` | `I08` packet-mode extraction never reads beyond `pkt_len`, returning bounded fault/truncation whenever `off + width > pkt_len`. | `propext, Classical.choice, Quot.sound` |

---

## 6. Verification Gates & Hygiene Summary

| Gate | Command / Scope | Result |
|---|---|---|
| Live Corpus + 12-Pack Rebuild (`--verify-all`) | `python3 -B tools/chimera/build_omni_real_workloads.py --verify-all` | **PASS** (14 targets, 12 new Omni packs 100.0%, 6 frozen W24 packs verified) |
| 2-Run Bit-Identical Determinism | `shasum -a 256` diff over corpus JSON + 5 C++17 headers + 12 pack JSONs | **PASS** (`DETERMINISM_BIT_IDENTICAL=PASS`) |
| Generated C++17 Header Compilation | `clang++ -std=c++17 -Wall -Wextra -Werror -fsyntax-only` (`omni_real_workloads_all.h`) | **PASS** (`CLANGPP_WERROR_HEADERS=PASS`) |
| Lean 4.19 Mechanized Proofs & Fixtures | `lean -DwarningAsError=true` + `#print axioms` (52/52) + `check_pack_fixtures.py` | **PASS** (`52` theorems, `0 sorry`, foundations `{propext, Classical.choice, Quot.sound}`) |
| R01 Zero-Hardcoded-ISA Compliance | `python3 -B tools/chimera/isa_oracles.py --check-r01` | **PASS** (`13` Chimera RTL files clean, `R01 = 0`) |
| Repo Docs / Records / Isolation Gates | `make check-docs check-records check-isolation` | **PASS** (`25` docs, `186` packages / `271` cases, `11` isolation checks) |
| Hygiene & Exclusive Ownership | `DOCS_DIFF=0`, `0` `.md` in `sim/`/`build/`, `0` commercial EDA names, `0` diff on `rtl/`, `pack_compiler.py`, & 6 frozen W24 packs | **PASS** |

---

## 7. Wave 25 Blast-Radius Audit (`#642`) P0 / P1 / P2 Closure (`w25-corpus-fix-neon`)

- **Hardening Engineer:** `w25-corpus-fix-neon` (Gemini 4 Neon XHigh)
- **Base Commit:** `master @ 742daf9e`
- **Contract Alignment:** Locked `#636` binary encoding (`op=13` `cmode=0x8/0x9/0xA/0xB`, `_pack_omni_emit_op`, `idx31_is_zero` bit 24, `omni_config` hash tail) preserved 100% bit-exact; P0 `endian_be=False, be_extract=True` contract synchronized with `@w25-omni-rtl-carbon` (`#644`).
- **Exclusive Scope Preserved:** `0` diff on `rtl/`, `products/`, `formal/`, `docs/`, `tools/chimera/pack_compiler.py`, and all 6 frozen W24 packs.

### 7.1 Item-by-Item Closure Ledger (`1 P0 + 4 P1 + 5 P2 = 10/10 Closed`)

| ID | Severity | Files Hardened | Fix Implemented & Live Verification Proof |
|---|:---:|---|---|
| **P0** | **P0** | `pack_builders.py`, `omni_pack_validator.py`, `build_omni_real_workloads.py`, `{mips64,jvm_se21,p4_ebpf}_v1.json` | Locked single-source-of-truth `endian_be=False, be_extract=True` on `mips64_v1`, `jvm_se21_v1`, and `p4_ebpf_v1` so `vm_fetch` stays strictly byte-sequential (zero 32b swizzling of variable-length JVM/P4 streams, zero MIPS64 double-swap). Implemented faithful 32b word-swizzle (`_swizzle_be32_window`) for `endian_be=True` in `omni_pack_validator.py`, added fail-closed `OmniPackError` guard rejecting `endian_be=True && be_extract=True`, exported `be_extract` in `OmniPackConfig`, and locked 3 unit self-tests in `self_test_rtl_semantics_and_existing_packs()`. |
| **P1-1** | **P1** | `c_kernels_runner.py`, `omni_native_v2_builders.py`, `build_omni_real_workloads.py`, `aarch64_omni_v2.json` | Implemented `_link_elf_flat_image()` relocating `.text` + all aligned `SHF_ALLOC .rodata*` sections into position-independent flat executable images: **x86-64** (`1249B` `.text` + `172B` `.rodata` = `1452B` flat, **`13/13`** `PC32`/`PLT32` relocs resolved, `0` unresolved) and **AArch64** (`1104B` `.text` + `112B` `.rodata` = `1264B` flat, **`20/20`** `ADRP`/`LO12`/`CALL26` relocs resolved, `0` unresolved). Relocating AArch64 caught missing backward-`BL` (`0x95..0x97`), `B` (`0x15..0x16`), and `ADRP` (`0xB0/0xD0/0xF0`) LUT entries in `aarch64_omni_v2`, now closed to **`276/276 (100.0%)`** alongside `x86_64_omni_v2` **`324/324 (100.0%)`**. Exported `.rodata`, offsets, flat images, and `STT_FUNC` entry offsets in `omni_native_workloads.h`. **Live silicon execution verified:** BOTH flat binary images loaded into page-aligned `MAP_JIT`/`RWX` memory and executed live (AArch64 native Apple Silicon + x86-64 AVX2 via Rosetta 2), matching Spike RVA23 bit-for-bit on all 5 kernels (`crc32=0xdcf36eda`, `matvec=0xcb68e0aa`, `fsm=0xee88ad7f`, `bitmix=0x74b150f7`, `all=0x327bc3a5bfd9b05d`). |
| **P1-2** | **P1** | `risc_binary_kernels.py`, `pack_builders.py`, `loongarch64_v1.json` | Fixed all 4 official LoongArch64 LASX `.w` opcodes (`LSX \| 0x04000000 \| (2<<15)`): `xvadd.w=0x740B0000` (`0x0E816`), `xvsub.w=0x740D0000` (`0x0E81A`), `xvmul.w=0x74850000` (`0x0E90A`), `xvmadd.w=0x74A90000` (`0x0E952`) across `LoongArchAssembler`, `LoongArch64Oracle`, and `pack_builders.py`; added `verify_lasx_opcodes()` bitfield-formula self-check, exercised `xvmul.w` live in `la_lasx_dot` (`120/120`, `34` unique templates), and verified all 4 old bogus LASX opcodes strictly `REJECT`. |
| **P1-3** | **P1** | `risc_binary_kernels.py`, `pack_builders.py`, `mips64_v1.json` | Fixed inverted MIPS64 R6 `SELEQZ` (`(rt==0)?rs:0` $\to$ `ALU_CZERO_NEZ`) and `SELNEZ` (`(rt!=0)?rs:0` $\to$ `ALU_CZERO_EQZ`) in both `pack_builders.py` and `Mips64Oracle`. Strictly separated pure **MIPS64 R2** (`mips_r2_crc32`, `mips_r2_matvec`, `108` insns, `SPECIAL2`/delay slots) from pure **MIPS64 R6** (`mips_r6_select`, `8` insns, `seleqz`/`selnez`) into disjoint streams, verifying all 4 `(op, rt==0 / rt!=0)` combinations with non-zero `rt` (`1`, `7`) so polarity can never cancel. |
| **P1-4** | **P1** | `pack_builders.py`, `accel_net_builders.py`, `build_omni_real_workloads.py`, `p4_ebpf_v1.json` | Eliminated the hardcoded 3-MAC-prefix (`0x00..0x02`) LUT hack in `p4_ebpf_v1`. P4 wire packets (`pkt_buf_mode=1`) enter at `ustate=0x01` (`ETH_START`) and dispatch directly to `_s_eth` regardless of MAC byte 0, while eBPF runs at `ustate=0x00` with a pure 18-entry eBPF LUT. Added 3 live verification packets (`FF:FF:FF:FF:FF:FF` broadcast IPv4+TCP, `33:33:...` IPv6 multicast UDP, `B7:07:...` eBPF-opcode-colliding MAC IPv4+UDP), proved **256/256** arbitrary MAC first-octets (`0x00..0xFF`) decode cleanly to `T_P4_ETH` at `ustate=0x01`, and verified illegal eBPF opcodes (`0x00`, `0xFF`) strictly reject at `ustate=0x00`. |
| **P2-1** | **P2** | `managed_vm_builders.py` | Fixed JVM `point_field_sum_jvm` `j3.istore(4)` $\to$ `j3.astore(4)` (`0x3A 0x04`) and upgraded `parse_and_exec_jvm_class()` with strict JVM `I` vs `A` operand-stack/local-slot type verification from method descriptors. |
| **P2-2** | **P2** | `managed_vm_builders.py` | Fixed Lua 5.4 `ADDI`/`SHRI`/`SHLI` excess-127 `sC = C - 127` (`iABsC`) with live negative-`sC` test (`42 + (-5) == 37`), fixed `FORPREP` `Bx` (`pc += bx + 1`) with live 0-iteration skip test, replaced `.luac` raw integer writes with canonical Lua 5.4 7-bit MSB-terminated varints + `maxstack=20`, and added `parse_luac_chunk()` so the oracle executes bytecode & constants parsed directly from the `.luac` container. |
| **P2-3** | **P2** | `managed_vm_builders.py`, `build_omni_real_workloads.py` | Upgraded `build_valid_dex_container()` to emit spec-compliant DEX v035 (`sorted` ID tables, non-empty `proto_ids` + `type_lists`, `class_defs`, ULEB128 `class_data_item` linking every `code_item`, `map_list`, valid SHA-1 & Adler-32) and added `parse_dex_container()` so all 3 Dalvik kernels execute directly from container-parsed `code_items`. Removed the untested, non-pack-mapped MicroPython orphan stub (`_build_and_exec_micropython_crc32` / `kMicroPythonMpy`) so 100% of corpus workloads are backed by verified packs. |
| **P2-4** | **P2** | `accel_net_builders.py`, `pack_builders.py`, `build_omni_real_workloads.py`, `spirv_ml_v1.json` | Fixed RFC 9669 64-bit sign-extension on ALU64 immediate ops (`0x47`/`0x57`/`0xA7`) in `exec_ebpf_xdp` (verified via live unit check), upgraded `xdp_rfc9669` (`20` insns) to test `MOVSX8` on negative bytes (`dst_ip[0]=0xC0=-64`, `ttl=0xFE=-2`) + `XOR64_IMM -1`, added canonical `OpEntryPoint GLCompute %8 "main"` (`0x0F`, 20B 2-chunk) to SPIR-V module + `spirv_ml_v1` LUT, and explicitly documented `TOSA_OP` (`0xE0..0xE6`) as a custom 64-bit Chimera-Omni ML micro-tile descriptor IR (not binary Arm TOSA FlatBuffer). |
| **P2-5** | **P2** | `c_kernels_runner.py` | Fixed `Thumb2Oracle` modified-immediate `dp_op==0xA` (`ADC` $\to$ `_add_flags(..., self.C)`) + `0xB` (`SBC`) with live carry-in unit self-test, and disassembled `t2_insns` (plus `x86_insns`/`a64_insns`) directly from relocated `.text` ELF copies with byte-for-byte assertion against patched `.text`. |

### 7.2 Refreshed 12-Pack Scoreboard & Verification Gates (`master @ 742daf9e` + P0/P1/P2 Closure)

| Target | Pack | Mode | `pack_hash` | `endian_be`/`be_extract` | LUT | PVM | Tpls | Worst Steps | Max Chunks | Decoded Insns | Decoded Bytes (Cov) |
|---|---|---:|---|:---:|---:|---:|---:|---:|---:|---:|---:|
| `T02_aarch64` | `aarch64_omni_v2` | `0x1b` | `0xb60c22a9` | `F / F` | 52 | 177 | 61 | 23 | 1 | 276 | `1104/1104 (100.0%)` |
| `T03_loongarch64` | `loongarch64_v1` | `0x10` | `0x2141c186` | `F / F` | 41 | 179 | 49 | 43 | 1 | 120 | `480/480 (100.0%)` |
| `T04_mips64` | `mips64_v1` | `0x11` | `0x116c8424` | **`F / T`** | 12 | 112 | 28 | 38 | 1 | 116 | `464/464 (100.0%)` |
| `T05_thumb2` | `thumb2_v1` | `0x12` | `0x7b65b343` | `F / F` | 141 | 63 | 31 | 8 | 1 | 565 | `1552/1552 (100.0%)` |
| `T07_x86_64` | `x86_64_omni_v2` | `0x1a` | `0xb39732de` | `F / F` | 89 | 230 | 45 | 71 | 1 | 324 | `1249/1249 (100.0%)` |
| `T08_jvm_se21` | `jvm_se21_v1` | `0x13` | `0xeaa17913` | **`F / T`** | 53 | 30 | 19 | 8 | 1 | 104 | `155/155 (100.0%)` |
| `T09_dalvik_dex` | `dalvik_dex_v1` | `0x14` | `0x20068401` | `F / F` | 52 | 1 | 17 | 1 | 1 | 54 | `174/174 (100.0%)` |
| `T10_python_pep659` | `python_pep659_v1` | `0x15` | `0x1afeefb1` | `F / F` | 23 | 5 | 18 | 4 | 2 | 109 | `542/542 (100.0%)` |
| `T11_lua54` | `lua54_v1` | `0x16` | `0x6425642a` | `F / F` | 23 | 10 | 13 | 9 | 1 | 45 | `180/180 (100.0%)` |
| `T12_js_v8` | `js_v8_v1` | `0x17` | `0xef3f98a2` | `F / F` | 40 | 52 | 17 | 8 | 1 | 101 | `219/219 (100.0%)` |
| `T13_spirv_ml` | `spirv_ml_v1` | `0x18` | `0xa93a6a9c` | `F / F` | 30 | 43 | 18 | 18 | 2 | 39 | `496/496 (100.0%)` |
| `T14_p4_ebpf` | `p4_ebpf_v1` | `0x19` | `0x3a6c67d6` | **`F / T`** | 18 | 163 | 21 | 42 | 1 | 69 | `665/665 (100.0%)` |

All post-hardening verification gates passed live:
- `python3 -B tools/chimera/build_omni_real_workloads.py --verify-all`: **PASS** (`14` targets, `12` Wave 25 packs `100.0%`, `6` frozen W24 packs bit-exact, live flat-image execution on Apple Silicon `arm64` + Rosetta 2 AVX2 `x86_64`)
- 2-run SHA-256 bit-identical determinism across all `18` generated files (`corpus_json_sha256=cb02b9a7...`): **PASS** (`DETERMINISM_BIT_IDENTICAL=PASS`)
- `clang++ -std=c++17 -Wall -Wextra -Werror -x c++-header -fsyntax-only build/w25_omni_workloads/omni_real_workloads_all.h`: **PASS** (`CLANGPP_WERROR_HEADERS=PASS`)
- `python3 -B tools/chimera/isa_oracles.py --check-r01`: **PASS** (`13` Chimera RTL files clean)
- `python3 -B formal/chimera_frontend/check_pack_fixtures.py`: **PASS**
- `make check-docs check-records check-isolation`: **PASS** (`25` docs, `186` packages / `271` cases, `11` isolation checks)
- Hygiene & Exclusive Ownership: `DOCS_DIFF=0`, `0` `.md` in `sim/`/`build/`, `0` commercial EDA names, `0` diff on `rtl/`, `products/`, `formal/`, `docs/`, `tools/chimera/pack_compiler.py`, and all 6 frozen W24 packs.
