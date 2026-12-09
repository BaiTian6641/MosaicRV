// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Coherent Core + Project Chimera Programmable Frontend Complex
// (`mosaic_chimera_complex`).
//
// Integrates:
//   * `mosaic_core`        (RV64GCV out-of-order CPU with L1I/L1D + LPP-L0)
//   * `mosaic_chimera_top` (Programmable Frontend: IBUF + ParseVM + CBC + MicroVM)
//   * `CHIMERA_MMIO_BASE` 64-bit MMIO Bridge (default `MOSAIC_CLINT_BASE`)
//   * Unified single-outstanding External DMEM Arbiter (Core <-> Chimera <-> RAM)
//   * Registered bidirectional coherence snoops (ZERO combinational loops):
//       - Core stores / AMOs / FENCE.I / ext_write -> Chimera CBC + IBUF inv
//       - Chimera committed stores -> Core ext_write L1D + LPP-L0 invalidation

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_uop_pkg.sv"

/* verilator lint_off PINCONNECTEMPTY */
module mosaic_chimera_complex #(
    parameter int unsigned CC_ROB_N    = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    parameter int unsigned CC_FETCH_N  = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    parameter int unsigned CC_REQ_ID_W = (CC_FETCH_N <= 1) ? 1 : $clog2(CC_FETCH_N),
    parameter int unsigned CC_EPOCH_W  = (CC_ROB_N <= 1) ? 2 : $clog2(CC_ROB_N) + 1,
    parameter int unsigned CC_RET_N          = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    parameter logic [63:0] RESET_PC          = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter logic [63:0] CHIMERA_MMIO_BASE = mosaic_cfg_pkg::MOSAIC_CLINT_BASE,
    parameter bit          FORCE_WAVE10D4    = 1'b0
) (
    input  logic        clk,
    input  logic        rst,

    // Core feature controls & external coherence write snoop input
    input  logic        cache_en_i,
    input  logic        fe_opt_en_i,
    input  logic        unconv_b2_en_i,
    input  logic        ext_write_valid_i,
    input  logic [63:0] ext_write_addr_i,
    input  logic [3:0]  ext_write_bytes_i,

    // Core instruction memory port
    output logic                   imem_req_valid_o,
    output logic                   imem_req_we_o,
    output logic [63:0]            imem_req_addr_o,
    output logic [2:0]             imem_req_size_o,
    output logic [7:0]             imem_req_wstrb_o,
    output logic [63:0]            imem_req_wdata_o,
    output logic [CC_REQ_ID_W-1:0] imem_req_id_o,
    output logic [CC_EPOCH_W-1:0]  imem_req_epoch_o,
    input  logic                   imem_req_ready_i,
    input  logic                   imem_rsp_valid_i,
    output logic                   imem_rsp_ready_o,
    input  logic [63:0]            imem_rsp_rdata_i,
    input  logic                   imem_rsp_fault_i,
    input  logic [CC_REQ_ID_W-1:0] imem_rsp_id_i,
    input  logic [CC_EPOCH_W-1:0]  imem_rsp_epoch_i,
    input  logic [2:0]             imem_rsp_len_i,

    // Chimera instruction memory port
    output logic        ch_imem_req_valid_o,
    input  logic        ch_imem_req_ready_i,
    output logic [63:0] ch_imem_req_addr_o,
    input  logic        ch_imem_rsp_valid_i,
    output logic        ch_imem_rsp_ready_o,
    input  logic [63:0] ch_imem_rsp_rdata_i,
    input  logic        ch_imem_rsp_fault_i,

    // Unified external data memory port (shared between core & Chimera)
    output logic        dmem_req_valid_o,
    output logic        dmem_req_we_o,
    output logic [63:0] dmem_req_addr_o,
    output logic [2:0]  dmem_req_size_o,
    output logic [7:0]  dmem_req_wstrb_o,
    output logic [63:0] dmem_req_wdata_o,
    output logic        dmem_req_amo_o,
    output logic [3:0]  dmem_req_amo_op_o,
    output logic        dmem_req_aq_o,
    output logic        dmem_req_rl_o,
    input  logic        dmem_req_ready_i,
    input  logic        dmem_rsp_valid_i,
    output logic        dmem_rsp_ready_o,
    input  logic [63:0] dmem_rsp_rdata_i,
    input  logic        dmem_rsp_fault_i,

    // Chimera guest register debug preload / readback
    input  logic [4:0]  ch_dbg_guest_idx_i,
    output logic [63:0] ch_dbg_guest_val_o,
    input  logic        ch_dbg_guest_wr_en_i,
    input  logic [4:0]  ch_dbg_guest_wr_idx_i,
    input  logic [63:0] ch_dbg_guest_wr_val_i,

    // Core & Chimera observation / coherence telemetry
    output logic [31:0]          o_core_commit_ctr_o,
    output logic [CC_RET_N-1:0]  o_core_ev_valid_o,
    output logic [CC_RET_N-1:0]  o_core_ev_store_o,
    output logic [CC_RET_N*64-1:0] o_core_ev_store_addr_o,
    output logic [31:0]          o_core_l0_hit_ctr_o,
    output logic [31:0]          o_core_l0_inv_ctr_o,
    output logic [63:0]          o_ch_pc_o,
    output logic [2:0]           o_ch_pack_state_o,
    output logic [7:0]           o_ch_decode_epoch_o,
    output logic [31:0]          o_ch_commit_ctr_o,
    output logic [31:0]          o_ch_cbc_hit_ctr_o,
    output logic [31:0]          o_ch_cbc_scrub_ctr_o,
    output logic                 o_ch_cbc_dbg_valid_o,
    output logic [63:0]          o_ch_cbc_dbg_field0_o,
    output logic [3:0]           o_ch_ibuf_bvalid_o,
    output logic [31:0]          o_ch_ibuf_hit_ctr_o,
    output logic [31:0]          o_snoop_core_to_ch_ctr_o,
    output logic [31:0]          o_snoop_ch_to_core_ctr_o,
    output logic [31:0]          o_mmio_txn_ctr_o,

    // Wave 11C: Programmable Frontend Policy & Telemetry
    output logic [31:0]          o_fe_policy_eff_o,
    output logic [31:0]          o_fe_fus_ext_ctr_o,
    output logic [31:0]          o_fe_lb_multibr_hit_ctr_o
);

    // -------------------------------------------------------------------------
    // Core <-> Wrapper Wires
    // -------------------------------------------------------------------------
    logic                           core_imem_req_valid_w;
    /* verilator lint_off UNUSEDSIGNAL */
    mosaic_uop_pkg::mem_req_t       core_imem_req_w;
    /* verilator lint_on UNUSEDSIGNAL */
    mosaic_uop_pkg::mem_rsp_t       core_imem_rsp_w;

    logic                           core_dmem_req_valid_w;
    mosaic_uop_pkg::mem_req_t       core_dmem_req_w;
    logic                           core_dmem_req_ready_c;
    logic                           core_dmem_rsp_valid_c;
    logic                           core_dmem_rsp_ready_w;
    mosaic_uop_pkg::mem_rsp_t       core_dmem_rsp_c;

    logic                           core_ext_wr_valid_c;
    logic [63:0]                    core_ext_wr_addr_c;
    logic [3:0]                     core_ext_wr_bytes_c;

    logic [CC_RET_N-1:0]            core_ev_valid_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [CC_RET_N-1:0][31:0]      core_ev_insn_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [CC_RET_N-1:0]            core_ev_store_w;
    logic [CC_RET_N-1:0][63:0]      core_ev_store_addr_w;

    logic                           core_coh_wr_valid_w;
    logic [63:0]                    core_coh_wr_addr_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0]                     core_coh_wr_bytes_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic                           core_coh_wr_all_w;

    logic [31:0]                    core_fe_policy_eff_w;
    logic [31:0]                    core_fe_fus_ext_ctr_w;
    logic [31:0]                    core_fe_lb_multibr_hit_ctr_w;

    // -------------------------------------------------------------------------
    // Chimera <-> Wrapper Wires
    // -------------------------------------------------------------------------
    logic        ch_dmem_req_valid_w;
    logic        ch_dmem_req_ready_c;
    logic        ch_dmem_req_we_w;
    logic [63:0] ch_dmem_req_addr_w;
    logic [63:0] ch_dmem_req_wdata_w;
    logic [1:0]  ch_dmem_req_size_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        ch_dmem_req_commit_auth_w;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        ch_dmem_rsp_valid_c;
    logic        ch_dmem_rsp_ready_w;
    logic [63:0] ch_dmem_rsp_rdata_c;
    logic        ch_dmem_rsp_fault_c;

    logic        ch_cfg_ready_w;
    logic        ch_xcmd_ready_w;
    logic        ch_xcmd_ok_w;
    logic        ch_xcmd_reject_w;
    logic [7:0]  ch_xcmd_fault_code_w;
    logic [2:0]  ch_pack_state_w;
    logic [2:0]  ch_staged_state_w;
    logic [31:0] ch_active_pack_hash_w;
    logic [7:0]  ch_decode_epoch_w;
    logic        ch_entered_w;
    logic        ch_freeze_admission_w;
    logic        ch_macro_inflight_w;
    logic        ch_halted_fault_w;
    logic [7:0]  ch_fault_code_w;
    logic [3:0]  ch_ibuf_bvalid_w;
    logic [63:0] ch_pc_w;
    logic [31:0] ch_cbc_hit_ctr_w;
    logic [31:0] ch_cbc_miss_ctr_w;
    logic [31:0] ch_commit_ctr_w;
    logic [31:0] ch_cbc_scrub_ctr_w;
    logic        ch_cbc_dbg_valid_w;
    logic [63:0] ch_cbc_dbg_field0_w;
    logic [31:0] ch_ibuf_hit_ctr_w;

    // -------------------------------------------------------------------------
    // MMIO Aperture Bridge State (CHIMERA_MMIO_BASE + 0x000 .. + 0xFFF)
    // -------------------------------------------------------------------------
    logic        mmio_run_en_q;
    logic        mmio_exec_perm_ok_q;
    logic        mmio_soft_rst_q;
    logic        mmio_phys_hi_val_q;
    logic [7:0]  mmio_mode_key_q;
    logic [15:0] mmio_asid_q;
    logic [15:0] mmio_code_gen_q;
    logic [43:0] mmio_phys_page_q;
    logic [43:0] mmio_phys_page_hi_q;
    logic [31:0] mmio_hw_caps_q;

    logic        mmio_pc_set_valid_q;
    logic [63:0] mmio_pc_set_val_q;
    logic        mmio_redirect_valid_q;
    logic [63:0] mmio_redirect_pc_q;

    logic [1:0]  mmio_cfg_op_q;
    logic [9:0]  mmio_cfg_idx_q;
    logic [2:0]  mmio_cfg_subword_q;
    logic [63:0] mmio_cfg_data_q;
    logic        mmio_cfg_pending_q;

    logic [2:0]  mmio_xcmd_op_q;
    logic [63:0] mmio_xcmd_arg_q;
    logic        mmio_xcmd_pending_q;
    logic        mmio_last_xcmd_ok_q;
    logic        mmio_last_xcmd_reject_q;
    logic [7:0]  mmio_last_xcmd_fault_q;

    logic        mmio_fence_i_pulse_q;
    logic        mmio_inv_pulse_q;
    logic [63:0] mmio_inv_addr_q;
    logic [3:0]  mmio_cbc_dbg_set_q;
    logic        mmio_cbc_dbg_way_q;
    logic [4:0]  mmio_guest_dbg_idx_q;
    logic        mmio_guest_wr_en_q;
    logic [4:0]  mmio_guest_wr_idx_q;
    logic [63:0] mmio_guest_wr_val_q;

    logic        mmio_rsp_valid_q;
    logic [63:0] mmio_rsp_data_q;
    logic [31:0] mmio_txn_ctr_q;
    logic [31:0] mmio_fe_policy_q;
    logic        mmio_fe_policy_ovr_q;

    // -------------------------------------------------------------------------
    // Unified External DMEM Arbiter (1 in-flight request across Core / Chimera)
    // -------------------------------------------------------------------------
    typedef enum logic [1:0] {
        DMEM_IDLE    = 2'd0,
        DMEM_CORE    = 2'd1,
        DMEM_CHIMERA = 2'd2
    } dmem_owner_e;

    dmem_owner_e dmem_owner_q;
    logic        dmem_rr_ch_prio_q;
    logic        core_is_mmio_c;
    logic        core_ext_dmem_req_c;
    logic        grant_core_ext_c;
    logic        grant_ch_ext_c;

    // -------------------------------------------------------------------------
    // Registered Bidirectional Coherence Snoops (no combinational loops)
    // -------------------------------------------------------------------------
    logic        snoop_to_ch_valid_q;
    logic [63:0] snoop_to_ch_addr_q;
    logic        snoop_to_ch_fence_i_q;
    logic [31:0] snoop_core_to_ch_ctr_q;

    logic        snoop_to_core_valid_q;
    logic [63:0] snoop_to_core_addr_q;
    logic [3:0]  snoop_to_core_bytes_q;
    logic [31:0] snoop_ch_to_core_ctr_q;

    logic        ch_coh_inv_valid_c;
    logic [63:0] ch_coh_inv_addr_c;
    logic        ch_fence_i_c;
    logic [4:0]  ch_guest_idx_mux_c;
    logic        ch_guest_wr_en_mux_c;
    logic [4:0]  ch_guest_wr_idx_mux_c;
    logic [63:0] ch_guest_wr_val_mux_c;

    // -------------------------------------------------------------------------
    // Core IMEM pass-through
    // -------------------------------------------------------------------------
    assign imem_req_valid_o = core_imem_req_valid_w;
    assign imem_req_we_o    = core_imem_req_w.we;
    assign imem_req_addr_o  = core_imem_req_w.addr;
    assign imem_req_size_o  = core_imem_req_w.size;
    assign imem_req_wstrb_o = core_imem_req_w.wstrb;
    assign imem_req_wdata_o = core_imem_req_w.wdata;

    assign core_imem_rsp_w.rdata = imem_rsp_rdata_i;
    assign core_imem_rsp_w.fault = imem_rsp_fault_i;

    // -------------------------------------------------------------------------
    // MMIO decode & External DMEM Arbitration
    // -------------------------------------------------------------------------
    assign core_is_mmio_c      = (core_dmem_req_w.addr[63:12] == CHIMERA_MMIO_BASE[63:12]);
    assign core_ext_dmem_req_c = core_dmem_req_valid_w && !core_is_mmio_c;

    always_comb begin : comb_dmem_arb
        logic core_mmio_ok_v;

        grant_core_ext_c = 1'b0;
        grant_ch_ext_c   = 1'b0;

        if ((dmem_owner_q == DMEM_IDLE) && dmem_req_ready_i) begin
            if (core_ext_dmem_req_c && ch_dmem_req_valid_w) begin
                if (dmem_rr_ch_prio_q) begin
                    grant_ch_ext_c = 1'b1;
                end else begin
                    grant_core_ext_c = 1'b1;
                end
            end else if (core_ext_dmem_req_c) begin
                grant_core_ext_c = 1'b1;
            end else if (ch_dmem_req_valid_w) begin
                grant_ch_ext_c = 1'b1;
            end
        end

        core_mmio_ok_v = core_is_mmio_c && !mmio_rsp_valid_q &&
                         (dmem_owner_q == DMEM_IDLE) &&
                         !mmio_cfg_pending_q && !mmio_xcmd_pending_q;

        core_dmem_req_ready_c = core_is_mmio_c ? core_mmio_ok_v : grant_core_ext_c;
        ch_dmem_req_ready_c   = grant_ch_ext_c;

        dmem_req_valid_o = (dmem_owner_q == DMEM_IDLE) &&
                           (grant_core_ext_c || grant_ch_ext_c);
        if (grant_ch_ext_c) begin
            dmem_req_we_o     = ch_dmem_req_we_w;
            dmem_req_addr_o   = ch_dmem_req_addr_w;
            dmem_req_size_o   = {1'b0, ch_dmem_req_size_w};
            dmem_req_wstrb_o  = ch_dmem_req_we_w
                                ? mosaic_uop_pkg::expected_wstrb({1'b0, ch_dmem_req_size_w},
                                                                 ch_dmem_req_addr_w[2:0])
                                : 8'h00;
            dmem_req_wdata_o  = ch_dmem_req_wdata_w << {ch_dmem_req_addr_w[2:0], 3'b000};
            dmem_req_amo_o    = 1'b0;
            dmem_req_amo_op_o = mosaic_pkg::AMO_ADD;
            dmem_req_aq_o     = 1'b0;
            dmem_req_rl_o     = 1'b0;
        end else begin
            dmem_req_we_o     = core_dmem_req_w.we;
            dmem_req_addr_o   = core_dmem_req_w.addr;
            dmem_req_size_o   = core_dmem_req_w.size;
            dmem_req_wstrb_o  = core_dmem_req_w.wstrb;
            dmem_req_wdata_o  = core_dmem_req_w.wdata;
            dmem_req_amo_o    = core_dmem_req_w.amo;
            dmem_req_amo_op_o = core_dmem_req_w.amo_op;
            dmem_req_aq_o     = core_dmem_req_w.aq;
            dmem_req_rl_o     = core_dmem_req_w.rl;
        end

        if (mmio_rsp_valid_q) begin
            core_dmem_rsp_valid_c = 1'b1;
            core_dmem_rsp_c.rdata = mmio_rsp_data_q;
            core_dmem_rsp_c.fault = 1'b0;
        end else if (dmem_owner_q == DMEM_CORE) begin
            core_dmem_rsp_valid_c = dmem_rsp_valid_i;
            core_dmem_rsp_c.rdata = dmem_rsp_rdata_i;
            core_dmem_rsp_c.fault = dmem_rsp_fault_i;
        end else begin
            core_dmem_rsp_valid_c = 1'b0;
            core_dmem_rsp_c.rdata = 64'd0;
            core_dmem_rsp_c.fault = 1'b0;
        end

        ch_dmem_rsp_valid_c = (dmem_owner_q == DMEM_CHIMERA) ? dmem_rsp_valid_i : 1'b0;
        ch_dmem_rsp_rdata_c = dmem_rsp_rdata_i;
        ch_dmem_rsp_fault_c = dmem_rsp_fault_i;

        dmem_rsp_ready_o = (dmem_owner_q == DMEM_CORE)    ? core_dmem_rsp_ready_w :
                           (dmem_owner_q == DMEM_CHIMERA) ? ch_dmem_rsp_ready_w : 1'b0;
    end

    // -------------------------------------------------------------------------
    // MMIO Bridge, Arbiter Owner, & Registered Bidirectional Snoops
    // -------------------------------------------------------------------------
    always_ff @(posedge clk) begin : ff_complex_ctrl
        if (rst) begin
            mmio_run_en_q          <= 1'b0;
            mmio_exec_perm_ok_q    <= 1'b1;
            mmio_soft_rst_q        <= 1'b0;
            mmio_phys_hi_val_q     <= 1'b0;
            mmio_mode_key_q        <= 8'd0;
            mmio_asid_q            <= 16'd0;
            mmio_code_gen_q        <= 16'd0;
            mmio_phys_page_q       <= 44'd0;
            mmio_phys_page_hi_q    <= 44'd0;
            mmio_hw_caps_q         <= 32'h0000_00FF;
            mmio_pc_set_valid_q    <= 1'b0;
            mmio_pc_set_val_q      <= 64'd0;
            mmio_redirect_valid_q  <= 1'b0;
            mmio_redirect_pc_q     <= 64'd0;
            mmio_cfg_op_q          <= 2'd0;
            mmio_cfg_idx_q         <= 10'd0;
            mmio_cfg_subword_q     <= 3'd0;
            mmio_cfg_data_q        <= 64'd0;
            mmio_cfg_pending_q     <= 1'b0;
            mmio_xcmd_op_q         <= 3'd0;
            mmio_xcmd_arg_q        <= 64'd0;
            mmio_xcmd_pending_q    <= 1'b0;
            mmio_last_xcmd_ok_q    <= 1'b0;
            mmio_last_xcmd_reject_q <= 1'b0;
            mmio_last_xcmd_fault_q <= 8'd0;
            mmio_fence_i_pulse_q   <= 1'b0;
            mmio_inv_pulse_q       <= 1'b0;
            mmio_inv_addr_q        <= 64'd0;
            mmio_cbc_dbg_set_q     <= 4'd0;
            mmio_cbc_dbg_way_q     <= 1'b0;
            mmio_guest_dbg_idx_q   <= 5'd0;
            mmio_guest_wr_en_q     <= 1'b0;
            mmio_guest_wr_idx_q    <= 5'd0;
            mmio_guest_wr_val_q    <= 64'd0;
            mmio_rsp_valid_q       <= 1'b0;
            mmio_rsp_data_q        <= 64'd0;
            mmio_txn_ctr_q         <= 32'd0;
            mmio_fe_policy_q       <= 32'h0001_FFFF;
            mmio_fe_policy_ovr_q   <= 1'b0;

            dmem_owner_q           <= DMEM_IDLE;
            dmem_rr_ch_prio_q      <= 1'b0;

            snoop_to_ch_valid_q    <= 1'b0;
            snoop_to_ch_addr_q     <= 64'd0;
            snoop_to_ch_fence_i_q  <= 1'b0;
            snoop_core_to_ch_ctr_q <= 32'd0;

            snoop_to_core_valid_q  <= 1'b0;
            snoop_to_core_addr_q   <= 64'd0;
            snoop_to_core_bytes_q  <= 4'd0;
            snoop_ch_to_core_ctr_q <= 32'd0;
        end else begin
            logic        ret_store_v;
            logic [63:0] ret_store_addr_v;
            logic        ret_fence_i_v;
            logic        core_dmem_wr_v;
            logic        to_ch_fire_v;
            logic [63:0] to_ch_addr_v;
            logic        to_core_fire_v;

            // Default 1-cycle pulses
            mmio_pc_set_valid_q   <= 1'b0;
            mmio_redirect_valid_q <= 1'b0;
            mmio_fence_i_pulse_q  <= 1'b0;
            mmio_inv_pulse_q      <= 1'b0;
            mmio_guest_wr_en_q    <= 1'b0;

            // Clear pending config/xcmd handshakes on Chimera acceptance
            if (mmio_cfg_pending_q && ch_cfg_ready_w) begin
                mmio_cfg_pending_q <= 1'b0;
            end
            if (mmio_xcmd_pending_q && ch_xcmd_ready_w) begin
                mmio_xcmd_pending_q     <= 1'b0;
                mmio_last_xcmd_ok_q     <= ch_xcmd_ok_w;
                mmio_last_xcmd_reject_q <= ch_xcmd_reject_w;
                mmio_last_xcmd_fault_q  <= ch_xcmd_fault_code_w;
            end

            // External DMEM owner FSM
            if (mmio_rsp_valid_q && core_dmem_rsp_ready_w) begin
                mmio_rsp_valid_q <= 1'b0;
            end
            case (dmem_owner_q)
                DMEM_IDLE: begin
                    if (grant_ch_ext_c) begin
                        dmem_owner_q      <= DMEM_CHIMERA;
                        dmem_rr_ch_prio_q <= 1'b0;
                    end else if (grant_core_ext_c) begin
                        dmem_owner_q      <= DMEM_CORE;
                        dmem_rr_ch_prio_q <= 1'b1;
                    end
                end
                DMEM_CORE: begin
                    if (dmem_rsp_valid_i && core_dmem_rsp_ready_w) begin
                        dmem_owner_q <= DMEM_IDLE;
                    end
                end
                DMEM_CHIMERA: begin
                    if (dmem_rsp_valid_i && ch_dmem_rsp_ready_w) begin
                        dmem_owner_q <= DMEM_IDLE;
                    end
                end
                default: dmem_owner_q <= DMEM_IDLE;
            endcase

            // MMIO transaction handling (CHIMERA_MMIO_BASE + 0x000 .. + 0xFFF)
            if (core_dmem_req_valid_w && core_is_mmio_c && core_dmem_req_ready_c) begin
                logic [8:0]  reg_off_v;
                logic [63:0] wmask_v;
                logic [63:0] rval_v;

                reg_off_v = core_dmem_req_w.addr[11:3];
                for (int unsigned b = 0; b < 8; b = b + 1) begin
                    wmask_v[b*8 +: 8] = core_dmem_req_w.wstrb[b] ? 8'hFF : 8'h00;
                end
                mmio_rsp_valid_q <= 1'b1;
                mmio_txn_ctr_q   <= mmio_txn_ctr_q + 32'd1;

                if (core_dmem_req_w.we) begin
                    logic [63:0] wd_v;
                    wd_v = core_dmem_req_w.wdata & wmask_v;
                    mmio_rsp_data_q <= 64'd0;
                    case (reg_off_v)
                        9'h000: begin // CTRL
                            mmio_run_en_q       <= wd_v[0];
                            mmio_exec_perm_ok_q <= wd_v[1];
                            mmio_soft_rst_q     <= wd_v[2];
                            mmio_phys_hi_val_q  <= wd_v[3];
                            mmio_mode_key_q     <= wd_v[11:4];
                            mmio_asid_q         <= wd_v[27:12];
                            mmio_code_gen_q     <= wd_v[43:28];
                        end
                        9'h001: begin // PC_SET (0x008)
                            mmio_pc_set_valid_q <= 1'b1;
                            mmio_pc_set_val_q   <= wd_v;
                        end
                        9'h002: mmio_phys_page_q    <= wd_v[43:0]; // 0x010
                        9'h003: mmio_phys_page_hi_q <= wd_v[43:0]; // 0x018
                        9'h004: mmio_hw_caps_q      <= wd_v[31:0]; // 0x020
                        9'h005: begin // REDIRECT (0x028)
                            mmio_redirect_valid_q <= 1'b1;
                            mmio_redirect_pc_q    <= wd_v;
                        end
                        9'h006: begin // CFG_CTRL (0x030)
                            mmio_cfg_op_q      <= wd_v[1:0];
                            mmio_cfg_idx_q     <= wd_v[11:2];
                            mmio_cfg_subword_q <= wd_v[14:12];
                        end
                        9'h007: begin // CFG_DATA (0x038)
                            mmio_cfg_data_q    <= wd_v;
                            mmio_cfg_pending_q <= 1'b1;
                        end
                        9'h008: mmio_xcmd_arg_q <= wd_v; // XCMD_ARG (0x040)
                        9'h009: begin // XCMD_ISSUE (0x048)
                            mmio_xcmd_op_q      <= wd_v[2:0];
                            mmio_xcmd_pending_q <= 1'b1;
                        end
                        9'h00A: begin // INV_CTRL (0x050)
                            mmio_fence_i_pulse_q <= wd_v[0];
                            mmio_inv_pulse_q     <= wd_v[1];
                        end
                        9'h00B: mmio_inv_addr_q <= wd_v; // INV_ADDR (0x058)
                        9'h010: begin // CBC_DBG_SEL (0x080)
                            mmio_cbc_dbg_set_q <= wd_v[3:0];
                            mmio_cbc_dbg_way_q <= wd_v[4];
                        end
                        9'h012: mmio_guest_dbg_idx_q <= wd_v[4:0]; // GUEST_DBG_SEL (0x090)
                        9'h013: begin // GUEST_DBG_DATA (0x098)
                            mmio_guest_wr_en_q  <= 1'b1;
                            mmio_guest_wr_idx_q <= mmio_guest_dbg_idx_q;
                            mmio_guest_wr_val_q <= wd_v;
                        end
                        9'h014: begin // FE_POLICY (0x0A0): [31:0] mask, [32] override enable
                            mmio_fe_policy_q     <= wd_v[31:0];
                            mmio_fe_policy_ovr_q <= wd_v[32];
                        end
                        default: ;
                    endcase
                end else begin
                    rval_v = 64'd0;
                    case (reg_off_v)
                        9'h000: rval_v = {20'd0, mmio_code_gen_q, mmio_asid_q, mmio_mode_key_q,
                                          mmio_phys_hi_val_q, mmio_soft_rst_q,
                                          mmio_exec_perm_ok_q, mmio_run_en_q};
                        9'h001: rval_v = ch_pc_w;
                        9'h002: rval_v = {20'd0, mmio_phys_page_q};
                        9'h003: rval_v = {20'd0, mmio_phys_page_hi_q};
                        9'h004: rval_v = {32'd0, mmio_hw_caps_q};
                        9'h006: rval_v = {49'd0, mmio_cfg_subword_q, mmio_cfg_idx_q, mmio_cfg_op_q};
                        9'h007: rval_v = {63'd0, mmio_cfg_pending_q};
                        9'h008: rval_v = mmio_xcmd_arg_q;
                        9'h009: rval_v = {24'd0, mmio_last_xcmd_fault_q, 29'd0,
                                          mmio_last_xcmd_reject_q, mmio_last_xcmd_ok_q,
                                          mmio_xcmd_pending_q};
                        9'h00B: rval_v = mmio_inv_addr_q;
                        9'h00C: rval_v = {ch_active_pack_hash_w, 2'd0, ch_fault_code_w,
                                          ch_ibuf_bvalid_w, ch_halted_fault_w, ch_macro_inflight_w,
                                          ch_freeze_admission_w, ch_entered_w,
                                          ch_decode_epoch_w, ch_staged_state_w, ch_pack_state_w};
                        9'h00D: rval_v = {ch_cbc_miss_ctr_w, ch_cbc_hit_ctr_w};
                        9'h00E: rval_v = {ch_commit_ctr_w, ch_cbc_scrub_ctr_w};
                        9'h00F: rval_v = {snoop_ch_to_core_ctr_q, snoop_core_to_ch_ctr_q};
                        9'h010: rval_v = {63'd0, ch_cbc_dbg_valid_w};
                        9'h011: rval_v = ch_cbc_dbg_field0_w;
                        9'h012: rval_v = {59'd0, mmio_guest_dbg_idx_q};
                        9'h013: rval_v = ch_dbg_guest_val_o;
                        9'h014: rval_v = {31'd0, mmio_fe_policy_ovr_q, core_fe_policy_eff_w};
                        9'h015: rval_v = {core_fe_lb_multibr_hit_ctr_w, core_fe_fus_ext_ctr_w};
                        default: rval_v = 64'd0;
                    endcase
                    mmio_rsp_data_q <= rval_v;
                end
            end

            // Registered Core / ExtWrite -> Chimera Coherence Snoop (width-generalized W2/W4/W8 + WB-L1D)
            ret_store_v      = 1'b0;
            ret_store_addr_v = 64'd0;
            ret_fence_i_v    = 1'b0;
            for (int unsigned k = 0; k < CC_RET_N; k = k + 1) begin
                if (core_ev_valid_w[k] && core_ev_store_w[k] &&
                    (core_ev_store_addr_w[k][63:12] != CHIMERA_MMIO_BASE[63:12])) begin
                    if (!ret_store_v) begin
                        ret_store_v      = 1'b1;
                        ret_store_addr_v = core_ev_store_addr_w[k];
                    end else if (core_ev_store_addr_w[k][63:12] != ret_store_addr_v[63:12]) begin
                        // Multi-store retire on distinct 4KB pages -> promote to full CBC+IBUF inv
                        ret_fence_i_v = 1'b1;
                    end
                end
                if (core_ev_valid_w[k] &&
                    (core_ev_insn_w[k][6:0] == mosaic_pkg::OP_MISC_MEM) &&
                    (core_ev_insn_w[k][14:12] == 3'b001)) begin
                    ret_fence_i_v = 1'b1;
                end
            end
            core_dmem_wr_v = grant_core_ext_c && (core_dmem_req_w.we || core_dmem_req_w.amo);

`ifdef MOSAIC_CHIMERA_MUTANT_NO_COH_WB_SNOOP
            // NEGATIVE CONTROL: drop CPU-side WB-L1D store-hit snoop (o_coh_wr_*) and rely only on bus/retire
            to_ch_fire_v = ext_write_valid_i || core_dmem_wr_v;
            to_ch_addr_v = ext_write_valid_i ? ext_write_addr_i : core_dmem_req_w.addr;
            if (1'b0 && (core_coh_wr_valid_w || core_coh_wr_all_w || (|core_coh_wr_addr_w) || (|ret_store_addr_v))) begin
                ret_fence_i_v = 1'b0;
            end
`else
            begin
                logic coh_wr_ram_v;
                coh_wr_ram_v = core_coh_wr_valid_w &&
                               (core_coh_wr_addr_w[63:12] != CHIMERA_MMIO_BASE[63:12]);
                if (core_coh_wr_all_w && coh_wr_ram_v) begin
                    ret_fence_i_v = 1'b1;
                end
                if (coh_wr_ram_v && ret_store_v &&
                    (core_coh_wr_addr_w[63:12] != ret_store_addr_v[63:12])) begin
                    ret_fence_i_v = 1'b1;
                end
                to_ch_fire_v = ext_write_valid_i || core_dmem_wr_v || coh_wr_ram_v || ret_store_v;
                to_ch_addr_v = ext_write_valid_i ? ext_write_addr_i :
                               (core_dmem_wr_v   ? core_dmem_req_w.addr :
                               (coh_wr_ram_v     ? core_coh_wr_addr_w : ret_store_addr_v));
            end
`endif

            snoop_to_ch_valid_q   <= to_ch_fire_v;
            snoop_to_ch_addr_q    <= to_ch_addr_v;
            snoop_to_ch_fence_i_q <= ret_fence_i_v;
            if (to_ch_fire_v || ret_fence_i_v) begin
                snoop_core_to_ch_ctr_q <= snoop_core_to_ch_ctr_q + 32'd1;
            end

            // Registered Chimera -> Core Coherence Snoop
            to_core_fire_v = ch_dmem_req_valid_w && ch_dmem_req_ready_c && ch_dmem_req_we_w;
            snoop_to_core_valid_q <= to_core_fire_v;
            snoop_to_core_addr_q  <= ch_dmem_req_addr_w;
            case (ch_dmem_req_size_w)
                2'd0:    snoop_to_core_bytes_q <= 4'd1;
                2'd1:    snoop_to_core_bytes_q <= 4'd2;
                2'd2:    snoop_to_core_bytes_q <= 4'd4;
                default: snoop_to_core_bytes_q <= 4'd8;
            endcase
            if (to_core_fire_v) begin
                snoop_ch_to_core_ctr_q <= snoop_ch_to_core_ctr_q + 32'd1;
            end
        end
    end

    always_comb begin : comb_snoop_mux
        core_ext_wr_valid_c = snoop_to_core_valid_q || ext_write_valid_i;
        core_ext_wr_addr_c  = snoop_to_core_valid_q ? snoop_to_core_addr_q  : ext_write_addr_i;
        core_ext_wr_bytes_c = snoop_to_core_valid_q ? snoop_to_core_bytes_q : ext_write_bytes_i;

        ch_coh_inv_valid_c = snoop_to_ch_valid_q || mmio_inv_pulse_q;
        ch_coh_inv_addr_c  = snoop_to_ch_valid_q ? snoop_to_ch_addr_q : mmio_inv_addr_q;
        ch_fence_i_c       = snoop_to_ch_fence_i_q || mmio_fence_i_pulse_q;

        ch_guest_idx_mux_c    = (mmio_txn_ctr_q != 32'd0) && (ch_dbg_guest_idx_i == 5'd0)
                                ? mmio_guest_dbg_idx_q : ch_dbg_guest_idx_i;
        ch_guest_wr_en_mux_c  = ch_dbg_guest_wr_en_i || mmio_guest_wr_en_q;
        ch_guest_wr_idx_mux_c = ch_dbg_guest_wr_en_i ? ch_dbg_guest_wr_idx_i : mmio_guest_wr_idx_q;
        ch_guest_wr_val_mux_c = ch_dbg_guest_wr_en_i ? ch_dbg_guest_wr_val_i : mmio_guest_wr_val_q;
    end

    // -------------------------------------------------------------------------
    // Core Instance (`mosaic_core`)
    // -------------------------------------------------------------------------
    mosaic_core #(
        .HART_ID        (0),
        .RESET_PC       (RESET_PC),
        .FORCE_WAVE10D4 (FORCE_WAVE10D4)
    ) u_core (
        .clk                        (clk),
        .rst                        (rst),
        .fab_dyn_i                  (1'b0),
        .fab_sched_mode_i           (2'd0),
        .cache_en_i                 (cache_en_i),
        .loc_llb_en_i               (1'b0),
        .loc_pf_en_i                (1'b0),
        .loc_pf_conf_thresh_i       (2'd0),
        .loc_snoop_all_i            (1'b0),
        .lane_quota_req_i           (1'b0),
        .lane_quota_val_i           (5'd0),
        .vec_coalesce_dis_i         (1'b0),
        .imem_req_valid             (core_imem_req_valid_w),
        .imem_req                   (core_imem_req_w),
        .imem_req_ready             (imem_req_ready_i),
        .imem_req_id                (imem_req_id_o),
        .imem_req_epoch             (imem_req_epoch_o),
        .imem_rsp_valid             (imem_rsp_valid_i),
        .imem_rsp_ready             (imem_rsp_ready_o),
        .imem_rsp                   (core_imem_rsp_w),
        .imem_rsp_id                (imem_rsp_id_i),
        .imem_rsp_epoch             (imem_rsp_epoch_i),
        .imem_rsp_len               (imem_rsp_len_i),
        .dmem_req_valid             (core_dmem_req_valid_w),
        .dmem_req_dirty_wb          (),
        .dmem_req                   (core_dmem_req_w),
        .dmem_req_ready             (core_dmem_req_ready_c),
        .dmem_rsp_valid             (core_dmem_rsp_valid_c),
        .dmem_rsp_ready             (core_dmem_rsp_ready_w),
        .dmem_rsp                   (core_dmem_rsp_c),
        .ext_write_valid            (core_ext_wr_valid_c),
        .ext_write_addr             (core_ext_wr_addr_c),
        .ext_write_bytes            (core_ext_wr_bytes_c),
        .o_mem_res_valid            (),
        .o_mem_res_granule          (),
        .o_mem_lr_ctr               (),
        .o_mem_sc_ok_ctr            (),
        .o_mem_sc_fail_ctr          (),
        .o_mem_res_ext_inval_ctr    (),
        .o_mem_dmem_kind            (),
        .o_mem_req_owner            (),
        .o_loc_llb_hit              (),
        .o_loc_llb_miss             (),
        .o_loc_llb_bypass           (),
        .o_loc_llb_fill             (),
        .o_loc_llb_fill_refused     (),
        .o_loc_llb_inv              (),
        .o_loc_mem_line             (),
        .o_loc_pf_issued            (),
        .o_loc_pf_useful            (),
        .o_loc_pf_useless           (),
        .o_loc_pf_late              (),
        .o_loc_pf_cancelled         (),
        .o_loc_pf_admitted          (),
        .o_loc_pf_fill              (),
        .o_loc_pf_fill_refused      (),
        .o_loc_pf_mem               (),
        .ev_valid                   (core_ev_valid_w),
        .ev_trap                    (),
        .ev_seq                     (),
        .ev_pc                      (),
        .ev_len                     (),
        .ev_insn                    (core_ev_insn_w),
        .ev_id                      (),
        .ev_reg_we                  (),
        .ev_rd                      (),
        .ev_value                   (),
        .ev_store                   (core_ev_store_w),
        .ev_store_addr              (core_ev_store_addr_w),
        .ev_store_data              (),
        .ev_store_size              (),
        .ev_csr_we                  (),
        .ev_csr_addr                (),
        .ev_csr_value               (),
        .ev_trap_cause              (),
        .ev_trap_tval               (),
        .o_mem_lq_alloc             (),
        .o_mem_lq_issue             (),
        .o_mem_lq_done              (),
        .o_mem_lq_blocked           (),
        .o_mem_lq_fwd_bytes         (),
        .o_mem_lq_mem_bytes         (),
        .o_mem_lq_fault             (),
        .o_mem_lq_query_mismatch    (),
        .o_mem_lq_occupied          (),
        .o_mem_sq_alloc             (),
        .o_mem_sq_commit            (),
        .o_mem_sq_commit_stale      (),
        .o_mem_sq_drain             (),
        .o_mem_sq_squash            (),
        .o_mem_sq_spared            (),
        .o_mem_sq_occupied          (),
        .o_mem_sq_auth              (),
        .o_mem_sq_fault             (),
        .o_mem_lsu_txn              (),
        .o_mem_lsu_misaligned       (),
        .o_mem_lsu_access_fault     (),
        .o_mem_lsu_busy             (),
        .o_mem_ins_stall            (),
        .o_mem_squash_valid         (),
        .o_mem_dev_txn              (),
        .o_mem_ram_txn              (),
        .o_mem_dev_wait             (),
        .o_mem_dev_hold             (),
        .o_mem_dmem_dev             (),
        .o_mem_dmem_id              (),
        .o_dbg_mmio                 (),
        .o_commit_ctr               (o_core_commit_ctr_o),
        .o_illegal_ctr              (),
        .o_redirect_ctr             (),
        .o_recovering_ctr           (),
        .o_cycle_ctr                (),
        .o_c_count                  (),
        .o_c_grant_valid            (),
        .o_c_grant_uop              (),
        .o_c_alu_ctr                (),
        .o_c_branch_ctr             (),
        .o_muldiv_ctr               (),
        .o_wb_pub_valid             (),
        .o_wb_pub_index             (),
        .o_wb_pub_gen               (),
        .o_wb_pub_value             (),
        .o_wb_wr_ctr                (),
        .o_wb_wake_ctr              (),
        .o_wb_stale_ctr             (),
        .o_wb_dup_ctr               (),
        .o_wb_collision_ctr         (),
        .o_wb_drop_ctr              (),
        .o_free_count               (),
        .o_squash_not_committed_ctr (),
        .o_squash_underflow_ctr     (),
        .o_journal_overflow_ctr     (),
        .o_rob_occupied             (),
        .o_rob_free                 (),
        .o_desc_live                (),
        .o_rename_boundary          (),
        .o_redir_act_ctr            (),
        .o_redir_wait_ctr           (),
        .o_redir_dead_ctr           (),
        .o_redirect_valid           (),
        .o_redirect_pc              (),
        .o_fetch_pc                 (),
        .o_squash_acc_ctr           (),
        .o_ckpt_ctr                 (),
        .o_dbg_redir_bundle         (),
        .o_dbg_fetch_state          (),
        .irq_soft_i                 (1'b0),
        .irq_timer_i                (1'b0),
        .irq_ext_i                  (1'b0),
        .mtime_i                    (64'd0),
        .o_csr_mstatus              (),
        .o_csr_mtvec                (),
        .o_csr_mepc                 (),
        .o_csr_mcause               (),
        .o_csr_mtval                (),
        .o_csr_mscratch             (),
        .o_csr_mie                  (),
        .o_csr_mip                  (),
        .o_csr_fcsr                 (),
        .o_csr_fflags               (),
        .o_csr_frm                  (),
        .o_fp_issue_ctr             (),
        .o_fp_commit_ctr            (),
        .o_fp_flags_ctr             (),
        .o_fp_merge_ctr             (),
        .o_vec_vtype                (),
        .o_vec_vl                   (),
        .o_vec_vstart               (),
        .o_vec_vcsr                 (),
        .o_vec_vlenb                (),
        .o_vec_vlmax                (),
        .o_vec_vill                 (),
        .o_vec_macro_ctr            (),
        .o_vec_elem_ctr             (),
        .o_vec_trap_ctr             (),
        .o_vec_retire_ctr           (),
        .o_vec_fault_ctr            (),
        .o_vec_lsu_req_ctr          (),
        .o_vec_chain_accept_ctr     (),
        .o_vec_chain_refuse_ctr     (),
        .o_vec_desc_alloc_ctr       (),
        .o_vec_desc_release_ctr     (),
        .o_vec_alu_elems            (),
        .o_vec_alu_src_rd_ctr       (),
        .o_vec_alu_acc              (),
        .o_vec_vrf_rd_ctr           (),
        .o_vec_vrf_wr_ctr           (),
        .o_vec_vrf_bad_ctr          (),
        .o_vec_vrf_rows             (),
        .o_vec_vrf_banks            (),
        .o_vec_dbg0                 (),
        .o_vec_dbg1                 (),
        .o_vec_dbg2                 (),
        .o_lane_quota               (),
        .o_lane_req_quota           (),
        .o_lane_gen                 (),
        .o_lane_busy                (),
        .o_lane_stop_admit          (),
        .o_lane_macro_live          (),
        .o_lane_publish_ctr         (),
        .o_lane_ack_req_ctr         (),
        .o_lane_ack_ctr             (),
        .o_lane_req_mid_macro_ctr   (),
        .o_lane_pub_mid_macro_ctr   (),
        .o_lane_abort_ctr           (),
        .o_lane_elem_ctr            (),
        .o_vec_lsu_merge_ctr        (),
        .o_lane_quota_max           (),
        .o_lane_quota_reset         (),
        .o_geom_prf_banks           (),
        .o_geom_cache_line_bytes    (),
        .o_geom_cache_sets          (),
        .o_geom_cache_ways          (),
        .o_csr_wr_ctr               (),
        .o_csr_illegal_wr_ctr       (),
        .o_csr_trap_ctr             (),
        .o_csr_mret_ctr             (),
        .o_trap_valid               (),
        .o_trap_is_irq              (),
        .o_trap_cause               (),
        .o_trap_tval                (),
        .o_trap_epc                 (),
        .o_trap_target              (),
        .o_mret_valid               (),
        .o_mret_target              (),
        .o_priv                     (),
        .o_medeleg                  (),
        .o_mideleg                  (),
        .o_sret_valid               (),
        .o_sret_target              (),
        .o_sstatus                  (),
        .o_stvec                    (),
        .o_sepc                     (),
        .o_scause                   (),
        .o_stval                    (),
        .o_sscratch                 (),
        .o_satp                     (),
        .o_csr_sret_ctr             (),
        .o_csr_trap_s_ctr           (),
        .o_csr_priv_illegal_ctr     (),
        .o_csr_priv_change_ctr      (),
        .o_v                        (),
        .o_vsatp                    (),
        .o_hgatp                    (),
        .o_hstatus                  (),
        .o_vsstatus                 (),
        .o_vstvec                   (),
        .o_vsepc                    (),
        .o_hedeleg                  (),
        .o_hideleg                  (),
        .o_htval                    (),
        .o_pmp_query_ctr            (),
        .o_pmp_deny_ctr             (),
        .o_pmp_fetch_deny_ctr       (),
        .o_pmp_locked_ctr           (),
        .o_pmp_store_deny_ctr       (),
        .o_pmp_data_matched         (),
        .o_pmp_data_locked          (),
        .o_pmp_fetch_matched        (),
        .o_pmp_fetch_locked         (),
        .o_csr_pmp_sel              (),
        .o_pmp_cfg                  (),
        .o_pmp_addr                 (),
        .o_irq_valid                (),
        .o_irq_cause                (),
        .o_irq_ctr                  (),
        .o_wfi_halt                 (),
        .o_spurious_wake_ctr        (),
        .o_halt_cycles              (),
        .o_sys_exec_ctr             (),
        .o_exc_capture_ctr          (),
        .o_exc_gen_mismatch_ctr     (),
        .o_trap_irq_ctr             (),
        .o_sys_redirect_ctr         (),
        .o_tlb_hit_ctr              (),
        .o_tlb_miss_ctr             (),
        .o_tlb_install_ctr          (),
        .o_tlb_walk_ctr             (),
        .o_tlb_stale_ctr            (),
        .o_tlb_sfence_ctr           (),
        .o_tlb_satp_flush_ctr       (),
        .o_tlb_gen                  (),
        .o_itlb_sfence_ctr          (),
        .o_itlb_hit_ctr             (),
        .o_itlb_install_ctr         (),
        .o_dbg_deliver_valid        (),
        .o_dbg_deliver_pc           (),
        .o_dbg_deliver_bits         (),
        .o_dbg_head_valid           (),
        .o_dbg_head_complete        (),
        .o_dbg_head_index           (),
        .o_dbg_head_pc              (),
        .o_dbg_desc_rd              (),
        .o_dbg_alloc_ctr            (),
        .o_dbg_alloc_lane_ctr       (),
        .o_dbg_group_ctr            (),
        .o_dbg_insert_group_ctr     (),
        .o_dbg_disp_occ_sum         (),
        .o_dbg_iq_occ_sum           (),
        .o_dbg_iqueue_occ_sum       (),
        .o_dbg_barrier_ctr          (),
        .o_dbg_group_offer_ctr      (),
        .o_dbg_prefix_eligible_ctr  (),
        .o_dbg_fetch_rsp_ctr        (),
        .o_dbg_fetch_req_ctr        (),
        .o_dbg_recover_ctr          (),
        .o_dbg_ins_ctr              (),
        .o_dbg_spec_map             (),
        .o_dbg_gen_valid            (),
        .o_dbg_wb_done              (),
        .o_fab_unit_issues          (),
        .o_fab_reason_ctr           (),
        .o_fab_grant_ctr            (),
        .o_fab_stall_ctr            (),
        .o_fab_reject_ctr           (),
        .o_fab_units                (),
        .o_fab_classes              (),
        .o_fab_age_w                (),
        .o_fab_occ_w                (),
        .o_fab_unit_w               (),
        .o_fab_alloc_bank           (),
        .o_fab_bp_captured_ctr      (),
        .o_fab_bp_hit_ctr           (),
        .o_fab_bp_unauth_ctr        (),
        .o_fab_bp_flush_ctr         (),
        .o_fab_reconfig_ctr         (),
        .o_pmu_uop_insert_ctr       (),
        .o_pmu_uop_issue_ctr        (),
        .o_pmu_uop_kill_ctr         (),
        .o_pmu_dcache_txn_ctr       (),
        .o_pmu_dcache_hit_ctr       (),
        .o_pmu_dcache_miss_ctr      (),
        .o_pmu_dcache_refill_ctr    (),
        .o_pmu_dcache_wb_ctr        (),
        .o_pmu_icache_miss_ctr      (),
        .unconv_lt_en_i             (1'b0),
        .unconv_mpp_en_i            (unconv_b2_en_i),
        .unconv_shadow_en_i         (1'b0),
        .unconv_vrep_en_i           (1'b0),
        .unconv_bctrl_en_i          (1'b0),
        .unconv_spec_off_i          (1'b0),
        .fe_bpu_en_i                (fe_opt_en_i),
        .fe_fast_fetch_en_i         (fe_opt_en_i),
        .o_fe_br_total_ctr          (),
        .o_fe_br_mispred_ctr        (),
        .o_fe_fbuf_hit_ctr          (),
        .o_fe_fbuf_miss_ctr         (),
        .o_fe_dual_push_ctr         (),
        .o_fe_empty_cyc_ctr         (),
        .o_unconv_lt_l_cnt          (),
        .o_unconv_lt_t_cnt          (),
        .o_unconv_rc_hit_cnt        (),
        .o_unconv_rc_miss_cnt       (),
        .o_unconv_fusion_pkt_cnt    (),
        .o_unconv_mpp_issued_cnt    (),
        .o_unconv_mpp_drop_cnt      (),
        .o_unconv_tok_val_hit_cnt   (),
        .o_unconv_tok_fallback_cnt  (),
        .o_unconv_l0_hit_cnt        (o_core_l0_hit_ctr_o),
        .o_unconv_l0_inv_cnt        (o_core_l0_inv_ctr_o),
        .o_unconv_shadow_pf_cnt     (),
        .o_unconv_vrep_comp_cnt     (),
        .o_unconv_bctrl_mode        (),
        .ext_admit_hold_i           (1'b0),
        .ext_borrow_wb_valid_i      (1'b0),
        .ext_borrow_wb_ev_i         ('0),
        .ext_borrow_wb_ready_o      (),
        .o_inflight_busy            (),
        .o_arch_pc                  (),
        .o_arch_asid                (),
        .o_coh_wr_valid             (core_coh_wr_valid_w),
        .o_coh_wr_addr              (core_coh_wr_addr_w),
        .o_coh_wr_bytes             (core_coh_wr_bytes_w),
        .o_coh_wr_all               (core_coh_wr_all_w),
        .o_coh_snoop_busy           (),
        .fe_policy_ovr_en_i         (mmio_fe_policy_ovr_q),
        .fe_policy_i                (mmio_fe_policy_q),
        .o_fe_policy_eff_o          (core_fe_policy_eff_w),
        .o_fe_fus_ext_ctr           (core_fe_fus_ext_ctr_w),
        .o_fe_lb_multibr_hit_ctr    (core_fe_lb_multibr_hit_ctr_w),
        .chimera_inj_ready_o        ()
    );

    // -------------------------------------------------------------------------
    // Project Chimera Programmable Frontend Instance (`mosaic_chimera_top`)
    // -------------------------------------------------------------------------
    mosaic_chimera_top u_chimera (
        .clk_i                  (clk),
        .rst_n_i                (!rst && !mmio_soft_rst_q),
        .run_en_i               (mmio_run_en_q),
        .pc_set_valid_i         (mmio_pc_set_valid_q),
        .pc_set_val_i           (mmio_pc_set_val_q),
        .mode_key_i             (mmio_mode_key_q),
        .asid_i                 (mmio_asid_q),
        .phys_page_i            (mmio_phys_page_q),
        .exec_perm_ok_i         (mmio_exec_perm_ok_q),
        .code_gen_i             (mmio_code_gen_q),
        .hw_caps_i              (mmio_hw_caps_q),
        .redirect_i             (mmio_redirect_valid_q),
        .redirect_pc_i          (mmio_redirect_pc_q),
        .fence_i_i              (ch_fence_i_c),
        .coh_inv_valid_i        (ch_coh_inv_valid_c),
        .coh_inv_addr_i         (ch_coh_inv_addr_c),
        .phys_page_hi_valid_i   (mmio_phys_hi_val_q),
        .phys_page_hi_i         (mmio_phys_page_hi_q),
        .cbc_dbg_set_i          (mmio_cbc_dbg_set_q),
        .cbc_dbg_way_i          (mmio_cbc_dbg_way_q),
        .cfg_valid_i            (mmio_cfg_pending_q),
        .cfg_ready_o            (ch_cfg_ready_w),
        .cfg_op_i               (mmio_cfg_op_q),
        .cfg_idx_i              (mmio_cfg_idx_q),
        .cfg_subword_i          (mmio_cfg_subword_q),
        .cfg_data_i             (mmio_cfg_data_q),
        .cfg_reject_o           (),
        .xcmd_valid_i           (mmio_xcmd_pending_q),
        .xcmd_ready_o           (ch_xcmd_ready_w),
        .xcmd_op_i              (mmio_xcmd_op_q),
        .xcmd_arg_i             (mmio_xcmd_arg_q),
        .xcmd_ok_o              (ch_xcmd_ok_w),
        .xcmd_reject_o          (ch_xcmd_reject_w),
        .xcmd_fault_code_o      (ch_xcmd_fault_code_w),
        .imem_req_valid_o       (ch_imem_req_valid_o),
        .imem_req_ready_i       (ch_imem_req_ready_i),
        .imem_req_addr_o        (ch_imem_req_addr_o),
        .imem_rsp_valid_i       (ch_imem_rsp_valid_i),
        .imem_rsp_ready_o       (ch_imem_rsp_ready_o),
        .imem_rsp_rdata_i       (ch_imem_rsp_rdata_i),
        .imem_rsp_fault_i       (ch_imem_rsp_fault_i),
        .dmem_req_valid_o       (ch_dmem_req_valid_w),
        .dmem_req_ready_i       (ch_dmem_req_ready_c),
        .dmem_req_we_o          (ch_dmem_req_we_w),
        .dmem_req_addr_o        (ch_dmem_req_addr_w),
        .dmem_req_wdata_o       (ch_dmem_req_wdata_w),
        .dmem_req_size_o        (ch_dmem_req_size_w),
        .dmem_req_commit_auth_o (ch_dmem_req_commit_auth_w),
        .dmem_rsp_valid_i       (ch_dmem_rsp_valid_c),
        .dmem_rsp_ready_o       (ch_dmem_rsp_ready_w),
        .dmem_rsp_rdata_i       (ch_dmem_rsp_rdata_c),
        .dmem_rsp_fault_i       (ch_dmem_rsp_fault_c),
        .mpp_hint_valid_o       (),
        .mpp_hint_is_store_o    (),
        .mpp_hint_size_o        (),
        .mpp_hint_base_slot_o   (),
        .mpp_hint_disp_o        (),
        .pc_o                   (ch_pc_w),
        .pack_state_o           (ch_pack_state_w),
        .staged_state_o         (ch_staged_state_w),
        .active_pack_hash_o     (ch_active_pack_hash_w),
        .decode_epoch_o         (ch_decode_epoch_w),
        .chimera_entered_o      (ch_entered_w),
        .freeze_admission_o     (ch_freeze_admission_w),
        .cbc_hit_o              (),
        .cbc_inv_ack_o          (),
        .parse_used_cam_o       (),
        .parse_accept_o         (),
        .parse_reject_o         (),
        .macro_inflight_o       (ch_macro_inflight_w),
        .halted_on_fault_o      (ch_halted_fault_w),
        .aux6_o                 (),
        .fp_aux5_o              (),
        .fp_rm_o                (),
        .vl_o                   (),
        .vsew_o                 (),
        .vmask_o                (),
        .o_ibuf_bvalid_o        (ch_ibuf_bvalid_w),
        .commit_valid_o         (),
        .commit_pc_o            (),
        .commit_next_pc_o       (),
        .commit_len_o           (),
        .commit_slots_mask_o    (),
        .fault_valid_o          (),
        .fault_code_o           (ch_fault_code_w),
        .assist_valid_o         (),
        .assist_code_o          (),
        .dbg_guest_idx_i        (ch_guest_idx_mux_c),
        .dbg_guest_val_o        (ch_dbg_guest_val_o),
        .dbg_guest_wr_en_i      (ch_guest_wr_en_mux_c),
        .dbg_guest_wr_idx_i     (ch_guest_wr_idx_mux_c),
        .dbg_guest_wr_val_i     (ch_guest_wr_val_mux_c),
        .dbg_fp_idx_i           (5'd0),
        .dbg_fp_val_o           (),
        .dbg_fp_wr_en_i         (1'b0),
        .dbg_fp_wr_idx_i        (5'd0),
        .dbg_fp_wr_val_i        (64'd0),
        .dbg_vec_idx_i          (5'd0),
        .dbg_vec_val_o          (),
        .dbg_vec_wr_en_i        (1'b0),
        .dbg_vec_wr_idx_i       (5'd0),
        .dbg_vec_wr_val_i       (128'd0),
        .o_cbc_hit_ctr_o        (ch_cbc_hit_ctr_w),
        .o_cbc_miss_ctr_o       (ch_cbc_miss_ctr_w),
        .o_cam_hit_ctr_o        (),
        .o_parsevm_ctr_o        (),
        .o_commit_ctr_o         (ch_commit_ctr_w),
        .o_rollback_ctr_o       (),
        .o_uop_ctr_o            (),
        .o_ibuf_hit_ctr_o       (ch_ibuf_hit_ctr_w),
        .o_fast_fold_ctr_o      (),
        .o_fp_uop_ctr_o         (),
        .o_vec_uop_ctr_o        (),
        .o_cbc_scrub_ctr_o      (ch_cbc_scrub_ctr_w),
        .o_cbc_dbg_valid_o      (ch_cbc_dbg_valid_w),
        .o_cbc_dbg_field0_o     (ch_cbc_dbg_field0_w)
    );

    // -------------------------------------------------------------------------
    // Top-Level Telemetry Assignments
    // -------------------------------------------------------------------------
    assign o_core_ev_valid_o        = core_ev_valid_w;
    assign o_core_ev_store_o        = core_ev_store_w;
    assign o_core_ev_store_addr_o   = core_ev_store_addr_w;
    assign o_ch_pc_o                = ch_pc_w;
    assign o_ch_pack_state_o        = ch_pack_state_w;
    assign o_ch_decode_epoch_o      = ch_decode_epoch_w;
    assign o_ch_commit_ctr_o        = ch_commit_ctr_w;
    assign o_ch_cbc_hit_ctr_o       = ch_cbc_hit_ctr_w;
    assign o_ch_cbc_scrub_ctr_o     = ch_cbc_scrub_ctr_w;
    assign o_ch_cbc_dbg_valid_o     = ch_cbc_dbg_valid_w;
    assign o_ch_cbc_dbg_field0_o    = ch_cbc_dbg_field0_w;
    assign o_ch_ibuf_bvalid_o       = ch_ibuf_bvalid_w;
    assign o_ch_ibuf_hit_ctr_o      = ch_ibuf_hit_ctr_w;
    assign o_snoop_core_to_ch_ctr_o  = snoop_core_to_ch_ctr_q;
    assign o_snoop_ch_to_core_ctr_o  = snoop_ch_to_core_ctr_q;
    assign o_mmio_txn_ctr_o          = mmio_txn_ctr_q;
    assign o_fe_policy_eff_o         = core_fe_policy_eff_w;
    assign o_fe_fus_ext_ctr_o        = core_fe_fus_ext_ctr_w;
    assign o_fe_lb_multibr_hit_ctr_o = core_fe_lb_multibr_hit_ctr_w;

endmodule : mosaic_chimera_complex
/* verilator lint_on PINCONNECTEMPTY */

`default_nettype wire
