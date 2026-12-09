// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_aws_f2_cl_cosim.cpp -- Local Verilator Co-Simulation Testbench for the
// AWS EC2 F2 (VU47P) Official Custom Logic Shell (`cl_mosaicrv`).
//
// Proves ALL end-to-end verification targets:
//   1. STRICT OCL Identity & Feature Verification (fail-closed against
//      generated `w4_sku_expected.h` + build-time defines):
//      - `REG_MAGIC`, live `REG_CL_GIT_SHA` (non-zero & non-stale!),
//        full 64-bit `REG_HW_CFG_HASH_{HI,LO}`, `REG_SKU_ID`, `REG_PRODUCT_ID`,
//        `REG_CL_PROFILE_ID`, `REG_FEATURE_FLAGS` (exact `SYNC_PRED_SRAM`,
//        `cfg_hash_match == 1`, `geom_sku_match == 1`, `expected_hash_locked == 1`),
//        and live `REG_GEOM_SUMMARY_{0,1}` (ROB/PRF/Decode/Retire/LQ/SQ).
//      - Negative controls (`--neg-bad-git-sha`, `--neg-bad-hw-hash`,
//        `--neg-bad-sync-pred`, `--neg-bad-sku`, `--expect-prod-hash`).
//   2. Idle PCIe FLR Handshake (`sh_cl_flr_assert` -> `cl_sh_flr_done`).
//   3. IN-FLIGHT PCIe FLR UNDER STALLED 512-BIT AXI4 TRAFFIC:
//      - Asserts `sh_cl_flr_assert` WHILE multiple 512-bit AXI4 reads & writes
//        (both Core & Host PCIS) are actively in-flight with delayed/stalled
//        `arready`/`awready`/`wready`/`rvalid`/`bvalid`.
//      - Enforces cycle-exact AMBA AXI4 A3.2.1 protocol checks on `cl_sh_ddr_*`
//        (ZERO VALID drop/mutation violations, ZERO premature `cl_sh_flr_done`,
//        ZERO `AWLOCK`/`ARLOCK` violations) and verifies clean drain + restart.
//      - Also proves bounded FLR abort escalation when DDR slave is permanently
//        wedged (`FLR_DRAIN_TIMEOUT_CYCLES` -> `flr_abort_cnt` increments,
//        `cl_sh_flr_done` still pulses within spec, zero PCIe FLR hang).
//   4. PROGRAMMABLE OCL WATCHDOG RANGE & HARDWARE <8 us CLAMP TEST:
//      - Healthy downstream target returns OKAY in 3 cycles (`wdg_cnt == 0`).
//      - Programs thresholds `64`, `256`, `512` cycles, out-of-range HIGH
//        (`4096 > 2000` cycles -> hardware clamps to `1984` = `7.936 us @ 250 MHz`),
//        and out-of-range LOW (`2 < 8` -> hardware clamps to `8`), verifying
//        exact `SLVERR` latency at every setting, `REG_WDG_CLAMP_CNT`, and
//        zero bus wedging afterward.
//   5. HOST DMA PCIS 512-BIT ELF LOAD + LIVE BOOT + PCIS SIGNATURE READBACK:
//      - Loads `f2_boot_selftest.elf` into HBM/DDR strictly through the
//        official AWS F2 `sh_cl_dma_pcis_*` 512-bit AXI4 slave interface.
//      - Exercises live RV64IMAC+Zifencei boot, UART TX/RX OCL polling,
//        upstream AMO LOCK stripping (`AWLOCK_VIOL=0, ARLOCK_VIOL=0`), and
//        verifies the 64-byte golden signature strictly via PCIS readback!
//   6. `--bench` Mode: Loads canonical Spike-golden benchmark ELFs strictly
//      via PCIS DMA and verifies 4/4 Spike golden signatures via PCIS DMA!
// ============================================================================

#include <verilated.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vcl_mosaicrv.h"
#include "w4_sku_expected.h"

#ifndef EXPECTED_CL_GIT_SHA
#define EXPECTED_CL_GIT_SHA 0x00000000u
#endif
#ifndef EXPECTED_SYNC_PRED_SRAM
#define EXPECTED_SYNC_PRED_SRAM 1u
#endif
#ifndef EXPECTED_CL_PROFILE_ID
#define EXPECTED_CL_PROFILE_ID 0u
#endif
#ifndef EXPECTED_CL_PROFILE_TAG
#define EXPECTED_CL_PROFILE_TAG 0x50524F44u
#endif

namespace {

constexpr uint32_t kRegMagic          = 0x000u;
constexpr uint32_t kRegClGitSha       = 0x004u;
constexpr uint32_t kRegHwCfgHashLo    = 0x008u;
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
constexpr uint32_t kRegHwCfgHashHi    = 0x060u;
constexpr uint32_t kRegFeatureFlags   = 0x064u;
constexpr uint32_t kRegClProfileId    = 0x068u;
constexpr uint32_t kRegGeomSummary0   = 0x06Cu;
constexpr uint32_t kRegGeomSummary1   = 0x070u;
constexpr uint32_t kRegFlrCount       = 0x074u;
constexpr uint32_t kRegWdgClampCnt    = 0x078u;
constexpr uint32_t kRegPodCtrl        = 0x07Cu;
constexpr uint32_t kRegPodStatus      = 0x080u;
constexpr uint32_t kRegPodDclsFaults  = 0x084u;
constexpr uint32_t kRegPodEscapedSt   = 0x088u;
constexpr uint32_t kRegPodC0ExecCnt   = 0x08Cu;
constexpr uint32_t kRegPodC1DonorCnt  = 0x090u;
constexpr uint32_t kRegPodC0IssCnt    = 0x094u;
constexpr uint32_t kRegPodC1IssCnt    = 0x098u;
constexpr uint32_t kRegPodL0B0Hits    = 0x09Cu;
constexpr uint32_t kRegPodL0B1Hits    = 0x0A0u;
constexpr uint32_t kRegPodTransCyc    = 0x0A4u;
constexpr uint32_t kRegPodC1Commit    = 0x0A8u;

constexpr uint32_t kExpectedMagic     = 0x4D525646u; // "MRVF"
[[maybe_unused]] constexpr uint32_t kExpectedProductId =
    (EXPECTED_CL_PROFILE_ID == 2u) ? 0x57345044u :
    (EXPECTED_CL_PROFILE_ID == 3u) ? 0x57385044u : 0x57344D50u;
[[maybe_unused]] constexpr uint32_t kExpectedNumCores =
    (EXPECTED_CL_PROFILE_ID >= 2u) ? 2u : 1u;
constexpr uint32_t kStaleGitSha       = 0x62CB4357u;
constexpr uint32_t kStaleCfgHashLo    = 0x230105D8u;
constexpr uint32_t kWdgErrRdata       = 0xDEADFA17u;
constexpr uint32_t kWdgMinCycles      = 8u;
constexpr uint32_t kWdgMaxCycles      = 1984u; // Strictly <2000 cyc = 8.0 us @ 250 MHz
constexpr uint8_t  kAxiRespOkay       = 0u;
constexpr uint8_t  kAxiRespSlverr     = 2u;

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

struct ParsedElfLines {
  uint64_t entry = 0;
  std::map<uint64_t, std::array<uint8_t, 64>> lines;
};

bool ParseElf64ToLines(const std::string& path, ParsedElfLines* out) {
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
  out->entry = eh.e_entry;
  out->lines.clear();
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
      const uint64_t addr = base + k;
      const uint64_t line_addr = addr & ~63ULL;
      auto it = out->lines.find(line_addr);
      if (it == out->lines.end()) {
        std::array<uint8_t, 64> zeros{};
        zeros.fill(0);
        it = out->lines.emplace(line_addr, zeros).first;
      }
      it->second[addr & 63ULL] = b;
    }
  }
  return true;
}

// 512-bit (64-byte line) AXI4 HBM/DDR Slave Memory Model with Configurable
// Stall/Delay Injection + Cycle-Exact AMBA AXI4 A3.2.1 Protocol Checker.
class Hbm512Axi4Model {
 public:
  void ClearMemory() { mem_.clear(); }

  void SetDelays(uint32_t arready_d, uint32_t rvalid_d,
                 uint32_t awready_d, uint32_t wready_d, uint32_t bvalid_d) {
    arready_delay_cfg_ = arready_d;
    rvalid_delay_cfg_  = rvalid_d;
    awready_delay_cfg_ = awready_d;
    wready_delay_cfg_  = wready_d;
    bvalid_delay_cfg_  = bvalid_d;
  }

  void SetFreezeAll(bool freeze) {
    freeze_all_ = freeze;
    if (!freeze) {
      ar_wait_cnt_ = 0;
      aw_wait_cnt_ = 0;
      w_wait_cnt_  = 0;
    }
  }

