// SPDX-License-Identifier: Apache-2.0
// MosaicRV Wave 16A-1: Live Verilator Multi-Personality Verification Harness
// (`Vmosaic_chimera_v2_fe`) for OS-Capable Tier-B Software Ecosystems:
//   - Phase 0: mode_key==0 Native RVA23 Linux/KVM host (0-cycle bypass, ztso=0)
//   - Phase 1: Hot-load `ebpf_core_v1.json` (Docker XDP IPv4/TCP firewall +
//              seccomp-BPF syscall sandbox + hardware 66-bit OOB packet trap)
//   - Phase 2: Live hot-switch (no reset, epoch bump, DuC flush) to
//              `dbt_tso_assist_v1.json` (QEMU-TCG DBT dynamic Ztso=1 + aux6
//              carry/zero flag chain + Zacas CAS + DuC superblock + 32b wrap OOB)
//   - Phase 3: R16 negative control (tampered pack hash rejected; active pack intact)
//   - Phase 4: Clean return to mode_key==0 Native RVA23 (ztso=0, zero bleed)

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

#include "Vmosaic_chimera_v2_fe.h"
#include "verilated.h"
#include "os_packs_data.h"

namespace {

constexpr uint32_t EMIT_W = 4;

constexpr uint8_t XCMD_STAGE      = 1;
constexpr uint8_t XCMD_VALIDATE   = 2;
constexpr uint8_t XCMD_ACTIVATE   = 3;
constexpr uint8_t XCMD_ENTER      = 4;
constexpr uint8_t XCMD_LEAVE      = 5;

constexpr uint8_t CFG_PARSE_PROG  = 1;
constexpr uint8_t CFG_EMIT_TPL    = 2;
constexpr uint8_t CFG_MANIFEST    = 3;
constexpr uint8_t CFG_LUT_ENTRY   = 4;
constexpr uint8_t CFG_LUT_CTRL    = 5;

constexpr uint8_t PACK_ACTIVE     = 3;

constexpr uint8_t UOP_ALU         = 0;
constexpr uint8_t UOP_BRANCH      = 1;
constexpr uint8_t UOP_MULDIV      = 2;
constexpr uint8_t UOP_LOAD        = 3;
constexpr uint8_t UOP_STORE       = 4;
constexpr uint8_t UOP_SYSTEM      = 5;

constexpr uint8_t FAULT_CTRL_BAD_HASH = 13;
constexpr uint8_t FAULT_LINMEM_OOB    = 24;

constexpr uint64_t kSandboxBase = 0x0000000080000000ULL;

static int g_checks = 0;
static int g_errors = 0;

void Check(bool cond, const std::string& msg) {
  ++g_checks;
  if (!cond) {
    ++g_errors;
    std::cerr << "[FAIL] " << msg << "\n";
  }
}

template <size_t N>
uint64_t GetBits64(const VlWide<N>& v, uint32_t bit_off, uint32_t width) {
  uint64_t res = 0;
  for (uint32_t i = 0; i < width; ++i) {
    const uint32_t pos = bit_off + i;
    const uint32_t w = pos / 32u;
    const uint32_t b = pos % 32u;
    if (w < N && ((v[w] >> b) & 1u)) res |= (1ULL << i);
  }
  return res;
}

uint32_t GetBitsScalar(uint64_t v, uint32_t bit_off, uint32_t width) {
  const uint64_t mask = (width >= 64u) ? ~0ULL : ((1ULL << width) - 1ULL);
  return static_cast<uint32_t>((v >> bit_off) & mask);
}

struct EmittedUop {
  uint8_t  cls = 0;
  uint8_t  rd = 0, rs1 = 0, rs2 = 0;
  uint64_t imm = 0, pc = 0;
  uint8_t  op = 0, mem_size = 0, aux_ctrl = 0;
  bool     use_imm = false, is_amo = false, ztso = false;
  bool     is_linmem = false, bounds_ok = false;
  bool     wr_aux6 = false, rd_aux6 = false;
};

struct FeHarness {
  Vmosaic_chimera_v2_fe dut;
  uint64_t cycles = 0;

