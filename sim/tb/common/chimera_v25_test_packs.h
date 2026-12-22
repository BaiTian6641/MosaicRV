// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 17 — Shared R01 Signed Personality Pack Definitions & Programs
// (`sim/tb/common/chimera_v25_test_packs.h`)
// ============================================================================
// Strictly R01-compliant, self-contained pack images for live Verilator
// `Vmosaic_chimera_v25_fe` hot-load, live personality switching, and 4-slice
// Pod high-concurrency verification:
//   1. `wasm_pack`   (mode_key=0x01, stack_rat=1, linmem_guard=1, ztso=0)
//   2. `ebpf_pack`   (mode_key=0x02, stack_rat=0, linmem_guard=1, ztso=0)
//   3. `dbt_pack`    (mode_key=0x04, stack_rat=0, linmem_guard=1, ztso=1)
//   4. `vecdsp_pack` (mode_key=0x05, stack_rat=0, linmem_guard=1, ztso=0,
//                     32B vector MSZ_32B + decoupled aux + CMP #0 + Bcc fuse)
// ============================================================================
#pragma once

#include <cstdint>
#include <vector>

namespace chimera_v25_packs {

struct LutEntry { uint16_t idx; uint64_t sw0; uint64_t sw1; uint64_t sw2; };
struct TplEntry { uint16_t idx; uint64_t word; };

struct PackImage {
  const char* name;
  uint8_t  mode_val;
  uint32_t pack_hash;
  uint32_t req_ztso;
  uint32_t req_stack_rat;
  uint64_t sw0;
  uint64_t sw1;
  uint64_t sw2;
  uint64_t sw3;
  uint64_t lut_ctrl;
  std::vector<LutEntry> luts;
  std::vector<uint64_t> pvm;
  std::vector<TplEntry> tpls;
};

inline constexpr uint64_t MakeLutCtrl(uint8_t mode_val, uint8_t shift = 0,
                                      uint8_t mask = 0xFFu, uint8_t mode_mask = 0xFFu) {
  return 1ULL | (uint64_t(shift & 0x3Fu) << 1) | (uint64_t(mask) << 7) |
         (uint64_t(mode_val) << 15) | (uint64_t(mode_mask) << 23);
}

inline constexpr uint64_t PackTpl(uint64_t kind, uint64_t dom, uint64_t pop, uint64_t push,
                                  uint64_t use_imm, uint64_t waux, uint64_t raux,
                                  uint64_t op, uint64_t aux_ctrl,
                                  uint64_t aux_ext = 0, uint64_t aux_ext_en = 0) {
  return (kind & 0xFu) | ((dom & 3u) << 4) | ((pop & 3u) << 6) | ((push & 1u) << 8) |
         ((use_imm & 1u) << 10) | ((waux & 1u) << 11) | ((raux & 1u) << 12) |
         ((op & 0x3Fu) << 16) | ((aux_ctrl & 7u) << 22) |
         ((aux_ext & 7u) << 28) | ((aux_ext_en & 1u) << 31);
}

inline constexpr uint64_t Desc16(uint32_t off, uint32_t wid, uint32_t tgt, uint32_t sext = 0) {
  return (off & 0x3Fu) | ((wid & 0x1Fu) << 6) | ((sext & 1u) << 11) |
         ((tgt & 3u) << 12) | (((wid >> 5) & 1u) << 14) | (((off >> 6) & 1u) << 15);
}

// ----------------------------------------------------------------------------
// Pack 1: WebAssembly (`wasm_core_v1` core R01 pack, mode=0x01, stack_rat=1)
// ----------------------------------------------------------------------------
inline PackImage MakeWasmPack() {
  PackImage p;
  p.name          = "wasm_core_v1";
  p.mode_val      = 0x01u;
  p.pack_hash     = 0xD955A8E8u;
  p.req_ztso      = 0u;
  p.req_stack_rat = 1u;
  p.sw0           = (uint64_t(p.pack_hash) << 32) | p.pack_hash;
  // Clear CAP_ZTSO (bit 8) so dynamic Ztso=0 for Wasm while preserving Stack-RAT + LinMem Guard
  p.sw1           = (0x000FFE00ULL << 32) | 0x43484D34ULL;
  p.sw2           = (0x0020ULL << 48) | (0x00C8ULL << 32) | (0x003CULL << 16) | 0x0020ULL;
  p.sw3           = 0x000000000000000EULL;  // v2_emit=1, linmem_guard=1, stack_rat=1, ztso=0
  p.lut_ctrl      = MakeLutCtrl(p.mode_val);
  p.luts = {
    {0x01u, 0x0000000000E00043ULL, 0x0000000000000000ULL, 0x0000000000000101ULL},  // nop
    {0x1Au, 0x0000000000E00343ULL, 0x0000000000000000ULL, 0x000000000000010DULL},  // drop
    {0x20u, 0x0000000000E2B3C3ULL, 0x0000000000000000ULL, 0x000000000000010FULL},  // local.get
    {0x21u, 0x0000000000E2B403ULL, 0x0000000000000000ULL, 0x0000000000090110ULL},  // local.set
    {0x22u, 0x0000000000E2B443ULL, 0x0000000000000000ULL, 0x0000000000090111ULL},  // local.tee
    {0x28u, 0x0000000000E51503ULL, 0x0000000000000000ULL, 0x0000000000020114ULL},  // i32.load
    {0x36u, 0x0000000000E51783ULL, 0x0000000000000000ULL, 0x000000000002011EULL},  // i32.store
    {0x41u, 0x0000000000E31983ULL, 0x0000000000000000ULL, 0x0000000000000126ULL},  // i32.const
    {0x46u, 0x0000000000E00AC3ULL, 0x0000000000000000ULL, 0x000000000000012BULL},  // i32.eq
    {0x47u, 0x0000000000E00B03ULL, 0x0000000000000000ULL, 0x000000000000012CULL},  // i32.ne
    {0x6Au, 0x0000000000E003C3ULL, 0x0000000000000000ULL, 0x000000000000014FULL},  // i32.add
    {0x6Bu, 0x0000000000E00403ULL, 0x0000000000000000ULL, 0x0000000000000150ULL},  // i32.sub
    {0x6Cu, 0x0000000000E00443ULL, 0x0000000000000000ULL, 0x0000000000000151ULL},  // i32.mul
    {0x71u, 0x0000000000E00583ULL, 0x0000000000000000ULL, 0x0000000000000156ULL},  // i32.and
    {0x72u, 0x0000000000E005C3ULL, 0x0000000000000000ULL, 0x0000000000000157ULL},  // i32.or
    {0x73u, 0x0000000000E00603ULL, 0x0000000000000000ULL, 0x0000000000000158ULL},  // i32.xor
  };
  p.pvm = {
    0x0000000000108000ULL, 0x000000FD00300004ULL, 0x0000000004100005ULL, 0x00000BFD00300004ULL,
    0x0000000008100005ULL, 0x0000000001000009ULL, 0x0000000002000001ULL, 0x000000000080002AULL,
    0x000000000080001AULL, 0x000301AD00100036ULL, 0x0000000000100007ULL, 0x0000000000000008ULL,
    0x0000000002000001ULL, 0x000000000080002AULL, 0x000000000080001AULL, 0x000301AE00100036ULL,
    0x0000000000100007ULL, 0x0000000000000008ULL, 0x000000000090000AULL, 0x0000000000100007ULL,
    0x0000000000000008ULL, 0x000000000080000AULL, 0x0000000000100007ULL, 0x0000000000000008ULL,
    0x000000000090000AULL, 0x0000000000100007ULL, 0x0000000000000008ULL, 0x0000000000B0000AULL,
    0x0000000000100007ULL, 0x0000000000000008ULL, 0x0000000000010000ULL, 0x0000000004000001ULL,
    0x0000000000000006ULL, 0x0000000000100007ULL, 0x0000000000000008ULL, 0x0000000000020000ULL,
    0x0000000008000001ULL, 0x0000000000000006ULL, 0x0000000000100007ULL, 0x0000000000000008ULL,
    0x000000000080002AULL, 0x000000000080001AULL, 0x0000000000100007ULL, 0x0000000000000008ULL,
    0x0000000000004000ULL, 0x0000000001000001ULL, 0x0000000000000006ULL, 0x0000000000100007ULL,
    0x0000000000000008ULL, 0x000000000080000AULL, 0x0000000000100007ULL, 0x0000000000000008ULL,
    0x000000000080002AULL, 0x000000000080001AULL, 0x0000000000100007ULL, 0x0000000000000008ULL,
    0x000000000080000AULL, 0x0000000001000001ULL, 0x0000000000100007ULL, 0x0000000000000008ULL,
  };
  p.tpls = {
    {1u,  0x0000000000000000ULL},  // nop
    {13u, 0x0000000000000005ULL},  // drop
    {15u, 0x0000000000000001ULL},  // local.get
    {16u, 0x0000000000000002ULL},  // local.set
    {17u, 0x0000000000000003ULL},  // local.tee
    {20u, 0x000000000082814AULL},  // i32.load
    {30u, 0x000000000092008BULL},  // i32.store
    {38u, 0x00000000000F4504ULL},  // i32.const
    {43u, 0x00000000003C6186ULL},  // i32.eq
    {44u, 0x00000000003D6186ULL},  // i32.ne
    {79u, 0x00000000000A4186ULL},  // i32.add
    {80u, 0x00000000000B4186ULL},  // i32.sub
    {81u, 0x0000000000004187ULL},  // i32.mul
    {86u, 0x0000000000094186ULL},  // i32.and
    {87u, 0x0000000000084186ULL},  // i32.or
    {88u, 0x0000000000054186ULL},  // i32.xor
  };
  return p;
}

// ----------------------------------------------------------------------------
// Pack 2: RFC 9669 eBPF (`ebpf_core_v1`, mode=0x02, stack_rat=0, ztso=0)
// ----------------------------------------------------------------------------
inline PackImage MakeEbpfPack() {
  PackImage p;
  p.name          = "ebpf_core_v1";
  p.mode_val      = 0x02u;
  p.pack_hash     = 0x0FEEE733u;
  p.req_ztso      = 0u;
  p.req_stack_rat = 0u;
  p.sw0           = 0x0FEEE7330FEEE733ULL;
  p.sw1           = 0x00049A0043484D34ULL;
  p.sw2           = 0x0010003D00010000ULL;
  p.sw3           = 0x000000000000000CULL;
  p.lut_ctrl      = 0x000000007F817F81ULL;
  p.luts = {
    {7u,   0x0000000000E00011ULL, 0x0000000058200208ULL, 0x0000000000000100ULL},  // ADD64_IMM
    {15u,  0x0000000000E00051ULL, 0x0000000000000208ULL, 0x0000000000000101ULL},  // ADD64_REG
    {23u,  0x0000000000E00091ULL, 0x0000000058200208ULL, 0x0000000000000102ULL},  // SUB64_IMM
    {31u,  0x0000000000E000D1ULL, 0x0000000000000208ULL, 0x0000000000000103ULL},  // SUB64_REG
    {183u, 0x0000000000E00511ULL, 0x0000000058200208ULL, 0x0000000000000114ULL},  // MOV64_IMM
    {191u, 0x0000000000E00551ULL, 0x0000000000000208ULL, 0x0000000000000115ULL},  // MOV64_REG
    {113u, 0x0000000000E00911ULL, 0x000000001C100208ULL, 0x0000000000020124ULL},  // LDX_B
    {105u, 0x0000000000E00951ULL, 0x000000001C100208ULL, 0x0000000000020125ULL},  // LDX_H
    {97u,  0x0000000000E00991ULL, 0x000000001C100208ULL, 0x0000000000020126ULL},  // LDX_W
    {121u, 0x0000000000E009D1ULL, 0x000000001C100208ULL, 0x0000000000020127ULL},  // LDX_DW
    {21u,  0x0000000000E00BD1ULL, 0x0000000058200208ULL, 0x000000000001012FULL},  // JEQ_IMM
    {85u,  0x0000000000E00C51ULL, 0x0000000058200208ULL, 0x0000000000010131ULL},  // JNE_IMM
    {149u, 0x0000000000E00F11ULL, 0x0000000000000208ULL, 0x000000000001013CULL},  // EXIT
  };
  p.pvm = {0x0000000001000009ULL};
  p.tpls = {
    {0u,  0x0000000000008506ULL}, {1u,  0x0000000000008106ULL},
    {2u,  0x0000000000018506ULL}, {3u,  0x0000000000018106ULL},
    {20u, 0x00000000000F8506ULL}, {21u, 0x00000000000F8106ULL},
    {36u, 0x000000000000010AULL}, {37u, 0x000000000041010AULL},
    {38u, 0x000000000082010AULL}, {39u, 0x0000000000C3010AULL},
    {47u, 0x000000000041840DULL}, {49u, 0x000000000082840DULL},
    {60u, 0x000000000003800DULL},
  };
  return p;
}

// ----------------------------------------------------------------------------
// Pack 3: DBT-TSO Assist (`dbt_tso_assist_v1`, mode=0x04, stack_rat=0, ztso=1)
// ----------------------------------------------------------------------------
inline PackImage MakeDbtPack() {
  PackImage p;
  p.name          = "dbt_tso_assist_v1";
  p.mode_val      = 0x04u;
  p.pack_hash     = 0xF12BB9DBu;
  p.req_ztso      = 1u;
  p.req_stack_rat = 0u;
  p.sw0           = 0xF12BB9DBF12BB9DBULL;
  p.sw1           = 0x00069B0043484D34ULL;
  p.sw2           = 0x0010002000010000ULL;
  p.sw3           = 0x000000000000000DULL;
  p.lut_ctrl      = 0x000000007F827F81ULL;
  p.luts = {
    {1u,  0x0000000000E00011ULL, 0x0000000058200588ULL, 0x0000000000000100ULL},  // MOVI
    {2u,  0x0000000000E00051ULL, 0x0000000058200588ULL, 0x0000000000000101ULL},  // ADD
    {16u, 0x0000000000E00351ULL, 0x0000000058200588ULL, 0x000000000000010DULL},  // ADD_FLAGS
    {18u, 0x0000000000E003D1ULL, 0x0000000058200588ULL, 0x000000000000010FULL},  // SUB_FLAGS
    {21u, 0x0000000000E00491ULL, 0x0000000058200588ULL, 0x0000000000000112ULL},  // ADC_FLAGS
    {35u, 0x0000000000E00611ULL, 0x0000000058200588ULL, 0x0000000000020118ULL},  // LD_TSO64
    {38u, 0x0000000000E006D1ULL, 0x0000000058200588ULL, 0x000000000002011BULL},  // ST_TSO64
    {40u, 0x0000000000E00711ULL, 0x0000000058200588ULL, 0x000000000002011CULL},  // CAS_TSO32
    {48u, 0x0000000000E00791ULL, 0x0000000058200588ULL, 0x000000000001011EULL},  // JNZ_AUX6
    {63u, 0x0000000000E007D1ULL, 0x0000000058200588ULL, 0x000000000001011FULL},  // TB_EXIT
  };
  p.pvm = {0x0000000001000009ULL};
  p.tpls = {
    {0u,  0x00000000000F0506ULL}, {1u,  0x0000000000000106ULL},
    {13u, 0x0000000000000906ULL}, {15u, 0x0000000000010906ULL},
    {18u, 0x0000000000001906ULL}, {24u, 0x0000000002C3410AULL},
    {27u, 0x0000000002CB800BULL}, {28u, 0x000000000286C10CULL},
    {30u, 0x0000000001C2140DULL}, {31u, 0x000000000003040DULL},
  };
  return p;
}

// ----------------------------------------------------------------------------
// Pack 4: Custom Vector/DSP Pack (`custom_vecdsp_v1`, mode=0x05, ztso=0)
// Exercises Wave 16D decoupled MSZ_32B(5) + scaled-index aux(6) + CMP #0 + Bcc
// ----------------------------------------------------------------------------
inline PackImage MakeVecDspPack() {
  PackImage p;
  p.name          = "custom_vecdsp_v1";
  p.mode_val      = 0x05u;
  p.pack_hash     = 0xC025D504u;
  p.req_ztso      = 0u;
  p.req_stack_rat = 0u;
  p.sw0           = (uint64_t(p.pack_hash) << 32) | p.pack_hash;
  p.sw1           = (0x00008000ULL << 32) | 0x43484D34ULL;  // CAP_LINMEM_GUARD
  p.sw2           = (64ULL << 48) | (64ULL << 32) | (64ULL << 16) | 16ULL;
  p.sw3           = 0x000000000000000CULL;  // v2_emit=1, linmem_guard=1, stack_rat=0, ztso=0
  p.lut_ctrl      = MakeLutCtrl(p.mode_val);
  auto mk_lut = [](uint16_t opc, uint8_t tpl, uint64_t d0, uint64_t d1) -> LutEntry {
    return LutEntry{opc, 1ULL | (4ULL << 1) | (uint64_t(tpl) << 6), d0 | (d1 << 16), 0ULL};
  };
  p.luts = {
    mk_lut(0x11u, 1u, Desc16(8, 8, 0),  Desc16(16, 16, 1)),  // VLOAD_32B (MSZ_32B=5, aux=6)
    mk_lut(0x22u, 2u, Desc16(8, 16, 0), Desc16(24, 8, 1)),   // CMP_IMM (wr_aux6=1)
    mk_lut(0x33u, 3u, Desc16(8, 8, 0),  Desc16(16, 16, 1)),  // BCC_AUX (rd_aux6=1)
    mk_lut(0x44u, 4u, Desc16(8, 16, 0), Desc16(24, 8, 1)),   // VMAC_ACC (DOM_VEC)
  };
  p.pvm = {0x0000000001000009ULL};
  p.tpls = {
    {1u, PackTpl(10, 2, 0, 1, 0, 0, 0, 0, /*msz=*/5, /*aux_ext=*/6, /*aux_ext_en=*/1)},
    {2u, PackTpl(6,  0, 0, 0, 1, 1, 0, 1, 0)},
    {3u, PackTpl(13, 0, 0, 0, 1, 0, 1, 0, 2)},
    {4u, PackTpl(6,  2, 0, 1, 0, 0, 0, 5, 0)},
  };
  return p;
}

// Guest test programs (strictly matching Pack 1..4 encodings)
inline const std::vector<uint8_t> kXdpProg = {
  0x69, 0x12, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x55, 0x02, 0x06, 0x00, 0x00, 0x08, 0x00, 0x00,
  0x71, 0x13, 0x17, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x55, 0x03, 0x04, 0x00, 0x06, 0x00, 0x00, 0x00,
  0x69, 0x14, 0x24, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x55, 0x04, 0x02, 0x00, 0xBB, 0x01, 0x00, 0x00,
  0xB7, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
  0x95, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  0xB7, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
  0x95, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};
inline const std::vector<uint8_t> kXdpOobProg = {
  0x79, 0x12, 0x3C, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x95, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};
inline const std::vector<uint8_t> kPktHttps = {
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0xBB, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};
inline const std::vector<uint8_t> kPktTelnet = {
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x17, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};
inline const std::vector<uint8_t> kDbtProg = {
  0x01, 0x08, 0x00, 0x00, 0xF0, 0xFF, 0xFF, 0xFF,
  0x01, 0x09, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00,
  0x01, 0x0A, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00,
  0x01, 0x0B, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
  0x01, 0x0C, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00,
  0x01, 0x0E, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
  0x01, 0x0F, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
  0x28, 0x0D, 0x00, 0x0F, 0x00, 0x00, 0x00, 0x00,
  0x10, 0x08, 0x08, 0x0A, 0x00, 0x00, 0x00, 0x00,
  0x15, 0x09, 0x09, 0x0B, 0x00, 0x00, 0x00, 0x00,
  0x26, 0x00, 0x00, 0x08, 0x10, 0x00, 0x00, 0x00,
  0x12, 0x0C, 0x0C, 0x0E, 0x00, 0x00, 0x00, 0x00,
  0x30, 0x00, 0x00, 0x00, 0xFB, 0xFF, 0xFF, 0xFF,
  0x23, 0x0D, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00,
  0x02, 0x08, 0x08, 0x09, 0x00, 0x00, 0x00, 0x00,
  0x3F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};
inline const std::vector<uint8_t> kDbtOobProg = {
  0x26, 0x00, 0x00, 0x08, 0x10, 0x00, 0x00, 0x00,
  0x3F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};
constexpr uint64_t kGoldenDbtX8    = 0x0000000000000085ULL;
constexpr uint64_t kGoldenDbtX9    = 0x0000000000000015ULL;
constexpr uint64_t kGoldenDbtRam16 = 0x0000000000000070ULL;

// Real Wasm bytecode snippet:
//   i32.const 10; local.set 0; i32.const 32; local.get 0; i32.add; local.set 1
//   (encodes as: 41 0A | 21 00 | 41 20 | 20 00 | 6A | 21 01)
inline const std::vector<uint8_t> kWasmArithProg = {
  0x41, 0x0A, 0x21, 0x00, 0x41, 0x20, 0x20, 0x00, 0x6A, 0x21, 0x01
};

}  // namespace chimera_v25_packs
