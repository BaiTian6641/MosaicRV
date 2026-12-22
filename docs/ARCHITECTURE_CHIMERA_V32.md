# MosaicRV Chimera Programmable Frontend v3.2 Architecture Guide

This document specifies the unified **Chimera Programmable Frontend v3.2** architecture (`rtl/core/chimera/*_v32.sv`, Pack v3.2 `"CP32"` schema in `sw/packs_v32/`) spanning **Profile A (`Chimera-Nano v3.2` Embedded RTOS/IoT MCU)**, **Profile B (`Chimera-Omni v3.2` High-Performance OoO MPU)**, and **W8 Fused Dual-Core Pod** deployments.

> **Governance & Honesty Notice:** Every RTL module under `rtl/core/chimera/` obeys **`R01 == 0`** (zero hardcoded x86, ARM/Thumb-2, AArch64, WebAssembly, MicroPython, or QuickJS opcodes, mnemonics, or ISA-specific decoders in RTL). All baseline figures explicitly cite frozen measured baselines (`W1.5 v5.6 @ df505c11` and `W4 v3.1 @ c671b821`); all v3.2 area/frequency projections are explicitly marked as engineering target budgets separate from live simulation/formal receipts.

---

## 1. Architectural Vision: One `R01 == 0` Frontend, Two Scalable Profiles, One `"CP32"` Pack

Chimera v3.2 eliminates the three-way architectural fragmentation of prior generations (`mosaic_chimera_nano_mcu_fe.sv` vs. W1.5 `mcu_chimera_fe.sv` vs. W4 `mosaic_chimera_v31_fe_top.sv`). Both embedded MCUs and high-performance MPUs instantiate the **exact same parameterized SystemVerilog frontend** (`mosaic_chimera_v32_fe_top.sv` + `mosaic_chimera_v32_pkg.sv`) driven by a single CRC-32C Castagnoli signed **`"CP32"` Pack v3.2** container.

```mermaid
flowchart TD
    PACK["Signed Pack v3.2 Binary (CP32)\n64B Header + Capability Flags + Tier-0 LUT + Tier-1 CAM\n+ 16x96b FMT_TBL + 2x32 REG_MAP + Len/Aux/Pfx LUTs\n+ TPL_SRAM + Tag/IC Descriptors + Slot-0 Hooks + CRC-32C"]

    subgraph FE["Unified R01==0 Parameterized Chimera v3.2 Frontend (rtl/core/chimera/)"]
        PATCH["Pack Loader & Post-Silicon Patch Ctrl\n(mosaic_chimera_ucode_patch_ctrl_v32)\n1-Cycle CRC-32C + Soft-FP64 Rewrite + upc[3:0]"]
        HOOK["Slot-0 Errata & Extension Hook CAM\n(mosaic_slot0_hook_cam_v32)\n16 Nano / 32 Omni Entries, 0-Cycle Native Bypass"]
        FETCH["Streaming Fetch & Boundary Slicer\nNano: 16B XIP_SBUF (0 Predec SRAM)\nOmni: bndry_predec_v32 + 2B/cyc D0_v32 (4W II=1)"]
        DEC["Hierarchical R01==0 Decoder\nPFX_FSM (8-State) -> Tier-0 LUT (1-4x256x16b)\n+ Tier-1 CAM (32/64) + 16x96b FMT + 2x32 REG_MAP"]
        MS["Unified Microstate & Virtual ToS Window\n(mosaic_chimera_microstate_v32)\nK=4 Nano / K=8 Omni GPRs + [guest_sp] Spill/Fill + Safepoint"]
        DYN["Dynamic Script Engine & Micro-IC\n(mosaic_chimera_dyn_engine_v32)\nTAG_CFG[0..3] + 16/64-Entry Shape Micro-IC + 2-3c Bailout"]
        UOC["ToS-Relative UOC (mosaic_chimera_uop_cache)\nNano: 0/4/8/16 KiB SKU | Omni: 1024x4 L1-UOC\nL1-UOC ENABLED for Stack Bytecodes + patch_epoch Tag"]
        EQ["Width-Agnostic Elastic Uop Queue\n(mosaic_chimera_elastic_q_v32)\naccept_cnt_i -> 1W / 1.5W / 2W / 4W / 8W Pod"]
    end

    PACK --> PATCH
    PATCH --> HOOK
    PATCH --> FETCH
    PATCH --> DEC
    PATCH --> DYN
    FETCH --> HOOK
    HOOK -->|"Native RV64 (0 cyc)"| EQ
    HOOK -->|"Hook Inline uCode / Guest Mode"| DEC
    DEC --> MS --> DYN --> UOC --> EQ
    FETCH -->|"Warm UOC Hit"| UOC
```

---

## 2. Scenario Comparison: Profile A (`Nano v3.2`) vs. Profile B (`Omni v3.2`) vs. `W8 Pod`