  void ClearInputs() {
    dut.clk_i = 0;
    dut.rst_n_i = 1;
    dut.mode_key_i = 0;
    dut.hw_caps_i = 0x000FFFFFu;  // Full W4-Chimera-MPU RVA23+Ztso+Zacas+Zalasr+Zbb+Zicond+LinMem+LUT256
    dut.flush_i = 0;
    dut.out_ready_i = 1;
    dut.native_valid_i = 0;
    for (int i = 0; i < 8; ++i) dut.native_pc_i[i] = 0;
    for (int i = 0; i < 4; ++i) dut.native_insn_i[i] = 0;
    dut.cfg_valid_i = 0;
    dut.cfg_op_i = 0;
    dut.cfg_idx_i = 0;
    dut.cfg_subword_i = 0;
    dut.cfg_data_i = 0;
    dut.xcmd_valid_i = 0;
    dut.xcmd_op_i = 0;
    dut.xcmd_arg_i = 0;
    dut.linmem_cfg_we_i = 0;
    dut.linmem_cfg_en_i = 0;
    dut.linmem_base_i = 0;
    dut.linmem_limit_i = 0;
    dut.fence_i_i = 0;
    dut.coh_inv_valid_i = 0;
    dut.coh_inv_addr_i = 0;
    dut.ckpt_save_i = 0;
    dut.ckpt_save_id_i = 0;
    dut.arch_commit_i = 0;
    dut.rollback_valid_i = 0;
    dut.rollback_to_arch_i = 0;
    dut.rollback_ckpt_id_i = 0;
    dut.fetch_valid_i = 0;
    dut.fetch_pc_i = 0;
    for (int i = 0; i < 4; ++i) dut.fetch_bytes_i[i] = 0;
    dut.fetch_valid_bytes_i = 0;
    dut.fetch_asid_i = 1;
    dut.fetch_phys_page_i = 0x10;
    dut.fetch_code_gen_i = 1;
    dut.fetch_exec_perm_ok_i = 1;
    dut.fetch_bundle_flush_i = 0;
    dut.fetch_linmem_addr_i = 0;
    dut.cstack_cmd_valid_i = 0;
    dut.cstack_cmd_op_i = 0;
    dut.cstack_cmd_depth_i = 0;
    dut.cstack_cmd_cond_i = 0;
    dut.cstack_cmd_taken_i = 0;
    dut.cstack_cmd_arity_i = 0;
    dut.cstack_cmd_cont_pc_i = 0;
    dut.cstack_cmd_end_pc_i = 0;
  }

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cycles;
  }

  void Reset() {
    ClearInputs();
    dut.rst_n_i = 0;
    Tick(); Tick();
    dut.rst_n_i = 1;
    dut.eval();
  }

  void SendXcmd(uint8_t op, uint64_t arg = 0) {
    dut.xcmd_valid_i = 1;
    dut.xcmd_op_i = op;
    dut.xcmd_arg_i = arg;
    Tick();
    dut.xcmd_valid_i = 0;
    dut.eval();
  }

  void SendCfg(uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut.cfg_valid_i = 1;
    dut.cfg_op_i = op;
    dut.cfg_idx_i = idx;
    dut.cfg_subword_i = sw;
    dut.cfg_data_i = data;
    Tick();
    dut.cfg_valid_i = 0;
    dut.eval();
  }

  void ConfigSandbox(bool en, uint64_t base, uint64_t limit) {
    dut.linmem_cfg_we_i = 1;
    dut.linmem_cfg_en_i = en ? 1 : 0;
    dut.linmem_base_i = base;
    dut.linmem_limit_i = limit;
    Tick();
    dut.linmem_cfg_we_i = 0;
    dut.eval();
  }

  void FlushPipe() {
    dut.flush_i = 1;
    Tick();
    dut.flush_i = 0;
    dut.eval();
  }

  std::vector<EmittedUop> SampleEmitted() {
    std::vector<EmittedUop> out;
    dut.eval();
    const uint8_t vm = dut.emit_valid_o;
    for (uint32_t k = 0; k < EMIT_W; ++k) {
      if ((vm >> k) & 1u) {
        EmittedUop u;
        u.cls       = static_cast<uint8_t>(GetBitsScalar(dut.emit_class_o, k * 3u, 3u));
        u.rd        = static_cast<uint8_t>(GetBitsScalar(dut.emit_rd_o, k * 6u, 6u));
        u.rs1       = static_cast<uint8_t>(GetBitsScalar(dut.emit_rs1_o, k * 6u, 6u));
        u.rs2       = static_cast<uint8_t>(GetBitsScalar(dut.emit_rs2_o, k * 6u, 6u));
        u.imm       = GetBits64(dut.emit_imm_o, k * 64u, 64u);
        u.pc        = GetBits64(dut.emit_pc_o, k * 64u, 64u);
        u.op        = static_cast<uint8_t>(GetBitsScalar(dut.emit_op_o, k * 6u, 6u));
        u.mem_size  = static_cast<uint8_t>(GetBitsScalar(dut.emit_mem_size_o, k * 3u, 3u));
        u.aux_ctrl  = static_cast<uint8_t>(GetBitsScalar(dut.emit_aux_ctrl_o, k * 3u, 3u));
        u.use_imm   = ((dut.emit_use_imm_o >> k) & 1u) != 0;
        u.is_amo    = ((dut.emit_is_amo_o >> k) & 1u) != 0;
        u.ztso      = ((dut.emit_ztso_o >> k) & 1u) != 0;
        u.is_linmem = ((dut.emit_is_linmem_o >> k) & 1u) != 0;
        u.bounds_ok = ((dut.emit_bounds_ok_o >> k) & 1u) != 0;
        u.wr_aux6   = ((dut.emit_wr_aux6_o >> k) & 1u) != 0;
        u.rd_aux6   = ((dut.emit_rd_aux6_o >> k) & 1u) != 0;
        out.push_back(u);
      }
    }
    return out;
  }

