// ============================================================================
// tb_chimera_dual_isa.cpp -- Dual-ISA Runtime Execution & Transactional Switch
// Verification for Project Chimera v0.3 (`Vmosaic_chimera_top`).
//
// Compiles Vmosaic_chimera_top ONCE and runs two completely different guest ISAs
// back-to-back on the same silicon via transactional Xchimera pack switching:
//   Part 1: Pack A (fixed32_isa -- Fixed-32 RISC/A64-like, writable R0, W/X views,
//           NZCV via aux6 + BIT_PERMUTE_PACK, post-indexed multi-dest LDR_POST)
//   Part 2: Pack B (varlen_cisc_isa -- Variable-length 1..6B CISC, 0x66 prefix,
//           ModeKey 0x10/0x11, ModRM + disp8/disp32 + imm8/imm32, partial 16b
//           MASK_MERGE vs 32b ZERO_EXT, RFLAGS, REG += [BASE+DISP], MMIO store)
//
// Verifies against independent Python oracle fixtures (chimera_compiled_packs.h):
//   - Directed + >=240 dynamic randomized commits per pack (pc, next_pc, len,
//     slots_mask, aux6, modified GuestStateBank slots, memory stores)
//   - CBC OFF (fence_i_i=1) vs ON architectural equivalence (I14)
//   - AtomicMacro fault rollback on multi-write LDR_POST & REG+=[BASE+DISP] (I06)
//   - Live permission revoke refusal (I10) & SMC page invalidation (I13/I15)
//   - Failed R16 pack switches (bad hash, budget exceeded, caps mismatch)
//   - Live I11 quiesce/drain/epoch barrier on Pack A -> Pack B switch
//   - MMIO non-speculative store check (I04/I05) & ModeKey isolation
//   - Cold ParseVM / Cold CAM vs Warm CBC cycle measurements
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <map>
#include <string>
#include <vector>

#include "Vmosaic_chimera_top.h"
#include "chimera_compiled_packs.h"
#include "sim_common.h"

namespace {

enum PackState : uint8_t {
  PACK_EMPTY = 0,
  PACK_STAGED = 1,
  PACK_VALIDATED = 2,
  PACK_ACTIVE = 3,
  PACK_QUIESCING = 4,
  PACK_RETIRED = 5,
};

enum CfgOp : uint8_t {
  CFG_CAM = 0,
  CFG_PARSE_PROG = 1,
  CFG_MICRO_PROG = 2,
  CFG_MANIFEST = 3,
};

enum XcmdOp : uint8_t {
  XCMD_QUERY = 0,
  XCMD_STAGE = 1,
  XCMD_VALIDATE = 2,
  XCMD_ACTIVATE = 3,
  XCMD_ENTER = 4,
  XCMD_LEAVE = 5,
  XCMD_INVALIDATE = 6,
};

enum FaultCode : uint8_t {
  FAULT_NONE = 0,
  FAULT_PARSE_REJECT = 1,
  FAULT_PARSE_STEP_LIMIT = 2,
  FAULT_PARSE_TRUNCATED = 3,
  FAULT_PARSE_UNDEF = 4,
  FAULT_EXEC_PERM = 5,
  FAULT_IMEM_FETCH = 6,
  FAULT_MICRO_UNDEF_TPL = 7,
  FAULT_MICRO_STEP_LIMIT = 8,
  FAULT_MICRO_DELTA_OVF = 9,
  FAULT_MICRO_TRAP = 10,
  FAULT_MEM_LOAD = 11,
  FAULT_MEM_STORE = 12,
  FAULT_CTRL_BAD_HASH = 13,
  FAULT_CTRL_CAPS_MISMATCH = 14,
  FAULT_CTRL_BUDGET_EXCEEDED = 15,
  FAULT_CTRL_BAD_STATE = 16,
};

constexpr uint32_t kHwCapsDefault = 0x000000FFu;
constexpr uint64_t kMmioBase = 0xF0000000ULL;
constexpr uint64_t kMmioLimit = 0xF0010000ULL;

struct MmioWriteEvent {
  uint64_t addr;
  uint64_t data;
  uint8_t size;
  bool commit_auth;
};

struct MemoryEnv {
  std::map<uint64_t, uint8_t> imem;
  std::map<uint64_t, uint64_t> imem_fault_qword;
  std::map<uint64_t, uint8_t> dmem;
  std::map<uint64_t, bool> dmem_fault_addr;
  std::vector<MmioWriteEvent> mmio_writes;

  bool imem_pending = false;
  uint64_t imem_pend_addr = 0;

  bool dmem_pending = false;
  bool dmem_pend_we = false;
  uint64_t dmem_pend_addr = 0;
  uint64_t dmem_pend_wdata = 0;
  uint8_t dmem_pend_size = 0;
  bool hold_dmem_rsp = false;

  uint32_t imem_reqs = 0;
  uint32_t unauth_writes_observed = 0;

  void Clear() {
    imem.clear();
    imem_fault_qword.clear();
    dmem.clear();
    dmem_fault_addr.clear();
    mmio_writes.clear();
    imem_pending = false;
    imem_pend_addr = 0;
    dmem_pending = false;
    dmem_pend_we = false;
    dmem_pend_addr = 0;
    dmem_pend_wdata = 0;
    dmem_pend_size = 0;
    hold_dmem_rsp = false;
    imem_reqs = 0;
    unauth_writes_observed = 0;
  }

  void WriteImemBytes(uint64_t addr, const uint8_t* data, size_t len) {
    for (size_t i = 0; i < len; ++i) {
      imem[addr + i] = data[i];
    }
  }

  void WriteDmem64(uint64_t addr, uint64_t val) {
    for (int b = 0; b < 8; ++b) {
      dmem[addr + static_cast<uint64_t>(b)] =
          static_cast<uint8_t>((val >> (8 * b)) & 0xFFu);
    }
  }

  uint64_t ReadDmemN(uint64_t addr, uint8_t nbytes) const {
    uint64_t v = 0;
    for (uint8_t b = 0; b < nbytes; ++b) {
      auto it = dmem.find(addr + static_cast<uint64_t>(b));
      if (it != dmem.end()) {
        v |= static_cast<uint64_t>(it->second) << (8 * b);
      }
    }
    return v;
  }

  uint64_t ReadImemQword(uint64_t qaddr) const {
    uint64_t v = 0;
    for (int b = 0; b < 8; ++b) {
      auto it = imem.find(qaddr + static_cast<uint64_t>(b));
      if (it != imem.end()) {
        v |= static_cast<uint64_t>(it->second) << (8 * b);
      }
    }
    return v;
  }

  void DriveBeforeEval(Vmosaic_chimera_top* dut) const {
    dut->imem_req_ready_i = 1;
    if (imem_pending) {
      dut->imem_rsp_valid_i = 1;
      const bool fault = imem_fault_qword.count(imem_pend_addr & ~7ULL) != 0;
      dut->imem_rsp_fault_i = fault ? 1 : 0;
      dut->imem_rsp_rdata_i = fault ? 0ULL : ReadImemQword(imem_pend_addr & ~7ULL);
    } else {
      dut->imem_rsp_valid_i = 0;
      dut->imem_rsp_fault_i = 0;
      dut->imem_rsp_rdata_i = 0;
    }

    dut->dmem_req_ready_i = 1;
    if (dmem_pending && !hold_dmem_rsp) {
      dut->dmem_rsp_valid_i = 1;
      const bool fault =
          dmem_fault_addr.count(dmem_pend_addr) != 0 && dmem_fault_addr.at(dmem_pend_addr);
      dut->dmem_rsp_fault_i = fault ? 1 : 0;
      dut->dmem_rsp_rdata_i = fault ? 0ULL : ReadDmemN(dmem_pend_addr, 8);
    } else {
      dut->dmem_rsp_valid_i = 0;
      dut->dmem_rsp_fault_i = 0;
      dut->dmem_rsp_rdata_i = 0;
    }
  }

  void UpdateOnEdge(Vmosaic_chimera_top* dut, mosaic::Reporter* rep) {
    if (dut->dmem_req_valid_o && dut->dmem_req_we_o) {
      const bool auth = (dut->dmem_req_commit_auth_o != 0);
      if (!auth) {
        ++unauth_writes_observed;
        rep->Check(false, "I04/I05: unauthorized speculative store/MMIO emitted!");
      }
      if (dut->dmem_req_addr_o >= kMmioBase && dut->dmem_req_addr_o < kMmioLimit) {
        mmio_writes.push_back(
            {dut->dmem_req_addr_o, dut->dmem_req_wdata_o, dut->dmem_req_size_o, auth});
      }
    }

    if (dut->imem_rsp_valid_i && dut->imem_rsp_ready_o) {
      imem_pending = false;
    }
    if (dut->imem_req_valid_o && dut->imem_req_ready_i) {
      ++imem_reqs;
      imem_pending = true;
      imem_pend_addr = dut->imem_req_addr_o;
    }

    if (dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o) {
      if (dmem_pend_we) {
        const bool fault =
            dmem_fault_addr.count(dmem_pend_addr) != 0 && dmem_fault_addr[dmem_pend_addr];
        if (!fault) {
          const int bytes = 1 << (dmem_pend_size & 0x3u);
          for (int b = 0; b < bytes; ++b) {
            dmem[dmem_pend_addr + static_cast<uint64_t>(b)] =
                static_cast<uint8_t>((dmem_pend_wdata >> (8 * b)) & 0xFFu);
          }
        }
      }
      dmem_pending = false;
    }

    if (dut->dmem_req_valid_o && dut->dmem_req_ready_i) {
      dmem_pending = true;
      dmem_pend_we = (dut->dmem_req_we_o != 0);
      dmem_pend_addr = dut->dmem_req_addr_o;
      dmem_pend_wdata = dut->dmem_req_wdata_o;
      dmem_pend_size = dut->dmem_req_size_o;
    }
  }
};

void SetDefaults(Vmosaic_chimera_top* dut) {
  dut->run_en_i = 0;
  dut->pc_set_valid_i = 0;
  dut->pc_set_val_i = 0;
  dut->mode_key_i = 0x01;
  dut->asid_i = 0x0010;
  dut->phys_page_i = 0x00001;
  dut->exec_perm_ok_i = 1;
  dut->code_gen_i = 1;
  dut->hw_caps_i = kHwCapsDefault;
  dut->redirect_i = 0;
  dut->redirect_pc_i = 0;
  dut->fence_i_i = 0;
  dut->coh_inv_valid_i = 0;
  dut->coh_inv_addr_i = 0;
  dut->phys_page_hi_valid_i = 0;
  dut->phys_page_hi_i = 0;
  dut->cbc_dbg_set_i = 0;
  dut->cbc_dbg_way_i = 0;
  dut->cfg_valid_i = 0;
  dut->cfg_op_i = 0;
  dut->cfg_idx_i = 0;
  dut->cfg_subword_i = 0;
  dut->cfg_data_i = 0;
  dut->xcmd_valid_i = 0;
  dut->xcmd_op_i = 0;
  dut->xcmd_arg_i = 0;
  dut->imem_req_ready_i = 1;
  dut->imem_rsp_valid_i = 0;
  dut->imem_rsp_rdata_i = 0;
  dut->imem_rsp_fault_i = 0;
  dut->dmem_req_ready_i = 1;
  dut->dmem_rsp_valid_i = 0;
  dut->dmem_rsp_rdata_i = 0;
  dut->dmem_rsp_fault_i = 0;
  dut->dbg_guest_idx_i = 0;
  dut->dbg_guest_wr_en_i = 0;
  dut->dbg_guest_wr_idx_i = 0;
  dut->dbg_guest_wr_val_i = 0;
  dut->dbg_fp_idx_i = 0;
  dut->dbg_fp_wr_en_i = 0;
  dut->dbg_fp_wr_idx_i = 0;
  dut->dbg_fp_wr_val_i = 0;
  dut->dbg_vec_idx_i = 0;
  dut->dbg_vec_wr_en_i = 0;
  dut->dbg_vec_wr_idx_i = 0;
  for (int i = 0; i < 4; ++i) {
    dut->dbg_vec_wr_val_i[i] = 0;
  }
}

void Step(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
          MemoryEnv* env = nullptr, mosaic::Reporter* rep = nullptr) {
  if (env) env->DriveBeforeEval(dut);
  dut->clk_i = 0;
  dut->eval();
  if (env && rep) env->UpdateOnEdge(dut, rep);
  dut->clk_i = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk) {
  SetDefaults(dut);
  dut->rst_n_i = 0;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk);
  }
  dut->rst_n_i = 1;
  Step(dut, clk);
}

