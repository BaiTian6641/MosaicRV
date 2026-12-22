// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v31/tb_w22_os_cluster_boot.cpp -- Full-Stack Multi-Core OS & OpenSBI v2.0
// / Linux 6.x Pre-Flight Live Verilator Testbench on MosaicRV `w4_cluster_top`
//
// ZERO host VirtIO descriptor/avail pre-population (Astra §4.4 compliant):
//   - The entire 16 KiB VirtIO DMA page (0x800A_0000..0x800A_3FFF) is verified
//     strictly 0x00 prior to boot.
//   - Guest S-mode software dynamically writes 3-descriptor VirtIO-blk v1.2
//     chains (hdr -> data -> status), updates avail.ring / avail.idx, fences,
//     and rings QueueNotify. Write-through MoXOR-L2 commits all guest writes
//     live over AXI4 (`m_axi_aw`/`m_axi_w`/`m_axi_b`) before QueueNotify!
//   - Multi-sector READ + WRITE round-trip IEEE 802.3 CRC32 verified in guest SW.
//
// Supported CLI Modes (reusing one compiled Vw4_cluster_top binary):
//   (default)          : Wave 22 16KB-Sv48 SMP OS bringup + dynamic VirtIO DMA
//   --neg-corrupt-crc  : Negative control (1-bit DMA corruption -> clean fail, exit 1)
//   --neg-drop-notify  : Negative control (missing QueueNotify -> clean fail, exit 1)
//   --preflight-4k     : Real C supervisor micro-kernel in standard 4 KiB Sv48 mode
//   --preflight-16k    : Real C supervisor micro-kernel in 16 KiB PG16K Sv48 mode
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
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
#include "w22_preflight_c_data.h"

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint64_t kBootromBase      = 0x00000000ULL;
constexpr uint64_t kBootromSize      = 0x00001000ULL;  // 4 KiB
constexpr uint64_t kRamBase          = 0x80000000ULL;
constexpr uint64_t kRamSize          = 0x00200000ULL;  // 2 MiB (matches MOSAIC_RAM_SIZE)
constexpr uint64_t kSbiBootCfgPg16k  = 0x80004000ULL;
constexpr uint64_t kSbiNegCfgAddr    = 0x80004010ULL;
constexpr uint64_t kSbiSrstRecAddr   = 0x80005400ULL;
constexpr uint64_t kSbiCfg4kMagic    = 0x00004B04ULL;
constexpr uint64_t kSrstCleanMagic   = 0x5352535400000000ULL;

