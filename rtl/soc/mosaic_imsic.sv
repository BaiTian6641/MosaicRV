// ============================================================================
// mosaic_imsic.sv -- AIA Incoming Message-Signaled Interrupt Controller
// (Smaia + Ssaia + GEILEN Guest External Interrupt Files per Hart)
//
// Implements AIA v1.0 Chapter 3 IMSIC per-hart interrupt files:
//   - Machine file      (file index 0)
//   - Supervisor file   (file index 1)
//   - GEILEN Guest files (file indices 2 .. 1+GEILEN, default GEILEN=4)
//     for zero-VM-Exit direct MSI delivery into virtualized guests via hgeip!
//
// MMIO Page Map (32-bit offset from IMSIC base):
//   - Bit [24] == 0: M-mode interrupt files
//       page h = 0x0000_0000 + h * 0x1000
//   - Bit [24] == 1: S-mode and Guest interrupt files
//       per-hart stride = (1 << $clog2(1 + GEILEN)) * 0x1000
//       sub-page 0           = Hart h S-mode file
//       sub-page g (1..GEILEN) = Hart h Guest file g
//   - Page offset 0x000: seteipnum_le (32-bit little-endian MSI write)
//   - Page offset 0x004: seteipnum_be (32-bit big-endian MSI write)
//
// Indirect CSR interface (miselect/mireg, siselect/sireg, vsiselect/vsireg):
//   - 0x070 : eidelivery  (bit 0: 0=disabled, 1=enabled)
//   - 0x072 : eithreshold (0=all IDs enabled; T>0 => only IDs < T deliverable)
//   - 0x080 + 2*k : eip[2*k] (64-bit word view, ID 0 hardwired 0)
//   - 0x0C0 + 2*k : eie[2*k] (64-bit word view, ID 0 hardwired 0)
//
// Atomic xtopei claim:
//   - Lower minor ID has strictly higher priority (1 = highest, NUM_IDS-1 = lowest).
//   - Concurrent MSI arrival for the same ID as an active claim preserves pending
//     (MSI set beats claim clear so no newly arriving MSI is ever lost).
//
// Formal mutant hooks (disabled by default):
//   -DMOSAIC_AIA_MUTANT_WRONG_PRIO     : reverses priority order (highest ID wins)
//   -DMOSAIC_AIA_MUTANT_DROP_RACE_MSI  : drops MSI arriving same cycle as claim
//   -DMOSAIC_AIA_MUTANT_IGNORE_THRESH  : ignores eithreshold filtering
// ============================================================================

`ifndef MOSAIC_IMSIC_SV_
`define MOSAIC_IMSIC_SV_

