// ============================================================================
// mosaic_jtag_dtm.sv -- IEEE 1149.1 JTAG TAP & Debug Transport Module (DTM)
// with Safe 2-Stage Asynchronous Toggle Request/Ack CDC Bridge
//
// Implements:
//   - Full 16-state IEEE 1149.1 JTAG TAP FSM (5-bit IR, negedge-TCK TDO).
//   - Standard Debug Spec 0.13.2 / 1.0 DTM instructions:
//       * 5'h00 / 5'h1F : BYPASS (1-bit)
//       * 5'h01         : IDCODE (32-bit, reset IR value)
//       * 5'h10         : DTMCS  (32-bit, version/abits/dmistat/idle/reset)
//       * 5'h11         : DMI    (ABITS+34 bits: {addr, data, op})
//   - Safe 4-phase toggle handshake across tck_i <-> sys_clk_i using 2-stage
//     FF synchronizers:
//       * Request payload (addr/data/op) is locked and never mutated while a
//         transaction is in flight across the CDC boundary.
//       * Overrunning DMI while busy latches sticky dmistat=3 (BUSY) without
//         corrupting or dropping the in-flight request.
//       * Response payload (data/op) is latched in sys_clk_i prior to toggling
//         ack_toggle_sys_q and remains stable until TCK launches a new request.
//
// Formal mutant hooks (disabled by default):
//   -DMOSAIC_DTM_MUTANT_OVERWRITE_BUSY : overwrites CDC payload while busy
//   -DMOSAIC_DTM_MUTANT_DROP_ACK       : drops sys->tck ack toggle on rsp
//
// Zero latches, Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef MOSAIC_JTAG_DTM_SV_
`define MOSAIC_JTAG_DTM_SV_

`default_nettype none

