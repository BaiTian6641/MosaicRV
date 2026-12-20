// ============================================================================
// mosaic_alu -- work package I-011 / Wave 13C-2 shared-datapath integer ALU.
//
// Purely combinational scalar integer ALU with no state, no clock and no reset.
// Preserves 100% of the original 5-port interface `(a, b, op) -> (result, zero)`
// and adds optional defaulted extension/flag-tap inputs plus optional output
// ports (`tag_guard_fail_o`, `alu_cf_o`, `alu_spazo_o`). Verilator `PINMISSING`
// waivers below keep existing Verilator instantiations warning-free; callers
// compiled under strict `slang -Werror` (`-Wunconnected-output-port`) should
// tie off `.tag_guard_fail_o()`, `.alu_cf_o()`, `.alu_spazo_o()` explicitly
// during core merge.
//
// Wave 13C-2 Shared-Datapath Architecture
// ---------------------------------------
//   1. Single shared 64-bit carry-in adder (`add_a + add_b + add_cin`) serving
//      ADD/SUB/ADDW/SUBW/SLT/SLTU/MIN/MINU/MAX/MAXU/SH{1,2,3}ADD/ADD.UW/
//      SH{1,2,3}ADD.UW, plus Chimera carry/borrow (`ADD_CARRY`/`SUB_BORROW`)
//      and 1-cycle `{C, V, Z, N/S, P, A}` flag taps (`aux6`) across 8/16/32/64b.
//   2. Single shared 6-stage 127->64 funnel right shifter serving SLL/SRL/SRA/
//      SLLW/SRLW/SRAW/SLLI.UW/ROL/ROR/RORI/ROLW/RORW/RORIW and BEXT/BEXTI.
//   3. Shared bitwise logic plane (AND/OR/XOR) serving AND/OR/XOR/ANDN/ORN/
//      XNOR and Zbs BCLR/BSET/BINV via a single 6->64 one-hot bit mask.
//   4. O(log 64) balanced binary LZC tree shared across CLZ/CTZ/CLZW/CTZW, and
//      Wallace 3:2 CSA balanced tree shared across CPOP/CPOPW.
//   5. Parameterized scalar crypto & Chimera extensions:
//        - Zbkb (`ENABLE_ZBKB`): pack, packh, packw, brev8, zip, unzip, zip64,
//          unzip64 (plus rol/ror/andn/orn/xnor/rev8 already in base alu_op_e).
//        - Zbkx (`ENABLE_ZBKX`): xperm4 and xperm8 sharing one 16x16 nibble
//          crossbar.
//        - Zbc  (`ENABLE_ZBC`):  clmul, clmulh, clmulr sharing one recursive
//          Karatsuba lower-triangle `clmul64_lo` via bit-reversal identity.
//        - Chimera flag taps (`ENABLE_FLAG_TAPS`): 1-cycle `aux6` flags
//          `{C, V, Z, N/S, P, A}` matching `mosaic_chimera_microvm`.
//
// Negative controls
// -----------------
// Every `MOSAIC_ALU_MUTANT_*` macro below is preserved verbatim for
// `tools/run_alu_controls.py` and `tools/run_act_dut.py`.
// ============================================================================

