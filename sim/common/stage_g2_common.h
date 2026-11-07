// ============================================================================
// stage_g2_common.h -- Shared Verilator testbench harness for Stage G2
// verification cases (V-044..V-049) on Vmosaic_stage_g2_tb.
// ============================================================================

#ifndef MOSAIC_SIM_COMMON_STAGE_G2_COMMON_H_
#define MOSAIC_SIM_COMMON_STAGE_G2_COMMON_H_

#include <cstdint>
#include <cstring>
#include <memory>
#include <sstream>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "Vmosaic_stage_g2_tb.h"
#include "sim_common.h"
#include "verilated.h"

namespace mosaic {

struct ResultRecord {
  std::string case_name;
  std::string task;
  bool passed = true;
  uint64_t cycles = 0;
  uint64_t seed = 1;
  std::string failure_reason;
  std::unordered_map<std::string, std::string> metrics;
};

inline Options& LastStageG2Options() {
  static Options opt;
  return opt;
}

inline Options parse_args(int argc, char** argv) {
  Options opt;
  std::string err;
  if (!Options::Parse(argc, argv, &opt, &err)) {
    std::fprintf(stderr, "Option parse error: %s\n", err.c_str());
  }
  LastStageG2Options() = opt;
  return opt;
}

inline void write_result_json(const std::string& out_dir, const ResultRecord& rec) {
  Options opt = LastStageG2Options();
  if (!out_dir.empty()) opt.out_dir = out_dir;
  if (opt.case_id.empty()) opt.case_id = rec.case_name;
  opt.seed = rec.seed;
  Reporter rep(opt, VERILATOR_PRODUCT " " VERILATOR_VERSION);
  rep.Check(rec.passed, rec.passed ? (rec.task + " acceptance checks") : rec.failure_reason);
  std::ostringstream detail;
  if (rec.passed) {
    detail << rec.task << " acceptance passed (" << rec.cycles << " cycles";
    for (const auto& kv : rec.metrics) {
      detail << ", " << kv.first << "=" << kv.second;
    }
    detail << ")";
  } else {
    detail << rec.failure_reason;
  }
  rep.Finish(rec.passed ? "PASS" : "FAIL", detail.str());
}

}  // namespace mosaic

namespace mosaic_g2 {

// Standard RISC-V privilege levels
constexpr uint8_t PRIV_U = 0;
constexpr uint8_t PRIV_S = 1;
constexpr uint8_t PRIV_M = 3;

// CSR operations (mosaic_pkg::csr_op_e)
constexpr uint8_t CSR_NONE = 0;
constexpr uint8_t CSR_RW   = 1;
constexpr uint8_t CSR_RS   = 2;
constexpr uint8_t CSR_RC   = 3;

// Translation access kinds (mosaic_ptw / mosaic_tlb: 0=LOAD, 1=STORE, 2=FETCH)
constexpr uint8_t XL_LOAD  = 0;
constexpr uint8_t XL_STORE = 1;
constexpr uint8_t XL_FETCH = 2;

// Sv39 satp mode
constexpr uint8_t SATP_MODE_BARE = 0;
constexpr uint8_t SATP_MODE_SV39 = 8;

// PTE bits (Sv39 / Svade / Svpbmt / Svnapot)
constexpr uint64_t PTE_V = 1ULL << 0;
constexpr uint64_t PTE_R = 1ULL << 1;
constexpr uint64_t PTE_W = 1ULL << 2;
constexpr uint64_t PTE_X = 1ULL << 3;
constexpr uint64_t PTE_U = 1ULL << 4;
constexpr uint64_t PTE_G = 1ULL << 5;
constexpr uint64_t PTE_A = 1ULL << 6;
constexpr uint64_t PTE_D = 1ULL << 7;

// Memory sizes
constexpr uint8_t SZ_BYTE = 0;
constexpr uint8_t SZ_HALF = 1;
constexpr uint8_t SZ_WORD = 2;
constexpr uint8_t SZ_DBL  = 3;

// AMO operations (mosaic_pkg::amo_op_e)
constexpr uint8_t AMO_ADD  = 0;
constexpr uint8_t AMO_SWAP = 1;
constexpr uint8_t AMO_XOR  = 2;
constexpr uint8_t AMO_AND  = 3;
constexpr uint8_t AMO_OR   = 4;
constexpr uint8_t AMO_MIN  = 5;
constexpr uint8_t AMO_MAX  = 6;
constexpr uint8_t AMO_MINU = 7;
constexpr uint8_t AMO_MAXU = 8;

// Exception causes
constexpr uint64_t EXC_INSN_MISALIGNED  = 0;
constexpr uint64_t EXC_INSN_ACCESS      = 1;
constexpr uint64_t EXC_ILLEGAL_INSN     = 2;
constexpr uint64_t EXC_BREAKPOINT       = 3;
constexpr uint64_t EXC_LOAD_MISALIGNED  = 4;
constexpr uint64_t EXC_LOAD_ACCESS      = 5;
constexpr uint64_t EXC_STORE_MISALIGNED = 6;
constexpr uint64_t EXC_STORE_ACCESS     = 7;
constexpr uint64_t EXC_ECALL_U          = 8;
constexpr uint64_t EXC_ECALL_S          = 9;
constexpr uint64_t EXC_ECALL_M          = 11;
constexpr uint64_t EXC_INSN_PAGE        = 12;
constexpr uint64_t EXC_LOAD_PAGE        = 13;
constexpr uint64_t EXC_STORE_PAGE       = 15;

struct WalkOutcome {
  bool     ok = false;
  bool     fault = false;
  uint8_t  cause = 0;
  uint64_t pa = 0;
  uint64_t tval = 0;
  uint8_t  perms = 0;
  uint8_t  pbmt = 0;
  bool     bare = false;
  bool     hit = false;
  uint32_t pte_reads = 0;
};

struct LsuOutcome {
  bool     ok = false;
  bool     fault = false;
  uint64_t cause = 0;
  uint64_t tval = 0;
  uint64_t data = 0;
  uint32_t mem_beats = 0;
  uint32_t read_beats = 0;
  uint32_t write_beats = 0;
  bool     saw_amo_attr = false;
  uint8_t  saw_amo_op = 0;
  bool     saw_aq = false;
  bool     saw_rl = false;
  bool     idle_between_beats = false;
};

class StageG2Env {
 public:
  std::unique_ptr<VerilatedContext> ctx;
  std::unique_ptr<Vmosaic_stage_g2_tb> dut;
  uint64_t cycle = 0;

