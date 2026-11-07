// ============================================================================
// tb_stage10_rva23_opt.cpp — Optional RVA23 & Platform Security Unit:
// Sv48/Sv57, Svadu, Svvptc, Sspm, Zkr, Sdtrig, Ssstrict (I-097, V-090, I-098,
// V-086, V-087)
//
// Exercises `mosaic_rva23_opt_unit`:
//   - `Sspm` / `Supm` / `Ssnpm` pointer masking (`PMLEN=7`, `PMLEN=16`) for
//     data accesses while leaving instruction fetch addresses unmasked
//   - `Sv39` / `Sv48` / `Sv57` canonical virtual-address verification
//   - `Svadu` hardware A/D bit update when `adue_en_i == 1` vs `Svade` page
//     fault when `adue_en_i == 0`
//   - `Svvptc` automatic PTW refetch on cached invalid->valid PTE transition
//   - `Zkr` `seed` CSR (`0x015`) entropy source (`ES16` vs `DEAD`) and
//     `mseccfg.sseed`/`useed` + write-required access control
//   - `Sdtrig` hardware breakpoint triggers (`tselect`, `tdata1`, `tdata2`)
//   - `Ssstrict` unadvertised CSR / opcode illegal-instruction enforcement
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_rva23_opt_unit.h"

