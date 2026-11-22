// ============================================================================
// tb_chimera_core.cpp -- Unit verification for Project Chimera v0.3 L1
// Generic Programmable Frontend (`mosaic_chimera_top` and all 4 submodules).
//
// Exercises:
//   1. Transactional pack lifecycle (EMPTY->STAGED->VALIDATED->ACTIVE->
//      QUIESCING->RETIRED) and R16 manifest validation failure preservation
//   2. Evolution 1 Hybrid CAM fast path (prio 0, unaligned 16B fetch, mode_key)
//      + Evolution 3 aux6 flags & generic UOP_BIT_PERMUTE_PACK + ALU/mask ops
//   3. CBC symbolic cache hit, Evolution 4 MPP hint export, I10 live exec
//      permission enforcement, I13/I15 physical-page invalidation & overlap
//   4. Bounded ParseVM fallback (PEEK..ACCEPT) & I16 MAX_STEPS watchdog
//   5. Evolution 2 AtomicMacro Delta Log commit/rollback, UOP_BRANCH_COND
//      (micro vs macro), buffered UOP_STORE (I04/I05), fault rollback (I06)
//   6. Live pack switch quiesce/drain/ack barrier (I11)
//
// Proves all 7 negative-control mutants FAIL non-zero:
//   - MOSAIC_CHIMERA_MUTANT_NO_STEP_CAP
//   - MOSAIC_CHIMERA_MUTANT_IGNORE_MODE
//   - MOSAIC_CHIMERA_MUTANT_CBC_SKIP_PERM
//   - MOSAIC_CHIMERA_MUTANT_CBC_STALE_PAGE
//   - MOSAIC_CHIMERA_MUTANT_PARTIAL_COMMIT
//   - MOSAIC_CHIMERA_MUTANT_SPEC_MMIO
//   - MOSAIC_CHIMERA_MUTANT_BAD_ACTIVATE
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <map>
#include <string>

#include "Vmosaic_chimera_top.h"
#include "sim_common.h"

namespace {

// IDL constants matching spec/chimera_idl.json
constexpr uint32_t kManifestMagic = 0x43484D33u;
constexpr uint32_t kHwCapsDefault = 0x0000000Fu;

enum PackState : uint8_t {
  PACK_EMPTY     = 0,
  PACK_STAGED    = 1,
  PACK_VALIDATED = 2,
  PACK_ACTIVE    = 3,
  PACK_QUIESCING = 4,
  PACK_RETIRED   = 5,
};

enum CfgOp : uint8_t {
  CFG_CAM        = 0,
  CFG_PARSE_PROG = 1,
  CFG_MICRO_PROG = 2,
  CFG_MANIFEST   = 3,
};

enum XcmdOp : uint8_t {
  XCMD_QUERY      = 0,
  XCMD_STAGE      = 1,
  XCMD_VALIDATE   = 2,
  XCMD_ACTIVATE   = 3,
  XCMD_ENTER      = 4,
  XCMD_LEAVE      = 5,
  XCMD_INVALIDATE = 6,
};

enum PvmOp : uint8_t {
  PVM_PEEK       = 0,
  PVM_CONSUME    = 1,
  PVM_EXTRACT    = 2,
  PVM_SIGN_EXT   = 3,
  PVM_TEST_MASK  = 4,
  PVM_BRANCH_FWD = 5,
  PVM_SET_FIELD  = 6,
  PVM_SET_LEN    = 7,
  PVM_ACCEPT     = 8,
  PVM_REJECT     = 9,
};

enum UopOp : uint8_t {
  UOP_NOP              = 0,
  UOP_ADD              = 1,
  UOP_SUB              = 2,
  UOP_AND              = 3,
  UOP_OR               = 4,
  UOP_XOR              = 5,
  UOP_SHL              = 6,
  UOP_SHR              = 7,
  UOP_SAR              = 8,
  UOP_MUL              = 9,
  UOP_CMP              = 10,
  UOP_BIT_PERMUTE_PACK = 11,
  UOP_MASK_MERGE       = 12,
  UOP_ZERO_EXT         = 13,
  UOP_SIGN_EXT         = 14,
  UOP_LOAD             = 15,
  UOP_STORE            = 16,
  UOP_BRANCH_COND      = 17,
  UOP_TRAP             = 18,
  UOP_ASSIST           = 19,
  UOP_EXPANSION_DONE   = 20,
};

enum RegMux : uint8_t {
  REG_GUEST_SLOT   = 0,
  REG_TEMP_SSA     = 1,
  REG_PARSED_FIELD = 2,
  REG_IMM          = 3,
  REG_AUX6         = 4,
  REG_NEXT_PC      = 5,
};

enum FaultCode : uint8_t {
  FAULT_NONE                 = 0,
  FAULT_PARSE_REJECT         = 1,
  FAULT_PARSE_STEP_LIMIT     = 2,
  FAULT_PARSE_TRUNCATED      = 3,
  FAULT_PARSE_UNDEF          = 4,
  FAULT_EXEC_PERM            = 5,
  FAULT_IMEM_FETCH           = 6,
  FAULT_MICRO_UNDEF_TPL      = 7,
  FAULT_MICRO_STEP_LIMIT     = 8,
  FAULT_MICRO_DELTA_OVF      = 9,
  FAULT_MICRO_TRAP           = 10,
  FAULT_MEM_LOAD             = 11,
  FAULT_MEM_STORE            = 12,
  FAULT_CTRL_BAD_HASH        = 13,
  FAULT_CTRL_CAPS_MISMATCH   = 14,
  FAULT_CTRL_BUDGET_EXCEEDED = 15,
  FAULT_CTRL_BAD_STATE       = 16,
};

inline uint16_t PackCamDesc(uint8_t offset, uint8_t width, bool sign_ext,
                            uint8_t slot_target) {
  const uint16_t off_lo  = static_cast<uint16_t>(offset & 0x3Fu);
  const uint16_t off_hi  = static_cast<uint16_t>((offset >> 6) & 0x1u);
  const uint16_t wid_lo  = static_cast<uint16_t>(width & 0x1Fu);
  const uint16_t wid_hi  = static_cast<uint16_t>((width >> 5) & 0x1u);
  const uint16_t sext_b  = sign_ext ? 1u : 0u;
  const uint16_t tgt_b   = static_cast<uint16_t>(slot_target & 0x3u);
  return static_cast<uint16_t>(off_lo | (wid_lo << 6) | (sext_b << 11) |
                               (tgt_b << 12) | (wid_hi << 14) | (off_hi << 15));
}

inline uint64_t PackCamCtrl(bool valid, uint8_t mode_val, uint8_t mode_mask,
                            uint8_t insn_len, uint8_t tpl_id,
                            bool imm_valid = false, uint8_t imm_slot = 3) {
  return (valid ? 1ULL : 0ULL) |
         (static_cast<uint64_t>(mode_val) << 1) |
         (static_cast<uint64_t>(mode_mask) << 9) |
         (static_cast<uint64_t>(insn_len & 0x1Fu) << 17) |
         (static_cast<uint64_t>(tpl_id & 0x3Fu) << 22) |
         ((imm_valid ? 1ULL : 0ULL) << 28) |
         (static_cast<uint64_t>(imm_slot & 0x3u) << 29);
}

inline uint64_t PackPvmInsn(uint8_t op, uint8_t dst, uint8_t src, uint8_t off,
                            uint8_t width, uint8_t cond_mode, uint8_t aux8,
                            uint32_t imm32) {
  return static_cast<uint64_t>(op & 0xFu) |
         (static_cast<uint64_t>(dst & 0x3u) << 4) |
         (static_cast<uint64_t>(src & 0x3u) << 6) |
         (static_cast<uint64_t>(off & 0x3Fu) << 8) |
         (static_cast<uint64_t>(width & 0x3Fu) << 14) |
         (static_cast<uint64_t>(cond_mode & 0xFu) << 20) |
         (static_cast<uint64_t>(aux8) << 24) |
         (static_cast<uint64_t>(imm32) << 32);
}

inline uint64_t PackUop(uint8_t op, uint8_t dst_type, uint8_t dst_idx,
                        uint8_t s1_type, uint8_t s1_idx, uint8_t s2_type,
                        uint8_t s2_idx, uint8_t op_size, bool update_aux,
                        uint32_t imm32) {
  return static_cast<uint64_t>(op & 0x1Fu) |
         (static_cast<uint64_t>(dst_type & 0x7u) << 5) |
         (static_cast<uint64_t>(dst_idx & 0x1Fu) << 8) |
         (static_cast<uint64_t>(s1_type & 0x7u) << 13) |
         (static_cast<uint64_t>(s1_idx & 0x1Fu) << 16) |
         (static_cast<uint64_t>(s2_type & 0x7u) << 21) |
         (static_cast<uint64_t>(s2_idx & 0x1Fu) << 24) |
         (static_cast<uint64_t>(op_size & 0x3u) << 29) |
         ((update_aux ? 1ULL : 0ULL) << 31) |
         (static_cast<uint64_t>(imm32) << 32);
}

inline uint64_t PackTplDesc(bool valid, uint8_t start_pc,
                            bool mpp_valid = false, bool mpp_is_store = false,
                            uint8_t mpp_size = 3, bool mpp_base_is_fld = false,
                            uint8_t mpp_base_sel = 0, bool mpp_disp_is_fld = false,
                            uint8_t mpp_disp_fld_sel = 0, int32_t mpp_disp_imm = 0) {
  return (valid ? 1ULL : 0ULL) |
         (static_cast<uint64_t>(start_pc) << 1) |
         ((mpp_valid ? 1ULL : 0ULL) << 9) |
         ((mpp_is_store ? 1ULL : 0ULL) << 10) |
         (static_cast<uint64_t>(mpp_size & 0x3u) << 11) |
         ((mpp_base_is_fld ? 1ULL : 0ULL) << 13) |
         (static_cast<uint64_t>(mpp_base_sel & 0x1Fu) << 14) |
         ((mpp_disp_is_fld ? 1ULL : 0ULL) << 19) |
         (static_cast<uint64_t>(mpp_disp_fld_sel & 0x3u) << 20) |
         (static_cast<uint64_t>(static_cast<uint32_t>(mpp_disp_imm)) << 32);
}

inline uint32_t PackAuxPermuteLut(uint8_t p_af, uint8_t p_pf, uint8_t p_sf,
                                  uint8_t p_zf, uint8_t p_of, uint8_t p_cf,
                                  bool hi_half = false) {
  return (static_cast<uint32_t>(p_af & 0x1Fu)) |
         (static_cast<uint32_t>(p_pf & 0x1Fu) << 5) |
         (static_cast<uint32_t>(p_sf & 0x1Fu) << 10) |
         (static_cast<uint32_t>(p_zf & 0x1Fu) << 15) |
         (static_cast<uint32_t>(p_of & 0x1Fu) << 20) |
         (static_cast<uint32_t>(p_cf & 0x1Fu) << 25) |
         ((hi_half ? 1u : 0u) << 30);
}

struct MemoryEnv {
  std::map<uint64_t, uint8_t> imem;
  std::map<uint64_t, uint64_t> imem_fault_qword;
  std::map<uint64_t, uint8_t> dmem;
  std::map<uint64_t, bool> dmem_fault_addr;

