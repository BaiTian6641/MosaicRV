// ============================================================================
// formal_coverage_common.h -- Shared Verilator harness for Stage G1 formal &
// functional coverage closure packages:
//   - V-040 (CASE=coverage.functional_closure)
//   - V-041 (CASE=formal.rvfi_scalar)
//   - V-042 (CASE=formal.fabric_local_invariants)
// ============================================================================

#ifndef MOSAIC_SIM_COMMON_FORMAL_COVERAGE_COMMON_H_
#define MOSAIC_SIM_COMMON_FORMAL_COVERAGE_COMMON_H_

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <string>

#include "Vmosaic_formal_coverage_tb.h"
#include "sim_common.h"
#include "verilated.h"

namespace mosaic_formal_cov {

inline uint32_t EncodeR(uint8_t funct7, uint8_t rs2, uint8_t rs1,
                        uint8_t funct3, uint8_t rd, uint8_t opcode = 0x33) {
  return (static_cast<uint32_t>(funct7) << 25) |
         (static_cast<uint32_t>(rs2 & 0x1F) << 20) |
         (static_cast<uint32_t>(rs1 & 0x1F) << 15) |
         (static_cast<uint32_t>(funct3 & 0x7) << 12) |
         (static_cast<uint32_t>(rd & 0x1F) << 7) |
         static_cast<uint32_t>(opcode & 0x7F);
}

inline uint32_t EncodeI(int32_t imm12, uint8_t rs1, uint8_t funct3, uint8_t rd,
                        uint8_t opcode = 0x13) {
  const uint32_t uimm = static_cast<uint32_t>(imm12) & 0xFFFu;
  return (uimm << 20) | (static_cast<uint32_t>(rs1 & 0x1F) << 15) |
         (static_cast<uint32_t>(funct3 & 0x7) << 12) |
         (static_cast<uint32_t>(rd & 0x1F) << 7) |
         static_cast<uint32_t>(opcode & 0x7F);
}

inline uint32_t EncodeS(int32_t imm12, uint8_t rs2, uint8_t rs1, uint8_t funct3,
                        uint8_t opcode = 0x23) {
  const uint32_t uimm = static_cast<uint32_t>(imm12) & 0xFFFu;
  const uint32_t hi = (uimm >> 5) & 0x7Fu;
  const uint32_t lo = uimm & 0x1Fu;
  return (hi << 25) | (static_cast<uint32_t>(rs2 & 0x1F) << 20) |
         (static_cast<uint32_t>(rs1 & 0x1F) << 15) |
         (static_cast<uint32_t>(funct3 & 0x7) << 12) | (lo << 7) |
         static_cast<uint32_t>(opcode & 0x7F);
}

inline uint32_t EncodeB(int32_t imm13, uint8_t rs2, uint8_t rs1, uint8_t funct3,
                        uint8_t opcode = 0x63) {
  const uint32_t uimm = static_cast<uint32_t>(imm13);
  const uint32_t b12 = (uimm >> 12) & 1u;
  const uint32_t b11 = (uimm >> 11) & 1u;
  const uint32_t b10_5 = (uimm >> 5) & 0x3Fu;
  const uint32_t b4_1 = (uimm >> 1) & 0xFu;
  return (b12 << 31) | (b10_5 << 25) |
         (static_cast<uint32_t>(rs2 & 0x1F) << 20) |
         (static_cast<uint32_t>(rs1 & 0x1F) << 15) |
         (static_cast<uint32_t>(funct3 & 0x7) << 12) | (b4_1 << 8) |
         (b11 << 7) | static_cast<uint32_t>(opcode & 0x7F);
}

inline uint32_t EncodeU(uint32_t imm20_shifted, uint8_t rd, uint8_t opcode) {
  return (imm20_shifted & 0xFFFFF000u) |
         (static_cast<uint32_t>(rd & 0x1F) << 7) |
         static_cast<uint32_t>(opcode & 0x7F);
}

inline uint32_t EncodeJ(int32_t imm21, uint8_t rd, uint8_t opcode = 0x6F) {
  const uint32_t uimm = static_cast<uint32_t>(imm21);
  const uint32_t b20 = (uimm >> 20) & 1u;
  const uint32_t b19_12 = (uimm >> 12) & 0xFFu;
  const uint32_t b11 = (uimm >> 11) & 1u;
  const uint32_t b10_1 = (uimm >> 1) & 0x3FFu;
  return (b20 << 31) | (b10_1 << 21) | (b11 << 20) | (b19_12 << 12) |
         (static_cast<uint32_t>(rd & 0x1F) << 7) |
         static_cast<uint32_t>(opcode & 0x7F);
}

struct FormalCoverageHarness {
  mosaic::Options opts;
  std::unique_ptr<mosaic::Reporter> rep;
  std::unique_ptr<VerilatedContext> ctx;
  std::unique_ptr<Vmosaic_formal_coverage_tb> dut;
  uint64_t cycle = 0;
  uint64_t checks = 0;

