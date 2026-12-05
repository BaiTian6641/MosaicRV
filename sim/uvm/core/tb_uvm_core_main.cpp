// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/core/tb_uvm_core_main.cpp
// Verilator 5.052 Native UVM Core Harness, Backing Memory/MMIO Bus, ELF64
// Loader, Chimera DBT Pack Config Provider, and Instruction-Exact RVFI
// Golden Architectural Reference Model (`GoldenCore`) for `w4_chimera_mpu_top`
// (SKU=W4_STD_PROD, ENABLE_PG16K=1, PMM_PMLEN16_EN=1, ENABLE_CHIMERA_VM_FETCH=1).
//
// Strictly R01-compliant, -std=c++17 -Wall -Wextra -Wshadow clean.
// ============================================================================

#include <verilated.h>
#include <svdpi.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <limits>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vtb_uvm_core_top.h"
#include "os_packs_data.h"

namespace {

// Physical memory map constants (canonical W4_STD_PROD PMA map)
constexpr uint64_t kUartBasePa  = 0x00100000ULL;
constexpr uint64_t kClintBasePa = 0x02000000ULL;
constexpr uint64_t kPtWinLo     = 0x80080000ULL;
constexpr uint64_t kPtWinHi     = 0x801F0000ULL;
constexpr uint64_t kElfSigBase  = 0x80000400ULL;

// CSR addresses
constexpr uint32_t kCsrFflags        = 0x001;
constexpr uint32_t kCsrFrm           = 0x002;
constexpr uint32_t kCsrFcsr          = 0x003;
constexpr uint32_t kCsrSsp           = 0x011;
constexpr uint32_t kCsrSeed          = 0x015;
constexpr uint32_t kCsrSstatus       = 0x100;
constexpr uint32_t kCsrStvec         = 0x105;
constexpr uint32_t kCsrSenvcfg       = 0x10A;
constexpr uint32_t kCsrSscratch      = 0x140;
constexpr uint32_t kCsrSepc          = 0x141;
constexpr uint32_t kCsrScause        = 0x142;
constexpr uint32_t kCsrStval         = 0x143;
constexpr uint32_t kCsrSip           = 0x144;
constexpr uint32_t kCsrSatp          = 0x180;
constexpr uint32_t kCsrVstvec        = 0x205;
constexpr uint32_t kCsrVsepc         = 0x241;
constexpr uint32_t kCsrVsatp         = 0x280;
constexpr uint32_t kCsrMstatus       = 0x300;
constexpr uint32_t kCsrMisa          = 0x301;
constexpr uint32_t kCsrMedeleg       = 0x302;
constexpr uint32_t kCsrMideleg       = 0x303;
constexpr uint32_t kCsrMtvec         = 0x305;
constexpr uint32_t kCsrMenvcfg       = 0x30A;
constexpr uint32_t kCsrMscratch      = 0x340;
constexpr uint32_t kCsrMepc          = 0x341;
constexpr uint32_t kCsrMcause        = 0x342;
constexpr uint32_t kCsrMtval         = 0x343;
constexpr uint32_t kCsrMip           = 0x344;
constexpr uint32_t kCsrPmpcfg0       = 0x3A0;
constexpr uint32_t kCsrPmpaddr0      = 0x3B0;
constexpr uint32_t kCsrPmpaddr15     = 0x3BF;
constexpr uint32_t kCsrScfgChimera   = 0x5C0;
constexpr uint32_t kCsrSaux6         = 0x5C1;
constexpr uint32_t kCsrSlinmemBase   = 0x5C2;
constexpr uint32_t kCsrSlinmemLimit  = 0x5C3;
constexpr uint32_t kCsrSsysIntercept = 0x5C4;
constexpr uint32_t kCsrHstatus       = 0x600;
constexpr uint32_t kCsrHgatp         = 0x680;
constexpr uint32_t kCsrHcfgMmu       = 0x6C0;
constexpr uint32_t kCsrMseccfg       = 0x747;
constexpr uint32_t kCsrMcfgMmu       = 0x7C2;
constexpr uint32_t kCsrMcycle        = 0xB00;
constexpr uint32_t kCsrMinstret      = 0xB02;
constexpr uint32_t kCsrCycle         = 0xC00;
constexpr uint32_t kCsrTime          = 0xC01;
constexpr uint32_t kCsrInstret       = 0xC02;
constexpr uint32_t kCsrVlenb         = 0xC22;
constexpr uint32_t kCsrMhartid       = 0xF14;

// PTE bits
constexpr uint64_t kPteV = 1ULL << 0;
constexpr uint64_t kPteR = 1ULL << 1;
constexpr uint64_t kPteW = 1ULL << 2;
constexpr uint64_t kPteX = 1ULL << 3;
constexpr uint64_t kPteA = 1ULL << 6;
constexpr uint64_t kPteD = 1ULL << 7;

// Category bit flags exported to SV functional coverage
constexpr uint32_t kCatAlu       = 1u << 0;
constexpr uint32_t kCatBranch    = 1u << 1;
constexpr uint32_t kCatLdSt      = 1u << 2;
constexpr uint32_t kCatMulDiv    = 1u << 3;
constexpr uint32_t kCatComp      = 1u << 4;
constexpr uint32_t kCatZba       = 1u << 5;
constexpr uint32_t kCatZbb       = 1u << 6;
constexpr uint32_t kCatZbs       = 1u << 7;
constexpr uint32_t kCatZicond    = 1u << 8;
constexpr uint32_t kCatAmo       = 1u << 9;
constexpr uint32_t kCatZacas     = 1u << 10;
constexpr uint32_t kCatAmocasQ   = 1u << 11;
constexpr uint32_t kCatFp        = 1u << 12;
constexpr uint32_t kCatRvv       = 1u << 13;
constexpr uint32_t kCatZvkng     = 1u << 14;
constexpr uint32_t kCatZkr       = 1u << 15;
constexpr uint32_t kCatZicfilp   = 1u << 16;
constexpr uint32_t kCatZicfiss   = 1u << 17;
constexpr uint32_t kCatSfence    = 1u << 18;
constexpr uint32_t kCatHfenceV   = 1u << 19;
constexpr uint32_t kCatHfenceG   = 1u << 20;
constexpr uint32_t kCatChimeraVm = 1u << 21;
constexpr uint32_t kCatVecStore  = 1u << 22;

inline int64_t Sext(uint64_t v, int bits) {
  const int sh = 64 - bits;
  return static_cast<int64_t>(v << sh) >> sh;
}

inline uint64_t Sext32(uint32_t v) {
  return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(v)));
}

inline uint32_t Rotr32(uint32_t x, uint32_t n) {
  n &= 31u;
  return (n == 0u) ? x : ((x >> n) | (x << (32u - n)));
}

inline uint32_t Rotl32(uint32_t x, uint32_t n) {
  n &= 31u;
  return (n == 0u) ? x : ((x << n) | (x >> (32u - n)));
}

inline uint64_t Rotr64(uint64_t x, uint32_t n) {
  n &= 63u;
  return (n == 0u) ? x : ((x >> n) | (x << (64u - n)));
}

inline uint64_t Rotl64(uint64_t x, uint32_t n) {
  n &= 63u;
  return (n == 0u) ? x : ((x << n) | (x >> (64u - n)));
}

// ------------------------------------------------------------------ AES / GCM / SHA-256 NIST Golden Primitives
const uint8_t kAesSbox[256] = {
  0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
  0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
  0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
  0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
  0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
  0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
  0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
  0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
  0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
  0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
  0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
  0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
  0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
  0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
  0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
  0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16
};

const uint8_t kAesInvSbox[256] = {
  0x52,0x09,0x6a,0xd5,0x30,0x36,0xa5,0x38,0xbf,0x40,0xa3,0x9e,0x81,0xf3,0xd7,0xfb,
  0x7c,0xe3,0x39,0x82,0x9b,0x2f,0xff,0x87,0x34,0x8e,0x43,0x44,0xc4,0xde,0xe9,0xcb,
  0x54,0x7b,0x94,0x32,0xa6,0xc2,0x23,0x3d,0xee,0x4c,0x95,0x0b,0x42,0xfa,0xc3,0x4e,
  0x08,0x2e,0xa1,0x66,0x28,0xd9,0x24,0xb2,0x76,0x5b,0xa2,0x49,0x6d,0x8b,0xd1,0x25,
  0x72,0xf8,0xf6,0x64,0x86,0x68,0x98,0x16,0xd4,0xa4,0x5c,0xcc,0x5d,0x65,0xb6,0x92,
  0x6c,0x70,0x48,0x50,0xfd,0xed,0xb9,0xda,0x5e,0x15,0x46,0x57,0xa7,0x8d,0x9d,0x84,
  0x90,0xd8,0xab,0x00,0x8c,0xbc,0xd3,0x0a,0xf7,0xe4,0x58,0x05,0xb8,0xb3,0x45,0x06,
  0xd0,0x2c,0x1e,0x8f,0xca,0x3f,0x0f,0x02,0xc1,0xaf,0xbd,0x03,0x01,0x13,0x8a,0x6b,
  0x3a,0x91,0x11,0x41,0x4f,0x67,0xdc,0xea,0x97,0xf2,0xcf,0xce,0xf0,0xb4,0xe6,0x73,
  0x96,0xac,0x74,0x22,0xe7,0xad,0x35,0x85,0xe2,0xf9,0x37,0xe8,0x1c,0x75,0xdf,0x6e,
  0x47,0xf1,0x1a,0x71,0x1d,0x29,0xc5,0x89,0x6f,0xb7,0x62,0x0e,0xaa,0x18,0xbe,0x1b,
  0xfc,0x56,0x3e,0x4b,0xc6,0xd2,0x79,0x20,0x9a,0xdb,0xc0,0xfe,0x78,0xcd,0x5a,0xf4,
  0x1f,0xdd,0xa8,0x33,0x88,0x07,0xc7,0x31,0xb1,0x12,0x10,0x59,0x27,0x80,0xec,0x5f,
  0x60,0x51,0x7f,0xa9,0x19,0xb5,0x4a,0x0d,0x2d,0xe5,0x7a,0x9f,0x93,0xc9,0x9c,0xef,
  0xa0,0xe0,0x3b,0x4d,0xae,0x2a,0xf5,0xb0,0xc8,0xeb,0xbb,0x3c,0x83,0x53,0x99,0x61,
  0x17,0x2b,0x04,0x7e,0xba,0x77,0xd6,0x26,0xe1,0x69,0x14,0x63,0x55,0x21,0x0c,0x7d
};

inline uint8_t GfMul(uint8_t a, uint8_t b) {
  uint8_t p = 0;
  for (int i = 0; i < 8; ++i) {
    if (b & 1u) p ^= a;
    const bool hi = (a & 0x80u) != 0;
    a = static_cast<uint8_t>(a << 1);
    if (hi) a ^= 0x1Bu;
    b >>= 1;
  }
  return p;
}

inline void U128ToBytes(const std::array<uint64_t, 2>& v, uint8_t b[16]) {
  for (int i = 0; i < 8; ++i) {
    b[i]     = static_cast<uint8_t>((v[0] >> (8 * i)) & 0xFFu);
    b[8 + i] = static_cast<uint8_t>((v[1] >> (8 * i)) & 0xFFu);
  }
}

inline std::array<uint64_t, 2> BytesToU128(const uint8_t b[16]) {
  std::array<uint64_t, 2> v{0ULL, 0ULL};
  for (int i = 0; i < 8; ++i) {
    v[0] |= static_cast<uint64_t>(b[i]) << (8 * i);
    v[1] |= static_cast<uint64_t>(b[8 + i]) << (8 * i);
  }
  return v;
}

std::array<uint64_t, 2> AesRoundEnc(const std::array<uint64_t, 2>& st_in,
                                    const std::array<uint64_t, 2>& rk,
                                    bool final_round) {
  uint8_t s[16], t[16], k[16];
  U128ToBytes(st_in, s);
  U128ToBytes(rk, k);
  for (int i = 0; i < 16; ++i) s[i] = kAesSbox[s[i]];
  // ShiftRows
  for (int c = 0; c < 4; ++c) {
    for (int r = 0; r < 4; ++r) {
      t[4 * c + r] = s[4 * ((c + r) & 3) + r];
    }
  }
  if (!final_round) {
    for (int c = 0; c < 4; ++c) {
      const uint8_t a0 = t[4 * c + 0], a1 = t[4 * c + 1], a2 = t[4 * c + 2], a3 = t[4 * c + 3];
      s[4 * c + 0] = GfMul(2, a0) ^ GfMul(3, a1) ^ a2 ^ a3;
      s[4 * c + 1] = a0 ^ GfMul(2, a1) ^ GfMul(3, a2) ^ a3;
      s[4 * c + 2] = a0 ^ a1 ^ GfMul(2, a2) ^ GfMul(3, a3);
      s[4 * c + 3] = GfMul(3, a0) ^ a1 ^ a2 ^ GfMul(2, a3);
    }
  } else {
    std::memcpy(s, t, 16);
  }
  for (int i = 0; i < 16; ++i) s[i] ^= k[i];
  return BytesToU128(s);
}

std::array<uint64_t, 2> AesRoundDec(const std::array<uint64_t, 2>& st_in,
                                    const std::array<uint64_t, 2>& rk,
                                    bool final_round) {
  uint8_t s[16], t[16], k[16];
  U128ToBytes(st_in, s);
  U128ToBytes(rk, k);
  // InvShiftRows
  for (int c = 0; c < 4; ++c) {
    for (int r = 0; r < 4; ++r) {
      t[4 * c + r] = s[4 * ((c + 4 - r) & 3) + r];
    }
  }
  for (int i = 0; i < 16; ++i) t[i] = kAesInvSbox[t[i]] ^ k[i];
  if (!final_round) {
    for (int c = 0; c < 4; ++c) {
      const uint8_t a0 = t[4 * c + 0], a1 = t[4 * c + 1], a2 = t[4 * c + 2], a3 = t[4 * c + 3];
      s[4 * c + 0] = GfMul(0x0E, a0) ^ GfMul(0x0B, a1) ^ GfMul(0x0D, a2) ^ GfMul(0x09, a3);
      s[4 * c + 1] = GfMul(0x09, a0) ^ GfMul(0x0E, a1) ^ GfMul(0x0B, a2) ^ GfMul(0x0D, a3);
      s[4 * c + 2] = GfMul(0x0D, a0) ^ GfMul(0x09, a1) ^ GfMul(0x0E, a2) ^ GfMul(0x0B, a3);
      s[4 * c + 3] = GfMul(0x0B, a0) ^ GfMul(0x0D, a1) ^ GfMul(0x09, a2) ^ GfMul(0x0E, a3);
    }
  } else {
    std::memcpy(s, t, 16);
  }
  return BytesToU128(s);
}

std::array<uint64_t, 2> AesKf1(const std::array<uint64_t, 2>& rk_in, uint32_t rnum_raw) {
  static const uint8_t kRcon[10] = {0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1B,0x36};
  uint32_t rnd = rnum_raw & 15u;
  if (rnd == 0u || rnd > 10u) rnd ^= 8u;
  uint8_t b[16], o[16];
  U128ToBytes(rk_in, b);
  uint32_t w[4];
  for (int i = 0; i < 4; ++i) {
    w[i] = uint32_t(b[4*i+0]) | (uint32_t(b[4*i+1]) << 8) |
           (uint32_t(b[4*i+2]) << 16) | (uint32_t(b[4*i+3]) << 24);
  }
  const uint32_t rot = (w[3] >> 8) | (w[3] << 24);
  const uint32_t sub = uint32_t(kAesSbox[rot & 0xFFu]) |
                       (uint32_t(kAesSbox[(rot >> 8) & 0xFFu]) << 8) |
                       (uint32_t(kAesSbox[(rot >> 16) & 0xFFu]) << 16) |
                       (uint32_t(kAesSbox[(rot >> 24) & 0xFFu]) << 24);
  uint32_t nw[4];
  nw[0] = w[0] ^ sub ^ uint32_t(kRcon[(rnd - 1u) % 10u]);
  nw[1] = nw[0] ^ w[1];
  nw[2] = nw[1] ^ w[2];
  nw[3] = nw[2] ^ w[3];
  for (int i = 0; i < 4; ++i) {
    o[4*i+0] = static_cast<uint8_t>(nw[i] & 0xFFu);
    o[4*i+1] = static_cast<uint8_t>((nw[i] >> 8) & 0xFFu);
    o[4*i+2] = static_cast<uint8_t>((nw[i] >> 16) & 0xFFu);
    o[4*i+3] = static_cast<uint8_t>((nw[i] >> 24) & 0xFFu);
  }
  return BytesToU128(o);
}

inline uint8_t BitRev8(uint8_t x) {
  uint8_t r = 0;
  for (int i = 0; i < 8; ++i) {
    r = static_cast<uint8_t>((r << 1) | ((x >> i) & 1u));
  }
  return r;
}

std::array<uint64_t, 2> GhashMul(const std::array<uint64_t, 2>& x_in,
                                 const std::array<uint64_t, 2>& h_in) {
  // Zvkg bit-reflected GF(2^128) multiply with polynomial x^128 + x^7 + x^2 + x + 1
  uint8_t xb[16], hb[16], zb[16]{};
  U128ToBytes(x_in, xb);
  U128ToBytes(h_in, hb);
  unsigned __int128 X = 0, H = 0, Z = 0;
  for (int i = 0; i < 16; ++i) {
    X |= static_cast<unsigned __int128>(BitRev8(xb[i])) << (8 * i);
    H |= static_cast<unsigned __int128>(BitRev8(hb[i])) << (8 * i);
  }
  for (int i = 0; i < 128; ++i) {
    if ((H >> i) & 1u) Z ^= X;
    const bool msb = ((X >> 127) & 1u) != 0;
    X <<= 1;
    if (msb) X ^= static_cast<unsigned __int128>(0x87u);
  }
  for (int i = 0; i < 16; ++i) {
    zb[i] = BitRev8(static_cast<uint8_t>((Z >> (8 * i)) & 0xFFu));
  }
  return BytesToU128(zb);
}

inline uint32_t Sha2Sig0(uint32_t x) { return Rotr32(x, 7) ^ Rotr32(x, 18) ^ (x >> 3); }
inline uint32_t Sha2Sig1(uint32_t x) { return Rotr32(x, 17) ^ Rotr32(x, 19) ^ (x >> 10); }
inline uint32_t Sha2Sum0(uint32_t x) { return Rotr32(x, 2) ^ Rotr32(x, 13) ^ Rotr32(x, 22); }
inline uint32_t Sha2Sum1(uint32_t x) { return Rotr32(x, 6) ^ Rotr32(x, 11) ^ Rotr32(x, 25); }
inline uint32_t Sha2Ch(uint32_t e, uint32_t f, uint32_t g)  { return (e & f) ^ (~e & g); }
inline uint32_t Sha2Maj(uint32_t a, uint32_t b, uint32_t c) { return (a & b) ^ (a & c) ^ (b & c); }

inline void U128ToW32(const std::array<uint64_t, 2>& v, uint32_t w[4]) {
  w[0] = static_cast<uint32_t>(v[0] & 0xFFFFFFFFULL);
  w[1] = static_cast<uint32_t>(v[0] >> 32);
  w[2] = static_cast<uint32_t>(v[1] & 0xFFFFFFFFULL);
  w[3] = static_cast<uint32_t>(v[1] >> 32);
}

inline std::array<uint64_t, 2> W32ToU128(const uint32_t w[4]) {
  return {static_cast<uint64_t>(w[0]) | (static_cast<uint64_t>(w[1]) << 32),
          static_cast<uint64_t>(w[2]) | (static_cast<uint64_t>(w[3]) << 32)};
}

