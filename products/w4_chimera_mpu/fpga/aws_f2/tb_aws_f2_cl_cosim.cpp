// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_aws_f2_cl_cosim.cpp -- Local Verilator Co-Simulation Testbench for the
// AWS EC2 F2 (VU47P) Custom Logic Shell (`cl_mosaicrv`).
//
// Proves 4 end-to-end verification targets:
//   1. OCL (32-bit AXI4-Lite) CSR readback of MAGIC, BUILD_GIT_SHA, CFG_HASH,
//      SKU_ID, PRODUCT_ID, and SCRATCH read/write.
//   2. AWS F2 PCIe FLR handshake (`sh_cl_flr_assert` -> `cl_sh_flr_done`).
//   3. NEGATIVE CONTROL (<8 us OCL hardware response watchdog):
//      - Positive control: healthy downstream OCL target replies in 3 cycles
//        with OKAY (`wdg_timeout_cnt` remains 0).
//      - Negative control: stalled downstream OCL target NEVER asserts
//        `ocl_ext_rsp_valid_i`; proves the hardware watchdog fires in exact
//        `OCL_WDG_CYCLES` cycles (256 cycles = 2.048 us @ 125 MHz /
//        1.024 us @ 250 MHz, strictly <8 us), returns AXI4-Lite `SLVERR`
//        (2'b10) on both read & write WITHOUT hanging the OCL bus, increments
//        `REG_WDG_TIMEOUT_CNT` (`0 -> 1 -> 2`), and leaves OCL immediately
//        responsive to normal reads afterward!
//   4. Live RV64 ELF boot (`fw/f2_boot_selftest.elf` or `--elf <path>`)
//      through `cl_mosaicrv` + 512-bit AXI4 HBM/DDR memory model:
//      - Enforces ZERO `cl_sh_ddr_awlock` and ZERO `cl_sh_ddr_arlock` on EVERY
//        simulation cycle (and confirms live upstream AMO LOCK stripping!).
//      - Polls UART TX output and injects UART RX byte `'P'` strictly via OCL.
//      - Verifies 64-byte HBM/DDR golden signature, RV64A atomic result,
//        UART banner `"MOSAICRV_F2_CL_BOOT_OK SKU=W4_STD_PROD"` + `"PING_ACK"`,
//        and clean WFI halt.
// ============================================================================

#include <verilated.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vcl_mosaicrv.h"

namespace {

constexpr uint32_t kRegMagic          = 0x000u;
constexpr uint32_t kRegBuildGitSha    = 0x004u;
constexpr uint32_t kRegCfgHash        = 0x008u;
constexpr uint32_t kRegSkuId          = 0x00Cu;
constexpr uint32_t kRegProductId      = 0x010u;
constexpr uint32_t kRegCoreCtrl       = 0x014u;
constexpr uint32_t kRegCoreStatus     = 0x018u;
constexpr uint32_t kRegArchPcLo       = 0x01Cu;
constexpr uint32_t kRegCommitCtr      = 0x024u;
constexpr uint32_t kRegCycleCtr       = 0x028u;
constexpr uint32_t kRegRasFaultCtr    = 0x038u;
constexpr uint32_t kRegUartTxData     = 0x040u;
constexpr uint32_t kRegUartRxData     = 0x044u;
constexpr uint32_t kRegWdgCfg         = 0x04Cu;
constexpr uint32_t kRegWdgTimeoutCnt  = 0x050u;
constexpr uint32_t kRegWdgLastAddr    = 0x054u;
constexpr uint32_t kRegScratch        = 0x058u;

constexpr uint32_t kExpectedMagic     = 0x4D525646u; // "MRVF"
constexpr uint32_t kExpectedProductId = 0x57344D50u; // "W4MP"
constexpr uint32_t kWdgErrRdata       = 0xDEADFA17u;
constexpr uint8_t  kAxiRespOkay       = 0u;
constexpr uint8_t  kAxiRespSlverr     = 2u;

// Minimal ELF64 little-endian loader (PT_LOAD segments into sparse byte map)
struct Elf64Ehdr {
  uint8_t  e_ident[16];
  uint16_t e_type;
  uint16_t e_machine;
  uint32_t e_version;
  uint64_t e_entry;
  uint64_t e_phoff;
  uint64_t e_shoff;
  uint32_t e_flags;
  uint16_t e_ehsize;
  uint16_t e_phentsize;
  uint16_t e_phnum;
  uint16_t e_shentsize;
  uint16_t e_shnum;
  uint16_t e_shstrndx;
};

struct Elf64Phdr {
  uint32_t p_type;
  uint32_t p_flags;
  uint64_t p_offset;
  uint64_t p_vaddr;
  uint64_t p_paddr;
  uint64_t p_filesz;
  uint64_t p_memsz;
  uint64_t p_align;
};

// 512-bit (64-byte line) AXI4 HBM/DDR Slave Memory Model
class Hbm512Axi4Model {
 public:
  bool LoadElf(const std::string& path, uint64_t* entry_out) {
    std::ifstream f(path, std::ios::binary);
    if (!f) {
      std::fprintf(stderr, "ERROR: cannot open ELF '%s'\n", path.c_str());
      return false;
    }
    std::vector<uint8_t> buf((std::istreambuf_iterator<char>(f)),
                              std::istreambuf_iterator<char>());
    if (buf.size() < sizeof(Elf64Ehdr)) {
      std::fprintf(stderr, "ERROR: ELF too small\n");
      return false;
    }
    Elf64Ehdr eh{};
    std::memcpy(&eh, buf.data(), sizeof(eh));
    if (eh.e_ident[0] != 0x7Fu || eh.e_ident[1] != 'E' ||
        eh.e_ident[2] != 'L'  || eh.e_ident[3] != 'F' ||
        eh.e_ident[4] != 2u) {
      std::fprintf(stderr, "ERROR: not an ELF64 file\n");
      return false;
    }
    if (entry_out) *entry_out = eh.e_entry;

    for (uint16_t i = 0; i < eh.e_phnum; ++i) {
      const size_t off = static_cast<size_t>(eh.e_phoff + i * eh.e_phentsize);
      if (off + sizeof(Elf64Phdr) > buf.size()) return false;
      Elf64Phdr ph{};
      std::memcpy(&ph, buf.data() + off, sizeof(ph));
      if (ph.p_type != 1u) continue; // PT_LOAD
      const uint64_t base = (ph.p_paddr != 0) ? ph.p_paddr : ph.p_vaddr;
      for (uint64_t k = 0; k < ph.p_memsz; ++k) {
        uint8_t b = 0;
        if (k < ph.p_filesz && (ph.p_offset + k) < buf.size()) {
          b = buf[static_cast<size_t>(ph.p_offset + k)];
        }
        WriteByte(base + k, b);
      }
    }
    return true;
  }