  FormalCoverageHarness(int argc, char** argv, const char* default_case_id) {
    Verilated::commandArgs(argc, argv);
    std::string err;
    if (!mosaic::Options::Parse(argc, argv, &opts, &err)) {
      std::fprintf(stderr, "ERROR: %s\n", err.c_str());
      std::exit(mosaic::kExitUsage);
    }
    if (opts.case_id.empty()) {
      opts.case_id = default_case_id;
    }
    rep = std::make_unique<mosaic::Reporter>(opts, Verilated::productName());
    ctx = std::make_unique<VerilatedContext>();
    dut = std::make_unique<Vmosaic_formal_coverage_tb>(ctx.get());
    ClearStimulus();
    dut->core_reset_vector_i = 0x80000000ULL;
  }

  void ClearStimulus() {
    dut->core_ifetch_ack_i = 0;
    dut->core_ifetch_rdata_i = 0x00000013u;
    dut->core_ifetch_fault_i = 0;
    dut->core_dmem_ack_i = 0;
    dut->core_dmem_rdata_i = 0;
    dut->core_dmem_fault_i = 0;
    dut->core_dbg_csr_addr_i = 0x300;

    dut->lease_req_valid_i = 0;
    dut->lease_req_mask_i = 0;
    dut->lease_rel_valid_i = 0;
    dut->lease_rel_id_i = 0;
    dut->lease_can_valid_i = 0;
    dut->lease_can_id_i = 0;

    dut->owner_ctrl_valid_i = 0;
    dut->owner_ctrl_seq_i = 0;
    dut->owner_ack_valid_i = 0;
    dut->owner_uop_new_i = 0;
    dut->owner_uop_done_i = 0;
    dut->owner_res_new_i = 0;
    dut->owner_res_done_i = 0;
    dut->owner_crd_new_i = 0;
    dut->owner_crd_done_i = 0;

    dut->rfifo_p_valid_i = 0;
    for (int i = 0; i < 3; ++i) {
      dut->rfifo_p_rob_index_i[i] = 0;
      dut->rfifo_p_rob_gen_i[i] = 0;
      dut->rfifo_p_uop_index_i[i] = 0;
      dut->rfifo_p_data_i[i] = 0;
      dut->rfifo_p_exc_i[i] = 0;
    }
    dut->rfifo_c_ready_i = 0;
    dut->rfifo_kill_valid_i = 0;
    dut->rfifo_kill_all_i = 0;
    dut->rfifo_kill_rob_index_i = 0;
    dut->rfifo_kill_rob_gen_i = 0;

    dut->rlink_req_valid_i = 0;
    dut->rlink_req_rob_index_i = 0;
    dut->rlink_req_rob_gen_i = 0;
    dut->rlink_req_uop_index_i = 0;
    dut->rlink_req_dst_tag_i = 0;
    dut->rlink_req_dst_gen_i = 0;
    dut->rlink_req_s1_i = 0;
    dut->rlink_req_s2_i = 0;
    dut->rlink_rem_req_ready_i = 1;
    dut->rlink_rem_rsp_valid_i = 0;
    dut->rlink_rem_rsp_lid_i = 0;
    dut->rlink_rem_rsp_rob_index_i = 0;
    dut->rlink_rem_rsp_rob_gen_i = 0;
    dut->rlink_rem_rsp_uop_index_i = 0;
    dut->rlink_rem_rsp_dst_tag_i = 0;
    dut->rlink_rem_rsp_dst_gen_i = 0;
    dut->rlink_rem_rsp_val_i = 0;
    dut->rlink_rem_rsp_fault_i = 0;
    dut->rlink_rsp_ready_i = 1;
    dut->rlink_kill_valid_i = 0;
    dut->rlink_kill_rob_index_i = 0;
    dut->rlink_kill_rob_gen_i = 0;
    dut->rlink_kill_uop_index_i = 0;
    dut->rlink_flush_valid_i = 0;

    dut->rec_alloc_valid_i = 0;
    dut->rec_alloc_rd_i = 0;
    dut->rec_alloc_rob_gen_i = 0;
    dut->wb_valid0_i = 0;
    dut->wb_rob_index0_i = 0;
    dut->wb_rob_gen0_i = 0;
    dut->wb_uop_index0_i = 0;
    dut->wb_tag0_i = 0;
    dut->wb_gen0_i = 0;
    dut->wb_x0_0_i = 0;
    dut->wb_value_valid0_i = 0;
    dut->wb_value0_i = 0;
    dut->wb_exc_valid0_i = 0;

    dut->rob_alloc_valid0_i = 0;
    dut->rob_alloc_tag0_i = 0;
    dut->rob_alloc_pc0_i = 0;
    dut->rob_alloc_num_uops0_i = 1;
    dut->rob_retire_req0_i = 0;
    dut->rob_flush_valid_i = 0;

    dut->iq_ins_valid_i = 0;
    dut->iq_ins_rob_index_i = 0;
    dut->iq_ins_rob_gen_i = 0;
    dut->iq_ins_uop_index_i = 0;
    dut->iq_ins_dst_tag_i = 0;
    dut->iq_ins_dst_gen_i = 0;
    dut->iq_grant_enable_i = 0;
    dut->iq_grant_ready_i = 0;
    dut->iq_kill_valid_i = 0;
    dut->iq_kill_rob_index_i = 0;
    dut->iq_kill_rob_gen_i = 0;
    dut->iq_kill_younger_i = 0;

    dut->cov_sample_valid_i = 0;
    dut->cov_opcode_class_i = 0;
    dut->cov_dependency_i = 0;
    dut->cov_exception_i = 0;
    dut->cov_route_i = 0;
    dut->cov_backpressure_i = 0;
  }

