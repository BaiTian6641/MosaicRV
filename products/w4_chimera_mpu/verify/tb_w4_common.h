// ============================================================================
// tb_w4_common.h -- Shared RV64GC + RVA23 + RVV 1.0 + Zacas/Zabha/Zalasr/Ztso
// boot program generator, ELF64 loader, unaligned-fetch & MEIP/SEIP IRQ
// regression builders, and SKU geometry verifier for live Verilator product
// simulations (`tb_w4_axi4.cpp` and `tb_w4_wishbone.cpp`).
// ============================================================================

#ifndef W4_CHIMERA_MPU_TB_COMMON_H_
#define W4_CHIMERA_MPU_TB_COMMON_H_

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "w4_sku_expected.h"

namespace w4_tb {

constexpr uint64_t kRamBase     = 0x80000000ull;
constexpr uint64_t kRamSize     = 0x00200000ull; // 2 MiB
constexpr uint64_t kSigBase     = 0x80000400ull; // 4 x 8B benchmark signature area
constexpr uint64_t kToHost      = 0x80001000ull;
constexpr uint64_t kFrame       = 0x80002000ull; // Golden result frame
constexpr uint64_t kScratch     = 0x80003000ull; // Atomic/Zacas/Zabha/Zalasr scratch
constexpr uint64_t kVecSrcA     = 0x80003100ull; // RVV 1.0 input vector A (4x u32)
constexpr uint64_t kVecSrcB     = 0x80003140ull; // RVV 1.0 input vector B (4x u32)
constexpr uint64_t kSnoopLine0  = 0x80003200ull; // RVWMO snoop test line (mcfg_ztso=0)
constexpr uint64_t kSnoopLine1  = 0x80003240ull; // Ztso  snoop test line (mcfg_ztso=1)
constexpr uint64_t kIrqDoorbell = 0x80003400ull; // Deterministic IRQ test mailbox

constexpr uint32_t kCrSstatus   = 0x100;
constexpr uint32_t kCrSie       = 0x104;
constexpr uint32_t kCrStvec     = 0x105;
constexpr uint32_t kCrSepc      = 0x141;
constexpr uint32_t kCrScause    = 0x142;
constexpr uint32_t kCrSip       = 0x144;
constexpr uint32_t kCrVsstatus  = 0x200;
constexpr uint32_t kCrVsie      = 0x204;
constexpr uint32_t kCrVstvec    = 0x205;
constexpr uint32_t kCrVsepc     = 0x241;
constexpr uint32_t kCrVscause   = 0x242;
constexpr uint32_t kCrMstatus   = 0x300;
constexpr uint32_t kCrMedeleg   = 0x302;
constexpr uint32_t kCrMideleg   = 0x303;
constexpr uint32_t kCrMie       = 0x304;
constexpr uint32_t kCrMtvec     = 0x305;
constexpr uint32_t kCrMepc      = 0x341;
constexpr uint32_t kCrMcause    = 0x342;
constexpr uint32_t kCrMip       = 0x344;
constexpr uint32_t kCrPmpcfg0   = 0x3A0;
constexpr uint32_t kCrPmpaddr0  = 0x3B0;
constexpr uint32_t kCrHstatus   = 0x600;
constexpr uint32_t kCrHideleg   = 0x603;
constexpr uint32_t kCrHie       = 0x604;
constexpr uint32_t kCrHvip      = 0x645;
constexpr uint32_t kCrMcfgZtso  = 0x7C1;

constexpr uint32_t X0 = 0, T0 = 5, T1 = 6, T2 = 7, S0 = 8, S1 = 9,
                   A0 = 10, A1 = 11, A2 = 12, A3 = 13, A4 = 14, S2 = 18,
                   T3 = 28, T4 = 29, T5 = 30, T6 = 31;
constexpr uint32_t F0 = 0, F1 = 1, F2 = 2, F3 = 3;
constexpr uint32_t V1 = 1, V2 = 2, V3 = 3;

constexpr uint32_t F3_B = 0, F3_H = 1, F3_W = 2, F3_D = 3;

class FlatRam {
 public:
  explicit FlatRam(uint64_t base = kRamBase, uint64_t size = kRamSize)
      : base_(base), mem_(size, 0) {}

  void Reset() {
    std::fill(mem_.begin(), mem_.end(), 0);
    tohost_written_ = false;
    tohost_val_ = 0;
    doorbell_written_ = false;
    doorbell_val_ = 0;
  }

  bool InRange(uint64_t addr, uint64_t len) const {
    return (addr >= base_) && ((addr - base_) + len <= mem_.size());
  }

  uint64_t Read64Aligned(uint64_t addr, bool* fault) const {
    const uint64_t aligned = addr & ~7ull;
    if (!InRange(aligned, 8)) {
      *fault = true;
      return 0;
    }
    *fault = false;
    uint64_t v = 0;
    const size_t off = static_cast<size_t>(aligned - base_);
    for (int i = 0; i < 8; i++) {
      v |= static_cast<uint64_t>(mem_[off + i]) << (8 * i);
    }
    return v;
  }

  bool Write64Strobe(uint64_t addr, uint64_t data, uint8_t strb) {
    const uint64_t aligned = addr & ~7ull;
    if (!InRange(aligned, 8)) {
      return false;
    }
    const size_t off = static_cast<size_t>(aligned - base_);
    for (int i = 0; i < 8; i++) {
      if ((strb >> i) & 1u) {
        mem_[off + i] = static_cast<uint8_t>((data >> (8 * i)) & 0xFFu);
      }
    }
    if (aligned == kToHost && (strb & 0x01u) && (data != 0)) {
      tohost_written_ = true;
      tohost_val_ = data;
    }
    if (aligned == kIrqDoorbell && (strb & 0x01u)) {
      doorbell_written_ = true;
      doorbell_val_ = data;
    }
    return true;
  }

  void PutByte(uint64_t addr, uint8_t b) {
    if (InRange(addr, 1)) {
      mem_[static_cast<size_t>(addr - base_)] = b;
    }
  }

  void PutHalf16(uint64_t addr, uint16_t h) {
    const size_t off = static_cast<size_t>(addr - base_);
    mem_[off + 0] = static_cast<uint8_t>(h & 0xFFu);
    mem_[off + 1] = static_cast<uint8_t>((h >> 8) & 0xFFu);
  }

  void PutWord32(uint64_t addr, uint32_t w) {
    const size_t off = static_cast<size_t>(addr - base_);
    for (int i = 0; i < 4; i++) {
      mem_[off + i] = static_cast<uint8_t>((w >> (8 * i)) & 0xFFu);
    }
  }

  void PutWord64(uint64_t addr, uint64_t v) {
    const size_t off = static_cast<size_t>(addr - base_);
    for (int i = 0; i < 8; i++) {
      mem_[off + i] = static_cast<uint8_t>((v >> (8 * i)) & 0xFFu);
    }
  }

  uint64_t GetWord64(uint64_t addr) const {
    bool fault = false;
    return Read64Aligned(addr, &fault);
  }

