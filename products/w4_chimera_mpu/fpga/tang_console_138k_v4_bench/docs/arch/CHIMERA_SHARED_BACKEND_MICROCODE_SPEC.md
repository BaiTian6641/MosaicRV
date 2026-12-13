# Chimera-Nano Shared-Backend & High-Issue Microcoded Frontend Specification (v4.6)

**Document ID:** `MOSAIC-W1-CHIMERA-002`
**Applies To:** Canonical `rtl/core/mosaic_chimera_nano_mcu_fe.sv` (`R01 == 0`) & Tang Console 138K v4.6 / `W1.5-Chimera-MCU` High-Issue Shared-Backend Architecture
**Companion Specs:** [W1_MCU_FRAMEWORK_SPEC.md](./W1_MCU_FRAMEWORK_SPEC.md) · [MEMORY_XIP_CACHE_SPEC.md](./MEMORY_XIP_CACHE_SPEC.md)
**Key Diagrams:** [02_w1_mcu_core_shared_backend_pipeline.svg](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg) · [03_chimera_nano_microcode_frontend_flow.svg](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)

---

## 1. Architectural Contract: Pure `R01 == 0` Microcoded Frontend + Unified RV64 Backend

### 1.1 The Canonical MosaicRV Thesis

The defining principle of the MosaicRV **Chimera** architecture—from the 4-wide OoO `W4-Chimera-MPU` (`mosaic_chimera_v25_fe` + `mosaic_chimera_uop_bridge`) down to the ultra-lean `19.09 kGE` 55 nm `W1-Chimera-MCU` (`mosaic_chimera_nano_mcu_fe`)—is **strict frontend/backend separation** with **ZERO OoO bloat** in W1/W1.5:

1. **Zero Standalone Guest Execution Units:** `Chimera-Nano` is **never** a second CPU core bolted beside RISC-V. It contains **ZERO** guest arithmetic ALUs, **ZERO** guest barrel shifters, **ZERO** guest bit-manipulation trees (`CLZ`/`CTZ`/`POPCNT`/`ROL`/`ROR`), **ZERO** separate flag-generating ALUs, **ZERO** separate AGUs, **ZERO** separate multiplier/dividers, **ZERO** separate vector units, and **ZERO** duplicate integer register-file BSRAMs.
2. **100% Convergence onto ONE Unified RV64IMACBFV Backend:** Every guest bytecode (W3C WebAssembly, ARMv7-M Thumb-2, or any future R16-signed ISA pack) is translated strictly in the **frontend** into standard 32-bit native **RV64IMACBFV** instructions (plus minimal architectural sideband hints) and dispatched at **up to 2 native µops/cycle (peak 3 guest ops/cycle)** down the **single shared execution backend**:
   - **Single Banked `u_id_rf` (`512 × 64b`, `16× SDPX9B` 4R2W):** Full 16-bank Pipe-1 write unlocked across all `512` entries at **`+0` extra BSRAMs**! Paired with independent `32×64b` 6R3W NaN-boxed `u_fpr_rf` (`12× SDPB` BSRAMs = `28` total RF BSRAMs).
   - **Single Shared `u_ex_stage`:** `2×` unmodified canonical `mosaic_alu` (Pipe-0 + Pipe-1, full RV64B `Zba/Zbb/Zbs` + `Zicond` + `ENABLE_FLAG_TAPS = 1` + **v4.6 1-µop immediate-shift carry-out** inside `eval_fast_nzcv32`) + canonical `mosaic_branch_cmp` + in-pipeline 2-cyc `16-DSP` `mcu_muldiv_dsp` + one AGU with inline `linmem_base` folding (enabling **1-µop `i32.load` and `LDR`**!).
   - **Single Shared `u_lsu_1p5`:** Core-internal Hybrid `2+2 KiB` canonical `mosaic_tile_l0` (`32` BSRAMs, `1.25 cyc/op` L0 + `0`-miss Hard-RT DTCM @ `0x4003_F000`) + 4-entry Coalescing Posted STB with `0`-stall byte-exact store-to-load forwarding + aligned/split/AMO/VMEM + inline `I08` 66-bit wrap-safe bounds guard.
   - **Single Shared `u_vpu_128` (Disaggregated Dual-Lane VPU/FPU):** `8` DSPs (`4` Int + `2×2` FP lanes via `2× mcu_fp_lane` + shared non-blocking SRT-4 `mcu_fp_divsqrt`) + `4× SDPX9B` VRF serving native `RV64F+Zfh+Zfbfmin` (`2× FP32 FMA/cyc`, `3.52×` dual gain, `32.5×` FIR speedup), native RVV 1.0, guest `v128`, AND guest W3C Wasm `f32.*` (`R01 == 0`, **`5,017` cyc warm**, `-27.8%` faster than v4.5, bit-exact `0x40EB78B4`)!