  // Physical memory backing (indexed by 8-byte aligned physical address)
  std::unordered_map<uint64_t, uint64_t> phys_mem;
  std::unordered_set<uint64_t> fault_paddrs;

  // PTE access counters & manual hold controls
  uint32_t pte_reads_ptw  = 0;
  uint32_t pte_writes_ptw = 0;
  uint32_t pte_reads_tlb0 = 0;
  uint32_t pte_reads_tlb1 = 0;
  bool     auto_serve_pte = true;
  bool     hold_tlb0_pte_rsp = false;

  StageG2Env() {
    ctx = std::make_unique<VerilatedContext>();
    dut = std::make_unique<Vmosaic_stage_g2_tb>(ctx.get(), "TOP");
    clear_inputs();
  }

  void clear_inputs() {
    dut->clk = 0;
    dut->rst = 0;

    dut->fe_req_valid_i = 0;
    dut->fe_req_pc_i = 0;
    dut->fe_rsp_valid_i = 0;
    dut->fe_rsp_id_i = 0;
    dut->fe_rsp_epoch_i = 0;
    dut->fe_rsp_data_i = 0;
    dut->fe_rsp_len_i = 4;
    dut->fe_rsp_fault_i = 0;
    dut->fe_redirect_valid_i = 0;
    dut->fe_redirect_pc_i = 0;
    dut->fe_flush_i = 0;
    dut->fe_out_ready_i = 1;

    dut->dec_from_fetch_i = 0;
    dut->dec_insn_i = 0x00000013U;
    dut->dec_insn16_i = 0;
    dut->ex_pc_i = 0;
    dut->ex_len_i = 4;
    dut->ex_rs1_val_i = 0;
    dut->ex_rs2_val_i = 0;

    dut->amo_op_i = 0;
    dut->amo_size_i = SZ_DBL;
    dut->amo_lane_i = 0;
    dut->amo_old_win_i = 0;
    dut->amo_operand_i = 0;

    dut->lsu_req_valid_i = 0;
    dut->lsu_req_id_i = 0;
    dut->lsu_req_we_i = 0;
    dut->lsu_req_base_i = 0;
    dut->lsu_req_imm_i = 0;
    dut->lsu_req_size_i = SZ_DBL;
    dut->lsu_req_signed_i = 0;
    dut->lsu_req_store_data_i = 0;
    dut->lsu_req_dev_i = 0;
    dut->lsu_req_is_amo_i = 0;
    dut->lsu_req_amo_op_i = 0;
    dut->lsu_req_aq_i = 0;
    dut->lsu_req_rl_i = 0;
    dut->lsu_req_is_lr_i = 0;
    dut->lsu_req_is_sc_i = 0;
    dut->lsu_pmp_deny_i = 0;
    dut->lsu_req_tval_i = 0;
    dut->lsu_flush_i = 0;
    dut->lsu_rsp_ready_i = 1;
    dut->lsu_mem_req_ready_i = 1;
    dut->lsu_mem_rsp_valid_i = 0;
    dut->lsu_mem_rsp_rdata_i = 0;
    dut->lsu_mem_rsp_fault_i = 0;

    dut->res_flush_i = 0;
    dut->ext_write_valid_i = 0;
    dut->ext_write_addr_i = 0;
    dut->ext_write_bytes_i = 0;

    dut->csr_addr_i = 0;
    dut->csr_we_i = 0;
    dut->csr_op_i = CSR_NONE;
    dut->csr_wdata_i = 0;
    dut->cnt_cycle_i = 0;
    dut->cnt_instret_i = 0;
    dut->trap_valid_i = 0;
    dut->trap_cause_i = 0;
    dut->trap_tval_i = 0;
    dut->trap_epc_i = 0;
    dut->mret_valid_i = 0;
    dut->sret_valid_i = 0;
    dut->mtime_i = 0;

    dut->irq_soft_i = 0;
    dut->irq_timer_i = 0;
    dut->irq_ext_i = 0;
    dut->core_can_trap_i = 1;
    dut->wfi_valid_i = 0;

    dut->pmp_req_addr_i = 0;
    dut->pmp_req_bytes_i = 4;
    dut->pmp_req_r_i = 0;
    dut->pmp_req_w_i = 0;
    dut->pmp_req_x_i = 0;
    dut->pmp_req_priv_i = PRIV_M;
    dut->pmp_use_eff_priv_i = 1;
    dut->pmp_f_req_addr_i = 0;
    dut->pmp_f_req_bytes_i = 4;
    dut->pmp_f_req_priv_i = PRIV_M;

    dut->ptw_xl_valid_i = 0;
    dut->ptw_xl_va_i = 0;
    dut->ptw_xl_kind_i = XL_LOAD;
    dut->ptw_xl_priv_i = PRIV_S;
    dut->ptw_xl_mode_i = SATP_MODE_SV39;
    dut->ptw_xl_ppn_i = 0;
    dut->ptw_xl_sum_i = 0;
    dut->ptw_xl_mxr_i = 0;
    dut->ptw_xl_pbmte_i = 1;
    dut->ptw_xl_cancel_i = 0;
    dut->ptw_xl_rsp_ready_i = 1;
    dut->ptw_mem_req_ready_i = 1;
    dut->ptw_mem_rsp_valid_i = 0;
    dut->ptw_mem_rsp_rdata_i = 0;
    dut->ptw_mem_rsp_fault_i = 0;

    dut->tlb0_xl_valid_i = 0;
    dut->tlb0_xl_va_i = 0;
    dut->tlb0_xl_kind_i = XL_LOAD;
    dut->tlb0_xl_priv_i = PRIV_S;
    dut->tlb0_xl_mode_i = SATP_MODE_SV39;
    dut->tlb0_xl_ppn_i = 0;
    dut->tlb0_xl_asid_i = 0;
    dut->tlb0_xl_sum_i = 0;
    dut->tlb0_xl_mxr_i = 0;
    dut->tlb0_xl_cancel_i = 0;
    dut->tlb0_xl_rsp_ready_i = 1;
    dut->tlb0_sfence_valid_i = 0;
    dut->tlb0_sfence_va_i = 0;
    dut->tlb0_sfence_has_va_i = 0;
    dut->tlb0_sfence_asid_i = 0;
    dut->tlb0_sfence_has_asid_i = 0;
    dut->tlb0_satp_write_i = 0;
    dut->tlb0_mem_req_ready_i = 1;
    dut->tlb0_mem_rsp_valid_i = 0;
    dut->tlb0_mem_rsp_rdata_i = 0;
    dut->tlb0_mem_rsp_fault_i = 0;

    dut->tlb1_xl_valid_i = 0;
    dut->tlb1_xl_va_i = 0;
    dut->tlb1_xl_kind_i = XL_LOAD;
    dut->tlb1_xl_priv_i = PRIV_S;
    dut->tlb1_xl_mode_i = SATP_MODE_SV39;
    dut->tlb1_xl_ppn_i = 0;
    dut->tlb1_xl_asid_i = 0;
    dut->tlb1_xl_sum_i = 0;
    dut->tlb1_xl_mxr_i = 0;
    dut->tlb1_xl_cancel_i = 0;
    dut->tlb1_xl_rsp_ready_i = 1;
    dut->tlb1_sfence_valid_i = 0;
    dut->tlb1_sfence_va_i = 0;
    dut->tlb1_sfence_has_va_i = 0;
    dut->tlb1_sfence_asid_i = 0;
    dut->tlb1_sfence_has_asid_i = 0;
    dut->tlb1_satp_write_i = 0;
    dut->tlb1_mem_req_ready_i = 1;
    dut->tlb1_mem_rsp_valid_i = 0;
    dut->tlb1_mem_rsp_rdata_i = 0;
    dut->tlb1_mem_rsp_fault_i = 0;
  }