  bool LoadElf64(const std::string& path, uint64_t* entry_out = nullptr) {
    std::ifstream ifs(path, std::ios::binary | std::ios::ate);
    if (!ifs.is_open()) {
      std::fprintf(stderr, "FAIL [ELF]: cannot open %s\n", path.c_str());
      return false;
    }
    const std::streamsize fsize = ifs.tellg();
    if (fsize < 64) {
      std::fprintf(stderr, "FAIL [ELF]: file too small (%lld B): %s\n",
                   static_cast<long long>(fsize), path.c_str());
      return false;
    }
    std::vector<uint8_t> buf(static_cast<size_t>(fsize));
    ifs.seekg(0, std::ios::beg);
    if (!ifs.read(reinterpret_cast<char*>(buf.data()), fsize)) {
      std::fprintf(stderr, "FAIL [ELF]: read error on %s\n", path.c_str());
      return false;
    }
    if (buf[0] != 0x7Fu || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F' ||
        buf[4] != 2u || buf[5] != 1u) {
      std::fprintf(stderr, "FAIL [ELF]: not little-endian ELF64: %s\n", path.c_str());
      return false;
    }
    auto rd16 = [&](size_t o) -> uint16_t {
      return static_cast<uint16_t>(buf[o]) | (static_cast<uint16_t>(buf[o + 1]) << 8);
    };
    auto rd32 = [&](size_t o) -> uint32_t {
      return static_cast<uint32_t>(buf[o]) |
             (static_cast<uint32_t>(buf[o + 1]) << 8) |
             (static_cast<uint32_t>(buf[o + 2]) << 16) |
             (static_cast<uint32_t>(buf[o + 3]) << 24);
    };
    auto rd64 = [&](size_t o) -> uint64_t {
      return static_cast<uint64_t>(rd32(o)) | (static_cast<uint64_t>(rd32(o + 4)) << 32);
    };
    const uint16_t e_machine = rd16(18);
    if (e_machine != 243u) {
      std::fprintf(stderr, "FAIL [ELF]: e_machine=%u != 243 (RISC-V)\n", e_machine);
      return false;
    }
    const uint64_t e_entry     = rd64(24);
    const uint64_t e_phoff     = rd64(32);
    const uint16_t e_phentsize = rd16(54);
    const uint16_t e_phnum     = rd16(56);
    if (entry_out) *entry_out = e_entry;

    size_t loaded_segs = 0;
    for (uint16_t i = 0; i < e_phnum; i++) {
      const size_t ph = static_cast<size_t>(e_phoff) + static_cast<size_t>(i) * e_phentsize;
      if (ph + 56 > buf.size()) {
        std::fprintf(stderr, "FAIL [ELF]: phdr %u out of bounds\n", i);
        return false;
      }
      const uint32_t p_type   = rd32(ph + 0);
      const uint64_t p_offset = rd64(ph + 8);
      const uint64_t p_vaddr  = rd64(ph + 16);
      const uint64_t p_paddr  = rd64(ph + 24);
      const uint64_t p_filesz = rd64(ph + 32);
      const uint64_t p_memsz  = rd64(ph + 40);
      if (p_type != 1u || p_memsz == 0) continue; // PT_LOAD only
      const uint64_t dst = (p_paddr != 0) ? p_paddr : p_vaddr;
      if (!InRange(dst, p_memsz)) {
        std::fprintf(stderr, "FAIL [ELF]: PT_LOAD [0x%llx, +0x%llx) outside 2 MiB RAM\n",
                     static_cast<unsigned long long>(dst),
                     static_cast<unsigned long long>(p_memsz));
        return false;
      }
      if (p_offset + p_filesz > buf.size()) {
        std::fprintf(stderr, "FAIL [ELF]: PT_LOAD file range out of bounds\n");
        return false;
      }
      const size_t ram_off = static_cast<size_t>(dst - base_);
      std::memset(&mem_[ram_off], 0, static_cast<size_t>(p_memsz));
      if (p_filesz > 0) {
        std::memcpy(&mem_[ram_off], &buf[static_cast<size_t>(p_offset)],
                    static_cast<size_t>(p_filesz));
      }
      ++loaded_segs;
    }
    if (loaded_segs == 0) {
      std::fprintf(stderr, "FAIL [ELF]: no PT_LOAD segments in %s\n", path.c_str());
      return false;
    }
    return true;
  }

  bool tohost_written() const { return tohost_written_; }
  uint64_t tohost_val() const { return tohost_val_; }
  bool doorbell_written() const { return doorbell_written_; }
  uint64_t doorbell_val() const { return doorbell_val_; }
  void ClearDoorbellFlag() { doorbell_written_ = false; }

 private:
  uint64_t base_;
  std::vector<uint8_t> mem_;
  bool tohost_written_ = false;
  uint64_t tohost_val_ = 0;
  bool doorbell_written_ = false;
  uint64_t doorbell_val_ = 0;
};

template <typename DutT>
inline bool VerifySkuGeometry(const DutT& dut, const char* tag) {
  bool ok = true;
  auto chk = [&](const char* name, uint32_t got, uint32_t exp) {
    if (got != exp) {
      std::fprintf(stderr, "FAIL [%s SKU=%s]: %s got %u, expected %u\n",
                   tag, w4_sku_expected::kSkuName, name, got, exp);
      ok = false;
    }
  };
  chk("product_sku_o",    dut.product_sku_o,    w4_sku_expected::kSkuEnumVal);
  chk("geom_sku_match_o", dut.geom_sku_match_o, 1u);
  chk("geom_decode_w_o",  dut.geom_decode_w_o,  w4_sku_expected::kDecodeWidth);
  chk("geom_rename_w_o",  dut.geom_rename_w_o,  w4_sku_expected::kRenameWidth);
  chk("geom_retire_w_o",  dut.geom_retire_w_o,  w4_sku_expected::kRetireWidth);
  chk("geom_rob_n_o",     dut.geom_rob_n_o,     w4_sku_expected::kRobEntries);
  chk("geom_prf_n_o",     dut.geom_prf_n_o,     w4_sku_expected::kPrfEntries);
  chk("geom_lq_n_o",      dut.geom_lq_n_o,      w4_sku_expected::kLqEntries);
  chk("geom_sq_n_o",      dut.geom_sq_n_o,      w4_sku_expected::kSqEntries);
  chk("geom_lsu_n_o",     dut.geom_lsu_n_o,     w4_sku_expected::kLsuUnits);
  chk("geom_fpu_n_o",     dut.geom_fpu_n_o,     w4_sku_expected::kFpuUnits);
  chk("geom_vpu_lanes_o", dut.geom_vpu_lanes_o, w4_sku_expected::kVpuLanes);
  if (dut.product_id_o != 0x57344D50u) {
    std::fprintf(stderr, "FAIL [%s]: product_id_o=0x%08x != 0x57344D50\n",
                 tag, dut.product_id_o);
    ok = false;
  }
  return ok;
}

class MiniAsm {
 public:
  explicit MiniAsm(uint64_t base) : base_(base) {}