3. **Strict `R01 == 0` ISA-Agnosticism:** Not a single guest ISA identifier (`wasm`, `thumb`, `arm`, `x86`) or hardcoded guest opcode byte exists anywhere in RTL. All guest semantics reside solely inside **R16 Castagnoli CRC-32C verified software-loaded Pack tables** (`2× 256×64` LUT+TPL SRAMs + pack-loaded sub-tables).
4. **Literal 0-Cycle Native Bypass & Clock Gating (`mode_key_i == 8'd0`):** When running native RISC-V (`mode_key_i == 8'd0`), `native_bypass_o == 1'b1`, `warm_clk_en_o == 1'b0`, and `sram_sleep_en_o == 1'b1`—incurring **0 cycles** of latency and **0%** native IPC loss. On 55 nm `ICsprout55` ASIC (`SYNTH_ICSPROUT55`), `u_icg_warm_root` maps to a hard `CKGTX2_9TSVT` cell (on GW5A FPGA wrapper, `.ICG_EN(0)` is set to avoid fabric clock-tree skew).

### 1.2 Why Eliminating the Standalone Guest-Pipe Anti-Pattern Matters

| Metric / Dimension | Off-Spec Monolithic `mcu_chimera_guest_pipe` (Retired) | Canonical Shared-Backend + High-Issue v4.6 Frontend |
| :--- | :--- | :--- |
| **Execution Units** | Duplicated `u_gpipe_alu`, `comb_c0_cmp`, `comb_c0_bit`, `comb_greg_alu`, `comb_greg_ext`, `comb_greg_mem_addr` (~40× 64b adders/shifters) | **0 execution units in frontend** — 100% shared `2× mosaic_alu`, `u_muldiv`, `u_lsu_1p5`, `u_vpu_128` |
| **Guest Register Storage** | Separate `wloc_a_mem`/`wloc_b_mem` (`+4` extra BSRAMs) + soft-FF guest GPR bank | **Banked `u_id_rf` (`512×64b`, `16× SDPX9B` 4R2W, Full 16-Bank P1 = `+0` extra BSRAMs!)** |
| **GW5AST-138 Footprint** | `24,266 LUTs + 4,169 FFs + 2,562 ALUs` (73-min routing stall) | **Locked Gowin v4.6 (`u_chimera_fe` Syn XML): `17,231` LUTs + `2,412` ALUs + `4,506` FFs + `22` BSRAM** (**`-29.0%` LUTs vs legacy**, `5/5` clocks `0.000 ns` TNS @ `10.000 MHz`!) |
| **Live Silicon Guest Throughput** | 1-wide scalar guest pipe | **CoreMark Wasm `1.056 CM/MHz` (`+24.4%` vs v4.5, `13.08×` vs `wasm3`) · Thumb-2 `1.416 CM/MHz` (`+19.9%` vs v4.5, `17.54×` vs `wasm3`) · `thumb.gba` `7,560` IPS (`+33.8%` vs v4.5!)** |
| **55 nm ASIC Nano Area (`UOC=0`)** | Incompatible with `<= 95 kGE` MCU envelope | **`19.09 kGE` stdcell** (`1,380` FFs, `2× 256×64` hard SRAMs, `0.0625 mm²`) |
| **Verification Surface** | Separate shadow semantics per guest ISA | **Single unified RV64IMACBFV backend** — every guest op inherits formal backend correctness |

---

## 2. Canonical `mosaic_chimera_nano_mcu_fe` & R16 Pack Lifecycle

Both the `W1-Chimera-MCU` ASIC and Tang Console 138K v4.6 instantiate **100% unmodified** `rtl/core/mosaic_chimera_nano_mcu_fe.sv` (`EMIT_W=1, UOC_ENTRIES=0, CSTACK_DEPTH=16`).

### 2.1 R16 Transactional Pack Lifecycle State Machine

```text
                       XCMD_STAGE / BEGIN_LOAD (clears CRC=0xFFFF_FFFF, wr_cnt=0, flushes UOC & C-Stack)
      +--------------------------------------------------------------------------------------------+
      |                                                                                            v
+------------+   XCMD_STAGE / BEGIN_LOAD    +-------------+   XCMD_VALIDATE (Magic=="CHM3" &  +----------------+
| PACK_EMPTY | ---------------------------> | PACK_STAGED |   caps OK & wr_cnt==exp &         | PACK_VALIDATED |
|   (3'd0)   | <--- FAIL-CLOSED ON TAMPER,  |   (3'd1)    |   ~crc32c_q == exp_crc)           |     (3'd2)     |
+------------+      BAD MAGIC, CAPS ERR,    +-------------+ --------------------------------> +----------------+
      ^             OR INTERRUPTED ACTIVATE        ^                                                   |
      |                                            | XCMD_STAGE / BEGIN_LOAD                           | XCMD_ACTIVATE
      | XCMD_INVALIDATE                            | (hot-swap drops old active pack)                  | (if macro_inflight ||
      | (!cfg_lock[1])                             |                                                   |  fsm != IDLE -> QUIESCING)
      |                                     +-------------+   drain complete                   +----------------+
      +------------------------------------ | PACK_ACTIVE | <--------------------------------- | PACK_QUIESCING |
                                            |   (3'd3)    |   (epoch++, UOC flush, cstack=0)   |     (3'd4)     |
                                            +-------------+                                    +----------------+
```

