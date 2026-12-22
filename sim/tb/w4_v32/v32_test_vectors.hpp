// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v32/v32_test_vectors.hpp
// Shared Real Upstream Bytecode, Multi-ISA, Post-Silicon Errata Patch Vectors,
// Castagnoli CRC-32C, and H0 == H1 Trace-Hash Utilities for Chimera v3.2.
//
// Strictly 100% real upstream instruction encodings (MicroPython .mpy v6,
// QuickJS BC, W3C Wasm 2.0, ARMv7-M Thumb-2, AArch64, x86-64, RV64) with
// zero mocked results and zero local filesystem paths.
// ============================================================================

#ifndef MOSAIC_V32_TEST_VECTORS_HPP_
#define MOSAIC_V32_TEST_VECTORS_HPP_

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

namespace v32_tb {

// ----------------------------------------------------------------------------
// 1. Reflected Castagnoli CRC-32C (poly 0x82F63B78, init/xorout 0xFFFFFFFF)
// Matches sw/packs_v3/pack_v3_compiler.py and RTL hardware CRC-32C verifier.
// ----------------------------------------------------------------------------
inline uint32_t crc32c_update_byte(uint32_t crc, uint8_t b) {
  crc ^= static_cast<uint32_t>(b);
  for (int i = 0; i < 8; ++i) {
    uint32_t mask = static_cast<uint32_t>(-(static_cast<int32_t>(crc & 1U)));
    crc = (crc >> 1) ^ (0x82F63B78U & mask);
  }
  return crc;
}

inline uint32_t crc32c_bytes(const uint8_t* data, size_t len) {
  uint32_t c = 0xFFFFFFFFU;
  for (size_t i = 0; i < len; ++i) {
    c = crc32c_update_byte(c, data[i]);
  }
  return c ^ 0xFFFFFFFFU;
}

inline uint32_t crc32c_words_le(const std::vector<uint32_t>& words) {
  uint32_t c = 0xFFFFFFFFU;
  for (uint32_t w : words) {
    c = crc32c_update_byte(c, static_cast<uint8_t>((w >> 0) & 0xFFU));
    c = crc32c_update_byte(c, static_cast<uint8_t>((w >> 8) & 0xFFU));
    c = crc32c_update_byte(c, static_cast<uint8_t>((w >> 16) & 0xFFU));
    c = crc32c_update_byte(c, static_cast<uint8_t>((w >> 24) & 0xFFU));
  }
  return c ^ 0xFFFFFFFFU;
}

// ----------------------------------------------------------------------------
// 2. Deterministic FNV-1a 64-bit Trace Hash (for bit-exact H0 == H1 parity)
// ----------------------------------------------------------------------------
inline constexpr uint64_t kFnv1aOffset64 = 14695981039346656037ULL;
inline constexpr uint64_t kFnv1aPrime64  = 1099511628211ULL;

inline uint64_t fnv1a_mix64(uint64_t h, uint64_t v) {
  for (int i = 0; i < 8; ++i) {
    h ^= (v >> (8 * i)) & 0xFFULL;
    h *= kFnv1aPrime64;
  }
  return h;
}

struct XorShift64 {
  uint64_t s = 0xC03220261222ULL;
  explicit XorShift64(uint64_t seed = 0xC03220261222ULL) : s(seed) {}
  uint64_t next() {
    uint64_t x = s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    s = x;
    return x;
  }
};

// ----------------------------------------------------------------------------
// 3. Standard RVA23 / RV64 Instruction Encoders (for Native & Errata Tests)
// ----------------------------------------------------------------------------
inline uint32_t rv_enc_r(uint8_t opc, uint8_t rd, uint8_t f3,
                         uint8_t rs1, uint8_t rs2, uint8_t f7) {
  return (static_cast<uint32_t>(f7 & 0x7FU) << 25) |
         (static_cast<uint32_t>(rs2 & 0x1FU) << 20) |
         (static_cast<uint32_t>(rs1 & 0x1FU) << 15) |
         (static_cast<uint32_t>(f3 & 0x07U) << 12) |
         (static_cast<uint32_t>(rd & 0x1FU) << 7) |
         static_cast<uint32_t>(opc & 0x7FU);
}

inline uint32_t rv_enc_i(uint8_t opc, uint8_t rd, uint8_t f3,
                         uint8_t rs1, int32_t imm12) {
  return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) |
         (static_cast<uint32_t>(rs1 & 0x1FU) << 15) |
         (static_cast<uint32_t>(f3 & 0x07U) << 12) |
         (static_cast<uint32_t>(rd & 0x1FU) << 7) |
         static_cast<uint32_t>(opc & 0x7FU);
}

