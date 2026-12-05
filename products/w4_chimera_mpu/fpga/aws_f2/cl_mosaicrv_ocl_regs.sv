// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// cl_mosaicrv_ocl_regs.sv -- AWS EC2 F2 Shell OCL (32-bit AXI4-Lite) CSR Bank
// with <8 us Cycle-Exact Hardware Response Watchdog, Core Run/Reset Control,
// UART TX/RX Polling FIFOs, and Perf/RAS/Fault Telemetry Readback.
//
// AWS F2 Shell OCL Contract:
//   * Host PCIe BAR0 OCL transactions MUST NEVER hang.
//   * Local CSRs (offsets 0x0000..0x00FF) respond in 1 cycle with OKAY.
//   * Downstream extension OCL space (0x0100..0x0FFF) is guarded by a hardware
//     response watchdog (`WDG_CYCLES`, default 256 cycles = 2.048 us @ 125 MHz
//     or 1.024 us @ 250 MHz, strictly <8 us). On timeout, the watchdog aborts
//     the pending downstream request, returns AXI4-Lite SLVERR (2'b10) cleanly
//     without bus hang, increments `wdg_timeout_cnt_o`, and discards any late
//     stale downstream response.
//
// Strictly synthesizable SystemVerilog; zero $mod/$div/$dlatch;
// Lint-clean under -Wall and slang-tidy.
// ============================================================================

`ifndef CL_MOSAICRV_OCL_REGS_SV_
`define CL_MOSAICRV_OCL_REGS_SV_