void SendCfg(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
             uint8_t op, uint16_t idx, uint8_t subword, uint64_t data,
             mosaic::Reporter* rep = nullptr) {
  dut->cfg_valid_i = 1;
  dut->cfg_op_i = op;
  dut->cfg_idx_i = idx;
  dut->cfg_subword_i = subword;
  dut->cfg_data_i = data;
  Step(dut, clk);
  dut->cfg_valid_i = 0;
  if (rep && dut->cfg_reject_o != 0) {
    rep->Check(false, "unexpected cfg_reject_o during pack programming");
  }
}

void SendXcmd(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
              uint8_t op, uint64_t arg = 0) {
  dut->xcmd_valid_i = 1;
  dut->xcmd_op_i = op;
  dut->xcmd_arg_i = arg;
  Step(dut, clk);
  dut->xcmd_valid_i = 0;
}

void WriteManifest(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
                   uint32_t pack_hash, uint32_t verify_hash, uint32_t magic,
                   uint32_t req_caps, uint16_t cam_used, uint16_t parse_used,
                   uint16_t micro_used, uint16_t max_steps) {
  SendCfg(dut, clk, CFG_MANIFEST, 0, 0,
          static_cast<uint64_t>(pack_hash) |
              (static_cast<uint64_t>(verify_hash) << 32));
  SendCfg(dut, clk, CFG_MANIFEST, 0, 1,
          static_cast<uint64_t>(magic) |
              (static_cast<uint64_t>(req_caps) << 32));
  SendCfg(dut, clk, CFG_MANIFEST, 0, 2,
          static_cast<uint64_t>(cam_used) |
              (static_cast<uint64_t>(parse_used) << 16) |
              (static_cast<uint64_t>(micro_used) << 32) |
              (static_cast<uint64_t>(max_steps) << 48));
}

void ProgramAndActivatePack(
    Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
    const chimera_packs::PackManifest& manifest,
    const chimera_packs::CamEntry* cam, size_t cam_n,
    const uint64_t* parse_prog, size_t parse_n,
    const chimera_packs::TplEntry* tpls, size_t tpl_n,
    const uint64_t* micro_prog, size_t micro_n,
    uint8_t expected_epoch, const char* label) {
  SendXcmd(dut, clk, XCMD_STAGE);
  rep->Check(dut->xcmd_ok_o == 1 && dut->staged_state_o == PACK_STAGED,
             std::string(label) + ": XCMD_STAGE -> PACK_STAGED");

  // Clear unused CAM / ParseVM / MicroVM / Template slots deterministically so
  // leftover rules from an earlier pack can never match in the new pack.
  for (size_t i = 0; i < 32; ++i) {
    const uint16_t cidx = static_cast<uint16_t>(i) << 5;
    if (i < cam_n) {
      SendCfg(dut, clk, CFG_CAM, cidx, 0, cam[i].mask, rep);
      SendCfg(dut, clk, CFG_CAM, cidx, 1, cam[i].pattern, rep);
      SendCfg(dut, clk, CFG_CAM, cidx, 2, cam[i].ctrl, rep);
      SendCfg(dut, clk, CFG_CAM, cidx, 3, cam[i].descs, rep);
      SendCfg(dut, clk, CFG_CAM, cidx, 4, cam[i].imm_val, rep);
    } else {
      SendCfg(dut, clk, CFG_CAM, cidx, 2, 0ULL, rep);
    }
  }

  for (size_t i = 0; i < parse_n; ++i) {
    SendCfg(dut, clk, CFG_PARSE_PROG, static_cast<uint16_t>(i), 0, parse_prog[i], rep);
  }
  for (size_t t = 0; t < 64; ++t) {
    SendCfg(dut, clk, CFG_MICRO_PROG, static_cast<uint16_t>(512u + t), 0, 0ULL, rep);
  }
  for (size_t i = 0; i < tpl_n; ++i) {
    SendCfg(dut, clk, CFG_MICRO_PROG,
            static_cast<uint16_t>(512u + tpls[i].tpl_id), 0, tpls[i].desc, rep);
  }
  for (size_t i = 0; i < micro_n; ++i) {
    SendCfg(dut, clk, CFG_MICRO_PROG, static_cast<uint16_t>(i), 0, micro_prog[i], rep);
  }

  WriteManifest(dut, clk, manifest.pack_hash, manifest.pack_hash, manifest.magic,
                manifest.req_caps, manifest.cam_used, manifest.parse_used,
                manifest.micro_used, manifest.max_steps);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_ok_o == 1 && dut->staged_state_o == PACK_VALIDATED,
             std::string(label) + ": XCMD_VALIDATE -> PACK_VALIDATED");

  SendXcmd(dut, clk, XCMD_ACTIVATE);
  for (int c = 0; c < 6; ++c) {
    Step(dut, clk);
    if (dut->pack_state_o == PACK_ACTIVE &&
        dut->active_pack_hash_o == manifest.pack_hash) {
      break;
    }
  }
  rep->Check(dut->pack_state_o == PACK_ACTIVE &&
                 dut->active_pack_hash_o == manifest.pack_hash &&
                 dut->decode_epoch_o == expected_epoch,
             std::string(label) + ": XCMD_ACTIVATE -> PACK_ACTIVE with exact hash & epoch");

  SendXcmd(dut, clk, XCMD_ENTER);
  rep->Check(dut->xcmd_ok_o == 1 && dut->chimera_entered_o == 1,
             std::string(label) + ": XCMD_ENTER active");
}

void WriteGuestReg(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
                   uint8_t idx, uint64_t val) {
  dut->dbg_guest_wr_en_i = 1;
  dut->dbg_guest_wr_idx_i = idx;
  dut->dbg_guest_wr_val_i = val;
  Step(dut, clk);
  dut->dbg_guest_wr_en_i = 0;
}

uint64_t ReadGuestReg(Vmosaic_chimera_top* dut, uint8_t idx) {
  dut->dbg_guest_idx_i = idx;
  dut->clk_i = 0;
  dut->eval();
  return dut->dbg_guest_val_o;
}

void WriteFpReg(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
                uint8_t idx, uint64_t val) {
  dut->dbg_fp_wr_en_i = 1;
  dut->dbg_fp_wr_idx_i = idx;
  dut->dbg_fp_wr_val_i = val;
  Step(dut, clk);
  dut->dbg_fp_wr_en_i = 0;
}

uint64_t ReadFpReg(Vmosaic_chimera_top* dut, uint8_t idx) {
  dut->dbg_fp_idx_i = idx;
  dut->clk_i = 0;
  dut->eval();
  return dut->dbg_fp_val_o;
}

void WriteVecReg(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
                 uint8_t idx, uint64_t lo, uint64_t hi) {
  dut->dbg_vec_wr_en_i = 1;
  dut->dbg_vec_wr_idx_i = idx;
  dut->dbg_vec_wr_val_i[0] = static_cast<uint32_t>(lo & 0xFFFFFFFFULL);
  dut->dbg_vec_wr_val_i[1] = static_cast<uint32_t>((lo >> 32) & 0xFFFFFFFFULL);
  dut->dbg_vec_wr_val_i[2] = static_cast<uint32_t>(hi & 0xFFFFFFFFULL);
  dut->dbg_vec_wr_val_i[3] = static_cast<uint32_t>((hi >> 32) & 0xFFFFFFFFULL);
  Step(dut, clk);
  dut->dbg_vec_wr_en_i = 0;
}

void ReadVecReg(Vmosaic_chimera_top* dut, uint8_t idx, uint64_t* lo, uint64_t* hi) {
  dut->dbg_vec_idx_i = idx;
  dut->clk_i = 0;
  dut->eval();
  *lo = static_cast<uint64_t>(dut->dbg_vec_val_o[0]) |
        (static_cast<uint64_t>(dut->dbg_vec_val_o[1]) << 32);
  *hi = static_cast<uint64_t>(dut->dbg_vec_val_o[2]) |
        (static_cast<uint64_t>(dut->dbg_vec_val_o[3]) << 32);
}

void SetPc(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk, uint64_t pc) {
  dut->pc_set_valid_i = 1;
  dut->pc_set_val_i = pc;
  dut->phys_page_i = (pc >> 12) & ((1ULL << 44) - 1);
  Step(dut, clk);
  dut->pc_set_valid_i = 0;
}

struct InsnRunInfo {
  bool committed = false;
  bool faulted = false;
  uint8_t fault_code = 0;
  int cycles = 0;
  bool cbc_hit = false;
  bool used_cam = false;
  bool saw_mpp = false;
  uint8_t mpp_is_store = 0;
  uint8_t mpp_size = 0;
  uint8_t mpp_base_slot = 0;
  uint64_t mpp_disp = 0;
};