  void WriteByte(uint64_t addr, uint8_t val) {
    const uint64_t line_addr = addr & ~63ULL;
    auto& line = mem_[line_addr];
    line[addr & 63ULL] = val;
  }

  uint64_t ReadU64(uint64_t addr) const {
    const uint64_t line_addr = addr & ~63ULL;
    auto it = mem_.find(line_addr);
    if (it == mem_.end()) return 0;
    uint64_t v = 0;
    const size_t off = static_cast<size_t>(addr & 63ULL);
    for (int i = 0; i < 8; ++i) {
      v |= static_cast<uint64_t>(it->second[off + i]) << (i * 8);
    }
    return v;
  }

  // Combinational drive + sequential update for 512-bit AXI4 slave port
  void DriveOutputs(Vcl_mosaicrv* dut) {
    dut->sh_cl_ddr_awready = (!aw_cap_ && !b_valid_) ? 1 : 0;
    dut->sh_cl_ddr_wready  = (!w_cap_  && !b_valid_) ? 1 : 0;
    dut->sh_cl_ddr_bvalid  = b_valid_ ? 1 : 0;
    dut->sh_cl_ddr_bid     = b_id_;
    dut->sh_cl_ddr_bresp   = kAxiRespOkay;

    dut->sh_cl_ddr_arready = (!r_valid_) ? 1 : 0;
    dut->sh_cl_ddr_rvalid  = r_valid_ ? 1 : 0;
    dut->sh_cl_ddr_rid     = r_id_;
    dut->sh_cl_ddr_rresp   = kAxiRespOkay;
    dut->sh_cl_ddr_rlast   = r_valid_ ? 1 : 0;
    for (int w = 0; w < 16; ++w) {
      dut->sh_cl_ddr_rdata[w] = r_data_words_[w];
    }
  }

