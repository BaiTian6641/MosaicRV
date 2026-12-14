// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_v51_core_redteam.cpp -- Cycle-Accurate Core Red-Team Harness (`mcu_core_top`)
//
// Executes `fw_v51_redteam.bin` on `mcu_core_top` (supports Base FPGA RTL,
// `-GOPT3_RESCHED_EN=0` golden reference, and 55 nm ASIC Overrides with
// `-DICS55_POISON_INIT` / `-DICS55_X_INIT`!) to verify:
//   - Test 1 (`P0-1`): `test_v5_t2_swap_oob_precise_trap`
//   - Test 2 (`P0-2`, `P1-5`): `test_armv7m_rrx_64bit_shift_and_dfe`
//   - Test 4 (`P1-1`, `P1-4`): `test_npipe_mem_err_p1_fp_squash_and_zacas_fail_ro`
//   - Test 5A (`P1-2`): `test_asic_4state_xinit_cross_guest_isolation`
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "verilated.h"
#include "Vmcu_core_top.h"

static constexpr uint64_t RAM_BASE = 0x40000000ULL;
static constexpr size_t   RAM_SIZE = 1024 * 1024; // 1 MiB

static constexpr uint64_t MMIO_BASE          = 0x80000000ULL;
static constexpr uint64_t MMIO_FAULT_2CYC    = 0x80000010ULL;
static constexpr uint64_t MMIO_FAULT_8CYC    = 0x80000020ULL;
static constexpr uint64_t MMIO_OK_8CYC       = 0x80000030ULL;
static constexpr uint64_t MMIO_ZACAS_RO      = 0x80000040ULL;
static constexpr uint64_t MMIO_ZACAS_DMA     = 0x80000050ULL;
static constexpr uint64_t MMIO_ZACAS_RW      = 0x80000060ULL;
static constexpr uint64_t MMIO_GUEST_AXIERR  = 0x80000070ULL;

static constexpr uint64_t MMIO_DONE          = 0x80001000ULL;
static constexpr uint64_t MMIO_PUTCHAR       = 0x80001008ULL;
static constexpr uint64_t MMIO_PASS_CNT      = 0x80001010ULL;
static constexpr uint64_t MMIO_FAIL_CNT      = 0x80001018ULL;
static constexpr uint64_t MMIO_RO_AW_CNT     = 0x80001020ULL;
static constexpr uint64_t MMIO_DMA_MEM_VAL   = 0x80001028ULL;
static constexpr uint64_t MMIO_DMA_ARM       = 0x80001030ULL;
static constexpr uint64_t MMIO_MTI_ARM       = 0x800010E8ULL; // write N: fire irq_mtip_i after N cycles
static constexpr uint64_t MMIO_MTI_CLR       = 0x800010F0ULL; // clear irq_mtip_i

struct CoreSim {
  Vmcu_core_top        dut;
  std::vector<uint8_t> ram;

  // IMEM AXI4 state (bursts of 1 or 4 beats)
  bool     im_busy  = false;
  uint64_t im_addr  = 0;
  uint8_t  im_len   = 0;
  uint8_t  im_beat  = 0;
  int      im_wait  = 0;

  // DMEM AXI4 Read state
  bool     dr_busy  = false;
  uint64_t dr_addr  = 0;
  int      dr_wait  = 0;
  uint64_t dr_data  = 0;
  uint8_t  dr_resp  = 0;

  // DMEM AXI4 Write state
  bool     dw_aw_got = false;
  bool     dw_w_got  = false;
  uint64_t dw_addr   = 0;
  uint64_t dw_data   = 0;
  uint8_t  dw_strb   = 0;
  bool     dw_b_pend = false;
  uint8_t  dw_b_resp = 0;

  // Testbench sideband telemetry & fault/DMA/IRQ injectors
  uint64_t zacas_ro_val  = 0x1122334488776655ULL;
  uint64_t zacas_ro_aw   = 0;
  uint64_t zacas_dma_val = 0x0000000012345678ULL;
  uint64_t zacas_dma_inj = 0x00000000DEADC0DEULL;
  bool     zacas_dma_arm = false;
  int      zacas_dma_cnt = -1;
  uint64_t zacas_rw_val  = 0x00000000CAFE0001ULL;

  int      mti_countdown = -1;
  bool     mti_asserted  = false;

  bool     done          = false;
  uint64_t pass_cnt      = 0;
  uint64_t fail_cnt      = 0;
  uint64_t cyc           = 0;

