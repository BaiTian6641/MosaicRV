// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v32/v32_ebpf_vectors.hpp
// Authentic RFC 9669 64-bit eBPF Instruction Encoders, XDP IPv4/UDP Packet
// Filter & RFC 1071 Checksum Bytecode, ALU32 Zero-Extension & LD_IMM64
// Vectors, and High-Intensity Stress / Adversarial Sandbox Generators.
//
// Strictly genuine RFC 9669 little-endian 8-byte (and 16-byte LD_IMM64) eBPF
// binary encodings: {opcode[7:0], src[3:0]|dst[3:0], off16, imm32}.
// ============================================================================

#ifndef MOSAIC_V32_EBPF_VECTORS_HPP_
#define MOSAIC_V32_EBPF_VECTORS_HPP_

#include <array>
#include <cstdint>
#include <vector>

namespace v32_tb {

// Authentic RFC 9669 eBPF Opcodes
namespace ebpf_op {
// ALU32 (class 0x04; strictly zero-extends 32-bit result to 64 bits!)
inline constexpr uint8_t ADD32_K  = 0x04;
inline constexpr uint8_t ADD32_X  = 0x0C;
inline constexpr uint8_t SUB32_K  = 0x14;
inline constexpr uint8_t SUB32_X  = 0x1C;
inline constexpr uint8_t MUL32_K  = 0x24;
inline constexpr uint8_t MUL32_X  = 0x2C;
inline constexpr uint8_t DIV32_K  = 0x34;
inline constexpr uint8_t DIV32_X  = 0x3C;
inline constexpr uint8_t OR32_K   = 0x44;
inline constexpr uint8_t OR32_X   = 0x4C;
inline constexpr uint8_t AND32_K  = 0x54;
inline constexpr uint8_t AND32_X  = 0x5C;
inline constexpr uint8_t LSH32_K  = 0x64;
inline constexpr uint8_t LSH32_X  = 0x6C;
inline constexpr uint8_t RSH32_K  = 0x74;
inline constexpr uint8_t RSH32_X  = 0x7C;
inline constexpr uint8_t MOD32_K  = 0x94;
inline constexpr uint8_t MOD32_X  = 0x9C;
inline constexpr uint8_t XOR32_K  = 0xA4;
inline constexpr uint8_t XOR32_X  = 0xAC;
inline constexpr uint8_t MOV32_K  = 0xB4;
inline constexpr uint8_t MOV32_X  = 0xBC;
inline constexpr uint8_t ARSH32_K = 0xC4;
inline constexpr uint8_t ARSH32_X = 0xCC;
inline constexpr uint8_t END_LE   = 0xD4;
inline constexpr uint8_t END_BE   = 0xDC;

// ALU64 (class 0x07)
inline constexpr uint8_t ADD64_K  = 0x07;
inline constexpr uint8_t ADD64_X  = 0x0F;
inline constexpr uint8_t SUB64_K  = 0x17;
inline constexpr uint8_t SUB64_X  = 0x1F;
inline constexpr uint8_t MUL64_K  = 0x27;
inline constexpr uint8_t MUL64_X  = 0x2F;
inline constexpr uint8_t DIV64_K  = 0x37;
inline constexpr uint8_t DIV64_X  = 0x3F;
inline constexpr uint8_t OR64_K   = 0x47;
inline constexpr uint8_t OR64_X   = 0x4F;
inline constexpr uint8_t AND64_K  = 0x57;
inline constexpr uint8_t AND64_X  = 0x5F;
inline constexpr uint8_t LSH64_K  = 0x67;
inline constexpr uint8_t LSH64_X  = 0x6F;
inline constexpr uint8_t RSH64_K  = 0x77;
inline constexpr uint8_t RSH64_X  = 0x7F;
inline constexpr uint8_t NEG64    = 0x87;
inline constexpr uint8_t MOD64_K  = 0x97;
inline constexpr uint8_t MOD64_X  = 0x9F;
inline constexpr uint8_t XOR64_K  = 0xA7;
inline constexpr uint8_t XOR64_X  = 0xAF;
inline constexpr uint8_t MOV64_K  = 0xB7;
inline constexpr uint8_t MOV64_X  = 0xBF;
inline constexpr uint8_t ARSH64_K = 0xC7;
inline constexpr uint8_t ARSH64_X = 0xCF;

// Memory LDX / ST / STX / LD_IMM64 / ATOMIC
inline constexpr uint8_t LD_IMM64   = 0x18;
inline constexpr uint8_t LDX_MEM_W  = 0x61;
inline constexpr uint8_t LDX_MEM_H  = 0x69;
inline constexpr uint8_t LDX_MEM_B  = 0x71;
inline constexpr uint8_t LDX_MEM_DW = 0x79;
inline constexpr uint8_t ST_MEM_W   = 0x62;
inline constexpr uint8_t ST_MEM_H   = 0x6A;
inline constexpr uint8_t ST_MEM_B   = 0x72;
inline constexpr uint8_t ST_MEM_DW  = 0x7A;
inline constexpr uint8_t STX_MEM_W  = 0x63;
inline constexpr uint8_t STX_MEM_H  = 0x6B;
inline constexpr uint8_t STX_MEM_B  = 0x73;
inline constexpr uint8_t STX_MEM_DW = 0x7B;
inline constexpr uint8_t ATOMIC_W   = 0xC3;
inline constexpr uint8_t ATOMIC_DW  = 0xDB;

// JMP (class 0x05) & JMP32 (class 0x06): target = PC + 8 + off*8
inline constexpr uint8_t JA       = 0x05;
inline constexpr uint8_t JEQ_K    = 0x15;
inline constexpr uint8_t JEQ_X    = 0x1D;
inline constexpr uint8_t JGT_K    = 0x25;
inline constexpr uint8_t JGT_X    = 0x2D;
inline constexpr uint8_t JGE_K    = 0x35;
inline constexpr uint8_t JGE_X    = 0x3D;
inline constexpr uint8_t JSET_K   = 0x45;
inline constexpr uint8_t JNE_K    = 0x55;
inline constexpr uint8_t JNE_X    = 0x5D;
inline constexpr uint8_t JSGT_K   = 0x65;
inline constexpr uint8_t JSGT_X   = 0x6D;
inline constexpr uint8_t JSGE_K   = 0x75;
inline constexpr uint8_t JSGE_X   = 0x7D;
inline constexpr uint8_t CALL     = 0x85;
inline constexpr uint8_t EXIT     = 0x95;
inline constexpr uint8_t JLT_K    = 0xA5;
inline constexpr uint8_t JLT_X    = 0xAD;
inline constexpr uint8_t JLE_K    = 0xB5;
inline constexpr uint8_t JLE_X    = 0xBD;
inline constexpr uint8_t JSLT_K   = 0xC5;
inline constexpr uint8_t JSLT_X   = 0xCD;
inline constexpr uint8_t JSLE_K   = 0xD5;
inline constexpr uint8_t JSLE_X   = 0xDD;

inline constexpr uint8_t JEQ32_K  = 0x16;
inline constexpr uint8_t JEQ32_X  = 0x1E;
inline constexpr uint8_t JGT32_K  = 0x26;
inline constexpr uint8_t JNE32_K  = 0x56;
inline constexpr uint8_t JNE32_X  = 0x5E;
inline constexpr uint8_t JSGT32_K = 0x66;
inline constexpr uint8_t JSGT32_X = 0x6E;
inline constexpr uint8_t JLT32_K  = 0xA6;
inline constexpr uint8_t JSLT32_K = 0xC6;
inline constexpr uint8_t JSLT32_X = 0xCE;

// XDP action codes
inline constexpr uint32_t XDP_DROP = 1U;
inline constexpr uint32_t XDP_PASS = 2U;
} // namespace ebpf_op

inline void ebpf_emit(std::vector<uint8_t>& out, uint8_t opcode,
                      uint8_t dst, uint8_t src, int16_t off, int32_t imm) {
  out.push_back(opcode);
  out.push_back(static_cast<uint8_t>(((src & 0xFU) << 4) | (dst & 0xFU)));
  const uint16_t uoff = static_cast<uint16_t>(off);
  out.push_back(static_cast<uint8_t>(uoff & 0xFFU));
  out.push_back(static_cast<uint8_t>((uoff >> 8) & 0xFFU));
  const uint32_t uimm = static_cast<uint32_t>(imm);
  out.push_back(static_cast<uint8_t>((uimm >> 0) & 0xFFU));
  out.push_back(static_cast<uint8_t>((uimm >> 8) & 0xFFU));
  out.push_back(static_cast<uint8_t>((uimm >> 16) & 0xFFU));
  out.push_back(static_cast<uint8_t>((uimm >> 24) & 0xFFU));
}

// 16-byte wide LD_IMM64 (RFC 9669 2-slot instruction: 0x18 lo + 0x00 hi)
inline void ebpf_emit_ld_imm64(std::vector<uint8_t>& out, uint8_t dst, uint64_t val64) {
  ebpf_emit(out, ebpf_op::LD_IMM64, dst, 0, 0, static_cast<int32_t>(val64 & 0xFFFFFFFFULL));
  ebpf_emit(out, 0x00, 0, 0, 0, static_cast<int32_t>((val64 >> 32) & 0xFFFFFFFFULL));
}

// Construct a genuine 64-byte Ethernet + IPv4 + UDP packet buffer:
//   [0..11]  Dst/Src MAC
//   [12..13] EtherType (0x0800 IPv4 big-endian = {0x08, 0x00})
//   [14..33] IPv4 20-byte header (ver/ihl=0x45, proto=proto_id, src/dst IP)
//   [34..41] UDP 8-byte header (src_port, dst_port BE, len, csum)
inline std::array<uint8_t, 64> make_eth_ipv4_udp_packet(uint16_t ethertype_be,
                                                        uint8_t ip_proto,
                                                        uint16_t udp_dst_port_be) {
  std::array<uint8_t, 64> pkt{};
  pkt.fill(0);
  // Dst MAC 00:11:22:33:44:55, Src MAC 66:77:88:99:AA:BB
  for (int i = 0; i < 6; ++i) pkt[i] = static_cast<uint8_t>(i * 0x11);
  for (int i = 0; i < 6; ++i) pkt[6 + i] = static_cast<uint8_t>(0x66 + i * 0x11);
  // EtherType (big-endian on wire)
  pkt[12] = static_cast<uint8_t>((ethertype_be >> 8) & 0xFFU);
  pkt[13] = static_cast<uint8_t>(ethertype_be & 0xFFU);
  // IPv4 header (20 bytes at offset 14..33)
  pkt[14] = 0x45; // Version 4, IHL 5 (20 bytes)
  pkt[15] = 0x00; // DSCP/ECN
  pkt[16] = 0x00; pkt[17] = 0x2E; // Total length 46 bytes
  pkt[18] = 0x12; pkt[19] = 0x34; // ID
  pkt[20] = 0x40; pkt[21] = 0x00; // Flags/Frag
  pkt[22] = 0x40;                 // TTL 64
  pkt[23] = ip_proto;             // Protocol (17 = UDP, 6 = TCP)
  pkt[24] = 0x00; pkt[25] = 0x00; // Header checksum field
  pkt[26] = 192; pkt[27] = 168; pkt[28] = 1; pkt[29] = 10; // Src IP
  pkt[30] = 192; pkt[31] = 168; pkt[32] = 1; pkt[33] = 20; // Dst IP
  // UDP header (at offset 34..41)
  pkt[34] = 0x30; pkt[35] = 0x39; // Src port 12345
  pkt[36] = static_cast<uint8_t>((udp_dst_port_be >> 8) & 0xFFU);
  pkt[37] = static_cast<uint8_t>(udp_dst_port_be & 0xFFU);
  pkt[38] = 0x00; pkt[39] = 0x1A; // UDP len 26
  pkt[40] = 0x00; pkt[41] = 0x00; // UDP csum
  // Payload
  pkt[42] = 'M'; pkt[43] = 'O'; pkt[44] = 'S'; pkt[45] = 'A';
  pkt[46] = 'I'; pkt[47] = 'C';
  return pkt;
}

// Compute expected 16-bit LE halfword sum over IPv4 header bytes [14..33]
inline uint32_t expected_ipv4_hdr_sum_le16(const std::array<uint8_t, 64>& pkt) {
  uint32_t sum = 0;
  for (int off = 14; off < 34; off += 2) {
    uint32_t hw = static_cast<uint32_t>(pkt[off]) | (static_cast<uint32_t>(pkt[off + 1]) << 8);
    sum += hw;
  }
  return (sum & 0xFFFFU) + (sum >> 16);
}

// Authentic XDP IPv4/UDP packet filter + RFC 1071 checksum loop (21 eBPF insns = 168B,
// cleanly straddling 3 x 64B cachelines!):
//   Inputs:  R1 = packet offset (0 inside I08 sandbox), R10 = frame pointer
//   Outputs: R0 = XDP_DROP (1) if IPv4 UDP dst_port==5353 (0x14E9 BE -> 0xE914 LE),
//                 else XDP_PASS (2) with folded checksum stored at [R10 - 8]
inline std::vector<uint8_t> make_ebpf_xdp_ipv4_udp_filter() {
  std::vector<uint8_t> p;
  //  0: LDX_H R2, [R1 + 12]       (EtherType LE = 0x0008 for IPv4)
  ebpf_emit(p, ebpf_op::LDX_MEM_H, 2, 1, 12, 0);
  //  1: JNE_K R2, 0x0008, +14     (-> insn 16: pass_fast)
  ebpf_emit(p, ebpf_op::JNE_K, 2, 0, 14, 0x0008);
  //  2: LDX_B R3, [R1 + 14]       (IPv4 ver/ihl)
  ebpf_emit(p, ebpf_op::LDX_MEM_B, 3, 1, 14, 0);
  //  3: AND32_K R3, 0xF0          (version nibble, 32->64 zero-ext!)
  ebpf_emit(p, ebpf_op::AND32_K, 3, 0, 0, 0xF0);
  //  4: JNE32_K R3, 0x40, +11     (-> insn 16: pass_fast)
  ebpf_emit(p, ebpf_op::JNE32_K, 3, 0, 11, 0x40);
  //  5: LDX_B R4, [R1 + 23]       (IPv4 proto)
  ebpf_emit(p, ebpf_op::LDX_MEM_B, 4, 1, 23, 0);
  //  6: JNE_K R4, 17, +9          (-> insn 16: pass_fast if not UDP)
  ebpf_emit(p, ebpf_op::JNE_K, 4, 0, 9, 17);
  //  7: LDX_H R5, [R1 + 36]       (UDP dst port LE; port 5353 BE=0x14E9 -> LE=0xE914)
  ebpf_emit(p, ebpf_op::LDX_MEM_H, 5, 1, 36, 0);
  //  8: JEQ_K R5, 0xE914, +10     (-> insn 19: drop_pkt)
  ebpf_emit(p, ebpf_op::JEQ_K, 5, 0, 10, 0xE914);

  // Checksum accumulation loop over IPv4 header [14..33] (10 halfwords)
  //  9: MOV64_K R6, 0             (sum = 0)
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, 0);
  // 10: MOV64_X R7, R1            (ptr = pkt_base)
  ebpf_emit(p, ebpf_op::MOV64_X, 7, 1, 0, 0);
  // 11: ADD64_K R7, 14            (ptr = pkt_base + 14)
  ebpf_emit(p, ebpf_op::ADD64_K, 7, 0, 0, 14);
  // 12: MOV64_K R9, 10            (cnt = 10 halfwords)
  ebpf_emit(p, ebpf_op::MOV64_K, 9, 0, 0, 10);
  // loop (insn 13):
  // 13: LDX_H R8, [R7 + 0]
  ebpf_emit(p, ebpf_op::LDX_MEM_H, 8, 7, 0, 0);
  // 14: ADD64_X R6, R8
  ebpf_emit(p, ebpf_op::ADD64_X, 6, 8, 0, 0);
  // 15: ADD64_K R7, 2
  ebpf_emit(p, ebpf_op::ADD64_K, 7, 0, 0, 2);
  // 16: SUB64_K R9, 1
  ebpf_emit(p, ebpf_op::SUB64_K, 9, 0, 0, 1);
  // 17: JGT_K R9, 0, -5           (backward branch -> insn 13! Safepoint poll!)
  ebpf_emit(p, ebpf_op::JGT_K, 9, 0, -5, 0);