`default_nettype none

module mosaic_imsic #(
    parameter int unsigned NUM_HARTS = 8,
    parameter int unsigned GEILEN    = 4,
    parameter int unsigned NUM_IDS   = 64,
    localparam int unsigned HART_W         = (NUM_HARTS > 1) ? $clog2(NUM_HARTS) : 1,
    localparam int unsigned FILES_PER_HART = 2 + GEILEN,
    localparam int unsigned FILE_IDX_W     = (FILES_PER_HART > 1) ? $clog2(FILES_PER_HART) : 1,
    localparam int unsigned ID_W           = (NUM_IDS > 1) ? $clog2(NUM_IDS) : 1
) (
    input  logic                           clk_i,
    input  logic                           rst_ni,

    // MMIO MSI write slave port (seteipnum_le / seteipnum_be)
    input  logic                           mmio_req_valid_i,
    output logic                           mmio_req_ready_o,
    input  logic                           mmio_req_we_i,
    input  logic [31:0]                    mmio_req_addr_i,
    input  logic [31:0]                    mmio_req_wdata_i,

    output logic                           mmio_rsp_valid_o,
    input  logic                           mmio_rsp_ready_i,
    output logic [31:0]                    mmio_rsp_rdata_o,
    output logic                           mmio_rsp_err_o,

    // Indirect CSR access port (op: 00=read, 01=write, 10=set, 11=clear)
    input  logic                           csr_req_valid_i,
    input  logic [1:0]                     csr_req_op_i,
    input  logic [HART_W-1:0]              csr_req_hart_i,
    input  logic [FILE_IDX_W-1:0]          csr_req_file_i,
    input  logic [11:0]                    csr_req_iselect_i,
    input  logic [63:0]                    csr_req_wdata_i,
    output logic [63:0]                    csr_rsp_rdata_o,
    output logic                           csr_rsp_illegal_o,

    // Atomic xtopei claim port (mtopei / stopei / vstopei write)
    input  logic                           topei_claim_valid_i,
    input  logic [HART_W-1:0]              topei_claim_hart_i,
    input  logic [FILE_IDX_W-1:0]          topei_claim_file_i,
    output logic [31:0]                    topei_claim_val_o,

    // Per-hart hstatus.VGEIN selector (3-bit per hart, 1..GEILEN selects guest file)
    input  logic [NUM_HARTS*3-1:0]         vgein_flat_i,

    // Interrupt delivery & xtopei status outputs
    output logic [NUM_HARTS-1:0]           irq_meip_o,
    output logic [NUM_HARTS-1:0]           irq_seip_o,
    output logic [NUM_HARTS-1:0]           irq_vseip_o,
    output logic [NUM_HARTS*GEILEN-1:0]    hgeip_flat_o,
    output logic [NUM_HARTS*32-1:0]        mtopei_flat_o,
    output logic [NUM_HARTS*32-1:0]        stopei_flat_o,
    output logic [NUM_HARTS*32-1:0]        vstopei_flat_o
`ifdef FORMAL
    ,
    output logic [NUM_HARTS*FILES_PER_HART*NUM_IDS-1:0] f_eip_flat_o,
    output logic [NUM_HARTS*FILES_PER_HART*NUM_IDS-1:0] f_eie_flat_o,
    output logic [NUM_HARTS*FILES_PER_HART-1:0]         f_eidelivery_flat_o,
    output logic [NUM_HARTS*FILES_PER_HART*ID_W-1:0]    f_eithresh_flat_o,
    output logic [NUM_HARTS*FILES_PER_HART*ID_W-1:0]    f_top_id_flat_o,
    output logic [NUM_HARTS*FILES_PER_HART-1:0]         f_deliver_flat_o,
    output logic                                        f_msi_set_en_o,
    output logic [((NUM_HARTS*FILES_PER_HART > 1) ? $clog2(NUM_HARTS*FILES_PER_HART) : 1)-1:0] f_msi_set_file_o,
    output logic [ID_W-1:0]                             f_msi_set_id_o,
    output logic                                        f_claim_en_o,
    output logic [((NUM_HARTS*FILES_PER_HART > 1) ? $clog2(NUM_HARTS*FILES_PER_HART) : 1)-1:0] f_claim_file_o,
    output logic [ID_W-1:0]                             f_claim_id_o,
    output logic                                        f_csr_is_eip_o
`endif
);

  localparam int unsigned TOTAL_FILES    = NUM_HARTS * FILES_PER_HART;
  localparam int unsigned TOTAL_FILE_W   = (TOTAL_FILES > 1) ? $clog2(TOTAL_FILES) : 1;
  localparam int unsigned SG_STRIDE_BITS = $clog2(1 + GEILEN);
  localparam int unsigned NUM_64B_WORDS  = (NUM_IDS + 63) / 64;

  // --------------------------------------------------- Per-File State Arrays
  logic [NUM_IDS-1:0] eip_q        [0:TOTAL_FILES-1];
  logic [NUM_IDS-1:0] eie_q        [0:TOTAL_FILES-1];
  logic               eidelivery_q [0:TOTAL_FILES-1];
  logic [ID_W-1:0]    eithresh_q   [0:TOTAL_FILES-1];

  // Highest-priority deliverable ID per interrupt file (0 = none)
  logic [ID_W-1:0]    top_id_c     [0:TOTAL_FILES-1];
  logic               deliver_c    [0:TOTAL_FILES-1];

  function automatic logic [31:0] pack_topei(input logic [ID_W-1:0] id);
    logic [10:0] id11;
    begin
      id11       = 11'(id);
      pack_topei = {5'd0, id11, 5'd0, id11};
    end
  endfunction

  function automatic logic [31:0] bswap32(input logic [31:0] v);
    begin
      bswap32 = {v[7:0], v[15:8], v[23:16], v[31:24]};
    end
  endfunction

  // ------------------------------------------------ Priority Resolution
  always_comb begin : comb_priority_eval
    for (int f = 0; f < TOTAL_FILES; f = f + 1) begin
      logic found;
      logic [ID_W-1:0] best;
      found = 1'b0;
      best  = '0;
`ifdef MOSAIC_AIA_MUTANT_WRONG_PRIO
      // Deliberate mutant: scans descending (picks lowest-priority / highest ID)
      for (int i = NUM_IDS - 1; i >= 1; i = i - 1) begin
