// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v4.0 -- Unified Vector/FP Physical Register File
// (`rtl/core/mosaic_uvrf.sv`)
// ============================================================================
// Parameterized physical storage (`ENTRIES = 96`, `UVRF_W = 128` default for
// `W4_STD_PROD`, `256` for `W4_DESKTOP`) paired with a 64-entry architectural
// rename table (`uv_rat[0..63]`), free-list, `O(1)` branch checkpoints
// (`NUM_BR_CKPT = 8`), dual-mode FP/VEC routing, extended-integer mirror port
// (`e0..e7 <-> f0..f7`), and 2-bit per-uop upper-bit writeback policies.
//
// Architecture Highlights:
//   1. 2-Bank Synchronous Physical Storage (`ENTRIES/2 x UVRF_W` per bank,
//      even/odd tag bank interleaving -> `48 x UVRF_W` per bank at default 96):
//      - 1-entry per-bank write-coalescing/defer buffer (`wbuf`) upgrades
//        single-port 1RW SRAM banks to conflict-free 1R1W R+W concurrency
//        with full incoming-write and `wbuf` write-to-read forwarding bypass,
//        same-row read broadcast, and reset-clean `data_valid_q` zero-masking.
//      - `USE_ICS55_HARD_SRAM = 1'b1` instantiates verified official
//        `ics55_ecos_sram_64x128_m4` macros (`UVRF_W/128` slices per bank:
//        2 macros @ 128b, 4 macros @ 256b) with 100% cycle-exact, bit-exact
//        parity against `USE_ICS55_HARD_SRAM = 1'b0`.
//   2. 64-Entry Dual-Mode Rename (`uv_rat[0..63]`):
//      - Up to `LANES = 4` allocations/cycle and `COMMIT_LANES = 4` commits/
//        cycle with oldest-first intra-group RAW/WAW bypass, atomic free-tag
//        group preflight, `O(1)` branch checkpoint save/restore via per-ckpt
//        younger-tag masks (zero leaks across intervening older commits), and
//        full-flush committed-map recovery.
//      - `overlay_fp_vec_i == 1'b0` (Native Mode):
//          * `is_vec == 0` -> `uv_rat[0..31]`  (`f0..f31`), `fs_dirty_o`
//          * `is_vec == 1` -> `uv_rat[32..63]` (`v0..v31`), `vs_dirty_o`
//          * `fN` and `vN` are 100% independent.
//      - `overlay_fp_vec_i == 1'b1` (Unified Guest Mode):
//          * Both `is_vec == 0` (`is_ext_mirror == 0`) AND `is_vec == 1` route
//            to `uv_rat[32..63]` (`v0..v31`), asserting `vs_dirty_o` on commit.
//          * `is_ext_mirror == 1` (`arch[2:0]`) routes to `uv_rat[0..7]`
//            (`f0..f7`, low 64 bits), asserting `fs_dirty_o` on commit so
//            upstream OS context switch preserves `e0..e7` via standard
//            `f0..f7` save/restore with zero kernel modifications.
//   3. 2-Bit Per-Uop Upper-Bit Writeback Policy (`uv_upper_mode[1:0]`):
//      - `2'b00` (`UP_RV_NANBOX`)  : 32b scalar sets `[63:32]=32'hFFFF_FFFF`,
//                                    `[UVRF_W-1:64]=0`; 64b zeroes `[UVRF_W-1:64]`;
//                                    vector writes full `UVRF_W`.
//      - `2'b01` (`UP_ZERO_UPPER`) : zeroes all bits above active width
//                                    (`32b`/`64b`/`128b`) up to `UVRF_W-1`.
//      - `2'b10` (`UP_KEEP_128`)   : merges new low `32b`/`64b`/`128b` with
//                                    preserved upper bits from `old_ptag`
//                                    (either external `wb*_old_data_i` or
//                                    automatic 1-cycle internal RMW pre-read).
//
// Strictly R01-clean (zero external ISA identifiers), zero `$dlatch/$div/$mod`,
// lint-clean under -Wall, slang --std 1800-2017 -Werror, and Yosys.
//
// Active negative-control mutants (NEVER defined in shipping builds):
//   - MOSAIC_UVRF_MUTANT_ALIAS_NATIVE_FV  : aliases native scalar FP onto v-regs
//   - MOSAIC_UVRF_MUTANT_CLOBBER_KEEP128  : zeroes upper bits under UP_KEEP_128
//   - MOSAIC_UVRF_MUTANT_SKIP_CKPT_RESTORE: skips RAT/free-list ckpt restore
// ============================================================================

`ifndef MOSAIC_UVRF_SV_
`define MOSAIC_UVRF_SV_

`resetall
`default_nettype none