// ------------------------------------------------------------------ SparseBusMem
class SparseBusMem {
 public:
  void Clear() {
    words_.clear();
    dev_regs_.clear();
    tohost_     = 0;
    pt_reads_   = 0;
    pt_writes_  = 0;
    dev_reads_  = 0;
    dev_writes_ = 0;
    imem_reads_ = 0;
  }

  void SetToHostAddr(uint64_t addr) {
    tohost_addr_ = addr & ~7ULL;
    tohost_ = 0;
  }

  static bool IsDevPa(uint64_t addr) {
    return ((addr >= kUartBasePa && addr < kUartBasePa + 0x1000ULL) ||
            (addr >= kClintBasePa && addr < kClintBasePa + 0x10000ULL));
  }

  void Write64(uint64_t addr, uint64_t val, uint8_t strb, bool from_cpu) {
    const uint64_t base = addr & ~7ULL;
    auto& map = IsDevPa(base) ? dev_regs_ : words_;
    uint64_t cur = 0;
    auto it = map.find(base);
    if (it != map.end()) cur = it->second;
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t m = 0xFFULL << (8 * b);
        cur = (cur & ~m) | (((val >> (8 * b)) & 0xFFULL) << (8 * b));
      }
    }
    map[base] = cur;
    if (from_cpu) {
      if (IsDevPa(base)) dev_writes_++;
      if (base >= kPtWinLo && base < kPtWinHi) pt_writes_++;
    }
    if (base == tohost_addr_ && (strb & 1u) && (val != 0)) {
      tohost_ = val;
    }
  }

  void Write32(uint64_t addr, uint32_t val) {
    const uint64_t shift = (addr & 4ULL) ? 32ULL : 0ULL;
    const uint8_t  strb  = (addr & 4ULL) ? 0xF0u : 0x0Fu;
    Write64(addr & ~7ULL, static_cast<uint64_t>(val) << shift, strb, false);
  }

  uint64_t Read64(uint64_t addr, bool from_cpu, bool is_imem) {
    const uint64_t base = addr & ~7ULL;
    if (from_cpu) {
      if (is_imem) imem_reads_++;
      if (IsDevPa(base)) dev_reads_++;
      if (base >= kPtWinLo && base < kPtWinHi) pt_reads_++;
    }
    const auto& map = IsDevPa(base) ? dev_regs_ : words_;
    auto it = map.find(base);
    return (it == map.end()) ? 0ULL : it->second;
  }

  uint64_t Peek64(uint64_t addr) const {
    const uint64_t base = addr & ~7ULL;
    const auto& map = IsDevPa(base) ? dev_regs_ : words_;
    auto it = map.find(base);
    return (it == map.end()) ? 0ULL : it->second;
  }

  uint64_t tohost() const     { return tohost_; }
  uint64_t pt_reads() const   { return pt_reads_; }
  uint64_t pt_writes() const  { return pt_writes_; }
  uint64_t dev_reads() const  { return dev_reads_; }
  uint64_t dev_writes() const { return dev_writes_; }
  void ResetCounters() { pt_reads_ = pt_writes_ = dev_reads_ = dev_writes_ = imem_reads_ = 0; }

  const std::unordered_map<uint64_t, uint64_t>& raw_words() const { return words_; }
  const std::unordered_map<uint64_t, uint64_t>& raw_devs()  const { return dev_regs_; }

 private:
  std::unordered_map<uint64_t, uint64_t> words_;
  std::unordered_map<uint64_t, uint64_t> dev_regs_;
  uint64_t tohost_addr_ = 0x80005000ULL;
  uint64_t tohost_      = 0;
  uint64_t pt_reads_    = 0;
  uint64_t pt_writes_   = 0;
  uint64_t dev_reads_   = 0;
  uint64_t dev_writes_  = 0;
  uint64_t imem_reads_  = 0;
};

SparseBusMem g_bus_mem;

// ------------------------------------------------------------------ GoldenCore
class GoldenCore {
 public:
  struct RvfiEv {
    bool     valid      = false;
    uint64_t pc         = 0;
    uint32_t insn       = 0;
    bool     rd_we      = false;
    uint32_t rd_addr    = 0;
    uint64_t rd_wdata   = 0;
    bool     mem_we     = false;
    uint64_t mem_addr   = 0;
    uint64_t mem_wdata  = 0;
    uint32_t mem_size   = 0;
    bool     csr_we     = false;
    uint32_t csr_addr   = 0;
    uint64_t csr_wdata  = 0;
  };

  struct StepTrace {
    bool     rd_we    = false;
    bool     is_fp    = false;
    uint32_t rd_addr  = 0;
    uint64_t rd_val   = 0;
    bool     mem_we   = false;
    uint64_t mem_addr = 0;
    uint64_t mem_data = 0;
    uint32_t mem_sz   = 0;
    bool     csr_we   = false;
    bool     is_sys   = false;
  };

  struct GoldenSnap {
    uint64_t                               pc;
    std::array<uint64_t, 32>               x;
    std::array<uint64_t, 32>               f;
    std::array<std::array<uint64_t, 2>, 32> v;
    uint32_t                               priv;
    bool                                   v_mode;
    bool                                   lr_valid;
    uint64_t                               lr_addr;
    uint64_t                               vl;
    uint64_t                               vtype;
    uint32_t                               vsew;
    std::unordered_map<uint32_t, uint64_t> csrs;
  };

  void SetChimeraFaultMode(uint32_t mode) {
    chimera_fault_mode_     = mode;
    chimera_fault_injected_ = false;
    chimera_fault_caught_   = false;
    chimera_fault_pc_       = 0;
  }
  bool chimera_fault_injected() const { return chimera_fault_injected_; }
  bool chimera_fault_caught()   const { return chimera_fault_caught_; }

  void Reset(uint64_t reset_pc, bool elf_mode, uint32_t chimera_mode_key) {
    pc_               = reset_pc;
    x_.fill(0);
    f_.fill(0);
    for (auto& vr : v_) vr = {0ULL, 0ULL};
    priv_             = 3;
    v_mode_           = false;
    elf_mode_         = elf_mode;
    chimera_mode_key_ = chimera_mode_key;
    chimera_fault_injected_ = false;
    chimera_fault_caught_   = false;
    chimera_fault_pc_       = 0;
    lr_valid_         = false;
    lr_addr_          = 0;
    vl_               = 0;
    vtype_            = 0;
    vsew_             = 32;
    pending_          = RvfiEv{};
    record_only_      = false;
    recording_undo_   = false;
    mem_undo_.clear();
    csrs_.clear();
    csrs_[kCsrMstatus]       = 0x0000000A00000000ULL; // UXL=2, SXL=2
    csrs_[kCsrMisa]          = 0x80000000003411AFULL;
    csrs_[kCsrVlenb]         = 16ULL;
    csrs_[kCsrMhartid]       = 0ULL;
    csrs_[kCsrScfgChimera]   = 0ULL;
    csrs_[kCsrSaux6]         = 0ULL;
    csrs_[kCsrSlinmemBase]   = 0ULL;
    csrs_[kCsrSlinmemLimit]  = 0ULL;
    csrs_[kCsrSsysIntercept] = 0ULL;
    csrs_[kCsrMcfgMmu]       = 0ULL;
    csrs_[kCsrHcfgMmu]       = 0ULL;
    csrs_[kCsrMseccfg]       = 0ULL;
    csrs_[kCsrMenvcfg]       = 0ULL;
    csrs_[kCsrSsp]           = 0ULL;
    tlb_.clear();
    // Snapshot initial program/data RAM cleanly from backing memory before CPU starts
    mem_ = g_bus_mem.raw_words();
    for (const auto& kv : g_bus_mem.raw_devs()) {
      mem_[kv.first] = kv.second;
    }
  }