  static uint32_t R(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3,
                    uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t I(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd,
                    uint32_t op) {
    return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) |
           (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t S(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3,
                    uint32_t op) {
    const uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 5) & 0x7Fu) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
           ((u & 0x1Fu) << 7) | op;
  }
  static uint32_t B(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3) {
    const uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 12) & 1u) << 31) |
           (((u >> 5) & 0x3Fu) << 25) |
           (rs2 << 20) |
           (rs1 << 15) |
           (f3 << 12) |
           (((u >> 1) & 0xFu) << 8) |
           (((u >> 11) & 1u) << 7) |
           0x63u;
  }
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  static uint32_t Amo(uint32_t f5, uint32_t aq, uint32_t rl, uint32_t f3,
                      uint32_t rd, uint32_t rs1, uint32_t rs2) {
    return 0x2Fu | (rd << 7) | (f3 << 12) | (rs1 << 15) | (rs2 << 20) |
           (rl << 25) | (aq << 26) | (f5 << 27);
  }

  uint64_t CurPc() const { return base_ + bytes_.size(); }

  void Emit16(uint16_t h) {
    bytes_.push_back(static_cast<uint8_t>(h & 0xFFu));
    bytes_.push_back(static_cast<uint8_t>((h >> 8) & 0xFFu));
  }
  void Emit(uint32_t w) {
    for (int i = 0; i < 4; i++) {
      bytes_.push_back(static_cast<uint8_t>((w >> (8 * i)) & 0xFFu));
    }
  }
  void CNop() { Emit16(0x0001u); }
  void Nop() { Addi(X0, X0, 0); }
  void PadCNopTo(uint64_t target_pc) {
    while (CurPc() < target_pc) CNop();
  }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 0, rd, 0x13)); }
  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x00, rs2, rs1, 0, rd, 0x33)); }
  void And(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x00, rs2, rs1, 7, rd, 0x33)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20) { Emit(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { Emit(S(imm, rs2, rs1, 3, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t imm) { Emit(B(imm, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t imm) { Emit(B(imm, rs2, rs1, 1)); }
  void Fence() { Emit(0x0FF0000Fu); }
  void FenceI() { Emit(0x0000100Fu); }
  void JalSelf() { Emit(0x0000006Fu); }
  void Ecall() { Emit(0x00000073u); }
  void Mret() { Emit(0x30200073u); }
  void Sret() { Emit(0x10200073u); }
  void SfenceVma(uint32_t rs1 = 0, uint32_t rs2 = 0) { Emit(R(0x09u, rs2, rs1, 0, 0, 0x73u)); }
  void HfenceVvma(uint32_t rs1 = 0, uint32_t rs2 = 0) { Emit(R(0x11u, rs2, rs1, 0, 0, 0x73u)); }
  void HfenceGvma(uint32_t rs1 = 0, uint32_t rs2 = 0) { Emit(R(0x31u, rs2, rs1, 0, 0, 0x73u)); }
  void HlvD(uint32_t rd, uint32_t rs1) { Emit(R(0x36u, 0, rs1, 4, rd, 0x73u)); }
  void HsvD(uint32_t rs2, uint32_t rs1) { Emit(R(0x37u, rs2, rs1, 4, 0, 0x73u)); }

  // RV64M
  void Mul(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x01, rs2, rs1, 0, rd, 0x33)); }
  void Divu(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x01, rs2, rs1, 5, rd, 0x33)); }

  // RVA23 B (Zba/Zbb/Zbs) + Zicond
  void Sh2add(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x10, rs2, rs1, 4, rd, 0x33)); }
  void Cpop(uint32_t rd, uint32_t rs1) { Emit(I(0x602, rs1, 1, rd, 0x13)); }
  void Bseti(uint32_t rd, uint32_t rs1, uint32_t sh) {
    Emit((0x0Au << 26) | ((sh & 0x3Fu) << 20) | (rs1 << 15) | (1u << 12) | (rd << 7) | 0x13u);
  }
  void CzeroEqz(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x07, rs2, rs1, 5, rd, 0x33)); }

  // RV64D FP
  void FmvDX(uint32_t fd, uint32_t rs1) { Emit(R(0x79, 0, rs1, 0, fd, 0x53)); }
  void FmvXD(uint32_t rd, uint32_t fs1) { Emit(R(0x71, 0, fs1, 0, rd, 0x53)); }
  void FaddD(uint32_t fd, uint32_t fs1, uint32_t fs2) { Emit(R(0x01, fs2, fs1, 0, fd, 0x53)); }
  void FmulD(uint32_t fd, uint32_t fs1, uint32_t fs2) { Emit(R(0x09, fs2, fs1, 0, fd, 0x53)); }

  // RVV 1.0
  void Vsetvli(uint32_t rd, uint32_t rs1, uint32_t vtypei) {
    Emit(((vtypei & 0x7FFu) << 20) | (rs1 << 15) | (7u << 12) | (rd << 7) | 0x57u);
  }
  void Vle32(uint32_t vd, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (6u << 12) | (vd << 7) | 0x07u);
  }
  void Vse32(uint32_t vs3, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (6u << 12) | (vs3 << 7) | 0x27u);
  }
  void VaddVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (vs2 << 20) | (vs1 << 15) | (0u << 12) | (vd << 7) | 0x57u);
  }

  // CSR
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(static_cast<int32_t>(csr), rs1, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(static_cast<int32_t>(csr), rs1, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(static_cast<int32_t>(csr), rs1, 3, rd, 0x73)); }
  void Csrrsi(uint32_t rd, uint32_t csr, uint32_t zimm) { Emit(I(static_cast<int32_t>(csr), zimm & 31u, 6, rd, 0x73)); }
  void Csrrci(uint32_t rd, uint32_t csr, uint32_t zimm) { Emit(I(static_cast<int32_t>(csr), zimm & 31u, 7, rd, 0x73)); }

  // Zacas / Zabha / Zalasr
  void Amocas(uint32_t f3, uint32_t aq, uint32_t rl, uint32_t rd, uint32_t rs2, uint32_t rs1) {
    Emit(Amo(0x05u, aq, rl, f3, rd, rs1, rs2));
  }
  void AmoOp(uint32_t f5, uint32_t f3, uint32_t aq, uint32_t rl, uint32_t rd, uint32_t rs2, uint32_t rs1) {
    Emit(Amo(f5, aq, rl, f3, rd, rs1, rs2));
  }
  void LasrLoad(uint32_t f3, uint32_t aq, uint32_t rl, uint32_t rd, uint32_t rs1) {
    Emit(Amo(0x06u, aq, rl, f3, rd, rs1, 0));
  }
  void LasrStore(uint32_t f3, uint32_t aq, uint32_t rl, uint32_t rs2, uint32_t rs1) {
    Emit(Amo(0x07u, aq, rl, f3, 0, rs1, rs2));
  }

  void Li32(uint32_t rd, uint32_t v) {
    if (v <= 0x7FFu) {
      Addi(rd, X0, static_cast<int32_t>(v));
      return;
    }
    const uint32_t lo = v & 0xFFFu;
    const uint32_t hi = (v + 0x800u) >> 12;
    Lui(rd, hi & 0xFFFFFu);
    Addi(rd, rd, static_cast<int32_t>(lo) - ((lo & 0x800u) ? 0x1000 : 0));
    Slli(rd, rd, 32);
    Srli(rd, rd, 32);
  }

  void Li64(uint32_t rd, uint64_t v, uint32_t scratch) {
    Li32(rd, static_cast<uint32_t>(v >> 32));
    Slli(rd, rd, 32);
    Li32(scratch, static_cast<uint32_t>(v));
    Or(rd, rd, scratch);
  }

  void LoadIntoRam(FlatRam* ram, bool append_park = true) const {
    for (size_t i = 0; i < bytes_.size(); i++) {
      ram->PutByte(base_ + i, bytes_[i]);
    }
    if (append_park) {
      uint64_t end = (base_ + bytes_.size() + 3ull) & ~3ull;
      for (uint64_t addr = end; addr < end + 0x40ull; addr += 4) {
        ram->PutWord32(addr, 0x0000006Fu);
      }
    }
  }

 private:
  uint64_t base_;
  std::vector<uint8_t> bytes_;
};

