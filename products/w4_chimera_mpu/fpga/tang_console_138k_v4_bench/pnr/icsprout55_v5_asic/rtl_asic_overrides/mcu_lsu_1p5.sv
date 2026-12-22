// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_lsu_1p5.sv -- Canonical Core-Internal `mosaic_tile_l0` + 1.5-LSU +
// Byte-Accurate Posted Store Buffer + Inline 2-Beat Split + Split-Channel
// AXI4 D-Side Master (M1 on `tang_axi4_xbar`).
//
// v4.1 Canonical MosaicRV Upgrades:
//   * Instantiates UNMODIFIED canonical `rtl/core/mosaic_tile_l0.sv`
//     (`2 KiB`, `SETS=16, WAYS=2, NUM_BANKS=2, SYNC_DATA_RD=1,
//      USE_ICS55_HARD_SRAM=1`) DIRECTLY inside `u_lsu_1p5` (BEFORE AXI4!):
//       - 1-cycle synchronous read hit directly in `MEM` stage (0 pipeline
//         stall cycles on L0 hit -> 2.00 cyc/op pointer-chase, 1.00 IPC
//         independent loads!).
//       - Direct wide 256-bit line fill (`dmem_fill256_valid_i`,
//         `dmem_fill256_data_i[255:0]`) installed as a 32B half-line sector
//         (`fill_sector_mask_i = pa[5] ? 4'b1100 : 4'b0011`) in 1 single cycle!
//       - Zero-stall commit-time write-through update (`upd_store_i`) keeps
//         L0 coherent with EVERY native/guest/split/AMO/VMEM store!
//   * Byte-Accurate 4-Entry Posted Store Buffer (STB):
//       - 0-stall Store-to-Load Forwarding on full byte coverage!
//       - Drains asynchronously over decoupled AXI4 `AW/W/B` channel — NEVER
//         blocks L0 read hits or unrelated `AR/R` reads!
//       - Enforces strict 32B-block hazard check before L0-miss `AR` fills so
//         stale L2/DDR3 lines can never overwrite younger STB writes!
//   * Inline 2-Beat Unaligned Split Loads & Stores directly inside `MEM`:
//     ZERO pipeline flush or STB drain on unaligned accesses (Native & Guest)!
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_LSU_1P5_SV_
`define MCU_LSU_1P5_SV_

`default_nettype none