  // Fold 16-bit carry: R8 = R6 >> 16; R6 &= 0xFFFF; R6 += R8; STX_DW [R10 - 8], R6
  // 18: MOV64_X R8, R6
  ebpf_emit(p, ebpf_op::MOV64_X, 8, 6, 0, 0);
  // 19: RSH64_K R8, 16
  ebpf_emit(p, ebpf_op::RSH64_K, 8, 0, 0, 16);
  // 20: AND64_K R6, 0xFFFF
  ebpf_emit(p, ebpf_op::AND64_K, 6, 0, 0, 0xFFFF);
  // 21: ADD64_X R6, R8
  ebpf_emit(p, ebpf_op::ADD64_X, 6, 8, 0, 0);
  // 22: STX_DW [R10 - 8], R6
  ebpf_emit(p, ebpf_op::STX_MEM_DW, 10, 6, -8, 0);
  // 23: CALL helper #1 (stats update -> BAILOUT_HELPER + CHIMERA.RESUME!)
  ebpf_emit(p, ebpf_op::CALL, 0, 0, 0, 1);
  // 24: MOV64_K R0, XDP_PASS (2)
  ebpf_emit(p, ebpf_op::MOV64_K, 0, 0, 0, static_cast<int32_t>(ebpf_op::XDP_PASS));
  // 25: EXIT
  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);

  // Note: patch jump offsets above to match exact label indices:
  //   pass_fast = insn 24 (from insn 1: 24 - 2 = +22; insn 4: 24 - 5 = +19; insn 6: 24 - 7 = +17)
  //   drop_pkt  = insn 26 (from insn 8: 26 - 9 = +17)
  // 26: MOV64_K R0, XDP_DROP (1)
  ebpf_emit(p, ebpf_op::MOV64_K, 0, 0, 0, static_cast<int32_t>(ebpf_op::XDP_DROP));
  // 27: EXIT
  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);

  // Patch the 4 forward jump offsets cleanly (off = target_idx - (cur_idx + 1))
  auto patch_off = [&](size_t insn_idx, int16_t off) {
    uint16_t u = static_cast<uint16_t>(off);
    p[insn_idx * 8 + 2] = static_cast<uint8_t>(u & 0xFFU);
    p[insn_idx * 8 + 3] = static_cast<uint8_t>((u >> 8) & 0xFFU);
  };
  patch_off(1, 22); // insn 1 -> 24
  patch_off(4, 19); // insn 4 -> 24
  patch_off(6, 17); // insn 6 -> 24
  patch_off(8, 17); // insn 8 -> 26
  return p;
}