// ============================================================================
// Suite 1: Full W4-Chimera-MPU ISA + Live Ztso Snoop Boot Program
// ============================================================================
inline void BuildProductBootImage(FlatRam* ram) {
  ram->Reset();
  ram->PutWord64(kScratch + 0x00, 0x1122334455807788ull); // amocas.b target (+2)
  ram->PutWord64(kScratch + 0x08, 0xAAAABBBB8001DDDDull); // amocas.h target (+2)
  ram->PutWord64(kScratch + 0x10, 0x8765432112345678ull); // amocas.w target (+4)
  ram->PutWord64(kScratch + 0x18, 0xFEDCBA9876543210ull); // amocas.d hit target
  ram->PutWord64(kScratch + 0x20, 0xCAFEBABE13579BDFull); // amocas.d miss target
  ram->PutWord64(kScratch + 0x28, 0x00000000000000F0ull); // Zabha amoadd.b target (+0)
  ram->PutWord64(kScratch + 0x30, 0x00000000BEEF1234ull); // Zabha amoswap.h target (+2)
  ram->PutWord64(kScratch + 0x38, 0x0123456789ABCDEFull); // Zalasr ld.aq/sd.rl target

  ram->PutWord32(kVecSrcA + 0,  10u);
  ram->PutWord32(kVecSrcA + 4,  20u);
  ram->PutWord32(kVecSrcA + 8,  30u);
  ram->PutWord32(kVecSrcA + 12, 40u);
  ram->PutWord32(kVecSrcB + 0,   1u);
  ram->PutWord32(kVecSrcB + 4,   2u);
  ram->PutWord32(kVecSrcB + 8,   3u);
  ram->PutWord32(kVecSrcB + 12,  4u);

  ram->PutWord64(kSnoopLine0, 0x5555AAAA11112222ull);
  ram->PutWord64(kSnoopLine1, 0xAAAA555533334444ull);

  MiniAsm a(kRamBase);
  a.Li32(S1, static_cast<uint32_t>(kFrame));

  // Enable mstatus.FS (bit 13) and mstatus.VS (bit 9) for FP64 + RVV 1.0
  a.Li32(T0, 0x2200u);
  a.Csrrs(X0, kCrMstatus, T0);

  // --- Phase 1: RV64IM + B (Zba/Zbb/Zbs) + Zicond + RV64D FP ---
  a.Li32(T0, 123u);
  a.Li32(T1, 456u);
  a.Mul(T2, T0, T1);           // 56088
  a.Li32(T3, 7u);
  a.Divu(T2, T2, T3);          // 8012
  a.Sh2add(T2, T3, T2);        // (7 << 2) + 8012 = 8040
  a.Bseti(T2, T2, 40);         // 0x00000100_00001F68
  a.Cpop(T4, T2);              // popcount(0x10000001F68) = 9
  a.Add(T2, T2, T4);           // 0x00000100_00001F71
  a.CzeroEqz(T5, T2, T4);      // T4 != 0 -> keeps T2
  a.CzeroEqz(T6, T2, X0);      // X0 == 0 -> 0
  a.Or(T5, T5, T6);
  a.Sd(T5, S1, 0x00);          // Frame[0] = 0x0000010000001F71

  // RV64D FP: (1.5 + 2.25) * 2.0 = 7.5 (0x401E_0000_0000_0000)
  a.Li64(T0, 0x3FF8000000000000ull, T6);
  a.Li64(T1, 0x4002000000000000ull, T6);
  a.Li64(T2, 0x4000000000000000ull, T6);
  a.FmvDX(F0, T0);
  a.FmvDX(F1, T1);
  a.FmvDX(F2, T2);
  a.FaddD(F3, F0, F1);
  a.FmulD(F3, F3, F2);
  a.FmvXD(T3, F3);
  a.Sd(T3, S1, 0x08);          // Frame[1] = 0x401E000000000000

  // --- Phase 2: Mandatory RVV 1.0 (e32, m1 -> vl=4) ---
  a.Vsetvli(T0, X0, 0x010u);
  a.Sd(T0, S1, 0x10);
  a.Li32(A0, static_cast<uint32_t>(kVecSrcA));
  a.Li32(A1, static_cast<uint32_t>(kVecSrcB));
  a.Li32(A2, static_cast<uint32_t>(kFrame + 0x18));
  a.Vle32(V1, A0);
  a.Vle32(V2, A1);
  a.VaddVv(V3, V1, V2);
  a.Vse32(V3, A2);

  // --- Phase 3: Zacas + Zabha + Zalasr ---
  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x02));
  a.Li64(A1, 0xDEADBEEFCAFE0080ull, T6);
  a.Li64(A2, 0x0000000000000042ull, T6);
  a.Amocas(F3_B, 1, 0, A1, A2, A0);
  a.Sd(A1, S1, 0x28);

  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x0A));
  a.Li64(A1, 0x0000000000008001ull, T6);
  a.Li64(A2, 0x000000000000BEEFull, T6);
  a.Amocas(F3_H, 0, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x30);

  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x14));
  a.Li64(A1, 0x0000000087654321ull, T6);
  a.Li64(A2, 0x00000000CAFEBABEull, T6);
  a.Amocas(F3_W, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x38);

  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x18));
  a.Li64(A1, 0xFEDCBA9876543210ull, T6);
  a.Li64(A2, 0x0123456789ABCDEFull, T6);
  a.Amocas(F3_D, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x40);

  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x20));
  a.Li64(A1, 0xCAFEBABE13579BDEull, T6);
  a.Li64(A2, 0x0000000000000000ull, T6);
  a.Amocas(F3_D, 1, 0, A1, A2, A0);
  a.Sd(A1, S1, 0x48);

  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x28));
  a.Li32(A2, 0x20u);
  a.AmoOp(0x00u, F3_B, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x50);

  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x32));
  a.Li32(A2, 0x5A5Au);
  a.AmoOp(0x01u, F3_H, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x58);

  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x38));
  a.LasrLoad(F3_D, 1, 0, A1, A0);
  a.Sd(A1, S1, 0x60);
  a.Li64(A2, 0xA5A5A5A55A5A5A5Aull, T6);
  a.LasrStore(F3_D, 0, 1, A2, A0);

  // --- Phase 4: Dynamic Ztso CSR (0x7C1) + Live Snoop Test ---
  a.Li32(A0, static_cast<uint32_t>(kSnoopLine0));
  a.Ld(A1, A0, 0);
  a.Sd(A1, S1, 0x68);

  a.Addi(T0, X0, 1);
  a.Csrrw(X0, kCrMcfgZtso, T0);
  a.Csrrs(T1, kCrMcfgZtso, X0);
  a.Sd(T1, S1, 0x70);

  a.Li32(A0, static_cast<uint32_t>(kSnoopLine1));
  a.Ld(A1, A0, 0);
  a.Sd(A1, S1, 0x78);

  a.Csrrw(X0, kCrMcfgZtso, X0);
  a.Csrrs(T1, kCrMcfgZtso, X0);
  a.Sd(T1, S1, 0x80);

  // --- Phase 5: ToHost completion ---
  a.Fence();
  a.FenceI();
  a.Li32(T0, static_cast<uint32_t>(kToHost));
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();

  a.LoadIntoRam(ram);
}

