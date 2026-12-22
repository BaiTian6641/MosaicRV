// ============================================================================
// mosaic_vec_alu -- the vector integer / mask / permute / reduction lane
// (work package I-054, CASE=rvv.integer_mask_permute).
//
// The unit executes one vector *packet*: it walks the destination elements of
// one operation, reads the source elements it needs from the banked VRF
// (`mosaic_vrf`, I-053) through a single read slot, and writes the destination
// elements back through a single write slot. Its configuration is not its own:
// `cfg_vtype_i` / `cfg_vl_i` / `cfg_vstart_i` / `cfg_vxrm_i` are the snapshot
// `mosaic_vec_cfg` (I-052) hands out, and `caps_i` is the profile's declared
// family set. Nothing here re-derives SEW/LMUL from anywhere else.
//
// ---------------------------------------------------------------- the rules
//
// Element indexing. Element `i` of a destination register group is what the
// operation names as `vd[i]`. The VRF owns the (register, element, SEW, LMUL)
// -> bank/row mapping and group alignment, so this unit never computes a
// physical address: it names a base register and an element index and the VRF
// resolves them. That is the I-053 contract, reused rather than duplicated.
//
// Mask and tail policy (`vma` = vtype[7], `vta` = vtype[6]), stated once:
//
//     element i is *active*  iff  vstart <= i < vl  AND  (v0.mask[i] or the
//                                instruction is unmasked)
//     an active destination element              is written with the result;
//     an inactive element with vma/vta == 0      is unchanged;
//     an inactive element with vma/vta == 1      is written with all-ones
//                                (masked-off elements use vma, tail elements
//                                i >= vl use vta);
//     an element below vstart is unchanged regardless of vma/vta.
//
// An inactive element performs **no source access**: the engine never issues a
// source read for it, so neither a trap nor a register-file access can follow
// from a masked-off element. `o_src_rd_ctr`, the progress trace and the VRF's
// own read/bad counters are what a case observes.
//
// Reduction ordering, stated once and checked: a reduction folds the source
// elements in **strictly ascending element index order**, starting at vstart,
// over active elements only, with `vs1[0]` as the initial accumulator. There is
// no tree, no reassociation and no parked partial accumulator; the running
// accumulator is exposed on `o_acc` and each folded element index on the
// progress trace (`o_trace_valid` / `o_trace_elem`), so a case can require the
// sequence and not merely the sum -- integer addition is associative, so the
// order is observable only through the sequence, and stating the ordering is
// what the plan asks for. Widening reductions collect into a 2*SEW
// accumulator, and masked-off elements are not read at all.
//
// Capability gating. `caps_i` has one bit per operation family. A family whose
// bit is clear is **refused**: `o_illegal` asserts and the packet issues no VRF
// transaction, so a machine that has not implemented (and so may not advertise)
// a family cannot execute it. `o_illegal` is also set for an unknown family, or
// for a widening/narrowing form whose effective element width would leave the
// supported [8, ELEN] range.
//
// ------------------------------------------------------------- the families
//
// Implemented here (NFAM = 17 bits, the capability word):
//
//   0  ADDSUB     vadd, vsub, vrsub
//   1  WIDE       vwaddu, vwadd, vwsubu, vwsub (.vv/.vx and .wv/.wx),
//                 vwsll (Zvbb)                         (dst 2*SEW)
//   2  MUL        vmul, vmulh, vmulhu, vmulhsu
//   3  MULW       vwmulu, vwmulsu, vwmul                 (dst 2*SEW)
//   4  SHIFT      vsll, vsrl, vsra
//   5  NARROW     vnsrl, vnsra, vnclipu, vnclip          (src 2*SEW)
//   6  LOGIC      vand, vor, vxor, vnot
//   7  MINMAX     vminu, vmin, vmaxu, vmax
//   8  CMP        vmseq, vmsne, vmsltu, vmslt, vmsleu, vmsle, vmsgtu, vmsgt
//   9  SAT        vsaddu, vsadd, vssubu, vssub, vaaddu, vaadd, vasubu, vasub
//  10  MASKLOG    vmand, vmnand, vmor, vmnor, vmxor, vmxnor, vmandn, vmorn
//  11  MASKPFX    vmsbf, vmsif, vmsof
//  12  SLIDE      vslideup, vslidedown, vslide1up, vslide1down
//  13  GATHER     vrgather (vv and vx/vi)
//  14  COMPRESS   vcompress
//  15  REDUCE     vredsum, vredmaxu, vredmax, vredminu, vredmin, vredand,
//                 vredor, vredxor
//  16  REDWIDE    vwredsumu, vwredsum                     (acc 2*SEW)
//
// Deliberately NOT implemented, and therefore not claimable: integer divide
// (`vdiv[u]`, `vrem[u]`), the multiply-accumulate forms (`vmacc`, `vnmsac`,
// `vwmacc*`), scaling shifts (`vssrl`/`vssra`), `vsmul`, integer extension
// (`vzext`/`vsext`), `viota`, `vid`, `vrgatherei16`, the `vmerge`/`vmv*` moves,
// and every vector memory, FP and AMO class. The capability word has no bit for
// them, so they cannot be advertised: a family that is not finished does not
// enter the gate.
//
// Rounding (`vxrm`) comes from the configuration snapshot and follows the
// spec's table: rnu adds v[d-1]; rne adds v[d-1] & (v[d-2:0] != 0 | v[d]); rdn
// adds 0; rod adds !v[d] & (v[d-1:0] != 0). Saturation clamps at the signed or
// unsigned boundary and reports through `o_sat`; the value is never wrapped.
//
// ------------------------------------------------------------------ mutants
//
// Five `-DMOSAIC_VEC_ALU_MUTANT_*` defines inject one defect each; the shipping
// build defines none. Each is proven to fail CASE=rvv.integer_mask_permute in
// results/reports/I-054-vector-integer.md:
//
//   SAT_WRAP      a saturating add/sub/clip wraps instead of clamping
//   WIDE_WIDTH    a widening op drops the signedness of its source operands
//   PERMUTE_ORDER a permute orders elements by LMUL instead of by index
//   MASKED_ACCESS a masked-off element still issues its source access
//   REDUCE_ORDER  a reduction folds the source elements in descending order
//   NARROW_TRUNCATE a narrowing form masks its 2*SEW source to SEW, so the
//                   wide bits the form defines are never consumed (the defect
//                   CASE=rvv.integer_mask_permute now catches; the earlier test
//                   and reference truncated identically and agreed with it)
//
// Three more inject a defect in the mask-prefix `vstart` rule (I-057); each is
// proven to fail CASE=rvv.mask_prefix_vstart in
// results/reports/rvv-mask-prefix-vstart.md:
//
//   MASKPFX_NO_TRAP     vmsbf/vmsif/vmsof never raise on a non-zero vstart
//   MASKPFX_TRAP_VSTART0 the rule fires even at vstart == 0
//   MASKPFX_WRONG_OP    vmsof is exempted, so only two of the three raise
//
// Three more inject a defect in the mask-prefix *semantics* proper
// (CASE=rvv.mask_prefix_semantics); each is proven to fail it in
// results/reports/rvv-mask-prefix-semantics.md:
//
//   MASKPFX_SAME_EXPR    vmsbf and vmsif share set-including-first again
//   MASKPFX_ALLZERO      an all-zero active source is cleared, not all-ones
//   MASKPFX_POS0         vmsbf sets a bit before a first set bit at position 0
//
// Three more inject a defect in the *masked* forms of the mask-prefix
// operations (CASE=rvv.mask_prefix_masked); each is proven to fail it in
// results/reports/rvv-mask-prefix-masked.md:
//
//   MASKPFX_SEARCH_ALL   the search is over all elements, so a masked-off
//                        source bit is treated as a first set bit
//   MASKPFX_MASKED_SRC   a masked-off source element contributes a 1 to the
//                        search instead of being ignored
//   MASKPFX_VMA          a masked-off destination under vma=1 is written with
//                        0 instead of the mask-agnostic all-ones
//
// MOSAIC_VEC_ALU_MUTANT_DIEL_ZERO_BUBBLE (I-082): after accepting a zero-valued
// vadd source response, insert one request-free bubble before normal execution.
// Results, response identity and VRF credits are unchanged; only covered-data
// latency changes. CASE=diel.zvkt_executor checks latency-equivalence separately
// from bit-exact results.
//
// MOSAIC_VEC_ALU_MUTANT_DIEL_OLD_DST_BUBBLE inserts a request-free bubble
// after a CMP/MASKLOG destination-byte RMW response whose low old-DATA bit
// is zero. The old byte is captured normally: data, tags and credits remain
// unchanged. Independent old-vd sweeps must catch this timing-only control.
//
// MOSAIC_VEC_ALU_MUTANT_AGNOSTIC_SOURCE_WIDTH restores the old SEW-only
// agnostic overwrite, leaving the high half of a widening destination zero.
// CASE=rvv.integer_mask_permute rejects this non-architectural partial overwrite
// on wide-agnostic; it is a functional control, not DIEL timing evidence.
// ============================================================================

`default_nettype none
`resetall

module mosaic_vec_alu #(
    parameter int unsigned VLEN           = 128,
    parameter int unsigned ELEN           = 64,
    parameter int unsigned NFAM           = 17,
    parameter bit          DIRECT_LANE_EN = 1'b1,
    parameter int unsigned VL_W           = $clog2(VLEN) + 1,
    parameter int unsigned IDX_W          = $clog2(VLEN)
) (
    input  logic                    clk_i,
    input  logic                    rst_i,

    // -------------------------------------------------- capability gate
    input  logic [NFAM-1:0]         caps_i,

    // --------------------------------- configuration snapshot (from I-052)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]             cfg_vtype_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [VL_W-1:0]         cfg_vl_i,
    input  logic [IDX_W-1:0]        cfg_vstart_i,
    input  logic [1:0]              cfg_vxrm_i,

    // ------------------------------------------------ direct element lane
    // One destination element, computed combinationally. The packet engine
    // below is built from exactly this lane; the ports exist so a case can
    // drive boundary operands without a register file in the way.
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                    e_valid_i,
    input  logic [4:0]              e_family_i,
    input  logic [3:0]              e_op_i,
    input  logic [1:0]              e_form_i,
    input  logic [63:0]             e_vs2_i,
    input  logic [63:0]             e_vs1_i,
    input  logic [63:0]             e_acc_i,
    input  logic                    e_mask_i,
    input  logic [63:0]             e_scalar_i,
    input  logic [VL_W-1:0]         e_index_i,
    input  logic                    e_pfx_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [63:0]             e_result_o,
    output logic                    e_mres_o,
    output logic                    e_sat_o,
    output logic                    e_illegal_o,
    output logic                    e_trap_o,
    output logic                    e_access_o,
    output logic                    e_write_o,
    output logic [VL_W-1:0]         e_rd2_o,
    output logic                    e_pfx_o,

    // --------------------------------------------------------- packet exec
    input  logic                    exec_valid_i,
    input  logic [4:0]              exec_family_i,
    input  logic [3:0]              exec_op_i,
    input  logic [1:0]              exec_form_i,
    input  logic [4:0]              exec_vd_i,
    input  logic [4:0]              exec_vs1_i,
    input  logic [4:0]              exec_vs2_i,
    input  logic [63:0]             exec_scalar_i,
    input  logic                    exec_mask_en_i,
    // Pool-owned element wave. Serial callers tie single=0 and ready/allow=1.
    input  logic                    wv_single_i,
    input  logic [VL_W-1:0]         wv_elem_i,
    input  logic                    wv_write_allowed_i,
    output logic                    wv_read_done_o,
    output logic                    wv_comp_valid_o,
    output logic [IDX_W-1:0]        wv_comp_index_o,
    output logic [63:0]             wv_comp_data_o,
    input  logic                    wv_comp_ready_i,
    output logic                    exec_busy_o,
    output logic                    exec_done_o,
    output logic                    exec_illegal_o,
    output logic                    exec_trap_o,
    output logic [IDX_W-1:0]        exec_trap_elem_o,
    output logic                    exec_sat_o,
    output logic [VL_W-1:0]         exec_elems_o,
    output logic [VL_W-1:0]         exec_cur_o,
    output logic [63:0]             exec_acc_o,
    output logic                    exec_trace_valid_o,
    output logic [VL_W-1:0]         exec_trace_elem_o,
    output logic [31:0]             exec_src_rd_ctr_o,

    // -------------------------------------------------- VRF read / write
    output logic                    vrf_rd_valid_o,
    output logic [4:0]              vrf_rd_base_o,
    output logic [IDX_W-1:0]        vrf_rd_elem_o,
    output logic [2:0]              vrf_rd_sew_o,
    output logic [3:0]              vrf_rd_lmul_o,
    output logic [15:0]             vrf_rd_tag_o,
    input  logic                    vrf_rd_gnt_i,
    input  logic                    vrf_rd_rsp_valid_i,
    input  logic [15:0]             vrf_rd_rsp_tag_i,
    input  logic [63:0]             vrf_rd_rsp_data_i,

    output logic                    vrf_wr_valid_o,
    output logic [4:0]              vrf_wr_base_o,
    output logic [IDX_W-1:0]        vrf_wr_elem_o,
    output logic [2:0]              vrf_wr_sew_o,
    output logic [3:0]              vrf_wr_lmul_o,
    output logic [63:0]             vrf_wr_data_o,
    input  logic                    vrf_wr_gnt_i
);

  generate
    if (!((VLEN == 128) || (VLEN == 256) || (VLEN == 512)) || (ELEN != 64)) begin : g_bad_vlen_elen
