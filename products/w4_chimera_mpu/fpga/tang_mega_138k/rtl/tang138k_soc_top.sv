// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang138k_soc_top.sv -- Sipeed Tang Mega 138K (GW5AST-LV138FPG676A) + Tang
// Console Carrier Board Bare-Metal FPGA SoC Top-Level.
//
// Architecture:
//   * Canonical `w4_chimera_mpu_wishbone_top` (MosaicRV `mosaic_core` +
//     `mosaic_ztso_snoop` + 64-bit Wishbone B4 Pipelined Master Bridge).
//     (Optional `FPGA_COMPACT_CORE=1` build profile swaps in canonical
//     `mosaic_bringup_core` + Wishbone B4 adapter ONLY when targeting
//     single-chip GW5AST-138B LUT4 closure without external DDR3/SoC split;
//     default `0` is the full canonical `w4_chimera_mpu_wishbone_top`!)
//   * 64-bit Wishbone B4 Interconnect (1-to-5 address-decoded crossbar):
//       - 0x8000_0000 .. 0x8000_FFFF : 64 KiB Gowin 1RW BSRAM BootROM + SRAM
//       - 0x1000_0000 .. 0x1000_00FF : 115200 8N1 UART TX/RX (16B FIFOs)
//       - 0x1001_0000 .. 0x1001_0FFF : Wave 14A Chimera v2 Hardware Wasm MMIO
//       - 0x1002_0000 .. 0x1002_00FF : GPIO / LEDs / Keys / Board ID / mtime
//       - 0x4000_0000 .. 0x7FFF_FFFF : 1 GiB DDR3 Window (BRAM-backed or EMIF)
//   * Exact Tang Mega 138K + Tang Console Pinout:
//       sys_clk = V22 (50 MHz), sys_rst_n = AA13, txp = U15, rxp = V14,
//       LEDs[0..7] = T18,R18,R17,P16,U21,T21,R19,P19, Key_in[0..1] = AB13,Y12.
//       Optional `-DTANG138K_ENABLE_DDR3_PINS` exposes all 32-bit DDR3 SSTL15
//       pins matching `constraints/tang_mega_138k_full_ddr3.cst`.
// ============================================================================

`ifndef TANG138K_SOC_TOP_SV_
`define TANG138K_SOC_TOP_SV_

`default_nettype none

module tang138k_soc_top #(
    parameter int unsigned CLK_HZ            = 50_000_000,
    parameter int unsigned UART_BAUD         = 115_200,
    parameter int unsigned UART_BAUD_DIV     = 0,
    parameter int unsigned BRAM_WORDS        = 8192,
    parameter              INIT_HEX          = "fw/boot_monitor.hex",
    parameter bit          SIM_BRAM_BACKED   = 1'b1,
    parameter int unsigned DDR_SIM_WORDS     = 1024,
    parameter bit          ENABLE_DDR3_PINS  = 1'b0,
    parameter int unsigned WASM_CAM_ENTRIES  = 32,
    parameter int unsigned WASM_EMIT_W       = 4
) (
    input  logic        sys_clk,
    input  logic        sys_rst_n,
    output logic        txp,
    input  logic        rxp,
    output logic [7:0]  LEDs,
    input  logic [1:0]  Key_in
`ifdef TANG138K_ENABLE_DDR3_PINS
    ,
    output logic [15:0] ddr_addr,
    output logic [2:0]  ddr_bank,
    inout  wire  [31:0] ddr_dq,
    inout  wire  [3:0]  ddr_dqs,
    output logic [3:0]  ddr_dm,
    output logic        ddr_ck,
    output logic        ddr_cke,
    output logic        ddr_cs,
    output logic        ddr_ras,
    output logic        ddr_cas,
    output logic        ddr_we,
    output logic        ddr_odt,
    output logic        ddr_reset_n