inline bool CheckEq64(const char* name, uint64_t got, uint64_t exp) {
  if (got != exp) {
    std::fprintf(stderr, "FAIL [%s]: got 0x%016llx, expected 0x%016llx\n",
                 name, static_cast<unsigned long long>(got),
                 static_cast<unsigned long long>(exp));
    return false;
  }
  return true;
}

inline bool VerifyGoldenResults(const FlatRam& ram) {
  bool ok = true;
  ok &= CheckEq64("RV64IM+B+Zicond",    ram.GetWord64(kFrame + 0x00), 0x0000010000001F71ull);
  ok &= CheckEq64("RV64D_FP64",         ram.GetWord64(kFrame + 0x08), 0x401E000000000000ull);
  ok &= CheckEq64("RVV_vsetvli_vl",     ram.GetWord64(kFrame + 0x10), 4ull);
  ok &= CheckEq64("RVV_vadd_lo",        ram.GetWord64(kFrame + 0x18), 0x000000160000000Bull);
  ok &= CheckEq64("RVV_vadd_hi",        ram.GetWord64(kFrame + 0x20), 0x0000002C00000021ull);
  ok &= CheckEq64("Zacas_amocas_b_rd",  ram.GetWord64(kFrame + 0x28), 0xFFFFFFFFFFFFFF80ull);
  ok &= CheckEq64("Zacas_amocas_b_mem", ram.GetWord64(kScratch + 0x00), 0x1122334455427788ull);
  ok &= CheckEq64("Zacas_amocas_h_rd",  ram.GetWord64(kFrame + 0x30), 0xFFFFFFFFFFFF8001ull);
  ok &= CheckEq64("Zacas_amocas_h_mem", ram.GetWord64(kScratch + 0x08), 0xAAAABBBBBEEFDDDDull);
  ok &= CheckEq64("Zacas_amocas_w_rd",  ram.GetWord64(kFrame + 0x38), 0xFFFFFFFF87654321ull);
  ok &= CheckEq64("Zacas_amocas_w_mem", ram.GetWord64(kScratch + 0x10), 0xCAFEBABE12345678ull);
  ok &= CheckEq64("Zacas_amocas_d_rd",  ram.GetWord64(kFrame + 0x40), 0xFEDCBA9876543210ull);
  ok &= CheckEq64("Zacas_amocas_d_mem", ram.GetWord64(kScratch + 0x18), 0x0123456789ABCDEFull);
  ok &= CheckEq64("Zacas_miss_rd",      ram.GetWord64(kFrame + 0x48), 0xCAFEBABE13579BDFull);
  ok &= CheckEq64("Zacas_miss_no_wr",   ram.GetWord64(kScratch + 0x20), 0xCAFEBABE13579BDFull);
  ok &= CheckEq64("Zabha_amoadd_b_rd",  ram.GetWord64(kFrame + 0x50), 0xFFFFFFFFFFFFFFF0ull);
  ok &= CheckEq64("Zabha_amoadd_b_mem", ram.GetWord64(kScratch + 0x28), 0x0000000000000010ull);
  ok &= CheckEq64("Zabha_amoswap_h_rd", ram.GetWord64(kFrame + 0x58), 0xFFFFFFFFFFFFBEEFull);
  ok &= CheckEq64("Zabha_amoswap_h_mem",ram.GetWord64(kScratch + 0x30), 0x000000005A5A1234ull);
  ok &= CheckEq64("Zalasr_ld_aq",       ram.GetWord64(kFrame + 0x60), 0x0123456789ABCDEFull);
  ok &= CheckEq64("Zalasr_sd_rl_mem",   ram.GetWord64(kScratch + 0x38), 0xA5A5A5A55A5A5A5Aull);
  ok &= CheckEq64("RVWMO_snoop_ld",     ram.GetWord64(kFrame + 0x68), 0x5555AAAA11112222ull);
  ok &= CheckEq64("Ztso_csr_on",        ram.GetWord64(kFrame + 0x70), 1ull);
  ok &= CheckEq64("Ztso_snoop_ld",      ram.GetWord64(kFrame + 0x78), 0xAAAA555533334444ull);
  ok &= CheckEq64("Ztso_csr_off",       ram.GetWord64(kFrame + 0x80), 0ull);
  return ok;
}