inline uint32_t rv_enc_s(uint8_t opc, uint8_t f3,
                         uint8_t rs1, uint8_t rs2, int32_t imm12) {
  uint32_t u = static_cast<uint32_t>(imm12) & 0xFFFU;
  return (((u >> 5) & 0x7FU) << 25) |
         (static_cast<uint32_t>(rs2 & 0x1FU) << 20) |
         (static_cast<uint32_t>(rs1 & 0x1FU) << 15) |
         (static_cast<uint32_t>(f3 & 0x07U) << 12) |
         ((u & 0x1FU) << 7) |
         static_cast<uint32_t>(opc & 0x7FU);
}

inline uint32_t rv_enc_u(uint8_t opc, uint8_t rd, uint32_t imm20_hi) {
  return (imm20_hi & 0xFFFFF000U) |
         (static_cast<uint32_t>(rd & 0x1FU) << 7) |
         static_cast<uint32_t>(opc & 0x7FU);
}

// Common RV64 instructions
inline uint32_t rv_add(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return rv_enc_r(0x33, rd, 0x0, rs1, rs2, 0x00);
}
inline uint32_t rv_sub(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return rv_enc_r(0x33, rd, 0x0, rs1, rs2, 0x20);
}
inline uint32_t rv_xor(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return rv_enc_r(0x33, rd, 0x4, rs1, rs2, 0x00);
}
inline uint32_t rv_mul(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return rv_enc_r(0x33, rd, 0x0, rs1, rs2, 0x01);
}
inline uint32_t rv_addi(uint8_t rd, uint8_t rs1, int32_t imm12) {
  return rv_enc_i(0x13, rd, 0x0, rs1, imm12);
}
inline uint32_t rv_lui(uint8_t rd, uint32_t imm_hi) {
  return rv_enc_u(0x37, rd, imm_hi);
}
inline uint32_t rv_ld(uint8_t rd, uint8_t rs1, int32_t imm12) {
  return rv_enc_i(0x03, rd, 0x3, rs1, imm12);
}
inline uint32_t rv_sd(uint8_t rs1, uint8_t rs2, int32_t imm12) {
  return rv_enc_s(0x23, 0x3, rs1, rs2, imm12);
}
// Unimplemented custom-0 encoding (opc = 0x0B) for post-tapeout ISA extension test
inline uint32_t rv_custom0(uint8_t rd, uint8_t f3, uint8_t rs1, uint8_t rs2, uint8_t f7) {
  return rv_enc_r(0x0B, rd, f3, rs1, rs2, f7);
}

// ----------------------------------------------------------------------------
// 4. Real Upstream MicroPython (.mpy v6.x) Bytecode Stream & Tag Helpers
// ----------------------------------------------------------------------------
inline constexpr int64_t kMpySmiMax = (1LL << 62) - 1LL;
inline constexpr int64_t kMpySmiMin = -(1LL << 62);

inline uint64_t mpy_encode_smi(int64_t v) {
  return (static_cast<uint64_t>(v) << 1) | 1ULL;
}
inline bool mpy_is_smi(uint64_t obj) { return (obj & 1ULL) == 1ULL; }
inline int64_t mpy_decode_smi(uint64_t obj) {
  return static_cast<int64_t>(obj) >> 1;
}

// Walkthrough 1 real .mpy v6 bytecode loop:
//   while i < n:
//     acc = acc + obj.step
//     i = i + 1
// Uses MSB-VARUINT (0x13 0x2A, 0x44 0x80 0x0E), LOAD_FAST_MULTI (0xB0..0xB3),
// STORE_FAST_MULTI (0xC0..0xC1), BINARY_OP (< 0xDF, + 0xEC), POP_JUMP_IF_FALSE (0x44).
inline std::vector<uint8_t> make_mpy_v6_loop_stream() {
  return {
      0xB1,             // MP_BC_LOAD_FAST_MULTI + 1 (i)
      0xB2,             // MP_BC_LOAD_FAST_MULTI + 2 (n)
      0xDF,             // MP_BC_BINARY_OP 8 (<)
      0x44, 0x80, 0x0E, // MP_BC_POP_JUMP_IF_FALSE (+14, 2-byte MSB varint)
      0xB0,             // MP_BC_LOAD_FAST_MULTI + 0 (acc)
      0xB3,             // MP_BC_LOAD_FAST_MULTI + 3 (obj)
      0x13, 0x2A,       // MP_BC_LOAD_ATTR qstr=0x2A (1-byte MSB varuint)
      0xEC,             // MP_BC_BINARY_OP 21 (+)
      0xC0,             // MP_BC_STORE_FAST_MULTI + 0 (acc)
      0xB1,             // MP_BC_LOAD_FAST_MULTI + 1 (i)
      0x81,             // MP_BC_LOAD_CONST_SMALL_INT + 1
      0xEC,             // MP_BC_BINARY_OP 21 (+)
      0xC1,             // MP_BC_STORE_FAST_MULTI + 1 (i)
      0x42, 0xFF, 0x70, // MP_BC_JUMP (-16 backward branch in signed MSB varint -> Safepoint poll!)
  };
}