// Comprehensive RFC 9669 ISA Functional Vector:
//   - ALU32 zero-extension (0xFFFF_FFFF + 1 -> 0, 0x8000_0000 -> +0x8000_0000, 0 - 1 -> 0xFFFF_FFFF)
//   - ALU64 (ADD/SUB/MUL/DIV/MOD/XOR/OR/AND/LSH/RSH/ARSH, div-by-zero == 0!)
//   - LD_IMM64 16B wide 64-bit immediate WITH imm_lo32[31]==1 AND byte15!=0 (0xCAFEBABE_87654321ULL)
//   - Signed vs Unsigned JMP / JMP32
//   - LDX / STX / ST (dual-LE imm store!) (B/H/W/DW) + BPF_ATOMIC (ATOMIC_DW AMOADD)
//   - BPF_CALL + BPF_EXIT
inline std::vector<uint8_t> make_ebpf_isa_conformance_stream() {
  std::vector<uint8_t> p;
  // ALU32 zero-extension proofs (MUST zero-extend bit[63:32] == 0!)
  ebpf_emit(p, ebpf_op::MOV32_K, 1, 0, 0, static_cast<int32_t>(0xFFFFFFFFU)); // R1 = 0x0000_0000_FFFF_FFFF
  ebpf_emit(p, ebpf_op::ADD32_K, 1, 0, 0, 1);                                 // R1 = 0x0000_0000_0000_0000
  ebpf_emit(p, ebpf_op::MOV32_K, 2, 0, 0, static_cast<int32_t>(0x80000000U)); // R2 = 0x0000_0000_8000_0000
  ebpf_emit(p, ebpf_op::MOV32_K, 3, 0, 0, 0);
  ebpf_emit(p, ebpf_op::SUB32_K, 3, 0, 0, 1);                                 // R3 = 0x0000_0000_FFFF_FFFF
  // LD_IMM64 16-byte wide 64-bit immediate with imm_lo32[31]==1 AND byte15==0xCA!
  ebpf_emit_ld_imm64(p, 4, 0xCAFEBABE87654321ULL);
  // ALU64 arithmetic + bit ops + DIV/MOD + RFC 9669 div-by-zero == 0!
  ebpf_emit(p, ebpf_op::MOV64_K, 5, 0, 0, 1000);
  ebpf_emit(p, ebpf_op::MUL64_K, 5, 0, 0, 7);                                 // R5 = 7000
  ebpf_emit(p, ebpf_op::DIV64_K, 5, 0, 0, 10);                                // R5 = 700
  ebpf_emit(p, ebpf_op::MOD64_K, 5, 0, 0, 97);                                // R5 = 21
  ebpf_emit(p, ebpf_op::XOR64_K, 5, 0, 0, 0x55);                              // R5 = 21 ^ 0x55 = 64
  ebpf_emit(p, ebpf_op::LSH64_K, 5, 0, 0, 4);                                 // R5 = 1024
  ebpf_emit(p, ebpf_op::RSH64_K, 5, 0, 0, 2);                                 // R5 = 256
  // Div-by-zero / Mod-by-zero register & imm checks (R1 == 0 -> RFC 9669 requires result == 0!)
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, 42);
  ebpf_emit(p, ebpf_op::DIV64_X, 6, 1, 0, 0);                                 // R6 = 42 / 0 -> 0!
  ebpf_emit(p, ebpf_op::MOV64_K, 7, 0, 0, 42);
  ebpf_emit(p, ebpf_op::MOD64_X, 7, 1, 0, 0);                                 // R7 = 42 % 0 -> 0!
  ebpf_emit(p, ebpf_op::OR64_X,  1, 6, 0, 0);                                 // R1 |= R6 (still 0!)
  ebpf_emit(p, ebpf_op::OR64_X,  1, 7, 0, 0);                                 // R1 |= R7 (still 0!)
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, 99);
  ebpf_emit(p, ebpf_op::DIV64_K, 6, 0, 0, 0);                                 // R6 = 99 / 0 -> 0!
  ebpf_emit(p, ebpf_op::OR64_X,  1, 6, 0, 0);                                 // R1 still 0!
  // ALU32 DIV_X where upper 32 bits of divisor are NON-ZERO (0xDEAD0000_00000000 -> low32==0 -> MUST return 0!)
  ebpf_emit_ld_imm64(p, 8, 0xDEAD000000000000ULL);
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, 77);
  ebpf_emit(p, ebpf_op::DIV32_X, 6, 8, 0, 0);                                 // R6 = 77 /u 0 (32b) -> 0!
  ebpf_emit(p, ebpf_op::OR64_X,  1, 6, 0, 0);                                 // R1 still 0!
  // BPF_END (Zbb REV8 byte-swap TO_BE 16/32/64 & TO_LE 16)
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, 0x1234);
  ebpf_emit(p, ebpf_op::END_BE,  6, 0, 0, 16);                                // R6 = 0x3412 (htons!)
  ebpf_emit(p, ebpf_op::STX_MEM_H, 10, 6, -24, 0);                            // [R10-24] = 0x3412
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, 0x12345678);
  ebpf_emit(p, ebpf_op::END_BE,  6, 0, 0, 32);                                // R6 = 0x78563412 (htonl!)
  ebpf_emit(p, ebpf_op::STX_MEM_W, 10, 6, -28, 0);                            // [R10-28] = 0x78563412
  ebpf_emit(p, ebpf_op::END_LE,  6, 0, 0, 16);                                // R6 = 0x3412 (trunc16 LE!)
  ebpf_emit(p, ebpf_op::STX_MEM_H, 10, 6, -30, 0);                            // [R10-30] = 0x3412
  // Memory B/H/W/DW store & load (including ST_MEM_W dual-LE imm store) + BPF_ATOMIC AMOADD
  ebpf_emit(p, ebpf_op::STX_MEM_DW, 10, 4, -8, 0);
  ebpf_emit(p, ebpf_op::LDX_MEM_DW, 6, 10, -8, 0);                            // R6 = 0xCAFEBABE87654321
  ebpf_emit(p, ebpf_op::ST_MEM_W,   10, 0, -12, 0x13572468);                  // dual-LE ST_W!
  ebpf_emit(p, ebpf_op::LDX_MEM_W,  7, 10, -12, 0);                           // R7 = 0x13572468
  ebpf_emit(p, ebpf_op::STX_MEM_H,  10, 5, -14, 0);
  ebpf_emit(p, ebpf_op::LDX_MEM_H,  8, 10, -14, 0);                           // R8 = 256
  ebpf_emit(p, ebpf_op::STX_MEM_B,  10, 5, -15, 0);
  ebpf_emit(p, ebpf_op::LDX_MEM_B,  9, 10, -15, 0);                           // R9 = 0 (256 & 0xFF)
  ebpf_emit(p, ebpf_op::ATOMIC_DW,  10, 5, -8, 0x00);                         // AMOADD [R10-8], R5
  // Signed vs unsigned JMP / JMP32 (native hardware JMP_K & JMP32_X!)
  ebpf_emit(p, ebpf_op::JGT_K,    2, 0, 1, 10);                               // 0x80000000u > 10 (taken -> skip next)
  ebpf_emit(p, ebpf_op::ADD64_K,  1, 0, 0, 111);                              // skipped!
  ebpf_emit(p, ebpf_op::JSGT_K,   2, 0, 1, 10);                               // +0x80000000 > 10 (taken -> skip next)
  ebpf_emit(p, ebpf_op::ADD64_K,  1, 0, 0, 222);                              // skipped!
  ebpf_emit(p, ebpf_op::JSGT32_X, 2, 1, 1, 0);                                // (int32)0x80000000 < (int32)0 (NOT taken!)
  ebpf_emit(p, ebpf_op::ADD64_K,  5, 0, 0, 1);                                // executed -> R5 = 257!
  ebpf_emit(p, ebpf_op::JEQ32_K,  5, 0, 1, 257);                              // dual-LE JEQ32_K taken -> skip next!
  ebpf_emit(p, ebpf_op::ADD64_K,  1, 0, 0, 333);                              // skipped!
  // Helper call & exit
  ebpf_emit(p, ebpf_op::CALL, 0, 0, 0, 2);
  ebpf_emit(p, ebpf_op::MOV64_X, 0, 5, 0, 0);
  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);
  return p;
}

