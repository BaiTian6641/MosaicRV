// ============================================================================
// mosaic_pkg -- shared encodings and control types for the scalar core.
//
// Everything here is either a literal from the RISC-V ISA manual or a control
// encoding defined once so the decoder, the functional units and the testbenches
// cannot disagree about what a signal means. There is deliberately no behaviour
// in this file: it is types and constants, not logic.
// ============================================================================

`ifndef MOSAIC_PKG_SV_
`define MOSAIC_PKG_SV_

package mosaic_pkg;
  /* verilator lint_off UNUSEDPARAM */

  // ------------------------------------------------------------- opcode map
  // RV64IM only in p0. Compressed instructions are decoded by I-041 in p1 and
  // will arrive as a separate front end; nothing here pretends to know them.
  localparam logic [6:0] OP_LOAD      = 7'b0000011;  // lb lh lw ld
  localparam logic [6:0] OP_MISC_MEM  = 7'b0001111;  // fence, fence.i
  localparam logic [6:0] OP_IMM       = 7'b0010011;  // addi slti sltiu xori ori andi
  localparam logic [6:0] OP_AUIPC     = 7'b0010111;
  localparam logic [6:0] OP_STORE     = 7'b0100011;  // sb sh sw sd
  localparam logic [6:0] OP_IMM_32    = 7'b0011011;  // addiw slliw srliw sraiw
  localparam logic [6:0] OP_BRANCH    = 7'b1100011;  // beq bne blt bge bltu bgeu
  localparam logic [6:0] OP_JALR      = 7'b1100111;
  localparam logic [6:0] OP_JAL       = 7'b1101111;
  localparam logic [6:0] OP_MUL_DIV   = 7'b0110011;  // mul div rem + *u variants
  // Opcode 0111011 is OP-32, the 32-bit-result arithmetic forms. RV64I defines
  // addw subw sllw srlw sraw on it (funct7 0000000 / 0100000) and RV64M adds
  // mulw divw divuw remw remuw (funct7 0000001). They are RV64 instructions:
  // RV32I has no OP-32 at all, and the W forms have no RV32 meaning.
  localparam logic [6:0] OP_32        = 7'b0111011;
  localparam logic [6:0] OP_SYSTEM    = 7'b1110011;  // ecall ebreak mret csr*
  // OP_AMO is the A extension's atomic-memory opcode. It is *not* decoded by
  // mosaic_decoder: CASE=decode.rv64im_reserved pins every opcode outside
  // RV64IM as illegal, and that enumeration belongs to the decoder's owner.
  // The integration recognises it from the raw word in mosaic_core.sv, the same
  // division of ownership WFI uses (see mosaic_core.sv section 2a). It is named
  // here because both the core's front end and the testbench's reference need
  // the same literal.
  localparam logic [6:0] OP_AMO       = 7'b0101111;  // amoadd..amomaxu, lr, sc
  // F/D (I-050). The three OP-FP opcodes, named here for the same reason OP_AMO
  // is: the decoder's reserved-encoding enumeration belongs to its own case
  // (CASE=decode.rv64im_reserved counts every opcode outside RV64IM as illegal),
  // so the integration recognises these encodings from the raw word in
  // mosaic_core.sv section 2a rather than teaching mosaic_decoder a fifth
  // opcode family. `mosaic_pkg` holds the literals because the core's front end
  // and the retire-side FP classification both need the same values.
  localparam logic [6:0] OP_FP       = 7'b1010011;  // fadd.s .. fmv.d.x
  localparam logic [6:0] OP_LOAD_FP  = 7'b0000111;  // flw / fld
  localparam logic [6:0] OP_STORE_FP = 7'b0100111;  // fsw / fsd
  localparam logic [6:0] OP_FMADD   = 7'h43;
  localparam logic [6:0] OP_FMSUB   = 7'h47;
  localparam logic [6:0] OP_FNMSUB  = 7'h4B;
  localparam logic [6:0] OP_FNMADD  = 7'h4F;
  // V (I-059). OP-V carries the vector arithmetic and vset{i}vl{i} forms; the
  // vector loads and stores share the scalar FP load/store opcodes and are told
  // apart by funct3 (010/011 are the scalar forms). Named here for the same
  // ownership reason OP_AMO/OP_FP are: the integration recognises the encodings
  // from the raw word and leaves the decoder's reserved set untouched.
  localparam logic [6:0] OP_V        = 7'b1010111;  // vadd, vsetvli, ...

  // funct3
  localparam logic [2:0] F3_ADD_SUB  = 3'b000;
  localparam logic [2:0] F3_SLL      = 3'b001;
  localparam logic [2:0] F3_SLT      = 3'b010;
  localparam logic [2:0] F3_SLTU     = 3'b011;
  localparam logic [2:0] F3_XOR      = 3'b100;
  localparam logic [2:0] F3_SRL_SRA  = 3'b101;
  localparam logic [2:0] F3_OR       = 3'b110;
  localparam logic [2:0] F3_AND      = 3'b111;

  // ---------------------------------------------------------------- ALU ops
  // The RV64I/M arithmetic and logic operations, the five word forms, the two
  // Zicond conditional-zero operations, the A and B extension operations and
  // the Zimop may-be-operation (all I-093). The word forms sign-extend their
  // 32-bit result, as RV64 requires.
  //
  // The field is six bits rather than five because I-093's scalar groups need
  // more than the 32 encodings a 5-bit field holds: I/M (16) plus Zicond (2)
  // plus Zba/Zbb/Zbs and the Zimop zero-write needs 59 named operations.
  // Every consumer carries `alu_op_e`; existing encodings remain stable.
  // Encodings 59..63 name no
  // operation; no producer can emit one (the decoder and the core's overlays
  // assign only named `ALU_*` values) and the ALU's default arm returns zero.
  // CASE=alu.boundaries pins that reserved behaviour.
  //
  // The B operations' shift amounts are the ALU's `b` operand for both the
  // register and the immediate form of an instruction, because the machine's
  // operand fold (`alu_b = uses_rs2 ? rs2_val : imm`) puts the shamt immediate
  // in the same slot. So `rori` and `ror` are separate named encodings even
  // though the datapath is the same: the B extension defines them as distinct
  // instructions with distinct encodings, and the decode overlay's mapping is
  // the deliverable, not an internal sharing decision.
  typedef enum logic [5:0] {
    ALU_ADD       = 6'd0,
    ALU_SUB       = 6'd1,
    ALU_SLL       = 6'd2,
    ALU_SLT       = 6'd3,
    ALU_SLTU      = 6'd4,
    ALU_XOR       = 6'd5,
    ALU_SRL       = 6'd6,
    ALU_SRA       = 6'd7,
    ALU_OR        = 6'd8,
    ALU_AND       = 6'd9,
    ALU_ADDW      = 6'd10,
    ALU_SUBW      = 6'd11,
    ALU_SLLW      = 6'd12,
    ALU_SRLW      = 6'd13,
    ALU_SRAW      = 6'd14,
    ALU_PASSB     = 6'd15,
    // Zicond (I-093): rd = (rs2 == 0) ? 0 : rs1, and the not-equal inverse.
    // The condition is on the full XLEN-bit rs2 -- the ALU's b operand -- and
    // the zero result is produced on the result bus, so `rd = x0` is handled by
    // the machine's ordinary hardwired-zero writeback rule and not here.
    ALU_CZERO_EQZ = 6'd16,
    ALU_CZERO_NEZ = 6'd17,
    // Zba (I-093, ratified B v1.0.0): shift a left by a constant 1/2/3 and add
    // b, and the unsigned-word forms. `add.uw` zero-extends a's low word before
    // the full-width add; `slli.uw` zero-extends a's low word and shifts it by
    // the 6-bit shamt. They are RV64-only operations; the shift amounts are
    // constants, never the b operand, except slli.uw which reads b[5:0].
    ALU_SH1ADD    = 6'd18,
    ALU_SH2ADD    = 6'd19,
    ALU_SH3ADD    = 6'd20,
    ALU_ADD_UW    = 6'd21,
    ALU_SLLI_UW   = 6'd22,
    // Zbb (I-093): logic-with-negate, the unary counts and extensions, the
    // signed/unsigned min/max, the rotates, byte OR-combine and byte reverse.
    // clz/ctz of zero answer XLEN, not XLEN-1. `b` is read only by the R-type
    // forms (andn/orn/xnor/max*/min*/rol/ror); the unary forms' b operand is
    // the folded constant zero and is ignored here.
    ALU_ANDN      = 6'd23,
    ALU_ORN       = 6'd24,
    ALU_XNOR      = 6'd25,
    ALU_CLZ       = 6'd26,
    ALU_CTZ       = 6'd27,
    ALU_CPOP      = 6'd28,
    ALU_MAX       = 6'd29,
    ALU_MAXU      = 6'd30,
    ALU_MIN       = 6'd31,
    ALU_MINU      = 6'd32,
    ALU_SEXT_B    = 6'd33,
    ALU_SEXT_H    = 6'd34,
    ALU_ZEXT_H    = 6'd35,
    ALU_ROL       = 6'd36,
    ALU_ROR       = 6'd37,
    ALU_RORI      = 6'd38,
    ALU_ORC_B     = 6'd39,
    ALU_REV8      = 6'd40,
    // Zbs (I-093): single-bit set/clear/invert/extract, register and immediate
    // forms. The bit index is `b` masked to log2(XLEN) bits, for both forms: on
    // RV64 the immediate field is six bits wide, so no value is reserved and
    // shamt=63 sets/clears/extracts bit 63. The immediate encodings are kept
    // distinct from their register forms for the same reason rori is distinct
    // from ror.
    ALU_BCLR      = 6'd41,
    ALU_BCLRI     = 6'd42,
    ALU_BEXT      = 6'd43,
    ALU_BEXTI     = 6'd44,
    ALU_BINV      = 6'd45,
    ALU_BINVI     = 6'd46,
    ALU_BSET      = 6'd47,
    ALU_BSETI     = 6'd48,
    // Zimop (I-093): MOP.R.N and MOP.RR.N are defined to write zero to x[rd].
    // A real ALU operation that reads neither operand, so the write flows
    // through the ordinary rename/issue/ALU/writeback path and the x0 discard
    // rule is the machine's, not this op's.
    ALU_ZERO      = 6'd49,
    ALU_ROLW      = 6'd50,
    ALU_RORW      = 6'd51,
    ALU_RORIW     = 6'd52,
    ALU_CLZW      = 6'd53,
    ALU_CTZW      = 6'd54,
    ALU_CPOPW     = 6'd55,
    ALU_SH1ADD_UW = 6'd56,
    ALU_SH2ADD_UW = 6'd57,
    ALU_SH3ADD_UW = 6'd58
  } alu_op_e;

  // ------------------------------------------------------------- M extension
  typedef enum logic [2:0] {
    MD_MUL    = 3'b000,
    MD_MULH   = 3'b001,
    MD_MULHSU = 3'b010,
    MD_MULHU  = 3'b011,
    MD_DIV    = 3'b100,
    MD_DIVU   = 3'b101,
    MD_REM    = 3'b110,
    MD_REMU   = 3'b111
  } md_op_e;

  // ------------------------------------------------------------------ memory
  typedef enum logic [2:0] {
    MEM_NONE  = 3'b000,
    MEM_LOAD  = 3'b001,
    MEM_STORE = 3'b010,
    // An atomic read-modify-write (A extension, work package I-039). It is a
    // third class and not a load or a store because its effect is neither: the
    // old value is read *and* the new one written as one indivisible step at a
    // shared serialization point. A consumer that treated it as either one
    // would either write memory speculatively or return a stale value.
    MEM_AMO   = 3'b011,
    // LR/SC (work package I-040). They are their own access classes because
    // neither is a plain load or store: an LR returns a value *and* establishes
    // a reservation, and an SC conditionally performs exactly one write and
    // returns a status (0 = succeeded, 1 = failed) instead of a memory value.
    // Both are issued through the load queue -- they return a value to `rd`
    // before retirement -- and both take the atomic serialization path, because
    // an LR must not establish a reservation on a path that can be squashed and
    // an SC must not perform its write speculatively.
    MEM_LR    = 3'b100,
    MEM_SC    = 3'b101
  } mem_kind_e;

  localparam logic [2:0] SZ_BYTE = 3'd0;
  localparam logic [2:0] SZ_HALF = 3'd1;
  localparam logic [2:0] SZ_WORD = 3'd2;
  localparam logic [2:0] SZ_DBL  = 3'd3;

  // --------------------------------------------------------- A extension ops
  // The nine AMO operations, in the order the encoding's funct5 field names
  // them. `AMO_MIN`/`AMO_MAX` are the *signed* comparisons and `AMO_MINU`/
  // `AMO_MAXU` the unsigned ones -- the boundary the card calls out, and the
  // reason signedness is a property of the operation and not of the access.
  // LR and SC share the opcode (funct5 00010/00011) but are I-040's; they are
  // not named here because this package enumerates only what I-039 builds.
  typedef enum logic [3:0] {
    AMO_ADD  = 4'd0,
    AMO_SWAP = 4'd1,
    AMO_XOR  = 4'd2,
    AMO_AND  = 4'd3,
    AMO_OR   = 4'd4,
    AMO_MIN  = 4'd5,
    AMO_MAX  = 4'd6,
    AMO_MINU = 4'd7,
    AMO_MAXU = 4'd8
  } amo_op_e;

  // ------------------------------------------------------------- F/D ops (I-049)
  // The F and D extension operation list, added additively by work package
  // I-049 so that `mosaic_fpu` and its testbench name an operation once instead
  // of twice. The decoder does *not* decode OP-FP yet: `mosaic_decoder` still
  // rejects every encoding outside RV64IM (that enumeration belongs to the
  // decoder's owner, and CASE=decode.rv64im_reserved asserts it). This is the
  // operation list the FPU implements, and the list the capability matrix in
  // results/reports/I-049-fpu.md reports as implemented or declared-absent.
  //
  // The list is deliberately operation-shaped rather than encoding-shaped: an
  // FPU does not care whether fadd.s came from OP-FP funct7 0000000 or from a
  // future compressed form, and `mosaic_fpu` is handed the format as a side
  // band (`req_fmt_i`) rather than re-deriving it from the instruction word.
  //
  // FP_SQRT is enumerated because the F/D *instruction* list contains fsqrt.s/d;
  // the I-049 datapath implements it, and the four R4 fused multiply-add forms,
  // for single, double and half. The half instances name their format in the
  // operation, exactly as the Zfhmin conversions below do.
  // The enumeration was widened from five to six bits by the I-093 FP slice
  // (Zfhmin + Zfa), which adds fourteen operations to the twenty above. The
  // widening was migrated through every mirror that hard-codes the struct's
  // total width exactly as the ALU op field's 5->6-bit widening was.
  //
  // The half-precision operations name *both* of their formats in the
  // operation rather than in a side-band field, because `fp_fmt` is one bit
  // (1 = single, 0 = double) and a half value is a third format. A conversion
  // such as fcvt.h.d therefore cannot be expressed as "the conversion op with
  // fmt = H": the operation says which direction it converts. `fp_fmt` keeps
  // its single/double meaning for every operation that has one format.
  typedef enum logic [5:0] {
    FP_ADD     = 6'd0,   // fadd.s / fadd.d
    FP_SUB     = 6'd1,   // fsub.s / fsub.d
    FP_MUL     = 6'd2,   // fmul.s / fmul.d
    FP_DIV     = 6'd3,   // fdiv.s / fdiv.d
    FP_SQRT    = 6'd4,   // fsqrt.s / fsqrt.d
    FP_SGNJ    = 6'd5,   // fsgnj.s / fsgnj.d
    FP_SGNJN   = 6'd6,   // fsgnjn.s / fsgnjn.d
    FP_SGNJX   = 6'd7,   // fsgnjx.s / fsgnjx.d
    FP_MIN     = 6'd8,   // fmin.s / fmin.d
    FP_MAX     = 6'd9,   // fmax.s / fmax.d
    FP_CMP_EQ  = 6'd10,  // feq.s / feq.d
    FP_CMP_LT  = 6'd11,  // flt.s / flt.d
    FP_CMP_LE  = 6'd12,  // fle.s / fle.d
    FP_CLASS   = 6'd13,  // fclass.s / fclass.d
    FP_MV_X    = 6'd14,  // fmv.x.w / fmv.x.d   (FP -> integer register)
    FP_MV_W    = 6'd15,  // fmv.w.x / fmv.d.x   (integer register -> FP)
    FP_CVT_FI  = 6'd16,  // fcvt.w[u].s / fcvt.l[u].s / .d  (FP -> integer)
    FP_CVT_IF  = 6'd17,  // fcvt.s.w[u] / fcvt.s.l[u] / .d  (integer -> FP)
    FP_CVT_FS  = 6'd18,  // fcvt.s.d             (double -> single, rounds)
    FP_CVT_SF  = 6'd19,  // fcvt.d.s             (single -> double, exact)
    // ---- Zfhmin (I-093): the half-precision data transfer and conversions ----
    FP_CVT_S_H = 6'd20,  // fcvt.s.h   (half  -> single, exact)
    FP_CVT_H_S = 6'd21,  // fcvt.h.s   (single -> half, rounds)
    FP_CVT_D_H = 6'd22,  // fcvt.d.h   (half  -> double, exact)
    FP_CVT_H_D = 6'd23,  // fcvt.h.d   (double -> half, rounds)
    FP_MV_X_H  = 6'd24,  // fmv.x.h    (half -> integer, sign-extended)
    FP_MV_H_X  = 6'd25,  // fmv.h.x    (integer -> half, NaN-boxed)
    // ---- Zfa (I-093): the scalar FP additions ----
    FP_FLI     = 6'd26,  // fli.s / fli.d (rs1 field is the table index)
    FP_MINM    = 6'd27,  // fminm.s / fminm.d (IEEE 754-2019 minimumNumber)
    FP_MAXM    = 6'd28,  // fmaxm.s / fmaxm.d (IEEE 754-2019 maximumNumber)
    FP_ROUND   = 6'd29,  // fround.s / fround.d (no NX)
    FP_ROUNDNX = 6'd30,  // froundnx.s / froundnx.d (NX when inexact)
    FP_CVTMOD  = 6'd31,  // fcvtmod.w.d (RTZ, modulo, no saturation)
    FP_CMP_LEQ = 6'd32,  // fleq.s / fleq.d (quiet <=)
    FP_CMP_LTQ = 6'd33,  // fltq.s / fltq.d (quiet <)
    // ---- the R4 fused multiply-add family and its half instances ----
    // The half instances name their format in the operation for the same reason
    // the Zfhmin conversions do (`fp_fmt` is one bit).  R4-type instructions
    // have their own opcodes, not an OP-FP funct7; the decoder's own owner maps
    // them.  The sign variants are the ISA's four: a*b+c, a*b-c, -(a*b)-c and
    // -(a*b)+c.
    FP_MADD     = 6'd34,  // fmadd.s / fmadd.d   (a*b + c)
    FP_MSUB     = 6'd35,  // fmsub.s / fmsub.d   (a*b - c)
    FP_NMADD    = 6'd36,  // fnmadd.s / fnmadd.d (-(a*b) - c)
    FP_NMSUB    = 6'd37,  // fnmsub.s / fnmsub.d (-(a*b) + c)
    FP_DIV_H    = 6'd38,  // fdiv.h
    FP_SQRT_H   = 6'd39,  // fsqrt.h
    FP_MADD_H   = 6'd40,  // fmadd.h
    FP_MSUB_H   = 6'd41,  // fmsub.h
    FP_NMADD_H  = 6'd42,  // fnmadd.h
    FP_NMSUB_H  = 6'd43, // fnmsub.h
    // Internal vector-operation helpers, not new scalar instruction encodings.
    FP_CVT_F_F_ROD = 6'd44, // format conversion with round-to-odd
    FP_REC7       = 6'd45,  // vector reciprocal estimate
    FP_RSQRT7     = 6'd46   // vector reciprocal-square-root estimate
  } fp_op_e;

  // The five rounding modes, in the encoding the instruction's rm field uses.
  // 101/110 are reserved and 111 is the dynamic mode; resolving 111 from
  // frm/fcsr is work package I-050's, so this enumeration names only the five
  // modes `mosaic_fpu` implements natively.
  typedef enum logic [2:0] {
    FP_RM_RNE = 3'b000,  // round to nearest, ties to even (IEEE default)
    FP_RM_RTZ = 3'b001,  // round toward zero
    FP_RM_RDN = 3'b010,  // round toward -infinity
    FP_RM_RUP = 3'b011,  // round toward +infinity
    FP_RM_RMM = 3'b100   // round to nearest, ties to maximum magnitude
  } fp_rm_e;

  // ------------------------------------------------------------------ system
  typedef enum logic [1:0] {
    CSR_NONE = 2'b00,
    CSR_RW   = 2'b01,  // csrrw  / csrrwi
    CSR_RS   = 2'b10,  // csrrs  / csrrsi
    CSR_RC   = 2'b11   // csrrc  / csrrci
  } csr_op_e;

  // ------------------------------------------------------------- exceptions
  // RISC-V privileged specification v1.12, Table "Environment Call and
  // Breakpoint": instruction address misaligned 0, instruction access fault 1,
  // illegal instruction 2, breakpoint 3, load address misaligned 4, load access
  // fault 5, store/AMO address misaligned 6, store/AMO access fault 7, ecall
  // from U 8, ecall from S 9, ecall from M 11.
  localparam logic [63:0] EXC_INSN_MISALIGNED = 64'd0;
  localparam logic [63:0] EXC_INSN_ACCESS     = 64'd1;
  localparam logic [63:0] EXC_ILLEGAL_INSN    = 64'd2;
  localparam logic [63:0] EXC_BREAKPOINT      = 64'd3;
  localparam logic [63:0] EXC_LOAD_MISALIGNED = 64'd4;
  localparam logic [63:0] EXC_LOAD_ACCESS     = 64'd5;
  localparam logic [63:0] EXC_STORE_MISALIGNED = 64'd6;
  localparam logic [63:0] EXC_STORE_ACCESS    = 64'd7;
  localparam logic [63:0] EXC_ECALL_U         = 64'd8;
  localparam logic [63:0] EXC_ECALL_S         = 64'd9;
  localparam logic [63:0] EXC_ECALL_M         = 64'd11;
  // I-045 (Sv39). The three page-fault causes, one per access class. The
  // privileged specification names them by the *class* of the original access,
  // not by the walk step that failed, so a translation error on a store reports
  // 15 even though the store is performed by the memory path: "Attempting to
  // execute a store, store-conditional, or AMO instruction whose effective
  // address lies within a page without write permissions raises a store
  // page-fault exception."
  localparam logic [63:0] EXC_INSN_PAGE        = 64'd12;
  localparam logic [63:0] EXC_LOAD_PAGE        = 64'd13;
  localparam logic [63:0] EXC_STORE_PAGE       = 64'd15;
  // The hypervisor extension (I-093/M53). Table hcauses of the ratified
  // Hypervisor chapter: 20 instruction guest-page fault, 21 load guest-page
  // fault, 22 virtual instruction, 23 store/AMO guest-page fault, and 10 for an
  // environment call from VS-mode (VU-mode keeps cause 8, HS-mode keeps 9).
  // The three guest-page causes are exactly the page-fault cause of the access
  // class plus eight, which is what the memory path adds when the translation
  // unit reports the fault as a guest fault.
  localparam logic [4:0]  EXC_GUEST_PAGE_BIT   = 5'd8;
  localparam logic [63:0] EXC_ECALL_VS          = 64'd10;
  localparam logic [63:0] EXC_INSN_GUEST_PAGE   = 64'd20;
  localparam logic [63:0] EXC_LOAD_GUEST_PAGE   = 64'd21;
  localparam logic [63:0] EXC_VIRTUAL_INSN     = 64'd22;
  localparam logic [63:0] EXC_STORE_GUEST_PAGE  = 64'd23;

  // ------------------------------------------------------------- decode ctrl
  // One struct, packed, so the decoder output can cross a module boundary as a
  // single vector and so a missing control signal is visible as a missing bit
  // rather than as a silent default.
  typedef struct packed {
    logic        valid;         // instruction decodes to something legal
    logic        illegal;

    logic        uses_rs1;
    logic        uses_rs2;
    logic        uses_rs3;      // R4 fused floating-point third source
    logic        uses_imm;
    logic [4:0]  rs1;
    logic [4:0]  rs2;
    logic [4:0]  rs3;
    logic [4:0]  rd;
    logic [63:0] imm;

    alu_op_e     alu_op;
    logic        uses_alu;
    logic        reg_write;     // writes rd on commit

    mem_kind_e   mem_kind;
    logic [2:0]  mem_size;
    logic        mem_signed;
    // A extension (MEM_AMO only). `amo_op` names the read-modify-write; `aq` and
    // `rl` are the acquire/release ordering bits, carried through to the memory
    // transaction so the serialization point can honour them rather than
    // treating them as a performance hint (the card's named Fail mode).
    amo_op_e     amo_op;
    logic        amo_aq;
    logic        amo_rl;
    // I-040. `mem_kind` is MEM_LR/MEM_SC for the load-reserved and
    // store-conditional forms; these two bits are the same fact stated where a
    // consumer that only cares about "is this one of the paired atomics" can
    // read it without a second comparison of the kind enum.
    logic        is_lr;
    logic        is_sc;

    logic        is_branch;
    logic [2:0]  branch_funct;
    logic        is_jal;
    logic        is_jalr;
    logic        is_auipc;
    logic        writes_link;    // JAL/JALR write rd = PC + 4

    logic        is_miscmem;     // fence / fence.i
    logic        is_fence_i;

    logic        is_muldiv;
    md_op_e      md_op;
    logic        md_signed;
    logic        md_w;          // 1 = 32-bit W form (OP-32, funct7 0000001):
                                // operands are the low 32 bits, result is
                                // sign-extended to 64 bits

    logic        is_system;
    logic        is_ecall;
    logic        is_ebreak;
    logic        is_mret;
    // SRET (I-044): the supervisor return, funct12 0x102. Decoded by the decoder
    // exactly as MRET is, because unlike WFI it is a real instruction whose
    // encoding the reserved-value enumeration must account for.
    logic        is_sret;
    // A fetch the physical memory protection unit refused (I-044). The front end
    // could not read the instruction, so there is nothing to decode: the macro
    // is a system instruction whose whole architectural effect is an instruction
    // access fault at its own PC, which is what makes the fault precise instead
    // of a machine that stops.
    logic        is_fetch_fault;
    // The cause that fault takes: 1 (instruction access fault) for a PMP refusal
    // or an implicit PTE-read fault, 12 (instruction page fault) for an address
    // translation fault. It travels with the macro rather than being recomputed,
    // because a fetch fault is discovered in the front end (possibly ahead of a
    // redirect that later squashes it) and resolved at the ROB head; the cause
    // must be the one the faulting fetch was actually found with.
    // The cause a fetch fault takes. Five bits because a V=1 fetch that fails
    // either translation stage is an instruction *guest*-page fault (20), which
    // needs the fifth bit.
    logic [4:0]  fetch_fault_cause;
    // WFI is decoded by the *core's* front end rather than by mosaic_decoder:
    // the decoder's case (CASE=decode.rv64im_reserved) pins every funct3-000
    // imm12 other than 000/001/302 as reserved, and that enumeration belongs to
    // the decoder's owner. So the core recognises the one encoding the
    // integration needs, states it here, and leaves the decoder's illegal set
    // exactly as its case asserts it. See mosaic_core.sv section 2a.
    logic        is_wfi;
    // SFENCE.VMA (I-046), recognised by the core's front end exactly as WFI and
    // SRET are, and for the same ownership reason: the decoder's case owns the
    // reserved-encoding enumeration, so the integration recognises the encoding
    // it needs from the raw word. `has_va`/`has_asid` are "rs1 != x0"/"rs2 !=
    // x0": the operands distinguish the four forms of the instruction, and a
    // clear bit means "all", not "page or ASID zero".
    logic        is_sfence_vma;
    logic        sfence_has_va;
    logic        sfence_has_asid;
    // Svinval (I-092's M44 clause), recognised by the core's front end exactly
    // as WFI, SRET and SFENCE.VMA are. `is_sinval_vma` is the fine-grained
    // invalidate half of SFENCE.VMA and carries the same rs1/rs2 operands (and
    // reuses `sfence_has_va`/`sfence_has_asid`); the two ordering instructions
    // have no operands and are pure no-ops in this machine. They get their own
    // bits rather than folding into is_sfence_vma because their *legality*
    // differs: SFENCE.W.INVAL/SFENCE.INVAL.IR are unaffected by mstatus.TVM
    // while SINVAL.VMA (like SFENCE.VMA) is not runnable in S-mode with TVM=1.
    logic        is_sinval_vma;
    logic        is_sfence_w_inval;
    logic        is_sfence_inval_ir;
    logic        is_hfence_vvma;
    logic        is_hfence_gvma;
    logic        h_guest;       // Explicit HLV/HLVX/HSV guest-memory access
    logic        h_exec;        // HLVX substitutes execute for read permission
    csr_op_e     csr_op;
    logic [11:0] csr_addr;
    logic        csr_writes;
    logic        csr_reads;
    logic        csr_imm_form;
    // ------------------------------------------------------------------ F/D (I-050)
    // `is_fp` marks any floating-point instruction: an OP-FP arithmetic/move/
    // convert, an FP load (OP-FP-LOAD) or an FP store (OP-FP-STORE). It is what
    // dispatch routes to the FP class and what the retire side uses to set
    // mstatus.FS. `fp_op`/`fp_fmt`/`fp_rm` are the operation, its format and its
    // rm field for an OP-FP macro; they are zero for an FP load/store.
    //
    // The three namespace bits are per operand, because an FP instruction may
    // mix namespaces: `fcvt.w.s x1, f2` reads f2 and writes x1, and
    // `fmv.w.x f1, x2` reads x2 and writes f1. A source the instruction does not
    // use is presented in the integer namespace, exactly as the decoder presents
    // an unused source as x0.
    logic        is_fp;
    fp_op_e      fp_op;
    logic        fp_fmt;
    logic [2:0]  fp_rm;
    logic        fp_dst_fp;     // the destination is an f-register
    logic        fp_src1_fp;    // rs1 is an f-register
    logic        fp_src2_fp;    // rs2 is an f-register
    // The integer-side width (1 = 64-bit) and signedness of an int<->fp
    // conversion, from the rs2 field of the encoding.
    logic        fp_iw;
    logic        fp_is;
    // "This instruction modifies floating-point state" -- an FP register write
    // or a write of fflags. It is the mstatus.FS dirtying predicate: a pure read
    // (`fclass`, `fmv.x.*`, an FP load's address computation is not an FP op at
    // all) does not dirty FS, and neither does an FP store (it reads FP state
    // without modifying it).
    logic        fp_modifies_state;

    // ------------------------------------------------------------- vector (I-059)
    // `is_vec` marks any OP-V macro (or a vector load/store on the FP-load/store
    // opcodes). It is recognised in mosaic_core.sv's front end rather than in
    // mosaic_decoder, for the same ownership reason WFI, SRET, SFENCE.VMA, AMO
    // and OP-FP are: CASE=decode.rv64im_reserved owns the decoder's illegal set,
    // and OP-V is outside RV64IM. `vec_class` is the I-051 descriptor family the
    // encoding names; `vec_kind` selects which execution unit consumes the macro
    // (0 vset, 1 integer ALU, 2 load, 3 store). The legality of the combination
    // is not decided here: it is decided at execution by querying the I-051
    // descriptor with the configuration *in effect at that boundary*, because
    // vsetvli is an instruction and the vtype it establishes is architectural
    // state, not a decode-time constant.
    logic        is_vec;
    logic [4:0]  vec_class;      // I-051 op_class
    logic [2:0]  vec_kind;       // 0 vset, 1 alu, 2 load, 3 store
    logic [1:0]  vec_vset_kind;  // 0 vsetvli, 1 vsetivli, 2 vsetvl
    logic [4:0]  vec_vset_uimm;
    logic [10:0] vec_vtypei;
    logic [4:0]  vec_vd;
    logic [4:0]  vec_vs1;
    logic [4:0]  vec_vs2;
    logic        vec_mask_en;
    logic [4:0]  vec_family;     // I-054/I-055 family
    logic [3:0]  vec_op;         // operation within the family
    logic [1:0]  vec_form;       // 0 vv, 1 vx, 2 vi
    logic [3:0]  vec_lsu_mode;   // I-056 mode
    logic        vec_lsu_we;
    logic        vec_lsu_ordered;
    logic        vec_lsu_fof;    // fault-only-first load
    logic [3:0]  vec_nf;
    logic [2:0]  vec_idx_sew;
    logic [2:0]  vec_eew_sew;    // a load/store's instruction width suffix (3..6)
    logic [63:0] vec_imm;        // the immediate (vi/vset forms)
    // Wave 10D-4 / Wave 11C / Wave 12C: compact 2-to-1 macro-op fusion sideband (0 when unfused)
    logic        is_fused;       // 2-to-1 fused macro-op (retires 2 arch insns)
    logic [4:0]  fus_kind;       // 0=none,1..15=1-dest,16=addr/mv+ld,17=ld+alu,18=mac,19=alu+alu
    logic [1:0]  fus_shamt;      // 1..3 for sh{1,2,3}add{.uw}+{ld,st}
    logic        fus_sh_uw;      // 1 for sh{1,2,3}add.uw (zero-extend rs1[31:0])
    logic        fus_cmp_swap;   // 1 if branch compares (rs_other op alu_res/ld_res)
    logic        fus_cmp_free;   // 1 if carry-free ALU op + blt/bge/bltu/bgeu vs rs3
    logic [2:0]  fus_len0;       // byte length of op0 (2 or 4)
    logic [19:0] fus_aux_imm;    // auipc imm[31:12], imm0[11:0], or {s1_sel,s2_sel,3'd0,br_imm[12:0]}
    // Wave 12C-2: Chimera Dual-Dest super-fusion sideband
    logic        fus_dst2_v;     // 1 when fused uop allocates & writes 2nd integer dest fus_rd2
    logic [4:0]  fus_rd2;        // 2nd architectural integer destination (nonzero when fus_dst2_v)
    logic        fus_alu1_use_imm; // Pattern 19: op0 uses sext12(fus_aux_imm[11:0]) as ALU b input
    logic [5:0]  fus_alu2_op;    // Pattern 18 (ALU_ADD/ADDW) & Pattern 19 (2nd ALU op)
    logic [1:0]  fus_alu2_s1_sel;// Pattern 19 op1 a-src: 0=x0, 1=s1, 2=s2, 3=s3
    logic [1:0]  fus_alu2_s2_sel;// Pattern 19 op1 b-src: 0=sext12(fus_alu2_imm12), 1=s1, 2=s2, 3=s3
    logic        fus_alu2_dep_s1;// Pattern 19: op1 a-src reads op0 alu_result[0]
    logic        fus_alu2_dep_s2;// Pattern 19: op1 b-src reads op0 alu_result[0]
    logic [11:0] fus_alu2_imm12; // Pattern 19: signed 12-bit imm for op1
  } decode_ctl_t;

  // ---------------------------------------------------------- vector payload
  // The one packet dispatch hands the core's vector engine when a vector macro
  // is allocated. It is a separate type from decode_ctl_t because the system
  // insert port (which carries it) is the decode word's *reduced* form: only the
  // fields the execution engine needs cross it, and the ROB identity is added by
  // the core. Keeping it one struct is what makes "the fields dispatch captured
  // are the fields the engine executes" checkable.
  typedef struct packed {
    logic [4:0]  op_class;      // I-051 op_class
    logic [2:0]  kind;          // 0 vset, 1 alu, 2 load, 3 store
    logic [1:0]  vset_kind;
    logic [4:0]  vset_uimm;
    logic [10:0] vtypei;
    logic [4:0]  vd;
    logic [4:0]  vs1;
    logic [4:0]  vs2;
    logic [4:0]  data;          // a store's vs3 (the `vd` field of the store)
    logic [4:0]  index;         // an indexed access's vs2
    logic [4:0]  family;
    logic [3:0]  op;
    logic [1:0]  form;
    logic [3:0]  lsu_mode;
    logic [2:0]  idx_sew;
    logic [2:0]  eew_sew;
    logic [3:0]  nf;
    logic        mask_en;
    logic        lsu_we;
    logic        lsu_ordered;
    logic        lsu_fof;
    logic        scalar_from_imm; // the scalar operand is `imm`, not rs1
    logic [63:0] imm;
  } vec_payload_t;

  // ------------------------------------------------------ the leaf permission
  // The decision the ISA makes once a *leaf* PTE has been reached: the access
  // class's own permission bit, the U-bit rule (U-mode needs U=1; S-mode on a
  // U page needs SUM for a load or store and can never fetch from one), and
  // MXR's one-directional substitution of X for R on a load. It lives here,
  // once, so that the walker (I-045) and the translation cache (I-046) cannot
  // disagree: the cache re-evaluates this rule on every hit against the leaf's
  // cached permission bits, and a second copy of the rule would be a second
  // answer to the same question.
  //
  //   perms  {x, w, r, u} of the leaf, in that bit order
  //   kind   0 load, 1 store (and AMO/SC), 2 fetch
  //   perm_kind  permission bits to require (HLVX checks X but is a load)
  //   priv   0 U, 1 S, 3 M (M does not reach here: it is a passthrough)
  //
  // It is a pure function of its arguments; it holds no state and reads no
  // signal, so both callers get the same answer from the same inputs.
  function automatic logic leaf_perm_ok(input logic [3:0] perms,
                                        input logic [1:0] kind,
                                        input logic [1:0] perm_kind,
                                        input logic [1:0] priv,
                                        input logic       sum,
                                        input logic       mxr);
    logic u_ok;
    logic perm_ok;
    begin
      u_ok = 1'b1;
      if (priv == 2'b00) begin
        u_ok = perms[0];
      end else if (priv == 2'b01) begin
        if (perms[0]) begin
`ifdef MOSAIC_PTW_MUTANT_HLVX_PRIV_AS_FETCH
          if (perm_kind == 2'd2) u_ok = 1'b0;
`else
          if (kind == 2'd2) u_ok = 1'b0;   // S-mode can never fetch a U page
`endif
          else              u_ok = sum;
        end
      end
      case (perm_kind)
        2'd1:    perm_ok = perms[2];
        2'd2:    perm_ok = perms[3];
        // Zicfiss: shadow-stack leaf PTE (X=0, W=1, R=0) is readable by loads
        // and sspopchk when SSE is enabled; non-SSE walks reject W=1,R=0 before
        // reaching leaf_perm_ok.
        default: perm_ok = perms[1] | (mxr & perms[3]) | (perms[3:1] == 3'b010);
      endcase
`ifdef MOSAIC_PTW_MUTANT_SUM_IGNORED
      // NEGATIVE CONTROL (I-045): the SUM rule is dropped, so S-mode reads a U
      // page with SUM=0. CASE=sv39.walk_and_faults names it.
      if (priv == 2'b01) u_ok = 1'b1;
`endif
      leaf_perm_ok = u_ok & perm_ok;
    end
  endfunction

  // -------------------------------------------------------- pointer masking
  // The "ignore" transformation of the RISC-V Pointer Masking Extensions
  // (Zpm 17.1.2.2): the upper PMLEN bits of an effective address become the
  // sign extension of bit XLEN-PMLEN-1 when the address is virtual, and zero
  // when it is physical. This profile implements the mandatory Supm/Ssnpm
  // PMLEN set -- 0 and 7 (senvcfg.PMM = 2'b00 and 2'b10) -- and this is the one
  // rule every explicit data path calls: the scalar/FP/AMO effective address in
  // mosaic_core (disp_mem_base_pm) and the per-element vector effective address
  // in mosaic_vec_lsu. A second copy of the rule would be a second answer to the
  // same question, and the vector path is exactly where such a copy would drift.
  //
  //   addr    the untransformed effective address
  //   pmm     senvcfg.PMM (bits 33:32); only 2'b10 selects a non-zero PMLEN
  //   priv_u  the access's EFFECTIVE privilege is U (MPRV/MPP already folded)
  //   virt    the access uses a non-Bare translation mode
  //
  // The arithmetic below is written for RV64 and PMLEN=7 (the only non-zero
  // value this profile defines), so the masked bits are 63:57 and the sign bit
  // is 56. It is a pure function of its arguments; it holds no state and reads
  // no signal.
  function automatic logic [63:0] pmm_data_addr(input logic [63:0] addr,
                                                input logic [1:0]  pmm,
                                                input logic        priv_u,
                                                input logic        virt);
    begin
      pmm_data_addr = addr;
`ifdef MOSAIC_CORE_MUTANT_PMM_IGNORE
      // NEGATIVE CONTROL: the field is ignored, so no effective address -- scalar
      // or vector -- is ever transformed. CASE=pointer_mask.supm_ssnpm names it.
      pmm_data_addr = addr;
`elsif MOSAIC_CORE_MUTANT_PMM_ALWAYS
      // NEGATIVE CONTROL: every address is transformed regardless of PMM and
      // privilege. CASE=pointer_mask.supm_ssnpm names it.
      pmm_data_addr = virt ? {{7{addr[56]}}, addr[56:0]} : {7'b0, addr[56:0]};
`else
      if (priv_u && (pmm == 2'b01)) begin
        // W4 v3.1 Guest 8-bit TBI (only driven via custom csr_hptw_cfg[9:8]==2'b01;
        // native RISC-V *envcfg.PMM WARL rejects 2'b01 to 2'b00).
        if (virt) pmm_data_addr = {{8{addr[55]}}, addr[55:0]};
        else      pmm_data_addr = {8'b0, addr[55:0]};
      end else if (priv_u && (pmm == 2'b10)) begin
        if (virt) pmm_data_addr = {{7{addr[56]}}, addr[56:0]};
        else      pmm_data_addr = {7'b0, addr[56:0]};
      end else if (priv_u && (pmm == 2'b11)) begin
        if (virt) pmm_data_addr = {{16{addr[47]}}, addr[47:0]};
        else      pmm_data_addr = {16'b0, addr[47:0]};
      end
`endif
    end
  endfunction

  // ----------------------------------------------------------- write events
  // What actually happened to an architectural register, so the retire event
  // carries the destination and its value instead of leaving the testbench to
  // re-decode the instruction.
  typedef struct packed {
    logic        we;
    logic [4:0]  rd;
    logic [63:0] value;
  } reg_write_t;

  /* verilator lint_on UNUSEDPARAM */
endpackage : mosaic_pkg

`endif  // MOSAIC_PKG_SV_