module mosaic_uvrf #(
    parameter int unsigned ENTRIES             = 96,
    parameter int unsigned UVRF_W              = 128,
    parameter int unsigned LANES               = 4,
    parameter int unsigned COMMIT_LANES        = 4,
    parameter int unsigned NUM_BR_CKPT         = 8,
    parameter int unsigned ARCH_HALF           = 32,
    parameter bit          USE_ICS55_HARD_SRAM = 1'b0,
    localparam int unsigned ARCH_REGS          = 2 * ARCH_HALF,
    localparam int unsigned ARCH_W             = (ARCH_HALF <= 1) ? 1 : $clog2(ARCH_HALF),
    localparam int unsigned UV_IDX_W           = (ARCH_REGS <= 1) ? 1 : $clog2(ARCH_REGS),
    localparam int unsigned TAG_W              = (ENTRIES <= 1) ? 1 : $clog2(ENTRIES),
    localparam int unsigned BANK_DEPTH         = ENTRIES / 2,
    localparam int unsigned ROW_W              = (BANK_DEPTH <= 1) ? 1 : $clog2(BANK_DEPTH),
    localparam int unsigned CKPT_ID_W          = (NUM_BR_CKPT <= 1) ? 1 : $clog2(NUM_BR_CKPT),
    localparam int unsigned LANE_W             = (LANES <= 1) ? 1 : $clog2(LANES),
    localparam int unsigned FCNT_W             = $clog2(ENTRIES + 1)
) (
    input  logic                                clk_i,
    input  logic                                rst_n_i,

    // Dual-mode selector: 0 = Native independent FP/VEC, 1 = Unified Guest Mode
    input  logic                                overlay_fp_vec_i,

    // --------------------------------------------------------- Rename & Lookup
    input  logic [LANES-1:0]                    alloc_req_i,
    input  logic [LANES-1:0][ARCH_W-1:0]        alloc_arch_i,
    input  logic [LANES-1:0]                    alloc_is_vec_i,
    input  logic [LANES-1:0]                    alloc_is_ext_mirror_i = '0,
    input  logic [LANES-1:0][1:0]               alloc_upper_mode_i    = '0,
    output logic                                alloc_ready_o,
    output logic [LANES-1:0]                    alloc_accepted_o,
    output logic [LANES-1:0][TAG_W-1:0]         alloc_new_ptag_o,
    output logic [LANES-1:0][TAG_W-1:0]         alloc_old_ptag_o,
    output logic [LANES-1:0]                    alloc_needs_old_o,
    output logic [LANES-1:0][UV_IDX_W-1:0]      alloc_uv_idx_o,

    input  logic [3*LANES-1:0][ARCH_W-1:0]      rs_arch_i             = '0,
    input  logic [3*LANES-1:0]                  rs_is_vec_i           = '0,
    input  logic [3*LANES-1:0]                  rs_is_ext_mirror_i    = '0,
    output logic [3*LANES-1:0][TAG_W-1:0]       rs_ptag_o,
    output logic [3*LANES-1:0]                  rs_ready_o,
    output logic [3*LANES-1:0]                  rs_bypass_o,

    // ----------------------------------------- O(1) Branch Checkpoints & Flush
    input  logic                                ckpt_save_i           = 1'b0,
    input  logic [CKPT_ID_W-1:0]                ckpt_save_id_i        = '0,
    input  logic                                ckpt_save_at_lane_en_i = 1'b0,
    input  logic [LANE_W-1:0]                   ckpt_save_lane_i      = '0,
    input  logic                                ckpt_restore_i        = 1'b0,
    input  logic [CKPT_ID_W-1:0]                ckpt_restore_id_i     = '0,
    input  logic [NUM_BR_CKPT-1:0]              ckpt_release_mask_i   = '0,
    input  logic                                flush_i               = 1'b0,

    // ----------------------------------------------- Multi-Lane Commit & Dirty
    input  logic [COMMIT_LANES-1:0]             commit_valid_i         = '0,
    input  logic [COMMIT_LANES-1:0][ARCH_W-1:0] commit_arch_i          = '0,
    input  logic [COMMIT_LANES-1:0]             commit_is_vec_i        = '0,
    input  logic [COMMIT_LANES-1:0]             commit_is_ext_mirror_i = '0,
    input  logic [COMMIT_LANES-1:0][TAG_W-1:0]  commit_ptag_i          = '0,
    output logic [COMMIT_LANES-1:0]             commit_accepted_o,
    output logic                                fs_dirty_o,
    output logic                                vs_dirty_o,

    // --------------------------------- Synchronous Physical Read Ports (0=FP, 1=V)
    input  logic                                rd0_valid_i           = 1'b0,
    input  logic [TAG_W-1:0]                    rd0_tag_i             = '0,
    output logic                                rd0_ready_o,
    output logic                                rd0_rsp_valid_o,
    output logic [UVRF_W-1:0]                   rd0_rsp_data_o,

    input  logic                                rd1_valid_i           = 1'b0,
    input  logic [TAG_W-1:0]                    rd1_tag_i             = '0,
    output logic                                rd1_ready_o,
    output logic                                rd1_rsp_valid_o,
    output logic [UVRF_W-1:0]                   rd1_rsp_data_o,

    // Direct architectural e0..e7 <-> f0..f7 mirror read port (overlay mode only)
    input  logic                                mirror_rd_valid_i     = 1'b0,
    input  logic [2:0]                          mirror_rd_idx_i       = 3'd0,
    output logic                                mirror_rd_ready_o,
    output logic                                mirror_rd_rsp_valid_o,
    output logic [63:0]                         mirror_rd_rsp_data_o,

    // --------------------------------- Physical Writeback Ports (0=FP, 1=V)
    input  logic                                wb0_valid_i           = 1'b0,
    input  logic [TAG_W-1:0]                    wb0_tag_i             = '0,
    input  logic [TAG_W-1:0]                    wb0_old_tag_i         = '0,
    input  logic [UVRF_W-1:0]                   wb0_data_i            = '0,
    input  logic [1:0]                          wb0_upper_mode_i      = 2'b00,
    input  logic [1:0]                          wb0_width_i           = 2'b01,
    input  logic                                wb0_old_data_valid_i  = 1'b0,
    input  logic [UVRF_W-1:0]                   wb0_old_data_i        = '0,
    output logic                                wb0_ready_o,

    input  logic                                wb1_valid_i           = 1'b0,
    input  logic [TAG_W-1:0]                    wb1_tag_i             = '0,
    input  logic [TAG_W-1:0]                    wb1_old_tag_i         = '0,
    input  logic [UVRF_W-1:0]                   wb1_data_i            = '0,
    input  logic [1:0]                          wb1_upper_mode_i      = 2'b00,
    input  logic [1:0]                          wb1_width_i           = 2'b11,
    input  logic                                wb1_old_data_valid_i  = 1'b0,
    input  logic [UVRF_W-1:0]                   wb1_old_data_i        = '0,
    output logic                                wb1_ready_o,

    // Direct architectural e0..e7 -> f0..f7 mirror write port (overlay mode only)
    input  logic                                mirror_wr_valid_i     = 1'b0,
    input  logic [2:0]                          mirror_wr_idx_i       = 3'd0,
    input  logic [63:0]                         mirror_wr_data_i      = 64'd0,
    input  logic                                mirror_wr_en_i        = 1'b0,
    output logic                                mirror_wr_ready_o,

    // --------------------------------------------------- Status & Observability
    output logic [ENTRIES-1:0]                  free_mask_o,
    output logic [FCNT_W-1:0]                   free_count_o,
    output logic [ENTRIES-1:0]                  prf_ready_mask_o,
    output logic [NUM_BR_CKPT-1:0]              ckpt_valid_o,
    output logic [ARCH_REGS-1:0][TAG_W-1:0]     spec_rat_o,
    output logic [ARCH_REGS-1:0][TAG_W-1:0]     cmt_rat_o
`ifdef FORMAL
    ,
    input  logic [TAG_W-1:0]                    f_watch_tag_i,
    output logic [UVRF_W-1:0]                   f_watch_sram_data_o,
    output logic [ENTRIES-1:0]                  f_cmt_owned_o,
    output logic [ENTRIES-1:0]                  f_data_valid_o,
    output logic                                f_rmw_pend_o,
    output logic [TAG_W-1:0]                    f_rmw_tag_o,
    output logic [1:0]                          f_wbuf_v_o,
    output logic [1:0][ROW_W-1:0]               f_wbuf_row_o,
    output logic [1:0][UVRF_W-1:0]              f_wbuf_data_o,
    output logic [NUM_BR_CKPT-1:0][ENTRIES-1:0] f_ckpt_younger_mask_o,
    output logic [NUM_BR_CKPT-1:0][NUM_BR_CKPT-1:0] f_ckpt_younger_ckpts_o,
    output logic [NUM_BR_CKPT-1:0][ARCH_REGS-1:0][TAG_W-1:0] f_ckpt_spec_rat_o,
    output logic                                f_do_restore_o,
    output logic                                f_alloc_fire_o,
    output logic [ENTRIES-1:0]                  f_ret_free_mask_o,
    output logic [1:0]                          f_bw_en_o,
    output logic [1:0][TAG_W-1:0]               f_bw_tag_o,
    output logic [1:0][UVRF_W-1:0]              f_bw_data_o
`endif
);

    // -------------------------------------------------------------------------
    // Upper-Bit Writeback Policy & Width Constants
    // -------------------------------------------------------------------------
    localparam logic [1:0] UP_RV_NANBOX  = 2'b00;
    localparam logic [1:0] UP_ZERO_UPPER = 2'b01;
    localparam logic [1:0] UP_KEEP_128   = 2'b10;

    localparam logic [1:0] W_32          = 2'b00;
    localparam logic [1:0] W_64          = 2'b01;
    localparam logic [1:0] W_128         = 2'b10;
    localparam logic [1:0] W_FULL        = 2'b11;

    localparam int unsigned SLICES       = UVRF_W / 128;

`ifdef MOSAIC_UVRF_MUTANT_ALIAS_NATIVE_FV
    localparam bit MUT_ALIAS_NATIVE_FV   = 1'b1;
`else
    localparam bit MUT_ALIAS_NATIVE_FV   = 1'b0;
`endif

`ifdef MOSAIC_UVRF_MUTANT_CLOBBER_KEEP128
    localparam bit MUT_CLOBBER_KEEP128   = 1'b1;
`else
    localparam bit MUT_CLOBBER_KEEP128   = 1'b0;
`endif

`ifdef MOSAIC_UVRF_MUTANT_SKIP_CKPT_RESTORE
    localparam bit MUT_SKIP_CKPT_RESTORE = 1'b1;
`else
    localparam bit MUT_SKIP_CKPT_RESTORE = 1'b0;