  void eval() { dut->eval(); }

  // Memory helpers
  uint64_t read_phys_u64(uint64_t paddr) const {
    const uint64_t base = paddr & ~7ULL;
    auto it = phys_mem.find(base);
    return (it == phys_mem.end()) ? 0ULL : it->second;
  }

  void write_phys_u64(uint64_t paddr, uint64_t val, uint8_t wstrb = 0xFF) {
    const uint64_t base = paddr & ~7ULL;
    uint64_t cur = read_phys_u64(base);
    for (int b = 0; b < 8; ++b) {
      if ((wstrb >> b) & 1U) {
        const uint64_t mask = 0xFFULL << (b * 8);
        cur = (cur & ~mask) | (val & mask);
      }
    }
    phys_mem[base] = cur;
  }

  void write_phys_u16(uint64_t paddr, uint16_t val) {
    const uint64_t shift = (paddr & 6ULL) * 8ULL;
    const uint8_t strb = static_cast<uint8_t>(0x3U << (paddr & 6ULL));
    write_phys_u64(paddr & ~7ULL, static_cast<uint64_t>(val) << shift, strb);
  }

  uint16_t read_phys_u16(uint64_t paddr) const {
    const uint64_t dword = read_phys_u64(paddr & ~7ULL);
    const uint64_t shift = (paddr & 6ULL) * 8ULL;
    return static_cast<uint16_t>((dword >> shift) & 0xFFFFULL);
  }