#### Canonical R16 Integrity & Fault Codes

- **Streaming Castagnoli CRC-32C (`0x82F63B78`):** Every accepted `CFG_LUT` (`op=0`) or `CFG_TPL` (`op=1`) write feeds **10 exact bytes** into the hardware pure-XOR CRC-32C accumulator: `{6'd0, cfg_op_i[1:0]}`, `cfg_idx_i[7:0]`, and `cfg_data_i[7:0]` through `cfg_data_i[63:56]` (little-endian), while incrementing `cfg_wr_cnt_q`.
- **Manifest Verification (`CFG_MANIFEST_LO` `op=2`, `CFG_MANIFEST_HI` `op=3`):**
  - `MANIFEST_LO[31:0]` must equal `MANIFEST_MAGIC = 32'h4348_4D33` (`"CHM3"`); `MANIFEST_LO[63:32]` is `manif_req_caps_q` checked against `hw_caps_i`.
  - `MANIFEST_HI[31:0]` is `manif_exp_crc_q` checked against `~crc32c_q`; `MANIFEST_HI[47:32]` is `manif_exp_wrcnt_q` checked against `cfg_wr_cnt_q`.
- **Fail-Closed Guarantee:** Any single-bit tamper in LUT/TPL data, missing manifest write, truncated write count, capability mismatch, or premature `XCMD_ACTIVATE` from `PACK_STAGED` immediately transitions `pack_state_q <= PACK_EMPTY` and latches the deterministic fault code:

| Code | Constant | Trigger Condition | State Transition |
| :---: | :--- | :--- | :--- |
| `0` | `FAULT_NONE` | Clean command completion | Per command |
| `13` | `FAULT_CTRL_BAD_HASH` | Missing manifest half or `manif_magic != "CHM3"` on `XCMD_VALIDATE` | Fail-closed → `PACK_EMPTY` |
| `14` | `FAULT_CTRL_CAPS_MISMATCH` | `(req_caps & ~hw_caps_i) != 0` on `PREVALIDATE` or `VALIDATE` | Fail-closed → `PACK_EMPTY` (on Validate) |
| `16` | `FAULT_CTRL_BAD_STATE` | Illegal state transition OR single-bank `SWITCH_BANK` (`arg[1:0]=2`) | Unchanged (clean reject) |
| `17` | `FAULT_CTRL_INTEGRITY` | `(~crc32c_q != exp_crc)` or `(cfg_wr_cnt != exp_wrcnt)` or interrupted activate | Fail-closed → `PACK_EMPTY` |
| `18` | `FAULT_CTRL_LOCKED` | `cfg_lock_i[0]` blocks `STAGE`/`BEGIN_LOAD`/cfg writes; `cfg_lock_i[1]` blocks `INVALIDATE` | Unchanged (clean reject) |
| `20` | `FAULT_LINMEM_OOB` | `I08` 66-bit bounds guard violation (`eff_off + static_off + sz > limit` or `sz == 0`) | Precise M-mode trap (`mcause=20`) |
| `21` | `FAULT_UNKNOWN_OP` | `lut_rdata_w[0] == 0` (unallocated guest opcode) | Precise M-mode trap (`mcause=21`) |
| `22` | `FAULT_PACK_INACTIVE` | Guest fetch attempted while `pack_state_q != PACK_ACTIVE` | Precise M-mode trap (`mcause=22`) |
| `24` | `FAULT_CSTACK_OVF` | `CS_PUSH_BLOCK`/`CS_PUSH_LOOP` when `cstack_sp_q >= 16` | Precise M-mode trap (`mcause=24`) |
| `25` | `FAULT_CSTACK_UDF` | `CS_POP_END` at depth `0`, or `CS_BR[_IF]_DEPTH` with `br_depth >= cstack_sp_q` | Precise M-mode trap (`mcause=25`) |

### 2.2 `2× 256×64` 1RW Pack SRAM Format & `16×48b` Hardware C-Stack

In ASIC builds, the two pack tables bind directly to `2× ics55_ecos_sram_256x64_m4_ww` (55 nm) or `2× RM_IHPSG13_1P_256x64_c2_bm_bist` (130 nm); on GW5AST-138B FPGA they infer clean unreset 1RW `SPX9` BSRAMs (`4` blocks total).

