// ============================================================================
// w4_sram_1rw_adv_ecc.sv -- Advanced 5nm / 3nm Dual-Rail Foundry 1RW SRAM
// Wrapper for MosaicRV W4-Chimera-MPU.
//
// Features:
//   - Dual-rail (`VDD_CORE` / `VDD_SRAM`) power-good & isolation clamping hooks.
//   - Full Hamming(72,64) SECDED ECC (1-bit correction, 2-bit detection).
//   - Programmable Spare-Row Redundancy Repair CAM (`REPAIR_ROWS = 2`) routing
//     defective physical rows seamlessly to spare 72-bit storage rows.
//   - Integrated MBIST raw 72-bit bypass mux and `SLP`/`SD` power control.
//   - Zero $mod/$div, zero latches, Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef W4_SRAM_1RW_ADV_ECC_SV_
`define W4_SRAM_1RW_ADV_ECC_SV_

`default_nettype none

module w4_sram_1rw_adv_ecc #(
    parameter int unsigned DEPTH       = 256,
    parameter int unsigned REPAIR_ROWS = 2,
    localparam int unsigned ADDR_W     = (DEPTH <= 1) ? 1 : $clog2(DEPTH)
) (
    input  logic                                clk_i,
    input  logic                                rst_ni,

    // Dual-rail supply & isolation control hooks
    input  logic                                vdd_core_ok_i,
    input  logic                                vdd_sram_ok_i,
    input  logic                                iso_en_i,
    input  logic                                slp_i,
    input  logic                                sd_i,

    // Functional 64-bit 1RW interface
    input  logic                                ce_i,
    input  logic                                we_i,
    input  logic [ADDR_W-1:0]                   addr_i,
    input  logic [63:0]                         wdata_i,
    output logic [63:0]                         rdata_o,

    // SECDED ECC status
    input  logic                                ecc_en_i,
    output logic                                ecc_sbe_o,
    output logic                                ecc_dbe_o,
    output logic [7:0]                          ecc_syndrome_o,

    // Spare-row redundancy fuse programming (efuse-loaded at boot)
    input  logic [REPAIR_ROWS-1:0]              repair_en_i,
    input  logic [REPAIR_ROWS*ADDR_W-1:0]       repair_addr_i,
    output logic                                repair_hit_o,

    // MBIST raw 72-bit test interface
    input  logic                                mbist_en_i,
    input  logic                                mbist_ce_i,
    input  logic                                mbist_we_i,
    input  logic [ADDR_W-1:0]                   mbist_addr_i,
    input  logic [71:0]                         mbist_wdata_i,
    output logic [71:0]                         mbist_rdata_o
);

  function automatic logic [6:0] ecc_pos(input int unsigned i);
    begin
      if (i == 0) begin
        ecc_pos = 7'd3;
      end else if (i <= 3) begin
        ecc_pos = 7'(i + 4);
      end else if (i <= 10) begin
        ecc_pos = 7'(i + 5);
      end else if (i <= 25) begin
        ecc_pos = 7'(i + 6);
      end else if (i <= 56) begin
        ecc_pos = 7'(i + 7);
      end else begin
        ecc_pos = 7'(i + 8);
      end
    end
  endfunction

  function automatic logic [7:0] ecc_encode64(input logic [63:0] d);
    logic [7:0] p;
    logic [6:0] pos;
    begin
      p = 8'd0;
      for (int unsigned b = 0; b < 7; b = b + 1) begin
        for (int unsigned i = 0; i < 64; i = i + 1) begin
          pos = ecc_pos(i);
          if (pos[b]) begin
            p[b] = p[b] ^ d[i];
          end
        end
      end
      p[7] = (^d) ^ (^p[6:0]);
      ecc_encode64 = p;
    end
  endfunction

  // ------------------------------------------------ Dual-Rail Power & MBIST
  logic              rails_ok_c;
  logic              output_clamp_c;
  logic              eff_ce_c;
  logic              eff_we_c;
  logic [ADDR_W-1:0] eff_addr_c;
  logic [71:0]       eff_wdata_c;

  assign rails_ok_c     = vdd_core_ok_i && vdd_sram_ok_i && !slp_i && !sd_i && !iso_en_i;
  assign output_clamp_c = iso_en_i || sd_i || !vdd_core_ok_i || !vdd_sram_ok_i;
  assign eff_ce_c       = rails_ok_c && (mbist_en_i ? mbist_ce_i : ce_i);
  assign eff_we_c       = mbist_en_i ? mbist_we_i   : we_i;
  assign eff_addr_c     = mbist_en_i ? mbist_addr_i : addr_i;
  assign eff_wdata_c    = mbist_en_i ? mbist_wdata_i : {ecc_encode64(wdata_i), wdata_i};

  // ---------------------------------------------- Redundancy Repair Lookup
  localparam int unsigned REP_IDX_W = (REPAIR_ROWS <= 1) ? 1 : $clog2(REPAIR_ROWS);
  logic                 rep_hit_c;
  logic [REP_IDX_W-1:0] rep_idx_c;

  always_comb begin : comb_repair_cam
    rep_hit_c = 1'b0;
    rep_idx_c = {REP_IDX_W{1'b0}};
    for (int unsigned r = 0; r < REPAIR_ROWS; r = r + 1) begin
      if (!rep_hit_c && repair_en_i[r] &&
          (repair_addr_i[r*ADDR_W +: ADDR_W] == eff_addr_c)) begin
        rep_hit_c = 1'b1;
        rep_idx_c = REP_IDX_W'(r);
      end
    end
  end

  logic        rd_valid_q;
  logic        rd_rep_hit_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_adv_ctrl
    if (!rst_ni) begin
      rd_valid_q   <= 1'b0;
      rd_rep_hit_q <= 1'b0;
    end else begin
      rd_valid_q   <= eff_ce_c && !eff_we_c && !mbist_en_i;
      rd_rep_hit_q <= eff_ce_c && rep_hit_c;
    end
  end

  // Main array + spare redundancy rows
  logic [71:0] main_rdata_c;
  logic [71:0] spare_mem_q [0:REPAIR_ROWS-1];
  logic [71:0] spare_rdata_q;

  always_ff @(posedge clk_i) begin : ff_spare_rows
    if (eff_ce_c && rep_hit_c) begin
      if (eff_we_c) begin
        spare_mem_q[rep_idx_c] <= eff_wdata_c;
      end else begin
        spare_rdata_q <= spare_mem_q[rep_idx_c];
      end
    end
  end

`ifdef USE_FOUNDRY_5_3_SRAM_MACRO
  adv_dualrail_sp_sram_72b #(
      .DEPTH (DEPTH)
  ) u_adv_sram (
      .CLK    (clk_i),
      .CEB    (!(eff_ce_c && !rep_hit_c)),
      .WEB    (!eff_we_c),
      .A      (eff_addr_c),
      .D      (eff_wdata_c),
      .SLP    (slp_i),
      .SD     (sd_i),
      .ISO    (iso_en_i),
      .Q      (main_rdata_c)
  );
`else
  logic [71:0] mem_q [0:DEPTH-1];
  logic [71:0] main_rdata_q;

  always_ff @(posedge clk_i) begin : ff_main_array
    if (eff_ce_c && !rep_hit_c) begin
      if (eff_we_c) begin
        mem_q[eff_addr_c] <= eff_wdata_c;
      end else begin
        main_rdata_q <= mem_q[eff_addr_c];
      end
    end
  end

  assign main_rdata_c = main_rdata_q;
`endif

  logic [71:0] raw_rdata_c;
  assign raw_rdata_c = output_clamp_c ? 72'd0
                     : (rd_rep_hit_q ? spare_rdata_q : main_rdata_c);

  // ------------------------------------------------ SECDED Decode & Correct
  logic [63:0] raw_d_c;
  logic [7:0]  raw_p_c;
  logic [6:0]  syn_c;
  logic        ov_err_c;
  logic [63:0] corr_d_c;

  assign raw_d_c = raw_rdata_c[63:0];
  assign raw_p_c = raw_rdata_c[71:64];

  always_comb begin : comb_adv_secded
    logic [6:0] pos;
    syn_c = 7'd0;
    for (int unsigned b = 0; b < 7; b = b + 1) begin
      syn_c[b] = raw_p_c[b];
      for (int unsigned i = 0; i < 64; i = i + 1) begin
        pos = ecc_pos(i);
        if (pos[b]) begin
          syn_c[b] = syn_c[b] ^ raw_d_c[i];
        end
      end
    end
    ov_err_c = (^raw_d_c) ^ (^raw_p_c);

    for (int unsigned i = 0; i < 64; i = i + 1) begin
      corr_d_c[i] = raw_d_c[i] ^ (ecc_en_i && ov_err_c && (syn_c == ecc_pos(i)));
    end
  end

  assign rdata_o        = output_clamp_c ? 64'd0 : corr_d_c;
  assign mbist_rdata_o  = raw_rdata_c;
  assign repair_hit_o   = rd_rep_hit_q;
  assign ecc_sbe_o      = rd_valid_q && ecc_en_i && !output_clamp_c && ov_err_c;
  assign ecc_dbe_o      = rd_valid_q && ecc_en_i && !output_clamp_c && !ov_err_c && (syn_c != 7'd0);
  assign ecc_syndrome_o = rd_valid_q ? {ov_err_c, syn_c} : 8'd0;

endmodule : w4_sram_1rw_adv_ecc

`default_nettype wire
`endif // W4_SRAM_1RW_ADV_ECC_SV_
