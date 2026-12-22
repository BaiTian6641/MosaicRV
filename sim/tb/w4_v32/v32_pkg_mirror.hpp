// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v32/v32_pkg_mirror.hpp
// Bit-Exact C++ Mirror of `rtl/core/chimera/mosaic_chimera_v32_pkg.sv`
// Constants, Struct Packers, and Config-Stream CRC-32C Helpers.
// ============================================================================

#ifndef MOSAIC_V32_PKG_MIRROR_HPP_
#define MOSAIC_V32_PKG_MIRROR_HPP_

#include <cstdint>
#include <vector>

#include "v32_test_vectors.hpp"

namespace v32_tb {

inline constexpr uint32_t V32_PACK_MAGIC        = 0x32335043U; // "CP32" LE
inline constexpr uint16_t V32_SCHEMA_VER        = 0x0302U;
inline constexpr uint8_t  V32_PACK_ID_NATIVE    = 0x00U;
inline constexpr uint32_t V32_CRC32C_INIT       = 0xFFFFFFFFU;

inline constexpr uint8_t  V32_PRIV_U            = 0U;
inline constexpr uint8_t  V32_PRIV_S            = 1U;
inline constexpr uint8_t  V32_PRIV_RSVD         = 2U;
inline constexpr uint8_t  V32_PRIV_M            = 3U;

// isa_class_flags bit positions
inline constexpr uint8_t  V32_ISA_VAR_LEN       = (1U << 0);
inline constexpr uint8_t  V32_ISA_BIG_ENDIAN    = (1U << 1);
inline constexpr uint8_t  V32_ISA_SRAT_TOS_EN   = (1U << 2);
inline constexpr uint8_t  V32_ISA_DELAY_SLOT    = (1U << 3);
inline constexpr uint8_t  V32_ISA_PRED_SHIFT    = (1U << 4);
inline constexpr uint8_t  V32_ISA_ZTSO_DEFAULT  = (1U << 5);
inline constexpr uint8_t  V32_ISA_ADDR32_WRAP   = (1U << 6);
inline constexpr uint8_t  V32_ISA_LINMEM_REQ    = (1U << 7);

// Capability bits
inline constexpr uint32_t V32_CAP_64B_GPR       = (1U << 0);
inline constexpr uint32_t V32_CAP_FP32          = (1U << 1);
inline constexpr uint32_t V32_CAP_FP64          = (1U << 2);
inline constexpr uint32_t V32_CAP_FP80          = (1U << 3);
inline constexpr uint32_t V32_CAP_VEC128        = (1U << 4);
inline constexpr uint32_t V32_CAP_DUAL_FLAGS    = (1U << 5);
inline constexpr uint32_t V32_CAP_PTW2_GUEST    = (1U << 6);
inline constexpr uint32_t V32_CAP_MICRO_IC      = (1U << 7);
inline constexpr uint32_t V32_CAP_HOOK_PATCH    = (1U << 8);

// v32_cfg_op_e
enum CfgOp : uint8_t {
  V32_CFG_HDR_WORD     = 0,
  V32_CFG_TIER0_LUT    = 1,
  V32_CFG_TIER1_CAM_LO = 2,
  V32_CFG_TIER1_CAM_HI = 3,
  V32_CFG_FMT_LO       = 4,
  V32_CFG_FMT_HI       = 5,
  V32_CFG_REG_MAP      = 6,
  V32_CFG_LEN_LUT      = 7,
  V32_CFG_AUX_LEN_TBL  = 8,
  V32_CFG_PFX_LUT      = 9,
  V32_CFG_TPL_SRAM     = 10,
  V32_CFG_TAG_IC_CSR   = 11,
  V32_CFG_HOOK_LO      = 12,
  V32_CFG_HOOK_PC_LO   = 13,
  V32_CFG_HOOK_PC_HI   = 14,
  V32_CFG_HOOK_CTRL    = 15,
  V32_CFG_HOOK_MILLI   = 16,
};

// V32_CFG_TAG_IC_CSR sub-indices
inline constexpr uint16_t V32_TIC_TAG_CFG0     = 0;
inline constexpr uint16_t V32_TIC_TAG_CFG1     = 1;
inline constexpr uint16_t V32_TIC_TAG_CFG2     = 2;
inline constexpr uint16_t V32_TIC_TAG_CFG3     = 3;
inline constexpr uint16_t V32_TIC_OBJ_CFG      = 4;
inline constexpr uint16_t V32_TIC_HELPER_BASE  = 5;
inline constexpr uint16_t V32_TIC_SP_BOUND     = 6;
inline constexpr uint16_t V32_TIC_MODE_DEF     = 7;
inline constexpr uint16_t V32_TIC_MAP_TPL_BASE = 8;
inline constexpr uint16_t V32_TIC_MILLI_BASE   = 9;

// v32_xcmd_op_e
enum XcmdOp : uint8_t {
  V32_XCMD_QUERY      = 0,
  V32_XCMD_STAGE      = 1,
  V32_XCMD_VALIDATE   = 2,
  V32_XCMD_ACTIVATE   = 3,
  V32_XCMD_ENTER      = 4,
  V32_XCMD_LEAVE      = 5,
  V32_XCMD_INVALIDATE = 6,
  V32_XCMD_LOCK_PATCH = 7,
};

// v32_hook_act_e
enum HookAct : uint8_t {
  V32_HOOK_ACT_NONE         = 0,
  V32_HOOK_ACT_INLINE_UCODE = 1,
  V32_HOOK_ACT_MILLI_TRAP   = 2,
  V32_HOOK_ACT_RSVD         = 3,
};

// Boundary modes (matches mosaic_chimera_v32_pkg.sv:286-289)
inline constexpr uint8_t V32_MODE_FIXED32    = 0U;
inline constexpr uint8_t V32_MODE_FIXED16    = 1U;
inline constexpr uint8_t V32_MODE_VAR_LUT    = 2U;
inline constexpr uint8_t V32_MODE_FIXED32_BE = 3U;

// v32_len_class_e
enum LenClass : uint8_t {
  V32_LEN_FIXED        = 0,
  V32_LEN_PFX          = 1,
  V32_LEN_AUX_MOD      = 2,
  V32_LEN_VARINT_1     = 3,
  V32_LEN_VARINT_2     = 4,
  V32_LEN_FIXED_OPSIZE = 5,
  V32_LEN_HALFWORD_ESC = 6,
  V32_LEN_TRAP_1B      = 7,
};

// v32_op_stream_e
enum OpStreamMode : uint8_t {
  V32_OP_STREAM_BITFIELD_SEGS = 0,
  V32_OP_STREAM_AUX_2STG      = 1,
  V32_OP_STREAM_VARINT_1      = 2,
  V32_OP_STREAM_VARINT_2      = 3,
  V32_OP_STREAM_MOD_IMM_ROT   = 4,
  V32_OP_STREAM_OP_MINUS_BASE = 5,
  V32_OP_STREAM_LE_BYTES      = 6,
  V32_OP_STREAM_BE_BYTES      = 7,
  V32_OP_STREAM_DUAL_LE       = 8,
};

// v32_pc_bias_e
enum PcBiasMode : uint8_t {
  V32_PC_BIAS_NONE          = 0,
  V32_PC_BIAS_PLUS_LEN      = 1,
  V32_PC_BIAS_PLUS_2        = 2,
  V32_PC_BIAS_PLUS_4        = 3,
  V32_PC_BIAS_ALIGN4_PLUS4  = 4,
  V32_PC_BIAS_ALIGN_4K_PAGE = 5,
};

// v32_tag_mode_e
enum TagMode : uint8_t {
  V32_TAG_DISABLED        = 0,
  V32_TAG_LSB_MASK_EQ     = 1,
  V32_TAG_HI16_TAG_EQ     = 2,
  V32_TAG_HI16_NANBOX_FLT = 3,
  V32_TAG_HI32_TAG_EQ     = 4,
};

// v32_dyn_op_e
enum DynOp : uint8_t {
  V32_DYN_NOP            = 0,
  V32_DYN_TAG_CHK_UNBOX  = 1,
  V32_DYN_TAG_ALU_OVF    = 2,
  V32_DYN_TAG_REBOX      = 3,
  V32_DYN_GUARD_NONREF   = 4,
  V32_DYN_IC_PROBE_LD    = 5,
  V32_DYN_IC_PROBE_ST    = 6,
  V32_DYN_BAILOUT_HELPER = 7,
  V32_DYN_CHIMERA_RESUME = 8,
};

// Canonical bailout classes
inline constexpr uint8_t V32_BAIL_UNMAPPED        = 0;
inline constexpr uint8_t V32_BAIL_TAG_MISS        = 1;
inline constexpr uint8_t V32_BAIL_ALU_OVF         = 2;
inline constexpr uint8_t V32_BAIL_REFCOUNT_DEC    = 3;
inline constexpr uint8_t V32_BAIL_IC_MISS         = 4;
inline constexpr uint8_t V32_BAIL_SOFT_FP64       = 5;
inline constexpr uint8_t V32_BAIL_SAFEPOINT_YIELD = 6;
inline constexpr uint8_t V32_BAIL_MILLI_HOOK      = 7;

// Special host reg encodings
inline constexpr uint8_t V32_REG_ARCH_PC   = 48;
inline constexpr uint8_t V32_TOS_TOK_PUSH0 = 0x38; // 6'b111_000
inline constexpr uint8_t V32_TOS_TOK_PUSH1 = 0x39; // 6'b111_001
inline constexpr uint8_t V32_TOS_TOK_TOP0  = 0x3F; // 6'b111_111
inline constexpr uint8_t V32_TOS_TOK_TOP1  = 0x3E; // 6'b111_110

// Fault codes
inline constexpr uint8_t V32_FAULT_NONE             = 0;
inline constexpr uint8_t V32_FAULT_BAD_MAGIC        = 12;
inline constexpr uint8_t V32_FAULT_BAD_CRC          = 13;
inline constexpr uint8_t V32_FAULT_CAPS_MISMATCH    = 14;
inline constexpr uint8_t V32_FAULT_PRIV_DENIED      = 15;
inline constexpr uint8_t V32_FAULT_BAD_STATE        = 16;
inline constexpr uint8_t V32_FAULT_INTEGRITY_TOCTOU = 17;
inline constexpr uint8_t V32_FAULT_LOCKED           = 18;
inline constexpr uint8_t V32_FAULT_UNWRITTEN_ENTRY  = 19;
inline constexpr uint8_t V32_FAULT_STACK_OVF        = 24;
inline constexpr uint8_t V32_FAULT_STACK_UDF        = 25;
inline constexpr uint8_t V32_FAULT_RT_DYN_VIOLATION = 26;
inline constexpr uint8_t V32_FAULT_REGMAP_X0_ALIAS  = 27;

// Matches mosaic_chimera_v32_pkg::v32_crc32c_word32 / word64 / cfg_step exactly!
inline uint32_t v32_crc32c_word32(uint32_t crc, uint32_t data_w) {
  for (int i = 0; i < 4; ++i) {
    crc = crc32c_update_byte(crc, static_cast<uint8_t>((data_w >> (8 * i)) & 0xFFU));
  }
  return crc;
}

inline uint32_t v32_crc32c_word64(uint32_t crc, uint64_t data_w) {
  for (int i = 0; i < 8; ++i) {
    crc = crc32c_update_byte(crc, static_cast<uint8_t>((data_w >> (8 * i)) & 0xFFU));
  }
  return crc;
}

inline uint32_t v32_crc32c_cfg_step(uint32_t crc, uint8_t op, uint16_t idx, uint64_t data) {
  crc = crc32c_update_byte(crc, static_cast<uint8_t>(op & 0x1FU));
  crc = crc32c_update_byte(crc, static_cast<uint8_t>(idx & 0xFFU));
  crc = crc32c_update_byte(crc, static_cast<uint8_t>((idx >> 8) & 0x07U));
  crc = v32_crc32c_word64(crc, data);
  return crc;
}

// Pack v32_hook_ctrl_word_t
inline uint64_t pack_hook_ctrl(uint8_t priv_mask, uint8_t mode_mask, uint16_t tpl_base,
                               uint8_t uop_cnt_m1, uint8_t action, bool pc_guard_en,
                               bool valid, uint32_t milli_pc_lo = 0) {
  uint64_t w = 0;
  w |= static_cast<uint64_t>(priv_mask & 0xFU) << 0;
  w |= static_cast<uint64_t>(mode_mask & 0x3U) << 4;
  w |= static_cast<uint64_t>(tpl_base & 0x7FFU) << 6;
  w |= static_cast<uint64_t>(uop_cnt_m1 & 0x7U) << 17;
  w |= static_cast<uint64_t>(action & 0x3U) << 20;
  w |= static_cast<uint64_t>(pc_guard_en ? 1U : 0U) << 22;
  w |= static_cast<uint64_t>(valid ? 1U : 0U) << 23;
  w |= static_cast<uint64_t>(milli_pc_lo) << 32;
  return w;
}

// Pack v32_tpl_word_t (exact bit positions from mosaic_chimera_v32_pkg.sv:448-473)
struct TplFields {
  uint8_t uop_cls      = 0;
  uint8_t uop_op       = 0;
  uint8_t rd_src       = 0;
  uint8_t rs1_src      = 0;
  uint8_t rs2_src      = 0;
  uint8_t imm_sel      = 0;
  uint8_t dom          = 0;
  uint8_t flag_or_tcfg = 0;
  bool    is_fp64_req  = false;
  bool    wr_aux6      = false;
  bool    rd_aux6      = false;
  bool    is_amo       = false;
  bool    is_linmem    = false;
  bool    ztso         = false;
  bool    use_imm      = false;
  bool    wr_rd        = false;
  bool    reg_ctx_sel  = false;
  uint8_t tos_pop_cnt  = 0;
  uint8_t tos_push_cnt = 0;
  bool    is_dyn_uop   = false;
  uint8_t fix_a        = 0;
  uint8_t fix_b        = 0;
  uint8_t fix_imm8     = 0;
  uint8_t msz_or_subop = 0;
};

inline uint64_t pack_tpl_v32(const TplFields& f) {
  uint64_t w = 0;
  w |= static_cast<uint64_t>(f.uop_cls & 0x7U) << 0;
  w |= static_cast<uint64_t>(f.uop_op & 0x3FU) << 3;
  w |= static_cast<uint64_t>(f.rd_src & 0x7U) << 9;
  w |= static_cast<uint64_t>(f.rs1_src & 0x7U) << 12;
  w |= static_cast<uint64_t>(f.rs2_src & 0x7U) << 15;
  w |= static_cast<uint64_t>(f.imm_sel & 0x7U) << 18;
  w |= static_cast<uint64_t>(f.dom & 0x3U) << 21;
  w |= static_cast<uint64_t>(f.flag_or_tcfg & 0x3U) << 23;
  w |= static_cast<uint64_t>(f.is_fp64_req ? 1U : 0U) << 25;
  w |= static_cast<uint64_t>(f.wr_aux6 ? 1U : 0U) << 26;
  w |= static_cast<uint64_t>(f.rd_aux6 ? 1U : 0U) << 27;
  w |= static_cast<uint64_t>(f.is_amo ? 1U : 0U) << 28;
  w |= static_cast<uint64_t>(f.is_linmem ? 1U : 0U) << 29;
  w |= static_cast<uint64_t>(f.ztso ? 1U : 0U) << 30;
  w |= static_cast<uint64_t>(f.use_imm ? 1U : 0U) << 31;
  w |= static_cast<uint64_t>(f.wr_rd ? 1U : 0U) << 32;
  w |= static_cast<uint64_t>(f.reg_ctx_sel ? 1U : 0U) << 33;
  w |= static_cast<uint64_t>(f.tos_pop_cnt & 0x7U) << 34;
  w |= static_cast<uint64_t>(f.tos_push_cnt & 0x3U) << 37;
  w |= static_cast<uint64_t>(f.is_dyn_uop ? 1U : 0U) << 39;
  w |= static_cast<uint64_t>(f.fix_a & 0x3FU) << 40;
  w |= static_cast<uint64_t>(f.fix_b & 0x3FU) << 46;
  w |= static_cast<uint64_t>(f.fix_imm8) << 52;
  w |= static_cast<uint64_t>(f.msz_or_subop & 0xFU) << 60;
  return w;
}

inline uint16_t pack_tier0_v32(bool valid, bool use_cam, uint8_t uop_cnt_or_mode,
                               uint8_t fmt_id, uint8_t tpl_base_lo) {
  return static_cast<uint16_t>(
      ((valid ? 1U : 0U) << 15) |
      ((use_cam ? 1U : 0U) << 14) |
      ((uop_cnt_or_mode & 0x7U) << 11) |
      ((fmt_id & 0xFU) << 7) |
      (tpl_base_lo & 0x7FU));
}

inline uint8_t pack_regmap_v32(bool mem_spill_slot, bool zero_sink, uint8_t host_reg) {
  return static_cast<uint8_t>(
      ((mem_spill_slot ? 1U : 0U) << 7) |
      ((zero_sink ? 1U : 0U) << 6) |
      (host_reg & 0x3FU));
}

inline uint64_t pack_tag_cfg_v32(uint8_t tag_mode, uint8_t payload_shift, bool payload_w32,
                                 uint8_t bail_class, uint16_t mask16, uint16_t pat16,
                                 uint16_t refcnt_mask16) {
  uint64_t w = 0;
  w |= static_cast<uint64_t>(tag_mode & 0x7U) << 0;
  w |= static_cast<uint64_t>(payload_shift & 0x1FU) << 3;
  w |= static_cast<uint64_t>(payload_w32 ? 1U : 0U) << 8;
  w |= static_cast<uint64_t>(bail_class & 0x7FU) << 9;
  w |= static_cast<uint64_t>(mask16) << 16;
  w |= static_cast<uint64_t>(pat16) << 32;
  w |= static_cast<uint64_t>(refcnt_mask16) << 48;
  return w;
}

inline uint64_t pack_obj_cfg_v32(uint8_t shape_ptr_off, bool shape_word_sz,
                                 uint8_t inline_prop_base_off, uint8_t prop_stride_shift,
                                 uint8_t obj_ptr_tag_cfg_id, uint8_t ic_miss_bail_class) {
  uint64_t w = 0;
  w |= static_cast<uint64_t>(shape_ptr_off & 0x3FU) << 0;
  w |= static_cast<uint64_t>(shape_word_sz ? 1U : 0U) << 6;
  w |= static_cast<uint64_t>(inline_prop_base_off & 0x7FU) << 7;
  w |= static_cast<uint64_t>(prop_stride_shift & 0x3U) << 14;
  w |= static_cast<uint64_t>(obj_ptr_tag_cfg_id & 0x3U) << 16;
  w |= static_cast<uint64_t>(ic_miss_bail_class & 0x7FU) << 18;
  return w;
}

inline uint64_t pack_ic_fill_v32(uint16_t guest_pc_hash, uint32_t shape_id,
                                 uint16_t key_atom, uint16_t slot_idx, uint8_t flags) {
  uint64_t w = 0;
  w |= static_cast<uint64_t>(flags & 0xFU) << 0;
  w |= static_cast<uint64_t>(slot_idx & 0xFFFU) << 4;
  w |= static_cast<uint64_t>(key_atom) << 16;
  w |= static_cast<uint64_t>(shape_id & 0x3FFFFFU) << 32;
  w |= static_cast<uint64_t>(guest_pc_hash & 0x3FFU) << 54;
  return w;
}

inline uint16_t pack_imm_seg(uint8_t bit_pos, uint8_t len, bool xnor_sign) {
  return static_cast<uint16_t>(
      ((bit_pos & 0x3FU) << 5) |
      ((len & 0xFU) << 1) |
      (xnor_sign ? 1U : 0U));
}

inline uint8_t pack_reg_desc(uint8_t bit_pos, bool width_m1) {
  return static_cast<uint8_t>(((bit_pos & 0x1FU) << 1) | (width_m1 ? 1U : 0U));
}

struct Fmt96 {
  uint64_t lo = 0;
  uint32_t hi = 0;
};

inline Fmt96 pack_fmt_v32(uint8_t rd_desc, uint8_t rs1_desc, uint8_t rs2_desc,
                          uint8_t rd_ext, uint8_t rs1_ext, uint8_t rs2_ext,
                          uint16_t seg0, uint16_t seg1, uint16_t seg2, uint16_t seg3,
                          uint8_t sext_bit, uint8_t scale_lshift, uint8_t pc_bias,
                          uint8_t op_stream_mode, uint16_t aux_param12) {
  Fmt96 out{};
  // Low 64 bits: [5:0] rd, [11:6] rs1, [17:12] rs2, [19:18] rd_ext, [21:20] rs1_ext,
  //              [23:22] rs2_ext, [34:24] seg0, [45:35] seg1, [56:46] seg2, [63:57] seg3[6:0]
  out.lo |= static_cast<uint64_t>(rd_desc & 0x3FU) << 0;
  out.lo |= static_cast<uint64_t>(rs1_desc & 0x3FU) << 6;
  out.lo |= static_cast<uint64_t>(rs2_desc & 0x3FU) << 12;
  out.lo |= static_cast<uint64_t>(rd_ext & 0x3U) << 18;
  out.lo |= static_cast<uint64_t>(rs1_ext & 0x3U) << 20;
  out.lo |= static_cast<uint64_t>(rs2_ext & 0x3U) << 22;
  out.lo |= static_cast<uint64_t>(seg0 & 0x7FFU) << 24;
  out.lo |= static_cast<uint64_t>(seg1 & 0x7FFU) << 35;
  out.lo |= static_cast<uint64_t>(seg2 & 0x7FFU) << 46;
  out.lo |= static_cast<uint64_t>(seg3 & 0x7FU) << 57;
  // High 32 bits: [3:0] seg3[10:7], [8:4] sext_bit, [12:9] scale_lshift,
  //               [15:13] pc_bias, [19:16] op_stream_mode, [31:20] aux_param12
  out.hi |= static_cast<uint32_t>((seg3 >> 7) & 0xFU) << 0;
  out.hi |= static_cast<uint32_t>(sext_bit & 0x1FU) << 4;
  out.hi |= static_cast<uint32_t>(scale_lshift & 0xFU) << 9;
  out.hi |= static_cast<uint32_t>(pc_bias & 0x7U) << 13;
  out.hi |= static_cast<uint32_t>(op_stream_mode & 0xFU) << 16;
  out.hi |= static_cast<uint32_t>(aux_param12 & 0xFFFU) << 20;
  return out;
}

struct CfgWriteCmd {
  uint8_t  op;
  uint16_t idx;
  uint64_t data;
};

// Build a complete header + config-write stream with exact Castagnoli CRC-32C!
// Header Word 0: {isa_class_flags[7:0], pack_id[7:0], schema_ver[15:0], magic[31:0]}
// Header Word 1: {opt_fallback_flags[31:0], req_profile_flags[31:0]}
// Header Word 7: {crc32c[31:0], reserved_zero[31:0]}
inline uint64_t make_hdr_w0(uint8_t pack_id, uint8_t isa_class_flags,
                            uint32_t magic = V32_PACK_MAGIC,
                            uint16_t schema_ver = V32_SCHEMA_VER) {
  return static_cast<uint64_t>(magic) |
         (static_cast<uint64_t>(schema_ver) << 32) |
         (static_cast<uint64_t>(pack_id) << 48) |
         (static_cast<uint64_t>(isa_class_flags) << 56);
}

inline uint64_t make_hdr_w1(uint32_t req_profile_flags, uint32_t opt_fallback_flags) {
  return static_cast<uint64_t>(req_profile_flags) |
         (static_cast<uint64_t>(opt_fallback_flags) << 32);
}

} // namespace v32_tb

#endif // MOSAIC_V32_PKG_MIRROR_HPP_
