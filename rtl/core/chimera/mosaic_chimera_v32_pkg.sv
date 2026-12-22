// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Unified Frontend, Dynamic Engine, Pack v3.2, &
// Post-Silicon Programmable Microcode Shared Interface Package
// (`rtl/core/chimera/mosaic_chimera_v32_pkg.sv`)
// ============================================================================
// Single source of truth shared across:
//   - Profile A (Nano v3.2 MCU, 1-2W, K=4 ToS, 16B streaming fetch, 0/4/8/16 KB UOC)
//   - Profile B (Omni v3.2 MPU / 8W Pod, 4W II=1, K=8 ToS, 64B bndry, L1-UOC)
//   - Post-Silicon Errata & Extension Hook CAM (`mosaic_slot0_hook_cam_v32`)
//   - Unified Microcode / Pack v3.2 Controller (`mosaic_chimera_ucode_patch_ctrl_v32`)
//   - Pack v3.2 Compiler (`sw/packs_v32/pack_v32_compiler.py`)
//
// Strictly R01 == 0: ZERO external guest ISA identifiers, mnemonics, register
// aliases, or opcode constants anywhere in code or comments.
// Zero `$dlatch`, zero `$div`/`$mod`, Verilator `-Wall` and `slang -Werror` clean.
// ============================================================================

`ifndef MOSAIC_CHIMERA_V32_PKG_SV_
`define MOSAIC_CHIMERA_V32_PKG_SV_

`resetall
`default_nettype none

