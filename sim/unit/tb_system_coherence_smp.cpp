#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_system_top.h"
#include "mosaic_platform.h"
#include "sim_common.h"
#include "verilated.h"

namespace {

// Register indices
enum : uint32_t {
  X0  = 0,
  RA  = 1,
  SP  = 2,
  T0  = 5,
  T1  = 6,
  T2  = 7,
  S0  = 8,
  S1  = 9,
  A0  = 10,
  A1  = 11,
  A2  = 12,
  A3  = 13,
  A4  = 14,
  A5  = 15,
  S2  = 18,
  S3  = 19,
  S4  = 20,
  S5  = 21,
  T3  = 28,
  T4  = 29,
  T5  = 30,
  T6  = 31
};

// CSR addresses
enum : uint32_t {
  CSR_SSTATUS    = 0x100,
  CSR_STVEC      = 0x105,
  CSR_SATP       = 0x180,
  CSR_MSTATUS    = 0x300,
  CSR_MIE        = 0x304,
  CSR_MTVEC      = 0x305,
  CSR_MEPC       = 0x341,
  CSR_MCAUSE     = 0x342,
  CSR_MTVAL      = 0x343,
  CSR_PMPCFG0    = 0x3A0,
  CSR_PMPADDR0   = 0x3B0,
  CSR_MHARTID    = 0xF14
};

// Platform MMIO addresses
constexpr uint64_t ADDR_ROM_BASE      = MOSAIC_BOOT_ROM_BASE;
constexpr uint64_t ADDR_UART_TX       = MOSAIC_UART_BASE + 0x04ULL;
constexpr uint64_t ADDR_UART_SCRATCH  = MOSAIC_UART_BASE + 0x0CULL;
constexpr uint64_t ADDR_TEST_HARNESS  = MOSAIC_TEST_HARNESS_BASE;
constexpr uint64_t ADDR_CLINT_MTIME   = MOSAIC_CLINT_BASE + 0x00ULL;
constexpr uint64_t ADDR_CLINT_END     = MOSAIC_CLINT_BASE + 0x10ULL;
constexpr uint64_t ADDR_RAM_BASE      = MOSAIC_RAM_BASE;
#ifdef MOSAIC_CLINT_MSIP_BASE
constexpr uint64_t ADDR_MSIP          = MOSAIC_CLINT_MSIP_BASE;
constexpr bool     kHasExtendedIsa    = true;
#else
constexpr uint64_t ADDR_MSIP          = 0x000C0000ULL;
constexpr bool     kHasExtendedIsa    = false;
#endif

// Fixed 64-byte aligned shared memory layout in RAM (0x8001_0000 .. 0x8004_3000)
enum : uint64_t {
  MEM_COH_BUF0       = 0x80010000ULL,
  MEM_H1_WARM_READY  = 0x80010040ULL,
  MEM_H0_COH_PUB     = 0x80010080ULL,
  MEM_H1_COH_CSUM    = 0x800100C0ULL,

  MEM_MP_BUF0        = 0x80010100ULL,
  MEM_MP_FLAG        = 0x80010140ULL,
  MEM_MP_CSUM        = 0x80010180ULL,

  MEM_SB_X           = 0x80010200ULL,
  MEM_SB_Y           = 0x80010240ULL,
  MEM_SB_GO_H0       = 0x80010280ULL,
  MEM_SB_GO_H1       = 0x800102C0ULL,
  MEM_SB_OBS_BASE    = 0x800102E0ULL,  // +0x00 rx, +0x08 ry, +0x10 fail

  MEM_BOOTROM_SIG    = 0x80010300ULL,
  MEM_FENCEI_SLOT    = 0x80010340ULL,  // +0x00 h0, +0x08 h1

  MEM_AMO_BARRIER_H0 = 0x80010380ULL,
  MEM_AMO_BARRIER_H1 = 0x800103C0ULL,
  MEM_AMO_SUM        = 0x800103E0ULL,
  MEM_AMO_DONE_H0    = 0x800103E8ULL,
  MEM_AMO_DONE_H1    = 0x800103F0ULL,

  MEM_LRSC_WORD      = 0x80010400ULL,
  MEM_LRSC_ARMED     = 0x80010440ULL,
  MEM_LRSC_CLOBBERED = 0x80010480ULL,
  MEM_LRSC_RESULTS   = 0x800104C0ULL,  // +0x00 sc1, +0x08 sc2, +0x10 final

  MEM_IPI_READY      = 0x80010500ULL,
  MEM_IPI_SEEN       = 0x80010540ULL,
  MEM_IPI_MCAUSE     = 0x80010548ULL,

  MEM_SV_ECALL_OK_H0 = 0x80010580ULL,
  MEM_SV_ECALL_OK_H1 = 0x80010588ULL,
  MEM_SV_DONE_H0     = 0x80010590ULL,
  MEM_SV_DONE_H1     = 0x80010598ULL,

  MEM_RVC_CHECK      = 0x800105C0ULL,
  MEM_MTIME_DELTA    = 0x800105C8ULL,
  MEM_UART_SCR_ECHO  = 0x800105D0ULL,
  MEM_H1_ALL_DONE    = 0x80010600ULL,
  MEM_FINAL_DIGEST   = 0x80010640ULL,
  MEM_ERROR_CODE     = 0x80010680ULL,

  PA_SV_SHARED       = 0x80020000ULL,
  VA_SV_SHARED       = 0x0000000040000000ULL,
  PA_PT_ROOT         = 0x80040000ULL,
  PA_PT_L1           = 0x80041000ULL,
  PA_PT_L0           = 0x80042000ULL
};

constexpr uint64_t SENTINEL_STALE     = 0x5A5A5A5A5A5A5A5AULL;
constexpr uint64_t PAYLOAD_W[4] = {
    0x1122334455667788ULL,
    0xCAFEBABEDEADBEEFULL,
    0x0F0E0D0C0B0A0908ULL,
    0x13572468ACE0BDF1ULL
};
constexpr uint64_t EXPECTED_COH_CSUM =
    PAYLOAD_W[0] ^ (PAYLOAD_W[1] + 0x1111ULL) ^ (PAYLOAD_W[2] ^ 0x2222ULL) ^ PAYLOAD_W[3];
constexpr uint64_t EXPECTED_SV_VAL0 = 0x5F39CAFEBABE0001ULL;
constexpr uint64_t EXPECTED_SV_VAL1 = EXPECTED_SV_VAL0 ^ 0x000000000000FFFFULL;

// Minimal RV64IMAC + Zicsr + Zifencei assembler with forward/backward label patching
class RiscvAsm {
 public:
  explicit RiscvAsm(uint64_t base_pc) : base_pc_(base_pc) {}

  uint64_t Pc() const { return base_pc_ + bytes_.size(); }
  const std::vector<uint8_t>& Bytes() const { return bytes_; }

  void Label(const std::string& name) {
    if (labels_.count(name)) {
      throw std::runtime_error("Duplicate label: " + name);
    }
    labels_[name] = Pc();
  }

  void Emit32(uint32_t insn) {
    for (int i = 0; i < 4; ++i) {
      bytes_.push_back(static_cast<uint8_t>((insn >> (8 * i)) & 0xFFU));
    }
  }

  void Emit16(uint16_t insn) {
    bytes_.push_back(static_cast<uint8_t>(insn & 0xFFU));
    bytes_.push_back(static_cast<uint8_t>((insn >> 8) & 0xFFU));
  }

  void Nop() { Addi(X0, X0, 0); }

  void Lui(uint32_t rd, uint32_t imm20) {
    Emit32(((imm20 & 0xFFFFFU) << 12) | ((rd & 0x1FU) << 7) | 0x37U);
  }
  void Auipc(uint32_t rd, uint32_t imm20) {
    Emit32(((imm20 & 0xFFFFFU) << 12) | ((rd & 0x1FU) << 7) | 0x17U);
  }

