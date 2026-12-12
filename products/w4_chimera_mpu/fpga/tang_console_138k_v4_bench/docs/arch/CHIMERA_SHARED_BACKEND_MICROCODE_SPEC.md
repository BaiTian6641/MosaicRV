# Chimera-Nano Shared-Backend & Microcoded Frontend Specification

**Document ID:** `MOSAIC-W1-CHIMERA-002`
**Applies To:** Canonical `rtl/core/mosaic_chimera_nano_mcu_fe.sv` (`R01 == 0`) & Tang Console 138K v4.5 Wave B / `W1.5-Chimera-MCU` 2-Wide Zero-Dark-Silicon Shared-Backend Architecture
**Companion Specs:** [W1_MCU_FRAMEWORK_SPEC.md](./W1_MCU_FRAMEWORK_SPEC.md) · [MEMORY_XIP_CACHE_SPEC.md](./MEMORY_XIP_CACHE_SPEC.md)
**Key Diagrams:** [02_w1_mcu_core_shared_backend_pipeline.svg](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg) · [03_chimera_nano_microcode_frontend_flow.svg](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)

---

## 1. Architectural Contract: Pure `R01 == 0` Microcoded Frontend + Unified RV64 Backend

### 1.1 The Canonical MosaicRV Thesis

The defining principle of the MosaicRV **Chimera** architecture—from the 4-wide OoO `W4-Chimera-MPU` (`mosaic_chimera_v25_fe` + `mosaic_chimera_uop_bridge`) down to the ultra-lean `19.09 kGE` 55 nm `W1-Chimera-MCU` (`mosaic_chimera_nano_mcu_fe`)—is **strict frontend/backend separation**:

1. **Zero Standalone Guest Execution Units:** `Chimera-Nano` is **never** a second CPU core bolted beside RISC-V. It contains **ZERO** guest arithmetic ALUs, **ZERO** guest barrel shifters, **ZERO** guest bit-manipulation trees (`CLZ`/`CTZ`/`POPCNT`/`ROL`/`ROR`), **ZERO** separate flag-generating ALUs, **ZERO** separate address-generation units (AGUs), **ZERO** separate multiplier/dividers, **ZERO** separate vector units, and **ZERO** duplicate integer register-file BSRAMs.
2. **100% Convergence onto ONE Unified RV64IMACBV Backend:** Every guest bytecode (W3C WebAssembly, ARMv7-M Thumb-2, or any future R16-signed ISA pack) is translated strictly in the **frontend** into standard 32-bit native **RV64IMACBV** instructions (plus minimal architectural sideband hints) and dispatched down the **single shared execution backend**:
   - **Single Banked `u_id_rf`** (`512 × 64b` = same `4` `SDPX9B` BSRAMs, `+0` extra BSRAMs)
   - **Single Shared `u_ex_stage`** (`2×` unmodified canonical `mosaic_alu` for Pipe-0/Pipe-1 asymmetric dual-issue with RV64B `Zba/Zbb/Zbs` + `Zicond` + `ENABLE_FLAG_TAPS = 1` + canonical `mosaic_branch_cmp` + in-pipeline 2-cyc `16-DSP` `mcu_muldiv_dsp` + one AGU)
   - **Single Shared `u_lsu_1p5`** (core-internal `1-cyc` `2 KiB` canonical `mosaic_tile_l0` + 4-entry Coalescing Posted STB with `0-stall` byte-exact store-to-load forwarding + aligned/split/AMO/VMEM + inline `I08` 66-bit wrap-safe bounds guard)
   - **Single Shared `u_vpu_128` (Disaggregated Dual-Lane VPU/FPU, `v4.5 Wave B`):** `8-DSP` (`2× mcu_fp_lane` + shared non-blocking SRT-4 `mcu_fp_divsqrt`) + independent `32×64b` NaN-boxed `u_fpr_rf` serving native `RV64F+Zfh+Zfbfmin` (`2× FP32 FMA/cyc`, `3.68×` dual-lane gain, `31.4×–31.9×` FIR speedup), native RVV 1.0, guest `v128`, AND guest W3C Wasm `f32.*` (`R01 == 0`, `6,953` cyc warm, bit-exact `0x40EB78B4`)!
   - **2-Wide Paired `Chimera-DµC` (`20` BSRAMs) + Shared Native+Guest `u_bpu` + Unlocked Guest Pipe-1 (`v4.4–v4.5`):** Translated guest µops stream **up to 2 native RV64IMACBFV µops/cycle across Pipe-0 + Pipe-1** with zero-bubble speculative guest branch prediction on the shared 9-BSRAM `u_bpu` (`90.5–98.3%` live guest accuracy), `R01 == 0` 2-to-1 macro fusion (`F1` + `F2`), tightened guest load-use bypass (`np_id_lu_c`), and dynamic sequential Slot-1 pair learning inside a 2-way `2048`-entry paired `Chimera-DµC` (`98.4–99.6%` live hit rate), while retiring dead legacy slow-path states (`-296` lines in `mcu_chimera_fe.sv`) and wiring `sram_sleep_en` to gate Chimera SRAMs in Native Mode!
