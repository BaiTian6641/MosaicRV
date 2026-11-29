// ============================================================================
// tb_w4_common.h -- Shared RV64GC + RVA23 + RVV 1.0 + Zacas/Zabha/Zalasr/Ztso
// boot program generator and golden architectural verifier for live Verilator
// product simulations (`tb_w4_axi4.cpp` and `tb_w4_wishbone.cpp`).
// ============================================================================

#ifndef W4_CHIMERA_MPU_TB_COMMON_H_
#define W4_CHIMERA_MPU_TB_COMMON_H_

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <string>
#include <vector>

namespace w4_tb {

constexpr uint64_t kRamBase    = 0x80000000ull;
constexpr uint64_t kRamSize    = 0x00200000ull; // 2 MiB
constexpr uint64_t kToHost     = 0x80001000ull;
constexpr uint64_t kFrame      = 0x80002000ull; // Golden result frame
constexpr uint64_t kScratch    = 0x80003000ull; // Atomic/Zacas/Zabha/Zalasr scratch
constexpr uint64_t kVecSrcA    = 0x80003100ull; // RVV 1.0 input vector A (4x u32)
constexpr uint64_t kVecSrcB    = 0x80003140ull; // RVV 1.0 input vector B (4x u32)
constexpr uint64_t kSnoopLine0 = 0x80003200ull; // RVWMO snoop test line (mcfg_ztso=0)
constexpr uint64_t kSnoopLine1 = 0x80003240ull; // Ztso  snoop test line (mcfg_ztso=1)

constexpr uint32_t kCrMstatus  = 0x300;
constexpr uint32_t kCrMcfgZtso = 0x7C1;

constexpr uint32_t X0 = 0, T0 = 5, T1 = 6, T2 = 7, S0 = 8, S1 = 9,
                   A0 = 10, A1 = 11, A2 = 12, A3 = 13, T3 = 28, T4 = 29, T5 = 30, T6 = 31;
constexpr uint32_t F0 = 0, F1 = 1, F2 = 2, F3 = 3;
constexpr uint32_t V1 = 1, V2 = 2, V3 = 3;

constexpr uint32_t F3_B = 0, F3_H = 1, F3_W = 2, F3_D = 3;

class FlatRam {
 public:
  explicit FlatRam(uint64_t base = kRamBase, uint64_t size = kRamSize)
      : base_(base), mem_(size, 0) {}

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
    return true;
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

  bool tohost_written() const { return tohost_written_; }
  uint64_t tohost_val() const { return tohost_val_; }

 private:
  uint64_t base_;
  std::vector<uint8_t> mem_;
  bool tohost_written_ = false;
  uint64_t tohost_val_ = 0;
};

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
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  static uint32_t Amo(uint32_t f5, uint32_t aq, uint32_t rl, uint32_t f3,
                      uint32_t rd, uint32_t rs1, uint32_t rs2) {
    return 0x2Fu | (rd << 7) | (f3 << 12) | (rs1 << 15) | (rs2 << 20) |
           (rl << 25) | (aq << 26) | (f5 << 27);
  }