InsnRunInfo RunOneInstruction(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
                              MemoryEnv* env, mosaic::Reporter* rep,
                              int max_cycles = 220) {
  InsnRunInfo info;
  for (int c = 1; c <= max_cycles; ++c) {
    dut->run_en_i =
        (dut->macro_inflight_o || dut->commit_valid_o || dut->fault_valid_o) ? 0 : 1;
    // Observe combinational CBC hit / MPP whenever TOP_IDLE issues with run_en_i=1
    if (dut->run_en_i && !dut->macro_inflight_o) {
      dut->clk_i = 0;
      dut->eval();
      if (dut->cbc_hit_o) {
        info.cbc_hit = true;
      }
      if (dut->mpp_hint_valid_o) {
        info.saw_mpp = true;
        info.mpp_is_store = dut->mpp_hint_is_store_o;
        info.mpp_size = dut->mpp_hint_size_o;
        info.mpp_base_slot = dut->mpp_hint_base_slot_o;
        info.mpp_disp = dut->mpp_hint_disp_o;
      }
    }
    Step(dut, clk, env, rep);
    if (dut->mpp_hint_valid_o && !info.saw_mpp) {
      info.saw_mpp = true;
      info.mpp_is_store = dut->mpp_hint_is_store_o;
      info.mpp_size = dut->mpp_hint_size_o;
      info.mpp_base_slot = dut->mpp_hint_base_slot_o;
      info.mpp_disp = dut->mpp_hint_disp_o;
    }
    if (dut->commit_valid_o) {
      info.committed = true;
      info.cycles = c;
      info.used_cam = (dut->parse_used_cam_o != 0);
      dut->run_en_i = 0;
      return info;
    }
    if (dut->fault_valid_o) {
      info.faulted = true;
      info.fault_code = dut->fault_code_o;
      info.cycles = c;
      dut->run_en_i = 0;
      return info;
    }
  }
  dut->run_en_i = 0;
  return info;
}

struct CycleStats {
  uint64_t cold_pvm_cnt = 0;
  uint64_t cold_pvm_cycles = 0;
  uint64_t cold_cam_cnt = 0;
  uint64_t cold_cam_cycles = 0;
  uint64_t warm_cbc_cnt = 0;
  uint64_t warm_cbc_cycles = 0;
};

inline uint32_t EncF32R(uint8_t op6, uint8_t sf, uint8_t rd, uint8_t rn, uint8_t rm) {
  return (static_cast<uint32_t>(op6 & 0x3Fu) << 26) |
         (static_cast<uint32_t>(sf & 1u) << 25) |
         (static_cast<uint32_t>(rd & 0xFu) << 21) |
         (static_cast<uint32_t>(rn & 0xFu) << 17) |
         (static_cast<uint32_t>(rm & 0xFu) << 13);
}

inline uint32_t EncF32Im(uint8_t op6, uint8_t sf, uint8_t rd, uint8_t rn, uint16_t imm16) {
  return (static_cast<uint32_t>(op6 & 0x3Fu) << 26) |
         (static_cast<uint32_t>(sf & 1u) << 25) |
         (static_cast<uint32_t>(rd & 0xFu) << 21) |
         (static_cast<uint32_t>(rn & 0xFu) << 17) |
         static_cast<uint32_t>(imm16);
}

void ClearAux6(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
               mosaic::Reporter* rep, bool is_pack_b) {
  // Execute a 1-insn ADD (1 + 1 = 2) so hardware aux6_q resets cleanly to 0x00
  // without resetting the RTL or disturbing the active pack / decode_epoch.
  MemoryEnv env;
  if (!is_pack_b) {
    const uint32_t insn_adds = EncF32R(0x03, 0, 6, 6, 6);  // ADDS W6, W6, W6
    env.WriteImemBytes(0xF800ULL, reinterpret_cast<const uint8_t*>(&insn_adds), 4);
    dut->mode_key_i = 0x01;
  } else {
    const uint8_t insn_add[2] = {0x01, 0xF6};  // ADD ESI, ESI (mod=11, reg=6, rm=6)
    env.WriteImemBytes(0xF800ULL, insn_add, 2);
    dut->mode_key_i = 0x10;
  }
  WriteGuestReg(dut, clk, 6, 1ULL);
  dut->exec_perm_ok_i = 1;
  const uint8_t prev_fence = dut->fence_i_i;
  dut->fence_i_i = 1;
  SetPc(dut, clk, 0xF800ULL);
  const InsnRunInfo r = RunOneInstruction(dut, clk, &env, rep);
  dut->fence_i_i = prev_fence;
  rep->Check(r.committed && dut->aux6_o == 0x00u, "ClearAux6: aux6_q zeroed to 0x00");
}

struct StreamSnapshot {
  uint64_t final_pc = 0;
  uint8_t final_aux6 = 0;
  uint8_t final_fp_aux5 = 0;
  uint8_t final_fp_rm = 0;
  uint8_t final_vl = 0;
  uint8_t final_vsew = 0;
  uint16_t final_vmask = 0;
  uint64_t slots[32] = {};
  uint64_t fp_slots[32] = {};
  uint64_t vec_lo[32] = {};
  uint64_t vec_hi[32] = {};
  std::map<uint64_t, uint8_t> dmem;
};

StreamSnapshot ExecuteAndVerifyGoldenStream(
    Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
    const uint8_t* imem_bytes, size_t imem_len, uint64_t init_pc, uint64_t end_pc,
    const uint64_t init_slots[32], const uint64_t init_fp_slots[32],
    const uint64_t init_vec_lo[32], const uint64_t init_vec_hi[32],
    const chimera_packs::MemInit* dmem_init, size_t dmem_init_len,
    const chimera_packs::GoldenCommit* commits, size_t commit_count,
    uint8_t mode_key, bool force_cbc_off, bool is_pack_b,
    CycleStats* stats, const char* tag) {
  ClearAux6(dut, clk, rep, is_pack_b);
  MemoryEnv env;
  env.WriteImemBytes(init_pc, imem_bytes, imem_len);
  for (size_t i = 0; i < dmem_init_len; ++i) {
    env.WriteDmem64(dmem_init[i].addr, dmem_init[i].val);
  }

  for (uint8_t r = 0; r < 32; ++r) {
    WriteGuestReg(dut, clk, r, init_slots[r]);
    WriteFpReg(dut, clk, r, init_fp_slots[r]);
    WriteVecReg(dut, clk, r, init_vec_lo[r], init_vec_hi[r]);
  }
  const uint8_t base_fp_aux5 = dut->fp_aux5_o;
  dut->mode_key_i = mode_key;
  dut->exec_perm_ok_i = 1;
  dut->fence_i_i = force_cbc_off ? 1 : 0;
  SetPc(dut, clk, init_pc);

  uint64_t model_slots[32];
  uint64_t model_fp_slots[32];
  uint64_t model_vec_lo[32];
  uint64_t model_vec_hi[32];
  for (int r = 0; r < 32; ++r) {
    model_slots[r] = init_slots[r];
    model_fp_slots[r] = init_fp_slots[r];
    model_vec_lo[r] = init_vec_lo[r];
    model_vec_hi[r] = init_vec_hi[r];
  }

  for (size_t idx = 0; idx < commit_count; ++idx) {
    const chimera_packs::GoldenCommit& exp = commits[idx];
    dut->phys_page_i = (dut->pc_o >> 12) & ((1ULL << 44) - 1);
    const InsnRunInfo info = RunOneInstruction(dut, clk, &env, rep, 240);
    if (!info.committed || info.faulted) {
      rep->Mismatch(std::string(tag) + " step " + std::to_string(idx),
                    "commit", "fault=" + std::to_string(info.fault_code));
      rep->Check(false, std::string(tag) + ": unexpected fault/timeout");
      break;
    }

    if (force_cbc_off) {
      if (info.cbc_hit) {
        rep->Check(false, std::string(tag) + ": fence_i_i=1 allowed CBC hit");
        break;
      }
    } else if (stats != nullptr) {
      if (info.cbc_hit) {
        stats->warm_cbc_cnt++;
        stats->warm_cbc_cycles += static_cast<uint64_t>(info.cycles);
      } else if (info.used_cam) {
        stats->cold_cam_cnt++;
        stats->cold_cam_cycles += static_cast<uint64_t>(info.cycles);
      } else {
        stats->cold_pvm_cnt++;
        stats->cold_pvm_cycles += static_cast<uint64_t>(info.cycles);
      }
    }

    const uint8_t exp_fp_aux5 = static_cast<uint8_t>(base_fp_aux5 | exp.fp_aux5);
    if (dut->commit_pc_o != exp.commit_pc ||
        dut->commit_next_pc_o != exp.next_pc ||
        dut->commit_len_o != exp.insn_len ||
        dut->commit_slots_mask_o != exp.slots_mask ||
        dut->aux6_o != exp.aux6 ||
        dut->fp_aux5_o != exp_fp_aux5 ||
        dut->fp_rm_o != exp.fp_rm ||
        dut->vl_o != exp.vl ||
        dut->vsew_o != exp.vsew ||
        dut->vmask_o != exp.vmask) {
      rep->Mismatch(
          std::string(tag) + " commit[" + std::to_string(idx) + "] at " +
              mosaic::Hex(exp.commit_pc, 8),
          "next=" + mosaic::Hex(exp.next_pc, 8) + " len=" + std::to_string(exp.insn_len) +
              " mask=" + mosaic::Hex(exp.slots_mask, 8) + " aux6=" + mosaic::Hex(exp.aux6, 2) +
              " fp5=" + mosaic::Hex(exp_fp_aux5, 2),
          "next=" + mosaic::Hex(dut->commit_next_pc_o, 8) +
              " len=" + std::to_string(dut->commit_len_o) +
              " mask=" + mosaic::Hex(dut->commit_slots_mask_o, 8) +
              " aux6=" + mosaic::Hex(dut->aux6_o, 2) +
              " fp5=" + mosaic::Hex(dut->fp_aux5_o, 2));
      rep->Check(false, std::string(tag) + ": commit metadata mismatch vs oracle");
      break;
    }

    for (int d = 0; d < 4; ++d) {
      const uint8_t s = exp.deltas[d].slot;
      if (s < 32u && ((exp.slots_mask >> s) & 1u)) {
        model_slots[s] = exp.deltas[d].val;
      }
    }
    for (int d = 0; d < 2; ++d) {
      const uint8_t fs = exp.fp_deltas[d].slot;
      if (fs < 32u) {
        model_fp_slots[fs] = exp.fp_deltas[d].val;
      }
      const uint8_t vs = exp.vec_deltas[d].slot;
      if (vs < 32u) {
        model_vec_lo[vs] = exp.vec_deltas[d].lo;
        model_vec_hi[vs] = exp.vec_deltas[d].hi;
      }
    }
    bool bank_err = false;
    for (uint8_t r = 0; r < 32 && !bank_err; ++r) {
      const uint64_t actual = ReadGuestReg(dut, r);
      if (actual != model_slots[r]) {
        rep->Mismatch(
            std::string(tag) + " commit[" + std::to_string(idx) + "] slot " + std::to_string(r),
            mosaic::Hex(model_slots[r]), mosaic::Hex(actual));
        rep->Check(false, std::string(tag) + ": GuestStateBank mismatch vs oracle");
        bank_err = true;
      }
      const uint64_t fp_act = ReadFpReg(dut, r);
      if (!bank_err && fp_act != model_fp_slots[r]) {
        rep->Mismatch(
            std::string(tag) + " commit[" + std::to_string(idx) + "] fp_slot " + std::to_string(r),
            mosaic::Hex(model_fp_slots[r]), mosaic::Hex(fp_act));
        rep->Check(false, std::string(tag) + ": GuestFPBank mismatch vs oracle");
        bank_err = true;
      }
      uint64_t vlo_act = 0, vhi_act = 0;
      ReadVecReg(dut, r, &vlo_act, &vhi_act);
      if (!bank_err && (vlo_act != model_vec_lo[r] || vhi_act != model_vec_hi[r])) {
        rep->Mismatch(
            std::string(tag) + " commit[" + std::to_string(idx) + "] vec_slot " + std::to_string(r),
            mosaic::Hex(model_vec_hi[r]) + "_" + mosaic::Hex(model_vec_lo[r]),
            mosaic::Hex(vhi_act) + "_" + mosaic::Hex(vlo_act));
        rep->Check(false, std::string(tag) + ": GuestVecBank mismatch vs oracle");
        bank_err = true;
      }
    }
    if (bank_err) {
      break;
    }

    if (exp.mem_write_valid) {
      if (exp.mem_write_size == 16u) {
        const uint64_t actual_lo = env.ReadDmemN(exp.mem_write_addr, 8);
        const uint64_t actual_hi = env.ReadDmemN(exp.mem_write_addr + 8ULL, 8);
        if (actual_lo != exp.mem_write_data || actual_hi != exp.mem_write_data_hi) {
          rep->Mismatch(
              std::string(tag) + " vec128_mem[" + mosaic::Hex(exp.mem_write_addr, 8) + "]",
              mosaic::Hex(exp.mem_write_data_hi) + "_" + mosaic::Hex(exp.mem_write_data),
              mosaic::Hex(actual_hi) + "_" + mosaic::Hex(actual_lo));
          rep->Check(false, std::string(tag) + ": 128b VSTORE memory mismatch vs oracle");
          break;
        }
      } else {
        const uint64_t actual_mem = env.ReadDmemN(exp.mem_write_addr, exp.mem_write_size);
        const uint64_t mask = (exp.mem_write_size >= 8)
                                  ? UINT64_MAX
                                  : ((1ULL << (8 * exp.mem_write_size)) - 1ULL);
        if ((actual_mem & mask) != (exp.mem_write_data & mask)) {
          rep->Mismatch(
              std::string(tag) + " mem[" + mosaic::Hex(exp.mem_write_addr, 8) + "]",
              mosaic::Hex(exp.mem_write_data & mask), mosaic::Hex(actual_mem & mask));
          rep->Check(false, std::string(tag) + ": memory store mismatch vs oracle");
          break;
        }
      }
    }
  }

  rep->Check(dut->pc_o == end_pc,
             std::string(tag) + ": final PC matches oracle end_pc (" +
                 std::to_string(commit_count) + " commits verified)");
  dut->fence_i_i = 0;

  StreamSnapshot snap;
  snap.final_pc = dut->pc_o;
  snap.final_aux6 = dut->aux6_o;
  snap.final_fp_aux5 = dut->fp_aux5_o;
  snap.final_fp_rm = dut->fp_rm_o;
  snap.final_vl = dut->vl_o;
  snap.final_vsew = dut->vsew_o;
  snap.final_vmask = dut->vmask_o;
  for (uint8_t r = 0; r < 32; ++r) {
    snap.slots[r] = ReadGuestReg(dut, r);
    snap.fp_slots[r] = ReadFpReg(dut, r);
    ReadVecReg(dut, r, &snap.vec_lo[r], &snap.vec_hi[r]);
  }
  snap.dmem = env.dmem;
  return snap;
}

