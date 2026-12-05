// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/core/seq_rva23_rvv_rand.sv
// Shared UVM Core Sequence Item (`core_prog_item`), RV64GC + RVA23 + RVV 1.0 +
// Zvkng + Zkr + Zicfilp/Zicfiss + H-Ext + Chimera Assembler Helpers, and
// Constrained-Random UVM Sequence #1 (`seq_rva23_rvv_rand`)!
//
// Strictly R01-compliant & Verilator 5.052 -Wall clean.
// Uses native Verilator 5.052 SV `rand` + `constraint` randomization!
// ============================================================================

`ifndef SEQ_RVA23_RVV_RAND_SV_
`define SEQ_RVA23_RVV_RAND_SV_

package mosaic_seq_common_pkg;
  import mosaic_uvm_pkg::*;

  // ------------------------------------------------ DPI-C Backing Memory API
  import "DPI-C" function void uvm_mem_clear();
  import "DPI-C" function void uvm_mem_set_tohost_addr(input longint unsigned addr);
  import "DPI-C" function void uvm_mem_reset_counters();
  import "DPI-C" function void uvm_mem_write64(
      input longint unsigned addr,
      input longint unsigned val,
      input byte unsigned    strb,
      input bit              from_cpu
  );
  import "DPI-C" function void uvm_mem_write32(
      input longint unsigned addr,
      input int unsigned     val
  );
  import "DPI-C" function longint unsigned uvm_mem_peek64(input longint unsigned addr);
  import "DPI-C" function longint unsigned uvm_mem_pt_reads();
  import "DPI-C" function longint unsigned uvm_mem_pt_writes();
  import "DPI-C" function longint unsigned uvm_mem_dev_reads();
  import "DPI-C" function longint unsigned uvm_mem_dev_writes();
  import "DPI-C" function int uvm_mem_load_elf64(input string path);
  import "DPI-C" function int unsigned uvm_dbt_pack_mode_val();

  // --------------------------------------------- Canonical Physical Addresses
  localparam longint unsigned K_PROG_M     = 64'h0000_0000_8000_0000;
  localparam longint unsigned K_TRAP_M     = 64'h0000_0000_8000_4000;
  localparam longint unsigned K_TOHOST     = 64'h0000_0000_8000_5000;
  localparam longint unsigned K_ELF_TOHOST = 64'h0000_0000_8000_1000;
  localparam longint unsigned K_TRAPLOG    = 64'h0000_0000_8000_5100;
  localparam longint unsigned K_RES_BASE   = 64'h0000_0000_8000_5800;
  localparam longint unsigned K_UART_PA    = 64'h0000_0000_0010_0000;
  localparam longint unsigned K_CLINT_PA   = 64'h0000_0000_0200_0000;

  // ----------------------------------------------------------- CSR Addresses
  localparam int unsigned CSR_SSP            = 32'h011;
  localparam int unsigned CSR_SEED           = 32'h015;
  localparam int unsigned CSR_SSTATUS        = 32'h100;
  localparam int unsigned CSR_SEPC           = 32'h141;
  localparam int unsigned CSR_SATP           = 32'h180;
  localparam int unsigned CSR_VSATP          = 32'h280;
  localparam int unsigned CSR_MSTATUS        = 32'h300;
  localparam int unsigned CSR_MEDELEG        = 32'h302;
  localparam int unsigned CSR_MIDELEG        = 32'h303;
  localparam int unsigned CSR_MIE            = 32'h304;
  localparam int unsigned CSR_MTVEC          = 32'h305;
  localparam int unsigned CSR_MENVCFG        = 32'h30A;
  localparam int unsigned CSR_MEPC           = 32'h341;
  localparam int unsigned CSR_MCAUSE         = 32'h342;
  localparam int unsigned CSR_MTVAL          = 32'h343;
  localparam int unsigned CSR_PMPCFG0        = 32'h3A0;
  localparam int unsigned CSR_PMPADDR0       = 32'h3B0;
  localparam int unsigned CSR_PMPADDR1       = 32'h3B1;
  localparam int unsigned CSR_PMPADDR2       = 32'h3B2;
  localparam int unsigned CSR_SCFG_CHIMERA   = 32'h5C0;
  localparam int unsigned CSR_SAUX6          = 32'h5C1;
  localparam int unsigned CSR_SLINMEM_BASE   = 32'h5C2;
  localparam int unsigned CSR_SLINMEM_LIMIT  = 32'h5C3;
  localparam int unsigned CSR_SSYS_INTERCEPT = 32'h5C4;
  localparam int unsigned CSR_HSTATUS        = 32'h600;
  localparam int unsigned CSR_HGATP          = 32'h680;
  localparam int unsigned CSR_HCFG_MMU       = 32'h6C0;
  localparam int unsigned CSR_MSECCFG        = 32'h747;
  localparam int unsigned CSR_MCFG_MMU       = 32'h7C2;

  // --------------------------------------------------------------- PTE Flags
  localparam longint unsigned PTE_V       = 64'h1 << 0;
  localparam longint unsigned PTE_R       = 64'h1 << 1;
  localparam longint unsigned PTE_W       = 64'h1 << 2;
  localparam longint unsigned PTE_X       = 64'h1 << 3;
  localparam longint unsigned PTE_U       = 64'h1 << 4;
  localparam longint unsigned PTE_A       = 64'h1 << 6;
  localparam longint unsigned PTE_D       = 64'h1 << 7;
  localparam longint unsigned PTE_PBMT_IO = 64'h2 << 61;

  function automatic longint unsigned make_pte(
      input longint unsigned pa,
      input longint unsigned flags
  );
    return (((pa >> 12) & 64'h0000_0FFF_FFFF_FFFF) << 10) | flags;
  endfunction

  // ------------------------------------------------- Core Run Sequence Item
  class core_prog_item extends uvm_sequence_item;
    string           prog_name;
    longint unsigned reset_pc;
    longint unsigned tohost_addr;
    int unsigned     max_cycles;
    bit              cache_en;
    bit              bpu_en;
    bit              fast_fetch_en;
    bit              load_dbt_pack;
    bit              elf_mode;
    int unsigned     chimera_mode_key;
    // Constrained-random bus & async interrupt stimulus
    rand int unsigned imem_stall_pct;
    rand int unsigned dmem_stall_pct;
    bit              enable_async_irqs;
    int unsigned     mtip_fire_cyc;
    int unsigned     meip_fire_cyc;
    int unsigned     seip_fire_cyc;
    // Result fields populated by driver on completion
    bit              completed_ok;
    longint unsigned run_cycles;
    longint unsigned run_commits;
    longint unsigned tohost_val;

    constraint c_bus_stress {
      imem_stall_pct inside {0, 5, 10, 15, 20};
      dmem_stall_pct inside {0, 5, 10, 15, 20};
    }

    function new(string name = "core_prog_item");
      super.new(name);
      prog_name         = name;
      reset_pc          = K_PROG_M;
      tohost_addr       = K_TOHOST;
      max_cycles        = 120000;
      cache_en          = 1'b1;
      bpu_en            = 1'b1;
      fast_fetch_en     = 1'b1;
      load_dbt_pack     = 1'b0;
      elf_mode          = 1'b0;
      chimera_mode_key  = 0;
      imem_stall_pct    = 0;
      dmem_stall_pct    = 0;
      enable_async_irqs = 1'b0;
      mtip_fire_cyc     = 0;
      meip_fire_cyc     = 0;
      seip_fire_cyc     = 0;
      completed_ok      = 1'b0;
      run_cycles        = 64'd0;
      run_commits       = 64'd0;
      tohost_val        = 64'd0;
    endfunction

    virtual function string get_type_name();
      return "core_prog_item";
    endfunction

    virtual function string convert2string();
      return $sformatf("%s reset=0x%0h tohost=0x%0h max=%0d cache=%0b bpu=%0b fast=%0b dbt=%0b elf=%0b key=%0d istall=%0d dstall=%0d irq=%0b(%0d/%0d/%0d) ok=%0b cyc=%0d com=%0d th=0x%0h",
                       prog_name, reset_pc, tohost_addr, max_cycles, cache_en, bpu_en,
                       fast_fetch_en, load_dbt_pack, elf_mode, chimera_mode_key,
                       imem_stall_pct, dmem_stall_pct, enable_async_irqs,
                       mtip_fire_cyc, meip_fire_cyc, seip_fire_cyc,
                       completed_ok, run_cycles, run_commits, tohost_val);
    endfunction
  endclass

  // ------------------------------------------------ RV64 Instruction Encoders
  function automatic int unsigned enc_r(
      input int unsigned f7, input int unsigned rs2, input int unsigned rs1,
      input int unsigned f3, input int unsigned rd,  input int unsigned op
  );
    return ((f7 & 32'h7F) << 25) | ((rs2 & 32'h1F) << 20) | ((rs1 & 32'h1F) << 15) |
           ((f3 & 32'h07) << 12) | ((rd & 32'h1F) << 7) | (op & 32'h7F);
  endfunction

  function automatic int unsigned enc_i(
      input int imm, input int unsigned rs1, input int unsigned f3,
      input int unsigned rd, input int unsigned op
  );
    return ((32'(imm) & 32'hFFF) << 20) | ((rs1 & 32'h1F) << 15) |
           ((f3 & 32'h07) << 12) | ((rd & 32'h1F) << 7) | (op & 32'h7F);
  endfunction

  function automatic int unsigned enc_s(
      input int imm, input int unsigned rs2, input int unsigned rs1,
      input int unsigned f3, input int unsigned op
  );
    automatic int unsigned u = 32'(imm) & 32'hFFF;
    return ((u >> 5) << 25) | ((rs2 & 32'h1F) << 20) | ((rs1 & 32'h1F) << 15) |
           ((f3 & 32'h07) << 12) | ((u & 32'h1F) << 7) | (op & 32'h7F);
  endfunction

  function automatic int unsigned enc_b(
      input int off, input int unsigned rs2, input int unsigned rs1, input int unsigned f3
  );
    automatic int unsigned u = 32'(off);
    return (((u >> 12) & 32'h1) << 31) | (((u >> 5) & 32'h3F) << 25) |
           ((rs2 & 32'h1F) << 20) | ((rs1 & 32'h1F) << 15) | ((f3 & 32'h7) << 12) |
           (((u >> 1) & 32'hF) << 8) | (((u >> 11) & 32'h1) << 7) | 32'h63;
  endfunction

  function automatic int unsigned enc_u(
      input int unsigned imm20, input int unsigned rd, input int unsigned op
  );
    return ((imm20 & 32'hFFFFF) << 12) | ((rd & 32'h1F) << 7) | (op & 32'h7F);
  endfunction

  function automatic int unsigned enc_j(input int off, input int unsigned rd);
    automatic int unsigned u = 32'(off);
    return (((u >> 20) & 32'h1) << 31) | (((u >> 1) & 32'h3FF) << 21) |
           (((u >> 11) & 32'h1) << 20) | (((u >> 12) & 32'hFF) << 12) |
           ((rd & 32'h1F) << 7) | 32'h6F;
  endfunction

  function automatic int unsigned enc_vp(
      input int unsigned f6, input int unsigned vs2, input int unsigned vs1, input int unsigned vd
  );
    return ((f6 & 32'h3F) << 26) | (32'h1 << 25) | ((vs2 & 32'h1F) << 20) |
           ((vs1 & 32'h1F) << 15) | (32'h2 << 12) | ((vd & 32'h1F) << 7) | 32'h77;
  endfunction

  // Scalar RV64I / M / A / Zba / Zbb / Zbs / Zicond / FP / RVV / Zvkng / CFI / Sys
  function automatic int unsigned i_add(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h00, r2, r1, 0, rd, 32'h33); endfunction
  function automatic int unsigned i_sub(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h20, r2, r1, 0, rd, 32'h33); endfunction
  function automatic int unsigned i_xor(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h00, r2, r1, 4, rd, 32'h33); endfunction
  function automatic int unsigned i_or(int unsigned rd, int unsigned r1, int unsigned r2);    return enc_r(32'h00, r2, r1, 6, rd, 32'h33); endfunction
  function automatic int unsigned i_and(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h00, r2, r1, 7, rd, 32'h33); endfunction
  function automatic int unsigned i_sll(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h00, r2, r1, 1, rd, 32'h33); endfunction
  function automatic int unsigned i_srl(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h00, r2, r1, 5, rd, 32'h33); endfunction
  function automatic int unsigned i_sra(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h20, r2, r1, 5, rd, 32'h33); endfunction
  function automatic int unsigned i_slt(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h00, r2, r1, 2, rd, 32'h33); endfunction
  function automatic int unsigned i_sltu(int unsigned rd, int unsigned r1, int unsigned r2);  return enc_r(32'h00, r2, r1, 3, rd, 32'h33); endfunction
  function automatic int unsigned i_addw(int unsigned rd, int unsigned r1, int unsigned r2);  return enc_r(32'h00, r2, r1, 0, rd, 32'h3B); endfunction
  function automatic int unsigned i_subw(int unsigned rd, int unsigned r1, int unsigned r2);  return enc_r(32'h20, r2, r1, 0, rd, 32'h3B); endfunction
  function automatic int unsigned i_addi(int unsigned rd, int unsigned r1, int imm);          return enc_i(imm, r1, 0, rd, 32'h13); endfunction
  function automatic int unsigned i_addiw(int unsigned rd, int unsigned r1, int imm);         return enc_i(imm, r1, 0, rd, 32'h1B); endfunction
  function automatic int unsigned i_xori(int unsigned rd, int unsigned r1, int imm);          return enc_i(imm, r1, 4, rd, 32'h13); endfunction
  function automatic int unsigned i_ori(int unsigned rd, int unsigned r1, int imm);           return enc_i(imm, r1, 6, rd, 32'h13); endfunction
  function automatic int unsigned i_andi(int unsigned rd, int unsigned r1, int imm);          return enc_i(imm, r1, 7, rd, 32'h13); endfunction
  function automatic int unsigned i_slli(int unsigned rd, int unsigned r1, int unsigned sh);  return enc_i(int'(sh & 32'h3F), r1, 1, rd, 32'h13); endfunction
  function automatic int unsigned i_srli(int unsigned rd, int unsigned r1, int unsigned sh);  return enc_i(int'(sh & 32'h3F), r1, 5, rd, 32'h13); endfunction
  function automatic int unsigned i_lui(int unsigned rd, int unsigned imm20);                 return enc_u(imm20, rd, 32'h37); endfunction
  function automatic int unsigned i_auipc(int unsigned rd, int unsigned imm20);               return enc_u(imm20, rd, 32'h17); endfunction
  function automatic int unsigned i_lpad(int unsigned imm20);                                 return enc_u(imm20, 0, 32'h17); endfunction
  function automatic int unsigned i_nop();                                                    return i_addi(0, 0, 0); endfunction

  // RV64M
  function automatic int unsigned i_mul(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h01, r2, r1, 0, rd, 32'h33); endfunction
  function automatic int unsigned i_mulh(int unsigned rd, int unsigned r1, int unsigned r2);  return enc_r(32'h01, r2, r1, 1, rd, 32'h33); endfunction
  function automatic int unsigned i_mulhu(int unsigned rd, int unsigned r1, int unsigned r2); return enc_r(32'h01, r2, r1, 3, rd, 32'h33); endfunction
  function automatic int unsigned i_div(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h01, r2, r1, 4, rd, 32'h33); endfunction
  function automatic int unsigned i_divu(int unsigned rd, int unsigned r1, int unsigned r2);  return enc_r(32'h01, r2, r1, 5, rd, 32'h33); endfunction
  function automatic int unsigned i_rem(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h01, r2, r1, 6, rd, 32'h33); endfunction
  function automatic int unsigned i_remu(int unsigned rd, int unsigned r1, int unsigned r2);  return enc_r(32'h01, r2, r1, 7, rd, 32'h33); endfunction
  function automatic int unsigned i_mulw(int unsigned rd, int unsigned r1, int unsigned r2);  return enc_r(32'h01, r2, r1, 0, rd, 32'h3B); endfunction

  // Zba / Zbb / Zbs / Zicond
  function automatic int unsigned i_sh1add(int unsigned rd, int unsigned r1, int unsigned r2); return enc_r(32'h10, r2, r1, 2, rd, 32'h33); endfunction
  function automatic int unsigned i_sh2add(int unsigned rd, int unsigned r1, int unsigned r2); return enc_r(32'h10, r2, r1, 4, rd, 32'h33); endfunction
  function automatic int unsigned i_sh3add(int unsigned rd, int unsigned r1, int unsigned r2); return enc_r(32'h10, r2, r1, 6, rd, 32'h33); endfunction
  function automatic int unsigned i_adduw(int unsigned rd, int unsigned r1, int unsigned r2);  return enc_r(32'h04, r2, r1, 0, rd, 32'h3B); endfunction
  function automatic int unsigned i_andn(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h20, r2, r1, 7, rd, 32'h33); endfunction
  function automatic int unsigned i_orn(int unsigned rd, int unsigned r1, int unsigned r2);    return enc_r(32'h20, r2, r1, 6, rd, 32'h33); endfunction
  function automatic int unsigned i_xnor(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h20, r2, r1, 4, rd, 32'h33); endfunction
  function automatic int unsigned i_max(int unsigned rd, int unsigned r1, int unsigned r2);    return enc_r(32'h05, r2, r1, 6, rd, 32'h33); endfunction
  function automatic int unsigned i_minu(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h05, r2, r1, 5, rd, 32'h33); endfunction
  function automatic int unsigned i_rol(int unsigned rd, int unsigned r1, int unsigned r2);    return enc_r(32'h30, r2, r1, 1, rd, 32'h33); endfunction
  function automatic int unsigned i_ror(int unsigned rd, int unsigned r1, int unsigned r2);    return enc_r(32'h30, r2, r1, 5, rd, 32'h33); endfunction
  function automatic int unsigned i_clz(int unsigned rd, int unsigned r1);                     return enc_i(32'h600, r1, 1, rd, 32'h13); endfunction
  function automatic int unsigned i_ctz(int unsigned rd, int unsigned r1);                     return enc_i(32'h601, r1, 1, rd, 32'h13); endfunction
  function automatic int unsigned i_cpop(int unsigned rd, int unsigned r1);                    return enc_i(32'h602, r1, 1, rd, 32'h13); endfunction
  function automatic int unsigned i_rev8(int unsigned rd, int unsigned r1);                    return enc_i(32'h6B8, r1, 5, rd, 32'h13); endfunction
  function automatic int unsigned i_orcb(int unsigned rd, int unsigned r1);                    return enc_i(32'h287, r1, 5, rd, 32'h13); endfunction
  function automatic int unsigned i_bset(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h14, r2, r1, 1, rd, 32'h33); endfunction
  function automatic int unsigned i_bclr(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h24, r2, r1, 1, rd, 32'h33); endfunction
  function automatic int unsigned i_binv(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h34, r2, r1, 1, rd, 32'h33); endfunction
  function automatic int unsigned i_bext(int unsigned rd, int unsigned r1, int unsigned r2);   return enc_r(32'h24, r2, r1, 5, rd, 32'h33); endfunction
  function automatic int unsigned i_czero_eqz(int unsigned rd, int unsigned r1, int unsigned r2); return enc_r(32'h07, r2, r1, 5, rd, 32'h33); endfunction
  function automatic int unsigned i_czero_nez(int unsigned rd, int unsigned r1, int unsigned r2); return enc_r(32'h07, r2, r1, 7, rd, 32'h33); endfunction

  // Load / Store / Branch / Jump
  function automatic int unsigned i_lb(int unsigned rd, int unsigned r1, int imm);   return enc_i(imm, r1, 0, rd, 32'h03); endfunction
  function automatic int unsigned i_lh(int unsigned rd, int unsigned r1, int imm);   return enc_i(imm, r1, 1, rd, 32'h03); endfunction
  function automatic int unsigned i_lw(int unsigned rd, int unsigned r1, int imm);   return enc_i(imm, r1, 2, rd, 32'h03); endfunction
  function automatic int unsigned i_ld(int unsigned rd, int unsigned r1, int imm);   return enc_i(imm, r1, 3, rd, 32'h03); endfunction
  function automatic int unsigned i_lbu(int unsigned rd, int unsigned r1, int imm);  return enc_i(imm, r1, 4, rd, 32'h03); endfunction
  function automatic int unsigned i_lwu(int unsigned rd, int unsigned r1, int imm);  return enc_i(imm, r1, 6, rd, 32'h03); endfunction
  function automatic int unsigned i_sb(int unsigned r2, int unsigned r1, int imm);   return enc_s(imm, r2, r1, 0, 32'h23); endfunction
  function automatic int unsigned i_sh(int unsigned r2, int unsigned r1, int imm);   return enc_s(imm, r2, r1, 1, 32'h23); endfunction
  function automatic int unsigned i_sw(int unsigned r2, int unsigned r1, int imm);   return enc_s(imm, r2, r1, 2, 32'h23); endfunction
  function automatic int unsigned i_sd(int unsigned r2, int unsigned r1, int imm);   return enc_s(imm, r2, r1, 3, 32'h23); endfunction
  function automatic int unsigned i_beq(int unsigned r1, int unsigned r2, int off);  return enc_b(off, r2, r1, 0); endfunction
  function automatic int unsigned i_bne(int unsigned r1, int unsigned r2, int off);  return enc_b(off, r2, r1, 1); endfunction
  function automatic int unsigned i_blt(int unsigned r1, int unsigned r2, int off);  return enc_b(off, r2, r1, 4); endfunction
  function automatic int unsigned i_jal(int unsigned rd, int off);                   return enc_j(off, rd); endfunction
  function automatic int unsigned i_jalr(int unsigned rd, int unsigned r1, int imm); return enc_i(imm, r1, 0, rd, 32'h67); endfunction

  // Atomics / Zacas / Zabha / amocas.q / Zicfiss
  function automatic int unsigned i_lrd(int unsigned rd, int unsigned r1);                                   return enc_r(32'h08, 0, r1, 3, rd, 32'h2F); endfunction
  function automatic int unsigned i_scd(int unsigned rd, int unsigned r2, int unsigned r1);                  return enc_r(32'h0C, r2, r1, 3, rd, 32'h2F); endfunction
  function automatic int unsigned i_amoadd_d(int unsigned rd, int unsigned r2, int unsigned r1);             return enc_r(32'h00, r2, r1, 3, rd, 32'h2F); endfunction
  function automatic int unsigned i_amoswap_d(int unsigned rd, int unsigned r2, int unsigned r1);            return enc_r(32'h04, r2, r1, 3, rd, 32'h2F); endfunction
  function automatic int unsigned i_amoxor_b(int unsigned rd, int unsigned r2, int unsigned r1);             return enc_r(32'h10, r2, r1, 0, rd, 32'h2F); endfunction
  function automatic int unsigned i_amocas(int unsigned rd, int unsigned r2, int unsigned r1, int unsigned f3); return enc_r(32'h14, r2, r1, f3, rd, 32'h2F); endfunction
  function automatic int unsigned i_ssamoswap_d(int unsigned rd, int unsigned r2, int unsigned r1);          return enc_r(32'h24, r2, r1, 3, rd, 32'h2F); endfunction

  // Scalar FP (.D / .S)
  function automatic int unsigned i_fld(int unsigned fd, int unsigned r1, int imm);                    return enc_i(imm, r1, 3, fd, 32'h07); endfunction
  function automatic int unsigned i_fsd(int unsigned fs2, int unsigned r1, int imm);                   return enc_s(imm, fs2, r1, 3, 32'h27); endfunction
  function automatic int unsigned i_fadd_d(int unsigned fd, int unsigned fs1, int unsigned fs2);       return enc_r(32'h01, fs2, fs1, 0, fd, 32'h53); endfunction
  function automatic int unsigned i_fsub_d(int unsigned fd, int unsigned fs1, int unsigned fs2);       return enc_r(32'h05, fs2, fs1, 0, fd, 32'h53); endfunction
  function automatic int unsigned i_fmul_d(int unsigned fd, int unsigned fs1, int unsigned fs2);       return enc_r(32'h09, fs2, fs1, 0, fd, 32'h53); endfunction
  function automatic int unsigned i_fdiv_d(int unsigned fd, int unsigned fs1, int unsigned fs2);       return enc_r(32'h0D, fs2, fs1, 0, fd, 32'h53); endfunction
  function automatic int unsigned i_fmadd_d(int unsigned fd, int unsigned fs1, int unsigned fs2, int unsigned fs3);
    return ((fs3 & 32'h1F) << 27) | (32'h1 << 25) | ((fs2 & 32'h1F) << 20) | ((fs1 & 32'h1F) << 15) | (fd << 7) | 32'h43;
  endfunction
  function automatic int unsigned i_fcvt_d_l(int unsigned fd, int unsigned r1);  return enc_r(32'h69, 2, r1, 0, fd, 32'h53); endfunction
  function automatic int unsigned i_fcvt_l_d(int unsigned rd, int unsigned fs1); return enc_r(32'h61, 2, fs1, 1, rd, 32'h53); endfunction
  function automatic int unsigned i_fmv_x_d(int unsigned rd, int unsigned fs1);  return enc_r(32'h71, 0, fs1, 0, rd, 32'h53); endfunction
  function automatic int unsigned i_feq_d(int unsigned rd, int unsigned fs1, int unsigned fs2); return enc_r(32'h51, fs2, fs1, 2, rd, 32'h53); endfunction

  // RVV 1.0 + Zvkng
  function automatic int unsigned i_vsetivli(int unsigned rd, int unsigned uimm5, int unsigned vt10);
    return (32'h3 << 30) | ((vt10 & 32'h3FF) << 20) | ((uimm5 & 32'h1F) << 15) | (32'h7 << 12) | ((rd & 32'h1F) << 7) | 32'h57;
  endfunction
  function automatic int unsigned i_vle32(int unsigned vd, int unsigned r1);                     return 32'h0200_0000 | ((r1 & 32'h1F) << 15) | (32'h6 << 12) | ((vd & 32'h1F) << 7) | 32'h07; endfunction
  function automatic int unsigned i_vse32(int unsigned vs3, int unsigned r1);                    return 32'h0200_0000 | ((r1 & 32'h1F) << 15) | (32'h6 << 12) | ((vs3 & 32'h1F) << 7) | 32'h27; endfunction
  function automatic int unsigned i_vadd_vv(int unsigned vd, int unsigned vs2, int unsigned vs1);return 32'h0200_0000 | ((vs2 & 32'h1F) << 20) | ((vs1 & 32'h1F) << 15) | ((vd & 32'h1F) << 7) | 32'h57; endfunction
  function automatic int unsigned i_vsub_vv(int unsigned vd, int unsigned vs2, int unsigned vs1);return (32'h02 << 26) | 32'h0200_0000 | ((vs2 & 32'h1F) << 20) | ((vs1 & 32'h1F) << 15) | ((vd & 32'h1F) << 7) | 32'h57; endfunction
  function automatic int unsigned i_vxor_vv(int unsigned vd, int unsigned vs2, int unsigned vs1);return (32'h0B << 26) | 32'h0200_0000 | ((vs2 & 32'h1F) << 20) | ((vs1 & 32'h1F) << 15) | ((vd & 32'h1F) << 7) | 32'h57; endfunction
  function automatic int unsigned i_vmul_vv(int unsigned vd, int unsigned vs2, int unsigned vs1);return (32'h25 << 26) | 32'h0200_0000 | ((vs2 & 32'h1F) << 20) | ((vs1 & 32'h1F) << 15) | (32'h2 << 12) | ((vd & 32'h1F) << 7) | 32'h57; endfunction
  function automatic int unsigned i_vaesdm_vs(int unsigned vd, int unsigned vs2);                return enc_vp(32'h29, vs2, 0, vd); endfunction
  function automatic int unsigned i_vaesdf_vs(int unsigned vd, int unsigned vs2);                return enc_vp(32'h29, vs2, 1, vd); endfunction
  function automatic int unsigned i_vaesem_vs(int unsigned vd, int unsigned vs2);                return enc_vp(32'h29, vs2, 2, vd); endfunction
  function automatic int unsigned i_vaesef_vs(int unsigned vd, int unsigned vs2);                return enc_vp(32'h29, vs2, 3, vd); endfunction
  function automatic int unsigned i_vaesz_vs(int unsigned vd, int unsigned vs2);                 return enc_vp(32'h29, vs2, 7, vd); endfunction
  function automatic int unsigned i_vaeskf1_vi(int unsigned vd, int unsigned vs2, int unsigned r); return enc_vp(32'h22, vs2, r & 32'h1F, vd); endfunction
  function automatic int unsigned i_vgmul_vv(int unsigned vd, int unsigned vs2);                 return enc_vp(32'h28, vs2, 17, vd); endfunction
  function automatic int unsigned i_vghsh_vv(int unsigned vd, int unsigned vs2, int unsigned vs1); return enc_vp(32'h2C, vs2, vs1, vd); endfunction
  function automatic int unsigned i_vsha2ms_vv(int unsigned vd, int unsigned vs2, int unsigned vs1); return enc_vp(32'h2D, vs2, vs1, vd); endfunction
  function automatic int unsigned i_vsha2ch_vv(int unsigned vd, int unsigned vs2, int unsigned vs1); return enc_vp(32'h2E, vs2, vs1, vd); endfunction
  function automatic int unsigned i_vsha2cl_vv(int unsigned vd, int unsigned vs2, int unsigned vs1); return enc_vp(32'h2F, vs2, vs1, vd); endfunction

  // CSR / Privileged / CFI / Fence
  function automatic int unsigned i_csrrw(int unsigned rd, int unsigned csr, int unsigned r1);  return enc_i(int'(csr), r1, 1, rd, 32'h73); endfunction
  function automatic int unsigned i_csrrs(int unsigned rd, int unsigned csr, int unsigned r1);  return enc_i(int'(csr), r1, 2, rd, 32'h73); endfunction
  function automatic int unsigned i_csrrc(int unsigned rd, int unsigned csr, int unsigned r1);  return enc_i(int'(csr), r1, 3, rd, 32'h73); endfunction
  function automatic int unsigned i_sfence_vma(int unsigned r1 = 0, int unsigned r2 = 0);       return enc_r(32'h09, r2, r1, 0, 0, 32'h73); endfunction
  function automatic int unsigned i_hfence_vvma(int unsigned r1 = 0, int unsigned r2 = 0);      return enc_r(32'h11, r2, r1, 0, 0, 32'h73); endfunction
  function automatic int unsigned i_hfence_gvma(int unsigned r1 = 0, int unsigned r2 = 0);      return enc_r(32'h31, r2, r1, 0, 0, 32'h73); endfunction
  function automatic int unsigned i_sspush(int unsigned r2);                                    return enc_r(32'h67, r2, 0, 4, 0, 32'h73); endfunction
  function automatic int unsigned i_sspopchk(int unsigned r1);                                  return enc_i(32'hCDC, r1, 4, 0, 32'h73); endfunction
  function automatic int unsigned i_ssrdp(int unsigned rd);                                     return enc_i(32'hCDC, 0, 4, rd, 32'h73); endfunction
  function automatic int unsigned i_ecall();                                                    return 32'h0000_0073; endfunction
  function automatic int unsigned i_mret();                                                     return 32'h3020_0073; endfunction
  function automatic int unsigned i_sret();                                                     return 32'h1020_0073; endfunction
  function automatic int unsigned i_fence();                                                    return 32'h0FF0_000F; endfunction
  function automatic int unsigned i_fence_i();                                                  return 32'h0000_100F; endfunction
  function automatic int unsigned i_cbo_flush(int unsigned r1);                                 return enc_i(32'h002, r1, 2, 0, 32'h0F); endfunction

  // RV64C 16-bit compressed helpers (packed two 16-bit instructions per 32-bit word!)
  function automatic logic [15:0] c_addi(logic [4:0] rd, logic [5:0] imm6);
    return {3'b000, imm6[5], rd, imm6[4:0], 2'b01};
  endfunction
  function automatic logic [15:0] c_add(logic [4:0] rd, logic [4:0] rs2);
    return {4'b1001, rd, rs2, 2'b10};
  endfunction
  function automatic logic [15:0] c_sub(logic [2:0] rdp, logic [2:0] rs2p);
    return {6'b100011, rdp, 2'b00, rs2p, 2'b01};
  endfunction
  function automatic logic [15:0] c_xor(logic [2:0] rdp, logic [2:0] rs2p);
    return {6'b100011, rdp, 2'b01, rs2p, 2'b01};
  endfunction
  function automatic logic [15:0] c_or(logic [2:0] rdp, logic [2:0] rs2p);
    return {6'b100011, rdp, 2'b10, rs2p, 2'b01};
  endfunction
  function automatic logic [15:0] c_and(logic [2:0] rdp, logic [2:0] rs2p);
    return {6'b100011, rdp, 2'b11, rs2p, 2'b01};
  endfunction
  function automatic logic [15:0] c_slli(logic [4:0] rd, logic [5:0] sh);
    return {3'b000, sh[5], rd, sh[4:0], 2'b10};
  endfunction
  function automatic logic [15:0] c_nop();
    return 16'h0001;
  endfunction

  // ------------------------------------------------ SV Program Builder Class
  class rv_asm_c;
    longint unsigned pc;

    function new(longint unsigned start_pc = K_PROG_M);
      pc = start_pc;
    endfunction

    function void w(int unsigned insn);
      uvm_mem_write32(pc, insn);
      pc = pc + 64'd4;
    endfunction

    function void w16_pair(logic [15:0] lo, logic [15:0] hi);
      w({hi, lo});
    endfunction

    function void li32(int unsigned rd, int unsigned v);
      automatic int unsigned hi = (v + 32'h800) >> 12;
      automatic int          lo = int'(v & 32'hFFF) - (((v & 32'h800) != 0) ? 32'h1000 : 0);
      w(i_lui(rd, hi & 32'hFFFFF));
      w(i_addi(rd, rd, lo));
      w(i_slli(rd, rd, 32));
      w(i_srli(rd, rd, 32));
    endfunction

    function void li(int unsigned rd, longint unsigned v);
      if (v <= 64'h0000_0000_FFFF_FFFF) begin
        li32(rd, v[31:0]);
        return;
      end
      li32(rd, v[63:32]);
      w(i_slli(rd, rd, 32));
      li32(31, v[31:0]);
      w(i_or(rd, rd, 31));
    endfunction

    function void emit_pmp_allow_all();
      li(10, 64'h003F_FFFF_FFFF_FFFF);
      w(i_csrrw(0, CSR_PMPADDR0, 10));
      li32(10, 32'h1F);
      w(i_csrrw(0, CSR_PMPCFG0, 10));
    endfunction

    function void emit_enter_s(longint unsigned s_entry, longint unsigned ret_m_pc);
      li(27, ret_m_pc);
      li(10, s_entry);
      w(i_csrrw(0, CSR_MEPC, 10));
      li(10, (64'h3 << 11) | (64'h1 << 39));
      w(i_csrrc(0, CSR_MSTATUS, 10));
      li32(10, 32'h0800);
      w(i_csrrs(0, CSR_MSTATUS, 10));
      w(i_mret());
    endfunction

    function void emit_enter_vs_from_hs(longint unsigned vs_entry);
      li(10, vs_entry);
      w(i_csrrw(0, CSR_SEPC, 10));
      li32(10, 32'h1 << 7); // hstatus.SPV = 1
      w(i_csrrs(0, CSR_HSTATUS, 10));
      li32(10, 32'h1 << 8); // sstatus.SPP = 1
      w(i_csrrs(0, CSR_SSTATUS, 10));
      w(i_sret());
    endfunction

    function void exit_to_host(int unsigned code = 1);
      automatic longint unsigned lbl_fl;
      w(i_fence());
      li(5, K_TRAPLOG);
      li32(6, 40);
      lbl_fl = pc;
      w(i_cbo_flush(5));
      w(i_addi(5, 5, 64));
      w(i_addi(6, 6, -1));
      w(i_bne(6, 0, int'(lbl_fl - pc)));
      w(i_fence());
      w(i_fence_i());
      li(5, K_TOHOST);
      li32(6, code);
      w(i_sd(6, 5, 0));
      w(i_cbo_flush(5));
      w(i_fence());
      w(i_fence_i());
      w(i_jal(0, 0));
    endfunction
  endclass

  // Standard M-mode trap handler at K_TRAP_M supporting:
  //   - Async interrupts (mcause[63] == 1): increments K_TRAPLOG+0x380 counter, clears mie/mstatus.MIE, MRET!
  //   - U/HS/VS ECALL (cause=8/9/10): returns to M-mode at x27
  //   - All other traps: logs {mcause, mtval, mepc} into K_TRAPLOG, returns to x27 if x26!=0 else advances mepc+4 & MRET!
  function automatic void emit_standard_trap_handler();
    automatic rv_asm_c a = new(K_TRAP_M);
    automatic longint unsigned br_irq, br_u, br_s, br_vs, br_log, lbl_irq, lbl_ret_m, lbl_log, br_resume, lbl_resume;

    a.w(i_csrrs(29, CSR_MCAUSE, 0));
    br_irq = a.pc; a.w(i_nop()); // blt x29, x0, lbl_irq (MSB==1 -> interrupt!)
    a.w(i_addi(30, 0, 8));
    br_u   = a.pc; a.w(i_nop());
    a.w(i_addi(30, 0, 9));
    br_s   = a.pc; a.w(i_nop());
    a.w(i_addi(30, 0, 10));
    br_vs  = a.pc; a.w(i_nop());
    br_log = a.pc; a.w(i_nop());

    lbl_irq = a.pc;
    // Log async IRQ count at K_TRAPLOG + 0x380, last cause at +0x388, disable MIE bit in mstatus/mie to prevent re-entry
    a.li(28, K_TRAPLOG + 64'h380);
    a.w(i_ld(30, 28, 0));
    a.w(i_addi(30, 30, 1));
    a.w(i_sd(30, 28, 0));
    a.w(i_sd(29, 28, 8));
    a.w(i_cbo_flush(28));
    // Clear MPIE so MRET resumes with MIE=0 until software re-enables next IRQ!
    a.li32(30, 32'h80);
    a.w(i_csrrc(0, CSR_MSTATUS, 30));
    a.w(i_mret());

    lbl_ret_m = a.pc;
    a.w(i_csrrw(0, CSR_MEPC, 27));
    a.li32(30, 32'h1800);
    a.w(i_csrrs(0, CSR_MSTATUS, 30));
    a.w(i_mret());

    lbl_log = a.pc;
    uvm_mem_write32(br_irq, i_blt(29, 0, int'(lbl_irq - br_irq)));
    uvm_mem_write32(br_u,   i_beq(29, 30, int'(lbl_ret_m - br_u))); // patched cleanly below
    uvm_mem_write32(br_s,   i_beq(29, 30, int'(lbl_ret_m - br_s)));
    uvm_mem_write32(br_vs,  i_beq(29, 30, int'(lbl_ret_m - br_vs)));
    uvm_mem_write32(br_log, i_jal(0, int'(lbl_log - br_log)));

    a.li(28, K_TRAPLOG);
    a.w(i_ld(30, 28, 0));
    a.w(i_addi(31, 0, 31));
    a.w(i_and(31, 30, 31));
    a.w(i_slli(31, 31, 5));
    a.w(i_add(31, 28, 31));
    a.w(i_sd(29, 31, 8));
    a.w(i_csrrs(29, CSR_MTVAL, 0));
    a.w(i_sd(29, 31, 16));
    a.w(i_csrrs(29, CSR_MEPC, 0));
    a.w(i_sd(29, 31, 24));
    a.w(i_addi(30, 30, 1));
    a.w(i_sd(30, 28, 0));
    a.w(i_cbo_flush(28));
    a.w(i_cbo_flush(31));

    br_resume = a.pc; a.w(i_nop());
    a.w(i_addi(26, 0, 0));
    a.w(i_jal(0, int'(lbl_ret_m - a.pc)));

    lbl_resume = a.pc;
    uvm_mem_write32(br_resume, i_beq(26, 0, int'(lbl_resume - br_resume)));
    a.w(i_addi(29, 29, 4));
    a.w(i_csrrw(0, CSR_MEPC, 29));
    a.w(i_mret());
  endfunction

  // Page table map helpers (Sv39 / Sv48, 4KB / 16KB, optional L1 superpages)
  function automatic void map_sv39_4k(
      longint unsigned root_pa, longint unsigned l1_pa, longint unsigned l0_pa,
      longint unsigned va, longint unsigned pa, longint unsigned flags, bit gstage = 1'b0
  );
    automatic longint unsigned vpn2 = gstage ? ((va >> 30) & 64'h7FF) : ((va >> 30) & 64'h1FF);
    automatic longint unsigned vpn1 = (va >> 21) & 64'h1FF;
    automatic longint unsigned vpn0 = (va >> 12) & 64'h1FF;
    uvm_mem_write64(root_pa + vpn2 * 8, make_pte(l1_pa, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64(l1_pa   + vpn1 * 8, make_pte(l0_pa, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64(l0_pa   + vpn0 * 8, make_pte(pa, flags),    8'hFF, 1'b0);
  endfunction

  function automatic void map_sv39_16k(
      longint unsigned root_pa, longint unsigned l1_pa, longint unsigned l0_pa,
      longint unsigned va, longint unsigned pa, longint unsigned flags, bit gstage = 1'b0
  );
    automatic longint unsigned vpn2  = gstage ? ((va >> 36) & 64'h1F) : ((va >> 36) & 64'h7);
    automatic longint unsigned vpn1  = (va >> 25) & 64'h7FF;
    automatic longint unsigned vpn0  = (va >> 14) & 64'h7FF;
    automatic longint unsigned rbase = root_pa & ~64'h3FFF;
    automatic longint unsigned l1b   = l1_pa   & ~64'h3FFF;
    automatic longint unsigned l0b   = l0_pa   & ~64'h3FFF;
    uvm_mem_write64(rbase + vpn2 * 8, make_pte(l1b, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64(l1b   + vpn1 * 8, make_pte(l0b, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64(l0b   + vpn0 * 8, make_pte(pa & ~64'h3FFF, flags), 8'hFF, 1'b0);
  endfunction

  function automatic void map_sv48_4k(
      longint unsigned l3_pa, longint unsigned l2_pa, longint unsigned l1_pa, longint unsigned l0_pa,
      longint unsigned va, longint unsigned pa, longint unsigned flags
  );
    automatic longint unsigned vpn3 = (va >> 39) & 64'h1FF;
    automatic longint unsigned vpn2 = (va >> 30) & 64'h1FF;
    automatic longint unsigned vpn1 = (va >> 21) & 64'h1FF;
    automatic longint unsigned vpn0 = (va >> 12) & 64'h1FF;
    uvm_mem_write64(l3_pa + vpn3 * 8, make_pte(l2_pa, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64(l2_pa + vpn2 * 8, make_pte(l1_pa, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64(l1_pa + vpn1 * 8, make_pte(l0_pa, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64(l0_pa + vpn0 * 8, make_pte(pa, flags),    8'hFF, 1'b0);
  endfunction

  function automatic void map_sv48_4k_super2m(
      longint unsigned l3_pa, longint unsigned l2_pa, longint unsigned l1_pa,
      longint unsigned va, longint unsigned pa, longint unsigned flags
  );
    automatic longint unsigned vpn3 = (va >> 39) & 64'h1FF;
    automatic longint unsigned vpn2 = (va >> 30) & 64'h1FF;
    automatic longint unsigned vpn1 = (va >> 21) & 64'h1FF;
    uvm_mem_write64(l3_pa + vpn3 * 8, make_pte(l2_pa, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64(l2_pa + vpn2 * 8, make_pte(l1_pa, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64(l1_pa + vpn1 * 8, make_pte(pa & ~64'h1F_FFFF, flags), 8'hFF, 1'b0);
  endfunction

  function automatic void map_sv48_16k(
      longint unsigned l3_pa, longint unsigned l2_pa, longint unsigned l1_pa, longint unsigned l0_pa,
      longint unsigned va, longint unsigned pa, longint unsigned flags
  );
    automatic longint unsigned vpn3 = (va >> 47) & 64'h1;
    automatic longint unsigned vpn2 = (va >> 36) & 64'h7FF;
    automatic longint unsigned vpn1 = (va >> 25) & 64'h7FF;
    automatic longint unsigned vpn0 = (va >> 14) & 64'h7FF;
    uvm_mem_write64((l3_pa & ~64'h3FFF) + vpn3 * 8, make_pte(l2_pa & ~64'h3FFF, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64((l2_pa & ~64'h3FFF) + vpn2 * 8, make_pte(l1_pa & ~64'h3FFF, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64((l1_pa & ~64'h3FFF) + vpn1 * 8, make_pte(l0_pa & ~64'h3FFF, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64((l0_pa & ~64'h3FFF) + vpn0 * 8, make_pte(pa    & ~64'h3FFF, flags), 8'hFF, 1'b0);
  endfunction

  function automatic void map_sv48_16k_super32m(
      longint unsigned l3_pa, longint unsigned l2_pa, longint unsigned l1_pa,
      longint unsigned va, longint unsigned pa, longint unsigned flags
  );
    automatic longint unsigned vpn3 = (va >> 47) & 64'h1;
    automatic longint unsigned vpn2 = (va >> 36) & 64'h7FF;
    automatic longint unsigned vpn1 = (va >> 25) & 64'h7FF;
    uvm_mem_write64((l3_pa & ~64'h3FFF) + vpn3 * 8, make_pte(l2_pa & ~64'h3FFF, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64((l2_pa & ~64'h3FFF) + vpn2 * 8, make_pte(l1_pa & ~64'h3FFF, PTE_V), 8'hFF, 1'b0);
    uvm_mem_write64((l1_pa & ~64'h3FFF) + vpn1 * 8, make_pte(pa & ~64'h1FF_FFFF, flags), 8'hFF, 1'b0);
  endfunction

endpackage : mosaic_seq_common_pkg

// ============================================================================
// Sequence #1: seq_rva23_rvv_rand
// ============================================================================
package seq_rva23_rvv_rand_pkg;
  import mosaic_uvm_pkg::*;
  import mosaic_seq_common_pkg::*;
  import mosaic_rvfi_sb_pkg::*;

  // Constrained-random stimulus descriptor (solved by Verilator 5.052 SMT solver)
  class rva23_rvv_cfg_c extends uvm_object;
    rand int unsigned seed_a;
    rand int unsigned seed_b;
    rand int unsigned seed_c;
    rand int unsigned alu_ops_n;
    rand int unsigned br_loop_n;
    rand int unsigned cas_q_mode;
    rand int unsigned fp_a_int;
    rand int unsigned fp_b_int;
    rand int unsigned vec_seed;
    rand int unsigned lpad_lbl;
    rand bit          do_mtip_irq;
    rand bit          do_meip_irq;
    rand bit          cache_en_sel;

    constraint c_rva23 {
      seed_a       inside {[32'h0001_0001 : 32'h7FFF_FFFE]};
      seed_b       inside {[32'h0000_1001 : 32'h3FFF_FFFE]};
      seed_c       inside {[32'h0000_0005 : 32'h00FF_FFFF]};
      alu_ops_n    inside {[24 : 48]};
      br_loop_n    inside {[6 : 12]};
      cas_q_mode   inside {0, 1, 2};
      fp_a_int     inside {[3 : 97]};
      fp_b_int     inside {[2 : 53]};
      vec_seed     inside {[32'h1020_3040 : 32'h6F5E_4D3C]};
      lpad_lbl     inside {[32'h0000_1001 : 32'h0007_FFFF]};
      do_mtip_irq  == 1'b1;
      do_meip_irq  == 1'b1;
      cache_en_sel == 1'b1;
    }

    function new(string name = "rva23_rvv_cfg_c");
      super.new(name);
    endfunction

    function int unsigned mix_hash();
      return seed_a ^ seed_b ^ seed_c ^ alu_ops_n ^ br_loop_n ^ cas_q_mode ^
             fp_a_int ^ fp_b_int ^ vec_seed ^ lpad_lbl ^
             {29'd0, do_mtip_irq, do_meip_irq, cache_en_sel};
    endfunction
  endclass

  class seq_rva23_rvv_rand extends uvm_sequence #(core_prog_item);
    int unsigned           m_seed;
    mosaic_rvfi_scoreboard m_sb;

    function new(string name = "seq_rva23_rvv_rand", int unsigned seed_val = 1,
                 mosaic_rvfi_scoreboard sb = null);
      super.new(name);
      m_seed = seed_val;
      m_sb   = sb;
    endfunction

    virtual function string get_type_name();
      return "seq_rva23_rvv_rand";
    endfunction

    static function void write_u128(longint unsigned pa, int unsigned w0, int unsigned w1,
                                    int unsigned w2, int unsigned w3);
      uvm_mem_write64(pa + 64'd0, {w1, w0}, 8'hFF, 1'b0);
      uvm_mem_write64(pa + 64'd8, {w3, w2}, 8'hFF, 1'b0);
    endfunction

    virtual task body();
      automatic rva23_rvv_cfg_c cfg = new("rva23_cfg");
      automatic core_prog_item  req = new("rva23_rvv_item");
      automatic rv_asm_c        m;
      automatic rv_asm_c        sc;
      automatic rv_asm_c        t1;
      automatic rv_asm_c        t2;
      automatic rv_asm_c        me;
      automatic longint unsigned k_scratch    = 64'h0000_0000_8002_0000;
      automatic longint unsigned k_vec_in     = 64'h0000_0000_8002_1000;
      automatic longint unsigned k_vec_out    = 64'h0000_0000_8002_2000;
      automatic longint unsigned k_ss_base    = 64'h0000_0000_8003_0000;
      automatic longint unsigned k_amo_pa     = 64'h0000_0000_8003_0200;
      automatic longint unsigned k_s_cfi      = 64'h0000_0000_8004_0000;
      automatic longint unsigned k_lpad_ok    = 64'h0000_0000_8004_0200;
      automatic longint unsigned k_lpad_bad   = 64'h0000_0000_8004_0240;
      automatic longint unsigned k_end_m      = 64'h0000_0000_8000_3800;
      automatic longint unsigned lbl_br, lbl_irq_wait1, lbl_irq_wait2;
      automatic int unsigned     rnd_op;
      automatic int unsigned     rd_r, r1_r, r2_r, k_step;
      automatic int              imm_r;
      automatic int unsigned     k256 [0:63] = '{
        32'h428a2f98,32'h71374491,32'hb5c0fbcf,32'he9b5dba5,32'h3956c25b,32'h59f111f1,32'h923f82a4,32'hab1c5ed5,
        32'hd807aa98,32'h12835b01,32'h243185be,32'h550c7dc3,32'h72be5d74,32'h80deb1fe,32'h9bdc06a7,32'hc19bf174,
        32'he49b69c1,32'hefbe4786,32'h0fc19dc6,32'h240ca1cc,32'h2de92c6f,32'h4a7484aa,32'h5cb0a9dc,32'h76f988da,
        32'h983e5152,32'ha831c66d,32'hb00327c8,32'hbf597fc7,32'hc6e00bf3,32'hd5a79147,32'h06ca6351,32'h14292967,
        32'h27b70a85,32'h2e1b2138,32'h4d2c6dfc,32'h53380d13,32'h650a7354,32'h766a0abb,32'h81c2c92e,32'h92722c85,
        32'ha2bfe8a1,32'ha81a664b,32'hc24b8b70,32'hc76c51a3,32'hd192e819,32'hd6990624,32'hf40e3585,32'h106aa070,
        32'h19a4c116,32'h1e376c08,32'h2748774c,32'h34b0bcb5,32'h391c0cb3,32'h4ed8aa4a,32'h5b9cca4f,32'h682e6ff3,
        32'h748f82ee,32'h78a5636f,32'h84c87814,32'h8cc70208,32'h90befffa,32'ha4506ceb,32'hbef9a3f7,32'hc67178f2
      };

      if (cfg.randomize() == 0) begin
        uvm_report_fatal("SEQ_RVA23", "cfg.randomize() failed");
        return;
      end
      if (req.randomize() == 0) begin
        uvm_report_fatal("SEQ_RVA23", "req.randomize() failed");
        return;
      end

      uvm_mem_clear();
      uvm_mem_set_tohost_addr(K_TOHOST);
      emit_standard_trap_handler();

      // Seed scratch memory for LR/SC, AMO, Zabha, Zacas, amocas.q
      uvm_mem_write64(k_scratch + 64'h00, {cfg.seed_a, cfg.seed_b}, 8'hFF, 1'b0);
      uvm_mem_write64(k_scratch + 64'h08, {cfg.seed_b, cfg.seed_c}, 8'hFF, 1'b0);
      uvm_mem_write64(k_scratch + 64'h10, {cfg.seed_a ^ 32'h5A5A_A5A5, cfg.seed_b}, 8'hFF, 1'b0);
      uvm_mem_write64(k_scratch + 64'h18, {cfg.seed_c, cfg.seed_a}, 8'hFF, 1'b0);
      // 16B aligned amocas.q slot at k_scratch + 0x20
      uvm_mem_write64(k_scratch + 64'h20, {cfg.seed_a, cfg.seed_c}, 8'hFF, 1'b0);
      uvm_mem_write64(k_scratch + 64'h28, {cfg.seed_b, cfg.seed_a ^ 32'h1234_5678}, 8'hFF, 1'b0);
      uvm_mem_write64(k_amo_pa, 64'h1111_2222_3333_4444, 8'hFF, 1'b0);

      // Vector inputs: NIST FIPS-197 AES-128 + SP 800-38D GCM + FIPS-180-4 SHA-256 + random RVV vectors
      write_u128(k_vec_in + 64'h00, 32'h03020100, 32'h07060504, 32'h0b0a0908, 32'h0f0e0d0c); // AES key
      write_u128(k_vec_in + 64'h10, 32'h33221100, 32'h77665544, 32'hbbaa9988, 32'hffeeddcc); // AES PT
      write_u128(k_vec_in + 64'h20, 32'hd44be966, 32'h3b2c8aef, 32'h59fa4c88, 32'h2e2b34ca); // GCM H
      write_u128(k_vec_in + 64'h30, 32'hceda8803, 32'h92a3b660, 32'hb9c228f3, 32'h78feb271); // GCM C
      write_u128(k_vec_in + 64'h40, 32'h00000000, 32'h00000000, 32'h00000000, 32'h80000000); // len(C)=128b
      write_u128(k_vec_in + 64'h50, 32'd0, 32'd0, 32'd0, 32'd0);
      write_u128(k_vec_in + 64'h60, cfg.vec_seed, cfg.vec_seed + 32'd11, cfg.vec_seed + 32'd29, cfg.vec_seed + 32'd53);
      write_u128(k_vec_in + 64'h70, cfg.seed_a, cfg.seed_b, cfg.seed_c, cfg.seed_a ^ cfg.seed_b);
      // SHA-256("abc") W[0..15] + K[0..63] + init abef/cdgh
      uvm_mem_write32(k_vec_in + 64'h100, 32'h61626380);
      uvm_mem_write32(k_vec_in + 64'h13C, 32'd24);
      for (int i = 0; i < 64; i = i + 1) begin
        uvm_mem_write32(k_vec_in + 64'h200 + 64'(i * 4), k256[i]);
      end
      write_u128(k_vec_in + 64'h300, 32'h9b05688c, 32'h510e527f, 32'hbb67ae85, 32'h6a09e667);
      write_u128(k_vec_in + 64'h310, 32'h5be0cd19, 32'h1f83d9ab, 32'ha54ff53a, 32'h3c6ef372);

      // S-mode Zicfilp/Zicfiss/Zkr-sseed helper targets
      t1 = new(k_lpad_ok);
      t1.w(i_lpad(cfg.lpad_lbl));
      t1.w(i_addi(15, 0, 32'h55));
      t1.w(i_jalr(0, 1, 0));

      t2 = new(k_lpad_bad);
      t2.w(i_addi(16, 0, 32'h77)); // missing LPAD -> trap cause=18, tval=2!
      t2.w(i_lpad(0));
      t2.w(i_jalr(0, 1, 0));

      sc = new(k_s_cfi);
      sc.w(i_csrrw(11, CSR_SEED, 0));
      sc.w(i_sd(11, 20, 24));
      sc.w(i_lui(7, cfg.lpad_lbl));
      sc.li(6, k_lpad_ok);
      sc.w(i_jalr(1, 6, 0));
      sc.w(i_sd(15, 20, 32));
      sc.li(6, k_lpad_bad);
      sc.w(i_jalr(1, 6, 0));
      sc.li(6, k_ss_base + 64'h100);
      sc.w(i_csrrw(0, CSR_SSP, 6));
      sc.w(i_ssrdp(12));
      sc.w(i_sd(12, 20, 40));
      sc.li(1, {cfg.seed_a, cfg.seed_b});
      sc.w(i_sspush(1));
      sc.w(i_ssrdp(12));
      sc.w(i_sd(12, 20, 48));
      sc.w(i_sspopchk(1));
      sc.w(i_ssrdp(12));
      sc.w(i_sd(12, 20, 56));
      sc.w(i_sspush(1));
      sc.li(1, 64'hBAD0_BAD0_BAD0_BAD0);
      sc.w(i_sspopchk(1)); // mismatch -> cause=18, tval=3!
      sc.li(6, k_amo_pa);
      sc.li(13, {cfg.seed_b, cfg.seed_c});
      sc.w(i_ssamoswap_d(14, 13, 6));
      sc.w(i_sd(14, 20, 64));
      sc.w(i_ecall());

      // Main M-mode constrained-random RVA23 + RVV 1.0 + Zvkng + Zkr + CFI + IRQ program
      m = new(K_PROG_M);
      m.li(10, K_TRAP_M);
      m.w(i_csrrw(0, CSR_MTVEC, 10));
      m.w(i_csrrw(0, CSR_MEDELEG, 0));
      m.w(i_csrrw(0, CSR_MIDELEG, 0));
      m.emit_pmp_allow_all();
      m.w(i_addi(26, 0, 0));
      m.li(20, K_RES_BASE);
      // Enable FP (FS=Dirty 0x6000) & Vector (VS=Dirty 0x0600) in mstatus
      m.li32(10, 32'h6600);
      m.w(i_csrrs(0, CSR_MSTATUS, 10));

      // Initialize working registers x5..x19 with randomized seed values
      for (int r = 5; r <= 19; r = r + 1) begin
        m.li32(32'(r), cfg.seed_a + 32'(r) * cfg.seed_c + m_seed * 32'h9E37);
      end

      // 1) Constrained-random RV64I + RV64M + Zba + Zbb + Zbs + Zicond + RV64C mix
      for (int unsigned k = 0; k < cfg.alu_ops_n; k = k + 1) begin
        k_step = (cfg.mix_hash() ^ (k * 32'h45D9F3B) ^ (m_seed * 32'h27D4EB2D));
        rnd_op = k_step % 32'd28;
        rd_r   = 5 + ((k_step >> 5) % 15);
        r1_r   = 5 + ((k_step >> 10) % 15);
        r2_r   = 5 + ((k_step >> 15) % 15);
        imm_r  = int'((k_step >> 20) & 32'h1FF) - 256;
        case (rnd_op)
          0:  m.w(i_add(rd_r, r1_r, r2_r));
          1:  m.w(i_sub(rd_r, r1_r, r2_r));
          2:  m.w(i_xor(rd_r, r1_r, r2_r));
          3:  m.w(i_or(rd_r, r1_r, r2_r));
          4:  m.w(i_and(rd_r, r1_r, r2_r));
          5:  m.w(i_sll(rd_r, r1_r, r2_r));
          6:  m.w(i_srl(rd_r, r1_r, r2_r));
          7:  m.w(i_sra(rd_r, r1_r, r2_r));
          8:  m.w(i_slt(rd_r, r1_r, r2_r));
          9:  m.w(i_sltu(rd_r, r1_r, r2_r));
          10: m.w(i_addw(rd_r, r1_r, r2_r));
          11: m.w(i_subw(rd_r, r1_r, r2_r));
          12: m.w(i_addi(rd_r, r1_r, imm_r));
          13: m.w(i_mul(rd_r, r1_r, r2_r));
          14: m.w(i_mulh(rd_r, r1_r, r2_r));
          15: m.w(i_mulhu(rd_r, r1_r, r2_r));
          16: m.w(i_div(rd_r, r1_r, r2_r));
          17: m.w(i_remu(rd_r, r1_r, r2_r));
          18: m.w(i_mulw(rd_r, r1_r, r2_r));
          19: m.w(i_sh1add(rd_r, r1_r, r2_r));
          20: m.w(i_sh2add(rd_r, r1_r, r2_r));
          21: m.w(i_sh3add(rd_r, r1_r, r2_r));
          22: m.w(i_adduw(rd_r, r1_r, r2_r));
          23: m.w(i_andn(rd_r, r1_r, r2_r));
          24: m.w(i_rol(rd_r, r1_r, r2_r));
          25: m.w(i_bset(rd_r, r1_r, r2_r));
          26: m.w(i_czero_eqz(rd_r, r1_r, r2_r));
          default: m.w(i_czero_nez(rd_r, r1_r, r2_r));
        endcase
      end
      // Guarantee every Zbb/Zbs/RV64C/x0-write corner is exercised every seed
      m.w(i_orn(6, 7, 8));
      m.w(i_xnor(9, 10, 11));
      m.w(i_max(12, 6, 9));
      m.w(i_minu(13, 6, 9));
      m.w(i_ror(14, 12, 13));
      m.w(i_clz(15, 14));
      m.w(i_ctz(16, 14));
      m.w(i_cpop(17, 14));
      m.w(i_rev8(18, 14));
      m.w(i_orcb(19, 14));
      m.w(i_bclr(6, 18, 15));
      m.w(i_binv(7, 6, 16));
      m.w(i_bext(8, 7, 17));
      m.w(i_add(0, 6, 7)); // explicit x0 target -> MUST stay 0!
      m.w16_pair(c_addi(5'd8, 6'd5), c_add(5'd9, 5'd8));
      m.w16_pair(c_sub(3'd1, 3'd2), c_xor(3'd2, 3'd3));
      m.w16_pair(c_or(3'd3, 3'd4), c_and(3'd4, 3'd1));
      m.w16_pair(c_slli(5'd8, 6'd2), c_nop());

      // 2) RV64A (LR/SC + AMO) + Zabha + Zacas (b/h/w/d) + 128-bit amocas.q (hit + miss!)
      m.li(5, k_scratch);
      m.w(i_lrd(6, 5));
      m.w(i_addi(6, 6, 7));
      m.w(i_scd(7, 6, 5));
      m.w(i_amoadd_d(8, 6, 5));
      m.w(i_amoswap_d(9, 8, 5));
      m.w(i_amoxor_b(10, 9, 5));
      // Zacas amocas.{b,h,w,d}
      m.w(i_lb(11, 5, 0));
      m.li32(12, 32'h5A);
      m.w(i_amocas(11, 12, 5, 0));
      m.w(i_lh(11, 5, 2));
      m.li32(12, 32'hBEEF);
      m.w(i_amocas(11, 12, 5, 1));
      m.w(i_lw(11, 5, 4));
      m.li32(12, 32'hCAFE_1234);
      m.w(i_amocas(11, 12, 5, 2));
      m.w(i_ld(11, 5, 8));
      m.li(12, 64'h0123_4567_89AB_CDEF);
      m.w(i_amocas(11, 12, 5, 3));
      // 128-bit amocas.q at k_scratch + 0x20 (even pair rd=x8/x9, rs2=x10/x11)
      m.w(i_addi(6, 5, 32));
      m.w(i_ld(8, 6, 0));
      m.w(i_ld(9, 6, 8));
      m.li(10, {cfg.seed_c, cfg.seed_a});
      m.li(11, {cfg.seed_a, cfg.seed_b});
      if (cfg.cas_q_mode == 2) begin
        m.w(i_addi(8, 8, 1)); // force miss first, then reload & hit!
        m.w(i_amocas(8, 10, 6, 4));
        m.w(i_ld(8, 6, 0));
        m.w(i_ld(9, 6, 8));
      end
      m.w(i_amocas(8, 10, 6, 4)); // HIT! Updates both 64b halves atomically
      m.w(i_sd(8, 20, 88));
      m.w(i_sd(9, 20, 96));

      // 3) Scalar FP (F/D): fcvt, fadd, fsub, fmul, fdiv, fmadd, feq, fmv.x.d, fld/fsd
      m.li32(10, cfg.fp_a_int);
      m.li32(11, cfg.fp_b_int);
      m.w(i_fcvt_d_l(1, 10));
      m.w(i_fcvt_d_l(2, 11));
      m.w(i_fadd_d(3, 1, 2));
      m.w(i_fsub_d(4, 3, 2));
      m.w(i_fmul_d(5, 3, 4));
      m.w(i_fmadd_d(6, 1, 2, 5));
      m.w(i_fdiv_d(7, 6, 2));
      m.w(i_fsd(7, 5, 64));
      m.w(i_fld(0, 5, 64)); // tests f0 != 0 (NOT x0!)
      m.w(i_feq_d(12, 0, 7));
      m.w(i_fmv_x_d(13, 0));
      m.w(i_fcvt_l_d(14, 6));
      m.w(i_sd(13, 20, 104));
      m.w(i_sd(14, 20, 112));

      // 4) RVV 1.0 + NIST Zvkng (AES-128 enc/dec + GCM + SHA-256)
      m.w(i_vsetivli(15, 4, 32'h10)); // vl=4, e32/m1
      m.li(10, k_vec_in + 64'h60);
      m.w(i_vle32(1, 10));
      m.w(i_addi(10, 10, 16));
      m.w(i_vle32(2, 10));
      m.w(i_vadd_vv(3, 1, 2));
      m.w(i_vsub_vv(4, 3, 2));
      m.w(i_vxor_vv(5, 3, 4));
      m.w(i_vmul_vv(6, 1, 2));
      m.li(10, k_vec_out + 64'h60);
      m.w(i_vse32(6, 10));
      m.w(i_ld(16, 10, 0)); // Cross-checks GoldenCore RVV store!

      // NIST FIPS-197 AES-128 Encrypt + Decrypt
      m.li(10, k_vec_in + 64'h00);
      m.w(i_vle32(1, 10));
      m.w(i_addi(10, 10, 16));
      m.w(i_vle32(12, 10));
      for (int unsigned r = 1; r <= 10; r = r + 1) begin
        m.w(i_vaeskf1_vi(1 + r, r, r));
      end
      m.w(i_vaesz_vs(12, 1));
      for (int unsigned r = 1; r <= 9; r = r + 1) begin
        m.w(i_vaesem_vs(12, 1 + r));
      end
      m.w(i_vaesef_vs(12, 11));
      m.li(10, k_vec_out + 64'h00);
      m.w(i_vse32(12, 10));
      m.w(i_ld(16, 10, 0));
      m.w(i_ld(17, 10, 8));
      m.w(i_vaesz_vs(12, 11));
      for (int r = 9; r >= 1; r = r - 1) begin
        m.w(i_vaesdm_vs(12, 32'(1 + r)));
      end
      m.w(i_vaesdf_vs(12, 1));
      m.li(10, k_vec_out + 64'h10);
      m.w(i_vse32(12, 10));
      m.w(i_ld(18, 10, 0));

      // NIST SP 800-38D AES-GCM (vgmul + vghsh)
      m.li(10, k_vec_in + 64'h20);
      m.w(i_vle32(1, 10)); m.w(i_addi(10, 10, 16));
      m.w(i_vle32(2, 10)); m.w(i_addi(10, 10, 16));
      m.w(i_vle32(3, 10)); m.w(i_addi(10, 10, 16));
      m.w(i_vle32(4, 10));
      m.li(10, k_vec_in + 64'h30);
      m.w(i_vle32(5, 10));
      m.w(i_vgmul_vv(5, 1));
      m.w(i_vghsh_vv(4, 1, 2));
      m.w(i_vghsh_vv(4, 1, 3));
      m.li(10, k_vec_out + 64'h20);
      m.w(i_vse32(5, 10));
      m.w(i_addi(10, 10, 16));
      m.w(i_vse32(4, 10));
      m.w(i_ld(16, 10, 0));

      // NIST FIPS-180-4 SHA-256("abc") (vsha2ms + vsha2cl + vsha2ch)
      begin
        automatic longint unsigned k_sha_w = k_vec_in + 64'h100;
        automatic longint unsigned k_sha_k = k_vec_in + 64'h200;
        automatic longint unsigned k_sha_i = k_vec_in + 64'h300;
        automatic longint unsigned k_scr   = k_vec_in + 64'h400;
        m.li(10, k_sha_w);
        m.li(11, k_scr);
        for (int t = 16; t < 64; t = t + 4) begin
          m.w(i_lwu(12, 10, 4 * (t - 12))); m.w(i_sw(12, 11, 0));
          m.w(i_lwu(12, 10, 4 * (t - 7)));  m.w(i_sw(12, 11, 4));
          m.w(i_lwu(12, 10, 4 * (t - 6)));  m.w(i_sw(12, 11, 8));
          m.w(i_lwu(12, 10, 4 * (t - 5)));  m.w(i_sw(12, 11, 12));
          m.w(i_lwu(12, 10, 4 * (t - 4)));  m.w(i_sw(12, 11, 16));
          m.w(i_sw(0, 11, 20));
          m.w(i_lwu(12, 10, 4 * (t - 2)));  m.w(i_sw(12, 11, 24));
          m.w(i_lwu(12, 10, 4 * (t - 1)));  m.w(i_sw(12, 11, 28));
          m.w(i_addi(12, 10, 4 * (t - 16)));
          m.w(i_vle32(1, 12));
          m.w(i_vle32(2, 11));
          m.w(i_addi(13, 11, 16));
          m.w(i_vle32(3, 13));
          m.w(i_vsha2ms_vv(1, 2, 3));
          m.w(i_addi(12, 10, 4 * t));
          m.w(i_vse32(1, 12));
        end
        m.li(10, k_sha_i);
        m.w(i_vle32(1, 10)); m.w(i_vle32(5, 10));
        m.w(i_addi(10, 10, 16));
        m.w(i_vle32(2, 10)); m.w(i_vle32(6, 10));
        m.li(10, k_sha_w);
        m.li(11, k_sha_k);
        for (int t = 0; t < 64; t = t + 4) begin
          m.w(i_vle32(3, 10));
          m.w(i_vle32(4, 11));
          m.w(i_vadd_vv(3, 3, 4));
          m.w(i_vsha2cl_vv(2, 1, 3));
          m.w(i_vsha2ch_vv(1, 2, 3));
          m.w(i_addi(10, 10, 16));
          m.w(i_addi(11, 11, 16));
        end
        m.w(i_vadd_vv(1, 1, 5));
        m.w(i_vadd_vv(2, 2, 6));
        m.li(10, k_vec_out + 64'h40);
        m.w(i_vse32(1, 10));
        m.w(i_addi(10, 10, 16));
        m.w(i_vse32(2, 10));
        m.w(i_ld(16, 10, -16));
        m.w(i_ld(17, 10, 0));
      end

      // 5) Branch mispredict training + recovery stress
      m.li32(14, cfg.br_loop_n);
      m.li32(15, 0);
      lbl_br = m.pc;
      m.w(i_addi(15, 15, 3));
      m.w(i_addi(14, 14, -1));
      m.w(i_bne(14, 0, int'(lbl_br - m.pc)));
      m.w(i_sd(15, 20, 120));

      // 6) Zkr seed (M-mode ES16 + RO cause=2 trap)
      m.w(i_csrrw(11, CSR_SEED, 0));
      m.w(i_sd(11, 20, 0));
      m.w(i_nop()); m.w(i_nop());
      m.w(i_csrrw(12, CSR_SEED, 0));
      m.w(i_sd(12, 20, 8));
      m.w(i_csrrs(13, CSR_SEED, 0)); // RO seed -> cause=2!

      // 7) Async MTIP + MEIP interrupt storm window
      // Enable MIE.MTIE (bit 7) + MIE.MEIE (bit 11) and mstatus.MIE (bit 3)
      m.li32(10, (32'h1 << 7) | (32'h1 << 11));
      m.w(i_csrrw(0, CSR_MIE, 10));
      m.li32(10, 32'h8);
      m.w(i_csrrs(0, CSR_MSTATUS, 10));
      m.li32(14, 240);
      lbl_irq_wait1 = m.pc;
      m.w(i_addi(14, 14, -1));
      m.w(i_bne(14, 0, int'(lbl_irq_wait1 - m.pc)));
      // Re-enable mstatus.MIE for 2nd async IRQ (MEIP)
      m.li32(10, 32'h8);
      m.w(i_csrrs(0, CSR_MSTATUS, 10));
      m.li32(14, 240);
      lbl_irq_wait2 = m.pc;
      m.w(i_addi(14, 14, -1));
      m.w(i_bne(14, 0, int'(lbl_irq_wait2 - m.pc)));
      // Disable interrupts cleanly before S-mode CFI
      m.li32(10, 32'h8);
      m.w(i_csrrc(0, CSR_MSTATUS, 10));
      m.w(i_csrrw(0, CSR_MIE, 0));

      // 8) S-mode Zkr sseed + Zicfilp + Zicfiss
      m.li32(10, 32'h1 << 9); // mseccfg.sseed = 1
      m.w(i_csrrw(0, CSR_MSECCFG, 10));
      m.li32(10, (32'h1 << 2) | (32'h1 << 3)); // menvcfg.LPE | SSE
      m.w(i_csrrw(0, CSR_MENVCFG, 10));
      m.emit_enter_s(k_s_cfi, k_end_m);

      me = new(k_end_m);
      me.li(10, k_vec_out);
      me.w(i_cbo_flush(10));
      me.w(i_addi(10, 10, 64));
      me.w(i_cbo_flush(10));
      me.exit_to_host(1);

      // Fill core_prog_item & drive through UVM Sequencer -> Driver!
      req.prog_name         = $sformatf("rva23_rvv_seed_%0d", m_seed);
      req.reset_pc          = K_PROG_M;
      req.tohost_addr       = K_TOHOST;
      req.max_cycles        = 140000;
      req.cache_en          = cfg.cache_en_sel;
      req.bpu_en            = 1'b1;
      req.fast_fetch_en     = 1'b1;
      req.load_dbt_pack     = 1'b0;
      req.elf_mode          = 1'b0;
      req.enable_async_irqs = 1'b1;
      req.mtip_fire_cyc     = 32'd2600 + (m_seed % 32'd400);
      req.meip_fire_cyc     = 32'd4200 + (m_seed % 32'd400);
      req.seip_fire_cyc     = 32'd0;

      start_item(req);
      finish_item(req);

      if (!req.completed_ok) begin
        uvm_report_error("SEQ_RVA23", $sformatf("Seed %0d timed out!", m_seed));
      end else if (m_sb != null) begin
        m_sb.record_manual_bin("isa_rva23_rvv_sec", "branch_mispredict_recovery");
        if (uvm_mem_peek64(K_RES_BASE + 64'd32) != 64'h55) begin
          uvm_report_error("SEQ_RVA23", "Zicfilp LPAD marker mismatch");
        end
        if (uvm_mem_peek64(K_RES_BASE + 64'd120) != 64'(cfg.br_loop_n * 3)) begin
          uvm_report_error("SEQ_RVA23", "Branch loop accumulator mismatch");
        end
      end
    endtask
  endclass

endpackage : seq_rva23_rvv_rand_pkg

`endif // SEQ_RVA23_RVV_RAND_SV_