  void Addi(uint32_t rd, uint32_t rs1, int32_t imm12) {
    EmitI(0x13U, 0U, rd, rs1, imm12);
  }
  void Ori(uint32_t rd, uint32_t rs1, int32_t imm12) {
    EmitI(0x13U, 6U, rd, rs1, imm12);
  }
  void Andi(uint32_t rd, uint32_t rs1, int32_t imm12) {
    EmitI(0x13U, 7U, rd, rs1, imm12);
  }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
    Emit32(((shamt & 0x3FU) << 20) | ((rs1 & 0x1FU) << 15) | (1U << 12) | ((rd & 0x1FU) << 7) | 0x13U);
  }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
    Emit32(((shamt & 0x3FU) << 20) | ((rs1 & 0x1FU) << 15) | (5U << 12) | ((rd & 0x1FU) << 7) | 0x13U);
  }

  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2) { EmitR(0x33U, 0U, 0x00U, rd, rs1, rs2); }
  void Sub(uint32_t rd, uint32_t rs1, uint32_t rs2) { EmitR(0x33U, 0U, 0x20U, rd, rs1, rs2); }
  void Xor(uint32_t rd, uint32_t rs1, uint32_t rs2) { EmitR(0x33U, 4U, 0x00U, rd, rs1, rs2); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)  { EmitR(0x33U, 6U, 0x00U, rd, rs1, rs2); }
  void And(uint32_t rd, uint32_t rs1, uint32_t rs2) { EmitR(0x33U, 7U, 0x00U, rd, rs1, rs2); }
  void Sltu(uint32_t rd, uint32_t rs1, uint32_t rs2){ EmitR(0x33U, 3U, 0x00U, rd, rs1, rs2); }

  void Ld(uint32_t rd, uint32_t rs1, int32_t imm12)  { EmitI(0x03U, 3U, rd, rs1, imm12); }
  void Lw(uint32_t rd, uint32_t rs1, int32_t imm12)  { EmitI(0x03U, 2U, rd, rs1, imm12); }
  void Lwu(uint32_t rd, uint32_t rs1, int32_t imm12) { EmitI(0x03U, 6U, rd, rs1, imm12); }
  void Lbu(uint32_t rd, uint32_t rs1, int32_t imm12) { EmitI(0x03U, 4U, rd, rs1, imm12); }

  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm12) { EmitS(0x23U, 3U, rs1, rs2, imm12); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm12) { EmitS(0x23U, 2U, rs1, rs2, imm12); }
  void Sb(uint32_t rs2, uint32_t rs1, int32_t imm12) { EmitS(0x23U, 0U, rs1, rs2, imm12); }

  void Jalr(uint32_t rd, uint32_t rs1, int32_t imm12) { EmitI(0x67U, 0U, rd, rs1, imm12); }

  void Jal(uint32_t rd, const std::string& lbl) {
    fixups_.push_back({Fixup::JAL, bytes_.size(), rd, 0U, lbl});
    Emit32(0x6FU | ((rd & 0x1FU) << 7));
  }
  void J(const std::string& lbl) { Jal(X0, lbl); }
  void Call(const std::string& lbl) { Jal(RA, lbl); }
  void Ret() { Jalr(X0, RA, 0); }

  void Beq(uint32_t rs1, uint32_t rs2, const std::string& lbl) { EmitBranch(0U, rs1, rs2, lbl); }
  void Bne(uint32_t rs1, uint32_t rs2, const std::string& lbl) { EmitBranch(1U, rs1, rs2, lbl); }
  void Blt(uint32_t rs1, uint32_t rs2, const std::string& lbl) { EmitBranch(4U, rs1, rs2, lbl); }
  void Bge(uint32_t rs1, uint32_t rs2, const std::string& lbl) { EmitBranch(5U, rs1, rs2, lbl); }
  void Bltu(uint32_t rs1, uint32_t rs2, const std::string& lbl){ EmitBranch(6U, rs1, rs2, lbl); }

  void Fence(uint32_t pred = 0xFU, uint32_t succ = 0xFU) {
    Emit32(((pred & 0xFU) << 24) | ((succ & 0xFU) << 20) | 0x0FU);
  }
  void FenceI() { Emit32(0x0000100FU); }
  void Wfi()    { Emit32(0x10500073U); }
  void Ecall()  { Emit32(0x00000073U); }
  void Mret()   { Emit32(0x30200073U); }
  void Sret()   { Emit32(0x10200073U); }
  void SfenceVma(uint32_t rs1 = X0, uint32_t rs2 = X0) {
    Emit32((0x09U << 25) | ((rs2 & 0x1FU) << 20) | ((rs1 & 0x1FU) << 15) | 0x73U);
  }

  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit32(((csr & 0xFFFU) << 20) | ((rs1 & 0x1FU) << 15) | (1U << 12) | ((rd & 0x1FU) << 7) | 0x73U);
  }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit32(((csr & 0xFFFU) << 20) | ((rs1 & 0x1FU) << 15) | (2U << 12) | ((rd & 0x1FU) << 7) | 0x73U);
  }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs1) {
    Emit32(((csr & 0xFFFU) << 20) | ((rs1 & 0x1FU) << 15) | (3U << 12) | ((rd & 0x1FU) << 7) | 0x73U);
  }
  void Csrr(uint32_t rd, uint32_t csr) { Csrrs(rd, csr, X0); }

  void AmoaddD(uint32_t rd, uint32_t rs2, uint32_t rs1, bool aq = true, bool rl = true) {
    uint32_t f7 = (0x00U << 2) | (aq ? 2U : 0U) | (rl ? 1U : 0U);
    EmitR(0x2FU, 3U, f7, rd, rs1, rs2);
  }
  void LrD(uint32_t rd, uint32_t rs1, bool aq = false, bool rl = false) {
    uint32_t f7 = (0x02U << 2) | (aq ? 2U : 0U) | (rl ? 1U : 0U);
    EmitR(0x2FU, 3U, f7, rd, rs1, X0);
  }
  void ScD(uint32_t rd, uint32_t rs2, uint32_t rs1, bool aq = false, bool rl = false) {
    uint32_t f7 = (0x03U << 2) | (aq ? 2U : 0U) | (rl ? 1U : 0U);
    EmitR(0x2FU, 3U, f7, rd, rs1, rs2);
  }

  // Compressed instructions (used only when MOSAIC_IALIGN == 16)
  void CAddi(uint32_t rd, int32_t nzimm6) {
    uint32_t imm = static_cast<uint32_t>(nzimm6) & 0x3FU;
    uint16_t insn = static_cast<uint16_t>(
        (((imm >> 5) & 1U) << 12) | ((rd & 0x1FU) << 7) | ((imm & 0x1FU) << 2) | 0x01U);
    Emit16(insn);
  }

  void Li64(uint32_t rd, uint64_t val) {
    int64_t sval = static_cast<int64_t>(val);
    if (sval >= -2048 && sval <= 2047) {
      Addi(rd, X0, static_cast<int32_t>(sval));
      return;
    }
    if (sval == static_cast<int64_t>(static_cast<int32_t>(val))) {
      int32_t lo = static_cast<int32_t>(val & 0xFFFULL);
      if (lo >= 2048) {
        lo -= 4096;
      }
      int32_t hi = static_cast<int32_t>((val - static_cast<uint64_t>(static_cast<int64_t>(lo))) >> 12);
      Lui(rd, static_cast<uint32_t>(hi));
      if (lo != 0) {
        Addi(rd, rd, lo);
      }
      return;
    }
    // Unsigned 11-bit decomposition: bit 11 is never set so Ori never sign-extends.
    uint32_t chunks[6];
    chunks[0] = static_cast<uint32_t>((val >> 55) & 0x1FFU);
    chunks[1] = static_cast<uint32_t>((val >> 44) & 0x7FFU);
    chunks[2] = static_cast<uint32_t>((val >> 33) & 0x7FFU);
    chunks[3] = static_cast<uint32_t>((val >> 22) & 0x7FFU);
    chunks[4] = static_cast<uint32_t>((val >> 11) & 0x7FFU);
    chunks[5] = static_cast<uint32_t>(val & 0x7FFU);
    int first = 0;
    while (first < 5 && chunks[first] == 0U) {
      ++first;
    }
    Addi(rd, X0, static_cast<int32_t>(chunks[first]));
    for (int c = first + 1; c < 6; ++c) {
      Slli(rd, rd, 11U);
      if (chunks[c] != 0U) {
        Ori(rd, rd, static_cast<int32_t>(chunks[c]));
      }
    }
  }

  void La(uint32_t rd, const std::string& lbl) {
    // Fixed 2-instruction sequence (AUIPC + ADDI) patched during Finalize()
    fixups_.push_back({Fixup::LA_AUIPC, bytes_.size(), rd, 0U, lbl});
    Auipc(rd, 0U);
    Addi(rd, rd, 0);
  }

  void Finalize() {
    for (const auto& f : fixups_) {
      auto it = labels_.find(f.label);
      if (it == labels_.end()) {
        throw std::runtime_error("Undefined label: " + f.label);
      }
      int64_t off = static_cast<int64_t>(it->second) - static_cast<int64_t>(base_pc_ + f.offset);
      if (f.kind == Fixup::JAL) {
        if ((off & 1LL) != 0 || off < -(1LL << 20) || off >= (1LL << 20)) {
          throw std::runtime_error("JAL out of range for " + f.label);
        }
        uint32_t u = static_cast<uint32_t>(off);
        uint32_t insn = (((u >> 20) & 1U) << 31) | (((u >> 1) & 0x3FFU) << 21) |
                        (((u >> 11) & 1U) << 20) | (((u >> 12) & 0xFFU) << 12) |
                        ((f.r1 & 0x1FU) << 7) | 0x6FU;
        Patch32(f.offset, insn);
      } else if (f.kind == Fixup::BRANCH) {
        if ((off & 1LL) != 0 || off < -4096 || off >= 4096) {
          throw std::runtime_error("Branch out of range for " + f.label);
        }
        uint32_t u = static_cast<uint32_t>(off);
        uint32_t insn = (((u >> 12) & 1U) << 31) | (((u >> 5) & 0x3FU) << 25) |
                        ((f.r2 & 0x1FU) << 20) | ((f.r1 & 0x1FU) << 15) |
                        ((f.funct3 & 7U) << 12) | (((u >> 1) & 0xFU) << 8) |
                        (((u >> 11) & 1U) << 7) | 0x63U;
        Patch32(f.offset, insn);
      } else if (f.kind == Fixup::LA_AUIPC) {
        int32_t lo = static_cast<int32_t>(off & 0xFFFLL);
        if (lo >= 2048) {
          lo -= 4096;
        }
        int32_t hi = static_cast<int32_t>((off - lo) >> 12);
        uint32_t insn0 = ((static_cast<uint32_t>(hi) & 0xFFFFFU) << 12) |
                         ((f.r1 & 0x1FU) << 7) | 0x17U;
        uint32_t insn1 = ((static_cast<uint32_t>(lo) & 0xFFFU) << 20) |
                         ((f.r1 & 0x1FU) << 15) | ((f.r1 & 0x1FU) << 7) | 0x13U;
        Patch32(f.offset, insn0);
        Patch32(f.offset + 4U, insn1);
      }
    }
  }

  uint64_t AddrOf(const std::string& lbl) const {
    auto it = labels_.find(lbl);
    if (it == labels_.end()) {
      throw std::runtime_error("Unknown label: " + lbl);
    }
    return it->second;
  }

 private:
  struct Fixup {
    enum Kind { JAL, BRANCH, LA_AUIPC } kind;
    size_t offset;
    uint32_t r1;
    uint32_t r2;
    std::string label;
    uint32_t funct3 = 0U;
  };

  uint64_t base_pc_;
  std::vector<uint8_t> bytes_;
  std::map<std::string, uint64_t> labels_;
  std::vector<Fixup> fixups_;

  void EmitR(uint32_t op, uint32_t f3, uint32_t f7, uint32_t rd, uint32_t rs1, uint32_t rs2) {
    Emit32(((f7 & 0x7FU) << 25) | ((rs2 & 0x1FU) << 20) | ((rs1 & 0x1FU) << 15) |
           ((f3 & 7U) << 12) | ((rd & 0x1FU) << 7) | (op & 0x7FU));
  }
  void EmitI(uint32_t op, uint32_t f3, uint32_t rd, uint32_t rs1, int32_t imm12) {
    Emit32(((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | ((rs1 & 0x1FU) << 15) |
           ((f3 & 7U) << 12) | ((rd & 0x1FU) << 7) | (op & 0x7FU));
  }
  void EmitS(uint32_t op, uint32_t f3, uint32_t rs1, uint32_t rs2, int32_t imm12) {
    uint32_t u = static_cast<uint32_t>(imm12) & 0xFFFU;
    Emit32((((u >> 5) & 0x7FU) << 25) | ((rs2 & 0x1FU) << 20) | ((rs1 & 0x1FU) << 15) |
           ((f3 & 7U) << 12) | ((u & 0x1FU) << 7) | (op & 0x7FU));
  }
  void EmitBranch(uint32_t f3, uint32_t rs1, uint32_t rs2, const std::string& lbl) {
    Fixup fx{Fixup::BRANCH, bytes_.size(), rs1, rs2, lbl, f3};
    fixups_.push_back(fx);
    Emit32(0x63U | ((f3 & 7U) << 12));
  }
  void Patch32(size_t offset, uint32_t word) {
    for (int i = 0; i < 4; ++i) {
      bytes_[offset + i] = static_cast<uint8_t>((word >> (8 * i)) & 0xFFU);
    }
  }
};

struct RunMetrics {
  uint64_t cycles = 0;
  uint32_t exit_code = 0;
  std::string uart_text;
  uint64_t digest = 0;
  uint32_t h0_commits = 0;
  uint32_t h1_commits = 0;
  uint32_t coh_reqs = 0;
  uint32_t coh_snoop_invs = 0;
  uint32_t coh_llb_invs = 0;
  uint32_t ic0_hits = 0;
  uint32_t ic0_misses = 0;
  uint32_t ic0_bypasses = 0;
  uint32_t ic0_fenceis = 0;
  uint32_t ic1_hits = 0;
  uint32_t ic1_misses = 0;
  uint32_t ic1_fenceis = 0;
  uint32_t h1_l0_hits = 0;
  uint32_t h1_l0_invs = 0;
  uint32_t h1_mpp_iss = 0;
  uint32_t h1_mpp_drop = 0;
  uint32_t h1_tok_hit = 0;
  uint32_t h1_ext_invals = 0;
  uint32_t h1_sc_ok = 0;
  uint32_t h1_sc_fail = 0;
  uint32_t h1_irq_traps = 0;
  uint64_t err_cause = 0;
  uint64_t err_epc = 0;
  uint64_t err_tval = 0;
  uint64_t err_hart = 0;
};

class SystemHarness {
 public:
  explicit SystemHarness(bool unconv_all)
      : dut_(std::make_unique<Vmosaic_system_top>()) {
    dut_->clk_i = 0;
    dut_->rst_i = 1;
    dut_->eval();
    dut_->hart_en_i = 0;
    dut_->icache_en_i = 1;
    dut_->icache_flush_i = 0;
    dut_->dcache_en_i = 0;
    dut_->loc_llb_en_i = 1;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 2;
    dut_->loc_snoop_all_i = 0;
    dut_->unconv_lt_en_i = unconv_all ? 1 : 0;
    dut_->unconv_mpp_en_i = unconv_all ? 1 : 0;
    dut_->unconv_shadow_en_i = unconv_all ? 1 : 0;
    dut_->unconv_vrep_en_i = unconv_all ? 1 : 0;
    dut_->unconv_bctrl_en_i = unconv_all ? 1 : 0;
    dut_->unconv_spec_off_i = 0;
    dut_->stall_soc_i = 0;
    dut_->rom_load_en_i = 0;
    dut_->rom_load_index_i = 0;
    dut_->rom_load_data_i = 0;
    dut_->uart_rx_push_i = 0;
    dut_->uart_rx_data_i = 0;
    dut_->host_req_valid_i = 0;
    dut_->host_req_we_i = 0;
    dut_->host_req_addr_i = 0;
    dut_->host_req_size_i = 3;
    dut_->host_req_wstrb_i = 0xFF;
    dut_->host_req_wdata_i = 0;
    dut_->host_rsp_ready_i = 1;
    dut_->accel_max_credits_i = 8;
    dut_->accel_cmd_valid_i = 0;
    dut_->accel_cmd_hart_i = 0;
    dut_->accel_cmd_epoch_i = 0;
    dut_->accel_cmd_opcode_i = 0;
    dut_->accel_cmd_ext_amo_i = 0;
    dut_->accel_cmd_addr_i = 0;
    dut_->accel_cmd_arg_i = 0;
    dut_->accel_ext_cmd_ready_i = 1;
    dut_->accel_done_valid_i = 0;
    dut_->accel_done_epoch_i = 0;
    dut_->accel_done_ticket_i = 0;
    dut_->accel_reshape_req_i = 0;
    dut_->accel_reshape_new_hart_i = 0;
    dut_->accel_reshape_target_mask_i = 0;
    dut_->accel_reshape_export_ack_i = 0;
    dut_->accel_reshape_scrub_ack_i = 0;
    dut_->accel_reshape_import_ack_i = 0;
    dut_->accel_dma_wr_valid_i = 0;
    dut_->accel_dma_wr_addr_i = 0;
    dut_->accel_dma_wr_data_i = 0;
    dut_->accel_dma_wr_wstrb_i = 0;

    for (int i = 0; i < 8; ++i) {
      Step();
    }
    dut_->rst_i = 0;
    Step();
  }

  void Step() {
    dut_->clk_i = 1;
    dut_->eval();
    if (!dut_->rst_i) {
      if (!dut_->o_soc_conservation_ok_o) {
        std::fprintf(stderr,
                     "Conservation break @cyc=%llu: acc=%u norm=%u err=%u out=%u\n",
                     static_cast<unsigned long long>(cycles_),
                     dut_->o_soc_accepted_ctr_o,
                     dut_->o_soc_completed_normal_ctr_o,
                     dut_->o_soc_completed_error_ctr_o,
                     dut_->o_soc_outstanding_ctr_o);
        throw std::runtime_error("SoC conservation invariant violated!");
      }
      if (dut_->o_soc_id_mismatch_o) {
        throw std::runtime_error("SoC transaction ID mismatch detected!");
      }
      if (dut_->o_uart_tx_valid_o) {
        uart_log_.push_back(static_cast<char>(dut_->o_uart_tx_data_o));
      }
    }
    dut_->clk_i = 0;
    dut_->eval();
    ++cycles_;
  }

  void LoadRom(const std::vector<uint8_t>& bytes) {
    size_t words = (bytes.size() + 7U) / 8U;
    for (size_t i = 0; i < words; ++i) {
      uint64_t w = 0;
      for (size_t b = 0; b < 8U; ++b) {
        size_t idx = i * 8U + b;
        if (idx < bytes.size()) {
          w |= static_cast<uint64_t>(bytes[idx]) << (8U * b);
        }
      }
      dut_->rom_load_en_i = 1;
      dut_->rom_load_index_i = static_cast<uint16_t>(i);
      dut_->rom_load_data_i = w;
      Step();
    }
    dut_->rom_load_en_i = 0;
    dut_->rom_load_index_i = 0;
    dut_->rom_load_data_i = 0;
  }

  void HostWrite(uint64_t addr, uint64_t data, uint8_t size, uint8_t wstrb) {
    dut_->host_req_valid_i = 1;
    dut_->host_req_we_i = 1;
    dut_->host_req_addr_i = addr;
    dut_->host_req_size_i = size;
    dut_->host_req_wstrb_i = wstrb;
    dut_->host_req_wdata_i = data;
    for (int t = 0; t < 200; ++t) {
      dut_->eval();
      if (dut_->host_req_ready_o) {
        Step();
        dut_->host_req_valid_i = 0;
        break;
      }
      Step();
    }
    for (int t = 0; t < 200; ++t) {
      if (dut_->host_rsp_valid_o) {
        if (dut_->host_rsp_fault_o) {
          throw std::runtime_error("HostWrite fault!");
        }
        Step();
        return;
      }
      Step();
    }
    throw std::runtime_error("HostWrite timeout!");
  }

  void HostWrite64(uint64_t addr, uint64_t data) { HostWrite(addr, data, 3U, 0xFFU); }
  void HostWrite32(uint64_t addr, uint32_t data) {
    HostWrite(addr, static_cast<uint64_t>(data), 2U, 0x0FU);
  }

  uint64_t HostRead64(uint64_t addr) {
    dut_->host_req_valid_i = 1;
    dut_->host_req_we_i = 0;
    dut_->host_req_addr_i = addr;
    dut_->host_req_size_i = 3;
    dut_->host_req_wstrb_i = 0;
    dut_->host_req_wdata_i = 0;
    for (int t = 0; t < 200; ++t) {
      dut_->eval();
      if (dut_->host_req_ready_o) {
        Step();
        dut_->host_req_valid_i = 0;
        break;
      }
      Step();
    }
    for (int t = 0; t < 200; ++t) {
      if (dut_->host_rsp_valid_o) {
        if (dut_->host_rsp_fault_o) {
          throw std::runtime_error("HostRead64 fault!");
        }
        uint64_t val = dut_->host_rsp_rdata_o;
        Step();
        return val;
      }
      Step();
    }
    throw std::runtime_error("HostRead64 timeout!");
  }

  void LoadRamBytes(uint64_t base_addr, const std::vector<uint8_t>& bytes) {
    size_t words = (bytes.size() + 7U) / 8U;
    for (size_t i = 0; i < words; ++i) {
      uint64_t w = 0;
      for (size_t b = 0; b < 8U; ++b) {
        size_t idx = i * 8U + b;
        if (idx < bytes.size()) {
          w |= static_cast<uint64_t>(bytes[idx]) << (8U * b);
        }
      }
      HostWrite64(base_addr + i * 8ULL, w);
    }
  }

  void RunBothHarts(uint64_t max_cycles) {
    dut_->hart_en_i = 3;
    bool ipi_sent = false;
    bool ipi_cleared = false;
    for (uint64_t c = 0; c < max_cycles; ++c) {
      Step();
      if (dut_->o_soc_exit_valid_o) {
        for (int k = 0; k < 8; ++k) {
          Step();
        }
        return;
      }
      if (kHasExtendedIsa && !ipi_cleared && ((c & 127ULL) == 127ULL)) {
        if (!ipi_sent) {
          if (HostRead64(MEM_IPI_READY) != 0ULL) {
            HostWrite32(ADDR_MSIP, 1U);
            ipi_sent = true;
          }
        } else {
          if (HostRead64(MEM_IPI_SEEN) != 0ULL) {
            HostWrite32(ADDR_MSIP, 0U);
            ipi_cleared = true;
          }
        }
      }
    }
    uint64_t err = HostRead64(MEM_ERROR_CODE);
    std::fprintf(stderr,
                 "TIMEOUT after %llu cycles: h0_pc=0x%llx h1_pc=0x%llx h0_c=%u h1_c=%u "
                 "h1_irq=%u h1_trap_c=0x%llx h1_trap_e=0x%llx "
                 "amo_b=(%llu,%llu) amo_d=(%llu,%llu) lr_arm=%llu ipi=(%llu,%llu) irq_s=%u "
                 "sv_d=(%llu,%llu) err=%llu h1_done=%llu\n",
                 static_cast<unsigned long long>(max_cycles),
                 static_cast<unsigned long long>(dut_->o_h0_fetch_pc_o),
                 static_cast<unsigned long long>(dut_->o_h1_fetch_pc_o),
                 dut_->o_h0_commit_ctr_o, dut_->o_h1_commit_ctr_o,
                 dut_->o_h1_trap_irq_ctr_o,
                 static_cast<unsigned long long>(dut_->o_h1_trap_cause_o),
                 static_cast<unsigned long long>(dut_->o_h1_trap_epc_o),
                 static_cast<unsigned long long>(HostRead64(MEM_AMO_BARRIER_H0)),
                 static_cast<unsigned long long>(HostRead64(MEM_AMO_BARRIER_H1)),
                 static_cast<unsigned long long>(HostRead64(MEM_AMO_DONE_H0)),
                 static_cast<unsigned long long>(HostRead64(MEM_AMO_DONE_H1)),
                 static_cast<unsigned long long>(HostRead64(MEM_LRSC_ARMED)),
                 static_cast<unsigned long long>(HostRead64(MEM_IPI_READY)),
                 static_cast<unsigned long long>(HostRead64(MEM_IPI_SEEN)),
                 dut_->o_soc_irq_soft_o,
                 static_cast<unsigned long long>(HostRead64(MEM_SV_DONE_H0)),
                 static_cast<unsigned long long>(HostRead64(MEM_SV_DONE_H1)),
                 static_cast<unsigned long long>(err),
                 static_cast<unsigned long long>(HostRead64(MEM_H1_ALL_DONE)));
    throw std::runtime_error("SMP simulation timed out before CLINT test_end");
  }

  RunMetrics CollectMetrics() {
    RunMetrics m{};
    m.cycles = cycles_;
    m.exit_code = dut_->o_soc_exit_code_o;
    m.uart_text = uart_log_;
    m.digest = HostRead64(MEM_FINAL_DIGEST);
    m.h0_commits = dut_->o_h0_commit_ctr_o;
    m.h1_commits = dut_->o_h1_commit_ctr_o;
    m.coh_reqs = dut_->o_coh_req_ctr_o;
    m.coh_snoop_invs = dut_->o_coh_snoop_inv_ctr_o;
    m.coh_llb_invs = dut_->o_coh_llb_inv_ctr_o;
    m.ic0_hits = dut_->o_icache0_hit_ctr_o;
    m.ic0_misses = dut_->o_icache0_miss_ctr_o;
    m.ic0_bypasses = dut_->o_icache0_bypass_ctr_o;
    m.ic0_fenceis = dut_->o_icache0_fencei_ctr_o;
    m.ic1_hits = dut_->o_icache1_hit_ctr_o;
    m.ic1_misses = dut_->o_icache1_miss_ctr_o;
    m.ic1_fenceis = dut_->o_icache1_fencei_ctr_o;
    m.h1_l0_hits = dut_->o_h1_unconv_l0_hit_cnt_o;
    m.h1_l0_invs = dut_->o_h1_unconv_l0_inv_cnt_o;
    m.h1_mpp_iss = dut_->o_h1_unconv_mpp_issued_cnt_o;
    m.h1_mpp_drop = dut_->o_h1_unconv_mpp_drop_cnt_o;
    m.h1_tok_hit = dut_->o_h1_unconv_tok_val_hit_cnt_o;
    m.h1_ext_invals = dut_->o_h1_res_ext_inval_ctr_o;
    m.h1_sc_ok = dut_->o_h1_sc_ok_ctr_o;
    m.h1_sc_fail = dut_->o_h1_sc_fail_ctr_o;
    m.h1_irq_traps = dut_->o_h1_trap_irq_ctr_o;
    m.err_cause = HostRead64(MEM_ERROR_CODE);
    m.err_epc = HostRead64(MEM_ERROR_CODE + 8ULL);
    m.err_tval = HostRead64(MEM_ERROR_CODE + 16ULL);
    m.err_hart = HostRead64(MEM_ERROR_CODE + 24ULL);
    return m;
  }

  Vmosaic_system_top* Dut() { return dut_.get(); }

 private:
  std::unique_ptr<Vmosaic_system_top> dut_;
  uint64_t cycles_ = 0;
  std::string uart_log_;
};

std::vector<uint8_t> BuildBootRomProgram() {
  RiscvAsm a(ADDR_ROM_BASE);
  // Read TEST_HARNESS identity register ("TEST" == 0x54455354), write to MEM_BOOTROM_SIG, return
  a.Li64(T0, ADDR_TEST_HARNESS);
  a.Lwu(T1, T0, 0);
  a.Li64(T2, MEM_BOOTROM_SIG);
  a.Sd(T1, T2, 0);
  a.Fence(0xFU, 0xFU);
  a.Ret();
  a.Finalize();
  return a.Bytes();
}

std::vector<uint8_t> BuildSmpRamProgram() {
  RiscvAsm a(ADDR_RAM_BASE);

  // Entry at 0x8000_0000: install shared M-mode trap handler, dispatch on mhartid
  a.La(T0, "m_trap_handler");
  a.Csrrw(X0, CSR_MTVEC, T0);
  a.Csrr(A0, CSR_MHARTID);
  a.Bne(A0, X0, "hart1_main");
  a.J("hart0_main");

  // Shared M-mode trap handler (handles MSIP IRQ and S-mode ECALL return)
  a.Label("m_trap_handler");
  a.Csrr(T0, CSR_MCAUSE);
  a.Li64(T1, 0x8000000000000003ULL);
  a.Beq(T0, T1, "m_trap_msip");
  a.Li64(T1, 9ULL);
  a.Beq(T0, T1, "m_trap_secall");
  // Unexpected trap: record mcause/mepc/mtval/hart in MEM_ERROR_CODE and terminate with code 99
  a.Li64(T1, MEM_ERROR_CODE);
  a.Sd(T0, T1, 0);
  a.Csrr(T0, CSR_MEPC);
  a.Sd(T0, T1, 8);
  a.Csrr(T0, CSR_MTVAL);
  a.Sd(T0, T1, 16);
  a.Csrr(T0, CSR_MHARTID);
  a.Sd(T0, T1, 24);
  a.Li64(T1, ADDR_CLINT_END);
  a.Addi(T2, X0, 99);
  a.Sw(T2, T1, 0);
  a.Label("m_trap_halt");
  a.J("m_trap_halt");

  a.Label("m_trap_msip");
  a.Addi(T1, X0, 8);
  a.Csrrc(X0, CSR_MIE, T1);     // Disable MSIE before return
  a.Li64(T1, MEM_IPI_MCAUSE);
  a.Sd(T0, T1, 0);
  a.Li64(T1, MEM_IPI_SEEN);
  a.Addi(T2, X0, 1);
  a.Sd(T2, T1, 0);
  a.Mret();

  a.Label("m_trap_secall");
  a.Csrr(T1, CSR_MHARTID);
  a.Bne(T1, X0, "m_secall_h1");
  a.Li64(T2, MEM_SV_ECALL_OK_H0);
  a.J("m_secall_rec");
  a.Label("m_secall_h1");
  a.Li64(T2, MEM_SV_ECALL_OK_H1);
  a.Label("m_secall_rec");
  a.Addi(T1, X0, 1);
  a.Sd(T1, T2, 0);
  a.Csrrw(X0, CSR_SATP, X0);
  a.SfenceVma(X0, X0);
  a.Csrr(T1, CSR_MEPC);
  a.Addi(T1, T1, 4);
  a.Csrrw(X0, CSR_MEPC, T1);
  a.Li64(T1, 0x1800ULL);        // mstatus.MPP = 3 (Machine)
  a.Csrrs(X0, CSR_MSTATUS, T1);
  a.Mret();

  // Dynamic self-modifying target called after FENCE.I (patched by Hart 0)
  a.Label("dynamic_target_h0");
  a.Addi(S1, X0, 0x11);
  a.Ret();

  // Read/cache loop target for Hart 1 (tests icache hits + FENCE.I patch)
  a.Label("dynamic_target_h1");
  a.Addi(S1, X0, 0x22);
  a.Ret();

  // =========================================================================
  // HART 0 PROGRAM
  // =========================================================================
  a.Label("hart0_main");

  // 1. Read CLINT mtime t0 and verify BootROM execution (bypass icache)
  a.Li64(T0, ADDR_CLINT_MTIME);
  a.Ld(S3, T0, 0);              // s3 = start mtime
  a.Li64(T0, ADDR_ROM_BASE);
  a.Jalr(RA, T0, 0);

  // 2. Patch dynamic_target_h0 in RAM (0x11 -> 0x42), FENCE + FENCE.I, call it
  a.Call("dynamic_target_h0");  // Warm icache0 with old insn (0x11)
  a.La(T0, "dynamic_target_h0");
  a.Li64(T1, 0x04200493ULL);    // addi s1, x0, 0x42
  a.Sw(T1, T0, 0);
  a.Fence(0xFU, 0xFU);
  a.FenceI();
  a.Call("dynamic_target_h0");
  a.Li64(T2, MEM_FENCEI_SLOT);
  a.Sd(S1, T2, 0);

  // 3. Coherence Invalidation test (wait for H1 to warm Tile-L0/LLB, then store fresh payload)
  a.Li64(T0, MEM_H1_WARM_READY);
  a.Label("h0_wait_warm");
  a.Ld(T1, T0, 0);
  a.Beq(T1, X0, "h0_wait_warm");

  a.Li64(T0, MEM_COH_BUF0);
  a.Li64(T1, PAYLOAD_W[0]); a.Sd(T1, T0, 0);
  a.Li64(T1, PAYLOAD_W[1]); a.Sd(T1, T0, 8);
  a.Li64(T1, PAYLOAD_W[2]); a.Sd(T1, T0, 16);
  a.Li64(T1, PAYLOAD_W[3]); a.Sd(T1, T0, 24);
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, MEM_H0_COH_PUB);
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);

  // 4. Classic Message Passing (MP: payload + fence w,w + flag)
  a.Li64(T0, MEM_MP_BUF0);
  a.Li64(T1, PAYLOAD_W[0]); a.Sd(T1, T0, 0);
  a.Li64(T1, PAYLOAD_W[1]); a.Sd(T1, T0, 8);
  a.Li64(T1, PAYLOAD_W[2]); a.Sd(T1, T0, 16);
  a.Li64(T1, PAYLOAD_W[3]); a.Sd(T1, T0, 24);
  a.Fence(0x02U, 0x02U);        // fence w, w
  a.Li64(T0, MEM_MP_FLAG);
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);

  // 5. Store Buffering (SB) with FENCE rw, rw across 4 rounds
  a.Addi(S2, X0, 1);            // round = 1..4
  a.Addi(S4, X0, 5);
  a.Label("h0_sb_loop");
  // Wait for H1 ready for this round (go_h1 == round) then set go_h0 = round
  a.Li64(T0, MEM_SB_GO_H0);
  a.Sd(S2, T0, 0);
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, MEM_SB_GO_H1);
  a.Label("h0_sb_sync1");
  a.Ld(T1, T0, 0);
  a.Bne(T1, S2, "h0_sb_sync1");
  // Simultaneous SB kernel: sd x=1; fence rw,rw; ld t2 = y
  a.Li64(T0, MEM_SB_X);
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, MEM_SB_Y);
  a.Ld(T2, T0, 0);
  a.Li64(T0, MEM_SB_OBS_BASE);
  a.Sd(T2, T0, 8);              // store H0's view of Y into +0x08
  // Barrier with H1 before checking rx|ry and resetting x,y=0
  a.Addi(T3, S2, 100);
  a.Li64(T0, MEM_SB_GO_H0);
  a.Sd(T3, T0, 0);
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, MEM_SB_GO_H1);
  a.Label("h0_sb_sync2");
  a.Ld(T1, T0, 0);
  a.Bne(T1, T3, "h0_sb_sync2");
  // Check !(rx==0 && ry==0)
  a.Li64(T0, MEM_SB_OBS_BASE);
  a.Ld(T1, T0, 0);
  a.Ld(T2, T0, 8);
  a.Or(T1, T1, T2);
  a.Bne(T1, X0, "h0_sb_ok");
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 16);             // mark SB violation in +0x10
  a.Label("h0_sb_ok");
  // Reset x, y = 0 cleanly before next round
  a.Li64(T0, MEM_SB_X); a.Sd(X0, T0, 0);
  a.Li64(T0, MEM_SB_Y); a.Sd(X0, T0, 0);
  a.Fence(0xFU, 0xFU);
  a.Addi(S2, S2, 1);
  a.Blt(S2, S4, "h0_sb_loop");

  if (kHasExtendedIsa) {
    // 6. Extended: RV64A Contended amoadd.d (32 increments per hart -> 64 total)
    a.Li64(T0, MEM_AMO_BARRIER_H0);
    a.Addi(T1, X0, 1);
    a.Sd(T1, T0, 0);
    a.Fence(0xFU, 0xFU);
    a.Li64(T0, MEM_AMO_BARRIER_H1);
    a.Label("h0_amo_wait");
    a.Ld(T1, T0, 0);
    a.Beq(T1, X0, "h0_amo_wait");

    a.Li64(T0, MEM_AMO_SUM);
    a.Addi(T1, X0, 1);
    a.Addi(T2, X0, 32);
    a.Label("h0_amo_loop");
    a.AmoaddD(T3, T1, T0);
    a.Addi(T2, T2, -1);
    a.Bne(T2, X0, "h0_amo_loop");
    a.Fence(0xFU, 0xFU);
    a.Li64(T0, MEM_AMO_DONE_H0);
    a.Sd(T1, T0, 0);

    // 7. Extended: Cross-hart LR.D / SC.D reservation invalidation
    a.Li64(T0, MEM_LRSC_ARMED);
    a.Label("h0_wait_lr_arm");
    a.Ld(T1, T0, 0);
    a.Beq(T1, X0, "h0_wait_lr_arm");
    a.Li64(T0, MEM_LRSC_WORD);
    a.Li64(T1, 0xDEAD0001ULL);
    a.Sd(T1, T0, 0);
    a.Fence(0xFU, 0xFU);
    a.Li64(T0, MEM_LRSC_CLOBBERED);
    a.Addi(T1, X0, 1);
    a.Sd(T1, T0, 0);

    // 8. Extended: MSIP Software IPI (SoC SLV_MSIP triggers irq_soft_o -> Hart 1 M-mode IRQ; H0 mie.MSIE=0)
    a.Li64(T0, MEM_IPI_READY);
    a.Label("h0_wait_ipi_ready");
    a.Ld(T1, T0, 0);
    a.Beq(T1, X0, "h0_wait_ipi_ready");
    a.Li64(T0, MEM_IPI_SEEN);
    a.Label("h0_wait_ipi_done");
    a.Ld(T1, T0, 0);
    a.Beq(T1, X0, "h0_wait_ipi_done");

    // 9. Extended: Sv39 S-mode translation (Hart 0 writes VA 0x4000_0000 -> PA 0x8002_0000)
    a.Li64(T0, (ADDR_RAM_BASE >> 2) | ((1ULL << 18) - 1ULL));
    a.Csrrw(X0, CSR_PMPADDR0, T0);
    a.Li64(T0, 0x1FULL);
    a.Csrrw(X0, CSR_PMPCFG0, T0);
    a.La(T0, "h0_sv_s_entry");
    a.Csrrw(X0, CSR_MEPC, T0);
    a.Li64(T0, 0x1800ULL);      // Clear MPP first
    a.Csrrc(X0, CSR_MSTATUS, T0);
    a.Li64(T0, 0x0800ULL);      // MPP = 1 (Supervisor)
    a.Csrrs(X0, CSR_MSTATUS, T0);
    a.Mret();

    a.Label("h0_sv_s_entry");
    a.La(T0, "h0_sv_s_trap");
    a.Csrrw(X0, CSR_STVEC, T0);
    a.Li64(T0, (8ULL << 60) | (PA_PT_ROOT >> 12));
    a.Csrrw(X0, CSR_SATP, T0);
    a.SfenceVma(X0, X0);
    a.Li64(T0, VA_SV_SHARED);
    a.Li64(T1, EXPECTED_SV_VAL0);
    a.Sd(T1, T0, 0);
    a.Fence(0xFU, 0xFU);
    a.Addi(T1, X0, 1);
    a.Sd(T1, T0, 0x40);
    a.Label("h0_sv_wait_h1");
    a.Ld(T1, T0, 0x48);
    a.Beq(T1, X0, "h0_sv_wait_h1");
    a.Fence(0xFU, 0xFU);
    a.Ecall();                  // Return to M-mode
    a.Li64(T0, MEM_SV_DONE_H0);
    a.Addi(T1, X0, 1);
    a.Sd(T1, T0, 0);
    a.J("h0_after_sv");

    a.Label("h0_sv_s_trap");
    a.Li64(T0, ADDR_CLINT_END);
    a.Addi(T1, X0, 98);
    a.Sw(T1, T0, 0);
    a.Label("h0_sv_s_halt");
    a.J("h0_sv_s_halt");
    a.Label("h0_after_sv");
  }

  // Wait for Hart 1 completion
  a.Li64(T0, MEM_H1_ALL_DONE);
  a.Label("h0_wait_h1_all");
  a.Ld(T1, T0, 0);
  a.Beq(T1, X0, "h0_wait_h1_all");
  a.Fence(0xFU, 0xFU);

  // UART scratchpad byte-strobe MMIO check + CLINT mtime progress check
  a.Li64(T0, ADDR_UART_SCRATCH);
  a.Li64(T1, 0xA55A1234ULL);
  a.Sw(T1, T0, 0);
  a.Lwu(T2, T0, 0);
  a.Li64(T0, MEM_UART_SCR_ECHO);
  a.Sd(T2, T0, 0);

  a.Li64(T0, ADDR_CLINT_MTIME);
  a.Ld(T1, T0, 0);
  a.Sub(T1, T1, S3);            // mtime delta
  a.Li64(T0, MEM_MTIME_DELTA);
  a.Sd(T1, T0, 0);

  // Verify ALL test outcomes in Hart 0 and emit pass/fail + digest + UART TX
  a.Li64(S5, 0ULL);             // digest accumulator

  // Check BootROM signature == 0x54455354
  a.Li64(T0, MEM_BOOTROM_SIG);
  a.Ld(T1, T0, 0);
  a.Li64(T2, 0x54455354ULL);
  a.Bne(T1, T2, "h0_fail");
  a.Xor(S5, S5, T1);

  // Check FENCE.I H0 == 0x42, H1 == 0x55
  a.Li64(T0, MEM_FENCEI_SLOT);
  a.Ld(T1, T0, 0);
  a.Li64(T2, 0x42ULL);
  a.Bne(T1, T2, "h0_fail");
  a.Add(S5, S5, T1);
  a.Ld(T1, T0, 8);
  a.Li64(T2, 0x55ULL);
  a.Bne(T1, T2, "h0_fail");
  a.Add(S5, S5, T1);

  // Check COH_INVAL checksum == EXPECTED_COH_CSUM
  a.Li64(T0, MEM_H1_COH_CSUM);
  a.Ld(T1, T0, 0);
  a.Li64(T2, EXPECTED_COH_CSUM);
  a.Bne(T1, T2, "h0_fail");
  a.Xor(S5, S5, T1);

  // Check MP checksum == EXPECTED_COH_CSUM
  a.Li64(T0, MEM_MP_CSUM);
  a.Ld(T1, T0, 0);
  a.Bne(T1, T2, "h0_fail");
  a.Add(S5, S5, T1);

  // Check SB failure flag == 0
  a.Li64(T0, MEM_SB_OBS_BASE);
  a.Ld(T1, T0, 16);
  a.Bne(T1, X0, "h0_fail");

  // Check UART scratch echo == 0xA55A1234 and mtime_delta > 0
  a.Li64(T0, MEM_UART_SCR_ECHO);
  a.Ld(T1, T0, 0);
  a.Li64(T2, 0xA55A1234ULL);
  a.Bne(T1, T2, "h0_fail");
  a.Xor(S5, S5, T1);

  a.Li64(T0, MEM_MTIME_DELTA);
  a.Ld(T1, T0, 0);
  a.Beq(T1, X0, "h0_fail");

  if (kHasExtendedIsa) {
    // Wait AMO H1 done & check AMO_SUM == 64
    a.Li64(T0, MEM_AMO_DONE_H1);
    a.Label("h0_wait_amo1_done");
    a.Ld(T1, T0, 0);
    a.Beq(T1, X0, "h0_wait_amo1_done");
    a.Li64(T0, MEM_AMO_SUM);
    a.Ld(T1, T0, 0);
    a.Addi(T2, X0, 64);
    a.Bne(T1, T2, "h0_fail");
    a.Add(S5, S5, T1);

    // Check LR/SC invalidation: sc1 != 0 (invalidated!), sc2 == 0 (succeeded!), final == 0xABCD0002
    a.Li64(T0, MEM_LRSC_RESULTS);
    a.Ld(T1, T0, 0);            // sc1
    a.Beq(T1, X0, "h0_fail");
    a.Ld(T1, T0, 8);            // sc2
    a.Bne(T1, X0, "h0_fail");
    a.Ld(T1, T0, 16);
    a.Li64(T2, 0xABCD0002ULL);
    a.Bne(T1, T2, "h0_fail");
    a.Xor(S5, S5, T1);

    // Check MSIP IPI mcause == 0x8000000000000003
    a.Li64(T0, MEM_IPI_MCAUSE);
    a.Ld(T1, T0, 0);
    a.Li64(T2, 0x8000000000000003ULL);
    a.Bne(T1, T2, "h0_fail");
    a.Xor(S5, S5, T1);

    // Check Sv39 values & ECALL flags & RVC check (== 8)
    a.Li64(T0, MEM_SV_ECALL_OK_H0);
    a.Ld(T1, T0, 0);
    a.Beq(T1, X0, "h0_fail");
    a.Li64(T0, MEM_SV_ECALL_OK_H1);
    a.Ld(T1, T0, 0);
    a.Beq(T1, X0, "h0_fail");
    a.Li64(T0, PA_SV_SHARED);
    a.Ld(T1, T0, 8);
    a.Li64(T2, EXPECTED_SV_VAL1);
    a.Bne(T1, T2, "h0_fail");
    a.Xor(S5, S5, T1);
    a.Li64(T0, MEM_RVC_CHECK);
    a.Ld(T1, T0, 0);
    a.Addi(T2, X0, 8);
    a.Bne(T1, T2, "h0_fail");
    a.Add(S5, S5, T1);
  }

  // Store deterministic final digest (invariant between unconv=0 and unconv=1)
  a.Li64(T0, MEM_FINAL_DIGEST);
  a.Sd(S5, T0, 0);
  a.Fence(0xFU, 0xFU);

  // Write UART TX "SMP_OK\n" and CLINT test_end = 1
  a.Li64(T0, ADDR_UART_TX);
  for (char ch : std::string("SMP_OK\n")) {
    a.Addi(T1, X0, static_cast<int32_t>(ch));
    a.Sb(T1, T0, 0);
  }
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, ADDR_CLINT_END);
  a.Addi(T1, X0, 1);
  a.Sw(T1, T0, 0);
  a.Label("h0_halt_ok");
  a.J("h0_halt_ok");

  a.Label("h0_fail");
  a.Li64(T0, ADDR_UART_TX);
  for (char ch : std::string("FAIL\n")) {
    a.Addi(T1, X0, static_cast<int32_t>(ch));
    a.Sb(T1, T0, 0);
  }
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, ADDR_CLINT_END);
  a.Addi(T1, X0, 2);
  a.Sw(T1, T0, 0);
  a.Label("h0_halt_fail");
  a.J("h0_halt_fail");

  // =========================================================================
  // HART 1 PROGRAM
  // =========================================================================
  a.Label("hart1_main");

  // 1. Call dynamic_target_h1, patch it to 0x55, FENCE + FENCE.I, call again (tests H1 icache+fence.i)
  a.Call("dynamic_target_h1");
  a.La(T0, "dynamic_target_h1");
  a.Li64(T1, 0x05500493ULL);    // addi s1, x0, 0x55
  a.Sw(T1, T0, 0);
  a.Fence(0xFU, 0xFU);
  a.FenceI();
  a.Call("dynamic_target_h1");
  a.Li64(T2, MEM_FENCEI_SLOT);
  a.Sd(S1, T2, 8);

  // 2. Coherence Invalidation test: warm Tile-L0 & LLB on MEM_COH_BUF0
  //    (48 warm loads let IMC fill complete + ROB-head Tile-L0 hit promote
  //     spec->committed before the loop-exit branch mispredict, + settle + hit probe)
  a.Li64(T0, MEM_COH_BUF0);
  a.Addi(T2, X0, 48);
  a.Addi(S2, X0, 0);
  a.Label("h1_warm_loop");
  a.Ld(T1, T0, 0);
  a.Add(S2, S2, T1);
  a.Addi(T2, T2, -1);
  a.Bne(T2, X0, "h1_warm_loop");

  a.Addi(T2, X0, 48);
  a.Label("h1_warm_settle");
  a.Addi(T2, T2, -1);
  a.Bne(T2, X0, "h1_warm_settle");

  a.Ld(T1, T0, 0);
  a.Ld(T3, T0, 8);
  a.Add(S2, S2, T1);
  a.Add(S2, S2, T3);

  // Signal H1 warm ready (NO fence after reading H0_COH_PUB!)
  a.Li64(T6, MEM_H1_WARM_READY);
  a.Addi(T1, X0, 1);
  a.Sd(T1, T6, 0);
  a.Li64(T6, MEM_H0_COH_PUB);
  a.Label("h1_wait_coh_pub");
  a.Ld(T1, T6, 0);
  a.Beq(T1, X0, "h1_wait_coh_pub");

  // Deliberately NO FENCE here: coherence snoop / ext_write_valid must have invalidated Tile-L0/LLB!
  a.Ld(T1, T0, 0);
  a.Ld(T2, T0, 8);
  a.Ld(T3, T0, 16);
  a.Ld(T4, T0, 24);
  a.Li64(T5, 0x1111ULL); a.Add(T2, T2, T5);
  a.Li64(T5, 0x2222ULL); a.Xor(T3, T3, T5);
  a.Xor(T1, T1, T2);
  a.Xor(T1, T1, T3);
  a.Xor(T1, T1, T4);
  a.Li64(T5, MEM_H1_COH_CSUM);
  a.Sd(T1, T5, 0);

  // 3. Classic Message Passing consumer (spin on MEM_MP_FLAG + fence r,r + read payload)
  a.Li64(T0, MEM_MP_FLAG);
  a.Label("h1_wait_mp");
  a.Ld(T1, T0, 0);
  a.Beq(T1, X0, "h1_wait_mp");
  a.Fence(0x01U, 0x01U);        // fence r, r
  a.Li64(T0, MEM_MP_BUF0);
  a.Ld(T1, T0, 0);
  a.Ld(T2, T0, 8);
  a.Ld(T3, T0, 16);
  a.Ld(T4, T0, 24);
  a.Li64(T5, 0x1111ULL); a.Add(T2, T2, T5);
  a.Li64(T5, 0x2222ULL); a.Xor(T3, T3, T5);
  a.Xor(T1, T1, T2);
  a.Xor(T1, T1, T3);
  a.Xor(T1, T1, T4);
  a.Li64(T5, MEM_MP_CSUM);
  a.Sd(T1, T5, 0);

  // 4. Store Buffering (SB) with FENCE rw, rw across 4 rounds
  a.Addi(S2, X0, 1);
  a.Addi(S4, X0, 5);
  a.Label("h1_sb_loop");
  a.Li64(T0, MEM_SB_GO_H1);
  a.Sd(S2, T0, 0);
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, MEM_SB_GO_H0);
  a.Label("h1_sb_sync1");
  a.Ld(T1, T0, 0);
  a.Bne(T1, S2, "h1_sb_sync1");
  // Simultaneous SB kernel: sd y=1; fence rw,rw; ld t2 = x
  a.Li64(T0, MEM_SB_Y);
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, MEM_SB_X);
  a.Ld(T2, T0, 0);
  a.Li64(T0, MEM_SB_OBS_BASE);
  a.Sd(T2, T0, 0);              // store H1's view of X into +0x00
  a.Addi(T3, S2, 100);
  a.Li64(T0, MEM_SB_GO_H1);
  a.Sd(T3, T0, 0);
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, MEM_SB_GO_H0);
  a.Label("h1_sb_sync2");
  a.Ld(T1, T0, 0);
  a.Bne(T1, T3, "h1_sb_sync2");
  a.Addi(S2, S2, 1);
  a.Blt(S2, S4, "h1_sb_loop");

  if (kHasExtendedIsa) {
    // 5. Extended: RV64A Contended amoadd.d
    a.Li64(T0, MEM_AMO_BARRIER_H1);
    a.Addi(T1, X0, 1);
    a.Sd(T1, T0, 0);
    a.Fence(0xFU, 0xFU);
    a.Li64(T0, MEM_AMO_BARRIER_H0);
    a.Label("h1_amo_wait");
    a.Ld(T1, T0, 0);
    a.Beq(T1, X0, "h1_amo_wait");

    a.Li64(T0, MEM_AMO_SUM);
    a.Addi(T1, X0, 1);
    a.Addi(T2, X0, 32);
    a.Label("h1_amo_loop");
    a.AmoaddD(T3, T1, T0);
    a.Addi(T2, T2, -1);
    a.Bne(T2, X0, "h1_amo_loop");
    a.Fence(0xFU, 0xFU);
    a.Li64(T0, MEM_AMO_DONE_H1);
    a.Sd(T1, T0, 0);

    // 6. Extended: LR.D / SC.D cross-hart invalidation check
    a.Li64(S2, MEM_LRSC_WORD);
    a.LrD(T2, S2);              // Reserve 0x8001_0400
    a.Li64(T0, MEM_LRSC_ARMED);
    a.Addi(T1, X0, 1);
    a.Sd(T1, T0, 0);            // Safe: different 64B line
    a.Li64(T0, MEM_LRSC_CLOBBERED);
    a.Label("h1_wait_clobber");
    a.Ld(T1, T0, 0);
    a.Beq(T1, X0, "h1_wait_clobber");
    // Now H0 wrote MEM_LRSC_WORD; this sc.d MUST FAIL (t3 != 0)
    a.Li64(T4, 0xBAD00001ULL);
    a.ScD(T3, T4, S2);
    a.Li64(T0, MEM_LRSC_RESULTS);
    a.Sd(T3, T0, 0);
    // Retry clean uncontended lr.d -> sc.d MUST SUCCEED (t3 == 0)
    a.LrD(T2, S2);
    a.Li64(T4, 0xABCD0002ULL);
    a.ScD(T3, T4, S2);
    a.Sd(T3, T0, 8);
    a.Ld(T5, S2, 0);
    a.Sd(T5, T0, 16);

    // 7. Extended: MSIP interrupt receiver (MIE.MSIE=1, MSTATUS.MIE=1)
    a.Li64(T0, 8ULL);           // bit 3 = MSIE / MIE
    a.Csrrs(X0, CSR_MIE, T0);
    a.Csrrs(X0, CSR_MSTATUS, T0);
    a.Li64(T0, MEM_IPI_READY);
    a.Addi(T1, X0, 1);
    a.Sd(T1, T0, 0);
    a.Fence(0xFU, 0xFU);
    // Park in WFI followed by NOPs so no branch occupies ROB head when MSIP arrives
    a.Wfi();
    for (int k = 0; k < 8; ++k) {
      a.Nop();
    }
    a.Li64(S2, MEM_IPI_SEEN);
    a.Label("h1_wait_ipi_seen");
    a.Ld(T1, S2, 0);
    a.Beq(T1, X0, "h1_wait_ipi_seen");
    a.Li64(T0, 8ULL);
    a.Csrrc(X0, CSR_MSTATUS, T0);

    // 8. Extended: RVC pair check (two c.addi instructions -> +5 + +3 = 8)
    a.Addi(T0, X0, 0);
    a.CAddi(T0, 5);
    a.CAddi(T0, 3);
    a.Li64(T1, MEM_RVC_CHECK);
    a.Sd(T0, T1, 0);

    // 9. Extended: Sv39 S-mode translation consumer (reads VA 0x4000_0000)
    a.Li64(T0, (ADDR_RAM_BASE >> 2) | ((1ULL << 18) - 1ULL));
    a.Csrrw(X0, CSR_PMPADDR0, T0);
    a.Li64(T0, 0x1FULL);
    a.Csrrw(X0, CSR_PMPCFG0, T0);
    a.La(T0, "h1_sv_s_entry");
    a.Csrrw(X0, CSR_MEPC, T0);
    a.Li64(T0, 0x1800ULL);
    a.Csrrc(X0, CSR_MSTATUS, T0);
    a.Li64(T0, 0x0800ULL);
    a.Csrrs(X0, CSR_MSTATUS, T0);
    a.Mret();

    a.Label("h1_sv_s_entry");
    a.La(T0, "h1_sv_s_trap");
    a.Csrrw(X0, CSR_STVEC, T0);
    a.Li64(T0, (8ULL << 60) | (PA_PT_ROOT >> 12));
    a.Csrrw(X0, CSR_SATP, T0);
    a.SfenceVma(X0, X0);
    a.Li64(T0, VA_SV_SHARED);
    a.Label("h1_sv_wait_flag");
    a.Ld(T1, T0, 0x40);
    a.Beq(T1, X0, "h1_sv_wait_flag");
    a.Fence(0x01U, 0x01U);
    a.Ld(T2, T0, 0);
    a.Li64(T3, 0xFFFFULL);
    a.Xor(T2, T2, T3);
    a.Sd(T2, T0, 8);
    a.Fence(0xFU, 0xFU);
    a.Addi(T1, X0, 1);
    a.Sd(T1, T0, 0x48);
    a.Ecall();
    a.Li64(T0, MEM_SV_DONE_H1);
    a.Addi(T1, X0, 1);
    a.Sd(T1, T0, 0);
    a.J("h1_after_sv");

    a.Label("h1_sv_s_trap");
    a.Li64(T0, ADDR_CLINT_END);
    a.Addi(T1, X0, 97);
    a.Sw(T1, T0, 0);
    a.Label("h1_sv_s_halt");
    a.J("h1_sv_s_halt");
    a.Label("h1_after_sv");
  }

  a.Fence(0xFU, 0xFU);
  a.Li64(T0, MEM_H1_ALL_DONE);
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Label("h1_halt");
  a.J("h1_halt");

  a.Finalize();
  return a.Bytes();
}

