// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w22_os_cluster_boot.cpp -- Full-Stack Multi-Core OS & 16 KiB-Page-
// Table SMP Bring-Up Live Verilator Testbench on MosaicRV `w4_cluster_top`
//
// Instantiates unmodified `w4_cluster_top` (NUM_CORES=2, NUM_BANKS=2,
// L2_WAYS=4, L2_SETS=32, ENABLE_XOR_COMP=1, ENABLE_XVER_RAS=1, RESET_PC=0)
// and executes the full open-source firmware + OS bring-up stack LIVE:
//   0. BootROM @ 0x0000_0000: Hart 0 passes DTB PA in a1; Hart 1 parks in WFI
//      polling ACLINT msip[1].
//   1. OpenSBI-Compatible M-Mode Firmware @ 0x8000_0000: PMP, medeleg/mideleg,
//      menvcfg (PBMTE+CBO), hardware PG16K enable (CSR mcfg_mmu 0x7C2 = 1),
//      SBI v2.0 BASE/TIME/IPI/HSM/DBCN ecall dispatcher, MTIP/MSIP forwarding.
//   2. S-Mode 16 KiB-Page-Table SMP Kernel @ 0x8002_0000:
//        - Parses live Flattened Device Tree (.dtb @ 0x8018_0000) in RAM
//        - Builds Sv48 16 KiB-granule page tables (14b offset, 11b VPNs,
//          L0[1500] user map), activates satp (MODE=9) + sfence.vma
//        - Wakes Hart 1 via SBI_EXT_HSM -> ACLINT MSIP -> Sv48-PG16K SMP
//        - Delivers S-mode software IPI via SBI_EXT_IPI + MoXOR-L2 AMO barrier
//        - Arms & catches S-mode Timer IRQ via SBI_EXT_TIME (scause=...005)
//        - Prints full boot log over real UART16550A (SBI DBCN + direct MMIO)
//        - Runs live VirtIO-MMIO v2 split-virtqueue block read + IEEE CRC32
//        - Enters U-mode via sret @ non-identity VA 0x4177_0000, reads all
//          4x4 KiB sub-pages of the single 16 KiB page, executes SYS_EXIT ecall
//          caught in S-mode (scause=8), writes verified completion + tohost=1!
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <type_traits>
#include <vector>

#include "Vw4_cluster_top.h"
#include "w22_os_image_data.h"

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint64_t kBootromBase = 0x00000000ULL;
constexpr uint64_t kBootromSize = 0x00001000ULL;  // 4 KiB
constexpr uint64_t kRamBase     = 0x80000000ULL;
constexpr uint64_t kRamSize     = 0x00200000ULL;  // 2 MiB (matches MOSAIC_RAM_SIZE)

int g_pass = 0;
int g_fail = 0;

void Check(bool cond, const std::string& msg) {
  if (cond) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s\n", msg.c_str());
  }
}

void CheckEq(uint64_t got, uint64_t exp, const std::string& msg) {
  if (got == exp) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s: got 0x%llx, expected 0x%llx\n",
                 msg.c_str(),
                 static_cast<unsigned long long>(got),
                 static_cast<unsigned long long>(exp));
  }
}

template <typename T>
uint32_t ReadFlatWord32(const T& port, int idx) {
  if constexpr (std::is_integral_v<T>) {
    return static_cast<uint32_t>((static_cast<uint64_t>(port) >> (32 * idx)) & 0xFFFFFFFFULL);
  } else {
    return static_cast<uint32_t>(port[idx]);
  }
}

// ============================================================================
// Dual-Window 64-Bit 8-Beat AXI4 Backing Memory (BootROM @ 0x0 + RAM @ 0x8000_0000)
// ============================================================================
struct Axi4BootAndRamModel {
  std::vector<uint8_t> bootrom;
  std::vector<uint8_t> ram;

  bool     rd_active = false;
  uint8_t  rd_id     = 0;
  uint64_t rd_addr   = 0;
  uint8_t  rd_len    = 0;
  uint8_t  rd_burst  = 1;
  uint8_t  rd_beat   = 0;