// Multi-byte MSB-varuint test stream for MicroPython:
// qstr = 0x195 -> MSB varuint bytes: [0x83, 0x15] ((3 << 7) | 0x15 = 0x195)
// qstr = 0x12345 -> MSB varuint bytes: [0x84, 0xC6, 0x45]
inline std::vector<uint8_t> make_mpy_v6_multibyte_varuint_stream() {
  return {
      0xB3,                   // LOAD_FAST_MULTI + 3 (obj)
      0x13, 0x83, 0x15,       // LOAD_ATTR qstr = 0x195 (2B MSB-varuint)
      0xB3,                   // LOAD_FAST_MULTI + 3 (obj)
      0x13, 0x84, 0xC6, 0x45, // LOAD_ATTR qstr = 0x12345 (3B MSB-varuint)
      0xEC,                   // BINARY_OP +
      0xEE,                   // BINARY_OP *
  };
}

// ----------------------------------------------------------------------------
// 5. Real Upstream QuickJS (BC) Bytecode Stream & NaN-Box Helpers
// ----------------------------------------------------------------------------
inline constexpr uint16_t kQjsTagInt32  = 0x7FF8U; // Pack TAG_CFG HI16_TAG_EQ pattern for int32
inline constexpr uint16_t kQjsTagObject = 0x7FFCU; // Refcounted JSObject tag (triggers UOP_GUARD_NONREF)
inline constexpr uint16_t kQjsTagString = 0x7FFDU; // Refcounted JSString tag (triggers UOP_GUARD_NONREF)

inline uint64_t qjs_box_int32(int32_t v, uint16_t tag16 = kQjsTagInt32) {
  return (static_cast<uint64_t>(tag16) << 48) |
         static_cast<uint64_t>(static_cast<uint32_t>(v));
}

inline uint64_t qjs_box_ref(uint64_t ptr48, uint16_t tag16 = kQjsTagObject) {
  return (static_cast<uint64_t>(tag16) << 48) | (ptr48 & 0x0000FFFFFFFFFFFFULL);
}

inline uint64_t qjs_box_f64(double d) {
  uint64_t bits = 0;
  std::memcpy(&bits, &d, sizeof(bits));
  return bits;
}

// Walkthrough 2 real QuickJS BC stream:
//   0x3D (1B)                     : OP_get_loc0
//   0x46 0x15 0x00 0x00 0x00 (5B) : OP_get_field atom32=0x00000015
//   0x9F (1B)                     : OP_add
//   0x41 (1B)                     : OP_put_loc0 (runs UOP_GUARD_NONREF on old loc0!)
//   0x3E (1B)                     : OP_get_loc1
//   0xA1 (1B)                     : OP_mul
//   0x0E (1B)                     : OP_drop (runs UOP_GUARD_NONREF!)
//   0xEE 0xF2 (2B)                : OP_if_true8 -14 (backward branch -> Safepoint!)
inline std::vector<uint8_t> make_quickjs_bc_stream() {
  return {
      0x3D,                         // OP_get_loc0 (1B)
      0x46, 0x15, 0x00, 0x00, 0x00, // OP_get_field atom32=0x15 (5B LE)
      0x9F,                         // OP_add (1B)
      0x41,                         // OP_put_loc0 (1B)
      0x3E,                         // OP_get_loc1 (1B)
      0xA1,                         // OP_mul (1B)
      0x0E,                         // OP_drop (1B)
      0xEE, 0xF2,                   // OP_if_true8 -14 (2B)
  };
}