  void LoadPack(
      const std::string& label, uint8_t mode_val, uint32_t expected_hash, uint32_t expected_ztso,
      uint64_t sw0, uint64_t sw1, uint64_t sw2, uint64_t sw3, uint64_t lut_ctrl,
      const std::vector<os_packs_data::LutEntry>& luts,
      const std::vector<uint64_t>& pvm,
      const std::vector<os_packs_data::TplEntry>& tpls) {
    if (dut.chimera_entered_o) {
      SendXcmd(XCMD_LEAVE);
      Check(dut.xcmd_ok_o == 1 && dut.chimera_entered_o == 0, label + ": LEAVE prior pack");
    }
    dut.mode_key_i = mode_val;
    SendXcmd(XCMD_STAGE);
    Check(dut.xcmd_ok_o == 1, label + ": STAGE ok");
    SendCfg(CFG_MANIFEST, 0, 0, sw0);
    SendCfg(CFG_MANIFEST, 0, 1, sw1);
    SendCfg(CFG_MANIFEST, 0, 2, sw2);
    SendCfg(CFG_MANIFEST, 0, 3, sw3);
    SendCfg(CFG_LUT_CTRL, 0, 0, lut_ctrl);
    for (const auto& e : luts) {
      SendCfg(CFG_LUT_ENTRY, e.idx, 0, e.sw0);
      SendCfg(CFG_LUT_ENTRY, e.idx, 1, e.sw1);
      SendCfg(CFG_LUT_ENTRY, e.idx, 2, e.sw2);
    }
    for (size_t i = 0; i < pvm.size(); ++i) {
      SendCfg(CFG_PARSE_PROG, static_cast<uint16_t>(i), 0, pvm[i]);
    }
    for (const auto& t : tpls) {
      SendCfg(CFG_EMIT_TPL, t.idx, 0, t.word);
    }
    SendXcmd(XCMD_VALIDATE);
    Check(dut.xcmd_ok_o == 1, label + ": VALIDATE ok");
    SendXcmd(XCMD_ACTIVATE);
    Check(dut.xcmd_ok_o == 1, label + ": ACTIVATE accepted");
    for (int i = 0; i < 10 && dut.pack_state_o != PACK_ACTIVE; ++i) Tick();
    Check(dut.pack_state_o == PACK_ACTIVE, label + ": reached PACK_ACTIVE");
    Check(dut.active_pack_hash_o == expected_hash, label + ": active_pack_hash matches");
    SendXcmd(XCMD_ENTER);
    Check(dut.xcmd_ok_o == 1 && dut.chimera_entered_o == 1, label + ": ENTER ok");
    Check(dut.ztso_en_o == expected_ztso, label + ": ztso_en_o matches pack_req_ztso");
  }

  // Feed 1 instruction at `pc` (8 bytes) from `prog` with `linmem_addr`, flushing
  // single-op bundle if `flush_bundle` is set, and return all emitted uops + trap flag.
  bool FetchAndEmit(
      const std::vector<uint8_t>& prog, uint64_t base_pc, size_t off,
      uint64_t linmem_addr, bool flush_bundle,
      std::vector<EmittedUop>& emitted_out, bool& trapped_oob_out, uint8_t& trap_code_out) {
    emitted_out.clear();
    trapped_oob_out = false;
    trap_code_out = 0;
    if (off + 8 > prog.size()) return false;

    uint32_t w[4] = {0, 0, 0, 0};
    const size_t avail = std::min<size_t>(16, prog.size() - off);
    for (size_t i = 0; i < avail; ++i) {
      w[i / 4] |= static_cast<uint32_t>(prog[off + i]) << ((i % 4) * 8);
    }

    // Drive fetch until accepted by frontend
    bool consumed = false;
    for (int t = 0; t < 24; ++t) {
      dut.fetch_valid_i = consumed ? 0 : 1;
      dut.fetch_pc_i = base_pc + off;
      for (int i = 0; i < 4; ++i) dut.fetch_bytes_i[i] = w[i];
      dut.fetch_valid_bytes_i = static_cast<uint8_t>(avail);
      dut.fetch_bundle_flush_i = flush_bundle ? 1 : 0;
      dut.fetch_linmem_addr_i = linmem_addr;
      dut.eval();
      if (dut.oob_trap_o || dut.trap_valid_o) {
        trapped_oob_out = (dut.oob_trap_o != 0);
        trap_code_out = dut.trap_code_o;
        dut.fetch_valid_i = 0;
        Tick();  // Let emitter latch oob_trap_ctr_q
        FlushPipe();
        return true;
      }
      if (!consumed && dut.fetch_ready_o) {
        consumed = true;
      }
      Tick();
      auto batch = SampleEmitted();
      if (!batch.empty()) {
        emitted_out.insert(emitted_out.end(), batch.begin(), batch.end());
        dut.fetch_valid_i = 0;
        return true;
      }
    }
    dut.fetch_valid_i = 0;
    return !emitted_out.empty();
  }
};

