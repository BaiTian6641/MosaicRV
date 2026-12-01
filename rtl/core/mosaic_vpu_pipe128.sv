// ============================================================================
// mosaic_vpu_pipe128 -- Compact Pipelined 1x/2x128-bit RVV 1.0 & Wasm-v128 VPU
// (Wave 14B-2)
//
// Architecture:
//   * Parameterized `VPU_LANES = 1 | 2` (128b/cyc or 256b/cyc), `VLEN = 128`,
//     `ELEN = 64`, with true `II = 1` pipelined execution!
//   * Full RVV 1.0 integer SIMD (`SEW = 8 / 16 / 32 / 64`):
//       - One shared carry-segmented 128b adder/subtractor/cmp/minmax/sat/avg
//         per lane (`vadd`, `vsub`, `vrsub`, `vmin*`, `vmax*`, `vms*`,
//         `vsadd*`, `vssub*`, `vaadd*`, `vasub*`, Wasm `abs`/`neg`/`avgr_u`).
//       - One shared 6-stage segmented funnel right-shifter per lane (`vsll`,
//         `vsrl`, `vsra`, Zvbb `vrol`, `vror`) with independent per-element
//         shift amounts across all 4 SEWs.
//       - Zvbb unary bit-manipulation (`vbrev`, `vbrev8`, `vrev8`, `vclz`,
//         `vctz`, `vcpop`) + bitwise (`vand`, `vor`, `vxor`, `vandn`, `vnot`).
//       - One compact 2-stage pipelined reconfigurable `16x (17x17)` SIMD
//         multiplier/MAC array per lane (`vmul`, `vmulh`, `vmulhu`, `vmulhsu`,
//         `vmacc`, `vnmsac`, `vmadd`, `vnmsub`, Wasm `i32x4.dot_i16x8_s`):
//         full 128b/cyc (`II=1`) at SEW=8/16/32 and 64b/cyc at SEW=64.
//   * Full RVV 1.0 FP SIMD (`FP64`, `FP32`, `Zvfh` FP16, `Zvfbfmin`/`Zvfbfwma`
//     BF16 FMA) via ONLY `2x` compact Wave 13C-1 `mosaic_fpu` (`PIPE_FMA=1`)
//     instances per 128b lane (`II=1` beat streaming: 1 cyc/lane FP64,
//     2 cyc/lane FP32 & `vfwmaccbf16`, 4 cyc/lane FP16/BF16, exact inactive
//     element `fflags` suppression & single-pass widening FP32->FP64 & BF16->FP32).
//   * 1-to-1 Wasm SIMD128 (`v128`) support: `i8x16`/`i16x8`/`i32x4`/`i64x2`,
//     `f32x4`/`f64x2`, `v128.bitselect`, `i8x16.swizzle`, `i8x16.shuffle`,
//     `i8x16.popcnt`, `i32x4.dot_i16x8_s`, saturating add/sub, lane comparisons.
//   * Optional built-in reset-free `2R1W` `$mem_v2` VRF SRAM (`INTERNAL_VRF=1`:
//     `32x128b` for 1 lane or even/odd `2x 16x128b` banks for 2 lanes, plus
//     `v0` mask shadow register -> zero extra VRF read ports).
//   * Zero `$mod`/`$div`/`$dlatch`; all bulk payload/SRAM regs live in
//     clock-only `always_ff @(posedge clk_i)` blocks (`slang-tidy`
//     `[RegisterHasNoReset]` clean).
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

localparam int unsigned VPU128_FPU_ROB_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned VPU128_FPU_GEN_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned VPU128_FPU_UOP_W = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;

