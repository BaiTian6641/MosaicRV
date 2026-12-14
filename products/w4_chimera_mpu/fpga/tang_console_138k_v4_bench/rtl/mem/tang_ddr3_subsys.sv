// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_ddr3_subsys.sv -- 1 GiB Physical DDR3 SDRAM Subsystem
// (`0x4000_0000 .. 0x7FFF_FFFF`, 2x SK hynix `H5TQ4G63EFR-RDC`, 32-bit DQ
// `SSTL15`/`SSTL15D` on Sipeed Tang Console 138K `GW5AST-LV138PG484AC1/I0`).
//
// Native 256-bit (32-Byte) Burst Interface for `tang_l2_cache_64k`:
//   * Each 64B L2 line refill / dirty writeback uses ONLY 2 DDR3 BL8 bursts!
//   * When `L2_EN = 0` (uncached bypass), 64-bit accesses use byte-granular
//     `mem_req_wstrb_i[31:0]` (`app_wdf_mask = ~mem_req_wstrb_i`).
//
// Three Clean Modes:
//   1. `-DGOWIN_DDR3_EMIF` + `-DTANG138K_ENABLE_DDR3_PINS` (Official Gowin EDA):
//      Instantiates Gowin `DDR3_Memory_Interface_Top` (`400 MHz` memory_clk,
//      `1:4` ratio -> `100 MHz` `ddr_ui_clk`, `29b` addr = `{1'b0, addr32, 3'b000}`)
//      with a glitch-free 2-FF req/ack toggle CDC bridge between `clk_i` (SoC)
//      and `ddr_ui_clk` (100 MHz DDR3 EMIF)!
//   2. Verilator Full-SoC Simulation (`SIM_DDR_LATENCY = 1`):
//      1 MiB (`SIM_WORDS/4 x 256b`) behavioral DDR3 array with configurable
//      read latency (`ddr_lat_cyc_i`) & calibration startup sequence.
//   3. Open-Source Yosys GW5A Fallback (`!GOWIN_DDR3_EMIF && SIM_DDR_LATENCY = 0`):
//      256 KiB compact unreset BSRAM backing (preserved cleanly for OSS flow).
// ============================================================================

`ifndef TANG_DDR3_SUBSYS_SV_
`define TANG_DDR3_SUBSYS_SV_

`default_nettype none

module tang_ddr3_subsys #(
    /* verilator lint_off UNUSEDPARAM */
    parameter int unsigned SIM_WORDS         = 131072, // 131072 x 8B = 1 MiB in sim
    parameter bit          SIM_DDR_LATENCY   = 1'b1,
    parameter bit          ENABLE_DDR3_PINS  = 1'b0,
    parameter bit          COMPACT_BSRAM_MAP = 1'b0
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic         clk_i,
    input  logic         rst_i,

    // Native 256-bit (32-Byte) Burst Slave (from `tang_l2_cache_64k`)
    input  logic         mem_req_valid_i,
    output logic         mem_req_ready_o,
    input  logic         mem_req_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [24:0]  mem_req_addr32_i, // 32B block address (`adr[29:5]`, 1 GiB)
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [255:0] mem_req_wdata_i,
    input  logic [31:0]  mem_req_wstrb_i,  // Active-HIGH byte enables
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [5:0]   ddr_lat_cyc_i = 6'd0,
    input  logic         is_dma_i      = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic         mem_rsp_valid_o,
    output logic [255:0] mem_rsp_rdata_o,

    output logic         ddr_calib_done_o,
    output logic         ddr_is_real_emif_o
`ifdef GOWIN_DDR3_EMIF
    ,
    // Physical DDR3 PLL clock hooks (`PLL_L[0]` in `tang_console_138k_v3_gowin_top`)
    input  logic         ddr_ref_clk_i,     // 50 MHz V22 reference clock
    input  logic         ddr_mem_clk_i,     // 400 MHz PLL CLKOUT2 (`ENCLK2 = ddr_pll_stop_o`)
    input  logic         ddr_pll_lock_i,    // PLL_INIT O_LOCK
    output logic         ddr_pll_stop_o     // Drives PLL.ENCLK2 directly (per Sipeed ref!)