`else
      // AIA v1.0 spec: lowest non-zero minor ID has highest priority
      for (int i = 1; i < NUM_IDS; i = i + 1) begin
`endif
        logic thresh_ok;
`ifdef MOSAIC_AIA_MUTANT_IGNORE_THRESH
        thresh_ok = 1'b1;
`else
        thresh_ok = (eithresh_q[f] == '0) || (ID_W'(i) < eithresh_q[f]);
`endif
        if (!found && eip_q[f][i] && eie_q[f][i] && thresh_ok) begin
          found = 1'b1;
          best  = ID_W'(i);
        end
      end
      top_id_c[f]  = best;
      deliver_c[f] = eidelivery_q[f] && found;
    end
  end

  // Export per-hart external interrupt lines & xtopei CSR values
  always_comb begin : comb_outputs
    irq_meip_o     = '0;
    irq_seip_o     = '0;
    irq_vseip_o    = '0;
    hgeip_flat_o   = '0;
    mtopei_flat_o  = '0;
    stopei_flat_o  = '0;
    vstopei_flat_o = '0;

    for (int h = 0; h < NUM_HARTS; h = h + 1) begin
      logic [TOTAL_FILE_W-1:0] m_idx;
      logic [TOTAL_FILE_W-1:0] s_idx;
      logic [2:0]              vgein_h;

      m_idx   = TOTAL_FILE_W'(h * FILES_PER_HART + 0);
      s_idx   = TOTAL_FILE_W'(h * FILES_PER_HART + 1);
      vgein_h = vgein_flat_i[h*3 +: 3];

      irq_meip_o[h]             = deliver_c[m_idx];
      irq_seip_o[h]             = deliver_c[s_idx];
      mtopei_flat_o[h*32 +: 32] = pack_topei(top_id_c[m_idx]);
      stopei_flat_o[h*32 +: 32] = pack_topei(top_id_c[s_idx]);

      for (int g = 0; g < GEILEN; g = g + 1) begin
        logic [TOTAL_FILE_W-1:0] g_idx;
        g_idx = TOTAL_FILE_W'(h * FILES_PER_HART + 2 + g);
        hgeip_flat_o[h*GEILEN + g] = deliver_c[g_idx];
        if (vgein_h == 3'(g + 1)) begin
          irq_vseip_o[h]             = deliver_c[g_idx];
          vstopei_flat_o[h*32 +: 32] = pack_topei(top_id_c[g_idx]);
        end
      end
    end
  end

  // ------------------------------------------------ MMIO MSI Write Decode
  logic        rsp_valid_q;
  logic [31:0] rsp_rdata_q;
  logic        rsp_err_q;

  assign mmio_req_ready_o = !rsp_valid_q || mmio_rsp_ready_i;
  assign mmio_rsp_valid_o = rsp_valid_q;
  assign mmio_rsp_rdata_o = rsp_rdata_q;
  assign mmio_rsp_err_o   = rsp_err_q;

  logic req_fire_c;
  assign req_fire_c = mmio_req_valid_i && mmio_req_ready_o;

  logic                    msi_set_en_c;
  logic [TOTAL_FILE_W-1:0] msi_set_file_c;
  logic [ID_W-1:0]         msi_set_id_c;
  logic                    mmio_err_c;

  always_comb begin : comb_mmio_decode
    logic                    is_sg_group;
    logic [11:0]             page_off;
    logic [11:0]             raw_page;
    logic [11:0]             m_hart;
    logic [11:0]             sg_hart;
    logic [11:0]             sg_sub;
    logic                    file_valid;
    logic [31:0]             msi_val;
    logic [TOTAL_FILE_W-1:0] flat_idx;

    msi_set_en_c   = 1'b0;
    msi_set_file_c = '0;
    msi_set_id_c   = '0;
    mmio_err_c     = 1'b0;

    is_sg_group = mmio_req_addr_i[24];
    page_off    = mmio_req_addr_i[11:0];
    raw_page    = mmio_req_addr_i[23:12];
    m_hart      = raw_page;
    sg_hart     = raw_page >> SG_STRIDE_BITS;
    sg_sub      = raw_page & ((12'd1 << SG_STRIDE_BITS) - 12'd1);
    file_valid  = 1'b0;
    msi_val     = 32'd0;
    flat_idx    = '0;

    if (mmio_req_addr_i[31:25] == 7'd0) begin
      if (!is_sg_group) begin
        if (int'(m_hart) < NUM_HARTS) begin
          file_valid = 1'b1;
          flat_idx   = TOTAL_FILE_W'(int'(m_hart) * FILES_PER_HART);
        end
      end else begin
        if ((int'(sg_hart) < NUM_HARTS) && (int'(sg_sub) <= GEILEN)) begin
          file_valid = 1'b1;
          flat_idx   = TOTAL_FILE_W'(int'(sg_hart) * FILES_PER_HART + 1 + int'(sg_sub));
        end
      end
    end

    if (!file_valid || ((page_off != 12'h000) && (page_off != 12'h004))) begin
      mmio_err_c = 1'b1;
    end else if (req_fire_c && mmio_req_we_i) begin
      msi_val = (page_off == 12'h004) ? bswap32(mmio_req_wdata_i) : mmio_req_wdata_i;
      if ((msi_val >= 32'd1) && (msi_val < 32'(NUM_IDS))) begin
        msi_set_en_c   = 1'b1;
        msi_set_file_c = flat_idx;
        msi_set_id_c   = msi_val[ID_W-1:0];
      end
    end
  end

  // ------------------------------------------------ Indirect CSR Decode
  logic                    csr_file_ok_c;
  logic [TOTAL_FILE_W-1:0] csr_flat_file_c;
  logic                    csr_is_deliv_c;
  logic                    csr_is_thresh_c;
  logic                    csr_is_eip_c;
  logic                    csr_is_eie_c;
  logic [5:0]              csr_word_idx_c;

  always_comb begin : comb_csr_decode
    int unsigned h_u;
    int unsigned f_u;
    logic [63:0] rdata_tmp;

    h_u             = int'(csr_req_hart_i);
    f_u             = int'(csr_req_file_i);
    csr_file_ok_c   = (h_u < NUM_HARTS) && (f_u < FILES_PER_HART);
    csr_flat_file_c = csr_file_ok_c ? TOTAL_FILE_W'(h_u * FILES_PER_HART + f_u) : '0;

    csr_is_deliv_c  = (csr_req_iselect_i == 12'h070);
    csr_is_thresh_c = (csr_req_iselect_i == 12'h072);
    csr_is_eip_c    = (csr_req_iselect_i >= 12'h080) && (csr_req_iselect_i < 12'h0C0) &&
                      !csr_req_iselect_i[0];
    csr_is_eie_c    = (csr_req_iselect_i >= 12'h0C0) && (csr_req_iselect_i < 12'h100) &&
                      !csr_req_iselect_i[0];
    csr_word_idx_c  = {1'b0, csr_req_iselect_i[5:1]};

    rdata_tmp         = 64'd0;
    csr_rsp_illegal_o = 1'b0;

    if (!csr_file_ok_c) begin
      csr_rsp_illegal_o = 1'b1;
    end else if (csr_is_deliv_c) begin
      rdata_tmp = {63'd0, eidelivery_q[csr_flat_file_c]};
    end else if (csr_is_thresh_c) begin
      rdata_tmp = {{(64-ID_W){1'b0}}, eithresh_q[csr_flat_file_c]};
    end else if (csr_is_eip_c) begin
      for (int w = 0; w < NUM_64B_WORDS; w = w + 1) begin
        if (csr_word_idx_c == 6'(w)) begin
          for (int b = 0; b < 64; b = b + 1) begin
            if ((w * 64 + b) >= 1 && (w * 64 + b) < NUM_IDS) begin
              rdata_tmp[b] = eip_q[csr_flat_file_c][w * 64 + b];
            end
          end
        end
      end
    end else if (csr_is_eie_c) begin
      for (int w = 0; w < NUM_64B_WORDS; w = w + 1) begin
        if (csr_word_idx_c == 6'(w)) begin
          for (int b = 0; b < 64; b = b + 1) begin
            if ((w * 64 + b) >= 1 && (w * 64 + b) < NUM_IDS) begin
              rdata_tmp[b] = eie_q[csr_flat_file_c][w * 64 + b];
            end
          end
        end
      end
    end else begin
      csr_rsp_illegal_o = 1'b1;
    end

    csr_rsp_rdata_o = rdata_tmp;
  end

  // ------------------------------------------------ Atomic Claim Decode
  logic                    claim_en_c;
  logic [TOTAL_FILE_W-1:0] claim_file_c;
  logic [ID_W-1:0]         claim_id_c;

  always_comb begin : comb_claim_decode
    int unsigned ch_u;
    int unsigned cf_u;
    logic        c_ok;

    ch_u = int'(topei_claim_hart_i);
    cf_u = int'(topei_claim_file_i);
    c_ok = (ch_u < NUM_HARTS) && (cf_u < FILES_PER_HART);

    claim_file_c      = c_ok ? TOTAL_FILE_W'(ch_u * FILES_PER_HART + cf_u) : '0;
    claim_id_c        = c_ok ? top_id_c[claim_file_c] : '0;
    claim_en_c        = topei_claim_valid_i && c_ok && (claim_id_c != '0);
    topei_claim_val_o = c_ok ? pack_topei(claim_id_c) : 32'd0;
  end

  function automatic logic [63:0] apply_csr_op(
      input logic [1:0]  op,
      input logic [63:0] cur,
      input logic [63:0] wdata
  );
    begin
      case (op)
        2'b01:   apply_csr_op = wdata;
        2'b10:   apply_csr_op = cur | wdata;
        2'b11:   apply_csr_op = cur & ~wdata;
        default: apply_csr_op = cur;
      endcase
    end
  endfunction

  // Next-value combinational evaluation for indirect CSR write/set/clear
  logic [63:0] csr_nxt_word_c;
  assign csr_nxt_word_c = apply_csr_op(csr_req_op_i, csr_rsp_rdata_o, csr_req_wdata_i);

  // ------------------------------------------------ Sequential State Update
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_imsic_state
    if (!rst_ni) begin
      rsp_valid_q <= 1'b0;
      rsp_rdata_q <= 32'd0;
      rsp_err_q   <= 1'b0;
      for (int f = 0; f < TOTAL_FILES; f = f + 1) begin
        eip_q[f]        <= '0;
        eie_q[f]        <= '0;
        eidelivery_q[f] <= 1'b0;
        eithresh_q[f]   <= '0;
      end
    end else begin
      // MMIO response register
      if (rsp_valid_q && mmio_rsp_ready_i && !req_fire_c) begin
        rsp_valid_q <= 1'b0;
      end
      if (req_fire_c) begin
        rsp_valid_q <= 1'b1;
        rsp_rdata_q <= 32'd0;  // seteipnum_* always read as 0 per AIA spec
        rsp_err_q   <= mmio_err_c;
      end

      // 1. Indirect CSR writes (write / set / clear)
      if (csr_req_valid_i && (csr_req_op_i != 2'b00) && !csr_rsp_illegal_o) begin
        if (csr_is_deliv_c) begin
          eidelivery_q[csr_flat_file_c] <= csr_nxt_word_c[0];
        end else if (csr_is_thresh_c) begin
          eithresh_q[csr_flat_file_c] <= csr_nxt_word_c[ID_W-1:0];
        end else if (csr_is_eip_c) begin
          for (int w = 0; w < NUM_64B_WORDS; w = w + 1) begin
            if (csr_word_idx_c == 6'(w)) begin
              for (int b = 0; b < 64; b = b + 1) begin
                if ((w * 64 + b) >= 1 && (w * 64 + b) < NUM_IDS) begin
                  eip_q[csr_flat_file_c][w * 64 + b] <= csr_nxt_word_c[b];
                end
              end
            end
          end
        end else if (csr_is_eie_c) begin
          for (int w = 0; w < NUM_64B_WORDS; w = w + 1) begin
            if (csr_word_idx_c == 6'(w)) begin
              for (int b = 0; b < 64; b = b + 1) begin
                if ((w * 64 + b) >= 1 && (w * 64 + b) < NUM_IDS) begin
                  eie_q[csr_flat_file_c][w * 64 + b] <= csr_nxt_word_c[b];
                end
              end
            end
          end
        end
      end

      // 2. Atomic xtopei claim & MMIO MSI arrival
`ifdef MOSAIC_AIA_MUTANT_DROP_RACE_MSI
      // Deliberate mutant: MSI write happens before claim clear, so concurrent
      // MSI for the same ID as an active claim gets overwritten and lost!
      if (msi_set_en_c) begin
        eip_q[msi_set_file_c][msi_set_id_c] <= 1'b1;
      end
      if (claim_en_c) begin
        eip_q[claim_file_c][claim_id_c] <= 1'b0;
      end