3. **Strict `R01 == 0` ISA-Agnosticism:** Not a single guest ISA identifier (`wasm`, `thumb`, `arm`, `x86`) or hardcoded guest opcode byte exists anywhere in RTL. All guest semantics reside solely inside **R16 Castagnoli CRC-32C verified software-loaded Pack tables** (`2× 256×64` LUT+TPL SRAMs + pack-loaded sub-tables).
4. **Literal 0-Cycle Native Bypass & Root Warm ICG (`mode_key_i == 8'd0`):** When running native RISC-V (`mode_key_i == 8'd0`), `native_bypass_o == 1'b1`, `warm_clk_en_o == 1'b0`, and the entire Chimera-Nano frontend sits behind a glitch-free root `mosaic_icg` clock gate—incurring **0 cycles** of latency, **0%** IPC loss, and **0** internal dynamic switching toggles.

### 1.2 Why Eliminating the Standalone Guest-Pipe Anti-Pattern Matters

| Metric / Dimension | Off-Spec Monolithic `mcu_chimera_guest_pipe` (Retired) | Canonical Shared-Backend + Microcoded Frontend (v4 & `W1-MCU`) |
| :--- | :--- | :--- |
| **Execution Units** | Duplicated `u_gpipe_alu`, `comb_c0_cmp`, `comb_c0_bit`, `comb_greg_alu`, `comb_greg_ext`, `comb_greg_mem_addr` (~40× 64b adders/shifters) | **0 execution units in frontend** — 100% shared `mosaic_alu` (`RV64B` + `ENABLE_FLAG_TAPS`), `u_muldiv`, `u_lsu_1p5`, `u_vpu_128` |
| **Guest Register Storage** | Separate `wloc_a_mem`/`wloc_b_mem` (`+4` extra BSRAMs) + soft-FF guest GPR bank | **Banked `u_id_rf` (`512×64b`, `4` BSRAMs total = `+0` extra BSRAMs!)** |
| **GW5AST-138 LUT Footprint** | `24,266 LUTs + 4,169 FFs + 2,562 ALUs` (caused 73-min routing stall!) | **Locked Gowin P&R (v4.5 Wave B 2-Wide FE + 2W Paired DµC, legacy retired): `16,368` LUTs + `2,520` ALUs + `4,312` Regs + `31` BSRAM** (**`-32.5%` LUTs vs legacy**, `5/5` clocks `0.000 ns` TNS @ `10.000 MHz`!) |
| **55 nm ASIC Area (`UOC=0`)** | Incompatible with `<= 95 kGE` MCU envelope | **`19.09 kGE` stdcell** (`1,380` FFs, `2× 256×64` hard SRAMs, `0.0625 mm²`) |
| **Verification Surface** | Separate shadow semantics per guest ISA | **Single unified RV64IMACBV backend** — every guest op inherits Spike/formal backend correctness |

---

## 2. Canonical `mosaic_chimera_nano_mcu_fe` & R16 Pack Lifecycle

