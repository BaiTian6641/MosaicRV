// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 / v4.0 -- Asymmetric 4-Lane Sliced Unified
// Vector/FP Physical Register File (`rtl/core/fpu_vpu/mosaic_uvrf.sv`)
// ============================================================================
// Parameterized physical storage (`ENTRIES = 96`, `UVRF_W = 128` default for
// `W4_STD_PROD`, `256` for `W4_DESKTOP`) paired with a 64-entry architectural
// rename table (`uv_rat[0..63]`), free-list, `O(1)` branch checkpoints
// (`NUM_BR_CKPT = 8`), dual-mode FP/VEC routing, per-entry 2-bit `hi_state`,
// narrow 16-bit extended-80b FP sideband bypass, extended-integer mirror port
// (`e0..e7` -> `f0..f7` in legacy mode, `f16..f23` under v3.1 partition), and
// order-independent hardware-packed `f8..f9` context-switch window.
//
// Architecture Highlights:
//   1. Asymmetric 2-Bank / 4-Lane Sliced Synchronous Physical Storage
//      (`ENTRIES/2 x UVRF_W` per bank, even/odd tag bank interleaving ->
//      `48 x UVRF_W` per bank at default 96):
//      - 1-entry per-bank write-coalescing/defer buffer (`wbuf`) upgrades
//        single-port 1RW SRAM banks to conflict-free 1R1W R+W concurrency
//        with full incoming-write and `wbuf` write-to-read forwarding bypass,
//        same-row read broadcast, and reset-clean `data_valid_q` zero-masking.
//      - `USE_ICS55_HARD_SRAM = 1'b1` instantiates verified official
//        `ics55_ecos_sram_64x128_m4` macros (`UVRF_W/128` slices per bank:
//        2 macros @ 128b, 4 macros @ 256b) with 100% cycle-exact, bit-exact
//        parity against `USE_ICS55_HARD_SRAM = 1'b0`. Note: Verilator builds
//        against the official vendor `ics55_ecos_sram_64x128_m4.v` model MUST
//        enable `--timing` because the foundry behavioral model uses internal
//        `#` delays on synchronous `Q` outputs.
//      - Per-physical-tag 2-bit `hi_state_q[p]`:
//          * `2'b00` (`HI_CLEAN_ZERO`): upper lanes `[UVRF_W-1:64]` logically
//            zero -> zero-energy read synthesis (upper slices disabled on read
//            and bit-write/chip-enable masked on write).
//          * `2'b01` (`HI_NAN_BOX`): scalar FP32/FP16 NaN-boxed in Lane 0,
//            upper `[UVRF_W-1:64]` logically zero (write/read masked).
//          * `2'b10` (`HI_LIVE_VEC`): full 128b/256b live vector across lanes.
//          * `2'b11` (`HI_FP80_EXT`): Lane 0 `[63:0]` = 64b FP80 mantissa,
//            sideband `fp80_hi16_q[p]` = `{sign, exp15}`, narrow 16b scalar
//            bypass ports (`rd*_hi16_o`, `wb*_hi16_i`, `wb*_is_fp80_i`,
//            `wb*_is_mmx_i`). Packed-64b media writes (`wb*_is_mmx_i`) alias
//            physically on Lane 0, force `fp80_hi16_q[p] <= 16'hFFFF`, and set
//            `hi_state_q[p] <= HI_CLEAN_ZERO`. Across Linux preemption under
//            `v31_partition_en_i == 1`, media registers restore with exact
//            Lane 0 data, zero upper lanes `[UVRF_W-1:64] == 0`, and
//            `fp80_hi16 == 16'hFFFF` while `hi_state` transitions from
//            `HI_CLEAN_ZERO` to `HI_FP80_EXT`; consumers distinguish media vs
//            FP80 via architectural tag/state rather than `hi_state`.
//   2. 64-Entry Dual-Mode Rename & Zero-Kernel-Patch v3.1 Partition:
//      - `v31_partition_en_i == 1'b0` (Default): 100% v4.0 backward compatible
//        (`e0..e7` mirror -> `uv_rat[0..7]`; `f8`/`f9` ordinary scalar FP64).
//      - `v31_partition_en_i == 1'b1`:
//          * `uv_rat[32..63]` (`v0..v31`, `vs_dirty_o`): guest SIMD vectors.
//          * `uv_rat[0..7]`   (`f0..f7`,  `fs_dirty_o`): FP80 mantissas ==
//            packed-64b media registers (`*_is_fp80_bank_i == 1` in overlay).
//          * `uv_rat[16..23]` (`f16..f23`, `fs_dirty_o`): persistent `e0..e7`
//            hardware mirror (collision-free with `f0..f7`).
//          * `uv_rat[8..9]`   (`f8..f9`,  `fs_dirty_o`): order-independent
//            packed `8 x 16b` FP80 `{sign, exp15}` context-switch window in
//            native supervisor mode (`!overlay_fp_vec_i && v31_partition_en_i`).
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
// Strictly R01-clean (zero hardcoded guest opcode constants; backward-compatible
// narrow FP80/media sideband control ports), zero `$dlatch/$div/$mod`,
// lint-clean under -Wall, slang --std 1800-2017 -Werror, and Yosys.
//
// Active negative-control mutants (NEVER defined in shipping builds):
//   - MOSAIC_UVRF_MUTANT_ALIAS_NATIVE_FV     : aliases native scalar FP onto v-regs
//   - MOSAIC_UVRF_MUTANT_CLOBBER_KEEP128     : zeroes upper bits under UP_KEEP_128
//   - MOSAIC_UVRF_MUTANT_SKIP_CKPT_RESTORE   : skips RAT/free-list ckpt restore
//   - MOSAIC_UVRF_MUTANT_P3B_E_CLOBBERS_X87  : routes e0..e7 mirror to 0..7 in v3.1
//   - MOSAIC_UVRF_MUTANT_P3B_DROP_EXP15      : drops f8/f9 packed exp15 restore
//   - MOSAIC_UVRF_MUTANT_P3B_MMX_NO_FFFF     : skips 16'hFFFF hi16 on media write
//   - MOSAIC_UVRF_MUTANT_P3B_HISTATE_LEAK    : leaks dirty upper bits on CLEAN_ZERO
// ============================================================================

`ifndef MOSAIC_UVRF_SV_
`define MOSAIC_UVRF_SV_