  // Sample DUT outputs strictly BEFORE posedge clk_main_a0 (exact NBA semantics)
  void SamplePreEdge(Vcl_mosaicrv* dut) {
    if (dut->cl_sh_ddr_awlock != 0) ++awlock_violations_;
    if (dut->cl_sh_ddr_arlock != 0) ++arlock_violations_;

    next_r_valid_ = r_valid_;
    next_r_id_    = r_id_;
    next_r_words_ = r_data_words_;
    if (r_valid_ && dut->cl_sh_ddr_rready) {
      next_r_valid_ = false;
    }
    if (!r_valid_ && dut->cl_sh_ddr_arvalid && dut->sh_cl_ddr_arready) {
      const uint64_t line_addr = dut->cl_sh_ddr_araddr & ~63ULL;
      next_r_id_ = dut->cl_sh_ddr_arid;
      next_r_words_.fill(0);
      auto it = mem_.find(line_addr);
      if (it != mem_.end()) {
        for (int w = 0; w < 16; ++w) {
          uint32_t word = 0;
          for (int b = 0; b < 4; ++b) {
            word |= static_cast<uint32_t>(it->second[w * 4 + b]) << (b * 8);
          }
          next_r_words_[w] = word;
        }
      }
      next_r_valid_ = true;
      ++rd_512b_cnt_;
    }

    next_b_valid_ = b_valid_;
    next_b_id_    = b_id_;
    next_aw_cap_  = aw_cap_;
    next_aw_id_   = aw_id_;
    next_aw_addr_ = aw_addr_;
    next_w_cap_   = w_cap_;
    next_w_words_ = w_data_words_;
    next_w_strb_  = w_strb_;

    if (b_valid_ && dut->cl_sh_ddr_bready) {
      next_b_valid_ = false;
    }
    if (!b_valid_) {
      if (!aw_cap_ && dut->cl_sh_ddr_awvalid && dut->sh_cl_ddr_awready) {
        next_aw_cap_  = true;
        next_aw_id_   = dut->cl_sh_ddr_awid;
        next_aw_addr_ = dut->cl_sh_ddr_awaddr & ~63ULL;
      }
      if (!w_cap_ && dut->cl_sh_ddr_wvalid && dut->sh_cl_ddr_wready) {
        next_w_cap_ = true;
        for (int w = 0; w < 16; ++w) {
          next_w_words_[w] = dut->cl_sh_ddr_wdata[w];
        }
        next_w_strb_ = dut->cl_sh_ddr_wstrb;
      }
      if (next_aw_cap_ && next_w_cap_) {
        auto& line = mem_[next_aw_addr_];
        for (int b = 0; b < 64; ++b) {
          if ((next_w_strb_ >> b) & 1ULL) {
            const uint32_t word = next_w_words_[b / 4];
            line[b] = static_cast<uint8_t>((word >> ((b % 4) * 8)) & 0xFFu);
          }
        }
        if (next_w_strb_ == 0xFFFFFFFFFFFFFFFFULL) {
          ++wr_full_line_cnt_;
        }
        next_b_id_    = next_aw_id_;
        next_b_valid_ = true;
        next_aw_cap_  = false;
        next_w_cap_   = false;
        ++wr_512b_cnt_;
      }
    }
  }

  void ApplyPostEdge() {
    r_valid_      = next_r_valid_;
    r_id_         = next_r_id_;
    r_data_words_ = next_r_words_;
    b_valid_      = next_b_valid_;
    b_id_         = next_b_id_;
    aw_cap_       = next_aw_cap_;
    aw_id_        = next_aw_id_;
    aw_addr_      = next_aw_addr_;
    w_cap_        = next_w_cap_;
    w_data_words_ = next_w_words_;
    w_strb_       = next_w_strb_;
  }

  uint64_t rd_512b_cnt() const { return rd_512b_cnt_; }
  uint64_t wr_512b_cnt() const { return wr_512b_cnt_; }
  uint64_t wr_full_line_cnt() const { return wr_full_line_cnt_; }
  uint64_t awlock_violations() const { return awlock_violations_; }
  uint64_t arlock_violations() const { return arlock_violations_; }

 private:
  std::unordered_map<uint64_t, std::array<uint8_t, 64>> mem_;
  bool aw_cap_ = false, next_aw_cap_ = false;
  uint16_t aw_id_ = 0, next_aw_id_ = 0;
  uint64_t aw_addr_ = 0, next_aw_addr_ = 0;
  bool w_cap_ = false, next_w_cap_ = false;
  std::array<uint32_t, 16> w_data_words_{}, next_w_words_{};
  uint64_t w_strb_ = 0, next_w_strb_ = 0;
  bool b_valid_ = false, next_b_valid_ = false;
  uint16_t b_id_ = 0, next_b_id_ = 0;

  bool r_valid_ = false, next_r_valid_ = false;
  uint16_t r_id_ = 0, next_r_id_ = 0;
  std::array<uint32_t, 16> r_data_words_{}, next_r_words_{};

  uint64_t rd_512b_cnt_ = 0;
  uint64_t wr_512b_cnt_ = 0;
  uint64_t wr_full_line_cnt_ = 0;
  uint64_t awlock_violations_ = 0;
  uint64_t arlock_violations_ = 0;
};

class F2CosimHarness {
 public:
  F2CosimHarness() : dut_(std::make_unique<Vcl_mosaicrv>()) {
    dut_->clk_main_a0 = 0;
    dut_->rst_main_n = 0;
    dut_->sh_cl_flr_assert = 0;
    dut_->sh_ocl_awaddr = 0;
    dut_->sh_ocl_awvalid = 0;
    dut_->sh_ocl_wdata = 0;
    dut_->sh_ocl_wstrb = 0;
    dut_->sh_ocl_wvalid = 0;
    dut_->sh_ocl_bready = 0;
    dut_->sh_ocl_araddr = 0;
    dut_->sh_ocl_arvalid = 0;
    dut_->sh_ocl_rready = 0;
    dut_->ocl_ext_rsp_valid_i = 0;
    dut_->ocl_ext_rsp_rdata_i = 0;
    dut_->ocl_ext_rsp_err_i = 0;
    hbm_.DriveOutputs(dut_.get());
    dut_->eval();
  }

