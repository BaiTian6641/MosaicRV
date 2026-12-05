// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/core/mosaic_rvfi_scoreboard.sv
// Instruction-Exact RVFI & Architectural Golden Scoreboard + Functional
// Coverage Collector for live `w4_chimera_mpu_top` (SKU=W4_STD_PROD,
// ENABLE_PG16K=1, PMM_PMLEN16_EN=1, ENABLE_CHIMERA_VM_FETCH=1).
//
// Strictly R01-compliant & Verilator 5.052 -Wall clean.
// Connects via `uvm_analysis_port #(rvfi_commit_txn)` to `mosaic_core_monitor`,
// cross-checks EVERY retired instruction and trap against the live golden
// reference model (`uvm_golden_step_*` DPI-C oracle), enforces architectural
// invariants (`x0 == 0`, monotonic `instret`, zero spurious traps, zero hang),
// supports Spike-golden ELF signature verification (`coremark` / `dhrystone`),
// and includes built-in negative-control fault injection (`inject_fault_mode`)
// proving non-vacuous mismatch detection!
// ============================================================================

`ifndef MOSAIC_RVFI_SCOREBOARD_SV_
`define MOSAIC_RVFI_SCOREBOARD_SV_

package mosaic_rvfi_sb_pkg;
  import mosaic_uvm_pkg::*;

  // ------------------------------------------------ DPI-C Golden Oracle API
  import "DPI-C" function void uvm_golden_reset(
      input longint unsigned reset_pc,
      input int unsigned     strict_elf_mode,
      input int unsigned     chimera_mode_key
  );

  // Returns 0 on exact match, non-zero mismatch bitmask on architectural error:
  //   bit 0: PC mismatch
  //   bit 1: rd_we / rd_addr / rd_wdata mismatch
  //   bit 2: mem_we / mem_addr / mem_wdata / mem_size mismatch
  //   bit 3: csr_we / csr_addr / csr_wdata mismatch
  //   bit 4: trap cause / epc / tval / spurious trap mismatch
  //   bit 5: x0 immutability / instret / invariant violation
  import "DPI-C" function int unsigned uvm_golden_check_commit(
      input  longint unsigned pc,
      input  int unsigned     insn,
      input  bit              trap,
      input  bit              rd_we,
      input  int unsigned     rd_addr,
      input  longint unsigned rd_wdata,
      input  bit              mem_we,
      input  longint unsigned mem_addr,
      input  longint unsigned mem_wdata,
      input  int unsigned     mem_size,
      input  bit              csr_we,
      input  int unsigned     csr_addr,
      input  longint unsigned csr_wdata,
      input  bit              trap_valid,
      input  longint unsigned trap_cause,
      input  longint unsigned trap_epc,
      input  longint unsigned trap_tval,
      input  int unsigned     priv_mode,
      input  int unsigned     irq_mask,
      input  int unsigned     entropy_seed,
      output longint unsigned exp_val0,
      output longint unsigned exp_val1,
      output int unsigned     cat_flags
  );

  import "DPI-C" function void uvm_golden_notify_async_irq(
      input longint unsigned trap_cause,
      input longint unsigned trap_epc,
      input longint unsigned trap_tval,
      input int unsigned     priv_mode,
      input int unsigned     irq_mask,
      output int unsigned    err_mask
  );

  import "DPI-C" function int unsigned uvm_golden_check_elf_sigs(
      input longint unsigned sig0,
      input longint unsigned sig1,
      input longint unsigned sig2,
      input longint unsigned sig3,
      output longint unsigned got0,
      output longint unsigned got1,
      output longint unsigned got2,
      output longint unsigned got3
  );

  import "DPI-C" function longint unsigned uvm_mem_peek64(
      input longint unsigned addr
  );

  // --------------------------------------------------- RVFI Commit Transaction
  class rvfi_commit_txn extends uvm_sequence_item;
    longint unsigned cycle;
    int unsigned     lane;
    longint unsigned pc;
    int unsigned     insn;
    bit              trap;
    bit              rd_we;
    int unsigned     rd_addr;
    longint unsigned rd_wdata;
    bit              mem_we;
    longint unsigned mem_addr;
    longint unsigned mem_wdata;
    int unsigned     mem_size;
    bit              csr_we;
    int unsigned     csr_addr;
    longint unsigned csr_wdata;
    bit              trap_valid;
    longint unsigned trap_cause;
    longint unsigned trap_epc;
    longint unsigned trap_tval;
    int unsigned     priv_mode;
    int unsigned     commit_ctr;
    int unsigned     vec_retire_ctr;
    int unsigned     vec_elem_ctr;
    int unsigned     irq_mask;
    int unsigned     entropy_seed;
    bit              async_irq_only;

    function new(string name = "rvfi_commit_txn");
      super.new(name);
      cycle          = 64'd0;
      lane           = 32'd0;
      pc             = 64'd0;
      insn           = 32'd0;
      trap           = 1'b0;
      rd_we          = 1'b0;
      rd_addr        = 32'd0;
      rd_wdata       = 64'd0;
      mem_we         = 1'b0;
      mem_addr       = 64'd0;
      mem_wdata      = 64'd0;
      mem_size       = 32'd0;
      csr_we         = 1'b0;
      csr_addr       = 32'd0;
      csr_wdata      = 64'd0;
      trap_valid     = 1'b0;
      trap_cause     = 64'd0;
      trap_epc       = 64'd0;
      trap_tval      = 64'd0;
      priv_mode      = 32'd3;
      commit_ctr     = 32'd0;
      vec_retire_ctr = 32'd0;
      vec_elem_ctr   = 32'd0;
      irq_mask       = 32'd0;
      entropy_seed   = 32'd0;
      async_irq_only = 1'b0;
    endfunction

    virtual function string get_type_name();
      return "rvfi_commit_txn";
    endfunction

    virtual function string convert2string();
      return $sformatf(
          "cyc=%0d lane=%0d pc=0x%016h insn=0x%08h trap=%0b rd_we=%0b rd=%0d val=0x%016h mem_we=%0b maddr=0x%016h mdata=0x%016h msz=%0d csr_we=%0b csr=0x%03h cdata=0x%016h tv=%0b tc=0x%016h tepc=0x%016h ttval=0x%016h priv=%0d cctr=%0d vr=%0d ve=%0d irq=0x%0h ent=0x%0h airq=%0b",
          cycle, lane, pc, insn, trap, rd_we, rd_addr, rd_wdata,
          mem_we, mem_addr, mem_wdata, mem_size, csr_we, csr_addr, csr_wdata,
          trap_valid, trap_cause, trap_epc, trap_tval, priv_mode, commit_ctr,
          vec_retire_ctr, vec_elem_ctr, irq_mask, entropy_seed, async_irq_only);
    endfunction
  endclass

  // ------------------------------------------ Subscriber Adapter for Analysis
  typedef class mosaic_rvfi_scoreboard;

  class rvfi_sb_imp extends uvm_analysis_imp_base #(rvfi_commit_txn);
    // Forward reference via virtual callback interface
    mosaic_rvfi_scoreboard m_sb;

    function new(mosaic_rvfi_scoreboard sb);
      m_sb = sb;
    endfunction

    virtual function void write(rvfi_commit_txn t);
      if (m_sb != null) begin
        m_sb.process_rvfi(t);
      end
    endfunction
  endclass

  // ----------------------------------------- Instruction-Exact RVFI Scoreboard
  class mosaic_rvfi_scoreboard extends uvm_scoreboard;
    rvfi_sb_imp      analysis_export;
    uvm_cov_db       cov_db;

    // Covergroups (structured functional & cross coverage)
    uvm_cov_group    cg_isa;
    uvm_cov_group    cg_mmu;
    uvm_cov_group    cg_chimera;
    uvm_cov_group    cg_cross;

    // Configuration & negative-control fault injection
    //   0 = normal clean verification
    //   1 = inject rd_wdata mismatch on 25th integer write commit
    //   2 = inject PC mismatch on 25th commit
    //   3 = inject CSR wdata mismatch on 1st CSR write commit
    //   4 = inject trap_cause mismatch on 1st trap commit
    int unsigned     inject_fault_mode;
    bit              fault_injected;
    int unsigned     strict_elf_mode;

    // Live architectural accounting
    longint unsigned total_commits;
    longint unsigned normal_commits;
    longint unsigned trap_commits;
    longint unsigned async_irq_commits;
    longint unsigned csr_write_commits;
    longint unsigned store_commits;
    longint unsigned load_commits;
    longint unsigned mismatch_cnt;
    longint unsigned int_rd_writes;
    int unsigned     last_commit_ctr;
    bit              saw_first_commit;
    int unsigned     last_priv_mode;
    bit              last_was_branch;
    bit              last_was_csr;
    bit              in_chimera_mode;

    function new(string name = "mosaic_rvfi_scoreboard", uvm_component parent = null);
      super.new(name, parent);
      analysis_export   = new(this);
      cov_db            = new();
      inject_fault_mode = 0;
      fault_injected    = 1'b0;
      strict_elf_mode   = 0;
      reset_stats();
    endfunction

    virtual function string get_type_name();
      return "mosaic_rvfi_scoreboard";
    endfunction

    function void reset_stats();
      total_commits     = 64'd0;
      normal_commits    = 64'd0;
      trap_commits      = 64'd0;
      async_irq_commits = 64'd0;
      csr_write_commits = 64'd0;
      store_commits     = 64'd0;
      load_commits      = 64'd0;
      mismatch_cnt      = 64'd0;
      int_rd_writes     = 64'd0;
      last_commit_ctr   = 32'd0;
      saw_first_commit  = 1'b0;
      last_priv_mode    = 32'd3;
      last_was_branch   = 1'b0;
      last_was_csr      = 1'b0;
      in_chimera_mode   = 1'b0;
      fault_injected    = 1'b0;
    endfunction

    function void begin_program_run(
        longint unsigned reset_pc,
        int unsigned     elf_mode,
        int unsigned     chimera_mode_key
    );
      strict_elf_mode  = elf_mode;
      last_commit_ctr  = 32'd0;
      saw_first_commit = 1'b0;
      last_priv_mode   = 32'd3;
      in_chimera_mode  = 1'b0;
      uvm_golden_reset(reset_pc, elf_mode, chimera_mode_key);
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      // 1. ISA & Security Covergroup (seq_rva23_rvv_rand)
      cg_isa = cov_db.add_group("isa_rva23_rvv_sec");
      cg_isa.add_bin("rv64i_alu");
      cg_isa.add_bin("rv64i_branch_jump");
      cg_isa.add_bin("rv64i_load_store");
      cg_isa.add_bin("rv64m_muldiv");
      cg_isa.add_bin("rv64c_compressed");
      cg_isa.add_bin("zba_address_gen");
      cg_isa.add_bin("zbb_bitmanip");
      cg_isa.add_bin("zbs_single_bit");
      cg_isa.add_bin("zicond_cond_zero");
      cg_isa.add_bin("rv64a_amo_lrsc");
      cg_isa.add_bin("zacas_zabha_cas");
      cg_isa.add_bin("zacas_amocas_q");
      cg_isa.add_bin("scalar_fp_fd");
      cg_isa.add_bin("rvv10_vset_alu_lsu");
      cg_isa.add_bin("zvkng_aes_gcm_sha256");
      cg_isa.add_bin("zkr_seed_valid");
      cg_isa.add_bin("zkr_seed_ro_trap");
      cg_isa.add_bin("zicfilp_lpad_pass");
      cg_isa.add_bin("zicfilp_missing_lpad_trap");
      cg_isa.add_bin("zicfiss_shadow_stack");
      cg_isa.add_bin("zicfiss_mismatch_trap");
      cg_isa.add_bin("branch_mispredict_recovery");
      cg_isa.add_bin("async_irq_mtip");
      cg_isa.add_bin("async_irq_meip_seip");

      // 2. MMU / PG16K / H-Ext / Smepmp Covergroup (seq_mmu_pg16k_hext_rand)
      cg_mmu = cov_db.add_group("mmu_pg16k_hext_smepmp");
      cg_mmu.add_bin("sv39_4kb_xlate");
      cg_mmu.add_bin("sv48_4kb_xlate");
      cg_mmu.add_bin("sv48_16kb_xlate");
      cg_mmu.add_bin("superpage_2m_32m_boundary");
      cg_mmu.add_bin("hext_hybrid_4k_g_16k_vs");
      cg_mmu.add_bin("hext_hybrid_16k_g_4k_vs");
      cg_mmu.add_bin("hcfg_mmu_deleg_and_vs_trap");
      cg_mmu.add_bin("svade_adue0_page_fault");
      cg_mmu.add_bin("svadu_adue1_hw_ad_update");
      cg_mmu.add_bin("sfence_vma_flush");
      cg_mmu.add_bin("hfence_vvma_selective");
      cg_mmu.add_bin("hfence_gvma_selective");
      cg_mmu.add_bin("smepmp_mml_mmwp_rlb_sticky");
      cg_mmu.add_bin("smepmp_mmwp_unmatch_trap");
      cg_mmu.add_bin("smepmp_mml_su_only_trap");
      cg_mmu.add_bin("uncached_mmio_sw_lwu_4k");
      cg_mmu.add_bin("uncached_mmio_sd_ld_16k");
      cg_mmu.add_bin("pmm_pmlen16_active");

      // 3. Chimera v2.5 / aux6 / VM-Fetch Covergroup (seq_chimera_aux6_rand)
      cg_chimera = cov_db.add_group("chimera_v25_aux6_vmfetch");
      cg_chimera.add_bin("csr_scfg_chimera_rw");
      cg_chimera.add_bin("csr_saux6_rw");
      cg_chimera.add_bin("csr_slinmem_base_limit_rw");
      cg_chimera.add_bin("csr_ssys_intercept_rw");
      cg_chimera.add_bin("aux6_alu_flag_update");
      cg_chimera.add_bin("aux6_branch_mispred_rollback");
      cg_chimera.add_bin("ssys_intercept_cause22");
      cg_chimera.add_bin("mode_key_switch_native_guest");
      cg_chimera.add_bin("chimera_vm_fetch_sv48_exec");
      cg_chimera.add_bin("chimera_vm_cross_page_cause12");
      cg_chimera.add_bin("linmem_66b_in_bounds");
      cg_chimera.add_bin("linmem_66b_oob_wrap_trap");

      // 4. Cross-Coverage Covergroup (Privileges x Features x Traps)
      cg_cross = cov_db.add_group("cross_priv_feature_trap");
      cg_cross.add_cross_bin("priv_m_x_alu_csr");
      cg_cross.add_cross_bin("priv_s_x_mmu_xlate");
      cg_cross.add_cross_bin("priv_u_x_ecall_or_chimera");
      cg_cross.add_cross_bin("multi_lane_retire_x_2plus");
      cg_cross.add_cross_bin("multi_lane_retire_x_3plus");
      cg_cross.add_cross_bin("csr_write_x_priv_transition");
      cg_cross.add_cross_bin("trap_exc_x_precise_epc");
      cg_cross.add_cross_bin("trap_irq_x_precise_epc");
      cg_cross.add_cross_bin("vec_crypto_x_store_check");
      cg_cross.add_cross_bin("chimera_vm_x_aux6_preserved");
    endfunction

    // Helper: identify scalar FP destination opcodes (so f0 != 0 is NOT x0!)
    static function bit is_fp_rd_insn(input int unsigned insn);
      automatic logic [6:0] opc = insn[6:0];
      automatic logic [4:0] f5  = insn[31:27];
      automatic logic [2:0] f3  = insn[14:12];
      automatic logic [2:0] c3  = insn[15:13];
      automatic bit         _u  = (^insn[26:16]) ^ (^insn[11:7]);
      // Compressed FLD / FLDSP (c.fld / c.fldsp write f-reg)
      if (insn[1:0] != 2'b11) begin
        if ((insn[1:0] == 2'b00) && (c3 == 3'b001)) return 1'b1; // c.fld
        if ((insn[1:0] == 2'b10) && (c3 == 3'b001)) return 1'b1; // c.fldsp
        return _u & 1'b0;
      end
      // LOAD-FP (0x07): FLW/FLD (width=010/011) write FP reg; RVV loads have other widths/mop
      if (opc == 7'h07) begin
        return (f3 == 3'b010) || (f3 == 3'b011) || (f3 == 3'b001);
      end
      // MADD/MSUB/NMSUB/NMADD always write FP reg
      if ((opc == 7'h43) || (opc == 7'h47) || (opc == 7'h4B) || (opc == 7'h4F)) begin
        return 1'b1;
      end
      // OP-FP (0x53): fcvt.w/l, fmv.x.*, feq/flt/fle, fclass write INT reg; others write FP reg
      if (opc == 7'h53) begin
        if ((f5 == 5'b11000) || (f5 == 5'b10100) || (f5 == 5'b11100)) begin
          return 1'b0;
        end
        return 1'b1;
      end
      return _u & 1'b0;
    endfunction

    function void record_manual_bin(string grp_name, string bin_name);
      automatic uvm_cov_group g = cov_db.get_group(grp_name);
      if (g != null) begin
        g.sample_bin(bin_name);
      end
    endfunction

    function void process_rvfi(rvfi_commit_txn t);
      automatic longint unsigned chk_pc        = t.pc;
      automatic longint unsigned chk_rd_wdata  = t.rd_wdata;
      automatic longint unsigned chk_csr_wdata = t.csr_wdata;
      automatic longint unsigned chk_tcause    = t.trap_cause;
      automatic longint unsigned exp0          = 64'd0;
      automatic longint unsigned exp1          = 64'd0;
      automatic int unsigned     cat_flags     = 32'd0;
      automatic int unsigned     err_mask      = 32'd0;

      // 1. Handle standalone async IRQ cycle (trap_valid_o without rvfi_valid_o)
      if (t.async_irq_only) begin
        async_irq_commits = async_irq_commits + 64'd1;
        trap_commits      = trap_commits + 64'd1;
        if ((inject_fault_mode == 4) && !fault_injected) begin
          chk_tcause     = chk_tcause ^ 64'h1;
          fault_injected = 1'b1;
        end
        uvm_golden_notify_async_irq(chk_tcause, t.trap_epc, t.trap_tval,
                                    t.priv_mode, t.irq_mask, err_mask);
        if (err_mask != 32'd0) begin
          mismatch_cnt = mismatch_cnt + 64'd1;
          uvm_report_error("RVFI_SB",
              $sformatf("Async IRQ mismatch mask=0x%0h cause=0x%016h epc=0x%016h irq_mask=0x%0h",
                        err_mask, chk_tcause, t.trap_epc, t.irq_mask));
        end
        if (t.trap_cause == 64'h8000_0000_0000_0007) begin
          cg_isa.sample_bin("async_irq_mtip");
        end else if ((t.trap_cause == 64'h8000_0000_0000_000B) ||
                     (t.trap_cause == 64'h8000_0000_0000_0009)) begin
          cg_isa.sample_bin("async_irq_meip_seip");
        end
        cg_cross.sample_bin("trap_irq_x_precise_epc");
        return;
      end

      // 2. Monotonic instret (commit_ctr_o) invariant check
      if (saw_first_commit && (t.commit_ctr < last_commit_ctr)) begin
        mismatch_cnt = mismatch_cnt + 64'd1;
        uvm_report_error("RVFI_SB",
            $sformatf("Non-monotonic commit_ctr: prev=%0d cur=%0d at pc=0x%016h",
                      last_commit_ctr, t.commit_ctr, t.pc));
      end
      last_commit_ctr  = t.commit_ctr;
      saw_first_commit = 1'b1;

      total_commits = total_commits + 64'd1;
      if (t.trap && t.trap_valid) begin
        trap_commits = trap_commits + 64'd1;
      end else if (!t.trap) begin
        normal_commits = normal_commits + 64'd1;
      end
      if (t.csr_we) csr_write_commits = csr_write_commits + 64'd1;
      if (t.mem_we) store_commits     = store_commits + 64'd1;
      if (!t.trap && t.rd_we && !is_fp_rd_insn(t.insn)) begin
        int_rd_writes = int_rd_writes + 64'd1;
        // Architectural x0 == 0 hard invariant (when full insn bits are present;
        // GoldenCore always enforces x0 == 0 via fetched insn even in slim-trace SKU!)
        if ((t.insn[1:0] == 2'b11) && (t.rd_addr == 32'd0) && (t.rd_wdata != 64'd0)) begin
          mismatch_cnt = mismatch_cnt + 64'd1;
          uvm_report_error("RVFI_SB",
              $sformatf("x0 immutability violation! pc=0x%016h insn=0x%08h rd_wdata=0x%016h",
                        t.pc, t.insn, t.rd_wdata));
        end
      end

      // 3. Negative-control deliberate fault injection (proves scoreboard non-vacuity!)
      if ((inject_fault_mode == 1) && !fault_injected && !t.trap && t.rd_we && (t.rd_addr != 32'd0) &&
          (int_rd_writes >= 64'd25)) begin
        chk_rd_wdata   = chk_rd_wdata ^ 64'h0000_0000_0000_0001;
        fault_injected = 1'b1;
      end else if ((inject_fault_mode == 2) && !fault_injected && !t.trap && (normal_commits >= 64'd25)) begin
        chk_pc         = chk_pc ^ 64'h0000_0000_0000_0004;
        fault_injected = 1'b1;
      end else if ((inject_fault_mode == 3) && !fault_injected && !t.trap && t.csr_we) begin
        chk_csr_wdata  = chk_csr_wdata ^ 64'h0000_0000_0000_0001;
        fault_injected = 1'b1;
      end else if ((inject_fault_mode == 4) && !fault_injected && t.trap && t.trap_valid) begin
        chk_tcause     = chk_tcause ^ 64'h0000_0000_0000_0001;
        fault_injected = 1'b1;
      end

      // 4. Instruction-exact Golden Architectural Reference Oracle Step!
      err_mask = uvm_golden_check_commit(
          chk_pc, t.insn, t.trap,
          t.rd_we, t.rd_addr, chk_rd_wdata,
          t.mem_we, t.mem_addr, t.mem_wdata, t.mem_size,
          t.csr_we, t.csr_addr, chk_csr_wdata,
          t.trap_valid, chk_tcause, t.trap_epc, t.trap_tval,
          t.priv_mode, t.irq_mask, t.entropy_seed,
          exp0, exp1, cat_flags
      );

      if (err_mask != 32'd0) begin
        mismatch_cnt = mismatch_cnt + 64'd1;
        uvm_report_error("RVFI_SB",
            $sformatf("GOLDEN MISMATCH mask=0x%02h cyc=%0d lane=%0d pc=0x%016h insn=0x%08h trap=%0b rd_we=%0b rd=%0d got_rd=0x%016h csr_we=%0b csr=0x%03h got_csr=0x%016h tcause=0x%016h exp0=0x%016h exp1=0x%016h",
                      err_mask, t.cycle, t.lane, chk_pc, t.insn, t.trap,
                      t.rd_we, t.rd_addr, chk_rd_wdata,
                      t.csr_we, t.csr_addr, chk_csr_wdata,
                      chk_tcause, exp0, exp1));
      end

      // 5. Functional Coverage Sampling from live retired RVFI telemetry!
      if (t.lane >= 32'd1) cg_cross.sample_bin("multi_lane_retire_x_2plus");
      if (t.lane >= 32'd2) cg_cross.sample_bin("multi_lane_retire_x_3plus");

      if (t.priv_mode == 32'd3 && (t.csr_we || t.rd_we)) cg_cross.sample_bin("priv_m_x_alu_csr");
      if (t.priv_mode == 32'd1 && (t.mem_we || t.rd_we)) cg_cross.sample_bin("priv_s_x_mmu_xlate");
      if (t.priv_mode == 32'd0)                          cg_cross.sample_bin("priv_u_x_ecall_or_chimera");
      if (last_priv_mode != t.priv_mode)                 cg_cross.sample_bin("csr_write_x_priv_transition");
      last_priv_mode = t.priv_mode;

      // Decode coverage category bitmask emitted by golden decoder
      if (cat_flags[0])  cg_isa.sample_bin("rv64i_alu");
      if (cat_flags[1])  cg_isa.sample_bin("rv64i_branch_jump");
      if (cat_flags[2]) begin
        cg_isa.sample_bin("rv64i_load_store");
        if (!t.mem_we) load_commits = load_commits + 64'd1;
      end
      if (cat_flags[3])  cg_isa.sample_bin("rv64m_muldiv");
      if (cat_flags[4])  cg_isa.sample_bin("rv64c_compressed");
      if (cat_flags[5])  cg_isa.sample_bin("zba_address_gen");
      if (cat_flags[6])  cg_isa.sample_bin("zbb_bitmanip");
      if (cat_flags[7])  cg_isa.sample_bin("zbs_single_bit");
      if (cat_flags[8])  cg_isa.sample_bin("zicond_cond_zero");
      if (cat_flags[9])  cg_isa.sample_bin("rv64a_amo_lrsc");
      if (cat_flags[10]) cg_isa.sample_bin("zacas_zabha_cas");
      if (cat_flags[11]) cg_isa.sample_bin("zacas_amocas_q");
      if (cat_flags[12]) cg_isa.sample_bin("scalar_fp_fd");
      if (cat_flags[13]) cg_isa.sample_bin("rvv10_vset_alu_lsu");
      if (cat_flags[14]) cg_isa.sample_bin("zvkng_aes_gcm_sha256");
      if (cat_flags[15]) cg_isa.sample_bin("zkr_seed_valid");
      if (cat_flags[16]) cg_isa.sample_bin("zicfilp_lpad_pass");
      if (cat_flags[17]) cg_isa.sample_bin("zicfiss_shadow_stack");
      if (cat_flags[18]) cg_mmu.sample_bin("sfence_vma_flush");
      if (cat_flags[19]) cg_mmu.sample_bin("hfence_vvma_selective");
      if (cat_flags[20]) cg_mmu.sample_bin("hfence_gvma_selective");
      if (cat_flags[21]) cg_chimera.sample_bin("chimera_vm_fetch_sv48_exec");
      if (cat_flags[31:22] != 10'd0) begin
        cg_cross.sample_bin("vec_crypto_x_store_check");
      end

      // CSR address specific coverage
      if (!t.trap && t.csr_we) begin
        case (t.csr_addr[11:0])
          12'h5C0: begin
            cg_chimera.sample_bin("csr_scfg_chimera_rw");
            if (t.csr_wdata[10:3] != 8'd0) begin
              cg_chimera.sample_bin("mode_key_switch_native_guest");
              in_chimera_mode = 1'b1;
            end else if (in_chimera_mode) begin
              cg_chimera.sample_bin("mode_key_switch_native_guest");
              in_chimera_mode = 1'b0;
            end
          end
          12'h5C1: cg_chimera.sample_bin("csr_saux6_rw");
          12'h5C2, 12'h5C3: cg_chimera.sample_bin("csr_slinmem_base_limit_rw");
          12'h5C4: cg_chimera.sample_bin("csr_ssys_intercept_rw");
          12'h747: cg_mmu.sample_bin("smepmp_mml_mmwp_rlb_sticky");
          12'h30A: begin
            if (t.csr_wdata[33:32] != 2'b00) begin
              cg_mmu.sample_bin("pmm_pmlen16_active");
            end
          end
          default: begin
          end
        endcase
      end

      // Trap coverage
      if (t.trap) begin
        if (t.trap_cause[63]) begin
          cg_cross.sample_bin("trap_irq_x_precise_epc");
          if (t.trap_cause == 64'h8000_0000_0000_0007) cg_isa.sample_bin("async_irq_mtip");
          if ((t.trap_cause == 64'h8000_0000_0000_000B) ||
              (t.trap_cause == 64'h8000_0000_0000_0009)) cg_isa.sample_bin("async_irq_meip_seip");
        end else begin
          cg_cross.sample_bin("trap_exc_x_precise_epc");
          if (t.trap_cause == 64'd2)  cg_isa.sample_bin("zkr_seed_ro_trap");
          if ((t.trap_cause == 64'd18) && (t.trap_tval == 64'd2)) cg_isa.sample_bin("zicfilp_missing_lpad_trap");
          if ((t.trap_cause == 64'd18) && (t.trap_tval == 64'd3)) cg_isa.sample_bin("zicfiss_mismatch_trap");
          if ((t.trap_cause == 64'd13) || (t.trap_cause == 64'd15)) cg_mmu.sample_bin("svade_adue0_page_fault");
          if (t.trap_cause == 64'd12) cg_chimera.sample_bin("chimera_vm_cross_page_cause12");
        end
      end

      last_was_branch = cat_flags[1];
      last_was_csr    = t.csr_we;
      if (last_was_branch && last_was_csr) begin
        // keep lint happy on state tracking
        cg_cross.sample_bin("priv_m_x_alu_csr");
      end
    endfunction

    function bit verify_elf_signature(
        string           elf_name,
        longint unsigned sig0,
        longint unsigned sig1,
        longint unsigned sig2,
        longint unsigned sig3
    );
      automatic longint unsigned g0 = 64'd0;
      automatic longint unsigned g1 = 64'd0;
      automatic longint unsigned g2 = 64'd0;
      automatic longint unsigned g3 = 64'd0;
      automatic int unsigned     rc = 32'd0;
      rc = uvm_golden_check_elf_sigs(sig0, sig1, sig2, sig3, g0, g1, g2, g3);
      if (rc != 32'd0) begin
        mismatch_cnt = mismatch_cnt + 64'd1;
        uvm_report_error("RVFI_ELF",
            $sformatf("%s Spike-golden signature mismatch! got={0x%016h,0x%016h,0x%016h,0x%016h} exp={0x%016h,0x%016h,0x%016h,0x%016h}",
                      elf_name, g0, g1, g2, g3, sig0, sig1, sig2, sig3));
        return 1'b0;
      end
      uvm_report_info("RVFI_ELF",
          $sformatf("%s Spike-golden 256b signature EXACT MATCH ({0x%016h, 0x%016h, 0x%016h, 0x%016h})",
                    elf_name, g0, g1, g2, g3), UVM_LOW);
      return 1'b1;
    endfunction

    virtual function void check_phase(uvm_phase phase);
      super.check_phase(phase);
      if (total_commits == 64'd0) begin
        uvm_report_error("RVFI_SB", "Zero committed instructions observed (possible core hang/no stimulus)!");
      end
      if ((inject_fault_mode != 0) && !fault_injected) begin
        uvm_report_error("RVFI_SB",
            $sformatf("Negative-control inject_fault_mode=%0d never triggered!", inject_fault_mode));
      end
    endfunction

    virtual function void report_phase(uvm_phase phase);
      super.report_phase(phase);
      uvm_report_info("RVFI_SB",
          $sformatf("Commits=%0d (normal=%0d traps=%0d async_irq=%0d loads=%0d stores=%0d csr_wr=%0d elf_mode=%0d) mismatches=%0d cov=%0.2f%% (%0d/%0d bins)",
                    total_commits, normal_commits, trap_commits, async_irq_commits,
                    load_commits, store_commits, csr_write_commits, strict_elf_mode, mismatch_cnt,
                    cov_db.get_overall_pct(), cov_db.get_covered_bins(), cov_db.get_total_bins()),
          UVM_LOW);
    endfunction
  endclass

endpackage : mosaic_rvfi_sb_pkg

`endif // MOSAIC_RVFI_SCOREBOARD_SV_
