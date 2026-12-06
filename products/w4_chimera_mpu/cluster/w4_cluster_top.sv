// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_cluster_top.sv -- Unified Parameterized MosaicRV Multi-Core Cluster Top
//                      (1 / 2 / 4 / 6 [3-Pod Non-Power-of-2] / 8 Cores)
//
// Assembles all 4 Wave 21 hardware tracks into one synthesizable industrial
// cluster product top:
//   - Core Complex:
//       * `POD_MODE_EN = 1'b0`: `NUM_CORES` canonical `w4_chimera_mpu_top`
//         application cores (RVA23U64 + RVA23S64 + RVV 1.0 + dynamic Ztso +
//         Zacas/Zabha/Zalasr + Smnpm/Ssnpm, default SKU = `SKU_STD_PROD`).
//       * `POD_MODE_EN = 1'b1` (even `NUM_CORES` in {2, 4, 6, 8}):
//         `NUM_CORES/2` canonical `w4_pod_top` true Dual-W2/W4 Tri-Mode Pods
//         (2xW2 Split <-> 1xW4 Fused <-> D=2 MR-S-DCLS Lockstep).
//       * Every core tile connects through its own upgraded TileLink 1.8.1
//         `w4_chimera_mpu_tilelink_bridge #(TL_C_BURST64_EN = 1'b1)` to a
//         dedicated master port of `mosaic_l2_coh_dir`, backed by a
//         deadlock-free Cluster L1D WB Coherence & Atomic Coordinator.
//   - Shared Coherent L2 (`mosaic_l2_coh_dir`, MoXOR-L2):
//       * Decoupled `NUM_CORES` (1, 2, 4, 6, 8) x power-of-2 `NUM_BANKS`
//         (2, 4, 8) with bijective XOR bank hash, PRCT+SLO coherence,
//         `ENABLE_XOR_COMP` in {0, 1, 2} (`OPT_LOCAL_TPL_LINK` + MoXOR-RAS),
//         Ztso snoop export, 1-cycle page-epoch barrier broadcast, and a
//         single merged 64-bit 8-beat AXI4 Master (`m_axi_*`).
//   - Cluster Safety & Reliability (`ENABLE_XVER_RAS = 1'b1`):
//       * `mosaic_cluster_xver_ras` (runtime `ras_mode_i`: `00=PERF`,
//         `01=POD_DCLS`, `10=CLUSTER_TMR`, `11=PEER_CROSS_AUDIT`) with
//         2-of-3 temporal-skew majority voting, rolling MISR-64 peer
//         cross-audit, dynamic faulty-core fencing, and 4-entry RAS log.
//       * `mosaic_coh_sentinel` dual-rail coherence & MSHR watchdog sentinel
//         with same-cycle external bus clamp (`cluster_bus_clamp_o`).
//   - Full SoC Peripheral Fabric (uncacheable MMIO decode < 0x8000_0000):
//       * `mosaic_aclint`    (0x0200_0000, 64 KiB, NUM_HARTS=NUM_CORES)
//       * `mosaic_plic`      (0x0C00_0000, 64 MiB, NUM_CONTEXTS=2*NUM_CORES)
//       * `mosaic_uart16550` (0x1000_0000, 4 KiB, 16B TX/RX FIFOs)
//       * `mosaic_virtio_mmio` (0x1000_1000, 4 KiB, VirtIO v2 split-VQ DMA)
//       * `mosaic_aplic`     (0x1001_0000, 64 KiB, wired IRQ -> IMSIC MSI)
//       * Cluster Debug/RAS/IMSIC-CSR/Mailbox block (0x1002_0000, 4 KiB)
//       * `mosaic_imsic`     (0x2400_0000, 32 MiB, M + S + GEILEN=4 Guest)
//       * `mosaic_jtag_dtm` + `mosaic_debug_dm` (IEEE 1149.1 JTAG TAP ->
//         async toggle CDC -> multi-hart run-control + 64-bit SBA)
//
// Strictly synthesizable SystemVerilog; zero `$mod`/`$div`/`$dlatch`;
// Clean under Verilator `-Wall` and `slang-tidy` across NUM_CORES in {1,2,4,6,8}.
// ============================================================================

`ifndef W4_CLUSTER_TOP_SV_
`define W4_CLUSTER_TOP_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
`include "w4_chimera_mpu_pkg.sv"

module w4_cluster_top #(
    parameter int unsigned                NUM_CORES         = 4,   // 1, 2, 4, 6 (3-Pod), 8
    parameter int unsigned                NUM_BANKS         = 4,   // Power of 2: 2, 4, 8
    parameter int unsigned                L2_WAYS           = 4,   // Power of 2: 2, 4, 8
    parameter int unsigned                L2_SETS           = 32,  // Sets per bank (power of 2)
    parameter int unsigned                ENABLE_XOR_COMP   = 1,   // 0=raw link, 1=MoXOR+OPT_TPL, 2=MoXOR+packed SRAM
    parameter bit                         ENABLE_XVER_RAS   = 1'b1,
    parameter bit                         POD_MODE_EN       = 1'b0,// 1=W4 Pod pairs (even NUM_CORES: 2/4/6/8)
    parameter w4_chimera_mpu_pkg::w4_sku_e  SKU             = w4_chimera_mpu_pkg::SKU_STD_PROD,
    parameter w4_chimera_mpu_pkg::w4_node_e NODE            = w4_chimera_mpu_pkg::NODE_NANGATE45,
    parameter logic [63:0]                RESET_PC          = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter int unsigned                PA_W              = 48,
    parameter int unsigned                NUM_DOMAINS       = 4,
    parameter int unsigned                GEILEN            = 4,
    parameter int unsigned                NUM_IRQ_SOURCES   = 64,
    parameter logic [31:0]                JTAG_IDCODE       = 32'h1000_1F01,
    parameter logic [31:0]                VIRTIO_DEVICE_ID  = 32'd2,
    parameter bit                         ASYNC_RTC         = 1'b0,
    parameter int unsigned                RST_SYNC_STAGES   = 2,
    parameter bit                         ECC_EN            = 1'b1,
    parameter bit                         ICG_EN            = 1'b1,
    // Derived widths (strictly zero $mod/$div)
    localparam int unsigned               XLEN              = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned               CORE_W            = (NUM_CORES <= 1) ? 1 : $clog2(NUM_CORES),
    localparam int unsigned               BANK_W            = (NUM_BANKS <= 1) ? 1 : $clog2(NUM_BANKS),
    localparam int unsigned               L2_SET_W          = (L2_SETS <= 1) ? 1 : $clog2(L2_SETS),
    localparam int unsigned               L2_DWAY_W         = (L2_WAYS <= 1) ? 1 : $clog2(L2_WAYS),
    localparam int unsigned               DOM_W             = (NUM_DOMAINS <= 1) ? 1 : $clog2(NUM_DOMAINS),
    localparam int unsigned               PPN_W             = PA_W - 12,
    localparam int unsigned               NUM_PODS_EFF      = (NUM_CORES >= 2) ? (NUM_CORES >> 1) : 1,
    localparam bit                        POD_EN_EFF        = POD_MODE_EN && (NUM_CORES >= 2) && !NUM_CORES[0],
    localparam int unsigned               AXI_ID_W          = 4,
    localparam int unsigned               TL_SRC_W          = 4,
    localparam int unsigned               TL_SINK_W         = 4,
    localparam int unsigned               TL_SIZE_W         = 3,
    localparam int unsigned               FETCH_N           = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    localparam int unsigned               REQ_ID_W          = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N),
    localparam int unsigned               ROB_N             = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned               EPOCH_W           = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1),
    localparam int unsigned               RET_N             = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    localparam int unsigned               FILES_PER_HART    = 2 + GEILEN,
    localparam int unsigned               FILE_IDX_W        = (FILES_PER_HART > 1) ? $clog2(FILES_PER_HART) : 1
) (
    // --------------------------------------------------- Clock, Reset & DFT
    input  logic                              clk_i,
    input  logic                              rst_ni,
    input  logic                              safety_rst_n_i     = 1'b1,
    input  logic                              scan_en_i          = 1'b0,
    input  logic                              test_mode_i        = 1'b0,
    input  logic                              dft_rst_bypass_i   = 1'b0,

    // --------------------------------------------- Runtime Cluster Controls
    input  logic                              cache_en_i         = 1'b1,
    input  logic                              fab_dyn_i          = 1'b0,
    input  logic [1:0]                        fab_sched_mode_i   = 2'd0,
    input  logic                              fe_bpu_en_i        = 1'b1,
    input  logic                              fe_fast_fetch_en_i = 1'b1,
    input  logic                              ztso_force_en_i    = 1'b0,
    input  logic                              pg16k_en_i         = 1'b0,

    // ------------------------------------- RAS / XVer / Pod / Sentinel Mode
    input  logic [1:0]                        ras_mode_i         = 2'b00, // 00=PERF,01=POD_DCLS,10=TMR,11=AUDIT
    input  logic [1:0]                        xver_skew_sel_i    = 2'b00, // 00=D0,01=D2,10=D4
    input  logic                              xver_audit_check_i = 1'b0,
    input  logic                              xver_audit_reset_i = 1'b0,
    input  logic [NUM_CORES-1:0]              xver_audit_group_b_i = '0,
    input  logic                              xver_scrub_ack_i   = 1'b0,
    input  logic [NUM_CORES-1:0]              xver_inj_core_mask_i = '0,
    input  logic [63:0]                       xver_inj_data_xor_i  = 64'd0,
    input  logic                              sentinel_en_i      = 1'b1,
    input  logic [11:0]                       sentinel_wdg_limit_i = 12'hFFF,
    input  logic                              sentinel_inj_en_i  = 1'b0,
    input  logic [2:0]                        sentinel_inj_sel_i = 3'd0,
    input  logic                              sentinel_inj_dr_seu_i = 1'b0,
    input  logic [NUM_PODS_EFF-1:0]           pod_fuse_req_i     = '0,
    input  logic [NUM_PODS_EFF-1:0]           pod_split_req_i    = '0,

    // ------------------------------------------- RTC & External Wired IRQs
    input  logic                              rtc_tick_i         = 1'b1,
    input  logic                              rtc_clk_i          = 1'b0,
    input  logic                              rtc_rst_n_i        = 1'b1,
    // External wired IRQ sources [NUM_IRQ_SOURCES-1:3] (sources 1..3 internal)
    input  logic [NUM_IRQ_SOURCES-1:0]        ext_irq_src_i      = '0,
    input  logic [NUM_IRQ_SOURCES-1:0]        ext_irq_edge_i     = '0,

    // ------------------------------- Optional Direct AIA IMSIC CSR/Claim Taps
    input  logic                              imsic_csr_req_valid_i   = 1'b0,
    input  logic [1:0]                        imsic_csr_req_op_i      = 2'd0,
    input  logic [CORE_W-1:0]                 imsic_csr_req_hart_i    = '0,
    input  logic [FILE_IDX_W-1:0]             imsic_csr_req_file_i    = '0,
    input  logic [11:0]                       imsic_csr_req_iselect_i = 12'd0,
    input  logic [63:0]                       imsic_csr_req_wdata_i   = 64'd0,
    output logic [63:0]                       imsic_csr_rsp_rdata_o,
    output logic                              imsic_csr_rsp_illegal_o,
    input  logic                              imsic_topei_claim_valid_i = 1'b0,
    input  logic [CORE_W-1:0]                 imsic_topei_claim_hart_i  = '0,
    input  logic [FILE_IDX_W-1:0]             imsic_topei_claim_file_i  = '0,
    output logic [31:0]                       imsic_topei_claim_val_o,
    input  logic [NUM_CORES*3-1:0]            imsic_vgein_flat_i      = '0,

    // ----------------------------------------- IEEE 1149.1 JTAG Debug Pins
    input  logic                              jtag_tck_i         = 1'b0,
    input  logic                              jtag_trst_n_i      = 1'b0,
    input  logic                              jtag_tms_i         = 1'b1,
    input  logic                              jtag_tdi_i         = 1'b0,
    output logic                              jtag_tdo_o,
    output logic                              jtag_tdo_oe_o,

    // ------------------------------------ UART 16550A Host Byte Stream Port
    output logic                              uart_tx_valid_o,
    input  logic                              uart_tx_ready_i    = 1'b1,
    output logic [7:0]                        uart_tx_data_o,
    input  logic                              uart_rx_valid_i    = 1'b0,
    output logic                              uart_rx_ready_o,
    input  logic [7:0]                        uart_rx_data_i     = 8'd0,

    // ----------------------------------- VirtIO-MMIO Host Split-VQ DMA Port
    output logic                              virtio_dma_req_valid_o,
    input  logic                              virtio_dma_req_ready_i = 1'b1,
    output logic                              virtio_dma_req_we_o,
    output logic [63:0]                       virtio_dma_req_addr_o,
    output logic [7:0]                        virtio_dma_req_wstrb_o,
    output logic [63:0]                       virtio_dma_req_wdata_o,
    input  logic                              virtio_dma_rsp_valid_i = 1'b0,
    output logic                              virtio_dma_rsp_ready_o,
    input  logic [63:0]                       virtio_dma_rsp_rdata_i = 64'd0,
    input  logic                              virtio_dma_rsp_err_i   = 1'b0,
    output logic                              virtio_desc_valid_o,
    input  logic                              virtio_desc_ready_i    = 1'b1,
    output logic                              virtio_desc_queue_o,
    output logic [15:0]                       virtio_desc_id_o,
    output logic [63:0]                       virtio_desc_addr_o,
    output logic [31:0]                       virtio_desc_len_o,
    output logic [15:0]                       virtio_desc_flags_o,
    output logic [15:0]                       virtio_desc_next_o,
    input  logic                              virtio_used_valid_i    = 1'b0,
    output logic                              virtio_used_ready_o,
    input  logic                              virtio_used_queue_i    = 1'b0,
    input  logic [15:0]                       virtio_used_id_i       = 16'd0,
    input  logic [31:0]                       virtio_used_len_i      = 32'd0,

    // ---------------------------- Standard 64-Bit 8-Beat AXI4 Master Port
    output logic                              m_axi_arvalid_o,
    input  logic                              m_axi_arready_i,
    output logic [AXI_ID_W-1:0]               m_axi_arid_o,
    output logic [XLEN-1:0]                   m_axi_araddr_o,
    output logic [7:0]                        m_axi_arlen_o,
    output logic [2:0]                        m_axi_arsize_o,
    output logic [1:0]                        m_axi_arburst_o,
    output logic                              m_axi_arlock_o,
    output logic [3:0]                        m_axi_arcache_o,
    output logic [2:0]                        m_axi_arprot_o,
    output logic [3:0]                        m_axi_arqos_o,

    input  logic                              m_axi_rvalid_i,
    output logic                              m_axi_rready_o,
    input  logic [AXI_ID_W-1:0]               m_axi_rid_i,
    input  logic [63:0]                       m_axi_rdata_i,
    input  logic [1:0]                        m_axi_rresp_i,
    input  logic                              m_axi_rlast_i,

    output logic                              m_axi_awvalid_o,
    input  logic                              m_axi_awready_i,
    output logic [AXI_ID_W-1:0]               m_axi_awid_o,
    output logic [XLEN-1:0]                   m_axi_awaddr_o,
    output logic [7:0]                        m_axi_awlen_o,
    output logic [2:0]                        m_axi_awsize_o,
    output logic [1:0]                        m_axi_awburst_o,
    output logic                              m_axi_awlock_o,
    output logic [3:0]                        m_axi_awcache_o,
    output logic [2:0]                        m_axi_awprot_o,
    output logic [3:0]                        m_axi_awqos_o,

    output logic                              m_axi_wvalid_o,
    input  logic                              m_axi_wready_i,
    output logic [63:0]                       m_axi_wdata_o,
    output logic [7:0]                        m_axi_wstrb_o,
    output logic                              m_axi_wlast_o,

    input  logic                              m_axi_bvalid_i,
    output logic                              m_axi_bready_o,
    input  logic [AXI_ID_W-1:0]               m_axi_bid_i,
    input  logic [1:0]                        m_axi_bresp_i,

    // ------------------------------- Cluster RAS, Sentinel & Debug Outputs
    output logic                              cluster_bus_clamp_o,
    output logic                              sentinel_fault_o,
    output logic [1:0]                        sentinel_err_dr_o,
    output logic [7:0]                        sentinel_cause_mask_o,
    output logic [31:0]                       sentinel_fault_cnt_o,
    output logic                              xver_vote_valid_o,
    output logic                              xver_vote_we_o,
    output logic [XLEN-1:0]                   xver_vote_pc_o,
    output logic [XLEN-1:0]                   xver_vote_data_o,
    output logic [2:0]                        xver_tmr_fault_slice_o,
    output logic                              xver_tmr_single_masked_o,
    output logic                              xver_tmr_scrub_req_o,
    output logic                              xver_tmr_uncorr_fault_o,
    output logic                              xver_dcls_mismatch_o,
    output logic                              xver_audit_mismatch_o,
    output logic [NUM_CORES-1:0]              xver_core_fenced_o,
    output logic [NUM_CORES-1:0]              xver_active_core_mask_o,
    output logic [31:0]                       xver_tmr_masked_cnt_o,
    output logic [31:0]                       xver_ras_log_total_o,

    // ----------------------------------------- L2, IRQ & Core Observability
    output logic [31:0]                       l2_total_hits_o,
    output logic [31:0]                       l2_total_misses_o,
    output logic [31:0]                       l2_total_probes_o,
    output logic [31:0]                       l2_total_comp_16b_o,
    output logic [31:0]                       l2_total_comp_32b_o,
    output logic [NUM_CORES-1:0]              irq_msip_o,
    output logic [NUM_CORES-1:0]              irq_mtip_o,
    output logic [NUM_CORES-1:0]              irq_meip_o,
    output logic [NUM_CORES-1:0]              irq_seip_o,
    output logic [63:0]                       mtime_o,
    output logic [NUM_CORES*GEILEN-1:0]       imsic_hgeip_flat_o,
    output logic [NUM_CORES-1:0]              dbg_hart_haltreq_o,
    output logic [NUM_CORES-1:0]              dbg_hart_halted_o,
    output logic                              dbg_ndmreset_o,
    output logic [NUM_CORES-1:0]              core_wfi_halt_o,
    output logic [NUM_CORES*32-1:0]           core_commit_ctr_flat_o,
    output logic [NUM_CORES*XLEN-1:0]         core_arch_pc_flat_o,
    output logic [63:0]                       mailbox0_o,
    output logic [63:0]                       mailbox1_o
`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
    ,
    input  logic                              l2_mbist_en_i            = 1'b0,
    input  logic [BANK_W-1:0]                 l2_mbist_bank_i          = '0,
    input  logic                              l2_mbist_ce_i            = 1'b0,
    input  logic                              l2_mbist_we_i            = 1'b0,
    input  logic [2:0]                        l2_mbist_sub_i           = 3'd0,
    input  logic [L2_DWAY_W-1:0]              l2_mbist_way_i           = '0,
    input  logic [L2_SET_W-1:0]               l2_mbist_set_i           = '0,
    input  logic [71:0]                       l2_mbist_wdata_i         = 72'd0,
    output logic [71:0]                       l2_mbist_rdata_o,
    output logic [NUM_BANKS*8-1:0]            l2_bank_subbank_ce_o,
    output logic [NUM_BANKS-1:0]              l2_bank_ras_healed_obs_o,
    output logic [NUM_BANKS-1:0]              l2_bank_ras_refetch_obs_o,
    output logic [NUM_BANKS-1:0]              l2_bank_ras_uncorr_obs_o,
    output logic [31:0]                       l2_zero_hits_obs_o,
    output logic [NUM_CORES-1:0]              l2_tl_d_fire_obs_o,
    output logic [NUM_CORES*4-1:0]            l2_tl_d_link_beats_obs_o,
    output logic [NUM_CORES*3-1:0]            l2_tl_d_enc_mode_obs_o,
    input  logic [NUM_CORES-1:0]              tlc_probe_dirty_i        = '0,
    input  logic [NUM_CORES*512-1:0]          tlc_probe_wb_line_i      = '0,
    input  logic [NUM_CORES-1:0]              tlc_rel_req_valid_i      = '0,
    input  logic [NUM_CORES-1:0]              tlc_rel_req_dirty_i      = '0,
    input  logic [NUM_CORES*3-1:0]            tlc_rel_req_param_i      = '0,
    input  logic [NUM_CORES*3-1:0]            tlc_rel_req_size_i       = '0,
    input  logic [NUM_CORES*XLEN-1:0]         tlc_rel_req_addr_i       = '0,
    input  logic [NUM_CORES*512-1:0]          tlc_rel_req_line_i       = '0,
    input  logic [NUM_CORES-1:0]              tlc_c_stall_i            = '0,
    output logic [NUM_CORES-1:0]              tlc_c_beat_fire_obs_o,
    output logic [NUM_CORES-1:0]              tlc_rel_ack_fire_obs_o,
    input  logic                              l2_tpl64_wr_valid_i      = 1'b0,
    input  logic [1:0]                        l2_tpl64_wr_idx_i        = 2'd0,
    input  logic [63:0]                       l2_tpl64_wr_data_i       = 64'd0
