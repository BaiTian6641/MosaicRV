// ============================================================================
// mosaic_alu -- work package I-011.
//
// The integer ALU of the scalar core: one purely combinational function
//     (a, b, op) -> (result, zero)
// with no state, no clock and no reset. Everything a later pipeline stage needs
// to know about this block is on those five ports.
//
// Contract
// --------
//   * `op` is a `mosaic_pkg::alu_op_e` value carried as its 6-bit encoding.
//     The named encodings are all decoded, including the RV64 B word forms.
//     The remaining 6-bit codes 59..63 name no operation: they fall into the
//     `default` arm, which returns
//     zero, and no producer can emit one -- the decoder and the core's overlays
//     only ever assign a named `ALU_*` value. CASE=alu.boundaries pins that
//     reserved behaviour.
//   * `result` is XLEN bits wide and holds the RV64 definition of the operation
//     for every input pair.
//   * `zero` is 1 exactly when `result == 0`, for every op and every input.
//
// The three rules that RV64 punishes a core for getting wrong
// -----------------------------------------------------------
//   1. The `*W` forms sign-extend. `addw`, `subw`, `sllw`, `srlw` and `sraw`
//      operate on a[31:0] and b[31:0] only, and the 32-bit answer is then
//      sign-extended into the XLEN-bit result. They do *not* zero-extend, and
//      they do not let bits 63:32 of the operands reach the result. So
//      `addw(0x7fffffff, 1)` is 0xffffffff80000000, not 0x0000000080000000.
//   2. Shift amounts are masked to the width of the *destination*, not of the
//      operand. `sll`/`srl`/`sra` use b[5:0] on RV64 (so a shift by 64 is a
//      shift by 0); `sllw`/`srlw`/`sraw` use b[4:0], so a shift of 0x80000000
//      or of 32 is a shift by 0. Reading b[6:0] or b[5:0] for the W forms is the
//      classic RV64 bug.
//   3. Comparisons are full-width 0/1, and the signedness is chosen per op:
//      `slt` is signed so -1 < 1 is 1, `sltu` is unsigned so the same pair
//      gives 0, because 0xffff... is the largest unsigned value there is.
//
// Flags
// -----
// No carry, overflow or sticky output exists, and none is planned here. RV64I
// defines `add`/`sub` to wrap modulo 2^XLEN and `addw`/`subw` to wrap modulo
// 2^32, so the carry-out of the 64-bit adder is not architectural state in this
// profile: the only consumer of a carry in RV64I would be a carry-propagating
// shift, and that is absent from the base ISA (M has its own multiply unit and A
// is not in the p0 profile). Adding an output with no reader would be a wire
// with no reader; the questions that do have an architectural answer in RV64I --
// slt, sltu and the zero flag -- are answered inside this block.
//
// Relationship to the rest of the core
// ------------------------------------
//   * The muldiv unit (I-012) consumes `a`, `b` and the M opcode directly; this
//     block does not implement `mul`/`div`/`rem` and must not grow a partial
//     version of them.
//   * Address generation uses mosaic_pkg::ALU_PASSB to carry an operand through untouched,
//     which is why the pass-through exists as a first-class op rather than as a
//     special case of `add`.
//
// Negative controls
// -----------------
// Every `MOSAIC_ALU_MUTANT_<n>` block below injects one deliberate defect that a
// plausible implementation could carry. All of them are off unless the matching
// -D is passed on the Verilator command line, and each one is demonstrated to
// make CASE=alu.boundaries fail, so the case is known to detect the defect it
// claims to cover rather than merely passing on good RTL.
//