  void write_phys_u32(uint64_t paddr, uint32_t val) {
    write_phys_u16(paddr, static_cast<uint16_t>(val & 0xFFFFU));
    write_phys_u16(paddr + 2, static_cast<uint16_t>((val >> 16) & 0xFFFFU));
  }

  uint32_t read_phys_u32(uint64_t paddr) const {
    const uint32_t lo = read_phys_u16(paddr);
    const uint32_t hi = read_phys_u16(paddr + 2);
    return lo | (hi << 16);
  }

  bool is_fault_paddr(uint64_t paddr) const {
    return fault_paddrs.count(paddr & ~7ULL) > 0 || fault_paddrs.count(paddr) > 0;
  }

 private:
  bool pending_ptw_rsp_  = false;
  uint64_t pending_ptw_rdata_ = 0;
  bool pending_ptw_fault_ = false;

  bool pending_tlb0_rsp_ = false;
  uint64_t pending_tlb0_rdata_ = 0;
  bool pending_tlb0_fault_ = false;

  bool pending_tlb1_rsp_ = false;
  uint64_t pending_tlb1_rdata_ = 0;
  bool pending_tlb1_fault_ = false;

 public:
  void tick() {
    eval();

    // Capture PTE memory requests before posedge if auto_serve_pte is active
    bool next_ptw_rsp = pending_ptw_rsp_;
    uint64_t next_ptw_rdata = pending_ptw_rdata_;
    bool next_ptw_fault = pending_ptw_fault_;

    bool next_tlb0_rsp = pending_tlb0_rsp_;
    uint64_t next_tlb0_rdata = pending_tlb0_rdata_;
    bool next_tlb0_fault = pending_tlb0_fault_;

    bool next_tlb1_rsp = pending_tlb1_rsp_;
    uint64_t next_tlb1_rdata = pending_tlb1_rdata_;
    bool next_tlb1_fault = pending_tlb1_fault_;

    if (auto_serve_pte) {
      if (dut->ptw_mem_rsp_valid_i && dut->ptw_mem_rsp_ready_o) {
        next_ptw_rsp = false;
      }
      if (dut->ptw_mem_req_valid_o && dut->ptw_mem_req_ready_i) {
        const uint64_t pa = dut->ptw_mem_req_addr_o;
        if (dut->ptw_mem_req_we_o) {
          ++pte_writes_ptw;
          if (!is_fault_paddr(pa)) {
            write_phys_u64(pa, dut->ptw_mem_req_wdata_o, dut->ptw_mem_req_wstrb_o);
          }
        } else {
          ++pte_reads_ptw;
        }
        next_ptw_rsp = true;
        next_ptw_fault = is_fault_paddr(pa);
        next_ptw_rdata = next_ptw_fault ? 0ULL : read_phys_u64(pa);
      }

      if (dut->tlb0_mem_rsp_valid_i && dut->tlb0_mem_rsp_ready_o) {
        next_tlb0_rsp = false;
      }
      if (dut->tlb0_mem_req_valid_o && dut->tlb0_mem_req_ready_i) {
        const uint64_t pa = dut->tlb0_mem_req_addr_o;
        if (dut->tlb0_mem_req_we_o) {
          if (!is_fault_paddr(pa)) {
            write_phys_u64(pa, dut->tlb0_mem_req_wdata_o, dut->tlb0_mem_req_wstrb_o);
          }
        } else {
          ++pte_reads_tlb0;
        }
        next_tlb0_rsp = true;
        next_tlb0_fault = is_fault_paddr(pa);
        next_tlb0_rdata = next_tlb0_fault ? 0ULL : read_phys_u64(pa);
      }

      if (dut->tlb1_mem_rsp_valid_i && dut->tlb1_mem_rsp_ready_o) {
        next_tlb1_rsp = false;
      }
      if (dut->tlb1_mem_req_valid_o && dut->tlb1_mem_req_ready_i) {
        const uint64_t pa = dut->tlb1_mem_req_addr_o;
        if (dut->tlb1_mem_req_we_o) {
          if (!is_fault_paddr(pa)) {
            write_phys_u64(pa, dut->tlb1_mem_req_wdata_o, dut->tlb1_mem_req_wstrb_o);
          }
        } else {
          ++pte_reads_tlb1;
        }
        next_tlb1_rsp = true;
        next_tlb1_fault = is_fault_paddr(pa);
        next_tlb1_rdata = next_tlb1_fault ? 0ULL : read_phys_u64(pa);
      }
    }

    dut->clk = 1;
    ctx->timeInc(1);
    eval();

    dut->clk = 0;
    ctx->timeInc(1);

    if (auto_serve_pte) {
      pending_ptw_rsp_ = next_ptw_rsp;
      pending_ptw_rdata_ = next_ptw_rdata;
      pending_ptw_fault_ = next_ptw_fault;
      dut->ptw_mem_rsp_valid_i = pending_ptw_rsp_ ? 1 : 0;
      dut->ptw_mem_rsp_rdata_i = pending_ptw_rdata_;
      dut->ptw_mem_rsp_fault_i = pending_ptw_fault_ ? 1 : 0;

      pending_tlb0_rsp_ = next_tlb0_rsp;
      pending_tlb0_rdata_ = next_tlb0_rdata;
      pending_tlb0_fault_ = next_tlb0_fault;
      dut->tlb0_mem_rsp_valid_i = (pending_tlb0_rsp_ && !hold_tlb0_pte_rsp) ? 1 : 0;
      dut->tlb0_mem_rsp_rdata_i = pending_tlb0_rdata_;
      dut->tlb0_mem_rsp_fault_i = pending_tlb0_fault_ ? 1 : 0;

      pending_tlb1_rsp_ = next_tlb1_rsp;
      pending_tlb1_rdata_ = next_tlb1_rdata;
      pending_tlb1_fault_ = next_tlb1_fault;
      dut->tlb1_mem_rsp_valid_i = pending_tlb1_rsp_ ? 1 : 0;
      dut->tlb1_mem_rsp_rdata_i = pending_tlb1_rdata_;
      dut->tlb1_mem_rsp_fault_i = pending_tlb1_fault_ ? 1 : 0;
    }

    eval();
    ++cycle;
  }