// 16-byte LD_IMM64 intentionally placed at offset 56..71 straddling a 64B cacheline boundary!
// Verifies stitch_strad_16b (Omni) & XIP_SBUF 16B refill (Nano), byte 15 (0xDE), AND lo32[31]==1!
inline std::vector<uint8_t> make_ebpf_ld_imm64_straddle_64b() {
  std::vector<uint8_t> p;
  // 7 x 8B = 56 bytes (offsets 0..55)
  ebpf_emit(p, ebpf_op::MOV64_K, 1, 0, 0, 1);
  ebpf_emit(p, ebpf_op::ADD64_K, 1, 0, 0, 2);
  ebpf_emit(p, ebpf_op::ADD64_K, 1, 0, 0, 3);
  ebpf_emit(p, ebpf_op::ADD64_K, 1, 0, 0, 4);
  ebpf_emit(p, ebpf_op::ADD64_K, 1, 0, 0, 5);
  ebpf_emit(p, ebpf_op::ADD64_K, 1, 0, 0, 6);
  ebpf_emit(p, ebpf_op::ADD64_K, 1, 0, 0, 7);                                 // R1 = 28
  // Offset 56..71: 16B LD_IMM64 straddling 64B boundary (bytes 56..63 in line 0, 64..71 in line 1!)
  ebpf_emit_ld_imm64(p, 4, 0xDEADBEEF98765432ULL);
  // Offset 72..79: R4 += 1 -> 0xDEADBEEF98765433ULL
  ebpf_emit(p, ebpf_op::ADD64_K, 4, 0, 0, 1);
  return p;
}