`endif
);

  // =========================================================================
  // 0. Elaboration-Time Parameter Validation (Zero $mod / $div)
  // =========================================================================
  if (!((NUM_CORES == 1) || (NUM_CORES == 2) || (NUM_CORES == 4) ||
        (NUM_CORES == 6) || (NUM_CORES == 8))) begin : g_err_cores
    $error("w4_cluster_top: NUM_CORES (%0d) must be one of {1, 2, 4, 6, 8}", NUM_CORES);
  end
  if ((NUM_BANKS == 0) || ((NUM_BANKS & (NUM_BANKS - 1)) != 0) ||
      (NUM_BANKS > 8)) begin : g_err_banks
    $error("w4_cluster_top: NUM_BANKS (%0d) must be a power of 2 in {1, 2, 4, 8}", NUM_BANKS);
  end
  if (ENABLE_XOR_COMP > 2) begin : g_err_xcomp
    $error("w4_cluster_top: ENABLE_XOR_COMP (%0d) must be in {0, 1, 2}", ENABLE_XOR_COMP);
  end
  if (POD_MODE_EN && ((NUM_CORES < 2) || NUM_CORES[0])) begin : g_err_pod
    $error("w4_cluster_top: POD_MODE_EN=1 requires even NUM_CORES in {2, 4, 6, 8} (got %0d)",
           NUM_CORES);
  end

  // =========================================================================
  // 1. Canonical Physical Memory Map Constants
  // =========================================================================
  localparam logic [63:0] ADDR_RAM_BASE     = 64'h0000_0000_8000_0000;
  localparam logic [31:0] ADDR_IMSIC_M_BASE = 32'h2400_0000;
  localparam logic [31:0] ADDR_IMSIC_S_BASE = 32'h2500_0000;

  localparam bit L2_OPT_TPL_EN   = (ENABLE_XOR_COMP >= 1);
  localparam bit L2_PACK_WAY_EN  = (ENABLE_XOR_COMP >= 2);
  localparam int unsigned L2_DATA_WAYS = L2_WAYS; // 1:1 non-aliasing data ways

  // =========================================================================
  // 2. Reset, DFT & Clock-Gate Control
  // =========================================================================
  logic test_en_c;
  logic dbg_ndmreset_w;
  logic [NUM_CORES-1:0] dbg_hart_reset_w;
  logic sys_rst_ni_c;
  logic safety_rst_ni_c;
  logic sys_rst_sync_c;

  assign test_en_c       = scan_en_i || test_mode_i;
  assign sys_rst_ni_c    = dft_rst_bypass_i ? rst_ni : (rst_ni && !dbg_ndmreset_w);
  assign safety_rst_ni_c = dft_rst_bypass_i ? rst_ni : (rst_ni && safety_rst_n_i);

  if (RST_SYNC_STAGES == 0) begin : g_rst_sync_0
    assign sys_rst_sync_c = !sys_rst_ni_c;
  end else if (RST_SYNC_STAGES == 1) begin : g_rst_sync_1
    logic rst_pipe_q;
    always_ff @(posedge clk_i or negedge sys_rst_ni_c) begin : ff_cl_rst_1
      if (!sys_rst_ni_c) rst_pipe_q <= 1'b1;
      else               rst_pipe_q <= 1'b0;
    end
    assign sys_rst_sync_c = dft_rst_bypass_i ? !rst_ni : rst_pipe_q;
  end else begin : g_rst_sync_n
    logic [RST_SYNC_STAGES-1:0] rst_pipe_q;
    always_ff @(posedge clk_i or negedge sys_rst_ni_c) begin : ff_cl_rst_n
      if (!sys_rst_ni_c) rst_pipe_q <= {RST_SYNC_STAGES{1'b1}};
      else               rst_pipe_q <= {rst_pipe_q[RST_SYNC_STAGES-2:0], 1'b0};
    end
    assign sys_rst_sync_c = dft_rst_bypass_i ? !rst_ni : rst_pipe_q[RST_SYNC_STAGES-1];
  end

  // =========================================================================
  // 3. Shared Non-Power-of-2 Masked Doubled-Vector Round-Robin Helper
  //    (Supports NUM_CORES = 1, 2, 4, 6, 8 with ZERO $mod / $div!)
  // =========================================================================
  function automatic logic [NUM_CORES-1:0] rr_pick_core_oh(
      input logic [NUM_CORES-1:0] req,
      input logic [NUM_CORES-1:0] ptr_oh
  );
    logic [NUM_CORES-1:0] hi_mask;
    logic [NUM_CORES-1:0] masked_req;
    logic [NUM_CORES-1:0] base_vec;
    logic [NUM_CORES-1:0] grant_oh;
    logic                 found;
    begin
      hi_mask = {NUM_CORES{1'b0}};
      for (int unsigned i = 0; i < NUM_CORES; i = i + 1) begin
        if (i == 0) hi_mask[0] = ptr_oh[0];
        else        hi_mask[i] = hi_mask[i - 1] | ptr_oh[i];
      end
      masked_req = req & hi_mask;
      base_vec   = (|masked_req) ? masked_req : req;
      grant_oh   = {NUM_CORES{1'b0}};
      found      = 1'b0;
      for (int unsigned i = 0; i < NUM_CORES; i = i + 1) begin
        if (base_vec[i] && !found) begin
          grant_oh[i] = 1'b1;
          found       = 1'b1;
        end
      end
      rr_pick_core_oh = grant_oh;
    end
  endfunction

  function automatic logic [NUM_CORES-1:0] rr_rot_core_oh(input logic [NUM_CORES-1:0] g_oh);
    logic [NUM_CORES-1:0] nxt;
    begin
      nxt = {NUM_CORES{1'b0}};
      for (int unsigned i = 0; i < NUM_CORES; i = i + 1) begin
        if (i == (NUM_CORES - 1)) nxt[0]     = g_oh[i];
        else                      nxt[i + 1] = g_oh[i];
      end
      rr_rot_core_oh = nxt;
    end
  endfunction

  function automatic logic [CORE_W-1:0] core_oh_to_idx(input logic [NUM_CORES-1:0] oh);
    logic [CORE_W-1:0] idx;
    begin
      idx = {CORE_W{1'b0}};
      for (int unsigned i = 0; i < NUM_CORES; i = i + 1) begin
        if (oh[i]) idx = CORE_W'(i);
      end
      core_oh_to_idx = idx;
    end
  endfunction

  function automatic logic pa_is_ram(input logic [63:0] pa);
    begin
      pa_is_ram = (pa >= ADDR_RAM_BASE);
    end
  endfunction

  // =========================================================================
  // 4. Internal Cluster Bus & Telemetry Wires
  // =========================================================================
  // Per-core raw native IMEM / DMEM buses
  logic [NUM_CORES-1:0] core_imem_req_valid;
  logic [NUM_CORES-1:0] core_imem_req_ready;
  logic [XLEN-1:0]      core_imem_req_addr   [0:NUM_CORES-1];
  logic [2:0]           core_imem_req_size   [0:NUM_CORES-1];
  logic [REQ_ID_W-1:0]  core_imem_req_id     [0:NUM_CORES-1];
  logic [EPOCH_W-1:0]   core_imem_req_epoch  [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] core_imem_rsp_valid;
  logic [NUM_CORES-1:0] core_imem_rsp_ready;
  logic [XLEN-1:0]      core_imem_rsp_rdata  [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] core_imem_rsp_fault;
  logic [REQ_ID_W-1:0]  core_imem_rsp_id     [0:NUM_CORES-1];
  logic [EPOCH_W-1:0]   core_imem_rsp_epoch  [0:NUM_CORES-1];
  logic [2:0]           core_imem_rsp_len    [0:NUM_CORES-1];

  logic [NUM_CORES-1:0] core_dmem_req_valid;
  logic [NUM_CORES-1:0] core_dmem_req_ready;
  logic [NUM_CORES-1:0] core_dmem_req_we;
  logic [XLEN-1:0]      core_dmem_req_addr   [0:NUM_CORES-1];
  logic [2:0]           core_dmem_req_size   [0:NUM_CORES-1];
  logic [7:0]           core_dmem_req_wstrb  [0:NUM_CORES-1];
  logic [XLEN-1:0]      core_dmem_req_wdata  [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] core_dmem_req_amo;
  logic [3:0]           core_dmem_req_amo_op [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] core_dmem_req_aq;
  logic [NUM_CORES-1:0] core_dmem_req_rl;
  logic [NUM_CORES-1:0] core_dmem_rsp_valid;
  logic [NUM_CORES-1:0] core_dmem_rsp_ready;
  logic [XLEN-1:0]      core_dmem_rsp_rdata  [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] core_dmem_rsp_fault;

  // Per-core coherence snoop & Ztso sideband
  logic [NUM_CORES-1:0] core_snoop_inv_valid;
  logic [NUM_CORES-1:0] core_snoop_inv_all;
  logic [XLEN-1:0]      core_snoop_inv_pa    [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] core_ztso_snoop_busy;
  logic [NUM_CORES-1:0] core_coh_wr_valid;
  logic [XLEN-1:0]      core_coh_wr_addr     [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] core_coh_wr_all;

  // Per-core status & retire taps for XVer/TMR/RAS
  logic [NUM_CORES-1:0] core_wfi_halt_w;
  logic [31:0]          core_commit_ctr_w    [0:NUM_CORES-1];
  logic [XLEN-1:0]      core_arch_pc_w       [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] core_ret_valid_w;
  logic [NUM_CORES-1:0] core_ret_we_w;
  logic [XLEN-1:0]      core_ret_pc_w        [0:NUM_CORES-1];
  logic [4:0]           core_ret_rd_w        [0:NUM_CORES-1];
  logic [XLEN-1:0]      core_ret_val_w       [0:NUM_CORES-1];
  logic [XLEN-1:0]      core_ret_addr_w      [0:NUM_CORES-1];
  logic [XLEN-1:0]      core_ret_data_w      [0:NUM_CORES-1];
  logic [7:0]           core_ret_strb_w      [0:NUM_CORES-1];

  // Interrupt wires
  logic [NUM_CORES-1:0] aclint_msip_w;
  logic [NUM_CORES-1:0] aclint_mtip_w;
  logic [NUM_CORES-1:0] aclint_ssip_w;
  logic [NUM_CORES-1:0] aclint_ssip_set_w;
  logic [63:0]          aclint_mtime_w;
  logic [NUM_CORES-1:0] plic_meip_w;
  logic [NUM_CORES-1:0] plic_seip_w;
  logic [NUM_CORES-1:0] imsic_meip_w;
  logic [NUM_CORES-1:0] imsic_seip_w;
  logic [NUM_CORES-1:0] imsic_vseip_w;
  logic [NUM_CORES-1:0] aplic_direct_irq_w;
  logic [NUM_CORES-1:0] core_irq_msip_c;
  logic [NUM_CORES-1:0] core_irq_mtip_c;
  logic [NUM_CORES-1:0] core_irq_meip_c;
  logic [NUM_CORES-1:0] core_irq_seip_c;

  assign core_irq_msip_c = aclint_msip_w;
  assign core_irq_mtip_c = aclint_mtip_w;
  assign core_irq_meip_c = plic_meip_w | imsic_meip_w | aplic_direct_irq_w;
  assign core_irq_seip_c = plic_seip_w | imsic_seip_w;

  assign irq_msip_o = core_irq_msip_c;
  assign irq_mtip_o = core_irq_mtip_c;
  assign irq_meip_o = core_irq_meip_c;
  assign irq_seip_o = core_irq_seip_c;
  assign mtime_o    = aclint_mtime_w;

  // RAS / Sentinel / XVer shared status wires
  logic                 sentinel_fault_w;
  logic                 sentinel_bus_clamp_w;
  logic [1:0]           sentinel_err_dr_w;
  logic [7:0]           sentinel_cause_mask_w;
  logic [NUM_BANKS-1:0] sentinel_bank_mask_w;
  logic [31:0]          sentinel_fault_cnt_w;

  logic                 xver_bus_clamp_w;
  logic [NUM_CORES-1:0] xver_core_fenced_w;
  logic [NUM_CORES-1:0] xver_core_bus_en_w;
  logic [NUM_CORES-1:0] xver_active_mask_w;
  logic                 xver_vote_valid_w;
  logic                 xver_vote_we_w;
  logic [XLEN-1:0]      xver_vote_pc_w;
  logic [XLEN-1:0]      xver_vote_addr_w;
  logic [XLEN-1:0]      xver_vote_data_w;
  logic [7:0]           xver_vote_strb_w;
  logic [2:0]           xver_tmr_fault_slice_w;
  logic                 xver_tmr_single_masked_w;
  logic                 xver_tmr_scrub_req_w;
  logic                 xver_tmr_uncorr_fault_w;
  logic                 xver_dcls_mismatch_w;
  logic                 xver_audit_mismatch_w;
  logic [NUM_CORES*64-1:0] xver_misr_flat_w;
  logic                 xver_ras_log_valid_w;
  logic [2:0]           xver_ras_log_cause_w;
  logic [3:0]           xver_ras_log_cid_w;
  logic [XLEN-1:0]      xver_ras_log_pc_w;
  logic [31:0]          xver_tmr_masked_cnt_w;
  logic [31:0]          xver_ras_log_total_w;

  logic                 pod_any_bus_clamp_c;
  logic                 cluster_bus_clamp_c;

  // Software CSR control registers (driven from Cluster CSR MMIO block)
  logic [1:0]           csr_ras_mode_q;
  logic                 csr_ras_mode_sw_en_q;
  logic [1:0]           csr_skew_sel_q;
  logic                 csr_audit_check_q;
  logic                 csr_audit_reset_q;
  logic                 csr_scrub_ack_q;
  logic [NUM_CORES-1:0] csr_audit_group_b_q;
  logic                 csr_sentinel_en_q;
  logic [11:0]          csr_wdg_limit_q;
  logic [1:0]           csr_ras_log_rd_idx_q;
  logic [63:0]          csr_mailbox_q [0:3];

  logic [1:0]           eff_ras_mode_c;
  logic [1:0]           eff_skew_sel_c;
  logic                 eff_sentinel_en_c;
  logic [11:0]          eff_wdg_limit_c;

  assign eff_ras_mode_c    = csr_ras_mode_sw_en_q ? csr_ras_mode_q : ras_mode_i;
  assign eff_skew_sel_c    = csr_ras_mode_sw_en_q ? csr_skew_sel_q : xver_skew_sel_i;
  assign eff_sentinel_en_c = sentinel_en_i && csr_sentinel_en_q;
  assign eff_wdg_limit_c   = (csr_wdg_limit_q != 12'd0) ? csr_wdg_limit_q : sentinel_wdg_limit_i;

  // Debug run-control state wires
  logic [NUM_CORES-1:0] dbg_hart_haltreq_w;
  logic [NUM_CORES-1:0] dbg_hart_resumereq_w;
  logic [NUM_CORES-1:0] dbg_hart_resethaltreq_w;
  logic [NUM_CORES-1:0] dbg_halted_q;
  logic [NUM_CORES-1:0] dbg_havereset_q;
  logic [NUM_CORES-1:0] dbg_resumeack_q;

  // =========================================================================
  // 5. Core Complex Instantiation (`w4_chimera_mpu_top` OR `w4_pod_top`)
  // =========================================================================
  if (!POD_EN_EFF) begin : g_smp_cores
    assign pod_any_bus_clamp_c = 1'b0;

    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_pod_reqs;
    assign unused_pod_reqs = (|pod_fuse_req_i) ^ (|pod_split_req_i);
    /* verilator lint_on UNUSEDSIGNAL */

    for (genvar c = 0; c < NUM_CORES; c = c + 1) begin : g_core
      logic core_rst_ni_w;
      assign core_rst_ni_w = dft_rst_bypass_i ? rst_ni : (sys_rst_ni_c && !dbg_hart_reset_w[c]);

      /* verilator lint_off UNUSEDSIGNAL */
      logic                   c_rst_sync_w;
      logic                   c_ztso_en_w;
      logic                   c_ztso_rep_v_w;
      logic [31:0]            c_ztso_rep_ctr_w;
      logic [3:0]             c_coh_wr_bytes_w;
      logic                   c_inflight_w;
      logic [1:0]             c_priv_w;
      logic [31:0]            c_cycle_ctr_w;
      logic                   c_trap_v_w;
      logic [XLEN-1:0]        c_trap_cause_w;
      logic [XLEN-1:0]        c_trap_tval_w;
      logic [XLEN-1:0]        c_trap_epc_w;
      logic [31:0]            c_vec_macro_w;
      logic [31:0]            c_vec_elem_w;
      logic [31:0]            c_vec_ret_w;
      logic [63:0]            c_vec_vlenb_w;
      logic [63:0]            c_vec_vl_w;
      logic [31:0]            c_prod_id_w;
      logic [2:0]             c_prod_sku_w;
      logic [2:0]             c_prod_node_w;
      logic [7:0]             c_g_dec_w, c_g_ren_w, c_g_ret_w, c_g_lq_w, c_g_sq_w;
      logic [7:0]             c_g_lsu_w, c_g_fpu_w, c_g_vpu_w;
      logic [15:0]            c_g_rob_w, c_g_prf_w;
      logic                   c_g_match_w;
      logic [RET_N-1:0]       c_rvfi_valid_w;
      logic [RET_N-1:0]       c_rvfi_trap_w;
      logic [RET_N*XLEN-1:0]  c_rvfi_pc_w;
      logic [RET_N*32-1:0]    c_rvfi_insn_w;
      logic [RET_N-1:0]       c_rvfi_rd_we_w;
      logic [RET_N*5-1:0]     c_rvfi_rd_addr_w;
      logic [RET_N*XLEN-1:0]  c_rvfi_rd_wdata_w;
      logic [RET_N-1:0]       c_rvfi_mem_we_w;
      logic [RET_N*XLEN-1:0]  c_rvfi_mem_addr_w;
      logic [RET_N*XLEN-1:0]  c_rvfi_mem_wdata_w;
      logic [RET_N*3-1:0]     c_rvfi_mem_size_w;
      logic [RET_N-1:0]       c_rvfi_csr_we_w;
      logic [RET_N*12-1:0]    c_rvfi_csr_addr_w;
      logic [RET_N*XLEN-1:0]  c_rvfi_csr_wdata_w;
      logic                   c_chimera_rdy_w;
      /* verilator lint_on UNUSEDSIGNAL */

      /* verilator lint_off PINCONNECTEMPTY */
      w4_chimera_mpu_top #(
          .HART_ID         (c),
          .RESET_PC        (RESET_PC),
          .SKU             (SKU),
          .NODE            (NODE),
          .ZTSO_SNOOP_EN   (1'b1),
          .RST_SYNC_STAGES (RST_SYNC_STAGES),
          .ICG_EN          (ICG_EN)
      ) i_core (
          .clk_i               (clk_i),
          .rst_ni              (core_rst_ni_w),
          .rst_sync_o          (c_rst_sync_w),
          .cache_en_i          (cache_en_i),
          .fab_dyn_i           (fab_dyn_i),
          .fab_sched_mode_i    (fab_sched_mode_i),
          .fe_bpu_en_i         (fe_bpu_en_i),
          .fe_fast_fetch_en_i  (fe_fast_fetch_en_i),
          .ztso_force_en_i     (ztso_force_en_i),
          .imem_req_valid_o    (core_imem_req_valid[c]),
          .imem_req_ready_i    (core_imem_req_ready[c]),
          .imem_req_addr_o     (core_imem_req_addr[c]),
          .imem_req_size_o     (core_imem_req_size[c]),
          .imem_req_id_o       (core_imem_req_id[c]),
          .imem_req_epoch_o    (core_imem_req_epoch[c]),
          .imem_rsp_valid_i    (core_imem_rsp_valid[c]),
          .imem_rsp_ready_o    (core_imem_rsp_ready[c]),
          .imem_rsp_rdata_i    (core_imem_rsp_rdata[c]),
          .imem_rsp_fault_i    (core_imem_rsp_fault[c]),
          .imem_rsp_id_i       (core_imem_rsp_id[c]),
          .imem_rsp_epoch_i    (core_imem_rsp_epoch[c]),
          .imem_rsp_len_i      (core_imem_rsp_len[c]),
          .dmem_req_valid_o    (core_dmem_req_valid[c]),
          .dmem_req_ready_i    (core_dmem_req_ready[c]),
          .dmem_req_we_o       (core_dmem_req_we[c]),
          .dmem_req_addr_o     (core_dmem_req_addr[c]),
          .dmem_req_size_o     (core_dmem_req_size[c]),
          .dmem_req_wstrb_o    (core_dmem_req_wstrb[c]),
          .dmem_req_wdata_o    (core_dmem_req_wdata[c]),
          .dmem_req_amo_o      (core_dmem_req_amo[c]),
          .dmem_req_amo_op_o   (core_dmem_req_amo_op[c]),
          .dmem_req_aq_o       (core_dmem_req_aq[c]),
          .dmem_req_rl_o       (core_dmem_req_rl[c]),
          .dmem_rsp_valid_i    (core_dmem_rsp_valid[c]),
          .dmem_rsp_ready_o    (core_dmem_rsp_ready[c]),
          .dmem_rsp_rdata_i    (core_dmem_rsp_rdata[c]),
          .dmem_rsp_fault_i    (core_dmem_rsp_fault[c]),
          .snoop_inv_valid_i   (core_snoop_inv_valid[c]),
          .snoop_inv_all_i     (core_snoop_inv_all[c]),
          .snoop_inv_pa_i      (core_snoop_inv_pa[c]),
          .ztso_en_o           (c_ztso_en_w),
          .ztso_replay_valid_o (c_ztso_rep_v_w),
          .ztso_replay_rob_o   (),
          .ztso_replay_lq_idx_o(),
          .ztso_snoop_busy_o   (core_ztso_snoop_busy[c]),
          .ztso_replay_ctr_o   (c_ztso_rep_ctr_w),
          .coh_wr_valid_o      (core_coh_wr_valid[c]),
          .coh_wr_addr_o       (core_coh_wr_addr[c]),
          .coh_wr_bytes_o      (c_coh_wr_bytes_w),
          .coh_wr_all_o        (core_coh_wr_all[c]),
          .irq_msip_i          (core_irq_msip_c[c]),
          .irq_mtip_i          (core_irq_mtip_c[c]),
          .irq_meip_i          (core_irq_meip_c[c]),
          .irq_seip_i          (core_irq_seip_c[c]),
          .mtime_i             (aclint_mtime_w),
          .wfi_halt_o          (core_wfi_halt_w[c]),
          .inflight_busy_o     (c_inflight_w),
          .priv_mode_o         (c_priv_w),
          .arch_pc_o           (core_arch_pc_w[c]),
          .commit_ctr_o        (core_commit_ctr_w[c]),
          .cycle_ctr_o         (c_cycle_ctr_w),
          .trap_valid_o        (c_trap_v_w),
          .trap_cause_o        (c_trap_cause_w),
          .trap_tval_o         (c_trap_tval_w),
          .trap_epc_o          (c_trap_epc_w),
          .vec_macro_ctr_o     (c_vec_macro_w),
          .vec_elem_ctr_o      (c_vec_elem_w),
          .vec_retire_ctr_o    (c_vec_ret_w),
          .vec_vlenb_o         (c_vec_vlenb_w),
          .vec_vl_o            (c_vec_vl_w),
          .product_id_o        (c_prod_id_w),
          .product_sku_o       (c_prod_sku_w),
          .product_node_o      (c_prod_node_w),
          .geom_decode_w_o     (c_g_dec_w),
          .geom_rename_w_o     (c_g_ren_w),
          .geom_retire_w_o     (c_g_ret_w),
          .geom_rob_n_o        (c_g_rob_w),
          .geom_prf_n_o        (c_g_prf_w),
          .geom_lq_n_o         (c_g_lq_w),
          .geom_sq_n_o         (c_g_sq_w),
          .geom_lsu_n_o        (c_g_lsu_w),
          .geom_fpu_n_o        (c_g_fpu_w),
          .geom_vpu_lanes_o    (c_g_vpu_w),
          .geom_sku_match_o    (c_g_match_w),
          .rvfi_valid_o        (c_rvfi_valid_w),
          .rvfi_trap_o         (c_rvfi_trap_w),
          .rvfi_pc_o           (c_rvfi_pc_w),
          .rvfi_insn_o         (c_rvfi_insn_w),
          .rvfi_rd_we_o        (c_rvfi_rd_we_w),
          .rvfi_rd_addr_o      (c_rvfi_rd_addr_w),
          .rvfi_rd_wdata_o     (c_rvfi_rd_wdata_w),
          .rvfi_mem_we_o       (c_rvfi_mem_we_w),
          .rvfi_mem_addr_o     (c_rvfi_mem_addr_w),
          .rvfi_mem_wdata_o    (c_rvfi_mem_wdata_w),
          .rvfi_mem_size_o     (c_rvfi_mem_size_w),
          .rvfi_csr_we_o       (c_rvfi_csr_we_w),
          .rvfi_csr_addr_o     (c_rvfi_csr_addr_w),
          .rvfi_csr_wdata_o    (c_rvfi_csr_wdata_w),
          .pg16k_en_i          (pg16k_en_i),
          .chimera_inj_ready_o (c_chimera_rdy_w)
      );
      /* verilator lint_on PINCONNECTEMPTY */

      // Retire lane-0 + store telemetry tap into mosaic_cluster_xver_ras
      assign core_ret_valid_w[c] = c_rvfi_valid_w[0];
      assign core_ret_we_w[c]    = c_rvfi_valid_w[0] && c_rvfi_mem_we_w[0];
      assign core_ret_pc_w[c]    = c_rvfi_valid_w[0] ? c_rvfi_pc_w[XLEN-1:0] : {XLEN{1'b0}};
      assign core_ret_rd_w[c]    = (c_rvfi_valid_w[0] && c_rvfi_rd_we_w[0]) ? c_rvfi_rd_addr_w[4:0] : 5'd0;
      assign core_ret_val_w[c]   = (c_rvfi_valid_w[0] && c_rvfi_rd_we_w[0]) ? c_rvfi_rd_wdata_w[XLEN-1:0] : {XLEN{1'b0}};
      assign core_ret_addr_w[c]  = (c_rvfi_valid_w[0] && c_rvfi_mem_we_w[0]) ? c_rvfi_mem_addr_w[XLEN-1:0] : {XLEN{1'b0}};
      assign core_ret_data_w[c]  = (c_rvfi_valid_w[0] && c_rvfi_mem_we_w[0]) ? c_rvfi_mem_wdata_w[XLEN-1:0] : {XLEN{1'b0}};
      assign core_ret_strb_w[c]  = !(c_rvfi_valid_w[0] && c_rvfi_mem_we_w[0]) ? 8'h00 :
                                   (c_rvfi_mem_size_w[2:0] == 3'd0) ? 8'h01 :
                                   (c_rvfi_mem_size_w[2:0] == 3'd1) ? 8'h03 :
                                   (c_rvfi_mem_size_w[2:0] == 3'd2) ? 8'h0F : 8'hFF;
    end
  end else begin : g_pod_pairs
    logic [NUM_PODS_EFF-1:0] pod_clamp_v;
    assign pod_any_bus_clamp_c = |pod_clamp_v;

    for (genvar p = 0; p < NUM_PODS_EFF; p = p + 1) begin : g_pod
      localparam int unsigned C0 = 2 * p;
      localparam int unsigned C1 = 2 * p + 1;

      logic        pod_rst_ni_w;
      logic [15:0] pod_irq_vec_w;

      /* verilator lint_off UNUSEDSIGNAL */
      logic [RET_N-1:0]      p_c0_ev_v_w, p_c1_ev_v_w;
      logic [RET_N*XLEN-1:0] p_c0_ev_pc_w, p_c1_ev_pc_w;
      logic        p_rst_sync_w;
      logic [31:0] p_prod_id_w;
      logic [2:0]  p_fus_st_w;
      logic        p_fus_act_w, p_fus_rej_w;
      logic [4:0]  p_fus_eff_w;
      logic [1:0]  p_dcls_mode_w, p_dcls_err_dr_w;
      logic [6:0]  p_dcls_fsm_w;
      logic        p_dcls_fault_w, p_dcls_locked_w, p_dcls_irqm_w;
      logic [7:0]  p_dcls_cause_w;
      logic [31:0] p_dcls_cyc_w, p_dcls_fcnt_w, p_dcls_esc_w;
      logic        p_wb_done_w;
      logic [3:0]  p_wb_cnt_w;
      logic        p_l0_fus_w, p_l0_bar_w, p_l0_ls_w, p_l0_sn_w;
      logic [31:0] p_l0_s0h_w, p_l0_s1h_w, p_l0_sinv_w, p_l0_finv_w;
      logic [15:0] p_l0_dbh_w, p_l0_bconf_w;
      logic [31:0] p_coh_d_w, p_coh_s_w, p_coh_w_w, p_coh_e_w, p_coh_u_w;
      logic        p_c0_busy_w, p_c0_trap_w, p_c1_busy_w, p_c1_trap_w;
      logic [31:0] p_c0_rob_w, p_c1_rob_w;
      /* verilator lint_on UNUSEDSIGNAL */

      assign pod_rst_ni_w  = dft_rst_bypass_i ? rst_ni
                             : (sys_rst_ni_c && !dbg_hart_reset_w[C0] && !dbg_hart_reset_w[C1]);
      assign pod_irq_vec_w = {12'd0,
                              (core_irq_seip_c[C0] | core_irq_seip_c[C1]),
                              (core_irq_meip_c[C0] | core_irq_meip_c[C1]),
                              (core_irq_mtip_c[C0] | core_irq_mtip_c[C1]),
                              (core_irq_msip_c[C0] | core_irq_msip_c[C1])};

      /* verilator lint_off PINCONNECTEMPTY */
      w4_pod_top #(
          .CORE0_RESET_PC  (RESET_PC),
          .CORE1_RESET_PC  (RESET_PC),
          .RST_SYNC_STAGES (RST_SYNC_STAGES),
          .ICG_EN          (ICG_EN)
      ) i_pod (
          .clk_i                  (clk_i),
          .rst_ni                 (pod_rst_ni_w),
          .safety_rst_ni          (safety_rst_ni_c),
          .rst_sync_o             (p_rst_sync_w),
          .dft_rst_bypass_i       (dft_rst_bypass_i),
          .dft_rst_ni             (rst_ni),
          .core_en_i              (2'b11),
          .cache_en_i             (cache_en_i),
          .fab_dyn_i              (fab_dyn_i),
          .fe_bpu_en_i            (fe_bpu_en_i),
          .fe_fast_fetch_en_i     (fe_fast_fetch_en_i),
          .coh_xbar_en_i          (1'b0),
          .peer_l1_snoop_en_i     (1'b1),
          .fuse_req_i             (pod_fuse_req_i[p]),
          .split_req_i            (pod_split_req_i[p]),
          .sw_coop_ack_i          (1'b1),
          .pending_obligations_i  (8'd0),
          .lockstep_req_i         (eff_ras_mode_c == 2'b01),
          .lockstep_exit_req_i    (eff_ras_mode_c != 2'b01),
          .dcls_ecc_dbe_i         (sentinel_fault_w),
          .pod_irq_vec_i          (pod_irq_vec_w),
          .pod_mtime_i            (aclint_mtime_w),

          .c0_imem_req_valid_o    (core_imem_req_valid[C0]),
          .c0_imem_req_ready_i    (core_imem_req_ready[C0]),
          .c0_imem_req_addr_o     (core_imem_req_addr[C0]),
          .c0_imem_req_size_o     (core_imem_req_size[C0]),
          .c0_imem_req_id_o       (core_imem_req_id[C0]),
          .c0_imem_req_epoch_o    (core_imem_req_epoch[C0]),
          .c0_imem_rsp_valid_i    (core_imem_rsp_valid[C0]),
          .c0_imem_rsp_ready_o    (core_imem_rsp_ready[C0]),
          .c0_imem_rsp_rdata_i    (core_imem_rsp_rdata[C0]),
          .c0_imem_rsp_fault_i    (core_imem_rsp_fault[C0]),
          .c0_imem_rsp_id_i       (core_imem_rsp_id[C0]),
          .c0_imem_rsp_epoch_i    (core_imem_rsp_epoch[C0]),
          .c0_imem_rsp_len_i      (core_imem_rsp_len[C0]),

          .c0_dmem_req_valid_o    (core_dmem_req_valid[C0]),
          .c0_dmem_req_ready_i    (core_dmem_req_ready[C0]),
          .c0_dmem_req_we_o       (core_dmem_req_we[C0]),
          .c0_dmem_req_addr_o     (core_dmem_req_addr[C0]),
          .c0_dmem_req_size_o     (core_dmem_req_size[C0]),
          .c0_dmem_req_wstrb_o    (core_dmem_req_wstrb[C0]),
          .c0_dmem_req_wdata_o    (core_dmem_req_wdata[C0]),
          .c0_dmem_req_amo_o      (core_dmem_req_amo[C0]),
          .c0_dmem_req_amo_op_o   (core_dmem_req_amo_op[C0]),
          .c0_dmem_req_aq_o       (core_dmem_req_aq[C0]),
          .c0_dmem_req_rl_o       (core_dmem_req_rl[C0]),
          .c0_dmem_rsp_valid_i    (core_dmem_rsp_valid[C0]),
          .c0_dmem_rsp_ready_o    (core_dmem_rsp_ready[C0]),
          .c0_dmem_rsp_rdata_i    (core_dmem_rsp_rdata[C0]),
          .c0_dmem_rsp_fault_i    (core_dmem_rsp_fault[C0]),
          .c0_ext_write_valid_i   (core_snoop_inv_valid[C0]),
          .c0_ext_write_addr_i    (core_snoop_inv_pa[C0]),
          .c0_ext_write_bytes_i   (4'd8),

          .c1_imem_req_valid_o    (core_imem_req_valid[C1]),
          .c1_imem_req_ready_i    (core_imem_req_ready[C1]),
          .c1_imem_req_addr_o     (core_imem_req_addr[C1]),
          .c1_imem_req_size_o     (core_imem_req_size[C1]),
          .c1_imem_req_id_o       (core_imem_req_id[C1]),
          .c1_imem_req_epoch_o    (core_imem_req_epoch[C1]),
          .c1_imem_rsp_valid_i    (core_imem_rsp_valid[C1]),
          .c1_imem_rsp_ready_o    (core_imem_rsp_ready[C1]),
          .c1_imem_rsp_rdata_i    (core_imem_rsp_rdata[C1]),
          .c1_imem_rsp_fault_i    (core_imem_rsp_fault[C1]),
          .c1_imem_rsp_id_i       (core_imem_rsp_id[C1]),
          .c1_imem_rsp_epoch_i    (core_imem_rsp_epoch[C1]),
          .c1_imem_rsp_len_i      (core_imem_rsp_len[C1]),

          .c1_dmem_req_valid_o    (core_dmem_req_valid[C1]),
          .c1_dmem_req_ready_i    (core_dmem_req_ready[C1]),
          .c1_dmem_req_we_o       (core_dmem_req_we[C1]),
          .c1_dmem_req_addr_o     (core_dmem_req_addr[C1]),
          .c1_dmem_req_size_o     (core_dmem_req_size[C1]),
          .c1_dmem_req_wstrb_o    (core_dmem_req_wstrb[C1]),
          .c1_dmem_req_wdata_o    (core_dmem_req_wdata[C1]),
          .c1_dmem_req_amo_o      (core_dmem_req_amo[C1]),
          .c1_dmem_req_amo_op_o   (core_dmem_req_amo_op[C1]),
          .c1_dmem_req_aq_o       (core_dmem_req_aq[C1]),
          .c1_dmem_req_rl_o       (core_dmem_req_rl[C1]),
          .c1_dmem_rsp_valid_i    (core_dmem_rsp_valid[C1]),
          .c1_dmem_rsp_ready_o    (core_dmem_rsp_ready[C1]),
          .c1_dmem_rsp_rdata_i    (core_dmem_rsp_rdata[C1]),
          .c1_dmem_rsp_fault_i    (core_dmem_rsp_fault[C1]),
          .c1_ext_write_valid_i   (core_snoop_inv_valid[C1]),
          .c1_ext_write_addr_i    (core_snoop_inv_pa[C1]),
          .c1_ext_write_bytes_i   (4'd8),

          .sh_dmem_req_valid_o    (),
          .sh_dmem_req_we_o       (),
          .sh_dmem_req_addr_o     (),
          .sh_dmem_req_size_o     (),
          .sh_dmem_req_wstrb_o    (),
          .sh_dmem_req_wdata_o    (),
          .sh_dmem_req_amo_o      (),
          .sh_dmem_req_amo_op_o   (),
          .sh_dmem_req_aq_o       (),
          .sh_dmem_req_rl_o       (),
          .sh_dmem_rsp_ready_o    (),
          .ext_dma_req_ready_o    (),
          .ext_dma_rsp_valid_o    (),
          .ext_dma_rsp_fault_o    (),

          .product_id_o           (p_prod_id_w),
          .fusion_state_o         (p_fus_st_w),
          .fusion_active_o        (p_fus_act_w),
          .fusion_protocol_reject_o (p_fus_rej_w),
          .fusion_effective_width_o (p_fus_eff_w),
          .dcls_active_mode_o     (p_dcls_mode_w),
          .dcls_fsm_state_code_o  (p_dcls_fsm_w),
          .dcls_bus_clamp_o       (pod_clamp_v[p]),
          .dcls_safe_fault_o      (p_dcls_fault_w),
          .dcls_lockstep_locked_o (p_dcls_locked_w),
          .dcls_err_dr_o          (p_dcls_err_dr_w),
          .dcls_fault_cause_mask_o(p_dcls_cause_w),
          .dcls_lockstep_cyc_o    (p_dcls_cyc_w),
          .dcls_fault_cnt_o       (p_dcls_fcnt_w),
          .dcls_escaped_stores_o  (p_dcls_esc_w),
          .dcls_irq_mask_o        (p_dcls_irqm_w),
          .wb_drain_done_o        (p_wb_done_w),
          .wb_drain_cnt_o         (p_wb_cnt_w),
          .l0_mode_fused_o        (p_l0_fus_w),
          .l0_barrier_clean_o     (p_l0_bar_w),
          .l0_lockstep_mode_o     (p_l0_ls_w),
          .l0_snoop_en_o          (p_l0_sn_w),
          .l0_s0_hit_cnt_o        (p_l0_s0h_w),
          .l0_s1_hit_cnt_o        (p_l0_s1h_w),
          .l0_dual_bank_hit_cnt_o (p_l0_dbh_w),
          .l0_bank_conflict_cnt_o (p_l0_bconf_w),
          .l0_snoop_inv_cnt_o     (p_l0_sinv_w),
          .l0_flash_inv_cnt_o     (p_l0_finv_w),
          .coh_dir_req_ctr_o      (p_coh_d_w),
          .coh_snoop_ctr_o        (p_coh_s_w),
          .coh_wb_drain_ctr_o     (p_coh_w_w),
          .coh_evict_snoop_ctr_o  (p_coh_e_w),
          .coh_upg_ctr_o          (p_coh_u_w),

          .c0_commit_ctr_o        (core_commit_ctr_w[C0]),
          .c0_arch_pc_o           (core_arch_pc_w[C0]),
          .c0_inflight_busy_o     (p_c0_busy_w),
          .c0_trap_valid_o        (p_c0_trap_w),
          .c0_wfi_halt_o          (core_wfi_halt_w[C0]),
          .c0_rob_occupied_o      (p_c0_rob_w),
          .c0_ev_valid_o          (p_c0_ev_v_w),
          .c0_ev_pc_o             (p_c0_ev_pc_w),

          .c1_commit_ctr_o        (core_commit_ctr_w[C1]),
          .c1_arch_pc_o           (core_arch_pc_w[C1]),
          .c1_inflight_busy_o     (p_c1_busy_w),
          .c1_trap_valid_o        (p_c1_trap_w),
          .c1_wfi_halt_o          (core_wfi_halt_w[C1]),
          .c1_rob_occupied_o      (p_c1_rob_w),
          .c1_ev_valid_o          (p_c1_ev_v_w),
          .c1_ev_pc_o             (p_c1_ev_pc_w)
      );
      /* verilator lint_on PINCONNECTEMPTY */

      assign core_ztso_snoop_busy[C0] = 1'b0;
      assign core_ztso_snoop_busy[C1] = 1'b0;
      assign core_coh_wr_valid[C0]    = core_dmem_req_valid[C0] && core_dmem_req_ready[C0] &&
                                        (core_dmem_req_we[C0] || core_dmem_req_amo[C0]);
      assign core_coh_wr_addr[C0]     = core_dmem_req_addr[C0];
      assign core_coh_wr_all[C0]      = 1'b0;
      assign core_coh_wr_valid[C1]    = core_dmem_req_valid[C1] && core_dmem_req_ready[C1] &&
                                        (core_dmem_req_we[C1] || core_dmem_req_amo[C1]);
      assign core_coh_wr_addr[C1]     = core_dmem_req_addr[C1];
      assign core_coh_wr_all[C1]      = 1'b0;

      assign core_ret_valid_w[C0]     = p_c0_ev_v_w[0];
      assign core_ret_we_w[C0]        = core_dmem_req_valid[C0] && core_dmem_req_we[C0];
      assign core_ret_pc_w[C0]        = p_c0_ev_pc_w[XLEN-1:0];
      assign core_ret_rd_w[C0]        = 5'd0;
      assign core_ret_val_w[C0]       = core_dmem_req_wdata[C0];
      assign core_ret_addr_w[C0]      = core_dmem_req_addr[C0];
      assign core_ret_data_w[C0]      = core_dmem_req_wdata[C0];
      assign core_ret_strb_w[C0]      = core_dmem_req_wstrb[C0];

      assign core_ret_valid_w[C1]     = p_c1_ev_v_w[0];
      assign core_ret_we_w[C1]        = core_dmem_req_valid[C1] && core_dmem_req_we[C1];
      assign core_ret_pc_w[C1]        = p_c1_ev_pc_w[XLEN-1:0];
      assign core_ret_rd_w[C1]        = 5'd0;
      assign core_ret_val_w[C1]       = core_dmem_req_wdata[C1];
      assign core_ret_addr_w[C1]      = core_dmem_req_addr[C1];
      assign core_ret_data_w[C1]      = core_dmem_req_wdata[C1];
      assign core_ret_strb_w[C1]      = core_dmem_req_wstrb[C1];
    end

    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_pod_ctl;
    assign unused_pod_ctl = (|fab_sched_mode_i) ^ ztso_force_en_i ^ (|core_snoop_inv_all);
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // Export per-core observability cleanly
  assign core_wfi_halt_o = core_wfi_halt_w;
  always_comb begin : comb_core_obs_export
    core_commit_ctr_flat_o = {(NUM_CORES*32){1'b0}};
    core_arch_pc_flat_o    = {(NUM_CORES*XLEN){1'b0}};
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      core_commit_ctr_flat_o[c*32   +: 32]   = core_commit_ctr_w[c];
      core_arch_pc_flat_o[c*XLEN +: XLEN]    = core_arch_pc_w[c];
    end
  end

  // =========================================================================
  // 6. Deadlock-Free Cluster L1D WB Coherence & Atomic Lock Coordinator
  //
  // Ensures 100% cache coherence across NUM_CORES write-back L1D caches
  // (`cache_en_i = 1`) backed by `mosaic_l2_coh_dir`, plus cross-core atomic
  // serialization for 2-beat core AMOs (`dmem_req_amo`):
  //   - Records per-core dirty cache-line writes (`coh_wr_valid_o`) into an
  //     8-entry exact line CAM per core (+ sound `dirty_all_q` overflow bit).
  //   - Immediately broadcasts peer snoop invalidations on `coh_wr_valid_o`
  //     (keeping clean peer L1Ds, LR/SC reservations, and `mosaic_ztso_snoop`
  //     coherent in real time).
  //   - Before a peer core's RAM request enters `mosaic_l2_coh_dir`, drains
  //     any conflicting dirty owner core cleanly into `mosaic_l2_coh_dir`
  //     (while L2 is completely free -> ZERO TL-C channel deadlock!).
  // =========================================================================
  localparam int unsigned DIRTY_CAM_N = 8;
  localparam int unsigned LINE_W      = PA_W - 6;

  logic [DIRTY_CAM_N-1:0] dirty_v_q     [0:NUM_CORES-1];
  logic [LINE_W-1:0]      dirty_line_q  [0:NUM_CORES-1][0:DIRTY_CAM_N-1];
  logic [NUM_CORES-1:0]   dirty_all_q;

  // Peer snoop broadcast pulse registers (registered 1 cycle for zero comb loops)
  logic [NUM_CORES-1:0]   peer_snoop_v_q;
  logic [NUM_CORES-1:0]   peer_snoop_all_q;
  logic [XLEN-1:0]        peer_snoop_pa_q [0:NUM_CORES-1];

  // Dirty-drain FSM (one drain transaction at a time; target core NEVER stalled)
  typedef enum logic [1:0] {
    DR_IDLE   = 2'd0,
    DR_PULSE  = 2'd1,
    DR_SETTLE = 2'd2,
    DR_WAIT   = 2'd3
  } drain_state_e;

  drain_state_e           dr_state_q;
  logic [CORE_W-1:0]      dr_target_q;
  logic [LINE_W-1:0]      dr_line_q;
  logic                   dr_all_q;
  logic [NUM_CORES-1:0]   dr_rr_ptr_q;
  logic [10:0]            dr_wdg_q;

  // Cluster 2-beat AMO serialization lock + 1-hot fair admission arbiter
  logic                   amo_lock_q;
  logic [CORE_W-1:0]      amo_owner_q;
  logic [LINE_W-1:0]      amo_line_q;
  logic                   amo_rd_done_q;
  logic                   amo_wr_sent_q;
  logic [5:0]             amo_idle_cnt_q;
  logic [NUM_CORES-1:0]   amo_rr_ptr_q;
  logic [NUM_CORES-1:0]   amo_req_vec_c;
  logic [NUM_CORES-1:0]   amo_pick_oh_c;

  // Per-core DMEM route & RAM write-completion tracking
  logic [NUM_CORES-1:0]   core_dmem_route_mmio_q;
  logic [NUM_CORES-1:0]   core_dmem_inflight_q;
  logic [NUM_CORES-1:0]   core_dmem_clamp_rsp_q;
  logic [NUM_CORES-1:0]   core_dmem_wr_inflight_q;
  logic [XLEN-1:0]        core_dmem_wr_addr_q [0:NUM_CORES-1];

  // Per-core split between coherent RAM (TileLink bridge -> MoXOR-L2) & MMIO
  logic [NUM_CORES-1:0]   dmem_is_mmio_c;
  logic [NUM_CORES-1:0]   dmem_bus_blocked_c;
  logic [NUM_CORES-1:0]   dmem_dirty_conflict_c;
  logic [CORE_W-1:0]      dmem_dirty_owner_c  [0:NUM_CORES-1];
  logic [NUM_CORES-1:0]   dmem_dirty_is_all_c;
  logic [NUM_CORES-1:0]   dmem_amo_blocked_c;

  // Bridge & MMIO per-core handshake signals
  logic [NUM_CORES-1:0]   br_dmem_req_valid_c;
  logic [NUM_CORES-1:0]   br_dmem_req_ready_w;
  logic [NUM_CORES-1:0]   br_dmem_rsp_valid_w;
  logic [NUM_CORES-1:0]   br_dmem_rsp_ready_c;
  logic [XLEN-1:0]        br_dmem_rsp_rdata_w [0:NUM_CORES-1];
  logic [NUM_CORES-1:0]   br_dmem_rsp_fault_w;

  logic [NUM_CORES-1:0]   mmio_core_req_valid_c;
  logic [NUM_CORES-1:0]   mmio_core_req_ready_w;
  logic [NUM_CORES-1:0]   mmio_core_rsp_valid_w;
  logic [NUM_CORES-1:0]   mmio_core_rsp_ready_c;
  logic [XLEN-1:0]        mmio_core_rsp_rdata_w [0:NUM_CORES-1];
  logic [NUM_CORES-1:0]   mmio_core_rsp_fault_w;

  // Detect dirty conflicts & AMO serialization blocks per core
  always_comb begin : comb_coh_conflict
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      logic [LINE_W-1:0] req_line;
      logic              hit_owner;
      logic [CORE_W-1:0] owner_id;
      logic              owner_all;

      dmem_is_mmio_c[c] = !pa_is_ram(core_dmem_req_addr[c]);
      req_line          = core_dmem_req_addr[c][PA_W-1:6];
      hit_owner         = 1'b0;
      owner_id          = {CORE_W{1'b0}};
      owner_all         = 1'b0;

      if (cache_en_i && !POD_EN_EFF && core_dmem_req_valid[c] && !dmem_is_mmio_c[c] &&
          !(dr_state_q != DR_IDLE && (dr_target_q == CORE_W'(c)))) begin
        for (int unsigned o = 0; o < NUM_CORES; o = o + 1) begin
          if ((o != c) && !hit_owner) begin
            if (dirty_all_q[o]) begin
              hit_owner = 1'b1;
              owner_id  = CORE_W'(o);
              owner_all = 1'b1;
            end else begin
              for (int unsigned k = 0; k < DIRTY_CAM_N; k = k + 1) begin
                if (dirty_v_q[o][k] && (dirty_line_q[o][k] == req_line) && !hit_owner) begin
                  hit_owner = 1'b1;
                  owner_id  = CORE_W'(o);
                  owner_all = 1'b0;
                end
              end
            end
          end
        end
      end

      dmem_dirty_conflict_c[c] = hit_owner;
      dmem_dirty_owner_c[c]    = owner_id;
      dmem_dirty_is_all_c[c]   = owner_all;

      // Safety clamp / dynamic core fence blocks writes & external requests
      dmem_bus_blocked_c[c] = (!xver_core_bus_en_w[c] && core_dmem_req_we[c]) ||
                              (cluster_bus_clamp_c && core_dmem_req_we[c]);

      // Eligible AMO Beat-1 starters when lock is currently free
      amo_req_vec_c[c] = !amo_lock_q && core_dmem_req_valid[c] && !dmem_is_mmio_c[c] &&
                         !core_dmem_inflight_q[c] && !core_dmem_clamp_rsp_q[c] &&
                         !hit_owner && !dmem_bus_blocked_c[c] &&
                         core_dmem_req_amo[c] && !core_dmem_req_we[c];
    end

    // Strictly 1-hot AMO Beat-1 admission grant (eliminates simultaneous multi-core AMO races)
    amo_pick_oh_c = rr_pick_core_oh(amo_req_vec_c, amo_rr_ptr_q);

    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      logic [LINE_W-1:0] req_line_a;
      req_line_a = core_dmem_req_addr[c][PA_W-1:6];
      dmem_amo_blocked_c[c] =
          (amo_lock_q && (amo_owner_q != CORE_W'(c)) &&
           core_dmem_req_valid[c] && !dmem_is_mmio_c[c] &&
           (core_dmem_req_amo[c] || (req_line_a == amo_line_q)) &&
           !(dr_state_q != DR_IDLE && (dr_target_q == CORE_W'(c)))) ||
          (!amo_lock_q && amo_req_vec_c[c] && !amo_pick_oh_c[c]);
    end
  end

  logic [NUM_CORES-1:0] dr_pick_oh_c;
  logic [CORE_W-1:0]    dr_pick_cid_c;
  assign dr_pick_oh_c  = rr_pick_core_oh(dmem_dirty_conflict_c, dr_rr_ptr_q);
  assign dr_pick_cid_c = core_oh_to_idx(dr_pick_oh_c);

  always_ff @(posedge clk_i) begin : ff_coh_coord
    if (sys_rst_sync_c) begin
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        dirty_v_q[c]       <= {DIRTY_CAM_N{1'b0}};
        peer_snoop_pa_q[c] <= {XLEN{1'b0}};
        for (int unsigned k = 0; k < DIRTY_CAM_N; k = k + 1) begin
          dirty_line_q[c][k] <= {LINE_W{1'b0}};
        end
      end
      dirty_all_q      <= {NUM_CORES{1'b0}};
      peer_snoop_v_q   <= {NUM_CORES{1'b0}};
      peer_snoop_all_q <= {NUM_CORES{1'b0}};
      dr_state_q       <= DR_IDLE;
      dr_target_q      <= {CORE_W{1'b0}};
      dr_line_q        <= {LINE_W{1'b0}};
      dr_all_q         <= 1'b0;
      dr_rr_ptr_q      <= {{(NUM_CORES-1){1'b0}}, 1'b1};
      dr_wdg_q         <= 11'd0;
      amo_lock_q       <= 1'b0;
      amo_owner_q      <= {CORE_W{1'b0}};
      amo_line_q       <= {LINE_W{1'b0}};
      amo_rd_done_q    <= 1'b0;
      amo_wr_sent_q    <= 1'b0;
      amo_idle_cnt_q   <= 6'd0;
      amo_rr_ptr_q     <= {{(NUM_CORES-1){1'b0}}, 1'b1};
    end else begin
      logic [NUM_CORES-1:0] nxt_ps_v;
      logic [NUM_CORES-1:0] nxt_ps_all;
      logic [XLEN-1:0]      nxt_ps_pa [0:NUM_CORES-1];
      nxt_ps_v   = {NUM_CORES{1'b0}};
      nxt_ps_all = {NUM_CORES{1'b0}};
      for (int unsigned p = 0; p < NUM_CORES; p = p + 1) begin
        nxt_ps_pa[p] = {XLEN{1'b0}};
      end

      // 1a) Record per-core WB-L1D dirty writes & broadcast peer invalidations
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        if (core_coh_wr_valid[c] && pa_is_ram(core_coh_wr_addr[c])) begin
          // Track dirty line when L1D write-back cache is enabled
          if (cache_en_i && !POD_EN_EFF) begin
            if (core_coh_wr_all[c]) begin
              dirty_all_q[c] <= 1'b1;
            end else begin
              logic found_same;
              logic found_free;
              logic [LINE_W-1:0] wr_ln;
              wr_ln      = core_coh_wr_addr[c][PA_W-1:6];
              found_same = 1'b0;
              found_free = 1'b0;
              for (int unsigned k = 0; k < DIRTY_CAM_N; k = k + 1) begin
                if (dirty_v_q[c][k] && (dirty_line_q[c][k] == wr_ln)) found_same = 1'b1;
              end
              if (!found_same) begin
                for (int unsigned k = 0; k < DIRTY_CAM_N; k = k + 1) begin
                  if (!dirty_v_q[c][k] && !found_free) begin
                    dirty_v_q[c][k]    <= 1'b1;
                    dirty_line_q[c][k] <= wr_ln;
                    found_free         = 1'b1;
                  end
                end
                if (!found_free) dirty_all_q[c] <= 1'b1;
              end
            end
          end

          // Broadcast snoop invalidation to ALL OTHER cores (escalate to inv_all on collision)
          for (int unsigned p = 0; p < NUM_CORES; p = p + 1) begin
            if (p != c) begin
              if (nxt_ps_v[p] &&
                  (nxt_ps_pa[p][PA_W-1:6] != core_coh_wr_addr[c][PA_W-1:6])) begin
                nxt_ps_all[p] = 1'b1;
              end else begin
                nxt_ps_v[p]   = 1'b1;
                nxt_ps_all[p] = nxt_ps_all[p] || core_coh_wr_all[c];
                nxt_ps_pa[p]  = {core_coh_wr_addr[c][XLEN-1:6], 6'b000000};
              end
            end
          end
        end

        // 1b) Post-L2-commit RAM write snoop broadcast (invalidates any peer that
        //     read stale L2 data prior to a WB-L1D eviction or AMO Beat-2 commit!)
        if (core_dmem_wr_inflight_q[c] && br_dmem_rsp_valid_w[c] && br_dmem_rsp_ready_c[c]) begin
          for (int unsigned p = 0; p < NUM_CORES; p = p + 1) begin
            if (p != c) begin
              if (nxt_ps_v[p] &&
                  (nxt_ps_pa[p][PA_W-1:6] != core_dmem_wr_addr_q[c][PA_W-1:6])) begin
                nxt_ps_all[p] = 1'b1;
              end else begin
                nxt_ps_v[p]   = 1'b1;
                nxt_ps_pa[p]  = {core_dmem_wr_addr_q[c][XLEN-1:6], 6'b000000};
              end
            end
          end
        end
      end

      // 2) Dirty-Line Drain FSM
      case (dr_state_q)
        DR_IDLE: begin
          if (|dmem_dirty_conflict_c) begin
            dr_rr_ptr_q <= rr_rot_core_oh(dr_pick_oh_c);
            dr_target_q <= dmem_dirty_owner_c[dr_pick_cid_c];
            dr_line_q   <= core_dmem_req_addr[dr_pick_cid_c][PA_W-1:6];
            dr_all_q    <= dmem_dirty_is_all_c[dr_pick_cid_c];
            dr_wdg_q    <= 11'd0;
            dr_state_q  <= DR_PULSE;
          end
        end

        DR_PULSE: begin
          // Snoop pulse is asserted combinationally in DR_PULSE -> settle next cycle
          dr_state_q <= DR_SETTLE;
        end

        DR_SETTLE: begin
          dr_state_q <= DR_WAIT;
        end

        DR_WAIT: begin
          dr_wdg_q <= dr_wdg_q + 11'd1;
          if ((!core_ztso_snoop_busy[dr_target_q] && !core_dmem_inflight_q[dr_target_q]) ||
              (dr_wdg_q == 11'h7FF)) begin
            // Clear drained line(s) from target core's dirty CAM
            if (dr_all_q) begin
              dirty_all_q[dr_target_q] <= 1'b0;
              dirty_v_q[dr_target_q]   <= {DIRTY_CAM_N{1'b0}};
            end else begin
              for (int unsigned k = 0; k < DIRTY_CAM_N; k = k + 1) begin
                if (dirty_v_q[dr_target_q][k] && (dirty_line_q[dr_target_q][k] == dr_line_q)) begin
                  dirty_v_q[dr_target_q][k] <= 1'b0;
                end
              end
            end
            // Post-drain peer invalidation guarantees every peer observes fresh L2 state
            for (int unsigned p = 0; p < NUM_CORES; p = p + 1) begin
              if (CORE_W'(p) != dr_target_q) begin
                if (nxt_ps_v[p] && (nxt_ps_pa[p][PA_W-1:6] != dr_line_q)) begin
                  nxt_ps_all[p] = 1'b1;
                end else begin
                  nxt_ps_v[p]   = 1'b1;
                  nxt_ps_all[p] = nxt_ps_all[p] || dr_all_q;
                  nxt_ps_pa[p]  = {{(XLEN-PA_W){1'b0}}, dr_line_q, 6'b000000};
                end
              end
            end
            dr_state_q <= DR_IDLE;
          end
        end

        default: dr_state_q <= DR_IDLE;
      endcase

      // Commit merged 1-cycle peer snoop registers
      peer_snoop_v_q   <= nxt_ps_v;
      peer_snoop_all_q <= nxt_ps_all;
      for (int unsigned p = 0; p < NUM_CORES; p = p + 1) begin
        peer_snoop_pa_q[p] <= nxt_ps_pa[p];
      end

      // 3) Cross-Core 2-Beat AMO Atomicity Lock (1-hot admission + Beat-2 L2 commit)
      if (!amo_lock_q) begin
        for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
          if (br_dmem_req_valid_c[c] && br_dmem_req_ready_w[c] &&
              core_dmem_req_amo[c] && !core_dmem_req_we[c]) begin
            amo_lock_q     <= 1'b1;
            amo_owner_q    <= CORE_W'(c);
            amo_line_q     <= core_dmem_req_addr[c][PA_W-1:6];
            amo_rd_done_q  <= 1'b0;
            amo_wr_sent_q  <= 1'b0;
            amo_idle_cnt_q <= 6'd0;
            amo_rr_ptr_q   <= rr_rot_core_oh(amo_pick_oh_c);
          end
        end
      end else begin
        // Hold lock through Beat 2 L2 write completion so no peer can read stale L2 data
        if (amo_wr_sent_q) begin
          if (br_dmem_rsp_valid_w[amo_owner_q] && br_dmem_rsp_ready_c[amo_owner_q]) begin
            amo_lock_q     <= 1'b0;
            amo_rd_done_q  <= 1'b0;
            amo_wr_sent_q  <= 1'b0;
            amo_idle_cnt_q <= 6'd0;
          end
        end else if (br_dmem_req_valid_c[amo_owner_q] && br_dmem_req_ready_w[amo_owner_q] &&
                     core_dmem_req_amo[amo_owner_q] && core_dmem_req_we[amo_owner_q]) begin
          amo_wr_sent_q  <= 1'b1;
          amo_idle_cnt_q <= 6'd0;
        end else if (br_dmem_req_valid_c[amo_owner_q] && br_dmem_req_ready_w[amo_owner_q] &&
                     !core_dmem_req_amo[amo_owner_q]) begin
          amo_lock_q     <= 1'b0;
          amo_rd_done_q  <= 1'b0;
          amo_wr_sent_q  <= 1'b0;
          amo_idle_cnt_q <= 6'd0;
        end else begin
          if (br_dmem_rsp_valid_w[amo_owner_q] && br_dmem_rsp_ready_c[amo_owner_q]) begin
            amo_rd_done_q  <= 1'b1;
            amo_idle_cnt_q <= 6'd0;
          end else if (amo_rd_done_q) begin
            if (amo_idle_cnt_q == 6'd32) begin
              amo_lock_q     <= 1'b0;
              amo_rd_done_q  <= 1'b0;
              amo_wr_sent_q  <= 1'b0;
              amo_idle_cnt_q <= 6'd0;
            end else begin
              amo_idle_cnt_q <= amo_idle_cnt_q + 6'd1;
            end
          end
        end
      end
    end
  end

  // Per-core DMEM routing between TileLink-L2 (RAM) and SoC MMIO Fabric
  always_ff @(posedge clk_i) begin : ff_dmem_route
    if (sys_rst_sync_c) begin
      core_dmem_route_mmio_q  <= {NUM_CORES{1'b0}};
      core_dmem_inflight_q    <= {NUM_CORES{1'b0}};
      core_dmem_clamp_rsp_q   <= {NUM_CORES{1'b0}};
      core_dmem_wr_inflight_q <= {NUM_CORES{1'b0}};
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        core_dmem_wr_addr_q[c] <= {XLEN{1'b0}};
      end
    end else begin
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        if (core_dmem_clamp_rsp_q[c] && core_dmem_rsp_ready[c]) begin
          core_dmem_clamp_rsp_q[c] <= 1'b0;
        end
        if (core_dmem_rsp_valid[c] && core_dmem_rsp_ready[c] && !core_dmem_clamp_rsp_q[c]) begin
          core_dmem_inflight_q[c]    <= 1'b0;
          core_dmem_wr_inflight_q[c] <= 1'b0;
        end
        if (core_dmem_req_valid[c] && core_dmem_req_ready[c]) begin
          if (dmem_bus_blocked_c[c]) begin
            core_dmem_clamp_rsp_q[c] <= 1'b1;
          end else begin
            core_dmem_inflight_q[c]    <= 1'b1;
            core_dmem_route_mmio_q[c]  <= dmem_is_mmio_c[c];
            core_dmem_wr_inflight_q[c] <= !dmem_is_mmio_c[c] && core_dmem_req_we[c];
            core_dmem_wr_addr_q[c]     <= {core_dmem_req_addr[c][XLEN-1:6], 6'b000000};
          end
        end
      end
    end
  end

  always_comb begin : comb_dmem_fwd_valid
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      logic can_issue;
      can_issue = !core_dmem_inflight_q[c] && !core_dmem_clamp_rsp_q[c] &&
                  !dmem_dirty_conflict_c[c] && !dmem_amo_blocked_c[c];
      br_dmem_req_valid_c[c]   = core_dmem_req_valid[c] && can_issue &&
                                 !dmem_is_mmio_c[c] && !dmem_bus_blocked_c[c];
      mmio_core_req_valid_c[c] = core_dmem_req_valid[c] && can_issue &&
                                 dmem_is_mmio_c[c] && !dmem_bus_blocked_c[c];
    end
  end

  always_comb begin : comb_dmem_bwd_ready
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      logic can_issue;
      can_issue = !core_dmem_inflight_q[c] && !core_dmem_clamp_rsp_q[c] &&
                  !dmem_dirty_conflict_c[c] && !dmem_amo_blocked_c[c];
      if (dmem_bus_blocked_c[c]) begin
        core_dmem_req_ready[c] = !core_dmem_inflight_q[c] && !core_dmem_clamp_rsp_q[c];
      end else if (dmem_is_mmio_c[c]) begin
        core_dmem_req_ready[c] = can_issue && mmio_core_req_ready_w[c];
      end else begin
        core_dmem_req_ready[c] = can_issue && br_dmem_req_ready_w[c];
      end
    end
  end

  always_comb begin : comb_dmem_rsp_mux
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      if (core_dmem_clamp_rsp_q[c]) begin
        core_dmem_rsp_valid[c]   = 1'b1;
        core_dmem_rsp_rdata[c]   = 64'd0;
        core_dmem_rsp_fault[c]   = 1'b1;
        br_dmem_rsp_ready_c[c]   = 1'b0;
        mmio_core_rsp_ready_c[c] = 1'b0;
      end else if (core_dmem_route_mmio_q[c]) begin
        core_dmem_rsp_valid[c]   = mmio_core_rsp_valid_w[c];
        core_dmem_rsp_rdata[c]   = mmio_core_rsp_rdata_w[c];
        core_dmem_rsp_fault[c]   = mmio_core_rsp_fault_w[c];
        br_dmem_rsp_ready_c[c]   = 1'b0;
        mmio_core_rsp_ready_c[c] = core_dmem_rsp_ready[c];
      end else begin
        core_dmem_rsp_valid[c]   = br_dmem_rsp_valid_w[c];
        core_dmem_rsp_rdata[c]   = br_dmem_rsp_rdata_w[c];
        core_dmem_rsp_fault[c]   = br_dmem_rsp_fault_w[c];
        br_dmem_rsp_ready_c[c]   = core_dmem_rsp_ready[c];
        mmio_core_rsp_ready_c[c] = 1'b0;
      end
    end
  end

  // =========================================================================
  // 7. Per-Core Upgraded TileLink 1.8.1 TL-C Bridges (TL_C_BURST64_EN = 1)
  //    Connected 1:1 to Master Ports [0..NUM_CORES-1] of `mosaic_l2_coh_dir`
  // =========================================================================
  logic [NUM_CORES-1:0]           l2_tl_a_valid;
  logic [NUM_CORES-1:0]           l2_tl_a_ready;
  logic [NUM_CORES*3-1:0]         l2_tl_a_opcode;
  logic [NUM_CORES*3-1:0]         l2_tl_a_param;
  logic [NUM_CORES*3-1:0]         l2_tl_a_size;
  logic [NUM_CORES*TL_SRC_W-1:0]  l2_tl_a_source;
  logic [NUM_CORES*PA_W-1:0]      l2_tl_a_addr;
  logic [NUM_CORES*8-1:0]         l2_tl_a_mask;
  logic [NUM_CORES*64-1:0]        l2_tl_a_data;

  logic [NUM_CORES-1:0]           l2_tl_b_valid;
  logic [NUM_CORES-1:0]           l2_tl_b_ready;
  logic [NUM_CORES*3-1:0]         l2_tl_b_opcode;
  logic [NUM_CORES*2-1:0]         l2_tl_b_param;
  logic [NUM_CORES*3-1:0]         l2_tl_b_size;
  logic [NUM_CORES*TL_SRC_W-1:0]  l2_tl_b_source;
  logic [NUM_CORES*PA_W-1:0]      l2_tl_b_addr;

  logic [NUM_CORES-1:0]           l2_tl_c_valid;
  logic [NUM_CORES-1:0]           l2_tl_c_ready;
  logic [NUM_CORES*3-1:0]         l2_tl_c_opcode;
  logic [NUM_CORES*3-1:0]         l2_tl_c_param;
  logic [NUM_CORES*3-1:0]         l2_tl_c_size;
  logic [NUM_CORES*TL_SRC_W-1:0]  l2_tl_c_source;
  logic [NUM_CORES*PA_W-1:0]      l2_tl_c_addr;
  logic [NUM_CORES*512-1:0]       l2_tl_c_line;

  logic [NUM_CORES-1:0]           l2_tl_d_valid;
  logic [NUM_CORES-1:0]           l2_tl_d_ready;
  logic [NUM_CORES*3-1:0]         l2_tl_d_opcode;
  logic [NUM_CORES*2-1:0]         l2_tl_d_param;
  logic [NUM_CORES*3-1:0]         l2_tl_d_size;
  logic [NUM_CORES*TL_SRC_W-1:0]  l2_tl_d_source;
  logic [NUM_CORES*TL_SINK_W-1:0] l2_tl_d_sink;
  logic [NUM_CORES*512-1:0]       l2_tl_d_line;
  logic [NUM_CORES*64-1:0]        l2_tl_d_data;
  logic [NUM_CORES*4-1:0]         l2_tl_d_beats;
  logic [NUM_CORES*3-1:0]         l2_tl_d_enc_mode;
  logic [NUM_CORES-1:0]           l2_tl_d_denied;
  logic [NUM_CORES-1:0]           l2_tl_d_corrupt;

  logic [NUM_CORES-1:0]           l2_tl_e_valid;
  logic [NUM_CORES-1:0]           l2_tl_e_ready;
  logic [NUM_CORES*TL_SINK_W-1:0] l2_tl_e_sink;

  logic [NUM_CORES-1:0]           l2_ztso_snoop_valid;
  logic [NUM_CORES*PA_W-1:0]      l2_ztso_snoop_pa;
  logic [NUM_CORES-1:0]           l2_ztso_snoop_busy_c;

  for (genvar m = 0; m < NUM_CORES; m = m + 1) begin : g_tl_bridge
    logic [XLEN-1:0]      br_a_addr_w;
    logic                 br_c_valid_w;
    logic                 br_c_ready_c;
    logic [2:0]           br_c_opcode_w;
    logic [2:0]           br_c_param_w;
    logic [2:0]           br_c_size_w;
    logic [TL_SRC_W-1:0]  br_c_source_w;
    logic [XLEN-1:0]      br_c_addr_w;
    logic [XLEN-1:0]      br_c_data_w;
    logic                 br_c_is_burst64_c;
    logic                 br_c_ext_stall_c;
    logic [2:0]           c_asm_cnt_q;
    logic [447:0]         c_asm_buf_q;
    logic                 br_snoop_v_w;
    logic                 br_snoop_all_w;
    logic [XLEN-1:0]      br_snoop_pa_w;
    logic                 br_imem_req_v_c;
    logic                 br_imem_req_r_w;

    /* verilator lint_off UNUSEDSIGNAL */
    logic br_a_corrupt_w, br_c_corrupt_w;
    logic unused_br_hi;
    assign unused_br_hi = br_a_corrupt_w ^ br_c_corrupt_w ^
                          (|br_a_addr_w[XLEN-1:PA_W]) ^ (|br_c_addr_w[XLEN-1:PA_W]) ^
                          (|L2_SET_W'(0)) ^ (|L2_DWAY_W'(0));
    /* verilator lint_on UNUSEDSIGNAL */

    // Gate new instruction fetch admission cleanly when hart is debug-halted
    assign br_imem_req_v_c        = core_imem_req_valid[m] && !dbg_halted_q[m];
    assign core_imem_req_ready[m] = br_imem_req_r_w && !dbg_halted_q[m];

    // Deadlock-free TileLink TL-C Channel B/C progress:
    // Never backpressure TL-C Probe/ProbeAck behind L1D WB drain (Channel A),
    // which would create a B/C -> A priority-inversion deadlock under multi-core
    // contention. Dirty L1D drains are serialized ahead of L2 admission by
    // Section 6 (`DR_WAIT` uses `core_ztso_snoop_busy[m]` while L2 is idle).
    assign l2_ztso_snoop_busy_c[m] = 1'b0;

    w4_chimera_mpu_tilelink_bridge #(
        .ADDR_W           (XLEN),
        .DATA_W           (XLEN),
        .SRC_W            (TL_SRC_W),
        .SINK_W           (TL_SINK_W),
        .SIZE_W           (TL_SIZE_W),
        .REQ_ID_W         (REQ_ID_W),
        .EPOCH_W          (EPOCH_W),
        .TL_C_COHERENT    (1'b1),
        .TL_UH_NATIVE_AMO (1'b0),
        .TL_C_ACQUIRE_EN  (1'b0),
        .TL_C_BURST64_EN  (1'b1)
    ) i_tl_bridge (
        .clk_i             (clk_i),
        .rst_i             (sys_rst_sync_c),
        .imem_req_valid_i  (br_imem_req_v_c),
        .imem_req_ready_o  (br_imem_req_r_w),
        .imem_req_addr_i   (core_imem_req_addr[m]),
        .imem_req_size_i   (core_imem_req_size[m]),
        .imem_req_id_i     (core_imem_req_id[m]),
        .imem_req_epoch_i  (core_imem_req_epoch[m]),
        .imem_rsp_valid_o  (core_imem_rsp_valid[m]),
        .imem_rsp_ready_i  (core_imem_rsp_ready[m]),
        .imem_rsp_rdata_o  (core_imem_rsp_rdata[m]),
        .imem_rsp_fault_o  (core_imem_rsp_fault[m]),
        .imem_rsp_id_o     (core_imem_rsp_id[m]),
        .imem_rsp_epoch_o  (core_imem_rsp_epoch[m]),
        .imem_rsp_len_o    (core_imem_rsp_len[m]),
        .dmem_req_valid_i  (br_dmem_req_valid_c[m]),
        .dmem_req_ready_o  (br_dmem_req_ready_w[m]),
        .dmem_req_we_i     (core_dmem_req_we[m]),
        .dmem_req_addr_i   (core_dmem_req_addr[m]),
        .dmem_req_size_i   (core_dmem_req_size[m]),
        .dmem_req_wstrb_i  (core_dmem_req_wstrb[m]),
        .dmem_req_wdata_i  (core_dmem_req_wdata[m]),
        .dmem_req_amo_i    (core_dmem_req_amo[m]),
        .dmem_req_amo_op_i (core_dmem_req_amo_op[m]),
        .dmem_req_aq_i     (core_dmem_req_aq[m]),
        .dmem_req_rl_i     (core_dmem_req_rl[m]),
        .dmem_rsp_valid_o  (br_dmem_rsp_valid_w[m]),
        .dmem_rsp_ready_i  (br_dmem_rsp_ready_c[m]),
        .dmem_rsp_rdata_o  (br_dmem_rsp_rdata_w[m]),
        .dmem_rsp_fault_o  (br_dmem_rsp_fault_w[m]),
        .snoop_inv_valid_o (br_snoop_v_w),
        .snoop_inv_all_o   (br_snoop_all_w),
        .snoop_inv_pa_o    (br_snoop_pa_w),
        .ztso_snoop_busy_i (l2_ztso_snoop_busy_c[m]),
        .tl_a_valid_o      (l2_tl_a_valid[m]),
        .tl_a_ready_i      (l2_tl_a_ready[m]),
        .tl_a_opcode_o     (l2_tl_a_opcode[m*3 +: 3]),
        .tl_a_param_o      (l2_tl_a_param[m*3 +: 3]),
        .tl_a_size_o       (l2_tl_a_size[m*3 +: 3]),
        .tl_a_source_o     (l2_tl_a_source[m*TL_SRC_W +: TL_SRC_W]),
        .tl_a_address_o    (br_a_addr_w),
        .tl_a_mask_o       (l2_tl_a_mask[m*8 +: 8]),
        .tl_a_data_o       (l2_tl_a_data[m*64 +: 64]),
        .tl_a_corrupt_o    (br_a_corrupt_w),
        .tl_b_valid_i      (l2_tl_b_valid[m]),
        .tl_b_ready_o      (l2_tl_b_ready[m]),
        .tl_b_opcode_i     (l2_tl_b_opcode[m*3 +: 3]),
        .tl_b_param_i      (l2_tl_b_param[m*2 +: 2]),
        .tl_b_mask_i       (8'hFF),
        .tl_b_corrupt_i    (1'b0),
        .tl_b_size_i       (l2_tl_b_size[m*3 +: 3]),
        .tl_b_source_i     (l2_tl_b_source[m*TL_SRC_W +: TL_SRC_W]),
        .tl_b_address_i    ({{(XLEN-PA_W){1'b0}}, l2_tl_b_addr[m*PA_W +: PA_W]}),
        .tl_c_valid_o      (br_c_valid_w),
        .tl_c_ready_i      (br_c_ready_c),
        .tl_c_opcode_o     (br_c_opcode_w),
        .tl_c_param_o      (br_c_param_w),
        .tl_c_size_o       (br_c_size_w),
        .tl_c_source_o     (br_c_source_w),
        .tl_c_address_o    (br_c_addr_w),
        .tl_c_data_o       (br_c_data_w),
        .tl_c_corrupt_o    (br_c_corrupt_w),
        .tl_d_valid_i      (l2_tl_d_valid[m]),
        .tl_d_ready_o      (l2_tl_d_ready[m]),
        .tl_d_opcode_i     (l2_tl_d_opcode[m*3 +: 3]),
        .tl_d_param_i      (l2_tl_d_param[m*2 +: 2]),
        .tl_d_size_i       (l2_tl_d_size[m*3 +: 3]),
        .tl_d_source_i     (l2_tl_d_source[m*TL_SRC_W +: TL_SRC_W]),
        .tl_d_sink_i       (l2_tl_d_sink[m*TL_SINK_W +: TL_SINK_W]),
        .tl_d_denied_i     (l2_tl_d_denied[m]),
        .tl_d_data_i       (l2_tl_d_data[m*64 +: 64]),
        .tl_d_corrupt_i    (l2_tl_d_corrupt[m]),
        .tl_e_valid_o      (l2_tl_e_valid[m]),
        .tl_e_ready_i      (l2_tl_e_ready[m]),
        .tl_e_sink_o       (l2_tl_e_sink[m*TL_SINK_W +: TL_SINK_W])
`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
        ,
        .probe_dirty_i     (tlc_probe_dirty_i[m]),
        .probe_wb_line_i   (tlc_probe_wb_line_i[m*512 +: 512]),
        .rel_req_valid_i   (tlc_rel_req_valid_i[m]),
        .rel_req_dirty_i   (tlc_rel_req_dirty_i[m]),
        .rel_req_param_i   (tlc_rel_req_param_i[m*3 +: 3]),
        .rel_req_size_i    (tlc_rel_req_size_i[m*3 +: 3]),
        .rel_req_source_i  (TL_SRC_W'(1)),
        .rel_req_addr_i    (tlc_rel_req_addr_i[m*XLEN +: XLEN]),
        .rel_req_line_i    (tlc_rel_req_line_i[m*512 +: 512])
`endif
    );

    // True 8-Beat 64b -> 512b TileLink TL-C Channel C Line Assembler
    // Collects beats 0..6 into `c_asm_buf_q` and presents `{beat7, c_asm_buf_q}`
    // atomically on beat 7 with full backpressure support (`br_c_ready_c`).
`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
    assign br_c_ext_stall_c = tlc_c_stall_i[m];
`else
    assign br_c_ext_stall_c = 1'b0;
`endif
    assign br_c_is_burst64_c = ((br_c_opcode_w == 3'd5) || (br_c_opcode_w == 3'd7)) &&
                               (br_c_size_w == 3'd6);

    always_ff @(posedge clk_i) begin : ff_c_line_asm
      if (sys_rst_sync_c) begin
        c_asm_cnt_q <= 3'd0;
        c_asm_buf_q <= 448'd0;
      end else if (br_c_valid_w && br_c_ready_c) begin
        if (br_c_is_burst64_c) begin
          if (c_asm_cnt_q != 3'd7) begin
            c_asm_buf_q[c_asm_cnt_q*64 +: 64] <= br_c_data_w;
            c_asm_cnt_q                       <= c_asm_cnt_q + 3'd1;
          end else begin
            c_asm_cnt_q <= 3'd0;
          end
        end else begin
          c_asm_cnt_q <= 3'd0;
        end
      end
    end

    always_comb begin : comb_c_line_asm
      logic [511:0] single_beat_line_v;
      single_beat_line_v                           = 512'd0;
      single_beat_line_v[br_c_addr_w[5:3]*64 +: 64] = br_c_data_w;

      l2_tl_c_opcode[m*3 +: 3]              = br_c_opcode_w;
      l2_tl_c_param[m*3 +: 3]               = br_c_param_w;
      l2_tl_c_size[m*3 +: 3]                = br_c_size_w;
      l2_tl_c_source[m*TL_SRC_W +: TL_SRC_W] = br_c_source_w;
      l2_tl_c_addr[m*PA_W +: PA_W]          = br_c_addr_w[PA_W-1:0];

      if (br_c_is_burst64_c) begin
        if (c_asm_cnt_q != 3'd7) begin
          l2_tl_c_valid[m]             = 1'b0;
          br_c_ready_c                 = !br_c_ext_stall_c;
          l2_tl_c_line[m*512 +: 512]   = {br_c_data_w, c_asm_buf_q};
        end else begin
          l2_tl_c_valid[m]             = br_c_valid_w && !br_c_ext_stall_c;
          br_c_ready_c                 = l2_tl_c_ready[m] && !br_c_ext_stall_c;
          l2_tl_c_line[m*512 +: 512]   = {br_c_data_w, c_asm_buf_q};
        end
      end else begin
        l2_tl_c_valid[m]             = br_c_valid_w && !br_c_ext_stall_c;
        br_c_ready_c                 = l2_tl_c_ready[m] && !br_c_ext_stall_c;
        l2_tl_c_line[m*512 +: 512]   = single_beat_line_v;
      end
    end

    assign l2_tl_a_addr[m*PA_W +: PA_W] = br_a_addr_w[PA_W-1:0];
`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
    assign tlc_c_beat_fire_obs_o[m]  = br_c_valid_w && br_c_ready_c;
    assign tlc_rel_ack_fire_obs_o[m] = l2_tl_d_valid[m] && l2_tl_d_ready[m] &&
                                       (l2_tl_d_opcode[m*3 +: 3] == 3'd6);
`endif

    // Merge dirty-drain snoop, peer-store snoop, and L2 TL-B/Ztso snoop
    logic dr_snoop_this_c;
    assign dr_snoop_this_c = (dr_state_q == DR_PULSE) && (dr_target_q == CORE_W'(m));

    always_comb begin : comb_snoop_merge
      logic [XLEN-1:0] sel_pa;
      logic            multi_diff;
      core_snoop_inv_valid[m] = dr_snoop_this_c || peer_snoop_v_q[m] ||
                                br_snoop_v_w || l2_ztso_snoop_valid[m];
      if (dr_snoop_this_c) begin
        sel_pa = {{(XLEN-PA_W){1'b0}}, dr_line_q, 6'b000000};
      end else if (peer_snoop_v_q[m]) begin
        sel_pa = peer_snoop_pa_q[m];
      end else if (br_snoop_v_w) begin
        sel_pa = br_snoop_pa_w;
      end else begin
        sel_pa = {{(XLEN-PA_W){1'b0}}, l2_ztso_snoop_pa[m*PA_W +: PA_W]};
      end
      // Escalate to inv_all if two simultaneous snoop sources target different lines
      multi_diff = (peer_snoop_v_q[m] && (peer_snoop_pa_q[m][PA_W-1:6] != sel_pa[PA_W-1:6])) ||
                   (br_snoop_v_w && (br_snoop_pa_w[PA_W-1:6] != sel_pa[PA_W-1:6])) ||
                   (l2_ztso_snoop_valid[m] && (l2_ztso_snoop_pa[m*PA_W + 6 +: LINE_W] != sel_pa[PA_W-1:6]));
      core_snoop_inv_pa[m]  = sel_pa;
      core_snoop_inv_all[m] = (dr_snoop_this_c && dr_all_q) ||
                              (peer_snoop_v_q[m] && peer_snoop_all_q[m]) ||
                              (br_snoop_v_w && br_snoop_all_w) ||
                              multi_diff;
    end
  end

  // =========================================================================
  // 8. Shared Coherent MoXOR-L2 Directory (`mosaic_l2_coh_dir`)
  // =========================================================================
  logic [NUM_BANKS-1:0]       l2_axi_arvalid;
  logic [NUM_BANKS-1:0]       l2_axi_arready;
  logic [NUM_BANKS*PA_W-1:0]  l2_axi_araddr;
  logic [NUM_BANKS*8-1:0]     l2_axi_arlen;
  logic [NUM_BANKS*3-1:0]     l2_axi_arsize;
  logic [NUM_BANKS*2-1:0]     l2_axi_arburst;
  logic [NUM_BANKS-1:0]       l2_axi_rvalid;
  logic [NUM_BANKS-1:0]       l2_axi_rready;
  logic [NUM_BANKS*64-1:0]    l2_axi_rdata;
  logic [NUM_BANKS*2-1:0]     l2_axi_rresp;
  logic [NUM_BANKS-1:0]       l2_axi_rlast;

  logic [NUM_BANKS-1:0]       l2_axi_awvalid;
  logic [NUM_BANKS-1:0]       l2_axi_awready;
  logic [NUM_BANKS*PA_W-1:0]  l2_axi_awaddr;
  logic [NUM_BANKS*8-1:0]     l2_axi_awlen;
  logic [NUM_BANKS*3-1:0]     l2_axi_awsize;
  logic [NUM_BANKS*2-1:0]     l2_axi_awburst;
  logic [NUM_BANKS-1:0]       l2_axi_wvalid;
  logic [NUM_BANKS-1:0]       l2_axi_wready;
  logic [NUM_BANKS*64-1:0]    l2_axi_wdata;
  logic [NUM_BANKS*8-1:0]     l2_axi_wstrb;
  logic [NUM_BANKS-1:0]       l2_axi_wlast;
  logic [NUM_BANKS-1:0]       l2_axi_bvalid;
  logic [NUM_BANKS-1:0]       l2_axi_bready;
  logic [NUM_BANKS*2-1:0]     l2_axi_bresp;

  logic [NUM_BANKS-1:0]       l2_bank_swmr_ok_w;
  logic [NUM_BANKS-1:0]       l2_bank_dom_ok_w;
  logic [NUM_BANKS-1:0]       l2_bank_ras_uncorr_w;
  logic [NUM_BANKS-1:0]       l2_bank_mshr_act_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic                       l2_tpl_rej_w;
  logic                       l2_pinv_v_w, l2_pinv_pg16k_w;
  logic [PPN_W-1:0]           l2_pinv_ppn_w;
  logic [7:0]                 l2_pinv_ep_w;
  logic                       l2_uoc_v_w, l2_ph_v_w;
  logic [PA_W-1:0]            l2_uoc_pa_w, l2_ph_pa_w;
  logic [DOM_W-1:0]           l2_ph_dom_w;
  logic [NUM_BANKS-1:0]       l2_bank_fl_w, l2_bank_healed_w, l2_bank_refetch_w;
  logic [31:0]                l2_zero_hits_w, l2_fl_hits_w;
  logic                       unused_l2_d_side;
  assign unused_l2_d_side = (|l2_tl_d_line) ^ (|l2_tl_d_beats) ^ (|l2_tl_d_enc_mode) ^
                            l2_tpl_rej_w ^ l2_pinv_v_w ^ l2_pinv_pg16k_w ^
                            (|l2_pinv_ppn_w) ^ (|l2_pinv_ep_w) ^ l2_uoc_v_w ^
                            (|l2_uoc_pa_w) ^ l2_ph_v_w ^ (|l2_ph_pa_w) ^ (|l2_ph_dom_w) ^
                            (|l2_bank_fl_w) ^ (|l2_bank_healed_w) ^ (|l2_bank_refetch_w) ^
                            (|l2_zero_hits_w) ^ (|l2_fl_hits_w);
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_l2_coh_dir #(
      .NUM_MASTERS             (NUM_CORES),
      .NUM_BANKS               (NUM_BANKS),
      .NUM_SETS                (L2_SETS),
      .TAG_WAYS                (L2_WAYS),
      .DATA_WAYS               (L2_DATA_WAYS),
      .PRCT_ENTRIES            (16),
      .SLO_ENTRIES             (16),
      .NUM_DOMAINS             (NUM_DOMAINS),
      .PA_W                    (PA_W),
      .SRC_W                   (TL_SRC_W),
      .SINK_W                  (TL_SINK_W),
      .AXI_DATA_W              (64),
      .DATA_PACK_WAY_INTO_ADDR (L2_PACK_WAY_EN),
      .ECC_EN                  (ECC_EN),
      .ICG_EN                  (ICG_EN),
      .STRICT_DOM_ISO          (1'b1),
      .CONST_LAT_EN            (1'b1)
  ) i_moxor_l2 (
      .clk_i                    (clk_i),
      .rst_i                    (sys_rst_sync_c),
      .test_en_i                (test_en_c),
      .ras_mode_i               (eff_ras_mode_c),
      .strict_dom_iso_i         (1'b1),
      .const_lat_en_i           (1'b1),
      .opt_local_tpl_en_i       (L2_OPT_TPL_EN),
      .pod_fused_en_i           (POD_EN_EFF && (|pod_fuse_req_i)),
      .pod_home_master_i        ({CORE_W{1'b0}}),
      .pod_mode_rebind_i        (1'b0),
      .pod_rebind_owner_i       ({CORE_W{1'b0}}),
`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
      .tpl64_wr_valid_i         (l2_tpl64_wr_valid_i),
      .tpl64_wr_dom_i           ({DOM_W{1'b0}}),
      .tpl64_wr_idx_i           (l2_tpl64_wr_idx_i),
      .tpl64_wr_data_i          (l2_tpl64_wr_data_i),
`else
      .tpl64_wr_valid_i         (1'b0),
      .tpl64_wr_dom_i           ({DOM_W{1'b0}}),
      .tpl64_wr_idx_i           (2'd0),
      .tpl64_wr_data_i          (64'd0),
`endif
      .tpl512_wr_valid_i        (1'b0),
      .tpl512_wr_dom_i          ({DOM_W{1'b0}}),
      .tpl512_wr_idx_i          (1'b0),
      .tpl512_wr_data_i         (512'd0),
      .dom_flush_valid_i        (1'b0),
      .dom_flush_id_i           ({DOM_W{1'b0}}),
      .tpl_wr_reject_o          (l2_tpl_rej_w),
      .barrier_req_valid_i      (1'b0),
      .barrier_req_kind_i       (2'd0),
      .barrier_req_ppn_i        ({PPN_W{1'b0}}),
      .barrier_req_pg16k_i      (1'b0),
      .barrier_req_exec_i       (1'b0),
      .page_inv_bcast_valid_o   (l2_pinv_v_w),
      .page_inv_ppn_o           (l2_pinv_ppn_w),
      .page_inv_pg16k_o         (l2_pinv_pg16k_w),
      .page_inv_epoch_o         (l2_pinv_ep_w),
      .coh_inv_uoc_valid_o      (l2_uoc_v_w),
      .coh_inv_uoc_pa_o         (l2_uoc_pa_w),
      .preview_hint_valid_o     (l2_ph_v_w),
      .preview_hint_pa_o        (l2_ph_pa_w),
      .preview_hint_dom_o       (l2_ph_dom_w),
      .ztso_snoop_valid_o       (l2_ztso_snoop_valid),
      .ztso_snoop_pa_o          (l2_ztso_snoop_pa),
      .ztso_snoop_busy_i        (l2_ztso_snoop_busy_c),
      .tl_a_valid_i             (l2_tl_a_valid),
      .tl_a_ready_o             (l2_tl_a_ready),
      .tl_a_opcode_i            (l2_tl_a_opcode),
      .tl_a_param_i             (l2_tl_a_param),
      .tl_a_size_i              (l2_tl_a_size),
      .tl_a_source_i            (l2_tl_a_source),
      .tl_a_addr_i              (l2_tl_a_addr),
      .tl_a_mask_i              (l2_tl_a_mask),
      .tl_a_data_i              (l2_tl_a_data),
      .tl_a_dom_i               ({(NUM_CORES*DOM_W){1'b0}}),
      .tl_a_pg16k_i             ({NUM_CORES{pg16k_en_i}}),
      .tl_a_cas_i               ({NUM_CORES{1'b0}}),
      .tl_a_cas_cmp_i           ({(NUM_CORES*64){1'b0}}),
      .tl_b_valid_o             (l2_tl_b_valid),
      .tl_b_ready_i             (l2_tl_b_ready),
      .tl_b_opcode_o            (l2_tl_b_opcode),
      .tl_b_param_o             (l2_tl_b_param),
      .tl_b_size_o              (l2_tl_b_size),
      .tl_b_source_o            (l2_tl_b_source),
      .tl_b_addr_o              (l2_tl_b_addr),
      .tl_c_valid_i             (l2_tl_c_valid),
      .tl_c_ready_o             (l2_tl_c_ready),
      .tl_c_opcode_i            (l2_tl_c_opcode),
      .tl_c_param_i             (l2_tl_c_param),
      .tl_c_size_i              (l2_tl_c_size),
      .tl_c_source_i            (l2_tl_c_source),
      .tl_c_addr_i              (l2_tl_c_addr),
      .tl_c_line_i              (l2_tl_c_line),
      .tl_c_dom_i               ({(NUM_CORES*DOM_W){1'b0}}),
      .tl_d_valid_o             (l2_tl_d_valid),
      .tl_d_ready_i             (l2_tl_d_ready),
      .tl_d_opcode_o            (l2_tl_d_opcode),
      .tl_d_param_o             (l2_tl_d_param),
      .tl_d_size_o              (l2_tl_d_size),
      .tl_d_source_o            (l2_tl_d_source),
      .tl_d_sink_o              (l2_tl_d_sink),
      .tl_d_line_o              (l2_tl_d_line),
      .tl_d_data_o              (l2_tl_d_data),
      .tl_d_link_beats_o        (l2_tl_d_beats),
      .tl_d_enc_mode_o          (l2_tl_d_enc_mode),
      .tl_d_denied_o            (l2_tl_d_denied),
      .tl_d_corrupt_o           (l2_tl_d_corrupt),
      .tl_e_valid_i             (l2_tl_e_valid),
      .tl_e_ready_o             (l2_tl_e_ready),
      .tl_e_sink_i              (l2_tl_e_sink),
      .axi_arvalid_o            (l2_axi_arvalid),
      .axi_arready_i            (l2_axi_arready),
      .axi_araddr_o             (l2_axi_araddr),
      .axi_arlen_o              (l2_axi_arlen),
      .axi_arsize_o             (l2_axi_arsize),
      .axi_arburst_o            (l2_axi_arburst),
      .axi_rvalid_i             (l2_axi_rvalid),
      .axi_rready_o             (l2_axi_rready),
      .axi_rdata_i              (l2_axi_rdata),
      .axi_rresp_i              (l2_axi_rresp),
      .axi_rlast_i              (l2_axi_rlast),
      .axi_awvalid_o            (l2_axi_awvalid),
      .axi_awready_i            (l2_axi_awready),
      .axi_awaddr_o             (l2_axi_awaddr),
      .axi_awlen_o              (l2_axi_awlen),
      .axi_awsize_o             (l2_axi_awsize),
      .axi_awburst_o            (l2_axi_awburst),
      .axi_wvalid_o             (l2_axi_wvalid),
      .axi_wready_i             (l2_axi_wready),
      .axi_wdata_o              (l2_axi_wdata),
      .axi_wstrb_o              (l2_axi_wstrb),
      .axi_wlast_o              (l2_axi_wlast),
      .axi_bvalid_i             (l2_axi_bvalid),
      .axi_bready_o             (l2_axi_bready),
      .axi_bresp_i              (l2_axi_bresp),
      .bank_fastlane_hit_o      (l2_bank_fl_w),
      .bank_ras_healed_o        (l2_bank_healed_w),
      .bank_ras_refetch_o       (l2_bank_refetch_w),
      .bank_ras_uncorr_o        (l2_bank_ras_uncorr_w),
      .bank_sentinel_swmr_ok_o  (l2_bank_swmr_ok_w),
      .bank_sentinel_dom_ok_o   (l2_bank_dom_ok_w),
      .bank_sentinel_mshr_act_o (l2_bank_mshr_act_w),
      .total_hits_o             (l2_total_hits_o),
      .total_misses_o           (l2_total_misses_o),
      .total_probes_o           (l2_total_probes_o),
      .total_zero_hits_o        (l2_zero_hits_w),
      .total_comp_16b_o         (l2_total_comp_16b_o),
      .total_comp_32b_o         (l2_total_comp_32b_o),
      .total_fastlane_hits_o    (l2_fl_hits_w)
`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
      ,
      .mbist_en_i               (l2_mbist_en_i),
      .mbist_bank_i             (l2_mbist_bank_i),
      .mbist_ce_i               (l2_mbist_ce_i),
      .mbist_we_i               (l2_mbist_we_i),
      .mbist_sub_i              (l2_mbist_sub_i),
      .mbist_way_i              (l2_mbist_way_i),
      .mbist_set_i              (l2_mbist_set_i),
      .mbist_wdata_i            (l2_mbist_wdata_i),
      .mbist_rdata_o            (l2_mbist_rdata_o),
      .bank_data_subbank_ce_o   (l2_bank_subbank_ce_o)
`endif
  );

`ifdef MOSAIC_L2_CLUSTER_AUDIT_PORTS
  assign l2_bank_ras_healed_obs_o  = l2_bank_healed_w;
  assign l2_bank_ras_refetch_obs_o = l2_bank_refetch_w;
  assign l2_bank_ras_uncorr_obs_o  = l2_bank_ras_uncorr_w;
  assign l2_zero_hits_obs_o        = l2_zero_hits_w;
  assign l2_tl_d_fire_obs_o        = l2_tl_d_valid & l2_tl_d_ready;
  assign l2_tl_d_link_beats_obs_o  = l2_tl_d_beats;
  assign l2_tl_d_enc_mode_obs_o    = l2_tl_d_enc_mode;
`endif

  // =========================================================================
  // 9. Cluster XVer/TMR/RAS & Coh-Sentinel Safety Subsystem
  // =========================================================================
  if (ENABLE_XVER_RAS) begin : g_xver_ras
    // Pad XVer width to >= 2 cores when NUM_CORES == 1 so mosaic_cluster_xver_ras
    // compiles with zero Verilator UNSIGNED warnings and zero edits to rtl/core/*.
    localparam int unsigned XVER_N = (NUM_CORES < 2) ? 2 : NUM_CORES;

    logic [XVER_N-1:0]      xv_valid_c;
    logic [XVER_N-1:0]      xv_we_c;
    logic [XVER_N*XLEN-1:0] xv_pc_c;
    logic [XVER_N*5-1:0]    xv_rd_c;
    logic [XVER_N*XLEN-1:0] xv_val_c;
    logic [XVER_N*XLEN-1:0] xv_addr_c;
    logic [XVER_N*XLEN-1:0] xv_data_c;
    logic [XVER_N*8-1:0]    xv_strb_c;
    logic [XVER_N-1:0]      xv_grp_b_c;
    logic [XVER_N*64-1:0]   xv_misr_full_w;
    logic [XVER_N-1:0]      xv_fenced_full_w;
    logic [XVER_N-1:0]      xv_bus_en_full_w;
    logic [XVER_N-1:0]      xv_active_full_w;

    always_comb begin : comb_xver_pack
      xv_valid_c = {XVER_N{1'b0}};
      xv_we_c    = {XVER_N{1'b0}};
      xv_pc_c    = {(XVER_N*XLEN){1'b0}};
      xv_rd_c    = {(XVER_N*5){1'b0}};
      xv_val_c   = {(XVER_N*XLEN){1'b0}};
      xv_addr_c  = {(XVER_N*XLEN){1'b0}};
      xv_data_c  = {(XVER_N*XLEN){1'b0}};
      xv_strb_c  = {(XVER_N*8){1'b0}};
      xv_grp_b_c = {XVER_N{1'b0}};
      for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
        logic [XLEN-1:0] inj_xor;
        inj_xor = xver_inj_core_mask_i[c] ? xver_inj_data_xor_i : {XLEN{1'b0}};
        xv_valid_c[c]               = core_ret_valid_w[c];
        xv_we_c[c]                  = core_ret_we_w[c];
        xv_pc_c[c*XLEN   +: XLEN]   = core_ret_pc_w[c];
        xv_rd_c[c*5      +: 5]      = core_ret_rd_w[c];
        xv_val_c[c*XLEN  +: XLEN]   = core_ret_val_w[c]  ^ inj_xor;
        xv_addr_c[c*XLEN +: XLEN]   = core_ret_addr_w[c];
        xv_data_c[c*XLEN +: XLEN]   = core_ret_data_w[c] ^ inj_xor;
        xv_strb_c[c*8    +: 8]      = core_ret_strb_w[c];
        xv_grp_b_c[c]               = xver_audit_group_b_i[c] || csr_audit_group_b_q[c];
      end
      if (NUM_CORES == 1) begin
        // Mirror core 0 onto shadow slot 1 so 1-core mode never trips DCLS/Audit
        xv_valid_c[1]               = xv_valid_c[0];
        xv_we_c[1]                  = xv_we_c[0];
        xv_pc_c[XLEN   +: XLEN]     = xv_pc_c[0 +: XLEN];
        xv_rd_c[5      +: 5]        = xv_rd_c[0 +: 5];
        xv_val_c[XLEN  +: XLEN]     = xv_val_c[0 +: XLEN];
        xv_addr_c[XLEN +: XLEN]     = xv_addr_c[0 +: XLEN];
        xv_data_c[XLEN +: XLEN]     = xv_data_c[0 +: XLEN];
        xv_strb_c[8    +: 8]        = xv_strb_c[0 +: 8];
        xv_grp_b_c[1]               = xv_grp_b_c[0];
      end
    end

    mosaic_coh_sentinel #(
        .NUM_BANKS (NUM_BANKS),
        .WDG_W     (12)
    ) i_coh_sentinel (
        .clk_i                  (clk_i),
        .safety_rst_n_i         (safety_rst_ni_c),
        .sentinel_en_i          (eff_sentinel_en_c),
        .wdg_limit_i            (eff_wdg_limit_c),
        .bank_swmr_ok_i         (l2_bank_swmr_ok_w),
        .bank_dom_ok_i          (l2_bank_dom_ok_w),
        .bank_ras_uncorr_i      (l2_bank_ras_uncorr_w),
        .bank_mshr_active_i     (l2_bank_mshr_act_w),
        .bank_tag_parity_err_i  ({NUM_BANKS{1'b0}}),
        .bank_prct_parity_err_i ({NUM_BANKS{1'b0}}),
        .inj_fault_en_i         (sentinel_inj_en_i),
        .inj_fault_sel_i        (sentinel_inj_sel_i),
        .inj_dualrail_seu_i     (sentinel_inj_dr_seu_i),
        .sentinel_fault_o       (sentinel_fault_w),
        .bus_clamp_o            (sentinel_bus_clamp_w),
        .err_dr_o               (sentinel_err_dr_w),
        .fault_cause_mask_o     (sentinel_cause_mask_w),
        .fault_bank_mask_o      (sentinel_bank_mask_w),
        .fault_cnt_o            (sentinel_fault_cnt_w)
    );

    mosaic_cluster_xver_ras #(
        .NUM_CORES (XVER_N),
        .MAX_SKEW  (4),
        .XLEN      (XLEN)
    ) i_xver_ras (
        .clk_i               (clk_i),
        .safety_rst_n_i      (safety_rst_ni_c),
        .xver_mode_i         (eff_ras_mode_c),
        .skew_sel_i          (eff_skew_sel_c),
        .sentinel_fault_i    (sentinel_fault_w),
        .audit_check_i       (xver_audit_check_i || csr_audit_check_q),
        .audit_reset_i       (xver_audit_reset_i || csr_audit_reset_q),
        .audit_group_b_i     (xv_grp_b_c),
        .scrub_ack_i         (xver_scrub_ack_i || csr_scrub_ack_q),
        .core_valid_i        (xv_valid_c),
        .core_we_i           (xv_we_c),
        .core_pc_i           (xv_pc_c),
        .core_rd_i           (xv_rd_c),
        .core_val_i          (xv_val_c),
        .core_addr_i         (xv_addr_c),
        .core_data_i         (xv_data_c),
        .core_strb_i         (xv_strb_c),
        .vote_valid_o        (xver_vote_valid_w),
        .vote_we_o           (xver_vote_we_w),
        .vote_pc_o           (xver_vote_pc_w),
        .vote_addr_o         (xver_vote_addr_w),
        .vote_data_o         (xver_vote_data_w),
        .vote_strb_o         (xver_vote_strb_w),
        .tmr_fault_slice_o   (xver_tmr_fault_slice_w),
        .tmr_single_masked_o (xver_tmr_single_masked_w),
        .tmr_scrub_req_o     (xver_tmr_scrub_req_w),
        .tmr_uncorr_fault_o  (xver_tmr_uncorr_fault_w),
        .dcls_mismatch_o     (xver_dcls_mismatch_w),
        .audit_mismatch_o    (xver_audit_mismatch_w),
        .bus_clamp_o         (xver_bus_clamp_w),
        .core_misr_flat_o    (xv_misr_full_w),
        .core_fenced_o       (xv_fenced_full_w),
        .core_bus_en_o       (xv_bus_en_full_w),
        .active_core_mask_o  (xv_active_full_w),
        .ras_log_rd_idx_i    (csr_ras_log_rd_idx_q),
        .ras_log_valid_o     (xver_ras_log_valid_w),
        .ras_log_cause_o     (xver_ras_log_cause_w),
        .ras_log_core_id_o   (xver_ras_log_cid_w),
        .ras_log_pc_o        (xver_ras_log_pc_w),
        .tmr_masked_cnt_o    (xver_tmr_masked_cnt_w),
        .ras_log_total_cnt_o (xver_ras_log_total_w)
    );

    assign xver_misr_flat_w   = xv_misr_full_w[NUM_CORES*64-1:0];
    assign xver_core_fenced_w = xv_fenced_full_w[NUM_CORES-1:0];
    assign xver_core_bus_en_w = xv_bus_en_full_w[NUM_CORES-1:0];
    assign xver_active_mask_w = xv_active_full_w[NUM_CORES-1:0];

    if (NUM_CORES == 1) begin : g_xv_pad_unused
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_xv_pad;
      assign unused_xv_pad = (|xv_misr_full_w[XVER_N*64-1:64]) ^
                             xv_fenced_full_w[1] ^ xv_bus_en_full_w[1] ^ xv_active_full_w[1];
      /* verilator lint_on UNUSEDSIGNAL */
    end
  end else begin : g_xver_ras_off
    assign sentinel_fault_w         = 1'b0;
    assign sentinel_bus_clamp_w     = 1'b0;
    assign sentinel_err_dr_w        = 2'b01;
    assign sentinel_cause_mask_w    = 8'd0;
    assign sentinel_bank_mask_w     = {NUM_BANKS{1'b0}};
    assign sentinel_fault_cnt_w     = 32'd0;
    assign xver_bus_clamp_w         = 1'b0;
    assign xver_core_fenced_w       = {NUM_CORES{1'b0}};
    assign xver_core_bus_en_w       = {NUM_CORES{1'b1}};
    assign xver_active_mask_w       = {NUM_CORES{1'b1}};
    assign xver_vote_valid_w        = 1'b0;
    assign xver_vote_we_w           = 1'b0;
    assign xver_vote_pc_w           = {XLEN{1'b0}};
    assign xver_vote_addr_w         = {XLEN{1'b0}};
    assign xver_vote_data_w         = {XLEN{1'b0}};
    assign xver_vote_strb_w         = 8'd0;
    assign xver_tmr_fault_slice_w   = 3'd0;
    assign xver_tmr_single_masked_w = 1'b0;
    assign xver_tmr_scrub_req_w     = 1'b0;
    assign xver_tmr_uncorr_fault_w  = 1'b0;
    assign xver_dcls_mismatch_w     = 1'b0;
    assign xver_audit_mismatch_w    = 1'b0;
    assign xver_misr_flat_w         = {(NUM_CORES*64){1'b0}};
    assign xver_ras_log_valid_w     = 1'b0;
    assign xver_ras_log_cause_w     = 3'd0;
    assign xver_ras_log_cid_w       = 4'd0;
    assign xver_ras_log_pc_w        = {XLEN{1'b0}};
    assign xver_tmr_masked_cnt_w    = 32'd0;
    assign xver_ras_log_total_w     = 32'd0;

    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_xver_off;
    assign unused_xver_off = (|l2_bank_swmr_ok_w) ^ (|l2_bank_dom_ok_w) ^
                             (|l2_bank_ras_uncorr_w) ^ (|l2_bank_mshr_act_w) ^
                             xver_audit_check_i ^ xver_audit_reset_i ^
                             (|xver_audit_group_b_i) ^ xver_scrub_ack_i ^
                             (|xver_inj_core_mask_i) ^ (|xver_inj_data_xor_i) ^
                             eff_sentinel_en_c ^ (|eff_wdg_limit_c) ^
                             sentinel_inj_en_i ^ (|sentinel_inj_sel_i) ^
                             sentinel_inj_dr_seu_i ^ (|eff_skew_sel_c) ^
                             (|core_ret_valid_w) ^ (|core_ret_we_w) ^
                             (|core_ret_pc_w[0]) ^ (|core_ret_rd_w[0]) ^
                             (|core_ret_val_w[0]) ^ (|core_ret_addr_w[0]) ^
                             (|core_ret_data_w[0]) ^ (|core_ret_strb_w[0]);
    /* verilator lint_on UNUSEDSIGNAL */
  end

  assign cluster_bus_clamp_c      = sentinel_bus_clamp_w || xver_bus_clamp_w || pod_any_bus_clamp_c;
  assign cluster_bus_clamp_o      = cluster_bus_clamp_c;
  assign sentinel_fault_o         = sentinel_fault_w;
  assign sentinel_err_dr_o        = sentinel_err_dr_w;
  assign sentinel_cause_mask_o    = sentinel_cause_mask_w;
  assign sentinel_fault_cnt_o     = sentinel_fault_cnt_w;
  assign xver_vote_valid_o        = xver_vote_valid_w;
  assign xver_vote_we_o           = xver_vote_we_w;
  assign xver_vote_pc_o           = xver_vote_pc_w;
  assign xver_vote_data_o         = xver_vote_data_w;
  assign xver_tmr_fault_slice_o   = xver_tmr_fault_slice_w;
  assign xver_tmr_single_masked_o = xver_tmr_single_masked_w;
  assign xver_tmr_scrub_req_o     = xver_tmr_scrub_req_w;
  assign xver_tmr_uncorr_fault_o  = xver_tmr_uncorr_fault_w;
  assign xver_dcls_mismatch_o     = xver_dcls_mismatch_w;
  assign xver_audit_mismatch_o    = xver_audit_mismatch_w;
  assign xver_core_fenced_o       = xver_core_fenced_w;
  assign xver_active_core_mask_o  = xver_active_mask_w;
  assign xver_tmr_masked_cnt_o    = xver_tmr_masked_cnt_w;
  assign xver_ras_log_total_o     = xver_ras_log_total_w;

  // =========================================================================
  // 10. JTAG-DTM + Multi-Hart Debug Module (`mosaic_jtag_dtm` + `mosaic_debug_dm`)
  // =========================================================================
  logic        dmi_req_valid_w, dmi_req_ready_w;
  logic [6:0]  dmi_req_addr_w;
  logic [31:0] dmi_req_data_w;
  logic [1:0]  dmi_req_op_w;
  logic        dmi_rsp_valid_w, dmi_rsp_ready_w;
  logic [31:0] dmi_rsp_data_w;
  logic [1:0]  dmi_rsp_op_w;
  logic        dmi_hardreset_w;

  logic        dm_abs_req_valid_w;
  logic [CORE_W-1:0] dm_abs_hart_w;
  logic        dm_abs_write_w;
  logic [2:0]  dm_abs_size_w;
  logic [15:0] dm_abs_addr_w;
  logic [63:0] dm_abs_wdata_w;
  logic        dm_abs_rsp_valid_q;
  logic [63:0] dm_abs_rsp_rdata_q;
  logic        dm_abs_rsp_err_q;

  logic        sba_req_valid_w, sba_req_ready_c;
  logic        sba_req_we_w;
  logic [63:0] sba_req_addr_w;
  logic [2:0]  sba_req_size_w;
  logic [7:0]  sba_req_wstrb_w;
  logic [63:0] sba_req_wdata_w;
  logic        sba_rsp_valid_c, sba_rsp_ready_w;
  logic [63:0] sba_rsp_rdata_c;
  logic        sba_rsp_err_c;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        dtm_busy_tck_w, dtm_sys_busy_w;
  logic [1:0]  dtm_dmistat_w;
  logic [NUM_CORES-1:0] dm_progbuf_req_w;
  logic [511:0] dm_progbuf_flat_w;
  logic unused_dm_misc;
  assign unused_dm_misc = dtm_busy_tck_w ^ dtm_sys_busy_w ^ (|dtm_dmistat_w) ^
                          (|dm_progbuf_flat_w) ^ (|sba_req_size_w) ^
                          (|dm_abs_size_w) ^ (|dm_abs_wdata_w) ^ dm_abs_write_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_jtag_dtm #(
      .IDCODE_VAL (JTAG_IDCODE),
      .ABITS      (7),
      .DATA_W     (32)
  ) i_jtag_dtm (
      .tck_i             (jtag_tck_i),
      .trst_n_i          (jtag_trst_n_i),
      .tms_i             (jtag_tms_i),
      .tdi_i             (jtag_tdi_i),
      .tdo_o             (jtag_tdo_o),
      .tdo_oe_o          (jtag_tdo_oe_o),
      .sys_clk_i         (clk_i),
      .sys_rst_n_i       (rst_ni),
      .dmi_req_valid_o   (dmi_req_valid_w),
      .dmi_req_ready_i   (dmi_req_ready_w),
      .dmi_req_addr_o    (dmi_req_addr_w),
      .dmi_req_data_o    (dmi_req_data_w),
      .dmi_req_op_o      (dmi_req_op_w),
      .dmi_rsp_valid_i   (dmi_rsp_valid_w),
      .dmi_rsp_ready_o   (dmi_rsp_ready_w),
      .dmi_rsp_data_i    (dmi_rsp_data_w),
      .dmi_rsp_op_i      (dmi_rsp_op_w),
      .dmi_hardreset_o   (dmi_hardreset_w),
      .dtm_busy_tck_o    (dtm_busy_tck_w),
      .dtm_dmistat_tck_o (dtm_dmistat_w),
      .dtm_sys_busy_o    (dtm_sys_busy_w)
  );

  mosaic_debug_dm #(
      .NUM_HARTS (NUM_CORES),
      .ABITS     (7)
  ) i_debug_dm (
      .clk_i               (clk_i),
      .rst_ni              (rst_ni),
      .dmi_hardreset_i     (dmi_hardreset_w),
      .dmi_req_valid_i     (dmi_req_valid_w),
      .dmi_req_ready_o     (dmi_req_ready_w),
      .dmi_req_addr_i      (dmi_req_addr_w),
      .dmi_req_data_i      (dmi_req_data_w),
      .dmi_req_op_i        (dmi_req_op_w),
      .dmi_rsp_valid_o     (dmi_rsp_valid_w),
      .dmi_rsp_ready_i     (dmi_rsp_ready_w),
      .dmi_rsp_data_o      (dmi_rsp_data_w),
      .dmi_rsp_op_o        (dmi_rsp_op_w),
      .hart_halted_i       (dbg_halted_q),
      .hart_running_i      (~dbg_halted_q & ~{NUM_CORES{sys_rst_sync_c}}),
      .hart_unavail_i      ({NUM_CORES{sys_rst_sync_c}}),
      .hart_havereset_i    (dbg_havereset_q),
      .hart_resumeack_i    (dbg_resumeack_q),
      .hart_haltreq_o      (dbg_hart_haltreq_w),
      .hart_resumereq_o    (dbg_hart_resumereq_w),
      .hart_reset_o        (dbg_hart_reset_w),
      .hart_resethaltreq_o (dbg_hart_resethaltreq_w),
      .ndmreset_o          (dbg_ndmreset_w),
      .abs_reg_req_valid_o (dm_abs_req_valid_w),
      .abs_reg_req_ready_i (1'b1),
      .abs_reg_hart_o      (dm_abs_hart_w),
      .abs_reg_write_o     (dm_abs_write_w),
      .abs_reg_size_o      (dm_abs_size_w),
      .abs_reg_addr_o      (dm_abs_addr_w),
      .abs_reg_wdata_o     (dm_abs_wdata_w),
      .abs_reg_rsp_valid_i (dm_abs_rsp_valid_q),
      .abs_reg_rsp_rdata_i (dm_abs_rsp_rdata_q),
      .abs_reg_rsp_err_i   (dm_abs_rsp_err_q),
      .progbuf_exec_req_o  (dm_progbuf_req_w),
      .progbuf_exec_done_i (dm_progbuf_req_w),
      .progbuf_exec_err_i  ({NUM_CORES{1'b0}}),
      .progbuf_flat_o      (dm_progbuf_flat_w),
      .sba_req_valid_o     (sba_req_valid_w),
      .sba_req_ready_i     (sba_req_ready_c),
      .sba_req_we_o        (sba_req_we_w),
      .sba_req_addr_o      (sba_req_addr_w),
      .sba_req_size_o      (sba_req_size_w),
      .sba_req_wstrb_o     (sba_req_wstrb_w),
      .sba_req_wdata_o     (sba_req_wdata_w),
      .sba_rsp_valid_i     (sba_rsp_valid_c),
      .sba_rsp_ready_o     (sba_rsp_ready_w),
      .sba_rsp_rdata_i     (sba_rsp_rdata_c),
      .sba_rsp_err_i       (sba_rsp_err_c)
  );

  assign dbg_hart_haltreq_o = dbg_hart_haltreq_w;
  assign dbg_hart_halted_o  = dbg_halted_q;
  assign dbg_ndmreset_o     = dbg_ndmreset_w;

  // Per-hart Debug Run-Control & Abstract CSR Inspection Responder
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_dbg_runctrl
    if (!rst_ni) begin
      dbg_halted_q       <= {NUM_CORES{1'b0}};
      dbg_havereset_q    <= {NUM_CORES{1'b1}};
      dbg_resumeack_q    <= {NUM_CORES{1'b0}};
      dm_abs_rsp_valid_q <= 1'b0;
      dm_abs_rsp_rdata_q <= 64'd0;
      dm_abs_rsp_err_q   <= 1'b0;
    end else begin
      for (int unsigned h = 0; h < NUM_CORES; h = h + 1) begin
        if (dbg_ndmreset_w || dbg_hart_reset_w[h]) begin
          dbg_havereset_q[h] <= 1'b1;
          dbg_halted_q[h]    <= dbg_hart_resethaltreq_w[h];
          dbg_resumeack_q[h] <= 1'b0;
        end else begin
          dbg_havereset_q[h] <= 1'b0;
          if (dbg_hart_haltreq_w[h]) begin
            dbg_halted_q[h]    <= 1'b1;
            dbg_resumeack_q[h] <= 1'b0;
          end else if (dbg_hart_resumereq_w[h] && dbg_halted_q[h]) begin
            dbg_halted_q[h]    <= 1'b0;
            dbg_resumeack_q[h] <= 1'b1;
          end else if (!dbg_hart_resumereq_w[h]) begin
            dbg_resumeack_q[h] <= 1'b0;
          end
        end
      end

      dm_abs_rsp_valid_q <= dm_abs_req_valid_w;
      dm_abs_rsp_err_q   <= 1'b0;
      if (dm_abs_req_valid_w) begin
        case (dm_abs_addr_w)
          16'h07B1: dm_abs_rsp_rdata_q <= core_arch_pc_w[dm_abs_hart_w];              // dpc
          16'h0F14: dm_abs_rsp_rdata_q <= {{(64-CORE_W){1'b0}}, dm_abs_hart_w};       // mhartid
          16'h0B02: dm_abs_rsp_rdata_q <= {32'd0, core_commit_ctr_w[dm_abs_hart_w]};  // minstret
          default:  dm_abs_rsp_rdata_q <= 64'd0;
        endcase
      end
    end
  end

  // =========================================================================
  // 11. Shared SoC MMIO Interconnect & Peripherals
  //     (ACLINT, PLIC, UART16550A, VirtIO-MMIO, APLIC, Cluster CSRs, IMSIC)
  // =========================================================================
  // MMIO Master Arbiter: NUM_CORES cores + 1 Debug SBA MMIO path
  typedef enum logic [1:0] {
    MM_IDLE = 2'd0,
    MM_REQ  = 2'd1,
    MM_RSP  = 2'd2,
    MM_RET  = 2'd3
  } mmio_state_e;

  typedef enum logic [3:0] {
    SLV_NONE   = 4'd0,
    SLV_ACLINT = 4'd1,
    SLV_PLIC   = 4'd2,
    SLV_UART   = 4'd3,
    SLV_VIRTIO = 4'd4,
    SLV_APLIC  = 4'd5,
    SLV_CSR    = 4'd6,
    SLV_IMSIC  = 4'd7
  } mmio_slv_e;

  mmio_state_e          mm_state_q;
  logic                 mm_src_is_sba_q;
  logic [CORE_W-1:0]    mm_src_core_q;
  logic                 mm_we_q;
  logic [25:0]          mm_addr_q;
  logic [7:0]           mm_wstrb_q;
  logic [63:0]          mm_wdata_q;
  mmio_slv_e            mm_slv_q;
  logic [63:0]          mm_rdata_q;
  logic                 mm_err_q;
  logic [NUM_CORES-1:0] mm_rr_ptr_q;

  logic                 sba_is_mmio_c;
  assign sba_is_mmio_c = sba_req_valid_w && !pa_is_ram(sba_req_addr_w);

  logic [NUM_CORES-1:0] mm_pick_oh_c;
  logic [CORE_W-1:0]    mm_pick_cid_c;
  logic                 mm_take_sba_c;
  logic                 mm_take_core_c;

  assign mm_pick_oh_c   = rr_pick_core_oh(mmio_core_req_valid_c, mm_rr_ptr_q);
  assign mm_pick_cid_c  = core_oh_to_idx(mm_pick_oh_c);
  assign mm_take_sba_c  = (mm_state_q == MM_IDLE) && sba_is_mmio_c;
  assign mm_take_core_c = (mm_state_q == MM_IDLE) && !sba_is_mmio_c && (|mmio_core_req_valid_c);

  always_comb begin : comb_mmio_master_rdy
    mmio_core_req_ready_w = {NUM_CORES{1'b0}};
    if (mm_take_core_c) begin
      mmio_core_req_ready_w = mm_pick_oh_c;
    end
  end

  function automatic mmio_slv_e decode_mmio_slv(input logic [51:0] addr_page);
    begin
      if (addr_page[51:20] != 32'd0) begin
        decode_mmio_slv = SLV_NONE;
      end else if (addr_page[19:4] == 16'h0200) begin
        decode_mmio_slv = SLV_ACLINT;
      end else if (addr_page[19:14] == 6'b000011) begin
        decode_mmio_slv = SLV_PLIC;
      end else if (addr_page[19:0] == 20'h10000) begin
        decode_mmio_slv = SLV_UART;
      end else if (addr_page[19:0] == 20'h10001) begin
        decode_mmio_slv = SLV_VIRTIO;
      end else if (addr_page[19:4] == 16'h1001) begin
        decode_mmio_slv = SLV_APLIC;
      end else if (addr_page[19:0] == 20'h10020) begin
        decode_mmio_slv = SLV_CSR;
      end else if (addr_page[19:13] == 7'b0010010) begin
        decode_mmio_slv = SLV_IMSIC;
      end else begin
        decode_mmio_slv = SLV_NONE;
      end
    end
  endfunction

  // Peripheral slave wires
  logic        aclint_req_rdy_w, aclint_rsp_v_w, aclint_rsp_err_w;
  logic [63:0] aclint_rsp_rdata_w;

  logic        plic_req_rdy_w, plic_rsp_v_w, plic_rsp_err_w;
  logic [31:0] plic_rsp_rdata_w;

  logic        uart_req_rdy_w, uart_rsp_v_w, uart_rsp_err_w, uart_irq_w;
  logic [31:0] uart_rsp_rdata_w;

  logic        virtio_req_rdy_w, virtio_rsp_v_w, virtio_rsp_err_w, virtio_irq_w;
  logic [31:0] virtio_rsp_rdata_w;

  logic        aplic_req_rdy_w, aplic_rsp_v_w, aplic_rsp_err_w;
  logic [31:0] aplic_rsp_rdata_w;
  logic        aplic_msi_v_w, aplic_msi_rdy_c;
  logic [31:0] aplic_msi_addr_w, aplic_msi_data_w;

  logic        imsic_mmio_req_v_c, imsic_mmio_req_rdy_w;
  logic        imsic_mmio_we_c;
  logic [31:0] imsic_mmio_addr_c, imsic_mmio_wdata_c;
  logic        imsic_rsp_v_w, imsic_rsp_err_w;
  logic [31:0] imsic_rsp_rdata_w;
  logic        imsic_arb_mmio_rdy_c;
  logic        imsic_rsp_for_mmio_q;

  logic        csr_rsp_v_q, csr_rsp_err_q;
  logic [63:0] csr_rsp_rdata_q;

  // 32-bit lane extraction for 32-bit MMIO peripherals
  logic [31:0] mm_wdata32_c;
  assign mm_wdata32_c = mm_addr_q[2] ? mm_wdata_q[63:32] : mm_wdata_q[31:0];

  // Combine internal + external wired IRQ sources for PLIC and APLIC
  logic [NUM_IRQ_SOURCES-1:0] soc_irq_src_c;
  logic                       ras_any_fault_irq_c;
  assign ras_any_fault_irq_c = sentinel_fault_w || xver_tmr_uncorr_fault_w ||
                               xver_dcls_mismatch_w || xver_audit_mismatch_w;
  always_comb begin : comb_soc_irqs
    soc_irq_src_c    = ext_irq_src_i;
    soc_irq_src_c[0] = uart_irq_w;          // Source 1: UART16550A
    soc_irq_src_c[1] = virtio_irq_w;        // Source 2: VirtIO-MMIO
    soc_irq_src_c[2] = ras_any_fault_irq_c; // Source 3: Cluster RAS/Sentinel
  end

  // --- 11a. ACLINT (`mosaic_aclint`, 0x0200_0000) ---
  mosaic_aclint #(
      .NUM_HARTS (NUM_CORES),
      .ASYNC_RTC (ASYNC_RTC)
  ) i_aclint (
      .clk_i            (clk_i),
      .rst_ni           (sys_rst_ni_c),
      .rtc_tick_i       (rtc_tick_i),
      .rtc_clk_i        (rtc_clk_i),
      .rtc_rst_n_i      (rtc_rst_n_i),
      .mmio_req_valid_i ((mm_state_q == MM_REQ) && (mm_slv_q == SLV_ACLINT)),
      .mmio_req_ready_o (aclint_req_rdy_w),
      .mmio_req_we_i    (mm_we_q),
      .mmio_req_addr_i  (mm_addr_q[15:0]),
      .mmio_req_wstrb_i (mm_wstrb_q),
      .mmio_req_wdata_i (mm_wdata_q),
      .mmio_rsp_valid_o (aclint_rsp_v_w),
      .mmio_rsp_ready_i ((mm_state_q == MM_RSP) && (mm_slv_q == SLV_ACLINT)),
      .mmio_rsp_rdata_o (aclint_rsp_rdata_w),
      .mmio_rsp_err_o   (aclint_rsp_err_w),
      .ssip_clr_i       ({NUM_CORES{1'b0}}),
      .irq_msip_o       (aclint_msip_w),
      .irq_mtip_o       (aclint_mtip_w),
      .irq_ssip_set_o   (aclint_ssip_set_w),
      .irq_ssip_o       (aclint_ssip_w),
      .mtime_o          (aclint_mtime_w)
  );

  // --- 11b. PLIC (`mosaic_plic`, 0x0C00_0000) ---
  /* verilator lint_off UNUSEDSIGNAL */
  logic [2*NUM_CORES-1:0] plic_ctx_irq_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_plic #(
      .NUM_HARTS    (NUM_CORES),
      .NUM_SOURCES  (NUM_IRQ_SOURCES),
      .NUM_CONTEXTS (2 * NUM_CORES),
      .PRIO_BITS    (3)
  ) i_plic (
      .clk_i            (clk_i),
      .rst_ni           (sys_rst_ni_c),
      .irq_src_i        (soc_irq_src_c),
      .irq_edge_i       (ext_irq_edge_i),
      .mmio_req_valid_i ((mm_state_q == MM_REQ) && (mm_slv_q == SLV_PLIC)),
      .mmio_req_ready_o (plic_req_rdy_w),
      .mmio_req_we_i    (mm_we_q),
      .mmio_req_addr_i  (mm_addr_q[25:0]),
      .mmio_req_wdata_i (mm_wdata32_c),
      .mmio_rsp_valid_o (plic_rsp_v_w),
      .mmio_rsp_ready_i ((mm_state_q == MM_RSP) && (mm_slv_q == SLV_PLIC)),
      .mmio_rsp_rdata_o (plic_rsp_rdata_w),
      .mmio_rsp_err_o   (plic_rsp_err_w),
      .irq_ctx_o        (plic_ctx_irq_w),
      .irq_meip_o       (plic_meip_w),
      .irq_seip_o       (plic_seip_w)
  );

  // --- 11c. UART 16550A (`mosaic_uart16550`, 0x1000_0000) ---
  /* verilator lint_off UNUSEDSIGNAL */
  logic [4:0] uart_tx_lvl_w, uart_rx_lvl_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_uart16550 #(
      .FIFO_DEPTH (16),
      .REG_SHIFT  (2)
  ) i_uart16550 (
      .clk_i            (clk_i),
      .rst_ni           (sys_rst_ni_c),
      .mmio_req_valid_i ((mm_state_q == MM_REQ) && (mm_slv_q == SLV_UART)),
      .mmio_req_ready_o (uart_req_rdy_w),
      .mmio_req_we_i    (mm_we_q),
      .mmio_req_addr_i  (mm_addr_q[7:0]),
      .mmio_req_wdata_i (mm_wdata32_c),
      .mmio_rsp_valid_o (uart_rsp_v_w),
      .mmio_rsp_ready_i ((mm_state_q == MM_RSP) && (mm_slv_q == SLV_UART)),
      .mmio_rsp_rdata_o (uart_rsp_rdata_w),
      .mmio_rsp_err_o   (uart_rsp_err_w),
      .tx_valid_o       (uart_tx_valid_o),
      .tx_ready_i       (uart_tx_ready_i),
      .tx_data_o        (uart_tx_data_o),
      .rx_valid_i       (uart_rx_valid_i),
      .rx_ready_o       (uart_rx_ready_o),
      .rx_data_i        (uart_rx_data_i),
      .irq_o            (uart_irq_w),
      .tx_fifo_level_o  (uart_tx_lvl_w),
      .rx_fifo_level_o  (uart_rx_lvl_w)
  );

  // --- 11d. VirtIO-MMIO v2 (`mosaic_virtio_mmio`, 0x1000_1000) ---
  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0]  virtio_dev_status_w;
  logic [63:0] virtio_drv_feat_w;
  logic        virtio_dma_err_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_virtio_mmio #(
      .DEVICE_ID  (VIRTIO_DEVICE_ID),
      .VENDOR_ID  (32'h4D53_5256),
      .NUM_QUEUES (2),
      .QUEUE_MAX  (64)
  ) i_virtio_mmio (
      .clk_i              (clk_i),
      .rst_ni             (sys_rst_ni_c),
      .dev_features_ext_i (64'd0),
      .cfg_irq_pulse_i    (1'b0),
      .cfg_wr_en_i        (1'b0),
      .cfg_wr_idx_i       (4'd0),
      .cfg_wr_data_i      (32'd0),
      .mmio_req_valid_i   ((mm_state_q == MM_REQ) && (mm_slv_q == SLV_VIRTIO)),
      .mmio_req_ready_o   (virtio_req_rdy_w),
      .mmio_req_we_i      (mm_we_q),
      .mmio_req_addr_i    (mm_addr_q[11:0]),
      .mmio_req_wdata_i   (mm_wdata32_c),
      .mmio_rsp_valid_o   (virtio_rsp_v_w),
      .mmio_rsp_ready_i   ((mm_state_q == MM_RSP) && (mm_slv_q == SLV_VIRTIO)),
      .mmio_rsp_rdata_o   (virtio_rsp_rdata_w),
      .mmio_rsp_err_o     (virtio_rsp_err_w),
      .dma_req_valid_o    (virtio_dma_req_valid_o),
      .dma_req_ready_i    (virtio_dma_req_ready_i),
      .dma_req_we_o       (virtio_dma_req_we_o),
      .dma_req_addr_o     (virtio_dma_req_addr_o),
      .dma_req_wstrb_o    (virtio_dma_req_wstrb_o),
      .dma_req_wdata_o    (virtio_dma_req_wdata_o),
      .dma_rsp_valid_i    (virtio_dma_rsp_valid_i),
      .dma_rsp_ready_o    (virtio_dma_rsp_ready_o),
      .dma_rsp_rdata_i    (virtio_dma_rsp_rdata_i),
      .dma_rsp_err_i      (virtio_dma_rsp_err_i),
      .desc_valid_o       (virtio_desc_valid_o),
      .desc_ready_i       (virtio_desc_ready_i),
      .desc_queue_o       (virtio_desc_queue_o),
      .desc_id_o          (virtio_desc_id_o),
      .desc_addr_o        (virtio_desc_addr_o),
      .desc_len_o         (virtio_desc_len_o),
      .desc_flags_o       (virtio_desc_flags_o),
      .desc_next_o        (virtio_desc_next_o),
      .used_valid_i       (virtio_used_valid_i),
      .used_ready_o       (virtio_used_ready_o),
      .used_queue_i       (virtio_used_queue_i),
      .used_id_i          (virtio_used_id_i),
      .used_len_i         (virtio_used_len_i),
      .irq_o              (virtio_irq_w),
      .device_status_o    (virtio_dev_status_w),
      .driver_features_o  (virtio_drv_feat_w),
      .dma_err_o          (virtio_dma_err_w)
  );

  // --- 11e. AIA APLIC (`mosaic_aplic`, 0x1001_0000) ---
  mosaic_aplic #(
      .NUM_SOURCES        (NUM_IRQ_SOURCES),
      .NUM_HARTS          (NUM_CORES),
      .GEILEN             (GEILEN),
      .DEFAULT_M_MSI_BASE (ADDR_IMSIC_M_BASE),
      .DEFAULT_S_MSI_BASE (ADDR_IMSIC_S_BASE)
  ) i_aplic (
      .clk_i            (clk_i),
      .rst_ni           (sys_rst_ni_c),
      .irq_src_i        (soc_irq_src_c),
      .mmio_req_valid_i ((mm_state_q == MM_REQ) && (mm_slv_q == SLV_APLIC)),
      .mmio_req_ready_o (aplic_req_rdy_w),
      .mmio_req_we_i    (mm_we_q),
      .mmio_req_addr_i  (mm_addr_q[15:0]),
      .mmio_req_wdata_i (mm_wdata32_c),
      .mmio_rsp_valid_o (aplic_rsp_v_w),
      .mmio_rsp_ready_i ((mm_state_q == MM_RSP) && (mm_slv_q == SLV_APLIC)),
      .mmio_rsp_rdata_o (aplic_rsp_rdata_w),
      .mmio_rsp_err_o   (aplic_rsp_err_w),
      .msi_req_valid_o  (aplic_msi_v_w),
      .msi_req_ready_i  (aplic_msi_rdy_c),
      .msi_req_addr_o   (aplic_msi_addr_w),
      .msi_req_data_o   (aplic_msi_data_w),
      .direct_irq_o     (aplic_direct_irq_w)
  );

  // --- 11f. AIA IMSIC (`mosaic_imsic`, 0x2400_0000 .. 0x25FF_FFFF) ---
  // Arbitrates APLIC hardware MSI writes & software MMIO writes cleanly.
  logic mm_want_imsic_c;
  assign mm_want_imsic_c = (mm_state_q == MM_REQ) && (mm_slv_q == SLV_IMSIC);

  always_comb begin : comb_imsic_arb
    aplic_msi_rdy_c      = 1'b0;
    imsic_arb_mmio_rdy_c = 1'b0;
    imsic_mmio_req_v_c   = 1'b0;
    imsic_mmio_we_c      = 1'b1;
    imsic_mmio_addr_c    = 32'd0;
    imsic_mmio_wdata_c   = 32'd0;

    if (aplic_msi_v_w) begin
      imsic_mmio_req_v_c = 1'b1;
      imsic_mmio_we_c    = 1'b1;
      imsic_mmio_addr_c  = {7'd0, aplic_msi_addr_w[24:0]};
      imsic_mmio_wdata_c = aplic_msi_data_w;
      aplic_msi_rdy_c    = imsic_mmio_req_rdy_w;
    end else if (mm_want_imsic_c) begin
      imsic_mmio_req_v_c   = 1'b1;
      imsic_mmio_we_c      = mm_we_q;
      imsic_mmio_addr_c    = {7'd0, mm_addr_q[24:0]};
      imsic_mmio_wdata_c   = mm_wdata32_c;
      imsic_arb_mmio_rdy_c = imsic_mmio_req_rdy_w;
    end
  end

  always_ff @(posedge clk_i or negedge sys_rst_ni_c) begin : ff_imsic_rsp_owner
    if (!sys_rst_ni_c) begin
      imsic_rsp_for_mmio_q <= 1'b0;
    end else if (imsic_mmio_req_v_c && imsic_mmio_req_rdy_w) begin
      imsic_rsp_for_mmio_q <= !aplic_msi_v_w && mm_want_imsic_c;
    end else if (imsic_rsp_v_w && (!imsic_rsp_for_mmio_q || ((mm_state_q == MM_RSP) && (mm_slv_q == SLV_IMSIC)))) begin
      imsic_rsp_for_mmio_q <= 1'b0;
    end
  end

  // Indirect CSR & atomic xtopei claim bridge (Cluster CSR MMIO + external pins)
  logic                  csr_imsic_req_v_c;
  logic [1:0]            csr_imsic_req_op_c;
  logic [CORE_W-1:0]     csr_imsic_req_hart_c;
  logic [FILE_IDX_W-1:0] csr_imsic_req_file_c;
  logic [11:0]           csr_imsic_req_isel_c;
  logic [63:0]           csr_imsic_wdata_q;
  logic                  csr_imsic_claim_v_c;
  logic [CORE_W-1:0]     csr_imsic_claim_hart_c;
  logic [FILE_IDX_W-1:0] csr_imsic_claim_file_c;

  logic                  eff_imsic_csr_v_c;
  logic [1:0]            eff_imsic_csr_op_c;
  logic [CORE_W-1:0]     eff_imsic_csr_hart_c;
  logic [FILE_IDX_W-1:0] eff_imsic_csr_file_c;
  logic [11:0]           eff_imsic_csr_isel_c;
  logic [63:0]           eff_imsic_csr_wdata_c;
  logic                  eff_imsic_claim_v_c;
  logic [CORE_W-1:0]     eff_imsic_claim_hart_c;
  logic [FILE_IDX_W-1:0] eff_imsic_claim_file_c;
  logic [63:0]           imsic_csr_rdata_w;
  logic                  imsic_csr_illegal_w;
  logic [31:0]           imsic_claim_val_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [NUM_CORES*32-1:0] imsic_mtopei_flat_w;
  logic [NUM_CORES*32-1:0] imsic_stopei_flat_w;
  logic [NUM_CORES*32-1:0] imsic_vstopei_flat_w;
  logic unused_imsic_misc;
  assign unused_imsic_misc = (|aplic_msi_addr_w[31:25]) ^ (|imsic_vseip_w) ^
                             (|imsic_mtopei_flat_w) ^ (|imsic_stopei_flat_w) ^
                             (|imsic_vstopei_flat_w) ^ (|aclint_ssip_w) ^
                             (|aclint_ssip_set_w) ^ (|sentinel_bank_mask_w) ^
                             (|xver_vote_addr_w) ^ (|xver_vote_strb_w) ^
                             (|xver_misr_flat_w);
  /* verilator lint_on UNUSEDSIGNAL */

  assign eff_imsic_csr_v_c      = imsic_csr_req_valid_i || csr_imsic_req_v_c;
  assign eff_imsic_csr_op_c     = imsic_csr_req_valid_i ? imsic_csr_req_op_i      : csr_imsic_req_op_c;
  assign eff_imsic_csr_hart_c   = imsic_csr_req_valid_i ? imsic_csr_req_hart_i    : csr_imsic_req_hart_c;
  assign eff_imsic_csr_file_c   = imsic_csr_req_valid_i ? imsic_csr_req_file_i    : csr_imsic_req_file_c;
  assign eff_imsic_csr_isel_c   = imsic_csr_req_valid_i ? imsic_csr_req_iselect_i : csr_imsic_req_isel_c;
  assign eff_imsic_csr_wdata_c  = imsic_csr_req_valid_i ? imsic_csr_req_wdata_i   : csr_imsic_wdata_q;
  assign eff_imsic_claim_v_c    = imsic_topei_claim_valid_i || csr_imsic_claim_v_c;
  assign eff_imsic_claim_hart_c = imsic_topei_claim_valid_i ? imsic_topei_claim_hart_i : csr_imsic_claim_hart_c;
  assign eff_imsic_claim_file_c = imsic_topei_claim_valid_i ? imsic_topei_claim_file_i : csr_imsic_claim_file_c;

  mosaic_imsic #(
      .NUM_HARTS (NUM_CORES),
      .GEILEN    (GEILEN),
      .NUM_IDS   (64)
  ) i_imsic (
      .clk_i               (clk_i),
      .rst_ni              (sys_rst_ni_c),
      .mmio_req_valid_i    (imsic_mmio_req_v_c),
      .mmio_req_ready_o    (imsic_mmio_req_rdy_w),
      .mmio_req_we_i       (imsic_mmio_we_c),
      .mmio_req_addr_i     (imsic_mmio_addr_c),
      .mmio_req_wdata_i    (imsic_mmio_wdata_c),
      .mmio_rsp_valid_o    (imsic_rsp_v_w),
      .mmio_rsp_ready_i    (!imsic_rsp_for_mmio_q || ((mm_state_q == MM_RSP) && (mm_slv_q == SLV_IMSIC))),
      .mmio_rsp_rdata_o    (imsic_rsp_rdata_w),
      .mmio_rsp_err_o      (imsic_rsp_err_w),
      .csr_req_valid_i     (eff_imsic_csr_v_c),
      .csr_req_op_i        (eff_imsic_csr_op_c),
      .csr_req_hart_i      (eff_imsic_csr_hart_c),
      .csr_req_file_i      (eff_imsic_csr_file_c),
      .csr_req_iselect_i   (eff_imsic_csr_isel_c),
      .csr_req_wdata_i     (eff_imsic_csr_wdata_c),
      .csr_rsp_rdata_o     (imsic_csr_rdata_w),
      .csr_rsp_illegal_o   (imsic_csr_illegal_w),
      .topei_claim_valid_i (eff_imsic_claim_v_c),
      .topei_claim_hart_i  (eff_imsic_claim_hart_c),
      .topei_claim_file_i  (eff_imsic_claim_file_c),
      .topei_claim_val_o   (imsic_claim_val_w),
      .vgein_flat_i        (imsic_vgein_flat_i),
      .irq_meip_o          (imsic_meip_w),
      .irq_seip_o          (imsic_seip_w),
      .irq_vseip_o         (imsic_vseip_w),
      .hgeip_flat_o        (imsic_hgeip_flat_o),
      .mtopei_flat_o       (imsic_mtopei_flat_w),
      .stopei_flat_o       (imsic_stopei_flat_w),
      .vstopei_flat_o      (imsic_vstopei_flat_w)
  );

  assign imsic_csr_rsp_rdata_o   = imsic_csr_rdata_w;
  assign imsic_csr_rsp_illegal_o = imsic_csr_illegal_w;
  assign imsic_topei_claim_val_o = imsic_claim_val_w;

  // --- 11g. Cluster Debug / RAS / IMSIC-CSR / Telemetry / Mailbox Block (0x1002_0000) ---
  logic [63:0] csr_imsic_rdata_q;
  logic [31:0] csr_imsic_claim_q;
  logic        csr_req_fire_c;
  assign csr_req_fire_c = (mm_state_q == MM_REQ) && (mm_slv_q == SLV_CSR);

  always_comb begin : comb_csr_imsic_bridge
    csr_imsic_req_v_c      = 1'b0;
    csr_imsic_req_op_c     = 2'd0;
    csr_imsic_req_hart_c   = {CORE_W{1'b0}};
    csr_imsic_req_file_c   = {FILE_IDX_W{1'b0}};
    csr_imsic_req_isel_c   = 12'd0;
    csr_imsic_claim_v_c    = 1'b0;
    csr_imsic_claim_hart_c = {CORE_W{1'b0}};
    csr_imsic_claim_file_c = {FILE_IDX_W{1'b0}};

    if (csr_req_fire_c && mm_we_q && (mm_addr_q[11:3] == 9'h007)) begin
      // +0x038 IMSIC_CSR_CMD: [11:0]=iselect, [15:12]=file, [23:16]=hart, [25:24]=op
      csr_imsic_req_v_c    = 1'b1;
      csr_imsic_req_isel_c = mm_wdata_q[11:0];
      csr_imsic_req_file_c = mm_wdata_q[12 +: FILE_IDX_W];
      csr_imsic_req_hart_c = mm_wdata_q[16 +: CORE_W];
      csr_imsic_req_op_c   = mm_wdata_q[25:24];
    end
    if (csr_req_fire_c && mm_we_q && (mm_addr_q[11:3] == 9'h008)) begin
      // +0x040 IMSIC_CLAIM_CMD: [3:0]=file, [11:4]=hart
      csr_imsic_claim_v_c    = 1'b1;
      csr_imsic_claim_file_c = mm_wdata_q[0 +: FILE_IDX_W];
      csr_imsic_claim_hart_c = mm_wdata_q[4 +: CORE_W];
    end
  end

  function automatic logic [63:0] merge_wstrb64(
      input logic [63:0] old_v,
      input logic [63:0] new_v,
      input logic [7:0]  strb
  );
    logic [63:0] res;
    begin
      res = old_v;
      for (int unsigned b = 0; b < 8; b = b + 1) begin
        if (strb[b]) res[b*8 +: 8] = new_v[b*8 +: 8];
      end
      merge_wstrb64 = res;
    end
  endfunction

  always_ff @(posedge clk_i or negedge sys_rst_ni_c) begin : ff_cluster_csr
    if (!sys_rst_ni_c) begin
      csr_ras_mode_q       <= 2'b00;
      csr_ras_mode_sw_en_q <= 1'b0;
      csr_skew_sel_q       <= 2'b00;
      csr_audit_check_q    <= 1'b0;
      csr_audit_reset_q    <= 1'b0;
      csr_scrub_ack_q      <= 1'b0;
      csr_audit_group_b_q  <= {NUM_CORES{1'b0}};
      csr_sentinel_en_q    <= 1'b1;
      csr_wdg_limit_q      <= 12'hFFF;
      csr_ras_log_rd_idx_q <= 2'd0;
      csr_imsic_wdata_q    <= 64'd0;
      csr_imsic_rdata_q    <= 64'd0;
      csr_imsic_claim_q    <= 32'd0;
      csr_rsp_v_q          <= 1'b0;
      csr_rsp_err_q        <= 1'b0;
      csr_rsp_rdata_q      <= 64'd0;
      for (int unsigned i = 0; i < 4; i = i + 1) begin
        csr_mailbox_q[i] <= 64'd0;
      end
    end else begin
      csr_audit_check_q <= 1'b0;
      csr_audit_reset_q <= 1'b0;
      csr_scrub_ack_q   <= 1'b0;

      if (csr_rsp_v_q && (mm_state_q == MM_RSP) && (mm_slv_q == SLV_CSR)) begin
        csr_rsp_v_q <= 1'b0;
      end

      if (csr_req_fire_c) begin
        csr_rsp_v_q   <= 1'b1;
        csr_rsp_err_q <= 1'b0;
        if (mm_we_q) begin
          csr_rsp_rdata_q <= 64'd0;
          case (mm_addr_q[11:3])
            9'h001: begin // +0x008 RAS_CTRL
              if (mm_wstrb_q[0]) begin
                csr_ras_mode_q       <= mm_wdata_q[1:0];
                csr_ras_mode_sw_en_q <= mm_wdata_q[2];
                csr_skew_sel_q       <= mm_wdata_q[4:3];
                csr_audit_check_q    <= mm_wdata_q[5];
                csr_audit_reset_q    <= mm_wdata_q[6];
                csr_scrub_ack_q      <= mm_wdata_q[7];
              end
              if (mm_wstrb_q[1]) csr_audit_group_b_q <= mm_wdata_q[8 +: NUM_CORES];
              if (mm_wstrb_q[2]) csr_sentinel_en_q   <= mm_wdata_q[16];
              if (mm_wstrb_q[3]) csr_wdg_limit_q     <= mm_wdata_q[31:20];
            end
            9'h003: begin // +0x018 RAS_LOG_IDX
              if (mm_wstrb_q[0]) csr_ras_log_rd_idx_q <= mm_wdata_q[1:0];
            end
            9'h006: begin // +0x030 IMSIC_CSR_DATA
              csr_imsic_wdata_q <= merge_wstrb64(csr_imsic_wdata_q, mm_wdata_q, mm_wstrb_q);
            end
            9'h007: begin // +0x038 IMSIC_CSR_CMD (latches response)
              csr_imsic_rdata_q <= imsic_csr_rdata_w;
            end
            9'h008: begin // +0x040 IMSIC_CLAIM_CMD
              csr_imsic_claim_q <= imsic_claim_val_w;
            end
            9'h00C: csr_mailbox_q[0] <= merge_wstrb64(csr_mailbox_q[0], mm_wdata_q, mm_wstrb_q); // +0x060
            9'h00D: csr_mailbox_q[1] <= merge_wstrb64(csr_mailbox_q[1], mm_wdata_q, mm_wstrb_q); // +0x068
            9'h00E: csr_mailbox_q[2] <= merge_wstrb64(csr_mailbox_q[2], mm_wdata_q, mm_wstrb_q); // +0x070
            9'h00F: csr_mailbox_q[3] <= merge_wstrb64(csr_mailbox_q[3], mm_wdata_q, mm_wstrb_q); // +0x078
            default: csr_rsp_err_q   <= 1'b0;
          endcase
        end else begin
          case (mm_addr_q[11:3])
            9'h000: csr_rsp_rdata_q <= {32'h5734_434C, // "W4CL"
                                        4'(NUM_BANKS), 4'(NUM_CORES),
                                        2'(ENABLE_XOR_COMP), POD_EN_EFF, ENABLE_XVER_RAS,
                                        1'd0, SKU, 16'h0100};
            9'h001: csr_rsp_rdata_q <= {32'd0, csr_wdg_limit_q, 3'd0, csr_sentinel_en_q,
                                        {{(8-NUM_CORES){1'b0}}, csr_audit_group_b_q},
                                        3'd0, eff_skew_sel_c, csr_ras_mode_sw_en_q, eff_ras_mode_c};
            9'h002: csr_rsp_rdata_q <= {xver_ras_log_total_w,
                                        {{(8-NUM_CORES){1'b0}}, xver_core_fenced_w},
                                        sentinel_cause_mask_w,
                                        4'd0, xver_tmr_fault_slice_w,
                                        xver_audit_mismatch_w, xver_dcls_mismatch_w,
                                        xver_tmr_uncorr_fault_w, xver_tmr_scrub_req_w,
                                        xver_tmr_single_masked_w, sentinel_err_dr_w,
                                        sentinel_fault_w, cluster_bus_clamp_c};
            9'h003: csr_rsp_rdata_q <= {xver_ras_log_pc_w[31:0], 24'd0,
                                        xver_ras_log_cid_w, xver_ras_log_cause_w,
                                        xver_ras_log_valid_w};
            9'h004: csr_rsp_rdata_q <= {l2_total_misses_o, l2_total_hits_o};
            9'h005: csr_rsp_rdata_q <= {l2_total_comp_16b_o, l2_total_probes_o};
            9'h006: csr_rsp_rdata_q <= csr_imsic_rdata_q;
            9'h008: csr_rsp_rdata_q <= {32'd0, csr_imsic_claim_q};
            9'h009: csr_rsp_rdata_q <= xver_ras_log_pc_w;
            9'h00A: csr_rsp_rdata_q <= {32'd0,
                                        {{(8-NUM_CORES){1'b0}}, dbg_halted_q},
                                        {{(8-NUM_CORES){1'b0}}, dbg_hart_haltreq_w},
                                        {{(8-NUM_CORES){1'b0}}, core_wfi_halt_w},
                                        7'd0, dbg_ndmreset_w};
            9'h00C: csr_rsp_rdata_q <= csr_mailbox_q[0];
            9'h00D: csr_rsp_rdata_q <= csr_mailbox_q[1];
            9'h00E: csr_rsp_rdata_q <= csr_mailbox_q[2];
            9'h00F: csr_rsp_rdata_q <= csr_mailbox_q[3];
            default: csr_rsp_rdata_q <= 64'd0;
          endcase
        end
      end
    end
  end

  assign mailbox0_o = csr_mailbox_q[0];
  assign mailbox1_o = csr_mailbox_q[1];

  // MMIO Interconnect Slave Handshake & Response MUX
  logic        slv_req_rdy_c;
  logic        slv_rsp_v_c;
  logic [63:0] slv_rsp_rdata_c;
  logic        slv_rsp_err_c;

  always_comb begin : comb_mmio_slv_mux
    slv_req_rdy_c   = 1'b1;
    slv_rsp_v_c     = 1'b0;
    slv_rsp_rdata_c = 64'd0;
    slv_rsp_err_c   = 1'b0;

    case (mm_slv_q)
      SLV_ACLINT: begin
        slv_req_rdy_c   = aclint_req_rdy_w;
        slv_rsp_v_c     = aclint_rsp_v_w;
        slv_rsp_rdata_c = aclint_rsp_rdata_w;
        slv_rsp_err_c   = aclint_rsp_err_w;
      end
      SLV_PLIC: begin
        slv_req_rdy_c   = plic_req_rdy_w;
        slv_rsp_v_c     = plic_rsp_v_w;
        slv_rsp_rdata_c = {plic_rsp_rdata_w, plic_rsp_rdata_w};
        slv_rsp_err_c   = plic_rsp_err_w;
      end
      SLV_UART: begin
        slv_req_rdy_c   = uart_req_rdy_w;
        slv_rsp_v_c     = uart_rsp_v_w;
        slv_rsp_rdata_c = {uart_rsp_rdata_w, uart_rsp_rdata_w};
        slv_rsp_err_c   = uart_rsp_err_w;
      end
      SLV_VIRTIO: begin
        slv_req_rdy_c   = virtio_req_rdy_w;
        slv_rsp_v_c     = virtio_rsp_v_w;
        slv_rsp_rdata_c = {virtio_rsp_rdata_w, virtio_rsp_rdata_w};
        slv_rsp_err_c   = virtio_rsp_err_w;
      end
      SLV_APLIC: begin
        slv_req_rdy_c   = aplic_req_rdy_w;
        slv_rsp_v_c     = aplic_rsp_v_w;
        slv_rsp_rdata_c = {aplic_rsp_rdata_w, aplic_rsp_rdata_w};
        slv_rsp_err_c   = aplic_rsp_err_w;
      end
      SLV_CSR: begin
        slv_req_rdy_c   = 1'b1;
        slv_rsp_v_c     = csr_rsp_v_q;
        slv_rsp_rdata_c = csr_rsp_rdata_q;
        slv_rsp_err_c   = csr_rsp_err_q;
      end
      SLV_IMSIC: begin
        slv_req_rdy_c   = imsic_arb_mmio_rdy_c;
        slv_rsp_v_c     = imsic_rsp_v_w && imsic_rsp_for_mmio_q;
        slv_rsp_rdata_c = {imsic_rsp_rdata_w, imsic_rsp_rdata_w};
        slv_rsp_err_c   = imsic_rsp_err_w;
      end
      default: begin
        slv_req_rdy_c   = 1'b1;
        slv_rsp_v_c     = 1'b1;
        slv_rsp_rdata_c = 64'd0;
        slv_rsp_err_c   = 1'b1;
      end
    endcase
  end

  always_ff @(posedge clk_i) begin : ff_mmio_fsm
    if (sys_rst_sync_c) begin
      mm_state_q      <= MM_IDLE;
      mm_src_is_sba_q <= 1'b0;
      mm_src_core_q   <= {CORE_W{1'b0}};
      mm_we_q         <= 1'b0;
      mm_addr_q       <= 26'd0;
      mm_wstrb_q      <= 8'd0;
      mm_wdata_q      <= 64'd0;
      mm_slv_q        <= SLV_NONE;
      mm_rdata_q      <= 64'd0;
      mm_err_q        <= 1'b0;
      mm_rr_ptr_q     <= {{(NUM_CORES-1){1'b0}}, 1'b1};
    end else begin
      case (mm_state_q)
        MM_IDLE: begin
          if (mm_take_sba_c) begin
            mm_src_is_sba_q <= 1'b1;
            mm_we_q         <= sba_req_we_w;
            mm_addr_q       <= sba_req_addr_w[25:0];
            mm_wstrb_q      <= sba_req_wstrb_w;
            mm_wdata_q      <= sba_req_wdata_w;
            mm_slv_q        <= decode_mmio_slv(sba_req_addr_w[63:12]);
            mm_state_q      <= MM_REQ;
          end else if (mm_take_core_c) begin
            mm_rr_ptr_q     <= rr_rot_core_oh(mm_pick_oh_c);
            mm_src_is_sba_q <= 1'b0;
            mm_src_core_q   <= mm_pick_cid_c;
            mm_we_q         <= core_dmem_req_we[mm_pick_cid_c];
            mm_addr_q       <= core_dmem_req_addr[mm_pick_cid_c][25:0];
            mm_wstrb_q      <= core_dmem_req_wstrb[mm_pick_cid_c];
            mm_wdata_q      <= core_dmem_req_wdata[mm_pick_cid_c];
            mm_slv_q        <= decode_mmio_slv(core_dmem_req_addr[mm_pick_cid_c][63:12]);
            mm_state_q      <= MM_REQ;
          end
        end

        MM_REQ: begin
          if (mm_slv_q == SLV_NONE) begin
            mm_rdata_q <= 64'd0;
            mm_err_q   <= 1'b1;
            mm_state_q <= MM_RET;
          end else if (slv_req_rdy_c) begin
            mm_state_q <= MM_RSP;
          end
        end

        MM_RSP: begin
          if (slv_rsp_v_c) begin
            mm_rdata_q <= slv_rsp_rdata_c;
            mm_err_q   <= slv_rsp_err_c;
            mm_state_q <= MM_RET;
          end
        end

        MM_RET: begin
          if ((mm_src_is_sba_q && sba_rsp_ready_w) ||
              (!mm_src_is_sba_q && mmio_core_rsp_ready_c[mm_src_core_q])) begin
            mm_state_q <= MM_IDLE;
          end
        end

        default: mm_state_q <= MM_IDLE;
      endcase
    end
  end

  always_comb begin : comb_mmio_ret
    mmio_core_rsp_valid_w = {NUM_CORES{1'b0}};
    mmio_core_rsp_fault_w = {NUM_CORES{1'b0}};
    for (int unsigned c = 0; c < NUM_CORES; c = c + 1) begin
      mmio_core_rsp_rdata_w[c] = 64'd0;
    end
    if ((mm_state_q == MM_RET) && !mm_src_is_sba_q) begin
      mmio_core_rsp_valid_w[mm_src_core_q] = 1'b1;
      mmio_core_rsp_rdata_w[mm_src_core_q] = mm_rdata_q;
      mmio_core_rsp_fault_w[mm_src_core_q] = mm_err_q;
    end
  end

  // =========================================================================
  // 12. Downstream 64-Bit 8-Beat AXI4 Master Arbiter
  //     Merges NUM_BANKS L2 Bank AXI4 ports (+ Debug SBA RAM path) -> `m_axi_*`
  //     Enforces same-cycle `cluster_bus_clamp_c` on all external writes!
  // =========================================================================
  typedef enum logic [1:0] {
    AXR_IDLE = 2'd0,
    AXR_ADDR = 2'd1,
    AXR_DATA = 2'd2
  } axi_rd_state_e;

  typedef enum logic [1:0] {
    AXW_IDLE = 2'd0,
    AXW_SEND = 2'd1,
    AXW_RESP = 2'd2
  } axi_wr_state_e;

  axi_rd_state_e      axr_state_q;
  logic               axr_is_sba_q;
  logic [BANK_W-1:0]  axr_bank_q;
  logic [BANK_W-1:0]  axr_rr_q;
  logic [XLEN-1:0]    axr_addr_q;
  logic [7:0]         axr_len_q;
  logic [2:0]         axr_size_q;
  logic [1:0]         axr_burst_q;
  logic               sba_axi_r_v_q;
  logic [63:0]        sba_axi_rdata_q;
  logic               sba_axi_rerr_q;

  axi_wr_state_e      axw_state_q;
  logic               axw_is_sba_q;
  logic [BANK_W-1:0]  axw_bank_q;
  logic [BANK_W-1:0]  axw_rr_q;
  logic               axw_aw_done_q;
  logic               axw_w_done_q;
  logic [XLEN-1:0]    axw_addr_q;
  logic [7:0]         axw_len_q;
  logic [2:0]         axw_size_q;
  logic [1:0]         axw_burst_q;
  logic [63:0]        axw_sba_wdata_q;
  logic [7:0]         axw_sba_wstrb_q;
  logic               sba_axi_b_v_q;
  logic               sba_axi_berr_q;

  logic sba_ram_rd_c;
  logic sba_ram_wr_c;
  assign sba_ram_rd_c = sba_req_valid_w && pa_is_ram(sba_req_addr_w) && !sba_req_we_w && !sba_axi_r_v_q;
  assign sba_ram_wr_c = sba_req_valid_w && pa_is_ram(sba_req_addr_w) &&  sba_req_we_w &&
                        !sba_axi_b_v_q && !cluster_bus_clamp_c;

  // Read bank pick (power-of-2 NUM_BANKS rotating scan)
  logic              axr_found_c;
  logic [BANK_W-1:0] axr_pick_c;
  always_comb begin : comb_axr_pick
    axr_found_c = 1'b0;
    axr_pick_c  = {BANK_W{1'b0}};
    for (int unsigned off = 0; off < NUM_BANKS; off = off + 1) begin
      logic [BANK_W-1:0] bk;
      bk = axr_rr_q + BANK_W'(off);
      if (!axr_found_c && l2_axi_arvalid[bk]) begin
        axr_found_c = 1'b1;
        axr_pick_c  = bk;
      end
    end
  end

  // Write bank pick (power-of-2 NUM_BANKS rotating scan)
  logic              axw_found_c;
  logic [BANK_W-1:0] axw_pick_c;
  always_comb begin : comb_axw_pick
    logic [BANK_W-1:0] bk;
    bk          = {BANK_W{1'b0}};
    axw_found_c = 1'b0;
    axw_pick_c  = {BANK_W{1'b0}};
    if (!cluster_bus_clamp_c) begin
      for (int unsigned off = 0; off < NUM_BANKS; off = off + 1) begin
        bk = axw_rr_q + BANK_W'(off);
        if (!axw_found_c && l2_axi_awvalid[bk]) begin
          axw_found_c = 1'b1;
          axw_pick_c  = bk;
        end
      end
    end
  end

  // Connect SBA ready & response mux (MMIO vs RAM AXI4)
  assign sba_req_ready_c = sba_is_mmio_c
                           ? mm_take_sba_c
                           : ((sba_ram_rd_c && (axr_state_q == AXR_IDLE) && !axr_found_c) ||
                              (sba_ram_wr_c && (axw_state_q == AXW_IDLE) && !axw_found_c));
  assign sba_rsp_valid_c = ((mm_state_q == MM_RET) && mm_src_is_sba_q) ||
                           sba_axi_r_v_q || sba_axi_b_v_q;
  assign sba_rsp_rdata_c = ((mm_state_q == MM_RET) && mm_src_is_sba_q)
                           ? mm_rdata_q
                           : (sba_axi_r_v_q ? sba_axi_rdata_q : 64'd0);
  assign sba_rsp_err_c   = ((mm_state_q == MM_RET) && mm_src_is_sba_q)
                           ? mm_err_q
                           : (sba_axi_r_v_q ? sba_axi_rerr_q : sba_axi_berr_q);

  // AXI4 Read Channel FSM
  always_ff @(posedge clk_i) begin : ff_axi_rd
    if (sys_rst_sync_c) begin
      axr_state_q     <= AXR_IDLE;
      axr_is_sba_q    <= 1'b0;
      axr_bank_q      <= {BANK_W{1'b0}};
      axr_rr_q        <= {BANK_W{1'b0}};
      axr_addr_q      <= {XLEN{1'b0}};
      axr_len_q       <= 8'd0;
      axr_size_q      <= 3'd3;
      axr_burst_q     <= 2'b01;
      sba_axi_r_v_q   <= 1'b0;
      sba_axi_rdata_q <= 64'd0;
      sba_axi_rerr_q  <= 1'b0;
    end else begin
      if (sba_axi_r_v_q && sba_rsp_ready_w && !((mm_state_q == MM_RET) && mm_src_is_sba_q)) begin
        sba_axi_r_v_q <= 1'b0;
      end
      case (axr_state_q)
        AXR_IDLE: begin
          if (axr_found_c) begin
            axr_is_sba_q <= 1'b0;
            axr_bank_q   <= axr_pick_c;
            axr_rr_q     <= axr_pick_c + {{(BANK_W-1){1'b0}}, 1'b1};
            axr_addr_q   <= {{(XLEN-PA_W){1'b0}}, l2_axi_araddr[axr_pick_c*PA_W +: PA_W]};
            axr_len_q    <= l2_axi_arlen[axr_pick_c*8 +: 8];
            axr_size_q   <= l2_axi_arsize[axr_pick_c*3 +: 3];
            axr_burst_q  <= l2_axi_arburst[axr_pick_c*2 +: 2];
            axr_state_q  <= AXR_ADDR;
          end else if (sba_ram_rd_c) begin
            axr_is_sba_q <= 1'b1;
            axr_addr_q   <= {sba_req_addr_w[XLEN-1:3], 3'b000};
            axr_len_q    <= 8'd0;
            axr_size_q   <= 3'd3;
            axr_burst_q  <= 2'b01;
            axr_state_q  <= AXR_ADDR;
          end
        end

        AXR_ADDR: begin
          if (m_axi_arvalid_o && m_axi_arready_i) begin
            axr_state_q <= AXR_DATA;
          end
        end

        AXR_DATA: begin
          if (m_axi_rvalid_i && m_axi_rready_o) begin
            if (axr_is_sba_q) begin
              sba_axi_r_v_q   <= 1'b1;
              sba_axi_rdata_q <= m_axi_rdata_i;
              sba_axi_rerr_q  <= (m_axi_rresp_i != 2'b00);
              axr_state_q     <= AXR_IDLE;
            end else if (m_axi_rlast_i) begin
              axr_state_q <= AXR_IDLE;
            end
          end
        end

        default: axr_state_q <= AXR_IDLE;
      endcase
    end
  end

  always_comb begin : comb_axi_rd_wiring
    l2_axi_arready = {NUM_BANKS{1'b0}};
    l2_axi_rvalid  = {NUM_BANKS{1'b0}};
    l2_axi_rdata   = {(NUM_BANKS*64){1'b0}};
    l2_axi_rresp   = {(NUM_BANKS*2){1'b0}};
    l2_axi_rlast   = {NUM_BANKS{1'b0}};

    if ((axr_state_q == AXR_IDLE) && axr_found_c) begin
      l2_axi_arready[axr_pick_c] = 1'b1;
    end

    m_axi_arvalid_o = (axr_state_q == AXR_ADDR);
    m_axi_arid_o    = axr_is_sba_q ? 4'hF : {{(AXI_ID_W-BANK_W){1'b0}}, axr_bank_q};
    m_axi_araddr_o  = axr_addr_q;
    m_axi_arlen_o   = axr_len_q;
    m_axi_arsize_o  = axr_size_q;
    m_axi_arburst_o = axr_burst_q;
    m_axi_arlock_o  = 1'b0;
    m_axi_arcache_o = 4'b1111;
    m_axi_arprot_o  = 3'b000;
    m_axi_arqos_o   = 4'd0;

    if (axr_state_q == AXR_DATA) begin
      if (axr_is_sba_q) begin
        m_axi_rready_o = 1'b1;
      end else begin
        l2_axi_rvalid[axr_bank_q]          = m_axi_rvalid_i;
        l2_axi_rdata[axr_bank_q*64 +: 64]  = m_axi_rdata_i;
        l2_axi_rresp[axr_bank_q*2  +: 2]   = m_axi_rresp_i;
        l2_axi_rlast[axr_bank_q]           = m_axi_rlast_i;
        m_axi_rready_o                     = l2_axi_rready[axr_bank_q];
      end
    end else begin
      m_axi_rready_o = 1'b0;
    end
  end

  // AXI4 Write Channel FSM (strictly gated by `!cluster_bus_clamp_c`)
  always_ff @(posedge clk_i) begin : ff_axi_wr
    if (sys_rst_sync_c) begin
      axw_state_q     <= AXW_IDLE;
      axw_is_sba_q    <= 1'b0;
      axw_bank_q      <= {BANK_W{1'b0}};
      axw_rr_q        <= {BANK_W{1'b0}};
      axw_aw_done_q   <= 1'b0;
      axw_w_done_q    <= 1'b0;
      axw_addr_q      <= {XLEN{1'b0}};
      axw_len_q       <= 8'd0;
      axw_size_q      <= 3'd3;
      axw_burst_q     <= 2'b01;
      axw_sba_wdata_q <= 64'd0;
      axw_sba_wstrb_q <= 8'd0;
      sba_axi_b_v_q   <= 1'b0;
      sba_axi_berr_q  <= 1'b0;
    end else begin
      if (sba_axi_b_v_q && sba_rsp_ready_w &&
          !((mm_state_q == MM_RET) && mm_src_is_sba_q) && !sba_axi_r_v_q) begin
        sba_axi_b_v_q <= 1'b0;
      end
      case (axw_state_q)
        AXW_IDLE: begin
          if (axw_found_c) begin
            axw_is_sba_q  <= 1'b0;
            axw_bank_q    <= axw_pick_c;
            axw_rr_q      <= axw_pick_c + {{(BANK_W-1){1'b0}}, 1'b1};
            axw_addr_q    <= {{(XLEN-PA_W){1'b0}}, l2_axi_awaddr[axw_pick_c*PA_W +: PA_W]};
            axw_len_q     <= l2_axi_awlen[axw_pick_c*8 +: 8];
            axw_size_q    <= l2_axi_awsize[axw_pick_c*3 +: 3];
            axw_burst_q   <= l2_axi_awburst[axw_pick_c*2 +: 2];
            axw_aw_done_q <= 1'b0;
            axw_w_done_q  <= 1'b0;
            axw_state_q   <= AXW_SEND;
          end else if (sba_ram_wr_c) begin
            axw_is_sba_q    <= 1'b1;
            axw_addr_q      <= {sba_req_addr_w[XLEN-1:3], 3'b000};
            axw_len_q       <= 8'd0;
            axw_size_q      <= 3'd3;
            axw_burst_q     <= 2'b01;
            axw_sba_wdata_q <= sba_req_wdata_w;
            axw_sba_wstrb_q <= sba_req_wstrb_w;
            axw_aw_done_q   <= 1'b0;
            axw_w_done_q    <= 1'b0;
            axw_state_q     <= AXW_SEND;
          end
        end

        AXW_SEND: begin
          logic nxt_aw_done;
          logic nxt_w_done;
          nxt_aw_done = axw_aw_done_q || (m_axi_awvalid_o && m_axi_awready_i);
          nxt_w_done  = axw_w_done_q  || (m_axi_wvalid_o  && m_axi_wready_i && m_axi_wlast_o);
          axw_aw_done_q <= nxt_aw_done;
          axw_w_done_q  <= nxt_w_done;
          if (nxt_aw_done && nxt_w_done) begin
            axw_state_q <= AXW_RESP;
          end
        end

        AXW_RESP: begin
          if (m_axi_bvalid_i && m_axi_bready_o) begin
            if (axw_is_sba_q) begin
              sba_axi_b_v_q  <= 1'b1;
              sba_axi_berr_q <= (m_axi_bresp_i != 2'b00);
            end
            axw_state_q <= AXW_IDLE;
          end
        end

        default: axw_state_q <= AXW_IDLE;
      endcase
    end
  end

  always_comb begin : comb_axi_wr_wiring
    l2_axi_awready = {NUM_BANKS{1'b0}};
    l2_axi_wready  = {NUM_BANKS{1'b0}};
    l2_axi_bvalid  = {NUM_BANKS{1'b0}};
    l2_axi_bresp   = {(NUM_BANKS*2){1'b0}};

    if ((axw_state_q == AXW_IDLE) && axw_found_c) begin
      l2_axi_awready[axw_pick_c] = 1'b1;
    end

    m_axi_awvalid_o = (axw_state_q == AXW_SEND) && !axw_aw_done_q && !cluster_bus_clamp_c;
    m_axi_awid_o    = axw_is_sba_q ? 4'hF : {{(AXI_ID_W-BANK_W){1'b0}}, axw_bank_q};
    m_axi_awaddr_o  = axw_addr_q;
    m_axi_awlen_o   = axw_len_q;
    m_axi_awsize_o  = axw_size_q;
    m_axi_awburst_o = axw_burst_q;
    m_axi_awlock_o  = 1'b0;
    m_axi_awcache_o = 4'b1111;
    m_axi_awprot_o  = 3'b000;
    m_axi_awqos_o   = 4'd0;

    if ((axw_state_q == AXW_SEND) && !axw_w_done_q) begin
      if (axw_is_sba_q) begin
        m_axi_wvalid_o = !cluster_bus_clamp_c;
        m_axi_wdata_o  = axw_sba_wdata_q;
        m_axi_wstrb_o  = axw_sba_wstrb_q;
        m_axi_wlast_o  = 1'b1;
      end else begin
        m_axi_wvalid_o            = l2_axi_wvalid[axw_bank_q] && !cluster_bus_clamp_c;
        m_axi_wdata_o             = l2_axi_wdata[axw_bank_q*64 +: 64];
        m_axi_wstrb_o             = l2_axi_wstrb[axw_bank_q*8  +: 8];
        m_axi_wlast_o             = l2_axi_wlast[axw_bank_q];
        l2_axi_wready[axw_bank_q] = m_axi_wready_i && !cluster_bus_clamp_c;
      end
    end else begin
      m_axi_wvalid_o = 1'b0;
      m_axi_wdata_o  = 64'd0;
      m_axi_wstrb_o  = 8'd0;
      m_axi_wlast_o  = 1'b0;
    end

    if (axw_state_q == AXW_RESP) begin
      if (axw_is_sba_q) begin
        m_axi_bready_o = 1'b1;
      end else begin
        l2_axi_bvalid[axw_bank_q]        = m_axi_bvalid_i;
        l2_axi_bresp[axw_bank_q*2 +: 2]  = m_axi_bresp_i;
        m_axi_bready_o                   = l2_axi_bready[axw_bank_q];
      end
    end else begin
      m_axi_bready_o = 1'b0;
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_axi_ids;
  assign unused_axi_ids = (^m_axi_rid_i) ^ (^m_axi_bid_i) ^
                          (|core_dmem_req_size[0]) ^ (|core_dmem_req_amo_op[0]) ^
                          (|core_dmem_req_aq) ^ (|core_dmem_req_rl);
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : w4_cluster_top

`default_nettype wire
`endif // W4_CLUSTER_TOP_SV_