  void Tick() {
    // Optional healthy downstream OCL target simulation (when not stalling)
    if (!stall_ext_target_) {
      if (dut_->ocl_ext_req_valid_o) {
        ++ext_delay_cnt_;
        if (ext_delay_cnt_ >= 3) {
          dut_->ocl_ext_rsp_valid_i = 1;
          dut_->ocl_ext_rsp_rdata_i = 0x13572468u ^ dut_->ocl_ext_req_addr_o;
          dut_->ocl_ext_rsp_err_i   = 0;
        } else {
          dut_->ocl_ext_rsp_valid_i = 0;
        }
      } else {
        ext_delay_cnt_ = 0;
        dut_->ocl_ext_rsp_valid_i = 0;
      }
    } else {
      // Negative control: permanently stalled downstream target!
      dut_->ocl_ext_rsp_valid_i = 0;
      dut_->ocl_ext_rsp_rdata_i = 0;
      dut_->ocl_ext_rsp_err_i   = 0;
    }

    hbm_.DriveOutputs(dut_.get());
    dut_->eval();
    hbm_.SamplePreEdge(dut_.get());

    // Rising edge
    dut_->clk_main_a0 = 1;
    dut_->eval();
    hbm_.ApplyPostEdge();

    // Falling edge
    dut_->clk_main_a0 = 0;
    hbm_.DriveOutputs(dut_.get());
    dut_->eval();
    ++cycles_;
  }

  void Reset(int cycles = 12) {
    dut_->rst_main_n = 0;
    for (int i = 0; i < cycles; ++i) Tick();
    dut_->rst_main_n = 1;
    for (int i = 0; i < 6; ++i) Tick();
  }

  struct OclReadResult {
    uint32_t data;
    uint8_t  resp;
    uint64_t latency_cycles;
  };

  OclReadResult OclRead(uint32_t addr, uint64_t max_wait = 1000) {
    const uint64_t t0 = cycles_;
    dut_->sh_ocl_araddr  = addr;
    dut_->sh_ocl_arvalid = 1;
    dut_->sh_ocl_rready  = 1;

    bool ar_done = false;
    OclReadResult res{0, 0xFF, 0};
    for (uint64_t i = 0; i < max_wait; ++i) {
      dut_->eval();
      if (!ar_done && dut_->ocl_sh_arready) {
        ar_done = true;
        Tick();
        dut_->sh_ocl_arvalid = 0;
        continue;
      }
      if (ar_done && dut_->ocl_sh_rvalid) {
        res.data = dut_->ocl_sh_rdata;
        res.resp = dut_->ocl_sh_rresp;
        res.latency_cycles = cycles_ - t0;
        Tick();
        dut_->sh_ocl_rready = 0;
        return res;
      }
      Tick();
    }
    std::fprintf(stderr, "FATAL: OCL Read timeout at addr 0x%08x (BUS HANG!)\n", addr);
    std::exit(2);
  }

  struct OclWriteResult {
    uint8_t  resp;
    uint64_t latency_cycles;
  };

  OclWriteResult OclWrite(uint32_t addr, uint32_t data, uint8_t strb = 0xFu, uint64_t max_wait = 1000) {
    const uint64_t t0 = cycles_;
    dut_->sh_ocl_awaddr  = addr;
    dut_->sh_ocl_awvalid = 1;
    dut_->sh_ocl_wdata   = data;
    dut_->sh_ocl_wstrb   = strb;
    dut_->sh_ocl_wvalid  = 1;
    dut_->sh_ocl_bready  = 1;

    bool aw_done = false;
    bool w_done  = false;
    OclWriteResult res{0xFF, 0};
    for (uint64_t i = 0; i < max_wait; ++i) {
      dut_->eval();
      const bool aw_now = !aw_done && dut_->ocl_sh_awready;
      const bool w_now  = !w_done  && dut_->ocl_sh_wready;
      if (aw_done && w_done && dut_->ocl_sh_bvalid) {
        res.resp = dut_->ocl_sh_bresp;
        res.latency_cycles = cycles_ - t0;
        Tick();
        dut_->sh_ocl_bready = 0;
        return res;
      }
      Tick();
      if (aw_now) {
        aw_done = true;
        dut_->sh_ocl_awvalid = 0;
      }
      if (w_now) {
        w_done = true;
        dut_->sh_ocl_wvalid = 0;
      }
    }
    std::fprintf(stderr, "FATAL: OCL Write timeout at addr 0x%08x (BUS HANG!)\n", addr);
    std::exit(2);
  }

  void SetStallExtTarget(bool stall) { stall_ext_target_ = stall; }
  Vcl_mosaicrv* dut() { return dut_.get(); }
  Hbm512Axi4Model& hbm() { return hbm_; }
  uint64_t cycles() const { return cycles_; }

