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

enum : uint32_t {
  X0  = 0,
  RA  = 1,
  T0  = 5,
  T1  = 6,
  T2  = 7,
  S0  = 8,
  S1  = 9,
  A0  = 10,
  S2  = 18,
  S3  = 19,
  T3  = 28,
  T4  = 29,
  T5  = 30,
  T6  = 31
};

enum : uint32_t {
  CSR_MHARTID = 0xF14
};

constexpr uint64_t ADDR_RAM_BASE  = MOSAIC_RAM_BASE;
constexpr uint64_t ADDR_UART_TX   = MOSAIC_UART_BASE + 0x04ULL;
constexpr uint64_t ADDR_CLINT_END = MOSAIC_CLINT_BASE + 0x10ULL;
#ifdef MOSAIC_CLINT_MSIP_BASE
constexpr bool kHasExtendedIsa = true;
#else
constexpr bool kHasExtendedIsa = false;
#endif

// Shared memory layout (64-byte line separated to prevent self-invalidation)
constexpr uint64_t MEM_INPUT_BUF0     = 0x80010000ULL;  // 4 x 64-bit input words (+0..+24)
constexpr uint64_t MEM_H0_INPUT_READY = 0x80010040ULL;  // Hart 0 sets = 1 when input initialized
constexpr uint64_t MEM_DMA_OUT_BUF0   = 0x80010080ULL;  // 4 x 64-bit DMA outputs (+0..+24)
constexpr uint64_t MEM_DMA_OUT_TAG    = 0x800100A0ULL;  // 64-bit partial-strobed word
constexpr uint64_t MEM_H1_PRIMED      = 0x800100C0ULL;  // Hart 1 sets = 1 after Tile-L0 + LR warm
constexpr uint64_t MEM_DMA_DONE_FLAG  = 0x80010100ULL;  // Accelerator sets = 1 via final DMA_WRITE
constexpr uint64_t MEM_H1_SC_STATUS   = 0x80010140ULL;  // p1+ sc.d status (must be != 0)
constexpr uint64_t MEM_H1_CHECKSUM    = 0x80010148ULL;
constexpr uint64_t MEM_H1_ERROR       = 0x80010150ULL;

constexpr uint64_t SENTINEL_STALE = 0x5A5A5A5A5A5A5A5AULL;
constexpr uint64_t INPUT_WORDS[4] = {
    0x1000200030004001ULL,
    0x2000300040005002ULL,
    0xABCDEF0123456789ULL,
    0x0123456789ABCDEFULL
};
constexpr uint64_t EXPECTED_TAG = 0xDEADBEEFCAFE1234ULL;

constexpr uint64_t TransformWord(uint64_t x, uint64_t idx) {
  return (x ^ (0xA5A5000000001111ULL + idx)) + 0x0102030405060708ULL;
}