  void reset_dut(int cycles = 4) {
    clear_inputs();
    pending_ptw_rsp_ = false;
    pending_tlb0_rsp_ = false;
    pending_tlb1_rsp_ = false;
    dut->rst = 1;
    for (int i = 0; i < cycles; ++i) {
      tick();
    }
    dut->rst = 0;
    eval();
  }

  // CSR helpers
  uint64_t csr_read(uint16_t addr, bool* illegal_out = nullptr) {
    dut->csr_addr_i = addr;
    dut->csr_we_i = 0;
    dut->csr_op_i = CSR_NONE;
    dut->csr_wdata_i = 0;
    eval();
    if (illegal_out) *illegal_out = dut->csr_illegal_o != 0;
    return dut->csr_rdata_o;
  }

  bool csr_access(uint16_t addr, uint8_t op, uint64_t wdata,
                  uint64_t* old_val_out = nullptr) {
    dut->csr_addr_i = addr;
    dut->csr_we_i = (op != CSR_NONE) ? 1 : 0;
    dut->csr_op_i = op;
    dut->csr_wdata_i = wdata;
    eval();
    const bool illegal = (dut->csr_illegal_o != 0) || (dut->csr_wr_illegal_o != 0);
    if (old_val_out) *old_val_out = dut->csr_rdata_o;
    tick();
    dut->csr_we_i = 0;
    dut->csr_op_i = CSR_NONE;
    dut->csr_wdata_i = 0;
    eval();
    return !illegal;
  }

  uint64_t take_trap(uint64_t cause, uint64_t epc, uint64_t tval) {
    dut->trap_valid_i = 1;
    dut->trap_cause_i = cause;
    dut->trap_epc_i = epc;
    dut->trap_tval_i = tval;
    eval();
    const uint64_t target = dut->trap_target_o;
    tick();
    dut->trap_valid_i = 0;
    eval();
    return target;
  }