#### `lut_sram` (`256 × 64b`, indexed by primary guest opcode byte `guest_bytes[7:0]`)

| Bit Slice | Width | Field | Semantics |
| :---: | :---: | :--- | :--- |
| `[0]` | `1` | `valid` | `1` = legal guest opcode; `0` → immediate `FAULT_UNKNOWN_OP` (`mcause=21`) |
| `[3:1]` | `3` | `cs_op` | Hardware C-Stack op: `0=CS_NONE`, `1=PUSH_BLOCK`, `2=PUSH_LOOP`, `3=POP_END`, `4=BR_DEPTH`, `5=BR_IF_DEPTH` |
| `[7:4]` | `4` | `guest_len` | Encoded guest instruction byte length (`0` maps to `1` byte; `1..15` bytes) |
| `[9:8]` | `2` | `uop_cnt` | Number of templates to emit (`0` = pure C-Stack/NOP; `1` = single template; `2` = dual template / sequencer macro) |
| `[17:10]` | `8` | `tpl_base` | Base index into `tpl_sram` (`0..255`) |
| `[18]` | `1` | `is_vec128` | Flags emitted µop as packed-128 (`v128`) vector operation for `u_vpu_128` |
| `[19]` | `1` | `is_mem` | Flags emitted µop as guest linear-memory access requiring inline `I08` 66-bit bounds check |
| `[23:20]` | `4` | `mem_sz` | Guest memory access width in bytes (`1`, `2`, `4`, `8`, or `16` for `v128.load`/`store`) |
| `[63:24]` | `40` | `cs_imm` | Structured control-flow relative continuation offset (if non-zero) |

#### `tpl_sram` (`256 × 64b`, indexed by `tpl_base` / `tpl_base + 1`)

| Bit Slice | Width | Field | Semantics |
| :---: | :---: | :--- | :--- |
| `[31:0]` | `32` | `insn_tpl` | Base 32-bit native RV64IMACBFV instruction template (or microcode sequencer macro descriptor) |
| `[35:32]` | `4` | `pmode` | Combinational immediate splice mode (`0=NONE`, `1=I12_S8`, `2=I12_U8`, `3=I12`, `4=S12`, `5=U20`, `6=B13`, `7=J21`) |
| `[38:36]` | `3` | `boff` | Byte offset (`0..4`) into `guest_bytes[52:0]` from which the guest immediate is extracted |
| `[63:39]` | `25` | `aux_meta` | Microcode sequencer flags (`wr_nzcv`, stack delta, varint/spill class, bank op) |

#### `16 × 48b` Hardware C-Stack (`768` FFs)

Each entry holds `{kind[47:46] (0=BLOCK, 1=LOOP, 2=IF, 3=CALL), meta[45:40], target_pc[39:0]}`. Structured `block`, `loop`, `end`, `br`, and `br_if` resolve directly inside `mosaic_chimera_nano_mcu_fe` with `emit_count_o == 0`, updating `guest_pc` directly with **0 backend µops** and strict hardware overflow/underflow bounds checking (`FAULT_CSTACK_OVF=24`, `FAULT_CSTACK_UDF=25`).

---

## 3. High-Issue v4.6 Microcoded Frontend (`mcu_chimera_fe` + `mcu_chimera_ucode_seq` + `mcu_bsram_uoc`)

To push strictly in-order guest execution to high µop-issue rates while keeping **`R01 == 0`**, **`0` OoO**, and clean GW5AST-138B P&R (`17,231` LUT / `2,412` ALU / `4,506` FF / `22` Syn BSRAM), v4.6 implements **five strictly in-order microarchitecture upgrades**:

### 3.1 Bijective 2-Way Paired `Chimera-DµC` (`mcu_bsram_uoc.sv`)

- **Parameterized Bijective Geometry:** Supports both **`ENTRIES=2048`** (`1024 sets × 2 ways`, `IDX_W=10`, `TAG_W=22`, `GEN_W=11`, `20` BSRAMs — default in `mcu_core_top` & 55 nm ASIC) and **`ENTRIES=1024`** (`512 sets × 2 ways`, `IDX_W=9`, `TAG_W=23`, `GEN_W=10`, **`10` BSRAMs** — configured on the GW5A FPGA top wrapper `tang_console_138k_v4_gowin_top.sv` for smooth P&R routing closure!).
  - **Bijective Folded Index Hash (`R01 == 0`):** `idx = {pc[IDX_W] ^ pc[0], pc[IDX_W-1:1]}` maps BOTH 1-byte-aligned (Wasm) and 2-byte-aligned (Thumb-2) streams uniformly across all sets.
  - **Full `TAG_W`-Bit Tag (`{pc[31:IDX_W+1], pc[0]}`):** Guarantees `{idx, tag}` is 100% bijective over all 32-bit byte addresses with **zero** aliasing (`TAG_W + GEN_W = 33` bits in both `1024` and `2048` configurations!).
  - **1-Cycle Epoch Invalidation:** Pack reload (`XCMD_STAGE`/`ACTIVATE`/`INVALIDATE`), `decode_epoch` increment, or `FENCE.I` increments the `10b`/`11b` `gen_q` counter in **1 cycle**; on wrap or reset, a deterministic dual-way scrubber zeroes tags across both ways.
  - **Cached `br`/`else` Targets:** Resolved unconditional `br`/`else` target PCs are cached directly in UOC `aux`, eliminating the 2-cycle `FE_STREAM_BR` bubble on steady-state loops!

