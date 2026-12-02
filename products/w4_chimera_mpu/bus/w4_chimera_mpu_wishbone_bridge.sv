// ============================================================================
// w4_chimera_mpu_wishbone_bridge.sv -- Production 64-bit Wishbone B4 Pipelined
// Master Bridge for MosaicRV W4-Chimera-MPU (ideal for Sky130 / IHP SG13G2 /
// Caravel / OpenLane open-silicon SoC integration).
//
// Features:
//   - Full Wishbone B4 Pipelined Master: CYC/STB/WE/ADR/DAT_O/SEL/LOCK/STALL/
//     ACK/ERR/DAT_I.
//   - Strict Wishbone B4 compliance: STB implies CYC; STB & payload remain
//     100% stable while STALL is asserted; supports both 0-cycle combinational
//     ACK/ERR on acceptance and multi-cycle deferred ACK/ERR.
//   - Fair round-robin I/D arbitration with zero starvation and zero deadlock.
//   - Atomic LOCK propagation for RV64A/Zacas/Zabha operations.
//   - Zero $mod/$div operators; synthesizable; Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef W4_CHIMERA_MPU_WISHBONE_BRIDGE_SV_
`define W4_CHIMERA_MPU_WISHBONE_BRIDGE_SV_

`default_nettype none