package mosaic_chimera_v32_pkg;
  /* verilator lint_off UNUSEDPARAM */

  // ==========================================================================
  // 1. Universal Signed Pack v3.2 ("CP32") Binary & CRC-32C Constants
  // ==========================================================================
  localparam logic [31:0] V32_PACK_MAGIC        = 32'h3233_5043; // "CP32" LE
  localparam logic [15:0] V32_SCHEMA_VER        = 16'h0302;      // Major 3, Minor 2
  localparam logic [7:0]  V32_PACK_ID_NATIVE    = 8'h00;         // Native Slot-0 bypass
  localparam logic [7:0]  V32_PACK_ID_MAX_VALID = 8'hFE;         // 0xFF reserved
  localparam int unsigned V32_HDR_BYTES         = 64;
  localparam int unsigned V32_SIG_TRAILER_BYTES = 64;

  // Reflected Castagnoli CRC-32C polynomial (standard IEEE / RFC 3720)
  localparam logic [31:0] V32_CRC32C_POLY       = 32'h82F6_3B78;
  localparam logic [31:0] V32_CRC32C_INIT       = 32'hFFFF_FFFF;

  // Privilege level encodings (fail-closed for 2'b10 reserved)
  localparam logic [1:0]  V32_PRIV_U            = 2'b00;
  localparam logic [1:0]  V32_PRIV_S            = 2'b01;
  localparam logic [1:0]  V32_PRIV_RSVD         = 2'b10;
  localparam logic [1:0]  V32_PRIV_M            = 2'b11;

  // Header isa_class_flags bit positions (offset 0x07)
  localparam int unsigned V32_ISA_BIT_VAR_LEN      = 0;
  localparam int unsigned V32_ISA_BIT_BIG_ENDIAN   = 1;
  localparam int unsigned V32_ISA_BIT_SRAT_TOS_EN  = 2;
  localparam int unsigned V32_ISA_BIT_DELAY_SLOT   = 3;
  localparam int unsigned V32_ISA_BIT_PRED_SHIFT   = 4;
  localparam int unsigned V32_ISA_BIT_ZTSO_DEFAULT = 5;
  localparam int unsigned V32_ISA_BIT_ADDR32_WRAP  = 6;
  localparam int unsigned V32_ISA_BIT_LINMEM_REQ   = 7;

  // Header req_profile_flags & opt_fallback_flags bit positions (0x08 / 0x0C)
  localparam int unsigned V32_CAP_BIT_64B_GPR      = 0;
  localparam int unsigned V32_CAP_BIT_FP32         = 1;
  localparam int unsigned V32_CAP_BIT_FP64         = 2; // opt_fallback[2] = SOFT_FP64_BAILOUT
  localparam int unsigned V32_CAP_BIT_FP80         = 3;
  localparam int unsigned V32_CAP_BIT_VEC128       = 4;
  localparam int unsigned V32_CAP_BIT_DUAL_FLAGS   = 5;
  localparam int unsigned V32_CAP_BIT_PTW2_GUEST   = 6;
  localparam int unsigned V32_CAP_BIT_MICRO_IC     = 7;
  localparam int unsigned V32_CAP_BIT_HOOK_PATCH   = 8;

  // Profile hardware capability masks
  // Profile A (Nano MCU): strictly omits FP64 (bit 2 == 0) so FP64 templates
  // automatically rewrite to BAIL_SOFT_FP64 when opt_fallback_flags[2] == 1.
  localparam logic [31:0] V32_CAP_MASK_NANO =
      (32'd1 << V32_CAP_BIT_64B_GPR) |
      (32'd1 << V32_CAP_BIT_FP32) |
      (32'd1 << V32_CAP_BIT_MICRO_IC) |
      (32'd1 << V32_CAP_BIT_HOOK_PATCH);

  localparam logic [31:0] V32_CAP_MASK_OMNI =
      (32'd1 << V32_CAP_BIT_64B_GPR) |
      (32'd1 << V32_CAP_BIT_FP32) |
      (32'd1 << V32_CAP_BIT_FP64) |
      (32'd1 << V32_CAP_BIT_FP80) |
      (32'd1 << V32_CAP_BIT_VEC128) |
      (32'd1 << V32_CAP_BIT_DUAL_FLAGS) |
      (32'd1 << V32_CAP_BIT_PTW2_GUEST) |
      (32'd1 << V32_CAP_BIT_MICRO_IC) |
      (32'd1 << V32_CAP_BIT_HOOK_PATCH);

  // 8-entry Section Directory IDs inside "CP32" binary
  typedef enum logic [2:0] {
    V32_SEC_TIER0_LUT   = 3'd0,
    V32_SEC_TIER1_CAM   = 3'd1,
    V32_SEC_FMT_TBL     = 3'd2,
    V32_SEC_REG_MAP     = 3'd3,
    V32_SEC_LEN_AUX_TBL = 3'd4,
    V32_SEC_TPL_CODE    = 3'd5,
    V32_SEC_TAG_IC_CFG  = 3'd6,
    V32_SEC_HOOK_HELPER = 3'd7
  } v32_sec_id_e;

  // ==========================================================================
  // 2. Pack Config Write Operations, Lifecycle States, XCMD & Fault Codes
  // ==========================================================================
  typedef enum logic [4:0] {
    V32_CFG_HDR_WORD     = 5'd0,  // idx[2:0] = header 64b word 0..7
    V32_CFG_TIER0_LUT    = 5'd1,  // idx[9:0] = {map_id[1:0], op_key[7:0]}, data[15:0]
    V32_CFG_TIER1_CAM_LO = 5'd2,  // idx[5:0] = cam_idx, data = {desc[17:0], 6'd0, mask[39:0]}
    V32_CFG_TIER1_CAM_HI = 5'd3,  // idx[5:0] = cam_idx, data = {valid, 23'd0, match[39:0]}
    V32_CFG_FMT_LO       = 5'd4,  // idx[3:0] = fmt_idx, data = fmt[63:0]
    V32_CFG_FMT_HI       = 5'd5,  // idx[3:0] = fmt_idx, data[31:0] = fmt[95:64]
    V32_CFG_REG_MAP      = 5'd6,  // idx[5:0] = {ctx_sel, g_reg[4:0]}, data[7:0]
    V32_CFG_LEN_LUT      = 5'd7,  // idx[9:0] = {map_id[1:0], byte[7:0]}, data[7:0]
    V32_CFG_AUX_LEN_TBL  = 5'd8,  // idx[4:0] = aux_idx[4:0], data[5:0]
    V32_CFG_PFX_LUT      = 5'd9,  // idx[7:0] = byte[7:0], data[7:0]
    V32_CFG_TPL_SRAM     = 5'd10, // idx[10:0] = tpl_addr, data[63:0]
    V32_CFG_TAG_IC_CSR   = 5'd11, // idx[3:0]: 0..3=TAG_CFG, 4=OBJ_CFG, 5=HELPER_BASE, 6=SP_BOUND, 7=MODE_DEF, 8=MAP_BASE
    V32_CFG_HOOK_LO      = 5'd12, // idx[4:0] = hook_idx, data = {match32, mask32}
    V32_CFG_HOOK_PC_LO   = 5'd13, // idx[4:0] = hook_idx, data = pc_lo[63:0]
    V32_CFG_HOOK_PC_HI   = 5'd14, // idx[4:0] = hook_idx, data = pc_hi[63:0]
    V32_CFG_HOOK_CTRL    = 5'd15, // idx[4:0] = hook_idx, data = hook ctrl + milli_pc_lo
    V32_CFG_HOOK_MILLI   = 5'd16  // idx[4:0] = hook_idx, data = full 64b milli_target_pc
  } v32_cfg_op_e;

  // Sub-indices for V32_CFG_TAG_IC_CSR
  localparam logic [3:0] V32_TIC_TAG_CFG0     = 4'd0;
  localparam logic [3:0] V32_TIC_TAG_CFG1     = 4'd1;
  localparam logic [3:0] V32_TIC_TAG_CFG2     = 4'd2;
  localparam logic [3:0] V32_TIC_TAG_CFG3     = 4'd3;
  localparam logic [3:0] V32_TIC_OBJ_CFG      = 4'd4;
  localparam logic [3:0] V32_TIC_HELPER_BASE  = 4'd5;
  localparam logic [3:0] V32_TIC_SP_BOUND     = 4'd6;
  localparam logic [3:0] V32_TIC_MODE_DEF     = 4'd7; // includes aux2_disp4_code[2:0] & per-map key_byte_sel
  localparam logic [3:0] V32_TIC_MAP_TPL_BASE = 4'd8; // 4 x 4b map_page_base[3:0] for Tier-0 maps 0..3
  localparam logic [3:0] V32_TIC_MILLI_BASE   = 4'd9; // 64b signed 16 KiB Millicode ROM/RAM base address

  // Pack lifecycle states (compatible with R16 / P0-CHIM-01)
  typedef enum logic [2:0] {
    V32_PACK_EMPTY     = 3'd0,
    V32_PACK_STAGED    = 3'd1,
    V32_PACK_VALIDATED = 3'd2,
    V32_PACK_ACTIVE    = 3'd3,
    V32_PACK_QUIESCING = 3'd4
  } v32_pack_state_e;

  // Host lifecycle commands
  typedef enum logic [2:0] {
    V32_XCMD_QUERY      = 3'd0,
    V32_XCMD_STAGE      = 3'd1, // Begin load: clears CRC, bitmaps, tables (M-mode only when locked)
    V32_XCMD_VALIDATE   = 3'd2, // Verify header magic, version, caps, and CRC-32C
    V32_XCMD_ACTIVATE   = 3'd3, // Atomically publish pack/patch, bump patch_epoch, flush UOC
    V32_XCMD_ENTER      = 3'd4,
    V32_XCMD_LEAVE      = 3'd5,
    V32_XCMD_INVALIDATE = 3'd6, // Return to PACK_EMPTY, bump patch_epoch, flush UOC
    V32_XCMD_LOCK_PATCH = 3'd7  // M-only sticky write-lock (arg[0]=1 locks until reset)
  } v32_xcmd_op_e;

  // Deterministic fault & trap codes
  localparam logic [7:0] V32_FAULT_NONE              = 8'd0;
  localparam logic [7:0] V32_FAULT_BAD_MAGIC         = 8'd12;
  localparam logic [7:0] V32_FAULT_BAD_CRC           = 8'd13;
  localparam logic [7:0] V32_FAULT_CAPS_MISMATCH     = 8'd14;
  localparam logic [7:0] V32_FAULT_PRIV_DENIED       = 8'd15;
  localparam logic [7:0] V32_FAULT_BAD_STATE         = 8'd16;
  localparam logic [7:0] V32_FAULT_INTEGRITY_TOCTOU  = 8'd17;
  localparam logic [7:0] V32_FAULT_LOCKED            = 8'd18;
  localparam logic [7:0] V32_FAULT_UNWRITTEN_ENTRY   = 8'd19;
  localparam logic [7:0] V32_FAULT_LINMEM_OOB        = 8'd20;
  localparam logic [7:0] V32_FAULT_UNKNOWN_OP        = 8'd21;
  localparam logic [7:0] V32_FAULT_PACK_INACTIVE     = 8'd22;
  localparam logic [7:0] V32_FAULT_STACK_OVF         = 8'd24; // EXC_CHIM_STACK_OVF
  localparam logic [7:0] V32_FAULT_STACK_UDF         = 8'd25; // EXC_CHIM_STACK_UDF
  localparam logic [7:0] V32_FAULT_RT_DYN_VIOLATION  = 8'd26; // Dynamic bailout while rt_deterministic_en=1
  localparam logic [7:0] V32_FAULT_REGMAP_X0_ALIAS   = 8'd27; // Invalid non-zero-sink mapping to reg 0
  localparam logic [7:0] V32_FAULT_BD_ILLEGAL_SLOT   = 8'd28; // Branch inside delay slot

  // ==========================================================================
  // 3. CSR Addresses (Profile A Nano 4-CSR Context + Profile B Omni Non-Colliding)
  // ==========================================================================
  // Profile A (Nano MCU) 4-CSR compact RTOS save/restore block (32 B total)
  localparam logic [11:0] V32_CSR_NANO_MODE          = 12'h7C0;
  localparam logic [11:0] V32_CSR_NANO_USTATE        = 12'h7C7;
  localparam logic [11:0] V32_CSR_NANO_SP_BOUND      = 12'h7C8;
  localparam logic [11:0] V32_CSR_NANO_VM_CTX        = 12'h7C9;
  // Profile A Nano extended dynamic & post-silicon patch CSRs
  localparam logic [11:0] V32_CSR_NANO_HELPER_BASE   = 12'h7CA;
  localparam logic [11:0] V32_CSR_NANO_OBJ_CFG       = 12'h7CB;
  localparam logic [11:0] V32_CSR_NANO_TAG_CFG0      = 12'h7CC;
  localparam logic [11:0] V32_CSR_NANO_TAG_CFG1      = 12'h7CD;
  localparam logic [11:0] V32_CSR_NANO_TAG_CFG2      = 12'h7CE;
  localparam logic [11:0] V32_CSR_NANO_TAG_CFG3      = 12'h7CF;
  localparam logic [11:0] V32_CSR_NANO_IC_FILL       = 12'h7D0;
  localparam logic [11:0] V32_CSR_NANO_IC_INV        = 12'h7D1;
  localparam logic [11:0] V32_CSR_NANO_SAFEPOINT     = 12'h7D2;
  localparam logic [11:0] V32_CSR_NANO_SP_HI_BOUND   = 12'h7D3;
  localparam logic [11:0] V32_CSR_NANO_PATCH_CTRL    = 12'h7D4;
  localparam logic [11:0] V32_CSR_NANO_PATCH_DATA    = 12'h7D5;
  localparam logic [11:0] V32_CSR_NANO_PATCH_IDX     = 12'h7D6;
  localparam logic [11:0] V32_CSR_PATCH_STAT_RO      = 12'hFC1;

  // Profile B (Omni MPU) non-colliding CSR allocations (zero clash with v3.1)
  // P0-A1 security split: sandbox/control CSRs strictly in S/M space (0x5D0..0x5D3);
  // only user-runtime VM ABI & Micro-IC CSRs reside in U/S/M space (0x805..0x808).
  localparam logic [11:0] V32_CSR_OMNI_OBJ_CFG       = 12'h5CB;
  localparam logic [11:0] V32_CSR_OMNI_TAG_CFG0      = 12'h5CC;
  localparam logic [11:0] V32_CSR_OMNI_TAG_CFG1      = 12'h5CD;
  localparam logic [11:0] V32_CSR_OMNI_TAG_CFG2      = 12'h5CE;
  localparam logic [11:0] V32_CSR_OMNI_TAG_CFG3      = 12'h5CF;
  localparam logic [11:0] V32_CSR_OMNI_USTATE        = 12'h5D0; // S/M RW (blocks U-mode upc/hook forgery!)
  localparam logic [11:0] V32_CSR_OMNI_SP_LO_BOUND   = 12'h5D1; // S/M RW (blocks U-mode guard bypass!)
  localparam logic [11:0] V32_CSR_OMNI_SP_HI_BOUND   = 12'h5D2; // S/M RW
  localparam logic [11:0] V32_CSR_OMNI_SAFEPOINT     = 12'h5D3; // S/M RW (blocks U-mode quota clear!)
  localparam logic [11:0] V32_CSR_OMNI_VM_CTX        = 12'h805; // U/S/M RW VM context ptr (a0 on bailout)
  localparam logic [11:0] V32_CSR_OMNI_HELPER_BASE   = 12'h806; // U/S/M RW user helper base (NEVER used by MILLI_TRAP)
  localparam logic [11:0] V32_CSR_OMNI_IC_FILL       = 12'h807; // U/S/M RW Micro-IC fill (tagged by ASID/VMID/pack_id)
  localparam logic [11:0] V32_CSR_OMNI_IC_INV        = 12'h808; // U/S/M RW Micro-IC invalidate
  localparam logic [11:0] V32_CSR_OMNI_PATCH_CTRL    = 12'h7CB; // M-only RW
  localparam logic [11:0] V32_CSR_OMNI_PATCH_DATA    = 12'h7CC; // M-only RW
  localparam logic [11:0] V32_CSR_OMNI_PATCH_IDX     = 12'h7CD; // M-only RW

  // ==========================================================================
  // 4. Architectural CSR Packed Structures (CSR_CHIM_MODE & CSR_CHIM_USTATE)
  // ==========================================================================
  typedef struct packed {
    logic [15:0] reserved;           // [63:48]
    logic [3:0]  uoc_way_lock_mask;  // [47:44]
    logic [5:0]  guest_fp_reg;       // [43:38] default 6'd8
    logic [5:0]  guest_sp_reg;       // [37:32] default 6'd2
    logic        linmem_en;          // [31]
    logic        addr32_wrap_en;     // [30]
    logic        ztso_guest_en;      // [29]
    logic        varint_msb_default; // [28] 0=LSB-first, 1=MSB-first
    logic        has_delay_slot;     // [27]
    logic        endian_swap;        // [26]
    logic [1:0]  bndry_mode;         // [25:24] 0=FIXED32,1=FIXED16,2=VAR_LUT,3=FIXED32_BE
    logic        uoc_dis;            // [23]
    logic        safepoint_en;       // [22]
    logic        sp_bound_split32;   // [21] 1=CSR_SP_BOUND packs {hi32,lo32}
    logic        sp_bound_en;        // [20]
    logic        rt_deterministic;   // [19] 1=forbid dynamic bailout, strict WCET
    logic        dyn_bailout_en;     // [18] 1=enable 2-3c user BAILOUT_HELPER
    logic        ic_en;              // [17] 1=enable Hardware Micro-IC
    logic        tos_en;             // [16] 1=enable Virtual ToS GPR Window
    logic [7:0]  saved_pack_id;      // [15:8]
    logic [7:0]  pack_id;            // [7:0] 0=Native Slot-0
  } v32_chim_mode_t;

  typedef struct packed {
    logic [22:0] reserved;           // [63:41]
    logic [6:0]  pending_bail_class; // [40:34]
    logic        in_bailout_flush;   // [33]
    logic [4:0]  active_hook_idx;    // [32:28]
    logic        in_hook_seq;        // [27]
    logic        bd_pend;            // [26]
    logic [3:0]  tos_depth;          // [25:22] 0..K (K=4 Nano, K=8 Omni)
    logic [2:0]  tos_head;           // [21:19] circular window head (next push slot)
    logic [7:0]  pred_mask;          // [18:11]
    logic [3:0]  pred_cond;          // [10:7]
    logic [2:0]  pred_cnt;           // [6:4]
    logic [3:0]  upc;                // [3:0] restartable micro-PC (0..15)
  } v32_chim_ustate_t;

  // Canonical packed structs for V32_TIC_MODE_DEF (idx=7) & V32_TIC_MAP_TPL_BASE (idx=8)
  typedef struct packed {
    logic [31:0] reserved;           // [63:32]
    logic        cam_hi_byte4_en;    // [31]   1=Tier-1 CAM key[31:24] uses byte[4] instead of byte[3]
    logic [5:0]  guest_fp_reg;       // [30:25]
    logic [5:0]  guest_sp_reg;       // [24:19]
    logic        dyn_bailout_en;     // [18]
    logic        ic_en;              // [17]
    logic        tos_en;             // [16]
    logic        has_delay_slot;     // [15]
    logic        endian_swap;        // [14]
    logic [1:0]  bndry_mode;         // [13:12]
    logic        varint_msb_default; // [11]
    logic [3:0][1:0] map_key_boff;   // [10:3] 2b byte offset per map 0..3
    logic [2:0]  aux2_disp4_code;    // [2:0]  secondary aux match code for +4B disp
  } v32_mode_def_t;

  typedef struct packed {
    logic [47:0]     reserved;       // [63:16]
    logic [3:0][3:0] map_page_base;  // [15:0] {map3[3:0], map2[3:0], map1[3:0], map0[3:0]}
  } v32_map_tpl_base_t;

  // ==========================================================================
  // 5. Boundary Predecoder, Prefix Walker, Tier-0 LUT, Tier-1 CAM, FMT, REG_MAP
  // ==========================================================================
  localparam logic [1:0] V32_MODE_FIXED32    = 2'd0;
  localparam logic [1:0] V32_MODE_FIXED16    = 2'd1;
  localparam logic [1:0] V32_MODE_VAR_LUT    = 2'd2;
  localparam logic [1:0] V32_MODE_FIXED32_BE = 2'd3;

  // Per-map 256 x 8b LenLUT class encoding
  typedef enum logic [2:0] {
    V32_LEN_FIXED        = 3'd0, // param[3:0]=fixed bytes (1..15); param==5'd16 => 16B wide slot
    V32_LEN_PFX          = 3'd1, // param[1:0] = next_map, [2]=opsize16, [3]=addrsize32, [4]=chg_map
    V32_LEN_AUX_MOD      = 3'd2, // param[2:0] = imm_sz(0..4), [3]=imm_opsize_scaled, [4]=aux2_allow
    V32_LEN_VARINT_1     = 3'd3, // 1 varint (bit7 cont) + param[3:0] trailing fixed bytes
    V32_LEN_VARINT_2     = 3'd4, // 2 consecutive varints + param[3:0] trailing fixed bytes
    V32_LEN_FIXED_OPSIZE = 3'd5, // param[3:0] bytes (shrinks by 2 when pfx_opsize_16 set)
    V32_LEN_HALFWORD_ESC = 3'd6, // param[3:0] = 2 or 4 byte instruction based on next-byte class
    V32_LEN_TRAP_1B      = 3'd7  // Unmapped / illegal -> 1B
  } v32_len_class_e;

  typedef struct packed {
    v32_len_class_e len_class; // [7:5]
    logic [4:0]     param;     // [4:0]
  } v32_len_lut_entry_t;

  // Dedicated 32 x 6b AUX_LEN_TBL (indexed by {aux1[7:6], aux1[2:0]})
  typedef struct packed {
    logic       has_aux2;        // [5] enter SC_AUX2 secondary byte check
    logic       aux2_cond_disp4; // [4] in SC_AUX2, if aux2[2:0]==cfg_aux2_code add +4B disp
    logic [3:0] disp_bytes;      // [3:0] base displacement bytes (0..8)
  } v32_aux_len_entry_t;

  // 256 x 8b PFX_CLASS_LUT for 8-state PFX_FSM
  // flag_op (when is_prefix=1, is_escape=0):
  //   3'd0: set bit pfx_flags[pfx_bit_set]
  //   3'd1: load byte[3:0] into pfx_flags[3:0] (4-bit register/width extension prefix)
  //   3'd2: set pfx_flags[4] (operand-size override)
  //   3'd3: set pfx_flags[5] (address-size override)
  //   3'd4: set pfx_flags[pfx_bit_set] AND load byte[3:0] into pfx_flags[3:0]
  // When is_escape=1:
  //   next_map_or_flag_op[1:0] = target map_id (0..3)
  //   next_map_or_flag_op[2]   = keep_byte_in_window (1=do not strip escape byte from window)
  typedef struct packed {
    logic       is_prefix;           // [7]
    logic       is_escape;           // [6]
    logic [2:0] next_map_or_flag_op; // [5:3]
    logic [2:0] pfx_bit_set;         // [2:0]
  } v32_pfx_entry_t;

  // Tier-0 Direct-Index LUT (16b/entry; 1-2 maps Nano, 4 maps Omni)
  localparam logic [2:0] V32_UOP_MODE_BAILOUT = 3'd7;
  typedef struct packed {
    logic       valid;           // [15]
    logic       use_tier1_cam;   // [14]
    logic [2:0] uop_cnt_or_mode; // [13:11] 0..5=>1..6 uops, 6=>8 uops, 7=>BAILOUT_HELPER
    logic [3:0] fmt_id;          // [10:7]  0..15 FMT_TBL recipe
    logic [6:0] tpl_base_lo;     // [6:0]   combined with map_page_base[3:0] -> 11b TPL addr
  } v32_tier0_entry_t;

  // Tier-1 Mask/Value Priority CAM (32 entries Nano / 64 entries Omni)
  // Key[39:0] = {map_id[1:0], pfx_flags[5:0], insn_window32[31:0]}
  typedef struct packed {
    logic        valid;
    logic [39:0] mask;
    logic [39:0] match;
    logic [10:0] tpl_addr;
    logic [2:0]  uop_cnt_or_mode;
    logic [3:0]  fmt_id;
  } v32_tier1_cam_entry_t;

  // PC-bias modes for FMT_TBL
  typedef enum logic [2:0] {
    V32_PC_BIAS_NONE          = 3'd0, // 0
    V32_PC_BIAS_PLUS_LEN      = 3'd1, // guest_pc + insn_len
    V32_PC_BIAS_PLUS_2        = 3'd2, // guest_pc + 2
    V32_PC_BIAS_PLUS_4        = 3'd3, // guest_pc + 4
    V32_PC_BIAS_ALIGN4_PLUS4  = 3'd4, // (guest_pc & ~64'd3) + 4
    V32_PC_BIAS_ALIGN_4K_PAGE = 3'd5  // guest_pc & ~64'hFFF
  } v32_pc_bias_e;

  // Operand stream modes for FMT_TBL
  typedef enum logic [3:0] {
    V32_OP_STREAM_BITFIELD_SEGS = 4'd0, // Up to 5 non-contiguous bitfield segments
    V32_OP_STREAM_AUX_2STG      = 4'd1, // 2-stage aux byte + optional aux2 + disp + imm
    V32_OP_STREAM_VARINT_1      = 4'd2, // Single LSB or MSB 7b-continuation varint
    V32_OP_STREAM_VARINT_2      = 4'd3, // Two consecutive varints (align + offset)
    V32_OP_STREAM_MOD_IMM_ROT   = 4'd4, // Table-driven rotated/replicated modified imm
    V32_OP_STREAM_OP_MINUS_BASE = 4'd5, // Embedded index: (op_key - aux_param12[7:0]) << scale
    V32_OP_STREAM_LE_BYTES      = 4'd6, // Contiguous 1..4B LE operand
    V32_OP_STREAM_BE_BYTES      = 4'd7, // Contiguous 1..4B BE operand
    V32_OP_STREAM_DUAL_LE       = 4'd8  // Dual LE slices: primary aux_param12[7:0], secondary imm_seg0[7:0]
  } v32_op_stream_e;

  typedef struct packed {
    logic [5:0] bit_pos;   // [10:5] 0..63 inside 64b insn window
    logic [3:0] len;       // [4:1]  0=disabled, 1..15 bits
    logic       xnor_sign; // [0]    1 => bit = ~(raw_bit ^ sign_msb)
  } v32_imm_seg_t;

  typedef struct packed {
    logic [4:0] bit_pos;  // [5:1] 0..31 inside 32b insn window
    logic       width_m1; // [0]   combined with ext_sel[1:0] for 3b/4b/5b + prefix/D-bit ext
  } v32_reg_desc_t;

  // 16-entry x 96-bit Format Descriptor Table (FMT_TBL[0..15])
  typedef struct packed {
    logic [11:0]    aux_param12;         // [95:84] optional 5th seg (mode 0) / base / varint cfg
    v32_op_stream_e operand_stream_mode; // [83:80]
    v32_pc_bias_e   pc_bias_mode;        // [79:77]
    logic [3:0]     scale_lshift;        // [76:73] 0..12
    logic [4:0]     sext_bit;            // [72:68] 0=zext, 1..31=sign bit index (1-based)
    v32_imm_seg_t   imm_seg3;            // [67:57] LSB segment
    v32_imm_seg_t   imm_seg2;            // [56:46]
    v32_imm_seg_t   imm_seg1;            // [45:35]
    v32_imm_seg_t   imm_seg0;            // [34:24] MSB segment (supplies sign_msb for xnor_sign)
    logic [1:0]     rs2_ext_sel;         // [23:22]
    logic [1:0]     rs1_ext_sel;         // [21:20]
    logic [1:0]     rd_ext_sel;          // [19:18]
    v32_reg_desc_t  rs2_desc;            // [17:12]
    v32_reg_desc_t  rs1_desc;            // [11:6]
    v32_reg_desc_t  rd_desc;             // [5:0]
  } v32_fmt_entry_t;

  // 2-Context x 32-Entry x 8-bit Guest-to-Host Register-Remap LUT (REG_MAP)
  // Special host_reg encodings:
  //   6'd0      : host zero reg (ONLY legal when zero_sink == 1'b1!)
  //   6'd1..31  : standard 64b GPRs
  //   6'd32..47 : extended persistent/scratch registers (e0..e15 on Omni)
  //   6'd48     : V32_REG_ARCH_PC (reads guest_pc + fmt.pc_bias; writes indirect jump!)
  //   6'd56..63 : ToS-relative virtual tokens (6'b111_xxx)
  localparam logic [5:0] V32_REG_ARCH_PC     = 6'd48;
  localparam logic [2:0] V32_TOS_TOK_PREFIX  = 3'b111;
  localparam logic [5:0] V32_TOS_TOK_PUSH0   = 6'b111_000; // tos_head + 0
  localparam logic [5:0] V32_TOS_TOK_PUSH1   = 6'b111_001; // tos_head + 1
  localparam logic [5:0] V32_TOS_TOK_TOP0    = 6'b111_111; // tos_head - 1 (TOS)
  localparam logic [5:0] V32_TOS_TOK_TOP1    = 6'b111_110; // tos_head - 2 (NOS)
  localparam logic [5:0] V32_TOS_TOK_TOP2    = 6'b111_101; // tos_head - 3
  localparam logic [5:0] V32_TOS_TOK_TOP3    = 6'b111_100; // tos_head - 4

  typedef struct packed {
    logic       mem_spill_slot; // [7] 1 => DTCM/memory slot [tp + 8*host_reg]
    logic       zero_sink;      // [6] 1 => reads 0, writes discarded to host reg 0
    logic [5:0] host_reg;       // [5:0]
  } v32_regmap_entry_t;

  // ==========================================================================
  // 6. 64-bit Template Word & 112-bit Unified Superset Uop Format
  // ==========================================================================
  // Standard Uop Classes (matches mosaic_uop_pkg & mosaic_chimera_uop_bridge)
  localparam logic [2:0] V32_CLS_ALU    = 3'd0;
  localparam logic [2:0] V32_CLS_BRANCH = 3'd1;
  localparam logic [2:0] V32_CLS_MULDIV = 3'd2;
  localparam logic [2:0] V32_CLS_LOAD   = 3'd3;
  localparam logic [2:0] V32_CLS_STORE  = 3'd4;
  localparam logic [2:0] V32_CLS_SYSTEM = 3'd5;
  localparam logic [2:0] V32_CLS_FP     = 3'd6;
  localparam logic [2:0] V32_CLS_VEC    = 3'd7;

  // Dynamic Engine & Fast-Trampoline Uop Sub-Ops (when is_dyn_uop == 1)
  typedef enum logic [5:0] {
    V32_DYN_NOP            = 6'd0,
    V32_DYN_TAG_CHK_UNBOX  = 6'd1, // Check rs1 (and optionally rs2) against TAG_CFG[cfg_id] + unbox
    V32_DYN_TAG_ALU_OVF    = 6'd2, // Single-cycle tag check + ADD/SUB/MUL + signed ovf deopt + rebox
    V32_DYN_TAG_REBOX      = 6'd3, // Box raw integer into TAG_CFG[cfg_id] format
    V32_DYN_GUARD_NONREF   = 6'd4, // 1-cycle primitive pass vs refcounted heap object bailout
    V32_DYN_IC_PROBE_LD    = 6'd5, // Micro-IC probe + inline property load
    V32_DYN_IC_PROBE_ST    = 6'd6, // Micro-IC probe + inline property store
    V32_DYN_BAILOUT_HELPER = 6'd7, // Flush dirty ToS -> [guest_sp], jump HELPER_BASE + 8*bail_class
    V32_DYN_CHIMERA_RESUME = 6'd8  // Restore pack_id, guest_sp=a1, jump next_guest_pc=a0, tos_depth=0
  } v32_dyn_op_e;

  // Dynamic ALU sub-operations for V32_DYN_TAG_ALU_OVF (in msz_or_subop[1:0])
  typedef enum logic [1:0] {
    V32_TAG_ALU_ADD = 2'd0,
    V32_TAG_ALU_SUB = 2'd1,
    V32_TAG_ALU_MUL = 2'd2,
    V32_TAG_ALU_CMP = 2'd3
  } v32_tag_alu_subop_e;

  // Canonical 7-bit Bailout Dispatch Classes
  localparam logic [6:0] V32_BAIL_UNMAPPED        = 7'd0;
  localparam logic [6:0] V32_BAIL_TAG_MISS        = 7'd1;
  localparam logic [6:0] V32_BAIL_ALU_OVF         = 7'd2;
  localparam logic [6:0] V32_BAIL_REFCOUNT_DEC    = 7'd3;
  localparam logic [6:0] V32_BAIL_IC_MISS         = 7'd4;
  localparam logic [6:0] V32_BAIL_SOFT_FP64       = 7'd5;
  localparam logic [6:0] V32_BAIL_SAFEPOINT_YIELD = 7'd6;
  localparam logic [6:0] V32_BAIL_MILLI_HOOK      = 7'd7;

  // 64-bit TPL_SRAM Template Entry
  typedef struct packed {
    logic [3:0] msz_or_subop; // [63:60] mem size / branch funct / dyn ALU subop
    logic [7:0] fix_imm8;     // [59:52] fixed imm8 OR bail_class[6:0]
    logic [5:0] fix_b;        // [51:46] fixed host reg / ToS token
    logic [5:0] fix_a;        // [45:40] fixed host reg / ToS token
    logic       is_dyn_uop;   // [39]    1 => dynamic tag/IC/bailout engine op
    logic [1:0] tos_push_cnt; // [38:37] 0..2 stack pushes
    logic [2:0] tos_pop_cnt;  // [36:34] 0..4 stack pops
    logic       reg_ctx_sel;  // [33]    REG_MAP context select (0 or 1)
    logic       wr_rd;        // [32]    1 => writes rd
    logic       use_imm;      // [31]
    logic       ztso;         // [30]
    logic       is_linmem;    // [29]    I08 66b linear-memory bounds guard
    logic       is_amo;       // [28]    dom=2 atomic (I08 guarded)
    logic       rd_aux6;      // [27]
    logic       wr_aux6;      // [26]
    logic       is_fp64_req;  // [25]    auto-rewritten to BAIL_SOFT_FP64 on Nano!
    logic [1:0] flag_or_tcfg; // [24:23] flag0/flag1 OR tag_cfg_id[1:0]
    logic [1:0] dom;          // [22:21] memory domain (2=linmem/atomic)
    logic [2:0] imm_sel;      // [20:18]
    logic [2:0] rs2_src;      // [17:15]
    logic [2:0] rs1_src;      // [14:12]
    logic [2:0] rd_src;       // [11:9]
    logic [5:0] uop_op;       // [8:3]
    logic [2:0] uop_cls;      // [2:0]
  } v32_tpl_word_t;

  // ==========================================================================
  // 7. Dynamic Script Engine & Hardware Shape Micro-IC Structures
  // ==========================================================================
  typedef enum logic [2:0] {
    V32_TAG_DISABLED        = 3'd0,
    V32_TAG_LSB_MASK_EQ     = 3'd1, // ((val & mask16) == pat16)
    V32_TAG_HI16_TAG_EQ     = 3'd2, // (val[63:48] == pat16)
    V32_TAG_HI16_NANBOX_FLT = 3'd3, // (val[63:48] < pat16)
    V32_TAG_HI32_TAG_EQ     = 3'd4  // (val[63:32] == {{16{pat16[15]}}, pat16})
  } v32_tag_mode_e;

  typedef struct packed {
    logic [15:0]   refcnt_mask16; // [63:48] identifies reference-counted heap objects
    logic [15:0]   pat16;         // [47:32] expected tag pattern / rebox tag
    logic [15:0]   mask16;        // [31:16] tag mask
    logic [6:0]    bail_class;    // [15:9]  bailout vector offset
    logic          payload_w32;   // [8]     1=32b signed payload, 0=(64-shift)b signed
    logic [4:0]    payload_shift; // [7:3]   arithmetic shift for unbox/rebox
    v32_tag_mode_e tag_mode;      // [2:0]
  } v32_tag_cfg_t;

  typedef struct packed {
    logic [38:0] reserved;             // [63:25]
    logic [6:0]  ic_miss_bail_class;   // [24:18]
    logic [1:0]  obj_ptr_tag_cfg_id;   // [17:16]
    logic [1:0]  prop_stride_shift;    // [15:14] e.g. 3 => << 3 (8B)
    logic [6:0]  inline_prop_base_off; // [13:7]
    logic        shape_word_sz;        // [6]     0=64b, 1=32b
    logic [5:0]  shape_ptr_off;        // [5:0]
  } v32_obj_cfg_t;

  // CSR_CHIM_IC_FILL write payload (64b)
  typedef struct packed {
    logic [9:0]  guest_pc_hash; // [63:54] guest_pc[10:1]
    logic [21:0] shape_id;      // [53:32] shape/type ID
    logic [15:0] key_atom;      // [31:16] property atom / interned symbol ID
    logic [11:0] slot_idx;      // [15:4]  cached inline property slot index
    logic [3:0]  flags;         // [3:0]   [0]=valid, [1]=writable, [2]=is_method
  } v32_ic_fill_t;

  // ToS-relative UOC line header (12b, I09 compliant: zero PRF/ROB/epoch!)
  typedef struct packed {
    logic signed [3:0] net_tos_delta;         // [11:8] signed -8..+7
    logic [3:0]        max_tos_push_headroom; // [7:4]  0..8
    logic [3:0]        min_tos_depth;         // [3:0]  0..8
  } v32_uoc_tos_hdr_t;

  // ==========================================================================
  // 8. Post-Silicon Errata & Extension Slot-0 Hook CAM Contract
  // ==========================================================================
  typedef enum logic [1:0] {
    V32_HOOK_ACT_NONE         = 2'd0,
    V32_HOOK_ACT_INLINE_UCODE = 2'd1, // Sequence 1..8 replacement uops from TPL_SRAM (0 trap, minstret+=1)
    V32_HOOK_ACT_MILLI_TRAP   = 2'd2, // Vector to signed Millicode ROM / M-mode patch RAM handler
    V32_HOOK_ACT_RSVD         = 2'd3
  } v32_hook_act_e;

  // Hook CAM V32_CFG_HOOK_CTRL (word_sel == 2'd3) 64-bit payload layout:
  //   [3:0]   priv_mask    ([0]=U, [1]=S, [2]=rsvd forced 0, [3]=M)
  //   [5:4]   mode_mask    ([0]=Native Slot-0, [1]=Guest mode)
  //   [16:6]  tpl_base     (11b TPL_SRAM base address for ACT_INLINE_UCODE)
  //   [19:17] uop_cnt_m1   (0..7 => 1..8 uops)
  //   [21:20] action       (v32_hook_act_e)
  //   [22]    pc_guard_en  (1 => match only when pc_lo <= pc <= pc_hi)
  //   [23]    valid        (entry enable; fail-closed if unwritten)
  //   [31:24] reserved
  //   [63:32] milli_pc_lo  (optional low 32b of millicode PC; full 64b via V32_CFG_HOOK_MILLI)
  typedef struct packed {
    logic [31:0]   milli_pc_lo;  // [63:32]
    logic [7:0]    reserved;     // [31:24]
    logic          valid;        // [23]
    logic          pc_guard_en;  // [22]
    v32_hook_act_e action;       // [21:20]
    logic [2:0]    uop_cnt_m1;   // [19:17]
    logic [10:0]   tpl_base;     // [16:6]
    logic [1:0]    mode_mask;    // [5:4]
    logic [3:0]    priv_mask;    // [3:0]
  } v32_hook_ctrl_word_t;

  // ==========================================================================
  // 9. Pure Combinational Helper Functions (0 Latches, 0 $div/$mod)
  // ==========================================================================

  // Castagnoli CRC-32C single-byte update (reflected polynomial 0x82F63B78)
  function automatic logic [31:0] v32_crc32c_byte(
      input logic [31:0] crc_in,
      input logic [7:0]  data_b
  );
    logic [31:0] c;
    c = crc_in ^ {24'd0, data_b};
    for (int unsigned b = 0; b < 8; b = b + 1) begin
      if (c[0]) begin
        c = (c >> 1) ^ V32_CRC32C_POLY;
      end else begin
        c = (c >> 1);
      end
    end
    return c;
  endfunction

  // Castagnoli CRC-32C 32-bit little-endian word update (e.g. header word 7 lo 4B)
  function automatic logic [31:0] v32_crc32c_word32(
      input logic [31:0] crc_in,
      input logic [31:0] data_w
  );
    logic [31:0] c;
    c = v32_crc32c_byte(crc_in, data_w[7:0]);
    c = v32_crc32c_byte(c, data_w[15:8]);
    c = v32_crc32c_byte(c, data_w[23:16]);
    c = v32_crc32c_byte(c, data_w[31:24]);
    return c;
  endfunction

  // Castagnoli CRC-32C 64-bit little-endian word update
  function automatic logic [31:0] v32_crc32c_word64(
      input logic [31:0] crc_in,
      input logic [63:0] data_w
  );
    logic [31:0] c;
    c = v32_crc32c_byte(crc_in, data_w[7:0]);
    c = v32_crc32c_byte(c, data_w[15:8]);
    c = v32_crc32c_byte(c, data_w[23:16]);
    c = v32_crc32c_byte(c, data_w[31:24]);
    c = v32_crc32c_byte(c, data_w[39:32]);
    c = v32_crc32c_byte(c, data_w[47:40]);
    c = v32_crc32c_byte(c, data_w[55:48]);
    c = v32_crc32c_byte(c, data_w[63:56]);
    return c;
  endfunction

  // Canonical config-write CRC step over {op[4:0], idx[10:0], data[63:0]} (10 bytes LE)
  function automatic logic [31:0] v32_crc32c_cfg_step(
      input logic [31:0] crc_in,
      input logic [4:0]  op_in,
      input logic [10:0] idx_in,
      input logic [63:0] data_in
  );
    logic [31:0] c;
    c = v32_crc32c_byte(crc_in, {3'd0, op_in});
    c = v32_crc32c_byte(c, idx_in[7:0]);
    c = v32_crc32c_byte(c, {5'd0, idx_in[10:8]});
    c = v32_crc32c_word64(c, data_in);
    return c;
  endfunction

  // ToS-relative virtual token (6'b111_xxx) -> architectural GPR resolution
  // Nano (K=4): x28..x31; Omni (K=8): x24..x31
  function automatic logic [5:0] v32_resolve_tos_reg(
      input logic [5:0] reg6,
      input logic [2:0] tos_head,
      input logic       profile_nano
  );
    if (reg6[5:3] == V32_TOS_TOK_PREFIX) begin
      if (profile_nano) begin
        return 6'd28 + {4'd0, (tos_head[1:0] + reg6[1:0])};
      end else begin
        return 6'd24 + {3'd0, (tos_head[2:0] + reg6[2:0])};
      end
    end else begin
      return reg6;
    end
  endfunction

  // 5-bit wrap-safe UOC ToS header eligibility & signed depth update (P1-A5 & P1-MS-3)
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic v32_uoc_tos_hdr_ok(
      input logic [3:0]       tos_depth,
      input v32_uoc_tos_hdr_t hdr,
      input logic [3:0]       k_limit
  );
    logic [4:0]        peak5;
    logic signed [4:0] d_sum;
    peak5 = {1'b0, tos_depth} + {1'b0, hdr.max_tos_push_headroom};
    d_sum = $signed({1'b0, tos_depth}) + $signed({hdr.net_tos_delta[3], hdr.net_tos_delta});
    return (tos_depth >= hdr.min_tos_depth) &&
           (peak5 <= {1'b0, k_limit}) &&
           (d_sum >= 5'sd0) &&
           (d_sum <= $signed({1'b0, k_limit}));
  endfunction

  function automatic logic [3:0] v32_uoc_tos_next_depth(
      input logic [3:0]       tos_depth,
      input v32_uoc_tos_hdr_t hdr,
      input logic [3:0]       k_limit
  );
    logic signed [4:0] d_sum;
    d_sum = $signed({1'b0, tos_depth}) + $signed({hdr.net_tos_delta[3], hdr.net_tos_delta});
    if (d_sum < 5'sd0) begin
      return 4'd0;
    end else if (d_sum > $signed({1'b0, k_limit})) begin
      return k_limit;
    end else begin
      return d_sum[3:0];
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // 65-bit wrap-safe stack spill/fill bounds check (eliminates CN-P0-04 & inverted-bound escapes!)
  function automatic logic v32_sp_spill_oob(
      input logic        bound_en,
      input logic [63:0] guest_sp,
      input logic [6:0]  spill_bytes,
      input logic [63:0] sp_lo_bound,
      input logic [63:0] sp_hi_bound
  );
    logic [64:0] sub65;
    logic [63:0] eff_hi;
    eff_hi = (sp_hi_bound == 64'd0) ? 64'hFFFF_FFFF_FFFF_FFFF : sp_hi_bound;
    sub65  = {1'b0, guest_sp} - {58'd0, spill_bytes};
    return bound_en && (sub65[64] || (sub65[63:0] < sp_lo_bound) || (guest_sp > eff_hi));
  endfunction

  function automatic logic v32_sp_fill_oob(
      input logic        bound_en,
      input logic [63:0] guest_sp,
      input logic [6:0]  fill_bytes,
      input logic [63:0] sp_lo_bound,
      input logic [63:0] sp_hi_bound
  );
    logic [64:0] add65;
    logic [63:0] eff_hi;
    eff_hi = (sp_hi_bound == 64'd0) ? 64'hFFFF_FFFF_FFFF_FFFF : sp_hi_bound;
    add65  = {1'b0, guest_sp} + {58'd0, fill_bytes};
    return bound_en && (add65[64] || (add65[63:0] > eff_hi) || (guest_sp < sp_lo_bound));
  endfunction

  // 66-bit wrap-safe signed/unsigned linear-memory bounds guard (I08 invariant!)
  // Returns 1'b1 if access [eff_off + sext(static_off33) .. + access_sz - 1] is OUT OF BOUNDS.
  // Unsigned 32b offsets set static_off33[32]==0 (0..2^32-1); signed negative offsets set [32]==1.
  function automatic logic v32_linmem_oob(
      input logic        linmem_en,
      input logic [63:0] eff_off,
      input logic [32:0] static_off33,
      input logic [4:0]  access_sz,
      input logic [63:0] limit
  );
    logic signed [65:0] start66;
    logic signed [65:0] end66;
    start66 = $signed({2'b00, eff_off}) + $signed({{33{static_off33[32]}}, static_off33});
    end66   = start66 + $signed({61'd0, access_sz});
    return linmem_en && (start66[65] || (end66 > $signed({2'b00, limit})) || (access_sz == 5'd0));
  endfunction

  // Detect any FP64 template (explicit is_fp64_req OR V32_CLS_FP with double-format bit0==0)
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic v32_tpl_uses_fp64(input v32_tpl_word_t tpl_in);
    return tpl_in.is_fp64_req || ((tpl_in.uop_cls == V32_CLS_FP) && (tpl_in.msz_or_subop[0] == 1'b0));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // P0-A2: returns 1 when FP64 template must be rejected fail-closed on a non-FP64 host without fallback
  function automatic logic v32_tpl_illegal_fp64(
      input v32_tpl_word_t tpl_in,
      input logic          hw_has_fp64,
      input logic          opt_soft_fp64_en
  );
    return v32_tpl_uses_fp64(tpl_in) && !hw_has_fp64 && !opt_soft_fp64_en;
  endfunction

  // Load-time Soft-FP64 template rewrite helper for Nano profile (FP64_INSNS == 0)
  // P1 (#968): tos_pop_cnt forced to 0 so BAILOUT_HELPER flushes intact operands to [guest_sp]!
  function automatic v32_tpl_word_t v32_rewrite_tpl_soft_fp64(
      input v32_tpl_word_t tpl_in,
      input logic          hw_has_fp64,
      input logic          opt_soft_fp64_en
  );
    v32_tpl_word_t t;
    t = tpl_in;
    if (v32_tpl_uses_fp64(tpl_in) && !hw_has_fp64 && opt_soft_fp64_en) begin
      t              = '0;
      t.uop_cls      = V32_CLS_SYSTEM;
      t.uop_op       = V32_DYN_BAILOUT_HELPER;
      t.is_dyn_uop   = 1'b1;
      t.fix_imm8     = {1'b0, V32_BAIL_SOFT_FP64};
      t.tos_pop_cnt  = 3'd0;
      t.tos_push_cnt = 2'd0;
    end
    return t;
  endfunction

  /* verilator lint_on UNUSEDPARAM */
endpackage : mosaic_chimera_v32_pkg

`default_nettype wire
`endif // MOSAIC_CHIMERA_V32_PKG_SV_