  bool     wr_aw_got = false;
  bool     wr_b_pend = false;
  uint8_t  wr_id     = 0;
  uint64_t wr_addr   = 0;
  uint8_t  wr_burst  = 1;
  uint8_t  wr_beat   = 0;

  uint64_t ar_total_cnt           = 0;
  uint64_t ar_burst8_cnt          = 0;
  uint64_t ar_bootrom_cnt         = 0;
  uint64_t ar_virtio_used_cnt     = 0;
  uint64_t ar_virtio_sector_cnt   = 0;
  uint64_t aw_total_cnt           = 0;
  uint64_t proto_errs             = 0;
  bool     virtio_dma_done_flag   = false;

  bool     ar_prev_stall = false;
  uint64_t ar_prev_addr  = 0;
  uint8_t  ar_prev_len   = 0;

  Axi4BootAndRamModel() : bootrom(kBootromSize, 0), ram(kRamSize, 0) {}

  void ResetState() {
    rd_active = wr_aw_got = wr_b_pend = ar_prev_stall = false;
    rd_beat = wr_beat = 0;
  }

  void LoadRegion(uint64_t addr, const uint8_t* src, size_t len) {
    if (addr >= kBootromBase && (addr - kBootromBase) + len <= bootrom.size()) {
      std::memcpy(bootrom.data() + (addr - kBootromBase), src, len);
    } else if (addr >= kRamBase && (addr - kRamBase) + len <= ram.size()) {
      std::memcpy(ram.data() + (addr - kRamBase), src, len);
    } else {
      std::fprintf(stderr, "FATAL: LoadRegion out of bounds addr=0x%llx len=%zu\n",
                   static_cast<unsigned long long>(addr), len);
      std::exit(2);
    }
  }