  uint64_t exec_mret(bool* illegal_out = nullptr) {
    eval();
    const bool ill = (dut->mret_illegal_o != 0);
    if (illegal_out) *illegal_out = ill;
    if (ill) return 0;
    dut->mret_valid_i = 1;
    eval();
    const uint64_t target = dut->mret_target_o;
    tick();
    dut->mret_valid_i = 0;
    eval();
    return target;
  }

  uint64_t exec_sret(bool* illegal_out = nullptr) {
    eval();
    const bool ill = (dut->sret_illegal_o != 0);
    if (illegal_out) *illegal_out = ill;
    if (ill) return 0;
    dut->sret_valid_i = 1;
    eval();
    const uint64_t target_pre = dut->sret_target_o;
    tick();
    const uint64_t target_post = dut->sret_target_o;
    dut->sret_valid_i = 0;
    eval();
    return (target_post != 0) ? target_post : target_pre;
  }

  // Standalone PTW walk helper
  WalkOutcome ptw_walk(uint64_t va, uint8_t kind, uint8_t priv,
                       uint8_t mode, uint64_t root_ppn,
                       bool sum = false, bool mxr = false) {
    WalkOutcome out;
    const uint32_t reads_before = pte_reads_ptw;
    dut->ptw_xl_va_i = va;
    dut->ptw_xl_kind_i = kind;
    dut->ptw_xl_priv_i = priv;
    dut->ptw_xl_mode_i = mode;
    dut->ptw_xl_ppn_i = root_ppn & ((1ULL << 44) - 1ULL);
    dut->ptw_xl_sum_i = sum ? 1 : 0;
    dut->ptw_xl_mxr_i = mxr ? 1 : 0;
    dut->ptw_xl_cancel_i = 0;
    dut->ptw_xl_rsp_ready_i = 1;
    dut->ptw_xl_valid_i = 1;
    eval();

    for (int step = 0; step < 32; ++step) {
      const bool req_accepted = dut->ptw_xl_valid_i && dut->ptw_xl_ready_o;
      if (dut->ptw_xl_rsp_valid_o) {
        out.ok = true;
        out.fault = dut->ptw_xl_fault_o != 0;
        out.cause = dut->ptw_xl_cause_o;
        out.pa = dut->ptw_xl_pa_o;
        out.tval = dut->ptw_xl_tval_o;
        out.perms = dut->ptw_xl_perms_o;
        out.pbmt = dut->ptw_xl_pbmt_o;
        out.bare = dut->ptw_xl_bare_o != 0;
        out.pte_reads = pte_reads_ptw - reads_before;
        dut->ptw_xl_valid_i = 0;
        tick();
        return out;
      }
      tick();
      if (req_accepted) {
        dut->ptw_xl_valid_i = 0;
        eval();
      }
    }
    dut->ptw_xl_valid_i = 0;
    eval();
    return out;
  }

  // TLB0 translate helper
  WalkOutcome tlb0_translate(uint64_t va, uint8_t kind, uint8_t priv,
                             uint8_t mode, uint64_t root_ppn, uint16_t asid,
                             bool sum = false, bool mxr = false) {
    WalkOutcome out;
    const uint32_t reads_before = pte_reads_tlb0;
    const uint32_t hits_before = dut->o_tlb0_hit_ctr_o;
    dut->tlb0_xl_va_i = va;
    dut->tlb0_xl_kind_i = kind;
    dut->tlb0_xl_priv_i = priv;
    dut->tlb0_xl_mode_i = mode;
    dut->tlb0_xl_ppn_i = root_ppn & ((1ULL << 44) - 1ULL);
    dut->tlb0_xl_asid_i = asid;
    dut->tlb0_xl_sum_i = sum ? 1 : 0;
    dut->tlb0_xl_mxr_i = mxr ? 1 : 0;
    dut->tlb0_xl_cancel_i = 0;
    dut->tlb0_xl_rsp_ready_i = 1;
    dut->tlb0_xl_valid_i = 1;
    eval();

    for (int step = 0; step < 32; ++step) {
      const bool req_accepted = dut->tlb0_xl_valid_i && dut->tlb0_xl_ready_o;
      if (dut->tlb0_xl_rsp_valid_o) {
        out.ok = true;
        out.fault = dut->tlb0_xl_fault_o != 0;
        out.cause = dut->tlb0_xl_cause_o;
        out.pa = dut->tlb0_xl_pa_o;
        out.tval = dut->tlb0_xl_tval_o;
        out.perms = dut->tlb0_xl_perms_o;
        out.pbmt = dut->tlb0_xl_pbmt_o;
        out.bare = dut->tlb0_xl_bare_o != 0;
        out.hit = (dut->o_tlb0_hit_ctr_o > hits_before);
        tick();
        out.pte_reads = pte_reads_tlb0 - reads_before;
        dut->tlb0_xl_valid_i = 0;
        eval();
        return out;
      }
      tick();
      if (req_accepted) {
        dut->tlb0_xl_valid_i = 0;
        eval();
      }
    }
    dut->tlb0_xl_valid_i = 0;
    eval();
    return out;
  }