### 3.2 Five v4.6 Strictly In-Order High-Issue Upgrades

1. **4-Entry In-Order Sliding Descriptor FIFO (`gbuf_q[0..3]`, `0` Extra BSRAMs):**
   - Decouples 2-wide `u_bsram_uoc` reads from `comb_pair_dec`, exposing a sliding `[Op0, Op1, Op2]` window every cycle.
   - **Peak 3 Guest Ops / 2 µops per Cycle:** When `(Op0, Op1)` folds into 1 Pipe-0 µop (`W1` Push+Consumer, `F1`, or `F2`), `Op2` simultaneously issues on **Pipe-1** (if Pipe-1 eligible and hazard-free)!
   - **Zero Discard/Re-Fetch:** If `(Op0, Op1)` cannot pair (e.g. RAW hazard), `Op0` issues alone while `Op1` shifts immediately to `gbuf_q[0]` to pair with `Op2` on the next cycle.
   - **0-Cycle Marker Elision:** 0-µop markers (`block`/`loop`/`end`/`drop`) are stripped at FIFO enqueue (even in Slot 0!) with exact `chim_guest_cnt` retirement accounting.
2. **Zero-BSRAM Full-16-Bank Pipe-1 Unlock (`mcu_id_rf_stage.sv`):**
   - Expands Pipe-1 write arrays `p{0,1}_w1_r{1,2}_mem` from `[0:63]` to **`[0:511]`** (the GW5A `SDPX9B` primitives are ALREADY 512-deep → **`+0` extra BSRAMs**!), removing the 64-entry cap.
   - Unlocks **2-wide `FE_STREAM_CALL_SETUP`** (popping 2 params or zeroing 2 locals per cycle on `P0+P1`!) AND allows Pipe-1 to write Wasm locals across Banks `3..15` (`local.set`/`local.tee`/`W1` consumers).
3. **0-Cycle Guest Load-Use EX Bypass & Arbitrary `W1g` Const:**
   - Relaxes `id_guest_alu_byp_ok_c` so `mem_ld_fin_i` EX bypass covers guest flag-writing ALU (`wr_nzcv != 0`) and compare (`cmp_to_rd == 1`) µops (when `!g_br_chk && !is_linmem && !is_muldiv && !is_branch`), eliminating load-use bubbles on Thumb-1 `LDR → ADDS/SUBS/CMP` and Wasm `i32.load → i32.eq/lt`.
   - Allows `W1g` (`const + store`) to fold arbitrary 12b/32b immediate constants (not just `0`) into `i32.store`.
4. **Thumb-2 Hardware 8-RAS + Single-µop Flag Shifts + Streamed 2-µop Reg-Shifts:**
   - Wires Thumb-2 `BL` (push `next_pc`) and `BX lr` / `POP {pc}` (pop predicted target) into `u_bpu`'s existing 8-entry Shadow RAS with EX verification → drops function returns from `4–5c` (`FE_STREAM_CAP`) to **`1c`**!
   - Computes Thumb-2 immediate shift carry-out directly inside `u_ex_stage` `eval_fast_nzcv32` instead of burning Pipe-1 on a dummy `SRLIW x0`, unlocking `T2`/`T2-Swap`/`F2` on all Thumb-1 shifts.
   - Replaces 5–6 cyc `FE_CAP_SH` variable register shifts with 2-µop streamed `SLLW/SRLW/SRAW + CZERO`.
5. **2-Deep Guest Speculative Branch Checkpoint + Non-Draining Cold UOC Fill:**
   - Expands guest speculative branch checkpoints to **2-deep** (`2` compact `{tos_ptr, rat_cnt, gcsp}` snapshots) so back-to-back guest branches never stall.
   - On normal cold UOC misses (not traps/OOB/side-effects), stalls new µop issue while `u_chimera_nano` fills `u_bsram_uoc` **without** executing a full 3–4 cycle `FE_PIPE_DRAIN`!

