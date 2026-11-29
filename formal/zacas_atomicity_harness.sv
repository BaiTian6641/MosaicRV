// ============================================================================
// formal/zacas_atomicity_harness.sv -- Wave 13B-5 formal harness for:
//   1. Zacas (amocas.{b,h,w,d}) strict atomicity, zero store leak on compare
//      miss, neighboring-byte isolation, exact sign-extension, and exact
//      exception priority (misaligned > PMP > bus fault) on `mosaic_amo_unit`.
//   2. Zabha + Zaamo exhaustive combinational ALU proof across all 9 standard
//      AMO ops x 4 widths (.b/.h/.w/.d) x all naturally aligned byte lanes on
//      `mosaic_amo_alu`.
//
// Negative control:
//   With -DMOSAIC_ZACAS_MUTANT_NONATOMIC_CMP, `mosaic_amo_unit` releases
//   `cas_lock_o` for one cycle between the read response and the swap write.
//   An unconstrained competing writer mutates memory during that unlocked gap,
//   causing assertion P1 (`mem_q == rd_mem_q` on CAS write) to FAIL.
// ============================================================================

`default_nettype none
`resetall

`include "mosaic_cfg_pkg.svh"
`include "mosaic_uop_pkg.sv"
`include "mosaic_amo_alu.sv"
`include "mosaic_amo_unit.sv"