  // TLB1 translate helper (for multi-hart shootdown)
  WalkOutcome tlb1_translate(uint64_t va, uint8_t kind, uint8_t priv,
                             uint8_t mode, uint64_t root_ppn, uint16_t asid,
                             bool sum = false, bool mxr = false) {
    WalkOutcome out;
    const uint32_t reads_before = pte_reads_tlb1;
    const uint32_t hits_before = dut->o_tlb1_hit_ctr_o;
    dut->tlb1_xl_va_i = va;
    dut->tlb1_xl_kind_i = kind;
    dut->tlb1_xl_priv_i = priv;
    dut->tlb1_xl_mode_i = mode;
    dut->tlb1_xl_ppn_i = root_ppn & ((1ULL << 44) - 1ULL);
    dut->tlb1_xl_asid_i = asid;
    dut->tlb1_xl_sum_i = sum ? 1 : 0;
    dut->tlb1_xl_mxr_i = mxr ? 1 : 0;
    dut->tlb1_xl_cancel_i = 0;
    dut->tlb1_xl_rsp_ready_i = 1;
    dut->tlb1_xl_valid_i = 1;
    eval();

    for (int step = 0; step < 32; ++step) {
      const bool req_accepted = dut->tlb1_xl_valid_i && dut->tlb1_xl_ready_o;
      if (dut->tlb1_xl_rsp_valid_o) {
        out.ok = true;
        out.fault = dut->tlb1_xl_fault_o != 0;
        out.cause = dut->tlb1_xl_cause_o;
        out.pa = dut->tlb1_xl_pa_o;
        out.tval = dut->tlb1_xl_tval_o;
        out.perms = dut->tlb1_xl_perms_o;
        out.pbmt = dut->tlb1_xl_pbmt_o;
        out.bare = dut->tlb1_xl_bare_o != 0;
        out.hit = (dut->o_tlb1_hit_ctr_o > hits_before);
        tick();
        out.pte_reads = pte_reads_tlb1 - reads_before;
        dut->tlb1_xl_valid_i = 0;
        eval();
        return out;
      }
      tick();
      if (req_accepted) {
        dut->tlb1_xl_valid_i = 0;
        eval();
      }
    }
    dut->tlb1_xl_valid_i = 0;
    eval();
    return out;
  }

  void tlb0_sfence(bool has_va, uint64_t va, bool has_asid, uint16_t asid) {
    dut->tlb0_sfence_valid_i = 1;
    dut->tlb0_sfence_va_i = va;
    dut->tlb0_sfence_has_va_i = has_va ? 1 : 0;
    dut->tlb0_sfence_asid_i = asid;
    dut->tlb0_sfence_has_asid_i = has_asid ? 1 : 0;
    tick();
    dut->tlb0_sfence_valid_i = 0;
    eval();
  }

  void tlb1_sfence(bool has_va, uint64_t va, bool has_asid, uint16_t asid) {
    dut->tlb1_sfence_valid_i = 1;
    dut->tlb1_sfence_va_i = va;
    dut->tlb1_sfence_has_va_i = has_va ? 1 : 0;
    dut->tlb1_sfence_asid_i = asid;
    dut->tlb1_sfence_has_asid_i = has_asid ? 1 : 0;
    tick();
    dut->tlb1_sfence_valid_i = 0;
    eval();
  }