  bool imem_pending = false;
  uint64_t imem_pend_addr = 0;
  int imem_wait = 0;

  bool dmem_pending = false;
  bool dmem_pend_we = false;
  uint64_t dmem_pend_addr = 0;
  uint64_t dmem_pend_wdata = 0;
  uint8_t dmem_pend_size = 0;
  int dmem_wait = 0;
  bool hold_dmem_rsp = false;

  uint32_t imem_reqs = 0;
  uint32_t dmem_writes_observed = 0;
  uint32_t unauth_writes_observed = 0;

  void WriteImemBytes(uint64_t addr, const void* data, size_t len) {
    const uint8_t* p = static_cast<const uint8_t*>(data);
    for (size_t i = 0; i < len; ++i) {
      imem[addr + i] = p[i];
    }
  }

  void WriteDmem64(uint64_t addr, uint64_t val) {
    for (int b = 0; b < 8; ++b) {
      dmem[addr + static_cast<uint64_t>(b)] = static_cast<uint8_t>((val >> (8 * b)) & 0xFFu);
    }
  }

  uint64_t ReadDmem64(uint64_t addr) const {
    uint64_t v = 0;
    for (int b = 0; b < 8; ++b) {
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

  void DriveBeforeEval(Vmosaic_chimera_top* dut) {
    dut->imem_req_ready_i = 1;
    if (imem_pending && imem_wait == 0) {
      dut->imem_rsp_valid_i = 1;
      bool f = imem_fault_qword.count(imem_pend_addr & ~7ULL) != 0;
      dut->imem_rsp_fault_i = f ? 1 : 0;
      dut->imem_rsp_rdata_i = f ? 0ULL : ReadImemQword(imem_pend_addr & ~7ULL);
    } else {
      dut->imem_rsp_valid_i = 0;
      dut->imem_rsp_fault_i = 0;
      dut->imem_rsp_rdata_i = 0;
    }

    dut->dmem_req_ready_i = 1;
    if (dmem_pending && dmem_wait == 0 && !hold_dmem_rsp) {
      dut->dmem_rsp_valid_i = 1;
      bool f = dmem_fault_addr.count(dmem_pend_addr) != 0 && dmem_fault_addr[dmem_pend_addr];
      dut->dmem_rsp_fault_i = f ? 1 : 0;
      dut->dmem_rsp_rdata_i = f ? 0ULL : ReadDmem64(dmem_pend_addr);
    } else {
      dut->dmem_rsp_valid_i = 0;
      dut->dmem_rsp_fault_i = 0;
      dut->dmem_rsp_rdata_i = 0;
    }
  }

  void UpdateOnEdge(Vmosaic_chimera_top* dut, mosaic::Reporter* rep) {
    // Check I04/I05 invariant on every clock edge!
    if (dut->dmem_req_valid_o && dut->dmem_req_we_o) {
      ++dmem_writes_observed;
      if (!dut->dmem_req_commit_auth_o) {
        ++unauth_writes_observed;
        rep->Check(false, "I04/I05: un-authorized speculative store/MMIO emitted!");
      }
    }

    if (dut->imem_rsp_valid_i && dut->imem_rsp_ready_o) {
      imem_pending = false;
    } else if (imem_pending && imem_wait > 0) {
      --imem_wait;
    }

    if (dut->imem_req_valid_o && dut->imem_req_ready_i) {
      ++imem_reqs;
      imem_pending = true;
      imem_pend_addr = dut->imem_req_addr_o;
      imem_wait = 0;
    }

    if (dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o) {
      if (dmem_pend_we) {
        bool f = dmem_fault_addr.count(dmem_pend_addr) != 0 && dmem_fault_addr[dmem_pend_addr];
        if (!f) {
          const int bytes = 1 << (dmem_pend_size & 0x3u);
          for (int b = 0; b < bytes; ++b) {
            dmem[dmem_pend_addr + static_cast<uint64_t>(b)] =
                static_cast<uint8_t>((dmem_pend_wdata >> (8 * b)) & 0xFFu);
          }
        }
      }
      dmem_pending = false;
    } else if (dmem_pending && dmem_wait > 0 && !hold_dmem_rsp) {
      --dmem_wait;
    }

    if (dut->dmem_req_valid_o && dut->dmem_req_ready_i) {
      dmem_pending = true;
      dmem_pend_we = (dut->dmem_req_we_o != 0);
      dmem_pend_addr = dut->dmem_req_addr_o;
      dmem_pend_wdata = dut->dmem_req_wdata_o;
      dmem_pend_size = dut->dmem_req_size_o;
      dmem_wait = 0;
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
             uint8_t op, uint16_t idx, uint8_t subword, uint64_t data) {
  dut->cfg_valid_i = 1;
  dut->cfg_op_i = op;
  dut->cfg_idx_i = idx;
  dut->cfg_subword_i = subword;
  dut->cfg_data_i = data;
  Step(dut, clk);
  dut->cfg_valid_i = 0;
}

void SendXcmd(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
              uint8_t op, uint64_t arg = 0) {
  dut->xcmd_valid_i = 1;
  dut->xcmd_op_i = op;
  dut->xcmd_arg_i = arg;
  Step(dut, clk);
  dut->xcmd_valid_i = 0;
}

void WriteCamEntry(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
                   uint8_t idx, uint64_t mask, uint64_t pattern,
                   uint64_t ctrl, uint64_t descs, uint64_t imm_val) {
  const uint16_t cidx = static_cast<uint16_t>(idx) << 5;
  SendCfg(dut, clk, CFG_CAM, cidx, 0, mask);
  SendCfg(dut, clk, CFG_CAM, cidx, 1, pattern);
  SendCfg(dut, clk, CFG_CAM, cidx, 2, ctrl);
  SendCfg(dut, clk, CFG_CAM, cidx, 3, descs);
  SendCfg(dut, clk, CFG_CAM, cidx, 4, imm_val);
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

void SetPc(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk, uint64_t pc) {
  dut->pc_set_valid_i = 1;
  dut->pc_set_val_i = pc;
  dut->phys_page_i = (pc >> 12) & ((1ULL << 44) - 1);
  Step(dut, clk);
  dut->pc_set_valid_i = 0;
}

bool RunOneInstruction(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
                       MemoryEnv* env, mosaic::Reporter* rep,
                       int max_cycles, bool* out_commit, bool* out_fault,
                       uint8_t* out_fault_code, bool* out_saw_mpp = nullptr) {
  *out_commit = false;
  *out_fault = false;
  *out_fault_code = 0;
  if (out_saw_mpp) *out_saw_mpp = false;

  dut->run_en_i = 1;
  for (int c = 0; c < max_cycles; ++c) {
    if (out_saw_mpp && dut->mpp_hint_valid_o) {
      *out_saw_mpp = true;
    }
    Step(dut, clk, env, rep);
    if (out_saw_mpp && dut->mpp_hint_valid_o) {
      *out_saw_mpp = true;
    }
    if (dut->commit_valid_o) {
      *out_commit = true;
      dut->run_en_i = 0;
      return true;
    }
    if (dut->fault_valid_o) {
      *out_fault = true;
      *out_fault_code = dut->fault_code_o;
      dut->run_en_i = 0;
      return true;
    }
  }
  dut->run_en_i = 0;
  return false;
}

void RunChimeraSuite(Vmosaic_chimera_top* dut, mosaic::ClockDriver* clk,
                     mosaic::Reporter* rep) {
  MemoryEnv env;
  Reset(dut, clk);

  // =========================================================================
  // Phase 1: Pack lifecycle & R16 manifest validation failure checks
  // =========================================================================
  rep->Check(dut->pack_state_o == PACK_EMPTY && dut->active_pack_hash_o == 0 &&
                 dut->decode_epoch_o == 0 && dut->chimera_entered_o == 0,
             "phase1: reset starts in PACK_EMPTY with zero epoch/hash");

  SendXcmd(dut, clk, XCMD_QUERY);
  rep->Check(dut->xcmd_ok_o == 1 && dut->pack_state_o == PACK_EMPTY,
             "phase1: XCMD_QUERY succeeds in PACK_EMPTY");

  // Bad hash rejection
  SendXcmd(dut, clk, XCMD_STAGE);
  rep->Check(dut->pack_state_o == PACK_STAGED, "phase1: XCMD_STAGE -> PACK_STAGED");
  WriteManifest(dut, clk, 0x11112222u, 0x99998888u, kManifestMagic, 0x0Fu, 4, 8, 16, 128);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_reject_o == 1 && dut->xcmd_fault_code_o == FAULT_CTRL_BAD_HASH &&
                 dut->pack_state_o == PACK_EMPTY,
             "phase1: R16 bad_hash rejected cleanly");

  // Caps mismatch rejection
  SendXcmd(dut, clk, XCMD_STAGE);
  WriteManifest(dut, clk, 0xA11CE001u, 0xA11CE001u, kManifestMagic, 0x80000001u, 4, 8, 16, 128);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_reject_o == 1 && dut->xcmd_fault_code_o == FAULT_CTRL_CAPS_MISMATCH,
             "phase1: R16 caps_mismatch rejected cleanly");

  // Budget exceeded rejection
  SendXcmd(dut, clk, XCMD_STAGE);
  WriteManifest(dut, clk, 0xA11CE001u, 0xA11CE001u, kManifestMagic, 0x0Fu, 33, 8, 16, 128);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_reject_o == 1 && dut->xcmd_fault_code_o == FAULT_CTRL_BUDGET_EXCEEDED,
             "phase1: R16 budget_exceeded rejected cleanly");

  // =========================================================================
  // Stage and program Pack A (completely generic byte encodings!)
  // =========================================================================
  SendXcmd(dut, clk, XCMD_STAGE);

  // Template 1 (uPC 0..2): 8-bit ADD with aux6 + BIT_PERMUTE_PACK into slot 31
  //   slot[field0] = (slot[field1] + slot[field2]) & 0xFF; aux6 updated;
  //   slot[31] = BIT_PERMUTE_PACK(slot[31], aux6) with AF@4,PF@2,SF@7,ZF@6,OF@11,CF@0
  // Note: field0=dst_slot (use temp/fixed or indirect? Wait: operand idx is encoded in uOP!).
  // For generic MVP, template 1 operates on slot[3] = slot[1] + slot[2] (or uses parsed imm field0!)
  // Let's also use field0/field1 from ParseVM in other templates!
  const uint32_t kLutFlags = PackAuxPermuteLut(4, 2, 7, 6, 11, 0, false);
  SendCfg(dut, clk, CFG_MICRO_PROG, 512 + 1, 0, PackTplDesc(true, 0));
  SendCfg(dut, clk, CFG_MICRO_PROG, 0, 0,
          PackUop(UOP_ADD, REG_GUEST_SLOT, 3, REG_GUEST_SLOT, 1, REG_GUEST_SLOT, 2, 0, true, 0));
  SendCfg(dut, clk, CFG_MICRO_PROG, 1, 0,
          PackUop(UOP_BIT_PERMUTE_PACK, REG_GUEST_SLOT, 31, REG_GUEST_SLOT, 31,
                  REG_IMM, 0, 3, false, kLutFlags));
  SendCfg(dut, clk, CFG_MICRO_PROG, 2, 0,
          PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));

  // Template 2 (uPC 10..11): Mode-2 distinct op: slot[3] = slot[1] ^ field0
  SendCfg(dut, clk, CFG_MICRO_PROG, 512 + 2, 0, PackTplDesc(true, 10));
  SendCfg(dut, clk, CFG_MICRO_PROG, 10, 0,
          PackUop(UOP_XOR, REG_GUEST_SLOT, 3, REG_GUEST_SLOT, 1, REG_PARSED_FIELD, 0, 3, true, 0));
  SendCfg(dut, clk, CFG_MICRO_PROG, 11, 0,
          PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));