void PreloadTestMemory(SystemHarness* sh, const std::vector<uint8_t>& rom,
                       const std::vector<uint8_t>& ram) {
  sh->LoadRom(rom);
  sh->LoadRamBytes(ADDR_RAM_BASE, ram);

  // Zero control variables cleanly
  for (uint64_t addr = 0x80010000ULL; addr <= 0x80010680ULL; addr += 8ULL) {
    sh->HostWrite64(addr, 0ULL);
  }
  // Preload COH_INVAL buffer with stale sentinel so missing invalidation fails loudly
  for (uint64_t off = 0; off < 32ULL; off += 8ULL) {
    sh->HostWrite64(MEM_COH_BUF0 + off, SENTINEL_STALE);
  }

  if (kHasExtendedIsa) {
    // Clear PA_SV_SHARED and page tables, then install 3-level Sv39 map
    for (uint64_t off = 0; off < 0x60ULL; off += 8ULL) {
      sh->HostWrite64(PA_SV_SHARED + off, 0ULL);
    }
    for (uint64_t off = 0; off < 0x100ULL; off += 8ULL) {
      sh->HostWrite64(PA_PT_ROOT + off, 0ULL);
      sh->HostWrite64(PA_PT_L1 + off, 0ULL);
      sh->HostWrite64(PA_PT_L0 + off, 0ULL);
    }
    constexpr uint64_t PTE_V = 1ULL << 0;
    constexpr uint64_t PTE_R = 1ULL << 1;
    constexpr uint64_t PTE_W = 1ULL << 2;
    constexpr uint64_t PTE_X = 1ULL << 3;
    constexpr uint64_t PTE_A = 1ULL << 6;
    constexpr uint64_t PTE_D = 1ULL << 7;
    // VPN[2]=1 -> L1 PT
    sh->HostWrite64(PA_PT_ROOT + 8ULL, ((PA_PT_L1 >> 12) << 10) | PTE_V);
    // VPN[2]=2 -> 1 GiB identity leaf for 0x8000_0000.. (S-mode fetch/data)
    sh->HostWrite64(PA_PT_ROOT + 16ULL,
                    ((ADDR_RAM_BASE >> 12) << 10) | PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D);
    // VPN[1]=0 -> L0 PT
    sh->HostWrite64(PA_PT_L1 + 0ULL, ((PA_PT_L0 >> 12) << 10) | PTE_V);
    // VPN[0]=0 -> 4 KiB PA_SV_SHARED
    sh->HostWrite64(PA_PT_L0 + 0ULL,
                    ((PA_SV_SHARED >> 12) << 10) | PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
  }
}

void CheckMetrics(const RunMetrics& m, bool unconv_all) {
  if (m.exit_code != 1U) {
    char buf[256];
    std::snprintf(buf, sizeof(buf),
                  "Expected CLINT exit_code==1, got %u (hart=%llu cause=0x%llx epc=0x%llx tval=0x%llx)",
                  m.exit_code,
                  static_cast<unsigned long long>(m.err_hart),
                  static_cast<unsigned long long>(m.err_cause),
                  static_cast<unsigned long long>(m.err_epc),
                  static_cast<unsigned long long>(m.err_tval));
    throw std::runtime_error(buf);
  }
  if (m.uart_text != "SMP_OK\n") {
    throw std::runtime_error("Unexpected UART TX: '" + m.uart_text + "'");
  }
  if (m.h0_commits < 40U || m.h1_commits < 40U) {
    throw std::runtime_error("Both harts must commit >= 40 instructions");
  }
  if (m.coh_reqs == 0U || m.coh_llb_invs == 0U) {
    throw std::runtime_error("Expected coherence directory traffic and invalidations");
  }
  if (m.ic0_hits == 0U || m.ic1_hits == 0U || m.ic0_bypasses == 0U) {
    throw std::runtime_error("Expected both I-caches to hit and BootROM to bypass");
  }
  if (m.ic0_fenceis == 0U || m.ic1_fenceis == 0U) {
    throw std::runtime_error("Expected automatic FENCE.I invalidations on both I-caches");
  }
  if (unconv_all && (m.h1_l0_hits == 0U || m.h1_l0_invs == 0U)) {
    throw std::runtime_error(
        "Expected Tile-L0 warming hits and coherence snoop invalidation when unconv=1 (h1_l0_hits=" +
        std::to_string(m.h1_l0_hits) + " h1_l0_invs=" + std::to_string(m.h1_l0_invs) +
        " coh_snoop=" + std::to_string(m.coh_snoop_invs) +
        " mpp_iss=" + std::to_string(m.h1_mpp_iss) +
        " mpp_drop=" + std::to_string(m.h1_mpp_drop) +
        " tok_hit=" + std::to_string(m.h1_tok_hit) + ")");
  }
  if (kHasExtendedIsa) {
    if (m.h1_ext_invals == 0U || m.h1_sc_fail == 0U || m.h1_sc_ok == 0U) {
      throw std::runtime_error("Expected LR/SC cross-hart ext invalidation failure + uncontended success");
    }
    if (m.h1_irq_traps == 0U) {
      throw std::runtime_error("Expected MSIP interrupt trap on Hart 1");
    }
  }
}

}  // namespace

