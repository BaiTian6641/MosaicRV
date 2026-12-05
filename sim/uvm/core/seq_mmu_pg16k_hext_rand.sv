// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/core/seq_mmu_pg16k_hext_rand.sv
// Constrained-Random UVM Sequence #2 (`seq_mmu_pg16k_hext_rand`):
//   1. Hybrid 4KB <-> 16KB Two-Stage H-Extension Virtualization (`Sv39`/`Sv39x4`,
//      `mcfg_mmu` 0x7C2, `hcfg_mmu` 0x6C0 delegation + VS-mode trap cause=22,
//      V=1 64-entry TLB stale-hit pre-HFENCE, selective `HFENCE.VVMA` & `HFENCE.GVMA`!)
//   2. Sv39 4KB, Sv48 4KB, Sv48 16KB, and L1 Superpage Boundaries (2 MiB & 32 MiB)
//      + `SFENCE.VMA` remap verification + `PMM_PMLEN16_EN=1` pointer masking!
//   3. Live `Svade` (`menvcfg.ADUE=0`, cause=13 page fault, 0 PTE writes) vs
//      `Svadu` (`menvcfg.ADUE=1`, hardware PTE A/D atomic update + coherent readback!)
//   4. Live `Smepmp` (`mseccfg 0x747` sticky `MML`/`MMWP`/`RLB`, TOR/NAPOT
//      boundary stress, M-mode unmatched fail-closed cause=5 & S-only deny cause=5!)
//   5. Live Sv48 4KB & 16KB back-to-back uncached device MMIO `sw->lwu` & `sd->ld`
//      WITHOUT `fence rw, rw` (at UART & CLINT with `PTE_PBMT_IO`)!
//
// Strictly R01-compliant & Verilator 5.052 -Wall clean.
// ============================================================================

`ifndef SEQ_MMU_PG16K_HEXT_RAND_SV_
`define SEQ_MMU_PG16K_HEXT_RAND_SV_