// Unsupported BPF_ATOMIC subop (imm=0x51 != 0x00 ADD) to verify cam_hi_byte4_en fails closed!
inline std::vector<uint8_t> make_ebpf_unsupported_atomic_stream() {
  std::vector<uint8_t> p;
  ebpf_emit(p, ebpf_op::ATOMIC_DW, 10, 5, -8, 0x51); // BPF_AND|BPF_FETCH -> must bailout, NOT AMOADD!
  return p;
}

// Tight backward-branch eBPF infinite loop for Safepoint watchdog preemption (<= 8 cycles)
inline std::vector<uint8_t> make_ebpf_infinite_loop_stream() {
  std::vector<uint8_t> p;
  ebpf_emit(p, ebpf_op::ADD64_K, 1, 0, 0, 1);        // 0x00: R1 += 1
  ebpf_emit(p, ebpf_op::JGT_K,   1, 0, -2, 0);       // 0x08: backward branch -> 0x00!
  return p;
}

// High-intensity 64B-cacheline-straddling eBPF stress loop (12 insns = 96B -> crosses 64B
// cacheline boundary cleanly every iteration!) with backward branch at insn 11 -> insn 0!
inline std::vector<uint8_t> make_ebpf_stress_loop_96b() {
  std::vector<uint8_t> p;
  ebpf_emit(p, ebpf_op::LDX_MEM_H,  2, 1, 12, 0);       // 0x00: load ethertype
  ebpf_emit(p, ebpf_op::LDX_MEM_B,  3, 1, 23, 0);       // 0x08: load ip proto
  ebpf_emit(p, ebpf_op::LDX_MEM_H,  4, 1, 36, 0);       // 0x10: load udp port
  ebpf_emit(p, ebpf_op::ADD32_X,    5, 2, 0, 0);        // 0x18: 32b zext acc += ethertype
  ebpf_emit(p, ebpf_op::XOR64_X,    5, 3, 0, 0);        // 0x20: acc ^= proto
  ebpf_emit(p, ebpf_op::ADD64_X,    5, 4, 0, 0);        // 0x28: acc += port
  ebpf_emit(p, ebpf_op::STX_MEM_DW, 10, 5, -8, 0);      // 0x30: store scratch [R10-8]
  ebpf_emit(p, ebpf_op::ATOMIC_DW,  10, 6, -16, 0x00);  // 0x38: atomic packet counter += R6
  ebpf_emit(p, ebpf_op::LDX_MEM_DW, 7, 10, -8, 0);      // 0x40 (Line 1!): reload [R10-8]
  ebpf_emit(p, ebpf_op::ADD64_X,    8, 7, 0, 0);        // 0x48: total += scratch
  ebpf_emit(p, ebpf_op::SUB64_K,    9, 0, 0, 1);        // 0x50: iter_cnt -= 1
  ebpf_emit(p, ebpf_op::JGT_K,      9, 0, -12, 0);      // 0x58: backward branch -> 0x00!
  return p;
}

} // namespace v32_tb

#endif // MOSAIC_V32_EBPF_VECTORS_HPP_