  void ResetProtocolState() {
    aw_cap_ = next_aw_cap_ = false;
    w_cap_  = next_w_cap_  = false;
    b_pend_ = next_b_pend_ = false;
    b_valid_ = next_b_valid_ = false;
    r_pend_ = next_r_pend_ = false;
    r_valid_ = next_r_valid_ = false;
    ar_wait_cnt_ = next_ar_wait_cnt_ = 0;
    aw_wait_cnt_ = next_aw_wait_cnt_ = 0;
    w_wait_cnt_  = next_w_wait_cnt_  = 0;
    r_lat_cnt_   = next_r_lat_cnt_   = 0;
    b_lat_cnt_   = next_b_lat_cnt_   = 0;
    prev_arvalid_ = false;
    prev_awvalid_ = false;
    prev_wvalid_  = false;
    outstanding_reads_ = 0;
    outstanding_writes_ = 0;
    freeze_all_ = false;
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

  void DriveOutputs(Vcl_mosaicrv* dut) {
    const bool aw_can_accept = !freeze_all_ && !aw_cap_ && !b_pend_ && !b_valid_ &&
                               (aw_wait_cnt_ >= awready_delay_cfg_);
    const bool w_can_accept  = !freeze_all_ && !w_cap_  && !b_pend_ && !b_valid_ &&
                               (w_wait_cnt_  >= wready_delay_cfg_);
    const bool ar_can_accept = !freeze_all_ && !r_pend_ && !r_valid_ &&
                               (ar_wait_cnt_ >= arready_delay_cfg_);

    dut->sh_cl_ddr_awready = aw_can_accept ? 1 : 0;
    dut->sh_cl_ddr_wready  = w_can_accept  ? 1 : 0;
    dut->sh_cl_ddr_bvalid  = (!freeze_all_ && b_valid_) ? 1 : 0;
    dut->sh_cl_ddr_bid     = b_id_;
    dut->sh_cl_ddr_bresp   = kAxiRespOkay;

    dut->sh_cl_ddr_arready = ar_can_accept ? 1 : 0;
    dut->sh_cl_ddr_rvalid  = (!freeze_all_ && r_valid_) ? 1 : 0;
    dut->sh_cl_ddr_rid     = r_id_;
    dut->sh_cl_ddr_rresp   = kAxiRespOkay;
    dut->sh_cl_ddr_rlast   = (!freeze_all_ && r_valid_ && (r_beats_left_ == 0)) ? 1 : 0;
    for (int w = 0; w < 16; ++w) {
      dut->sh_cl_ddr_rdata[w] = r_data_words_[w];
    }
  }

  void SamplePreEdge(Vcl_mosaicrv* dut, bool check_axi_proto) {
    if (dut->cl_sh_ddr_awlock != 0) ++awlock_violations_;
    if (dut->cl_sh_ddr_arlock != 0) ++arlock_violations_;

    // Cycle-exact AMBA AXI4 A3.2.1 VALID stability monitor
    if (check_axi_proto && !freeze_all_) {
      if (prev_arvalid_ && !prev_arready_) {
        if (!dut->cl_sh_ddr_arvalid ||
            dut->cl_sh_ddr_araddr != prev_araddr_ ||
            dut->cl_sh_ddr_arid   != prev_arid_   ||
            dut->cl_sh_ddr_arlen  != prev_arlen_  ||
            dut->cl_sh_ddr_arsize != prev_arsize_) {
          ++arvalid_drop_violations_;
        }
      }
      if (prev_awvalid_ && !prev_awready_) {
        if (!dut->cl_sh_ddr_awvalid ||
            dut->cl_sh_ddr_awaddr != prev_awaddr_ ||
            dut->cl_sh_ddr_awid   != prev_awid_   ||
            dut->cl_sh_ddr_awlen  != prev_awlen_  ||
            dut->cl_sh_ddr_awsize != prev_awsize_) {
          ++awvalid_drop_violations_;
        }
      }
      if (prev_wvalid_ && !prev_wready_) {
        bool data_same = true;
        for (int w = 0; w < 16; ++w) {
          if (dut->cl_sh_ddr_wdata[w] != prev_wdata_[w]) data_same = false;
        }
        if (!dut->cl_sh_ddr_wvalid || !data_same ||
            dut->cl_sh_ddr_wstrb != prev_wstrb_ ||
            dut->cl_sh_ddr_wlast != prev_wlast_) {
          ++wvalid_drop_violations_;
        }
      }
      if (dut->cl_sh_flr_done) {
        if (outstanding_reads_ > 0 || outstanding_writes_ > 0 ||
            dut->cl_sh_ddr_arvalid || dut->cl_sh_ddr_awvalid || dut->cl_sh_ddr_wvalid) {
          ++flr_done_while_inflight_violations_;
        }
      }
    }

    prev_arvalid_ = (dut->cl_sh_ddr_arvalid != 0);
    prev_arready_ = (dut->sh_cl_ddr_arready != 0);
    prev_araddr_  = dut->cl_sh_ddr_araddr;
    prev_arid_    = dut->cl_sh_ddr_arid;
    prev_arlen_   = dut->cl_sh_ddr_arlen;
    prev_arsize_  = dut->cl_sh_ddr_arsize;

    prev_awvalid_ = (dut->cl_sh_ddr_awvalid != 0);
    prev_awready_ = (dut->sh_cl_ddr_awready != 0);
    prev_awaddr_  = dut->cl_sh_ddr_awaddr;
    prev_awid_    = dut->cl_sh_ddr_awid;
    prev_awlen_   = dut->cl_sh_ddr_awlen;
    prev_awsize_  = dut->cl_sh_ddr_awsize;

    prev_wvalid_  = (dut->cl_sh_ddr_wvalid != 0);
    prev_wready_  = (dut->sh_cl_ddr_wready != 0);
    prev_wstrb_   = dut->cl_sh_ddr_wstrb;
    prev_wlast_   = (dut->cl_sh_ddr_wlast != 0);
    for (int w = 0; w < 16; ++w) prev_wdata_[w] = dut->cl_sh_ddr_wdata[w];

    // Copy current state to next
    next_r_pend_       = r_pend_;
    next_r_valid_      = r_valid_;
    next_r_id_         = r_id_;
    next_r_addr_       = r_addr_;
    next_r_beats_left_ = r_beats_left_;
    next_r_words_      = r_data_words_;
    next_r_lat_cnt_    = r_lat_cnt_;
    next_ar_wait_cnt_  = ar_wait_cnt_;

    next_b_pend_       = b_pend_;
    next_b_valid_      = b_valid_;
    next_b_id_         = b_id_;
    next_b_lat_cnt_    = b_lat_cnt_;
    next_aw_cap_       = aw_cap_;
    next_aw_id_        = aw_id_;
    next_aw_addr_      = aw_addr_;
    next_w_cap_        = w_cap_;
    next_w_words_      = w_data_words_;
    next_w_strb_       = w_strb_;
    next_aw_wait_cnt_  = aw_wait_cnt_;
    next_w_wait_cnt_   = w_wait_cnt_;

    if (freeze_all_) return;

    // Stall delay counters
    if (!r_pend_ && !r_valid_ && dut->cl_sh_ddr_arvalid && !dut->sh_cl_ddr_arready) {
      ++next_ar_wait_cnt_;
    } else if (!dut->cl_sh_ddr_arvalid || dut->sh_cl_ddr_arready) {
      next_ar_wait_cnt_ = 0;
    }

    if (!aw_cap_ && !b_pend_ && !b_valid_ && dut->cl_sh_ddr_awvalid && !dut->sh_cl_ddr_awready) {
      ++next_aw_wait_cnt_;
    } else if (!dut->cl_sh_ddr_awvalid || dut->sh_cl_ddr_awready) {
      next_aw_wait_cnt_ = 0;
    }

    if (!w_cap_ && !b_pend_ && !b_valid_ && dut->cl_sh_ddr_wvalid && !dut->sh_cl_ddr_wready) {
      ++next_w_wait_cnt_;
    } else if (!dut->cl_sh_ddr_wvalid || dut->sh_cl_ddr_wready) {
      next_w_wait_cnt_ = 0;
    }

    // Read channel
    if (r_valid_ && dut->cl_sh_ddr_rready) {
      if (r_beats_left_ == 0) {
        next_r_valid_ = false;
        if (outstanding_reads_ > 0) --outstanding_reads_;
      } else {
        next_r_beats_left_ = r_beats_left_ - 1;
        next_r_addr_       = r_addr_ + 64ULL;
        LoadLineWords(next_r_addr_, &next_r_words_);
      }
    }
    if (r_pend_) {
      if (r_lat_cnt_ >= rvalid_delay_cfg_) {
        next_r_pend_  = false;
        next_r_valid_ = true;
        LoadLineWords(r_addr_, &next_r_words_);
      } else {
        next_r_lat_cnt_ = r_lat_cnt_ + 1;
      }
    }
    if (!r_pend_ && !r_valid_ && dut->cl_sh_ddr_arvalid && dut->sh_cl_ddr_arready) {
      next_r_id_         = dut->cl_sh_ddr_arid;
      next_r_addr_       = dut->cl_sh_ddr_araddr & ~63ULL;
      next_r_beats_left_ = dut->cl_sh_ddr_arlen;
      next_ar_wait_cnt_  = 0;
      ++outstanding_reads_;
      ++rd_512b_cnt_;
      if (rvalid_delay_cfg_ == 0) {
        next_r_valid_ = true;
        LoadLineWords(next_r_addr_, &next_r_words_);
      } else {
        next_r_pend_    = true;
        next_r_lat_cnt_ = 1;
      }
    }

    // Write channel
    if (b_valid_ && dut->cl_sh_ddr_bready) {
      next_b_valid_ = false;
      if (outstanding_writes_ > 0) --outstanding_writes_;
    }
    if (b_pend_) {
      if (b_lat_cnt_ >= bvalid_delay_cfg_) {
        next_b_pend_  = false;
        next_b_valid_ = true;
      } else {
        next_b_lat_cnt_ = b_lat_cnt_ + 1;
      }
    }
    if (!b_pend_ && !b_valid_) {
      if (!aw_cap_ && dut->cl_sh_ddr_awvalid && dut->sh_cl_ddr_awready) {
        next_aw_cap_      = true;
        next_aw_id_       = dut->cl_sh_ddr_awid;
        next_aw_addr_     = dut->cl_sh_ddr_awaddr & ~63ULL;
        next_aw_wait_cnt_ = 0;
      }
      if (!w_cap_ && dut->cl_sh_ddr_wvalid && dut->sh_cl_ddr_wready) {
        next_w_cap_      = true;
        next_w_wait_cnt_ = 0;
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
        next_b_id_   = next_aw_id_;
        next_aw_cap_ = false;
        next_w_cap_  = false;
        ++outstanding_writes_;
        ++wr_512b_cnt_;
        if (bvalid_delay_cfg_ == 0) {
          next_b_valid_ = true;
        } else {
          next_b_pend_    = true;
          next_b_lat_cnt_ = 1;
        }
      }
    }
  }

  void ApplyPostEdge() {
    r_pend_       = next_r_pend_;
    r_valid_      = next_r_valid_;
    r_id_         = next_r_id_;
    r_addr_       = next_r_addr_;
    r_beats_left_ = next_r_beats_left_;
    r_data_words_ = next_r_words_;
    r_lat_cnt_    = next_r_lat_cnt_;
    ar_wait_cnt_  = next_ar_wait_cnt_;

    b_pend_       = next_b_pend_;
    b_valid_      = next_b_valid_;
    b_id_         = next_b_id_;
    b_lat_cnt_    = next_b_lat_cnt_;
    aw_cap_       = next_aw_cap_;
    aw_id_        = next_aw_id_;
    aw_addr_      = next_aw_addr_;
    w_cap_        = next_w_cap_;
    w_data_words_ = next_w_words_;
    w_strb_       = next_w_strb_;
    aw_wait_cnt_  = next_aw_wait_cnt_;
    w_wait_cnt_   = next_w_wait_cnt_;
  }

  uint64_t rd_512b_cnt() const { return rd_512b_cnt_; }
  uint64_t wr_512b_cnt() const { return wr_512b_cnt_; }
  uint64_t wr_full_line_cnt() const { return wr_full_line_cnt_; }
  uint64_t awlock_violations() const { return awlock_violations_; }
  uint64_t arlock_violations() const { return arlock_violations_; }
  uint64_t arvalid_drop_violations() const { return arvalid_drop_violations_; }
  uint64_t awvalid_drop_violations() const { return awvalid_drop_violations_; }
  uint64_t wvalid_drop_violations() const { return wvalid_drop_violations_; }
  uint64_t flr_done_while_inflight_violations() const { return flr_done_while_inflight_violations_; }
  uint64_t total_axi_proto_violations() const {
    return awlock_violations_ + arlock_violations_ +
           arvalid_drop_violations_ + awvalid_drop_violations_ +
           wvalid_drop_violations_ + flr_done_while_inflight_violations_;
  }
  uint32_t outstanding_reads() const { return outstanding_reads_; }
  uint32_t outstanding_writes() const { return outstanding_writes_; }

 private:
  void LoadLineWords(uint64_t line_addr, std::array<uint32_t, 16>* out_words) const {
    out_words->fill(0);
    auto it = mem_.find(line_addr);
    if (it != mem_.end()) {
      for (int w = 0; w < 16; ++w) {
        uint32_t word = 0;
        for (int b = 0; b < 4; ++b) {
          word |= static_cast<uint32_t>(it->second[w * 4 + b]) << (b * 8);
        }
        (*out_words)[w] = word;
      }
    }
  }

  std::unordered_map<uint64_t, std::array<uint8_t, 64>> mem_;
  uint32_t arready_delay_cfg_ = 0, rvalid_delay_cfg_ = 0;
  uint32_t awready_delay_cfg_ = 0, wready_delay_cfg_ = 0, bvalid_delay_cfg_ = 0;
  bool freeze_all_ = false;

  uint32_t ar_wait_cnt_ = 0, next_ar_wait_cnt_ = 0;
  uint32_t aw_wait_cnt_ = 0, next_aw_wait_cnt_ = 0;
  uint32_t w_wait_cnt_  = 0, next_w_wait_cnt_  = 0;

  bool aw_cap_ = false, next_aw_cap_ = false;
  uint16_t aw_id_ = 0, next_aw_id_ = 0;
  uint64_t aw_addr_ = 0, next_aw_addr_ = 0;
  bool w_cap_ = false, next_w_cap_ = false;
  std::array<uint32_t, 16> w_data_words_{}, next_w_words_{};
  uint64_t w_strb_ = 0, next_w_strb_ = 0;
  bool b_pend_ = false, next_b_pend_ = false;
  uint32_t b_lat_cnt_ = 0, next_b_lat_cnt_ = 0;
  bool b_valid_ = false, next_b_valid_ = false;
  uint16_t b_id_ = 0, next_b_id_ = 0;

  bool r_pend_ = false, next_r_pend_ = false;
  uint32_t r_lat_cnt_ = 0, next_r_lat_cnt_ = 0;
  bool r_valid_ = false, next_r_valid_ = false;
  uint16_t r_id_ = 0, next_r_id_ = 0;
  uint64_t r_addr_ = 0, next_r_addr_ = 0;
  uint8_t  r_beats_left_ = 0, next_r_beats_left_ = 0;
  std::array<uint32_t, 16> r_data_words_{}, next_r_words_{};

  bool prev_arvalid_ = false, prev_arready_ = false;
  uint64_t prev_araddr_ = 0;
  uint16_t prev_arid_ = 0;
  uint8_t  prev_arlen_ = 0, prev_arsize_ = 0;

  bool prev_awvalid_ = false, prev_awready_ = false;
  uint64_t prev_awaddr_ = 0;
  uint16_t prev_awid_ = 0;
  uint8_t  prev_awlen_ = 0, prev_awsize_ = 0;

  bool prev_wvalid_ = false, prev_wready_ = false;
  std::array<uint32_t, 16> prev_wdata_{};
  uint64_t prev_wstrb_ = 0;
  bool prev_wlast_ = false;

  uint32_t outstanding_reads_ = 0;
  uint32_t outstanding_writes_ = 0;

  uint64_t rd_512b_cnt_ = 0;
  uint64_t wr_512b_cnt_ = 0;
  uint64_t wr_full_line_cnt_ = 0;
  uint64_t awlock_violations_ = 0;
  uint64_t arlock_violations_ = 0;
  uint64_t arvalid_drop_violations_ = 0;
  uint64_t awvalid_drop_violations_ = 0;
  uint64_t wvalid_drop_violations_ = 0;
  uint64_t flr_done_while_inflight_violations_ = 0;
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
    ClearPcisInputs();
    hbm_.DriveOutputs(dut_.get());
    dut_->eval();
  }

  void ClearPcisInputs() {
    dut_->sh_cl_dma_pcis_awid = 0;
    dut_->sh_cl_dma_pcis_awaddr = 0;
    dut_->sh_cl_dma_pcis_awlen = 0;
    dut_->sh_cl_dma_pcis_awsize = 6;
    dut_->sh_cl_dma_pcis_awvalid = 0;
    for (int w = 0; w < 16; ++w) dut_->sh_cl_dma_pcis_wdata[w] = 0;
    dut_->sh_cl_dma_pcis_wstrb = 0;
    dut_->sh_cl_dma_pcis_wlast = 0;
    dut_->sh_cl_dma_pcis_wvalid = 0;
    dut_->sh_cl_dma_pcis_bready = 0;
    dut_->sh_cl_dma_pcis_arid = 0;
    dut_->sh_cl_dma_pcis_araddr = 0;
    dut_->sh_cl_dma_pcis_arlen = 0;
    dut_->sh_cl_dma_pcis_arsize = 6;
    dut_->sh_cl_dma_pcis_arvalid = 0;
    dut_->sh_cl_dma_pcis_rready = 0;
  }