Both the `W1-Chimera-MCU` ASIC and Tang Console 138K v4 instantiate **100% unmodified** `rtl/core/mosaic_chimera_nano_mcu_fe.sv` (`EMIT_W=1, UOC_ENTRIES=0, CSTACK_DEPTH=16`).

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
- **Fail-Closed Guarantee:** Any single-bit tamper in LUT/TPL data, missing manifest write, truncated write count, capability mismatch, or premature `XCMD_ACTIVATE` from `PACK_STAGED` immediately transitions `pack_state_q <= PACK_EMPTY` (preventing execution of a partially loaded or corrupted pack!) and latches the deterministic fault code:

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
| `[31:0]` | `32` | `insn_tpl` | Base 32-bit native RV64IMACBV instruction template (or microcode sequencer macro descriptor) |
| `[35:32]` | `4` | `pmode` | Combinational immediate splice mode (`0=NONE`, `1=I12_S8`, `2=I12_U8`, `3=I12`, `4=S12`, `5=U20`, `6=B13`, `7=J21`) |
| `[38:36]` | `3` | `boff` | Byte offset (`0..4`) into `guest_bytes[52:0]` from which the guest immediate is extracted |
| `[63:39]` | `25` | `aux_meta` | Optional microcode sequencer flags (`wr_nzcv`, stack delta, varint/spill class, bank op) |

#### `16 × 48b` Hardware C-Stack (`768` FFs)

Each entry holds `{kind[47:46] (0=BLOCK, 1=LOOP, 2=IF, 3=CALL), meta[45:40], target_pc[39:0]}`. Structured `block`, `loop`, `end`, `br`, and `br_if` resolve directly inside `mosaic_chimera_nano_mcu_fe` with `emit_count_o == 0`, updating `guest_pc` directly with **0 backend µops** and strict hardware overflow/underflow bounds checking (`FAULT_CSTACK_OVF=24`, `FAULT_CSTACK_UDF=25`).

---

## 3. Microcoded Frontend Wrapper (`mcu_chimera_fe` + `mcu_chimera_ucode_seq` + `mcu_bsram_uoc`)

To execute full multi-function W3C WebAssembly binaries (including CoreMark, Dhrystone, 3D software rasterizer, and the 11.6 KiB `gba_emu.wasm` Game Boy Advance emulator) AND ARMv7-M Thumb-2 kernels at high throughput while slashing Chimera area by **`-32.1%`** vs legacy monolithic guest-pipe (`16,484` LUT / `2,662` ALU / `4,294` Reg / `31` BSRAM in v4.4 locked Gowin P&R, down from `24,266` LUTs!), `mcu_chimera_fe.sv` wraps the unmodified canonical `mosaic_chimera_nano_mcu_fe` with two compact, strictly `R01 == 0` microarchitecture helpers:

### 3.1 2-Way `2048`-Entry Paired `Chimera-DµC` (`mcu_bsram_uoc.sv`, `20` BSRAMs)