// ============================================================================
// Suite 2: 4-Offset Unaligned Fetch (PC % 8 in {0, 2, 4, 6}) + 64B Line Straddle
// Mirrors the exact RVC + 32-bit CSR sequence at 0x8000001e in coremark_rva23.
// ============================================================================
inline void BuildUnalignedFetchImage(FlatRam* ram) {
  ram->Reset();
  MiniAsm a(kRamBase);

  // PC = 0x80000000 (PC % 8 == 0): 32-bit addi t0, x0, 11
  a.Addi(T0, X0, 11);
  // PC = 0x80000004 (PC % 8 == 4): 16-bit c.nop -> PC = 0x80000006
  a.CNop();
  // PC = 0x80000006 (PC % 8 == 6, crosses 8B boundary!): 32-bit addi t1, x0, 22
  a.Addi(T1, X0, 22);
  // PC = 0x8000000A (PC % 8 == 2): 32-bit addi t2, x0, 33
  a.Addi(T2, X0, 33);
  // PC = 0x8000000E (PC % 8 == 6, crosses 8B boundary!): 32-bit addi t3, x0, 44
  a.Addi(T3, X0, 44);
  // PC = 0x80000012 (PC % 8 == 2): c.nop -> PC = 0x80000014 (PC % 8 == 4)
  a.CNop();
  // PC = 0x80000014 (PC % 8 == 4): 32-bit addi t4, x0, 55
  a.Addi(T4, X0, 55);

  // Place `csrs mstatus, a0` right at 0x8000001E (exact CoreMark RVA23 offset!)
  a.Li32(A0, 0x2000u); // mstatus.FS = 1 (Initial)
  a.PadCNopTo(kRamBase + 0x3Eu);
  // PC = 0x8000003E (PC % 64 == 62! crosses 64B cache line boundary!): 32-bit addi t5, x0, 66
  a.Addi(T5, X0, 66);

  // Place `csrs mstatus, a0` at 0x8000007E (PC % 64 == 62 AND PC % 8 == 6!)
  a.PadCNopTo(kRamBase + 0x7Eu);
  a.Csrrs(X0, kCrMstatus, A0);

  // Read back mstatus & mask FS bits [14:13]
  a.Csrrs(A1, kCrMstatus, X0);
  a.Li32(A2, 0x6000u);
  a.And(A1, A1, A2);

  // Sum t0..t5 = 11+22+33+44+55+66 = 231
  a.Add(T6, T0, T1);
  a.Add(T6, T6, T2);
  a.Add(T6, T6, T3);
  a.Add(T6, T6, T4);
  a.Add(T6, T6, T5);

  a.Li32(S1, static_cast<uint32_t>(kFrame));
  a.Sd(T0, S1, 0x00);
  a.Sd(T1, S1, 0x08);
  a.Sd(T2, S1, 0x10);
  a.Sd(T3, S1, 0x18);
  a.Sd(T4, S1, 0x20);
  a.Sd(T5, S1, 0x28);
  a.Sd(T6, S1, 0x30);
  a.Sd(A1, S1, 0x38);

  a.Fence();
  a.FenceI();
  a.Li32(T0, static_cast<uint32_t>(kToHost));
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();
  a.LoadIntoRam(ram);
}

inline bool VerifyUnalignedFetchResults(const FlatRam& ram) {
  bool ok = true;
  ok &= CheckEq64("unaligned_pc_mod8_0",   ram.GetWord64(kFrame + 0x00), 11ull);
  ok &= CheckEq64("unaligned_pc_mod8_6a",  ram.GetWord64(kFrame + 0x08), 22ull);
  ok &= CheckEq64("unaligned_pc_mod8_2",   ram.GetWord64(kFrame + 0x10), 33ull);
  ok &= CheckEq64("unaligned_pc_mod8_6b",  ram.GetWord64(kFrame + 0x18), 44ull);
  ok &= CheckEq64("unaligned_pc_mod8_4",   ram.GetWord64(kFrame + 0x20), 55ull);
  ok &= CheckEq64("unaligned_pc_mod64_62", ram.GetWord64(kFrame + 0x28), 66ull);
  ok &= CheckEq64("unaligned_sum",         ram.GetWord64(kFrame + 0x30), 231ull);
  ok &= CheckEq64("unaligned_csrs_fs",     ram.GetWord64(kFrame + 0x38), 0x2000ull);
  return ok;
}

// ============================================================================
// Suite 3: Independent MEIP / SEIP + mip Read-Visibility + mideleg[9] S-Mode
// Doorbell protocol (writes to kIrqDoorbell):
//   1 -> TB drives irq_meip_i=1, irq_seip_i=0
//   2 -> TB drives irq_meip_i=0, irq_seip_i=0
//   3 -> TB drives irq_meip_i=0, irq_seip_i=1
//   4 -> TB drives irq_meip_i=0, irq_seip_i=0
// ============================================================================
inline void BuildIrqRoutingImage(FlatRam* ram) {
  ram->Reset();
  constexpr uint64_t kMTrapVec = kRamBase + 0x600ull;
  constexpr uint64_t kSTrapVec = kRamBase + 0x800ull;
  constexpr uint64_t kSEntry   = kRamBase + 0xA00ull;

  // --- Main (M-mode) ---
  MiniAsm m(kRamBase);
  m.Li32(S1, static_cast<uint32_t>(kFrame));
  m.Li32(A4, static_cast<uint32_t>(kIrqDoorbell));
  m.Addi(S0, X0, 0);
  m.Addi(S2, X0, 0);

  // Grant S-mode RWX over 2 MiB RAM [0x80000000, 0x80200000) via NAPOT pmp0
  m.Li32(T0, 0x2003FFFFu);
  m.Csrrw(X0, kCrPmpaddr0, T0);
  m.Li32(T0, 0x1Fu);
  m.Csrrw(X0, kCrPmpcfg0, T0);

  m.Li32(T0, static_cast<uint32_t>(kMTrapVec));
  m.Csrrw(X0, kCrMtvec, T0);
  m.Li32(T0, static_cast<uint32_t>(kSTrapVec));
  m.Csrrw(X0, kCrStvec, T0);
  m.Csrrw(X0, kCrMie, X0);
  m.Csrrw(X0, kCrMideleg, X0);
  m.Csrrw(X0, kCrMstatus, X0);

  // Phase A: Assert MEIP only (doorbell=1)
  m.Addi(T0, X0, 1);
  m.Sd(T0, A4, 0);
  m.Fence();
  for (int i = 0; i < 16; i++) m.Nop();

  // Read mip: MUST show MEIP(11)=1, SEIP(9)=0 -> 0x800
  m.Csrrs(T1, kCrMip, X0);
  m.Sd(T1, S1, 0x00);

  // Attempt SW clear of mip.MEIP: MUST remain 0x800 (hardware RO)
  m.Li32(T2, 0x800u);
  m.Csrrc(X0, kCrMip, T2);
  m.Csrrs(T1, kCrMip, X0);
  m.Sd(T1, S1, 0x08);

  // Enable mie.MEIE + mstatus.MIE and wait for M-mode external interrupt trap
  m.Csrrw(X0, kCrMie, T2);
  m.Csrrsi(X0, kCrMstatus, 8u);
  m.Addi(A3, A3, 1);
  m.Beq(S0, X0, -4);

  // Phase B: Assert SEIP only (doorbell=3), mask MIE
  m.Csrrci(X0, kCrMstatus, 8u);
  m.Csrrw(X0, kCrMie, X0);
  m.Addi(T0, X0, 3);
  m.Sd(T0, A4, 0);
  m.Fence();
  for (int i = 0; i < 16; i++) m.Nop();

  // Read mip: MUST show SEIP(9)=1, MEIP(11)=0 -> 0x200 (proves independent pins!)
  m.Csrrs(T1, kCrMip, X0);
  m.Sd(T1, S1, 0x18);

  // Delegate SEI (bit 9) to S-mode, enable sie.SEIE, enter S-mode with sstatus.SIE=1
  m.Li32(T2, 0x200u);
  m.Csrrw(X0, kCrMideleg, T2);
  m.Csrrw(X0, kCrSie, T2);
  m.Csrrs(T3, kCrSie, X0);
  m.Sd(T3, S1, 0x38); // sie readback = 0x200
  m.Li32(T0, 0x802u); // MPP=01 (S-mode), SIE=1, MIE=0
  m.Csrrw(X0, kCrMstatus, T0);
  m.Li32(T0, static_cast<uint32_t>(kSEntry));
  m.Csrrw(X0, kCrMepc, T0);
  m.Mret();
  m.LoadIntoRam(ram, false);

  // --- _m_trap (0x80000600) ---
  MiniAsm mt(kMTrapVec);
  mt.Csrrs(T0, kCrMcause, X0);         // +0
  mt.Addi(T1, X0, 9);                  // +4  (S-mode ECALL cause == 9)
  mt.Beq(T0, T1, 32);                  // +8  -> +40
  mt.Sd(T0, S1, 0x10);                 // +12 (MEI mcause -> Frame[2])
  mt.Csrrw(X0, kCrMie, X0);            // +16
  mt.Addi(T2, X0, 2);                  // +20
  mt.Sd(T2, A4, 0);                    // +24 (doorbell=2 -> clear irq_meip_i)
  mt.Fence();                          // +28
  mt.Addi(S0, X0, 1);                  // +32
  mt.Mret();                           // +36
  // +40: S-mode ECALL completion
  mt.Sd(T0, S1, 0x30);                 // Frame[6] = 9 (proves S-mode execution)
  mt.Fence();
  mt.FenceI();
  mt.Li32(T0, static_cast<uint32_t>(kToHost));
  mt.Addi(T1, X0, 1);
  mt.Sd(T1, T0, 0);
  mt.Fence();
  mt.FenceI();
  mt.JalSelf();
  mt.LoadIntoRam(ram, false);

  // --- _s_trap (0x80000800) ---
  MiniAsm st(kSTrapVec);
  st.Csrrs(T0, kCrScause, X0);
  st.Sd(T0, S1, 0x20);                 // Frame[4] = 0x8000000000000009 (SEI)
  st.Csrrs(T1, kCrSip, X0);
  st.Sd(T1, S1, 0x28);                 // Frame[5] = 0x200 (sip.SEIP=1)
  st.Csrrw(X0, kCrSie, X0);
  st.Addi(T2, X0, 4);
  st.Sd(T2, A4, 0);                    // doorbell=4 -> clear irq_seip_i
  st.Fence();
  st.Addi(S2, X0, 1);
  st.Sret();
  st.LoadIntoRam(ram, false);

  // --- _s_entry (0x80000A00) ---
  MiniAsm se(kSEntry);
  se.Addi(A3, A3, 1);
  se.Beq(S2, X0, -4);
  se.Ecall();                          // S-mode -> M-mode trap (mcause == 9)
  se.JalSelf();
  se.LoadIntoRam(ram, false);
}