namespace {

void Step(Vmosaic_rva23_opt_unit* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void ClearInputs(Vmosaic_rva23_opt_unit* dut) {
  dut->priv_mode_i = 1;  // S-mode
  dut->satp_mode_i = 9;  // Sv48
  dut->adue_en_i = 0;
  dut->svvptc_en_i = 0;
  dut->pmm_mode_i = 0;
  dut->sseed_en_i = 0;
  dut->useed_en_i = 0;
  dut->ssstrict_en_i = 1;

  dut->va_check_valid_i = 0;
  dut->va_is_ifetch_i = 0;
  dut->va_is_store_i = 0;
  dut->va_raw_i = 0;
  dut->pte_valid_i = 1;
  dut->pte_a_i = 1;
  dut->pte_d_i = 1;
  dut->pte_was_invalid_cached_i = 0;

  dut->seed_access_valid_i = 0;
  dut->seed_is_write_i = 0;
  dut->entropy_bist_fail_i = 0;

  dut->trig_csr_we_i = 0;
  dut->trig_csr_sel_i = 0;
  dut->trig_csr_wdata_i = 0;
  dut->exec_valid_i = 0;
  dut->exec_pc_i = 0;
  dut->lsu_valid_i = 0;
  dut->lsu_is_store_i = 0;
  dut->lsu_addr_i = 0;

  dut->strict_chk_valid_i = 0;
  dut->strict_is_unadvertised_i = 0;
}

void RunRva23OptSuite(Vmosaic_rva23_opt_unit* dut,
                      mosaic::ClockDriver* clk,
                      mosaic::Reporter* rep) {
  dut->rst_n = 0;
  ClearInputs(dut);
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  // 1. Pointer masking (PMLEN7 and PMLEN16) + Sv48/Sv57 canonical check
  ClearInputs(dut);
  dut->satp_mode_i = 9;    // Sv48
  dut->pmm_mode_i = 3;     // PMLEN16 (sign-extend bit 47 into [63:48])
  dut->va_check_valid_i = 1;
  dut->va_is_ifetch_i = 0;
  dut->va_raw_i = 0xAA55000012345678ULL;  // bit 47 is 0, upper tag is 0xAA55
  dut->eval();
  rep->Check(dut->va_masked_o == 0x0000000012345678ULL && dut->va_canonical_ok_o == 1,
             "PMLEN16 masks upper 16 tag bits on data access and passes Sv48 canonical check");

  // Instruction fetch ignores pointer masking -> non-canonical upper bits fault!
  dut->va_is_ifetch_i = 1;
  dut->eval();
  rep->Check(dut->va_canonical_ok_o == 0 && dut->pte_page_fault_o == 1,
             "instruction fetch does not mask upper tag bits and faults non-canonical Sv48 VA");

  // Sv57 canonical check with PMLEN7
  ClearInputs(dut);
  dut->satp_mode_i = 10;  // Sv57
  dut->pmm_mode_i = 2;    // PMLEN7 (sign-extend bit 56 into [63:57])
  dut->va_check_valid_i = 1;
  dut->va_raw_i = 0x01FFFFFFFFFFFFFFULL;  // bit 56 is 1 -> sign-extends to 0xFFFFFFFFFFFFFFFF
  dut->eval();
  rep->Check(dut->va_masked_o == 0xFFFFFFFFFFFFFFFFULL && dut->va_canonical_ok_o == 1,
             "PMLEN7 sign-extends bit 56 and satisfies Sv57 canonical check");

  // 2. Svadu hardware A/D update vs Svade page fault, plus Svvptc PTW refetch
  ClearInputs(dut);
  dut->va_check_valid_i = 1;
  dut->va_is_store_i = 1;
  dut->va_raw_i = 0x0000000080001000ULL;
  dut->pte_valid_i = 1;
  dut->pte_a_i = 0;
  dut->pte_d_i = 0;
  dut->adue_en_i = 0;  // Svade mode
  dut->eval();
  rep->Check(dut->pte_page_fault_o == 1 && dut->pte_hw_set_a_o == 0 && dut->pte_hw_set_d_o == 0,
             "with ADUE=0 (Svade), store to PTE with A=0/D=0 raises page fault");

  dut->adue_en_i = 1;  // Svadu mode
  dut->eval();
  rep->Check(dut->pte_page_fault_o == 0 && dut->pte_hw_set_a_o == 1 && dut->pte_hw_set_d_o == 1,
             "with ADUE=1 (Svadu), hardware sets A and D bits without page fault");

  // Svvptc: cached invalid PTE triggers automatic PTW refetch when svvptc_en_i == 1
  ClearInputs(dut);
  dut->va_check_valid_i = 1;
  dut->pte_valid_i = 0;
  dut->pte_was_invalid_cached_i = 1;
  dut->svvptc_en_i = 1;
  dut->eval();
  rep->Check(dut->svvptc_refetch_ptw_o == 1 && dut->pte_page_fault_o == 0,
             "Svvptc triggers PTW refetch on cached invalid->valid transition without sfence");

  // 3. Zkr `seed` CSR (0x015) access control & entropy states
  ClearInputs(dut);
  dut->priv_mode_i = 1;  // S-mode
  dut->sseed_en_i = 0;   // SSEED disabled!
  dut->seed_access_valid_i = 1;
  dut->seed_is_write_i = 1;
  dut->eval();
  rep->Check(dut->seed_illegal_exc_o == 1,
             "Zkr seed access in S-mode with mseccfg.SSEED=0 traps illegal instruction");

  dut->sseed_en_i = 1;
  dut->seed_is_write_i = 0;  // Read-only CSR op on `seed` must trap!
  dut->eval();
  rep->Check(dut->seed_illegal_exc_o == 1,
             "read-only CSR instruction on Zkr seed traps illegal instruction");

  dut->seed_is_write_i = 1;
  dut->eval();
  const uint32_t seed1 = dut->seed_rdata_o;
  Step(dut, clk);
  const uint32_t seed2 = dut->seed_rdata_o;
  rep->Check(dut->seed_illegal_exc_o == 0 && ((seed1 >> 30) == 2U) &&
                 ((seed1 & 0xFFFFU) != (seed2 & 0xFFFFU)),
             "authorized Zkr seed read-write returns OPST=ES16 (10) and fresh entropy");

  // 4. Sdtrig hardware trigger programming and breakpoint firing
  ClearInputs(dut);
  dut->trig_csr_we_i = 1;
  dut->trig_csr_sel_i = 0;  // tselect = 1
  dut->trig_csr_wdata_i = 1;
  Step(dut, clk);
  dut->trig_csr_sel_i = 1;  // tdata1 = 0x1 (execute PC match)
  dut->trig_csr_wdata_i = 0x1;
  Step(dut, clk);
  dut->trig_csr_sel_i = 2;  // tdata2 = 0x80004444
  dut->trig_csr_wdata_i = 0x80004444ULL;
  Step(dut, clk);
  dut->trig_csr_we_i = 0;

  dut->exec_valid_i = 1;
  dut->exec_pc_i = 0x80004444ULL;
  dut->eval();
  rep->Check(dut->trig_fire_o == 1 && dut->trig_cause_o == 3,
             "Sdtrig PC match trigger fires Breakpoint exception (scause=3)");

  // 5. Ssstrict unadvertised CSR / opcode enforcement
  ClearInputs(dut);
  dut->ssstrict_en_i = 1;
  dut->strict_chk_valid_i = 1;
  dut->strict_is_unadvertised_i = 1;
  dut->eval();
  rep->Check(dut->strict_illegal_exc_o == 1,
             "Ssstrict raises illegal-instruction exception on unadvertised CSR/encoding");
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case <id> ...\n%s\n", argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_rva23_opt_unit dut;

  RunRva23OptSuite(&dut, &clk, &reporter);

  const int cycles = static_cast<int>(clk.cycle());
  if (reporter.failures() != 0) {
    return reporter.Finish("FAIL",
                           "checks=" + std::to_string(reporter.checks()) +
                               " cycles=" + std::to_string(cycles));
  }
  return reporter.Finish("PASS",
                         "checks=" + std::to_string(reporter.checks()) +
                             " cycles=" + std::to_string(cycles));
}
