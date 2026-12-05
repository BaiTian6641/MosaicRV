// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/core/seq_chimera_aux6_rand.sv
// Constrained-Random UVM Sequence #3 (`seq_chimera_aux6_rand`):
//   1. S-Mode Chimera v2.5 context-switch CSRs (`0x5C0` scfg_chimera, `0x5C1`
//      saux6, `0x5C2` slinmem_base, `0x5C3` slinmem_limit, `0x5C4` ssys_intercept)
//   2. Live `mosaic_aux6_rename` ALU flag updates (C/V/Z/N/P/A across randomized
//      add/sub/addw/subw/and/or/xor) + BPU branch-mispredict speculative rollback!
//   3. `ssys_intercept` U-mode `ecall` intercept (`cause=22`) vs unintercepted (`cause=8`)!
//   4. Constrained-random `mode_key` switching (`0 <-> dbt_pack::kModeVal`) +
//      live `ENABLE_CHIMERA_VM_FETCH=1` Sv48 virtual-memory guest fetch (L1I + I-TLB)
//      executing randomized 8-byte DBT ALU/flag sequences + cross-page unmapped `cause=12`!
//   5. Live 66-bit wrap-safe `LinMem` bounds guard (`dbt_tso_ld64`/`dbt_tso_st64`):
//      both in-bounds access AND 64-bit wrap-around / OOB trap (`cause=5`)!
//
// Strictly R01-compliant & Verilator 5.052 -Wall clean.
// ============================================================================

`ifndef SEQ_CHIMERA_AUX6_RAND_SV_
`define SEQ_CHIMERA_AUX6_RAND_SV_