- **Frontend-Owned BSRAM State (`22` Syn BSRAMs on GW5A FPGA):** `2× 256×64` LUT+TPL SRAMs (`4` BSRAMs inside unmodified `mosaic_chimera_nano_mcu_fe`), 2-way `1024`-entry paired `Chimera-DµC` (`10` BSRAMs on FPGA; `20` for `2048`-entry ASIC default), plus `ostack_mem` (`256×64b` spill RAM), `gcstk_mem`, `ftbl_mem`, `itbl_mem`, `vsubop_mem` (`8` BSRAMs), `14`-entry `ret_stk_q`, and `4`-bit `nzcv_q`.

---

## 4. Zero-Cost Banked Register File & Multi-ISA Register Mapping

### 4.1 Banked `u_id_rf` (`512 × 64b` = `16× SDPX9B` 4R2W, Full 16-Bank P1 Unlock at `+0` Extra BSRAMs!)

On GW5AST-138B, a 4R2W dual-issue integer register file instantiates **`16× SDPX9B` BSRAM blocks** (with `12× SDPB` for the independent `32×64b` 6R3W NaN-boxed `u_fpr_rf` = **`28` total RF BSRAMs**). Because each `SDPX9B` natively holds **`512` physical rows**, indexing with the 9-bit address **`{rf_bank_i[3:0], reg_idx[4:0]}`** unlocks **16 full `32×64b` register banks (`512 × 64b = 4 KiB`)** across **BOTH Pipe-0 AND Pipe-1 writes** at **`+0` extra BSRAMs**!

| `rf_bank_i[3:0]` | Active Domain | Register Allocation (`x0..x31`) | Isolation & Preemption Guarantee |
| :---: | :--- | :--- | :--- |
| **Bank `0`** | **Host M-Mode / FreeRTOS** (`guest_active == 0`) | Standard RISC-V ABI `x0` (hardwired `0`), `ra(x1)`, `sp(x2)`, `gp..t6(x3..x31)` | **100% unreachable by any guest µop**; asynchronous IRQ switches to Bank `0` in **0 cycles** without spilling host regs! |
| **Bank `1`** | **Guest Working / Globals & 8-Slot Stack-RAT** (`guest_active == 1`) | `x0`=`0`, Wasm Globals (`x1..x8`), **`x16..x23` = 8-Slot Hardware Stack-RAT (`TOS0..TOS7`)** (backed by `256×64b` BSRAM spill RAM `ostack_mem` when `TOS>8`), `x28`=`T0/osp`, `x29`=`T1/linmem_base`, `x30..x31`=microcode scratch temps. | Shared across active guest execution with full 4R2W Pipe-0/Pipe-1 forwarding & 0-cyc Load-Use EX bypass (`+0` extra BSRAMs!). |
| **Banks `2..15`** | **14 Guest Call-Frame Windows** (`call_depth` `0..13`) | All 32 slots `[0..31]` are **fully writable by BOTH Pipe-0 and Pipe-1**!<br>• **Wasm Pack:** Per-call-frame locals (`L0..L31`) with **2-wide `FE_STREAM_CALL_SETUP`** (`2` params/zeros per cycle) for zero-spill hardware calls up to depth 14 (`14`-entry `ret_stk_q`).<br>• **ARM Thumb-2 Pack:** **Bank `2` `[0..15]` = direct 1:1 mapping of ARM `r0..r15`** (`[0..12]`=`r0..r12`, `[13]`=`SP`, `[14]`=`LR` wired to `8`-entry HW RAS, `[15]`=`PC`), sharing `mosaic_alu` `ENABLE_FLAG_TAPS` (`nzcv_q`)! | Hardware call-frame bank switching eliminates memory stack spills for 14 nested call frames; independent cross-bank ports allow zero-stall ops between Bank `1` and active frame Bank `2..15`! |

### 4.2 Shared `mosaic_alu` `ENABLE_FLAG_TAPS` (`NZCV`) & 1-µop Shift Carry

`u_ex_stage` leverages the canonical `mosaic_alu` (`ENABLE_FLAG_TAPS = 1`) single shared 64-bit carry-in adder & bitwise plane. Whenever a translated Thumb-2 flag-setting µop carries `wr_nzcv != 0` (with 32-bit width), `u_ex_stage` produces exact 1-cycle flags `{N, Z, C, V}` directly in EX—including **v4.6's 1-µop immediate-shift carry-out (`wr_nzcv = 5`)** computed directly inside `eval_fast_nzcv32` without burning Pipe-1 on a dummy `SRLIW x0`, unlocking `T2`/`T2-Swap`/`F2` pairing across Thumb-1 shifts!

---

## 5. Concrete End-to-End Instruction Translation Walk-Throughs

Every example below traces the **exact v4.6 datapath** from Guest Bytecode → High-Issue Chimera-Nano Frontend → Native RV64IMACBFV µop(s) → Unified Shared Backend:

### 5.1 WebAssembly (`wasm_core_v1` Pack, `R01 == 0`)

| # | Guest Wasm Instruction | Frontend Decode / Microcode Action (`u_chimera_fe`) | Emitted Native RV64IMACBFV µop(s) | Shared Backend Execution |
| :---: | :--- | :--- | :--- | :--- |
| **1** | **`i32.add`** (`0x6A`) | Warm `u_bsram_uoc` 1-cyc hit → `gbuf_q[0..3]`. 8-Slot Stack-RAT aliases `TOS1=x17`, `TOS0=x16` in Bank `1`, pops depth by 1 (`dest=x17`). Can pair with `Op2` on Pipe-1! | `ADDW x17, x17, x16` *(1 µop, Bank `1`)* | Single shared `u_ex_stage` (`mosaic_alu` 32b signed add) reading/writing Bank `1` of `u_id_rf`! |
| **2** | **`i32.clz`** (`0x67`) | `lut_sram[0x67] → tpl_sram` maps directly to RV64B `Zbb` leading-zero count on `TOS0=x16` in Bank `1`. | `CLZW x16, x16` *(1 µop, Bank `1`)* | Single shared `mosaic_alu` `O(log 64)` binary LZC tree — **zero duplicate bit-count hardware!** |
| **3** | **`i32.load offset=off`** (`0x28`) | `u_ucode_seq` decodes LEB128 `static_off` and asserts `is_linmem=1, sz=4`. Inline `I08` evaluates `{2'b0, eff_off}+{34'b0, off}+{62'b0, 4} <= {2'b0, limit}` and computes `linmem_base + eff_off + off` **directly in EX**! | **`LWU x16, off(x16)`** *(**1 µop!** Inline `I08=1`)* | On `I08` PASS: shared `u_lsu_1p5` → Core-Internal Hybrid `2+2 KiB` `mosaic_tile_l0` (**`1.25c` hit, 0-cyc Load-Use EX bypass!**) → Bank `1` `x16`. On `I08` OOB/Wrap: **0 bus cycles**, immediate `mcause=20` trap! |
| **4** | **`v128.add` / `f32.add`** (`0xFD 0xAE` / `0x92`) | `0xFD` prefix dispatches via `vsubop_mem`; scalar Wasm `f32.*` dispatches directly into Disaggregated Dual-Lane FP Lane 0 / DivSqrt (`R01 == 0`). | `VADD.VV` / `FADD.S` *(1 native VPU/FPU µop)* | Shared `8`-DSP `u_vpu_128` (`2× mcu_fp_lane` + SRT-4 DivSqrt, `5,017` cyc warm Wasm `f32`, `0x40EB78B4`)! |
| **5** | **`call idx` / `return`** (`0x10` / `0x0F`) | `u_ucode_seq` reads `ftbl_mem`, pushes `{caller_pc, caller_bank, caller_osp}` to `14`-entry `ret_stk_q`, advances active frame across **Banks `2..15`**, and runs **2-wide `FE_STREAM_CALL_SETUP` (`P0+P1`, 2 params/zeros per cycle)**! | 2-wide microcoded bank switch + dual `ADDI` arg moves *(0 memory spill for 14 nested frames!)* | Full 16-Bank Pipe-1 unlocked `u_id_rf` (`16× SDPX9B`, `+0` extra BSRAMs); `0` host Bank-0 impact! |

### 5.2 ARMv7-M Thumb-2 (`thumb2_nano_v1` Pack, `R01 == 0`, Runtime Hot-Swapped!)

| # | Guest Thumb-2 Instruction | Frontend Decode / Microcode Action (`u_chimera_fe`) | Emitted Native RV64IMACBFV µop(s) | Shared Backend Execution |
| :---: | :--- | :--- | :--- | :--- |
| **6** | **`ADDS r0, r1, r2`** (`0x1888`) | Maps `r0..r15` 1:1 onto writable **Bank `2` `[0..15]`** (`rd=0`, `rn=1`, `rm=2`), sets `wr_nzcv=7` (1-cyc fast 4-flag). | `ADDW b2[0], b2[1], b2[2]` *(1 µop + `wr_nzcv=7`)* | Single shared `mosaic_alu` (`ENABLE_FLAG_TAPS=1`) computes 32-bit sum AND `{N,Z,C,V}` in **1 cycle**; 0-cyc Load-Use bypass even when flag-writing! |
| **7** | **`LDR r0, [r1, #imm]`** (`0x68xx`) | Extracts `rt=0`, `rn=1` (Bank `2`), scaled `imm5<<2`; asserts `is_linmem=1, sz=4` with inline `linmem_base` folding and `I08` bounds check! | **`LWU b2[0], imm(b2[1])`** *(**1 µop!** Inline `I08=1`)* | Shared `u_lsu_1p5` → Core-Internal `mosaic_tile_l0` → Bank `2` `[0]`; 0-cyc Load-Use EX bypass into dependent `ADDS`/`CMP`; OOB/wrap traps cleanly (`mcause=20`)! |
| **8** | **`BL` / `BX lr` / `POP {pc}`** | `BL` pushes `next_pc` onto shared `u_bpu` **8-entry Shadow RAS**; `BX lr`/`POP {pc}` pops predicted target with EX verification (fallback redirect on mispredict). | Speculative 1-cyc return + EX verify *(replaces 4–5c `FE_STREAM_CAP`!)* | Shared `u_bpu` 8-RAS (`+0` extra FFs); drops Thumb-2 function returns from `4–5c` to **`1c`** (`+19.9%` live CoreMark Thumb-2 speedup)! |

