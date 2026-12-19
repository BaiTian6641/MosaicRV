// ============================================================================
// mosaic_virtio_mmio.sv -- Modern VirtIO v2 MMIO Transport & Split-Virtqueue
// DMA Engine (Parameterized for blk / net / console / rng Bring-Up)
//
// Implements VirtIO v1.2 §4.2 (MMIO Transport, Version=2) & §2.7 (Split Queue):
//   - Standard MMIO Registers:
//       * 0x000 MagicValue      = 0x74726976 ("virt")
//       * 0x004 Version         = 2 (Modern VirtIO v2)
//       * 0x008 DeviceID        = parameterized (1=net, 2=blk, 3=console, 4=rng)
//       * 0x00C VendorID        = 0x4D535256 ("MSRV")
//       * 0x010/0x014           = DeviceFeatures / DeviceFeaturesSel
//       * 0x020/0x024           = DriverFeatures / DriverFeaturesSel
//       * 0x030/0x034/0x038     = QueueSel / QueueNumMax / QueueNum
//       * 0x044/0x050           = QueueReady / QueueNotify
//       * 0x060/0x064           = InterruptStatus / InterruptACK (W1C)
//       * 0x070                 = Status (write 0 resets transport & queues)
//       * 0x080..0x0A4          = QueueDesc / QueueDriver / QueueDevice (64-bit)
//       * 0x0FC                 = ConfigGeneration
//       * 0x100..0x13F          = 64-byte Device Configuration Space
//   - Autonomous Split-Virtqueue DMA Ring Bridge:
//       * On QueueNotify doorbell (while Status.DRIVER_OK && QueueReady):
//         reads avail.idx -> avail.ring[idx] -> 16B desc[head] via 64-bit DMA
//         master port and streams the fetched descriptor to the host backend.
//       * On host backend used-buffer completion (`used_valid_i`):
//         writes 8B used.ring[idx] ({id, len}) + 16b used.idx via DMA master
//         port and raises InterruptStatus[0] -> irq_o.
//
// Zero latches, Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef MOSAIC_VIRTIO_MMIO_SV_
`define MOSAIC_VIRTIO_MMIO_SV_

`default_nettype none