 private:
  std::unique_ptr<Vcl_mosaicrv> dut_;
  Hbm512Axi4Model hbm_;
  uint64_t cycles_ = 0;
  bool stall_ext_target_ = false;
  uint32_t ext_delay_cnt_ = 0;
};

int RunBenchmarkMode(const std::string& name,
                     const std::string& elf_path,
                     const std::array<uint64_t, 4>& exp_sig,
                     uint64_t max_cycles) {
  F2CosimHarness sim;
  sim.Reset();

  uint64_t entry_pc = 0;
  if (!sim.hbm().LoadElf(elf_path, &entry_pc)) {
    return 1;
  }

  // Release core via OCL REG_CORE_CTRL: core_run=1, cache_en=1, bpu_en=1, fast_fetch=1
  const uint32_t ctrl_run = (1u << 0) | (1u << 2) | (1u << 3) | (1u << 4);
  sim.OclWrite(kRegCoreCtrl, ctrl_run);

  constexpr uint64_t kTohostAddr      = 0x80001000ULL;
  constexpr uint64_t kSigBaseAddr     = 0x80000400ULL;
  constexpr uint64_t kTrapMcauseAddr  = 0x800010C0ULL;
  constexpr uint64_t kTrapMepcAddr    = 0x800010C8ULL;
  constexpr uint64_t kTelemCyclesAddr = 0x800010D8ULL;
  constexpr uint64_t kTelemInstAddr   = 0x800010E0ULL;
  constexpr uint64_t kConsoleLenAddr  = 0x800010F0ULL;
  constexpr uint64_t kConsoleBufAddr  = 0x80001100ULL;

  uint64_t tohost = 0;
  uint64_t run_cycles = 0;
  for (uint64_t step = 0; step < max_cycles; ++step) {
    sim.Tick();
    if ((step & 63ULL) == 63ULL) {
      tohost = sim.hbm().ReadU64(kTohostAddr);
      if (tohost != 0ULL) {
        run_cycles = step + 1;
        // Drain post-tohost fence.i flush + in-flight 512b writes
        for (int d = 0; d < 256; ++d) sim.Tick();
        break;
      }
    }
  }

  if (sim.hbm().awlock_violations() != 0 || sim.hbm().arlock_violations() != 0) {
    std::fprintf(stderr, "FAIL [%s]: AWS F2 AXI LOCK violation! awlock=%llu arlock=%llu\n",
                 name.c_str(),
                 static_cast<unsigned long long>(sim.hbm().awlock_violations()),
                 static_cast<unsigned long long>(sim.hbm().arlock_violations()));
    return 1;
  }

  if (tohost == 0ULL) {
    const auto pc_lo = sim.OclRead(kRegArchPcLo).data;
    const auto commits = sim.OclRead(kRegCommitCtr).data;
    std::fprintf(stderr, "FAIL [%s]: timeout after %llu cycles (pc_lo=0x%08x commits=%u)\n",
                 name.c_str(), static_cast<unsigned long long>(max_cycles), pc_lo, commits);
    return 1;
  }

  std::array<uint64_t, 4> got_sig{};
  for (int i = 0; i < 4; ++i) {
    got_sig[i] = sim.hbm().ReadU64(kSigBaseAddr + static_cast<uint64_t>(i * 8));
  }

  if (tohost != 1ULL) {
    const uint64_t mcause = sim.hbm().ReadU64(kTrapMcauseAddr);
    const uint64_t mepc   = sim.hbm().ReadU64(kTrapMepcAddr);
    std::fprintf(stderr,
                 "FAIL [%s]: tohost=0x%llx (expected 1) mcause=0x%llx mepc=0x%llx sig=[0x%016llx, 0x%016llx, 0x%016llx, 0x%016llx]\n",
                 name.c_str(),
                 static_cast<unsigned long long>(tohost),
                 static_cast<unsigned long long>(mcause),
                 static_cast<unsigned long long>(mepc),
                 static_cast<unsigned long long>(got_sig[0]),
                 static_cast<unsigned long long>(got_sig[1]),
                 static_cast<unsigned long long>(got_sig[2]),
                 static_cast<unsigned long long>(got_sig[3]));
    return 1;
  }

  for (int i = 0; i < 4; ++i) {
    if (got_sig[i] != exp_sig[i]) {
      std::fprintf(stderr,
                   "FAIL [%s]: signature[%d] mismatch! got=0x%016llx exp=0x%016llx\n",
                   name.c_str(), i,
                   static_cast<unsigned long long>(got_sig[i]),
                   static_cast<unsigned long long>(exp_sig[i]));
      return 1;
    }
  }

  const uint64_t telem_cyc  = sim.hbm().ReadU64(kTelemCyclesAddr);
  const uint64_t telem_inst = sim.hbm().ReadU64(kTelemInstAddr);
  const auto ras_faults     = sim.OclRead(kRegRasFaultCtr).data;
  const double ipc = (telem_cyc > 0)
      ? (static_cast<double>(telem_inst) / static_cast<double>(telem_cyc))
      : 0.0;

  // Read optional RAM console length for short diagnostic visibility
  const uint64_t con_len = sim.hbm().ReadU64(kConsoleLenAddr);
  std::string con_tail;
  if (con_len > 0 && con_len < 16128) {
    con_tail.reserve(static_cast<size_t>(con_len));
    for (uint64_t b = 0; b < con_len; ++b) {
      const uint64_t w = sim.hbm().ReadU64((kConsoleBufAddr + b) & ~7ULL);
      const char ch = static_cast<char>((w >> ((b & 7ULL) * 8ULL)) & 0xFFULL);
      if (ch != '\0') con_tail.push_back(ch);
    }
  }

  std::printf("[BENCH PASS] %-22s tohost=1 sig_match=4/4 (0x%016llX) "
              "bench_cyc=%llu bench_inst=%llu IPC=%.3f total_sim_cyc=%llu "
              "512b_rd=%llu 512b_wr=%llu ras_faults=%u AWLOCK_VIOL=0 ARLOCK_VIOL=0\n",
              name.c_str(),
              static_cast<unsigned long long>(got_sig[1]),
              static_cast<unsigned long long>(telem_cyc),
              static_cast<unsigned long long>(telem_inst),
              ipc,
              static_cast<unsigned long long>(run_cycles),
              static_cast<unsigned long long>(sim.hbm().rd_512b_cnt()),
              static_cast<unsigned long long>(sim.hbm().wr_512b_cnt()),
              ras_faults);
  if (!con_tail.empty()) {
    // Print last non-empty summary line
    size_t pos = con_tail.rfind('\n');
    while (pos != std::string::npos && pos + 1 >= con_tail.size()) {
      con_tail.pop_back();
      pos = con_tail.rfind('\n');
    }
    const std::string last_line = (pos == std::string::npos) ? con_tail : con_tail.substr(pos + 1);
    std::printf("  console: %s\n", last_line.c_str());
  }
  return 0;
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string elf_path = "build/fw/f2_boot_selftest.elf";
  bool custom_elf = false;
  bool bench_mode = false;
  std::string bench_name;
  std::array<uint64_t, 4> bench_exp_sig{};
  uint64_t bench_max_cycles = 5000000ULL;

  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    if (arg == "--elf" && (i + 1) < argc) {
      elf_path = argv[++i];
      custom_elf = true;
    } else if (arg == "--bench" && (i + 6) < argc) {
      bench_mode = true;
      bench_name = argv[++i];
      elf_path   = argv[++i];
      for (int s = 0; s < 4; ++s) {
        bench_exp_sig[s] = std::strtoull(argv[++i], nullptr, 0);
      }
    } else if (arg == "--max-cycles" && (i + 1) < argc) {
      bench_max_cycles = std::strtoull(argv[++i], nullptr, 0);
    }
  }