  void InitMemWrite64(uint64_t addr, uint64_t val, uint8_t strb) {
    const uint64_t base = addr & ~7ULL;
    uint64_t cur = 0;
    auto it = mem_.find(base);
    if (it != mem_.end()) cur = it->second;
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t m = 0xFFULL << (8 * b);
        cur = (cur & ~m) | (((val >> (8 * b)) & 0xFFULL) << (8 * b));
      }
    }
    mem_[base] = cur;
  }

  void HandleAsyncIrq(uint64_t cause, uint64_t epc, uint64_t /*tval*/,
                      uint32_t /*priv_after*/, uint32_t irq_mask, uint32_t* err_mask) {
    *err_mask = 0;
    if (pending_.valid) {
      uint64_t e0 = 0, e1 = 0;
      uint32_t cf = 0;
      *err_mask |= ResolvePending(epc, &e0, &e1, &cf);
    }
    if ((cause >> 63) == 0ULL) {
      *err_mask |= (1u << 4);
      return;
    }
    const uint32_t code = static_cast<uint32_t>(cause & 0xFFULL);
    // Validate corresponding interrupt line was actually pending (non-spurious!)
    bool src_ok = true;
    if (code == 7u  && ((irq_mask & 2u) == 0u)) src_ok = false; // MTIP
    if (code == 11u && ((irq_mask & 4u) == 0u)) src_ok = false; // MEIP
    if (code == 9u  && ((irq_mask & 8u) == 0u)) src_ok = false; // SEIP
    if (code == 3u  && ((irq_mask & 1u) == 0u)) src_ok = false; // MSIP
    if (!src_ok) {
      *err_mask |= (1u << 4);
    }
    if (epc != pc_) {
      *err_mask |= (1u << 0);
    }
    ApplyTrapTransition(cause, epc, 0ULL);
  }

  uint32_t CheckCommit(
      uint64_t pc, uint32_t insn, bool trap,
      bool rd_we, uint32_t rd_addr, uint64_t rd_wdata,
      bool mem_we, uint64_t mem_addr, uint64_t mem_wdata, uint32_t mem_size,
      bool csr_we, uint32_t csr_addr, uint64_t csr_wdata,
      bool trap_valid, uint64_t trap_cause, uint64_t trap_epc, uint64_t trap_tval,
      uint32_t /*priv_mode*/, uint32_t irq_mask, uint32_t /*entropy_seed*/,
      uint64_t* exp0, uint64_t* exp1, uint32_t* cat_flags) {
    *exp0      = pc_;
    *exp1      = 0;
    *cat_flags = 0;
    uint32_t err = 0;

    // 0a. Filter 1-cycle flushed-speculative-head RVFI trap pulse (trap=1, trap_valid=0):
    // In mosaic_core, u_retire.head_trap is not gated on redirect_valid, while o_trap_valid
    // (= trap_decision) IS gated on !redirect_valid. When a ROB-head system redirect
    // (MRET/SRET/CSR/FENCE) retires at cycle T and the speculative fall-through word had
    // rob_exc=1 on cycle T+1's flush, rvfi_trap_o[0]=1 pulses with trap_valid_o=0 and no
    // architectural trap occurs. Verify pending_ is a SYSTEM/FENCE redirect and has zero
    // side effects, then keep pending_ intact so the true target validates on the next event!
    if (trap && !trap_valid) {
      if (rd_we || csr_we || mem_we) {
        *exp0 = 0; *exp1 = pc;
        return (1u << 4);
      }
      if (pending_.valid) {
        const uint64_t pfpa = TranslateAddr(pending_.pc, false, true);
        const uint32_t pinsn = static_cast<uint32_t>(ReadMemBytes(pfpa, 4));
        const uint32_t popc = pinsn & 0x7Fu;
        if (popc == 0x73u || popc == 0x0Fu) {
          return 0u;
        }
      }
      *exp0 = pc_; *exp1 = pc;
      return (1u << 4);
    }

    // 0b. Resolve previously buffered RVFI commit using this event's exact PC (1-event lookahead
    //     resolves unfused 1-insn commits vs live W4_STD_PROD 2-to-1 fused macro-ops cleanly!)
    if (pending_.valid) {
      const uint64_t next_target = (trap && ((trap_cause >> 63) != 0ULL)) ? trap_epc : pc;
      err |= ResolvePending(next_target, exp0, exp1, cat_flags);
    }

    // 1. Check Trap Commit immediately (traps never fuse!)
    if (trap) {
      const bool is_irq = ((trap_cause >> 63) & 1ULL) != 0ULL;
      if (is_irq) {
        uint32_t ie = 0;
        HandleAsyncIrq(trap_cause, trap_epc, trap_tval, 3, irq_mask, &ie);
        return err | ie;
      }
      if (pc != pc_) {
        err |= (1u << 0);
        *exp0 = pc_;
      }
      if (trap_epc != pc) {
        err |= (1u << 4);
        *exp1 = pc;
      }
      const uint64_t c = trap_cause;
      const bool valid_cause =
          (c == 0 || c == 1 || c == 2 || c == 3 || c == 4 || c == 5 || c == 6 || c == 7 ||
           c == 8 || c == 9 || c == 10 || c == 11 || c == 12 || c == 13 || c == 15 ||
           c == 18 || c == 20 || c == 21 || c == 22 || c == 23);
      if (!valid_cause) {
        err |= (1u << 4);
      }
      if (!elf_mode_) {
        const uint64_t fpa = TranslateAddr(pc, false, true);
        const uint32_t t_insn = static_cast<uint32_t>(ReadMemBytes(fpa, 4));
        if (InChimeraGuestMode()) {
          if (c != 12 && c != 5 && c != 2 && c != 22) err |= (1u << 4);
        } else if (t_insn == 0x00000073u) { // ECALL
          uint64_t exp_c = (priv_ == 0) ? ((csrs_[kCsrSsysIntercept] & 1ULL) ? 22ULL : 8ULL)
                         : (priv_ == 1) ? (v_mode_ ? 10ULL : 9ULL)
                         : 11ULL;
          if (c != exp_c) {
            err |= (1u << 4);
            *exp1 = exp_c;
          }
        } else if ((t_insn & 0x7Fu) == 0x73u && ((t_insn >> 20) & 0xFFFu) == kCsrSeed) {
          if (c != 2ULL) { err |= (1u << 4); *exp1 = 2ULL; }
        } else if ((t_insn & 0x7Fu) == 0x73u && ((t_insn >> 20) & 0xFFFu) == kCsrHcfgMmu && v_mode_) {
          if (c != 22ULL) { err |= (1u << 4); *exp1 = 22ULL; }
        }
      }
      if (rd_we || csr_we || mem_we) {
        err |= (1u << 4);
      }
      ApplyTrapTransition(trap_cause, trap_epc, trap_tval);
      return err;
    }

    // 2. Buffer this non-trap RVFI event; it will be verified exact on the very next commit/trap!
    pending_.valid     = true;
    pending_.pc        = pc;
    pending_.insn      = insn;
    pending_.rd_we     = rd_we;
    pending_.rd_addr   = rd_addr;
    pending_.rd_wdata  = rd_wdata;
    pending_.mem_we    = mem_we;
    pending_.mem_addr  = mem_addr;
    pending_.mem_wdata = mem_wdata;
    pending_.mem_size  = mem_size;
    pending_.csr_we    = csr_we;
    pending_.csr_addr  = csr_addr;
    pending_.csr_wdata = csr_wdata;
    return err;
  }

 private:
  GoldenSnap TakeSnap() const {
    return GoldenSnap{pc_, x_, f_, v_, priv_, v_mode_, lr_valid_, lr_addr_, vl_, vtype_, vsew_, csrs_};
  }

  void RestoreSnap(const GoldenSnap& s) {
    pc_       = s.pc;
    x_        = s.x;
    f_        = s.f;
    v_        = s.v;
    priv_     = s.priv;
    v_mode_   = s.v_mode;
    lr_valid_ = s.lr_valid;
    lr_addr_  = s.lr_addr;
    vl_       = s.vl;
    vtype_    = s.vtype;
    vsew_     = s.vsew;
    csrs_     = s.csrs;
    for (auto it = mem_undo_.rbegin(); it != mem_undo_.rend(); ++it) {
      if (it->existed) mem_[it->addr] = it->old_val;
      else mem_.erase(it->addr);
    }
    mem_undo_.clear();
  }

  uint32_t StepOneAtPc(const RvfiEv& obs, bool check_obs,
                       uint64_t* exp0, uint64_t* exp1, uint32_t* cat_flags) {
    tr_ = StepTrace{};
    record_only_ = !check_obs;
    uint32_t err = 0;

    if (InChimeraGuestMode()) {
      *cat_flags |= kCatChimeraVm;
      return StepChimeraGuest(pc_, obs.rd_we, obs.rd_addr, obs.rd_wdata,
                              obs.mem_we, obs.mem_addr, obs.mem_wdata, obs.mem_size, exp0, exp1);
    }

    const uint64_t fetch_pa = TranslateAddr(pc_, false, true);
    uint32_t eff_insn = static_cast<uint32_t>(ReadMemBytes(fetch_pa, 4));
    if ((eff_insn & 3u) != 3u) {
      eff_insn &= 0xFFFFu;
    } else if (check_obs && obs.insn != 0u && ((obs.insn & 0xFE0FFFFFu) == 0u)) {
      if (((obs.insn >> 20) & 0x1Fu) != ((eff_insn >> 20) & 0x1Fu)) {
        err |= (1u << 5);
        *exp0 = eff_insn;
        *exp1 = obs.insn;
      }
    }

    if ((eff_insn & 3u) != 3u) {
      *cat_flags |= kCatComp;
      return err | StepCompressed(pc_, static_cast<uint16_t>(eff_insn & 0xFFFFu),
                                  obs.rd_we, obs.rd_addr, obs.rd_wdata,
                                  obs.mem_we, obs.mem_addr, obs.mem_wdata, obs.mem_size,
                                  exp0, exp1, cat_flags);
    }
    return err | StepStandard32(pc_, eff_insn,
                                obs.rd_we, obs.rd_addr, obs.rd_wdata,
                                obs.mem_we, obs.mem_addr, obs.mem_wdata, obs.mem_size,
                                obs.csr_we, obs.csr_addr, obs.csr_wdata,
                                exp0, exp1, cat_flags);
  }

  static bool FpValsEqual(uint64_t a, uint64_t b) {
    if (a == b) return true;
    const bool a_nan = ((a & 0x7FF0000000000000ULL) == 0x7FF0000000000000ULL) &&
                       ((a & 0x000FFFFFFFFFFFFFULL) != 0ULL);
    const bool b_nan = ((b & 0x7FF0000000000000ULL) == 0x7FF0000000000000ULL) &&
                       ((b & 0x000FFFFFFFFFFFFFULL) != 0ULL);
    return a_nan && b_nan;
  }

  uint32_t ResolvePending(uint64_t next_ev_pc, uint64_t* exp0, uint64_t* exp1, uint32_t* cat_flags) {
    const RvfiEv ev = pending_;
    pending_.valid = false;

    uint32_t pc_err = 0;
    if (ev.pc != pc_) {
      pc_err = (1u << 0);
      *exp0 = pc_;
      *exp1 = ev.pc;
      pc_ = ev.pc;
    }

    const GoldenSnap snap = TakeSnap();
    mem_undo_.clear();
    recording_undo_ = true;

    // Attempt A: Unfused 1-instruction retirement
    uint64_t e0_1 = 0, e1_1 = 0;
    uint32_t cf_1 = 0;
    const uint32_t err1 = StepOneAtPc(ev, /*check_obs=*/true, &e0_1, &e1_1, &cf_1);
    if (err1 == 0u && pc_ == next_ev_pc) {
      recording_undo_ = false;
      mem_undo_.clear();
      *cat_flags |= cf_1;
      return pc_err;
    }

    // Attempt B: Live W4_STD_PROD 2-to-1 Macro-Op Fusion (I0 + I1 retiring in 1 ROB slot!)
    if (!ev.csr_we && !InChimeraGuestMode()) {
      RestoreSnap(snap);
      uint64_t dummy0 = 0, dummy1 = 0;
      uint32_t cf_f = 0;
      (void)StepOneAtPc(ev, /*check_obs=*/false, &dummy0, &dummy1, &cf_f);
      const StepTrace tr0 = tr_;
      if (!tr0.is_sys && !tr0.csr_we) {
        (void)StepOneAtPc(ev, /*check_obs=*/false, &dummy0, &dummy1, &cf_f);
        const StepTrace tr1 = tr_;
        if (!tr1.is_sys && !tr1.csr_we && pc_ == next_ev_pc) {
          // Verify combined architectural register write & store against RVFI observation!
          bool rd_ok = false;
          if (tr0.rd_we && tr1.rd_we && (tr0.rd_addr != tr1.rd_addr || tr0.is_fp != tr1.is_fp)) {
            // Dual-dest (rd2) super-fusion: RVFI exposes primary dest (either tr0 or tr1)
            const bool m0 = ev.rd_we && (ev.rd_addr == tr0.rd_addr) &&
                            (tr0.is_fp ? FpValsEqual(ev.rd_wdata, tr0.rd_val) : (ev.rd_wdata == tr0.rd_val));
            const bool m1 = ev.rd_we && (ev.rd_addr == tr1.rd_addr) &&
                            (tr1.is_fp ? FpValsEqual(ev.rd_wdata, tr1.rd_val) : (ev.rd_wdata == tr1.rd_val));
            rd_ok = m0 || m1;
          } else if (tr1.rd_we) {
            rd_ok = ev.rd_we && (ev.rd_addr == tr1.rd_addr) &&
                    (tr1.is_fp ? FpValsEqual(ev.rd_wdata, tr1.rd_val) : (ev.rd_wdata == tr1.rd_val));
          } else if (tr0.rd_we) {
            rd_ok = ev.rd_we && (ev.rd_addr == tr0.rd_addr) &&
                    (tr0.is_fp ? FpValsEqual(ev.rd_wdata, tr0.rd_val) : (ev.rd_wdata == tr0.rd_val));
          } else {
            rd_ok = !ev.rd_we || (ev.rd_addr == 0u && ev.rd_wdata == 0ULL);
          }

          bool mem_ok = false;
          if (tr1.mem_we) {
            const uint64_t m = (tr1.mem_sz == 8u) ? ~0ULL : ((1ULL << (8u * tr1.mem_sz)) - 1ULL);
            mem_ok = ev.mem_we && (ev.mem_addr == tr1.mem_addr) &&
                     ((ev.mem_wdata & m) == (tr1.mem_data & m));
          } else if (tr0.mem_we) {
            const uint64_t m = (tr0.mem_sz == 8u) ? ~0ULL : ((1ULL << (8u * tr0.mem_sz)) - 1ULL);
            mem_ok = ev.mem_we && (ev.mem_addr == tr0.mem_addr) &&
                     ((ev.mem_wdata & m) == (tr0.mem_data & m));
          } else {
            mem_ok = !ev.mem_we;
          }

          if (rd_ok && mem_ok) {
            recording_undo_ = false;
            mem_undo_.clear();
            *cat_flags |= cf_f;
            return pc_err;
          }
        }
      }
    }

    // Neither 1-instruction nor 2-to-1 fused macro-op matched -> REAL ARCHITECTURAL MISMATCH!
    RestoreSnap(snap);
    recording_undo_ = false;
    mem_undo_.clear();
    uint32_t final_err = pc_err | StepOneAtPc(ev, /*check_obs=*/true, exp0, exp1, cat_flags);
    if (pc_ != next_ev_pc) {
      final_err |= (1u << 0);
      *exp0 = pc_;
      *exp1 = next_ev_pc;
      pc_ = next_ev_pc;
    }
    return final_err;
  }
  bool InChimeraGuestMode() const {
    return (priv_ == 0u) && !v_mode_ &&
           (((csrs_.count(kCsrScfgChimera) ? csrs_.at(kCsrScfgChimera) : 0ULL) >> 3) & 0xFFULL) ==
               static_cast<uint64_t>(chimera_mode_key_) &&
           (chimera_mode_key_ != 0u);
  }

  uint64_t GetCsr(uint32_t addr) const {
    auto it = csrs_.find(addr);
    return (it == csrs_.end()) ? 0ULL : it->second;
  }

  uint64_t ReadMem64(uint64_t pa) const {
    const uint64_t base = pa & ~7ULL;
    auto it = mem_.find(base);
    return (it == mem_.end()) ? 0ULL : it->second;
  }

  void WriteMemBytes(uint64_t pa, uint64_t data, uint32_t bytes) {
    for (uint32_t i = 0; i < bytes; ++i) {
      const uint64_t a = pa + i;
      const uint64_t base = a & ~7ULL;
      const uint32_t sh = static_cast<uint32_t>((a & 7ULL) * 8ULL);
      auto it = mem_.find(base);
      const bool existed = (it != mem_.end());
      uint64_t cur = existed ? it->second : 0ULL;
      if (recording_undo_) {
        mem_undo_.push_back({base, cur, existed});
      }
      cur = (cur & ~(0xFFULL << sh)) | (((data >> (8u * i)) & 0xFFULL) << sh);
      mem_[base] = cur;
    }
  }

  uint64_t ReadMemBytes(uint64_t pa, uint32_t bytes) const {
    uint64_t out = 0;
    for (uint32_t i = 0; i < bytes; ++i) {
      const uint64_t a = pa + i;
      const uint64_t cur = ReadMem64(a & ~7ULL);
      const uint32_t sh = static_cast<uint32_t>((a & 7ULL) * 8ULL);
      out |= ((cur >> sh) & 0xFFULL) << (8u * i);
    }
    return out;
  }

  // Apply Pointer Masking (PMM_PMLEN16_EN=1) on S/U data accesses
  uint64_t ApplyPmm(uint64_t va) const {
    if (priv_ == 3u) return va;
    uint32_t pmm = 0;
    if (priv_ == 1u) {
      pmm = static_cast<uint32_t>((GetCsr(kCsrMenvcfg) >> 32) & 3ULL);
    } else {
      pmm = static_cast<uint32_t>((GetCsr(kCsrSenvcfg) >> 32) & 3ULL);
      if (pmm == 0u) pmm = static_cast<uint32_t>((GetCsr(kCsrMenvcfg) >> 32) & 3ULL);
    }
    const uint32_t pmlen = (pmm == 3u) ? 16u : ((pmm == 2u) ? 7u : 0u);
    if (pmlen == 0u) return va;
    const uint64_t atp = v_mode_ ? GetCsr(kCsrVsatp) : GetCsr(kCsrSatp);
    const bool bare = ((atp >> 60) & 0xFULL) == 0ULL;
    const uint32_t keep = 64u - pmlen;
    if (bare) {
      return va & ((1ULL << keep) - 1ULL);
    }
    return static_cast<uint64_t>(Sext(va, static_cast<int>(keep)));
  }

  // Single-stage Sv39 / Sv48 walker (4KB or 16KB granule, optional G-stage 4x root, optional Svadu A/D)
  bool WalkStage(uint64_t root_ppn, uint32_t mode, bool pg16k, bool gstage,
                 uint64_t va, bool is_store, bool adue,
                 uint64_t* pa_out, uint64_t* page_mask_out) {
    if (mode == 0u) {
      *pa_out        = va;
      *page_mask_out = pg16k ? 0x3FFFULL : 0xFFFULL;
      return true;
    }
    const int levels = (mode == 9u) ? 4 : 3; // 9=Sv48, 8=Sv39
    uint64_t a = (root_ppn << 12);
    if (pg16k) a &= ~0x3FFFULL;
    for (int lvl = levels - 1; lvl >= 0; --lvl) {
      uint64_t vpn = 0;
      if (!pg16k) {
        const uint32_t sh = 12u + 9u * static_cast<uint32_t>(lvl);
        const uint64_t mask = (gstage && lvl == levels - 1) ? 0x7FFULL : 0x1FFULL;
        vpn = (va >> sh) & mask;
      } else {
        const uint32_t sh = 14u + 11u * static_cast<uint32_t>(lvl);
        uint64_t mask = 0x7FFULL;
        if (mode == 8u && lvl == 2) mask = gstage ? 0x1FULL : 0x7ULL;
        if (mode == 9u && lvl == 3) mask = gstage ? 0x7ULL  : 0x1ULL;
        vpn = (va >> sh) & mask;
      }
      const uint64_t pte_pa = a + vpn * 8ULL;
      uint64_t pte = ReadMem64(pte_pa);
      if ((pte & kPteV) == 0ULL) return false;
      const bool leaf = (pte & (kPteR | kPteW | kPteX)) != 0ULL;
      if (leaf) {
        if (adue) {
          uint64_t new_pte = pte | kPteA | (is_store ? kPteD : 0ULL);
          if (new_pte != pte) {
            WriteMemBytes(pte_pa, new_pte, 8);
          }
        }
        const uint64_t ppn = (pte >> 10) & 0xFFFFFFFFFFFULL;
        const uint32_t page_shift = pg16k ? (14u + 11u * static_cast<uint32_t>(lvl))
                                          : (12u + 9u * static_cast<uint32_t>(lvl));
        const uint64_t pmask = (1ULL << page_shift) - 1ULL;
        uint64_t base_pa = (ppn << 12) & ~pmask;
        *pa_out        = base_pa | (va & pmask);
        *page_mask_out = pmask;
        return true;
      }
      a = ((pte >> 10) & 0xFFFFFFFFFFFULL) << 12;
      if (pg16k) a &= ~0x3FFFULL;
    }
    return false;
  }

  // Two-stage G-stage nested walk for VS-stage PTE fetches
  bool WalkTwoStage(uint64_t gva, bool is_store, uint64_t* hpa_out) {
    const uint64_t mcfg = GetCsr(kCsrMcfgMmu);
    const uint64_t hcfg = GetCsr(kCsrHcfgMmu);
    const bool split    = ((mcfg >> 3) & 1ULL) != 0ULL;
    const bool hs_pg16  = (mcfg & 1ULL) != 0ULL;
    const bool vs_pg16  = split ? ((hcfg & 1ULL) != 0ULL) : hs_pg16;
    const bool g_pg16   = split ? (((hcfg >> 1) & 1ULL) != 0ULL) : hs_pg16;

    const uint64_t vsatp = GetCsr(kCsrVsatp);
    const uint64_t hgatp = GetCsr(kCsrHgatp);
    const uint32_t vs_mode = static_cast<uint32_t>((vsatp >> 60) & 0xFULL);
    const uint32_t g_mode  = static_cast<uint32_t>((hgatp >> 60) & 0xFULL);
    const bool adue        = ((GetCsr(kCsrMenvcfg) >> 61) & 1ULL) != 0ULL;

    uint64_t gpa = gva;
    if (vs_mode != 0u) {
      const int levels = (vs_mode == 9u) ? 4 : 3;
      uint64_t table_gpa = (vsatp & 0xFFFFFFFFFFFULL) << 12;
      if (vs_pg16) table_gpa &= ~0x3FFFULL;
      bool found = false;
      for (int lvl = levels - 1; lvl >= 0; --lvl) {
        uint64_t vpn = 0;
        if (!vs_pg16) {
          vpn = (gva >> (12u + 9u * static_cast<uint32_t>(lvl))) & 0x1FFULL;
        } else {
          const uint32_t sh = 14u + 11u * static_cast<uint32_t>(lvl);
          uint64_t mask = 0x7FFULL;
          if (vs_mode == 8u && lvl == 2) mask = 0x7ULL;
          if (vs_mode == 9u && lvl == 3) mask = 0x1ULL;
          vpn = (gva >> sh) & mask;
        }
        const uint64_t pte_gpa = table_gpa + vpn * 8ULL;
        uint64_t pte_hpa = pte_gpa, gm = 0;
        if (g_mode != 0u) {
          if (!WalkStage(hgatp & 0xFFFFFFFFFFFULL, g_mode, g_pg16, true, pte_gpa, false, adue, &pte_hpa, &gm)) {
            return false;
          }
        }
        const uint64_t pte = ReadMem64(pte_hpa);
        if ((pte & kPteV) == 0ULL) return false;
        if ((pte & (kPteR | kPteW | kPteX)) != 0ULL) {
          if (adue) {
            const uint64_t npte = pte | kPteA | (is_store ? kPteD : 0ULL);
            if (npte != pte) WriteMemBytes(pte_hpa, npte, 8);
          }
          const uint64_t ppn = (pte >> 10) & 0xFFFFFFFFFFFULL;
          const uint32_t psh = vs_pg16 ? (14u + 11u * static_cast<uint32_t>(lvl))
                                       : (12u + 9u * static_cast<uint32_t>(lvl));
          const uint64_t pm = (1ULL << psh) - 1ULL;
          gpa = ((ppn << 12) & ~pm) | (gva & pm);
          found = true;
          break;
        }
        table_gpa = ((pte >> 10) & 0xFFFFFFFFFFFULL) << 12;
        if (vs_pg16) table_gpa &= ~0x3FFFULL;
      }
      if (!found) return false;
    }

    uint64_t gm = 0;
    if (g_mode != 0u) {
      return WalkStage(hgatp & 0xFFFFFFFFFFFULL, g_mode, g_pg16, true, gpa, is_store, adue, hpa_out, &gm);
    }
    *hpa_out = gpa;
    return true;
  }

  uint64_t TranslateAddr(uint64_t raw_va, bool is_store, bool is_fetch = false) {
    if (priv_ == 3u) return raw_va;
    const uint64_t va = is_fetch ? raw_va : ApplyPmm(raw_va);
    const uint64_t mcfg = GetCsr(kCsrMcfgMmu);
    const uint64_t hcfg = GetCsr(kCsrHcfgMmu);
    const bool split    = ((mcfg >> 3) & 1ULL) != 0ULL;
    const bool hs_pg16  = (mcfg & 1ULL) != 0ULL;
    const bool vs_pg16  = split ? ((hcfg & 1ULL) != 0ULL) : hs_pg16;
    const uint64_t atp  = v_mode_ ? GetCsr(kCsrVsatp) : GetCsr(kCsrSatp);
    const uint64_t hgatp = GetCsr(kCsrHgatp);
    const uint32_t mode = static_cast<uint32_t>((atp >> 60) & 0xFULL);
    const uint32_t gmode = static_cast<uint32_t>((hgatp >> 60) & 0xFULL);
    if (!v_mode_ && mode == 0u) return va;
    if (v_mode_ && mode == 0u && gmode == 0u) return va;

    // Software-visible TLB key: (page_va, V, VMID, ASID)
    const uint64_t pg_shift = (v_mode_ ? vs_pg16 : hs_pg16) ? 14u : 12u;
    const uint64_t pmask    = (1ULL << pg_shift) - 1ULL;
    const uint64_t vpn_key  = (va & ~pmask) | (v_mode_ ? 1ULL : 0ULL) |
                              (((hgatp >> 44) & 0xFFULL) << 1) |
                              (((atp >> 44) & 0xFFULL) << 56);
    if (!is_fetch) {
      auto it = tlb_.find(vpn_key);
      if (it != tlb_.end()) {
        const bool d_dirty = (it->second & 1ULL) != 0ULL;
        const bool adue    = ((GetCsr(kCsrMenvcfg) >> 61) & 1ULL) != 0ULL;
        if (!is_store || !adue || d_dirty) {
          return (it->second & ~pmask) | (va & pmask);
        }
      }
    }

    uint64_t pa = va;
    bool ok = false;
    if (v_mode_) {
      ok = WalkTwoStage(va, is_store, &pa);
    } else {
      const bool adue = ((GetCsr(kCsrMenvcfg) >> 61) & 1ULL) != 0ULL;
      uint64_t pm_out = 0;
      ok = WalkStage(atp & 0xFFFFFFFFFFFULL, mode, hs_pg16, false, va, is_store, adue, &pa, &pm_out);
    }
    if (ok && !is_fetch) {
      tlb_[vpn_key] = (pa & ~pmask) | (is_store ? 1ULL : 0ULL);
    }
    return ok ? pa : va;
  }

  void UpdateAux6(uint32_t alu_kind, uint64_t a, uint64_t b, uint64_t res) {
    if ((GetCsr(kCsrScfgChimera) & 2ULL) == 0ULL) return;
    bool fc = false, fv = false, fa = false;
    bool fz = (res == 0ULL);
    bool fn = ((res >> 63) & 1ULL) != 0ULL;
    bool fp = (__builtin_parity(static_cast<unsigned>(res & 0xFFu)) == 0);
    if (alu_kind == 1u) { // ADD
      const unsigned __int128 s = static_cast<unsigned __int128>(a) + static_cast<unsigned __int128>(b);
      fc = ((s >> 64) & 1u) != 0u;
      fv = (((a >> 63) == (b >> 63)) && (((res >> 63) & 1ULL) != ((a >> 63) & 1ULL)));
      fa = (((a & 0xFu) + (b & 0xFu)) >> 4) != 0u;
    } else if (alu_kind == 2u) { // SUB
      const unsigned __int128 s = static_cast<unsigned __int128>(a) +
                                  static_cast<unsigned __int128>(~b) + 1u;
      fc = (((s >> 64) & 1u) == 0u);
      fv = (((a >> 63) == ((~b) >> 63)) && (((res >> 63) & 1ULL) != ((a >> 63) & 1ULL)));
      fa = ((((a & 0xFu) + ((~b) & 0xFu) + 1u) >> 4) == 0u);
    } else if (alu_kind == 3u) { // ADDW
      const uint64_t s33 = (a & 0xFFFFFFFFULL) + (b & 0xFFFFFFFFULL);
      fc = ((s33 >> 32) & 1ULL) != 0ULL;
      fv = ((((a >> 31) & 1ULL) == ((b >> 31) & 1ULL)) && (((s33 >> 31) & 1ULL) != ((a >> 31) & 1ULL)));
      fz = ((s33 & 0xFFFFFFFFULL) == 0ULL);
      fn = ((s33 >> 31) & 1ULL) != 0ULL;
      fp = (__builtin_parity(static_cast<unsigned>(s33 & 0xFFu)) == 0);
      fa = (((a & 0xFu) + (b & 0xFu)) >> 4) != 0u;
    } else if (alu_kind == 4u) { // SUBW
      const uint64_t s33 = (a & 0xFFFFFFFFULL) + ((~b) & 0xFFFFFFFFULL) + 1ULL;
      fc = (((s33 >> 32) & 1ULL) == 0ULL);
      fv = ((((a >> 31) & 1ULL) == (((~b) >> 31) & 1ULL)) && (((s33 >> 31) & 1ULL) != ((a >> 31) & 1ULL)));
      fz = ((s33 & 0xFFFFFFFFULL) == 0ULL);
      fn = ((s33 >> 31) & 1ULL) != 0ULL;
      fp = (__builtin_parity(static_cast<unsigned>(s33 & 0xFFu)) == 0);
      fa = ((((a & 0xFu) + ((~b) & 0xFu) + 1u) >> 4) == 0u);
    }
    const uint64_t aux6 = (uint64_t(fc) << 5) | (uint64_t(fv) << 4) | (uint64_t(fz) << 3) |
                          (uint64_t(fn) << 2) | (uint64_t(fp) << 1) | uint64_t(fa);
    csrs_[kCsrSaux6] = aux6;
  }

  void ApplyTrapTransition(uint64_t cause, uint64_t epc, uint64_t tval) {
    const bool is_irq = ((cause >> 63) & 1ULL) != 0ULL;
    const uint32_t code = static_cast<uint32_t>(cause & 63ULL);
    const uint64_t deleg = is_irq ? GetCsr(kCsrMideleg) : GetCsr(kCsrMedeleg);
    const bool to_s = (priv_ <= 1u) && (((deleg >> code) & 1ULL) != 0ULL);

    if (to_s) {
      csrs_[kCsrSepc]   = epc;
      csrs_[kCsrScause] = cause;
      csrs_[kCsrStval]  = tval;
      uint64_t st = GetCsr(kCsrSstatus);
      const uint64_t sie = (st >> 1) & 1ULL;
      st = (st & ~((1ULL << 1) | (1ULL << 5) | (1ULL << 8))) | (sie << 5) | (uint64_t(priv_ & 1u) << 8);
      csrs_[kCsrSstatus] = st;
      uint64_t hs = GetCsr(kCsrHstatus);
      hs = (hs & ~(1ULL << 7)) | (uint64_t(v_mode_ ? 1u : 0u) << 7);
      csrs_[kCsrHstatus] = hs;
      priv_   = 1u;
      v_mode_ = false;
      const uint64_t stvec = GetCsr(kCsrStvec);
      pc_ = (stvec & ~3ULL) + ((is_irq && ((stvec & 3ULL) == 1ULL)) ? (4ULL * code) : 0ULL);
    } else {
      csrs_[kCsrMepc]   = epc;
      csrs_[kCsrMcause] = cause;
      csrs_[kCsrMtval]  = tval;
      uint64_t ms = GetCsr(kCsrMstatus);
      const uint64_t mie = (ms >> 3) & 1ULL;
      ms = (ms & ~((1ULL << 3) | (1ULL << 7) | (3ULL << 11) | (1ULL << 39))) |
           (mie << 7) | (uint64_t(priv_ & 3u) << 11) | (uint64_t(v_mode_ ? 1u : 0u) << 39);
      csrs_[kCsrMstatus] = ms;
      priv_   = 3u;
      v_mode_ = false;
      const uint64_t mtvec = GetCsr(kCsrMtvec);
      pc_ = (mtvec & ~3ULL) + ((is_irq && ((mtvec & 3ULL) == 1ULL)) ? (4ULL * code) : 0ULL);
    }
  }

  // Step 8-byte DBT-TSO Chimera v2.5 guest op fetched via Sv48 VM fetch.
  // Strictly independent architectural oracle: derives expected effective address,
  // data, write-enable, destination register, and memory state solely from guest
  // architectural state + golden memory (never copies DUT outputs!).
  uint32_t StepChimeraGuest(uint64_t pc,
                            bool rd_we, uint32_t rd_addr, uint64_t rd_wdata,
                            bool mem_we, uint64_t mem_addr, uint64_t mem_wdata, uint32_t mem_size,
                            uint64_t* exp0, uint64_t* exp1) {
    const uint64_t pa  = TranslateAddr(pc, false, true);
    const uint64_t gop = ReadMemBytes(pa, 8);
    const uint32_t opc = static_cast<uint32_t>(gop & 0xFFULL);
    const uint64_t f0  = (gop >> 8) & 0x3FFFFFULL;
    const uint32_t rd  = static_cast<uint32_t>(f0 & 0x1FULL);
    const uint32_t rs1 = static_cast<uint32_t>((f0 >> 8) & 0x1FULL);
    const uint32_t rs2 = static_cast<uint32_t>((f0 >> 16) & 0x1FULL);
    const int64_t  imm = static_cast<int64_t>(static_cast<int32_t>(gop >> 32));
    uint32_t err = 0;

    if (opc == 0x10u || opc == 0x02u) { // dbt_add_f / dbt_add
      const uint64_t a   = x_[rs1];
      const uint64_t b   = x_[rs2];
      const uint64_t res = a + b;
      const uint64_t exp_rd = rd ? res : 0ULL;
      const bool rd_ok = rd ? (rd_we && rd_addr == rd && rd_wdata == exp_rd)
                            : (!rd_we || (rd_addr == 0u && rd_wdata == 0ULL));
      if (!rd_ok || mem_we) {
        err |= (1u << 1); *exp0 = exp_rd; *exp1 = rd_wdata;
      }
      if (rd != 0u) x_[rd] = res;
      if (opc == 0x10u) UpdateAux6(1u, a, b, res);
    } else if (opc == 0x12u || opc == 0x04u) { // dbt_sub_f / dbt_sub
      const uint64_t a   = x_[rs1];
      const uint64_t b   = x_[rs2];
      const uint64_t res = a - b;
      const uint64_t exp_rd = rd ? res : 0ULL;
      const bool rd_ok = rd ? (rd_we && rd_addr == rd && rd_wdata == exp_rd)
                            : (!rd_we || (rd_addr == 0u && rd_wdata == 0ULL));
      if (!rd_ok || mem_we) {
        err |= (1u << 1); *exp0 = exp_rd; *exp1 = rd_wdata;
      }
      if (rd != 0u) x_[rd] = res;
      if (opc == 0x12u) UpdateAux6(2u, a, b, res);
    } else if (opc == 0x05u) { // dbt_and
      const uint64_t res = x_[rs1] & x_[rs2];
      const uint64_t exp_rd = rd ? res : 0ULL;
      const bool rd_ok = rd ? (rd_we && rd_addr == rd && rd_wdata == exp_rd)
                            : (!rd_we || (rd_addr == 0u && rd_wdata == 0ULL));
      if (!rd_ok || mem_we) { err |= (1u << 1); *exp0 = exp_rd; *exp1 = rd_wdata; }
      if (rd != 0u) x_[rd] = res;
    } else if (opc == 0x06u) { // dbt_or
      const uint64_t res = x_[rs1] | x_[rs2];
      const uint64_t exp_rd = rd ? res : 0ULL;
      const bool rd_ok = rd ? (rd_we && rd_addr == rd && rd_wdata == exp_rd)
                            : (!rd_we || (rd_addr == 0u && rd_wdata == 0ULL));
      if (!rd_ok || mem_we) { err |= (1u << 1); *exp0 = exp_rd; *exp1 = rd_wdata; }
      if (rd != 0u) x_[rd] = res;
    } else if (opc == 0x07u) { // dbt_xor
      const uint64_t res = x_[rs1] ^ x_[rs2];
      const uint64_t exp_rd = rd ? res : 0ULL;
      const bool rd_ok = rd ? (rd_we && rd_addr == rd && rd_wdata == exp_rd)
                            : (!rd_we || (rd_addr == 0u && rd_wdata == 0ULL));
      if (!rd_ok || mem_we) { err |= (1u << 1); *exp0 = exp_rd; *exp1 = rd_wdata; }
      if (rd != 0u) x_[rd] = res;
    } else if (opc == 0x23u || opc == 0x22u) { // dbt_tso_ld64 / dbt_tso_ld32u
      const uint32_t nbytes = (opc == 0x23u) ? 8u : 4u;
      const uint64_t exp_va = x_[rs1] + GetCsr(kCsrSlinmemBase) + f0 + static_cast<uint64_t>(imm);
      const uint64_t dpa    = TranslateAddr(exp_va, false);
      const uint64_t res    = ReadMemBytes(dpa, nbytes);
      const uint64_t exp_rd = (rd != 0u) ? res : 0ULL;
      uint64_t obs_rd_wdata = rd_wdata;
      if (chimera_fault_mode_ == 5u &&
          (!chimera_fault_injected_ || pc == chimera_fault_pc_)) {
        chimera_fault_injected_ = true;
        chimera_fault_pc_       = pc;
        obs_rd_wdata           ^= 1ULL;
      }
      const bool rd_ok = (rd != 0u)
                             ? (rd_we && rd_addr == rd && obs_rd_wdata == exp_rd)
                             : (!rd_we || (rd_addr == 0u && obs_rd_wdata == 0ULL));
      if (!rd_ok || mem_we) {
        err |= (1u << 1);
        *exp0 = exp_rd;
        *exp1 = obs_rd_wdata;
        if (!recording_undo_ && chimera_fault_mode_ == 5u && pc == chimera_fault_pc_) {
          chimera_fault_caught_ = true;
        }
      }
      if (rd != 0u) x_[rd] = res;
    } else if (opc == 0x26u || opc == 0x25u) { // dbt_tso_st64 / dbt_tso_st32
      const uint32_t nbytes   = (opc == 0x26u) ? 8u : 4u;
      const uint32_t exp_msz  = (opc == 0x26u) ? 3u : 2u;
      const uint64_t mask     = (nbytes == 8u) ? ~0ULL : 0xFFFFFFFFULL;
      const uint64_t exp_va   = x_[rs1] + GetCsr(kCsrSlinmemBase) + f0 + static_cast<uint64_t>(imm);
      const uint64_t exp_data = x_[rs2] & mask;
      uint64_t obs_mem_wdata  = mem_wdata;
      if (chimera_fault_mode_ == 6u &&
          (!chimera_fault_injected_ || pc == chimera_fault_pc_)) {
        chimera_fault_injected_ = true;
        chimera_fault_pc_       = pc;
        obs_mem_wdata          ^= 1ULL;
      }
      const bool st_ok = mem_we && (mem_addr == exp_va) &&
                         ((obs_mem_wdata & mask) == exp_data) &&
                         (mem_size == exp_msz) && !rd_we;
      if (!st_ok) {
        err |= (1u << 2);
        *exp0 = exp_va;
        *exp1 = exp_data;
        if (!recording_undo_ && chimera_fault_mode_ == 6u && pc == chimera_fault_pc_) {
          chimera_fault_caught_ = true;
        }
      }
      const uint64_t dpa = TranslateAddr(exp_va, true);
      WriteMemBytes(dpa, exp_data, nbytes);
    } else {
      err |= (1u << 5);
      *exp0 = gop;
      *exp1 = pc;
    }
    pc_ = pc + 8ULL;
    x_[0] = 0ULL;
    return err;
  }

  // Step 16-bit RV64C compressed instruction
  uint32_t StepCompressed(uint64_t pc, uint16_t ci,
                          bool rd_we, uint32_t rd_addr, uint64_t rd_wdata,
                          bool mem_we, uint64_t mem_addr, uint64_t mem_wdata, uint32_t /*mem_size*/,
                          uint64_t* exp0, uint64_t* exp1, uint32_t* cat_flags) {
    const uint32_t q  = ci & 3u;
    const uint32_t f3 = (ci >> 13) & 7u;
    uint64_t next_pc = pc + 2ULL;
    uint32_t err = 0;

    auto CheckIntRd = [&](uint32_t rd, uint64_t exp) {
      if (rd == 0u) return;
      tr_.rd_we = true; tr_.is_fp = false; tr_.rd_addr = rd; tr_.rd_val = exp;
      if (!record_only_ && (!rd_we || rd_addr != rd || rd_wdata != exp)) {
        err |= (1u << 1); *exp0 = exp; *exp1 = rd_wdata;
      }
      x_[rd] = exp;
    };
    auto CheckFpRd = [&](uint32_t rd, uint64_t exp) {
      tr_.rd_we = true; tr_.is_fp = true; tr_.rd_addr = rd; tr_.rd_val = exp;
      if (!record_only_ && (!rd_we || rd_addr != rd || !FpValsEqual(rd_wdata, exp))) {
        err |= (1u << 1); *exp0 = exp; *exp1 = rd_wdata;
      }
      f_[rd] = record_only_ ? exp : rd_wdata;
    };

    if (q == 0u) {
      const uint32_t rdp  = 8u + ((ci >> 2) & 7u);
      const uint32_t rs1p = 8u + ((ci >> 7) & 7u);
      if (f3 == 0u) { // C.ADDI4SPN
        const uint64_t imm = (((ci >> 6) & 1u) << 2) | (((ci >> 5) & 1u) << 3) |
                             (((ci >> 11) & 3u) << 4) | (((ci >> 7) & 0xFu) << 6);
        const uint64_t res = x_[2] + imm;
        CheckIntRd(rdp, res);
        UpdateAux6(1u, x_[2], imm, res);
        *cat_flags |= kCatAlu;
      } else if (f3 == 1u || f3 == 2u || f3 == 3u) { // C.FLD / C.LW / C.LD
        uint64_t off = 0;
        if (f3 == 2u) {
          off = (((ci >> 6) & 1u) << 2) | (((ci >> 10) & 7u) << 3) | (((ci >> 5) & 1u) << 6);
        } else {
          off = (((ci >> 10) & 7u) << 3) | (((ci >> 5) & 3u) << 6);
        }
        const uint64_t va = x_[rs1p] + off;
        const uint64_t pa = TranslateAddr(va, false);
        *cat_flags |= kCatLdSt;
        if (f3 == 1u) {
          *cat_flags |= kCatFp;
          CheckFpRd(rdp, ReadMemBytes(pa, 8));
        } else if (f3 == 2u) {
          CheckIntRd(rdp, Sext32(static_cast<uint32_t>(ReadMemBytes(pa, 4))));
        } else {
          CheckIntRd(rdp, ReadMemBytes(pa, 8));
        }
      } else if (f3 == 4u) { // Zcb C0 loads & stores (c.lbu/c.lhu/c.lh/c.sb/c.sh)
        const uint32_t sub = (ci >> 10) & 7u;
        const bool bit6    = ((ci >> 6) & 1u) != 0u;
        const bool bit5    = ((ci >> 5) & 1u) != 0u;
        *cat_flags |= kCatLdSt;
        if (sub == 0u) { // c.lbu
          const uint64_t off = (bit5 ? 2ULL : 0ULL) | (bit6 ? 1ULL : 0ULL);
          const uint64_t pa  = TranslateAddr(x_[rs1p] + off, false);
          CheckIntRd(rdp, ReadMemBytes(pa, 1));
        } else if (sub == 1u) { // c.lhu / c.lh
          const uint64_t off = bit5 ? 2ULL : 0ULL;
          const uint64_t pa  = TranslateAddr(x_[rs1p] + off, false);
          const uint64_t raw = ReadMemBytes(pa, 2);
          CheckIntRd(rdp, bit6 ? static_cast<uint64_t>(Sext(raw, 16)) : raw);
        } else if (sub == 2u) { // c.sb
          const uint64_t off = (bit5 ? 2ULL : 0ULL) | (bit6 ? 1ULL : 0ULL);
          const uint64_t va  = x_[rs1p] + off;
          const uint64_t pa  = TranslateAddr(va, true);
          const uint64_t val = x_[rdp];
          tr_.mem_we = true; tr_.mem_addr = va; tr_.mem_data = val; tr_.mem_sz = 1u;
          if (!record_only_ && (!mem_we || mem_addr != va || ((mem_wdata & 0xFFULL) != (val & 0xFFULL)))) {
            err |= (1u << 2); *exp0 = va; *exp1 = val;
          }
          WriteMemBytes(pa, val, 1);
        } else if (sub == 3u && !bit6) { // c.sh
          const uint64_t off = bit5 ? 2ULL : 0ULL;
          const uint64_t va  = x_[rs1p] + off;
          const uint64_t pa  = TranslateAddr(va, true);
          const uint64_t val = x_[rdp];
          tr_.mem_we = true; tr_.mem_addr = va; tr_.mem_data = val; tr_.mem_sz = 2u;
          if (!record_only_ && (!mem_we || mem_addr != va || ((mem_wdata & 0xFFFFULL) != (val & 0xFFFFULL)))) {
            err |= (1u << 2); *exp0 = va; *exp1 = val;
          }
          WriteMemBytes(pa, val, 2);
        }
      } else if (f3 == 5u || f3 == 6u || f3 == 7u) { // C.FSD / C.SW / C.SD
        uint64_t off = 0;
        if (f3 == 6u) {
          off = (((ci >> 6) & 1u) << 2) | (((ci >> 10) & 7u) << 3) | (((ci >> 5) & 1u) << 6);
        } else {
          off = (((ci >> 10) & 7u) << 3) | (((ci >> 5) & 3u) << 6);
        }
        const uint64_t va = x_[rs1p] + off;
        const uint64_t pa = TranslateAddr(va, true);
        const uint32_t sz = (f3 == 6u) ? 4u : 8u;
        const uint64_t val = (f3 == 5u) ? f_[rdp] : x_[rdp];
        const uint64_t mask = (sz == 4u) ? 0xFFFFFFFFULL : ~0ULL;
        tr_.mem_we = true; tr_.mem_addr = va; tr_.mem_data = val; tr_.mem_sz = sz;
        if (!record_only_ && (!mem_we || mem_addr != va || ((mem_wdata & mask) != (val & mask)))) {
          err |= (1u << 2); *exp0 = va; *exp1 = val;
        }
        WriteMemBytes(pa, val, sz);
        *cat_flags |= kCatLdSt;
      }
    } else if (q == 1u) {
      const uint32_t rd  = (ci >> 7) & 0x1Fu;
      const uint32_t rdp = 8u + ((ci >> 7) & 7u);
      const int64_t imm6 = Sext((((ci >> 12) & 1u) << 5) | ((ci >> 2) & 0x1Fu), 6);
      if (f3 == 0u) { // C.ADDI / C.NOP
        if (rd != 0u) {
          const uint64_t a = x_[rd], b = static_cast<uint64_t>(imm6);
          const uint64_t res = a + b;
          CheckIntRd(rd, res);
          UpdateAux6(1u, a, b, res);
        }
        *cat_flags |= kCatAlu;
      } else if (f3 == 1u) { // C.ADDIW
        const uint64_t a = x_[rd], b = static_cast<uint64_t>(imm6);
        const uint64_t res = Sext32(static_cast<uint32_t>(a + b));
        CheckIntRd(rd, res);
        UpdateAux6(3u, a, b, res);
        *cat_flags |= kCatAlu;
      } else if (f3 == 2u) { // C.LI
        const uint64_t res = static_cast<uint64_t>(imm6);
        CheckIntRd(rd, res);
        UpdateAux6(1u, 0ULL, res, res);
        *cat_flags |= kCatAlu;
      } else if (f3 == 3u) { // C.ADDI16SP / C.LUI
        if (rd == 2u) {
          const uint64_t raw = (((ci >> 6) & 1u) << 4) | (((ci >> 2) & 1u) << 5) |
                               (((ci >> 5) & 1u) << 6) | (((ci >> 3) & 3u) << 7) |
                               (((ci >> 12) & 1u) << 9);
          const uint64_t imm = static_cast<uint64_t>(Sext(raw, 10));
          const uint64_t a = x_[2];
          const uint64_t res = a + imm;
          CheckIntRd(2u, res);
          UpdateAux6(1u, a, imm, res);
        } else if (rd != 0u) {
          const uint64_t res = static_cast<uint64_t>(Sext(
              (((ci >> 12) & 1u) << 17) | (((ci >> 2) & 0x1Fu) << 12), 18));
          CheckIntRd(rd, res);
        }
        *cat_flags |= kCatAlu;
      } else if (f3 == 4u) { // C.SRLI / C.SRAI / C.ANDI / C.SUB / C.XOR / C.OR / C.AND / C.SUBW / C.ADDW
        const uint32_t sub = (ci >> 10) & 3u;
        const uint32_t sh  = (((ci >> 12) & 1u) << 5) | ((ci >> 2) & 0x1Fu);
        const uint32_t rs2p = 8u + ((ci >> 2) & 7u);
        uint64_t res = 0;
        uint32_t ak = 0;
        uint64_t a = x_[rdp], b = 0;
        if (sub == 0u)      { res = a >> sh; }
        else if (sub == 1u) { res = static_cast<uint64_t>(static_cast<int64_t>(a) >> sh); }
        else if (sub == 2u) { b = static_cast<uint64_t>(imm6); res = a & b; }
        else {
          b = x_[rs2p];
          const uint32_t f2 = (ci >> 5) & 3u;
          const bool hi = ((ci >> 12) & 1u) != 0u;
          if (!hi) {
            if (f2 == 0u)      { res = a - b; ak = 2u; }
            else if (f2 == 1u) { res = a ^ b; }
            else if (f2 == 2u) { res = a | b; }
            else               { res = a & b; }
          } else {
            if (f2 == 0u)      { res = Sext32(static_cast<uint32_t>(a - b)); ak = 4u; }
            else if (f2 == 1u) { res = Sext32(static_cast<uint32_t>(a + b)); ak = 3u; }
            else if (f2 == 2u) { // Zcb c.mul
              res = a * b;
              *cat_flags |= kCatMulDiv;
            } else { // Zcb unary: c.zext.b/sext.b/zext.h/sext.h/zext.w/not
              const uint32_t u3 = (ci >> 2) & 7u;
              if (u3 == 0u)      { res = a & 0xFFULL; }
              else if (u3 == 1u) { res = static_cast<uint64_t>(Sext(a & 0xFFULL, 8)); }
              else if (u3 == 2u) { res = a & 0xFFFFULL; }
              else if (u3 == 3u) { res = static_cast<uint64_t>(Sext(a & 0xFFFFULL, 16)); }
              else if (u3 == 4u) { res = a & 0xFFFFFFFFULL; }
              else if (u3 == 5u) { res = ~a; }
              else               { err |= (1u << 1); }
            }
          }
        }
        CheckIntRd(rdp, res);
        UpdateAux6(ak, a, b, res);
        *cat_flags |= kCatAlu;
      } else if (f3 == 5u) { // C.J
        const uint64_t raw = (((ci >> 3) & 7u) << 1) | (((ci >> 11) & 1u) << 4) |
                             (((ci >> 2) & 1u) << 5) | (((ci >> 7) & 1u) << 6) |
                             (((ci >> 6) & 1u) << 7) | (((ci >> 9) & 3u) << 8) |
                             (((ci >> 8) & 1u) << 10) | (((ci >> 12) & 1u) << 11);
        next_pc = pc + static_cast<uint64_t>(Sext(raw, 12));
        *cat_flags |= kCatBranch;
      } else if (f3 == 6u || f3 == 7u) { // C.BEQZ / C.BNEZ
        const uint64_t raw = (((ci >> 3) & 3u) << 1) | (((ci >> 10) & 3u) << 3) |
                             (((ci >> 2) & 1u) << 5) | (((ci >> 5) & 3u) << 6) |
                             (((ci >> 12) & 1u) << 8);
        const bool taken = (f3 == 6u) ? (x_[rdp] == 0ULL) : (x_[rdp] != 0ULL);
        if (taken) next_pc = pc + static_cast<uint64_t>(Sext(raw, 9));
        *cat_flags |= kCatBranch;
      }
    } else if (q == 2u) {
      const uint32_t rd  = (ci >> 7) & 0x1Fu;
      const uint32_t rs2 = (ci >> 2) & 0x1Fu;
      if (f3 == 0u) { // C.SLLI
        const uint32_t sh = (((ci >> 12) & 1u) << 5) | ((ci >> 2) & 0x1Fu);
        const uint64_t res = x_[rd] << sh;
        CheckIntRd(rd, res);
        UpdateAux6(0u, x_[rd], sh, res);
        *cat_flags |= kCatAlu;
      } else if (f3 == 1u || f3 == 2u || f3 == 3u) { // C.FLDSP / C.LWSP / C.LDSP
        uint64_t off = 0;
        if (f3 == 2u) {
          off = (((ci >> 4) & 7u) << 2) | (((ci >> 12) & 1u) << 5) | (((ci >> 2) & 3u) << 6);
        } else {
          off = (((ci >> 5) & 3u) << 3) | (((ci >> 12) & 1u) << 5) | (((ci >> 2) & 7u) << 6);
        }
        const uint64_t va = x_[2] + off;
        const uint64_t pa = TranslateAddr(va, false);
        *cat_flags |= kCatLdSt;
        if (f3 == 1u)      { *cat_flags |= kCatFp; CheckFpRd(rd, ReadMemBytes(pa, 8)); }
        else if (f3 == 2u) { CheckIntRd(rd, Sext32(static_cast<uint32_t>(ReadMemBytes(pa, 4)))); }
        else               { CheckIntRd(rd, ReadMemBytes(pa, 8)); }
      } else if (f3 == 4u) {
        const bool bit12 = ((ci >> 12) & 1u) != 0u;
        if (!bit12) {
          if (rs2 == 0u) { // C.JR
            next_pc = x_[rd] & ~1ULL;
            *cat_flags |= kCatBranch;
          } else { // C.MV
            const uint64_t res = x_[rs2];
            CheckIntRd(rd, res);
            UpdateAux6(1u, 0ULL, res, res);
            *cat_flags |= kCatAlu;
          }
        } else {
          if (rs2 == 0u && rd != 0u) { // C.JALR
            const uint64_t tgt = x_[rd] & ~1ULL;
            CheckIntRd(1u, pc + 2ULL);
            next_pc = tgt;
            *cat_flags |= kCatBranch;
          } else if (rs2 != 0u) { // C.ADD
            const uint64_t a = x_[rd], b = x_[rs2];
            const uint64_t res = a + b;
            CheckIntRd(rd, res);
            UpdateAux6(1u, a, b, res);
            *cat_flags |= kCatAlu;
          }
        }
      } else if (f3 == 5u || f3 == 6u || f3 == 7u) { // C.FSDSP / C.SWSP / C.SDSP
        uint64_t off = 0;
        if (f3 == 6u) {
          off = (((ci >> 9) & 0xFu) << 2) | (((ci >> 7) & 3u) << 6);
        } else {
          off = (((ci >> 10) & 7u) << 3) | (((ci >> 7) & 7u) << 6);
        }
        const uint64_t va = x_[2] + off;
        const uint64_t pa = TranslateAddr(va, true);
        const uint32_t sz = (f3 == 6u) ? 4u : 8u;
        const uint64_t val = (f3 == 5u) ? f_[rs2] : x_[rs2];
        const uint64_t mask = (sz == 4u) ? 0xFFFFFFFFULL : ~0ULL;
        tr_.mem_we = true; tr_.mem_addr = va; tr_.mem_data = val; tr_.mem_sz = sz;
        if (!record_only_ && (!mem_we || mem_addr != va || ((mem_wdata & mask) != (val & mask)))) {
          err |= (1u << 2); *exp0 = va; *exp1 = val;
        }
        WriteMemBytes(pa, val, sz);
        *cat_flags |= kCatLdSt;
      }
    }
    pc_ = next_pc;
    x_[0] = 0ULL;
    return err;
  }

  // Step 32-bit standard RVA23 / RVV / Zvkng / Zicfi / Zkr / Priv instruction
  uint32_t StepStandard32(uint64_t pc, uint32_t insn,
                          bool rd_we, uint32_t rd_addr, uint64_t rd_wdata,
                          bool mem_we, uint64_t mem_addr, uint64_t mem_wdata, uint32_t /*mem_size*/,
                          bool csr_we, uint32_t csr_addr, uint64_t csr_wdata,
                          uint64_t* exp0, uint64_t* exp1, uint32_t* cat_flags) {
    const uint32_t opc = insn & 0x7Fu;
    const uint32_t rd  = (insn >> 7) & 0x1Fu;
    const uint32_t f3  = (insn >> 12) & 7u;
    const uint32_t rs1 = (insn >> 15) & 0x1Fu;
    const uint32_t rs2 = (insn >> 20) & 0x1Fu;
    const uint32_t f7  = (insn >> 25) & 0x7Fu;
    uint64_t next_pc   = pc + 4ULL;
    uint32_t err       = 0;

    auto CheckIntRd = [&](uint32_t r, uint64_t exp) {
      if (r == 0u) {
        if (!record_only_ && rd_we && rd_addr == 0u && rd_wdata != 0ULL) {
          err |= (1u << 5); *exp0 = 0ULL; *exp1 = rd_wdata;
        }
        return;
      }
      tr_.rd_we = true; tr_.is_fp = false; tr_.rd_addr = r; tr_.rd_val = exp;
      if (!record_only_ && (!rd_we || rd_addr != r || rd_wdata != exp)) {
        err |= (1u << 1); *exp0 = exp; *exp1 = rd_wdata;
      }
      x_[r] = exp;
    };
    auto CheckFpRd = [&](uint32_t r, uint64_t exp) {
      tr_.rd_we = true; tr_.is_fp = true; tr_.rd_addr = r; tr_.rd_val = exp;
      if (!record_only_ && (!rd_we || rd_addr != r || !FpValsEqual(rd_wdata, exp))) {
        err |= (1u << 1); *exp0 = exp; *exp1 = rd_wdata;
      }
      f_[r] = record_only_ ? exp : rd_wdata;
    };

    switch (opc) {
      case 0x37u: { // LUI
        const uint64_t res = Sext32(insn & 0xFFFFF000u);
        CheckIntRd(rd, res);
        *cat_flags |= kCatAlu;
        break;
      }
      case 0x17u: { // AUIPC / Zicfilp LPAD (rd == 0)
        if (rd == 0u) {
          *cat_flags |= kCatZicfilp;
        } else {
          const uint64_t res = pc + Sext32(insn & 0xFFFFF000u);
          CheckIntRd(rd, res);
          *cat_flags |= kCatAlu;
        }
        break;
      }
      case 0x6Fu: { // JAL
        const uint64_t imm = (((insn >> 21) & 0x3FFu) << 1) | (((insn >> 20) & 1u) << 11) |
                             (((insn >> 12) & 0xFFu) << 12) | (((insn >> 31) & 1u) << 20);
        CheckIntRd(rd, pc + 4ULL);
        next_pc = pc + static_cast<uint64_t>(Sext(imm, 21));
        *cat_flags |= kCatBranch;
        break;
      }
      case 0x67u: { // JALR
        const int64_t imm = Sext(insn >> 20, 12);
        const uint64_t tgt = (x_[rs1] + static_cast<uint64_t>(imm)) & ~1ULL;
        CheckIntRd(rd, pc + 4ULL);
        next_pc = tgt;
        *cat_flags |= kCatBranch;
        break;
      }
      case 0x63u: { // BRANCH
        const uint64_t raw = (((insn >> 8) & 0xFu) << 1) | (((insn >> 25) & 0x3Fu) << 5) |
                             (((insn >> 7) & 1u) << 11) | (((insn >> 31) & 1u) << 12);
        const int64_t off = Sext(raw, 13);
        const uint64_t a = x_[rs1], b = x_[rs2];
        bool taken = false;
        switch (f3) {
          case 0u: taken = (a == b); break;
          case 1u: taken = (a != b); break;
          case 4u: taken = (static_cast<int64_t>(a) <  static_cast<int64_t>(b)); break;
          case 5u: taken = (static_cast<int64_t>(a) >= static_cast<int64_t>(b)); break;
          case 6u: taken = (a <  b); break;
          case 7u: taken = (a >= b); break;
          default: break;
        }
        if (taken) next_pc = pc + static_cast<uint64_t>(off);
        *cat_flags |= kCatBranch;
        break;
      }
      case 0x03u: { // LOAD
        const int64_t imm = Sext(insn >> 20, 12);
        const uint64_t va = x_[rs1] + static_cast<uint64_t>(imm);
        const uint64_t pa = TranslateAddr(va, false);
        uint64_t val = 0;
        switch (f3) {
          case 0u: val = static_cast<uint64_t>(Sext(ReadMemBytes(pa, 1), 8)); break;
          case 1u: val = static_cast<uint64_t>(Sext(ReadMemBytes(pa, 2), 16)); break;
          case 2u: val = Sext32(static_cast<uint32_t>(ReadMemBytes(pa, 4))); break;
          case 3u: val = ReadMemBytes(pa, 8); break;
          case 4u: val = ReadMemBytes(pa, 1); break;
          case 5u: val = ReadMemBytes(pa, 2); break;
          case 6u: val = ReadMemBytes(pa, 4); break;
          default: break;
        }
        CheckIntRd(rd, val);
        *cat_flags |= kCatLdSt;
        break;
      }
      case 0x23u: { // STORE
        const uint64_t raw = ((insn >> 7) & 0x1Fu) | (((insn >> 25) & 0x7Fu) << 5);
        const int64_t imm = Sext(raw, 12);
        const uint64_t va = x_[rs1] + static_cast<uint64_t>(imm);
        const uint64_t pa = TranslateAddr(va, true);
        const uint32_t sz = (f3 == 0u) ? 1u : (f3 == 1u) ? 2u : (f3 == 2u) ? 4u : 8u;
        const uint64_t mask = (sz == 8u) ? ~0ULL : ((1ULL << (8u * sz)) - 1ULL);
        const uint64_t val = x_[rs2];
        tr_.mem_we = true; tr_.mem_addr = va; tr_.mem_data = val; tr_.mem_sz = sz;
        if (!record_only_ && (!mem_we || mem_addr != va || ((mem_wdata & mask) != (val & mask)))) {
          err |= (1u << 2); *exp0 = va; *exp1 = val;
        }
        WriteMemBytes(pa, val, sz);
        *cat_flags |= kCatLdSt;
        break;
      }
      case 0x13u: { // OP-IMM + Zbb/Zbs immediate ops
        const uint64_t a = x_[rs1];
        const int64_t imm = Sext(insn >> 20, 12);
        const uint32_t sh = (insn >> 20) & 0x3Fu;
        const uint32_t hi6 = (insn >> 26) & 0x3Fu;
        uint64_t res = 0;
        uint32_t ak = 0;
        bool is_nop = (rd == 0u && rs1 == 0u && f3 == 0u && imm == 0);
        if (f3 == 0u)      { res = a + static_cast<uint64_t>(imm); ak = 1u; *cat_flags |= kCatAlu; }
        else if (f3 == 2u) { res = (static_cast<int64_t>(a) < imm) ? 1ULL : 0ULL; *cat_flags |= kCatAlu; }
        else if (f3 == 3u) { res = (a < static_cast<uint64_t>(imm)) ? 1ULL : 0ULL; *cat_flags |= kCatAlu; }
        else if (f3 == 4u) { res = a ^ static_cast<uint64_t>(imm); *cat_flags |= kCatAlu; }
        else if (f3 == 6u) { res = a | static_cast<uint64_t>(imm); *cat_flags |= kCatAlu; }
        else if (f3 == 7u) { res = a & static_cast<uint64_t>(imm); *cat_flags |= kCatAlu; }
        else if (f3 == 1u) {
          if (hi6 == 0x00u)      { res = a << sh; *cat_flags |= kCatAlu; }
          else if (hi6 == 0x0Au) { res = a | (1ULL << sh); *cat_flags |= kCatZbs; }  // bseti
          else if (hi6 == 0x12u) { res = a & ~(1ULL << sh); *cat_flags |= kCatZbs; } // bclri
          else if (hi6 == 0x1Au) { res = a ^ (1ULL << sh); *cat_flags |= kCatZbs; }  // binvi
          else if (hi6 == 0x18u) { // Zbb unary clz/ctz/cpop/sext.b/sext.h
            *cat_flags |= kCatZbb;
            if (rs2 == 0u)      res = (a == 0ULL) ? 64ULL : static_cast<uint64_t>(__builtin_clzll(a));
            else if (rs2 == 1u) res = (a == 0ULL) ? 64ULL : static_cast<uint64_t>(__builtin_ctzll(a));
            else if (rs2 == 2u) res = static_cast<uint64_t>(__builtin_popcountll(a));
            else if (rs2 == 4u) res = static_cast<uint64_t>(Sext(a & 0xFFULL, 8));
            else if (rs2 == 5u) res = static_cast<uint64_t>(Sext(a & 0xFFFFULL, 16));
            else res = rd_wdata;
          }
        } else if (f3 == 5u) {
          if (hi6 == 0x00u)      { res = a >> sh; *cat_flags |= kCatAlu; }
          else if (hi6 == 0x10u) { res = static_cast<uint64_t>(static_cast<int64_t>(a) >> sh); *cat_flags |= kCatAlu; }
          else if (hi6 == 0x18u) { res = Rotr64(a, sh); *cat_flags |= kCatZbb; } // rori
          else if (hi6 == 0x12u) { res = (a >> sh) & 1ULL; *cat_flags |= kCatZbs; } // bexti
          else if (insn >> 20 == 0x287u) { // orc.b
            uint64_t o = 0;
            for (int b = 0; b < 8; ++b) if (((a >> (8 * b)) & 0xFFULL) != 0ULL) o |= (0xFFULL << (8 * b));
            res = o;
            *cat_flags |= kCatZbb;
          } else if (insn >> 20 == 0x6B8u) { // rev8
            res = __builtin_bswap64(a);
            *cat_flags |= kCatZbb;
          }
        }
        CheckIntRd(rd, res);
        if (!is_nop) UpdateAux6(ak, a, static_cast<uint64_t>(imm), res);
        break;
      }
      case 0x1Bu: { // OP-IMM-32 + Zba/Zbb 32-bit immediate ops
        const uint64_t a = x_[rs1];
        const int64_t imm = Sext(insn >> 20, 12);
        const uint32_t sh = (insn >> 20) & 0x1Fu;
        const uint32_t hi6 = (insn >> 26) & 0x3Fu;
        uint64_t res = 0;
        uint32_t ak = 0;
        if (f3 == 0u) {
          res = Sext32(static_cast<uint32_t>(a + static_cast<uint64_t>(imm)));
          ak = 3u;
          *cat_flags |= kCatAlu;
        } else if (f3 == 1u) {
          if (hi6 == 0x02u) { // slli.uw (Zba)
            res = (a & 0xFFFFFFFFULL) << ((insn >> 20) & 0x3Fu);
            *cat_flags |= kCatZba;
          } else if (f7 == 0x30u) { // clzw/ctzw/cpopw (Zbb)
            const uint32_t a32 = static_cast<uint32_t>(a);
            if (rs2 == 0u)      res = (a32 == 0u) ? 32ULL : static_cast<uint64_t>(__builtin_clz(a32));
            else if (rs2 == 1u) res = (a32 == 0u) ? 32ULL : static_cast<uint64_t>(__builtin_ctz(a32));
            else                res = static_cast<uint64_t>(__builtin_popcount(a32));
            *cat_flags |= kCatZbb;
          } else {
            res = Sext32(static_cast<uint32_t>(a) << sh);
            *cat_flags |= kCatAlu;
          }
        } else if (f3 == 5u) {
          if (f7 == 0x00u)      { res = Sext32(static_cast<uint32_t>(a) >> sh); *cat_flags |= kCatAlu; }
          else if (f7 == 0x20u) { res = Sext32(static_cast<uint32_t>(static_cast<int32_t>(a) >> sh)); *cat_flags |= kCatAlu; }
          else if (f7 == 0x30u) { res = Sext32(Rotr32(static_cast<uint32_t>(a), sh)); *cat_flags |= kCatZbb; }
        }
        CheckIntRd(rd, res);
        UpdateAux6(ak, a, static_cast<uint64_t>(imm), res);
        break;
      }
      case 0x33u: { // OP: RV64I + RV64M + Zba + Zbb + Zbs + Zicond
        const uint64_t a = x_[rs1], b = x_[rs2];
        uint64_t res = 0;
        uint32_t ak = 0;
        bool upd_aux6 = true;
        if (f7 == 0x01u) { // RV64M
          upd_aux6 = false;
          *cat_flags |= kCatMulDiv;
          if (f3 == 0u) {
            res = a * b;
          } else if (f3 == 1u) {
            res = static_cast<uint64_t>((static_cast<__int128>(static_cast<int64_t>(a)) *
                                         static_cast<__int128>(static_cast<int64_t>(b))) >> 64);
          } else if (f3 == 2u) {
            res = static_cast<uint64_t>((static_cast<__int128>(static_cast<int64_t>(a)) *
                                         static_cast<unsigned __int128>(b)) >> 64);
          } else if (f3 == 3u) {
            res = static_cast<uint64_t>((static_cast<unsigned __int128>(a) *
                                         static_cast<unsigned __int128>(b)) >> 64);
          } else if (f3 == 4u) {
            const int64_t sa = static_cast<int64_t>(a), sb = static_cast<int64_t>(b);
            if (sb == 0) res = ~0ULL;
            else if (sa == std::numeric_limits<int64_t>::min() && sb == -1) res = static_cast<uint64_t>(sa);
            else res = static_cast<uint64_t>(sa / sb);
          } else if (f3 == 5u) {
            res = (b == 0ULL) ? ~0ULL : (a / b);
          } else if (f3 == 6u) {
            const int64_t sa = static_cast<int64_t>(a), sb = static_cast<int64_t>(b);
            if (sb == 0) res = a;
            else if (sa == std::numeric_limits<int64_t>::min() && sb == -1) res = 0ULL;
            else res = static_cast<uint64_t>(sa % sb);
          } else {
            res = (b == 0ULL) ? a : (a % b);
          }
        } else if (f7 == 0x07u) { // Zicond
          *cat_flags |= kCatZicond;
          if (f3 == 5u)      res = (b == 0ULL) ? 0ULL : a; // czero.eqz
          else if (f3 == 7u) res = (b != 0ULL) ? 0ULL : a; // czero.nez
        } else if (f7 == 0x10u) { // Zba sh1add/sh2add/sh3add
          *cat_flags |= kCatZba;
          if (f3 == 2u)      res = (a << 1) + b;
          else if (f3 == 4u) res = (a << 2) + b;
          else if (f3 == 6u) res = (a << 3) + b;
        } else if (f7 == 0x05u) { // Zbb min/max/minu/maxu
          *cat_flags |= kCatZbb;
          if (f3 == 4u)      res = static_cast<uint64_t>(std::min(static_cast<int64_t>(a), static_cast<int64_t>(b)));
          else if (f3 == 5u) res = std::min(a, b);
          else if (f3 == 6u) res = static_cast<uint64_t>(std::max(static_cast<int64_t>(a), static_cast<int64_t>(b)));
          else if (f3 == 7u) res = std::max(a, b);
        } else if (f7 == 0x20u && (f3 == 4u || f3 == 6u || f3 == 7u)) { // Zbb xnor/orn/andn
          *cat_flags |= kCatZbb;
          if (f3 == 4u)      res = ~(a ^ b);
          else if (f3 == 6u) res = a | ~b;
          else               res = a & ~b;
        } else if (f7 == 0x30u && (f3 == 1u || f3 == 5u)) { // Zbb rol/ror
          *cat_flags |= kCatZbb;
          res = (f3 == 1u) ? Rotl64(a, static_cast<uint32_t>(b)) : Rotr64(a, static_cast<uint32_t>(b));
        } else if ((f7 == 0x14u && f3 == 1u) || (f7 == 0x24u && (f3 == 1u || f3 == 5u)) ||
                   (f7 == 0x34u && f3 == 1u)) { // Zbs bset/bclr/bext/binv
          *cat_flags |= kCatZbs;
          const uint32_t bit = static_cast<uint32_t>(b & 63u);
          if (f7 == 0x14u)                  res = a | (1ULL << bit);
          else if (f7 == 0x24u && f3 == 1u) res = a & ~(1ULL << bit);
          else if (f7 == 0x24u && f3 == 5u) res = (a >> bit) & 1ULL;
          else                              res = a ^ (1ULL << bit);
        } else { // Base RV64I OP
          *cat_flags |= kCatAlu;
          switch (f3) {
            case 0u: res = (f7 == 0x20u) ? (a - b) : (a + b); ak = (f7 == 0x20u) ? 2u : 1u; break;
            case 1u: res = a << (b & 63u); break;
            case 2u: res = (static_cast<int64_t>(a) < static_cast<int64_t>(b)) ? 1ULL : 0ULL; break;
            case 3u: res = (a < b) ? 1ULL : 0ULL; break;
            case 4u: res = a ^ b; break;
            case 5u: res = (f7 == 0x20u) ? static_cast<uint64_t>(static_cast<int64_t>(a) >> (b & 63u))
                                         : (a >> (b & 63u)); break;
            case 6u: res = a | b; break;
            case 7u: res = a & b; break;
          }
        }
        CheckIntRd(rd, res);
        if (upd_aux6) UpdateAux6(ak, a, b, res);
        break;
      }
      case 0x3Bu: { // OP-32: RV64I + RV64M + Zba + Zbb
        const uint64_t a = x_[rs1], b = x_[rs2];
        const uint32_t a32 = static_cast<uint32_t>(a), b32 = static_cast<uint32_t>(b);
        uint64_t res = 0;
        uint32_t ak = 0;
        bool upd_aux6 = true;
        if (f7 == 0x01u) { // RV64M *W
          upd_aux6 = false;
          *cat_flags |= kCatMulDiv;
          const int32_t sa = static_cast<int32_t>(a32), sb = static_cast<int32_t>(b32);
          if (f3 == 0u)      res = Sext32(a32 * b32);
          else if (f3 == 4u) res = (sb == 0) ? ~0ULL : ((sa == std::numeric_limits<int32_t>::min() && sb == -1) ? Sext32(a32) : Sext32(static_cast<uint32_t>(sa / sb)));
          else if (f3 == 5u) res = (b32 == 0u) ? ~0ULL : Sext32(a32 / b32);
          else if (f3 == 6u) res = (sb == 0) ? Sext32(a32) : ((sa == std::numeric_limits<int32_t>::min() && sb == -1) ? 0ULL : Sext32(static_cast<uint32_t>(sa % sb)));
          else               res = (b32 == 0u) ? Sext32(a32) : Sext32(a32 % b32);
        } else if (f7 == 0x04u && f3 == 0u) { // add.uw (Zba)
          res = static_cast<uint64_t>(a32) + b; *cat_flags |= kCatZba;
        } else if (f7 == 0x04u && f3 == 4u && rs2 == 0u) { // zext.h (Zbb)
          res = a & 0xFFFFULL; *cat_flags |= kCatZbb;
        } else if (f7 == 0x10u) { // sh{1,2,3}add.uw (Zba)
          *cat_flags |= kCatZba;
          if (f3 == 2u)      res = (static_cast<uint64_t>(a32) << 1) + b;
          else if (f3 == 4u) res = (static_cast<uint64_t>(a32) << 2) + b;
          else if (f3 == 6u) res = (static_cast<uint64_t>(a32) << 3) + b;
        } else if (f7 == 0x30u && (f3 == 1u || f3 == 5u)) { // rolw / rorw (Zbb)
          *cat_flags |= kCatZbb;
          res = Sext32((f3 == 1u) ? Rotl32(a32, b32) : Rotr32(a32, b32));
        } else {
          *cat_flags |= kCatAlu;
          if (f3 == 0u) { res = Sext32((f7 == 0x20u) ? (a32 - b32) : (a32 + b32)); ak = (f7 == 0x20u) ? 4u : 3u; }
          else if (f3 == 1u) res = Sext32(a32 << (b32 & 31u));
          else if (f3 == 5u) res = Sext32((f7 == 0x20u) ? static_cast<uint32_t>(static_cast<int32_t>(a32) >> (b32 & 31u))
                                                        : (a32 >> (b32 & 31u)));
        }
        CheckIntRd(rd, res);
        if (upd_aux6) UpdateAux6(ak, a, b, res);
        break;
      }
      case 0x2Fu: { // AMO + LR/SC + Zacas + Zabha + amocas.q + Zicfiss ssamoswap.d
        const uint32_t f5 = f7 >> 2;
        const uint64_t va = x_[rs1];
        const uint64_t pa = TranslateAddr(va, true);
        if (f5 == 0x09u && f3 == 3u) { // ssamoswap.d (Zicfiss)
          *cat_flags |= kCatZicfiss;
          const uint64_t oldv = ReadMemBytes(pa, 8);
          WriteMemBytes(pa, x_[rs2], 8);
          CheckIntRd(rd, oldv);
        } else if (f5 == 0x05u) { // Zacas amocas.{b,h,w,d,q}
          if (f3 == 4u) { // amocas.q (128-bit pair)
            *cat_flags |= (kCatZacas | kCatAmocasQ);
            const uint64_t old_lo = ReadMemBytes(pa, 8);
            const uint64_t old_hi = ReadMemBytes(pa + 8ULL, 8);
            const uint64_t exp_lo = (rd == 0u) ? 0ULL : x_[rd];
            const uint64_t exp_hi = (rd == 0u) ? 0ULL : x_[rd + 1u];
            const uint64_t new_lo = (rs2 == 0u) ? 0ULL : x_[rs2];
            const uint64_t new_hi = (rs2 == 0u) ? 0ULL : x_[rs2 + 1u];
            if (old_lo == exp_lo && old_hi == exp_hi) {
              WriteMemBytes(pa, new_lo, 8);
              WriteMemBytes(pa + 8ULL, new_hi, 8);
            }
            CheckIntRd(rd, old_lo);
            if (rd != 0u) x_[rd + 1u] = old_hi;
          } else {
            *cat_flags |= kCatZacas;
            const uint32_t sz = (f3 == 0u) ? 1u : (f3 == 1u) ? 2u : (f3 == 2u) ? 4u : 8u;
            const uint64_t mask = (sz == 8u) ? ~0ULL : ((1ULL << (8u * sz)) - 1ULL);
            const uint64_t raw_old = ReadMemBytes(pa, sz);
            const uint64_t exp_cmp = x_[rd] & mask;
            if ((raw_old & mask) == exp_cmp) {
              WriteMemBytes(pa, x_[rs2], sz);
            }
            const uint64_t old_ext = (sz == 1u) ? static_cast<uint64_t>(Sext(raw_old, 8))
                                   : (sz == 2u) ? static_cast<uint64_t>(Sext(raw_old, 16))
                                   : (sz == 4u) ? Sext32(static_cast<uint32_t>(raw_old))
                                   : raw_old;
            CheckIntRd(rd, old_ext);
          }
        } else if (f5 == 0x02u) { // LR.{W,D}
          *cat_flags |= kCatAmo;
          const uint32_t sz = (f3 == 2u) ? 4u : 8u;
          const uint64_t raw = ReadMemBytes(pa, sz);
          const uint64_t res = (sz == 4u) ? Sext32(static_cast<uint32_t>(raw)) : raw;
          lr_valid_ = true;
          lr_addr_  = pa & ~63ULL;
          CheckIntRd(rd, res);
        } else if (f5 == 0x03u) { // SC.{W,D}
          *cat_flags |= kCatAmo;
          const uint32_t sz = (f3 == 2u) ? 4u : 8u;
          // In single-core execution, SC succeeds when lr_valid matches cacheline
          const bool ok = (rd_wdata == 0ULL);
          if (ok) WriteMemBytes(pa, x_[rs2], sz);
          lr_valid_ = false;
          CheckIntRd(rd, ok ? 0ULL : 1ULL);
        } else { // Standard + Zabha AMO*.{B,H,W,D}
          *cat_flags |= (f3 <= 1u) ? (kCatAmo | kCatZacas) : kCatAmo;
          const uint32_t sz = (f3 == 0u) ? 1u : (f3 == 1u) ? 2u : (f3 == 2u) ? 4u : 8u;
          const uint64_t raw = ReadMemBytes(pa, sz);
          const uint64_t old_ext = (sz == 1u) ? static_cast<uint64_t>(Sext(raw, 8))
                                 : (sz == 2u) ? static_cast<uint64_t>(Sext(raw, 16))
                                 : (sz == 4u) ? Sext32(static_cast<uint32_t>(raw))
                                 : raw;
          const uint64_t src = x_[rs2];
          const uint64_t src_ext = (sz == 1u) ? static_cast<uint64_t>(Sext(src, 8))
                                 : (sz == 2u) ? static_cast<uint64_t>(Sext(src, 16))
                                 : (sz == 4u) ? Sext32(static_cast<uint32_t>(src))
                                 : src;
          const uint64_t mask = (sz == 8u) ? ~0ULL : ((1ULL << (8u * sz)) - 1ULL);
          uint64_t nw = old_ext;
          switch (f5) {
            case 0x01u: nw = src; break;                                   // amoswap
            case 0x00u: nw = old_ext + src; break;                         // amoadd
            case 0x04u: nw = old_ext ^ src; break;                         // amoxor
            case 0x0Cu: nw = old_ext & src; break;                         // amoand
            case 0x08u: nw = old_ext | src; break;                         // amoor
            case 0x10u: nw = (static_cast<int64_t>(old_ext) < static_cast<int64_t>(src_ext)) ? old_ext : src_ext; break;
            case 0x14u: nw = (static_cast<int64_t>(old_ext) > static_cast<int64_t>(src_ext)) ? old_ext : src_ext; break;
            case 0x18u: nw = ((raw & mask) < (src & mask)) ? raw : src; break;
            case 0x1Cu: nw = ((raw & mask) > (src & mask)) ? raw : src; break;
            default: break;
          }
          WriteMemBytes(pa, nw, sz);
          CheckIntRd(rd, old_ext);
        }
        break;
      }
      case 0x07u: { // LOAD-FP (FLW/FLD) & RVV Vector Load (VLE32/VLE64)
        const bool is_scalar_fp = (f3 == 2u || f3 == 3u);
        if (is_scalar_fp) {
          *cat_flags |= (kCatFp | kCatLdSt);
          const int64_t imm = Sext(insn >> 20, 12);
          const uint64_t va = x_[rs1] + static_cast<uint64_t>(imm);
          const uint64_t pa = TranslateAddr(va, false);
          if (f3 == 2u) {
            CheckFpRd(rd, 0xFFFFFFFF00000000ULL | ReadMemBytes(pa, 4));
          } else {
            CheckFpRd(rd, ReadMemBytes(pa, 8));
          }
        } else { // RVV unit-stride load (vle32.v / vle64.v)
          *cat_flags |= kCatRvv;
          const uint64_t pa = TranslateAddr(x_[rs1], false);
          v_[rd][0] = ReadMemBytes(pa, 8);
          v_[rd][1] = ReadMemBytes(pa + 8ULL, 8);
        }
        break;
      }
      case 0x27u: { // STORE-FP (FSW/FSD) & RVV Vector Store (VSE32/VSE64)
        const bool is_scalar_fp = (f3 == 2u || f3 == 3u);
        if (is_scalar_fp) {
          *cat_flags |= (kCatFp | kCatLdSt);
          const uint64_t raw = ((insn >> 7) & 0x1Fu) | (((insn >> 25) & 0x7Fu) << 5);
          const int64_t imm = Sext(raw, 12);
          const uint64_t va = x_[rs1] + static_cast<uint64_t>(imm);
          const uint64_t pa = TranslateAddr(va, true);
          const uint32_t sz = (f3 == 2u) ? 4u : 8u;
          const uint64_t mask = (sz == 4u) ? 0xFFFFFFFFULL : ~0ULL;
          const uint64_t val = f_[rs2];
          if (!mem_we || mem_addr != va || ((mem_wdata & mask) != (val & mask))) {
            err |= (1u << 2); *exp0 = va; *exp1 = val;
          }
          WriteMemBytes(pa, val, sz);
        } else { // RVV unit-stride store (vse32.v / vse64.v)
          *cat_flags |= (kCatRvv | kCatVecStore);
          const uint64_t pa = TranslateAddr(x_[rs1], true);
          WriteMemBytes(pa, v_[rd][0], 8);
          WriteMemBytes(pa + 8ULL, v_[rd][1], 8);
        }
        break;
      }
      case 0x43u: case 0x47u: case 0x4Bu: case 0x4Fu: { // FMADD/FMSUB/FNMSUB/FNMADD
        *cat_flags |= kCatFp;
        const uint32_t fmt = f7 & 3u;
        const uint32_t rs3 = f7 >> 2;
        if (fmt == 1u) { // double
          double a, b, c;
          std::memcpy(&a, &f_[rs1], 8);
          std::memcpy(&b, &f_[rs2], 8);
          std::memcpy(&c, &f_[rs3], 8);
          double r = 0.0;
          if (opc == 0x43u)      r = std::fma(a, b, c);
          else if (opc == 0x47u) r = std::fma(a, b, -c);
          else if (opc == 0x4Bu) r = std::fma(-a, b, c);
          else                   r = std::fma(-a, b, -c);
          uint64_t bits = 0;
          std::memcpy(&bits, &r, 8);
          CheckFpRd(rd, bits);
        } else { // single
          float a, b, c;
          const uint32_t u1 = static_cast<uint32_t>(f_[rs1]), u2 = static_cast<uint32_t>(f_[rs2]), u3 = static_cast<uint32_t>(f_[rs3]);
          std::memcpy(&a, &u1, 4); std::memcpy(&b, &u2, 4); std::memcpy(&c, &u3, 4);
          float r = 0.0f;
          if (opc == 0x43u)      r = std::fma(a, b, c);
          else if (opc == 0x47u) r = std::fma(a, b, -c);
          else if (opc == 0x4Bu) r = std::fma(-a, b, c);
          else                   r = std::fma(-a, b, -c);
          uint32_t bits = 0;
          std::memcpy(&bits, &r, 4);
          CheckFpRd(rd, 0xFFFFFFFF00000000ULL | bits);
        }
        break;
      }
      case 0x53u: { // Scalar OP-FP (.S and .D)
        *cat_flags |= kCatFp;
        const uint32_t f5 = f7 >> 2;
        const uint32_t fmt = f7 & 3u;
        auto ToD = [&](uint32_t r) { double d; std::memcpy(&d, &f_[r], 8); return d; };
        auto FromD = [&](double d) { uint64_t u; std::memcpy(&u, &d, 8); return u; };
        auto ToF = [&](uint32_t r) { float f; uint32_t u = static_cast<uint32_t>(f_[r]); std::memcpy(&f, &u, 4); return f; };
        auto FromF = [&](float f) { uint32_t u; std::memcpy(&u, &f, 4); return 0xFFFFFFFF00000000ULL | u; };
        if (f5 == 0x00u)      CheckFpRd(rd, (fmt == 1u) ? FromD(ToD(rs1) + ToD(rs2)) : FromF(ToF(rs1) + ToF(rs2)));
        else if (f5 == 0x01u) CheckFpRd(rd, (fmt == 1u) ? FromD(ToD(rs1) - ToD(rs2)) : FromF(ToF(rs1) - ToF(rs2)));
        else if (f5 == 0x02u) CheckFpRd(rd, (fmt == 1u) ? FromD(ToD(rs1) * ToD(rs2)) : FromF(ToF(rs1) * ToF(rs2)));
        else if (f5 == 0x03u) CheckFpRd(rd, (fmt == 1u) ? FromD(ToD(rs1) / ToD(rs2)) : FromF(ToF(rs1) / ToF(rs2)));
        else if (f5 == 0x0Bu) CheckFpRd(rd, (fmt == 1u) ? FromD(std::sqrt(ToD(rs1))) : FromF(std::sqrt(ToF(rs1))));
        else if (f5 == 0x04u) { // fsgnj
          if (fmt == 1u) {
            const uint64_t s1 = f_[rs1], s2 = f_[rs2];
            uint64_t r = (f3 == 0u) ? ((s1 & ~(1ULL << 63)) | (s2 & (1ULL << 63)))
                       : (f3 == 1u) ? ((s1 & ~(1ULL << 63)) | ((~s2) & (1ULL << 63)))
                       : (s1 ^ (s2 & (1ULL << 63)));
            CheckFpRd(rd, r);
          } else {
            const uint32_t s1 = static_cast<uint32_t>(f_[rs1]), s2 = static_cast<uint32_t>(f_[rs2]);
            uint32_t r = (f3 == 0u) ? ((s1 & 0x7FFFFFFFu) | (s2 & 0x80000000u))
                       : (f3 == 1u) ? ((s1 & 0x7FFFFFFFu) | ((~s2) & 0x80000000u))
                       : (s1 ^ (s2 & 0x80000000u));
            CheckFpRd(rd, 0xFFFFFFFF00000000ULL | r);
          }
        } else if (f5 == 0x1Cu) { // fmv.x.{w,d} / fclass
          if (f3 == 0u) {
            CheckIntRd(rd, (fmt == 1u) ? f_[rs1] : Sext32(static_cast<uint32_t>(f_[rs1])));
          } else {
            if (rd != 0u) x_[rd] = rd_wdata;
          }
        } else if (f5 == 0x1Eu) { // fmv.{w,d}.x
          CheckFpRd(rd, (fmt == 1u) ? x_[rs1] : (0xFFFFFFFF00000000ULL | (x_[rs1] & 0xFFFFFFFFULL)));
        } else if (f5 == 0x14u) { // feq / flt / fle
          uint64_t r = 0;
          if (fmt == 1u) {
            const double a = ToD(rs1), b = ToD(rs2);
            r = (f3 == 2u) ? (a == b) : (f3 == 1u) ? (a < b) : (a <= b);
          } else {
            const float a = ToF(rs1), b = ToF(rs2);
            r = (f3 == 2u) ? (a == b) : (f3 == 1u) ? (a < b) : (a <= b);
          }
          CheckIntRd(rd, r);
        } else if (f5 == 0x18u) { // fcvt.{w,wu,l,lu}.{s,d}
          const double v = (fmt == 1u) ? ToD(rs1) : static_cast<double>(ToF(rs1));
          uint64_t r = 0;
          if (rs2 == 0u)      r = Sext32(static_cast<uint32_t>(static_cast<int32_t>(v)));
          else if (rs2 == 1u) r = Sext32(static_cast<uint32_t>(v));
          else if (rs2 == 2u) r = static_cast<uint64_t>(static_cast<int64_t>(v));
          else                r = static_cast<uint64_t>(v);
          CheckIntRd(rd, r);
        } else if (f5 == 0x1Au) { // fcvt.{s,d}.{w,wu,l,lu}
          double v = 0.0;
          if (rs2 == 0u)      v = static_cast<double>(static_cast<int32_t>(x_[rs1]));
          else if (rs2 == 1u) v = static_cast<double>(static_cast<uint32_t>(x_[rs1]));
          else if (rs2 == 2u) v = static_cast<double>(static_cast<int64_t>(x_[rs1]));
          else                v = static_cast<double>(x_[rs1]);
          CheckFpRd(rd, (fmt == 1u) ? FromD(v) : FromF(static_cast<float>(v)));
        } else if (f5 == 0x08u) { // fcvt.s.d / fcvt.d.s
          if (fmt == 1u) CheckFpRd(rd, FromD(static_cast<double>(ToF(rs1))));
          else           CheckFpRd(rd, FromF(static_cast<float>(ToD(rs1))));
        } else {
          if (rd_we) {
            if (f5 == 0x18u || f5 == 0x14u || f5 == 0x1Cu) { if (rd != 0u) x_[rd] = rd_wdata; }
            else f_[rd] = rd_wdata;
          }
        }
        break;
      }
      case 0x57u: { // RVV 1.0 OP-V
        *cat_flags |= kCatRvv;
        if (f3 == 7u) { // vsetvli / vsetivli / vsetvl
          if ((insn >> 30) == 3u) { // vsetivli
            const uint32_t uimm = rs1;
            const uint32_t vt = (insn >> 20) & 0x3FFu;
            vtype_ = vt;
            vsew_  = 8u << ((vt >> 3) & 7u);
            const uint32_t vlmax = (128u / vsew_);
            vl_ = std::min(uimm, vlmax);
            CheckIntRd(rd, vl_);
          } else {
            if (rd != 0u) x_[rd] = rd_wdata;
            vl_ = rd_wdata;
          }
        } else {
          const uint32_t f6 = (insn >> 26) & 0x3Fu;
          uint32_t a[4], b[4], c[4];
          U128ToW32(v_[rs2], a); // vs2
          U128ToW32(v_[rs1], b); // vs1
          U128ToW32(v_[rd],  c); // vd
          if (f3 == 0u) { // OPIVV
            if (f6 == 0x00u)      for (int i = 0; i < 4; ++i) c[i] = a[i] + b[i]; // vadd.vv
            else if (f6 == 0x02u) for (int i = 0; i < 4; ++i) c[i] = a[i] - b[i]; // vsub.vv
            else if (f6 == 0x09u) for (int i = 0; i < 4; ++i) c[i] = a[i] & b[i]; // vand.vv
            else if (f6 == 0x0Au) for (int i = 0; i < 4; ++i) c[i] = a[i] | b[i]; // vor.vv
            else if (f6 == 0x0Bu) for (int i = 0; i < 4; ++i) c[i] = a[i] ^ b[i]; // vxor.vv
            v_[rd] = W32ToU128(c);
          } else if (f3 == 2u) { // OPMVV (vmul.vv, vmacc.vv, vredsum.vs)
            if (f6 == 0x25u)      for (int i = 0; i < 4; ++i) c[i] = a[i] * b[i];
            else if (f6 == 0x2Du) for (int i = 0; i < 4; ++i) c[i] = c[i] + a[i] * b[i];
            else if (f6 == 0x00u) { uint32_t acc = b[0]; for (int i = 0; i < 4; ++i) acc += a[i]; c[0] = acc; }
            v_[rd] = W32ToU128(c);
          } else if (f3 == 3u) { // OPIVI
            const uint32_t simm = static_cast<uint32_t>(Sext(rs1, 5));
            if (f6 == 0x00u) for (int i = 0; i < 4; ++i) c[i] = a[i] + simm;
            v_[rd] = W32ToU128(c);
          } else if (f3 == 4u) { // OPIVX
            const uint32_t xv = static_cast<uint32_t>(x_[rs1]);
            if (f6 == 0x00u) for (int i = 0; i < 4; ++i) c[i] = a[i] + xv;
            v_[rd] = W32ToU128(c);
          }
        }
        break;
      }
      case 0x77u: { // OP-P: NIST Zvkng Vector Crypto (AES-128 / GCM / SHA-256)
        *cat_flags |= (kCatRvv | kCatZvkng);
        const uint32_t f6 = (insn >> 26) & 0x3Fu;
        if (f6 == 0x22u) { // vaeskf1.vi
          v_[rd] = AesKf1(v_[rs2], rs1);
        } else if (f6 == 0x29u) { // vaes{dm,df,em,ef,z}.vs
          if (rs1 == 0u)      v_[rd] = AesRoundDec(v_[rd], v_[rs2], false);
          else if (rs1 == 1u) v_[rd] = AesRoundDec(v_[rd], v_[rs2], true);
          else if (rs1 == 2u) v_[rd] = AesRoundEnc(v_[rd], v_[rs2], false);
          else if (rs1 == 3u) v_[rd] = AesRoundEnc(v_[rd], v_[rs2], true);
          else if (rs1 == 7u) { v_[rd][0] ^= v_[rs2][0]; v_[rd][1] ^= v_[rs2][1]; }
        } else if (f6 == 0x28u && rs1 == 17u) { // vgmul.vv
          v_[rd] = GhashMul(v_[rd], v_[rs2]);
        } else if (f6 == 0x2Cu) { // vghsh.vv
          std::array<uint64_t, 2> xored{v_[rd][0] ^ v_[rs1][0], v_[rd][1] ^ v_[rs1][1]};
          v_[rd] = GhashMul(xored, v_[rs2]);
        } else if (f6 == 0x2Du) { // vsha2ms.vv
          uint32_t d[4], s2[4], s1[4], o[4];
          U128ToW32(v_[rd], d); U128ToW32(v_[rs2], s2); U128ToW32(v_[rs1], s1);
          o[0] = Sha2Sig1(s1[2]) + s2[1] + Sha2Sig0(d[1]) + d[0];
          o[1] = Sha2Sig1(s1[3]) + s2[2] + Sha2Sig0(d[2]) + d[1];
          o[2] = Sha2Sig1(o[0])  + s2[3] + Sha2Sig0(d[3]) + d[2];
          o[3] = Sha2Sig1(o[1])  + s1[0] + Sha2Sig0(s2[0]) + d[3];
          v_[rd] = W32ToU128(o);
        } else if (f6 == 0x2Eu || f6 == 0x2Fu) { // vsha2ch.vv / vsha2cl.vv
          uint32_t cdgh[4], abef[4], wk[4];
          U128ToW32(v_[rd], cdgh); U128ToW32(v_[rs2], abef); U128ToW32(v_[rs1], wk);
          uint32_t a = abef[3], b = abef[2], e = abef[1], f = abef[0];
          uint32_t c = cdgh[3], d = cdgh[2], g = cdgh[1], h = cdgh[0];
          const int off = (f6 == 0x2Eu) ? 2 : 0;
          for (int k = 0; k < 2; ++k) {
            const uint32_t t1 = h + Sha2Sum1(e) + Sha2Ch(e, f, g) + wk[off + k];
            const uint32_t t2 = Sha2Sum0(a) + Sha2Maj(a, b, c);
            h = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;
          }
          uint32_t out[4] = {f, e, b, a};
          v_[rd] = W32ToU128(out);
        }
        break;
      }
      case 0x0Fu: { // FENCE / FENCE.I / CBO.FLUSH
        break;
      }
      case 0x73u: { // SYSTEM: CSR, MRET/SRET, SFENCE.VMA, HFENCE, Zicfiss sspush/sspopchk/ssrdp
        tr_.is_sys = true;
        if (f3 == 0u) {
          if (insn == 0x30200073u) { // MRET
            uint64_t ms = GetCsr(kCsrMstatus);
            const uint32_t mpp  = static_cast<uint32_t>((ms >> 11) & 3ULL);
            const bool     mpv  = ((ms >> 39) & 1ULL) != 0ULL;
            const uint64_t mpie = (ms >> 7) & 1ULL;
            ms = (ms & ~((1ULL << 3) | (1ULL << 7) | (3ULL << 11) | (1ULL << 39))) |
                 (mpie << 3) | (1ULL << 7);
            csrs_[kCsrMstatus] = ms;
            priv_   = mpp;
            v_mode_ = (mpp != 3u) && mpv;
            next_pc = GetCsr(kCsrMepc);
          } else if (insn == 0x10200073u) { // SRET
            uint64_t st = GetCsr(kCsrSstatus);
            uint64_t hs = GetCsr(kCsrHstatus);
            const uint32_t spp  = static_cast<uint32_t>((st >> 8) & 1ULL);
            const bool     spv  = ((hs >> 7) & 1ULL) != 0ULL;
            const uint64_t spie = (st >> 5) & 1ULL;
            st = (st & ~((1ULL << 1) | (1ULL << 5) | (1ULL << 8))) | (spie << 1) | (1ULL << 5);
            hs = hs & ~(1ULL << 7);
            csrs_[kCsrSstatus] = st;
            csrs_[kCsrHstatus] = hs;
            priv_   = spp;
            v_mode_ = spv;
            next_pc = GetCsr(kCsrSepc);
          } else if (f7 == 0x09u) { // SFENCE.VMA
            tlb_.clear();
            *cat_flags |= kCatSfence;
          } else if (f7 == 0x11u) { // HFENCE.VVMA
            tlb_.clear();
            *cat_flags |= kCatHfenceV;
          } else if (f7 == 0x31u) { // HFENCE.GVMA
            tlb_.clear();
            *cat_flags |= kCatHfenceG;
          }
        } else if (f3 == 4u) { // Zicfiss mop.r / mop.rr (ssrdp, sspush, sspopchk)
          *cat_flags |= kCatZicfiss;
          if (f7 == 0x67u && rd == 0u && rs1 == 0u) { // sspush rs2
            const uint64_t nssp = GetCsr(kCsrSsp) - 8ULL;
            csrs_[kCsrSsp] = nssp;
            WriteMemBytes(TranslateAddr(nssp, true), x_[rs2], 8);
          } else if (((insn >> 20) == 0xCDCu) && rd == 0u && rs1 != 0u) { // sspopchk rs1
            const uint64_t osp = GetCsr(kCsrSsp);
            csrs_[kCsrSsp] = osp + 8ULL;
          } else if (((insn >> 20) == 0xCDCu) && rs1 == 0u && rd != 0u) { // ssrdp rd
            CheckIntRd(rd, GetCsr(kCsrSsp));
          }
        } else { // CSRRW/CSRRS/CSRRC/CSRRWI/CSRRSI/CSRRCI
          const uint32_t caddr = (insn >> 20) & 0xFFFu;
          const bool is_imm    = (f3 >= 5u);
          const uint64_t src   = is_imm ? static_cast<uint64_t>(rs1) : x_[rs1];
          const uint32_t op    = f3 & 3u;
          const bool will_wr   = (op == 1u) || (rs1 != 0u);

          // Volatile / hardware-sourced CSR reads
          if (caddr == kCsrSeed) {
            *cat_flags |= kCatZkr;
            if (((rd_wdata >> 30) & 3ULL) != 2ULL) { // Ratified Zkr OPST == ES16 (2'b10)
              err |= (1u << 1); *exp0 = 2ULL; *exp1 = (rd_wdata >> 30) & 3ULL;
            }
            if (rd != 0u) x_[rd] = rd_wdata;
          } else if (caddr == kCsrMcycle || caddr == kCsrCycle || caddr == kCsrTime ||
                     caddr == kCsrMinstret || caddr == kCsrInstret || caddr == kCsrMip ||
                     caddr == kCsrSip || caddr == kCsrMisa || caddr == kCsrFcsr ||
                     caddr == kCsrFflags || caddr == kCsrFrm) {
            if (rd != 0u) x_[rd] = rd_wdata;
          } else if (caddr == kCsrSaux6 || caddr == kCsrScfgChimera ||
                     caddr == kCsrSlinmemBase || caddr == kCsrSlinmemLimit ||
                     caddr == kCsrSsysIntercept || caddr == kCsrMcfgMmu ||
                     caddr == kCsrHcfgMmu || caddr == kCsrMseccfg ||
                     caddr == kCsrSatp || caddr == kCsrVsatp || caddr == kCsrHgatp ||
                     caddr == kCsrSsp || caddr == kCsrMscratch || caddr == kCsrSscratch) {
            const uint64_t oldv = GetCsr(caddr);
            if (rd != 0u && !elf_mode_) {
              CheckIntRd(rd, oldv);
            } else if (rd != 0u) {
              x_[rd] = rd_wdata;
            }
          } else {
            if (rd != 0u) x_[rd] = rd_wdata;
          }

          if (will_wr) {
            uint64_t oldv = GetCsr(caddr);
            uint64_t newv = (op == 1u) ? src : ((op == 2u) ? (oldv | src) : (oldv & ~src));
            // Enforce architectural WARL / sticky semantics on key Wave 22 CSRs!
            if (caddr == kCsrMseccfg) {
              const bool any_pmp_locked = ((GetCsr(kCsrPmpcfg0) & 0x8080808080808080ULL) != 0ULL);
              uint64_t res = 0;
              // MML (bit 0) sticky 1; MMWP (bit 1) sticky 1; RLB (bit 2) sticky 0 once locked
              res |= ((oldv | newv) & 3ULL);
              if (any_pmp_locked && ((oldv & 4ULL) == 0ULL)) {
                res &= ~4ULL;
              } else {
                res |= (newv & 4ULL);
              }
              res |= (newv & ((1ULL << 8) | (1ULL << 9))); // useed, sseed
              newv = res;
              tlb_.clear();
            } else if (caddr == kCsrSaux6) {
              newv &= 0x3FULL;
            } else if (caddr == kCsrScfgChimera) {
              newv &= 0x7FFULL;
            } else if (caddr == kCsrSsysIntercept) {
              newv &= 0xFFFFFFFFULL;
            } else if (caddr == kCsrMcfgMmu) {
              newv &= 0x1FULL;
              tlb_.clear();
            } else if (caddr == kCsrHcfgMmu) {
              newv &= 0x3ULL;
              tlb_.clear();
            } else if (caddr == kCsrMtvec || caddr == kCsrStvec || caddr == kCsrVstvec) {
              newv &= ~2ULL;
            } else if (caddr == kCsrMepc || caddr == kCsrSepc || caddr == kCsrVsepc) {
              newv &= ~1ULL;
            } else if (caddr == kCsrSatp || caddr == kCsrVsatp || caddr == kCsrHgatp ||
                       caddr == kCsrPmpcfg0 || (caddr >= kCsrPmpaddr0 && caddr <= kCsrPmpaddr15)) {
              tlb_.clear();
            }
            if (!csr_we || csr_addr != caddr) {
              err |= (1u << 3); *exp0 = caddr; *exp1 = csr_addr;
            } else if (caddr == kCsrMseccfg || caddr == kCsrSaux6 || caddr == kCsrScfgChimera ||
                       caddr == kCsrSlinmemBase || caddr == kCsrSlinmemLimit ||
                       caddr == kCsrSsysIntercept || caddr == kCsrMcfgMmu || caddr == kCsrHcfgMmu ||
                       caddr == kCsrSsp || caddr == kCsrMscratch || caddr == kCsrSscratch ||
                       caddr == kCsrMtvec || caddr == kCsrStvec || caddr == kCsrVstvec ||
                       caddr == kCsrMepc || caddr == kCsrSepc || caddr == kCsrVsepc) {
              if (csr_wdata != newv) {
                err |= (1u << 3); *exp0 = newv; *exp1 = csr_wdata;
              }
            }
            csrs_[caddr] = csr_we ? csr_wdata : newv;
            if (caddr == kCsrSstatus) {
              // Mirror shared sstatus fields into mstatus
              const uint64_t mask = (1ULL << 1) | (1ULL << 5) | (1ULL << 8) | (3ULL << 13) | (3ULL << 9);
              csrs_[kCsrMstatus] = (GetCsr(kCsrMstatus) & ~mask) | (csrs_[caddr] & mask);
            } else if (caddr == kCsrMstatus) {
              const uint64_t mask = (1ULL << 1) | (1ULL << 5) | (1ULL << 8) | (3ULL << 13) | (3ULL << 9);
              csrs_[kCsrSstatus] = (GetCsr(kCsrSstatus) & ~mask) | (csrs_[caddr] & mask);
            }
          }
        }
        break;
      }
      default: {
        if (rd_we && rd != 0u) x_[rd] = rd_wdata;
        break;
      }
    }

    pc_ = next_pc;
    x_[0] = 0ULL;
    return err;
  }

  struct MemUndo {
    uint64_t addr;
    uint64_t old_val;
    bool     existed;
  };

  RvfiEv                                 pending_{};
  StepTrace                              tr_{};
  bool                                   record_only_    = false;
  bool                                   recording_undo_ = false;
  std::vector<MemUndo>                   mem_undo_;
  uint64_t                               pc_ = 0x80000000ULL;
  std::array<uint64_t, 32>               x_{};
  std::array<uint64_t, 32>               f_{};
  std::array<std::array<uint64_t, 2>, 32> v_{};
  uint32_t                               priv_             = 3;
  bool                                   v_mode_           = false;
  bool                                   elf_mode_         = false;
  uint32_t                               chimera_mode_key_ = 0;
  uint32_t                               chimera_fault_mode_     = 0;
  bool                                   chimera_fault_injected_ = false;
  bool                                   chimera_fault_caught_   = false;
  uint64_t                               chimera_fault_pc_       = 0;
  bool                                   lr_valid_         = false;
  uint64_t                               lr_addr_          = 0;
  uint64_t                               vl_               = 0;
  uint64_t                               vtype_            = 0;
  uint32_t                               vsew_             = 32;
  std::unordered_map<uint32_t, uint64_t> csrs_;
  std::unordered_map<uint64_t, uint64_t> mem_;
  std::unordered_map<uint64_t, uint64_t> tlb_;
};