module mosaic_virtio_mmio #(
    parameter logic [31:0] DEVICE_ID    = 32'd2,          // 1=net, 2=blk, 3=console, 4=rng
    parameter logic [31:0] VENDOR_ID    = 32'h4D53_5256,  // "MSRV"
    parameter int unsigned NUM_QUEUES   = 2,
    parameter int unsigned QUEUE_MAX    = 64,
    parameter logic [63:0] DEV_FEATURES = 64'h0000_0001_0000_0000,  // VIRTIO_F_VERSION_1
    localparam int unsigned Q_IDX_W     = (NUM_QUEUES > 1) ? $clog2(NUM_QUEUES) : 1
) (
    input  logic             clk_i,
    input  logic             rst_ni,

    // Extra runtime device features & config-change pulse from host backend
    input  logic [63:0]      dev_features_ext_i,
    input  logic             cfg_irq_pulse_i,

    // Device configuration space preload port (16 x 32-bit words, 0x100..0x13F)
    input  logic             cfg_wr_en_i,
    input  logic [3:0]       cfg_wr_idx_i,
    input  logic [31:0]      cfg_wr_data_i,

    // 32-bit MMIO slave port (12-bit offset covers 4 KiB VirtIO-MMIO window)
    input  logic             mmio_req_valid_i,
    output logic             mmio_req_ready_o,
    input  logic             mmio_req_we_i,
    input  logic [11:0]      mmio_req_addr_i,
    input  logic [31:0]      mmio_req_wdata_i,
    input  logic [3:0]       mmio_req_wstrb_i = 4'hF,

    output logic             mmio_rsp_valid_o,
    input  logic             mmio_rsp_ready_i,
    output logic [31:0]      mmio_rsp_rdata_o,
    output logic             mmio_rsp_err_o,

    // 64-bit byte-strobed DMA master port (reads avail/desc, writes used ring)
    output logic             dma_req_valid_o,
    input  logic             dma_req_ready_i,
    output logic             dma_req_we_o,
    output logic [63:0]      dma_req_addr_o,
    output logic [7:0]       dma_req_wstrb_o,
    output logic [63:0]      dma_req_wdata_o,

    input  logic             dma_rsp_valid_i,
    output logic             dma_rsp_ready_o,
    input  logic [63:0]      dma_rsp_rdata_i,
    input  logic             dma_rsp_err_i,

    // Fetched split-virtqueue descriptor stream to host backend / PCIe DMA
    output logic             desc_valid_o,
    input  logic             desc_ready_i,
    output logic [Q_IDX_W-1:0] desc_queue_o,
    output logic [15:0]      desc_id_o,
    output logic [63:0]      desc_addr_o,
    output logic [31:0]      desc_len_o,
    output logic [15:0]      desc_flags_o,
    output logic [15:0]      desc_next_o,

    // Host backend used-buffer completion input (triggers used-ring DMA + IRQ)
    input  logic             used_valid_i,
    output logic             used_ready_o,
    input  logic [Q_IDX_W-1:0] used_queue_i,
    input  logic [15:0]      used_id_i,
    input  logic [31:0]      used_len_i,

    // Interrupt & status observability
    output logic             irq_o,
    output logic [7:0]       device_status_o,
    output logic [63:0]      driver_features_o,
    output logic             dma_err_o
);

  localparam logic [31:0] VIRTIO_MAGIC   = 32'h7472_6976;
  localparam logic [31:0] VIRTIO_VERSION = 32'd2;

  // DMA ring state machine
  typedef enum logic [3:0] {
    DMA_IDLE          = 4'd0,
    DMA_RD_AVAIL_IDX  = 4'd1,
    DMA_WT_AVAIL_IDX  = 4'd2,
    DMA_RD_AVAIL_RING = 4'd3,
    DMA_WT_AVAIL_RING = 4'd4,
    DMA_RD_DESC_LO    = 4'd5,
    DMA_WT_DESC_LO    = 4'd6,
    DMA_RD_DESC_HI    = 4'd7,
    DMA_WT_DESC_HI    = 4'd8,
    DMA_EMIT_DESC     = 4'd9,
    DMA_WR_USED_ID    = 4'd10,
    DMA_WT_USED_ID    = 4'd11,
    DMA_WR_USED_LEN   = 4'd12,
    DMA_WT_USED_LEN   = 4'd13,
    DMA_WR_USED_IDX   = 4'd14,
    DMA_WT_USED_IDX   = 4'd15
  } dma_state_e;

  // ------------------------------------------------ Transport Registers
  logic        dev_feat_sel_q;
  logic        drv_feat_sel_q;
  logic [63:0] drv_features_q;
  logic [31:0] q_sel_q;
  logic [7:0]  status_q;
  logic [1:0]  irq_status_q;
  logic [31:0] cfg_gen_q;
  logic [31:0] cfg_space_q [0:15];

  // Per-queue split-virtqueue state
  logic [15:0] q_num_q        [0:NUM_QUEUES-1];
  logic        q_ready_q      [0:NUM_QUEUES-1];
  logic [63:0] q_desc_addr_q  [0:NUM_QUEUES-1];
  logic [63:0] q_drv_addr_q   [0:NUM_QUEUES-1];
  logic [63:0] q_dev_addr_q   [0:NUM_QUEUES-1];
  logic [15:0] q_last_avail_q [0:NUM_QUEUES-1];
  logic [15:0] q_last_used_q  [0:NUM_QUEUES-1];
  logic [NUM_QUEUES-1:0] q_notify_pend_q;

  // DMA engine state & latched metadata
  dma_state_e         dma_state_q;
  logic [Q_IDX_W-1:0] dma_q_q;
  logic [15:0]        dma_avail_idx_q;
  logic [15:0]        dma_head_id_q;
  logic [63:0]        dma_desc_addr_q;
  logic [31:0]        dma_desc_len_q;
  logic [15:0]        dma_desc_flags_q;
  logic [15:0]        dma_desc_next_q;
  logic [15:0]        dma_used_id_q;
  logic [31:0]        dma_used_len_q;
  logic               dma_err_q;

  // MMIO response staging
  logic        rsp_valid_q;
  logic [31:0] rsp_rdata_q;
  logic        rsp_err_q;

  assign mmio_req_ready_o  = !rsp_valid_q || mmio_rsp_ready_i;
  assign mmio_rsp_valid_o  = rsp_valid_q;
  assign mmio_rsp_rdata_o  = rsp_rdata_q;
  assign mmio_rsp_err_o    = rsp_err_q;
  assign irq_o             = |irq_status_q;
  assign device_status_o   = status_q;
  assign driver_features_o = drv_features_q;
  assign dma_err_o         = dma_err_q;

  logic req_fire_c;
  assign req_fire_c = mmio_req_valid_i && mmio_req_ready_o;

  logic q_sel_valid_c;
  logic [Q_IDX_W-1:0] q_sel_idx_c;
  assign q_sel_valid_c = (q_sel_q < 32'(NUM_QUEUES));
  assign q_sel_idx_c   = q_sel_q[Q_IDX_W-1:0];

  logic [63:0] all_dev_features_c;
  assign all_dev_features_c = DEV_FEATURES | dev_features_ext_i;

  // Soft reset triggered by writing 0 to Status register (0x070)
  logic sw_reset_c;
  assign sw_reset_c = req_fire_c && mmio_req_we_i && (mmio_req_addr_i == 12'h070) &&
                      (mmio_req_wdata_i[7:0] == 8'h00);

  // ------------------------------------------------ MMIO Read Decode
  logic [31:0] rdata_c;
  logic        err_c;
  logic [3:0]  cfg_rd_idx_c;
  logic        is_cfg_space_c;
  assign cfg_rd_idx_c   = mmio_req_addr_i[5:2];
  assign is_cfg_space_c = (mmio_req_addr_i >= 12'h100) && (mmio_req_addr_i < 12'h140);

  always_comb begin : comb_mmio_read
    rdata_c = 32'd0;
    // VirtIO v1.2 section 4.2.2: control registers (< 0x100) enforce strict
    // 32-bit alignment, while device-specific config space (0x100..0x13F)
    // permits 8-bit, 16-bit, and 32-bit reads (returning the naturally
    // lane-aligned 32-bit word so w4_cluster_top {rdata, rdata} and the core
    // LSU / Debug SBA extract the exact sub-word lanes cleanly) and
    // byte-strobed 8-bit, 16-bit, and 32-bit writes via mmio_req_wstrb_i.
    err_c   = (mmio_req_addr_i[1:0] != 2'b00) && !is_cfg_space_c;

    if (!err_c) begin
      if (is_cfg_space_c) begin
        rdata_c = cfg_space_q[cfg_rd_idx_c];
      end else begin
        case (mmio_req_addr_i)
          12'h000: rdata_c = VIRTIO_MAGIC;
          12'h004: rdata_c = VIRTIO_VERSION;
          12'h008: rdata_c = DEVICE_ID;
          12'h00C: rdata_c = VENDOR_ID;
          12'h010: rdata_c = dev_feat_sel_q ? all_dev_features_c[63:32] : all_dev_features_c[31:0];
          12'h014, 12'h020, 12'h024, 12'h030, 12'h038, 12'h050, 12'h064: begin
            rdata_c = 32'd0;  // Write-only registers return 0 on read
          end
          12'h034: rdata_c = q_sel_valid_c ? 32'(QUEUE_MAX) : 32'd0;
          12'h044: rdata_c = q_sel_valid_c ? {31'd0, q_ready_q[q_sel_idx_c]} : 32'd0;
          12'h060: rdata_c = {30'd0, irq_status_q};
          12'h070: rdata_c = {24'd0, status_q};
          12'h080: rdata_c = q_sel_valid_c ? q_desc_addr_q[q_sel_idx_c][31:0]  : 32'd0;
          12'h084: rdata_c = q_sel_valid_c ? q_desc_addr_q[q_sel_idx_c][63:32] : 32'd0;
          12'h090: rdata_c = q_sel_valid_c ? q_drv_addr_q[q_sel_idx_c][31:0]   : 32'd0;
          12'h094: rdata_c = q_sel_valid_c ? q_drv_addr_q[q_sel_idx_c][63:32]  : 32'd0;
          12'h0A0: rdata_c = q_sel_valid_c ? q_dev_addr_q[q_sel_idx_c][31:0]   : 32'd0;
          12'h0A4: rdata_c = q_sel_valid_c ? q_dev_addr_q[q_sel_idx_c][63:32]  : 32'd0;
          12'h0FC: rdata_c = cfg_gen_q;
          default: begin
            err_c = 1'b1;
          end
        endcase
      end
    end
  end

  // ------------------------------------------------ DMA Address & Bus Mux
  logic               pend_q_found_c;
  logic [Q_IDX_W-1:0] pend_q_idx_c;

  always_comb begin : comb_pick_notify_q
    pend_q_found_c = 1'b0;
    pend_q_idx_c   = '0;
    if (status_q[2]) begin  // DRIVER_OK
      for (int q = 0; q < NUM_QUEUES; q = q + 1) begin
        if (!pend_q_found_c && q_notify_pend_q[q] && q_ready_q[q] && (q_num_q[q] != 16'd0)) begin
          pend_q_found_c = 1'b1;
          pend_q_idx_c   = Q_IDX_W'(q);
        end
      end
    end
  end

  // Ring slot index (mod power-of-two q_num_q, safely masked with q_num_q - 1)
  logic [15:0] avail_slot_c;
  logic [15:0] used_slot_c;
  logic [62:0] avail_elem_hw_c;
  logic [63:0] desc_entry_addr_c;
  logic [61:0] used_elem_id_w_c;
  logic [61:0] used_elem_len_w_c;
  logic [62:0] used_idx_hw_c;
  logic [15:0] next_used_idx_c;

  assign avail_slot_c      = q_last_avail_q[dma_q_q] & (q_num_q[dma_q_q] - 16'd1);
  assign used_slot_c       = q_last_used_q[dma_q_q]  & (q_num_q[dma_q_q] - 16'd1);
  assign avail_elem_hw_c   = q_drv_addr_q[dma_q_q][63:1] + 63'd2 + {47'd0, avail_slot_c};
  assign desc_entry_addr_c = q_desc_addr_q[dma_q_q] + {44'd0, dma_head_id_q, 4'd0};
  assign used_elem_id_w_c  = q_dev_addr_q[dma_q_q][63:2] + 62'd1 + {45'd0, used_slot_c, 1'b0};
  assign used_elem_len_w_c = used_elem_id_w_c + 62'd1;
  assign used_idx_hw_c     = q_dev_addr_q[dma_q_q][63:1] + 63'd1;
  assign next_used_idx_c   = q_last_used_q[dma_q_q] + 16'd1;

  // Aligned 64-bit DMA request outputs
  always_comb begin : comb_dma_bus
    dma_req_valid_o = 1'b0;
    dma_req_we_o    = 1'b0;
    dma_req_addr_o  = 64'd0;
    dma_req_wstrb_o = 8'h00;
    dma_req_wdata_o = 64'd0;
    dma_rsp_ready_o = 1'b0;

    case (dma_state_q)
      DMA_RD_AVAIL_IDX: begin
        dma_req_valid_o = 1'b1;
        dma_req_addr_o  = {q_drv_addr_q[dma_q_q][63:3], 3'b000};
      end
      DMA_RD_AVAIL_RING: begin
        dma_req_valid_o = 1'b1;
        dma_req_addr_o  = {avail_elem_hw_c[62:2], 3'b000};
      end
      DMA_RD_DESC_LO: begin
        dma_req_valid_o = 1'b1;
        dma_req_addr_o  = desc_entry_addr_c;
      end
      DMA_RD_DESC_HI: begin
        dma_req_valid_o = 1'b1;
        dma_req_addr_o  = desc_entry_addr_c + 64'd8;
      end
      DMA_WR_USED_ID: begin
        dma_req_valid_o = 1'b1;
        dma_req_we_o    = 1'b1;
        dma_req_addr_o  = {used_elem_id_w_c[61:1], 3'b000};
        if (used_elem_id_w_c[0]) begin
          dma_req_wstrb_o = 8'hF0;
          dma_req_wdata_o = {16'd0, dma_used_id_q, 32'd0};
        end else begin
          dma_req_wstrb_o = 8'h0F;
          dma_req_wdata_o = {32'd0, 16'd0, dma_used_id_q};
        end
      end
      DMA_WR_USED_LEN: begin
        dma_req_valid_o = 1'b1;
        dma_req_we_o    = 1'b1;
        dma_req_addr_o  = {used_elem_len_w_c[61:1], 3'b000};
        if (used_elem_len_w_c[0]) begin
          dma_req_wstrb_o = 8'hF0;
          dma_req_wdata_o = {dma_used_len_q, 32'd0};
        end else begin
          dma_req_wstrb_o = 8'h0F;
          dma_req_wdata_o = {32'd0, dma_used_len_q};
        end
      end
      DMA_WR_USED_IDX: begin
        dma_req_valid_o = 1'b1;
        dma_req_we_o    = 1'b1;
        dma_req_addr_o  = {used_idx_hw_c[62:2], 3'b000};
        case (used_idx_hw_c[1:0])
          2'd0: begin
            dma_req_wstrb_o = 8'h03;
            dma_req_wdata_o = {48'd0, next_used_idx_c};
          end
          2'd1: begin
            dma_req_wstrb_o = 8'h0C;
            dma_req_wdata_o = {32'd0, next_used_idx_c, 16'd0};
          end
          2'd2: begin
            dma_req_wstrb_o = 8'h30;
            dma_req_wdata_o = {16'd0, next_used_idx_c, 32'd0};
          end
          default: begin
            dma_req_wstrb_o = 8'hC0;
            dma_req_wdata_o = {next_used_idx_c, 48'd0};
          end
        endcase
      end
      DMA_WT_AVAIL_IDX, DMA_WT_AVAIL_RING, DMA_WT_DESC_LO, DMA_WT_DESC_HI,
      DMA_WT_USED_ID, DMA_WT_USED_LEN, DMA_WT_USED_IDX: begin
        dma_rsp_ready_o = 1'b1;
      end
      default: ;
    endcase
  end

  // Helper extraction of 16-bit halfword from 64-bit DMA read beat
  logic [1:0]  avail_idx_lane_c;
  logic [15:0] avail_idx_word_c;
  logic [15:0] avail_ring_word_c;

  assign avail_idx_lane_c = q_drv_addr_q[dma_q_q][2:1] + 2'd1;

  always_comb begin : comb_extract_u16
    case (avail_idx_lane_c)
      2'd0:    avail_idx_word_c = dma_rsp_rdata_i[15:0];
      2'd1:    avail_idx_word_c = dma_rsp_rdata_i[31:16];
      2'd2:    avail_idx_word_c = dma_rsp_rdata_i[47:32];
      default: avail_idx_word_c = dma_rsp_rdata_i[63:48];
    endcase

    case (avail_elem_hw_c[1:0])
      2'd0:    avail_ring_word_c = dma_rsp_rdata_i[15:0];
      2'd1:    avail_ring_word_c = dma_rsp_rdata_i[31:16];
      2'd2:    avail_ring_word_c = dma_rsp_rdata_i[47:32];
      default: avail_ring_word_c = dma_rsp_rdata_i[63:48];
    endcase
  end

  // Host descriptor & completion handshakes
  assign desc_valid_o = (dma_state_q == DMA_EMIT_DESC);
  assign desc_queue_o = dma_q_q;
  assign desc_id_o    = dma_head_id_q;
  assign desc_addr_o  = dma_desc_addr_q;
  assign desc_len_o   = dma_desc_len_q;
  assign desc_flags_o = dma_desc_flags_q;
  assign desc_next_o  = dma_desc_next_q;

  // Accept used completion in IDLE when target queue is ready and DRIVER_OK
  logic used_q_ok_c;
  assign used_q_ok_c  = status_q[2] && (int'(used_queue_i) < NUM_QUEUES) &&
                        q_ready_q[used_queue_i] && (q_num_q[used_queue_i] != 16'd0);
  assign used_ready_o = (dma_state_q == DMA_IDLE) && used_q_ok_c;

  // ------------------------------------------------ Sequential Logic
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_virtio_state
    if (!rst_ni) begin
      dev_feat_sel_q  <= 1'b0;
      drv_feat_sel_q  <= 1'b0;
      drv_features_q  <= 64'd0;
      q_sel_q         <= 32'd0;
      status_q        <= 8'd0;
      irq_status_q    <= 2'b00;
      cfg_gen_q       <= 32'd0;
      q_notify_pend_q <= '0;
      dma_state_q     <= DMA_IDLE;
      dma_q_q         <= '0;
      dma_avail_idx_q <= 16'd0;
      dma_head_id_q   <= 16'd0;
      dma_desc_addr_q <= 64'd0;
      dma_desc_len_q  <= 32'd0;
      dma_desc_flags_q <= 16'd0;
      dma_desc_next_q <= 16'd0;
      dma_used_id_q   <= 16'd0;
      dma_used_len_q  <= 32'd0;
      dma_err_q       <= 1'b0;
      rsp_valid_q     <= 1'b0;
      rsp_rdata_q     <= 32'd0;
      rsp_err_q       <= 1'b0;
      for (int i = 0; i < 16; i = i + 1) cfg_space_q[i] <= 32'd0;
      for (int q = 0; q < NUM_QUEUES; q = q + 1) begin
        q_num_q[q]        <= 16'd0;
        q_ready_q[q]      <= 1'b0;
        q_desc_addr_q[q]  <= 64'd0;
        q_drv_addr_q[q]   <= 64'd0;
        q_dev_addr_q[q]   <= 64'd0;
        q_last_avail_q[q] <= 16'd0;
        q_last_used_q[q]  <= 16'd0;
      end
    end else begin
      // Host config preload
      if (cfg_wr_en_i) begin
        cfg_space_q[cfg_wr_idx_i] <= cfg_wr_data_i;
      end

      // MMIO response staging
      if (rsp_valid_q && mmio_rsp_ready_i && !req_fire_c) begin
        rsp_valid_q <= 1'b0;
      end
      if (req_fire_c) begin
        rsp_valid_q <= 1'b1;
        rsp_rdata_q <= mmio_req_we_i ? 32'd0 : rdata_c;
        rsp_err_q   <= err_c;
      end

      if (sw_reset_c) begin
        // VirtIO v2 spec §4.2.2.2: writing 0 to Status resets device state
        dev_feat_sel_q  <= 1'b0;
        drv_feat_sel_q  <= 1'b0;
        drv_features_q  <= 64'd0;
        q_sel_q         <= 32'd0;
        status_q        <= 8'd0;
        irq_status_q    <= 2'b00;
        q_notify_pend_q <= '0;
        dma_state_q     <= DMA_IDLE;
        dma_err_q       <= 1'b0;
        for (int q = 0; q < NUM_QUEUES; q = q + 1) begin
          q_num_q[q]        <= 16'd0;
          q_ready_q[q]      <= 1'b0;
          q_desc_addr_q[q]  <= 64'd0;
          q_drv_addr_q[q]   <= 64'd0;
          q_dev_addr_q[q]   <= 64'd0;
          q_last_avail_q[q] <= 16'd0;
          q_last_used_q[q]  <= 16'd0;
        end
      end else begin
        // Configuration change notification
        if (cfg_irq_pulse_i) begin
          cfg_gen_q       <= cfg_gen_q + 32'd1;
          irq_status_q[1] <= 1'b1;
        end

        // MMIO register writes
        if (req_fire_c && mmio_req_we_i && !err_c) begin
          case (mmio_req_addr_i)
            12'h014: dev_feat_sel_q <= mmio_req_wdata_i[0];
            12'h020: begin
              if (drv_feat_sel_q) begin
                drv_features_q[63:32] <= mmio_req_wdata_i;
              end else begin
                drv_features_q[31:0]  <= mmio_req_wdata_i;
              end
            end
            12'h024: drv_feat_sel_q <= mmio_req_wdata_i[0];
            12'h030: q_sel_q        <= mmio_req_wdata_i;
            12'h038: begin
              if (q_sel_valid_c && (mmio_req_wdata_i <= 32'(QUEUE_MAX))) begin
                q_num_q[q_sel_idx_c] <= mmio_req_wdata_i[15:0];
              end
            end
            12'h044: begin
              if (q_sel_valid_c) begin
                q_ready_q[q_sel_idx_c] <= mmio_req_wdata_i[0];
              end
            end
            12'h050: begin
              for (int q = 0; q < NUM_QUEUES; q = q + 1) begin
                if (mmio_req_wdata_i == 32'(q)) begin
                  q_notify_pend_q[q] <= 1'b1;
                end
              end
            end
            12'h064: irq_status_q <= irq_status_q & ~mmio_req_wdata_i[1:0];
            12'h070: status_q     <= mmio_req_wdata_i[7:0];
            12'h080: if (q_sel_valid_c) q_desc_addr_q[q_sel_idx_c][31:0]  <= mmio_req_wdata_i;
            12'h084: if (q_sel_valid_c) q_desc_addr_q[q_sel_idx_c][63:32] <= mmio_req_wdata_i;
            12'h090: if (q_sel_valid_c) q_drv_addr_q[q_sel_idx_c][31:0]   <= mmio_req_wdata_i;
            12'h094: if (q_sel_valid_c) q_drv_addr_q[q_sel_idx_c][63:32]  <= mmio_req_wdata_i;
            12'h0A0: if (q_sel_valid_c) q_dev_addr_q[q_sel_idx_c][31:0]   <= mmio_req_wdata_i;
            12'h0A4: if (q_sel_valid_c) q_dev_addr_q[q_sel_idx_c][63:32]  <= mmio_req_wdata_i;
            default: begin
              if (is_cfg_space_c) begin
                for (int b = 0; b < 4; b = b + 1) begin
                  if (mmio_req_wstrb_i[b]) begin
                    cfg_space_q[cfg_rd_idx_c][b*8 +: 8] <= mmio_req_wdata_i[b*8 +: 8];
                  end
                end
              end
            end
          endcase
        end

        // ------------------------------------------ Split-Virtqueue DMA FSM
        case (dma_state_q)
          DMA_IDLE: begin
            // Prioritize completing used buffers so ring frees promptly
            if (used_valid_i && used_q_ok_c) begin
              dma_q_q        <= used_queue_i;
              dma_used_id_q  <= used_id_i;
              dma_used_len_q <= used_len_i;
              dma_state_q    <= DMA_WR_USED_ID;
            end else if (pend_q_found_c) begin
              dma_q_q     <= pend_q_idx_c;
              dma_state_q <= DMA_RD_AVAIL_IDX;
            end
          end

          DMA_RD_AVAIL_IDX: begin
            if (dma_req_ready_i) dma_state_q <= DMA_WT_AVAIL_IDX;
          end

          DMA_WT_AVAIL_IDX: begin
            if (dma_rsp_valid_i) begin
              if (dma_rsp_err_i) begin
                dma_err_q               <= 1'b1;
                q_notify_pend_q[dma_q_q] <= 1'b0;
                dma_state_q             <= DMA_IDLE;
              end else begin
                dma_avail_idx_q <= avail_idx_word_c;
                if (avail_idx_word_c == q_last_avail_q[dma_q_q]) begin
                  // All available descriptors consumed
                  q_notify_pend_q[dma_q_q] <= 1'b0;
                  dma_state_q              <= DMA_IDLE;
                end else begin
                  dma_state_q <= DMA_RD_AVAIL_RING;
                end
              end
            end
          end

          DMA_RD_AVAIL_RING: begin
            if (dma_req_ready_i) dma_state_q <= DMA_WT_AVAIL_RING;
          end

          DMA_WT_AVAIL_RING: begin
            if (dma_rsp_valid_i) begin
              if (dma_rsp_err_i) begin
                dma_err_q                <= 1'b1;
                q_notify_pend_q[dma_q_q] <= 1'b0;
                dma_state_q              <= DMA_IDLE;
              end else begin
                dma_head_id_q <= avail_ring_word_c;
                dma_state_q   <= DMA_RD_DESC_LO;
              end
            end
          end

          DMA_RD_DESC_LO: begin
            if (dma_req_ready_i) dma_state_q <= DMA_WT_DESC_LO;
          end

          DMA_WT_DESC_LO: begin
            if (dma_rsp_valid_i) begin
              if (dma_rsp_err_i) begin
                dma_err_q                <= 1'b1;
                q_notify_pend_q[dma_q_q] <= 1'b0;
                dma_state_q              <= DMA_IDLE;
              end else begin
                dma_desc_addr_q <= dma_rsp_rdata_i;
                dma_state_q     <= DMA_RD_DESC_HI;
              end
            end
          end

          DMA_RD_DESC_HI: begin
            if (dma_req_ready_i) dma_state_q <= DMA_WT_DESC_HI;
          end

          DMA_WT_DESC_HI: begin
            if (dma_rsp_valid_i) begin
              if (dma_rsp_err_i) begin
                dma_err_q                <= 1'b1;
                q_notify_pend_q[dma_q_q] <= 1'b0;
                dma_state_q              <= DMA_IDLE;
              end else begin
                dma_desc_len_q   <= dma_rsp_rdata_i[31:0];
                dma_desc_flags_q <= dma_rsp_rdata_i[47:32];
                dma_desc_next_q  <= dma_rsp_rdata_i[63:48];
                dma_state_q      <= DMA_EMIT_DESC;
              end
            end
          end

          DMA_EMIT_DESC: begin
            if (desc_ready_i) begin
              q_last_avail_q[dma_q_q] <= q_last_avail_q[dma_q_q] + 16'd1;
              // Re-check if more descriptors remain in avail ring
              if ((q_last_avail_q[dma_q_q] + 16'd1) != dma_avail_idx_q) begin
                dma_state_q <= DMA_RD_AVAIL_RING;
              end else begin
                q_notify_pend_q[dma_q_q] <= 1'b0;
                dma_state_q              <= DMA_IDLE;
              end
            end
          end

          DMA_WR_USED_ID: begin
            if (dma_req_ready_i) dma_state_q <= DMA_WT_USED_ID;
          end

          DMA_WT_USED_ID: begin
            if (dma_rsp_valid_i) begin
              if (dma_rsp_err_i) begin
                dma_err_q   <= 1'b1;
                dma_state_q <= DMA_IDLE;
              end else begin
                dma_state_q <= DMA_WR_USED_LEN;
              end
            end
          end

          DMA_WR_USED_LEN: begin
            if (dma_req_ready_i) dma_state_q <= DMA_WT_USED_LEN;
          end

          DMA_WT_USED_LEN: begin
            if (dma_rsp_valid_i) begin
              if (dma_rsp_err_i) begin
                dma_err_q   <= 1'b1;
                dma_state_q <= DMA_IDLE;
              end else begin
                dma_state_q <= DMA_WR_USED_IDX;
              end
            end
          end

          DMA_WR_USED_IDX: begin
            if (dma_req_ready_i) dma_state_q <= DMA_WT_USED_IDX;
          end

          DMA_WT_USED_IDX: begin
            if (dma_rsp_valid_i) begin
              if (dma_rsp_err_i) begin
                dma_err_q <= 1'b1;
              end else begin
                q_last_used_q[dma_q_q] <= next_used_idx_c;
                irq_status_q[0]        <= 1'b1;  // Used Buffer Notification IRQ
              end
              dma_state_q <= DMA_IDLE;
            end
          end

          default: dma_state_q <= DMA_IDLE;
        endcase
      end
    end
  end

endmodule : mosaic_virtio_mmio

`default_nettype wire
`endif // MOSAIC_VIRTIO_MMIO_SV_