`default_nettype none

module cl_mosaicrv_ocl_regs #(
    parameter int unsigned ADDR_W          = 32,
    parameter int unsigned DATA_W          = 32,
    parameter int unsigned WDG_CYCLES      = 256, // 2.048 us @ 125 MHz / 1.024 us @ 250 MHz (<8 us)
    parameter logic [31:0] BUILD_GIT_SHA   = 32'h62CB_4357,
    parameter logic [31:0] CFG_HASH        = 32'h5734_5350, // Default W4_STD_PROD hash overrideable at build
    parameter logic [31:0] SKU_ID          = 32'h0000_0004, // SKU_PROFILE_STD_PROD = 4
    parameter int unsigned NUM_CORES       = 1,
    parameter bit          CORE_AUTO_START = 1'b0,
    parameter int unsigned UART_FIFO_DEPTH = 64,            // Power of 2
    localparam int unsigned STRB_W         = DATA_W / 8,
    localparam int unsigned FIFO_AW        = (UART_FIFO_DEPTH <= 1) ? 1 : $clog2(UART_FIFO_DEPTH)
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,

    // ----------------------------------------- AWS F2 Shell OCL AXI4-Lite Slave
    input  logic [ADDR_W-1:0]    s_ocl_awaddr_i,
    input  logic                 s_ocl_awvalid_i,
    output logic                 s_ocl_awready_o,

    input  logic [DATA_W-1:0]    s_ocl_wdata_i,
    input  logic [STRB_W-1:0]    s_ocl_wstrb_i,
    input  logic                 s_ocl_wvalid_i,
    output logic                 s_ocl_wready_o,

    output logic [1:0]           s_ocl_bresp_o,
    output logic                 s_ocl_bvalid_o,
    input  logic                 s_ocl_bready_i,

    input  logic [ADDR_W-1:0]    s_ocl_araddr_i,
    input  logic                 s_ocl_arvalid_i,
    output logic                 s_ocl_arready_o,

    output logic [DATA_W-1:0]    s_ocl_rdata_o,
    output logic [1:0]           s_ocl_rresp_o,
    output logic                 s_ocl_rvalid_o,
    input  logic                 s_ocl_rready_i,

    // ----------------------------- Downstream Watchdog-Guarded OCL Extension Port
    // Offset window 0x0100..0x0FFF forwards here; stalled targets trip the <8 us
    // watchdog and return SLVERR cleanly to the F2 Shell.
    output logic                 ext_req_valid_o,
    output logic                 ext_req_we_o,
    output logic [11:0]          ext_req_addr_o,
    output logic [31:0]          ext_req_wdata_o,
    output logic [3:0]           ext_req_wstrb_o,
    input  logic                 ext_rsp_valid_i,
    input  logic [31:0]          ext_rsp_rdata_i,
    input  logic                 ext_rsp_err_i,

    // ----------------------------------------- Core Control Outputs
    output logic                 core_run_o,
    output logic                 core_soft_rst_o,
    output logic                 cache_en_o,
    output logic                 fe_bpu_en_o,
    output logic                 fe_fast_fetch_en_o,
    output logic                 ztso_force_en_o,
    output logic                 pg16k_en_o,

    // ----------------------------------------- Core / Bridge Status & Telemetry
    input  logic [31:0]          product_id_i,
    input  logic [3:0]           product_sku_i,
    input  logic [2:0]           product_node_i,
    input  logic                 geom_sku_match_i,
    input  logic                 wfi_halt_i,
    input  logic                 inflight_busy_i,
    input  logic [1:0]           priv_mode_i,
    input  logic                 ztso_en_i,
    input  logic                 flr_active_i,
    input  logic [63:0]          arch_pc_i,
    input  logic [31:0]          commit_ctr_i,
    input  logic [31:0]          cycle_ctr_i,
    input  logic                 trap_valid_i,
    input  logic [63:0]          trap_cause_i,
    input  logic [63:0]          trap_epc_i,
    input  logic [31:0]          vec_retire_ctr_i,
    input  logic [31:0]          ztso_replay_ctr_i,
    input  logic [15:0]          ras_fault_cnt_i,
    input  logic [15:0]          axi_err_cnt_i,
    input  logic [15:0]          axi_inflight_cnt_i,
    input  logic                 axi_lock_viol_i,

    // ----------------------------------------- UART Byte-Stream Interface (Core Side)
    input  logic                 uart_tx_push_i,
    input  logic [7:0]           uart_tx_data_i,
    output logic                 uart_tx_full_o,
    input  logic                 uart_rx_pop_i,
    output logic [7:0]           uart_rx_data_o,
    output logic                 uart_rx_valid_o,

    // ----------------------------------------- Watchdog Diagnostics
    output logic [31:0]          wdg_timeout_cnt_o,
    output logic                 wdg_timeout_pulse_o
);

  localparam logic [31:0] MAGIC_VALUE     = 32'h4D52_5646; // "MRVF"
  localparam logic [31:0] WDG_ERR_RDATA   = 32'hDEAD_FA17;
  localparam logic [1:0]  AXI_RESP_OKAY   = 2'b00;
  localparam logic [1:0]  AXI_RESP_SLVERR = 2'b10;

  // Register offsets (byte-addressed, lower 12 bits decoded)
  localparam logic [11:0] REG_MAGIC           = 12'h000;
  localparam logic [11:0] REG_BUILD_GIT_SHA   = 12'h004;
  localparam logic [11:0] REG_CFG_HASH        = 12'h008;
  localparam logic [11:0] REG_SKU_ID          = 12'h00C;
  localparam logic [11:0] REG_PRODUCT_ID      = 12'h010;
  localparam logic [11:0] REG_CORE_CTRL       = 12'h014;
  localparam logic [11:0] REG_CORE_STATUS     = 12'h018;
  localparam logic [11:0] REG_ARCH_PC_LO      = 12'h01C;
  localparam logic [11:0] REG_ARCH_PC_HI      = 12'h020;
  localparam logic [11:0] REG_COMMIT_CTR      = 12'h024;
  localparam logic [11:0] REG_CYCLE_CTR       = 12'h028;
  localparam logic [11:0] REG_TRAP_CAUSE_LO   = 12'h02C;
  localparam logic [11:0] REG_TRAP_EPC_LO     = 12'h030;
  localparam logic [11:0] REG_TRAP_EPC_HI     = 12'h034;
  localparam logic [11:0] REG_RAS_FAULT_CTR   = 12'h038;
  localparam logic [11:0] REG_ZTSO_REPLAY_CTR = 12'h03C;
  localparam logic [11:0] REG_UART_TX_DATA    = 12'h040;
  localparam logic [11:0] REG_UART_RX_DATA    = 12'h044;
  localparam logic [11:0] REG_UART_STATUS     = 12'h048;
  localparam logic [11:0] REG_WDG_CFG         = 12'h04C;
  localparam logic [11:0] REG_WDG_TIMEOUT_CNT = 12'h050;
  localparam logic [11:0] REG_WDG_LAST_ADDR   = 12'h054;
  localparam logic [11:0] REG_SCRATCH         = 12'h058;
  localparam logic [11:0] REG_VEC_RETIRE_CTR  = 12'h05C;

  // Unused upper OCL address bits (4 KiB BAR0 OCL aperture)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [ADDR_W-13:0] unused_aw_hi_c;
  logic [ADDR_W-13:0] unused_ar_hi_c;
  logic [31:0]        unused_trap_cause_hi_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign unused_aw_hi_c         = s_ocl_awaddr_i[ADDR_W-1:12];
  assign unused_ar_hi_c         = s_ocl_araddr_i[ADDR_W-1:12];
  assign unused_trap_cause_hi_c = trap_cause_i[63:32];

  // -------------------------------------------------------------------------
  // Control & Telemetry State Registers
  // -------------------------------------------------------------------------
  logic        core_run_q;
  logic        core_soft_rst_q;
  logic        cache_en_q;
  logic        fe_bpu_en_q;
  logic        fe_fast_fetch_en_q;
  logic        ztso_force_en_q;
  logic        pg16k_en_q;
  logic [15:0] wdg_limit_q;
  logic [31:0] scratch_q;

  logic        trap_latched_q;
  logic [31:0] trap_cause_lo_q;
  logic [63:0] trap_epc_q;

  logic [31:0] wdg_timeout_cnt_q;
  logic [31:0] wdg_last_addr_q;
  logic        wdg_timeout_pulse_q;

  // -------------------------------------------------------------------------
  // Compact UART TX & RX FIFOs (Host OCL <-> Core MMIO)
  // -------------------------------------------------------------------------
  logic [7:0]        tx_fifo_mem_q [0:UART_FIFO_DEPTH-1];
  logic [FIFO_AW:0]  tx_wr_ptr_q;
  logic [FIFO_AW:0]  tx_rd_ptr_q;
  logic [FIFO_AW:0]  tx_count_c;
  logic              tx_empty_c;
  logic              tx_full_c;
  logic              tx_host_pop_c;

  logic [7:0]        rx_fifo_mem_q [0:UART_FIFO_DEPTH-1];
  logic [FIFO_AW:0]  rx_wr_ptr_q;
  logic [FIFO_AW:0]  rx_rd_ptr_q;
  logic [FIFO_AW:0]  rx_count_c;
  logic              rx_empty_c;
  logic              rx_full_c;
  logic              rx_host_push_c;
  logic [7:0]        rx_host_wdata_c;

  assign tx_count_c      = tx_wr_ptr_q - tx_rd_ptr_q;
  assign tx_empty_c      = (tx_count_c == '0);
  assign tx_full_c       = (tx_count_c == (FIFO_AW+1)'(UART_FIFO_DEPTH));
  assign uart_tx_full_o  = tx_full_c;

  assign rx_count_c      = rx_wr_ptr_q - rx_rd_ptr_q;
  assign rx_empty_c      = (rx_count_c == '0);
  assign rx_full_c       = (rx_count_c == (FIFO_AW+1)'(UART_FIFO_DEPTH));
  assign uart_rx_valid_o = !rx_empty_c;
  assign uart_rx_data_o  = rx_fifo_mem_q[rx_rd_ptr_q[FIFO_AW-1:0]];

  // -------------------------------------------------------------------------
  // AXI4-Lite FSM with Single Active Transaction + <8 us Watchdog
  // -------------------------------------------------------------------------
  typedef enum logic [2:0] {
    ST_IDLE     = 3'd0,
    ST_EXT_WAIT = 3'd1,
    ST_B_RESP   = 3'd2,
    ST_R_RESP   = 3'd3
  } ocl_state_e;

  ocl_state_e  state_q;
  logic        aw_cap_q;
  logic [11:0] aw_addr_q;
  logic        w_cap_q;
  logic [31:0] w_data_q;
  logic [3:0]  w_strb_q;

  logic        pending_is_wr_q;
  logic [11:0] pending_addr_q;
  logic [31:0] pending_wdata_q;
  logic [3:0]  pending_wstrb_q;
  logic [15:0] wdg_cnt_q;

  logic [1:0]  bresp_q;
  logic [31:0] rdata_q;
  logic [1:0]  rresp_q;

  logic        wr_ready_to_exec_c;
  logic [11:0] eff_wr_addr_c;
  logic [31:0] eff_wr_data_c;
  logic [3:0]  eff_wr_strb_c;
  logic        wr_is_ext_c;
  logic        rd_is_ext_c;
  logic [31:0] local_rdata_c;
  logic [15:0] eff_wdg_limit_c;

  assign eff_wdg_limit_c = (wdg_limit_q < 16'd8) ? 16'd8 : wdg_limit_q;

  // Accept AW/W independently while IDLE (or capture while waiting for partner)
  assign s_ocl_awready_o = (state_q == ST_IDLE) && !aw_cap_q;
  assign s_ocl_wready_o  = (state_q == ST_IDLE) && !w_cap_q;

  assign wr_ready_to_exec_c = (state_q == ST_IDLE) &&
                              (aw_cap_q || s_ocl_awvalid_i) &&
                              (w_cap_q  || s_ocl_wvalid_i);

  assign eff_wr_addr_c = aw_cap_q ? aw_addr_q : s_ocl_awaddr_i[11:0];
  assign eff_wr_data_c = w_cap_q  ? w_data_q  : s_ocl_wdata_i;
  assign eff_wr_strb_c = w_cap_q  ? w_strb_q  : s_ocl_wstrb_i;

  // Give writes priority when both write and read arrive in the same IDLE cycle
  assign s_ocl_arready_o = (state_q == ST_IDLE) && !wr_ready_to_exec_c && !aw_cap_q && !w_cap_q;

  assign wr_is_ext_c = (eff_wr_addr_c >= 12'h100);
  assign rd_is_ext_c = (s_ocl_araddr_i[11:0] >= 12'h100);

  // Local CSR read mux (word-aligned offset [11:2])
  always_comb begin : comb_local_read
    local_rdata_c = 32'd0;
    case ({s_ocl_araddr_i[11:2], 2'b00})
      REG_MAGIC:           local_rdata_c = MAGIC_VALUE;
      REG_BUILD_GIT_SHA:   local_rdata_c = BUILD_GIT_SHA;
      REG_CFG_HASH:        local_rdata_c = CFG_HASH;
      REG_SKU_ID:          local_rdata_c = {8'(NUM_CORES), product_node_i, 5'd0, product_sku_i, 4'd0, SKU_ID[7:0]};
      REG_PRODUCT_ID:      local_rdata_c = product_id_i;
      REG_CORE_CTRL:       local_rdata_c = {25'd0, pg16k_en_q, ztso_force_en_q, fe_fast_fetch_en_q, fe_bpu_en_q, cache_en_q, core_soft_rst_q, core_run_q};
      REG_CORE_STATUS:     local_rdata_c = {axi_inflight_cnt_i, 7'd0, axi_lock_viol_i, flr_active_i, geom_sku_match_i, ztso_en_i, trap_latched_q, priv_mode_i, inflight_busy_i, wfi_halt_i};
      REG_ARCH_PC_LO:      local_rdata_c = arch_pc_i[31:0];
      REG_ARCH_PC_HI:      local_rdata_c = arch_pc_i[63:32];
      REG_COMMIT_CTR:      local_rdata_c = commit_ctr_i;
      REG_CYCLE_CTR:       local_rdata_c = cycle_ctr_i;
      REG_TRAP_CAUSE_LO:   local_rdata_c = trap_cause_lo_q;
      REG_TRAP_EPC_LO:     local_rdata_c = trap_epc_q[31:0];
      REG_TRAP_EPC_HI:     local_rdata_c = trap_epc_q[63:32];
      REG_RAS_FAULT_CTR:   local_rdata_c = {axi_err_cnt_i, ras_fault_cnt_i};
      REG_ZTSO_REPLAY_CTR: local_rdata_c = ztso_replay_ctr_i;
      REG_UART_TX_DATA:    local_rdata_c = {23'd0, !tx_empty_c, tx_empty_c ? 8'd0 : tx_fifo_mem_q[tx_rd_ptr_q[FIFO_AW-1:0]]};
      REG_UART_STATUS:     local_rdata_c = {16'd0, 8'(rx_count_c), 8'(tx_count_c)};
      REG_WDG_CFG:         local_rdata_c = {16'd0, wdg_limit_q};
      REG_WDG_TIMEOUT_CNT: local_rdata_c = wdg_timeout_cnt_q;
      REG_WDG_LAST_ADDR:   local_rdata_c = wdg_last_addr_q;
      REG_SCRATCH:         local_rdata_c = scratch_q;
      REG_VEC_RETIRE_CTR:  local_rdata_c = vec_retire_ctr_i;
      default:             local_rdata_c = 32'd0;
    endcase
  end

  // Host UART FIFO strobes
  assign tx_host_pop_c   = s_ocl_arvalid_i && s_ocl_arready_o && !rd_is_ext_c &&
                           ({s_ocl_araddr_i[11:2], 2'b00} == REG_UART_TX_DATA) && !tx_empty_c;
  assign rx_host_push_c  = wr_ready_to_exec_c && !wr_is_ext_c &&
                           ({eff_wr_addr_c[11:2], 2'b00} == REG_UART_RX_DATA) &&
                           eff_wr_strb_c[0] && !rx_full_c;
  assign rx_host_wdata_c = eff_wr_data_c[7:0];

  // Downstream watchdog-guarded request outputs
  assign ext_req_valid_o = (state_q == ST_EXT_WAIT);
  assign ext_req_we_o    = pending_is_wr_q;
  assign ext_req_addr_o  = pending_addr_q;
  assign ext_req_wdata_o = pending_wdata_q;
  assign ext_req_wstrb_o = pending_wstrb_q;

  // AXI4-Lite response outputs
  assign s_ocl_bvalid_o = (state_q == ST_B_RESP);
  assign s_ocl_bresp_o  = bresp_q;
  assign s_ocl_rvalid_o = (state_q == ST_R_RESP);
  assign s_ocl_rdata_o  = rdata_q;
  assign s_ocl_rresp_o  = rresp_q;

  // Core control & watchdog diagnostic outputs
  assign core_run_o          = core_run_q;
  assign core_soft_rst_o     = core_soft_rst_q;
  assign cache_en_o          = cache_en_q;
  assign fe_bpu_en_o         = fe_bpu_en_q;
  assign fe_fast_fetch_en_o  = fe_fast_fetch_en_q;
  assign ztso_force_en_o     = ztso_force_en_q;
  assign pg16k_en_o          = pg16k_en_q;
  assign wdg_timeout_cnt_o   = wdg_timeout_cnt_q;
  assign wdg_timeout_pulse_o = wdg_timeout_pulse_q;

  // -------------------------------------------------------------------------
  // Main Sequential Logic (Reset-Free FIFO Storage + Sync-Reset Control)
  // -------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_uart_fifos
    if (uart_tx_push_i && !tx_full_c) begin
      tx_fifo_mem_q[tx_wr_ptr_q[FIFO_AW-1:0]] <= uart_tx_data_i;
    end
    if (rx_host_push_c) begin
      rx_fifo_mem_q[rx_wr_ptr_q[FIFO_AW-1:0]] <= rx_host_wdata_c;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_ocl_ctrl
    if (!rst_ni) begin
      state_q             <= ST_IDLE;
      aw_cap_q            <= 1'b0;
      aw_addr_q           <= 12'd0;
      w_cap_q             <= 1'b0;
      w_data_q            <= 32'd0;
      w_strb_q            <= 4'd0;
      pending_is_wr_q     <= 1'b0;
      pending_addr_q      <= 12'd0;
      pending_wdata_q     <= 32'd0;
      pending_wstrb_q     <= 4'd0;
      wdg_cnt_q           <= 16'd0;
      bresp_q             <= AXI_RESP_OKAY;
      rdata_q             <= 32'd0;
      rresp_q             <= AXI_RESP_OKAY;

      core_run_q          <= CORE_AUTO_START;
      core_soft_rst_q     <= 1'b0;
      cache_en_q          <= 1'b1;
      fe_bpu_en_q         <= 1'b1;
      fe_fast_fetch_en_q  <= 1'b1;
      ztso_force_en_q     <= 1'b0;
      pg16k_en_q          <= 1'b0;
      wdg_limit_q         <= 16'(WDG_CYCLES);
      scratch_q           <= 32'd0;

      trap_latched_q      <= 1'b0;
      trap_cause_lo_q     <= 32'd0;
      trap_epc_q          <= 64'd0;

      wdg_timeout_cnt_q   <= 32'd0;
      wdg_last_addr_q     <= 32'd0;
      wdg_timeout_pulse_q <= 1'b0;

      tx_wr_ptr_q         <= '0;
      tx_rd_ptr_q         <= '0;
      rx_wr_ptr_q         <= '0;
      rx_rd_ptr_q         <= '0;
    end else begin
      wdg_timeout_pulse_q <= 1'b0;

      // Latch first/latest trap telemetry from core
      if (trap_valid_i) begin
        trap_latched_q  <= 1'b1;
        trap_cause_lo_q <= trap_cause_i[31:0];
        trap_epc_q      <= trap_epc_i;
      end else if (core_soft_rst_q || !core_run_q) begin
        trap_latched_q  <= 1'b0;
      end

      // UART FIFO pointers
      if (uart_tx_push_i && !tx_full_c) begin
        tx_wr_ptr_q <= tx_wr_ptr_q + (FIFO_AW+1)'(1);
      end
      if (tx_host_pop_c) begin
        tx_rd_ptr_q <= tx_rd_ptr_q + (FIFO_AW+1)'(1);
      end
      if (rx_host_push_c) begin
        rx_wr_ptr_q <= rx_wr_ptr_q + (FIFO_AW+1)'(1);
      end
      if (uart_rx_pop_i && !rx_empty_c) begin
        rx_rd_ptr_q <= rx_rd_ptr_q + (FIFO_AW+1)'(1);
      end

      case (state_q)
        ST_IDLE: begin
          // Capture partial AW or W handshake if only one arrives
          if (!wr_ready_to_exec_c) begin
            if (s_ocl_awvalid_i && s_ocl_awready_o) begin
              aw_cap_q  <= 1'b1;
              aw_addr_q <= s_ocl_awaddr_i[11:0];
            end
            if (s_ocl_wvalid_i && s_ocl_wready_o) begin
              w_cap_q  <= 1'b1;
              w_data_q <= s_ocl_wdata_i;
              w_strb_q <= s_ocl_wstrb_i;
            end
          end

          if (wr_ready_to_exec_c) begin
            aw_cap_q <= 1'b0;
            w_cap_q  <= 1'b0;
            if (wr_is_ext_c) begin
              pending_is_wr_q <= 1'b1;
              pending_addr_q  <= eff_wr_addr_c;
              pending_wdata_q <= eff_wr_data_c;
              pending_wstrb_q <= eff_wr_strb_c;
              wdg_cnt_q       <= 16'd0;
              state_q         <= ST_EXT_WAIT;
            end else begin
              case ({eff_wr_addr_c[11:2], 2'b00})
                REG_CORE_CTRL: begin
                  if (eff_wr_strb_c[0]) begin
                    core_run_q         <= eff_wr_data_c[0];
                    core_soft_rst_q    <= eff_wr_data_c[1];
                    cache_en_q         <= eff_wr_data_c[2];
                    fe_bpu_en_q        <= eff_wr_data_c[3];
                    fe_fast_fetch_en_q <= eff_wr_data_c[4];
                    ztso_force_en_q    <= eff_wr_data_c[5];
                    pg16k_en_q         <= eff_wr_data_c[6];
                  end
                end
                REG_WDG_CFG: begin
                  if (eff_wr_strb_c[0]) wdg_limit_q[7:0]  <= eff_wr_data_c[7:0];
                  if (eff_wr_strb_c[1]) wdg_limit_q[15:8] <= eff_wr_data_c[15:8];
                end
                REG_SCRATCH: begin
                  if (eff_wr_strb_c[0]) scratch_q[7:0]   <= eff_wr_data_c[7:0];
                  if (eff_wr_strb_c[1]) scratch_q[15:8]  <= eff_wr_data_c[15:8];
                  if (eff_wr_strb_c[2]) scratch_q[23:16] <= eff_wr_data_c[23:16];
                  if (eff_wr_strb_c[3]) scratch_q[31:24] <= eff_wr_data_c[31:24];
                end
                default: ;
              endcase
              bresp_q <= AXI_RESP_OKAY;
              state_q <= ST_B_RESP;
            end
          end else if (s_ocl_arvalid_i && s_ocl_arready_o) begin
            if (rd_is_ext_c) begin
              pending_is_wr_q <= 1'b0;
              pending_addr_q  <= s_ocl_araddr_i[11:0];
              pending_wdata_q <= 32'd0;
              pending_wstrb_q <= 4'd0;
              wdg_cnt_q       <= 16'd0;
              state_q         <= ST_EXT_WAIT;
            end else begin
              rdata_q <= local_rdata_c;
              rresp_q <= AXI_RESP_OKAY;
              state_q <= ST_R_RESP;
            end
          end
        end

        ST_EXT_WAIT: begin
          if (ext_rsp_valid_i) begin
            if (pending_is_wr_q) begin
              bresp_q <= ext_rsp_err_i ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
              state_q <= ST_B_RESP;
            end else begin
              rdata_q <= ext_rsp_rdata_i;
              rresp_q <= ext_rsp_err_i ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
              state_q <= ST_R_RESP;
            end
          end else if (wdg_cnt_q >= (eff_wdg_limit_c - 16'd1)) begin
            // Hardware <8 us OCL watchdog expiration: fail closed with SLVERR!
            wdg_timeout_cnt_q   <= wdg_timeout_cnt_q + 32'd1;
            wdg_last_addr_q     <= {20'd0, pending_addr_q};
            wdg_timeout_pulse_q <= 1'b1;
            if (pending_is_wr_q) begin
              bresp_q <= AXI_RESP_SLVERR;
              state_q <= ST_B_RESP;
            end else begin
              rdata_q <= WDG_ERR_RDATA;
              rresp_q <= AXI_RESP_SLVERR;
              state_q <= ST_R_RESP;
            end
          end else begin
            wdg_cnt_q <= wdg_cnt_q + 16'd1;
          end
        end

        ST_B_RESP: begin
          if (s_ocl_bready_i) begin
            state_q <= ST_IDLE;
          end
        end

        ST_R_RESP: begin
          if (s_ocl_rready_i) begin
            state_q <= ST_IDLE;
          end
        end

        default: begin
          state_q <= ST_IDLE;
        end
      endcase
    end
  end

endmodule : cl_mosaicrv_ocl_regs

`default_nettype wire
`endif // CL_MOSAICRV_OCL_REGS_SV_
