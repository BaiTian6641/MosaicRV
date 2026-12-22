// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w15_clint.sv -- Standard RISC-V CLINT / ACLINT Wishbone B4 Slave (`0x0200_0000`)
// for Lake Wingra v5.8 SoC (OpenSBI / Linux / RT-Linux `PREEMPT_RT` / FreeRTOS).
//
// Register Map (`0x0200_0000 .. 0x0200_FFFF`):
//   +0x0000 msip     (32b RW, hart 0): bit[0] = msip_o, bits[31:1] WARL 0.
//                                      Writes to +0x0004 (`sel[0]==0` or `adr[2]==1`)
//                                      strictly do NOT modify `msip`.
//   +0x4000 mtimecmp (64b RW, hart 0): Atomic 64-bit `sd`/`ld` AND split 32-bit
//                                      `sw`/`lw` at +0x4000 (lo) / +0x4004 (hi).
//                                      Reset = 64'hFFFF_FFFF_FFFF_FFFF.
//   +0xBFF8 mtime    (64b RW)        : Free-running monotonic +1/clk counter;
//                                      supports atomic 64-bit & split 32-bit R/W.
//                                      Reset = 64'd0.
//
// Guarantees:
//   * Registered `mtip_o` is updated from `(mtime_d >= mtimecmp_d)` on every
//     clock edge, so `mtip_o == (mtime_q >= mtimecmp_q)` holds unconditionally
//     on EVERY cycle (zero 1-cycle stale-IRQ window after writing `mtimecmp`!).
//   * Pure FF `wb_stall_o`, abort-safe on `!wb_cyc_i`, 1-cycle Wishbone B4 ACK.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod.
// Clean under Verilator `-Wall`, Slang `-Werror`, Yosys GW5A, and SymbiYosys.
// ============================================================================

`ifndef W15_CLINT_SV_
`define W15_CLINT_SV_

`default_nettype none

module w15_clint (
  input  logic        clk_i,
  input  logic        rst_i,

  // 64-Bit Wishbone B4 Slave (`0x0200_0000 .. 0x0200_FFFF`)
  input  logic        wb_cyc_i,
  input  logic        wb_stb_i,
  input  logic        wb_we_i,
  input  logic [15:0] wb_adr_i,
  input  logic [63:0] wb_dat_i,
  input  logic [7:0]  wb_sel_i,
  output logic        wb_stall_o,
  output logic        wb_ack_o,
  output logic        wb_err_o,
  output logic [63:0] wb_dat_o,

  // Hart 0 Timer & Software Interrupt Outputs + Live Wall-Clock Time
  output logic [63:0] mtime_o,
  output logic        mtip_o,
  output logic        msip_o
);

  localparam logic [12:0] WORD_MSIP     = 13'h0000; // 0x0000
  localparam logic [12:0] WORD_MTIMECMP = 13'h0800; // 0x4000
  localparam logic [12:0] WORD_MTIME    = 13'h17FF; // 0xBFF8

  logic [63:0] mtime_q;
  logic [63:0] mtimecmp_q;
  logic        msip_q;
  logic        mtip_q;

  logic        wb_ack_q;
  logic [63:0] wb_dat_q;

  assign wb_stall_o = wb_ack_q;
  assign wb_ack_o   = wb_ack_q && wb_cyc_i;
  assign wb_err_o   = 1'b0;
  assign wb_dat_o   = wb_dat_q;

  assign mtime_o    = mtime_q;
  assign mtip_o     = mtip_q;
  assign msip_o     = msip_q;

  wire req_fire_c = wb_cyc_i && wb_stb_i && !wb_stall_o;

  // Support both naturally-positioned 64-bit lanes (`sel=8'hF0, dat[63:32]`)
  // and unshifted narrow 32-bit upper-word writes (`adr[2]=1, sel=8'h0F, dat[31:0]`).
  // Whenever `wb_adr_i[2] == 1'b1`, strictly mask lower 4 byte lanes `eff_sel_c[3:0] = 4'h0`
  // so writes to +0x0004 can NEVER modify `msip` at +0x0000 regardless of `wb_sel_i`!
  wire        narrow_hi_shift_c = wb_adr_i[2] && (wb_sel_i[7:4] == 4'h0) && (wb_sel_i[3:0] != 4'h0);
  wire [7:0]  eff_sel_c         = wb_adr_i[2]
      ? ((wb_sel_i[7:4] != 4'h0) ? {wb_sel_i[7:4], 4'h0} : {wb_sel_i[3:0], 4'h0})
      : wb_sel_i;
  wire [63:0] eff_dat_c         = narrow_hi_shift_c ? {wb_dat_i[31:0], 32'd0} : wb_dat_i;
  wire [12:0] dword_idx_c       = wb_adr_i[15:3];

  logic [63:0] mtime_d;
  logic [63:0] mtimecmp_d;
  logic        msip_d;

  always_comb begin : comb_clint_next
    mtime_d    = mtime_q + 64'd1;
    mtimecmp_d = mtimecmp_q;
    msip_d     = msip_q;

    if (req_fire_c && wb_we_i) begin
      if (dword_idx_c == WORD_MSIP) begin
        // Strictly update hart 0 msip ONLY when byte 0 of 0x0200_0000 is targeted!
        if (eff_sel_c[0]) begin
          msip_d = eff_dat_c[0];
        end
      end else if (dword_idx_c == WORD_MTIMECMP) begin
        for (int b = 0; b < 8; b++) begin
          if (eff_sel_c[b]) mtimecmp_d[b*8 +: 8] = eff_dat_c[b*8 +: 8];
        end
      end else if (dword_idx_c == WORD_MTIME) begin
        for (int b = 0; b < 8; b++) begin
          if (eff_sel_c[b]) mtime_d[b*8 +: 8] = eff_dat_c[b*8 +: 8];
        end
      end
    end
  end

  logic [63:0] rd_val_c;
  always_comb begin : comb_clint_rd
    case (dword_idx_c)
      WORD_MSIP:     rd_val_c = {63'd0, msip_q};
      WORD_MTIMECMP: rd_val_c = mtimecmp_q;
      WORD_MTIME:    rd_val_c = mtime_q;
      default:       rd_val_c = 64'd0;
    endcase
  end

  always_ff @(posedge clk_i) begin : ff_clint
    if (rst_i) begin
      mtime_q    <= 64'd0;
      mtimecmp_q <= 64'hFFFF_FFFF_FFFF_FFFF;
      msip_q     <= 1'b0;
      mtip_q     <= 1'b0;
      wb_ack_q   <= 1'b0;
      wb_dat_q   <= 64'd0;
    end else begin
      mtime_q    <= mtime_d;
      mtimecmp_q <= mtimecmp_d;
      msip_q     <= msip_d;
      mtip_q     <= (mtime_d >= mtimecmp_d);

      wb_ack_q   <= 1'b0;
      if (wb_cyc_i && req_fire_c) begin
        wb_ack_q <= 1'b1;
        wb_dat_q <= wb_we_i ? 64'd0 : rd_val_c;
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_clint = &{1'b0, wb_adr_i[1:0]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : w15_clint

`default_nettype wire
`endif // W15_CLINT_SV_