  // LSU transaction driver (load, store, AMO, LR, SC)
  // If competing_write_during_rmw is true, attempts to modify phys_mem at
  // competing_addr if the endpoint ever drops busy / returns to IDLE (req_ready=1)
  // between the AMO read beat and write beat, or attempts an overlapping request!
  LsuOutcome lsu_exec(uint32_t id, bool we, uint64_t base, uint64_t imm,
                      uint8_t size, bool is_signed, uint64_t store_data,
                      bool is_dev, bool is_amo, uint8_t amo_op,
                      bool aq, bool rl, bool is_lr, bool is_sc,
                      bool pmp_deny = false, uint64_t req_tval = 0,
                      bool competing_agent_during_rmw = false,
                      uint64_t competing_val = 0) {
    LsuOutcome out;
    const uint64_t eff_addr = base + imm;
    dut->lsu_req_id_i = id;
    dut->lsu_req_we_i = we ? 1 : 0;
    dut->lsu_req_base_i = base;
    dut->lsu_req_imm_i = imm;
    dut->lsu_req_size_i = size;
    dut->lsu_req_signed_i = is_signed ? 1 : 0;
    dut->lsu_req_store_data_i = store_data;
    dut->lsu_req_dev_i = is_dev ? 1 : 0;
    dut->lsu_req_is_amo_i = is_amo ? 1 : 0;
    dut->lsu_req_amo_op_i = amo_op;
    dut->lsu_req_aq_i = aq ? 1 : 0;
    dut->lsu_req_rl_i = rl ? 1 : 0;
    dut->lsu_req_is_lr_i = is_lr ? 1 : 0;
    dut->lsu_req_is_sc_i = is_sc ? 1 : 0;
    dut->lsu_pmp_deny_i = pmp_deny ? 1 : 0;
    dut->lsu_req_tval_i = (req_tval != 0) ? req_tval : eff_addr;
    dut->lsu_rsp_ready_i = 1;
    dut->lsu_mem_req_ready_i = 1;
    dut->lsu_mem_rsp_valid_i = 0;
    dut->lsu_req_valid_i = 1;
    eval();

    bool req_accepted = false;
    bool pending_mem_rsp = false;
    uint64_t pending_mem_rdata = 0;
    bool pending_mem_fault = false;

    bool rsp_captured = false;
    for (int step = 0; step < 32; ++step) {
      eval();
      if (dut->lsu_req_valid_i && dut->lsu_req_ready_o) {
        req_accepted = true;
      }

      // Check if endpoint released serialization lock (busy=0 or rsp before write)
      // between the AMO read beat and write beat.
      if (req_accepted && is_amo && out.read_beats >= 1 && out.write_beats == 0 &&
          (!dut->lsu_busy_o || dut->lsu_rsp_valid_o)) {
        out.idle_between_beats = true;
        if (competing_agent_during_rmw && !dut->lsu_busy_o) {
          write_phys_u64(eff_addr & ~7ULL, competing_val, 0xFF);
        }
      }

      if (dut->lsu_rsp_valid_o && req_accepted && !rsp_captured) {
        rsp_captured = true;
        out.ok = true;
        out.fault = dut->lsu_rsp_fault_o != 0;
        out.cause = dut->lsu_rsp_cause_o;
        out.tval = dut->lsu_rsp_tval_o;
        out.data = dut->lsu_rsp_data_o;
        dut->lsu_req_valid_i = 0;
        if (!is_amo || out.fault || out.write_beats >= 1) {
          dut->lsu_mem_rsp_valid_i = 0;
          tick();
          return out;
        }
      }
      if (rsp_captured && (!is_amo || out.write_beats >= 1) && !dut->lsu_busy_o) {
        dut->lsu_mem_rsp_valid_i = 0;
        return out;
      }

      bool next_mem_rsp = false;
      uint64_t next_rdata = 0;
      bool next_fault = false;

      if (dut->lsu_mem_req_valid_o && dut->lsu_mem_req_ready_i) {
        ++out.mem_beats;
        if (dut->lsu_mem_req_amo_o) {
          out.saw_amo_attr = true;
          out.saw_amo_op = dut->lsu_mem_req_amo_op_o;
          out.saw_aq = dut->lsu_mem_req_aq_o != 0;
          out.saw_rl = dut->lsu_mem_req_rl_o != 0;
        }
        const uint64_t maddr = dut->lsu_mem_req_addr_o;
        next_fault = is_fault_paddr(maddr);
        if (dut->lsu_mem_req_we_o) {
          ++out.write_beats;
          if (!next_fault) {
            write_phys_u64(maddr, dut->lsu_mem_req_wdata_o, dut->lsu_mem_req_wstrb_o);
          }
          next_rdata = 0;
        } else {
          ++out.read_beats;
          next_rdata = next_fault ? 0ULL : read_phys_u64(maddr);
        }
        next_mem_rsp = true;
      }

      // Advance clock edge
      dut->clk = 1;
      ctx->timeInc(1);
      eval();

      dut->clk = 0;
      ctx->timeInc(1);
      if (req_accepted) {
        dut->lsu_req_valid_i = 0;
      }
      pending_mem_rsp = next_mem_rsp;
      pending_mem_rdata = next_rdata;
      pending_mem_fault = next_fault;
      dut->lsu_mem_rsp_valid_i = pending_mem_rsp ? 1 : 0;
      dut->lsu_mem_rsp_rdata_i = pending_mem_rdata;
      dut->lsu_mem_rsp_fault_i = pending_mem_fault ? 1 : 0;
      eval();
      ++cycle;
    }

    dut->lsu_req_valid_i = 0;
    dut->lsu_mem_rsp_valid_i = 0;
    eval();
    return out;
  }
};

}  // namespace mosaic_g2

#endif  // MOSAIC_SIM_COMMON_STAGE_G2_COMMON_H_
