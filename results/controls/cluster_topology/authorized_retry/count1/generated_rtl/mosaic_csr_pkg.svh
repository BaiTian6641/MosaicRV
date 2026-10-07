// GENERATED FILE - do not edit.
// Produced by tools/gen_manifest.py --profile p0 from the profile's CSR tables.
//
// One address, one reset value and one write mask per CSR, decoded from the
// implementation tables that tools/check_profile.py validates. The CSR file
// names these constants and carries no second copy of any of them.
//
//   MOSAIC_CSR_WMASK_<NAME>        bits software may change (writable_fields)
//   MOSAIC_CSR_WRITE_LEGAL_<NAME>  whether a write to the register is legal
//                                  at all (access mode != ro)
//   MOSAIC_CSR_MODES_<NAME>        modes the table declares it accessible from,
//                                  bit i = privilege level i
//   MOSAIC_CSR_MINPRIV_R/W_<NAME>  the minimum privilege a read/write needs,
//                                  decoded from the register's own address
//
// Bits in a WARL/WPRI register that are neither listed as writable nor as
// write-preserve-zero are reset-only: they read back their reset value.

`ifndef MOSAIC_CSR_PKG_SV_
`define MOSAIC_CSR_PKG_SV_

// Which privilege modes this profile implements. Both the flags and the
// MOSAIC_CSR_HAS_S/HAS_U/H localparams below come from the same list, so the
// RTL cannot be built for a profile whose registers it names.
`define MOSAIC_CSR_HAS_HPM

package mosaic_csr_pkg;

  // This package is compiled into every file that includes it, and a warning is
  // a failure in this project. The CSR file names only the constants its own
  // roles need and the testbench table uses the rest, so both the unused-
  // parameter and unused-signal checks are silenced here rather than at each
  // include site.
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off UNUSEDSIGNAL */

  localparam int unsigned MOSAIC_CSR_COUNT = 53;

  // Privilege levels, and which of them this profile implements. The RTL reads
  // "is there a mode below M" from here rather than naming a profile.
  localparam logic [1:0] MOSAIC_PRIV_U = 2'd0;
  localparam logic [1:0] MOSAIC_PRIV_S = 2'd1;
  // The hypervisor level H sits between S and M in the CSR privilege
  // ordering (src/priv-csrs.tex L36-L37): HS-mode is more privileged than
  // VS-mode, and csr[9:8] = 2 is the lowest level that may access the H and
  // VS CSRs. The CSR file elevates the nominal S mode to this level when H
  // is implemented, which is how HS-mode reaches the H CSRs.
  localparam logic [1:0] MOSAIC_PRIV_H = 2'd2;
  localparam logic [1:0] MOSAIC_PRIV_M = 2'd3;
  localparam logic MOSAIC_CSR_HAS_S = 1'b0;
  localparam logic MOSAIC_CSR_HAS_U = 1'b0;
  localparam logic MOSAIC_CSR_HAS_H = 1'b0;
  localparam logic [1:0] MOSAIC_PRIV_LEAST = 2'd3;

  // The Zihpm counter shadows this profile implements, as one range: the ISA
  // fixes them at 0xC03..0xC1F, and a profile that implements no HPM counter
  // implements every one of them as read-only zero. This range is what the
  // CSR file decodes and what its counter gate gates; the per-register
  // constants below name the same addresses for the testbench.
  localparam logic [11:0] MOSAIC_CSR_HPM_FIRST = 12'hc03;
  localparam logic [11:0] MOSAIC_CSR_HPM_LAST  = 12'hc1f;

  // ---------------------------------------------------------------- fflags
  // 0x001, 32-bit, access rwr, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_FFLAGS      = 12'h001;
  localparam logic [63:0] MOSAIC_CSR_RESET_FFLAGS     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_FFLAGS     = 64'h000000000000001f;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_FFLAGS = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_FFLAGS  = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_FFLAGS = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_FFLAGS = 2'd0;

  // ---------------------------------------------------------------- frm
  // 0x002, 32-bit, access rwr, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_FRM         = 12'h002;
  localparam logic [63:0] MOSAIC_CSR_RESET_FRM        = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_FRM        = 64'h0000000000000007;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_FRM = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_FRM     = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_FRM   = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_FRM   = 2'd0;

  // ---------------------------------------------------------------- fcsr
  // 0x003, 32-bit, access rwr, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_FCSR        = 12'h003;
  localparam logic [63:0] MOSAIC_CSR_RESET_FCSR       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_FCSR       = 64'h00000000000000ff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_FCSR = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_FCSR    = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_FCSR  = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_FCSR  = 2'd0;

  // ---------------------------------------------------------------- mstatus
  // 0x300, 64-bit, access rwr, warl, reset 0x1800, modes M
  // mstatus: the table declares bits 0x7E1900 writable, but profile p0 has no
  // less-privileged mode for them to name, so every bit is WARL whose
  // only legal value is 0; writes are accepted and canonicalise to 0.
  localparam logic [11:0] MOSAIC_CSR_ADDR_MSTATUS     = 12'h300;
  localparam logic [63:0] MOSAIC_CSR_RESET_MSTATUS    = 64'h0000000000001800;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MSTATUS    = 64'h00000000000066aa;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MSTATUS = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MSTATUS = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MSTATUS = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MSTATUS = 2'd3;

  // ---------------------------------------------------------------- misa
  // 0x301, 64-bit, access rwr, warl, reset 0x8000000000001100, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MISA        = 12'h301;
  localparam logic [63:0] MOSAIC_CSR_RESET_MISA       = 64'h8000000000001100;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MISA       = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MISA = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MISA    = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MISA  = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MISA  = 2'd3;

  // ---------------------------------------------------------------- medeleg
  // 0x302, 64-bit, access rw, warl, reset 0x0, modes M
  // medeleg: the table declares bits 0x3FF writable, but profile p0 has no
  // less-privileged mode for them to name, so every bit is WARL whose
  // only legal value is 0; writes are accepted and canonicalise to 0.
  localparam logic [11:0] MOSAIC_CSR_ADDR_MEDELEG     = 12'h302;
  localparam logic [63:0] MOSAIC_CSR_RESET_MEDELEG    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MEDELEG    = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MEDELEG = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MEDELEG = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MEDELEG = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MEDELEG = 2'd3;

  // ---------------------------------------------------------------- mideleg
  // 0x303, 64-bit, access rw, warl, reset 0x0, modes M
  // mideleg: the table declares bits 0x2 writable, but profile p0 has no
  // less-privileged mode for them to name, so every bit is WARL whose
  // only legal value is 0; writes are accepted and canonicalise to 0.
  localparam logic [11:0] MOSAIC_CSR_ADDR_MIDELEG     = 12'h303;
  localparam logic [63:0] MOSAIC_CSR_RESET_MIDELEG    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MIDELEG    = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MIDELEG = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MIDELEG = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MIDELEG = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MIDELEG = 2'd3;

  // ---------------------------------------------------------------- mie
  // 0x304, 64-bit, access rwr, warl_wpri, reset 0x0, modes M
  // mie: the table declares bits 0x2 writable, but profile p0 has no
  // less-privileged mode for them to name, so every bit is WARL whose
  // only legal value is 0; writes are accepted and canonicalise to 0.
  localparam logic [11:0] MOSAIC_CSR_ADDR_MIE         = 12'h304;
  localparam logic [63:0] MOSAIC_CSR_RESET_MIE        = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MIE        = 64'h0000000000000088;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MIE = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MIE     = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MIE   = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MIE   = 2'd3;

  // ---------------------------------------------------------------- mtvec
  // 0x305, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MTVEC       = 12'h305;
  localparam logic [63:0] MOSAIC_CSR_RESET_MTVEC      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MTVEC      = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MTVEC = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MTVEC   = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MTVEC = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MTVEC = 2'd3;

  // ---------------------------------------------------------------- mcounteren
  // 0x306, 32-bit, access rwr, warl, reset 0x0, modes M
  // mcounteren: the table declares bits 0xFFFFFFFF writable, but profile p0 has no
  // less-privileged mode for them to name, so every bit is WARL whose
  // only legal value is 0; writes are accepted and canonicalise to 0.
  localparam logic [11:0] MOSAIC_CSR_ADDR_MCOUNTEREN  = 12'h306;
  localparam logic [63:0] MOSAIC_CSR_RESET_MCOUNTEREN = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MCOUNTEREN = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MCOUNTEREN = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MCOUNTEREN = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MCOUNTEREN = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MCOUNTEREN = 2'd3;

  // ---------------------------------------------------------------- mscratch
  // 0x340, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MSCRATCH    = 12'h340;
  localparam logic [63:0] MOSAIC_CSR_RESET_MSCRATCH   = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MSCRATCH   = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MSCRATCH = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MSCRATCH = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MSCRATCH = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MSCRATCH = 2'd3;

  // ---------------------------------------------------------------- mepc
  // 0x341, 64-bit, access rwr, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MEPC        = 12'h341;
  localparam logic [63:0] MOSAIC_CSR_RESET_MEPC       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MEPC       = 64'hfffffffffffffffc;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MEPC = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MEPC    = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MEPC  = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MEPC  = 2'd3;

  // ---------------------------------------------------------------- mcause
  // 0x342, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MCAUSE      = 12'h342;
  localparam logic [63:0] MOSAIC_CSR_RESET_MCAUSE     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MCAUSE     = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MCAUSE = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MCAUSE  = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MCAUSE = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MCAUSE = 2'd3;

  // ---------------------------------------------------------------- mtval
  // 0x343, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MTVAL       = 12'h343;
  localparam logic [63:0] MOSAIC_CSR_RESET_MTVAL      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MTVAL      = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MTVAL = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MTVAL   = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MTVAL = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MTVAL = 2'd3;

  // ---------------------------------------------------------------- mip
  // 0x344, 64-bit, access rwr, warl_wpri, reset 0x0, modes M
  // mip: the table declares bits 0x2 writable, but profile p0 has no
  // less-privileged mode for them to name, so every bit is WARL whose
  // only legal value is 0; writes are accepted and canonicalise to 0.
  localparam logic [11:0] MOSAIC_CSR_ADDR_MIP         = 12'h344;
  localparam logic [63:0] MOSAIC_CSR_RESET_MIP        = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MIP        = 64'h0000000000000088;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MIP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MIP     = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MIP   = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MIP   = 2'd3;

  // ---------------------------------------------------------------- mcycle
  // 0xB00, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MCYCLE      = 12'hb00;
  localparam logic [63:0] MOSAIC_CSR_RESET_MCYCLE     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MCYCLE     = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MCYCLE = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MCYCLE  = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MCYCLE = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MCYCLE = 2'd3;

  // ---------------------------------------------------------------- minstret
  // 0xB02, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MINSTRET    = 12'hb02;
  localparam logic [63:0] MOSAIC_CSR_RESET_MINSTRET   = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MINSTRET   = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MINSTRET = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MINSTRET = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MINSTRET = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MINSTRET = 2'd3;

  // ---------------------------------------------------------------- cycle
  // 0xC00, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_CYCLE       = 12'hc00;
  localparam logic [63:0] MOSAIC_CSR_RESET_CYCLE      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_CYCLE      = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_CYCLE = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_CYCLE   = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_CYCLE = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_CYCLE = 2'd3;

  // ---------------------------------------------------------------- time
  // 0xC01, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_TIME        = 12'hc01;
  localparam logic [63:0] MOSAIC_CSR_RESET_TIME       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_TIME       = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_TIME = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_TIME    = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_TIME  = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_TIME  = 2'd3;

  // ---------------------------------------------------------------- instret
  // 0xC02, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_INSTRET     = 12'hc02;
  localparam logic [63:0] MOSAIC_CSR_RESET_INSTRET    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_INSTRET    = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_INSTRET = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_INSTRET = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_INSTRET = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_INSTRET = 2'd3;

  // ---------------------------------------------------------------- hpmcounter3
  // 0xC03, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER3 = 12'hc03;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER3 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER3 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER3 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER3 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER3 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER3 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter4
  // 0xC04, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER4 = 12'hc04;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER4 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER4 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER4 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER4 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER4 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER4 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter5
  // 0xC05, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER5 = 12'hc05;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER5 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER5 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER5 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER5 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER5 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER5 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter6
  // 0xC06, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER6 = 12'hc06;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER6 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER6 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER6 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER6 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER6 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER6 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter7
  // 0xC07, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER7 = 12'hc07;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER7 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER7 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER7 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER7 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER7 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER7 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter8
  // 0xC08, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER8 = 12'hc08;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER8 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER8 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER8 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER8 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER8 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER8 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter9
  // 0xC09, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER9 = 12'hc09;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER9 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER9 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER9 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER9 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER9 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER9 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter10
  // 0xC0A, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER10 = 12'hc0a;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER10 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER10 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER10 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER10 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER10 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER10 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter11
  // 0xC0B, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER11 = 12'hc0b;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER11 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER11 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER11 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER11 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER11 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER11 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter12
  // 0xC0C, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER12 = 12'hc0c;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER12 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER12 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER12 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER12 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER12 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER12 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter13
  // 0xC0D, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER13 = 12'hc0d;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER13 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER13 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER13 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER13 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER13 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER13 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter14
  // 0xC0E, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER14 = 12'hc0e;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER14 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER14 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER14 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER14 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER14 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER14 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter15
  // 0xC0F, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER15 = 12'hc0f;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER15 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER15 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER15 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER15 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER15 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER15 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter16
  // 0xC10, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER16 = 12'hc10;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER16 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER16 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER16 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER16 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER16 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER16 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter17
  // 0xC11, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER17 = 12'hc11;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER17 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER17 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER17 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER17 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER17 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER17 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter18
  // 0xC12, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER18 = 12'hc12;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER18 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER18 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER18 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER18 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER18 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER18 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter19
  // 0xC13, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER19 = 12'hc13;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER19 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER19 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER19 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER19 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER19 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER19 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter20
  // 0xC14, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER20 = 12'hc14;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER20 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER20 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER20 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER20 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER20 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER20 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter21
  // 0xC15, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER21 = 12'hc15;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER21 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER21 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER21 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER21 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER21 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER21 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter22
  // 0xC16, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER22 = 12'hc16;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER22 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER22 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER22 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER22 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER22 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER22 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter23
  // 0xC17, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER23 = 12'hc17;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER23 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER23 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER23 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER23 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER23 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER23 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter24
  // 0xC18, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER24 = 12'hc18;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER24 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER24 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER24 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER24 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER24 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER24 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter25
  // 0xC19, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER25 = 12'hc19;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER25 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER25 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER25 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER25 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER25 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER25 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter26
  // 0xC1A, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER26 = 12'hc1a;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER26 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER26 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER26 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER26 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER26 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER26 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter27
  // 0xC1B, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER27 = 12'hc1b;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER27 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER27 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER27 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER27 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER27 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER27 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter28
  // 0xC1C, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER28 = 12'hc1c;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER28 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER28 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER28 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER28 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER28 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER28 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter29
  // 0xC1D, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER29 = 12'hc1d;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER29 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER29 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER29 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER29 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER29 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER29 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter30
  // 0xC1E, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER30 = 12'hc1e;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER30 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER30 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER30 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER30 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER30 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER30 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter31
  // 0xC1F, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER31 = 12'hc1f;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER31 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER31 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER31 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER31 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER31 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER31 = 2'd3;

  // ---------------------------------------------------------------- mvendorid
  // 0xF11, 32-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MVENDORID   = 12'hf11;
  localparam logic [63:0] MOSAIC_CSR_RESET_MVENDORID  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MVENDORID  = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MVENDORID = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MVENDORID = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MVENDORID = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MVENDORID = 2'd3;

  // ---------------------------------------------------------------- marchid
  // 0xF12, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MARCHID     = 12'hf12;
  localparam logic [63:0] MOSAIC_CSR_RESET_MARCHID    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MARCHID    = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MARCHID = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MARCHID = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MARCHID = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MARCHID = 2'd3;

  // ---------------------------------------------------------------- mimpid
  // 0xF13, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MIMPID      = 12'hf13;
  localparam logic [63:0] MOSAIC_CSR_RESET_MIMPID     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MIMPID     = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MIMPID = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MIMPID  = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MIMPID = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MIMPID = 2'd3;

  // ---------------------------------------------------------------- mhartid
  // 0xF14, 64-bit, access ro, fixed, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHARTID     = 12'hf14;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHARTID    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHARTID    = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHARTID = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHARTID = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHARTID = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHARTID = 2'd3;

  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDPARAM */

endpackage : mosaic_csr_pkg

`endif  // MOSAIC_CSR_PKG_SV_