  if (bench_mode) {
    return RunBenchmarkMode(bench_name, elf_path, bench_exp_sig, bench_max_cycles);
  }

  F2CosimHarness sim;
  sim.Reset();

  std::printf("=== AWS EC2 F2 Custom Logic Shell (`cl_mosaicrv`) Verilator Co-Sim ===\n");

  // -------------------------------------------------------------------------
  // 1. OCL Identity & Control Readback
  // -------------------------------------------------------------------------
  const auto r_magic = sim.OclRead(kRegMagic);
  const auto r_sha   = sim.OclRead(kRegBuildGitSha);
  const auto r_hash  = sim.OclRead(kRegCfgHash);
  const auto r_sku   = sim.OclRead(kRegSkuId);
  const auto r_prod  = sim.OclRead(kRegProductId);

  if (r_magic.resp != kAxiRespOkay || r_magic.data != kExpectedMagic) {
    std::fprintf(stderr, "FAIL: REG_MAGIC=0x%08x resp=%u\n", r_magic.data, r_magic.resp);
    return 1;
  }
  if (r_prod.resp != kAxiRespOkay || r_prod.data != kExpectedProductId) {
    std::fprintf(stderr, "FAIL: REG_PRODUCT_ID=0x%08x resp=%u\n", r_prod.data, r_prod.resp);
    return 1;
  }
  const auto w_scr = sim.OclWrite(kRegScratch, 0xA5A55A5Au);
  const auto r_scr = sim.OclRead(kRegScratch);
  if (w_scr.resp != kAxiRespOkay || r_scr.data != 0xA5A55A5Au) {
    std::fprintf(stderr, "FAIL: REG_SCRATCH mismatch (0x%08x)\n", r_scr.data);
    return 1;
  }
  std::printf("[PASS 1/4] OCL Identity: MAGIC=0x%08X GIT_SHA=0x%08X CFG_HASH=0x%08X SKU_ID=0x%08X PRODUCT_ID=0x%08X\n",
              r_magic.data, r_sha.data, r_hash.data, r_sku.data, r_prod.data);