inline bool VerifyIrqRoutingResults(const FlatRam& ram) {
  bool ok = true;
  ok &= CheckEq64("irq_meip_mip_visible", ram.GetWord64(kFrame + 0x00), 0x800ull);
  ok &= CheckEq64("irq_meip_hw_readonly", ram.GetWord64(kFrame + 0x08), 0x800ull);
  ok &= CheckEq64("irq_mei_mcause",       ram.GetWord64(kFrame + 0x10), 0x800000000000000Bull);
  ok &= CheckEq64("irq_seip_mip_indep",   ram.GetWord64(kFrame + 0x18), 0x200ull);
  ok &= CheckEq64("irq_sei_scause",       ram.GetWord64(kFrame + 0x20), 0x8000000000000009ull);
  ok &= CheckEq64("irq_sei_sip_visible",  ram.GetWord64(kFrame + 0x28), 0x200ull);
  ok &= CheckEq64("irq_smode_ecall",      ram.GetWord64(kFrame + 0x30), 9ull);
  ok &= CheckEq64("irq_sie_writable",     ram.GetWord64(kFrame + 0x38), 0x200ull);
  return ok;
}

// ============================================================================
// Suite 4 (Wave 16A-3): Live KVM Hardware Virtualization (RV64 H-Extension)
// Proves on canonical 4-wide `w4_chimera_mpu_axi4_top`:
//   M-mode -> HS-mode (`mret`) -> guest `hsv.d`/`hlv.d` + `hfence.gvma`/`hfence.vvma`
//   -> HS->VS `sret` (`hstatus.SPV=1`, `V=1`) -> delegated virtual external
//   interrupt `VSEIP` (`vscause` translated `0x8000000000000009`) -> VS->VS `sret`
//   -> VS guest payload + `ecall` VM-Exit to HS (`scause == 10`, `hstatus.SPV==1`)
//   -> `sfence.vma` (Tile-L0 flash-invalidation hook) + `hfence.gvma` + `tohost=1`.
// ============================================================================
inline void BuildKvmVirtualizationImage(FlatRam* ram) {
  ram->Reset();
  constexpr uint64_t kMTrapVec  = kRamBase + 0x0500ull;
  constexpr uint64_t kHsEntry   = kRamBase + 0x0600ull;
  constexpr uint64_t kHsTrapVec = kRamBase + 0x0800ull;
  constexpr uint64_t kVsTrapVec = kRamBase + 0x0A00ull;
  constexpr uint64_t kVsEntry   = kRamBase + 0x0C00ull;
  constexpr uint64_t kGuestMem  = kScratch + 0x0100ull;
  constexpr uint64_t kGuestMagic = 0x4B564D4845585431ull; // "KVMHEXT1"
  constexpr uint64_t kVsMagic    = 0x5653475545535431ull; // "VSGUEST1"

  // --- M-mode boot (0x8000_0000) ---
  {
    MiniAsm m(kRamBase);
    m.Li32(S1, static_cast<uint32_t>(kFrame));
    m.Li32(T0, static_cast<uint32_t>(kMTrapVec));
    m.Csrrw(X0, kCrMtvec, T0);
    // Unlocked TOR PMP over [0, kRamBase + kRamSize) with R|W|X for HS/VS
    m.Li32(T0, 0x0Fu);
    m.Csrrw(X0, kCrPmpcfg0, T0);
    m.Li32(T0, static_cast<uint32_t>((kRamBase + kRamSize) >> 2));
    m.Csrrw(X0, kCrPmpaddr0, T0);
    // Delegate VS-mode ECALL (cause 10) directly to HS-mode KVM host
    m.Li32(T0, (1u << 10));
    m.Csrrw(X0, kCrMedeleg, T0);
    m.Csrrw(X0, kCrMideleg, X0);
    m.Csrrw(X0, kCrMie, X0);
    // Verify dynamic Ztso CSR in M-mode before entering HS KVM host
    m.Addi(T0, X0, 1);
    m.Csrrw(X0, kCrMcfgZtso, T0);
    m.Csrrs(T1, kCrMcfgZtso, X0);
    m.Csrrw(X0, kCrMcfgZtso, X0);
    m.Csrrs(T2, kCrMcfgZtso, X0);
    m.Slli(T1, T1, 8);
    m.Or(T1, T1, T2);
    m.Sd(T1, S1, 0x38); // Frame[7] = 0x100 (ztso_on=1, ztso_off=0)
    // MRET into HS-mode (MPP=S=01, MPV=0, MIE=0)
    m.Li32(T0, 0x800u);
    m.Csrrw(X0, kCrMstatus, T0);
    m.Li32(T0, static_cast<uint32_t>(kHsEntry));
    m.Csrrw(X0, kCrMepc, T0);
    m.Mret();
    m.JalSelf();
    m.LoadIntoRam(ram, false);
  }

  // --- M-mode trap guard (0x8000_0500): should never fire ---
  {
    MiniAsm mt(kMTrapVec);
    mt.Csrrs(T0, kCrMcause, X0);
    mt.Sd(T0, S1, 0x40);
    mt.Csrrs(T0, kCrMepc, X0);
    mt.Sd(T0, S1, 0x48);
    mt.Li32(T1, static_cast<uint32_t>(kToHost));
    mt.Addi(T2, X0, 0x7F);
    mt.Sd(T2, T1, 0);
    mt.JalSelf();
    mt.LoadIntoRam(ram, false);
  }

  // --- HS-mode KVM Host Entry (0x8000_0600) ---
  {
    MiniAsm hs(kHsEntry);
    hs.Li32(T0, static_cast<uint32_t>(kHsTrapVec));
    hs.Csrrw(X0, kCrStvec, T0);
    // Configure hstatus: SPV=1 (bit 7), SPVP=1 (bit 8 -> VS privilege for hsv/hlv)
    hs.Li32(T0, 0x180u);
    hs.Csrrw(X0, kCrHstatus, T0);
    // Execute H-extension hypervisor TLB fences (G-stage + VS-stage)
    hs.HfenceGvma(X0, X0);
    hs.HfenceVvma(X0, X0);
    // Exercise live guest-context hsv.d / hlv.d memory access from HS-mode
    hs.Li32(A0, static_cast<uint32_t>(kGuestMem));
    hs.Li64(A1, kGuestMagic, T6);
    hs.HsvD(A1, A0);
    hs.HlvD(A2, A0);
    hs.Sd(A2, S1, 0x00); // Frame[0] = kGuestMagic
    // Inject virtual external interrupt VSEIP (bit 10) delegated to VS-mode
    hs.Li32(T0, (1u << 10));
    hs.Csrrw(X0, kCrHideleg, T0);
    hs.Csrrw(X0, kCrHie, T0);
    hs.Csrrw(X0, kCrHvip, T0);
    hs.Li32(T0, static_cast<uint32_t>(kVsTrapVec));
    hs.Csrrw(X0, kCrVstvec, T0);
    hs.Addi(T0, X0, 2); // vsstatus.SIE = 1
    hs.Csrrw(X0, kCrVsstatus, T0);
    // Enter VS-mode via HS SRET (hstatus.SPV=1, sstatus.SPP=1, sepc=kVsEntry)
    hs.Li32(T0, 0x100u);
    hs.Csrrw(X0, kCrSstatus, T0);
    hs.Li32(T0, static_cast<uint32_t>(kVsEntry));
    hs.Csrrw(X0, kCrSepc, T0);
    hs.Addi(S0, X0, 0);
    hs.Sret();
    hs.JalSelf();
    hs.LoadIntoRam(ram, false);
  }

  // --- VS-mode Guest Trap Handler (0x8000_0A00) ---
  {
    MiniAsm vt(kVsTrapVec);
    // At V=1, scause/sepc/sie substitute to vscause/vsepc/vsie automatically!
    vt.Csrrs(T0, kCrScause, X0);
    vt.Sd(T0, S1, 0x08); // Frame[1] = 0x8000000000000009 (translated VSEIP!)
    vt.Csrrs(T1, kCrSepc, X0);
    vt.Sd(T1, S1, 0x10); // Frame[2] = kVsEntry
    // Disarm VS interrupt enable via alias so VS->VS SRET resumes kVsEntry cleanly
    vt.Csrrw(X0, kCrSie, X0);
    vt.Addi(S0, X0, 1);
    vt.Sret();
    vt.JalSelf();
    vt.LoadIntoRam(ram, false);
  }

  // --- VS-mode Guest Body (0x8000_0C00) ---
  {
    MiniAsm vs(kVsEntry);
    vs.Li64(A1, kVsMagic, T6);
    vs.Sd(A1, S1, 0x18); // Frame[3] = kVsMagic ("VSGUEST1")
    vs.PadCNopTo(kVsEntry + 0x40ull);
    vs.Ecall();          // VM-Exit at exact PC kVsEntry + 0x40 -> HS scause == 10!
    vs.JalSelf();
    vs.LoadIntoRam(ram, false);
  }

  // --- HS-mode KVM VM-Exit Handler (0x8000_0800) ---
  {
    MiniAsm ht(kHsTrapVec);
    ht.Csrrs(T0, kCrScause, X0);
    ht.Sd(T0, S1, 0x20); // Frame[4] = 10 (ECALL from VS-mode)
    ht.Csrrs(T1, kCrHstatus, X0);
    ht.Srli(T1, T1, 7);
    ht.Addi(T2, X0, 1);
    ht.And(T1, T1, T2);
    ht.Sd(T1, S1, 0x28); // Frame[5] = 1 (hstatus.SPV == 1)
    ht.Csrrs(T3, kCrSepc, X0);
    ht.Sd(T3, S1, 0x30); // Frame[6] = kVsEntry + 0x24 (exact VS ecall PC)
    // Clear hvip + flush TLB/Tile-L0 via sfence.vma & hfence.gvma
    ht.Csrrw(X0, kCrHvip, X0);
    ht.SfenceVma(X0, X0);
    ht.HfenceGvma(X0, X0);
    ht.Fence();
    ht.FenceI();
    ht.Li32(T0, static_cast<uint32_t>(kToHost));
    ht.Addi(T1, X0, 1);
    ht.Sd(T1, T0, 0);
    ht.Fence();
    ht.FenceI();
    ht.JalSelf();
    ht.LoadIntoRam(ram, false);
  }
}