void CheckSnapshotEqual(mosaic::Reporter* rep, const StreamSnapshot& a,
                        const StreamSnapshot& b, const char* what) {
  bool eq = (a.final_pc == b.final_pc) && (a.final_aux6 == b.final_aux6) &&
            (a.final_fp_aux5 == b.final_fp_aux5) && (a.final_fp_rm == b.final_fp_rm) &&
            (a.final_vl == b.final_vl) && (a.final_vsew == b.final_vsew) &&
            (a.final_vmask == b.final_vmask) && (a.dmem == b.dmem);
  for (int r = 0; r < 32 && eq; ++r) {
    if (a.slots[r] != b.slots[r] || a.fp_slots[r] != b.fp_slots[r] ||
        a.vec_lo[r] != b.vec_lo[r] || a.vec_hi[r] != b.vec_hi[r]) {
      eq = false;
    }
  }
  rep->Check(eq, what);
}

struct StreamRate {
  double cpi = 0.0;
  uint64_t cycles = 0;
  uint32_t imem_reqs = 0;
  uint32_t ibuf_hits = 0;
  uint32_t fast_folds = 0;
  uint32_t cbc_hits = 0;
};

StreamRate MeasureContinuousStream(
    Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
    uint64_t init_pc, const uint8_t* bytes, size_t len, size_t n_insns,
    uint8_t mode_key, bool flush_before) {
  MemoryEnv env;
  env.WriteImemBytes(init_pc, bytes, len);
  for (uint8_t r = 0; r < 8; ++r) {
    WriteGuestReg(dut, clk, r, 0x100ULL + r);
    WriteFpReg(dut, clk, r, 0x3FF0000000000000ULL);
    WriteVecReg(dut, clk, r, 0x0000000200000001ULL, 0x0000000400000003ULL);
  }
  dut->mode_key_i = mode_key;
  dut->exec_perm_ok_i = 1;
  dut->phys_page_i = (init_pc >> 12) & ((1ULL << 44) - 1);
  if (flush_before) {
    dut->fence_i_i = 1;
    Step(dut, clk);
    dut->fence_i_i = 0;
  }
  SetPc(dut, clk, init_pc);
  const uint32_t ibuf0 = dut->o_ibuf_hit_ctr_o;
  const uint32_t fold0 = dut->o_fast_fold_ctr_o;
  const uint32_t cbc0 = dut->o_cbc_hit_ctr_o;
  dut->run_en_i = 1;
  size_t commits = 0;
  uint64_t cycles = 0;
  for (int c = 0; c < 4000; ++c) {
    Step(dut, clk, &env, rep);
    ++cycles;
    if (dut->fault_valid_o) {
      rep->Check(false, "MeasureContinuousStream: unexpected fault");
      break;
    }
    if (dut->commit_valid_o) {
      ++commits;
      if (commits == n_insns) break;
    }
  }
  dut->run_en_i = 0;
  for (int c = 0; c < 10 && dut->macro_inflight_o; ++c) Step(dut, clk, &env, rep);
  StreamRate out;
  out.cycles = cycles;
  out.cpi = n_insns ? static_cast<double>(cycles) / static_cast<double>(n_insns) : 0.0;
  out.imem_reqs = env.imem_reqs;
  out.ibuf_hits = dut->o_ibuf_hit_ctr_o - ibuf0;
  out.fast_folds = dut->o_fast_fold_ctr_o - fold0;
  out.cbc_hits = dut->o_cbc_hit_ctr_o - cbc0;
  return out;
}