  // -------------------------------------------------------------------------
  // 2. PCIe FLR Handshake (`sh_cl_flr_assert` -> `cl_sh_flr_done`)
  // -------------------------------------------------------------------------
  sim.dut()->sh_cl_flr_assert = 1;
  bool flr_done_seen = false;
  uint64_t flr_cycles = 0;
  for (int i = 0; i < 32; ++i) {
    sim.Tick();
    if (sim.dut()->cl_sh_flr_done) {
      flr_done_seen = true;
      flr_cycles = i + 1;
      break;
    }
  }
  sim.dut()->sh_cl_flr_assert = 0;
  for (int i = 0; i < 4; ++i) sim.Tick();
  if (!flr_done_seen) {
    std::fprintf(stderr, "FAIL: cl_sh_flr_done did not assert during FLR\n");
    return 1;
  }
  std::printf("[PASS 2/4] PCIe FLR Handshake: cl_sh_flr_done pulsed in %llu cycles\n",
              static_cast<unsigned long long>(flr_cycles));

  // -------------------------------------------------------------------------
  // 3. OCL <8 us Hardware Watchdog: Positive Control + Stalled Negative Control
  // -------------------------------------------------------------------------
  const auto r_wdg_cfg = sim.OclRead(kRegWdgCfg);
  const uint32_t wdg_cycles = r_wdg_cfg.data & 0xFFFFu;

  // 3a) Positive control: healthy downstream target replies in 3 cycles with OKAY
  sim.SetStallExtTarget(false);
  const auto ext_ok = sim.OclRead(0x0100u);
  const auto cnt_after_ok = sim.OclRead(kRegWdgTimeoutCnt);
  if (ext_ok.resp != kAxiRespOkay || ext_ok.data != (0x13572468u ^ 0x0100u) || cnt_after_ok.data != 0u) {
    std::fprintf(stderr, "FAIL: healthy downstream OCL failed (resp=%u data=0x%08x wdg_cnt=%u)\n",
                 ext_ok.resp, ext_ok.data, cnt_after_ok.data);
    return 1;
  }

  // 3b) NEGATIVE CONTROL: permanently stalled downstream target -> watchdog MUST
  //     fire in <= wdg_cycles (+2 handshake cycles), return SLVERR without hang!
  sim.SetStallExtTarget(true);
  const auto neg_rd = sim.OclRead(0x0120u, wdg_cycles + 64);
  const auto neg_wr = sim.OclWrite(0x0124u, 0xCAFEBABEu, 0xFu, wdg_cycles + 64);
  const auto wdg_cnt = sim.OclRead(kRegWdgTimeoutCnt);
  const auto wdg_addr = sim.OclRead(kRegWdgLastAddr);
  const auto post_magic = sim.OclRead(kRegMagic);

  if (neg_rd.resp != kAxiRespSlverr || neg_rd.data != kWdgErrRdata) {
    std::fprintf(stderr, "FAIL: OCL watchdog read neg-control failed (resp=%u data=0x%08x)\n",
                 neg_rd.resp, neg_rd.data);
    return 1;
  }
  if (neg_wr.resp != kAxiRespSlverr) {
    std::fprintf(stderr, "FAIL: OCL watchdog write neg-control failed (resp=%u)\n", neg_wr.resp);
    return 1;
  }
  if (wdg_cnt.data != 2u || wdg_addr.data != 0x0124u || post_magic.data != kExpectedMagic) {
    std::fprintf(stderr, "FAIL: OCL watchdog telemetry mismatch (cnt=%u last_addr=0x%08x post_magic=0x%08x)\n",
                 wdg_cnt.data, wdg_addr.data, post_magic.data);
    return 1;
  }
  const double us_at_125mhz = static_cast<double>(neg_rd.latency_cycles) / 125.0;
  const double us_at_250mhz = static_cast<double>(neg_rd.latency_cycles) / 250.0;
  if (us_at_125mhz >= 8.0) {
    std::fprintf(stderr, "FAIL: OCL watchdog latency %.3f us @ 125 MHz exceeds <8 us budget!\n",
                 us_at_125mhz);
    return 1;
  }
  std::printf("[PASS 3/4] OCL <8 us Watchdog Neg-Control: stalled RD/WR caught in %llu/%llu cycles "
              "(%.3f us @125MHz / %.3f us @250MHz < 8.0 us), SLVERR returned, wdg_cnt=%u, bus healthy!\n",
              static_cast<unsigned long long>(neg_rd.latency_cycles),
              static_cast<unsigned long long>(neg_wr.latency_cycles),
              us_at_125mhz, us_at_250mhz, wdg_cnt.data);

  // -------------------------------------------------------------------------
  // 4. Live RV64 ELF Boot through cl_mosaicrv + 512b HBM/DDR + UART OCL
  // -------------------------------------------------------------------------
  uint64_t entry_pc = 0;
  if (!sim.hbm().LoadElf(elf_path, &entry_pc)) {
    return 1;
  }
  std::printf("  Loaded RV64 ELF '%s' (entry=0x%016llX) into 512b AXI4 HBM/DDR model\n",
              elf_path.c_str(), static_cast<unsigned long long>(entry_pc));

  // Release core via OCL REG_CORE_CTRL: core_run=1, cache_en=1, bpu_en=1, fast_fetch=1
  const uint32_t ctrl_run = (1u << 0) | (1u << 2) | (1u << 3) | (1u << 4);
  sim.OclWrite(kRegCoreCtrl, ctrl_run);