`default_nettype none

module mosaic_alu #(
    parameter int XLEN = 64
) (
    input  wire  [XLEN-1:0]  a,
    input  wire  [XLEN-1:0]  b,
    input  wire  [5:0]       op,      // mosaic_pkg::alu_op_e
    output logic [XLEN-1:0]  result,
    output logic             zero     // result == 0
);

  // The `alu_op_e` encoding is the contract with the decoder (I-010) and with the
  // testbenches; nothing here may invent a second numbering. The import sits in
  // the body, which is enough because this module's port list uses only plain
  // vectors. Two alternatives were measured and rejected: a $unit-scope
  // `import mosaic_pkg::*` raises IMPORTSTAR, and Verilator 5.052 rejects the
  // narrower `import mosaic_pkg::alu_op_e::*` as a syntax error.
  import mosaic_pkg::*;

  // ---------------------------------------------------------------- geometry
  // The W forms are 32 bits in RV64 whatever XLEN is; the rest follow XLEN.
  localparam int WLEN     = 32;
  localparam int SHAMT_W  = $clog2(XLEN);  // 6 on RV64: the 64-bit shift amount
  localparam int WSHAMT_W = 5;            // the W shift amount, always 5 bits

  localparam logic [XLEN-1:0] LOGIC_ONE  = {{(XLEN - 1){1'b0}}, 1'b1};
  localparam logic [XLEN-1:0] LOGIC_ZERO = {XLEN{1'b0}};

  // ------------------------------------------------------------- intermediates
  logic [SHAMT_W-1:0] shamt_wide;  // b[5:0]: shift amount for the XLEN-bit shifts
  logic [WSHAMT_W-1:0] shamt_w;    // b[4:0]: shift amount for the W shifts
  logic [WLEN-1:0] a_low;          // a[31:0], the W operand
  logic [WLEN-1:0] b_low;          // b[31:0], the W operand
  logic [WLEN-1:0] word;           // 32-bit answer of a W form, before extension
  logic [XLEN-1:0] sra_result;     // arithmetic shift right, XLEN bits
  logic lt_signed;                 // ($signed(a) <  $signed(b))
  logic lt_unsigned;               // (         a  <          b )
  // I-093 additions. Every B/Zimop operation is computed from these, so there is
  // one expression per rule (the rotate fill, the Zbs bit index, the byte loops)
  // and no second spelling that could drift.
  logic [XLEN-1:0] a_zx;           // a[31:0] zero-extended: the *.uw operand
  logic [SHAMT_W-1:0] bit_index;   // the Zbs/rotate bit index, b masked to XLEN
  logic [XLEN-1:0] bit_mask;       // 1 << bit_index
  logic [6:0]      rot_right_amt;  // XLEN - shamt_wide, as a full 7-bit count
  logic [XLEN-1:0] rol_result;     // a rotated left by shamt_wide
  logic [XLEN-1:0] ror_result;     // a rotated right by shamt_wide
  logic [XLEN-1:0] orc_b_result;   // per-byte OR-combine
  logic [XLEN-1:0] rev8_result;    // byte-reverse
  logic [6:0]      clz_v;          // count of leading zeros, 0..XLEN
  logic [6:0]      ctz_v;          // count of trailing zeros, 0..XLEN
  logic [6:0]      cpop_v;         // population count, 0..XLEN

  // The unary counts. Written as loops rather than `$countones` / a leading-zero
  // builtin so the reference is explicit and portable across the three
  // synthesis families. `clz`/`ctz` of zero are XLEN, not XLEN-1: the B
  // specification defines the count of a zero input as XLEN, and the mutant
  // below restores the off-by-one that a naive loop produces.
  function automatic logic [6:0] clz_of(input logic [XLEN-1:0] value);
    clz_of = 7'(XLEN);
    for (int i = 0; i < XLEN; i++) begin
      if (value[XLEN-1-i]) begin
        clz_of = 7'(i);
        break;
      end
    end
  endfunction

  function automatic logic [6:0] ctz_of(input logic [XLEN-1:0] value);
    ctz_of = 7'(XLEN);
    for (int i = 0; i < XLEN; i++) begin
      if (value[i]) begin
        ctz_of = 7'(i);
        break;
      end
    end
  endfunction

  function automatic logic [6:0] cpop_of(input logic [XLEN-1:0] value);
    cpop_of = 7'd0;
    for (int i = 0; i < XLEN; i++) begin
      cpop_of = cpop_of + 7'(value[i]);
    end
  endfunction

  assign a_zx = {{(XLEN - WLEN){1'b0}}, a[WLEN-1:0]};

`ifdef MOSAIC_ALU_MUTANT_7
  // NEGATIVE CONTROL (I-093): the Zbs single-bit instructions take their index
  // from five bits of the ALU's second operand instead of log2(XLEN)=6, so
  // bclri/bexti/binvi/bseti with shamt 32..63 (all legal on RV64) address the
  // wrong bit -- and shamt 32 collapses onto bit 0. CASE=alu.boundaries and
  // CASE=core.b_program name it.
  assign bit_index = {1'b0, b[WSHAMT_W-1:0]};
`else
  assign bit_index = shamt_wide;
`endif
  assign bit_mask       = LOGIC_ONE << bit_index;
  assign rot_right_amt  = 7'(XLEN) - {1'b0, shamt_wide};
`ifdef MOSAIC_ALU_MUTANT_9
  // NEGATIVE CONTROL (I-093): rol/ror shift zeros in instead of wrapping the
  // shifted-out bits around, so they are not rotations at all.
  // CASE=alu.boundaries and CASE=core.b_program name it.
  assign rol_result = a << shamt_wide;
  assign ror_result = a >> shamt_wide;
`else
  assign rol_result = (a << shamt_wide) | (a >> rot_right_amt);
  assign ror_result = (a >> shamt_wide) | (a << rot_right_amt);