void RunDualIsaSuite(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
                     mosaic::Reporter* rep, uint64_t seed) {
  Reset(dut, clk);
  mosaic::Rng rng(seed ? seed : 1ULL);

  // =========================================================================
  // PART 1: Pack A (Fixed-32 RISC/A64-like)
  // =========================================================================
  ProgramAndActivatePack(
      dut, clk, rep, chimera_packs::kPackAManifest,
      chimera_packs::kPackACam, sizeof(chimera_packs::kPackACam) / sizeof(chimera_packs::CamEntry),
      chimera_packs::kPackAParseProg,
      sizeof(chimera_packs::kPackAParseProg) / sizeof(uint64_t),
      chimera_packs::kPackATemplates,
      sizeof(chimera_packs::kPackATemplates) / sizeof(chimera_packs::TplEntry),
      chimera_packs::kPackAMicroProg,
      sizeof(chimera_packs::kPackAMicroProg) / sizeof(uint64_t),
      1, "PackA");

  // 1a. Directed Pack A corpus (writable R0, W vs X views, NZCV, LDR_POST, B.cond, FP/Vec)
  CycleStats stats_a;
  const StreamSnapshot snap_a_dir_on = ExecuteAndVerifyGoldenStream(
      dut, clk, rep,
      chimera_packs::kPackADirImem, sizeof(chimera_packs::kPackADirImem),
      chimera_packs::kPackADirInitPc, chimera_packs::kPackADirEndPc,
      chimera_packs::kPackADirInitSlots,
      chimera_packs::kPackADirInitFpSlots,
      chimera_packs::kPackADirInitVecSlotsLo,
      chimera_packs::kPackADirInitVecSlotsHi,
      chimera_packs::kPackADirDmem,
      sizeof(chimera_packs::kPackADirDmem) / sizeof(chimera_packs::MemInit),
      chimera_packs::kPackADirCommits,
      sizeof(chimera_packs::kPackADirCommits) / sizeof(chimera_packs::GoldenCommit),
      0x01, false, false, &stats_a, "PackA_Directed_CBC_ON");

  // CBC OFF vs ON equivalence on Pack A directed corpus (I14)
  const StreamSnapshot snap_a_dir_off = ExecuteAndVerifyGoldenStream(
      dut, clk, rep,
      chimera_packs::kPackADirImem, sizeof(chimera_packs::kPackADirImem),
      chimera_packs::kPackADirInitPc, chimera_packs::kPackADirEndPc,
      chimera_packs::kPackADirInitSlots,
      chimera_packs::kPackADirInitFpSlots,
      chimera_packs::kPackADirInitVecSlotsLo,
      chimera_packs::kPackADirInitVecSlotsHi,
      chimera_packs::kPackADirDmem,
      sizeof(chimera_packs::kPackADirDmem) / sizeof(chimera_packs::MemInit),
      chimera_packs::kPackADirCommits,
      sizeof(chimera_packs::kPackADirCommits) / sizeof(chimera_packs::GoldenCommit),
      0x01, true, false, nullptr, "PackA_Directed_CBC_OFF");
  CheckSnapshotEqual(rep, snap_a_dir_on, snap_a_dir_off,
                     "PackA I14: CBC OFF vs ON bit-identical directed architectural state");

  // 1b. Randomized >=260-instruction Pack A corpus (with CBC ON and OFF equivalence)
  const StreamSnapshot snap_a_rand_on = ExecuteAndVerifyGoldenStream(
      dut, clk, rep,
      chimera_packs::kPackARandImem, sizeof(chimera_packs::kPackARandImem),
      chimera_packs::kPackARandInitPc, chimera_packs::kPackARandEndPc,
      chimera_packs::kPackARandInitSlots,
      chimera_packs::kPackARandInitFpSlots,
      chimera_packs::kPackARandInitVecSlotsLo,
      chimera_packs::kPackARandInitVecSlotsHi,
      chimera_packs::kPackARandDmem,
      sizeof(chimera_packs::kPackARandDmem) / sizeof(chimera_packs::MemInit),
      chimera_packs::kPackARandCommits,
      sizeof(chimera_packs::kPackARandCommits) / sizeof(chimera_packs::GoldenCommit),
      0x01, false, false, &stats_a, "PackA_Random266_CBC_ON");

  const StreamSnapshot snap_a_rand_off = ExecuteAndVerifyGoldenStream(
      dut, clk, rep,
      chimera_packs::kPackARandImem, sizeof(chimera_packs::kPackARandImem),
      chimera_packs::kPackARandInitPc, chimera_packs::kPackARandEndPc,
      chimera_packs::kPackARandInitSlots,
      chimera_packs::kPackARandInitFpSlots,
      chimera_packs::kPackARandInitVecSlotsLo,
      chimera_packs::kPackARandInitVecSlotsHi,
      chimera_packs::kPackARandDmem,
      sizeof(chimera_packs::kPackARandDmem) / sizeof(chimera_packs::MemInit),
      chimera_packs::kPackARandCommits,
      sizeof(chimera_packs::kPackARandCommits) / sizeof(chimera_packs::GoldenCommit),
      0x01, true, false, nullptr, "PackA_Random266_CBC_OFF");
  CheckSnapshotEqual(rep, snap_a_rand_on, snap_a_rand_off,
                     "PackA I14: CBC OFF vs ON bit-identical >=260-insn random corpus");

  // 1c. Apples-to-apples Cold ParseVM vs Warm CBC and Cold CAM vs Warm CBC on Pack A
  MemoryEnv env_a;
  // EOR X2, X0, X1 (ParseVM fallback) at 0xA000; LDR X3, [X4, #16] (CAM + MPP) at 0xA004
  const uint32_t insn_pvm_eor = EncF32R(0x07, 1, 2, 0, 1);
  const uint32_t insn_cam_ldr = EncF32Im(0x10, 1, 3, 4, 16);
  env_a.WriteImemBytes(0xA000ULL, reinterpret_cast<const uint8_t*>(&insn_pvm_eor), 4);
  env_a.WriteImemBytes(0xA004ULL, reinterpret_cast<const uint8_t*>(&insn_cam_ldr), 4);
  env_a.WriteDmem64(0x4010ULL, 0xCAFE123456789ABULL);
  WriteGuestReg(dut, clk, 0, 0xAAAA000011112222ULL);
  WriteGuestReg(dut, clk, 1, 0x5555000011112222ULL);
  WriteGuestReg(dut, clk, 4, 0x4000ULL);
  dut->mode_key_i = 0x01;
  dut->exec_perm_ok_i = 1;
  // Flush CBC cleanly via fence_i pulse before measuring Cold vs Warm
  dut->fence_i_i = 1;
  Step(dut, clk);
  dut->fence_i_i = 0;

  SetPc(dut, clk, 0xA000ULL);
  const InsnRunInfo a_cold_pvm = RunOneInstruction(dut, clk, &env_a, rep);
  const InsnRunInfo a_cold_cam = RunOneInstruction(dut, clk, &env_a, rep);
  const uint32_t imem_before_warm_a = env_a.imem_reqs;
  SetPc(dut, clk, 0xA000ULL);
  const InsnRunInfo a_warm_pvm = RunOneInstruction(dut, clk, &env_a, rep);
  const InsnRunInfo a_warm_cam = RunOneInstruction(dut, clk, &env_a, rep);
  rep->Check(a_cold_pvm.committed && !a_cold_pvm.cbc_hit && !a_cold_pvm.used_cam,
             "PackA benchmark: EOR executed via cold ParseVM");
  rep->Check(a_cold_cam.committed && !a_cold_cam.cbc_hit && a_cold_cam.used_cam,
             "PackA benchmark: LDR executed via cold CAM");
  rep->Check(a_warm_pvm.committed && a_warm_pvm.cbc_hit &&
                 a_warm_cam.committed && a_warm_cam.cbc_hit &&
                 env_a.imem_reqs == imem_before_warm_a,
             "PackA benchmark: warm CBC hits bypassed imem & ParseVM/CAM");
  rep->Check(a_warm_cam.saw_mpp && a_warm_cam.mpp_is_store == 0 &&
                 a_warm_cam.mpp_base_slot == 4 && a_warm_cam.mpp_disp == 16,
             "PackA Evolution 4 MPP hint exported accurately on warm LDR CBC hit");

  // 1d. Pack A I06 fault rollback on multi-write LDR_POST (catches MUTANT_PARTIAL_COMMIT!)
  const uint32_t insn_ldrp_fault = EncF32Im(0x12, 1, 2, 4, 32);
  env_a.WriteImemBytes(0xA100ULL, reinterpret_cast<const uint8_t*>(&insn_ldrp_fault), 4);
  env_a.dmem_fault_addr[0xBEEF0000ULL] = true;
  WriteGuestReg(dut, clk, 2, 0x1111222233334444ULL);
  WriteGuestReg(dut, clk, 4, 0xBEEF0000ULL);
  SetPc(dut, clk, 0xA100ULL);
  const InsnRunInfo ldrp_flt = RunOneInstruction(dut, clk, &env_a, rep);
  rep->Check(ldrp_flt.faulted && ldrp_flt.fault_code == FAULT_MEM_LOAD &&
                 ReadGuestReg(dut, 2) == 0x1111222233334444ULL &&
                 ReadGuestReg(dut, 4) == 0xBEEF0000ULL,
             "PackA I06: faulting LDR_POST rolled back both base & dest (catches PARTIAL_COMMIT)");

  // 1e. Pack A illegal encodings -> FAULT_PARSE_REJECT (invalid op, R8, invalid cond, bad mode)
  const uint32_t insn_bad_op = EncF32R(0x3F, 0, 0, 1, 2);
  const uint32_t insn_bad_reg = EncF32R(0x04, 1, 8, 1, 2);
  const uint32_t insn_bad_cond = (0x18u << 26) | (14u << 21) | 4u;
  env_a.WriteImemBytes(0xA110ULL, reinterpret_cast<const uint8_t*>(&insn_bad_op), 4);
  env_a.WriteImemBytes(0xA114ULL, reinterpret_cast<const uint8_t*>(&insn_bad_reg), 4);
  env_a.WriteImemBytes(0xA118ULL, reinterpret_cast<const uint8_t*>(&insn_bad_cond), 4);
  for (uint64_t bad_pc : {0xA110ULL, 0xA114ULL, 0xA118ULL}) {
    SetPc(dut, clk, bad_pc);
    const InsnRunInfo r = RunOneInstruction(dut, clk, &env_a, rep);
    rep->Check(r.faulted && r.fault_code == FAULT_PARSE_REJECT,
               "PackA illegal encoding rejected with FAULT_PARSE_REJECT");
  }

  // 1f. Pack A I10 live execute permission revoke refuses warmed CBC hit! (catches CBC_SKIP_PERM)
  SetPc(dut, clk, 0xA000ULL);
  dut->exec_perm_ok_i = 0;
  dut->run_en_i = 1;
  dut->clk_i = 0;
  dut->eval();
  rep->Check(dut->cbc_hit_o == 0,
             "PackA I10: !exec_perm_ok_i refuses combinational CBC hit (catches CBC_SKIP_PERM)");
  Step(dut, clk, &env_a, rep);
  dut->run_en_i = 0;
  rep->Check(dut->fault_valid_o == 1 && dut->fault_code_o == FAULT_EXEC_PERM,
             "PackA I10: !exec_perm_ok_i raises FAULT_EXEC_PERM");
  dut->exec_perm_ok_i = 1;

  // 1g. Pack A I13/I15 SMC coherence page invalidation
  const uint32_t patched_sub = EncF32R(0x02, 1, 2, 0, 1);  // replace EOR at 0xA000 with SUB X2, X0, X1
  env_a.WriteImemBytes(0xA000ULL, reinterpret_cast<const uint8_t*>(&patched_sub), 4);
  SetPc(dut, clk, 0xA000ULL);
  dut->coh_inv_valid_i = 1;
  dut->coh_inv_addr_i = 0x0000A080ULL;  // same phys_page 0xA!
  dut->run_en_i = 1;
  dut->clk_i = 0;
  dut->eval();
  rep->Check(dut->cbc_hit_o == 0, "PackA I13/I15: same-cycle coh_inv suppresses CBC hit");
  dut->run_en_i = 0;
  Step(dut, clk, &env_a, rep);
  dut->coh_inv_valid_i = 0;
  rep->Check(dut->cbc_inv_ack_o == 1, "PackA I13/I15: CBC acked page invalidation");
  SetPc(dut, clk, 0xA000ULL);
  const InsnRunInfo post_smc = RunOneInstruction(dut, clk, &env_a, rep);
  rep->Check(post_smc.committed && !post_smc.cbc_hit &&
                 ReadGuestReg(dut, 2) == (0xAAAA000011112222ULL - 0x5555000011112222ULL),
             "PackA I13/I15: SMC coherence page invalidation forced re-decode of patched insn");

  // 1h. Pack A v0.4 VLD.128 2-beat fault rollback check (I06_FP_VEC)
  env_a.WriteDmem64(0xBAD0ULL, 0x1122334455667788ULL);
  env_a.dmem_fault_addr[0xBAD8ULL] = true;
  WriteGuestReg(dut, clk, 4, 0xBAD0ULL);
  WriteVecReg(dut, clk, 2, 0xCAFEBABECAFED00DULL, 0xDEAD1234DEAD5678ULL);
  const uint32_t insn_vld_a_flt = EncF32Im(0x31, 0, 2, 4, 0);
  env_a.WriteImemBytes(0xA140ULL, reinterpret_cast<const uint8_t*>(&insn_vld_a_flt), 4);
  SetPc(dut, clk, 0xA140ULL);
  const InsnRunInfo vld_a_flt = RunOneInstruction(dut, clk, &env_a, rep);
  uint64_t a_vlo = 0, a_vhi = 0;
  ReadVecReg(dut, 2, &a_vlo, &a_vhi);
  rep->Check(vld_a_flt.faulted && vld_a_flt.fault_code == FAULT_MEM_LOAD &&
                 a_vlo == 0xCAFEBABECAFED00DULL && a_vhi == 0xDEAD1234DEAD5678ULL,
             "PackA I06_FP_VEC: VLD.128 2nd-beat fault rolled back V2 cleanly");

  // 1i. Pack A v0.4 Continuous Int+FP+Vec stream Cold vs Warm benchmark
  uint8_t stream_a_bytes[20 * 4];
  const uint32_t a_ops[4] = {
      EncF32R(0x01, 1, 0, 0, 1),  // ADD_X  R0, R0, R1
      EncF32R(0x26, 0, 0, 1, 2),  // FADD_S F0, F1, F2
      EncF32R(0x2D, 0, 0, 1, 2),  // VADD_32 V0, V1, V2
      EncF32R(0x2F, 0, 3, 4, 5),  // VFADD_S V3, V4, V5
  };
  for (int i = 0; i < 20; ++i) {
    const uint32_t w = a_ops[i & 3];
    for (int b = 0; b < 4; ++b) {
      stream_a_bytes[i * 4 + b] = static_cast<uint8_t>((w >> (8 * b)) & 0xFFu);
    }
  }
  const StreamRate a_stream_cold = MeasureContinuousStream(
      dut, clk, rep, 0xD000ULL, stream_a_bytes, sizeof(stream_a_bytes), 16, 0x01, true);
  const StreamRate a_stream_warm = MeasureContinuousStream(
      dut, clk, rep, 0xD000ULL, stream_a_bytes, sizeof(stream_a_bytes), 16, 0x01, false);
  rep->Check(a_stream_cold.ibuf_hits > 0 && a_stream_cold.fast_folds > 0 &&
                 a_stream_warm.imem_reqs == 0 && a_stream_warm.cpi < a_stream_cold.cpi,
             "PackA v0.4 continuous Int+FP+Vec stream: IBUF + FAST_DONE_FOLD + zero-bubble Warm CBC");

  // =========================================================================
  // PART 2: Transactional Pack Switch (Pack A -> Pack B on same silicon!)
  // =========================================================================
  // 2a. R16 failed activations (bad hash, over-budget, caps mismatch) MUST keep Pack A intact!
  SendXcmd(dut, clk, XCMD_STAGE);
  WriteManifest(dut, clk, 0xDEAD0001u, 0xBEEF0002u, 0x43484D33u, 0x0Fu, 10, 10, 10, 64);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_reject_o == 1 && dut->xcmd_fault_code_o == FAULT_CTRL_BAD_HASH &&
                 dut->pack_state_o == PACK_ACTIVE &&
                 dut->active_pack_hash_o == chimera_packs::kPackAManifest.pack_hash &&
                 dut->decode_epoch_o == 1,
             "R16: bad-hash pack rejected while Pack A remains ACTIVE");

  SendXcmd(dut, clk, XCMD_STAGE);
  WriteManifest(dut, clk, 0x12345678u, 0x12345678u, 0x43484D33u, 0x0Fu, 33, 10, 10, 64);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_reject_o == 1 && dut->xcmd_fault_code_o == FAULT_CTRL_BUDGET_EXCEEDED &&
                 dut->pack_state_o == PACK_ACTIVE &&
                 dut->active_pack_hash_o == chimera_packs::kPackAManifest.pack_hash,
             "R16: over-budget (cam_used=33) pack rejected while Pack A remains ACTIVE");

  SendXcmd(dut, clk, XCMD_STAGE);
  WriteManifest(dut, clk, 0x12345678u, 0x12345678u, 0x43484D33u, 0x80000001u, 10, 10, 10, 64);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_reject_o == 1 && dut->xcmd_fault_code_o == FAULT_CTRL_CAPS_MISMATCH &&
                 dut->pack_state_o == PACK_ACTIVE &&
                 dut->active_pack_hash_o == chimera_packs::kPackAManifest.pack_hash,
             "R16: caps-mismatch pack rejected while Pack A remains ACTIVE");

  // 2b. I11 live ACTIVATE quiesce/drain/epoch barrier (catches BAD_ACTIVATE!)
  // Start a slow Pack A LDR while Pack A SRAMs are intact, stall dmem response,
  // issue STAGE -> VALIDATE -> ACTIVATE, and verify epoch stays 1 until drained!
  WriteGuestReg(dut, clk, 4, 0x4000ULL);
  WriteGuestReg(dut, clk, 6, 0ULL);
  env_a.WriteDmem64(0x4020ULL, 0x0102030405060708ULL);
  const uint32_t insn_slow_ldr = EncF32Im(0x10, 1, 6, 4, 32);
  env_a.WriteImemBytes(0xA200ULL, reinterpret_cast<const uint8_t*>(&insn_slow_ldr), 4);
  env_a.hold_dmem_rsp = true;
  SetPc(dut, clk, 0xA200ULL);
  dut->run_en_i = 1;
  bool inflight_seen = false;
  for (int c = 0; c < 40; ++c) {
    Step(dut, clk, &env_a, rep);
    if (dut->macro_inflight_o && env_a.dmem_pending) {
      inflight_seen = true;
      break;
    }
  }
  rep->Check(inflight_seen, "I11: Pack A slow LDR macro in-flight waiting on memory");

  SendXcmd(dut, clk, XCMD_STAGE);
  WriteManifest(dut, clk, 0x5A5A0001u, 0x5A5A0001u, 0x43484D33u, 0x0Fu, 4, 4, 4, 64);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_ok_o == 1, "I11: transition manifest validated while macro in-flight");
  SendXcmd(dut, clk, XCMD_ACTIVATE);
  for (int c = 0; c < 4; ++c) {
    Step(dut, clk, &env_a, rep);
    rep->Check(dut->freeze_admission_o == 1 && dut->pack_state_o == PACK_QUIESCING &&
                   dut->decode_epoch_o == 1 &&
                   dut->active_pack_hash_o == chimera_packs::kPackAManifest.pack_hash,
               "I11: ACTIVATE holds PACK_QUIESCING & epoch=1 while macro_inflight=1 (catches BAD_ACTIVATE)");
  }
  env_a.hold_dmem_rsp = false;
  for (int c = 0; c < 60; ++c) {
    Step(dut, clk, &env_a, rep);
    if (dut->pack_state_o == PACK_ACTIVE && dut->active_pack_hash_o == 0x5A5A0001u) break;
  }
  dut->run_en_i = 0;
  rep->Check(dut->pack_state_o == PACK_ACTIVE && dut->decode_epoch_o == 2 &&
                 dut->freeze_admission_o == 0 &&
                 ReadGuestReg(dut, 6) == 0x0102030405060708ULL,
             "I11: drained slow Pack A macro cleanly before epoch incremented to 2");

  // 2c. Now program & activate Pack B (varlen_cisc_isa) cleanly on the same silicon!
  ProgramAndActivatePack(
      dut, clk, rep, chimera_packs::kPackBManifest,
      chimera_packs::kPackBCam, sizeof(chimera_packs::kPackBCam) / sizeof(chimera_packs::CamEntry),
      chimera_packs::kPackBParseProg,
      sizeof(chimera_packs::kPackBParseProg) / sizeof(uint64_t),
      chimera_packs::kPackBTemplates,
      sizeof(chimera_packs::kPackBTemplates) / sizeof(chimera_packs::TplEntry),
      chimera_packs::kPackBMicroProg,
      sizeof(chimera_packs::kPackBMicroProg) / sizeof(uint64_t),
      3, "PackB");

  // 2d. Directed Pack B 1..6B variable-length CISC corpus + CBC OFF/ON equivalence
  CycleStats stats_b;
  const StreamSnapshot snap_b_dir_on = ExecuteAndVerifyGoldenStream(
      dut, clk, rep,
      chimera_packs::kPackBDirImem, sizeof(chimera_packs::kPackBDirImem),
      chimera_packs::kPackBDirInitPc, chimera_packs::kPackBDirEndPc,
      chimera_packs::kPackBDirInitSlots,
      chimera_packs::kPackBDirInitFpSlots,
      chimera_packs::kPackBDirInitVecSlotsLo,
      chimera_packs::kPackBDirInitVecSlotsHi,
      chimera_packs::kPackBDirDmem,
      sizeof(chimera_packs::kPackBDirDmem) / sizeof(chimera_packs::MemInit),
      chimera_packs::kPackBDirCommits,
      sizeof(chimera_packs::kPackBDirCommits) / sizeof(chimera_packs::GoldenCommit),
      0x10, false, true, &stats_b, "PackB_Directed_CBC_ON");

  const StreamSnapshot snap_b_dir_off = ExecuteAndVerifyGoldenStream(
      dut, clk, rep,
      chimera_packs::kPackBDirImem, sizeof(chimera_packs::kPackBDirImem),
      chimera_packs::kPackBDirInitPc, chimera_packs::kPackBDirEndPc,
      chimera_packs::kPackBDirInitSlots,
      chimera_packs::kPackBDirInitFpSlots,
      chimera_packs::kPackBDirInitVecSlotsLo,
      chimera_packs::kPackBDirInitVecSlotsHi,
      chimera_packs::kPackBDirDmem,
      sizeof(chimera_packs::kPackBDirDmem) / sizeof(chimera_packs::MemInit),
      chimera_packs::kPackBDirCommits,
      sizeof(chimera_packs::kPackBDirCommits) / sizeof(chimera_packs::GoldenCommit),
      0x10, true, true, nullptr, "PackB_Directed_CBC_OFF");
  CheckSnapshotEqual(rep, snap_b_dir_on, snap_b_dir_off,
                     "PackB I14: CBC OFF vs ON bit-identical 1..6B directed architectural state");

  // 2e. Randomized >=260-instruction Pack B variable-length CISC corpus + CBC equivalence
  const StreamSnapshot snap_b_rand_on = ExecuteAndVerifyGoldenStream(
      dut, clk, rep,
      chimera_packs::kPackBRandImem, sizeof(chimera_packs::kPackBRandImem),
      chimera_packs::kPackBRandInitPc, chimera_packs::kPackBRandEndPc,
      chimera_packs::kPackBRandInitSlots,
      chimera_packs::kPackBRandInitFpSlots,
      chimera_packs::kPackBRandInitVecSlotsLo,
      chimera_packs::kPackBRandInitVecSlotsHi,
      chimera_packs::kPackBRandDmem,
      sizeof(chimera_packs::kPackBRandDmem) / sizeof(chimera_packs::MemInit),
      chimera_packs::kPackBRandCommits,
      sizeof(chimera_packs::kPackBRandCommits) / sizeof(chimera_packs::GoldenCommit),
      0x10, false, true, &stats_b, "PackB_Random260_CBC_ON");

  const StreamSnapshot snap_b_rand_off = ExecuteAndVerifyGoldenStream(
      dut, clk, rep,
      chimera_packs::kPackBRandImem, sizeof(chimera_packs::kPackBRandImem),
      chimera_packs::kPackBRandInitPc, chimera_packs::kPackBRandEndPc,
      chimera_packs::kPackBRandInitSlots,
      chimera_packs::kPackBRandInitFpSlots,
      chimera_packs::kPackBRandInitVecSlotsLo,
      chimera_packs::kPackBRandInitVecSlotsHi,
      chimera_packs::kPackBRandDmem,
      sizeof(chimera_packs::kPackBRandDmem) / sizeof(chimera_packs::MemInit),
      chimera_packs::kPackBRandCommits,
      sizeof(chimera_packs::kPackBRandCommits) / sizeof(chimera_packs::GoldenCommit),
      0x10, true, true, nullptr, "PackB_Random260_CBC_OFF");
  CheckSnapshotEqual(rep, snap_b_rand_on, snap_b_rand_off,
                     "PackB I14: CBC OFF vs ON bit-identical >=260-insn random corpus");

  // 2f. Pack B ModeKey decode separation (0x10=32b ZERO_EXT vs 0x11=16b MASK_MERGE vs 0x99=REJECT)
  MemoryEnv env_b;
  const uint8_t insn_add_ax_cx[2] = {0x01, 0xC1};  // ADD EAX/AX, ECX (ParseVM)
  const uint8_t insn_addm_disp8[3] = {0x03, 0x43, 0x10};  // ADD EAX, [RBX+0x10] (ParseVM, MPP)
  env_b.WriteImemBytes(0xB000ULL, insn_add_ax_cx, 2);
  env_b.WriteImemBytes(0xB002ULL, insn_addm_disp8, 3);
  env_b.WriteDmem64(0x4010ULL, 0x0000000000000022ULL);

  WriteGuestReg(dut, clk, 0, 0xAABBCCDD00000001ULL);
  WriteGuestReg(dut, clk, 1, 0x0000000000000002ULL);
  dut->mode_key_i = 0x11;  // 16-bit default ModeKey -> MASK_MERGE preserves upper 48b!
  SetPc(dut, clk, 0xB000ULL);
  const InsnRunInfo b_mk16 = RunOneInstruction(dut, clk, &env_b, rep);
  rep->Check(b_mk16.committed && ReadGuestReg(dut, 0) == 0xAABBCCDD00000003ULL,
             "PackB ModeKey=0x11 selected 16b MASK_MERGE preserving upper 48 bits");

  // Re-run SAME PC 0xB000 under ModeKey=0x10 -> MUST miss ModeKey=0x11 CBC entry & zero-extend 32b!
  WriteGuestReg(dut, clk, 0, 0xAABBCCDD00000001ULL);
  dut->mode_key_i = 0x10;
  SetPc(dut, clk, 0xB000ULL);
  const InsnRunInfo b_mk32 = RunOneInstruction(dut, clk, &env_b, rep);
  rep->Check(b_mk32.committed && !b_mk32.cbc_hit && ReadGuestReg(dut, 0) == 0x0000000000000003ULL,
             "PackB ModeKey=0x10 missed 0x11 CBC entry and selected 32b ZERO_EXT");

  // Invalid ModeKey=0x99 -> rejected!
  dut->mode_key_i = 0x99;
  SetPc(dut, clk, 0xB000ULL);
  const InsnRunInfo b_mk_bad = RunOneInstruction(dut, clk, &env_b, rep);
  rep->Check(b_mk_bad.faulted && b_mk_bad.fault_code == FAULT_PARSE_REJECT,
             "PackB unsupported ModeKey=0x99 rejected cleanly");
  dut->mode_key_i = 0x10;

  // 2g. Pack B Cold ParseVM & Cold CAM vs Warm CBC apples-to-apples benchmark + MPP hint check
  const uint8_t insn_addm_cam_6b[6] = {0x03, 0x83, 0x20, 0x01, 0x00, 0x00};  // 6B ADD EAX, [RBX+0x120] (CAM!)
  env_b.WriteImemBytes(0xB008ULL, insn_addm_cam_6b, 6);
  env_b.WriteDmem64(0x4120ULL, 0x0000000000000011ULL);
  WriteGuestReg(dut, clk, 0, 0x100ULL);
  WriteGuestReg(dut, clk, 3, 0x4000ULL);
  dut->fence_i_i = 1;
  Step(dut, clk);
  dut->fence_i_i = 0;

  SetPc(dut, clk, 0xB000ULL);
  const InsnRunInfo b_cold_pvm0 = RunOneInstruction(dut, clk, &env_b, rep);  // 2B ADD RR (ParseVM)
  const InsnRunInfo b_cold_pvm1 = RunOneInstruction(dut, clk, &env_b, rep);  // 3B ADD_MEM (ParseVM)
  SetPc(dut, clk, 0xB008ULL);
  const InsnRunInfo b_cold_cam1 = RunOneInstruction(dut, clk, &env_b, rep);  // 6B ADD_MEM (CAM)
  const uint32_t imem_before_warm_b = env_b.imem_reqs;
  SetPc(dut, clk, 0xB000ULL);
  const InsnRunInfo b_warm_cbc0 = RunOneInstruction(dut, clk, &env_b, rep);
  const InsnRunInfo b_warm_cbc1 = RunOneInstruction(dut, clk, &env_b, rep);
  SetPc(dut, clk, 0xB008ULL);
  const InsnRunInfo b_warm_cbc_cam = RunOneInstruction(dut, clk, &env_b, rep);
  rep->Check(b_cold_pvm0.committed && !b_cold_pvm0.cbc_hit && !b_cold_pvm0.used_cam &&
                 b_cold_pvm1.committed && !b_cold_pvm1.cbc_hit && !b_cold_pvm1.used_cam &&
                 b_cold_cam1.committed && !b_cold_cam1.cbc_hit && b_cold_cam1.used_cam,
             "PackB benchmark: cold ParseVM & cold CAM decodes completed");
  rep->Check(b_warm_cbc0.committed && b_warm_cbc0.cbc_hit &&
                 b_warm_cbc1.committed && b_warm_cbc1.cbc_hit &&
                 b_warm_cbc_cam.committed && b_warm_cbc_cam.cbc_hit &&
                 env_b.imem_reqs == imem_before_warm_b,
             "PackB benchmark: warm CBC hits bypassed imem & ParseVM/CAM");
  rep->Check(b_warm_cbc1.saw_mpp && b_warm_cbc1.mpp_is_store == 0 &&
                 b_warm_cbc1.mpp_base_slot == 3 && b_warm_cbc1.mpp_disp == 0x10ULL &&
                 b_warm_cbc_cam.saw_mpp && b_warm_cbc_cam.mpp_disp == 0x120ULL,
             "PackB Evolution 4 MPP hint exported accurately on REG+=[BASE+DISP] CBC hits");

  // 2h. Pack B multi-uOP REG += [BASE+DISP] fault rollback (I06)
  env_b.dmem_fault_addr[0xDEAD1010ULL] = true;
  WriteGuestReg(dut, clk, 0, 0x123456789ABCDEF0ULL);
  WriteGuestReg(dut, clk, 3, 0xDEAD1000ULL);
  const uint64_t rflags_pre = ReadGuestReg(dut, 31);
  const uint8_t aux_pre = dut->aux6_o;
  SetPc(dut, clk, 0xB002ULL);
  const InsnRunInfo addm_flt = RunOneInstruction(dut, clk, &env_b, rep);
  rep->Check(addm_flt.faulted && addm_flt.fault_code == FAULT_MEM_LOAD &&
                 ReadGuestReg(dut, 0) == 0x123456789ABCDEF0ULL &&
                 ReadGuestReg(dut, 31) == rflags_pre && dut->aux6_o == aux_pre,
             "PackB I06: faulting REG+=[BASE+DISP] left dst reg, RFLAGS, and aux6 untouched");

  // 2i. Pack B MMIO non-speculative store check (I04/I05) & store fault rollback
  const uint8_t insn_mmio_st[3] = {0x89, 0x43, 0x10};  // MOV [RBX+0x10], EAX
  env_b.WriteImemBytes(0xB020ULL, insn_mmio_st, 3);
  WriteGuestReg(dut, clk, 0, 0xABCD1234ULL);
  WriteGuestReg(dut, clk, 3, kMmioBase);
  SetPc(dut, clk, 0xB020ULL);
  const InsnRunInfo mmio_ok = RunOneInstruction(dut, clk, &env_b, rep);
  rep->Check(mmio_ok.committed && env_b.unauth_writes_observed == 0 &&
                 env_b.mmio_writes.size() == 1 &&
                 env_b.mmio_writes[0].addr == (kMmioBase + 0x10ULL) &&
                 env_b.mmio_writes[0].data == 0xABCD1234ULL &&
                 env_b.mmio_writes[0].commit_auth,
             "PackB I04/I05: MMIO store issued ONLY with commit_auth=1");

  // Faulting MMIO store + illegal CISC byte sequences (dup 0x66, bad opcode, seeded random fuzz)
  env_b.dmem_fault_addr[kMmioBase + 0x10ULL] = true;
  SetPc(dut, clk, 0xB020ULL);
  const InsnRunInfo mmio_flt = RunOneInstruction(dut, clk, &env_b, rep);
  rep->Check(mmio_flt.faulted && mmio_flt.fault_code == FAULT_MEM_STORE,
             "PackB faulting MMIO store raised FAULT_MEM_STORE cleanly");

  const uint8_t bad_dup66[3] = {0x66, 0x66, 0x90};
  const uint8_t bad_cisc_op[2] = {0xFF, 0x00};
  env_b.WriteImemBytes(0xB030ULL, bad_dup66, 3);
  env_b.WriteImemBytes(0xB034ULL, bad_cisc_op, 2);
  SetPc(dut, clk, 0xB030ULL);
  const InsnRunInfo flt_dup66 = RunOneInstruction(dut, clk, &env_b, rep);
  SetPc(dut, clk, 0xB034ULL);
  const InsnRunInfo flt_op = RunOneInstruction(dut, clk, &env_b, rep);
  rep->Check(flt_dup66.faulted && flt_dup66.fault_code == FAULT_PARSE_REJECT &&
                 flt_op.faulted && flt_op.fault_code == FAULT_PARSE_REJECT,
             "PackB illegal CISC encodings rejected with FAULT_PARSE_REJECT");

  // Seed-controlled quick randomized multi-instruction sanity check (uses --seed)
  uint8_t fuzz_prog[24];
  for (int i = 0; i < 8; ++i) {
    fuzz_prog[i * 3 + 0] = 0x83;
    fuzz_prog[i * 3 + 1] = static_cast<uint8_t>(0xC0u | (rng.Below(3u)));  // ADD R0..R2, imm8
    fuzz_prog[i * 3 + 2] = static_cast<uint8_t>(rng.Below(127u));
  }
  env_b.WriteImemBytes(0xC000ULL, fuzz_prog, sizeof(fuzz_prog));
  SetPc(dut, clk, 0xC000ULL);
  for (int i = 0; i < 8; ++i) {
    const InsnRunInfo r = RunOneInstruction(dut, clk, &env_b, rep);
    rep->Check(r.committed && !r.faulted, "PackB seeded tail instruction committed");
  }

  // 2j. Pack B v0.4 VLD.128 2-beat fault rollback check (I06_FP_VEC)
  env_b.WriteDmem64(0xBAD0ULL, 0xAAAABBBBCCCCDDDDULL);
  env_b.dmem_fault_addr[0xBAD8ULL] = true;
  WriteGuestReg(dut, clk, 3, 0xBAD0ULL);
  WriteVecReg(dut, clk, 2, 0x1357246813572468ULL, 0x9988776655443322ULL);
  const uint8_t insn_vld_b_flt[3] = {0x0F, 0x16, 0x13};  // VLD.128 V2, [R3]
  env_b.WriteImemBytes(0xB040ULL, insn_vld_b_flt, 3);
  dut->coh_inv_valid_i = 1;
  dut->coh_inv_addr_i = 0xB040ULL;
  Step(dut, clk, &env_b, rep);
  dut->coh_inv_valid_i = 0;
  dut->coh_inv_addr_i = 0;
  SetPc(dut, clk, 0xB040ULL);
  const InsnRunInfo vld_b_flt = RunOneInstruction(dut, clk, &env_b, rep);
  uint64_t b_vlo = 0, b_vhi = 0;
  ReadVecReg(dut, 2, &b_vlo, &b_vhi);
  rep->Check(vld_b_flt.faulted && vld_b_flt.fault_code == FAULT_MEM_LOAD &&
                 b_vlo == 0x1357246813572468ULL && b_vhi == 0x9988776655443322ULL,
             "PackB I06_FP_VEC: VLD.128 2nd-beat fault rolled back V2 cleanly");

  // 2k. Pack B v0.4 Continuous Int+FP+Vec stream Cold vs Warm benchmark
  uint8_t stream_b_bytes[4 * 11];
  const uint8_t b_grp[11] = {
      0x40,                    // INC EAX (1B CAM)
      0x0F, 0x18, 0xC1,        // FADD.S F0, F1 (3B CAM)
      0x0F, 0x1C, 0xD2,        // VADD.32 V2, V2 (3B CAM)
      0x0F, 0x20, 0xC1, 0x23,  // FMADD.D F0, F1, F2, F3 (4B CAM)
  };
  for (int g = 0; g < 4; ++g) {
    for (int k = 0; k < 11; ++k) stream_b_bytes[g * 11 + k] = b_grp[k];
  }
  const StreamRate b_stream_cold = MeasureContinuousStream(
      dut, clk, rep, 0xD200ULL, stream_b_bytes, sizeof(stream_b_bytes), 12, 0x10, true);
  const StreamRate b_stream_warm = MeasureContinuousStream(
      dut, clk, rep, 0xD200ULL, stream_b_bytes, sizeof(stream_b_bytes), 12, 0x10, false);
  rep->Check(b_stream_cold.ibuf_hits > 0 && b_stream_cold.fast_folds > 0 &&
                 b_stream_warm.imem_reqs == 0 && b_stream_warm.cpi < b_stream_cold.cpi,
             "PackB v0.4 continuous Int+FP+Vec stream: IBUF + FAST_DONE_FOLD + zero-bubble Warm CBC");

  rep->Check(dut->o_ibuf_hit_ctr_o > 0 && dut->o_fast_fold_ctr_o > 0 &&
                 dut->o_fp_uop_ctr_o > 0 && dut->o_vec_uop_ctr_o > 0,
             "Chimera v0.4 counters non-zero across Dual-ISA run");

  // 2l. Clean Reset + Pack B Directed verification starting from fp_aux5 == 0x00
  Reset(dut, clk);
  ProgramAndActivatePack(
      dut, clk, rep, chimera_packs::kPackBManifest,
      chimera_packs::kPackBCam, sizeof(chimera_packs::kPackBCam) / sizeof(chimera_packs::CamEntry),
      chimera_packs::kPackBParseProg,
      sizeof(chimera_packs::kPackBParseProg) / sizeof(uint64_t),
      chimera_packs::kPackBTemplates,
      sizeof(chimera_packs::kPackBTemplates) / sizeof(chimera_packs::TplEntry),
      chimera_packs::kPackBMicroProg,
      sizeof(chimera_packs::kPackBMicroProg) / sizeof(uint64_t),
      1, "PackB_CleanReset");
  rep->Check(dut->fp_aux5_o == 0, "CleanReset: fp_aux5_o starts at 0x00 before Pack B corpus");
  (void)ExecuteAndVerifyGoldenStream(
      dut, clk, rep,
      chimera_packs::kPackBDirImem, sizeof(chimera_packs::kPackBDirImem),
      chimera_packs::kPackBDirInitPc, chimera_packs::kPackBDirEndPc,
      chimera_packs::kPackBDirInitSlots,
      chimera_packs::kPackBDirInitFpSlots,
      chimera_packs::kPackBDirInitVecSlotsLo,
      chimera_packs::kPackBDirInitVecSlotsHi,
      chimera_packs::kPackBDirDmem,
      sizeof(chimera_packs::kPackBDirDmem) / sizeof(chimera_packs::MemInit),
      chimera_packs::kPackBDirCommits,
      sizeof(chimera_packs::kPackBDirCommits) / sizeof(chimera_packs::GoldenCommit),
      0x10, false, true, nullptr, "PackB_CleanReset_Directed");

  // Print detailed Cold vs Warm CBC benchmark summary for observability
  std::printf(
      "CHIMERA_DUAL_ISA_METRICS "
      "PackA_hash=0x%08x PackB_hash=0x%08x "
      "PackA_cold_pvm_1=%d PackA_warm_cbc_pvm_1=%d PackA_cold_cam_1=%d PackA_warm_cbc_cam_1=%d "
      "PackB_cold_pvm_1=%d PackB_warm_cbc_pvm_1=%d PackB_cold_cam_1=%d PackB_warm_cbc_cam_1=%d "
      "PackA_corpus(pvm=%llu@%.2f,cam=%llu@%.2f,cbc=%llu@%.2f) "
      "PackB_corpus(pvm=%llu@%.2f,cam=%llu@%.2f,cbc=%llu@%.2f) "
      "PackA_stream(cold=%.2f,c_cbc=%u,c_imem=%u,warm=%.2f,ibuf=%u,fold=%u,w_cbc=%u,w_imem=%u) "
      "PackB_stream(cold=%.2f,c_cbc=%u,c_imem=%u,warm=%.2f,ibuf=%u,fold=%u,w_cbc=%u,w_imem=%u)\n",
      chimera_packs::kPackAManifest.pack_hash, chimera_packs::kPackBManifest.pack_hash,
      a_cold_pvm.cycles, a_warm_pvm.cycles, a_cold_cam.cycles, a_warm_cam.cycles,
      b_cold_pvm1.cycles, b_warm_cbc1.cycles, b_cold_cam1.cycles, b_warm_cbc_cam.cycles,
      static_cast<unsigned long long>(stats_a.cold_pvm_cnt),
      stats_a.cold_pvm_cnt ? static_cast<double>(stats_a.cold_pvm_cycles) / stats_a.cold_pvm_cnt : 0.0,
      static_cast<unsigned long long>(stats_a.cold_cam_cnt),
      stats_a.cold_cam_cnt ? static_cast<double>(stats_a.cold_cam_cycles) / stats_a.cold_cam_cnt : 0.0,
      static_cast<unsigned long long>(stats_a.warm_cbc_cnt),
      stats_a.warm_cbc_cnt ? static_cast<double>(stats_a.warm_cbc_cycles) / stats_a.warm_cbc_cnt : 0.0,
      static_cast<unsigned long long>(stats_b.cold_pvm_cnt),
      stats_b.cold_pvm_cnt ? static_cast<double>(stats_b.cold_pvm_cycles) / stats_b.cold_pvm_cnt : 0.0,
      static_cast<unsigned long long>(stats_b.cold_cam_cnt),
      stats_b.cold_cam_cnt ? static_cast<double>(stats_b.cold_cam_cycles) / stats_b.cold_cam_cnt : 0.0,
      static_cast<unsigned long long>(stats_b.warm_cbc_cnt),
      stats_b.warm_cbc_cnt ? static_cast<double>(stats_b.warm_cbc_cycles) / stats_b.warm_cbc_cnt : 0.0,
      a_stream_cold.cpi, a_stream_cold.cbc_hits, a_stream_cold.imem_reqs,
      a_stream_warm.cpi, a_stream_cold.ibuf_hits, a_stream_cold.fast_folds,
      a_stream_warm.cbc_hits, a_stream_warm.imem_reqs,
      b_stream_cold.cpi, b_stream_cold.cbc_hits, b_stream_cold.imem_reqs,
      b_stream_warm.cpi, b_stream_cold.ibuf_hits, b_stream_cold.fast_folds,
      b_stream_warm.cbc_hits, b_stream_warm.imem_reqs);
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
  Vmosaic_chimera_top dut;

  RunDualIsaSuite(&dut, &clk, &reporter, options.seed);

  const uint64_t cycles = clk.cycle();
  if (reporter.failures() != 0) {
    return reporter.Finish("FAIL",
                           "checks=" + std::to_string(reporter.checks()) +
                               " cycles=" + std::to_string(cycles));
  }
  return reporter.Finish("PASS",
                         "checks=" + std::to_string(reporter.checks()) +
                             " cycles=" + std::to_string(cycles));
}