module mcu_lsu_1p5 #(
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000
) (
    input  logic                        clk_i,
    input  logic                        rst_i,

    // Split-Channel AXI4 D-Side Master (M1 on `tang_axi4_xbar`, R & W fully decoupled!)
    output logic                        dmem_arvalid_o,
    input  logic                        dmem_arready_i,
    output logic [63:0]                 dmem_araddr_o,
    output logic                        dmem_ar_cacheable_o,
    input  logic                        dmem_rvalid_i,
    output logic                        dmem_rready_o,
    input  logic [63:0]                 dmem_rdata_i,
    input  logic [1:0]                  dmem_rresp_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                        dmem_rlast_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        dmem_fill256_valid_i,
    input  logic [255:0]                dmem_fill256_data_i,

    output logic                        dmem_awvalid_o,
    input  logic                        dmem_awready_i,
    output logic [63:0]                 dmem_awaddr_o,
    output logic                        dmem_wvalid_o,
    input  logic                        dmem_wready_i,
    output logic [63:0]                 dmem_wdata_o,
    output logic [7:0]                  dmem_wstrb_o,
    output logic                        dmem_wlast_o,
    input  logic                        dmem_bvalid_i,
    output logic                        dmem_bready_o,
    input  logic [1:0]                  dmem_bresp_i,

    // Runtime Core-Internal Canonical `mosaic_tile_l0` Control & 64-bit PMUs
    input  logic                        l0_en_i,
    input  logic                        l0_dtcm_en_i,
    input  logic                        l0_flash_inv_i,
    input  logic [3:0]                  l0_domain_id_i,
    input  logic                        l0_clear_ctrs_i,
    output logic [63:0]                 l0_pmu_hits_o,
    output logic [63:0]                 l0_pmu_misses_o,
    output logic [63:0]                 l0_pmu_invs_o,
    output logic [63:0]                 l0_pmu_scrubs_o,
    output logic                        l0_scrub_busy_o,

    // v5.6 External Write-DMA Snoop-Invalidate pulse (1 cycle per accepted
    // 32B-line snoop; already ordered behind the L1D tag clear by mcu_core_top)
    input  logic                        snoop_inv_i        = 1'b0,
    input  logic [63:0]                 snoop_inv_pa_i     = 64'd0,

    // v5.6 CPU Store Write-Tap (UOC retention filter in mcu_chimera_fe):
    //   tap0 = every posted STB enqueue/coalesce (PA form the STB drains with)
    //   tap1 = every non-posted NPIPE/1.0-LSU/AMO/VMEM AW (STB drains excluded)
    output logic                        st_tap0_v_o,
    output logic [63:3]                 st_tap0_pa_o,
    output logic                        st_tap1_v_o,
    output logic [63:3]                 st_tap1_pa_o,

    // NPIPE Stages 5 & 6 (MEM / WB — serves BOTH Native & Pipelined Guest + EX-Launched L0!)
    input  logic                        in_npipe_i,
    input  logic                        np_enter_i,
    input  logic                        np_flush_mem_i,
    input  logic                        ex_l0_likely_i,
    input  logic                        ex_l0_req_v_i,
    input  logic [63:0]                 ex_l0_req_pa_i,
    input  logic [1:0]                  ex_l0_req_sz_i,
    output logic                        ex_l0_launched_o,
    output logic                        ex_l0_hit_o,
    input  logic [63:0]                 np_mul_res_i,
    input  mcu_core_pkg::ex_to_mem_t    ex_to_mem_i,

    output logic                        np_stall_mem_o,
    output logic                        mem_v_o,
    output logic [63:0]                 mem_pc_o,
    output logic                        mem_reg_wr_o,
    output logic                        mem_is_load_o,
    output logic                        mem_is_mul_o,
    output logic [3:0]                  mem_rd_bank_o,
    output logic [4:0]                  mem_rd_o,
    output logic [63:0]                 mem_alu_res_o,
    output logic [63:0]                 mem_fwd_data_o,
    output logic                        mem_ld_hi0_o,
    output logic [7:0]                  mem_tos_busy_mask_o,
    output logic                        mem_p1_v_o,
    output logic                        mem_p1_reg_wr_o,
    output logic [3:0]                  mem_p1_rd_bank_o,
    output logic [4:0]                  mem_p1_rd_o,
    output logic [63:0]                 mem_p1_data_o,
    output logic                        wb_v_o,
    output logic                        wb_reg_wr_o,
    output logic                        wb_is_fp_ld_o,
    output logic                        wb_fp_is_h_o,
    output logic [3:0]                  wb_rd_bank_o,
    output logic [4:0]                  wb_rd_o,
    output logic [63:0]                 wb_data_o,
    output logic                        wb_from_guest_o,
    output logic                        wb_guest_commit_o,
    output logic                        wb_guest_commit2_o,
    output logic                        wb_guest_commit3_o,
    output logic [2:0]                  wb_guest_extra_ret_o,
    output logic                        pipe_cap_v_o,
    output logic [1:0]                  pipe_cap_kind_o,
    output logic [63:0]                 pipe_cap_data_o,
    output logic                        wb_p1_v_o,
    output logic                        wb_p1_reg_wr_o,
    output logic [3:0]                  wb_p1_rd_bank_o,
    output logic [4:0]                  wb_p1_rd_o,
    output logic [63:0]                 wb_p1_data_o,
    output logic                        wb_p1_guest_commit_o,
    output logic [1:0]                  wb_p1_guest_extra_ret_o,
    output logic                        np_mem_err_o,
    output logic                        np_mem_err_we_o,
    output logic                        np_mem_err_from_guest_o,
    output logic [63:0]                 np_mem_err_pc_o,
    output logic [63:0]                 np_mem_err_adr_o,
    output logic [3:0]                  np_mem_err_cause_o,

    // STB & Reservation Status
    output logic                        stb_empty_o,
    output logic                        stb_drain_active_o,
    input  logic                        stb_bus_err_clr_i = 1'b0,
    output logic                        stb_bus_err_o,
    output logic [63:0]                 stb_bus_err_adr_o,
    output logic                        stb_b_err_pulse_o,
    output logic                        rsv_valid_o,
    output logic [61:0]                 rsv_addr_o,
    output logic                        rsv_is_dword_o,
    input  logic                        rsv_clear_i,

    // Primary 1.0-LSU Scalar / Unaligned / AMO / Guest-Mem / VMEM Requests
    input  mcu_core_pkg::lsu_scalar_req_t scalar_req_i,
    input  mcu_core_pkg::lsu_vmem_req_t   vmem_req_i,

    // Zacas Expected & Quad-Swap Value GPR Readback
    output logic                        amo_rd_re_o,
    output logic [4:0]                  amo_rd_idx_o,
    input  logic [63:0]                 amo_rd_val_i,
    input  logic [63:0]                 amo_rs2_hi_i,

    // Vector VRF External Port & Guest v128 Upper-Half I08 Check
    input  logic [127:0]                vmem_vrf_rdata_i,
    input  logic [127:0]                vmem_v0_mask_i,
    output logic                        vmem_vrf_we_o,
    output logic [4:0]                  vmem_vrf_waddr_o,
    output logic [127:0]                vmem_vrf_wdata_o,
    output logic                        vmem_vpu_cnt_inc_o,
    output logic                        vmem_chk2_v_o,
    output logic [63:0]                 vmem_chk2_eff_o,
    output logic [31:0]                 vmem_chk2_off_o,
    input  logic                        vmem_chk2_oob_i,

    // Primary LSU Completion Response (1-cycle pulses)
    output logic                        lsu_busy_o,
    output logic                        lsu_done_o,
    output logic                        lsu_err_o,
    output logic                        lsu_err_is_oob_o,
    output logic                        lsu_err_we_o,
    output logic [63:0]                 lsu_err_tval_o,
    output logic [3:0]                  lsu_err_cause_o,
    output logic [63:0]                 lsu_rdata_o,
    output logic [3:0]                  lsu_rd_bank_o,
    output logic [4:0]                  lsu_rd_o,
    output logic                        lsu_to_rf_o,
    output logic                        lsu_is_vmem_o,

    // Auxiliary Guest Read-Only Port (CF side-table, br_table, LEB64 tail bytes)
    input  logic                        g_wb_req_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                        g_wb_we_i,
    input  logic [63:0]                 g_wb_dat_i,
    input  logic [7:0]                  g_wb_sel_i,
    input  logic [63:0]                 g_wb_adr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                        g_wb_gnt_o,
    output logic                        g_wb_ack_o,
    output logic                        g_wb_err_o,
    output logic [3:0]                  g_wb_err_cause_o,
    output logic [63:0]                 g_wb_dat_o,

    // v5.5 D-Side MMU + PMP Translation Port (from mcu_mmu_wrap)
    input  logic                        d_mmu_en_i         = 1'b0,
    input  logic                        d_pmp_en_i         = 1'b0,
    output logic                        dmmu_req_valid_o,
    output logic [63:0]                 dmmu_va_o,
    output logic [1:0]                  dmmu_kind_o,
    output logic                        dmmu_is_amo_o,
    output logic [3:0]                  dmmu_bytes_o,
    output logic                        dmmu_cancel_o,
`ifdef GOWIN_FPGA_FIT
    output logic                        dmmu_pmp_need_o,
`endif
    input  logic                        dmmu_bare_i        = 1'b1,
    input  logic                        dmmu_byp_pmp_ok_i  = 1'b1,
`ifdef GOWIN_FPGA_FIT
    input  logic                        dmmu_pmp_gnt_i     = 1'b1,
`endif
    input  logic                        dmmu_udtlb_hit_i   = 1'b0,
    input  logic [63:0]                 dmmu_udtlb_pa_i    = 64'd0,
    input  logic [1:0]                  dmmu_udtlb_pbmt_i  = 2'b00,
    input  logic                        dmmu_udtlb_pmp_ok_i = 1'b1,
    output logic                        dmmu_udtlb_hit_inc_o,
    output logic                        dmmu_udtlb_fault_inc_o,
    input  logic                        dmmu_rsp_valid_i   = 1'b0,
    input  logic [63:0]                 dmmu_rsp_pa_i      = 64'd0,
    input  logic [1:0]                  dmmu_rsp_pbmt_i    = 2'b00,
    input  logic                        dmmu_rsp_fault_i   = 1'b0,
    input  logic [3:0]                  dmmu_rsp_cause_i   = 4'd0,
    input  logic [63:0]                 dmmu_rsp_tval_i    = 64'd0,
    output logic                        d_bare_pmp_fault_o,

    // v5.5 PTW Shared 64-Bit Physical Read Port (bypasses L1D & Tile-L0)
    input  logic                        ptw_rd_valid_i     = 1'b0,
    output logic                        ptw_rd_ready_o,
    input  logic [63:0]                 ptw_rd_addr_i      = 64'd0,
    output logic                        ptw_rd_rsp_valid_o,
    output logic [63:0]                 ptw_rd_rsp_data_o,
    output logic                        ptw_rd_rsp_err_o,

    // [R2-A0-P1-01]: Zero-overhead MBIST collar across 8x 32x128b Tile-L0 ECOS SRAMs
    input  logic                        mbist_en_i   = 1'b0,
    input  logic                        mbist_we_i   = 1'b0,
    input  logic [2:0]                  mbist_sel_i  = 3'd0,
    input  logic [4:0]                  mbist_addr_i = 5'd0,
    input  logic [127:0]                mbist_din_i  = 128'd0,
    output logic [127:0]                mbist_dout_o
);

  import mcu_core_pkg::*;

  localparam logic [63:0] L0_DTCM_BASE_PA = 64'h0000_0000_4003_F000;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_ddr3_addr(input logic [63:0] a);
    return (a[63:32] == 32'd0) && (a[31:30] == 2'b01);
  endfunction
  function automatic logic is_dtcm_addr(input logic [63:0] a);
    return (a[63:11] == L0_DTCM_BASE_PA[63:11]); // 2 KiB Hard-DTCM Way 1 (`0x4003_F000..0x4003_F7FF`)
  endfunction
  function automatic logic is_xip_or_bram_addr(input logic [63:0] a);
    return (a[63:32] == 32'd0) && ((a[31:24] == 8'h20) || (a[31:14] == 18'h20000));
  endfunction
  // [P1-CORE-MMIO-1P0]: Physical MMIO window (`0x0000_0000..0x1FFF_FFFF`: CLINT/PLIC/UART/NS16550A/HyperPIO)
  // MUST bypass L1D & Tile-L0 and preserve sub-word `araddr[2:0]` on non-split reads!
  function automatic logic is_pa_mmio_region(input logic [63:0] a);
    return (a[63:32] == 32'd0) && (a[31:29] == 3'd0);
  endfunction
  // [A0-P1-03] / v5.5 / v5.8: Writable SoC target pre-check for atomic 2-beat unaligned split stores.
  // Excludes read-only XIP/BootROM and unmapped holes; works on independently translated Sv39 PAs.
  function automatic logic is_pa_wr_ok(input logic [63:0] a);
    if (a[63:32] != 32'd0)                                                 return 1'b0;
    if (a[31:30] == 2'b01)                                                 return 1'b1; // Main SRAM / DDR3
    if (a[31:24] == 8'h30)                                                 return 1'b1; // 16 MiB QSPI PSRAM
    if ((a[31:14] == 18'h20000) && (a[13:12] != 2'b00))                    return 1'b1; // 12 KiB BRAM_RAM
    if (a[31:16] == 16'h0200)                                              return 1'b1; // CLINT (0x0200_0000..0x0200_FFFF)
    if (a[31:22] == 10'b0000_1100_00)                                      return 1'b1; // PLIC  (0x0C00_0000..0x0C3F_FFFF)
    if ((a[31:20] == 12'h100) && (a[19:12] <= 8'h01))                      return 1'b1; // UART0 + NS16550A (0x1000_0000..0x1000_1FFF)
    if ((a[31:20] == 12'h100) && (a[15:8] == 8'h00) && (a[19:16] <= 4'd5)) return 1'b1; // Legacy MMIO slaves
    if (a[31:12] == 20'h10060)                                             return 1'b1; // HyperPIO (0x1006_0000..0x1006_0FFF)
    return 1'b0;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // =========================================================================
  // 1. Coalescing Decoupled Posted Store Buffer (4-Entry default; 1-Entry under GOWIN_FPGA_FIT)
  // =========================================================================
`ifdef GOWIN_FPGA_FIT
  logic [26:0] stb_adr_q;
  logic [63:0] stb_dat_q;
  logic [7:0]  stb_sel_q;
  logic        stb_valid_q;
  logic        stb_wr_active_q;
  logic        stb_aw_sent_q;
  logic        stb_w_sent_q;
  wire  [26:0] stb_dr_adr_q = stb_adr_q;
  wire  [63:0] stb_dr_dat_q = stb_dat_q;
  wire  [7:0]  stb_dr_sel_q = stb_sel_q;
  logic        stb_bus_err_q;
  logic        stb_b_err_pulse_q;
  logic [26:0] stb_err_adr_q;
  assign stb_bus_err_o     = stb_bus_err_q;
  assign stb_bus_err_adr_o = stb_bus_err_q ? {34'd1, stb_err_adr_q, 3'b000} : 64'd0;
  assign stb_b_err_pulse_o = stb_b_err_pulse_q;

  wire stb_empty_w = !stb_valid_q;
  wire stb_full_w  = stb_valid_q;
  logic        stb_can_coal_c;
  logic        stb_space_ok_c;
  assign stb_empty_o        = stb_empty_w;
  assign stb_drain_active_o = stb_wr_active_q;
`else
  logic [26:0] stb_adr_q [0:3];
  logic [63:0] stb_dat_q [0:3];
  logic [7:0]  stb_sel_q [0:3];
  logic [3:0]  stb_valid_q;
  (* syn_maxfan = 16 *) logic [1:0] stb_head_q;
  logic [1:0]  stb_tail_q;
  logic [2:0]  stb_cnt_q;

  logic        stb_wr_active_q;
  logic        stb_aw_sent_q;
  logic        stb_w_sent_q;
  logic [26:0] stb_dr_adr_q;
  logic [63:0] stb_dr_dat_q;
  logic [7:0]  stb_dr_sel_q;
  logic        stb_bus_err_q;
  logic        stb_b_err_pulse_q;
  logic [26:0] stb_err_adr_q;
  assign stb_bus_err_o     = stb_bus_err_q;
  assign stb_bus_err_adr_o = stb_bus_err_q ? {34'd1, stb_err_adr_q, 3'b000} : 64'd0;
  assign stb_b_err_pulse_o = stb_b_err_pulse_q;

  wire stb_empty_w = (stb_cnt_q == 3'd0);
  wire stb_full_w  = (stb_cnt_q == 3'd4);
  logic [1:0]  stb_prev_tail_c;
  logic [26:0] stb_req_adr_c;
  logic        stb_can_coal_c;
  logic        stb_space_ok_c;
  assign stb_empty_o        = stb_empty_w;
  assign stb_drain_active_o = stb_wr_active_q;
`endif

  // =========================================================================
  // 2. NPIPE Stages 5 & 6 Registers (MEM / WB) + Inline 2-Beat Split + EX->MEM L0!
  // =========================================================================
`ifdef GOWIN_FPGA_FIT
  logic        mem_v_q;
  logic        mem_l0_probed_q;
  logic        mem_l0_hit_q;
  /* verilator lint_off UNUSEDSIGNAL */
  ex_to_mem_t  mem_d_q;
  /* verilator lint_on UNUSEDSIGNAL */
  ex_to_mem_t  mem_q;
  always_comb begin : comb_mem_q_pack
    mem_q                    = mem_d_q;
    mem_q.valid              = mem_v_q;
    mem_q.l0_probed          = mem_l0_probed_q;
    mem_q.l0_hit             = mem_l0_hit_q;
    mem_q.p1_valid           = 1'b0;
    mem_q.p1_reg_write       = 1'b0;
    mem_q.p1_rd_bank         = 4'd0;
    mem_q.p1_rd              = 5'd0;
    mem_q.p1_alu_res         = 64'd0;
    mem_q.p1_guest_commit    = 1'b0;
    mem_q.p1_guest_extra_ret = 2'd0;
    mem_q.p0_is_younger_swap = 1'b0;
  end
`else
  ex_to_mem_t  mem_q;
`endif
  logic        np_mem_miss_q;
  logic        np_mem_ar_sent_q;
  logic        np_mem_aw_sent_q;
  logic        np_mem_w_sent_q;
  logic        np_split_hi_q;
  logic [63:0] np_split_lo_q;

  logic        wb_v_q;
  logic        wb_reg_wr_q;
  logic        wb_is_fp_ld_q;
  logic        wb_fp_is_h_q;
  logic [3:0]  wb_rd_bank_q;
  logic [4:0]  wb_rd_q;
  (* syn_maxfan = 32 *) logic [63:0] wb_data_q;
  logic        wb_from_guest_q;
  logic        wb_guest_commit_q;
  logic        wb_guest_commit2_q;
  logic        wb_guest_commit3_q;
  logic [2:0]  wb_guest_extra_ret_q;
  logic [1:0]  wb_cap_kind_q;
`ifndef GOWIN_FPGA_FIT
  logic        wb_p1_v_q;
  logic        wb_p1_reg_wr_q;
  logic [3:0]  wb_p1_rd_bank_q;
  logic [4:0]  wb_p1_rd_q;
  (* syn_maxfan = 32 *) logic [63:0] wb_p1_data_q;
  logic        wb_p1_guest_commit_q;
  logic [1:0]  wb_p1_guest_extra_ret_q;
`endif

  logic         l0_fill_pend_q;
  logic [3:0]   l0_fill_dom_q;
  logic [23:0]  l0_fill_pa24_q;
  logic [3:0]   l0_fill_sm_q;
  logic [255:0] l0_fill_dat256_q;

  logic         l0_upd_1p0_v_q;
  logic [26:0]  l0_upd_1p0_adr_q;
  logic [63:0]  l0_upd_1p0_dat_q;
  logic [7:0]   l0_upd_1p0_sel_q;

  // Shared 64->128b byte-left store shifter across mutually-exclusive NPIPE (`in_npipe_i`),
  // 1.0-LSU scalar (`scalar_req_i.valid`), and 1.0-LSU VMEM — eliminates 2x duplicate 128b shifters!
  logic [63:0]  vmem_elem64_c;
  logic [2:0]   vmem_sh_off_c;
  logic [127:0] sh_st128_c;
  always_comb begin : comb_shared_st_sh128
    logic [63:0] sh_in_v;
    logic [2:0]  sh_off_v;
    sh_in_v  = in_npipe_i         ? mem_q.st_data         :
               scalar_req_i.valid ? scalar_req_i.wdat     : vmem_elem64_c;
    sh_off_v = in_npipe_i         ? mem_q.agu_addr[2:0]   :
               scalar_req_i.valid ? scalar_req_i.adr[2:0] : vmem_sh_off_c;
`ifdef GOWIN_FPGA_FIT
    begin
      logic [71:0]  s0_v;
      logic [87:0]  s1_v;
      logic [119:0] s2_v;
      s0_v       = sh_off_v[0] ? {sh_in_v, 8'd0}  : {8'd0,  sh_in_v};
      s1_v       = sh_off_v[1] ? {s0_v,    16'd0} : {16'd0, s0_v};
      s2_v       = sh_off_v[2] ? {s1_v,    32'd0} : {32'd0, s1_v};
      sh_st128_c = {8'd0, s2_v};
    end
`else
    unique case (sh_off_v)
      3'd0:    sh_st128_c = {64'd0, sh_in_v};
      3'd1:    sh_st128_c = {56'd0, sh_in_v, 8'd0};
      3'd2:    sh_st128_c = {48'd0, sh_in_v, 16'd0};
      3'd3:    sh_st128_c = {40'd0, sh_in_v, 24'd0};
      3'd4:    sh_st128_c = {32'd0, sh_in_v, 32'd0};
      3'd5:    sh_st128_c = {24'd0, sh_in_v, 40'd0};
      3'd6:    sh_st128_c = {16'd0, sh_in_v, 48'd0};
      default: sh_st128_c = {8'd0,  sh_in_v, 56'd0};
    endcase
`endif
  end
  wire [127:0] mem_st_sh128_c = sh_st128_c;
  wire [15:0]  mem_st_m16_c   = size_to_wstrb16(mem_q.mem_size, mem_q.agu_addr[2:0]);
  wire         mem_split_c    = mem_q.valid && (mem_q.is_load || mem_q.is_store) &&
                                (({1'b0, mem_q.agu_addr[2:0]} + size_to_bytes(mem_q.mem_size)) > 4'd8);
  wire [63:0]  np_agu_p8_c    = {mem_q.agu_addr[63:3] + 61'd1, 3'b000};

  // =========================================================================
  // 2b. v5.5 Unified D-Side MMU + PMP Translation & PTW Read State
  // =========================================================================
  typedef enum logic [1:0] {
    XL_WAIT0 = 2'd0,
    XL_WAIT1 = 2'd1,
    XL_DONE  = 2'd2
  } dxl_st_e;

  typedef enum logic [2:0] {
    G_IDLE = 3'd0,
    G_XL   = 3'd1,
    G_AR   = 3'd2,
    G_R    = 3'd3,
    G_ERR  = 3'd4
  } g_st_e;

  dxl_st_e     np_xl_st_q, lsu_xl_st_q;
`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: 1-cycle registered Bare+PMP check severs u_pmp_d -> mem_fwd_data_o -> u_shared_alu path!
  logic        np_pmp_chk_done_q, np_pmp_chk_ok_q;
  logic [32:0] np_pa0_33_q, np_pa1_33_q;
  wire  [63:0] np_pa0_c  = {31'd0, np_pa0_33_q[32], np_pa0_33_q[31:0]};
  wire  [63:0] np_pa1_c  = {31'd0, np_pa1_33_q[32], np_pa1_33_q[31:0]};
  logic [1:0]  np_pbmt0_q, np_pbmt1_q;
  logic [29:0] lsu_pa0_30_q, lsu_pa1_30_q;
  wire  [63:0] lsu_pa0_c = {31'd0, lsu_pa0_30_q[29], lsu_pa0_30_q[28:0], 3'b000};
  wire  [63:0] lsu_pa1_c = {31'd0, lsu_pa1_30_q[29], lsu_pa1_30_q[28:0], 3'b000};
  logic [1:0]  lsu_pbmt0_q, lsu_pbmt1_q;
`else
  logic [63:0] np_pa0_q, np_pa1_q;
  wire  [63:0] np_pa0_c  = np_pa0_q;
  wire  [63:0] np_pa1_c  = np_pa1_q;
  logic [1:0]  np_pbmt0_q, np_pbmt1_q;
  logic [63:0] lsu_pa0_q, lsu_pa1_q;
  wire  [63:0] lsu_pa0_c = lsu_pa0_q;
  wire  [63:0] lsu_pa1_c = lsu_pa1_q;
  logic [1:0]  lsu_pbmt0_q, lsu_pbmt1_q;
  logic [3:0]  mem_swap_err_cause_q;
  logic [63:0] mem_swap_err_tval_q;
`endif

  g_st_e       g_st_q;
`ifdef GOWIN_FPGA_FIT
  logic [63:0] g_va_q;
  logic [29:0] g_pa_30_q;
  wire  [63:0] g_pa_c    = {31'd0, g_pa_30_q[29], g_pa_30_q[28:0], 3'b000};
`else
  logic [63:0] g_va_q, g_pa_q;
  wire  [63:0] g_pa_c    = g_pa_q;
`endif
  logic [1:0]  g_pbmt_q;
  logic [3:0]  g_err_cause_q;
  logic        ptw_ar_sent_q;

  wire         d_xl_en_c        = d_mmu_en_i || d_pmp_en_i;
  wire         d_sv39_en_c      = d_mmu_en_i && !dmmu_bare_i;
  wire         d_bare_pmp_c     = !d_sv39_en_c && d_pmp_en_i;
  wire         g_xl_owns_c      = (g_st_q == G_XL);

  // NPIPE translation predicates (0-cycle bypass when !d_xl_en_c; 0-extra-cycle uDTLB fast path in Sv39!)
  wire         np_mem_op_c      = in_npipe_i && mem_q.valid && (mem_q.is_load || mem_q.is_store);
  wire         np_xl_need_c     = np_mem_op_c && d_sv39_en_c && (np_xl_st_q != XL_DONE);
`ifdef GOWIN_FPGA_FIT
  wire         np_pmp_need_c    = np_mem_op_c && d_bare_pmp_c && !np_pmp_chk_done_q &&
                                  !np_mem_ar_sent_q && !np_mem_aw_sent_q && !np_mem_w_sent_q && !np_split_hi_q;
  wire         np_udtlb_ok_c      = 1'b0;
  wire         np_udtlb_pmp_err_c = 1'b0;
`else
  wire         np_pmp_need_c    = np_mem_op_c && d_bare_pmp_c &&
                                  !np_mem_ar_sent_q && !np_mem_aw_sent_q && !np_mem_w_sent_q && !np_split_hi_q;
  wire         np_udtlb_try_c   = np_mem_op_c && d_sv39_en_c && !mem_split_c && (np_xl_st_q == XL_WAIT0) && !g_xl_owns_c;
  wire         np_udtlb_ok_c    = np_udtlb_try_c && dmmu_udtlb_hit_i &&  dmmu_udtlb_pmp_ok_i;
  wire         np_udtlb_pmp_err_c = np_udtlb_try_c && dmmu_udtlb_hit_i && !dmmu_udtlb_pmp_ok_i;
`endif
  wire         np_xl_req_c      = np_xl_need_c && !g_xl_owns_c && !np_udtlb_ok_c && !np_udtlb_pmp_err_c;
  wire         np_xl_rsp_ok_c   = np_xl_req_c && dmmu_rsp_valid_i && !dmmu_rsp_fault_i;
  wire         np_xl_rsp_err_c  = np_xl_req_c && dmmu_rsp_valid_i &&  dmmu_rsp_fault_i;
`ifdef GOWIN_FPGA_FIT
  wire         np_bare_pmp_err_c = np_mem_op_c && d_bare_pmp_c && np_pmp_chk_done_q && !np_pmp_chk_ok_q;
  wire         np_xl_done_c     = !d_xl_en_c
                                || (d_bare_pmp_c && np_pmp_chk_done_q && np_pmp_chk_ok_q)
                                || (d_sv39_en_c && (np_xl_st_q == XL_DONE));
`else
  wire         np_bare_pmp_err_c = np_pmp_need_c && !g_xl_owns_c && !dmmu_byp_pmp_ok_i;
  wire         np_xl_done_c     = !d_xl_en_c
                                || (d_bare_pmp_c && (!np_pmp_need_c || (!g_xl_owns_c && dmmu_byp_pmp_ok_i)))
                                || (d_sv39_en_c && ((np_xl_st_q == XL_DONE) || np_udtlb_ok_c));
`endif
  wire [63:0]  np_eff_pa0_c     = d_sv39_en_c ? (np_udtlb_ok_c ? dmmu_udtlb_pa_i   : np_pa0_c)  : mem_q.agu_addr;
  wire [63:0]  np_eff_pa1_c     = d_sv39_en_c ? np_pa1_c : np_agu_p8_c;
  wire [63:0]  np_eff_pa_c      = np_split_hi_q ? np_eff_pa1_c : np_eff_pa0_c;
  wire [1:0]   np_eff_pbmt_c    = d_sv39_en_c ? (np_split_hi_q ? np_pbmt1_q : (np_udtlb_ok_c ? dmmu_udtlb_pbmt_i : np_pbmt0_q)) : 2'b00;
  wire         np_mem_cacheable_c = (np_eff_pbmt_c == 2'b00) && !is_pa_mmio_region(np_eff_pa_c);

  assign dmmu_udtlb_hit_inc_o   = np_udtlb_ok_c;
  assign dmmu_udtlb_fault_inc_o = np_udtlb_pmp_err_c;

  wire [3:0]   np_b0_bytes_c    = mem_split_c ? (4'd8 - {1'b0, mem_q.agu_addr[2:0]})
                                              : size_to_bytes(mem_q.mem_size);
  wire [3:0]   np_b1_bytes_c    = size_to_bytes(mem_q.mem_size) - (4'd8 - {1'b0, mem_q.agu_addr[2:0]});

  wire         np_mem_is_ddr_c     = is_ddr3_addr(np_eff_pa0_c);
  wire         np_mem_is_ddr_cur_c = is_ddr3_addr(np_eff_pa_c);
  wire         np_mem_is_fast_ro_c = is_xip_or_bram_addr(np_eff_pa_c) && np_mem_cacheable_c;
  wire         np_mem_ld_c         = in_npipe_i && mem_q.valid && mem_q.is_load;
  wire         np_mem_ld_go_c      = np_mem_ld_c && np_xl_done_c;
  wire         np_mem_post_st_c    = in_npipe_i && mem_q.valid && mem_q.is_store && np_xl_done_c &&
                                     !mem_split_c && np_mem_is_ddr_c && np_mem_cacheable_c;
  wire         np_mem_np_st_c      = in_npipe_i && mem_q.valid && mem_q.is_store && np_xl_done_c &&
                                     (mem_split_c || !np_mem_is_ddr_c || !np_mem_cacheable_c);

  // Byte-Accurate Posted STB Store-to-Load Forwarding (4-Entry default; 1-Entry under GOWIN_FPGA_FIT)
`ifdef GOWIN_FPGA_FIT
  wire         stb_match_blk32_c = stb_valid_q && (stb_adr_q[26:2] == np_eff_pa0_c[29:5]);
  wire         stb_match_word_c  = stb_valid_q && (stb_adr_q       == np_eff_pa0_c[29:3]);
  wire         stb_blk32_hit_c   = np_mem_is_ddr_c && stb_match_blk32_c;
  wire [7:0]   stb_fwd_mask_c    = (np_xl_done_c && np_mem_is_ddr_c && np_mem_cacheable_c && stb_match_word_c)
                                 ? stb_sel_q : 8'd0;
  wire [63:0]  stb_fwd_data_c    = stb_dat_q;
`else
  logic [3:0]  stb_match_blk32_c;
  logic [3:0]  stb_match_word_c;
  genvar gs_stb;
  generate
    for (gs_stb = 0; gs_stb < 4; gs_stb = gs_stb + 1) begin : g_stb_cmp
      assign stb_match_blk32_c[gs_stb] = stb_valid_q[gs_stb] && (stb_adr_q[gs_stb][26:2] == np_eff_pa0_c[29:5]);
      assign stb_match_word_c[gs_stb]  = stb_valid_q[gs_stb] && (stb_adr_q[gs_stb]       == np_eff_pa0_c[29:3]);
    end
  endgenerate

  // Order-Independent 1-LUT `stb_fwd_mask_c` + Flat Youngest-Wins `stb_fwd_data_c`
  // (Cuts ~6 ns off `mem_q.agu_addr -> stb_fwd_full_c -> mem_ld_fin_c -> AGU -> L0`!)
  logic [7:0]  stb_fwd_mask_c;
  logic [63:0] stb_fwd_data_c;
  wire         stb_blk32_hit_c = np_mem_is_ddr_c && (|stb_match_blk32_c);
  wire [1:0]   stb_s0_c = stb_head_q;
  wire [1:0]   stb_s1_c = stb_head_q + 2'd1;
  wire [1:0]   stb_s2_c = stb_head_q + 2'd2;
  wire [1:0]   stb_s3_c = stb_head_q + 2'd3;

  assign stb_fwd_mask_c = (np_xl_done_c && np_mem_is_ddr_c && np_mem_cacheable_c) ? (
                            (stb_match_word_c[0] ? stb_sel_q[0] : 8'd0) |
                            (stb_match_word_c[1] ? stb_sel_q[1] : 8'd0) |
                            (stb_match_word_c[2] ? stb_sel_q[2] : 8'd0) |
                            (stb_match_word_c[3] ? stb_sel_q[3] : 8'd0)
                          ) : 8'd0;

  always_comb begin : comb_stb_fwd
    logic h3_v, h2_v, h1_v;
    stb_fwd_data_c = 64'd0;
    for (int unsigned b = 0; b < 8; b = b + 1) begin
      h3_v = stb_match_word_c[stb_s3_c] && stb_sel_q[stb_s3_c][b];
      h2_v = stb_match_word_c[stb_s2_c] && stb_sel_q[stb_s2_c][b];
      h1_v = stb_match_word_c[stb_s1_c] && stb_sel_q[stb_s1_c][b];
      stb_fwd_data_c[b*8 +: 8] = h3_v ? stb_dat_q[stb_s3_c][b*8 +: 8]
                               : h2_v ? stb_dat_q[stb_s2_c][b*8 +: 8]
                               : h1_v ? stb_dat_q[stb_s1_c][b*8 +: 8]
                                      : stb_dat_q[stb_s0_c][b*8 +: 8];
    end
  end
`endif

  wire [7:0] ld_mask_c         = size_to_wstrb8(mem_q.mem_size, mem_q.agu_addr[2:0]);
  wire       stb_fwd_any_c     = |(stb_fwd_mask_c & ld_mask_c);
  wire       stb_fwd_full_c    = !mem_split_c && (&(~ld_mask_c | stb_fwd_mask_c));
  wire       stb_fwd_partial_c = !mem_split_c && stb_fwd_any_c && !stb_fwd_full_c;

  // =========================================================================
  // 3. UNMODIFIED Canonical `mosaic_tile_l0` Inside `u_lsu_1p5`
  //    Hybrid Mode (`ENABLE_DTCM_MODE = 1`): 2 KiB L0 Cache (Way 0) +
  //    2 KiB Deterministic Zero-Eviction Hard-DTCM (Way 1, `0x4003_F000`)!
  //    Maps onto the EXACT same 32 x `SP` BSRAMs (`+0` BSRAMs)!
  // =========================================================================
  logic        l0_en_prev_q;
  logic        l0_dtcm_en_prev_q;
`ifdef GOWIN_FPGA_FIT
  logic [31:0] hits_base_q, misses_base_q;
`else
  logic [31:0] hits_hi_q, misses_hi_q, invs_hi_q, scrubs_hi_q;
  logic        hits_msb_q, misses_msb_q, invs_msb_q, scrubs_msb_q;
  logic [63:0] hits_base_q, misses_base_q;
  logic [31:0] l0_fill_hits_q, l0_fill_overmiss_q;
`endif

  logic        l0_req_hit_w;
  logic [63:0] l0_req_rdata_q_w;
  logic [31:0] l0_hit_ctr_w, l0_miss_ctr_w, l0_inv_ctr_w, l0_scrub_ctr_w;
  logic        l0_dbg_scrub_pend_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        l0_req_fallback_w, l0_req_hit_way_w;
  logic [63:0] l0_req_data_w;
  logic        l0_req2_hit_w, l0_req2_fallback_w, l0_req2_hit_way_w;
  logic [63:0] l0_req2_data_w, l0_req2_rdata_q_w;
  logic        l0_fill_inst_w, l0_fill_rej_w, l0_fill2_inst_w, l0_fill2_rej_w;
  logic        l0_evict_valid_w, l0_evict_refused_w;
  logic [57:0] l0_evict_pa_line_w, l0_dbg_pa_line_w;
  logic [15:0] l0_evict_inst_gen_w, l0_dbg_line_inst_gen_w, l0_dbg_line_ver_w;
  logic [51:0] l0_evict_ppn_w;
  logic        l0_dbg_valid_w, l0_dbg_spec_w;
  logic [3:0]  l0_dbg_sector_valid_w;
  logic [63:0] l0_dbg_data_w0_w;
  logic [31:0] l0_fill_ctr_w, l0_fill_ref_ctr_w, l0_race_ctr_w, l0_evref_ctr_w;
  /* verilator lint_on UNUSEDSIGNAL */

  wire dmem_r_err_c = (dmem_rresp_i != 2'b00);
  wire dmem_b_err_c = (dmem_bresp_i != 2'b00);

  // Forward declarations for 1.0-LSU signals needed by L0 update/coherency
  typedef enum logic [2:0] {
    LSU_IDLE      = 3'd0,
    LSU_DMEM_WB   = 3'd1,
    LSU_AMO_RD    = 3'd2,
    LSU_AMO_CALC  = 3'd3,
    LSU_AMO_WR    = 3'd4,
    LSU_VMEM_PREP = 3'd5,
    LSU_VMEM_WB   = 3'd6
  } lsu_st_e;

  lsu_st_e     lsu_st_q;
  logic        lsu_ar_sent_q;
  logic        lsu_aw_sent_q;
  logic        lsu_w_sent_q;
  logic        g_rd_active_q;
  logic        g_ar_sent_q;

  logic        dmem_we_q, dmem_is_sc_q, dmem_split_q, dmem_i08_oob_q;
  logic [63:0] dmem_adr_q, dmem_wdat_q;
  logic [7:0]  dmem_sel_q;
  logic        vmem_we_q;
  logic [63:0] vmem_wb_adr_c, vmem_wb_wdat_c;
  logic [7:0]  vmem_wb_sel_c;
  logic        lsu_xl_done_c;
  logic [63:0] lsu_eff_pa0_c, lsu_eff_pa1_c, lsu_eff_pa_c;
  logic [1:0]  lsu_eff_pbmt_c;

`ifdef GOWIN_FPGA_FIT
  assign stb_can_coal_c  = 1'b0;
  assign stb_space_ok_c  = !stb_full_w;
`else
  // Same-64b-word Tail Write-Coalescing into youngest non-draining STB slot (`stb_cnt_q >= 2`)!
  wire stb_req_is_ddr_c  = in_npipe_i ? np_mem_is_ddr_c : is_ddr3_addr(lsu_eff_pa_c);
  assign stb_prev_tail_c = stb_tail_q - 2'd1;
  assign stb_req_adr_c   = in_npipe_i ? np_eff_pa0_c[29:3] : lsu_eff_pa_c[29:3];
  assign stb_can_coal_c  = (stb_cnt_q >= 3'd2) && stb_valid_q[stb_prev_tail_c] && stb_req_is_ddr_c &&
                           (stb_adr_q[stb_prev_tail_c] == stb_req_adr_c);
  assign stb_space_ok_c  = !stb_full_w;
`endif

  // Write-Through L0 Store Update-on-Hit (NPIPE direct from mem_q FFs; 1.0-LSU registered in l0_upd_1p0_v_q!)
  wire dmem_post_stb_c = (lsu_st_q == LSU_DMEM_WB) && !dmem_i08_oob_q && lsu_xl_done_c &&
                         !lsu_aw_sent_q && !lsu_w_sent_q && dmem_we_q && !dmem_split_q && !dmem_is_sc_q &&
                         (lsu_eff_pbmt_c == 2'b00) && is_ddr3_addr(lsu_eff_pa_c) && stb_space_ok_c;
  wire np_st_b_done_c  = np_mem_np_st_c && np_mem_aw_sent_q && np_mem_w_sent_q && dmem_bvalid_i && !dmem_b_err_c;
  wire lsu_wr_b_done_c = !in_npipe_i && !stb_wr_active_q && lsu_aw_sent_q && lsu_w_sent_q && dmem_bvalid_i && !dmem_b_err_c;

  logic        l0_upd_v_c;
  logic [63:0] l0_upd_pa_c;
  logic [63:0] l0_upd_dat_c;
  logic [7:0]  l0_upd_sel_c;

  always_comb begin : comb_l0_upd_store
    l0_upd_v_c   = 1'b0;
    l0_upd_pa_c  = 64'd0;
    l0_upd_dat_c = 64'd0;
    l0_upd_sel_c = 8'd0;

    if (np_mem_post_st_c && stb_space_ok_c) begin
      l0_upd_v_c   = 1'b1;
      l0_upd_pa_c  = {34'd1, np_eff_pa0_c[29:3], 3'b000};
      l0_upd_dat_c = mem_st_sh128_c[63:0];
      l0_upd_sel_c = mem_st_m16_c[7:0];
    end else if (np_st_b_done_c && np_mem_is_ddr_cur_c) begin
      l0_upd_v_c   = 1'b1;
      l0_upd_pa_c  = {34'd1, np_eff_pa_c[29:3], 3'b000};
      l0_upd_dat_c = np_split_hi_q ? mem_st_sh128_c[127:64] : mem_st_sh128_c[63:0];
      l0_upd_sel_c = np_split_hi_q ? mem_st_m16_c[15:8]     : mem_st_m16_c[7:0];
    end else if (l0_upd_1p0_v_q) begin
      l0_upd_v_c   = 1'b1;
      l0_upd_pa_c  = {34'd1, l0_upd_1p0_adr_q, 3'b000};
      l0_upd_dat_c = l0_upd_1p0_dat_q;
      l0_upd_sel_c = l0_upd_1p0_sel_q;
    end
  end

  wire l0_inv_all_c      = l0_flash_inv_i || stb_b_err_pulse_q || (l0_en_prev_q && !l0_en_i) || (l0_dtcm_en_prev_q && !l0_dtcm_en_i);
  wire l0_fill_dom_ok_c  = (l0_fill_dom_q == l0_domain_id_i);
  wire [511:0] l0_fill_dat_c = {l0_fill_dat256_q, l0_fill_dat256_q};
  wire ex_dtcm_blk_c     = !l0_dtcm_en_i && is_dtcm_addr(ex_l0_req_pa_i);
  wire mem_dtcm_blk_c    = !l0_dtcm_en_i && is_dtcm_addr(np_eff_pa0_c);
  wire stb_b_err_now_c   = stb_wr_active_q && stb_aw_sent_q && stb_w_sent_q && dmem_bvalid_i && dmem_b_err_c;

  // Registered 1-Cycle 32B Half-Line Sector Fill Capture on AXI4 RVALID (NEVER on fault or Svpbmt NC/IO!)
  wire l0_fill_cap_c = np_mem_ld_go_c && !mem_split_c && np_mem_is_ddr_c && np_mem_cacheable_c &&
                       l0_en_i && !mem_dtcm_blk_c &&
                       np_mem_ar_sent_q && dmem_rvalid_i && !dmem_r_err_c && dmem_fill256_valid_i;

  // v5.6 Write-DMA Snoop vs. L0 Fill-Buffer Race Guard:
  //   * `l0_snp_c`        : accepted snoop pulse inside the SLV0 (`0x4000_0000+`) window
  //   * poison            : ANY snoop while this NPIPE read is in flight (AR accepted, R
  //                         not yet returned) poisons its 32B sector capture (data may
  //                         pre-date the DMA commit -> never enters the fill buffer)
  //   * `l0_fill_cap_ok_c`: same-cycle snoop OR poisoned read -> no capture (payload FFs
  //                         and `l0_fill_pend_q` keep their previous, consistent value)
  //   * pending fill whose `l0_fill_pa24_q` matches the snoop line is squashed
  //     (guard `snp_kill_c`); same-cycle fill-vs-snoop install is refused inside
  //     canonical `mosaic_tile_l0` (`inv_any_fill_c`).
  //   All state lives in `mcu_l0_snoop_fill_guard` (formally proven in
  //   verify/formal_v56_snoop/ together with canonical `mosaic_tile_l0`).
  logic l0_fill_cap_ok_c;
  wire  l0_snp_c           = snoop_inv_i && is_ddr3_addr(snoop_inv_pa_i);
  wire  l0_mem_snp_haz_c   = l0_snp_c && (snoop_inv_pa_i[29:6] == np_eff_pa0_c[29:6]);
  wire  l0_rd_ar_hs_c      = dmem_arvalid_o && dmem_arready_i;

`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: keep 32B L0 sector fills live, bypass pending fill-buffer forwarding (-256b mux + 2x 32b PMUs!)
  wire mem_l0_fill_hit_c = 1'b0;
`else
  // 0-Stall Pending 32B Fill-Buffer Hit (forwards same-sector loads while fill waits to commit!)
  wire mem_l0_fill_hit_c = np_mem_ld_go_c && !mem_split_c && np_mem_is_ddr_c && np_mem_cacheable_c &&
                           l0_en_i && !mem_dtcm_blk_c &&
                           !(mem_q.l0_probed && mem_q.l0_hit) &&
                           l0_fill_pend_q && l0_fill_dom_ok_c && !l0_inv_all_c && !stb_b_err_now_c &&
                           !l0_mem_snp_haz_c &&
                           !stb_fwd_any_c && !np_mem_ar_sent_q &&
                           (np_eff_pa0_c[29:6] == l0_fill_pa24_q) &&
                           (np_eff_pa0_c[5] ? l0_fill_sm_q[2] : l0_fill_sm_q[0]);
`endif

  // Dual-Chance Tightly-Coupled L0 Lookup with Priority OVER Deferred Sector Fill!
  //   1. Store Update (`l0_upd_v_c`) > EX/MEM L0 Lookup (`l0_mux_req_v_c`) > Deferred Fill (`l0_fill_fire_c`).
  //   2. `l0_fill_fire_c` uses pure-FF `ex_l0_likely_i` / `mem_l0_block_fill_c` so `fill_valid_i`
  //      never inherits EX AGU/RF delay while provably remaining 100% mutually exclusive with lookups!
  //   3. `l0_mux_pa_c` / `l0_mux_sz_c` select on early `mem_l0_fb_probe_c` so `np_raw_agu_c`
  //      reaches `u_canonical_tile_l0` in parallel with the 34-bit DDR3 range check!
  wire l0_1rw_free_c      = l0_en_i && !l0_inv_all_c && !l0_upd_v_c;
  wire mem_l0_fb_probe_c  = np_mem_ld_go_c && !mem_split_c && np_mem_is_ddr_c && np_mem_cacheable_c &&
                            !mem_dtcm_blk_c && !mem_q.l0_probed &&
                            !stb_fwd_full_c && !mem_l0_fill_hit_c && l0_1rw_free_c &&
                            !np_mem_miss_q && !np_mem_ar_sent_q;
  wire ex_l0_can_launch_c = !d_xl_en_c && ex_l0_req_v_i && !ex_dtcm_blk_c && l0_1rw_free_c && !mem_l0_fb_probe_c;
  wire l0_mux_req_v_c     = ex_l0_can_launch_c || mem_l0_fb_probe_c;
  wire ex_l0_block_fill_c = !d_xl_en_c && ex_l0_likely_i && (!np_mem_ar_sent_q || dmem_rvalid_i);
  wire mem_l0_block_fill_c = np_mem_ld_go_c && np_mem_is_ddr_c && np_mem_cacheable_c &&
                             !mem_q.l0_probed && !np_mem_miss_q && !np_mem_ar_sent_q;
  wire l0_fill_fire_c     = l0_fill_pend_q && l0_fill_dom_ok_c && l0_en_i && !l0_inv_all_c && !stb_b_err_now_c &&
                            !l0_upd_v_c && !ex_l0_block_fill_c && !mem_l0_block_fill_c;

  // v5.6 Snoop-vs-Fill-Buffer guard (owns l0_fill_pend_q / l0_fill_pa24_q state)
  mcu_l0_snoop_fill_guard u_l0_snoop_guard (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .kill_all_i   (l0_inv_all_c || !l0_en_i),
      .cap_i        (l0_fill_cap_c),
      .cap_line_i   (np_eff_pa0_c[29:6]),
      .drop_i       (!l0_fill_dom_ok_c || (l0_upd_v_c && (l0_upd_pa_c[29:6] == l0_fill_pa24_q))),
      .fire_i       (l0_fill_fire_c),
      .snoop_i      (l0_snp_c),
      .snoop_line_i (snoop_inv_pa_i[29:6]),
      .rd_out_i     (np_mem_ar_sent_q),
      .rd_ar_hs_i   (l0_rd_ar_hs_c),
      .rd_rvalid_i  (dmem_rvalid_i),
      .cap_ok_o     (l0_fill_cap_ok_c),
      .pend_o       (l0_fill_pend_q),
      .line_o       (l0_fill_pa24_q)
  );
  wire [63:0] l0_mux_pa_c = mem_l0_fb_probe_c ? {34'd1, np_eff_pa0_c[29:0]} : ex_l0_req_pa_i;
  wire [1:0]  l0_mux_sz_c = mem_l0_fb_probe_c ? mem_q.mem_size[1:0]         : ex_l0_req_sz_i;

  assign ex_l0_launched_o = ex_l0_can_launch_c;
  assign ex_l0_hit_o      = l0_req_hit_w;

  // Coherent pure-FF L0 hit ready (write-through l0_upd_v_c keeps resident L0 lines coherent!)
  wire mem_l0_hit_ready_c = np_mem_ld_go_c && !mem_split_c && np_mem_is_ddr_c && np_mem_cacheable_c &&
                            l0_en_i && !mem_dtcm_blk_c &&
                            !l0_inv_all_c && !stb_b_err_now_c && !l0_mem_snp_haz_c &&
                            mem_q.l0_probed && mem_q.l0_hit && !np_mem_miss_q;
  (* syn_maxfan = 32 *) wire [3:0] l0_dom_c = l0_domain_id_i;

  mosaic_tile_l0 #(
      .SETS                (16),
      .WAYS                (4),
      .LINES_PER_PAGE      (1),
      .BANKED_EN           (1'b1),
      .SYNC_DATA_RD        (1'b1),
      .NUM_BANKS           (2),
      .ENABLE_DTCM_MODE    (1'b1),
      .DTCM_WAYS           (2),
      .DTCM_BASE_PA        (L0_DTCM_BASE_PA),
      .USE_ICS55_HARD_SRAM (1'b1)
  ) u_canonical_tile_l0 (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .page_mode_i           (1'b0),
      .st_upd_en_i           (1'b1),

      // Lookup port 0 (Tightly-Coupled EX Fast Launch + MEM Fallback Probe!)
      .req_valid_i           (l0_mux_req_v_c),
      .req_pa_i              (l0_mux_pa_c),
      .req_size_i            (l0_mux_sz_c),
      .req_line_inst_gen_i   (16'd0),
      .req_line_ver_i        (16'd0),
      .req_perm_gen_i        (16'd0),
      .req_asid_i            ({12'd0, l0_dom_c}),
      .req_owner_gen_i       ({12'd0, l0_dom_c}),
      .req_hart_id_i         (2'd0),
      .req_priv_i            (2'd0),
      .req_virt_i            (1'b0),
      .req_vmid_i            (14'd0),
      .req_pin_i             (1'b0),
      .req_hit_o             (l0_req_hit_w),
      .req_fallback_o        (l0_req_fallback_w),
      .req_data_o            (l0_req_data_w),
      .req_rdata_q_o         (l0_req_rdata_q_w),
      .req_hit_way_o         (l0_req_hit_way_w),

      // Lookup port 1 (unused)
      .req2_valid_i          (1'b0),
      .req2_pa_i             (64'd0),
      .req2_size_i           (2'd0),
      .req2_line_inst_gen_i  (16'd0),
      .req2_line_ver_i       (16'd0),
      .req2_perm_gen_i       (16'd0),
      .req2_asid_i           (16'd0),
      .req2_owner_gen_i      (16'd0),
      .req2_hart_id_i        (2'd0),
      .req2_priv_i           (2'd0),
      .req2_virt_i           (1'b0),
      .req2_vmid_i           (14'd0),
      .req2_hit_o            (l0_req2_hit_w),
      .req2_fallback_o       (l0_req2_fallback_w),
      .req2_data_o           (l0_req2_data_w),
      .req2_rdata_q_o        (l0_req2_rdata_q_w),
      .req2_hit_way_o        (l0_req2_hit_way_w),

      // Wide 256-Bit Direct Half-Line Sector Fill from Registered L2/DDR3 Fill Buffer!
      .fill_valid_i          (l0_fill_fire_c),
      .fill_clean_ok_i       (1'b1),
      .fill_conf_i           (2'd3),
      .fill_pa_i             ({34'd1, l0_fill_pa24_q, 6'd0}),
      .fill_sector_mask_i    (l0_fill_sm_q),
      .fill_data_i           (l0_fill_dat_c),
      .fill_line_inst_gen_i  (16'd0),
      .fill_line_ver_i       (16'd0),
      .fill_perm_gen_i       (16'd0),
      .fill_asid_i           ({12'd0, l0_dom_c}),
      .fill_owner_gen_i      ({12'd0, l0_dom_c}),
      .fill_hart_id_i        (2'd0),
      .fill_priv_i           (2'd0),
      .fill_virt_i           (1'b0),
      .fill_vmid_i           (14'd0),
      .fill_spec_i           (1'b0),
      .fill_installed_o      (l0_fill_inst_w),
      .fill_rejected_o       (l0_fill_rej_w),
      .evict_valid_o         (l0_evict_valid_w),
      .evict_pa_line_o       (l0_evict_pa_line_w),
      .evict_inst_gen_o      (l0_evict_inst_gen_w),
      .evict_ppn_o           (l0_evict_ppn_w),
      .evict_refused_o       (l0_evict_refused_w),

      // Fill port 1 (unused)
      .fill2_valid_i         (1'b0),
      .fill2_clean_ok_i      (1'b0),
      .fill2_conf_i          (2'd0),
      .fill2_pa_i            (64'd0),
      .fill2_sector_mask_i   (4'd0),
      .fill2_data_i          (512'd0),
      .fill2_line_inst_gen_i (16'd0),
      .fill2_line_ver_i      (16'd0),
      .fill2_perm_gen_i      (16'd0),
      .fill2_asid_i          (16'd0),
      .fill2_owner_gen_i     (16'd0),
      .fill2_hart_id_i       (2'd0),
      .fill2_priv_i          (2'd0),
      .fill2_virt_i          (1'b0),
      .fill2_vmid_i          (14'd0),
      .fill2_spec_i          (1'b0),
      .fill2_installed_o     (l0_fill2_inst_w),
      .fill2_rejected_o      (l0_fill2_rej_w),

      // Store update-on-hit + context/all flash-invalidate
      .inv_store_i           (1'b0),
      .inv_store_pa_i        (64'd0),
      .upd_store_i           (l0_upd_v_c),
      .upd_store_pa_i        (l0_upd_pa_c),
      .upd_store_wdata_i     (l0_upd_dat_c),
      .upd_store_wstrb_i     (l0_upd_sel_c),
      .inv_amo_i             (1'b0),
      .inv_amo_pa_i          (64'd0),
      .inv_snoop_i           (l0_snp_c),
      .inv_snoop_pa_i        (snoop_inv_pa_i),
      .inv_cmo_i             (1'b0),
      .inv_cmo_pa_i          (64'd0),
      .inv_l1_evict_i        (1'b0),
      .inv_l1_evict_pa_i     (64'd0),
      .inv_page_i            (1'b0),
      .inv_page_ppn_i        (52'd0),
      .inv_context_i         (l0_flash_inv_i || stb_bus_err_q),
      .inv_context_by_asid_i (1'b0),
      .inv_context_asid_i    (16'd0),
      .inv_all_i             (l0_inv_all_c),
      .spec_squash_i         (1'b0),

      // Debug & hardware counters
      .dbg_set_i             (4'd0),
      .dbg_way_i             (1'b0),
      .dbg_set_hi_i          (2'd0),
      .dbg_way_hi_i          (1'b0),
      .dbg_valid_o           (l0_dbg_valid_w),
      .dbg_pa_line_o         (l0_dbg_pa_line_w),
      .dbg_sector_valid_o    (l0_dbg_sector_valid_w),
      .dbg_line_inst_gen_o   (l0_dbg_line_inst_gen_w),
      .dbg_line_ver_o        (l0_dbg_line_ver_w),
      .dbg_data_w0_o         (l0_dbg_data_w0_w),
      .dbg_spec_o            (l0_dbg_spec_w),
      .dbg_scrub_pend_o      (l0_dbg_scrub_pend_w),
      .hit_ctr_o             (l0_hit_ctr_w),
      .miss_ctr_o            (l0_miss_ctr_w),
      .fill_ctr_o            (l0_fill_ctr_w),
      .fill_refused_ctr_o    (l0_fill_ref_ctr_w),
      .inv_ctr_o             (l0_inv_ctr_w),
      .race_refuse_ctr_o     (l0_race_ctr_w),
      .scrub_ctr_o           (l0_scrub_ctr_w),
      .evict_refused_ctr_o   (l0_evref_ctr_w),
      .mbist_en_i            (mbist_en_i),
      .mbist_we_i            (mbist_we_i),
      .mbist_sel_i           (mbist_sel_i),
      .mbist_addr_i          (mbist_addr_i),
      .mbist_din_i           (mbist_din_i),
      .mbist_dout_o          (mbist_dout_o)
  );

`ifdef GOWIN_FPGA_FIT
  wire [31:0] raw_l0_hits_c    = l0_hit_ctr_w;
  wire [31:0] raw_l0_misses_c  = l0_miss_ctr_w;
  assign l0_pmu_hits_o   = {32'd0, raw_l0_hits_c - hits_base_q};
  assign l0_pmu_misses_o = {32'd0, raw_l0_misses_c - misses_base_q};
  assign l0_pmu_invs_o   = {32'd0, l0_inv_ctr_w};
  assign l0_pmu_scrubs_o = {32'd0, l0_scrub_ctr_w};
`else
  wire [63:0] raw_l0_hits_c    = {hits_hi_q,   l0_hit_ctr_w};
  wire [63:0] raw_l0_misses_c  = {misses_hi_q, l0_miss_ctr_w};
  wire [63:0] base_l0_misses_c = raw_l0_misses_c - misses_base_q;
  assign l0_pmu_hits_o   = (raw_l0_hits_c - hits_base_q) + {32'd0, l0_fill_hits_q};
  assign l0_pmu_misses_o = (base_l0_misses_c >= {32'd0, l0_fill_overmiss_q})
                           ? (base_l0_misses_c - {32'd0, l0_fill_overmiss_q}) : 64'd0;
  assign l0_pmu_invs_o   = {invs_hi_q,   l0_inv_ctr_w};
  assign l0_pmu_scrubs_o = {scrubs_hi_q, l0_scrub_ctr_w};
`endif
  assign l0_scrub_busy_o = l0_dbg_scrub_pend_w;

  // =========================================================================
  // 4. NPIPE MEM / WB Completion & 1-Cycle Registered L0 Output Mux
  // =========================================================================
  // When must an NPIPE load issue an AXI4 AR read?
  //   * Aligned DDR3 load with L0 enabled: after Cycle-0 miss (`np_mem_miss_q`) & `!stb_blk32_hit_c`
  //   * Aligned DDR3 load with L0 disabled: immediately when `!stb_fwd_full_c && !stb_fwd_partial_c && !stb_blk32_hit_c`
  //   * XIP (.rodata) / BRAM (.data/.bss) load: IMMEDIATELY over split-channel AXI4 Smart Hub (disjoint from DDR3 STB!)
  //   * MMIO load or DDR3 split load: when `stb_empty_w && !stb_wr_active_q`
  wire mem_l0_known_miss_c = np_mem_miss_q || (mem_q.l0_probed && (!mem_q.l0_hit || stb_fwd_partial_c));
  wire np_mem_need_ar_c = np_mem_ld_go_c && !mem_l0_hit_ready_c && !mem_l0_fill_hit_c && !stb_fwd_full_c && !g_rd_active_q &&
                          !ptw_ar_sent_q && !ptw_rd_valid_i &&
                          (g_st_q != G_AR) && (g_st_q != G_R) &&
                          (!np_mem_cacheable_c ? (stb_empty_w && !stb_wr_active_q)
                          : np_mem_is_fast_ro_c ? 1'b1
                          : (mem_split_c ? (stb_empty_w && !stb_wr_active_q)
                          : (np_mem_is_ddr_c ? ((!l0_en_i || mem_dtcm_blk_c || mem_l0_known_miss_c) && !stb_fwd_partial_c && !stb_blk32_hit_c)
                                             : (stb_empty_w && !stb_wr_active_q))));

  // [A0-P1-03] / v5.5: 2-beat unaligned split-store atomic target pre-check (on translated PAs!)
  wire [1:0]  np_sp_bad_c           = {!is_pa_wr_ok(np_eff_pa1_c), !is_pa_wr_ok(np_eff_pa0_c)};
  wire        np_split_st_pre_err_c = np_mem_np_st_c && mem_split_c && !np_split_hi_q &&
                                      !np_mem_aw_sent_q && !np_mem_w_sent_q && (|np_sp_bad_c);

  wire np_mem_need_aw_c = np_mem_np_st_c && !np_split_st_pre_err_c && stb_empty_w && !stb_wr_active_q;

  wire np_mem_rd_err_c  = (np_mem_ld_c && (np_xl_rsp_err_c || np_bare_pmp_err_c || np_udtlb_pmp_err_c)) ||
                          (np_mem_ld_go_c && np_mem_ar_sent_q && dmem_rvalid_i && dmem_r_err_c);
  wire np_mem_wr_err_c  = (in_npipe_i && mem_q.valid && mem_q.is_store && (np_xl_rsp_err_c || np_bare_pmp_err_c || np_udtlb_pmp_err_c)) ||
                          np_split_st_pre_err_c ||
                          (np_mem_np_st_c && np_mem_aw_sent_q && np_mem_w_sent_q && dmem_bvalid_i && dmem_b_err_c);
  wire np_mem_err_c     = np_mem_rd_err_c || np_mem_wr_err_c;
`ifdef GOWIN_FPGA_FIT
  wire mem_swap_err_q   = 1'b0;
  wire mem_swap_err_c   = 1'b0;
`else
  logic mem_swap_err_q;
  wire mem_swap_err_c   = in_npipe_i && np_mem_err_c && mem_q.p0_is_younger_swap && mem_q.p1_valid;
`endif

  // Zero-extra-stall MEM load completion straight into wb_q.data (no EX load-bypass path!)
  wire np_mem_rd_done_c = np_mem_ld_go_c && (
                            mem_l0_hit_ready_c ||
                            mem_l0_fill_hit_c ||
                            (stb_fwd_full_c && !np_mem_ar_sent_q) ||
                            (np_mem_ar_sent_q && dmem_rvalid_i && !dmem_r_err_c && (!mem_split_c || np_split_hi_q))
                          );
  wire np_mem_wr_done_c = (np_mem_post_st_c && stb_space_ok_c) ||
                          (np_mem_np_st_c && np_mem_aw_sent_q && np_mem_w_sent_q && dmem_bvalid_i && !dmem_b_err_c &&
                           (!mem_split_c || np_split_hi_q));

  wire np_mem_done_c    = !mem_q.valid || (!mem_q.is_load && !mem_q.is_store) ||
                          np_mem_rd_done_c || np_mem_wr_done_c;
  (* syn_maxfan = 64 *) wire np_stall_mem_c = (in_npipe_i && mem_q.valid && !np_mem_done_c) ||
                                              mem_swap_err_c || mem_swap_err_q;

`ifdef GOWIN_FPGA_FIT
  wire [63:0]  np_ld_word64_c   = stb_fwd_full_c ? stb_fwd_data_c : dmem_rdata_i;
  wire [119:0] np_ld_cat120_c   = np_split_hi_q ? {dmem_rdata_i[55:0], np_split_lo_q}
                                                : {56'd0, np_ld_word64_c};
  logic [63:0] shared_ld_raw64_c;
  logic [63:0] shared_ld_pre_ext_c;
  logic [63:0] shared_ld_ext_c;
  wire  [63:0] mem_ld_fin_c     = (mem_q.from_guest && mem_q.zext32) ? {32'd0, shared_ld_ext_c[31:0]} : shared_ld_ext_c;
`else
  // Synchronous L0 Data in MEM (`l0_req_rdata_q_w` is already byte-shifted inside `mosaic_tile_l0`!)
  wire [63:0] mem_l0_ext_raw_c = load_extend(l0_req_rdata_q_w, mem_q.mem_size, mem_q.mem_signed);
  wire [63:0] mem_l0_ext_c     = (mem_q.from_guest && mem_q.zext32) ? {32'd0, mem_l0_ext_raw_c[31:0]} : mem_l0_ext_raw_c;

  // Combine aligned, pending fill-buffer, or 2-beat unaligned load data via ONE shared 120->64b shifter!
  wire [63:0]  l0_fill_word64_c = l0_fill_dat256_q[{np_eff_pa0_c[4:3], 6'd0} +: 64];
  wire [63:0]  np_ld_word64_c   = stb_fwd_full_c    ? stb_fwd_data_c
                                : mem_l0_fill_hit_c ? l0_fill_word64_c
                                                    : dmem_rdata_i;
  wire [119:0] np_ld_cat120_c   = np_split_hi_q ? {dmem_rdata_i[55:0], np_split_lo_q}
                                                : {56'd0, np_ld_word64_c};
  logic [63:0] shared_ld_raw64_c;
  logic [63:0] shared_ld_ext_c;
  wire  [63:0] np_ld_ext_c      = shared_ld_ext_c;
  wire  [63:0] np_ld_fin_c      = (mem_q.from_guest && mem_q.zext32) ? {32'd0, np_ld_ext_c[31:0]} : np_ld_ext_c;
  wire  [63:0] mem_ld_fin_c     = mem_l0_hit_ready_c ? mem_l0_ext_c : np_ld_fin_c;
`endif

  assign np_stall_mem_o          = np_stall_mem_c;
  assign mem_v_o                 = mem_q.valid;
  assign mem_pc_o                = mem_q.pc;
  assign mem_reg_wr_o            = mem_q.reg_write;
  assign mem_is_load_o           = mem_q.is_load;
  assign mem_is_mul_o            = mem_q.is_mul;
  assign mem_rd_bank_o           = mem_q.rd_bank;
  assign mem_rd_o                = mem_q.rd;
  assign mem_alu_res_o           = mem_q.alu_res;
  assign mem_fwd_data_o          = mem_q.is_load ? mem_ld_fin_c : mem_q.alu_res;
  // Fast upper-32b zero check for EX->L0 AGU fast-path (skips 32-fanout sign-extension tree!)
`ifdef GOWIN_FPGA_FIT
  assign mem_ld_hi0_o = (mem_q.from_guest && mem_q.zext32) ? 1'b1
                      : (mem_q.mem_size == 3'd3)           ? (shared_ld_pre_ext_c[63:32] == 32'd0)
                      : !mem_q.mem_signed                  ? 1'b1
                      : (mem_q.mem_size == 3'd2)           ? !shared_ld_pre_ext_c[31]
                      : (mem_q.mem_size == 3'd1)           ? !shared_ld_pre_ext_c[15]
                                                           : !shared_ld_pre_ext_c[7];
`else
  wire mem_l0_hi0_c = (mem_q.from_guest && mem_q.zext32) ? 1'b1
                    : (mem_q.mem_size == 3'd3)           ? (l0_req_rdata_q_w[63:32] == 32'd0)
                    : !mem_q.mem_signed                  ? 1'b1
                    : (mem_q.mem_size == 3'd2)           ? !l0_req_rdata_q_w[31]
                    : (mem_q.mem_size == 3'd1)           ? !l0_req_rdata_q_w[15]
                                                         : !l0_req_rdata_q_w[7];
  wire np_ld_hi0_c  = (mem_q.from_guest && mem_q.zext32) ? 1'b1
                    : (mem_q.mem_size == 3'd3)           ? (shared_ld_raw64_c[63:32] == 32'd0)
                    : !mem_q.mem_signed                  ? 1'b1
                    : (mem_q.mem_size == 3'd2)           ? !shared_ld_raw64_c[31]
                    : (mem_q.mem_size == 3'd1)           ? !shared_ld_raw64_c[15]
                                                         : !shared_ld_raw64_c[7];
  assign mem_ld_hi0_o            = mem_l0_hit_ready_c ? mem_l0_hi0_c : np_ld_hi0_c;
`endif
`ifdef GOWIN_FPGA_FIT
  assign mem_p1_v_o              = 1'b0;
  assign mem_p1_reg_wr_o         = 1'b0;
  assign mem_p1_rd_bank_o        = 4'd0;
  assign mem_p1_rd_o             = 5'd0;
  assign mem_p1_data_o           = 64'd0;
`else
  assign mem_p1_v_o              = mem_q.valid && mem_q.p1_valid;
  assign mem_p1_reg_wr_o         = mem_q.p1_reg_write;
  assign mem_p1_rd_bank_o        = mem_q.p1_rd_bank;
  assign mem_p1_rd_o             = mem_q.p1_rd;
  assign mem_p1_data_o           = mem_q.p1_alu_res;
`endif

  always_comb begin : comb_mem_tos_busy
    mem_tos_busy_mask_o = 8'd0;
    if (mem_q.valid && mem_q.from_guest && mem_q.reg_write && (mem_q.is_load || mem_q.is_mul) &&
        (mem_q.rd_bank == 4'd1) && (mem_q.rd[4:3] == 2'b10)) begin
      mem_tos_busy_mask_o[mem_q.rd[2:0]] = 1'b1;
    end
  end

  assign wb_v_o                  = wb_v_q;
  assign wb_reg_wr_o             = wb_reg_wr_q;
  assign wb_is_fp_ld_o           = wb_is_fp_ld_q;
  assign wb_fp_is_h_o            = wb_fp_is_h_q;
  assign wb_rd_bank_o            = wb_rd_bank_q;
  assign wb_rd_o                 = wb_rd_q;
  assign wb_data_o               = wb_data_q;
  assign wb_from_guest_o         = wb_from_guest_q;
  assign wb_guest_commit_o       = wb_guest_commit_q;
  assign wb_guest_commit2_o      = wb_guest_commit2_q;
  assign wb_guest_commit3_o      = wb_guest_commit3_q;
  assign wb_guest_extra_ret_o    = wb_guest_extra_ret_q;
  // Pure-FF Pipe Capture for Streamed Chimera-FE Ops (`MEM` for ALU ops, `WB` for loads!)
  wire mem_cap_hit_c = in_npipe_i && mem_q.valid && !mem_q.is_load && !mem_q.is_mul && (mem_q.cap_kind != 2'd0);
  wire wb_cap_hit_c  = in_npipe_i && wb_v_q && (wb_cap_kind_q != 2'd0);
  assign pipe_cap_v_o            = mem_cap_hit_c || wb_cap_hit_c;
  assign pipe_cap_kind_o         = wb_cap_hit_c ? wb_cap_kind_q : mem_q.cap_kind;
  assign pipe_cap_data_o         = wb_cap_hit_c ? wb_data_q     : mem_q.alu_res;
`ifdef GOWIN_FPGA_FIT
  assign wb_p1_v_o               = 1'b0;
  assign wb_p1_reg_wr_o          = 1'b0;
  assign wb_p1_rd_bank_o         = 4'd0;
  assign wb_p1_rd_o              = 5'd0;
  assign wb_p1_data_o            = 64'd0;
  assign wb_p1_guest_commit_o    = 1'b0;
  assign wb_p1_guest_extra_ret_o = 2'd0;
`else
  assign wb_p1_v_o               = wb_p1_v_q;
  assign wb_p1_reg_wr_o          = wb_p1_reg_wr_q;
  assign wb_p1_rd_bank_o         = wb_p1_rd_bank_q;
  assign wb_p1_rd_o              = wb_p1_rd_q;
  assign wb_p1_data_o            = wb_p1_data_q;
  assign wb_p1_guest_commit_o    = wb_p1_guest_commit_q;
  assign wb_p1_guest_extra_ret_o = wb_p1_guest_extra_ret_q;
`endif
`ifdef GOWIN_FPGA_FIT
  assign np_mem_err_o            = np_mem_err_c;
`else
  assign np_mem_err_o            = (np_mem_err_c && !(mem_q.p0_is_younger_swap && mem_q.p1_valid)) || mem_swap_err_q;
`endif
  assign np_mem_err_we_o         = mem_q.is_store;
  assign np_mem_err_from_guest_o = mem_q.from_guest;
  assign np_mem_err_pc_o         = mem_q.pc;
  // [A0-P1-03] / v5.5: Exact VA & cause (`5/7/13/15`) for Sv39, PMP, split pre-check, or AXI bus fault!
  wire [3:0]  np_err_cause_live_c = np_xl_rsp_err_c ? dmmu_rsp_cause_i : (mem_q.is_store ? 4'd7 : 4'd5);
  wire [63:0] np_err_tval_live_c  = np_xl_rsp_err_c   ? dmmu_rsp_tval_i
                                  : (np_bare_pmp_err_c || np_udtlb_pmp_err_c) ? mem_q.agu_addr
                                  : ((np_split_hi_q || (np_split_st_pre_err_c && !np_sp_bad_c[0]))
                                     ? np_agu_p8_c : mem_q.agu_addr);
`ifdef GOWIN_FPGA_FIT
  assign np_mem_err_adr_o        = np_err_tval_live_c;
  assign np_mem_err_cause_o      = np_err_cause_live_c;
`else
  assign np_mem_err_adr_o        = mem_swap_err_q ? mem_swap_err_tval_q  : np_err_tval_live_c;
  assign np_mem_err_cause_o      = mem_swap_err_q ? mem_swap_err_cause_q : np_err_cause_live_c;
`endif

  // =========================================================================
  // 5. Primary 1.0-LSU (Unaligned / LR-SC / AMO / VMEM)
  // =========================================================================
  // [A0-P0-04] & [P0-CORE-SC-FAULT]: Physical-address {pa[63:2], is_dword} reservation + M3 snoop poison!
  logic        rsv_valid_q;
  logic [61:0] rsv_addr_q;
  logic        rsv_is_dword_q;
  logic        lr_snp_poison_q;
  assign rsv_valid_o    = rsv_valid_q;
  assign rsv_addr_o     = rsv_addr_q;
  assign rsv_is_dword_o = rsv_is_dword_q;

  logic [63:0] dmem_wdat_hi_q;
  logic [7:0]  dmem_sel_hi_q;
  logic [2:0]  dmem_size_q;
  logic        dmem_signed_q;
  logic [3:0]  dmem_rd_bank_q;
  logic [4:0]  dmem_rd_q;
  logic        dmem_zext32_q;
  logic        dmem_is_lr_q;
  logic        dmem_hi_beat_q;
  logic [2:0]  dmem_orig_off_q;
  logic [63:0] dmem_lo_q;
  logic [63:0] dmem_i08_tval_q;

  mosaic_pkg::amo_op_e amo_op_q;
  logic        amo_is_cas_q, amo_is_casq_q, amo_cas_lat_q, amo_cas_lo_eq_q, amo_casq_wb2_q;
  logic [63:0] amo_cas_exp_q, amo_operand_q;

  // Mutually-exclusive 1.0-LSU VMEM shares 5x 64-bit regs with Scalar/AMO (-320 FFs, -400+ LUTs!):
  //   dmem_adr_q (vmem_addr), dmem_wdat_hi_q (vmem_addr_hi), amo_operand_q (vmem_stride),
  //   dmem_lo_q (vmem_sublo / amo_old_win), amo_cas_exp_q (vmem_guest_eff)
  logic        vmem_fast128_q, vmem_from_guest_q, vmem_mask_en_q;
  logic [1:0]  vmem_eew_q;
  logic [4:0]  vmem_vreg_q;
  logic [4:0]  vmem_idx_q, vmem_cnt_q, vmem_start_q;
  logic        vmem_subhi_q;
  logic [127:0] vmem_buf_q;
  logic [31:0] vmem_guest_off_q;
  logic        vmem_guest_wrap_q, vmem_guest_chk2_q;

  logic [63:0] amo_new_win_w;
  logic        amo_cas_no_wr_w;
  mcu_amo_alu u_amo_alu (
      .op_i        (amo_op_q),
      .size_i      (dmem_size_q),
      .lane_i      (dmem_adr_q[2:0]),
      .old_win_i   ((amo_is_casq_q && dmem_hi_beat_q) ? dmem_wdat_hi_q : dmem_lo_q),
      .operand_i   (amo_operand_q),
      .new_win_o   (amo_new_win_w),
      .cas_en_i    (amo_is_cas_q),
      .cas_exp_i   (amo_cas_exp_q),
      .cas_no_wr_o (amo_cas_no_wr_w)
  );

  assign amo_rd_re_o   = ((lsu_st_q == LSU_AMO_RD) && !lsu_ar_sent_q) ||
                         ((lsu_st_q == LSU_AMO_WR) && amo_is_casq_q && !dmem_hi_beat_q);
  assign amo_rd_idx_o  = dmem_hi_beat_q ? ((dmem_rd_q == 5'd0) ? 5'd0 : (dmem_rd_q | 5'd1)) : dmem_rd_q;

  // Unified Shared 120->64b Read Shifter + Load-Extend across mutually-exclusive NPIPE (`in_npipe_i`)
  // and 1.0-LSU (`LSU_DMEM_WB`, `LSU_VMEM_WB`, `LSU_AMO_CALC`, `LSU_AMO_WR`) — eliminates duplicate shifter!
  wire [119:0] dmem_cat120_c   = ((lsu_st_q == LSU_AMO_WR) || (lsu_st_q == LSU_AMO_CALC))
                               ? {56'd0, dmem_lo_q}
                               : (((lsu_st_q == LSU_VMEM_WB) ? vmem_subhi_q : dmem_hi_beat_q)
                                  ? {dmem_rdata_i[55:0], dmem_lo_q}
                                  : {56'd0, dmem_rdata_i});
  wire [2:0]   dmem_sh_off_c   = ((lsu_st_q == LSU_DMEM_WB) && dmem_hi_beat_q)
                               ? dmem_orig_off_q : dmem_adr_q[2:0];
  wire [119:0] shared_cat120_c = in_npipe_i ? np_ld_cat120_c    : dmem_cat120_c;
  wire [2:0]   shared_sh_off_c = in_npipe_i ? mem_q.agu_addr[2:0] : dmem_sh_off_c;
  always_comb begin : comb_shared_ld_sh
`ifdef GOWIN_FPGA_FIT
    logic [87:0] s0_v;
    logic [71:0] s1_v;
    s0_v              = shared_sh_off_c[2] ? shared_cat120_c[119:32] : shared_cat120_c[87:0];
    s1_v              = shared_sh_off_c[1] ? s0_v[87:16]             : s0_v[71:0];
    shared_ld_raw64_c = shared_sh_off_c[0] ? s1_v[71:8]              : s1_v[63:0];
`else
    unique case (shared_sh_off_c)
      3'd0:    shared_ld_raw64_c = shared_cat120_c[63:0];
      3'd1:    shared_ld_raw64_c = shared_cat120_c[71:8];
      3'd2:    shared_ld_raw64_c = shared_cat120_c[79:16];
      3'd3:    shared_ld_raw64_c = shared_cat120_c[87:24];
      3'd4:    shared_ld_raw64_c = shared_cat120_c[95:32];
      3'd5:    shared_ld_raw64_c = shared_cat120_c[103:40];
      3'd6:    shared_ld_raw64_c = shared_cat120_c[111:48];
      default: shared_ld_raw64_c = shared_cat120_c[119:56];
    endcase
`endif
  end
`ifdef GOWIN_FPGA_FIT
  assign shared_ld_pre_ext_c = (in_npipe_i && mem_l0_hit_ready_c) ? l0_req_rdata_q_w : shared_ld_raw64_c;
  assign shared_ld_ext_c = load_extend(
      shared_ld_pre_ext_c,
      in_npipe_i ? mem_q.mem_size   : dmem_size_q,
      in_npipe_i ? mem_q.mem_signed : (((lsu_st_q == LSU_AMO_WR) || (lsu_st_q == LSU_AMO_CALC)) ? 1'b1 : dmem_signed_q)
  );
`else
  assign shared_ld_ext_c = load_extend(
      shared_ld_raw64_c,
      in_npipe_i ? mem_q.mem_size   : dmem_size_q,
      in_npipe_i ? mem_q.mem_signed : (((lsu_st_q == LSU_AMO_WR) || (lsu_st_q == LSU_AMO_CALC)) ? 1'b1 : dmem_signed_q)
  );
`endif
  wire [63:0]  dmem_raw64_c  = shared_ld_raw64_c;
  wire [63:0]  dmem_ext_c    = shared_ld_ext_c;

  always_comb begin : comb_vmem_drive
    logic        hi64_v;
    logic [63:0] half64_v;
    logic [31:0] w32_v;
    logic [15:0] h16_v, m16;
    logic [7:0]  b8_v;
    hi64_v         = (vmem_eew_q == 2'd0) ? vmem_idx_q[3]
                   : (vmem_eew_q == 2'd1) ? vmem_idx_q[2]
                   : (vmem_eew_q == 2'd2) ? vmem_idx_q[1] : vmem_idx_q[0];
    half64_v       = hi64_v ? vmem_buf_q[127:64] : vmem_buf_q[63:0];
    w32_v          = ((vmem_eew_q == 2'd0) ? vmem_idx_q[2]
                    : (vmem_eew_q == 2'd1) ? vmem_idx_q[1] : vmem_idx_q[0])
                   ? half64_v[63:32] : half64_v[31:0];
    h16_v          = ((vmem_eew_q == 2'd0) ? vmem_idx_q[1] : vmem_idx_q[0])
                   ? w32_v[31:16] : w32_v[15:0];
    b8_v           = vmem_idx_q[0] ? h16_v[15:8] : h16_v[7:0];
    unique case (vmem_eew_q)
      2'd0:    vmem_elem64_c = {56'd0, b8_v};
      2'd1:    vmem_elem64_c = {48'd0, h16_v};
      2'd2:    vmem_elem64_c = {32'd0, w32_v};
      default: vmem_elem64_c = half64_v;
    endcase
    vmem_sh_off_c  = dmem_adr_q[2:0];
    m16            = size_to_wstrb16({1'b0, vmem_eew_q}, dmem_adr_q[2:0]);
    vmem_wb_adr_c  = {dmem_adr_q[63:3], 3'b000};
    vmem_wb_wdat_c = 64'd0;
    vmem_wb_sel_c  = 8'hFF;

    if (vmem_fast128_q) begin
      vmem_wb_adr_c  = {dmem_adr_q[63:3], 3'b000};
      vmem_wb_wdat_c = vmem_idx_q[0] ? vmem_buf_q[127:64] : vmem_buf_q[63:0];
      vmem_wb_sel_c  = 8'hFF;
    end else if (vmem_subhi_q) begin
      vmem_wb_adr_c  = dmem_wdat_hi_q;
      vmem_wb_wdat_c = sh_st128_c[127:64];
      vmem_wb_sel_c  = m16[15:8];
    end else begin
      vmem_wb_adr_c  = {dmem_adr_q[63:3], 3'b000};
      vmem_wb_wdat_c = sh_st128_c[63:0];
      vmem_wb_sel_c  = m16[7:0];
    end
  end

  wire vmem_elem_active_c = vmem_fast128_q ||
                            ((vmem_idx_q >= vmem_start_q) &&
                             (!vmem_mask_en_q || vmem_v0_mask_i[{3'd0, vmem_idx_q[3:0]}]));

  assign vmem_vrf_we_o    = (lsu_st_q == LSU_VMEM_PREP) && !vmem_we_q && !vmem_guest_chk2_q && (vmem_cnt_q == 5'd0);
  assign vmem_vrf_waddr_o = vmem_vreg_q;
  assign vmem_vrf_wdata_o = vmem_buf_q;
  assign vmem_chk2_v_o    = (lsu_st_q == LSU_VMEM_PREP) && vmem_from_guest_q && vmem_guest_chk2_q;
  assign vmem_chk2_eff_o  = amo_cas_exp_q;
  assign vmem_chk2_off_o  = vmem_guest_off_q;

  // =========================================================================
  // 5b. v5.5 1.0-LSU Translation + Unified D-Side MMU/PMP Arbiter
  // =========================================================================
  wire [63:0] dmem_adr_p8_c = {dmem_adr_q[63:3] + 61'd1, 3'b000};
`ifdef GOWIN_FPGA_FIT
  wire [63:0] dmem_adr_pstr_c = dmem_adr_q + amo_operand_q;
`endif
  wire        vmem_need_hi_c = !vmem_fast128_q &&
                               (({1'b0, dmem_adr_q[2:0]} + size_to_bytes({1'b0, vmem_eew_q})) > 4'd8);

  wire        lsu_in_dmem_c  = !in_npipe_i && (lsu_st_q == LSU_DMEM_WB) && !dmem_i08_oob_q && !dmem_hi_beat_q;
  wire        lsu_in_amo_c   = !in_npipe_i && (lsu_st_q == LSU_AMO_RD)  && !dmem_hi_beat_q;
  wire        lsu_in_vmem_c  = !in_npipe_i && (lsu_st_q == LSU_VMEM_WB) && !dmem_i08_oob_q &&
                               vmem_elem_active_c && !vmem_subhi_q && !(vmem_fast128_q && vmem_idx_q[0]);
  wire        lsu_op_act_c   = lsu_in_dmem_c || lsu_in_amo_c || lsu_in_vmem_c;
  wire        vmem_fast_2beat_c = vmem_fast128_q && (vmem_cnt_q > 5'd1);
  wire        lsu_need_b1_c  = (lsu_in_dmem_c && dmem_split_q) ||
                               (lsu_in_amo_c  && amo_is_casq_q) ||
                               (lsu_in_vmem_c && (vmem_fast_2beat_c || vmem_need_hi_c));
  wire        lsu_bare_2b_c  = (lsu_in_amo_c && amo_is_casq_q) || (lsu_in_vmem_c && vmem_fast_2beat_c);
  wire        lsu_bus_idle_c = !lsu_ar_sent_q && !lsu_aw_sent_q && !lsu_w_sent_q;

  wire        lsu_xl_need_c  = lsu_op_act_c && d_sv39_en_c && (lsu_xl_st_q != XL_DONE);
  wire        lsu_pmp_need_c = lsu_op_act_c && d_bare_pmp_c && lsu_bus_idle_c &&
                               (!lsu_bare_2b_c || (lsu_xl_st_q != XL_DONE));
  wire        lsu_xl_req_c   = lsu_xl_need_c && !g_xl_owns_c;
  wire        lsu_xl_rsp_ok_c   = lsu_xl_req_c && dmmu_rsp_valid_i && !dmmu_rsp_fault_i;
  wire        lsu_xl_rsp_err_c  = lsu_xl_req_c && dmmu_rsp_valid_i &&  dmmu_rsp_fault_i;
`ifdef GOWIN_FPGA_FIT
  wire        dmmu_pmp_gnt_c     = dmmu_pmp_gnt_i;
`else
  wire        dmmu_pmp_gnt_c     = 1'b1;
`endif
  wire        lsu_bare_pmp_err_c = lsu_pmp_need_c && !g_xl_owns_c && dmmu_pmp_gnt_c && !dmmu_byp_pmp_ok_i;

  wire [63:0] lsu_va0_c      = dmem_adr_q;
  wire [63:0] lsu_va1_c      = (lsu_in_amo_c && amo_is_casq_q) ? (dmem_adr_q | 64'd8) : dmem_adr_p8_c;
  wire [3:0]  lsu_b0_bytes_c = lsu_in_amo_c
                               ? (amo_is_casq_q ? 4'd8 : size_to_bytes(dmem_size_q))
                               : lsu_in_vmem_c
                                 ? (vmem_fast128_q ? 4'd8
                                    : (vmem_need_hi_c ? (4'd8 - {1'b0, dmem_adr_q[2:0]})
                                                      : size_to_bytes({1'b0, vmem_eew_q})))
                                 : (dmem_split_q ? (4'd8 - {1'b0, dmem_adr_q[2:0]})
                                                 : size_to_bytes(dmem_size_q));
  wire [3:0]  lsu_b1_bytes_c = lsu_in_amo_c
                               ? 4'd8
                               : lsu_in_vmem_c
                                 ? (vmem_fast128_q ? 4'd8
                                    : (size_to_bytes({1'b0, vmem_eew_q}) - (4'd8 - {1'b0, dmem_adr_q[2:0]})))
                                 : (size_to_bytes(dmem_size_q) - (4'd8 - {1'b0, dmem_adr_q[2:0]}));
  wire [3:0]  lsu_bare_bytes_c = lsu_in_amo_c
                                 ? (amo_is_casq_q ? 4'd8 : size_to_bytes(dmem_size_q))
                                 : lsu_in_vmem_c
                                   ? (vmem_fast128_q ? 4'd8 : size_to_bytes({1'b0, vmem_eew_q}))
                                   : size_to_bytes(dmem_size_q);
  wire [1:0]  lsu_kind_c     = lsu_in_amo_c  ? 2'd1
                             : lsu_in_vmem_c ? (vmem_we_q ? 2'd1 : 2'd0)
                                             : (dmem_we_q ? 2'd1 : 2'd0);
  wire        lsu_is_amo_c   = lsu_in_amo_c;

  wire        lsu_use_hi_pa_c = ((lsu_st_q == LSU_DMEM_WB) && dmem_hi_beat_q) ||
                                (((lsu_st_q == LSU_AMO_RD) || (lsu_st_q == LSU_AMO_WR)) && amo_is_casq_q && dmem_hi_beat_q) ||
                                ((lsu_st_q == LSU_VMEM_WB) && (vmem_fast128_q ? vmem_idx_q[0] : vmem_subhi_q));

  assign lsu_xl_done_c = !d_xl_en_c
                       || (lsu_st_q == LSU_AMO_WR)
                       || (d_bare_pmp_c && (!lsu_pmp_need_c || (!g_xl_owns_c && !lsu_bare_2b_c && dmmu_pmp_gnt_c && dmmu_byp_pmp_ok_i)))
                       || (d_sv39_en_c  && (lsu_xl_st_q == XL_DONE));
  assign lsu_eff_pa0_c  = d_sv39_en_c ? {lsu_pa0_c[63:3], 3'b000}
                                      : ((lsu_st_q == LSU_VMEM_WB) ? vmem_wb_adr_c : {dmem_adr_q[63:3], 3'b000});
  assign lsu_eff_pa1_c  = d_sv39_en_c ? {lsu_pa1_c[63:3], 3'b000} : dmem_adr_p8_c;
  assign lsu_eff_pa_c   = d_sv39_en_c
                          ? (lsu_use_hi_pa_c ? {lsu_pa1_c[63:3], 3'b000} : {lsu_pa0_c[63:3], 3'b000})
                          : ((lsu_st_q == LSU_VMEM_WB) ? vmem_wb_adr_c : {dmem_adr_q[63:3], 3'b000});
  assign lsu_eff_pbmt_c = d_sv39_en_c ? (lsu_use_hi_pa_c ? lsu_pbmt1_q : lsu_pbmt0_q) : 2'b00;

  // Aux Guest Read translation/PMP trigger (mutually exclusive with NPIPE/1.0-LSU;
  // routes BOTH Sv39 and Bare+PMP through registered G_XL so g_wb_req_i never feeds comb_dmmu_arb!)
  wire g_xl_start_c  = d_xl_en_c && (g_st_q == G_IDLE) && !g_rd_active_q && g_wb_req_i &&
                       !np_xl_need_c && !lsu_xl_need_c && !np_pmp_need_c && !lsu_pmp_need_c;

  // Unified D-side MMU/PMP Port Drive (G_XL > NPIPE / 1.0-LSU; strictly registered VA sources!)
  always_comb begin : comb_dmmu_arb
    dmmu_req_valid_o = 1'b0;
    dmmu_va_o        = 64'd0;
    dmmu_kind_o      = 2'd0;
    dmmu_is_amo_o    = 1'b0;
    dmmu_bytes_o     = 4'd8;
    dmmu_cancel_o    = 1'b0;

    if (g_xl_owns_c) begin
      dmmu_req_valid_o = d_sv39_en_c;
      dmmu_va_o        = g_va_q;
      dmmu_kind_o      = 2'd0;
      dmmu_is_amo_o    = 1'b0;
      dmmu_bytes_o     = 4'd8;
    end else if (np_xl_need_c) begin
      dmmu_req_valid_o = !np_udtlb_ok_c && !np_udtlb_pmp_err_c;
      dmmu_va_o        = (np_xl_st_q == XL_WAIT1) ? np_agu_p8_c    : mem_q.agu_addr;
      dmmu_kind_o      = mem_q.is_store ? 2'd1 : 2'd0;
      dmmu_is_amo_o    = 1'b0;
      dmmu_bytes_o     = (np_xl_st_q == XL_WAIT1) ? np_b1_bytes_c  : np_b0_bytes_c;
      dmmu_cancel_o    = 1'b0; // mem_q is the oldest in-flight op; never self-cancel on np_mem_err_w!
    end else if (lsu_xl_req_c) begin
      dmmu_req_valid_o = 1'b1;
      dmmu_va_o        = (lsu_xl_st_q == XL_WAIT1) ? lsu_va1_c      : lsu_va0_c;
      dmmu_kind_o      = lsu_kind_c;
      dmmu_is_amo_o    = lsu_is_amo_c;
      dmmu_bytes_o     = (lsu_xl_st_q == XL_WAIT1) ? lsu_b1_bytes_c : lsu_b0_bytes_c;
    end else if (np_pmp_need_c) begin
      dmmu_va_o        = mem_q.agu_addr;
      dmmu_kind_o      = mem_q.is_store ? 2'd1 : 2'd0;
      dmmu_is_amo_o    = 1'b0;
      dmmu_bytes_o     = size_to_bytes(mem_q.mem_size);
    end else if (lsu_pmp_need_c) begin
      dmmu_va_o        = (lsu_bare_2b_c && (lsu_xl_st_q == XL_WAIT1)) ? lsu_va1_c : lsu_va0_c;
      dmmu_kind_o      = lsu_kind_c;
      dmmu_is_amo_o    = lsu_is_amo_c;
      dmmu_bytes_o     = lsu_bare_bytes_c;
    end
  end

`ifdef GOWIN_FPGA_FIT
  assign dmmu_pmp_need_o = np_pmp_need_c || lsu_pmp_need_c || (g_xl_owns_c && d_bare_pmp_c);
`endif
  wire g_bare_pmp_err_c = g_xl_owns_c && d_bare_pmp_c && dmmu_pmp_gnt_c && !dmmu_byp_pmp_ok_i;
  assign d_bare_pmp_fault_o = np_bare_pmp_err_c || lsu_bare_pmp_err_c || g_bare_pmp_err_c;

  // =========================================================================
  // 6. Split-Channel AXI4 D-Side Master Drive (AR/R Decoupled from AW/W/B!)
  // =========================================================================
  wire        stb_fire_c    = (np_mem_post_st_c && stb_space_ok_c) || dmem_post_stb_c;
`ifdef GOWIN_FPGA_FIT
  /* verilator lint_off UNUSEDSIGNAL */
  wire        unused_fit_stb_coal_w = stb_can_coal_c;
  /* verilator lint_on UNUSEDSIGNAL */
  wire        stb_enq_c     = stb_fire_c;
`else
  wire        stb_coal_c    = stb_fire_c && stb_can_coal_c;
  wire        stb_enq_c     = stb_fire_c && !stb_can_coal_c;
`endif
  wire [26:0] stb_enq_adr_c = np_mem_post_st_c ? np_eff_pa0_c[29:3]    : lsu_eff_pa_c[29:3];
  wire [63:0] stb_enq_dat_c = np_mem_post_st_c ? mem_st_sh128_c[63:0]  : dmem_wdat_q;
  wire [7:0]  stb_enq_sel_c = np_mem_post_st_c ? mem_st_m16_c[7:0]     : dmem_sel_q;
  wire        stb_pop_c     = stb_wr_active_q && stb_aw_sent_q && stb_w_sent_q && dmem_bvalid_i;

  // v5.6 CPU Store Write-Tap (Tile-L0 incl. DTCM ways is strictly write-through:
  // every store is either a posted STB enqueue/coalesce or a non-posted AW)
  assign st_tap0_v_o  = stb_fire_c;
  assign st_tap0_pa_o = {34'd1, stb_enq_adr_c};
  assign st_tap1_v_o  = dmem_awvalid_o && !stb_wr_active_q;
  assign st_tap1_pa_o = dmem_awaddr_o[63:3];

  wire        lsu_rd_need_c = !in_npipe_i && !g_rd_active_q && !ptw_ar_sent_q && !ptw_rd_valid_i &&
                              (g_st_q != G_AR) && (g_st_q != G_R) &&
                              stb_empty_w && !stb_wr_active_q && lsu_xl_done_c && (
                                ((lsu_st_q == LSU_DMEM_WB) && !dmem_i08_oob_q && !dmem_we_q) ||
                                (lsu_st_q == LSU_AMO_RD) ||
                                ((lsu_st_q == LSU_VMEM_WB) && !dmem_i08_oob_q && !vmem_we_q && vmem_elem_active_c)
                              );
  // [A0-P1-03] / v5.5: 1.0-LSU 2-beat unaligned split-store atomic target pre-check (on translated PAs!)
  wire [1:0]  dm_sp_bad_c             = {!is_pa_wr_ok(lsu_eff_pa1_c), !is_pa_wr_ok(lsu_eff_pa0_c)};
  wire        dmem_split_st_pre_err_c = (lsu_st_q == LSU_DMEM_WB) && !dmem_i08_oob_q && lsu_xl_done_c &&
                                        dmem_we_q && dmem_split_q && !lsu_aw_sent_q && !lsu_w_sent_q && (|dm_sp_bad_c);

  // [P0-CORE-SC-FAULT]: Evaluate LR/SC reservation on translated PA AFTER Sv39 + PMP checks pass!
  wire [61:0] lsu_pa_w32_c            = {lsu_eff_pa_c[63:3], dmem_adr_q[2]};
  wire        lsu_snp_hit_cur_c       = snoop_inv_i && (snoop_inv_pa_i[63:5] == lsu_eff_pa_c[63:5]);
  wire        dmem_sc_rsv_hit_c       = rsv_valid_q && (rsv_addr_q == lsu_pa_w32_c) &&
                                        (rsv_is_dword_q == (dmem_size_q == 3'b011)) && !lsu_snp_hit_cur_c;
  wire        dmem_sc_fail_c          = (lsu_st_q == LSU_DMEM_WB) && !dmem_i08_oob_q && lsu_xl_done_c &&
                                        dmem_is_sc_q && !dmem_sc_rsv_hit_c && !lsu_aw_sent_q && !lsu_w_sent_q;

  wire        lsu_wr_need_c = !in_npipe_i && stb_empty_w && !stb_wr_active_q && lsu_xl_done_c && (
                                ((lsu_st_q == LSU_DMEM_WB) && !dmem_i08_oob_q && dmem_we_q && !dmem_post_stb_c && !dmem_split_st_pre_err_c && !dmem_sc_fail_c) ||
                                (lsu_st_q == LSU_AMO_WR) ||
                                ((lsu_st_q == LSU_VMEM_WB) && !dmem_i08_oob_q && vmem_we_q && vmem_elem_active_c)
                              );

  // ---- AXI4 Read Channel (AR/R): PTW (highest prio, bypasses L1D) > Aux Guest > NPIPE > 1.0-LSU ----
  wire ptw_ar_go_c = ptw_rd_valid_i && !ptw_ar_sent_q && !g_rd_active_q && (g_st_q != G_R) &&
                     !np_mem_ar_sent_q && !lsu_ar_sent_q;
  wire lsu_rd_cacheable_c = (lsu_st_q != LSU_AMO_RD) && !dmem_is_lr_q &&
                            (lsu_eff_pbmt_c == 2'b00) && !is_pa_mmio_region(lsu_eff_pa_c);

  logic g_ar_sel_c;
  logic g_xl_ar_go_c;
  always_comb begin : comb_axi_ar
    dmem_arvalid_o      = 1'b0;
    dmem_araddr_o       = 64'd0;
    dmem_ar_cacheable_o = 1'b0;
    g_ar_sel_c          = 1'b0;
    g_xl_ar_go_c        = 1'b0;

    if (ptw_ar_sent_q) begin
      dmem_arvalid_o      = 1'b0;
    end else if (ptw_ar_go_c) begin
      dmem_arvalid_o      = 1'b1;
      dmem_araddr_o       = {ptw_rd_addr_i[63:3], 3'b000};
      dmem_ar_cacheable_o = 1'b0; // PTW PTE reads strictly bypass L1D!
    end else if (g_rd_active_q) begin
      dmem_arvalid_o      = !g_ar_sent_q;
      dmem_araddr_o       = {g_wb_adr_i[63:3], 3'b000};
      dmem_ar_cacheable_o = !is_pa_mmio_region(g_wb_adr_i);
    end else if ((g_st_q == G_AR) && !np_mem_ar_sent_q && !lsu_ar_sent_q && stb_empty_w && !stb_wr_active_q) begin
      dmem_arvalid_o      = 1'b1;
      dmem_araddr_o       = {g_pa_c[63:3], 3'b000};
      dmem_ar_cacheable_o = (g_pbmt_q == 2'b00) && !is_pa_mmio_region(g_pa_c);
      g_xl_ar_go_c        = 1'b1;
    end else if (g_st_q == G_R) begin
      dmem_arvalid_o      = 1'b0;
    end else if (np_mem_need_ar_c) begin
      dmem_arvalid_o      = !np_mem_ar_sent_q;
      // Preserve sub-word byte offset araddr[2:0] on non-split MMIO/NC reads (NS16550A / HyperPIO / PLIC)
      dmem_araddr_o       = (np_mem_cacheable_c || mem_split_c) ? {np_eff_pa_c[63:3], 3'b000} : np_eff_pa_c;
      dmem_ar_cacheable_o = np_mem_cacheable_c;
    end else if (lsu_rd_need_c) begin
      dmem_arvalid_o      = !lsu_ar_sent_q;
      dmem_araddr_o       = (!lsu_rd_cacheable_c && (lsu_st_q == LSU_DMEM_WB) && !dmem_split_q && !dmem_hi_beat_q)
                          ? {lsu_eff_pa_c[63:3], dmem_adr_q[2:0]} : lsu_eff_pa_c;
      dmem_ar_cacheable_o = lsu_rd_cacheable_c;
    end else if (!d_xl_en_c && g_wb_req_i && !np_mem_ar_sent_q && !lsu_ar_sent_q && stb_empty_w && !stb_wr_active_q) begin
      dmem_arvalid_o      = 1'b1;
      dmem_araddr_o       = {g_wb_adr_i[63:3], 3'b000};
      dmem_ar_cacheable_o = !is_pa_mmio_region(g_wb_adr_i);
      g_ar_sel_c          = 1'b1;
    end
  end

  assign dmem_rready_o      = 1'b1;
  assign ptw_rd_ready_o     = ptw_ar_go_c && dmem_arready_i;
  assign ptw_rd_rsp_valid_o = ptw_ar_sent_q && dmem_rvalid_i;
  assign ptw_rd_rsp_data_o  = dmem_rdata_i;
  assign ptw_rd_rsp_err_o   = dmem_r_err_c;

  assign g_wb_gnt_o       = d_xl_en_c ? g_xl_start_c
                                      : ((g_ar_sel_c || (g_rd_active_q && !g_ar_sent_q)) && dmem_arready_i);
  assign g_wb_ack_o       = (g_rd_active_q && g_ar_sent_q && dmem_rvalid_i && !dmem_r_err_c) ||
                            ((g_st_q == G_R) && dmem_rvalid_i && !dmem_r_err_c);
  assign g_wb_err_o       = (g_rd_active_q && g_ar_sent_q && dmem_rvalid_i && dmem_r_err_c) ||
                            ((g_st_q == G_R) && dmem_rvalid_i && dmem_r_err_c) ||
                            (g_st_q == G_ERR);
  assign g_wb_err_cause_o = (g_st_q == G_ERR) ? g_err_cause_q : 4'd5;
  assign g_wb_dat_o       = dmem_rdata_i;

  // ---- AXI4 Write Channel (AW/W/B): Completely Decoupled from AR/R! ----
  always_comb begin : comb_axi_aw_w
    dmem_awvalid_o = 1'b0;
    dmem_awaddr_o  = 64'd0;
    dmem_wvalid_o  = 1'b0;
    dmem_wdata_o   = 64'd0;
    dmem_wstrb_o   = 8'hFF;
    dmem_wlast_o   = 1'b1;

    if (stb_wr_active_q) begin
      dmem_awvalid_o = !stb_aw_sent_q;
      dmem_awaddr_o  = {34'd1, stb_dr_adr_q, 3'b000};
      dmem_wvalid_o  = !stb_w_sent_q;
      dmem_wdata_o   = stb_dr_dat_q;
      dmem_wstrb_o   = stb_dr_sel_q;
    end else if (np_mem_need_aw_c) begin
      dmem_awvalid_o = !np_mem_aw_sent_q;
      dmem_awaddr_o  = {np_eff_pa_c[63:3], 3'b000};
      dmem_wvalid_o  = !np_mem_w_sent_q;
      dmem_wdata_o   = np_split_hi_q ? mem_st_sh128_c[127:64] : mem_st_sh128_c[63:0];
      dmem_wstrb_o   = np_split_hi_q ? mem_st_m16_c[15:8]     : mem_st_m16_c[7:0];
    end else if (lsu_wr_need_c) begin
      dmem_awvalid_o = !lsu_aw_sent_q;
      dmem_wvalid_o  = !lsu_w_sent_q;
      dmem_awaddr_o  = lsu_eff_pa_c;
      if (lsu_st_q == LSU_VMEM_WB) begin
        dmem_wdata_o  = vmem_wb_wdat_c;
        dmem_wstrb_o  = vmem_wb_sel_c;
      end else begin
        dmem_wdata_o  = dmem_wdat_q;
        dmem_wstrb_o  = dmem_sel_q;
      end
    end
  end

  assign dmem_bready_o = 1'b1;
  assign lsu_busy_o    = (lsu_st_q != LSU_IDLE) || amo_casq_wb2_q;

  // Resetless 288-bit L0 fill payload FFs (qualified by l0_fill_pend_q -> cuts rst_i/inv fanout!)
  always_ff @(posedge clk_i) begin : ff_l0_fill_payload
    if (l0_fill_cap_ok_c) begin
      l0_fill_dom_q    <= l0_domain_id_i;
      l0_fill_sm_q     <= np_eff_pa0_c[5] ? 4'b1100 : 4'b0011;
      l0_fill_dat256_q <= dmem_fill256_data_i;
    end
  end

  // =========================================================================
  // 7. Sequential LSU, STB, Canonical L0 PMUs, NPIPE MEM/WB & VMEM FSM
  // =========================================================================
`ifdef GOWIN_FPGA_FIT
  wire mem_adv_c          = !np_enter_i && !np_flush_mem_i && in_npipe_i && !np_mem_err_c && !np_stall_mem_c;
  wire lsu_vmem_rd_ok_c   = !amo_casq_wb2_q && (lsu_st_q == LSU_VMEM_WB) && !dmem_i08_oob_q &&
                            vmem_elem_active_c && lsu_xl_done_c && !vmem_we_q &&
                            lsu_ar_sent_q && dmem_rvalid_i && !dmem_r_err_c;
  wire lsu_vmem_wr_ok_c   = !amo_casq_wb2_q && (lsu_st_q == LSU_VMEM_WB) && !dmem_i08_oob_q &&
                            vmem_elem_active_c && lsu_xl_done_c && vmem_we_q &&
                            lsu_aw_sent_q && lsu_w_sent_q && dmem_bvalid_i && !dmem_b_err_c;
  wire lsu_dmem_lo_cap_c  = !amo_casq_wb2_q && lsu_ar_sent_q && dmem_rvalid_i && !dmem_r_err_c && (
                              ((lsu_st_q == LSU_DMEM_WB) && !dmem_i08_oob_q && lsu_xl_done_c && !dmem_we_q && dmem_split_q) ||
                              ((lsu_st_q == LSU_AMO_RD)  && lsu_xl_done_c && !(amo_is_casq_q && dmem_hi_beat_q)) ||
                              ((lsu_st_q == LSU_VMEM_WB) && !dmem_i08_oob_q && vmem_elem_active_c && lsu_xl_done_c &&
                               !vmem_we_q && !vmem_fast128_q && !vmem_subhi_q && vmem_need_hi_c));

  // Reset-free flat datapath FFs under GOWIN_FPGA_FIT (pulls ~1,200 data bits out of ff_lsu!)
  always_ff @(posedge clk_i) begin : ff_lsu_data_fit
    if (mem_adv_c) begin
      mem_d_q   <= ex_to_mem_i;
      wb_data_q <= mem_q.is_load ? mem_ld_fin_c
                 : mem_q.is_mul  ? ((mem_q.from_guest && mem_q.zext32) ? {32'd0, np_mul_res_i[31:0]} : np_mul_res_i)
                                 : mem_q.alu_res;
    end
    if (!np_enter_i && !np_flush_mem_i && in_npipe_i && !np_mem_err_c &&
        np_mem_ld_go_c && !stb_fwd_full_c && !mem_l0_hit_ready_c &&
        np_mem_ar_sent_q && dmem_rvalid_i && mem_split_c && !np_split_hi_q) begin
      np_split_lo_q <= dmem_rdata_i;
    end
    if (!np_enter_i && !np_flush_mem_i && in_npipe_i && !np_mem_err_c && np_xl_rsp_ok_c) begin
      if (np_xl_st_q == XL_WAIT0) np_pa0_33_q <= {|dmmu_rsp_pa_i[63:32], dmmu_rsp_pa_i[31:0]};
      else                        np_pa1_33_q <= {|dmmu_rsp_pa_i[63:32], dmmu_rsp_pa_i[31:0]};
    end
    if (!amo_casq_wb2_q && lsu_xl_rsp_ok_c) begin
      if (lsu_xl_st_q == XL_WAIT0) lsu_pa0_30_q <= {|dmmu_rsp_pa_i[63:32], dmmu_rsp_pa_i[31:3]};
      else                         lsu_pa1_30_q <= {|dmmu_rsp_pa_i[63:32], dmmu_rsp_pa_i[31:3]};
    end
    if ((g_st_q == G_IDLE) && g_xl_start_c) begin
      g_va_q <= {g_wb_adr_i[63:3], 3'b000};
    end
    if ((g_st_q == G_XL) && !d_sv39_en_c && (!d_bare_pmp_c || (dmmu_pmp_gnt_c && dmmu_byp_pmp_ok_i))) begin
      g_pa_30_q <= {|g_va_q[63:32], g_va_q[31:3]};
    end else if ((g_st_q == G_XL) && d_sv39_en_c && dmmu_rsp_valid_i && !dmmu_rsp_fault_i) begin
      g_pa_30_q <= {|dmmu_rsp_pa_i[63:32], dmmu_rsp_pa_i[31:3]};
    end
    if (stb_enq_c) begin
      stb_adr_q <= stb_enq_adr_c;
      stb_dat_q <= stb_enq_dat_c;
      stb_sel_q <= stb_enq_sel_c;
    end
    if (dmem_post_stb_c || (lsu_wr_b_done_c && ((lsu_st_q == LSU_DMEM_WB) || (lsu_st_q == LSU_AMO_WR)) && is_ddr3_addr(lsu_eff_pa_c))) begin
      l0_upd_1p0_adr_q <= lsu_eff_pa_c[29:3];
      l0_upd_1p0_dat_q <= dmem_wdat_q;
      l0_upd_1p0_sel_q <= dmem_sel_q;
    end else if (lsu_wr_b_done_c && (lsu_st_q == LSU_VMEM_WB) && vmem_we_q && is_ddr3_addr(lsu_eff_pa_c)) begin
      l0_upd_1p0_adr_q <= lsu_eff_pa_c[29:3];
      l0_upd_1p0_dat_q <= vmem_wb_wdat_c;
      l0_upd_1p0_sel_q <= vmem_wb_sel_c;
    end
    if (!amo_casq_wb2_q && (lsu_st_q == LSU_DMEM_WB) && !dmem_i08_oob_q &&
        !(lsu_xl_rsp_err_c || lsu_bare_pmp_err_c) && !lsu_xl_rsp_ok_c && lsu_xl_done_c &&
        !dmem_post_stb_c && !dmem_we_q && lsu_ar_sent_q && dmem_rvalid_i && !dmem_r_err_c &&
        !dmem_split_q && dmem_is_lr_q) begin
      rsv_addr_q     <= lsu_pa_w32_c;
      rsv_is_dword_q <= (dmem_size_q == 3'b011);
    end
    if (!amo_casq_wb2_q && (lsu_st_q == LSU_IDLE) && (scalar_req_i.valid || vmem_req_i.valid)) begin
      amo_operand_q <= scalar_req_i.valid ? scalar_req_i.amo_operand : vmem_req_i.stride;
    end
    if (!amo_casq_wb2_q && (lsu_st_q == LSU_IDLE) && !scalar_req_i.valid && vmem_req_i.valid) begin
      amo_cas_exp_q <= vmem_req_i.guest_eff;
    end else if (!amo_casq_wb2_q && (lsu_st_q == LSU_AMO_RD) && lsu_ar_sent_q && !amo_cas_lat_q) begin
      amo_cas_exp_q <= amo_rd_val_i;
    end
    if (!amo_casq_wb2_q && (lsu_st_q == LSU_IDLE) && (scalar_req_i.valid || vmem_req_i.valid)) begin
      dmem_i08_tval_q <= scalar_req_i.valid ? scalar_req_i.i08_tval : vmem_req_i.i08_tval;
    end else if (!amo_casq_wb2_q && (lsu_st_q == LSU_VMEM_PREP) && !dmem_i08_oob_q &&
                 vmem_from_guest_q && vmem_guest_chk2_q) begin
      dmem_i08_tval_q <= amo_cas_exp_q + {32'd0, vmem_guest_off_q};
    end
    if (lsu_dmem_lo_cap_c) begin
      dmem_lo_q <= dmem_rdata_i;
    end
    if (!amo_casq_wb2_q && (lsu_st_q == LSU_IDLE) && scalar_req_i.valid) begin
      dmem_wdat_hi_q <= sh_st128_c[127:64];
    end else if (!amo_casq_wb2_q && (lsu_st_q == LSU_AMO_RD) && lsu_xl_done_c &&
                 lsu_ar_sent_q && dmem_rvalid_i && !dmem_r_err_c && amo_is_casq_q && dmem_hi_beat_q) begin
      dmem_wdat_hi_q <= dmem_rdata_i;
    end else if ((lsu_vmem_rd_ok_c || lsu_vmem_wr_ok_c) && !vmem_fast128_q && !vmem_subhi_q && vmem_need_hi_c) begin
      dmem_wdat_hi_q <= dmem_adr_p8_c;
    end
    if (!amo_casq_wb2_q && (lsu_st_q == LSU_VMEM_PREP)) begin
      vmem_buf_q <= vmem_vrf_rdata_i;
    end else if (lsu_vmem_rd_ok_c) begin
      if (vmem_fast128_q) begin
        if (vmem_idx_q[0]) vmem_buf_q[127:64] <= dmem_rdata_i;
        else               vmem_buf_q[63:0]   <= dmem_rdata_i;
      end else if (!(!vmem_subhi_q && vmem_need_hi_c)) begin
        logic [63:0] w64_v;
        logic [15:0] we16_v;
        unique case (vmem_eew_q)
          2'd0:    begin w64_v = {8{dmem_raw64_c[7:0]}};  we16_v = 16'h0001 << vmem_idx_q[3:0]; end
          2'd1:    begin w64_v = {4{dmem_raw64_c[15:0]}}; we16_v = 16'h0003 << {vmem_idx_q[2:0], 1'b0}; end
          2'd2:    begin w64_v = {2{dmem_raw64_c[31:0]}}; we16_v = 16'h000F << {vmem_idx_q[1:0], 2'b00}; end
          default: begin w64_v = dmem_raw64_c;            we16_v = vmem_idx_q[0] ? 16'hFF00 : 16'h00FF; end
        endcase
        for (int vb = 0; vb < 16; vb = vb + 1) begin
          if (we16_v[vb]) vmem_buf_q[vb*8 +: 8] <= w64_v[(vb & 7)*8 +: 8];
        end
      end
    end
  end
`endif

  always_ff @(posedge clk_i) begin : ff_lsu
    if (rst_i) begin
`ifdef GOWIN_FPGA_FIT
      stb_valid_q        <= 1'b0;
      stb_wr_active_q    <= 1'b0;
      stb_aw_sent_q      <= 1'b0;
      stb_w_sent_q       <= 1'b0;
`else
      for (int unsigned k = 0; k < 4; k = k + 1) begin
        stb_adr_q[k] <= 27'd0;
        stb_dat_q[k] <= 64'd0;
        stb_sel_q[k] <= 8'd0;
      end
      stb_valid_q        <= 4'd0;
      stb_head_q         <= 2'd0;
      stb_tail_q         <= 2'd0;
      stb_cnt_q          <= 3'd0;
      stb_wr_active_q    <= 1'b0;
      stb_aw_sent_q      <= 1'b0;
      stb_w_sent_q       <= 1'b0;
      stb_dr_adr_q       <= 27'd0;
      stb_dr_dat_q       <= 64'd0;
      stb_dr_sel_q       <= 8'd0;
`endif
      stb_bus_err_q      <= 1'b0;
      stb_b_err_pulse_q  <= 1'b0;
      stb_err_adr_q      <= 27'd0;

      g_rd_active_q      <= 1'b0;
      g_ar_sent_q        <= 1'b0;
      g_st_q             <= G_IDLE;
`ifndef GOWIN_FPGA_FIT
      g_va_q             <= 64'd0;
      g_pa_q             <= 64'd0;
`endif
      g_pbmt_q           <= 2'b00;
      g_err_cause_q      <= 4'd5;
      ptw_ar_sent_q      <= 1'b0;

      np_xl_st_q         <= XL_WAIT0;
`ifndef GOWIN_FPGA_FIT
      np_pa0_q           <= 64'd0;
      np_pa1_q           <= 64'd0;
`endif
      np_pbmt0_q         <= 2'b00;
      np_pbmt1_q         <= 2'b00;
      lsu_xl_st_q        <= XL_WAIT0;
`ifndef GOWIN_FPGA_FIT
      lsu_pa0_q          <= 64'd0;
      lsu_pa1_q          <= 64'd0;
`endif
      lsu_pbmt0_q        <= 2'b00;
      lsu_pbmt1_q        <= 2'b00;

      l0_en_prev_q       <= 1'b1;
      l0_dtcm_en_prev_q  <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      hits_hi_q          <= 32'd0;
      misses_hi_q        <= 32'd0;
      invs_hi_q          <= 32'd0;
      scrubs_hi_q        <= 32'd0;
      hits_msb_q         <= 1'b0;
      misses_msb_q       <= 1'b0;
      invs_msb_q         <= 1'b0;
      scrubs_msb_q       <= 1'b0;
`endif
      hits_base_q        <= '0;
      misses_base_q      <= '0;
`ifndef GOWIN_FPGA_FIT
      l0_fill_hits_q     <= 32'd0;
      l0_fill_overmiss_q <= 32'd0;

      mem_q              <= '0;
      mem_q.pc           <= RESET_PC;
`else
      mem_v_q            <= 1'b0;
      mem_l0_probed_q    <= 1'b0;
      mem_l0_hit_q       <= 1'b0;
      np_pmp_chk_done_q  <= 1'b0;
      np_pmp_chk_ok_q    <= 1'b0;
`endif
      np_mem_miss_q      <= 1'b0;
      np_mem_ar_sent_q   <= 1'b0;
      np_mem_aw_sent_q   <= 1'b0;
      np_mem_w_sent_q    <= 1'b0;
      np_split_hi_q      <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      np_split_lo_q      <= 64'd0;
      mem_swap_err_q     <= 1'b0;
      mem_swap_err_cause_q <= 4'd5;
      mem_swap_err_tval_q  <= 64'd0;
`endif

      wb_v_q             <= 1'b0;
      wb_reg_wr_q        <= 1'b0;
      wb_is_fp_ld_q      <= 1'b0;
      wb_fp_is_h_q       <= 1'b0;
      wb_rd_bank_q       <= 4'd0;
      wb_rd_q            <= 5'd0;
`ifndef GOWIN_FPGA_FIT
      wb_data_q          <= 64'd0;
`endif
      wb_from_guest_q      <= 1'b0;
      wb_guest_commit_q    <= 1'b0;
      wb_guest_commit2_q   <= 1'b0;
      wb_guest_commit3_q   <= 1'b0;
      wb_guest_extra_ret_q <= 3'd0;
      wb_cap_kind_q        <= 2'd0;
`ifndef GOWIN_FPGA_FIT
      wb_p1_v_q            <= 1'b0;
      wb_p1_reg_wr_q       <= 1'b0;
      wb_p1_rd_bank_q      <= 4'd0;
      wb_p1_rd_q           <= 5'd0;
      wb_p1_data_q         <= 64'd0;
      wb_p1_guest_commit_q    <= 1'b0;
      wb_p1_guest_extra_ret_q <= 2'd0;
`endif


      l0_upd_1p0_v_q     <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      l0_upd_1p0_adr_q   <= 27'd0;
      l0_upd_1p0_dat_q   <= 64'd0;
      l0_upd_1p0_sel_q   <= 8'd0;
`endif

      rsv_valid_q        <= 1'b0;
      lr_snp_poison_q    <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      rsv_addr_q         <= 62'd0;
      rsv_is_dword_q     <= 1'b0;
`endif

      lsu_st_q           <= LSU_IDLE;
      lsu_ar_sent_q      <= 1'b0;
      lsu_aw_sent_q      <= 1'b0;
      lsu_w_sent_q       <= 1'b0;
      dmem_we_q          <= 1'b0;
      dmem_adr_q         <= 64'd0;
      dmem_wdat_q        <= 64'd0;
`ifndef GOWIN_FPGA_FIT
      dmem_wdat_hi_q     <= 64'd0;
`endif
      dmem_sel_q         <= 8'd0;
      dmem_sel_hi_q      <= 8'd0;
      dmem_size_q        <= 3'd0;
      dmem_signed_q      <= 1'b0;
      dmem_rd_bank_q     <= 4'd0;
      dmem_rd_q          <= 5'd0;
      dmem_zext32_q      <= 1'b0;
      dmem_is_lr_q       <= 1'b0;
      dmem_is_sc_q       <= 1'b0;
      dmem_split_q       <= 1'b0;
      dmem_hi_beat_q     <= 1'b0;
      dmem_orig_off_q    <= 3'd0;
`ifndef GOWIN_FPGA_FIT
      dmem_lo_q          <= 64'd0;
`endif
      dmem_i08_oob_q     <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      dmem_i08_tval_q    <= 64'd0;
`endif
      amo_op_q           <= mosaic_pkg::AMO_ADD;
      amo_is_cas_q       <= 1'b0;
      amo_is_casq_q      <= 1'b0;
      amo_cas_lat_q      <= 1'b0;
      amo_cas_lo_eq_q    <= 1'b0;
      amo_casq_wb2_q     <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      amo_cas_exp_q      <= 64'd0;
      amo_operand_q      <= 64'd0;
`endif

      vmem_we_q          <= 1'b0;
      vmem_fast128_q     <= 1'b0;
      vmem_from_guest_q  <= 1'b0;
      vmem_mask_en_q     <= 1'b0;
      vmem_eew_q         <= 2'd2;
      vmem_vreg_q        <= 5'd0;
      vmem_idx_q         <= 5'd0;
      vmem_cnt_q         <= 5'd0;
      vmem_start_q       <= 5'd0;
      vmem_subhi_q       <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      vmem_buf_q         <= 128'd0;
`endif
      vmem_guest_off_q   <= 32'd0;
      vmem_guest_wrap_q  <= 1'b0;
      vmem_guest_chk2_q  <= 1'b0;

      lsu_done_o         <= 1'b0;
      lsu_err_o          <= 1'b0;
      lsu_err_is_oob_o   <= 1'b0;
      lsu_err_we_o       <= 1'b0;
      lsu_err_tval_o     <= 64'd0;
      lsu_err_cause_o    <= 4'd5;
      lsu_rdata_o        <= 64'd0;
      lsu_rd_bank_o      <= 4'd0;
      lsu_rd_o           <= 5'd0;
      lsu_to_rf_o        <= 1'b0;
      lsu_is_vmem_o      <= 1'b0;
      vmem_vpu_cnt_inc_o <= 1'b0;
    end else begin
      lsu_done_o         <= 1'b0;
      lsu_err_o          <= 1'b0;
      lsu_err_is_oob_o   <= 1'b0;
      lsu_to_rf_o        <= 1'b0;
      vmem_vpu_cnt_inc_o <= 1'b0;
      stb_b_err_pulse_q  <= 1'b0;
      if (stb_bus_err_clr_i) begin
        stb_bus_err_q <= 1'b0;
        stb_err_adr_q <= 27'd0;
      end

      if (rsv_clear_i) rsv_valid_q <= 1'b0;
      // External M3 Write-DMA snoop invalidates matching 32B-line reservation AND poisons in-flight LR!
      if (snoop_inv_i) begin
        if (rsv_valid_q && (snoop_inv_pa_i[63:5] == rsv_addr_q[61:3])) begin
          rsv_valid_q <= 1'b0;
        end
        if ((lsu_st_q == LSU_DMEM_WB) && dmem_is_lr_q) begin
          lr_snp_poison_q <= 1'b1;
        end
      end

      // ---- Core-Internal Canonical L0 PMU Wrap Tracking ----
      l0_en_prev_q      <= l0_en_i;
      l0_dtcm_en_prev_q <= l0_dtcm_en_i;
`ifndef GOWIN_FPGA_FIT
      hits_msb_q   <= l0_hit_ctr_w[31];
      misses_msb_q <= l0_miss_ctr_w[31];
      invs_msb_q   <= l0_inv_ctr_w[31];
      scrubs_msb_q <= l0_scrub_ctr_w[31];
      if (hits_msb_q   && !l0_hit_ctr_w[31])   hits_hi_q   <= hits_hi_q   + 32'd1;
      if (misses_msb_q && !l0_miss_ctr_w[31])  misses_hi_q <= misses_hi_q + 32'd1;
      if (invs_msb_q   && !l0_inv_ctr_w[31])   invs_hi_q   <= invs_hi_q   + 32'd1;
      if (scrubs_msb_q && !l0_scrub_ctr_w[31]) scrubs_hi_q <= scrubs_hi_q + 32'd1;
`endif
      if (l0_clear_ctrs_i) begin
        hits_base_q        <= raw_l0_hits_c;
        misses_base_q      <= raw_l0_misses_c;
`ifndef GOWIN_FPGA_FIT
        l0_fill_hits_q     <= 32'd0;
        l0_fill_overmiss_q <= 32'd0;
      end else if (mem_l0_fill_hit_c && !np_flush_mem_i && !np_enter_i) begin
        l0_fill_hits_q     <= l0_fill_hits_q + 32'd1;
        if (mem_q.l0_probed && !mem_q.l0_hit) begin
          l0_fill_overmiss_q <= l0_fill_overmiss_q + 32'd1;
        end
`endif
      end

      // ---- Registered 1-Cycle L0 Sector Fill Pipeline: see u_l0_snoop_guard (v5.6) ----

      // ---- Registered 1.0-LSU Store Update into L0 (severs vmem_idx_q -> L0 path!) ----
      if (dmem_post_stb_c || (lsu_wr_b_done_c && ((lsu_st_q == LSU_DMEM_WB) || (lsu_st_q == LSU_AMO_WR)) && is_ddr3_addr(lsu_eff_pa_c))) begin
        l0_upd_1p0_v_q   <= 1'b1;
`ifndef GOWIN_FPGA_FIT
        l0_upd_1p0_adr_q <= lsu_eff_pa_c[29:3];
        l0_upd_1p0_dat_q <= dmem_wdat_q;
        l0_upd_1p0_sel_q <= dmem_sel_q;
`endif
      end else if (lsu_wr_b_done_c && (lsu_st_q == LSU_VMEM_WB) && vmem_we_q && is_ddr3_addr(lsu_eff_pa_c)) begin
        l0_upd_1p0_v_q   <= 1'b1;
`ifndef GOWIN_FPGA_FIT
        l0_upd_1p0_adr_q <= lsu_eff_pa_c[29:3];
        l0_upd_1p0_dat_q <= vmem_wb_wdat_c;
        l0_upd_1p0_sel_q <= vmem_wb_sel_c;
`endif
      end else if (!(np_mem_post_st_c && stb_space_ok_c) && !(np_st_b_done_c && np_mem_is_ddr_cur_c)) begin
        l0_upd_1p0_v_q   <= 1'b0;
      end

`ifdef GOWIN_FPGA_FIT
      // ---- 0.5-LSU 1-Entry Posted Store Buffer (GOWIN_FPGA_FIT) ----
      if (stb_enq_c) begin
        stb_valid_q <= 1'b1;
      end
      if (stb_pop_c) begin
        if (dmem_b_err_c) begin
          stb_bus_err_q     <= 1'b1;
          stb_b_err_pulse_q <= 1'b1;
          stb_err_adr_q     <= stb_adr_q;
        end
        stb_valid_q     <= 1'b0;
        stb_wr_active_q <= 1'b0;
        stb_aw_sent_q   <= 1'b0;
        stb_w_sent_q    <= 1'b0;
      end else if (stb_wr_active_q) begin
        if (!stb_aw_sent_q && dmem_awready_i) stb_aw_sent_q <= 1'b1;
        if (!stb_w_sent_q  && dmem_wready_i)  stb_w_sent_q  <= 1'b1;
      end else if (!stb_empty_w && !np_mem_aw_sent_q && !np_mem_w_sent_q && !lsu_aw_sent_q && !lsu_w_sent_q) begin
        stb_wr_active_q <= 1'b1;
        stb_aw_sent_q   <= 1'b0;
        stb_w_sent_q    <= 1'b0;
      end
`else
      // ---- 0.5-LSU 4-Entry Posted Store Buffer + Registered Drain Head! ----
      if (stb_coal_c) begin
        for (int unsigned b = 0; b < 8; b = b + 1) begin
          if (stb_enq_sel_c[b]) begin
            stb_dat_q[stb_prev_tail_c][b*8 +: 8] <= stb_enq_dat_c[b*8 +: 8];
          end
        end
        stb_sel_q[stb_prev_tail_c] <= stb_sel_q[stb_prev_tail_c] | stb_enq_sel_c;
      end else if (stb_enq_c) begin
        stb_adr_q[stb_tail_q]   <= stb_enq_adr_c;
        stb_dat_q[stb_tail_q]   <= stb_enq_dat_c;
        stb_sel_q[stb_tail_q]   <= stb_enq_sel_c;
        stb_valid_q[stb_tail_q] <= 1'b1;
        stb_tail_q              <= stb_tail_q + 2'd1;
      end

      if (stb_pop_c) begin
        logic [1:0] next_hd_v;
        // [A0-P1-03]: Latch posted STB AXI BRESP fault -> CSR 0x7E4 + Tile-L0 flash-invalidate!
        if (dmem_b_err_c) begin
          stb_bus_err_q     <= 1'b1;
          stb_b_err_pulse_q <= 1'b1;
          stb_err_adr_q     <= stb_dr_adr_q;
        end
        next_hd_v = stb_head_q + 2'd1;
        if (!stb_enq_c || (stb_tail_q != stb_head_q)) begin
          stb_valid_q[stb_head_q] <= 1'b0;
        end
        stb_head_q    <= next_hd_v;
        stb_aw_sent_q <= 1'b0;
        stb_w_sent_q  <= 1'b0;
        if ((stb_cnt_q > 3'd1) && !(stb_coal_c && (stb_prev_tail_c == next_hd_v))) begin
          stb_wr_active_q <= 1'b1;
          stb_dr_adr_q    <= stb_adr_q[next_hd_v];
          stb_dr_dat_q    <= stb_dat_q[next_hd_v];
          stb_dr_sel_q    <= stb_sel_q[next_hd_v];
        end else begin
          stb_wr_active_q <= 1'b0;
        end
      end else if (stb_wr_active_q) begin
        if (!stb_aw_sent_q && dmem_awready_i) stb_aw_sent_q <= 1'b1;
        if (!stb_w_sent_q  && dmem_wready_i)  stb_w_sent_q  <= 1'b1;
      end else if (!stb_empty_w && !np_mem_aw_sent_q && !np_mem_w_sent_q && !lsu_aw_sent_q && !lsu_w_sent_q) begin
        stb_wr_active_q <= 1'b1;
        stb_aw_sent_q   <= 1'b0;
        stb_w_sent_q    <= 1'b0;
        stb_dr_adr_q    <= stb_adr_q[stb_head_q];
        stb_dr_dat_q    <= stb_dat_q[stb_head_q];
        stb_dr_sel_q    <= stb_sel_q[stb_head_q];
      end

      stb_cnt_q <= stb_cnt_q + (stb_enq_c ? 3'd1 : 3'd0) - (stb_pop_c ? 3'd1 : 3'd0);
`endif

      // ---- PTW Physical Read Channel Tracking (Highest Priority, Bypasses L1D/L0) ----
      if (ptw_ar_sent_q) begin
        if (dmem_rvalid_i) ptw_ar_sent_q <= 1'b0;
      end else if (ptw_ar_go_c && dmem_arready_i) begin
        ptw_ar_sent_q <= 1'b1;
      end

      // ---- Auxiliary Guest Read Tracking (0-Cycle Bypass when !d_xl_en_c; Translated when d_xl_en_c) ----
      if (g_rd_active_q) begin
        if (!g_ar_sent_q && dmem_arready_i) g_ar_sent_q <= 1'b1;
        if (g_ar_sent_q && dmem_rvalid_i) begin
          g_rd_active_q <= 1'b0;
          g_ar_sent_q   <= 1'b0;
        end
      end else if (g_ar_sel_c) begin
        g_rd_active_q <= 1'b1;
        g_ar_sent_q   <= dmem_arready_i;
      end

      unique case (g_st_q)
        G_IDLE: begin
          if (g_xl_start_c) begin
`ifndef GOWIN_FPGA_FIT
            g_va_q <= {g_wb_adr_i[63:3], 3'b000};
`endif
            g_st_q <= G_XL;
          end
        end
        G_XL: begin
          if (!d_sv39_en_c) begin
            if (!d_bare_pmp_c || (dmmu_pmp_gnt_c && dmmu_byp_pmp_ok_i)) begin
`ifndef GOWIN_FPGA_FIT
              g_pa_q   <= g_va_q;
`endif
              g_pbmt_q <= 2'b00;
              g_st_q   <= G_AR;
            end else if (dmmu_pmp_gnt_c) begin
              g_err_cause_q <= 4'd5;
              g_st_q        <= G_ERR;
            end
          end else if (dmmu_rsp_valid_i) begin
            if (dmmu_rsp_fault_i) begin
              g_err_cause_q <= dmmu_rsp_cause_i;
              g_st_q        <= G_ERR;
            end else begin
`ifndef GOWIN_FPGA_FIT
              g_pa_q   <= dmmu_rsp_pa_i;
`endif
              g_pbmt_q <= dmmu_rsp_pbmt_i;
              g_st_q   <= G_AR;
            end
          end
        end
        G_AR: begin
          if (g_xl_ar_go_c && dmem_arready_i) g_st_q <= G_R;
        end
        G_R: begin
          if (dmem_rvalid_i) g_st_q <= G_IDLE;
        end
        G_ERR: begin
          g_st_q <= G_IDLE;
        end
        default: g_st_q <= G_IDLE;
      endcase

      // ---- NPIPE Stages 5 & 6 (MEM / WB with EX-Launched L0 + Zero-Stall MUL + Inline Split!) ----
      if (np_enter_i || np_flush_mem_i) begin
`ifdef GOWIN_FPGA_FIT
        mem_v_q          <= 1'b0;
`else
        mem_q.valid      <= 1'b0;
        mem_q.p1_valid   <= 1'b0;
        mem_swap_err_q   <= 1'b0;
`endif
        np_xl_st_q       <= XL_WAIT0;
`ifdef GOWIN_FPGA_FIT
        np_pmp_chk_done_q<= 1'b0;
        np_pmp_chk_ok_q  <= 1'b0;
`endif
        np_mem_miss_q    <= 1'b0;
        np_mem_ar_sent_q <= 1'b0;
        np_mem_aw_sent_q <= 1'b0;
        np_mem_w_sent_q  <= 1'b0;
        np_split_hi_q    <= 1'b0;
        wb_v_q           <= 1'b0;
        wb_is_fp_ld_q    <= 1'b0;
        wb_fp_is_h_q     <= 1'b0;
        wb_cap_kind_q    <= 2'd0;
`ifndef GOWIN_FPGA_FIT
        wb_p1_v_q        <= 1'b0;
`endif
      end else if (in_npipe_i) begin
`ifndef GOWIN_FPGA_FIT
        if (mem_swap_err_c) begin
          // Opt 3 T2-SWAP precise exception: commit older Pipe-1 (op0) via WB while deferring
          // younger hoisted Pipe-0 (op1) MMU/PMP/AXI fault 1 cycle (keeping mem_q.pc/is_store!).
          mem_q.valid             <= 1'b0;
          mem_q.p1_valid          <= 1'b0;
          mem_q.p0_is_younger_swap<= 1'b0;
          np_xl_st_q              <= XL_WAIT0;
          np_mem_miss_q           <= 1'b0;
          np_mem_ar_sent_q        <= 1'b0;
          np_mem_aw_sent_q        <= 1'b0;
          np_mem_w_sent_q         <= 1'b0;
          np_split_hi_q           <= 1'b0;
          wb_v_q                  <= 1'b1;
          wb_reg_wr_q             <= 1'b0;
          wb_is_fp_ld_q           <= 1'b0;
          wb_fp_is_h_q            <= 1'b0;
          wb_from_guest_q         <= mem_q.from_guest;
          wb_guest_commit_q       <= 1'b0;
          wb_guest_commit2_q      <= 1'b0;
          wb_guest_commit3_q      <= 1'b0;
          wb_guest_extra_ret_q    <= 3'd0;
          wb_cap_kind_q           <= 2'd0;
          wb_p1_v_q               <= 1'b1;
          wb_p1_reg_wr_q          <= mem_q.p1_reg_write;
          wb_p1_rd_bank_q         <= mem_q.p1_rd_bank;
          wb_p1_rd_q              <= mem_q.p1_rd;
          wb_p1_data_q            <= mem_q.p1_alu_res;
          wb_p1_guest_commit_q    <= mem_q.p1_guest_commit;
          wb_p1_guest_extra_ret_q <= mem_q.p1_guest_extra_ret;
          rsv_valid_q             <= 1'b0;
          mem_swap_err_q          <= 1'b1;
          mem_swap_err_cause_q    <= np_err_cause_live_c;
          mem_swap_err_tval_q     <= np_err_tval_live_c;
        end else
`endif
        if (np_mem_err_c) begin
`ifdef GOWIN_FPGA_FIT
          mem_v_q          <= 1'b0;
`else
          mem_q.valid      <= 1'b0;
          mem_q.p1_valid   <= 1'b0;
`endif
          np_xl_st_q       <= XL_WAIT0;
`ifdef GOWIN_FPGA_FIT
          np_pmp_chk_done_q<= 1'b0;
          np_pmp_chk_ok_q  <= 1'b0;
`endif
          np_mem_miss_q    <= 1'b0;
          np_mem_ar_sent_q <= 1'b0;
          np_mem_aw_sent_q <= 1'b0;
          np_mem_w_sent_q  <= 1'b0;
          np_split_hi_q    <= 1'b0;
          wb_v_q           <= 1'b0;
          wb_is_fp_ld_q    <= 1'b0;
          wb_fp_is_h_q     <= 1'b0;
          wb_cap_kind_q    <= 2'd0;
`ifndef GOWIN_FPGA_FIT
          wb_p1_v_q        <= 1'b0;
`endif
          rsv_valid_q      <= 1'b0;
        end else begin
          // v5.5 NPIPE Sv39 Beat-0 / Beat-1 Translation Latch (atomic before any Beat-0 memory op!)
`ifdef GOWIN_FPGA_FIT
          if (np_pmp_need_c && !g_xl_owns_c && !np_xl_need_c && !lsu_xl_req_c && dmmu_pmp_gnt_i) begin
            np_pmp_chk_done_q <= 1'b1;
            np_pmp_chk_ok_q   <= dmmu_byp_pmp_ok_i;
          end
`endif
          if (np_udtlb_ok_c) begin
`ifndef GOWIN_FPGA_FIT
            np_pa0_q   <= dmmu_udtlb_pa_i;
`endif
            np_pbmt0_q <= dmmu_udtlb_pbmt_i;
            np_xl_st_q <= XL_DONE;
          end else if (np_xl_rsp_ok_c) begin
            if (np_xl_st_q == XL_WAIT0) begin
`ifndef GOWIN_FPGA_FIT
              np_pa0_q   <= dmmu_rsp_pa_i;
`endif
              np_pbmt0_q <= dmmu_rsp_pbmt_i;
              np_xl_st_q <= mem_split_c ? XL_WAIT1 : XL_DONE;
            end else begin
`ifndef GOWIN_FPGA_FIT
              np_pa1_q   <= dmmu_rsp_pa_i;
`endif
              np_pbmt1_q <= dmmu_rsp_pbmt_i;
              np_xl_st_q <= XL_DONE;
            end
          end

          // Fallback MEM L0 probe (when EX 1RW port was busy),
          // plus 1-cycle expiry guard for `r0_valid_q` if `mem_q` ever stalls (e.g. `stb_fwd_partial_c`)!
          if (mem_l0_fb_probe_c) begin
`ifdef GOWIN_FPGA_FIT
            mem_l0_probed_q <= 1'b1;
            if (l0_req_hit_w && !stb_fwd_partial_c) begin
              mem_l0_hit_q  <= 1'b1;
            end else begin
              mem_l0_hit_q  <= 1'b0;
              np_mem_miss_q <= 1'b1;
            end
          end else if (np_stall_mem_c && mem_l0_probed_q && mem_l0_hit_q) begin
            mem_l0_hit_q  <= 1'b0;
            np_mem_miss_q <= 1'b1;
          end
`else
            mem_q.l0_probed <= 1'b1;
            if (l0_req_hit_w && !stb_fwd_partial_c) begin
              mem_q.l0_hit  <= 1'b1;
            end else begin
              mem_q.l0_hit  <= 1'b0;
              np_mem_miss_q <= 1'b1;
            end
          end else if (np_stall_mem_c && mem_q.l0_probed && mem_q.l0_hit) begin
            mem_q.l0_hit  <= 1'b0;
            np_mem_miss_q <= 1'b1;
          end
`endif

          if (np_mem_ld_go_c && !stb_fwd_full_c && !mem_l0_hit_ready_c && !mem_l0_fill_hit_c) begin
            if (!np_mem_ar_sent_q) begin
              if (np_mem_need_ar_c && dmem_arready_i) np_mem_ar_sent_q <= 1'b1;
            end else if (dmem_rvalid_i) begin
              np_mem_ar_sent_q <= 1'b0;
              if (mem_split_c && !np_split_hi_q) begin
`ifndef GOWIN_FPGA_FIT
                np_split_lo_q <= dmem_rdata_i;
`endif
                np_split_hi_q <= 1'b1;
              end else begin
                np_split_hi_q <= 1'b0;
                np_mem_miss_q <= 1'b0;
              end
            end
          end else if (np_mem_np_st_c) begin
            if (np_mem_need_aw_c) begin
              if (!np_mem_aw_sent_q && dmem_awready_i) np_mem_aw_sent_q <= 1'b1;
              if (!np_mem_w_sent_q  && dmem_wready_i)  np_mem_w_sent_q  <= 1'b1;
            end
            if (np_mem_aw_sent_q && np_mem_w_sent_q && dmem_bvalid_i) begin
              np_mem_aw_sent_q <= 1'b0;
              np_mem_w_sent_q  <= 1'b0;
              rsv_valid_q      <= 1'b0;
              if (mem_split_c && !np_split_hi_q) begin
                np_split_hi_q <= 1'b1;
              end else begin
                np_split_hi_q <= 1'b0;
              end
            end
          end else if (np_mem_post_st_c && stb_space_ok_c) begin
            rsv_valid_q <= 1'b0;
          end

          // Advance MEM -> WB (100% pure-FF wb_data_q & wb_p1_data_q!) & latch EX -> MEM
          if (!np_stall_mem_c) begin
            wb_v_q            <= mem_q.valid;
            wb_reg_wr_q       <= mem_q.reg_write;
            wb_is_fp_ld_q     <= mem_q.valid && mem_q.is_fp_ld;
            wb_fp_is_h_q      <= mem_q.fp_is_h;
            wb_rd_bank_q      <= mem_q.rd_bank;
            wb_rd_q           <= mem_q.rd;
            wb_from_guest_q      <= mem_q.from_guest;
            wb_guest_commit_q    <= mem_q.guest_commit;
            wb_guest_commit2_q   <= mem_q.guest_commit2;
            wb_guest_commit3_q   <= mem_q.guest_commit3;
            wb_guest_extra_ret_q <= mem_q.guest_extra_ret;
            wb_cap_kind_q        <= (mem_q.valid && (mem_q.is_load || mem_q.is_mul)) ? mem_q.cap_kind : 2'd0;
`ifndef GOWIN_FPGA_FIT
            wb_data_q            <= mem_q.is_load ? mem_ld_fin_c
                                  : mem_q.is_mul  ? ((mem_q.from_guest && mem_q.zext32) ? {32'd0, np_mul_res_i[31:0]} : np_mul_res_i)
                                                  : mem_q.alu_res;
            wb_p1_v_q            <= mem_q.valid && mem_q.p1_valid;
            wb_p1_reg_wr_q       <= mem_q.p1_reg_write;
            wb_p1_rd_bank_q      <= mem_q.p1_rd_bank;
            wb_p1_rd_q           <= mem_q.p1_rd;
            wb_p1_data_q         <= mem_q.p1_alu_res;
            wb_p1_guest_commit_q    <= mem_q.p1_guest_commit;
            wb_p1_guest_extra_ret_q <= mem_q.p1_guest_extra_ret;

            mem_q             <= ex_to_mem_i;
`else
            mem_v_q           <= ex_to_mem_i.valid;
            mem_l0_probed_q   <= ex_to_mem_i.l0_probed;
            mem_l0_hit_q      <= ex_to_mem_i.l0_hit;
`endif
            np_xl_st_q        <= XL_WAIT0;
`ifdef GOWIN_FPGA_FIT
            np_pmp_chk_done_q <= 1'b0;
            np_pmp_chk_ok_q   <= 1'b0;
`endif
            np_mem_miss_q     <= 1'b0;
            np_mem_ar_sent_q  <= 1'b0;
            np_mem_aw_sent_q  <= 1'b0;
            np_mem_w_sent_q   <= 1'b0;
            np_split_hi_q     <= 1'b0;
          end else begin
            wb_v_q        <= 1'b0;
            wb_is_fp_ld_q <= 1'b0;
            wb_fp_is_h_q  <= 1'b0;
            wb_cap_kind_q <= 2'd0;
`ifndef GOWIN_FPGA_FIT
            wb_p1_v_q     <= 1'b0;
`endif
          end
        end
      end else begin
        wb_v_q        <= 1'b0;
        wb_is_fp_ld_q <= 1'b0;
        wb_fp_is_h_q  <= 1'b0;
        wb_cap_kind_q <= 2'd0;
`ifndef GOWIN_FPGA_FIT
        wb_p1_v_q     <= 1'b0;
`endif
      end

      // ---- Primary 1.0-LSU (Scalar / Unaligned / AMO / VMEM over Split AXI4!) ----
      if (amo_casq_wb2_q) begin
        // [A0-P2-03]: AMOCAS.Q Beat-2 GPR writeback (`rd|1 <= old_hi`) over existing single lsu_rdata_o port!
        amo_casq_wb2_q <= 1'b0;
        lsu_done_o     <= 1'b1;
        lsu_is_vmem_o  <= 1'b0;
        lsu_rd_bank_o  <= 4'd0;
        lsu_rd_o       <= dmem_rd_q | 5'd1;
        lsu_to_rf_o    <= (dmem_rd_q != 5'd0);
        lsu_rdata_o    <= dmem_wdat_hi_q;
      end else unique case (lsu_st_q)
        LSU_IDLE: begin
          lsu_ar_sent_q <= 1'b0;
          lsu_aw_sent_q <= 1'b0;
          lsu_w_sent_q  <= 1'b0;
          lsu_xl_st_q   <= XL_WAIT0;
          if (scalar_req_i.valid) begin
            dmem_we_q       <= scalar_req_i.we;
            dmem_adr_q      <= scalar_req_i.adr;
            dmem_wdat_q     <= sh_st128_c[63:0];
`ifndef GOWIN_FPGA_FIT
            dmem_wdat_hi_q  <= sh_st128_c[127:64];
`endif
            dmem_sel_q      <= scalar_req_i.sel;
            dmem_sel_hi_q   <= scalar_req_i.sel_hi;
            dmem_size_q     <= scalar_req_i.size;
            dmem_signed_q   <= scalar_req_i.is_signed;
            dmem_rd_bank_q  <= scalar_req_i.rd_bank;
            dmem_rd_q       <= scalar_req_i.rd;
            dmem_zext32_q   <= scalar_req_i.zext32;
            dmem_is_lr_q    <= scalar_req_i.is_lr;
            dmem_is_sc_q    <= scalar_req_i.is_sc;
            dmem_split_q    <= scalar_req_i.is_split;
            dmem_hi_beat_q  <= 1'b0;
            dmem_orig_off_q <= scalar_req_i.orig_off;
            dmem_i08_oob_q  <= scalar_req_i.i08_oob;
`ifndef GOWIN_FPGA_FIT
            dmem_i08_tval_q <= scalar_req_i.i08_tval;
`endif
            amo_op_q        <= scalar_req_i.amo_op;
            amo_is_cas_q    <= scalar_req_i.is_cas;
            amo_is_casq_q   <= scalar_req_i.is_casq;
            amo_cas_lat_q   <= 1'b0;
            amo_cas_lo_eq_q <= 1'b0;
`ifndef GOWIN_FPGA_FIT
            amo_operand_q   <= scalar_req_i.amo_operand;
`endif
            if ((scalar_req_i.we && !scalar_req_i.is_sc) || scalar_req_i.is_amo) rsv_valid_q <= 1'b0;
            if (scalar_req_i.is_lr) lr_snp_poison_q <= 1'b0;
            lsu_st_q        <= scalar_req_i.is_amo ? LSU_AMO_RD : LSU_DMEM_WB;
          end else if (vmem_req_i.valid) begin
            dmem_i08_oob_q    <= vmem_req_i.i08_oob;
`ifndef GOWIN_FPGA_FIT
            dmem_i08_tval_q   <= vmem_req_i.i08_tval;
`endif
            vmem_we_q         <= vmem_req_i.we;
            vmem_fast128_q    <= vmem_req_i.fast128;
            vmem_from_guest_q <= vmem_req_i.from_guest;
            vmem_mask_en_q    <= vmem_req_i.mask_en;
            vmem_eew_q        <= vmem_req_i.eew;
            vmem_vreg_q       <= vmem_req_i.vreg;
            dmem_adr_q        <= vmem_req_i.addr;
`ifndef GOWIN_FPGA_FIT
            amo_operand_q     <= vmem_req_i.stride;
`endif
            vmem_idx_q        <= 5'd0;
            vmem_cnt_q        <= vmem_req_i.cnt;
            vmem_start_q      <= vmem_req_i.vstart;
            vmem_subhi_q      <= 1'b0;
`ifndef GOWIN_FPGA_FIT
            amo_cas_exp_q     <= vmem_req_i.guest_eff;
`endif
            vmem_guest_off_q  <= vmem_req_i.guest_off;
            vmem_guest_wrap_q <= vmem_req_i.guest_wrap;
            vmem_guest_chk2_q <= vmem_req_i.guest_chk2;
            if (vmem_req_i.we) rsv_valid_q <= 1'b0;
            lsu_st_q          <= LSU_VMEM_PREP;
          end
        end

        LSU_DMEM_WB: begin
          if (dmem_i08_oob_q) begin
            dmem_i08_oob_q   <= 1'b0;
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_err_o        <= 1'b1;
            lsu_err_is_oob_o <= 1'b1;
            lsu_err_we_o     <= dmem_we_q;
            lsu_err_tval_o   <= dmem_i08_tval_q;
            lsu_err_cause_o  <= dmem_we_q ? 4'd7 : 4'd5;
            lsu_is_vmem_o    <= 1'b0;
            lsu_st_q         <= LSU_IDLE;
          end else if (lsu_xl_rsp_err_c || lsu_bare_pmp_err_c) begin
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_err_o        <= 1'b1;
            lsu_err_is_oob_o <= 1'b0;
            lsu_err_we_o     <= dmem_we_q;
            lsu_err_tval_o   <= lsu_xl_rsp_err_c ? dmmu_rsp_tval_i : dmem_adr_q;
            lsu_err_cause_o  <= lsu_xl_rsp_err_c ? dmmu_rsp_cause_i : (dmem_we_q ? 4'd7 : 4'd5);
            lsu_is_vmem_o    <= 1'b0;
            lsu_st_q         <= LSU_IDLE;
          end else if (lsu_xl_rsp_ok_c) begin
            if (lsu_xl_st_q == XL_WAIT0) begin
`ifndef GOWIN_FPGA_FIT
              lsu_pa0_q   <= dmmu_rsp_pa_i;
`endif
              lsu_pbmt0_q <= dmmu_rsp_pbmt_i;
              lsu_xl_st_q <= lsu_need_b1_c ? XL_WAIT1 : XL_DONE;
            end else begin
`ifndef GOWIN_FPGA_FIT
              lsu_pa1_q   <= dmmu_rsp_pa_i;
`endif
              lsu_pbmt1_q <= dmmu_rsp_pbmt_i;
              lsu_xl_st_q <= XL_DONE;
            end
          end else if (!lsu_xl_done_c) begin
            // Wait for Sv39 Beat-0/Beat-1 translation
          end else if (dmem_post_stb_c) begin
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_is_vmem_o    <= 1'b0;
            lsu_st_q         <= LSU_IDLE;
          end else if (!dmem_we_q) begin
            if (!lsu_ar_sent_q) begin
              if (lsu_rd_need_c && dmem_arready_i) lsu_ar_sent_q <= 1'b1;
            end else if (dmem_rvalid_i) begin
              lsu_ar_sent_q <= 1'b0;
              if (dmem_r_err_c) begin
                rsv_valid_q      <= 1'b0;
                lsu_done_o       <= 1'b1;
                lsu_err_o        <= 1'b1;
                lsu_err_is_oob_o <= 1'b0;
                lsu_err_we_o     <= 1'b0;
                lsu_err_tval_o   <= dmem_adr_q;
                lsu_err_cause_o  <= 4'd5;
                lsu_is_vmem_o    <= 1'b0;
                lsu_st_q         <= LSU_IDLE;
              end else if (dmem_split_q) begin
`ifndef GOWIN_FPGA_FIT
                dmem_lo_q      <= dmem_rdata_i;
`endif
                dmem_adr_q     <= dmem_adr_p8_c;
                dmem_split_q   <= 1'b0;
                dmem_hi_beat_q <= 1'b1;
              end else begin
                lsu_done_o    <= 1'b1;
                lsu_is_vmem_o <= 1'b0;
                lsu_rd_bank_o <= dmem_rd_bank_q;
                lsu_rd_o      <= dmem_rd_q;
                lsu_rdata_o   <= dmem_zext32_q ? {32'd0, dmem_ext_c[31:0]} : dmem_ext_c;
                lsu_to_rf_o   <= !((dmem_rd_bank_q[3:1] == 3'd0) && (dmem_rd_q == 5'd0));
                if (dmem_is_lr_q) begin
                  rsv_valid_q    <= !(lr_snp_poison_q || lsu_snp_hit_cur_c);
`ifndef GOWIN_FPGA_FIT
                  rsv_addr_q     <= lsu_pa_w32_c;
                  rsv_is_dword_q <= (dmem_size_q == 3'b011);
`endif
                end
                lsu_st_q <= LSU_IDLE;
              end
            end
          end else if (dmem_split_st_pre_err_c) begin
            // [A0-P1-03]: Fault unaligned 2-beat store atomically BEFORE Beat-0 AXI mutation!
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_err_o        <= 1'b1;
            lsu_err_is_oob_o <= 1'b0;
            lsu_err_we_o     <= 1'b1;
            lsu_err_tval_o   <= dm_sp_bad_c[0] ? dmem_adr_q : dmem_adr_p8_c;
            lsu_err_cause_o  <= 4'd7;
            lsu_is_vmem_o    <= 1'b0;
            lsu_st_q         <= LSU_IDLE;
          end else if (dmem_sc_fail_c) begin
            // [P0-CORE-SC-FAULT]: Sv39 + PMP passed, PA reservation missed -> suppress AXI write & return 1!
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_is_vmem_o    <= 1'b0;
            lsu_rd_bank_o    <= dmem_rd_bank_q;
            lsu_rd_o         <= dmem_rd_q;
            lsu_to_rf_o      <= !((dmem_rd_bank_q[3:1] == 3'd0) && (dmem_rd_q == 5'd0));
            lsu_rdata_o      <= 64'd1;
            lsu_st_q         <= LSU_IDLE;
          end else begin
            // Write beat (non-posted: MMIO, SC, Svpbmt NC/IO, or unaligned split store)
            if (lsu_wr_need_c) begin
              if (!lsu_aw_sent_q && dmem_awready_i) lsu_aw_sent_q <= 1'b1;
              if (!lsu_w_sent_q  && dmem_wready_i)  lsu_w_sent_q  <= 1'b1;
            end
            if (lsu_aw_sent_q && lsu_w_sent_q && dmem_bvalid_i) begin
              lsu_aw_sent_q <= 1'b0;
              lsu_w_sent_q  <= 1'b0;
              if (dmem_b_err_c) begin
                rsv_valid_q      <= 1'b0;
                lsu_done_o       <= 1'b1;
                lsu_err_o        <= 1'b1;
                lsu_err_is_oob_o <= 1'b0;
                lsu_err_we_o     <= 1'b1;
                lsu_err_tval_o   <= dmem_adr_q;
                lsu_err_cause_o  <= 4'd7;
                lsu_is_vmem_o    <= 1'b0;
                lsu_st_q         <= LSU_IDLE;
              end else if (dmem_split_q) begin
                dmem_adr_q     <= dmem_adr_p8_c;
                dmem_wdat_q    <= dmem_wdat_hi_q;
                dmem_sel_q     <= dmem_sel_hi_q;
                dmem_split_q   <= 1'b0;
                dmem_hi_beat_q <= 1'b1;
              end else begin
                if (dmem_is_sc_q) rsv_valid_q <= 1'b0;
                lsu_done_o    <= 1'b1;
                lsu_is_vmem_o <= 1'b0;
                lsu_rd_bank_o <= dmem_rd_bank_q;
                lsu_rd_o      <= dmem_rd_q;
                if (dmem_is_sc_q) begin
                  lsu_to_rf_o <= !((dmem_rd_bank_q[3:1] == 3'd0) && (dmem_rd_q == 5'd0));
                  lsu_rdata_o <= 64'd0;
                end
                lsu_st_q <= LSU_IDLE;
              end
            end
          end
        end

        LSU_AMO_RD: begin
          if (lsu_ar_sent_q && !amo_cas_lat_q) begin
            amo_cas_lat_q <= 1'b1;
`ifndef GOWIN_FPGA_FIT
            amo_cas_exp_q <= amo_rd_val_i;
`endif
          end
          if (lsu_xl_rsp_err_c || lsu_bare_pmp_err_c) begin
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_err_o        <= 1'b1;
            lsu_err_is_oob_o <= 1'b0;
            lsu_err_we_o     <= 1'b1;
            lsu_err_tval_o   <= lsu_xl_rsp_err_c ? dmmu_rsp_tval_i
                              : ((lsu_bare_2b_c && (lsu_xl_st_q == XL_WAIT1)) ? lsu_va1_c : lsu_va0_c);
            lsu_err_cause_o  <= lsu_xl_rsp_err_c ? dmmu_rsp_cause_i : 4'd7;
            lsu_is_vmem_o    <= 1'b0;
            lsu_st_q         <= LSU_IDLE;
          end else if (lsu_xl_rsp_ok_c) begin
            if (lsu_xl_st_q == XL_WAIT0) begin
`ifndef GOWIN_FPGA_FIT
              lsu_pa0_q   <= dmmu_rsp_pa_i;
`endif
              lsu_pbmt0_q <= dmmu_rsp_pbmt_i;
              lsu_xl_st_q <= lsu_need_b1_c ? XL_WAIT1 : XL_DONE;
            end else begin
`ifndef GOWIN_FPGA_FIT
              lsu_pa1_q   <= dmmu_rsp_pa_i;
`endif
              lsu_pbmt1_q <= dmmu_rsp_pbmt_i;
              lsu_xl_st_q <= XL_DONE;
            end
          end else if (d_bare_pmp_c && lsu_bare_2b_c && lsu_pmp_need_c && !g_xl_owns_c && dmmu_pmp_gnt_c) begin
            lsu_xl_st_q <= (lsu_xl_st_q == XL_WAIT0) ? XL_WAIT1 : XL_DONE;
          end else if (!lsu_xl_done_c) begin
            // Wait for Sv39/PMP check before issuing AMO read
          end else if (!lsu_ar_sent_q) begin
            if (lsu_rd_need_c && dmem_arready_i) lsu_ar_sent_q <= 1'b1;
          end else if (dmem_rvalid_i) begin
            lsu_ar_sent_q <= 1'b0;
            if (dmem_r_err_c) begin
              lsu_done_o       <= 1'b1;
              lsu_err_o        <= 1'b1;
              lsu_err_is_oob_o <= 1'b0;
              lsu_err_we_o     <= 1'b1;
              lsu_err_tval_o   <= dmem_adr_q;
              lsu_err_cause_o  <= 4'd7;
              lsu_is_vmem_o    <= 1'b0;
              lsu_st_q         <= LSU_IDLE;
            end else begin
`ifndef GOWIN_FPGA_FIT
              if (amo_is_casq_q && dmem_hi_beat_q) dmem_wdat_hi_q <= dmem_rdata_i;
              else                                 dmem_lo_q      <= dmem_rdata_i;
`endif
              lsu_st_q <= LSU_AMO_CALC;
            end
          end
        end

        LSU_AMO_CALC: begin
          if (amo_is_casq_q && !dmem_hi_beat_q) begin
            // [A0-P2-03]: AMOCAS.Q Beat-0 compare via shared u_amo_alu -> advance to Beat-1 read!
            amo_cas_lo_eq_q <= !amo_cas_no_wr_w;
            dmem_adr_q[3]   <= 1'b1;
            dmem_hi_beat_q  <= 1'b1;
            amo_cas_lat_q   <= 1'b0;
            lsu_st_q        <= LSU_AMO_RD;
          end else if (amo_is_casq_q) begin
            if (!(amo_cas_lo_eq_q && !amo_cas_no_wr_w)) begin
              // Ratified Zacas failed AMOCAS.Q: skip BOTH AXI writes, 2-cycle WB {old_lo, old_hi}!
              lsu_rd_bank_o  <= 4'd0;
              lsu_rd_o       <= dmem_rd_q;
              lsu_to_rf_o    <= (dmem_rd_q != 5'd0);
              lsu_rdata_o    <= dmem_lo_q;
              amo_casq_wb2_q <= 1'b1;
              lsu_st_q       <= LSU_IDLE;
            end else begin
              // Matched both 64b halves: write Beat-0 (swap_lo = amo_new_win_w) to addr+0!
              dmem_adr_q[3]  <= 1'b0;
              dmem_hi_beat_q <= 1'b0;
              dmem_wdat_q    <= amo_new_win_w;
              dmem_sel_q     <= 8'hFF;
              lsu_st_q       <= LSU_AMO_WR;
            end
          end else if (amo_cas_no_wr_w) begin
            // Ratified Zacas failed-CAS: skip AXI AW/W and L0 write completely (0 side effects on RO/DMA)!
            lsu_done_o    <= 1'b1;
            lsu_is_vmem_o <= 1'b0;
            lsu_rd_bank_o <= 4'd0;
            lsu_rd_o      <= dmem_rd_q;
            lsu_to_rf_o   <= (dmem_rd_q != 5'd0);
            lsu_rdata_o   <= dmem_ext_c;
            lsu_st_q      <= LSU_IDLE;
          end else begin
            dmem_wdat_q <= amo_new_win_w;
            lsu_st_q    <= LSU_AMO_WR;
          end
        end

        LSU_AMO_WR: begin
          if (lsu_wr_need_c) begin
            if (!lsu_aw_sent_q && dmem_awready_i) lsu_aw_sent_q <= 1'b1;
            if (!lsu_w_sent_q  && dmem_wready_i)  lsu_w_sent_q  <= 1'b1;
          end
          if (lsu_aw_sent_q && lsu_w_sent_q && dmem_bvalid_i) begin
            lsu_aw_sent_q <= 1'b0;
            lsu_w_sent_q  <= 1'b0;
            if (dmem_b_err_c) begin
              lsu_done_o       <= 1'b1;
              lsu_is_vmem_o    <= 1'b0;
              lsu_err_o        <= 1'b1;
              lsu_err_is_oob_o <= 1'b0;
              lsu_err_we_o     <= 1'b1;
              lsu_err_tval_o   <= dmem_adr_q;
              lsu_err_cause_o  <= 4'd7;
              lsu_st_q         <= LSU_IDLE;
            end else if (amo_is_casq_q && !dmem_hi_beat_q) begin
              // [A0-P2-03]: AMOCAS.Q Beat-0 write done -> issue Beat-1 write (swap_hi -> addr+8)
              dmem_adr_q[3]  <= 1'b1;
              dmem_wdat_q    <= amo_rs2_hi_i;
              dmem_hi_beat_q <= 1'b1;
            end else if (amo_is_casq_q) begin
              // [A0-P2-03]: AMOCAS.Q Beat-1 write done -> 2-cycle WB {old_lo, old_hi}
              lsu_rd_bank_o  <= 4'd0;
              lsu_rd_o       <= dmem_rd_q;
              lsu_to_rf_o    <= (dmem_rd_q != 5'd0);
              lsu_rdata_o    <= dmem_lo_q;
              amo_casq_wb2_q <= 1'b1;
              lsu_st_q       <= LSU_IDLE;
            end else begin
              lsu_done_o    <= 1'b1;
              lsu_is_vmem_o <= 1'b0;
              lsu_rd_bank_o <= 4'd0;
              lsu_rd_o      <= dmem_rd_q;
              lsu_to_rf_o   <= (dmem_rd_q != 5'd0);
              lsu_rdata_o   <= dmem_ext_c;
              lsu_st_q      <= LSU_IDLE;
            end
          end
        end

        LSU_VMEM_PREP: begin
`ifndef GOWIN_FPGA_FIT
          vmem_buf_q <= vmem_vrf_rdata_i;
`endif
          if (dmem_i08_oob_q) begin
            dmem_i08_oob_q    <= 1'b0;
            vmem_guest_chk2_q <= 1'b0;
            rsv_valid_q       <= 1'b0;
            lsu_done_o        <= 1'b1;
            lsu_err_o         <= 1'b1;
            lsu_err_is_oob_o  <= 1'b1;
            lsu_err_we_o      <= vmem_we_q;
            lsu_err_tval_o    <= dmem_i08_tval_q;
            lsu_err_cause_o   <= vmem_we_q ? 4'd7 : 4'd5;
            lsu_is_vmem_o     <= 1'b1;
            lsu_st_q          <= LSU_IDLE;
          end else if (vmem_from_guest_q && vmem_guest_chk2_q) begin
            vmem_guest_chk2_q <= 1'b0;
            dmem_i08_oob_q    <= (vmem_chk2_oob_i || vmem_guest_wrap_q);
`ifndef GOWIN_FPGA_FIT
            dmem_i08_tval_q   <= amo_cas_exp_q + {32'd0, vmem_guest_off_q};
`endif
            lsu_xl_st_q       <= XL_WAIT0;
            lsu_st_q          <= LSU_VMEM_WB;
          end else if (vmem_cnt_q == 5'd0) begin
            lsu_done_o    <= 1'b1;
            lsu_is_vmem_o <= 1'b1;
            lsu_st_q      <= LSU_IDLE;
          end else begin
            lsu_xl_st_q <= XL_WAIT0;
            lsu_st_q    <= LSU_VMEM_WB;
          end
        end

        LSU_VMEM_WB: begin
          if (dmem_i08_oob_q) begin
            dmem_i08_oob_q   <= 1'b0;
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_err_o        <= 1'b1;
            lsu_err_is_oob_o <= 1'b1;
            lsu_err_we_o     <= vmem_we_q;
            lsu_err_tval_o   <= dmem_i08_tval_q;
            lsu_err_cause_o  <= vmem_we_q ? 4'd7 : 4'd5;
            lsu_is_vmem_o    <= 1'b1;
            lsu_st_q         <= LSU_IDLE;
          end else if (!vmem_elem_active_c && !lsu_ar_sent_q && !lsu_aw_sent_q && !lsu_w_sent_q) begin
            if ((vmem_idx_q + 5'd1) >= vmem_cnt_q) begin
              if (vmem_we_q) begin
                lsu_done_o    <= 1'b1;
                lsu_is_vmem_o <= 1'b1;
                lsu_st_q      <= LSU_IDLE;
              end else begin
                vmem_cnt_q <= 5'd0;
                lsu_st_q   <= LSU_VMEM_PREP;
              end
            end else begin
              vmem_idx_q  <= vmem_idx_q + 5'd1;
              lsu_xl_st_q <= XL_WAIT0;
`ifdef GOWIN_FPGA_FIT
              dmem_adr_q <= dmem_adr_pstr_c;
`else
              dmem_adr_q <= dmem_adr_q + amo_operand_q;
`endif
            end
          end else if (lsu_xl_rsp_err_c || lsu_bare_pmp_err_c) begin
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_err_o        <= 1'b1;
            lsu_err_is_oob_o <= 1'b0;
            lsu_err_we_o     <= vmem_we_q;
            lsu_err_tval_o   <= lsu_xl_rsp_err_c ? dmmu_rsp_tval_i
                              : ((lsu_bare_2b_c && (lsu_xl_st_q == XL_WAIT1)) ? lsu_va1_c : lsu_va0_c);
            lsu_err_cause_o  <= lsu_xl_rsp_err_c ? dmmu_rsp_cause_i : (vmem_we_q ? 4'd7 : 4'd5);
            lsu_is_vmem_o    <= 1'b1;
            lsu_st_q         <= LSU_IDLE;
          end else if (lsu_xl_rsp_ok_c) begin
            if (lsu_xl_st_q == XL_WAIT0) begin
`ifndef GOWIN_FPGA_FIT
              lsu_pa0_q   <= dmmu_rsp_pa_i;
`endif
              lsu_pbmt0_q <= dmmu_rsp_pbmt_i;
              lsu_xl_st_q <= lsu_need_b1_c ? XL_WAIT1 : XL_DONE;
            end else begin
`ifndef GOWIN_FPGA_FIT
              lsu_pa1_q   <= dmmu_rsp_pa_i;
`endif
              lsu_pbmt1_q <= dmmu_rsp_pbmt_i;
              lsu_xl_st_q <= XL_DONE;
            end
          end else if (d_bare_pmp_c && lsu_bare_2b_c && lsu_pmp_need_c && !g_xl_owns_c && dmmu_pmp_gnt_c) begin
            lsu_xl_st_q <= (lsu_xl_st_q == XL_WAIT0) ? XL_WAIT1 : XL_DONE;
          end else if (!lsu_xl_done_c) begin
            // Wait for active VMEM element translation/PMP check
          end else if (!vmem_we_q) begin
            if (!lsu_ar_sent_q) begin
              if (lsu_rd_need_c && dmem_arready_i) lsu_ar_sent_q <= 1'b1;
            end else if (dmem_rvalid_i) begin
              lsu_ar_sent_q <= 1'b0;
              if (dmem_r_err_c) begin
                rsv_valid_q      <= 1'b0;
                lsu_done_o       <= 1'b1;
                lsu_err_o        <= 1'b1;
                lsu_err_is_oob_o <= 1'b0;
                lsu_err_we_o     <= 1'b0;
                lsu_err_tval_o   <= dmem_adr_q;
                lsu_err_cause_o  <= 4'd5;
                lsu_is_vmem_o    <= 1'b1;
                lsu_st_q         <= LSU_IDLE;
              end else if (vmem_fast128_q) begin
                if (vmem_idx_q[0] || (vmem_cnt_q == 5'd1)) begin
                  vmem_vpu_cnt_inc_o <= 1'b1;
`ifndef GOWIN_FPGA_FIT
                  if (vmem_idx_q[0]) vmem_buf_q[127:64] <= dmem_rdata_i;
                  else               vmem_buf_q[63:0]   <= dmem_rdata_i;
`endif
                  vmem_cnt_q         <= 5'd0;
                  lsu_st_q           <= LSU_VMEM_PREP;
                end else begin
`ifndef GOWIN_FPGA_FIT
                  vmem_buf_q[63:0] <= dmem_rdata_i;
`endif
                  vmem_idx_q       <= 5'd1;
`ifdef GOWIN_FPGA_FIT
                  dmem_adr_q       <= dmem_adr_p8_c;
`else
                  dmem_adr_q       <= dmem_adr_q + 64'd8;
`endif
                end
              end else begin
                logic need_hi_v;
                need_hi_v = ({1'b0, dmem_adr_q[2:0]} + size_to_bytes({1'b0, vmem_eew_q})) > 4'd8;
                if (!vmem_subhi_q && need_hi_v) begin
`ifndef GOWIN_FPGA_FIT
                  dmem_lo_q      <= dmem_rdata_i;
`endif
                  vmem_subhi_q   <= 1'b1;
`ifndef GOWIN_FPGA_FIT
                  dmem_wdat_hi_q <= {dmem_adr_q[63:3] + 61'd1, 3'b000};
`endif
                end else begin
`ifndef GOWIN_FPGA_FIT
                  logic [63:0] w64_v;
                  logic [15:0] we16_v;
`endif
                  vmem_subhi_q <= 1'b0;
`ifndef GOWIN_FPGA_FIT
                  unique case (vmem_eew_q)
                    2'd0:    begin w64_v = {8{dmem_raw64_c[7:0]}};  we16_v = 16'h0001 << vmem_idx_q[3:0]; end
                    2'd1:    begin w64_v = {4{dmem_raw64_c[15:0]}}; we16_v = 16'h0003 << {vmem_idx_q[2:0], 1'b0}; end
                    2'd2:    begin w64_v = {2{dmem_raw64_c[31:0]}}; we16_v = 16'h000F << {vmem_idx_q[1:0], 2'b00}; end
                    default: begin w64_v = dmem_raw64_c;            we16_v = vmem_idx_q[0] ? 16'hFF00 : 16'h00FF; end
                  endcase
                  for (int vb = 0; vb < 16; vb = vb + 1) begin
                    if (we16_v[vb]) vmem_buf_q[vb*8 +: 8] <= w64_v[(vb & 7)*8 +: 8];
                  end
`endif
                  if ((vmem_idx_q + 5'd1) >= vmem_cnt_q) begin
                    vmem_vpu_cnt_inc_o <= 1'b1;
                    vmem_cnt_q         <= 5'd0;
                    lsu_st_q           <= LSU_VMEM_PREP;
                  end else begin
                    vmem_idx_q  <= vmem_idx_q + 5'd1;
                    lsu_xl_st_q <= XL_WAIT0;
`ifdef GOWIN_FPGA_FIT
                    dmem_adr_q <= dmem_adr_pstr_c;
`else
                    dmem_adr_q <= dmem_adr_q + amo_operand_q;
`endif
                  end
                end
              end
            end
          end else begin
            // VMEM Write Beat
            if (lsu_wr_need_c) begin
              if (!lsu_aw_sent_q && dmem_awready_i) lsu_aw_sent_q <= 1'b1;
              if (!lsu_w_sent_q  && dmem_wready_i)  lsu_w_sent_q  <= 1'b1;
            end
            if (lsu_aw_sent_q && lsu_w_sent_q && dmem_bvalid_i) begin
              lsu_aw_sent_q <= 1'b0;
              lsu_w_sent_q  <= 1'b0;
              if (dmem_b_err_c) begin
                rsv_valid_q      <= 1'b0;
                lsu_done_o       <= 1'b1;
                lsu_err_o        <= 1'b1;
                lsu_err_is_oob_o <= 1'b0;
                lsu_err_we_o     <= 1'b1;
                lsu_err_tval_o   <= dmem_adr_q;
                lsu_err_cause_o  <= 4'd7;
                lsu_is_vmem_o    <= 1'b1;
                lsu_st_q         <= LSU_IDLE;
              end else if (vmem_fast128_q) begin
                if (vmem_idx_q[0] || (vmem_cnt_q == 5'd1)) begin
                  vmem_vpu_cnt_inc_o <= 1'b1;
                  lsu_done_o         <= 1'b1;
                  lsu_is_vmem_o      <= 1'b1;
                  lsu_st_q           <= LSU_IDLE;
                end else begin
                  vmem_idx_q <= 5'd1;
`ifdef GOWIN_FPGA_FIT
                  dmem_adr_q <= dmem_adr_p8_c;
`else
                  dmem_adr_q <= dmem_adr_q + 64'd8;
`endif
                end
              end else begin
                logic need_hi_v;
                need_hi_v = ({1'b0, dmem_adr_q[2:0]} + size_to_bytes({1'b0, vmem_eew_q})) > 4'd8;
                if (!vmem_subhi_q && need_hi_v) begin
                  vmem_subhi_q   <= 1'b1;
`ifndef GOWIN_FPGA_FIT
                  dmem_wdat_hi_q <= {dmem_adr_q[63:3] + 61'd1, 3'b000};
`endif
                end else begin
                  vmem_subhi_q <= 1'b0;
                  if ((vmem_idx_q + 5'd1) >= vmem_cnt_q) begin
                    vmem_vpu_cnt_inc_o <= 1'b1;
                    lsu_done_o         <= 1'b1;
                    lsu_is_vmem_o      <= 1'b1;
                    lsu_st_q           <= LSU_IDLE;
                  end else begin
                    vmem_idx_q  <= vmem_idx_q + 5'd1;
                    lsu_xl_st_q <= XL_WAIT0;
`ifdef GOWIN_FPGA_FIT
                    dmem_adr_q <= dmem_adr_pstr_c;
`else
                    dmem_adr_q <= dmem_adr_q + amo_operand_q;
`endif
                  end
                end
              end
            end
          end
        end

        default: lsu_st_q <= LSU_IDLE;
      endcase
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_lsu_ok_w = &{1'b0, l0_req_fallback_w, l0_req_hit_way_w, l0_req_data_w,
      l0_req2_hit_w, l0_req2_fallback_w, l0_req2_hit_way_w, l0_req2_data_w, l0_req2_rdata_q_w,
      l0_fill_inst_w, l0_fill_rej_w, l0_fill2_inst_w, l0_fill2_rej_w,
      l0_evict_valid_w, l0_evict_refused_w, l0_evict_pa_line_w, l0_evict_inst_gen_w, l0_evict_ppn_w,
      l0_dbg_valid_w, l0_dbg_spec_w, l0_dbg_pa_line_w, l0_dbg_sector_valid_w,
      l0_dbg_line_inst_gen_w, l0_dbg_line_ver_w, l0_dbg_data_w0_w,
      l0_fill_ctr_w, l0_fill_ref_ctr_w, l0_race_ctr_w, l0_evref_ctr_w,
      dmem_rlast_i, g_wb_we_i, g_wb_dat_i, g_wb_sel_i, mem_q.st_sel,
      g_pa_c[2:0], lsu_pa0_c[2:0], lsu_pa1_c[2:0], ptw_rd_addr_i[2:0]
`ifdef GOWIN_FPGA_FIT
      , RESET_PC, dmmu_udtlb_hit_i, dmmu_udtlb_pa_i, dmmu_udtlb_pbmt_i, dmmu_udtlb_pmp_ok_i,
      dmmu_rsp_pa_i[2:0], g_va_q[2:0],
      mem_d_q, mem_q.p0_is_younger_swap, mem_q.p1_valid, mem_q.p1_reg_write, mem_q.p1_rd_bank, mem_q.p1_rd,
      mem_q.p1_alu_res, mem_q.p1_guest_commit, mem_q.p1_guest_extra_ret
`endif
  };
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_lsu_1p5

// ============================================================================
// mcu_l0_snoop_fill_guard -- v5.6 External Write-DMA Snoop vs. Tile-L0 32B
// Sector Fill-Buffer Race Guard (1 pending sector fill, 24-bit PA[29:6] line).
//   * `cap_ok_o`  : raw capture `cap_i` is accepted ONLY if no snoop is accepted
//                   this cycle AND no snoop was accepted while the read was in
//                   flight (`poison_q`). Rejected captures leave `pend_o`,
//                   `line_o` (and the caller's payload FFs) untouched.
//   * `snp_kill_c`: snoop line == pending line -> pending fill squashed.
//   * `pend_o`    : cleared on `kill_all_i`, `drop_i`, `snp_kill_c`, `fire_i`.
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================
module mcu_l0_snoop_fill_guard (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        kill_all_i,
    input  logic        cap_i,
    input  logic [23:0] cap_line_i,
    input  logic        drop_i,
    input  logic        fire_i,
    input  logic        snoop_i,
    input  logic [23:0] snoop_line_i,
    input  logic        rd_out_i,
    input  logic        rd_ar_hs_i,
    input  logic        rd_rvalid_i,
    output logic        cap_ok_o,
    output logic        pend_o,
    output logic [23:0] line_o
);
  logic        pend_q, poison_q;
  logic [23:0] line_q;
  logic        snp_kill_c;

`ifdef FORMAL_V56_MUT_L0_NO_GUARD
  assign cap_ok_o   = cap_i;
  assign snp_kill_c = 1'b0;
`else
  assign cap_ok_o   = cap_i && !snoop_i && !poison_q;
  assign snp_kill_c = snoop_i && (snoop_line_i == line_q);
`endif
  assign pend_o     = pend_q;
  assign line_o     = line_q;

  // Resetless line tag (qualified by pend_q -> no reset fanout)
  always_ff @(posedge clk_i) begin : ff_guard_line
    if (cap_ok_o) line_q <= cap_line_i;
  end

  always_ff @(posedge clk_i) begin : ff_guard_ctrl
    if (rst_i) begin
      pend_q   <= 1'b0;
      poison_q <= 1'b0;
    end else begin
      if (kill_all_i) begin
        pend_q <= 1'b0;
      end else if (cap_ok_o) begin
        pend_q <= 1'b1;
      end else if (pend_q && (drop_i || snp_kill_c || fire_i)) begin
        pend_q <= 1'b0;
      end

      if (rd_out_i && rd_rvalid_i) begin
        poison_q <= 1'b0;
      end else if (snoop_i && (rd_out_i || rd_ar_hs_i)) begin
        poison_q <= 1'b1;
      end else if (!rd_out_i && !rd_ar_hs_i) begin
        poison_q <= 1'b0;
      end
    end
  end
endmodule : mcu_l0_snoop_fill_guard

`default_nettype wire
`endif // MCU_LSU_1P5_SV_