| Dimension | **Profile A: `Chimera-Nano v3.2`** (`PROFILE_NANO=1`) | **Profile B: `Chimera-Omni v3.2`** (`PROFILE_NANO=0`) | **W8 Fused Dual-Core Pod** (`mosaic_fused_dualcore`) |
| :--- | :--- | :--- | :--- |
| **Target Deployment** | Hard-RT IoT/edge MCUs (`W1.5 Lake Wingra` `RV64IMACBF`, **no FP64 `D`**; `W2` 1W/2W MCUs) | Linux / Android / Desktop / Cloud OoO MPUs (`W4` RVA23S64 + `H` + `V` + `FP80` + `Dual-Flags` + `UVRF`) | High-throughput dual-core fused `8W` Pod (split `4W+4W` or fused `8W` dispatch) |
| **Fetch & Slicer Width** | `LANES = 1` (optional `2` for compact pairs); **16B unaligned `XIP_SBUF`**, `0` predecode SRAM macros | `LANES = 4` (`II = 1`); `8 KiB` `bndry_predec_v32` (`2x 512x64`) + **2B/cycle cold scan assist** | Dual `4W` Omni v3.2 frontends decoupled via Elastic Queue (`CNT_W = 4`, no `3'(8) == 0` wrap) |
| **Tier-0 Direct LUT** | `1-2` maps x `256 x 16b` (`0.5 - 1.0 KiB`) | `4` maps x `256 x 16b` (`2.0 KiB`, 4-way banked for `II=1`) | Per-slice `4` maps x `256 x 16b` with synchronized `chimera_cfg_*` / `xcmd_*` broadcast |
| **Tier-1 Priority CAM** | `32` entries (`40-bit` key `{map_id, pfx_flags, insn32}`) | `64` entries (`4 x 16` banks + 8b prefilter) | `64` entries per slice |
| **FMT_TBL & REG_MAP** | `16 x 96b` `FMT_TBL`, `2 x 32 x 8b` `REG_MAP` | **100% identical** `16 x 96b` `FMT_TBL`, `2 x 32 x 8b` `REG_MAP` | **100% identical** |
| **Template Store (`TPL_SRAM`)** | `512 x 64b` (`4 KiB`, `1` `512x64` macro; `1..8` uops via `upc[3:0]`) | `2048 x 64b` (`16 KiB`, `4 x 512x64` macros; `1..8` uops) | Per-slice `2048 x 64b` |
| **Slot-0 Errata Hook CAM** | `16` entries (`mosaic_slot0_hook_cam_v32`, M-mode locked) | `32` entries (`mosaic_slot0_hook_cam_v32`, M-mode locked) | Synchronized `32` entries across both slices |
| **Register File Backing** | **Standard `32 x 64b` GPRs (`0.25 KiB`) ONLY** (retires W1.5's `48 KiB` 16-bank LVT+epoch RF!) | `48`-entry Int RAT (`x0..31` + `e0..e7` mirrored in `UVRF f16..f23`) + `64`-entry `UVRF` | Dual OoO PRF/ROB with unified `UVRF` context |
| **Virtual ToS Window** | `K = 4` circular GPR window (`x28..x31`) + `[guest_sp]` DTCM spill/fill (`CSR_CHIM_SP_BOUND`) | `K = 8` circular GPR window (`x24..x31`) + `[guest_sp]` L1D/Tile-L0 spill/fill | `K = 8` per active guest thread |
| **Micro-Op Cache (`UOC`)** | SKU-parameterized **`0 / 4 / 8 / 16 KiB`**, `ASID+pack_id+patch_epoch` tagged, **`0` FF Victim Cache** | Shared **`1024 x 4W` `L1-UOC`** (`UOC_WAY4_HI_XOR_EN = 1` default, `coh_inv_all_i = 0` 64B scrub, **ON with `tos_en=1`**) | Shared `L1-UOC` with `patch_epoch` coherence |
| **Hardware Micro-IC** | `16` entries (2-way set-assoc, compile-time `IC_EN`) | `64` entries (4-way set-assoc) | `64` entries per slice |
| **FP64 Compatibility** | `V32_CAP_MASK_NANO[2] == 0`: load-time auto-rewrite of `is_fp64_req` -> `V32_BAIL_SOFT_FP64` (`FP64_INSNS == 0`) | `V32_CAP_MASK_OMNI[2] == 1`: native hardware IEEE-754 `FP64` + `FP80` FPU | Native hardware `FP64` + `FP80` |
| **OS / RTOS Context State** | **Zero hidden BSRAMs!** Standard GPRs + **4 x 64b CSRs (`32 B`: `0x7C0, 0x7C7, 0x7C8, 0x7C9`)** -> FreeRTOS multi-container switch `< 40` cyc | **Zero Linux kernel patches!** Standard `x1..31` + `f0..31` (`UVRF`) + S/M sandbox CSRs (`0x5D0..0x5D3`) + U/S/M runtime ABI CSRs (`0x805..0x808`) | Zero Linux kernel patches |
| **Preemption / Interrupts** | **`<= 6-8` cycles worst-case** via restartable `upc[3:0]` + 1-cycle backward-branch Safepoint Poll | Exact ROB-head multi-uop atomic commit (`R2-P0-1`) + `upc[3:0]` hook/macro precision | Exact dual-slice ROB commit |
| **55 nm ICS55 Budget / Measured Yosys** | Target `17.5-23.5 kGE` FE; **Measured Yosys `mcu_core_top` SRAM: `71.84 / 85.84 / 99.84 KiB`** (`-61.7 / -47.7 / -33.7 KiB` vs v5.6 `133.58 KiB`, `0` RF BSRAMs); `>= 100 MHz SS` target | Target `~284.7 kGE` FE (`+42.1 kGE` vs v3.1 `242.6 kGE` measured); **Measured Yosys H1: `152` hard SRAM macros (`+0` macros!)**, `fe_top_omni_4w` `1,292,415` comb / `34,846` FF / `28,603 B`; `>= 200 MHz SS` target | Zero extra hard SRAM macros per core |

---

## 3. Architectural Delta: W4 v3.1 & W1.5 v5.6 -> Chimera v3.2

Every architectural blocker (`13 P0`, `9 P1`, `3 P2`) uncovered during the v3.1 and W1.5 v5.6 audits is resolved systematically in v3.2:

| Defect Class | Legacy Baseline Limit (`W1.5 v5.6` / `W4 v3.1`) | Chimera v3.2 Resolution (`rtl/core/chimera/*_v32.sv`) |
| :--- | :--- | :--- |
| **`CN-P0-01` (Stealth `R01 != 0`)** | W1.5 `mcu_chimera_fe.sv` hardcoded ARM Thumb-2 `8'hBF` (`IT`), `greg32_mod_imm`, `J1/J2`, `op4`, and `r13..r15` under `c0_f3 == 6`. | 100% retired. Replaced with pack-driven `PFX_FSM`, Tier-1 CAM (`0xBF` in `thumb2_v32.json`), 5-segment `FMT_TBL` with generic `xnor_sign`, and `REG_MAP` `V32_REG_ARCH_PC = 48`. Enforced by hardened `tools/chimera/isa_oracles.py --check-r01 --scan-root`. |
| **`CN-P0-02` (3-Way Split-Brain)** | Three incompatible frontends and pack compilers; dead `cstack_q` in Nano. | Single parameterized `mosaic_chimera_v32_fe_top` (`PROFILE_NANO` vs `PROFILE_OMNI`) + single `"CP32"` Pack v3.2 compiler (`sw/packs_v32/pack_v32_compiler.py`). |
| **`CN-P0-03` & `CO-P0-06` (Width Drop / Pod Truncation)** | Scalar `emit_ready_i` silently dropped 2nd uop on 1W cores (`W2 p2`); `3'(8)` wrapped to `0` on `W8 Pod`. | `mosaic_chimera_elastic_q_v32` with per-cycle `accept_cnt_i` and `CNT_W = $clog2(MAX_EMIT_W + 1)` decouples decode width from `1W/1.5W/2W/4W/8W` backends. |
| **`CN-P0-04` (Silent Stack Corruption)** | W1.5 `ostack_mem[255]` silently saturated without trapping; v3.1 8-slot Stack-RAT wrapped silently modulo 8. | Eliminated `ostack_mem`. GPR ToS window (`K=4/8`) spills/fills to `[guest_sp]` guarded by 65-bit wrap-safe `v32_sp_spill_oob` / `v32_sp_fill_oob` raising `V32_FAULT_STACK_OVF (24)` / `V32_FAULT_STACK_UDF (25)`. |
| **`CN-P0-05` & `CO-P0-05` (Dynamic Scripts)** | W1.5 ran Wasm byte-substitution ciphers (`QJSN`/`MPYN`); v3.1 required injected synthetic `0xF1` guard bytes. | Real upstream MicroPython `.mpy` v6 & QuickJS `BC` via `CSR_CHIM_TAG_CFG0..3` (`TAG_CHK_UNBOX`, `TAG_ALU_OVF`, `TAG_REBOX`, `GUARD_NONREF`), `16/64`-entry Shape `Micro-IC`, 2-3c `BAILOUT_HELPER` / `CHIMERA.RESUME`, and `SOFT_FP64_BAILOUT`. |
| **`CN-P0-06` & `CN-P1-01` (MCU SRAM & RAM Tax)** | `80.2 KiB` dedicated FE+RF SRAM (`48 KiB` 16-bank RF + `24 KiB` UOC + `8.2 KiB` tables) + `256 KiB` `DDR_MOD_CF_BASE` RAM. | Standard `32 x 64b` GPRs (`0.25 KiB`) + `0/4/8/16 KiB` SKU UOC (`4.5 - 21.0 KiB` total FE SRAM) + `0 B` `cf_tbl` RAM (hardware PC-rel + 16-ent BTC + 2B/cyc nesting scan). |
| **`CN-P0-07` & `CN-P1-06` (RTOS & Hard-RT WCET)** | Unsaveable private BSRAMs blocked multi-task Chimera FreeRTOS; monolithic FSM loops caused `150-500+` cycle ISR stalls. | `32 B` 4-CSR RTOS save block (`0x7C0, 0x7C7, 0x7C8, 0x7C9`) + restartable `upc[3:0]` with final-uop base-register writeback + 1-cycle Safepoint Poll -> **`<= 8` cycles** worst-case core ISR preemption. |
| **`CO-P0-01` (`C1`: Reg-Remap)** | Guest reg `0` clobbered RV64 `x0`; 4-bit `e0..e15` aliased `X16..X31/SP` (`60-64%` of real AArch64 insns). | `2-ctx x 32 x 8b` `REG_MAP` LUT with `zero_sink` guard (fail-closed `V32_FAULT_REGMAP_X0_ALIAS` if non-zero-sink maps to `x0`), `ctx_sel` (`XZR` vs `SP`), and `mem_spill_slot` for Nano. |
| **`CO-P0-02` & `CO-P1-01` (`C2`/`C5`: Decode Envelope)** | `CAM=16`, `FMT=4`, contiguous imm only, raw `byte0` branch matcher. | `8-state PFX_FSM` -> `4-map` Tier-0 LUT (`1,024` entries) + `32/64`-entry `40-bit` Tier-1 CAM + `16 x 96b` 5-segment `FMT_TBL` (`xnor_sign`, `scale_lshift 0..12`, `6` PC-bias modes) + post-PFX key driving `microstate_v32`. |
| **`CO-P0-03` & `CN-P1-03` (`C3`: Length/VarInt)** | Single `256 x 6b` `LenLUT` overloaded prefix & ModRM bytes; no SIB `base==5`, no `0x66` scaling, Wasm-only LSB LEB128. | Per-map `256 x 8b` `LenLUT` + dedicated `32 x 6b` `AUX_LEN_TBL` + `SC_AUX2` (`SIB.base==5`) + `opsize16` imm scaling + dual-endian `VARINT_DEC` (`LSB-LEB128` & `MSB-VARUINT`) + 2B/cyc cold scan. |
| **`CO-P0-04`, `CO-P1-02`, `CO-P2-01` (`C4` & UOC)** | `L1-UOC` disabled when `srat_en==1`; `UOC_WAY4_HI_XOR_EN=0` default (`4.92x` cliff); `coh_inv_all_i=1` full wipe on SMC. | ToS-relative tokens (`6'b111_xxx`) + `v32_uoc_tos_hdr_t` enable `L1-UOC` with `tos_en=1` (`II=1`); `UOC_WAY4_HI_XOR_EN=1` default; `coh_inv_all_i=0` 64B selective SMC scrub; `patch_epoch` coherence. |

---

## 4. Universal `"CP32"` Pack v3.2 Binary & Capability Negotiation

Every guest ISA pack and post-silicon errata bundle compiles via `sw/packs_v32/pack_v32_compiler.py` into a deterministic little-endian `"CP32"` container matching `rtl/core/chimera/mosaic_chimera_v32_pkg.sv`:

- **64-Byte Header (`0x00..0x3F`):**
  - `0x00` (`4 B`): `magic = 0x32335043` (`"CP32"`)
  - `0x04` (`2 B`): `schema_ver = 0x0302` (v3.2)
  - `0x06` (`1 B`): `pack_id` (`0` for Native Slot-0 Errata Patch, `1..254` for guest ISAs; `0xFF` reserved)
  - `0x07` (`1 B`): `isa_class_flags` (`[0]=VAR_LEN, [1]=BIG_ENDIAN, [2]=SRAT_TOS_EN, [3]=DELAY_SLOT, [4]=PRED_SHIFT, [5]=ZTSO_DEFAULT, [6]=ADDR32_WRAP, [7]=LINMEM_REQ`)
  - `0x08` (`4 B`): `req_profile_flags` (bit 0 `64B_GPR`, bit 1 `FP32`, bit 2 `FP64`, bit 3 `FP80`, bit 4 `VEC128`, bit 5 `DUAL_FLAGS`, bit 6 `PTW2_GUEST`, bit 7 `MICRO_IC`, bit 8 `HOOK_PATCH`)
  - `0x0C` (`4 B`): `opt_fallback_flags` (bit 2 = `SOFT_FP64_BAILOUT`)
  - `0x10` (`4 B`): `section_dir_off` (`0x40`, pointing to the 8-entry Section Directory for `TIER0_LUT`, `TIER1_CAM`, `FMT_TBL`, `REG_MAP`, `LEN_AUX_TBL`, `TPL_CODE`, `TAG_IC_CFG`, `HOOK_HELPER`)
  - `0x14` (`4 B`): `payload_byte_len` (total hashed bytes before the optional 64B cryptographic trailer)
  - `0x18` (`16 B`): `build_git_and_abi_tag` (zero-padded ASCII ABI stamp)
  - `0x28` (`16 B`): `sec_key_id` (128-bit M-mode trust-anchor key ID)
  - `0x38` (`4 B`): `reserved_zero` (`0x00000000`)
  - `0x3C` (`4 B`): `crc32c_castagnoli` (reflected Castagnoli CRC-32C, poly `0x82F63B78`, matching hardware `mosaic_chimera_ucode_patch_ctrl_v32`)
- **Optional 64-Byte Cryptographic Trailer (`[EOF - 64 .. EOF - 1]`):** `Ed25519` or `HMAC-SHA256` signature verified by M-mode Secure Boot ROM before invoking `V32_XCMD_ACTIVATE`.

### Cross-Profile Capability Negotiation (`SOFT_FP64_BAILOUT`)
When loading a `"CP32"` pack, `mosaic_chimera_ucode_patch_ctrl_v32` checks:
```text
(req_profile_flags & ~HW_CAP_MASK & ~opt_fallback_flags) == 0
```
On **W4 Omni v3.2** (`V32_CAP_MASK_OMNI`, bit 2 `FP64 == 1`), templates flagged `is_fp64_req == 1` execute directly on the hardware IEEE-754 FP64 FPU. On **W1.5 Nano v3.2** (`V32_CAP_MASK_NANO`, bit 2 `FP64 == 0`), if `opt_fallback_flags[2] == 1`, hardware `v32_rewrite_tpl_soft_fp64()` transparently rewrites those `TPL_SRAM` entries during load into `V32_DYN_BAILOUT_HELPER(V32_BAIL_SOFT_FP64)` **after** hashing the original unmodified template word into the hardware CRC-32C! Thus **one identical signed `.cp32` binary** runs hardware FP64 on W4 Omni and `LP64` soft-FP64 (`FP64_INSNS == 0`) on W1.5 Nano.

---

## 5. End-to-End Guest Execution Dataflows (All 7 Target Scenarios)

### 5.1 Real Upstream MicroPython `.mpy` v6 (`mpy_v6_v32.json`)
- **Encoding & Operands:** `VAR_LEN` + `varint_msb_default = 1` (`MSB-VARUINT` / signed `varint`), `OPCODE_MINUS_BASE` for `MP_BC_LOAD_FAST_MULTI` (`0xB0..0xBF`), `MP_BC_STORE_FAST_MULTI` (`0xC0..0xCF`), and `MP_BC_LOAD_CONST_SMALL_INT_MULTI` (`0x70..0xAF`).
- **Tag Algebra (`TAG_CFG0`):** `V32_TAG_LSB_MASK_EQ` (`mask16 = 0x0001`, `pat16 = 0x0001`, `payload_shift = 1`, `payload_w32 = 0`) for 63-bit `mp_obj_t` small integers `(val << 1) | 1`.
- **Hot Path:** `MP_BC_BINARY_OP_MULTI` (`0xEC` `+`, `0xED` `-`, `0xEE` `*`) executes in **1 cycle** via `V32_DYN_TAG_ALU_OVF`; `MP_BC_LOAD_ATTR` (`0x13`) / `MP_BC_STORE_ATTR` (`0x18`) hits the **Hardware Shape `Micro-IC`** (`shape_ptr_off = 0` for `mp_obj_type_t*`) in **2-3 cycles**.
- **Dynamic Polymorphism & GC:** Any tag mismatch (string/float/object), 63-bit signed overflow (promoting to `mp_obj_int_t` BigInt), `Micro-IC` miss, or `MP_BC_BINARY_OP_TRUE_DIVIDE` (`0xF0`, routing cleanly to `V32_BAIL_SOFT_FP64` since `MP_OBJ_REPR_A` floats are heap-allocated `mp_obj_float_t*`) triggers `V32_DYN_BAILOUT_HELPER` in 2-3 cycles: dirty ToS slots flush to `[guest_sp]`, `a0 = CSR_CHIM_VM_CTX` (`mp_code_state_t*`), `a1 = guest_pc`, `a2 = raw_imm`, `a3 = flushed_guest_sp`, handing full canonical memory frames directly to unmodified `mp_binary_op` / `gc_collect()` before resuming via `V32_DYN_CHIMERA_RESUME`.

```mermaid
sequenceDiagram
    participant FE as Chimera v3.2 FE + Dyn Engine
    participant IC as Hardware Micro-IC (16 Nano / 64 Omni)
    participant MEM as DTCM / L1D [guest_sp..guest_fp]
    participant VM as Native RV64 VM Runtime (MPY / QuickJS / Soft-FP64)

    FE->>IC: MP_BC_LOAD_ATTR(0x13) / OP_get_field(0x46): probe {pc, shape_id, key}
    alt Micro-IC Hit (Monomorphic Hot Loop)
        IC-->>FE: inline slot_idx -> 2-3 cycle property load directly to ToS
    else Micro-IC Miss or Tag/Overflow Deopt
        FE->>MEM: Cycle 1-2: Flush dirty ToS slots [0..tos_depth-1] -> [guest_sp], tos_depth=0
        FE->>VM: Cycle 3: Jump HELPER_BASE + 8*bail_class (a0=VM_CTX, a1=guest_pc, a2=imm, a3=guest_sp)
        VM->>IC: Resolve attr/BigInt/float64/GC; optional CSR_CHIM_IC_FILL
        VM->>FE: CHIMERA.RESUME (a0=next_guest_pc, a1=new_guest_sp) -> L1-UOC Hit!
    end
```

### 5.2 Real Upstream QuickJS `BC` (`quickjs_bc_v32.json`)
- **Encoding & Operands:** Fixed `1B / 2B / 3B / 5B` little-endian lengths in `LenLUT` (`OP_get_loc0..3` `0x3D..0x40`, `OP_put_loc0..3` `0x41..0x44`, `OP_get_loc8` `0x45`, `OP_get_field` `0x46` 5B `atom32`, `OP_push_i8` `0xB5` 2B, `OP_push_i32` `0x01` 5B, `OP_if_true8` `0xEE` 2B). **Zero synthetic injected `0xF1` guard bytes.**
- **Tag Algebra (`TAG_CFG1`):** `V32_TAG_HI16_TAG_EQ` (`pat16 = 0x7FF8`, `payload_w32 = 1`, `mask16 = 0xFFF0`, `refcnt_mask16 = 0xFFF0`) for 64-bit NaN-boxed `JSValue` `int32` vs. IEEE-754 `float64` and negative refcounted heap tags (`0xFFF0..0xFFFF`, catching `JS_TAG_OBJECT = 0xFFF9` and `JS_TAG_STRING` while passing `JS_TAG_INT = 0x7FF8` and finite negative `float64` like `-1.0 = 0xBFF0` in 1 cycle). `TAG_CFG3` (`pat16 = 0x7FF9`) boxes/unboxes `JS_TAG_BOOL`.
- **Exact Semantics:** `OP_add` (`0x9F`) / `OP_sub` (`0xA0`) / `OP_mul` (`0x9B`) run 1-cycle `V32_DYN_TAG_ALU_OVF` with 32-bit signed overflow detection (`INT32_MAX + 1` cleanly bails out to `float64` promotion). `OP_drop` (`0x0E`) and `OP_put_loc*` run 1-cycle `V32_DYN_GUARD_NONREF`, passing primitives with zero overhead while bailing out to `__JS_FreeValue` on heap objects so reference counts stay exact. `OP_div` (`0x9C`) uses hardware `FDIV.D` on W4 Omni and `SOFT_FP64_BAILOUT` on W1.5 Nano.

### 5.3 Standard W3C WebAssembly 2.0 (`wasm2_v32.json`)
- **Encoding & Operands:** `VAR_LEN` + `varint_msb_default = 0` (`LSB-LEB128`), `V32_LEN_VARINT_1` (`i32.const`, `i64.const`, `local.get/set`, `br/br_if`) and `V32_LEN_VARINT_2` (`i32.load` / `i32.store` `align + offset` pairs).
- **ToS-Relative `L1-UOC` Enabled & `0 B` `cf_tbl`:** Every UOC line encodes ToS-relative tokens (`6'b111_xxx`) plus `v32_uoc_tos_hdr_t` (`min_tos_depth`, `max_tos_push_headroom`, `net_tos_delta`), allowing **`L1-UOC` to run enabled alongside `tos_en = 1` at `II = 1`** while eliminating the `256 KiB` software `DDR_MOD_CF_BASE` table. All linear-memory accesses set `dom = 2, is_linmem = 1`, enforcing the 66-bit wrap-safe `I08` bounds check (`v32_linmem_oob`).

### 5.4 Real ARMv7-M Thumb-1 / Thumb-2 (`thumb2_v32.json`)
- **100% Pack-Driven (`R01 == 0` Proof):**
  - `PFX_FSM` routes 16-bit Thumb-1 halfwords to `Map 0` and 32-bit Thumb-2 prefixes (`0xE8..0xFF` upper byte) to `Map 1`.
  - `0xBF` (`IT` vs `NOP` hints) lives strictly as a **Tier-1 CAM entry** in `thumb2_v32.json` — zero `8'hBF` constant in RTL.
  - 32-bit `BL` / `B.W` uses a 5-segment `FMT_TBL` recipe with `xnor_sign = 1` on `J1`/`J2` + `scale_lshift = 1` + `V32_PC_BIAS_PLUS_4` — zero hardcoded `J1/J2` RTL.
  - `REG_MAP[0][0..12] -> x5..x17`, `R13(SP) -> x2`, `R14(LR) -> x1`, and `R15(PC) -> V32_REG_ARCH_PC (48)` — zero hardcoded `5'd15` in RTL.

### 5.5 Real Unmodified AArch64 (`aarch64_v32.json`) & x86-64 (`x86_64_v32.json`)
- **AArch64 (`FIXED32`):** `REG_MAP` maps `X0..X26 -> x5..x31` and `X27..X30, SP, TPIDR_EL0 -> e0..e5` (`host_reg 32..37`, mirrored in `UVRF f16..f21` on Omni; `mem_spill_slot = 1` on Nano), with `ctx=0` mapping reg `31 -> XZR (zero_sink=1, x0)` and `ctx=1` mapping reg `31 -> SP`. `FMT_TBL` decodes split-immediate `ADRP` (`{insn[23:5], insn[30:29]} << 12` + `V32_PC_BIAS_ALIGN_4K_PAGE`) and scaled signed `imm7` `LDP`/`STP` atomically.
- **x86-64 (`VAR_LEN` + `ZTSO_DEFAULT`):** `PFX_FSM` walks up to 4 prefixes (`0x40..0x4F` 4-bit extension prefix, `0x66` operand-size override, `0x67` address-size override, `0x0F -> Map 1`, `0x38 -> Map 2`, `0x3A -> Map 3`). Per-map `LenLUT` + `32 x 6b` `AUX_LEN_TBL` + `SC_AUX2` resolves `ModRM + SIB` (including `SIB.base == 5 && ModRM.mod == 0 -> +4B disp32`) and `0x66` immediate scaling (`4B -> 2B`). `REG_MAP` maps `RAX..R15` onto non-zero GPRs `x10..x23`, `RSP -> x2`, `RBP -> x8`, and `V32_PC_BIAS_PLUS_LEN` computes `RIP + insn_len + disp32` cleanly.

### 5.6 RFC 9669 64-bit eBPF (`ebpf_v32.json` -- XDP / Packet Filtering / Sandboxed MCU Probes)
- **Universal Nano + Omni Compatibility (`R01 == 0`):** Runs unmodified RFC 9669 64-bit eBPF binaries on both **W1.5 `Chimera-Nano v3.2`** (`1W` MCU) and **W4 `Chimera-Omni v3.2`** (`4W II=1` / `W8 Pod`, `32 B/cycle` predecoded fast path, `L1-UOC` warm acceleration) with zero hardcoded eBPF opcodes in RTL. Compiled pack image: `12,720 B` (`CRC32C = 0x462F6205`), utilizing `T0 = 116` entries across Maps 0/1, `CAM = 32/32` Nano slots, `FMT = 7/16`, and `TPL = 279/512` (`FP64_INSNS == 0`).
- **8B & 16B Fixed-Slot Slicing + `DUAL_LE` Immediates + Map-1 `JMP`/`JMP32`:** `LenLUT` configures standard 8-byte eBPF slots (`V32_LEN_FIXED, param=8`) and 16-byte wide `LD_IMM64` (`0x18`, `V32_LEN_FIXED, param=16`, full 64-byte cross-line straddle support across all 64 starting byte offsets `0..63` and misaligned re-entry with sound boundary-repair convergence). `PFX_LUT` routes all 33 `JMP_K`/`JMP32_X`/`JMP32_K` opcodes onto Tier-0 Map 1 (keeping the opcode byte in window, `0 B` side-table RAM) so **all 44 conditional `JMP`/`JMP32` variants plus `JA` (`0x05`) and `JA32` (`0x06`) execute 100% natively in hardware with `0` cold bailouts**. `V32_OP_STREAM_DUAL_LE` extracts dual little-endian slices in one format entry: `LD_IMM64` combines `imm_lo32` (zero-extended via `Zba` `ADD.UW` to prevent bit-31 sign-extension corruption) with `imm_hi32 << 32`, `BPF_ST` pairs `off16` + `imm32`, and `JMP_K`/`JMP32_K` pair `PC + 8 + off*8` with `imm32`.
- **Authentic RFC 9669 Semantics & Hardware Sandboxing:**
  - **Bailout-Safe `REG_MAP`:** Maps `R0..R9 -> x14..x23` (`a4..a7, s2..s7`) and frame pointer `R10 -> x8` (`s0/fp`) — zero `x0` alias, AND strictly off `x10..x13` (`a0..a3`) so hardware `BAILOUT_HELPER` C-ABI marshaling (`a0=vm_ctx, a1=gpc, a2=imm, a3=gsp`) NEVER clobbers eBPF `R0..R3` during `BPF_CALL`/`BPF_EXIT` on full cores! Unmapped `R11..R15` trap fail-closed with `V32_FAULT_REGMAP_X0_ALIAS`. Hardware vs. verifier boundary: `R10` read-only immutability is enforced by the software eBPF verifier (per `R01 == 0`, hardware does not special-case `g_reg == 10`), while every `R10` load, store, and atomic executes through the 66-bit hardware `I08` sandbox.
  - **Full `ALU64` / `ALU32`, Signed `SDIV`/`SMOD`, `MOVSX`, `LDX_MEMSX`, and Fail-Closed `BPF_END`/`BSWAP`:** Every `ALU32` operation appends 1-cycle `Zba` `ADD.UW` for exact 32-to-64-bit zero-extension (`0xFFFF_FFFF + 1 -> 0`, `0x7FFF_FFFF + 1 -> 0x0000_0000_8000_0000`); shifts mask `& 63` (64b) and `& 31` (32b). Tier-1 CAM (`cam_hi_byte4_en = 1`, which folds generic upper-byte non-zero summaries `{(bytes[7:5]!=0), (bytes[3]!=0)}` into `cam_key[37:36]`) cleanly separates unsigned `DIV`/`MOD` (`off16 == 0`) from RFC 9669 signed `SDIV`/`SMOD` (`off16 == 1`: `INT64_MIN / -1 == INT64_MIN`, `INT64_MIN % -1 == 0`, `INT32_MIN / -1 == 0x8000_0000`, `hi32`-garbage safe) while failing closed on any `off16 >= 2`. *Intentional Div/Mod-by-Zero Contract:* All 16 `DIV`/`MOD`/`SDIV`/`SMOD` forms append 1-cycle `Zicond` `CZERO.EQZ` so both `x / 0 == 0` and `x % 0 == 0` execute deterministically with zero trap (note: strict RFC 9669 leaves `dst` unchanged on `% 0`, whereas MosaicRV intentionally zeroes `dst` on both `/ 0` and `% 0` per Linux/deterministic-MCU convention). `MOVSX64` (`0xBF`, `off16 = 0/8/16/32`), `MOVSX32` (`0xBC`, `off16 = 0/8/16`; `off16 = 32` fails closed), and `LDX_MEMSX` (`0x91/0x89/0x81`, `LB/LH/LW`) execute natively via `Zbb` `SEXT.B`/`SEXT.H`/`ADDIW`. `BPF_END` (`0xD4` `TO_LE`, `0xDC` `TO_BE`, `0xD7` `BSWAP`) occupy CAM slots `26..31` enforcing full `off16 == 0 && imm32 in {16, 32, 64}` (`1-2` uops via `ZEXT.H`/`ADD.UW`/`REV8+SRLI`, failing closed on malformed `imm` or `off`).
  - **64-bit Wrap-Safe `BPF_ATOMIC`, `LD_IMM64` Pseudo-Load Guard, and Hard-RT Safepoint:** `LD_IMM64` (`0x18`) enforces `src_reg == 0 && off16 == 0` in CAM so BPF map/BTF pseudo-loads (`src_reg = 1..6`) and mid-slot-2 (`0x00`) targets fail closed to `BAILOUT_HELPER`. `BPF_ATOMIC` (`0xC3`/`0xDB`) matches strictly full 32-bit `imm32 == 0` (`AMOADD.W/D`; all 20 non-ADD subops `XCHG`/`CMPXCHG`/`FETCH_ADD`/`AND`/`OR`/`XOR` and malformed `imm != 0` fail closed) and uses a 5-uop wrap-saturating EA (`ADD + ANDN + SRA 63 + OR + ST is_amo=1, dom=2, is_linmem=1`) so `0xFFFF_FFFF_FFFF_FFF8 + 16` saturates to `0xFFFF_FFFF_FFFF_FFFF` and strictly trips `I08` OOB. Backward jumps (`JA`/`JA32`/`JMP`/`JMP32`) enforce 1-cycle `CSR_CHIM_SAFEPOINT` preemption (`max_lat = 3c` Omni `<= 4c`, `4c` Nano `<= 8c`).
- **Measured Extreme RFC 9669 Verification (`sim/tb/w4_v32/tb_v32_ebpf_extreme.cpp`, `results/signoff/v32/chimera_v32_sim_signoff.json`):**
  - `17` merged Chimera v3.2 suites, **`1,053/1,053 PASS`**, `0 FAIL`, `2,458,519` cycles, `10/10` `H0 == H1 --timing` bit-exact (`ebpf_extreme_omni_4w` `23/23` `328,221c`, `ebpf_extreme_pod_8w` `23/23` `327,711c`, `ebpf_extreme_nano_8k` `22/22` `326,960c`, `ebpf_extreme_nano_0k` `20/20` `312,904c`).
  - **E1 Golden Diff Fuzz (`allow_cold_bail_helper = false`):** `11,220` guest insns (`100%` HW-native, `0` cold bailouts, `0` mismatches, `0` FP64, `100%` `I08`).
  - **E2 Straddle & Guard:** `64/64` byte offsets, `16/16` jumps into `LD_IMM64` straddle (`48..63`), `5/5` 2-pass warm misaligned re-entry, `7/7` pseudo-loads + mid-slot-2 `0x00` fail-closed, and Omni `E2d` unflushed `off=16` / non-adjacent straddle guard PASS.
  - **E3 2,048-Packet 4 KiB-Crossing Multi-Stage XDP Pipeline (`127,392` guest insns, `189,088` uops, `3,552` `AMOADD.D`, `100%` golden match):** Omni 4W / Pod 8W `232,585c` (`0.547` guest IPC, `0.812` uop IPC, `99%` warm L1-UOC hit); Nano 8K `292,608c` (`0.435` guest IPC, `0.646` uop IPC, `99%` warm hit on 1-uop blocks / `70%` all-block); Nano 0K `278,720c` (`0.457` guest IPC, `0.678` uop IPC).
  - **E4 Hot-Reload + Aliasing:** `8/8` rapid same-VA hot-reloads, `4/4` 64B SMC scrubs, `4/4` exact `patch_epoch` (`+1 inv / +2 act`), `100%` warm L1-UOC hit across `16x 1 MiB` & `8x 4 MiB` aliasing.
  - **E5 Adversarial Sandbox + Hard-RT Storm:** `I08` 66b + live UOC dynamic limit shrink, `20/20` non-ADD atomics fail-closed, hostile `CHIMERA.RESUME` rejected, `12/12` hostile loop x quota (`max_lat = 3c` Omni / `4c` Nano), zero-drop/dup resume across `87/83/41` IRQ-storm preemptions (`sum == 2080`), 5-uop wrap-safe `ATOMIC`, `10/10` `R11..R15` trap, and `13/13` malformed upper-byte `off`/`imm` & invalid `BPF_END` fail-closed.
  - **Refreshed Formal & Yosys H1 (`formal/chimera_v32/receipts.json`, `all_gates_pass = true`):** `26/26` SymbiYosys tasks PASS (all mutants KILLED), `9/9` `slang -Werror` + Verilator `-Wall` PASS, `0` latches / `0` `$div/$mod` / `0` extra hard SRAM macros (`fe_top_nano_0kb`: `483,994` gates, `12,477` FF, `6,427 B`; `fe_top_nano_8kb`: `493,276` gates, `12,989` FF, `20,763 B`; `fe_top_omni_4w`: `1,292,415` gates, `34,846` FF, `28,603 B`).

---

## 6. Carry-Forward Red-Team Security & Correctness Invariants

All mandatory security contracts from W4 v3.1 and Wave 26 remain enforced across both Nano v3.2 and Omni v3.2:

1. **`R01 == 0`:** Verified recursively across `rtl/core/chimera/`, `archive/rtl_legacy_chimera/`, W1.5 `mcu_core/`, and `products/**/pnr/**/rtl_*_overrides/` by `python3 tools/chimera/isa_oracles.py --check-r01 [--scan-root <path>]` (`38` `wt_chimera_v32` + `66` `wt_w15_nano_v32` files clean).
2. **`I08` (66-bit Wrap-Safe Linear Memory + Atomics):** `v32_linmem_oob` guards scalar loads/stores, vector ops, and `dom=2` atomics (`LR/SC/AMO/16B AMOCAS.Q`) with full 33-bit static offsets.
3. **`I09` (Stateless UOC):** UOC entries store strictly architectural register IDs, ToS-relative tokens (`6'b111_xxx`), `v32_uoc_tos_hdr_t`, and `patch_epoch` — zero PRF tags, ROB indices, or speculative epochs.
4. **`P0-CORE-01`:** Final-PA PMP/PMA `X=1` checked on cold fetch and cross-page UOC advance; `PBMT=IO` execution rejected.
5. **`P0-CHIM-01`:** Atomic M-mode `patch_lock_q` blocks concurrent `cfg_we && xcmd_activate` TOCTOU, hardware Castagnoli `CRC-32C` gates `pack_ready_o`, and `written` bitmaps fail closed on unpopulated entries.
6. **`R2-AUDIT-P0-1`:** Bridge provenance marking (`from_bridge_mem` / hook header) prevents `fus_defuse_redir_c` livelock and guarantees exact `minstret += 1` across multi-uop hooked/translated instructions.

---

## 7. Related Documentation

- **[docs/PROGRAMMABLE_MICROCODE_AND_ERRATA_PATCHING.md](PROGRAMMABLE_MICROCODE_AND_ERRATA_PATCHING.md)** -- Deep dive into the Post-Silicon Errata & ISA-Extension Microcode Patching System (`mosaic_slot0_hook_cam_v32`, `mosaic_chimera_ucode_patch_ctrl_v32`, `rv64_errata_patch_v32.json`).
- **[docs/ARCHITECTURE_W15_V57.md](ARCHITECTURE_W15_V57.md)** -- Upgraded W1.5 Lake Wingra v5.7 (`Chimera-Nano v3.2`) full-core verification (`267/267 PASS`, `66/66` SBY formal), `0` RF BSRAMs, and real Yosys SRAM reduction receipts (`-47.74 KiB` at default `UOC_KB=8`).
- **[docs/ARCHITECTURE_W4_V31.md](ARCHITECTURE_W4_V31.md)** -- Frozen W4 Chimera-Omni v3.1 baseline architecture & 152-macro census.
- **[docs/ARCHITECTURE_W15_V56.md](ARCHITECTURE_W15_V56.md)** -- Frozen W1.5 Lake Wingra v5.6 baseline architecture & silicon summary.
- **[docs/DIRECTORY_AND_BRANCH_GUIDE.md](DIRECTORY_AND_BRANCH_GUIDE.md)** -- Directory hierarchy, v3.2 filelists, and Git branch governance.