- **Organization:** **2-way set-associative `2048`-entry** paired µop cache (`1024 sets × 2 ways`, mirroring canonical `rtl/core/mosaic_chimera_uop_cache.sv`) across **`20` BSRAMs** (`Slot-0` + dynamically learned sequential `Slot-1` descriptor per entry, zero CAM arrays):
  - **Bijective Folded Index Hash (`R01 == 0`, zero ISA checks):** `idx[9:0] = {pc[10] ^ pc[0], pc[9:1]}` maps BOTH 1-byte-aligned (Wasm) and 2-byte-aligned (Thumb-2) instruction streams uniformly across all `1024` sets (fixing v4.2's direct-mapped `pc[9:0]` half-capacity dead-entry bug where `pc[0]==0` left 50% of the UOC permanently empty!).
  - **Full 22-Bit Tag (`{pc[31:11], pc[0]}`):** Guarantees `{idx, tag}` is bijective over all 32-bit byte addresses with **zero** aliasing across both odd and even byte PCs.
  - **Per-Way Banks (`108b`/entry):** Bank 0 (`{emitted_ir[31:0], eff_guest_len[3:0]}`), Bank 1 (`{decoded_aux32[31:0], mem_sz[3:0]}`), Bank 2 (`{gen[11:0], tag[21:0], is_mem, aux_sext64, is_vec128}`).
  - **Replacement Policy:** Empty-way-first allocation, falling back to a compact `256`-bit folded PLRU array (`plru_q[idx[7:0]]`).
- **1-Cycle Warm Hit & Direct Cold-Miss Stream Replay:** Bypasses the 3-cycle cold `FSM_LUT_RD → FSM_TPL0_RD → FSM_EMIT` lookup on every hot loop iteration (**`97.6%–99.6%` live silicon hit rate** across CoreMark, Dhrystone, and GBA `thumb.gba`/`hello.gba`!). On cold miss, `cold_replay_q` transitions directly back to `FE_STREAM` upon UOC fill instead of paying extra slow-path cycles.
- **1-Cycle Epoch Invalidation:** Pack reload (`XCMD_STAGE`/`ACTIVATE`/`INVALIDATE`), `decode_epoch` increment, or `FENCE.I` increments the 12-bit `gen_q` counter in **1 cycle**; on 12-bit wrap (`0xFFF -> 1`) or reset, a deterministic dual-way hardware scrubber zeroes Bank 2 tags across both ways so stale cached µops are mathematically impossible.

### 3.2 Microcode Sequencer (`mcu_chimera_ucode_seq.sv`), Streamed `CORE_NPIPE` Injection & Pure-FF `MEM` `TOS` Bypass

When a guest instruction requires more than a single direct RV64IMACBV instruction, `mcu_chimera_fe` + `mcu_chimera_ucode_seq` expand it deterministically into a stream of standard native 32-bit RV64IMACBV µops issued **1/cycle directly into the overlapped `CORE_NPIPE` shared backend (`ID → EX → MEM → WB`)**:

- **Unified Frontend-to-Backend Streamed Interface (`1 µop/cyc`):**
  - `fe_pipe_valid_o` / `fe_pipe_ready_i` + `fe_pipe_p1_valid_o`: **2-wide** valid/ready handshake feeding straight into `CORE_NPIPE`'s `u_id_rf` (Pipe-0 + unlocked Guest Pipe-1 `u_p1_alu`) — in v4.4 Wave A, `FE_STREAM` handles 2-wide paired execution (`W1..W4`, `T2`, `T2-Shift`, `T2-Swap`), `F1`/`F2` macro fusion, shared-`u_bpu` speculative guest branches with exact EX rollback, UOC-cached `FE_STREAM_BRTBL`, plus streamed **`FE_STREAM_PP`**, **`FE_STREAM_CAP`**, **`FE_STREAM_CALL_RD`/`SETUP`**, **`FE_STREAM_UNW`**, and **`FE_STREAM_RAT_FILL`** — eliminating 5-cycle `FE_PIPE_DRAIN + CORE_EXEC` bounces!
  - `fe_uop_insn32_o[31:0]` + `fe_pipe_p1_insn32_o[31:0]`: Standard native **RV64IMACBV** 32-bit instruction words (`ADDW`, `CLZW`, `LWU`, `SW`, `MULW`, `VADD.VV`, etc.)
  - `fe_uop_sb_o` + `fe_pipe_p1_sb_o`: Minimal architectural sidebands (`{is_linmem, linmem_sz[3:0], wr_nzcv, cap_kind[1:0], is_v128, rf_bank[3:0], g_br_*, guest_commit, guest_commit2}`)
  - **Pure-FF `MEM/WB` Stack-RAT (`TOS`) & `NZCV` Bypass (`live_tos32_c`, `live_nzcv_c`):** Pure-FF `mem_q.alu_res` / `mem_nzcv_wr_q` forwarding + EX-resolved `GBR_CMP` / `GBR_EX_NZCV` macro fusion delivers zero-bubble branch resolution while closing `12.500 MHz` `0.000 ns` STA cleanly!
  - Frontend-owned BSRAM state (`31` BSRAMs total inside `u_chimera_fe` in GowinSynthesis): `2× 256×64` LUT+TPL SRAMs (`4` BSRAMs inside unmodified canonical `mosaic_chimera_nano_mcu_fe`), 2-way `2048`-entry paired `Chimera-DµC` (`20` BSRAMs), `256×64b` operand-stack spill RAM `ostack_mem`, plus `gcstk_mem`, `ftbl_mem`, `itbl_mem`, `vsubop_mem` (`7` BSRAMs), `14`-entry `ret_stk_q`, and `4`-bit `nzcv_q`.
- **Multi-µop Macro Sequences Handled by `mcu_chimera_ucode_seq`:**
  1. **LEB128 Varint Immediate Decode:** Decodes signed/unsigned variable-length immediates and splices them into native `ADDI` / `LUI+ADDI` µops.
  2. **Stack-RAT Spill / Fill (when TOS depth > 4):** Transparently emits `SD`/`LD` µops against the guest operand-stack spill region (`x28 = osp`) when the 4-slot hardware TOS window (`x24..x27`) overflows or underflows.
  3. **Call / Indirect-Call / Return Framing:** `call` advances the active call-frame bank across **Banks `2..15`** (`14`-entry `ret_stk_q` call stack), pushes the caller return PC + bank metadata, copies argument registers, and jumps; `call_indirect` validates table index & type signature via the hardware CFI `itbl_mem` BSRAM (`mcause=23` on mismatch!); `return` pops caller bank & PC (or traps `mcause=27` `EXC_CHIM_GUEST_RET` on return sentinel `0xFFFF_FFFE`).
  4. **Control-Flow Dispatch (`br_table`) & `memory.grow`:** Fetches jump target from the software-prepared CF side-table (`CSR_CHIM_CF_BASE`) or updates `CSR_CHIM_LINMEM_LIM` bounded by `chim_linmem_max_q`.
  5. **Prefix & Multi-Register Expansion:** Dispatches `0xFD` Wasm `v128` vector sub-ops via `CSR_CHIM_VSUB_CFG` directly to `u_vpu_128`, and expands Thumb-2 `PUSH`/`POP`/`LDMIA`/`STMIA` register bitmasks into sequential `SW`/`LW` + `ADDI sp` µops down `u_lsu_1p5`.

---

## 4. Zero-Cost Banked Register File & Multi-ISA Register Mapping

### 4.1 Banked `u_id_rf` (`512 × 64b` = SAME `4` `SDPX9B` BSRAMs, `+0` Extra BSRAMs!)

On GW5AST-138B, a single 2R1W `32 × 64b` integer register file already instantiates **`4× SDPX9B` BSRAM blocks** (`2` duplicated 64-bit read banks for 2R1W), where each `SDPX9B` has **`512` physical rows**—meaning a flat 32-register RV64 file leaves **`93.75%` (`480 / 512` rows)** of its hard SRAM completely unused!

By simply indexing the exact same `4× SDPX9B` arrays with the 9-bit address **`{rf_bank_i[3:0], reg_idx[4:0]}`**, the W1-MCU framework gains **16 full 32×64b register banks (`512 × 64b = 4 KiB`) at literally `+0` extra BSRAMs** (and deletes the legacy `4`-BSRAM `wloc_a/b_mem` entirely!):

| `rf_bank_i[3:0]` | Active Domain | Register Allocation (`x0..x31`) | Isolation & Preemption Guarantee |
| :---: | :--- | :--- | :--- |
| **Bank `0`** | **Host M-Mode / FreeRTOS** (`guest_active == 0`) | Standard RISC-V ABI `x0` (hardwired `0`), `ra(x1)`, `sp(x2)`, `gp..t6(x3..x31)` | **100% unreachable by any guest µop**; asynchronous IRQ switches to Bank `0` in **0 cycles** without spilling host regs! |
| **Bank `1`** | **Guest Working / Globals & Stack-RAT** (`guest_active == 1`) | `x0`=`0` (`addr9[8:6]==3'd0`), Wasm Globals (`x1..x8`), **`x24..x27` = 4-Slot Hardware Stack-RAT (`TOS0..TOS3`)** (backed by `256×64b` BSRAM spill RAM `ostack_mem`), `x28`=`osp`, `x29`=`linmem_base`, `x30..x31`=microcode scratch temps. | Shared across active guest execution with full `u_id_rf` read/writeback bypass (`+0` extra BSRAMs!). |
| **Banks `2..15`** | **14 Guest Call-Frame Windows** (`call_depth` `0..13`) | All 32 slots `[0..31]` are **fully writable** (`addr9[8:6] != 3'd0`)!<br>• **Wasm Pack:** Per-call-frame locals (`L0..L31`) for zero-spill hardware calls up to depth 14 (`14`-entry `ret_stk_q`).<br>• **ARM Thumb-2 Pack:** **Bank `2` `[0..15]` = direct 1:1 mapping of ARM `r0..r15`** (`[0..12]`=`r0..r12`, `[13]`=`SP`, `[14]`=`LR`, `[15]`=`PC`), sharing `mosaic_alu` `ENABLE_FLAG_TAPS` (`nzcv_q`)! | Hardware call-frame bank switching eliminates memory stack spills for 14 nested call frames; independent `slow_rf_r1_bank_i`/`r2_bank_i`/`rf_wb_bank_i` ports allow cross-bank ops between Bank `1` and active frame Bank `2..15`! |

### 4.2 Shared `mosaic_alu` `ENABLE_FLAG_TAPS` (`NZCV` / `aux6`)

Instead of instantiating a separate 32-bit Thumb-2 flag ALU, `u_ex_stage` leverages the canonical `mosaic_alu` (`ENABLE_FLAG_TAPS = 1`) **single shared 64-bit carry-in adder & bitwise plane**. Whenever a translated Thumb-2 flag-setting µop carries sideband `wr_nzcv = 1` (with `flag_sz_i = 2'd2` for 32-bit width), `mosaic_alu` produces exact 1-cycle flags `{C, V, Z, N}` directly from the shared adder carry-out, MSB sign, signed overflow, and zero-detect taps, latching them into the 4-bit `guest_nzcv_q` register (`CSR_CHIM_GSUB_CFG` readback) for subsequent conditional branches (`BEQ`/`BNE`/`BLT`/`BGE`/`BHI`/`BLS`).

---

## 5. Concrete End-to-End Instruction Translation Walk-Throughs

Every example below traces the **exact datapath** from Guest Bytecode → Chimera-Nano Frontend → Native RV64IMACBV µop(s) → Unified Shared Backend:

### 5.1 WebAssembly (`wasm_core_v1` Pack, `R01 == 0`)

| # | Guest Wasm Instruction | Frontend Decode / Microcode Action (`u_chimera_fe`) | Emitted Native RV64IMACBV µop(s) | Shared Backend Execution |
| :---: | :--- | :--- | :--- | :--- |
| **1** | **`i32.add`** (`0x6A`) | Warm `u_bsram_uoc` 1-cyc hit (or `lut_sram[0x6A] → tpl_sram`). Stack-RAT aliases `TOS1=x25`, `TOS0=x24` in Bank `1`, pops depth by 1 (`dest=x25`). | `ADDW x25, x25, x24` *(1 µop, Bank `1`)* | Single shared `u_ex_stage` (`mosaic_alu` 32b signed add) reading/writing Bank `1` of `u_id_rf`! |
| **2** | **`i32.clz`** (`0x67`) | `lut_sram[0x67] → tpl_sram` maps directly to RV64B `Zbb` leading-zero count on `TOS0=x24` in Bank `1`. | `CLZW x24, x24` *(1 µop, Bank `1`)* | Single shared `mosaic_alu` `O(log 64)` binary LZC tree — **zero duplicate bit-count hardware!** |
| **3** | **`i32.load offset=off`** (`0x28`) | `u_ucode_seq` decodes LEB128 `static_off`, latches `linmem_eff_off = TOS0 (x24)`, `static_off`, `sz=4`, asserting `is_linmem=1`. Canonical `I08` evaluates `{2'b0, eff_off}+{34'b0, off}+{62'b0, 4} <= {2'b0, limit}` **before** bus access! | 1) `ADD x30, x29, x24`<br>2) `LWU x24, off(x30)` *(gated by `I08`)* | On `I08` PASS: shared `u_lsu_1p5` → core-internal `2 KiB` `u_canonical_tile_l0` (**1-cyc `MEM` hit, 0 stall!**) + `0-stall` STB forwarding → Bank `1` `x24`. On `I08` OOB/Wrap: **0 bus cycles**, immediate `mcause=20` trap! |
| **4** | **`v128.add` (`i32x4.add`)** (`0xFD 0xAE`) | `0xFD` prefix triggers `u_ucode_seq` lookup in pack-loaded `vsubop_mem` (`CSR_CHIM_VSUB_CFG`); sets `is_v128=1`, `SEW=32`, `VL=4`, pops V-stack aliases `v_b, v_a -> v_d`. | `VADD.VV vd, vs2, vs1` *(1 RVV 1.0 `OP-V` µop)* | Dispatches directly into shared `u_vpu_128` (`4-DSP` shared Int/SIMD + IEEE-754 `FP32/16/BF16` VPU) writing `u_vpu_128` BSRAM VRF! |
| **5** | **`call idx` / `return`** (`0x10` / `0x0F`) | `u_ucode_seq` reads function entry from `ftbl_mem`, pushes `{caller_pc, caller_bank, caller_osp}` to `14`-entry `ret_stk_q`, advances active local frame across **Banks `2..15`**, transfers args. `return` pops frame & restores caller bank (or raises `mcause=27` on sentinel). | Microcoded bank switch + `ADDI` arg moves *(zero memory stack spill for `14` nested call frames!)* | Uses the **exact same `u_id_rf` `512×64b` BSRAMs** and dual-bank read/write ports; `0` host Bank-0 impact! |

