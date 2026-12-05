// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/cluster/seq_bus_irq_debug_rand.sv
//
// Wave 23 Track 23-B Suite 2: Constrained-Random Bus, IRQ & Debug UVM Suite.
//
// Drives live RTL:
//   - w4_chimera_mpu_axi4_bridge     (8-beat ARLEN=7/AWLEN=7, stalls, SLVERR/DECERR)
//   - w4_chimera_mpu_tilelink_bridge (concurrent Acquire/Probe/Release 8-beat size=6)
//   - mosaic_aclint + mosaic_plic + mosaic_aplic + mosaic_imsic (6-hart IRQ storms)
//   - mosaic_jtag_dtm + mosaic_debug_dm (IEEE 1149.1 TAP, async CDC, halt/resume,
//     abstract reg/progbuf/mem, 64-bit SBA, CDC busy overrun + recovery)
//
// Includes live SVA protocol monitors for AMBA AXI4 & TileLink TL-C 1.8.1!
// ============================================================================

`ifndef SEQ_BUS_IRQ_DEBUG_RAND_SV_
`define SEQ_BUS_IRQ_DEBUG_RAND_SV_

`default_nettype none

interface bus_irq_dbg_if (input logic clk_i);
  import mosaic_cluster_uvm_pkg::*;

  /* verilator lint_off UNDRIVEN */
  /* verilator lint_off UNUSEDSIGNAL */
  logic rst_i;     // Active-high reset for bridges
  logic rst_ni;    // Active-low reset for SoC IRQ/Debug peripherals

  // Negative-control hooks (strictly 0 in normal runs)
  logic neg_ctrl_inject_axi_drop;
  logic neg_ctrl_inject_tlc_drop;

  // ---- 1. w4_chimera_mpu_axi4_bridge ports ----
  logic        axi_imem_req_valid_i;
  logic        axi_imem_req_ready_o;
  logic [63:0] axi_imem_req_addr_i;
  logic [2:0]  axi_imem_req_size_i;
  logic [1:0]  axi_imem_req_id_i;
  logic [6:0]  axi_imem_req_epoch_i;
  logic        axi_imem_rsp_valid_o;
  logic        axi_imem_rsp_ready_i;
  logic [63:0] axi_imem_rsp_rdata_o;
  logic        axi_imem_rsp_fault_o;
  logic [1:0]  axi_imem_rsp_id_o;
  logic [6:0]  axi_imem_rsp_epoch_o;
  logic [2:0]  axi_imem_rsp_len_o;

  logic        axi_dmem_req_valid_i;
  logic        axi_dmem_req_ready_o;
  logic        axi_dmem_req_we_i;
  logic [63:0] axi_dmem_req_addr_i;
  logic [2:0]  axi_dmem_req_size_i;
  logic [7:0]  axi_dmem_req_wstrb_i;
  logic [63:0] axi_dmem_req_wdata_i;
  logic        axi_dmem_req_amo_i;
  logic [3:0]  axi_dmem_req_amo_op_i;
  logic        axi_dmem_req_aq_i;
  logic        axi_dmem_req_rl_i;
  logic        axi_dmem_rsp_valid_o;
  logic        axi_dmem_rsp_ready_i;
  logic [63:0] axi_dmem_rsp_rdata_o;
  logic        axi_dmem_rsp_fault_o;

  logic [3:0]  m_axi_awid_o;
  logic [63:0] m_axi_awaddr_o;
  logic [7:0]  m_axi_awlen_o;
  logic [2:0]  m_axi_awsize_o;
  logic [1:0]  m_axi_awburst_o;
  logic        m_axi_awlock_o;
  logic [3:0]  m_axi_awcache_o;
  logic [2:0]  m_axi_awprot_o;
  logic [3:0]  m_axi_awqos_o;
  logic        m_axi_awvalid_o;
  logic        m_axi_awready_i;
  logic [63:0] m_axi_wdata_o;
  logic [7:0]  m_axi_wstrb_o;
  logic        m_axi_wlast_o;
  logic        m_axi_wvalid_o;
  logic        m_axi_wready_i;
  logic [3:0]  m_axi_bid_i;
  logic [1:0]  m_axi_bresp_i;
  logic        m_axi_bvalid_i;
  logic        m_axi_bready_o;
  logic [3:0]  m_axi_arid_o;
  logic [63:0] m_axi_araddr_o;
  logic [7:0]  m_axi_arlen_o;
  logic [2:0]  m_axi_arsize_o;
  logic [1:0]  m_axi_arburst_o;
  logic        m_axi_arlock_o;
  logic [3:0]  m_axi_arcache_o;
  logic [2:0]  m_axi_arprot_o;
  logic [3:0]  m_axi_arqos_o;
  logic        m_axi_arvalid_o;
  logic        m_axi_arready_i;
  logic [3:0]  m_axi_rid_i;
  logic [63:0] m_axi_rdata_i;
  logic [1:0]  m_axi_rresp_i;
  logic        m_axi_rlast_i;
  logic        m_axi_rvalid_i;
  logic        m_axi_rready_o;

  // ---- 2. w4_chimera_mpu_tilelink_bridge ports ----
  logic        tl_imem_req_valid_i;
  logic        tl_imem_req_ready_o;
  logic [63:0] tl_imem_req_addr_i;
  logic [2:0]  tl_imem_req_size_i;
  logic [1:0]  tl_imem_req_id_i;
  logic [6:0]  tl_imem_req_epoch_i;
  logic        tl_imem_rsp_valid_o;
  logic        tl_imem_rsp_ready_i;
  logic [63:0] tl_imem_rsp_rdata_o;
  logic        tl_imem_rsp_fault_o;
  logic [1:0]  tl_imem_rsp_id_o;
  logic [6:0]  tl_imem_rsp_epoch_o;
  logic [2:0]  tl_imem_rsp_len_o;

  logic        tl_dmem_req_valid_i;
  logic        tl_dmem_req_ready_o;
  logic        tl_dmem_req_we_i;
  logic [63:0] tl_dmem_req_addr_i;
  logic [2:0]  tl_dmem_req_size_i;
  logic [7:0]  tl_dmem_req_wstrb_i;
  logic [63:0] tl_dmem_req_wdata_i;
  logic        tl_dmem_req_amo_i;
  logic [3:0]  tl_dmem_req_amo_op_i;
  logic        tl_dmem_req_aq_i;
  logic        tl_dmem_req_rl_i;
  logic        tl_dmem_rsp_valid_o;
  logic        tl_dmem_rsp_ready_i;
  logic [63:0] tl_dmem_rsp_rdata_o;
  logic        tl_dmem_rsp_fault_o;

  logic        tl_snoop_inv_valid_o;
  logic        tl_snoop_inv_all_o;
  logic [63:0] tl_snoop_inv_pa_o;
  logic        tl_ztso_snoop_busy_i;

  logic        tl_a_valid_o;
  logic        tl_a_ready_i;
  logic [2:0]  tl_a_opcode_o;
  logic [2:0]  tl_a_param_o;
  logic [2:0]  tl_a_size_o;
  logic [3:0]  tl_a_source_o;
  logic [63:0] tl_a_address_o;
  logic [7:0]  tl_a_mask_o;
  logic [63:0] tl_a_data_o;
  logic        tl_a_corrupt_o;

  logic        tl_b_valid_i;
  logic        tl_b_ready_o;
  logic [2:0]  tl_b_opcode_i;
  logic [1:0]  tl_b_param_i;
  logic [2:0]  tl_b_size_i;
  logic [3:0]  tl_b_source_i;
  logic [63:0] tl_b_address_i;
  logic [7:0]  tl_b_mask_i;
  logic        tl_b_corrupt_i;

  logic        tl_c_valid_o;
  logic        tl_c_ready_i;
  logic [2:0]  tl_c_opcode_o;
  logic [2:0]  tl_c_param_o;
  logic [2:0]  tl_c_size_o;
  logic [3:0]  tl_c_source_o;
  logic [63:0] tl_c_address_o;
  logic [63:0] tl_c_data_o;
  logic        tl_c_corrupt_o;

  logic        tl_d_valid_i;
  logic        tl_d_ready_o;
  logic [2:0]  tl_d_opcode_i;
  logic [1:0]  tl_d_param_i;
  logic [2:0]  tl_d_size_i;
  logic [3:0]  tl_d_source_i;
  logic [3:0]  tl_d_sink_i;
  logic        tl_d_denied_i;
  logic [63:0] tl_d_data_i;
  logic        tl_d_corrupt_i;

  logic        tl_e_valid_o;
  logic        tl_e_ready_i;
  logic [3:0]  tl_e_sink_o;

  logic        tl_probe_dirty_i;
  logic [511:0] tl_probe_wb_line_i;
  logic        tl_rel_req_valid_i;
  logic        tl_rel_req_dirty_i;
  logic [2:0]  tl_rel_req_param_i;
  logic [2:0]  tl_rel_req_size_i;
  logic [3:0]  tl_rel_req_source_i;
  logic [63:0] tl_rel_req_addr_i;
  logic [511:0] tl_rel_req_line_i;

  // ---- 3. ACLINT (6 harts) ----
  logic        acl_rtc_tick_i;
  logic        acl_mmio_req_valid_i;
  logic        acl_mmio_req_ready_o;
  logic        acl_mmio_req_we_i;
  logic [15:0] acl_mmio_req_addr_i;
  logic [7:0]  acl_mmio_req_wstrb_i;
  logic [63:0] acl_mmio_req_wdata_i;
  logic        acl_mmio_rsp_valid_o;
  logic        acl_mmio_rsp_ready_i;
  logic [63:0] acl_mmio_rsp_rdata_o;
  logic        acl_mmio_rsp_err_o;
  logic [5:0]  acl_ssip_clr_i;
  logic [5:0]  acl_irq_msip_o;
  logic [5:0]  acl_irq_mtip_o;
  logic [5:0]  acl_irq_ssip_set_o;
  logic [5:0]  acl_irq_ssip_o;
  logic [63:0] acl_mtime_o;

  // ---- 4. PLIC (6 harts, 32 sources) ----
  logic [31:0] plic_irq_src_i;
  logic [31:0] plic_irq_edge_i;
  logic        plic_mmio_req_valid_i;
  logic        plic_mmio_req_ready_o;
  logic        plic_mmio_req_we_i;
  logic [25:0] plic_mmio_req_addr_i;
  logic [31:0] plic_mmio_req_wdata_i;
  logic        plic_mmio_rsp_valid_o;
  logic        plic_mmio_rsp_ready_i;
  logic [31:0] plic_mmio_rsp_rdata_o;
  logic        plic_mmio_rsp_err_o;
  logic [11:0] plic_irq_ctx_o;
  logic [5:0]  plic_irq_meip_o;
  logic [5:0]  plic_irq_seip_o;

  // ---- 5. APLIC + IMSIC (6 harts, 32 sources, GEILEN=4, 64 IDs) ----
  logic        aplic_to_imsic_en;
  logic [31:0] aplic_irq_src_i;
  logic        aplic_mmio_req_valid_i;
  logic        aplic_mmio_req_ready_o;
  logic        aplic_mmio_req_we_i;
  logic [15:0] aplic_mmio_req_addr_i;
  logic [31:0] aplic_mmio_req_wdata_i;
  logic        aplic_mmio_rsp_valid_o;
  logic        aplic_mmio_rsp_ready_i;
  logic [31:0] aplic_mmio_rsp_rdata_o;
  logic        aplic_mmio_rsp_err_o;
  logic        aplic_msi_req_valid_o;
  logic        aplic_msi_req_ready_i;
  logic [31:0] aplic_msi_req_addr_o;
  logic [31:0] aplic_msi_req_data_o;
  logic [5:0]  aplic_direct_irq_o;

  logic        imsic_mmio_req_valid_i;
  logic        imsic_mmio_req_ready_o;
  logic        imsic_mmio_req_we_i;
  logic [31:0] imsic_mmio_req_addr_i;
  logic [31:0] imsic_mmio_req_wdata_i;
  logic        imsic_mmio_rsp_valid_o;
  logic        imsic_mmio_rsp_ready_i;
  logic [31:0] imsic_mmio_rsp_rdata_o;
  logic        imsic_mmio_rsp_err_o;
  logic        imsic_csr_req_valid_i;
  logic [1:0]  imsic_csr_req_op_i;
  logic [2:0]  imsic_csr_req_hart_i;
  logic [2:0]  imsic_csr_req_file_i;
  logic [11:0] imsic_csr_req_iselect_i;
  logic [63:0] imsic_csr_req_wdata_i;
  logic [63:0] imsic_csr_rsp_rdata_o;
  logic        imsic_csr_rsp_illegal_o;
  logic        imsic_topei_claim_valid_i;
  logic [2:0]  imsic_topei_claim_hart_i;
  logic [2:0]  imsic_topei_claim_file_i;
  logic [31:0] imsic_topei_claim_val_o;
  logic [17:0] imsic_vgein_flat_i;
  logic [5:0]  imsic_irq_meip_o;
  logic [5:0]  imsic_irq_seip_o;
  logic [5:0]  imsic_irq_vseip_o;
  logic [23:0] imsic_hgeip_flat_o;
  logic [191:0] imsic_mtopei_flat_o;
  logic [191:0] imsic_stopei_flat_o;
  logic [191:0] imsic_vstopei_flat_o;

  // ---- 6. JTAG DTM + Debug DM (6 harts, ABITS=7) ----
  logic        jtag_tck_i;
  logic        jtag_trst_n_i;
  logic        jtag_tms_i;
  logic        jtag_tdi_i;
  logic        jtag_tdo_o;
  logic        jtag_tdo_oe_o;
  logic        jtag_sys_clk_gate_i; // 1 = stall sys_clk for CDC busy overrun test
  logic        dtm_busy_tck_o;
  logic [1:0]  dtm_dmistat_tck_o;
  logic        dtm_sys_busy_o;

  logic [5:0]  dm_hart_halted_i;
  logic [5:0]  dm_hart_running_i;
  logic [5:0]  dm_hart_unavail_i;
  logic [5:0]  dm_hart_havereset_i;
  logic [5:0]  dm_hart_resumeack_i;
  logic [5:0]  dm_hart_haltreq_o;
  logic [5:0]  dm_hart_resumereq_o;
  logic [5:0]  dm_hart_reset_o;
  logic [5:0]  dm_hart_resethaltreq_o;
  logic        dm_ndmreset_o;
  logic        dm_abs_reg_req_valid_o;
  logic        dm_abs_reg_req_ready_i;
  logic [2:0]  dm_abs_reg_hart_o;
  logic        dm_abs_reg_write_o;
  logic [2:0]  dm_abs_reg_size_o;
  logic [15:0] dm_abs_reg_addr_o;
  logic [63:0] dm_abs_reg_wdata_o;
  logic        dm_abs_reg_rsp_valid_i;
  logic [63:0] dm_abs_reg_rsp_rdata_i;
  logic        dm_abs_reg_rsp_err_i;
  logic [5:0]  dm_progbuf_exec_req_o;
  logic [5:0]  dm_progbuf_exec_done_i;
  logic [5:0]  dm_progbuf_exec_err_i;
  logic [511:0] dm_progbuf_flat_o;
  logic        dm_sba_req_valid_o;
  logic        dm_sba_req_ready_i;
  logic        dm_sba_req_we_o;
  logic [63:0] dm_sba_req_addr_o;
  logic [2:0]  dm_sba_req_size_o;
  logic [7:0]  dm_sba_req_wstrb_o;
  logic [63:0] dm_sba_req_wdata_o;
  logic        dm_sba_rsp_valid_i;
  logic        dm_sba_rsp_ready_o;
  logic [63:0] dm_sba_rsp_rdata_i;
  logic        dm_sba_rsp_err_i;
  /* verilator lint_on UNDRIVEN */
  /* verilator lint_on UNUSEDSIGNAL */

  // =========================================================================
  // Live SVA Protocol Checkers: AMBA AXI4 & TileLink TL-C 1.8.1
  // =========================================================================
  logic        sva_ar_stall_q, sva_aw_stall_q, sva_w_stall_q, sva_b_stall_q;
  logic [63:0] sva_ar_addr_q, sva_aw_addr_q, sva_w_data_q;
  logic [7:0]  sva_ar_len_q, sva_aw_len_q, sva_w_strb_q;
  logic [2:0]  sva_ar_size_q, sva_aw_size_q;
  logic [3:0]  sva_ar_id_q, sva_aw_id_q;
  logic        sva_ar_lock_q, sva_w_last_q;
  logic [1:0]  sva_b_resp_q;
  logic [3:0]  sva_b_id_q;

  logic        sva_tla_stall_q, sva_tlc_stall_q, sva_tle_stall_q;
  logic [2:0]  sva_tla_op_q, sva_tla_sz_q, sva_tlc_op_q, sva_tlc_sz_q;
  logic [63:0] sva_tla_addr_q, sva_tlc_addr_q, sva_tlc_data_q;
  logic [3:0]  sva_tle_sink_q;

  // Effective wires with negative-control fault injection gates
  logic eff_axi_arvalid;
  logic eff_tl_a_valid;
  assign eff_axi_arvalid = m_axi_arvalid_o && !neg_ctrl_inject_axi_drop;
  assign eff_tl_a_valid  = tl_a_valid_o && !neg_ctrl_inject_tlc_drop;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      sva_ar_stall_q  <= 1'b0; sva_aw_stall_q  <= 1'b0;
      sva_w_stall_q   <= 1'b0; sva_b_stall_q   <= 1'b0;
      sva_ar_addr_q   <= 64'd0; sva_aw_addr_q  <= 64'd0; sva_w_data_q <= 64'd0;
      sva_ar_len_q    <= 8'd0; sva_aw_len_q    <= 8'd0; sva_w_strb_q  <= 8'd0;
      sva_ar_size_q   <= 3'd0; sva_aw_size_q   <= 3'd0;
      sva_ar_id_q     <= 4'd0; sva_aw_id_q     <= 4'd0;
      sva_ar_lock_q   <= 1'b0; sva_w_last_q    <= 1'b0;
      sva_b_resp_q    <= 2'd0; sva_b_id_q      <= 4'd0;
      sva_tla_stall_q <= 1'b0; sva_tlc_stall_q <= 1'b0; sva_tle_stall_q <= 1'b0;
      sva_tla_op_q    <= 3'd0; sva_tla_sz_q    <= 3'd0;
      sva_tlc_op_q    <= 3'd0; sva_tlc_sz_q    <= 3'd0;
      sva_tla_addr_q  <= 64'd0; sva_tlc_addr_q <= 64'd0; sva_tlc_data_q <= 64'd0;
      sva_tle_sink_q  <= 4'd0;
    end else begin
      logic bus_active_v;
      bus_active_v = m_axi_arvalid_o || m_axi_rvalid_i || m_axi_awvalid_o ||
                     m_axi_wvalid_o || m_axi_bvalid_i ||
                     sva_ar_stall_q || sva_aw_stall_q || sva_w_stall_q || sva_b_stall_q ||
                     tl_a_valid_o || tl_b_valid_i || tl_c_valid_o || tl_d_valid_i || tl_e_valid_o ||
                     sva_tla_stall_q || sva_tlc_stall_q || sva_tle_stall_q ||
                     acl_mmio_req_valid_i || plic_mmio_req_valid_i ||
                     aplic_mmio_req_valid_i || aplic_msi_req_valid_o ||
                     imsic_mmio_req_valid_i || imsic_csr_req_valid_i || imsic_topei_claim_valid_i ||
                     dm_abs_reg_req_valid_o || dm_sba_req_valid_o || (|dm_progbuf_exec_req_o) ||
                     dtm_busy_tck_o || dtm_sys_busy_o ||
                     neg_ctrl_inject_axi_drop || neg_ctrl_inject_tlc_drop;
      uvm_sva_tick(bus_active_v);

      // AMBA AXI4 A3.2.1 VALID & payload stability checks
      if (sva_ar_stall_q) begin
        if (!eff_axi_arvalid || (m_axi_araddr_o !== sva_ar_addr_q) ||
            (m_axi_arlen_o !== sva_ar_len_q) || (m_axi_arsize_o !== sva_ar_size_q) ||
            (m_axi_arid_o !== sva_ar_id_q) || (m_axi_arlock_o !== sva_ar_lock_q)) begin
          uvm_sva_fail("SVA_AXI4_AR_STABLE", "AXI4 ARVALID or payload mutated while !ARREADY");
        end
      end
      if (sva_aw_stall_q) begin
        if (!m_axi_awvalid_o || (m_axi_awaddr_o !== sva_aw_addr_q) ||
            (m_axi_awlen_o !== sva_aw_len_q) || (m_axi_awsize_o !== sva_aw_size_q) ||
            (m_axi_awid_o !== sva_aw_id_q)) begin
          uvm_sva_fail("SVA_AXI4_AW_STABLE", "AXI4 AWVALID or payload mutated while !AWREADY");
        end
      end
      if (sva_w_stall_q) begin
        if (!m_axi_wvalid_o || (m_axi_wdata_o !== sva_w_data_q) ||
            (m_axi_wstrb_o !== sva_w_strb_q) || (m_axi_wlast_o !== sva_w_last_q)) begin
          uvm_sva_fail("SVA_AXI4_W_STABLE", "AXI4 WVALID or payload mutated while !WREADY");
        end
      end
      if (sva_b_stall_q) begin
        if (!m_axi_bvalid_i || (m_axi_bresp_i !== sva_b_resp_q) || (m_axi_bid_i !== sva_b_id_q)) begin
          uvm_sva_fail("SVA_AXI4_B_STABLE", "AXI4 BVALID or payload mutated while !BREADY");
        end
      end

      // AMBA AXI4 A3.4.1 4KB burst boundary checks
      if (m_axi_arvalid_o && m_axi_arready_i && (m_axi_arlen_o > 8'd0)) begin
        logic [15:0] ar_bytes;
        ar_bytes = ({8'd0, m_axi_arlen_o} + 16'd1) << m_axi_arsize_o;
        if (({4'd0, m_axi_araddr_o[11:0]} + ar_bytes) > 16'd4096) begin
          uvm_sva_fail("SVA_AXI4_AR_4KB", "AXI4 AR burst crossed 4KB address boundary");
        end
      end
      if (m_axi_awvalid_o && m_axi_awready_i && (m_axi_awlen_o > 8'd0)) begin
        logic [15:0] aw_bytes;
        aw_bytes = ({8'd0, m_axi_awlen_o} + 16'd1) << m_axi_awsize_o;
        if (({4'd0, m_axi_awaddr_o[11:0]} + aw_bytes) > 16'd4096) begin
          uvm_sva_fail("SVA_AXI4_AW_4KB", "AXI4 AW burst crossed 4KB address boundary");
        end
      end

      // TileLink TL-C 1.8.1 A/C/E handshake stability checks
      if (sva_tla_stall_q) begin
        if (!eff_tl_a_valid || (tl_a_opcode_o !== sva_tla_op_q) ||
            (tl_a_size_o !== sva_tla_sz_q) || (tl_a_address_o !== sva_tla_addr_q)) begin
          uvm_sva_fail("SVA_TLC_A_STABLE", "TileLink Channel A VALID or payload mutated while !A.ready");
        end
      end
      if (sva_tlc_stall_q) begin
        if (!tl_c_valid_o || (tl_c_opcode_o !== sva_tlc_op_q) ||
            (tl_c_size_o !== sva_tlc_sz_q) || (tl_c_address_o !== sva_tlc_addr_q) ||
            (tl_c_data_o !== sva_tlc_data_q)) begin
          uvm_sva_fail("SVA_TLC_C_STABLE", "TileLink Channel C VALID or payload mutated while !C.ready");
        end
      end
      if (sva_tle_stall_q) begin
        if (!tl_e_valid_o || (tl_e_sink_o !== sva_tle_sink_q)) begin
          uvm_sva_fail("SVA_TLC_E_STABLE", "TileLink Channel E VALID or sink mutated while !E.ready");
        end
      end

      sva_ar_stall_q  <= m_axi_arvalid_o && !m_axi_arready_i;
      sva_ar_addr_q   <= m_axi_araddr_o;
      sva_ar_len_q    <= m_axi_arlen_o;
      sva_ar_size_q   <= m_axi_arsize_o;
      sva_ar_id_q     <= m_axi_arid_o;
      sva_ar_lock_q   <= m_axi_arlock_o;

      sva_aw_stall_q  <= m_axi_awvalid_o && !m_axi_awready_i;
      sva_aw_addr_q   <= m_axi_awaddr_o;
      sva_aw_len_q    <= m_axi_awlen_o;
      sva_aw_size_q   <= m_axi_awsize_o;
      sva_aw_id_q     <= m_axi_awid_o;

      sva_w_stall_q   <= m_axi_wvalid_o && !m_axi_wready_i;
      sva_w_data_q    <= m_axi_wdata_o;
      sva_w_strb_q    <= m_axi_wstrb_o;
      sva_w_last_q    <= m_axi_wlast_o;

      sva_b_stall_q   <= m_axi_bvalid_i && !m_axi_bready_o;
      sva_b_resp_q    <= m_axi_bresp_i;
      sva_b_id_q      <= m_axi_bid_i;

      sva_tla_stall_q <= tl_a_valid_o && !tl_a_ready_i;
      sva_tla_op_q    <= tl_a_opcode_o;
      sva_tla_sz_q    <= tl_a_size_o;
      sva_tla_addr_q  <= tl_a_address_o;

      sva_tlc_stall_q <= tl_c_valid_o && !tl_c_ready_i;
      sva_tlc_op_q    <= tl_c_opcode_o;
      sva_tlc_sz_q    <= tl_c_size_o;
      sva_tlc_addr_q  <= tl_c_address_o;
      sva_tlc_data_q  <= tl_c_data_o;

      sva_tle_stall_q <= tl_e_valid_o && !tl_e_ready_i;
      sva_tle_sink_q  <= tl_e_sink_o;
    end
  end

  // Concurrent SVA property on AXI4/TL-C validity under stall
  assert property (@(posedge clk_i) disable iff (rst_i)
    (sva_ar_stall_q |-> eff_axi_arvalid))
  else
    uvm_sva_fail("SVA_AXI4_AR_HOLD_PROP", "AXI4 ARVALID dropped prior to ARREADY");

  assert property (@(posedge clk_i) disable iff (rst_i)
    (sva_tla_stall_q |-> eff_tl_a_valid))
  else
    uvm_sva_fail("SVA_TLC_A_HOLD_PROP", "TileLink A.valid dropped prior to A.ready");
endinterface : bus_irq_dbg_if

// ----------------------------------------------------------------------------
// Suite 2 UVM Package: Bus/IRQ/Debug Driver, Scoreboard & Constrained-Random Seq
// ----------------------------------------------------------------------------
package seq_bus_irq_debug_rand_pkg;
  import mosaic_cluster_uvm_pkg::*;

  class bus_irq_dbg_driver extends uvm_driver #(bus_irq_dbg_item);
    virtual bus_irq_dbg_if vif;
    cluster_cov_collector  cov;
    uvm_scoreboard         sb;

    // Backing RAMs & mock hart state for JTAG/DM
    logic [63:0] axi_ram [logic [60:0]];
    logic [63:0] sba_ram [logic [60:0]];
    logic [63:0] hart_gprs [0:5][0:31];
    logic [5:0]  harts_halted;
    int unsigned progbuf_exec_cnt[0:5];
    bit          pending_reg_rsp;
    logic [63:0] next_reg_rdata;
    bit          pending_sba_rsp;
    logic [63:0] next_sba_rdata;
    int unsigned jtag_sys_per_tck;

    function new(
      string                 name,
      uvm_component          parent,
      virtual bus_irq_dbg_if v,
      cluster_cov_collector  c
    );
      super.new(name, parent);
      vif              = v;
      cov              = c;
      sb               = new("bus_irq_dbg_sb", this);
      jtag_sys_per_tck = 5;
    endfunction

    function logic [63:0] read_axi_ram(logic [63:0] addr);
      if (axi_ram.exists(addr[63:3])) return axi_ram[addr[63:3]];
      return 64'hA000_0000_0000_0000 | (addr & 64'hFFFF_FFFF);
    endfunction

    task clear_and_reset();
      axi_ram.delete();
      sba_ram.delete();
      for (int h = 0; h < 6; h++) begin
        progbuf_exec_cnt[h] = 0;
        for (int r = 0; r < 32; r++) hart_gprs[h][r] = 64'd0;
      end
      harts_halted     = 6'd0;
      pending_reg_rsp  = 1'b0;
      next_reg_rdata   = 64'd0;
      pending_sba_rsp  = 1'b0;
      next_sba_rdata   = 64'd0;
      jtag_sys_per_tck = 5;

      vif.rst_i  = 1'b1;
      vif.rst_ni = 1'b0;
      vif.neg_ctrl_inject_axi_drop = 1'b0;
      vif.neg_ctrl_inject_tlc_drop = 1'b0;

      // AXI4 bridge defaults
      vif.axi_imem_req_valid_i = 1'b0;
      vif.axi_imem_req_addr_i  = 64'd0;
      vif.axi_imem_req_size_i  = 3'd3;
      vif.axi_imem_req_id_i    = 2'd0;
      vif.axi_imem_req_epoch_i = 7'd0;
      vif.axi_imem_rsp_ready_i = 1'b1;
      vif.axi_dmem_req_valid_i = 1'b0;
      vif.axi_dmem_req_we_i    = 1'b0;
      vif.axi_dmem_req_addr_i  = 64'd0;
      vif.axi_dmem_req_size_i  = 3'd3;
      vif.axi_dmem_req_wstrb_i = 8'hFF;
      vif.axi_dmem_req_wdata_i = 64'd0;
      vif.axi_dmem_req_amo_i   = 1'b0;
      vif.axi_dmem_req_amo_op_i= 4'd0;
      vif.axi_dmem_req_aq_i    = 1'b0;
      vif.axi_dmem_req_rl_i    = 1'b0;
      vif.axi_dmem_rsp_ready_i = 1'b1;
      vif.m_axi_awready_i      = 1'b1;
      vif.m_axi_wready_i       = 1'b1;
      vif.m_axi_bid_i          = 4'd0;
      vif.m_axi_bresp_i        = 2'd0;
      vif.m_axi_bvalid_i       = 1'b0;
      vif.m_axi_arready_i      = 1'b1;
      vif.m_axi_rid_i          = 4'd0;
      vif.m_axi_rdata_i        = 64'd0;
      vif.m_axi_rresp_i        = 2'd0;
      vif.m_axi_rlast_i        = 1'b0;
      vif.m_axi_rvalid_i       = 1'b0;

      // TileLink bridge defaults
      vif.tl_imem_req_valid_i = 1'b0;
      vif.tl_imem_req_addr_i  = 64'd0;
      vif.tl_imem_req_size_i  = 3'd3;
      vif.tl_imem_req_id_i    = 2'd0;
      vif.tl_imem_req_epoch_i = 7'd0;
      vif.tl_imem_rsp_ready_i = 1'b1;
      vif.tl_dmem_req_valid_i = 1'b0;
      vif.tl_dmem_req_we_i    = 1'b0;
      vif.tl_dmem_req_addr_i  = 64'd0;
      vif.tl_dmem_req_size_i  = 3'd3;
      vif.tl_dmem_req_wstrb_i = 8'hFF;
      vif.tl_dmem_req_wdata_i = 64'd0;
      vif.tl_dmem_req_amo_i   = 1'b0;
      vif.tl_dmem_req_amo_op_i= 4'd0;
      vif.tl_dmem_req_aq_i    = 1'b0;
      vif.tl_dmem_req_rl_i    = 1'b0;
      vif.tl_dmem_rsp_ready_i = 1'b1;
      vif.tl_ztso_snoop_busy_i= 1'b0;
      vif.tl_a_ready_i        = 1'b1;
      vif.tl_b_valid_i        = 1'b0;
      vif.tl_b_opcode_i       = 3'd6;
      vif.tl_b_param_i        = 2'd2;
      vif.tl_b_size_i         = 3'd6;
      vif.tl_b_source_i       = 4'd0;
      vif.tl_b_address_i      = 64'd0;
      vif.tl_b_mask_i         = 8'hFF;
      vif.tl_b_corrupt_i      = 1'b0;
      vif.tl_c_ready_i        = 1'b1;
      vif.tl_d_valid_i        = 1'b0;
      vif.tl_d_opcode_i       = 3'd0;
      vif.tl_d_param_i        = 2'd0;
      vif.tl_d_size_i         = 3'd0;
      vif.tl_d_source_i       = 4'd0;
      vif.tl_d_sink_i         = 4'd0;
      vif.tl_d_denied_i       = 1'b0;
      vif.tl_d_data_i         = 64'd0;
      vif.tl_d_corrupt_i      = 1'b0;
      vif.tl_e_ready_i        = 1'b1;
      vif.tl_probe_dirty_i    = 1'b0;
      vif.tl_probe_wb_line_i  = 512'd0;
      vif.tl_rel_req_valid_i  = 1'b0;
      vif.tl_rel_req_dirty_i  = 1'b0;
      vif.tl_rel_req_param_i  = 3'd0;
      vif.tl_rel_req_size_i   = 3'd6;
      vif.tl_rel_req_source_i = 4'd0;
      vif.tl_rel_req_addr_i   = 64'd0;
      vif.tl_rel_req_line_i   = 512'd0;

      // IRQ defaults
      vif.acl_rtc_tick_i        = 1'b0;
      vif.acl_mmio_req_valid_i  = 1'b0;
      vif.acl_mmio_req_we_i     = 1'b0;
      vif.acl_mmio_req_addr_i   = 16'd0;
      vif.acl_mmio_req_wstrb_i  = 8'hFF;
      vif.acl_mmio_req_wdata_i  = 64'd0;
      vif.acl_mmio_rsp_ready_i  = 1'b1;
      vif.acl_ssip_clr_i        = 6'd0;

      vif.plic_irq_src_i        = 32'd0;
      vif.plic_irq_edge_i       = 32'd0;
      vif.plic_mmio_req_valid_i = 1'b0;
      vif.plic_mmio_req_we_i    = 1'b0;
      vif.plic_mmio_req_addr_i  = 26'd0;
      vif.plic_mmio_req_wdata_i = 32'd0;
      vif.plic_mmio_rsp_ready_i = 1'b1;

      vif.aplic_to_imsic_en     = 1'b0;
      vif.aplic_irq_src_i       = 32'd0;
      vif.aplic_mmio_req_valid_i= 1'b0;
      vif.aplic_mmio_req_we_i   = 1'b0;
      vif.aplic_mmio_req_addr_i = 16'd0;
      vif.aplic_mmio_req_wdata_i= 32'd0;
      vif.aplic_mmio_rsp_ready_i= 1'b1;
      vif.aplic_msi_req_ready_i = 1'b1;

      vif.imsic_mmio_req_valid_i    = 1'b0;
      vif.imsic_mmio_req_we_i       = 1'b0;
      vif.imsic_mmio_req_addr_i     = 32'd0;
      vif.imsic_mmio_req_wdata_i    = 32'd0;
      vif.imsic_mmio_rsp_ready_i    = 1'b1;
      vif.imsic_csr_req_valid_i     = 1'b0;
      vif.imsic_csr_req_op_i        = 2'd0;
      vif.imsic_csr_req_hart_i      = 3'd0;
      vif.imsic_csr_req_file_i      = 3'd0;
      vif.imsic_csr_req_iselect_i   = 12'd0;
      vif.imsic_csr_req_wdata_i     = 64'd0;
      vif.imsic_topei_claim_valid_i = 1'b0;
      vif.imsic_topei_claim_hart_i  = 3'd0;
      vif.imsic_topei_claim_file_i  = 3'd0;
      vif.imsic_vgein_flat_i        = 18'd0;

      // JTAG / DM defaults
      vif.jtag_tck_i             = 1'b0;
      vif.jtag_trst_n_i          = 1'b0;
      vif.jtag_tms_i             = 1'b1;
      vif.jtag_tdi_i             = 1'b0;
      vif.jtag_sys_clk_gate_i    = 1'b0;
      vif.dm_hart_halted_i       = 6'd0;
      vif.dm_hart_running_i      = 6'h3F;
      vif.dm_hart_unavail_i      = 6'd0;
      vif.dm_hart_havereset_i    = 6'd0;
      vif.dm_hart_resumeack_i    = 6'd0;
      vif.dm_abs_reg_req_ready_i = 1'b1;
      vif.dm_abs_reg_rsp_valid_i = 1'b0;
      vif.dm_abs_reg_rsp_rdata_i = 64'd0;
      vif.dm_abs_reg_rsp_err_i   = 1'b0;
      vif.dm_progbuf_exec_done_i = 6'd0;
      vif.dm_progbuf_exec_err_i  = 6'd0;
      vif.dm_sba_req_ready_i     = 1'b1;
      vif.dm_sba_rsp_valid_i     = 1'b0;
      vif.dm_sba_rsp_rdata_i     = 64'd0;
      vif.dm_sba_rsp_err_i       = 1'b0;

      repeat (3) @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.rst_i         = 1'b0;
      vif.rst_ni        = 1'b1;
      vif.jtag_trst_n_i = 1'b1;
      @(posedge vif.clk_i);
    endtask

    // =======================================================================
    // 1. AXI4 Bridge Constrained-Random 8-Beat Burst + Stalls + Error Driver
    // =======================================================================
    task run_axi4_item(bus_irq_dbg_item it, uvm_rng rng);
      logic [1:0]  resp_code;
      bit          expect_fault;
      bit          saw_arlen7, saw_awlen7;
      bit          r_active, r_val_q;
      logic [63:0] r_addr, r_data_q;
      logic [7:0]  r_len;
      logic [3:0]  r_id, r_id_q;
      logic [1:0]  r_resp_q;
      bit          r_last_q;
      int unsigned r_beat;
      bit          aw_cap, w_done, b_pend, b_val_q;
      logic [60:0] w_addr_idx;
      logic [7:0]  w_len;
      logic [3:0]  w_id, b_id_q;
      logic [1:0]  b_resp_q;
      int unsigned w_beat;
      int unsigned sent_beats, rsp_beats, cyc;
      int unsigned target_beats;
      logic [63:0] base_addr;
      logic [63:0] wr_words[8];
      bit          single_we;
      uvm_report_server srv;

      srv          = uvm_report_server::get_server();
      single_we    = rng.coin(50);
      resp_code    = (it.axi_resp == 2'd0) ? 2'b00 :
                     ((it.axi_resp == 2'd1) ? 2'b10 : 2'b11);
      expect_fault = (resp_code != 2'b00);
      base_addr    = it.bus_addr & ~64'h3F;
      saw_arlen7   = 1'b0;
      saw_awlen7   = 1'b0;
      r_active     = 1'b0;
      r_val_q      = 1'b0;
      r_data_q     = 64'd0;
      r_id_q       = 4'd0;
      r_resp_q     = 2'd0;
      r_last_q     = 1'b0;
      aw_cap       = 1'b0;
      w_done       = 1'b0;
      b_pend       = 1'b0;
      b_val_q      = 1'b0;
      b_id_q       = 4'd0;
      b_resp_q     = 2'd0;
      r_beat       = 0;
      w_beat       = 0;
      sent_beats   = 0;
      rsp_beats    = 0;
      cyc          = 0;

      // Seed 8 words in backing RAM
      for (int k = 0; k < 8; k++) begin
        logic [60:0] k_idx;
        wr_words[k] = (it.bus_wdata ^ (64'h0101_0101_1020_3040 * 64'(k + 1)));
        k_idx       = base_addr[63:3] + {58'd0, 3'(k)};
        if (it.axi_kind != 2'd2) begin
          axi_ram[k_idx] = wr_words[k];
        end
      end

      target_beats = (it.axi_kind == 2'd3) ? 1 : 8;

      while (rsp_beats < target_beats && cyc < 220) begin
        bit stall_ar, stall_aw, stall_w, stall_r, stall_b;
        bit req_fire_im, req_fire_dm, rsp_fire_im, rsp_fire_dm;
        bit ar_f, r_f, aw_f, w_f, b_f;
        logic [63:0] cur_req_addr;
        logic [63:0] cap_ar_addr, cap_w_data;
        logic [60:0] cap_aw_addr_idx;
        logic [7:0]  cap_ar_len, cap_aw_len;
        logic [3:0]  cap_ar_id, cap_aw_id;
        bit          cap_w_last;

        stall_ar = it.axi_stall && rng.coin(45);
        stall_aw = it.axi_stall && rng.coin(45);
        stall_w  = it.axi_stall && rng.coin(45);
        stall_r  = it.axi_stall && rng.coin(35);
        stall_b  = it.axi_stall && rng.coin(35);

        @(negedge vif.clk_i);
        cur_req_addr = base_addr + {58'd0, 6'(sent_beats * 8)};

        // Drive native IMEM/DMEM port
        vif.axi_imem_req_valid_i = 1'b0;
        vif.axi_dmem_req_valid_i = 1'b0;
        vif.axi_imem_rsp_ready_i = 1'b1;
        vif.axi_dmem_rsp_ready_i = 1'b1;

        if (sent_beats < target_beats) begin
          case (it.axi_kind)
            2'd0: begin // IMEM 8-beat burst (ARLEN=7)
              vif.axi_imem_req_valid_i = 1'b1;
              vif.axi_imem_req_addr_i  = cur_req_addr;
              vif.axi_imem_req_size_i  = 3'd3;
              vif.axi_imem_req_id_i    = 2'(sent_beats & 3);
              vif.axi_imem_req_epoch_i = 7'h2A;
            end
            2'd1: begin // DMEM Read 8-beat burst (ARLEN=7)
              vif.axi_dmem_req_valid_i = 1'b1;
              vif.axi_dmem_req_we_i    = 1'b0;
              vif.axi_dmem_req_addr_i  = cur_req_addr;
              vif.axi_dmem_req_size_i  = 3'd3;
              vif.axi_dmem_req_amo_i   = 1'b0;
              vif.axi_dmem_req_aq_i    = 1'b0;
              vif.axi_dmem_req_rl_i    = 1'b0;
            end
            2'd2: begin // DMEM Write 8-beat coalesced burst (AWLEN=7)
              vif.axi_dmem_req_valid_i = 1'b1;
              vif.axi_dmem_req_we_i    = 1'b1;
              vif.axi_dmem_req_addr_i  = cur_req_addr;
              vif.axi_dmem_req_size_i  = 3'd3;
              vif.axi_dmem_req_wstrb_i = 8'hFF;
              vif.axi_dmem_req_wdata_i = wr_words[sent_beats];
              vif.axi_dmem_req_amo_i   = 1'b0;
              vif.axi_dmem_req_aq_i    = 1'b0;
              vif.axi_dmem_req_rl_i    = 1'b0;
            end
            default: begin // Single-beat MMIO / AMO exclusive LOCK
              vif.axi_dmem_req_valid_i = 1'b1;
              vif.axi_dmem_req_we_i    = single_we;
              vif.axi_dmem_req_addr_i  = base_addr;
              vif.axi_dmem_req_size_i  = 3'd3;
              vif.axi_dmem_req_wstrb_i = 8'hFF;
              vif.axi_dmem_req_wdata_i = wr_words[0];
              vif.axi_dmem_req_amo_i   = 1'b1;
              vif.axi_dmem_req_aq_i    = 1'b1;
              vif.axi_dmem_req_rl_i    = 1'b0;
            end
          endcase
        end

        // Drive AXI4 Slave Responder (with strict VALID stability when stalled)
        vif.m_axi_arready_i = !r_active && !stall_ar;
        vif.m_axi_awready_i = !aw_cap && !b_pend && !stall_aw;
        vif.m_axi_wready_i  = aw_cap && !w_done && !stall_w;

        if (r_active) begin
          if (!r_val_q && !stall_r) begin
            r_val_q  = 1'b1;
            r_id_q   = r_id;
            r_data_q = read_axi_ram(r_addr + {58'd0, 6'(r_beat * 8)});
            r_resp_q = resp_code;
            r_last_q = (r_beat == int'(r_len));
          end
        end else begin
          r_val_q  = 1'b0;
          r_last_q = 1'b0;
        end
        vif.m_axi_rvalid_i = r_val_q;
        vif.m_axi_rid_i    = r_id_q;
        vif.m_axi_rdata_i  = r_data_q;
        vif.m_axi_rresp_i  = r_resp_q;
        vif.m_axi_rlast_i  = r_last_q;

        if (b_pend) begin
          if (!b_val_q && !stall_b) begin
            b_val_q  = 1'b1;
            b_id_q   = w_id;
            b_resp_q = resp_code;
          end
        end else begin
          b_val_q = 1'b0;
        end
        vif.m_axi_bvalid_i = b_val_q;
        vif.m_axi_bid_i    = b_id_q;
        vif.m_axi_bresp_i  = b_resp_q;

        #1;
        req_fire_im = vif.axi_imem_req_valid_i && vif.axi_imem_req_ready_o;
        req_fire_dm = vif.axi_dmem_req_valid_i && vif.axi_dmem_req_ready_o;
        rsp_fire_im = vif.axi_imem_rsp_valid_o && vif.axi_imem_rsp_ready_i;
        rsp_fire_dm = vif.axi_dmem_rsp_valid_o && vif.axi_dmem_rsp_ready_i;

        ar_f = vif.m_axi_arvalid_o && vif.m_axi_arready_i;
        r_f  = vif.m_axi_rvalid_i  && vif.m_axi_rready_o;
        aw_f = vif.m_axi_awvalid_o && vif.m_axi_awready_i;
        w_f  = vif.m_axi_wvalid_o  && vif.m_axi_wready_i;
        b_f  = vif.m_axi_bvalid_i  && vif.m_axi_bready_o;

        cap_ar_addr     = vif.m_axi_araddr_o;
        cap_ar_len      = vif.m_axi_arlen_o;
        cap_ar_id       = vif.m_axi_arid_o;
        cap_aw_addr_idx = vif.m_axi_awaddr_o[63:3];
        cap_aw_len      = vif.m_axi_awlen_o;
        cap_aw_id       = vif.m_axi_awid_o;
        cap_w_data      = vif.m_axi_wdata_o;
        cap_w_last      = vif.m_axi_wlast_o;

        if (ar_f && (cap_ar_len == 8'd7)) saw_arlen7 = 1'b1;
        if (aw_f && (cap_aw_len == 8'd7)) saw_awlen7 = 1'b1;

        if (rsp_fire_im) begin
          sb.check_cond(vif.axi_imem_rsp_fault_o === expect_fault, "AXI4_IMEM_FAULT",
                        "AXI4 IMEM fault propagation matches RRESP");
          if (!expect_fault) begin
            sb.check_eq64(vif.axi_imem_rsp_rdata_o, wr_words[rsp_beats], "AXI4_IMEM_DATA",
                          "AXI4 IMEM burst beat data exact");
          end
          rsp_beats++;
        end
        if (rsp_fire_dm) begin
          sb.check_cond(vif.axi_dmem_rsp_fault_o === expect_fault, "AXI4_DMEM_FAULT",
                        "AXI4 DMEM fault propagation matches RRESP/BRESP");
          if (!expect_fault && (it.axi_kind == 2'd1)) begin
            sb.check_eq64(vif.axi_dmem_rsp_rdata_o, wr_words[rsp_beats], "AXI4_DMEM_RDATA",
                          "AXI4 DMEM burst read beat data exact");
          end
          rsp_beats++;
        end

        @(posedge vif.clk_i);

        if (req_fire_im || req_fire_dm) sent_beats++;

        if (ar_f) begin
          r_active = 1'b1;
          r_addr   = cap_ar_addr;
          r_len    = cap_ar_len;
          r_id     = cap_ar_id;
          r_beat   = 0;
        end
        if (r_f) begin
          r_val_q  = 1'b0;
          r_last_q = 1'b0;
          if (r_beat == int'(r_len)) r_active = 1'b0;
          else r_beat++;
        end
        if (aw_f) begin
          aw_cap     = 1'b1;
          w_done     = 1'b0;
          w_addr_idx = cap_aw_addr_idx;
          w_len      = cap_aw_len;
          w_id       = cap_aw_id;
          w_beat     = 0;
        end
        if (w_f) begin
          logic [60:0] wa_idx;
          wa_idx = w_addr_idx + {58'd0, 3'(w_beat)};
          axi_ram[wa_idx] = cap_w_data;
          if (cap_w_last) begin
            sb.check_cond(w_beat == int'(w_len), "AXI4_WLAST_LEN", "WLAST asserted on exact AWLEN beat");
            w_done = 1'b1;
            aw_cap = 1'b0;
            b_pend = 1'b1;
          end else begin
            w_beat++;
          end
        end
        if (b_f) begin
          b_val_q = 1'b0;
          b_pend  = 1'b0;
        end

        cyc++;
      end

      @(negedge vif.clk_i);
      vif.axi_imem_req_valid_i = 1'b0;
      vif.axi_dmem_req_valid_i = 1'b0;
      vif.m_axi_rvalid_i       = 1'b0;
      vif.m_axi_bvalid_i       = 1'b0;
      @(posedge vif.clk_i);

      sb.check_cond(rsp_beats == target_beats, "AXI4_DONE",
                    $sformatf("AXI4 kind=%0d completed %0d/%0d beats", it.axi_kind, rsp_beats, target_beats));
      if (it.axi_kind == 2'd0 || it.axi_kind == 2'd1) begin
        sb.check_cond(saw_arlen7, "AXI4_ARLEN7", "8-beat ARLEN=7 read burst observed");
      end else if (it.axi_kind == 2'd2) begin
        sb.check_cond(saw_awlen7, "AXI4_AWLEN7", "8-beat AWLEN=7 write burst observed");
        for (int k = 0; k < 8; k++) begin
          sb.check_eq64(read_axi_ram(base_addr + {58'd0, 6'(k * 8)}), wr_words[k],
                        "AXI4_WR_RAM", "8-beat AWLEN=7 write data landed in backing RAM");
        end
      end

      cov.sample_axi4(int'(it.axi_kind), int'(it.axi_resp), int'(it.axi_stall));
      srv.txn_total_cnt++;
      srv.txn_bus_cnt++;
    endtask

    // =======================================================================
    // 2. TileLink TL-C Bridge Concurrent Acquire / Probe / Release 8-Beat Test
    // =======================================================================
    task run_tlc_item(bus_irq_dbg_item it, uvm_rng rng);
      logic [63:0]  base_addr;
      logic [511:0] gold_line;
      logic [511:0] got_c_line;
      logic [2:0]   word_sel;
      bit           a_sent, a_done, d_rsp_got, e_done;
      int unsigned  d_beat;
      bit           bc_launched, bc_done, rel_ack_sent;
      int unsigned  c_beats, snoop_pulses;
      int unsigned  cyc;
      logic [3:0]   grant_sink;
      uvm_report_server srv;

      srv         = uvm_report_server::get_server();
      base_addr   = (it.bus_addr & ~64'h3F) | 64'h8000_0000;
      word_sel    = 3'(rng.urange(0, 7));
      grant_sink  = 4'(rng.urange(1, 15));
      for (int k = 0; k < 8; k++) begin
        gold_line[k*64 +: 64] = (it.bus_wdata ^ (64'h1357_2468_AAAA_0000 + k * 64'h1111));
      end
      got_c_line   = 512'd0;
      a_sent       = 1'b0;
      a_done       = 1'b0;
      d_rsp_got    = 1'b0;
      e_done       = 1'b0;
      d_beat       = 0;
      bc_launched  = 1'b0;
      bc_done      = 1'b0;
      rel_ack_sent = 1'b0;
      c_beats      = 0;
      snoop_pulses = 0;
      cyc          = 0;

      // Always run concurrent AcquireBlock (size=6, 8-beat GrantData -> E GrantAck)
      // alongside Probe (clean or dirty 8-beat ProbeAckData) or voluntary 8-beat ReleaseData!
      while ((!d_rsp_got || !bc_done) && cyc < 220) begin
        bit a_f, b_f, c_f, d_f, e_f, dm_req_f, dm_rsp_f;
        bit want_a_stall, want_c_stall, want_e_stall;

        want_a_stall = it.tlc_stall && rng.coin(40);
        want_c_stall = it.tlc_stall && rng.coin(40);
        want_e_stall = it.tlc_stall && rng.coin(40);

        @(negedge vif.clk_i);
        // Channel A side: 64B AcquireBlock (size=6) from DMEM
        vif.tl_dmem_req_valid_i = !a_sent;
        vif.tl_dmem_req_we_i    = 1'b0;
        vif.tl_dmem_req_addr_i  = base_addr | {58'd0, word_sel, 3'b000};
        vif.tl_dmem_req_size_i  = 3'd6;
        vif.tl_dmem_req_wstrb_i = 8'hFF;
        vif.tl_dmem_req_amo_i   = 1'b0;
        vif.tl_dmem_rsp_ready_i = 1'b1;

        // Channel B/C side based on it.tlc_kind
        vif.tl_b_valid_i        = 1'b0;
        vif.tl_rel_req_valid_i  = 1'b0;
        vif.tl_ztso_snoop_busy_i= (it.tlc_stall && (cyc >= 2) && (cyc <= 4));

        if (!bc_launched) begin
          if (it.tlc_kind == 2'd0) begin
            bc_launched = 1'b1;
            bc_done     = 1'b1; // Pure AcquireBlock 8-beat GrantData + E
          end else if (it.tlc_kind == 2'd1 || it.tlc_kind == 2'd2) begin
            vif.tl_b_valid_i       = 1'b1;
            vif.tl_b_opcode_i      = 3'd6; // ProbeBlock
            vif.tl_b_param_i       = 2'd2; // toN
            vif.tl_b_size_i        = 3'd6;
            vif.tl_b_source_i      = 4'h5;
            vif.tl_b_address_i     = base_addr ^ 64'h40;
            vif.tl_probe_dirty_i   = (it.tlc_kind == 2'd2);
            vif.tl_probe_wb_line_i = gold_line;
          end else begin
            // Voluntary 8-beat ReleaseData (size=6)
            vif.tl_rel_req_valid_i  = 1'b1;
            vif.tl_rel_req_dirty_i  = 1'b1;
            vif.tl_rel_req_param_i  = 3'd0; // TtoN
            vif.tl_rel_req_size_i   = 3'd6;
            vif.tl_rel_req_source_i = 4'h7;
            vif.tl_rel_req_addr_i   = base_addr ^ 64'h80;
            vif.tl_rel_req_line_i   = gold_line;
            bc_launched             = 1'b1;
          end
        end

        vif.tl_a_ready_i = !want_a_stall;
        vif.tl_c_ready_i = !want_c_stall;
        vif.tl_e_ready_i = !want_e_stall;

        // Channel D Responder: prioritize ReleaseAck if ReleaseData finished, else 8-beat GrantData
        if ((it.tlc_kind == 2'd3) && (c_beats == 8) && !rel_ack_sent) begin
          vif.tl_d_valid_i   = 1'b1;
          vif.tl_d_opcode_i  = 3'd6; // ReleaseAck
          vif.tl_d_param_i   = 2'd0;
          vif.tl_d_size_i    = 3'd6;
          vif.tl_d_source_i  = 4'h7;
          vif.tl_d_sink_i    = 4'd0;
          vif.tl_d_denied_i  = 1'b0;
          vif.tl_d_corrupt_i = 1'b0;
          vif.tl_d_data_i    = 64'd0;
        end else if (a_done && (d_beat < 8)) begin
          vif.tl_d_valid_i   = 1'b1;
          vif.tl_d_opcode_i  = 3'd5; // GrantData
          vif.tl_d_param_i   = 2'd0;
          vif.tl_d_size_i    = 3'd6;
          vif.tl_d_source_i  = 4'd1; // TL_SRC_DMEM
          vif.tl_d_sink_i    = grant_sink;
          vif.tl_d_denied_i  = 1'b0;
          vif.tl_d_corrupt_i = 1'b0;
          vif.tl_d_data_i    = gold_line[d_beat*64 +: 64];
        end else begin
          vif.tl_d_valid_i = 1'b0;
        end

        #1;
        dm_req_f = vif.tl_dmem_req_valid_i && vif.tl_dmem_req_ready_o;
        dm_rsp_f = vif.tl_dmem_rsp_valid_o && vif.tl_dmem_rsp_ready_i;
        a_f      = vif.tl_a_valid_o && vif.tl_a_ready_i;
        b_f      = vif.tl_b_valid_i && vif.tl_b_ready_o;
        c_f      = vif.tl_c_valid_o && vif.tl_c_ready_i;
        d_f      = vif.tl_d_valid_i && vif.tl_d_ready_o;
        e_f      = vif.tl_e_valid_o && vif.tl_e_ready_i;

        if (vif.tl_snoop_inv_valid_o) snoop_pulses++;
        if (a_f) begin
          sb.check_cond(vif.tl_a_opcode_o == 3'd6 && vif.tl_a_size_o == 3'd6,
                        "TLC_ACQ64", "TL-C emitted AcquireBlock size=6");
        end
        if (c_f) begin
          if (it.tlc_kind == 2'd1) begin
            sb.check_cond(vif.tl_c_opcode_o == 3'd4, "TLC_PROBEACK", "Clean ProbeAck opcode=4");
            c_beats++;
            bc_done = 1'b1;
          end else if (it.tlc_kind == 2'd2) begin
            sb.check_cond(vif.tl_c_opcode_o == 3'd5 && vif.tl_c_size_o == 3'd6,
                          "TLC_PROBEACKDATA", "Dirty 8-beat ProbeAckData opcode=5 size=6");
            got_c_line[c_beats*64 +: 64] = vif.tl_c_data_o;
            c_beats++;
            if (c_beats == 8) bc_done = 1'b1;
          end else if (it.tlc_kind == 2'd3) begin
            sb.check_cond(vif.tl_c_opcode_o == 3'd7 && vif.tl_c_size_o == 3'd6,
                          "TLC_RELEASEDATA", "Voluntary 8-beat ReleaseData opcode=7 size=6");
            got_c_line[c_beats*64 +: 64] = vif.tl_c_data_o;
            c_beats++;
          end
        end
        if (e_f) begin
          sb.check_cond(vif.tl_e_sink_o == grant_sink, "TLC_GRANTACK_SINK",
                        "Channel E GrantAck returned exact Grant sink ID");
          e_done = 1'b1;
        end
        if (dm_rsp_f) begin
          sb.check_cond(!vif.tl_dmem_rsp_fault_o, "TLC_RSP_NOFAULT", "TL-C GrantData response fault=0");
          sb.check_eq64(vif.tl_dmem_rsp_rdata_o, gold_line[word_sel*64 +: 64],
                        "TLC_GRANTDATA_WORD", "TL-C 8-beat GrantData selected exact target word");
          d_rsp_got = 1'b1;
        end

        @(posedge vif.clk_i);

        if (dm_req_f) a_sent = 1'b1;
        if (a_f)      a_done = 1'b1;
        if (b_f)      bc_launched = 1'b1;
        if (d_f) begin
          if (vif.tl_d_opcode_i == 3'd6) begin
            rel_ack_sent = 1'b1;
            bc_done      = 1'b1;
          end else begin
            d_beat++;
          end
        end
        cyc++;
      end

      @(negedge vif.clk_i);
      vif.tl_dmem_req_valid_i = 1'b0;
      vif.tl_b_valid_i        = 1'b0;
      vif.tl_rel_req_valid_i  = 1'b0;
      vif.tl_d_valid_i        = 1'b0;
      vif.tl_ztso_snoop_busy_i= 1'b0;
      @(posedge vif.clk_i);

      sb.check_cond(d_rsp_got && e_done && bc_done, "TLC_CONCUR_DONE",
                    $sformatf("TL-C kind=%0d concurrent A/B/C/D/E completed cleanly", it.tlc_kind));
      if (it.tlc_kind == 2'd1 || it.tlc_kind == 2'd2) begin
        sb.check_cond(snoop_pulses == 1, "TLC_SNOOP_PULSE", "Exactly 1-cycle snoop_inv pulse emitted");
      end
      if (it.tlc_kind == 2'd2 || it.tlc_kind == 2'd3) begin
        sb.check_cond(got_c_line === gold_line, "TLC_C_512B_INTEGRITY",
                      "8-beat ProbeAckData/ReleaseData 512b payload 100% bit-exact");
      end

      cov.sample_tlc(int'(it.tlc_kind), int'(it.tlc_stall));
      srv.txn_total_cnt++;
      srv.txn_bus_cnt++;
    endtask

    // =======================================================================
    // 3. Multi-Hart IRQ Storm (ACLINT + PLIC + APLIC + IMSIC)
    // =======================================================================
    task acl_wr(logic [15:0] addr, logic [63:0] data, logic [7:0] strb);
      @(negedge vif.clk_i);
      vif.acl_mmio_req_valid_i = 1'b1;
      vif.acl_mmio_req_we_i    = 1'b1;
      vif.acl_mmio_req_addr_i  = addr;
      vif.acl_mmio_req_wstrb_i = strb;
      vif.acl_mmio_req_wdata_i = data;
      @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.acl_mmio_req_valid_i = 1'b0;
      vif.acl_mmio_req_we_i    = 1'b0;
      sb.check_cond(vif.acl_mmio_rsp_valid_o && !vif.acl_mmio_rsp_err_o, "ACLINT_WR", "ACLINT write OK");
    endtask

    task plic_wr(logic [25:0] addr, logic [31:0] data);
      @(negedge vif.clk_i);
      vif.plic_mmio_req_valid_i = 1'b1;
      vif.plic_mmio_req_we_i    = 1'b1;
      vif.plic_mmio_req_addr_i  = addr;
      vif.plic_mmio_req_wdata_i = data;
      @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.plic_mmio_req_valid_i = 1'b0;
      vif.plic_mmio_req_we_i    = 1'b0;
    endtask

    task plic_rd(logic [25:0] addr, output logic [31:0] data);
      @(negedge vif.clk_i);
      vif.plic_mmio_req_valid_i = 1'b1;
      vif.plic_mmio_req_we_i    = 1'b0;
      vif.plic_mmio_req_addr_i  = addr;
      @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.plic_mmio_req_valid_i = 1'b0;
      data = vif.plic_mmio_rsp_rdata_o;
    endtask

    task aplic_wr(logic [15:0] addr, logic [31:0] data);
      @(negedge vif.clk_i);
      vif.aplic_mmio_req_valid_i = 1'b1;
      vif.aplic_mmio_req_we_i    = 1'b1;
      vif.aplic_mmio_req_addr_i  = addr;
      vif.aplic_mmio_req_wdata_i = data;
      @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.aplic_mmio_req_valid_i = 1'b0;
      vif.aplic_mmio_req_we_i    = 1'b0;
    endtask

    task imsic_csr_wr(logic [2:0] h, logic [2:0] f, logic [11:0] isel, logic [63:0] val);
      @(negedge vif.clk_i);
      vif.imsic_csr_req_valid_i   = 1'b1;
      vif.imsic_csr_req_op_i      = 2'b01;
      vif.imsic_csr_req_hart_i    = h;
      vif.imsic_csr_req_file_i    = f;
      vif.imsic_csr_req_iselect_i = isel;
      vif.imsic_csr_req_wdata_i   = val;
      @(posedge vif.clk_i);
      @(negedge vif.clk_i);
      vif.imsic_csr_req_valid_i   = 1'b0;
    endtask

    task run_irq_item(bus_irq_dbg_item it);
      int unsigned h;
      logic [15:0] a16;
      logic [7:0]  strb;
      logic [63:0] w64;
      logic [31:0] rd32;
      uvm_report_server srv;

      srv = uvm_report_server::get_server();
      h   = int'(it.hart_sel);

      // --- 3A. ACLINT (MSWI / MTIMER / SSWI) ---
      case (it.aclint_ch)
        2'd0: begin // MSWI
          a16  = 16'(h * 4);
          strb = a16[2] ? 8'hF0 : 8'h0F;
          w64  = a16[2] ? (64'd1 << 32) : 64'd1;
          acl_wr(a16, w64, strb);
          sb.check_cond(vif.acl_irq_msip_o[h] == 1'b1, "ACLINT_MSIP_SET", "ACLINT MSIP set exact hart");
          acl_wr(a16, 64'd0, strb);
          sb.check_cond(vif.acl_irq_msip_o[h] == 1'b0, "ACLINT_MSIP_CLR", "ACLINT MSIP cleared");
        end
        2'd1: begin // MTIMER
          logic [63:0] cur_t;
          cur_t = vif.acl_mtime_o;
          acl_wr(16'h4000 + 16'(h * 8), cur_t + 64'd3, 8'hFF);
          @(negedge vif.clk_i);
          vif.acl_rtc_tick_i = 1'b1;
          repeat (4) @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.acl_rtc_tick_i = 1'b0;
          sb.check_cond(vif.acl_irq_mtip_o[h] == 1'b1, "ACLINT_MTIP_FIRE", "ACLINT MTIP fired on mtime >= mtimecmp");
          acl_wr(16'h4000 + 16'(h * 8), 64'hFFFF_FFFF_FFFF_FFFF, 8'hFF);
          sb.check_cond(vif.acl_irq_mtip_o[h] == 1'b0, "ACLINT_MTIP_CLR", "ACLINT MTIP cleared on mtimecmp raise");
        end
        default: begin // SSWI
          a16  = 16'hC000 + 16'(h * 4);
          strb = a16[2] ? 8'hF0 : 8'h0F;
          w64  = a16[2] ? (64'd1 << 32) : 64'd1;
          acl_wr(a16, w64, strb);
          sb.check_cond(vif.acl_irq_ssip_o[h] == 1'b1, "ACLINT_SSIP_SET", "ACLINT SSIP set");
          @(negedge vif.clk_i);
          vif.acl_ssip_clr_i = 6'd1 << h;
          @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.acl_ssip_clr_i = 6'd0;
          sb.check_cond(vif.acl_irq_ssip_o[h] == 1'b0, "ACLINT_SSIP_CLR", "ACLINT SSIP cleared via ssip_clr_i");
        end
      endcase
      cov.sample_aclint(int'(it.aclint_ch), h);

      // --- 3B. PLIC (Level/Edge x Highest-Prio / Tie-Break / Thresh-Mask) ---
      begin
        int unsigned ctx;
        int unsigned s_lo, s_hi;
        ctx  = h * 2; // M-mode context
        s_lo = 3 + (h * 4);
        s_hi = s_lo + 2;

        @(negedge vif.clk_i);
        vif.plic_irq_src_i  = 32'd0;
        vif.plic_irq_edge_i = it.plic_edge ? 32'hFFFF_FFFF : 32'd0;
        @(posedge vif.clk_i);

        // Enable both sources for context `ctx`
        plic_wr(26'h002000 + 26'(ctx * 26'h80), (32'd1 << s_lo) | (32'd1 << s_hi));

        case (it.plic_scen)
          2'd0: begin // Highest priority wins (s_hi prio 6 > s_lo prio 3)
            plic_wr(26'(s_lo * 4), 32'd3);
            plic_wr(26'(s_hi * 4), 32'd6);
            plic_wr(26'h200000 + 26'(ctx * 26'h1000), 32'd0); // thresh=0
            @(negedge vif.clk_i);
            vif.plic_irq_src_i = (32'd1 << (s_lo - 1)) | (32'd1 << (s_hi - 1));
            @(posedge vif.clk_i);
            @(negedge vif.clk_i);
            vif.plic_irq_src_i = 32'd0;
            plic_rd(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
            sb.check_cond(rd32 == 32'(s_hi), "PLIC_HI_PRIO", "PLIC claimed highest priority source");
            plic_wr(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
            plic_rd(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
            sb.check_cond(rd32 == 32'(s_lo), "PLIC_NEXT_PRIO", "PLIC claimed second source");
            plic_wr(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
          end
          2'd1: begin // Lowest-ID tie-break (both prio 5 -> s_lo MUST win!)
            plic_wr(26'(s_lo * 4), 32'd5);
            plic_wr(26'(s_hi * 4), 32'd5);
            plic_wr(26'h200000 + 26'(ctx * 26'h1000), 32'd0);
            @(negedge vif.clk_i);
            vif.plic_irq_src_i = (32'd1 << (s_lo - 1)) | (32'd1 << (s_hi - 1));
            @(posedge vif.clk_i);
            @(negedge vif.clk_i);
            vif.plic_irq_src_i = 32'd0;
            plic_rd(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
            sb.check_cond(rd32 == 32'(s_lo), "PLIC_TIE_LO_ID", "PLIC tie-break selected lowest source ID");
            plic_wr(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
            plic_rd(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
            plic_wr(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
          end
          default: begin // Threshold masking (prio 4 masked by thresh 4)
            plic_wr(26'(s_lo * 4), 32'd4);
            plic_wr(26'(s_hi * 4), 32'd0);
            plic_wr(26'h200000 + 26'(ctx * 26'h1000), 32'd4);
            @(negedge vif.clk_i);
            vif.plic_irq_src_i = (32'd1 << (s_lo - 1));
            @(posedge vif.clk_i);
            @(negedge vif.clk_i);
            sb.check_cond(vif.plic_irq_meip_o[h] == 1'b0, "PLIC_THRESH_MASK", "PLIC threshold masked equal-prio IRQ");
            vif.plic_irq_src_i = 32'd0;
            plic_wr(26'h200000 + 26'(ctx * 26'h1000), 32'd0);
            plic_rd(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
            plic_wr(26'h200000 + 26'(ctx * 26'h1000) + 26'd4, rd32);
          end
        endcase
        // Disable context enables cleanly after test
        plic_wr(26'h002000 + 26'(ctx * 26'h80), 32'd0);
        cov.sample_plic(int'(it.plic_edge), int'(it.plic_scen));
      end

      // --- 3C. APLIC + IMSIC (M/S/Guest hgeip + LE/BE + Concurrent MSI+Claim Race) ---
      begin
        logic [2:0]  file_idx;
        int unsigned guest_idx;
        logic [5:0]  eiid;
        logic [31:0] msi_addr;
        logic [31:0] msi_wdata;
        int unsigned src_s;

        guest_idx = (it.imsic_target == 2'd2) ? int'(it.guest_id) : 0;
        file_idx  = (it.imsic_target == 2'd0) ? 3'd0 :
                    ((it.imsic_target == 2'd1) ? 3'd1 : 3'(1 + guest_idx));
        eiid      = it.msi_id;
        src_s     = 1 + (h * 4);

        // Enable IMSIC target file (eidelivery=1, eie0=all-1s, eithreshold=0)
        imsic_csr_wr(3'(h), file_idx, 12'h070, 64'd1);
        imsic_csr_wr(3'(h), file_idx, 12'h072, 64'd0);
        imsic_csr_wr(3'(h), file_idx, 12'h0C0, 64'hFFFF_FFFF_FFFF_FFFE);
        imsic_csr_wr(3'(h), file_idx, 12'h080, 64'd0); // clear eip

        if (it.aia_path == 2'd0 || it.aia_path == 2'd1) begin
          // Live APLIC wired-to-MSI -> IMSIC bridge!
          logic [2:0] sm_val;
          logic       use_deleg;
          sm_val    = (it.aia_path == 2'd0) ? 3'd4 : 3'd6; // Edge1 vs Level1
          use_deleg = (it.imsic_target == 2'd1);
          @(negedge vif.clk_i);
          vif.aplic_to_imsic_en = 1'b1;
          vif.aplic_irq_src_i   = 32'd0;
          aplic_wr(16'h0000, 32'h8000_0104); // IE=1, DM=1 (MSI mode)
          aplic_wr(16'h0004 + 16'((src_s - 1) * 4), {21'd0, use_deleg, 7'd0, sm_val});
          aplic_wr(16'h3004 + 16'((src_s - 1) * 4), {14'(h), 6'(guest_idx), 1'b0, 11'(eiid)});
          aplic_wr(16'h1EDC, 32'(src_s)); // setienum

          // Assert wired source -> APLIC generates MSI -> IMSIC receives it!
          @(negedge vif.clk_i);
          vif.aplic_irq_src_i = (32'd1 << (src_s - 1));
          repeat (4) @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.aplic_irq_src_i = 32'd0;
          if (it.imsic_target == 2'd2) begin
            vif.imsic_vgein_flat_i = 18'(guest_idx) << (h * 3);
            #1;
            sb.check_cond(vif.imsic_hgeip_flat_o[h*4 + (guest_idx - 1)] && vif.imsic_irq_vseip_o[h],
                          "AIA_APLIC_GUEST_MSI", "APLIC wired IRQ delivered zero-VM-Exit Guest MSI via hgeip");
          end else if (it.imsic_target == 2'd1) begin
            #1;
            sb.check_cond(vif.imsic_irq_seip_o[h], "AIA_APLIC_S_MSI", "APLIC wired IRQ delivered S-file MSI");
          end else begin
            #1;
            sb.check_cond(vif.imsic_irq_meip_o[h], "AIA_APLIC_M_MSI", "APLIC wired IRQ delivered M-file MSI");
          end
          // Claim MSI from IMSIC
          vif.imsic_topei_claim_valid_i = 1'b1;
          vif.imsic_topei_claim_hart_i  = 3'(h);
          vif.imsic_topei_claim_file_i  = file_idx;
          #1;
          sb.check_cond(vif.imsic_topei_claim_val_o == {5'd0, 11'(eiid), 5'd0, 11'(eiid)},
                        "AIA_IMSIC_TOPEI_CLAIM", "IMSIC xtopei claimed exact APLIC MSI EIID");
          @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.imsic_topei_claim_valid_i = 1'b0;
          vif.aplic_to_imsic_en         = 1'b0;
          aplic_wr(16'h1FDC, 32'(src_s)); // clrienum
        end else begin
          // APLIC Direct mode + genmsi fallback
          @(negedge vif.clk_i);
          vif.aplic_to_imsic_en = 1'b0;
          vif.aplic_irq_src_i   = 32'd0;
          aplic_wr(16'h0000, 32'h8000_0100); // IE=1, DM=0 (Direct mode)
          aplic_wr(16'h0004 + 16'((src_s - 1) * 4), 32'd6); // Level1
          aplic_wr(16'h3004 + 16'((src_s - 1) * 4), {14'(h), 18'd1});
          aplic_wr(16'h1EDC, 32'(src_s));
          @(negedge vif.clk_i);
          vif.aplic_irq_src_i = (32'd1 << (src_s - 1));
          repeat (2) @(posedge vif.clk_i);
          #1;
          sb.check_cond(vif.aplic_direct_irq_o[h], "AIA_APLIC_DIRECT", "APLIC Direct delivery asserted hart IRQ");
          @(negedge vif.clk_i);
          vif.aplic_irq_src_i = 32'd0;
          aplic_wr(16'h1FDC, 32'(src_s));
        end
        cov.sample_aia(int'(it.aia_path), int'(it.imsic_target));

        // Direct IMSIC LE / BE + Same-Cycle Concurrent MSI+Claim Race Verification!
        if (it.imsic_target == 2'd0) begin
          msi_addr = 32'(h * 32'h1000);
        end else begin
          msi_addr = 32'h0100_0000 + 32'(((h << 3) + guest_idx) * 32'h1000);
        end
        if (it.imsic_be) begin
          msi_addr  = msi_addr + 32'h4; // seteipnum_be
          msi_wdata = {2'd0, eiid, 24'd0}; // byte-swapped into MSB!
        end else begin
          msi_wdata = {26'd0, eiid};
        end

        // Write initial MSI
        @(negedge vif.clk_i);
        vif.aplic_to_imsic_en     = 1'b0;
        vif.imsic_mmio_req_valid_i= 1'b1;
        vif.imsic_mmio_req_we_i   = 1'b1;
        vif.imsic_mmio_req_addr_i = msi_addr;
        vif.imsic_mmio_req_wdata_i= msi_wdata;
        @(posedge vif.clk_i);

        // Claim (either normal OR simultaneous with fresh MSI arrival for same ID!)
        @(negedge vif.clk_i);
        vif.imsic_topei_claim_valid_i = 1'b1;
        vif.imsic_topei_claim_hart_i  = 3'(h);
        vif.imsic_topei_claim_file_i  = 3'(file_idx);
        vif.imsic_mmio_req_valid_i    = it.imsic_race;
        vif.imsic_mmio_req_we_i       = it.imsic_race;
        vif.imsic_mmio_req_addr_i     = msi_addr;
        vif.imsic_mmio_req_wdata_i    = msi_wdata;
        #1;
        sb.check_cond(vif.imsic_topei_claim_val_o == {5'd0, 11'(eiid), 5'd0, 11'(eiid)},
                      "IMSIC_CLAIM_VAL", "IMSIC atomic claim returned exact EIID");
        @(posedge vif.clk_i);
        @(negedge vif.clk_i);
        vif.imsic_mmio_req_valid_i    = 1'b0;
        vif.imsic_topei_claim_valid_i = 1'b0;
        #1;
        if (it.imsic_race) begin
          // Newly arriving concurrent MSI MUST survive claim!
          vif.imsic_topei_claim_valid_i = 1'b1;
          #1;
          sb.check_cond(vif.imsic_topei_claim_val_o == {5'd0, 11'(eiid), 5'd0, 11'(eiid)},
                        "IMSIC_RACE_SAFE", "Concurrent MSI+claim race preserved fresh MSI");
          @(posedge vif.clk_i);
          @(negedge vif.clk_i);
          vif.imsic_topei_claim_valid_i = 1'b0;
        end
        cov.sample_imsic_race(int'(it.imsic_be), int'(it.imsic_race));
      end

      srv.txn_total_cnt++;
      srv.txn_bus_cnt++;
    endtask

    // =======================================================================
    // 4. IEEE 1149.1 JTAG TAP -> Async Toggle CDC DTM -> 6-Hart Debug DM
    // =======================================================================
    task dm_sys_tick();
      bit          take_reg, take_sba;
      logic [63:0] reg_rd, sba_rd;
      logic [5:0]  resuming;

      @(negedge vif.clk_i);
      if (vif.jtag_sys_clk_gate_i) begin
        @(posedge vif.clk_i);
        return;
      end

      // Service abstract reg / progbuf / SBA & mock hart run-control
      take_reg = vif.dm_abs_reg_req_valid_o && vif.dm_abs_reg_req_ready_i;
      reg_rd   = 64'd0;
      if (take_reg) begin
        int unsigned hh, rr;
        hh = int'(vif.dm_abs_reg_hart_o);
        rr = int'(vif.dm_abs_reg_addr_o);
        if (hh < 6 && rr >= 32'h1000 && rr < 32'h1020) begin
          if (vif.dm_abs_reg_write_o) hart_gprs[hh][rr - 32'h1000] = vif.dm_abs_reg_wdata_o;
          else                        reg_rd = hart_gprs[hh][rr - 32'h1000];
        end
      end

      for (int hh = 0; hh < 6; hh++) begin
        if (vif.dm_progbuf_exec_req_o[hh]) progbuf_exec_cnt[hh]++;
      end
      vif.dm_progbuf_exec_done_i = vif.dm_progbuf_exec_req_o;

      take_sba = vif.dm_sba_req_valid_o && vif.dm_sba_req_ready_i;
      sba_rd   = 64'd0;
      if (take_sba) begin
        logic [60:0] kaddr;
        kaddr = vif.dm_sba_req_addr_o[63:3];
        if (vif.dm_sba_req_we_o) begin
          logic [63:0] cur;
          cur = sba_ram.exists(kaddr) ? sba_ram[kaddr] : 64'd0;
          for (int b = 0; b < 8; b++) begin
            if (vif.dm_sba_req_wstrb_o[b]) cur[b*8 +: 8] = vif.dm_sba_req_wdata_o[b*8 +: 8];
          end
          sba_ram[kaddr] = cur;
        end else begin
          sba_rd = sba_ram.exists(kaddr) ? sba_ram[kaddr] : 64'd0;
        end
      end

      harts_halted          = harts_halted | vif.dm_hart_haltreq_o;
      resuming              = vif.dm_hart_resumereq_o & harts_halted;
      harts_halted          = harts_halted & ~resuming;
      vif.dm_hart_halted_i    = harts_halted;
      vif.dm_hart_running_i   = ~harts_halted;
      vif.dm_hart_resumeack_i = resuming;

      vif.dm_abs_reg_rsp_valid_i = pending_reg_rsp;
      vif.dm_abs_reg_rsp_rdata_i = next_reg_rdata;
      vif.dm_sba_rsp_valid_i     = pending_sba_rsp;
      vif.dm_sba_rsp_rdata_i     = next_sba_rdata;

      @(posedge vif.clk_i);

      pending_reg_rsp = take_reg;
      next_reg_rdata  = reg_rd;
      pending_sba_rsp = take_sba;
      next_sba_rdata  = sba_rd;
    endtask

    task jtag_step(bit tms, bit tdi, output bit tdo_sample);
      vif.jtag_tms_i = tms;
      vif.jtag_tdi_i = tdi;
      #1;
      tdo_sample     = vif.jtag_tdo_o;
      vif.jtag_tck_i = 1'b1;
      for (int k = 0; k < (jtag_sys_per_tck / 2); k++) dm_sys_tick();
      if (jtag_sys_per_tck == 0) #2;
      vif.jtag_tck_i = 1'b0;
      for (int k = 0; k < (jtag_sys_per_tck - (jtag_sys_per_tck / 2)); k++) dm_sys_tick();
      if (jtag_sys_per_tck == 0) #2;
    endtask

    /* verilator lint_off UNUSEDSIGNAL */
    task jtag_reset_to_rti();
      bit dummy;
      for (int k = 0; k < 5; k++) jtag_step(1'b1, 1'b0, dummy);
      jtag_step(1'b0, 1'b0, dummy);
    endtask

    task jtag_shift_ir(logic [4:0] ir5, output logic [4:0] out_ir);
      bit dummy, tdo;
      out_ir = 5'd0;
      jtag_step(1'b1, 1'b0, dummy); // SEL_DR
      jtag_step(1'b1, 1'b0, dummy); // SEL_IR
      jtag_step(1'b0, 1'b0, dummy); // CAP_IR
      jtag_step(1'b0, 1'b0, dummy); // SHIFT_IR
      for (int b = 0; b < 5; b++) begin
        jtag_step((b == 4), ir5[b], tdo);
        out_ir[b] = tdo;
      end
      jtag_step(1'b1, 1'b0, dummy); // UPDATE_IR
      jtag_step(1'b0, 1'b0, dummy); // RTI
    endtask

    task jtag_shift_dr(
      logic [63:0]        val,
      int unsigned        nbits,
      int unsigned        idle_cyc,
      output logic [63:0] out_dr
    );
      bit dummy, tdo;
      out_dr = 64'd0;
      jtag_step(1'b1, 1'b0, dummy); // SEL_DR
      jtag_step(1'b0, 1'b0, dummy); // CAP_DR
      jtag_step(1'b0, 1'b0, dummy); // SHIFT_DR
      for (int unsigned b = 0; b < nbits; b++) begin
        jtag_step((b == (nbits - 1)), val[b], tdo);
        out_dr[b] = tdo;
      end
      jtag_step(1'b1, 1'b0, dummy); // UPDATE_DR
      jtag_step(1'b0, 1'b0, dummy); // RTI
      for (int unsigned k = 0; k < idle_cyc; k++) jtag_step(1'b0, 1'b0, dummy);
    endtask

    task dmi_op(
      logic [6:0]         addr,
      logic [31:0]        data,
      logic [1:0]         op,
      output logic [31:0] rdata,
      output logic [1:0]  rop
    );
      logic [63:0] req64, rsp64, dummy64;
      req64 = {23'd0, addr, data, op};
      jtag_shift_dr(req64, 41, 6, dummy64);
      jtag_shift_dr(64'd0, 41, 2, rsp64);
      rop   = rsp64[1:0];
      rdata = rsp64[33:2];
    endtask

    task run_jtag_item(bus_irq_dbg_item it);
      logic [4:0]  cap_ir;
      logic [63:0] dr_out;
      logic [31:0] rd32, rd32_hi;
      logic [1:0]  rop;
      int unsigned h;
      logic [5:0]  hmask;
      uvm_report_server srv;

      srv   = uvm_report_server::get_server();
      h     = int'(it.hart_sel);
      hmask = (6'd1 << h) | 6'b10_0001; // includes hart 0, h, and non-pow2 hart 5!

      jtag_reset_to_rti();
      // Activate DM via DMI first
      jtag_shift_ir(5'h11, cap_ir);
      dmi_op(7'h10, 32'h0000_0001, 2'd2, rd32, rop);
      sb.check_cond(rop == 2'd0, "JTAG_DMACTIVE", "DMI dmcontrol.dmactive=1 OK");

      case (it.jtag_op)
        3'd0: begin // IDCODE + BYPASS + DTMCS
          jtag_reset_to_rti();
          jtag_shift_dr(64'd0, 32, 1, dr_out);
          sb.check_cond(dr_out[31:0] == 32'h1000_1F01, "JTAG_IDCODE", "IDCODE == 0x10001F01");
          jtag_shift_ir(5'h1F, cap_ir);
          sb.check_cond(cap_ir[1:0] == 2'b01, "JTAG_CAPIR", "CAPTURE-IR LSB == 2'b01");
          jtag_shift_dr(64'h5A, 9, 1, dr_out);
          sb.check_cond(dr_out[8:1] == 8'h5A, "JTAG_BYPASS", "BYPASS 1-bit delay OK");
          jtag_shift_ir(5'h10, cap_ir);
          jtag_shift_dr(64'd0, 32, 1, dr_out);
          sb.check_cond(dr_out[3:0] == 4'd1 && dr_out[9:4] == 6'd7, "JTAG_DTMCS", "DTMCS ver=1 abits=7");
        end
        3'd1: begin // Synchronous Multi-Hart Halt Group (hawindow/hasel)
          dmi_op(7'h15, {26'd0, hmask}, 2'd2, rd32, rop);
          dmi_op(7'h10, (32'd1 << 31) | (32'd1 << 26) | 32'd1, 2'd2, rd32, rop);
          sb.check_cond(harts_halted == hmask, "DM_HALT_GRP", "Synchronous halt group halted exact harts");
          dmi_op(7'h40, 32'd0, 2'd1, rd32, rop);
          sb.check_cond(rd32[5:0] == hmask, "DM_HALTSUM0", "haltsum0 matches halted mask");
        end
        3'd2: begin // Synchronous Multi-Hart Resume Group
          dmi_op(7'h15, {26'd0, hmask}, 2'd2, rd32, rop);
          dmi_op(7'h10, (32'd1 << 31) | (32'd1 << 26) | 32'd1, 2'd2, rd32, rop);
          dmi_op(7'h10, (32'd1 << 30) | (32'd1 << 26) | 32'd1, 2'd2, rd32, rop);
          sb.check_cond(harts_halted == 6'd0, "DM_RESUME_GRP", "Synchronous resume group resumed all harts");
          dmi_op(7'h11, 32'd0, 2'd1, rd32, rop);
          sb.check_cond(rd32[11] == 1'b1, "DM_ALLRUNNING", "dmstatus.allrunning == 1");
        end
        3'd3: begin // Abstract Access Register (64-bit GPR write & readback)
          dmi_op(7'h10, (32'd1 << 31) | (32'(h) << 16) | 32'd1, 2'd2, rd32, rop);
          dmi_op(7'h04, it.bus_wdata[31:0], 2'd2, rd32, rop);
          dmi_op(7'h05, it.bus_wdata[63:32], 2'd2, rd32, rop);
          dmi_op(7'h17, (32'd3 << 20) | (32'd1 << 17) | (32'd1 << 16) | 32'h100A, 2'd2, rd32, rop);
          sb.check_eq64(hart_gprs[h][10], it.bus_wdata, "DM_ABS_REG_WR", "Abstract 64b GPR write exact");
          dmi_op(7'h04, 32'd0, 2'd2, rd32, rop);
          dmi_op(7'h05, 32'd0, 2'd2, rd32, rop);
          dmi_op(7'h17, (32'd3 << 20) | (32'd1 << 17) | 32'h100A, 2'd2, rd32, rop);
          dmi_op(7'h04, 32'd0, 2'd1, rd32, rop);
          dmi_op(7'h05, 32'd0, 2'd1, rd32_hi, rop);
          sb.check_eq64({rd32_hi, rd32}, it.bus_wdata, "DM_ABS_REG_RD", "Abstract 64b GPR readback exact");
        end
        3'd4: begin // Progbuf Postexec on halted hart
          int unsigned pb_before;
          pb_before = progbuf_exec_cnt[h];
          dmi_op(7'h10, (32'd1 << 31) | (32'(h) << 16) | 32'd1, 2'd2, rd32, rop);
          dmi_op(7'h20, 32'h0010_0073, 2'd2, rd32, rop); // ebreak
          dmi_op(7'h17, (32'd3 << 20) | (32'd1 << 18) | (32'd1 << 17) | 32'h100B, 2'd2, rd32, rop);
          sb.check_cond(progbuf_exec_cnt[h] == (pb_before + 1), "DM_PROGBUF_EXEC",
                        "postexec triggered progbuf execution on target hart");
        end
        3'd5: begin // Abstract Access Memory (64-bit write + read)
          logic [31:0] ma;
          ma = 32'h8000_1000 + 32'(h * 16);
          dmi_op(7'h06, ma, 2'd2, rd32, rop);
          dmi_op(7'h07, 32'd0, 2'd2, rd32, rop);
          dmi_op(7'h04, it.bus_wdata[31:0], 2'd2, rd32, rop);
          dmi_op(7'h05, it.bus_wdata[63:32], 2'd2, rd32, rop);
          dmi_op(7'h17, (32'd2 << 24) | (32'd3 << 20) | (32'd1 << 16), 2'd2, rd32, rop);
          sb.check_eq64(sba_ram[{32'd0, ma[31:3]}], it.bus_wdata, "DM_ABS_MEM_64B",
                        "Abstract Access Memory 64b write landed cleanly");
        end
        3'd6: begin // 64-bit SBA write + autoinc + sbreadonaddr readback
          logic [31:0] sa;
          sa = 32'h8000_2000 + 32'(h * 32);
          dmi_op(7'h38, (32'd3 << 17) | (32'd1 << 16), 2'd2, rd32, rop); // sbaccess=64b, autoinc=1
          dmi_op(7'h3A, 32'd0, 2'd2, rd32, rop);
          dmi_op(7'h39, sa, 2'd2, rd32, rop);
          dmi_op(7'h3D, it.bus_wdata[63:32], 2'd2, rd32, rop);
          dmi_op(7'h3C, it.bus_wdata[31:0], 2'd2, rd32, rop); // write #1 + autoinc
          dmi_op(7'h3D, ~it.bus_wdata[63:32], 2'd2, rd32, rop);
          dmi_op(7'h3C, ~it.bus_wdata[31:0], 2'd2, rd32, rop); // write #2 to sa+8
          sb.check_eq64(sba_ram[{32'd0, sa[31:3]}], it.bus_wdata, "DM_SBA_WR1", "SBA 64b write #1 exact");
          sb.check_eq64(sba_ram[{32'd0, sa[31:3]} + 61'd1], ~it.bus_wdata, "DM_SBA_WR2", "SBA autoinc write #2 exact");
          // Readback via sbreadonaddr=1
          dmi_op(7'h38, (32'd1 << 20) | (32'd3 << 17) | (32'd1 << 16), 2'd2, rd32, rop);
          dmi_op(7'h39, sa, 2'd2, rd32, rop);
          dmi_op(7'h3C, 32'd0, 2'd1, rd32, rop);
          dmi_op(7'h3D, 32'd0, 2'd1, rd32_hi, rop);
          sb.check_eq64({rd32_hi, rd32}, it.bus_wdata, "DM_SBA_RD", "SBA sbreadonaddr 64b readback exact");
        end
        default: begin // Async CDC Busy Overrun + Payload Preservation + dmireset Recovery!
          logic [31:0] magic32;
          bit dummy;
          magic32 = it.bus_wdata[31:0] | 32'h0000_0001;
          vif.jtag_sys_clk_gate_i = 1'b1;
          jtag_sys_per_tck        = 0;
          jtag_shift_dr({23'd0, 7'h04, magic32, 2'd2}, 41, 0, dr_out); // Launches in TCK domain
          sb.check_cond(vif.dtm_busy_tck_o == 1'b1, "JTAG_CDC_BUSY", "DTM busy asserted while sys_clk stalled");
          jtag_shift_dr({23'd0, 7'h04, 32'hDEAD_9999, 2'd2}, 41, 0, dr_out); // Overrun -> BUSY(3)
          sb.check_cond(dr_out[1:0] == 2'd3 && vif.dtm_dmistat_tck_o == 2'd3,
                        "JTAG_CDC_OVERRUN", "CDC overrun returned op=3 and latched sticky dmistat=3");
          vif.jtag_sys_clk_gate_i = 1'b0;
          jtag_sys_per_tck        = 5;
          for (int k = 0; k < 10; k++) jtag_step(1'b0, 1'b0, dummy);
          // Clear sticky dmistat via DTMCS.dmireset
          jtag_shift_ir(5'h10, cap_ir);
          jtag_shift_dr(64'd1 << 16, 32, 2, dr_out);
          sb.check_cond(vif.dtm_dmistat_tck_o == 2'd0, "JTAG_DMIRESET", "DTMCS.dmireset cleared sticky dmistat");
          jtag_shift_ir(5'h11, cap_ir);
          dmi_op(7'h04, 32'd0, 2'd1, rd32, rop);
          sb.check_cond(rd32 == magic32, "JTAG_CDC_PRESERVE",
                        "In-flight first DMI payload survived CDC overrun intact");
        end
      endcase

      cov.sample_jtag(int'(it.jtag_op));
      srv.txn_total_cnt++;
      srv.txn_bus_cnt++;
    endtask
    /* verilator lint_on UNUSEDSIGNAL */
  endclass

  // IEEE 1800.2 UVM Sequence for Bus / IRQ / Debug Constrained-Random Stress
  class seq_bus_irq_debug_rand extends uvm_sequence #(bus_irq_dbg_item);
    bus_irq_dbg_driver drv;
    int unsigned       items_per_seed;

    function new(
      string             name = "seq_bus_irq_debug_rand",
      bus_irq_dbg_driver d    = null,
      int unsigned       s    = 1,
      int unsigned       n    = 4
    );
      super.new(name, s);
      drv            = d;
      items_per_seed = n;
    endfunction

    virtual task body();
      bus_irq_dbg_item it;
      drv.clear_and_reset();

      for (int unsigned k = 0; k < items_per_seed; k++) begin
        it = new($sformatf("bus_it_%0d_%0d", seed, k));
        it.seed_id = seed;
        it.do_randomize(m_rng);
        // Balance randomized coverage across all cross-dimensions across seeds
        if (k == 0) begin
          int unsigned idx24;
          idx24        = seed % 24;
          it.axi_kind  = 2'(idx24 / 6);
          it.axi_resp  = 2'((idx24 / 2) % 3);
          it.axi_stall = 1'(idx24 & 1);
          it.bus_addr  = (it.axi_kind == 2'd3)
                         ? (64'h0000_0000_1000_0000 + {52'd0, 12'((seed & 15) * 64)})
                         : (64'h0000_0000_8000_0000 + {52'd0, 12'((seed & 15) * 64)});
          it.tlc_kind     = 2'((seed >> 1) & 3);
          it.tlc_stall    = 1'(seed & 1);
          it.aclint_ch    = 2'((seed / 4) % 3);
          it.hart_sel     = 3'(seed & 3);
          it.plic_edge    = 1'(seed & 1);
          it.plic_scen    = 2'((seed / 2) % 3);
          it.aia_path     = 2'((seed / 3) % 3);
          it.imsic_target = 2'(seed % 3);
          it.imsic_be     = 1'((seed >> 1) & 1);
          it.imsic_race   = 1'(seed & 1);
          it.jtag_op      = 3'(seed & 7);
        end
        drv.run_axi4_item(it, m_rng);
        drv.run_tlc_item(it, m_rng);
        drv.run_irq_item(it);
        if (k == 0) drv.run_jtag_item(it);
      end
    endtask
  endclass

endpackage : seq_bus_irq_debug_rand_pkg

`default_nettype wire
`endif // SEQ_BUS_IRQ_DEBUG_RAND_SV_