`else
      // Correct AIA concurrency: claim clears old pending; concurrent MSI sets
      // pending afterwards so a newly arriving MSI is never dropped.
      if (claim_en_c) begin
        eip_q[claim_file_c][claim_id_c] <= 1'b0;
      end
      if (msi_set_en_c) begin
        eip_q[msi_set_file_c][msi_set_id_c] <= 1'b1;
      end
`endif

      // Bit 0 is architecturally hardwired to 0 in all interrupt files
      for (int f = 0; f < TOTAL_FILES; f = f + 1) begin
        eip_q[f][0] <= 1'b0;
        eie_q[f][0] <= 1'b0;
      end
    end
  end

`ifdef FORMAL
  always_comb begin : comb_formal_obs
    for (int f = 0; f < TOTAL_FILES; f = f + 1) begin
      f_eip_flat_o[f*NUM_IDS +: NUM_IDS]   = eip_q[f];
      f_eie_flat_o[f*NUM_IDS +: NUM_IDS]   = eie_q[f];
      f_eidelivery_flat_o[f]               = eidelivery_q[f];
      f_eithresh_flat_o[f*ID_W +: ID_W]    = eithresh_q[f];
      f_top_id_flat_o[f*ID_W +: ID_W]      = top_id_c[f];
      f_deliver_flat_o[f]                  = deliver_c[f];
    end
  end
  assign f_msi_set_en_o   = msi_set_en_c;
  assign f_msi_set_file_o = msi_set_file_c;
  assign f_msi_set_id_o   = msi_set_id_c;
  assign f_claim_en_o     = claim_en_c;
  assign f_claim_file_o   = claim_file_c;
  assign f_claim_id_o     = claim_id_c;
  assign f_csr_is_eip_o   = csr_is_eip_c;
`endif

endmodule : mosaic_imsic

`default_nettype wire
`endif // MOSAIC_IMSIC_SV_