`endif

    // -------------------------------------------------------------------------
    // Elaboration Contract Guards
    // -------------------------------------------------------------------------
    generate
        if (((ENTRIES & 32'd1) != 0) || (ENTRIES < (ARCH_REGS + LANES))) begin : g_bad_entries
            mosaic_uvrf_contract_violation u_bad_entries ();
        end
        if ((UVRF_W < 128) || ((UVRF_W & 32'h7F) != 0)) begin : g_bad_width
            mosaic_uvrf_contract_violation u_bad_width ();
        end
        if ((ARCH_HALF < 8) || ((ARCH_HALF & (ARCH_HALF - 1)) != 0)) begin : g_bad_arch_half
            mosaic_uvrf_contract_violation u_bad_arch_half ();
        end
        if ((LANES < 1) || (LANES > 4) || (COMMIT_LANES < 1) || (COMMIT_LANES > 4)) begin : g_bad_lanes
            mosaic_uvrf_contract_violation u_bad_lanes ();
        end
        if (NUM_BR_CKPT < 1) begin : g_bad_ckpt
            mosaic_uvrf_contract_violation u_bad_ckpt ();
        end
        if (USE_ICS55_HARD_SRAM && (BANK_DEPTH > 64)) begin : g_bad_hard_sram_depth
            mosaic_uvrf_contract_violation u_bad_hard_sram_depth ();
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Pure Combinational Helpers (Zero $div/$mod)
    // -------------------------------------------------------------------------
    function automatic logic [UV_IDX_W-1:0] route_uv_idx(
        input logic              overlay_en,
        input logic              is_vec,
        input logic              is_ext_mirror,
        input logic [ARCH_W-1:0] arch_idx
    );
        begin
            if (overlay_en) begin
                if (is_ext_mirror) begin
                    // Persistent e0..e7 mirror -> uv_rat[0..7] (f0..f7)
                    route_uv_idx = {{(UV_IDX_W-3){1'b0}}, arch_idx[2:0]};
                end else begin
                    // Unified Guest Mode: both scalar FP and SIMD -> uv_rat[ARCH_HALF..2*ARCH_HALF-1]
                    route_uv_idx = {1'b1, arch_idx};
                end
            end else begin
                // Native Mode: scalar FP -> low half, vector -> high half
                if (MUT_ALIAS_NATIVE_FV) begin
                    route_uv_idx = {1'b1, arch_idx};
                end else begin
                    route_uv_idx = {is_vec, arch_idx};
                end
            end
        end
    endfunction

    function automatic logic [TAG_W:0] ffs_free(input logic [ENTRIES-1:0] mask_in);
        logic             found_v;
        logic [TAG_W-1:0] idx_v;
        begin
            found_v = 1'b0;
            idx_v   = '0;
            for (int unsigned p = 0; p < ENTRIES; p = p + 1) begin
                if (!found_v && mask_in[p]) begin
                    found_v = 1'b1;
                    idx_v   = TAG_W'(p);
                end
            end
            ffs_free = {found_v, idx_v};
        end
    endfunction

    function automatic logic tag_in_range(input logic [TAG_W-1:0] tag_in);
        begin
            tag_in_range = ({1'b0, tag_in} < (TAG_W + 1)'(ENTRIES));
        end
    endfunction

    function automatic logic [ROW_W-1:0] tag_row(input logic [TAG_W-1:0] tag_in);
        begin
            tag_row = ROW_W'(tag_in >> 1);
        end
    endfunction

    function automatic logic [TAG_W-1:0] make_tag(
        input logic [ROW_W-1:0] row_in,
        input logic             bank_in
    );
        begin
            make_tag = TAG_W'({row_in, bank_in});
        end
    endfunction

    function automatic logic [UVRF_W-1:0] format_uvrf_wdata(
        input logic [UVRF_W-1:0] wdata_in,
        input logic [UVRF_W-1:0] old_in,
        input logic [1:0]        upper_mode_in,
        input logic [1:0]        width_in
    );
        logic [UVRF_W-1:0] res_v;
        begin
            res_v = '0;
            case (upper_mode_in)
                UP_RV_NANBOX: begin
                    case (width_in)
                        W_32: begin
                            res_v[31:0]  = wdata_in[31:0];
                            res_v[63:32] = 32'hFFFF_FFFF;
                        end
                        W_64: begin
                            res_v[63:0]  = wdata_in[63:0];
                        end
                        W_128: begin
                            res_v[127:0] = wdata_in[127:0];
                        end
                        W_FULL: begin
                            res_v        = wdata_in;
                        end
                    endcase
                end
                UP_ZERO_UPPER: begin
                    case (width_in)
                        W_32:   res_v[31:0]  = wdata_in[31:0];
                        W_64:   res_v[63:0]  = wdata_in[63:0];
                        W_128:  res_v[127:0] = wdata_in[127:0];
                        W_FULL: res_v        = wdata_in;
                    endcase
                end
                UP_KEEP_128: begin
                    if (MUT_CLOBBER_KEEP128) begin
                        case (width_in)
                            W_32:   res_v[31:0]  = wdata_in[31:0];
                            W_64:   res_v[63:0]  = wdata_in[63:0];
                            W_128:  res_v[127:0] = wdata_in[127:0];
                            W_FULL: res_v        = wdata_in;
                        endcase
                    end else begin
                        case (width_in)
                            W_32: begin
                                res_v        = old_in;
                                res_v[31:0]  = wdata_in[31:0];
                            end
                            W_64: begin
                                res_v        = old_in;
                                res_v[63:0]  = wdata_in[63:0];
                            end
                            W_128: begin
                                res_v        = old_in;
                                res_v[127:0] = wdata_in[127:0];
                            end
                            W_FULL: begin
                                res_v        = wdata_in;
                            end
                        endcase
                    end
                end
                default: begin
                    case (width_in)
                        W_32:   res_v[31:0]  = wdata_in[31:0];
                        W_64:   res_v[63:0]  = wdata_in[63:0];
                        W_128:  res_v[127:0] = wdata_in[127:0];
                        W_FULL: res_v        = wdata_in;
                    endcase
                end
            endcase
            format_uvrf_wdata = res_v;
        end
    endfunction

    function automatic logic needs_internal_rmw(
        input logic       valid_in,
        input logic [1:0] upper_mode_in,
        input logic [1:0] width_in,
        input logic       old_data_valid_in
    );
        logic partial_w;
        begin
            partial_w = (width_in == W_32) || (width_in == W_64) ||
                        ((width_in == W_128) && (UVRF_W > 128));
            needs_internal_rmw = valid_in && (upper_mode_in == UP_KEEP_128) &&
                                 !old_data_valid_in && partial_w;
        end
    endfunction

    // -------------------------------------------------------------------------
    // Architectural State: RAT, Free-List, Checkpoints, Valid/Ready Masks
    // -------------------------------------------------------------------------
    logic [ARCH_REGS-1:0][TAG_W-1:0]       spec_rat_q;
    logic [ARCH_REGS-1:0][TAG_W-1:0]       cmt_rat_q;
    logic [ENTRIES-1:0]                    free_mask_q;
    logic [ENTRIES-1:0]                    cmt_owned_q;
    logic [ENTRIES-1:0]                    prf_ready_q;
    logic [ENTRIES-1:0]                    data_valid_q;

    logic [NUM_BR_CKPT-1:0]                ckpt_valid_q;
    logic [NUM_BR_CKPT-1:0][ARCH_REGS-1:0][TAG_W-1:0] ckpt_spec_rat_q;
    logic [NUM_BR_CKPT-1:0][ENTRIES-1:0]   ckpt_younger_mask_q;
    logic [NUM_BR_CKPT-1:0][NUM_BR_CKPT-1:0] ckpt_younger_ckpts_q;

    // 1-entry per-bank write-coalescing/defer buffer (`wbuf`)
    logic [1:0]                            wbuf_v_q;
    logic [1:0][ROW_W-1:0]                 wbuf_row_q;
    logic [1:0][UVRF_W-1:0]                wbuf_data_q;

    // 1-entry internal RMW stage for `UP_KEEP_128` without external old_data
    logic                                  rmw_pend_q;
    logic [TAG_W-1:0]                      rmw_tag_q;
    logic [UVRF_W-1:0]                     rmw_wdata_q;
    logic [1:0]                            rmw_width_q;
    logic                                  rmw_old_use_sram_q;
    logic                                  rmw_old_bank_q;
    logic [UVRF_W-1:0]                     rmw_old_byp_data_q;

    // 1-cycle synchronous read response pipeline registers
    logic                                  rd0_rsp_v_q;
    logic                                  rd0_rsp_use_sram_q;
    logic                                  rd0_rsp_bank_q;
    logic [UVRF_W-1:0]                     rd0_rsp_byp_q;

    logic                                  rd1_rsp_v_q;
    logic                                  rd1_rsp_use_sram_q;
    logic                                  rd1_rsp_bank_q;
    logic [UVRF_W-1:0]                     rd1_rsp_byp_q;

    logic                                  mirror_rsp_v_q;
    logic                                  mirror_rsp_use_sram_q;
    logic                                  mirror_rsp_bank_q;
    logic [63:0]                           mirror_rsp_byp_q;

    // Bank 1RW SRAM read outputs
    logic [1:0][UVRF_W-1:0]                sram_q_w;

    // -------------------------------------------------------------------------
    // Control Decode: Restore & Flush
    // -------------------------------------------------------------------------
    logic                                  do_restore_c;
    logic [ARCH_REGS-1:0][TAG_W-1:0]       restore_rat_c;
    logic [ENTRIES-1:0]                    restore_ytags_c;
    logic [NUM_BR_CKPT-1:0]                restore_yckpts_c;
    logic                                  alloc_blocked_c;

    always_comb begin : comb_restore_decode
        do_restore_c     = 1'b0;
        restore_rat_c    = spec_rat_q;
        restore_ytags_c  = '0;
        restore_yckpts_c = '0;
        for (int unsigned c = 0; c < NUM_BR_CKPT; c = c + 1) begin
            if (!flush_i && ckpt_restore_i && ckpt_valid_q[c] &&
                (ckpt_restore_id_i == CKPT_ID_W'(c))) begin
                do_restore_c     = 1'b1;
                restore_rat_c    = ckpt_spec_rat_q[c];
                restore_ytags_c  = ckpt_younger_mask_q[c];
                restore_yckpts_c = ckpt_younger_ckpts_q[c];
            end
        end
    end

    assign alloc_blocked_c = flush_i || do_restore_c;

    // -------------------------------------------------------------------------
    // Commit Processing (Multi-Lane In-Order, Oldest-First WAW Release)
    // -------------------------------------------------------------------------
    logic [COMMIT_LANES-1:0]               cmt_eff_c;
    logic [COMMIT_LANES-1:0][UV_IDX_W-1:0] cmt_uv_idx_c;
    logic [COMMIT_LANES-1:0][TAG_W-1:0]    cmt_old_tag_c;
    logic [COMMIT_LANES-1:0]               cmt_frees_old_c;
    logic [ARCH_REGS-1:0][TAG_W-1:0]       cmt_rat_nxt_c;
    logic [ENTRIES-1:0]                    cmt_owned_nxt_c;
    logic [ENTRIES-1:0]                    ret_free_mask_c;
    logic                                  cmt_fs_dirty_c;
    logic                                  cmt_vs_dirty_c;

    always_comb begin : comb_commit
        cmt_fs_dirty_c  = 1'b0;
        cmt_vs_dirty_c  = 1'b0;
        ret_free_mask_c = '0;

        for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
            cmt_uv_idx_c[k] = route_uv_idx(overlay_fp_vec_i,
                                           commit_is_vec_i[k],
                                           commit_is_ext_mirror_i[k],
                                           commit_arch_i[k]);
            cmt_eff_c[k]    = commit_valid_i[k] &&
                              tag_in_range(commit_ptag_i[k]) &&
                              !(commit_is_ext_mirror_i[k] && !overlay_fp_vec_i);
            cmt_old_tag_c[k] = cmt_rat_q[cmt_uv_idx_c[k]];
            for (int unsigned j = 0; j < k; j = j + 1) begin
                if (cmt_eff_c[j] && (cmt_uv_idx_c[j] == cmt_uv_idx_c[k])) begin
                    cmt_old_tag_c[k] = commit_ptag_i[j];
                end
            end
            cmt_frees_old_c[k] = cmt_eff_c[k] &&
                                 tag_in_range(cmt_old_tag_c[k]) &&
                                 (cmt_old_tag_c[k] != commit_ptag_i[k]);
            if (cmt_frees_old_c[k]) begin
                ret_free_mask_c[cmt_old_tag_c[k]] = 1'b1;
            end
            if (cmt_eff_c[k]) begin
                if (cmt_uv_idx_c[k][UV_IDX_W-1] == 1'b0) begin
                    cmt_fs_dirty_c = 1'b1;
                end else begin
                    cmt_vs_dirty_c = 1'b1;
                end
            end
        end

        for (int unsigned a = 0; a < ARCH_REGS; a = a + 1) begin
            cmt_rat_nxt_c[a] = cmt_rat_q[a];
            for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                if (cmt_eff_c[k] && (cmt_uv_idx_c[k] == UV_IDX_W'(a))) begin
                    cmt_rat_nxt_c[a] = commit_ptag_i[k];
                end
            end
        end

        cmt_owned_nxt_c = cmt_owned_q;
        for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
            if (cmt_frees_old_c[k]) begin
                cmt_owned_nxt_c[cmt_old_tag_c[k]] = 1'b0;
            end
            if (cmt_eff_c[k]) begin
                cmt_owned_nxt_c[commit_ptag_i[k]] = 1'b1;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Rename Allocation, Intra-Group WAW/RAW Bypass & Checkpoint Snapshots
    // -------------------------------------------------------------------------
    logic [LANES-1:0]                      alloc_eff_req_c;
    logic [LANES-1:0][UV_IDX_W-1:0]        alloc_uv_idx_c;
    logic [LANES-1:0]                      alloc_acc_c;
    logic [LANES-1:0][TAG_W-1:0]           alloc_new_tag_c;
    logic [LANES-1:0][TAG_W-1:0]           alloc_old_tag_c;
    logic                                  alloc_fit_c;
    logic                                  alloc_fire_c;
    logic [ENTRIES-1:0]                    alloc_take_mask_c;
    logic [ARCH_REGS-1:0][TAG_W-1:0]       alloc_post_rat_c;
    logic [LANES-1:0][ARCH_REGS-1:0][TAG_W-1:0] lane_post_rat_c;
    logic [LANES-1:0][ENTRIES-1:0]         lane_after_take_mask_c;
    logic [ENTRIES-1:0]                    reclaim_mask_c;

    // Computed below in Level 1 writeback arbitration; forward-declared for wakeup
    logic [ENTRIES-1:0]                    wb_commit_mask_c;
    logic                                  mirror_wr_fire_c;

    always_comb begin : comb_alloc
        logic [ENTRIES-1:0]                  avail_v;
        logic [ENTRIES-1:0]                  take_v;
        logic [LANES-1:0][ENTRIES-1:0]       per_lane_take_v;
        logic [ARCH_REGS-1:0][TAG_W-1:0]     cur_rat_v;
        logic                                fit_v;
        logic                                any_req_v;
        logic [TAG_W:0]                      ffs_v;

        avail_v         = free_mask_q;
        take_v          = '0;
        per_lane_take_v = '0;
        cur_rat_v       = spec_rat_q;
        fit_v           = 1'b1;
        any_req_v       = 1'b0;
        ffs_v           = '0;
        alloc_new_tag_c = '0;
        alloc_old_tag_c = '0;

        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            alloc_uv_idx_c[k]  = route_uv_idx(overlay_fp_vec_i,
                                              alloc_is_vec_i[k],
                                              alloc_is_ext_mirror_i[k],
                                              alloc_arch_i[k]);
            alloc_eff_req_c[k] = alloc_req_i[k] &&
                                 !(alloc_is_ext_mirror_i[k] && !overlay_fp_vec_i);
            alloc_old_tag_c[k] = cur_rat_v[alloc_uv_idx_c[k]];

            if (alloc_eff_req_c[k]) begin
                any_req_v = 1'b1;
                ffs_v     = ffs_free(avail_v);
                if (ffs_v[TAG_W]) begin
                    alloc_new_tag_c[k]                = ffs_v[TAG_W-1:0];
                    avail_v[ffs_v[TAG_W-1:0]]         = 1'b0;
                    take_v[ffs_v[TAG_W-1:0]]          = 1'b1;
                    per_lane_take_v[k][ffs_v[TAG_W-1:0]] = 1'b1;
                    cur_rat_v[alloc_uv_idx_c[k]]      = ffs_v[TAG_W-1:0];
                end else begin
                    fit_v = 1'b0;
                end
            end
            lane_post_rat_c[k] = cur_rat_v;
        end

        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            lane_after_take_mask_c[k] = '0;
            for (int unsigned j = 0; j < LANES; j = j + 1) begin
                if (j > k) begin
                    lane_after_take_mask_c[k] = lane_after_take_mask_c[k] | per_lane_take_v[j];
                end
            end
        end

        alloc_fit_c       = fit_v;
        alloc_fire_c      = any_req_v && !alloc_blocked_c && fit_v;
        alloc_take_mask_c = alloc_fire_c ? take_v : '0;
        alloc_post_rat_c  = alloc_fire_c ? cur_rat_v : spec_rat_q;

        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            alloc_acc_c[k] = alloc_fire_c && alloc_eff_req_c[k];
        end
    end

    // Source lookup with intra-group RAW bypass and same-cycle writeback wakeup
    always_comb begin : comb_rs_lookup
        for (int unsigned s = 0; s < 3 * LANES; s = s + 1) begin
            logic [UV_IDX_W-1:0] s_uv;
            logic [TAG_W-1:0]    t_v;
            logic                byp_v;
            int unsigned         lane_s;

            lane_s = s / 3;
            s_uv   = route_uv_idx(overlay_fp_vec_i,
                                  rs_is_vec_i[s],
                                  rs_is_ext_mirror_i[s],
                                  rs_arch_i[s]);
            t_v    = spec_rat_q[s_uv];
            byp_v  = 1'b0;
            for (int unsigned j = 0; j < LANES; j = j + 1) begin
                if ((j < lane_s) && alloc_acc_c[j] && (alloc_uv_idx_c[j] == s_uv)) begin
                    t_v   = alloc_new_tag_c[j];
                    byp_v = 1'b1;
                end
            end
            rs_ptag_o[s]   = t_v;
            rs_bypass_o[s] = byp_v;
            rs_ready_o[s]  = !byp_v && (prf_ready_q[t_v] || wb_commit_mask_c[t_v]);
        end
    end

    // Tags reclaimed on this cycle (for safe wbuf / RMW cancellation)
    always_comb begin : comb_reclaim_mask
        if (flush_i) begin
            reclaim_mask_c = (~free_mask_q) & (~cmt_owned_nxt_c);
        end else if (do_restore_c && !MUT_SKIP_CKPT_RESTORE) begin
            reclaim_mask_c = ret_free_mask_c | (restore_ytags_c & ~cmt_owned_nxt_c);
        end else begin
            reclaim_mask_c = ret_free_mask_c;
        end
    end

    // -------------------------------------------------------------------------
    // 2-Bank Storage Control DAG (Level 1 -> Level 2 -> Level 3 -> Level 4)
    //   Zero combinational loops, 100% deterministic 1RW bank protocol shared
    //   identically between `USE_ICS55_HARD_SRAM=0` and `1`.
    // -------------------------------------------------------------------------

    // Level 1: Write Arbitration (RMW drain > wb0 direct > wb1 direct > mirror_wr)
    logic                     rmw_drain_valid_c;
    logic [UVRF_W-1:0]        rmw_old_val_c;
    logic [UVRF_W-1:0]        rmw_merged_c;

    logic                     wb0_needs_rmw_c;
    logic                     wb1_needs_rmw_c;
    logic                     wb0_direct_req_c;
    logic                     wb1_direct_req_c;
    logic [UVRF_W-1:0]        wb0_fmt_data_c;
    logic [UVRF_W-1:0]        wb1_fmt_data_c;
    logic                     wb0_direct_acc_c;
    logic                     wb1_direct_acc_c;

    logic                     mirror_wr_req_c;
    logic [TAG_W-1:0]         mirror_wtag_c;
    logic [UVRF_W-1:0]        mirror_wdata_ext_c;

    logic [1:0]               bw_en_c;
    logic [1:0][ROW_W-1:0]    bw_row_c;
    logic [1:0][UVRF_W-1:0]   bw_data_c;
    logic [1:0]               wbuf_kill_c;

    always_comb begin : comb_lvl1_wr_arb
        logic [1:0]       bank_wr_taken;
        logic             b_sel;
        logic [TAG_W-1:0] wbuf_tag_v;
        logic             wb0_want_rmw_v;
        logic             wb1_want_rmw_v;

        b_sel          = 1'b0;
        wbuf_tag_v     = '0;
        wb0_want_rmw_v = needs_internal_rmw(wb0_valid_i, wb0_upper_mode_i, wb0_width_i, wb0_old_data_valid_i);
        wb1_want_rmw_v = needs_internal_rmw(wb1_valid_i, wb1_upper_mode_i, wb1_width_i, wb1_old_data_valid_i);

        // Evaluate completing internal RMW
        rmw_old_val_c = rmw_old_use_sram_q ? sram_q_w[rmw_old_bank_q] : rmw_old_byp_data_q;
        rmw_merged_c  = format_uvrf_wdata(rmw_wdata_q, rmw_old_val_c, UP_KEEP_128, rmw_width_q);
        rmw_drain_valid_c = rmw_pend_q && tag_in_range(rmw_tag_q) && !free_mask_q[rmw_tag_q] &&
                            !reclaim_mask_c[rmw_tag_q] && !alloc_take_mask_c[rmw_tag_q];

        wb0_needs_rmw_c  = wb0_want_rmw_v && tag_in_range(wb0_tag_i) && tag_in_range(wb0_old_tag_i) &&
                           !free_mask_q[wb0_tag_i] && !alloc_take_mask_c[wb0_tag_i];
        wb1_needs_rmw_c  = wb1_want_rmw_v && tag_in_range(wb1_tag_i) && tag_in_range(wb1_old_tag_i) &&
                           !free_mask_q[wb1_tag_i] && !alloc_take_mask_c[wb1_tag_i];

        wb0_direct_req_c = wb0_valid_i && !wb0_want_rmw_v && tag_in_range(wb0_tag_i) &&
                           !free_mask_q[wb0_tag_i] && !reclaim_mask_c[wb0_tag_i] &&
                           !alloc_take_mask_c[wb0_tag_i];
        wb1_direct_req_c = wb1_valid_i && !wb1_want_rmw_v && tag_in_range(wb1_tag_i) &&
                           !free_mask_q[wb1_tag_i] && !reclaim_mask_c[wb1_tag_i] &&
                           !alloc_take_mask_c[wb1_tag_i];

        wb0_fmt_data_c   = format_uvrf_wdata(wb0_data_i, wb0_old_data_i, wb0_upper_mode_i, wb0_width_i);
        wb1_fmt_data_c   = format_uvrf_wdata(wb1_data_i, wb1_old_data_i, wb1_upper_mode_i, wb1_width_i);

        // Direct e0..e7 -> f0..f7 committed mirror write (active in overlay mode or
        // when mirror_wr_en_i drains already-committed e0..e7 writes across trap exit)
        mirror_wtag_c      = cmt_rat_q[{{(UV_IDX_W-3){1'b0}}, mirror_wr_idx_i}];
        mirror_wr_req_c    = (overlay_fp_vec_i || mirror_wr_en_i) && mirror_wr_valid_i &&
                             tag_in_range(mirror_wtag_c) &&
                             !free_mask_q[mirror_wtag_c] && !reclaim_mask_c[mirror_wtag_c] &&
                             !alloc_take_mask_c[mirror_wtag_c];
        mirror_wdata_ext_c = {{(UVRF_W-64){1'b0}}, mirror_wr_data_i};

        bank_wr_taken    = 2'b00;
        bw_en_c          = 2'b00;
        bw_row_c         = '0;
        bw_data_c        = '0;
        wb0_direct_acc_c = 1'b0;
        wb1_direct_acc_c = 1'b0;
        mirror_wr_fire_c = 1'b0;

        // Priority 1: Completing internal UP_KEEP_128 RMW
        if (rmw_drain_valid_c) begin
            b_sel = rmw_tag_q[0];
            bank_wr_taken[b_sel] = 1'b1;
            bw_en_c[b_sel]       = 1'b1;
            bw_row_c[b_sel]      = tag_row(rmw_tag_q);
            bw_data_c[b_sel]     = rmw_merged_c;
        end

        // Priority 2: wb0 direct writeback (FPU)
        if (wb0_direct_req_c && !bank_wr_taken[wb0_tag_i[0]]) begin
            b_sel = wb0_tag_i[0];
            bank_wr_taken[b_sel] = 1'b1;
            bw_en_c[b_sel]       = 1'b1;
            bw_row_c[b_sel]      = tag_row(wb0_tag_i);
            bw_data_c[b_sel]     = wb0_fmt_data_c;
            wb0_direct_acc_c     = 1'b1;
        end

        // Priority 3: wb1 direct writeback (VPU)
        if (wb1_direct_req_c && !bank_wr_taken[wb1_tag_i[0]]) begin
            b_sel = wb1_tag_i[0];
            bank_wr_taken[b_sel] = 1'b1;
            bw_en_c[b_sel]       = 1'b1;
            bw_row_c[b_sel]      = tag_row(wb1_tag_i);
            bw_data_c[b_sel]     = wb1_fmt_data_c;
            wb1_direct_acc_c     = 1'b1;
        end

        // Priority 4: Direct e0..e7 -> f0..f7 committed mirror write
        if (mirror_wr_req_c && !bank_wr_taken[mirror_wtag_c[0]]) begin
            b_sel = mirror_wtag_c[0];
            bank_wr_taken[b_sel] = 1'b1;
            bw_en_c[b_sel]       = 1'b1;
            bw_row_c[b_sel]      = tag_row(mirror_wtag_c);
            bw_data_c[b_sel]     = mirror_wdata_ext_c;
            mirror_wr_fire_c     = 1'b1;
        end

        wb_commit_mask_c = '0;
        wbuf_kill_c      = 2'b00;
        for (int unsigned b = 0; b < 2; b = b + 1) begin
            wbuf_tag_v = make_tag(wbuf_row_q[b], b[0]);
            wbuf_kill_c[b] = wbuf_v_q[b] && tag_in_range(wbuf_tag_v) &&
                             (reclaim_mask_c[wbuf_tag_v] || alloc_take_mask_c[wbuf_tag_v]);
            if (bw_en_c[b]) begin
                wb_commit_mask_c[make_tag(bw_row_c[b], b[0])] = 1'b1;
            end
        end
    end

    // Level 2: Per-bank forced SRAM write detection (independent of read ports)
    logic [1:0] sram_must_wr_c;
    always_comb begin : comb_lvl2_must_wr
        for (int unsigned b = 0; b < 2; b = b + 1) begin
            sram_must_wr_c[b] = wbuf_v_q[b] && !wbuf_kill_c[b] &&
                                bw_en_c[b] && (bw_row_c[b] != wbuf_row_q[b]);
        end
    end

    // Level 3: Read Bypass & Bank Read Arbitration (rmw_rd > rd0 > rd1 > mirror_rd)
    logic               rmw_req_sel_c;
    logic               rmw_req_v_c;
    logic [TAG_W-1:0]   rmw_req_new_tag_c;
    logic [TAG_W-1:0]   rmw_req_old_tag_c;
    logic [UVRF_W-1:0]  rmw_req_wdata_c;
    logic [1:0]         rmw_req_width_c;

    logic               rmw_rd_grant_c;
    logic               rmw_rd_use_sram_c;
    logic               rmw_rd_bank_c;
    logic [UVRF_W-1:0]  rmw_rd_byp_data_c;
    logic               wb0_rmw_acc_c;
    logic               wb1_rmw_acc_c;

    logic               rd0_grant_c;
    logic               rd0_use_sram_c;
    logic [UVRF_W-1:0]  rd0_byp_data_c;

    logic               rd1_grant_c;
    logic               rd1_use_sram_c;
    logic [UVRF_W-1:0]  rd1_byp_data_c;

    logic [TAG_W-1:0]   mirror_rtag_c;
    logic               mirror_rd_grant_c;
    logic               mirror_rd_use_sram_c;
    logic [63:0]        mirror_rd_byp_data_c;

    logic [1:0]         sram_rd_fire_c;
    logic [1:0][ROW_W-1:0] sram_rd_row_c;

    always_comb begin : comb_lvl3_rd_arb
        logic [1:0]            sram_rd_taken;
        logic [1:0][ROW_W-1:0] sram_rd_addr;
        logic                  rb;
        logic [ROW_W-1:0]      rr;

        sram_rd_taken = 2'b00;
        sram_rd_addr  = '0;
        rb            = 1'b0;
        rr            = '0;

        // Choose incoming UP_KEEP_128 RMW candidate (wb0 > wb1); blocked if tag is being reclaimed
        rmw_req_v_c       = 1'b0;
        rmw_req_sel_c     = 1'b0;
        rmw_req_new_tag_c = '0;
        rmw_req_old_tag_c = '0;
        rmw_req_wdata_c   = '0;
        rmw_req_width_c   = W_32;

        if (wb0_needs_rmw_c && !reclaim_mask_c[wb0_tag_i]) begin
            rmw_req_v_c       = 1'b1;
            rmw_req_sel_c     = 1'b0;
            rmw_req_new_tag_c = wb0_tag_i;
            rmw_req_old_tag_c = wb0_old_tag_i;
            rmw_req_wdata_c   = wb0_data_i;
            rmw_req_width_c   = wb0_width_i;
        end else if (wb1_needs_rmw_c && !reclaim_mask_c[wb1_tag_i]) begin
            rmw_req_v_c       = 1'b1;
            rmw_req_sel_c     = 1'b1;
            rmw_req_new_tag_c = wb1_tag_i;
            rmw_req_old_tag_c = wb1_old_tag_i;
            rmw_req_wdata_c   = wb1_data_i;
            rmw_req_width_c   = wb1_width_i;
        end

        // --- Client 0: Internal RMW pre-read of old_ptag ---
        rmw_rd_grant_c    = 1'b0;
        rmw_rd_use_sram_c = 1'b0;
        rmw_rd_bank_c     = rmw_req_old_tag_c[0];
        rmw_rd_byp_data_c = '0;

        if (rmw_req_v_c) begin
            rb = rmw_req_old_tag_c[0];
            rr = tag_row(rmw_req_old_tag_c);
            if (bw_en_c[rb] && (bw_row_c[rb] == rr)) begin
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_use_sram_c = 1'b0;
                rmw_rd_byp_data_c = bw_data_c[rb];
            end else if (wbuf_v_q[rb] && (wbuf_row_q[rb] == rr)) begin
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_use_sram_c = 1'b0;
                rmw_rd_byp_data_c = wbuf_data_q[rb];
            end else if (!data_valid_q[rmw_req_old_tag_c]) begin
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_use_sram_c = 1'b0;
                rmw_rd_byp_data_c = '0;
            end else if (!sram_must_wr_c[rb]) begin
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_use_sram_c = 1'b1;
                sram_rd_taken[rb] = 1'b1;
                sram_rd_addr[rb]  = rr;
            end
        end

        wb0_rmw_acc_c = rmw_rd_grant_c && !rmw_req_sel_c;
        wb1_rmw_acc_c = rmw_rd_grant_c &&  rmw_req_sel_c;

        // --- Client 1: rd0 (FPU read port) ---
        rd0_grant_c    = 1'b0;
        rd0_use_sram_c = 1'b0;
        rd0_byp_data_c = '0;

        if (rd0_valid_i && tag_in_range(rd0_tag_i)) begin
            rb = rd0_tag_i[0];
            rr = tag_row(rd0_tag_i);
            if (bw_en_c[rb] && (bw_row_c[rb] == rr)) begin
                rd0_grant_c    = 1'b1;
                rd0_use_sram_c = 1'b0;
                rd0_byp_data_c = bw_data_c[rb];
            end else if (wbuf_v_q[rb] && (wbuf_row_q[rb] == rr)) begin
                rd0_grant_c    = 1'b1;
                rd0_use_sram_c = 1'b0;
                rd0_byp_data_c = wbuf_data_q[rb];
            end else if (!data_valid_q[rd0_tag_i]) begin
                rd0_grant_c    = 1'b1;
                rd0_use_sram_c = 1'b0;
                rd0_byp_data_c = '0;
            end else if (!sram_must_wr_c[rb] &&
                         (!sram_rd_taken[rb] || (sram_rd_addr[rb] == rr))) begin
                rd0_grant_c       = 1'b1;
                rd0_use_sram_c    = 1'b1;
                sram_rd_taken[rb] = 1'b1;
                sram_rd_addr[rb]  = rr;
            end
        end

        // --- Client 2: rd1 (VPU read port) ---
        rd1_grant_c    = 1'b0;
        rd1_use_sram_c = 1'b0;
        rd1_byp_data_c = '0;

        if (rd1_valid_i && tag_in_range(rd1_tag_i)) begin
            rb = rd1_tag_i[0];
            rr = tag_row(rd1_tag_i);
            if (bw_en_c[rb] && (bw_row_c[rb] == rr)) begin
                rd1_grant_c    = 1'b1;
                rd1_use_sram_c = 1'b0;
                rd1_byp_data_c = bw_data_c[rb];
            end else if (wbuf_v_q[rb] && (wbuf_row_q[rb] == rr)) begin
                rd1_grant_c    = 1'b1;
                rd1_use_sram_c = 1'b0;
                rd1_byp_data_c = wbuf_data_q[rb];
            end else if (!data_valid_q[rd1_tag_i]) begin
                rd1_grant_c    = 1'b1;
                rd1_use_sram_c = 1'b0;
                rd1_byp_data_c = '0;
            end else if (!sram_must_wr_c[rb] &&
                         (!sram_rd_taken[rb] || (sram_rd_addr[rb] == rr))) begin
                rd1_grant_c       = 1'b1;
                rd1_use_sram_c    = 1'b1;
                sram_rd_taken[rb] = 1'b1;
                sram_rd_addr[rb]  = rr;
            end
        end

        // --- Client 3: Direct e0..e7 <- f0..f7 architectural mirror read ---
        mirror_rtag_c        = cmt_rat_q[{{(UV_IDX_W-3){1'b0}}, mirror_rd_idx_i}];
        mirror_rd_grant_c    = 1'b0;
        mirror_rd_use_sram_c = 1'b0;
        mirror_rd_byp_data_c = 64'd0;

        if (overlay_fp_vec_i && mirror_rd_valid_i && tag_in_range(mirror_rtag_c)) begin
            rb = mirror_rtag_c[0];
            rr = tag_row(mirror_rtag_c);
            if (bw_en_c[rb] && (bw_row_c[rb] == rr)) begin
                mirror_rd_grant_c    = 1'b1;
                mirror_rd_use_sram_c = 1'b0;
                mirror_rd_byp_data_c = bw_data_c[rb][63:0];
            end else if (wbuf_v_q[rb] && (wbuf_row_q[rb] == rr)) begin
                mirror_rd_grant_c    = 1'b1;
                mirror_rd_use_sram_c = 1'b0;
                mirror_rd_byp_data_c = wbuf_data_q[rb][63:0];
            end else if (!data_valid_q[mirror_rtag_c]) begin
                mirror_rd_grant_c    = 1'b1;
                mirror_rd_use_sram_c = 1'b0;
                mirror_rd_byp_data_c = 64'd0;
            end else if (!sram_must_wr_c[rb] &&
                         (!sram_rd_taken[rb] || (sram_rd_addr[rb] == rr))) begin
                mirror_rd_grant_c    = 1'b1;
                mirror_rd_use_sram_c = 1'b1;
                sram_rd_taken[rb]    = 1'b1;
                sram_rd_addr[rb]     = rr;
            end
        end

        sram_rd_fire_c = sram_rd_taken;
        sram_rd_row_c  = sram_rd_addr;
    end

    // Level 4: Bank 1RW SRAM Pin Drive & Next `wbuf` State
    logic [1:0]              sram_ce_c;
    logic [1:0]              sram_we_c;
    logic [1:0][ROW_W-1:0]   sram_addr_c;
    logic [1:0][UVRF_W-1:0]  sram_wdata_c;
    logic [1:0]              wbuf_v_nxt_c;
    logic [1:0][ROW_W-1:0]   wbuf_row_nxt_c;
    logic [1:0][UVRF_W-1:0]  wbuf_data_nxt_c;

    always_comb begin : comb_lvl4_sram_ctrl
        for (int unsigned b = 0; b < 2; b = b + 1) begin
            sram_ce_c[b]       = 1'b0;
            sram_we_c[b]       = 1'b0;
            sram_addr_c[b]     = '0;
            sram_wdata_c[b]    = '0;
            wbuf_v_nxt_c[b]    = wbuf_v_q[b] && !wbuf_kill_c[b];
            wbuf_row_nxt_c[b]  = wbuf_row_q[b];
            wbuf_data_nxt_c[b] = wbuf_data_q[b];

            if (sram_rd_fire_c[b]) begin
                // SRAM executes Read; any incoming write defers into wbuf[b]
                sram_ce_c[b]   = 1'b1;
                sram_we_c[b]   = 1'b0;
                sram_addr_c[b] = sram_rd_row_c[b];
                if (bw_en_c[b]) begin
                    wbuf_v_nxt_c[b]    = 1'b1;
                    wbuf_row_nxt_c[b]  = bw_row_c[b];
                    wbuf_data_nxt_c[b] = bw_data_c[b];
                end
            end else if (sram_must_wr_c[b]) begin
                // SRAM drains wbuf[b]; incoming write loads wbuf[b]
                sram_ce_c[b]       = 1'b1;
                sram_we_c[b]       = 1'b1;
                sram_addr_c[b]     = wbuf_row_q[b];
                sram_wdata_c[b]    = wbuf_data_q[b];
                wbuf_v_nxt_c[b]    = 1'b1;
                wbuf_row_nxt_c[b]  = bw_row_c[b];
                wbuf_data_nxt_c[b] = bw_data_c[b];
            end else if (bw_en_c[b]) begin
                // SRAM writes incoming data directly; wbuf[b] empties
                sram_ce_c[b]       = 1'b1;
                sram_we_c[b]       = 1'b1;
                sram_addr_c[b]     = bw_row_c[b];
                sram_wdata_c[b]    = bw_data_c[b];
                wbuf_v_nxt_c[b]    = 1'b0;
            end else if (wbuf_v_q[b] && !wbuf_kill_c[b]) begin
                // Idle SRAM drains pending wbuf[b]
                sram_ce_c[b]       = 1'b1;
                sram_we_c[b]       = 1'b1;
                sram_addr_c[b]     = wbuf_row_q[b];
                sram_wdata_c[b]    = wbuf_data_q[b];
                wbuf_v_nxt_c[b]    = 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Physical 2-Bank SRAM Array (`USE_ICS55_HARD_SRAM=0` == `1` Bit-Exact)
    // -------------------------------------------------------------------------
`ifdef FORMAL
    logic [1:0][UVRF_W-1:0] f_bank_watch_w;