`ifndef YOSYS
      $error("mosaic_vec_alu: unsupported VLEN=%0d ELEN=%0d (require VLEN in {128,256,512}, ELEN=64)",
             VLEN, ELEN);
`else
      mosaic_vec_alu_bad_vlen_or_elen u_bad_param();
`endif
    end
  endgenerate

  // ------------------------------------------------------------------ family
  localparam logic [4:0] F_ADDSUB   = 5'd0;
  localparam logic [4:0] F_WIDE     = 5'd1;
  localparam logic [4:0] F_MUL      = 5'd2;
  localparam logic [4:0] F_MULW     = 5'd3;
  localparam logic [4:0] F_SHIFT    = 5'd4;
  localparam logic [4:0] F_NARROW   = 5'd5;
  localparam logic [4:0] F_LOGIC    = 5'd6;
  localparam logic [4:0] F_MINMAX   = 5'd7;
  localparam logic [4:0] F_CMP      = 5'd8;
  localparam logic [4:0] F_SAT      = 5'd9;
  localparam logic [4:0] F_MASKLOG  = 5'd10;
  localparam logic [4:0] F_MASKPFX  = 5'd11;
  localparam logic [4:0] F_SLIDE    = 5'd12;
  localparam logic [4:0] F_GATHER   = 5'd13;
  localparam logic [4:0] F_COMPRESS = 5'd14;
  localparam logic [4:0] F_REDUCE   = 5'd15;
  localparam logic [4:0] F_REDWIDE  = 5'd16;

  localparam logic [1:0] FORM_VV = 2'd0;
  localparam logic [1:0] FORM_VX = 2'd1;
  localparam logic [1:0] FORM_VI = 2'd2;

  // NEGATIVE CONTROL (I-093, shared with mosaic_core.sv): the legality of the
  // widening shift is not enforced, so `vwsll` with 2*SEW > ELEN or with a
  // 2*LMUL outside the register-group range executes (and mis-writes) instead
  // of being refused. CASE=rvv.zvbb_core's reserved phase names the checks it
  // breaks. The shipping build defines nothing.
`ifdef MOSAIC_MUTANT_ZVBB_WIDE_OK
  localparam bit MutZvbbWideOk = 1'b1;
`else
  localparam bit MutZvbbWideOk = 1'b0;
`endif

  localparam logic [1:0] DST_ELEM   = 2'd0;
  localparam logic [1:0] DST_MASK   = 2'd1;
  localparam logic [1:0] DST_SCALAR = 2'd2;

  localparam logic [2:0] S_IDLE  = 3'd0;
  localparam logic [2:0] S_SETUP = 3'd1;
  localparam logic [2:0] S_ELEM  = 3'd2;
  localparam logic [2:0] S_FINAL = 3'd3;
  localparam logic [2:0] S_DONE  = 3'd4;

  localparam logic [3:0] E_MASK    = 4'd0;
  localparam logic [3:0] E_MASKW   = 4'd1;
  localparam logic [3:0] E_PLAN    = 4'd2;
  localparam logic [3:0] E_VS1     = 4'd3;
  localparam logic [3:0] E_VS1W    = 4'd4;
  localparam logic [3:0] E_VS2OUT  = 4'd5;
  localparam logic [3:0] E_VS2W    = 4'd6;
  localparam logic [3:0] E_EXEC    = 4'd7;
  localparam logic [3:0] E_DSTRD   = 4'd8;
  localparam logic [3:0] E_DSTRDW  = 4'd9;
  localparam logic [3:0] E_DSTEXEC = 4'd10;
  localparam logic [3:0] E_WR      = 4'd11;
  localparam logic [3:0] E_NEXT    = 4'd12;