  CoreSim() : ram(RAM_SIZE, 0) {
    dut.clk_i                = 0;
    dut.rst_i                = 1;
    dut.imem_arready_i       = 0;
    dut.imem_rvalid_i        = 0;
    dut.imem_rdata_i         = 0;
    dut.imem_rresp_i         = 0;
    dut.imem_rlast_i         = 0;
    dut.dmem_arready_i       = 0;
    dut.dmem_rvalid_i        = 0;
    dut.dmem_rdata_i         = 0;
    dut.dmem_rresp_i         = 0;
    dut.dmem_rlast_i         = 0;
    dut.dmem_fill256_valid_i = 0;
    for (int i = 0; i < 8; ++i) dut.dmem_fill256_data_i[i] = 0;
    dut.dmem_awready_i       = 0;
    dut.dmem_wready_i        = 0;
    dut.dmem_bvalid_i        = 0;
    dut.dmem_bresp_i         = 0;
    dut.l0_en_i              = 1;
    dut.l0_dtcm_en_i         = 0;
    dut.l0_flash_inv_i       = 0;
    dut.l0_domain_id_i       = 0;
    dut.l0_clear_ctrs_i      = 0;
    dut.bram_if_dat_i        = 0x0000001300000013ULL;
    dut.irq_msip_i           = 0;
    dut.irq_mtip_i           = 0;
    dut.irq_meip_i           = 0;
    dut.mtime_i              = 0;
  }

  uint64_t ram_read64(uint64_t addr) const {
    uint64_t a = addr & ~7ULL;
    if (a >= RAM_BASE && (a - RAM_BASE + 8) <= RAM_SIZE) {
      uint64_t v = 0;
      std::memcpy(&v, &ram[a - RAM_BASE], 8);
      return v;
    }
    return 0ULL;
  }

  void ram_write64(uint64_t addr, uint64_t data, uint8_t strb) {
    uint64_t a = addr & ~7ULL;
    if (a >= RAM_BASE && (a - RAM_BASE + 8) <= RAM_SIZE) {
      size_t off = size_t(a - RAM_BASE);
      for (int b = 0; b < 8; ++b) {
        if ((strb >> b) & 1U) ram[off + b] = uint8_t((data >> (b * 8)) & 0xFFU);
      }
    }
  }

  void load_bin(const std::string& path) {
    std::ifstream f(path, std::ios::binary);
    if (!f) {
      std::fprintf(stderr, "FATAL: cannot open %s\n", path.c_str());
      std::exit(2);
    }
    f.seekg(0, std::ios::end);
    size_t sz = size_t(f.tellg());
    f.seekg(0, std::ios::beg);
    if (sz > RAM_SIZE) {
      std::fprintf(stderr, "FATAL: binary too large (%zu)\n", sz);
      std::exit(2);
    }
    f.read(reinterpret_cast<char*>(ram.data()), std::streamsize(sz));
  }

