// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_tile_l0_data_ics55.sv -- ICsprout55 v2 (55nm) Hard-SRAM Data Array Wrapper
// for MosaicRV W4-Chimera-MPU Banked Tile-L0 (`mosaic_tile_l0_bank`).
//
// Geometry (per bank, W4_STD_PROD: SETS=64, WAYS=4, NUM_BANKS=4 -> 64 lines/bank):
//   * 4 x `ics55_ecos_sram_64x128_m4` single-port 1RW hard SRAM macros per bank
//     (one 64x128 macro per 128-bit sector; 4 banks x 4 macros = 16 macros =
//     16 KiB total, 0.314 mm^2 bare macro silicon area).
//
// Power & Protocol Features:
//   * Active-low `CEB` bank + 128-bit slice gating:
//       - Idle bank (`!rd_en_i && !wr_en_i`): all 4 macros asleep (`CEB = 4'b1111`).
//       - Narrow scalar 1B-8B load hit (`rd_en_i=1`): only slices selected by
//         `rd_slice_mask_i` wake (`CEB=0`), keeping 3/4 bank macros asleep
//         (-75% bank SRAM read energy; 1 of 16 Tile-L0 macros active).
//       - Partial committed-store update (`wr_en_i=1`): only slices with
//         non-zero byte write enables wake (`CEB=0, GWEB=0`) with active-low
//         byte-expanded bit mask `WEB[127:0]`.
//   * Margin pins tied to datasheet default characterized setting
//     (`MARE = 1'b0`, `MAR = 4'b1000`, strictly non-X).
//   * 1-cycle synchronous read latency matching `SYNC_DATA_RD = 1`.
//
// Active negative-control mutants (none defined in normal builds):
//   - MOSAIC_L0_ICS55_MUTANT_BAD_WEB : invert active-low WEB write-mask polarity
//   - MOSAIC_L0_ICS55_MUTANT_BAD_LAT : add +1 cycle read latency (2-cycle read)
// ============================================================================

`ifndef W4_TILE_L0_DATA_ICS55_SV_
`define W4_TILE_L0_DATA_ICS55_SV_

`default_nettype none

module w4_tile_l0_data_ics55 #(
    parameter int unsigned DEPTH  = 64,
    localparam int unsigned ADDR_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH)
) (
    input  logic              clk_i,
    input  logic              rd_en_i,
    input  logic [3:0]        rd_slice_mask_i,
    input  logic              wr_en_i,
    input  logic [ADDR_W-1:0] addr_i,
    input  logic [511:0]      wdata_i,
    input  logic [63:0]       wbe_i,
    output logic [511:0]      rdata_o,
    output logic [3:0]        active_slices_o
`ifdef FORMAL
    , output logic [(DEPTH*512)-1:0] f_mem_flat_o
`endif
);

    // Zero-extend bank line address to 6-bit macro address A[5:0] (DEPTH <= 64)
    logic [5:0] addr6_c;
    generate
        if (ADDR_W >= 6) begin : g_addr_eq6
            assign addr6_c = addr_i[5:0];
        end else begin : g_addr_lt6
            assign addr6_c = {{(6 - ADDR_W){1'b0}}, addr_i};
        end
    endgenerate

    // Per-128b-slice active-low chip enable (CEB), global write enable (GWEB),
    // and bit-level write enable (WEB[127:0])
    logic [3:0]   wr_slice_en_c;
    logic [3:0]   rd_slice_en_c;
    logic [3:0]   slice_act_c;
    logic [3:0]   ceb_c;
    logic [3:0]   gweb_c;
    logic [127:0] web_c [0:3];
    logic [511:0] q_raw_w;

    always_comb begin : comb_ics55_ctrl
        for (int unsigned s = 0; s < 4; s = s + 1) begin
            wr_slice_en_c[s] = wr_en_i && (|wbe_i[s * 16 +: 16]);
            rd_slice_en_c[s] = rd_en_i && !wr_en_i && rd_slice_mask_i[s];
            slice_act_c[s]   = wr_slice_en_c[s] || rd_slice_en_c[s];
            ceb_c[s]         = ~slice_act_c[s];
            gweb_c[s]        = ~wr_slice_en_c[s];
            for (int unsigned b = 0; b < 16; b = b + 1) begin
`ifdef MOSAIC_L0_ICS55_MUTANT_BAD_WEB
                // Negative control (a): inverted WEB write-mask polarity
                web_c[s][b * 8 +: 8] = wbe_i[s * 16 + b] ? 8'hFF : 8'h00;
`else
                // Active-low bit write enable: 0 = write bit, 1 = preserve bit
                web_c[s][b * 8 +: 8] = wbe_i[s * 16 + b] ? 8'h00 : 8'hFF;
`endif
            end
        end
    end

    assign active_slices_o = slice_act_c;

    // Datasheet default characterized margin option: MARE=0, MAR=4'b1000
    localparam logic       MARE_TIED = 1'b0;
    localparam logic [3:0] MAR_TIED  = 4'b1000;