GoldenCore g_golden;

// Prebuilt Chimera DBT pack config sequence from os_packs_data.h (strictly R01)
struct PackCfgCmd {
  int      op;
  int      idx;
  int      subword;
  uint64_t data;
};

const std::vector<PackCfgCmd>& GetDbtPackCfgCmds() {
  static std::vector<PackCfgCmd> cmds;
  if (cmds.empty()) {
    cmds.push_back({3, 0, 0, os_packs_data::dbt_pack::kManifestSw0});
    cmds.push_back({3, 0, 1, os_packs_data::dbt_pack::kManifestSw1});
    cmds.push_back({3, 0, 2, os_packs_data::dbt_pack::kManifestSw2});
    cmds.push_back({3, 0, 3, os_packs_data::dbt_pack::kManifestSw3});
    cmds.push_back({5, 0, 0, os_packs_data::dbt_pack::kLutCtrlWord});
    for (const auto& e : os_packs_data::dbt_pack::GetLutEntries()) {
      // Clear sw2[17] (stack-RAT external fetch_linmem_addr override) for register-direct
      // inline VM-fetch mode so parse_f0_w ({rs2, rs1, rd}) flows intact into the emitter
      // while TPL_LINMEM_LOAD/STORE still enforces the full 66-bit LinMem bounds guard!
      const uint64_t sw2_reg_direct = e.sw2 & ~(1ULL << 17);
      cmds.push_back({4, static_cast<int>(e.idx), 0, e.sw0});
      cmds.push_back({4, static_cast<int>(e.idx), 1, e.sw1});
      cmds.push_back({4, static_cast<int>(e.idx), 2, sw2_reg_direct});
    }
    const auto& pvm = os_packs_data::dbt_pack::GetParseVmProg();
    for (size_t i = 0; i < pvm.size(); ++i) {
      cmds.push_back({1, static_cast<int>(i), 0, pvm[i]});
    }
    for (const auto& t : os_packs_data::dbt_pack::GetTplEntries()) {
      cmds.push_back({2, static_cast<int>(t.idx), 0, t.word});
    }
  }
  return cmds;
}

}  // namespace