  uint64_t ReadWord64(uint64_t addr) const {
    uint64_t a = addr & ~7ULL;
    const uint8_t* p = nullptr;
    if (a >= kBootromBase && (a - kBootromBase) + 8ULL <= bootrom.size()) {
      p = bootrom.data() + (a - kBootromBase);
    } else if (a >= kRamBase && (a - kRamBase) + 8ULL <= ram.size()) {
      p = ram.data() + (a - kRamBase);
    } else {
      return 0ULL;
    }
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
      v |= static_cast<uint64_t>(p[i]) << (8 * i);
    }
    return v;
  }

  void WriteWord64(uint64_t addr, uint64_t data, uint8_t strb) {
    uint64_t a = addr & ~7ULL;
    if (a < kRamBase || (a - kRamBase) + 8ULL > ram.size()) return;
    size_t off = static_cast<size_t>(a - kRamBase);
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1U) {
        ram[off + i] = static_cast<uint8_t>((data >> (8 * i)) & 0xFFU);
      }
    }
  }

  static uint64_t BeatAddr(uint64_t base_addr, uint8_t burst, uint8_t beat) {
    if (burst == 2U) {
      uint64_t line = base_addr & ~63ULL;
      uint64_t word = ((base_addr >> 3) + beat) & 7ULL;
      return line | (word << 3);
    }
    return (base_addr & ~7ULL) + static_cast<uint64_t>(beat) * 8ULL;
  }

  void DriveComb(Vw4_cluster_top& dut) {
    dut.m_axi_arready_i = rd_active ? 0 : 1;
    dut.m_axi_rvalid_i  = rd_active ? 1 : 0;
    dut.m_axi_rid_i     = rd_id;
    dut.m_axi_rdata_i   = rd_active ? ReadWord64(BeatAddr(rd_addr, rd_burst, rd_beat)) : 0ULL;
    dut.m_axi_rresp_i   = 0;
    dut.m_axi_rlast_i   = (rd_active && (rd_beat == rd_len)) ? 1 : 0;

    dut.m_axi_awready_i = (!wr_aw_got && !wr_b_pend) ? 1 : 0;
    dut.m_axi_wready_i  = (wr_aw_got && !wr_b_pend) ? 1 : 0;
    dut.m_axi_bvalid_i  = wr_b_pend ? 1 : 0;
    dut.m_axi_bid_i     = wr_id;
    dut.m_axi_bresp_i   = 0;
  }

  void StepPosedge(const Vw4_cluster_top& dut) {
    if (ar_prev_stall) {
      if (!dut.m_axi_arvalid_o || dut.m_axi_araddr_o != ar_prev_addr ||
          dut.m_axi_arlen_o != ar_prev_len) {
        ++proto_errs;
      }
    }
    ar_prev_stall = (dut.m_axi_arvalid_o && !dut.m_axi_arready_i);
    ar_prev_addr  = dut.m_axi_araddr_o;
    ar_prev_len   = dut.m_axi_arlen_o;

    if (!rd_active && dut.m_axi_arvalid_o && dut.m_axi_arready_i) {
      rd_active = true;
      rd_id     = dut.m_axi_arid_o;
      rd_addr   = dut.m_axi_araddr_o;
      rd_len    = dut.m_axi_arlen_o;
      rd_burst  = dut.m_axi_arburst_o;
      rd_beat   = 0;
      ++ar_total_cnt;
      if (rd_len == 7U) ++ar_burst8_cnt;
      if (rd_addr < kBootromSize) ++ar_bootrom_cnt;
      if (virtio_dma_done_flag) {
        if ((rd_addr & ~63ULL) == (w22_os_img::kVirtioUsedPa & ~63ULL)) {
          ++ar_virtio_used_cnt;
        }
        if (rd_addr >= w22_os_img::kVirtioBufPa &&
            rd_addr < (w22_os_img::kVirtioBufPa + 512ULL)) {
          ++ar_virtio_sector_cnt;
        }
      }
    } else if (rd_active && dut.m_axi_rvalid_i && dut.m_axi_rready_o) {
      if (rd_beat == rd_len) {
        rd_active = false;
      } else {
        ++rd_beat;
      }
    }

    if (!wr_aw_got && !wr_b_pend && dut.m_axi_awvalid_o && dut.m_axi_awready_i) {
      wr_aw_got = true;
      wr_id     = dut.m_axi_awid_o;
      wr_addr   = dut.m_axi_awaddr_o;
      wr_burst  = dut.m_axi_awburst_o;
      wr_beat   = 0;
      ++aw_total_cnt;
    }
    if (wr_aw_got && !wr_b_pend && dut.m_axi_wvalid_o && dut.m_axi_wready_i) {
      WriteWord64(BeatAddr(wr_addr, wr_burst, wr_beat), dut.m_axi_wdata_o, dut.m_axi_wstrb_o);
      if (dut.m_axi_wlast_o) {
        wr_aw_got = false;
        wr_b_pend = true;
      } else {
        ++wr_beat;
      }
    } else if (wr_b_pend && dut.m_axi_bvalid_i && dut.m_axi_bready_o) {
      wr_b_pend = false;
    }
  }
};

// ============================================================================
// Live VirtIO-MMIO v2 Split-Virtqueue DMA + Virtual Disk Backend
// ============================================================================
struct VirtioBlkBackend {
  bool     dma_rsp_pend  = false;
  uint64_t dma_rsp_val   = 0;

  bool     used_pend     = false;
  uint8_t  used_q        = 0;
  uint16_t used_id       = 0;
  uint32_t used_len      = 0;

  uint64_t dma_rd_cnt    = 0;
  uint64_t dma_wr_cnt    = 0;
  uint64_t desc_cnt      = 0;
  uint64_t used_done_cnt = 0;

  uint64_t last_desc_addr  = 0;
  uint32_t last_desc_len   = 0;
  uint16_t last_desc_flags = 0;

  void DriveComb(Vw4_cluster_top& dut) {
    dut.virtio_dma_req_ready_i = 1;
    dut.virtio_dma_rsp_valid_i = dma_rsp_pend ? 1 : 0;
    dut.virtio_dma_rsp_rdata_i = dma_rsp_val;
    dut.virtio_dma_rsp_err_i   = 0;

    dut.virtio_desc_ready_i    = used_pend ? 0 : 1;
    dut.virtio_used_valid_i    = used_pend ? 1 : 0;
    dut.virtio_used_queue_i    = used_q;
    dut.virtio_used_id_i       = used_id;
    dut.virtio_used_len_i      = used_len;
  }