class RiscvAsm {
 public:
  explicit RiscvAsm(uint64_t base_pc) : base_pc_(base_pc) {}
  const std::vector<uint8_t>& Bytes() const { return bytes_; }
  uint64_t Pc() const { return base_pc_ + bytes_.size(); }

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
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm12) { EmitI(0x13U, 0U, rd, rs1, imm12); }
  void Ori(uint32_t rd, uint32_t rs1, int32_t imm12)  { EmitI(0x13U, 6U, rd, rs1, imm12); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t shamt){
    Emit32(((shamt & 0x3FU) << 20) | ((rs1 & 0x1FU) << 15) | (1U << 12) | ((rd & 0x1FU) << 7) | 0x13U);
  }
  void Lui(uint32_t rd, uint32_t imm20) {
    Emit32(((imm20 & 0xFFFFFU) << 12) | ((rd & 0x1FU) << 7) | 0x37U);
  }
  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2) { EmitR(0x33U, 0U, 0x00U, rd, rs1, rs2); }
  void Xor(uint32_t rd, uint32_t rs1, uint32_t rs2) { EmitR(0x33U, 4U, 0x00U, rd, rs1, rs2); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm12) { EmitI(0x03U, 3U, rd, rs1, imm12); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm12){ EmitS(0x23U, 3U, rs1, rs2, imm12); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm12){ EmitS(0x23U, 2U, rs1, rs2, imm12); }
  void Sb(uint32_t rs2, uint32_t rs1, int32_t imm12){ EmitS(0x23U, 0U, rs1, rs2, imm12); }
  void J(const std::string& lbl) {
    fixups_.push_back({Fixup::JAL, bytes_.size(), X0, 0U, lbl, 0U});
    Emit32(0x6FU);
  }
  void Beq(uint32_t rs1, uint32_t rs2, const std::string& lbl) { EmitBranch(0U, rs1, rs2, lbl); }
  void Bne(uint32_t rs1, uint32_t rs2, const std::string& lbl) { EmitBranch(1U, rs1, rs2, lbl); }
  void Fence(uint32_t pred = 0xFU, uint32_t succ = 0xFU) {
    Emit32(((pred & 0xFU) << 24) | ((succ & 0xFU) << 20) | 0x0FU);
  }
  void Csrr(uint32_t rd, uint32_t csr) {
    Emit32(((csr & 0xFFFU) << 20) | (0U << 15) | (2U << 12) | ((rd & 0x1FU) << 7) | 0x73U);
  }
  void LrD(uint32_t rd, uint32_t rs1) { EmitR(0x2FU, 3U, (0x02U << 2), rd, rs1, X0); }
  void ScD(uint32_t rd, uint32_t rs2, uint32_t rs1) { EmitR(0x2FU, 3U, (0x03U << 2), rd, rs1, rs2); }

  void Li64(uint32_t rd, uint64_t val) {
    int64_t sval = static_cast<int64_t>(val);
    if (sval >= -2048 && sval <= 2047) {
      Addi(rd, X0, static_cast<int32_t>(sval));
      return;
    }
    if (sval == static_cast<int64_t>(static_cast<int32_t>(val))) {
      int32_t lo = static_cast<int32_t>(val & 0xFFFULL);
      if (lo >= 2048) lo -= 4096;
      int32_t hi = static_cast<int32_t>((val - static_cast<uint64_t>(static_cast<int64_t>(lo))) >> 12);
      Lui(rd, static_cast<uint32_t>(hi));
      if (lo != 0) Addi(rd, rd, lo);
      return;
    }
    uint32_t chunks[6] = {
        static_cast<uint32_t>((val >> 55) & 0x1FFU),
        static_cast<uint32_t>((val >> 44) & 0x7FFU),
        static_cast<uint32_t>((val >> 33) & 0x7FFU),
        static_cast<uint32_t>((val >> 22) & 0x7FFU),
        static_cast<uint32_t>((val >> 11) & 0x7FFU),
        static_cast<uint32_t>(val & 0x7FFU)
    };
    int first = 0;
    while (first < 5 && chunks[first] == 0U) ++first;
    Addi(rd, X0, static_cast<int32_t>(chunks[first]));
    for (int c = first + 1; c < 6; ++c) {
      Slli(rd, rd, 11U);
      if (chunks[c] != 0U) Ori(rd, rd, static_cast<int32_t>(chunks[c]));
    }
  }

  void Finalize() {
    for (const auto& f : fixups_) {
      auto it = labels_.find(f.label);
      if (it == labels_.end()) throw std::runtime_error("Missing label: " + f.label);
      int64_t off = static_cast<int64_t>(it->second) - static_cast<int64_t>(base_pc_ + f.offset);
      uint32_t u = static_cast<uint32_t>(off);
      if (f.kind == Fixup::JAL) {
        uint32_t insn = (((u >> 20) & 1U) << 31) | (((u >> 1) & 0x3FFU) << 21) |
                        (((u >> 11) & 1U) << 20) | (((u >> 12) & 0xFFU) << 12) |
                        ((f.r1 & 0x1FU) << 7) | 0x6FU;
        Patch32(f.offset, insn);
      } else {
        uint32_t insn = (((u >> 12) & 1U) << 31) | (((u >> 5) & 0x3FU) << 25) |
                        ((f.r2 & 0x1FU) << 20) | ((f.r1 & 0x1FU) << 15) |
                        ((f.funct3 & 7U) << 12) | (((u >> 1) & 0xFU) << 8) |
                        (((u >> 11) & 1U) << 7) | 0x63U;
        Patch32(f.offset, insn);
      }
    }
  }

 private:
  struct Fixup {
    enum Kind { JAL, BRANCH } kind;
    size_t offset;
    uint32_t r1;
    uint32_t r2;
    std::string label;
    uint32_t funct3;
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
    fixups_.push_back({Fixup::BRANCH, bytes_.size(), rs1, rs2, lbl, f3});
    Emit32(0x63U | ((f3 & 7U) << 12));
  }
  void Patch32(size_t offset, uint32_t word) {
    for (int i = 0; i < 4; ++i) bytes_[offset + i] = static_cast<uint8_t>((word >> (8 * i)) & 0xFFU);
  }
};