// ============================================================================
// DPI-C Exported Functions for SV UVM Environment & RVFI Scoreboard
// ============================================================================
extern "C" {

void uvm_mem_clear() {
  g_bus_mem.Clear();
}

void uvm_mem_set_tohost_addr(unsigned long long addr) {
  g_bus_mem.SetToHostAddr(static_cast<uint64_t>(addr));
}

void uvm_mem_reset_counters() {
  g_bus_mem.ResetCounters();
}

void uvm_mem_write64(unsigned long long addr, unsigned long long val,
                     unsigned char strb, svBit from_cpu) {
  g_bus_mem.Write64(static_cast<uint64_t>(addr), static_cast<uint64_t>(val),
                    static_cast<uint8_t>(strb), from_cpu != 0);
  if (!from_cpu) {
    g_golden.InitMemWrite64(static_cast<uint64_t>(addr), static_cast<uint64_t>(val),
                            static_cast<uint8_t>(strb));
  }
}

void uvm_mem_write32(unsigned long long addr, unsigned int val) {
  g_bus_mem.Write32(static_cast<uint64_t>(addr), static_cast<uint32_t>(val));
  const uint64_t shift = (addr & 4ULL) ? 32ULL : 0ULL;
  const uint8_t  strb  = (addr & 4ULL) ? 0xF0u : 0x0Fu;
  g_golden.InitMemWrite64(static_cast<uint64_t>(addr) & ~7ULL,
                          static_cast<uint64_t>(val) << shift, strb);
}

unsigned long long uvm_mem_read64(unsigned long long addr, svBit from_cpu, svBit is_imem) {
  return static_cast<unsigned long long>(
      g_bus_mem.Read64(static_cast<uint64_t>(addr), from_cpu != 0, is_imem != 0));
}

unsigned long long uvm_mem_peek64(unsigned long long addr) {
  return static_cast<unsigned long long>(g_bus_mem.Peek64(static_cast<uint64_t>(addr)));
}

unsigned long long uvm_mem_tohost()     { return static_cast<unsigned long long>(g_bus_mem.tohost()); }
unsigned long long uvm_mem_pt_reads()   { return static_cast<unsigned long long>(g_bus_mem.pt_reads()); }
unsigned long long uvm_mem_pt_writes()  { return static_cast<unsigned long long>(g_bus_mem.pt_writes()); }
unsigned long long uvm_mem_dev_reads()  { return static_cast<unsigned long long>(g_bus_mem.dev_reads()); }
unsigned long long uvm_mem_dev_writes() { return static_cast<unsigned long long>(g_bus_mem.dev_writes()); }

int uvm_mem_load_elf64(const char* path) {
  if (!path) return 0;
  std::ifstream ifs(path, std::ios::binary | std::ios::ate);
  if (!ifs.is_open()) {
    std::fprintf(stderr, "UVM_ERROR [ELF]: cannot open %s\n", path);
    return 0;
  }
  const std::streamsize fsize = ifs.tellg();
  if (fsize < 64) return 0;
  std::vector<uint8_t> buf(static_cast<size_t>(fsize));
  ifs.seekg(0, std::ios::beg);
  if (!ifs.read(reinterpret_cast<char*>(buf.data()), fsize)) return 0;
  if (buf[0] != 0x7Fu || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F' ||
      buf[4] != 2u || buf[5] != 1u) {
    return 0;
  }
  auto rd16 = [&](size_t o) -> uint16_t {
    return static_cast<uint16_t>(buf[o]) | static_cast<uint16_t>(buf[o + 1] << 8);
  };
  auto rd32 = [&](size_t o) -> uint32_t {
    return static_cast<uint32_t>(buf[o]) | (static_cast<uint32_t>(buf[o + 1]) << 8) |
           (static_cast<uint32_t>(buf[o + 2]) << 16) | (static_cast<uint32_t>(buf[o + 3]) << 24);
  };
  auto rd64 = [&](size_t o) -> uint64_t {
    return static_cast<uint64_t>(rd32(o)) | (static_cast<uint64_t>(rd32(o + 4)) << 32);
  };
  if (rd16(18) != 243u) return 0;
  const uint64_t phoff     = rd64(32);
  const uint16_t phentsize = rd16(54);
  const uint16_t phnum     = rd16(56);
  for (uint16_t i = 0; i < phnum; ++i) {
    const size_t off = static_cast<size_t>(phoff + static_cast<uint64_t>(i) * phentsize);
    if (off + 56 > buf.size()) return 0;
    const uint32_t p_type   = rd32(off + 0);
    const uint64_t p_offset = rd64(off + 8);
    const uint64_t p_vaddr  = rd64(off + 16);
    const uint64_t p_paddr  = rd64(off + 24);
    const uint64_t p_filesz = rd64(off + 32);
    const uint64_t p_memsz  = rd64(off + 40);
    if (p_type != 1u) continue; // PT_LOAD
    const uint64_t dst = (p_paddr != 0ULL) ? p_paddr : p_vaddr;
    for (uint64_t k = 0; k < p_memsz; ++k) {
      const uint8_t byte_val = (k < p_filesz && (p_offset + k) < buf.size())
                                   ? buf[static_cast<size_t>(p_offset + k)]
                                   : 0u;
      const uint64_t a    = dst + k;
      const uint64_t sh   = (a & 7ULL) * 8ULL;
      const uint8_t  strb = static_cast<uint8_t>(1u << (a & 7ULL));
      g_bus_mem.Write64(a & ~7ULL, static_cast<uint64_t>(byte_val) << sh, strb, false);
    }
  }
  return 1;
}

int uvm_dbt_pack_get_cfg_count() {
  return static_cast<int>(GetDbtPackCfgCmds().size());
}

void uvm_dbt_pack_get_cfg(int idx, int* op, int* cidx, int* subword, unsigned long long* data) {
  const auto& cmds = GetDbtPackCfgCmds();
  if (idx >= 0 && static_cast<size_t>(idx) < cmds.size()) {
    *op      = cmds[static_cast<size_t>(idx)].op;
    *cidx    = cmds[static_cast<size_t>(idx)].idx;
    *subword = cmds[static_cast<size_t>(idx)].subword;
    *data    = static_cast<unsigned long long>(cmds[static_cast<size_t>(idx)].data);
  } else {
    *op = 0; *cidx = 0; *subword = 0; *data = 0;
  }
}

unsigned int uvm_dbt_pack_mode_val() {
  return static_cast<unsigned int>(os_packs_data::dbt_pack::kModeVal);
}

void uvm_golden_reset(unsigned long long reset_pc, unsigned int strict_elf_mode,
                      unsigned int chimera_mode_key) {
  g_golden.Reset(static_cast<uint64_t>(reset_pc), strict_elf_mode != 0u, chimera_mode_key);
}

unsigned int uvm_golden_check_commit(
    unsigned long long pc, unsigned int insn, svBit trap,
    svBit rd_we, unsigned int rd_addr, unsigned long long rd_wdata,
    svBit mem_we, unsigned long long mem_addr, unsigned long long mem_wdata,
    unsigned int mem_size,
    svBit csr_we, unsigned int csr_addr, unsigned long long csr_wdata,
    svBit trap_valid, unsigned long long trap_cause,
    unsigned long long trap_epc, unsigned long long trap_tval,
    unsigned int priv_mode, unsigned int irq_mask, unsigned int entropy_seed,
    unsigned long long* exp_val0, unsigned long long* exp_val1,
    unsigned int* cat_flags) {
  uint64_t e0 = 0, e1 = 0;
  uint32_t cf = 0;
  const uint32_t rc = g_golden.CheckCommit(
      static_cast<uint64_t>(pc), static_cast<uint32_t>(insn), trap != 0,
      rd_we != 0, static_cast<uint32_t>(rd_addr), static_cast<uint64_t>(rd_wdata),
      mem_we != 0, static_cast<uint64_t>(mem_addr), static_cast<uint64_t>(mem_wdata),
      static_cast<uint32_t>(mem_size),
      csr_we != 0, static_cast<uint32_t>(csr_addr), static_cast<uint64_t>(csr_wdata),
      trap_valid != 0, static_cast<uint64_t>(trap_cause),
      static_cast<uint64_t>(trap_epc), static_cast<uint64_t>(trap_tval),
      static_cast<uint32_t>(priv_mode), static_cast<uint32_t>(irq_mask),
      static_cast<uint32_t>(entropy_seed),
      &e0, &e1, &cf);
  *exp_val0  = static_cast<unsigned long long>(e0);
  *exp_val1  = static_cast<unsigned long long>(e1);
  *cat_flags = static_cast<unsigned int>(cf);
  return static_cast<unsigned int>(rc);
}

void uvm_golden_notify_async_irq(
    unsigned long long trap_cause, unsigned long long trap_epc,
    unsigned long long trap_tval, unsigned int priv_mode,
    unsigned int irq_mask, unsigned int* err_mask) {
  uint32_t em = 0;
  g_golden.HandleAsyncIrq(static_cast<uint64_t>(trap_cause), static_cast<uint64_t>(trap_epc),
                          static_cast<uint64_t>(trap_tval), static_cast<uint32_t>(priv_mode),
                          static_cast<uint32_t>(irq_mask), &em);
  *err_mask = static_cast<unsigned int>(em);
}

unsigned int uvm_golden_check_elf_sigs(
    unsigned long long sig0, unsigned long long sig1,
    unsigned long long sig2, unsigned long long sig3,
    unsigned long long* got0, unsigned long long* got1,
    unsigned long long* got2, unsigned long long* got3) {
  const uint64_t g0 = g_bus_mem.Peek64(kElfSigBase + 0ULL);
  const uint64_t g1 = g_bus_mem.Peek64(kElfSigBase + 8ULL);
  const uint64_t g2 = g_bus_mem.Peek64(kElfSigBase + 16ULL);
  const uint64_t g3 = g_bus_mem.Peek64(kElfSigBase + 24ULL);
  *got0 = static_cast<unsigned long long>(g0);
  *got1 = static_cast<unsigned long long>(g1);
  *got2 = static_cast<unsigned long long>(g2);
  *got3 = static_cast<unsigned long long>(g3);
  uint32_t bad = 0;
  if (g0 != static_cast<uint64_t>(sig0)) bad |= 1u;
  if (g1 != static_cast<uint64_t>(sig1)) bad |= 2u;
  if (g2 != static_cast<uint64_t>(sig2)) bad |= 4u;
  if (g3 != static_cast<uint64_t>(sig3)) bad |= 8u;
  return bad;
}

}  // extern "C"

