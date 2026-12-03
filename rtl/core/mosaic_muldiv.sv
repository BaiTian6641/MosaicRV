// ============================================================================
// mosaic_muldiv -- work package I-012 / Wave 13C-2 (Defect #14):
// Compact 64x16 Radix-4 Booth-CSA Multiplier & Restoring Divider.
//
// Preserves 100% of the I-012 port interface, exact RV64M edge cases
// (div-by-0, INT64_MIN/-1, INT32_MIN/-1, MULW/DIVW/REMW sign-extension),
// operand-independent DIEL timing (Zkt), counter conservation, and every
// `MOSAIC_MULDIV_MUTANT_*` / `MOSAIC_FAST_MUL_MUTANT_*` negative-control hook.
//
// Wave 13C-2 82-bit Carry-Save Microarchitecture (0 `$mul`, 0 `$div`, 0 `$mod`)
// -----------------------------------------------------------------------------
//   1. **64x16 Radix-4 Booth-CSA Multiplier (`fast_mul_en_i=1`: 4 cyc 64b /
//      2 cyc 32b):**
//      * Operands extend at acceptance into signed 65-bit `op_a_r` so `MUL`,
//        `MULH`, `MULHSU`, `MULHU`, and `MULW` share one exact signed/unsigned/
//        mixed datapath with ZERO post-multiply sign-correction subtractors.
//      * Eight Radix-4 Booth digits (`r0..r7`) + unsigned MSB correction (`r8`)
//        + running 66-bit Carry-Save accumulator (`csa_s_r`, `csa_c_r`) sum
//        strictly inside `[0, 2^82)` (positive bias `+2^81` per step eliminates
//        ALL sign extension above bit 81!), compressing in a compact 82-bit
//        5-level 11->2 Wallace 3:2 CSA tree (ZERO wide CPA in the fast loop!).
//      * A tiny 16-bit CPA finalizes the shifted-out low chunk into `prod_lo_r`
//        and saves its 1-bit carry-out (`c_shift_r`) for bit-0 injection next
//        cycle (or into the shared 64-bit output CPA at `ST_DONE`).
//      * For 64-bit fast mode (`!w_r`), the cumulative `+2^81` bias shifts to
//        `+(2^17 + 2^33 + 2^49)` in `P[127:64]`, cancelled cleanly by folding
//        constant `64'hFFFD_FFFD_FFFE_0000` via a 1-level 3:2 CSA at `ST_DONE`
//        (for 32-bit `w_r=1`, shifted biases are `0 mod 2^32`, zero fix needed).
//   2. **Single Shared 67-bit Adder (`u_add1`) across all FSM states:**
//      * `ST_IDLE`        : `|a|` (`acc_a_mag`)
//      * `ST_MUL` (1-bit) : legacy 64/32-cycle DIEL shift-add (`fast_mul_r=0`)
//      * `ST_DIV`         : clean iterative restoring divider (`0` `$div`/`$mod`)
//      * `ST_DONE`        : `MULH*` CPA `(csa_s + csa_c + bias_fix + c_shift)`
//                           AND `DIV`/`REM` two's-complement sign fixup;
//                           `MUL`/`MULW` reads `prod_lo_r` directly (0 adder!).
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

localparam int unsigned MD_ROB_INDEX_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned MD_ROB_GEN_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned MD_UOP_INDEX_W = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;

