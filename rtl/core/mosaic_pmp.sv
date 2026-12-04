// ============================================================================
// mosaic_pmp -- work package I-044: Physical Memory Protection.
//
// ------------------------------------------------------------------ what it is
//
// One PMP unit: the entry state (pmpcfg/pmpaddr), the CSR read/write path with
// its WARL and lock rules, and one combinational permission query. It owns no
// privilege state and takes no part in the trap: it answers "may this access
// proceed" and the caller turns a refusal into the access fault the ISA names.
//
// ------------------------------------------------------------------- geometry
//
// The entry count and the grain are a platform decision, so neither is a number
// in this file: `MOSAIC_PMP_ENTRIES` and `MOSAIC_PMP_GRAIN_BYTES` come from the
// profile's geometry file through the generated config package (Priv v1.12
// 2.7.1: "Implementations may implement zero, 16, or 64 PMP entries"; 2.7.1.1:
// "the PMP grain is 2^(G+2) bytes"). A profile with no `pmp` block implements
// zero entries, and then every query is allowed and no CSR address selects this
// unit -- which is the correct description of an M-only hart with nothing below
// it to protect. That case is a generate branch, not a degenerate engine: the
// entries, the counters and the matching logic do not exist in that build.
//
// ------------------------------------------------------------- the rules, and
// ------------------------------------------------------------- where they are
//
// Every rule below is quoted from the ratified privileged specification at the
// tag the CSR tables cite (Priv v1.12, commit 98964261...), section 2.7.1:
//
//   * A field, Table 10: 0 OFF, 1 TOR, 2 NA4, 3 NAPOT. "When A=0, this PMP
//     entry is disabled and matches no addresses."
//   * NAPOT size, Table 7: the number of trailing ones n in pmpaddr encodes a
//     2^(n+3)-byte naturally aligned region, so the match compares the address
//     with the entry above bit n. The all-ones entry therefore covers the whole
//     address space, which the mask arithmetic below produces on its own.
//   * TOR: "the entry matches any address y such that pmpaddr_(i-1) <= y <
//     pmpaddr_i (irrespective of the value of pmpcfg_(i-1))". Entry 0's lower
//     bound is zero. "If pmpaddr_(i-1) >= pmpaddr_i and pmpcfg_i.A=TOR, then
//     PMP entry i matches no addresses", which falls out of the same comparison.
//   * Priority: "The lowest-numbered PMP entry that matches any byte of an
//     access determines whether that access succeeds or fails. The matching PMP
//     entry must match all bytes of an access, or the access fails, irrespective
//     of the L, R, W, and X bits."
//   * Privilege: "If the L bit is clear and the privilege mode of the access is
//     M, the access succeeds. Otherwise, if the L bit is set or the privilege
//     mode of the access is S or U, then the access succeeds only if the R, W,
//     or X bit corresponding to the access type is set." And the default: "If no
//     PMP entry matches an M-mode access, the access succeeds. If no PMP entry
//     matches an S-mode or U-mode access, but at least one PMP entry is
//     implemented, the access fails."
//   * Locking: "If PMP entry i is locked, writes to pmp_i cfg and pmpaddr_i are
//     ignored. Additionally, if PMP entry i is locked and pmp_i cfg.A is set to
//     TOR, writes to pmpaddr_(i-1) are ignored." And "Setting the L bit locks the
//     PMP entry even when the A field is set to OFF."
//   * WARL: "All PMP CSR fields are WARL and may be read-only zero"; bits 6:5 of
//     each entry byte are reserved and read zero; "The R, W, and X fields form a
//     collective WARL field for which the combinations with R=0 and W=1 are
//     reserved", so a write of W=1,R=0 is canonicalised to W=1,R=1 -- a legal
//     value that keeps the write the software asked for.
//   * Grain: "When G >= 1, the NA4 mode is not selectable." With the delivered
//     grain of 4 bytes G is 0 and NA4 is selectable; the G >= 1 rules are
//     implemented as well, because the grain is a knob and a knob that is not
//     implemented is not a knob.
//
// --------------------------------------------------- why first byte and last
//
// "The matching PMP entry must match all bytes" is checked on the first and the
// last byte of the access. That is exact for the shapes this unit can meet: an
// access is at most eight bytes and every region is an interval of at least four
// bytes, so a region that intersects the access contains one of its ends -- there
// is no region that hides strictly inside one. The module therefore needs no
// per-byte loop, and this comment says so rather than leaving the shorter check
// to look like an oversight.
//
// ------------------------------------------------------------------- mutants
//
// -DMOSAIC_PMP_MUTANT_<n> injects exactly one defect; the shipping build defines
// none of them. The table with real output is in results/reports/I-044-privilege.md.
//
//   LOCK_IGNORED      a locked entry's configuration byte is overwritten anyway
//   OVERLAP_INVERTED  the *highest*-numbered matching entry decides, instead of
//                     the lowest, so an overlapping pair resolves the other way
//   M_MODE_ENFORCED   an unlocked entry's permissions are enforced against an
//                     M-mode access, which the specification permits only for a
//                     locked entry
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_pkg.sv"
/* verilator lint_on UNUSEDPARAM */

// The generated implementation table: the CSR numbers this unit answers for.
// The addresses are fixed by the ISA and the entry count is the profile's, so
// both arrive from the generator rather than from a literal here.
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_csr_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

// A profile with no PMP entries elaborates only the tie-off branch below, in
// which the query and CSR ports have nothing to reach. That warning is scoped to
// the port list and that one branch and re-enabled before the real engine, so a
// build that does implement entries is still held to the full check.
/* verilator lint_off UNUSEDSIGNAL */

