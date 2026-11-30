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

  // Exact IEEE-754 FP32 -> FP64 promotion (used for single-pass widening FP32->FP64 ops)
  function automatic logic [63:0] f32_to_f64_exact(input logic [31:0] f32);
    logic        s;
    logic [7:0]  e;
    logic [22:0] f;
    logic [4:0]  lz;
    logic [22:0] norm_f;
    logic [10:0] e64;
    logic [51:0] f64;
    logic [15:0] t16;
    logic [7:0]  t8;
    logic [3:0]  t4;
    logic [1:0]  t2;
    logic        hi16, hi8, hi4, hi2;
    logic [31:0] f32_sh;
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
          // Subnormal FP32 -> normal FP64 via 5-level LZC on {f, 9'd0}
          f32_sh = {f, 9'd0};
          hi16   = |f32_sh[31:16];
          t16    = hi16 ? f32_sh[31:16] : f32_sh[15:0];
          hi8    = |t16[15:8];
          t8     = hi8  ? t16[15:8]     : t16[7:0];
          hi4    = |t8[7:4];
          t4     = hi4  ? t8[7:4]       : t8[3:0];
          hi2    = |t4[3:2];
          t2     = hi2  ? t4[3:2]       : t4[1:0];
          lz     = {!hi16, !hi8, !hi4, !hi2, !t2[1] & t2[0]};
          norm_f = f << (lz + 5'd1);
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

  // Shared 128-bit segmented adder/subtractor/cmp/minmax/sat/avg/abs/neg
  typedef struct packed {
    logic [127:0] data;
    logic [15:0]  mask;
    logic         sat;
  } seg_alu_res_t;

  function automatic seg_alu_res_t exec_seg_alu128(
      input logic [127:0] vs2,
      input logic [127:0] vs1,
      input logic [5:0]   op,
      input logic [1:0]   sew_c,
      input logic [1:0]   vxrm,
      input logic         is_wasm
  );
    seg_alu_res_t res;
    logic         is_sub, is_rsub, is_signed, is_cmp, is_minmax, is_min, is_sat, is_avg;
    logic         is_abs, is_neg;
    logic [127:0] op_a, op_b, sum_v;
    logic [15:0]  b_carry, b_zero;
    logic [15:0]  e_cout, e_ovf, e_sign_s, e_lt_u, e_lt_s;
    logic [15:0]  e_sat_hit;
    logic [127:0] avg_v, sat_v, mm_v, cmp_lane_v;
    logic [15:0]  cmp_bits;
    begin
      res       = '0;
      is_rsub   = (op == VOP_RSUB);
      is_abs    = (op == VOP_ABS);
      is_neg    = (op == VOP_NEG);
      is_cmp    = (op >= VOP_MSEQ) && (op <= VOP_MSGT);
      is_minmax = (op >= VOP_MINU) && (op <= VOP_MAX);
      is_min    = (op == VOP_MINU) || (op == VOP_MIN);
      is_sat    = (op >= VOP_SADDU) && (op <= VOP_SSUB);
      is_avg    = (op >= VOP_AADDU) && (op <= VOP_ASUB);
      is_signed = (op == VOP_MIN) || (op == VOP_MAX) ||
                  (op == VOP_MSLT) || (op == VOP_MSLE) || (op == VOP_MSGT) ||
                  (op == VOP_SADD) || (op == VOP_SSUB) ||
                  (op == VOP_AADD) || (op == VOP_ASUB) || is_abs;
      is_sub    = (op == VOP_SUB) || is_rsub || is_cmp || is_minmax ||
                  (op == VOP_SSUBU) || (op == VOP_SSUB) ||
                  (op == VOP_ASUBU) || (op == VOP_ASUB) || is_neg || is_abs;

      if (is_neg || is_abs) begin
        op_a = 128'd0;
        op_b = vs2;
      end else if (is_rsub) begin
        op_a = vs1;
        op_b = vs2;
      end else begin
        op_a = vs2;
        op_b = vs1;
      end

      // 16 x 8-bit carry-segmented adder chain (ONE shared 128b adder!)
      sum_v   = 128'd0;
      b_carry = 16'd0;
      b_zero  = 16'd0;
      for (int b = 0; b < 16; b++) begin
        logic        cin_b;
        logic        seg_start;
        logic [7:0]  ab, bb, bb_eff;
        logic [8:0]  add9;
        seg_start = (sew_c == 2'd0) ||
                    ((sew_c == 2'd1) && (b[0] == 1'b0)) ||
                    ((sew_c == 2'd2) && (b[1:0] == 2'b00)) ||
                    ((sew_c == 2'd3) && (b[2:0] == 3'b000));
        cin_b  = seg_start ? is_sub : b_carry[b - 1];
        ab     = op_a[b*8 +: 8];
        bb     = op_b[b*8 +: 8];
        bb_eff = is_sub ? ~bb : bb;
        add9   = {1'b0, ab} + {1'b0, bb_eff} + {8'd0, cin_b};
        sum_v[b*8 +: 8] = add9[7:0];
        b_carry[b]      = add9[8];
        b_zero[b]       = (add9[7:0] == 8'd0);
      end

      // Extract per-element flags (packed into indices 0..15 / 0..7 / 0..3 / 0..1)
      e_cout    = 16'd0;
      e_ovf     = 16'd0;
      e_sign_s  = 16'd0;
      e_lt_u    = 16'd0;
      e_lt_s    = 16'd0;
      e_sat_hit = 16'd0;
      cmp_bits  = 16'd0;

      for (int e = 0; e < 16; e++) begin
        logic c_o, sa, sb, ss, eq_e, ltu_e, lts_e, ovf_e, cmp_e;
        if (sew_c == 2'd0) begin
          c_o   = b_carry[e];
          sa    = op_a[e*8 + 7];
          sb    = op_b[e*8 + 7];
          ss    = sum_v[e*8 + 7];
          eq_e  = b_zero[e];
        end else if (sew_c == 2'd1) begin
          int idx2;
          idx2  = (e < 8) ? e : 0;
          c_o   = b_carry[idx2*2 + 1];
          sa    = op_a[idx2*16 + 15];
          sb    = op_b[idx2*16 + 15];
          ss    = sum_v[idx2*16 + 15];
          eq_e  = b_zero[idx2*2] & b_zero[idx2*2 + 1];
        end else if (sew_c == 2'd2) begin
          int idx4;
          idx4  = (e < 4) ? e : 0;
          c_o   = b_carry[idx4*4 + 3];
          sa    = op_a[idx4*32 + 31];
          sb    = op_b[idx4*32 + 31];
          ss    = sum_v[idx4*32 + 31];
          eq_e  = &b_zero[idx4*4 +: 4];
        end else begin
          int idx8;
          idx8  = (e < 2) ? e : 0;
          c_o   = b_carry[idx8*8 + 7];
          sa    = op_a[idx8*64 + 63];
          sb    = op_b[idx8*64 + 63];
          ss    = sum_v[idx8*64 + 63];
          eq_e  = &b_zero[idx8*8 +: 8];
        end
        ovf_e       = is_sub ? ((sa ^ sb) & (sa ^ ss)) : ((~(sa ^ sb)) & (sa ^ ss));
        ltu_e       = ~c_o;        // for a - b: borrow iff cout == 0
        lts_e       = ss ^ ovf_e;  // exact signed (a < b)
        e_cout[e]   = c_o;
        e_ovf[e]    = ovf_e;
        e_sign_s[e] = ss;
        e_lt_u[e]   = ltu_e;
        e_lt_s[e]   = lts_e;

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

      // Assemble specialized outputs (minmax, cmp lane mask, abs, sat, avg)
      mm_v       = 128'd0;
      cmp_lane_v = 128'd0;
      sat_v      = sum_v;
      avg_v      = 128'd0;

      if (sew_c == 2'd0) begin
        for (int e = 0; e < 16; e++) begin
          logic take_a, inc_a, top_bit;
          logic [7:0] a8, b8, s8, avg8;
          a8     = vs2[e*8 +: 8];
          b8     = vs1[e*8 +: 8];
          s8     = sum_v[e*8 +: 8];
          take_a = is_min ? (is_signed ? e_lt_s[e] : e_lt_u[e])
                          : ~(is_signed ? e_lt_s[e] : e_lt_u[e]);
          mm_v[e*8 +: 8]       = is_abs ? (a8[7] ? s8 : a8) : (take_a ? a8 : b8);
          cmp_lane_v[e*8 +: 8] = {8{cmp_bits[e]}};
          if (op == VOP_SADDU) begin
            e_sat_hit[e] = e_cout[e];
            sat_v[e*8 +: 8] = e_cout[e] ? 8'hFF : s8;
          end else if (op == VOP_SSUBU) begin
            e_sat_hit[e] = ~e_cout[e];
            sat_v[e*8 +: 8] = (~e_cout[e]) ? 8'h00 : s8;
          end else begin
            e_sat_hit[e] = e_ovf[e];
            sat_v[e*8 +: 8] = e_ovf[e] ? (e_sign_s[e] ? 8'h7F : 8'h80) : s8;
          end
          top_bit = is_signed ? (e_sign_s[e] ^ e_ovf[e])
                              : (is_sub ? ~e_cout[e] : e_cout[e]);
          inc_a   = vxrm_avg_inc(vxrm, s8[1], s8[0]);
          avg8    = {top_bit, s8[7:1]} + {7'd0, inc_a};
          avg_v[e*8 +: 8] = avg8;
        end
      end else if (sew_c == 2'd1) begin
        for (int e = 0; e < 8; e++) begin
          logic take_a, inc_a, top_bit;
          logic [15:0] a16, b16, s16;
          a16    = vs2[e*16 +: 16];
          b16    = vs1[e*16 +: 16];
          s16    = sum_v[e*16 +: 16];
          take_a = is_min ? (is_signed ? e_lt_s[e] : e_lt_u[e])
                          : ~(is_signed ? e_lt_s[e] : e_lt_u[e]);
          mm_v[e*16 +: 16]       = is_abs ? (a16[15] ? s16 : a16) : (take_a ? a16 : b16);
          cmp_lane_v[e*16 +: 16] = {16{cmp_bits[e]}};
          if (op == VOP_SADDU) begin
            e_sat_hit[e] = e_cout[e];
            sat_v[e*16 +: 16] = e_cout[e] ? 16'hFFFF : s16;
          end else if (op == VOP_SSUBU) begin
            e_sat_hit[e] = ~e_cout[e];
            sat_v[e*16 +: 16] = (~e_cout[e]) ? 16'h0000 : s16;
          end else begin
            e_sat_hit[e] = e_ovf[e];
            sat_v[e*16 +: 16] = e_ovf[e] ? (e_sign_s[e] ? 16'h7FFF : 16'h8000) : s16;
          end
          top_bit = is_signed ? (e_sign_s[e] ^ e_ovf[e])
                              : (is_sub ? ~e_cout[e] : e_cout[e]);
          inc_a   = vxrm_avg_inc(vxrm, s16[1], s16[0]);
          avg_v[e*16 +: 16] = {top_bit, s16[15:1]} + {15'd0, inc_a};
        end
      end else if (sew_c == 2'd2) begin
        for (int e = 0; e < 4; e++) begin
          logic take_a, inc_a, top_bit;
          logic [31:0] a32, b32, s32;
          a32    = vs2[e*32 +: 32];
          b32    = vs1[e*32 +: 32];
          s32    = sum_v[e*32 +: 32];
          take_a = is_min ? (is_signed ? e_lt_s[e] : e_lt_u[e])
                          : ~(is_signed ? e_lt_s[e] : e_lt_u[e]);
          mm_v[e*32 +: 32]       = is_abs ? (a32[31] ? s32 : a32) : (take_a ? a32 : b32);
          cmp_lane_v[e*32 +: 32] = {32{cmp_bits[e]}};
          if (op == VOP_SADDU) begin
            e_sat_hit[e] = e_cout[e];
            sat_v[e*32 +: 32] = e_cout[e] ? 32'hFFFF_FFFF : s32;
          end else if (op == VOP_SSUBU) begin
            e_sat_hit[e] = ~e_cout[e];
            sat_v[e*32 +: 32] = (~e_cout[e]) ? 32'h0000_0000 : s32;
          end else begin
            e_sat_hit[e] = e_ovf[e];
            sat_v[e*32 +: 32] = e_ovf[e] ? (e_sign_s[e] ? 32'h7FFF_FFFF : 32'h8000_0000) : s32;
          end
          top_bit = is_signed ? (e_sign_s[e] ^ e_ovf[e])
                              : (is_sub ? ~e_cout[e] : e_cout[e]);
          inc_a   = vxrm_avg_inc(vxrm, s32[1], s32[0]);
          avg_v[e*32 +: 32] = {top_bit, s32[31:1]} + {31'd0, inc_a};
        end
      end else begin
        for (int e = 0; e < 2; e++) begin
          logic take_a, inc_a, top_bit;
          logic [63:0] a64, b64, s64;
          a64    = vs2[e*64 +: 64];
          b64    = vs1[e*64 +: 64];
          s64    = sum_v[e*64 +: 64];
          take_a = is_min ? (is_signed ? e_lt_s[e] : e_lt_u[e])
                          : ~(is_signed ? e_lt_s[e] : e_lt_u[e]);
          mm_v[e*64 +: 64]       = is_abs ? (a64[63] ? s64 : a64) : (take_a ? a64 : b64);
          cmp_lane_v[e*64 +: 64] = {64{cmp_bits[e]}};
          if (op == VOP_SADDU) begin
            e_sat_hit[e] = e_cout[e];
            sat_v[e*64 +: 64] = e_cout[e] ? 64'hFFFF_FFFF_FFFF_FFFF : s64;
          end else if (op == VOP_SSUBU) begin
            e_sat_hit[e] = ~e_cout[e];
            sat_v[e*64 +: 64] = (~e_cout[e]) ? 64'h0000_0000_0000_0000 : s64;
          end else begin
            e_sat_hit[e] = e_ovf[e];
            sat_v[e*64 +: 64] = e_ovf[e] ? (e_sign_s[e] ? 64'h7FFF_FFFF_FFFF_FFFF
                                                        : 64'h8000_0000_0000_0000) : s64;
          end
          top_bit = is_signed ? (e_sign_s[e] ^ e_ovf[e])
                              : (is_sub ? ~e_cout[e] : e_cout[e]);
          inc_a   = vxrm_avg_inc(vxrm, s64[1], s64[0]);
          avg_v[e*64 +: 64] = {top_bit, s64[63:1]} + {63'd0, inc_a};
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
      input logic [5:0]   op,
      input logic [1:0]   sew_c
  );
    logic [127:0] r;
    logic         is_left, is_rot, is_arith;
    begin
      r        = 128'd0;
      is_left  = (op == VOP_SLL) || (op == VOP_ROL);
      is_rot   = (op == VOP_ROL) || (op == VOP_ROR);
      is_arith = (op == VOP_SRA);

      if (sew_c == 2'd0) begin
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
      end else if (sew_c == 2'd1) begin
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
      end else if (sew_c == 2'd2) begin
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
  function automatic logic [127:0] exec_zvbb128(
      input logic [127:0] vs2,
      input logic [5:0]   op,
      input logic [1:0]   sew_c
  );
    logic [127:0] rev8_v, brev8_v, brev_v, clz_v, ctz_v, pop_v;
    logic [3:0]   blz [16];
    logic [3:0]   btz [16];
    logic [3:0]   bpc [16];
    begin
      rev8_v  = 128'd0;
      brev8_v = 128'd0;
      brev_v  = 128'd0;
      clz_v   = 128'd0;
      ctz_v   = 128'd0;
      pop_v   = 128'd0;

      for (int b = 0; b < 16; b++) begin
        brev8_v[b*8 +: 8] = brev8_byte(vs2[b*8 +: 8]);
        blz[b]            = lzc8(vs2[b*8 +: 8]);
        btz[b]            = tzc8(vs2[b*8 +: 8]);
        bpc[b]            = popc8(vs2[b*8 +: 8]);
      end

      if (sew_c == 2'd0) begin
        rev8_v = vs2;
        brev_v = brev8_v;
        for (int e = 0; e < 16; e++) begin
          clz_v[e*8 +: 8] = {4'd0, blz[e]};
          ctz_v[e*8 +: 8] = {4'd0, btz[e]};
          pop_v[e*8 +: 8] = {4'd0, bpc[e]};
        end
      end else if (sew_c == 2'd1) begin
        for (int e = 0; e < 8; e++) begin
          logic [4:0] lz16, tz16, pc16;
          rev8_v[e*16 +: 16] = {vs2[e*16 +: 8], vs2[e*16+8 +: 8]};
          brev_v[e*16 +: 16] = {brev8_v[e*16 +: 8], brev8_v[e*16+8 +: 8]};
          lz16 = (blz[e*2+1] == 4'd8) ? (5'd8 + {1'b0, blz[e*2]}) : {1'b0, blz[e*2+1]};
          tz16 = (btz[e*2]   == 4'd8) ? (5'd8 + {1'b0, btz[e*2+1]}) : {1'b0, btz[e*2]};
          pc16 = {1'b0, bpc[e*2]} + {1'b0, bpc[e*2+1]};
          clz_v[e*16 +: 16] = {11'd0, lz16};
          ctz_v[e*16 +: 16] = {11'd0, tz16};
          pop_v[e*16 +: 16] = {11'd0, pc16};
        end
      end else if (sew_c == 2'd2) begin
        for (int e = 0; e < 4; e++) begin
          logic [4:0] lz_hi, lz_lo, tz_lo, tz_hi, pc_lo, pc_hi;
          logic [5:0] lz32, tz32, pc32;
          rev8_v[e*32 +: 32] = {vs2[e*32 +: 8], vs2[e*32+8 +: 8],
                                vs2[e*32+16 +: 8], vs2[e*32+24 +: 8]};
          brev_v[e*32 +: 32] = {brev8_v[e*32 +: 8], brev8_v[e*32+8 +: 8],
                                brev8_v[e*32+16 +: 8], brev8_v[e*32+24 +: 8]};
          lz_hi = (blz[e*4+3] == 4'd8) ? (5'd8 + {1'b0, blz[e*4+2]}) : {1'b0, blz[e*4+3]};
          lz_lo = (blz[e*4+1] == 4'd8) ? (5'd8 + {1'b0, blz[e*4+0]}) : {1'b0, blz[e*4+1]};
          lz32  = (lz_hi == 5'd16) ? (6'd16 + {1'b0, lz_lo}) : {1'b0, lz_hi};
          tz_lo = (btz[e*4+0] == 4'd8) ? (5'd8 + {1'b0, btz[e*4+1]}) : {1'b0, btz[e*4+0]};
          tz_hi = (btz[e*4+2] == 4'd8) ? (5'd8 + {1'b0, btz[e*4+3]}) : {1'b0, btz[e*4+2]};
          tz32  = (tz_lo == 5'd16) ? (6'd16 + {1'b0, tz_hi}) : {1'b0, tz_lo};
          pc_lo = {1'b0, bpc[e*4+0]} + {1'b0, bpc[e*4+1]};
          pc_hi = {1'b0, bpc[e*4+2]} + {1'b0, bpc[e*4+3]};
          pc32  = {1'b0, pc_lo} + {1'b0, pc_hi};
          clz_v[e*32 +: 32] = {26'd0, lz32};
          ctz_v[e*32 +: 32] = {26'd0, tz32};
          pop_v[e*32 +: 32] = {26'd0, pc32};
        end
      end else begin
        for (int e = 0; e < 2; e++) begin
          logic [4:0] lz3, lz2, lz1, lz0, tz0, tz1, tz2, tz3, pc0, pc1, pc2, pc3;
          logic [5:0] lz_hi, lz_lo, tz_lo, tz_hi, pc_lo, pc_hi;
          logic [6:0] lz64, tz64, pc64;
          rev8_v[e*64 +: 64] = {vs2[e*64 +: 8],    vs2[e*64+8 +: 8],
                                vs2[e*64+16 +: 8], vs2[e*64+24 +: 8],
                                vs2[e*64+32 +: 8], vs2[e*64+40 +: 8],
                                vs2[e*64+48 +: 8], vs2[e*64+56 +: 8]};
          brev_v[e*64 +: 64] = {brev8_v[e*64 +: 8],    brev8_v[e*64+8 +: 8],
                                brev8_v[e*64+16 +: 8], brev8_v[e*64+24 +: 8],
                                brev8_v[e*64+32 +: 8], brev8_v[e*64+40 +: 8],
                                brev8_v[e*64+48 +: 8], brev8_v[e*64+56 +: 8]};
          lz3   = (blz[e*8+7] == 4'd8) ? (5'd8 + {1'b0, blz[e*8+6]}) : {1'b0, blz[e*8+7]};
          lz2   = (blz[e*8+5] == 4'd8) ? (5'd8 + {1'b0, blz[e*8+4]}) : {1'b0, blz[e*8+5]};
          lz1   = (blz[e*8+3] == 4'd8) ? (5'd8 + {1'b0, blz[e*8+2]}) : {1'b0, blz[e*8+3]};
          lz0   = (blz[e*8+1] == 4'd8) ? (5'd8 + {1'b0, blz[e*8+0]}) : {1'b0, blz[e*8+1]};
          lz_hi = (lz3 == 5'd16) ? (6'd16 + {1'b0, lz2}) : {1'b0, lz3};
          lz_lo = (lz1 == 5'd16) ? (6'd16 + {1'b0, lz0}) : {1'b0, lz1};
          lz64  = (lz_hi == 6'd32) ? (7'd32 + {1'b0, lz_lo}) : {1'b0, lz_hi};

          tz0   = (btz[e*8+0] == 4'd8) ? (5'd8 + {1'b0, btz[e*8+1]}) : {1'b0, btz[e*8+0]};
          tz1   = (btz[e*8+2] == 4'd8) ? (5'd8 + {1'b0, btz[e*8+3]}) : {1'b0, btz[e*8+2]};
          tz2   = (btz[e*8+4] == 4'd8) ? (5'd8 + {1'b0, btz[e*8+5]}) : {1'b0, btz[e*8+4]};
          tz3   = (btz[e*8+6] == 4'd8) ? (5'd8 + {1'b0, btz[e*8+7]}) : {1'b0, btz[e*8+6]};
          tz_lo = (tz0 == 5'd16) ? (6'd16 + {1'b0, tz1}) : {1'b0, tz0};
          tz_hi = (tz2 == 5'd16) ? (6'd16 + {1'b0, tz3}) : {1'b0, tz2};
          tz64  = (tz_lo == 6'd32) ? (7'd32 + {1'b0, tz_hi}) : {1'b0, tz_lo};

          pc0   = {1'b0, bpc[e*8+0]} + {1'b0, bpc[e*8+1]};
          pc1   = {1'b0, bpc[e*8+2]} + {1'b0, bpc[e*8+3]};
          pc2   = {1'b0, bpc[e*8+4]} + {1'b0, bpc[e*8+5]};
          pc3   = {1'b0, bpc[e*8+6]} + {1'b0, bpc[e*8+7]};
          pc_lo = {1'b0, pc0} + {1'b0, pc1};
          pc_hi = {1'b0, pc2} + {1'b0, pc3};
          pc64  = {1'b0, pc_lo} + {1'b0, pc_hi};

          clz_v[e*64 +: 64] = {57'd0, lz64};
          ctz_v[e*64 +: 64] = {57'd0, tz64};
          pop_v[e*64 +: 64] = {57'd0, pc64};
        end
      end

      unique case (op)
        VOP_BREV:  exec_zvbb128 = brev_v;
        VOP_BREV8: exec_zvbb128 = brev8_v;
        VOP_REV8:  exec_zvbb128 = rev8_v;
        VOP_CLZ:   exec_zvbb128 = clz_v;
        VOP_CTZ:   exec_zvbb128 = ctz_v;
        default:   exec_zvbb128 = pop_v;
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
  logic              rf_need_vd_q;      // 2nd RF read beat needed for 3-src .vv ops
  req_meta_t         rf_meta_q;
  logic [DATA_W-1:0] rf_vs2_hold_q;
  logic [DATA_W-1:0] rf_vs1_hold_q;
  logic              vrf_ext_rd_v_q;
  logic              rf_fwd_r0_q, rf_fwd_r1_q;
  logic [DATA_W-1:0] rf_fwd_data_q;

  // Pipeline handshakes (declared ahead for VRF & execution coordination)
  logic              pipe_accept_c;     // execution stage accepts current effective request
  logic              eff_req_valid_c;
  req_meta_t         eff_meta_c;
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

        assign w_even_en_c = vrf_wb_en_c ? 1'b1
                                         : (vrf_ext_wr_en_i && !vrf_ext_wr_addr_i[0]);
        assign w_odd_en_c  = vrf_wb_en_c ? 1'b1
                                         : (vrf_ext_wr_en_i &&  vrf_ext_wr_addr_i[0]);
        assign w_even_d_c  = vrf_wb_en_c
                             ? (vrf_wb_addr_c[0] ? vrf_wb_data_c[255:128] : vrf_wb_data_c[127:0])
                             : vrf_ext_wr_data_i;
        assign w_odd_d_c   = vrf_wb_en_c
                             ? (vrf_wb_addr_c[0] ? vrf_wb_data_c[127:0]   : vrf_wb_data_c[255:128])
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

        assign vrf_r0_data_q     = r0_odd_q ? {r0_e_q, r0_o_q} : {r0_o_q, r0_e_q};
        assign vrf_r1_data_q     = r1_odd_q ? {r1_e_q, r1_o_q} : {r1_o_q, r1_e_q};
        assign vrf_ext_rd_data_o = r0_odd_q ? r0_o_q : r0_e_q;
      end

      // RF control registers (cleanly reset)
      always_ff @(posedge clk_i) begin : rf_ctrl_ff
        if (rst_i || flush_i) begin
          rf_valid_q     <= 1'b0;
          rf_need_vd_q   <= 1'b0;
          vrf_ext_rd_v_q <= 1'b0;
          rf_fwd_r0_q    <= 1'b0;
          rf_fwd_r1_q    <= 1'b0;
        end else begin
          vrf_ext_rd_v_q <= vrf_rd_is_ext_c;
          if (rf_need_vd_q) begin
            rf_need_vd_q <= 1'b0;
            rf_valid_q   <= 1'b1;
            rf_fwd_r0_q  <= 1'b0;
            rf_fwd_r1_q  <= vrf_wr_fire_c && (vrf_wr_addr_eff_c == rf_meta_q.vd);
          end else if (rf_launch_vrf_c) begin
            rf_need_vd_q <= rf_req_3src_vv_c;
            rf_valid_q   <= !rf_req_3src_vv_c;
            rf_fwd_r0_q  <= vrf_wr_fire_c && (vrf_wr_addr_eff_c == vrf_r0_addr_c);
            rf_fwd_r1_q  <= vrf_wr_fire_c && (vrf_wr_addr_eff_c == vrf_r1_addr_c);
          end else if (rf_valid_q && pipe_accept_c) begin
            rf_valid_q   <= 1'b0;
            rf_fwd_r0_q  <= 1'b0;
            rf_fwd_r1_q  <= 1'b0;
          end
        end
      end

      // RF bulk payload registers (unreset)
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
          rf_fwd_data_q       <= vrf_wr_data_eff_c;
        end else if (rf_need_vd_q) begin
          rf_vs2_hold_q       <= rf_fwd_r0_q ? rf_fwd_data_q : vrf_r0_data_q;
          rf_vs1_hold_q       <= rf_fwd_r1_q ? rf_fwd_data_q : vrf_r1_data_q;
          rf_fwd_data_q       <= vrf_wr_data_eff_c;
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
                                vrf_rd_en_c ^ (|vrf_r0_addr_c) ^ (|vrf_r1_addr_c) ^ vrf_ext_rd_v_q;
      /* verilator lint_on UNUSEDSIGNAL */
      assign vrf_rd_en_c        = 1'b0;
      assign vrf_r0_addr_c      = 5'd0;
      assign vrf_r1_addr_c      = 5'd0;
      assign vrf_r0_data_q      = '0;
      assign vrf_r1_data_q      = '0;
      assign v0_shadow_q        = '0;
      assign rf_valid_q         = 1'b0;
      assign rf_need_vd_q       = 1'b0;
      assign rf_meta_q          = '0;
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
    r0_eff = rf_fwd_r0_q ? rf_fwd_data_q : vrf_r0_data_q;
    r1_eff = rf_fwd_r1_q ? rf_fwd_data_q : vrf_r1_data_q;

    if (INTERNAL_VRF && rf_valid_q) begin
      eff_req_valid_c = 1'b1;
      eff_meta_c      = rf_meta_q;
      if ((rf_meta_q.form == FORM_VV) && rf_meta_q.needs_vd) begin
        eff_vs2_c    = rf_vs2_hold_q;
        eff_vs1_c    = rf_vs1_hold_q;
        eff_vd_old_c = r1_eff;
      end else if ((rf_meta_q.form != FORM_VV) && rf_meta_q.needs_vd) begin
        eff_vs2_c    = r0_eff;
        eff_vs1_c    = '0;
        eff_vd_old_c = r1_eff;
      end else begin
        eff_vs2_c    = r0_eff;
        eff_vs1_c    = r1_eff;
        eff_vd_old_c = '0;
      end
      eff_mask_c = v0_shadow_q;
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
      eff_vs2_c            = req_vs2_data_i;
      eff_vs1_c            = req_vs1_data_i;
      eff_vd_old_c         = req_vd_old_data_i;
      eff_mask_c           = req_mask_i;
    end
  end

  // ==========================================================================
  // 4. Execution Control: Int 2-Stage II=1 Pipe + FP II=1 Beat-Streaming Pipe
  // ==========================================================================
  // Integer fast path also handles Wasm f32x4/f64x2 abs/neg in 1 beat (0 flags).
  logic eff_is_fp_fpu_c;
  assign eff_is_fp_fpu_c = eff_meta_c.is_fp &&
                           (eff_meta_c.op != VFOP_ABS) && (eff_meta_c.op != VFOP_NEG);

  // Integer EX1 pipeline registers
  logic              ex1_valid_q;
  logic              ex1_is_mul_q;
  logic              ex1_is_mul64_q;
  logic              ex1_mul64_hi_q;  // 0: elem0 of SEW64 mul, 1: elem1
  logic              ex1_is_cmp_q;
  logic              ex1_is_wasm_q;
  logic [5:0]        ex1_op_q;
  logic [1:0]        ex1_sew_q;
  logic              ex1_vta_q, ex1_vma_q, ex1_mask_en_q, ex1_wr_vrf_q;
  logic [7:0]        ex1_vl_q, ex1_tag_q;
  logic [6:0]        ex1_vstart_q, ex1_elem_base_q;
  logic [4:0]        ex1_vd_q;
  logic [DATA_W-1:0] ex1_alu_data_q;
  logic [MASK_W-1:0] ex1_alu_mask_q;
  logic              ex1_alu_sat_q;
  logic [DATA_W-1:0] ex1_vd_old_q;
  logic [DATA_W-1:0] ex1_vs2_q;       // saved for VMADD/VNMSUB addend
  logic [MASK_W-1:0] ex1_mask_q;
  logic              ex1_illegal_q;

  // Per-lane 16 x (17x17 -> 34-bit) multiplier partial product registers
  logic signed [33:0] ex1_pp_q [VPU_LANES][16];

  // SEW=64 2-beat integer multiply hold state
  logic              mul64_hold_q;
  req_meta_t         mul64_meta_q;
  logic [DATA_W-1:0] mul64_vs2_q, mul64_vs1_q, mul64_vd_old_q;
  logic [MASK_W-1:0] mul64_mask_q;
  logic [63:0]       mul64_lo_res_q [VPU_LANES];

  // FP multi-beat issue hold state + 4-entry FP beat metadata FIFO
  logic              fp_hold_q;
  logic [1:0]        fp_beat_cur_q;
  logic [1:0]        fp_beat_end_q;
  req_meta_t         fp_hold_meta_q;
  logic [DATA_W-1:0] fp_hold_vs2_q, fp_hold_vs1_q, fp_hold_vd_old_q;
  logic [MASK_W-1:0] fp_hold_mask_q;

  typedef struct packed {
    logic              is_wasm;
    logic              is_cmp;
    logic              cmp_inv;
    logic              is_narrow;
    logic              is_widen_cvt;
    logic              is_bf16_wma;
    logic              is_wide32_64;
    logic [1:0]        fp_fmt;
    logic [1:0]        sew;
    logic [1:0]        beat_idx;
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
    logic [DATA_W-1:0] vd_old;
  } fp_meta_t;

  // 4-entry FP in-flight metadata ring (covers all 3 mosaic_fpu stages + res)
  logic [1:0] fp_fq_head_q, fp_fq_tail_q;
  logic [2:0] fp_fq_cnt_q;
  fp_meta_t   fp_fq_mem_q [4];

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

  logic rsp_can_accept_c;
  assign rsp_can_accept_c = !rsp_valid_q || rsp_ready_i;

  logic int_pipe_busy_c, fp_pipe_busy_c;
  assign int_pipe_busy_c = ex1_valid_q || mul64_hold_q;
  assign fp_pipe_busy_c  = fp_hold_q || (fp_fq_cnt_q != 3'd0);

  // FP beat issue handshake
  logic fp_issue_beat_c;
  logic fp_can_start_c;
  logic fp_meta_has_space_c;
  assign fp_meta_has_space_c = (fp_fq_cnt_q < 3'd4);
  assign fp_can_start_c      = !int_pipe_busy_c && !fp_hold_q && all_fpu_ready_c &&
                               fp_meta_has_space_c && !flush_i;

  // Int issue handshake (true II=1 for all non-SEW64-mul int ops!)
  logic ex1_can_accept_c;
  logic int_can_start_c;
  assign ex1_can_accept_c = !ex1_valid_q || (ex1_is_mul64_q && !ex1_mul64_hi_q) || rsp_can_accept_c;
  assign int_can_start_c  = !fp_pipe_busy_c && !mul64_hold_q && ex1_can_accept_c && !flush_i;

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
  req_meta_t         fp_iss_meta_c;
  logic [DATA_W-1:0] fp_iss_vs2_c, fp_iss_vs1_c, fp_iss_vd_old_c;
  logic [MASK_W-1:0] fp_iss_mask_c;
  logic [1:0]        fp_iss_beat_c, fp_iss_end_c;
  fp_dec_t           fp_iss_dec_c;

  always_comb begin : fp_iss_mux
    if (fp_hold_q) begin
      fp_iss_meta_c   = fp_hold_meta_q;
      fp_iss_vs2_c    = fp_hold_vs2_q;
      fp_iss_vs1_c    = fp_hold_vs1_q;
      fp_iss_vd_old_c = fp_hold_vd_old_q;
      fp_iss_mask_c   = fp_hold_mask_q;
      fp_iss_beat_c   = fp_beat_cur_q;
      fp_iss_end_c    = fp_beat_end_q;
    end else begin
      fp_iss_meta_c   = eff_meta_c;
      fp_iss_vs2_c    = eff_vs2_c;
      fp_iss_vs1_c    = eff_vs1_c;
      fp_iss_vd_old_c = eff_vd_old_c;
      fp_iss_mask_c   = eff_mask_c;
      fp_iss_beat_c   = 2'd0;
      fp_iss_end_c    = fp_beats_minus1(eff_meta_c.op, eff_meta_c.fp_fmt, eff_meta_c.sew);
    end
    fp_iss_dec_c = decode_fp_op(fp_iss_meta_c.op, fp_iss_meta_c.fp_fmt, fp_iss_meta_c.sew);
  end

  assign fp_issue_beat_c = !flush_i && all_fpu_ready_c && fp_meta_has_space_c &&
                           (fp_hold_q || (eff_req_valid_c && eff_is_fp_fpu_c && !int_pipe_busy_c));

  // FP retirement handshake (from mosaic_fpu output + fp_meta_fifo head)
  fp_meta_t fp_ret_meta_c;
  assign fp_ret_meta_c = fp_fq_mem_q[fp_fq_head_q];

  logic fp_ret_fire_c;
  assign fp_ret_fire_c = all_fpu_res_valid_c && (fp_fq_cnt_q != 3'd0) && !flush_i &&
                         (!fp_ret_meta_c.beat_last || rsp_can_accept_c);

  // ==========================================================================
  // 5. Per-128b-Lane Execution Datapaths (Generate over VPU_LANES = 1 | 2)
  // ==========================================================================
  logic [DATA_W-1:0] ex1_comb_alu_data_c;
  logic [MASK_W-1:0] ex1_comb_alu_mask_c;
  logic [VPU_LANES-1:0] ex1_comb_alu_sat_v;
  logic signed [33:0] ex1_comb_pp_c [VPU_LANES][16];

  logic [DATA_W-1:0] ex2_final_data_c;
  logic [MASK_W-1:0] ex2_final_mask_c;
  logic [VPU_LANES-1:0] ex2_sat_v;
  logic [63:0]       ex2_mul64_elem_c [VPU_LANES];

  logic [DATA_W-1:0] fp_ret_lane_data_c;
  logic [MASK_W-1:0] fp_ret_lane_mask_c;
  logic [4:0]        fp_ret_lane_flags_v [VPU_LANES];

  // Active integer EX1 input (either new eff_req or SEW64 mul beat 1 from mul64_hold_q)
  logic              int_iss_fire_c;
  logic              int_iss_is_mul64_hi_c;
  req_meta_t         int_iss_meta_c;
  logic [DATA_W-1:0] int_iss_vs2_c, int_iss_vs1_c, int_iss_vd_old_c;
  logic [MASK_W-1:0] int_iss_mask_c;

  always_comb begin : int_iss_mux
    if (mul64_hold_q) begin
      int_iss_is_mul64_hi_c = 1'b1;
      int_iss_meta_c        = mul64_meta_q;
      int_iss_vs2_c         = mul64_vs2_q;
      int_iss_vs1_c         = mul64_vs1_q;
      int_iss_vd_old_c      = mul64_vd_old_q;
      int_iss_mask_c        = mul64_mask_q;
    end else begin
      int_iss_is_mul64_hi_c = 1'b0;
      int_iss_meta_c        = eff_meta_c;
      int_iss_vs2_c         = eff_vs2_c;
      int_iss_vs1_c         = eff_vs1_c;
      int_iss_vd_old_c      = eff_vd_old_c;
      int_iss_mask_c        = eff_mask_c;
    end
  end

  assign int_iss_fire_c = !flush_i && ex1_can_accept_c &&
                          (mul64_hold_q || (eff_req_valid_c && !eff_is_fp_fpu_c && !fp_pipe_busy_c));

  for (genvar ln = 0; ln < VPU_LANES; ln++) begin : g_lane
    localparam int unsigned LANE_ELEM_OFF_8  = ln * 16;
    localparam int unsigned LANE_ELEM_OFF_16 = ln * 8;
    localparam int unsigned LANE_ELEM_OFF_32 = ln * 4;
    localparam int unsigned LANE_ELEM_OFF_64 = ln * 2;

    // ------------------------------------------------------------------ 5a. EX1 Int/Zvbb/Wasm-Int + 16x(17x17) Mul Stage 1
    logic [127:0] ln_vs2_c, ln_vs1_raw_c, ln_vs1_c, ln_vd_old_c;
    logic [15:0]  ln_mask_c;
    assign ln_vs2_c     = int_iss_vs2_c[ln*128 +: 128];
    assign ln_vs1_raw_c = int_iss_vs1_c[ln*128 +: 128];
    assign ln_vd_old_c  = int_iss_vd_old_c[ln*128 +: 128];
    assign ln_mask_c    = int_iss_mask_c[ln*16 +: 16];
    assign ln_vs1_c     = (int_iss_meta_c.form == FORM_VV)
                          ? ln_vs1_raw_c
                          : splat_scalar128(int_iss_meta_c.scalar, int_iss_meta_c.sew);

    // Compute ALU, Logic, Shift, Zvbb, Swizzle/Shuffle, FP abs/neg in EX1
    seg_alu_res_t ln_alu_c;
    logic [127:0] ln_shift_c, ln_zvbb_c, ln_swsh_c, ln_logic_c, ln_merge_c, ln_fp_sign_c;

    assign ln_alu_c   = exec_seg_alu128(ln_vs2_c, ln_vs1_c, int_iss_meta_c.op,
                                        int_iss_meta_c.sew, int_iss_meta_c.vxrm,
                                        int_iss_meta_c.is_wasm);
    assign ln_shift_c = exec_seg_shift128(ln_vs2_c, ln_vs1_c, int_iss_meta_c.op,
                                          int_iss_meta_c.sew);
    assign ln_zvbb_c  = exec_zvbb128(ln_vs2_c, int_iss_meta_c.op, int_iss_meta_c.sew);
    assign ln_swsh_c  = exec_swizzle_shuffle128(ln_vs2_c, ln_vs1_c, ln_vd_old_c,
                                                (int_iss_meta_c.op == VOP_SHUFFLE));

    always_comb begin : ln_logic_merge
      unique case (int_iss_meta_c.op)
        VOP_AND:       ln_logic_c = ln_vs2_c & ln_vs1_c;
        VOP_OR:        ln_logic_c = ln_vs2_c | ln_vs1_c;
        VOP_XOR:       ln_logic_c = ln_vs2_c ^ ln_vs1_c;
        VOP_ANDN:      ln_logic_c = ln_vs2_c & (~ln_vs1_c);
        VOP_NOT:       ln_logic_c = ~ln_vs2_c;
        VOP_BITSELECT: ln_logic_c = (ln_vs2_c & ln_vd_old_c) | (ln_vs1_c & (~ln_vd_old_c));
        default:       ln_logic_c = ln_vs2_c;
      endcase

      // vmerge: mask selects vs1 (or scalar) vs vs2
      ln_merge_c = ln_vs2_c;
      if (int_iss_meta_c.sew == 2'd0) begin
        for (int e = 0; e < 16; e++)
          ln_merge_c[e*8 +: 8] = (!int_iss_meta_c.mask_en || ln_mask_c[e])
                                 ? ln_vs1_c[e*8 +: 8] : ln_vs2_c[e*8 +: 8];
      end else if (int_iss_meta_c.sew == 2'd1) begin
        for (int e = 0; e < 8; e++)
          ln_merge_c[e*16 +: 16] = (!int_iss_meta_c.mask_en || ln_mask_c[e])
                                   ? ln_vs1_c[e*16 +: 16] : ln_vs2_c[e*16 +: 16];
      end else if (int_iss_meta_c.sew == 2'd2) begin
        for (int e = 0; e < 4; e++)
          ln_merge_c[e*32 +: 32] = (!int_iss_meta_c.mask_en || ln_mask_c[e])
                                   ? ln_vs1_c[e*32 +: 32] : ln_vs2_c[e*32 +: 32];
      end else begin
        for (int e = 0; e < 2; e++)
          ln_merge_c[e*64 +: 64] = (!int_iss_meta_c.mask_en || ln_mask_c[e])
                                   ? ln_vs1_c[e*64 +: 64] : ln_vs2_c[e*64 +: 64];
      end

      // Fast 0-flag FP abs/neg for Wasm f32x4/f64x2 (and FP16/BF16)
      ln_fp_sign_c = ln_vs2_c;
      if (int_iss_meta_c.fp_fmt == FP_FMT_D) begin
        for (int e = 0; e < 2; e++)
          ln_fp_sign_c[e*64 + 63] = (int_iss_meta_c.op == VFOP_ABS) ? 1'b0 : ~ln_vs2_c[e*64 + 63];
      end else if (int_iss_meta_c.fp_fmt == FP_FMT_S) begin
        for (int e = 0; e < 4; e++)
          ln_fp_sign_c[e*32 + 31] = (int_iss_meta_c.op == VFOP_ABS) ? 1'b0 : ~ln_vs2_c[e*32 + 31];
      end else begin
        for (int e = 0; e < 8; e++)
          ln_fp_sign_c[e*16 + 15] = (int_iss_meta_c.op == VFOP_ABS) ? 1'b0 : ~ln_vs2_c[e*16 + 15];
      end
    end

    always_comb begin : ln_ex1_mux
      ex1_comb_alu_mask_c[ln*16 +: 16] = ln_alu_c.mask;
      ex1_comb_alu_sat_v[ln]           = (!int_iss_meta_c.is_fp) ? ln_alu_c.sat : 1'b0;
      if (int_iss_meta_c.is_fp) begin
        ex1_comb_alu_data_c[ln*128 +: 128] = ln_fp_sign_c;
      end else if ((int_iss_meta_c.op >= VOP_AND) && (int_iss_meta_c.op <= VOP_NOT)) begin
        ex1_comb_alu_data_c[ln*128 +: 128] = ln_logic_c;
      end else if (int_iss_meta_c.op == VOP_BITSELECT) begin
        ex1_comb_alu_data_c[ln*128 +: 128] = ln_logic_c;
      end else if ((int_iss_meta_c.op >= VOP_SLL) && (int_iss_meta_c.op <= VOP_ROR)) begin
        ex1_comb_alu_data_c[ln*128 +: 128] = ln_shift_c;
      end else if ((int_iss_meta_c.op >= VOP_BREV) && (int_iss_meta_c.op <= VOP_CPOP)) begin
        ex1_comb_alu_data_c[ln*128 +: 128] = ln_zvbb_c;
      end else if ((int_iss_meta_c.op == VOP_SWIZZLE) || (int_iss_meta_c.op == VOP_SHUFFLE)) begin
        ex1_comb_alu_data_c[ln*128 +: 128] = ln_swsh_c;
      end else if (int_iss_meta_c.op == VOP_MERGE) begin
        ex1_comb_alu_data_c[ln*128 +: 128] = ln_merge_c;
      end else begin
        ex1_comb_alu_data_c[ln*128 +: 128] = ln_alu_c.data;
      end
    end

    // Reconfigurable 16 x (17x17 -> 34-bit) signed SIMD multiplier array (EX1)
    //   SEW=8:  16 parallel 8x8 -> 16 products (II=1, 128b/cyc)
    //   SEW=16:  8 parallel 16x16 -> 32 products (II=1, 128b/cyc, incl. dot_i16x8_s)
    //   SEW=32:  4 parallel 32x32 -> 64 products via 4 groups of 4 (17x17) (II=1, 128b/cyc)
    //   SEW=64:  1 64x64 -> 128 product per beat via 4 groups of 32x32 (2 beats/lane)
    logic signed [16:0] mul_a_c [16];
    logic signed [16:0] mul_b_c [16];

    always_comb begin : ln_mul_s1_prep
      logic a_sgn, b_sgn, is_madd_form, ga_sgn, gb_sgn;
      logic [127:0] ma_src, mb_src;
      logic [63:0]  a64, b64;
      logic [31:0]  va32, vb32;
      logic [15:0]  va16, vb16;
      logic [7:0]   va8, vb8;
      logic signed [16:0] al, ah, bl, bh;

      // Initialize every local variable before branches (zero latches!)
      is_madd_form = (int_iss_meta_c.op == VOP_MADD) || (int_iss_meta_c.op == VOP_NMSUB);
      ma_src       = is_madd_form ? ln_vd_old_c : ln_vs2_c;
      mb_src       = ln_vs1_c;
      a_sgn        = (int_iss_meta_c.op == VOP_MULH) || (int_iss_meta_c.op == VOP_MULHSU) ||
                     (int_iss_meta_c.op == VOP_DOT_I16S);
      b_sgn        = (int_iss_meta_c.op == VOP_MULH) || (int_iss_meta_c.op == VOP_DOT_I16S);
      a64          = int_iss_is_mul64_hi_c ? ma_src[127:64] : ma_src[63:0];
      b64          = int_iss_is_mul64_hi_c ? mb_src[127:64] : mb_src[63:0];
      va32         = 32'd0;
      vb32         = 32'd0;
      va16         = 16'd0;
      vb16         = 16'd0;
      va8          = 8'd0;
      vb8          = 8'd0;
      ga_sgn       = 1'b0;
      gb_sgn       = 1'b0;
      al           = 17'sd0;
      ah           = 17'sd0;
      bl           = 17'sd0;
      bh           = 17'sd0;

      for (int k = 0; k < 16; k++) begin
        mul_a_c[k] = 17'sd0;
        mul_b_c[k] = 17'sd0;
      end

      if ((int_iss_meta_c.op == VOP_DOT_I16S) || (int_iss_meta_c.sew == 2'd1)) begin
        for (int e = 0; e < 8; e++) begin
          va16 = ma_src[e*16 +: 16];
          vb16 = mb_src[e*16 +: 16];
          mul_a_c[e] = $signed({a_sgn & va16[15], va16});
          mul_b_c[e] = $signed({b_sgn & vb16[15], vb16});
        end
      end else if (int_iss_meta_c.sew == 2'd0) begin
        for (int e = 0; e < 16; e++) begin
          va8 = ma_src[e*8 +: 8];
          vb8 = mb_src[e*8 +: 8];
          mul_a_c[e] = $signed({{9{a_sgn & va8[7]}}, va8});
          mul_b_c[e] = $signed({{9{b_sgn & vb8[7]}}, vb8});
        end
      end else if (int_iss_meta_c.sew == 2'd2) begin
        for (int g = 0; g < 4; g++) begin
          va32 = ma_src[g*32 +: 32];
          vb32 = mb_src[g*32 +: 32];
          al = $signed({1'b0, va32[15:0]});
          ah = $signed({a_sgn & va32[31], va32[31:16]});
          bl = $signed({1'b0, vb32[15:0]});
          bh = $signed({b_sgn & vb32[31], vb32[31:16]});
          mul_a_c[g*4 + 0] = al; mul_b_c[g*4 + 0] = bl; // LL
          mul_a_c[g*4 + 1] = al; mul_b_c[g*4 + 1] = bh; // LH
          mul_a_c[g*4 + 2] = ah; mul_b_c[g*4 + 2] = bl; // HL
          mul_a_c[g*4 + 3] = ah; mul_b_c[g*4 + 3] = bh; // HH
        end
      end else begin
        for (int g = 0; g < 4; g++) begin
          va32   = g[1] ? a64[63:32] : a64[31:0];
          vb32   = g[0] ? b64[63:32] : b64[31:0];
          ga_sgn = g[1] ? a_sgn : 1'b0;
          gb_sgn = g[0] ? b_sgn : 1'b0;
          al = $signed({1'b0, va32[15:0]});
          ah = $signed({ga_sgn & va32[31], va32[31:16]});
          bl = $signed({1'b0, vb32[15:0]});
          bh = $signed({gb_sgn & vb32[31], vb32[31:16]});
          mul_a_c[g*4 + 0] = al; mul_b_c[g*4 + 0] = bl;
          mul_a_c[g*4 + 1] = al; mul_b_c[g*4 + 1] = bh;
          mul_a_c[g*4 + 2] = ah; mul_b_c[g*4 + 2] = bl;
          mul_a_c[g*4 + 3] = ah; mul_b_c[g*4 + 3] = bh;
        end
      end

      for (int k = 0; k < 16; k++) begin
        ex1_comb_pp_c[ln][k] = mul_a_c[k] * mul_b_c[k];
      end
    end

    // ------------------------------------------------------------------ 5b. EX2 Mul Combine + MAC + Mask/Tail Merge
    always_comb begin : ln_ex2_comb
      logic [127:0] mul_res_v, pre_merge_v, addend_v;
      logic [15:0]  cmp_m_merged;
      logic         is_mul_hi, is_mac_add, is_mac_sub, is_madd_f;
      logic [6:0]   lane_ebase;
      logic [63:0]  mul64_val, p64, a64;
      logic [31:0]  p0_32, p1_32, p32, a32;
      logic [15:0]  p16, a16;
      logic [7:0]   p8, a8;
      logic signed [65:0] q [4];
      logic signed [63:0] p64_w;
      logic signed [127:0] p128_w;

      is_mul_hi  = (ex1_op_q == VOP_MULH) || (ex1_op_q == VOP_MULHU) || (ex1_op_q == VOP_MULHSU);
      is_mac_add = (ex1_op_q == VOP_MACC) || (ex1_op_q == VOP_MADD);
      is_mac_sub = (ex1_op_q == VOP_NMSAC) || (ex1_op_q == VOP_NMSUB);
      is_madd_f  = (ex1_op_q == VOP_MADD) || (ex1_op_q == VOP_NMSUB);
      addend_v   = is_madd_f ? ex1_vs2_q[ln*128 +: 128] : ex1_vd_old_q[ln*128 +: 128];

      mul_res_v  = 128'd0;
      mul64_val  = 64'd0;
      p64        = 64'd0;
      a64        = 64'd0;
      p0_32      = 32'd0;
      p1_32      = 32'd0;
      p32        = 32'd0;
      a32        = 32'd0;
      p16        = 16'd0;
      a16        = 16'd0;
      p8         = 8'd0;
      a8         = 8'd0;
      p64_w      = 64'sd0;
      p128_w     = 128'sd0;
      for (int g = 0; g < 4; g++) begin
        q[g] = 66'sd0;
      end

      if (ex1_op_q == VOP_DOT_I16S) begin
        // Wasm i32x4.dot_i16x8_s: pairwise sum of 8 signed 16x16 products -> 4 x 32b
        for (int e = 0; e < 4; e++) begin
          p0_32 = ex1_pp_q[ln][e*2 + 0][31:0];
          p1_32 = ex1_pp_q[ln][e*2 + 1][31:0];
          mul_res_v[e*32 +: 32] = p0_32 + p1_32;
        end
      end else if (ex1_sew_q == 2'd0) begin
        for (int e = 0; e < 16; e++) begin
          p8 = is_mul_hi ? ex1_pp_q[ln][e][15:8] : ex1_pp_q[ln][e][7:0];
          a8 = addend_v[e*8 +: 8];
          if (is_mac_add)      mul_res_v[e*8 +: 8] = a8 + p8;
          else if (is_mac_sub) mul_res_v[e*8 +: 8] = a8 - p8;
          else                 mul_res_v[e*8 +: 8] = p8;
        end
      end else if (ex1_sew_q == 2'd1) begin
        for (int e = 0; e < 8; e++) begin
          p16 = is_mul_hi ? ex1_pp_q[ln][e][31:16] : ex1_pp_q[ln][e][15:0];
          a16 = addend_v[e*16 +: 16];
          if (is_mac_add)      mul_res_v[e*16 +: 16] = a16 + p16;
          else if (is_mac_sub) mul_res_v[e*16 +: 16] = a16 - p16;
          else                 mul_res_v[e*16 +: 16] = p16;
        end
      end else if (ex1_sew_q == 2'd2) begin
        for (int g = 0; g < 4; g++) begin
          p64_w = $signed({{30{ex1_pp_q[ln][g*4+0][33]}}, ex1_pp_q[ln][g*4+0]}) +
                  ($signed({{30{ex1_pp_q[ln][g*4+1][33]}}, ex1_pp_q[ln][g*4+1]}) <<< 16) +
                  ($signed({{30{ex1_pp_q[ln][g*4+2][33]}}, ex1_pp_q[ln][g*4+2]}) <<< 16) +
                  ($signed({{30{ex1_pp_q[ln][g*4+3][33]}}, ex1_pp_q[ln][g*4+3]}) <<< 32);
          p32 = is_mul_hi ? p64_w[63:32] : p64_w[31:0];
          a32 = addend_v[g*32 +: 32];
          if (is_mac_add)      mul_res_v[g*32 +: 32] = a32 + p32;
          else if (is_mac_sub) mul_res_v[g*32 +: 32] = a32 - p32;
          else                 mul_res_v[g*32 +: 32] = p32;
        end
      end else begin
        // SEW=64: combine 4 groups of 32x32 -> full exact 128-bit product!
        for (int g = 0; g < 4; g++) begin
          q[g] = $signed({{32{ex1_pp_q[ln][g*4+0][33]}}, ex1_pp_q[ln][g*4+0]}) +
                 ($signed({{32{ex1_pp_q[ln][g*4+1][33]}}, ex1_pp_q[ln][g*4+1]}) <<< 16) +
                 ($signed({{32{ex1_pp_q[ln][g*4+2][33]}}, ex1_pp_q[ln][g*4+2]}) <<< 16) +
                 ($signed({{32{ex1_pp_q[ln][g*4+3][33]}}, ex1_pp_q[ln][g*4+3]}) <<< 32);
        end
        p128_w = $signed({{62{q[0][65]}}, q[0]}) +
                 ($signed({{62{q[1][65]}}, q[1]}) <<< 32) +
                 ($signed({{62{q[2][65]}}, q[2]}) <<< 32) +
                 ($signed({{62{q[3][65]}}, q[3]}) <<< 64);
        p64 = is_mul_hi ? p128_w[127:64] : p128_w[63:0];
        a64 = ex1_mul64_hi_q ? addend_v[127:64] : addend_v[63:0];
        if (is_mac_add)      mul64_val = a64 + p64;
        else if (is_mac_sub) mul64_val = a64 - p64;
        else                 mul64_val = p64;
        mul_res_v = {mul64_val, mul64_lo_res_q[ln]};
      end

      ex2_mul64_elem_c[ln] = mul64_val;
      pre_merge_v          = ex1_is_mul_q ? mul_res_v : ex1_alu_data_q[ln*128 +: 128];

      unique case (ex1_sew_q)
        2'd0: lane_ebase = ex1_elem_base_q + 7'(LANE_ELEM_OFF_8);
        2'd1: lane_ebase = ex1_elem_base_q + 7'(LANE_ELEM_OFF_16);
        2'd2: lane_ebase = ex1_elem_base_q + 7'(LANE_ELEM_OFF_32);
        2'd3: lane_ebase = ex1_elem_base_q + 7'(LANE_ELEM_OFF_64);
      endcase

      cmp_m_merged = apply_mask_dest16(
          ex1_alu_mask_q[ln*16 +: 16],
          ex1_vd_old_q[ln*128 +: 16],
          ex1_mask_q[ln*16 +: 16],
          ex1_mask_en_q, ex1_vta_q, ex1_vma_q,
          ex1_vl_q, ex1_vstart_q, lane_ebase, ex1_sew_q
      );

      ex2_final_mask_c[ln*16 +: 16] = cmp_m_merged;
      if (ex1_is_cmp_q && !ex1_is_wasm_q) begin
        ex2_final_data_c[ln*128 +: 128] = {112'd0, cmp_m_merged};
      end else begin
        ex2_final_data_c[ln*128 +: 128] = apply_mask_tail128(
            pre_merge_v,
            ex1_vd_old_q[ln*128 +: 128],
            ex1_mask_q[ln*16 +: 16],
            ex1_mask_en_q && (ex1_op_q != VOP_MERGE),
            ex1_vta_q, ex1_vma_q,
            ex1_vl_q, ex1_vstart_q, lane_ebase, ex1_sew_q, ex1_is_wasm_q
        );
      end
      ex2_sat_v[ln] = ex1_alu_sat_q;
    end

    // ------------------------------------------------------------------ 5c. 2x mosaic_fpu per 128b Lane (FP64/FP32/Zvfh/Zvfbfwma)
    logic [127:0] fp_ln_vs2_c, fp_ln_vs1_raw_c, fp_ln_vs1_c, fp_ln_vd_old_c;
    assign fp_ln_vs2_c     = fp_iss_vs2_c[ln*128 +: 128];
    assign fp_ln_vs1_raw_c = fp_iss_vs1_c[ln*128 +: 128];
    assign fp_ln_vd_old_c  = fp_iss_vd_old_c[ln*128 +: 128];

    // Splat scalar for .vf forms according to source element width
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
      logic [2:0]  fpu_rm_c;

      // Extract the f-th element (f=0,1) for the current beat `fp_iss_beat_c`
      always_comb begin : fp_elem_extract
        logic [2:0] e_idx;
        e_idx      = {fp_iss_beat_c, f[0]};
        elem_vs2_c = 64'd0;
        elem_vs1_c = 64'd0;
        elem_vd_c  = 64'd0;

        if (fp_iss_dec_c.is_bf16_wma) begin
          // Zvfbfwma: BF16 inputs promoted losslessly to FP32 by zero-appending 16 LSBs!
          logic [1:0] e4;
          e4         = {fp_iss_beat_c[0], f[0]};
          elem_vs2_c = {32'd0, fp_ln_vs2_c[e4*16 +: 16], 16'h0000};
          elem_vs1_c = {32'd0, fp_ln_vs1_c[e4*16 +: 16], 16'h0000};
          elem_vd_c  = {32'd0, fp_ln_vd_old_c[e4*32 +: 32]};
        end else if (fp_iss_dec_c.is_wide32_64) begin
          // Single-pass widening FP32->FP64: exact combinational promotion to FP64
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
              // FP16 (Zvfh) or BF16 (Zfbfmin): 8 elements across 4 beats
              elem_vs2_c = {48'd0, fp_ln_vs2_c[e_idx*16 +: 16]};
              elem_vs1_c = {48'd0, fp_ln_vs1_c[e_idx*16 +: 16]};
              elem_vd_c  = {48'd0, fp_ln_vd_old_c[e_idx*16 +: 16]};
            end
          endcase
        end

        // Route (a, b, c) into mosaic_fpu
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

        fpu_rm_c = fp_iss_dec_c.force_rtz ? mosaic_pkg::FP_RM_RTZ : fp_iss_meta_c.frm;
      end

      /* verilator lint_off PINCONNECTEMPTY */
      mosaic_fpu #(
          .FAST_DIV_SQRT (FAST_DIV_SQRT),
          .PIPE_FMA      (PIPE_FMA)
      ) u_fpu (
          .clk_i            (clk_i),
          .rst_i            (rst_i),
          .req_valid_i      (fp_issue_beat_c),
          .req_ready_o      (fpu_req_ready_v[ln*2 + f]),
          .req_op_i         (fp_iss_dec_c.fpu_op),
          .req_fmt_i        (fp_iss_dec_c.fpu_fmt_s),
          .req_rm_i         (fpu_rm_c),
          .req_iw_i         (fp_iss_dec_c.iw),
          .req_is_i         (fp_iss_dec_c.is_sgn),
          .req_a_i          (fpu_a_c),
          .req_b_i          (fpu_b_c),
          .req_c_i          (fpu_c_c),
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
          .req_fmt_ext_en_i (fp_iss_dec_c.fpu_fmt_ext_en),
          .req_fmt_ext_i    (fp_iss_dec_c.fpu_fmt_ext),
          .pflush_valid_i   (1'b0),
          .pflush_head_i    ({VPU128_FPU_ROB_W{1'b0}}),
          .pflush_keep_i    ('0)
      );
      /* verilator lint_on PINCONNECTEMPTY */
    end

    // ------------------------------------------------------------------ 5d. FP Beat Retirement, Mask/Tail Merge & Active-Only fflags
    always_comb begin : fp_ret_lane_comb
      logic [127:0] acc_d;
      logic [15:0]  acc_m;
      logic [4:0]   beat_fl;
      logic [6:0]   ebase;
      logic [127:0] old_d;
      logic [15:0]  v0_m;
      logic [1:0]   dst_sew;

      // Determine destination element width for beat assembly & mask/tail merge
      if (fp_ret_meta_c.is_bf16_wma) begin
        dst_sew = 2'd2; // FP32 destination
      end else if (fp_ret_meta_c.is_wide32_64) begin
        dst_sew = 2'd3; // FP64 destination
      end else if (fp_ret_meta_c.is_widen_cvt) begin
        dst_sew = (fp_ret_meta_c.sew == 2'd1) ? 2'd2 : 2'd3;
      end else if (fp_ret_meta_c.is_narrow) begin
        dst_sew = fp_ret_meta_c.sew; // SEW=16 or SEW=32 destination
      end else begin
        unique case (fp_ret_meta_c.fp_fmt)
          FP_FMT_D: dst_sew = 2'd3;
          FP_FMT_S: dst_sew = 2'd2;
          default:  dst_sew = 2'd1; // FP16 / BF16
        endcase
      end

      old_d = fp_ret_meta_c.vd_old[ln*128 +: 128];
      v0_m  = fp_ret_meta_c.mask_bits[ln*16 +: 16];
      acc_d = (fp_ret_meta_c.beat_idx == 2'd0) ? old_d : fp_acc_data_q[ln*128 +: 128];
      acc_m = (fp_ret_meta_c.beat_idx == 2'd0) ? old_d[15:0] : fp_acc_mask_q[ln*16 +: 16];
      beat_fl = 5'd0;

      if (fp_ret_meta_c.is_narrow) begin
        // Narrowing consumes 4 x FP32 (sew=1) or 2 x FP64 (sew=2) per 128b lane.
        ebase = (fp_ret_meta_c.sew == 2'd1)
                ? (fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_32))
                : (fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_64));
      end else begin
        unique case (dst_sew)
          2'd1: ebase = fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_16);
          2'd2: ebase = fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_32);
          default: ebase = fp_ret_meta_c.elem_base + 7'(LANE_ELEM_OFF_64);
        endcase
      end

      for (int f = 0; f < 2; f++) begin
        logic [2:0]  local_e;
        logic [7:0]  g_idx;
        logic        pre_vs, in_tl, m_off, is_act;
        logic        cmp_bit;
        logic [63:0] raw_d;

        local_e = {fp_ret_meta_c.beat_idx, f[0]};
        g_idx   = {1'b0, ebase} + {5'd0, local_e};
        pre_vs  = !fp_ret_meta_c.is_wasm && (g_idx < {1'b0, fp_ret_meta_c.vstart});
        in_tl   = !fp_ret_meta_c.is_wasm && (g_idx >= fp_ret_meta_c.vl);
        m_off   = !fp_ret_meta_c.is_wasm && !pre_vs && !in_tl &&
                  fp_ret_meta_c.mask_en && !v0_m[{1'b0, local_e}];
        is_act  = fp_ret_meta_c.is_wasm || (!pre_vs && !in_tl && !m_off);

        raw_d   = fpu_res_data_v[ln][f];
        cmp_bit = raw_d[0] ^ fp_ret_meta_c.cmp_inv;

        // Strictly gate fflags to active elements only!
        if (is_act) begin
          beat_fl = beat_fl | fpu_res_flags_v[ln][f];
        end

        if (fp_ret_meta_c.is_cmp) begin
          if (fp_ret_meta_c.is_wasm) begin
            if (dst_sew == 2'd3) begin
              acc_d[local_e[0]*64 +: 64] = {64{cmp_bit}};
            end else if (dst_sew == 2'd2) begin
              acc_d[local_e[1:0]*32 +: 32] = {32{cmp_bit}};
            end else begin
              acc_d[local_e*16 +: 16] = {16{cmp_bit}};
            end
            acc_m[{1'b0, local_e}] = cmp_bit;
          end else begin
            if (pre_vs)      acc_m[{1'b0, local_e}] = old_d[{4'd0, local_e}];
            else if (in_tl)  acc_m[{1'b0, local_e}] = fp_ret_meta_c.vta ? 1'b1 : old_d[{4'd0, local_e}];
            else if (m_off)  acc_m[{1'b0, local_e}] = fp_ret_meta_c.vma ? 1'b1 : old_d[{4'd0, local_e}];
            else             acc_m[{1'b0, local_e}] = cmp_bit;
          end
        end else begin
          if (dst_sew == 2'd3) begin
            if (pre_vs)      acc_d[local_e[0]*64 +: 64] = old_d[local_e[0]*64 +: 64];
            else if (in_tl)  acc_d[local_e[0]*64 +: 64] = fp_ret_meta_c.vta ? 64'hFFFF_FFFF_FFFF_FFFF
                                                                             : old_d[local_e[0]*64 +: 64];
            else if (m_off)  acc_d[local_e[0]*64 +: 64] = fp_ret_meta_c.vma ? 64'hFFFF_FFFF_FFFF_FFFF
                                                                             : old_d[local_e[0]*64 +: 64];
            else             acc_d[local_e[0]*64 +: 64] = raw_d;
          end else if (dst_sew == 2'd2) begin
            if (pre_vs)      acc_d[local_e[1:0]*32 +: 32] = old_d[local_e[1:0]*32 +: 32];
            else if (in_tl)  acc_d[local_e[1:0]*32 +: 32] = fp_ret_meta_c.vta ? 32'hFFFF_FFFF
                                                                               : old_d[local_e[1:0]*32 +: 32];
            else if (m_off)  acc_d[local_e[1:0]*32 +: 32] = fp_ret_meta_c.vma ? 32'hFFFF_FFFF
                                                                               : old_d[local_e[1:0]*32 +: 32];
            else             acc_d[local_e[1:0]*32 +: 32] = raw_d[31:0];
          end else begin
            if (pre_vs)      acc_d[local_e*16 +: 16] = old_d[local_e*16 +: 16];
            else if (in_tl)  acc_d[local_e*16 +: 16] = fp_ret_meta_c.vta ? 16'hFFFF
                                                                         : old_d[local_e*16 +: 16];
            else if (m_off)  acc_d[local_e*16 +: 16] = fp_ret_meta_c.vma ? 16'hFFFF
                                                                         : old_d[local_e*16 +: 16];
            else             acc_d[local_e*16 +: 16] = raw_d[15:0];
          end
        end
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
  logic int_iss_is_mul_c, int_iss_is_mul64_c;
  assign int_iss_is_mul_c   = !int_iss_meta_c.is_fp && is_int_mul_op(int_iss_meta_c.op);
  assign int_iss_is_mul64_c = int_iss_is_mul_c && (int_iss_meta_c.sew == 2'd3) &&
                              (int_iss_meta_c.op != VOP_DOT_I16S);

  logic ex2_ret_fire_c;
  assign ex2_ret_fire_c = ex1_valid_q && !(ex1_is_mul64_q && !ex1_mul64_hi_q) &&
                          rsp_can_accept_c && !flush_i;

  always_ff @(posedge clk_i) begin : ctrl_regs_ff
    if (rst_i) begin
      ex1_valid_q     <= 1'b0;
      ex1_is_mul_q    <= 1'b0;
      ex1_is_mul64_q  <= 1'b0;
      ex1_mul64_hi_q  <= 1'b0;
      ex1_is_cmp_q    <= 1'b0;
      ex1_is_wasm_q   <= 1'b0;
      ex1_illegal_q   <= 1'b0;
      ex1_wr_vrf_q    <= 1'b0;
      mul64_hold_q    <= 1'b0;
      fp_hold_q       <= 1'b0;
      fp_beat_cur_q   <= 2'd0;
      fp_beat_end_q   <= 2'd0;
      fp_fq_head_q    <= 2'd0;
      fp_fq_tail_q    <= 2'd0;
      fp_fq_cnt_q     <= 3'd0;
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
      ex1_valid_q     <= 1'b0;
      ex1_is_mul_q    <= 1'b0;
      ex1_is_mul64_q  <= 1'b0;
      ex1_mul64_hi_q  <= 1'b0;
      ex1_is_cmp_q    <= 1'b0;
      ex1_is_wasm_q   <= 1'b0;
      ex1_illegal_q   <= 1'b0;
      ex1_wr_vrf_q    <= 1'b0;
      mul64_hold_q    <= 1'b0;
      fp_hold_q       <= 1'b0;
      fp_beat_cur_q   <= 2'd0;
      fp_beat_end_q   <= 2'd0;
      fp_fq_head_q    <= 2'd0;
      fp_fq_tail_q    <= 2'd0;
      fp_fq_cnt_q     <= 3'd0;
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

      // Integer EX1 control
      if (int_iss_fire_c) begin
        ex1_valid_q    <= 1'b1;
        ex1_is_mul_q   <= int_iss_is_mul_c;
        ex1_is_mul64_q <= int_iss_is_mul64_c;
        ex1_mul64_hi_q <= int_iss_is_mul64_hi_c;
        ex1_is_cmp_q   <= !int_iss_meta_c.is_fp && is_int_cmp_op(int_iss_meta_c.op);
        ex1_is_wasm_q  <= int_iss_meta_c.is_wasm;
        ex1_illegal_q  <= req_sew_illegal_c && !mul64_hold_q && !rf_valid_q;
        ex1_wr_vrf_q   <= int_iss_meta_c.use_vrf;
        if (!mul64_hold_q && int_iss_is_mul64_c) begin
          mul64_hold_q <= 1'b1;
        end else if (mul64_hold_q) begin
          mul64_hold_q <= 1'b0;
        end
      end else if (ex1_can_accept_c) begin
        ex1_valid_q <= 1'b0;
      end

      // FP multi-beat issue hold control
      if (fp_issue_beat_c) begin
        if (fp_iss_beat_c < fp_iss_end_c) begin
          fp_hold_q     <= 1'b1;
          fp_beat_cur_q <= fp_iss_beat_c + 2'd1;
          fp_beat_end_q <= fp_iss_end_c;
        end else begin
          fp_hold_q     <= 1'b0;
          fp_beat_cur_q <= 2'd0;
          fp_beat_end_q <= 2'd0;
        end
      end

      // FP 4-entry beat metadata FIFO pointers
      if (fp_issue_beat_c) begin
        fp_fq_tail_q <= fp_fq_tail_q + 2'd1;
      end
      if (fp_ret_fire_c) begin
        fp_fq_head_q <= fp_fq_head_q + 2'd1;
      end
      unique case ({fp_issue_beat_c, fp_ret_fire_c})
        2'b10:   fp_fq_cnt_q <= fp_fq_cnt_q + 3'd1;
        2'b01:   fp_fq_cnt_q <= fp_fq_cnt_q - 3'd1;
        default: fp_fq_cnt_q <= fp_fq_cnt_q;
      endcase

      if (fp_ret_fire_c) begin
        fp_acc_flags_q <= fp_ret_meta_c.beat_last ? 5'd0 : fp_ret_flags_comb_c;
      end

      // Response channel valid & flags (mutually exclusive Int vs FP retirement)
      if (fp_ret_fire_c && fp_ret_meta_c.beat_last) begin
        rsp_valid_q   <= 1'b1;
        rsp_is_mask_q <= fp_ret_meta_c.is_cmp && !fp_ret_meta_c.is_wasm;
        rsp_fflags_q  <= fp_ret_flags_comb_c;
        rsp_vxsat_q   <= 1'b0;
        rsp_illegal_q <= 1'b0;
        rsp_wr_vrf_q  <= fp_ret_meta_c.wr_vrf;
      end else if (ex2_ret_fire_c) begin
        rsp_valid_q   <= 1'b1;
        rsp_is_mask_q <= ex1_is_cmp_q && !ex1_is_wasm_q;
        rsp_fflags_q  <= 5'd0;
        rsp_vxsat_q   <= |ex2_sat_v;
        rsp_illegal_q <= ex1_illegal_q;
        rsp_wr_vrf_q  <= ex1_wr_vrf_q;
      end else if (rsp_ready_i) begin
        rsp_valid_q   <= 1'b0;
      end
    end
  end

  // ==========================================================================
  // 7. Bulk Datapath / Pipeline Payload Registers (Clock-Only, Unreset)
  // ==========================================================================
  always_ff @(posedge clk_i) begin : dp_payload_ff
    // Int EX1 payload
    if (int_iss_fire_c) begin
      ex1_op_q        <= int_iss_meta_c.op;
      ex1_sew_q       <= int_iss_meta_c.sew;
      ex1_vta_q       <= int_iss_meta_c.vta;
      ex1_vma_q       <= int_iss_meta_c.vma;
      ex1_mask_en_q   <= int_iss_meta_c.mask_en;
      ex1_vl_q        <= int_iss_meta_c.vl;
      ex1_vstart_q    <= int_iss_meta_c.vstart;
      ex1_elem_base_q <= int_iss_meta_c.elem_base;
      ex1_tag_q       <= int_iss_meta_c.tag;
      ex1_vd_q        <= int_iss_meta_c.vd;
      ex1_alu_data_q  <= ex1_comb_alu_data_c;
      ex1_alu_mask_q  <= ex1_comb_alu_mask_c;
      ex1_alu_sat_q   <= |ex1_comb_alu_sat_v;
      ex1_vd_old_q    <= int_iss_vd_old_c;
      ex1_vs2_q       <= int_iss_vs2_c;
      ex1_mask_q      <= int_iss_mask_c;
      for (int ln = 0; ln < VPU_LANES; ln++) begin
        for (int k = 0; k < 16; k++) begin
          ex1_pp_q[ln][k] <= ex1_comb_pp_c[ln][k];
        end
      end
      if (!mul64_hold_q && int_iss_is_mul64_c) begin
        mul64_meta_q   <= int_iss_meta_c;
        mul64_vs2_q    <= int_iss_vs2_c;
        mul64_vs1_q    <= int_iss_vs1_c;
        mul64_vd_old_q <= int_iss_vd_old_c;
        mul64_mask_q   <= int_iss_mask_c;
      end
    end

    // Capture SEW64 mul beat 0 low-64b result
    if (ex1_valid_q && ex1_is_mul64_q && !ex1_mul64_hi_q) begin
      for (int ln = 0; ln < VPU_LANES; ln++) begin
        mul64_lo_res_q[ln] <= ex2_mul64_elem_c[ln];
      end
    end

    // FP hold payload (for 2-beat FP32/Zvfbfwma and 4-beat FP16/BF16)
    if (fp_issue_beat_c && !fp_hold_q && (fp_iss_beat_c < fp_iss_end_c)) begin
      fp_hold_meta_q   <= fp_iss_meta_c;
      fp_hold_vs2_q    <= fp_iss_vs2_c;
      fp_hold_vs1_q    <= fp_iss_vs1_c;
      fp_hold_vd_old_q <= fp_iss_vd_old_c;
      fp_hold_mask_q   <= fp_iss_mask_c;
    end

    // Push FP beat metadata FIFO
    if (fp_issue_beat_c) begin
      fp_fq_mem_q[fp_fq_tail_q].is_wasm      <= fp_iss_meta_c.is_wasm;
      fp_fq_mem_q[fp_fq_tail_q].is_cmp       <= fp_iss_dec_c.is_cmp;
      fp_fq_mem_q[fp_fq_tail_q].cmp_inv      <= fp_iss_dec_c.cmp_inv;
      fp_fq_mem_q[fp_fq_tail_q].is_narrow    <= fp_iss_dec_c.is_narrow;
      fp_fq_mem_q[fp_fq_tail_q].is_widen_cvt <= fp_iss_dec_c.is_widen_cvt;
      fp_fq_mem_q[fp_fq_tail_q].is_bf16_wma  <= fp_iss_dec_c.is_bf16_wma;
      fp_fq_mem_q[fp_fq_tail_q].is_wide32_64 <= fp_iss_dec_c.is_wide32_64;
      fp_fq_mem_q[fp_fq_tail_q].fp_fmt       <= fp_iss_meta_c.fp_fmt;
      fp_fq_mem_q[fp_fq_tail_q].sew          <= fp_iss_meta_c.sew;
      fp_fq_mem_q[fp_fq_tail_q].beat_idx     <= fp_iss_beat_c;
      fp_fq_mem_q[fp_fq_tail_q].beat_last    <= (fp_iss_beat_c == fp_iss_end_c);
      fp_fq_mem_q[fp_fq_tail_q].vta          <= fp_iss_meta_c.vta;
      fp_fq_mem_q[fp_fq_tail_q].vma          <= fp_iss_meta_c.vma;
      fp_fq_mem_q[fp_fq_tail_q].mask_en      <= fp_iss_meta_c.mask_en;
      fp_fq_mem_q[fp_fq_tail_q].wr_vrf       <= fp_iss_meta_c.use_vrf;
      fp_fq_mem_q[fp_fq_tail_q].vl           <= fp_iss_meta_c.vl;
      fp_fq_mem_q[fp_fq_tail_q].vstart       <= fp_iss_meta_c.vstart;
      fp_fq_mem_q[fp_fq_tail_q].elem_base    <= fp_iss_meta_c.elem_base;
      fp_fq_mem_q[fp_fq_tail_q].tag          <= fp_iss_meta_c.tag;
      fp_fq_mem_q[fp_fq_tail_q].vd           <= fp_iss_meta_c.vd;
      fp_fq_mem_q[fp_fq_tail_q].mask_bits    <= fp_iss_mask_c;
      fp_fq_mem_q[fp_fq_tail_q].vd_old       <= fp_iss_vd_old_c;
    end

    // Accumulate multi-beat FP results
    if (fp_ret_fire_c && !fp_ret_meta_c.beat_last) begin
      fp_acc_data_q <= fp_ret_lane_data_c;
      fp_acc_mask_q <= fp_ret_lane_mask_c;
    end

    // Response payload
    if (fp_ret_fire_c && fp_ret_meta_c.beat_last) begin
      rsp_data_q <= fp_ret_lane_data_c;
      rsp_mask_q <= fp_ret_lane_mask_c;
      rsp_tag_q  <= fp_ret_meta_c.tag;
      rsp_vd_q   <= fp_ret_meta_c.vd;
    end else if (ex2_ret_fire_c) begin
      rsp_data_q <= ex2_final_data_c;
      rsp_mask_q <= ex2_final_mask_c;
      rsp_tag_q  <= ex1_tag_q;
      rsp_vd_q   <= ex1_vd_q;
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