---

## 6. Formal Security, Isolation & Real-Time Containerization Matrix

The W1.5-Chimera-MCU framework provides defense-in-depth hardware sandboxing so untrusted multi-ISA micro-containers (Wasm, Thumb-2, or future packs) coexist safely alongside hard real-time FreeRTOS control tasks on the **exact same MCU core** without an MMU:

| Security / RT Invariant | Hardware Mechanism | Threat Defeated | Verification / Fault Behavior |
| :--- | :--- | :--- | :--- |
| **`R01 == 0` ISA Neutrality** | Zero hardcoded guest ISA opcodes in RTL; all mappings loaded via R16 packs | Vendor lock-in, hidden ISA backdoors, monolithic decoder bloat | Automated `make r01` static audit (`0` violations across all canonical + local `rtl/**/*.sv`) |
| **`R16` Fail-Closed Pack Integrity** | Hardware Castagnoli CRC-32C (`0x82F63B78`) + exact write-count + `"CHM3"` magic + `cfg_lock` | Bit-flipped, tampered, truncated, or unauthorized ISA packs | Immediate transition to `PACK_EMPTY` (`FAULT_CTRL_INTEGRITY=17`, `LOCKED=18`); guest entry blocked (`mcause=22`) |
| **`I08` 66-Bit Wrap-Safe Bounds Guard** | `{2'b0, eff_off} + {34'b0, static_off} + {62'b0, sz} <= {2'b0, limit}` (`sz != 0`) | Classic OOB read/write, 32-bit wrap (`0xFFFF_FFF8 + 16`), 64-bit wrap (`0xFFFF_FFFF_FFFF_FFF8 + 0x10 + 8`), canary corruption | **0 external bus cycles** on violation; immediate `mcause=20` trap; `CANARY_CORRUPT == 0` guaranteed; SBY k-induction proved |
| **`W^X` Code / Data Separation** | Guest bytecode lives in read-only code slot (`CSR_CHIM_CODE_BASE`) outside `[LINMEM_BASE, LINMEM_BASE+LIM)` | Self-modifying shellcode / code-injection inside linear memory | Guest stores can never reach bytecode space; `FENCE.I` + UOC generation bump prevents stale decode |
| **Hardware CFI (`itbl` + C-Stack)** | `16×48b` hardware C-Stack + BSRAM `itbl` signature/bounds check on `call_indirect` | Indirect-call hijacking, ROP/JOP, stack overflow/underflow | Immediate `mcause=23` (`CALL_TRAP`), `24` (`CS_OVF`), or `25` (`CS_UDF`) |
| **`I16` Guest Cycle Watchdog** | 32-bit hardware cycle quota (`CSR_CHIM_WDT_QUOTA = 0x7C6`), counting ONLY in guest mode | Infinite-loop / algorithmic DoS starving the MCU | Deterministic 1-cycle trap (`mcause=26`) with zero container crash; FreeRTOS survives untouched |
| **Cross-Domain Cache Isolation** | Core-Internal canonical `mosaic_tile_l0` `active_ctx_q` (`domain_id`) + 1-cycle Flash-Invalidate + Background Zero-Scrub | Cross-container side-channel / stale-line data leakage in L0 | `xdom_stale_hits == 0`; `post_flashinv_stale == 0`; `4/4` SBY `tile_l0_security.sby` k-induction proved + `9/9` mutants killed |
| **Banked-RF Preemptive RTOS Isolation** | Host M-mode / FreeRTOS pinned to `u_id_rf` Bank `0`; guests confined to Banks `1..15` | Guest corrupting kernel registers or delaying 1 kHz hard-RT interrupts | Mid-guest `MTI`/`MEI` IRQ switches to Bank `0` in **0 cycles** (`mode_key` saved & cleared -> 0-cyc native bypass); live `10.000 MHz` silicon 1 kHz ISR avg **`24.5 µs`** idle (`p99 = 25.6 µs`) / **`26.3 µs`** under live Wasm & Thumb-2 load (`taskYIELD` exact `573` cyc = `57.3 µs`) |