module w4_chimera_mpu_wishbone_bridge #(
    parameter int unsigned ADDR_W   = 64,
    parameter int unsigned DATA_W   = 64,
    parameter int unsigned REQ_ID_W = 2,
    parameter int unsigned EPOCH_W  = 7,
    localparam int unsigned SEL_W   = DATA_W / 8
) (
    input  logic                 clk_i,
    input  logic                 rst_i,

    // ----------------------------------------- Native Instruction Port (Core)
    input  logic                 imem_req_valid_i,
    output logic                 imem_req_ready_o,
    input  logic [ADDR_W-1:0]    imem_req_addr_i,
    input  logic [2:0]           imem_req_size_i,
    input  logic [REQ_ID_W-1:0]  imem_req_id_i,
    input  logic [EPOCH_W-1:0]   imem_req_epoch_i,
    output logic                 imem_rsp_valid_o,
    input  logic                 imem_rsp_ready_i,
    output logic [DATA_W-1:0]    imem_rsp_rdata_o,
    output logic                 imem_rsp_fault_o,
    output logic [REQ_ID_W-1:0]  imem_rsp_id_o,
    output logic [EPOCH_W-1:0]   imem_rsp_epoch_o,
    output logic [2:0]           imem_rsp_len_o,

    // ------------------------------------------------ Native Data Port (Core)
    input  logic                 dmem_req_valid_i,
    output logic                 dmem_req_ready_o,
    input  logic                 dmem_req_we_i,
    input  logic [ADDR_W-1:0]    dmem_req_addr_i,
    input  logic [2:0]           dmem_req_size_i,
    input  logic [SEL_W-1:0]     dmem_req_wstrb_i,
    input  logic [DATA_W-1:0]    dmem_req_wdata_i,
    input  logic                 dmem_req_amo_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [3:0]           dmem_req_amo_op_i,
    input  logic                 dmem_req_aq_i,
    input  logic                 dmem_req_rl_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                 dmem_rsp_valid_o,
    input  logic                 dmem_rsp_ready_i,
    output logic [DATA_W-1:0]    dmem_rsp_rdata_o,
    output logic                 dmem_rsp_fault_o,

    // ----------------------------------------- Wishbone B4 Pipelined Master
    output logic                 wb_cyc_o,
    output logic                 wb_stb_o,
    output logic                 wb_we_o,
    output logic [ADDR_W-1:0]    wb_adr_o,
    output logic [DATA_W-1:0]    wb_dat_o,
    output logic [SEL_W-1:0]     wb_sel_o,
    output logic                 wb_lock_o,
    input  logic                 wb_stall_i,
    input  logic                 wb_ack_i,
    input  logic                 wb_err_i,
    input  logic [DATA_W-1:0]    wb_dat_i
`ifdef FORMAL
    ,
    output logic [1:0]           f_state_o,
    output logic                 f_req_is_imem_o,
    output logic                 f_req_split_o,
    output logic                 f_req_beat2_o,
    output logic [2:0]           f_req_addr_low_o,
    output logic [2:0]           f_req_size_o,
    output logic [15:0]          f_rsp_lo16_o,
    output logic [ADDR_W-1:0]    f_req_adr_o,
    output logic [REQ_ID_W-1:0]  f_req_id_o,
    output logic [EPOCH_W-1:0]   f_req_epoch_o,
    output logic                 f_rsp_fault_o
`endif
);

  localparam logic [1:0] WB_IDLE = 2'd0;
  localparam logic [1:0] WB_STB  = 2'd1;
  localparam logic [1:0] WB_WAIT = 2'd2;
  localparam logic [1:0] WB_RSP  = 2'd3;

  function automatic logic [SEL_W-1:0] wb_read_sel(
      input logic [2:0] sz,
      input logic [2:0] addr_low
  );
    logic [7:0] base_m;
    begin
      case (sz)
        3'd0:    base_m = 8'h01;
        3'd1:    base_m = 8'h03;
        3'd2:    base_m = 8'h0F;
        default: base_m = 8'hFF;
      endcase
      wb_read_sel = (sz >= 3'd3) ? 8'hFF : (base_m << addr_low);
    end
  endfunction

  // ----------------------------------------------------------------- State
  logic [1:0]           state_q;
  logic                 rr_dmem_q;
  logic                 req_is_imem_q;
  logic                 req_we_q;
  logic [ADDR_W-1:0]    req_adr_q;
  logic [2:0]           req_addr_low_q;
  logic [2:0]           req_size_q;
  logic                 req_split_q;
  logic                 req_beat2_q;
  logic [SEL_W-1:0]     req_sel_q;
  logic [DATA_W-1:0]    req_dat_q;
  logic                 req_amo_q;
  logic [REQ_ID_W-1:0]  req_id_q;
  logic [EPOCH_W-1:0]   req_epoch_q;

  logic [DATA_W-1:0]    rsp_rdata_q;
  logic                 rsp_fault_q;

  // ------------------------------------------------ Native Port Arbitration
  logic pick_dmem_c;
  logic pick_imem_c;

  always_comb begin : comb_wb_arb
    pick_dmem_c = 1'b0;
    pick_imem_c = 1'b0;
    if (state_q == WB_IDLE) begin
      if (dmem_req_valid_i && (!imem_req_valid_i || rr_dmem_q)) begin
        pick_dmem_c = 1'b1;
      end else if (imem_req_valid_i) begin
        pick_imem_c = 1'b1;
      end
    end
  end

  assign dmem_req_ready_o = pick_dmem_c;
  assign imem_req_ready_o = pick_imem_c;

  // ------------------------------------------------ Wishbone Master Outputs
  assign wb_cyc_o  = (state_q == WB_STB) || (state_q == WB_WAIT);
  assign wb_stb_o  = (state_q == WB_STB);
  assign wb_we_o   = req_we_q;
  assign wb_adr_o  = req_adr_q;
  assign wb_dat_o  = req_dat_q;
  assign wb_sel_o  = req_sel_q;
  assign wb_lock_o = wb_cyc_o && (!req_is_imem_q) && req_amo_q;

  // ------------------------------------------------ Native Response Outputs
  assign imem_rsp_valid_o = (state_q == WB_RSP) && req_is_imem_q;
  assign imem_rsp_rdata_o = rsp_rdata_q;
  assign imem_rsp_fault_o = rsp_fault_q;
  assign imem_rsp_id_o    = req_id_q;
  assign imem_rsp_epoch_o = req_epoch_q;
  assign imem_rsp_len_o   = (req_size_q >= 3'd3)
                          ? 3'd4
                          : ((rsp_rdata_q[1:0] == 2'b11) ? 3'd4 : 3'd2);

  assign dmem_rsp_valid_o = (state_q == WB_RSP) && !req_is_imem_q;
  assign dmem_rsp_rdata_o = rsp_rdata_q;
  assign dmem_rsp_fault_o = rsp_fault_q;

`ifdef FORMAL
  assign f_state_o        = state_q;
  assign f_req_is_imem_o  = req_is_imem_q;
  assign f_req_split_o    = req_split_q;
  assign f_req_beat2_o    = req_beat2_q;
  assign f_req_addr_low_o = req_addr_low_q;
  assign f_req_size_o     = req_size_q;
  assign f_rsp_lo16_o     = rsp_rdata_q[15:0];
  assign f_req_adr_o      = req_adr_q;
  assign f_req_id_o       = req_id_q;
  assign f_req_epoch_o    = req_epoch_q;
  assign f_rsp_fault_o    = rsp_fault_q;
`endif

  logic              imem_crosses_8b_c;
  logic [DATA_W-1:0] imem_shifted_wb_c;
  logic [DATA_W-1:0] imem_stitched_wb_c;

  assign imem_crosses_8b_c =
      ((imem_req_size_i == 3'd2) && imem_req_addr_i[2] &&
       (imem_req_addr_i[1] || imem_req_addr_i[0])) ||
      ((imem_req_size_i == 3'd1) && (&imem_req_addr_i[2:0]));
  assign imem_shifted_wb_c = wb_dat_i >> {req_addr_low_q, 3'b000};

  always_comb begin : comb_wb_imem_stitch
    case (req_addr_low_q)
      3'd5:    imem_stitched_wb_c = {32'd0, wb_dat_i[7:0],  rsp_rdata_q[23:0]};
      3'd6:    imem_stitched_wb_c = {32'd0, wb_dat_i[15:0], rsp_rdata_q[15:0]};
      default: imem_stitched_wb_c = {32'd0, wb_dat_i[23:0], rsp_rdata_q[7:0]};
    endcase
  end

  // ------------------------------------------------------------ FSM Updates
  always_ff @(posedge clk_i) begin : ff_wb_fsm
    if (rst_i) begin
      state_q        <= WB_IDLE;
      rr_dmem_q      <= 1'b1;
      req_is_imem_q  <= 1'b0;
      req_we_q       <= 1'b0;
      req_adr_q      <= {ADDR_W{1'b0}};
      req_addr_low_q <= 3'd0;
      req_size_q     <= 3'd0;
      req_split_q    <= 1'b0;
      req_beat2_q    <= 1'b0;
      req_sel_q      <= {SEL_W{1'b0}};
      req_dat_q      <= {DATA_W{1'b0}};
      req_amo_q      <= 1'b0;
      req_id_q       <= {REQ_ID_W{1'b0}};
      req_epoch_q    <= {EPOCH_W{1'b0}};
      rsp_rdata_q    <= {DATA_W{1'b0}};
      rsp_fault_q    <= 1'b0;
    end else begin
      case (state_q)
        WB_IDLE: begin
          if (pick_dmem_c) begin
            req_is_imem_q  <= 1'b0;
            req_we_q       <= dmem_req_we_i;
            req_adr_q      <= {dmem_req_addr_i[ADDR_W-1:3], 3'b000};
            req_addr_low_q <= dmem_req_addr_i[2:0];
            req_size_q     <= dmem_req_size_i;
            req_split_q    <= 1'b0;
            req_beat2_q    <= 1'b0;
            req_sel_q      <= dmem_req_we_i
                              ? dmem_req_wstrb_i
                              : wb_read_sel(dmem_req_size_i, dmem_req_addr_i[2:0]);
            req_dat_q      <= dmem_req_we_i ? dmem_req_wdata_i : {DATA_W{1'b0}};
            req_amo_q      <= dmem_req_amo_i;
            rr_dmem_q      <= 1'b0;
            state_q        <= WB_STB;
          end else if (pick_imem_c) begin
            req_is_imem_q  <= 1'b1;
            req_we_q       <= 1'b0;
            req_adr_q      <= {imem_req_addr_i[ADDR_W-1:3], 3'b000};
            req_addr_low_q <= imem_req_addr_i[2:0];
            req_size_q     <= imem_req_size_i;
            req_split_q    <= imem_crosses_8b_c;
            req_beat2_q    <= 1'b0;
            req_sel_q      <= 8'hFF;
            req_dat_q      <= {DATA_W{1'b0}};
            req_amo_q      <= 1'b0;
            req_id_q       <= imem_req_id_i;
            req_epoch_q    <= imem_req_epoch_i;
            rr_dmem_q      <= 1'b1;
            state_q        <= WB_STB;
          end
        end

        WB_STB: begin
          if (!wb_stall_i) begin
            if (wb_ack_i || wb_err_i) begin
              if (req_is_imem_q && req_split_q && !req_beat2_q && !wb_err_i) begin
                rsp_rdata_q <= imem_shifted_wb_c;
                req_adr_q   <= {req_adr_q[ADDR_W-1:3] + {{(ADDR_W-4){1'b0}}, 1'b1}, 3'b000};
                req_beat2_q <= 1'b1;
                state_q     <= WB_STB;
              end else begin
                if (req_we_q) begin
                  rsp_rdata_q <= {DATA_W{1'b0}};
                end else if (req_is_imem_q && req_split_q && req_beat2_q) begin
                  rsp_rdata_q <= imem_stitched_wb_c;
                end else if (req_is_imem_q && (req_size_q < 3'd3)) begin
                  rsp_rdata_q <= imem_shifted_wb_c;
                end else begin
                  rsp_rdata_q <= wb_dat_i;
                end
                rsp_fault_q <= wb_err_i;
                req_split_q <= 1'b0;
                req_beat2_q <= 1'b0;
                state_q     <= WB_RSP;
              end
            end else begin
              state_q <= WB_WAIT;
            end
          end
        end

        WB_WAIT: begin
          if (wb_ack_i || wb_err_i) begin
            if (req_is_imem_q && req_split_q && !req_beat2_q && !wb_err_i) begin
              rsp_rdata_q <= imem_shifted_wb_c;
              req_adr_q   <= {req_adr_q[ADDR_W-1:3] + {{(ADDR_W-4){1'b0}}, 1'b1}, 3'b000};
              req_beat2_q <= 1'b1;
              state_q     <= WB_STB;
            end else begin
              if (req_we_q) begin
                rsp_rdata_q <= {DATA_W{1'b0}};
              end else if (req_is_imem_q && req_split_q && req_beat2_q) begin
                rsp_rdata_q <= imem_stitched_wb_c;
              end else if (req_is_imem_q && (req_size_q < 3'd3)) begin
                rsp_rdata_q <= imem_shifted_wb_c;
              end else begin
                rsp_rdata_q <= wb_dat_i;
              end
              rsp_fault_q <= wb_err_i;
              req_split_q <= 1'b0;
              req_beat2_q <= 1'b0;
              state_q     <= WB_RSP;
            end
          end
        end

        WB_RSP: begin
          if ((req_is_imem_q && imem_rsp_ready_i) ||
              (!req_is_imem_q && dmem_rsp_ready_i)) begin
            state_q <= WB_IDLE;
          end
        end

        default: begin
          state_q <= WB_IDLE;
        end
      endcase
    end
  end

endmodule : w4_chimera_mpu_wishbone_bridge

`default_nettype wire
`endif // W4_CHIMERA_MPU_WISHBONE_BRIDGE_SV_