module mosaic_muldiv (
    input  logic                                clk_i,
    input  logic                                rst_i,

    input  logic                                req_valid_i,
    output logic                                req_ready_o,
    input  mosaic_pkg::md_op_e                  req_op_i,
    input  logic                                req_w_i,
    input  logic [63:0]                         req_a_i,
    input  logic [63:0]                         req_b_i,
    input  logic [MD_ROB_INDEX_W-1:0]           req_rob_index_i,
    input  logic [MD_ROB_GEN_W-1:0]             req_rob_gen_i,
    input  logic [MD_UOP_INDEX_W-1:0]           req_uop_index_i,

    input  logic                                flush_i,

    output logic                                res_valid_o,
    input  logic                                res_ready_i,
    output logic [63:0]                         res_data_o,
    output logic [MD_ROB_INDEX_W-1:0]           res_rob_index_o,
    output logic [MD_ROB_GEN_W-1:0]             res_rob_gen_o,
    output logic [MD_UOP_INDEX_W-1:0]           res_uop_index_o,

    output logic                                o_busy,
    output logic [7:0]                          o_iter,
    output logic [31:0]                         o_accepted_ctr,
    output logic [31:0]                         o_completed_ctr,
    output logic [31:0]                         o_cancelled_ctr,
    output logic [31:0]                         o_killed_res_ctr,
    input  logic                                fast_mul_en_i = 1'b0
);

  // ---------------------------------------------------------------- mutants
`ifdef MOSAIC_MULDIV_MUTANT_FLUSH_IGNORED
  localparam bit MutFlushIgnore = 1'b1;   // flush_i has no effect at all
`else
  localparam bit MutFlushIgnore = 1'b0;
`endif
`ifdef MOSAIC_MULDIV_MUTANT_DROP_UNREADY
  localparam bit MutDropUnready = 1'b1;   // a result leaves DONE without res_ready_i
`else
  localparam bit MutDropUnready = 1'b0;
`endif
`ifdef MOSAIC_MULDIV_MUTANT_RES_STUCK
  localparam bit MutResStuck    = 1'b1;   // the delivered result is never released
`else
  localparam bit MutResStuck    = 1'b0;
`endif
`ifdef MOSAIC_MULDIV_MUTANT_DIV0_ZERO
  localparam bit MutDiv0Zero    = 1'b1;   // divide by zero answers 0, not all ones
`else
  localparam bit MutDiv0Zero    = 1'b0;
`endif
`ifdef MOSAIC_MULDIV_MUTANT_IGNORE_W
  localparam bit MutIgnoreW     = 1'b1;   // a W form runs as a 64-bit operation
`else
  localparam bit MutIgnoreW     = 1'b0;