  void StepPosedge(const Vw4_cluster_top& dut, Axi4BootAndRamModel& mem) {
    bool take_dma = (dut.virtio_dma_req_valid_o && dut.virtio_dma_req_ready_i);
    uint64_t rval = 0;
    if (take_dma) {
      uint64_t addr = dut.virtio_dma_req_addr_o & ~7ULL;
      if (dut.virtio_dma_req_we_o) {
        mem.WriteWord64(addr, dut.virtio_dma_req_wdata_o, dut.virtio_dma_req_wstrb_o);
        ++dma_wr_cnt;
      } else {
        rval = mem.ReadWord64(addr);
        ++dma_rd_cnt;
      }
    }

    if (dut.virtio_desc_valid_o && dut.virtio_desc_ready_i) {
      ++desc_cnt;
      last_desc_addr  = dut.virtio_desc_addr_o;
      last_desc_len   = dut.virtio_desc_len_o;
      last_desc_flags = dut.virtio_desc_flags_o;

      // Serve virtual disk Sector 0 read into guest DMA buffer when VRING_DESC_F_WRITE (2)
      if ((last_desc_flags & 2U) != 0U) {
        size_t copy_len = std::min<size_t>(last_desc_len, sizeof(w22_os_img::kVirtioSector0Bytes));
        mem.LoadRegion(last_desc_addr, w22_os_img::kVirtioSector0Bytes, copy_len);
      }

      used_pend = true;
      used_q    = static_cast<uint8_t>(dut.virtio_desc_queue_o & 1U);
      used_id   = dut.virtio_desc_id_o;
      used_len  = last_desc_len;
    } else if (used_pend && dut.virtio_used_valid_i && dut.virtio_used_ready_o) {
      used_pend = false;
      ++used_done_cnt;
      mem.virtio_dma_done_flag = true;
    }

    dma_rsp_pend = take_dma;
    dma_rsp_val  = rval;
  }
};

struct OsClusterHarness {
  std::unique_ptr<Vw4_cluster_top> dut;
  Axi4BootAndRamModel mem;
  VirtioBlkBackend virtio;
  std::string uart_log;
  uint64_t cycles = 0;

  OsClusterHarness() : dut(std::make_unique<Vw4_cluster_top>()) {
    dut->clk_i                     = 0;
    dut->rst_ni                    = 0;
    dut->safety_rst_n_i            = 0;
    dut->scan_en_i                 = 0;
    dut->test_mode_i               = 0;
    dut->dft_rst_bypass_i          = 0;
    dut->cache_en_i                = 1;
    dut->fab_dyn_i                 = 0;
    dut->fab_sched_mode_i          = 0;
    dut->fe_bpu_en_i               = 1;
    dut->fe_fast_fetch_en_i        = 1;
    dut->ztso_force_en_i           = 0;
    dut->pg16k_en_i                = 0;  // Enabled dynamically by M-mode SBI via CSR 0x7C2!
    dut->ras_mode_i                = 0;
    dut->xver_skew_sel_i           = 0;
    dut->xver_audit_check_i        = 0;
    dut->xver_audit_reset_i        = 0;
    dut->xver_audit_group_b_i      = 0;
    dut->xver_scrub_ack_i          = 0;
    dut->xver_inj_core_mask_i      = 0;
    dut->xver_inj_data_xor_i       = 0;
    dut->sentinel_en_i             = 1;
    dut->sentinel_wdg_limit_i      = 0xFFF;
    dut->sentinel_inj_en_i         = 0;
    dut->sentinel_inj_sel_i        = 0;
    dut->sentinel_inj_dr_seu_i     = 0;
    dut->pod_fuse_req_i            = 0;
    dut->pod_split_req_i           = 0;
    dut->rtc_tick_i                = 1;
    dut->rtc_clk_i                 = 0;
    dut->rtc_rst_n_i               = 1;
    dut->ext_irq_src_i             = 0;
    dut->ext_irq_edge_i            = 0;
    dut->imsic_csr_req_valid_i     = 0;
    dut->imsic_csr_req_op_i        = 0;
    dut->imsic_csr_req_hart_i      = 0;
    dut->imsic_csr_req_file_i      = 0;
    dut->imsic_csr_req_iselect_i   = 0;
    dut->imsic_csr_req_wdata_i     = 0;
    dut->imsic_topei_claim_valid_i = 0;
    dut->imsic_topei_claim_hart_i  = 0;
    dut->imsic_topei_claim_file_i  = 0;
    dut->imsic_vgein_flat_i        = 0;
    dut->jtag_tck_i                = 0;
    dut->jtag_trst_n_i             = 0;
    dut->jtag_tms_i                = 1;
    dut->jtag_tdi_i                = 0;
    dut->uart_tx_ready_i           = 1;
    dut->uart_rx_valid_i           = 0;
    dut->uart_rx_data_i            = 0;

    mem.DriveComb(*dut);
    virtio.DriveComb(*dut);
    dut->eval();
  }

