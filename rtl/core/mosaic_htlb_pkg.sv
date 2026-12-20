// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_htlb_pkg.sv -- Shared encodings and pure translation helpers for
// the W4 Chimera-Omni v3.1 Hierarchical MMU (`mosaic_l1_tlb`, `mosaic_l2_stlb`,
// `mosaic_hier_mmu`).
//
// Zero hardcoded guest ISA opcodes (R01 == 0). Pure ISA-agnostic geometry
// encodings for 8 native page sizes and 4 canonical VA/GPA widths.
// ============================================================================

`ifndef MOSAIC_HTLB_PKG_SV_
`define MOSAIC_HTLB_PKG_SV_

package mosaic_htlb_pkg;
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off UNUSEDSIGNAL */

  // Access kinds (matches mosaic_pkg / mosaic_ptw2)
  localparam logic [1:0] HTLB_KIND_LOAD  = 2'd0;
  localparam logic [1:0] HTLB_KIND_STORE = 2'd1;
  localparam logic [1:0] HTLB_KIND_FETCH = 2'd2;

  localparam logic [1:0] HTLB_PRIV_U     = 2'b00;
  localparam logic [1:0] HTLB_PRIV_S     = 2'b01;
  localparam logic [1:0] HTLB_PRIV_M     = 2'b11;

  // Native page-size encodings (`pg_sz_enc[2:0]`, ZERO 4KB cracking)
  localparam logic [2:0] PG_SZ_4K   = 3'd0;  // VA[11:0]  offset (12b)
  localparam logic [2:0] PG_SZ_16K  = 3'd1;  // VA[13:0]  offset (14b)
  localparam logic [2:0] PG_SZ_64K  = 3'd2;  // VA[15:0]  offset (16b, Svnapot / 64K)
  localparam logic [2:0] PG_SZ_2M   = 3'd3;  // VA[20:0]  offset (21b)
  localparam logic [2:0] PG_SZ_32M  = 3'd4;  // VA[24:0]  offset (25b, 16K L2)
  localparam logic [2:0] PG_SZ_1G   = 3'd5;  // VA[29:0]  offset (30b)
  localparam logic [2:0] PG_SZ_512M = 3'd6;  // VA[28:0]  offset (29b, 64K L2)
  localparam logic [2:0] PG_SZ_512G = 3'd7;  // VA[38:0]  offset (39b, Sv48/Sv57 L3)

  // Canonical virtual address width encodings (`va_width_enc[1:0]`)
  localparam logic [1:0] VA_W_39B   = 2'd0;  // Sv39  (signed 39b; G-stage 41b unsigned)
  localparam logic [1:0] VA_W_48B   = 2'd1;  // Sv48  (signed 48b; G-stage 50b unsigned)
  localparam logic [1:0] VA_W_57B   = 2'd2;  // Sv57  (signed 57b; G-stage 59b unsigned)
  localparam logic [1:0] VA_W_32B_U = 2'd3;  // 32b unsigned (VA[63:32]==0; G-stage 34b unsigned)

  // Canonical VA (signed for 39b/48b/57b, unsigned for 32b) or unsigned GPA check.
  function automatic logic htlb_va_is_canonical(
      input logic [63:0] addr,
      input logic [1:0]  va_width_enc,
      input logic        is_gpa
  );
    if (!is_gpa) begin
      case (va_width_enc)
        VA_W_39B:   htlb_va_is_canonical = (addr[63:39] == {25{addr[38]}});
        VA_W_48B:   htlb_va_is_canonical = (addr[63:48] == {16{addr[47]}});
        VA_W_57B:   htlb_va_is_canonical = (addr[63:57] == {7{addr[56]}});
        default:    htlb_va_is_canonical = (addr[63:32] == 32'd0);
      endcase
    end else begin
      case (va_width_enc)
        VA_W_39B:   htlb_va_is_canonical = (addr[63:41] == 23'd0);
        VA_W_48B:   htlb_va_is_canonical = (addr[63:50] == 14'd0);
        VA_W_57B:   htlb_va_is_canonical = (addr[63:59] == 5'd0);
        default:    htlb_va_is_canonical = (addr[63:34] == 30'd0);
      endcase
    end
  endfunction

  // Variable-mask VPN comparison over 47-bit VPN `va[58:12]` (bit 0 = va[12]).
  // Covers full 57-bit signed VA (bits 58:57 mirror sign bit 56) and 59-bit Sv57x4 GPA.
  function automatic logic htlb_vpn_match(
      input logic [46:0] ent_vpn,
      input logic [46:0] req_vpn,
      input logic [2:0]  pg_sz_enc
  );
`ifdef MOSAIC_HTLB_MUTANT_SUPERPAGE_MASK
    // NEGATIVE CONTROL: broken superpage mask over-masks 2M/1G/etc., aliasing distinct pages.
    case (pg_sz_enc)
      PG_SZ_4K:   htlb_vpn_match = (ent_vpn[46:0]  == req_vpn[46:0]);
      PG_SZ_16K:  htlb_vpn_match = (ent_vpn[46:9]  == req_vpn[46:9]);
      PG_SZ_64K:  htlb_vpn_match = (ent_vpn[46:9]  == req_vpn[46:9]);
      PG_SZ_2M:   htlb_vpn_match = (ent_vpn[46:18] == req_vpn[46:18]);
      PG_SZ_32M:  htlb_vpn_match = (ent_vpn[46:18] == req_vpn[46:18]);
      PG_SZ_1G:   htlb_vpn_match = (ent_vpn[46:27] == req_vpn[46:27]);
      PG_SZ_512M: htlb_vpn_match = (ent_vpn[46:27] == req_vpn[46:27]);
      default:    htlb_vpn_match = (ent_vpn[46:32] == req_vpn[46:32]);
    endcase
`else
    case (pg_sz_enc)
      PG_SZ_4K:   htlb_vpn_match = (ent_vpn[46:0]  == req_vpn[46:0]);
      PG_SZ_16K:  htlb_vpn_match = (ent_vpn[46:2]  == req_vpn[46:2]);
      PG_SZ_64K:  htlb_vpn_match = (ent_vpn[46:4]  == req_vpn[46:4]);
      PG_SZ_2M:   htlb_vpn_match = (ent_vpn[46:9]  == req_vpn[46:9]);
      PG_SZ_32M:  htlb_vpn_match = (ent_vpn[46:13] == req_vpn[46:13]);
      PG_SZ_1G:   htlb_vpn_match = (ent_vpn[46:18] == req_vpn[46:18]);
      PG_SZ_512M: htlb_vpn_match = (ent_vpn[46:17] == req_vpn[46:17]);
      default:    htlb_vpn_match = (ent_vpn[46:27] == req_vpn[46:27]);
    endcase
`endif
  endfunction

  // Variable-mask GPA comparison over 43-bit GPA PPN `gpa[54:12]` (used in L2 SRAM).
  function automatic logic htlb_gpa43_match(
      input logic [42:0] ent_gpa,
      input logic [42:0] req_gpa,
      input logic [2:0]  g_pg_sz_enc
  );
    case (g_pg_sz_enc)
      PG_SZ_4K:   htlb_gpa43_match = (ent_gpa[42:0]  == req_gpa[42:0]);
      PG_SZ_16K:  htlb_gpa43_match = (ent_gpa[42:2]  == req_gpa[42:2]);
      PG_SZ_64K:  htlb_gpa43_match = (ent_gpa[42:4]  == req_gpa[42:4]);
      PG_SZ_2M:   htlb_gpa43_match = (ent_gpa[42:9]  == req_gpa[42:9]);
      PG_SZ_32M:  htlb_gpa43_match = (ent_gpa[42:13] == req_gpa[42:13]);
      PG_SZ_1G:   htlb_gpa43_match = (ent_gpa[42:18] == req_gpa[42:18]);
      PG_SZ_512M: htlb_gpa43_match = (ent_gpa[42:17] == req_gpa[42:17]);
      default:    htlb_gpa43_match = (ent_gpa[42:27] == req_gpa[42:27]);
    endcase
  endfunction

  // Compose exact 64-bit physical address preserving low VA offset/VPN bits per `pg_sz_enc`.
  function automatic logic [63:0] htlb_compose_pa(
      input logic [43:0] ent_ppn,
      input logic [63:0] va,
      input logic [2:0]  pg_sz_enc
  );
`ifdef MOSAIC_HTLB_MUTANT_SUPERPAGE_MASK
    // NEGATIVE CONTROL: ignores superpage offset bits and composes as 4 KiB page.
    logic unused_pg;
    unused_pg = ^pg_sz_enc;
    htlb_compose_pa = {8'd0, ent_ppn[43:0], va[11:0]} ^ {63'd0, unused_pg & 1'b0};
`else
    case (pg_sz_enc)
      PG_SZ_4K:   htlb_compose_pa = {8'd0, ent_ppn[43:0],  va[11:0]};
      PG_SZ_16K:  htlb_compose_pa = {8'd0, ent_ppn[43:2],  va[13:0]};
      PG_SZ_64K:  htlb_compose_pa = {8'd0, ent_ppn[43:4],  va[15:0]};
      PG_SZ_2M:   htlb_compose_pa = {8'd0, ent_ppn[43:9],  va[20:0]};
      PG_SZ_32M:  htlb_compose_pa = {8'd0, ent_ppn[43:13], va[24:0]};
      PG_SZ_1G:   htlb_compose_pa = {8'd0, ent_ppn[43:18], va[29:0]};
      PG_SZ_512M: htlb_compose_pa = {8'd0, ent_ppn[43:17], va[28:0]};
      default:    htlb_compose_pa = {8'd0, ent_ppn[43:27], va[38:0]};
    endcase
`endif
  endfunction

  // PMP-in-TLB permission check (mirrors mosaic_tlb::tlb_pmp_allow).
  function automatic logic htlb_pmp_allow(
      input logic       has_pmp,
      input logic       matched,
      input logic       locked,
      input logic [2:0] rwx,
      input logic [1:0] kind,
      input logic [1:0] perm_kind,
      input logic [1:0] priv
  );
    logic req_bit;
    if (perm_kind == HTLB_KIND_FETCH)      req_bit = rwx[2];
    else if (kind == HTLB_KIND_STORE)      req_bit = rwx[1];
    else                                   req_bit = rwx[0];
    if (!has_pmp)                          htlb_pmp_allow = 1'b1;
    else if (!matched)                     htlb_pmp_allow = (priv == HTLB_PRIV_M);
    else if (!locked && (priv == HTLB_PRIV_M)) htlb_pmp_allow = 1'b1;
    else                                   htlb_pmp_allow = req_bit;
  endfunction

  function automatic logic [4:0] htlb_page_cause(
      input logic [1:0] kind,
      input logic       is_guest
  );
    if (is_guest) begin
      case (kind)
        HTLB_KIND_STORE: htlb_page_cause = 5'd23;
        HTLB_KIND_FETCH: htlb_page_cause = 5'd20;
        default:         htlb_page_cause = 5'd21;
      endcase
    end else begin
      case (kind)
        HTLB_KIND_STORE: htlb_page_cause = 5'd15;
        HTLB_KIND_FETCH: htlb_page_cause = 5'd12;
        default:         htlb_page_cause = 5'd13;
      endcase
    end
  endfunction

  function automatic logic [4:0] htlb_access_cause(
      input logic [1:0] kind
  );
    case (kind)
      HTLB_KIND_STORE: htlb_access_cause = 5'd7;
      HTLB_KIND_FETCH: htlb_access_cause = 5'd1;
      default:         htlb_access_cause = 5'd5;
    endcase
  endfunction

  // Strongest-restriction Svpbmt composition for non-RV guests (IO=2 > NC=1 > PMA=0).
  function automatic logic [1:0] htlb_max_pbmt(
      input logic [1:0] a,
      input logic [1:0] b
  );
    logic [1:0] sa, sb;
    sa = (a == 2'b11) ? 2'b00 : a;
    sb = (b == 2'b11) ? 2'b00 : b;
    htlb_max_pbmt = (sa >= sb) ? sa : sb;
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDPARAM */
endpackage : mosaic_htlb_pkg

`endif // MOSAIC_HTLB_PKG_SV_