`endif
`ifdef MOSAIC_ALU_MUTANT_8
  // NEGATIVE CONTROL (I-093): clz/ctz of a zero operand answer XLEN-1 instead
  // of the XLEN the specification requires. CASE=alu.boundaries and
  // CASE=core.b_program name it.
  assign clz_v = (a == LOGIC_ZERO) ? 7'(XLEN-1) : clz_of(a);
  assign ctz_v = (a == LOGIC_ZERO) ? 7'(XLEN-1) : ctz_of(a);
`else
  assign clz_v = clz_of(a);
  assign ctz_v = ctz_of(a);
`endif
  assign cpop_v = cpop_of(a);

  // Sign-extend a W answer into the XLEN result lane. This is the single place
  // the RV64 W rule is implemented, so there is exactly one expression that has
  // to be right.
  function automatic logic [XLEN-1:0] extend_word(input logic [WLEN-1:0] value);
`ifdef MOSAIC_ALU_MUTANT_1
    // NEGATIVE CONTROL: zero-extend the W answer instead of sign-extending it.
    extend_word = {{(XLEN - WLEN){1'b0}}, value};
`else
    extend_word = {{(XLEN - WLEN){value[WLEN-1]}}, value};
`endif
  endfunction

  always_comb begin
    // Defaults first, so no intermediate can latch: the ops that leave these
    // untouched are the non-W ops, which never read them.
    shamt_wide   = b[SHAMT_W-1:0];
    shamt_w      = b[WSHAMT_W-1:0];
    a_low        = a[WLEN-1:0];
    b_low        = b[WLEN-1:0];
    word         = {WLEN{1'b0}};
    sra_result   = LOGIC_ZERO;
    lt_signed    = 1'b0;
    lt_unsigned  = 1'b0;

    // `slt` is the signed comparison and `sltu` the unsigned one over the same
    // pair of wires. The operands are cast rather than redeclared, so the two
    // readings cannot silently drift apart.
    lt_signed    = ($signed(a) < $signed(b));
    lt_unsigned  = ($unsigned(a) < $unsigned(b));

    // orc.b and rev8 are the two operations whose answer is a per-byte
    // rearrangement of `a`; both are computed here so the case arms are single
    // assignments and the byte loop exists once.
    orc_b_result = LOGIC_ZERO;
    rev8_result  = LOGIC_ZERO;
    for (int bi = 0; bi < XLEN / 8; bi++) begin
      orc_b_result[bi*8 +: 8] = (a[bi*8 +: 8] != 8'd0) ? 8'hFF : 8'h00;
      rev8_result[bi*8 +: 8]  = a[(XLEN / 8 - 1 - bi)*8 +: 8];
    end

`ifdef MOSAIC_ALU_MUTANT_2
    // NEGATIVE CONTROL: sra implemented as a logical shift, so a negative value
    // shifts zeros in instead of replicating its sign bit.
    sra_result   = (a >> shamt_wide);
`else
    sra_result   = ($signed(a) >>> shamt_wide);
`endif

    case (op)
      mosaic_pkg::ALU_ADD:  result = a + b;
      mosaic_pkg::ALU_SUB:  result = a - b;
      mosaic_pkg::ALU_SLL:  result = a << shamt_wide;
      mosaic_pkg::ALU_SRL:  result = a >> shamt_wide;
      mosaic_pkg::ALU_SRA:  result = sra_result;
      mosaic_pkg::ALU_XOR:  result = a ^ b;
      mosaic_pkg::ALU_OR:   result = a | b;
      mosaic_pkg::ALU_AND:  result = a & b;

      mosaic_pkg::ALU_SLT:
`ifdef MOSAIC_ALU_MUTANT_4
        // NEGATIVE CONTROL: slt implemented with the unsigned comparison, so
        // -1 < 1 answers 0.
        result = lt_unsigned ? LOGIC_ONE : LOGIC_ZERO;
`else
        result = lt_signed ? LOGIC_ONE : LOGIC_ZERO;
`endif

      mosaic_pkg::ALU_SLTU: result = lt_unsigned ? LOGIC_ONE : LOGIC_ZERO;

      mosaic_pkg::ALU_ADDW: begin
        word   = a_low + b_low;
        result = extend_word(word);
      end

      mosaic_pkg::ALU_SUBW: begin
        word   = a_low - b_low;
        result = extend_word(word);
      end

      mosaic_pkg::ALU_SLLW: begin
`ifdef MOSAIC_ALU_MUTANT_3
        // NEGATIVE CONTROL: six shift bits on a 32-bit operand, so a shift
        // amount of 32..63 does not wrap back to 0.
        word   = a_low << b[SHAMT_W-1:0];