### 5.2 ARMv7-M Thumb-2 (`thumb2_nano_v1` Pack, `R01 == 0`, Runtime Hot-Swapped!)

| # | Guest Thumb-2 Instruction | Frontend Decode / Microcode Action (`u_chimera_fe`) | Emitted Native RV64IMACBV µop(s) | Shared Backend Execution |
| :---: | :--- | :--- | :--- | :--- |
| **6** | **`ADDS r0, r1, r2`** (`0x1888`) | `lut_sram[0x18] → tpl_sram` maps `r0..r15` 1:1 onto writable **Bank `2` `[0..15]`** (`rd=0`, `rn=1`, `rm=2`), sets sideband `wr_nzcv=1, flag_sz=32b`. | `ADDW b2[0], b2[1], b2[2]` *(1 µop + `wr_nzcv=1`)* | Single shared `mosaic_alu` (`ENABLE_FLAG_TAPS=1`) computes 32-bit sum AND `{N,Z,C,V}` in **1 cycle**; writes Bank `2` `[0]` & `guest_nzcv_q`! |
| **7** | **`LDR r0, [r1, #imm]`** (`0x68xx`) | Extracts `rt=0`, `rn=1` (Bank `2`), scaled `imm5<<2`; asserts `is_linmem=1, sz=4` so Thumb-2 memory accesses are **also** sandboxed inside `DDR_WASM_ARENA` by `I08`! | 1) `ADD b1[30], b1[29], b2[1]`<br>2) `LWU b2[0], imm(b1[30])` *(gated by `I08`)* | Shared `u_lsu_1p5` → `2 KiB` `u_tile_l0` → Bank `2` `[0]`; OOB/wrap traps cleanly (`mcause=20`)! |
| **8** | **`PUSH {r4-r7, lr}`** (`0xB5F0`) | `u_ucode_seq` iterates set bits in the 9-bit register mask (`r4..r7, lr` = Bank `2` `[4..7, 14]`), decrementing ARM `SP` (Bank `2` `[13]`) by 4 per reg with `I08` bounds checks. | 1) `ADDI b2[13], b2[13], -20`<br>2..6) `SW b2[{4,5,6,7,14}], off(b1[29]+b2[13])` *(6 native µops)* | Streams through shared `u_lsu_1p5` **4-entry Posted STB** at **1 cycle/store** (write-through + L0 update-on-hit)! |