// Execute real RFC 9669 eBPF program through live Vmosaic_chimera_v2_fe!
struct RunStats {
  uint64_t ret_val = 0;
  uint32_t uops = 0;
  uint32_t guarded_loads = 0;
  uint32_t ztso_uops = 0;
  uint32_t wr_aux6_uops = 0;
  uint32_t rd_aux6_uops = 0;
  bool     trapped_oob = false;
  uint8_t  trap_code = 0;
};

RunStats RunEbpfOnHw(FeHarness& h, const std::vector<uint8_t>& prog,
                     const std::vector<uint8_t>& pkt, uint64_t base_pc) {
  RunStats st;
  uint64_t gpr[32] = {};
  gpr[8 + 1] = 0;  // eBPF R1 (mapped x9) = packet offset 0
  h.ConfigSandbox(true, kSandboxBase, pkt.size());
  h.FlushPipe();

  size_t pc = 0;
  for (int step = 0; step < 64 && pc + 8 <= prog.size(); ++step) {
    const uint8_t opc = prog[pc];
    const uint8_t rb = prog[pc + 1];
    const uint8_t dst = rb & 0xFu;
    const uint8_t src = (rb >> 4) & 0xFu;
    const int16_t off16 = static_cast<int16_t>(
        static_cast<uint16_t>(prog[pc + 2]) | (static_cast<uint16_t>(prog[pc + 3]) << 8));
    const bool is_ldx = (opc == 0x71 || opc == 0x69 || opc == 0x61 || opc == 0x79);
    const uint64_t dyn_addr = is_ldx ? gpr[8 + src] : 0;

    std::vector<EmittedUop> batch;
    bool oob = false;
    uint8_t tc = 0;
    Check(h.FetchAndEmit(prog, base_pc, pc, dyn_addr, true, batch, oob, tc),
          "eBPF FetchAndEmit produced uop or trap");
    if (oob || tc != 0) {
      st.trapped_oob = oob;
      st.trap_code = tc;
      return st;
    }
    Check(batch.size() == 1, "eBPF single flushed op emits 1 native RVA23 uop");
    const EmittedUop& u = batch[0];
    st.uops += 1;
    Check(!u.ztso, "eBPF emits ztso==0 (0% RVWMO penalty)");

    pc += 8;
    if (u.cls == UOP_LOAD && u.is_linmem) {
      Check(u.bounds_ok, "eBPF guarded load has hardware bounds_ok==1");
      Check(u.imm >= kSandboxBase && u.imm < kSandboxBase + pkt.size(), "eBPF EA inside sandbox");
      st.guarded_loads++;
      const size_t idx = static_cast<size_t>(u.imm - kSandboxBase);
      uint64_t val = 0;
      const size_t nbytes = (u.mem_size == 0) ? 1 : (u.mem_size == 1) ? 2 : (u.mem_size == 2) ? 4 : 8;
      for (size_t b = 0; b < nbytes; ++b) {
        val |= static_cast<uint64_t>(pkt[idx + b]) << (8u * b);
      }
      gpr[8 + dst] = val;
    } else if (u.cls == UOP_ALU) {
      Check(u.rd == 8 + dst, "eBPF ALU rd matches nibble-unpacked dst+8");
      const uint64_t lhs = gpr[u.rs1];
      const uint64_t rhs = u.use_imm ? u.imm : gpr[u.rs2];
      uint64_t res = 0;
      switch (u.op) {
        case 0:  res = lhs + rhs; break;  // ALU_ADD
        case 1:  res = lhs - rhs; break;  // ALU_SUB
        case 15: res = rhs;       break;  // ALU_PASSB (MOV)
        default: res = rhs;       break;
      }
      gpr[u.rd] = res;
    } else if (u.cls == UOP_BRANCH) {
      if (u.op == 3) {  // BR_RET (BPF_EXIT)
        st.ret_val = gpr[8 + 0];  // eBPF R0
        return st;
      }
      Check(u.rs1 == 8 + dst, "eBPF JMP rs1 matches nibble-unpacked dst+8");
      const uint64_t lhs = gpr[u.rs1];
      const uint64_t rhs = u.use_imm ? u.imm : gpr[u.rs2];
      // eBPF JEQ/JNE compare 64b (or sign-extended imm32; match 32b unsigned values cleanly too)
      const bool eq = (lhs == rhs) || ((lhs & 0xFFFFFFFFULL) == (rhs & 0xFFFFFFFFULL));
      bool taken = false;
      if (u.aux_ctrl == 0) taken = true;        // JA
      else if (u.aux_ctrl == 1) taken = eq;     // JEQ
      else if (u.aux_ctrl == 2) taken = !eq;    // JNE
      if (taken) {
        pc = static_cast<size_t>(static_cast<int64_t>(pc) + static_cast<int64_t>(off16) * 8);
      }
    }
  }
  return st;
}