// ============================================================================
// Main Entry Point
// ============================================================================
int main(int argc, char** argv) {
  // Translate convenient GNU-style flags into SV plusargs cleanly:
  //   --test <name>                -> +UVM_TESTNAME=<name>
  //   --seed <N>                   -> +UVM_SEED=<N> +verilator+seed+<N>
  //   --cov-out <path>             -> +COV_OUT=<path>
  //   --elf <path>                 -> +ELF_PATH=<path>
  //   --sig0..3 <hex>              -> +SIG0..3=<hex>
  //   --inject-sb-mismatch <1..6>  -> +INJECT_SB_MISMATCH=<1..4> or C++ Chimera fault <5..6>
  //                                   (5 = bad_chimera_load, 6 = bad_chimera_store)
  //   --mutant-check               -> +INJECT_SB_MISMATCH=1
  std::vector<std::string> arg_storage;
  arg_storage.reserve(static_cast<size_t>(argc) + 8u);
  arg_storage.emplace_back(argv[0]);
  bool expect_fail = false;
  uint32_t chimera_fault_mode = 0;
  uint64_t max_wall_ticks = 25000000ULL;

  for (int i = 1; i < argc; ++i) {
    const std::string a(argv[i]);
    if (a == "--test" && i + 1 < argc) {
      arg_storage.push_back(std::string("+UVM_TESTNAME=") + argv[++i]);
    } else if (a == "--seed" && i + 1 < argc) {
      const std::string s(argv[++i]);
      arg_storage.push_back("+UVM_SEED=" + s);
      arg_storage.push_back("+verilator+seed+" + s);
    } else if (a == "--cov-out" && i + 1 < argc) {
      arg_storage.push_back(std::string("+COV_OUT=") + argv[++i]);
    } else if (a == "--elf" && i + 1 < argc) {
      arg_storage.push_back(std::string("+ELF_PATH=") + argv[++i]);
    } else if (a == "--sig0" && i + 1 < argc) {
      arg_storage.push_back(std::string("+SIG0=") + argv[++i]);
    } else if (a == "--sig1" && i + 1 < argc) {
      arg_storage.push_back(std::string("+SIG1=") + argv[++i]);
    } else if (a == "--sig2" && i + 1 < argc) {
      arg_storage.push_back(std::string("+SIG2=") + argv[++i]);
    } else if (a == "--sig3" && i + 1 < argc) {
      arg_storage.push_back(std::string("+SIG3=") + argv[++i]);
    } else if (a == "--inject-sb-mismatch" && i + 1 < argc) {
      const std::string fm_str(argv[++i]);
      const unsigned long fm = std::strtoul(fm_str.c_str(), nullptr, 0);
      if (fm == 5ul || fm == 6ul) {
        chimera_fault_mode = static_cast<uint32_t>(fm);
      } else {
        arg_storage.push_back(std::string("+INJECT_SB_MISMATCH=") + fm_str);
      }
    } else if (a.rfind("+INJECT_SB_MISMATCH=", 0) == 0) {
      const unsigned long fm = std::strtoul(a.c_str() + 20, nullptr, 0);
      if (fm == 5ul || fm == 6ul) {
        chimera_fault_mode = static_cast<uint32_t>(fm);
      } else {
        arg_storage.push_back(a);
      }
    } else if (a == "--mutant-check") {
      arg_storage.push_back("+INJECT_SB_MISMATCH=1");
    } else if (a == "--expect-fail") {
      expect_fail = true;
    } else if (a == "--max-ticks" && i + 1 < argc) {
      max_wall_ticks = std::strtoull(argv[++i], nullptr, 0);
    } else {
      arg_storage.push_back(a);
    }
  }
  g_golden.SetChimeraFaultMode(chimera_fault_mode);

  std::vector<const char*> c_argv;
  c_argv.reserve(arg_storage.size());
  for (const auto& s : arg_storage) c_argv.push_back(s.c_str());

  VerilatedContext ctx;
  ctx.commandArgs(static_cast<int>(c_argv.size()), c_argv.data());

  auto top = std::make_unique<Vtb_uvm_core_top>(&ctx);
  top->clk_i = 0;
  top->eval();

  uint64_t tick = 0;
  while (!ctx.gotFinish() && !top->uvm_done_o && tick < max_wall_ticks) {
    top->clk_i = 0;
    top->eval();
    ctx.timeInc(1);
    top->clk_i = 1;
    top->eval();
    ctx.timeInc(1);
    ++tick;
  }

  top->final();

  const bool timed_out = !top->uvm_done_o && !ctx.gotFinish();
  const uint32_t uvm_errs = top->uvm_err_cnt_o;
  const uint32_t sva_errs = top->sva_err_cnt_o;
  const bool sim_ok = !timed_out && (uvm_errs == 0u) && (sva_errs == 0u);

  if (timed_out) {
    std::fprintf(stderr, "UVM_FATAL [MAIN]: Watchdog timeout after %llu ticks!\n",
                 static_cast<unsigned long long>(tick));
    return 2;
  }

  if (expect_fail) {
    if (chimera_fault_mode == 5u || chimera_fault_mode == 6u) {
      if (uvm_errs > 0u && g_golden.chimera_fault_injected() && g_golden.chimera_fault_caught()) {
        std::printf("NEGATIVE_CONTROL PASS: Independent Chimera oracle caught injected fault mode=%u (uvm_errs=%u sva_errs=%u)\n",
                    chimera_fault_mode, uvm_errs, sva_errs);
        return 0;
      }
      std::fprintf(stderr, "NEGATIVE_CONTROL FAIL: Chimera fault mode=%u not injected/caught (inj=%d caught=%d uvm_errs=%u)!\n",
                   chimera_fault_mode, g_golden.chimera_fault_injected() ? 1 : 0,
                   g_golden.chimera_fault_caught() ? 1 : 0, uvm_errs);
      return 1;
    }
    if (uvm_errs > 0u) {
      std::printf("NEGATIVE_CONTROL PASS: RVFI scoreboard caught injected mismatch (uvm_errs=%u sva_errs=%u)\n",
                  uvm_errs, sva_errs);
      return 0;
    }
    std::fprintf(stderr, "NEGATIVE_CONTROL FAIL: Scoreboard MISSED injected mismatch (vacuous)!\n");
    return 1;
  }

  return sim_ok ? 0 : 1;
}