---

## 6. Formal Security, Isolation & Real-Time Containerization Matrix

The W1-Chimera-MCU framework provides defense-in-depth hardware sandboxing so untrusted multi-ISA micro-containers (Wasm, Thumb-2, or future packs) coexist safely alongside hard real-time FreeRTOS control tasks on the **exact same MCU core** without an MMU:

| Security / RT Invariant | Hardware Mechanism | Threat Defeated | Verification / Fault Behavior |
| :--- | :--- | :--- | :--- |
| **`R01 == 0` ISA Neutrality** | Zero hardcoded guest ISA opcodes in RTL; all mappings loaded via R16 packs | Vendor lock-in, hidden ISA backdoors, monolithic decoder bloat | Automated `make r01` static audit (`0` violations across all `rtl/mcu_core/*.sv`) |
| **`R16` Fail-Closed Pack Integrity** | Hardware Castagnoli CRC-32C (`0x82F63B78`) + exact write-count + `"CHM3"` magic + `cfg_lock` | Bit-flipped, tampered, truncated, or unauthorized ISA packs | Immediate transition to `PACK_EMPTY` (`FAULT_CTRL_INTEGRITY=17`, `LOCKED=18`); guest entry blocked (`mcause=22`) |
| **`I08` 66-Bit Wrap-Safe Bounds Guard** | `{2'b0, eff_off} + {34'b0, static_off} + {62'b0, sz} <= {2'b0, limit}` (`sz != 0`) | Classic OOB read/write, 32-bit wrap (`0xFFFF_FFF8 + 16`), 64-bit wrap (`0xFFFF_FFFF_FFFF_FFF8 + 0x10 + 8`), canary corruption | **0 external bus cycles** on violation; immediate `mcause=20` trap; `CANARY_CORRUPT == 0` guaranteed; SBY k-induction proved |
| **`W^X` Code / Data Separation** | Guest bytecode lives in read-only code slot (`CSR_CHIM_CODE_BASE`) outside `[LINMEM_BASE, LINMEM_BASE+LIM)` | Self-modifying shellcode / code-injection inside linear memory | Guest stores can never reach bytecode space; `FENCE.I` + UOC generation bump prevents stale decode |
| **Hardware CFI (`itbl` + C-Stack)** | `16×48b` hardware C-Stack + BSRAM `itbl` signature/bounds check on `call_indirect` | Indirect-call hijacking, ROP/JOP, stack overflow/underflow | Immediate `mcause=23` (`CALL_TRAP`), `24` (`CS_OVF`), or `25` (`CS_UDF`) |
| **`I16` Guest Cycle Watchdog** | 32-bit hardware cycle quota (`CSR_CHIM_WDT_QUOTA = 0x7C6`), counting ONLY in guest mode | Infinite-loop / algorithmic DoS starving the MCU | Deterministic 1-cycle trap (`mcause=26`) with zero container crash; FreeRTOS survives untouched |
| **Cross-Domain Cache Isolation** | Unmodified canonical `mosaic_tile_l0` `active_ctx_q` (`domain_id`) + 1-cycle Flash-Invalidate + Background Zero-Scrub | Cross-container side-channel / stale-line data leakage in L0 | `xdom_stale_hits == 0`; `post_flashinv_stale == 0`; `4/4` SBY `tile_l0_security.sby` k-induction proved + `9/9` mutants killed |
| **Banked-RF Preemptive RTOS Isolation** | Host M-mode / FreeRTOS pinned to `u_id_rf` Bank `0`; guests confined to Banks `1..15` | Guest corrupting kernel registers or delaying 1 kHz hard-RT interrupts | Mid-guest `MTI`/`MEI` IRQ switches to Bank `0` in **0 cycles** (`mode_key` saved & cleared -> 0-cyc native bypass); measured 1 kHz FreeRTOS C-ISR `19.04–20.80 µs` idle / `18.64–29.60 µs` under live Wasm (`12.500 MHz` live silicon) |
