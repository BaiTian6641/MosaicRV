// SPDX-License-Identifier: Apache-2.0
// pio_core.sv - HyperPIO-TT v2.1 Multi-SM Programmable-IO Core
//
// Configured for Tiny Tapeout IHP 130nm SG13CMOS5L (`8x4` slot, 3-layer Metal2-Metal4 routing):
//   NUM_SM=3, PIO_PINS=16, IMEM_DEPTH=64, DMEM_WORDS=256, FIFO_DEPTH=4, HYPER_V2_EN=1.
//   Instantiates 3 independent architectural SM state engines (`pio_sm_state` + dual FIFOs + CSRs)
//   feeding a single unified combinational 24-bit execution datapath (`u_exec`) & 64x24b IMEM read
//   tree under strict fixed-priority time-slot arbitration (`SM0 > SM1 > SM2`):
//     - SM0 always holds priority 0 (`sm_exec_gnt[0] = 1'b1` unconditionally -> mathematically
//       zero execution jitter under arbitrary SM1/SM2 activity).
//     - Local `[delay]` countdown, fractional clock-divider phase steps, and stalled FIFO-wait
//       cycles execute autonomously inside each `pio_sm_state` with `0%` `u_exec`/`IMEM` occupancy,
//       allowing concurrent multi-SM protocols (e.g. Full-Duplex UART TX+RX, USB-LS TX+RX) to
//       interleave seamlessly while keeping total placed cells < 28,000 for 0-DRC 3-layer routing.

module pio_core
  import bus_pkg::*;
