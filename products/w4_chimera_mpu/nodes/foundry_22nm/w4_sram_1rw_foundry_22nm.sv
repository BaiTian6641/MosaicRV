// ============================================================================
// w4_sram_1rw_foundry_22nm.sv -- Generic 22nm Ultra-Low-Leakage Foundry 1RW
// SRAM Wrapper with Hamming(72,64) SECDED ECC, MBIST Port Mux, and SLP/SD
// Retention/Shutdown Power Modes.
//
// Features:
//   - Full 64-bit data + 8-bit Hamming(72,64) SECDED ECC (corrects 1-bit
//     errors in-flight, flags 2-bit uncorrectable errors via `ecc_dbe_o`).
//   - Integrated MBIST bypass mux for foundry manufacturing test.
//   - Retention Sleep (`slp_i`) and Deep Shutdown (`sd_i`) output clamping.
//   - Clean `ifdef USE_FOUNDRY_22NM_SRAM_MACRO blackbox hook for foundry
//     SRAM compiler macros + fully synthesizable behavioral 72b 1RW fallback.
//   - Strictly R01-compliant, zero latches, Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef W4_SRAM_1RW_FOUNDRY_22NM_SV_
`define W4_SRAM_1RW_FOUNDRY_22NM_SV_

`default_nettype none

module w4_sram_1rw_foundry_22nm #(
    parameter int unsigned DEPTH   = 256,
    localparam int unsigned ADDR_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH)
) (
    input  logic              clk_i,
    input  logic              rst_ni,

    // Functional 64-bit 1RW interface (full-word write for clean ECC update)
    input  logic              ce_i,
    input  logic              we_i,
    input  logic [ADDR_W-1:0] addr_i,
    input  logic [63:0]       wdata_i,
    output logic [63:0]       rdata_o,

    // ECC controls & status
    input  logic              ecc_en_i,
    output logic              ecc_sbe_o,
    output logic              ecc_dbe_o,
    output logic [7:0]        ecc_syndrome_o,

    // Power-management pins (active-high)
    input  logic              slp_i,         // Retention sleep (blocks access, retains contents)
    input  logic              sd_i,          // Deep shutdown (clamps outputs to 0)

    // MBIST manufacturing test interface (raw 72-bit codeword access)
    input  logic              mbist_en_i,
    input  logic              mbist_ce_i,
    input  logic              mbist_we_i,
    input  logic [ADDR_W-1:0] mbist_addr_i,
    input  logic [71:0]       mbist_wdata_i,
    output logic [71:0]       mbist_rdata_o
);

  // Maps data bit index i (0..63) to non-power-of-two Hamming codeword position (3..71)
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

  // --------------------------------------------------- MBIST / Power Muxing
  logic              eff_ce_c;
  logic              eff_we_c;
  logic [ADDR_W-1:0] eff_addr_c;
  logic [71:0]       eff_wdata_c;
  logic [71:0]       raw_rdata_c;
  logic              rd_valid_q;

  assign eff_ce_c    = !(slp_i || sd_i) && (mbist_en_i ? mbist_ce_i : ce_i);
  assign eff_we_c    = mbist_en_i ? mbist_we_i   : we_i;
  assign eff_addr_c  = mbist_en_i ? mbist_addr_i : addr_i;
  assign eff_wdata_c = mbist_en_i ? mbist_wdata_i : {ecc_encode64(wdata_i), wdata_i};

  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rd_valid
    if (!rst_ni) begin
      rd_valid_q <= 1'b0;
    end else begin
      rd_valid_q <= eff_ce_c && !eff_we_c && !mbist_en_i;
    end
  end

`ifdef USE_FOUNDRY_22NM_SRAM_MACRO
  foundry_22nm_sp_sram_72b #(
      .DEPTH (DEPTH)
  ) u_foundry_22nm_sram (
      .CLK  (clk_i),
      .CEB  (!eff_ce_c),
      .WEB  (!eff_we_c),
      .A    (eff_addr_c),
      .D    (eff_wdata_c),
      .SLP  (slp_i),
      .SD   (sd_i),
      .Q    (raw_rdata_c)
  );
`else
  logic [71:0] mem_q [0:DEPTH-1];
  logic [71:0] raw_rdata_q;

  always_ff @(posedge clk_i) begin : ff_sram_array
    if (eff_ce_c) begin
      if (eff_we_c) begin
        mem_q[eff_addr_c] <= eff_wdata_c;
      end else begin
        raw_rdata_q <= mem_q[eff_addr_c];
      end
    end
  end

  assign raw_rdata_c = sd_i ? 72'd0 : raw_rdata_q;
`endif

  // ------------------------------------------------ SECDED Decode & Correct
  logic [63:0] raw_d_c;
  logic [7:0]  raw_p_c;
  logic [6:0]  syn_c;
  logic        ov_err_c;
  logic [63:0] corr_d_c;

  assign raw_d_c = raw_rdata_c[63:0];
  assign raw_p_c = raw_rdata_c[71:64];

  always_comb begin : comb_secded_dec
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

  assign rdata_o        = sd_i ? 64'd0 : corr_d_c;
  assign mbist_rdata_o  = raw_rdata_c;
  assign ecc_sbe_o      = rd_valid_q && ecc_en_i && !sd_i && ov_err_c;
  assign ecc_dbe_o      = rd_valid_q && ecc_en_i && !sd_i && !ov_err_c && (syn_c != 7'd0);
  assign ecc_syndrome_o = rd_valid_q ? {ov_err_c, syn_c} : 8'd0;

endmodule : w4_sram_1rw_foundry_22nm

`default_nettype wire
`endif // W4_SRAM_1RW_FOUNDRY_22NM_SV_