`endif
`ifdef TANG138K_ENABLE_DDR3_PINS
    ,
    output logic [14:0]  ddr_addr_o,        // A[14:0] (2x H5TQ4G63EFR-RDC = 15-bit Row!)
    output logic [2:0]   ddr_bank_o,        // BA[2:0] (8 banks)
    inout  wire  [31:0]  ddr_dq_io,         // 32-bit DQ (SSTL15)
    inout  wire  [3:0]   ddr_dqs_io,        // 4x DQS_P  (SSTL15D)
    inout  wire  [3:0]   ddr_dqs_nio,       // 4x DQS_N  (SSTL15D)
    output logic [3:0]   ddr_dm_o,
    output logic         ddr_ck_o,          // CK_P (L3, SSTL15D)
    output logic         ddr_ck_no,         // CK_N (K3, SSTL15D)
    output logic         ddr_cke_o,
    output logic         ddr_cs_o,
    output logic         ddr_ras_o,
    output logic         ddr_cas_o,
    output logic         ddr_we_o,
    output logic         ddr_odt_o,
    output logic         ddr_reset_no
`endif
);

`ifdef GOWIN_DDR3_EMIF
  // =========================================================================
  // 1. REAL PHYSICAL 1 GiB DDR3 EMIF (`DDR3_Memory_Interface_Top`, 400 MHz / 1:4)
  //    + Glitch-Free 2-FF Req/Ack Toggle CDC Bridge (`clk_i` <-> `ddr_ui_clk`)
  // =========================================================================
  assign ddr_is_real_emif_o = 1'b1;

  logic         ddr_ui_clk;
  logic         ddr_ui_rst;
  logic         init_calib_complete;

  logic         app_en_q;
  logic [2:0]   app_cmd_q;
  logic [28:0]  app_addr_q;
  logic         app_rdy;
  logic         app_wdf_wren_q;
  logic [255:0] app_wdf_data_q;
  logic [31:0]  app_wdf_mask_q;
  logic         app_wdf_rdy;
  logic [255:0] app_rd_data;
  logic         app_rd_data_valid;

  /* verilator lint_off PINCONNECTEMPTY */
  DDR3_Memory_Interface_Top u_ddr3_emif (
      .clk                 (ddr_ref_clk_i),
      .pll_stop            (ddr_pll_stop_o),
      .memory_clk          (ddr_mem_clk_i),
      .pll_lock            (ddr_pll_lock_i),
      .rst_n               (1'b1),
      .clk_out             (ddr_ui_clk),
      .ddr_rst             (ddr_ui_rst),
      .init_calib_complete (init_calib_complete),
      .cmd_ready           (app_rdy),
      .cmd                 (app_cmd_q),
      .cmd_en              (app_en_q),
      .addr                (app_addr_q),
      .wr_data_rdy         (app_wdf_rdy),
      .wr_data             (app_wdf_data_q),
      .wr_data_en          (app_wdf_wren_q),
      .wr_data_end         (app_wdf_wren_q),
      .wr_data_mask        (app_wdf_mask_q),
      .rd_data             (app_rd_data),
      .rd_data_valid       (app_rd_data_valid),
      .rd_data_end         (),
      .sr_req              (1'b0),
      .ref_req             (1'b0),
      .sr_ack              (),
      .ref_ack             (),
      .burst               (1'b0),
      .O_ddr_addr          (ddr_addr_o),
      .O_ddr_ba            (ddr_bank_o),
      .O_ddr_cs_n          (ddr_cs_o),
      .O_ddr_ras_n         (ddr_ras_o),
      .O_ddr_cas_n         (ddr_cas_o),
      .O_ddr_we_n          (ddr_we_o),
      .O_ddr_clk           (ddr_ck_o),
      .O_ddr_clk_n         (ddr_ck_no),
      .O_ddr_cke           (ddr_cke_o),
      .O_ddr_odt           (ddr_odt_o),
      .O_ddr_reset_n       (ddr_reset_no),
      .O_ddr_dqm           (ddr_dm_o),
      .IO_ddr_dq           (ddr_dq_io),
      .IO_ddr_dqs          (ddr_dqs_io),
      .IO_ddr_dqs_n        (ddr_dqs_nio)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ---- SoC Clock Domain (`clk_i`) CDC Master ----
  // 3-FF ack_sync_q vs 2-FF ddr_rst_req_sync_q guarantees ddr_rst_req_sync_q[1]
  // always arrives no later than any ddr_ui_rst-induced 1->0 clear of ddr_ack_tog_q!
  logic [1:0]   calib_sync_q;
  logic [2:0]   ack_sync_q;
  logic [1:0]   ddr_rst_req_sync_q;
  logic [1:0]   ddr_rst_ack_sync_q;
  logic         ack_seen_q;
  logic         cdc_busy_q;
  logic         replay_req_q;
  logic         cdc_req_tog_q;
  logic         soc_rst_req_q;
  logic [1:0]   soc_st_q;
  logic         cdc_we_q;
  logic [28:0]  cdc_addr29_q;
  logic [255:0] cdc_wdata_q;
  logic [31:0]  cdc_wmask_q;
  logic         rsp_valid_q;
  logic [255:0] rsp_rdata_q;

  localparam logic [1:0] SST_RST_REQ = 2'd0;
  localparam logic [1:0] SST_RST_REL = 2'd1;
  localparam logic [1:0] SST_RUN     = 2'd2;

  // ---- DDR3 UI Clock Domain (`ddr_ui_clk`, 100 MHz) CDC Slave ----
  // 3-FF req_sync_q vs 2-FF soc_rst_sync_q guarantees soc_rst_sync_q[1] arrives
  // no later than any rst_i-induced 1->0 clear of cdc_req_tog_q (zero phantom op!).
  logic [2:0]   req_sync_q;
  logic [1:0]   soc_rst_sync_q;
  logic         req_seen_q;
  logic         ddr_ack_tog_q;
  logic         ddr_rst_req_q;
  logic         ddr_rst_ack_q;
  logic [255:0] ddr_rdata_q;
  logic [2:0]   ddr_st_q;

  localparam logic [2:0] DST_RST_INIT      = 3'd0;
  localparam logic [2:0] DST_RST_WAIT_ZERO = 3'd1;
  localparam logic [2:0] DST_RST_ACK       = 3'd2;
  localparam logic [2:0] DST_IDLE          = 3'd3;
  localparam logic [2:0] DST_WR            = 3'd4;
  localparam logic [2:0] DST_RD            = 3'd5;

  // Joint 4-phase synchronized CDC reset handshake (`rst_i` <-> `ddr_ui_rst`):
  //   * `cdc_req_tog_q` resets deterministically to 1'b0 (zero power-on X-lockup!).
  //   * Any `rst_i` OR `ddr_ui_rst` assertion forces both domains through a clean
  //     handshake that drains in-flight EMIF ops, zeroes all toggles/syncs to 0,
  //     and holds `mem_req_ready_o = 1'b0` until both sides re-enter RUN/IDLE.
  //   * Payload regs (`cdc_we_q/addr29_q/wdata_q/wmask_q`) are NOT overwritten on
  //     `rst_i` so an already-launched op draining in `ddr_ui_clk` stays glitch-free.
  always_ff @(posedge clk_i) begin : ff_soc_cdc
    if (rst_i) begin
      calib_sync_q       <= 2'b00;
      ack_sync_q         <= 3'b000;
      ddr_rst_req_sync_q <= 2'b00;
      ddr_rst_ack_sync_q <= 2'b00;
      soc_st_q           <= SST_RST_REQ;
      soc_rst_req_q      <= 1'b1;
      cdc_req_tog_q      <= 1'b0;
      ack_seen_q         <= 1'b0;
      cdc_busy_q         <= 1'b0;
      replay_req_q       <= 1'b0;
      rsp_valid_q        <= 1'b0;
      rsp_rdata_q        <= 256'd0;
    end else begin
      calib_sync_q       <= {calib_sync_q[0],       init_calib_complete};
      ack_sync_q         <= {ack_sync_q[1:0],       ddr_ack_tog_q};
      ddr_rst_req_sync_q <= {ddr_rst_req_sync_q[0], ddr_rst_req_q};
      ddr_rst_ack_sync_q <= {ddr_rst_ack_sync_q[0], ddr_rst_ack_q};
      rsp_valid_q        <= 1'b0;

      unique case (soc_st_q)
        SST_RST_REQ: begin
          soc_rst_req_q <= 1'b1;
          cdc_req_tog_q <= 1'b0;
          ack_seen_q    <= 1'b0;
          cdc_busy_q    <= 1'b0;
          if (ddr_rst_ack_sync_q[1] && !ddr_rst_req_sync_q[1] && (ack_sync_q == 3'b000)) begin
            soc_rst_req_q <= 1'b0;
            soc_st_q      <= SST_RST_REL;
          end
        end

        SST_RST_REL: begin
          soc_rst_req_q <= 1'b0;
          cdc_req_tog_q <= 1'b0;
          ack_seen_q    <= 1'b0;
          cdc_busy_q    <= 1'b0;
          if (ddr_rst_req_sync_q[1]) begin
            soc_rst_req_q <= 1'b1;
            soc_st_q      <= SST_RST_REQ;
          end else if (!ddr_rst_ack_sync_q[1]) begin
            soc_st_q <= SST_RUN;
          end
        end

        SST_RUN: begin
          if (ddr_rst_req_sync_q[1]) begin
            // [R2-A0-P2-01]: DDR3 EMIF recalibrated (`ddr_ui_rst`) while `rst_i == 0`:
            // preserve any in-flight L2 request in `replay_req_q` so it replays post-recal!
            if (cdc_busy_q) replay_req_q <= 1'b1;
            soc_st_q      <= SST_RST_REQ;
            soc_rst_req_q <= 1'b1;
            cdc_req_tog_q <= 1'b0;
            ack_seen_q    <= 1'b0;
            cdc_busy_q    <= 1'b0;
          end else if (!cdc_busy_q) begin
            if (replay_req_q && calib_sync_q[1]) begin
              replay_req_q  <= 1'b0;
              cdc_req_tog_q <= ~cdc_req_tog_q;
              cdc_busy_q    <= 1'b1;
            end else if (mem_req_valid_i && calib_sync_q[1]) begin
              cdc_we_q      <= mem_req_we_i;
              // Exact 1 GiB 29-bit DDR3 BL8 mapping: Rank=0, [27:3]=addr32[24:0], [2:0]=3'b000
              cdc_addr29_q  <= {1'b0, mem_req_addr32_i, 3'b000};
              cdc_wdata_q   <= mem_req_wdata_i;
              cdc_wmask_q   <= ~mem_req_wstrb_i; // Gowin DDR3 mask: 1=skip byte, 0=write byte!
              cdc_req_tog_q <= ~cdc_req_tog_q;
              cdc_busy_q    <= 1'b1;
            end
          end else if (ack_sync_q[2] != ack_seen_q) begin
            ack_seen_q  <= ack_sync_q[2];
            cdc_busy_q  <= 1'b0;
            rsp_valid_q <= 1'b1;
            rsp_rdata_q <= ddr_rdata_q;
          end
        end

        default: begin
          soc_st_q      <= SST_RST_REQ;
          soc_rst_req_q <= 1'b1;
          cdc_req_tog_q <= 1'b0;
          ack_seen_q    <= 1'b0;
          cdc_busy_q    <= 1'b0;
        end
      endcase
    end
  end

  always_ff @(posedge ddr_ui_clk) begin : ff_ddr_ui_cdc
    if (ddr_ui_rst) begin
      req_sync_q     <= 3'b000;
      soc_rst_sync_q <= 2'b00;
      req_seen_q     <= 1'b0;
      ddr_ack_tog_q  <= 1'b0;
      ddr_rst_req_q  <= 1'b1;
      ddr_rst_ack_q  <= 1'b0;
      // [R2-A0-P2-01]: Do NOT zero ddr_rdata_q on ddr_ui_rst (an already-completed
      // read whose ack_sync_q[2] crosses 1 cycle before ddr_rst_req_sync_q[1] must
      // sample intact data; DST_RST_ACK clears ddr_rdata_q once clk_i is parked!).
      ddr_st_q       <= DST_RST_INIT;
      app_en_q       <= 1'b0;
      app_cmd_q      <= 3'd0;
      app_addr_q     <= 29'd0;
      app_wdf_wren_q <= 1'b0;
      app_wdf_data_q <= 256'd0;
      app_wdf_mask_q <= 32'hFFFF_FFFF;
    end else begin
      req_sync_q     <= {req_sync_q[1:0], cdc_req_tog_q};
      soc_rst_sync_q <= {soc_rst_sync_q[0], soc_rst_req_q};
      unique case (ddr_st_q)
        DST_RST_INIT: begin
          ddr_rst_req_q <= 1'b1;
          ddr_rst_ack_q <= 1'b0;
          req_seen_q    <= 1'b0;
          ddr_ack_tog_q <= 1'b0;
          if (soc_rst_sync_q[1] && (req_sync_q == 3'b000)) begin
            ddr_rst_req_q <= 1'b0;
            ddr_rst_ack_q <= 1'b1;
            ddr_st_q      <= DST_RST_ACK;
          end
        end

        DST_RST_WAIT_ZERO: begin
          ddr_rst_req_q <= 1'b0;
          ddr_rst_ack_q <= 1'b0;
          req_seen_q    <= 1'b0;
          ddr_ack_tog_q <= 1'b0;
          if (soc_rst_sync_q[1] && (req_sync_q == 3'b000)) begin
            ddr_rst_ack_q <= 1'b1;
            ddr_st_q      <= DST_RST_ACK;
          end
        end

        DST_RST_ACK: begin
          ddr_rst_req_q <= 1'b0;
          ddr_rst_ack_q <= 1'b1;
          req_seen_q    <= 1'b0;
          ddr_ack_tog_q <= 1'b0;
          ddr_rdata_q   <= 256'd0;
          if (!soc_rst_sync_q[1]) begin
            ddr_rst_ack_q <= 1'b0;
            ddr_st_q      <= DST_IDLE;
          end
        end

        DST_IDLE: begin
          ddr_rst_req_q <= 1'b0;
          ddr_rst_ack_q <= 1'b0;
          if (soc_rst_sync_q[1]) begin
            req_seen_q    <= 1'b0;
            ddr_ack_tog_q <= 1'b0;
            ddr_rdata_q   <= 256'd0;
            ddr_st_q      <= DST_RST_WAIT_ZERO;
          end else if (init_calib_complete && (req_sync_q[2] != req_seen_q)) begin
            app_addr_q <= cdc_addr29_q;
            app_cmd_q  <= cdc_we_q ? 3'b000 : 3'b001;
            app_en_q   <= 1'b1;
            if (cdc_we_q) begin
              app_wdf_wren_q <= 1'b1;
              app_wdf_data_q <= cdc_wdata_q;
              app_wdf_mask_q <= cdc_wmask_q;
              ddr_st_q       <= DST_WR;
            end else begin
              ddr_st_q <= DST_RD;
            end
          end
        end

        DST_WR: begin
          if (app_en_q && app_rdy)           app_en_q       <= 1'b0;
          if (app_wdf_wren_q && app_wdf_rdy) app_wdf_wren_q <= 1'b0;
          if ((!app_en_q || app_rdy) && (!app_wdf_wren_q || app_wdf_rdy)) begin
            if (soc_rst_sync_q[1]) begin
              req_seen_q    <= 1'b0;
              ddr_ack_tog_q <= 1'b0;
              ddr_rdata_q   <= 256'd0;
              ddr_st_q      <= DST_RST_WAIT_ZERO;
            end else begin
              req_seen_q    <= req_sync_q[2];
              ddr_ack_tog_q <= ~ddr_ack_tog_q;
              ddr_st_q      <= DST_IDLE;
            end
          end
        end

        DST_RD: begin
          if (app_en_q && app_rdy) app_en_q <= 1'b0;
          if (app_rd_data_valid) begin
            if (soc_rst_sync_q[1]) begin
              ddr_rdata_q   <= 256'd0;
              req_seen_q    <= 1'b0;
              ddr_ack_tog_q <= 1'b0;
              ddr_st_q      <= DST_RST_WAIT_ZERO;
            end else begin
              ddr_rdata_q   <= app_rd_data;
              req_seen_q    <= req_sync_q[2];
              ddr_ack_tog_q <= ~ddr_ack_tog_q;
              ddr_st_q      <= DST_IDLE;
            end
          end
        end

        default: begin
          ddr_rst_req_q <= 1'b1;
          ddr_rst_ack_q <= 1'b0;
          req_seen_q    <= 1'b0;
          ddr_ack_tog_q <= 1'b0;
          ddr_st_q      <= DST_RST_INIT;
        end
      endcase
    end
  end

  assign mem_req_ready_o  = (soc_st_q == SST_RUN) && !ddr_rst_req_sync_q[1] && !cdc_busy_q && !replay_req_q && calib_sync_q[1];
  assign mem_rsp_valid_o  = rsp_valid_q;
  assign mem_rsp_rdata_o  = rsp_rdata_q;
  assign ddr_calib_done_o = calib_sync_q[1];

`else
  // =========================================================================
  // 2. Behavioral DDR3 (Verilator Co-Sim, 1 MiB) / OSS BSRAM Fallback
  //    Serves exact same 256-bit (32-Byte) burst interface + `ddr_lat_cyc_i`!
  // =========================================================================
  assign ddr_is_real_emif_o = 1'b0;

  localparam int unsigned BURST_WORDS = (SIM_WORDS >= 4) ? (SIM_WORDS / 4) : 1;
  localparam int unsigned BURST_AW    = (BURST_WORDS <= 1) ? 1 : $clog2(BURST_WORDS);

  logic [255:0] mem_256 [0:BURST_WORDS-1];
  logic [255:0] rdata_q;
  logic         busy_q;
  logic [5:0]   lat_cnt_q;
  logic         lat_we_q;
  logic [24:0]  lat_addr_q;
  logic [255:0] lat_wdata_q;
  logic [31:0]  lat_wstrb_q;
  logic         rsp_valid_q;
  logic [3:0]   calib_cnt_q;
  logic         calib_done_q;

  wire calib_ok_c = SIM_DDR_LATENCY ? calib_done_q : 1'b1;

  // Compact address mapping when COMPACT_BSRAM_MAP=1 (256 KiB OSS fallback = 8192 x 256b)
  wire [24:0] eff_a32_c = busy_q ? lat_addr_q : mem_req_addr32_i;
  logic [BURST_AW-1:0] eff_idx_c;

  generate
    if (COMPACT_BSRAM_MAP && (BURST_AW == 13)) begin : gen_compact_idx
      always_comb begin : comb_compact_idx
        logic [3:0] slot_v;
        if (eff_a32_c[15:14] == 2'b00)      slot_v = {1'b0, eff_a32_c[11:9]}; // 0x4000_0000..0x4001_FFFF
        else if (eff_a32_c[15:14] == 2'b01) slot_v = {1'b0, eff_a32_c[11:9]}; // 0x4004_0000..0x4007_FFFF
        else if (eff_a32_c[15:14] == 2'b10) slot_v = 4'd8 + eff_a32_c[11:9];  // 0x4008_0000..0x400B_FFFF
        else                                slot_v = 4'd14 + {3'd0, eff_a32_c[9]}; // 0x400C_0000..
        eff_idx_c = {slot_v, eff_a32_c[8:0]};
      end
    end else begin : gen_linear_idx
      assign eff_idx_c = eff_a32_c[BURST_AW-1:0];
    end
  endgenerate

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_a32_hi_w = &{1'b0, eff_a32_c[24:12]};
  /* verilator lint_on UNUSEDSIGNAL */
  wire req_accept_c = mem_req_valid_i && !busy_q && calib_ok_c;
  wire fast_fire_c  = req_accept_c && (is_dma_i || mem_req_we_i || (ddr_lat_cyc_i == 6'd0));
  wire lat_fire_c   = busy_q && (lat_cnt_q == 6'd1);
  wire do_mem_c     = fast_fire_c || lat_fire_c;
  wire do_we_c      = fast_fire_c ? mem_req_we_i    : lat_we_q;
  wire [255:0] wdat_c = fast_fire_c ? mem_req_wdata_i : lat_wdata_q;
  wire [31:0]  wstr_c = fast_fire_c ? mem_req_wstrb_i : lat_wstrb_q;

  always_ff @(posedge clk_i) begin : ff_sim_ddr3
    if (do_mem_c) begin
      if (do_we_c) begin
        for (int b = 0; b < 32; b = b + 1) begin
          if (wstr_c[b]) mem_256[eff_idx_c][b*8 +: 8] <= wdat_c[b*8 +: 8];
        end
        rdata_q <= 256'd0;
      end else begin
        rdata_q <= mem_256[eff_idx_c];
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_sim_ctrl
    if (rst_i) begin
      busy_q       <= 1'b0;
      lat_cnt_q    <= 6'd0;
      lat_we_q     <= 1'b0;
      lat_addr_q   <= 25'd0;
      lat_wdata_q  <= 256'd0;
      lat_wstrb_q  <= 32'd0;
      rsp_valid_q  <= 1'b0;
      calib_cnt_q  <= 4'd0;
      calib_done_q <= 1'b0;
    end else begin
      if (!calib_done_q) begin
        if (calib_cnt_q == 4'd8) calib_done_q <= 1'b1;
        else                     calib_cnt_q  <= calib_cnt_q + 4'd1;
      end

      rsp_valid_q <= do_mem_c;
      if (req_accept_c && !fast_fire_c) begin
        busy_q      <= 1'b1;
        lat_cnt_q   <= ddr_lat_cyc_i;
        lat_we_q    <= mem_req_we_i;
        lat_addr_q  <= mem_req_addr32_i;
        lat_wdata_q <= mem_req_wdata_i;
        lat_wstrb_q <= mem_req_wstrb_i;
      end else if (busy_q) begin
        if (lat_cnt_q <= 6'd1) begin
          busy_q    <= 1'b0;
          lat_cnt_q <= 6'd0;
        end else begin
          lat_cnt_q <= lat_cnt_q - 6'd1;
        end
      end
    end
  end

  assign mem_req_ready_o  = !busy_q && calib_ok_c;
  assign mem_rsp_valid_o  = rsp_valid_q;
  assign mem_rsp_rdata_o  = rdata_q;
  assign ddr_calib_done_o = calib_ok_c;

`ifdef TANG138K_ENABLE_DDR3_PINS
  assign ddr_addr_o   = 15'd0;
  assign ddr_bank_o   = 3'd0;
  assign ddr_dm_o     = 4'hF;
  assign ddr_ck_o     = 1'b0;
  assign ddr_ck_no    = 1'b1;
  assign ddr_cke_o    = 1'b0;
  assign ddr_cs_o     = 1'b1;
  assign ddr_ras_o    = 1'b1;
  assign ddr_cas_o    = 1'b1;
  assign ddr_we_o     = 1'b1;
  assign ddr_odt_o    = 1'b0;
  assign ddr_reset_no = 1'b0;
  assign ddr_dq_io    = 32'hZZZZ_ZZZZ;
  assign ddr_dqs_io   = 4'bZZZZ;
  assign ddr_dqs_nio  = 4'bZZZZ;
`endif

`endif

endmodule : tang_ddr3_subsys

`default_nettype wire
`endif // TANG_DDR3_SUBSYS_SV_