`endif
    for (genvar gb = 0; gb < 2; gb = gb + 1) begin : g_uvrf_bank
        logic       b_ceb_c;
        logic       b_gweb_c;
        logic [5:0] b_addr6_c;

        assign b_ceb_c  = ~sram_ce_c[gb];
        assign b_gweb_c = ~sram_we_c[gb];

        if (ROW_W >= 6) begin : g_addr_eq6
            assign b_addr6_c = sram_addr_c[gb][5:0];
        end else begin : g_addr_lt6
            assign b_addr6_c = {{(6 - ROW_W){1'b0}}, sram_addr_c[gb]};
        end

        if (USE_ICS55_HARD_SRAM) begin : g_hard_sram
`ifdef FORMAL
            // Pin-exact formal model driven strictly through active-low CEB/GWEB/A
            (* ram_style = "block" *) logic [UVRF_W-1:0] mem_q [0:BANK_DEPTH-1];
            logic [UVRF_W-1:0] q_q;
            wire [ROW_W-1:0]   a_idx_w = b_addr6_c[ROW_W-1:0];

            always_ff @(posedge clk_i) begin : ff_uvrf_sram_formal
                if (!b_ceb_c) begin
                    if (!b_gweb_c) begin
                        mem_q[a_idx_w] <= sram_wdata_c[gb];
                    end else begin
                        q_q <= mem_q[a_idx_w];
                    end
                end
            end
            assign sram_q_w[gb]       = q_q;
            assign f_bank_watch_w[gb] = mem_q[tag_row(f_watch_tag_i)];