  void Eval() { dut->eval(); }

  void Tick() {
    dut->clk = 0;
    dut->eval();
    dut->clk = 1;
    dut->eval();
    ++cycle;
  }

  void Reset(int cycles = 4) {
    ClearStimulus();
    dut->rst = 1;
    for (int i = 0; i < cycles; ++i) {
      Tick();
    }
    dut->rst = 0;
    dut->eval();
  }

  void Check(bool cond, const char* msg) {
    ++checks;
    if (rep) {
      rep->Check(cond, msg);
    }
    if (!cond) {
      std::fprintf(stderr, "CHECK FAILED [cycle=%llu]: %s\n",
                   static_cast<unsigned long long>(cycle), msg);
      std::exit(1);
    }
  }

  int FinishPass(const std::string& detail) {
    if (rep) {
      return rep->Finish("PASS", detail);
    }
    return 0;
  }

  // Execute a non-memory scalar instruction on the dual bringup cores and
  // return true when rvfi_valid_o pulsed.
  bool RunScalarInsn(uint32_t insn, bool ifetch_fault = false) {
    ClearStimulus();
    dut->eval();
    // Wait until core is in S_FETCH (dbg_state_o == 0)
    for (int guard = 0; guard < 8; ++guard) {
      if (dut->core_dbg_state_o == 0) {
        break;
      }
      Tick();
    }
    // If misaligned PC, S_FETCH commits a trap on the next edge
    if ((dut->core_dbg_pc_o & 0x3ULL) != 0ULL) {
      Tick();
      const bool retired = (dut->rvfi_valid_o != 0);
      Tick();
      return retired;
    }
    // Clock S_FETCH -> S_FWAIT
    Tick();
    // Provide instruction word on ifetch_ack_i in S_FWAIT
    dut->core_ifetch_ack_i = 1;
    dut->core_ifetch_rdata_i = insn;
    dut->core_ifetch_fault_i = ifetch_fault ? 1 : 0;
    dut->eval();
    if (ifetch_fault) {
      // Fault commits on closing edge of S_FWAIT -> evt_valid_o is 1 after Tick()
      Tick();
      dut->core_ifetch_ack_i = 0;
      dut->core_ifetch_fault_i = 0;
      dut->eval();
      const bool retired = (dut->rvfi_valid_o != 0);
      Tick();
      return retired;
    }
    // Clock S_FWAIT -> S_EXEC
    Tick();
    dut->core_ifetch_ack_i = 0;
    dut->eval();
    // Clock S_EXEC -> S_FETCH (evt_valid_o registers to 1 on this edge)
    Tick();
    const bool retired = (dut->rvfi_valid_o != 0);
    // One more cycle so the RVFI monitor's always_ff samples rvfi_valid_o
    Tick();
    return retired;
  }