// ----------------------------------------------------------------------------
// 6. Real W3C WebAssembly 2.0 Streams (LSB-LEB128 + Deep >300 Recursion)
// ----------------------------------------------------------------------------
inline void append_uleb128(std::vector<uint8_t>& out, uint64_t v) {
  do {
    uint8_t b = static_cast<uint8_t>(v & 0x7FU);
    v >>= 7;
    if (v != 0) b |= 0x80U;
    out.push_back(b);
  } while (v != 0);
}

inline void append_sleb128(std::vector<uint8_t>& out, int64_t v) {
  bool more = true;
  while (more) {
    uint8_t b = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    bool sign_bit = (b & 0x40U) != 0;
    if ((v == 0 && !sign_bit) || (v == -1 && sign_bit)) {
      more = false;
    } else {
      b |= 0x80U;
    }
    out.push_back(b);
  }
}

// Walkthrough 3 real W3C Wasm 2.0 stream:
//   local.get 5       : 0x20 0x05
//   i32.load a=2,o=512: 0x28 0x02 0x80 0x04
//   i32.const 624485  : 0x41 0xE5 0x8E 0x26
//   i32.add           : 0x6A
//   i64.const big64   : 0x42 + 10-byte SLEB128
inline std::vector<uint8_t> make_wasm2_sample_stream() {
  std::vector<uint8_t> s = {
      0x20, 0x05,             // local.get 5
      0x28, 0x02, 0x80, 0x04, // i32.load align=2, offset=512
      0x41, 0xE5, 0x8E, 0x26, // i32.const 624485 (3B SLEB128)
      0x6A,                   // i32.add
  };
  s.push_back(0x42);          // i64.const (10B SLEB128 for 0x55AA33CC11223344)
  append_sleb128(s, static_cast<int64_t>(0x55AA33CC11223344LL));
  return s;
}

// Deep stack spill/fill stream (>300 deep operand stack proving CN-P0-04 closed):
// Pushes `depth` constants (1..depth), then reduces with `depth-1` i32.add ops.
// Expected exact result = depth * (depth + 1) / 2.
inline std::vector<uint8_t> make_wasm2_deep_stack_stream(int depth) {
  std::vector<uint8_t> s;
  s.reserve(static_cast<size_t>(depth) * 4U);
  for (int i = 1; i <= depth; ++i) {
    s.push_back(0x41); // i32.const
    append_sleb128(s, i);
  }
  for (int i = 1; i < depth; ++i) {
    s.push_back(0x6A); // i32.add
  }
  return s;
}

// Extract raw code section bytes from a real .wasm binary (e.g. coremark_w3c.wasm)
inline std::vector<uint8_t> load_wasm_code_section(const std::string& path) {
  std::ifstream f(path, std::ios::binary);
  if (!f) return {};
  std::vector<uint8_t> buf((std::istreambuf_iterator<char>(f)),
                            std::istreambuf_iterator<char>());
  if (buf.size() < 8 || buf[0] != 0x00 || buf[1] != 'a' || buf[2] != 's' || buf[3] != 'm') {
    return {};
  }
  size_t pos = 8;
  while (pos < buf.size()) {
    uint8_t sec_id = buf[pos++];
    uint64_t sec_len = 0;
    unsigned sh = 0;
    while (pos < buf.size()) {
      uint8_t b = buf[pos++];
      sec_len |= static_cast<uint64_t>(b & 0x7FU) << sh;
      sh += 7;
      if ((b & 0x80U) == 0) break;
    }
    if (pos + sec_len > buf.size()) break;
    if (sec_id == 10) { // Code section
      return std::vector<uint8_t>(buf.begin() + static_cast<std::ptrdiff_t>(pos),
                                  buf.begin() + static_cast<std::ptrdiff_t>(pos + sec_len));
    }
    pos += static_cast<size_t>(sec_len);
  }
  return {};
}

// ----------------------------------------------------------------------------
// 7. Real ARMv7-M Thumb-2, AArch64, and x86-64 Instruction Streams
// ----------------------------------------------------------------------------

