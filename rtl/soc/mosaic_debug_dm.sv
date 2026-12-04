// ============================================================================
// mosaic_debug_dm.sv -- Debug Specification 0.13.2 / 1.0 Multi-Hart Debug Module
//
// Supports up to 16 harts (1/2/4/6/8 cores x 1-way/2-way SMT):
//   - DMI Registers:
//       * 0x04..0x07 : data0..data3 (64-bit data + 64-bit address for AccessMem)
//       * 0x10       : dmcontrol (haltreq, resumereq, hartreset, ackhavereset,
//                                 hasel, hartsello, set/clrresethaltreq,
//                                 ndmreset, dmactive)
//       * 0x11       : dmstatus  (all/any halted/running/unavail/nonexistent/
//                                 resumeack/havereset, impebreak, version=2)
//       * 0x12       : hartinfo
//       * 0x14       : hawindowsel
//       * 0x15       : hawindow  (synchronous multi-hart halt/resume groups)
//       * 0x16       : abstractcs (progbufsize=16, busy, cmderr, datacount=4)
//       * 0x17       : command    (Access Register cmdtype=0, Access Memory cmdtype=2)
//       * 0x18       : abstractauto
//       * 0x20..0x2F : progbuf0..progbuf15 (16 x 32-bit Program Buffer)
//       * 0x38       : sbcs       (64-bit SBA, 8/16/32/64-bit access, autoinc,
//                                  sbreadonaddr, sbreadondata)
//       * 0x39..0x3A : sbaddress0..sbaddress1
//       * 0x3C..0x3D : sbdata0..sbdata1
//       * 0x40       : haltsum0
//
// Zero latches, Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef MOSAIC_DEBUG_DM_SV_
`define MOSAIC_DEBUG_DM_SV_

`default_nettype none