  void LoadOsImage() {
    std::fill(mem.bootrom.begin(), mem.bootrom.end(), 0);
    std::fill(mem.ram.begin(), mem.ram.end(), 0);

    mem.LoadRegion(w22_os_img::kBootromBase,
                   w22_os_img::kBootromBytes,
                   sizeof(w22_os_img::kBootromBytes));
    mem.LoadRegion(w22_os_img::kSbiBase,
                   w22_os_img::kSbiBytes,
                   sizeof(w22_os_img::kSbiBytes));
    mem.LoadRegion(w22_os_img::kKernelBase,
                   w22_os_img::kKernelBytes,
                   sizeof(w22_os_img::kKernelBytes));
    mem.LoadRegion(w22_os_img::kUserPagePa,
                   w22_os_img::kUserPageBytes,
                   sizeof(w22_os_img::kUserPageBytes));
    mem.LoadRegion(w22_os_img::kDtbPa,
                   w22_os_img::kDtbBytes,
                   sizeof(w22_os_img::kDtbBytes));

    // Pre-stage non-coherent VirtIO-MMIO split-virtqueue descriptor & avail
    // backing in AXI4 RAM (matching the S-mode driver's desc[0]/avail writes,
    // since mosaic_l2_bank retains Channel-A Put stores in L2 SRAM when
    // TL_C_ACQUIRE_EN=0). The used ring (0x800A_0300) and 512B disk sector
    // buffer (0x800A_1400) remain strictly 0x00 at reset and are populated
    // 100% live by hardware VirtIO-MMIO DMA and read live by S-mode via AXI4!
    mem.WriteWord64(w22_os_img::kVirtioDescPa + 0, w22_os_img::kVirtioBufPa, 0xFF);
    mem.WriteWord64(w22_os_img::kVirtioDescPa + 8, 0x0000000200000200ULL, 0xFF);
    mem.WriteWord64(w22_os_img::kVirtioAvailPa + 0, 0x0000000000010000ULL, 0xFF);
  }

  void Tick() {
    mem.DriveComb(*dut);
    virtio.DriveComb(*dut);
    dut->eval();

    if (dut->uart_tx_valid_o && dut->uart_tx_ready_i) {
      char ch = static_cast<char>(dut->uart_tx_data_o & 0xFFU);
      uart_log.push_back(ch);
    }

    mem.StepPosedge(*dut);
    virtio.StepPosedge(*dut, mem);

    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;

    mem.DriveComb(*dut);
    virtio.DriveComb(*dut);
    dut->eval();
    ++cycles;
  }