// Walkthrough 4 real Thumb-2 bytes (LE halfwords):
//   MOVW r0, #0x1234 : hw0=0xF240, hw1=0x1034 -> 40 F2 34 10
//   IT NE            : hw0=0xBF18             -> 18 BF
//   ADDNE r0, #1     : hw0=0x3001             -> 01 30
//   BL +0x428        : hw0=0xF000, hw1=0xFA14 -> (S=0, J1=1, J2=1, imm10=0, imm11=0x214 -> off=+0x428)
//                      Wait: Walkthrough 4 has 0x00 0xF0 0x12 0xF8 (hw0=0xF000, hw1=0xF812 -> off=+0x24;
//                      we include both Walkthrough 4 literal and a negative J1/J2 branch!)
inline std::vector<uint8_t> make_thumb2_stream() {
  return {
      0x41, 0xF2, 0x34, 0x20, // 0x00: MOVW r0, #0x1234 (hw0=0xF241 imm4=1,i=0; hw1=0x2034 imm3=2,rd=0,imm8=0x34)
      0x18, 0xBF,             // 0x04: IT NE (16b, Pack Tier-1 CAM 0xBF -- zero RTL 8'hBF!)
      0x01, 0x30,             // 0x06: ADDNE r0, #1 (16b predicated)
      0x00, 0xF0, 0x12, 0xF8, // 0x08: BL +0x24 (32b Thumb-2 J1/J2 XNOR + PC+4 link)
      0x04, 0x49,             // 0x0C: LDR r1, [pc, #16] (16b ALIGN4_PLUS4)
      0x05, 0x20,             // 0x0E: MOVS r0, #5 (16b Thumb-1 unlisted hw0[7:0]=0x05 -> P0-PK-7!)
  };
}

// Walkthrough 5 real AArch64 instructions (32-bit LE words):
//   ADRP x16, +0x4000         : 0x90000030
//   LDR  x0, [x16, #0x248]    : 0xF9412600
//   ADD  x0, x0, xzr          : 0x8B1F0000 (ctx=0 -> reg31=XZR zero_sink)
//   SUB  sp, sp, #16          : 0xD10043FF (ctx=1 -> reg31=SP -> e0/x2)
//   STP  x29, x30, [sp, #-16]!: 0xA9BF7BFD (touches X29, X30, SP!)
inline std::vector<uint32_t> make_aarch64_stream() {
  return {
      0x90000030U, // ADRP x16, +0x4000
      0xF9412600U, // LDR  x0, [x16, #0x248]
      0x8B1F0000U, // ADD  x0, x0, xzr
      0xD10043FFU, // SUB  sp, sp, #16
      0xA9BF7BFDU, // STP  x29, x30, [sp, #-16]!
  };
}

// Walkthrough 6 real x86-64 bytes:
//   4C 8B 44 C7 10          (5B): mov r8, [rdi + rax*8 + 0x10] (REX.WR + ModRM + SIB + disp8)
//   48 8B 04 25 78 56 34 12 (8B): mov rax, [0x12345678]        (SIB base==5, mod==0 -> +4B disp32)
//   66 81 C0 34 12          (5B): add ax, 0x1234               (0x66 scales imm32 -> imm16!)
//   0F 38 F0 07             (4B): movbe eax, [rdi]             (0F 38 -> Map 2!)
//   48 8B 05 10 00 00 00    (7B): mov rax, [rip + 0x10]        (RIP + len + disp32!)
//   48 81 C7 00 10 00 00    (7B): add rdi, 0x1000              (REX.W + imm32)
struct X86InsnExpected {
  std::vector<uint8_t> bytes;
  uint8_t expected_len;
  uint8_t expected_map;
  uint8_t expected_pfx_flags;
  const char* desc;
};

inline std::vector<X86InsnExpected> make_x86_64_vectors() {
  return {
      {{0x4C, 0x8B, 0x44, 0xC7, 0x10},             5, 0, 0x0C, "mov r8, [rdi+rax*8+0x10] (REX.WR+ModRM+SIB+disp8)"},
      {{0x48, 0x8B, 0x04, 0x25, 0x78, 0x56, 0x34, 0x12}, 8, 0, 0x08, "mov rax, [0x12345678] (SIB base==5 mod==0 +4B disp32)"},
      {{0x66, 0x81, 0xC0, 0x34, 0x12},             5, 0, 0x10, "add ax, 0x1234 (0x66 imm32->imm16 scaling)"},
      {{0x0F, 0x38, 0xF0, 0x07},                   4, 2, 0x00, "movbe eax, [rdi] (0F38 Map 2 escape)"},
      {{0x48, 0x8B, 0x05, 0x10, 0x00, 0x00, 0x00}, 7, 0, 0x08, "mov rax, [rip+0x10] (RIP+len+disp32)"},
      {{0x48, 0x81, 0xC7, 0x00, 0x10, 0x00, 0x00}, 7, 0, 0x08, "add rdi, 0x1000 (REX.W+imm32)"},
  };
}

} // namespace v32_tb

#endif // MOSAIC_V32_TEST_VECTORS_HPP_