`else
        word   = a_low << shamt_w;
`endif
        result = extend_word(word);
      end

      mosaic_pkg::ALU_SRLW: begin
        word   = a_low >> shamt_w;
        result = extend_word(word);
      end

      mosaic_pkg::ALU_SRAW: begin
        word   = $signed(a_low) >>> shamt_w;
        result = extend_word(word);
      end

      mosaic_pkg::ALU_PASSB: result = b;

`ifdef MOSAIC_ALU_MUTANT_6
      // NEGATIVE CONTROL (I-093): the conditional-zero test looks at the low
      // 32 bits of the condition instead of all XLEN bits, so `rs2` holding
      // any nonzero value whose low word is zero (0x1_0000_0000, for example)
      // is treated as zero. CASE=alu.boundaries names it.
      mosaic_pkg::ALU_CZERO_EQZ: result = (b[WLEN-1:0] == {WLEN{1'b0}}) ? LOGIC_ZERO : a;
      mosaic_pkg::ALU_CZERO_NEZ: result = (b[WLEN-1:0] != {WLEN{1'b0}}) ? LOGIC_ZERO : a;
`else
      // Zicond (I-093). The condition is `b == 0` / `b != 0` over the *whole*
      // XLEN-bit operand; the answer is either the zero constant or the `a`
      // operand, both already XLEN bits wide. The zero result is a real result
      // bus value, so `rd = x0` is discarded by the machine's ordinary
      // hardwired-zero writeback rule, exactly as for every other ALU op.
      mosaic_pkg::ALU_CZERO_EQZ: result = (b == LOGIC_ZERO) ? LOGIC_ZERO : a;
      mosaic_pkg::ALU_CZERO_NEZ: result = (b != LOGIC_ZERO) ? LOGIC_ZERO : a;
`endif

      // Zba (I-093). sh1add/sh2add/sh3add are `b + (a << k)` with a constant k;
      // b is rs2, a is rs1. add.uw zero-extends a's low word before an XLEN-wide
      // add. slli.uw zero-extends a's low word and shifts it by the 6-bit shamt;
      // it is *not* a W form (the answer is a full XLEN shift), so it does not
      // go through extend_word.
      mosaic_pkg::ALU_SH1ADD:  result = b + (a << 1);
      mosaic_pkg::ALU_SH2ADD:  result = b + (a << 2);
      mosaic_pkg::ALU_SH3ADD:  result = b + (a << 3);
      mosaic_pkg::ALU_ADD_UW:  result = a_zx + b;
      mosaic_pkg::ALU_SLLI_UW: result = a_zx << shamt_wide;

      // Zbb (I-093): logic-with-negate, the unary counts/extensions, the
      // min/max pair, the rotates and the byte operations.
      mosaic_pkg::ALU_ANDN:    result = a & ~b;
      mosaic_pkg::ALU_ORN:     result = a | ~b;
      mosaic_pkg::ALU_XNOR:    result = ~(a ^ b);
      // The counts are 0..XLEN and are zero-extended into the XLEN-bit answer;
      // clz(0) and ctz(0) are XLEN, never XLEN-1.
      mosaic_pkg::ALU_CLZ:     result = {{(XLEN - 7){1'b0}}, clz_v};
      mosaic_pkg::ALU_CTZ:     result = {{(XLEN - 7){1'b0}}, ctz_v};
      mosaic_pkg::ALU_CPOP:    result = {{(XLEN - 7){1'b0}}, cpop_v};
      mosaic_pkg::ALU_MAX:     result = lt_signed   ? b : a;
      mosaic_pkg::ALU_MAXU:    result = lt_unsigned ? b : a;
      mosaic_pkg::ALU_MIN:     result = lt_signed   ? a : b;
      mosaic_pkg::ALU_MINU:    result = lt_unsigned ? a : b;
      mosaic_pkg::ALU_SEXT_B:  result = {{(XLEN - 8){a[7]}}, a[7:0]};
      mosaic_pkg::ALU_SEXT_H:  result = {{(XLEN - 16){a[15]}}, a[15:0]};
      mosaic_pkg::ALU_ZEXT_H:  result = {{(XLEN - 16){1'b0}}, a[15:0]};
      mosaic_pkg::ALU_ROL:     result = rol_result;
      mosaic_pkg::ALU_ROR:     result = ror_result;
      mosaic_pkg::ALU_RORI:    result = ror_result;
      mosaic_pkg::ALU_ORC_B:   result = orc_b_result;
      mosaic_pkg::ALU_REV8:    result = rev8_result;

      // Zbs (I-093). One bit, named by `bit_index` (b masked to log2(XLEN)); the
      // immediate forms reach the same index through the operand fold. bclri
      // with shamt 63 clears bit 63, and is *not* reserved.
      mosaic_pkg::ALU_BCLR:    result = a & ~bit_mask;
      mosaic_pkg::ALU_BCLRI:   result = a & ~bit_mask;
      mosaic_pkg::ALU_BEXT:    result = (a >> bit_index) & LOGIC_ONE;
      mosaic_pkg::ALU_BEXTI:   result = (a >> bit_index) & LOGIC_ONE;
      mosaic_pkg::ALU_BINV:    result = a ^ bit_mask;
      mosaic_pkg::ALU_BINVI:   result = a ^ bit_mask;
      mosaic_pkg::ALU_BSET:    result = a | bit_mask;
      mosaic_pkg::ALU_BSETI:   result = a | bit_mask;

      // Zimop (I-093): MOP.R.N / MOP.RR.N write zero to x[rd]. The operands are
      // ignored; the machine's rename path presents them as the ready x0.
      mosaic_pkg::ALU_ZERO:    result = LOGIC_ZERO;

      mosaic_pkg::ALU_ROLW: begin
`ifdef MOSAIC_ALU_MUTANT_WORD_ROTATE_FULL_WIDTH
        word = WLEN'(rol_result);