  void Emit(uint32_t w) { words_.push_back(w); }
  void Nop() { Addi(X0, X0, 0); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 0, rd, 0x13)); }
  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20) { Emit(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { Emit(S(imm, rs2, rs1, 3, 0x23)); }
  void Fence() { Emit(0x0FF0000Fu); }
  void JalSelf() { Emit(0x0000006Fu); }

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

  void LoadIntoRam(FlatRam* ram) const {
    for (size_t i = 0; i < words_.size(); i++) {
      ram->PutWord32(base_ + 4ull * i, words_[i]);
    }
    const uint64_t end = base_ + 4ull * words_.size();
    for (uint64_t addr = end; addr < end + 0x80ull; addr += 4) {
      ram->PutWord32(addr, 0x0000006Fu);
    }
  }

 private:
  uint64_t base_;
  std::vector<uint32_t> words_;
};

// Populates RAM with the full W4-Chimera-MPU boot program:
//   Phase 1: RV64IM + Zba/Zbb/Zbs + Zicond + RV64D FP
//   Phase 2: Mandatory RVV 1.0 (vsetvli e32,m1; vle32.v; vadd.vv; vse32.v)
//   Phase 3: Native Zacas (amocas.{b,h,w,d} hit + miss zero-write),
//            Zabha (amoadd.b, amoswap.h), Zalasr (ld.aq, sd.rl)
//   Phase 4: Dynamic Ztso CSR (0x7C1) + live snoop test loads (RVWMO vs Ztso)
//   Phase 5: Write ToHost = 1
inline void BuildProductBootImage(FlatRam* ram) {
  // Initial data in scratch and vector arrays
  ram->PutWord64(kScratch + 0x00, 0x1122334455807788ull); // amocas.b target (+2)
  ram->PutWord64(kScratch + 0x08, 0xAAAABBBB8001DDDDull); // amocas.h target (+2)
  ram->PutWord64(kScratch + 0x10, 0x8765432112345678ull); // amocas.w target (+4)
  ram->PutWord64(kScratch + 0x18, 0xFEDCBA9876543210ull); // amocas.d hit target
  ram->PutWord64(kScratch + 0x20, 0xCAFEBABE13579BDFull); // amocas.d miss target
  ram->PutWord64(kScratch + 0x28, 0x00000000000000F0ull); // Zabha amoadd.b target (+0)
  ram->PutWord64(kScratch + 0x30, 0x00000000BEEF1234ull); // Zabha amoswap.h target (+2)
  ram->PutWord64(kScratch + 0x38, 0x0123456789ABCDEFull); // Zalasr ld.aq/sd.rl target

  // Vector operands: A = {10, 20, 30, 40}, B = {1, 2, 3, 4}
  ram->PutWord32(kVecSrcA + 0,  10u);
  ram->PutWord32(kVecSrcA + 4,  20u);
  ram->PutWord32(kVecSrcA + 8,  30u);
  ram->PutWord32(kVecSrcA + 12, 40u);
  ram->PutWord32(kVecSrcB + 0,   1u);
  ram->PutWord32(kVecSrcB + 4,   2u);
  ram->PutWord32(kVecSrcB + 8,   3u);
  ram->PutWord32(kVecSrcB + 12,  4u);

  // Snoop test lines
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
  a.Cpop(T4, T2);              // popcount(0x10000001F68) = 1 + 8 = 9
  a.Add(T2, T2, T4);           // 0x00000100_00001F71
  a.CzeroEqz(T5, T2, T4);      // T4 != 0 -> keeps T2
  a.CzeroEqz(T6, T2, X0);      // X0 == 0 -> 0
  a.Or(T5, T5, T6);
  a.Sd(T5, S1, 0x00);          // Frame[0] = 0x0000010000001F71

  // RV64D FP: (1.5 + 2.25) * 2.0 = 7.5 (0x401E_0000_0000_0000)
  a.Li64(T0, 0x3FF8000000000000ull, T6); // 1.5
  a.Li64(T1, 0x4002000000000000ull, T6); // 2.25
  a.Li64(T2, 0x4000000000000000ull, T6); // 2.0
  a.FmvDX(F0, T0);
  a.FmvDX(F1, T1);
  a.FmvDX(F2, T2);
  a.FaddD(F3, F0, F1);
  a.FmulD(F3, F3, F2);
  a.FmvXD(T3, F3);
  a.Sd(T3, S1, 0x08);          // Frame[1] = 0x401E000000000000

  // --- Phase 2: Mandatory RVV 1.0 (e32, m1 -> vl=4) ---
  a.Vsetvli(T0, X0, 0x010u);   // e32, m1, tu, mu -> vl = 4
  a.Sd(T0, S1, 0x10);          // Frame[2] = 4
  a.Li32(A0, static_cast<uint32_t>(kVecSrcA));
  a.Li32(A1, static_cast<uint32_t>(kVecSrcB));
  a.Li32(A2, static_cast<uint32_t>(kFrame + 0x18));
  a.Vle32(V1, A0);
  a.Vle32(V2, A1);
  a.VaddVv(V3, V1, V2);        // {11, 22, 33, 44}
  a.Vse32(V3, A2);             // Frame[3] = 0x000000160000000B, Frame[4] = 0x0000002C00000021

  // --- Phase 3: Zacas + Zabha + Zalasr ---
  // 3a. amocas.b HIT at kScratch+2 (old=0x80 -> sext 0xFFFF...FF80, write 0x42)
  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x02));
  a.Li64(A1, 0xDEADBEEFCAFE0080ull, T6);
  a.Li64(A2, 0x0000000000000042ull, T6);
  a.Amocas(F3_B, 1, 0, A1, A2, A0);
  a.Sd(A1, S1, 0x28);          // Frame[5] = 0xFFFFFFFFFFFFFF80

  // 3b. amocas.h HIT at kScratch+0x0A (old=0x8001 -> sext 0xFFFF...8001, write 0xBEEF)
  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x0A));
  a.Li64(A1, 0x0000000000008001ull, T6);
  a.Li64(A2, 0x000000000000BEEFull, T6);
  a.Amocas(F3_H, 0, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x30);          // Frame[6] = 0xFFFFFFFFFFFF8001

  // 3c. amocas.w HIT at kScratch+0x14 (old=0x87654321 -> sext, write 0xCAFEBABE)
  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x14));
  a.Li64(A1, 0x0000000087654321ull, T6);
  a.Li64(A2, 0x00000000CAFEBABEull, T6);
  a.Amocas(F3_W, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x38);          // Frame[7] = 0xFFFFFFFF87654321

  // 3d. amocas.d HIT at kScratch+0x18
  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x18));
  a.Li64(A1, 0xFEDCBA9876543210ull, T6);
  a.Li64(A2, 0x0123456789ABCDEFull, T6);
  a.Amocas(F3_D, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x40);          // Frame[8] = 0xFEDCBA9876543210

  // 3e. amocas.d MISS at kScratch+0x20 (must NOT overwrite RAM!)
  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x20));
  a.Li64(A1, 0xCAFEBABE13579BDEull, T6);
  a.Li64(A2, 0x0000000000000000ull, T6);
  a.Amocas(F3_D, 1, 0, A1, A2, A0);
  a.Sd(A1, S1, 0x48);          // Frame[9] = 0xCAFEBABE13579BDF

  // 3f. Zabha: amoadd.b (+0x20 to 0xF0 -> 0x10, returns sext(0xF0)=0xFFFF...FFF0)
  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x28));
  a.Li32(A2, 0x20u);
  a.AmoOp(0x00u, F3_B, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x50);          // Frame[10] = 0xFFFFFFFFFFFFFFF0

  // 3g. Zabha: amoswap.h at kScratch+0x32 (old=0xBEEF -> sext 0xFFFF...BEEF, write 0x5A5A)
  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x32));
  a.Li32(A2, 0x5A5Au);
  a.AmoOp(0x01u, F3_H, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 0x58);          // Frame[11] = 0xFFFFFFFFFFFFBEEF

  // 3h. Zalasr: ld.aq + sd.rl
  a.Li32(A0, static_cast<uint32_t>(kScratch + 0x38));
  a.LasrLoad(F3_D, 1, 0, A1, A0);
  a.Sd(A1, S1, 0x60);          // Frame[12] = 0x0123456789ABCDEF
  a.Li64(A2, 0xA5A5A5A55A5A5A5Aull, T6);
  a.LasrStore(F3_D, 0, 1, A2, A0);

  // --- Phase 4: Dynamic Ztso CSR (0x7C1) + Live Snoop Test ---
  // 4a. Default RVWMO (mcfg_ztso == 0): load kSnoopLine0 (TB injects snoop -> 0 replays)
  a.Li32(A0, static_cast<uint32_t>(kSnoopLine0));
  a.Ld(A1, A0, 0);
  a.Sd(A1, S1, 0x68);          // Frame[13] = 0x5555AAAA11112222

  // 4b. Enable dynamic Ztso (mcfg_ztso = 1)
  a.Addi(T0, X0, 1);
  a.Csrrw(X0, kCrMcfgZtso, T0);
  a.Csrrs(T1, kCrMcfgZtso, X0);
  a.Sd(T1, S1, 0x70);          // Frame[14] = 1

  // Load kSnoopLine1 while mcfg_ztso == 1 (TB injects matching snoop -> mosaic_ztso_snoop fires!)
  a.Li32(A0, static_cast<uint32_t>(kSnoopLine1));
  a.Ld(A1, A0, 0);
  a.Sd(A1, S1, 0x78);          // Frame[15] = 0xAAAA555533334444

  // Restore RVWMO (mcfg_ztso = 0)
  a.Csrrw(X0, kCrMcfgZtso, X0);
  a.Csrrs(T1, kCrMcfgZtso, X0);
  a.Sd(T1, S1, 0x80);          // Frame[16] = 0

  // --- Phase 5: ToHost completion ---
  a.Fence();
  a.Li32(T0, static_cast<uint32_t>(kToHost));
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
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
  // Phase 1: RV64IM + B + Zicond + FP64
  ok &= CheckEq64("RV64IM+B+Zicond",  ram.GetWord64(kFrame + 0x00), 0x0000010000001F71ull);
  ok &= CheckEq64("RV64D_FP64",       ram.GetWord64(kFrame + 0x08), 0x401E000000000000ull);
  // Phase 2: RVV 1.0
  ok &= CheckEq64("RVV_vsetvli_vl",   ram.GetWord64(kFrame + 0x10), 4ull);
  ok &= CheckEq64("RVV_vadd_lo",      ram.GetWord64(kFrame + 0x18), 0x000000160000000Bull);
  ok &= CheckEq64("RVV_vadd_hi",      ram.GetWord64(kFrame + 0x20), 0x0000002C00000021ull);
  // Phase 3: Zacas / Zabha / Zalasr return values & RAM state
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
  // Phase 4: Dynamic Ztso CSR & snoop test loads
  ok &= CheckEq64("RVWMO_snoop_ld",     ram.GetWord64(kFrame + 0x68), 0x5555AAAA11112222ull);
  ok &= CheckEq64("Ztso_csr_on",        ram.GetWord64(kFrame + 0x70), 1ull);
  ok &= CheckEq64("Ztso_snoop_ld",      ram.GetWord64(kFrame + 0x78), 0xAAAA555533334444ull);
  ok &= CheckEq64("Ztso_csr_off",       ram.GetWord64(kFrame + 0x80), 0ull);
  return ok;
}

} // namespace w4_tb

#endif // W4_CHIMERA_MPU_TB_COMMON_H_