module mosaic_debug_dm #(
    parameter int unsigned NUM_HARTS = 8,
    parameter int unsigned ABITS     = 7,
    localparam int unsigned HART_W   = (NUM_HARTS > 1) ? $clog2(NUM_HARTS) : 1
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,
    input  logic                 dmi_hardreset_i,

    // DMI slave interface (from mosaic_jtag_dtm)
    input  logic                 dmi_req_valid_i,
    output logic                 dmi_req_ready_o,
    input  logic [ABITS-1:0]     dmi_req_addr_i,
    input  logic [31:0]          dmi_req_data_i,
    input  logic [1:0]           dmi_req_op_i,

    output logic                 dmi_rsp_valid_o,
    input  logic                 dmi_rsp_ready_i,
    output logic [31:0]          dmi_rsp_data_o,
    output logic [1:0]           dmi_rsp_op_o,

    // Multi-hart run-control interface
    input  logic [NUM_HARTS-1:0] hart_halted_i,
    input  logic [NUM_HARTS-1:0] hart_running_i,
    input  logic [NUM_HARTS-1:0] hart_unavail_i,
    input  logic [NUM_HARTS-1:0] hart_havereset_i,
    input  logic [NUM_HARTS-1:0] hart_resumeack_i,

    output logic [NUM_HARTS-1:0] hart_haltreq_o,
    output logic [NUM_HARTS-1:0] hart_resumereq_o,
    output logic [NUM_HARTS-1:0] hart_reset_o,
    output logic [NUM_HARTS-1:0] hart_resethaltreq_o,
    output logic                 ndmreset_o,

    // Abstract Access Register interface to selected halted hart
    output logic                 abs_reg_req_valid_o,
    input  logic                 abs_reg_req_ready_i,
    output logic [HART_W-1:0]    abs_reg_hart_o,
    output logic                 abs_reg_write_o,
    output logic [2:0]           abs_reg_size_o,
    output logic [15:0]          abs_reg_addr_o,
    output logic [63:0]          abs_reg_wdata_o,
    input  logic                 abs_reg_rsp_valid_i,
    input  logic [63:0]          abs_reg_rsp_rdata_i,
    input  logic                 abs_reg_rsp_err_i,

    // Program Buffer execution handshake & exported 16x32-bit buffer
    output logic [NUM_HARTS-1:0] progbuf_exec_req_o,
    input  logic [NUM_HARTS-1:0] progbuf_exec_done_i,
    input  logic [NUM_HARTS-1:0] progbuf_exec_err_i,
    output logic [511:0]         progbuf_flat_o,

    // System Bus Access (SBA) / Abstract Access Memory 64-bit master port
    output logic                 sba_req_valid_o,
    input  logic                 sba_req_ready_i,
    output logic                 sba_req_we_o,
    output logic [63:0]          sba_req_addr_o,
    output logic [2:0]           sba_req_size_o,
    output logic [7:0]           sba_req_wstrb_o,
    output logic [63:0]          sba_req_wdata_o,
    input  logic                 sba_rsp_valid_i,
    output logic                 sba_rsp_ready_o,
    input  logic [63:0]          sba_rsp_rdata_i,
    input  logic                 sba_rsp_err_i
);

  // DMI Address Constants (Debug Spec 0.13.2 / 1.0)
  localparam logic [6:0] DMI_DATA0        = 7'h04;
  localparam logic [6:0] DMI_DATA1        = 7'h05;
  localparam logic [6:0] DMI_DATA2        = 7'h06;
  localparam logic [6:0] DMI_DATA3        = 7'h07;
  localparam logic [6:0] DMI_DMCONTROL    = 7'h10;
  localparam logic [6:0] DMI_DMSTATUS     = 7'h11;
  localparam logic [6:0] DMI_HARTINFO     = 7'h12;
  localparam logic [6:0] DMI_HAWINDOWSEL  = 7'h14;
  localparam logic [6:0] DMI_HAWINDOW     = 7'h15;
  localparam logic [6:0] DMI_ABSTRACTCS   = 7'h16;
  localparam logic [6:0] DMI_COMMAND      = 7'h17;
  localparam logic [6:0] DMI_ABSTRACTAUTO = 7'h18;
  localparam logic [6:0] DMI_PROGBUF0     = 7'h20;
  localparam logic [6:0] DMI_PROGBUF15    = 7'h2F;
  localparam logic [6:0] DMI_SBCS         = 7'h38;
  localparam logic [6:0] DMI_SBADDRESS0   = 7'h39;
  localparam logic [6:0] DMI_SBADDRESS1   = 7'h3A;
  localparam logic [6:0] DMI_SBDATA0      = 7'h3C;
  localparam logic [6:0] DMI_SBDATA1      = 7'h3D;
  localparam logic [6:0] DMI_HALTSUM0     = 7'h40;

  localparam logic [1:0] DMI_OP_READ  = 2'b01;
  localparam logic [1:0] DMI_OP_WRITE = 2'b10;

  // Abstract command FSM states
  typedef enum logic [2:0] {
    ABS_IDLE     = 3'd0,
    ABS_REG_REQ  = 3'd1,
    ABS_REG_RSP  = 3'd2,
    ABS_PROGBUF  = 3'd3,
    ABS_MEM_REQ  = 3'd4,
    ABS_MEM_RSP  = 3'd5
  } abs_state_e;

  // SBA FSM states
  typedef enum logic [1:0] {
    SBA_IDLE = 2'd0,
    SBA_REQ  = 2'd1,
    SBA_RSP  = 2'd2
  } sba_state_e;

  // ------------------------------------------------ Architectural Registers
  logic                 dmactive_q;
  logic                 ndmreset_q;
  logic                 hasel_q;
  logic [9:0]           hartsel_q;
  logic                 haltreq_q;
  logic                 hartreset_q;
  logic [NUM_HARTS-1:0] hawindow_q;
  logic [NUM_HARTS-1:0] resumereq_q;
  logic [NUM_HARTS-1:0] resumeack_q;
  logic [NUM_HARTS-1:0] havereset_q;
  logic [NUM_HARTS-1:0] resethaltreq_q;

  logic [31:0]          data_q    [0:3];
  logic [31:0]          progbuf_q [0:15];
  logic [31:0]          last_cmd_q;
  logic [31:0]          abstractauto_q;
  logic [2:0]           cmderr_q;
  abs_state_e           abs_state_q;

  // Active abstract command latched fields
  logic [HART_W-1:0]    abs_hart_q;
  logic                 abs_write_q;
  logic [2:0]           abs_size_q;
  logic [15:0]          abs_regno_q;
  logic                 abs_postexec_q;
  logic                 abs_postinc_q;
  logic [63:0]          abs_mem_addr_q;

  // SBA registers
  logic                 sbbusyerror_q;
  logic                 sbreadonaddr_q;
  logic [2:0]           sbaccess_q;
  logic                 sbautoincrement_q;
  logic                 sbreadondata_q;
  logic [2:0]           sberror_q;
  logic [63:0]          sbaddr_q;
  logic [63:0]          sbdata_q;
  sba_state_e           sba_state_q;
  logic                 sba_is_write_q;

  // DMI response channel
  logic                 rsp_valid_q;
  logic [31:0]          rsp_data_q;
  logic [1:0]           rsp_op_q;

  assign dmi_req_ready_o = !rsp_valid_q || dmi_rsp_ready_i;
  assign dmi_rsp_valid_o = rsp_valid_q;
  assign dmi_rsp_data_o  = rsp_data_q;
  assign dmi_rsp_op_o    = rsp_op_q;

  logic dmi_fire_c;
  logic dmi_is_rd_c;
  logic dmi_is_wr_c;
  logic [6:0] dmi_addr7_c;

  assign dmi_fire_c  = dmi_req_valid_i && dmi_req_ready_o;
  assign dmi_is_rd_c = dmi_fire_c && (dmi_req_op_i == DMI_OP_READ);
  assign dmi_is_wr_c = dmi_fire_c && (dmi_req_op_i == DMI_OP_WRITE);
  assign dmi_addr7_c = 7'(dmi_req_addr_i);

  // Export progbuf flat bus
  always_comb begin : comb_progbuf_flat
    for (int i = 0; i < 16; i = i + 1) begin
      progbuf_flat_o[i*32 +: 32] = progbuf_q[i];
    end
  end

  // ------------------------------------------------ Selected Hart Mask & dmstatus
  logic [NUM_HARTS-1:0] sel_mask_c;
  logic                 sel_single_exists_c;
  logic                 any_selected_c;
  logic                 all_halted_c;
  logic                 any_halted_c;
  logic                 all_running_c;
  logic                 any_running_c;
  logic                 all_unavail_c;
  logic                 any_unavail_c;
  logic                 all_nonexistent_c;
  logic                 any_nonexistent_c;
  logic                 all_resumeack_c;
  logic                 any_resumeack_c;
  logic                 all_havereset_c;
  logic                 any_havereset_c;

  always_comb begin : comb_hart_status
    sel_mask_c          = '0;
    sel_single_exists_c = (int'(hartsel_q) < NUM_HARTS);

    for (int h = 0; h < NUM_HARTS; h = h + 1) begin
      if ((hartsel_q == 10'(h)) || (hasel_q && hawindow_q[h])) begin
        sel_mask_c[h] = 1'b1;
      end
    end

    any_selected_c    = (|sel_mask_c);
    any_nonexistent_c = !sel_single_exists_c;
    all_nonexistent_c = !any_selected_c;

    all_halted_c    = any_selected_c && !any_nonexistent_c;
    any_halted_c    = 1'b0;
    all_running_c   = any_selected_c && !any_nonexistent_c;
    any_running_c   = 1'b0;
    all_unavail_c   = any_selected_c && !any_nonexistent_c;
    any_unavail_c   = 1'b0;
    all_resumeack_c = any_selected_c && !any_nonexistent_c;
    any_resumeack_c = 1'b0;
    all_havereset_c = any_selected_c && !any_nonexistent_c;
    any_havereset_c = 1'b0;

    for (int h = 0; h < NUM_HARTS; h = h + 1) begin
      if (sel_mask_c[h]) begin
        if (hart_halted_i[h])    any_halted_c    = 1'b1; else all_halted_c    = 1'b0;
        if (hart_running_i[h])   any_running_c   = 1'b1; else all_running_c   = 1'b0;
        if (hart_unavail_i[h])   any_unavail_c   = 1'b1; else all_unavail_c   = 1'b0;
        if (resumeack_q[h])      any_resumeack_c = 1'b1; else all_resumeack_c = 1'b0;
        if (havereset_q[h])      any_havereset_c = 1'b1; else all_havereset_c = 1'b0;
      end
    end
  end

  // Run-control outputs
  assign hart_haltreq_o      = dmactive_q && haltreq_q   ? sel_mask_c : '0;
  assign hart_resumereq_o    = dmactive_q                ? resumereq_q : '0;
  assign hart_reset_o        = dmactive_q && hartreset_q ? sel_mask_c : '0;
  assign hart_resethaltreq_o = dmactive_q                ? resethaltreq_q : '0;
  assign ndmreset_o          = dmactive_q && ndmreset_q;

  // Next dmcontrol selection mask (used on same-cycle dmcontrol writes)
  logic [NUM_HARTS-1:0] wr_sel_mask_c;
  always_comb begin : comb_wr_sel_mask
    wr_sel_mask_c = '0;
    for (int h = 0; h < NUM_HARTS; h = h + 1) begin
      if ((dmi_req_data_i[25:16] == 10'(h)) || (dmi_req_data_i[26] && hawindow_q[h])) begin
        wr_sel_mask_c[h] = 1'b1;
      end
    end
  end

  // Helper: size -> byte strobe & increment step
  function automatic logic [7:0] size_to_wstrb(input logic [2:0] sz, input logic [2:0] addr_lo);
    logic [7:0] base_m;
    begin
      case (sz)
        3'd0:    base_m = 8'h01;
        3'd1:    base_m = 8'h03;
        3'd2:    base_m = 8'h0F;
        default: base_m = 8'hFF;
      endcase
      size_to_wstrb = base_m << addr_lo;
    end
  endfunction

  function automatic logic [63:0] size_to_step(input logic [2:0] sz);
    begin
      case (sz)
        3'd0:    size_to_step = 64'd1;
        3'd1:    size_to_step = 64'd2;
        3'd2:    size_to_step = 64'd4;
        default: size_to_step = 64'd8;
      endcase
    end
  endfunction

  function automatic logic addr_is_aligned(input logic [2:0] sz, input logic [2:0] addr_lo);
    begin
      case (sz)
        3'd0:    addr_is_aligned = 1'b1;
        3'd1:    addr_is_aligned = (addr_lo[0] == 1'b0);
        3'd2:    addr_is_aligned = (addr_lo[1:0] == 2'b00);
        3'd3:    addr_is_aligned = (addr_lo[2:0] == 3'b000);
        default: addr_is_aligned = 1'b0;
      endcase
    end
  endfunction

  // Busy flags
  logic abs_busy_c;
  logic sba_busy_c;
  assign abs_busy_c = (abs_state_q != ABS_IDLE);
  assign sba_busy_c = (sba_state_q != SBA_IDLE);

  // Abstractauto trigger detection
  logic auto_trigger_c;
  logic [3:0] pb_idx_c;
  logic [1:0] data_idx_c;
  assign pb_idx_c   = dmi_addr7_c[3:0];
  assign data_idx_c = dmi_addr7_c[1:0];

  always_comb begin : comb_autoexec
    auto_trigger_c = 1'b0;
    if (dmactive_q && (dmi_is_rd_c || dmi_is_wr_c)) begin
      if ((dmi_addr7_c >= DMI_DATA0) && (dmi_addr7_c <= DMI_DATA3)) begin
        auto_trigger_c = abstractauto_q[{3'd0, data_idx_c}];
      end else if ((dmi_addr7_c >= DMI_PROGBUF0) && (dmi_addr7_c <= DMI_PROGBUF15)) begin
        auto_trigger_c = abstractauto_q[{1'b1, pb_idx_c}];
      end
    end
  end

  // Command to launch (either explicit DMI_COMMAND write or abstractauto)
  logic        launch_cmd_c;
  logic [31:0] launch_cmd_word_c;
  assign launch_cmd_c      = dmactive_q &&
                             ((dmi_is_wr_c && (dmi_addr7_c == DMI_COMMAND)) || auto_trigger_c);
  assign launch_cmd_word_c = (dmi_is_wr_c && (dmi_addr7_c == DMI_COMMAND)) ? dmi_req_data_i : last_cmd_q;

  // ------------------------------------------------ DMI Read Mux
  logic [31:0] dmi_rdata_c;
  logic [31:0] haltsum0_c;
  logic [31:0] hawindow_rd_c;

  always_comb begin : comb_dmi_read
    haltsum0_c    = 32'd0;
    hawindow_rd_c = 32'd0;
    for (int h = 0; h < NUM_HARTS; h = h + 1) begin
      haltsum0_c[h]    = hart_halted_i[h];
      hawindow_rd_c[h] = hawindow_q[h];
    end

    dmi_rdata_c = 32'd0;
    case (dmi_addr7_c)
      DMI_DATA0: dmi_rdata_c = data_q[0];
      DMI_DATA1: dmi_rdata_c = data_q[1];
      DMI_DATA2: dmi_rdata_c = data_q[2];
      DMI_DATA3: dmi_rdata_c = data_q[3];
      DMI_DMCONTROL: begin
        dmi_rdata_c = {
          haltreq_q,
          1'b0,
          hartreset_q,
          1'b0,
          1'b0,
          hasel_q,
          hartsel_q,
          10'd0,
          4'd0,
          ndmreset_q,
          dmactive_q
        };
      end
      DMI_DMSTATUS: begin
        dmi_rdata_c = {
          9'd0,
          1'b1,              // [22] impebreak
          2'd0,
          all_havereset_c,   // [19]
          any_havereset_c,   // [18]
          all_resumeack_c,   // [17]
          any_resumeack_c,   // [16]
          all_nonexistent_c, // [15]
          any_nonexistent_c, // [14]
          all_unavail_c,     // [13]
          any_unavail_c,     // [12]
          all_running_c,     // [11]
          any_running_c,     // [10]
          all_halted_c,      // [9]
          any_halted_c,      // [8]
          1'b1,              // [7] authenticated
          1'b0,              // [6] authbusy
          1'b1,              // [5] hasresethaltreq
          1'b0,              // [4] confstrptrvalid
          4'd2               // [3:0] version 0.13.2
        };
      end
      DMI_HARTINFO: begin
        // nscratch=2, dataaccess=0 (CSR), datasize=4, dataaddr=0x380
        dmi_rdata_c = {8'd0, 4'd2, 3'd0, 1'b0, 4'd4, 12'h380};
      end
      DMI_HAWINDOWSEL: dmi_rdata_c = 32'd0;
      DMI_HAWINDOW:    dmi_rdata_c = hawindow_rd_c;
      DMI_ABSTRACTCS: begin
        dmi_rdata_c = {
          3'd0,
          5'd16,             // [28:24] progbufsize = 16
          11'd0,
          abs_busy_c,        // [12] busy
          1'b0,
          cmderr_q,          // [10:8] cmderr
          4'd0,
          4'd4               // [3:0] datacount = 4
        };
      end
      DMI_COMMAND:      dmi_rdata_c = 32'd0;
      DMI_ABSTRACTAUTO: dmi_rdata_c = abstractauto_q;
      DMI_SBCS: begin
        dmi_rdata_c = {
          3'd1,              // [31:29] sbversion = 1
          6'd0,
          sbbusyerror_q,     // [22]
          sba_busy_c,        // [21]
          sbreadonaddr_q,    // [20]
          sbaccess_q,        // [19:17]
          sbautoincrement_q, // [16]
          sbreadondata_q,    // [15]
          sberror_q,         // [14:12]
          7'd64,             // [11:5] sbasize = 64
          5'b01111           // [4:0] 64/32/16/8-bit supported
        };
      end
      DMI_SBADDRESS0: dmi_rdata_c = sbaddr_q[31:0];
      DMI_SBADDRESS1: dmi_rdata_c = sbaddr_q[63:32];
      DMI_SBDATA0:    dmi_rdata_c = sbdata_q[31:0];
      DMI_SBDATA1:    dmi_rdata_c = sbdata_q[63:32];
      DMI_HALTSUM0:   dmi_rdata_c = haltsum0_c;
      default: begin
        if ((dmi_addr7_c >= DMI_PROGBUF0) && (dmi_addr7_c <= DMI_PROGBUF15)) begin
          dmi_rdata_c = progbuf_q[pb_idx_c];
        end
      end
    endcase
  end

  // Combinational SBA / Abstract-Mem shared master outputs
  logic        abs_uses_sba_c;
  logic [63:0] sba_wdata_shifted_c;
  logic [63:0] abs_wdata_shifted_c;

  assign abs_uses_sba_c      = (abs_state_q == ABS_MEM_REQ) || (abs_state_q == ABS_MEM_RSP);
  assign sba_wdata_shifted_c = sbdata_q << {sbaddr_q[2:0], 3'b000};
  assign abs_wdata_shifted_c = {data_q[1], data_q[0]} << {abs_mem_addr_q[2:0], 3'b000};

  assign sba_req_valid_o = (sba_state_q == SBA_REQ) || (abs_state_q == ABS_MEM_REQ);
  assign sba_req_we_o    = (abs_state_q == ABS_MEM_REQ) ? abs_write_q    : sba_is_write_q;
  assign sba_req_addr_o  = (abs_state_q == ABS_MEM_REQ) ? abs_mem_addr_q : sbaddr_q;
  assign sba_req_size_o  = (abs_state_q == ABS_MEM_REQ) ? abs_size_q     : sbaccess_q;
  assign sba_req_wstrb_o = (abs_state_q == ABS_MEM_REQ)
                           ? size_to_wstrb(abs_size_q, abs_mem_addr_q[2:0])
                           : size_to_wstrb(sbaccess_q, sbaddr_q[2:0]);
  assign sba_req_wdata_o = (abs_state_q == ABS_MEM_REQ) ? abs_wdata_shifted_c : sba_wdata_shifted_c;
  assign sba_rsp_ready_o = (sba_state_q == SBA_RSP) || (abs_state_q == ABS_MEM_RSP);

  // Shifted SBA / Abstract-Mem read extraction
  logic [63:0] sba_rdata_aligned_c;
  logic [63:0] abs_rdata_aligned_c;
  assign sba_rdata_aligned_c = sba_rsp_rdata_i >> {sbaddr_q[2:0], 3'b000};
  assign abs_rdata_aligned_c = sba_rsp_rdata_i >> {abs_mem_addr_q[2:0], 3'b000};

  // Abstract Register & Progbuf outputs
  assign abs_reg_req_valid_o = (abs_state_q == ABS_REG_REQ);
  assign abs_reg_hart_o      = abs_hart_q;
  assign abs_reg_write_o     = abs_write_q;
  assign abs_reg_size_o      = abs_size_q;
  assign abs_reg_addr_o      = abs_regno_q;
  assign abs_reg_wdata_o     = {data_q[1], data_q[0]};

  always_comb begin : comb_progbuf_exec
    progbuf_exec_req_o = '0;
    if (abs_state_q == ABS_PROGBUF) begin
      progbuf_exec_req_o[abs_hart_q] = 1'b1;
    end
  end

  // Combinational helpers for SBA / command launch validation
  logic [7:0]  cmd_type_c;
  logic        cmd_aamvirtual_c;
  logic [2:0]  cmd_size_c;
  logic        cmd_postinc_c;
  logic        cmd_postexec_c;
  logic        cmd_transfer_c;
  logic        cmd_write_c;
  logic [15:0] cmd_regno_c;
  logic        sel_hart_halted_c;
  logic [63:0] cmd_mem_addr_c;

  assign cmd_type_c       = launch_cmd_word_c[31:24];
  assign cmd_aamvirtual_c = launch_cmd_word_c[23];
  assign cmd_size_c       = launch_cmd_word_c[22:20];
  assign cmd_postinc_c    = launch_cmd_word_c[19];
  assign cmd_postexec_c   = launch_cmd_word_c[18];
  assign cmd_transfer_c   = launch_cmd_word_c[17];
  assign cmd_write_c      = launch_cmd_word_c[16];
  assign cmd_regno_c      = launch_cmd_word_c[15:0];
  assign cmd_mem_addr_c   = {data_q[3], data_q[2]};

  always_comb begin : comb_sel_hart_halted
    sel_hart_halted_c = 1'b0;
    for (int h = 0; h < NUM_HARTS; h = h + 1) begin
      if (hartsel_q == 10'(h)) begin
        sel_hart_halted_c = hart_halted_i[h];
      end
    end
  end

  // ------------------------------------------------ Sequential Logic
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_dm_state
    if (!rst_ni) begin
      dmactive_q        <= 1'b0;
      ndmreset_q        <= 1'b0;
      hasel_q           <= 1'b0;
      hartsel_q         <= 10'd0;
      haltreq_q         <= 1'b0;
      hartreset_q       <= 1'b0;
      hawindow_q        <= '0;
      resumereq_q       <= '0;
      resumeack_q       <= '0;
      havereset_q       <= '0;
      resethaltreq_q    <= '0;
      last_cmd_q        <= 32'd0;
      abstractauto_q    <= 32'd0;
      cmderr_q          <= 3'd0;
      abs_state_q       <= ABS_IDLE;
      abs_hart_q        <= '0;
      abs_write_q       <= 1'b0;
      abs_size_q        <= 3'd3;
      abs_regno_q       <= 16'd0;
      abs_postexec_q    <= 1'b0;
      abs_postinc_q     <= 1'b0;
      abs_mem_addr_q    <= 64'd0;
      sbbusyerror_q     <= 1'b0;
      sbreadonaddr_q    <= 1'b0;
      sbaccess_q        <= 3'd2;
      sbautoincrement_q <= 1'b0;
      sbreadondata_q    <= 1'b0;
      sberror_q         <= 3'd0;
      sbaddr_q          <= 64'd0;
      sbdata_q          <= 64'd0;
      sba_state_q       <= SBA_IDLE;
      sba_is_write_q    <= 1'b0;
      rsp_valid_q       <= 1'b0;
      rsp_data_q        <= 32'd0;
      rsp_op_q          <= 2'b00;
      for (int i = 0; i < 4; i = i + 1)  data_q[i]    <= 32'd0;
      for (int i = 0; i < 16; i = i + 1) progbuf_q[i] <= 32'h0010_0073;  // ebreak
    end else if (dmi_hardreset_i) begin
      dmactive_q        <= 1'b0;
      ndmreset_q        <= 1'b0;
      hasel_q           <= 1'b0;
      hartsel_q         <= 10'd0;
      haltreq_q         <= 1'b0;
      hartreset_q       <= 1'b0;
      hawindow_q        <= '0;
      resumereq_q       <= '0;
      resumeack_q       <= '0;
      havereset_q       <= '0;
      resethaltreq_q    <= '0;
      cmderr_q          <= 3'd0;
      abs_state_q       <= ABS_IDLE;
      sba_state_q       <= SBA_IDLE;
      sbbusyerror_q     <= 1'b0;
      sberror_q         <= 3'd0;
      rsp_valid_q       <= 1'b0;
    end else begin
      // DMI response channel progression
      if (rsp_valid_q && dmi_rsp_ready_i && !dmi_fire_c) begin
        rsp_valid_q <= 1'b0;
      end
      if (dmi_fire_c) begin
        rsp_valid_q <= 1'b1;
        rsp_data_q  <= dmi_is_rd_c ? dmi_rdata_c : 32'd0;
        rsp_op_q    <= 2'b00;
      end

      // Sticky havereset tracking per hart
      havereset_q <= havereset_q | hart_havereset_i;

      // Resume handshake tracking per hart
      for (int h = 0; h < NUM_HARTS; h = h + 1) begin
        if (hart_resumeack_i[h] || (resumereq_q[h] && hart_running_i[h])) begin
          resumereq_q[h] <= 1'b0;
          resumeack_q[h] <= 1'b1;
        end
      end

      if (!dmactive_q) begin
        // Hold DM internal state reset while dmactive == 0 (except dmcontrol.dmactive write)
        ndmreset_q        <= 1'b0;
        hasel_q           <= 1'b0;
        hartsel_q         <= 10'd0;
        haltreq_q         <= 1'b0;
        hartreset_q       <= 1'b0;
        hawindow_q        <= '0;
        resumereq_q       <= '0;
        resumeack_q       <= '0;
        resethaltreq_q    <= '0;
        cmderr_q          <= 3'd0;
        abs_state_q       <= ABS_IDLE;
        sba_state_q       <= SBA_IDLE;
        sbbusyerror_q     <= 1'b0;
        sberror_q         <= 3'd0;
        sbreadonaddr_q    <= 1'b0;
        sbaccess_q        <= 3'd2;
        sbautoincrement_q <= 1'b0;
        sbreadondata_q    <= 1'b0;
        abstractauto_q    <= 32'd0;

        if (dmi_is_wr_c && (dmi_addr7_c == DMI_DMCONTROL)) begin
          dmactive_q <= dmi_req_data_i[0];
        end
      end else begin
        // ------------------------------------------ Abstract Command FSM
        case (abs_state_q)
          ABS_REG_REQ: begin
            if (abs_reg_req_ready_i) begin
              abs_state_q <= ABS_REG_RSP;
            end
          end

          ABS_REG_RSP: begin
            if (abs_reg_rsp_valid_i) begin
              if (abs_reg_rsp_err_i) begin
                cmderr_q    <= 3'd3;  // Exception
                abs_state_q <= ABS_IDLE;
              end else begin
                if (!abs_write_q) begin
                  data_q[0] <= abs_reg_rsp_rdata_i[31:0];
                  if (abs_size_q == 3'd3) begin
                    data_q[1] <= abs_reg_rsp_rdata_i[63:32];
                  end
                end
                if (abs_postinc_q) begin
                  last_cmd_q[15:0] <= abs_regno_q + 16'd1;
                end
                abs_state_q <= abs_postexec_q ? ABS_PROGBUF : ABS_IDLE;
              end
            end
          end

          ABS_PROGBUF: begin
            if (progbuf_exec_done_i[abs_hart_q]) begin
              if (progbuf_exec_err_i[abs_hart_q]) begin
                cmderr_q <= 3'd3;
              end
              abs_state_q <= ABS_IDLE;
            end
          end

          ABS_MEM_REQ: begin
            if (sba_req_ready_i) begin
              abs_state_q <= ABS_MEM_RSP;
            end
          end

          ABS_MEM_RSP: begin
            if (sba_rsp_valid_i) begin
              if (sba_rsp_err_i) begin
                cmderr_q <= 3'd5;  // Bus error
              end else begin
                if (!abs_write_q) begin
                  case (abs_size_q)
                    3'd0: data_q[0] <= {24'd0, abs_rdata_aligned_c[7:0]};
                    3'd1: data_q[0] <= {16'd0, abs_rdata_aligned_c[15:0]};
                    3'd2: data_q[0] <= abs_rdata_aligned_c[31:0];
                    default: begin
                      data_q[0] <= abs_rdata_aligned_c[31:0];
                      data_q[1] <= abs_rdata_aligned_c[63:32];
                    end
                  endcase
                end
                if (abs_postinc_q) begin
                  {data_q[3], data_q[2]} <= abs_mem_addr_q + size_to_step(abs_size_q);
                end
              end
              abs_state_q <= ABS_IDLE;
            end
          end

          default: ;
        endcase

        // ------------------------------------------ SBA FSM
        case (sba_state_q)
          SBA_REQ: begin
            if (!abs_uses_sba_c && sba_req_ready_i) begin
              sba_state_q <= SBA_RSP;
            end
          end

          SBA_RSP: begin
            if (!abs_uses_sba_c && sba_rsp_valid_i) begin
              if (sba_rsp_err_i) begin
                sberror_q <= 3'd2;  // Bad address / bus fault
              end else begin
                if (!sba_is_write_q) begin
                  case (sbaccess_q)
                    3'd0:    sbdata_q <= {56'd0, sba_rdata_aligned_c[7:0]};
                    3'd1:    sbdata_q <= {48'd0, sba_rdata_aligned_c[15:0]};
                    3'd2:    sbdata_q <= {32'd0, sba_rdata_aligned_c[31:0]};
                    default: sbdata_q <= sba_rdata_aligned_c;
                  endcase
                end
                if (sbautoincrement_q) begin
                  sbaddr_q <= sbaddr_q + size_to_step(sbaccess_q);
                end
              end
              sba_state_q <= SBA_IDLE;
            end
          end

          default: ;
        endcase

        // ------------------------------------------ DMI Register Writes
        if (dmi_is_wr_c) begin
          case (dmi_addr7_c)
            DMI_DATA0, DMI_DATA1, DMI_DATA2, DMI_DATA3: begin
              if (abs_busy_c) begin
                if (cmderr_q == 3'd0) cmderr_q <= 3'd1;
              end else begin
                data_q[data_idx_c] <= dmi_req_data_i;
              end
            end

            DMI_DMCONTROL: begin
              dmactive_q  <= dmi_req_data_i[0];
              ndmreset_q  <= dmi_req_data_i[1];
              hasel_q     <= dmi_req_data_i[26];
              hartsel_q   <= dmi_req_data_i[25:16];
              haltreq_q   <= dmi_req_data_i[31];
              hartreset_q <= dmi_req_data_i[29];

              if (dmi_req_data_i[28]) begin
                havereset_q <= havereset_q & ~wr_sel_mask_c;
              end
              if (dmi_req_data_i[3]) begin
                resethaltreq_q <= resethaltreq_q | wr_sel_mask_c;
              end else if (dmi_req_data_i[2]) begin
                resethaltreq_q <= resethaltreq_q & ~wr_sel_mask_c;
              end
              // Resume takes effect when resumereq=1 and haltreq=0
              if (dmi_req_data_i[30] && !dmi_req_data_i[31]) begin
                resumereq_q <= resumereq_q | wr_sel_mask_c;
                resumeack_q <= resumeack_q & ~wr_sel_mask_c;
              end
            end

            DMI_HAWINDOW: begin
              hawindow_q <= dmi_req_data_i[NUM_HARTS-1:0];
            end

            DMI_ABSTRACTCS: begin
              if (abs_busy_c) begin
                if (cmderr_q == 3'd0) cmderr_q <= 3'd1;
              end else begin
                cmderr_q <= cmderr_q & ~dmi_req_data_i[10:8];
              end
            end

            DMI_ABSTRACTAUTO: begin
              if (abs_busy_c) begin
                if (cmderr_q == 3'd0) cmderr_q <= 3'd1;
              end else begin
                abstractauto_q <= {dmi_req_data_i[31:16], 12'd0, dmi_req_data_i[3:0]};
              end
            end

            DMI_SBCS: begin
              if (dmi_req_data_i[22]) sbbusyerror_q <= 1'b0;
              sberror_q         <= sberror_q & ~dmi_req_data_i[14:12];
              sbreadonaddr_q    <= dmi_req_data_i[20];
              sbaccess_q        <= dmi_req_data_i[19:17];
              sbautoincrement_q <= dmi_req_data_i[16];
              sbreadondata_q    <= dmi_req_data_i[15];
            end

            DMI_SBADDRESS0: begin
              if (sba_busy_c) begin
                sbbusyerror_q <= 1'b1;
              end else begin
                sbaddr_q[31:0] <= dmi_req_data_i;
                if (sbreadonaddr_q && (sberror_q == 3'd0) && !sbbusyerror_q) begin
                  if (sbaccess_q > 3'd3) begin
                    sberror_q <= 3'd4;  // Unsupported size
                  end else if (!addr_is_aligned(sbaccess_q, dmi_req_data_i[2:0])) begin
                    sberror_q <= 3'd3;  // Alignment error
                  end else begin
                    sba_is_write_q <= 1'b0;
                    sba_state_q    <= SBA_REQ;
                  end
                end
              end
            end

            DMI_SBADDRESS1: begin
              if (sba_busy_c) begin
                sbbusyerror_q <= 1'b1;
              end else begin
                sbaddr_q[63:32] <= dmi_req_data_i;
              end
            end

            DMI_SBDATA0: begin
              if (sba_busy_c) begin
                sbbusyerror_q <= 1'b1;
              end else begin
                sbdata_q[31:0] <= dmi_req_data_i;
                if ((sberror_q == 3'd0) && !sbbusyerror_q) begin
                  if (sbaccess_q > 3'd3) begin
                    sberror_q <= 3'd4;
                  end else if (!addr_is_aligned(sbaccess_q, sbaddr_q[2:0])) begin
                    sberror_q <= 3'd3;
                  end else begin
                    sba_is_write_q <= 1'b1;
                    sba_state_q    <= SBA_REQ;
                  end
                end
              end
            end

            DMI_SBDATA1: begin
              if (sba_busy_c) begin
                sbbusyerror_q <= 1'b1;
              end else begin
                sbdata_q[63:32] <= dmi_req_data_i;
              end
            end

            default: begin
              if ((dmi_addr7_c >= DMI_PROGBUF0) && (dmi_addr7_c <= DMI_PROGBUF15)) begin
                if (abs_busy_c) begin
                  if (cmderr_q == 3'd0) cmderr_q <= 3'd1;
                end else begin
                  progbuf_q[pb_idx_c] <= dmi_req_data_i;
                end
              end
            end
          endcase
        end

        // SBA read-on-data trigger (on DMI read of sbdata0)
        if (dmi_is_rd_c && (dmi_addr7_c == DMI_SBDATA0)) begin
          if (sba_busy_c) begin
            sbbusyerror_q <= 1'b1;
          end else if (sbreadondata_q && (sberror_q == 3'd0) && !sbbusyerror_q) begin
            if (sbaccess_q > 3'd3) begin
              sberror_q <= 3'd4;
            end else if (!addr_is_aligned(sbaccess_q, sbaddr_q[2:0])) begin
              sberror_q <= 3'd3;
            end else begin
              sba_is_write_q <= 1'b0;
              sba_state_q    <= SBA_REQ;
            end
          end
        end

        // ------------------------------------------ Abstract Command Launch
        if (launch_cmd_c) begin
          if (abs_busy_c) begin
            if (cmderr_q == 3'd0) cmderr_q <= 3'd1;  // Busy
          end else if (cmderr_q == 3'd0) begin
            if (dmi_is_wr_c && (dmi_addr7_c == DMI_COMMAND)) begin
              last_cmd_q <= dmi_req_data_i;
            end
            if (cmd_type_c == 8'h00) begin
              // Access Register
              if (!sel_single_exists_c || !sel_hart_halted_c) begin
                cmderr_q <= 3'd4;  // Halt/Resume error
              end else if ((cmd_size_c != 3'd2) && (cmd_size_c != 3'd3)) begin
                cmderr_q <= 3'd2;  // Unsupported size
              end else begin
                abs_hart_q     <= hartsel_q[HART_W-1:0];
                abs_write_q    <= cmd_write_c;
                abs_size_q     <= cmd_size_c;
                abs_regno_q    <= cmd_regno_c;
                abs_postexec_q <= cmd_postexec_c;
                abs_postinc_q  <= cmd_postinc_c;
                if (cmd_transfer_c) begin
                  abs_state_q <= ABS_REG_REQ;
                end else if (cmd_postexec_c) begin
                  abs_state_q <= ABS_PROGBUF;
                end
              end
            end else if (cmd_type_c == 8'h02) begin
              // Access Memory (addr = {data3, data2}, data = {data1, data0})
              if (cmd_aamvirtual_c || (cmd_size_c > 3'd3)) begin
                cmderr_q <= 3'd2;
              end else if (sba_busy_c) begin
                cmderr_q <= 3'd1;
              end else if (!addr_is_aligned(cmd_size_c, cmd_mem_addr_c[2:0])) begin
                cmderr_q <= 3'd5;
              end else begin
                abs_write_q    <= cmd_write_c;
                abs_size_q     <= cmd_size_c;
                abs_postinc_q  <= cmd_postinc_c;
                abs_mem_addr_q <= cmd_mem_addr_c;
                abs_state_q    <= ABS_MEM_REQ;
              end
            end else begin
              cmderr_q <= 3'd2;  // Not supported
            end
          end
        end
      end
    end
  end

endmodule : mosaic_debug_dm

`default_nettype wire
`endif // MOSAIC_DEBUG_DM_SV_