#(
  parameter int unsigned NUM_SM           = 3,
  parameter int unsigned PIO_PINS         = 16,
  parameter int unsigned IMEM_DEPTH       = 64,
  parameter bit          HYPER_V2_EN      = 1'b1,
  parameter int unsigned DMEM_WORDS       = 256,
  parameter int unsigned FIFO_DEPTH       = 4,
  parameter bit          DBG_MUX_EN       = 1'b0,
  parameter bit          IMEM_RD_EN       = 1'b0,
  parameter bit          CFG_SHADOW_RD_EN = 1'b0
) (
  input  logic                      clk_i,
  input  logic                      rst_ni,

  input  csr_req_t                  csr_req_i,
  output csr_rsp_t                  csr_rsp_o,

  input  logic [PIO_PINS-1:0]       pio_i,
  output logic [PIO_PINS-1:0]       pio_o,
  output logic [PIO_PINS-1:0]       pio_oe_o,
  output logic [PIO_PINS-1:0]       pio_pull_en_o,
  output logic [PIO_PINS-1:0]       pio_pull_up_o,

  output logic [NUM_SM-1:0]         dma_tx_req_o,
  output logic [NUM_SM-1:0]         dma_rx_req_o,
  output logic [1:0]                irq_o,

  input  logic                      dft_cg_en_i,
  input  logic [7:0]                ext_evt_i,
  output logic [7:0]                ext_evt_o,
  output logic                      aux_tick_en_o,
  output logic                      sm0_tick_o,

  input  logic [NUM_SM-1:0]         ext_tx_push_i,
  input  logic [NUM_SM-1:0][31:0]   ext_tx_wdata_i,
  output logic [NUM_SM-1:0]         ext_tx_full_o,
  input  logic [NUM_SM-1:0]         ext_rx_pop_i,
  output logic [NUM_SM-1:0][31:0]   ext_rx_rdata_o,
  output logic [NUM_SM-1:0]         ext_rx_empty_o,
  output logic [PIO_PINS-1:0]       pin_conflict_o
);

  localparam int unsigned ABITS   = (IMEM_DEPTH <= 2) ? 1 : $clog2(IMEM_DEPTH);
  localparam int unsigned DMEM_AW = (DMEM_WORDS <= 2) ? 1 : $clog2(DMEM_WORDS);
  localparam int unsigned FPTR_W  = (FIFO_DEPTH <= 2) ? 1 : $clog2(FIFO_DEPTH);
  localparam int unsigned FLVL_W  = $clog2(FIFO_DEPTH + 1);
  localparam logic [31:0] PIN_VALID_MASK =
    (PIO_PINS >= 32) ? 32'hFFFF_FFFF : ((32'd1 << PIO_PINS) - 32'd1);
  localparam logic [31:0] INT_VALID_MASK = 32'h0707_07FF;

  // ------------------------------------------------------------------ helpers
  function automatic logic [7:0] core_rev8(input logic [7:0] b);
    return {b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]};
  endfunction

  function automatic logic [31:0] merge(input logic [31:0] old_v, input logic [31:0] new_v, input logic [3:0] strb);
    return {
      strb[3] ? new_v[31:24] : old_v[31:24],
      strb[2] ? new_v[23:16] : old_v[23:16],
      strb[1] ? new_v[15:8]  : old_v[15:8],
      strb[0] ? new_v[7:0]   : old_v[7:0]
    };
  endfunction

  function automatic logic [31:0] rev32(input logic [31:0] v);
    return {core_rev8(v[7:0]), core_rev8(v[15:8]), core_rev8(v[23:16]), core_rev8(v[31:24])};
  endfunction

  function automatic logic [31:0] bswap32(input logic [31:0] v);
    return {v[7:0], v[15:8], v[23:16], v[31:24]};
  endfunction

  // ---- Shared Single-Instance Heavy Coprocessor Helpers (CRC-8bit + BITOP) ----
  function automatic logic [3:0] cop_popcnt8(input logic [7:0] b);
    logic [1:0] p0, p1, p2, p3;
    p0 = {b[1] & b[0], b[1] ^ b[0]};
    p1 = {b[3] & b[2], b[3] ^ b[2]};
    p2 = {b[5] & b[4], b[5] ^ b[4]};
    p3 = {b[7] & b[6], b[7] ^ b[6]};
    return ({2'd0, p0} + {2'd0, p1}) + ({2'd0, p2} + {2'd0, p3});
  endfunction

  function automatic logic [31:0] cop_popcnt32(input logic [31:0] v);
    logic [4:0] lo, hi;
    lo = {1'b0, cop_popcnt8(v[7:0])}   + {1'b0, cop_popcnt8(v[15:8])};
    hi = {1'b0, cop_popcnt8(v[23:16])} + {1'b0, cop_popcnt8(v[31:24])};
    return {26'd0, ({1'b0, lo} + {1'b0, hi})};
  endfunction

  function automatic logic [31:0] cop_clz32(input logic [31:0] v);
    logic [5:0]  c;
    logic [15:1] v16_hi;
    logic [7:1]  v8_hi;
    logic [3:1]  v4_hi;
    logic        v2_hi;
    c[5]   = 1'b0;
    c[4]   = (v[31:16] == 16'd0);
    v16_hi = c[4] ? v[15:1] : v[31:17];
    c[3]   = (v16_hi[15:8] == 8'd0);
    v8_hi  = c[3] ? v16_hi[7:1] : v16_hi[15:9];
    c[2]   = (v8_hi[7:4] == 4'd0);
    v4_hi  = c[2] ? v8_hi[3:1] : v8_hi[7:5];
    c[1]   = (v4_hi[3:2] == 2'd0);
    v2_hi  = c[1] ? v4_hi[1] : v4_hi[3];
    c[0]   = ~v2_hi;
    return (v == 32'd0) ? 32'd32 : {26'd0, c};
  endfunction

  function automatic logic [31:0] cop_rev8_bytes(input logic [31:0] v);
    return {core_rev8(v[31:24]), core_rev8(v[23:16]), core_rev8(v[15:8]), core_rev8(v[7:0])};
  endfunction

  function automatic logic [31:0] cop_gray2bin32(input logic [31:0] g);
    logic [31:0] b;
    b = g ^ (g >> 1);
    b = b ^ (b >> 2);
    b = b ^ (b >> 4);
    b = b ^ (b >> 8);
    b = b ^ (b >> 16);
    return b;
  endfunction

  function automatic logic [31:0] cop_crc_step1(
    input logic [31:0] c,
    input logic        bit_in,
    input logic [2:0]  poly_sel
  );
    logic fb;
    unique case (poly_sel)
      3'd0: begin fb = c[0]  ^ bit_in; return {27'd0, ({1'b0, c[4:1]}  ^ ({5{fb}}  & 5'h14))};       end
      3'd1: begin fb = c[6]  ^ bit_in; return {25'd0, ({c[5:0], 1'b0}  ^ ({7{fb}}  & 7'h09))};       end
      3'd2: begin fb = c[0]  ^ bit_in; return {24'd0, ({1'b0, c[7:1]}  ^ ({8{fb}}  & 8'h8C))};       end
      3'd3: begin fb = c[15] ^ bit_in; return {16'd0, ({c[14:0], 1'b0} ^ ({16{fb}} & 16'h1021))};    end
      3'd4: begin fb = c[0]  ^ bit_in; return ({1'b0, c[31:1]}         ^ ({32{fb}} & 32'hEDB8_8320));end
      3'd5: begin fb = c[0]  ^ bit_in; return {16'd0, ({1'b0, c[15:1]} ^ ({16{fb}} & 16'hA001))};    end
      3'd6: begin fb = c[14] ^ bit_in; return {17'd0, ({c[13:0], 1'b0} ^ ({15{fb}} & 15'h4599))};    end
      default: begin fb = c[7] ^ bit_in; return {24'd0, ({c[6:0], 1'b0} ^ ({8{fb}} & 8'h1D))};       end
    endcase
  endfunction

  function automatic logic [31:0] cop_crc_step2(input logic [31:0] c, input logic [1:0] b2, input logic [2:0] ps);
    return cop_crc_step1(cop_crc_step1(c, b2[0], ps), b2[1], ps);
  endfunction

  function automatic logic [31:0] cop_crc_step4(input logic [31:0] c, input logic [3:0] b4, input logic [2:0] ps);
    return cop_crc_step2(cop_crc_step2(c, b4[1:0], ps), b4[3:2], ps);
  endfunction

  function automatic logic [31:0] cop_crc_step8_ord(input logic [31:0] c, input logic [7:0] b8, input logic [2:0] ps);
    return cop_crc_step4(cop_crc_step4(c, b8[3:0], ps), b8[7:4], ps);
  endfunction

  function automatic logic [31:0] cop_crc_step8(input logic [31:0] c, input logic [7:0] byte_in, input logic [2:0] ps);
    logic [7:0] rev_b;
    rev_b = core_rev8(byte_in);
    unique case (ps)
      3'd0:    return cop_crc_step8_ord(c, byte_in, 3'd0);
      3'd1:    return cop_crc_step8_ord(c, rev_b,   3'd1);
      3'd2:    return cop_crc_step8_ord(c, byte_in, 3'd2);
      3'd3:    return cop_crc_step8_ord(c, rev_b,   3'd3);
      3'd4:    return cop_crc_step8_ord(c, byte_in, 3'd4);
      3'd5:    return cop_crc_step8_ord(c, byte_in, 3'd5);
      3'd6:    return cop_crc_step8_ord(c, rev_b,   3'd6);
      default: return cop_crc_step8_ord(c, rev_b,   3'd7);
    endcase
  endfunction

  // ------------------------------------------------------------------ CSR decode
  localparam logic [11:0] A_SM_EN = 12'h000, A_SM_RESTART = 12'h004, A_CLK_RESTART = 12'h008, A_SM_START = 12'h00C,
                          A_FSTAT = 12'h010, A_FDEBUG = 12'h014, A_INT_RAW = 12'h018, A_INT_EN0 = 12'h01C,
                          A_INT_EN1 = 12'h020, A_INT_FORCE0 = 12'h024, A_INT_FORCE1 = 12'h028,
                          A_INT_STAT0 = 12'h02C, A_INT_STAT1 = 12'h030, A_IRQ_FLAGS = 12'h034,
                          A_IRQ_SET = 12'h038, A_FDEBUG2 = 12'h03C, A_SYNC_BYPASS = 12'h040,
                          A_LOOPBACK = 12'h044, A_CONFLICT = 12'h048, A_PIN_IN = 12'h04C, A_PIN_OUT = 12'h050,
                          A_PIN_OE = 12'h054, A_PULL_EN = 12'h058, A_PULL_UP = 12'h05C, A_ID = 12'h060,
                          A_CONFIG = 12'h064, A_CYCLES = 12'h068, A_DBG_SEL = 12'h06C, A_DBG_DATA = 12'h070,
                          A_V2_CAP = 12'h074, A_V2_CTRL = 12'h078, A_V2_STAT = 12'h07C;

  wire        req_v   = csr_req_i.valid;
  wire        req_wr  = csr_req_i.valid && csr_req_i.write;
  wire        req_rd  = csr_req_i.valid && !csr_req_i.write;
  wire [11:0] a12     = csr_req_i.addr[11:0];
  wire [31:0] wd      = csr_req_i.wdata;
  wire [3:0]  ws      = csr_req_i.wstrb;

  wire        sel_glob   = (a12 < 12'h100);
  wire        sel_smr    = (a12 >= 12'h100) && (a12 < 12'h300);
  wire        sel_smv2   = HYPER_V2_EN && (a12 >= 12'h300) && (a12 < 12'h400);
  wire        sel_imem   = (a12[11:10] == 2'b01);
  wire        sel_dmem   = HYPER_V2_EN && (a12[11:10] == 2'b10);
  wire [11:0] sm_off     = a12 - 12'h100;
  wire [2:0]  sm_sel     = sm_off[8:6];
  wire [3:0]  sm_reg     = sm_off[5:2];
  wire        sm_ok      = sel_smr && (int'(sm_sel) < NUM_SM);
  wire [2:0]  smv2_sel   = a12[7:5];
  wire [2:0]  smv2_reg   = a12[4:2];
  wire        smv2_ok    = sel_smv2 && (int'(smv2_sel) < NUM_SM);
  wire [7:0]  imem_wi    = csr_req_i.addr[9:2];
  wire        imem_ok    = sel_imem && (int'(imem_wi) < IMEM_DEPTH);
  wire [7:0]  dmem_wi    = csr_req_i.addr[9:2];
  wire        dmem_ok    = sel_dmem && (int'(dmem_wi) < DMEM_WORDS);

  wire _unused_addr_hi = &{1'b0, csr_req_i.addr[31:12]};

  localparam int unsigned R_CLKDIV = 0, R_WRAP = 1, R_SHIFT = 2, R_PINCTRL = 3, R_INCTRL = 4, R_PINMASK = 5,
                          R_TXF = 6, R_RXF = 7, R_TXFB = 8, R_TXFH = 9, R_INSTR = 10, R_STATUS = 11,
                          R_CYCLES = 12, R_STALLS = 13, R_FTHR = 14, R_FIFOCTL = 15;

  // ------------------------------------------------------------------ instruction memory (single-read-port DFF array)
  logic [23:0] imem_q [IMEM_DEPTH];
  wire imem_we = req_wr && imem_ok;

  always_ff @(posedge clk_i) begin
    if (imem_we) begin
      for (int b = 0; b < 3; b++)
        if (ws[b]) imem_q[imem_wi[ABITS-1:0]][8*b +: 8] <= wd[8*b +: 8];
    end
  end

  function automatic logic [16:0] pack_int17(input logic [31:0] w);
    if (&{1'b0, w[31:27], w[23:19], w[15:11]}) begin end
    return {w[26:24], w[18:16], w[10:0]};
  endfunction

  function automatic logic [31:0] unpack_int17(input logic [16:0] p);
    return {5'd0, p[16:14], 5'd0, p[13:11], 5'd0, p[10:0]};
  endfunction

  function automatic logic [23:0] pack_inctrl24(input logic [31:0] w);
    if (&{1'b0, w[25:23], w[15:11]}) begin end
    return {w[31:26], w[22:16], w[10:0]};
  endfunction

  function automatic logic [31:0] unpack_inctrl24(input logic [23:0] p);
    return {p[23:18], 3'd0, p[17:11], 5'd0, p[10:0]};
  endfunction

  // ------------------------------------------------------------------ global state
  logic [NUM_SM-1:0]   sm_en_q;
  logic [7:0]          irq_flags_q;
  logic [16:0]         int_en_q [2];
  logic [16:0]         int_force_q [2];
  logic [PIO_PINS-1:0] sync_bypass_q, loopback_q, conflict_q, pull_en_q;
  logic [19:0]         cyc_q;
  logic [7:0]          dbg_sm_q;

  logic                v2_isa_en_q;
  logic                icg_en_q;
  logic                aux_tick_en_q;
  logic [7:0]          ext_evt_en_q;
  logic [NUM_SM-1:0]   sm_brk_hit;
  logic [NUM_SM-1:0]   sm_icg_gated;
  logic [NUM_SM-1:0]   sm_tick_vec;

  assign aux_tick_en_o = aux_tick_en_q;
  assign sm0_tick_o    = sm_tick_vec[0];

  logic [NUM_SM-1:0]   rxdrop_q, txunder_q, rxstall_q, txstall_q, txover_q, rxunder_q;
  logic [NUM_SM-1:0]   ev_rxdrop, ev_txunder, ev_rxstall, ev_txstall, ev_txover, ev_rxunder;

  // global pulse decode
  logic [NUM_SM-1:0] g_restart, g_clkrestart, g_step_pulse;
  logic [7:0] cpu_irq_set, cpu_irq_clr;
  always_comb begin
    g_restart = '0; g_clkrestart = '0; g_step_pulse = '0; cpu_irq_set = '0; cpu_irq_clr = '0;
    if (req_wr && sel_glob) begin
      unique case (a12)
        A_SM_RESTART:  g_restart    = NUM_SM'(wd[7:0]);
        A_CLK_RESTART: g_clkrestart = NUM_SM'(wd[7:0]);
        A_SM_START:    g_restart    = NUM_SM'(wd[7:0]);
        A_IRQ_FLAGS:   cpu_irq_clr  = wd[7:0];
        A_IRQ_SET:     cpu_irq_set  = wd[7:0];
        A_V2_CTRL:     if (HYPER_V2_EN && ws[1]) g_step_pulse = NUM_SM'(wd[15:8]);
        default: ;
      endcase
    end
  end

  // ------------------------------------------------------------------ 2-FF pad synchronisers
  logic [PIO_PINS-1:0] sync2_w;
  tech_cdc_sync #(
    .STAGES (2),
    .WIDTH  (PIO_PINS)
  ) u_pad_sync (
    .clk_i  (clk_i),
    .rst_ni (rst_ni),
    .d_i    (pio_i),
    .q_o    (sync2_w)
  );

  logic [31:0]         pin_in32;
  logic [PIO_PINS-1:0] pad_o_w, pad_oe_w, conflict_hit;
  logic [31:0]         sm_lvl [NUM_SM];
  logic [31:0]         sm_oe  [NUM_SM];
  logic [31:0]         sm_permit [NUM_SM];

  always_comb begin
    for (int p = 0; p < PIO_PINS; p++) begin
      logic drv, val, multi;
      drv = 1'b0; val = 1'b0; multi = 1'b0;
      for (int s = 0; s < NUM_SM; s++) begin
        if (sm_oe[s][p] && sm_permit[s][p]) begin
          if (drv) multi = 1'b1;
          drv = 1'b1;
          val = sm_lvl[s][p];
        end
      end
      pad_oe_w[p]     = drv;
      pad_o_w[p]      = val;
      conflict_hit[p] = multi;
    end
  end

  always_comb begin
    pin_in32 = '0;
    for (int p = 0; p < PIO_PINS; p++) begin
      logic base;
      base = sync_bypass_q[p] ? pio_i[p] : sync2_w[p];
      pin_in32[p] = loopback_q[p] ? pad_o_w[p] : base;
    end
  end

  assign pio_o         = pad_o_w;
  assign pio_oe_o      = pad_oe_w;
  assign pio_pull_en_o = pull_en_q;
  assign pio_pull_up_o = '0;
  assign ext_evt_o     = irq_flags_q;

  // ------------------------------------------------------------------ Unified Single Execution Lane Signals
  logic [7:0]              ex_irq_set, ex_irq_clr, ex_irq_tgl;
  logic [31:0]             ex_src_a_data;
  logic                    ex_cop_req, ex_cop_is_crc8;
  logic [2:0]              ex_cop_op;
  logic [31:0]             ex_cop_in, ex_cop_x, ex_cop_y;
  logic [7:0]              ex_cop_aux;
  logic [31:0]             shared_cop_res;

  logic                    ex_dmem_req, ex_dmem_we, ex_dmem_gnt;
  logic [7:0]              ex_dmem_addr;
  logic [NUM_SM-1:0][31:0] sm_dmem_rdata;

  logic                    ex_xfer_req, ex_xfer_gnt;
  logic [2:0]              ex_xfer_dst;
  logic [NUM_SM-1:0]       xfer_tx_push;
  logic [31:0]             shared_xfer_wdata;
  logic [NUM_SM-1:0]       sm_cpu_wr_vec;

  logic [NUM_SM-1:0]       sm_fast_active, sm_want_exec, sm_exec_gnt, sm_do_exec;
  logic [2:0]              exec_owner;

  // ------------------------------------------------------------------ IRQ flags (+ External Events)
  wire [7:0] f_set = cpu_irq_set | (HYPER_V2_EN ? (ext_evt_i & ext_evt_en_q) : 8'd0) | ex_irq_set;
  wire [7:0] f_clr = cpu_irq_clr | ex_irq_clr;
  wire [7:0] f_tgl = ex_irq_tgl;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) irq_flags_q <= '0;
    else begin
      for (int i = 0; i < 8; i++) begin
        if (f_set[i])      irq_flags_q[i] <= 1'b1;
        else if (f_clr[i]) irq_flags_q[i] <= 1'b0;
        else if (f_tgl[i]) irq_flags_q[i] <= ~irq_flags_q[i];
      end
    end
  end

  // ------------------------------------------------------------------ Direct Coprocessor (1:1 with u_exec, 0 muxes)
  always_comb begin
    logic [31:0] bitop_res;
    logic [32:0] diff_xy;

    diff_xy = {1'b0, ex_cop_x} - {1'b0, ex_cop_y};

    unique case (ex_cop_op)
      3'd0:    bitop_res = cop_popcnt32(ex_cop_in);
      3'd1,
      3'd2:    bitop_res = cop_clz32(ex_cop_op[1] ? rev32(ex_cop_in) : ex_cop_in);
      3'd3:    bitop_res = {31'd0, (^ex_cop_in)};
      3'd4:    bitop_res = cop_rev8_bytes(ex_cop_in);
      3'd5:    bitop_res = ex_cop_in ^ (ex_cop_in >> 1);
      3'd6:    bitop_res = cop_gray2bin32(ex_cop_in);
      default: bitop_res = diff_xy[32] ? (32'd0 - diff_xy[31:0]) : diff_xy[31:0];
    endcase

    shared_cop_res = ex_cop_is_crc8 ? cop_crc_step8(ex_cop_in, ex_cop_aux, ex_cop_op) : bitop_res;
  end
  wire _unused_cop_req = ex_cop_req;

  // ------------------------------------------------------------------ Shared Dual-Macro IHP Hard SRAM DMEM
  logic        csr_dmem_rd_q;
  logic [31:0] dmem_sram_rdata;

  if (HYPER_V2_EN) begin : g_dmem
    logic               dmem_en, dmem_we_s;
    logic [3:0]         dmem_wstrb_s;
    logic [DMEM_AW-1:0] dmem_addr_s;
    logic [31:0]        dmem_wdata_s;
    logic [NUM_SM-1:0]  sm_dmem_rd_gnt_c;
    logic [NUM_SM-1:0]  dmem_rd_gnt_d_q;
    logic [31:0]        dmem_hold_q;
    logic               csr_takes_dmem;

    always_comb begin
      dmem_en          = 1'b0;
      dmem_we_s        = 1'b0;
      dmem_wstrb_s     = 4'h0;
      dmem_addr_s      = '0;
      dmem_wdata_s     = 32'd0;
      ex_dmem_gnt      = 1'b0;
      sm_dmem_rd_gnt_c = '0;
      csr_takes_dmem   = dmem_ok && (req_wr || (req_rd && !csr_dmem_rd_q));

      if (csr_takes_dmem) begin
        dmem_en      = 1'b1;
        dmem_we_s    = req_wr;
        dmem_wstrb_s = ws;
        dmem_addr_s  = dmem_wi[DMEM_AW-1:0];
        dmem_wdata_s = wd;
      end else if (ex_dmem_req) begin
        ex_dmem_gnt  = 1'b1;
        dmem_en      = 1'b1;
        dmem_we_s    = ex_dmem_we;
        dmem_wstrb_s = 4'hF;
        dmem_addr_s  = ex_dmem_addr[DMEM_AW-1:0];
        dmem_wdata_s = ex_src_a_data;
      end
      for (int s = 0; s < NUM_SM; s++) begin
        if (!csr_takes_dmem && ex_dmem_req && (exec_owner == 3'(s))) begin
          sm_dmem_rd_gnt_c[s] = !ex_dmem_we;
        end
      end
    end

    tech_sram_sp_portable #(
      .DEPTH (DMEM_WORDS)
    ) u_dmem (
      .clk_i   (clk_i),
      .en_i    (dmem_en),
      .we_i    (dmem_we_s),
      .wstrb_i (dmem_wstrb_s),
      .addr_i  (dmem_addr_s),
      .wdata_i (dmem_wdata_s),
      .rdata_o (dmem_sram_rdata)
    );

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        csr_dmem_rd_q   <= 1'b0;
        dmem_rd_gnt_d_q <= '0;
        dmem_hold_q     <= 32'd0;
      end else begin
        csr_dmem_rd_q   <= (dmem_ok && req_rd && !csr_dmem_rd_q);
        dmem_rd_gnt_d_q <= sm_dmem_rd_gnt_c;
        if (|dmem_rd_gnt_d_q) dmem_hold_q <= dmem_sram_rdata;
      end
    end

    for (genvar s = 0; s < NUM_SM; s++) begin : g_dmem_rd
      assign sm_dmem_rdata[s] = dmem_rd_gnt_d_q[s] ? dmem_sram_rdata : dmem_hold_q;
    end
  end else begin : g_no_dmem
    assign ex_dmem_gnt     = 1'b0;
    assign sm_dmem_rdata   = '0;
    assign csr_dmem_rd_q   = 1'b0;
    assign dmem_sram_rdata = 32'd0;
  end

  // ------------------------------------------------------------------ per-SM blocks & interface arrays
  logic [NUM_SM-1:0][19:0]         arr_clkdiv;
  logic [NUM_SM-1:0][23:0]         arr_wrap;
  logic [NUM_SM-1:0][19:0]         arr_shift;
  logic [NUM_SM-1:0][29:0]         arr_pinctrl;
  logic [NUM_SM-1:0][31:0]         arr_inctrl;
  logic [NUM_SM-1:0][PIO_PINS-1:0] arr_pinmask;
  logic [NUM_SM-1:0][31:0]         arr_fr_rdata;
  logic [NUM_SM-1:0]               arr_rxf_zero;
  logic [NUM_SM-1:0][24:0]         arr_inj;
  logic [NUM_SM-1:0][28:0]         arr_status;
  logic [NUM_SM-1:0][7:0]          arr_cycles;
  logic [NUM_SM-1:0][7:0]          arr_stalls;
  logic [NUM_SM-1:0][12:0]         arr_fthr;
  logic [NUM_SM-1:0][15:0]         arr_v2_cfg;
  logic [NUM_SM-1:0][16:0]         arr_crc_init;
  logic [NUM_SM-1:0][16:0]         arr_crc_xor;
  logic [NUM_SM-1:0][31:0]         arr_crc_val;
  logic [NUM_SM-1:0][3:0]          arr_v2_stat;
  logic [NUM_SM-1:0] sm_tx_full, sm_tx_empty, sm_rx_full, sm_rx_empty, sm_txl, sm_rxh;
  logic [NUM_SM-1:0] sm_pop_rxf;
  logic [31:0] dbg_val [NUM_SM][16];

  logic [NUM_SM-1:0][ABITS-1:0]    sm_wrap_bot, sm_wrap_top;
  logic [NUM_SM-1:0]               sm_in_right, sm_out_right, sm_autopush, sm_autopull;
  logic [NUM_SM-1:0][5:0]          sm_push_thr, sm_pull_thr;
  logic [NUM_SM-1:0][4:0]          sm_out_base, sm_set_base, sm_side_base, sm_in_base, sm_jmp_pin;
  logic [NUM_SM-1:0][5:0]          sm_out_cnt, sm_in_cnt;
  logic [NUM_SM-1:0][3:0]          sm_set_cnt;
  logic [NUM_SM-1:0][2:0]          sm_side_cnt, sm_crc_poly;
  logic [NUM_SM-1:0]               sm_side_opt, sm_side_pindir, sm_crc_ain, sm_crc_aout;
  logic [NUM_SM-1:0][1:0]          sm_line_mode;
  logic [NUM_SM-1:0]               sm_tx_empty_c, sm_rx_full_c, sm_status_c;
  logic [NUM_SM-1:0][31:0]         sm_tx_data_c, sm_rf_rdata_c;

  logic [NUM_SM-1:0][ABITS-1:0]    sm_pc_q;
  logic [NUM_SM-1:0][3:0]          sm_dly_q;
  logic [NUM_SM-1:0][31:0]         sm_x_q, sm_y_q, sm_z_q, sm_isr_q, sm_osr_q, sm_crc_q;
  logic [NUM_SM-1:0][5:0]          sm_isrc_q, sm_osrc_q;
  logic [NUM_SM-1:0][PIO_PINS-1:0] sm_lvl_q, sm_oe_q, sm_pin_prev_q;
  logic [NUM_SM-1:0]               sm_inj_v_q, sm_irqw_q, sm_dmem_pend_q, sm_nrzi_tx_q, sm_nrzi_rx_q;
  logic [NUM_SM-1:0][23:0]         sm_inj_i_q;
  logic [NUM_SM-1:0][1:0]          sm_depth_q, sm_cdepth_q;
  logic [NUM_SM-1:0][ABITS-1:0]    sm_lstart0_q, sm_lstart1_q, sm_lend0_q, sm_lend1_q, sm_cstack0_q, sm_cstack1_q;
  logic [NUM_SM-1:0][11:0]         sm_lcnt0_q, sm_lcnt1_q;

  logic [ABITS-1:0]    ex_pc_d;
  logic [3:0]          ex_dly_d;
  logic [31:0]         ex_wb_data, ex_isr_d, ex_osr_d, ex_crc_d, ex_rx_data;
  logic                ex_x_we, ex_y_we, ex_z_we;
  logic [5:0]          ex_isrc_d, ex_osrc_d;
  logic [PIO_PINS-1:0] ex_lvl_d, ex_oe_d;
  logic                ex_inj_v_d, ex_irqw_d, ex_ill_set, ex_lovf_set;
  logic [23:0]         ex_inj_i_d;
  logic [1:0]          ex_depth_d, ex_cdepth_d;
  logic [ABITS-1:0]    ex_lstart0_d, ex_lstart1_d, ex_lend0_d, ex_lend1_d, ex_cstack0_d, ex_cstack1_d;
  logic [11:0]         ex_lcnt0_d, ex_lcnt1_d;
  logic                ex_dmem_pend_d, ex_nrzi_tx_d, ex_nrzi_rx_d, ex_stall_d;
  logic [2:0]          ex_reason_d;
  logic                ex_ev_rxdrop, ex_ev_txunder, ex_tx_pop, ex_rx_push, ex_rf_we;
  logic [FPTR_W-1:0]   ex_rf_raddr, ex_rf_waddr;

  // Shared single-instance host CSR TX byte-replicate / endian-swap / bit-reverse unit
  logic [31:0] shared_cpu_wdata;
  always_comb begin
    logic [1:0]  tx_end_cfg;
    logic [31:0] w_rep, w_x1;
    tx_end_cfg = 2'b00;
    for (int s = 0; s < NUM_SM; s++) begin
      if (sm_ok && (s == int'(sm_sel))) tx_end_cfg = arr_shift[s][7:6];
    end
    w_rep = wd;
    if (sm_reg == 4'(R_TXFB)) w_rep = {4{wd[7:0]}};
    if (sm_reg == 4'(R_TXFH)) w_rep = {2{wd[15:0]}};
    w_x1 = tx_end_cfg[0] ? bswap32(w_rep) : w_rep;
    shared_cpu_wdata = tx_end_cfg[1] ? rev32(w_x1) : w_x1;
  end

  // SM-to-SM XFER Shared Bus (1 source -> NUM_SM target)
  always_comb begin
    ex_xfer_gnt       = 1'b0;
    xfer_tx_push      = '0;
    shared_xfer_wdata = ex_src_a_data;
    for (int t = 0; t < NUM_SM; t++) begin
      if (HYPER_V2_EN && ex_xfer_req && (int'(ex_xfer_dst) == t) &&
          !sm_tx_full[t] && !sm_cpu_wr_vec[t] && !ext_tx_push_i[t]) begin
        ex_xfer_gnt     = 1'b1;
        xfer_tx_push[t] = 1'b1;
      end
    end
  end

  // Fixed-priority Execution Scheduler (SM0 > SM1 > SM2; SM0 always holds unconditional grant = 1'b1)
  (* keep = "true" *) logic [1:0] imem_sel_c;
  (* keep = "true" *) logic [1:0] dp_sel_a, dp_sel_b, dp_sel_c, dp_sel_d;

  always_comb begin
    logic       higher_req;
    logic [1:0] sel2;
    sm_exec_gnt = '0;
    higher_req  = 1'b0;
    exec_owner  = 3'd0;
    for (int s = 0; s < NUM_SM; s++) begin
      sm_exec_gnt[s] = !higher_req;
      if (!higher_req && ((s == NUM_SM - 1) || sm_fast_active[s])) begin
        exec_owner = 3'(s);
      end
      higher_req = higher_req | sm_fast_active[s];
    end
    sel2       = exec_owner[1:0];
    imem_sel_c = sel2;
    dp_sel_a   = sel2;
    dp_sel_b   = sel2;
    dp_sel_c   = sel2;
    dp_sel_d   = sel2;
  end

  // Single-Port Combinational IMEM Read Tree (dedicated low-fanout imem_sel_c -> 64:1 x 24b mux)
  logic [ABITS-1:0] imem_raddr;
  always_comb begin
    imem_raddr = sm_pc_q[0];
    for (int s = 1; s < NUM_SM; s++) begin
      if (imem_sel_c == 2'(s)) imem_raddr = sm_pc_q[s];
    end
  end
  wire [23:0] imem_rdata = imem_q[imem_raddr];

  localparam logic [29:0] PINCTRL_VALID_MASK = (PIO_PINS <= 16) ? 30'h3EFF_7FEF : 30'h3FFF_FFFF;
  localparam logic [31:0] INCTRL_VALID_MASK  = (PIO_PINS <= 16) ? 32'hFC6F_07EF : 32'hFC7F_07FF;

  for (genvar i = 0; i < NUM_SM; i++) begin : g_sm
    logic [19:0]         clkdiv_q;
    logic [ABITS-1:0]    wrap_bot_q, wrap_top_q, entry_q;
    logic [19:0]         shift_q;
    logic [29:0]         pinctrl_q;
    logic [23:0]         inctrl_q;
    logic [PIO_PINS-1:0] pinmask_q;
    logic [12:0]         fthr_q;

    logic [15:0]         v2_cfg_q;
    logic [16:0]         crc_init_q, crc_xor_q;
    logic [31:0]         sm_crc_val;
    logic [1:0]          sm_call_depth;
    logic                sm_icg_wake_q;

    wire sm_hit   = req_v && sm_ok && (sm_sel == 3'(i));
    wire sm_wr    = sm_hit && csr_req_i.write;
    wire sm_rd    = sm_hit && !csr_req_i.write;
    wire smv2_hit = req_v && smv2_ok && (smv2_sel == 3'(i));
    wire smv2_wr  = smv2_hit && csr_req_i.write;

    wire join_tx = shift_q[4] && !shift_q[5];
    wire join_rx = shift_q[5] && !shift_q[4];

    wire [5:0] push_thr = (shift_q[14:10] == 5'd0) ? 6'd32 : {1'b0, shift_q[14:10]};
    wire [5:0] pull_thr = (shift_q[19:15] == 5'd0) ? 6'd32 : {1'b0, shift_q[19:15]};
    wire [3:0] set_cnt  = (pinctrl_q[19:16] > 4'd8) ? 4'd8 : pinctrl_q[19:16];
    wire [2:0] side_cnt = (pinctrl_q[27:25] > 3'd4) ? 3'd4 : pinctrl_q[27:25];

    wire exec_sel_me = (exec_owner == 3'(i));

    // ---- FIFOs (parameterized FIFO_DEPTH = 4)
    logic              cpu_wr;
    logic [31:0]       cpu_wdata;
    wire               sm_tx_pop  = exec_sel_me && ex_tx_pop;
    wire               sm_rx_push = exec_sel_me && ex_rx_push;
    wire [31:0]        sm_rx_data = ex_rx_data;
    logic              ft_push, ft_pop, ft_empty, ft_full, fr_push, fr_pop, fr_empty, fr_full;
    logic [31:0]       ft_wdata, ft_rdata, fr_wdata, fr_rdata;
    logic [FLVL_W-1:0] ft_level, fr_level;
    logic              fifo_clr;
    logic              xfer_r2t, xfer_t2r;

    wire [FPTR_W-1:0]  sm_rf_raddr = ex_rf_raddr;
    wire [FPTR_W-1:0]  sm_rf_waddr = ex_rf_waddr;
    wire               sm_rf_we    = exec_sel_me && ex_rf_we;
    logic [31:0]       sm_rf_rdata;

    logic        tx_full;
    logic [31:0] rxf_cpu;

    wire        tx_src_wr    = cpu_wr || (ext_tx_push_i[i] && !tx_full && !cpu_wr) || xfer_tx_push[i];
    wire [31:0] tx_src_wdata = cpu_wr ? cpu_wdata : (ext_tx_push_i[i] ? ext_tx_wdata_i[i] : shared_xfer_wdata);
    wire        rx_host_pop  = sm_pop_rxf[i] || (ext_rx_pop_i[i] && !(join_tx ? 1'b1 : fr_empty) && !sm_pop_rxf[i]);

    assign sm_cpu_wr_vec[i]  = cpu_wr;
    assign ext_tx_full_o[i]  = tx_full || cpu_wr;
    assign ext_rx_rdata_o[i] = rxf_cpu;
    assign ext_rx_empty_o[i] = (join_tx ? 1'b1 : fr_empty) || sm_pop_rxf[i];

    assign xfer_r2t = join_tx && !fr_empty && !ft_full;
    assign xfer_t2r = join_rx && !ft_empty && !fr_full;

    assign ft_push  = join_rx ? sm_rx_push : (join_tx ? xfer_r2t : tx_src_wr);
    assign ft_wdata = join_rx ? sm_rx_data : (join_tx ? fr_rdata : tx_src_wdata);
    assign ft_pop   = join_rx ? xfer_t2r : sm_tx_pop;
    assign fr_push  = join_tx ? tx_src_wr : (join_rx ? xfer_t2r : sm_rx_push);
    assign fr_wdata = join_tx ? tx_src_wdata : (join_rx ? ft_rdata : sm_rx_data);
    assign fr_pop   = join_tx ? xfer_r2t : rx_host_pop;

    logic [31:0] unused_ft_idx_rdata;

    pio_fifo #(.DEPTH(FIFO_DEPTH), .HAS_IDX_PORT(1'b0)) u_ft (
      .clk_i(clk_i), .rst_ni(rst_ni), .clr_i(fifo_clr),
      .push_i(ft_push), .wdata_i(ft_wdata), .pop_i(ft_pop), .rdata_o(ft_rdata),
      .idx_raddr_i('0), .idx_rdata_o(unused_ft_idx_rdata),
      .idx_we_i(1'b0), .idx_waddr_i('0), .idx_wdata_i(32'd0),
      .empty_o(ft_empty), .full_o(ft_full), .level_o(ft_level)
    );
    pio_fifo #(.DEPTH(FIFO_DEPTH)) u_fr (
      .clk_i(clk_i), .rst_ni(rst_ni), .clr_i(fifo_clr),
      .push_i(fr_push), .wdata_i(fr_wdata), .pop_i(fr_pop), .rdata_o(fr_rdata),
      .idx_raddr_i(sm_rf_raddr), .idx_rdata_o(sm_rf_rdata),
      .idx_we_i(sm_rf_we), .idx_waddr_i(sm_rf_waddr), .idx_wdata_i(ex_src_a_data),
      .empty_o(fr_empty), .full_o(fr_full), .level_o(fr_level)
    );

    wire [4:0] tx_cap = join_tx ? 5'(2 * FIFO_DEPTH) : (join_rx ? 5'd0 : 5'(FIFO_DEPTH));
    wire [4:0] rx_cap = join_rx ? 5'(2 * FIFO_DEPTH) : (join_tx ? 5'd0 : 5'(FIFO_DEPTH));
    wire [5:0] txlvl  = join_tx ? (6'(ft_level) + 6'(fr_level)) : (join_rx ? 6'd0 : 6'(ft_level));
    wire [5:0] rxlvl  = join_rx ? (6'(ft_level) + 6'(fr_level)) : (join_tx ? 6'd0 : 6'(fr_level));
    assign     tx_full = (txlvl == 6'(tx_cap));
    wire       rx_full_sm  = join_rx ? ft_full : (join_tx ? 1'b1 : fr_full);
    wire       tx_empty_sm = join_rx ? 1'b1 : ft_empty;

    assign sm_tx_full[i]  = tx_full;
    assign sm_rx_full[i]  = (rxlvl == 6'(rx_cap));
    assign sm_tx_empty[i] = join_tx ? (ft_empty && fr_empty) : (join_rx ? 1'b1 : ft_empty);
    assign sm_rx_empty[i] = join_tx ? 1'b1 : fr_empty;

    wire tx_low  = (tx_cap != 5'd0) && (txlvl < 6'(fthr_q[4:0]));
    wire rx_high = (rx_cap != 5'd0) && (rxlvl >= 6'(fthr_q[12:8]));
    assign sm_txl[i] = tx_low;
    assign sm_rxh[i] = rx_high;
    assign dma_tx_req_o[i] = tx_low;
    assign dma_rx_req_o[i] = rx_high;

    wire acc_txf  = sm_wr && (sm_reg == 4'(R_TXF));
    wire acc_txfb = sm_wr && (sm_reg == 4'(R_TXFB));
    wire acc_txfh = sm_wr && (sm_reg == 4'(R_TXFH));
    wire acc_tx   = acc_txf || acc_txfb || acc_txfh;
    wire acc_rxf  = sm_rd && (sm_reg == 4'(R_RXF));

    assign cpu_wdata     = shared_cpu_wdata;
    assign cpu_wr        = acc_tx && !tx_full;
    assign sm_pop_rxf[i] = acc_rxf && !(join_tx ? 1'b1 : fr_empty);

    assign ev_txover[i]  = acc_tx && tx_full;
    assign ev_rxunder[i] = acc_rxf && (join_tx ? 1'b1 : fr_empty);
    assign rxf_cpu       = (join_tx || fr_empty) ? 32'd0 : fr_rdata;

    wire [31:0] shift_nxt32 = merge({12'd0, shift_q}, wd, ws);
    wire [19:0] shift_nxt = shift_nxt32[19:0];
    wire jn_tx_n = shift_nxt[4] && !shift_nxt[5];
    wire jn_rx_n = shift_nxt[5] && !shift_nxt[4];
    assign fifo_clr = (sm_wr && (sm_reg == 4'(R_SHIFT)) && ((jn_tx_n != join_tx) || (jn_rx_n != join_rx))) ||
                      (sm_wr && (sm_reg == 4'(R_FIFOCTL)) && (wd[1:0] != 2'b00));

    wire [31:0] inctrl_full   = unpack_inctrl24(inctrl_q) & INCTRL_VALID_MASK;
    wire [31:0] m_inctrl      = merge(inctrl_full, wd, ws) & INCTRL_VALID_MASK;
    wire [31:0] m_pinmask     = merge(32'(pinmask_q), wd, ws);
    wire [31:0] crc_init_full = {{16{crc_init_q[16]}}, crc_init_q[15:0]};
    wire [31:0] crc_xor_full  = {{16{crc_xor_q[16]}},  crc_xor_q[15:0]};
    wire [31:0] m_clkdiv      = merge({12'd0, clkdiv_q}, wd, ws);
    wire [31:0] m_wrap        = merge({8'd0, 8'(entry_q), 8'(wrap_top_q), 8'(wrap_bot_q)}, wd, ws);
    wire [31:0] m_pinctrl     = merge({2'd0, pinctrl_q}, wd, ws);
    wire [31:0] m_fthr        = merge({19'd0, fthr_q}, wd, ws);
    wire [31:0] m_cinit       = merge(crc_init_full, wd, ws);
    wire [31:0] m_cxor        = merge(crc_xor_full,  wd, ws);
    logic        w_restart, w_clkrestart, w_inj, w_clrst, w_clrcnt;
    wire [31:0] m_v2cfg       = merge({16'd0, v2_cfg_q}, wd, ws);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        clkdiv_q      <= 20'h00100;
        wrap_bot_q    <= '0;
        wrap_top_q    <= ABITS'(IMEM_DEPTH - 1);
        entry_q       <= '0;
        shift_q       <= 20'h00003;
        pinctrl_q     <= '0;
        inctrl_q      <= '0;
        pinmask_q     <= {PIO_PINS{1'b1}};
        fthr_q        <= {5'd1, 3'd0, 5'(FIFO_DEPTH / 2)};
        v2_cfg_q      <= 16'h0002;
        crc_init_q    <= 17'd0;
        crc_xor_q     <= 17'd0;
        sm_icg_wake_q <= 1'b1;
      end else begin
        sm_icg_wake_q <= sm_en_q[i] || w_restart || w_clkrestart || w_inj || w_clrst || w_clrcnt || g_step_pulse[i];
        if (sm_wr) begin
          unique case (sm_reg)
            4'(R_CLKDIV):  clkdiv_q  <= m_clkdiv[19:0];
            4'(R_WRAP): begin
              wrap_bot_q <= m_wrap[ABITS-1:0];
              wrap_top_q <= m_wrap[8 +: ABITS];
              entry_q    <= m_wrap[16 +: ABITS];
            end
            4'(R_SHIFT):   shift_q   <= shift_nxt;
            4'(R_PINCTRL): pinctrl_q <= m_pinctrl[29:0] & PINCTRL_VALID_MASK;
            4'(R_INCTRL):  inctrl_q  <= pack_inctrl24(m_inctrl);
            4'(R_PINMASK): pinmask_q <= m_pinmask[PIO_PINS-1:0];
            4'(R_FTHR):    fthr_q    <= m_fthr[12:0];
            default: ;
          endcase
        end
        if (smv2_wr) begin
          unique case (smv2_reg)
            3'd0: v2_cfg_q   <= m_v2cfg[15:0] & 16'h3FFF;
            3'd1: crc_init_q <= {m_cinit[31], m_cinit[15:0]};
            3'd2: crc_xor_q  <= {m_cxor[31],  m_cxor[15:0]};
            default: ;
          endcase
        end
      end
    end

    wire [5:0] sum_lvl_st = 6'(ft_level) + 6'(fr_level);
    wire [5:0] st_thr_6   = {1'b0, inctrl_full[31:27]};
    wire       ft_st_lt   = (6'(ft_level) < st_thr_6);
    wire       fr_st_lt   = (6'(fr_level) < st_thr_6);
    wire       sum_st_lt  = (sum_lvl_st   < st_thr_6);
    wire       zero_st_lt = (st_thr_6 != 6'd0);

    logic status_c;
    always_comb begin
      unique case (inctrl_full[22:21])
        2'd0:    status_c = join_tx ? sum_st_lt : (join_rx ? zero_st_lt : ft_st_lt);
        2'd1:    status_c = join_rx ? sum_st_lt : (join_tx ? zero_st_lt : fr_st_lt);
        2'd2:    status_c = (irq_flags_q != 8'd0);
        default: status_c = 1'b0;
      endcase
    end

    logic [31:0] lvl, oe;
    logic        sm_stalled, sm_delaying, sm_inj_valid, sm_illegal, sm_loopovf, sm_step_pend;
    logic [2:0]  sm_reason;
    logic [1:0]  sm_depth;
    logic [23:0] sm_inj_instr;
    logic [31:0] sm_cycles, sm_stalls;
    logic [31:0] d_l0, d_l1;

    assign w_restart    = g_restart[i];
    assign w_clkrestart = g_clkrestart[i];
    assign w_inj        = sm_wr && (sm_reg == 4'(R_INSTR));
    assign w_clrst      = sm_wr && (sm_reg == 4'(R_STATUS));
    assign w_clrcnt     = sm_wr && ((sm_reg == 4'(R_CYCLES)) || (sm_reg == 4'(R_STALLS)));

    wire        clkdiv_wr  = sm_wr && (sm_reg == 4'(R_CLKDIV));
    wire [19:0] clkdiv_nxt = clkdiv_wr ? m_clkdiv[19:0] : clkdiv_q;
    wire sm_icg_en = !icg_en_q || sm_en_q[i] || sm_inj_valid || sm_step_pend || sm_icg_wake_q ||
                     clkdiv_wr || w_restart || w_clkrestart || w_inj || w_clrst || w_clrcnt || g_step_pulse[i];
    assign sm_icg_gated[i] = !sm_icg_en;

    logic sm_gclk;
    tech_icg u_sm_icg (
      .clk_i     (clk_i),
      .en_i      (sm_icg_en),
      .test_en_i (dft_cg_en_i),
      .gclk_o    (sm_gclk)
    );

    pio_sm_state #(
      .ABITS    (ABITS),
      .PIO_PINS (PIO_PINS)
    ) u_sm_state (
      .clk_i           (sm_gclk),
      .rst_ni          (rst_ni),
      .en_i            (sm_en_q[i]),
      .restart_i       (w_restart),
      .clkrestart_i    (w_clkrestart),
      .inj_wr_i        (w_inj),
      .inj_data_i      (wd[23:0]),
      .clr_sticky_i    (w_clrst),
      .clr_cnt_i       (w_clrcnt),
      .clkdiv_i        (clkdiv_q),
      .clkdiv_nxt_i    (clkdiv_nxt),
      .entry_i         (entry_q[ABITS-1:0]),
      .v2_en_i         (v2_isa_en_q),
      .crc_init_i      (crc_init_full),
      .crc_xorout_i    (crc_xor_full),
      .brk_en_i        (v2_cfg_q[7]),
      .brk_pc_i        (v2_cfg_q[8 +: ABITS]),
      .step_pulse_i    (g_step_pulse[i]),
      .pin_in_p_i      (pin_in32[PIO_PINS-1:0]),
      .tx_empty_i      (tx_empty_sm),
      .rx_full_i       (rx_full_sm),
      .side_zero_i     (side_cnt == 3'd0),
      .fast_active_o   (sm_fast_active[i]),
      .want_exec_o     (sm_want_exec[i]),
      .exec_gnt_i      (sm_exec_gnt[i]),
      .do_exec_o       (sm_do_exec[i]),
      .pc_q_o          (sm_pc_q[i]),
      .dly_q_o         (sm_dly_q[i]),
      .x_q_o           (sm_x_q[i]),
      .y_q_o           (sm_y_q[i]),
      .z_q_o           (sm_z_q[i]),
      .isr_q_o         (sm_isr_q[i]),
      .osr_q_o         (sm_osr_q[i]),
      .isrc_q_o        (sm_isrc_q[i]),
      .osrc_q_o        (sm_osrc_q[i]),
      .lvl_q_o         (sm_lvl_q[i]),
      .oe_q_o          (sm_oe_q[i]),
      .inj_valid_q_o   (sm_inj_v_q[i]),
      .inj_instr_q_o   (sm_inj_i_q[i]),
      .irqw_q_o        (sm_irqw_q[i]),
      .depth_q_o       (sm_depth_q[i]),
      .lstart0_q_o     (sm_lstart0_q[i]),
      .lstart1_q_o     (sm_lstart1_q[i]),
      .lend0_q_o       (sm_lend0_q[i]),
      .lend1_q_o       (sm_lend1_q[i]),
      .lcnt0_q_o       (sm_lcnt0_q[i]),
      .lcnt1_q_o       (sm_lcnt1_q[i]),
      .cstack0_q_o     (sm_cstack0_q[i]),
      .cstack1_q_o     (sm_cstack1_q[i]),
      .cdepth_q_o      (sm_cdepth_q[i]),
      .crc_q_o         (sm_crc_q[i]),
      .pin_prev_q_o    (sm_pin_prev_q[i]),
      .dmem_rd_pend_q_o(sm_dmem_pend_q[i]),
      .nrzi_tx_q_o     (sm_nrzi_tx_q[i]),
      .nrzi_rx_q_o     (sm_nrzi_rx_q[i]),
      .pc_d_i          (ex_pc_d),
      .dly_d_i         (ex_dly_d),
      .wb_data_i       (ex_wb_data),
      .x_we_i          (ex_x_we),
      .y_we_i          (ex_y_we),
      .z_we_i          (ex_z_we),
      .isr_d_i         (ex_isr_d),
      .osr_d_i         (ex_osr_d),
      .isrc_d_i        (ex_isrc_d),
      .osrc_d_i        (ex_osrc_d),
      .lvl_d_i         (ex_lvl_d),
      .oe_d_i          (ex_oe_d),
      .inj_valid_d_i   (ex_inj_v_d),
      .inj_instr_d_i   (ex_inj_i_d),
      .irqw_d_i        (ex_irqw_d),
      .illegal_set_i   (ex_ill_set),
      .loopovf_set_i   (ex_lovf_set),
      .depth_d_i       (ex_depth_d),
      .lstart0_d_i     (ex_lstart0_d),
      .lstart1_d_i     (ex_lstart1_d),
      .lend0_d_i       (ex_lend0_d),
      .lend1_d_i       (ex_lend1_d),
      .lcnt0_d_i       (ex_lcnt0_d),
      .lcnt1_d_i       (ex_lcnt1_d),
      .cstack0_d_i     (ex_cstack0_d),
      .cstack1_d_i     (ex_cstack1_d),
      .cdepth_d_i      (ex_cdepth_d),
      .crc_d_i         (ex_crc_d),
      .dmem_rd_pend_d_i(ex_dmem_pend_d),
      .nrzi_tx_d_i     (ex_nrzi_tx_d),
      .nrzi_rx_d_i     (ex_nrzi_rx_d),
      .stall_d_i       (ex_stall_d),
      .reason_d_i      (ex_reason_d),
      .ev_rxdrop_i     (ex_ev_rxdrop),
      .ev_txunder_i    (ex_ev_txunder),
      .lvl_o           (lvl),
      .oe_o            (oe),
      .tick_o          (sm_tick_vec[i]),
      .ev_rxdrop_o     (ev_rxdrop[i]),
      .ev_txunder_o    (ev_txunder[i]),
      .ev_rxstall_o    (ev_rxstall[i]),
      .ev_txstall_o    (ev_txstall[i]),
      .stalled_o       (sm_stalled),
      .stall_reason_o  (sm_reason),
      .delaying_o      (sm_delaying),
      .loop_depth_o    (sm_depth),
      .inj_valid_o     (sm_inj_valid),
      .inj_instr_o     (sm_inj_instr),
      .illegal_o       (sm_illegal),
      .loop_ovf_o      (sm_loopovf),
      .cycles_o        (sm_cycles),
      .stalls_o        (sm_stalls),
      .dbg_loop0_o     (d_l0),
      .dbg_loop1_o     (d_l1),
      .crc_val_o       (sm_crc_val),
      .brk_hit_o       (sm_brk_hit[i]),
      .step_pend_o     (sm_step_pend),
      .call_depth_o    (sm_call_depth)
    );

    assign sm_wrap_bot[i]    = wrap_bot_q[ABITS-1:0];
    assign sm_wrap_top[i]    = wrap_top_q[ABITS-1:0];
    assign sm_in_right[i]    = shift_q[0];
    assign sm_out_right[i]   = shift_q[1];
    assign sm_autopush[i]    = shift_q[2];
    assign sm_autopull[i]    = shift_q[3];
    assign sm_push_thr[i]    = push_thr;
    assign sm_pull_thr[i]    = pull_thr;
    assign sm_out_base[i]    = pinctrl_q[4:0];
    assign sm_out_cnt[i]     = pinctrl_q[10:5];
    assign sm_set_base[i]    = pinctrl_q[15:11];
    assign sm_set_cnt[i]     = set_cnt;
    assign sm_side_base[i]   = pinctrl_q[24:20];
    assign sm_side_cnt[i]    = side_cnt;
    assign sm_side_opt[i]    = pinctrl_q[28];
    assign sm_side_pindir[i] = pinctrl_q[29];
    assign sm_in_base[i]     = inctrl_full[4:0];
    assign sm_in_cnt[i]      = inctrl_full[10:5];
    assign sm_jmp_pin[i]     = inctrl_full[20:16];
    assign sm_crc_poly[i]    = v2_cfg_q[2:0];
    assign sm_crc_ain[i]     = v2_cfg_q[3];
    assign sm_crc_aout[i]    = v2_cfg_q[4];
    assign sm_line_mode[i]   = v2_cfg_q[6:5];
    assign sm_tx_empty_c[i]  = tx_empty_sm;
    assign sm_tx_data_c[i]   = ft_rdata;
    assign sm_rx_full_c[i]   = rx_full_sm;
    assign sm_status_c[i]    = status_c;
    assign sm_rf_rdata_c[i]  = sm_rf_rdata;

    assign sm_lvl[i]    = lvl;
    assign sm_oe[i]     = oe;
    assign sm_permit[i] = 32'(pinmask_q) & PIN_VALID_MASK;

    always_comb begin
      for (int k = 0; k < 16; k++) dbg_val[i][k] = '0;
      if (DBG_MUX_EN) begin
        dbg_val[i][0]  = sm_x_q[i];
        dbg_val[i][1]  = sm_y_q[i];
        dbg_val[i][2]  = sm_z_q[i];
        dbg_val[i][3]  = sm_isr_q[i];
        dbg_val[i][4]  = sm_osr_q[i];
        dbg_val[i][5]  = {26'd0, sm_isrc_q[i]};
        dbg_val[i][6]  = {26'd0, sm_osrc_q[i]};
        dbg_val[i][7]  = lvl;
        dbg_val[i][8]  = oe;
        dbg_val[i][9]  = d_l0;
        dbg_val[i][10] = d_l1;
        dbg_val[i][11] = {8'd0, imem_rdata};
        dbg_val[i][12] = sm_crc_val;
      end
    end
    wire _unused_sm_dbg = DBG_MUX_EN ? 1'b0 : &{1'b0, d_l0, d_l1};

    assign arr_clkdiv[i]   = clkdiv_q;
    assign arr_wrap[i]     = {8'(entry_q), 8'(wrap_top_q), 8'(wrap_bot_q)};
    assign arr_shift[i]    = shift_q;
    assign arr_pinctrl[i]  = pinctrl_q;
    assign arr_inctrl[i]   = inctrl_full;
    assign arr_pinmask[i]  = pinmask_q;
    assign arr_fr_rdata[i] = fr_rdata;
    assign arr_rxf_zero[i] = (join_tx || fr_empty);
    assign arr_inj[i]      = {sm_inj_valid, sm_inj_instr};
    assign arr_status[i]   = {sm_en_q[i], sm_loopovf, sm_illegal, rxlvl[4:0], txlvl[4:0],
                              sm_inj_valid, sm_depth, sm_delaying, sm_reason, sm_stalled, 8'(sm_pc_q[i])};
    assign arr_cycles[i]   = sm_cycles[7:0];
    assign arr_stalls[i]   = sm_stalls[7:0];
    assign arr_fthr[i]     = fthr_q;
    assign arr_v2_cfg[i]   = v2_cfg_q;
    assign arr_crc_init[i] = crc_init_q;
    assign arr_crc_xor[i]  = crc_xor_q;
    assign arr_crc_val[i]  = sm_crc_val;
    assign arr_v2_stat[i]  = {sm_brk_hit[i], 1'b0, sm_call_depth};

    wire _unused_sm_g = &{1'b0, unused_ft_idx_rdata, shift_nxt32[31:20], m_clkdiv[31:20],
                          m_wrap[31:0], m_pinctrl[31:30], m_fthr[31:13], m_v2cfg[31:16],
                          m_cinit[30:16], m_cxor[30:16], m_inctrl, m_pinmask[31:PIO_PINS],
                          inctrl_full[26:23], inctrl_full[15:11], v2_cfg_q[15:14], rxlvl[5], txlvl[5],
                          sm_cycles[31:8], sm_stalls[31:8]};
  end

  // ------------------------------------------------------------------ Unified Combinational Execution Engine (`u_exec`)
  logic                ex_do_exec;
  logic [ABITS-1:0]    ex_wrap_bot, ex_wrap_top;
  logic                ex_in_right, ex_out_right, ex_autopush, ex_autopull;
  logic [5:0]          ex_push_thr, ex_pull_thr;
  logic [4:0]          ex_out_base, ex_set_base, ex_side_base, ex_in_base, ex_jmp_pin;
  logic [5:0]          ex_out_cnt, ex_in_cnt;
  logic [3:0]          ex_set_cnt;
  logic [2:0]          ex_side_cnt, ex_crc_poly;
  logic                ex_side_opt, ex_side_pindir, ex_crc_ain, ex_crc_aout;
  logic [16:0]         ex_crc_init17, ex_crc_xor17;
  logic [1:0]          ex_line_mode;
  logic                ex_tx_empty, ex_rx_full, ex_status;
  logic [31:0]         ex_tx_data, ex_rf_rdata, ex_dmem_rdata;

  logic [ABITS-1:0]    ex_pc_q;
  logic [3:0]          ex_dly_q;
  logic [31:0]         ex_x_q, ex_y_q, ex_z_q, ex_isr_q, ex_osr_q, ex_crc_q;
  logic [5:0]          ex_isrc_q, ex_osrc_q;
  logic [PIO_PINS-1:0] ex_lvl_q, ex_oe_q, ex_pin_prev_q;
  logic                ex_inj_v_q, ex_irqw_q, ex_dmem_pend_q, ex_nrzi_tx_q, ex_nrzi_rx_q;
  logic [23:0]         ex_inj_i_q;
  logic [1:0]          ex_depth_q, ex_cdepth_q;
  logic [ABITS-1:0]    ex_lstart0_q, ex_lstart1_q, ex_lend0_q, ex_lend1_q, ex_cstack0_q, ex_cstack1_q;
  logic [11:0]         ex_lcnt0_q, ex_lcnt1_q;

  always_comb begin
    ex_do_exec     = sm_do_exec[0];
    ex_wrap_bot    = sm_wrap_bot[0];
    ex_wrap_top    = sm_wrap_top[0];
    ex_in_right    = sm_in_right[0];
    ex_out_right   = sm_out_right[0];
    ex_autopush    = sm_autopush[0];
    ex_autopull    = sm_autopull[0];
    ex_push_thr    = sm_push_thr[0];
    ex_pull_thr    = sm_pull_thr[0];
    ex_out_base    = sm_out_base[0];
    ex_out_cnt     = sm_out_cnt[0];
    ex_set_base    = sm_set_base[0];
    ex_set_cnt     = sm_set_cnt[0];
    ex_side_base   = sm_side_base[0];
    ex_side_cnt    = sm_side_cnt[0];
    ex_side_opt    = sm_side_opt[0];
    ex_side_pindir = sm_side_pindir[0];
    ex_in_base     = sm_in_base[0];
    ex_in_cnt      = sm_in_cnt[0];
    ex_jmp_pin     = sm_jmp_pin[0];
    ex_crc_poly    = sm_crc_poly[0];
    ex_crc_ain     = sm_crc_ain[0];
    ex_crc_aout    = sm_crc_aout[0];
    ex_crc_init17  = arr_crc_init[0];
    ex_crc_xor17   = arr_crc_xor[0];
    ex_line_mode   = sm_line_mode[0];
    ex_tx_empty    = sm_tx_empty_c[0];
    ex_tx_data     = sm_tx_data_c[0];
    ex_rx_full     = sm_rx_full_c[0];
    ex_status      = sm_status_c[0];
    ex_rf_rdata    = sm_rf_rdata_c[0];
    ex_dmem_rdata  = sm_dmem_rdata[0];
    ex_pc_q        = sm_pc_q[0];
    ex_dly_q       = sm_dly_q[0];
    ex_x_q         = sm_x_q[0];
    ex_y_q         = sm_y_q[0];
    ex_z_q         = sm_z_q[0];
    ex_isr_q       = sm_isr_q[0];
    ex_osr_q       = sm_osr_q[0];
    ex_isrc_q      = sm_isrc_q[0];
    ex_osrc_q      = sm_osrc_q[0];
    ex_lvl_q       = sm_lvl_q[0];
    ex_oe_q        = sm_oe_q[0];
    ex_inj_v_q     = sm_inj_v_q[0];
    ex_inj_i_q     = sm_inj_i_q[0];
    ex_irqw_q      = sm_irqw_q[0];
    ex_depth_q     = sm_depth_q[0];
    ex_lstart0_q   = sm_lstart0_q[0];
    ex_lstart1_q   = sm_lstart1_q[0];
    ex_lend0_q     = sm_lend0_q[0];
    ex_lend1_q     = sm_lend1_q[0];
    ex_lcnt0_q     = sm_lcnt0_q[0];
    ex_lcnt1_q     = sm_lcnt1_q[0];
    ex_cstack0_q   = sm_cstack0_q[0];
    ex_cstack1_q   = sm_cstack1_q[0];
    ex_cdepth_q    = sm_cdepth_q[0];
    ex_crc_q       = sm_crc_q[0];
    ex_pin_prev_q  = sm_pin_prev_q[0];
    ex_dmem_pend_q = sm_dmem_pend_q[0];
    ex_nrzi_tx_q   = sm_nrzi_tx_q[0];
    ex_nrzi_rx_q   = sm_nrzi_rx_q[0];

    for (int s = 1; s < NUM_SM; s++) begin
      if (dp_sel_a == 2'(s)) begin
        ex_do_exec     = sm_do_exec[s];
        ex_wrap_bot    = sm_wrap_bot[s];
        ex_wrap_top    = sm_wrap_top[s];
        ex_in_right    = sm_in_right[s];
        ex_out_right   = sm_out_right[s];
        ex_autopush    = sm_autopush[s];
        ex_autopull    = sm_autopull[s];
        ex_push_thr    = sm_push_thr[s];
        ex_pull_thr    = sm_pull_thr[s];
        ex_out_base    = sm_out_base[s];
        ex_out_cnt     = sm_out_cnt[s];
        ex_set_base    = sm_set_base[s];
        ex_set_cnt     = sm_set_cnt[s];
        ex_side_base   = sm_side_base[s];
        ex_side_cnt    = sm_side_cnt[s];
        ex_side_opt    = sm_side_opt[s];
        ex_side_pindir = sm_side_pindir[s];
        ex_in_base     = sm_in_base[s];
        ex_in_cnt      = sm_in_cnt[s];
        ex_jmp_pin     = sm_jmp_pin[s];
        ex_crc_poly    = sm_crc_poly[s];
        ex_crc_ain     = sm_crc_ain[s];
        ex_crc_aout    = sm_crc_aout[s];
        ex_crc_init17  = arr_crc_init[s];
        ex_crc_xor17   = arr_crc_xor[s];
        ex_line_mode   = sm_line_mode[s];
        ex_tx_empty    = sm_tx_empty_c[s];
        ex_rx_full     = sm_rx_full_c[s];
        ex_status      = sm_status_c[s];
        ex_pc_q        = sm_pc_q[s];
        ex_dly_q       = sm_dly_q[s];
      end
      if (dp_sel_b == 2'(s)) begin
        ex_x_q         = sm_x_q[s];
        ex_y_q         = sm_y_q[s];
        ex_z_q         = sm_z_q[s];
      end
      if (dp_sel_c == 2'(s)) begin
        ex_tx_data     = sm_tx_data_c[s];
        ex_rf_rdata    = sm_rf_rdata_c[s];
        ex_dmem_rdata  = sm_dmem_rdata[s];
        ex_isr_q       = sm_isr_q[s];
        ex_osr_q       = sm_osr_q[s];
        ex_isrc_q      = sm_isrc_q[s];
        ex_osrc_q      = sm_osrc_q[s];
      end
      if (dp_sel_d == 2'(s)) begin
        ex_lvl_q       = sm_lvl_q[s];
        ex_oe_q        = sm_oe_q[s];
        ex_inj_v_q     = sm_inj_v_q[s];
        ex_inj_i_q     = sm_inj_i_q[s];
        ex_irqw_q      = sm_irqw_q[s];
        ex_depth_q     = sm_depth_q[s];
        ex_lstart0_q   = sm_lstart0_q[s];
        ex_lstart1_q   = sm_lstart1_q[s];
        ex_lend0_q     = sm_lend0_q[s];
        ex_lend1_q     = sm_lend1_q[s];
        ex_lcnt0_q     = sm_lcnt0_q[s];
        ex_lcnt1_q     = sm_lcnt1_q[s];
        ex_cstack0_q   = sm_cstack0_q[s];
        ex_cstack1_q   = sm_cstack1_q[s];
        ex_cdepth_q    = sm_cdepth_q[s];
        ex_crc_q       = sm_crc_q[s];
        ex_pin_prev_q  = sm_pin_prev_q[s];
        ex_dmem_pend_q = sm_dmem_pend_q[s];
        ex_nrzi_tx_q   = sm_nrzi_tx_q[s];
        ex_nrzi_rx_q   = sm_nrzi_rx_q[s];
      end
    end
  end

  assign ex_cop_x = ex_x_q;
  assign ex_cop_y = ex_y_q;

  pio_sm_exec #(
    .ABITS    (ABITS),
    .PIO_PINS (PIO_PINS),
    .RF_AW    (FPTR_W)
  ) u_exec (
    .sm_id_i         (exec_owner),
    .do_exec_i       (ex_do_exec),
    .instr_mem_i     (imem_rdata),
    .pin_in_i        (pin_in32),
    .irq_flags_i     (irq_flags_q),
    .v2_en_i         (v2_isa_en_q),
    .cyc_i           ({12'd0, cyc_q}),
    .wrap_bottom_i   (ex_wrap_bot),
    .wrap_top_i      (ex_wrap_top),
    .in_right_i      (ex_in_right),
    .out_right_i     (ex_out_right),
    .autopush_i      (ex_autopush),
    .autopull_i      (ex_autopull),
    .push_thresh_i   (ex_push_thr),
    .pull_thresh_i   (ex_pull_thr),
    .out_base_i      (ex_out_base),
    .out_count_i     (ex_out_cnt),
    .set_base_i      (ex_set_base),
    .set_count_i     (ex_set_cnt),
    .side_base_i     (ex_side_base),
    .side_count_i    (ex_side_cnt),
    .side_opt_i      (ex_side_opt),
    .side_pindir_i   (ex_side_pindir),
    .in_base_i       (ex_in_base),
    .in_count_i      (ex_in_cnt),
    .jmp_pin_i       (ex_jmp_pin),
    .crc_poly_sel_i  (ex_crc_poly),
    .crc_auto_in_i   (ex_crc_ain),
    .crc_auto_out_i  (ex_crc_aout),
    .crc_init_i      ({{16{ex_crc_init17[16]}}, ex_crc_init17[15:0]}),
    .crc_xorout_i    ({{16{ex_crc_xor17[16]}},  ex_crc_xor17[15:0]}),
    .line_mode_i     (ex_line_mode),
    .tx_empty_i      (ex_tx_empty),
    .tx_data_i       (ex_tx_data),
    .rx_full_i       (ex_rx_full),
    .status_i        (ex_status),
    .pc_q_i          (ex_pc_q),
    .dly_q_i         (ex_dly_q),
    .x_q_i           (ex_x_q),
    .y_q_i           (ex_y_q),
    .z_q_i           (ex_z_q),
    .isr_q_i         (ex_isr_q),
    .osr_q_i         (ex_osr_q),
    .isrc_q_i        (ex_isrc_q),
    .osrc_q_i        (ex_osrc_q),
    .lvl_q_i         (ex_lvl_q),
    .oe_q_i          (ex_oe_q),
    .inj_valid_q_i   (ex_inj_v_q),
    .inj_instr_q_i   (ex_inj_i_q),
    .irqw_q_i        (ex_irqw_q),
    .depth_q_i       (ex_depth_q),
    .lstart0_q_i     (ex_lstart0_q),
    .lstart1_q_i     (ex_lstart1_q),
    .lend0_q_i       (ex_lend0_q),
    .lend1_q_i       (ex_lend1_q),
    .lcnt0_q_i       (ex_lcnt0_q),
    .lcnt1_q_i       (ex_lcnt1_q),
    .cstack0_q_i     (ex_cstack0_q),
    .cstack1_q_i     (ex_cstack1_q),
    .cdepth_q_i      (ex_cdepth_q),
    .crc_q_i         (ex_crc_q),
    .pin_prev_q_i    (ex_pin_prev_q),
    .dmem_rd_pend_q_i(ex_dmem_pend_q),
    .nrzi_tx_q_i     (ex_nrzi_tx_q),
    .nrzi_rx_q_i     (ex_nrzi_rx_q),
    .pc_d_o          (ex_pc_d),
    .dly_d_o         (ex_dly_d),
    .wb_data_o       (ex_wb_data),
    .x_we_o          (ex_x_we),
    .y_we_o          (ex_y_we),
    .z_we_o          (ex_z_we),
    .isr_d_o         (ex_isr_d),
    .osr_d_o         (ex_osr_d),
    .isrc_d_o        (ex_isrc_d),
    .osrc_d_o        (ex_osrc_d),
    .lvl_d_o         (ex_lvl_d),
    .oe_d_o          (ex_oe_d),
    .inj_valid_d_o   (ex_inj_v_d),
    .inj_instr_d_o   (ex_inj_i_d),
    .irqw_d_o        (ex_irqw_d),
    .illegal_set_o   (ex_ill_set),
    .loopovf_set_o   (ex_lovf_set),
    .depth_d_o       (ex_depth_d),
    .lstart0_d_o     (ex_lstart0_d),
    .lstart1_d_o     (ex_lstart1_d),
    .lend0_d_o       (ex_lend0_d),
    .lend1_d_o       (ex_lend1_d),
    .lcnt0_d_o       (ex_lcnt0_d),
    .lcnt1_d_o       (ex_lcnt1_d),
    .cstack0_d_o     (ex_cstack0_d),
    .cstack1_d_o     (ex_cstack1_d),
    .cdepth_d_o      (ex_cdepth_d),
    .crc_d_o         (ex_crc_d),
    .dmem_rd_pend_d_o(ex_dmem_pend_d),
    .nrzi_tx_d_o     (ex_nrzi_tx_d),
    .nrzi_rx_d_o     (ex_nrzi_rx_d),
    .stall_d_o       (ex_stall_d),
    .reason_d_o      (ex_reason_d),
    .ev_rxdrop_o     (ex_ev_rxdrop),
    .ev_txunder_o    (ex_ev_txunder),
    .tx_pop_o        (ex_tx_pop),
    .rx_push_o       (ex_rx_push),
    .rx_data_o       (ex_rx_data),
    .irq_set_o       (ex_irq_set),
    .irq_clr_o       (ex_irq_clr),
    .irq_tgl_o       (ex_irq_tgl),
    .src_a_data_o    (ex_src_a_data),
    .cop_req_o       (ex_cop_req),
    .cop_is_crc8_o   (ex_cop_is_crc8),
    .cop_op_o        (ex_cop_op),
    .cop_in_o        (ex_cop_in),
    .cop_aux_o       (ex_cop_aux),
    .cop_gnt_i       (1'b1),
    .cop_res_i       (shared_cop_res),
    .rf_raddr_o      (ex_rf_raddr),
    .rf_rdata_i      (ex_rf_rdata),
    .rf_we_o         (ex_rf_we),
    .rf_waddr_o      (ex_rf_waddr),
    .dmem_req_o      (ex_dmem_req),
    .dmem_we_o       (ex_dmem_we),
    .dmem_addr_o     (ex_dmem_addr),
    .dmem_gnt_i      (ex_dmem_gnt),
    .dmem_rdata_i    (ex_dmem_rdata),
    .xfer_req_o      (ex_xfer_req),
    .xfer_dst_o      (ex_xfer_dst),
    .xfer_gnt_i      (ex_xfer_gnt)
  );

  // ------------------------------------------------------------------ sticky status
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rxdrop_q <= '0; txunder_q <= '0; rxstall_q <= '0; txstall_q <= '0; txover_q <= '0; rxunder_q <= '0;
      conflict_q <= '0;
    end else begin
      rxdrop_q   <= rxdrop_q   | ev_rxdrop;
      txunder_q  <= txunder_q  | ev_txunder;
      rxstall_q  <= rxstall_q  | ev_rxstall;
      txstall_q  <= txstall_q  | ev_txstall;
      txover_q   <= txover_q   | ev_txover;
      rxunder_q  <= rxunder_q  | ev_rxunder;
      conflict_q <= conflict_q | conflict_hit;
      if (req_wr && sel_glob) begin
        if (a12 == A_FDEBUG) begin
          rxdrop_q  <= (rxdrop_q  | ev_rxdrop)  & ~NUM_SM'(wd[7:0]);
          txunder_q <= (txunder_q | ev_txunder) & ~NUM_SM'(wd[15:8]);
          rxstall_q <= (rxstall_q | ev_rxstall) & ~NUM_SM'(wd[23:16]);
          txstall_q <= (txstall_q | ev_txstall) & ~NUM_SM'(wd[31:24]);
        end
        if (a12 == A_FDEBUG2) begin
          txover_q  <= (txover_q  | ev_txover)  & ~NUM_SM'(wd[7:0]);
          rxunder_q <= (rxunder_q | ev_rxunder) & ~NUM_SM'(wd[15:8]);
        end
        if (a12 == A_CONFLICT) conflict_q <= (conflict_q | conflict_hit) & ~PIO_PINS'(wd);
      end
    end
  end

  // ------------------------------------------------------------------ global registers
  wire [31:0] m_en      = merge(32'(sm_en_q), wd, ws);
  wire [31:0] dbg_sel_m = merge(32'(dbg_sm_q), wd, ws);
  wire [31:0] m_sync    = merge(32'(sync_bypass_q), wd, ws);
  wire [31:0] m_loop    = merge(32'(loopback_q), wd, ws);
  wire [31:0] m_pen     = merge(32'(pull_en_q), wd, ws);
  wire [31:0] m_ien0    = merge(unpack_int17(int_en_q[0]), wd, ws) & INT_VALID_MASK;
  wire [31:0] m_ien1    = merge(unpack_int17(int_en_q[1]), wd, ws) & INT_VALID_MASK;
  wire [31:0] m_ifrc0   = merge(unpack_int17(int_force_q[0]), wd, ws) & INT_VALID_MASK;
  wire [31:0] m_ifrc1   = merge(unpack_int17(int_force_q[1]), wd, ws) & INT_VALID_MASK;

  wire _unused_glob_m = &{1'b0, m_en[31:NUM_SM], dbg_sel_m[31:0], dbg_sm_q[3],
                          m_sync[31:PIO_PINS], m_loop[31:PIO_PINS],
                          m_pen[31:PIO_PINS], m_ien0, m_ien1, m_ifrc0, m_ifrc1, sm_tick_vec,
                          sm_fast_active, sm_want_exec};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sm_en_q       <= '0;
      int_en_q[0]   <= '0; int_en_q[1] <= '0;
      int_force_q[0]<= '0; int_force_q[1] <= '0;
      sync_bypass_q <= '0; loopback_q <= '0; pull_en_q <= '0;
      dbg_sm_q      <= '0;
      cyc_q         <= '0;
      v2_isa_en_q   <= HYPER_V2_EN;
      icg_en_q      <= 1'b1;
      aux_tick_en_q <= 1'b0;
      ext_evt_en_q  <= 8'd0;
    end else begin
      cyc_q <= cyc_q + 20'd1;
      if (req_wr && sel_glob) begin
        unique case (a12)
          A_SM_EN:       sm_en_q <= NUM_SM'(m_en);
          A_SM_START:    sm_en_q <= sm_en_q | NUM_SM'(wd[7:0]);
          A_INT_EN0:     int_en_q[0] <= pack_int17(m_ien0);
          A_INT_EN1:     int_en_q[1] <= pack_int17(m_ien1);
          A_INT_FORCE0:  int_force_q[0] <= pack_int17(m_ifrc0);
          A_INT_FORCE1:  int_force_q[1] <= pack_int17(m_ifrc1);
          A_SYNC_BYPASS: sync_bypass_q <= PIO_PINS'(m_sync);
          A_LOOPBACK:    loopback_q    <= PIO_PINS'(m_loop);
          A_PULL_EN:     pull_en_q     <= PIO_PINS'(m_pen);
          A_PULL_UP:     ;
          A_DBG_SEL:     dbg_sm_q      <= DBG_MUX_EN ? dbg_sel_m[7:0] : 8'd0;
          A_V2_CTRL: if (HYPER_V2_EN) begin
            if (ws[0]) begin
              v2_isa_en_q   <= wd[0];
              icg_en_q      <= wd[1];
              aux_tick_en_q <= wd[7];
            end
            if (ws[2]) ext_evt_en_q <= wd[23:16];
          end
          default: ;
        endcase
      end
    end
  end

  logic [31:0] int_raw, int_stat0, int_stat1;
  always_comb begin
    int_raw = '0;
    int_raw[7:0] = irq_flags_q;
    for (int s = 0; s < NUM_SM; s++) begin
      int_raw[8  + s] = sm_txl[s];
      int_raw[16 + s] = sm_rxh[s];
      int_raw[24 + s] = rxdrop_q[s] | txunder_q[s];
    end
    int_stat0 = ((int_raw | unpack_int17(int_force_q[0])) & unpack_int17(int_en_q[0]));
    int_stat1 = ((int_raw | unpack_int17(int_force_q[1])) & unpack_int17(int_en_q[1]));
  end

  logic [31:0] fstat, fdebug, fdebug2, glob_rd;
  logic [31:0] dbg_sm_slice [16];
  logic [31:0] dbg_data;
  always_comb begin
    fstat = '0; fdebug = '0; fdebug2 = '0;
    for (int k = 0; k < 16; k++) dbg_sm_slice[k] = '0;
    for (int s = 0; s < NUM_SM; s++) begin
      fstat[s]      = sm_rx_full[s];
      fstat[8 + s]  = sm_rx_empty[s];
      fstat[16 + s] = sm_tx_full[s];
      fstat[24 + s] = sm_tx_empty[s];
      fdebug[s]      = rxdrop_q[s];
      fdebug[8 + s]  = txunder_q[s];
      fdebug[16 + s] = rxstall_q[s];
      fdebug[24 + s] = txstall_q[s];
      fdebug2[s]     = txover_q[s];
      fdebug2[8 + s] = rxunder_q[s];
      for (int k = 0; k < 16; k++) begin
        if (s == int'(dbg_sm_q[2:0])) dbg_sm_slice[k] = dbg_val[s][k];
      end
    end
    dbg_data = dbg_sm_slice[dbg_sm_q[7:4]];
  end

  always_comb begin
    glob_rd = '0;
    unique case (a12)
      A_SM_EN:       glob_rd = 32'(sm_en_q);
      A_FSTAT:       glob_rd = fstat;
      A_FDEBUG:      glob_rd = fdebug;
      A_INT_RAW:     glob_rd = int_raw;
      A_INT_EN0:     glob_rd = CFG_SHADOW_RD_EN ? unpack_int17(int_en_q[0]) : 32'd0;
      A_INT_EN1:     glob_rd = CFG_SHADOW_RD_EN ? unpack_int17(int_en_q[1]) : 32'd0;
      A_INT_FORCE0:  glob_rd = CFG_SHADOW_RD_EN ? unpack_int17(int_force_q[0]) : 32'd0;
      A_INT_FORCE1:  glob_rd = CFG_SHADOW_RD_EN ? unpack_int17(int_force_q[1]) : 32'd0;
      A_INT_STAT0:   glob_rd = int_stat0;
      A_INT_STAT1:   glob_rd = int_stat1;
      A_IRQ_FLAGS:   glob_rd = 32'(irq_flags_q);
      A_FDEBUG2:     glob_rd = CFG_SHADOW_RD_EN ? fdebug2 : 32'd0;
      A_SYNC_BYPASS: glob_rd = CFG_SHADOW_RD_EN ? 32'(sync_bypass_q) : 32'd0;
      A_LOOPBACK:    glob_rd = CFG_SHADOW_RD_EN ? 32'(loopback_q) : 32'd0;
      A_CONFLICT:    glob_rd = 32'(conflict_q);
      A_PIN_IN:      glob_rd = pin_in32;
      A_PIN_OUT:     glob_rd = 32'(pad_o_w);
      A_PIN_OE:      glob_rd = 32'(pad_oe_w);
      A_PULL_EN:     glob_rd = 32'(pull_en_q);
      A_PULL_UP:     glob_rd = 32'd0;
      A_ID:          glob_rd = 32'h504F_0001;
      A_CONFIG:      glob_rd = {16'(IMEM_DEPTH), 2'd0, 6'(PIO_PINS), 4'd0, 4'(NUM_SM)};
      A_CYCLES:      glob_rd = {12'd0, cyc_q};
      A_DBG_SEL:     glob_rd = DBG_MUX_EN ? 32'(dbg_sm_q) : 32'd0;
      A_DBG_DATA:    glob_rd = DBG_MUX_EN ? dbg_data : 32'd0;
      A_V2_CAP:      glob_rd = HYPER_V2_EN ? {16'h4850, 8'h21, 4'(DMEM_WORDS >> 6), 2'd0, icg_en_q, v2_isa_en_q} : 32'd0;
      A_V2_CTRL:     glob_rd = HYPER_V2_EN ? {8'd0, ext_evt_en_q, 8'd0, aux_tick_en_q, 5'd0, icg_en_q, v2_isa_en_q} : 32'd0;
      A_V2_STAT:     glob_rd = HYPER_V2_EN ? {16'd0, 8'(sm_icg_gated), 8'(sm_brk_hit)} : 32'd0;
      default:       glob_rd = '0;
    endcase
  end

  logic glob_known;
  always_comb begin
    unique case (a12)
      A_SM_EN, A_SM_RESTART, A_CLK_RESTART, A_SM_START, A_FSTAT, A_FDEBUG, A_INT_RAW, A_INT_EN0, A_INT_EN1,
      A_INT_FORCE0, A_INT_FORCE1, A_INT_STAT0, A_INT_STAT1, A_IRQ_FLAGS, A_IRQ_SET, A_FDEBUG2, A_SYNC_BYPASS,
      A_LOOPBACK, A_CONFLICT, A_PIN_IN, A_PIN_OUT, A_PIN_OE, A_PULL_EN, A_PULL_UP, A_ID, A_CONFIG, A_CYCLES,
      A_DBG_SEL, A_DBG_DATA: glob_known = 1'b1;
      A_V2_CAP, A_V2_CTRL, A_V2_STAT: glob_known = HYPER_V2_EN;
      default: glob_known = 1'b0;
    endcase
  end

  logic [31:0] sm_rd_mux, smv2_rd_mux;
  always_comb begin
    logic [19:0]          s_clkdiv, s_shift;
    logic [23:0]          s_wrap;
    logic [29:0]          s_pinctrl;
    logic [31:0]          s_inctrl, s_fr_rdata, s_rxf_raw, s_rxf_x1, s_rxf_cpu;
    logic [PIO_PINS-1:0]  s_pinmask;
    logic                 s_rxf_zero;
    logic [24:0]          s_inj;
    logic [28:0]          s_status;
    logic [7:0]           s_cycles, s_stalls;
    logic [15:0]          s_v2_cfg;
    logic [12:0]          s_fthr;
    logic [16:0]          s_crc_init, s_crc_xor;
    logic [31:0]          s_crc_val;
    logic [3:0]           s_v2_stat;

    s_clkdiv   = '0; s_wrap     = '0; s_shift    = '0; s_pinctrl  = '0;
    s_inctrl   = '0; s_pinmask  = '0; s_fr_rdata = '0;
    s_rxf_zero = 1'b1; s_inj    = '0; s_status   = '0; s_cycles   = '0;
    s_stalls   = '0; s_fthr     = '0; s_v2_cfg   = '0; s_crc_init = '0;
    s_crc_xor  = '0; s_crc_val  = '0; s_v2_stat  = '0;

    for (int s = 0; s < NUM_SM; s++) begin
      if (sm_ok && (s == int'(sm_sel))) begin
        s_clkdiv   = arr_clkdiv[s];
        s_wrap     = arr_wrap[s];
        s_shift    = arr_shift[s];
        s_pinctrl  = arr_pinctrl[s];
        s_inctrl   = arr_inctrl[s];
        s_pinmask  = arr_pinmask[s];
        s_fr_rdata = arr_fr_rdata[s];
        s_rxf_zero = arr_rxf_zero[s];
        s_inj      = arr_inj[s];
        s_status   = arr_status[s];
        s_cycles   = arr_cycles[s];
        s_stalls   = arr_stalls[s];
        s_fthr     = arr_fthr[s];
      end
      if (smv2_ok && (s == int'(smv2_sel))) begin
        s_v2_cfg   = arr_v2_cfg[s];
        s_crc_init = arr_crc_init[s];
        s_crc_xor  = arr_crc_xor[s];
        s_crc_val  = arr_crc_val[s];
        s_v2_stat  = arr_v2_stat[s];
      end
    end

    s_rxf_raw = s_rxf_zero ? 32'd0 : s_fr_rdata;
    s_rxf_x1  = s_shift[8] ? bswap32(s_rxf_raw) : s_rxf_raw;
    s_rxf_cpu = s_shift[9] ? rev32(s_rxf_x1)    : s_rxf_x1;

    sm_rd_mux = 32'd0;
    if (sm_ok) begin
      unique case (sm_reg)
        4'(R_CLKDIV):  sm_rd_mux = CFG_SHADOW_RD_EN ? {12'd0, s_clkdiv} : 32'd0;
        4'(R_WRAP):    sm_rd_mux = CFG_SHADOW_RD_EN ? {8'd0, s_wrap} : 32'd0;
        4'(R_SHIFT):   sm_rd_mux = CFG_SHADOW_RD_EN ? {12'd0, s_shift} : 32'd0;
        4'(R_PINCTRL): sm_rd_mux = CFG_SHADOW_RD_EN ? {2'd0, s_pinctrl} : 32'd0;
        4'(R_INCTRL):  sm_rd_mux = CFG_SHADOW_RD_EN ? s_inctrl : 32'd0;
        4'(R_PINMASK): sm_rd_mux = CFG_SHADOW_RD_EN ? 32'(s_pinmask) : 32'd0;
        4'(R_RXF):     sm_rd_mux = s_rxf_cpu;
        4'(R_INSTR):   sm_rd_mux = CFG_SHADOW_RD_EN ? {s_inj[24], 7'd0, s_inj[23:0]} : 32'd0;
        4'(R_STATUS):  sm_rd_mux = {3'd0, s_status};
        4'(R_CYCLES):  sm_rd_mux = {24'd0, s_cycles};
        4'(R_STALLS):  sm_rd_mux = {24'd0, s_stalls};
        4'(R_FTHR):    sm_rd_mux = CFG_SHADOW_RD_EN ? {19'd0, s_fthr} : 32'd0;
        default:       sm_rd_mux = 32'd0;
      endcase
    end

    smv2_rd_mux = 32'd0;
    if (smv2_ok) begin
      unique case (smv2_reg)
        3'd0:    smv2_rd_mux = {16'd0, s_v2_cfg};
        3'd1:    smv2_rd_mux = CFG_SHADOW_RD_EN ? {{16{s_crc_init[16]}}, s_crc_init[15:0]} : 32'd0;
        3'd2:    smv2_rd_mux = CFG_SHADOW_RD_EN ? {{16{s_crc_xor[16]}},  s_crc_xor[15:0]}  : 32'd0;
        3'd3:    smv2_rd_mux = s_crc_val;
        3'd4:    smv2_rd_mux = {28'd0, s_v2_stat};
        default: smv2_rd_mux = 32'd0;
      endcase
    end
  end

  wire _unused_cfg_shadow = CFG_SHADOW_RD_EN ? 1'b0 :
    &{1'b0, arr_clkdiv, arr_wrap, arr_pinctrl, arr_inctrl, arr_pinmask,
      arr_inj, arr_fthr, arr_crc_init, arr_crc_xor, fdebug2};

  always_comb begin
    csr_rsp_o.ready = 1'b1;
    csr_rsp_o.err   = 1'b0;
    csr_rsp_o.rdata = '0;
    if (sel_glob) begin
      csr_rsp_o.rdata = glob_rd;
      csr_rsp_o.err   = req_v && !glob_known;
    end else if (sel_smr) begin
      csr_rsp_o.rdata = sm_rd_mux;
      csr_rsp_o.err   = req_v && !sm_ok;
    end else if (sel_smv2) begin
      csr_rsp_o.rdata = smv2_rd_mux;
      csr_rsp_o.err   = req_v && !smv2_ok;
    end else if (sel_imem) begin
      csr_rsp_o.rdata = (IMEM_RD_EN && imem_ok) ? {8'd0, imem_q[imem_wi[ABITS-1:0]]} : '0;
      csr_rsp_o.err   = req_v && !imem_ok;
    end else if (sel_dmem) begin
      csr_rsp_o.ready = req_rd ? (!dmem_ok || csr_dmem_rd_q) : 1'b1;
      csr_rsp_o.rdata = (dmem_ok && csr_dmem_rd_q) ? dmem_sram_rdata : 32'd0;
      csr_rsp_o.err   = req_v && !dmem_ok;
    end else begin
      csr_rsp_o.err   = req_v;
    end
  end

  assign irq_o          = {|int_stat1, |int_stat0};
  assign pin_conflict_o = conflict_q;

`ifdef FORMAL_PIN_ARB
  reg f_core_past = 1'b0;
  always_ff @(posedge clk_i) f_core_past <= 1'b1;

  for (genvar fp = 0; fp < PIO_PINS; fp++) begin : g_f_pin_arb
    wire fd0 = sm_oe[0][fp] & sm_permit[0][fp];
    wire fd1 = sm_oe[1][fp] & sm_permit[1][fp];
    wire fd2 = sm_oe[2][fp] & sm_permit[2][fp];
    wire [1:0] fcnt = {1'b0, fd0} + {1'b0, fd1} + {1'b0, fd2};
    wire fexp_oe  = fd0 | fd1 | fd2;
    wire fexp_val = fd2 ? sm_lvl[2][fp] : (fd1 ? sm_lvl[1][fp] : (fd0 ? sm_lvl[0][fp] : 1'b0));
    wire fexp_hit = (fcnt >= 2'd2);

    always_ff @(posedge clk_i) begin
      if (f_core_past && rst_ni) begin
        assert (pad_oe_w[fp]     == fexp_oe);
        assert (pad_o_w[fp]      == fexp_val);
        assert (conflict_hit[fp] == fexp_hit);
      end
      if (f_core_past && rst_ni && $past(rst_ni)) begin
        if ($past(req_wr && sel_glob && (a12 == A_CONFLICT))) begin
          assert (conflict_q[fp] == (($past(conflict_q[fp]) | $past(fexp_hit)) & ~$past(wd[fp])));
        end else begin
          assert (conflict_q[fp] == ($past(conflict_q[fp]) | $past(fexp_hit)));
        end
      end
    end
  end
`endif

`ifdef FORMAL_ISOLATION
  (* anyconst *) logic [23:0] f_iso_imem0;
  (* anyconst *) logic [23:0] f_iso_imem1;
  (* anyconst *) logic [23:0] f_iso_imem2;
  (* anyconst *) logic [23:0] f_iso_imem3;
  always @(*) begin
    assume (f_iso_imem0[15:12] != 4'hB && f_iso_imem0[15:12] != 4'hE && f_iso_imem0[15:12] != 4'h1 && f_iso_imem0[15:12] != 4'hF && f_iso_imem0[15:12] != 4'h0);
    assume (f_iso_imem1[15:12] != 4'hB && f_iso_imem1[15:12] != 4'hE && f_iso_imem1[15:12] != 4'h1 && f_iso_imem1[15:12] != 4'hF && f_iso_imem1[15:12] != 4'h0);
    assume (f_iso_imem2[15:12] != 4'hB && f_iso_imem2[15:12] != 4'hE && f_iso_imem2[15:12] != 4'h1 && f_iso_imem2[15:12] != 4'hF && f_iso_imem2[15:12] != 4'h0);
    assume (f_iso_imem3[15:12] != 4'hB && f_iso_imem3[15:12] != 4'hE && f_iso_imem3[15:12] != 4'h1 && f_iso_imem3[15:12] != 4'hF && f_iso_imem3[15:12] != 4'h0);
    assume (imem_q[0] == f_iso_imem0);
    assume (imem_q[1] == f_iso_imem1);
    assume (imem_q[2] == f_iso_imem2);
    assume (imem_q[3] == f_iso_imem3);
    assume ((sm_oe[1][3:0] & sm_permit[1][3:0]) == 4'h0);
    if (NUM_SM > 2) assume ((sm_oe[2][3:0] & sm_permit[2][3:0]) == 4'h0);
    assume (g_sm[0].wrap_top_q <= ABITS'(3));
    assume (g_sm[0].wrap_bot_q <= ABITS'(3));
    assume (g_sm[0].entry_q    <= ABITS'(3));
  end
`endif

  wire _unused_top_core = &{1'b0, sm_off[11:9], sm_off[1:0]};

endmodule : pio_core