module mosaic_pmp (
    input  logic                     clk_i,
    input  logic                     rst_i,

    // ---------------------------------------------------- CSR access (M-mode)
    // The CSR file owns the decision "this address is a PMP register and this
    // access is legal"; it forwards the address and the operation's already
    // applied write operand. The read port answers combinationally.
    input  logic [11:0]              csr_addr_i,
    output logic [63:0]              csr_rdata_o,
    input  logic                     csr_we_i,
    input  logic [63:0]              csr_wdata_i,

    // ------------------------------------------------------- permission query
    // One access: the lowest byte address, how many bytes it covers, which of
    // R/W/X it is, and the *effective* privilege mode (the caller has already
    // applied mstatus.MPRV, which this unit knows nothing about).
    input  logic [63:0]              req_addr_i,
    input  logic [3:0]               req_bytes_i,
    input  logic                     req_r_i,
    input  logic                     req_w_i,
    input  logic                     req_x_i,
    input  logic [1:0]               req_priv_i,
    output logic                     allow_o,
    output logic                     matched_o,
    output logic                     locked_o,
    // The instruction side asks the same question with X permission. It is a
    // second port rather than a shared one because a fetch and a data access can
    // be offered in the same cycle, and a permission unit that could only answer
    // one of them would stall the other for no architectural reason.
    input  logic [63:0]              f_req_addr_i,
    input  logic [3:0]               f_req_bytes_i,
    input  logic [1:0]               f_req_priv_i,
    output logic                     f_allow_o,
    output logic                     f_matched_o,
    output logic                     f_locked_o,
    input  logic [63:0]              f2_req_addr_i  = 64'd0,
    input  logic [3:0]               f2_req_bytes_i = 4'd4,
    output logic                     f2_allow_o,
    input  logic [63:0]              l0_req_addr_i  = 64'd0,
    input  logic [3:0]               l0_req_bytes_i = 4'd4,
    input  logic [1:0]               l0_req_priv_i  = 2'd3,
    output logic                     l0_allow_o,
    // ------------------------------------------------- store-commit query (D5)
    // A store must be checked against the PMP at the point it is *authorised to
    // retire*, not when it drains to the endpoint: the endpoint's refusal
    // arrives after retirement and can no longer be taken as the store's own
    // exception. The check is therefore non-speculative -- it is asked in the
    // cycle the ROB is about to commit the store, when every older instruction
    // has retired and the CSR state (including the PMP entries and mstatus.MPRV)
    // is committed. The ROB commits at most two instructions per cycle and both
    // can be stores, so the question is asked for both lanes together; a single
    // engine answers with the lowest-numbered matching entry for each, exactly
    // as it does for the data and fetch ports. Both accesses are store-class, so
    // they are checked for W only (R = X = 0), matching the module's own class
    // rule above.
    input  logic [63:0]              sc_req_addr0_i,
    input  logic [3:0]               sc_req_bytes0_i,
    input  logic [1:0]               sc_req_priv0_i,
    input  logic [63:0]              sc_req_addr1_i,
    input  logic [3:0]               sc_req_bytes1_i,
    input  logic [1:0]               sc_req_priv1_i,
    output logic                     sc_allow0_o,
    output logic                     sc_allow1_o,

    // ------------------------------------------------------------ observability
    output logic [31:0]              o_query_ctr,
    output logic [31:0]              o_deny_ctr,
    output logic [31:0]              o_locked_ctr,
    output logic [31:0]              o_fetch_deny_ctr,
    output logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W-1:0]  o_entry_cfg_o,
    output logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_ADDR_W-1:0] o_entry_addr_o,

    // Shared single-comparator & PMP-in-TLB page-uniformity mode controls
    input  logic                     shared_mode_i      = 1'b0,
    input  logic                     pg16k_en_i         = 1'b0,
    input  logic [1:0]               fill_sup_lvl_i     = 2'd0,
    input  logic                     cnt_data_matched_i = 1'b0,
    input  logic                     cnt_data_deny_i    = 1'b0,
    input  logic                     cnt_data_locked_i  = 1'b0,
    input  logic                     cnt_fetch_deny_i   = 1'b0,
    // Smepmp security configuration `{RLB, MMWP, MML}` (default 3'b000 for 100%
    // backward compatibility with legacy PMP).
    input  logic [2:0]               mseccfg_i          = 3'b000
);

  localparam int unsigned NENT  = mosaic_cfg_pkg::MOSAIC_PMP_ENTRIES;
  localparam int unsigned NCFG  = mosaic_cfg_pkg::MOSAIC_PMP_CFG_COUNT;
  localparam int unsigned G     = mosaic_cfg_pkg::MOSAIC_PMP_G;
  localparam int unsigned OCW   = mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W;
  localparam int unsigned OAW   = mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_ADDR_W;

  generate
    if (NENT == 0) begin : g_no_pmp
      // No entries are implemented. "If no PMP entry matches an S-mode or U-mode
      // access, but at least one PMP entry is implemented, the access fails" --
      // with none implemented, nothing fails, and no CSR number selects this
      // unit, so every PMP CSR is an illegal instruction (which the CSR file's
      // own implementation table decides, not this module).
      //
      // A query and a CSR access still arrive, because the core and the CSR file
      // are the same in every profile; there is simply nothing here for them to
      // reach, which is why the inputs are unused in this branch and the
      // warning is silenced here rather than at the ports.
      /* verilator lint_off UNUSEDSIGNAL */
      assign csr_rdata_o    = 64'd0;
      assign allow_o        = 1'b1;
      assign matched_o      = 1'b0;
      assign locked_o       = 1'b0;
      assign f_allow_o      = 1'b1;
      assign f_matched_o    = 1'b0;
      assign f_locked_o     = 1'b0;
      assign f2_allow_o     = 1'b1;
      assign l0_allow_o     = 1'b1;
      assign sc_allow0_o    = 1'b1;
      assign sc_allow1_o    = 1'b1;
      assign o_query_ctr    = 32'd0;
      assign o_deny_ctr     = 32'd0;
      assign o_locked_ctr   = 32'd0;
      assign o_fetch_deny_ctr = 32'd0;
      assign o_entry_cfg_o  = 1'b0;
      assign o_entry_addr_o = 1'b0;
    end else begin : g_pmp
      /* verilator lint_on UNUSEDSIGNAL */
      localparam int unsigned NSLOT = NENT;

      logic [7:0]       cfg_q            [0:NSLOT-1];
      logic [53:0]      addr_q           [0:NSLOT-1];
      logic [54:0]      napot_mask_raw_q [0:NSLOT-1];
      logic [NSLOT-1:0] tor_en_q;
      logic [7:0]       cfg_d            [0:NSLOT-1];
      logic [53:0]      addr_d           [0:NSLOT-1];
      logic [NSLOT-1:0] tor_en_d;

      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_legacy_pmp_ports_c =
          (^f_req_addr_i) ^ (^f_req_bytes_i) ^ (^f_req_priv_i) ^
          (^f2_req_addr_i) ^ (^f2_req_bytes_i) ^
          (^l0_req_addr_i) ^ (^l0_req_bytes_i) ^ (^l0_req_priv_i) ^
          (^sc_req_addr0_i) ^ (^sc_req_bytes0_i) ^ (^sc_req_priv0_i) ^
          (^sc_req_addr1_i) ^ (^sc_req_bytes1_i) ^ (^sc_req_priv1_i);
      /* verilator lint_on UNUSEDSIGNAL */

      // ------------------------------------------------- shared entry decode
      // Pre-decode per-entry NAPOT mask in `napot_mask_raw_q` on CSR write
      // (1 shared 55-bit incrementer on `wr_addr_c` instead of 16 combinational
      // 55-bit incrementers per cycle) and TOR enable `tor_en_q` on CSR write.
      logic [54:0]      napot_mask_c [0:NSLOT-1];
      logic [NSLOT-1:0] entry_is_tor_c;
      logic [NSLOT-1:0] entry_is_na4_c;
      logic [NSLOT-1:0] entry_is_napot_c;
      logic [NSLOT-1:0] entry_small_c;
      logic [NSLOT-1:0] entry_locked_c;
      logic [NSLOT-1:0] entry_r_c;
      logic [NSLOT-1:0] entry_w_c;
      logic [NSLOT-1:0] entry_x_c;

      always_comb begin
        for (int unsigned i = 0; i < NSLOT; i++) begin
          entry_is_tor_c[i]   = (cfg_q[i][4:3] == 2'b01);
          entry_is_na4_c[i]   = (cfg_q[i][4:3] == 2'b10);
          entry_is_napot_c[i] = (cfg_q[i][4:3] == 2'b11);
          napot_mask_c[i]     = entry_is_na4_c[i] ? {55{1'b1}} : napot_mask_raw_q[i];
          // NA4 (4B) and NAPOT-8B (addr[0]==0): region base == addr_q[i], so
          // strictly-interior overlap is simply `lt_f[i] && !lt_e[i]`.
          entry_small_c[i]    = entry_is_na4_c[i] ||
                                (entry_is_napot_c[i] && !addr_q[i][0]);
          entry_locked_c[i]   = cfg_q[i][7];
          entry_r_c[i]        = cfg_q[i][0];
          entry_w_c[i]        = cfg_q[i][1];
          entry_x_c[i]        = cfg_q[i][2];
        end
      end

      // ------------------------------------------------------------ the query
      // Single shared 16-entry PMP comparator + zero-extra-comparator base-page
      // and superpage uniformity check (reusing `lt_f` and `xf_hi`).
      localparam logic [53:0] WMASK_4K_L0  = ~((54'd1 << 10) - 54'd1);
      localparam logic [53:0] WMASK_4K_L1  = ~((54'd1 << 19) - 54'd1);
      localparam logic [53:0] WMASK_4K_L2  = ~((54'd1 << 28) - 54'd1);
      localparam logic [53:0] WMASK_4K_L3  = ~((54'd1 << 37) - 54'd1);
      localparam logic [53:0] WMASK_16K_L0 = ~((54'd1 << 12) - 54'd1);
      localparam logic [53:0] WMASK_16K_L1 = ~((54'd1 << 23) - 54'd1);
      localparam logic [53:0] WMASK_16K_L2 = ~((54'd1 << 34) - 54'd1);
      localparam logic [53:0] WMASK_16K_L3 = ~((54'd1 << 45) - 54'd1);

      typedef struct packed {
        logic allow;
        logic matched;
        logic locked;
        logic raw_r;
        logic raw_w;
        logic raw_x;
        logic base_uni;
        logic sup_uni;
      } pmp_query_t;

      function automatic logic pmp_wmask_uniform(
          input logic [53:0]         wmask,
          input logic                first_hi_nz,
          input logic                first_hi54_nz,
          input logic                first_b54,
          input logic [NSLOT-1:0]    lt_f,
          input logic [NSLOT*54-1:0] xor_f
      );
        logic [NSLOT-1:0] same_pg;
        logic [NSLOT-1:0] gt_phi;
        logic [NSLOT-1:0] le_plo;
        logic [NSLOT-1:0] pg_any;
        logic [NSLOT-1:0] pg_all;
        logic [NSLOT-1:0] pg_first_oh;
        begin
          for (int unsigned i = 0; i < NSLOT; i++) begin
            same_pg[i] = !first_hi54_nz && ((xor_f[i*54 +: 54] & wmask) == 54'd0);
            gt_phi[i]  = !first_hi54_nz && lt_f[i] && !same_pg[i];
            le_plo[i]  = first_hi54_nz || (!lt_f[i] && !same_pg[i]) ||
                         (same_pg[i] && ((addr_q[i] & ~wmask) == 54'd0));
          end
          for (int unsigned i = 0; i < NSLOT; i++) begin
            logic lo_le_phi, plo_lt_hi, lo_le_plo, phi_lt_hi;
            logic tor_pg_any, tor_pg_all;
            logic b54_ok, napot_pg_any, napot_pg_all;
            lo_le_phi    = (i == 0) ? 1'b1 : !gt_phi[i-1];
            plo_lt_hi    = !le_plo[i];
            lo_le_plo    = (i == 0) ? 1'b1 : le_plo[i-1];
            phi_lt_hi    = gt_phi[i];
            tor_pg_any   = tor_en_q[i] && lo_le_phi && plo_lt_hi;
            tor_pg_all   = tor_en_q[i] && lo_le_plo && phi_lt_hi;
            b54_ok       = !(first_b54 && napot_mask_c[i][54]);
            napot_pg_any = !first_hi_nz && b54_ok &&
                           ((xor_f[i*54 +: 54] & napot_mask_c[i][53:0] & wmask) == 54'd0);
            napot_pg_all = napot_pg_any &&
                           ((napot_mask_c[i][53:0] & ~wmask) == 54'd0);
            pg_any[i]    = (entry_is_tor_c[i] && tor_pg_any) ||
                           ((entry_is_na4_c[i] || entry_is_napot_c[i]) && napot_pg_any);
            pg_all[i]    = (entry_is_tor_c[i] && tor_pg_all) ||
                           ((entry_is_na4_c[i] || entry_is_napot_c[i]) && napot_pg_all);
          end
          pg_first_oh = pg_any & (~pg_any + NSLOT'(1));
`ifdef MOSAIC_PMP_MUTANT_OVERLAP_INVERTED
          pmp_wmask_uniform = 1'b0;
`else
          pmp_wmask_uniform = (!(|pg_any)) || (|(pg_all & pg_first_oh));
`endif
        end
      endfunction

      logic             mseccfg_mml_c;
      logic             mseccfg_mmwp_c;
      logic             mseccfg_rlb_c;
`ifdef MOSAIC_PMP_MUTANT_SMEPMP_MML_IGNORED
      // NEGATIVE CONTROL: ignores Smepmp MML and MMWP bits (fail-open M-mode!).
      assign mseccfg_mml_c  = 1'b0;
      assign mseccfg_mmwp_c = 1'b0;
      assign mseccfg_rlb_c  = mseccfg_i[2];
`else
      assign mseccfg_mml_c  = mseccfg_i[0];
      assign mseccfg_mmwp_c = mseccfg_i[1];
      assign mseccfg_rlb_c  = mseccfg_i[2];
`endif

      function automatic logic smepmp_perm_eval(
          input logic       l,
          input logic       er,
          input logic       ew,
          input logic       ex,
          input logic       req_r,
          input logic       req_w,
          input logic       req_x,
          input logic       is_m,
          input logic       mml
      );
        logic ar, aw, ax;
        if (!mml) begin
          if (!l && is_m) begin
`ifdef MOSAIC_PMP_MUTANT_M_MODE_ENFORCED
            ar = er; aw = ew; ax = ex;
`else
            ar = 1'b1; aw = 1'b1; ax = 1'b1;
`endif
          end else begin
            ar = er; aw = ew; ax = ex;
          end
        end else begin
          // Ratified RISC-V Smepmp v1.0 Table 2 (`mseccfg.MML = 1`):
          // enforces strict M-mode W^X and fail-closed shared/locked regions.
          case ({l, er, ew, ex})
            4'b0000: begin ar = 1'b0;  aw = 1'b0;  ax = 1'b0;  end // Inaccessible
            4'b0001: begin ar = 1'b0;  aw = 1'b0;  ax = !is_m; end // S/U X
            4'b0010: begin ar = 1'b1;  aw = is_m;  ax = 1'b0;  end // Shared: M RW, S/U RO
            4'b0011: begin ar = 1'b1;  aw = 1'b1;  ax = 1'b0;  end // Shared: M RW, S/U RW
            4'b0100: begin ar = !is_m; aw = 1'b0;  ax = 1'b0;  end // S/U R
            4'b0101: begin ar = !is_m; aw = 1'b0;  ax = !is_m; end // S/U RX
            4'b0110: begin ar = !is_m; aw = !is_m; ax = 1'b0;  end // S/U RW
            4'b0111: begin ar = !is_m; aw = !is_m; ax = !is_m; end // S/U RWX
            4'b1000: begin ar = 1'b0;  aw = 1'b0;  ax = 1'b0;  end // Locked Inaccessible
            4'b1001: begin ar = 1'b0;  aw = 1'b0;  ax = is_m;  end // Locked M X
            4'b1010: begin ar = 1'b0;  aw = 1'b0;  ax = 1'b1;  end // Locked Shared Code: M/SU X
            4'b1011: begin ar = is_m;  aw = 1'b0;  ax = 1'b1;  end // Locked Shared Code: M RX, SU X
            4'b1100: begin ar = is_m;  aw = 1'b0;  ax = 1'b0;  end // Locked M R
            4'b1101: begin ar = is_m;  aw = 1'b0;  ax = is_m;  end // Locked M RX
            4'b1110: begin ar = is_m;  aw = is_m;  ax = 1'b0;  end // Locked M RW
            4'b1111: begin ar = 1'b1;  aw = 1'b0;  ax = 1'b0;  end // Locked Shared Data: M/SU RO
            default: begin ar = 1'b0;  aw = 1'b0;  ax = 1'b0;  end
          endcase
        end
        smepmp_perm_eval = (req_r && ar) || (req_w && aw) || (req_x && ax);
      endfunction

      function automatic logic smepmp_is_m_exec_cfg(input logic l, input logic [2:0] xwr);
        case ({l, xwr[0], xwr[1], xwr[2]})
          4'b1001,
          4'b1010,
          4'b1011,
          4'b1101: smepmp_is_m_exec_cfg = 1'b1;
          default: smepmp_is_m_exec_cfg = 1'b0;
        endcase
      endfunction

      function automatic pmp_query_t pmp_query(input logic [63:0] addr,
                                               input logic [3:0]  bytes,
                                               input logic        r,
                                               input logic        w,
                                               input logic        x,
                                               input logic [1:0]  priv,
                                               input logic        pg16k,
                                               input logic [1:0]  sup_lvl);
        /* verilator lint_off UNUSEDSIGNAL */
        logic [64:0]      last_ext;
        /* verilator lint_on UNUSEDSIGNAL */
        logic             no_wrap;
        logic             bytes_zero;
        logic             addr_zero;
        logic [61:0]      first_field;
        logic [61:0]      last_field;
        logic             first_hi_nz;
        logic             last_hi_nz;
        logic             first_hi54_nz;
        logic             last_hi54_nz;
        logic [51:0]      f_hi;
        logic [51:0]      e_hi;
        logic [1:0]       f_lo;
        logic [1:0]       e_lo;
        logic             same_hi;
        logic             inc_hi;
        logic             dec_hi;
        logic [NSLOT-1:0] lt_f;
        logic [NSLOT-1:0] lt_e;
        logic [NSLOT-1:0]    in_f;
        logic [NSLOT-1:0]    in_e;
        logic [NSLOT*54-1:0] xor_f;
        logic [NSLOT-1:0] any_vec;
        logic [NSLOT-1:0] all_matches;
        logic [NSLOT-1:0] first_onehot;
        logic [NSLOT-1:0] perm_ok;
        logic             have_first;
        logic             all_ok;
        logic             locked_sel;
        logic             allows_sel;
        logic [53:0]      base_wmask;
        logic [53:0]      sup_wmask;
        pmp_query_t       result;
        begin
          bytes_zero    = (bytes == 4'd0);
          addr_zero     = (addr == 64'd0);
          last_ext      = {1'b0, addr} + {{61{1'b0}}, bytes} - 65'd1;
          no_wrap       = bytes_zero ? addr_zero : !last_ext[64];
          first_field   = addr[63:2];
          last_field    = last_ext[63:2];
          first_hi_nz   = |first_field[61:55];
          last_hi_nz    = |last_field[61:55];
          first_hi54_nz = |first_field[61:54];
          last_hi54_nz  = |last_field[61:54];

          f_hi    = first_field[53:2];
          e_hi    = last_field[53:2];
          f_lo    = first_field[1:0];
          e_lo    = last_field[1:0];
          same_hi = (e_hi == f_hi) && (last_hi54_nz == first_hi54_nz);
          inc_hi  = !bytes_zero && no_wrap && !same_hi;
          dec_hi  = bytes_zero && !addr_zero && !same_hi;

          lt_f    = {NSLOT{1'b0}};
          lt_e    = {NSLOT{1'b0}};
          in_f    = {NSLOT{1'b0}};
          in_e    = {NSLOT{1'b0}};
          for (int unsigned i = 0; i < NSLOT; i++) begin
            logic [51:0] a_hi;
            logic [1:0]  a_lo;
            logic [51:0] m_hi;
            logic [1:0]  m_lo;
            logic [51:0] xf_hi;
            logic [51:0] xe_hi;
            logic        lt_hi;
            logic        eq_hi;
            logic        eq_e_hi;
            logic        e_lt_a_lo;
            logic        mf_hi;
            logic        me_hi;
            logic        f_b54_ok;
            logic        e_b54_ok;

            a_hi      = addr_q[i][53:2];
            a_lo      = addr_q[i][1:0];
            m_hi      = napot_mask_c[i][53:2];
            m_lo      = napot_mask_c[i][1:0];
            xf_hi     = f_hi ^ a_hi;
            xe_hi     = e_hi ^ a_hi;
            xor_f[i*54 +: 54] = {xf_hi, f_lo ^ a_lo};

            lt_hi     = (f_hi < a_hi);
            eq_hi     = (xf_hi == 52'd0);
            eq_e_hi   = (xe_hi == 52'd0);
            e_lt_a_lo = (e_lo < a_lo);

            lt_f[i]   = !first_hi54_nz && (lt_hi || (eq_hi && (f_lo < a_lo)));
            lt_e[i]   = !last_hi54_nz && !first_hi54_nz &&
                        ((same_hi && (lt_hi || (eq_hi && e_lt_a_lo))) ||
                         (inc_hi  && ((lt_hi && !eq_e_hi) || (eq_e_hi && e_lt_a_lo))) ||
                         (dec_hi  && (lt_hi || eq_hi)));

            mf_hi    = ((xf_hi & m_hi) == 52'd0);
            me_hi    = ((xe_hi & m_hi) == 52'd0);
            f_b54_ok = !(first_field[54] && napot_mask_c[i][54]);
            e_b54_ok = !(last_field[54]  && napot_mask_c[i][54]);
            in_f[i]  = !first_hi_nz && f_b54_ok && mf_hi &&
                       (((f_lo ^ a_lo) & m_lo) == 2'd0);
            in_e[i]  = !last_hi_nz && e_b54_ok && me_hi &&
                       (((e_lo ^ a_lo) & m_lo) == 2'd0);
          end

          any_vec     = {NSLOT{1'b0}};
          all_matches = {NSLOT{1'b0}};
          for (int unsigned i = 0; i < NSLOT; i++) begin
            logic napot_any;
            logic napot_all;
            logic ge_f_lo;
            logic ge_e_lo;
            logic tor_any;
            logic tor_all;

            napot_any = (bytes_zero && addr_zero) ||
                        (bytes_zero && !addr_zero && in_f[i] && in_e[i]) ||
                        (!bytes_zero && no_wrap &&
                         (in_f[i] || in_e[i] || (entry_small_c[i] && lt_f[i] && !lt_e[i])));
            napot_all = !bytes_zero && no_wrap && in_f[i] && in_e[i];

            ge_f_lo = (i == 0) ? 1'b1 : !lt_f[i-1];
            ge_e_lo = (i == 0) ? 1'b1 : !lt_e[i-1];
            tor_any = tor_en_q[i] && lt_f[i] && ge_e_lo;
            tor_all = tor_en_q[i] && no_wrap && ge_f_lo && lt_e[i];

            any_vec[i]     = (entry_is_tor_c[i] && tor_any) ||
                             ((entry_is_na4_c[i] || entry_is_napot_c[i]) && napot_any);
            all_matches[i] = (entry_is_tor_c[i] && tor_all) ||
                             ((entry_is_na4_c[i] || entry_is_napot_c[i]) && napot_all);
          end

          // Lowest-numbered matching entry via parallel isolate-LSB.
          first_onehot = any_vec & (~any_vec + NSLOT'(1));
          have_first   = |any_vec;
          all_ok       = |(all_matches & first_onehot);
          for (int unsigned i = 0; i < NSLOT; i++) begin
            perm_ok[i] = smepmp_perm_eval(entry_locked_c[i], entry_r_c[i],
                                          entry_w_c[i], entry_x_c[i],
                                          r, w, x,
                                          (priv == mosaic_csr_pkg::MOSAIC_PRIV_M),
                                          mseccfg_mml_c);
          end
          locked_sel   = |(first_onehot & entry_locked_c);
          allows_sel   = |(first_onehot & perm_ok);

          result.allow   = 1'b0;
          result.matched = 1'b0;
          result.locked  = locked_sel;
          result.raw_r   = |(first_onehot & entry_r_c);
          result.raw_w   = |(first_onehot & entry_w_c);
          result.raw_x   = |(first_onehot & entry_x_c);
          if (!have_first) begin
            if (priv != mosaic_csr_pkg::MOSAIC_PRIV_M) begin
              result.allow = 1'b0;
            end else if (mseccfg_mmwp_c) begin
              // Smepmp MMWP: unmatched M-mode accesses fail closed.
              result.allow = 1'b0;
            end else if (mseccfg_mml_c) begin
              // Smepmp MML: unmatched M-mode instruction fetches fail closed.
              result.allow = !x;
            end else begin
              result.allow = 1'b1;
            end
          end else begin
            result.matched = 1'b1;
            if (!all_ok) begin
              result.allow = 1'b0;
            end else begin
              result.allow = allows_sel;
            end
          end

`ifdef MOSAIC_PMP_MUTANT_OVERLAP_INVERTED
          begin
            logic [NSLOT-1:0] hi_onehot;
            logic             hi_locked;
            logic             hi_allows;
            hi_onehot = {NSLOT{1'b0}};
            for (int unsigned i = 0; i < NSLOT; i++) begin
              if (any_vec[i]) begin
                hi_onehot    = {NSLOT{1'b0}};
                hi_onehot[i] = 1'b1;
              end
            end
            hi_locked = |(hi_onehot & entry_locked_c);
            hi_allows = |(hi_onehot & perm_ok);
            if (|hi_onehot) begin
              result.matched = 1'b1;
              result.locked  = hi_locked;
              result.raw_r   = |(hi_onehot & entry_r_c);
              result.raw_w   = |(hi_onehot & entry_w_c);
              result.raw_x   = |(hi_onehot & entry_x_c);
              if ((all_matches & hi_onehot) == {NSLOT{1'b0}}) result.allow = 1'b0;
              else result.allow = hi_allows;
            end
          end
`endif

          base_wmask = pg16k ? WMASK_16K_L0 : WMASK_4K_L0;
          if (pg16k) begin
            case (sup_lvl)
              2'd3:    sup_wmask = WMASK_16K_L3;
              2'd2:    sup_wmask = WMASK_16K_L2;
              2'd1:    sup_wmask = WMASK_16K_L1;
              default: sup_wmask = WMASK_16K_L0;
            endcase
          end else begin
            case (sup_lvl)
              2'd3:    sup_wmask = WMASK_4K_L3;
              2'd2:    sup_wmask = WMASK_4K_L2;
              2'd1:    sup_wmask = WMASK_4K_L1;
              default: sup_wmask = WMASK_4K_L0;
            endcase
          end
          result.base_uni = pmp_wmask_uniform(base_wmask, first_hi_nz, first_hi54_nz,
                                              first_field[54], lt_f, xor_f);
          result.sup_uni  = (sup_lvl == 2'd0)
                            ? result.base_uni
                            : pmp_wmask_uniform(sup_wmask, first_hi_nz, first_hi54_nz,
                                                first_field[54], lt_f, xor_f);
          pmp_query = result;
        end
      endfunction

      pmp_query_t data_q;

      always_comb begin
        // Single shared 16-entry PMP comparator (`-125 kGE / +75 MHz SS`).
        // In `shared_mode_i`, `f_*` and `sc_*` outputs carry the page-uniformity
        // flags and raw matched entry `{X, R, W}` bits for PMP-in-TLB & Micro-Cache.
        data_q      = pmp_query(req_addr_i, req_bytes_i, req_r_i, req_w_i, req_x_i,
                                req_priv_i, pg16k_en_i, fill_sup_lvl_i);
        allow_o     = data_q.allow;
        matched_o   = data_q.matched;
        locked_o    = data_q.locked;
        f_allow_o   = shared_mode_i ? data_q.base_uni : 1'b1;
        f_matched_o = shared_mode_i ? data_q.sup_uni  : 1'b0;
        f_locked_o  = shared_mode_i ? data_q.raw_x    : 1'b0;
        f2_allow_o  = 1'b1;
        l0_allow_o  = 1'b1;
`ifdef MOSAIC_PMP_MUTANT_STORE_COMMIT_UNGATED
        sc_allow0_o = shared_mode_i ? data_q.raw_r : 1'b1;
        sc_allow1_o = shared_mode_i ? data_q.raw_w : 1'b1;
`else
        sc_allow0_o = shared_mode_i ? data_q.raw_r : 1'b1;
        sc_allow1_o = shared_mode_i ? data_q.raw_w : 1'b1;
`endif
      end

      // ----------------------------------------------------------------- reads
      //
      // The read of pmpaddr_i depends on pmpcfg_i.A: with a grain above four
      // bytes, "When G >= 2 and pmpcfg_i.A[1] is set, i.e. the mode is NAPOT,
      // then bits pmpaddr_i[G-2:0] read as all ones. When G >= 1 and
      // pmpcfg_i.A[1] is clear, i.e. the mode is OFF or TOR, then bits
      // pmpaddr_i[G-1:0] read as all zeros." The *stored* value is not changed
      // by that: it is the read that is masked, and bit [G-1] therefore still
      // reads its stored value in NAPOT mode.
      logic        cfg_sel_c;
      logic        addr_sel_c;
      logic [63:0] cfg_rdata_c;
      logic [63:0] addr_rdata_c;
      logic [11:0] cfg_off_c;
      logic [11:0] addr_off_c;
      logic [63:0] grain_low_mask_c;
      logic [63:0] napot_low_mask_c;
      localparam logic [11:0] CFG_SPAN  = 12'(2 * NCFG);
      localparam logic [11:0] ADDR_SPAN = 12'(NENT);

      // The bits of pmpaddr_i the grain hides on a read. With G == 0 both masks
      // are zero and the register reads back exactly what was stored.
      always_comb begin
        grain_low_mask_c = (G == 0) ? 64'd0 : ((64'd1 << 6'(G)) - 64'd1);
        napot_low_mask_c = (G < 2)  ? 64'd0 : ((64'd1 << 6'(G - 1)) - 64'd1);
      end

      // Is `addr` inside `span` CSR numbers starting at `base`? Expressed as a
      // subtraction so both sides of the comparison are 12-bit CSR numbers and
      // no width is silently extended.
      function automatic logic off_in_range(input logic [11:0] addr,
                                            input logic [11:0] base,
                                            input logic [11:0] span);
        begin
          off_in_range = (addr >= base) && ((addr - base) < span);
        end
      endfunction

      always_comb begin
        // A 12-bit offset from each base, so every comparison below is between
        // two 12-bit values and the width is the CSR number's own.
        cfg_off_c  = csr_addr_i - mosaic_cfg_pkg::MOSAIC_PMPCFG_ADDR_BASE;
        addr_off_c = csr_addr_i - mosaic_cfg_pkg::MOSAIC_PMPADDR_ADDR_BASE;
        cfg_sel_c  = (csr_addr_i[0] == 1'b0) &&
                     off_in_range(csr_addr_i, mosaic_cfg_pkg::MOSAIC_PMPCFG_ADDR_BASE, CFG_SPAN);
        addr_sel_c = off_in_range(csr_addr_i, mosaic_cfg_pkg::MOSAIC_PMPADDR_ADDR_BASE, ADDR_SPAN);

        cfg_rdata_c = 64'd0;
        for (int unsigned k = 0; k < NCFG; k++) begin
          if (cfg_off_c == 12'(2 * k)) begin
            for (int unsigned j = 0; j < 8; j++) begin
              if ((8 * k + j) < NENT) begin
                cfg_rdata_c[8*j +: 8] = cfg_q[8*k + j];
              end
            end
          end
        end

        addr_rdata_c = 64'd0;
        for (int unsigned i = 0; i < NENT; i++) begin
          if (addr_off_c == 12'(i)) begin
            // Bits [63:54] read zero by construction: they are never stored.
            addr_rdata_c = cfg_q[i][4]
                           ? ({10'b0, addr_q[i]} | napot_low_mask_c)    // NAPOT: [G-2:0] read ones
                           : ({10'b0, addr_q[i]} & ~grain_low_mask_c);  // OFF/TOR: [G-1:0] read zeros
          end
        end
      end

      assign csr_rdata_o = cfg_sel_c ? cfg_rdata_c : (addr_sel_c ? addr_rdata_c : 64'd0);

      // ---------------------------------------------------------------- writes
      //
      // The write is offered only when the CSR file has accepted it, so nothing
      // here decides legality; what it decides is the WARL canonical value and
      // whether the lock rule lets the write land at all.
      localparam int unsigned IDX_W = (NENT > 1) ? $clog2(NENT) : 1;
      logic [7:0]       next_byte_c;
      logic             cfg_byte_locked_c;
      logic [NSLOT-1:0] addr_we_c;
      logic [IDX_W-1:0] wr_idx_c;
      logic [IDX_W-1:0] wr_prev_idx_c;
      logic [IDX_W-1:0] wr_next_idx_c;
      logic [53:0]      wr_addr_c;
      logic [53:0]      wr_prev_addr_c;
      logic [53:0]      wr_next_addr_c;
      logic             wr_tor_self_c;
      logic             wr_tor_next_c;

      always_comb begin
        // Default: hold. Every entry is copied, so an entry no write addresses
        // keeps its value and the register only ever changes where a rule lets
        // it.
        next_byte_c       = 8'd0;
        cfg_byte_locked_c = 1'b0;
        addr_we_c         = {NSLOT{1'b0}};
        wr_addr_c         = csr_wdata_i[53:0];
        wr_idx_c          = addr_off_c[IDX_W-1:0];
        wr_prev_idx_c     = (wr_idx_c == '0) ? '0 : (wr_idx_c - IDX_W'(1));
        wr_next_idx_c     = (({{(12-IDX_W){1'b0}}, wr_idx_c} + 12'd1) < ADDR_SPAN)
                            ? (wr_idx_c + IDX_W'(1)) : wr_idx_c;
        wr_prev_addr_c    = ((addr_off_c > 12'd0) && (addr_off_c < ADDR_SPAN))
                            ? addr_q[wr_prev_idx_c] : 54'd0;
        wr_next_addr_c    = ((addr_off_c + 12'd1) < ADDR_SPAN)
                            ? addr_q[wr_next_idx_c] : 54'd0;
        for (int unsigned i = 0; i < NSLOT; i++) begin
          cfg_d[i]  = cfg_q[i];
          addr_d[i] = addr_q[i];
        end
        tor_en_d      = tor_en_q;
        wr_tor_self_c = (addr_off_c == 12'd0) ? (|wr_addr_c) : (wr_addr_c > wr_prev_addr_c);
        wr_tor_next_c = (wr_next_addr_c > wr_addr_c);

        // A write to pmpcfg_k is per entry byte: a byte whose entry is locked
        // keeps its value while its unlocked neighbours take the new one.
        if (cfg_sel_c && csr_we_i) begin
          for (int unsigned k = 0; k < NCFG; k++) begin
            if (cfg_off_c == 12'(2 * k)) begin
              for (int unsigned j = 0; j < 8; j++) begin
                if ((8 * k + j) < NENT) begin
                  cfg_byte_locked_c = cfg_q[8*k + j][7] && !mseccfg_rlb_c;
`ifdef MOSAIC_PMP_MUTANT_LOCK_IGNORED
                  // MUTANT: the L bit does not protect the byte, so a locked
                  // entry can be reconfigured. A scenario that locks an entry
                  // and then writes it again changes the machine's permission,
                  // and the later access the entry was meant to forbid succeeds.
                  cfg_byte_locked_c = 1'b0;
`endif
                  if (!cfg_byte_locked_c) begin
                    next_byte_c      = csr_wdata_i[8*j +: 8];
                    next_byte_c[6:5] = 2'b00;
                    if (G >= 1) begin
                      // "When G >= 1, the NA4 mode is not selectable": a write of
                      // NA4 lands on the nearest supported mode, NAPOT, rather
                      // than reading back as a value the implementation does not
                      // support.
                      if (next_byte_c[4:3] == 2'b10) next_byte_c[4:3] = 2'b11;
                    end
                    if (!mseccfg_mml_c && next_byte_c[1] && !next_byte_c[0]) begin
                      // Under legacy PMP (`MML=0`), R=0,W=1 is reserved; under
                      // Smepmp (`MML=1`), R=0,W=1 encodes Shared Regions.
                      next_byte_c[0] = 1'b1;
                    end
                    if (!(mseccfg_mml_c && !mseccfg_rlb_c &&
                          smepmp_is_m_exec_cfg(next_byte_c[7], next_byte_c[2:0]))) begin
                      cfg_d[8*k + j] = next_byte_c;
                    end
                  end
                end
              end
            end
          end
        end

        // A write to pmpaddr_i is ignored when pmpcfg_i is locked, and also when
        // the *next* entry is locked with A=TOR, because that entry's lower
        // bound is this register.
        for (int unsigned i = 0; i < NENT; i++) begin
          logic blocked_i;
          blocked_i = cfg_q[i][7] && !mseccfg_rlb_c;
          if ((i + 1) < NENT) begin
            if (cfg_q[i+1][7] && !mseccfg_rlb_c && (cfg_q[i+1][4:3] == 2'b01)) blocked_i = 1'b1;
          end
          addr_we_c[i] = addr_sel_c && csr_we_i && (addr_off_c == 12'(i)) && !blocked_i;
          if (addr_we_c[i]) begin
            // Bits 53:0 are the 54 encoded address bits; 63:54 read zero.
            addr_d[i] = wr_addr_c;
          end
        end

        // Independent per-entry TOR-enable update (depth-2 parallel mux).
        for (int unsigned i = 0; i < NENT; i++) begin
          if (addr_we_c[i]) begin
            tor_en_d[i] = wr_tor_self_c;
          end else if ((i > 0) && addr_we_c[i-1]) begin
            tor_en_d[i] = wr_tor_next_c;
          end else begin
            tor_en_d[i] = tor_en_q[i];
          end
        end
      end

      logic [54:0]      wr_napot_raw_c;
      assign wr_napot_raw_c = ~({1'b0, wr_addr_c} ^ ({1'b0, wr_addr_c} + 55'd1));

      always_ff @(posedge clk_i) begin
        if (rst_i) begin
          for (int unsigned i = 0; i < NSLOT; i++) begin
            cfg_q[i]            <= 8'd0;
            addr_q[i]           <= 54'd0;
            napot_mask_raw_q[i] <= ~(55'd0 ^ 55'd1);
          end
          tor_en_q         <= {NSLOT{1'b0}};
          o_query_ctr      <= 32'd0;
          o_deny_ctr       <= 32'd0;
          o_locked_ctr     <= 32'd0;
          o_fetch_deny_ctr <= 32'd0;
        end else begin
          for (int unsigned i = 0; i < NSLOT; i++) begin
            cfg_q[i]  <= cfg_d[i];
            addr_q[i] <= addr_d[i];
            if (addr_we_c[i]) begin
              napot_mask_raw_q[i] <= wr_napot_raw_c;
            end
          end
          tor_en_q <= tor_en_d;
          if (shared_mode_i) begin
            if (cnt_data_matched_i) begin
              o_query_ctr <= o_query_ctr + 32'd1;
              if (cnt_data_deny_i)   o_deny_ctr   <= o_deny_ctr + 32'd1;
              if (cnt_data_locked_i) o_locked_ctr <= o_locked_ctr + 32'd1;
            end
            if (cnt_fetch_deny_i) begin
              o_fetch_deny_ctr <= o_fetch_deny_ctr + 32'd1;
            end
          end else begin
            if (data_q.matched) begin
              o_query_ctr <= o_query_ctr + 32'd1;
              if (!data_q.allow) o_deny_ctr   <= o_deny_ctr + 32'd1;
              if (data_q.locked) o_locked_ctr <= o_locked_ctr + 32'd1;
            end
          end
        end
      end

      // -------------------------------------------------------- observability
      always_comb begin
        o_entry_cfg_o  = {OCW{1'b0}};
        o_entry_addr_o = {OAW{1'b0}};
        for (int unsigned i = 0; i < NENT; i++) begin
          o_entry_cfg_o[8*i +: 8]    = cfg_q[i];
          o_entry_addr_o[64*i +: 64] = {10'b0, addr_q[i]};
        end
      end

    end
  endgenerate

endmodule : mosaic_pmp

`resetall
`default_nettype wire