std::vector<uint8_t> BuildAccelIntegrationProgram(uint64_t expected_csum) {
  RiscvAsm a(ADDR_RAM_BASE);

  a.Csrr(A0, CSR_MHARTID);
  a.Bne(A0, X0, "hart1_main");

  // -------------------------------------------------------------------------
  // HART 0: Initializes coherent shared input buffer, emits 'R', loops cleanly
  // -------------------------------------------------------------------------
  a.Label("hart0_main");
  a.Li64(T0, MEM_INPUT_BUF0);
  a.Li64(T1, INPUT_WORDS[0]); a.Sd(T1, T0, 0);
  a.Li64(T1, INPUT_WORDS[1]); a.Sd(T1, T0, 8);
  a.Li64(T1, INPUT_WORDS[2]); a.Sd(T1, T0, 16);
  a.Li64(T1, INPUT_WORDS[3]); a.Sd(T1, T0, 24);
  a.Fence(0xFU, 0xFU);
  a.Li64(T0, MEM_H0_INPUT_READY);
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Li64(T0, ADDR_UART_TX);
  a.Addi(T1, X0, 'R');
  a.Sb(T1, T0, 0);
  a.Label("h0_idle");
  a.J("h0_idle");

  // -------------------------------------------------------------------------
  // HART 1: Signals primed, holds LR.D (p1+), warms Tile-L0 on MEM_DMA_OUT_BUF0
  //         so uc_line_ver_q stays constant across DMA, then spins on
  //         MEM_DMA_DONE_FLAG without FENCE and verifies fresh DMA outputs
  // -------------------------------------------------------------------------
  a.Label("hart1_main");
  // Announce H1 primed & Fence BEFORE warming Tile-L0 so no subsequent own store
  // increments uc_line_ver_q before the external DMA write snoops arrive!
  a.Li64(T0, MEM_H1_PRIMED);
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence(0xFU, 0xFU);

  a.Li64(S0, MEM_DMA_OUT_BUF0);
  if (kHasExtendedIsa) {
    // Hold live LR.D reservation on MEM_DMA_OUT_BUF0 (8B granule 0x8001_0080)
    a.LrD(T0, S0);
  }

  // Warm Tile-L0 on MEM_DMA_OUT_BUF0 (16-iter load loop + 48c fill settle + hit probes)
  a.Addi(T2, X0, 16);
  a.Addi(S2, X0, 0);
  a.Label("h1_warm_loop");
  a.Ld(T1, S0, 0);
  a.Add(S2, S2, T1);
  a.Addi(T2, T2, -1);
  a.Bne(T2, X0, "h1_warm_loop");

  a.Addi(T2, X0, 48);
  a.Label("h1_warm_settle");
  a.Addi(T2, T2, -1);
  a.Bne(T2, X0, "h1_warm_settle");

  a.Ld(T1, S0, 0);
  a.Ld(T3, S0, 8);
  a.Add(S2, S2, T1);
  a.Add(S2, S2, T3);

  // Spin with plain LD (deliberately NO FENCE!) on MEM_DMA_DONE_FLAG
  a.Li64(T0, MEM_DMA_DONE_FLAG);
  a.Label("h1_wait_dma");
  a.Ld(T1, T0, 0);
  a.Beq(T1, X0, "h1_wait_dma");

  if (kHasExtendedIsa) {
    // External OP_DMA_WRITE to MEM_DMA_OUT_BUF0 MUST have broken Hart 1's reservation!
    a.Li64(T4, 0xBAD0BEEFULL);
    a.ScD(T3, T4, S0);
    a.Li64(T0, MEM_H1_SC_STATUS);
    a.Sd(T3, T0, 0);
    a.Beq(T3, X0, "h1_fail");   // Fail if sc.d falsely succeeded (NO_COH_SNOOP mutant!)
  }

  // Read DMA-written output buffer & partial-strobed tag without issuing FENCE
  a.Ld(T1, S0, 0);
  a.Ld(T2, S0, 8);
  a.Ld(T3, S0, 16);
  a.Ld(T4, S0, 24);
  a.Li64(T5, 0x1111ULL); a.Add(T2, T2, T5);
  a.Li64(T5, 0x2222ULL); a.Xor(T3, T3, T5);
  a.Xor(S3, T1, T2);
  a.Xor(S3, S3, T3);
  a.Xor(S3, S3, T4);

  a.Li64(T0, MEM_H1_CHECKSUM);
  a.Sd(S3, T0, 0);
  a.Li64(T6, expected_csum);
  a.Bne(S3, T6, "h1_fail");

  // Verify partial-byte-strobe DMA tag word == EXPECTED_TAG
  a.Ld(T1, S0, 32);             // MEM_DMA_OUT_TAG == MEM_DMA_OUT_BUF0 + 0x20
  a.Li64(T2, EXPECTED_TAG);
  a.Bne(T1, T2, "h1_fail");

  a.Li64(T0, ADDR_UART_TX);
  a.Addi(T1, X0, 'P');
  a.Sb(T1, T0, 0);
  // Omit FENCE here so o_h1_unconv_l0_inv_cnt_o reflects coherence snoops cleanly;
  // both UART_TX and CLINT_END are strongly ordered device writes in the LSU.
  a.Li64(T0, ADDR_CLINT_END);
  a.Addi(T1, X0, 1);
  a.Sw(T1, T0, 0);
  a.Label("h1_ok_halt");
  a.J("h1_ok_halt");

  a.Label("h1_fail");
  a.Li64(T0, MEM_H1_ERROR);
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Li64(T0, ADDR_UART_TX);
  a.Addi(T1, X0, 'E');
  a.Sb(T1, T0, 0);
  a.Li64(T0, ADDR_CLINT_END);
  a.Addi(T1, X0, 3);
  a.Sw(T1, T0, 0);
  a.Label("h1_fail_halt");
  a.J("h1_fail_halt");

  a.Finalize();
  return a.Bytes();
}