`resetall
`default_nettype none
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*rd0_hi16_o*"
lint_off -rule PINMISSING -file "*" -match "*rd0_hi_state_o*"
lint_off -rule PINMISSING -file "*" -match "*rd1_hi16_o*"
lint_off -rule PINMISSING -file "*" -match "*rd1_hi_state_o*"
lint_off -rule PINMISSING -file "*" -match "*st_hi16_arch_o*"
`verilog
`endif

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
    localparam int unsigned FCNT_W             = $clog2(ENTRIES + 1),
    localparam int unsigned F89_SLOTS          = 4,
    localparam int unsigned F89_W              = (F89_SLOTS <= 1) ? 1 : $clog2(F89_SLOTS),
    localparam int unsigned FREE_GRP_W         = 8,
    localparam int unsigned FREE_GRPS          = (ENTRIES + FREE_GRP_W - 1) / FREE_GRP_W,
    localparam int unsigned FREE_P_LVL         = (FREE_GRPS <= 1) ? 1 : $clog2(FREE_GRPS)
) (
    input  logic                                clk_i,
    input  logic                                rst_n_i,

    // Dual-mode selector: 0 = Native independent FP/VEC, 1 = Unified Guest Mode
    input  logic                                overlay_fp_vec_i,
    // v3.1 zero-kernel-patch partition enable (0 = legacy v4.0, 1 = f0..f7/f8..f9/f16..f23)
    input  logic                                v31_partition_en_i    = 1'b0,

    // --------------------------------------------------------- Rename & Lookup
    input  logic [LANES-1:0]                    alloc_req_i,
    input  logic [LANES-1:0][ARCH_W-1:0]        alloc_arch_i,
    input  logic [LANES-1:0]                    alloc_is_vec_i,
    input  logic [LANES-1:0]                    alloc_is_ext_mirror_i = '0,
    input  logic [LANES-1:0]                    alloc_is_fp80_bank_i  = '0,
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
    input  logic [3*LANES-1:0]                  rs_is_fp80_bank_i     = '0,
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
    input  logic [COMMIT_LANES-1:0]             commit_is_fp80_bank_i  = '0,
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
    output logic [15:0]                         rd0_hi16_o,
    output logic [1:0]                          rd0_hi_state_o,

    input  logic                                rd1_valid_i           = 1'b0,
    input  logic [TAG_W-1:0]                    rd1_tag_i             = '0,
    output logic                                rd1_ready_o,
    output logic                                rd1_rsp_valid_o,
    output logic [UVRF_W-1:0]                   rd1_rsp_data_o,
    output logic [15:0]                         rd1_hi16_o,
    output logic [1:0]                          rd1_hi_state_o,

    // Direct architectural e0..e7 mirror read port (f0..f7 legacy / f16..f23 v3.1)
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
    input  logic [15:0]                         wb0_hi16_i            = 16'd0,
    input  logic                                wb0_is_fp80_i         = 1'b0,
    input  logic                                wb0_is_mmx_i          = 1'b0,
    output logic                                wb0_ready_o,

    input  logic                                wb1_valid_i           = 1'b0,
    input  logic [TAG_W-1:0]                    wb1_tag_i             = '0,
    input  logic [TAG_W-1:0]                    wb1_old_tag_i         = '0,
    input  logic [UVRF_W-1:0]                   wb1_data_i            = '0,
    input  logic [1:0]                          wb1_upper_mode_i      = 2'b00,
    input  logic [1:0]                          wb1_width_i           = 2'b11,
    input  logic                                wb1_old_data_valid_i  = 1'b0,
    input  logic [UVRF_W-1:0]                   wb1_old_data_i        = '0,
    input  logic [15:0]                         wb1_hi16_i            = 16'd0,
    input  logic                                wb1_is_fp80_i         = 1'b0,
    input  logic                                wb1_is_mmx_i          = 1'b0,
    output logic                                wb1_ready_o,

    // Direct architectural e0..e7 mirror write port (f0..f7 legacy / f16..f23 v3.1)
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
    output logic [ARCH_REGS-1:0][TAG_W-1:0]     cmt_rat_o,
    output logic [7:0][15:0]                    st_hi16_arch_o
`ifdef FORMAL
    ,
    input  logic [TAG_W-1:0]                    f_watch_tag_i,
    output logic [UVRF_W-1:0]                   f_watch_sram_data_o,
    output logic [UVRF_W-1:0]                   f_watch_sram_raw_o,
    output logic [ENTRIES-1:0]                  f_cmt_owned_o,
    output logic [ENTRIES-1:0]                  f_data_valid_o,
    output logic [ENTRIES-1:0][1:0]             f_hi_state_o,
    output logic [ENTRIES-1:0][15:0]            f_fp80_hi16_o,
    output logic [7:0]                          f_st_restored_o,
    output logic [F89_SLOTS-1:0]                f_f89_v_o,
    output logic [F89_SLOTS-1:0][TAG_W-1:0]     f_f89_tag_o,
    output logic [F89_SLOTS-1:0][63:0]          f_f89_data_o,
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

    // Per-entry 2-bit upper-lane state encoding
    localparam logic [1:0] HI_CLEAN_ZERO = 2'b00;
    localparam logic [1:0] HI_NAN_BOX    = 2'b01;
    localparam logic [1:0] HI_LIVE_VEC   = 2'b10;
    localparam logic [1:0] HI_FP80_EXT   = 2'b11;

    localparam int unsigned SLICES       = UVRF_W / 128;
    localparam bit          HAS_V31_PART = (ARCH_HALF >= 32);
    localparam logic [UV_IDX_W-1:0] V31_MIRROR_BASE = HAS_V31_PART ? UV_IDX_W'(16) : '0;
    localparam logic [UV_IDX_W-1:0] V31_F8_IDX      = HAS_V31_PART ? UV_IDX_W'(8)  : '0;
    localparam logic [UV_IDX_W-1:0] V31_F9_IDX      = HAS_V31_PART ? UV_IDX_W'(9)  : '0;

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

`ifdef MOSAIC_UVRF_MUTANT_P3B_E_CLOBBERS_X87
    localparam bit MUT_P3B_E_CLOBBERS_X87 = 1'b1;
`else
    localparam bit MUT_P3B_E_CLOBBERS_X87 = 1'b0;
`endif

`ifdef MOSAIC_UVRF_MUTANT_P3B_DROP_EXP15
    localparam bit MUT_P3B_DROP_EXP15     = 1'b1;
`else
    localparam bit MUT_P3B_DROP_EXP15     = 1'b0;
`endif

`ifdef MOSAIC_UVRF_MUTANT_P3B_MMX_NO_FFFF
    localparam bit MUT_P3B_MMX_NO_FFFF    = 1'b1;
`else
    localparam bit MUT_P3B_MMX_NO_FFFF    = 1'b0;
`endif

`ifdef MOSAIC_UVRF_MUTANT_P3B_HISTATE_LEAK
    localparam bit MUT_P3B_HISTATE_LEAK   = 1'b1;
`else
    localparam bit MUT_P3B_HISTATE_LEAK   = 1'b0;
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
        // 6-stage 3:2 Wallace CSA popcount reduces at most 19 groups (ENTRIES <= 152) to <= 2 terms
        if (FREE_GRPS > 19) begin : g_bad_free_grps
            mosaic_uvrf_contract_violation u_bad_free_grps ();
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Pure Combinational Helpers (Zero $div/$mod)
    // -------------------------------------------------------------------------
    wire v31_part_en_c = HAS_V31_PART && v31_partition_en_i;

    function automatic logic [UV_IDX_W-1:0] route_uv_idx(
        input logic              overlay_en,
        input logic              v31_part_en,
        input logic              is_vec,
        input logic              is_ext_mirror,
        input logic              is_fp80_bank,
        input logic [ARCH_W-1:0] arch_idx
    );
        begin
            if (overlay_en) begin
                if (is_ext_mirror) begin
                    if (v31_part_en && !MUT_P3B_E_CLOBBERS_X87) begin
                        // v3.1 Partition: persistent e0..e7 mirror -> uv_rat[16..23] (f16..f23)
                        route_uv_idx = V31_MIRROR_BASE | {{(UV_IDX_W-3){1'b0}}, arch_idx[2:0]};
                    end else begin
                        // Legacy v4.0: persistent e0..e7 mirror -> uv_rat[0..7] (f0..f7)
                        route_uv_idx = {{(UV_IDX_W-3){1'b0}}, arch_idx[2:0]};
                    end
                end else if (v31_part_en && is_fp80_bank) begin
                    // v3.1 Partition: extended 80b FP / packed 64b media -> uv_rat[0..7] (f0..f7)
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

    function automatic logic [F89_W:0] ffs_f89(input logic [F89_SLOTS-1:0] mask_in);
        logic             found_v;
        logic [F89_W-1:0] idx_v;
        begin
            found_v = 1'b0;
            idx_v   = '0;
            for (int unsigned s = 0; s < F89_SLOTS; s = s + 1) begin
                if (!found_v && mask_in[s]) begin
                    found_v = 1'b1;
                    idx_v   = F89_W'(s);
                end
            end
            ffs_f89 = {found_v, idx_v};
        end
    endfunction

    // 4-bit thermometer saturated addition: min(4, count(a) + count(b))
    function automatic logic [3:0] th_add(input logic [3:0] a, input logic [3:0] b);
        begin
            th_add[0] = a[0] | b[0];
            th_add[1] = a[1] | (a[0] & b[0]) | b[1];
            th_add[2] = a[2] | (a[1] & b[0]) | (a[0] & b[1]) | b[2];
            th_add[3] = a[3] | (a[2] & b[0]) | (a[1] & b[1]) | (a[0] & b[2]) | b[3];
        end
    endfunction

    // Direct 4-comparator tag reclamation check (avoids 7->96 decode + 96:1 mux on wbuf_v/f89_v)
    function automatic logic tag_is_reclaimed_fn(
        input logic [TAG_W-1:0]                     tag_in,
        input logic                                 flush_en,
        input logic                                 restore_en,
        input logic [ENTRIES-1:0]                   free_m,
        input logic [ENTRIES-1:0]                   owned_m,
        input logic [ENTRIES-1:0]                   rytags_m,
        input logic [COMMIT_LANES-1:0]              cmt_eff,
        input logic [COMMIT_LANES-1:0]              cmt_frees,
        input logic [COMMIT_LANES-1:0][TAG_W-1:0]   cmt_old_t,
        input logic [COMMIT_LANES-1:0][TAG_W-1:0]   cmt_new_t
    );
        logic owned_v;
        logic ret_v;
        begin
            owned_v = owned_m[tag_in];
            ret_v   = 1'b0;
            for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                if (cmt_frees[k] && (cmt_old_t[k] == tag_in)) begin
                    owned_v = 1'b0;
                    ret_v   = 1'b1;
                end
                if (cmt_eff[k] && (cmt_new_t[k] == tag_in)) begin
                    owned_v = 1'b1;
                end
            end
            if (flush_en) begin
                tag_is_reclaimed_fn = !free_m[tag_in] && !owned_v;
            end else if (restore_en && !MUT_SKIP_CKPT_RESTORE) begin
                tag_is_reclaimed_fn = ret_v || (rytags_m[tag_in] && !owned_v);
            end else begin
                tag_is_reclaimed_fn = ret_v;
            end
        end
    endfunction

    function automatic logic tag_in_range(input logic [TAG_W-1:0] tag_in);
        begin
            tag_in_range = ({1'b0, tag_in} < (TAG_W + 1)'(ENTRIES));
        end
    endfunction

    // Since ENTRIES == 2 * BANK_DEPTH (even), row < BANK_DEPTH iff tag < ENTRIES (decouples tag[0]!)
    function automatic logic row_in_range(input logic [ROW_W-1:0] row_in);
        begin
            row_in_range = ({1'b0, row_in} < (ROW_W + 1)'(BANK_DEPTH));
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

    function automatic logic [1:0] calc_wb_hi_state(
        input logic       fp16_nanbox_in,
        input logic [1:0] upper_mode_in,
        input logic [1:0] width_in,
        input logic       is_fp80_in,
        input logic       is_mmx_in
    );
        begin
            if (is_fp80_in) begin
                calc_wb_hi_state = HI_FP80_EXT;
            end else if (is_mmx_in) begin
                calc_wb_hi_state = HI_CLEAN_ZERO;
            end else if (upper_mode_in == UP_KEEP_128) begin
                calc_wb_hi_state = HI_LIVE_VEC;
            end else if (upper_mode_in == UP_RV_NANBOX) begin
                if (width_in == W_32) begin
                    calc_wb_hi_state = HI_NAN_BOX;
                end else if (width_in == W_64) begin
                    calc_wb_hi_state = fp16_nanbox_in ? HI_NAN_BOX : HI_CLEAN_ZERO;
                end else begin
                    calc_wb_hi_state = HI_LIVE_VEC;
                end
            end else begin
                if ((width_in == W_32) || (width_in == W_64)) begin
                    calc_wb_hi_state = HI_CLEAN_ZERO;
                end else begin
                    calc_wb_hi_state = HI_LIVE_VEC;
                end
            end
        end
    endfunction

    function automatic logic needs_internal_rmw(
        input logic       valid_in,
        input logic [1:0] upper_mode_in,
        input logic [1:0] width_in,
        input logic       old_data_valid_in,
        input logic       is_fp80_in,
        input logic       is_mmx_in
    );
        logic partial_w;
        begin
            partial_w = (width_in == W_32) || (width_in == W_64) ||
                        ((width_in == W_128) && (UVRF_W > 128));
            needs_internal_rmw = valid_in && !is_fp80_in && !is_mmx_in &&
                                 (upper_mode_in == UP_KEEP_128) &&
                                 !old_data_valid_in && partial_w;
        end
    endfunction

    // -------------------------------------------------------------------------
    // Architectural State: RAT, Free-List, Checkpoints, Valid/Ready & Hi-State
    // -------------------------------------------------------------------------
    logic [ARCH_REGS-1:0][TAG_W-1:0]       spec_rat_q;
    logic [ARCH_REGS-1:0][TAG_W-1:0]       cmt_rat_q;
    logic [ENTRIES-1:0]                    free_mask_q;
    logic [ENTRIES-1:0]                    cmt_owned_q;
    logic [ENTRIES-1:0]                    prf_ready_q;
    logic [ENTRIES-1:0]                    data_valid_q;

    // Phase 3B asymmetric 4-lane state: per-tag 2-bit hi_state + 16-bit FP80 sideband
    logic [ENTRIES-1:0][1:0]               hi_state_q;
    logic [ENTRIES-1:0][15:0]              fp80_hi16_q;
    // Compact architectural 8 x 16b FP80 {sign, exp15} table + 8b native-restore overlay mask
    logic [7:0][15:0]                      st_hi16_arch_q;
    logic [7:0]                            st_restored_q;
    // Speculative f8/f9 staging buffer (committed-only unpack into st_hi16_arch_q)
    logic [F89_SLOTS-1:0]                  f89_v_q;
    logic [F89_SLOTS-1:0][TAG_W-1:0]       f89_tag_q;
    logic [F89_SLOTS-1:0][63:0]            f89_data_q;

    logic [NUM_BR_CKPT-1:0]                ckpt_valid_q;
    logic [NUM_BR_CKPT-1:0][ARCH_REGS-1:0][TAG_W-1:0] ckpt_spec_rat_q;
    logic [NUM_BR_CKPT-1:0][ENTRIES-1:0]   ckpt_younger_mask_q;
    logic [NUM_BR_CKPT-1:0][NUM_BR_CKPT-1:0] ckpt_younger_ckpts_q;

    // 1-entry per-bank write-coalescing/defer buffer (`wbuf`)
    logic [1:0]                            wbuf_v_q;
    logic [1:0][ROW_W-1:0]                 wbuf_row_q;
    logic [1:0][UVRF_W-1:0]                wbuf_data_q;
    logic [1:0]                            wbuf_hi_live_q;

    // 1-entry internal RMW stage for `UP_KEEP_128` without external old_data
    logic                                  rmw_pend_q;
    logic [TAG_W-1:0]                      rmw_tag_q;
    logic [UVRF_W-1:0]                     rmw_wdata_q;
    logic [1:0]                            rmw_width_q;
    logic                                  rmw_old_use_sram_q;
    logic                                  rmw_old_bank_q;
    logic                                  rmw_old_hi_live_q;
    logic [UVRF_W-1:0]                     rmw_old_byp_data_q;

    // 1-cycle synchronous read response pipeline registers
    logic                                  rd0_rsp_v_q;
    logic                                  rd0_rsp_use_sram_q;
    logic                                  rd0_rsp_bank_q;
    logic                                  rd0_rsp_hi_live_q;
    logic [1:0]                            rd0_rsp_hi_state_q;
    logic [15:0]                           rd0_rsp_hi16_q;
    logic [UVRF_W-1:0]                     rd0_rsp_byp_q;

    logic                                  rd1_rsp_v_q;
    logic                                  rd1_rsp_use_sram_q;
    logic                                  rd1_rsp_bank_q;
    logic                                  rd1_rsp_hi_live_q;
    logic [1:0]                            rd1_rsp_hi_state_q;
    logic [15:0]                           rd1_rsp_hi16_q;
    logic [UVRF_W-1:0]                     rd1_rsp_byp_q;

    logic                                  mirror_rsp_v_q;
    logic                                  mirror_rsp_use_sram_q;
    logic                                  mirror_rsp_bank_q;
    logic [63:0]                           mirror_rsp_byp_q;

    // Bank 1RW SRAM read outputs
    logic [1:0][UVRF_W-1:0]                sram_q_w;

    // Bank-split aliases (0 extra FFs: moves bank bit [0] from bottom to top of 48:1 muxes!)
    logic [BANK_DEPTH-1:0]                 free_b0_w;
    logic [BANK_DEPTH-1:0]                 free_b1_w;
    logic [BANK_DEPTH-1:0]                 prdy_b0_w;
    logic [BANK_DEPTH-1:0]                 prdy_b1_w;
    logic [BANK_DEPTH-1:0]                 dval_b0_w;
    logic [BANK_DEPTH-1:0]                 dval_b1_w;
    logic [BANK_DEPTH-1:0][1:0]            hist_b0_w;
    logic [BANK_DEPTH-1:0][1:0]            hist_b1_w;

    always_comb begin : comb_bank_split_aliases
        for (int unsigned r = 0; r < BANK_DEPTH; r = r + 1) begin
            free_b0_w[r] = free_mask_q[2 * r];
            free_b1_w[r] = free_mask_q[2 * r + 1];
            prdy_b0_w[r] = prf_ready_q[2 * r];
            prdy_b1_w[r] = prf_ready_q[2 * r + 1];
            dval_b0_w[r] = data_valid_q[2 * r];
            dval_b1_w[r] = data_valid_q[2 * r + 1];
            hist_b0_w[r] = hi_state_q[2 * r];
            hist_b1_w[r] = hi_state_q[2 * r + 1];
        end
    end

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
                                           v31_part_en_c,
                                           commit_is_vec_i[k],
                                           commit_is_ext_mirror_i[k],
                                           commit_is_fp80_bank_i[k],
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
    // Parallel Lowest-4 Free-Tag Selector (Kogge-Stone Thermometer Prefix)
    //   100% bit-exact identical to 4x serial ffs_free(free_mask_q), in O(log N)
    //   depth (~12 gates from FF free_mask_q, zero input-port dependency!).
    // -------------------------------------------------------------------------
    logic [LANES-1:0]                      pick_v_c;
    logic [LANES-1:0][TAG_W-1:0]           pick_tag_c;
    logic [LANES-1:0][ENTRIES-1:0]         pick_mask_c;

    always_comb begin : comb_free_pick
        logic [FREE_GRPS-1:0][3:0]         grp_th_v;
        logic [FREE_GRPS-1:0][3:0][7:0]    loc_oh_v;
        logic [FREE_GRPS-1:0][3:0][2:0]    loc_idx_v;
        logic [FREE_P_LVL:0][FREE_GRPS-1:0][3:0] gp_v;
        logic [FREE_GRPS-1:0][3:0]         g_inc_v;
        logic [FREE_GRPS-1:0][3:0]         g_exc_v;

        grp_th_v    = '0;
        loc_oh_v    = '0;
        loc_idx_v   = '0;
        gp_v        = '0;
        pick_v_c    = '0;
        pick_tag_c  = '0;
        pick_mask_c = '0;

        // Stage 1: Per-byte (8-bit) parallel prefix & local rank 0..3 one-hot/index
        for (int unsigned g = 0; g < FREE_GRPS; g = g + 1) begin
            logic [7:0]       byte_v;
            logic [7:0][3:0]  s0_v, s1_v, s2_v, s3_v;

            byte_v = 8'd0;
            for (int unsigned b = 0; b < 8; b = b + 1) begin
                if ((g * 8 + b) < ENTRIES) begin
                    byte_v[b] = free_mask_q[g * 8 + b];
                end
            end

            for (int unsigned i = 0; i < 8; i = i + 1) begin
                s0_v[i] = {3'b000, byte_v[i]};
            end
            for (int unsigned i = 0; i < 8; i = i + 1) begin
                s1_v[i] = (i >= 1) ? th_add(s0_v[i - 1], s0_v[i]) : s0_v[i];
            end
            for (int unsigned i = 0; i < 8; i = i + 1) begin
                s2_v[i] = (i >= 2) ? th_add(s1_v[i - 2], s1_v[i]) : s1_v[i];
            end
            for (int unsigned i = 0; i < 8; i = i + 1) begin
                s3_v[i] = (i >= 4) ? th_add(s2_v[i - 4], s2_v[i]) : s2_v[i];
            end

            // Direct balanced tree for group thermometer count (decouples Stage 2 from s3[0..6] fanout)
            begin
                logic [3:0] p01_v, p23_v, p45_v, p67_v, n0_v, n1_v;
                p01_v = {2'b00, byte_v[0] & byte_v[1], byte_v[0] | byte_v[1]};
                p23_v = {2'b00, byte_v[2] & byte_v[3], byte_v[2] | byte_v[3]};
                p45_v = {2'b00, byte_v[4] & byte_v[5], byte_v[4] | byte_v[5]};
                p67_v = {2'b00, byte_v[6] & byte_v[7], byte_v[6] | byte_v[7]};
                n0_v  = th_add(p01_v, p23_v);
                n1_v  = th_add(p45_v, p67_v);
                grp_th_v[g] = th_add(n0_v, n1_v);
            end
            for (int unsigned i = 0; i < 8; i = i + 1) begin
                logic [3:0] prev_th_v;
                prev_th_v = (i == 0) ? 4'b0000 : s3_v[i - 1];
                loc_oh_v[g][0][i] = byte_v[i] && !prev_th_v[0];
                loc_oh_v[g][1][i] = byte_v[i] &&  prev_th_v[0] && !prev_th_v[1];
                loc_oh_v[g][2][i] = byte_v[i] &&  prev_th_v[1] && !prev_th_v[2];
                loc_oh_v[g][3][i] = byte_v[i] &&  prev_th_v[2] && !prev_th_v[3];
            end
            for (int unsigned lr = 0; lr < 4; lr = lr + 1) begin
                loc_idx_v[g][lr][0] = loc_oh_v[g][lr][1] | loc_oh_v[g][lr][3] |
                                      loc_oh_v[g][lr][5] | loc_oh_v[g][lr][7];
                loc_idx_v[g][lr][1] = loc_oh_v[g][lr][2] | loc_oh_v[g][lr][3] |
                                      loc_oh_v[g][lr][6] | loc_oh_v[g][lr][7];
                loc_idx_v[g][lr][2] = loc_oh_v[g][lr][4] | loc_oh_v[g][lr][5] |
                                      loc_oh_v[g][lr][6] | loc_oh_v[g][lr][7];
            end
            gp_v[0][g] = grp_th_v[g];
        end

        // Stage 2: Kogge-Stone saturated prefix across groups
        for (int unsigned lvl = 0; lvl < FREE_P_LVL; lvl = lvl + 1) begin
            int unsigned step_v;
            step_v = 1 << lvl;
            for (int unsigned g = 0; g < FREE_GRPS; g = g + 1) begin
                if (g >= step_v) begin
                    gp_v[lvl + 1][g] = th_add(gp_v[lvl][g - step_v], gp_v[lvl][g]);
                end else begin
                    gp_v[lvl + 1][g] = gp_v[lvl][g];
                end
            end
        end

        for (int unsigned g = 0; g < FREE_GRPS; g = g + 1) begin
            g_inc_v[g] = gp_v[FREE_P_LVL][g];
            g_exc_v[g] = (g == 0) ? 4'b0000 : gp_v[FREE_P_LVL][g - 1];
        end

        // Stage 3: One-hot group hit -> parallel global rank 0..LANES-1 tag & mask
        for (int unsigned r = 0; r < LANES; r = r + 1) begin
            pick_v_c[r] = g_inc_v[FREE_GRPS - 1][r];
            for (int unsigned g = 0; g < FREE_GRPS; g = g + 1) begin
                logic       hit_v;
                logic       exc0_v, exc1_v, exc2_v;
                logic [2:0] sel_idx_v;
                logic [7:0] sel_oh_v;

                hit_v  = !g_exc_v[g][r] && g_inc_v[g][r];
                exc0_v = !g_exc_v[g][0];
                exc1_v =  g_exc_v[g][0] && !g_exc_v[g][1];
                exc2_v =  g_exc_v[g][1] && !g_exc_v[g][2];

                if (r == 0) begin
                    sel_idx_v = loc_idx_v[g][0];
                    sel_oh_v  = loc_oh_v[g][0];
                end else if (r == 1) begin
                    sel_idx_v = exc0_v ? loc_idx_v[g][1] : loc_idx_v[g][0];
                    sel_oh_v  = exc0_v ? loc_oh_v[g][1]  : loc_oh_v[g][0];
                end else if (r == 2) begin
                    sel_idx_v = exc0_v ? loc_idx_v[g][2]
                              : (exc1_v ? loc_idx_v[g][1] : loc_idx_v[g][0]);
                    sel_oh_v  = exc0_v ? loc_oh_v[g][2]
                              : (exc1_v ? loc_oh_v[g][1]  : loc_oh_v[g][0]);
                end else begin
                    sel_idx_v = exc0_v ? loc_idx_v[g][3]
                              : (exc1_v ? loc_idx_v[g][2]
                              : (exc2_v ? loc_idx_v[g][1] : loc_idx_v[g][0]));
                    sel_oh_v  = exc0_v ? loc_oh_v[g][3]
                              : (exc1_v ? loc_oh_v[g][2]
                              : (exc2_v ? loc_oh_v[g][1]  : loc_oh_v[g][0]));
                end

                if (hit_v) begin
                    pick_tag_c[r] = pick_tag_c[r] |
                                    (TAG_W'(g * 8) | {{(TAG_W-3){1'b0}}, sel_idx_v});
                    for (int unsigned b = 0; b < 8; b = b + 1) begin
                        if ((g * 8 + b) < ENTRIES) begin
                            pick_mask_c[r][g * 8 + b] = sel_oh_v[b];
                        end
                    end
                end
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
    logic [ARCH_REGS-1:0][TAG_W-1:0]       ckpt_save_rat_c;
    logic [ENTRIES-1:0]                    ckpt_save_ytags_c;
    logic [ENTRIES-1:0]                    reclaim_mask_c;
    logic [LANES-1:0]                      alloc_f89_en_c;
    logic [LANES-1:0][F89_W-1:0]           alloc_f89_slot_c;

    // Computed below in Level 1 writeback arbitration; forward-declared for wakeup
    logic [ENTRIES-1:0]                    wb_commit_mask_c;
    logic                                  mirror_wr_fire_c;
    logic [1:0]                            bw_en_c;
    logic [1:0][ROW_W-1:0]                 bw_row_c;
    logic [1:0]                            w0_gnt_c;
    logic [1:0]                            w1_gnt_c;
    logic [1:0]                            w2_gnt_c;
    logic [1:0]                            w3_gnt_c;
    logic [ROW_W-1:0]                      rmw_drain_row_c;
    logic [ROW_W-1:0]                      wb0_row_c;
    logic [ROW_W-1:0]                      wb1_row_c;
    logic [ROW_W-1:0]                      mir_wrow_c;

    always_comb begin : comb_alloc
        logic [ENTRIES-1:0]                  take_v;
        logic [LANES-1:0][ENTRIES-1:0]       per_lane_take_v;
        logic [F89_SLOTS-1:0]                f89_avail_v;
        logic                                fit_v;
        logic                                any_req_v;
        logic [F89_W:0]                      ffs_f89_v;
        logic                                is_f89_lane_v;
        logic [LANES-1:0][1:0]               req_pre_v;
        logic [2:0]                          tot_req_v;

        take_v           = '0;
        per_lane_take_v  = '0;
        f89_avail_v      = ~f89_v_q;
        fit_v            = 1'b1;
        any_req_v        = 1'b0;
        ffs_f89_v        = '0;
        is_f89_lane_v    = 1'b0;
        req_pre_v        = '0;
        tot_req_v        = 3'd0;
        alloc_new_tag_c  = '0;
        alloc_old_tag_c  = '0;
        alloc_f89_en_c   = '0;
        alloc_f89_slot_c = '0;

        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            alloc_uv_idx_c[k]  = route_uv_idx(overlay_fp_vec_i,
                                              v31_part_en_c,
                                              alloc_is_vec_i[k],
                                              alloc_is_ext_mirror_i[k],
                                              alloc_is_fp80_bank_i[k],
                                              alloc_arch_i[k]);
            alloc_eff_req_c[k] = alloc_req_i[k] &&
                                 !(alloc_is_ext_mirror_i[k] && !overlay_fp_vec_i);
        end

        // Parallel prefix counts of alloc_eff_req_c (depth <= 2 gates)
        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            req_pre_v[k] = 2'd0;
            for (int unsigned j = 0; j < k; j = j + 1) begin
                req_pre_v[k] = req_pre_v[k] + {1'b0, alloc_eff_req_c[j]};
            end
            tot_req_v = tot_req_v + {2'b00, alloc_eff_req_c[k]};
        end
        any_req_v = |alloc_eff_req_c;

        // Single parallel free-list fit check from total request count
        if (tot_req_v > 3'd0) begin
            fit_v = pick_v_c[LANE_W'(tot_req_v - 3'd1)];
        end

        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            is_f89_lane_v = !overlay_fp_vec_i && v31_part_en_c &&
                            ((alloc_uv_idx_c[k] == V31_F8_IDX) ||
                             (alloc_uv_idx_c[k] == V31_F9_IDX));
            if (alloc_eff_req_c[k]) begin
                if (pick_v_c[req_pre_v[k][LANE_W-1:0]]) begin
                    alloc_new_tag_c[k] = pick_tag_c[req_pre_v[k][LANE_W-1:0]];
                    take_v             = take_v | pick_mask_c[req_pre_v[k][LANE_W-1:0]];
                    per_lane_take_v[k] = pick_mask_c[req_pre_v[k][LANE_W-1:0]];
                end
                if (is_f89_lane_v) begin
                    ffs_f89_v = ffs_f89(f89_avail_v);
                    if (ffs_f89_v[F89_W]) begin
                        alloc_f89_en_c[k]                 = 1'b1;
                        alloc_f89_slot_c[k]               = ffs_f89_v[F89_W-1:0];
                        f89_avail_v[ffs_f89_v[F89_W-1:0]] = 1'b0;
                    end else begin
                        fit_v = 1'b0;
                    end
                end
            end
        end

        // Parallel old-tag lookup with intra-group WAW bypass (1x 64:1 mux, not 4x serial!)
        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            alloc_old_tag_c[k] = spec_rat_q[alloc_uv_idx_c[k]];
            for (int unsigned j = 0; j < k; j = j + 1) begin
                if (alloc_eff_req_c[j] && (alloc_uv_idx_c[j] == alloc_uv_idx_c[k])) begin
                    alloc_old_tag_c[k] = alloc_new_tag_c[j];
                end
            end
        end

        alloc_fit_c       = fit_v;
        alloc_fire_c      = any_req_v && !alloc_blocked_c && fit_v;
        alloc_take_mask_c = alloc_fire_c ? take_v : '0;

        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            alloc_acc_c[k] = alloc_fire_c && alloc_eff_req_c[k];
        end

        // Direct flat speculative post-alloc & checkpoint RAT using alloc_eff_req_c
        // (computed in parallel with alloc_fit_c / alloc_blocked_c; gated by alloc_fire_c at FF!)
        for (int unsigned a = 0; a < ARCH_REGS; a = a + 1) begin
            alloc_post_rat_c[a] = spec_rat_q[a];
            ckpt_save_rat_c[a]  = spec_rat_q[a];
            for (int unsigned k = 0; k < LANES; k = k + 1) begin
                if (alloc_eff_req_c[k] && (alloc_uv_idx_c[k] == UV_IDX_W'(a))) begin
                    alloc_post_rat_c[a] = alloc_new_tag_c[k];
                    if (!ckpt_save_at_lane_en_i || (LANE_W'(k) <= ckpt_save_lane_i)) begin
                        ckpt_save_rat_c[a] = alloc_new_tag_c[k];
                    end
                end
            end
        end

        ckpt_save_ytags_c = '0;
        for (int unsigned k = 0; k < LANES; k = k + 1) begin
            if (alloc_eff_req_c[k] && ckpt_save_at_lane_en_i && (LANE_W'(k) > ckpt_save_lane_i)) begin
                ckpt_save_ytags_c = ckpt_save_ytags_c | per_lane_take_v[k];
            end
        end
    end

    // Source lookup with zero-duplication 8-entry sub-bank RAT mux, intra-group RAW bypass & wakeup
    always_comb begin : comb_rs_lookup
        for (int unsigned s = 0; s < 3 * LANES; s = s + 1) begin
            logic [UV_IDX_W-1:0] s_uv;
            logic [ARCH_W-1:0]   lo_arch_v;
            logic [TAG_W-1:0]    lo_t_v, hi_t_v;
            logic                use_hi_v;
            logic [TAG_W-1:0]    spec_t_v;
            logic [ROW_W-1:0]    spec_r_v;
            logic                spec_rdy_v;
            logic                rs_bw_hit_v;
            logic [TAG_W-1:0]    t_v;
            logic                byp_v;
            int unsigned         lane_s;

            lane_s   = s / 3;
            s_uv     = route_uv_idx(overlay_fp_vec_i,
                                    v31_part_en_c,
                                    rs_is_vec_i[s],
                                    rs_is_ext_mirror_i[s],
                                    rs_is_fp80_bank_i[s],
                                    rs_arch_i[s]);

            // Low-half index collapses f0..f7 (e0..e7 / ST0..7) & f16..f23 (v3.1 e0..e7)
            // directly into the single 32:1 low-half mux (zero duplicate e0/e16 muxes!)
            lo_arch_v = rs_arch_i[s];
            if (overlay_fp_vec_i) begin
                lo_arch_v = (rs_is_ext_mirror_i[s] && v31_part_en_c && !MUT_P3B_E_CLOBBERS_X87)
                          ? ARCH_W'(V31_MIRROR_BASE | {{(UV_IDX_W-3){1'b0}}, rs_arch_i[s][2:0]})
                          : ARCH_W'(rs_arch_i[s][2:0]);
            end
            lo_t_v     = spec_rat_q[{1'b0, lo_arch_v}];
            hi_t_v     = spec_rat_q[{1'b1, rs_arch_i[s]}];
            use_hi_v   = overlay_fp_vec_i
                       ? (!rs_is_ext_mirror_i[s] && !(v31_part_en_c && rs_is_fp80_bank_i[s]))
                       : (MUT_ALIAS_NATIVE_FV || rs_is_vec_i[s]);
            spec_t_v   = use_hi_v ? hi_t_v : lo_t_v;
            spec_r_v   = tag_row(spec_t_v);
            spec_rdy_v = spec_t_v[0] ? prdy_b1_w[spec_r_v] : prdy_b0_w[spec_r_v];

            t_v      = spec_t_v;
            byp_v    = 1'b0;
            for (int unsigned j = 0; j < LANES; j = j + 1) begin
                if ((j < lane_s) && alloc_acc_c[j] && (alloc_uv_idx_c[j] == s_uv)) begin
                    t_v   = alloc_new_tag_c[j];
                    byp_v = 1'b1;
                end
            end
            rs_bw_hit_v = (w0_gnt_c[spec_t_v[0]] && (rmw_drain_row_c == spec_r_v)) ||
                          (w1_gnt_c[spec_t_v[0]] && (wb0_row_c       == spec_r_v)) ||
                          (w2_gnt_c[spec_t_v[0]] && (wb1_row_c       == spec_r_v)) ||
                          (w3_gnt_c[spec_t_v[0]] && (mir_wrow_c      == spec_r_v));

            rs_ptag_o[s]   = t_v;
            rs_bypass_o[s] = byp_v;
            rs_ready_o[s]  = !byp_v && (spec_rdy_v || rs_bw_hit_v);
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
    logic [UVRF_W-1:0]        wb0_fmt_data_c;
    logic [UVRF_W-1:0]        wb1_fmt_data_c;
    logic [1:0]               wb0_eff_hi_state_c;
    logic [1:0]               wb1_eff_hi_state_c;
    logic [15:0]              wb0_eff_hi16_c;
    logic [15:0]              wb1_eff_hi16_c;
    logic                     wb0_direct_acc_c;
    logic                     wb1_direct_acc_c;

    logic                     mirror_wr_req_c;
    logic                     mir_wdiff_wbuf_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [UV_IDX_W-1:0]      mirror_w_uv_idx_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [TAG_W-1:0]         mirror_wtag_c;
    logic [UVRF_W-1:0]        mirror_wdata_ext_c;

    logic [1:0][UVRF_W-1:0]   bw_data_c;
    logic [1:0][1:0]          bw_hi_state_c;
    logic [1:0][15:0]         bw_hi16_c;
    logic [1:0]               bw_hi_live_c;
    logic [1:0]               bw_diff_wbuf_c;
    logic [1:0]               wbuf_kill_c;

    always_comb begin : comb_lvl1_wr_arb
        logic             wb0_want_rmw_v;
        logic             wb1_want_rmw_v;
        logic             rmw_ok_b0_v, rmw_ok_b1_v;
        logic             wb0_ok_b0_v, wb0_ok_b1_v;
        logic             wb1_ok_b0_v, wb1_ok_b1_v;
        logic [1:0]       w0_req_b_v, w1_req_b_v, w2_req_b_v, w3_req_b_v;
        logic [UVRF_W-1:0] rmw_sram_masked_v;

        wb0_want_rmw_v = needs_internal_rmw(wb0_valid_i, wb0_upper_mode_i, wb0_width_i,
                                            wb0_old_data_valid_i, wb0_is_fp80_i, wb0_is_mmx_i);
        wb1_want_rmw_v = needs_internal_rmw(wb1_valid_i, wb1_upper_mode_i, wb1_width_i,
                                            wb1_old_data_valid_i, wb1_is_fp80_i, wb1_is_mmx_i);

        rmw_drain_row_c = tag_row(rmw_tag_q);
        wb0_row_c       = tag_row(wb0_tag_i);
        wb1_row_c       = tag_row(wb1_tag_i);

        // Bank-split free checks: bank bit [0] stays off the 48:1 muxes!
        rmw_ok_b0_v = rmw_pend_q && row_in_range(rmw_drain_row_c) && !free_b0_w[rmw_drain_row_c];
        rmw_ok_b1_v = rmw_pend_q && row_in_range(rmw_drain_row_c) && !free_b1_w[rmw_drain_row_c];
        wb0_ok_b0_v = wb0_valid_i && row_in_range(wb0_row_c) && !free_b0_w[wb0_row_c];
        wb0_ok_b1_v = wb0_valid_i && row_in_range(wb0_row_c) && !free_b1_w[wb0_row_c];
        wb1_ok_b0_v = wb1_valid_i && row_in_range(wb1_row_c) && !free_b0_w[wb1_row_c];
        wb1_ok_b1_v = wb1_valid_i && row_in_range(wb1_row_c) && !free_b1_w[wb1_row_c];

        // Evaluate completing internal RMW (apply hi_state zero-synthesis to SRAM read!)
        rmw_sram_masked_v = rmw_old_hi_live_q
                          ? sram_q_w[rmw_old_bank_q]
                          : {{(UVRF_W-64){1'b0}}, sram_q_w[rmw_old_bank_q][63:0]};
        rmw_old_val_c = rmw_old_use_sram_q ? rmw_sram_masked_v : rmw_old_byp_data_q;
        rmw_merged_c  = format_uvrf_wdata(rmw_wdata_q, rmw_old_val_c, UP_KEEP_128, rmw_width_q);

        w0_req_b_v[0]     = rmw_ok_b0_v && !rmw_tag_q[0];
        w0_req_b_v[1]     = rmw_ok_b1_v &&  rmw_tag_q[0];
        rmw_drain_valid_c = w0_req_b_v[0] | w0_req_b_v[1];

        wb0_needs_rmw_c  = wb0_want_rmw_v && row_in_range(tag_row(wb0_old_tag_i)) &&
                           (wb0_tag_i[0] ? wb0_ok_b1_v : wb0_ok_b0_v);
        wb1_needs_rmw_c  = wb1_want_rmw_v && row_in_range(tag_row(wb1_old_tag_i)) &&
                           (wb1_tag_i[0] ? wb1_ok_b1_v : wb1_ok_b0_v);

        w1_req_b_v[0]    = !wb0_want_rmw_v && wb0_ok_b0_v && !wb0_tag_i[0];
        w1_req_b_v[1]    = !wb0_want_rmw_v && wb0_ok_b1_v &&  wb0_tag_i[0];
        w2_req_b_v[0]    = !wb1_want_rmw_v && wb1_ok_b0_v && !wb1_tag_i[0];
        w2_req_b_v[1]    = !wb1_want_rmw_v && wb1_ok_b1_v &&  wb1_tag_i[0];

        wb0_fmt_data_c     = (wb0_is_fp80_i || wb0_is_mmx_i)
                           ? {{(UVRF_W-64){1'b0}}, wb0_data_i[63:0]}
                           : format_uvrf_wdata(wb0_data_i, wb0_old_data_i, wb0_upper_mode_i, wb0_width_i);
        wb1_fmt_data_c     = (wb1_is_fp80_i || wb1_is_mmx_i)
                           ? {{(UVRF_W-64){1'b0}}, wb1_data_i[63:0]}
                           : format_uvrf_wdata(wb1_data_i, wb1_old_data_i, wb1_upper_mode_i, wb1_width_i);
        wb0_eff_hi_state_c = calc_wb_hi_state(&wb0_data_i[63:16], wb0_upper_mode_i, wb0_width_i,
                                              wb0_is_fp80_i, wb0_is_mmx_i);
        wb1_eff_hi_state_c = calc_wb_hi_state(&wb1_data_i[63:16], wb1_upper_mode_i, wb1_width_i,
                                              wb1_is_fp80_i, wb1_is_mmx_i);
        wb0_eff_hi16_c     = wb0_is_fp80_i ? wb0_hi16_i
                           : (wb0_is_mmx_i ? (MUT_P3B_MMX_NO_FFFF ? 16'h0000 : 16'hFFFF) : 16'h0000);
        wb1_eff_hi16_c     = wb1_is_fp80_i ? wb1_hi16_i
                           : (wb1_is_mmx_i ? (MUT_P3B_MMX_NO_FFFF ? 16'h0000 : 16'hFFFF) : 16'h0000);

        // Direct e0..e7 committed mirror write (pre-indexed register validity -> 8:1 mux only!):
        //   v3.1 partition (`v31_part_en_c=1`) -> uv_rat[16..23] (`f16..f23`)
        //   legacy v4.0    (`v31_part_en_c=0`) -> uv_rat[0..7]   (`f0..f7`)
        mirror_w_uv_idx_c  = (v31_part_en_c && !MUT_P3B_E_CLOBBERS_X87)
                           ? (V31_MIRROR_BASE | {{(UV_IDX_W-3){1'b0}}, mirror_wr_idx_i})
                           : {{(UV_IDX_W-3){1'b0}}, mirror_wr_idx_i};
        begin
            logic [7:0][TAG_W-1:0] cmt_lo8_w;
            logic [7:0][TAG_W-1:0] cmt_m8_w;
            logic [7:0]            cmt_lo8_ok_w;
            logic [7:0]            cmt_m8_ok_w;
            logic [7:0]            cmt_lo8_wd_w;
            logic [7:0]            cmt_m8_wd_w;
            for (int unsigned mi = 0; mi < 8; mi = mi + 1) begin
                cmt_lo8_w[mi]    = cmt_rat_q[UV_IDX_W'(mi)];
                cmt_m8_w[mi]     = HAS_V31_PART ? cmt_rat_q[V31_MIRROR_BASE | UV_IDX_W'(mi)]
                                                : cmt_rat_q[UV_IDX_W'(mi)];
                cmt_lo8_ok_w[mi] = tag_in_range(cmt_lo8_w[mi]) && !free_mask_q[cmt_lo8_w[mi]];
                cmt_m8_ok_w[mi]  = tag_in_range(cmt_m8_w[mi])  && !free_mask_q[cmt_m8_w[mi]];
                cmt_lo8_wd_w[mi] = (tag_row(cmt_lo8_w[mi]) != wbuf_row_q[cmt_lo8_w[mi][0]]);
                cmt_m8_wd_w[mi]  = HAS_V31_PART
                                 ? (tag_row(cmt_m8_w[mi]) != wbuf_row_q[cmt_m8_w[mi][0]])
                                 : cmt_lo8_wd_w[mi];
            end
            mirror_wtag_c   = (v31_part_en_c && !MUT_P3B_E_CLOBBERS_X87)
                            ? cmt_m8_w[mirror_wr_idx_i]
                            : cmt_lo8_w[mirror_wr_idx_i];
            mirror_wr_req_c = (overlay_fp_vec_i || mirror_wr_en_i) && mirror_wr_valid_i &&
                              ((v31_part_en_c && !MUT_P3B_E_CLOBBERS_X87)
                               ? cmt_m8_ok_w[mirror_wr_idx_i]
                               : cmt_lo8_ok_w[mirror_wr_idx_i]);
            mir_wdiff_wbuf_c = (v31_part_en_c && !MUT_P3B_E_CLOBBERS_X87)
                             ? cmt_m8_wd_w[mirror_wr_idx_i]
                             : cmt_lo8_wd_w[mirror_wr_idx_i];
        end
        mir_wrow_c         = tag_row(mirror_wtag_c);
        mirror_wdata_ext_c = {{(UVRF_W-64){1'b0}}, mirror_wr_data_i};

        w3_req_b_v[0]      = mirror_wr_req_c && !mirror_wtag_c[0];
        w3_req_b_v[1]      = mirror_wr_req_c &&  mirror_wtag_c[0];

        // Flat parallel 1-level per-bank priority grants (RMW > wb0 > wb1 > mirror_wr)
        for (int unsigned b = 0; b < 2; b = b + 1) begin
            w0_gnt_c[b] =  w0_req_b_v[b];
            w1_gnt_c[b] = !w0_req_b_v[b] &&  w1_req_b_v[b];
            w2_gnt_c[b] = !w0_req_b_v[b] && !w1_req_b_v[b] &&  w2_req_b_v[b];
            w3_gnt_c[b] = !w0_req_b_v[b] && !w1_req_b_v[b] && !w2_req_b_v[b] && w3_req_b_v[b];

            bw_en_c[b]  = w0_req_b_v[b] | w1_req_b_v[b] | w2_req_b_v[b] | w3_req_b_v[b];

            bw_row_c[b] = w0_gnt_c[b] ? rmw_drain_row_c
                        : (w1_gnt_c[b] ? wb0_row_c
                        : (w2_gnt_c[b] ? wb1_row_c
                        : (w3_gnt_c[b] ? mir_wrow_c : '0)));

            bw_data_c[b] = w0_gnt_c[b] ? rmw_merged_c
                         : (w1_gnt_c[b] ? wb0_fmt_data_c
                         : (w2_gnt_c[b] ? wb1_fmt_data_c
                         : (w3_gnt_c[b] ? mirror_wdata_ext_c : '0)));

            bw_hi_state_c[b] = w0_gnt_c[b] ? HI_LIVE_VEC
                             : (w1_gnt_c[b] ? wb0_eff_hi_state_c
                             : (w2_gnt_c[b] ? wb1_eff_hi_state_c : HI_CLEAN_ZERO));

            bw_hi16_c[b] = w1_gnt_c[b] ? wb0_eff_hi16_c
                         : (w2_gnt_c[b] ? wb1_eff_hi16_c : 16'h0000);

            bw_hi_live_c[b] = w0_gnt_c[b] ||
                              (w1_gnt_c[b] && (wb0_eff_hi_state_c == HI_LIVE_VEC)) ||
                              (w2_gnt_c[b] && (wb1_eff_hi_state_c == HI_LIVE_VEC));

            // Parallel pre-computed row inequality against wbuf_row_q[b] (off bw_row_c & mirror_wtag_c muxes!)
            bw_diff_wbuf_c[b] = (w0_gnt_c[b] && (rmw_drain_row_c != wbuf_row_q[b])) ||
                                (w1_gnt_c[b] && (wb0_row_c       != wbuf_row_q[b])) ||
                                (w2_gnt_c[b] && (wb1_row_c       != wbuf_row_q[b])) ||
                                (w3_gnt_c[b] && mir_wdiff_wbuf_c);
        end

        wb0_direct_acc_c = w1_gnt_c[0] | w1_gnt_c[1];
        wb1_direct_acc_c = w2_gnt_c[0] | w2_gnt_c[1];
        mirror_wr_fire_c = w3_gnt_c[0] | w3_gnt_c[1];

        // Parallel pre-decoded one-hot row commit mask (decouples prf_ready_mask_o from bw_row_c!)
        wb_commit_mask_c = '0;
        wbuf_kill_c[0]   = wbuf_v_q[0] && row_in_range(wbuf_row_q[0]) && free_b0_w[wbuf_row_q[0]];
        wbuf_kill_c[1]   = wbuf_v_q[1] && row_in_range(wbuf_row_q[1]) && free_b1_w[wbuf_row_q[1]];
        for (int unsigned r = 0; r < BANK_DEPTH; r = r + 1) begin
            logic w0_r_v, w1_r_v, w2_r_v, w3_r_v;
            w0_r_v = (rmw_drain_row_c == ROW_W'(r));
            w1_r_v = (wb0_row_c       == ROW_W'(r));
            w2_r_v = (wb1_row_c       == ROW_W'(r));
            w3_r_v = (mir_wrow_c      == ROW_W'(r));
            wb_commit_mask_c[2 * r]     = (w0_gnt_c[0] && w0_r_v) || (w1_gnt_c[0] && w1_r_v) ||
                                          (w2_gnt_c[0] && w2_r_v) || (w3_gnt_c[0] && w3_r_v);
            wb_commit_mask_c[2 * r + 1] = (w0_gnt_c[1] && w0_r_v) || (w1_gnt_c[1] && w1_r_v) ||
                                          (w2_gnt_c[1] && w2_r_v) || (w3_gnt_c[1] && w3_r_v);
        end
    end

    // -------------------------------------------------------------------------
    // Phase 3B Architectural `st_hi16_arch_q[0..7]` & `st_restored_q[7:0]`
    // Order-Independent `f8/f9` Context Save/Restore Commit Logic
    //   Zero 96x8 write-side broadcast: 8-bit `st_restored_q` overlays
    //   `st_hi16_arch_q[0..7]` onto `cmt_rat_q[0..7]` at read ports (16x 7b cmps).
    // -------------------------------------------------------------------------
    logic [7:0][15:0]     st_hi16_arch_nxt_c;
    logic [7:0]           st_restored_nxt_c;
    logic [F89_SLOTS-1:0] f89_cmt_retire_c;

    always_comb begin : comb_v31_commit_hi16
        logic [COMMIT_LANES-1:0]        cmt_is_st_v;
        logic [COMMIT_LANES-1:0]        cmt_is_f8_v;
        logic [COMMIT_LANES-1:0]        cmt_is_f9_v;
        logic [COMMIT_LANES-1:0][15:0]  cmt_hi16_v;
        logic [COMMIT_LANES-1:0]        cmt_hi_live_v;
        logic [COMMIT_LANES-1:0]        cmt_f89_v;
        logic [COMMIT_LANES-1:0][63:0]  cmt_f89_w_v;
        logic                           f8_upd_v;
        logic [63:0]                    f8_val_v;
        logic                           f9_upd_v;
        logic [63:0]                    f9_val_v;
        logic                           hit_v;
        logic [15:0]                    val_v;
        logic                           live_vec_wr_v;
        logic                           scalar_wr_v;
        logic                           cur_live_vec_v;
        logic                           clr_idx_v;

        st_hi16_arch_nxt_c = st_hi16_arch_q;
        st_restored_nxt_c  = st_restored_q;
        f89_cmt_retire_c   = '0;
        cmt_is_st_v        = '0;
        cmt_is_f8_v        = '0;
        cmt_is_f9_v        = '0;
        cmt_hi16_v         = '0;
        cmt_hi_live_v      = '0;
        cmt_f89_v          = '0;
        cmt_f89_w_v        = '0;
        f8_upd_v           = 1'b0;
        f8_val_v           = 64'd0;
        f9_upd_v           = 1'b0;
        f9_val_v           = 64'd0;
        hit_v              = 1'b0;
        val_v              = 16'd0;
        live_vec_wr_v      = 1'b0;
        scalar_wr_v        = 1'b0;
        cur_live_vec_v     = 1'b0;
        clr_idx_v          = 1'b0;

        // Pre-decode commit lanes in parallel
        for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
            cmt_is_st_v[k] = cmt_eff_c[k] && (cmt_uv_idx_c[k] < UV_IDX_W'(8));
            cmt_is_f8_v[k] = cmt_eff_c[k] && (cmt_uv_idx_c[k] == V31_F8_IDX);
            cmt_is_f9_v[k] = cmt_eff_c[k] && (cmt_uv_idx_c[k] == V31_F9_IDX);

            if (rmw_drain_valid_c && (rmw_tag_q == commit_ptag_i[k])) begin
                cmt_hi16_v[k]    = 16'd0;
                cmt_hi_live_v[k] = 1'b1;
            end else if (wb0_direct_acc_c && (wb0_tag_i == commit_ptag_i[k])) begin
                cmt_hi16_v[k]    = wb0_eff_hi16_c;
                cmt_hi_live_v[k] = (wb0_eff_hi_state_c == HI_LIVE_VEC);
            end else if (wb1_direct_acc_c && (wb1_tag_i == commit_ptag_i[k])) begin
                cmt_hi16_v[k]    = wb1_eff_hi16_c;
                cmt_hi_live_v[k] = (wb1_eff_hi_state_c == HI_LIVE_VEC);
            end else begin
                cmt_hi16_v[k]    = fp80_hi16_q[commit_ptag_i[k]];
                cmt_hi_live_v[k] = ((commit_ptag_i[k][0]
                                     ? hist_b1_w[tag_row(commit_ptag_i[k])]
                                     : hist_b0_w[tag_row(commit_ptag_i[k])]) == HI_LIVE_VEC);
            end

            for (int unsigned s = 0; s < F89_SLOTS; s = s + 1) begin
                if (f89_v_q[s] && (f89_tag_q[s] == commit_ptag_i[k])) begin
                    cmt_f89_v[k]   = 1'b1;
                    cmt_f89_w_v[k] = f89_data_q[s];
                    // Always retire committed f89 tags regardless of v31_part_en_c (prevents slot leaks!)
                    if (cmt_eff_c[k]) begin
                        f89_cmt_retire_c[s] = 1'b1;
                    end
                end
            end
            if (rmw_drain_valid_c && (rmw_tag_q == commit_ptag_i[k])) begin
                cmt_f89_v[k]   = 1'b1;
                cmt_f89_w_v[k] = rmw_merged_c[63:0];
            end else if (wb0_direct_acc_c && (wb0_tag_i == commit_ptag_i[k])) begin
                cmt_f89_v[k]   = 1'b1;
                cmt_f89_w_v[k] = wb0_fmt_data_c[63:0];
            end else if (wb1_direct_acc_c && (wb1_tag_i == commit_ptag_i[k])) begin
                cmt_f89_v[k]   = 1'b1;
                cmt_f89_w_v[k] = wb1_fmt_data_c[63:0];
            end
        end

        if (v31_part_en_c) begin
            if (overlay_fp_vec_i) begin
                // Guest mode: flat single-level priority select per ST(0..7) (youngest commit > direct WB > hold)
                for (int unsigned idx = 0; idx < 8; idx = idx + 1) begin
                    hit_v = 1'b0;
                    val_v = st_hi16_arch_q[idx];

                    if (rmw_drain_valid_c && (rmw_tag_q == cmt_rat_q[UV_IDX_W'(idx)])) begin
                        hit_v = 1'b1;
                        val_v = 16'd0;
                    end else if (wb0_direct_acc_c && (wb0_tag_i == cmt_rat_q[UV_IDX_W'(idx)])) begin
                        hit_v = 1'b1;
                        val_v = wb0_eff_hi16_c;
                    end else if (wb1_direct_acc_c && (wb1_tag_i == cmt_rat_q[UV_IDX_W'(idx)])) begin
                        hit_v = 1'b1;
                        val_v = wb1_eff_hi16_c;
                    end

                    for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                        if (cmt_is_st_v[k] && (cmt_uv_idx_c[k][2:0] == idx[2:0])) begin
                            hit_v = 1'b1;
                            val_v = cmt_hi16_v[k];
                        end
                    end

                    if (hit_v) begin
                        st_hi16_arch_nxt_c[idx] = val_v;
                        st_restored_nxt_c[idx]  = 1'b0;
                    end
                end
            end else if (!MUT_P3B_DROP_EXP15) begin
                // Native supervisor order-independent context restore: flat 1-level select for f8 & f9
                if (rmw_drain_valid_c && (rmw_tag_q == cmt_rat_q[V31_F8_IDX])) begin
                    f8_upd_v = 1'b1;
                    f8_val_v = rmw_merged_c[63:0];
                end else if (wb0_direct_acc_c && (wb0_tag_i == cmt_rat_q[V31_F8_IDX])) begin
                    f8_upd_v = 1'b1;
                    f8_val_v = wb0_fmt_data_c[63:0];
                end else if (wb1_direct_acc_c && (wb1_tag_i == cmt_rat_q[V31_F8_IDX])) begin
                    f8_upd_v = 1'b1;
                    f8_val_v = wb1_fmt_data_c[63:0];
                end
                if (rmw_drain_valid_c && (rmw_tag_q == cmt_rat_q[V31_F9_IDX])) begin
                    f9_upd_v = 1'b1;
                    f9_val_v = rmw_merged_c[63:0];
                end else if (wb0_direct_acc_c && (wb0_tag_i == cmt_rat_q[V31_F9_IDX])) begin
                    f9_upd_v = 1'b1;
                    f9_val_v = wb0_fmt_data_c[63:0];
                end else if (wb1_direct_acc_c && (wb1_tag_i == cmt_rat_q[V31_F9_IDX])) begin
                    f9_upd_v = 1'b1;
                    f9_val_v = wb1_fmt_data_c[63:0];
                end

                for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                    if (cmt_is_f8_v[k] && cmt_f89_v[k]) begin
                        f8_upd_v = 1'b1;
                        f8_val_v = cmt_f89_w_v[k];
                    end
                    if (cmt_is_f9_v[k] && cmt_f89_v[k]) begin
                        f9_upd_v = 1'b1;
                        f9_val_v = cmt_f89_w_v[k];
                    end
                end

                if (f8_upd_v) begin
                    st_hi16_arch_nxt_c[0] = f8_val_v[15:0];
                    st_hi16_arch_nxt_c[1] = f8_val_v[31:16];
                    st_hi16_arch_nxt_c[2] = f8_val_v[47:32];
                    st_hi16_arch_nxt_c[3] = f8_val_v[63:48];
                end
                if (f9_upd_v) begin
                    st_hi16_arch_nxt_c[4] = f9_val_v[15:0];
                    st_hi16_arch_nxt_c[5] = f9_val_v[31:16];
                    st_hi16_arch_nxt_c[6] = f9_val_v[47:32];
                    st_hi16_arch_nxt_c[7] = f9_val_v[63:48];
                end

                for (int unsigned idx = 0; idx < 8; idx = idx + 1) begin
                    // Never arm st_restored on same-cycle OR prior committed HI_LIVE_VEC tags (preserves live upper lanes!)
                    cur_live_vec_v = ((cmt_rat_q[UV_IDX_W'(idx)][0]
                                       ? hist_b1_w[tag_row(cmt_rat_q[UV_IDX_W'(idx)])]
                                       : hist_b0_w[tag_row(cmt_rat_q[UV_IDX_W'(idx)])]) == HI_LIVE_VEC);
                    live_vec_wr_v = (rmw_drain_valid_c && (rmw_tag_q == cmt_rat_q[UV_IDX_W'(idx)])) ||
                                    (wb0_direct_acc_c && (wb0_tag_i == cmt_rat_q[UV_IDX_W'(idx)]) &&
                                     (wb0_eff_hi_state_c == HI_LIVE_VEC)) ||
                                    (wb1_direct_acc_c && (wb1_tag_i == cmt_rat_q[UV_IDX_W'(idx)]) &&
                                     (wb1_eff_hi_state_c == HI_LIVE_VEC));
                    scalar_wr_v   = (wb0_direct_acc_c && (wb0_tag_i == cmt_rat_q[UV_IDX_W'(idx)]) &&
                                     (wb0_eff_hi_state_c != HI_FP80_EXT) &&
                                     (wb0_eff_hi_state_c != HI_LIVE_VEC)) ||
                                    (wb1_direct_acc_c && (wb1_tag_i == cmt_rat_q[UV_IDX_W'(idx)]) &&
                                     (wb1_eff_hi_state_c != HI_FP80_EXT) &&
                                     (wb1_eff_hi_state_c != HI_LIVE_VEC));
                    for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                        if (cmt_is_st_v[k] && (cmt_uv_idx_c[k][2:0] == idx[2:0])) begin
                            if (cmt_hi_live_v[k]) begin
                                live_vec_wr_v = 1'b1;
                                scalar_wr_v   = 1'b0;
                            end else begin
                                live_vec_wr_v = 1'b0;
                                scalar_wr_v   = 1'b1;
                            end
                        end
                    end
                    if (live_vec_wr_v) begin
                        st_restored_nxt_c[idx] = 1'b0;
                    end else if (scalar_wr_v || (((idx < 4) ? f8_upd_v : f9_upd_v) && !cur_live_vec_v)) begin
                        st_restored_nxt_c[idx] = 1'b1;
                    end
                end
            end
        end else begin
            // v31_partition_en_i==0 (both native RVA23 and legacy v4.0 overlay):
            // Any architectural overwrite of uv_rat[0..7] (commit, direct WB, RMW drain, or
            // legacy mirror_wr) clears BOTH st_restored_q and st_hi16_arch_q (eliminating
            // cross-process FP80 exponent leaks while leaving native f8/f9 untouched).
            for (int unsigned idx = 0; idx < 8; idx = idx + 1) begin
                clr_idx_v = (wb0_direct_acc_c && (wb0_tag_i == cmt_rat_q[UV_IDX_W'(idx)])) ||
                            (wb1_direct_acc_c && (wb1_tag_i == cmt_rat_q[UV_IDX_W'(idx)])) ||
                            (rmw_drain_valid_c && (rmw_tag_q == cmt_rat_q[UV_IDX_W'(idx)])) ||
                            (mirror_wr_fire_c && (mirror_w_uv_idx_c == UV_IDX_W'(idx)));
                for (int unsigned k = 0; k < COMMIT_LANES; k = k + 1) begin
                    if (cmt_is_st_v[k] && (cmt_uv_idx_c[k][2:0] == idx[2:0])) begin
                        clr_idx_v = 1'b1;
                    end
                end
                if (clr_idx_v) begin
                    st_restored_nxt_c[idx]  = 1'b0;
                    st_hi16_arch_nxt_c[idx] = 16'd0;
                end
            end
        end
    end

    // Level 2: Per-bank forced SRAM write detection (pre-compared bw_diff_wbuf_c!)
    logic [1:0] sram_must_wr_c;
    always_comb begin : comb_lvl2_must_wr
        for (int unsigned b = 0; b < 2; b = b + 1) begin
            sram_must_wr_c[b] = wbuf_v_q[b] && !wbuf_kill_c[b] && bw_diff_wbuf_c[b];
        end
    end

    // Level 3: Read Bypass & Bank Read Arbitration (rmw_rd > rd0 > rd1 > mirror_rd)
    logic               rmw_req_sel_c;
    logic               rmw_req_v_c;
    logic [TAG_W-1:0]   rmw_req_new_tag_c;
    logic [UVRF_W-1:0]  rmw_req_wdata_c;
    logic [1:0]         rmw_req_width_c;

    logic               rmw_rd_grant_c;
    logic               rmw_rd_use_sram_c;
    logic               rmw_rd_bank_c;
    logic               rmw_rd_hi_live_c;
    logic [UVRF_W-1:0]  rmw_rd_byp_data_c;
    logic               wb0_rmw_acc_c;
    logic               wb1_rmw_acc_c;

    logic               rd0_grant_c;
    logic               rd0_use_sram_c;
    logic               rd0_hi_live_c;
    logic [1:0]         rd0_hi_state_c;
    logic [15:0]        rd0_hi16_c;
    logic [UVRF_W-1:0]  rd0_byp_data_c;

    logic               rd1_grant_c;
    logic               rd1_use_sram_c;
    logic               rd1_hi_live_c;
    logic [1:0]         rd1_hi_state_c;
    logic [15:0]        rd1_hi16_c;
    logic [UVRF_W-1:0]  rd1_byp_data_c;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [UV_IDX_W-1:0] mirror_r_uv_idx_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [TAG_W-1:0]   mirror_rtag_c;
    logic               mirror_rd_grant_c;
    logic               mirror_rd_use_sram_c;
    logic [63:0]        mirror_rd_byp_data_c;

    logic [1:0]         sram_rd_fire_c;
    logic [1:0]         sram_rd_012_c;
    logic [1:0]         sram_rd_mir_c;
    logic [1:0][ROW_W-1:0] sram_rd_row_c;
    logic [1:0]         sram_rd_hi_en_c;

    wire [63:0] f8_packed_c = {st_hi16_arch_q[3], st_hi16_arch_q[2],
                               st_hi16_arch_q[1], st_hi16_arch_q[0]};
    wire [63:0] f9_packed_c = {st_hi16_arch_q[7], st_hi16_arch_q[6],
                               st_hi16_arch_q[5], st_hi16_arch_q[4]};

    always_comb begin : comb_lvl3_rd_arb
        logic                  wb0_rmw_ok_v;
        logic                  wb1_rmw_ok_v;
        logic                  rmw_rb_v, rd0_rb_v, rd1_rb_v, mir_rb_v;
        logic [ROW_W-1:0]      rmw_rr_v, rd0_rr_v, rd1_rr_v, mir_rr_v;
        logic                  rmw_need_v, rd0_need_v, rd1_need_v, mir_need_v;
        logic                  rmw_hl_v, rd0_hl_v, rd1_hl_v;
        logic                  rd0_sram_hi_v, rd1_sram_hi_v;
        logic [1:0]            rmw_hs_v, rd0_hs_v, rd1_hs_v;
        logic [15:0]           rd0_h16_v, rd1_h16_v;
        logic                  rd0_st_ov_v, rd1_st_ov_v;
        logic [15:0]           rd0_st_h16_v, rd1_st_h16_v;
        logic [UVRF_W-1:0]     rmw_wbm_v, rd0_wbm_v, rd1_wbm_v;
        logic [1:0]            c0_n_v, c1_n_v, c2_n_v, c3_n_v;
        logic                  rd0_sram_gnt_v, rd1_sram_gnt_v, mir_sram_gnt_v;
        logic                  rmw_bw_hit_v, rmw_dval_v;
        logic                  wb0_old_rb_v, wb1_old_rb_v;
        logic [ROW_W-1:0]      wb0_old_rr_v, wb1_old_rr_v;
        logic [1:0]            wb0_old_hs_v, wb1_old_hs_v;
        logic                  wb0_old_dv_v, wb1_old_dv_v;
        logic                  wb0_old_bw_hit_v, wb1_old_bw_hit_v;
        logic                  wb0_old_wb_hit_v, wb1_old_wb_hit_v;
        logic                  wb0_old_f8_hit_v, wb1_old_f8_hit_v;
        logic                  wb0_old_f9_hit_v, wb1_old_f9_hit_v;
        logic                  rd0_bw_hit_v, rd0_dval_v;
        logic                  rd1_bw_hit_v, rd1_dval_v;
        logic                  mir_bw_hit_v, mir_dval_v, mir_ok_v, mir_wb_hit_v;

        // Choose incoming UP_KEEP_128 RMW candidate (wb0 > wb1)
        wb0_rmw_ok_v = wb0_needs_rmw_c;
        wb1_rmw_ok_v = wb1_needs_rmw_c;

        rmw_req_v_c       = 1'b0;
        rmw_req_sel_c     = 1'b0;
        rmw_req_new_tag_c = '0;
        rmw_req_wdata_c   = '0;
        rmw_req_width_c   = W_32;

        if (wb0_rmw_ok_v) begin
            rmw_req_v_c       = 1'b1;
            rmw_req_sel_c     = 1'b0;
            rmw_req_new_tag_c = wb0_tag_i;
            rmw_req_wdata_c   = wb0_data_i;
            rmw_req_width_c   = wb0_width_i;
        end else if (wb1_rmw_ok_v) begin
            rmw_req_v_c       = 1'b1;
            rmw_req_sel_c     = 1'b1;
            rmw_req_new_tag_c = wb1_tag_i;
            rmw_req_wdata_c   = wb1_data_i;
            rmw_req_width_c   = wb1_width_i;
        end

        // --- Parallel Per-Client Bypass Decode & SRAM Demand ---
        // Client 0: Pre-index hist/dval/bw_hit/wbuf_hit directly by wb0_old_tag_i & wb1_old_tag_i
        //           in parallel with wb0_needs_rmw_c (eliminates 0.9ns 48:1 mux after wb0_tag_i!)
        wb0_old_rb_v = wb0_old_tag_i[0];
        wb0_old_rr_v = tag_row(wb0_old_tag_i);
        wb1_old_rb_v = wb1_old_tag_i[0];
        wb1_old_rr_v = tag_row(wb1_old_tag_i);
        wb0_old_hs_v = wb0_old_rb_v ? hist_b1_w[wb0_old_rr_v] : hist_b0_w[wb0_old_rr_v];
        wb1_old_hs_v = wb1_old_rb_v ? hist_b1_w[wb1_old_rr_v] : hist_b0_w[wb1_old_rr_v];
        wb0_old_dv_v = wb0_old_rb_v ? dval_b1_w[wb0_old_rr_v] : dval_b0_w[wb0_old_rr_v];
        wb1_old_dv_v = wb1_old_rb_v ? dval_b1_w[wb1_old_rr_v] : dval_b0_w[wb1_old_rr_v];
        wb0_old_bw_hit_v = (w0_gnt_c[wb0_old_rb_v] && (rmw_drain_row_c == wb0_old_rr_v)) ||
                           (w1_gnt_c[wb0_old_rb_v] && (wb0_row_c       == wb0_old_rr_v)) ||
                           (w2_gnt_c[wb0_old_rb_v] && (wb1_row_c       == wb0_old_rr_v)) ||
                           (w3_gnt_c[wb0_old_rb_v] && (mir_wrow_c      == wb0_old_rr_v));
        wb1_old_bw_hit_v = (w0_gnt_c[wb1_old_rb_v] && (rmw_drain_row_c == wb1_old_rr_v)) ||
                           (w1_gnt_c[wb1_old_rb_v] && (wb0_row_c       == wb1_old_rr_v)) ||
                           (w2_gnt_c[wb1_old_rb_v] && (wb1_row_c       == wb1_old_rr_v)) ||
                           (w3_gnt_c[wb1_old_rb_v] && (mir_wrow_c      == wb1_old_rr_v));
        wb0_old_wb_hit_v = wbuf_v_q[wb0_old_rb_v] && (wbuf_row_q[wb0_old_rb_v] == wb0_old_rr_v);
        wb1_old_wb_hit_v = wbuf_v_q[wb1_old_rb_v] && (wbuf_row_q[wb1_old_rb_v] == wb1_old_rr_v);
        wb0_old_f8_hit_v = !overlay_fp_vec_i && v31_part_en_c && (wb0_old_tag_i == cmt_rat_q[V31_F8_IDX]);
        wb1_old_f8_hit_v = !overlay_fp_vec_i && v31_part_en_c && (wb1_old_tag_i == cmt_rat_q[V31_F8_IDX]);
        wb0_old_f9_hit_v = !overlay_fp_vec_i && v31_part_en_c && (wb0_old_tag_i == cmt_rat_q[V31_F9_IDX]);
        wb1_old_f9_hit_v = !overlay_fp_vec_i && v31_part_en_c && (wb1_old_tag_i == cmt_rat_q[V31_F9_IDX]);

        rmw_rb_v          = rmw_req_sel_c ? wb1_old_rb_v : wb0_old_rb_v;
        rmw_rr_v          = rmw_req_sel_c ? wb1_old_rr_v : wb0_old_rr_v;
        rmw_hs_v          = rmw_req_sel_c ? wb1_old_hs_v : wb0_old_hs_v;
        rmw_hl_v          = (rmw_hs_v == HI_LIVE_VEC);
        rmw_wbm_v         = rmw_hl_v ? wbuf_data_q[rmw_rb_v]
                                     : {{(UVRF_W-64){1'b0}}, wbuf_data_q[rmw_rb_v][63:0]};
        rmw_need_v        = 1'b0;
        rmw_rd_grant_c    = 1'b0;
        rmw_rd_use_sram_c = 1'b0;
        rmw_rd_bank_c     = rmw_rb_v;
        rmw_rd_hi_live_c  = 1'b0;
        rmw_rd_byp_data_c = '0;

        rmw_bw_hit_v = rmw_req_sel_c ? wb1_old_bw_hit_v : wb0_old_bw_hit_v;
        rmw_dval_v   = rmw_req_sel_c ? wb1_old_dv_v     : wb0_old_dv_v;

        if (rmw_req_v_c) begin
            if (rmw_bw_hit_v) begin
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_hi_live_c  = bw_hi_live_c[rmw_rb_v];
                rmw_rd_byp_data_c = bw_data_c[rmw_rb_v];
            end else if (rmw_req_sel_c ? wb1_old_f8_hit_v : wb0_old_f8_hit_v) begin
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_hi_live_c  = 1'b0;
                rmw_rd_byp_data_c = {{(UVRF_W-64){1'b0}}, f8_packed_c};
            end else if (rmw_req_sel_c ? wb1_old_f9_hit_v : wb0_old_f9_hit_v) begin
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_hi_live_c  = 1'b0;
                rmw_rd_byp_data_c = {{(UVRF_W-64){1'b0}}, f9_packed_c};
            end else if (rmw_req_sel_c ? wb1_old_wb_hit_v : wb0_old_wb_hit_v) begin
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_hi_live_c  = rmw_hl_v;
                rmw_rd_byp_data_c = rmw_wbm_v;
            end else if (!rmw_dval_v) begin
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_hi_live_c  = 1'b0;
                rmw_rd_byp_data_c = '0;
            end else if (!sram_must_wr_c[rmw_rb_v]) begin
                rmw_need_v        = 1'b1;
                rmw_rd_grant_c    = 1'b1;
                rmw_rd_use_sram_c = 1'b1;
                rmw_rd_hi_live_c  = rmw_hl_v;
            end
        end

        wb0_rmw_acc_c = rmw_rd_grant_c && !rmw_req_sel_c;
        wb1_rmw_acc_c = rmw_rd_grant_c &&  rmw_req_sel_c;

        // Client 1: rd0 (FPU read port)
        rd0_rb_v      = rd0_tag_i[0];
        rd0_rr_v      = tag_row(rd0_tag_i);
        rd0_st_ov_v   = 1'b0;
        rd0_st_h16_v  = 16'd0;
        if (v31_part_en_c) begin
            for (int unsigned idx = 0; idx < 8; idx = idx + 1) begin
                if (st_restored_q[idx] && (rd0_tag_i == cmt_rat_q[UV_IDX_W'(idx)])) begin
                    rd0_st_ov_v  = 1'b1;
                    rd0_st_h16_v = st_hi16_arch_q[idx];
                end
            end
        end
        rd0_hs_v      = rd0_st_ov_v ? HI_FP80_EXT
                                    : (rd0_rb_v ? hist_b1_w[rd0_rr_v] : hist_b0_w[rd0_rr_v]);
        rd0_h16_v     = rd0_st_ov_v ? rd0_st_h16_v : fp80_hi16_q[rd0_tag_i];
        rd0_hl_v      = (rd0_hs_v == HI_LIVE_VEC);
        rd0_sram_hi_v = rd0_hl_v || (MUT_P3B_HISTATE_LEAK && (rd0_hs_v == HI_CLEAN_ZERO));
        rd0_wbm_v     = rd0_sram_hi_v ? wbuf_data_q[rd0_rb_v]
                                      : {{(UVRF_W-64){1'b0}}, wbuf_data_q[rd0_rb_v][63:0]};
        rd0_need_v    = 1'b0;
        rd0_grant_c    = 1'b0;
        rd0_use_sram_c = 1'b0;
        rd0_hi_live_c  = 1'b0;
        rd0_hi_state_c = HI_CLEAN_ZERO;
        rd0_hi16_c     = 16'd0;
        rd0_byp_data_c = '0;

        rd0_bw_hit_v = (w0_gnt_c[rd0_rb_v] && (rmw_drain_row_c == rd0_rr_v)) ||
                       (w1_gnt_c[rd0_rb_v] && (wb0_row_c       == rd0_rr_v)) ||
                       (w2_gnt_c[rd0_rb_v] && (wb1_row_c       == rd0_rr_v)) ||
                       (w3_gnt_c[rd0_rb_v] && (mir_wrow_c      == rd0_rr_v));
        rd0_dval_v   = rd0_rb_v ? dval_b1_w[rd0_rr_v] : dval_b0_w[rd0_rr_v];

        if (rd0_valid_i && row_in_range(rd0_rr_v)) begin
            if (rd0_bw_hit_v) begin
                rd0_grant_c    = 1'b1;
                rd0_hi_live_c  = bw_hi_live_c[rd0_rb_v];
                rd0_hi_state_c = bw_hi_state_c[rd0_rb_v];
                rd0_hi16_c     = bw_hi16_c[rd0_rb_v];
                rd0_byp_data_c = bw_data_c[rd0_rb_v];
            end else if (!overlay_fp_vec_i && v31_part_en_c && (rd0_tag_i == cmt_rat_q[V31_F8_IDX])) begin
                rd0_grant_c    = 1'b1;
                rd0_byp_data_c = {{(UVRF_W-64){1'b0}}, f8_packed_c};
            end else if (!overlay_fp_vec_i && v31_part_en_c && (rd0_tag_i == cmt_rat_q[V31_F9_IDX])) begin
                rd0_grant_c    = 1'b1;
                rd0_byp_data_c = {{(UVRF_W-64){1'b0}}, f9_packed_c};
            end else if (wbuf_v_q[rd0_rb_v] && (wbuf_row_q[rd0_rb_v] == rd0_rr_v)) begin
                rd0_grant_c    = 1'b1;
                rd0_hi_live_c  = rd0_hl_v;
                rd0_hi_state_c = rd0_hs_v;
                rd0_hi16_c     = rd0_h16_v;
                rd0_byp_data_c = rd0_wbm_v;
            end else if (!rd0_dval_v) begin
                rd0_grant_c    = 1'b1;
                rd0_hi_live_c  = 1'b0;
                rd0_hi_state_c = rd0_st_ov_v ? HI_FP80_EXT : HI_CLEAN_ZERO;
                rd0_hi16_c     = rd0_h16_v;
                rd0_byp_data_c = '0;
            end else if (!sram_must_wr_c[rd0_rb_v]) begin
                rd0_need_v = 1'b1;
            end
        end

        // Client 2: rd1 (VPU read port)
        rd1_rb_v      = rd1_tag_i[0];
        rd1_rr_v      = tag_row(rd1_tag_i);
        rd1_st_ov_v   = 1'b0;
        rd1_st_h16_v  = 16'd0;
        if (v31_part_en_c) begin
            for (int unsigned idx = 0; idx < 8; idx = idx + 1) begin
                if (st_restored_q[idx] && (rd1_tag_i == cmt_rat_q[UV_IDX_W'(idx)])) begin
                    rd1_st_ov_v  = 1'b1;
                    rd1_st_h16_v = st_hi16_arch_q[idx];
                end
            end
        end
        rd1_hs_v      = rd1_st_ov_v ? HI_FP80_EXT
                                    : (rd1_rb_v ? hist_b1_w[rd1_rr_v] : hist_b0_w[rd1_rr_v]);
        rd1_h16_v     = rd1_st_ov_v ? rd1_st_h16_v : fp80_hi16_q[rd1_tag_i];
        rd1_hl_v      = (rd1_hs_v == HI_LIVE_VEC);
        rd1_sram_hi_v = rd1_hl_v || (MUT_P3B_HISTATE_LEAK && (rd1_hs_v == HI_CLEAN_ZERO));
        rd1_wbm_v     = rd1_sram_hi_v ? wbuf_data_q[rd1_rb_v]
                                      : {{(UVRF_W-64){1'b0}}, wbuf_data_q[rd1_rb_v][63:0]};
        rd1_need_v    = 1'b0;
        rd1_grant_c    = 1'b0;
        rd1_use_sram_c = 1'b0;
        rd1_hi_live_c  = 1'b0;
        rd1_hi_state_c = HI_CLEAN_ZERO;
        rd1_hi16_c     = 16'd0;
        rd1_byp_data_c = '0;

        rd1_bw_hit_v = (w0_gnt_c[rd1_rb_v] && (rmw_drain_row_c == rd1_rr_v)) ||
                       (w1_gnt_c[rd1_rb_v] && (wb0_row_c       == rd1_rr_v)) ||
                       (w2_gnt_c[rd1_rb_v] && (wb1_row_c       == rd1_rr_v)) ||
                       (w3_gnt_c[rd1_rb_v] && (mir_wrow_c      == rd1_rr_v));
        rd1_dval_v   = rd1_rb_v ? dval_b1_w[rd1_rr_v] : dval_b0_w[rd1_rr_v];

        if (rd1_valid_i && row_in_range(rd1_rr_v)) begin
            if (rd1_bw_hit_v) begin
                rd1_grant_c    = 1'b1;
                rd1_hi_live_c  = bw_hi_live_c[rd1_rb_v];
                rd1_hi_state_c = bw_hi_state_c[rd1_rb_v];
                rd1_hi16_c     = bw_hi16_c[rd1_rb_v];
                rd1_byp_data_c = bw_data_c[rd1_rb_v];
            end else if (!overlay_fp_vec_i && v31_part_en_c && (rd1_tag_i == cmt_rat_q[V31_F8_IDX])) begin
                rd1_grant_c    = 1'b1;
                rd1_byp_data_c = {{(UVRF_W-64){1'b0}}, f8_packed_c};
            end else if (!overlay_fp_vec_i && v31_part_en_c && (rd1_tag_i == cmt_rat_q[V31_F9_IDX])) begin
                rd1_grant_c    = 1'b1;
                rd1_byp_data_c = {{(UVRF_W-64){1'b0}}, f9_packed_c};
            end else if (wbuf_v_q[rd1_rb_v] && (wbuf_row_q[rd1_rb_v] == rd1_rr_v)) begin
                rd1_grant_c    = 1'b1;
                rd1_hi_live_c  = rd1_hl_v;
                rd1_hi_state_c = rd1_hs_v;
                rd1_hi16_c     = rd1_h16_v;
                rd1_byp_data_c = rd1_wbm_v;
            end else if (!rd1_dval_v) begin
                rd1_grant_c    = 1'b1;
                rd1_hi_live_c  = 1'b0;
                rd1_hi_state_c = rd1_st_ov_v ? HI_FP80_EXT : HI_CLEAN_ZERO;
                rd1_hi16_c     = rd1_h16_v;
                rd1_byp_data_c = '0;
            end else if (!sram_must_wr_c[rd1_rb_v]) begin
                rd1_need_v = 1'b1;
            end
        end

        // Client 3: Direct e0..e7 architectural mirror read (pre-indexed wbuf/range -> 8:1 mux only!)
        mirror_r_uv_idx_c    = (v31_part_en_c && !MUT_P3B_E_CLOBBERS_X87)
                             ? (V31_MIRROR_BASE | {{(UV_IDX_W-3){1'b0}}, mirror_rd_idx_i})
                             : {{(UV_IDX_W-3){1'b0}}, mirror_rd_idx_i};
        begin
            logic [7:0][TAG_W-1:0] cmt_lo8_r;
            logic [7:0][TAG_W-1:0] cmt_m8_r;
            logic [7:0]            cmt_lo8_ok_r;
            logic [7:0]            cmt_m8_ok_r;
            logic [7:0]            cmt_lo8_wb_r;
            logic [7:0]            cmt_m8_wb_r;
            for (int unsigned mi = 0; mi < 8; mi = mi + 1) begin
                logic [TAG_W-1:0] lt_v, mt_v;
                lt_v             = cmt_rat_q[UV_IDX_W'(mi)];
                mt_v             = HAS_V31_PART ? cmt_rat_q[V31_MIRROR_BASE | UV_IDX_W'(mi)]
                                                : cmt_rat_q[UV_IDX_W'(mi)];
                cmt_lo8_r[mi]    = lt_v;
                cmt_m8_r[mi]     = mt_v;
                cmt_lo8_ok_r[mi] = row_in_range(tag_row(lt_v));
                cmt_m8_ok_r[mi]  = HAS_V31_PART ? row_in_range(tag_row(mt_v)) : cmt_lo8_ok_r[mi];
                cmt_lo8_wb_r[mi] = wbuf_v_q[lt_v[0]] && (wbuf_row_q[lt_v[0]] == tag_row(lt_v));
                cmt_m8_wb_r[mi]  = HAS_V31_PART
                                 ? (wbuf_v_q[mt_v[0]] && (wbuf_row_q[mt_v[0]] == tag_row(mt_v)))
                                 : cmt_lo8_wb_r[mi];
            end
            mirror_rtag_c = (v31_part_en_c && !MUT_P3B_E_CLOBBERS_X87)
                          ? cmt_m8_r[mirror_rd_idx_i]
                          : cmt_lo8_r[mirror_rd_idx_i];
            mir_ok_v      = (v31_part_en_c && !MUT_P3B_E_CLOBBERS_X87)
                          ? cmt_m8_ok_r[mirror_rd_idx_i]
                          : cmt_lo8_ok_r[mirror_rd_idx_i];
            mir_wb_hit_v  = (v31_part_en_c && !MUT_P3B_E_CLOBBERS_X87)
                          ? cmt_m8_wb_r[mirror_rd_idx_i]
                          : cmt_lo8_wb_r[mirror_rd_idx_i];
        end
        mir_rb_v             = mirror_rtag_c[0];
        mir_rr_v             = tag_row(mirror_rtag_c);
        mir_dval_v           = mir_rb_v ? dval_b1_w[mir_rr_v] : dval_b0_w[mir_rr_v];
        mir_need_v           = 1'b0;
        mirror_rd_grant_c    = 1'b0;
        mirror_rd_use_sram_c = 1'b0;
        mirror_rd_byp_data_c = 64'd0;

        mir_bw_hit_v = (w0_gnt_c[mir_rb_v] && (rmw_drain_row_c == mir_rr_v)) ||
                       (w1_gnt_c[mir_rb_v] && (wb0_row_c       == mir_rr_v)) ||
                       (w2_gnt_c[mir_rb_v] && (wb1_row_c       == mir_rr_v)) ||
                       (w3_gnt_c[mir_rb_v] && (mir_wrow_c      == mir_rr_v));

        if (overlay_fp_vec_i && mirror_rd_valid_i && mir_ok_v) begin
            if (mir_bw_hit_v) begin
                mirror_rd_grant_c    = 1'b1;
                mirror_rd_byp_data_c = bw_data_c[mir_rb_v][63:0];
            end else if (mir_wb_hit_v) begin
                mirror_rd_grant_c    = 1'b1;
                mirror_rd_byp_data_c = wbuf_data_q[mir_rb_v][63:0];
            end else if (!mir_dval_v) begin
                mirror_rd_grant_c    = 1'b1;
                mirror_rd_byp_data_c = 64'd0;
            end else if (!sram_must_wr_c[mir_rb_v]) begin
                mir_need_v = 1'b1;
            end
        end

        // Flat parallel bank read arbitration (rmw > rd0 > rd1 > mirror + same-row broadcast)
        for (int unsigned b = 0; b < 2; b = b + 1) begin
            c0_n_v[b] = rmw_need_v && (rmw_rb_v == b[0]);
            c1_n_v[b] = rd0_need_v && (rd0_rb_v == b[0]);
            c2_n_v[b] = rd1_need_v && (rd1_rb_v == b[0]);
            c3_n_v[b] = mir_need_v && (mir_rb_v == b[0]);

            sram_rd_012_c[b]  = c0_n_v[b] | c1_n_v[b] | c2_n_v[b];
            sram_rd_mir_c[b]  = c3_n_v[b];
            sram_rd_fire_c[b] = sram_rd_012_c[b] | c3_n_v[b];
            sram_rd_row_c[b]  = c0_n_v[b] ? rmw_rr_v
                              : (c1_n_v[b] ? rd0_rr_v
                              : (c2_n_v[b] ? rd1_rr_v : mir_rr_v));
        end

        rd0_sram_gnt_v = rd0_need_v && (!c0_n_v[rd0_rb_v] || (rmw_rr_v == rd0_rr_v));
        rd1_sram_gnt_v = rd1_need_v &&
                         ((!c0_n_v[rd1_rb_v] && !c1_n_v[rd1_rb_v]) ||
                          (c0_n_v[rd1_rb_v] ? (rmw_rr_v == rd1_rr_v) : (rd0_rr_v == rd1_rr_v)));
        mir_sram_gnt_v = mir_need_v &&
                         (c0_n_v[mir_rb_v] ? (rmw_rr_v == mir_rr_v) :
                          c1_n_v[mir_rb_v] ? (rd0_rr_v == mir_rr_v) :
                          c2_n_v[mir_rb_v] ? (rd1_rr_v == mir_rr_v) : 1'b1);

        if (rd0_sram_gnt_v) begin
            rd0_grant_c    = 1'b1;
            rd0_use_sram_c = 1'b1;
            rd0_hi_live_c  = rd0_hl_v;
            rd0_hi_state_c = rd0_hs_v;
            rd0_hi16_c     = rd0_h16_v;
        end
        if (rd1_sram_gnt_v) begin
            rd1_grant_c    = 1'b1;
            rd1_use_sram_c = 1'b1;
            rd1_hi_live_c  = rd1_hl_v;
            rd1_hi_state_c = rd1_hs_v;
            rd1_hi16_c     = rd1_h16_v;
        end
        if (mir_sram_gnt_v) begin
            mirror_rd_grant_c    = 1'b1;
            mirror_rd_use_sram_c = 1'b1;
        end

        // Arbitrated priority upper-slice read enable (no spurious Slice-1 wakeup when lower-priority client stalls)
        for (int unsigned b = 0; b < 2; b = b + 1) begin
            sram_rd_hi_en_c[b] = c0_n_v[b] ? rmw_hl_v
                               : (c1_n_v[b] ? rd0_sram_hi_v
                               : (c2_n_v[b] && rd1_sram_hi_v));
        end
    end

    // Level 4: Bank 1RW SRAM Pin Drive & Next `wbuf` State
    logic [1:0]              sram_ce_c;
    logic [1:0]              sram_we_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [1:0]              sram_hi_ce_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [1:0]              sram_hi_we_c;
    logic [1:0][ROW_W-1:0]   sram_addr_c;
    logic [1:0][UVRF_W-1:0]  sram_wdata_c;
    logic [1:0]              wbuf_v_nxt_c;
    logic [1:0][ROW_W-1:0]   wbuf_row_nxt_c;
    logic [1:0][UVRF_W-1:0]  wbuf_data_nxt_c;
    logic [1:0]              wbuf_hi_live_nxt_c;

    always_comb begin : comb_lvl4_sram_ctrl
        for (int unsigned b = 0; b < 2; b = b + 1) begin
            logic wbuf_live_v;
            logic wr_hi_en_v;

            wbuf_live_v = wbuf_v_q[b] && !wbuf_kill_c[b];
            wr_hi_en_v  = (sram_must_wr_c[b] || !bw_en_c[b])
                        ? (wbuf_live_v && wbuf_hi_live_q[b])
                        : bw_hi_live_c[b];

            // Simplified flat CEB / GWEB / upper-slice CEB / upper-lane WEB (uses 2b wbuf_hi_live_q!)
            sram_ce_c[b]    = sram_rd_fire_c[b] || bw_en_c[b] || wbuf_live_v;
            sram_we_c[b]    = !sram_rd_fire_c[b] && (bw_en_c[b] || wbuf_live_v);
            // Decouple mirror_rd (64b Slice-0 only) from Slice-1 read mux select
            sram_hi_ce_c[b] = sram_rd_012_c[b] ? sram_rd_hi_en_c[b] : (wr_hi_en_v && !sram_rd_mir_c[b]);
            sram_hi_we_c[b] = !sram_rd_fire_c[b] && wr_hi_en_v;

            sram_addr_c[b]        = '0;
            sram_wdata_c[b]       = '0;
            wbuf_v_nxt_c[b]       = wbuf_live_v;
            wbuf_row_nxt_c[b]     = wbuf_row_q[b];
            wbuf_data_nxt_c[b]    = wbuf_data_q[b];
            wbuf_hi_live_nxt_c[b] = wbuf_hi_live_q[b];

            if (sram_rd_fire_c[b]) begin
                sram_addr_c[b] = sram_rd_row_c[b];
                if (bw_en_c[b]) begin
                    wbuf_v_nxt_c[b]       = 1'b1;
                    wbuf_row_nxt_c[b]     = bw_row_c[b];
                    wbuf_data_nxt_c[b]    = bw_data_c[b];
                    wbuf_hi_live_nxt_c[b] = bw_hi_live_c[b];
                end
            end else if (sram_must_wr_c[b]) begin
                sram_addr_c[b]        = wbuf_row_q[b];
                sram_wdata_c[b]       = wbuf_data_q[b];
                wbuf_v_nxt_c[b]       = 1'b1;
                wbuf_row_nxt_c[b]     = bw_row_c[b];
                wbuf_data_nxt_c[b]    = bw_data_c[b];
                wbuf_hi_live_nxt_c[b] = bw_hi_live_c[b];
            end else if (bw_en_c[b]) begin
                sram_addr_c[b]  = bw_row_c[b];
                sram_wdata_c[b] = bw_data_c[b];
                wbuf_v_nxt_c[b] = 1'b0;
            end else if (wbuf_live_v) begin
                sram_addr_c[b]  = wbuf_row_q[b];
                sram_wdata_c[b] = wbuf_data_q[b];
                wbuf_v_nxt_c[b] = 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Physical 2-Bank Asymmetric 4-Lane Sliced SRAM Array
    //   (`USE_ICS55_HARD_SRAM=0` == `1` Bit-Exact & Cycle-Exact)
    //   Slice 0 (`[127:0]`): Lane 0 `[63:0]` always written; Lane 1 `[127:64]`
    //     bit-write-masked via `WEB[127:64]` when `!sram_hi_en_c[gb]`.
    //   Slice 1+ (`[255:128]`): Entire upper `64x128_m4` macro chip-disabled
    //     (`CEB=1`) on both scalar reads and scalar writes when `!sram_hi_en_c[gb]`.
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
            // Pin-exact formal model driven strictly through active-low CEB/GWEB/WEB/A
            wire [ROW_W-1:0] a_idx_w = b_addr6_c[ROW_W-1:0];

            for (genvar gs = 0; gs < SLICES; gs = gs + 1) begin : g_slice
                if (gs == 0) begin : g_lo_slice
                    // Lane 0 ([63:0]) and Lane 1 ([127:64]) modeled as two clean unmasked 64b arrays
                    (* ram_style = "block" *) logic [63:0] mem_l0_q [0:BANK_DEPTH-1];
                    (* ram_style = "block" *) logic [63:0] mem_l1_q [0:BANK_DEPTH-1];
                    logic [63:0] q_l0_q;
                    logic [63:0] q_l1_q;

                    always_ff @(posedge clk_i) begin : ff_uvrf_sram_formal_l0
                        if (!b_ceb_c) begin
                            if (!b_gweb_c) begin
                                mem_l0_q[a_idx_w] <= sram_wdata_c[gb][63:0];
                            end else begin
                                q_l0_q <= mem_l0_q[a_idx_w];
                            end
                        end
                    end
                    always_ff @(posedge clk_i) begin : ff_uvrf_sram_formal_l1
                        if (!b_ceb_c) begin
                            if (!b_gweb_c) begin
                                if (sram_hi_we_c[gb]) begin
                                    mem_l1_q[a_idx_w] <= sram_wdata_c[gb][127:64];
                                end
                            end else begin
                                q_l1_q <= mem_l1_q[a_idx_w];
                            end
                        end
                    end
                    assign sram_q_w[gb][127:0]       = {q_l1_q, q_l0_q};
                    assign f_bank_watch_w[gb][127:0] = {mem_l1_q[tag_row(f_watch_tag_i)],
                                                        mem_l0_q[tag_row(f_watch_tag_i)]};
                end else begin : g_hi_slice
                    (* ram_style = "block" *) logic [127:0] mem_q [0:BANK_DEPTH-1];
                    logic [127:0] q_q;
                    logic b_ceb_hi_c;
                    assign b_ceb_hi_c = ~sram_hi_ce_c[gb];
                    always_ff @(posedge clk_i) begin : ff_uvrf_sram_formal_hi
                        if (!b_ceb_hi_c) begin
                            if (!b_gweb_c) begin
                                mem_q[a_idx_w] <= sram_wdata_c[gb][gs*128 +: 128];
                            end else begin
                                q_q <= mem_q[a_idx_w];
                            end
                        end
                    end
                    assign sram_q_w[gb][gs*128 +: 128]       = q_q;
                    assign f_bank_watch_w[gb][gs*128 +: 128] = mem_q[tag_row(f_watch_tag_i)];
                end
            end
`else
            // Verified official ICsprout55 55nm 64x128 1RW hard SRAM macros:
            //   UVRF_W = 128 -> 1 slice/bank (2 macros total)
            //   UVRF_W = 256 -> 2 slices/bank (4 macros total)
            for (genvar gs = 0; gs < SLICES; gs = gs + 1) begin : g_slice
                logic         s_ceb_c;
                logic [127:0] s_web_c;

                if (gs == 0) begin : g_lo_slice
                    assign s_ceb_c = b_ceb_c;
                    assign s_web_c = {{64{~sram_hi_we_c[gb]}},
                                      {64{b_gweb_c}}};
                end else begin : g_hi_slice
                    assign s_ceb_c = ~sram_hi_ce_c[gb];
                    assign s_web_c = {128{b_gweb_c}};
                end

                ics55_ecos_sram_64x128_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
                    #(.Q_NO_TOG(0))
`endif
`endif
                u_sram_64x128 (
                    .CLK  (clk_i),
                    .CEB  (s_ceb_c),
                    .GWEB (b_gweb_c),
                    .WEB  (s_web_c),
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

            for (genvar gs = 0; gs < SLICES; gs = gs + 1) begin : g_slice
                if (gs == 0) begin : g_lo_slice
                    (* ram_style = "block" *) logic [63:0] mem_l0_q [0:BANK_DEPTH-1];
                    (* ram_style = "block" *) logic [63:0] mem_l1_q [0:BANK_DEPTH-1];
                    logic [63:0] q_l0_q;
                    logic [63:0] q_l1_q;

                    always_ff @(posedge clk_i) begin : ff_uvrf_sram_behav_l0
                        if (!b_ceb_c) begin
                            if (!b_gweb_c) begin
                                mem_l0_q[sram_addr_c[gb]] <= sram_wdata_c[gb][63:0];
                            end else begin
                                q_l0_q <= mem_l0_q[sram_addr_c[gb]];
                            end
                        end
                    end
                    always_ff @(posedge clk_i) begin : ff_uvrf_sram_behav_l1
                        if (!b_ceb_c) begin
                            if (!b_gweb_c) begin
                                if (sram_hi_we_c[gb]) begin
                                    mem_l1_q[sram_addr_c[gb]] <= sram_wdata_c[gb][127:64];
                                end
                            end else begin
                                q_l1_q <= mem_l1_q[sram_addr_c[gb]];
                            end
                        end
                    end
                    assign sram_q_w[gb][127:0] = {q_l1_q, q_l0_q};
`ifdef FORMAL
                    assign f_bank_watch_w[gb][127:0] = {mem_l1_q[tag_row(f_watch_tag_i)],
                                                        mem_l0_q[tag_row(f_watch_tag_i)]};
`endif
                end else begin : g_hi_slice
                    (* ram_style = "block" *) logic [127:0] mem_q [0:BANK_DEPTH-1];
                    logic [127:0] q_q;
                    logic b_ceb_hi_c;
                    assign b_ceb_hi_c = ~sram_hi_ce_c[gb];
                    always_ff @(posedge clk_i) begin : ff_uvrf_sram_behav_hi
                        if (!b_ceb_hi_c) begin
                            if (!b_gweb_c) begin
                                mem_q[sram_addr_c[gb]] <= sram_wdata_c[gb][gs*128 +: 128];
                            end else begin
                                q_q <= mem_q[sram_addr_c[gb]];
                            end
                        end
                    end
                    assign sram_q_w[gb][gs*128 +: 128] = q_q;
`ifdef FORMAL
                    assign f_bank_watch_w[gb][gs*128 +: 128] = mem_q[tag_row(f_watch_tag_i)];
`endif
                end
            end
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
                hi_state_q[t]   <= HI_CLEAN_ZERO;
                fp80_hi16_q[t]  <= 16'd0;
            end
            for (int unsigned i = 0; i < 8; i = i + 1) begin
                st_hi16_arch_q[i] <= 16'd0;
            end
            st_restored_q        <= 8'h00;
            f89_v_q              <= '0;
            f89_tag_q            <= '0;
            f89_data_q           <= '0;

            ckpt_valid_q         <= '0;
            ckpt_spec_rat_q      <= '0;
            ckpt_younger_mask_q  <= '0;
            ckpt_younger_ckpts_q <= '0;

            wbuf_v_q             <= 2'b00;
            wbuf_row_q           <= '0;
            wbuf_data_q          <= '0;
            wbuf_hi_live_q       <= 2'b00;

            rmw_pend_q           <= 1'b0;
            rmw_tag_q            <= '0;
            rmw_wdata_q          <= '0;
            rmw_width_q          <= W_32;
            rmw_old_use_sram_q   <= 1'b0;
            rmw_old_bank_q       <= 1'b0;
            rmw_old_hi_live_q    <= 1'b0;
            rmw_old_byp_data_q   <= '0;

            rd0_rsp_v_q          <= 1'b0;
            rd0_rsp_use_sram_q   <= 1'b0;
            rd0_rsp_bank_q       <= 1'b0;
            rd0_rsp_hi_live_q    <= 1'b0;
            rd0_rsp_hi_state_q   <= HI_CLEAN_ZERO;
            rd0_rsp_hi16_q       <= 16'd0;
            rd0_rsp_byp_q        <= '0;

            rd1_rsp_v_q          <= 1'b0;
            rd1_rsp_use_sram_q   <= 1'b0;
            rd1_rsp_bank_q       <= 1'b0;
            rd1_rsp_hi_live_q    <= 1'b0;
            rd1_rsp_hi_state_q   <= HI_CLEAN_ZERO;
            rd1_rsp_hi16_q       <= 16'd0;
            rd1_rsp_byp_q        <= '0;

            mirror_rsp_v_q       <= 1'b0;
            mirror_rsp_use_sram_q <= 1'b0;
            mirror_rsp_bank_q    <= 1'b0;
            mirror_rsp_byp_q     <= 64'd0;
        end else begin : blk_uvrf_upd
            logic [ENTRIES-1:0]              next_free_v;
            logic [ENTRIES-1:0]              clr_tag_v;
            logic [ENTRIES-1:0]              next_rdy_v;
            logic [ENTRIES-1:0]              next_dval_v;
            logic                            do_save_v;
            logic [ARCH_REGS-1:0][TAG_W-1:0] save_rat_v;
            logic [ENTRIES-1:0]              save_ytags_v;
            logic [ENTRIES-1:0]              ym_v;
            logic [NUM_BR_CKPT-1:0]          yc_v;

            // 1. Commit architectural maps, owned mask & architectural FP80 hi16 table
            cmt_rat_q      <= cmt_rat_nxt_c;
            cmt_owned_q    <= cmt_owned_nxt_c;
            st_hi16_arch_q <= st_hi16_arch_nxt_c;
            st_restored_q  <= st_restored_nxt_c;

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
            //    Note: since alloc_take_mask_c <= free_mask_q,
            //    (alloc_take_mask_c | next_free_v) === (flush_i ? ~cmt_owned_nxt_c : (free_mask_q | reclaim_mask_c))
            //    decoupling comb_alloc completely from prf_ready_q, data_valid_q, hi_state_q, fp80_hi16_q, wbuf_v_q!
            if (flush_i) begin
                next_free_v = ~cmt_owned_nxt_c;
                clr_tag_v   = ~cmt_owned_nxt_c;
            end else begin
                next_free_v = (free_mask_q & ~alloc_take_mask_c) | reclaim_mask_c;
                clr_tag_v   = free_mask_q | reclaim_mask_c;
            end
            free_mask_q <= next_free_v;

            next_rdy_v   = (prf_ready_q  | wb_commit_mask_c) & ~clr_tag_v;
            next_dval_v  = (data_valid_q | wb_commit_mask_c) & ~clr_tag_v;
            prf_ready_q  <= next_rdy_v;
            data_valid_q <= next_dval_v;

            // 3b. Per-tag 2-bit hi_state_q & 16-bit fp80_hi16_q sideband update
            //     Even/odd bank interleaving -> 1 single 6-bit row compare per entry!
            for (int unsigned p = 0; p < ENTRIES; p = p + 1) begin
                if (clr_tag_v[p]) begin
                    hi_state_q[p]  <= HI_CLEAN_ZERO;
                    fp80_hi16_q[p] <= 16'd0;
                end else if (bw_en_c[p[0]] && (bw_row_c[p[0]] == ROW_W'(p >> 1))) begin
                    hi_state_q[p]  <= bw_hi_state_c[p[0]];
                    fp80_hi16_q[p] <= bw_hi16_c[p[0]];
                end
            end

            // 3c. Speculative f8/f9 context-restore staging buffer maintenance
            //     Uses direct 4-comparator tag_is_reclaimed_fn (zero 96:1 mux on reclaim_mask_c!)
            for (int unsigned s = 0; s < F89_SLOTS; s = s + 1) begin
                logic f89_recl_v;
                f89_recl_v = tag_is_reclaimed_fn(f89_tag_q[s], flush_i, do_restore_c, free_mask_q,
                                                 cmt_owned_q, restore_ytags_c, cmt_eff_c,
                                                 cmt_frees_old_c, cmt_old_tag_c, commit_ptag_i);
                if (flush_i) begin
                    f89_v_q[s] <= 1'b0;
                end else if (f89_v_q[s] && (f89_recl_v || f89_cmt_retire_c[s])) begin
                    f89_v_q[s] <= 1'b0;
                end

                if (f89_v_q[s]) begin
                    if (rmw_drain_valid_c && (rmw_tag_q == f89_tag_q[s])) begin
                        f89_data_q[s] <= rmw_merged_c[63:0];
                    end else if (wb0_direct_acc_c && (wb0_tag_i == f89_tag_q[s])) begin
                        f89_data_q[s] <= wb0_fmt_data_c[63:0];
                    end else if (wb1_direct_acc_c && (wb1_tag_i == f89_tag_q[s])) begin
                        f89_data_q[s] <= wb1_fmt_data_c[63:0];
                    end
                end

                if (alloc_fire_c) begin
                    for (int unsigned k = 0; k < LANES; k = k + 1) begin
                        if (alloc_f89_en_c[k] && (alloc_f89_slot_c[k] == F89_W'(s))) begin
                            f89_v_q[s]    <= 1'b1;
                            f89_tag_q[s]  <= alloc_new_tag_c[k];
                            f89_data_q[s] <= 64'd0;
                        end
                    end
                end
            end

            // 4. Branch Checkpoint Table Maintenance
            do_save_v    = ckpt_save_i && !alloc_blocked_c;
            save_rat_v   = alloc_fire_c ? ckpt_save_rat_c   : spec_rat_q;
            save_ytags_v = alloc_fire_c ? ckpt_save_ytags_c : '0;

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
            //    Direct 4-comparator tag_is_reclaimed_fn (zero 96:1 mux on clr_tag_v!)
            for (int unsigned b = 0; b < 2; b = b + 1) begin
                logic [TAG_W-1:0] old_wbt_v;
                logic [TAG_W-1:0] new_bwt_v;
                logic             old_ok_v;
                logic             new_ok_v;
                logic             load_bw_v;
                old_wbt_v = make_tag(wbuf_row_q[b], b[0]);
                new_bwt_v = make_tag(bw_row_c[b], b[0]);
                old_ok_v  = tag_in_range(old_wbt_v) && !free_mask_q[old_wbt_v] &&
                            !tag_is_reclaimed_fn(old_wbt_v, flush_i, do_restore_c, free_mask_q,
                                                 cmt_owned_q, restore_ytags_c, cmt_eff_c,
                                                 cmt_frees_old_c, cmt_old_tag_c, commit_ptag_i);
                new_ok_v  = tag_in_range(new_bwt_v) && !free_mask_q[new_bwt_v] &&
                            !tag_is_reclaimed_fn(new_bwt_v, flush_i, do_restore_c, free_mask_q,
                                                 cmt_owned_q, restore_ytags_c, cmt_eff_c,
                                                 cmt_frees_old_c, cmt_old_tag_c, commit_ptag_i);
                load_bw_v = (sram_rd_fire_c[b] && bw_en_c[b]) ||
                            (!sram_rd_fire_c[b] && sram_must_wr_c[b]);
                wbuf_v_q[b] <= wbuf_v_nxt_c[b] && (load_bw_v ? new_ok_v : old_ok_v);
            end
            wbuf_row_q     <= wbuf_row_nxt_c;
            wbuf_data_q    <= wbuf_data_nxt_c;
            wbuf_hi_live_q <= wbuf_hi_live_nxt_c;

            // Unconditionally register RMW/read pipeline payloads (outputs strictly gated by *_v_q / rmw_pend_q)
            // Eliminates late high-fanout *_grant_c clock-enable mux tree across 512+ datapath FFs!
            rmw_pend_q         <= rmw_rd_grant_c;
            rmw_tag_q          <= rmw_req_new_tag_c;
            rmw_wdata_q        <= rmw_req_wdata_c;
            rmw_width_q        <= rmw_req_width_c;
            rmw_old_use_sram_q <= rmw_rd_use_sram_c;
            rmw_old_bank_q     <= rmw_rd_bank_c;
            rmw_old_hi_live_q  <= rmw_rd_hi_live_c;
            rmw_old_byp_data_q <= rmw_rd_byp_data_c;

            // 6. Read response pipeline registers (strict 1-cycle sync latency)
            rd0_rsp_v_q        <= rd0_grant_c;
            rd0_rsp_use_sram_q <= rd0_use_sram_c;
            rd0_rsp_bank_q     <= rd0_tag_i[0];
            rd0_rsp_hi_live_q  <= rd0_hi_live_c;
            rd0_rsp_hi_state_q <= rd0_hi_state_c;
            rd0_rsp_hi16_q     <= rd0_hi16_c;
            rd0_rsp_byp_q      <= rd0_byp_data_c;

            rd1_rsp_v_q        <= rd1_grant_c;
            rd1_rsp_use_sram_q <= rd1_use_sram_c;
            rd1_rsp_bank_q     <= rd1_tag_i[0];
            rd1_rsp_hi_live_q  <= rd1_hi_live_c;
            rd1_rsp_hi_state_q <= rd1_hi_state_c;
            rd1_rsp_hi16_q     <= rd1_hi16_c;
            rd1_rsp_byp_q      <= rd1_byp_data_c;

            mirror_rsp_v_q        <= mirror_rd_grant_c;
            mirror_rsp_use_sram_q <= mirror_rd_use_sram_c;
            mirror_rsp_bank_q     <= mirror_rtag_c[0];
            mirror_rsp_byp_q      <= mirror_rd_byp_data_c;
        end
    end

    // -------------------------------------------------------------------------
    // Free-Count Population Count (3:2 Wallace CSA Compressor Tree) & Outputs
    // -------------------------------------------------------------------------
    logic [FCNT_W-1:0] free_cnt_c;
    always_comb begin : comb_free_cnt
        logic [FREE_GRPS-1:0][FCNT_W-1:0] v_cur;
        logic [FREE_GRPS-1:0][FCNT_W-1:0] v_nxt;
        logic [FCNT_W-1:0]                a_v, b_v, c_v, sum_v, cry_v;
        int unsigned                      n_cur;
        int unsigned                      n_nxt;

        v_cur = '0;
        v_nxt = '0;
        a_v   = '0;
        b_v   = '0;
        c_v   = '0;
        sum_v = '0;
        cry_v = '0;
        n_nxt = 0;

        for (int unsigned g = 0; g < FREE_GRPS; g = g + 1) begin
            logic [7:0] bv;
            logic [1:0] fa0, fa1, ha2;
            logic       s0, c1a, s1a, c2a;
            logic [2:0] hi3;
            bv = 8'd0;
            for (int unsigned b = 0; b < 8; b = b + 1) begin
                if ((g * 8 + b) < ENTRIES) begin
                    bv[b] = free_mask_q[g * 8 + b];
                end
            end
            fa0      = {1'b0, bv[0]} + {1'b0, bv[1]} + {1'b0, bv[2]};
            fa1      = {1'b0, bv[3]} + {1'b0, bv[4]} + {1'b0, bv[5]};
            ha2      = {1'b0, bv[6]} + {1'b0, bv[7]};
            s0       = fa0[0] ^ fa1[0] ^ ha2[0];
            c1a      = (fa0[0] & fa1[0]) | (fa0[0] & ha2[0]) | (fa1[0] & ha2[0]);
            s1a      = fa0[1] ^ fa1[1] ^ ha2[1];
            c2a      = (fa0[1] & fa1[1]) | (fa0[1] & ha2[1]) | (fa1[1] & ha2[1]);
            hi3      = {1'b0, c2a, s1a} + {2'b00, c1a};
            v_cur[g] = FCNT_W'({hi3, s0});
        end

        // 3:2 Carry-Save (Wallace) reduction: 12 -> 8 -> 6 -> 4 -> 3 -> 2, then 1 CPA
        n_cur = FREE_GRPS;
        for (int unsigned stg = 0; stg < 6; stg = stg + 1) begin
            if (n_cur > 2) begin
                v_nxt = '0;
                n_nxt = 0;
                for (int unsigned i = 0; i < FREE_GRPS; i = i + 3) begin
                    if ((i + 2) < n_cur) begin
                        a_v   = v_cur[i];
                        b_v   = v_cur[i + 1];
                        c_v   = v_cur[i + 2];
                        sum_v = a_v ^ b_v ^ c_v;
                        cry_v = ((a_v & b_v) | (a_v & c_v) | (b_v & c_v)) << 1;
                        v_nxt[n_nxt]     = sum_v;
                        v_nxt[n_nxt + 1] = cry_v;
                        n_nxt = n_nxt + 2;
                    end else begin
                        if (i < n_cur) begin
                            v_nxt[n_nxt] = v_cur[i];
                            n_nxt = n_nxt + 1;
                        end
                        if ((i + 1) < n_cur) begin
                            v_nxt[n_nxt] = v_cur[i + 1];
                            n_nxt = n_nxt + 1;
                        end
                    end
                end
                v_cur = v_nxt;
                n_cur = n_nxt;
            end
        end
        free_cnt_c = (n_cur >= 2) ? (v_cur[0] + v_cur[1]) : v_cur[0];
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

    wire [UVRF_W-1:0] rd0_raw_data_c = rd0_rsp_use_sram_q ? sram_q_w[rd0_rsp_bank_q] : rd0_rsp_byp_q;
    wire              rd0_show_hi_c  = rd0_rsp_hi_live_q ||
                                       (MUT_P3B_HISTATE_LEAK && (rd0_rsp_hi_state_q == HI_CLEAN_ZERO));
    assign rd0_ready_o           = rd0_grant_c;
    assign rd0_rsp_valid_o       = rd0_rsp_v_q;
    assign rd0_rsp_data_o        = rd0_rsp_v_q
                                 ? (rd0_show_hi_c ? rd0_raw_data_c
                                                  : {{(UVRF_W-64){1'b0}}, rd0_raw_data_c[63:0]})
                                 : '0;
    assign rd0_hi16_o            = rd0_rsp_v_q ? rd0_rsp_hi16_q : 16'd0;
    assign rd0_hi_state_o        = rd0_rsp_v_q ? rd0_rsp_hi_state_q : HI_CLEAN_ZERO;

    wire [UVRF_W-1:0] rd1_raw_data_c = rd1_rsp_use_sram_q ? sram_q_w[rd1_rsp_bank_q] : rd1_rsp_byp_q;
    wire              rd1_show_hi_c  = rd1_rsp_hi_live_q ||
                                       (MUT_P3B_HISTATE_LEAK && (rd1_rsp_hi_state_q == HI_CLEAN_ZERO));
    assign rd1_ready_o           = rd1_grant_c;
    assign rd1_rsp_valid_o       = rd1_rsp_v_q;
    assign rd1_rsp_data_o        = rd1_rsp_v_q
                                 ? (rd1_show_hi_c ? rd1_raw_data_c
                                                  : {{(UVRF_W-64){1'b0}}, rd1_raw_data_c[63:0]})
                                 : '0;
    assign rd1_hi16_o            = rd1_rsp_v_q ? rd1_rsp_hi16_q : 16'd0;
    assign rd1_hi_state_o        = rd1_rsp_v_q ? rd1_rsp_hi_state_q : HI_CLEAN_ZERO;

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
    assign st_hi16_arch_o        = st_hi16_arch_q;

`ifdef FORMAL
    wire [UVRF_W-1:0] f_watch_raw_w = f_bank_watch_w[f_watch_tag_i[0]];
    assign f_watch_sram_raw_o     = f_watch_raw_w;
    assign f_watch_sram_data_o    = (hi_state_q[f_watch_tag_i] == HI_LIVE_VEC)
                                  ? f_watch_raw_w
                                  : {{(UVRF_W-64){1'b0}}, f_watch_raw_w[63:0]};
    assign f_cmt_owned_o          = cmt_owned_q;
    assign f_data_valid_o         = data_valid_q;
    assign f_hi_state_o           = hi_state_q;
    assign f_fp80_hi16_o          = fp80_hi16_q;
    assign f_st_restored_o        = st_restored_q;
    assign f_f89_v_o              = f89_v_q;
    assign f_f89_tag_o            = f89_tag_q;
    assign f_f89_data_o           = f89_data_q;
    assign f_rmw_pend_o           = rmw_pend_q;
    assign f_rmw_tag_o            = rmw_tag_q;
    assign f_wbuf_v_o             = wbuf_v_q;
    assign f_wbuf_row_o           = wbuf_row_q;
    for (genvar fb = 0; fb < 2; fb = fb + 1) begin : g_f_wbuf_mask
        wire [TAG_W-1:0] f_wbt_w = make_tag(wbuf_row_q[fb], fb[0]);
        assign f_wbuf_data_o[fb] = (tag_in_range(f_wbt_w) && (hi_state_q[f_wbt_w] == HI_LIVE_VEC))
                                 ? wbuf_data_q[fb]
                                 : {{(UVRF_W-64){1'b0}}, wbuf_data_q[fb][63:0]};
    end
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

    // Self-contained k=1 universal watched-tag inductive proof that wbuf_hi_live_q matches hi_state_q
    wire [ROW_W-1:0] f_w_row_w  = tag_row(f_watch_tag_i);
    wire             f_w_bank_w = f_watch_tag_i[0];
    always_comb begin : comb_formal_wbuf_hl_inv
        if (rst_n_i && tag_in_range(f_watch_tag_i) &&
            wbuf_v_q[f_w_bank_w] && (wbuf_row_q[f_w_bank_w] == f_w_row_w)) begin
            assert(wbuf_hi_live_q[f_w_bank_w] == (hi_state_q[f_watch_tag_i] == HI_LIVE_VEC));
        end
    end
`endif

endmodule : mosaic_uvrf

`resetall
`default_nettype wire
`endif // MOSAIC_UVRF_SV_