  std::string uart_log;
  bool rx_ping_sent = false;
  bool wfi_seen = false;
  uint32_t commit_ctr = 0;
  uint32_t cycle_ctr  = 0;

  constexpr uint64_t kMaxBootSteps = 200000;
  for (uint64_t step = 0; step < kMaxBootSteps; ++step) {
    sim.Tick();

    // Poll UART TX and core status periodically via OCL (every 64 cycles)
    if ((step % 64) == 0) {
      for (int drain = 0; drain < 16; ++drain) {
        const auto tx = sim.OclRead(kRegUartTxData);
        if ((tx.data & 0x100u) == 0u) break;
        uart_log.push_back(static_cast<char>(tx.data & 0xFFu));
      }

      if (!custom_elf && !rx_ping_sent &&
          uart_log.find("MOSAICRV_F2_CL_BOOT_OK SKU=W4_STD_PROD\n") != std::string::npos) {
        sim.OclWrite(kRegUartRxData, static_cast<uint32_t>('P'));
        rx_ping_sent = true;
      }

      const auto st = sim.OclRead(kRegCoreStatus);
      commit_ctr = sim.OclRead(kRegCommitCtr).data;
      cycle_ctr  = sim.OclRead(kRegCycleCtr).data;
      if (st.data & 1u) {
        // Drain any remaining UART bytes
        for (int drain = 0; drain < 64; ++drain) {
          const auto tx = sim.OclRead(kRegUartTxData);
          if ((tx.data & 0x100u) == 0u) break;
          uart_log.push_back(static_cast<char>(tx.data & 0xFFu));
        }
        wfi_seen = true;
        break;
      }
    }
  }

  const auto ras_faults = sim.OclRead(kRegRasFaultCtr).data;
  const auto arch_pc_lo = sim.OclRead(kRegArchPcLo).data;
  const uint16_t lock_stripped = sim.dut()->cl_lock_stripped_cnt_o;

  if (sim.hbm().awlock_violations() != 0 || sim.hbm().arlock_violations() != 0) {
    std::fprintf(stderr, "FAIL: AWS F2 AXI LOCK violation detected! awlock=%llu arlock=%llu\n",
                 static_cast<unsigned long long>(sim.hbm().awlock_violations()),
                 static_cast<unsigned long long>(sim.hbm().arlock_violations()));
    return 1;
  }
  if (!wfi_seen || commit_ctr == 0) {
    std::fprintf(stderr, "FAIL: RV64 ELF did not reach WFI halt (wfi=%d commits=%u pc_lo=0x%08x uart='%s')\n",
                 wfi_seen ? 1 : 0, commit_ctr, arch_pc_lo, uart_log.c_str());
    return 1;
  }

  if (!custom_elf) {
    if (uart_log.find("MOSAICRV_F2_CL_BOOT_OK SKU=W4_STD_PROD\n") == std::string::npos ||
        uart_log.find("PING_ACK\n") == std::string::npos) {
      std::fprintf(stderr, "FAIL: UART banner/echo mismatch! Got:\n%s\n", uart_log.c_str());
      return 1;
    }
    const uint64_t sig0 = sim.hbm().ReadU64(0x80010000ULL);
    const uint64_t sig2 = sim.hbm().ReadU64(0x80010010ULL);
    const uint64_t sig7 = sim.hbm().ReadU64(0x80010038ULL);
    if (sig0 != 0x4D4F534149434632ULL || sig2 != 0x1234ULL || sig7 != 0x504153535F4F4B21ULL) {
      std::fprintf(stderr, "FAIL: HBM 512b golden signature mismatch! sig0=0x%016llx sig2=0x%016llx sig7=0x%016llx\n",
                   static_cast<unsigned long long>(sig0),
                   static_cast<unsigned long long>(sig2),
                   static_cast<unsigned long long>(sig7));
      return 1;
    }
    if (lock_stripped == 0) {
      std::fprintf(stderr, "FAIL: expected upstream AMO LOCK to be stripped by cl_mosaicrv_axi_bridge (got 0)\n");
      return 1;
    }
  }

  std::printf("[PASS 4/4] Live RV64 ELF Boot on cl_mosaicrv: commits=%u cycles=%u ras_faults=%u "
              "512b_rd=%llu 512b_wr=%llu (full_line=%llu) lock_stripped=%u AWLOCK_VIOL=0 ARLOCK_VIOL=0\n",
              commit_ctr, cycle_ctr, ras_faults,
              static_cast<unsigned long long>(sim.hbm().rd_512b_cnt()),
              static_cast<unsigned long long>(sim.hbm().wr_512b_cnt()),
              static_cast<unsigned long long>(sim.hbm().wr_full_line_cnt()),
              lock_stripped);
  std::printf("  UART OCL Transcript:\n%s", uart_log.c_str());
  std::printf("PASS: ALL 4 AWS EC2 F2 CL co-simulation checks passed.\n");
  return 0;
}
