// GENERATED FILE - do not edit.
// Produced by tools/gen_manifest.py --profile p3 from the profile's CSR tables.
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
`define MOSAIC_CSR_HAS_S
`define MOSAIC_CSR_HAS_U
`define MOSAIC_CSR_HAS_H
`define MOSAIC_CSR_HAS_STATEEN
`define MOSAIC_CSR_HAS_HPM
`define MOSAIC_CSR_HAS_STIMECMP
`define MOSAIC_CSR_HAS_SSCOFPMF

package mosaic_csr_pkg;

  // This package is compiled into every file that includes it, and a warning is
  // a failure in this project. The CSR file names only the constants its own
  // roles need and the testbench table uses the rest, so both the unused-
  // parameter and unused-signal checks are silenced here rather than at each
  // include site.
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off UNUSEDSIGNAL */

  localparam int unsigned MOSAIC_CSR_COUNT = 122;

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
  localparam logic MOSAIC_CSR_HAS_S = 1'b1;
  localparam logic MOSAIC_CSR_HAS_U = 1'b1;
  localparam logic MOSAIC_CSR_HAS_H = 1'b1;
  localparam logic [1:0] MOSAIC_PRIV_LEAST = 2'd0;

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

  // ---------------------------------------------------------------- vstart
  // 0x008, 64-bit, access rwr, warl_wpri, reset 0x0, modes U
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSTART      = 12'h008;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSTART     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSTART     = 64'h000000000000007f;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSTART = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSTART  = 4'b0001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSTART = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSTART = 2'd0;

  // ---------------------------------------------------------------- vxsat
  // 0x009, 64-bit, access rwr, warl_wpri, reset 0x0, modes U
  localparam logic [11:0] MOSAIC_CSR_ADDR_VXSAT       = 12'h009;
  localparam logic [63:0] MOSAIC_CSR_RESET_VXSAT      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VXSAT      = 64'h0000000000000001;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VXSAT = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VXSAT   = 4'b0001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VXSAT = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VXSAT = 2'd0;

  // ---------------------------------------------------------------- vxrm
  // 0x00A, 64-bit, access rwr, warl_wpri, reset 0x0, modes U
  localparam logic [11:0] MOSAIC_CSR_ADDR_VXRM        = 12'h00a;
  localparam logic [63:0] MOSAIC_CSR_RESET_VXRM       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VXRM       = 64'h0000000000000003;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VXRM = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VXRM    = 4'b0001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VXRM  = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VXRM  = 2'd0;

  // ---------------------------------------------------------------- vcsr
  // 0x00F, 64-bit, access rwr, warl_wpri, reset 0x0, modes U
  localparam logic [11:0] MOSAIC_CSR_ADDR_VCSR        = 12'h00f;
  localparam logic [63:0] MOSAIC_CSR_RESET_VCSR       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VCSR       = 64'h0000000000000007;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VCSR = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VCSR    = 4'b0001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VCSR  = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VCSR  = 2'd0;

  // ---------------------------------------------------------------- sstatus
  // 0x100, 64-bit, access rwr, warl_wpri, reset 0x200000000, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SSTATUS     = 12'h100;
  localparam logic [63:0] MOSAIC_CSR_RESET_SSTATUS    = 64'h0000000200000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SSTATUS    = 64'h00000000000c6722;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SSTATUS = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SSTATUS = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SSTATUS = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SSTATUS = 2'd1;

  // ---------------------------------------------------------------- sie
  // 0x104, 64-bit, access rwr, warl_wpri, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SIE         = 12'h104;
  localparam logic [63:0] MOSAIC_CSR_RESET_SIE        = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SIE        = 64'h0000000000002222;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SIE = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SIE     = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SIE   = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SIE   = 2'd1;

  // ---------------------------------------------------------------- stvec
  // 0x105, 64-bit, access rw, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_STVEC       = 12'h105;
  localparam logic [63:0] MOSAIC_CSR_RESET_STVEC      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_STVEC      = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_STVEC = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_STVEC   = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_STVEC = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_STVEC = 2'd1;

  // ---------------------------------------------------------------- scounteren
  // 0x106, 32-bit, access rwr, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SCOUNTEREN  = 12'h106;
  localparam logic [63:0] MOSAIC_CSR_RESET_SCOUNTEREN = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SCOUNTEREN = 64'h00000000ffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SCOUNTEREN = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SCOUNTEREN = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SCOUNTEREN = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SCOUNTEREN = 2'd1;

  // ---------------------------------------------------------------- senvcfg
  // 0x10A, 64-bit, access rwr, warl_wpri, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SENVCFG     = 12'h10a;
  localparam logic [63:0] MOSAIC_CSR_RESET_SENVCFG    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SENVCFG    = 64'h00000003000000f1;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SENVCFG = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SENVCFG = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SENVCFG = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SENVCFG = 2'd1;

  // ---------------------------------------------------------------- sstateen0
  // 0x10C, 32-bit, access rwr, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SSTATEEN0   = 12'h10c;
  localparam logic [63:0] MOSAIC_CSR_RESET_SSTATEEN0  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SSTATEEN0  = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SSTATEEN0 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SSTATEEN0 = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SSTATEEN0 = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SSTATEEN0 = 2'd1;

  // ---------------------------------------------------------------- sstateen1
  // 0x10D, 32-bit, access rwr, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SSTATEEN1   = 12'h10d;
  localparam logic [63:0] MOSAIC_CSR_RESET_SSTATEEN1  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SSTATEEN1  = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SSTATEEN1 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SSTATEEN1 = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SSTATEEN1 = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SSTATEEN1 = 2'd1;

  // ---------------------------------------------------------------- sstateen2
  // 0x10E, 32-bit, access rwr, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SSTATEEN2   = 12'h10e;
  localparam logic [63:0] MOSAIC_CSR_RESET_SSTATEEN2  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SSTATEEN2  = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SSTATEEN2 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SSTATEEN2 = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SSTATEEN2 = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SSTATEEN2 = 2'd1;

  // ---------------------------------------------------------------- sstateen3
  // 0x10F, 32-bit, access rwr, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SSTATEEN3   = 12'h10f;
  localparam logic [63:0] MOSAIC_CSR_RESET_SSTATEEN3  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SSTATEEN3  = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SSTATEEN3 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SSTATEEN3 = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SSTATEEN3 = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SSTATEEN3 = 2'd1;

  // ---------------------------------------------------------------- sscratch
  // 0x140, 64-bit, access rw, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SSCRATCH    = 12'h140;
  localparam logic [63:0] MOSAIC_CSR_RESET_SSCRATCH   = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SSCRATCH   = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SSCRATCH = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SSCRATCH = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SSCRATCH = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SSCRATCH = 2'd1;

  // ---------------------------------------------------------------- sepc
  // 0x141, 64-bit, access rwr, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SEPC        = 12'h141;
  localparam logic [63:0] MOSAIC_CSR_RESET_SEPC       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SEPC       = 64'hfffffffffffffffe;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SEPC = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SEPC    = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SEPC  = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SEPC  = 2'd1;

  // ---------------------------------------------------------------- scause
  // 0x142, 64-bit, access rw, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SCAUSE      = 12'h142;
  localparam logic [63:0] MOSAIC_CSR_RESET_SCAUSE     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SCAUSE     = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SCAUSE = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SCAUSE  = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SCAUSE = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SCAUSE = 2'd1;

  // ---------------------------------------------------------------- stval
  // 0x143, 64-bit, access rw, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_STVAL       = 12'h143;
  localparam logic [63:0] MOSAIC_CSR_RESET_STVAL      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_STVAL      = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_STVAL = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_STVAL   = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_STVAL = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_STVAL = 2'd1;

  // ---------------------------------------------------------------- sip
  // 0x144, 64-bit, access rwr, warl_wpri, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SIP         = 12'h144;
  localparam logic [63:0] MOSAIC_CSR_RESET_SIP        = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SIP        = 64'h0000000000002002;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SIP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SIP     = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SIP   = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SIP   = 2'd1;

  // ---------------------------------------------------------------- stimecmp
  // 0x14D, 64-bit, access rw, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_STIMECMP    = 12'h14d;
  localparam logic [63:0] MOSAIC_CSR_RESET_STIMECMP   = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_STIMECMP   = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_STIMECMP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_STIMECMP = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_STIMECMP = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_STIMECMP = 2'd1;

  // ---------------------------------------------------------------- satp
  // 0x180, 64-bit, access rwr, warl, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SATP        = 12'h180;
  localparam logic [63:0] MOSAIC_CSR_RESET_SATP       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SATP       = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SATP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SATP    = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SATP  = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SATP  = 2'd1;

  // ---------------------------------------------------------------- vsstatus
  // 0x200, 64-bit, access rwr, warl_wpri, reset 0x200000000, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSSTATUS    = 12'h200;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSSTATUS   = 64'h0000000200000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSSTATUS   = 64'h00000000000c6722;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSSTATUS = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSSTATUS = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSSTATUS = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSSTATUS = 2'd2;

  // ---------------------------------------------------------------- vsie
  // 0x204, 64-bit, access rwr, warl_wpri, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSIE        = 12'h204;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSIE       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSIE       = 64'h0000000000000022;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSIE = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSIE    = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSIE  = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSIE  = 2'd2;

  // ---------------------------------------------------------------- vstvec
  // 0x205, 64-bit, access rw, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSTVEC      = 12'h205;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSTVEC     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSTVEC     = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSTVEC = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSTVEC  = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSTVEC = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSTVEC = 2'd2;

  // ---------------------------------------------------------------- vsscratch
  // 0x240, 64-bit, access rw, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSSCRATCH   = 12'h240;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSSCRATCH  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSSCRATCH  = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSSCRATCH = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSSCRATCH = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSSCRATCH = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSSCRATCH = 2'd2;

  // ---------------------------------------------------------------- vsepc
  // 0x241, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSEPC       = 12'h241;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSEPC      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSEPC      = 64'hfffffffffffffffe;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSEPC = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSEPC   = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSEPC = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSEPC = 2'd2;

  // ---------------------------------------------------------------- vscause
  // 0x242, 64-bit, access rw, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSCAUSE     = 12'h242;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSCAUSE    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSCAUSE    = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSCAUSE = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSCAUSE = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSCAUSE = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSCAUSE = 2'd2;

  // ---------------------------------------------------------------- vstval
  // 0x243, 64-bit, access rw, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSTVAL      = 12'h243;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSTVAL     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSTVAL     = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSTVAL = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSTVAL  = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSTVAL = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSTVAL = 2'd2;

  // ---------------------------------------------------------------- vsip
  // 0x244, 64-bit, access rwr, warl_wpri, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSIP        = 12'h244;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSIP       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSIP       = 64'h0000000000000002;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSIP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSIP    = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSIP  = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSIP  = 2'd2;

  // ---------------------------------------------------------------- vstimecmp
  // 0x24D, 64-bit, access rw, warl, reset 0xFFFFFFFFFFFFFFFF, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSTIMECMP   = 12'h24d;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSTIMECMP  = 64'hffffffffffffffff;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSTIMECMP  = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSTIMECMP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSTIMECMP = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSTIMECMP = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSTIMECMP = 2'd2;

  // ---------------------------------------------------------------- vsatp
  // 0x280, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_VSATP       = 12'h280;
  localparam logic [63:0] MOSAIC_CSR_RESET_VSATP      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VSATP      = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VSATP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VSATP   = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VSATP = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VSATP = 2'd2;

  // ---------------------------------------------------------------- mstatus
  // 0x300, 64-bit, access rwr, warl, reset 0x1800, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MSTATUS     = 12'h300;
  localparam logic [63:0] MOSAIC_CSR_RESET_MSTATUS    = 64'h0000000000001800;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MSTATUS    = 64'h000000c0007e7faa;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MSTATUS = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MSTATUS = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MSTATUS = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MSTATUS = 2'd3;

  // ---------------------------------------------------------------- misa
  // 0x301, 64-bit, access rwr, warl, reset 0x800000000020112D, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MISA        = 12'h301;
  localparam logic [63:0] MOSAIC_CSR_RESET_MISA       = 64'h800000000020112d;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MISA       = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MISA = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MISA    = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MISA  = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MISA  = 2'd3;

  // ---------------------------------------------------------------- medeleg
  // 0x302, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MEDELEG     = 12'h302;
  localparam logic [63:0] MOSAIC_CSR_RESET_MEDELEG    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MEDELEG    = 64'h0000000000f0b7ff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MEDELEG = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MEDELEG = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MEDELEG = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MEDELEG = 2'd3;

  // ---------------------------------------------------------------- mideleg
  // 0x303, 64-bit, access rw, warl, reset 0x444, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MIDELEG     = 12'h303;
  localparam logic [63:0] MOSAIC_CSR_RESET_MIDELEG    = 64'h0000000000000444;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MIDELEG    = 64'h0000000000000222;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MIDELEG = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MIDELEG = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MIDELEG = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MIDELEG = 2'd3;

  // ---------------------------------------------------------------- mie
  // 0x304, 64-bit, access rwr, warl_wpri, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MIE         = 12'h304;
  localparam logic [63:0] MOSAIC_CSR_RESET_MIE        = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MIE        = 64'h0000000000002aaa;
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
  localparam logic [11:0] MOSAIC_CSR_ADDR_MCOUNTEREN  = 12'h306;
  localparam logic [63:0] MOSAIC_CSR_RESET_MCOUNTEREN = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MCOUNTEREN = 64'h00000000ffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MCOUNTEREN = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MCOUNTEREN = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MCOUNTEREN = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MCOUNTEREN = 2'd3;

  // ---------------------------------------------------------------- menvcfg
  // 0x30A, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MENVCFG     = 12'h30a;
  localparam logic [63:0] MOSAIC_CSR_RESET_MENVCFG    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MENVCFG    = 64'hc0000003000000f1;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MENVCFG = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MENVCFG = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MENVCFG = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MENVCFG = 2'd3;

  // ---------------------------------------------------------------- mstateen0
  // 0x30C, 64-bit, access rwr, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MSTATEEN0   = 12'h30c;
  localparam logic [63:0] MOSAIC_CSR_RESET_MSTATEEN0  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MSTATEEN0  = 64'hc000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MSTATEEN0 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MSTATEEN0 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MSTATEEN0 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MSTATEEN0 = 2'd3;

  // ---------------------------------------------------------------- mstateen1
  // 0x30D, 64-bit, access rwr, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MSTATEEN1   = 12'h30d;
  localparam logic [63:0] MOSAIC_CSR_RESET_MSTATEEN1  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MSTATEEN1  = 64'h8000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MSTATEEN1 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MSTATEEN1 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MSTATEEN1 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MSTATEEN1 = 2'd3;

  // ---------------------------------------------------------------- mstateen2
  // 0x30E, 64-bit, access rwr, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MSTATEEN2   = 12'h30e;
  localparam logic [63:0] MOSAIC_CSR_RESET_MSTATEEN2  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MSTATEEN2  = 64'h8000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MSTATEEN2 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MSTATEEN2 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MSTATEEN2 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MSTATEEN2 = 2'd3;

  // ---------------------------------------------------------------- mstateen3
  // 0x30F, 64-bit, access rwr, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MSTATEEN3   = 12'h30f;
  localparam logic [63:0] MOSAIC_CSR_RESET_MSTATEEN3  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MSTATEEN3  = 64'h8000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MSTATEEN3 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MSTATEEN3 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MSTATEEN3 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MSTATEEN3 = 2'd3;

  // ---------------------------------------------------------------- mhpmevent3
  // 0x323, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMEVENT3  = 12'h323;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMEVENT3 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMEVENT3 = 64'hf000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT3 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMEVENT3 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMEVENT3 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMEVENT3 = 2'd3;

  // ---------------------------------------------------------------- mhpmevent4
  // 0x324, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMEVENT4  = 12'h324;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMEVENT4 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMEVENT4 = 64'hf000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT4 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMEVENT4 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMEVENT4 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMEVENT4 = 2'd3;

  // ---------------------------------------------------------------- mhpmevent5
  // 0x325, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMEVENT5  = 12'h325;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMEVENT5 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMEVENT5 = 64'hf000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT5 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMEVENT5 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMEVENT5 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMEVENT5 = 2'd3;

  // ---------------------------------------------------------------- mhpmevent6
  // 0x326, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMEVENT6  = 12'h326;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMEVENT6 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMEVENT6 = 64'hf000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT6 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMEVENT6 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMEVENT6 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMEVENT6 = 2'd3;

  // ---------------------------------------------------------------- mhpmevent7
  // 0x327, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMEVENT7  = 12'h327;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMEVENT7 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMEVENT7 = 64'hf000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT7 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMEVENT7 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMEVENT7 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMEVENT7 = 2'd3;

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
  localparam logic [63:0] MOSAIC_CSR_WMASK_MEPC       = 64'hfffffffffffffffe;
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
  localparam logic [11:0] MOSAIC_CSR_ADDR_MIP         = 12'h344;
  localparam logic [63:0] MOSAIC_CSR_RESET_MIP        = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MIP        = 64'h00000000000022aa;
  localparam logic [63:0] MOSAIC_CSR_RMASK_MIP        = 64'h0000000000002aaa;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MIP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MIP     = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MIP   = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MIP   = 2'd3;

  // ---------------------------------------------------------------- mtinst
  // 0x34A, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MTINST      = 12'h34a;
  localparam logic [63:0] MOSAIC_CSR_RESET_MTINST     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MTINST     = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MTINST = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MTINST  = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MTINST = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MTINST = 2'd3;

  // ---------------------------------------------------------------- mtval2
  // 0x34B, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MTVAL2      = 12'h34b;
  localparam logic [63:0] MOSAIC_CSR_RESET_MTVAL2     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MTVAL2     = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MTVAL2 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MTVAL2  = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MTVAL2 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MTVAL2 = 2'd3;

  // ---------------------------------------------------------------- hstatus
  // 0x600, 64-bit, access rwr, warl_wpri, reset 0x200000000, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HSTATUS     = 12'h600;
  localparam logic [63:0] MOSAIC_CSR_RESET_HSTATUS    = 64'h0000000200000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HSTATUS    = 64'h00030000007003c0;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HSTATUS = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HSTATUS = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HSTATUS = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HSTATUS = 2'd2;

  // ---------------------------------------------------------------- hedeleg
  // 0x602, 64-bit, access rw, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HEDELEG     = 12'h602;
  localparam logic [63:0] MOSAIC_CSR_RESET_HEDELEG    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HEDELEG    = 64'h000000000000b1fe;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HEDELEG = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HEDELEG = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HEDELEG = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HEDELEG = 2'd2;

  // ---------------------------------------------------------------- hideleg
  // 0x603, 64-bit, access rw, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HIDELEG     = 12'h603;
  localparam logic [63:0] MOSAIC_CSR_RESET_HIDELEG    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HIDELEG    = 64'h0000000000000444;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HIDELEG = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HIDELEG = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HIDELEG = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HIDELEG = 2'd2;

  // ---------------------------------------------------------------- hie
  // 0x604, 64-bit, access rwr, warl_wpri, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HIE         = 12'h604;
  localparam logic [63:0] MOSAIC_CSR_RESET_HIE        = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HIE        = 64'h0000000000000444;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HIE = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HIE     = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HIE   = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HIE   = 2'd2;

  // ---------------------------------------------------------------- htimedelta
  // 0x605, 64-bit, access rw, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HTIMEDELTA  = 12'h605;
  localparam logic [63:0] MOSAIC_CSR_RESET_HTIMEDELTA = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HTIMEDELTA = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HTIMEDELTA = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HTIMEDELTA = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HTIMEDELTA = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HTIMEDELTA = 2'd2;

  // ---------------------------------------------------------------- hcounteren
  // 0x606, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HCOUNTEREN  = 12'h606;
  localparam logic [63:0] MOSAIC_CSR_RESET_HCOUNTEREN = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HCOUNTEREN = 64'h00000000000000ff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HCOUNTEREN = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HCOUNTEREN = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HCOUNTEREN = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HCOUNTEREN = 2'd2;

  // ---------------------------------------------------------------- hgeie
  // 0x607, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HGEIE       = 12'h607;
  localparam logic [63:0] MOSAIC_CSR_RESET_HGEIE      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HGEIE      = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HGEIE = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HGEIE   = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HGEIE = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HGEIE = 2'd2;

  // ---------------------------------------------------------------- henvcfg
  // 0x60A, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HENVCFG     = 12'h60a;
  localparam logic [63:0] MOSAIC_CSR_RESET_HENVCFG    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HENVCFG    = 64'hc0000003000000f1;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HENVCFG = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HENVCFG = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HENVCFG = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HENVCFG = 2'd2;

  // ---------------------------------------------------------------- hstateen0
  // 0x60C, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HSTATEEN0   = 12'h60c;
  localparam logic [63:0] MOSAIC_CSR_RESET_HSTATEEN0  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HSTATEEN0  = 64'hc000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HSTATEEN0 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HSTATEEN0 = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HSTATEEN0 = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HSTATEEN0 = 2'd2;

  // ---------------------------------------------------------------- hstateen1
  // 0x60D, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HSTATEEN1   = 12'h60d;
  localparam logic [63:0] MOSAIC_CSR_RESET_HSTATEEN1  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HSTATEEN1  = 64'h8000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HSTATEEN1 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HSTATEEN1 = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HSTATEEN1 = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HSTATEEN1 = 2'd2;

  // ---------------------------------------------------------------- hstateen2
  // 0x60E, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HSTATEEN2   = 12'h60e;
  localparam logic [63:0] MOSAIC_CSR_RESET_HSTATEEN2  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HSTATEEN2  = 64'h8000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HSTATEEN2 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HSTATEEN2 = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HSTATEEN2 = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HSTATEEN2 = 2'd2;

  // ---------------------------------------------------------------- hstateen3
  // 0x60F, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HSTATEEN3   = 12'h60f;
  localparam logic [63:0] MOSAIC_CSR_RESET_HSTATEEN3  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HSTATEEN3  = 64'h8000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HSTATEEN3 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HSTATEEN3 = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HSTATEEN3 = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HSTATEEN3 = 2'd2;

  // ---------------------------------------------------------------- htval
  // 0x643, 64-bit, access rw, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HTVAL       = 12'h643;
  localparam logic [63:0] MOSAIC_CSR_RESET_HTVAL      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HTVAL      = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HTVAL = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HTVAL   = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HTVAL = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HTVAL = 2'd2;

  // ---------------------------------------------------------------- hip
  // 0x644, 64-bit, access rwr, warl_wpri, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HIP         = 12'h644;
  localparam logic [63:0] MOSAIC_CSR_RESET_HIP        = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HIP        = 64'h0000000000000004;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HIP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HIP     = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HIP   = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HIP   = 2'd2;

  // ---------------------------------------------------------------- hvip
  // 0x645, 64-bit, access rwr, warl_wpri, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HVIP        = 12'h645;
  localparam logic [63:0] MOSAIC_CSR_RESET_HVIP       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HVIP       = 64'h0000000000000444;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HVIP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HVIP    = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HVIP  = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HVIP  = 2'd2;

  // ---------------------------------------------------------------- htinst
  // 0x64A, 64-bit, access rw, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HTINST      = 12'h64a;
  localparam logic [63:0] MOSAIC_CSR_RESET_HTINST     = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HTINST     = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HTINST = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HTINST  = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HTINST = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HTINST = 2'd2;

  // ---------------------------------------------------------------- hgatp
  // 0x680, 64-bit, access rwr, warl, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HGATP       = 12'h680;
  localparam logic [63:0] MOSAIC_CSR_RESET_HGATP      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HGATP      = 64'hf0000ffffffffffc;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HGATP = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HGATP   = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HGATP = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HGATP = 2'd2;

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

  // ---------------------------------------------------------------- mhpmcounter3
  // 0xB03, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMCOUNTER3 = 12'hb03;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMCOUNTER3 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMCOUNTER3 = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER3 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMCOUNTER3 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMCOUNTER3 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMCOUNTER3 = 2'd3;

  // ---------------------------------------------------------------- mhpmcounter4
  // 0xB04, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMCOUNTER4 = 12'hb04;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMCOUNTER4 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMCOUNTER4 = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER4 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMCOUNTER4 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMCOUNTER4 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMCOUNTER4 = 2'd3;

  // ---------------------------------------------------------------- mhpmcounter5
  // 0xB05, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMCOUNTER5 = 12'hb05;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMCOUNTER5 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMCOUNTER5 = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER5 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMCOUNTER5 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMCOUNTER5 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMCOUNTER5 = 2'd3;

  // ---------------------------------------------------------------- mhpmcounter6
  // 0xB06, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMCOUNTER6 = 12'hb06;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMCOUNTER6 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMCOUNTER6 = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER6 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMCOUNTER6 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMCOUNTER6 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMCOUNTER6 = 2'd3;

  // ---------------------------------------------------------------- mhpmcounter7
  // 0xB07, 64-bit, access rw, warl, reset 0x0, modes M
  localparam logic [11:0] MOSAIC_CSR_ADDR_MHPMCOUNTER7 = 12'hb07;
  localparam logic [63:0] MOSAIC_CSR_RESET_MHPMCOUNTER7 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_MHPMCOUNTER7 = 64'hffffffffffffffff;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER7 = 1'b1;
  localparam logic [3:0]  MOSAIC_CSR_MODES_MHPMCOUNTER7 = 4'b1000;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_MHPMCOUNTER7 = 2'd3;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_MHPMCOUNTER7 = 2'd3;

  // ---------------------------------------------------------------- cycle
  // 0xC00, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_CYCLE       = 12'hc00;
  localparam logic [63:0] MOSAIC_CSR_RESET_CYCLE      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_CYCLE      = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_CYCLE = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_CYCLE   = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_CYCLE = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_CYCLE = 2'd3;

  // ---------------------------------------------------------------- time
  // 0xC01, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_TIME        = 12'hc01;
  localparam logic [63:0] MOSAIC_CSR_RESET_TIME       = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_TIME       = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_TIME = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_TIME    = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_TIME  = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_TIME  = 2'd3;

  // ---------------------------------------------------------------- instret
  // 0xC02, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_INSTRET     = 12'hc02;
  localparam logic [63:0] MOSAIC_CSR_RESET_INSTRET    = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_INSTRET    = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_INSTRET = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_INSTRET = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_INSTRET = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_INSTRET = 2'd3;

  // ---------------------------------------------------------------- hpmcounter3
  // 0xC03, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER3 = 12'hc03;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER3 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER3 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER3 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER3 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER3 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER3 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter4
  // 0xC04, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER4 = 12'hc04;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER4 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER4 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER4 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER4 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER4 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER4 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter5
  // 0xC05, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER5 = 12'hc05;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER5 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER5 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER5 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER5 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER5 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER5 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter6
  // 0xC06, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER6 = 12'hc06;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER6 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER6 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER6 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER6 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER6 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER6 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter7
  // 0xC07, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER7 = 12'hc07;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER7 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER7 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER7 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER7 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER7 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER7 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter8
  // 0xC08, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER8 = 12'hc08;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER8 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER8 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER8 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER8 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER8 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER8 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter9
  // 0xC09, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER9 = 12'hc09;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER9 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER9 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER9 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER9 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER9 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER9 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter10
  // 0xC0A, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER10 = 12'hc0a;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER10 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER10 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER10 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER10 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER10 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER10 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter11
  // 0xC0B, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER11 = 12'hc0b;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER11 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER11 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER11 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER11 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER11 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER11 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter12
  // 0xC0C, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER12 = 12'hc0c;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER12 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER12 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER12 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER12 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER12 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER12 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter13
  // 0xC0D, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER13 = 12'hc0d;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER13 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER13 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER13 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER13 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER13 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER13 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter14
  // 0xC0E, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER14 = 12'hc0e;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER14 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER14 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER14 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER14 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER14 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER14 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter15
  // 0xC0F, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER15 = 12'hc0f;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER15 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER15 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER15 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER15 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER15 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER15 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter16
  // 0xC10, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER16 = 12'hc10;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER16 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER16 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER16 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER16 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER16 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER16 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter17
  // 0xC11, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER17 = 12'hc11;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER17 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER17 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER17 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER17 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER17 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER17 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter18
  // 0xC12, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER18 = 12'hc12;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER18 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER18 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER18 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER18 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER18 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER18 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter19
  // 0xC13, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER19 = 12'hc13;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER19 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER19 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER19 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER19 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER19 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER19 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter20
  // 0xC14, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER20 = 12'hc14;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER20 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER20 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER20 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER20 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER20 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER20 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter21
  // 0xC15, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER21 = 12'hc15;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER21 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER21 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER21 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER21 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER21 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER21 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter22
  // 0xC16, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER22 = 12'hc16;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER22 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER22 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER22 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER22 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER22 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER22 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter23
  // 0xC17, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER23 = 12'hc17;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER23 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER23 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER23 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER23 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER23 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER23 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter24
  // 0xC18, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER24 = 12'hc18;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER24 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER24 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER24 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER24 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER24 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER24 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter25
  // 0xC19, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER25 = 12'hc19;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER25 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER25 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER25 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER25 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER25 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER25 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter26
  // 0xC1A, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER26 = 12'hc1a;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER26 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER26 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER26 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER26 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER26 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER26 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter27
  // 0xC1B, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER27 = 12'hc1b;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER27 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER27 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER27 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER27 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER27 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER27 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter28
  // 0xC1C, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER28 = 12'hc1c;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER28 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER28 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER28 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER28 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER28 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER28 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter29
  // 0xC1D, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER29 = 12'hc1d;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER29 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER29 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER29 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER29 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER29 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER29 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter30
  // 0xC1E, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER30 = 12'hc1e;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER30 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER30 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER30 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER30 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER30 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER30 = 2'd3;

  // ---------------------------------------------------------------- hpmcounter31
  // 0xC1F, 64-bit, access ro, fixed, reset 0x0, modes M/U
  localparam logic [11:0] MOSAIC_CSR_ADDR_HPMCOUNTER31 = 12'hc1f;
  localparam logic [63:0] MOSAIC_CSR_RESET_HPMCOUNTER31 = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HPMCOUNTER31 = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HPMCOUNTER31 = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HPMCOUNTER31 = 4'b1001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HPMCOUNTER31 = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HPMCOUNTER31 = 2'd3;

  // ---------------------------------------------------------------- vl
  // 0xC20, 64-bit, access ro, fixed, reset 0x0, modes U
  localparam logic [11:0] MOSAIC_CSR_ADDR_VL          = 12'hc20;
  localparam logic [63:0] MOSAIC_CSR_RESET_VL         = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VL         = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VL = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VL      = 4'b0001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VL    = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VL    = 2'd3;

  // ---------------------------------------------------------------- vtype
  // 0xC21, 64-bit, access ro, fixed, reset 0x8000000000000000, modes U
  localparam logic [11:0] MOSAIC_CSR_ADDR_VTYPE       = 12'hc21;
  localparam logic [63:0] MOSAIC_CSR_RESET_VTYPE      = 64'h8000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VTYPE      = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VTYPE = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VTYPE   = 4'b0001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VTYPE = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VTYPE = 2'd3;

  // ---------------------------------------------------------------- vlenb
  // 0xC22, 64-bit, access ro, fixed, reset 0x10, modes U
  localparam logic [11:0] MOSAIC_CSR_ADDR_VLENB       = 12'hc22;
  localparam logic [63:0] MOSAIC_CSR_RESET_VLENB      = 64'h0000000000000010;
  localparam logic [63:0] MOSAIC_CSR_WMASK_VLENB      = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_VLENB = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_VLENB   = 4'b0001;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_VLENB = 2'd0;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_VLENB = 2'd3;

  // ---------------------------------------------------------------- scountovf
  // 0xDA0, 32-bit, access ro, fixed, reset 0x0, modes S
  localparam logic [11:0] MOSAIC_CSR_ADDR_SCOUNTOVF   = 12'hda0;
  localparam logic [63:0] MOSAIC_CSR_RESET_SCOUNTOVF  = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_SCOUNTOVF  = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_SCOUNTOVF = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_SCOUNTOVF = 4'b0010;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_SCOUNTOVF = 2'd1;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_SCOUNTOVF = 2'd3;

  // ---------------------------------------------------------------- hgeip
  // 0xE12, 64-bit, access ro, fixed, reset 0x0, modes H
  localparam logic [11:0] MOSAIC_CSR_ADDR_HGEIP       = 12'he12;
  localparam logic [63:0] MOSAIC_CSR_RESET_HGEIP      = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_CSR_WMASK_HGEIP      = 64'h0000000000000000;
  localparam logic        MOSAIC_CSR_WRITE_LEGAL_HGEIP = 1'b0;
  localparam logic [3:0]  MOSAIC_CSR_MODES_HGEIP   = 4'b0100;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_HGEIP = 2'd2;
  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_HGEIP = 2'd3;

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