module mosaic_vpu_pipe128 #(
    parameter int unsigned VPU_LANES     = 1,    // 1 (128b/cyc) or 2 (256b/cyc)
    parameter int unsigned VLEN          = 128,  // Architectural VLEN (128b)
    parameter int unsigned ELEN          = 64,   // Maximum element width (64b)
    parameter bit          INTERNAL_VRF  = 1'b1, // 1: reset-free 2R1W $mem_v2 VRF SRAM
    parameter bit          FAST_DIV_SQRT = 1'b0, // 0: compact Radix-2 FDIV/FSQRT; 1: Radix-4
    parameter bit          PIPE_FMA      = 1'b1, // 1: II=1 3-stage pipelined FMA
    parameter int unsigned DATA_W        = VPU_LANES * 128,
    parameter int unsigned MASK_W        = VPU_LANES * 16
) (
    input  logic                clk_i,
    input  logic                rst_i,
    input  logic                flush_i,

    // --------------------------------------------------- Issue / Request Channel
    input  logic                req_valid_i,
    output logic                req_ready_o,
    input  logic                req_is_fp_i,       // 0: Int/Zvbb/Wasm-Int; 1: FP/Zvfh/Zvfbfwma/Wasm-FP
    input  logic                req_is_wasm_i,     // 1: Wasm v128 lane-mask & Wasm semantics
    input  logic [1:0]          req_fp_fmt_i,      // 0:FP64(D), 1:FP32(S), 2:FP16(Zvfh), 3:BF16(Zvfbf*)
    input  logic [5:0]          req_op_i,          // VOP_* (int) or VFOP_* (fp)
    input  logic [1:0]          req_form_i,        // 0:VV, 1:VX/VF (scalar), 2:VI (imm), 3:WV/WX
    input  logic [2:0]          req_vsew_i,        // 0:SEW8, 1:SEW16, 2:SEW32, 3:SEW64
    input  logic                req_vta_i,         // tail agnostic (1 -> all-ones)
    input  logic                req_vma_i,         // mask agnostic (1 -> all-ones)
    input  logic [1:0]          req_vxrm_i,        // fixed-point rounding mode (0:rnu,1:rne,2:rdn,3:rod)
    input  logic [2:0]          req_frm_i,         // FP rounding mode (0:RNE..4:RMM)
    input  logic [7:0]          req_vl_i,          // vector length (elements)
    input  logic [6:0]          req_vstart_i,      // start element index
    input  logic [6:0]          req_elem_base_i,   // starting logical element index of lane 0
    input  logic                req_mask_en_i,     // 1: masked execution using mask bits
    input  logic                req_use_vrf_i,     // 1: read/write internal 2R1W VRF SRAM (when INTERNAL_VRF=1)
    input  logic [4:0]          req_vd_i,
    input  logic [4:0]          req_vs1_i,
    input  logic [4:0]          req_vs2_i,
    input  logic [63:0]         req_scalar_i,      // scalar / immediate operand for VX/VF/VI
    input  logic [DATA_W-1:0]   req_vs2_data_i,    // direct operand A / vs2 (when !req_use_vrf_i)
    input  logic [DATA_W-1:0]   req_vs1_data_i,    // direct operand B / vs1 (when !req_use_vrf_i)
    input  logic [DATA_W-1:0]   req_vd_old_data_i, // direct old vd / 3rd operand (MAC/FMA/bitselect/shuffle)
    input  logic [MASK_W-1:0]   req_mask_i,        // direct mask bits (1 bit per byte slot)
    input  logic [7:0]          req_tag_i,

    // ----------------------------------------- External VRF Access (when INTERNAL_VRF=1)
    // Shares the single 2R1W SRAM ports (never adds a 3rd read or 2nd write port).
    input  logic                vrf_ext_wr_en_i,
    input  logic [4:0]          vrf_ext_wr_addr_i,
    input  logic [127:0]        vrf_ext_wr_data_i,
    input  logic                vrf_ext_rd_en_i,
    input  logic [4:0]          vrf_ext_rd_addr_i,
    output logic                vrf_ext_rd_valid_o,
    output logic [127:0]        vrf_ext_rd_data_o,

    // --------------------------------------------------- Response Channel
    output logic                rsp_valid_o,
    input  logic                rsp_ready_i,
    output logic [DATA_W-1:0]   rsp_data_o,
    output logic [MASK_W-1:0]   rsp_mask_o,
    output logic                rsp_is_mask_o,
    output logic [4:0]          rsp_fflags_o,
    output logic                rsp_vxsat_o,
    output logic                rsp_illegal_o,
    output logic [7:0]          rsp_tag_o,
    output logic [4:0]          rsp_vd_o,

    // --------------------------------------------------- Status & Perf Counters
    output logic                o_busy_o,
    output logic [31:0]         o_issue_cnt_o,
    output logic [31:0]         o_retire_cnt_o,
    output logic [31:0]         o_fpu_issue_cnt_o,
    output logic [7:0]          o_fpu_latency_o
);

  // Parameter sanity guards (elaboration time)
  initial begin
    assert ((VPU_LANES == 1) || (VPU_LANES == 2))
      else $fatal(1, "mosaic_vpu_pipe128: VPU_LANES must be 1 or 2");
    assert ((VLEN == 128) && (ELEN == 64))
      else $fatal(1, "mosaic_vpu_pipe128: VLEN=128, ELEN=64 required");
  end

  // ==========================================================================
  // 1. Operation Encodings
  // ==========================================================================
  /* verilator lint_off UNUSEDPARAM */
  // Integer / Zvbb / Wasm-v128 (req_is_fp_i == 1'b0)
  localparam logic [5:0] VOP_ADD       = 6'd0;
  localparam logic [5:0] VOP_SUB       = 6'd1;
  localparam logic [5:0] VOP_RSUB      = 6'd2;
  localparam logic [5:0] VOP_AND       = 6'd3;
  localparam logic [5:0] VOP_OR        = 6'd4;
  localparam logic [5:0] VOP_XOR       = 6'd5;
  localparam logic [5:0] VOP_ANDN      = 6'd6;
  localparam logic [5:0] VOP_NOT       = 6'd7;
  localparam logic [5:0] VOP_SLL       = 6'd8;
  localparam logic [5:0] VOP_SRL       = 6'd9;
  localparam logic [5:0] VOP_SRA       = 6'd10;
  localparam logic [5:0] VOP_ROL       = 6'd11;
  localparam logic [5:0] VOP_ROR       = 6'd12;
  localparam logic [5:0] VOP_MINU      = 6'd13;
  localparam logic [5:0] VOP_MIN       = 6'd14;
  localparam logic [5:0] VOP_MAXU      = 6'd15;
  localparam logic [5:0] VOP_MAX       = 6'd16;
  localparam logic [5:0] VOP_MSEQ      = 6'd17;
  localparam logic [5:0] VOP_MSNE      = 6'd18;
  localparam logic [5:0] VOP_MSLTU     = 6'd19;
  localparam logic [5:0] VOP_MSLT      = 6'd20;
  localparam logic [5:0] VOP_MSLEU     = 6'd21;
  localparam logic [5:0] VOP_MSLE      = 6'd22;
  localparam logic [5:0] VOP_MSGTU     = 6'd23;
  localparam logic [5:0] VOP_MSGT      = 6'd24;
  localparam logic [5:0] VOP_SADDU     = 6'd25;
  localparam logic [5:0] VOP_SADD      = 6'd26;
  localparam logic [5:0] VOP_SSUBU     = 6'd27;
  localparam logic [5:0] VOP_SSUB      = 6'd28;
  localparam logic [5:0] VOP_AADDU     = 6'd29;
  localparam logic [5:0] VOP_AADD      = 6'd30;
  localparam logic [5:0] VOP_ASUBU     = 6'd31;
  localparam logic [5:0] VOP_ASUB      = 6'd32;
  localparam logic [5:0] VOP_MUL       = 6'd33;
  localparam logic [5:0] VOP_MULH      = 6'd34;
  localparam logic [5:0] VOP_MULHU     = 6'd35;
  localparam logic [5:0] VOP_MULHSU    = 6'd36;
  localparam logic [5:0] VOP_MACC      = 6'd37;
  localparam logic [5:0] VOP_NMSAC     = 6'd38;
  localparam logic [5:0] VOP_MADD      = 6'd39;
  localparam logic [5:0] VOP_NMSUB     = 6'd40;
  localparam logic [5:0] VOP_BREV      = 6'd41;
  localparam logic [5:0] VOP_BREV8     = 6'd42;
  localparam logic [5:0] VOP_REV8      = 6'd43;
  localparam logic [5:0] VOP_CLZ       = 6'd44;
  localparam logic [5:0] VOP_CTZ       = 6'd45;
  localparam logic [5:0] VOP_CPOP      = 6'd46;
  localparam logic [5:0] VOP_BITSELECT = 6'd47;
  localparam logic [5:0] VOP_SWIZZLE   = 6'd48;
  localparam logic [5:0] VOP_SHUFFLE   = 6'd49;
  localparam logic [5:0] VOP_ABS       = 6'd50;
  localparam logic [5:0] VOP_NEG       = 6'd51;
  localparam logic [5:0] VOP_DOT_I16S  = 6'd52;
  localparam logic [5:0] VOP_MERGE     = 6'd53;

  // Floating-Point / Zvfh / Zvfbfwma / Wasm-FP (req_is_fp_i == 1'b1)
  localparam logic [5:0] VFOP_ADD        = 6'd0;
  localparam logic [5:0] VFOP_SUB        = 6'd1;
  localparam logic [5:0] VFOP_RSUB       = 6'd2;
  localparam logic [5:0] VFOP_MUL        = 6'd3;
  localparam logic [5:0] VFOP_DIV        = 6'd4;
  localparam logic [5:0] VFOP_RDIV       = 6'd5;
  localparam logic [5:0] VFOP_SQRT       = 6'd6;
  localparam logic [5:0] VFOP_MIN        = 6'd7;
  localparam logic [5:0] VFOP_MAX        = 6'd8;
  localparam logic [5:0] VFOP_SGNJ       = 6'd9;
  localparam logic [5:0] VFOP_SGNJN      = 6'd10;
  localparam logic [5:0] VFOP_SGNJX      = 6'd11;
  localparam logic [5:0] VFOP_MFEQ       = 6'd12;
  localparam logic [5:0] VFOP_MFNE       = 6'd13;
  localparam logic [5:0] VFOP_MFLT       = 6'd14;
  localparam logic [5:0] VFOP_MFLE       = 6'd15;
  localparam logic [5:0] VFOP_MFGT       = 6'd16;
  localparam logic [5:0] VFOP_MFGE       = 6'd17;
  localparam logic [5:0] VFOP_MACC       = 6'd18;
  localparam logic [5:0] VFOP_NMACC      = 6'd19;
  localparam logic [5:0] VFOP_MSAC       = 6'd20;
  localparam logic [5:0] VFOP_NMSAC      = 6'd21;
  localparam logic [5:0] VFOP_MADD       = 6'd22;
  localparam logic [5:0] VFOP_NMADD      = 6'd23;
  localparam logic [5:0] VFOP_MSUB       = 6'd24;
  localparam logic [5:0] VFOP_NMSUB      = 6'd25;
  localparam logic [5:0] VFOP_WFMACCBF16 = 6'd26;
  localparam logic [5:0] VFOP_CVT_XU_F   = 6'd27;
  localparam logic [5:0] VFOP_CVT_X_F    = 6'd28;
  localparam logic [5:0] VFOP_CVT_F_XU   = 6'd29;
  localparam logic [5:0] VFOP_CVT_F_X    = 6'd30;
  localparam logic [5:0] VFOP_CVT_RTZ_XU = 6'd31;
  localparam logic [5:0] VFOP_CVT_RTZ_X  = 6'd32;
  localparam logic [5:0] VFOP_CLASS      = 6'd33;
  localparam logic [5:0] VFOP_REC7       = 6'd34;
  localparam logic [5:0] VFOP_RSQRT7     = 6'd35;
  localparam logic [5:0] VFOP_WCVT_FF    = 6'd36;
  localparam logic [5:0] VFOP_NCVT_FF    = 6'd37;
  localparam logic [5:0] VFOP_NCVT_ROD   = 6'd38;
  localparam logic [5:0] VFOP_ABS        = 6'd39;
  localparam logic [5:0] VFOP_NEG        = 6'd40;
  localparam logic [5:0] VFOP_WFADD      = 6'd41;
  localparam logic [5:0] VFOP_WFSUB      = 6'd42;
  localparam logic [5:0] VFOP_WFMUL      = 6'd43;
  localparam logic [5:0] VFOP_WFMACC     = 6'd44;
  localparam logic [5:0] VFOP_WFNMACC    = 6'd45;
  localparam logic [5:0] VFOP_WFMSAC     = 6'd46;
  localparam logic [5:0] VFOP_WFNMSAC    = 6'd47;

  localparam logic [1:0] FORM_VV   = 2'd0;
  localparam logic [1:0] FORM_VX   = 2'd1;
  localparam logic [1:0] FORM_VI   = 2'd2;

  localparam logic [1:0] FP_FMT_D    = 2'd0;
  localparam logic [1:0] FP_FMT_S    = 2'd1;
  localparam logic [1:0] FP_FMT_H    = 2'd2;
  localparam logic [1:0] FP_FMT_BF16 = 2'd3;
  /* verilator lint_on UNUSEDPARAM */

  // ==========================================================================
  // 2. Pure Combinational Helper Functions (zero $mod/$div, constant loops)
  // ==========================================================================

  // Splat 64-bit scalar across 128 bits according to vsew (0:8, 1:16, 2:32, 3:64)
  function automatic logic [127:0] splat_scalar128(input logic [63:0] sc,
                                                   input logic [1:0]  sew_c);
    begin
      unique case (sew_c)
        2'd0: splat_scalar128 = {16{sc[7:0]}};
        2'd1: splat_scalar128 = {8{sc[15:0]}};
        2'd2: splat_scalar128 = {4{sc[31:0]}};
        2'd3: splat_scalar128 = {2{sc[63:0]}};
      endcase
    end
  endfunction

  // Exact IEEE-754 FP32 -> FP64 promotion (fused 5-level LZC + normalizer!)
  function automatic logic [63:0] f32_to_f64_exact(input logic [31:0] f32);
    logic        s;
    logic [7:0]  e;
    logic [22:0] f;
    logic [4:0]  lz;
    logic [22:0] norm_f;
    logic [10:0] e64;
    logic [51:0] f64;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] v32, v16, v8, v4, v2, v1;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        hi16, hi8, hi4, hi2, hi1;
    begin
      s = f32[31];
      e = f32[30:23];
      f = f32[22:0];
      if (e == 8'hFF) begin
        if (f == 23'd0) begin
          f32_to_f64_exact = {s, 11'h7FF, 52'd0};
        end else begin
          // Preserve quiet/signaling NaN bit (bit 22 -> bit 51)
          f32_to_f64_exact = {s, 11'h7FF, f, 29'd0};
        end
      end else if (e == 8'd0) begin
        if (f == 23'd0) begin
          f32_to_f64_exact = {s, 63'd0};
        end else begin
          // Subnormal FP32 -> normal FP64 via single-pass fused 5-level LZC + left-shift
          v32    = {f, 9'd0};
          hi16   = |v32[31:16];
          v16    = hi16 ? v32 : {v32[15:0], 16'd0};
          hi8    = |v16[31:24];
          v8     = hi8  ? v16 : {v16[23:0],  8'd0};
          hi4    = |v8[31:28];
          v4     = hi4  ? v8  : {v8[27:0],   4'd0};
          hi2    = |v4[31:30];
          v2     = hi2  ? v4  : {v4[29:0],   2'd0};
          hi1    =  v2[31];
          v1     = hi1  ? v2  : {v2[30:0],   1'd0};
          lz     = {!hi16, !hi8, !hi4, !hi2, !hi1};
          norm_f = v1[30:8];
          e64    = 11'd896 - {6'd0, lz}; // 1023 - 126 - (lz + 1) = 896 - lz
          f64    = {norm_f, 29'd0};
          f32_to_f64_exact = {s, e64, f64};
        end
      end else begin
        e64 = {3'd0, e} + 11'd896; // e - 127 + 1023 = e + 896
        f64 = {f, 29'd0};
        f32_to_f64_exact = {s, e64, f64};
      end
    end
  endfunction

  // Byte-level 8-bit leading zero count
  function automatic logic [3:0] lzc8(input logic [7:0] b);
    logic [3:0] v4;
    logic [1:0] v2;
    logic       h4, h2;
    begin
      if (b == 8'd0) begin
        lzc8 = 4'd8;
      end else begin
        h4 = |b[7:4];
        v4 = h4 ? b[7:4] : b[3:0];
        h2 = |v4[3:2];
        v2 = h2 ? v4[3:2] : v4[1:0];
        lzc8 = {1'b0, !h4, !h2, !v2[1] & v2[0]};
      end
    end
  endfunction

  // Byte-level 8-bit trailing zero count
  function automatic logic [3:0] tzc8(input logic [7:0] b);
    logic [3:0] v4;
    logic [1:0] v2;
    logic       l4, l2;
    begin
      if (b == 8'd0) begin
        tzc8 = 4'd8;
      end else begin
        l4 = |b[3:0];
        v4 = l4 ? b[3:0] : b[7:4];
        l2 = |v4[1:0];
        v2 = l2 ? v4[1:0] : v4[3:2];
        tzc8 = {1'b0, !l4, !l2, !v2[0] & v2[1]};
      end
    end
  endfunction

  // Byte-level 8-bit popcount
  function automatic logic [3:0] popc8(input logic [7:0] b);
    logic [2:0] lo, hi;
    begin
      lo    = {2'd0, b[0]} + {2'd0, b[1]} + {2'd0, b[2]} + {2'd0, b[3]};
      hi    = {2'd0, b[4]} + {2'd0, b[5]} + {2'd0, b[6]} + {2'd0, b[7]};
      popc8 = {1'b0, lo} + {1'b0, hi};
    end
  endfunction

  // Byte-level bit reverse
  function automatic logic [7:0] brev8_byte(input logic [7:0] b);
    begin
      brev8_byte = {b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]};
    end
  endfunction

  // Rounding increment for RVV vxrm averaging shift-by-1:
  // v_lsb = bit 0 (shifted out), v_bit1 = bit 1 (new LSB)
  function automatic logic vxrm_avg_inc(input logic [1:0] vxrm,
                                        input logic       v_bit1,
                                        input logic       v_lsb);
    begin
      unique case (vxrm)
        2'd0: vxrm_avg_inc = v_lsb;                 // rnu
        2'd1: vxrm_avg_inc = v_lsb & v_bit1;        // rne
        2'd2: vxrm_avg_inc = 1'b0;                  // rdn
        2'd3: vxrm_avg_inc = (~v_bit1) & v_lsb;     // rod
      endcase
    end
  endfunction

  // Carry-save 3:2 compressor helpers for single-CPA SIMD multiply-accumulate (EX2)
  typedef struct packed { logic [31:0]  s; logic [31:0]  c; } csa32_t;
  typedef struct packed { logic [63:0]  s; logic [63:0]  c; } csa64_t;
  typedef struct packed { logic [127:0] s; logic [127:0] c; } csa128_t;

  function automatic csa32_t csa3_32(input logic [31:0] a, input logic [31:0] b, input logic [31:0] c);
    csa32_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[30:0] & b[30:0]) | (a[30:0] & c[30:0]) | (b[30:0] & c[30:0])), 1'b0};
      csa3_32 = r;
    end
  endfunction

  function automatic csa64_t csa3_64(input logic [63:0] a, input logic [63:0] b, input logic [63:0] c);
    csa64_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[62:0] & b[62:0]) | (a[62:0] & c[62:0]) | (b[62:0] & c[62:0])), 1'b0};
      csa3_64 = r;
    end
  endfunction

  function automatic csa128_t csa3_128(input logic [127:0] a, input logic [127:0] b, input logic [127:0] c);
    csa128_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[126:0] & b[126:0]) | (a[126:0] & c[126:0]) | (b[126:0] & c[126:0])), 1'b0};
      csa3_128 = r;
    end
  endfunction

  // Shared 128-bit segmented adder/subtractor/cmp/minmax/sat/avg/abs/neg
  typedef struct packed {
    logic [127:0] data;
    logic [15:0]  mask;
    logic         sat;
  } seg_alu_res_t;

  function automatic seg_alu_res_t exec_seg_alu128(
      input logic [127:0] vs2,
      input logic [127:0] vs1,
      input logic [127:0] alu_a,
      input logic [127:0] alu_b_eff,
      input logic [5:0]   op,
      input logic [2:0]   sew_oh,
      input logic [2:0]   sew_lnk,
      input logic [1:0]   vxrm,
      input logic         is_wasm,
      input logic         is_sub,
      input logic         is_signed,
      input logic         is_cmp,
      input logic         is_minmax,
      input logic         is_min,
      input logic         is_sat,
      input logic         is_avg,
      input logic         is_abs,
      input logic         is_saddu,
      input logic         is_ssubu
  );
    seg_alu_res_t res;
    logic [127:0] sum_v;
    logic [15:0]  b_carry, b_zero;
    logic [15:0]  e_sign_s, e_take_a, e_hit, e_top;
    logic [15:0]  e_sat_hit;
    logic [127:0] avg_v, sat_v, mm_v, cmp_lane_v;
    logic [15:0]  cmp_bits;
    logic [7:0]   lnk;
    logic [3:0]   b_eb [16];
    logic [15:0]  b_is_msb;
    begin
      res = '0;

      // Byte-link mask shared across segmented adder, byte-MSB extraction & segmented avg unit
      lnk[0] = 1'b0;
      lnk[1] = sew_lnk[0];
      lnk[2] = sew_lnk[1];
      lnk[3] = sew_lnk[0];
      lnk[4] = sew_lnk[2];
      lnk[5] = sew_lnk[0];
      lnk[6] = sew_lnk[1];
      lnk[7] = sew_lnk[0];

      // Parallel 16x8-bit Carry-Select + 3-Level Kogge-Stone Segmented Prefix Adder
      // Consumes EX0 pre-swapped `alu_a` and pre-inverted `alu_b_eff` directly from FFs!
      sum_v   = 128'd0;
      b_carry = 16'd0;
      b_zero  = 16'd0;
      begin : seg_ks_adder
        logic [7:0] s0_b [16], s1_b [16];
        logic [15:0] g_b, p_b, z0_b, z1_b;
        for (int b = 0; b < 16; b++) begin
          logic [7:0] ab, bb_eff;
          logic [8:0] add0, add1;
          ab      = alu_a[b*8 +: 8];
          bb_eff  = alu_b_eff[b*8 +: 8];
          add0    = {1'b0, ab} + {1'b0, bb_eff};
          add1    = {1'b0, ab} + {1'b0, bb_eff} + 9'd1;
          s0_b[b] = add0[7:0];
          s1_b[b] = add1[7:0];
          g_b[b]  = add0[8];
          p_b[b]  = add1[8];
          z0_b[b] = (add0[7:0] == 8'd0);
          z1_b[b] = (add1[7:0] == 8'd0);
        end
        for (int h = 0; h < 2; h++) begin
          logic [7:0] g0, p0, g1, p1, g2, p2, g3;
          for (int i = 0; i < 8; i++) begin
            g0[i] = lnk[i] ? g_b[h*8 + i] : (is_sub ? p_b[h*8 + i] : g_b[h*8 + i]);
            p0[i] = lnk[i] ? p_b[h*8 + i] : 1'b0;
          end
          for (int i = 0; i < 8; i++) begin
            g1[i] = (i >= 1) ? (g0[i] | (p0[i] & g0[i - 1])) : g0[i];
            p1[i] = (i >= 1) ? (p0[i] & p0[i - 1])           : p0[i];
          end
          for (int i = 0; i < 8; i++) begin
            g2[i] = (i >= 2) ? (g1[i] | (p1[i] & g1[i - 2])) : g1[i];
            p2[i] = (i >= 2) ? (p1[i] & p1[i - 2])           : p1[i];
          end
          for (int i = 0; i < 8; i++) begin
            g3[i] = (i >= 4) ? (g2[i] | (p2[i] & g2[i - 4])) : g2[i];
          end
          for (int i = 0; i < 8; i++) begin
            logic cin_i;
            cin_i = lnk[i] ? g3[i - 1] : is_sub;
            sum_v[(h*8 + i)*8 +: 8] = cin_i ? s1_b[h*8 + i] : s0_b[h*8 + i];
            b_carry[h*8 + i]        = g3[i];
            b_zero[h*8 + i]         = cin_i ? z1_b[h*8 + i] : z0_b[h*8 + i];
          end
        end
      end

      // Extract per-element flags (packed into indices 0..15 / 0..7 / 0..3 / 0..1)
      e_sign_s  = 16'd0;
      e_take_a  = 16'd0;
      e_hit     = 16'd0;
      e_top     = 16'd0;
      e_sat_hit = 16'd0;
      cmp_bits  = 16'd0;

      for (int e = 0; e < 16; e++) begin
        logic c_o, sa, sb_eff, ss, eq_e, ltu_e, lts_e, lt_e, ovf_e, cmp_e;
        if (sew_oh[0]) begin
          c_o    = b_carry[e];
          sa     = alu_a[e*8 + 7];
          sb_eff = alu_b_eff[e*8 + 7];
          ss     = sum_v[e*8 + 7];
          eq_e   = b_zero[e];
        end else if (sew_oh[1]) begin
          int idx2;
          idx2   = (e < 8) ? e : 0;
          c_o    = b_carry[idx2*2 + 1];
          sa     = alu_a[idx2*16 + 15];
          sb_eff = alu_b_eff[idx2*16 + 15];
          ss     = sum_v[idx2*16 + 15];
          eq_e   = b_zero[idx2*2] & b_zero[idx2*2 + 1];
        end else if (sew_oh[2]) begin
          int idx4;
          idx4   = (e < 4) ? e : 0;
          c_o    = b_carry[idx4*4 + 3];
          sa     = alu_a[idx4*32 + 31];
          sb_eff = alu_b_eff[idx4*32 + 31];
          ss     = sum_v[idx4*32 + 31];
          eq_e   = &b_zero[idx4*4 +: 4];
        end else begin
          int idx8;
          idx8   = (e < 2) ? e : 0;
          c_o    = b_carry[idx8*8 + 7];
          sa     = alu_a[idx8*64 + 63];
          sb_eff = alu_b_eff[idx8*64 + 63];
          ss     = sum_v[idx8*64 + 63];
          eq_e   = &b_zero[idx8*8 +: 8];
        end
        // Unified overflow for both add (b_eff=b) and sub (b_eff=~b): ~(sa ^ b_eff) & (sa ^ ss)
        ovf_e       = (~(sa ^ sb_eff)) & (sa ^ ss);
        ltu_e       = ~c_o;        // for a - b: borrow iff cout == 0
        lts_e       = ss ^ ovf_e;  // exact signed (a < b)
        lt_e        = is_signed ? lts_e : ltu_e;
        e_sign_s[e] = ss;
        e_take_a[e] = is_min ? lt_e : ~lt_e;
        e_hit[e]    = is_saddu ? c_o : (is_ssubu ? ltu_e : ovf_e);
        e_top[e]    = is_signed ? lts_e : (is_sub ? ltu_e : c_o);

        unique case (op)
          VOP_MSEQ:  cmp_e = eq_e;
          VOP_MSNE:  cmp_e = ~eq_e;
          VOP_MSLTU: cmp_e = ltu_e;
          VOP_MSLT:  cmp_e = lts_e;
          VOP_MSLEU: cmp_e = ltu_e | eq_e;
          VOP_MSLE:  cmp_e = lts_e | eq_e;
          VOP_MSGTU: cmp_e = ~(ltu_e | eq_e);
          default:   cmp_e = ~(lts_e | eq_e);
        endcase
        cmp_bits[e] = cmp_e;
      end

      // Factored per-byte assembly using complementary sew_lnk (splits sew_oh[0] FO 310 -> <=110!)
      mm_v       = 128'd0;
      cmp_lane_v = 128'd0;
      sat_v      = sum_v;
      avg_v      = 128'd0;
      b_is_msb   = 16'd0;

      begin : alu_byte_assemble
        logic [15:0] b_pick_s, b_pick_a, b_cmp, b_sat_sgn;
        logic [1:0]  b_sat_m [16];

        for (int b = 0; b < 16; b++) begin
          logic [3:0] eb;
          logic is_msb_b, sign_a_b, hit_b;
          is_msb_b = ((b & 7) == 7) ? 1'b1 : !lnk[(b + 1) & 7];
          if (!sew_lnk[0]) begin
            eb       = 4'(b);
            sign_a_b = vs2[b*8 + 7];
          end else if (!sew_lnk[1]) begin
            eb       = 4'(b >> 1);
            sign_a_b = vs2[(b >> 1)*16 + 15];
          end else if (!sew_lnk[2]) begin
            eb       = 4'(b >> 2);
            sign_a_b = vs2[(b >> 2)*32 + 31];
          end else begin
            eb       = 4'(b >> 3);
            sign_a_b = vs2[(b >> 3)*64 + 63];
          end
          b_eb[b]     = eb;
          b_is_msb[b] = is_msb_b;

          b_pick_s[b]  = is_abs && sign_a_b;
          b_pick_a[b]  = is_abs ? 1'b1 : e_take_a[eb];
          b_cmp[b]     = cmp_bits[eb];
          b_sat_sgn[b] = e_sign_s[eb];
          hit_b        = e_hit[eb];

          if (is_saddu) begin
            b_sat_m[b] = hit_b ? 2'b10 : 2'b00;
          end else if (is_ssubu) begin
            b_sat_m[b] = hit_b ? 2'b01 : 2'b00;
          end else begin
            if (!hit_b)        b_sat_m[b] = 2'b00;
            else if (is_msb_b) b_sat_m[b] = 2'b11;
            else               b_sat_m[b] = e_sign_s[eb] ? 2'b10 : 2'b01;
          end
          e_sat_hit[b] = is_msb_b && hit_b;
        end

        for (int b = 0; b < 16; b++) begin
          logic [7:0] sb_v;
          sb_v = sum_v[b*8 +: 8];
          mm_v[b*8 +: 8]       = b_pick_s[b] ? sb_v
                                             : (b_pick_a[b] ? vs2[b*8 +: 8] : vs1[b*8 +: 8]);
          cmp_lane_v[b*8 +: 8] = {8{b_cmp[b]}};
          unique case (b_sat_m[b])
            2'b01:   sat_v[b*8 +: 8] = 8'h00;
            2'b10:   sat_v[b*8 +: 8] = 8'hFF;
            2'b11:   sat_v[b*8 +: 8] = b_sat_sgn[b] ? 8'h7F : 8'h80;
            default: sat_v[b*8 +: 8] = sb_v;
          endcase
        end
      end

      // Single segmented 128-bit right-shift-by-1 + 3-level Kogge-Stone +1 incrementer for ALL 4 SEWs
      // (replaces 4x128b adders + 128b 4:1 mux -> drops ex0_alu_sew_oh_e[0] FO 590 -> <=160!)
      begin : seg_avg_unit
        logic [7:0] shr_b [16];
        for (int b = 0; b < 16; b++) begin
          logic msb_in;
          msb_in   = b_is_msb[b] ? e_top[b_eb[b]]
                                 : ((b < 15) ? sum_v[((b < 15) ? (b + 1) : 15)*8] : 1'b0);
          shr_b[b] = {msb_in, sum_v[b*8 + 1 +: 7]};
        end
        for (int h = 0; h < 2; h++) begin
          logic [7:0] inc_lsb, all1, ga0, pa0, ga1, pa1, ga2, pa2, ga3;
          for (int i = 0; i < 8; i++) begin
            inc_lsb[i] = vxrm_avg_inc(vxrm, sum_v[(h*8 + i)*8 + 1], sum_v[(h*8 + i)*8]);
            all1[i]    = &shr_b[h*8 + i];
            ga0[i]     = (!lnk[i]) & inc_lsb[i] & all1[i];
            pa0[i]     = lnk[i] & all1[i];
          end
          for (int i = 0; i < 8; i++) begin
            ga1[i] = (i >= 1) ? (ga0[i] | (pa0[i] & ga0[i - 1])) : ga0[i];
            pa1[i] = (i >= 1) ? (pa0[i] & pa0[i - 1])            : pa0[i];
          end
          for (int i = 0; i < 8; i++) begin
            ga2[i] = (i >= 2) ? (ga1[i] | (pa1[i] & ga1[i - 2])) : ga1[i];
            pa2[i] = (i >= 2) ? (pa1[i] & pa1[i - 2])            : pa1[i];
          end
          for (int i = 0; i < 8; i++) begin
            ga3[i] = (i >= 4) ? (ga2[i] | (pa2[i] & ga2[i - 4])) : ga2[i];
          end
          for (int i = 0; i < 8; i++) begin
            logic cin_a;
            cin_a = lnk[i] ? ((i > 0) ? ga3[(i > 0) ? (i - 1) : 0] : 1'b0) : inc_lsb[i];
            avg_v[(h*8 + i)*8 +: 8] = cin_a ? (shr_b[h*8 + i] + 8'd1) : shr_b[h*8 + i];
          end
        end
      end

      res.mask = cmp_bits;
      res.sat  = is_sat ? (|e_sat_hit) : 1'b0;
      if (is_cmp) begin
        res.data = is_wasm ? cmp_lane_v : {112'd0, cmp_bits};
      end else if (is_minmax || is_abs) begin
        res.data = mm_v;
      end else if (is_sat) begin
        res.data = sat_v;
      end else if (is_avg) begin
        res.data = avg_v;
      end else begin
        res.data = sum_v;
      end
      exec_seg_alu128 = res;
    end
  endfunction

  // Shared 6-stage segmented funnel right-shifter for ALL 5 shift/rotate ops
  // (`vsll`, `vsrl`, `vsra`, `vrol`, `vror`) across SEW = 8/16/32/64.
  function automatic logic [127:0] exec_seg_shift128(
      input logic [127:0] vs2,
      input logic [127:0] vs1,
      input logic [1:0]   sew_n,
      input logic         is_left,
      input logic         is_rot,
      input logic         is_arith
  );
    logic [127:0] r;
    begin
      r = 128'd0;

      if (sew_n == 2'b11) begin
        for (int e = 0; e < 16; e++) begin
          logic [7:0]  val, hi_pad, lo_pad;
          logic [2:0]  sh, eff_sh;
          logic [15:0] fun;
          val    = vs2[e*8 +: 8];
          sh     = vs1[e*8 +: 3];
          eff_sh = is_left ? (3'd0 - sh) : sh;
          if (is_left && !is_rot) begin
            hi_pad = val;
            lo_pad = 8'd0;
          end else begin
            hi_pad = is_rot ? val : (is_arith ? {8{val[7]}} : 8'd0);
            lo_pad = val;
          end
          fun         = {hi_pad, lo_pad};
          r[e*8 +: 8] = (sh == 3'd0) ? val : 8'(fun >> eff_sh);
        end
      end else if (sew_n == 2'b10) begin
        for (int e = 0; e < 8; e++) begin
          logic [15:0] val, hi_pad, lo_pad;
          logic [3:0]  sh, eff_sh;
          logic [31:0] fun;
          val    = vs2[e*16 +: 16];
          sh     = vs1[e*16 +: 4];
          eff_sh = is_left ? (4'd0 - sh) : sh;
          if (is_left && !is_rot) begin
            hi_pad = val;
            lo_pad = 16'd0;
          end else begin
            hi_pad = is_rot ? val : (is_arith ? {16{val[15]}} : 16'd0);
            lo_pad = val;
          end
          fun           = {hi_pad, lo_pad};
          r[e*16 +: 16] = (sh == 4'd0) ? val : 16'(fun >> eff_sh);
        end
      end else if (sew_n == 2'b01) begin
        for (int e = 0; e < 4; e++) begin
          logic [31:0] val, hi_pad, lo_pad;
          logic [4:0]  sh, eff_sh;
          logic [63:0] fun;
          val    = vs2[e*32 +: 32];
          sh     = vs1[e*32 +: 5];
          eff_sh = is_left ? (5'd0 - sh) : sh;
          if (is_left && !is_rot) begin
            hi_pad = val;
            lo_pad = 32'd0;
          end else begin
            hi_pad = is_rot ? val : (is_arith ? {32{val[31]}} : 32'd0);
            lo_pad = val;
          end
          fun           = {hi_pad, lo_pad};
          r[e*32 +: 32] = (sh == 5'd0) ? val : 32'(fun >> eff_sh);
        end
      end else begin
        for (int e = 0; e < 2; e++) begin
          logic [63:0]  val, hi_pad, lo_pad;
          logic [5:0]   sh, eff_sh;
          logic [127:0] fun;
          val    = vs2[e*64 +: 64];
          sh     = vs1[e*64 +: 6];
          eff_sh = is_left ? (6'd0 - sh) : sh;
          if (is_left && !is_rot) begin
            hi_pad = val;
            lo_pad = 64'd0;
          end else begin
            hi_pad = is_rot ? val : (is_arith ? {64{val[63]}} : 64'd0);
            lo_pad = val;
          end
          fun           = {hi_pad, lo_pad};
          r[e*64 +: 64] = (sh == 6'd0) ? val : 64'(fun >> eff_sh);
        end
      end
      exec_seg_shift128 = r;
    end
  endfunction

  // Zvbb unary bit-manipulation (`vbrev`, `vbrev8`, `vrev8`, `vclz`, `vctz`, `vcpop`)
  // Shared 3-stage byte-reverse butterfly + op-first count select cuts sew_oh_n FO 577 -> <=100!
  function automatic logic [127:0] exec_zvbb128(
      input logic [127:0] vs2,
      input logic [5:0]   op,
      input logic [2:0]   sew_oh_n,
      input logic [2:0]   zvbb_lnk
  );
    logic [127:0] brev8_v, rev_in, s1_v, s2_v, rev_out, cnt_v;
    logic [3:0]   blz [16];
    logic [3:0]   btz [16];
    logic [3:0]   bpc [16];
    logic [3:0]   c8  [16];
    logic [4:0]   c16 [8];
    logic [5:0]   c32 [4];
    logic [6:0]   c64 [2];
    logic         is_clz, is_ctz;
    begin
      brev8_v = 128'd0;
      s1_v    = 128'd0;
      s2_v    = 128'd0;
      rev_out = 128'd0;
      cnt_v   = 128'd0;
      is_clz  = (op == VOP_CLZ);
      is_ctz  = (op == VOP_CTZ);

      for (int b = 0; b < 16; b++) begin
        brev8_v[b*8 +: 8] = brev8_byte(vs2[b*8 +: 8]);
        blz[b]            = lzc8(vs2[b*8 +: 8]);
        btz[b]            = tzc8(vs2[b*8 +: 8]);
        bpc[b]            = popc8(vs2[b*8 +: 8]);
        c8[b]             = is_clz ? blz[b] : (is_ctz ? btz[b] : bpc[b]);
      end

      // Shared 3-stage butterfly byte-reverse for BOTH vrev8 and vbrev
      rev_in = (op == VOP_BREV) ? brev8_v : vs2;
      for (int b = 0; b < 16; b++) begin
        s1_v[b*8 +: 8] = zvbb_lnk[0] ? rev_in[(b ^ 1)*8 +: 8] : rev_in[b*8 +: 8];
      end
      for (int b = 0; b < 16; b++) begin
        s2_v[b*8 +: 8] = zvbb_lnk[1] ? s1_v[(b ^ 2)*8 +: 8] : s1_v[b*8 +: 8];
      end
      for (int b = 0; b < 16; b++) begin
        rev_out[b*8 +: 8] = zvbb_lnk[2] ? s2_v[(b ^ 4)*8 +: 8] : s2_v[b*8 +: 8];
      end

      for (int e = 0; e < 8; e++) begin
        logic [4:0] lz16, tz16, pc16;
        lz16   = (blz[e*2+1] == 4'd8) ? (5'd8 + {1'b0, blz[e*2]}) : {1'b0, blz[e*2+1]};
        tz16   = (btz[e*2]   == 4'd8) ? (5'd8 + {1'b0, btz[e*2+1]}) : {1'b0, btz[e*2]};
        pc16   = {1'b0, bpc[e*2]} + {1'b0, bpc[e*2+1]};
        c16[e] = is_clz ? lz16 : (is_ctz ? tz16 : pc16);
      end
      for (int e = 0; e < 4; e++) begin
        logic [4:0] lz_hi, lz_lo, tz_lo, tz_hi, pc_lo, pc_hi;
        logic [5:0] lz32, tz32, pc32;
        lz_hi  = (blz[e*4+3] == 4'd8) ? (5'd8 + {1'b0, blz[e*4+2]}) : {1'b0, blz[e*4+3]};
        lz_lo  = (blz[e*4+1] == 4'd8) ? (5'd8 + {1'b0, blz[e*4+0]}) : {1'b0, blz[e*4+1]};
        lz32   = (lz_hi == 5'd16) ? (6'd16 + {1'b0, lz_lo}) : {1'b0, lz_hi};
        tz_lo  = (btz[e*4+0] == 4'd8) ? (5'd8 + {1'b0, btz[e*4+1]}) : {1'b0, btz[e*4+0]};
        tz_hi  = (btz[e*4+2] == 4'd8) ? (5'd8 + {1'b0, btz[e*4+3]}) : {1'b0, btz[e*4+2]};
        tz32   = (tz_lo == 5'd16) ? (6'd16 + {1'b0, tz_hi}) : {1'b0, tz_lo};
        pc_lo  = {1'b0, bpc[e*4+0]} + {1'b0, bpc[e*4+1]};
        pc_hi  = {1'b0, bpc[e*4+2]} + {1'b0, bpc[e*4+3]};
        pc32   = {1'b0, pc_lo} + {1'b0, pc_hi};
        c32[e] = is_clz ? lz32 : (is_ctz ? tz32 : pc32);
      end
      for (int e = 0; e < 2; e++) begin
        logic [4:0] lz3, lz2, lz1, lz0, tz0, tz1, tz2, tz3, pc0, pc1, pc2, pc3;
        logic [5:0] lz_hi, lz_lo, tz_lo, tz_hi, pc_lo, pc_hi;
        logic [6:0] lz64, tz64, pc64;
        lz3    = (blz[e*8+7] == 4'd8) ? (5'd8 + {1'b0, blz[e*8+6]}) : {1'b0, blz[e*8+7]};
        lz2    = (blz[e*8+5] == 4'd8) ? (5'd8 + {1'b0, blz[e*8+4]}) : {1'b0, blz[e*8+5]};
        lz1    = (blz[e*8+3] == 4'd8) ? (5'd8 + {1'b0, blz[e*8+2]}) : {1'b0, blz[e*8+3]};
        lz0    = (blz[e*8+1] == 4'd8) ? (5'd8 + {1'b0, blz[e*8+0]}) : {1'b0, blz[e*8+1]};
        lz_hi  = (lz3 == 5'd16) ? (6'd16 + {1'b0, lz2}) : {1'b0, lz3};
        lz_lo  = (lz1 == 5'd16) ? (6'd16 + {1'b0, lz0}) : {1'b0, lz1};
        lz64   = (lz_hi == 6'd32) ? (7'd32 + {1'b0, lz_lo}) : {1'b0, lz_hi};

        tz0    = (btz[e*8+0] == 4'd8) ? (5'd8 + {1'b0, btz[e*8+1]}) : {1'b0, btz[e*8+0]};
        tz1    = (btz[e*8+2] == 4'd8) ? (5'd8 + {1'b0, btz[e*8+3]}) : {1'b0, btz[e*8+2]};
        tz2    = (btz[e*8+4] == 4'd8) ? (5'd8 + {1'b0, btz[e*8+5]}) : {1'b0, btz[e*8+4]};
        tz3    = (btz[e*8+6] == 4'd8) ? (5'd8 + {1'b0, btz[e*8+7]}) : {1'b0, btz[e*8+6]};
        tz_lo  = (tz0 == 5'd16) ? (6'd16 + {1'b0, tz1}) : {1'b0, tz0};
        tz_hi  = (tz2 == 5'd16) ? (6'd16 + {1'b0, tz3}) : {1'b0, tz2};
        tz64   = (tz_lo == 6'd32) ? (7'd32 + {1'b0, tz_hi}) : {1'b0, tz_lo};

        pc0    = {1'b0, bpc[e*8+0]} + {1'b0, bpc[e*8+1]};
        pc1    = {1'b0, bpc[e*8+2]} + {1'b0, bpc[e*8+3]};
        pc2    = {1'b0, bpc[e*8+4]} + {1'b0, bpc[e*8+5]};
        pc3    = {1'b0, bpc[e*8+6]} + {1'b0, bpc[e*8+7]};
        pc_lo  = {1'b0, pc0} + {1'b0, pc1};
        pc_hi  = {1'b0, pc2} + {1'b0, pc3};
        pc64   = {1'b0, pc_lo} + {1'b0, pc_hi};
        c64[e] = is_clz ? lz64 : (is_ctz ? tz64 : pc64);
      end

      if (!sew_oh_n[0]) begin
        for (int e = 0; e < 16; e++) cnt_v[e*8 +: 8]   = {4'd0, c8[e]};
      end else if (!sew_oh_n[1]) begin
        for (int e = 0; e < 8; e++)  cnt_v[e*16 +: 16] = {11'd0, c16[e]};
      end else if (!sew_oh_n[2]) begin
        for (int e = 0; e < 4; e++)  cnt_v[e*32 +: 32] = {26'd0, c32[e]};
      end else begin
        for (int e = 0; e < 2; e++)  cnt_v[e*64 +: 64] = {57'd0, c64[e]};
      end

      unique case (op)
        VOP_BREV,
        VOP_REV8:  exec_zvbb128 = rev_out;
        VOP_BREV8: exec_zvbb128 = brev8_v;
        default:   exec_zvbb128 = cnt_v;
      endcase
    end
  endfunction

  // Wasm i8x16.swizzle and i8x16.shuffle (16-lane byte crossbar)
  function automatic logic [127:0] exec_swizzle_shuffle128(
      input logic [127:0] vs2,
      input logic [127:0] vs1,
      input logic [127:0] sel_vec,
      input logic         is_shuffle
  );
    logic [127:0] out_v;
    begin
      out_v = 128'd0;
      for (int i = 0; i < 16; i++) begin
        logic [7:0] idx_b;
        logic [3:0] b4;
        logic [7:0] byte_a, byte_b;
        idx_b  = is_shuffle ? sel_vec[i*8 +: 8] : vs1[i*8 +: 8];
        b4     = idx_b[3:0];
        byte_a = vs2[{b4, 3'b000} +: 8];
        byte_b = vs1[{b4, 3'b000} +: 8];
        if (is_shuffle) begin
          out_v[i*8 +: 8] = idx_b[4] ? byte_b : byte_a;
        end else begin
          out_v[i*8 +: 8] = (idx_b[7:4] == 4'd0) ? byte_a : 8'd0;
        end
      end
      exec_swizzle_shuffle128 = out_v;
    end
  endfunction

  // Apply RVV 1.0 vstart / vl / mask / vta / vma merge over a 128b result
  function automatic logic [127:0] apply_mask_tail128(
      input logic [127:0] new_val,
      input logic [127:0] old_val,
      input logic [15:0]  mask_bits,
      input logic         mask_en,
      input logic         vta,
      input logic         vma,
      input logic [7:0]   vl,
      input logic [6:0]   vstart,
      input logic [6:0]   elem_base,
      input logic [1:0]   sew_c,
      input logic         is_wasm
  );
    logic [127:0] out_v;
    begin
      if (is_wasm) begin
        apply_mask_tail128 = new_val;
      end else begin
        out_v = old_val;
        if (sew_c == 2'd0) begin
          for (int e = 0; e < 16; e++) begin
            logic [7:0] idx;
            idx = {1'b0, elem_base} + 8'(e);
            if (idx < {1'b0, vstart}) begin
              out_v[e*8 +: 8] = old_val[e*8 +: 8];
            end else if (idx >= vl) begin
              out_v[e*8 +: 8] = vta ? 8'hFF : old_val[e*8 +: 8];
            end else if (mask_en && !mask_bits[e]) begin
              out_v[e*8 +: 8] = vma ? 8'hFF : old_val[e*8 +: 8];
            end else begin
              out_v[e*8 +: 8] = new_val[e*8 +: 8];
            end
          end
        end else if (sew_c == 2'd1) begin
          for (int e = 0; e < 8; e++) begin
            logic [7:0] idx;
            idx = {1'b0, elem_base} + 8'(e);
            if (idx < {1'b0, vstart}) begin
              out_v[e*16 +: 16] = old_val[e*16 +: 16];
            end else if (idx >= vl) begin
              out_v[e*16 +: 16] = vta ? 16'hFFFF : old_val[e*16 +: 16];
            end else if (mask_en && !mask_bits[e]) begin
              out_v[e*16 +: 16] = vma ? 16'hFFFF : old_val[e*16 +: 16];
            end else begin
              out_v[e*16 +: 16] = new_val[e*16 +: 16];
            end
          end
        end else if (sew_c == 2'd2) begin
          for (int e = 0; e < 4; e++) begin
            logic [7:0] idx;
            idx = {1'b0, elem_base} + 8'(e);
            if (idx < {1'b0, vstart}) begin
              out_v[e*32 +: 32] = old_val[e*32 +: 32];
            end else if (idx >= vl) begin
              out_v[e*32 +: 32] = vta ? 32'hFFFF_FFFF : old_val[e*32 +: 32];
            end else if (mask_en && !mask_bits[e]) begin
              out_v[e*32 +: 32] = vma ? 32'hFFFF_FFFF : old_val[e*32 +: 32];
            end else begin
              out_v[e*32 +: 32] = new_val[e*32 +: 32];
            end
          end
        end else begin
          for (int e = 0; e < 2; e++) begin
            logic [7:0] idx;
            idx = {1'b0, elem_base} + 8'(e);
            if (idx < {1'b0, vstart}) begin
              out_v[e*64 +: 64] = old_val[e*64 +: 64];
            end else if (idx >= vl) begin
              out_v[e*64 +: 64] = vta ? 64'hFFFF_FFFF_FFFF_FFFF : old_val[e*64 +: 64];
            end else if (mask_en && !mask_bits[e]) begin
              out_v[e*64 +: 64] = vma ? 64'hFFFF_FFFF_FFFF_FFFF : old_val[e*64 +: 64];
            end else begin
              out_v[e*64 +: 64] = new_val[e*64 +: 64];
            end
          end
        end
        apply_mask_tail128 = out_v;
      end
    end
  endfunction

  // Mask destination merge (RVV compare mask output bits, per 128b lane)
  function automatic logic [15:0] apply_mask_dest16(
      input logic [15:0] new_m,
      input logic [15:0] old_m,
      input logic [15:0] v0_m,
      input logic        mask_en,
      input logic        vta,
      input logic        vma,
      input logic [7:0]  vl,
      input logic [6:0]  vstart,
      input logic [6:0]  elem_base,
      input logic [1:0]  sew_c
  );
    logic [15:0] out_m;
    logic [4:0]  nelem;
    begin
      out_m = old_m;
      unique case (sew_c)
        2'd0: nelem = 5'd16;
        2'd1: nelem = 5'd8;
        2'd2: nelem = 5'd4;
        2'd3: nelem = 5'd2;
      endcase
      for (int e = 0; e < 16; e++) begin
        if (5'(e) < nelem) begin
          logic [7:0] idx;
          idx = {1'b0, elem_base} + 8'(e);
          if (idx < {1'b0, vstart}) begin
            out_m[e] = old_m[e];
          end else if (idx >= vl) begin
            out_m[e] = vta ? 1'b1 : old_m[e];
          end else if (mask_en && !v0_m[e]) begin
            out_m[e] = vma ? 1'b1 : old_m[e];
          end else begin
            out_m[e] = new_m[e];
          end
        end
      end
      apply_mask_dest16 = out_m;
    end
  endfunction

  // Helper: check if an integer op uses the 2-stage SIMD multiplier/MAC array
  function automatic logic is_int_mul_op(input logic [5:0] op);
    begin
      is_int_mul_op = ((op >= VOP_MUL) && (op <= VOP_NMSUB)) || (op == VOP_DOT_I16S);
    end
  endfunction

  // Helper: check if an integer op is a compare
  function automatic logic is_int_cmp_op(input logic [5:0] op);
    begin
      is_int_cmp_op = (op >= VOP_MSEQ) && (op <= VOP_MSGT);
    end
  endfunction

  // Helper: check if an op needs vd_old as a 3rd source operand (beyond tail/mask)
  function automatic logic op_needs_vd_src(input logic       is_fp,
                                           input logic [5:0] op);
    begin
      if (is_fp) begin
        op_needs_vd_src = ((op >= VFOP_MACC) && (op <= VFOP_WFMACCBF16)) ||
                          ((op >= VFOP_WFMACC) && (op <= VFOP_WFNMSAC));
      end else begin
        op_needs_vd_src = ((op >= VOP_MACC) && (op <= VOP_NMSUB)) ||
                          (op == VOP_BITSELECT) || (op == VOP_SHUFFLE);
      end
    end
  endfunction

  // Helper: FP beat count per 128-bit lane (1, 2, or 4 beats)
  function automatic logic [1:0] fp_beats_minus1(input logic [5:0] op,
                                                 input logic [1:0] fp_fmt,
                                                 input logic [1:0] sew_c);
    begin
      if ((op == VFOP_ABS) || (op == VFOP_NEG)) begin
        fp_beats_minus1 = 2'd0; // handled in single cycle via fast path
      end else if (op == VFOP_WFMACCBF16) begin
        fp_beats_minus1 = 2'd1; // 4 widening FP32 elems -> 2 beats x 2 FPUs
      end else if ((op == VFOP_WFADD) || (op == VFOP_WFSUB) || (op == VFOP_WFMUL) ||
                   ((op >= VFOP_WFMACC) && (op <= VFOP_WFNMSAC))) begin
        fp_beats_minus1 = 2'd0; // 2 widening FP64 elems -> 1 beat x 2 FPUs
      end else if (op == VFOP_WCVT_FF) begin
        fp_beats_minus1 = (sew_c == 2'd1) ? 2'd1 : 2'd0; // f16/bf16->f32 (4 elems=2 beats); f32->f64 (2 elems=1 beat)
      end else if ((op == VFOP_NCVT_FF) || (op == VFOP_NCVT_ROD)) begin
        fp_beats_minus1 = (sew_c == 2'd1) ? 2'd1 : 2'd0; // 4 f32->f16/bf16 (2 beats); 2 f64->f32 (1 beat)
      end else begin
        unique case (fp_fmt)
          FP_FMT_D: fp_beats_minus1 = 2'd0; // 2 elems -> 1 beat
          FP_FMT_S: fp_beats_minus1 = 2'd1; // 4 elems -> 2 beats
          default:  fp_beats_minus1 = 2'd3; // 8 elems (FP16 / BF16) -> 4 beats
        endcase
      end
    end
  endfunction

  // Helper: map VFOP_* to mosaic_pkg::fp_op_e + operand routing controls
  typedef struct packed {
    mosaic_pkg::fp_op_e fpu_op;
    logic [1:0]         fpu_fmt_ext;
    logic               fpu_fmt_ext_en;
    logic               fpu_fmt_s;      // legacy 1=S, 0=D
    logic               swap_ab;        // 1: a=vs2, b=vs1 (default a=vs1, b=vs2)
    logic               is_fma_acc;     // 1: a=vs1, b=vs2, c=vd_old (macc/nmacc/msac/nmsac)
    logic               is_fma_madd;    // 1: a=vs1, b=vd_old, c=vs2 (madd/nmadd/msub/nmsub)
    logic               is_unary_vs2;   // 1: a=vs2, b=0
    logic               is_cmp;
    logic               cmp_inv;
    logic               iw;
    logic               is_sgn;
    logic               force_rtz;
    logic               is_bf16_wma;
    logic               is_wide32_64;
    logic               is_narrow;
    logic               is_widen_cvt;
  } fp_dec_t;

  function automatic fp_dec_t decode_fp_op(input logic [5:0] op,
                                           input logic [1:0] fp_fmt,
                                           input logic [1:0] sew_c);
    fp_dec_t d;
    begin
      d                = '0;
      d.fpu_op         = mosaic_pkg::FP_ADD;
      d.fpu_fmt_ext    = fp_fmt;
      d.fpu_fmt_ext_en = (fp_fmt == FP_FMT_H) || (fp_fmt == FP_FMT_BF16);
      d.fpu_fmt_s      = (fp_fmt == FP_FMT_S);
      d.iw             = (sew_c == 2'd3);

      case (op)
        VFOP_ADD:  begin d.fpu_op = mosaic_pkg::FP_ADD; d.swap_ab = 1'b1; end
        VFOP_SUB:  begin d.fpu_op = mosaic_pkg::FP_SUB; d.swap_ab = 1'b1; end
        VFOP_RSUB: begin d.fpu_op = mosaic_pkg::FP_SUB; d.swap_ab = 1'b0; end
        VFOP_MUL:  begin d.fpu_op = mosaic_pkg::FP_MUL; d.swap_ab = 1'b1; end
        VFOP_DIV:  begin d.fpu_op = mosaic_pkg::FP_DIV; d.swap_ab = 1'b1; end
        VFOP_RDIV: begin d.fpu_op = mosaic_pkg::FP_DIV; d.swap_ab = 1'b0; end
        VFOP_SQRT: begin d.fpu_op = mosaic_pkg::FP_SQRT; d.is_unary_vs2 = 1'b1; end
        VFOP_MIN:  begin d.fpu_op = mosaic_pkg::FP_MIN; d.swap_ab = 1'b1; end
        VFOP_MAX:  begin d.fpu_op = mosaic_pkg::FP_MAX; d.swap_ab = 1'b1; end
        VFOP_SGNJ:  begin d.fpu_op = mosaic_pkg::FP_SGNJ;  d.swap_ab = 1'b1; end
        VFOP_SGNJN: begin d.fpu_op = mosaic_pkg::FP_SGNJN; d.swap_ab = 1'b1; end
        VFOP_SGNJX: begin d.fpu_op = mosaic_pkg::FP_SGNJX; d.swap_ab = 1'b1; end
        VFOP_MFEQ:  begin d.fpu_op = mosaic_pkg::FP_CMP_EQ; d.swap_ab = 1'b1; d.is_cmp = 1'b1; end
        VFOP_MFNE:  begin d.fpu_op = mosaic_pkg::FP_CMP_EQ; d.swap_ab = 1'b1; d.is_cmp = 1'b1; d.cmp_inv = 1'b1; end
        VFOP_MFLT:  begin d.fpu_op = mosaic_pkg::FP_CMP_LT; d.swap_ab = 1'b1; d.is_cmp = 1'b1; end
        VFOP_MFLE:  begin d.fpu_op = mosaic_pkg::FP_CMP_LE; d.swap_ab = 1'b1; d.is_cmp = 1'b1; end
        VFOP_MFGT:  begin d.fpu_op = mosaic_pkg::FP_CMP_LT; d.swap_ab = 1'b0; d.is_cmp = 1'b1; end
        VFOP_MFGE:  begin d.fpu_op = mosaic_pkg::FP_CMP_LE; d.swap_ab = 1'b0; d.is_cmp = 1'b1; end
        VFOP_MACC:  begin d.fpu_op = mosaic_pkg::FP_MADD;  d.is_fma_acc = 1'b1; end
        VFOP_NMACC: begin d.fpu_op = mosaic_pkg::FP_NMADD; d.is_fma_acc = 1'b1; end
        VFOP_MSAC:  begin d.fpu_op = mosaic_pkg::FP_MSUB;  d.is_fma_acc = 1'b1; end
        VFOP_NMSAC: begin d.fpu_op = mosaic_pkg::FP_NMSUB; d.is_fma_acc = 1'b1; end
        VFOP_MADD:  begin d.fpu_op = mosaic_pkg::FP_MADD;  d.is_fma_madd = 1'b1; end
        VFOP_NMADD: begin d.fpu_op = mosaic_pkg::FP_NMADD; d.is_fma_madd = 1'b1; end
        VFOP_MSUB:  begin d.fpu_op = mosaic_pkg::FP_MSUB;  d.is_fma_madd = 1'b1; end
        VFOP_NMSUB: begin d.fpu_op = mosaic_pkg::FP_NMSUB; d.is_fma_madd = 1'b1; end
        VFOP_WFMACCBF16: begin
          // Zvfbfwma: widening BF16*BF16 + FP32 -> FP32 single rounding!
          d.fpu_op         = mosaic_pkg::FP_MADD;
          d.fpu_fmt_ext    = FP_FMT_S;
          d.fpu_fmt_ext_en = 1'b0;
          d.fpu_fmt_s      = 1'b1;
          d.is_fma_acc     = 1'b1;
          d.is_bf16_wma    = 1'b1;
        end
        VFOP_CVT_XU_F:   begin d.fpu_op = mosaic_pkg::FP_CVT_FI; d.is_unary_vs2 = 1'b1; d.is_sgn = 1'b0; end
        VFOP_CVT_X_F:    begin d.fpu_op = mosaic_pkg::FP_CVT_FI; d.is_unary_vs2 = 1'b1; d.is_sgn = 1'b1; end
        VFOP_CVT_F_XU:   begin d.fpu_op = mosaic_pkg::FP_CVT_IF; d.is_unary_vs2 = 1'b1; d.is_sgn = 1'b0; end
        VFOP_CVT_F_X:    begin d.fpu_op = mosaic_pkg::FP_CVT_IF; d.is_unary_vs2 = 1'b1; d.is_sgn = 1'b1; end
        VFOP_CVT_RTZ_XU: begin d.fpu_op = mosaic_pkg::FP_CVT_FI; d.is_unary_vs2 = 1'b1; d.is_sgn = 1'b0; d.force_rtz = 1'b1; end
        VFOP_CVT_RTZ_X:  begin d.fpu_op = mosaic_pkg::FP_CVT_FI; d.is_unary_vs2 = 1'b1; d.is_sgn = 1'b1; d.force_rtz = 1'b1; end
        VFOP_CLASS:      begin d.fpu_op = mosaic_pkg::FP_CLASS;  d.is_unary_vs2 = 1'b1; end
        VFOP_REC7:       begin d.fpu_op = mosaic_pkg::FP_REC7;   d.is_unary_vs2 = 1'b1; end
        VFOP_RSQRT7:     begin d.fpu_op = mosaic_pkg::FP_RSQRT7; d.is_unary_vs2 = 1'b1; end
        VFOP_WCVT_FF: begin
          d.is_unary_vs2 = 1'b1;
          d.is_widen_cvt = 1'b1;
          if (sew_c == 2'd1) begin
            // SEW=16 -> SEW=32: FP16->FP32 (FP_CVT_S_H) or BF16->FP32 (FP_CVT_SF w/ ext=BF16)
            if (fp_fmt == FP_FMT_BF16) begin
              d.fpu_op         = mosaic_pkg::FP_CVT_SF;
              d.fpu_fmt_ext    = FP_FMT_BF16;
              d.fpu_fmt_ext_en = 1'b1;
              d.fpu_fmt_s      = 1'b1;
            end else begin
              d.fpu_op         = mosaic_pkg::FP_CVT_S_H;
              d.fpu_fmt_ext    = FP_FMT_S;
              d.fpu_fmt_ext_en = 1'b0;
              d.fpu_fmt_s      = 1'b1;
            end
          end else begin
            // SEW=32 -> SEW=64: FP32->FP64
            d.fpu_op         = mosaic_pkg::FP_CVT_SF;
            d.fpu_fmt_ext    = FP_FMT_D;
            d.fpu_fmt_ext_en = 1'b0;
            d.fpu_fmt_s      = 1'b0;
          end
        end
        VFOP_NCVT_FF: begin
          d.is_unary_vs2 = 1'b1;
          d.is_narrow    = 1'b1;
          if (sew_c == 2'd1) begin
            // SEW=32 -> SEW=16: FP32->FP16 (FP_CVT_H_S) or FP32->BF16 (FP_CVT_FS w/ ext=BF16)
            if (fp_fmt == FP_FMT_BF16) begin
              d.fpu_op         = mosaic_pkg::FP_CVT_FS;
              d.fpu_fmt_ext    = FP_FMT_BF16;
              d.fpu_fmt_ext_en = 1'b1;
              d.fpu_fmt_s      = 1'b1;
            end else begin
              d.fpu_op         = mosaic_pkg::FP_CVT_H_S;
              d.fpu_fmt_ext    = FP_FMT_H;
              d.fpu_fmt_ext_en = 1'b0;
              d.fpu_fmt_s      = 1'b1;
            end
          end else begin
            // SEW=64 -> SEW=32: FP64->FP32
            d.fpu_op         = mosaic_pkg::FP_CVT_FS;
            d.fpu_fmt_ext    = FP_FMT_S;
            d.fpu_fmt_ext_en = 1'b0;
            d.fpu_fmt_s      = 1'b1;
          end
        end
        VFOP_NCVT_ROD: begin
          d.is_unary_vs2   = 1'b1;
          d.is_narrow      = 1'b1;
          d.fpu_op         = mosaic_pkg::FP_CVT_F_F_ROD;
          d.fpu_fmt_ext    = FP_FMT_S;
          d.fpu_fmt_ext_en = 1'b0;
          d.fpu_fmt_s      = 1'b1;
        end
        VFOP_WFADD:   begin d.fpu_op = mosaic_pkg::FP_ADD;   d.fpu_fmt_ext = FP_FMT_D; d.fpu_fmt_ext_en = 1'b0; d.fpu_fmt_s = 1'b0; d.swap_ab = 1'b1; d.is_wide32_64 = 1'b1; end
        VFOP_WFSUB:   begin d.fpu_op = mosaic_pkg::FP_SUB;   d.fpu_fmt_ext = FP_FMT_D; d.fpu_fmt_ext_en = 1'b0; d.fpu_fmt_s = 1'b0; d.swap_ab = 1'b1; d.is_wide32_64 = 1'b1; end
        VFOP_WFMUL:   begin d.fpu_op = mosaic_pkg::FP_MUL;   d.fpu_fmt_ext = FP_FMT_D; d.fpu_fmt_ext_en = 1'b0; d.fpu_fmt_s = 1'b0; d.swap_ab = 1'b1; d.is_wide32_64 = 1'b1; end
        VFOP_WFMACC:  begin d.fpu_op = mosaic_pkg::FP_MADD;  d.fpu_fmt_ext = FP_FMT_D; d.fpu_fmt_ext_en = 1'b0; d.fpu_fmt_s = 1'b0; d.is_fma_acc = 1'b1; d.is_wide32_64 = 1'b1; end
        VFOP_WFNMACC: begin d.fpu_op = mosaic_pkg::FP_NMADD; d.fpu_fmt_ext = FP_FMT_D; d.fpu_fmt_ext_en = 1'b0; d.fpu_fmt_s = 1'b0; d.is_fma_acc = 1'b1; d.is_wide32_64 = 1'b1; end
        VFOP_WFMSAC:  begin d.fpu_op = mosaic_pkg::FP_MSUB;  d.fpu_fmt_ext = FP_FMT_D; d.fpu_fmt_ext_en = 1'b0; d.fpu_fmt_s = 1'b0; d.is_fma_acc = 1'b1; d.is_wide32_64 = 1'b1; end
        VFOP_WFNMSAC: begin d.fpu_op = mosaic_pkg::FP_NMSUB; d.fpu_fmt_ext = FP_FMT_D; d.fpu_fmt_ext_en = 1'b0; d.fpu_fmt_s = 1'b0; d.is_fma_acc = 1'b1; d.is_wide32_64 = 1'b1; end
        default:      begin d.fpu_op = mosaic_pkg::FP_ADD; end
      endcase
      decode_fp_op = d;
    end
  endfunction

  // ==========================================================================
  // 3. Optional Built-In Reset-Free 2R1W $mem_v2 VRF SRAM (`INTERNAL_VRF=1`)
  // ==========================================================================
  // Strictly 2R1W (RD=2, WR=1) synchronous-read unreset SRAM arrays:
  //   * VPU_LANES==1: 32 x 128b (4,096 bits = 0.5 KiB) single $mem_v2 macro
  //   * VPU_LANES==2: even/odd banked 2 x 16 x 128b (2 x 2,048 bits) $mem_v2 macros
  //   * v0 mask shadow register (`v0_shadow_q[127:0]`) updated on vd==0 writes
  //     eliminates any 3rd VRF read port for masked instructions!
  logic              vrf_rd_en_c;
  logic [4:0]        vrf_r0_addr_c, vrf_r1_addr_c;
  logic [DATA_W-1:0] vrf_r0_data_q, vrf_r1_data_q;
  logic              vrf_wb_en_c;
  logic [4:0]        vrf_wb_addr_c;
  logic [DATA_W-1:0] vrf_wb_data_c;
  logic [MASK_W-1:0] v0_shadow_q;

  // VRF-stage request latch (1-cycle synchronous read stage when req_use_vrf_i=1)
  typedef struct packed {
    logic              is_fp;
    logic              is_wasm;
    logic [1:0]        fp_fmt;
    logic [5:0]        op;
    logic [1:0]        form;
    logic [1:0]        sew;
    logic              vta;
    logic              vma;
    logic [1:0]        vxrm;
    logic [2:0]        frm;
    logic [7:0]        vl;
    logic [6:0]        vstart;
    logic [6:0]        elem_base;
    logic              mask_en;
    logic              use_vrf;
    logic              needs_vd;
    logic [4:0]        vd;
    logic [4:0]        vs1;
    logic [4:0]        vs2;
    logic [63:0]       scalar;
    logic [7:0]        tag;
  } req_meta_t;

  logic              rf_valid_q;
  logic              rf_is_fp_fpu_q,   rf_is_fp_fpu_n_q;
  logic              rf_is_int_pipe_q, rf_is_int_pipe_n_q;
  logic              rf_need_vd_q,     rf_need_vd_n_q;  // 2nd RF read beat needed for 3-src .vv ops
  logic              rf_3src_vv_q,     rf_3src_vv_n_q;  // pre-decoded (form==VV && needs_vd) low-FO!
  logic              rf_needs_vd_q,    rf_needs_vd_n_q; // pre-decoded needs_vd low-FO!
  req_meta_t         rf_meta_q;
  fp_dec_t           rf_fp_dec_q;       // pre-decoded FP control at VRF launch (shaves fp_ex0!)
  logic [DATA_W-1:0] rf_vs2_hold_q;
  logic [DATA_W-1:0] rf_vs1_hold_q;
  logic              vrf_ext_rd_v_q;
  logic              rf_fwd_r0_q, rf_fwd_r1_q;
  logic [DATA_W-1:0] rf_fwd_data_q;

  // Pipeline handshakes (declared ahead for VRF & execution coordination)
  logic              pipe_accept_c;     // execution stage accepts current effective request
  logic              eff_req_valid_c;
  req_meta_t         eff_meta_c;
  fp_dec_t           eff_fp_dec_c;
  logic [DATA_W-1:0] rf_eff_vs2_c, rf_eff_vs1_c, rf_eff_vd_old_c;
  logic [DATA_W-1:0] eff_vs2_c, eff_vs1_c, eff_vd_old_c;
  logic [MASK_W-1:0] eff_mask_c;

  // Response stage registers
  logic              rsp_valid_q;
  logic [DATA_W-1:0] rsp_data_q;
  logic [MASK_W-1:0] rsp_mask_q;
  logic              rsp_is_mask_q;
  logic [4:0]        rsp_fflags_q;
  logic              rsp_vxsat_q;
  logic              rsp_illegal_q;
  logic [7:0]        rsp_tag_q;
  logic [4:0]        rsp_vd_q;
  logic              rsp_wr_vrf_q;

  assign vrf_wb_en_c   = INTERNAL_VRF && rsp_valid_q && rsp_wr_vrf_q && !rsp_illegal_q &&
                         rsp_ready_i && !flush_i;
  assign vrf_wb_addr_c = rsp_vd_q;
  assign vrf_wb_data_c = rsp_data_q;

  if (INTERNAL_VRF) begin : g_int_vrf
      logic rf_launch_vrf_c;
      logic rf_req_3src_vv_c;
      logic vrf_wr_fire_c;
      logic [4:0] vrf_wr_addr_eff_c;
      logic [DATA_W-1:0] vrf_wr_data_eff_c;
      logic vrf_rd_is_ext_c;

      logic rf_req_needs_vd_c;
      assign rf_req_needs_vd_c = op_needs_vd_src(req_is_fp_i, req_op_i) ||
                                 (!req_is_wasm_i && ((req_mask_en_i && !req_vma_i) ||
                                                     !req_vta_i || (req_vstart_i != 7'd0)));
      assign rf_req_3src_vv_c  = (req_form_i == FORM_VV) && rf_req_needs_vd_c;
      assign rf_launch_vrf_c   = req_valid_i && req_ready_o && req_use_vrf_i && !flush_i;

      // Single 2R1W port mux (external TB read/write shares ports cleanly)
      assign vrf_rd_is_ext_c = vrf_ext_rd_en_i && !rf_launch_vrf_c && !rf_need_vd_q;
      assign vrf_rd_en_c     = rf_launch_vrf_c || rf_need_vd_q || vrf_rd_is_ext_c;

      always_comb begin : vrf_rd_addr_mux
        if (rf_need_vd_q) begin
          vrf_r0_addr_c = rf_meta_q.vs2;
          vrf_r1_addr_c = rf_meta_q.vd;
        end else if (rf_launch_vrf_c) begin
          vrf_r0_addr_c = req_vs2_i;
          // For .vx/.vf/.vi 3-source ops, R1 is free -> read vd_old in same cycle (II=1)!
          vrf_r1_addr_c = ((req_form_i != FORM_VV) && rf_req_needs_vd_c)
                          ? req_vd_i : req_vs1_i;
        end else begin
          vrf_r0_addr_c = vrf_ext_rd_addr_i;
          vrf_r1_addr_c = 5'd0;
        end
      end

      assign vrf_wr_fire_c     = vrf_wb_en_c || (vrf_ext_wr_en_i && !vrf_wb_en_c);
      assign vrf_wr_addr_eff_c = vrf_wb_en_c ? vrf_wb_addr_c : vrf_ext_wr_addr_i;

      if (VPU_LANES == 1) begin : g_vrf_1lane
        // Reset-free 32 x 128b (4,096b) strictly 2R1W $mem_v2 SRAM
        logic [127:0] vrf_mem_q [32];
        assign vrf_wr_data_eff_c = vrf_wb_en_c ? vrf_wb_data_c : vrf_ext_wr_data_i;

        always_ff @(posedge clk_i) begin : vrf_sram_1l
          if (vrf_wr_fire_c) begin
            vrf_mem_q[vrf_wr_addr_eff_c] <= vrf_wr_data_eff_c;
            if (vrf_wr_addr_eff_c == 5'd0) begin
              v0_shadow_q <= vrf_wr_data_eff_c[MASK_W-1:0];
            end
          end
          if (vrf_rd_en_c) begin
            vrf_r0_data_q <= vrf_mem_q[vrf_r0_addr_c];
            vrf_r1_data_q <= vrf_mem_q[vrf_r1_addr_c];
          end
        end

        assign vrf_ext_rd_data_o = vrf_r0_data_q;
      end else begin : g_vrf_2lane
        // Reset-free even/odd banked 2 x 16 x 128b (2 x 2,048b) strictly 2R1W $mem_v2 SRAMs
        logic [127:0] vrf_even_q [16];
        logic [127:0] vrf_odd_q  [16];
        logic [127:0] r0_e_q, r0_o_q, r1_e_q, r1_o_q;
        logic         r0_odd_q, r1_odd_q;
        logic [3:0]   r0_idx_c, r1_idx_c, w_idx_c;
        logic         w_even_en_c, w_odd_en_c;
        logic [127:0] w_even_d_c, w_odd_d_c;

        assign r0_idx_c = vrf_r0_addr_c[4:1];
        assign r1_idx_c = vrf_r1_addr_c[4:1];
        assign w_idx_c  = vrf_wr_addr_eff_c[4:1];

        logic wb_odd_c;
        assign wb_odd_c = vrf_wb_en_c && vrf_wb_addr_c[0];

        assign w_even_en_c = vrf_wb_en_c ? 1'b1
                                         : (vrf_ext_wr_en_i && !vrf_ext_wr_addr_i[0]);
        assign w_odd_en_c  = vrf_wb_en_c ? 1'b1
                                         : (vrf_ext_wr_en_i &&  vrf_ext_wr_addr_i[0]);
        assign w_even_d_c  = vrf_wb_en_c
                             ? (wb_odd_c ? vrf_wb_data_c[255:128] : vrf_wb_data_c[127:0])
                             : vrf_ext_wr_data_i;
        assign w_odd_d_c   = vrf_wb_en_c
                             ? (wb_odd_c ? vrf_wb_data_c[127:0]   : vrf_wb_data_c[255:128])
                             : vrf_ext_wr_data_i;
        assign vrf_wr_data_eff_c = {w_odd_d_c, w_even_d_c};

        always_ff @(posedge clk_i) begin : vrf_sram_2l
          if (w_even_en_c) begin
            vrf_even_q[w_idx_c] <= w_even_d_c;
            if (w_idx_c == 4'd0) begin
              v0_shadow_q <= w_even_d_c[MASK_W-1:0];
            end
          end
          if (w_odd_en_c) begin
            vrf_odd_q[w_idx_c] <= w_odd_d_c;
          end
          if (vrf_rd_en_c) begin
            r0_e_q   <= vrf_even_q[r0_idx_c];
            r0_o_q   <= vrf_odd_q[r0_idx_c];
            r1_e_q   <= vrf_even_q[r1_idx_c];
            r1_o_q   <= vrf_odd_q[r1_idx_c];
            r0_odd_q <= vrf_r0_addr_c[0];
            r1_odd_q <= vrf_r1_addr_c[0];
          end
        end

        assign vrf_r0_data_q     = (r0_odd_q && !flush_i) ? {r0_e_q, r0_o_q} : {r0_o_q, r0_e_q};
        assign vrf_r1_data_q     = (r1_odd_q && !flush_i) ? {r1_e_q, r1_o_q} : {r1_o_q, r1_e_q};
        assign vrf_ext_rd_data_o = vrf_r0_data_q[127:0];
      end

      // RF control registers (cleanly reset; pre-split Int vs FP valid FFs for low fanout!)
      logic req_is_fp_fpu_rf_c, rf_meta_is_fp_fpu_c;
      assign req_is_fp_fpu_rf_c  = req_is_fp_i && (req_op_i != VFOP_ABS) && (req_op_i != VFOP_NEG);
      assign rf_meta_is_fp_fpu_c = rf_meta_q.is_fp && (rf_meta_q.op != VFOP_ABS) && (rf_meta_q.op != VFOP_NEG);

      always_ff @(posedge clk_i) begin : rf_ctrl_ff
        if (rst_i || flush_i) begin
          rf_valid_q         <= 1'b0;
          rf_is_fp_fpu_q     <= 1'b0;
          rf_is_fp_fpu_n_q   <= 1'b1;
          rf_is_int_pipe_q   <= 1'b0;
          rf_is_int_pipe_n_q <= 1'b1;
          rf_need_vd_q       <= 1'b0;
          rf_need_vd_n_q     <= 1'b1;
          vrf_ext_rd_v_q     <= 1'b0;
          rf_fwd_r0_q        <= 1'b0;
          rf_fwd_r1_q        <= 1'b0;
        end else begin
          vrf_ext_rd_v_q <= vrf_rd_is_ext_c;
          if (rf_need_vd_q) begin
            rf_need_vd_q       <= 1'b0;
            rf_need_vd_n_q     <= 1'b1;
            rf_valid_q         <= 1'b1;
            rf_is_fp_fpu_q     <= rf_meta_is_fp_fpu_c;
            rf_is_fp_fpu_n_q   <= !rf_meta_is_fp_fpu_c;
            rf_is_int_pipe_q   <= !rf_meta_is_fp_fpu_c;
            rf_is_int_pipe_n_q <= rf_meta_is_fp_fpu_c;
            rf_fwd_r0_q        <= 1'b0;
            rf_fwd_r1_q        <= vrf_wr_fire_c && (vrf_wr_addr_eff_c == rf_meta_q.vd);
          end else if (rf_launch_vrf_c) begin
            rf_need_vd_q       <= rf_req_3src_vv_c;
            rf_need_vd_n_q     <= !rf_req_3src_vv_c;
            rf_valid_q         <= !rf_req_3src_vv_c;
            rf_is_fp_fpu_q     <= !rf_req_3src_vv_c && req_is_fp_fpu_rf_c;
            rf_is_fp_fpu_n_q   <= !(!rf_req_3src_vv_c && req_is_fp_fpu_rf_c);
            rf_is_int_pipe_q   <= !rf_req_3src_vv_c && !req_is_fp_fpu_rf_c;
            rf_is_int_pipe_n_q <= !(!rf_req_3src_vv_c && !req_is_fp_fpu_rf_c);
            rf_fwd_r0_q        <= vrf_wr_fire_c && (vrf_wr_addr_eff_c == vrf_r0_addr_c);
            rf_fwd_r1_q        <= vrf_wr_fire_c && (vrf_wr_addr_eff_c == vrf_r1_addr_c);
          end else if (rf_valid_q && pipe_accept_c) begin
            rf_valid_q         <= 1'b0;
            rf_is_fp_fpu_q     <= 1'b0;
            rf_is_fp_fpu_n_q   <= 1'b1;
            rf_is_int_pipe_q   <= 1'b0;
            rf_is_int_pipe_n_q <= 1'b1;
            rf_fwd_r0_q        <= 1'b0;
            rf_fwd_r1_q        <= 1'b0;
          end
        end
      end

      // RF bulk payload registers (unreset, split enables for low Sky130/N45 fanout!)
      always_ff @(posedge clk_i) begin : rf_pay_ff
        if (rf_launch_vrf_c) begin
          rf_meta_q.is_fp     <= req_is_fp_i;
          rf_meta_q.is_wasm   <= req_is_wasm_i;
          rf_meta_q.fp_fmt    <= req_fp_fmt_i;
          rf_meta_q.op        <= req_op_i;
          rf_meta_q.form      <= req_form_i;
          rf_meta_q.sew       <= req_vsew_i[1:0];
          rf_meta_q.vta       <= req_vta_i;
          rf_meta_q.vma       <= req_vma_i;
          rf_meta_q.vxrm      <= req_vxrm_i;
          rf_meta_q.frm       <= req_frm_i;
          rf_meta_q.vl        <= req_vl_i;
          rf_meta_q.vstart    <= req_vstart_i;
          rf_meta_q.elem_base <= req_elem_base_i;
          rf_meta_q.mask_en   <= req_mask_en_i;
          rf_meta_q.use_vrf   <= 1'b1;
          rf_meta_q.needs_vd  <= rf_req_needs_vd_c;
          rf_meta_q.vd        <= req_vd_i;
          rf_meta_q.vs1       <= req_vs1_i;
          rf_meta_q.vs2       <= req_vs2_i;
          rf_meta_q.scalar    <= req_scalar_i;
          rf_meta_q.tag       <= req_tag_i;
          rf_3src_vv_q        <= rf_req_3src_vv_c;
          rf_3src_vv_n_q      <= !rf_req_3src_vv_c;
          rf_needs_vd_q       <= rf_req_needs_vd_c;
          rf_needs_vd_n_q     <= !rf_req_needs_vd_c;
          rf_fp_dec_q         <= decode_fp_op(req_op_i, req_fp_fmt_i, req_vsew_i[1:0]);
        end
        if (rf_launch_vrf_c || rf_need_vd_q) begin
          rf_fwd_data_q <= vrf_wr_data_eff_c;
        end
        if (rf_need_vd_q && !flush_i) begin
          rf_vs2_hold_q <= (rf_fwd_r0_q && !flush_i) ? rf_fwd_data_q : vrf_r0_data_q;
        end
        if (!rf_need_vd_n_q && !flush_i) begin
          rf_vs1_hold_q <= (rf_fwd_r1_q && !flush_i) ? rf_fwd_data_q : vrf_r1_data_q;
        end
      end

      assign vrf_ext_rd_valid_o = vrf_ext_rd_v_q;
    end else begin : g_no_int_vrf
      // External operand mode: zero VRF SRAM / RF-stage overhead!
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_ext_vrf_c;
      assign unused_ext_vrf_c = vrf_ext_wr_en_i ^ (|vrf_ext_wr_addr_i) ^ (|vrf_ext_wr_data_i) ^
                                vrf_ext_rd_en_i ^ (|vrf_ext_rd_addr_i) ^ req_use_vrf_i ^
                                (|req_vs1_i) ^ (|req_vs2_i) ^ (|rf_vs2_hold_q) ^
                                (|rf_vs1_hold_q) ^ (|rf_fwd_data_q) ^
                                (|vrf_wb_addr_c) ^ (|vrf_wb_data_c) ^ vrf_wb_en_c ^
                                vrf_rd_en_c ^ (|vrf_r0_addr_c) ^ (|vrf_r1_addr_c) ^ vrf_ext_rd_v_q ^
                                rf_need_vd_n_q ^ rf_3src_vv_q ^ rf_3src_vv_n_q ^
                                rf_needs_vd_q ^ rf_needs_vd_n_q;
      /* verilator lint_on UNUSEDSIGNAL */
      assign vrf_rd_en_c        = 1'b0;
      assign vrf_r0_addr_c      = 5'd0;
      assign vrf_r1_addr_c      = 5'd0;
      assign vrf_r0_data_q      = '0;
      assign vrf_r1_data_q      = '0;
      assign v0_shadow_q        = '0;
      assign rf_valid_q         = 1'b0;
      assign rf_is_fp_fpu_q     = 1'b0;
      assign rf_is_fp_fpu_n_q   = 1'b1;
      assign rf_is_int_pipe_q   = 1'b0;
      assign rf_is_int_pipe_n_q = 1'b1;
      assign rf_need_vd_q       = 1'b0;
      assign rf_need_vd_n_q     = 1'b1;
      assign rf_3src_vv_q       = 1'b0;
      assign rf_3src_vv_n_q     = 1'b1;
      assign rf_needs_vd_q      = 1'b0;
      assign rf_needs_vd_n_q    = 1'b1;
      assign rf_meta_q          = '0;
      assign rf_fp_dec_q        = '0;
      assign rf_vs2_hold_q      = '0;
      assign rf_vs1_hold_q      = '0;
      assign rf_fwd_r0_q        = 1'b0;
      assign rf_fwd_r1_q        = 1'b0;
      assign rf_fwd_data_q      = '0;
      assign vrf_ext_rd_v_q     = 1'b0;
      assign vrf_ext_rd_valid_o = 1'b0;
      assign vrf_ext_rd_data_o  = 128'd0;
    end

  // Select effective request entering execution (internal VRF read vs direct stream)
  logic req_sew_illegal_c;
  assign req_sew_illegal_c = (req_vsew_i > 3'd3);

  always_comb begin : eff_req_mux
    logic [DATA_W-1:0] r0_eff, r1_eff;
    logic              rf_v_meta;
    logic              rf_sel_int_v0, rf_sel_int_v1;
    r0_eff    = (rf_fwd_r0_q && !flush_i) ? rf_fwd_data_q : vrf_r0_data_q;
    r1_eff    = (rf_fwd_r1_q && !flush_i) ? rf_fwd_data_q : vrf_r1_data_q;
    rf_v_meta = INTERNAL_VRF && rf_valid_q;

    if (rf_v_meta) begin
      eff_req_valid_c = 1'b1;
      eff_meta_c      = rf_meta_q;
      eff_fp_dec_c    = rf_fp_dec_q;
      eff_mask_c      = v0_shadow_q;
    end else begin
      eff_req_valid_c      = req_valid_i && !(INTERNAL_VRF && req_use_vrf_i) && !rf_need_vd_q;
      eff_meta_c.is_fp     = req_is_fp_i;
      eff_meta_c.is_wasm   = req_is_wasm_i;
      eff_meta_c.fp_fmt    = req_fp_fmt_i;
      eff_meta_c.op        = req_op_i;
      eff_meta_c.form      = req_form_i;
      eff_meta_c.sew       = req_vsew_i[1:0];
      eff_meta_c.vta       = req_vta_i;
      eff_meta_c.vma       = req_vma_i;
      eff_meta_c.vxrm      = req_vxrm_i;
      eff_meta_c.frm       = req_frm_i;
      eff_meta_c.vl        = req_vl_i;
      eff_meta_c.vstart    = req_vstart_i;
      eff_meta_c.elem_base = req_elem_base_i;
      eff_meta_c.mask_en   = req_mask_en_i;
      eff_meta_c.use_vrf   = 1'b0;
      eff_meta_c.needs_vd  = 1'b0;
      eff_meta_c.vd        = req_vd_i;
      eff_meta_c.vs1       = req_vs1_i;
      eff_meta_c.vs2       = req_vs2_i;
      eff_meta_c.scalar    = req_scalar_i;
      eff_meta_c.tag       = req_tag_i;
      eff_fp_dec_c         = decode_fp_op(req_op_i, req_fp_fmt_i, req_vsew_i[1:0]);
      eff_mask_c           = req_mask_i;
    end

    // VRF-side operands (pre-decoded split selects eliminate 514-FO rf_meta_q.needs_vd!)
    rf_eff_vs2_c    = (rf_3src_vv_q && !flush_i)    ? rf_vs2_hold_q : r0_eff;
    rf_eff_vs1_c    = (!rf_3src_vv_n_q && !flush_i) ? rf_vs1_hold_q
                                                    : ((rf_needs_vd_q && !flush_i) ? '0 : r1_eff);
    rf_eff_vd_old_c = (rf_needs_vd_n_q || flush_i)  ? '0 : r1_eff;

    // Integer-pipe VRF operand mux (split across complementary low-FO FFs + flush guard)
    rf_sel_int_v0 = INTERNAL_VRF && rf_is_int_pipe_q && !flush_i;
    rf_sel_int_v1 = INTERNAL_VRF && !rf_is_int_pipe_n_q && !flush_i;
    for (int ln = 0; ln < VPU_LANES; ln++) begin
      eff_vs2_c[ln*128 +: 128]      = rf_sel_int_v0 ? rf_eff_vs2_c[ln*128 +: 128]      : req_vs2_data_i[ln*128 +: 128];
      eff_vs1_c[ln*128 +: 128]      = rf_sel_int_v1 ? rf_eff_vs1_c[ln*128 +: 128]      : req_vs1_data_i[ln*128 +: 128];
      eff_vd_old_c[ln*128 +: 64]    = rf_sel_int_v0 ? rf_eff_vd_old_c[ln*128 +: 64]    : req_vd_old_data_i[ln*128 +: 64];
      eff_vd_old_c[ln*128+64 +: 64] = rf_sel_int_v1 ? rf_eff_vd_old_c[ln*128+64 +: 64] : req_vd_old_data_i[ln*128+64 +: 64];
    end
  end

  // ==========================================================================
  // 4. Execution Control: Balanced High-Fmax II=1 Int (4-Stg) + FP (8-Stg) Pipes
  // ==========================================================================
  // Integer fast path also handles Wasm f32x4/f64x2 abs/neg in 1 beat (0 flags).
  logic eff_is_fp_fpu_c;
  assign eff_is_fp_fpu_c = eff_meta_c.is_fp &&
                           (eff_meta_c.op != VFOP_ABS) && (eff_meta_c.op != VFOP_NEG);

  // Integer EX0 pipeline registers (isolates eff_req/rf_valid_q/splat from ALU/Mul!)
  logic              ex0_valid_q;
  logic              ex0_is_mul_q;
  logic              ex0_is_mul64_q;
  logic              ex0_mul64_hi_q;
  logic              ex0_is_cmp_q;
  logic              ex0_is_wasm_q;
  logic              ex0_illegal_q;
  logic              ex0_wr_vrf_q;
  logic [5:0]        ex0_op_q;
  logic [1:0]        ex0_sew_q;
  logic              ex0_vta_q, ex0_vma_q, ex0_mask_en_q;
  logic [7:0]        ex0_vl_q, ex0_tag_q;
  logic [6:0]        ex0_vstart_q, ex0_elem_base_q;
  logic [4:0]        ex0_vd_q;

  // Integer EX1 pipeline registers (after ALU/Shift/Zvbb/Swizzle + 16x(17x17) Mul S1)
  logic              ex1_valid_q;
  logic              ex1_is_mul64_q;
  logic              ex1_mul64_hi_q;  // 0: elem0 of SEW64 mul, 1: elem1
  logic              ex1_is_cmp_q;
  logic              ex1_is_wasm_q;
  logic              ex1_illegal_q;
  logic              ex1_wr_vrf_q;
  logic              ex1_op_is_merge_q;
  logic [1:0]        ex1_sew_q;
  logic              ex1_vta_q, ex1_vma_q, ex1_mask_en_q;
  logic [7:0]        ex1_vl_q, ex1_tag_q;
  logic [6:0]        ex1_vstart_q, ex1_elem_base_q;
  logic [4:0]        ex1_vd_q;
  logic              ex1_alu_sat_q;

  // Integer EX2 pipeline registers (after Mul Combine + MAC, before Mask/Tail EX3)
  logic              ex2_valid_q;
  logic              ex2_is_cmp_q;
  logic              ex2_is_wasm_q;
  logic              ex2_illegal_q;
  logic              ex2_wr_vrf_q;
  logic              ex2_sat_q;
  logic [7:0]        ex2_tag_q;
  logic [4:0]        ex2_vd_q;

  // Per-lane 16 x (17x17 -> 34-bit) multiplier partial product registers
  logic signed [33:0] ex1_pp_q [VPU_LANES][16];

  // SEW=64 2-beat integer multiply hold state (with complementary low-fanout select)
  logic              mul64_hold_q, mul64_hold_n_q;
  req_meta_t         mul64_meta_q;
  logic [DATA_W-1:0] mul64_vs2_q, mul64_vs1_q, mul64_vd_old_q;
  logic [MASK_W-1:0] mul64_mask_q;
  logic [63:0]       mul64_lo_res_q [VPU_LANES];

  // FP multi-beat issue hold state + EX0 decouple stage + 10-entry FWFT FP beat metadata FIFO
  logic              fp_hold_q, fp_hold_n_q;
  logic [1:0]        fp_beat_cur_q;
  logic [1:0]        fp_beat_end_q;
  logic              fp_beat_nz_c;
  assign fp_beat_nz_c = (fp_beat_cur_q != 2'd0); // functionally identical to fp_hold_q (splits fanout!)
  req_meta_t         fp_hold_meta_q;
  fp_dec_t           fp_hold_dec_q;
  logic [DATA_W-1:0] fp_hold_vs2_q, fp_hold_vs1_q, fp_hold_vd_old_q;
  logic [MASK_W-1:0] fp_hold_mask_q;
  logic [DATA_W-1:0] fp_eff_vs2_c, fp_eff_vs1_c, fp_eff_vd_old_c;

  // Separate FP-pipe VRF operand mux (split across complementary low-FO FFs + flush guard!)
  always_comb begin : fp_eff_op_mux
    logic rf_sel_fp_v0, rf_sel_fp_v1;
    rf_sel_fp_v0 = INTERNAL_VRF && rf_is_fp_fpu_q && !flush_i;
    rf_sel_fp_v1 = INTERNAL_VRF && !rf_is_fp_fpu_n_q && !flush_i;
    for (int ln = 0; ln < VPU_LANES; ln++) begin
      fp_eff_vs2_c[ln*128 +: 128]      = rf_sel_fp_v0 ? rf_eff_vs2_c[ln*128 +: 128]      : req_vs2_data_i[ln*128 +: 128];
      fp_eff_vs1_c[ln*128 +: 128]      = rf_sel_fp_v1 ? rf_eff_vs1_c[ln*128 +: 128]      : req_vs1_data_i[ln*128 +: 128];
      fp_eff_vd_old_c[ln*128 +: 64]    = rf_sel_fp_v0 ? rf_eff_vd_old_c[ln*128 +: 64]    : req_vd_old_data_i[ln*128 +: 64];
      fp_eff_vd_old_c[ln*128+64 +: 64] = rf_sel_fp_v1 ? rf_eff_vd_old_c[ln*128+64 +: 64] : req_vd_old_data_i[ln*128+64 +: 64];
    end
  end

  // Registered FP EX0 input decouple stage before mosaic_fpu (per-FPU control & data FFs -> zero cross-FPU merge on L1/L2!)
  logic               fp_ex0_valid_q;
  mosaic_pkg::fp_op_e fp_ex0_op_q         [VPU_LANES][2];
  logic               fp_ex0_fmt_s_q      [VPU_LANES][2];
  logic               fp_ex0_fmt_ext_en_q [VPU_LANES][2];
  logic [1:0]         fp_ex0_fmt_ext_q    [VPU_LANES][2];
  logic               fp_ex0_iw_q         [VPU_LANES][2];
  logic               fp_ex0_is_sgn_q     [VPU_LANES][2];
  logic [2:0]         fp_ex0_rm_q         [VPU_LANES][2];
  logic [63:0]        fp_ex0_a_q          [VPU_LANES][2];
  logic [63:0]        fp_ex0_b_q          [VPU_LANES][2];
  logic [63:0]        fp_ex0_c_q          [VPU_LANES][2];

  // Control metadata stored in 10-entry FWFT ring (vd_old split per-lane to cut read-mux fanout!)
  typedef struct packed {
    logic              is_wasm;
    logic              is_cmp;
    logic              cmp_inv;
    logic              is_narrow;
    logic [1:0]        dst_sew;
    logic [1:0]        sew;
    logic [1:0]        beat_idx;
    logic              beat_is0;
    logic              beat_last;
    logic              vta;
    logic              vma;
    logic              mask_en;
    logic              wr_vrf;
    logic [7:0]        vl;
    logic [6:0]        vstart;
    logic [6:0]        elem_base;
    logic [7:0]        tag;
    logic [4:0]        vd;
    logic [MASK_W-1:0] mask_bits;
  } fp_ctrl_meta_t;

  // 10-entry FWFT FP in-flight metadata ring with registered head cache & one-hot next-head read
  // (eliminates 949-fanout fp_fq_head_q combinational 10:1 mux from retirement path!)
  localparam int unsigned FP_FQ_DEPTH = 10;
  localparam logic [FP_FQ_DEPTH-1:0] FP_FQ_NEXT_OH_INIT = {{(FP_FQ_DEPTH-2){1'b0}}, 2'b10};
  logic [3:0]             fp_fq_head_q, fp_fq_tail_q;
  logic [3:0]             fp_fq_cnt_q;
  logic                   fp_fq_empty_q, fp_fq_le1_q, fp_fq_gt1_q;
  logic [FP_FQ_DEPTH-1:0] fp_fq_next_oh_q, fp_fq_next_oh_n_q;
  logic [FP_FQ_DEPTH-1:0] fp_fq_last_q;
  logic                   fp_ret_beat_last_q;
  fp_ctrl_meta_t          fp_fq_ctrl_mem_q [FP_FQ_DEPTH];
  logic [127:0]           fp_fq_vd_mem_q   [VPU_LANES][FP_FQ_DEPTH];
  fp_ctrl_meta_t          fp_fq_head_ctrl_q;
  logic [127:0]           fp_fq_head_vd_q  [VPU_LANES];

  logic [DATA_W-1:0] fp_acc_data_q;
  logic [MASK_W-1:0] fp_acc_mask_q;
  logic [4:0]        fp_acc_flags_q;

  // Performance counters
  logic [31:0] issue_cnt_q, retire_cnt_q, fpu_issue_cnt_q;

  // Per-lane FPU interface signals (`2x mosaic_fpu` per 128b lane)
  logic [VPU_LANES*2-1:0] fpu_req_ready_v;
  logic [VPU_LANES*2-1:0] fpu_res_valid_v;
  logic [63:0]            fpu_res_data_v  [VPU_LANES][2];
  logic [4:0]             fpu_res_flags_v [VPU_LANES][2];
  logic [7:0]             fpu_lat_v       [VPU_LANES][2];

  logic all_fpu_ready_c, all_fpu_res_valid_c;
  assign all_fpu_ready_c     = &fpu_req_ready_v;
  assign all_fpu_res_valid_c = &fpu_res_valid_v;

  logic rsp_can_accept_c, int_stall_c;
  assign rsp_can_accept_c = !rsp_valid_q || rsp_ready_i;
  assign int_stall_c      = rsp_valid_q && !rsp_ready_i;

  logic int_pipe_busy_c, fp_pipe_busy_c;
  assign int_pipe_busy_c = ex0_valid_q || ex1_valid_q || ex2_valid_q || mul64_hold_q;
  assign fp_pipe_busy_c  = fp_hold_q || fp_ex0_valid_q || (fp_fq_cnt_q != 4'd0);

  // FP beat issue handshake (feeds fp_ex0_q -> mosaic_fpu at II=1!)
  logic fp_ex0_can_accept_c;
  logic fp_issue_beat_c;
  logic fp_can_start_c;
  logic fp_meta_has_space_c;
  assign fp_ex0_can_accept_c = !fp_ex0_valid_q || all_fpu_ready_c;
  assign fp_meta_has_space_c = (fp_fq_cnt_q < 4'(FP_FQ_DEPTH));
  assign fp_can_start_c      = !int_pipe_busy_c && !fp_hold_q && fp_ex0_can_accept_c &&
                               fp_meta_has_space_c && !flush_i;

  // Int issue handshake (lockstep II=1 across EX0->EX1->EX2->EX3!)
  logic int_can_start_c;
  logic ex0_en_c, ex1_en_c, ex2_en_c;
  assign int_can_start_c = !fp_pipe_busy_c && !mul64_hold_q && !int_stall_c && !flush_i;
  // Per-stage independent 2-gate FF clock-enables (low Sky130 DE fanout!)
  assign ex0_en_c        = !ex0_valid_q || !int_stall_c;
  assign ex1_en_c        = !ex1_valid_q || !int_stall_c;
  assign ex2_en_c        = !ex2_valid_q || !int_stall_c;

  // Overall execution accept for eff_req_valid_c
  assign pipe_accept_c = eff_req_valid_c &&
                         (eff_is_fp_fpu_c ? fp_can_start_c : int_can_start_c);

  // Top-level req_ready_o
  always_comb begin : req_ready_comb
    if (flush_i || rf_need_vd_q) begin
      req_ready_o = 1'b0;
    end else if (INTERNAL_VRF && rf_valid_q) begin
      // Allow pipelining the NEXT VRF read on the cycle rf_valid_q enters execution!
      req_ready_o = req_use_vrf_i && pipe_accept_c;
    end else if (INTERNAL_VRF && req_use_vrf_i) begin
      req_ready_o = 1'b1;
    end else begin
      req_ready_o = (req_is_fp_i && (req_op_i != VFOP_ABS) && (req_op_i != VFOP_NEG))
                    ? fp_can_start_c : int_can_start_c;
    end
  end

  // Active FP beat source (either beat 0 from eff_req or beat 1..3 from fp_hold_q)
  /* verilator lint_off UNUSEDSIGNAL */
  req_meta_t         fp_iss_meta_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DATA_W-1:0] fp_iss_vs2_c, fp_iss_vs1_c, fp_iss_vd_old_c;
  logic [MASK_W-1:0] fp_iss_mask_c;
  logic [1:0]        fp_iss_beat_c, fp_iss_end_c;
  fp_dec_t           fp_iss_dec_c;
  logic [2:0]        fp_iss_rm_c;

  always_comb begin : fp_iss_mux
    if (fp_hold_q && !flush_i) begin
      fp_iss_meta_c   = fp_hold_meta_q;
      fp_iss_dec_c    = fp_hold_dec_q;
      fp_iss_mask_c   = fp_hold_mask_q;
      fp_iss_beat_c   = fp_beat_cur_q;
      fp_iss_end_c    = fp_beat_end_q;
    end else begin
      fp_iss_meta_c   = eff_meta_c;
      fp_iss_dec_c    = eff_fp_dec_c;
      fp_iss_mask_c   = eff_mask_c;
      fp_iss_beat_c   = 2'd0;
      fp_iss_end_c    = fp_beats_minus1(eff_meta_c.op, eff_meta_c.fp_fmt, eff_meta_c.sew);
    end
    fp_iss_vs2_c    = (!fp_hold_n_q && !flush_i) ? fp_hold_vs2_q    : fp_eff_vs2_c;
    fp_iss_vs1_c    = fp_beat_nz_c               ? fp_hold_vs1_q    : fp_eff_vs1_c;
    fp_iss_vd_old_c = fp_beat_nz_c               ? fp_hold_vd_old_q : fp_eff_vd_old_c;
    fp_iss_rm_c     = fp_iss_dec_c.force_rtz ? mosaic_pkg::FP_RM_RTZ : fp_iss_meta_c.frm;
  end

  assign fp_issue_beat_c = !flush_i && fp_ex0_can_accept_c && fp_meta_has_space_c &&
                           (fp_hold_q || (eff_req_valid_c && eff_is_fp_fpu_c && !int_pipe_busy_c));

  // FP push entry + one-hot pre-read of next FIFO entry (feeds registered FWFT head cache!)
  fp_ctrl_meta_t fp_push_ctrl_c, fp_next_ctrl_c;
  logic [127:0]  fp_next_vd_c [VPU_LANES];

  always_comb begin : fp_fq_push_read_comb
    logic [1:0] push_dst_sew_v;
    if (fp_iss_dec_c.is_bf16_wma) begin
      push_dst_sew_v = 2'd2;
    end else if (fp_iss_dec_c.is_wide32_64) begin
      push_dst_sew_v = 2'd3;
    end else if (fp_iss_dec_c.is_widen_cvt) begin
      push_dst_sew_v = (fp_iss_meta_c.sew == 2'd1) ? 2'd2 : 2'd3;
    end else if (fp_iss_dec_c.is_narrow) begin
      push_dst_sew_v = fp_iss_meta_c.sew;
    end else begin
      unique case (fp_iss_meta_c.fp_fmt)
        FP_FMT_D: push_dst_sew_v = 2'd3;
        FP_FMT_S: push_dst_sew_v = 2'd2;
        default:  push_dst_sew_v = 2'd1;
      endcase
    end

    fp_push_ctrl_c              = '0;
    fp_push_ctrl_c.is_wasm      = fp_iss_meta_c.is_wasm;
    fp_push_ctrl_c.is_cmp       = fp_iss_dec_c.is_cmp;
    fp_push_ctrl_c.cmp_inv      = fp_iss_dec_c.cmp_inv;
    fp_push_ctrl_c.is_narrow    = fp_iss_dec_c.is_narrow;
    fp_push_ctrl_c.dst_sew      = push_dst_sew_v;
    fp_push_ctrl_c.sew          = fp_iss_meta_c.sew;
    fp_push_ctrl_c.beat_idx     = fp_iss_beat_c;
    fp_push_ctrl_c.beat_is0     = (fp_iss_beat_c == 2'd0);
    fp_push_ctrl_c.beat_last    = (fp_iss_beat_c == fp_iss_end_c);
    fp_push_ctrl_c.vta          = fp_iss_meta_c.vta;
    fp_push_ctrl_c.vma          = fp_iss_meta_c.vma;
    fp_push_ctrl_c.mask_en      = fp_iss_meta_c.mask_en;
    fp_push_ctrl_c.wr_vrf       = fp_iss_meta_c.use_vrf;
    fp_push_ctrl_c.vl           = fp_iss_meta_c.vl;
    fp_push_ctrl_c.vstart       = fp_iss_meta_c.vstart;
    fp_push_ctrl_c.elem_base    = fp_iss_meta_c.elem_base;
    fp_push_ctrl_c.tag          = fp_iss_meta_c.tag;
    fp_push_ctrl_c.vd           = fp_iss_meta_c.vd;
    fp_push_ctrl_c.mask_bits    = fp_iss_mask_c;

    fp_next_ctrl_c = '0;
    for (int i = 0; i < FP_FQ_DEPTH; i++) begin
      if (fp_fq_next_oh_q[i]) begin
        fp_next_ctrl_c = fp_next_ctrl_c | fp_fq_ctrl_mem_q[i];
      end
    end
    for (int ln = 0; ln < VPU_LANES; ln++) begin
      fp_next_vd_c[ln] = 128'd0;
      for (int i = 0; i < FP_FQ_DEPTH; i++) begin
        if (fp_fq_next_oh_q[i]) begin
          fp_next_vd_c[ln][63:0] = fp_next_vd_c[ln][63:0] | fp_fq_vd_mem_q[ln][i][63:0];
        end
        if (!fp_fq_next_oh_n_q[i]) begin
          fp_next_vd_c[ln][127:64] = fp_next_vd_c[ln][127:64] | fp_fq_vd_mem_q[ln][i][127:64];
        end
      end
    end
  end

  // FP retirement handshake (reads PURE FFs fp_fq_head_ctrl_q / fp_fq_head_vd_q!)
  /* verilator lint_off UNUSEDSIGNAL */
  fp_ctrl_meta_t fp_ret_meta_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign fp_ret_meta_c = fp_fq_head_ctrl_q;

  logic fp_ret_fire_c;
  assign fp_ret_fire_c = all_fpu_res_valid_c && !fp_fq_empty_q && !flush_i &&
                         (!fp_ret_beat_last_q || rsp_can_accept_c);

  // ==========================================================================
  // 5. Per-128b-Lane Execution Datapaths (Generate over VPU_LANES = 1 | 2)
  // ==========================================================================
  logic [VPU_LANES-1:0] ex1_comb_alu_sat_v;
  logic signed [33:0]   ex1_comb_pp_c [VPU_LANES][16];

  logic [DATA_W-1:0]    ex3_final_data_c;
  logic [MASK_W-1:0]    ex3_final_mask_c;
  logic [63:0]          ex2_mul64_elem_c [VPU_LANES];

  logic [63:0]          fp_iss_a_c [VPU_LANES][2];
  logic [63:0]          fp_iss_b_c [VPU_LANES][2];
  logic [63:0]          fp_iss_c_c [VPU_LANES][2];

  logic [DATA_W-1:0]    fp_ret_lane_data_c;
  logic [MASK_W-1:0]    fp_ret_lane_mask_c;
  logic [4:0]           fp_ret_lane_flags_v [VPU_LANES];

  // Active integer EX0 input (either new eff_req or SEW64 mul beat 1 from mul64_hold_q)
  logic              int_iss_fire_c;
  logic              int_iss_is_mul64_hi_c;
  /* verilator lint_off UNUSEDSIGNAL */
  req_meta_t         int_iss_meta_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DATA_W-1:0] int_iss_vs2_c, int_iss_vs1_c, int_iss_vd_old_c;
  logic [MASK_W-1:0] int_iss_mask_c;

  always_comb begin : int_iss_mux
    if (mul64_hold_q && !flush_i) begin
      int_iss_is_mul64_hi_c = 1'b1;
      int_iss_meta_c        = mul64_meta_q;
      int_iss_mask_c        = mul64_mask_q;
    end else begin
      int_iss_is_mul64_hi_c = 1'b0;
      int_iss_meta_c        = eff_meta_c;
      int_iss_mask_c        = eff_mask_c;
    end
    int_iss_vs1_c    = (mul64_hold_q && !flush_i)    ? mul64_vs1_q    : eff_vs1_c;
    int_iss_vs2_c    = (!mul64_hold_n_q && !flush_i) ? mul64_vs2_q    : eff_vs2_c;
    int_iss_vd_old_c = (!mul64_hold_n_q && !flush_i) ? mul64_vd_old_q : eff_vd_old_c;
  end

  assign int_iss_fire_c = !flush_i && !int_stall_c &&
                          (mul64_hold_q || (eff_req_valid_c && !eff_is_fp_fpu_c && !fp_pipe_busy_c));

  logic int_iss_is_mul_c, int_iss_is_mul64_c;
  assign int_iss_is_mul_c   = !int_iss_meta_c.is_fp && is_int_mul_op(int_iss_meta_c.op);
  assign int_iss_is_mul64_c = int_iss_is_mul_c && (int_iss_meta_c.sew == 2'd3) &&
                              (int_iss_meta_c.op != VOP_DOT_I16S);

  for (genvar ln = 0; ln < VPU_LANES; ln++) begin : g_lane
    localparam int unsigned LANE_ELEM_OFF_8  = ln * 16;
    localparam int unsigned LANE_ELEM_OFF_16 = ln * 8;
    localparam int unsigned LANE_ELEM_OFF_32 = ln * 4;
    localparam int unsigned LANE_ELEM_OFF_64 = ln * 2;
    // Polarity-alternating control FFs per lane: prevents Yosys opt_merge from collapsing
    // Lane 0 and Lane 1 control FFs on VPU_LANES=2 (0 extra gates/latency)!
    localparam logic LN_INV = ln[0];

    // ------------------------------------------------------------------ 5a. Per-Lane EX0 Registers (Clock-Only Unreset, Pre-Decoded Low-Fanout Control!)
    logic [127:0] ln_iss_vs2_c, ln_iss_vs1_c, ln_iss_alu_a_c, ln_iss_alu_b_eff_c;
    assign ln_iss_vs2_c = int_iss_vs2_c[ln*128 +: 128];
    assign ln_iss_vs1_c = (int_iss_meta_c.form == FORM_VV)
                          ? int_iss_vs1_c[ln*128 +: 128]
                          : splat_scalar128(int_iss_meta_c.scalar, int_iss_meta_c.sew);

    // Pre-decode EX0 controls into distinct per-unit FFs + pre-swap/pre-invert ALU inputs!
    logic [2:0] iss_sew_oh_c;
    logic [2:0] iss_alu_lnk_c, iss_res_sel_c;
    logic       iss_alu_is_rsub_c, iss_alu_is_abs_c, iss_alu_is_neg_c, iss_alu_is_cmp_c;
    logic       iss_alu_is_minmax_c, iss_alu_is_min_c, iss_alu_is_sat_c, iss_alu_is_avg_c;
    logic       iss_alu_is_saddu_c, iss_alu_is_ssubu_c, iss_alu_is_signed_c, iss_alu_is_sub_c;
    logic       iss_shf_is_left_c, iss_shf_is_rot_c, iss_shf_is_arith_c;
    logic       iss_mul_is16_c, iss_mul_is8_c, iss_mul_is32_c, iss_mul_is64_c;
    logic       iss_mul_asgn_c, iss_mul_bsgn_c, iss_mul_madd_c;
    logic       iss_is_shuffle_c;

    always_comb begin : ln_ex0_predec
      logic [5:0]   op_v;
      logic [1:0]   sew_v;
      logic [127:0] alu_b_raw_v;
      op_v  = int_iss_meta_c.op;
      sew_v = int_iss_meta_c.sew;

      iss_sew_oh_c       = {(sew_v == 2'd2), (sew_v == 2'd1), (sew_v == 2'd0)};
      iss_alu_lnk_c      = {(sew_v == 2'd3), (sew_v >= 2'd2), (sew_v != 2'd0)};

      iss_alu_is_rsub_c   = (op_v == VOP_RSUB);
      iss_alu_is_abs_c    = (op_v == VOP_ABS);
      iss_alu_is_neg_c    = (op_v == VOP_NEG);
      iss_alu_is_cmp_c    = (op_v >= VOP_MSEQ) && (op_v <= VOP_MSGT);
      iss_alu_is_minmax_c = (op_v >= VOP_MINU) && (op_v <= VOP_MAX);
      iss_alu_is_min_c    = (op_v == VOP_MINU) || (op_v == VOP_MIN);
      iss_alu_is_sat_c    = (op_v >= VOP_SADDU) && (op_v <= VOP_SSUB);
      iss_alu_is_saddu_c  = (op_v == VOP_SADDU);
      iss_alu_is_ssubu_c  = (op_v == VOP_SSUBU);
      iss_alu_is_avg_c    = (op_v >= VOP_AADDU) && (op_v <= VOP_ASUB);
      iss_alu_is_signed_c = (op_v == VOP_MIN) || (op_v == VOP_MAX) ||
                            (op_v == VOP_MSLT) || (op_v == VOP_MSLE) || (op_v == VOP_MSGT) ||
                            (op_v == VOP_SADD) || (op_v == VOP_SSUB) ||
                            (op_v == VOP_AADD) || (op_v == VOP_ASUB) || iss_alu_is_abs_c;
      iss_alu_is_sub_c    = (op_v == VOP_SUB) || iss_alu_is_rsub_c || iss_alu_is_cmp_c ||
                            iss_alu_is_minmax_c || (op_v == VOP_SSUBU) || (op_v == VOP_SSUB) ||
                            (op_v == VOP_ASUBU) || (op_v == VOP_ASUB) ||
                            iss_alu_is_neg_c || iss_alu_is_abs_c;

      // Pre-swap & pre-invert ALU adder inputs in EX0 (eliminates is_rsub/is_sub 279-FO in EX1!)
      if (iss_alu_is_neg_c || iss_alu_is_abs_c) begin
        ln_iss_alu_a_c = 128'd0;
        alu_b_raw_v    = ln_iss_vs2_c;
      end else if (iss_alu_is_rsub_c) begin
        ln_iss_alu_a_c = ln_iss_vs1_c;
        alu_b_raw_v    = ln_iss_vs2_c;
      end else begin
        ln_iss_alu_a_c = ln_iss_vs2_c;
        alu_b_raw_v    = ln_iss_vs1_c;
      end
      ln_iss_alu_b_eff_c = iss_alu_is_sub_c ? ~alu_b_raw_v : alu_b_raw_v;

      iss_shf_is_left_c   = (op_v == VOP_SLL) || (op_v == VOP_ROL);
      iss_shf_is_rot_c    = (op_v == VOP_ROL) || (op_v == VOP_ROR);
      iss_shf_is_arith_c  = (op_v == VOP_SRA);

      iss_mul_is16_c      = (op_v == VOP_DOT_I16S) || (sew_v == 2'd1);
      iss_mul_is8_c       = !iss_mul_is16_c && (sew_v == 2'd0);
      iss_mul_is32_c      = !iss_mul_is16_c && (sew_v == 2'd2);
      iss_mul_is64_c      = !iss_mul_is16_c && (sew_v == 2'd3);
      iss_mul_asgn_c      = (op_v == VOP_MULH) || (op_v == VOP_MULHSU) || (op_v == VOP_DOT_I16S);
      iss_mul_bsgn_c      = (op_v == VOP_MULH) || (op_v == VOP_DOT_I16S);
      iss_mul_madd_c      = (op_v == VOP_MADD) || (op_v == VOP_NMSUB);

      iss_is_shuffle_c    = (op_v == VOP_SHUFFLE);

      if (int_iss_meta_c.is_fp) begin
        iss_res_sel_c = 3'd6;
      end else if (((op_v >= VOP_AND) && (op_v <= VOP_NOT)) || (op_v == VOP_BITSELECT)) begin
        iss_res_sel_c = 3'd1;
      end else if ((op_v >= VOP_SLL) && (op_v <= VOP_ROR)) begin
        iss_res_sel_c = 3'd2;
      end else if ((op_v >= VOP_BREV) && (op_v <= VOP_CPOP)) begin
        iss_res_sel_c = 3'd3;
      end else if ((op_v == VOP_SWIZZLE) || (op_v == VOP_SHUFFLE)) begin
        iss_res_sel_c = 3'd4;
      end else if (op_v == VOP_MERGE) begin
        iss_res_sel_c = 3'd5;
      end else begin
        iss_res_sel_c = 3'd0;
      end
    end

    logic [127:0] ln_ex0_vs2_q, ln_ex0_vs1_q, ln_ex0_vd_old_q;
    logic [127:0] ln_ex0_alu_a_q, ln_ex0_alu_b_eff_q;
    logic [15:0]  ln_ex0_mask_q;
    logic [5:0]   ln_ex0_op_q;
    logic [1:0]   ln_ex0_vxrm_q, ln_ex0_fp_fmt_q;
    logic         ln_ex0_mask_en_q, ln_ex0_is_wasm_q, ln_ex0_is_fp_q, ln_ex0_mul64_hi_q;
    logic [2:0]   ln_ex0_alu_sew_oh_q, ln_ex0_zvbb_sew_oh_n_q, ln_ex0_zvbb_lnk_q;
    logic [2:0]   ln_ex0_alu_lnk_q, ln_ex0_res_sel_q;
    logic [1:0]   ln_ex0_shf_sew_n_q;
    logic         ln_ex0_alu_is_sub_q, ln_ex0_alu_is_signed_q;
    logic         ln_ex0_alu_is_cmp_q, ln_ex0_alu_is_minmax_q, ln_ex0_alu_is_min_q;
    logic         ln_ex0_alu_is_sat_q, ln_ex0_alu_is_avg_q, ln_ex0_alu_is_abs_q;
    logic         ln_ex0_alu_is_saddu_q, ln_ex0_alu_is_ssubu_q;
    logic         ln_ex0_shf_is_left_q, ln_ex0_shf_is_rot_q, ln_ex0_shf_is_arith_q;
    logic         ln_ex0_mul_is16_q, ln_ex0_mul_is16_n_q;
    logic         ln_ex0_mul_is8_q,  ln_ex0_mul_is8_n_q;
    logic         ln_ex0_mul_is32_q, ln_ex0_mul_is32_n_q;
    logic         ln_ex0_mul_is64_q, ln_ex0_mul_is64_n_q;
    logic         ln_ex0_mul_asgn_q, ln_ex0_mul_bsgn_q, ln_ex0_mul_madd_q;
    logic         ln_ex0_is_shuffle_q;

    // De-polarized per-lane EX0 controls (keeps Lane 0 & Lane 1 FFs strictly separate on L2!)
    logic [5:0]   ex0_op_e;
    logic [1:0]   ex0_vxrm_e, ex0_fp_fmt_e, ex0_shf_sew_n_e;
    logic [2:0]   ex0_alu_sew_oh_e, ex0_zvbb_sew_oh_n_e, ex0_zvbb_lnk_e, ex0_alu_lnk_e, ex0_res_sel_e;
    logic         ex0_mask_en_e, ex0_is_wasm_e, ex0_is_fp_e, ex0_mul64_hi_e;
    logic         ex0_alu_is_sub_e, ex0_alu_is_signed_e, ex0_alu_is_cmp_e, ex0_alu_is_minmax_e;
    logic         ex0_alu_is_min_e, ex0_alu_is_sat_e, ex0_alu_is_avg_e, ex0_alu_is_abs_e;
    logic         ex0_alu_is_saddu_e, ex0_alu_is_ssubu_e;
    logic         ex0_shf_is_left_e, ex0_shf_is_rot_e, ex0_shf_is_arith_e;
    logic         ex0_mul_is16_e, ex0_mul_is16_n_e, ex0_mul_is8_e, ex0_mul_is8_n_e;
    logic         ex0_mul_is32_e, ex0_mul_is32_n_e, ex0_mul_is64_e, ex0_mul_is64_n_e;
    logic         ex0_mul_asgn_e, ex0_mul_bsgn_e, ex0_mul_madd_e, ex0_is_shuffle_e;

    assign ex0_op_e            = ln_ex0_op_q            ^ {6{LN_INV}};
    assign ex0_vxrm_e          = ln_ex0_vxrm_q          ^ {2{LN_INV}};
    assign ex0_fp_fmt_e        = ln_ex0_fp_fmt_q        ^ {2{LN_INV}};
    assign ex0_shf_sew_n_e     = ln_ex0_shf_sew_n_q     ^ {2{LN_INV}};
    assign ex0_alu_sew_oh_e    = ln_ex0_alu_sew_oh_q    ^ {3{LN_INV}};
    assign ex0_zvbb_sew_oh_n_e = ln_ex0_zvbb_sew_oh_n_q ^ {3{LN_INV}};
    assign ex0_zvbb_lnk_e      = ln_ex0_zvbb_lnk_q      ^ {3{LN_INV}};
    assign ex0_alu_lnk_e       = ln_ex0_alu_lnk_q       ^ {3{LN_INV}};
    assign ex0_res_sel_e       = ln_ex0_res_sel_q       ^ {3{LN_INV}};
    assign ex0_mask_en_e       = ln_ex0_mask_en_q       ^ LN_INV;
    assign ex0_is_wasm_e       = ln_ex0_is_wasm_q       ^ LN_INV;
    assign ex0_is_fp_e         = ln_ex0_is_fp_q         ^ LN_INV;
    assign ex0_mul64_hi_e      = ln_ex0_mul64_hi_q      ^ LN_INV;
    assign ex0_alu_is_sub_e    = ln_ex0_alu_is_sub_q    ^ LN_INV;
    assign ex0_alu_is_signed_e = ln_ex0_alu_is_signed_q ^ LN_INV;
    assign ex0_alu_is_cmp_e    = ln_ex0_alu_is_cmp_q    ^ LN_INV;
    assign ex0_alu_is_minmax_e = ln_ex0_alu_is_minmax_q ^ LN_INV;
    assign ex0_alu_is_min_e    = ln_ex0_alu_is_min_q    ^ LN_INV;
    assign ex0_alu_is_sat_e    = ln_ex0_alu_is_sat_q    ^ LN_INV;
    assign ex0_alu_is_avg_e    = ln_ex0_alu_is_avg_q    ^ LN_INV;
    assign ex0_alu_is_abs_e    = ln_ex0_alu_is_abs_q    ^ LN_INV;
    assign ex0_alu_is_saddu_e  = ln_ex0_alu_is_saddu_q  ^ LN_INV;
    assign ex0_alu_is_ssubu_e  = ln_ex0_alu_is_ssubu_q  ^ LN_INV;
    assign ex0_shf_is_left_e   = ln_ex0_shf_is_left_q   ^ LN_INV;
    assign ex0_shf_is_rot_e    = ln_ex0_shf_is_rot_q    ^ LN_INV;
    assign ex0_shf_is_arith_e  = ln_ex0_shf_is_arith_q  ^ LN_INV;
    assign ex0_mul_is16_e      = ln_ex0_mul_is16_q      ^ LN_INV;
    assign ex0_mul_is16_n_e    = ln_ex0_mul_is16_n_q    ^ LN_INV;
    assign ex0_mul_is8_e       = ln_ex0_mul_is8_q       ^ LN_INV;
    assign ex0_mul_is8_n_e     = ln_ex0_mul_is8_n_q     ^ LN_INV;
    assign ex0_mul_is32_e      = ln_ex0_mul_is32_q      ^ LN_INV;
    assign ex0_mul_is32_n_e    = ln_ex0_mul_is32_n_q    ^ LN_INV;
    assign ex0_mul_is64_e      = ln_ex0_mul_is64_q      ^ LN_INV;
    assign ex0_mul_is64_n_e    = ln_ex0_mul_is64_n_q    ^ LN_INV;
    assign ex0_mul_asgn_e      = ln_ex0_mul_asgn_q      ^ LN_INV;
    assign ex0_mul_bsgn_e      = ln_ex0_mul_bsgn_q      ^ LN_INV;
    assign ex0_mul_madd_e      = ln_ex0_mul_madd_q      ^ LN_INV;
    assign ex0_is_shuffle_e    = ln_ex0_is_shuffle_q    ^ LN_INV;

    // Per-lane EX1 payload registers (Clock-Only Unreset)
    logic [127:0] ln_ex1_alu_data_q, ln_ex1_vd_old_q, ln_ex1_vs2_q;
    logic [15:0]  ln_ex1_alu_mask_q, ln_ex1_mask_q;
    logic [5:0]   ln_ex1_op_q;
    logic [1:0]   ln_ex1_sew_q;
    logic         ln_ex1_is_mul_q, ln_ex1_mul64_hi_q;

    // Per-lane EX2 payload registers (Clock-Only Unreset, feeds EX3 Mask/Tail -> rsp!)
    logic [127:0] ln_ex2_data_q, ln_ex2_vd_old_q;
    logic [15:0]  ln_ex2_alu_mask_q, ln_ex2_mask_q;
    logic [1:0]   ln_ex2_sew_q;
    logic         ln_ex2_vta_q, ln_ex2_vma_q, ln_ex2_mask_en_q;
    logic         ln_ex2_op_is_merge_q, ln_ex2_is_cmp_q, ln_ex2_is_wasm_q;
    logic [7:0]   ln_ex2_vl_q;
    logic [6:0]   ln_ex2_vstart_q, ln_ex2_ebase_q;

    // ------------------------------------------------------------------ 5b. EX1 Int/Zvbb/Wasm-Int + 16x(17x17) Mul Stage 1 (FF-to-FF from EX0!)
    seg_alu_res_t ln_alu_c;
    logic [127:0] ln_shift_c, ln_zvbb_c, ln_swsh_c, ln_logic_c, ln_merge_c, ln_fp_sign_c;
    logic [127:0] ln_ex1_alu_data_c;
    logic [15:0]  ln_ex1_alu_mask_c;

    assign ln_alu_c   = exec_seg_alu128(
        ln_ex0_vs2_q, ln_ex0_vs1_q, ln_ex0_alu_a_q, ln_ex0_alu_b_eff_q, ex0_op_e,
        ex0_alu_sew_oh_e, ex0_alu_lnk_e, ex0_vxrm_e, ex0_is_wasm_e,
        ex0_alu_is_sub_e, ex0_alu_is_signed_e,
        ex0_alu_is_cmp_e, ex0_alu_is_minmax_e, ex0_alu_is_min_e,
        ex0_alu_is_sat_e, ex0_alu_is_avg_e, ex0_alu_is_abs_e,
        ex0_alu_is_saddu_e, ex0_alu_is_ssubu_e
    );
    assign ln_shift_c = exec_seg_shift128(
        ln_ex0_vs2_q, ln_ex0_vs1_q, ex0_shf_sew_n_e,
        ex0_shf_is_left_e, ex0_shf_is_rot_e, ex0_shf_is_arith_e
    );
    assign ln_zvbb_c  = exec_zvbb128(ln_ex0_vs2_q, ex0_op_e, ex0_zvbb_sew_oh_n_e, ex0_zvbb_lnk_e);
    assign ln_swsh_c  = exec_swizzle_shuffle128(ln_ex0_vs2_q, ln_ex0_vs1_q, ln_ex0_vd_old_q,
                                                ex0_is_shuffle_e);

    always_comb begin : ln_logic_merge
      unique case (ex0_op_e)
        VOP_AND:       ln_logic_c = ln_ex0_vs2_q & ln_ex0_vs1_q;
        VOP_OR:        ln_logic_c = ln_ex0_vs2_q | ln_ex0_vs1_q;
        VOP_XOR:       ln_logic_c = ln_ex0_vs2_q ^ ln_ex0_vs1_q;
        VOP_ANDN:      ln_logic_c = ln_ex0_vs2_q & (~ln_ex0_vs1_q);
        VOP_NOT:       ln_logic_c = ~ln_ex0_vs2_q;
        VOP_BITSELECT: ln_logic_c = (ln_ex0_vs2_q & ln_ex0_vd_old_q) | (ln_ex0_vs1_q & (~ln_ex0_vd_old_q));
        default:       ln_logic_c = ln_ex0_vs2_q;
      endcase

      // vmerge: factored 16-bit byte-select eliminates 256-load sew/mask fanout!
      ln_merge_c = ln_ex0_vs2_q;
      for (int b = 0; b < 16; b++) begin
        logic [3:0] m_eb;
        logic       m_sel_vs1;
        if (!ex0_zvbb_sew_oh_n_e[0])      m_eb = 4'(b);
        else if (!ex0_zvbb_sew_oh_n_e[1]) m_eb = 4'(b >> 1);
        else if (!ex0_zvbb_sew_oh_n_e[2]) m_eb = 4'(b >> 2);
        else                              m_eb = 4'(b >> 3);
        m_sel_vs1            = (!ex0_mask_en_e) || ln_ex0_mask_q[m_eb];
        ln_merge_c[b*8 +: 8] = m_sel_vs1 ? ln_ex0_vs1_q[b*8 +: 8] : ln_ex0_vs2_q[b*8 +: 8];
      end

      // Fast 0-flag FP abs/neg for Wasm f32x4/f64x2 (and FP16/BF16)
      ln_fp_sign_c = ln_ex0_vs2_q;
      if (ex0_fp_fmt_e == FP_FMT_D) begin
        for (int e = 0; e < 2; e++)
          ln_fp_sign_c[e*64 + 63] = (ex0_op_e == VFOP_ABS) ? 1'b0 : ~ln_ex0_vs2_q[e*64 + 63];
      end else if (ex0_fp_fmt_e == FP_FMT_S) begin
        for (int e = 0; e < 4; e++)
          ln_fp_sign_c[e*32 + 31] = (ex0_op_e == VFOP_ABS) ? 1'b0 : ~ln_ex0_vs2_q[e*32 + 31];
      end else begin
        for (int e = 0; e < 8; e++)
          ln_fp_sign_c[e*16 + 15] = (ex0_op_e == VFOP_ABS) ? 1'b0 : ~ln_ex0_vs2_q[e*16 + 15];
      end
    end

    always_comb begin : ln_ex1_mux
      ln_ex1_alu_mask_c      = ln_alu_c.mask;
      ex1_comb_alu_sat_v[ln] = (!ex0_is_fp_e) ? ln_alu_c.sat : 1'b0;
      unique case (ex0_res_sel_e)
        3'd1:    ln_ex1_alu_data_c = ln_logic_c;
        3'd2:    ln_ex1_alu_data_c = ln_shift_c;
        3'd3:    ln_ex1_alu_data_c = ln_zvbb_c;
        3'd4:    ln_ex1_alu_data_c = ln_swsh_c;
        3'd5:    ln_ex1_alu_data_c = ln_merge_c;
        3'd6:    ln_ex1_alu_data_c = ln_fp_sign_c;
        default: ln_ex1_alu_data_c = ln_alu_c.data;
      endcase
    end

    // Reconfigurable 16 x (17x17 -> 34-bit) signed SIMD multiplier array (EX1)
    // Uses strictly 1-hot AND-OR operand muxes (kills serial if/else-if fanout: FO <= 136!)
    logic signed [16:0] mul_a_c [16];
    logic signed [16:0] mul_b_c [16];

    always_comb begin : ln_mul_s1_prep
      logic a_sgn, b_sgn, ga_sgn, gb_sgn;
      logic [127:0] ma_src, mb_src;
      logic [63:0]  a64, b64;
      logic [31:0]  va32, vb32, va64_32, vb64_32;
      logic [15:0]  va16, vb16;
      logic [7:0]   va8, vb8;
      logic [16:0]  a16_v, b16_v, a8_v, b8_v;
      logic [16:0]  a32_v [4], b32_v [4], a64_v [4], b64_v [4];

      ma_src   = ex0_mul_madd_e ? ln_ex0_vd_old_q : ln_ex0_vs2_q;
      mb_src   = ln_ex0_vs1_q;
      a_sgn    = ex0_mul_asgn_e;
      b_sgn    = ex0_mul_bsgn_e;
      a64      = ex0_mul64_hi_e ? ma_src[127:64] : ma_src[63:0];
      b64      = ex0_mul64_hi_e ? mb_src[127:64] : mb_src[63:0];
      va32 = 32'd0; vb32 = 32'd0; va64_32 = 32'd0; vb64_32 = 32'd0;
      va16 = 16'd0; vb16 = 16'd0; va8 = 8'd0; vb8 = 8'd0;
      ga_sgn = 1'b0; gb_sgn = 1'b0;
      a16_v = 17'd0; b16_v = 17'd0; a8_v = 17'd0; b8_v = 17'd0;
      for (int j = 0; j < 4; j++) begin
        a32_v[j] = 17'd0; b32_v[j] = 17'd0; a64_v[j] = 17'd0; b64_v[j] = 17'd0;
      end

      for (int g = 0; g < 4; g++) begin
        logic is16_g, is8_g, is32_g, is64_g;
        is16_g = (g == 0) ? ex0_mul_is16_e : ((g == 1) ? !ex0_mul_is16_n_e : 1'b0);
        is8_g  = (g < 2)  ? ex0_mul_is8_e  : !ex0_mul_is8_n_e;
        is32_g = (g < 2)  ? ex0_mul_is32_e : !ex0_mul_is32_n_e;
        is64_g = (g < 2)  ? ex0_mul_is64_e : !ex0_mul_is64_n_e;

        va32 = ma_src[g*32 +: 32];
        vb32 = mb_src[g*32 +: 32];
        a32_v[0] = {1'b0, va32[15:0]};               b32_v[0] = {1'b0, vb32[15:0]};
        a32_v[1] = {1'b0, va32[15:0]};               b32_v[1] = {b_sgn & vb32[31], vb32[31:16]};
        a32_v[2] = {a_sgn & va32[31], va32[31:16]};  b32_v[2] = {1'b0, vb32[15:0]};
        a32_v[3] = {a_sgn & va32[31], va32[31:16]};  b32_v[3] = {b_sgn & vb32[31], vb32[31:16]};

        va64_32 = g[1] ? a64[63:32] : a64[31:0];
        vb64_32 = g[0] ? b64[63:32] : b64[31:0];
        ga_sgn  = g[1] ? a_sgn : 1'b0;
        gb_sgn  = g[0] ? b_sgn : 1'b0;
        a64_v[0] = {1'b0, va64_32[15:0]};                  b64_v[0] = {1'b0, vb64_32[15:0]};
        a64_v[1] = {1'b0, va64_32[15:0]};                  b64_v[1] = {gb_sgn & vb64_32[31], vb64_32[31:16]};
        a64_v[2] = {ga_sgn & va64_32[31], va64_32[31:16]}; b64_v[2] = {1'b0, vb64_32[15:0]};
        a64_v[3] = {ga_sgn & va64_32[31], va64_32[31:16]}; b64_v[3] = {gb_sgn & vb64_32[31], vb64_32[31:16]};

        for (int j = 0; j < 4; j++) begin
          va8  = ma_src[(g*4 + j)*8 +: 8];
          vb8  = mb_src[(g*4 + j)*8 +: 8];
          a8_v = {{9{a_sgn & va8[7]}}, va8};
          b8_v = {{9{b_sgn & vb8[7]}}, vb8};

          if (g < 2) begin
            va16  = ma_src[(g*4 + j)*16 +: 16];
            vb16  = mb_src[(g*4 + j)*16 +: 16];
            a16_v = {a_sgn & va16[15], va16};
            b16_v = {b_sgn & vb16[15], vb16};
            mul_a_c[g*4 + j] = $signed(({17{is16_g}} & a16_v)    | ({17{is8_g}} & a8_v) |
                                       ({17{is32_g}} & a32_v[j]) | ({17{is64_g}} & a64_v[j]));
            mul_b_c[g*4 + j] = $signed(({17{is16_g}} & b16_v)    | ({17{is8_g}} & b8_v) |
                                       ({17{is32_g}} & b32_v[j]) | ({17{is64_g}} & b64_v[j]));
          end else begin
            mul_a_c[g*4 + j] = $signed(({17{is8_g}} & a8_v) | ({17{is32_g}} & a32_v[j]) | ({17{is64_g}} & a64_v[j]));
            mul_b_c[g*4 + j] = $signed(({17{is8_g}} & b8_v) | ({17{is32_g}} & b32_v[j]) | ({17{is64_g}} & b64_v[j]));
          end
        end
      end

      for (int k = 0; k < 16; k++) begin
        ex1_comb_pp_c[ln][k] = mul_a_c[k] * mul_b_c[k];
      end
    end

    // ------------------------------------------------------------------ 5c. EX2 Single-CPA Wallace/CSA Mul Combine + Folded MAC (FF-to-FF from EX1!)
    logic [127:0] ln_ex2_pre_merge_c;
    logic [6:0]   ln_ex2_ebase_c;
    always_comb begin : ln_ex2_comb
      logic [127:0] mul_res_v, addend_v;
      logic         is_mul_hi, is_mac_add, is_mac_sub, is_madd_f;
      logic [63:0]  mul64_val, a64;
      logic [31:0]  p0_32, p1_32, a32;
      logic [15:0]  p16, a16;
      logic [7:0]   p8, a8;
      logic [63:0]  t32_0, t32_1, t32_2, t32_3;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [63:0]  p64_hi_w;
      logic [127:0] p128_hi_w;
      /* verilator lint_on UNUSEDSIGNAL */
      csa64_t       c32_1, c32_2, m64_1, m64_2;
      csa32_t       m32_1, m32_2;
      logic [31:0]  s32_e, c32_e, a32_e, k32_e, p32_lo_mac;
      logic [127:0] t128 [16];
      logic [127:0] l1 [11], l2 [8], l3 [6], l4 [4], l5 [3];
      csa128_t      w1a, w1b, w1c, w1d, w1e, w2a, w2b, w2c, w3a, w3b, w4a, w4b, w5a, w6a;
      logic [63:0]  s64_e, c64_e, a64_e, k64_e, p64_lo_mac;

      is_mul_hi  = (ln_ex1_op_q == VOP_MULH) || (ln_ex1_op_q == VOP_MULHU) || (ln_ex1_op_q == VOP_MULHSU);
      is_mac_add = (ln_ex1_op_q == VOP_MACC) || (ln_ex1_op_q == VOP_MADD);
      is_mac_sub = (ln_ex1_op_q == VOP_NMSAC) || (ln_ex1_op_q == VOP_NMSUB);
      is_madd_f  = (ln_ex1_op_q == VOP_MADD) || (ln_ex1_op_q == VOP_NMSUB);
      addend_v   = is_madd_f ? ln_ex1_vs2_q : ln_ex1_vd_old_q;

      mul_res_v  = 128'd0;
      mul64_val  = 64'd0;
      a64        = 64'd0;
      p0_32      = 32'd0;
      p1_32      = 32'd0;
      a32        = 32'd0;
      p16        = 16'd0;
      a16        = 16'd0;
      p8         = 8'd0;
      a8         = 8'd0;
      t32_0 = 64'd0; t32_1 = 64'd0; t32_2 = 64'd0; t32_3 = 64'd0; p64_hi_w = 64'd0;
      c32_1 = '0; c32_2 = '0; m64_1 = '0; m64_2 = '0; m32_1 = '0; m32_2 = '0;
      s32_e = 32'd0; c32_e = 32'd0; a32_e = 32'd0; k32_e = 32'd0; p32_lo_mac = 32'd0;
      for (int k = 0; k < 16; k++) t128[k] = 128'd0;
      for (int k = 0; k < 11; k++) l1[k]   = 128'd0;
      for (int k = 0; k < 8;  k++) l2[k]   = 128'd0;
      for (int k = 0; k < 6;  k++) l3[k]   = 128'd0;
      for (int k = 0; k < 4;  k++) l4[k]   = 128'd0;
      for (int k = 0; k < 3;  k++) l5[k]   = 128'd0;
      w1a = '0; w1b = '0; w1c = '0; w1d = '0; w1e = '0;
      w2a = '0; w2b = '0; w2c = '0; w3a = '0; w3b = '0;
      w4a = '0; w4b = '0; w5a = '0; w6a = '0;
      p128_hi_w = 128'd0;
      s64_e = 64'd0; c64_e = 64'd0; a64_e = 64'd0; k64_e = 64'd0; p64_lo_mac = 64'd0;

      if (ln_ex1_op_q == VOP_DOT_I16S) begin
        for (int e = 0; e < 4; e++) begin
          p0_32 = ex1_pp_q[ln][e*2 + 0][31:0];
          p1_32 = ex1_pp_q[ln][e*2 + 1][31:0];
          mul_res_v[e*32 +: 32] = p0_32 + p1_32;
        end
      end else if (ln_ex1_sew_q == 2'd0) begin
        for (int e = 0; e < 16; e++) begin
          p8 = is_mul_hi ? ex1_pp_q[ln][e][15:8] : ex1_pp_q[ln][e][7:0];
          a8 = addend_v[e*8 +: 8];
          if (is_mac_add)      mul_res_v[e*8 +: 8] = a8 + p8;
          else if (is_mac_sub) mul_res_v[e*8 +: 8] = a8 - p8;
          else                 mul_res_v[e*8 +: 8] = p8;
        end
      end else if (ln_ex1_sew_q == 2'd1) begin
        for (int e = 0; e < 8; e++) begin
          p16 = is_mul_hi ? ex1_pp_q[ln][e][31:16] : ex1_pp_q[ln][e][15:0];
          a16 = addend_v[e*16 +: 16];
          if (is_mac_add)      mul_res_v[e*16 +: 16] = a16 + p16;
          else if (is_mac_sub) mul_res_v[e*16 +: 16] = a16 - p16;
          else                 mul_res_v[e*16 +: 16] = p16;
        end
      end else if (ln_ex1_sew_q == 2'd2) begin
        // 4 x 32-bit products via 3:2 CSA + single CPA (eliminates serial MUL+MAC adders!)
        for (int g = 0; g < 4; g++) begin
          t32_0 = {{30{ex1_pp_q[ln][g*4+0][33]}}, ex1_pp_q[ln][g*4+0]};
          t32_1 = {{14{ex1_pp_q[ln][g*4+1][33]}}, ex1_pp_q[ln][g*4+1], 16'd0};
          t32_2 = {{14{ex1_pp_q[ln][g*4+2][33]}}, ex1_pp_q[ln][g*4+2], 16'd0};
          t32_3 = {ex1_pp_q[ln][g*4+3][31:0], 32'd0};
          c32_1 = csa3_64(t32_0, t32_1, t32_2);
          c32_2 = csa3_64(c32_1.s, c32_1.c, t32_3);
          p64_hi_w = c32_2.s + c32_2.c;

          a32   = addend_v[g*32 +: 32];
          s32_e = is_mac_sub ? ~c32_1.s[31:0] : c32_1.s[31:0];
          c32_e = is_mac_sub ? ~c32_1.c[31:0] : c32_1.c[31:0];
          a32_e = (is_mac_add || is_mac_sub) ? a32 : 32'd0;
          k32_e = is_mac_sub ? 32'd2 : 32'd0;
          m32_1 = csa3_32(s32_e, c32_e, a32_e);
          m32_2 = csa3_32(m32_1.s, m32_1.c, k32_e);
          p32_lo_mac = m32_2.s + m32_2.c;

          mul_res_v[g*32 +: 32] = is_mul_hi ? p64_hi_w[63:32] : p32_lo_mac;
        end
      end else begin
        // 64-bit product via 6-level Wallace 3:2 CSA tree + single CPA (cuts 3 serial CPAs -> 1!)
        t128[0]  = {{94{ex1_pp_q[ln][0][33]}},  ex1_pp_q[ln][0]};
        t128[1]  = {{78{ex1_pp_q[ln][1][33]}},  ex1_pp_q[ln][1],  16'd0};
        t128[2]  = {{78{ex1_pp_q[ln][2][33]}},  ex1_pp_q[ln][2],  16'd0};
        t128[3]  = {{62{ex1_pp_q[ln][3][33]}},  ex1_pp_q[ln][3],  32'd0};
        t128[4]  = {{62{ex1_pp_q[ln][4][33]}},  ex1_pp_q[ln][4],  32'd0};
        t128[5]  = {{46{ex1_pp_q[ln][5][33]}},  ex1_pp_q[ln][5],  48'd0};
        t128[6]  = {{46{ex1_pp_q[ln][6][33]}},  ex1_pp_q[ln][6],  48'd0};
        t128[7]  = {{30{ex1_pp_q[ln][7][33]}},  ex1_pp_q[ln][7],  64'd0};
        t128[8]  = {{62{ex1_pp_q[ln][8][33]}},  ex1_pp_q[ln][8],  32'd0};
        t128[9]  = {{46{ex1_pp_q[ln][9][33]}},  ex1_pp_q[ln][9],  48'd0};
        t128[10] = {{46{ex1_pp_q[ln][10][33]}}, ex1_pp_q[ln][10], 48'd0};
        t128[11] = {{30{ex1_pp_q[ln][11][33]}}, ex1_pp_q[ln][11], 64'd0};
        t128[12] = {{30{ex1_pp_q[ln][12][33]}}, ex1_pp_q[ln][12], 64'd0};
        t128[13] = {{14{ex1_pp_q[ln][13][33]}}, ex1_pp_q[ln][13], 80'd0};
        t128[14] = {{14{ex1_pp_q[ln][14][33]}}, ex1_pp_q[ln][14], 80'd0};
        t128[15] = {ex1_pp_q[ln][15][31:0], 96'd0};

        // Level 1: 16 -> 11
        w1a = csa3_128(t128[0],  t128[1],  t128[2]);
        w1b = csa3_128(t128[3],  t128[4],  t128[5]);
        w1c = csa3_128(t128[6],  t128[7],  t128[8]);
        w1d = csa3_128(t128[9],  t128[10], t128[11]);
        w1e = csa3_128(t128[12], t128[13], t128[14]);
        l1[0] = w1a.s; l1[1] = w1a.c; l1[2] = w1b.s; l1[3] = w1b.c;
        l1[4] = w1c.s; l1[5] = w1c.c; l1[6] = w1d.s; l1[7] = w1d.c;
        l1[8] = w1e.s; l1[9] = w1e.c; l1[10] = t128[15];

        // Level 2: 11 -> 8
        w2a = csa3_128(l1[0], l1[1], l1[2]);
        w2b = csa3_128(l1[3], l1[4], l1[5]);
        w2c = csa3_128(l1[6], l1[7], l1[8]);
        l2[0] = w2a.s; l2[1] = w2a.c; l2[2] = w2b.s; l2[3] = w2b.c;
        l2[4] = w2c.s; l2[5] = w2c.c; l2[6] = l1[9]; l2[7] = l1[10];

        // Level 3: 8 -> 6
        w3a = csa3_128(l2[0], l2[1], l2[2]);
        w3b = csa3_128(l2[3], l2[4], l2[5]);
        l3[0] = w3a.s; l3[1] = w3a.c; l3[2] = w3b.s; l3[3] = w3b.c;
        l3[4] = l2[6]; l3[5] = l2[7];

        // Level 4: 6 -> 4
        w4a = csa3_128(l3[0], l3[1], l3[2]);
        w4b = csa3_128(l3[3], l3[4], l3[5]);
        l4[0] = w4a.s; l4[1] = w4a.c; l4[2] = w4b.s; l4[3] = w4b.c;

        // Level 5: 4 -> 3
        w5a = csa3_128(l4[0], l4[1], l4[2]);
        l5[0] = w5a.s; l5[1] = w5a.c; l5[2] = l4[3];

        // Level 6: 3 -> 2
        w6a = csa3_128(l5[0], l5[1], l5[2]);

        p128_hi_w = w6a.s + w6a.c;

        a64   = ln_ex1_mul64_hi_q ? addend_v[127:64] : addend_v[63:0];
        s64_e = is_mac_sub ? ~w6a.s[63:0] : w6a.s[63:0];
        c64_e = is_mac_sub ? ~w6a.c[63:0] : w6a.c[63:0];
        a64_e = (is_mac_add || is_mac_sub) ? a64 : 64'd0;
        k64_e = is_mac_sub ? 64'd2 : 64'd0;
        m64_1 = csa3_64(s64_e, c64_e, a64_e);
        m64_2 = csa3_64(m64_1.s, m64_1.c, k64_e);
        p64_lo_mac = m64_2.s + m64_2.c;

        mul64_val = is_mul_hi ? p128_hi_w[127:64] : p64_lo_mac;
        mul_res_v = {mul64_val, mul64_lo_res_q[ln]};
      end

      ex2_mul64_elem_c[ln] = mul64_val;
      ln_ex2_pre_merge_c   = ln_ex1_is_mul_q ? mul_res_v : ln_ex1_alu_data_q;

      unique case (ex1_sew_q)
        2'd0: ln_ex2_ebase_c = ex1_elem_base_q + 7'(LANE_ELEM_OFF_8);
        2'd1: ln_ex2_ebase_c = ex1_elem_base_q + 7'(LANE_ELEM_OFF_16);
        2'd2: ln_ex2_ebase_c = ex1_elem_base_q + 7'(LANE_ELEM_OFF_32);
        2'd3: ln_ex2_ebase_c = ex1_elem_base_q + 7'(LANE_ELEM_OFF_64);
      endcase
    end

    // ------------------------------------------------------------------ 5d. EX3 Mask/Tail Merge (FF-to-FF from EX2 into rsp!)
    always_comb begin : ln_ex3_mask_tail
      logic [15:0] cmp_m_merged;
      cmp_m_merged = apply_mask_dest16(
          ln_ex2_alu_mask_q,
          ln_ex2_vd_old_q[15:0],
          ln_ex2_mask_q,
          ln_ex2_mask_en_q, ln_ex2_vta_q, ln_ex2_vma_q,
          ln_ex2_vl_q, ln_ex2_vstart_q, ln_ex2_ebase_q, ln_ex2_sew_q
      );

      ex3_final_mask_c[ln*16 +: 16] = cmp_m_merged;
      if (ln_ex2_is_cmp_q && !ln_ex2_is_wasm_q) begin
        ex3_final_data_c[ln*128 +: 128] = {112'd0, cmp_m_merged};
      end else begin
        ex3_final_data_c[ln*128 +: 128] = apply_mask_tail128(
            ln_ex2_data_q,
            ln_ex2_vd_old_q,
            ln_ex2_mask_q,
            ln_ex2_mask_en_q && !ln_ex2_op_is_merge_q,
            ln_ex2_vta_q, ln_ex2_vma_q,
            ln_ex2_vl_q, ln_ex2_vstart_q, ln_ex2_ebase_q, ln_ex2_sew_q, ln_ex2_is_wasm_q
        );
      end
    end

    // Per-lane functionally distinct clock-enables (prevent Yosys opt_merge across units & lanes!)
    logic ln_ex0_lane_en_c;
    logic ln_ex0_alu_en_c, ln_ex0_alu_ctrl_en_c, ln_ex0_shf_ctrl_en_c;
    logic ln_ex0_zvbb_ctrl_en_c, ln_ex0_mul_ctrl_en_c;
    logic ln_ex1_lane_en_c, ln_ex2_lane_en_c;
    logic ln_ex1_alu_en_c, ln_ex1_pp_lo_en_c, ln_ex1_pp_hi_en_c, ln_ex1_vs2_en_c;

    assign ln_ex0_lane_en_c      = (ln == 0) ? (!int_stall_c) : ex0_en_c;
    assign ln_ex0_alu_en_c       = ln_ex0_lane_en_c && !int_iss_is_mul_c;
    assign ln_ex0_alu_ctrl_en_c  = ln_ex0_lane_en_c && (iss_res_sel_c == 3'd0);
    assign ln_ex0_shf_ctrl_en_c  = ln_ex0_lane_en_c && (iss_res_sel_c == 3'd2);
    assign ln_ex0_zvbb_ctrl_en_c = ln_ex0_lane_en_c && ((iss_res_sel_c == 3'd3) || (iss_res_sel_c == 3'd5));
    assign ln_ex0_mul_ctrl_en_c  = ln_ex0_lane_en_c && int_iss_is_mul_c;

    assign ln_ex1_lane_en_c      = (ln == 0) ? ex1_en_c : (!int_stall_c);
    assign ln_ex1_alu_en_c       = ln_ex1_lane_en_c && !ex0_is_mul_q;
    assign ln_ex1_pp_lo_en_c     = ln_ex1_lane_en_c &&  ex0_is_mul_q;
    assign ln_ex1_pp_hi_en_c     = ln_ex1_lane_en_c &&  ex0_is_mul_q && ex0_mul_is16_n_e;
    assign ln_ex1_vs2_en_c       = ln_ex1_lane_en_c &&  ex0_mul_madd_e;

    assign ln_ex2_lane_en_c      = (ln == 0) ? ex2_en_c : (!int_stall_c);

    // Per-lane clock-only unreset pipeline registers for EX0 / EX1 / EX2 + 16x(17x17) PP
    // (Per-unit functional enables + per-lane enable/polarity prevent ALL cross-unit & cross-lane merges!)
    always_ff @(posedge clk_i) begin : ln_pipe_dp_ff
      if (ln_ex0_alu_en_c) begin
        ln_ex0_alu_a_q     <= ln_iss_alu_a_c;
        ln_ex0_alu_b_eff_q <= ln_iss_alu_b_eff_c;
      end
      if (ln_ex0_lane_en_c) begin
        ln_ex0_vs2_q           <= ln_iss_vs2_c;
        ln_ex0_mask_q          <= int_iss_mask_c[ln*16 +: 16];
        ln_ex0_op_q            <= int_iss_meta_c.op      ^ {6{LN_INV}};
        ln_ex0_vxrm_q          <= int_iss_meta_c.vxrm    ^ {2{LN_INV}};
        ln_ex0_fp_fmt_q        <= int_iss_meta_c.fp_fmt  ^ {2{LN_INV}};
        ln_ex0_mask_en_q       <= int_iss_meta_c.mask_en ^ LN_INV;
        ln_ex0_is_wasm_q       <= int_iss_meta_c.is_wasm ^ LN_INV;
        ln_ex0_is_fp_q         <= int_iss_meta_c.is_fp   ^ LN_INV;
        ln_ex0_res_sel_q       <= iss_res_sel_c          ^ {3{LN_INV}};
        ln_ex0_is_shuffle_q    <= iss_is_shuffle_c       ^ LN_INV;
      end
      if (ln_ex0_alu_ctrl_en_c) begin
        ln_ex0_alu_sew_oh_q    <= iss_sew_oh_c           ^ {3{LN_INV}};
        ln_ex0_alu_lnk_q       <= iss_alu_lnk_c          ^ {3{LN_INV}};
        ln_ex0_alu_is_sub_q    <= iss_alu_is_sub_c       ^ LN_INV;
        ln_ex0_alu_is_signed_q <= iss_alu_is_signed_c    ^ LN_INV;
        ln_ex0_alu_is_cmp_q    <= iss_alu_is_cmp_c       ^ LN_INV;
        ln_ex0_alu_is_minmax_q <= iss_alu_is_minmax_c    ^ LN_INV;
        ln_ex0_alu_is_min_q    <= iss_alu_is_min_c       ^ LN_INV;
        ln_ex0_alu_is_sat_q    <= iss_alu_is_sat_c       ^ LN_INV;
        ln_ex0_alu_is_avg_q    <= iss_alu_is_avg_c       ^ LN_INV;
        ln_ex0_alu_is_abs_q    <= iss_alu_is_abs_c       ^ LN_INV;
        ln_ex0_alu_is_saddu_q  <= iss_alu_is_saddu_c     ^ LN_INV;
        ln_ex0_alu_is_ssubu_q  <= iss_alu_is_ssubu_c     ^ LN_INV;
      end
      if (ln_ex0_shf_ctrl_en_c) begin
        ln_ex0_shf_sew_n_q     <= (~int_iss_meta_c.sew)  ^ {2{LN_INV}};
        ln_ex0_shf_is_left_q   <= iss_shf_is_left_c      ^ LN_INV;
        ln_ex0_shf_is_rot_q    <= iss_shf_is_rot_c       ^ LN_INV;
        ln_ex0_shf_is_arith_q  <= iss_shf_is_arith_c     ^ LN_INV;
      end
      if (ln_ex0_zvbb_ctrl_en_c) begin
        ln_ex0_zvbb_sew_oh_n_q <= (~iss_sew_oh_c)        ^ {3{LN_INV}};
        ln_ex0_zvbb_lnk_q      <= iss_alu_lnk_c          ^ {3{LN_INV}};
      end
      if (ln_ex0_mul_ctrl_en_c) begin
        ln_ex0_mul64_hi_q      <= int_iss_is_mul64_hi_c  ^ LN_INV;
        ln_ex0_mul_is16_q      <= iss_mul_is16_c         ^ LN_INV;
        ln_ex0_mul_is16_n_q    <= (!iss_mul_is16_c)      ^ LN_INV;
        ln_ex0_mul_is8_q       <= iss_mul_is8_c          ^ LN_INV;
        ln_ex0_mul_is8_n_q     <= (!iss_mul_is8_c)       ^ LN_INV;
        ln_ex0_mul_is32_q      <= iss_mul_is32_c         ^ LN_INV;
        ln_ex0_mul_is32_n_q    <= (!iss_mul_is32_c)      ^ LN_INV;
        ln_ex0_mul_is64_q      <= iss_mul_is64_c         ^ LN_INV;
        ln_ex0_mul_is64_n_q    <= (!iss_mul_is64_c)      ^ LN_INV;
        ln_ex0_mul_asgn_q      <= iss_mul_asgn_c         ^ LN_INV;
        ln_ex0_mul_bsgn_q      <= iss_mul_bsgn_c         ^ LN_INV;
        ln_ex0_mul_madd_q      <= iss_mul_madd_c         ^ LN_INV;
      end
      if (ex0_en_c) begin
        ln_ex0_vs1_q    <= ln_iss_vs1_c;
        ln_ex0_vd_old_q <= int_iss_vd_old_c[ln*128 +: 128];
      end

      if (ln_ex1_alu_en_c) begin
        ln_ex1_alu_data_q <= ln_ex1_alu_data_c;
        ln_ex1_alu_mask_q <= ln_ex1_alu_mask_c;
      end
      if (ln_ex1_vs2_en_c) begin
        ln_ex1_vs2_q <= ln_ex0_vs2_q;
      end
      if (ln_ex1_lane_en_c) begin
        ln_ex1_vd_old_q   <= ln_ex0_vd_old_q;
        ln_ex1_mask_q     <= ln_ex0_mask_q;
        ln_ex1_op_q       <= ex0_op_e;
        ln_ex1_sew_q      <= ex0_sew_q;
        ln_ex1_is_mul_q   <= ex0_is_mul_q;
        ln_ex1_mul64_hi_q <= ex0_mul64_hi_q;
      end
      if (ln_ex1_pp_lo_en_c) for (int k = 0; k < 8;  k++) ex1_pp_q[ln][k] <= ex1_comb_pp_c[ln][k];
      if (ln_ex1_pp_hi_en_c) for (int k = 8; k < 16; k++) ex1_pp_q[ln][k] <= ex1_comb_pp_c[ln][k];

      if (!int_stall_c) begin
        ln_ex2_data_q     <= ln_ex2_pre_merge_c;
        ln_ex2_alu_mask_q <= ln_ex1_alu_mask_q;
      end
      if (ln_ex2_lane_en_c) begin
        ln_ex2_vd_old_q      <= ln_ex1_vd_old_q;
        ln_ex2_mask_q        <= ln_ex1_mask_q;
        ln_ex2_sew_q         <= ex1_sew_q;
        ln_ex2_vta_q         <= ex1_vta_q;
        ln_ex2_vma_q         <= ex1_vma_q;
        ln_ex2_mask_en_q     <= ex1_mask_en_q;
        ln_ex2_op_is_merge_q <= ex1_op_is_merge_q;
        ln_ex2_is_cmp_q      <= ex1_is_cmp_q;
        ln_ex2_is_wasm_q     <= ex1_is_wasm_q;
        ln_ex2_vl_q          <= ex1_vl_q;
        ln_ex2_vstart_q      <= ex1_vstart_q;
        ln_ex2_ebase_q       <= ln_ex2_ebase_c;
      end
    end

    // ------------------------------------------------------------------ 5e. 2x mosaic_fpu per 128b Lane (FP64/FP32/Zvfh/Zvfbfwma)
    logic [127:0] fp_ln_vs2_c, fp_ln_vs1_raw_c, fp_ln_vs1_c, fp_ln_vd_old_c;
    assign fp_ln_vs2_c     = fp_iss_vs2_c[ln*128 +: 128];
    assign fp_ln_vs1_raw_c = fp_iss_vs1_c[ln*128 +: 128];
    assign fp_ln_vd_old_c  = fp_iss_vd_old_c[ln*128 +: 128];

    always_comb begin : fp_splat_vs1
      if (fp_iss_meta_c.form == FORM_VV) begin
        fp_ln_vs1_c = fp_ln_vs1_raw_c;
      end else if (fp_iss_dec_c.is_bf16_wma) begin
        fp_ln_vs1_c = {8{fp_iss_meta_c.scalar[15:0]}};
      end else if (fp_iss_dec_c.is_wide32_64) begin
        fp_ln_vs1_c = {4{fp_iss_meta_c.scalar[31:0]}};
      end else if (fp_iss_meta_c.fp_fmt == FP_FMT_D) begin
        fp_ln_vs1_c = {2{fp_iss_meta_c.scalar}};
      end else if (fp_iss_meta_c.fp_fmt == FP_FMT_S) begin
        fp_ln_vs1_c = {4{fp_iss_meta_c.scalar[31:0]}};
      end else begin
        fp_ln_vs1_c = {8{fp_iss_meta_c.scalar[15:0]}};
      end
    end

    for (genvar f = 0; f < 2; f++) begin : g_fpu
      logic [63:0] elem_vs2_c, elem_vs1_c, elem_vd_c;
      logic [63:0] fpu_a_c, fpu_b_c, fpu_c_c;

      // Extract the f-th element (f=0,1) for the current beat `fp_iss_beat_c` -> registers into fp_ex0_*_q!
      always_comb begin : fp_elem_extract
        logic [2:0] e_idx;
        e_idx      = {fp_iss_beat_c, f[0]};
        elem_vs2_c = 64'd0;
        elem_vs1_c = 64'd0;
        elem_vd_c  = 64'd0;

        if (fp_iss_dec_c.is_bf16_wma) begin
          logic [1:0] e4;
          e4         = {fp_iss_beat_c[0], f[0]};
          elem_vs2_c = {32'd0, fp_ln_vs2_c[e4*16 +: 16], 16'h0000};
          elem_vs1_c = {32'd0, fp_ln_vs1_c[e4*16 +: 16], 16'h0000};
          elem_vd_c  = {32'd0, fp_ln_vd_old_c[e4*32 +: 32]};
        end else if (fp_iss_dec_c.is_wide32_64) begin
          elem_vs2_c = (fp_iss_meta_c.form == 2'd3)
                       ? fp_ln_vs2_c[f*64 +: 64]
                       : f32_to_f64_exact(fp_ln_vs2_c[f*32 +: 32]);
          elem_vs1_c = f32_to_f64_exact(fp_ln_vs1_c[f*32 +: 32]);
          elem_vd_c  = fp_ln_vd_old_c[f*64 +: 64];
        end else if (fp_iss_dec_c.is_widen_cvt) begin
          if (fp_iss_meta_c.sew == 2'd1) begin
            logic [1:0] e4;
            e4         = {fp_iss_beat_c[0], f[0]};
            elem_vs2_c = {48'd0, fp_ln_vs2_c[e4*16 +: 16]};
          end else begin
            elem_vs2_c = {32'd0, fp_ln_vs2_c[f*32 +: 32]};
          end
        end else if (fp_iss_dec_c.is_narrow) begin
          if (fp_iss_meta_c.sew == 2'd1) begin
            logic [1:0] e4;
            e4         = {fp_iss_beat_c[0], f[0]};
            elem_vs2_c = {32'd0, fp_ln_vs2_c[e4*32 +: 32]};
          end else begin
            elem_vs2_c = fp_ln_vs2_c[f*64 +: 64];
          end
        end else begin
          unique case (fp_iss_meta_c.fp_fmt)
            FP_FMT_D: begin
              elem_vs2_c = fp_ln_vs2_c[f*64 +: 64];
              elem_vs1_c = fp_ln_vs1_c[f*64 +: 64];
              elem_vd_c  = fp_ln_vd_old_c[f*64 +: 64];
            end
            FP_FMT_S: begin
              logic [1:0] e4;
              e4         = {fp_iss_beat_c[0], f[0]};
              elem_vs2_c = {32'd0, fp_ln_vs2_c[e4*32 +: 32]};
              elem_vs1_c = {32'd0, fp_ln_vs1_c[e4*32 +: 32]};
              elem_vd_c  = {32'd0, fp_ln_vd_old_c[e4*32 +: 32]};
            end
            default: begin
              elem_vs2_c = {48'd0, fp_ln_vs2_c[e_idx*16 +: 16]};
              elem_vs1_c = {48'd0, fp_ln_vs1_c[e_idx*16 +: 16]};
              elem_vd_c  = {48'd0, fp_ln_vd_old_c[e_idx*16 +: 16]};
            end
          endcase
        end

        fpu_c_c = 64'd0;
        if (fp_iss_dec_c.is_unary_vs2) begin
          fpu_a_c = elem_vs2_c;
          fpu_b_c = 64'd0;
        end else if (fp_iss_dec_c.is_fma_acc) begin
          fpu_a_c = elem_vs1_c;
          fpu_b_c = elem_vs2_c;
          fpu_c_c = elem_vd_c;
        end else if (fp_iss_dec_c.is_fma_madd) begin
          fpu_a_c = elem_vs1_c;
          fpu_b_c = elem_vd_c;
          fpu_c_c = elem_vs2_c;
        end else if (fp_iss_dec_c.swap_ab) begin
          fpu_a_c = elem_vs2_c;
          fpu_b_c = elem_vs1_c;
        end else begin
          fpu_a_c = elem_vs1_c;
          fpu_b_c = elem_vs2_c;
        end
      end

      assign fp_iss_a_c[ln][f] = fpu_a_c;
      assign fp_iss_b_c[ln][f] = fpu_b_c;
      assign fp_iss_c_c[ln][f] = fpu_c_c;

      // Per-FPU independent enable for fp_ex0 control + operand registers (kills cross-FPU src_fmt fanout!)
      always_ff @(posedge clk_i) begin : fp_ex0_op_ff
        if (!fp_ex0_valid_q || fpu_req_ready_v[ln*2 + f]) begin
          fp_ex0_op_q[ln][f]         <= fp_iss_dec_c.fpu_op;
          fp_ex0_fmt_s_q[ln][f]      <= fp_iss_dec_c.fpu_fmt_s;
          fp_ex0_fmt_ext_en_q[ln][f] <= fp_iss_dec_c.fpu_fmt_ext_en;
          fp_ex0_fmt_ext_q[ln][f]    <= fp_iss_dec_c.fpu_fmt_ext;
          fp_ex0_iw_q[ln][f]         <= fp_iss_dec_c.iw;
          fp_ex0_is_sgn_q[ln][f]     <= fp_iss_dec_c.is_sgn;
          fp_ex0_rm_q[ln][f]         <= fp_iss_rm_c;
          fp_ex0_a_q[ln][f]          <= fp_iss_a_c[ln][f];
          fp_ex0_b_q[ln][f]          <= fp_iss_b_c[ln][f];
          fp_ex0_c_q[ln][f]          <= fp_iss_c_c[ln][f];
        end
      end

      /* verilator lint_off PINCONNECTEMPTY */
      mosaic_fpu #(
          .FAST_DIV_SQRT (FAST_DIV_SQRT),
          .PIPE_FMA      (PIPE_FMA),
          .PIPE_FMA_DEEP (PIPE_FMA)
      ) u_fpu (
          .clk_i            (clk_i),
          .rst_i            (rst_i),
          .req_valid_i      (fp_ex0_valid_q && !flush_i),
          .req_ready_o      (fpu_req_ready_v[ln*2 + f]),
          .req_op_i         (fp_ex0_op_q[ln][f]),
          .req_fmt_i        (fp_ex0_fmt_s_q[ln][f]),
          .req_rm_i         (fp_ex0_rm_q[ln][f]),
          .req_iw_i         (fp_ex0_iw_q[ln][f]),
          .req_is_i         (fp_ex0_is_sgn_q[ln][f]),
          .req_a_i          (fp_ex0_a_q[ln][f]),
          .req_b_i          (fp_ex0_b_q[ln][f]),
          .req_c_i          (fp_ex0_c_q[ln][f]),
          .req_rob_index_i  ({VPU128_FPU_ROB_W{1'b0}}),
          .req_rob_gen_i    ({VPU128_FPU_GEN_W{1'b0}}),
          .req_uop_index_i  ({VPU128_FPU_UOP_W{1'b0}}),
          .flush_i          (flush_i),
          .res_valid_o      (fpu_res_valid_v[ln*2 + f]),
          .res_ready_i      (fp_ret_fire_c),
          .res_data_o       (fpu_res_data_v[ln][f]),
          .res_fflags_o     (fpu_res_flags_v[ln][f]),
          .res_rob_index_o  (),
          .res_rob_gen_o    (),
          .res_uop_index_o  (),
          .o_busy           (),
          .o_latency_o      (fpu_lat_v[ln][f]),
          .o_iter           (),
          .o_accepted_ctr   (),
          .o_completed_ctr  (),
          .o_cancelled_ctr  (),
          .o_killed_res_ctr (),
          .fast_div_en_i    (FAST_DIV_SQRT),
          .req_fmt_ext_en_i (fp_ex0_fmt_ext_en_q[ln][f]),
          .req_fmt_ext_i    (fp_ex0_fmt_ext_q[ln][f]),
          .pflush_valid_i   (1'b0),
          .pflush_head_i    ({VPU128_FPU_ROB_W{1'b0}}),
          .pflush_keep_i    ('0)
      );
      /* verilator lint_on PINCONNECTEMPTY */
    end

    // ------------------------------------------------------------------ 5f. FP Beat Retirement, Factored Halfword-Mask Merge & Active-Only fflags
    always_comb begin : fp_ret_lane_comb
      logic [127:0] prev_d, acc_d, beat_val, old_d;
      logic [15:0]  acc_m, v0_m;
      logic [4:0]   beat_fl;
      logic [6:0]   ebase;
      logic [1:0]   dst_sew;
      logic [63:0]  elem_d [2];
      logic [7:0]   wr_h;

      dst_sew = fp_ret_meta_c.dst_sew;
      old_d   = fp_fq_head_vd_q[ln];
      v0_m    = fp_ret_meta_c.mask_bits[ln*16 +: 16];
      prev_d  = (fp_ret_meta_c.beat_is0 && !flush_i) ? old_d       : fp_acc_data_q[ln*128 +: 128];
      acc_m   = (fp_ret_meta_c.beat_is0 && !flush_i) ? old_d[15:0] : fp_acc_mask_q[ln*16 +: 16];
      beat_fl = 5'd0;

      if (fp_ret_meta_c.is_narrow) begin
        ebase = (fp_ret_meta_c.sew == 2'd1)
                ? (fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_32))
                : (fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_64));
      end else begin
        unique case (dst_sew)
          2'd1:    ebase = fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_16);
          2'd2:    ebase = fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_32);
          default: ebase = fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_64);
        endcase
      end

      for (int f = 0; f < 2; f++) begin
        logic [2:0]  local_e;
        logic [7:0]  g_idx;
        logic        pre_vs, in_tl, m_off, is_act, cmp_bit;
        logic [63:0] raw_d, old_e;

        local_e = {fp_ret_meta_c.beat_idx, f[0]};
        g_idx   = {1'b0, ebase} + {5'd0, local_e};
        pre_vs  = !fp_ret_meta_c.is_wasm && (g_idx < {1'b0, fp_ret_meta_c.vstart});
        in_tl   = !fp_ret_meta_c.is_wasm && (g_idx >= fp_ret_meta_c.vl);
        m_off   = !fp_ret_meta_c.is_wasm && !pre_vs && !in_tl &&
                  fp_ret_meta_c.mask_en && !v0_m[{1'b0, local_e}];
        is_act  = fp_ret_meta_c.is_wasm || (!pre_vs && !in_tl && !m_off);

        raw_d   = fpu_res_data_v[ln][f];
        cmp_bit = raw_d[0] ^ fp_ret_meta_c.cmp_inv;

        if (is_act) begin
          beat_fl = beat_fl | fpu_res_flags_v[ln][f];
        end

        if (fp_ret_meta_c.is_cmp) begin
          if (fp_ret_meta_c.is_wasm) begin
            acc_m[{1'b0, local_e}] = cmp_bit;
          end else if (pre_vs) begin
            acc_m[{1'b0, local_e}] = old_d[{4'd0, local_e}];
          end else if (in_tl) begin
            acc_m[{1'b0, local_e}] = fp_ret_meta_c.vta ? 1'b1 : old_d[{4'd0, local_e}];
          end else if (m_off) begin
            acc_m[{1'b0, local_e}] = fp_ret_meta_c.vma ? 1'b1 : old_d[{4'd0, local_e}];
          end else begin
            acc_m[{1'b0, local_e}] = cmp_bit;
          end
        end

        if (dst_sew == 2'd3) begin
          old_e = old_d[f*64 +: 64];
        end else if (dst_sew == 2'd2) begin
          old_e = {32'd0, old_d[{fp_ret_meta_c.beat_idx[0], f[0]}*32 +: 32]};
        end else begin
          old_e = {48'd0, old_d[local_e*16 +: 16]};
        end

        if (fp_ret_meta_c.is_cmp && fp_ret_meta_c.is_wasm) begin
          elem_d[f] = {64{cmp_bit}};
        end else if (pre_vs) begin
          elem_d[f] = old_e;
        end else if (in_tl) begin
          elem_d[f] = fp_ret_meta_c.vta ? 64'hFFFF_FFFF_FFFF_FFFF : old_e;
        end else if (m_off) begin
          elem_d[f] = fp_ret_meta_c.vma ? 64'hFFFF_FFFF_FFFF_FFFF : old_e;
        end else begin
          elem_d[f] = raw_d;
        end
      end

      // Replicate the 2 active elements + 8-bit halfword write mask (cuts beat_idx FO 830 -> <=32!)
      if (dst_sew == 2'd3) begin
        beat_val = {elem_d[1], elem_d[0]};
        wr_h     = 8'hFF;
      end else if (dst_sew == 2'd2) begin
        beat_val = {2{elem_d[1][31:0], elem_d[0][31:0]}};
        wr_h     = fp_ret_meta_c.beat_idx[0] ? 8'hF0 : 8'h0F;
      end else begin
        beat_val = {4{elem_d[1][15:0], elem_d[0][15:0]}};
        unique case (fp_ret_meta_c.beat_idx)
          2'd0: wr_h = 8'b0000_0011;
          2'd1: wr_h = 8'b0000_1100;
          2'd2: wr_h = 8'b0011_0000;
          2'd3: wr_h = 8'b1100_0000;
        endcase
      end

      for (int h = 0; h < 8; h++) begin
        acc_d[h*16 +: 16] = wr_h[h] ? beat_val[h*16 +: 16] : prev_d[h*16 +: 16];
      end

      fp_ret_lane_mask_c[ln*16 +: 16]   = acc_m;
      fp_ret_lane_data_c[ln*128 +: 128] = (fp_ret_meta_c.is_cmp && !fp_ret_meta_c.is_wasm)
                                          ? {112'd0, acc_m} : acc_d;
      fp_ret_lane_flags_v[ln]           = beat_fl;
    end
  end

  // Combine per-lane FP flags
  logic [4:0] fp_ret_flags_comb_c;
  always_comb begin : fp_flags_reduce_comb
    fp_ret_flags_comb_c = (fp_ret_meta_c.beat_idx == 2'd0) ? 5'd0 : fp_acc_flags_q;
    for (int ln = 0; ln < VPU_LANES; ln++) begin
      fp_ret_flags_comb_c = fp_ret_flags_comb_c | fp_ret_lane_flags_v[ln];
    end
  end

  // ==========================================================================
  // 6. Control / Valid / Counter Registers (Cleanly Reset for slang-tidy)
  // ==========================================================================
  logic ex1_ret_to_ex2_c, ex3_ret_fire_c;
  assign ex1_ret_to_ex2_c = ex1_valid_q && !(ex1_is_mul64_q && !ex1_mul64_hi_q);
  assign ex3_ret_fire_c   = ex2_valid_q && !int_stall_c && !flush_i;

  always_ff @(posedge clk_i) begin : ctrl_regs_ff
    if (rst_i) begin
      ex0_valid_q     <= 1'b0;
      ex0_is_mul_q    <= 1'b0;
      ex0_is_mul64_q  <= 1'b0;
      ex0_mul64_hi_q  <= 1'b0;
      ex0_is_cmp_q    <= 1'b0;
      ex0_is_wasm_q   <= 1'b0;
      ex0_illegal_q   <= 1'b0;
      ex0_wr_vrf_q    <= 1'b0;
      ex1_valid_q     <= 1'b0;
      ex1_is_mul64_q  <= 1'b0;
      ex1_mul64_hi_q  <= 1'b0;
      ex1_is_cmp_q    <= 1'b0;
      ex1_is_wasm_q   <= 1'b0;
      ex1_illegal_q   <= 1'b0;
      ex1_wr_vrf_q    <= 1'b0;
      ex2_valid_q     <= 1'b0;
      ex2_is_cmp_q    <= 1'b0;
      ex2_is_wasm_q   <= 1'b0;
      ex2_illegal_q   <= 1'b0;
      ex2_wr_vrf_q    <= 1'b0;
      mul64_hold_q       <= 1'b0;
      mul64_hold_n_q     <= 1'b1;
      fp_hold_q          <= 1'b0;
      fp_hold_n_q        <= 1'b1;
      fp_beat_cur_q      <= 2'd0;
      fp_beat_end_q      <= 2'd0;
      fp_ex0_valid_q     <= 1'b0;
      fp_fq_head_q       <= 4'd0;
      fp_fq_tail_q       <= 4'd0;
      fp_fq_cnt_q        <= 4'd0;
      fp_fq_empty_q      <= 1'b1;
      fp_fq_le1_q        <= 1'b1;
      fp_fq_gt1_q        <= 1'b0;
      fp_fq_next_oh_q    <= FP_FQ_NEXT_OH_INIT;
      fp_fq_next_oh_n_q  <= ~FP_FQ_NEXT_OH_INIT;
      fp_fq_last_q       <= '0;
      fp_ret_beat_last_q <= 1'b0;
      fp_acc_flags_q  <= 5'd0;
      rsp_valid_q     <= 1'b0;
      rsp_is_mask_q   <= 1'b0;
      rsp_fflags_q    <= 5'd0;
      rsp_vxsat_q     <= 1'b0;
      rsp_illegal_q   <= 1'b0;
      rsp_wr_vrf_q    <= 1'b0;
      issue_cnt_q     <= 32'd0;
      retire_cnt_q    <= 32'd0;
      fpu_issue_cnt_q <= 32'd0;
    end else if (flush_i) begin
      ex0_valid_q     <= 1'b0;
      ex0_is_mul_q    <= 1'b0;
      ex0_is_mul64_q  <= 1'b0;
      ex0_mul64_hi_q  <= 1'b0;
      ex0_is_cmp_q    <= 1'b0;
      ex0_is_wasm_q   <= 1'b0;
      ex0_illegal_q   <= 1'b0;
      ex0_wr_vrf_q    <= 1'b0;
      ex1_valid_q     <= 1'b0;
      ex1_is_mul64_q  <= 1'b0;
      ex1_mul64_hi_q  <= 1'b0;
      ex1_is_cmp_q    <= 1'b0;
      ex1_is_wasm_q   <= 1'b0;
      ex1_illegal_q   <= 1'b0;
      ex1_wr_vrf_q    <= 1'b0;
      ex2_valid_q     <= 1'b0;
      ex2_is_cmp_q    <= 1'b0;
      ex2_is_wasm_q   <= 1'b0;
      ex2_illegal_q   <= 1'b0;
      ex2_wr_vrf_q    <= 1'b0;
      mul64_hold_q       <= 1'b0;
      mul64_hold_n_q     <= 1'b1;
      fp_hold_q          <= 1'b0;
      fp_hold_n_q        <= 1'b1;
      fp_beat_cur_q      <= 2'd0;
      fp_beat_end_q      <= 2'd0;
      fp_ex0_valid_q     <= 1'b0;
      fp_fq_head_q       <= 4'd0;
      fp_fq_tail_q       <= 4'd0;
      fp_fq_cnt_q        <= 4'd0;
      fp_fq_empty_q      <= 1'b1;
      fp_fq_le1_q        <= 1'b1;
      fp_fq_gt1_q        <= 1'b0;
      fp_fq_next_oh_q    <= FP_FQ_NEXT_OH_INIT;
      fp_fq_next_oh_n_q  <= ~FP_FQ_NEXT_OH_INIT;
      fp_fq_last_q       <= '0;
      fp_ret_beat_last_q <= 1'b0;
      fp_acc_flags_q  <= 5'd0;
      rsp_valid_q     <= 1'b0;
      rsp_is_mask_q   <= 1'b0;
      rsp_fflags_q    <= 5'd0;
      rsp_vxsat_q     <= 1'b0;
      rsp_illegal_q   <= 1'b0;
      rsp_wr_vrf_q    <= 1'b0;
    end else begin
      // Perf counters
      if (pipe_accept_c) begin
        issue_cnt_q <= issue_cnt_q + 32'd1;
      end
      if (rsp_valid_q && rsp_ready_i) begin
        retire_cnt_q <= retire_cnt_q + 32'd1;
      end
      if (fp_issue_beat_c) begin
        fpu_issue_cnt_q <= fpu_issue_cnt_q + 32'(VPU_LANES * 2);
      end

      // Integer lockstep 4-stage pipeline control (EX0 -> EX1 -> EX2 -> EX3/rsp)
      if (!int_stall_c) begin
        ex2_valid_q   <= ex1_ret_to_ex2_c;
        ex2_is_cmp_q  <= ex1_is_cmp_q;
        ex2_is_wasm_q <= ex1_is_wasm_q;
        ex2_illegal_q <= ex1_illegal_q;
        ex2_wr_vrf_q  <= ex1_wr_vrf_q;

        ex1_valid_q    <= ex0_valid_q;
        ex1_is_mul64_q <= ex0_is_mul64_q;
        ex1_mul64_hi_q <= ex0_mul64_hi_q;
        ex1_is_cmp_q   <= ex0_is_cmp_q;
        ex1_is_wasm_q  <= ex0_is_wasm_q;
        ex1_illegal_q  <= ex0_illegal_q;
        ex1_wr_vrf_q   <= ex0_wr_vrf_q;

        if (int_iss_fire_c) begin
          ex0_valid_q    <= 1'b1;
          ex0_is_mul_q   <= int_iss_is_mul_c;
          ex0_is_mul64_q <= int_iss_is_mul64_c;
          ex0_mul64_hi_q <= int_iss_is_mul64_hi_c;
          ex0_is_cmp_q   <= !int_iss_meta_c.is_fp && is_int_cmp_op(int_iss_meta_c.op);
          ex0_is_wasm_q  <= int_iss_meta_c.is_wasm;
          ex0_illegal_q  <= req_sew_illegal_c && !mul64_hold_q && !rf_valid_q;
          ex0_wr_vrf_q   <= int_iss_meta_c.use_vrf;
          if (!mul64_hold_q && int_iss_is_mul64_c) begin
            mul64_hold_q   <= 1'b1;
            mul64_hold_n_q <= 1'b0;
          end else if (mul64_hold_q) begin
            mul64_hold_q   <= 1'b0;
            mul64_hold_n_q <= 1'b1;
          end
        end else begin
          ex0_valid_q <= 1'b0;
        end
      end

      // FP EX0 decouple valid control
      if (fp_issue_beat_c) begin
        fp_ex0_valid_q <= 1'b1;
      end else if (fp_ex0_can_accept_c) begin
        fp_ex0_valid_q <= 1'b0;
      end

      // FP multi-beat issue hold control
      if (fp_issue_beat_c) begin
        if (fp_iss_beat_c < fp_iss_end_c) begin
          fp_hold_q     <= 1'b1;
          fp_hold_n_q   <= 1'b0;
          fp_beat_cur_q <= fp_iss_beat_c + 2'd1;
          fp_beat_end_q <= fp_iss_end_c;
        end else begin
          fp_hold_q     <= 1'b0;
          fp_hold_n_q   <= 1'b1;
          fp_beat_cur_q <= 2'd0;
          fp_beat_end_q <= 2'd0;
        end
      end

      // FP 10-entry FWFT beat metadata FIFO pointers + one-hot next-head + head beat_last shadow
      if (fp_issue_beat_c) begin
        fp_fq_tail_q               <= (fp_fq_tail_q == 4'(FP_FQ_DEPTH - 1)) ? 4'd0 : (fp_fq_tail_q + 4'd1);
        fp_fq_last_q[fp_fq_tail_q] <= (fp_iss_beat_c == fp_iss_end_c);
      end
      if (fp_ret_fire_c) begin
        logic [3:0] head_next_v;
        head_next_v       = (fp_fq_head_q == 4'(FP_FQ_DEPTH - 1)) ? 4'd0 : (fp_fq_head_q + 4'd1);
        fp_fq_head_q      <= head_next_v;
        fp_fq_next_oh_q   <= {fp_fq_next_oh_q[FP_FQ_DEPTH-2:0],   fp_fq_next_oh_q[FP_FQ_DEPTH-1]};
        fp_fq_next_oh_n_q <= {fp_fq_next_oh_n_q[FP_FQ_DEPTH-2:0], fp_fq_next_oh_n_q[FP_FQ_DEPTH-1]};
        if (fp_fq_le1_q) begin
          fp_ret_beat_last_q <= fp_issue_beat_c ? (fp_iss_beat_c == fp_iss_end_c) : 1'b0;
        end else begin
          fp_ret_beat_last_q <= fp_fq_last_q[head_next_v];
        end
      end else if (fp_issue_beat_c && fp_fq_empty_q) begin
        fp_ret_beat_last_q <= (fp_iss_beat_c == fp_iss_end_c);
      end
      begin : fp_fq_cnt_upd
        logic [3:0] cnt_next_v;
        unique case ({fp_issue_beat_c, fp_ret_fire_c})
          2'b10:   cnt_next_v = fp_fq_cnt_q + 4'd1;
          2'b01:   cnt_next_v = fp_fq_cnt_q - 4'd1;
          default: cnt_next_v = fp_fq_cnt_q;
        endcase
        fp_fq_cnt_q   <= cnt_next_v;
        fp_fq_empty_q <= (cnt_next_v == 4'd0);
        fp_fq_le1_q   <= (cnt_next_v <= 4'd1);
        fp_fq_gt1_q   <= (cnt_next_v >  4'd1);
      end

      if (fp_ret_fire_c) begin
        fp_acc_flags_q <= fp_ret_beat_last_q ? 5'd0 : fp_ret_flags_comb_c;
      end

      // Response channel valid & flags (mutually exclusive Int vs FP retirement)
      if (fp_ret_fire_c && fp_ret_beat_last_q) begin
        rsp_valid_q   <= 1'b1;
        rsp_is_mask_q <= fp_ret_meta_c.is_cmp && !fp_ret_meta_c.is_wasm;
        rsp_fflags_q  <= fp_ret_flags_comb_c;
        rsp_vxsat_q   <= 1'b0;
        rsp_illegal_q <= 1'b0;
        rsp_wr_vrf_q  <= fp_ret_meta_c.wr_vrf;
      end else if (ex3_ret_fire_c) begin
        rsp_valid_q   <= 1'b1;
        rsp_is_mask_q <= ex2_is_cmp_q && !ex2_is_wasm_q;
        rsp_fflags_q  <= 5'd0;
        rsp_vxsat_q   <= ex2_sat_q;
        rsp_illegal_q <= ex2_illegal_q;
        rsp_wr_vrf_q  <= ex2_wr_vrf_q;
      end else if (rsp_ready_i) begin
        rsp_valid_q   <= 1'b0;
      end
    end
  end

  // ==========================================================================
  // 7. Bulk Datapath / Pipeline Payload Registers (Clock-Only, Unreset)
  // ==========================================================================
  always_ff @(posedge clk_i) begin : dp_payload_ff
    // Int EX0 shared metadata
    if (ex0_en_c) begin
      ex0_op_q        <= int_iss_meta_c.op;
      ex0_sew_q       <= int_iss_meta_c.sew;
      ex0_vta_q       <= int_iss_meta_c.vta;
      ex0_vma_q       <= int_iss_meta_c.vma;
      ex0_mask_en_q   <= int_iss_meta_c.mask_en;
      ex0_vl_q        <= int_iss_meta_c.vl;
      ex0_vstart_q    <= int_iss_meta_c.vstart;
      ex0_elem_base_q <= int_iss_meta_c.elem_base;
      ex0_tag_q       <= int_iss_meta_c.tag;
      ex0_vd_q        <= int_iss_meta_c.vd;
    end

    // Low-fanout hold latch (split across mul64_hold_q / mul64_hold_n_q!)
    if (!mul64_hold_q && eff_req_valid_c) begin
      mul64_meta_q <= eff_meta_c;
      mul64_mask_q <= eff_mask_c;
    end
    for (int ln = 0; ln < VPU_LANES; ln++) begin
      if (!mul64_hold_q && !int_stall_c) begin
        mul64_vs2_q[ln*128 +: 128] <= eff_vs2_c[ln*128 +: 128];
      end
      if (mul64_hold_n_q && (eff_meta_c.form == FORM_VV)) begin
        mul64_vs1_q[ln*128 +: 128] <= eff_vs1_c[ln*128 +: 128];
      end
      if (mul64_hold_n_q && !eff_meta_c.is_fp) begin
        mul64_vd_old_q[ln*128 +: 128] <= eff_vd_old_c[ln*128 +: 128];
      end
    end

    // Int EX1 shared metadata + 16x(17x17) partial products
    if (ex1_en_c) begin
      ex1_op_is_merge_q <= (ex0_op_q == VOP_MERGE);
      ex1_sew_q         <= ex0_sew_q;
      ex1_vta_q         <= ex0_vta_q;
      ex1_vma_q         <= ex0_vma_q;
      ex1_mask_en_q     <= ex0_mask_en_q;
      ex1_vl_q          <= ex0_vl_q;
      ex1_vstart_q      <= ex0_vstart_q;
      ex1_elem_base_q   <= ex0_elem_base_q;
      ex1_tag_q         <= ex0_tag_q;
      ex1_vd_q          <= ex0_vd_q;
      ex1_alu_sat_q     <= |ex1_comb_alu_sat_v;

    end

    // Capture SEW64 mul beat 0 low-64b result (guarded by !int_stall_c for lockstep!)
    if (!int_stall_c && ex1_valid_q && ex1_is_mul64_q && !ex1_mul64_hi_q) begin
      for (int ln = 0; ln < VPU_LANES; ln++) begin
        mul64_lo_res_q[ln] <= ex2_mul64_elem_c[ln];
      end
    end

    // Int EX2 shared metadata
    if (ex2_en_c) begin
      ex2_sat_q <= ex1_alu_sat_q;
      ex2_tag_q <= ex1_tag_q;
      ex2_vd_q  <= ex1_vd_q;
    end

    // FP hold payload (split across fp_hold_q / fp_hold_n_q / fp_beat_nz_c -> zero 1100-FO net!)
    if (!fp_hold_q && eff_req_valid_c) begin
      fp_hold_meta_q <= eff_meta_c;
      fp_hold_dec_q  <= eff_fp_dec_c;
      fp_hold_mask_q <= eff_mask_c;
    end
    for (int ln = 0; ln < VPU_LANES; ln++) begin
      if (fp_hold_n_q && fp_ex0_can_accept_c) begin
        fp_hold_vs2_q[ln*128 +: 128] <= fp_eff_vs2_c[ln*128 +: 128];
      end
      if (!fp_beat_nz_c && (eff_meta_c.form == FORM_VV)) begin
        fp_hold_vs1_q[ln*128 +: 128] <= fp_eff_vs1_c[ln*128 +: 128];
      end
      if (!fp_beat_nz_c && eff_meta_c.is_fp) begin
        fp_hold_vd_old_q[ln*128 +: 128] <= fp_eff_vd_old_c[ln*128 +: 128];
      end
    end

    // Push FP beat metadata FIFO + update registered FWFT head cache
    if (fp_issue_beat_c) begin
      fp_fq_ctrl_mem_q[fp_fq_tail_q] <= fp_push_ctrl_c;
      for (int ln = 0; ln < VPU_LANES; ln++) begin
        fp_fq_vd_mem_q[ln][fp_fq_tail_q] <= fp_iss_vd_old_c[ln*128 +: 128];
      end
    end
    if (fp_fq_empty_q || fp_ret_fire_c) begin
      fp_fq_head_ctrl_q <= (fp_fq_le1_q && !flush_i) ? fp_push_ctrl_c : fp_next_ctrl_c;
      for (int ln = 0; ln < VPU_LANES; ln++) begin
        logic fq_take_push_v;
        fq_take_push_v      = (ln == 0) ? (!fp_fq_gt1_q && !flush_i) : (fp_fq_le1_q && !flush_i);
        fp_fq_head_vd_q[ln] <= fq_take_push_v ? fp_iss_vd_old_c[ln*128 +: 128] : fp_next_vd_c[ln];
      end
    end

    // Accumulate multi-beat FP results
    if (fp_ret_fire_c && !fp_ret_beat_last_q) begin
      fp_acc_data_q <= fp_ret_lane_data_c;
      fp_acc_mask_q <= fp_ret_lane_mask_c;
    end

    // Response payload
    if (fp_ret_fire_c && fp_ret_beat_last_q) begin
      rsp_data_q <= fp_ret_lane_data_c;
      rsp_mask_q <= fp_ret_lane_mask_c;
      rsp_tag_q  <= fp_ret_meta_c.tag;
      rsp_vd_q   <= fp_ret_meta_c.vd;
    end else if (ex3_ret_fire_c) begin
      rsp_data_q <= ex3_final_data_c;
      rsp_mask_q <= ex3_final_mask_c;
      rsp_tag_q  <= ex2_tag_q;
      rsp_vd_q   <= ex2_vd_q;
    end
  end

  // ==========================================================================
  // 8. Outputs
  // ==========================================================================
  assign rsp_valid_o       = rsp_valid_q && !flush_i;
  assign rsp_data_o        = rsp_data_q;
  assign rsp_mask_o        = rsp_mask_q;
  assign rsp_is_mask_o     = rsp_is_mask_q;
  assign rsp_fflags_o      = rsp_fflags_q;
  assign rsp_vxsat_o       = rsp_vxsat_q;
  assign rsp_illegal_o     = rsp_illegal_q;
  assign rsp_tag_o         = rsp_tag_q;
  assign rsp_vd_o          = rsp_vd_q;

  assign o_busy_o          = rf_valid_q || rf_need_vd_q || int_pipe_busy_c ||
                             fp_pipe_busy_c || rsp_valid_q;
  assign o_issue_cnt_o     = issue_cnt_q;
  assign o_retire_cnt_o    = retire_cnt_q;
  assign o_fpu_issue_cnt_o = fpu_issue_cnt_q;
  assign o_fpu_latency_o   = fpu_lat_v[0][0];

endmodule : mosaic_vpu_pipe128

`resetall
`default_nettype wire