// Execute real QEMU-TCG DBT TSO + aux6 Condition-Flags program through live Vmosaic_chimera_v2_fe!
// Uses real 4-op Chimera-DuC superblock streaming (flush_bundle=false except on mem/branch)!
RunStats RunDbtOnHw(FeHarness& h, const std::vector<uint8_t>& prog,
                    std::vector<uint8_t>& guest_ram, uint64_t base_pc,
                    uint64_t forced_dyn_addr, bool force_addr,
                    uint64_t& out_x8, uint64_t& out_x9) {
  RunStats st;
  uint64_t gpr[32] = {};
  uint8_t aux6 = 0;  // bit0=CF, bit1=ZF
  h.ConfigSandbox(true, kSandboxBase, guest_ram.size());
  h.FlushPipe();

  size_t pc = 0;
  for (int step = 0; step < 128 && pc + 8 <= prog.size(); ++step) {
    const uint8_t opc = prog[pc];
    const uint8_t raw_rd = prog[pc + 1] & 0x3Fu;
    const uint8_t raw_rs2 = prog[pc + 3] & 0x3Fu;
    const bool is_mem = (opc >= 0x20 && opc <= 0x29);
    const bool is_br  = (opc == 0x30 || opc == 0x3F);

    // Stream straight-line 4-op blocks into Chimera-DuC when not mem/branch,
    // OR let DuC fire a multi-op warm superblock on hits!
    const bool do_flush = is_mem || is_br;
    const uint64_t dyn_addr = force_addr ? forced_dyn_addr : 0ULL;

    // On warm DuC superblock hit, 1 fetch consumes 2..4 ops and emits 2..4 uops in 1 cycle!
    // On cold build, feed consecutive non-mem/non-br ops into bbuf until flush or 4 ops.
    std::vector<EmittedUop> batch;
    bool oob = false;
    uint8_t tc = 0;

    if (!do_flush && pc + 16 <= prog.size()) {
      // Feed up to 3 contiguous 8B ALU ops (24B <= 31B bbuf window) into bbuf (or hit 1-cycle warm superblock!)
      size_t feed_pc = pc;
      int fed = 0;
      while (fed < 3 && feed_pc + 8 <= prog.size()) {
        const uint8_t f_opc = prog[feed_pc];
        const bool f_stop = (f_opc >= 0x20);
        if (f_stop && fed > 0) break;
        const bool last_in_blk = (fed == 2) || (feed_pc + 16 > prog.size()) || (prog[feed_pc + 8] >= 0x20);
        uint32_t w[4] = {0, 0, 0, 0};
        const size_t avail = std::min<size_t>(16, prog.size() - feed_pc);
        for (size_t i = 0; i < avail; ++i) {
          w[i / 4] |= static_cast<uint32_t>(prog[feed_pc + i]) << ((i % 4) * 8);
        }
        bool accepted = false;
        for (int t = 0; t < 16; ++t) {
          h.dut.fetch_valid_i = accepted ? 0 : 1;
          h.dut.fetch_pc_i = base_pc + feed_pc;
          for (int i = 0; i < 4; ++i) h.dut.fetch_bytes_i[i] = w[i];
          h.dut.fetch_valid_bytes_i = static_cast<uint8_t>(avail);
          h.dut.fetch_bundle_flush_i = last_in_blk ? 1 : 0;
          h.dut.fetch_linmem_addr_i = dyn_addr;
          h.dut.eval();
          const bool ready_now = !accepted && (h.dut.fetch_ready_o != 0);
          const bool hit_now   = ready_now && (h.dut.fetch_duc_hit_o != 0);
          const bool cons_now  = (h.dut.fetch_consumed_valid_o != 0);
          if (ready_now) accepted = true;
          h.Tick();
          auto b = h.SampleEmitted();
          if (!b.empty()) {
            batch.insert(batch.end(), b.begin(), b.end());
            h.dut.fetch_valid_i = 0;
            goto got_batch;
          }
          if (hit_now) {
            h.dut.fetch_valid_i = 0;
            for (int d = 0; d < 6; ++d) {
              h.Tick();
              auto b2 = h.SampleEmitted();
              if (!b2.empty()) {
                batch.insert(batch.end(), b2.begin(), b2.end());
                goto got_batch;
              }
            }
          }
          if (accepted && cons_now) {
            break;
          }
        }
        feed_pc += 8;
        ++fed;
      }
      h.dut.fetch_valid_i = 0;
      for (int d = 0; d < 8 && batch.empty(); ++d) {
        h.Tick();
        auto b = h.SampleEmitted();
        if (!b.empty()) batch.insert(batch.end(), b.begin(), b.end());
      }
    } else {
      Check(h.FetchAndEmit(prog, base_pc, pc, dyn_addr, true, batch, oob, tc),
            "DBT FetchAndEmit produced uop or trap");
    }

  got_batch:
    if (oob || tc != 0) {
      st.trapped_oob = oob;
      st.trap_code = tc;
      out_x8 = gpr[8]; out_x9 = gpr[9];
      return st;
    }
    Check(!batch.empty(), "DBT emitted non-empty uop batch");

    for (const auto& u : batch) {
      st.uops++;
      if (u.ztso) st.ztso_uops++;
      if (u.wr_aux6) st.wr_aux6_uops++;
      if (u.rd_aux6) st.rd_aux6_uops++;

      const size_t op_off = static_cast<size_t>(u.pc - base_pc);
      const uint8_t uop_rd = prog[op_off + 1] & 0x3Fu;
      const uint8_t uop_rs2 = prog[op_off + 3] & 0x3Fu;
      pc = op_off + 8;

      if (u.is_linmem) {
        Check(u.bounds_ok, "DBT TSO memory op has hardware bounds_ok==1");
        Check(u.ztso, "DBT memory op enforces hardware emit_ztso_o==1");
        const size_t idx = static_cast<size_t>(u.imm - kSandboxBase);
        if (u.is_amo) {
          // CAS32: expected 0 -> store gpr[rs2], return old
          uint32_t oldv = 0;
          std::memcpy(&oldv, &guest_ram[idx], 4);
          if (oldv == 0) {
            uint32_t newv = static_cast<uint32_t>(gpr[uop_rs2]);
            std::memcpy(&guest_ram[idx], &newv, 4);
          }
          gpr[uop_rd] = oldv;
        } else if (u.cls == UOP_STORE) {
          uint64_t v = gpr[uop_rs2];
          std::memcpy(&guest_ram[idx], &v, 8);
        } else if (u.cls == UOP_LOAD) {
          uint64_t v = 0;
          std::memcpy(&v, &guest_ram[idx], 8);
          gpr[uop_rd] = v;
        }
      } else if (u.cls == UOP_ALU) {
        const uint64_t lhs = gpr[u.rs1];
        const uint64_t rhs = u.use_imm ? u.imm : gpr[u.rs2];
        const uint64_t cin = u.rd_aux6 ? (aux6 & 1u) : 0ULL;
        uint64_t res = 0;
        bool cf = false;
        if (u.op == 0) {  // ALU_ADD / ADC
          const unsigned __int128 s = static_cast<unsigned __int128>(lhs) + rhs + cin;
          res = static_cast<uint64_t>(s);
          cf = ((s >> 64) != 0);
        } else if (u.op == 1) {  // ALU_SUB / SBB
          res = lhs - rhs - cin;
          cf = (lhs < rhs + cin);
        } else if (u.op == 15) {  // ALU_PASSB (MOVI)
          res = rhs;
        }
        if (u.rd != 0) gpr[u.rd] = res;
        if (u.wr_aux6) {
          aux6 = static_cast<uint8_t>((cf ? 1u : 0u) | ((res == 0) ? 2u : 0u));
        }
      } else if (u.cls == UOP_BRANCH) {
        if (u.op == 3) {  // DBT_TB_EXIT
          out_x8 = gpr[8]; out_x9 = gpr[9];
          return st;
        }
        if (u.aux_ctrl == 7) {  // BR_AUX_CC_NZ (reads aux6 ZF!)
          Check(u.rd_aux6, "DBT flag-branch asserts emit_rd_aux6_o==1");
          const bool zf = ((aux6 & 2u) != 0);
          if (!zf) {
            pc = static_cast<size_t>(static_cast<int64_t>(pc) + static_cast<int64_t>(u.imm) * 8);
          }
        }
      }
      (void)raw_rd; (void)raw_rs2;
    }
  }
  out_x8 = gpr[8]; out_x9 = gpr[9];
  return st;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  FeHarness h;
  h.Reset();

  // =========================================================================
  // Phase 0: Native RVA23 Linux/KVM Host (mode_key==0 -> 0-cycle bypass, ztso=0)
  // =========================================================================
  h.dut.mode_key_i = 0;
  h.dut.native_valid_i = 0xFu;
  for (int k = 0; k < 4; ++k) h.dut.native_insn_i[k] = 0x00000013u + k;
  h.dut.eval();
  Check(h.dut.native_bypass_o == 1, "Phase 0: native_bypass_o==1 at mode_key==0");
  Check(h.dut.ztso_en_o == 0, "Phase 0: ztso_en_o==0 at mode_key==0 (0% RVWMO penalty)");
  Check(h.dut.native_out_valid_o == 0xFu, "Phase 0: 4-wide native RVA23 0-cycle bypass active");
  Check(h.dut.emit_valid_o == 0, "Phase 0: Chimera emits 0 uops in native mode");
  h.dut.native_valid_i = 0;

  // =========================================================================
  // Phase 1: Hot-Load `ebpf_core_v1` (Docker XDP Firewall + seccomp-BPF)
  // =========================================================================
  h.LoadPack(
      "ebpf_core_v1", os_packs_data::ebpf_pack::kModeVal,
      os_packs_data::ebpf_pack::kPackHash, os_packs_data::ebpf_pack::kReqZtso,
      os_packs_data::ebpf_pack::kManifestSw0, os_packs_data::ebpf_pack::kManifestSw1,
      os_packs_data::ebpf_pack::kManifestSw2, os_packs_data::ebpf_pack::kManifestSw3,
      os_packs_data::ebpf_pack::kLutCtrlWord,
      os_packs_data::ebpf_pack::GetLutEntries(),
      os_packs_data::ebpf_pack::GetParseVmProg(),
      os_packs_data::ebpf_pack::GetTplEntries());
  const uint8_t ep1 = h.dut.decode_epoch_o;

  auto st_https = RunEbpfOnHw(h, os_packs_data::kXdpProg, os_packs_data::kPktHttps, 0x10000ULL);
  Check(!st_https.trapped_oob && st_https.ret_val == 2, "Phase 1A: XDP HTTPS(443) -> XDP_PASS(2)");
  Check(st_https.guarded_loads == 3, "Phase 1A: XDP executed 3 hardware-guarded packet loads");

  auto st_telnet = RunEbpfOnHw(h, os_packs_data::kXdpProg, os_packs_data::kPktTelnet, 0x10000ULL);
  Check(!st_telnet.trapped_oob && st_telnet.ret_val == 1, "Phase 1B: XDP Telnet(23) -> XDP_DROP(1)");

  auto st_oob = RunEbpfOnHw(h, os_packs_data::kXdpOobProg, os_packs_data::kPktHttps, 0x12000ULL);
  Check(st_oob.trapped_oob && st_oob.trap_code == FAULT_LINMEM_OOB,
        "Phase 1C: eBPF OOB packet read (60+8 > 64) hardware-trapped (code=24)");

  auto st_read = RunEbpfOnHw(h, os_packs_data::kSeccompProg, os_packs_data::kCtxRead, 0x14000ULL);
  Check(!st_read.trapped_oob && st_read.ret_val == 0x7FFF0000ULL,
        "Phase 1D: seccomp-BPF read(63) -> SECCOMP_RET_ALLOW(0x7FFF0000)");

  auto st_ptrace = RunEbpfOnHw(h, os_packs_data::kSeccompProg, os_packs_data::kCtxPtrace, 0x14000ULL);
  Check(!st_ptrace.trapped_oob && st_ptrace.ret_val == 0xFFFFFFFF80000000ULL,
        "Phase 1E: seccomp-BPF ptrace(117) -> SECCOMP_RET_KILL_PROCESS(0x80000000)");

  // =========================================================================
  // Phase 2: Live Hot-Switch (ZERO Reset!) to `dbt_tso_assist_v1` (QEMU-TCG DBT)
  // =========================================================================
  h.LoadPack(
      "dbt_tso_assist_v1", os_packs_data::dbt_pack::kModeVal,
      os_packs_data::dbt_pack::kPackHash, os_packs_data::dbt_pack::kReqZtso,
      os_packs_data::dbt_pack::kManifestSw0, os_packs_data::dbt_pack::kManifestSw1,
      os_packs_data::dbt_pack::kManifestSw2, os_packs_data::dbt_pack::kManifestSw3,
      os_packs_data::dbt_pack::kLutCtrlWord,
      os_packs_data::dbt_pack::GetLutEntries(),
      os_packs_data::dbt_pack::GetParseVmProg(),
      os_packs_data::dbt_pack::GetTplEntries());
  const uint8_t ep2 = h.dut.decode_epoch_o;
  Check(ep2 == static_cast<uint8_t>(ep1 + 1u), "Phase 2: decode_epoch incremented on live pack switch");

  std::vector<uint8_t> guest_ram(4096, 0);
  uint64_t x8 = 0, x9 = 0;
  const uint32_t duc_hits_before = h.dut.o_duc_hit_ctr_o;
  const uint32_t sb_before = h.dut.o_superblock_ctr_o;
  auto st_dbt = RunDbtOnHw(h, os_packs_data::kDbtProg, guest_ram, 0x20000ULL, 0, false, x8, x9);
  const uint32_t duc_hits_dbt = h.dut.o_duc_hit_ctr_o - duc_hits_before;
  const uint32_t sb_dbt = h.dut.o_superblock_ctr_o - sb_before;

  uint32_t lock_val = 0;
  uint64_t ram16_val = 0;
  std::memcpy(&lock_val, &guest_ram[0], 4);
  std::memcpy(&ram16_val, &guest_ram[16], 8);
  Check(!st_dbt.trapped_oob, "Phase 2A: DBT-TSO hot translation block completed without trap");
  Check(x8 == os_packs_data::kGoldenDbtX8 && x9 == os_packs_data::kGoldenDbtX9 &&
            ram16_val == os_packs_data::kGoldenDbtRam16 && lock_val == 1u,
        "Phase 2A: DBT 128-bit carry-chain aux6 + Ztso RAM + Zacas spinlock BIT-EXACT vs golden");
  Check(st_dbt.ztso_uops == 6, "Phase 2A: all 6 DBT memory/atomic uops enforced hardware emit_ztso_o==1");
  Check(st_dbt.wr_aux6_uops == 12 && st_dbt.rd_aux6_uops == 8,
        "Phase 2A: DBT hardware aux6 flag write/read counts exact (12 wr, 8 rd)");
  Check(duc_hits_dbt > 0 && sb_dbt > 0, "Phase 2A: Chimera-DuC cached & replayed DBT superblocks");

  // Intentional 32-bit wrap-around guest RAM store attack (0xFFFF_FFF8 + 16 -> 66-bit OOB!)
  uint64_t x8_oob = 0, x9_oob = 0;
  auto st_dbt_oob = RunDbtOnHw(h, os_packs_data::kDbtOobProg, guest_ram, 0x24000ULL,
                               0xFFFFFFF8ULL, true, x8_oob, x9_oob);
  Check(st_dbt_oob.trapped_oob && st_dbt_oob.trap_code == FAULT_LINMEM_OOB,
        "Phase 2B: DBT 32-bit wrap-around guest store (0xFFFFFFF8+16) hardware-trapped (code=24)");
  uint64_t ram16_after = 0;
  std::memcpy(&ram16_after, &guest_ram[16], 8);
  Check(ram16_after == os_packs_data::kGoldenDbtRam16, "Phase 2B: OOB store leaked 0 bytes to guest RAM");

  // =========================================================================
  // Phase 3: R16 Negative Control — Tampered Pack Hash Rejected, Active Intact
  // =========================================================================
  h.SendXcmd(XCMD_STAGE);
  h.SendCfg(CFG_MANIFEST, 0, 0, 0xDEAD0001CAFE0002ULL);  // pack_hash != verify_hash!
  h.SendCfg(CFG_MANIFEST, 0, 1, os_packs_data::dbt_pack::kManifestSw1);
  h.SendCfg(CFG_MANIFEST, 0, 2, os_packs_data::dbt_pack::kManifestSw2);
  h.SendCfg(CFG_MANIFEST, 0, 3, os_packs_data::dbt_pack::kManifestSw3);
  h.SendXcmd(XCMD_VALIDATE);
  Check(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == FAULT_CTRL_BAD_HASH,
        "Phase 3: Tampered pack hash rejected with FAULT_CTRL_BAD_HASH (13)");
  Check(h.dut.active_pack_hash_o == os_packs_data::dbt_pack::kPackHash && h.dut.ztso_en_o == 1,
        "Phase 3: Active dbt_tso_assist_v1 pack remains 100% intact after failed switch (R16)");

  // =========================================================================
  // Phase 4: Clean Return to Native RVA23 (mode_key==0 -> ztso=0, zero bleed)
  // =========================================================================
  h.dut.mode_key_i = 0;
  h.dut.native_valid_i = 0xFu;
  h.dut.eval();
  Check(h.dut.native_bypass_o == 1 && h.dut.ztso_en_o == 0 && h.dut.native_out_valid_o == 0xFu &&
            h.dut.emit_valid_o == 0,
        "Phase 4: Clean return to mode_key==0 native RVA23 (ztso=0, 0-cycle bypass, zero bleed)");

  std::cout << "[tb_chimera_v2_os_packs] checks=" << g_checks
            << " errors=" << g_errors
            << " cycles=" << h.cycles
            << " ebpf_uops=" << (st_https.uops + st_telnet.uops + st_read.uops + st_ptrace.uops)
            << " dbt_uops=" << st_dbt.uops
            << " dbt_ztso=" << st_dbt.ztso_uops
            << " dbt_aux6_wr=" << st_dbt.wr_aux6_uops
            << " dbt_aux6_rd=" << st_dbt.rd_aux6_uops
            << " dbt_duc_hits=" << duc_hits_dbt
            << " oob_traps=" << h.dut.o_oob_trap_ctr_o
            << " epoch=" << static_cast<int>(ep1) << "->" << static_cast<int>(ep2)
            << "\n";
  if (g_errors == 0) {
    std::cout << "[tb_chimera_v2_os_packs] PASS (Native RVA23 <-> Docker eBPF XDP/seccomp <-> QEMU-TCG DBT Ztso+aux6 + R16 negative control)\n";
    return 0;
  }
  return 1;
}