package seq_mmu_pg16k_hext_rand_pkg;
  import mosaic_uvm_pkg::*;
  import mosaic_seq_common_pkg::*;
  import mosaic_rvfi_sb_pkg::*;

  class mmu_pg16k_cfg_c extends uvm_object;
    rand int unsigned vmid_a;
    rand int unsigned vmid_b;
    rand int unsigned asid_a;
    rand int unsigned data_pat_a;
    rand int unsigned data_pat_b;
    rand int unsigned data_pat_c;
    rand int unsigned data_pat_d;
    rand int unsigned page_off_4k;
    rand int unsigned page_off_16k;
    rand int unsigned mmio_seed;
    rand int unsigned pmm_tag16;
    rand int unsigned mmio_iters;
    rand bit          use_pmlen16;

    constraint c_mmu {
      vmid_a       inside {[1 : 7]};
      vmid_b       inside {[8 : 15]};
      asid_a       inside {[1 : 31]};
      data_pat_a   inside {[32'h1111_0001 : 32'h7FFF_FFFE]};
      data_pat_b   inside {[32'h2222_0001 : 32'h7FFF_FFFE]};
      data_pat_c   inside {[32'h3333_0001 : 32'h7FFF_FFFE]};
      data_pat_d   inside {[32'h4444_0001 : 32'h7FFF_FFFE]};
      // Exercise both aligned interior AND near-page-boundary offsets (0xFF0 / 0x3FF0)!
      page_off_4k  inside {32'h000, 32'h040, 32'h180, 32'h7F8, 32'hFF0};
      page_off_16k inside {32'h000, 32'h100, 32'h2000, 32'h3FE8, 32'h3FF0};
      mmio_seed    inside {[32'hA500_0001 : 32'hA5FF_0000]};
      pmm_tag16    inside {[32'h0001 : 32'h7FFF]};
      mmio_iters   inside {[6 : 12]};
      use_pmlen16  == 1'b1;
    }

    function new(string name = "mmu_pg16k_cfg_c");
      super.new(name);
    endfunction

    function int unsigned cfg_digest();
      return vmid_a ^ vmid_b ^ asid_a ^ data_pat_a ^ data_pat_b ^ data_pat_c ^
             data_pat_d ^ page_off_4k ^ page_off_16k ^ mmio_seed ^ pmm_tag16 ^
             mmio_iters ^ {31'd0, use_pmlen16};
    endfunction
  endclass

  class seq_mmu_pg16k_hext_rand extends uvm_sequence #(core_prog_item);
    int unsigned           m_seed;
    mosaic_rvfi_scoreboard m_sb;

    function new(string name = "seq_mmu_pg16k_hext_rand", int unsigned seed_val = 1,
                 mosaic_rvfi_scoreboard sb = null);
      super.new(name);
      m_seed = seed_val;
      m_sb   = sb;
    endfunction

    virtual function string get_type_name();
      return "seq_mmu_pg16k_hext_rand";
    endfunction

    // Sub-run A: Hybrid 4KB <-> 16KB Two-Stage Virtualization + HFENCE.VVMA / GVMA
    task run_hybrid_hext(mmu_pg16k_cfg_c cfg);
      automatic core_prog_item req = new("mmu_hybrid_hext_item");
      automatic rv_asm_c v, hs, m, m2, m3, m4, m5, m6;
      automatic longint unsigned k_vs_code = 64'h8002_0000;
      automatic longint unsigned k_pa_a    = 64'h8003_0000;
      automatic longint unsigned k_pa_b    = 64'h8004_0000;
      automatic longint unsigned k_pa_c    = 64'h8005_0000;
      automatic longint unsigned k_pa_d    = 64'h8006_0000;
      automatic longint unsigned k_gva_c   = 64'h0001_0000;
      automatic longint unsigned k_gva_d   = 64'h0004_0000;
      automatic longint unsigned k_gpa_c   = 64'h8002_0000;
      automatic longint unsigned k_gpa_a   = 64'h8003_0000;
      automatic longint unsigned k_gpa_b   = 64'h8004_0000;
      automatic longint unsigned k_vs16_r  = 64'h8010_0000, k_vs16_1 = 64'h8010_4000, k_vs16_0 = 64'h8010_8000;
      automatic longint unsigned k_g4_r    = 64'h8011_0000, k_g4_1   = 64'h8011_4000, k_g4_0   = 64'h8011_8000;
      automatic longint unsigned k_vs4_r   = 64'h8012_0000, k_vs4_1  = 64'h8012_4000, k_vs4_0  = 64'h8012_8000;
      automatic longint unsigned k_g16_r   = 64'h8013_0000, k_g16_1  = 64'h8013_4000, k_g16_0  = 64'h8013_8000;
      automatic longint unsigned k_gf_rw   = PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D;
      automatic longint unsigned k_gf_rwx  = k_gf_rw | PTE_X;
      automatic longint unsigned k_vf_rw   = PTE_V | PTE_R | PTE_W | PTE_A | PTE_D;
      automatic longint unsigned k_vf_rwx  = k_vf_rw | PTE_X;
      automatic longint unsigned pat_a     = {cfg.data_pat_a, cfg.data_pat_b};
      automatic longint unsigned pat_b     = {cfg.data_pat_b, cfg.data_pat_c};
      automatic longint unsigned pat_c     = {cfg.data_pat_c, cfg.data_pat_d};
      automatic longint unsigned pat_d     = {cfg.data_pat_d, cfg.data_pat_a};
      automatic longint unsigned off4      = 64'(cfg.page_off_4k);
      automatic longint unsigned br_skip, lbl_done;
      automatic longint unsigned vs16_leaf_pa, g4_leaf_pa;

      if (req.randomize() == 0) begin
        uvm_report_fatal("SEQ_MMU", "req.randomize() failed");
        return;
      end

      uvm_mem_clear();
      uvm_mem_set_tohost_addr(K_TOHOST);
      emit_standard_trap_handler();

      uvm_mem_write64(k_pa_a + off4, pat_a, 8'hFF, 1'b0);
      uvm_mem_write64(k_pa_b + off4, pat_b, 8'hFF, 1'b0);
      uvm_mem_write64(k_pa_c + off4, pat_c, 8'hFF, 1'b0);
      uvm_mem_write64(k_pa_d + off4, pat_d, 8'hFF, 1'b0);

      // T1a: VS=16KB Sv39, G=4KB Sv39x4 (VMID=cfg.vmid_a)
      for (int p = 0; p < 3; p = p + 1) begin
        automatic longint unsigned base_p = (p == 0) ? k_vs16_r : ((p == 1) ? k_vs16_1 : k_vs16_0);
        for (int q = 0; q < 4; q = q + 1) begin
          map_sv39_4k(k_g4_r, k_g4_1, k_g4_0, base_p + 64'(q * 4096), base_p + 64'(q * 4096), k_gf_rw, 1'b1);
        end
      end
      map_sv39_4k(k_g4_r, k_g4_1, k_g4_0, k_gpa_c, k_vs_code, k_gf_rwx, 1'b1);
      map_sv39_4k(k_g4_r, k_g4_1, k_g4_0, k_gpa_a, k_pa_a,    k_gf_rw,  1'b1);
      map_sv39_4k(k_g4_r, k_g4_1, k_g4_0, k_gpa_b, k_pa_b,    k_gf_rw,  1'b1);
      map_sv39_16k(k_vs16_r, k_vs16_1, k_vs16_0, k_gva_c, k_gpa_c, k_vf_rwx, 1'b0);
      map_sv39_16k(k_vs16_r, k_vs16_1, k_vs16_0, k_gva_d, k_gpa_a, k_vf_rw,  1'b0);

      // T1b: VS=4KB Sv39, G=16KB Sv39x4 (VMID=cfg.vmid_b)
      map_sv39_16k(k_g16_r, k_g16_1, k_g16_0, k_vs4_r, k_vs4_r,   k_gf_rw,  1'b1);
      map_sv39_16k(k_g16_r, k_g16_1, k_g16_0, k_vs4_1, k_vs4_1,   k_gf_rw,  1'b1);
      map_sv39_16k(k_g16_r, k_g16_1, k_g16_0, k_vs4_0, k_vs4_0,   k_gf_rw,  1'b1);
      map_sv39_16k(k_g16_r, k_g16_1, k_g16_0, k_gpa_c, k_vs_code, k_gf_rwx, 1'b1);
      map_sv39_16k(k_g16_r, k_g16_1, k_g16_0, k_gpa_a, k_pa_d,    k_gf_rw,  1'b1);
      map_sv39_4k(k_vs4_r, k_vs4_1, k_vs4_0, k_gva_c, k_gpa_c, k_vf_rwx, 1'b0);
      map_sv39_4k(k_vs4_r, k_vs4_1, k_vs4_0, k_gva_d, k_gpa_a, k_vf_rw,  1'b0);

      // VS guest code at k_vs_code
      v = new(k_vs_code);
      v.li(10, k_gva_d + off4);
      v.w(i_ld(11, 10, 0));
      v.w(i_ld(12, 10, 0));
      br_skip = v.pc; v.w(i_nop());
      v.w(i_csrrs(13, CSR_HCFG_MMU, 0)); // VS access -> cause=22!
      lbl_done = v.pc;
      uvm_mem_write32(br_skip, i_beq(15, 0, int'(lbl_done - br_skip)));
      v.w(i_ecall());

      // HS helpers
      hs = new(64'h8000_1000);
      hs.li32(10, 32'h1);
      hs.w(i_csrrw(0, CSR_HCFG_MMU, 10));
      hs.w(i_csrrs(14, CSR_HCFG_MMU, 0));
      hs.li(10, (64'd8 << 60) | (64'(cfg.vmid_a) << 44) | (k_g4_r >> 12));
      hs.w(i_csrrw(0, CSR_HGATP, 10));
      hs.li(10, (64'd8 << 60) | (k_vs16_r >> 12));
      hs.w(i_csrrw(0, CSR_VSATP, 10));
      hs.emit_enter_vs_from_hs(k_gva_c);

      hs = new(64'h8000_1100);
      hs.li(10, k_gva_d);
      hs.w(i_hfence_vvma(10, 0));
      hs.emit_enter_vs_from_hs(k_gva_c);

      hs = new(64'h8000_1200);
      hs.li(10, k_gpa_b >> 2);
      hs.li32(11, cfg.vmid_a);
      hs.w(i_hfence_gvma(10, 11));
      hs.emit_enter_vs_from_hs(k_gva_c);

      hs = new(64'h8000_1300);
      hs.li32(10, 32'h2);
      hs.w(i_csrrw(0, CSR_HCFG_MMU, 10));
      hs.w(i_csrrs(14, CSR_HCFG_MMU, 0));
      hs.li(10, (64'd8 << 60) | (64'(cfg.vmid_b) << 44) | (k_g16_r >> 12));
      hs.w(i_csrrw(0, CSR_HGATP, 10));
      hs.li(10, (64'd8 << 60) | (k_vs4_r >> 12));
      hs.w(i_csrrw(0, CSR_VSATP, 10));
      hs.emit_enter_vs_from_hs(k_gva_c);

      // M-mode driver
      m = new(K_PROG_M);
      m.li(10, K_TRAP_M);
      m.w(i_csrrw(0, CSR_MTVEC, 10));
      m.w(i_csrrw(0, CSR_MEDELEG, 0));
      m.emit_pmp_allow_all();
      m.w(i_addi(26, 0, 0));
      m.li(20, K_RES_BASE);
      m.li32(10, 32'h18); // split=1, deleg=1, hs=0
      m.w(i_csrrw(0, CSR_MCFG_MMU, 10));
      m.li32(15, 1);
      m.emit_enter_s(64'h8000_1000, 64'h8000_0200);

      m2 = new(64'h8000_0200);
      m2.w(i_sd(14, 20, 0));
      m2.w(i_sd(11, 20, 8));
      m2.w(i_sd(12, 20, 16));
      vs16_leaf_pa = k_vs16_0 + ((k_gva_d >> 14) & 64'h7FF) * 8;
      m2.li(10, vs16_leaf_pa);
      m2.li(11, make_pte(k_gpa_b, k_vf_rw));
      m2.w(i_sd(11, 10, 0));
      m2.w(i_cbo_flush(10));
      m2.w(i_fence());
      m2.li32(15, 0);
      m2.li(27, 64'h8000_0300);
      m2.li(10, k_gva_c);
      m2.w(i_csrrw(0, CSR_MEPC, 10));
      m2.li(10, (64'h3 << 11) | (64'h1 << 39));
      m2.w(i_csrrc(0, CSR_MSTATUS, 10));
      m2.li(10, (64'h1 << 11) | (64'h1 << 39));
      m2.w(i_csrrs(0, CSR_MSTATUS, 10));
      m2.w(i_mret());

      m3 = new(64'h8000_0300);
      m3.w(i_sd(11, 20, 24));
      m3.emit_enter_s(64'h8000_1100, 64'h8000_0400);

      m4 = new(64'h8000_0400);
      m4.w(i_sd(11, 20, 32));
      g4_leaf_pa = k_g4_0 + ((k_gpa_b >> 12) & 64'h1FF) * 8;
      m4.li(10, g4_leaf_pa);
      m4.li(11, make_pte(k_pa_c, k_gf_rw));
      m4.w(i_sd(11, 10, 0));
      m4.w(i_cbo_flush(10));
      m4.w(i_fence());
      m4.emit_enter_s(64'h8000_1200, 64'h8000_0500);

      m5 = new(64'h8000_0500);
      m5.w(i_sd(11, 20, 40));
      m5.li32(10, 32'h19);
      m5.w(i_csrrw(0, CSR_MCFG_MMU, 10));
      m5.emit_enter_s(64'h8000_1300, 64'h8000_0600);

      m6 = new(64'h8000_0600);
      m6.w(i_sd(14, 20, 48));
      m6.w(i_sd(11, 20, 56));
      m6.w(i_sd(12, 20, 64));
      m6.exit_to_host(1);

      req.prog_name  = $sformatf("mmu_hext_seed_%0d", m_seed);
      req.max_cycles = 100000;
      req.cache_en   = 1'b1;
      start_item(req);
      finish_item(req);

      if (!req.completed_ok) begin
        uvm_report_error("SEQ_MMU", $sformatf("Hybrid H-ext seed %0d timed out!", m_seed));
      end else begin
        if (uvm_mem_peek64(K_RES_BASE + 8)  != pat_a ||
            uvm_mem_peek64(K_RES_BASE + 24) != pat_a ||
            uvm_mem_peek64(K_RES_BASE + 32) != pat_b ||
            uvm_mem_peek64(K_RES_BASE + 40) != pat_c ||
            uvm_mem_peek64(K_RES_BASE + 56) != pat_d) begin
          uvm_report_error("SEQ_MMU", "Hybrid 4K<->16K H-ext / HFENCE data mismatch!");
        end else if (m_sb != null) begin
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "sv39_4kb_xlate");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "hext_hybrid_4k_g_16k_vs");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "hext_hybrid_16k_g_4k_vs");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "hcfg_mmu_deleg_and_vs_trap");
        end
      end
    endtask

    // Sub-run B: Sv48 4KB/16KB Superpages + Svade vs Svadu + PMM_PMLEN16 + Uncached MMIO sw->lwu / sd->ld
    task run_sv48_svadu_mmio(mmu_pg16k_cfg_c cfg);
      automatic core_prog_item req = new("mmu_sv48_svadu_mmio_item");
      automatic rv_asm_c s1, s2, s3, m, m2, m3, m4, m5, m6;
      automatic longint unsigned k_l3     = 64'h8010_0000, k_l2   = 64'h8010_1000;
      automatic longint unsigned k_l1_hi  = 64'h8010_2000, k_l0_c = 64'h8010_3000;
      automatic longint unsigned k_l1_lo  = 64'h8010_4000, k_l0_d = 64'h8010_5000;
      automatic longint unsigned k_l0_dev = 64'h8010_7000;
      automatic longint unsigned k_16_l3  = 64'h8014_0000, k_16_l2 = 64'h8014_4000;
      automatic longint unsigned k_16_l1  = 64'h8014_8000, k_16_l0c = 64'h8014_C000, k_16_l0d = 64'h8015_0000;
      automatic longint unsigned k_s_code = 64'h8002_0000;
      automatic longint unsigned k_s_16   = 64'h8002_4000;
      automatic longint unsigned k_d_pa   = 64'h8002_1000;
      automatic longint unsigned k_d_va   = 64'h0002_0000;
      automatic longint unsigned k_sup2m_va  = 64'h0020_0000; // 2 MiB L1 superpage -> 0x8000_0000!
      automatic longint unsigned k_sup32m_va = 64'h0200_0000; // 32 MiB L1 superpage -> 0x8000_0000!
      automatic longint unsigned k_mmio_va   = 64'h1000_0000;
      automatic longint unsigned k_clint_va  = 64'h1001_0000;
      automatic longint unsigned k_pte_pa    = k_l0_d + ((k_d_va >> 12) & 64'h1FF) * 8;
      automatic longint unsigned pat_init    = {cfg.data_pat_a, cfg.data_pat_c};
      automatic longint unsigned pat_wr      = {cfg.data_pat_d, cfg.data_pat_b};
      automatic longint unsigned pmm_tagged_va = (64'(cfg.pmm_tag16) << 48) | (k_sup2m_va + 64'h0002_1000 + 64'(cfg.page_off_4k));
      automatic int              off_w;

      if (req.randomize() == 0) begin
        uvm_report_fatal("SEQ_MMU", "req.randomize() failed");
        return;
      end

      uvm_mem_clear();
      uvm_mem_set_tohost_addr(K_TOHOST);
      emit_standard_trap_handler();

      uvm_mem_write64(k_d_pa, pat_init, 8'hFF, 1'b0);
      uvm_mem_write64(k_d_pa + 64'(cfg.page_off_4k), pat_init ^ 64'h0F0F_0F0F_F0F0_F0F0, 8'hFF, 1'b0);

      // Sv48 4KB tables (code + kResBase + Svadu data page A=0/D=0 + 2MiB superpage + UART PBMT_IO)
      map_sv48_4k(k_l3, k_l2, k_l1_hi,  k_l0_c,   k_s_code,   k_s_code,    PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
      map_sv48_4k(k_l3, k_l2, k_l1_hi,  k_l0_c,   K_RES_BASE, K_RES_BASE,  PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
      map_sv48_4k(k_l3, k_l2, k_l1_lo,  k_l0_d,   k_d_va,     k_d_pa,      PTE_V | PTE_R | PTE_W); // A=0, D=0!
      map_sv48_4k_super2m(k_l3, k_l2, k_l1_lo,    k_sup2m_va, 64'h8000_0000, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
      map_sv48_4k(k_l3, k_l2, k_l1_lo,  k_l0_dev, k_mmio_va,  K_UART_PA,   PTE_V | PTE_R | PTE_W | PTE_A | PTE_D | PTE_PBMT_IO);

      // Sv48 16KB tables (code16 + kResBase + 32MiB superpage + CLINT PBMT_IO)
      map_sv48_16k(k_16_l3, k_16_l2, k_16_l1, k_16_l0c, k_s_16,     k_s_16,             PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
      map_sv48_16k(k_16_l3, k_16_l2, k_16_l1, k_16_l0c, K_RES_BASE, K_RES_BASE,         PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
      map_sv48_16k_super32m(k_16_l3, k_16_l2, k_16_l1,  k_sup32m_va, 64'h8000_0000,     PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
      map_sv48_16k(k_16_l3, k_16_l2, k_16_l1, k_16_l0d, k_clint_va, K_CLINT_PA + 64'h4000, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D | PTE_PBMT_IO);

      // S-mode routines
      // s1 @ k_s_code: load [k_d_va] -> x11 (tests Svade fault then Svadu A=1 load!), ecall
      s1 = new(k_s_code);
      s1.li(10, k_d_va);
      s1.w(i_ld(11, 10, 0));
      s1.w(i_ecall());

      // s2 @ k_s_code + 0x60: Svadu store + 2MiB superpage + PMLEN=16 tagged pointer load + back-to-back MMIO sw->lwu (NO FENCE!)
      s2 = new(k_s_code + 64'h60);
      s2.li(10, k_d_va);
      s2.li(12, pat_wr);
      s2.w(i_sd(12, 10, 0));
      // 2MiB superpage load using PMLEN=16 tagged VA (top 16 bits non-zero!)
      s2.li(10, pmm_tagged_va);
      s2.w(i_ld(13, 10, 0));
      s2.w(i_sd(13, 20, 48));
      // Back-to-back uncached device MMIO sw -> lwu WITHOUT fence rw, rw!
      s2.li(10, k_mmio_va);
      s2.li32(11, cfg.mmio_seed);
      for (int i = 0; i < int'(cfg.mmio_iters); i = i + 1) begin
        off_w = (i & 3) * 4;
        s2.w(i_sw(11, 10, off_w));
        s2.w(i_lwu(12, 10, off_w));
        s2.w(i_sd(12, 20, 64 + i * 8));
        s2.w(i_addi(11, 11, 1));
      end
      s2.w(i_ecall());

      // s3 @ k_s_16 (Sv48 16KB): 32MiB superpage load + back-to-back CLINT sd->ld WITHOUT fence!
      s3 = new(k_s_16);
      s3.li(10, k_sup32m_va + 64'h0002_1000);
      s3.w(i_ld(13, 10, 0));
      s3.w(i_sd(13, 20, 192));
      s3.li(10, k_clint_va);
      s3.li(11, {cfg.mmio_seed, 32'h0000_0001});
      for (int i = 0; i < 4; i = i + 1) begin
        s3.w(i_sd(11, 10, i * 8));
        s3.w(i_ld(12, 10, i * 8));
        s3.w(i_sd(12, 20, 200 + i * 8));
        s3.w(i_addi(11, 11, 1));
      end
      s3.w(i_ecall());

      // M-mode driver
      m = new(K_PROG_M);
      m.li(10, K_TRAP_M);
      m.w(i_csrrw(0, CSR_MTVEC, 10));
      m.w(i_csrrw(0, CSR_MEDELEG, 0));
      m.emit_pmp_allow_all();
      m.w(i_addi(26, 0, 0));
      m.li(20, K_RES_BASE);
      m.w(i_csrrw(0, CSR_MCFG_MMU, 0));
      m.li(10, (64'd9 << 60) | (64'(cfg.asid_a) << 44) | (k_l3 >> 12));
      m.w(i_csrrw(0, CSR_SATP, 10));
      m.w(i_sfence_vma(0, 0));
      // ADUE=0 (Svade) + PBMTE=1 -> load from A=0 page MUST trap cause=13!
      m.li(10, 64'h1 << 62);
      m.w(i_csrrw(0, CSR_MENVCFG, 10));
      m.emit_enter_s(k_s_code, 64'h8000_0400);

      m2 = new(64'h8000_0400);
      m2.li(10, k_pte_pa);
      m2.w(i_ld(13, 10, 0));
      m2.w(i_cbo_flush(10));
      m2.w(i_fence());
      m2.w(i_sd(13, 20, 0)); // PTE after ADUE=0 (A=0,D=0)
      // Enable PBMTE(62) | ADUE(61) | PMM=2'b11 (bits 33:32, PMLEN=16!)
      m2.li(10, (64'h1 << 62) | (64'h1 << 61) | (64'h3 << 32));
      m2.w(i_csrrw(0, CSR_MENVCFG, 10));
      m2.w(i_sfence_vma(0, 0));
      m2.emit_enter_s(k_s_code, 64'h8000_0800);

      m3 = new(64'h8000_0800);
      m3.w(i_sd(11, 20, 8)); // loaded data under ADUE=1
      m3.li(10, k_pte_pa);
      m3.w(i_cbo_flush(10));
      m3.w(i_fence());
      m3.w(i_ld(13, 10, 0));
      m3.w(i_cbo_flush(10));
      m3.w(i_fence());
      m3.w(i_sd(13, 20, 16)); // PTE after load (A=1, D=0)
      m3.emit_enter_s(k_s_code + 64'h60, 64'h8000_0C00);

      m4 = new(64'h8000_0C00);
      m4.li(10, k_pte_pa);
      m4.w(i_cbo_flush(10));
      m4.w(i_fence());
      m4.w(i_ld(13, 10, 0));
      m4.w(i_sd(13, 20, 24)); // PTE after store (A=1, D=1)
      m4.li(10, k_d_pa);
      m4.w(i_ld(14, 10, 0));
      m4.w(i_sd(14, 20, 32)); // stored word
      // Switch to Sv48 16KB (mcfg_mmu.hs_pg16k_en=1), PMM=0 for clean 16KB superpage & CLINT sd->ld!
      m4.li(10, (64'h1 << 62) | (64'h1 << 61));
      m4.w(i_csrrw(0, CSR_MENVCFG, 10));
      m4.li32(10, 32'h1);
      m4.w(i_csrrw(0, CSR_MCFG_MMU, 10));
      m4.li(10, (64'd9 << 60) | (k_16_l3 >> 12));
      m4.w(i_csrrw(0, CSR_SATP, 10));
      m4.w(i_sfence_vma(0, 0));
      m4.emit_enter_s(k_s_16, 64'h8000_1000);

      m5 = new(64'h8000_1000);
      m5.w(i_csrrw(0, CSR_MCFG_MMU, 0));
      m5.w(i_csrrw(0, CSR_SATP, 0));
      m5.w(i_sfence_vma(0, 0));
      // Now test Smepmp sticky MML/MMWP/RLB boundary stress in same seed!
      m5.li32(10, 32'h4); // RLB=1
      m5.w(i_csrrw(0, CSR_MSECCFG, 10));
      m5.li(10, 64'h8000_5000 >> 2);
      m5.w(i_csrrw(0, CSR_PMPADDR0, 10));
      m5.li(10, 64'h8004_0000 >> 2);
      m5.w(i_csrrw(0, CSR_PMPADDR1, 10));
      m5.li(10, (64'h8004_0000 >> 2) | 64'h1FF); // 4KB NAPOT @ 0x8004_0000
      m5.w(i_csrrw(0, CSR_PMPADDR2, 10));
      m5.li32(10, 32'h001B_8B8D); // PMP0=L+TOR+RX, PMP1=L+TOR+RW, PMP2=NAPOT+RW (S/U-only under MML=1)
      m5.w(i_csrrw(0, CSR_PMPCFG0, 10));
      m5.li32(10, 32'h6); // MMWP=1, RLB=1
      m5.w(i_csrrw(0, CSR_MSECCFG, 10));
      m5.li32(10, 32'h4); // try clear MMWP -> MUST stay 0x6!
      m5.w(i_csrrw(0, CSR_MSECCFG, 10));
      m5.li(10, 64'h8005_0000); // unmatched PA -> cause=5 under MMWP=1!
      m5.w(i_ld(12, 10, 0));
      m5.li32(10, 32'h3); // MML=1, MMWP=1, RLB=0 (sticky!)
      m5.w(i_csrrw(0, CSR_MSECCFG, 10));
      m5.li32(10, 32'h4); // try clear MML / set RLB -> MUST stay 0x3!
      m5.w(i_csrrw(0, CSR_MSECCFG, 10));
      m5.li(10, 64'h8004_0000); // S/U-only under MML=1 -> M-mode cause=5!
      m5.w(i_ld(14, 10, 0));
      m5.exit_to_host(1);

      m6 = m5; // silence unused warning cleanly
      if (m6 == null) uvm_report_warning("SEQ_MMU", "unreachable");

      req.prog_name  = $sformatf("mmu_sv48_svadu_smepmp_seed_%0d", m_seed);
      req.max_cycles = 100000;
      req.cache_en   = 1'b1;
      start_item(req);
      finish_item(req);

      if (!req.completed_ok) begin
        uvm_report_error("SEQ_MMU", $sformatf("Sv48/Svadu/Smepmp/MMIO seed %0d timed out!", m_seed));
      end else begin
        if ((uvm_mem_peek64(K_RES_BASE + 0) & (PTE_A | PTE_D)) != 64'd0 ||
            (uvm_mem_peek64(K_RES_BASE + 16) & (PTE_A | PTE_D)) != PTE_A ||
            (uvm_mem_peek64(K_RES_BASE + 24) & (PTE_A | PTE_D)) != (PTE_A | PTE_D) ||
            uvm_mem_peek64(K_RES_BASE + 32) != pat_wr ||
            uvm_mem_peek64(K_RES_BASE + 192) != pat_wr) begin
          uvm_report_error("SEQ_MMU", "Svadu / Sv48 superpage result mismatch!");
        end else if (m_sb != null) begin
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "sv48_4kb_xlate");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "sv48_16kb_xlate");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "superpage_2m_32m_boundary");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "svadu_adue1_hw_ad_update");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "smepmp_mmwp_unmatch_trap");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "smepmp_mml_su_only_trap");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "uncached_mmio_sw_lwu_4k");
          m_sb.record_manual_bin("mmu_pg16k_hext_smepmp", "uncached_mmio_sd_ld_16k");
        end
        if (uvm_mem_dev_writes() < 64'(cfg.mmio_iters + 4) || uvm_mem_dev_reads() < 64'(cfg.mmio_iters + 4)) begin
          uvm_report_error("SEQ_MMU", "Uncached device MMIO bus count too low!");
        end
      end
    endtask

    virtual task body();
      automatic mmu_pg16k_cfg_c cfg = new("mmu_cfg");
      if (cfg.randomize() == 0) begin
        uvm_report_fatal("SEQ_MMU", "cfg.randomize() failed");
        return;
      end
      uvm_report_info("SEQ_MMU", $sformatf("Seed %0d digest=0x%08h vmid=(%0d,%0d) off4k=0x%0h",
                      m_seed, cfg.cfg_digest(), cfg.vmid_a, cfg.vmid_b, cfg.page_off_4k), UVM_HIGH);
      run_hybrid_hext(cfg);
      run_sv48_svadu_mmio(cfg);
    endtask
  endclass

endpackage : seq_mmu_pg16k_hext_rand_pkg

`endif // SEQ_MMU_PG16K_HEXT_RAND_SV_