`default_nettype none
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*tag_guard_fail_o*"
lint_off -rule PINMISSING -file "*" -match "*alu_cf_o*"
lint_off -rule PINMISSING -file "*" -match "*alu_spazo_o*"
`verilog
`endif

module mosaic_alu #(
    parameter int XLEN             = 64,
    parameter bit ENABLE_ZBC       = 1'b0,
    parameter bit ENABLE_ZBKB      = 1'b1,
    parameter bit ENABLE_ZBKX      = 1'b0,
    parameter bit ENABLE_FLAG_TAPS = 1'b1
) (
    input  wire  [XLEN-1:0]  a,
    input  wire  [XLEN-1:0]  b,
    input  wire  [5:0]       op,           // mosaic_pkg::alu_op_e (0..58; 59..63 -> 0)
    output logic [XLEN-1:0]  result,
    output logic             zero,         // result == 0
    // Optional defaulted Wave 13C-2 extension & Chimera flag-tap ports
    input  logic             ext_valid_i     = 1'b0,
    input  logic [4:0]       ext_op_i        = 5'd0,
    input  logic             cin_i           = 1'b0,
    input  logic [1:0]       flag_sz_i       = 2'd3,  // 0=8b, 1=16b, 2=32b, 3=64b
    // Optional defaulted W4 v3.1 Phase 4A superset backend ports (100% backward-compatible)
    input  logic             zext32_i        = 1'b0,
    input  logic             cmov_en_i       = 1'b0,
    input  logic             cmov_cond_i     = 1'b0,
    input  logic [XLEN-1:0]  cmov_alt_i      = '0,
    input  logic             tag_guard_en_i  = 1'b0,
    input  logic [XLEN-1:0]  tag_guard_mask_i= '0,
    input  logic [XLEN-1:0]  tag_guard_exp_i = '0,
    output logic             tag_guard_fail_o,
    input  logic [1:0]       flag_size_i     = 2'd3,  // 0=8b, 1=16b, 2=32b, 3=64b for split flags
    output logic             alu_cf_o,
    output logic [4:0]       alu_spazo_o              // {SF, PF, AF, ZF, OF}
);

  import mosaic_pkg::*;

  // ---------------------------------------------------------------- geometry
  localparam int WLEN     = 32;
  localparam int SHAMT_W  = $clog2(XLEN);  // 6 on RV64
  localparam int WSHAMT_W = 5;

  localparam logic [XLEN-1:0] LOGIC_ZERO = {XLEN{1'b0}};

  // --------------------------------------------------- extension op encodings
  localparam logic [4:0] EXT_CLMUL         = 5'd0;
  localparam logic [4:0] EXT_CLMULH        = 5'd1;
  localparam logic [4:0] EXT_CLMULR        = 5'd2;
  localparam logic [4:0] EXT_PACK          = 5'd3;
  localparam logic [4:0] EXT_PACKH         = 5'd4;
  localparam logic [4:0] EXT_PACKW         = 5'd5;
  localparam logic [4:0] EXT_BREV8         = 5'd6;
  localparam logic [4:0] EXT_ZIP           = 5'd7;
  localparam logic [4:0] EXT_UNZIP         = 5'd8;
  localparam logic [4:0] EXT_ZIP64         = 5'd9;
  localparam logic [4:0] EXT_UNZIP64       = 5'd10;
  localparam logic [4:0] EXT_XPERM4        = 5'd11;
  localparam logic [4:0] EXT_XPERM8        = 5'd12;
  // Chimera carry/borrow & 1-cycle aux6 = {C, V, Z, N/S, P, A} flag ops
  localparam logic [4:0] EXT_ADD_CARRY     = 5'd16;  // UOP_ADD_CARRY: a + b + cin_i
  localparam logic [4:0] EXT_SUB_BORROW    = 5'd17;  // UOP_SUB_BORROW: a - b - cin_i
  localparam logic [4:0] EXT_ALU_FLAGS_ADD = 5'd18;  // UOP_ALU_FLAGS (ADD/ADDC)
  localparam logic [4:0] EXT_ALU_FLAGS_SUB = 5'd19;  // UOP_ALU_FLAGS (SUB/SUBB/CMP)
  localparam logic [4:0] EXT_ALU_FLAGS_AND = 5'd20;  // UOP_ALU_FLAGS (AND/TEST)
  localparam logic [4:0] EXT_ALU_FLAGS_OR  = 5'd21;  // UOP_ALU_FLAGS (OR)
  localparam logic [4:0] EXT_ALU_FLAGS_XOR = 5'd22;  // UOP_ALU_FLAGS (XOR)
  // Wave 25 P4/P6 Chimera-Omni extension ops (strictly gated on ext_valid_i=1 -> 0 native impact)
  localparam logic [4:0] EXT_TAG_GUARD_EQ  = 5'd23;  // (sel16 & mask16) == expect16 else {0xDEAD, 0, deopt_id}
  localparam logic [4:0] EXT_FOLD_CSUM     = 5'd24;  // b[0]=0: RFC 1071 16b fold; b[0]=1: CRC32C 32b step

  // ------------------------------------------------------------- helpers
  function automatic logic [XLEN-1:0] extend_word(input logic [WLEN-1:0] value);
`ifdef MOSAIC_ALU_MUTANT_1
    // NEGATIVE CONTROL: zero-extend the W answer instead of sign-extending it.
    extend_word = {{(XLEN - WLEN){1'b0}}, value};
`else
    extend_word = {{(XLEN - WLEN){value[WLEN-1]}}, value};
`endif
  endfunction

  function automatic logic [63:0] bitrev64(input logic [63:0] v);
    for (int i = 0; i < 64; i++) begin
      bitrev64[i] = v[63 - i];
    end
  endfunction

  function automatic logic [31:0] bitrev32(input logic [31:0] v);
    for (int i = 0; i < 32; i++) begin
      bitrev32[i] = v[31 - i];
    end
  endfunction

  // O(log 64) balanced binary tree leading-zero counter (returns 0..64).
  function automatic logic [6:0] lzc64_tree(input logic [63:0] x);
    logic [31:0] v1, z1;
    logic [15:0] v2;
    logic [1:0]  z2 [16];
    logic [7:0]  v3;
    logic [2:0]  z3 [8];
    logic [3:0]  v4;
    logic [3:0]  z4 [4];
    logic [1:0]  v5;
    logic [4:0]  z5 [2];
    logic        any1;
    logic [5:0]  z6;

    for (int i = 0; i < 32; i++) begin
      v1[i] = x[2*i + 1] | x[2*i];
      z1[i] = ~x[2*i + 1];
    end
    for (int i = 0; i < 16; i++) begin
      v2[i] = v1[2*i + 1] | v1[2*i];
      z2[i] = v1[2*i + 1] ? {1'b0, z1[2*i + 1]} : {1'b1, z1[2*i]};
    end
    for (int i = 0; i < 8; i++) begin
      v3[i] = v2[2*i + 1] | v2[2*i];
      z3[i] = v2[2*i + 1] ? {1'b0, z2[2*i + 1]} : {1'b1, z2[2*i]};
    end
    for (int i = 0; i < 4; i++) begin
      v4[i] = v3[2*i + 1] | v3[2*i];
      z4[i] = v3[2*i + 1] ? {1'b0, z3[2*i + 1]} : {1'b1, z3[2*i]};
    end
    for (int i = 0; i < 2; i++) begin
      v5[i] = v4[2*i + 1] | v4[2*i];
      z5[i] = v4[2*i + 1] ? {1'b0, z4[2*i + 1]} : {1'b1, z4[2*i]};
    end
    any1 = v5[1] | v5[0];
    z6   = v5[1] ? {1'b0, z5[1]} : {1'b1, z5[0]};
`ifdef MOSAIC_ALU_MUTANT_8
    // NEGATIVE CONTROL (I-093): clz/ctz of zero returns XLEN-1 (63) instead of 64.
    lzc64_tree = any1 ? {1'b0, z6} : 7'd63;
`else
    lzc64_tree = any1 ? {1'b0, z6} : 7'd64;
`endif
  endfunction

  // Wallace 3:2 CSA 8-bit popcount leaf (4 FA + 3 HA, depth 4).
  function automatic logic [3:0] popcnt8_csa(input logic [7:0] x);
    logic s0, c0, s1, c1, s2, c2;
    logic b0, c3, s3, c4, b1, c5, b2, b3;
    s0 = x[0] ^ x[1] ^ x[2];
    c0 = (x[0] & x[1]) | (x[1] & x[2]) | (x[0] & x[2]);
    s1 = x[3] ^ x[4] ^ x[5];
    c1 = (x[3] & x[4]) | (x[4] & x[5]) | (x[3] & x[5]);
    s2 = x[6] ^ x[7];
    c2 = x[6] & x[7];
    b0 = s0 ^ s1 ^ s2;
    c3 = (s0 & s1) | (s1 & s2) | (s0 & s2);
    s3 = c0 ^ c1 ^ c2;
    c4 = (c0 & c1) | (c1 & c2) | (c0 & c2);
    b1 = s3 ^ c3;
    c5 = s3 & c3;
    b2 = c4 ^ c5;
    b3 = c4 & c5;
    popcnt8_csa = {b3, b2, b1, b0};
  endfunction

  // O(log 64) balanced CSA + binary-tree 64-bit popcount (returns 0..64).
  function automatic logic [6:0] cpop64_tree(input logic [63:0] x);
    logic [3:0] b8  [8];
    logic [4:0] b16 [4];
    logic [5:0] b32 [2];
    for (int i = 0; i < 8; i++) begin
      b8[i] = popcnt8_csa(x[i*8 +: 8]);
    end
    for (int i = 0; i < 4; i++) begin
      b16[i] = {1'b0, b8[2*i]} + {1'b0, b8[2*i + 1]};
    end
    for (int i = 0; i < 2; i++) begin
      b32[i] = {1'b0, b16[2*i]} + {1'b0, b16[2*i + 1]};
    end
    cpop64_tree = {1'b0, b32[0]} + {1'b0, b32[1]};
  endfunction

  // Zbc recursive Karatsuba carry-less multiplier helpers (balanced XOR trees, used when ENABLE_ZBC=1).
  function automatic logic [15:0] clmul8_full(input logic [7:0] x, input logic [7:0] y);
    logic [15:0] p [8];
    logic [15:0] s1 [4];
    logic [15:0] s2 [2];
    for (int i = 0; i < 8; i++) p[i] = y[i] ? ({8'd0, x} << i) : 16'd0;
    for (int i = 0; i < 4; i++) s1[i] = p[2*i] ^ p[2*i + 1];
    for (int i = 0; i < 2; i++) s2[i] = s1[2*i] ^ s1[2*i + 1];
    clmul8_full = s2[0] ^ s2[1];
  endfunction

  function automatic logic [31:0] clmul16_full(input logic [15:0] x, input logic [15:0] y);
    logic [15:0] k0, k2, k1;
    k0 = clmul8_full(x[7:0],  y[7:0]);
    k2 = clmul8_full(x[15:8], y[15:8]);
    k1 = clmul8_full(x[7:0] ^ x[15:8], y[7:0] ^ y[15:8]) ^ k0 ^ k2;
    clmul16_full = {k2, k0} ^ {8'd0, k1, 8'd0};
  endfunction

  function automatic logic [15:0] clmul16_lo(input logic [15:0] x, input logic [15:0] y);
    logic [15:0] p [16];
    logic [15:0] s1 [8];
    logic [15:0] s2 [4];
    logic [15:0] s3 [2];
    for (int i = 0; i < 16; i++) p[i] = y[i] ? (x << i) : 16'd0;
    for (int i = 0; i < 8; i++)  s1[i] = p[2*i] ^ p[2*i + 1];
    for (int i = 0; i < 4; i++)  s2[i] = s1[2*i] ^ s1[2*i + 1];
    for (int i = 0; i < 2; i++)  s3[i] = s2[2*i] ^ s2[2*i + 1];
    clmul16_lo = s3[0] ^ s3[1];
  endfunction

  function automatic logic [63:0] clmul32_full(input logic [31:0] x, input logic [31:0] y);
    logic [31:0] k0, k2, k1;
    k0 = clmul16_full(x[15:0],  y[15:0]);
    k2 = clmul16_full(x[31:16], y[31:16]);
    k1 = clmul16_full(x[15:0] ^ x[31:16], y[15:0] ^ y[31:16]) ^ k0 ^ k2;
    clmul32_full = {k2, k0} ^ {16'd0, k1, 16'd0};
  endfunction

  function automatic logic [31:0] clmul32_lo(input logic [31:0] x, input logic [31:0] y);
    logic [31:0] lo16_full;
    logic [15:0] lh16, hl16;
    lo16_full = clmul16_full(x[15:0], y[15:0]);
    lh16      = clmul16_lo(x[15:0],  y[31:16]);
    hl16      = clmul16_lo(x[31:16], y[15:0]);
    clmul32_lo = lo16_full ^ {lh16 ^ hl16, 16'd0};
  endfunction

  function automatic logic [63:0] clmul64_lo(input logic [63:0] x, input logic [63:0] y);
    logic [63:0] p_ll;
    logic [31:0] p_lh, p_hl;
    p_ll = clmul32_full(x[31:0], y[31:0]);
    p_lh = clmul32_lo(x[31:0],  y[63:32]);
    p_hl = clmul32_lo(x[63:32], y[31:0]);
    clmul64_lo = p_ll ^ {p_lh ^ p_hl, 32'd0};
  endfunction

  // Reusable Chimera aux6 flag packer: {C, V, Z, N/S, P, A}
  // Matches `mosaic_chimera_microvm.sv` (`exec_new_aux_c = {c_v, v_v, z_v, s_v, pf_v, hc_v}`).
  function automatic logic [5:0] chimera_aux6_pack(
      input logic c_flag,
      input logic v_flag,
      input logic z_flag,
      input logic n_flag,
      input logic p_flag,
      input logic a_flag
  );
    chimera_aux6_pack = {c_flag, v_flag, z_flag, n_flag, p_flag, a_flag};
  endfunction

  function automatic logic sign_at_sz(input logic [3:0] sign_bits, input logic [1:0] sz);
    case (sz)
      2'd0:    sign_at_sz = sign_bits[0];
      2'd1:    sign_at_sz = sign_bits[1];
      2'd2:    sign_at_sz = sign_bits[2];
      default: sign_at_sz = sign_bits[3];
    endcase
  endfunction

  function automatic logic [3:0] select_nib16(input logic [63:0] src, input logic [3:0] idx);
    case (idx)
      4'd0:    select_nib16 = src[3:0];
      4'd1:    select_nib16 = src[7:4];
      4'd2:    select_nib16 = src[11:8];
      4'd3:    select_nib16 = src[15:12];
      4'd4:    select_nib16 = src[19:16];
      4'd5:    select_nib16 = src[23:20];
      4'd6:    select_nib16 = src[27:24];
      4'd7:    select_nib16 = src[31:28];
      4'd8:    select_nib16 = src[35:32];
      4'd9:    select_nib16 = src[39:36];
      4'd10:   select_nib16 = src[43:40];
      4'd11:   select_nib16 = src[47:44];
      4'd12:   select_nib16 = src[51:48];
      4'd13:   select_nib16 = src[55:52];
      4'd14:   select_nib16 = src[59:56];
      default: select_nib16 = src[63:60];
    endcase
  endfunction

  // ------------------------------------------------ shared operand unpack
  logic [SHAMT_W-1:0]  shamt_wide;
  logic [WSHAMT_W-1:0] shamt_w;
  logic [WLEN-1:0]     a_low;
  logic [XLEN-1:0]     a_zx;
  logic [SHAMT_W-1:0]  bit_index;
  logic [XLEN-1:0]     bit_mask;

  assign shamt_wide = b[SHAMT_W-1:0];
  assign shamt_w    = b[WSHAMT_W-1:0];
  assign a_low      = a[WLEN-1:0];
  assign a_zx       = {{(XLEN - WLEN){1'b0}}, a_low};
`ifdef MOSAIC_ALU_MUTANT_7
  // NEGATIVE CONTROL (I-093): 5-bit Zbs index instead of 6-bit.
  assign bit_index  = {1'b0, b[WSHAMT_W-1:0]};
`else
  assign bit_index  = shamt_wide;
`endif
  // 6->64 one-hot decoder for Zbs bit mask (2 gate levels).
  always_comb begin : zbs_onehot_decode
    for (int i = 0; i < XLEN; i++) begin
      bit_mask[i] = (bit_index == SHAMT_W'(i));
    end
  end

  // =========================================================================
  // 1. SINGLE SHARED 64-BIT CARRY-IN ADDER (factored 4:1 input prep)
  // =========================================================================
  logic            add_is_sub, add_uw_mask;
  logic [1:0]      add_sh_sel;
  logic [XLEN-1:0] add_a_base, add_a, add_b, add_sum;
  logic            add_cin, add_cout;
  logic            lt_unsigned, lt_signed;

  always_comb begin : shared_adder_ctrl
    add_is_sub  = 1'b0;
    add_cin     = 1'b0;
    add_uw_mask = 1'b0;
    add_sh_sel  = 2'd0;

    if (ext_valid_i && ENABLE_FLAG_TAPS) begin
      case (ext_op_i)
        EXT_ADD_CARRY,
        EXT_ALU_FLAGS_ADD: begin
          add_is_sub = 1'b0;
          add_cin    = cin_i;
        end
        EXT_SUB_BORROW,
        EXT_ALU_FLAGS_SUB: begin
          add_is_sub = 1'b1;
          add_cin    = ~cin_i;
        end
        default: begin
          add_is_sub = 1'b0;
          add_cin    = 1'b0;
        end
      endcase
    end else begin
      case (op)
        mosaic_pkg::ALU_SUB,
        mosaic_pkg::ALU_SUBW: begin
          add_is_sub = 1'b1;
          add_cin    = 1'b1;
        end
        mosaic_pkg::ALU_ADD_UW:    add_uw_mask = 1'b1;
        mosaic_pkg::ALU_SH1ADD:    add_sh_sel  = 2'd1;
        mosaic_pkg::ALU_SH2ADD:    add_sh_sel  = 2'd2;
        mosaic_pkg::ALU_SH3ADD:    add_sh_sel  = 2'd3;
        mosaic_pkg::ALU_SH1ADD_UW: begin
`ifndef MOSAIC_ALU_MUTANT_SHADD_UW_FULL_WIDTH
          add_uw_mask = 1'b1;
`endif
          add_sh_sel  = 2'd1;
        end
        mosaic_pkg::ALU_SH2ADD_UW: begin
`ifndef MOSAIC_ALU_MUTANT_SHADD_UW_FULL_WIDTH
          add_uw_mask = 1'b1;
`endif
          add_sh_sel  = 2'd2;
        end
        mosaic_pkg::ALU_SH3ADD_UW: begin
`ifndef MOSAIC_ALU_MUTANT_SHADD_UW_FULL_WIDTH
          add_uw_mask = 1'b1;
`endif
          add_sh_sel  = 2'd3;
        end
        default: begin
          add_is_sub  = 1'b0;
          add_cin     = 1'b0;
          add_uw_mask = 1'b0;
          add_sh_sel  = 2'd0;
        end
      endcase
    end
  end

  assign add_a_base = {add_uw_mask ? {WLEN{1'b0}} : a[XLEN-1:WLEN], a_low};
  always_comb begin : shared_adder_shift_mux
    case (add_sh_sel)
      2'd1:    add_a = {add_a_base[XLEN-2:0], 1'b0};
      2'd2:    add_a = {add_a_base[XLEN-3:0], 2'b00};
      2'd3:    add_a = {add_a_base[XLEN-4:0], 3'b000};
      default: add_a = add_a_base;
    endcase
  end
  assign add_b = add_is_sub ? ~b : b;

  assign {add_cout, add_sum} = {1'b0, add_a} + {1'b0, add_b} + {{XLEN{1'b0}}, add_cin};
  // Dedicated parallel 64-bit signed/unsigned comparators straight off (a, b)
  // (zero op-decode / shift-mux serial penalty on SLT/SLTU/MIN/MAX!)
  assign lt_unsigned = (a < b);
  assign lt_signed   = ($signed(a) < $signed(b));

  // =========================================================================
  // 2. SINGLE SHARED 6-STAGE 127->64 FUNNEL RIGHT SHIFTER (factored prep)
  // =========================================================================
  logic [XLEN-2:0]    funnel_hi;
  logic [XLEN-1:0]    funnel_lo;
  logic [SHAMT_W-1:0] funnel_sh;
  logic [XLEN-1:0]    funnel_out;

  logic sh_is_left, sh_is_word, sh_is_rot, sh_is_arith, sh_is_uw, sh_is_bext;
  always_comb begin : shared_funnel_ctrl
    sh_is_left  = 1'b0;
    sh_is_word  = 1'b0;
    sh_is_rot   = 1'b0;
    sh_is_arith = 1'b0;
    sh_is_uw    = 1'b0;
    sh_is_bext  = 1'b0;

    case (op)
      mosaic_pkg::ALU_SLL:      sh_is_left  = 1'b1;
      mosaic_pkg::ALU_SRA:      sh_is_arith = 1'b1;
      mosaic_pkg::ALU_SLLI_UW:  begin sh_is_left = 1'b1; sh_is_uw = 1'b1; end
      mosaic_pkg::ALU_ROL:      begin sh_is_left = 1'b1; sh_is_rot = 1'b1; end
      mosaic_pkg::ALU_ROR,
      mosaic_pkg::ALU_RORI:     sh_is_rot   = 1'b1;
      mosaic_pkg::ALU_SLLW: begin
        sh_is_left = 1'b1;
`ifdef MOSAIC_ALU_MUTANT_3
        sh_is_uw   = 1'b1;
`else
        sh_is_word = 1'b1;
`endif
      end
      mosaic_pkg::ALU_SRLW:     sh_is_word  = 1'b1;
      mosaic_pkg::ALU_SRAW:     begin sh_is_word = 1'b1; sh_is_arith = 1'b1; end
      mosaic_pkg::ALU_ROLW: begin
        sh_is_left = 1'b1;
        sh_is_rot  = 1'b1;
`ifndef MOSAIC_ALU_MUTANT_WORD_ROTATE_FULL_WIDTH
        sh_is_word = 1'b1;
`endif
      end
      mosaic_pkg::ALU_RORW,
      mosaic_pkg::ALU_RORIW: begin
        sh_is_rot  = 1'b1;
`ifndef MOSAIC_ALU_MUTANT_WORD_ROTATE_FULL_WIDTH
        sh_is_word = 1'b1;
`endif
      end
      mosaic_pkg::ALU_BEXT,
      mosaic_pkg::ALU_BEXTI:    sh_is_bext  = 1'b1;
      default: ;
    endcase
  end

  always_comb begin : shared_funnel_prep
    logic [SHAMT_W-1:0] sh_raw;
    sh_raw    = sh_is_word ? {1'b0, shamt_w} : (sh_is_bext ? bit_index : shamt_wide);
    funnel_sh = sh_is_left ? (sh_is_word ? {1'b0, ~shamt_w} : ~sh_raw) : sh_raw;

    if (sh_is_word) begin
      funnel_hi = {(XLEN - 1){1'b0}};
      if (sh_is_left) begin
        funnel_lo = {1'b0, a_low, sh_is_rot ? a_low[WLEN-1:1] : {(WLEN - 1){1'b0}}};
      end else begin
        funnel_lo = {sh_is_rot ? a_low : (sh_is_arith ? {WLEN{a_low[WLEN-1]}} : {WLEN{1'b0}}), a_low};
      end
    end else if (sh_is_left) begin
      funnel_hi = {sh_is_uw ? {WLEN{1'b0}} : a[XLEN-1:WLEN], a[WLEN-1:1]};
`ifdef MOSAIC_ALU_MUTANT_9
      funnel_lo = {a[0], {(XLEN - 1){1'b0}}};
`else
      funnel_lo = {a[0], sh_is_rot ? a[XLEN-1:1] : {(XLEN - 1){1'b0}}};
`endif
    end else begin
`ifdef MOSAIC_ALU_MUTANT_9
      funnel_hi = sh_is_arith ? {(XLEN - 1){a[XLEN-1]}} : {(XLEN - 1){1'b0}};
`else
`ifdef MOSAIC_ALU_MUTANT_2
      funnel_hi = sh_is_rot ? a[XLEN-2:0] : {(XLEN - 1){1'b0}};
`else
      funnel_hi = sh_is_rot ? a[XLEN-2:0]
                            : (sh_is_arith ? {(XLEN - 1){a[XLEN-1]}} : {(XLEN - 1){1'b0}});
`endif
`endif
      funnel_lo = a;
    end
  end

  // Explicit 6-stage logarithmic 127->64 right funnel shifter (depth 6).
  always_comb begin : shared_funnel_shift
    logic [126:0] st_in;
    logic [94:0]  st5;
    logic [78:0]  st4;
    logic [70:0]  st3;
    logic [66:0]  st2;
    logic [64:0]  st1;

    st_in      = {funnel_hi, funnel_lo};
    st5        = funnel_sh[5] ? st_in[126:32] : st_in[94:0];
    st4        = funnel_sh[4] ? st5[94:16]    : st5[78:0];
    st3        = funnel_sh[3] ? st4[78:8]     : st4[70:0];
    st2        = funnel_sh[2] ? st3[70:4]     : st3[66:0];
    st1        = funnel_sh[1] ? st2[66:2]     : st2[64:0];
    funnel_out = funnel_sh[0] ? st1[64:1]     : st1[63:0];
  end

  // =========================================================================
  // 3. SHARED BITWISE LOGIC PLANE (AND/OR/XOR + ANDN/ORN/XNOR + Zbs)
  // =========================================================================
  logic [XLEN-1:0] logic_b;
  logic [XLEN-1:0] logic_and, logic_or, logic_xor, logic_res;
  logic [1:0]      logic_op_sel;  // 0=AND, 1=OR, 2=XOR

  always_comb begin : shared_logic_prep
    logic_b      = b;
    logic_op_sel = 2'd0;
    if (ext_valid_i) begin
      case (ext_op_i)
        EXT_ALU_FLAGS_OR:  logic_op_sel = 2'd1;
        EXT_ALU_FLAGS_XOR: logic_op_sel = 2'd2;
        default:           logic_op_sel = 2'd0;
      endcase
    end else begin
      case (op)
        mosaic_pkg::ALU_AND:   begin logic_b = b;         logic_op_sel = 2'd0; end
        mosaic_pkg::ALU_ANDN:  begin logic_b = ~b;        logic_op_sel = 2'd0; end
        mosaic_pkg::ALU_BCLR,
        mosaic_pkg::ALU_BCLRI: begin logic_b = ~bit_mask; logic_op_sel = 2'd0; end
        mosaic_pkg::ALU_OR:    begin logic_b = b;         logic_op_sel = 2'd1; end
        mosaic_pkg::ALU_ORN:   begin logic_b = ~b;        logic_op_sel = 2'd1; end
        mosaic_pkg::ALU_BSET,
        mosaic_pkg::ALU_BSETI: begin logic_b = bit_mask;  logic_op_sel = 2'd1; end
        mosaic_pkg::ALU_XOR:   begin logic_b = b;         logic_op_sel = 2'd2; end
        mosaic_pkg::ALU_XNOR:  begin logic_b = ~b;        logic_op_sel = 2'd2; end
        mosaic_pkg::ALU_BINV,
        mosaic_pkg::ALU_BINVI: begin logic_b = bit_mask;  logic_op_sel = 2'd2; end
        default:               begin logic_b = b;         logic_op_sel = 2'd0; end
      endcase
    end
  end

  assign logic_and = a & logic_b;
  assign logic_or  = a | logic_b;
  assign logic_xor = a ^ logic_b;
  assign logic_res = (logic_op_sel == 2'd0) ? logic_and :
                     (logic_op_sel == 2'd1) ? logic_or  : logic_xor;

  // =========================================================================
  // 4. SHARED O(log 64) LZC TREE (CLZ/CTZ/CLZW/CTZW) & CSA CPOP TREE
  // =========================================================================
  // Select LZC/CPOP inputs directly from `a` + minimal op bits (no multi-stage
  // `is_lzc_op`/`is_cpop_op` pre-clamp fanout barrier on the critical path).
  logic [63:0] lzc_in, cpop_in;
  logic [6:0]  lzc_v, cpop_v;

  always_comb begin : shared_bitcnt_prep
    case (op)
      mosaic_pkg::ALU_CLZ:   lzc_in = a;
      mosaic_pkg::ALU_CTZ:   lzc_in = bitrev64(a);
`ifdef MOSAIC_ALU_MUTANT_WORD_COUNTS_FULL_WIDTH
      mosaic_pkg::ALU_CLZW:  lzc_in = a;
      mosaic_pkg::ALU_CTZW:  lzc_in = bitrev64(a);
`else
      mosaic_pkg::ALU_CLZW:  lzc_in = {a_low, 32'hFFFF_FFFF};
      mosaic_pkg::ALU_CTZW:  lzc_in = {bitrev32(a_low), 32'hFFFF_FFFF};
`endif
      default:               lzc_in = a;
    endcase

`ifdef MOSAIC_ALU_MUTANT_WORD_COUNTS_FULL_WIDTH
    cpop_in = a;
`else
    cpop_in = (op == mosaic_pkg::ALU_CPOPW) ? a_zx : a;
`endif
  end

  assign lzc_v  = lzc64_tree(lzc_in);
  assign cpop_v = cpop64_tree(cpop_in);

  // =========================================================================
  // 5. BYTE / BIT PERMUTATIONS (Zbb orc.b/rev8 + Zbkb + Zbkx + Zbc)
  // =========================================================================
  logic [XLEN-1:0] orc_b_result, rev8_result;
  logic [XLEN-1:0] zbkb_result, zbkx_result, zbc_result;

  always_comb begin : zbb_byte_ops
    for (int bi = 0; bi < XLEN / 8; bi++) begin
      orc_b_result[bi*8 +: 8] = (|a[bi*8 +: 8]) ? 8'hFF : 8'h00;
      rev8_result[bi*8 +: 8]  = a[(XLEN / 8 - 1 - bi)*8 +: 8];
    end
  end

  // Zbkb: pure-wiring bit/byte packs and shuffles
  if (ENABLE_ZBKB) begin : g_zbkb
    logic [XLEN-1:0] brev8_v, zip32_v, unzip32_v, zip64_v, unzip64_v;
    always_comb begin : zbkb_comb
      for (int bi = 0; bi < 8; bi++) begin
        for (int k = 0; k < 8; k++) begin
          brev8_v[bi*8 + k] = a[bi*8 + (7 - k)];
        end
      end
      zip32_v   = LOGIC_ZERO;
      unzip32_v = LOGIC_ZERO;
      for (int i = 0; i < 16; i++) begin
        zip32_v[2*i]      = a[i];
        zip32_v[2*i + 1]  = a[i + 16];
        unzip32_v[i]      = a[2*i];
        unzip32_v[i + 16] = a[2*i + 1];
      end
      for (int i = 0; i < 32; i++) begin
        zip64_v[2*i]      = a[i];
        zip64_v[2*i + 1]  = a[i + 32];
        unzip64_v[i]      = a[2*i];
        unzip64_v[i + 32] = a[2*i + 1];
      end
      case (ext_op_i)
        EXT_PACK:    zbkb_result = {b[31:0], a[31:0]};
        EXT_PACKH:   zbkb_result = {48'd0, b[7:0], a[7:0]};
        EXT_PACKW:   zbkb_result = extend_word({b[15:0], a[15:0]});
        EXT_BREV8:   zbkb_result = brev8_v;
        EXT_ZIP:     zbkb_result = zip32_v;
        EXT_UNZIP:   zbkb_result = unzip32_v;
        EXT_ZIP64:   zbkb_result = zip64_v;
        EXT_UNZIP64: zbkb_result = unzip64_v;
        default:     zbkb_result = LOGIC_ZERO;
      endcase
    end
  end else begin : g_no_zbkb
    assign zbkb_result = LOGIC_ZERO;
  end

  // Zbkx: single shared 16x16 nibble crossbar serving both xperm4 and xperm8
  if (ENABLE_ZBKX) begin : g_zbkx
    logic            is_xperm_op, is_xperm8;
    logic [XLEN-1:0] xperm_a_in, xperm_b_in;
    assign is_xperm_op = ext_valid_i && ((ext_op_i == EXT_XPERM4) || (ext_op_i == EXT_XPERM8));
    assign is_xperm8   = (ext_op_i == EXT_XPERM8);
    assign xperm_a_in  = is_xperm_op ? a : LOGIC_ZERO;
    assign xperm_b_in  = is_xperm_op ? b : LOGIC_ZERO;
    always_comb begin : zbkx_crossbar
      for (int nib = 0; nib < 16; nib++) begin
        logic [3:0] idx_v;
        logic       oob_v;
        if (is_xperm8) begin
          idx_v = {xperm_b_in[(nib >> 1)*8 +: 3], nib[0]};
          oob_v = |xperm_b_in[(nib >> 1)*8 + 3 +: 5];
        end else begin
          idx_v = xperm_b_in[nib*4 +: 4];
          oob_v = 1'b0;
        end
        zbkx_result[nib*4 +: 4] = oob_v ? 4'd0 : select_nib16(xperm_a_in, idx_v);
      end
    end
  end else begin : g_no_zbkx
    assign zbkx_result = LOGIC_ZERO;
  end

  // Zbc: single shared Karatsuba clmul64_lo serving clmul/clmulh/clmulr via bitrev64
  // Operand isolation (OI-6): clamp Karatsuba tree inputs to 0 unless EXT_CLMUL* active.
  if (ENABLE_ZBC) begin : g_zbc
    logic        is_clmul_op, is_clmul_rev;
    logic [63:0] clmul_a_raw, clmul_b_raw, clmul_a_in, clmul_b_in, clmul_raw, clmul_rev_out;
    assign is_clmul_op   = ext_valid_i &&
                           ((ext_op_i == EXT_CLMUL) || (ext_op_i == EXT_CLMULH) ||
                            (ext_op_i == EXT_CLMULR));
    assign is_clmul_rev  = (ext_op_i == EXT_CLMULH) || (ext_op_i == EXT_CLMULR);
    assign clmul_a_raw   = is_clmul_op ? a : 64'd0;
    assign clmul_b_raw   = is_clmul_op ? b : 64'd0;
    assign clmul_a_in    = is_clmul_rev ? bitrev64(clmul_a_raw) : clmul_a_raw;
    assign clmul_b_in    = is_clmul_rev ? bitrev64(clmul_b_raw) : clmul_b_raw;
    assign clmul_raw     = clmul64_lo(clmul_a_in, clmul_b_in);
    assign clmul_rev_out = bitrev64(clmul_raw);
    always_comb begin : zbc_select
      case (ext_op_i)
        EXT_CLMUL:  zbc_result = clmul_raw;
        EXT_CLMULH: zbc_result = {1'b0, clmul_rev_out[63:1]};
        EXT_CLMULR: zbc_result = clmul_rev_out;
        default:    zbc_result = LOGIC_ZERO;
      endcase
    end
  end else begin : g_no_zbc
    assign zbc_result = LOGIC_ZERO;
  end

  // =========================================================================
  // 6. COMPACT 1-CYCLE CHIMERA AUX6 & SPLIT {CF, SPAZO} FLAG TAP
  // =========================================================================
  logic [5:0] chimera_aux6_c;
  logic       split_cf_c;
  logic [4:0] split_spazo_c;
  logic       add_zero32_fast_c;
  logic       add_zero64_fast_c;
  if (ENABLE_FLAG_TAPS) begin : g_flags
    logic [XLEN-1:0] add_zvec;
    logic            add_z8, add_z16, add_z32, add_z64;
    logic            c4_raw, c8_raw, c16_raw, c32_raw, c_raw_sz;
    logic            is_logic_flags;
    logic [7:0]      flag_lo8;
    logic [3:0]      flag_signs;
    logic            f_c, f_v, f_z, f_n, f_p, f_a;
    logic            sa_sz, sbeff_sz;

    // Cortadella carry-free parallel zero-detection for Chimera aux6 `f_z` flag.
    assign add_zvec[0]        = add_a[0] ^ add_b[0] ^ add_cin;
    assign add_zvec[XLEN-1:1] = (add_a[XLEN-1:1] ^ add_b[XLEN-1:1]) ^
                                (add_a[XLEN-2:0] | add_b[XLEN-2:0]);
    assign add_z8  = (add_zvec[7:0]   == 8'd0);
    assign add_z16 = add_z8  && (add_zvec[15:8]  == 8'd0);
    assign add_z32 = add_z16 && (add_zvec[31:16] == 16'd0);
    assign add_z64 = add_z32 && (add_zvec[63:32] == 32'd0);
    assign add_zero32_fast_c = add_z32;
    assign add_zero64_fast_c = add_z64;

    assign c4_raw  = add_sum[4]  ^ add_a[4]  ^ add_b[4];
    assign c8_raw  = add_sum[8]  ^ add_a[8]  ^ add_b[8];
    assign c16_raw = add_sum[16] ^ add_a[16] ^ add_b[16];
    assign c32_raw = add_sum[32] ^ add_a[32] ^ add_b[32];

    always_comb begin : chimera_flag_tap
      case (flag_sz_i)
        2'd0:    c_raw_sz = c8_raw;
        2'd1:    c_raw_sz = c16_raw;
        2'd2:    c_raw_sz = c32_raw;
        default: c_raw_sz = add_cout;
      endcase

      is_logic_flags = (ext_op_i == EXT_ALU_FLAGS_AND) ||
                       (ext_op_i == EXT_ALU_FLAGS_OR)  ||
                       (ext_op_i == EXT_ALU_FLAGS_XOR);
      flag_lo8   = is_logic_flags ? logic_res[7:0] : add_sum[7:0];
      flag_signs = is_logic_flags
                   ? {logic_res[63], logic_res[31], logic_res[15], logic_res[7]}
                   : {add_sum[63],   add_sum[31],   add_sum[15],   add_sum[7]};

      if (is_logic_flags) begin
        case (flag_sz_i)
          2'd0:    f_z = (logic_res[7:0]  == 8'd0);
          2'd1:    f_z = (logic_res[15:0] == 16'd0);
          2'd2:    f_z = (logic_res[31:0] == 32'd0);
          default: f_z = (logic_res       == 64'd0);
        endcase
      end else begin
        case (flag_sz_i)
          2'd0:    f_z = add_z8;
          2'd1:    f_z = add_z16;
          2'd2:    f_z = add_z32;
          default: f_z = add_z64;
        endcase
      end
      f_n      = sign_at_sz(flag_signs, flag_sz_i);
      f_p      = ~(^flag_lo8);
      sa_sz    = sign_at_sz({a[63], a[31], a[15], a[7]}, flag_sz_i);
      sbeff_sz = sign_at_sz({add_b[63], add_b[31], add_b[15], add_b[7]}, flag_sz_i);

      if (is_logic_flags) begin
        f_c = 1'b0;
        f_v = 1'b0;
        f_a = 1'b0;
      end else begin
        f_c = add_is_sub ? ~c_raw_sz : c_raw_sz;
        f_v = (sa_sz == sbeff_sz) && (f_n != sa_sz);
        f_a = add_is_sub ? ~c4_raw : c4_raw;
      end
      chimera_aux6_c = chimera_aux6_pack(f_c, f_v, f_z, f_n, f_p, f_a);
    end

    // W4 v3.1 Phase 4A Split {CF, SPAZO = {SF, PF, AF, ZF, OF}} Flag Tap
    // Supports ADD/SUB/ADDW/SUBW/EXT_ADD_CARRY/EXT_SUB_BORROW/EXT_ALU_FLAGS_*,
    // bitwise AND/OR/XOR/ANDN/ORN/XNOR, and shifts SLL/SLLW/SRL/SRLW/SRA/SRAW
    // across 8b/16b/32b/64b widths (`flag_size_i`).
    always_comb begin : split_flag_tap
      logic        sp_is_logic_v;
      logic        sp_is_shl_v;
      logic        sp_is_shr_v;
      logic        sp_is_sra_v;
      logic        sp_is_word_op_v;
      logic [1:0]  sp_fsize_v;
      logic        sp_c_raw_v;
      logic        sp_sa_v, sp_sb_v;
      logic        sp_cf_v, sp_sf_v, sp_pf_v, sp_af_v, sp_zf_v, sp_of_v;
      logic [5:0]  sp_shamt_v;
      logic [63:0] sp_sh_res_v;
      logic [31:0] sp_shr_in_v;
      logic [31:0] sp_shr_32_v;
      logic [6:0]  sp_w_bits_v;
      logic [5:0]  sp_sh_lidx_v;
      logic [5:0]  sp_sh_ridx_v;

      sp_is_logic_v   = ext_valid_i
                        ? ((ext_op_i == EXT_ALU_FLAGS_AND) ||
                           (ext_op_i == EXT_ALU_FLAGS_OR)  ||
                           (ext_op_i == EXT_ALU_FLAGS_XOR))
                        : ((op == mosaic_pkg::ALU_AND)  || (op == mosaic_pkg::ALU_OR)  ||
                           (op == mosaic_pkg::ALU_XOR)  || (op == mosaic_pkg::ALU_ANDN) ||
                           (op == mosaic_pkg::ALU_ORN)  || (op == mosaic_pkg::ALU_XNOR));
      sp_is_shl_v     = !ext_valid_i && ((op == mosaic_pkg::ALU_SLL) || (op == mosaic_pkg::ALU_SLLW));
      sp_is_shr_v     = !ext_valid_i && ((op == mosaic_pkg::ALU_SRL) || (op == mosaic_pkg::ALU_SRLW) ||
                                         (op == mosaic_pkg::ALU_SRA) || (op == mosaic_pkg::ALU_SRAW));
      sp_is_sra_v     = !ext_valid_i && ((op == mosaic_pkg::ALU_SRA) || (op == mosaic_pkg::ALU_SRAW));
      sp_is_word_op_v = !ext_valid_i && ((op == mosaic_pkg::ALU_ADDW) || (op == mosaic_pkg::ALU_SUBW) ||
                                         (op == mosaic_pkg::ALU_SLLW) || (op == mosaic_pkg::ALU_SRLW) ||
                                         (op == mosaic_pkg::ALU_SRAW));
      // Clamp 64-bit default `flag_size_i == 2'd3` down to 32-bit (`2'd2`) on `*W` ops.
      sp_fsize_v      = {flag_size_i[1], flag_size_i[0] & ~(flag_size_i[1] & sp_is_word_op_v)};

      case (sp_fsize_v)
        2'd0:    begin sp_c_raw_v = c8_raw;   sp_w_bits_v = 7'd8;  end
        2'd1:    begin sp_c_raw_v = c16_raw;  sp_w_bits_v = 7'd16; end
        2'd2:    begin sp_c_raw_v = c32_raw;  sp_w_bits_v = 7'd32; end
        default: begin sp_c_raw_v = add_cout; sp_w_bits_v = 7'd64; end
      endcase

      sp_shamt_v = (sp_fsize_v == 2'd3) ? b[5:0] : {1'b0, b[4:0]};

      // Sub-64b right-shift helper so 8b/16b/32b SRL/SRA flags are exact even
      // when upper bits of `a` are nonzero.
      case (sp_fsize_v)
        2'd0:    sp_shr_in_v = sp_is_sra_v ? {{24{a[7]}},  a[7:0]}  : {24'd0, a[7:0]};
        2'd1:    sp_shr_in_v = sp_is_sra_v ? {{16{a[15]}}, a[15:0]} : {16'd0, a[15:0]};
        default: sp_shr_in_v = a[31:0];
      endcase
      if (sp_is_sra_v) begin
        sp_shr_32_v = $unsigned($signed(sp_shr_in_v) >>> sp_shamt_v[4:0]);
      end else begin
        sp_shr_32_v = sp_shr_in_v >> sp_shamt_v[4:0];
      end

      sp_sh_res_v = 64'd0;
      if (sp_is_shl_v) begin
        sp_sh_res_v = (sp_fsize_v == 2'd3) ? funnel_out : ({32'd0, a[31:0]} << sp_shamt_v[4:0]);
      end else if (sp_is_shr_v) begin
        sp_sh_res_v = (sp_fsize_v == 2'd3) ? funnel_out : {32'd0, sp_shr_32_v};
      end

      sp_sh_lidx_v = 6'(sp_w_bits_v - {1'b0, sp_shamt_v});
      sp_sh_ridx_v = sp_shamt_v - 6'd1;

      sp_cf_v = 1'b0;
      sp_sf_v = 1'b0;
      sp_pf_v = 1'b0;
      sp_af_v = 1'b0;
      sp_zf_v = 1'b0;
      sp_of_v = 1'b0;

      if (sp_is_logic_v) begin
        case (sp_fsize_v)
          2'd0:    sp_zf_v = (logic_res[7:0]  == 8'd0);
          2'd1:    sp_zf_v = (logic_res[15:0] == 16'd0);
          2'd2:    sp_zf_v = (logic_res[31:0] == 32'd0);
          default: sp_zf_v = (logic_res       == 64'd0);
        endcase
        sp_sf_v = sign_at_sz({logic_res[63], logic_res[31], logic_res[15], logic_res[7]}, sp_fsize_v);
        sp_pf_v = ~(^logic_res[7:0]);
        sp_cf_v = 1'b0;
        sp_af_v = 1'b0;
        sp_of_v = 1'b0;
      end else if (sp_is_shl_v) begin
        case (sp_fsize_v)
          2'd0:    sp_zf_v = (sp_sh_res_v[7:0]  == 8'd0);
          2'd1:    sp_zf_v = (sp_sh_res_v[15:0] == 16'd0);
          2'd2:    sp_zf_v = (sp_sh_res_v[31:0] == 32'd0);
          default: sp_zf_v = (sp_sh_res_v       == 64'd0);
        endcase
        sp_sf_v = sign_at_sz({sp_sh_res_v[63], sp_sh_res_v[31], sp_sh_res_v[15], sp_sh_res_v[7]}, sp_fsize_v);
        sp_pf_v = ~(^sp_sh_res_v[7:0]);
        sp_af_v = 1'b0;
        if ((sp_shamt_v != 6'd0) && ({1'b0, sp_shamt_v} <= sp_w_bits_v)) begin
          sp_cf_v = a[sp_sh_lidx_v];
        end else begin
          sp_cf_v = 1'b0;
        end
        sp_of_v = (sp_shamt_v == 6'd1) ? (sp_sf_v ^ sp_cf_v) : 1'b0;
      end else if (sp_is_shr_v) begin
        case (sp_fsize_v)
          2'd0:    sp_zf_v = (sp_sh_res_v[7:0]  == 8'd0);
          2'd1:    sp_zf_v = (sp_sh_res_v[15:0] == 16'd0);
          2'd2:    sp_zf_v = (sp_sh_res_v[31:0] == 32'd0);
          default: sp_zf_v = (sp_sh_res_v       == 64'd0);
        endcase
        sp_sf_v = sign_at_sz({sp_sh_res_v[63], sp_sh_res_v[31], sp_sh_res_v[15], sp_sh_res_v[7]}, sp_fsize_v);
        sp_pf_v = ~(^sp_sh_res_v[7:0]);
        sp_af_v = 1'b0;
        if (sp_shamt_v == 6'd0) begin
          sp_cf_v = 1'b0;
        end else if ({1'b0, sp_shamt_v} <= sp_w_bits_v) begin
          sp_cf_v = a[sp_sh_ridx_v];
        end else begin
          sp_cf_v = sp_is_sra_v ? sign_at_sz({a[63], a[31], a[15], a[7]}, sp_fsize_v) : 1'b0;
        end
        sp_of_v = (!sp_is_sra_v && (sp_shamt_v == 6'd1))
                  ? sign_at_sz({a[63], a[31], a[15], a[7]}, sp_fsize_v)
                  : 1'b0;
      end else begin
        case (sp_fsize_v)
          2'd0:    sp_zf_v = add_z8;
          2'd1:    sp_zf_v = add_z16;
          2'd2:    sp_zf_v = add_z32;
          default: sp_zf_v = add_z64;
        endcase
        sp_sf_v = sign_at_sz({add_sum[63], add_sum[31], add_sum[15], add_sum[7]}, sp_fsize_v);
        sp_pf_v = ~(^add_sum[7:0]);
        sp_sa_v = sign_at_sz({a[63], a[31], a[15], a[7]}, sp_fsize_v);
        sp_sb_v = sign_at_sz({add_b[63], add_b[31], add_b[15], add_b[7]}, sp_fsize_v);
        sp_cf_v = add_is_sub ? ~sp_c_raw_v : sp_c_raw_v;
        sp_of_v = (sp_sa_v == sp_sb_v) && (sp_sf_v != sp_sa_v);
        sp_af_v = add_is_sub ? ~c4_raw : c4_raw;
      end

      split_cf_c    = sp_cf_v;
      split_spazo_c = {sp_sf_v, sp_pf_v, sp_af_v, sp_zf_v, sp_of_v};
    end
  end else begin : g_no_flags
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_no_flags_c;
    assign unused_no_flags_c = ^{cin_i, flag_sz_i, flag_size_i, add_cout};
    /* verilator lint_on UNUSEDSIGNAL */
    assign chimera_aux6_c    = 6'd0;
    assign split_cf_c        = 1'b0;
    assign split_spazo_c     = 5'd0;
    assign add_zero32_fast_c = (add_sum[WLEN-1:0] == {WLEN{1'b0}});
    assign add_zero64_fast_c = (add_sum == LOGIC_ZERO);
  end

  assign alu_cf_o    = split_cf_c;
  assign alu_spazo_o = split_spazo_c;

  // Single-cycle generic 64-bit bit-tag guard (R01 == 0)
`ifdef MOSAIC_ALU_MUTANT_TAG_GUARD_PASS
  // NEGATIVE CONTROL: tag guard silently passes every mismatch!
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_tg_mut_c;
  assign unused_tg_mut_c  = ^{tag_guard_en_i, tag_guard_mask_i, tag_guard_exp_i};
  /* verilator lint_on UNUSEDSIGNAL */
  assign tag_guard_fail_o = 1'b0;
`else
  assign tag_guard_fail_o = tag_guard_en_i &&
                            (|((a ^ tag_guard_exp_i) & tag_guard_mask_i));
`endif

  // =========================================================================
  // 7. COMPACT HIERARCHICAL RESULT MUX & SHARED WORD SIGN-EXTEND
  // =========================================================================
  logic b_is_zero;
`ifdef MOSAIC_ALU_MUTANT_6
  // NEGATIVE CONTROL (I-093): Zicond inspects only low 32 bits of rs2.
  assign b_is_zero = (b[WLEN-1:0] == {WLEN{1'b0}});
`else
  assign b_is_zero = (b == LOGIC_ZERO);
`endif

  // Compact 7-bit scalar output bus (SLT/SLTU/BEXT/CLZ/CTZ/CPOP/aux6)
  logic [6:0] small_res;
  logic       slt_bit;
`ifdef MOSAIC_ALU_MUTANT_4
  assign slt_bit = lt_unsigned;
`else
  assign slt_bit = lt_signed;
`endif

  // Shared {a, b, 0} operand selector (MIN/MINU/MAX/MAXU/PASSB/CZERO/ZERO/default)
  logic [1:0] ab0_sel;  // 0=ZERO, 1=a, 2=b
  logic [XLEN-1:0] ab0_res;
  always_comb begin : shared_ab0_select
    ab0_sel = 2'd0;
    case (op)
      mosaic_pkg::ALU_PASSB:     ab0_sel = 2'd2;
      mosaic_pkg::ALU_MAX:       ab0_sel = lt_signed   ? 2'd2 : 2'd1;
      mosaic_pkg::ALU_MAXU:      ab0_sel = lt_unsigned ? 2'd2 : 2'd1;
      mosaic_pkg::ALU_MIN:       ab0_sel = lt_signed   ? 2'd1 : 2'd2;
      mosaic_pkg::ALU_MINU:      ab0_sel = lt_unsigned ? 2'd1 : 2'd2;
      mosaic_pkg::ALU_CZERO_EQZ: ab0_sel = b_is_zero   ? 2'd0 : 2'd1;
      mosaic_pkg::ALU_CZERO_NEZ: ab0_sel = !b_is_zero  ? 2'd0 : 2'd1;
      default:                   ab0_sel = 2'd0;
    endcase
    ab0_res = (ab0_sel == 2'd1) ? a : ((ab0_sel == 2'd2) ? b : LOGIC_ZERO);
  end

  // Wave 25 P6 helpers: 1-cycle RFC 1071 ones'-complement 16b fold (5:2 CSA +
  // parallel carry-select end-around fold) & flat O(log 32) GF(2) CRC32C step.
  function automatic logic [15:0] fold_rfc1071_64(
      input logic [63:0] data64,
      input logic [15:0] seed16
  );
    logic [15:0] w0, w1, w2, w3, w4;
    logic [15:0] s1_v, c1_v, s2_v, c2_v;
    logic [18:0] a3_v, b3_v, c3_v, s3_v, sum19_v;
    logic [17:0] cy3_v;
    logic [16:0] f1_0_v;
    logic [15:0] f1_1_v;
    begin
      w0   = data64[15:0];
      w1   = data64[31:16];
      w2   = data64[47:32];
      w3   = data64[63:48];
      w4   = seed16;
      // 5->2 carry-save reduction (3 FA levels instead of 4 serial adders)
      s1_v = w0 ^ w1 ^ w2;
      c1_v = (w0 & w1) | (w0 & w2) | (w1 & w2);
      s2_v = s1_v ^ w3 ^ w4;
      c2_v = (s1_v & w3) | (s1_v & w4) | (w3 & w4);
      a3_v = {3'b000, s2_v};
      b3_v = {2'b00,  c1_v, 1'b0};
      c3_v = {2'b00,  c2_v, 1'b0};
      s3_v  = a3_v ^ b3_v ^ c3_v;
      cy3_v = (a3_v[17:0] & b3_v[17:0]) | (a3_v[17:0] & c3_v[17:0]) | (b3_v[17:0] & c3_v[17:0]);
      sum19_v = s3_v + {cy3_v, 1'b0};
      // Parallel carry-select end-around fold (sum19[18:16] in 0..4)
      f1_0_v  = {1'b0, sum19_v[15:0]} + {14'd0, sum19_v[18:16]};
      f1_1_v  = sum19_v[15:0] + {13'd0, sum19_v[18:16]} + 16'd1;
      fold_rfc1071_64 = ~(f1_0_v[16] ? f1_1_v : f1_0_v[15:0]);
    end
  endfunction

  function automatic logic [31:0] crc32c_step32(
      input logic [31:0] crc_in,
      input logic [31:0] data32
  );
    logic [31:0] x_v;
    begin
      // Exact flat GF(2) parity matrix for 32 reflected CRC-32C steps
      // (poly 0x82F63B78): depth 4 XORs instead of a 32-stage serial loop.
      x_v = crc_in ^ data32;
      crc32c_step32[ 0] = ^(x_v & 32'h1F91CAF6);
      crc32c_step32[ 1] = ^(x_v & 32'h3F2395EC);
      crc32c_step32[ 2] = ^(x_v & 32'h7E472BD8);
      crc32c_step32[ 3] = ^(x_v & 32'hFC8E57B1);
      crc32c_step32[ 4] = ^(x_v & 32'hE68D6595);
      crc32c_step32[ 5] = ^(x_v & 32'hD28B01DD);
      crc32c_step32[ 6] = ^(x_v & 32'hBA87C94C);
      crc32c_step32[ 7] = ^(x_v & 32'h6A9E586F);
      crc32c_step32[ 8] = ^(x_v & 32'hD53CB0DE);
      crc32c_step32[ 9] = ^(x_v & 32'hB5E8AB4B);
      crc32c_step32[10] = ^(x_v & 32'h74409C60);
      crc32c_step32[11] = ^(x_v & 32'hE88138C1);
      crc32c_step32[12] = ^(x_v & 32'hCE93BB74);
      crc32c_step32[13] = ^(x_v & 32'h82B6BC1F);
      crc32c_step32[14] = ^(x_v & 32'h1AFCB2C8);
      crc32c_step32[15] = ^(x_v & 32'h35F96591);
      crc32c_step32[16] = ^(x_v & 32'h6BF2CB23);
      crc32c_step32[17] = ^(x_v & 32'hD7E59646);
      crc32c_step32[18] = ^(x_v & 32'hB05AE67B);
      crc32c_step32[19] = ^(x_v & 32'h7F240600);
      crc32c_step32[20] = ^(x_v & 32'hFE480C00);
      crc32c_step32[21] = ^(x_v & 32'hE301D2F6);
      crc32c_step32[22] = ^(x_v & 32'hD9926F1B);
      crc32c_step32[23] = ^(x_v & 32'hACB514C0);
      crc32c_step32[24] = ^(x_v & 32'h46FBE377);
      crc32c_step32[25] = ^(x_v & 32'h8DF7C6EE);
      crc32c_step32[26] = ^(x_v & 32'h047E472B);
      crc32c_step32[27] = ^(x_v & 32'h08FC8E57);
      crc32c_step32[28] = ^(x_v & 32'h11F91CAF);
      crc32c_step32[29] = ^(x_v & 32'h23F2395E);
      crc32c_step32[30] = ^(x_v & 32'h47E472BD);
      crc32c_step32[31] = ^(x_v & 32'h8FC8E57B);
    end
  endfunction

  function automatic logic [63:0] eval_tag_guard_eq(
      /* verilator lint_off UNUSEDSIGNAL */
      input logic [63:0] val_a,
      input logic [63:0] val_b
      /* verilator lint_on UNUSEDSIGNAL */
  );
    logic [15:0] g_sel16_v;
    logic        g_fail_v;
    begin
      g_sel16_v = val_b[48] ? val_a[63:48] : val_a[15:0];
      g_fail_v  = ((g_sel16_v & val_b[31:16]) != val_b[15:0]);
      eval_tag_guard_eq = g_fail_v ? {16'hDEAD, 32'd0, val_b[47:32]} : 64'd0;
    end
  endfunction

  // Compact misc/byte/ext bus
  logic [XLEN-1:0] misc_res;
  always_comb begin : misc_select
    small_res = 7'd0;
    if (ext_valid_i) begin
      small_res = {1'b0, chimera_aux6_c};
      case (ext_op_i)
        EXT_CLMUL,
        EXT_CLMULH,
        EXT_CLMULR:        misc_res = zbc_result;
        EXT_PACK,
        EXT_PACKH,
        EXT_PACKW,
        EXT_BREV8,
        EXT_ZIP,
        EXT_UNZIP,
        EXT_ZIP64,
        EXT_UNZIP64:       misc_res = zbkb_result;
        EXT_XPERM4,
        EXT_XPERM8:        misc_res = zbkx_result;
        EXT_ALU_FLAGS_ADD,
        EXT_ALU_FLAGS_SUB,
        EXT_ALU_FLAGS_AND,
        EXT_ALU_FLAGS_OR,
        EXT_ALU_FLAGS_XOR: misc_res = ENABLE_FLAG_TAPS ? {{(XLEN - 7){1'b0}}, small_res} : LOGIC_ZERO;
        EXT_TAG_GUARD_EQ:  misc_res = eval_tag_guard_eq(a, b);
        EXT_FOLD_CSUM: begin
          misc_res = b[0]
                   ? {32'd0, crc32c_step32(b[63:32], a[31:0] ^ a[63:32])}
                   : {48'd0, fold_rfc1071_64(a, b[31:16])};
        end
        default:           misc_res = LOGIC_ZERO;
      endcase
    end else begin
      case (op)
        mosaic_pkg::ALU_SLT:       small_res = {6'd0, slt_bit};
        mosaic_pkg::ALU_SLTU:      small_res = {6'd0, lt_unsigned};
        mosaic_pkg::ALU_BEXT,
        mosaic_pkg::ALU_BEXTI:     small_res = {6'd0, funnel_out[0]};
        mosaic_pkg::ALU_CLZ,
        mosaic_pkg::ALU_CTZ,
        mosaic_pkg::ALU_CLZW,
        mosaic_pkg::ALU_CTZW:      small_res = lzc_v;
        mosaic_pkg::ALU_CPOP,
        mosaic_pkg::ALU_CPOPW:     small_res = cpop_v;
        default:                   small_res = 7'd0;
      endcase

      case (op)
        mosaic_pkg::ALU_SEXT_B:    misc_res = {{(XLEN - 8){a[7]}}, a[7:0]};
        mosaic_pkg::ALU_SEXT_H:    misc_res = {{(XLEN - 16){a[15]}}, a[15:0]};
        mosaic_pkg::ALU_ZEXT_H:    misc_res = {{(XLEN - 16){1'b0}}, a[15:0]};
        mosaic_pkg::ALU_ORC_B:     misc_res = orc_b_result;
        mosaic_pkg::ALU_REV8:      misc_res = rev8_result;
        mosaic_pkg::ALU_SLT,
        mosaic_pkg::ALU_SLTU,
        mosaic_pkg::ALU_BEXT,
        mosaic_pkg::ALU_BEXTI,
        mosaic_pkg::ALU_CLZ,
        mosaic_pkg::ALU_CTZ,
        mosaic_pkg::ALU_CLZW,
        mosaic_pkg::ALU_CTZW,
        mosaic_pkg::ALU_CPOP,
        mosaic_pkg::ALU_CPOPW:     misc_res = {{(XLEN - 7){1'b0}}, small_res};
        default:                   misc_res = ab0_res;
      endcase
    end
  end

  // Balanced 3-level 4-ary 64-bit / 32-bit zero detectors
  function automatic logic is_zero32_tree(input logic [31:0] x);
    logic [7:0] g1;
    logic [1:0] g2;
    begin
      for (int i = 0; i < 8; i++) begin
        g1[i] = x[4*i] | x[4*i + 1] | x[4*i + 2] | x[4*i + 3];
      end
      g2[0] = g1[0] | g1[1] | g1[2] | g1[3];
      g2[1] = g1[4] | g1[5] | g1[6] | g1[7];
      is_zero32_tree = ~(g2[0] | g2[1]);
    end
  endfunction

  function automatic logic is_zero64_tree(input logic [63:0] x);
    is_zero64_tree = is_zero32_tree(x[31:0]) & is_zero32_tree(x[63:32]);
  endfunction

  // Pre-mux per-lane parallel zero predicates (eliminates post-result 64b NOR tree!)
  logic z_is32_c;
  logic z_lane0_c, z_lane1_c, z_lane2_c, z_lane3_c, z_alt_c;

  // Top-level 4:1 lane mux + single shared word sign/zero extension
  logic [1:0]      lane_sel;      // 0=adder, 1=shifter, 2=logic, 3=misc/ab0
  logic            is_word_sext;
  logic            is_word_zext;
  logic [XLEN-1:0] raw_result;

  always_comb begin : lane_select_ctrl
    lane_sel     = 2'd3;
    is_word_sext = 1'b0;
    is_word_zext = 1'b0;

    if (ext_valid_i) begin
      if (ENABLE_FLAG_TAPS && ((ext_op_i == EXT_ADD_CARRY) || (ext_op_i == EXT_SUB_BORROW))) begin
        lane_sel = 2'd0;
      end else begin
        lane_sel = 2'd3;
      end
    end else begin
      case (op)
        mosaic_pkg::ALU_ADD,
        mosaic_pkg::ALU_SUB,
        mosaic_pkg::ALU_SH1ADD,
        mosaic_pkg::ALU_SH2ADD,
        mosaic_pkg::ALU_SH3ADD,
        mosaic_pkg::ALU_ADD_UW,
        mosaic_pkg::ALU_SH1ADD_UW,
        mosaic_pkg::ALU_SH2ADD_UW,
        mosaic_pkg::ALU_SH3ADD_UW: lane_sel = 2'd0;

        mosaic_pkg::ALU_ADDW,
        mosaic_pkg::ALU_SUBW: begin
          lane_sel     = 2'd0;
          is_word_sext = 1'b1;
        end

        mosaic_pkg::ALU_SLL,
        mosaic_pkg::ALU_SRL,
        mosaic_pkg::ALU_SRA,
        mosaic_pkg::ALU_SLLI_UW,
        mosaic_pkg::ALU_ROL,
        mosaic_pkg::ALU_ROR,
        mosaic_pkg::ALU_RORI:      lane_sel = 2'd1;

        mosaic_pkg::ALU_SLLW,
        mosaic_pkg::ALU_SRLW,
        mosaic_pkg::ALU_SRAW: begin
          lane_sel     = 2'd1;
          is_word_sext = 1'b1;
        end

        mosaic_pkg::ALU_ROLW,
        mosaic_pkg::ALU_RORW,
        mosaic_pkg::ALU_RORIW: begin
          lane_sel     = 2'd1;
`ifdef MOSAIC_ALU_MUTANT_WORD_ROTATE_ZERO_EXT
          is_word_zext = 1'b1;
`else
          is_word_sext = 1'b1;
`endif
        end

        mosaic_pkg::ALU_AND,
        mosaic_pkg::ALU_ANDN,
        mosaic_pkg::ALU_BCLR,
        mosaic_pkg::ALU_BCLRI,
        mosaic_pkg::ALU_OR,
        mosaic_pkg::ALU_ORN,
        mosaic_pkg::ALU_BSET,
        mosaic_pkg::ALU_BSETI,
        mosaic_pkg::ALU_XOR,
        mosaic_pkg::ALU_XNOR,
        mosaic_pkg::ALU_BINV,
        mosaic_pkg::ALU_BINVI:     lane_sel = 2'd2;

        default:                   lane_sel = 2'd3;
      endcase
    end

    case (lane_sel)
      2'd0:    raw_result = add_sum;
      2'd1:    raw_result = funnel_out;
      2'd2:    raw_result = logic_res;
      default: raw_result = misc_res;
    endcase

    begin : blk_post_ext_cmov
      logic [XLEN-1:0] post_ext_res;
      logic [XLEN-1:0] cmov_res;
      if (is_word_sext && !zext32_i) begin
        post_ext_res = extend_word(raw_result[WLEN-1:0]);
      end else if (is_word_zext) begin
        post_ext_res = {{(XLEN - WLEN){1'b0}}, raw_result[WLEN-1:0]};
      end else begin
        post_ext_res = raw_result;
      end

      cmov_res = (cmov_en_i && !cmov_cond_i) ? cmov_alt_i : post_ext_res;

      // Apply `zext32_i` post-CMOV so 32-bit conditional moves zero-extend
      // the upper 32 bits even when `cmov_cond_i == 0` selects `cmov_alt_i`.
      if (zext32_i) begin
`ifdef MOSAIC_ALU_MUTANT_ZEXT32_SEXT
        // NEGATIVE CONTROL: sign-extend 32b result when zext32_i is asserted!
        result = extend_word(cmov_res[WLEN-1:0]);
`else
        result = {{(XLEN - WLEN){1'b0}}, cmov_res[WLEN-1:0]};
`endif
      end else begin
        result = cmov_res;
      end

      z_is32_c  = zext32_i || is_word_sext || is_word_zext;
      z_lane0_c = z_is32_c ? add_zero32_fast_c : add_zero64_fast_c;
      z_lane1_c = z_is32_c ? is_zero32_tree(funnel_out[31:0]) : is_zero64_tree(funnel_out);
      z_lane2_c = z_is32_c ? is_zero32_tree(logic_res[31:0])  : is_zero64_tree(logic_res);
      if (ext_valid_i) begin
        z_lane3_c = z_is32_c ? is_zero32_tree(misc_res[31:0]) : is_zero64_tree(misc_res);
      end else begin
        case (op)
          mosaic_pkg::ALU_SLT:       z_lane3_c = ~slt_bit;
          mosaic_pkg::ALU_SLTU:      z_lane3_c = ~lt_unsigned;
          mosaic_pkg::ALU_BEXT,
          mosaic_pkg::ALU_BEXTI:     z_lane3_c = ~funnel_out[0];
          mosaic_pkg::ALU_CLZ,
          mosaic_pkg::ALU_CTZ,
          mosaic_pkg::ALU_CLZW,
          mosaic_pkg::ALU_CTZW:      z_lane3_c = lzc_in[63];
          mosaic_pkg::ALU_CPOP,
          mosaic_pkg::ALU_CPOPW:     z_lane3_c = is_zero64_tree(cpop_in);
          mosaic_pkg::ALU_SEXT_B:    z_lane3_c = (a[7:0] == 8'd0);
          mosaic_pkg::ALU_SEXT_H,
          mosaic_pkg::ALU_ZEXT_H:    z_lane3_c = (a[15:0] == 16'd0);
          mosaic_pkg::ALU_ORC_B:     z_lane3_c = z_is32_c ? is_zero32_tree(a[31:0])  : is_zero64_tree(a);
          mosaic_pkg::ALU_REV8:      z_lane3_c = z_is32_c ? is_zero32_tree(a[63:32]) : is_zero64_tree(a);
          default: begin
            if (ab0_sel == 2'd1)      z_lane3_c = z_is32_c ? is_zero32_tree(a[31:0]) : is_zero64_tree(a);
            else if (ab0_sel == 2'd2) z_lane3_c = z_is32_c ? is_zero32_tree(b[31:0]) : is_zero64_tree(b);
            else                      z_lane3_c = 1'b1;
          end
        endcase
      end
      z_alt_c = zext32_i ? is_zero32_tree(cmov_alt_i[31:0]) : is_zero64_tree(cmov_alt_i);

`ifdef MOSAIC_ALU_MUTANT_5
      // NEGATIVE CONTROL: zero reports on `a` instead of `result`.
      zero = (a == LOGIC_ZERO);
`else
      if (cmov_en_i && !cmov_cond_i) begin
        zero = z_alt_c;
      end else begin
        case (lane_sel)
          2'd0:    zero = z_lane0_c;
          2'd1:    zero = z_lane1_c;
          2'd2:    zero = z_lane2_c;
          default: zero = z_lane3_c;
        endcase
      end
`endif
    end
  end

endmodule : mosaic_alu

`default_nettype wire