inline bool VerifyKvmVirtualizationResults(const FlatRam& ram) {
  bool ok = true;
  ok &= CheckEq64("kvm_hsv_hlv_guest_mem", ram.GetWord64(kFrame + 0x00), 0x4B564D4845585431ull);
  ok &= CheckEq64("kvm_vseip_vscause_tr",  ram.GetWord64(kFrame + 0x08), 0x8000000000000009ull);
  ok &= CheckEq64("kvm_vseip_vsepc",       ram.GetWord64(kFrame + 0x10), kRamBase + 0x0C00ull);
  ok &= CheckEq64("kvm_vs_guest_magic",    ram.GetWord64(kFrame + 0x18), 0x5653475545535431ull);
  ok &= CheckEq64("kvm_hs_vmexit_scause",  ram.GetWord64(kFrame + 0x20), 10ull);
  ok &= CheckEq64("kvm_hs_vmexit_spv",     ram.GetWord64(kFrame + 0x28), 1ull);
  ok &= CheckEq64("kvm_hs_vmexit_sepc",    ram.GetWord64(kFrame + 0x30), kRamBase + 0x0C40ull);
  ok &= CheckEq64("kvm_ztso_toggle",       ram.GetWord64(kFrame + 0x38), 0x100ull);
  return ok;
}

} // namespace w4_tb

#endif // W4_CHIMERA_MPU_TB_COMMON_H_