  void tick() {
    // 1. Drive AXI4 Slave & IRQ outputs before rising edge
    dut.imem_arready_i       = im_busy ? 0 : 1;
    bool im_r_now            = im_busy && (im_wait == 0);
    dut.imem_rvalid_i        = im_r_now ? 1 : 0;
    dut.imem_rdata_i         = im_r_now ? ram_read64(im_addr + uint64_t(im_beat) * 8ULL) : 0ULL;
    dut.imem_rresp_i         = 0;
    dut.imem_rlast_i         = (im_r_now && (im_beat == im_len)) ? 1 : 0;

    dut.dmem_arready_i       = dr_busy ? 0 : 1;
    bool dr_r_now            = dr_busy && (dr_wait == 0);
    dut.dmem_rvalid_i        = dr_r_now ? 1 : 0;
    dut.dmem_rdata_i         = dr_r_now ? dr_data : 0ULL;
    dut.dmem_rresp_i         = dr_r_now ? dr_resp : 0;
    dut.dmem_rlast_i         = dr_r_now ? 1 : 0;
    dut.dmem_fill256_valid_i = 0;
    for (int i = 0; i < 8; ++i) dut.dmem_fill256_data_i[i] = 0;

    dut.dmem_awready_i       = (!dw_aw_got && !dw_b_pend) ? 1 : 0;
    dut.dmem_wready_i        = (!dw_w_got  && !dw_b_pend) ? 1 : 0;
    dut.dmem_bvalid_i        = dw_b_pend ? 1 : 0;
    dut.dmem_bresp_i         = dw_b_pend ? dw_b_resp : 0;

    dut.irq_msip_i           = 0;
    dut.irq_meip_i           = 0;
    dut.irq_mtip_i           = mti_asserted ? 1 : 0;
    dut.mtime_i              = cyc;

    dut.eval();

    // Sample master handshakes before clock edge
    bool im_ar_fire = dut.imem_arvalid_o && dut.imem_arready_i;
    uint64_t im_ar_a = dut.imem_araddr_o;
    uint8_t  im_ar_l = dut.imem_arlen_o;
    bool im_r_fire  = dut.imem_rvalid_i && dut.imem_rready_o;

    bool dr_ar_fire = dut.dmem_arvalid_o && dut.dmem_arready_i;
    uint64_t dr_ar_a = dut.dmem_araddr_o;
    bool dr_r_fire  = dut.dmem_rvalid_i && dut.dmem_rready_o;

    bool dw_aw_fire = dut.dmem_awvalid_o && dut.dmem_awready_i;
    uint64_t dw_aw_a = dut.dmem_awaddr_o;
    bool dw_w_fire  = dut.dmem_wvalid_o && dut.dmem_wready_i;
    uint64_t dw_w_d = dut.dmem_wdata_o;
    uint8_t  dw_w_s = dut.dmem_wstrb_o;
    bool dw_b_fire  = dut.dmem_bvalid_i && dut.dmem_bready_o;

    // Clock edge
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    ++cyc;

    // Timer IRQ countdown
    if (mti_countdown > 0) {
      mti_countdown--;
      if (mti_countdown == 0) mti_asserted = true;
    }

    // Concurrent DMA injection countdown (fires 1 cycle after AMOCAS reads MMIO_ZACAS_DMA!)
    if (zacas_dma_cnt > 0) {
      zacas_dma_cnt--;
      if (zacas_dma_cnt == 0) {
        zacas_dma_val = zacas_dma_inj;
        zacas_dma_arm = false;
      }
    }

    // Update IMEM FSM
    if (im_r_fire) {
      if (im_beat == im_len) {
        im_busy = false;
      } else {
        im_beat++;
      }
    } else if (im_busy && im_wait > 0) {
      im_wait--;
    }
    if (im_ar_fire) {
      im_busy = true;
      im_addr = im_ar_a & ~7ULL;
      im_len  = im_ar_l;
      im_beat = 0;
      im_wait = 1;
    }

    // Update DMEM Read FSM
    if (dr_r_fire) {
      dr_busy = false;
    } else if (dr_busy && dr_wait > 0) {
      dr_wait--;
    }
    if (dr_ar_fire) {
      dr_busy = true;
      dr_addr = dr_ar_a & ~7ULL;
      dr_resp = 0;
      dr_wait = 1;
      if (dr_addr == MMIO_FAULT_2CYC) {
        dr_wait = 1; // 2 cycles total after AR
        dr_data = 0xBAD0BAD0BAD0BAD0ULL;
        dr_resp = 2; // SLVERR
      } else if (dr_addr == MMIO_FAULT_8CYC) {
        dr_wait = 7; // 8 cycles total -> exercises Pipe-1 FP hold latch!
        dr_data = 0xBAD8BAD8BAD8BAD8ULL;
        dr_resp = 2; // SLVERR
      } else if (dr_addr == MMIO_OK_8CYC) {
        dr_wait = 7; // 8 cycles valid -> exercises Pipe-1 FP hold latch commit!
        dr_data = 0x1357246813572468ULL;
        dr_resp = 0;
      } else if (dr_addr == MMIO_ZACAS_RO) {
        dr_wait = 1;
        dr_data = zacas_ro_val;
        dr_resp = 0;
      } else if (dr_addr == MMIO_ZACAS_DMA) {
        dr_wait = 1;
        dr_data = zacas_dma_val;
        dr_resp = 0;
        if (zacas_dma_arm) zacas_dma_cnt = 1; // DMA writes right as AMOCAS enters CALC!
      } else if (dr_addr == MMIO_ZACAS_RW) {
        dr_wait = 1;
        dr_data = zacas_rw_val;
        dr_resp = 0;
      } else if (dr_addr == MMIO_GUEST_AXIERR) {
        dr_wait = 3; // Multi-cycle guest AXI SLVERR for T2-SWAP MEM-err test!
        dr_data = 0xBADFBADFBADFBADFULL;
        dr_resp = 2; // SLVERR
      } else if (dr_addr == MMIO_RO_AW_CNT) {
        dr_wait = 0;
        dr_data = zacas_ro_aw;
      } else if (dr_addr == MMIO_DMA_MEM_VAL) {
        dr_wait = 0;
        dr_data = zacas_dma_val;
      } else if (dr_addr >= RAM_BASE && dr_addr < RAM_BASE + RAM_SIZE) {
        dr_wait = 0;
        dr_data = ram_read64(dr_addr);
      } else {
        dr_wait = 0;
        dr_data = 0ULL;
      }
    }

    // Update DMEM Write FSM
    if (dw_b_fire) {
      dw_b_pend = false;
    }
    if (dw_aw_fire) { dw_aw_got = true; dw_addr = dw_aw_a & ~7ULL; }
    if (dw_w_fire)  { dw_w_got  = true; dw_data = dw_w_d; dw_strb = dw_w_s; }
    if (dw_aw_got && dw_w_got) {
      dw_aw_got = false;
      dw_w_got  = false;
      dw_b_pend = true;
      dw_b_resp = 0;
      if (dw_addr == MMIO_ZACAS_RO) {
        zacas_ro_aw++;
        dw_b_resp = 2; // Read-only SLVERR!
      } else if (dw_addr == MMIO_ZACAS_DMA) {
        for (int b = 0; b < 8; ++b) {
          if ((dw_strb >> b) & 1U) {
            zacas_dma_val = (zacas_dma_val & ~(0xFFULL << (b * 8))) |
                            ((dw_data & (0xFFULL << (b * 8))));
          }
        }
      } else if (dw_addr == MMIO_ZACAS_RW) {
        for (int b = 0; b < 8; ++b) {
          if ((dw_strb >> b) & 1U) {
            zacas_rw_val = (zacas_rw_val & ~(0xFFULL << (b * 8))) |
                           ((dw_data & (0xFFULL << (b * 8))));
          }
        }
      } else if (dw_addr == MMIO_DMA_ARM) {
        zacas_dma_val = dw_data;
        zacas_dma_arm = true;
        zacas_dma_cnt = -1;
      } else if (dw_addr == MMIO_RO_AW_CNT) {
        zacas_ro_aw = dw_data;
      } else if (dw_addr == MMIO_MTI_ARM) {
        mti_asserted  = false;
        mti_countdown = int(dw_data);
      } else if (dw_addr == MMIO_MTI_CLR) {
        mti_asserted  = false;
        mti_countdown = -1;
      } else if (dw_addr == MMIO_PUTCHAR) {
        std::putchar(int(dw_data & 0xFF));
        std::fflush(stdout);
      } else if (dw_addr == MMIO_PASS_CNT) {
        pass_cnt = dw_data;
      } else if (dw_addr == MMIO_FAIL_CNT) {
        fail_cnt = dw_data;
      } else if (dw_addr == MMIO_DONE) {
        done = true;
      } else if (dw_addr >= RAM_BASE && dw_addr < RAM_BASE + RAM_SIZE) {
        ram_write64(dw_addr, dw_data, dw_strb);
      }
    }
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 2) {
    std::fprintf(stderr, "Usage: %s <fw_v51_redteam.bin> [label]\n", argv[0]);
    return 2;
  }
  const char* label = (argc >= 3) ? argv[2] : "CORE";
  CoreSim sim;
  sim.load_bin(argv[1]);

  // Reset
  sim.dut.rst_i = 1;
  for (int i = 0; i < 8; ++i) sim.tick();
  sim.dut.rst_i = 0;

  constexpr uint64_t MAX_CYC = 2000000ULL;
  while (!sim.done && sim.cyc < MAX_CYC) {
    sim.tick();
  }

  if (!sim.done) {
    std::fprintf(stderr, "\n[V51_REDTEAM_%s] TIMEOUT at cyc=%llu pc=0x%016llx\n",
                 label, (unsigned long long)sim.cyc, (unsigned long long)sim.dut.arch_pc_o);
    return 1;
  }
  std::printf("\n[V51_REDTEAM_%s] SUMMARY: %llu PASS, %llu FAIL (cyc=%llu)\n",
              label, (unsigned long long)sim.pass_cnt, (unsigned long long)sim.fail_cnt,
              (unsigned long long)sim.cyc);
  return (sim.fail_cnt == 0 && sim.pass_cnt > 0) ? 0 : 1;
}