`ifdef FORMAL
    // Pin-exact formal 1RW behavioral equivalent of 4x ics55_ecos_sram_64x128_m4
    // driven strictly through CEB, GWEB, WEB[127:0], A[5:0], D[127:0], MARE, MAR.
    genvar gs;
    generate
        for (gs = 0; gs < 4; gs = gs + 1) begin : g_slice_formal
            logic [127:0] mem_q [0:DEPTH-1];
            logic [127:0] q_q;
            wire  [ADDR_W-1:0] a_idx_w = addr6_c[ADDR_W-1:0];

            always_ff @(posedge clk_i) begin : ff_macro_formal
                if (!ceb_c[gs]) begin
                    if (!gweb_c[gs]) begin
                        for (int unsigned by = 0; by < 16; by = by + 1) begin
                            if (web_c[gs][by * 8 +: 8] == 8'h00) begin
                                mem_q[a_idx_w][by * 8 +: 8] <= wdata_i[gs * 128 + by * 8 +: 8];
                                q_q[by * 8 +: 8]            <= wdata_i[gs * 128 + by * 8 +: 8];
                            end
                        end
                    end else begin
                        q_q <= mem_q[a_idx_w];
                    end
                end
            end

            assign q_raw_w[gs * 128 +: 128] = q_q;

            for (genvar gd = 0; gd < DEPTH; gd = gd + 1) begin : g_f_obs_d
                assign f_mem_flat_o[gd * 512 + gs * 128 +: 128] = mem_q[gd];
            end

            always @(posedge clk_i) begin : formal_web_uniform
                for (int unsigned by = 0; by < 16; by = by + 1) begin
                    assert((web_c[gs][by * 8 +: 8] == 8'h00) || (web_c[gs][by * 8 +: 8] == 8'hFF));
                end
            end
        end
    endgenerate

    always @(posedge clk_i) begin : formal_ics55_pin_props
        // Strict single-port 1RW exclusion: never read & write simultaneously
        assert(!(rd_en_i && wr_en_i));
        // Active slice telemetry is exact complement of active-low CEB
        assert(active_slices_o == ~ceb_c);
        // Idle bank: all 4 macros asleep (CEB = 4'b1111)
        if (!rd_en_i && !wr_en_i) begin
            assert(ceb_c == 4'b1111);
        end
        // Read cycle: exact slice CEB gating & GWEB=1 on all slices
        if (rd_en_i && !wr_en_i) begin
            assert(ceb_c  == ~rd_slice_mask_i);
            assert(gweb_c == 4'b1111);
        end
        // Write cycle: only written slices awake (CEB=0, GWEB=0)
        if (wr_en_i && !rd_en_i) begin
            assert(ceb_c  == ~wr_slice_en_c);
            assert(gweb_c == ~wr_slice_en_c);
        end
        // Margin pins strictly at datasheet characterized values
        assert(MARE_TIED == 1'b0);
        assert(MAR_TIED  == 4'b1000);
    end
`else
    // Real ICsprout55 v2 hard-SRAM macro array: 4 x ics55_ecos_sram_64x128_m4.
    // Under simulation (`!SYNTHESIS && !ICS55_SRAM_STUB`), set built-in
    // `Q_NO_TOG=0` so `ics55_ecos_sram_64x128_m4.v` updates `Q` cleanly after
    // `#Trcqx` via `-> EVQ` rather than executing a 0-delay blocking
    // `Q_int = Q_tmp` shoot-through on back-to-back posedge reads.
    genvar gs;
    generate
        for (gs = 0; gs < 4; gs = gs + 1) begin : g_slice
            ics55_ecos_sram_64x128_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
                #(.Q_NO_TOG(0))
`endif
`endif
                u_sram_64x128 (
                .CLK  (clk_i),
                .A    (addr6_c),
                .D    (wdata_i[gs * 128 +: 128]),
                .CEB  (ceb_c[gs]),
                .GWEB (gweb_c[gs]),
                .WEB  (web_c[gs]),
                .MARE (MARE_TIED),
                .MAR  (MAR_TIED),
                .Q    (q_raw_w[gs * 128 +: 128])
            );
        end
    endgenerate
`endif

`ifdef MOSAIC_L0_ICS55_MUTANT_BAD_LAT
    // Negative control (b): +1 cycle read latency (2-cycle instead of 1-cycle)
    logic [511:0] rdata_bad_lat_q;
    always_ff @(posedge clk_i) begin : ff_mutant_bad_lat
        rdata_bad_lat_q <= q_raw_w;
    end
    assign rdata_o = rdata_bad_lat_q;
`else
    assign rdata_o = q_raw_w;
`endif

endmodule

`default_nettype wire
`endif // W4_TILE_L0_DATA_ICS55_SV_