module mosaic_jtag_dtm #(
    parameter logic [31:0] IDCODE_VAL = 32'h1000_1F01,
    parameter int unsigned ABITS      = 7,
    parameter int unsigned DATA_W     = 32,
    parameter logic [3:0]  DTM_VER    = 4'd1,
    parameter logic [2:0]  IDLE_HINT  = 3'd5,
    parameter logic [4:0]  RESET_IR   = 5'h01
) (
    // JTAG TCK clock domain
    input  logic              tck_i,
    input  logic              trst_n_i,
    input  logic              tms_i,
    input  logic              tdi_i,
    output logic              tdo_o,
    output logic              tdo_oe_o,

    // System clock domain (Debug Module DMI master port)
    input  logic              sys_clk_i,
    input  logic              sys_rst_n_i,

    output logic              dmi_req_valid_o,
    input  logic              dmi_req_ready_i,
    output logic [ABITS-1:0]  dmi_req_addr_o,
    output logic [DATA_W-1:0] dmi_req_data_o,
    output logic [1:0]        dmi_req_op_o,

    input  logic              dmi_rsp_valid_i,
    output logic              dmi_rsp_ready_o,
    input  logic [DATA_W-1:0] dmi_rsp_data_i,
    input  logic [1:0]        dmi_rsp_op_i,

    output logic              dmi_hardreset_o,

    // Observability outputs (TCK & SYS domains)
    output logic              dtm_busy_tck_o,
    output logic [1:0]        dtm_dmistat_tck_o,
    output logic              dtm_sys_busy_o
`ifdef FORMAL
    ,
    output logic [6:0]        f_cdc_chain_o,
    output logic [1:0]        f_sys_state_o,
    output logic [ABITS-1:0]  f_req_addr_tck_o,
    output logic [DATA_W-1:0] f_req_data_tck_o,
    output logic [1:0]        f_req_op_tck_o,
    output logic [ABITS-1:0]  f_sys_req_addr_o,
    output logic [DATA_W-1:0] f_sys_req_data_o,
    output logic [1:0]        f_sys_req_op_o,
    output logic [DATA_W-1:0] f_rsp_data_sys_o,
    output logic [1:0]        f_rsp_op_sys_o,
    output logic [3:0]        f_tap_state_o,
    output logic [4:0]        f_ir_o,
    output logic [1:0]        f_dmi_upd_op_o,
    output logic              f_ack_arrived_tck_o
`endif
);

  // ------------------------------------------------ TAP FSM State Encoding
  typedef enum logic [3:0] {
    TAP_TLR       = 4'h0,
    TAP_RTI       = 4'h1,
    TAP_SEL_DR    = 4'h2,
    TAP_CAP_DR    = 4'h3,
    TAP_SHIFT_DR  = 4'h4,
    TAP_EXIT1_DR  = 4'h5,
    TAP_PAUSE_DR  = 4'h6,
    TAP_EXIT2_DR  = 4'h7,
    TAP_UPDATE_DR = 4'h8,
    TAP_SEL_IR    = 4'h9,
    TAP_CAP_IR    = 4'hA,
    TAP_SHIFT_IR  = 4'hB,
    TAP_EXIT1_IR  = 4'hC,
    TAP_PAUSE_IR  = 4'hD,
    TAP_EXIT2_IR  = 4'hE,
    TAP_UPDATE_IR = 4'hF
  } tap_state_e;

  // Standard 5-bit IR opcodes
  localparam logic [4:0] IR_BYPASS_0 = 5'h00;
  localparam logic [4:0] IR_IDCODE   = 5'h01;
  localparam logic [4:0] IR_DTMCS    = 5'h10;
  localparam logic [4:0] IR_DMI      = 5'h11;
  localparam logic [4:0] IR_BYPASS_1 = 5'h1F;

  localparam int unsigned DMI_W = ABITS + DATA_W + 2;
  localparam int unsigned DR_W  = (DMI_W > 32) ? DMI_W : 32;

  // ------------------------------------------------ TCK Domain State
  tap_state_e        tap_state_q;
  tap_state_e        tap_state_nxt_c;

  logic [4:0]        ir_q;
  logic [4:0]        ir_shift_q;
  logic [DR_W-1:0]   dr_shift_q;

  // Sticky DTM status (0=OK, 2=FAILED, 3=BUSY)
  logic [1:0]        dmistat_q;

  // TCK->SYS CDC request registers (stable while req_toggle != ack_sync2)
  logic              req_toggle_tck_q;
  logic [ABITS-1:0]  req_addr_tck_q;
  logic [DATA_W-1:0] req_data_tck_q;
  logic [1:0]        req_op_tck_q;
  logic              hardrst_toggle_tck_q;

  // SYS->TCK CDC ack synchronizer & captured response
  logic              ack_sync1_tck_q;
  logic              ack_sync2_tck_q;
  logic              ack_seen_tck_q;
  logic [DATA_W-1:0] rsp_data_tck_q;
  logic [1:0]        rsp_op_tck_q;

  // SYS->TCK CDC response payload registers (written in sys_clk_i before ack toggle)
  logic              ack_toggle_sys_q;
  logic [DATA_W-1:0] rsp_data_sys_q;
  logic [1:0]        rsp_op_sys_q;

  // CDC busy indicator in TCK domain
  logic             ack_arrived_tck_c;
  logic             cdc_busy_tck_c;

  assign ack_arrived_tck_c = (ack_sync2_tck_q != ack_seen_tck_q);
  assign cdc_busy_tck_c    = (req_toggle_tck_q != ack_sync2_tck_q) || ack_arrived_tck_c;

  assign dtm_busy_tck_o    = cdc_busy_tck_c;
  assign dtm_dmistat_tck_o = dmistat_q;

  // ------------------------------------------------ TAP Next-State Combinational
  always_comb begin : comb_tap_next
    case (tap_state_q)
      TAP_TLR:       tap_state_nxt_c = tms_i ? TAP_TLR      : TAP_RTI;
      TAP_RTI:       tap_state_nxt_c = tms_i ? TAP_SEL_DR   : TAP_RTI;
      TAP_SEL_DR:    tap_state_nxt_c = tms_i ? TAP_SEL_IR   : TAP_CAP_DR;
      TAP_CAP_DR:    tap_state_nxt_c = tms_i ? TAP_EXIT1_DR : TAP_SHIFT_DR;
      TAP_SHIFT_DR:  tap_state_nxt_c = tms_i ? TAP_EXIT1_DR : TAP_SHIFT_DR;
      TAP_EXIT1_DR:  tap_state_nxt_c = tms_i ? TAP_UPDATE_DR : TAP_PAUSE_DR;
      TAP_PAUSE_DR:  tap_state_nxt_c = tms_i ? TAP_EXIT2_DR : TAP_PAUSE_DR;
      TAP_EXIT2_DR:  tap_state_nxt_c = tms_i ? TAP_UPDATE_DR : TAP_SHIFT_DR;
      TAP_UPDATE_DR: tap_state_nxt_c = tms_i ? TAP_SEL_DR   : TAP_RTI;
      TAP_SEL_IR:    tap_state_nxt_c = tms_i ? TAP_TLR      : TAP_CAP_IR;
      TAP_CAP_IR:    tap_state_nxt_c = tms_i ? TAP_EXIT1_IR : TAP_SHIFT_IR;
      TAP_SHIFT_IR:  tap_state_nxt_c = tms_i ? TAP_EXIT1_IR : TAP_SHIFT_IR;
      TAP_EXIT1_IR:  tap_state_nxt_c = tms_i ? TAP_UPDATE_IR : TAP_PAUSE_IR;
      TAP_PAUSE_IR:  tap_state_nxt_c = tms_i ? TAP_EXIT2_IR : TAP_PAUSE_IR;
      TAP_EXIT2_IR:  tap_state_nxt_c = tms_i ? TAP_UPDATE_IR : TAP_SHIFT_IR;
      TAP_UPDATE_IR: tap_state_nxt_c = tms_i ? TAP_SEL_DR   : TAP_RTI;
      default:       tap_state_nxt_c = TAP_TLR;
    endcase
  end

  // DTMCS read value
  logic [31:0] dtmcs_val_c;
  assign dtmcs_val_c = {
    14'd0,
    1'b0,             // dmihardreset (W1)
    1'b0,             // dmireset     (W1)
    1'b0,             // reserved
    IDLE_HINT,        // [14:12] idle
    dmistat_q,        // [11:10] dmistat
    6'(ABITS),        // [9:4]   abits
    DTM_VER           // [3:0]   version
  };

  // Combinational DR/IR update slices
  logic              dtmcs_dmireset_c;
  logic              dtmcs_dmihardreset_c;
  logic [1:0]        dmi_upd_op_c;
  logic [DATA_W-1:0] dmi_upd_data_c;
  logic [ABITS-1:0]  dmi_upd_addr_c;

  assign dtmcs_dmireset_c     = dr_shift_q[16];
  assign dtmcs_dmihardreset_c = dr_shift_q[17];
  assign dmi_upd_op_c         = dr_shift_q[1:0];
  assign dmi_upd_data_c       = dr_shift_q[2 +: DATA_W];
  assign dmi_upd_addr_c       = dr_shift_q[(2 + DATA_W) +: ABITS];

  // Effective response status/data visible during Capture-DR
  logic [DATA_W-1:0] cap_rsp_data_c;
  logic [1:0]        cap_rsp_op_c;
  always_comb begin : comb_dmi_capture_view
    if (ack_arrived_tck_c) begin
      cap_rsp_data_c = rsp_data_sys_q;
      cap_rsp_op_c   = (dmistat_q != 2'b00) ? dmistat_q : rsp_op_sys_q;
    end else if (req_toggle_tck_q != ack_sync2_tck_q) begin
      cap_rsp_data_c = '0;
      cap_rsp_op_c   = 2'b11;  // BUSY
    end else begin
      cap_rsp_data_c = rsp_data_tck_q;
      cap_rsp_op_c   = (dmistat_q != 2'b00) ? dmistat_q : rsp_op_tck_q;
    end
  end

  // ------------------------------------------------ TCK Sequential Logic
  always_ff @(posedge tck_i or negedge trst_n_i) begin : ff_tck_domain
    if (!trst_n_i) begin
      tap_state_q          <= TAP_TLR;
      ir_q                 <= RESET_IR;
      ir_shift_q           <= 5'b00001;
      dr_shift_q           <= '0;
      dmistat_q            <= 2'b00;
      req_toggle_tck_q     <= 1'b0;
      req_addr_tck_q       <= '0;
      req_data_tck_q       <= '0;
      req_op_tck_q         <= 2'b00;
      hardrst_toggle_tck_q <= 1'b0;
      ack_sync1_tck_q      <= 1'b0;
      ack_sync2_tck_q      <= 1'b0;
      ack_seen_tck_q       <= 1'b0;
      rsp_data_tck_q       <= '0;
      rsp_op_tck_q         <= 2'b00;
    end else begin
      tap_state_q <= tap_state_nxt_c;

      // 2-stage FF synchronizer for SYS -> TCK ack toggle
      ack_sync1_tck_q <= ack_toggle_sys_q;
      ack_sync2_tck_q <= ack_sync1_tck_q;

      // Capture response payload when ack edge arrives in TCK domain
      if (ack_arrived_tck_c) begin
        ack_seen_tck_q <= ack_sync2_tck_q;
        rsp_data_tck_q <= rsp_data_sys_q;
        rsp_op_tck_q   <= rsp_op_sys_q;
        if ((dmistat_q == 2'b00) && (rsp_op_sys_q != 2'b00)) begin
          dmistat_q <= rsp_op_sys_q;
        end
      end

      // TAP state actions
      if (tap_state_q == TAP_TLR) begin
        ir_q <= RESET_IR;
      end

      // Instruction register path
      if (tap_state_q == TAP_CAP_IR) begin
        ir_shift_q <= 5'b00001;  // IEEE 1149.1 mandates LSBs = 2'b01
      end else if (tap_state_q == TAP_SHIFT_IR) begin
        ir_shift_q <= {tdi_i, ir_shift_q[4:1]};
      end else if (tap_state_q == TAP_UPDATE_IR) begin
        ir_q <= ir_shift_q;
      end

      // Data register capture / shift / update
      if (tap_state_q == TAP_CAP_DR) begin
        case (ir_q)
          IR_IDCODE: begin
            dr_shift_q <= DR_W'(IDCODE_VAL);
          end
          IR_DTMCS: begin
            dr_shift_q <= DR_W'(dtmcs_val_c);
          end
          IR_DMI: begin
            dr_shift_q              <= '0;
            dr_shift_q[DMI_W-1:0]   <= {req_addr_tck_q, cap_rsp_data_c, cap_rsp_op_c};
            if (req_toggle_tck_q != ack_sync2_tck_q) begin
              dmistat_q <= 2'b11;  // Sticky BUSY on premature Capture-DR
            end
          end
          IR_BYPASS_0, IR_BYPASS_1: begin
            dr_shift_q <= '0;
          end
          default: begin
            // All unmapped IRs act as 1-bit BYPASS per IEEE 1149.1
            dr_shift_q <= '0;
          end
        endcase
      end else if (tap_state_q == TAP_SHIFT_DR) begin
        case (ir_q)
          IR_IDCODE, IR_DTMCS: begin
            dr_shift_q[31:0] <= {tdi_i, dr_shift_q[31:1]};
          end
          IR_DMI: begin
            dr_shift_q[DMI_W-1:0] <= {tdi_i, dr_shift_q[DMI_W-1:1]};
          end
          default: begin
            // 1-bit BYPASS register
            dr_shift_q[0] <= tdi_i;
          end
        endcase
      end else if (tap_state_q == TAP_UPDATE_DR) begin
        if (ir_q == IR_DTMCS) begin
          if (dtmcs_dmireset_c) begin
            dmistat_q <= 2'b00;
          end
          if (dtmcs_dmihardreset_c) begin
            dmistat_q            <= 2'b00;
            hardrst_toggle_tck_q <= ~hardrst_toggle_tck_q;
          end
        end else if (ir_q == IR_DMI) begin
          if ((dmi_upd_op_c == 2'b01) || (dmi_upd_op_c == 2'b10)) begin
`ifdef MOSAIC_DTM_MUTANT_OVERWRITE_BUSY
            // Deliberate mutant: ignores cdc_busy_tck_c and mutates payload/toggle
            req_addr_tck_q   <= dmi_upd_addr_c;
            req_data_tck_q   <= dmi_upd_data_c;
            req_op_tck_q     <= dmi_upd_op_c;
            req_toggle_tck_q <= ~req_toggle_tck_q;
`else
            if (cdc_busy_tck_c) begin
              dmistat_q <= 2'b11;
            end else if (dmistat_q == 2'b00) begin
              req_addr_tck_q   <= dmi_upd_addr_c;
              req_data_tck_q   <= dmi_upd_data_c;
              req_op_tck_q     <= dmi_upd_op_c;
              req_toggle_tck_q <= ~req_toggle_tck_q;
            end
`endif
          end
        end
      end
    end
  end

  // IEEE 1149.1 negedge-TCK TDO output register
  logic tdo_next_c;
  logic tdo_oe_next_c;

  always_comb begin : comb_tdo_mux
    if (tap_state_q == TAP_SHIFT_IR) begin
      tdo_next_c    = ir_shift_q[0];
      tdo_oe_next_c = 1'b1;
    end else if (tap_state_q == TAP_SHIFT_DR) begin
      tdo_next_c    = dr_shift_q[0];
      tdo_oe_next_c = 1'b1;
    end else begin
      tdo_next_c    = 1'b0;
      tdo_oe_next_c = 1'b0;
    end
  end

  logic tdo_q;
  logic tdo_oe_q;

  always_ff @(negedge tck_i or negedge trst_n_i) begin : ff_tdo_negedge
    if (!trst_n_i) begin
      tdo_q    <= 1'b0;
      tdo_oe_q <= 1'b0;
    end else begin
      tdo_q    <= tdo_next_c;
      tdo_oe_q <= tdo_oe_next_c;
    end
  end

  assign tdo_o    = tdo_q;
  assign tdo_oe_o = tdo_oe_q;

  // ------------------------------------------------ SYS Clock Domain CDC Bridge
  typedef enum logic [1:0] {
    SYS_IDLE     = 2'd0,
    SYS_REQ      = 2'd1,
    SYS_WAIT_RSP = 2'd2
  } sys_state_e;

  sys_state_e       sys_state_q;
  logic             req_sync1_sys_q;
  logic             req_sync2_sys_q;
  logic             hardrst_sync1_sys_q;
  logic             hardrst_sync2_sys_q;
  logic             hardrst_seen_sys_q;
  logic             dmi_hardreset_q;

  logic [ABITS-1:0]  sys_req_addr_q;
  logic [DATA_W-1:0] sys_req_data_q;
  logic [1:0]        sys_req_op_q;

  always_ff @(posedge sys_clk_i or negedge sys_rst_n_i) begin : ff_sys_domain
    if (!sys_rst_n_i) begin
      req_sync1_sys_q     <= 1'b0;
      req_sync2_sys_q     <= 1'b0;
      hardrst_sync1_sys_q <= 1'b0;
      hardrst_sync2_sys_q <= 1'b0;
      hardrst_seen_sys_q  <= 1'b0;
      dmi_hardreset_q     <= 1'b0;
      sys_state_q         <= SYS_IDLE;
      ack_toggle_sys_q    <= 1'b0;
      sys_req_addr_q      <= '0;
      sys_req_data_q      <= '0;
      sys_req_op_q        <= 2'b00;
      rsp_data_sys_q      <= '0;
      rsp_op_sys_q        <= 2'b00;
    end else begin
      // 2-stage FF synchronizers for TCK -> SYS toggles
      req_sync1_sys_q     <= req_toggle_tck_q;
      req_sync2_sys_q     <= req_sync1_sys_q;
      hardrst_sync1_sys_q <= hardrst_toggle_tck_q;
      hardrst_sync2_sys_q <= hardrst_sync1_sys_q;

      // Single-cycle synchronized hardreset pulse
      dmi_hardreset_q <= (hardrst_sync2_sys_q != hardrst_seen_sys_q);
      if (hardrst_sync2_sys_q != hardrst_seen_sys_q) begin
        hardrst_seen_sys_q <= hardrst_sync2_sys_q;
      end

      case (sys_state_q)
        SYS_IDLE: begin
          if (req_sync2_sys_q != ack_toggle_sys_q) begin
            // Request payload is guaranteed stable by 4-phase toggle protocol
            sys_req_addr_q <= req_addr_tck_q;
            sys_req_data_q <= req_data_tck_q;
            sys_req_op_q   <= req_op_tck_q;
            sys_state_q    <= SYS_REQ;
          end
        end

        SYS_REQ: begin
          if (dmi_req_ready_i) begin
            sys_state_q <= SYS_WAIT_RSP;
          end
        end

        SYS_WAIT_RSP: begin
          if (dmi_rsp_valid_i) begin
            rsp_data_sys_q <= dmi_rsp_data_i;
            rsp_op_sys_q   <= dmi_rsp_op_i;
`ifdef MOSAIC_DTM_MUTANT_DROP_ACK
            // Deliberate mutant: omits ack toggle, hanging TCK CDC forever
`else
            ack_toggle_sys_q <= req_sync2_sys_q;
`endif
            sys_state_q <= SYS_IDLE;
          end
        end

        default: begin
          sys_state_q <= SYS_IDLE;
        end
      endcase
    end
  end

  assign dmi_req_valid_o = (sys_state_q == SYS_REQ);
  assign dmi_req_addr_o  = sys_req_addr_q;
  assign dmi_req_data_o  = sys_req_data_q;
  assign dmi_req_op_o    = sys_req_op_q;
  assign dmi_rsp_ready_o = (sys_state_q == SYS_WAIT_RSP);
  assign dmi_hardreset_o = dmi_hardreset_q;
  assign dtm_sys_busy_o  = (sys_state_q != SYS_IDLE);

`ifdef FORMAL
  assign f_cdc_chain_o = {
    req_toggle_tck_q,
    req_sync1_sys_q,
    req_sync2_sys_q,
    ack_toggle_sys_q,
    ack_sync1_tck_q,
    ack_sync2_tck_q,
    ack_seen_tck_q
  };
  assign f_sys_state_o       = sys_state_q;
  assign f_req_addr_tck_o    = req_addr_tck_q;
  assign f_req_data_tck_o    = req_data_tck_q;
  assign f_req_op_tck_o      = req_op_tck_q;
  assign f_sys_req_addr_o    = sys_req_addr_q;
  assign f_sys_req_data_o    = sys_req_data_q;
  assign f_sys_req_op_o      = sys_req_op_q;
  assign f_rsp_data_sys_o    = rsp_data_sys_q;
  assign f_rsp_op_sys_o      = rsp_op_sys_q;
  assign f_tap_state_o       = tap_state_q;
  assign f_ir_o              = ir_q;
  assign f_dmi_upd_op_o      = dmi_upd_op_c;
  assign f_ack_arrived_tck_o = ack_arrived_tck_c;
`endif

endmodule : mosaic_jtag_dtm

`default_nettype wire
`endif // MOSAIC_JTAG_DTM_SV_