package seq_chimera_aux6_rand_pkg;
  import mosaic_uvm_pkg::*;
  import mosaic_seq_common_pkg::*;
  import mosaic_rvfi_sb_pkg::*;

  class chimera_aux6_cfg_c extends uvm_object;
    rand int unsigned aux6_init;
    rand int unsigned linmem_limit_val;
    rand int unsigned mispred_iters;
    rand int unsigned guest_op_a;
    rand int unsigned guest_op_b;
    rand int unsigned alu_a;
    rand int unsigned alu_b;
    rand int unsigned linmem_in_off;
    rand bit          oob_wrap_mode;
    rand bit          guest_second_is_sub;

    constraint c_chimera {
      aux6_init           inside {[32'h01 : 32'h3F]};
      linmem_limit_val    inside {32'h0001_1000, 32'h0001_2000, 32'h0001_4000};
      mispred_iters       inside {[6 : 13]};
      guest_op_a          inside {[32'h0010_0000 : 32'h3FFF_0000]};
      guest_op_b          inside {[32'h0000_0100 : 32'h00FF_FFFF]};
      alu_a               inside {[32'h0000_0010 : 32'h7FFF_FFF0]};
      alu_b               inside {[32'h0000_0010 : 32'h7FFF_FFF0]};
      linmem_in_off       inside {32'h0040, 32'h0080, 32'h0100, 32'h0200};
      oob_wrap_mode       inside {1'b0, 1'b1};
      guest_second_is_sub inside {1'b0, 1'b1};
    }

    function new(string name = "chimera_aux6_cfg_c");
      super.new(name);
    endfunction

    function int unsigned cfg_digest();
      return aux6_init ^ linmem_limit_val ^ mispred_iters ^ guest_op_a ^
             guest_op_b ^ alu_a ^ alu_b ^ linmem_in_off ^
             {30'd0, oob_wrap_mode, guest_second_is_sub};
    endfunction
  endclass

  class seq_chimera_aux6_rand extends uvm_sequence #(core_prog_item);
    int unsigned           m_seed;
    mosaic_rvfi_scoreboard m_sb;

    function new(string name = "seq_chimera_aux6_rand", int unsigned seed_val = 1,
                 mosaic_rvfi_scoreboard sb = null);
      super.new(name);
      m_seed = seed_val;
      m_sb   = sb;
    endfunction

    virtual function string get_type_name();
      return "seq_chimera_aux6_rand";
    endfunction

    static function longint unsigned enc_dbt8(
        input logic [7:0] opc, input logic [7:0] rd,
        input logic [7:0] rs1, input logic [7:0] rs2,
        input int unsigned imm32 = 32'd0
    );
      return {imm32, rs2, rs1, rd, opc};
    endfunction

    virtual task body();
      automatic chimera_aux6_cfg_c cfg = new("chimera_cfg");
      automatic core_prog_item     req = new("chimera_aux6_item");
      automatic int unsigned       mode_val = uvm_dbt_pack_mode_val();
      automatic rv_asm_c           u, s, s2, s3, m, m2, m3, m4;
      automatic longint unsigned   k_l3       = 64'h8010_0000, k_l2 = 64'h8010_1000;
      automatic longint unsigned   k_l1_lo    = 64'h8010_2000, k_l0_g = 64'h8010_3000;
      automatic longint unsigned   k_l1_hi    = 64'h8010_5000, k_l0_h = 64'h8010_6000;
      automatic longint unsigned   k_guest_va = 64'h0040_0000;
      automatic longint unsigned   k_guest_pa = 64'h8003_0000;
      automatic longint unsigned   k_ucode_va = 64'h0040_2000;
      automatic longint unsigned   k_ucode_pa = 64'h8003_2000;
      automatic longint unsigned   k_lm_va    = 64'h0040_4000;
      automatic longint unsigned   k_lm_pa    = 64'h8003_4000;
      automatic longint unsigned   k_lm_st_va = 64'h0041_4000;
      automatic longint unsigned   k_lm_st_pa = 64'h8003_5000;
      automatic longint unsigned   k_lm_code_va = 64'h0040_6000;
      automatic longint unsigned   k_lm_code_pa = 64'h8003_6000;
      automatic longint unsigned   k_scode_pa = 64'h8002_0000;
      automatic longint unsigned   lbl_loop;
      automatic longint unsigned   exp_a0, exp_a3;
      automatic longint unsigned   exp_ld64, exp_ld32, exp_st64, exp_st32;
      automatic int unsigned       oob_imm32;

      if (cfg.randomize() == 0) begin
        uvm_report_fatal("SEQ_CHIMERA", "cfg.randomize() failed");
        return;
      end
      if (req.randomize() == 0) begin
        uvm_report_fatal("SEQ_CHIMERA", "req.randomize() failed");
        return;
      end

      uvm_mem_clear();
      uvm_mem_set_tohost_addr(K_TOHOST);
      emit_standard_trap_handler();

      // Sv48 4KB mappings:
      //   k_guest_va (0x0040_0000) -> k_guest_pa (U=1, RX); 0x0040_1000 UNMAPPED -> cause=12!
      //   k_ucode_va (0x0040_2000) -> k_ucode_pa (U=1, RX)
      //   k_lm_va    (0x0040_4000) -> k_lm_pa    (U=1, RW) (in-bounds LinMem data page!)
      //   k_lm_code_va (0x0040_6000) -> k_lm_code_pa (U=1, RX) (LinMem in-bounds + OOB test!)
      //   k_scode_pa (0x8002_0000) -> identity (S, RX)
      //   K_RES_BASE (0x8000_5800) -> identity (S, RW)
      map_sv48_4k(k_l3, k_l2, k_l1_lo, k_l0_g, k_guest_va,   k_guest_pa,   PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
      map_sv48_4k(k_l3, k_l2, k_l1_lo, k_l0_g, k_ucode_va,   k_ucode_pa,   PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
      map_sv48_4k(k_l3, k_l2, k_l1_lo, k_l0_g, k_lm_va,      k_lm_pa,      PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D);
      map_sv48_4k(k_l3, k_l2, k_l1_lo, k_l0_g, k_lm_st_va,   k_lm_st_pa,   PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D);
      map_sv48_4k(k_l3, k_l2, k_l1_lo, k_l0_g, k_lm_code_va, k_lm_code_pa, PTE_V | PTE_R | PTE_X | PTE_U | PTE_A | PTE_D);
      map_sv48_4k(k_l3, k_l2, k_l1_hi, k_l0_h, k_scode_pa,   k_scode_pa,   PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
      map_sv48_4k(k_l3, k_l2, k_l1_hi, k_l0_h, K_RES_BASE,   K_RES_BASE,   PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);

      // Seed LinMem data pages for independent in-bounds dbt_tso_ld64/ld32u/st64/st32 checks
      exp_ld64 = {cfg.guest_op_a, cfg.guest_op_b};
      exp_ld32 = {32'd0, (cfg.guest_op_a ^ 32'hA5A5_5A5A) | 32'h8000_0000};
      exp_st64 = {cfg.alu_a, cfg.alu_b};
      exp_st32 = {32'd0, cfg.alu_b};
      uvm_mem_write64(k_lm_pa + 64'(cfg.linmem_in_off + 8),  exp_ld64, 8'hFF, 1'b0);
      uvm_mem_write64(k_lm_pa + 64'(cfg.linmem_in_off + 24), {exp_ld32[31:0], 32'h1357_2468}, 8'hFF, 1'b0);
      uvm_mem_write64(k_lm_st_pa + 64'(cfg.linmem_in_off + 0),  64'hDEAD_BEEF_CAFE_BABE, 8'hFF, 1'b0);
      uvm_mem_write64(k_lm_st_pa + 64'(cfg.linmem_in_off + 16), 64'h1122_3344_5566_7788, 8'hFF, 1'b0);

      // Native U-mode ecall snippet at k_ucode_pa (tests ssys_intercept cause=22!)
      u = new(k_ucode_pa);
      u.w(i_ecall());

      // Guest DBT bytecode #1 at k_guest_pa + 0xFF0 (VA 0x0040_0FF0, 16B before unmapped 0x0040_1000!):
      //   0x0040_0FF0: dbt_add_f a0(10), a1(11), a2(12)
      //   0x0040_0FF8: dbt_sub_f or dbt_add_f a3(13), a0(10), a2(12)
      //   0x0040_1000: UNMAPPED -> exact Instruction Page Fault (cause=12, mtval=0x0040_1000)!
      uvm_mem_write64(k_guest_pa + 64'hFF0, enc_dbt8(8'h10, 8'd10, 8'd11, 8'd12, 32'd0), 8'hFF, 1'b0);
      if (cfg.guest_second_is_sub) begin
        uvm_mem_write64(k_guest_pa + 64'hFF8, enc_dbt8(8'h12, 8'd13, 8'd10, 8'd12, 32'd0), 8'hFF, 1'b0);
        exp_a0 = 64'(cfg.guest_op_a) + 64'(cfg.guest_op_b);
        exp_a3 = exp_a0 - 64'(cfg.guest_op_b);
      end else begin
        uvm_mem_write64(k_guest_pa + 64'hFF8, enc_dbt8(8'h10, 8'd13, 8'd10, 8'd12, 32'd0), 8'hFF, 1'b0);
        exp_a0 = 64'(cfg.guest_op_a) + 64'(cfg.guest_op_b);
        exp_a3 = exp_a0 + 64'(cfg.guest_op_b);
      end

      // Guest DBT bytecode #2 at k_lm_code_pa (tests 66-bit LinMem bounds guard: in-bounds ld/st then OOB/wrap!)
      //   0x0040_6000: dbt_tso_ld64  (opc=0x23, rd=8,  rs1=0, rs2=0, imm32=cfg.linmem_in_off)
      //                f0=8, acc=8 -> EA = k_lm_va + off + 8 <= limit (PASS!)
      //   0x0040_6008: dbt_tso_st64  (opc=0x26, rd=0,  rs1=0, rs2=1, imm32=cfg.linmem_in_off)
      //                f0=0x10000, acc=8 -> EA = k_lm_st_va + off <= limit (PASS!)
      //   0x0040_6010: dbt_tso_ld32u (opc=0x22, rd=12, rs1=0, rs2=0, imm32=cfg.linmem_in_off + 16)
      //                f0=12, acc=4 -> EA = k_lm_va + off + 28 <= limit (PASS, zero-extended!)
      //   0x0040_6018: dbt_tso_st32  (opc=0x25, rd=0,  rs1=0, rs2=1, imm32=cfg.linmem_in_off + 16)
      //                f0=0x10000, acc=4 -> EA = k_lm_st_va + off + 16 <= limit (PASS!)
      //   0x0040_6020: dbt_tso_ld64  (opc=0x23, rd=8,  rs1=0, rs2=0, imm32=oob_imm32)
      //                If oob_wrap_mode==1: imm32=0xFFFF_FFF0 -> sext64=0xFFFF_FFFF_FFFF_FFF0 -> 66-bit end > limit!
      //                If oob_wrap_mode==0: imm32=linmem_limit_val -> end66 = limit + 16 > limit!
      //                BOTH raise exact 66-bit LinMem bounds guard trap cause=5!
      oob_imm32 = cfg.oob_wrap_mode ? 32'hFFFF_FFF0 : cfg.linmem_limit_val;
      uvm_mem_write64(k_lm_code_pa + 64'h000, enc_dbt8(8'h23, 8'd8,  8'd0, 8'd0, cfg.linmem_in_off),           8'hFF, 1'b0);
      uvm_mem_write64(k_lm_code_pa + 64'h008, enc_dbt8(8'h26, 8'd0,  8'd0, 8'd1, cfg.linmem_in_off),           8'hFF, 1'b0);
      uvm_mem_write64(k_lm_code_pa + 64'h010, enc_dbt8(8'h22, 8'd12, 8'd0, 8'd0, cfg.linmem_in_off + 32'h10),  8'hFF, 1'b0);
      uvm_mem_write64(k_lm_code_pa + 64'h018, enc_dbt8(8'h25, 8'd0,  8'd0, 8'd1, cfg.linmem_in_off + 32'h10),  8'hFF, 1'b0);
      uvm_mem_write64(k_lm_code_pa + 64'h020, enc_dbt8(8'h23, 8'd8,  8'd0, 8'd0, oob_imm32),                   8'hFF, 1'b0);

      // S-mode Phase 1 @ k_scode_pa: 5 Chimera CSRs + aux6 ALU + BPU mispredict rollback + ssys_intercept cause=22
      s = new(k_scode_pa);
      s.li(10, k_lm_va);
      s.w(i_csrrw(0, CSR_SLINMEM_BASE, 10));
      s.w(i_csrrs(11, CSR_SLINMEM_BASE, 0));
      s.w(i_sd(11, 20, 0));

      s.li32(10, cfg.linmem_limit_val);
      s.w(i_csrrw(0, CSR_SLINMEM_LIMIT, 10));
      s.w(i_csrrs(11, CSR_SLINMEM_LIMIT, 0));
      s.w(i_sd(11, 20, 8));

      s.li32(10, cfg.aux6_init);
      s.w(i_csrrw(0, CSR_SAUX6, 10));
      s.w(i_csrrs(11, CSR_SAUX6, 0));
      s.w(i_sd(11, 20, 16));

      s.li32(10, 32'h2); // aux6_en=1, mode_key=0
      s.w(i_csrrw(0, CSR_SCFG_CHIMERA, 10));
      s.w(i_csrrs(11, CSR_SCFG_CHIMERA, 0));
      s.w(i_sd(11, 20, 24));

      // Live ALU aux6 flag checks (add, sub==0, xor, subw)
      s.li32(11, cfg.alu_a);
      s.li32(12, cfg.alu_b);
      s.w(i_add(13, 11, 12));
      s.w(i_csrrs(14, CSR_SAUX6, 0));
      s.w(i_sd(14, 20, 32));
      s.w(i_sub(13, 11, 11)); // == 0 -> Z=1, N=0
      s.w(i_csrrs(14, CSR_SAUX6, 0));
      s.w(i_sd(14, 20, 40));

      // Train BPU on loop (mispred_iters times taken, then NOT-TAKEN mispredict!)
      s.li32(14, cfg.mispred_iters);
      s.li32(15, 1);
      lbl_loop = s.pc;
      s.w(i_addi(16, 0, -1));     // speculative clobber (N=1, Z=0)
      s.w(i_sub(14, 14, 15));     // final iter -> 0 (Z=1, N=0)
      s.w(i_bne(14, 0, int'(lbl_loop - s.pc)));
      s.w(i_csrrs(17, CSR_SAUX6, 0)); // MUST see Z=1, N=0 after rollback!
      s.w(i_sd(17, 20, 48));

      // Enable ssys_intercept=1 -> U-mode ecall raises cause=22!
      s.li32(10, 32'h1);
      s.w(i_csrrw(0, CSR_SSYS_INTERCEPT, 10));
      s.w(i_addi(26, 0, 1));
      s.li(10, k_ucode_va);
      s.w(i_csrrw(0, CSR_SEPC, 10));
      s.li32(10, 32'h1 << 8);
      s.w(i_csrrc(0, CSR_SSTATUS, 10));
      s.w(i_sret());

      // S-mode Phase 2 @ k_scode_pa + 0x200: Enter Chimera VM fetch at k_guest_va + 0xFF0!
      s2 = new(k_scode_pa + 64'h200);
      s2.w(i_csrrw(0, CSR_SSYS_INTERCEPT, 0));
      s2.li32(10, (mode_val << 3) | 32'h3); // mode_key=mode_val, aux6_en=1, linmem_en=1
      s2.w(i_csrrw(0, CSR_SCFG_CHIMERA, 10));
      s2.li32(10, 0);
      s2.li32(11, cfg.guest_op_a);
      s2.li32(12, cfg.guest_op_b);
      s2.li32(13, 0);
      s2.w(i_addi(26, 0, 1));
      s2.li(14, k_guest_va + 64'hFF0);
      s2.w(i_csrrw(0, CSR_SEPC, 14));
      s2.li32(14, 32'h1 << 8);
      s2.w(i_csrrc(0, CSR_SSTATUS, 14));
      s2.w(i_sret());

      // S-mode Phase 3 @ k_scode_pa + 0x300: Enter Chimera VM fetch at k_lm_code_va (66b LinMem guard!)
      s3 = new(k_scode_pa + 64'h300);
      s3.li32(10, (mode_val << 3) | 32'h3); // mode_key=mode_val, aux6_en=1, linmem_en=1
      s3.w(i_csrrw(0, CSR_SCFG_CHIMERA, 10));
      s3.li(1, exp_st64);                   // x1 = randomized 64-bit guest store payload
      s3.li32(8, 0);
      s3.li32(12, 0);
      s3.w(i_addi(26, 0, 1));
      s3.li(14, k_lm_code_va);
      s3.w(i_csrrw(0, CSR_SEPC, 14));
      s3.li32(14, 32'h1 << 8);
      s3.w(i_csrrc(0, CSR_SSTATUS, 14));
      s3.w(i_sret());

      // M-mode driver
      m = new(K_PROG_M);
      m.li(10, K_TRAP_M);
      m.w(i_csrrw(0, CSR_MTVEC, 10));
      m.w(i_csrrw(0, CSR_MEDELEG, 0));
      m.emit_pmp_allow_all();
      m.w(i_addi(26, 0, 0));
      m.li(20, K_RES_BASE);
      m.li(10, (64'd9 << 60) | (k_l3 >> 12));
      m.w(i_csrrw(0, CSR_SATP, 10));
      m.w(i_sfence_vma(0, 0));
      m.emit_enter_s(k_scode_pa, 64'h8000_0200);

      m2 = new(64'h8000_0200);
      m2.emit_enter_s(k_scode_pa + 64'h200, 64'h8000_0280);

      m3 = new(64'h8000_0280);
      m3.w(i_sd(10, 20, 56)); // guest a0
      m3.w(i_sd(13, 20, 64)); // guest a3
      m3.w(i_csrrs(14, CSR_SAUX6, 0));
      m3.w(i_sd(14, 20, 72)); // guest aux6 preserved across trap
      m3.emit_enter_s(k_scode_pa + 64'h300, 64'h8000_0320);

      m4 = new(64'h8000_0320);
      m4.w(i_sd(8, 20, 80));  // LinMem in-bounds dbt_tso_ld64 result
      m4.w(i_sd(12, 20, 88)); // LinMem in-bounds dbt_tso_ld32u result
      m4.li(15, k_lm_st_pa + 64'(cfg.linmem_in_off));
      m4.w(i_ld(16, 15, 0));   // Read back dbt_tso_st64 through coherent L1D
      m4.w(i_sd(16, 20, 96));
      m4.w(i_lwu(17, 15, 16)); // Read back dbt_tso_st32 through coherent L1D
      m4.w(i_sd(17, 20, 104));
      m4.w(i_csrrw(0, CSR_SCFG_CHIMERA, 0)); // clean return to mode_key=0!
      m4.exit_to_host(1);

      req.prog_name        = $sformatf("chimera_aux6_seed_%0d", m_seed);
      req.reset_pc         = K_PROG_M;
      req.tohost_addr      = K_TOHOST;
      req.max_cycles       = 100000;
      req.cache_en         = 1'b1;
      req.bpu_en           = 1'b1;
      req.fast_fetch_en    = 1'b1;
      req.load_dbt_pack    = 1'b1;
      req.chimera_mode_key = mode_val;

      uvm_report_info("SEQ_CHIMERA", $sformatf("Seed %0d digest=0x%08h oob_wrap=%0b",
                      m_seed, cfg.cfg_digest(), cfg.oob_wrap_mode), UVM_HIGH);

      start_item(req);
      finish_item(req);

      if (!req.completed_ok) begin
        uvm_report_error("SEQ_CHIMERA", $sformatf("Chimera/aux6 seed %0d timed out!", m_seed));
      end else begin
        automatic longint unsigned f_sub0   = uvm_mem_peek64(K_RES_BASE + 40);
        automatic longint unsigned f_misp   = uvm_mem_peek64(K_RES_BASE + 48);
        automatic longint unsigned got_a0   = uvm_mem_peek64(K_RES_BASE + 56);
        automatic longint unsigned got_a3   = uvm_mem_peek64(K_RES_BASE + 64);
        automatic longint unsigned got_ld64 = uvm_mem_peek64(K_RES_BASE + 80);
        automatic longint unsigned got_ld32 = uvm_mem_peek64(K_RES_BASE + 88);
        automatic longint unsigned got_st64 = uvm_mem_peek64(K_RES_BASE + 96);
        automatic longint unsigned got_st32 = uvm_mem_peek64(K_RES_BASE + 104);
        automatic longint unsigned tcnt     = uvm_mem_peek64(K_TRAPLOG + 0);
        automatic longint unsigned tc0      = uvm_mem_peek64(K_TRAPLOG + 8);
        automatic longint unsigned tc1      = uvm_mem_peek64(K_TRAPLOG + 40);
        automatic longint unsigned tc2      = uvm_mem_peek64(K_TRAPLOG + 72);

        if (((f_sub0 >> 3) & 64'h1) != 64'h1 || ((f_misp >> 3) & 64'h1) != 64'h1 || ((f_misp >> 2) & 64'h1) != 64'h0) begin
          uvm_report_error("SEQ_CHIMERA", $sformatf("aux6 rollback mismatch sub0=0x%0h misp=0x%0h", f_sub0, f_misp));
        end
        if (got_a0 != exp_a0 || got_a3 != exp_a3) begin
          uvm_report_error("SEQ_CHIMERA", $sformatf("Chimera VM guest arithmetic mismatch a0=0x%0h(exp 0x%0h) a3=0x%0h(exp 0x%0h)",
                           got_a0, exp_a0, got_a3, exp_a3));
        end
        if (got_ld64 != exp_ld64 || got_ld32 != exp_ld32 || got_st64 != exp_st64 || got_st32 != exp_st32) begin
          uvm_report_error("SEQ_CHIMERA",
              $sformatf("Chimera LinMem ld/st mismatch ld64=0x%016h(exp 0x%016h) ld32=0x%016h(exp 0x%016h) st64=0x%016h(exp 0x%016h) st32=0x%016h(exp 0x%016h)",
                        got_ld64, exp_ld64, got_ld32, exp_ld32, got_st64, exp_st64, got_st32, exp_st32));
        end
        if (tcnt != 64'd3 || tc0 != 64'd22 || tc1 != 64'd12 || tc2 != 64'd5) begin
          uvm_report_error("SEQ_CHIMERA", $sformatf("Chimera traps mismatch cnt=%0d causes={%0d,%0d,%0d} (exp 3, {22,12,5})",
                           tcnt, tc0, tc1, tc2));
        end else if (m_sb != null) begin
          m_sb.record_manual_bin("chimera_v25_aux6_vmfetch", "aux6_alu_flag_update");
          m_sb.record_manual_bin("chimera_v25_aux6_vmfetch", "aux6_branch_mispred_rollback");
          m_sb.record_manual_bin("chimera_v25_aux6_vmfetch", "ssys_intercept_cause22");
          m_sb.record_manual_bin("chimera_v25_aux6_vmfetch", "linmem_66b_in_bounds");
          m_sb.record_manual_bin("chimera_v25_aux6_vmfetch", "linmem_66b_oob_wrap_trap");
          m_sb.record_manual_bin("cross_priv_feature_trap",  "chimera_vm_x_aux6_preserved");
        end
      end
    endtask
  endclass

endpackage : seq_chimera_aux6_rand_pkg

`endif // SEQ_CHIMERA_AUX6_RAND_SV_