`else
            // Verified official ICsprout55 55nm 64x128 1RW hard SRAM macros:
            //   UVRF_W = 128 -> 1 slice/bank (2 macros total)
            //   UVRF_W = 256 -> 2 slices/bank (4 macros total)
            logic [127:0] b_web_c;
            assign b_web_c = {128{b_gweb_c}};

            for (genvar gs = 0; gs < SLICES; gs = gs + 1) begin : g_slice
                ics55_ecos_sram_64x128_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
                    #(.Q_NO_TOG(0))
`endif
`endif
                u_sram_64x128 (
                    .CLK  (clk_i),
                    .CEB  (b_ceb_c),
                    .GWEB (b_gweb_c),
                    .WEB  (b_web_c),
                    .A    (b_addr6_c),
                    .D    (sram_wdata_c[gb][gs*128 +: 128]),
                    .Q    (sram_q_w[gb][gs*128 +: 128]),
                    .MARE (1'b0),
                    .MAR  (4'b1000)
                );
            end
`endif
        end else begin : g_behav_sram
            /* verilator lint_off UNUSEDSIGNAL */
            logic [5:0] unused_a6;
            assign unused_a6 = b_addr6_c;
            /* verilator lint_on UNUSEDSIGNAL */

            (* ram_style = "block" *) logic [UVRF_W-1:0] mem_q [0:BANK_DEPTH-1];
            logic [UVRF_W-1:0] q_q;

            always_ff @(posedge clk_i) begin : ff_uvrf_sram_behav
                if (!b_ceb_c) begin
                    if (!b_gweb_c) begin
                        mem_q[sram_addr_c[gb]] <= sram_wdata_c[gb];
                    end else begin
                        q_q <= mem_q[sram_addr_c[gb]];
                    end
                end
            end
            assign sram_q_w[gb] = q_q;