`endif

  // ----------------------------------------------------------------- state
  typedef enum logic [1:0] {
    ST_IDLE = 2'd0,
    ST_MUL  = 2'd1,
    ST_DIV  = 2'd2,
    ST_DONE = 2'd3
  } state_e;

  state_e             state_r;
  mosaic_pkg::md_op_e op_r;
  logic               w_r;              // working width: 1 = 32-bit W form
  logic [5:0]         last_iter_r;      // terminal iter index (1, 3, 31, or 63)
  logic               last_step_r;      // 1-bit pre-registered terminal-cycle flag
  logic               fast_mul_r;       // latched fast 64x16 Booth-CSA mode
  logic               sig_b_r;          // multiplier b signedness (for Booth MSB)
  logic               booth_prev_r;     // previous Booth-4 overlap bit
  logic               c_shift_r;        // 1-bit carry out of shifted-off low chunk
  logic               q_neg_r, r_neg_r, div_zero_r;
  logic [6:0]         iter_r;           // iterations completed

  logic [MD_ROB_INDEX_W-1:0] id_rob_index_r;
  logic [MD_ROB_GEN_W-1:0]   id_rob_gen_r;
  logic [MD_UOP_INDEX_W-1:0] id_uop_index_r;

  // Compact shared reset-free datapath registers (initialized on every accept):
  //   op_a_r    : signed 65b multiplicand A (MUL) / {1'b0, divisor} (DIV)
  //   csa_s_r   : 66b carry-save sum (fast MUL) / signed acc (1b MUL) / rem (DIV)
  //   csa_c_r   : 66b carry-save carry (fast MUL; 0 in 1b MUL)
  //   prod_lo_r : 64b finalized lower product (MUL) / quotient (DIV)
  //   mplier_r  : 64b multiplier shifting right (MUL) / dividend shifting left (DIV)
  logic [64:0]        op_a_r;
  logic [65:0]        csa_s_r;
  logic [65:0]        csa_c_r;
  logic [63:0]        prod_lo_r;
  logic [63:0]        mplier_r;

  // ------------------------------------------------------------ helpers
  function automatic logic [63:0] mask_w(input logic [63:0] value,
                                         input logic        word);
    mask_w = word ? {32'd0, value[31:0]} : value;
  endfunction

  function automatic logic [63:0] sext32(input logic [31:0] value);
    sext32 = {{32{value[31]}}, value};
  endfunction

  // Compact 82-bit 3:2 Carry-Save Adder (zero carry propagation)
  function automatic logic [81:0] csa32_sum(input logic [81:0] x,
                                            input logic [81:0] y,
                                            input logic [81:0] z);
    csa32_sum = x ^ y ^ z;
  endfunction

  function automatic logic [81:0] csa32_carry(input logic [80:0] x,
                                              input logic [80:0] y,
                                              input logic [80:0] z);
    logic [80:0] maj;
    maj = (x & y) | (y & z) | (x & z);
    csa32_carry = {maj, 1'b0};
  endfunction

  // ------------------------------------------------------- flush arbitration
  logic flush_cancel;
  assign flush_cancel = flush_i && !MutFlushIgnore;

  logic req_fire, res_fire, cancel_fire, kill_fire;
  assign req_fire    = req_valid_i && req_ready_o;
  assign res_fire    = res_valid_o && res_ready_i;
  assign cancel_fire = flush_cancel && ((state_r == ST_MUL) || (state_r == ST_DIV));
  assign kill_fire   = flush_cancel && (state_r == ST_DONE);

  assign req_ready_o = (state_r == ST_IDLE) && !flush_cancel;
  assign res_valid_o = (state_r == ST_DONE) && !flush_cancel;
  assign o_busy      = (state_r != ST_IDLE);
  assign o_iter      = {1'b0, iter_r};

  assign res_rob_index_o = id_rob_index_r;
  assign res_rob_gen_o   = id_rob_gen_r;
  assign res_uop_index_o = id_uop_index_r;

  // ------------------------------------------------- acceptance arithmetic
  logic        acc_w;
  logic        acc_is_mul;
  logic        acc_sig_a, acc_sig_b;
  logic        acc_a_sign, acc_b_sign;
  logic        acc_a_neg, acc_b_neg;
  logic [63:0] acc_a_eff, acc_b_eff;
  logic [63:0] acc_a_inv, acc_a_mag, acc_b_inv, acc_b_mag;
  logic [63:0] acc_dsh;
  logic [64:0] acc_mul_a;
  logic        acc_q_neg, acc_r_neg, acc_div_zero;
  logic [5:0]  acc_last_iter;

  assign acc_w = MutIgnoreW ? 1'b0 : req_w_i;

  always_comb begin : op_signedness
    unique case (req_op_i)
      mosaic_pkg::MD_MUL,
      mosaic_pkg::MD_MULH,
      mosaic_pkg::MD_DIV,
      mosaic_pkg::MD_REM:    begin acc_sig_a = 1'b1; acc_sig_b = 1'b1; end
      mosaic_pkg::MD_MULHSU: begin acc_sig_a = 1'b1; acc_sig_b = 1'b0; end
      default:               begin acc_sig_a = 1'b0; acc_sig_b = 1'b0; end
    endcase
  end

  assign acc_is_mul = (req_op_i == mosaic_pkg::MD_MUL)    ||
                      (req_op_i == mosaic_pkg::MD_MULH)   ||
                      (req_op_i == mosaic_pkg::MD_MULHSU) ||
                      (req_op_i == mosaic_pkg::MD_MULHU);

  // Operand isolation (OI-5): gate req_a_i/req_b_i at acceptance so idle and
  // busy cycles do not toggle the dual 64-bit negation adders or zero-detect.
  logic        acc_en_c;
  logic [63:0] acc_req_a_c, acc_req_b_c;
  assign acc_en_c     = req_valid_i && (state_r == ST_IDLE);
  assign acc_req_a_c  = acc_en_c ? req_a_i : 64'd0;
  assign acc_req_b_c  = acc_en_c ? req_b_i : 64'd0;

  assign acc_a_eff    = acc_w ? {32'd0, acc_req_a_c[31:0]} : acc_req_a_c;
  assign acc_b_eff    = acc_w ? {32'd0, acc_req_b_c[31:0]} : acc_req_b_c;
  assign acc_a_sign   = acc_w ? acc_req_a_c[31] : acc_req_a_c[63];
  assign acc_b_sign   = acc_w ? acc_req_b_c[31] : acc_req_b_c[63];
  assign acc_a_neg    = acc_sig_a && acc_a_sign;
  assign acc_b_neg    = acc_sig_b && acc_b_sign;
  assign acc_mul_a    = acc_w ? {{33{acc_a_neg}}, acc_req_a_c[31:0]} : {acc_a_neg, acc_req_a_c};
  assign acc_a_inv    = acc_w ? {32'd0, ~acc_req_a_c[31:0]} : ~acc_req_a_c;
  assign acc_b_inv    = acc_w ? {32'd0, ~acc_req_b_c[31:0]} : ~acc_req_b_c;
  assign acc_a_mag    = acc_a_neg ? mask_w(acc_a_inv + 64'd1, acc_w) : acc_a_eff;
  assign acc_b_mag    = acc_b_neg ? mask_w(acc_b_inv + 64'd1, acc_w) : acc_b_eff;
  assign acc_dsh      = acc_w ? {acc_a_mag[31:0], 32'd0} : acc_a_mag;
  assign acc_q_neg    = acc_sig_a && (acc_a_sign ^ acc_b_sign);
  assign acc_r_neg    = acc_sig_a && acc_a_sign;
  assign acc_div_zero = (acc_b_eff == 64'd0);

  assign acc_last_iter = (fast_mul_en_i && acc_is_mul)
                         ? (acc_w ? 6'd1 : 6'd3)
                         : (acc_w ? 6'd31 : 6'd63);

  // =========================================================================
  // SINGLE SHARED 67-BIT CARRY-IN ADDER (`u_add1`) OVER REGISTERED STATE ONLY
  //   Expressed as `{a, cin} + {b, 1'b1}` so Yosys maps a clean single `$alu`
  //   with ZERO combinational req_*_i -> res_data_o path (UNOPTFLAT-free):
  //     ST_MUL (1-bit) -> signed 67b acc_hi +/- A (legacy DIEL mode)
  //     ST_DIV         -> restoring subtract rem1 - D (0 $div/$mod)
  //     ST_DONE        -> MULH* CPA (csa_s + csa_c + bias_fix + c_shift) or DIV/REM fixup
  // =========================================================================
  logic        is_mul, is_rem, div_neg;
  logic [63:0] div_d, div_mag_raw, div_mag;
  logic [64:0] div_rem1;

  assign is_mul = (op_r == mosaic_pkg::MD_MUL)    ||
                  (op_r == mosaic_pkg::MD_MULH)   ||
                  (op_r == mosaic_pkg::MD_MULHSU) ||
                  (op_r == mosaic_pkg::MD_MULHU);
  assign is_rem = (op_r == mosaic_pkg::MD_REM)    ||
                  (op_r == mosaic_pkg::MD_REMU);

  assign div_d       = op_a_r[63:0];
  assign div_rem1    = {csa_s_r[63:0], mplier_r[63]};
  assign div_mag_raw = is_rem ? csa_s_r[63:0] : prod_lo_r[63:0];
  assign div_mag     = w_r ? {32'd0, div_mag_raw[31:0]} : div_mag_raw;
  assign div_neg     = is_rem ? r_neg_r : q_neg_r;

  // 1-gate-level 3:2 CSA folding the constant 64-bit Booth bias cancellation
  // -(2^17 + 2^33 + 2^49) mod 2^64 = 64'hFFFD_FFFD_FFFE_0000 for 64b fast MULH*.
  logic [63:0] bias_fix_c, done_csa_s, done_csa_c;
  assign bias_fix_c = (fast_mul_r && !w_r) ? 64'hFFFD_FFFD_FFFE_0000 : 64'd0;
  assign done_csa_s = csa_s_r[63:0] ^ csa_c_r[63:0] ^ bias_fix_c;
  assign done_csa_c = {((csa_s_r[62:0] & csa_c_r[62:0]) |
                        (csa_c_r[62:0] & bias_fix_c[62:0]) |
                        (csa_s_r[62:0] & bias_fix_c[62:0])), 1'b0};

  // Legacy 1-bit multiply operand (+/- A when mplier_r[0]==1, else 0)
  logic        mul1_en, mul1_sub;
  logic [66:0] mul1_b;
  assign mul1_en  = mplier_r[0];
  assign mul1_sub = last_step_r && sig_b_r && mplier_r[0];
  assign mul1_b   = mul1_en
                    ? (mul1_sub ? ~{{2{op_a_r[64]}}, op_a_r}
                                :  {{2{op_a_r[64]}}, op_a_r})
                    : 67'd0;

  logic [66:0] add1_a, add1_b;
  logic        add1_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [67:0] add1_full;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [66:0] add1_s;

  always_comb begin : shared_add1_mux
    case (state_r)
      ST_MUL: begin
        // Legacy 1-bit DIEL signed/unsigned step: signed 67b acc_hi +/- A
        add1_a = {csa_s_r[65], csa_s_r[65:0]};
        add1_b = mul1_b;
        add1_c = mul1_sub;
      end
      ST_DIV: begin
        // Restoring subtract: {0, rem1} - {0, D} (bit 65 = borrow)
        add1_a = {2'b00, div_rem1};
        add1_b = ~{3'b000, div_d};
        add1_c = 1'b1;
      end
      default: begin
        // ST_DONE: MULH* CPA (csa_s + csa_c + bias_fix + c_shift) or DIV/REM sign fixup
        add1_a = {3'b000, is_mul ? done_csa_s : (div_neg ? ~div_mag : div_mag)};
        add1_b = {3'b000, is_mul ? done_csa_c : 64'd0};
        add1_c = is_mul ? c_shift_r : div_neg;
      end
    endcase
  end

  assign add1_full = {add1_a, add1_c} + {add1_b, 1'b1};
  assign add1_s    = add1_full[67:1];

  logic        div_q1;
  logic [63:0] div_r1;
  assign div_q1    = ~add1_s[65];
  assign div_r1    = div_q1 ? add1_s[63:0] : div_rem1[63:0];

  // =========================================================================
  // COMPACT 82-BIT 64x16 RADIX-4 BOOTH-CSA MULTIPLIER (fast_mul_r=1, 0 $mul)
  // =========================================================================
  logic [81:0] mul_ns, mul_nc;
  logic [16:0] mul_lo17;

  always_comb begin : booth_csa_mul_step
    logic        mul_fast_en;
    logic [15:0] b_slice;
    logic        booth_prev_eff;
    logic [64:0] op_a_eff;
    logic [65:0] csa_s_eff, csa_c_eff;
    logic        c_shift_eff;
    logic [65:0] inv_pp [8];
    logic [7:0]  cin_pp;
    logic [7:0]  sgn_pp;
    logic        pp8_en;
    logic [65:0] pp8_val;
    logic [81:0] r0, r1, r2, r3, r4, r5, r6, r7, r8, cur_s, cur_c;
    logic [81:0] s1a, c1a, s1b, c1b, s1c, c1c;
    logic [81:0] s2a, c2a, s2b, c2b;
    logic [81:0] s3a, c3a, s3b, c3b;
    logic [81:0] s4a, c4a;

    // Operand isolation (OI-5): clamp Booth-CSA inputs to 0 outside fast ST_MUL
    // so the 82-bit Radix-4 Booth + 5-stage Wallace CSA tree has 0% switching
    // across all 64 ST_DIV cycles, legacy 1-bit ST_MUL, ST_IDLE, and ST_DONE.
    mul_fast_en    = (state_r == ST_MUL) && fast_mul_r;
    b_slice        = mul_fast_en ? mplier_r[15:0] : 16'd0;
    booth_prev_eff = mul_fast_en ? booth_prev_r   : 1'b0;
    op_a_eff       = mul_fast_en ? op_a_r         : 65'd0;
    csa_s_eff      = mul_fast_en ? csa_s_r        : 66'd0;
    csa_c_eff      = mul_fast_en ? csa_c_r        : 66'd0;
    c_shift_eff    = mul_fast_en ? c_shift_r      : 1'b0;

    for (int k = 0; k < 8; k++) begin
      logic [2:0]  y_v;
      logic        neg_v, one_v, two_v;
      logic [65:0] mag_v;
      y_v   = {b_slice[2*k + 1], b_slice[2*k], (k == 0) ? booth_prev_eff : b_slice[2*k - 1]};
      neg_v = y_v[2] & ~(y_v[1] & y_v[0]);
      one_v = y_v[1] ^ y_v[0];
      two_v = (~y_v[2] & y_v[1] & y_v[0]) | (y_v[2] & ~y_v[1] & ~y_v[0]);

      if (one_v)      mag_v = {op_a_eff[64], op_a_eff[64:0]};
      else if (two_v) mag_v = {op_a_eff[64:0], 1'b0};
      else            mag_v = 66'd0;

      inv_pp[k] = neg_v ? ~mag_v : mag_v;
      cin_pp[k] = neg_v;
      sgn_pp[k] = inv_pp[k][65];
    end

    // Unsigned multiplier MSB correction (+A << 16 on final fast cycle if !sig_b_r)
    pp8_en  = mul_fast_en && last_step_r && !sig_b_r && b_slice[15];
    pp8_val = pp8_en ? {op_a_eff[64], op_a_eff[64:0]} : 66'd0;

    // 82-bit sign-extension-eliminated rows (positive +2^81 bias keeps sum in [0, 2^82)!):
    //   r1..7 pack cin_pp[0..6]; r8 packs pp8, cin_pp[7] at [14], c_shift_eff at [0].
    r0    = {14'd0, ~sgn_pp[0], sgn_pp[0], sgn_pp[0], inv_pp[0][64:0]};
    r1    = {13'd0, 1'b1, ~sgn_pp[1], inv_pp[1][64:0], 1'b0, cin_pp[0]};
    r2    = {11'd0, 1'b1, ~sgn_pp[2], inv_pp[2][64:0], 1'b0, cin_pp[1], 2'd0};
    r3    = { 9'd0, 1'b1, ~sgn_pp[3], inv_pp[3][64:0], 1'b0, cin_pp[2], 4'd0};
    r4    = { 7'd0, 1'b1, ~sgn_pp[4], inv_pp[4][64:0], 1'b0, cin_pp[3], 6'd0};
    r5    = { 5'd0, 1'b1, ~sgn_pp[5], inv_pp[5][64:0], 1'b0, cin_pp[4], 8'd0};
    r6    = { 3'd0, 1'b1, ~sgn_pp[6], inv_pp[6][64:0], 1'b0, cin_pp[5], 10'd0};
    r7    = { 1'b0, 1'b1, ~sgn_pp[7], inv_pp[7][64:0], 1'b0, cin_pp[6], 12'd0};
    r8    = {pp8_val, 1'b0, cin_pp[7], 13'd0, c_shift_eff};
    cur_s = {16'd0, csa_s_eff};
    cur_c = {16'd0, csa_c_eff};

    // Arrival-balanced 5-level 11->2 Wallace 3:2 CSA reduction tree (82 bits only!)
    s1a    = csa32_sum  (cur_s, cur_c, r8);
    c1a    = csa32_carry(cur_s[80:0], cur_c[80:0], r8[80:0]);
    s1b    = csa32_sum  (r0, r1, r2);
    c1b    = csa32_carry(r0[80:0], r1[80:0], r2[80:0]);
    s1c    = csa32_sum  (r3, r4, r5);
    c1c    = csa32_carry(r3[80:0], r4[80:0], r5[80:0]);

    s2a    = csa32_sum  (s1a, c1a, s1b);
    c2a    = csa32_carry(s1a[80:0], c1a[80:0], s1b[80:0]);
    s2b    = csa32_sum  (c1b, s1c, r6);
    c2b    = csa32_carry(c1b[80:0], s1c[80:0], r6[80:0]);

    s3a    = csa32_sum  (s2a, c2a, s2b);
    c3a    = csa32_carry(s2a[80:0], c2a[80:0], s2b[80:0]);
    s3b    = csa32_sum  (c2b, c1c, r7);
    c3b    = csa32_carry(c2b[80:0], c1c[80:0], r7[80:0]);

    s4a    = csa32_sum  (s3a, c3a, s3b);
    c4a    = csa32_carry(s3a[80:0], c3a[80:0], s3b[80:0]);

    mul_ns = csa32_sum  (s4a, c4a, c3b);
    mul_nc = csa32_carry(s4a[80:0], c4a[80:0], c3b[80:0]);

    // Tiny 16-bit CPA for fast mode shifted-off chunk
    mul_lo17 = {1'b0, mul_ns[15:0]} + {1'b0, mul_nc[15:0]};
  end

  // ------------------------------------------------------ result arithmetic
  logic [63:0] out_sum, mul_w, div_w, res_calc;
  assign out_sum = add1_s[63:0];

  assign mul_w = (op_r == mosaic_pkg::MD_MUL)
                 ? (w_r ? {32'd0, prod_lo_r[63:32]} : prod_lo_r[63:0])
                 : (w_r ? {32'd0, out_sum[31:0]}    : out_sum);
  assign div_w = (!is_rem && div_zero_r)
                 ? (MutDiv0Zero ? 64'd0
                                : (w_r ? 64'h0000_0000_FFFF_FFFF
                                       : 64'hFFFF_FFFF_FFFF_FFFF))
                 : mask_w(out_sum, w_r);

  assign res_calc = mask_w(is_mul ? mul_w : div_w, w_r);

`ifdef MOSAIC_MULDIV_MUTANT_UNSTABLE_RESULT
  assign res_data_o = (w_r ? sext32(res_calc[31:0]) : res_calc) ^ req_a_i;
`else
  assign res_data_o = w_r ? sext32(res_calc[31:0]) : res_calc;
`endif

  // ----------------------------------------------------------- the machine
  logic [6:0] iter_next_c;
  assign iter_next_c = iter_r + 7'd1;

  always_ff @(posedge clk_i) begin : md_state
    if (rst_i) begin
      state_r          <= ST_IDLE;
      iter_r           <= 7'd0;
      last_step_r      <= 1'b0;
      fast_mul_r       <= 1'b0;
      o_accepted_ctr   <= 32'd0;
      o_completed_ctr  <= 32'd0;
      o_cancelled_ctr  <= 32'd0;
      o_killed_res_ctr <= 32'd0;
    end else begin
      if (req_fire) begin
        o_accepted_ctr <= o_accepted_ctr + 32'd1;
      end
      if (res_fire) begin
        o_completed_ctr <= o_completed_ctr + 32'd1;
      end
      if (cancel_fire || kill_fire) begin
        o_cancelled_ctr <= o_cancelled_ctr + 32'd1;
      end
      if (kill_fire) begin
        o_killed_res_ctr <= o_killed_res_ctr + 32'd1;
      end

      if (flush_cancel) begin
        state_r     <= ST_IDLE;
        iter_r      <= 7'd0;
        last_step_r <= 1'b0;
      end else begin
        case (state_r)
          // ------------------------------------------------------- accept
          ST_IDLE: begin
            if (req_valid_i) begin
              op_r           <= req_op_i;
              w_r            <= acc_w;
              last_iter_r    <= acc_last_iter;
              last_step_r    <= 1'b0;
              fast_mul_r     <= fast_mul_en_i;
              sig_b_r        <= acc_sig_b;
              booth_prev_r   <= 1'b0;
              c_shift_r      <= 1'b0;
              q_neg_r        <= acc_q_neg;
              r_neg_r        <= acc_r_neg;
              div_zero_r     <= acc_div_zero;
              id_rob_index_r <= req_rob_index_i;
              id_rob_gen_r   <= req_rob_gen_i;
              id_uop_index_r <= req_uop_index_i;
              op_a_r         <= acc_is_mul ? acc_mul_a : {1'b0, acc_b_mag};
              csa_s_r        <= 66'd0;
              csa_c_r        <= 66'd0;
              prod_lo_r      <= 64'd0;
              mplier_r       <= acc_is_mul ? acc_b_eff : acc_dsh;
              iter_r         <= 7'd0;
              state_r        <= acc_is_mul ? ST_MUL : ST_DIV;
`ifdef MOSAIC_FAST_MUL_MUTANT_EARLYOUT
              if (fast_mul_en_i && acc_is_mul && ((acc_a_eff == 64'd0) || (acc_b_eff == 64'd0))) begin
                iter_r  <= acc_w ? 7'd2 : 7'd4;
                state_r <= ST_DONE;
              end
`endif
`ifdef MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT
              if (acc_is_mul && ((acc_a_eff == 64'd0) || (acc_b_eff == 64'd0))) begin
                iter_r  <= acc_w ? 7'd32 : 7'd64;
                state_r <= ST_DONE;
              end
`endif
            end
          end

          // ---------------------------------------------------- multiply
          ST_MUL: begin
            if (fast_mul_r) begin
              prod_lo_r    <= {mul_lo17[15:0], prod_lo_r[63:16]};
              c_shift_r    <= mul_lo17[16];
              csa_s_r      <= mul_ns[81:16];
              csa_c_r      <= mul_nc[81:16];
              booth_prev_r <= mplier_r[15];
              mplier_r     <= {16'd0, mplier_r[63:16]};
            end else begin
              // Legacy 1-bit mode reuses u_add1 with csa_c_r=0, c_shift_r=0
              prod_lo_r    <= {add1_s[0], prod_lo_r[63:1]};
              csa_s_r      <= add1_s[66:1];
              mplier_r     <= {1'b0, mplier_r[63:1]};
            end
            iter_r      <= iter_next_c;
            last_step_r <= (iter_next_c[5:0] == last_iter_r);
            if (last_step_r) begin
              state_r <= ST_DONE;
            end
          end

          // ------------------------------------------------------ divide
          // Clean iterative restoring divider sharing u_add1 (0 $div/$mod, DIEL)
          ST_DIV: begin
            csa_s_r     <= {2'b00, div_r1};
            prod_lo_r   <= {prod_lo_r[62:0], div_q1};
            mplier_r    <= {mplier_r[62:0], 1'b0};
            iter_r      <= iter_next_c;
            last_step_r <= (iter_next_c[5:0] == last_iter_r);
            if (last_step_r) begin
              state_r <= ST_DONE;
            end
          end

          // --------------------------------------------------------- hold
          ST_DONE: begin
            if (res_ready_i || MutDropUnready) begin
              if (!MutResStuck) begin
                state_r     <= ST_IDLE;
                iter_r      <= 7'd0;
                last_step_r <= 1'b0;
              end
            end
          end

          default: state_r <= ST_IDLE;
        endcase
      end
    end
  end

endmodule

`resetall
`default_nettype wire
