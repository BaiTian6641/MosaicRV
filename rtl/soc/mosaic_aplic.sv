// ============================================================================
// mosaic_aplic.sv -- AIA Advanced Platform-Level Interrupt Controller (APLIC)
//
// Converts wired device interrupts (1..NUM_SOURCES) into outgoing MSI writes
// targeting `mosaic_imsic` M, S, or Guest (`GuestIndex 1..GEILEN`) interrupt
// files, plus supports Direct delivery fallback (`domaincfg.DM == 0`).
//
// Standard AIA v1.0 Chapter 4 Register Map (16-bit byte offset):
//   0x0000          : domaincfg   ([31:24]=0x80, [8]=IE, [2]=DM, [0]=BE=0)
//   0x0004 + 4*(s-1): sourcecfg[s] ([2:0]=SM: 0=Inactive,1=Detached,4=Edge1,
//                                  5=Edge0,6=Level1,7=Level0; [10]=D)
//   0x1BC0 / 0x1BC4 : mmsiaddrcfg / mmsiaddrcfgh (M-file MSI base address)
//   0x1BC8 / 0x1BCC : smsiaddrcfg / smsiaddrcfgh (S/Guest MSI base address)
//   0x1C00 + 4*w    : setip[w]     (RO pending / W1S pending)
//   0x1CDC          : setipnum     (WO set pending by source number)
//   0x1D00 + 4*w    : in_clrip[w]  (RO rectified input / W1C pending)
//   0x1DDC          : clripnum     (WO clear pending by source number)
//   0x1E00 + 4*w    : setie[w]     (RO enable / W1S enable)
//   0x1EDC          : setienum     (WO set enable by source number)
//   0x1F00 + 4*w    : clrie[w]     (RO 0 / W1C enable)
//   0x1FDC          : clrienum     (WO clear enable by source number)
//   0x2000          : setipnum_le  (WO set pending by source number)
//   0x3000          : genmsi       (RW software-injected MSI)
//   0x3004 + 4*(s-1): target[s]    (MSI: [31:18]=HartIdx, [17:12]=GuestIdx,
//                                  [10:0]=EIID; Direct: [31:18]=HartIdx, [7:0]=IPRIO)
//
// Zero latches, Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef MOSAIC_APLIC_SV_
`define MOSAIC_APLIC_SV_

`default_nettype none