  void Tick() {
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
      dut_->ocl_ext_rsp_valid_i = 0;
      dut_->ocl_ext_rsp_rdata_i = 0;
      dut_->ocl_ext_rsp_err_i   = 0;
    }

    hbm_.DriveOutputs(dut_.get());
    dut_->eval();
    hbm_.SamplePreEdge(dut_.get(), check_axi_proto_);

    dut_->clk_main_a0 = 1;
    dut_->eval();
    hbm_.ApplyPostEdge();

    dut_->clk_main_a0 = 0;
    hbm_.DriveOutputs(dut_.get());
    dut_->eval();
    ++cycles_;
  }

  void Reset(int cycles = 12) {
    check_axi_proto_ = false;
    ClearPcisInputs();
    hbm_.ResetProtocolState();
    dut_->rst_main_n = 0;
    dut_->sh_cl_flr_assert = 0;
    for (int i = 0; i < cycles; ++i) Tick();
    dut_->rst_main_n = 1;
    for (int i = 0; i < 6; ++i) Tick();
    check_axi_proto_ = true;
  }

  // Real Host-to-DRAM 512-bit Write via AWS F2 `sh_cl_dma_pcis_*`
  bool PcisWriteLine(uint64_t line_addr, const std::array<uint8_t, 64>& data,
                     uint64_t wstrb = 0xFFFFFFFFFFFFFFFFULL, uint8_t id = 0x15u,
                     uint64_t max_wait = 1000) {
    dut_->sh_cl_dma_pcis_awid    = id & 0x3Fu;
    dut_->sh_cl_dma_pcis_awaddr  = line_addr & ~63ULL;
    dut_->sh_cl_dma_pcis_awlen   = 0;
    dut_->sh_cl_dma_pcis_awsize  = 6;
    dut_->sh_cl_dma_pcis_awvalid = 1;
    for (int w = 0; w < 16; ++w) {
      uint32_t word = 0;
      for (int b = 0; b < 4; ++b) {
        word |= static_cast<uint32_t>(data[w * 4 + b]) << (b * 8);
      }
      dut_->sh_cl_dma_pcis_wdata[w] = word;
    }
    dut_->sh_cl_dma_pcis_wstrb  = wstrb;
    dut_->sh_cl_dma_pcis_wlast  = 1;
    dut_->sh_cl_dma_pcis_wvalid = 1;
    dut_->sh_cl_dma_pcis_bready = 1;

    bool aw_done = false;
    bool w_done  = false;
    for (uint64_t i = 0; i < max_wait; ++i) {
      dut_->eval();
      const bool aw_now = !aw_done && dut_->cl_sh_dma_pcis_awready;
      const bool w_now  = !w_done  && dut_->cl_sh_dma_pcis_wready;
      if (aw_done && w_done && dut_->cl_sh_dma_pcis_bvalid) {
        const bool ok = (dut_->cl_sh_dma_pcis_bresp == kAxiRespOkay) &&
                        (dut_->cl_sh_dma_pcis_bid == (id & 0x3Fu));
        Tick();
        dut_->sh_cl_dma_pcis_bready = 0;
        ++pcis_wr_cnt_;
        return ok;
      }
      Tick();
      if (aw_now) {
        aw_done = true;
        dut_->sh_cl_dma_pcis_awvalid = 0;
      }
      if (w_now) {
        w_done = true;
        dut_->sh_cl_dma_pcis_wvalid = 0;
      }
    }
    ClearPcisInputs();
    return false;
  }

  // Real Host-to-DRAM 512-bit Read via AWS F2 `sh_cl_dma_pcis_*`
  bool PcisReadLine(uint64_t line_addr, std::array<uint8_t, 64>* out,
                    uint8_t id = 0x2Au, uint64_t max_wait = 1000) {
    dut_->sh_cl_dma_pcis_arid    = id & 0x3Fu;
    dut_->sh_cl_dma_pcis_araddr  = line_addr & ~63ULL;
    dut_->sh_cl_dma_pcis_arlen   = 0;
    dut_->sh_cl_dma_pcis_arsize  = 6;
    dut_->sh_cl_dma_pcis_arvalid = 1;
    dut_->sh_cl_dma_pcis_rready  = 1;

    bool ar_done = false;
    for (uint64_t i = 0; i < max_wait; ++i) {
      dut_->eval();
      const bool ar_now = !ar_done && dut_->cl_sh_dma_pcis_arready;
      if (ar_done && dut_->cl_sh_dma_pcis_rvalid) {
        const bool ok = (dut_->cl_sh_dma_pcis_rresp == kAxiRespOkay) &&
                        (dut_->cl_sh_dma_pcis_rid == (id & 0x3Fu)) &&
                        (dut_->cl_sh_dma_pcis_rlast == 1);
        for (int w = 0; w < 16; ++w) {
          const uint32_t word = dut_->cl_sh_dma_pcis_rdata[w];
          for (int b = 0; b < 4; ++b) {
            (*out)[w * 4 + b] = static_cast<uint8_t>((word >> (b * 8)) & 0xFFu);
          }
        }
        Tick();
        dut_->sh_cl_dma_pcis_rready = 0;
        ++pcis_rd_cnt_;
        return ok;
      }
      Tick();
      if (ar_now) {
        ar_done = true;
        dut_->sh_cl_dma_pcis_arvalid = 0;
      }
    }
    ClearPcisInputs();
    return false;
  }

  uint64_t PcisReadU64(uint64_t addr, uint64_t max_wait = 1000) {
    std::array<uint8_t, 64> line{};
    if (!PcisReadLine(addr & ~63ULL, &line, 0x2Au, max_wait)) {
      std::fprintf(stderr, "FATAL: PCIS read timeout at addr 0x%016llx\n",
                   static_cast<unsigned long long>(addr));
      std::exit(2);
    }
    uint64_t v = 0;
    const size_t off = static_cast<size_t>(addr & 63ULL);
    for (int i = 0; i < 8; ++i) {
      v |= static_cast<uint64_t>(line[off + i]) << (i * 8);
    }
    return v;
  }

  bool LoadElfViaPcis(const std::string& path, uint64_t* entry_out, size_t* lines_written = nullptr) {
    ParsedElfLines parsed;
    if (!ParseElf64ToLines(path, &parsed)) return false;
    if (entry_out) *entry_out = parsed.entry;
    uint8_t id = 1;
    for (const auto& kv : parsed.lines) {
      if (!PcisWriteLine(kv.first, kv.second, 0xFFFFFFFFFFFFFFFFULL, id)) {
        std::fprintf(stderr, "ERROR: PCIS ELF write failed at line 0x%016llx\n",
                     static_cast<unsigned long long>(kv.first));
        return false;
      }
      id = static_cast<uint8_t>((id + 1u) & 0x3Fu);
    }
    if (lines_written) *lines_written = parsed.lines.size();
    return true;
  }

  struct OclReadResult {
    uint32_t data;
    uint8_t  resp;
    uint64_t latency_cycles;
  };

  OclReadResult OclRead(uint32_t addr, uint64_t max_wait = 3000) {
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

  OclWriteResult OclWrite(uint32_t addr, uint32_t data, uint8_t strb = 0xFu, uint64_t max_wait = 3000) {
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
  void SetCheckAxiProto(bool en) { check_axi_proto_ = en; }
  Vcl_mosaicrv* dut() { return dut_.get(); }
  Hbm512Axi4Model& hbm() { return hbm_; }
  uint64_t cycles() const { return cycles_; }
  uint64_t pcis_rd_cnt() const { return pcis_rd_cnt_; }
  uint64_t pcis_wr_cnt() const { return pcis_wr_cnt_; }

 private:
  std::unique_ptr<Vcl_mosaicrv> dut_;
  Hbm512Axi4Model hbm_;
  uint64_t cycles_ = 0;
  uint64_t pcis_rd_cnt_ = 0;
  uint64_t pcis_wr_cnt_ = 0;
  bool stall_ext_target_ = false;
  bool check_axi_proto_ = true;
  uint32_t ext_delay_cnt_ = 0;
};

struct IdentityExpect {
  uint32_t git_sha        = EXPECTED_CL_GIT_SHA;
  uint64_t hw_cfg_hash64  =
#ifdef EXPECTED_HW_CFG_HASH64_OVERRIDE
      EXPECTED_HW_CFG_HASH64_OVERRIDE;
#else
      w4_sku_expected::kHwCfgHash64;
#endif
  uint32_t sku_enum_val   = w4_sku_expected::kSkuEnumVal;
  uint32_t sync_pred_sram = EXPECTED_SYNC_PRED_SRAM;
  uint32_t cl_profile_id  = EXPECTED_CL_PROFILE_ID;
  uint32_t cl_profile_tag = EXPECTED_CL_PROFILE_TAG;
};

bool VerifyStrictOclIdentity(F2CosimHarness& sim, const IdentityExpect& exp) {
  const auto r_magic  = sim.OclRead(kRegMagic);
  const auto r_sha    = sim.OclRead(kRegClGitSha);
  const auto r_hlo    = sim.OclRead(kRegHwCfgHashLo);
  const auto r_hhi    = sim.OclRead(kRegHwCfgHashHi);
  const auto r_sku    = sim.OclRead(kRegSkuId);
  const auto r_prod   = sim.OclRead(kRegProductId);
  const auto r_feat   = sim.OclRead(kRegFeatureFlags);
  const auto r_prof   = sim.OclRead(kRegClProfileId);
  const auto r_stat   = sim.OclRead(kRegCoreStatus);
  const auto r_geom0  = sim.OclRead(kRegGeomSummary0);
  const auto r_geom1  = sim.OclRead(kRegGeomSummary1);

  const uint64_t got_hash64 = (static_cast<uint64_t>(r_hhi.data) << 32) |
                               static_cast<uint64_t>(r_hlo.data);

  const uint32_t exp_prod_id =
      (exp.cl_profile_id == 2u) ? 0x57345044u :
      (exp.cl_profile_id == 3u) ? 0x57385044u : 0x57344D50u;
  const uint32_t exp_nc = (exp.cl_profile_id >= 2u) ? 2u : 1u;

  if (r_magic.resp != kAxiRespOkay || r_magic.data != kExpectedMagic) {
    std::fprintf(stderr, "FAIL [IDENTITY]: REG_MAGIC=0x%08x exp=0x%08x resp=%u\n",
                 r_magic.data, kExpectedMagic, r_magic.resp);
    return false;
  }
  if (r_prod.resp != kAxiRespOkay || r_prod.data != exp_prod_id) {
    std::fprintf(stderr, "FAIL [IDENTITY]: REG_PRODUCT_ID=0x%08x exp=0x%08x resp=%u\n",
                 r_prod.data, exp_prod_id, r_prod.resp);
    return false;
  }
  if (r_sha.resp != kAxiRespOkay || r_sha.data == 0u ||
      r_sha.data == kStaleGitSha || r_sha.data != exp.git_sha) {
    std::fprintf(stderr, "FAIL [IDENTITY]: REG_CL_GIT_SHA=0x%08x exp=0x%08x (must be live non-zero & != stale 0x%08x)\n",
                 r_sha.data, exp.git_sha, kStaleGitSha);
    return false;
  }
  if (r_hlo.resp != kAxiRespOkay || r_hhi.resp != kAxiRespOkay ||
      r_hlo.data == kStaleCfgHashLo || got_hash64 != exp.hw_cfg_hash64) {
    std::fprintf(stderr, "FAIL [IDENTITY]: HW_CFG_HASH64=0x%016llx exp=0x%016llx\n",
                 static_cast<unsigned long long>(got_hash64),
                 static_cast<unsigned long long>(exp.hw_cfg_hash64));
    return false;
  }

  const uint32_t sku_lo   = r_sku.data & 0xFu;
  const uint32_t sku_mid  = (r_sku.data >> 12) & 0xFu;
  const uint32_t sku_prof = (r_sku.data >> 16) & 0xFu;
  const uint32_t sku_nc   = (r_sku.data >> 24) & 0xFFu;
  if (r_sku.resp != kAxiRespOkay || sku_lo != exp.sku_enum_val ||
      sku_mid != exp.sku_enum_val || sku_prof != exp.cl_profile_id || sku_nc != exp_nc) {
    std::fprintf(stderr, "FAIL [IDENTITY]: REG_SKU_ID=0x%08x (sku=%u/%u prof=%u nc=%u) exp_sku=%u exp_prof=%u exp_nc=%u\n",
                 r_sku.data, sku_lo, sku_mid, sku_prof, sku_nc, exp.sku_enum_val, exp.cl_profile_id, exp_nc);
    return false;
  }

  if (r_prof.resp != kAxiRespOkay || r_prof.data != exp.cl_profile_tag) {
    std::fprintf(stderr, "FAIL [IDENTITY]: REG_CL_PROFILE_ID=0x%08x exp=0x%08x\n",
                 r_prof.data, exp.cl_profile_tag);
    return false;
  }

  const uint32_t got_sync_pred  = (r_feat.data >> 0) & 1u;
  const uint32_t got_pg16k      = (r_feat.data >> 1) & 1u;
  const uint32_t got_pmlen16    = (r_feat.data >> 2) & 1u;
  const uint32_t got_chimera_vm = (r_feat.data >> 3) & 1u;
  const uint32_t got_hash_match = (r_feat.data >> 11) & 1u;
  const uint32_t got_geom_match = (r_feat.data >> 12) & 1u;
  const uint32_t got_hash_lock  = (r_feat.data >> 13) & 1u;
  const uint32_t got_feat_prof  = (r_feat.data >> 16) & 0xFu;
  const uint32_t got_clk_recipe = (r_feat.data >> 20) & 0xFu;
  const uint32_t got_abi_ver    = (r_feat.data >> 24) & 0xFFu;

  if (got_sync_pred != exp.sync_pred_sram ||
      got_pg16k != w4_sku_expected::kEnablePg16k ||
      got_pmlen16 != w4_sku_expected::kPmmPmlen16En ||
      got_chimera_vm != w4_sku_expected::kEnableChimeraVmFetch ||
      got_hash_match != 1u || got_geom_match != 1u || got_hash_lock != 1u ||
      got_feat_prof != exp.cl_profile_id || got_clk_recipe != 1u || got_abi_ver != 2u) {
    std::fprintf(stderr,
                 "FAIL [IDENTITY]: REG_FEATURE_FLAGS=0x%08x "
                 "(sync_pred=%u exp=%u pg16k=%u pmlen16=%u chimera=%u hash_match=%u geom_match=%u lock=%u prof=%u clk=%u abi=%u)\n",
                 r_feat.data, got_sync_pred, exp.sync_pred_sram, got_pg16k, got_pmlen16,
                 got_chimera_vm, got_hash_match, got_geom_match, got_hash_lock,
                 got_feat_prof, got_clk_recipe, got_abi_ver);
    return false;
  }

  const uint32_t stat_geom_match = (r_stat.data >> 6) & 1u;
  const uint32_t stat_hash_match = (r_stat.data >> 9) & 1u;
  if (stat_geom_match != 1u || stat_hash_match != 1u) {
    std::fprintf(stderr, "FAIL [IDENTITY]: REG_CORE_STATUS=0x%08x (geom_match=%u hash_match=%u)\n",
                 r_stat.data, stat_geom_match, stat_hash_match);
    return false;
  }

  const uint32_t exp_geom0 = (w4_sku_expected::kRobEntries << 16) | w4_sku_expected::kPrfEntries;
  const uint32_t exp_geom1 = (w4_sku_expected::kDecodeWidth << 24) |
                             (w4_sku_expected::kRetireWidth << 16) |
                             (w4_sku_expected::kLqEntries << 8) |
                             w4_sku_expected::kSqEntries;
  if (r_geom0.data != exp_geom0 || r_geom1.data != exp_geom1) {
    std::fprintf(stderr, "FAIL [IDENTITY]: GEOM mismatch got=[0x%08x, 0x%08x] exp=[0x%08x, 0x%08x]\n",
                 r_geom0.data, r_geom1.data, exp_geom0, exp_geom1);
    return false;
  }

  const auto w_scr = sim.OclWrite(kRegScratch, 0xA5A55A5Au);
  const auto r_scr = sim.OclRead(kRegScratch);
  if (w_scr.resp != kAxiRespOkay || r_scr.data != 0xA5A55A5Au) {
    std::fprintf(stderr, "FAIL [IDENTITY]: REG_SCRATCH mismatch (0x%08x)\n", r_scr.data);
    return false;
  }

  std::printf("[PASS 1/5] Strict OCL Identity: PROFILE=%s(0x%08X) GIT_SHA=0x%08X HW_CFG_HASH=0x%016llX "
              "SKU_ID=0x%08X SYNC_PRED_SRAM=%u cfg_hash_match=1 geom_sku_match=1 GEOM=W%u/ROB%u/PRF%u/LQ%u/SQ%u\n",
              w4_sku_expected::kSkuName, r_prof.data, r_sha.data,
              static_cast<unsigned long long>(got_hash64),
              r_sku.data, got_sync_pred,
              w4_sku_expected::kDecodeWidth, w4_sku_expected::kRobEntries,
              w4_sku_expected::kPrfEntries, w4_sku_expected::kLqEntries, w4_sku_expected::kSqEntries);
  return true;
}

bool TestInFlightPcieFlr(F2CosimHarness& sim, const std::string& elf_path) {
  // 2a) Idle FLR baseline
  const uint32_t flr_before = sim.OclRead(kRegFlrCount).data & 0xFFFFu;
  sim.dut()->sh_cl_flr_assert = 1;
  bool flr_done = false;
  uint64_t idle_flr_cyc = 0;
  for (int i = 0; i < 32; ++i) {
    sim.Tick();
    if (sim.dut()->cl_sh_flr_done) {
      flr_done = true;
      idle_flr_cyc = i + 1;
      break;
    }
  }
  sim.dut()->sh_cl_flr_assert = 0;
  for (int i = 0; i < 4; ++i) sim.Tick();
  if (!flr_done) {
    std::fprintf(stderr, "FAIL [FLR]: idle cl_sh_flr_done did not assert\n");
    return false;
  }

  // 2b) IN-FLIGHT STALLED 512-BIT AXI4 FLR DRAIN TEST:
  // Load ELF via PCIS first, then turn on stalled DDR delays, launch core +
  // concurrent PCIS 512b write so BOTH a 512-bit DDR Read AND a 512-bit DDR
  // Write are simultaneously in-flight with delayed ready/valid, then assert FLR!
  uint64_t entry_pc = 0;
  if (!sim.LoadElfViaPcis(elf_path, &entry_pc)) return false;

  // Enable heavy DDR stalls: arready=10, rvalid=14, awready=8, wready=6, bvalid=12
  sim.hbm().SetDelays(10, 14, 8, 6, 12);

  // Release core so it issues 512-bit DDR instruction fetch reads
  if (EXPECTED_CL_PROFILE_ID >= 2u) {
    sim.OclWrite(kRegPodCtrl, 0x00004070u); // core_en=2'b01 for single-hart boot selftest
  }
  const uint32_t ctrl_run = (1u << 0) | (1u << 2) | (1u << 3) | (1u << 4);
  sim.OclWrite(kRegCoreCtrl, ctrl_run);

  // Also kick off a concurrent host PCIS 512b write to scratch line 0x8003_0000
  sim.dut()->sh_cl_dma_pcis_awid    = 0x11u;
  sim.dut()->sh_cl_dma_pcis_awaddr  = 0x80030000ULL;
  sim.dut()->sh_cl_dma_pcis_awlen   = 0;
  sim.dut()->sh_cl_dma_pcis_awsize  = 6;
  sim.dut()->sh_cl_dma_pcis_awvalid = 1;
  for (int w = 0; w < 16; ++w) sim.dut()->sh_cl_dma_pcis_wdata[w] = 0xF1F20000u + w;
  sim.dut()->sh_cl_dma_pcis_wstrb   = 0xFFFFFFFFFFFFFFFFULL;
  sim.dut()->sh_cl_dma_pcis_wlast   = 1;
  sim.dut()->sh_cl_dma_pcis_wvalid  = 1;
  sim.dut()->sh_cl_dma_pcis_bready  = 1;

  bool pcis_aw_done = false;
  bool pcis_w_done  = false;
  bool pcis_b_done  = false;
  bool both_inflight_seen = false;

  for (int i = 0; i < 400; ++i) {
    sim.dut()->eval();
    const bool aw_now = !pcis_aw_done && sim.dut()->cl_sh_dma_pcis_awready;
    const bool w_now  = !pcis_w_done  && sim.dut()->cl_sh_dma_pcis_wready;
    const bool b_now  = !pcis_b_done  && sim.dut()->cl_sh_dma_pcis_bvalid;
    const bool rd_inflight = (sim.dut()->cl_sh_ddr_arvalid != 0) || (sim.hbm().outstanding_reads() > 0);
    const bool wr_inflight = (sim.dut()->cl_sh_ddr_awvalid != 0) || (sim.dut()->cl_sh_ddr_wvalid != 0) ||
                             (sim.hbm().outstanding_writes() > 0);

    if (rd_inflight && wr_inflight) {
      both_inflight_seen = true;
      break;
    }

    sim.Tick();
    if (aw_now) { pcis_aw_done = true; sim.dut()->sh_cl_dma_pcis_awvalid = 0; }
    if (w_now)  { pcis_w_done  = true; sim.dut()->sh_cl_dma_pcis_wvalid  = 0; }
    if (b_now)  { pcis_b_done  = true; sim.dut()->sh_cl_dma_pcis_bready  = 0; }
  }

  if (!both_inflight_seen) {
    std::fprintf(stderr, "FAIL [FLR]: could not establish simultaneous in-flight 512b RD & WR before FLR!\n");
    return false;
  }

  // Assert sh_cl_flr_assert RIGHT WHILE BOTH 512b RD & WR ARE IN-FLIGHT & STALLED!
  sim.dut()->sh_cl_flr_assert = 1;
  bool inflight_flr_done = false;
  uint64_t inflight_flr_cyc = 0;
  for (int i = 0; i < 200; ++i) {
    sim.dut()->eval();
    const bool aw_now = !pcis_aw_done && sim.dut()->cl_sh_dma_pcis_awready;
    const bool w_now  = !pcis_w_done  && sim.dut()->cl_sh_dma_pcis_wready;
    const bool b_now  = !pcis_b_done  && sim.dut()->cl_sh_dma_pcis_bvalid;
    sim.Tick();
    if (aw_now) { pcis_aw_done = true; sim.dut()->sh_cl_dma_pcis_awvalid = 0; }
    if (w_now)  { pcis_w_done  = true; sim.dut()->sh_cl_dma_pcis_wvalid  = 0; }
    if (b_now)  { pcis_b_done  = true; sim.dut()->sh_cl_dma_pcis_bready  = 0; }
    if (sim.dut()->cl_sh_flr_done) {
      inflight_flr_done = true;
      inflight_flr_cyc = i + 1;
      break;
    }
  }
  sim.dut()->sh_cl_flr_assert = 0;
  sim.ClearPcisInputs();
  for (int i = 0; i < 6; ++i) sim.Tick();
  sim.hbm().SetDelays(0, 0, 0, 0, 0);

  const uint32_t flr_reg_after = sim.OclRead(kRegFlrCount).data;
  const uint32_t flr_cnt_after = flr_reg_after & 0xFFFFu;
  const uint32_t flr_abt_after = (flr_reg_after >> 16) & 0xFFFFu;
  const uint32_t core_ctrl_post = sim.OclRead(kRegCoreCtrl).data;
  const uint32_t core_stat_post = sim.OclRead(kRegCoreStatus).data;

  if (!inflight_flr_done || flr_cnt_after != flr_before + 2u || flr_abt_after != 0u) {
    std::fprintf(stderr, "FAIL [FLR]: in-flight FLR drain failed (done=%d cyc=%llu cnt=%u abort=%u)\n",
                 inflight_flr_done ? 1 : 0, static_cast<unsigned long long>(inflight_flr_cyc),
                 flr_cnt_after, flr_abt_after);
    return false;
  }
  if ((core_ctrl_post & 1u) != 0u || ((core_stat_post >> 16) & 0xFFFFu) != 0u) {
    std::fprintf(stderr, "FAIL [FLR]: post-FLR state dirty (ctrl=0x%08x status=0x%08x)\n",
                 core_ctrl_post, core_stat_post);
    return false;
  }
  if (sim.hbm().total_axi_proto_violations() != 0) {
    std::fprintf(stderr,
                 "FAIL [FLR]: AMBA AXI4 protocol violations during in-flight FLR! "
                 "ar_drop=%llu aw_drop=%llu w_drop=%llu flr_early=%llu awlock=%llu arlock=%llu\n",
                 static_cast<unsigned long long>(sim.hbm().arvalid_drop_violations()),
                 static_cast<unsigned long long>(sim.hbm().awvalid_drop_violations()),
                 static_cast<unsigned long long>(sim.hbm().wvalid_drop_violations()),
                 static_cast<unsigned long long>(sim.hbm().flr_done_while_inflight_violations()),
                 static_cast<unsigned long long>(sim.hbm().awlock_violations()),
                 static_cast<unsigned long long>(sim.hbm().arlock_violations()));
    return false;
  }

  // 2c) WEDGED-SLAVE BOUNDED FLR ABORT TEST:
  // Freeze DDR slave completely during an active PCIS read, assert FLR, verify
  // bounded FLR timeout (`FLR_DRAIN_TIMEOUT_CYCLES = 512`) triggers clean abort
  // escalation + `cl_sh_flr_done` without hanging PCIe FLR!
  sim.hbm().SetFreezeAll(true);
  sim.dut()->sh_cl_dma_pcis_arid    = 0x07u;
  sim.dut()->sh_cl_dma_pcis_araddr  = 0x80030040ULL;
  sim.dut()->sh_cl_dma_pcis_arlen   = 0;
  sim.dut()->sh_cl_dma_pcis_arsize  = 6;
  sim.dut()->sh_cl_dma_pcis_arvalid = 1;
  sim.dut()->sh_cl_dma_pcis_rready  = 1;
  for (int i = 0; i < 4; ++i) {
    sim.dut()->eval();
    const bool ar_now = (sim.dut()->cl_sh_dma_pcis_arready != 0);
    sim.Tick();
    if (ar_now) sim.dut()->sh_cl_dma_pcis_arvalid = 0;
  }
  sim.dut()->sh_cl_flr_assert = 1;
  bool wedged_flr_done = false;
  uint64_t wedged_flr_cyc = 0;
  for (int i = 0; i < 600; ++i) {
    sim.Tick();
    if (sim.dut()->cl_sh_flr_done) {
      wedged_flr_done = true;
      wedged_flr_cyc = i + 1;
      break;
    }
  }
  sim.dut()->sh_cl_flr_assert = 0;
  sim.ClearPcisInputs();
  sim.hbm().SetFreezeAll(false);
  for (int i = 0; i < 4; ++i) sim.Tick();
  const uint32_t wedged_abt = (sim.OclRead(kRegFlrCount).data >> 16) & 0xFFFFu;
  if (!wedged_flr_done || wedged_abt != 1u || wedged_flr_cyc < 512 || wedged_flr_cyc > 530) {
    std::fprintf(stderr, "FAIL [FLR]: wedged-slave bounded abort failed (done=%d cyc=%llu abt=%u)\n",
                 wedged_flr_done ? 1 : 0, static_cast<unsigned long long>(wedged_flr_cyc), wedged_abt);
    return false;
  }

  // Cleanly resync memory model after synthetic wedged-slave test
  sim.Reset();

  std::printf("[PASS 2/5] PCIe FLR (Idle + In-Flight Stalled 512b RD&WR + Wedged Abort): "
              "idle=%llu cyc, inflight_drain=%llu cyc (0 AXI4 A3.2.1 viol, 0 early done), "
              "wedged_abort=%llu cyc (flr_abort_cnt=%u)\n",
              static_cast<unsigned long long>(idle_flr_cyc),
              static_cast<unsigned long long>(inflight_flr_cyc),
              static_cast<unsigned long long>(wedged_flr_cyc),
              wedged_abt);
  return true;
}

bool TestProgrammableWatchdogRange(F2CosimHarness& sim) {
  // 3a) Positive control: healthy downstream target replies in 3 cycles with OKAY
  sim.SetStallExtTarget(false);
  const auto ext_ok = sim.OclRead(0x0100u);
  const auto cnt_ok = sim.OclRead(kRegWdgTimeoutCnt);
  if (ext_ok.resp != kAxiRespOkay || ext_ok.data != (0x13572468u ^ 0x0100u) || cnt_ok.data != 0u) {
    std::fprintf(stderr, "FAIL [WDG]: healthy downstream OCL failed (resp=%u data=0x%08x cnt=%u)\n",
                 ext_ok.resp, ext_ok.data, cnt_ok.data);
    return false;
  }

  // Verify RO max clamp advertisement in REG_WDG_CFG[31:16] == 1984
  const uint32_t cfg_init = sim.OclRead(kRegWdgCfg).data;
  if (((cfg_init >> 16) & 0xFFFFu) != kWdgMaxCycles || (cfg_init & 0xFFFFu) != 256u) {
    std::fprintf(stderr, "FAIL [WDG]: initial REG_WDG_CFG=0x%08x (exp max=%u cur=256)\n",
                 cfg_init, kWdgMaxCycles);
    return false;
  }

  struct WdgCase {
    uint32_t req_cyc;
    uint32_t exp_eff_cyc;
    bool     expect_clamp;
    uint32_t rd_addr;
    uint32_t wr_addr;
  };
  const std::vector<WdgCase> cases = {
      {64u,   64u,           false, 0x0110u, 0x0114u},
      {256u,  256u,          false, 0x0120u, 0x0124u},
      {512u,  512u,          false, 0x0130u, 0x0134u},
      {4096u, kWdgMaxCycles, true,  0x0140u, 0x0144u}, // >2000 cyc MUST clamp to 1984 (<8 us @ 250 MHz)!
      {2u,    kWdgMinCycles, true,  0x0150u, 0x0154u}, // <8 cyc MUST clamp to 8!
  };

  sim.SetStallExtTarget(true);
  uint32_t exp_timeouts = 0;
  uint32_t exp_clamps   = 0;

  for (const auto& tc : cases) {
    const auto w_cfg = sim.OclWrite(kRegWdgCfg, tc.req_cyc);
    const auto r_cfg = sim.OclRead(kRegWdgCfg);
    if (tc.expect_clamp) ++exp_clamps;
    const uint32_t eff = r_cfg.data & 0xFFFFu;
    const uint32_t clamp_cnt = sim.OclRead(kRegWdgClampCnt).data;
    if (w_cfg.resp != kAxiRespOkay || eff != tc.exp_eff_cyc || clamp_cnt != exp_clamps) {
      std::fprintf(stderr, "FAIL [WDG]: req=%u got_eff=%u exp_eff=%u clamp_cnt=%u exp_clamps=%u\n",
                   tc.req_cyc, eff, tc.exp_eff_cyc, clamp_cnt, exp_clamps);
      return false;
    }

    const auto neg_rd = sim.OclRead(tc.rd_addr, eff + 64u);
    const auto neg_wr = sim.OclWrite(tc.wr_addr, 0xCAFEBABEu, 0xFu, eff + 64u);
    exp_timeouts += 2u;

    const auto cnt_now   = sim.OclRead(kRegWdgTimeoutCnt);
    const auto last_addr = sim.OclRead(kRegWdgLastAddr);
    const auto post_mag  = sim.OclRead(kRegMagic);

    // Exact cycle-accurate latency check: eff + 1 cycle (AR/AW accept + eff wait cycles)
    if (neg_rd.resp != kAxiRespSlverr || neg_rd.data != kWdgErrRdata ||
        neg_wr.resp != kAxiRespSlverr ||
        neg_rd.latency_cycles != eff + 1u || neg_wr.latency_cycles != eff + 1u) {
      std::fprintf(stderr,
                   "FAIL [WDG]: req=%u eff=%u rd=(resp=%u data=0x%08x lat=%llu) wr=(resp=%u lat=%llu)\n",
                   tc.req_cyc, eff, neg_rd.resp, neg_rd.data,
                   static_cast<unsigned long long>(neg_rd.latency_cycles),
                   neg_wr.resp, static_cast<unsigned long long>(neg_wr.latency_cycles));
      return false;
    }
    const double us_250mhz = static_cast<double>(neg_rd.latency_cycles) / 250.0;
    if (us_250mhz >= 8.0) {
      std::fprintf(stderr, "FAIL [WDG]: latency %.3f us @ 250 MHz >= 8.0 us AWS F2 limit!\n", us_250mhz);
      return false;
    }
    if (cnt_now.data != exp_timeouts || last_addr.data != tc.wr_addr || post_mag.data != kExpectedMagic) {
      std::fprintf(stderr, "FAIL [WDG]: telemetry mismatch cnt=%u/%u addr=0x%08x/0x%08x magic=0x%08x\n",
                   cnt_now.data, exp_timeouts, last_addr.data, tc.wr_addr, post_mag.data);
      return false;
    }
  }

  // Restore default 256-cycle watchdog & confirm healthy downstream again
  sim.OclWrite(kRegWdgCfg, 256u);
  sim.SetStallExtTarget(false);
  const auto ext_rec = sim.OclRead(0x0160u);
  if (ext_rec.resp != kAxiRespOkay || ext_rec.data != (0x13572468u ^ 0x0160u)) {
    std::fprintf(stderr, "FAIL [WDG]: post-range healthy recovery failed\n");
    return false;
  }

  std::printf("[PASS 3/5] Programmable OCL <8 us Watchdog Range & Clamp: "
              "64->65 cyc, 256->257 cyc, 512->513 cyc, 4096->clamped 1984 (1985 cyc = 7.940 us @250MHz < 8 us), "
              "2->clamped 8 (9 cyc); timeouts=%u clamps=%u bus healthy!\n",
              exp_timeouts, exp_clamps);
  return true;
}

bool TestSoftResetAndPcisCoherence(F2CosimHarness& sim) {
  // Wave 24 P0-20: Verify (a) live PCIS read drains dirty WB-L1D line & sets
  // cl_status_o[13], (b) live PCIS write snoops/invalidates core WB-L1D + AXI4
  // bridge so spinning core observes new value immediately, and (c) mid-burst
  // OCL soft-reset / stop flushes dirty WB-L1D cleanly and resets demux+bridge
  // without wedging wr_route_active_q / WR_COLLECT!
  sim.Reset();
  sim.hbm().ClearMemory();

  constexpr uint64_t kDirtyAddr   = 0x80020000ULL;
  constexpr uint64_t kReadyAddr   = 0x80020040ULL;
  constexpr uint64_t kMboxAddr    = 0x80020080ULL;
  constexpr uint64_t kAckAddr     = 0x800200C0ULL;
  constexpr uint64_t kConstBase   = 0x80020100ULL;
  constexpr uint64_t kDirtyMagic  = 0xCAFEF20011223344ULL;
  constexpr uint64_t kHostMsg     = 0xDEADBEEF55AA9988ULL;
  constexpr uint64_t kAckMagic    = 0xA1B2C3D4E5F60718ULL;

  // Preload constants at 0x8002_0100..0x8002_0117 via PCIS
  {
    std::array<uint8_t, 64> cline{};
    auto put64 = [&](size_t off, uint64_t v) {
      for (int i = 0; i < 8; ++i) cline[off + i] = static_cast<uint8_t>((v >> (i * 8)) & 0xFFULL);
    };
    put64(0,  kDirtyMagic);
    put64(8,  kHostMsg);
    put64(16, kAckMagic);
    if (!sim.PcisWriteLine(kConstBase, cline, 0xFFFFFFFFFFFFFFFFULL, 0x10u)) {
      std::fprintf(stderr, "FAIL [P0-20]: PCIS write const line failed\n");
      return false;
    }
  }

  // Self-contained RV64 program at 0x8000_0000:
  //   x5 = 0x0000_0000_8002_0000 (unsigned via addi+slli+lui+add)
  //   dirty write kDirtyMagic -> [0x8002_0000], 1 -> [0x8002_0040]
  //   spin reading [0x8002_0080] until == kHostMsg
  //   dirty write kAckMagic -> [0x8002_00C0]
  //   continuous 64B-strided write burst loop across 0x8002_1000..0x8002_8FC0
  const std::vector<uint32_t> prog = {
      0x00100293u, // addi x5, x0, 1
      0x01f29293u, // slli x5, x5, 31          (x5 = 0x8000_0000)
      0x00020737u, // lui  x14, 0x20           (x14 = 0x2_0000)
      0x00e282b3u, // add  x5, x5, x14         (x5 = 0x8002_0000)
      0x1002b303u, // ld   x6, 0x100(x5)       (kDirtyMagic)
      0x0062b023u, // sd   x6, 0x0(x5)         (dirty WB-L1D write)
      0x00100393u, // addi x7, x0, 1
      0x0472b023u, // sd   x7, 0x40(x5)        (ready_flag = 1, dirty WB-L1D)
      0x1082b403u, // ld   x8, 0x108(x5)       (kHostMsg)
      0x1102b483u, // ld   x9, 0x110(x5)       (kAckMagic)
      0x0802b503u, // spin: ld x10, 0x80(x5)   (poll host_mbox from L1D)
      0xfe851ee3u, // bne  x10, x8, spin (-4)
      0x0c92b023u, // sd   x9, 0xC0(x5)        (ack_addr = kAckMagic, dirty WB-L1D)
      0x000027b7u, // lui  x15, 0x2            (x15 = 0x2000 = 8 KiB way-stride -> set 0!)
      0x00f285b3u, // add  x11, x5, x15        (0x8002_2000)
      0x00022737u, // lui  x14, 0x22           (16 conflicting ways in set 0 -> instant DDR WB bursts!)
      0x00e28633u, // add  x12, x5, x14        (0x8004_2000)
      0x00058693u, // reset_ptr: addi x13, x11, 0
      0x0096b023u, // burst: sd x9, 0(x13)
      0x00f686b3u, // add  x13, x13, x15       (stride 0x2000)
      0xfec6ece3u, // bltu x13, x12, burst (-8)
      0xff1ff06fu, // jal  x0, reset_ptr (-16)
  };
  for (size_t base = 0; base < prog.size(); base += 16) {
    std::array<uint8_t, 64> line{};
    for (size_t j = 0; j < 16 && (base + j) < prog.size(); ++j) {
      const uint32_t w = prog[base + j];
      for (int b = 0; b < 4; ++b) line[j * 4 + b] = static_cast<uint8_t>((w >> (b * 8)) & 0xFFu);
    }
    if (!sim.PcisWriteLine(0x80000000ULL + base * 4ULL, line, 0xFFFFFFFFFFFFFFFFULL, 0x11u)) {
      std::fprintf(stderr, "FAIL [P0-20]: PCIS write prog failed\n");
      return false;
    }
  }

  // Start core with cache_en=1 (single-hart core_en=2'b01 when running on Pod profile)
  if (EXPECTED_CL_PROFILE_ID >= 2u) {
    sim.OclWrite(kRegPodCtrl, 0x00004070u); // core_en=2'b01, l0_en=1, donor_en=1, coop_ack=1
  }
  if (EXPECTED_CL_PROFILE_ID >= 2u) {
    sim.OclWrite(kRegPodCtrl, 0x00004070u); // core_en=2'b01 for single-hart boot selftest
  }
  const uint32_t ctrl_run = (1u << 0) | (1u << 2) | (1u << 3) | (1u << 4);
  sim.OclWrite(kRegCoreCtrl, ctrl_run);

  // 6a) Poll kReadyAddr via live PCIS read while core_run=1 && cache_en=1!
  bool saw_ready = false;
  for (int poll = 0; poll < 80; ++poll) {
    for (int t = 0; t < 32; ++t) sim.Tick();
    if (sim.PcisReadU64(kReadyAddr) == 1ULL) {
      saw_ready = true;
      break;
    }
  }
  const uint32_t cl_stat_live = sim.dut()->cl_status_o;
  const uint64_t dirty_got    = sim.PcisReadU64(kDirtyAddr);
  if (!saw_ready || dirty_got != kDirtyMagic || ((cl_stat_live >> 13) & 1u) != 1u) {
    std::fprintf(stderr,
                 "FAIL [P0-20 6a]: live PCIS dirty WB-L1D readback failed (ready=%d dirty=0x%016llx exp=0x%016llx cl_stat=0x%08x)\n",
                 saw_ready ? 1 : 0, static_cast<unsigned long long>(dirty_got),
                 static_cast<unsigned long long>(kDirtyMagic), cl_stat_live);
    return false;
  }

  // 6b) Live PCIS write to kMboxAddr while core is spinning reading it from L1D!
  {
    std::array<uint8_t, 64> mline{};
    for (int i = 0; i < 8; ++i) mline[i] = static_cast<uint8_t>((kHostMsg >> (i * 8)) & 0xFFULL);
    if (!sim.PcisWriteLine(kMboxAddr, mline, 0xFFULL, 0x12u)) {
      std::fprintf(stderr, "FAIL [P0-20 6b]: live PCIS write to kMboxAddr failed\n");
      return false;
    }
  }

  // Wait until core sees kHostMsg, writes kAckMagic (dirty), AND begins DDR write bursts!
  const uint64_t wr_before_burst = sim.hbm().wr_512b_cnt();
  sim.hbm().SetDelays(2, 2, 4, 4, 6);
  bool saw_burst_active = false;
  for (int cyc = 0; cyc < 80000; ++cyc) {
    sim.Tick();
    if ((sim.hbm().wr_512b_cnt() >= wr_before_burst + 4ULL) &&
        (sim.dut()->cl_sh_ddr_awvalid || sim.dut()->cl_sh_ddr_wvalid ||
         sim.hbm().outstanding_writes() > 0)) {
      saw_burst_active = true;
      break;
    }
  }
  if (!saw_burst_active) {
    const uint32_t pc_lo = sim.OclRead(kRegArchPcLo).data;
    const uint32_t commits = sim.OclRead(kRegCommitCtr).data;
    std::fprintf(stderr,
                 "FAIL [P0-20 6b/6c]: core did not observe live PCIS write or enter write bursts "
                 "(wr=%llu->%llu pc=0x%08x commits=%u mbox_hbm=0x%016llx ack_hbm=0x%016llx)\n",
                 static_cast<unsigned long long>(wr_before_burst),
                 static_cast<unsigned long long>(sim.hbm().wr_512b_cnt()),
                 pc_lo, commits,
                 static_cast<unsigned long long>(sim.hbm().ReadU64(kMboxAddr)),
                 static_cast<unsigned long long>(sim.hbm().ReadU64(kAckAddr)));
    return false;
  }

  // 6c) Assert OCL soft-reset + stop RIGHT MID-BURST!
  //     (core_run=0, core_soft_rst=1, cache_en=1)
  const uint32_t ctrl_soft_rst = (1u << 1) | (1u << 2) | (1u << 3) | (1u << 4);
  sim.OclWrite(kRegCoreCtrl, ctrl_soft_rst);

  // Immediately read kAckAddr via PCIS (tests PCIS holdoff during srst_busy_c + full 32KiB dirty L1D drain!)
  const uint64_t ack_after_srst = sim.PcisReadU64(kAckAddr, 25000);
  sim.hbm().SetDelays(0, 0, 0, 0, 0);

  // Verify quiesce completed cleanly & zero AXI4 violations
  bool quiesced = false;
  for (int i = 0; i < 512; ++i) {
    sim.Tick();
    const uint32_t st = sim.dut()->cl_status_o;
    if (((st >> 14) & 1u) == 0u && ((st >> 16) & 0xFFFFu) == 0u) {
      quiesced = true;
      break;
    }
  }
  if (!quiesced || ack_after_srst != kAckMagic || sim.hbm().total_axi_proto_violations() != 0) {
    std::fprintf(stderr,
                 "FAIL [P0-20 6c]: mid-burst OCL soft-reset failed (quiesced=%d ack=0x%016llx exp=0x%016llx viol=%llu stat=0x%08x)\n",
                 quiesced ? 1 : 0, static_cast<unsigned long long>(ack_after_srst),
                 static_cast<unsigned long long>(kAckMagic),
                 static_cast<unsigned long long>(sim.hbm().total_axi_proto_violations()),
                 sim.dut()->cl_status_o);
    return false;
  }

  // Verify clean restart after mid-burst soft-reset (proves wr_route_active_q & WR_COLLECT not wedged!)
  {
    std::array<uint8_t, 64> zline{};
    if (!sim.PcisWriteLine(kDirtyAddr, zline, 0xFFFFFFFFFFFFFFFFULL, 0x13u) ||
        !sim.PcisWriteLine(kReadyAddr, zline, 0xFFFFFFFFFFFFFFFFULL, 0x14u) ||
        !sim.PcisWriteLine(kMboxAddr,  zline, 0xFFFFFFFFFFFFFFFFULL, 0x15u) ||
        !sim.PcisWriteLine(kAckAddr,   zline, 0xFFFFFFFFFFFFFFFFULL, 0x16u)) {
      std::fprintf(stderr, "FAIL [P0-20 6c]: post-srst PCIS zero failed\n");
      return false;
    }
  }
  sim.OclWrite(kRegCoreCtrl, ctrl_run);
  bool restarted = false;
  for (int poll = 0; poll < 80; ++poll) {
    for (int t = 0; t < 32; ++t) sim.Tick();
    if (sim.PcisReadU64(kReadyAddr) == 1ULL && sim.PcisReadU64(kDirtyAddr) == kDirtyMagic) {
      restarted = true;
      break;
    }
  }
  if (!restarted || sim.hbm().total_axi_proto_violations() != 0) {
    std::fprintf(stderr, "FAIL [P0-20 6c]: post-soft-reset restart wedged! restarted=%d viol=%llu\n",
                 restarted ? 1 : 0,
                 static_cast<unsigned long long>(sim.hbm().total_axi_proto_violations()));
    return false;
  }

  std::printf("[PASS 6/6] OCL Mid-Burst Soft-Reset Quiesce & Live PCIS Coherence: "
              "dirty_read=0x%016llX pcis_wr_snoop_ack=0x%016llX post_srst_restart=OK pcis_coh_warn=1 AXI_VIOL=0\n",
              static_cast<unsigned long long>(dirty_got),
              static_cast<unsigned long long>(ack_after_srst));
  return true;
}

bool TestPodTriModeOclAndFaultRecovery(F2CosimHarness& sim) {
  // Wave 25 Track C: Full AWS F2 OCL + 512-bit PCIS DMA Tri-Mode Pod Verification
  // (`CL_PROFILE_ID = 2` "W4PD" / `CL_PROFILE_ID = 3` "W8PD"):
  //   1. SPLIT (2xW2 / 2xW4): both slices run unthrottled concurrently via PCIS-loaded RV64IM code.
  //   2. SPLIT -> FUSED (1xW4 / 1xW8): runtime OCL transition, unified 2-bank Tile-L0 hits,
  //      and physical Core-1 donor execution (`REG_POD_C1_DONOR_CNT > 0` once donor port active).
  //   3. FUSED -> LOCKSTEP (D=2 MR-S-DCLS): runtime OCL transition with 0 lost dirty stores,
  //      followed by live Slice-1 store-data fault injection (`REG_POD_ESCAPED_ST == 0`!)
  //      and clean PCIe FLR recovery.
  sim.Reset();
  sim.hbm().ClearMemory();

  constexpr uint64_t kPodDataBase  = 0x80050000ULL;
  constexpr uint64_t kPodH1Base    = 0x80050400ULL;
  constexpr uint64_t kLockFlagAddr = 0x80050080ULL;
  constexpr uint64_t kL0BankA      = 0x80051000ULL;
  constexpr uint64_t kL0BankB      = 0x80051040ULL;

  // Seed L0 Bank 0 & Bank 1 5-way conflict-rescue lines via 512-bit Host PCIS DMA
  const uint32_t kStrideShift = (EXPECTED_CL_PROFILE_ID == 3u) ? 12u : 11u;
  const uint64_t kWayStride   = 1ULL << kStrideShift;
  {
    std::array<uint8_t, 64> line_a{}, line_b{};
    const uint64_t va = 0x0000000000000005ULL;
    const uint64_t vb = 0x000000000000000BULL;
    for (int i = 0; i < 8; ++i) {
      line_a[i] = static_cast<uint8_t>((va >> (i * 8)) & 0xFFULL);
      line_b[i] = static_cast<uint8_t>((vb >> (i * 8)) & 0xFFULL);
    }
    for (uint64_t w = 0; w < 5; ++w) {
      if (!sim.PcisWriteLine(kL0BankA + w * kWayStride, line_a, 0xFFFFFFFFFFFFFFFFULL, 0x18u) ||
          !sim.PcisWriteLine(kL0BankB + w * kWayStride, line_b, 0xFFFFFFFFFFFFFFFFULL, 0x19u)) {
        std::fprintf(stderr, "FAIL [POD-F2]: PCIS seed write failed\n");
        return false;
      }
    }
  }

  // 4-chain ILP RV64IM loop exercising ALU, Shift, MUL, 5-way L1D-conflict / Dual-Bank L0 Loads & Stores
  const uint32_t insn_slli_way = (kStrideShift << 20) | (24u << 15) | (1u << 12) | (24u << 7) | 0x13u;
  const std::vector<uint32_t> prog = {
      0x00100293u,   // +0:   addi  x5, x0, 1
      0x01f29293u,   // +4:   slli  x5, x5, 31        (x5 = 0x8000_0000)
      0x00050737u,   // +8:   lui   x14, 0x50         (x14 = 0x0005_0000)
      0x00e282b3u,   // +12:  add   x5, x5, x14       (x5 = 0x8005_0000)
      0x0802b583u,   // +16:  ld    x11, 0x80(x5)     (lockstep_flag)
      0x00000513u,   // +20:  addi  x10, x0, 0
      0x00059663u,   // +24:  bne   x11, x0, +12      (skip mhartid in lockstep)
      0xf1402573u,   // +28:  csrrs x10, mhartid, x0
      0x00a51513u,   // +32:  slli  x10, x10, 10      (hart1 -> +0x400)
      0x00a28333u,   // +36:  add   x6, x5, x10       (store_base)
      0x000017b7u,   // +40:  lui   x15, 0x1
      0x00f283b3u,   // +44:  add   x7, x5, x15       (0x8005_1000)
      0x01100813u,   // +48:  addi  x16, x0, 17
      0x02300893u,   // +52:  addi  x17, x0, 35
      0x03500913u,   // +56:  addi  x18, x0, 53
      0x04700993u,   // +60:  addi  x19, x0, 71
      0x00300a13u,   // +64:  addi  x20, x0, 3
      0x00000a93u,   // +68:  addi  x21, x0, 0
      0x00000b13u,   // +72:  addi  x22, x0, 0        (step_idx = 0..9)
      0x00a00b93u,   // +76:  addi  x23, x0, 10       (5 ways x 2 banks -> 5-way L1D conflict rescue in Tile-L0!)
      0x001b5c13u,   // +80:  loop: srli x24, x22, 1
      insn_slli_way, // +84:  slli  x24, x24, kStrideShift
      0x001bfc93u,   // +88:  andi  x25, x22, 1
      0x006c9c93u,   // +92:  slli  x25, x25, 6       (+0x00 or +0x40 bank)
      0x019c0c33u,   // +96:  add   x24, x24, x25
      0x01838c33u,   // +100: add   x24, x7, x24
      0x000c3603u,   // +104: ld    x12, 0x0(x24)
      0x008c3683u,   // +108: ld    x13, 0x8(x24)
      0x00c80833u,   // +112: add   x16, x16, x12
      0x00d888b3u,   // +116: add   x17, x17, x13
      0x03490933u,   // +120: mul   x18, x18, x20
      0x0159c9b3u,   // +124: xor   x19, x19, x21
      0x00581813u,   // +128: slli  x16, x16, 5
      0x0038d893u,   // +132: srli  x17, x17, 3
      0x00790913u,   // +136: addi  x18, x18, 7
      0x01398993u,   // +140: addi  x19, x19, 19
      0x001a8a93u,   // +144: addi  x21, x21, 1
      0x00fafc93u,   // +148: andi  x25, x21, 15
      0x000c9663u,   // +152: bne   x25, x0, +12      (periodic dirty WB-L1D stores)
      0x01533423u,   // +156: sd    x21, 8(x6)        (iter_cnt)
      0x01233823u,   // +160: sd    x18, 16(x6)       (mul_acc)
      0x00067cb3u,   // +164: and   x25, x12, x0      (serialize next line refill cleanly)
      0x019b0b33u,   // +168: add   x22, x22, x25
      0x001b0b13u,   // +172: addi  x22, x22, 1
      0x017b1463u,   // +176: bne   x22, x23, +8
      0x00000b13u,   // +180: addi  x22, x0, 0
      0xf99ff06fu,   // +184: jal   x0, -104          (-> +80)
  };
  for (size_t base = 0; base < prog.size(); base += 16) {
    std::array<uint8_t, 64> line{};
    for (size_t j = 0; j < 16 && (base + j) < prog.size(); ++j) {
      const uint32_t w = prog[base + j];
      for (int b = 0; b < 4; ++b) line[j * 4 + b] = static_cast<uint8_t>((w >> (b * 8)) & 0xFFu);
    }
    if (!sim.PcisWriteLine(0x80000000ULL + base * 4ULL, line, 0xFFFFFFFFFFFFFFFFULL, 0x1Au)) {
      std::fprintf(stderr, "FAIL [POD-F2]: PCIS write prog failed\n");
      return false;
    }
  }

  // Phase A: SPLIT mode (both slices enabled: core_en=2'b11, l0_en=1, donor_en=1, coop_ack=1)
  constexpr uint32_t kPodBaseCtrl = 0x0000C070u;
  sim.OclWrite(kRegPodCtrl, kPodBaseCtrl);
  const uint32_t ctrl_run_cached = (1u << 0) | (1u << 2) | (1u << 3) | (1u << 4);
  sim.OclWrite(kRegCoreCtrl, ctrl_run_cached);

  for (int t = 0; t < 3200; ++t) sim.Tick();
  const uint32_t st_split     = sim.OclRead(kRegPodStatus).data;
  const uint32_t c0_com_split = sim.OclRead(kRegCommitCtr).data;
  const uint32_t c1_com_split = sim.OclRead(kRegPodC1Commit).data;
  const uint32_t exp_base_w   = (EXPECTED_CL_PROFILE_ID == 3u) ? 4u : 2u;
  if (((st_split >> 31) & 1u) != 1u ||
      ((st_split >> 10) & 3u) != 0u ||
      ((st_split >> 5) & 0x1Fu) != exp_base_w ||
      c0_com_split < 64u || c1_com_split < 64u) {
    std::fprintf(stderr,
                 "FAIL [POD-F2 SPLIT]: status=0x%08x c0_com=%u c1_com=%u exp_w=%u\n",
                 st_split, c0_com_split, c1_com_split, exp_base_w);
    return false;
  }

  // Phase B: Live Runtime OCL Transition SPLIT -> FUSED (`fuse_req=1`)
  const uint32_t donor_before = sim.OclRead(kRegPodC1DonorCnt).data;
  const uint32_t c0_exe_before = sim.OclRead(kRegPodC0ExecCnt).data;
  sim.OclWrite(kRegPodCtrl, kPodBaseCtrl | (1u << 0)); // fuse_req = 1
  bool entered_fused = false;
  for (int poll = 0; poll < 400; ++poll) {
    for (int t = 0; t < 16; ++t) sim.Tick();
    const uint32_t st = sim.OclRead(kRegPodStatus).data;
    if (((st >> 3) & 1u) == 1u && ((st >> 10) & 3u) == 1u && ((st >> 24) & 1u) == 1u) {
      entered_fused = true;
      break;
    }
  }
  sim.OclWrite(kRegPodCtrl, kPodBaseCtrl); // clear fuse_req level after entry
  if (!entered_fused) {
    std::fprintf(stderr, "FAIL [POD-F2 FUSED]: did not enter FS_FUSED_RUN (status=0x%08x)\n",
                 sim.OclRead(kRegPodStatus).data);
    return false;
  }

  // Run 3600 ticks in FS_FUSED_RUN with WB-L1D enabled: 5-way conflict-rescue loads
  // naturally miss the 4-way L1D and hit unified 2-bank pa[6]^pa[12] Tile-L0 Bank 0 & Bank 1!
  for (int t = 0; t < 3600; ++t) sim.Tick();
  const uint32_t st_fused     = sim.OclRead(kRegPodStatus).data;
  const uint32_t c0_com_fused = sim.OclRead(kRegCommitCtr).data;
  const uint32_t c0_exe_after = sim.OclRead(kRegPodC0ExecCnt).data;
  const uint32_t donor_after  = sim.OclRead(kRegPodC1DonorCnt).data;
  const uint32_t c0_iss_after = sim.OclRead(kRegPodC0IssCnt).data;
  const uint32_t c1_iss_after = sim.OclRead(kRegPodC1IssCnt).data;
  const uint32_t b0_hits      = sim.OclRead(kRegPodL0B0Hits).data;
  const uint32_t b1_hits      = sim.OclRead(kRegPodL0B1Hits).data;
  const uint32_t trans_cyc_1  = sim.OclRead(kRegPodTransCyc).data;
  (void)c0_iss_after;
  (void)c1_iss_after;
  if (((st_fused >> 5) & 0x1Fu) != (2u * exp_base_w) ||
      c0_com_fused <= c0_com_split + 128u ||
      b0_hits == 0u || b1_hits == 0u || trans_cyc_1 == 0u) {
    std::fprintf(stderr,
                 "FAIL [POD-F2 FUSED]: status=0x%08x c0_com=%u->%u b0=%u b1=%u trans_cyc=%u\n",
                 st_fused, c0_com_split, c0_com_fused, b0_hits, b1_hits, trans_cyc_1);
    return false;
  }
  // Strictly assert Stage-2 physical donor execution (`c0_local_exec > 0` AND `c1_donor_exec > 0`)!
  if ((c0_exe_after <= c0_exe_before) || (donor_after <= donor_before)) {
    std::fprintf(stderr,
                 "FAIL [POD-F2 FUSED]: c0_local_exec=%u->%u c1_donor_exec=%u->%u (BOTH MUST INCREMENT > 0!)\n",
                 c0_exe_before, c0_exe_after, donor_before, donor_after);
    return false;
  }

  // Set lockstep_flag = 1 via live coherent PCIS write before FUSED -> LOCKSTEP!
  {
    std::array<uint8_t, 64> lline{};
    lline[0] = 1u;
    if (!sim.PcisWriteLine(kLockFlagAddr, lline, 0xFFULL, 0x1Bu)) {
      std::fprintf(stderr, "FAIL [POD-F2]: PCIS write lockstep_flag failed\n");
      return false;
    }
  }

  // Phase C: Live Runtime OCL Transition FUSED -> LOCKSTEP (`lockstep_req=1`)
  sim.OclWrite(kRegPodCtrl, kPodBaseCtrl | (1u << 2)); // lockstep_req = 1
  bool entered_lockstep = false;
  for (int poll = 0; poll < 500; ++poll) {
    for (int t = 0; t < 16; ++t) sim.Tick();
    const uint32_t st = sim.OclRead(kRegPodStatus).data;
    if (((st >> 10) & 3u) == 2u && ((st >> 12) & 0x7Fu) == 0x38u) {
      entered_lockstep = true;
      break;
    }
  }
  sim.OclWrite(kRegPodCtrl, kPodBaseCtrl);
  if (!entered_lockstep) {
    std::fprintf(stderr, "FAIL [POD-F2 LOCKSTEP]: did not enter FS_LOCKSTEP_RUN (status=0x%08x)\n",
                 sim.OclRead(kRegPodStatus).data);
    return false;
  }

  // Verify dirty stores from SPLIT (Hart 1 @ 0x8005_0408) & FUSED (Hart 0 @ 0x8005_0008) survived!
  const uint64_t h0_saved_iter = sim.hbm().ReadU64(kPodDataBase + 8ULL);
  const uint64_t h1_saved_iter = sim.hbm().ReadU64(kPodH1Base + 8ULL);
  if (h0_saved_iter == 0ULL || h1_saved_iter == 0ULL) {
    std::fprintf(stderr,
                 "FAIL [POD-F2 DRAIN]: lost dirty WB-L1D stores across SPLIT->FUSED->LOCKSTEP (h0=%llu h1=%llu)\n",
                 static_cast<unsigned long long>(h0_saved_iter),
                 static_cast<unsigned long long>(h1_saved_iter));
    return false;
  }

  // Verify healthy D=2 MR-S-DCLS execution with 0 faults and 0 escaped stores
  const uint32_t c0_ls_before = sim.OclRead(kRegCommitCtr).data;
  const uint32_t c1_ls_before = sim.OclRead(kRegPodC1Commit).data;
  for (int t = 0; t < 2400; ++t) sim.Tick();
  const uint32_t c0_ls_after  = sim.OclRead(kRegCommitCtr).data;
  const uint32_t c1_ls_after  = sim.OclRead(kRegPodC1Commit).data;
  if (sim.OclRead(kRegPodDclsFaults).data != 0u ||
      sim.OclRead(kRegPodEscapedSt).data != 0u ||
      c0_ls_after <= c0_ls_before + 32u ||
      c1_ls_after <= c1_ls_before + 32u) {
    std::fprintf(stderr,
                 "FAIL [POD-F2 LOCKSTEP]: healthy run failed! faults=%u esc=%u c0=%u->%u c1=%u->%u\n",
                 sim.OclRead(kRegPodDclsFaults).data,
                 sim.OclRead(kRegPodEscapedSt).data,
                 c0_ls_before, c0_ls_after, c1_ls_before, c1_ls_after);
    return false;
  }

  // Phase D: Live OCL Slice-1 Fault Injection -> Bus Clamp & escaped_stores == 0!
  sim.OclWrite(kRegPodCtrl, kPodBaseCtrl | (1u << 12) | (1u << 13)); // s1_inj_ret_val_flip | s1_inj_st_data_flip
  bool clamped = false;
  for (int poll = 0; poll < 200; ++poll) {
    for (int t = 0; t < 16; ++t) sim.Tick();
    const uint32_t st = sim.OclRead(kRegPodStatus).data;
    if (((st >> 19) & 1u) == 1u && ((st >> 20) & 1u) == 1u) {
      clamped = true;
      break;
    }
  }
  const uint32_t dcls_faults = sim.OclRead(kRegPodDclsFaults).data;
  const uint32_t escaped_st  = sim.OclRead(kRegPodEscapedSt).data;
  if (!clamped || dcls_faults == 0u || escaped_st != 0u) {
    std::fprintf(stderr,
                 "FAIL [POD-F2 FAULT]: clamped=%d faults=%u escaped_stores=%u (MUST BE 0!)\n",
                 clamped ? 1 : 0, dcls_faults, escaped_st);
    return false;
  }

  // PCIe FLR clean drain & recovery from DCLS FS_SAFE_FAULT!
  sim.dut()->sh_cl_flr_assert = 1;
  bool flr_rec_done = false;
  for (int i = 0; i < 64; ++i) {
    sim.Tick();
    if (sim.dut()->cl_sh_flr_done) {
      flr_rec_done = true;
      break;
    }
  }
  sim.dut()->sh_cl_flr_assert = 0;
  for (int i = 0; i < 16; ++i) sim.Tick();
  const uint32_t st_post_flr = sim.OclRead(kRegPodStatus).data;
  if (!flr_rec_done ||
      ((st_post_flr >> 19) & 1u) != 0u ||
      ((st_post_flr >> 20) & 1u) != 0u ||
      sim.hbm().total_axi_proto_violations() != 0) {
    std::fprintf(stderr,
                 "FAIL [POD-F2 FLR-RECOVERY]: flr_done=%d post_status=0x%08x axi_viol=%llu\n",
                 flr_rec_done ? 1 : 0, st_post_flr,
                 static_cast<unsigned long long>(sim.hbm().total_axi_proto_violations()));
    return false;
  }

  std::printf("[PASS 7/7] Pod Tri-Mode OCL + PCIS Live Transition & Fault Injection (%s): "
              "SPLIT(c0=%u,c1=%u) -> FUSED(W=%u,c0_exec_d=%u,c1_donor_exec_d=%u,L0_b0=%u,L0_b1=%u) "
              "-> LOCKSTEP+FAULT_INJ(faults=%u,escaped_stores=%u) -> PCIe_FLR_RECOVERY=OK AXI_VIOL=0\n",
              w4_sku_expected::kSkuName,
              c0_com_split, c1_com_split, 2u * exp_base_w,
              c0_exe_after - c0_exe_before, donor_after - donor_before,
              b0_hits, b1_hits, dcls_faults, escaped_st);
  return true;
}

int RunBenchmarkMode(const std::string& name,
                     const std::string& elf_path,
                     const std::array<uint64_t, 4>& exp_sig,
                     uint64_t max_cycles) {
  F2CosimHarness sim;
  sim.Reset();

  IdentityExpect id_exp;
  if (!VerifyStrictOclIdentity(sim, id_exp)) return 1;

  uint64_t entry_pc = 0;
  size_t elf_lines = 0;
  if (!sim.LoadElfViaPcis(elf_path, &entry_pc, &elf_lines)) {
    return 1;
  }

  if (EXPECTED_CL_PROFILE_ID >= 2u) {
    sim.OclWrite(kRegPodCtrl, 0x00004070u); // core_en=2'b01 for single-hart benchmark ELF
  }
  if (EXPECTED_CL_PROFILE_ID >= 2u) {
    sim.OclWrite(kRegPodCtrl, 0x00004070u); // core_en=2'b01 for single-hart boot selftest
  }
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
        for (int d = 0; d < 256; ++d) sim.Tick();
        break;
      }
    }
  }

  if (sim.hbm().total_axi_proto_violations() != 0) {
    std::fprintf(stderr, "FAIL [%s]: AXI4/LOCK protocol violation! total=%llu\n",
                 name.c_str(), static_cast<unsigned long long>(sim.hbm().total_axi_proto_violations()));
    return 1;
  }

  if (tohost == 0ULL) {
    const auto pc_lo = sim.OclRead(kRegArchPcLo).data;
    const auto commits = sim.OclRead(kRegCommitCtr).data;
    std::fprintf(stderr, "FAIL [%s]: timeout after %llu cycles (pc_lo=0x%08x commits=%u)\n",
                 name.c_str(), static_cast<unsigned long long>(max_cycles), pc_lo, commits);
    return 1;
  }

  // Read back all 4 Spike golden signature words strictly via Host PCIS DMA!
  std::array<uint64_t, 4> got_sig{};
  for (int i = 0; i < 4; ++i) {
    got_sig[i] = sim.PcisReadU64(kSigBaseAddr + static_cast<uint64_t>(i * 8));
  }

  if (tohost != 1ULL) {
    const uint64_t mcause = sim.PcisReadU64(kTrapMcauseAddr);
    const uint64_t mepc   = sim.PcisReadU64(kTrapMepcAddr);
    std::fprintf(stderr,
                 "FAIL [%s]: tohost=0x%llx (expected 1) mcause=0x%llx mepc=0x%llx sig=[0x%016llx, 0x%016llx, 0x%016llx, 0x%016llx]\n",
                 name.c_str(), static_cast<unsigned long long>(tohost),
                 static_cast<unsigned long long>(mcause), static_cast<unsigned long long>(mepc),
                 static_cast<unsigned long long>(got_sig[0]), static_cast<unsigned long long>(got_sig[1]),
                 static_cast<unsigned long long>(got_sig[2]), static_cast<unsigned long long>(got_sig[3]));
    return 1;
  }

  for (int i = 0; i < 4; ++i) {
    if (got_sig[i] != exp_sig[i]) {
      std::fprintf(stderr,
                   "FAIL [%s]: PCIS signature[%d] mismatch! got=0x%016llx exp=0x%016llx\n",
                   name.c_str(), i,
                   static_cast<unsigned long long>(got_sig[i]),
                   static_cast<unsigned long long>(exp_sig[i]));
      return 1;
    }
  }

  const uint64_t telem_cyc  = sim.PcisReadU64(kTelemCyclesAddr);
  const uint64_t telem_inst = sim.PcisReadU64(kTelemInstAddr);
  const auto ras_faults     = sim.OclRead(kRegRasFaultCtr).data;
  const double ipc = (telem_cyc > 0)
      ? (static_cast<double>(telem_inst) / static_cast<double>(telem_cyc))
      : 0.0;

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

  std::printf("[BENCH PASS] %-22s profile=%s tohost=1 pcis_elf_lines=%zu sig_match=4/4 (0x%016llX) "
              "bench_cyc=%llu bench_inst=%llu IPC=%.3f total_sim_cyc=%llu "
              "512b_rd=%llu 512b_wr=%llu ras_faults=%u AXI_VIOL=0\n",
              name.c_str(), w4_sku_expected::kSkuName, elf_lines,
              static_cast<unsigned long long>(got_sig[1]),
              static_cast<unsigned long long>(telem_cyc),
              static_cast<unsigned long long>(telem_inst),
              ipc,
              static_cast<unsigned long long>(run_cycles),
              static_cast<unsigned long long>(sim.hbm().rd_512b_cnt()),
              static_cast<unsigned long long>(sim.hbm().wr_512b_cnt()),
              ras_faults);
  if (!con_tail.empty()) {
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

  const std::string sku_name = w4_sku_expected::kSkuName;
  const std::string expected_banner = "MOSAICRV_F2_CL_BOOT_OK SKU=" + sku_name + "\n";
  std::string elf_path = EXPECTED_CL_PROFILE_ID == 0 ? "build/fw/f2_boot_selftest.elf"
                                                     : "build/fw/" + sku_name + "/f2_boot_selftest.elf";
  bool custom_elf = false;
  bool bench_mode = false;
  bool identity_only = false;
  IdentityExpect id_exp;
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
    } else if (arg == "--identity-only") {
      identity_only = true;
    } else if (arg == "--neg-bad-git-sha") {
      id_exp.git_sha ^= 0x00000001u;
      identity_only = true;
    } else if (arg == "--neg-bad-hw-hash") {
      id_exp.hw_cfg_hash64 ^= 1ULL;
      identity_only = true;
    } else if (arg == "--neg-bad-sync-pred") {
      id_exp.sync_pred_sram ^= 1u;
      identity_only = true;
    } else if (arg == "--neg-bad-sku") {
      id_exp.sku_enum_val ^= 1u;
      identity_only = true;
    } else if (arg == "--expect-prod-hash") {
      id_exp.hw_cfg_hash64  = 0x75b80555d788dd1fULL;
      id_exp.sync_pred_sram = 1u;
      id_exp.cl_profile_id  = 0u;
      id_exp.cl_profile_tag = 0x50524F44u;
      identity_only = true;
    } else {
      std::fprintf(stderr, "ERROR: unknown argument '%s'\n", arg.c_str());
      return 2;
    }
  }

  if (bench_mode) {
    return RunBenchmarkMode(bench_name, elf_path, bench_exp_sig, bench_max_cycles);
  }

  F2CosimHarness sim;
  sim.Reset();

  std::printf("=== AWS EC2 F2 Official Custom Logic Shell (`cl_mosaicrv`, %s) Verilator Co-Sim ===\n",
              w4_sku_expected::kSkuName);

  // -------------------------------------------------------------------------
  // 1. Strict OCL Identity, GIT_SHA, 64-bit HW_CFG_HASH & SYNC_PRED_SRAM
  // -------------------------------------------------------------------------
  if (!VerifyStrictOclIdentity(sim, id_exp)) {
    return 1;
  }
  if (identity_only) {
    return 0;
  }

  // -------------------------------------------------------------------------
  // 2. PCIe FLR (Idle + Stalled In-Flight 512b RD&WR Drain + Wedged Abort)
  // -------------------------------------------------------------------------
  if (!TestInFlightPcieFlr(sim, elf_path)) {
    return 1;
  }

  // -------------------------------------------------------------------------
  // 3. Programmable OCL <8 us Watchdog Range & Hardware Clamp
  // -------------------------------------------------------------------------
  if (!TestProgrammableWatchdogRange(sim)) {
    return 1;
  }

  // -------------------------------------------------------------------------
  // 4. Host PCIS 512-bit DMA ELF Load + Post-FLR Live RV64 Boot + UART OCL
  // -------------------------------------------------------------------------
  sim.hbm().ClearMemory();
  uint64_t entry_pc = 0;
  size_t elf_lines = 0;
  if (!sim.LoadElfViaPcis(elf_path, &entry_pc, &elf_lines)) {
    return 1;
  }
  // Verify PCIS readback of entry instruction word before releasing core
  const uint64_t entry_word = sim.PcisReadU64(entry_pc);
  if (entry_word == 0ULL) {
    std::fprintf(stderr, "FAIL [PCIS]: entry_pc=0x%016llx readback was 0!\n",
                 static_cast<unsigned long long>(entry_pc));
    return 1;
  }
  std::printf("[PASS 4/5] Host PCIS 512-bit DMA ELF Load: loaded '%s' (%zu x 64B lines, entry=0x%016llX, first_u64=0x%016llX)\n",
              elf_path.c_str(), elf_lines,
              static_cast<unsigned long long>(entry_pc),
              static_cast<unsigned long long>(entry_word));

  if (EXPECTED_CL_PROFILE_ID >= 2u) {
    sim.OclWrite(kRegPodCtrl, 0x00004070u); // core_en=2'b01 for single-hart boot selftest
  }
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

    if ((step % 64) == 0) {
      for (int drain = 0; drain < 16; ++drain) {
        const auto tx = sim.OclRead(kRegUartTxData);
        if ((tx.data & 0x100u) == 0u) break;
        uart_log.push_back(static_cast<char>(tx.data & 0xFFu));
      }

      if (!custom_elf && !rx_ping_sent &&
          uart_log.find(expected_banner) != std::string::npos) {
        sim.OclWrite(kRegUartRxData, static_cast<uint32_t>('P'));
        rx_ping_sent = true;
      }

      const auto st = sim.OclRead(kRegCoreStatus);
      commit_ctr = sim.OclRead(kRegCommitCtr).data;
      cycle_ctr  = sim.OclRead(kRegCycleCtr).data;
      if (st.data & 1u) {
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

  if (sim.hbm().total_axi_proto_violations() != 0) {
    std::fprintf(stderr, "FAIL [BOOT]: AXI4/LOCK protocol violations=%llu!\n",
                 static_cast<unsigned long long>(sim.hbm().total_axi_proto_violations()));
    return 1;
  }
  if (!wfi_seen || commit_ctr == 0) {
    std::fprintf(stderr, "FAIL [BOOT]: RV64 ELF did not reach WFI halt (wfi=%d commits=%u pc_lo=0x%08x uart='%s')\n",
                 wfi_seen ? 1 : 0, commit_ctr, arch_pc_lo, uart_log.c_str());
    return 1;
  }

  if (!custom_elf) {
    if (uart_log.find(expected_banner) == std::string::npos ||
        uart_log.find("PING_ACK\n") == std::string::npos) {
      std::fprintf(stderr, "FAIL [BOOT]: UART banner/echo mismatch! Got:\n%s\n", uart_log.c_str());
      return 1;
    }
    // Read back 64-byte golden signature STRICTLY via Host PCIS 512-bit AXI4 Read!
    const uint64_t sig0 = sim.PcisReadU64(0x80010000ULL);
    const uint64_t sig2 = sim.PcisReadU64(0x80010010ULL);
    const uint64_t sig7 = sim.PcisReadU64(0x80010038ULL);
    if (sig0 != 0x4D4F534149434632ULL || sig2 != 0x1234ULL || sig7 != 0x504153535F4F4B21ULL) {
      std::fprintf(stderr, "FAIL [BOOT]: PCIS HBM 512b golden signature mismatch! sig0=0x%016llx sig2=0x%016llx sig7=0x%016llx\n",
                   static_cast<unsigned long long>(sig0),
                   static_cast<unsigned long long>(sig2),
                   static_cast<unsigned long long>(sig7));
      return 1;
    }
    if (lock_stripped == 0) {
      std::fprintf(stderr, "FAIL [BOOT]: expected upstream AMO LOCK to be stripped by cl_mosaicrv_axi_bridge (got 0)\n");
      return 1;
    }
  }

  std::printf("[PASS 5/5] Post-FLR Live RV64 ELF Boot & PCIS Signature Readback: commits=%u cycles=%u ras_faults=%u "
              "pcis_wr=%llu pcis_rd=%llu 512b_rd=%llu 512b_wr=%llu (full_line=%llu) lock_stripped=%u AXI_VIOL=0\n",
              commit_ctr, cycle_ctr, ras_faults,
              static_cast<unsigned long long>(sim.pcis_wr_cnt()),
              static_cast<unsigned long long>(sim.pcis_rd_cnt()),
              static_cast<unsigned long long>(sim.hbm().rd_512b_cnt()),
              static_cast<unsigned long long>(sim.hbm().wr_512b_cnt()),
              static_cast<unsigned long long>(sim.hbm().wr_full_line_cnt()),
              lock_stripped);
  std::printf("  UART OCL Transcript:\n%s", uart_log.c_str());

  // -------------------------------------------------------------------------
  // 6. Wave 24 P0-20: Mid-Burst OCL Soft-Reset Quiesce & Live PCIS Coherence
  // -------------------------------------------------------------------------
  if (!custom_elf) {
    if (!TestSoftResetAndPcisCoherence(sim)) {
      return 1;
    }
    if (EXPECTED_CL_PROFILE_ID >= 2u) {
      if (!TestPodTriModeOclAndFaultRecovery(sim)) {
        return 1;
      }
    }
  }

  std::printf("PASS: ALL AWS EC2 F2 Official CL co-simulation checks passed.\n");
  return 0;
}