`ifdef FORMAL
            assign f_bank_watch_w[gb] = mem_q[tag_row(f_watch_tag_i)];
`endif
        end
    end

    // -------------------------------------------------------------------------
    // Sequential State Update (100% Synchronous Reset, Exact Tag Conservation)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_uvrf_state
        if (!rst_n_i) begin
            for (int unsigned a = 0; a < ARCH_REGS; a = a + 1) begin
                spec_rat_q[a] <= TAG_W'(a);
                cmt_rat_q[a]  <= TAG_W'(a);
            end
            for (int unsigned t = 0; t < ENTRIES; t = t + 1) begin
                free_mask_q[t]  <= (t >= ARCH_REGS);
                cmt_owned_q[t]  <= (t < ARCH_REGS);
                prf_ready_q[t]  <= (t < ARCH_REGS);
                data_valid_q[t] <= 1'b0;
            end
            ckpt_valid_q         <= '0;
            ckpt_spec_rat_q      <= '0;
            ckpt_younger_mask_q  <= '0;
            ckpt_younger_ckpts_q <= '0;

            wbuf_v_q             <= 2'b00;
            wbuf_row_q           <= '0;
            wbuf_data_q          <= '0;

            rmw_pend_q           <= 1'b0;
            rmw_tag_q            <= '0;
            rmw_wdata_q          <= '0;
            rmw_width_q          <= W_32;
            rmw_old_use_sram_q   <= 1'b0;
            rmw_old_bank_q       <= 1'b0;
            rmw_old_byp_data_q   <= '0;

            rd0_rsp_v_q          <= 1'b0;
            rd0_rsp_use_sram_q   <= 1'b0;
            rd0_rsp_bank_q       <= 1'b0;
            rd0_rsp_byp_q        <= '0;

            rd1_rsp_v_q          <= 1'b0;
            rd1_rsp_use_sram_q   <= 1'b0;
            rd1_rsp_bank_q       <= 1'b0;
            rd1_rsp_byp_q        <= '0;

            mirror_rsp_v_q       <= 1'b0;
            mirror_rsp_use_sram_q <= 1'b0;
            mirror_rsp_bank_q    <= 1'b0;
            mirror_rsp_byp_q     <= 64'd0;
        end else begin : blk_uvrf_upd
            logic [ENTRIES-1:0]              next_free_v;
            logic [ENTRIES-1:0]              next_rdy_v;
            logic [ENTRIES-1:0]              next_dval_v;
            logic                            do_save_v;
            logic [ARCH_REGS-1:0][TAG_W-1:0] save_rat_v;
            logic [ENTRIES-1:0]              save_ytags_v;
            logic [ENTRIES-1:0]              ym_v;
            logic [NUM_BR_CKPT-1:0]          yc_v;

            // 1. Commit architectural maps & owned mask
            cmt_rat_q   <= cmt_rat_nxt_c;
            cmt_owned_q <= cmt_owned_nxt_c;

            // 2. Speculative RAT update (Flush > Restore > Alloc)
            if (flush_i) begin
                spec_rat_q <= cmt_rat_nxt_c;
            end else if (do_restore_c) begin
                if (!MUT_SKIP_CKPT_RESTORE) begin
                    spec_rat_q <= restore_rat_c;
                end
            end else if (alloc_fire_c) begin
                spec_rat_q <= alloc_post_rat_c;
            end

            // 3. Free mask, ready mask & data-valid mask
            if (flush_i) begin
                next_free_v = ~cmt_owned_nxt_c;
            end else begin
                next_free_v = (free_mask_q & ~alloc_take_mask_c) | reclaim_mask_c;
            end
            free_mask_q <= next_free_v;

            next_rdy_v  = (prf_ready_q  | wb_commit_mask_c) & ~alloc_take_mask_c & ~next_free_v;
            next_dval_v = (data_valid_q | wb_commit_mask_c) & ~alloc_take_mask_c & ~next_free_v;
            prf_ready_q  <= next_rdy_v;
            data_valid_q <= next_dval_v;

            // 4. Branch Checkpoint Table Maintenance
            do_save_v    = ckpt_save_i && !alloc_blocked_c;
            save_rat_v   = spec_rat_q;
            save_ytags_v = '0;
            if (alloc_fire_c) begin
                if (ckpt_save_at_lane_en_i) begin
                    save_rat_v   = lane_post_rat_c[ckpt_save_lane_i];
                    save_ytags_v = lane_after_take_mask_c[ckpt_save_lane_i];
                end else begin
                    save_rat_v   = alloc_post_rat_c;
                    save_ytags_v = '0;
                end
            end

            for (int unsigned c = 0; c < NUM_BR_CKPT; c = c + 1) begin
                if (flush_i) begin
                    ckpt_valid_q[c]         <= 1'b0;
                    ckpt_younger_mask_q[c]  <= '0;
                    ckpt_younger_ckpts_q[c] <= '0;
                end else if (do_save_v && (ckpt_save_id_i == CKPT_ID_W'(c))) begin
                    ckpt_valid_q[c]         <= 1'b1;
                    ckpt_spec_rat_q[c]      <= save_rat_v;
                    ckpt_younger_mask_q[c]  <= save_ytags_v;
                    ckpt_younger_ckpts_q[c] <= '0;
                end else if (ckpt_valid_q[c]) begin
                    if (ckpt_release_mask_i[c] ||
                        (do_restore_c && !MUT_SKIP_CKPT_RESTORE &&
                         ((ckpt_restore_id_i == CKPT_ID_W'(c)) || restore_yckpts_c[c]))) begin
                        ckpt_valid_q[c]         <= 1'b0;
                        ckpt_younger_mask_q[c]  <= '0;
                        ckpt_younger_ckpts_q[c] <= '0;
                    end else begin
                        ym_v = ckpt_younger_mask_q[c] & ~cmt_owned_nxt_c;
                        yc_v = ckpt_younger_ckpts_q[c] & ~ckpt_release_mask_i;
                        if (do_restore_c && !MUT_SKIP_CKPT_RESTORE) begin
                            ym_v = ym_v & ~restore_ytags_c;
                            yc_v = yc_v & ~restore_yckpts_c;
                            yc_v[ckpt_restore_id_i] = 1'b0;
                        end
                        if (alloc_fire_c) begin
                            ym_v = ym_v | alloc_take_mask_c;
                        end
                        if (do_save_v) begin
                            yc_v[ckpt_save_id_i] = 1'b1;
                        end
                        ckpt_younger_mask_q[c]  <= ym_v;
                        ckpt_younger_ckpts_q[c] <= yc_v;
                    end
                end
            end

            // 5. Write-buffer & internal UP_KEEP_128 RMW pipeline registers
            wbuf_v_q    <= wbuf_v_nxt_c;
            wbuf_row_q  <= wbuf_row_nxt_c;
            wbuf_data_q <= wbuf_data_nxt_c;

            rmw_pend_q <= rmw_rd_grant_c;
            if (rmw_rd_grant_c) begin
                rmw_tag_q          <= rmw_req_new_tag_c;
                rmw_wdata_q        <= rmw_req_wdata_c;
                rmw_width_q        <= rmw_req_width_c;
                rmw_old_use_sram_q <= rmw_rd_use_sram_c;
                rmw_old_bank_q     <= rmw_rd_bank_c;
                rmw_old_byp_data_q <= rmw_rd_byp_data_c;
            end

            // 6. Read response pipeline registers (strict 1-cycle sync latency)
            rd0_rsp_v_q <= rd0_grant_c;
            if (rd0_grant_c) begin
                rd0_rsp_use_sram_q <= rd0_use_sram_c;
                rd0_rsp_bank_q     <= rd0_tag_i[0];
                rd0_rsp_byp_q      <= rd0_byp_data_c;
            end

            rd1_rsp_v_q <= rd1_grant_c;
            if (rd1_grant_c) begin
                rd1_rsp_use_sram_q <= rd1_use_sram_c;
                rd1_rsp_bank_q     <= rd1_tag_i[0];
                rd1_rsp_byp_q      <= rd1_byp_data_c;
            end

            mirror_rsp_v_q <= mirror_rd_grant_c;
            if (mirror_rd_grant_c) begin
                mirror_rsp_use_sram_q <= mirror_rd_use_sram_c;
                mirror_rsp_bank_q     <= mirror_rtag_c[0];
                mirror_rsp_byp_q      <= mirror_rd_byp_data_c;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Free-Count Population Count & Outputs
    // -------------------------------------------------------------------------
    logic [FCNT_W-1:0] free_cnt_c;
    always_comb begin : comb_free_cnt
        free_cnt_c = '0;
        for (int unsigned t = 0; t < ENTRIES; t = t + 1) begin
            free_cnt_c = free_cnt_c + {{(FCNT_W-1){1'b0}}, free_mask_q[t]};
        end
    end

    assign alloc_ready_o      = !alloc_blocked_c && alloc_fit_c;
    assign alloc_accepted_o   = alloc_acc_c;
    assign alloc_new_ptag_o   = alloc_fire_c ? alloc_new_tag_c : '0;
    assign alloc_old_ptag_o   = alloc_fire_c ? alloc_old_tag_c : '0;
    assign alloc_uv_idx_o     = alloc_uv_idx_c;

    always_comb begin : comb_needs_old
        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            alloc_needs_old_o[k] = alloc_acc_c[k] && (alloc_upper_mode_i[k] == UP_KEEP_128);
        end
    end

    assign commit_accepted_o     = cmt_eff_c;
    assign fs_dirty_o            = cmt_fs_dirty_c || mirror_wr_fire_c;
    assign vs_dirty_o            = cmt_vs_dirty_c;

    assign rd0_ready_o           = rd0_grant_c;
    assign rd0_rsp_valid_o       = rd0_rsp_v_q;
    assign rd0_rsp_data_o        = rd0_rsp_v_q
                                 ? (rd0_rsp_use_sram_q ? sram_q_w[rd0_rsp_bank_q] : rd0_rsp_byp_q)
                                 : '0;

    assign rd1_ready_o           = rd1_grant_c;
    assign rd1_rsp_valid_o       = rd1_rsp_v_q;
    assign rd1_rsp_data_o        = rd1_rsp_v_q
                                 ? (rd1_rsp_use_sram_q ? sram_q_w[rd1_rsp_bank_q] : rd1_rsp_byp_q)
                                 : '0;

    assign mirror_rd_ready_o     = mirror_rd_grant_c;
    assign mirror_rd_rsp_valid_o = mirror_rsp_v_q;
    assign mirror_rd_rsp_data_o  = mirror_rsp_v_q
                                 ? (mirror_rsp_use_sram_q ? sram_q_w[mirror_rsp_bank_q][63:0] : mirror_rsp_byp_q)
                                 : 64'd0;

    assign wb0_ready_o           = wb0_direct_acc_c || wb0_rmw_acc_c;
    assign wb1_ready_o           = wb1_direct_acc_c || wb1_rmw_acc_c;
    assign mirror_wr_ready_o     = mirror_wr_fire_c;

    assign free_mask_o           = free_mask_q;
    assign free_count_o          = free_cnt_c;
    assign prf_ready_mask_o      = (prf_ready_q | wb_commit_mask_c) & ~free_mask_q;
    assign ckpt_valid_o          = ckpt_valid_q;
    assign spec_rat_o            = spec_rat_q;
    assign cmt_rat_o             = cmt_rat_q;

`ifdef FORMAL
    assign f_watch_sram_data_o    = f_bank_watch_w[f_watch_tag_i[0]];
    assign f_cmt_owned_o          = cmt_owned_q;
    assign f_data_valid_o         = data_valid_q;
    assign f_rmw_pend_o           = rmw_pend_q;
    assign f_rmw_tag_o            = rmw_tag_q;
    assign f_wbuf_v_o             = wbuf_v_q;
    assign f_wbuf_row_o           = wbuf_row_q;
    assign f_wbuf_data_o          = wbuf_data_q;
    assign f_ckpt_younger_mask_o  = ckpt_younger_mask_q;
    assign f_ckpt_younger_ckpts_o = ckpt_younger_ckpts_q;
    assign f_ckpt_spec_rat_o      = ckpt_spec_rat_q;
    assign f_do_restore_o         = do_restore_c;
    assign f_alloc_fire_o         = alloc_fire_c;
    assign f_ret_free_mask_o      = ret_free_mask_c;
    assign f_bw_en_o              = bw_en_c;
    assign f_bw_tag_o[0]          = make_tag(bw_row_c[0], 1'b0);
    assign f_bw_tag_o[1]          = make_tag(bw_row_c[1], 1'b1);
    assign f_bw_data_o            = bw_data_c;
`endif

endmodule : mosaic_uvrf

`resetall
`default_nettype wire
`endif // MOSAIC_UVRF_SV_