enum class RunMode {
  kWave22DynamicDma,
  kNegCorruptCrc,
  kNegDropNotify,
  kPreflight4k,
  kPreflight16k,
};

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

  uint64_t ar_total_cnt         = 0;
  uint64_t ar_burst8_cnt        = 0;
  uint64_t ar_bootrom_cnt       = 0;
  uint64_t ar_virtio_used_cnt   = 0;
  uint64_t ar_virtio_sector_cnt = 0;
  uint64_t aw_total_cnt         = 0;
  uint64_t aw_virtio_dma_cnt    = 0;
  uint64_t proto_errs           = 0;
  bool     virtio_dma_done_flag = false;

  bool     ar_prev_stall = false;
  uint64_t ar_prev_addr  = 0;
  uint8_t  ar_prev_len   = 0;
  uint64_t last_ar_addrs[8] = {};
  uint64_t last_aw_addrs[8] = {};
  size_t   last_ar_idx = 0;
  size_t   last_aw_idx = 0;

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

  void ReadBytes(uint64_t addr, uint8_t* dst, size_t len) const {
    if (addr >= kRamBase && (addr - kRamBase) + len <= ram.size()) {
      std::memcpy(dst, ram.data() + (addr - kRamBase), len);
    } else {
      std::memset(dst, 0, len);
    }
  }

  void WriteBytes(uint64_t addr, const uint8_t* src, size_t len) {
    if (addr >= kRamBase && (addr - kRamBase) + len <= ram.size()) {
      std::memcpy(ram.data() + (addr - kRamBase), src, len);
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

  uint32_t ReadWord32(uint64_t addr) const {
    uint64_t w = ReadWord64(addr & ~7ULL);
    return static_cast<uint32_t>((addr & 4ULL) ? (w >> 32) : (w & 0xFFFFFFFFULL));
  }

  uint16_t ReadWord16(uint64_t addr) const {
    uint64_t w = ReadWord64(addr & ~7ULL);
    return static_cast<uint16_t>((w >> ((addr & 6ULL) * 8ULL)) & 0xFFFFULL);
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
      last_ar_addrs[last_ar_idx++ & 7U] = rd_addr;
      if (rd_len == 7U) ++ar_burst8_cnt;
      if (rd_addr < kBootromSize) ++ar_bootrom_cnt;
      if (virtio_dma_done_flag) {
        if ((rd_addr & ~63ULL) == (w22_os_img::kVirtioUsedPa & ~63ULL)) {
          ++ar_virtio_used_cnt;
        }
        if ((rd_addr >= w22_os_img::kVirtioRbuf0Pa &&
             rd_addr < (w22_os_img::kVirtioRbuf0Pa + 512ULL)) ||
            (rd_addr >= w22_os_img::kVirtioRbuf12Pa &&
             rd_addr < (w22_os_img::kVirtioRbuf12Pa + 1024ULL))) {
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
      last_aw_addrs[last_aw_idx++ & 7U] = wr_addr;
      if (wr_addr >= w22_os_img::kVirtioDmaPagePa &&
          wr_addr < (w22_os_img::kVirtioDmaPagePa + 0x4000ULL)) {
        ++aw_virtio_dma_cnt;
      }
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
// Live VirtIO-MMIO v2 Multi-Sector 3-Descriptor Chain Virtual Block Backend
// Reads ALL descriptors, request headers, and WRITE payloads live from AXI4 DRAM!
// ============================================================================
struct VirtioBlkBackend {
  static constexpr size_t kNumSectors  = 4;
  static constexpr size_t kSectorBytes = 512;
  std::array<uint8_t, kNumSectors * kSectorBytes> disk{};

  bool     neg_corrupt_crc = false;
  bool     dma_rsp_pend    = false;
  uint64_t dma_rsp_val     = 0;
  uint64_t last_dma_rd_addr = 0;

  bool     used_pend     = false;
  uint8_t  used_q        = 0;
  uint16_t used_id       = 0;
  uint32_t used_len      = 0;

  uint64_t dma_rd_cnt          = 0;
  uint64_t dma_wr_cnt          = 0;
  uint64_t desc_cnt            = 0;
  uint64_t chain_descs_walked  = 0;
  uint64_t read_chains_cnt     = 0;
  uint64_t write_chains_cnt    = 0;
  uint64_t sectors_read_cnt    = 0;
  uint64_t sectors_written_cnt = 0;
  uint64_t used_done_cnt       = 0;
  uint64_t blk_proto_errs      = 0;

  VirtioBlkBackend() { ResetDisk(); }

  void ResetDisk() {
    disk.fill(0xEEU);
    std::memcpy(disk.data(), w22_os_img::kVirtioSector0Bytes, kSectorBytes);
  }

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

  struct DescEntry {
    uint64_t addr;
    uint32_t len;
    uint16_t flags;
    uint16_t next;
  };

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
        last_dma_rd_addr = addr;
        ++dma_rd_cnt;
      }
    }

    if (dut.virtio_desc_valid_o && dut.virtio_desc_ready_i) {
      ++desc_cnt;
      const uint16_t head_id = dut.virtio_desc_id_o;
      // Dynamically derive descriptor table PA from the hardware DMA read of desc[head_id]+8!
      const uint64_t desc_table_pa =
          (last_dma_rd_addr - 8ULL) - (static_cast<uint64_t>(head_id) * 16ULL);

      std::vector<DescEntry> chain;
      chain.push_back(DescEntry{
          dut.virtio_desc_addr_o,
          dut.virtio_desc_len_o,
          dut.virtio_desc_flags_o,
          dut.virtio_desc_next_o,
      });

      while ((chain.back().flags & 1U) != 0U && chain.size() < 8U) {
        uint16_t nxt = chain.back().next;
        uint64_t ea  = desc_table_pa + static_cast<uint64_t>(nxt) * 16ULL;
        uint64_t lo  = mem.ReadWord64(ea);
        uint64_t hi  = mem.ReadWord64(ea + 8ULL);
        chain.push_back(DescEntry{
            lo,
            static_cast<uint32_t>(hi & 0xFFFFFFFFULL),
            static_cast<uint16_t>((hi >> 32) & 0xFFFFULL),
            static_cast<uint16_t>((hi >> 48) & 0xFFFFULL),
        });
      }
      chain_descs_walked += chain.size();

      uint32_t bytes_written_to_guest = 0;
      if (chain.size() == 3U && chain[0].len == 16U && chain[2].len == 1U &&
          (chain[0].flags & 2U) == 0U && (chain[2].flags & 2U) != 0U) {
        const uint32_t req_type = mem.ReadWord32(chain[0].addr + 0ULL);
        const uint64_t sector   = mem.ReadWord64(chain[0].addr + 8ULL);
        const uint32_t data_len = chain[1].len;
        const uint64_t disk_off = sector * kSectorBytes;

        uint8_t status = 1U;  // VIRTIO_BLK_S_IOERR by default
        if ((data_len % kSectorBytes) == 0U &&
            disk_off + data_len <= disk.size()) {
          if (req_type == 0U && (chain[1].flags & 2U) != 0U) {
            // VIRTIO_BLK_T_IN (READ): copy disk -> guest AXI4 DRAM
            std::vector<uint8_t> tmp(disk.begin() + disk_off,
                                     disk.begin() + disk_off + data_len);
            if (neg_corrupt_crc && sector == 1U && tmp.size() > 17U) {
              tmp[17] ^= 0x01U;  // Negative control: inject 1-bit DMA corruption!
            }
            mem.WriteBytes(chain[1].addr, tmp.data(), tmp.size());
            status = 0U;  // VIRTIO_BLK_S_OK
            bytes_written_to_guest = data_len + 1U;
            ++read_chains_cnt;
            sectors_read_cnt += (data_len / kSectorBytes);
          } else if (req_type == 1U && (chain[1].flags & 2U) == 0U) {
            // VIRTIO_BLK_T_OUT (WRITE): read live guest AXI4 DRAM -> disk
            mem.ReadBytes(chain[1].addr, disk.data() + disk_off, data_len);
            status = 0U;  // VIRTIO_BLK_S_OK
            bytes_written_to_guest = 1U;
            ++write_chains_cnt;
            sectors_written_cnt += (data_len / kSectorBytes);
          } else {
            ++blk_proto_errs;
          }
        } else {
          ++blk_proto_errs;
        }
        mem.WriteBytes(chain[2].addr, &status, 1);
      } else {
        ++blk_proto_errs;
      }

      used_pend = true;
      used_q    = static_cast<uint8_t>(dut.virtio_desc_queue_o & 1U);
      used_id   = head_id;
      used_len  = bytes_written_to_guest;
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
    dut->pg16k_en_i                = 0;  // Dynamically configured by M-mode SBI via CSR 0x7C2!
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

  void LoadImage(RunMode mode) {
    std::fill(mem.bootrom.begin(), mem.bootrom.end(), 0);
    std::fill(mem.ram.begin(), mem.ram.end(), 0);
    virtio.ResetDisk();
    virtio.neg_corrupt_crc = (mode == RunMode::kNegCorruptCrc);

    // BootROM & OpenSBI v2.0 M-mode firmware are shared across ALL modes!
    mem.LoadRegion(w22_os_img::kBootromBase,
                   w22_os_img::kBootromBytes,
                   sizeof(w22_os_img::kBootromBytes));
    mem.LoadRegion(w22_os_img::kSbiBase,
                   w22_os_img::kSbiBytes,
                   sizeof(w22_os_img::kSbiBytes));

    if (mode == RunMode::kPreflight4k || mode == RunMode::kPreflight16k) {
      mem.LoadRegion(w22_preflight_c::kKernelBase,
                     w22_preflight_c::kPreflightKernelBytes,
                     sizeof(w22_preflight_c::kPreflightKernelBytes));
      mem.LoadRegion(w22_preflight_c::kUserTasksPa,
                     w22_preflight_c::kPreflightUserBytes,
                     sizeof(w22_preflight_c::kPreflightUserBytes));
      if (mode == RunMode::kPreflight4k) {
        mem.WriteWord64(kSbiBootCfgPg16k, kSbiCfg4kMagic, 0xFF);
        mem.LoadRegion(w22_os_img::kDtbPa,
                       w22_os_img::kDtb4kBytes,
                       sizeof(w22_os_img::kDtb4kBytes));
      } else {
        mem.LoadRegion(w22_os_img::kDtbPa,
                       w22_os_img::kDtbBytes,
                       sizeof(w22_os_img::kDtbBytes));
      }
    } else {
      mem.LoadRegion(w22_os_img::kKernelBase,
                     w22_os_img::kKernelBytes,
                     sizeof(w22_os_img::kKernelBytes));
      mem.LoadRegion(w22_os_img::kUserPagePa,
                     w22_os_img::kUserPageBytes,
                     sizeof(w22_os_img::kUserPageBytes));
      mem.LoadRegion(w22_os_img::kDtbPa,
                     w22_os_img::kDtbBytes,
                     sizeof(w22_os_img::kDtbBytes));
      if (mode == RunMode::kNegDropNotify) {
        mem.WriteWord64(kSbiNegCfgAddr, 1ULL, 0xFF);
      }
    }
    // ZERO host pre-population of VirtIO descriptors, avail ring, used ring, or buffers!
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

const char* ModeName(RunMode m) {
  switch (m) {
    case RunMode::kWave22DynamicDma: return "WAVE22_DYNAMIC_DMA (16KB Sv48 ASM)";
    case RunMode::kNegCorruptCrc:    return "NEG_CONTROL_CORRUPT_CRC";
    case RunMode::kNegDropNotify:    return "NEG_CONTROL_DROP_NOTIFY";
    case RunMode::kPreflight4k:      return "LINUX_OPENSBI_PREFLIGHT_4KB (C Kernel)";
    case RunMode::kPreflight16k:     return "LINUX_OPENSBI_PREFLIGHT_16KB (C Kernel)";
  }
  return "UNKNOWN";
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  RunMode mode = RunMode::kWave22DynamicDma;
  for (int i = 1; i < argc; ++i) {
    std::string arg(argv[i]);
    if (arg == "--neg-corrupt-crc") {
      mode = RunMode::kNegCorruptCrc;
    } else if (arg == "--neg-drop-notify") {
      mode = RunMode::kNegDropNotify;
    } else if (arg == "--preflight-4k") {
      mode = RunMode::kPreflight4k;
    } else if (arg == "--preflight-16k") {
      mode = RunMode::kPreflight16k;
    }
  }

  std::printf("======================================================================\n");
  std::printf(" MosaicRV OS & OpenSBI v2.0 / Linux 6.x Live Cluster Verification\n");
  std::printf(" Mode: %s\n", ModeName(mode));
  std::printf(" DUT : w4_cluster_top (2C/2B, MoXOR-L2 WT, ACLINT, PLIC, AIA, VirtIO)\n");
  std::printf("======================================================================\n");

  OsClusterHarness h;
  h.LoadImage(mode);

  // Strictly prove ZERO host pre-population across the ENTIRE 16 KiB VirtIO DMA page!
  bool virtio_page_strictly_zero = true;
  for (uint64_t a = w22_os_img::kVirtioDmaPagePa;
       a < w22_os_img::kVirtioDmaPagePa + 0x4000ULL; a += 8ULL) {
    if (h.mem.ReadWord64(a) != 0ULL) {
      virtio_page_strictly_zero = false;
      break;
    }
  }
  Check(virtio_page_strictly_zero,
        "ENTIRE 16 KiB VirtIO DMA page (desc/avail/used/hdr/stat/wbuf/rbuf) strictly ZERO before boot");

  h.Reset();

  const uint64_t expected_done_hi =
      (mode == RunMode::kPreflight4k)  ? w22_preflight_c::kDoneMagic4kHi :
      (mode == RunMode::kPreflight16k) ? w22_preflight_c::kDoneMagic16kHi :
                                         w22_os_img::kDoneMagicHi;

  bool boot_done = false;
  bool hit_error = false;
  uint32_t prev_ret0 = 0, prev_ret1 = 0;
  uint64_t prev_bus_ops = 0;
  uint64_t stall_cycs = 0;
  constexpr uint64_t kMaxCycles = 1200000ULL;

  for (uint64_t cyc = 0; cyc < kMaxCycles; ++cyc) {
    h.Tick();
    const uint64_t mb0_hi = h.dut->mailbox0_o & 0xFFFFFFFF00000000ULL;
    if (mb0_hi == expected_done_hi) {
      // Allow SBI_EXT_SRST clean shutdown (WCB + L1D/L2 CBO flush) + UART16550A TX FIFO drain to complete
      for (int k = 0; k < 1024; ++k) h.Tick();
      boot_done = true;
      break;
    }
    if (mb0_hi == 0xDEAD000000000000ULL ||
        mb0_hi == 0xBAD5000000000000ULL ||
        mb0_hi == 0xFA11000000000000ULL) {
      for (int k = 0; k < 64; ++k) h.Tick();
      hit_error = true;
      break;
    }
    if ((cyc & 0xFFULL) == 0xFFULL) {
      uint32_t r0 = ReadFlatWord32(h.dut->core_commit_ctr_flat_o, 0);
      uint32_t r1 = ReadFlatWord32(h.dut->core_commit_ctr_flat_o, 1);
      uint64_t bus_ops = h.mem.ar_total_cnt + h.mem.aw_total_cnt;
      if (r0 == prev_ret0 && r1 == prev_ret1 && bus_ops == prev_bus_ops) {
        stall_cycs += 256;
        if (stall_cycs >= 30000ULL) {
          std::fprintf(stderr, "  [WATCHDOG] No retire or AXI4 progress for 30k cycles at cyc=%llu (ret0=%u ret1=%u)\n",
                       static_cast<unsigned long long>(cyc), r0, r1);
          std::fprintf(stderr, "  [WATCHDOG] last AR:");
          for (int k = 0; k < 8; ++k) std::fprintf(stderr, " 0x%llx", static_cast<unsigned long long>(h.mem.last_ar_addrs[k]));
          std::fprintf(stderr, "\n  [WATCHDOG] last AW:");
          for (int k = 0; k < 8; ++k) std::fprintf(stderr, " 0x%llx", static_cast<unsigned long long>(h.mem.last_aw_addrs[k]));
          std::fprintf(stderr, "\n");
          break;
        }
      } else {
        prev_ret0 = r0;
        prev_ret1 = r1;
        prev_bus_ops = bus_ops;
        stall_cycs = 0;
      }
    }
  }

  const uint64_t mb0 = h.dut->mailbox0_o;
  const uint64_t mb1 = h.dut->mailbox1_o;
  const uint64_t srst_rec = h.mem.ReadWord64(kSbiSrstRecAddr);

  std::printf("\n--- Live UART16550A Console Capture (%zu bytes) ---\n%s",
              h.uart_log.size(), h.uart_log.c_str());
  if (!h.uart_log.empty() && h.uart_log.back() != '\n') std::printf("\n");
  std::printf("---------------------------------------------------\n");

  std::printf("[Summary] done=%d err=%d cycles=%llu mb0=0x%016llx mb1=0x%016llx srst=0x%016llx\n",
              boot_done ? 1 : 0, hit_error ? 1 : 0,
              static_cast<unsigned long long>(h.cycles),
              static_cast<unsigned long long>(mb0),
              static_cast<unsigned long long>(mb1),
              static_cast<unsigned long long>(srst_rec));
  std::printf("[AXI4   ] AR=%llu (8-beat=%llu, bootrom=%llu, v_used=%llu, v_sect=%llu) AW=%llu (v_dma=%llu) proto_errs=%llu\n",
              static_cast<unsigned long long>(h.mem.ar_total_cnt),
              static_cast<unsigned long long>(h.mem.ar_burst8_cnt),
              static_cast<unsigned long long>(h.mem.ar_bootrom_cnt),
              static_cast<unsigned long long>(h.mem.ar_virtio_used_cnt),
              static_cast<unsigned long long>(h.mem.ar_virtio_sector_cnt),
              static_cast<unsigned long long>(h.mem.aw_total_cnt),
              static_cast<unsigned long long>(h.mem.aw_virtio_dma_cnt),
              static_cast<unsigned long long>(h.mem.proto_errs));
  std::printf("[VirtIO ] dma_rd=%llu dma_wr=%llu chains=%llu descs_walked=%llu rd_chains=%llu wr_chains=%llu sec_rd=%llu sec_wr=%llu used_done=%llu errs=%llu\n",
              static_cast<unsigned long long>(h.virtio.dma_rd_cnt),
              static_cast<unsigned long long>(h.virtio.dma_wr_cnt),
              static_cast<unsigned long long>(h.virtio.desc_cnt),
              static_cast<unsigned long long>(h.virtio.chain_descs_walked),
              static_cast<unsigned long long>(h.virtio.read_chains_cnt),
              static_cast<unsigned long long>(h.virtio.write_chains_cnt),
              static_cast<unsigned long long>(h.virtio.sectors_read_cnt),
              static_cast<unsigned long long>(h.virtio.sectors_written_cnt),
              static_cast<unsigned long long>(h.virtio.used_done_cnt),
              static_cast<unsigned long long>(h.virtio.blk_proto_errs));
  std::printf("[L2/RAS ] hits=%u misses=%u probes=%u comp16=%u comp32=%u sentinel_dr=0x%x clamp=%u\n",
              h.dut->l2_total_hits_o, h.dut->l2_total_misses_o,
              h.dut->l2_total_probes_o, h.dut->l2_total_comp_16b_o,
              h.dut->l2_total_comp_32b_o, h.dut->sentinel_err_dr_o,
              h.dut->cluster_bus_clamp_o);

  for (int c = 0; c < 2; ++c) {
    const uint32_t c_ret = ReadFlatWord32(h.dut->core_commit_ctr_flat_o, c);
    const uint64_t c_pc  = static_cast<uint64_t>(ReadFlatWord32(h.dut->core_arch_pc_flat_o, 2 * c)) |
                           (static_cast<uint64_t>(ReadFlatWord32(h.dut->core_arch_pc_flat_o, 2 * c + 1)) << 32);
    std::printf("[Core %d ] retired=%u arch_pc=0x%016llx wfi=%d\n",
                c, c_ret, static_cast<unsigned long long>(c_pc),
                (h.dut->core_wfi_halt_o >> c) & 1);
  }

  // Negative-control modes: MUST fail cleanly (hit_error=1, non-zero exit code!)
  if (mode == RunMode::kNegCorruptCrc) {
    bool caught_crc = (hit_error && !boot_done && mb0 == 0xFA1100000000C321ULL);
    std::printf("[NEG-CTRL] Corrupted DMA CRC32 detected cleanly: %s (mb0=0x%016llx)\n",
                caught_crc ? "CAUGHT_CLEANLY" : "UNEXPECTED",
                static_cast<unsigned long long>(mb0));
    return caught_crc ? 1 : 2;
  }
  if (mode == RunMode::kNegDropNotify) {
    bool caught_notify = (hit_error && !boot_done &&
                          mb0 == 0xFA1100000000D001ULL &&
                          h.virtio.desc_cnt == 0ULL &&
                          h.virtio.used_done_cnt == 0ULL);
    std::printf("[NEG-CTRL] Missing QueueNotify detected cleanly: %s (mb0=0x%016llx, desc=%llu, used=%llu)\n",
                caught_notify ? "CAUGHT_CLEANLY" : "UNEXPECTED",
                static_cast<unsigned long long>(mb0),
                static_cast<unsigned long long>(h.virtio.desc_cnt),
                static_cast<unsigned long long>(h.virtio.used_done_cnt));
    return caught_notify ? 1 : 2;
  }

  // Common live hardware assertions across positive modes (Wave22 + Preflight 4K/16K)
  Check(boot_done && !hit_error, "Full-stack OS bringup completed cleanly within cycle budget");
  CheckEq(h.mem.proto_errs, 0ULL, "AXI4 master protocol zero errors");
  Check(h.mem.ar_bootrom_cnt >= 1ULL, "BootROM fetched live from 0x0000_0000 over AXI4");
  Check(h.mem.ar_burst8_cnt > 0ULL, "8-beat AXI4 L2 refill bursts observed");
  Check(h.mem.aw_total_cnt > 0ULL, "Write-through MoXOR-L2 emitted live AXI4 AW/W writes");
  Check(h.mem.aw_virtio_dma_cnt >= 16ULL,
        "Guest S-mode dynamically wrote VirtIO descriptors, avail ring & 1024B payload live over AXI4");
  CheckEq(h.virtio.blk_proto_errs, 0ULL, "VirtIO-blk v1.2 3-descriptor chain protocol zero errors");
  CheckEq(h.virtio.desc_cnt, 4ULL, "VirtIO-MMIO hardware fetched exact 4 split-VQ chains");
  CheckEq(h.virtio.chain_descs_walked, 12ULL, "VirtIO-blk walked exact 12 chained descriptors (4 x 3-desc)");
  CheckEq(h.virtio.read_chains_cnt, 2ULL, "VirtIO-blk executed 2 READ chains (s0 + multi-sector s1+s2)");
  CheckEq(h.virtio.write_chains_cnt, 2ULL, "VirtIO-blk executed 2 WRITE chains (s1 + s2)");
  CheckEq(h.virtio.sectors_read_cnt, 3ULL, "VirtIO-blk read 3 total sectors (512B + 1024B)");
  CheckEq(h.virtio.sectors_written_cnt, 2ULL, "VirtIO-blk wrote 2 total sectors (s1 + s2)");
  CheckEq(h.virtio.used_done_cnt, 4ULL, "VirtIO-MMIO hardware completed exact 4 used-ring updates");
  Check(h.mem.ar_virtio_used_cnt >= 4ULL, "S-mode fetched DMA-written VirtIO used ring live over AXI4 >= 4x");
  Check(h.mem.ar_virtio_sector_cnt >= 24ULL, "S-mode fetched all 24 cache lines (1536B) of read sectors over AXI4");
  Check(std::memcmp(h.virtio.disk.data() + 512,
                    w22_os_img::kVirtioExpectedSectors12Bytes, 1024) == 0,
        "Virtual disk Sectors 1+2 match guest-synthesized 1024B write payload byte-for-byte");
  CheckEq(srst_rec, kSrstCleanMagic, "OpenSBI v2.0 SBI_EXT_SRST clean shutdown recorded live in DRAM");

  for (int c = 0; c < 2; ++c) {
    const uint32_t c_ret = ReadFlatWord32(h.dut->core_commit_ctr_flat_o, c);
    Check(c_ret >= 50U, "Core " + std::to_string(c) + " booted & retired >= 50 instructions");
  }

  Check(h.dut->l2_total_hits_o > 0U, "MoXOR-L2 hits > 0");
  Check(h.dut->l2_total_misses_o > 0U, "MoXOR-L2 misses > 0");
  CheckEq(h.dut->sentinel_err_dr_o, 0x1ULL, "Coh-Sentinel dual-rail strictly healthy (2'b01)");
  CheckEq(h.dut->sentinel_fault_o, 0ULL, "Coh-Sentinel zero faults");
  CheckEq(h.dut->cluster_bus_clamp_o, 0ULL, "Cluster bus_clamp deasserted");

  const uint32_t stage_mask = static_cast<uint32_t>(mb0 & 0xFFFFFFFFULL);
  const uint32_t virtio_crc = static_cast<uint32_t>(mb1 & 0xFFFFFFFFULL);
  CheckEq(virtio_crc, w22_os_img::kExpectedVirtioCrc32,
          "VirtIO-MMIO v2 Sector 0 IEEE 802.3 CRC32 exact match");

  if (mode == RunMode::kWave22DynamicDma) {
    const uint32_t user_dig_lo = static_cast<uint32_t>((mb1 >> 32) & 0xFFFFFFFFULL);
    const uint32_t rt_crc = static_cast<uint32_t>(h.mem.ReadWord64(0x80025488ULL) & 0xFFFFFFFFULL);
    CheckEq(stage_mask, w22_os_img::kExpectedStageMask, "All 7 Wave 22 stages passed (mask=0x7F)");
    CheckEq(rt_crc, w22_os_img::kExpectedVirtioRtCrc32,
            "Multi-sector (1024B) WRITE->READ round-trip IEEE 802.3 CRC32 exact match");
    CheckEq(user_dig_lo, static_cast<uint32_t>(w22_os_img::kExpectedUserDigest & 0xFFFFFFFFULL),
            "U-mode 16 KiB page 4x4 KiB sub-page XOR digest exact match");

    const std::string expected_uart =
        "[SBI] MosaicRV OpenSBI-compat v2.0 (PG16K=1, Sv48, Sstc)\n"
        "[OS ] DTB OK (magic=0xd00dfeed, cpus=2, pg16k=1)\n"
        "[OS ] MMU Sv48-16KB active (L0_idx=1500, 14b offset)\n"
        "[OS ] SMP 2/2 harts online (HSM+IPI+MoXOR-L2 OK)\n"
        "[OS ] STIMER IRQ OK (scause=0x8000000000000005)\n"
        "[OS ] VIRTIO-BLK v2 dynamic DMA (RD s0 + WR s1/s2 + RD s1+s2 CRC32 OK)\n"
        "[OS ] U-MODE SYSCALL OK (scause=8)\n"
        "[OS ] BOOT COMPLETE\n";
    Check(h.uart_log == expected_uart, "UART16550A captured exact full multi-line OS boot banner");
  } else {
    const bool is_16k = (mode == RunMode::kPreflight16k);
    const uint32_t hi_meta    = static_cast<uint32_t>((mb1 >> 32) & 0xFFFFFFFFULL);
    const uint32_t cow_cnt    = (hi_meta >> 24) & 0xFFU;
    const uint32_t preempt_sw = (hi_meta >> 16) & 0xFFU;
    const uint32_t timer_cnt  = (hi_meta >> 8) & 0xFFU;
    const uint32_t mode_pg16k = hi_meta & 0xFFU;

    CheckEq(stage_mask, w22_preflight_c::kExpectedMask, "All 8 C preflight stages passed (mask=0xFF)");
    CheckEq(mode_pg16k, is_16k ? 1ULL : 0ULL, "Kernel confirmed active hardware page granule");
    CheckEq(cow_cnt, 1ULL, "U-mode CoW store page fault (scause=15) handled exactly once");
    CheckEq(preempt_sw, 2ULL, "Preemptive Task A <-> Task B context switches == 2");
    Check(timer_cnt >= 3ULL, "Sstc stimecmp timer IRQs >= 3 (SBI_TIME + direct Sstc + U-mode preempt)");

    const std::string expected_uart = is_16k
        ? "[PF ] OpenSBI v2.0 + Linux 6.x C Preflight (Sv48 16KB PG16K)\n"
          "[PF ] MMU Sv48-16KB active (L0_idx=1500)\n"
          "[PF ] SMP HSM+IPI+LRSC+Zacas+RFENCE+HSM_STOP OK\n"
          "[PF ] TIMER SBI_TIME + direct Sstc stimecmp OK\n"
          "[PF ] VIRTIO-BLK C dynamic DMA RD+WR+CRC32 OK\n"
          "[PF ] U-MODE CoW(scause=15)+PREEMPT(A<->B)+ECALL OK\n"
          "[PF ] PREFLIGHT COMPLETE -> SBI_EXT_SRST SHUTDOWN\n"
        : "[PF ] OpenSBI v2.0 + Linux 6.x C Preflight (Sv48 4KB standard)\n"
          "[PF ] MMU Sv48-4KB active (9b VPNs, 12b offset)\n"
          "[PF ] SMP HSM+IPI+LRSC+Zacas+RFENCE+HSM_STOP OK\n"
          "[PF ] TIMER SBI_TIME + direct Sstc stimecmp OK\n"
          "[PF ] VIRTIO-BLK C dynamic DMA RD+WR+CRC32 OK\n"
          "[PF ] U-MODE CoW(scause=15)+PREEMPT(A<->B)+ECALL OK\n"
          "[PF ] PREFLIGHT COMPLETE -> SBI_EXT_SRST SHUTDOWN\n";
    Check(h.uart_log == expected_uart, "UART16550A captured exact full C preflight boot log");
  }

  std::printf("======================================================================\n");
  std::printf(" OS CLUSTER BOOT SUMMARY (%s): %d PASS, %d FAIL\n", ModeName(mode), g_pass, g_fail);
  std::printf("======================================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