  // Template 3 (uPC 20..22): Load with Evolution 4 MPP hint:
  //   slot[5] = MEM64[slot[4] + field0]; MPP hint: load 8B, base_slot=4, disp=field0
  SendCfg(dut, clk, CFG_MICRO_PROG, 512 + 3, 0,
          PackTplDesc(true, 20, true, false, 3, false, 4, true, 0, 0));
  SendCfg(dut, clk, CFG_MICRO_PROG, 20, 0,
          PackUop(UOP_LOAD, REG_GUEST_SLOT, 5, REG_GUEST_SLOT, 4, REG_PARSED_FIELD, 0, 3, false, 0));
  SendCfg(dut, clk, CFG_MICRO_PROG, 21, 0,
          PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));

  // Template 4 (uPC 30..31): Variable-length ParseVM target:
  //   slot[11] = field0 + 0x100
  SendCfg(dut, clk, CFG_MICRO_PROG, 512 + 4, 0, PackTplDesc(true, 30));
  SendCfg(dut, clk, CFG_MICRO_PROG, 30, 0,
          PackUop(UOP_ADD, REG_GUEST_SLOT, 11, REG_PARSED_FIELD, 0, REG_IMM, 1, 3, false, 0x100));
  SendCfg(dut, clk, CFG_MICRO_PROG, 31, 0,
          PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));

  // Template 5 (uPC 40..45): AtomicMacro commit + buffered store + macro branch
  //   slot[6] = 0x1111, slot[7] = 0x2222, STORE [0x5000] = 0xDEADC0DE,
  //   BRANCH_COND(AL) -> pc + 0x200, EXPANSION_DONE
  SendCfg(dut, clk, CFG_MICRO_PROG, 512 + 5, 0, PackTplDesc(true, 40));
  SendCfg(dut, clk, CFG_MICRO_PROG, 40, 0,
          PackUop(UOP_ZERO_EXT, REG_GUEST_SLOT, 6, REG_IMM, 0, 0, 0, 3, false, 0x1111));
  SendCfg(dut, clk, CFG_MICRO_PROG, 41, 0,
          PackUop(UOP_ZERO_EXT, REG_GUEST_SLOT, 7, REG_IMM, 0, 0, 0, 3, false, 0x2222));
  SendCfg(dut, clk, CFG_MICRO_PROG, 42, 0,
          PackUop(UOP_ZERO_EXT, REG_TEMP_SSA, 1, REG_IMM, 0, 0, 0, 3, false, 0xDEADC0DEu));
  SendCfg(dut, clk, CFG_MICRO_PROG, 43, 0,
          PackUop(UOP_STORE, 0, 0, REG_TEMP_SSA, 0, REG_TEMP_SSA, 1, 2, false, 0x5000));
  SendCfg(dut, clk, CFG_MICRO_PROG, 44, 0,
          PackUop(UOP_BRANCH_COND, REG_NEXT_PC, 0, 0, 0, REG_IMM, 0, 3, false, 0x200));
  SendCfg(dut, clk, CFG_MICRO_PROG, 45, 0,
          PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));

  // Template 6 (uPC 50..54): Fault rollback trap macro (tests PARTIAL_COMMIT & SPEC_MMIO)
  //   slot[8] += 1, slot[9] += 1, STORE [0x6000] = 0xBAD0BAD0, TRAP
  SendCfg(dut, clk, CFG_MICRO_PROG, 512 + 6, 0, PackTplDesc(true, 50));
  SendCfg(dut, clk, CFG_MICRO_PROG, 50, 0,
          PackUop(UOP_ADD, REG_GUEST_SLOT, 8, REG_GUEST_SLOT, 8, REG_IMM, 0, 3, false, 1));
  SendCfg(dut, clk, CFG_MICRO_PROG, 51, 0,
          PackUop(UOP_ADD, REG_GUEST_SLOT, 9, REG_GUEST_SLOT, 9, REG_IMM, 0, 3, false, 1));
  SendCfg(dut, clk, CFG_MICRO_PROG, 52, 0,
          PackUop(UOP_ZERO_EXT, REG_TEMP_SSA, 2, REG_IMM, 0, 0, 0, 3, false, 0xBAD0BAD0u));
  SendCfg(dut, clk, CFG_MICRO_PROG, 53, 0,
          PackUop(UOP_STORE, 0, 0, REG_TEMP_SSA, 0, REG_TEMP_SSA, 2, 2, false, 0x6000));
  SendCfg(dut, clk, CFG_MICRO_PROG, 54, 0,
          PackUop(UOP_TRAP, 0, 0, 0, 0, 0, 0, 3, false, 0x2A));

  // Template 7 (uPC 60..62): Store-fault rollback test (slot[10] = 0x7777, STORE [0xDEAD0000], DONE)
  SendCfg(dut, clk, CFG_MICRO_PROG, 512 + 7, 0, PackTplDesc(true, 60));
  SendCfg(dut, clk, CFG_MICRO_PROG, 60, 0,
          PackUop(UOP_ZERO_EXT, REG_GUEST_SLOT, 10, REG_IMM, 0, 0, 0, 3, false, 0x7777));
  SendCfg(dut, clk, CFG_MICRO_PROG, 61, 0,
          PackUop(UOP_ZERO_EXT, REG_TEMP_SSA, 3, REG_IMM, 0, 0, 0, 3, false, 0xDEAD0000u));
  SendCfg(dut, clk, CFG_MICRO_PROG, 62, 0,
          PackUop(UOP_STORE, 0, 0, REG_TEMP_SSA, 3, REG_IMM, 0, 2, false, 0));
  SendCfg(dut, clk, CFG_MICRO_PROG, 63, 0,
          PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));

  // Template 8 (uPC 70..75): Micro-branch + MASK_MERGE + SIGN_EXT + SAR/SHL/SHR/MUL test
  //   t0 = 0x12345678, mask_merge byte0 of slot[12] with 0xAA, ubranch skip trap
  SendCfg(dut, clk, CFG_MICRO_PROG, 512 + 8, 0, PackTplDesc(true, 70));
  SendCfg(dut, clk, CFG_MICRO_PROG, 70, 0,
          PackUop(UOP_CMP, 0, 0, REG_IMM, 0, REG_IMM, 0, 0, true, 5)); // 5 - 5 -> Z=1
  SendCfg(dut, clk, CFG_MICRO_PROG, 71, 0,
          PackUop(UOP_BRANCH_COND, REG_IMM, 1, 0, 0, 0, 0, 3, false, 73)); // micro-branch EQ -> 73
  SendCfg(dut, clk, CFG_MICRO_PROG, 72, 0,
          PackUop(UOP_TRAP, 0, 0, 0, 0, 0, 0, 3, false, 0x99)); // skipped!
  SendCfg(dut, clk, CFG_MICRO_PROG, 73, 0,
          PackUop(UOP_ZERO_EXT, REG_TEMP_SSA, 0, REG_IMM, 0, 0, 0, 0, false, 0xAA));
  SendCfg(dut, clk, CFG_MICRO_PROG, 74, 0,
          PackUop(UOP_MASK_MERGE, REG_GUEST_SLOT, 12, REG_GUEST_SLOT, 12,
                  REG_TEMP_SSA, 0, 0, false, 0));
  SendCfg(dut, clk, CFG_MICRO_PROG, 75, 0,
          PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));

  // Template 9 (uPC 80..81): Slow LOAD for I11 quiesce/drain test
  SendCfg(dut, clk, CFG_MICRO_PROG, 512 + 9, 0, PackTplDesc(true, 80));
  SendCfg(dut, clk, CFG_MICRO_PROG, 80, 0,
          PackUop(UOP_LOAD, REG_GUEST_SLOT, 13, REG_TEMP_SSA, 0, REG_IMM, 0, 3, false, 0x7000));
  SendCfg(dut, clk, CFG_MICRO_PROG, 81, 0,
          PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));

  // CAM Entries (lowest index wins!):
  // Entry 0: byte0=0x11, mode=0x01, len=4, tpl=1
  WriteCamEntry(dut, clk, 0, 0x000000FFULL, 0x00000011ULL,
                PackCamCtrl(true, 0x01, 0xFF, 4, 1), 0, 0);
  // Entry 1: byte0=0x11, mode=0x02, len=4, tpl=2, extract bytes[3:2] -> field0
  WriteCamEntry(dut, clk, 1, 0x000000FFULL, 0x00000011ULL,
                PackCamCtrl(true, 0x02, 0xFF, 4, 2),
                PackCamDesc(16, 16, false, 0), 0);
  // Entry 2: overlapping wildcard with Entry 0 (same byte0=0x11, mode=0x01) -> MUST lose to prio 0!
  WriteCamEntry(dut, clk, 2, 0x000000FFULL, 0x00000011ULL,
                PackCamCtrl(true, 0x01, 0xFF, 4, 6), 0, 0);
  // Entry 3: byte0=0x22, mode=0x01, len=4, tpl=3, extract signed imm16@[31:16] -> field0
  WriteCamEntry(dut, clk, 3, 0x000000FFULL, 0x00000022ULL,
                PackCamCtrl(true, 0x01, 0xFF, 4, 3),
                PackCamDesc(16, 16, true, 0), 0);
  // Entry 4..7: byte0=0x55/0x66/0x77/0x88/0x99 -> tpl 5/6/7/8/9
  WriteCamEntry(dut, clk, 4, 0x000000FFULL, 0x00000055ULL,
                PackCamCtrl(true, 0x01, 0xFF, 4, 5), 0, 0);
  WriteCamEntry(dut, clk, 5, 0x000000FFULL, 0x00000066ULL,
                PackCamCtrl(true, 0x01, 0xFF, 4, 6), 0, 0);
  WriteCamEntry(dut, clk, 6, 0x000000FFULL, 0x00000077ULL,
                PackCamCtrl(true, 0x01, 0xFF, 4, 7), 0, 0);
  WriteCamEntry(dut, clk, 7, 0x000000FFULL, 0x00000088ULL,
                PackCamCtrl(true, 0x01, 0xFF, 4, 8), 0, 0);
  WriteCamEntry(dut, clk, 8, 0x000000FFULL, 0x00000099ULL,
                PackCamCtrl(true, 0x01, 0xFF, 4, 9), 0, 0);

  // ParseVM Fallback Program (uPC 0..16):
  //   0: PEEK 1 byte at ptr -> acc0
  //   1: TEST_MASK (acc0[15:0] & 0xFF) == 0xAA (multi-byte 6B insn!) -> pred
  //   2: BRANCH_FWD if pred -> pc 8
  //   3: TEST_MASK (acc0[15:0] & 0xFF) == 0xFF (infinite loop trigger!) -> pred
  //   4: BRANCH_FWD if pred -> pc 15
  //   5: REJECT (fault 1)
  //   8: TEST_MASK mode_key & 0xFF == 0x01 (catches IGNORE_MODE on ParseVM too!)
  //   9: BRANCH_FWD if !pred -> pc 5
  //  10: CONSUME 2 bytes (prefix + opcode)
  //  11: PEEK 2 bytes at ptr -> acc1
  //  12: SIGN_EXT 16b acc1 -> acc1
  //  13: SET_FIELD field0 = acc1
  //  14: SET_LEN 6 -> ACCEPT tpl 4
  //  15: BRANCH_FWD always delta=0 (self-loop caught ONLY by MAX_STEPS=128!)
  SendCfg(dut, clk, CFG_PARSE_PROG, 0, 0, PackPvmInsn(PVM_PEEK, 0, 0, 0, 1, 0, 0, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 1, 0, PackPvmInsn(PVM_TEST_MASK, 0, 0, 0, 0, 1, 0, 0x00AA00FFu));
  SendCfg(dut, clk, CFG_PARSE_PROG, 2, 0, PackPvmInsn(PVM_BRANCH_FWD, 0, 0, 0, 0, 1 | 8, 8, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 3, 0, PackPvmInsn(PVM_TEST_MASK, 0, 0, 0, 0, 1, 0, 0x00FF00FFu));
  SendCfg(dut, clk, CFG_PARSE_PROG, 4, 0, PackPvmInsn(PVM_BRANCH_FWD, 0, 0, 0, 0, 1 | 8, 15, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 5, 0, PackPvmInsn(PVM_REJECT, 0, 0, 0, 0, 0, FAULT_PARSE_REJECT, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 8, 0, PackPvmInsn(PVM_TEST_MASK, 0, 0, 0, 0, 2, 0, 0x000100FFu));
  SendCfg(dut, clk, CFG_PARSE_PROG, 9, 0, PackPvmInsn(PVM_BRANCH_FWD, 0, 0, 0, 0, 2 | 8, 5, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 10, 0, PackPvmInsn(PVM_CONSUME, 0, 0, 0, 0, 0, 2, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 11, 0, PackPvmInsn(PVM_PEEK, 1, 0, 0, 2, 0, 0, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 12, 0, PackPvmInsn(PVM_SIGN_EXT, 1, 1, 0, 16, 0, 0, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 13, 0, PackPvmInsn(PVM_SET_FIELD, 0, 1, 0, 0, 0, 0, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 14, 0, PackPvmInsn(PVM_SET_LEN, 0, 0, 0, 0, 0, 6, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 15, 0, PackPvmInsn(PVM_ACCEPT, 0, 0, 0, 0, 0, 4, 0));
  // Put infinite loop at pc=16 and branch pc=4 -> pc=16!
  SendCfg(dut, clk, CFG_PARSE_PROG, 4, 0, PackPvmInsn(PVM_BRANCH_FWD, 0, 0, 0, 0, 1 | 8, 16, 0));
  SendCfg(dut, clk, CFG_PARSE_PROG, 16, 0, PackPvmInsn(PVM_BRANCH_FWD, 0, 0, 0, 0, 0, 0, 0));

  // Validate, Activate, Enter Pack A
  WriteManifest(dut, clk, 0xA11CE001u, 0xA11CE001u, kManifestMagic, 0x0Fu, 9, 17, 82, 128);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_ok_o == 1 && dut->pack_state_o == PACK_VALIDATED,
             "phase1: Pack A VALIDATED");

  SendXcmd(dut, clk, XCMD_ACTIVATE);
  Step(dut, clk);  // CBC inv_all pulse -> ack
  Step(dut, clk);
  rep->Check(dut->pack_state_o == PACK_ACTIVE && dut->active_pack_hash_o == 0xA11CE001u &&
                 dut->decode_epoch_o == 1,
             "phase1: Pack A ACTIVE with epoch=1");

  SendXcmd(dut, clk, XCMD_ENTER);
  rep->Check(dut->chimera_entered_o == 1, "phase1: XCMD_ENTER enters Chimera mode");

  // =========================================================================
  // Phase 2: CAM fast path + aux6 + BIT_PERMUTE_PACK + mode_key isolation
  // =========================================================================
  WriteGuestReg(dut, clk, 1, 0x0FULL);
  WriteGuestReg(dut, clk, 2, 0x01ULL);
  WriteGuestReg(dut, clk, 31, 0x0200ULL);
  const uint8_t insn_add_mode1[4] = {0x11, 0x00, 0x34, 0x12};
  env.WriteImemBytes(0x1003ULL, insn_add_mode1, 4);  // unaligned PC!
  SetPc(dut, clk, 0x1003ULL);

  bool cmt = false, flt = false, saw_mpp = false;
  uint8_t fcode = 0;
  dut->mode_key_i = 0x01;
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 60, &cmt, &flt, &fcode) &&
                 cmt && !flt,
             "phase2: unaligned CAM fast-path instruction committed");
  rep->Check(dut->parse_used_cam_o == 1 && dut->o_cam_hit_ctr_o == 1,
             "phase2: Evolution 1 CAM fast path used (prio 0 won over entry 2)");
  rep->Check(dut->pc_o == 0x1007ULL, "phase2: PC advanced by 4 (0x1003 -> 0x1007)");
  rep->Check(ReadGuestReg(dut, 3) == 0x10ULL, "phase2: 8b ADD result = 0x10");
  // 0x10 has low nibble 0 -> half_carry(AF@4)=1, PF@2=0 (popcnt(0x10)=1 odd!), SF@7=0, ZF@6=0, OF@11=0, CF@0=0; bit9 preserved!
  rep->Check(dut->aux6_o == 0x01 && ReadGuestReg(dut, 31) == 0x0210ULL,
             "phase2: Evolution 3 aux6 & BIT_PERMUTE_PACK preserved bit 9 and mapped AF@4");

  // Re-run 0x1003 under mode_key=0x02 -> MUST miss mode_key=0x01 CBC entry & use CAM entry 1!
  WriteGuestReg(dut, clk, 1, 0x000FULL);
  SetPc(dut, clk, 0x1003ULL);
  dut->mode_key_i = 0x02;
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 60, &cmt, &flt, &fcode) && cmt,
             "phase2: mode_key=0x02 instruction committed");
  rep->Check(ReadGuestReg(dut, 3) == (0x000FULL ^ 0x1234ULL),
             "phase2: mode_key=0x02 selected distinct CAM entry 1 & missed mode_key=0x01 CBC");

  // Mode mismatch rejection (catches MOSAIC_CHIMERA_MUTANT_IGNORE_MODE!)
  env.WriteImemBytes(0x1040ULL, insn_add_mode1, 4);
  SetPc(dut, clk, 0x1040ULL);
  dut->mode_key_i = 0x03;  // neither CAM entry nor ParseVM accepts mode 0x03!
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 60, &cmt, &flt, &fcode) &&
                 !cmt && flt && fcode == FAULT_PARSE_REJECT,
             "phase2: unsupported mode_key=0x03 rejected cleanly (catches IGNORE_MODE mutant)");
  dut->mode_key_i = 0x01;

  // =========================================================================
  // Phase 3: CBC Hit, Evolution 4 MPP Hint, I10 Exec Perm, I13/I15 Page Inv
  // =========================================================================
  WriteGuestReg(dut, clk, 4, 0x4000ULL);
  env.WriteDmem64(0x4028ULL, 0xCAFEBABEDEADBEEFULL);
  // Pattern byte0=0x22, field0 = +0x28 (little-endian int16 at bytes[3:2])
  const uint8_t insn_ld_mpp[4] = {0x22, 0x00, 0x28, 0x00};
  env.WriteImemBytes(0x2000ULL, insn_ld_mpp, 4);
  SetPc(dut, clk, 0x2000ULL);
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 60, &cmt, &flt, &fcode) && cmt,
             "phase3: cold CBC miss LOAD committed");
  rep->Check(ReadGuestReg(dut, 5) == 0xCAFEBABEDEADBEEFULL,
             "phase3: LOAD fetched exact 64b memory value");

  // Redirect back to 0x2000 -> MUST hit CBC, zero imem traffic, export Evolution 4 MPP hint!
  const uint32_t imem_before_hit = env.imem_reqs;
  const uint32_t cbc_hits_before = dut->o_cbc_hit_ctr_o;
  SetPc(dut, clk, 0x2000ULL);
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 60, &cmt, &flt, &fcode, &saw_mpp) && cmt,
             "phase3: warm CBC hit LOAD committed");
  rep->Check(dut->o_cbc_hit_ctr_o == cbc_hits_before + 1 && env.imem_reqs == imem_before_hit,
             "phase3: CBC hit bypassed imem & ParseVM cleanly");
  rep->Check(saw_mpp && dut->mpp_hint_is_store_o == 0 && dut->mpp_hint_size_o == 3 &&
                 dut->mpp_hint_base_slot_o == 4 && dut->mpp_hint_disp_o == 0x28ULL,
             "phase3: Evolution 4 MPP hint exported accurately on CBC hit");

  // I10: Live execute permission failure refuses CBC hit! (catches CBC_SKIP_PERM)
  SetPc(dut, clk, 0x2000ULL);
  dut->exec_perm_ok_i = 0;
  dut->run_en_i = 1;
  dut->clk_i = 0;
  dut->eval();
  rep->Check(dut->cbc_hit_o == 0,
             "phase3: I10 !exec_perm_ok_i refuses combinational CBC hit (catches CBC_SKIP_PERM)");
  Step(dut, clk, &env, rep);
  dut->run_en_i = 0;
  rep->Check(dut->fault_valid_o == 1 && dut->fault_code_o == FAULT_EXEC_PERM,
             "phase3: I10 !exec_perm_ok_i raises FAULT_EXEC_PERM");
  dut->exec_perm_ok_i = 1;

  // I13/I15: Physical page invalidation invalidates 0x2000 entry! (catches CBC_STALE_PAGE)
  SetPc(dut, clk, 0x2000ULL);
  dut->coh_inv_valid_i = 1;
  dut->coh_inv_addr_i = 0x00002080ULL;  // same phys_page 0x2
  dut->run_en_i = 1;
  dut->clk_i = 0;
  dut->eval();
  rep->Check(dut->cbc_hit_o == 0, "phase3: same-cycle coh_inv suppresses CBC hit");
  dut->run_en_i = 0;
  Step(dut, clk, &env, rep);
  dut->coh_inv_valid_i = 0;
  rep->Check(dut->cbc_inv_ack_o == 1, "phase3: CBC asserts inv_ack_o after page invalidation");

  const uint32_t cbc_miss_before = dut->o_cbc_miss_ctr_o;
  const uint32_t cbc_hit_after_inv = dut->o_cbc_hit_ctr_o;
  SetPc(dut, clk, 0x2000ULL);
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 60, &cmt, &flt, &fcode) && cmt,
             "phase3: post-page-inv fetch succeeded cleanly");
  rep->Check(dut->o_cbc_miss_ctr_o > cbc_miss_before &&
                 dut->o_cbc_hit_ctr_o == cbc_hit_after_inv,
             "phase3: page-invalidated entry missed CBC (catches CBC_STALE_PAGE)");

  // =========================================================================
  // Phase 4: Bounded ParseVM Fallback & I16 Watchdog (catches NO_STEP_CAP)
  // =========================================================================
  // 6-byte ParseVM insn: byte0=0xAA, byte1=0x00, bytes[3:2]=-16 (0xFFF0), pad 2 bytes
  const uint8_t insn_pvm_6b[6] = {0xAA, 0x00, 0xF0, 0xFF, 0x00, 0x00};
  env.WriteImemBytes(0x3000ULL, insn_pvm_6b, 6);
  SetPc(dut, clk, 0x3000ULL);
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 80, &cmt, &flt, &fcode) && cmt,
             "phase4: 6-byte ParseVM fallback instruction committed");
  rep->Check(dut->parse_used_cam_o == 0 && dut->pc_o == 0x3006ULL &&
                 ReadGuestReg(dut, 11) == static_cast<uint64_t>(-16LL + 0x100LL),
             "phase4: ParseVM PEEK/CONSUME/SIGN_EXT/SET_FIELD/SET_LEN/ACCEPT exact");

  // I16 bounded step cap: byte0=0xFF triggers infinite self-loop in ParseVM!
  const uint8_t insn_pvm_loop[4] = {0xFF, 0x00, 0x00, 0x00};
  env.WriteImemBytes(0x3100ULL, insn_pvm_loop, 4);
  SetPc(dut, clk, 0x3100ULL);
  const bool finished_bounded = RunOneInstruction(dut, clk, &env, rep, 200, &cmt, &flt, &fcode);
  rep->Check(finished_bounded && !cmt && flt && fcode == FAULT_PARSE_STEP_LIMIT,
             "phase4: I16 ParseVM watchdog terminates infinite loop with FAULT_PARSE_STEP_LIMIT (catches NO_STEP_CAP)");

  // =========================================================================
  // Phase 5: AtomicMacro Commit, Rollback (I04/I05/I06), Micro-branch & Redirect
  // =========================================================================
  // 5a: Multi-slot commit + authorized buffered store + macro branch
  const uint8_t insn_atomic_st[4] = {0x55, 0, 0, 0};
  env.WriteImemBytes(0x4000ULL, insn_atomic_st, 4);
  env.WriteDmem64(0x5000ULL, 0ULL);
  SetPc(dut, clk, 0x4000ULL);
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 80, &cmt, &flt, &fcode) && cmt,
             "phase5a: AtomicMacro store+branch committed");
  rep->Check(env.unauth_writes_observed == 0 && env.ReadDmem64(0x5000ULL) == 0xDEADC0DEULL,
             "phase5a: buffered store drained ONLY with commit_auth=1");
  rep->Check(ReadGuestReg(dut, 6) == 0x1111ULL && ReadGuestReg(dut, 7) == 0x2222ULL &&
                 dut->pc_o == 0x4200ULL && dut->commit_slots_mask_o == ((1u << 6) | (1u << 7)),
             "phase5a: all logged deltas + macro branch committed atomically");

  // 5b: Trap rollback (catches PARTIAL_COMMIT and SPEC_MMIO)
  WriteGuestReg(dut, clk, 8, 0xAAAABBBBULL);
  WriteGuestReg(dut, clk, 9, 0xCCCCDDDDULL);
  env.WriteDmem64(0x6000ULL, 0x99998888ULL);
  const uint8_t insn_trap_rb[4] = {0x66, 0, 0, 0};
  env.WriteImemBytes(0x4200ULL, insn_trap_rb, 4);
  SetPc(dut, clk, 0x4200ULL);
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 80, &cmt, &flt, &fcode) &&
                 !cmt && flt && fcode == 0x2A,
             "phase5b: trapping macro raised exact trap fault_code=0x2A");
  rep->Check(env.unauth_writes_observed == 0 && env.ReadDmem64(0x6000ULL) == 0x99998888ULL,
             "phase5b: I04/I05 buffered store never emitted before fault (catches SPEC_MMIO)");
  rep->Check(ReadGuestReg(dut, 8) == 0xAAAABBBBULL && ReadGuestReg(dut, 9) == 0xCCCCDDDDULL,
             "phase5b: I06 GuestStateBank completely untouched after fault (catches PARTIAL_COMMIT)");

  // 5c: Store-fault rollback during MacroCommit drain
  WriteGuestReg(dut, clk, 10, 0x5555ULL);
  env.dmem_fault_addr[0xDEAD0000ULL] = true;
  const uint8_t insn_st_flt[4] = {0x77, 0, 0, 0};
  env.WriteImemBytes(0x4300ULL, insn_st_flt, 4);
  SetPc(dut, clk, 0x4300ULL);
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 80, &cmt, &flt, &fcode) &&
                 !cmt && flt && fcode == FAULT_MEM_STORE,
             "phase5c: store fault during commit drain raised FAULT_MEM_STORE");
  rep->Check(ReadGuestReg(dut, 10) == 0x5555ULL,
             "phase5c: I06 GuestStateBank rolled back on store fault");

  // 5d: Micro-branch + MASK_MERGE
  WriteGuestReg(dut, clk, 12, 0x12345678ULL);
  const uint8_t insn_ubr[4] = {0x88, 0, 0, 0};
  env.WriteImemBytes(0x4400ULL, insn_ubr, 4);
  SetPc(dut, clk, 0x4400ULL);
  rep->Check(RunOneInstruction(dut, clk, &env, rep, 80, &cmt, &flt, &fcode) && cmt,
             "phase5d: micro-branch + MASK_MERGE macro committed");
  rep->Check(ReadGuestReg(dut, 12) == 0x123456AAULL && dut->pc_o == 0x4404ULL,
             "phase5d: UOP_MASK_MERGE merged low byte and micro-branch kept fallthrough PC");

  // =========================================================================
  // Phase 6: Live Pack Switch R16 & I11 Quiesce/Drain/Ack (catches BAD_ACTIVATE)
  // =========================================================================
  // 6a: R16 failed switch keeps Pack A intact
  SendXcmd(dut, clk, XCMD_STAGE);
  WriteManifest(dut, clk, 0xBAD00000u, 0xBAD11111u, kManifestMagic, 0x0Fu, 4, 8, 16, 128);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_reject_o == 1 && dut->pack_state_o == PACK_ACTIVE &&
                 dut->active_pack_hash_o == 0xA11CE001u && dut->decode_epoch_o == 1,
             "phase6a: R16 failed switch leaves Pack A ACTIVE with hash & epoch intact");

  // 6b: I11 live ACTIVATE while slow LOAD macro is in-flight!
  env.WriteDmem64(0x7000ULL, 0x13572468ULL);
  env.hold_dmem_rsp = true;
  const uint8_t insn_slow_ld[4] = {0x99, 0, 0, 0};
  env.WriteImemBytes(0x4500ULL, insn_slow_ld, 4);
  SetPc(dut, clk, 0x4500ULL);
  dut->run_en_i = 1;
  bool inflight_seen = false;
  for (int c = 0; c < 30; ++c) {
    Step(dut, clk, &env, rep);
    if (dut->macro_inflight_o && env.dmem_pending) {
      inflight_seen = true;
      break;
    }
  }
  rep->Check(inflight_seen, "phase6b: slow LOAD macro is in-flight waiting on memory");

  // Stage & Validate Pack B while Pack A macro is in-flight, then issue ACTIVATE!
  SendXcmd(dut, clk, XCMD_STAGE);
  WriteManifest(dut, clk, 0xB00B0002u, 0xB00B0002u, kManifestMagic, 0x0Fu, 4, 8, 16, 128);
  SendXcmd(dut, clk, XCMD_VALIDATE);
  rep->Check(dut->xcmd_ok_o == 1, "phase6b: Pack B validated while Pack A macro in-flight");
  SendXcmd(dut, clk, XCMD_ACTIVATE);

  for (int c = 0; c < 4; ++c) {
    Step(dut, clk, &env, rep);
    rep->Check(dut->freeze_admission_o == 1 && dut->pack_state_o == PACK_QUIESCING &&
                   dut->decode_epoch_o == 1 && dut->active_pack_hash_o == 0xA11CE001u,
               "phase6b: I11 ACTIVATE freezes admission & holds epoch=1 while macro_inflight=1 (catches BAD_ACTIVATE)");
  }

  // Now release memory response so Pack A macro finishes!
  env.hold_dmem_rsp = false;
  for (int c = 0; c < 10; ++c) {
    Step(dut, clk, &env, rep);
    if (dut->pack_state_o == PACK_ACTIVE && dut->active_pack_hash_o == 0xB00B0002u) {
      break;
    }
  }
  dut->run_en_i = 0;
  rep->Check(dut->pack_state_o == PACK_ACTIVE && dut->active_pack_hash_o == 0xB00B0002u &&
                 dut->decode_epoch_o == 2 && dut->freeze_admission_o == 0 &&
                 ReadGuestReg(dut, 13) == 0x13572468ULL,
             "phase6b: Pack B activated & epoch incremented to 2 ONLY after macro drained");

  // 6c: LEAVE & INVALIDATE -> RETIRED
  SendXcmd(dut, clk, XCMD_LEAVE);
  rep->Check(dut->chimera_entered_o == 0, "phase6c: XCMD_LEAVE exits Chimera mode");
  SendXcmd(dut, clk, XCMD_INVALIDATE);
  for (int c = 0; c < 6; ++c) {
    Step(dut, clk, &env, rep);
    if (dut->pack_state_o == PACK_RETIRED) break;
  }
  rep->Check(dut->pack_state_o == PACK_RETIRED && dut->active_pack_hash_o == 0 &&
                 dut->decode_epoch_o == 3,
             "phase6c: XCMD_INVALIDATE drains & retires pack cleanly (epoch=3)");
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

  RunChimeraSuite(&dut, &clk, &reporter);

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