  // Execute a load or store instruction on the dual bringup cores
  bool RunScalarMemInsn(uint32_t insn, uint64_t rdata, bool dmem_fault = false) {
    ClearStimulus();
    dut->eval();
    for (int guard = 0; guard < 8; ++guard) {
      if (dut->core_dbg_state_o == 0) {
        break;
      }
      Tick();
    }
    // S_FETCH -> S_FWAIT
    Tick();
    dut->core_ifetch_ack_i = 1;
    dut->core_ifetch_rdata_i = insn;
    dut->core_ifetch_fault_i = 0;
    dut->eval();
    // S_FWAIT -> S_EXEC
    Tick();
    dut->core_ifetch_ack_i = 0;
    dut->eval();
    // Step S_EXEC -> either S_FETCH (if misaligned trap) or S_DREQ
    Tick();
    if (dut->rvfi_valid_o) {
      // Misaligned trap committed at S_EXEC closing edge
      Tick();
      return true;
    }
    // S_DREQ -> S_DWAIT
    Tick();
    dut->core_dmem_ack_i = 1;
    dut->core_dmem_rdata_i = rdata;
    dut->core_dmem_fault_i = dmem_fault ? 1 : 0;
    dut->eval();
    // S_DWAIT -> S_FETCH (evt_valid_o registers to 1 on this edge)
    Tick();
    dut->core_dmem_ack_i = 0;
    dut->core_dmem_fault_i = 0;
    dut->eval();
    const bool retired = (dut->rvfi_valid_o != 0);
    // One more cycle so the RVFI monitor's always_ff samples rvfi_valid_o
    Tick();
    return retired;
  }

  void SampleCoverageBin(uint8_t opc, uint8_t dep, uint8_t exc, uint8_t rte,
                         uint8_t bp) {
    dut->cov_sample_valid_i = 1;
    dut->cov_opcode_class_i = opc & 0x7u;
    dut->cov_dependency_i = dep & 0x3u;
    dut->cov_exception_i = exc & 0x3u;
    dut->cov_route_i = rte & 0x3u;
    dut->cov_backpressure_i = bp & 0x3u;
    dut->eval();
    Tick();
    dut->cov_sample_valid_i = 0;
    dut->eval();
  }
};

}  // namespace mosaic_formal_cov

#endif  // MOSAIC_SIM_COMMON_FORMAL_COVERAGE_COMMON_H_