`else
        word = (a_low << shamt_w) | (a_low >> (6'(WLEN) - {1'b0, shamt_w}));
`endif
`ifdef MOSAIC_ALU_MUTANT_WORD_ROTATE_ZERO_EXT
        result = {{(XLEN - WLEN){1'b0}}, word};
`else
        result = extend_word(word);
`endif
      end
      mosaic_pkg::ALU_RORW, mosaic_pkg::ALU_RORIW: begin
`ifdef MOSAIC_ALU_MUTANT_WORD_ROTATE_FULL_WIDTH
        word = WLEN'(ror_result);
`else
        word = (a_low >> shamt_w) | (a_low << (6'(WLEN) - {1'b0, shamt_w}));
`endif
`ifdef MOSAIC_ALU_MUTANT_WORD_ROTATE_ZERO_EXT
        result = {{(XLEN - WLEN){1'b0}}, word};
`else
        result = extend_word(word);
`endif
      end
`ifdef MOSAIC_ALU_MUTANT_WORD_COUNTS_FULL_WIDTH
      mosaic_pkg::ALU_CLZW:  result = XLEN'(clz_of(a));
      mosaic_pkg::ALU_CTZW:  result = XLEN'(ctz_of(a));
      mosaic_pkg::ALU_CPOPW: result = XLEN'(cpop_of(a));
`else
      mosaic_pkg::ALU_CLZW:  result = XLEN'(clz_of(a_zx) - 7'(XLEN - WLEN));
      mosaic_pkg::ALU_CTZW:  result = (a_low == '0) ? XLEN'(WLEN) : XLEN'(ctz_of(a_zx));
      mosaic_pkg::ALU_CPOPW: result = XLEN'(cpop_of(a_zx));
`endif
`ifdef MOSAIC_ALU_MUTANT_SHADD_UW_FULL_WIDTH
      mosaic_pkg::ALU_SH1ADD_UW: result = (a << 1) + b;
      mosaic_pkg::ALU_SH2ADD_UW: result = (a << 2) + b;
      mosaic_pkg::ALU_SH3ADD_UW: result = (a << 3) + b;
`else
      mosaic_pkg::ALU_SH1ADD_UW: result = (a_zx << 1) + b;
      mosaic_pkg::ALU_SH2ADD_UW: result = (a_zx << 2) + b;
      mosaic_pkg::ALU_SH3ADD_UW: result = (a_zx << 3) + b;
`endif

      // Reserved 6-bit encodings cannot carry the previous case's value.
      // Present so that a future edit which adds an op cannot fall through
      // carrying the previous case's value.
      default:   result = LOGIC_ZERO;
    endcase

`ifdef MOSAIC_ALU_MUTANT_5
    // NEGATIVE CONTROL: the zero flag reports on `a` instead of on `result`.
    zero = (a == LOGIC_ZERO);
`else
    // Derived from the answer, never from the inputs: the word forms and the
    // comparisons both produce zero from operands that are not zero.
    zero = (result == LOGIC_ZERO);
`endif
  end

endmodule : mosaic_alu

`default_nettype wire