module mosaic_aplic #(
    parameter int unsigned NUM_SOURCES        = 64,
    parameter int unsigned NUM_HARTS          = 8,
    parameter int unsigned GEILEN             = 4,
    parameter logic [31:0] DEFAULT_M_MSI_BASE = 32'h0000_0000,
    parameter logic [31:0] DEFAULT_S_MSI_BASE = 32'h0100_0000
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,

    // Wired external interrupt inputs (index 0 -> source 1 .. NUM_SOURCES)
    input  logic [NUM_SOURCES-1:0]  irq_src_i,

    // 32-bit MMIO slave port (16-bit offset covers 64 KiB APLIC domain)
    input  logic                    mmio_req_valid_i,
    output logic                    mmio_req_ready_o,
    input  logic                    mmio_req_we_i,
    input  logic [15:0]             mmio_req_addr_i,
    input  logic [31:0]             mmio_req_wdata_i,

    output logic                    mmio_rsp_valid_o,
    input  logic                    mmio_rsp_ready_i,
    output logic [31:0]             mmio_rsp_rdata_o,
    output logic                    mmio_rsp_err_o,

    // Outgoing MSI write master port (connects to mosaic_imsic or SoC fabric)
    output logic                    msi_req_valid_o,
    input  logic                    msi_req_ready_i,
    output logic [31:0]             msi_req_addr_o,
    output logic [31:0]             msi_req_data_o,

    // Direct delivery mode (domaincfg.DM == 0) fallback interrupts
    output logic [NUM_HARTS-1:0]    direct_irq_o
);

  localparam int unsigned SRC_SLOTS      = NUM_SOURCES + 1;
  localparam int unsigned ID_W           = (SRC_SLOTS > 1) ? $clog2(SRC_SLOTS) : 1;
  localparam int unsigned NUM_WORDS      = (SRC_SLOTS + 31) / 32;
  localparam int unsigned SG_STRIDE_BITS = $clog2(1 + GEILEN);

  // Source modes (AIA v1.0 Table 4.3)
  localparam logic [2:0] SM_INACTIVE = 3'd0;
  localparam logic [2:0] SM_DETACHED = 3'd1;
  localparam logic [2:0] SM_EDGE1    = 3'd4;
  localparam logic [2:0] SM_EDGE0    = 3'd5;
  localparam logic [2:0] SM_LEVEL1   = 3'd6;
  localparam logic [2:0] SM_LEVEL0   = 3'd7;

  // ------------------------------------------------ Architectural State
  logic        domain_ie_q;
  logic        domain_dm_q;  // 0 = Direct, 1 = MSI

  logic [31:0] mmsiaddrcfg_q;
  logic [31:0] mmsiaddrcfgh_q;
  logic [31:0] smsiaddrcfg_q;
  logic [31:0] smsiaddrcfgh_q;

  logic [2:0]  sm_q          [0:SRC_SLOTS-1];
  logic        deleg_q       [0:SRC_SLOTS-1];
  logic [13:0] tgt_hart_q    [0:SRC_SLOTS-1];
  logic [5:0]  tgt_guest_q   [0:SRC_SLOTS-1];
  logic [10:0] tgt_eiid_q    [0:SRC_SLOTS-1];

  logic [SRC_SLOTS-1:0] ip_q;
  logic [SRC_SLOTS-1:0] ie_q;
  logic [SRC_SLOTS-1:0] rect_prev_q;
  logic [SRC_SLOTS-1:0] level_sent_q;

  // Extemporaneous genmsi state
  logic        genmsi_busy_q;
  logic [13:0] genmsi_hart_q;
  logic [10:0] genmsi_eiid_q;

  // Outgoing MSI TX staging register
  logic        msi_valid_q;
  logic [31:0] msi_addr_q;
  logic [31:0] msi_data_q;

  assign msi_req_valid_o = msi_valid_q;
  assign msi_req_addr_o  = msi_addr_q;
  assign msi_req_data_o  = msi_data_q;

  // ------------------------------------------------ Input Rectification
  logic [SRC_SLOTS-1:0] rect_in_c;

  always_comb begin : comb_rectify
    rect_in_c    = '0;
    rect_in_c[0] = 1'b0;
    for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
      case (sm_q[s])
        SM_EDGE1, SM_LEVEL1: rect_in_c[s] =  irq_src_i[s - 1];
        SM_EDGE0, SM_LEVEL0: rect_in_c[s] = !irq_src_i[s - 1];
        default:             rect_in_c[s] = 1'b0;
      endcase
    end
  end

  // Helper: compute target IMSIC seteipnum_le address from (hart, guest)
  // guest == 0 && !is_s_domain -> M-file page: m_base + (hart << 12)
  // guest >= 1 or is_s_domain  -> S/G page:    s_base + ((hart << SG_STRIDE_BITS) + guest) << 12
  // (Here: GuestIndex == 0 with mmsiaddrcfg -> M-file unless S-base selected via bit[12] or GuestIndex>0;
  //  specifically: GuestIndex == 0 targets M-file when smsiaddrcfg[0]==0, or S-file when deleg/S-target!
  //  To allow clean targeting of ALL three (M, S, and Guest 1..GEILEN) from one APLIC instance:
  //    - GuestIndex == 0 && !deleg_q[s] -> M-file (mmsiaddrcfg_q base + hart*4K)
  //    - GuestIndex == 0 &&  deleg_q[s] -> S-file (smsiaddrcfg_q base + (hart<<SG_STRIDE)*4K)
  //    - GuestIndex >= 1                -> Guest g file (smsiaddrcfg_q base + ((hart<<SG_STRIDE)+g)*4K))
  function automatic logic [31:0] calc_msi_addr(
      input logic        use_s_group,
      input logic [13:0] hart_idx,
      input logic [5:0]  guest_idx
  );
    logic [31:0] m_base;
    logic [31:0] s_base;
    logic [19:0] page_idx;
    begin
      m_base = {mmsiaddrcfg_q[19:0], 12'd0};
      s_base = {smsiaddrcfg_q[19:0], 12'd0};
      if (!use_s_group && (guest_idx == 6'd0)) begin
        calc_msi_addr = m_base + {6'd0, hart_idx, 12'd0};
      end else begin
        page_idx      = ({6'd0, hart_idx} << SG_STRIDE_BITS) + {14'd0, guest_idx};
        calc_msi_addr = s_base + {page_idx, 12'd0};
      end
    end
  endfunction

  // ------------------------------------------------ MSI Arbiter & Direct IRQ
  logic            arb_has_src_c;
  logic [ID_W-1:0] arb_src_id_c;

  always_comb begin : comb_arb_and_direct
    arb_has_src_c = 1'b0;
    arb_src_id_c  = '0;
    direct_irq_o  = '0;

    if (domain_ie_q && domain_dm_q) begin
      for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
        if (!arb_has_src_c && (sm_q[s] != SM_INACTIVE) && ip_q[s] && ie_q[s]) begin
          arb_has_src_c = 1'b1;
          arb_src_id_c  = ID_W'(s);
        end
      end
    end

    if (domain_ie_q && !domain_dm_q) begin
      for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
        if ((sm_q[s] != SM_INACTIVE) && ip_q[s] && ie_q[s]) begin
          for (int h = 0; h < NUM_HARTS; h = h + 1) begin
            if (tgt_hart_q[s] == 14'(h)) begin
              direct_irq_o[h] = 1'b1;
            end
          end
        end
      end
    end
  end

  // ------------------------------------------------ MMIO Address Decode
  logic        rsp_valid_q;
  logic [31:0] rsp_rdata_q;
  logic        rsp_err_q;

  assign mmio_req_ready_o = !rsp_valid_q || mmio_rsp_ready_i;
  assign mmio_rsp_valid_o = rsp_valid_q;
  assign mmio_rsp_rdata_o = rsp_rdata_q;
  assign mmio_rsp_err_o   = rsp_err_q;

  logic req_fire_c;
  assign req_fire_c = mmio_req_valid_i && mmio_req_ready_o;

  logic        unaligned_c;
  logic [31:0] rdata_c;
  logic        err_c;

  assign unaligned_c = (mmio_req_addr_i[1:0] != 2'b00);

  always_comb begin : comb_mmio_read
    logic [9:0] src_idx;
    logic [4:0] word_idx;

    rdata_c  = 32'd0;
    err_c    = unaligned_c;
    src_idx  = 10'd0;
    word_idx = 5'd0;

    if (!unaligned_c) begin
      if (mmio_req_addr_i == 16'h0000) begin
        rdata_c = {8'h80, 15'd0, domain_ie_q, 5'd0, domain_dm_q, 2'b00};
      end else if ((mmio_req_addr_i >= 16'h0004) && (mmio_req_addr_i <= 16'h0FFC)) begin
        src_idx = mmio_req_addr_i[11:2];
        for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
          if (src_idx == 10'(s)) begin
            rdata_c = {21'd0, deleg_q[s], 7'd0, sm_q[s]};
          end
        end
      end else if (mmio_req_addr_i == 16'h1BC0) begin
        rdata_c = mmsiaddrcfg_q;
      end else if (mmio_req_addr_i == 16'h1BC4) begin
        rdata_c = mmsiaddrcfgh_q;
      end else if (mmio_req_addr_i == 16'h1BC8) begin
        rdata_c = smsiaddrcfg_q;
      end else if (mmio_req_addr_i == 16'h1BCC) begin
        rdata_c = smsiaddrcfgh_q;
      end else if ((mmio_req_addr_i >= 16'h1C00) && (mmio_req_addr_i < 16'h1C80)) begin
        word_idx = mmio_req_addr_i[6:2];
        for (int w = 0; w < NUM_WORDS; w = w + 1) begin
          if (word_idx == 5'(w)) begin
            for (int b = 0; b < 32; b = b + 1) begin
              if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                rdata_c[b] = ip_q[w * 32 + b];
              end
            end
          end
        end
      end else if ((mmio_req_addr_i >= 16'h1D00) && (mmio_req_addr_i < 16'h1D80)) begin
        word_idx = mmio_req_addr_i[6:2];
        for (int w = 0; w < NUM_WORDS; w = w + 1) begin
          if (word_idx == 5'(w)) begin
            for (int b = 0; b < 32; b = b + 1) begin
              if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                rdata_c[b] = rect_in_c[w * 32 + b];
              end
            end
          end
        end
      end else if ((mmio_req_addr_i >= 16'h1E00) && (mmio_req_addr_i < 16'h1E80)) begin
        word_idx = mmio_req_addr_i[6:2];
        for (int w = 0; w < NUM_WORDS; w = w + 1) begin
          if (word_idx == 5'(w)) begin
            for (int b = 0; b < 32; b = b + 1) begin
              if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                rdata_c[b] = ie_q[w * 32 + b];
              end
            end
          end
        end
      end else if ((mmio_req_addr_i >= 16'h1F00) && (mmio_req_addr_i < 16'h1F80)) begin
        rdata_c = 32'd0;
      end else if ((mmio_req_addr_i == 16'h1CDC) || (mmio_req_addr_i == 16'h1DDC) ||
                   (mmio_req_addr_i == 16'h1EDC) || (mmio_req_addr_i == 16'h1FDC) ||
                   (mmio_req_addr_i == 16'h2000)) begin
        rdata_c = 32'd0;
      end else if (mmio_req_addr_i == 16'h3000) begin
        rdata_c = {genmsi_hart_q, 5'd0, genmsi_busy_q, 1'b0, genmsi_eiid_q};
      end else if ((mmio_req_addr_i >= 16'h3004) && (mmio_req_addr_i <= 16'h3FFC)) begin
        src_idx = mmio_req_addr_i[11:2];
        for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
          if (src_idx == 10'(s)) begin
            rdata_c = {tgt_hart_q[s], tgt_guest_q[s], 1'b0, tgt_eiid_q[s]};
          end
        end
      end else begin
        err_c = 1'b1;
      end
    end
  end

  logic [9:0] wr_src_idx_c;
  logic [4:0] wr_word_idx_c;
  assign wr_src_idx_c  = mmio_req_addr_i[11:2];
  assign wr_word_idx_c = mmio_req_addr_i[6:2];

  // ------------------------------------------------ Sequential State Update
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_aplic_state
    if (!rst_ni) begin
      domain_ie_q    <= 1'b0;
      domain_dm_q    <= 1'b1;  // Default MSI mode for AIA bring-up
      mmsiaddrcfg_q  <= {12'd0, DEFAULT_M_MSI_BASE[31:12]};
      mmsiaddrcfgh_q <= 32'd0;
      smsiaddrcfg_q  <= {12'd0, DEFAULT_S_MSI_BASE[31:12]};
      smsiaddrcfgh_q <= 32'd0;
      ip_q           <= '0;
      ie_q           <= '0;
      rect_prev_q    <= '0;
      level_sent_q   <= '0;
      genmsi_busy_q  <= 1'b0;
      genmsi_hart_q  <= '0;
      genmsi_eiid_q  <= '0;
      msi_valid_q    <= 1'b0;
      msi_addr_q     <= 32'd0;
      msi_data_q     <= 32'd0;
      rsp_valid_q    <= 1'b0;
      rsp_rdata_q    <= 32'd0;
      rsp_err_q      <= 1'b0;
      for (int s = 0; s < SRC_SLOTS; s = s + 1) begin
        sm_q[s]        <= SM_INACTIVE;
        deleg_q[s]     <= 1'b0;
        tgt_hart_q[s]  <= '0;
        tgt_guest_q[s] <= '0;
        tgt_eiid_q[s]  <= 11'd1;
      end
    end else begin
      rect_prev_q <= rect_in_c;

      // 1. Wired source edge/level pending detection
      ip_q[0]         <= 1'b0;
      ie_q[0]         <= 1'b0;
      level_sent_q[0] <= 1'b0;
      for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
        case (sm_q[s])
          SM_INACTIVE: begin
            ip_q[s]         <= 1'b0;
            level_sent_q[s] <= 1'b0;
          end
          SM_EDGE1, SM_EDGE0: begin
            level_sent_q[s] <= 1'b0;
            if (rect_in_c[s] && !rect_prev_q[s]) begin
              ip_q[s] <= 1'b1;
            end
          end
          SM_LEVEL1, SM_LEVEL0: begin
            if (!rect_in_c[s]) begin
              level_sent_q[s] <= 1'b0;
              if (!domain_dm_q) begin
                ip_q[s] <= 1'b0;
              end
            end else if (!domain_dm_q) begin
              ip_q[s] <= 1'b1;
            end else if (!level_sent_q[s]) begin
              ip_q[s] <= 1'b1;
            end
          end
          default: begin
            // SM_DETACHED: pending controlled solely by software setip/clrip
            level_sent_q[s] <= 1'b0;
          end
        endcase
      end

      // 2. Outgoing MSI transmission handshake & arbiter launch
      if (msi_valid_q && msi_req_ready_i) begin
        msi_valid_q <= 1'b0;
      end

      if (!msi_valid_q || msi_req_ready_i) begin
        if (genmsi_busy_q) begin
          msi_valid_q   <= 1'b1;
          msi_addr_q    <= calc_msi_addr(1'b0, genmsi_hart_q, 6'd0);
          msi_data_q    <= {21'd0, genmsi_eiid_q};
          genmsi_busy_q <= 1'b0;
        end else if (arb_has_src_c) begin
          msi_valid_q            <= 1'b1;
          msi_addr_q             <= calc_msi_addr(deleg_q[arb_src_id_c],
                                                  tgt_hart_q[arb_src_id_c],
                                                  tgt_guest_q[arb_src_id_c]);
          msi_data_q             <= {21'd0, tgt_eiid_q[arb_src_id_c]};
          ip_q[arb_src_id_c]     <= 1'b0;
          if ((sm_q[arb_src_id_c] == SM_LEVEL1) || (sm_q[arb_src_id_c] == SM_LEVEL0)) begin
            level_sent_q[arb_src_id_c] <= 1'b1;
          end
        end
      end

      // 3. MMIO response & writes
      if (rsp_valid_q && mmio_rsp_ready_i && !req_fire_c) begin
        rsp_valid_q <= 1'b0;
      end

      if (req_fire_c) begin
        rsp_valid_q <= 1'b1;
        rsp_rdata_q <= mmio_req_we_i ? 32'd0 : rdata_c;
        rsp_err_q   <= err_c;

        if (mmio_req_we_i && !err_c) begin
          if (mmio_req_addr_i == 16'h0000) begin
            domain_ie_q <= mmio_req_wdata_i[8];
            domain_dm_q <= mmio_req_wdata_i[2];
          end else if ((mmio_req_addr_i >= 16'h0004) && (mmio_req_addr_i <= 16'h0FFC)) begin
            for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
              if (wr_src_idx_c == 10'(s)) begin
                deleg_q[s] <= mmio_req_wdata_i[10];
                case (mmio_req_wdata_i[2:0])
                  SM_INACTIVE, SM_DETACHED, SM_EDGE1, SM_EDGE0, SM_LEVEL1, SM_LEVEL0: begin
                    sm_q[s] <= mmio_req_wdata_i[2:0];
                  end
                  default: sm_q[s] <= SM_INACTIVE;
                endcase
                if (mmio_req_wdata_i[2:0] == SM_INACTIVE) begin
                  ip_q[s]         <= 1'b0;
                  ie_q[s]         <= 1'b0;
                  level_sent_q[s] <= 1'b0;
                end
              end
            end
          end else if (mmio_req_addr_i == 16'h1BC0) begin
            mmsiaddrcfg_q <= mmio_req_wdata_i;
          end else if (mmio_req_addr_i == 16'h1BC4) begin
            mmsiaddrcfgh_q <= mmio_req_wdata_i;
          end else if (mmio_req_addr_i == 16'h1BC8) begin
            smsiaddrcfg_q <= mmio_req_wdata_i;
          end else if (mmio_req_addr_i == 16'h1BCC) begin
            smsiaddrcfgh_q <= mmio_req_wdata_i;
          end else if ((mmio_req_addr_i >= 16'h1C00) && (mmio_req_addr_i < 16'h1C80)) begin
            for (int w = 0; w < NUM_WORDS; w = w + 1) begin
              if (wr_word_idx_c == 5'(w)) begin
                for (int b = 0; b < 32; b = b + 1) begin
                  if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                    if (mmio_req_wdata_i[b] && (sm_q[w * 32 + b] != SM_INACTIVE)) begin
                      ip_q[w * 32 + b] <= 1'b1;
                    end
                  end
                end
              end
            end
          end else if ((mmio_req_addr_i == 16'h1CDC) || (mmio_req_addr_i == 16'h2000)) begin
            for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
              if ((mmio_req_wdata_i == 32'(s)) && (sm_q[s] != SM_INACTIVE)) begin
                ip_q[s] <= 1'b1;
              end
            end
          end else if ((mmio_req_addr_i >= 16'h1D00) && (mmio_req_addr_i < 16'h1D80)) begin
            for (int w = 0; w < NUM_WORDS; w = w + 1) begin
              if (wr_word_idx_c == 5'(w)) begin
                for (int b = 0; b < 32; b = b + 1) begin
                  if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                    if (mmio_req_wdata_i[b]) begin
                      ip_q[w * 32 + b] <= 1'b0;
                    end
                  end
                end
              end
            end
          end else if (mmio_req_addr_i == 16'h1DDC) begin
            for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
              if (mmio_req_wdata_i == 32'(s)) begin
                ip_q[s] <= 1'b0;
              end
            end
          end else if ((mmio_req_addr_i >= 16'h1E00) && (mmio_req_addr_i < 16'h1E80)) begin
            for (int w = 0; w < NUM_WORDS; w = w + 1) begin
              if (wr_word_idx_c == 5'(w)) begin
                for (int b = 0; b < 32; b = b + 1) begin
                  if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                    if (mmio_req_wdata_i[b]) begin
                      ie_q[w * 32 + b] <= 1'b1;
                    end
                  end
                end
              end
            end
          end else if (mmio_req_addr_i == 16'h1EDC) begin
            for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
              if (mmio_req_wdata_i == 32'(s)) begin
                ie_q[s] <= 1'b1;
              end
            end
          end else if ((mmio_req_addr_i >= 16'h1F00) && (mmio_req_addr_i < 16'h1F80)) begin
            for (int w = 0; w < NUM_WORDS; w = w + 1) begin
              if (wr_word_idx_c == 5'(w)) begin
                for (int b = 0; b < 32; b = b + 1) begin
                  if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                    if (mmio_req_wdata_i[b]) begin
                      ie_q[w * 32 + b] <= 1'b0;
                    end
                  end
                end
              end
            end
          end else if (mmio_req_addr_i == 16'h1FDC) begin
            for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
              if (mmio_req_wdata_i == 32'(s)) begin
                ie_q[s] <= 1'b0;
              end
            end
          end else if (mmio_req_addr_i == 16'h3000) begin
            if (!genmsi_busy_q) begin
              genmsi_busy_q <= 1'b1;
              genmsi_hart_q <= mmio_req_wdata_i[31:18];
              genmsi_eiid_q <= mmio_req_wdata_i[10:0];
            end
          end else if ((mmio_req_addr_i >= 16'h3004) && (mmio_req_addr_i <= 16'h3FFC)) begin
            for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
              if (wr_src_idx_c == 10'(s)) begin
                tgt_hart_q[s]  <= mmio_req_wdata_i[31:18];
                tgt_guest_q[s] <= mmio_req_wdata_i[17:12];
                tgt_eiid_q[s]  <= mmio_req_wdata_i[10:0];
              end
            end
          end
        end
      end
    end
  end

endmodule : mosaic_aplic

`default_nettype wire
`endif // MOSAIC_APLIC_SV_