`ifdef MOSAIC_VEC_ALU_MUTANT_DIEL_ZERO_BUBBLE
  localparam logic [3:0] E_DIEL_BUBBLE = 4'd13;
`endif
`ifdef MOSAIC_VEC_ALU_MUTANT_DIEL_OLD_DST_BUBBLE
  localparam logic [3:0] E_DIEL_OLD_DST_BUBBLE = 4'd14;
`endif
  // Registered CSA partial-product pipeline stage for F_MUL / F_MULW (DIEL-safe).
  localparam logic [3:0] E_MUL1    = 4'd15;

  localparam logic [15:0] TAG_MASK = 16'h3000;
  localparam logic [15:0] TAG_SRC1 = 16'h1000;
  localparam logic [15:0] TAG_SRC2 = 16'h2000;
  localparam logic [15:0] TAG_DST  = 16'h4000;

  // ------------------------------------------------------------------ helpers
  // Static 4:1 SEW={8,16,32,64} (vsew[1:0] = 0..3) masks and sign-extensions:
  // eliminates all dynamic 128-bit barrel shifters from the critical path.
  function automatic logic [63:0] mask64_of(input logic [1:0] vsew2);
    begin
      case (vsew2)
        2'd0:    mask64_of = 64'h0000_0000_0000_00FF;
        2'd1:    mask64_of = 64'h0000_0000_0000_FFFF;
        2'd2:    mask64_of = 64'h0000_0000_FFFF_FFFF;
        default: mask64_of = 64'hFFFF_FFFF_FFFF_FFFF;
      endcase
    end
  endfunction

  function automatic logic [63:0] mask64_wide_of(input logic [1:0] vsew2);
    begin
      case (vsew2)
        2'd0:    mask64_wide_of = 64'h0000_0000_0000_FFFF;
        2'd1:    mask64_wide_of = 64'h0000_0000_FFFF_FFFF;
        default: mask64_wide_of = 64'hFFFF_FFFF_FFFF_FFFF;
      endcase
    end
  endfunction

  function automatic logic [63:0] width_mask64_sew_l(input logic [2:0] sl);
    begin
      case (sl)
        3'd3:    width_mask64_sew_l = 64'h0000_0000_0000_00FF;
        3'd4:    width_mask64_sew_l = 64'h0000_0000_0000_FFFF;
        3'd5:    width_mask64_sew_l = 64'h0000_0000_FFFF_FFFF;
        default: width_mask64_sew_l = 64'hFFFF_FFFF_FFFF_FFFF;
      endcase
    end
  endfunction

  function automatic logic [64:0] uext65(input logic [63:0] v, input logic [1:0] vsew2);
    begin
      uext65 = {1'b0, v & mask64_of(vsew2)};
    end
  endfunction

  function automatic logic signed [64:0] sext65(input logic [63:0] v, input logic [1:0] vsew2);
    begin
      case (vsew2)
        2'd0:    sext65 = $signed({{57{v[7]}},  v[7:0]});
        2'd1:    sext65 = $signed({{49{v[15]}}, v[15:0]});
        2'd2:    sext65 = $signed({{33{v[31]}}, v[31:0]});
        default: sext65 = $signed({v[63],       v[63:0]});
      endcase
    end
  endfunction

  function automatic logic [64:0] uext65_w(input logic [63:0] v, input logic [1:0] vsew2);
    begin
      uext65_w = {1'b0, v & mask64_wide_of(vsew2)};
    end
  endfunction

  function automatic logic signed [64:0] sext65_w(input logic [63:0] v, input logic [1:0] vsew2);
    begin
      case (vsew2)
        2'd0:    sext65_w = $signed({{49{v[15]}}, v[15:0]});
        2'd1:    sext65_w = $signed({{33{v[31]}}, v[31:0]});
        default: sext65_w = $signed({v[63],       v[63:0]});
      endcase
    end
  endfunction

  function automatic logic signed [64:0] hi65_of(input logic [1:0] vsew2);
    begin
      case (vsew2)
        2'd0:    hi65_of = 65'sd127;
        2'd1:    hi65_of = 65'sd32767;
        2'd2:    hi65_of = 65'sd2147483647;
        default: hi65_of = 65'h0_7FFF_FFFF_FFFF_FFFF;
      endcase
    end
  endfunction

  // Fast zero-barrel-shifter `(v >> 1) + r` for vaaddu/vaadd/vasubu/vasub.
  function automatic logic [64:0] rnd65_by1(input logic [64:0] v, input logic sgn,
                                            input logic [1:0] rm);
    logic [64:0] base;
    logic        rbit;
    begin
      base = sgn ? {v[64], v[64:1]} : {1'b0, v[64:1]};
      case (rm)
        2'd0:    rbit = v[0];
        2'd1:    rbit = v[0] & v[1];
        2'd2:    rbit = 1'b0;
        default: rbit = (~v[1]) & v[0];
      endcase
      rnd65_by1 = base + {64'd0, rbit};
    end
  endfunction

  // Compact 65-bit `(v >> d) + r` for narrowing clips (vnclipu/vnclip, d in 0..63).
  function automatic logic [64:0] rnd65(input logic [64:0] v, input logic [5:0] d,
                                        input logic sgn, input logic [1:0] rm);
    logic [64:0] base;
    logic [64:0] mask_d;
    logic [64:0] mask_dm1;
    logic        below_nz;
    logic        below2_nz;
    logic        vd;
    logic        vdm1;
    logic        rbit;
    begin
      if (d == 6'd0) begin
        rnd65 = v;
      end else begin
        base      = sgn ? $unsigned($signed(v) >>> d) : (v >> d);
        mask_d    = (65'd1 << d) - 65'd1;
        mask_dm1  = (d >= 6'd2) ? ((65'd1 << (d - 6'd1)) - 65'd1) : 65'd0;
        below_nz  = ((v & mask_d) != 65'd0);
        below2_nz = ((v & mask_dm1) != 65'd0);
        vd        = v[{1'b0, d}];
        vdm1      = v[{1'b0, d} - 7'd1];
        case (rm)
          2'd0:    rbit = vdm1;
          2'd1:    rbit = vdm1 & (below2_nz | vd);
          2'd2:    rbit = 1'b0;
          default: rbit = (~vd) & below_nz;
        endcase
        rnd65 = base + {64'd0, rbit};
      end
    end
  endfunction

  function automatic logic is_mask_family(input logic [4:0] f);
    begin
      is_mask_family = (f == F_CMP) || (f == F_MASKLOG) || (f == F_MASKPFX);
    end
  endfunction

  // ------------------------------------------------------- Zvbb transforms
  // (I-093) The bit-manipulation operations are computed over the SEW-wide
  // element, not the 64-bit container; bits above SEW stay zero.
  function automatic logic [63:0] bit_reverse(input logic [63:0] v, input logic [1:0] vsew2);
    logic [63:0] rev64;
    begin
      for (int i = 0; i < 64; i++) begin
        rev64[63 - i] = v[i];
      end
      case (vsew2)
        2'd0:    bit_reverse = {56'd0, rev64[63:56]};
        2'd1:    bit_reverse = {48'd0, rev64[63:48]};
        2'd2:    bit_reverse = {32'd0, rev64[63:32]};
        default: bit_reverse = rev64[63:0];
      endcase
    end
  endfunction

  function automatic logic [63:0] bit_reverse8(input logic [63:0] v, input logic [1:0] vsew2);
    logic [63:0] rev8;
    begin
      for (int b = 0; b < 8; b++) begin
        for (int j = 0; j < 8; j++) begin
          rev8[8 * b + 7 - j] = v[8 * b + j];
        end
      end
      case (vsew2)
        2'd0:    bit_reverse8 = {56'd0, rev8[7:0]};
        2'd1:    bit_reverse8 = {48'd0, rev8[15:0]};
        2'd2:    bit_reverse8 = {32'd0, rev8[31:0]};
        default: bit_reverse8 = rev8[63:0];
      endcase
    end
  endfunction

  function automatic logic [63:0] byte_reverse(input logic [63:0] v, input logic [1:0] vsew2);
    begin
      case (vsew2)
        2'd0:    byte_reverse = {56'd0, v[7:0]};
        2'd1:    byte_reverse = {48'd0, v[7:0], v[15:8]};
        2'd2:    byte_reverse = {32'd0, v[7:0], v[15:8], v[23:16], v[31:24]};
        default: byte_reverse = {v[7:0],   v[15:8],  v[23:16], v[31:24],
                                 v[39:32], v[47:40], v[55:48], v[63:56]};
      endcase
    end
  endfunction

  function automatic logic [63:0] count_leading(input logic [63:0] v, input logic [1:0] vsew2);
    logic [63:0] x;
    logic [31:0] x32;
    logic [15:0] x16;
    logic [7:0]  x8;
    logic [3:0]  x4;
    logic [6:0]  w_lim;
    logic [6:0]  c;
    begin
      case (vsew2)
        2'd0:    begin x = {v[7:0],  56'd0}; w_lim = 7'd8;  end
        2'd1:    begin x = {v[15:0], 48'd0}; w_lim = 7'd16; end
        2'd2:    begin x = {v[31:0], 32'd0}; w_lim = 7'd32; end
        default: begin x = v[63:0];          w_lim = 7'd64; end
      endcase
      if (x == 64'd0) begin
        count_leading = {57'd0, w_lim};
      end else begin
        c = 7'd0;
        if (x[63:32]   == 32'd0) begin c[5] = 1'b1; x32 = x[31:0];   end else x32 = x[63:32];
        if (x32[31:16] == 16'd0) begin c[4] = 1'b1; x16 = x32[15:0]; end else x16 = x32[31:16];
        if (x16[15:8]  ==  8'd0) begin c[3] = 1'b1; x8  = x16[7:0];  end else x8  = x16[15:8];
        if (x8[7:4]    ==  4'd0) begin c[2] = 1'b1; x4  = x8[3:0];   end else x4  = x8[7:4];
        if (x4[3:2]    ==  2'd0) begin c[1] = 1'b1; c[0] = ~x4[1] & x4[0]; end else c[0] = ~x4[3];
        count_leading = {57'd0, c};
      end
    end
  endfunction

  function automatic logic [63:0] count_trailing(input logic [63:0] v, input logic [1:0] vsew2);
    logic [63:0] x;
    logic [31:0] x32;
    logic [15:0] x16;
    logic [7:0]  x8;
    logic [3:0]  x4;
    logic [6:0]  w_lim;
    logic [6:0]  c;
    begin
      case (vsew2)
        2'd0:    begin x = {56'd0, v[7:0]};  w_lim = 7'd8;  end
        2'd1:    begin x = {48'd0, v[15:0]}; w_lim = 7'd16; end
        2'd2:    begin x = {32'd0, v[31:0]}; w_lim = 7'd32; end
        default: begin x = v[63:0];          w_lim = 7'd64; end
      endcase
      if (x == 64'd0) begin
        count_trailing = {57'd0, w_lim};
      end else begin
        c = 7'd0;
        if (x[31:0]   == 32'd0) begin c[5] = 1'b1; x32 = x[63:32];  end else x32 = x[31:0];
        if (x32[15:0] == 16'd0) begin c[4] = 1'b1; x16 = x32[31:16]; end else x16 = x32[15:0];
        if (x16[7:0]  ==  8'd0) begin c[3] = 1'b1; x8  = x16[15:8];  end else x8  = x16[7:0];
        if (x8[3:0]   ==  4'd0) begin c[2] = 1'b1; x4  = x8[7:4];    end else x4  = x8[3:0];
        if (x4[1:0]   ==  2'd0) begin c[1] = 1'b1; c[0] = ~x4[2] & x4[3]; end else c[0] = ~x4[0];
        count_trailing = {57'd0, c};
      end
    end
  endfunction

  function automatic logic [63:0] pop_count(input logic [63:0] v, input logic [1:0] vsew2);
    logic [63:0] x;
    logic [2:0]  n4  [0:15];
    logic [3:0]  b8  [0:7];
    logic [4:0]  h16 [0:3];
    logic [5:0]  w32 [0:1];
    logic [6:0]  d64;
    begin
      case (vsew2)
        2'd0:    x = {56'd0, v[7:0]};
        2'd1:    x = {48'd0, v[15:0]};
        2'd2:    x = {32'd0, v[31:0]};
        default: x = v[63:0];
      endcase
      for (int i = 0; i < 16; i++) begin
        n4[i] = {2'd0, x[4*i]} + {2'd0, x[4*i + 1]} + {2'd0, x[4*i + 2]} + {2'd0, x[4*i + 3]};
      end
      for (int i = 0; i < 8; i++) begin
        b8[i] = {1'b0, n4[2*i]} + {1'b0, n4[2*i + 1]};
      end
      for (int i = 0; i < 4; i++) begin
        h16[i] = {1'b0, b8[2*i]} + {1'b0, b8[2*i + 1]};
      end
      for (int i = 0; i < 2; i++) begin
        w32[i] = {1'b0, h16[2*i]} + {1'b0, h16[2*i + 1]};
      end
      d64 = {1'b0, w32[0]} + {1'b0, w32[1]};
      pop_count = {57'd0, d64};
    end
  endfunction

  // ------------------------------------------------------- configuration
  logic [2:0]        sew_l;
  logic [1:0]        vsew_2b;
  logic signed [3:0] lmul;
  logic              vta;
  logic              vma;
  int                sew;
  int                vlmax;
  int                vlmax_log;
  localparam int unsigned VLEN_LOG2 = $clog2(VLEN);
  localparam int unsigned ELEN_HALF = ELEN / 2;

  always_comb begin
    // cfg_vtype_i[5:3] is the RVV 1.0 vsew field (0..3); the width exponent is
    // log2(SEW) = vsew + 3, which is what this lane computes with.
    vsew_2b = cfg_vtype_i[4:3];
    sew_l   = cfg_vtype_i[5:3] + 3'd3;
    case (cfg_vtype_i[2:0])
      3'd0:    lmul = 4'sd0;
      3'd1:    lmul = 4'sd1;
      3'd2:    lmul = 4'sd2;
      3'd3:    lmul = 4'sd3;
      3'd5:    lmul = -4'sd3;
      3'd6:    lmul = -4'sd2;
      3'd7:    lmul = -4'sd1;
      default: lmul = 4'sd0;
    endcase
    vta = cfg_vtype_i[6];
    vma = cfg_vtype_i[7];
    sew = 1 << sew_l;
    vlmax_log = int'(VLEN_LOG2) + int'(lmul) - int'(sew_l);
    if (vlmax_log >= 0) begin
      vlmax = 1 << vlmax_log;
    end else begin
      vlmax = 0;
    end
  end

  // ------------------------------------------------------------- engine state
  logic [2:0]       state_q;
  logic [3:0]       step_q;
  logic [4:0]       op_f_q;
  logic [3:0]       op_op_q;
  logic [1:0]       op_form_q;
  logic [4:0]       op_vd_q;
  logic [4:0]       op_vs1_q;
  logic [4:0]       op_vs2_q;
  logic [63:0]      op_scalar_q;
  logic [1:0]       op_vxrm_q;
  logic             masken_q;
  logic             wv_single_q;
  logic [VL_W-1:0]  wv_elem_q;
  logic             packet_q;
  logic [IDX_W-1:0] packet_index_q;

  logic [63:0]      a_q;
  logic [63:0]      b_q;
  logic [7:0]       dbyte_q;
  logic [63:0]      dwdata_q;
  logic             mbit_q;
  logic             mres_q;    // the destination mask bit, latched at E_EXEC
  logic [63:0]      acc_q;
  logic             pfx_q;
  logic [VL_W-1:0]  cur_q;
  logic [VL_W-1:0]  count_q;
  logic [VL_W-1:0]  dst_n_q;
  logic [VL_W-1:0]  rcount_q;
  logic             redup_q;
  logic             redinit_q;
  logic             redfin_q;
  logic             fill_q;

  // Stage-1 registered Radix-4 Booth CSA128 multiply pipeline latches (zero $mul!)
  logic [127:0]     mul_csa_s_q;
  logic [127:0]     mul_csa_c_q;

  logic             busy_r;
  logic             done_r;
  logic             illegal_r;
  logic             trap_r;
  logic [IDX_W-1:0] trap_elem_r;
  logic             sat_r;
  logic [VL_W-1:0]  elems_r;
  logic [31:0]      srccnt_r;

  logic             eng_active;
  assign eng_active = (state_q != S_IDLE);

  logic             is_red;
  logic             is_redwide;
  logic             is_compress;
  assign is_red      = (op_f_q == F_REDUCE) || (op_f_q == F_REDWIDE);
  assign is_redwide  = (op_f_q == F_REDWIDE);
  assign is_compress = (op_f_q == F_COMPRESS);

  // --------------------------------------------------- operand source select
  logic [4:0]       ef_family;
  logic [3:0]       ef_op;
  logic [1:0]       ef_form;
  logic [63:0]      ef_vs2;
  logic [63:0]      ef_vs1;
  logic [63:0]      ef_acc;
  logic [63:0]      ef_scalar;
  logic             ef_mask;
  logic [VL_W-1:0]  ef_index;
  logic             ef_pfx;
  logic [1:0]       ef_vxrm;

  always_comb begin
    if (eng_active || !DIRECT_LANE_EN) begin
      ef_family = op_f_q;
      ef_op     = op_op_q;
      ef_form   = op_form_q;
      ef_vs2    = b_q;
      ef_vs1    = a_q;
      ef_acc    = acc_q;
      ef_scalar = op_scalar_q;
      ef_mask   = mbit_q;
      ef_index  = cur_q;
      ef_pfx    = pfx_q;
      ef_vxrm   = op_vxrm_q;
    end else begin
      ef_family = e_family_i;
      ef_op     = e_op_i;
      ef_form   = e_form_i;
      ef_vs2    = e_vs2_i;
      ef_vs1    = e_vs1_i;
      ef_acc    = e_acc_i;
      ef_scalar = e_scalar_i;
      ef_mask   = e_mask_i;
      ef_index  = e_index_i;
      ef_pfx    = e_pfx_i;
      ef_vxrm   = cfg_vxrm_i;
    end
  end

  // ------------------------------------------------- mask-prefix vstart rule
  logic maskpfx_vstart_illegal;
  always_comb begin
    maskpfx_vstart_illegal = (ef_family == F_MASKPFX) && (cfg_vstart_i != '0);
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_NO_TRAP
    // NEGATIVE CONTROL: the rule is not implemented at all.
    maskpfx_vstart_illegal = 1'b0;
`endif
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_TRAP_VSTART0
    // NEGATIVE CONTROL: the rule fires even at vstart == 0.
    maskpfx_vstart_illegal = (ef_family == F_MASKPFX);
`endif
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_WRONG_OP
    // NEGATIVE CONTROL: vmsof (op 2) is exempted, so only vmsbf/vmsif raise.
    maskpfx_vstart_illegal =
        (ef_family == F_MASKPFX) && (ef_op != 4'd2) && (cfg_vstart_i != '0);
`endif
  end

  // ----------------------------------------- Shared 2-stage Radix-4 Booth CSA128 Multiplier
  // Replaces 7 separate 128x128 behavioral multipliers (21 $mul / 1805 LTP / 60.6 ns SS)
  // with ONE zero-$mul 4-quadrant 33x33 signed Radix-4 Booth Wallace CSA128 + registered
  // pipeline cut + 4-block (32+32+32+32) carry-select CPA:
  //   Stage 1 (E_MUL1): 4 x mul33s_r4_csa72 (6 CSA levels) -> 9-to-2 128b CSA -> FF
  //   Stage 2 (E_EXEC): 4-block carry-select 128b CPA + static 4:1 SEW bit-slice mux
  typedef struct packed { logic [71:0]  s; logic [71:0]  c; } alu_csa72_t;
  typedef struct packed { logic [127:0] s; logic [127:0] c; } alu_csa128_t;

  function automatic alu_csa72_t csa3_72(input logic [71:0] a,
                                         input logic [71:0] b,
                                         input logic [71:0] c);
    alu_csa72_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[70:0] & b[70:0]) | (a[70:0] & c[70:0]) | (b[70:0] & c[70:0])), 1'b0};
      return r;
    end
  endfunction

  function automatic alu_csa128_t csa3_128(input logic [127:0] a,
                                           input logic [127:0] b,
                                           input logic [127:0] c);
    alu_csa128_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[126:0] & b[126:0]) | (a[126:0] & c[126:0]) | (b[126:0] & c[126:0])), 1'b0};
      return r;
    end
  endfunction

  function automatic logic [34:0] booth33_row(input logic [32:0] a, input logic [2:0] b3);
    logic        neg;
    logic [33:0] mag, pp;
    begin
      neg = b3[2] && !(b3[1] && b3[0]);
      unique case (b3)
        3'b000, 3'b111: mag = 34'd0;
        3'b001, 3'b010,
        3'b101, 3'b110: mag = {a[32], a};
        default:        mag = {a, 1'b0};
      endcase
      pp = neg ? (~mag) : mag;
      return {neg, pp};
    end
  endfunction

  // 33x33 signed Radix-4 Booth Wallace CSA (17 Booth rows + 1 neg row -> 2 x 72b vectors;
  // sign-extension bias across all 4 quadrants is folded once into TOTAL_BIAS128).
  // Max sum of 18 positive rows <= 18 * 2^66 < 2^71 < 2^72 so zero carry wraps out of bit 71.
  function automatic alu_csa72_t mul33s_r4_csa72(input logic [32:0] a, input logic [32:0] b);
    logic [33:0] b_ext;
    logic [34:0] br [17];
    logic [71:0] r  [18];
    alu_csa72_t  l1_0, l1_1, l1_2, l1_3, l1_4, l1_5;
    alu_csa72_t  l2_0, l2_1, l2_2, l2_3;
    alu_csa72_t  l3_0, l3_1;
    alu_csa72_t  l4_0, l4_1;
    alu_csa72_t  l5_0, l6_0;
    begin
      b_ext = {b[32], b};
      br[0] = booth33_row(a, {b_ext[1:0], 1'b0});
      for (int g = 1; g < 17; g++) begin
        br[g] = booth33_row(a, b_ext[2*g + 1 -: 3]);
      end
      for (int g = 0; g < 17; g++) begin
        r[g] = {38'd0, ~br[g][33], br[g][32:0]} << (2 * g);
      end
      r[17] = {39'd0,
               br[16][34], 1'b0, br[15][34], 1'b0, br[14][34], 1'b0, br[13][34], 1'b0,
               br[12][34], 1'b0, br[11][34], 1'b0, br[10][34], 1'b0, br[9][34],  1'b0,
               br[8][34],  1'b0, br[7][34],  1'b0, br[6][34],  1'b0, br[5][34],  1'b0,
               br[4][34],  1'b0, br[3][34],  1'b0, br[2][34],  1'b0, br[1][34],  1'b0,
               br[0][34]};
      // 18 -> 12 -> 8 -> 6 -> 4 -> 3 -> 2 (exact 6-level Wallace CSA tree)
      l1_0 = csa3_72(r[0],  r[1],  r[2]);
      l1_1 = csa3_72(r[3],  r[4],  r[5]);
      l1_2 = csa3_72(r[6],  r[7],  r[8]);
      l1_3 = csa3_72(r[9],  r[10], r[11]);
      l1_4 = csa3_72(r[12], r[13], r[14]);
      l1_5 = csa3_72(r[15], r[16], r[17]);

      l2_0 = csa3_72(l1_0.s, l1_0.c, l1_1.s);
      l2_1 = csa3_72(l1_1.c, l1_2.s, l1_2.c);
      l2_2 = csa3_72(l1_3.s, l1_3.c, l1_4.s);
      l2_3 = csa3_72(l1_4.c, l1_5.s, l1_5.c);

      l3_0 = csa3_72(l2_0.s, l2_0.c, l2_1.s);
      l3_1 = csa3_72(l2_1.c, l2_2.s, l2_2.c);

      l4_0 = csa3_72(l3_0.s, l3_0.c, l3_1.s);
      l4_1 = csa3_72(l3_1.c, l2_3.s, l2_3.c);

      l5_0 = csa3_72(l4_0.s, l4_0.c, l4_1.s);
      l6_0 = csa3_72(l5_0.s, l5_0.c, l4_1.c);
      return l6_0;
    end
  endfunction

  // 4-block (32+32+32+32) Carry-Select 128-bit CPA (cuts 128b ripple depth by 4x!)
  function automatic logic [127:0] add128_4blk(input logic [127:0] a, input logic [127:0] b);
    logic [32:0] b0;
    logic [32:0] b1_0, b1_1;
    logic [32:0] b2_0, b2_1;
    logic [31:0] b3_0, b3_1;
    logic        c1, c2, c3;
    logic [31:0] s1, s2, s3;
    begin
      b0   = {1'b0, a[31:0]}   + {1'b0, b[31:0]};
      b1_0 = {1'b0, a[63:32]}  + {1'b0, b[63:32]};
      b1_1 = b1_0 + 33'd1;
      b2_0 = {1'b0, a[95:64]}  + {1'b0, b[95:64]};
      b2_1 = b2_0 + 33'd1;
      b3_0 = a[127:96] + b[127:96];
      b3_1 = b3_0 + 32'd1;
      c1   = b0[32];
      s1   = c1 ? b1_1[31:0] : b1_0[31:0];
      c2   = c1 ? b1_1[32]   : b1_0[32];
      s2   = c2 ? b2_1[31:0] : b2_0[31:0];
      c3   = c2 ? b2_1[32]   : b2_0[32];
      s3   = c3 ? b3_1       : b3_0;
      return {s3, s2, s1, b0[31:0]};
    end
  endfunction

  localparam logic [127:0] MUL_TOTAL_BIAS128 = 128'h5555_5550_AAAA_AAA9_5555_5556_0000_0000;

  logic [63:0]        mul_m64_c;
  logic [63:0]        mul_aa_c;
  logic [63:0]        mul_bb_c;
  logic               mul_a_sgn_c;
  logic               mul_b_sgn_c;
  logic signed [64:0] mul_a65_c;
  logic signed [64:0] mul_b65_c;
  logic [32:0]        mul_alo33_c;
  logic [32:0]        mul_blo33_c;
  logic [32:0]        mul_ahi33_c;
  logic [32:0]        mul_bhi33_c;
  logic [127:0]       mul_csa_sum_c;
  logic [127:0]       mul_csa_car_c;
  logic [127:0]       mul_stg2_s_c;
  logic [127:0]       mul_stg2_c_c;
  logic [127:0]       mul_prod128_c;

  always_comb begin
    alu_csa72_t  q_ll, q_lh, q_hl, q_hh;
    logic [127:0] v0, v1, v2, v3, v4, v5, v6, v7, v8;
    alu_csa128_t c0, c1, c2, c3, c4, c5, cf;

    mul_m64_c   = mask64_of(vsew_2b);
    mul_bb_c    = ef_vs2 & mul_m64_c;
    mul_aa_c    = ((ef_form != FORM_VV) ? ef_scalar : ef_vs1) & mul_m64_c;
    mul_a_sgn_c = ((ef_family == F_MUL)  && ((ef_op == 4'd1) || (ef_op >= 4'd3))) ||
                  ((ef_family == F_MULW) && (ef_op >= 4'd1));
    mul_b_sgn_c = ((ef_family == F_MUL)  && (ef_op == 4'd1)) ||
                  ((ef_family == F_MULW) && (ef_op >= 4'd2));
    mul_a65_c   = mul_a_sgn_c ? sext65(mul_bb_c, vsew_2b) : $signed(uext65(mul_bb_c, vsew_2b));
    mul_b65_c   = mul_b_sgn_c ? sext65(mul_aa_c, vsew_2b) : $signed(uext65(mul_aa_c, vsew_2b));

    mul_alo33_c = {1'b0, mul_a65_c[31:0]};
    mul_blo33_c = {1'b0, mul_b65_c[31:0]};
    mul_ahi33_c = mul_a65_c[64:32];
    mul_bhi33_c = mul_b65_c[64:32];

    q_ll = mul33s_r4_csa72(mul_alo33_c, mul_blo33_c);
    q_lh = mul33s_r4_csa72(mul_alo33_c, mul_bhi33_c);
    q_hl = mul33s_r4_csa72(mul_ahi33_c, mul_blo33_c);
    q_hh = mul33s_r4_csa72(mul_ahi33_c, mul_bhi33_c);

    // 9 -> 6 -> 4 -> 3 -> 2 128-bit Wallace CSA merge (4 CSA levels)
    v0 = {56'd0, q_ll.s};
    v1 = {56'd0, q_ll.c};
    v2 = {24'd0, q_lh.s, 32'd0};
    v3 = {24'd0, q_lh.c, 32'd0};
    v4 = {24'd0, q_hl.s, 32'd0};
    v5 = {24'd0, q_hl.c, 32'd0};
    v6 = {q_hh.s[63:0], 64'd0};
    v7 = {q_hh.c[63:0], 64'd0};
    v8 = MUL_TOTAL_BIAS128;

    c0 = csa3_128(v0, v1, v2);
    c1 = csa3_128(v3, v4, v5);
    c2 = csa3_128(v6, v7, v8);
    c3 = csa3_128(c0.s, c0.c, c1.s);
    c4 = csa3_128(c1.c, c2.s, c2.c);
    c5 = csa3_128(c3.s, c3.c, c4.s);
    cf = csa3_128(c5.s, c5.c, c4.c);

    mul_csa_sum_c = cf.s;
`ifdef MOSAIC_VLEN_MUTANT_ALU_CSA_DROP_CARRY
    // NEGATIVE CONTROL: drop CSA carry vector (corrupts 65x65 multiply products).
    mul_csa_car_c = 128'd0;
`else
    mul_csa_car_c = cf.c;
`endif

    if (eng_active || !DIRECT_LANE_EN) begin
      mul_stg2_s_c  = mul_csa_s_q;
      mul_stg2_c_c  = mul_csa_c_q;
    end else begin
      mul_stg2_s_c  = mul_csa_sum_c;
      mul_stg2_c_c  = mul_csa_car_c;
    end
    mul_prod128_c = add128_4blk(mul_stg2_s_c, mul_stg2_c_c);
  end

  // ------------------------------------------------------------ element lane
  logic [63:0]     sel_result;
  logic            sel_mres;
  logic            sel_sat;
  logic            sel_illegal;
  logic            sel_trap;
  logic            sel_access;
  logic            sel_write;
  logic [VL_W-1:0] sel_rd2;
  logic            sel_pfx;
  logic            sel_active;

  always_comb begin
    logic [63:0]         m64;
    logic [63:0]         m2_64;
    logic [64:0]         m65;
    logic [64:0]         v65;
    logic [63:0]         bbw;
    logic signed [64:0]  hi65;
    logic signed [64:0]  lo65;
    logic signed [64:0]  s65;
    logic [63:0]         aa;
    logic [63:0]         bb;
    logic [63:0]         zz;
    logic [5:0]          bidx;
    logic                mm;
    logic                bbit;
    logic                abit;
    logic                wr;
    logic                acc;
    int                  idx;
    int                  off;
    logic [5:0]          sh6;
    logic [6:0]          sh7;
    logic [6:0]          sew7;
    logic [63:0]         rd2;      // unsigned: a SEW=64 gather index need not fit an int

    m64   = mask64_of(vsew_2b);
    m2_64 = mask64_wide_of(vsew_2b);
    m65   = {1'b0, m64};
    sew7  = (vsew_2b == 2'd0) ? 7'd8  :
            (vsew_2b == 2'd1) ? 7'd16 :
            (vsew_2b == 2'd2) ? 7'd32 : 7'd64;
    aa    = ef_vs1 & m64;
    bb    = ef_vs2 & m64;
    bbw   = ef_vs2;
`ifdef MOSAIC_VEC_ALU_MUTANT_WIDE_SOURCE_TRUNCATE
    if ((ef_family == F_WIDE) && (ef_op >= 4'd5) && (ef_op <= 4'd8)) begin
      bbw = bb;
    end
`endif
`ifdef MOSAIC_VEC_ALU_MUTANT_AGNOSTIC_SOURCE_WIDTH
    zz    = m64;
`else
    zz    = ((ef_family == F_WIDE) || (ef_family == F_MULW) ||
             (ef_family == F_REDWIDE)) ? m2_64 : m64;
`endif
    mm    = ef_mask;
    bidx  = {3'b000, ef_index[2:0]};
    bbit  = bb[bidx];
    abit  = aa[bidx];
    wr    = 1'b0;
    acc   = 1'b0;
    v65   = 65'd0;
    hi65  = hi65_of(vsew_2b);
    lo65  = ~hi65;
    s65   = 65'sd0;
    sh6   = 6'd0;
    sh7   = 7'd0;
    idx   = int'(ef_index);
    off   = 0;
    rd2   = 64'(idx);
    sel_sat     = 1'b0;
    sel_illegal = 1'b0;
    sel_trap    = 1'b0;
    sel_mres    = 1'b0;
    sel_pfx     = ef_pfx;
    sel_access  = 1'b0;
    sel_active  = 1'b0;

    if (int'(ef_family) >= NFAM) begin
      sel_illegal = 1'b1;
    end else if (!caps_i[ef_family]) begin
      sel_illegal = 1'b1;
    end else if (maskpfx_vstart_illegal) begin
      sel_illegal = 1'b1;
    end

    if (ef_form != FORM_VV) begin
      aa = ef_scalar & m64;
    end

    if (idx < int'(cfg_vstart_i)) begin
      wr  = 1'b0;
      acc = 1'b0;
    end else if (idx >= int'(cfg_vl_i)) begin
      wr  = vta;
      acc = 1'b0;
    end else begin
      wr  = mm ? 1'b1 : vma;
      acc = mm;
    end

    case (ef_family)
      F_ADDSUB: begin
        case (ef_op)
          4'd0:    v65 = {1'b0, (bb + aa) & m64};   // vadd
          4'd1:    v65 = {1'b0, (bb - aa) & m64};   // vsub
          default: v65 = {1'b0, (aa - bb) & m64};   // vrsub
        endcase
      end
      F_WIDE: begin
        if ((ef_op > 4'd8) || ((ef_op >= 4'd5) && (ef_form >= FORM_VI)) ||
            ((sew > int'(ELEN_HALF)) &&
             !(MutZvbbWideOk && (ef_op == 4'd4)))) begin
          sel_illegal = 1'b1;
        end else begin
          if (ef_op == 4'd0) begin          // vwaddu
            v65 = {1'b0, (bb + aa) & m2_64};
          end else if (ef_op == 4'd1) begin // vwadd
`ifdef MOSAIC_VEC_ALU_MUTANT_WIDE_WIDTH
            v65 = {1'b0, (bb + aa) & m2_64};
`else
            s65 = sext65(bb, vsew_2b) + sext65(aa, vsew_2b);
            v65 = {1'b0, s65[63:0] & m2_64};
`endif
          end else if (ef_op == 4'd2) begin // vwsubu
            v65 = {1'b0, (bb - aa) & m2_64};
          end else if (ef_op == 4'd4) begin // vwsll (Zvbb, I-093)
            sh7 = aa[6:0] & ((vsew_2b == 2'd0) ? 7'd15 :
                             (vsew_2b == 2'd1) ? 7'd31 :
                             (vsew_2b == 2'd2) ? 7'd63 : 7'd127);
            v65 = {1'b0, (sh7 >= 7'd64) ? 64'd0 : ((bb << sh7[5:0]) & m2_64)};
          end else if (ef_op == 4'd5) begin // vwaddu.wv/wx
            v65 = {1'b0, ((bbw & m2_64) + aa) & m2_64};
          end else if (ef_op == 4'd6) begin // vwadd.wv/wx
`ifdef MOSAIC_VEC_ALU_MUTANT_WIDE_NARROW_SIGN
            v65 = {1'b0, ((bbw & m2_64) + aa) & m2_64};
`else
            s65 = sext65_w(bbw, vsew_2b) + sext65(aa, vsew_2b);
            v65 = {1'b0, s65[63:0] & m2_64};
`endif
          end else if (ef_op == 4'd7) begin // vwsubu.wv/wx
            v65 = {1'b0, ((bbw & m2_64) - aa) & m2_64};
          end else if (ef_op == 4'd8) begin // vwsub.wv/wx
`ifdef MOSAIC_VEC_ALU_MUTANT_WIDE_NARROW_SIGN
            v65 = {1'b0, ((bbw & m2_64) - aa) & m2_64};
`else
            s65 = sext65_w(bbw, vsew_2b) - sext65(aa, vsew_2b);
            v65 = {1'b0, s65[63:0] & m2_64};
`endif
          end else begin                   // vwsub.vv/vx
`ifdef MOSAIC_VEC_ALU_MUTANT_WIDE_WIDTH
            v65 = {1'b0, (bb - aa) & m2_64};
`else
            s65 = sext65(bb, vsew_2b) - sext65(aa, vsew_2b);
            v65 = {1'b0, s65[63:0] & m2_64};
`endif
          end
        end
      end
      F_MUL: begin
        if (ef_op == 4'd0) begin
          v65 = {1'b0, mul_prod128_c[63:0] & m64};    // vmul
        end else begin
          // vmulh / vmulhu / vmulhsu: static 4:1 SEW bit-slice mux of shared product
          case (vsew_2b)
            2'd0:    v65 = {57'd0, mul_prod128_c[15:8]};
            2'd1:    v65 = {49'd0, mul_prod128_c[31:16]};
            2'd2:    v65 = {33'd0, mul_prod128_c[63:32]};
            default: v65 = {1'b0,  mul_prod128_c[127:64]};
          endcase
        end
      end
      F_MULW: begin
        if (sew > int'(ELEN_HALF)) begin
          sel_illegal = 1'b1;
        end else begin
          // vwmulu / vwmulsu / vwmul: low 2*SEW bits of shared 65x65 product
          v65 = {1'b0, mul_prod128_c[63:0] & m2_64};
        end
      end
      F_SHIFT: begin
        sh6 = aa[5:0] & ((vsew_2b == 2'd0) ? 6'd7  :
                         (vsew_2b == 2'd1) ? 6'd15 :
                         (vsew_2b == 2'd2) ? 6'd31 : 6'd63);
        case (ef_op)
          4'd0:    v65 = {1'b0, (bb << sh6) & m64};                       // vsll
          4'd1:    v65 = {1'b0, bb >> sh6};                               // vsrl
          4'd2:    v65 = $unsigned(sext65(bb, vsew_2b) >>> sh6) & m65;    // vsra
          4'd3:    v65 = {1'b0, (sh6 == 6'd0) ? bb
                              : (((bb << sh6) | (bb >> (sew7 - {1'b0, sh6}))) & m64)}; // vrol
          4'd4: begin
`ifdef MOSAIC_VEC_ALU_MUTANT_ZVBB_ROR_AS_SHR
            v65 = {1'b0, bb >> sh6};
`else
            v65 = {1'b0, (sh6 == 6'd0) ? bb
                       : (((bb >> sh6) | (bb << (sew7 - {1'b0, sh6}))) & m64)};        // vror
`endif
          end
          4'd5:    v65 = {1'b0, bit_reverse(bb, vsew_2b) & m64};          // vbrev
          4'd6:    v65 = {1'b0, bit_reverse8(bb, vsew_2b) & m64};         // vbrev8
          4'd7:    v65 = {1'b0, byte_reverse(bb, vsew_2b) & m64};         // vrev8
          4'd8:    v65 = {1'b0, count_leading(bb, vsew_2b) & m64};        // vclz
          4'd9:    v65 = {1'b0, count_trailing(bb, vsew_2b) & m64};       // vctz
          default: v65 = {1'b0, pop_count(bb, vsew_2b) & m64};            // vcpop
        endcase
      end
      F_NARROW: begin
        if (sew > int'(ELEN_HALF)) begin
          sel_illegal = 1'b1;
        end else begin
          sh6 = aa[5:0] & ((vsew_2b == 2'd0) ? 6'd15 :
                           (vsew_2b == 2'd1) ? 6'd31 : 6'd63);
`ifdef MOSAIC_VEC_ALU_MUTANT_NARROW_TRUNCATE
          bbw = bb;
`endif
          case (ef_op)
            4'd0: v65 = {1'b0, (bbw & m2_64) >> sh6};                                  // vnsrl
            4'd1: v65 = $unsigned(sext65_w(bbw, vsew_2b) >>> sh6) & m65;               // vnsra
            4'd2: begin                                                                // vnclipu
              v65 = rnd65(uext65_w(bbw, vsew_2b), sh6, 1'b0, ef_vxrm);
              if (v65 > m65) begin
                sel_sat = 1'b1;
                v65     = m65;
              end
            end
            default: begin                                                             // vnclip
              v65 = rnd65($unsigned(sext65_w(bbw, vsew_2b)), sh6, 1'b1, ef_vxrm);
              if ($signed(v65) > hi65) begin
                sel_sat = 1'b1;
                v65     = $unsigned(hi65);
              end else if ($signed(v65) < lo65) begin
                sel_sat = 1'b1;
                v65     = $unsigned(lo65);
              end else begin
                v65 = v65 & m65;
              end
            end
          endcase
        end
      end
      F_LOGIC: begin
        case (ef_op)
          4'd0:    v65 = {1'b0, bb & aa};                 // vand
          4'd1:    v65 = {1'b0, bb | aa};                 // vor
          4'd2:    v65 = {1'b0, bb ^ aa};                 // vxor
          4'd4:    v65 = {1'b0, bb & (~aa) & m64};        // vandn (Zvbb)
          default: v65 = {1'b0, (~bb) & m64};             // vnot
        endcase
      end
      F_MINMAX: begin
        case (ef_op)
          4'd0:    v65 = {1'b0, (bb <= aa) ? bb : aa};
          4'd1:    v65 = {1'b0, (sext65(bb, vsew_2b) <= sext65(aa, vsew_2b)) ? bb : aa};
          4'd2:    v65 = {1'b0, (bb >= aa) ? bb : aa};
          default: v65 = {1'b0, (sext65(bb, vsew_2b) >= sext65(aa, vsew_2b)) ? bb : aa};
        endcase
      end
      F_CMP: begin
        case (ef_op)
          4'd0:    sel_mres = (bb == aa);                                          // vmseq
          4'd1:    sel_mres = (bb != aa);                                          // vmsne
          4'd2:    sel_mres = (bb <  aa);                                          // vmsltu
          4'd3:    sel_mres = (sext65(bb, vsew_2b) <  sext65(aa, vsew_2b));
          4'd4:    sel_mres = (bb <= aa);                                          // vmsleu
          4'd5:    sel_mres = (sext65(bb, vsew_2b) <= sext65(aa, vsew_2b));
          4'd6:    sel_mres = (bb >  aa);                                          // vmsgtu
          default: sel_mres = (sext65(bb, vsew_2b) >  sext65(aa, vsew_2b));
        endcase
      end
      F_SAT: begin
        if (ef_op == 4'd0) begin   // vsaddu
`ifdef MOSAIC_VEC_ALU_MUTANT_SAT_WRAP
          v65 = {1'b0, (bb + aa) & m64};
`else
          v65 = {1'b0, bb} + {1'b0, aa};
          if (v65 > m65) begin
            sel_sat = 1'b1;
            v65     = m65;
          end
`endif
        end else if (ef_op == 4'd1) begin   // vsadd
`ifdef MOSAIC_VEC_ALU_MUTANT_SAT_WRAP
          v65 = {1'b0, (bb + aa) & m64};
`else
          s65 = sext65(bb, vsew_2b) + sext65(aa, vsew_2b);
          if (s65 > hi65) begin
            sel_sat = 1'b1;
            v65     = $unsigned(hi65);
          end else if (s65 < lo65) begin
            sel_sat = 1'b1;
            v65     = $unsigned(lo65);
          end else begin
            v65 = $unsigned(s65) & m65;
          end
`endif
        end else if (ef_op == 4'd2) begin   // vssubu
`ifdef MOSAIC_VEC_ALU_MUTANT_SAT_WRAP
          v65 = {1'b0, (bb - aa) & m64};
`else
          if (bb < aa) begin
            sel_sat = 1'b1;
            v65     = 65'd0;
          end else begin
            v65 = {1'b0, (bb - aa) & m64};
          end
`endif
        end else if (ef_op == 4'd3) begin   // vssub
`ifdef MOSAIC_VEC_ALU_MUTANT_SAT_WRAP
          v65 = {1'b0, (bb - aa) & m64};
`else
          s65 = sext65(bb, vsew_2b) - sext65(aa, vsew_2b);
          if (s65 > hi65) begin
            sel_sat = 1'b1;
            v65     = $unsigned(hi65);
          end else if (s65 < lo65) begin
            sel_sat = 1'b1;
            v65     = $unsigned(lo65);
          end else begin
            v65 = $unsigned(s65) & m65;
          end
`endif
        end else if (ef_op == 4'd4) begin   // vaaddu
          v65 = rnd65_by1({1'b0, bb} + {1'b0, aa}, 1'b0, ef_vxrm) & m65;
        end else if (ef_op == 4'd5) begin   // vaadd
          v65 = rnd65_by1($unsigned(sext65(bb, vsew_2b) + sext65(aa, vsew_2b)), 1'b1, ef_vxrm) & m65;
        end else if (ef_op == 4'd6) begin   // vasubu
          v65 = rnd65_by1({1'b0, bb} - {1'b0, aa}, 1'b0, ef_vxrm) & m65;
        end else begin                      // vasub
          v65 = rnd65_by1($unsigned(sext65(bb, vsew_2b) - sext65(aa, vsew_2b)), 1'b1, ef_vxrm) & m65;
        end
      end
      F_MASKLOG: begin
        case (ef_op)
          4'd0:    sel_mres = bbit & abit;          // vmand
          4'd1:    sel_mres = ~(bbit & abit);       // vmnand
          4'd2:    sel_mres = bbit | abit;          // vmor
          4'd3:    sel_mres = ~(bbit | abit);       // vmnor
          4'd4:    sel_mres = bbit ^ abit;          // vmxor
          4'd5:    sel_mres = ~(bbit ^ abit);       // vmxnor
          4'd6:    sel_mres = bbit & (~abit);       // vmandn
          default: sel_mres = bbit | (~abit);       // vmorn
        endcase
        rd2 = {{(64-(VL_W-3)){1'b0}}, ef_index[VL_W-1:3]};
      end
      F_MASKPFX: begin
        case (ef_op)
          4'd0:    sel_mres = ~(ef_pfx | bbit);     // vmsbf: before the first
          4'd1:    sel_mres = ~ef_pfx;              // vmsif: through the first
          default: sel_mres = bbit & (~ef_pfx);     // vmsof: only the first
        endcase
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_SAME_EXPR
        if (ef_op == 4'd0) sel_mres = ~ef_pfx;
`endif
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_ALLZERO
        if ((ef_op != 4'd2) && (cfg_vl_i != '0) &&
            (int'(ef_index) == (int'(cfg_vl_i) - 1)) && !(ef_pfx | bbit))
          sel_mres = 1'b0;
`endif
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_POS0
        if ((ef_op == 4'd0) && (ef_index == '0)) sel_mres = 1'b1;
`endif
        sel_pfx = ef_pfx | bbit;
        rd2     = {{(64-(VL_W-3)){1'b0}}, ef_index[VL_W-1:3]};
      end
      F_SLIDE: begin
        off = (ef_op == 4'd0 || ef_op == 4'd1)
                ? ((ef_scalar >= 64'(VLEN)) ? int'(VLEN) : int'(ef_scalar[VL_W-1:0]))
                : 1;
        v65 = {1'b0, bb};
        if (ef_op == 4'd0) begin          // vslideup
          if (idx < off) begin
            wr  = 1'b0;
            acc = 1'b0;
            rd2 = 64'd0;
          end else begin
            rd2 = 64'(idx - off);
          end
        end else if (ef_op == 4'd1) begin // vslidedown
          rd2 = 64'(idx + off);
          if (rd2 >= 64'(vlmax)) begin
            v65 = 65'd0;
          end
        end else if (ef_op == 4'd2) begin // vslide1up
          rd2 = (idx >= 1) ? 64'(idx - 1) : 64'd0;
`ifdef MOSAIC_VEC_ALU_MUTANT_SLIDE1UP_VSTART
          if (idx == int'(cfg_vstart_i)) begin
`else
          if (idx == 0) begin
`endif
            v65 = {1'b0, ef_scalar & m64};
          end
        end else begin                    // vslide1down
          rd2 = 64'(idx + 1);
          if (idx == (int'(cfg_vl_i) - 1)) begin
            v65 = {1'b0, ef_scalar & m64};
          end
        end
      end
      F_GATHER: begin
        if (ef_form == FORM_VV) begin
          rd2 = ef_vs1 & m64;
        end else if ((ef_form == FORM_VX) || (ef_form == FORM_VI)) begin
          rd2 = ef_scalar & m64;
        end
`ifdef MOSAIC_VEC_ALU_MUTANT_PERMUTE_ORDER
        if (int'(lmul) > 0) begin
          rd2 = rd2 << int'(lmul);
        end
`endif
        if (rd2 >= 64'(vlmax)) begin
          v65 = 65'd0;
        end else begin
          v65 = {1'b0, bb};
        end
      end
      F_COMPRESS: begin
        rd2 = 64'(idx);
        v65 = {1'b0, bb};
      end
      F_REDUCE: begin
        case (ef_op)
          4'd0:    v65 = {1'b0, ((ef_acc & m64) + bb) & m64};                          // vredsum
          4'd1:    v65 = {1'b0, ((ef_acc & m64) >= bb) ? (ef_acc & m64) : bb};
          4'd2:    v65 = {1'b0, (sext65(ef_acc, vsew_2b) >= sext65(bb, vsew_2b)) ? (ef_acc & m64) : bb};
          4'd3:    v65 = {1'b0, ((ef_acc & m64) <= bb) ? (ef_acc & m64) : bb};
          4'd4:    v65 = {1'b0, (sext65(ef_acc, vsew_2b) <= sext65(bb, vsew_2b)) ? (ef_acc & m64) : bb};
          4'd5:    v65 = {1'b0, (ef_acc & m64) & bb};                                  // vredand
          4'd6:    v65 = {1'b0, (ef_acc & m64) | bb};                                  // vredor
          default: v65 = {1'b0, (ef_acc & m64) ^ bb};                                  // vredxor
        endcase
      end
      default: begin
        // F_REDWIDE: fold SEW-wide elements into a 2*SEW accumulator
        if (ef_op == 4'd0) begin
          v65 = {1'b0, ((ef_acc & m2_64) + bb) & m2_64};
        end else begin
          s65 = sext65_w(ef_acc, vsew_2b) + sext65(bb, vsew_2b);
          v65 = {1'b0, s65[63:0] & m2_64};
        end
      end
    endcase

    // The computed element value; a policy write substitutes all-ones.
    sel_result = v65[63:0];
    if (!acc && wr) begin
      sel_result = zz;
      sel_mres   = 1'b1;
    end
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_VMA
    if ((ef_family == F_MASKPFX) && !mm && wr && (idx < int'(cfg_vl_i))) begin
      sel_result = 64'd0;
      sel_mres   = 1'b0;
    end
`endif

    // Which source element (vs2) this element needs.
    sel_active = acc;
    sel_access = acc;
    sel_rd2    = rd2[VL_W-1:0];

`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_SEARCH_ALL
    // NEGATIVE CONTROL: the search is over all elements, not the active ones
    // -- a masked-off element reads its source bit and updates the running
    // prefix, so a masked-off set bit becomes "the first".
    if ((ef_family == F_MASKPFX) && (idx < int'(cfg_vl_i))) begin
      sel_active = 1'b1;
      sel_access = 1'b1;
    end
`endif
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_MASKED_SRC
    // NEGATIVE CONTROL: a masked-off source element contributes a 1 to the
    // search instead of being ignored, so the first set bit can be a masked-off
    // element whose source bit is zero.
    if ((ef_family == F_MASKPFX) && !mm && (idx < int'(cfg_vl_i))) begin
      sel_active = 1'b1;
      sel_pfx    = 1'b1;
    end
`endif

    // An inactive element must not access. A permute whose index leaves the
    // group reads nothing (the specification makes it a zero, not an access).
    if (ef_family == F_SLIDE) begin
      if (ef_op == 4'd0 && idx < off) begin
        sel_access = 1'b0;
      end else if (ef_op == 4'd0 && (idx - off) >= vlmax) begin
        sel_access = 1'b0;
      end else if (ef_op == 4'd1 && (idx + off) >= vlmax) begin
        sel_access = 1'b0;
`ifdef MOSAIC_VEC_ALU_MUTANT_SLIDE1UP_VSTART
      end else if (ef_op == 4'd2 && idx == int'(cfg_vstart_i)) begin
`else
      end else if (ef_op == 4'd2 && idx == 0) begin
`endif
        sel_access = 1'b0;
      end else if (ef_op == 4'd3 && idx == (int'(cfg_vl_i) - 1)) begin
        sel_access = 1'b0;
      end
    end else if (ef_family == F_GATHER) begin
      if (rd2 >= 64'(vlmax)) begin
        sel_access = 1'b0;
      end
    end

`ifdef MOSAIC_VEC_ALU_MUTANT_MASKED_ACCESS
    // NEGATIVE CONTROL: an element the mask disables still issues its source
    // access, so an address it should never have formed can be presented.
    if (!ef_mask) begin
      sel_access = 1'b1;
    end
`endif

    // An access whose element index leaves the group is a fault the case can
    // observe; the shipping build never produces one.
    sel_trap = sel_access && (rd2 >= 64'(vlmax));

    if (sel_illegal) begin
      sel_access = 1'b0;
      sel_write  = 1'b0;
      sel_trap   = 1'b0;
    end else if (is_red) begin
      sel_write = 1'b0;     // the engine writes the scalar result itself
    end else begin
      sel_write = wr | acc;
    end
  end
  // --------------------------------------------------------- lane read-outs
  assign e_result_o  = sel_result;
  assign e_rd2_o     = sel_rd2;
  assign e_pfx_o     = sel_pfx & e_valid_i;
  assign e_mres_o    = sel_mres & e_valid_i;
  assign e_sat_o     = sel_sat & e_valid_i;
  assign e_illegal_o = sel_illegal & e_valid_i;
  assign e_trap_o    = sel_trap & e_valid_i;
  assign e_access_o  = sel_access & e_valid_i;
  assign e_write_o   = sel_write & e_valid_i;

  // ---------------------------------------------------- widths and kind
  logic [2:0] src1_sew;
  logic [3:0] src1_lmul;
  logic [2:0] src2_sew;
  logic [3:0] src2_lmul;
  logic [2:0] dst_sew;
  logic [3:0] dst_lmul;
  logic [1:0] dst_kind;

  always_comb begin
    src1_sew  = sew_l;
    src1_lmul = 4'(lmul);
    src2_sew  = sew_l;
    src2_lmul = 4'(lmul);
    dst_sew   = sew_l;
    dst_lmul  = 4'(lmul);
    dst_kind  = DST_ELEM;

    if (is_mask_family(op_f_q)) begin
      dst_kind = DST_MASK;
      dst_sew  = 3'd3;     // a mask register is SEW=8, LMUL=1
      dst_lmul = 4'd0;
    end
    if ((op_f_q == F_MASKLOG) || (op_f_q == F_MASKPFX)) begin
      src2_sew  = 3'd3;
      src2_lmul = 4'd0;
    end
    if (op_f_q == F_MASKLOG) begin
      src1_sew  = 3'd3;
      src1_lmul = 4'd0;
    end
    if (op_f_q == F_COMPRESS) begin
      src1_sew  = 3'd3;
      src1_lmul = 4'd0;
    end
    if ((op_f_q == F_NARROW) ||
        ((op_f_q == F_WIDE) && (op_op_q >= 4'd5) && (op_op_q <= 4'd8))) begin
      src2_sew  = 3'(sew_l + 3'd1);
      src2_lmul = 4'(lmul + 4'sd1);
    end
`ifdef MOSAIC_VEC_ALU_MUTANT_WIDE_SOURCE_EEW_NARROW
    if ((op_f_q == F_WIDE) && (op_op_q >= 4'd5) && (op_op_q <= 4'd8)) begin
      src2_sew = sew_l;
      src2_lmul = 4'(lmul);
    end
`endif
    if ((op_f_q == F_WIDE) || (op_f_q == F_MULW) || (op_f_q == F_REDWIDE)) begin
      dst_sew  = 3'(sew_l + 3'd1);
      dst_lmul = 4'(lmul + 4'sd1);
    end
    if (is_red) begin
      // Reduction vs1[0] and vd[0] name single registers, independent of LMUL.
      src1_sew = is_redwide ? 3'(sew_l + 3'd1) : sew_l;
      src1_lmul = 4'd0;
      dst_lmul = 4'd0;
      dst_kind = DST_SCALAR;
    end
  end

  // --------------------------------------------------- per-element decisions
  logic             mask_read_needed;
  logic             need_vs1_read;
  logic [4:0]       mask_base;
  logic [IDX_W-1:0] src1_elem;
  logic [63:0]      ones_val;

  always_comb begin
    mask_read_needed = 1'b0;
    mask_base        = 5'd0;
    need_vs1_read    = 1'b0;
`ifdef MOSAIC_VEC_ALU_MUTANT_AGNOSTIC_SOURCE_WIDTH
    ones_val         = mask64_of(vsew_2b);
`else
    ones_val         = width_mask64_sew_l(dst_sew);
`endif

    if (is_compress) begin
      // the vcompress mask is the vs1 vector register
      mask_read_needed = (cur_q < cfg_vl_i);
      mask_base        = op_vs1_q;
    end else if (masken_q && (cur_q < cfg_vl_i) &&
                 (cur_q >= {1'b0, cfg_vstart_i})) begin
      mask_read_needed = 1'b1;
      mask_base        = 5'd0;
    end

    if ((op_form_q == FORM_VV) &&
        ((op_f_q == F_ADDSUB) || (op_f_q == F_WIDE) || (op_f_q == F_MUL) ||
         (op_f_q == F_MULW) || (op_f_q == F_SHIFT) || (op_f_q == F_NARROW) ||
         (op_f_q == F_LOGIC) || (op_f_q == F_MINMAX) || (op_f_q == F_CMP) ||
         (op_f_q == F_SAT) || (op_f_q == F_GATHER))) begin
      need_vs1_read = 1'b1;
    end
    if (op_f_q == F_MASKLOG) begin
      need_vs1_read = 1'b1;
    end
    if ((op_f_q == F_SHIFT) && (op_op_q >= 4'd5)) begin
      need_vs1_read = 1'b0;
    end

    // a mask-register source is read at the SEW=8 element holding the bit
    src1_elem = (op_f_q == F_MASKLOG) ? IDX_W'(cur_q >> 3) : cur_q[IDX_W-1:0];
  end

  // -------------------------------------------------- request / data outputs
  logic             rd_valid_c;
  logic [4:0]       rd_base_c;
  logic [IDX_W-1:0] rd_elem_c;
  logic [2:0]       rd_sew_c;
  logic [3:0]       rd_lmul_c;
  logic [15:0]      rd_tag_c;
  logic             wr_valid_c;
  logic [4:0]       wr_base_c;
  logic [IDX_W-1:0] wr_elem_c;
  logic [2:0]       wr_sew_c;
  logic [3:0]       wr_lmul_c;
  logic [63:0]      wr_data_c;
  logic             trace_c;
  logic [VL_W-1:0]  trace_elem_c;
  logic [7:0]       byte_new;

  always_comb begin
    logic in_flight;

    rd_valid_c = 1'b0;
    rd_base_c  = 5'd0;
    rd_elem_c  = '0;
    rd_sew_c   = src2_sew;
    rd_lmul_c  = src2_lmul;
    rd_tag_c   = TAG_SRC2;
    wr_valid_c = 1'b0;
    wr_base_c  = op_vd_q;
    wr_elem_c  = '0;
    wr_sew_c   = dst_sew;
    wr_lmul_c  = dst_lmul;
    wr_data_c  = dwdata_q;
    trace_c    = 1'b0;
    trace_elem_c = '0;

    in_flight = vrf_rd_rsp_valid_i;   // re-issue only while a response is absent

    if (state_q == S_ELEM) begin
      if ((step_q == E_MASK) || (step_q == E_MASKW)) begin
        if (mask_read_needed && ((step_q == E_MASK) || !in_flight)) begin
          rd_valid_c = 1'b1;
          rd_base_c  = mask_base;
          rd_elem_c  = IDX_W'(cur_q >> 3);
          rd_sew_c   = 3'd3;
          rd_lmul_c  = 4'd0;
          rd_tag_c   = TAG_MASK;
        end
      end else if ((step_q == E_VS1) || (step_q == E_VS1W)) begin
        if ((redinit_q || need_vs1_read) && ((step_q == E_VS1) || !in_flight)) begin
          rd_valid_c = 1'b1;
          rd_base_c  = op_vs1_q;
          rd_elem_c  = redinit_q ? '0 : src1_elem;
          rd_sew_c   = src1_sew;
          rd_lmul_c  = src1_lmul;
          rd_tag_c   = TAG_SRC1;
        end
      end else if ((step_q == E_VS2OUT) || (step_q == E_VS2W)) begin
        if (sel_access && ((step_q == E_VS2OUT) || !in_flight)) begin
          rd_valid_c = 1'b1;
          rd_base_c  = op_vs2_q;
          rd_elem_c  = sel_rd2[IDX_W-1:0];
          rd_sew_c   = src2_sew;
          rd_lmul_c  = src2_lmul;
          rd_tag_c   = TAG_SRC2;
        end
        if ((step_q == E_VS2OUT) && sel_access) begin
          trace_c      = 1'b1;
          trace_elem_c = sel_rd2;
        end
      end else if ((step_q == E_DSTRD) || (step_q == E_DSTRDW)) begin
        if ((step_q == E_DSTRD) || !in_flight) begin
          rd_valid_c = 1'b1;
          rd_base_c  = op_vd_q;
          rd_elem_c  = IDX_W'(cur_q >> 3);
          rd_sew_c   = 3'd3;
          rd_lmul_c  = 4'd0;
          rd_tag_c   = TAG_DST;
        end
      end

      if (step_q == E_WR) begin
        wr_valid_c = 1'b1;
        if (fill_q) begin
          wr_elem_c = cur_q[IDX_W-1:0];
          wr_data_c = ones_val;
        end else if (redfin_q) begin
          wr_elem_c = '0;
          wr_data_c = acc_q;
        end else if (is_compress) begin
          wr_elem_c = count_q[IDX_W-1:0];
          wr_data_c = dwdata_q;
        end else begin
          wr_elem_c = (dst_kind == DST_MASK) ? IDX_W'(cur_q >> 3) : cur_q[IDX_W-1:0];
          wr_data_c = dwdata_q;
        end
      end
    end

    // byte_new is only meaningful for a mask destination
    byte_new = dbyte_q;
    byte_new[cur_q[2:0]] = mres_q;
  end

  // --------------------------------------------------------------- outputs
  assign vrf_rd_valid_o = rd_valid_c;
  assign vrf_rd_base_o  = rd_base_c;
  assign vrf_rd_elem_o  = rd_elem_c;
  assign vrf_rd_sew_o   = rd_sew_c;
  assign vrf_rd_lmul_o  = rd_lmul_c;
  assign vrf_rd_tag_o   = rd_tag_c;
  assign vrf_wr_valid_o = wr_valid_c && wv_write_allowed_i;
  assign vrf_wr_base_o  = wr_base_c;
  assign vrf_wr_elem_o  = wr_elem_c;
  assign vrf_wr_sew_o   = wr_sew_c;
  assign vrf_wr_lmul_o  = wr_lmul_c;
  assign vrf_wr_data_o  = wr_data_c;

  assign exec_busy_o        = busy_r;
  assign exec_done_o        = done_r;
  assign exec_illegal_o     = illegal_r;
  assign exec_trap_o        = trap_r;
  assign exec_trap_elem_o   = trap_elem_r;
  assign exec_sat_o         = sat_r;
  assign exec_elems_o       = elems_r;
  assign exec_cur_o         = cur_q;
  assign exec_acc_o         = acc_q;
  assign exec_trace_valid_o = trace_c;
  assign exec_trace_elem_o  = trace_elem_c;
  assign exec_src_rd_ctr_o  = srccnt_r;
  // No operand read remains in WR/NEXT. Holding WR cannot hide a read.
  assign wv_read_done_o = (state_q == S_DONE) ||
      ((state_q == S_ELEM) && ((step_q == E_WR) || (step_q == E_NEXT)));
  assign wv_comp_valid_o = (state_q == S_ELEM) && (step_q == E_NEXT) && packet_q;
  assign wv_comp_index_o = packet_index_q;
  assign wv_comp_data_o = is_red ? acc_q : dwdata_q;

  // ---------------------------------------------------------------- FSM
  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      state_q     <= S_IDLE;
      step_q      <= E_MASK;
      op_f_q      <= 5'd0;
      op_op_q     <= 4'd0;
      op_form_q   <= 2'd0;
      op_vd_q     <= 5'd0;
      op_vs1_q    <= 5'd0;
      op_vs2_q    <= 5'd0;
      op_scalar_q <= 64'd0;
      op_vxrm_q   <= 2'd0;
      masken_q    <= 1'b0;
      wv_single_q <= 1'b0;
      wv_elem_q <= '0;
      packet_q <= 1'b0;
      packet_index_q <= '0;
      a_q         <= 64'd0;
      b_q         <= 64'd0;
      dbyte_q     <= 8'd0;
      dwdata_q    <= 64'd0;
      mbit_q      <= 1'b0;
      mres_q      <= 1'b0;
      acc_q       <= 64'd0;
      pfx_q       <= 1'b0;
      cur_q       <= '0;
      count_q     <= '0;
      dst_n_q     <= '0;
      rcount_q    <= '0;
      redup_q     <= 1'b1;
      redinit_q   <= 1'b0;
      redfin_q    <= 1'b0;
      fill_q      <= 1'b0;
      mul_csa_s_q <= 128'd0;
      mul_csa_c_q <= 128'd0;
      busy_r      <= 1'b0;
      done_r      <= 1'b0;
      illegal_r   <= 1'b0;
      trap_r      <= 1'b0;
      trap_elem_r <= '0;
      sat_r       <= 1'b0;
      elems_r     <= '0;
      srccnt_r    <= 32'd0;
    end else begin
      done_r <= 1'b0;
      // Only a genuinely accepted source packet creates completion progress.
      // Masked/tail/prestart no-access elements never fabricate a bitmap bit.
      if (trace_c && vrf_rd_gnt_i && (trace_elem_c < cfg_vl_i)) begin
        packet_q <= 1'b1;
        packet_index_q <= trace_elem_c[IDX_W-1:0];
      end

      // ---- response capture -------------------------------------------
      if (vrf_rd_rsp_valid_i) begin
        case (vrf_rd_rsp_tag_i)
          TAG_MASK: mbit_q  <= vrf_rd_rsp_data_i[{3'b000, cur_q[2:0]}];
          TAG_SRC1: a_q     <= vrf_rd_rsp_data_i;
          TAG_SRC2: b_q     <= vrf_rd_rsp_data_i;
          TAG_DST:  dbyte_q <= vrf_rd_rsp_data_i[7:0];
          default:  b_q     <= vrf_rd_rsp_data_i;
        endcase
      end

      // ---- source-read accounting --------------------------------------
      if ((state_q == S_ELEM) && (step_q == E_VS2OUT) && sel_access && rd_valid_c) begin
        srccnt_r <= srccnt_r + 32'd1;
      end

      case (state_q)
        S_IDLE: begin
          busy_r <= 1'b0;
          if (exec_valid_i) begin
            busy_r      <= 1'b1;
            state_q     <= S_SETUP;
            step_q      <= E_MASK;
            op_f_q      <= exec_family_i;
            op_op_q     <= exec_op_i;
            op_form_q   <= exec_form_i;
            op_vd_q     <= exec_vd_i;
            op_vs1_q    <= exec_vs1_i;
            op_vs2_q    <= exec_vs2_i;
            op_scalar_q <= exec_scalar_i;
            op_vxrm_q   <= cfg_vxrm_i;
            masken_q    <= exec_mask_en_i;
            wv_single_q <= wv_single_i;
            wv_elem_q <= wv_elem_i;
            packet_q <= 1'b0;
            illegal_r   <= 1'b0;
            trap_r      <= 1'b0;
            trap_elem_r <= '0;
            sat_r       <= 1'b0;
            elems_r     <= '0;
            srccnt_r    <= 32'd0;
            acc_q       <= 64'd0;
            pfx_q       <= 1'b0;
            count_q     <= '0;
            redinit_q   <= 1'b0;
            redfin_q    <= 1'b0;
            fill_q      <= 1'b0;
            mbit_q      <= 1'b1;
          end
        end

        S_SETUP: begin
          if ((int'(op_f_q) >= NFAM) || (!caps_i[op_f_q]) ||
              ((op_f_q == F_WIDE) &&
               ((op_op_q > 4'd8) || ((op_op_q >= 4'd5) && (op_form_q >= FORM_VI)))) ||
              (((op_f_q == F_NARROW) || (op_f_q == F_WIDE) || (op_f_q == F_MULW) ||
                (op_f_q == F_REDWIDE)) &&
               !(MutZvbbWideOk && (op_f_q == F_WIDE) && (op_op_q == 4'd4)) &&
               ((sew > int'(ELEN_HALF)) || ((int'(lmul) + 1) > 3)))) begin
            illegal_r <= 1'b1;
            state_q   <= S_DONE;
          end else if (maskpfx_vstart_illegal) begin
            illegal_r <= 1'b1;
            state_q   <= S_DONE;
          end else if (is_red) begin
            redup_q <= 1'b1;
`ifdef MOSAIC_VEC_ALU_MUTANT_REDUCE_ORDER
            redup_q <= 1'b0;
`endif
            redinit_q <= 1'b1;
            redfin_q  <= 1'b0;
            fill_q    <= 1'b0;
            count_q   <= '0;
            cur_q     <= '0;
            state_q   <= S_ELEM;
            step_q    <= E_VS1;
          end else begin
            redinit_q <= 1'b0;
            redfin_q  <= 1'b0;
            fill_q    <= 1'b0;
            cur_q     <= wv_single_q ? wv_elem_q : '0;
            count_q   <= '0;
            if (vlmax_log >= 0) begin
              dst_n_q <= VL_W'(vlmax);
            end else begin
              dst_n_q <= '0;
            end
            state_q <= S_ELEM;
            step_q  <= E_MASK;
          end
        end

        S_ELEM: begin
          case (step_q)
            E_MASK: begin
              if (is_red) begin
                if (rcount_q == '0) begin
                  state_q <= S_FINAL;
                end else if (mask_read_needed) begin
                  if (vrf_rd_gnt_i) begin
                    step_q <= E_MASKW;
                  end
                end else begin
                  mbit_q <= 1'b1;
                  step_q <= E_PLAN;
                end
              end else if (is_compress) begin
                if (cur_q >= cfg_vl_i) begin
                  state_q <= S_FINAL;
                end else if (vrf_rd_gnt_i) begin
                  step_q <= E_MASKW;
                end
              end else begin
                if (cur_q >= dst_n_q) begin
                  state_q <= S_FINAL;
                end else if (cur_q >= cfg_vl_i) begin
                  if (vta) begin
                    step_q <= E_EXEC;      // tail-agnostic: write ones
                  end else begin
                    state_q <= S_DONE;     // tail undisturbed: nothing left
                  end
                end else if (cur_q < {1'b0, cfg_vstart_i}) begin
                  step_q <= E_NEXT;        // below vstart: unchanged
                end else if (masken_q) begin
                  if (vrf_rd_gnt_i) begin
                    step_q <= E_MASKW;
                  end
                end else begin
                  mbit_q <= 1'b1;
                  step_q <= E_PLAN;
                end
              end
            end

            E_MASKW: begin
              if (vrf_rd_rsp_valid_i) begin
                step_q <= E_PLAN;
              end
            end

            E_PLAN: begin
              if (is_compress) begin
                // an element the vcompress mask clears is skipped entirely
                if (mbit_q) begin
                  step_q <= E_VS1;
                end else begin
                  step_q <= E_NEXT;
                end
              end else if (is_red) begin
                if (mbit_q) begin
                  step_q <= E_VS1;
                end else begin
                  step_q <= E_NEXT;        // masked-off: skipped, not folded
                end
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKED_ACCESS
              end else begin
                // NEGATIVE CONTROL: masked-off elements take the access path.
                step_q <= E_VS1;
`else
              end else if (mbit_q) begin
                step_q <= E_VS1;
`ifdef MOSAIC_VEC_ALU_MUTANT_MASKPFX_SEARCH_ALL
              end else if (op_f_q == F_MASKPFX) begin
                // NEGATIVE CONTROL: the search is over all elements, so a
                // masked-off element of a mask-prefix instruction takes the
                // access path and its own source bit enters the running prefix.
                step_q <= E_VS1;
`endif
              end else begin
                // masked off: policy write only, no source access
                step_q <= E_EXEC;
`endif
              end
            end

            E_VS1: begin
              if (redinit_q || need_vs1_read) begin
                if (vrf_rd_gnt_i) begin
                  step_q <= E_VS1W;
                end
              end else begin
                step_q <= E_VS2OUT;
              end
            end

            E_VS1W: begin
              if (vrf_rd_rsp_valid_i) begin
                if (redinit_q) begin
                  acc_q <= vrf_rd_rsp_data_i &
                      (is_redwide ? mask64_wide_of(vsew_2b) : mask64_of(vsew_2b));
                  redinit_q <= 1'b0;
                  rcount_q  <= cfg_vl_i - {1'b0, cfg_vstart_i};
                  if (redup_q) begin
                    cur_q <= {1'b0, cfg_vstart_i};
                  end else begin
                    cur_q <= cfg_vl_i - VL_W'(1);
                  end
                  step_q <= E_MASK;
                end else begin
                  step_q <= E_VS2OUT;
                end
              end
            end

            E_VS2OUT: begin
              if (sel_access) begin
                if (vrf_rd_gnt_i) begin
                  step_q <= E_VS2W;
                end
              end else begin
                step_q <= E_EXEC;
              end
            end

            E_VS2W: begin
              if (vrf_rd_rsp_valid_i) begin
`ifdef MOSAIC_VEC_ALU_MUTANT_DIEL_ZERO_BUBBLE
                if ((op_f_q == F_ADDSUB) && (op_op_q == 4'd0) &&
                    (vrf_rd_rsp_data_i == 64'd0)) begin
                  step_q <= E_DIEL_BUBBLE;
                end else if ((op_f_q == F_MUL) || (op_f_q == F_MULW)) begin
                  step_q <= E_MUL1;
                end else begin
                  step_q <= E_EXEC;
                end
`else
                if ((op_f_q == F_MUL) || (op_f_q == F_MULW)) begin
                  step_q <= E_MUL1;
                end else begin
                  step_q <= E_EXEC;
                end
`endif
              end
            end

            E_MUL1: begin
              // Fixed 1-cycle registered Radix-4 Booth CSA128 pipeline cut
              // (strictly data-independent / DIEL-safe).
              mul_csa_s_q <= mul_csa_sum_c;
              mul_csa_c_q <= mul_csa_car_c;
              step_q      <= E_EXEC;
            end

`ifdef MOSAIC_VEC_ALU_MUTANT_DIEL_ZERO_BUBBLE
            E_DIEL_BUBBLE: begin
              // No request is outstanding here: the source response was
              // captured normally on entry. Resume with the same operands.
              step_q <= E_EXEC;
            end
`endif

            E_EXEC: begin
              if (sel_active) begin
                pfx_q <= sel_pfx;
              end
              mres_q <= sel_mres;
              sat_r <= sat_r | (sel_active ? sel_sat : 1'b0);
              if (is_red) begin
                acc_q    <= sel_result;
                step_q   <= E_NEXT;
              end else if (is_compress) begin
                dwdata_q <= sel_result;
                step_q   <= E_WR;
              end else if (!sel_write) begin
                step_q <= E_NEXT;
              end else if (dst_kind == DST_MASK) begin
                step_q <= E_DSTRD;
              end else begin
                dwdata_q <= sel_result;
                step_q   <= E_WR;
              end
            end

            E_DSTRD: begin
              if (vrf_rd_gnt_i) begin
                step_q <= E_DSTRDW;
              end
            end

            E_DSTRDW: begin
              if (vrf_rd_rsp_valid_i) begin
`ifdef MOSAIC_VEC_ALU_MUTANT_DIEL_OLD_DST_BUBBLE
                if (((op_f_q == F_CMP) || (op_f_q == F_MASKLOG)) &&
                    !vrf_rd_rsp_data_i[0]) begin
                  step_q <= E_DIEL_OLD_DST_BUBBLE;
                end else begin
                  step_q <= E_DSTEXEC;
                end
`else
                step_q <= E_DSTEXEC;
`endif
              end
            end

`ifdef MOSAIC_VEC_ALU_MUTANT_DIEL_OLD_DST_BUBBLE
            E_DIEL_OLD_DST_BUBBLE: begin
              // The RMW response was consumed on entry; no new request or
              // response is introduced. Merge the same captured old byte.
              step_q <= E_DSTEXEC;
            end
`endif

            E_DSTEXEC: begin
              dwdata_q <= {56'd0, byte_new};
              step_q   <= E_WR;
            end

            E_WR: begin
              if (vrf_wr_gnt_i && wv_write_allowed_i) begin
                elems_r <= elems_r + VL_W'(1);
                if (redfin_q) begin
                  state_q <= S_DONE;
                end else if (fill_q) begin
                  if ((cur_q + VL_W'(1)) >= dst_n_q) begin
                    state_q <= S_DONE;
                  end else begin
                    cur_q  <= cur_q + VL_W'(1);
                    step_q <= E_WR;
                  end
                end else begin
                  step_q <= E_NEXT;
                end
              end
            end

            E_NEXT: begin
              if (!packet_q || wv_comp_ready_i) begin
              packet_q <= 1'b0;
              if (wv_single_q) begin
                state_q <= S_DONE;
              end else if (is_compress) begin
                if (mbit_q) begin
                  count_q <= count_q + VL_W'(1);
                end
                if ((cur_q + VL_W'(1)) >= cfg_vl_i) begin
                  state_q <= S_FINAL;
                end else begin
                  cur_q  <= cur_q + VL_W'(1);
                  step_q <= E_MASK;
                end
              end else if (is_red) begin
                if (rcount_q <= VL_W'(1)) begin
                  rcount_q <= '0;
                  state_q  <= S_FINAL;
                end else begin
                  rcount_q <= rcount_q - VL_W'(1);
                  if (redup_q) begin
                    cur_q <= cur_q + VL_W'(1);
                  end else begin
                    cur_q <= cur_q - VL_W'(1);
                  end
                  step_q <= E_MASK;
                end
              end else begin
                if ((cur_q + VL_W'(1)) >= dst_n_q) begin
                  state_q <= S_FINAL;
                end else begin
                  cur_q  <= cur_q + VL_W'(1);
                  step_q <= E_MASK;
                end
              end
              end
            end

            default: state_q <= S_FINAL;
          endcase
        end

        S_FINAL: begin
          // The scalar write of a reduction, and the tail fill of a compress,
          // are issued by the element engine, so the state returns to S_ELEM
          // with the write step selected.
          if (is_red) begin
            redfin_q <= 1'b1;
            step_q   <= E_WR;
            state_q  <= S_ELEM;
          end else if (is_compress && vta && (count_q < dst_n_q)) begin
            fill_q  <= 1'b1;
            cur_q   <= count_q;
            step_q  <= E_WR;
            state_q <= S_ELEM;
          end else begin
            state_q <= S_DONE;
          end
        end

        S_DONE: begin
          done_r  <= 1'b1;
          busy_r  <= 1'b0;
          state_q <= S_IDLE;
        end

        default: state_q <= S_IDLE;
      endcase
    end
  end

endmodule : mosaic_vec_alu

`resetall
`default_nettype wire