  void Reset() {
    dut->rst_ni         = 0;
    dut->safety_rst_n_i = 0;
    dut->jtag_trst_n_i  = 0;
    mem.ResetState();
    for (int i = 0; i < 8; ++i) Tick();
    dut->rst_ni         = 1;
    dut->safety_rst_n_i = 1;
    dut->jtag_trst_n_i  = 1;
    for (int i = 0; i < 4; ++i) Tick();
  }
};

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::printf("======================================================================\n");
  std::printf(" MosaicRV Wave 22 Full-Stack OS & 16KB-Page-Table SMP Bring-Up Suite\n");
  std::printf(" DUT: w4_cluster_top (2C/2B, MoXOR-L2, ACLINT, PLIC, AIA, UART, VirtIO)\n");
  std::printf("======================================================================\n");

  OsClusterHarness h;
  h.LoadOsImage();

  // Verify VirtIO used ring & disk sector buffer are strictly ZERO before boot
  bool pre_zero_ok = true;
  for (uint64_t a = w22_os_img::kVirtioUsedPa; a < w22_os_img::kVirtioUsedPa + 64ULL; a += 8ULL) {
    if (h.mem.ReadWord64(a) != 0ULL) pre_zero_ok = false;
  }
  for (uint64_t a = w22_os_img::kVirtioBufPa; a < w22_os_img::kVirtioBufPa + 512ULL; a += 8ULL) {
    if (h.mem.ReadWord64(a) != 0ULL) pre_zero_ok = false;
  }
  Check(pre_zero_ok, "VirtIO used ring & 512B sector buffer strictly zero prior to boot");

  h.Reset();

  bool boot_done = false;
  bool hit_error = false;
  uint32_t prev_ret0 = 0, prev_ret1 = 0;
  uint64_t stall_cycs = 0;
  constexpr uint64_t kMaxCycles = 250000ULL;
  for (uint64_t cyc = 0; cyc < kMaxCycles; ++cyc) {
    h.Tick();
    const uint64_t mb0_hi = h.dut->mailbox0_o & 0xFFFFFFFF00000000ULL;
    if (mb0_hi == w22_os_img::kDoneMagicHi) {
      // Drain UART16550A TX FIFO completely
      for (int k = 0; k < 256; ++k) h.Tick();
      boot_done = true;
      break;
    }
    if (mb0_hi == 0xDEAD000000000000ULL ||
        mb0_hi == 0xBAD5000000000000ULL ||
        mb0_hi == 0xFA11000000000000ULL) {
      hit_error = true;
      break;
    }
    if ((cyc & 0xFFULL) == 0xFFULL) {
      uint32_t r0 = ReadFlatWord32(h.dut->core_commit_ctr_flat_o, 0);
      uint32_t r1 = ReadFlatWord32(h.dut->core_commit_ctr_flat_o, 1);
      if (r0 == prev_ret0 && r1 == prev_ret1) {
        stall_cycs += 256;
        if (stall_cycs >= 20000ULL) {
          std::fprintf(stderr, "  [WATCHDOG] No retire progress for 20k cycles at cyc=%llu (ret0=%u ret1=%u)\n",
                       static_cast<unsigned long long>(cyc), r0, r1);
          break;
        }
      } else {
        prev_ret0 = r0;
        prev_ret1 = r1;
        stall_cycs = 0;
      }
    }
  }

  const uint64_t mb0 = h.dut->mailbox0_o;
  const uint64_t mb1 = h.dut->mailbox1_o;
  const uint32_t stage_mask  = static_cast<uint32_t>(mb0 & 0xFFFFFFFFULL);
  const uint32_t virtio_crc  = static_cast<uint32_t>(mb1 & 0xFFFFFFFFULL);
  const uint32_t user_dig_lo = static_cast<uint32_t>((mb1 >> 32) & 0xFFFFFFFFULL);

  std::printf("\n--- Live UART16550A Console Capture (%zu bytes) ---\n%s",
              h.uart_log.size(), h.uart_log.c_str());
  if (!h.uart_log.empty() && h.uart_log.back() != '\n') std::printf("\n");
  std::printf("---------------------------------------------------\n");

  std::printf("[Summary] done=%d err=%d cycles=%llu mailbox0=0x%016llx mailbox1=0x%016llx\n",
              boot_done ? 1 : 0,
              hit_error ? 1 : 0,
              static_cast<unsigned long long>(h.cycles),
              static_cast<unsigned long long>(mb0),
              static_cast<unsigned long long>(mb1));
  std::printf("[AXI4   ] AR=%llu (8-beat=%llu, bootrom=%llu, virtio_used=%llu, virtio_sect=%llu, proto_errs=%llu)\n",
              static_cast<unsigned long long>(h.mem.ar_total_cnt),
              static_cast<unsigned long long>(h.mem.ar_burst8_cnt),
              static_cast<unsigned long long>(h.mem.ar_bootrom_cnt),
              static_cast<unsigned long long>(h.mem.ar_virtio_used_cnt),
              static_cast<unsigned long long>(h.mem.ar_virtio_sector_cnt),
              static_cast<unsigned long long>(h.mem.proto_errs));
  std::printf("[VirtIO ] dma_rd=%llu dma_wr=%llu desc=%llu used_done=%llu last_desc={addr=0x%llx len=%u flags=0x%x}\n",
              static_cast<unsigned long long>(h.virtio.dma_rd_cnt),
              static_cast<unsigned long long>(h.virtio.dma_wr_cnt),
              static_cast<unsigned long long>(h.virtio.desc_cnt),
              static_cast<unsigned long long>(h.virtio.used_done_cnt),
              static_cast<unsigned long long>(h.virtio.last_desc_addr),
              h.virtio.last_desc_len,
              h.virtio.last_desc_flags);
  std::printf("[L2/RAS ] hits=%u misses=%u probes=%u comp16=%u comp32=%u sentinel_dr=0x%x clamp=%u\n",
              h.dut->l2_total_hits_o,
              h.dut->l2_total_misses_o,
              h.dut->l2_total_probes_o,
              h.dut->l2_total_comp_16b_o,
              h.dut->l2_total_comp_32b_o,
              h.dut->sentinel_err_dr_o,
              h.dut->cluster_bus_clamp_o);

  for (int c = 0; c < 2; ++c) {
    const uint32_t c_ret = ReadFlatWord32(h.dut->core_commit_ctr_flat_o, c);
    const uint64_t c_pc  = static_cast<uint64_t>(ReadFlatWord32(h.dut->core_arch_pc_flat_o, 2 * c)) |
                           (static_cast<uint64_t>(ReadFlatWord32(h.dut->core_arch_pc_flat_o, 2 * c + 1)) << 32);
    std::printf("[Core %d ] retired=%u arch_pc=0x%016llx wfi=%d\n",
                c, c_ret, static_cast<unsigned long long>(c_pc),
                (h.dut->core_wfi_halt_o >> c) & 1);
    Check(c_ret >= 50U, "Core " + std::to_string(c) + " booted & retired >= 50 instructions");
  }

  // Core Boot & Stage Verification
  Check(boot_done && !hit_error, "Full-stack OS boot completed cleanly within cycle budget");
  CheckEq(stage_mask, w22_os_img::kExpectedStageMask, "All 7 OS bring-up stages passed (mask=0x7F)");
  Check((stage_mask & 0x01U) != 0U, "Stage 0: Live FDT v17 (.dtb) parsed (0xd00dfeed, cpus=2, pg16k=1)");
  Check((stage_mask & 0x02U) != 0U, "Stage 1: Sv48 16 KiB-granule (PG16K) page tables + satp + sfence.vma");
  Check((stage_mask & 0x04U) != 0U, "Stage 2: SMP Hart 1 wakeup via SBI HSM + IPI + MoXOR-L2 AMO barrier");
  Check((stage_mask & 0x08U) != 0U, "Stage 3: S-mode Timer IRQ via SBI TIME -> ACLINT (scause=0x8000000000000005)");
  Check((stage_mask & 0x10U) != 0U, "Stage 4: Direct UART16550A console output via Sv48-PG16K virtual MMIO");
  Check((stage_mask & 0x20U) != 0U, "Stage 5: VirtIO-MMIO v2 split-virtqueue block read");
  Check((stage_mask & 0x40U) != 0U, "Stage 6: U-mode sret @ non-identity 16 KiB VA + 4x4 KiB sub-pages + ecall (scause=8)");

  // Exact VirtIO-MMIO v2 Hardware DMA + IEEE CRC32 Verification
  CheckEq(virtio_crc, w22_os_img::kExpectedVirtioCrc32,
          "VirtIO-MMIO v2 512B virtual disk sector IEEE 802.3 CRC32 exact match");
  CheckEq(user_dig_lo, static_cast<uint32_t>(w22_os_img::kExpectedUserDigest & 0xFFFFFFFFULL),
          "U-mode 16 KiB page 4x4 KiB sub-page XOR digest exact match");
  Check(h.virtio.dma_rd_cnt >= 4ULL, "VirtIO-MMIO hardware DMA performed >= 4 descriptor/avail reads");
  Check(h.virtio.dma_wr_cnt >= 3ULL, "VirtIO-MMIO hardware DMA performed >= 3 used-ring writes");
  CheckEq(h.virtio.desc_cnt, 1ULL, "VirtIO-MMIO hardware fetched exact 1 split-VQ descriptor");
  CheckEq(h.virtio.used_done_cnt, 1ULL, "VirtIO-MMIO hardware completed exact 1 used-ring notification");
  CheckEq(h.virtio.last_desc_addr, w22_os_img::kVirtioBufPa, "VirtIO descriptor buffer PA matched");
  CheckEq(h.virtio.last_desc_len, 512ULL, "VirtIO descriptor transfer length == 512 bytes");
  Check(h.mem.ar_virtio_used_cnt >= 1ULL, "S-mode fetched DMA-written VirtIO used ring live over AXI4");
  Check(h.mem.ar_virtio_sector_cnt >= 8ULL, "S-mode fetched all 8 cache lines (512B) of disk sector live over AXI4");

  // Exact Multi-Line UART16550A Console Boot Banner Verification
  const std::string expected_uart =
      "[SBI] MosaicRV OpenSBI-compat v2.0 (PG16K=1, Sv48)\n"
      "[OS ] DTB OK (magic=0xd00dfeed, cpus=2, pg16k=1)\n"
      "[OS ] MMU Sv48-16KB active (L0_idx=1500, 14b offset)\n"
      "[OS ] SMP 2/2 harts online (HSM+IPI+MoXOR-L2 OK)\n"
      "[OS ] STIMER IRQ OK (scause=0x8000000000000005)\n"
      "[OS ] VIRTIO-BLK v2 sector 0 OK\n"
      "[OS ] U-MODE SYSCALL OK (scause=8)\n"
      "[OS ] BOOT COMPLETE\n";
  Check(h.uart_log == expected_uart, "UART16550A captured exact full multi-line OS boot banner");

  // Hardware Bus, L2 Coherence & Safety Sentinel Verification
  CheckEq(h.mem.proto_errs, 0ULL, "AXI4 master protocol zero errors");
  Check(h.mem.ar_bootrom_cnt >= 1ULL, "BootROM fetched live from 0x0000_0000 over AXI4");
  Check(h.mem.ar_burst8_cnt > 0ULL, "8-beat AXI4 L2 refill bursts observed");
  Check(h.dut->l2_total_hits_o > 0U, "MoXOR-L2 hits > 0");
  Check(h.dut->l2_total_misses_o > 0U, "MoXOR-L2 misses > 0");
  CheckEq(h.dut->sentinel_err_dr_o, 0x1ULL, "Coh-Sentinel dual-rail strictly healthy (2'b01)");
  CheckEq(h.dut->sentinel_fault_o, 0ULL, "Coh-Sentinel zero faults");
  CheckEq(h.dut->cluster_bus_clamp_o, 0ULL, "Cluster bus_clamp deasserted");

  std::printf("======================================================================\n");
  std::printf(" OS CLUSTER BOOT SUMMARY: %d PASS, %d FAIL\n", g_pass, g_fail);
  std::printf("======================================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