`endif
);

  // ------------------------------------------------ Reset & Input Synchronizers
  logic [1:0] rst_sync_q;
  logic       soc_rst_c;

  always_ff @(posedge sys_clk or negedge sys_rst_n) begin : ff_soc_rst_sync
    if (!sys_rst_n) begin
      rst_sync_q <= 2'b11;
    end else begin
      rst_sync_q <= {rst_sync_q[0], 1'b0};
    end
  end
  assign soc_rst_c = rst_sync_q[1];

  logic [1:0] key_sync0_q;
  logic [1:0] key_sync1_q;

  always_ff @(posedge sys_clk) begin : ff_key_sync
    if (soc_rst_c) begin
      key_sync0_q <= 2'b11;
      key_sync1_q <= 2'b11;
    end else begin
      key_sync0_q <= Key_in;
      key_sync1_q <= key_sync0_q;
    end
  end

  // ------------------------------------------------ Monotonic Wall-Clock & Heartbeat
  logic [63:0] mtime_q;
  always_ff @(posedge sys_clk) begin : ff_mtime
    if (soc_rst_c) begin
      mtime_q <= 64'd0;
    end else begin
      mtime_q <= mtime_q + 64'd1;
    end
  end

  // ------------------------------------------------ CPU Master Wishbone B4 Bus
  logic        wb_cyc;
  logic        wb_stb;
  logic        wb_we;
  logic [63:0] wb_adr;
  logic [63:0] wb_dat_m2s;
  logic [7:0]  wb_sel;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        wb_lock;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        wb_stall;
  logic        wb_ack;
  logic        wb_err;
  logic [63:0] wb_dat_s2m;

  logic [31:0] core_product_id;
  logic [31:0] core_commit_ctr;
  logic [31:0] core_cycle_ctr;
  logic        core_ztso_en;
  logic        wasm_active;
  logic        wasm_ztso_req;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] wasm_fold_ctr;
  logic [31:0] wasm_oob_trap_ctr;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        ddr_calib_done;

`ifndef TANG138K_FPGA_COMPACT_CORE
      /* verilator lint_off PINCONNECTEMPTY */
      w4_chimera_mpu_wishbone_top #(
          .HART_ID         (0),
          .RESET_PC        (64'h0000_0000_8000_0000),
          .ZTSO_SNOOP_EN   (1'b1),
          .RST_SYNC_STAGES (2)
      ) u_cpu (
          .clk_i               (sys_clk),
          .rst_ni              (sys_rst_n),
          .cache_en_i          (1'b0),
          .fab_dyn_i           (1'b0),
          .fab_sched_mode_i    (2'd0),
          .fe_bpu_en_i         (1'b0),
          .fe_fast_fetch_en_i  (1'b0),
          .ztso_force_en_i     (wasm_ztso_req),
          .wb_cyc_o            (wb_cyc),
          .wb_stb_o            (wb_stb),
          .wb_we_o             (wb_we),
          .wb_adr_o            (wb_adr),
          .wb_dat_o            (wb_dat_m2s),
          .wb_sel_o            (wb_sel),
          .wb_lock_o           (wb_lock),
          .wb_stall_i          (wb_stall),
          .wb_ack_i            (wb_ack),
          .wb_err_i            (wb_err),
          .wb_dat_i            (wb_dat_s2m),
          .snoop_inv_valid_i   (1'b0),
          .snoop_inv_all_i     (1'b0),
          .snoop_inv_pa_i      (64'd0),
          .ztso_en_o           (core_ztso_en),
          .ztso_replay_valid_o (),
          .ztso_replay_rob_o   (),
          .ztso_replay_lq_idx_o(),
          .ztso_snoop_busy_o   (),
          .ztso_replay_ctr_o   (),
          .coh_wr_valid_o      (),
          .coh_wr_addr_o       (),
          .coh_wr_bytes_o      (),
          .coh_wr_all_o        (),
          .irq_msip_i          (1'b0),
          .irq_mtip_i          (1'b0),
          .irq_meip_i          (1'b0),
          .irq_seip_i          (1'b0),
          .mtime_i             (mtime_q),
          .wfi_halt_o          (),
          .inflight_busy_o     (),
          .priv_mode_o         (),
          .arch_pc_o           (),
          .commit_ctr_o        (core_commit_ctr),
          .cycle_ctr_o         (core_cycle_ctr),
          .trap_valid_o        (),
          .trap_cause_o        (),
          .trap_tval_o         (),
          .trap_epc_o          (),
          .vec_macro_ctr_o     (),
          .vec_elem_ctr_o      (),
          .vec_retire_ctr_o    (),
          .vec_vlenb_o         (),
          .vec_vl_o            (),
          .product_id_o        (core_product_id),
          .product_sku_o       (),
          .product_node_o      (),
          .geom_decode_w_o     (),
          .geom_rename_w_o     (),
          .geom_retire_w_o     (),
          .geom_rob_n_o        (),
          .geom_prf_n_o        (),
          .geom_lq_n_o         (),
          .geom_sq_n_o         (),
          .geom_lsu_n_o        (),
          .geom_fpu_n_o        (),
          .geom_vpu_lanes_o    (),
          .geom_sku_match_o    (),
          .rvfi_valid_o        (),
          .rvfi_trap_o         (),
          .rvfi_pc_o           (),
          .rvfi_insn_o         (),
          .rvfi_rd_we_o        (),
          .rvfi_rd_addr_o      (),
          .rvfi_rd_wdata_o     (),
          .rvfi_mem_we_o       (),
          .rvfi_mem_addr_o     (),
          .rvfi_mem_wdata_o    (),
          .rvfi_mem_size_o     (),
          .rvfi_csr_we_o       (),
          .rvfi_csr_addr_o     (),
          .rvfi_csr_wdata_o    ()
      );
      /* verilator lint_on PINCONNECTEMPTY */
`else
      // Compact single-issue RV64IM Zicsr canonical bringup core adapter for
      // fast single-chip GW5AST-138B bitstream closure (<20% LUT4!).
      logic        if_req;
      logic [63:0] if_addr;
      logic        if_ack;
      logic [31:0] if_rdata;
      logic        if_fault;

      logic        dm_req;
      logic        dm_we;
      logic [63:0] dm_addr;
      logic [2:0]  dm_size;
      logic [63:0] dm_wdata;
      logic        dm_ack;
      logic [63:0] dm_rdata;
      logic        dm_fault;

      logic        evt_valid;
      logic [31:0] c_commit_q;
      logic [31:0] c_cycle_q;
      logic        c_ztso_q;

      /* verilator lint_off PINCONNECTEMPTY */
      mosaic_bringup_core u_bringup_cpu (
          .clk_i            (sys_clk),
          .rst_i            (soc_rst_c),
          .reset_vector_i   (64'h0000_0000_8000_0000),
          .ifetch_req_o     (if_req),
          .ifetch_addr_o    (if_addr),
          .ifetch_ack_i     (if_ack),
          .ifetch_rdata_i   (if_rdata),
          .ifetch_fault_i   (if_fault),
          .dmem_req_o       (dm_req),
          .dmem_we_o        (dm_we),
          .dmem_addr_o      (dm_addr),
          .dmem_size_o      (dm_size),
          .dmem_wdata_o     (dm_wdata),
          .dmem_ack_i       (dm_ack),
          .dmem_rdata_i     (dm_rdata),
          .dmem_fault_i     (dm_fault),
          .evt_valid_o      (evt_valid),
          .evt_trap_o       (),
          .evt_pc_o         (),
          .evt_next_pc_o    (),
          .evt_insn_o       (),
          .evt_has_rd_o     (),
          .evt_rd_o         (),
          .evt_rd_value_o   (),
          .evt_cause_o      (),
          .evt_tval_o       (),
          .evt_epc_o        (),
          .evt_is_store_o   (),
          .evt_store_addr_o (),
          .evt_store_data_o (),
          .evt_store_size_o (),
          .dbg_csr_addr_i   (12'd0),
          .dbg_csr_data_o   (),
          .dbg_pc_o         (),
          .dbg_state_o      ()
      );
      /* verilator lint_on PINCONNECTEMPTY */

      // Minimal 64-bit Wishbone B4 master FSM for bringup_core
      localparam logic [1:0] C_IDLE = 2'd0;
      localparam logic [1:0] C_STB  = 2'd1;
      localparam logic [1:0] C_WAIT = 2'd2;

      logic [1:0]  c_st_q;
      logic        c_is_if_q;
      logic        c_we_q;
      logic [63:0] c_adr_q;
      logic [2:0]  c_off_q;
      logic [63:0] c_dat_q;
      logic [7:0]  c_sel_q;
      logic        c_if_ack_q;
      logic [31:0] c_if_rdata_q;
      logic        c_if_fault_q;
      logic        c_dm_ack_q;
      logic [63:0] c_dm_rdata_q;
      logic        c_dm_fault_q;

      function automatic logic [7:0] size_to_sel(input logic [2:0] sz, input logic [2:0] off);
        logic [7:0] m;
        begin
          case (sz)
            3'd0:    m = 8'h01;
            3'd1:    m = 8'h03;
            3'd2:    m = 8'h0F;
            default: m = 8'hFF;
          endcase
          size_to_sel = (sz >= 3'd3) ? 8'hFF : (m << off);
        end
      endfunction

      logic [63:0] shifted_rd_c;
      assign shifted_rd_c = wb_dat_s2m >> {c_off_q, 3'b000};

      always_ff @(posedge sys_clk) begin : ff_compact_wb
        if (soc_rst_c) begin
          c_st_q       <= C_IDLE;
          c_is_if_q    <= 1'b0;
          c_we_q       <= 1'b0;
          c_adr_q      <= 64'd0;
          c_off_q      <= 3'd0;
          c_dat_q      <= 64'd0;
          c_sel_q      <= 8'd0;
          c_if_ack_q   <= 1'b0;
          c_if_rdata_q <= 32'd0;
          c_if_fault_q <= 1'b0;
          c_dm_ack_q   <= 1'b0;
          c_dm_rdata_q <= 64'd0;
          c_dm_fault_q <= 1'b0;
          c_commit_q   <= 32'd0;
          c_cycle_q    <= 32'd0;
          c_ztso_q     <= 1'b0;
        end else begin
          c_if_ack_q <= 1'b0;
          c_dm_ack_q <= 1'b0;
          c_cycle_q  <= c_cycle_q + 32'd1;
          if (evt_valid) c_commit_q <= c_commit_q + 32'd1;
          c_ztso_q   <= wasm_ztso_req;

          case (c_st_q)
            C_IDLE: begin
              if (dm_req) begin
                c_is_if_q <= 1'b0;
                c_we_q    <= dm_we;
                c_adr_q   <= {dm_addr[63:3], 3'b000};
                c_off_q   <= dm_addr[2:0];
                c_dat_q   <= dm_wdata << {dm_addr[2:0], 3'b000};
                c_sel_q   <= size_to_sel(dm_size, dm_addr[2:0]);
                c_st_q    <= C_STB;
              end else if (if_req) begin
                c_is_if_q <= 1'b1;
                c_we_q    <= 1'b0;
                c_adr_q   <= {if_addr[63:3], 3'b000};
                c_off_q   <= if_addr[2:0];
                c_dat_q   <= 64'd0;
                c_sel_q   <= 8'hFF;
                c_st_q    <= C_STB;
              end
            end
            C_STB: begin
              if (!wb_stall) begin
                if (wb_ack || wb_err) begin
                  if (c_is_if_q) begin
                    c_if_ack_q   <= 1'b1;
                    c_if_rdata_q <= shifted_rd_c[31:0];
                    c_if_fault_q <= wb_err;
                  end else begin
                    c_dm_ack_q   <= 1'b1;
                    c_dm_rdata_q <= shifted_rd_c;
                    c_dm_fault_q <= wb_err;
                  end
                  c_st_q <= C_IDLE;
                end else begin
                  c_st_q <= C_WAIT;
                end
              end
            end
            C_WAIT: begin
              if (wb_ack || wb_err) begin
                if (c_is_if_q) begin
                  c_if_ack_q   <= 1'b1;
                  c_if_rdata_q <= shifted_rd_c[31:0];
                  c_if_fault_q <= wb_err;
                end else begin
                  c_dm_ack_q   <= 1'b1;
                  c_dm_rdata_q <= shifted_rd_c;
                  c_dm_fault_q <= wb_err;
                end
                c_st_q <= C_IDLE;
              end
            end
            default: c_st_q <= C_IDLE;
          endcase
        end
      end

      assign wb_cyc          = (c_st_q == C_STB) || (c_st_q == C_WAIT);
      assign wb_stb          = (c_st_q == C_STB);
      assign wb_we           = c_we_q;
      assign wb_adr          = c_adr_q;
      assign wb_dat_m2s      = c_dat_q;
      assign wb_sel          = c_sel_q;
      assign wb_lock         = 1'b0;
      assign if_ack          = c_if_ack_q;
      assign if_rdata        = c_if_rdata_q;
      assign if_fault        = c_if_fault_q;
      assign dm_ack          = c_dm_ack_q;
      assign dm_rdata        = c_dm_rdata_q;
      assign dm_fault        = c_dm_fault_q;
      assign core_product_id = 32'h5734_4650; // "W4FP" (FPGA Compact Core)
      assign core_commit_ctr = c_commit_q;
      assign core_cycle_ctr  = c_cycle_q;
      assign core_ztso_en    = c_ztso_q;
`endif

  // ------------------------------------------------ 1-to-5 Wishbone B4 Decoder
  //   0x8000_0000 .. 0x8000_FFFF : BRAM (64 KiB BootROM + Bare-Metal SRAM)
  //   0x1000_0000 .. 0x1000_00FF : UART (115200 8N1)
  //   0x1001_0000 .. 0x1001_0FFF : Chimera v2 Hardware Wasm MMIO
  //   0x1002_0000 .. 0x1002_00FF : GPIO / LEDs / Keys / Board ID / mtime
  //   0x4000_0000 .. 0x7FFF_FFFF : 1 GiB DDR3 Window
  logic sel_bram_c;
  logic sel_uart_c;
  logic sel_wasm_c;
  logic sel_gpio_c;
  logic sel_ddr3_c;
  logic sel_unmapped_c;

  assign sel_bram_c     = (wb_adr[63:16] == 48'h0000_0000_8000);
  assign sel_uart_c     = (wb_adr[63:8]  == 56'h0000_0000_1000_00);
  assign sel_wasm_c     = (wb_adr[63:12] == 52'h0000_0000_1001_0);
  assign sel_gpio_c     = (wb_adr[63:8]  == 56'h0000_0000_1002_00);
  assign sel_ddr3_c     = (wb_adr[63:30] == 34'h0000_0000_1); // 0x4000_0000..0x7FFF_FFFF
  assign sel_unmapped_c = !(sel_bram_c || sel_uart_c || sel_wasm_c || sel_gpio_c || sel_ddr3_c);

  logic        bram_stall, bram_ack, bram_err;
  logic [63:0] bram_dat;
  logic        uart_stall, uart_ack, uart_err;
  logic [63:0] uart_dat;
  logic        wasm_stall, wasm_ack, wasm_err;
  logic [63:0] wasm_dat;
  logic        ddr3_stall, ddr3_ack, ddr3_err;
  logic [63:0] ddr3_dat;
  logic        gpio_ack_q;
  logic [63:0] gpio_dat_q;
  logic        unmapped_err_q;

  // ------------------------------------------------ Slave 0: 64 KiB Gowin BSRAM
  tang138k_bram #(
      .DEPTH_WORDS (BRAM_WORDS),
      .INIT_HEX    (INIT_HEX),
      .READ_ONLY   (1'b0)
  ) u_bram (
      .clk_i      (sys_clk),
      .rst_i      (soc_rst_c),
      .wb_cyc_i   (wb_cyc && sel_bram_c),
      .wb_stb_i   (wb_stb && sel_bram_c),
      .wb_we_i    (wb_we),
      .wb_adr_i   (wb_adr[31:0]),
      .wb_dat_i   (wb_dat_m2s),
      .wb_sel_i   (wb_sel),
      .wb_stall_o (bram_stall),
      .wb_ack_o   (bram_ack),
      .wb_err_o   (bram_err),
      .wb_dat_o   (bram_dat)
  );

  // ------------------------------------------------ Slave 1: 115200 8N1 UART
  tang138k_uart #(
      .CLK_HZ            (CLK_HZ),
      .BAUD_RATE         (UART_BAUD),
      .BAUD_DIV_OVERRIDE (UART_BAUD_DIV),
      .FIFO_DEPTH        (16)
  ) u_uart (
      .clk_i      (sys_clk),
      .rst_i      (soc_rst_c),
      .wb_cyc_i   (wb_cyc && sel_uart_c),
      .wb_stb_i   (wb_stb && sel_uart_c),
      .wb_we_i    (wb_we),
      .wb_adr_i   (wb_adr[7:0]),
      .wb_dat_i   (wb_dat_m2s),
      .wb_sel_i   (wb_sel),
      .wb_stall_o (uart_stall),
      .wb_ack_o   (uart_ack),
      .wb_err_o   (uart_err),
      .wb_dat_o   (uart_dat),
      .txp_o      (txp),
      .rxp_i      (rxp)
  );

  // ------------------------------------------------ Slave 2: Chimera v2 Hardware Wasm
  tang138k_wasm_mmio #(
      .CAM_ENTRIES (WASM_CAM_ENTRIES),
      .EMIT_W      (WASM_EMIT_W)
  ) u_wasm_mmio (
      .clk_i               (sys_clk),
      .rst_i               (soc_rst_c),
      .wb_cyc_i            (wb_cyc && sel_wasm_c),
      .wb_stb_i            (wb_stb && sel_wasm_c),
      .wb_we_i             (wb_we),
      .wb_adr_i            (wb_adr[11:0]),
      .wb_dat_i            (wb_dat_m2s),
      .wb_sel_i            (wb_sel),
      .wb_stall_o          (wasm_stall),
      .wb_ack_o            (wasm_ack),
      .wb_err_o            (wasm_err),
      .wb_dat_o            (wasm_dat),
      .wasm_active_o       (wasm_active),
      .wasm_ztso_req_o     (wasm_ztso_req),
      .wasm_fold_ctr_o     (wasm_fold_ctr),
      .wasm_oob_trap_ctr_o (wasm_oob_trap_ctr)
  );

  // ------------------------------------------------ Slave 3: GPIO / LEDs / Keys / Telemetry
  logic [7:0] sw_leds_q;
  logic       led_override_q;

  always_ff @(posedge sys_clk) begin : ff_gpio_mmio
    if (soc_rst_c) begin
      sw_leds_q      <= 8'h01;
      led_override_q <= 1'b0;
      gpio_ack_q     <= 1'b0;
      gpio_dat_q     <= 64'd0;
      unmapped_err_q <= 1'b0;
    end else begin
      gpio_ack_q     <= wb_cyc && wb_stb && sel_gpio_c;
      unmapped_err_q <= wb_cyc && wb_stb && sel_unmapped_c;

      if (wb_cyc && wb_stb && sel_gpio_c) begin
        if (wb_we) begin
          gpio_dat_q <= 64'd0;
          if ((wb_adr[5:3] == 3'd0) && wb_sel[0]) begin
            sw_leds_q <= wb_dat_m2s[7:0];
            if (wb_sel[1]) begin
              led_override_q <= wb_dat_m2s[8];
            end
          end
        end else begin
          case (wb_adr[5:3])
            3'd0: gpio_dat_q <= {55'd0, led_override_q, sw_leds_q};
            3'd1: gpio_dat_q <= {43'd0,
                                 wasm_active,
                                 ddr_calib_done,
                                 core_ztso_en,
                                 ENABLE_DDR3_PINS,
                                 SIM_BRAM_BACKED,
                                 LEDs,
                                 6'd0,
                                 key_sync1_q};
            3'd2: gpio_dat_q <= {32'h5431_3338, core_product_id}; // "T138" + "W4MP"
            3'd3: gpio_dat_q <= mtime_q;
            3'd4: gpio_dat_q <= {core_cycle_ctr, core_commit_ctr};
            default: gpio_dat_q <= 64'd0;
          endcase
        end
      end
    end
  end

  // LEDs[7] = 50 MHz heartbeat (~1.5 Hz on board) unless led_override_q is set;
  // LEDs[6:0] = software LED pattern (updated by monitor on boot & Wasm pass).
  assign LEDs = led_override_q
                ? sw_leds_q
                : {mtime_q[24] ^ sw_leds_q[7], sw_leds_q[6:0]};

  // ------------------------------------------------ Slave 4: 1 GiB DDR3 Window
  tang138k_ddr3_wb #(
      .SIM_BRAM_BACKED  (SIM_BRAM_BACKED),
      .SIM_WORDS        (DDR_SIM_WORDS),
      .ENABLE_DDR3_PINS (ENABLE_DDR3_PINS)
  ) u_ddr3_wb (
      .clk_i            (sys_clk),
      .rst_i            (soc_rst_c),
      .wb_cyc_i         (wb_cyc && sel_ddr3_c),
      .wb_stb_i         (wb_stb && sel_ddr3_c),
      .wb_we_i          (wb_we),
      .wb_adr_i         (wb_adr[29:0]),
      .wb_dat_i         (wb_dat_m2s),
      .wb_sel_i         (wb_sel),
      .wb_stall_o       (ddr3_stall),
      .wb_ack_o         (ddr3_ack),
      .wb_err_o         (ddr3_err),
      .wb_dat_o         (ddr3_dat),
      .ddr_calib_done_o (ddr_calib_done)
`ifdef TANG138K_ENABLE_DDR3_PINS
      ,
      .ddr_addr_o       (ddr_addr),
      .ddr_bank_o       (ddr_bank),
      .ddr_dq_io        (ddr_dq),
      .ddr_dqs_io       (ddr_dqs),
      .ddr_dm_o         (ddr_dm),
      .ddr_ck_o         (ddr_ck),
      .ddr_cke_o        (ddr_cke),
      .ddr_cs_o         (ddr_cs),
      .ddr_ras_o        (ddr_ras),
      .ddr_cas_o        (ddr_cas),
      .ddr_we_o         (ddr_we),
      .ddr_odt_o        (ddr_odt),
      .ddr_reset_no     (ddr_reset_n)
`endif
  );

  // ------------------------------------------------ Wishbone Return Mux
  always_comb begin : comb_wb_return
    wb_stall   = 1'b0;
    wb_ack     = 1'b0;
    wb_err     = 1'b0;
    wb_dat_s2m = 64'd0;

    if (sel_bram_c) begin
      wb_stall   = bram_stall;
      wb_ack     = bram_ack;
      wb_err     = bram_err;
      wb_dat_s2m = bram_dat;
    end else if (sel_uart_c) begin
      wb_stall   = uart_stall;
      wb_ack     = uart_ack;
      wb_err     = uart_err;
      wb_dat_s2m = uart_dat;
    end else if (sel_wasm_c) begin
      wb_stall   = wasm_stall;
      wb_ack     = wasm_ack;
      wb_err     = wasm_err;
      wb_dat_s2m = wasm_dat;
    end else if (sel_gpio_c) begin
      wb_stall   = 1'b0;
      wb_ack     = gpio_ack_q;
      wb_err     = 1'b0;
      wb_dat_s2m = gpio_dat_q;
    end else if (sel_ddr3_c) begin
      wb_stall   = ddr3_stall;
      wb_ack     = ddr3_ack;
      wb_err     = ddr3_err;
      wb_dat_s2m = ddr3_dat;
    end else begin
      wb_stall   = 1'b0;
      wb_ack     = 1'b0;
      wb_err     = unmapped_err_q;
      wb_dat_s2m = 64'd0;
    end
  end

endmodule : tang138k_soc_top

`default_nettype wire
`endif // TANG138K_SOC_TOP_SV_