class AccelSocHarness {
 public:
  AccelSocHarness() : dut_(std::make_unique<Vmosaic_system_top>()) {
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
    dut_->unconv_lt_en_i = 1;
    dut_->unconv_mpp_en_i = 1;
    dut_->unconv_shadow_en_i = 1;
    dut_->unconv_vrep_en_i = 1;
    dut_->unconv_bctrl_en_i = 1;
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
    dut_->accel_max_credits_i = 4;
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

    for (int i = 0; i < 8; ++i) Step();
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
        throw std::runtime_error("SoC ID mismatch!");
      }
      if (dut_->o_uart_tx_valid_o) {
        uart_log_.push_back(static_cast<char>(dut_->o_uart_tx_data_o));
      }
      if (dut_->o_soc_exit_valid_o) {
        exit_seen_ = true;
        exit_code_ = dut_->o_soc_exit_code_o;
      }
    }
    dut_->clk_i = 0;
    dut_->eval();
    ++cycles_;
  }

  void HostWrite64(uint64_t addr, uint64_t data) {
    dut_->host_req_valid_i = 1;
    dut_->host_req_we_i = 1;
    dut_->host_req_addr_i = addr;
    dut_->host_req_size_i = 3;
    dut_->host_req_wstrb_i = 0xFF;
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
        if (dut_->host_rsp_fault_o) throw std::runtime_error("HostWrite64 fault");
        Step();
        return;
      }
      Step();
    }
    throw std::runtime_error("HostWrite64 timeout");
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
        if (dut_->host_rsp_fault_o) throw std::runtime_error("HostRead64 fault");
        uint64_t val = dut_->host_rsp_rdata_o;
        Step();
        return val;
      }
      Step();
    }
    throw std::runtime_error("HostRead64 timeout");
  }

  void LoadRamBytes(uint64_t base_addr, const std::vector<uint8_t>& bytes) {
    size_t words = (bytes.size() + 7U) / 8U;
    for (size_t i = 0; i < words; ++i) {
      uint64_t w = 0;
      for (size_t b = 0; b < 8U; ++b) {
        size_t idx = i * 8U + b;
        if (idx < bytes.size()) w |= static_cast<uint64_t>(bytes[idx]) << (8U * b);
      }
      HostWrite64(base_addr + i * 8ULL, w);
    }
  }

  void SubmitRejectedCmd(uint8_t hart, uint16_t epoch, uint8_t opcode, bool ext_amo) {
    dut_->accel_cmd_valid_i = 1;
    dut_->accel_cmd_hart_i = hart;
    dut_->accel_cmd_epoch_i = epoch;
    dut_->accel_cmd_opcode_i = opcode;
    dut_->accel_cmd_ext_amo_i = ext_amo ? 1 : 0;
    dut_->accel_cmd_addr_i = MEM_INPUT_BUF0;
    dut_->accel_cmd_arg_i = 0x1234ULL;
    dut_->eval();
    if (!dut_->accel_cmd_ready_o || dut_->accel_ext_cmd_valid_o) {
      throw std::runtime_error("Bad epoch/hart command was not rejected!");
    }
    Step();
    dut_->accel_cmd_valid_i = 0;
    dut_->eval();
    if (!dut_->accel_cmd_reject_o) {
      throw std::runtime_error("accel_cmd_reject_o pulse missing on rejected command!");
    }
    Step();
  }

  uint8_t SubmitAcceptedCmd(uint8_t hart, uint16_t epoch, uint8_t opcode,
                            bool ext_amo, uint64_t addr, uint64_t arg) {
    dut_->accel_cmd_valid_i = 1;
    dut_->accel_cmd_hart_i = hart;
    dut_->accel_cmd_epoch_i = epoch;
    dut_->accel_cmd_opcode_i = opcode;
    dut_->accel_cmd_ext_amo_i = ext_amo ? 1 : 0;
    dut_->accel_cmd_addr_i = addr;
    dut_->accel_cmd_arg_i = arg;
    for (int t = 0; t < 200; ++t) {
      dut_->eval();
      if (dut_->accel_cmd_ready_o && dut_->accel_ext_cmd_valid_o) {
        if (dut_->accel_ext_cmd_amo_o != (ext_amo ? 1 : 0) ||
            dut_->accel_ext_cmd_hart_o != hart ||
            dut_->accel_ext_cmd_epoch_o != epoch) {
          throw std::runtime_error("External command fields corrupted!");
        }
        uint8_t ticket = dut_->accel_ext_cmd_ticket_o;
        Step();
        dut_->accel_cmd_valid_i = 0;
        Step();
        if (dut_->accel_cmd_reject_o) {
          throw std::runtime_error("Valid command raised accel_cmd_reject_o!");
        }
        return ticket;
      }
      Step();
    }
    throw std::runtime_error("SubmitAcceptedCmd timeout!");
  }

  void SendDone(uint16_t epoch, uint8_t ticket) {
    dut_->accel_done_valid_i = 1;
    dut_->accel_done_epoch_i = epoch;
    dut_->accel_done_ticket_i = ticket;
    dut_->eval();
    if (!dut_->accel_done_ready_o) throw std::runtime_error("accel_done_ready_o unexpectedly 0!");
    Step();
    dut_->accel_done_valid_i = 0;
    Step();
  }

  void IssueCoherentDmaWrite(uint64_t addr, uint64_t data, uint8_t wstrb) {
    dut_->accel_dma_wr_valid_i = 1;
    dut_->accel_dma_wr_addr_i = addr;
    dut_->accel_dma_wr_data_i = data;
    dut_->accel_dma_wr_wstrb_i = wstrb;
    bool accepted = false;
    bool acked = false;
    for (int t = 0; t < 400; ++t) {
      dut_->eval();
      if (!accepted && dut_->accel_dma_wr_ready_o) {
        accepted = true;
        Step();
        dut_->accel_dma_wr_valid_i = 0;
        if (dut_->accel_dma_wr_ack_o) acked = true;
        if (acked) {
          Step();
          return;
        }
        continue;
      }
      if (accepted && dut_->accel_dma_wr_ack_o) {
        Step();
        return;
      }
      Step();
    }
    throw std::runtime_error("IssueCoherentDmaWrite timeout!");
  }

  Vmosaic_system_top* Dut() { return dut_.get(); }
  uint64_t Cycles() const { return cycles_; }
  const std::string& UartLog() const { return uart_log_; }
  bool ExitSeen() const { return exit_seen_; }
  uint32_t ExitCode() const { return exit_code_; }

 private:
  std::unique_ptr<Vmosaic_system_top> dut_;
  uint64_t cycles_ = 0;
  std::string uart_log_;
  bool exit_seen_ = false;
  uint32_t exit_code_ = 0;
};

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
  static char kDefCaseName[] = "soc.system_loomrv_accel";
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
    uint64_t out_w[4];
    for (uint64_t i = 0; i < 4; ++i) {
      out_w[i] = TransformWord(INPUT_WORDS[i], i);
    }
    const uint64_t expected_csum =
        out_w[0] ^ (out_w[1] + 0x1111ULL) ^ (out_w[2] ^ 0x2222ULL) ^ out_w[3];

    const std::vector<uint8_t> prog = BuildAccelIntegrationProgram(expected_csum);
    AccelSocHarness sh;
    Vmosaic_system_top* dut = sh.Dut();

    sh.LoadRamBytes(ADDR_RAM_BASE, prog);
    for (uint64_t addr = 0x80010000ULL; addr <= 0x80010160ULL; addr += 8ULL) {
      sh.HostWrite64(addr, 0ULL);
    }
    // Preload DMA output line with stale sentinel before Hart 1 starts
    for (uint64_t i = 0; i < 4; ++i) {
      sh.HostWrite64(MEM_DMA_OUT_BUF0 + i * 8ULL, SENTINEL_STALE);
    }
    sh.HostWrite64(MEM_DMA_OUT_TAG, 0x0000000000000000ULL);

    // Release BOTH harts concurrently!
    dut->hart_en_i = 3;

    // 1. Wait concurrently until Hart 0 initialized inputs AND Hart 1 warmed Tile-L0 (+ LR.D)
    while (sh.Cycles() < max_cycles) {
      for (int i = 0; i < 25; ++i) sh.Step();
      if (sh.HostRead64(MEM_H0_INPUT_READY) == 1ULL &&
          sh.HostRead64(MEM_H1_PRIMED) == 1ULL &&
          dut->o_h1_unconv_l0_hit_cnt_o >= 2U) {
        break;
      }
    }
    if (sh.HostRead64(MEM_H0_INPUT_READY) != 1ULL || sh.HostRead64(MEM_H1_PRIMED) != 1ULL ||
        dut->o_h1_unconv_l0_hit_cnt_o < 2U) {
      throw std::runtime_error("Timed out waiting for Hart 0 input ready & Hart 1 Tile-L0 prime");
    }

    // 2. Test epoch/hart protection + credit backpressure on mosaic_accel_port
    if (dut->o_accel_owner_hart_o != 0 || dut->o_accel_owner_epoch_o != 0) {
      throw std::runtime_error("Initial accelerator owner must be (hart=0, epoch=0)");
    }
    sh.SubmitRejectedCmd(/*hart=*/1, /*epoch=*/0, /*op=*/0x10, /*ext_amo=*/false);
    sh.SubmitRejectedCmd(/*hart=*/0, /*epoch=*/1, /*op=*/0x10, /*ext_amo=*/false);

    // Fill max_credits = 4 tickets; assert backpressure at 5th command
    uint8_t t0 = sh.SubmitAcceptedCmd(0, 0, 0xA1, /*ext_amo=*/true,  MEM_INPUT_BUF0 + 0,  0x101);
    uint8_t t1 = sh.SubmitAcceptedCmd(0, 0, 0xA2, /*ext_amo=*/false, MEM_INPUT_BUF0 + 8,  0x102);
    uint8_t t2 = sh.SubmitAcceptedCmd(0, 0, 0xA3, /*ext_amo=*/true,  MEM_INPUT_BUF0 + 16, 0x103);
    uint8_t t3 = sh.SubmitAcceptedCmd(0, 0, 0xA4, /*ext_amo=*/false, MEM_INPUT_BUF0 + 24, 0x104);
    dut->eval();
    if (dut->o_accel_active_tickets_o != 4) {
      throw std::runtime_error("Expected 4 active tickets");
    }
    // Check backpressure when full (valid Hart 0 epoch 0 must hold ready=0 while tickets==4)
    dut->accel_cmd_valid_i = 1;
    dut->accel_cmd_hart_i = 0;
    dut->accel_cmd_epoch_i = 0;
    dut->accel_cmd_opcode_i = 0xA5;
    dut->accel_cmd_ext_amo_i = 0;
    dut->eval();
    if (dut->accel_cmd_ready_o || dut->accel_ext_cmd_valid_o) {
      throw std::runtime_error("Expected backpressure (cmd_ready_o=0) at credit ceiling!");
    }
    dut->accel_cmd_valid_i = 0;
    sh.Step();

    // Test stale done epoch (ignored; must not free credit)
    uint32_t stale_before = dut->o_accel_stale_done_ctr_o;
    sh.SendDone(/*epoch=*/0x00FF, t0);
    if (dut->o_accel_stale_done_ctr_o != stale_before + 1 || dut->o_accel_active_tickets_o != 4) {
      throw std::runtime_error("Stale completion epoch was not caught!");
    }

    // Retire t0..t2 -> keep t3 active while initiating quiescent reshape (must stay in RS_DRAIN)
    sh.SendDone(0, t0);
    sh.SendDone(0, t1);
    sh.SendDone(0, t2);
    if (dut->o_accel_active_tickets_o != 1) {
      throw std::runtime_error("Expected 1 active ticket remaining before reshape");
    }

    // 3. Read coherent inputs written by Hart 0 and perform coherent external DMA writes
    uint64_t observed_in[4];
    for (uint64_t i = 0; i < 4; ++i) {
      observed_in[i] = sh.HostRead64(MEM_INPUT_BUF0 + i * 8ULL);
      if (observed_in[i] != INPUT_WORDS[i]) {
        throw std::runtime_error("Observed stale input buffer word from Hart 0!");
      }
      uint64_t dma_out = TransformWord(observed_in[i], i);
      sh.IssueCoherentDmaWrite(MEM_DMA_OUT_BUF0 + i * 8ULL, dma_out, 0xFF);
    }
    // Also test partial byte-strobe DMA writes (low 32 bits then high 32 bits)
    sh.IssueCoherentDmaWrite(MEM_DMA_OUT_TAG, EXPECTED_TAG & 0x00000000FFFFFFFFULL, 0x0F);
    sh.IssueCoherentDmaWrite(MEM_DMA_OUT_TAG, EXPECTED_TAG & 0xFFFFFFFF00000000ULL, 0xF0);

    // 4. Full Quiescent Reshape cycle while both harts continue running (no deadlock!)
    //    RS_IDLE(0) -> RS_DRAIN(1) -> RS_EXPORT(2) -> RS_SCRUB(3) -> RS_IMPORT(4) -> RS_INSTALL(5)
    dut->accel_reshape_req_i = 1;
    dut->accel_reshape_new_hart_i = 1;
    dut->accel_reshape_target_mask_i = 0x5;
    sh.Step();
    dut->accel_reshape_req_i = 0;
    dut->eval();
    if (dut->accel_reshape_state_o != 1 /*RS_DRAIN*/) {
      throw std::runtime_error("Expected RS_DRAIN while t3 still in flight");
    }
    // Retire remaining ticket t3 -> FSM drains into RS_EXPORT
    sh.SendDone(0, t3);
    for (int t = 0; t < 20 && dut->accel_reshape_state_o != 2; ++t) sh.Step();
    if (dut->accel_reshape_state_o != 2 || !dut->accel_reshape_export_req_o) {
      throw std::runtime_error("Failed to enter RS_EXPORT after drain");
    }
    dut->accel_reshape_export_ack_i = 1;
    sh.Step();
    dut->accel_reshape_export_ack_i = 0;
    if (dut->accel_reshape_state_o != 3 || !dut->accel_reshape_scrub_req_o) {
      throw std::runtime_error("Failed to enter RS_SCRUB");
    }
    dut->accel_reshape_scrub_ack_i = 1;
    sh.Step();
    dut->accel_reshape_scrub_ack_i = 0;
    if (dut->accel_reshape_state_o != 4 || !dut->accel_reshape_import_req_o) {
      throw std::runtime_error("Failed to enter RS_IMPORT");
    }
    dut->accel_reshape_import_ack_i = 1;
    sh.Step();
    dut->accel_reshape_import_ack_i = 0;
    if (dut->accel_reshape_state_o != 5 /*RS_INSTALL*/) {
      throw std::runtime_error("Failed to enter RS_INSTALL");
    }
    sh.Step();
    if (!dut->accel_reshape_done_o || dut->accel_reshape_state_o != 0 ||
        dut->o_accel_owner_hart_o != 1 || dut->o_accel_owner_epoch_o != 1 ||
        dut->accel_reshape_gen_o != 1 || dut->accel_reshape_active_mask_o != 0x5) {
      throw std::runtime_error("Quiescent reshape failed to install (hart=1, epoch=1)");
    }

    // Verify stale epoch=0 on BOTH hart=0 and new owner hart=1 are rejected, while (1, 1) passes
    sh.SubmitRejectedCmd(/*hart=*/0, /*epoch=*/1, 0xB0, false);
    sh.SubmitRejectedCmd(/*hart=*/1, /*epoch=*/0, 0xB0, false);
    uint8_t t4 = sh.SubmitAcceptedCmd(1, 1, 0xB1, /*ext_amo=*/true, MEM_DMA_OUT_BUF0, 0x777ULL);
    sh.SendDone(1, t4);

    // 5. Release Hart 1 via coherent DMA write to MEM_DMA_DONE_FLAG
    sh.IssueCoherentDmaWrite(MEM_DMA_DONE_FLAG, 1ULL, 0xFF);

    while (sh.Cycles() < max_cycles && !sh.ExitSeen()) {
      sh.Step();
    }
    if (sh.ExitSeen()) {
      for (int k = 0; k < 8; ++k) sh.Step();
    }

    if (!sh.ExitSeen()) {
      throw std::runtime_error("Timed out waiting for Hart 1 CLINT test_end");
    }
    if (sh.ExitCode() != 1U) {
      throw std::runtime_error("Expected exit_code==1, got " + std::to_string(sh.ExitCode()) +
                               " (sc_status=" + std::to_string(sh.HostRead64(MEM_H1_SC_STATUS)) +
                               " err=" + std::to_string(sh.HostRead64(MEM_H1_ERROR)) + ")");
    }
    if (sh.UartLog() != "RP") {
      throw std::runtime_error("Unexpected UART TX sequence: '" + sh.UartLog() + "' (expected 'RP')");
    }
    if (dut->o_h1_unconv_l0_hit_cnt_o == 0U || dut->o_h1_unconv_l0_inv_cnt_o == 0U) {
      throw std::runtime_error("Expected Hart 1 Tile-L0 hits and DMA coherence snoop invalidations (l0_hit=" +
                               std::to_string(dut->o_h1_unconv_l0_hit_cnt_o) + " l0_inv=" +
                               std::to_string(dut->o_h1_unconv_l0_inv_cnt_o) + " coh_snoop=" +
                               std::to_string(dut->o_coh_snoop_inv_ctr_o) + " mpp_iss=" +
                               std::to_string(dut->o_h1_unconv_mpp_issued_cnt_o) + " mpp_drop=" +
                               std::to_string(dut->o_h1_unconv_mpp_drop_cnt_o) + " tok_hit=" +
                               std::to_string(dut->o_h1_unconv_tok_val_hit_cnt_o) + ")");
    }
    if (dut->o_coh_llb_inv_ctr_o == 0U || dut->o_accel_dma_wr_ctr_o < 7U ||
        dut->o_accel_cmd_accept_ctr_o < 5U || dut->o_accel_reject_epoch_ctr_o < 4U) {
      throw std::runtime_error("Unexpected coherence/accel counter state");
    }
    if (kHasExtendedIsa &&
        (dut->o_h1_res_ext_inval_ctr_o == 0U || dut->o_h1_sc_fail_ctr_o == 0U)) {
      throw std::runtime_error("Expected DMA write to invalidate Hart 1 LR.D reservation!");
    }

    reporter.Check(sh.ExitCode() == 1U && sh.UartLog() == "RP",
                   "LoomRV SoC CLINT exit and UART output");
    reporter.Check(dut->o_accel_cmd_accept_ctr_o >= 5U &&
                       dut->o_accel_reject_epoch_ctr_o >= 4U &&
                       dut->accel_reshape_gen_o == 1U,
                   "mosaic_accel_port epoch guard, credit accounting, and quiescent reshape");
    reporter.Check(dut->o_h1_unconv_l0_hit_cnt_o > 0U &&
                       dut->o_h1_unconv_l0_inv_cnt_o > 0U &&
                       dut->o_coh_llb_inv_ctr_o > 0U &&
                       dut->o_accel_dma_wr_ctr_o >= 7U,
                   "coherent DMA write and Hart 1 Tile-L0 snoop invalidation");
    if (kHasExtendedIsa) {
      reporter.Check(dut->o_h1_res_ext_inval_ctr_o > 0U &&
                         dut->o_h1_sc_fail_ctr_o > 0U,
                     "DMA write invalidated Hart 1 LR.D reservation");
    }

    char sbuf[512];
    std::snprintf(
        sbuf, sizeof(sbuf),
        "profile=%s ext=%d cyc=%llu dma_wr=%u "
        "accept=%u reject=%u stale_done=%u reshape_gen=%u l0_hit=%u l0_inv=%u "
        "coh_snoop=%u coh_llb=%u res_inval=%u sc_fail=%u uart=%s",
        MOSAIC_PROFILE_NAME,
        kHasExtendedIsa ? 1 : 0,
        static_cast<unsigned long long>(sh.Cycles()),
        dut->o_accel_dma_wr_ctr_o,
        dut->o_accel_cmd_accept_ctr_o,
        dut->o_accel_reject_epoch_ctr_o,
        dut->o_accel_stale_done_ctr_o,
        dut->accel_reshape_gen_o,
        dut->o_h1_unconv_l0_hit_cnt_o,
        dut->o_h1_unconv_l0_inv_cnt_o,
        dut->o_coh_snoop_inv_ctr_o,
        dut->o_coh_llb_inv_ctr_o,
        dut->o_h1_res_ext_inval_ctr_o,
        dut->o_h1_sc_fail_ctr_o,
        sh.UartLog().c_str());
    summary = sbuf;
    ok = (reporter.failures() == 0);
  } catch (const std::exception& e) {
    ok = false;
    summary = std::string("profile=") + MOSAIC_PROFILE_NAME + " error: " + e.what();
    reporter.Mismatch("system_loomrv_accel", "PASS", e.what());
    reporter.Check(false, summary);
  }
  return reporter.Finish(ok ? "PASS" : "FAIL", summary);
}