int main(int argc, char** argv) {
  std::vector<char*> filtered_args;
  filtered_args.push_back(argv[0]);
  bool has_case = false;
  uint64_t legacy_cycles = 0;
  for (int i = 1; i < argc; ++i) {
    if (std::strncmp(argv[i], "--cycles=", 9) == 0) {
      legacy_cycles = std::strtoull(argv[i] + 9, nullptr, 10);
    } else {
      if (std::strcmp(argv[i], "--case") == 0) has_case = true;
      filtered_args.push_back(argv[i]);
    }
  }
  static char kDefCaseFlag[] = "--case";
  static char kDefCaseName[] = "soc.system_coherence_smp";
  if (!has_case) {
    filtered_args.push_back(kDefCaseFlag);
    filtered_args.push_back(kDefCaseName);
  }

  mosaic::Options options;
  std::string err;
  if (!mosaic::Options::Parse(int(filtered_args.size()), filtered_args.data(),
                              &options, &err)) {
    std::fprintf(stderr, "%s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(int(filtered_args.size()), filtered_args.data());

  mosaic::Reporter reporter(
      options, std::string("Verilator ") + Verilated::productVersion());
  const uint64_t max_cycles = std::max<uint64_t>(
      legacy_cycles ? legacy_cycles : options.max_cycles, 250000ULL);

  bool ok = true;
  std::string summary;
  try {
    const std::vector<uint8_t> rom = BuildBootRomProgram();
    const std::vector<uint8_t> ram = BuildSmpRamProgram();

    // Run 1: Baseline SMP coherence (unconv_all = 0)
    RunMetrics m_base{};
    {
      SystemHarness sh(/*unconv_all=*/false);
      PreloadTestMemory(&sh, rom, ram);
      sh.RunBothHarts(max_cycles);
      m_base = sh.CollectMetrics();
      CheckMetrics(m_base, /*unconv_all=*/false);
    }
    reporter.Check(m_base.exit_code == 1U && m_base.uart_text == "SMP_OK\n",
                   "base unconv=0 SMP coherence and CLINT exit");

    // Run 2: Full Unconventional B1-B5 SMP coherence (unconv_all = 1)
    RunMetrics m_unconv{};
    {
      SystemHarness sh(/*unconv_all=*/true);
      PreloadTestMemory(&sh, rom, ram);
      sh.RunBothHarts(max_cycles);
      m_unconv = sh.CollectMetrics();
      CheckMetrics(m_unconv, /*unconv_all=*/true);
    }
    reporter.Check(m_unconv.exit_code == 1U && m_unconv.uart_text == "SMP_OK\n" &&
                       m_unconv.h1_l0_hits > 0U && m_unconv.h1_l0_invs > 0U,
                   "unconv=1 SMP coherence, Tile-L0 hits, and snoop invalidations");

    const bool arch_match = (m_base.digest == m_unconv.digest) &&
                            (m_base.uart_text == m_unconv.uart_text) &&
                            (m_base.exit_code == m_unconv.exit_code);
    reporter.Check(arch_match,
                   "architectural digest/UART/exit identical between unconv=0 and unconv=1");
    if (!arch_match) {
      throw std::runtime_error("Architectural mismatch between unconv=0 and unconv=1 runs!");
    }

    char sbuf[512];
    std::snprintf(
        sbuf, sizeof(sbuf),
        "profile=%s ext=%d digest=0x%016llx "
        "base(cyc=%llu ic0_hit=%u ic1_hit=%u coh=%u inv=%u/%u) "
        "unconv(cyc=%llu h1_l0_hit=%u h1_l0_inv=%u ext_inv=%u sc=%u/%u irq=%u)",
        MOSAIC_PROFILE_NAME,
        kHasExtendedIsa ? 1 : 0,
        static_cast<unsigned long long>(m_base.digest),
        static_cast<unsigned long long>(m_base.cycles),
        m_base.ic0_hits, m_base.ic1_hits,
        m_base.coh_reqs, m_base.coh_snoop_invs, m_base.coh_llb_invs,
        static_cast<unsigned long long>(m_unconv.cycles),
        m_unconv.h1_l0_hits, m_unconv.h1_l0_invs,
        m_unconv.h1_ext_invals, m_unconv.h1_sc_ok, m_unconv.h1_sc_fail,
        m_unconv.h1_irq_traps);
    summary = sbuf;
    ok = (reporter.failures() == 0);
  } catch (const std::exception& e) {
    ok = false;
    summary = std::string("profile=") + MOSAIC_PROFILE_NAME + " error: " + e.what();
    reporter.Mismatch("system_coherence_smp", "PASS", e.what());
    reporter.Check(false, summary);
  }
  return reporter.Finish(ok ? "PASS" : "FAIL", summary);
}