module zacas_atomicity_harness (
    input  wire        clk,
    input  wire        rst,

    // Unconstrained Zacas CAS request inputs
    input  wire        cas_req_valid_i,
    input  wire [63:0] cas_req_addr_i,
    input  wire [63:0] cas_req_tval_i,
    input  wire [2:0]  cas_req_size_i,
    input  wire [63:0] cas_req_swap_i,
    input  wire [63:0] cas_req_exp_i,
    input  wire        cas_req_aq_i,
    input  wire        cas_req_rl_i,
    input  wire        cas_req_pmp_deny_i,
    input  wire        cas_rsp_ready_i,

    // Unconstrained memory handshake / fault injection
    input  wire        mem_req_ready_i,
    input  wire        mem_rsp_deliver_i,
    input  wire        mem_bus_fault_i,

    // Competing external writer (allowed whenever !cas_lock_o)
    input  wire        ext_we_i,
    input  wire [7:0]  ext_wstrb_i,
    input  wire [63:0] ext_wdata_i,

    // Unconstrained combinational Zabha/Zaamo ALU verification inputs
    input  wire [3:0]  zabha_op_i,
    input  wire [2:0]  zabha_size_i,
    input  wire [2:0]  zabha_lane_i,
    input  wire [63:0] zabha_old_win_i,
    input  wire [63:0] zabha_operand_i
);

  // ==========================================================================
  // Golden reference helper functions
  // ==========================================================================
  function automatic logic ref_is_misaligned(input logic [2:0] sz, input logic [2:0] lane);
    begin
      case (sz)
        mosaic_pkg::SZ_BYTE: ref_is_misaligned = 1'b0;
        mosaic_pkg::SZ_HALF: ref_is_misaligned = lane[0];
        mosaic_pkg::SZ_WORD: ref_is_misaligned = |lane[1:0];
        default:             ref_is_misaligned = |lane[2:0];
      endcase
    end
  endfunction

  function automatic logic [7:0] ref_wstrb(input logic [2:0] sz, input logic [2:0] lane);
    begin
      case (sz)
        mosaic_pkg::SZ_BYTE: ref_wstrb = 8'h01 << lane;
        mosaic_pkg::SZ_HALF: ref_wstrb = 8'h03 << lane;
        mosaic_pkg::SZ_WORD: ref_wstrb = 8'h0F << lane;
        default:             ref_wstrb = 8'hFF;
      endcase
    end
  endfunction

  function automatic logic [63:0] ref_sext_old(input logic [63:0] win,
                                               input logic [2:0]  sz,
                                               input logic [2:0]  lane);
    logic [63:0] sh;
    begin
      sh = win >> {lane, 3'b000};
      case (sz)
        mosaic_pkg::SZ_BYTE: ref_sext_old = {{56{sh[7]}},  sh[7:0]};
        mosaic_pkg::SZ_HALF: ref_sext_old = {{48{sh[15]}}, sh[15:0]};
        mosaic_pkg::SZ_WORD: ref_sext_old = {{32{sh[31]}}, sh[31:0]};
        default:             ref_sext_old = sh;
      endcase
    end
  endfunction

  function automatic logic ref_cas_match(input logic [63:0] win,
                                         input logic [63:0] exp_val,
                                         input logic [2:0]  sz,
                                         input logic [2:0]  lane);
    logic [63:0] sh;
    begin
      sh = win >> {lane, 3'b000};
      case (sz)
        mosaic_pkg::SZ_BYTE: ref_cas_match = (sh[7:0]  == exp_val[7:0]);
        mosaic_pkg::SZ_HALF: ref_cas_match = (sh[15:0] == exp_val[15:0]);
        mosaic_pkg::SZ_WORD: ref_cas_match = (sh[31:0] == exp_val[31:0]);
        default:             ref_cas_match = (sh       == exp_val);
      endcase
    end
  endfunction

  function automatic logic [63:0] ref_cas_new_win(input logic [63:0] win,
                                                  input logic [63:0] swap_val,
                                                  input logic [2:0]  sz,
                                                  input logic [2:0]  lane);
    logic [63:0] mask;
    begin
      case (sz)
        mosaic_pkg::SZ_BYTE: mask = 64'h0000_0000_0000_00FF;
        mosaic_pkg::SZ_HALF: mask = 64'h0000_0000_0000_FFFF;
        mosaic_pkg::SZ_WORD: mask = 64'h0000_0000_FFFF_FFFF;
        default:             mask = 64'hFFFF_FFFF_FFFF_FFFF;
      endcase
      ref_cas_new_win = (win & ~(mask << {lane, 3'b000})) |
                        ((swap_val & mask) << {lane, 3'b000});
    end
  endfunction

  // ==========================================================================
  // Part A: Exhaustive combinational Zabha + Zaamo ALU verification
  //         (enabled under FORMAL_ZABHA_ALU for fast 1-step exhaustive proof)
  // ==========================================================================
`ifdef FORMAL_ZABHA_ALU
  wire [63:0] zabha_new_win_w;

  mosaic_amo_alu u_zabha_alu (
      .op_i      (zabha_op_i),
      .size_i    (zabha_size_i),
      .lane_i    (zabha_lane_i),
      .old_win_i (zabha_old_win_i),
      .operand_i (zabha_operand_i),
      .new_win_o (zabha_new_win_w),
      .cas_en_i  (1'b0),
      .cas_exp_i (64'd0)
  );

  logic [63:0] zabha_old_sh_c;
  logic [63:0] zabha_mask_c;
  logic [63:0] zabha_ref_field_c;
  logic [63:0] zabha_ref_win_c;

  always_comb begin
    zabha_old_sh_c = zabha_old_win_i >> {zabha_lane_i, 3'b000};
    zabha_mask_c   = 64'hFFFF_FFFF_FFFF_FFFF;
    zabha_ref_field_c = zabha_old_sh_c;
    case (zabha_size_i)
      mosaic_pkg::SZ_BYTE: begin
        logic [7:0] a8, b8, r8;
        a8 = zabha_old_sh_c[7:0];
        b8 = zabha_operand_i[7:0];
        case (zabha_op_i)
          mosaic_pkg::AMO_ADD:  r8 = a8 + b8;
          mosaic_pkg::AMO_SWAP: r8 = b8;
          mosaic_pkg::AMO_XOR:  r8 = a8 ^ b8;
          mosaic_pkg::AMO_AND:  r8 = a8 & b8;
          mosaic_pkg::AMO_OR:   r8 = a8 | b8;
          mosaic_pkg::AMO_MIN:  r8 = ($signed(a8) < $signed(b8)) ? a8 : b8;
          mosaic_pkg::AMO_MAX:  r8 = ($signed(a8) > $signed(b8)) ? a8 : b8;
          mosaic_pkg::AMO_MINU: r8 = (a8 < b8) ? a8 : b8;
          mosaic_pkg::AMO_MAXU: r8 = (a8 > b8) ? a8 : b8;
          default:              r8 = a8;
        endcase
        zabha_mask_c      = 64'h0000_0000_0000_00FF;
        zabha_ref_field_c = {56'd0, r8};
      end
      mosaic_pkg::SZ_HALF: begin
        logic [15:0] a16, b16, r16;
        a16 = zabha_old_sh_c[15:0];
        b16 = zabha_operand_i[15:0];
        case (zabha_op_i)
          mosaic_pkg::AMO_ADD:  r16 = a16 + b16;
          mosaic_pkg::AMO_SWAP: r16 = b16;
          mosaic_pkg::AMO_XOR:  r16 = a16 ^ b16;
          mosaic_pkg::AMO_AND:  r16 = a16 & b16;
          mosaic_pkg::AMO_OR:   r16 = a16 | b16;
          mosaic_pkg::AMO_MIN:  r16 = ($signed(a16) < $signed(b16)) ? a16 : b16;
          mosaic_pkg::AMO_MAX:  r16 = ($signed(a16) > $signed(b16)) ? a16 : b16;
          mosaic_pkg::AMO_MINU: r16 = (a16 < b16) ? a16 : b16;
          mosaic_pkg::AMO_MAXU: r16 = (a16 > b16) ? a16 : b16;
          default:              r16 = a16;
        endcase
        zabha_mask_c      = 64'h0000_0000_0000_FFFF;
        zabha_ref_field_c = {48'd0, r16};
      end
      mosaic_pkg::SZ_WORD: begin
        logic [31:0] a32, b32, r32;
        a32 = zabha_old_sh_c[31:0];
        b32 = zabha_operand_i[31:0];
        case (zabha_op_i)
          mosaic_pkg::AMO_ADD:  r32 = a32 + b32;
          mosaic_pkg::AMO_SWAP: r32 = b32;
          mosaic_pkg::AMO_XOR:  r32 = a32 ^ b32;
          mosaic_pkg::AMO_AND:  r32 = a32 & b32;
          mosaic_pkg::AMO_OR:   r32 = a32 | b32;
          mosaic_pkg::AMO_MIN:  r32 = ($signed(a32) < $signed(b32)) ? a32 : b32;
          mosaic_pkg::AMO_MAX:  r32 = ($signed(a32) > $signed(b32)) ? a32 : b32;
          mosaic_pkg::AMO_MINU: r32 = (a32 < b32) ? a32 : b32;
          mosaic_pkg::AMO_MAXU: r32 = (a32 > b32) ? a32 : b32;
          default:              r32 = a32;
        endcase
        zabha_mask_c      = 64'h0000_0000_FFFF_FFFF;
        zabha_ref_field_c = {32'd0, r32};
      end
      default: begin
        logic [63:0] a64, b64, r64;
        a64 = zabha_old_sh_c;
        b64 = zabha_operand_i;
        case (zabha_op_i)
          mosaic_pkg::AMO_ADD:  r64 = a64 + b64;
          mosaic_pkg::AMO_SWAP: r64 = b64;
          mosaic_pkg::AMO_XOR:  r64 = a64 ^ b64;
          mosaic_pkg::AMO_AND:  r64 = a64 & b64;
          mosaic_pkg::AMO_OR:   r64 = a64 | b64;
          mosaic_pkg::AMO_MIN:  r64 = ($signed(a64) < $signed(b64)) ? a64 : b64;
          mosaic_pkg::AMO_MAX:  r64 = ($signed(a64) > $signed(b64)) ? a64 : b64;
          mosaic_pkg::AMO_MINU: r64 = (a64 < b64) ? a64 : b64;
          mosaic_pkg::AMO_MAXU: r64 = (a64 > b64) ? a64 : b64;
          default:              r64 = a64;
        endcase
        zabha_mask_c      = 64'hFFFF_FFFF_FFFF_FFFF;
        zabha_ref_field_c = r64;
      end
    endcase
    zabha_ref_win_c = (zabha_old_win_i & ~(zabha_mask_c << {zabha_lane_i, 3'b000})) |
                      ((zabha_ref_field_c & zabha_mask_c) << {zabha_lane_i, 3'b000});
  end
`endif

  // ==========================================================================
  // Part B: Stateful Zacas CAS Engine DUT + Atomic Memory Environment
  // ==========================================================================
  wire                       cas_req_ready_w;
  wire                       cas_rsp_valid_w;
  mosaic_uop_pkg::lsu_rsp_t  cas_rsp_w;
  wire                       cas_mem_req_valid_w;
  mosaic_uop_pkg::mem_req_t  cas_mem_req_w;
  wire                       cas_mem_rsp_ready_w;
  wire                       cas_busy_w;
  wire                       cas_lock_w;
  mosaic_uop_pkg::uop_id_t   cas_id_w;

  mosaic_uop_pkg::mem_rsp_t  cas_mem_rsp_c;
  reg                        mem_rsp_pending_q;
  reg [63:0]                 mem_rsp_data_q;
  reg                        mem_rsp_fault_q;

  // Bounded-wait fairness on memory & response handshakes (0 or 1 stall cycle
  // per handshake): covers all zero-stall and backpressured timings while
  // ensuring every transaction terminates within < 12 cycles for k-induction.
  reg                        req_stall_q;
  reg                        rsp_stall_q;
  reg                        done_stall_q;

  wire eff_mem_req_ready_w = mem_req_ready_i || req_stall_q;
  wire eff_mem_rsp_deliv_w = mem_rsp_deliver_i || rsp_stall_q;
  wire eff_cas_rsp_ready_w = cas_rsp_ready_i || done_stall_q;

  wire cas_mem_rsp_valid_w = mem_rsp_pending_q && eff_mem_rsp_deliv_w;

  always_comb begin
    cas_mem_rsp_c.rdata = mem_rsp_data_q;
    cas_mem_rsp_c.fault = mem_rsp_fault_q;
  end

  mosaic_uop_pkg::uop_id_t   cas_req_id_c;
  always_comb begin
    cas_req_id_c = '0;
    cas_req_id_c.rob_index = 4'd3;
  end

  wire cas_mem_req_ready_w = eff_mem_req_ready_w && !mem_rsp_pending_q;

  mosaic_amo_unit u_dut (
      .clk                 (clk),
      .rst                 (rst),
      .alloc_valid_i       (1'b0),
      .alloc_id_i          ('0),
      .alloc_op_i          (mosaic_pkg::AMO_ADD),
      .alloc_aq_i          (1'b0),
      .alloc_rl_i          (1'b0),
      .alloc_is_amo_i      (1'b0),
      .alloc_is_lr_i       (1'b0),
      .alloc_is_sc_i       (1'b0),
      .alloc_operand_i     (64'd0),
      .taken_i             (1'b0),
      .flush_i             (1'b0),
      .probe_id_i          ('0),
      .match_o             (),
      .op_o                (),
      .aq_o                (),
      .rl_o                (),
      .is_amo_o            (),
      .is_cas_o            (),
      .is_lr_o             (),
      .is_sc_o             (),
      .operand_o           (),
      .atomic_id_o         (),
      .atomic_valid_o      (),
      .held_is_amo_o       (),
      .held_is_sc_o        (),
      .cas_req_valid_i     (cas_req_valid_i),
      .cas_req_ready_o     (cas_req_ready_w),
      .cas_req_id_i        (cas_req_id_c),
      .cas_req_addr_i      (cas_req_addr_i),
      .cas_req_tval_i      (cas_req_tval_i),
      .cas_req_size_i      (cas_req_size_i),
      .cas_req_swap_i      (cas_req_swap_i),
      .cas_req_exp_i       (cas_req_exp_i),
      .cas_req_aq_i        (cas_req_aq_i),
      .cas_req_rl_i        (cas_req_rl_i),
      .cas_req_pmp_deny_i  (cas_req_pmp_deny_i),
      .cas_rsp_valid_o     (cas_rsp_valid_w),
      .cas_rsp_ready_i     (eff_cas_rsp_ready_w),
      .cas_rsp_o           (cas_rsp_w),
      .cas_mem_req_valid_o (cas_mem_req_valid_w),
      .cas_mem_req_ready_i (cas_mem_req_ready_w),
      .cas_mem_req_o       (cas_mem_req_w),
      .cas_mem_rsp_valid_i (cas_mem_rsp_valid_w),
      .cas_mem_rsp_ready_o (cas_mem_rsp_ready_w),
      .cas_mem_rsp_i       (cas_mem_rsp_c),
      .cas_busy_o          (cas_busy_w),
      .cas_lock_o          (cas_lock_w),
      .cas_id_o            (cas_id_w),
      .busy_o              ()
  );

  // ==========================================================================
  // Formal memory + black-box shadow tracker for active CAS transaction
  // ==========================================================================
  reg        past_valid_q = 1'b0;
  reg [63:0] mem_q;

  reg        txn_active_q;
  reg [63:0] txn_addr_q;
  reg [63:0] txn_tval_q;
  reg [2:0]  txn_size_q;
  reg [63:0] txn_swap_q;
  reg [63:0] txn_exp_q;
  reg        txn_misalign_q;
  reg        txn_pmp_deny_q;
  reg        rd_seen_q;
  reg        rd_fault_q;
  reg [63:0] rd_mem_q;
  reg        wr_seen_q;
  reg        wr_fault_q;

  wire cas_accept_w = cas_req_valid_i && cas_req_ready_w;
  wire mem_fire_w   = cas_mem_req_valid_w && cas_mem_req_ready_w;
  wire rsp_fire_w   = cas_mem_rsp_valid_w && cas_mem_rsp_ready_w;
  wire cas_done_w   = cas_rsp_valid_w && eff_cas_rsp_ready_w;

  function automatic logic [63:0] apply_wstrb(input logic [63:0] old_d,
                                              input logic [63:0] new_d,
                                              input logic [7:0]  strb);
    logic [63:0] res;
    integer b;
    begin
      res = old_d;
      for (b = 0; b < 8; b = b + 1) begin
        if (strb[b]) res[b*8 +: 8] = new_d[b*8 +: 8];
      end
      apply_wstrb = res;
    end
  endfunction

  always @(posedge clk) begin
    past_valid_q <= 1'b1;
    if (rst) begin
      mem_q             <= 64'h0123_4567_89AB_CDEF;
      mem_rsp_pending_q <= 1'b0;
      mem_rsp_data_q    <= 64'd0;
      mem_rsp_fault_q   <= 1'b0;
      req_stall_q       <= 1'b0;
      rsp_stall_q       <= 1'b0;
      done_stall_q      <= 1'b0;
      txn_active_q      <= 1'b0;
      txn_addr_q        <= 64'd0;
      txn_tval_q        <= 64'd0;
      txn_size_q        <= 3'd0;
      txn_swap_q        <= 64'd0;
      txn_exp_q         <= 64'd0;
      txn_misalign_q    <= 1'b0;
      txn_pmp_deny_q    <= 1'b0;
      rd_seen_q         <= 1'b0;
      rd_fault_q        <= 1'b0;
      rd_mem_q          <= 64'd0;
      wr_seen_q         <= 1'b0;
      wr_fault_q        <= 1'b0;
    end else begin
      // Bounded handshake stall trackers
      req_stall_q  <= cas_mem_req_valid_w && !cas_mem_req_ready_w;
      rsp_stall_q  <= mem_rsp_pending_q && !rsp_fire_w;
      done_stall_q <= cas_rsp_valid_w && !cas_done_w;

      // Memory beat acceptance + competing external writer when !cas_lock_w
      if (mem_fire_w) begin
        mem_rsp_pending_q <= 1'b1;
        mem_rsp_fault_q   <= mem_bus_fault_i;
        if (!cas_mem_req_w.we) begin
          mem_rsp_data_q <= mem_q;
          rd_seen_q      <= 1'b1;
          rd_fault_q     <= mem_bus_fault_i;
          rd_mem_q       <= mem_q;
        end else begin
          mem_rsp_data_q <= 64'd0;
          wr_seen_q      <= 1'b1;
          wr_fault_q     <= mem_bus_fault_i;
          if (!mem_bus_fault_i) begin
            mem_q <= apply_wstrb(mem_q, cas_mem_req_w.wdata, cas_mem_req_w.wstrb);
          end
        end
      end else begin
        if (rsp_fire_w) begin
          mem_rsp_pending_q <= 1'b0;
        end
        // Unconstrained competing hart may write memory whenever the bus is NOT locked!
        if (!cas_lock_w && ext_we_i) begin
          mem_q <= apply_wstrb(mem_q, ext_wdata_i, ext_wstrb_i);
        end
      end

      // Shadow transaction lifecycle
      if (cas_accept_w) begin
        txn_active_q   <= 1'b1;
        txn_addr_q     <= cas_req_addr_i;
        txn_tval_q     <= cas_req_tval_i;
        txn_size_q     <= cas_req_size_i;
        txn_swap_q     <= cas_req_swap_i;
        txn_exp_q      <= cas_req_exp_i;
        txn_misalign_q <= ref_is_misaligned(cas_req_size_i, cas_req_addr_i[2:0]);
        txn_pmp_deny_q <= cas_req_pmp_deny_i;
        rd_seen_q      <= 1'b0;
        rd_fault_q     <= 1'b0;
        rd_mem_q       <= 64'd0;
        wr_seen_q      <= 1'b0;
        wr_fault_q     <= 1'b0;
      end else if (cas_done_w) begin
        txn_active_q   <= 1'b0;
      end
    end
  end

  // ==========================================================================
  // Formal assumptions & safety/atomicity assertions
  // ==========================================================================
  always @(posedge clk) begin
    if (!past_valid_q) begin
      assume(rst);
    end else begin
      assume(!rst);

      // Valid scalar sizes (.b/.h/.w/.d) and single-doubleword target address
      assume(cas_req_size_i <= mosaic_pkg::SZ_DBL);
      assume(cas_req_addr_i[63:3] == 61'd0);

`ifdef FORMAL_ZABHA_ALU
      // Valid Zabha/Zaamo combinational verification inputs (all 9 ops x 4 aligned widths)
      assume(zabha_op_i <= 4'd8);
      assume(zabha_size_i <= mosaic_pkg::SZ_DBL);
      assume(!ref_is_misaligned(zabha_size_i, zabha_lane_i));

      // ------------------------------------------------------------------
      // A1: Exhaustive Zabha + Zaamo ALU exactness & byte-lane isolation
      // ------------------------------------------------------------------
      assert(zabha_new_win_w == zabha_ref_win_c);
`endif

      // ------------------------------------------------------------------
      // P0: Protocol coherence (black-box port invariants)
      // ------------------------------------------------------------------
      assert(txn_active_q == cas_busy_w);
      assert(txn_active_q == cas_lock_w);
      assert(cas_req_ready_w == !cas_busy_w);
      if (!txn_active_q) begin
        assert(!cas_mem_req_valid_w);
        assert(!cas_mem_rsp_ready_w);
        assert(!cas_rsp_valid_w);
        assert(!mem_rsp_pending_q);
      end

      // ------------------------------------------------------------------
      // P1: Strict Zacas atomicity (no competing write between read & write)
      //     KILLS MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP!
      // ------------------------------------------------------------------
      if (cas_mem_req_valid_w && cas_mem_req_w.we) begin
        assert(txn_active_q);
        assert(!txn_misalign_q && !txn_pmp_deny_q);
        assert(rd_seen_q && !rd_fault_q && !wr_seen_q);
        assert(cas_lock_w);
        assert(mem_q == rd_mem_q);
        assert(ref_cas_match(rd_mem_q, txn_exp_q, txn_size_q, txn_addr_q[2:0]));
        assert(cas_mem_req_w.amo == 1'b1);
        assert(cas_mem_req_w.amo_op == mosaic_uop_pkg::AMO_OP_CAS);
        assert(cas_mem_req_w.wstrb == ref_wstrb(txn_size_q, txn_addr_q[2:0]));
        assert(cas_mem_req_w.wdata == ref_cas_new_win(rd_mem_q, txn_swap_q, txn_size_q, txn_addr_q[2:0]));
      end

      // ------------------------------------------------------------------
      // P2 & P3 & P4: Exact completion semantics (zero store leak on miss,
      //               exact sign-ext return, exact fault priority & zero beats)
      // ------------------------------------------------------------------
      if (cas_rsp_valid_w) begin
        assert(txn_active_q);
        assert(!mem_rsp_pending_q);
        assert(cas_rsp_w.tval == txn_tval_q);
        assert(cas_rsp_w.id == cas_req_id_c);
        if (txn_misalign_q) begin
          // Misalignment beats PMP deny and issues ZERO memory beats
          assert(cas_rsp_w.fault == 1'b1);
          assert(cas_rsp_w.cause == mosaic_pkg::EXC_STORE_MISALIGNED);
          assert(cas_rsp_w.data == 64'd0);
          assert(!rd_seen_q && !wr_seen_q);
        end else if (txn_pmp_deny_q) begin
          // PMP deny issues ZERO memory beats
          assert(cas_rsp_w.fault == 1'b1);
          assert(cas_rsp_w.cause == mosaic_pkg::EXC_STORE_ACCESS);
          assert(cas_rsp_w.data == 64'd0);
          assert(!rd_seen_q && !wr_seen_q);
        end else if (rd_fault_q) begin
          assert(cas_rsp_w.fault == 1'b1);
          assert(cas_rsp_w.cause == mosaic_pkg::EXC_STORE_ACCESS);
          assert(cas_rsp_w.data == 64'd0);
          assert(rd_seen_q && !wr_seen_q);
        end else if (wr_fault_q) begin
          assert(cas_rsp_w.fault == 1'b1);
          assert(cas_rsp_w.cause == mosaic_pkg::EXC_STORE_ACCESS);
          assert(cas_rsp_w.data == 64'd0);
          assert(rd_seen_q && wr_seen_q);
        end else begin
          assert(cas_rsp_w.fault == 1'b0);
          assert(rd_seen_q);
          // Exact sign-extended old value returned to rd
          assert(cas_rsp_w.data == ref_sext_old(rd_mem_q, txn_size_q, txn_addr_q[2:0]));
          if (ref_cas_match(rd_mem_q, txn_exp_q, txn_size_q, txn_addr_q[2:0])) begin
            // Compare hit: atomic write occurred and memory holds swapped field
            assert(wr_seen_q);
            assert(mem_q == ref_cas_new_win(rd_mem_q, txn_swap_q, txn_size_q, txn_addr_q[2:0]));
          end else begin
            // Compare miss: ZERO store leak!
            assert(!wr_seen_q);
          end
        end
      end

      // Non-vacuity reachability covers (hit, miss, misaligned fault, PMP fault)
      cover(cas_rsp_valid_w && !cas_rsp_w.fault && wr_seen_q);
      cover(cas_rsp_valid_w && !cas_rsp_w.fault && !wr_seen_q);
      cover(cas_rsp_valid_w && cas_rsp_w.fault && (cas_rsp_w.cause == mosaic_pkg::EXC_STORE_MISALIGNED));
      cover(cas_rsp_valid_w && cas_rsp_w.fault && (cas_rsp_w.cause == mosaic_pkg::EXC_STORE_ACCESS));
    end
  end

endmodule
