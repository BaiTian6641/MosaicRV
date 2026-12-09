// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w24_moxor_l2_audit.cpp
// Comprehensive 64-Byte Full-Line Reference Regression & Real `w4_cluster_top`
// Coherence / RAS / AXI-Error / Compression Audit Suite (Wave 24 Track R9).
//
// Build Modes:
//   1. Bank Audit Mode (default, `-DBANK_DATA_WAYS=4` or `-DBANK_DATA_WAYS=2`):
//      Verifies `mosaic_l2_bank` with an independent 64-byte (8x64b distinct-
//      word) golden reference model across ALL 5 MoXOR-L2 bugs, 3- & 4-line
//      same-set STAR residency, `ZERO -> STAR16 -> STAR32 -> RAW` growing-line
//      re-encoding in both Normal & RAS modes, dirty-victim write-through &
//      ReleaseData slot reuse, and all 3 stale-scrub race cancellations.
//   2. Real Cluster Audit Mode (`-DAUDIT_MODE_CLUSTER` +
//      `-DMOSAIC_L2_CLUSTER_AUDIT_PORTS`):
//      Verifies real `w4_cluster_top` (`2` RISC-V application cores + real
//      `w4_chimera_mpu_tilelink_bridge` + 8-beat C-channel 512b assembler +
//      `mosaic_l2_coh_dir` + `mosaic_l2_bank` + external AXI4 slave) across:
//        C1. Cross-core latest 64B value & dirty writeback (both live RISC-V
//            core A-channel snoop drain/eviction AND 8-beat C-channel
//            ReleaseData assembly with C-channel stalls + ReleaseAck);
//        C2. Real-array MBIST fault-injection RAS recovery & error reporting
//            (dirty RAW w/ valid buddy, mirror-healed scrub 2nd read healed=0,
//            dirty RAW w/o buddy -> core access fault + sentinel fault, while
//            peer core's unrelated 64B line remains 100% intact);
//        C3. Downstream external AXI4 slave SLVERR & DECERR propagation to
//            requesting core (mcause=5 Load Access Fault) + clean recovery;
//        C4. Default 4:4 interleaved multi-core traffic across ZERO_0B,
//            STAR_XOR_16B, TPL_XOR_16B, STAR_XOR_32B, and RAW_64B, recording
//            actual line residency/misses, valid&&ready beat counts, and CE!
// ============================================================================

#include <verilated.h>

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <type_traits>
#include <unordered_map>
#include <vector>

#ifdef AUDIT_MODE_CLUSTER
#include "Vw4_cluster_top.h"
#ifndef CLUSTER_DATA_WAYS
#define CLUSTER_DATA_WAYS 4
#endif
#ifndef CLUSTER_SETS
#define CLUSTER_SETS 32
#endif
#else
#include "Vmoxor_bank.h"
#include "Vmoxor_bank___024root.h"
#ifndef BANK_DATA_WAYS
#define BANK_DATA_WAYS 4
#endif
#endif

double sc_time_stamp() { return 0.0; }

namespace {

static int g_pass = 0;
static int g_fail = 0;

#define AUDIT_CHECK(cond, msg, ...)                                           \
  do {                                                                        \
    if (cond) {                                                               \
      ++g_pass;                                                               \
    } else {                                                                  \
      ++g_fail;                                                               \
      std::fprintf(stderr, "  [FAIL:%d] " msg "\n", __LINE__, ##__VA_ARGS__); \
    }                                                                         \
  } while (0)

using Line64B = std::array<uint64_t, 8>;

static bool LinesEqual(const Line64B& a, const Line64B& b) {
  for (int i = 0; i < 8; ++i) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

static bool AllWordsDistinct(const Line64B& l) {
  for (int i = 0; i < 8; ++i) {
    for (int j = i + 1; j < 8; ++j) {
      if (l[i] == l[j]) return false;
    }
  }
  return true;
}

// Construct 64B lines with guaranteed 8 pairwise-distinct 64-bit words
static Line64B MakeZeroLine() {
  return {0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL};
}

// STAR_XOR_16B: words differ in byte lane `bpos` (0..7), all 8 words distinct!
static Line64B MakeStar16Line(uint64_t base64, uint8_t tag_byte, int bpos = 0) {
  Line64B l;
  const uint64_t lane_clear = ~(0xFFULL << (bpos * 8));
  const uint64_t clean_base = (base64 & lane_clear) | (0xA500000000000000ULL & lane_clear);
  for (int i = 0; i < 8; ++i) {
    uint64_t bval = static_cast<uint64_t>((tag_byte + i * 29 + 7) & 0xFFU);
    l[i] = clean_base ^ (bval << (bpos * 8));
  }
  return l;
}

// TPL_XOR_16B: 16-bit window [25:10] varies vs T64 template (spans 2 bytes -> not STAR16)
static Line64B MakePteTpl16Line(uint64_t t64_base, uint16_t seed16) {
  Line64B l;
  for (int i = 0; i < 8; ++i) {
    uint64_t d16 = static_cast<uint64_t>((seed16 + i * 0x0317U + 0x0105U) & 0xFFFFU);
    l[i] = t64_base ^ (d16 << 10);
  }
  return l;
}

// STAR_XOR_32B: 24-bit window [23:0] varies across all 3 bytes, all 8 words distinct!
static Line64B MakeStar32Line(uint64_t hi40, uint32_t seed24) {
  Line64B l;
  const uint64_t base = (hi40 & 0xFFFFFFFFFF000000ULL);
  for (int i = 0; i < 8; ++i) {
    uint32_t d24 = ((seed24 + static_cast<uint32_t>(i + 1) * 0x132547U) & 0xFFFFFFU);
    if ((d24 & 0xFF0000U) == 0) d24 |= (static_cast<uint32_t>(i + 1) << 16);
    if ((d24 & 0x00FF00U) == 0) d24 |= (static_cast<uint32_t>(i + 3) << 8);
    if ((d24 & 0x0000FFU) == 0) d24 |= static_cast<uint32_t>(i + 5);
    l[i] = base | static_cast<uint64_t>(d24);
  }
  return l;
}

// RAW_64B: high-entropy incompressible 64B line, all 8 64-bit words distinct!
static Line64B MakeRaw64Line(uint64_t seed) {
  Line64B l;
  uint64_t x = seed ^ 0x9E3779B97F4A7C15ULL;
  for (int i = 0; i < 8; ++i) {
    x ^= (x >> 30);
    x *= 0xBF58476D1CE4E5B9ULL;
    x ^= (x >> 27);
    x *= 0x94D049BB133111EBULL;
    x ^= (x >> 31);
    l[i] = x ^ (static_cast<uint64_t>(i + 1) * 0x0102030405060708ULL);
  }
  return l;
}

static inline void SetW512(uint32_t* dst, const Line64B& words) {
  for (int i = 0; i < 8; ++i) {
    dst[i * 2 + 0] = static_cast<uint32_t>(words[i] & 0xFFFFFFFFULL);
    dst[i * 2 + 1] = static_cast<uint32_t>(words[i] >> 32);
  }
}

// ============================================================================
// PART 1: STANDALONE BANK AUDIT (`mosaic_l2_bank`, 4:4 and 4:2)
// ============================================================================
#ifndef AUDIT_MODE_CLUSTER

static inline Line64B GetW512(const uint32_t* src) {
  Line64B words;
  for (int i = 0; i < 8; ++i) {
    words[i] = static_cast<uint64_t>(src[i * 2 + 0]) |
               (static_cast<uint64_t>(src[i * 2 + 1]) << 32);
  }
  return words;
}

template <typename T>
static inline void ClearWide(T& v) {
  std::memset(&v, 0, sizeof(v));
}

static inline void WriteBitsU64(uint32_t* words, int bit_off, int width, uint64_t val) {
  for (int b = 0; b < width; ++b) {
    int pos = bit_off + b;
    uint32_t mask = 1U << (pos & 31);
    if ((val >> b) & 1ULL) words[pos >> 5] |= mask;
    else                   words[pos >> 5] &= ~mask;
  }
}

static inline uint64_t ReadBitsU64(const uint32_t* words, int bit_off, int width) {
  uint64_t out = 0;
  for (int b = 0; b < width; ++b) {
    int pos = bit_off + b;
    if ((words[pos >> 5] >> (pos & 31)) & 1U) out |= (1ULL << b);
  }
  return out;
}

template <typename T>
static inline void SetField(T& port, int bit_off, int width, uint64_t val) {
  if constexpr (std::is_integral_v<T>) {
    uint64_t mask = (width == 64) ? ~0ULL : ((1ULL << width) - 1ULL);
    uint64_t cur  = static_cast<uint64_t>(port);
    cur &= ~(mask << bit_off);
    cur |= (val & mask) << bit_off;
    port = static_cast<T>(cur);
  } else {
    WriteBitsU64(reinterpret_cast<uint32_t*>(&port), bit_off, width, val);
  }
}

template <typename T>
static inline uint64_t GetField(const T& port, int bit_off, int width) {
  if constexpr (std::is_integral_v<T>) {
    uint64_t mask = (width == 64) ? ~0ULL : ((1ULL << width) - 1ULL);
    return (static_cast<uint64_t>(port) >> bit_off) & mask;
  } else {
    return ReadBitsU64(reinterpret_cast<const uint32_t*>(&port), bit_off, width);
  }
}

// Independent 64B-line golden reference memory + AXI4 slave model
// A pre-tagged historical bank can replay the same public input transactions.
// On that interface the marker is absent and all Puts look like ordinary stores.
template <typename Model>
static auto SetL1Writeback(Model& dut, unsigned mask, int) -> decltype(dut.tl_a_dirty_wb_i = mask, bool()) {
  dut.tl_a_dirty_wb_i = mask;
  return true;
}
template <typename Model>
static bool SetL1Writeback(Model&, unsigned, long) { return false; }

template <typename Model>
static auto SetDeniedWriteback(Model& dut, unsigned mask, int) -> decltype(dut.tl_a_deny_dirty_wb_i = mask, bool()) {
  const bool enabled = !*Verilated::commandArgsPlusMatch("w26_tie_off_dirty_deny");
  dut.tl_a_deny_dirty_wb_i = enabled ? mask : 0;
  return enabled;
}
template <typename Model>
static bool SetDeniedWriteback(Model&, unsigned, long) { return false; }

struct BankAxiHarness {
  Vmoxor_bank dut;
  std::unordered_map<uint64_t, Line64B> dram_lines;
  std::unordered_map<uint64_t, Line64B> ref_lines; // Independent architectural truth!

  bool     r_act        = false;
  uint64_t r_base       = 0;
  int      r_beat       = 0;
  uint64_t aw_addr      = 0;
  int      w_beat       = 0;
  bool     b_pending    = false;
  bool     hold_b       = false;
  bool     hold_r       = false;

  // Programmable AXI fault injection
  bool     inj_r_err    = false;
  int      inj_r_beat   = -1; // -1 = all beats, 0..7 = specific beat
  uint8_t  inj_r_resp   = 2;  // 2 = SLVERR, 3 = DECERR
  bool     inj_b_err    = false;
  uint8_t  inj_b_resp   = 2;

  uint64_t ar_cnt       = 0;
  uint64_t aw_cnt       = 0;
  uint64_t r_err_beats  = 0;
  uint64_t b_err_cnt    = 0;

  bool     sticky_ras_uncorr = false;

  void InitLine(uint64_t pa, const Line64B& line) {
    uint64_t key = pa & ~63ULL;
    dram_lines[key] = line;
    ref_lines[key]  = line;
  }

  uint64_t GetDramWord(uint64_t pa) const {
    uint64_t key = pa & ~63ULL;
    auto it = dram_lines.find(key);
    if (it == dram_lines.end()) return 0xDEAD000000000000ULL | (pa & 0xFFFFULL);
    return it->second[(pa >> 3) & 7];
  }

  Line64B GetDramLine(uint64_t pa) const {
    uint64_t key = pa & ~63ULL;
    auto it = dram_lines.find(key);
    if (it == dram_lines.end()) return MakeZeroLine();
    return it->second;
  }

  void SetDramWord(uint64_t pa, uint64_t val) {
    uint64_t key = pa & ~63ULL;
    if (dram_lines.find(key) == dram_lines.end()) dram_lines[key] = MakeZeroLine();
    dram_lines[key][(pa >> 3) & 7] = val;
  }

  void Reset() {
    r_act = false;
    r_base = 0;
    r_beat = 0;
    aw_addr = 0;
    w_beat = 0;
    b_pending = false;
    hold_b = false;
    hold_r = false;
    SetL1Writeback(dut, 0, 0);
    SetDeniedWriteback(dut, 0, 0);
    inj_r_err = false;
    inj_r_beat = -1;
    inj_b_err = false;
    sticky_ras_uncorr = false;

    dut.rst_i = 1;
    dut.test_en_i = 0;
    dut.ras_mode_i = 0;
    dut.strict_dom_iso_i = 1;
    dut.const_lat_en_i = 1;
    dut.opt_local_tpl_en_i = 1;
    dut.pod_fused_en_i = 0;
    dut.pod_home_master_i = 0;
    dut.pod_mode_rebind_i = 0;
    dut.pod_rebind_owner_i = 0;
    dut.cmo_req_valid_i = 0;
    dut.cmo_req_all_i = 0;
    dut.cmo_req_op_i = 0;
    dut.cmo_req_pa_i = 0;
    dut.par_inj_err_i = 0;
    dut.tpl64_wr_valid_i = 0;
    dut.tpl64_wr_dom_i = 0;
    dut.tpl64_wr_idx_i = 0;
    dut.tpl64_wr_data_i = 0;
    dut.tpl512_wr_valid_i = 0;
    dut.tpl512_wr_dom_i = 0;
    dut.tpl512_wr_idx_i = 0;
    ClearWide(dut.tpl512_wr_data_i);
    dut.dom_flush_valid_i = 0;
    dut.dom_flush_id_i = 0;
    dut.barrier_req_valid_i = 0;
    dut.barrier_req_kind_i = 0;
    dut.barrier_req_ppn_i = 0;
    dut.barrier_req_pg16k_i = 0;
    dut.barrier_req_exec_i = 0;
    dut.ztso_snoop_busy_i = 0;

    dut.tl_a_valid_i = 0;
    ClearWide(dut.tl_a_opcode_i);
    ClearWide(dut.tl_a_param_i);
    ClearWide(dut.tl_a_size_i);
    ClearWide(dut.tl_a_source_i);
    ClearWide(dut.tl_a_addr_i);
    ClearWide(dut.tl_a_mask_i);
    ClearWide(dut.tl_a_data_i);
    ClearWide(dut.tl_a_dom_i);
    dut.tl_a_pg16k_i = 0;
    dut.tl_a_cas_i = 0;
    ClearWide(dut.tl_a_cas_cmp_i);
    dut.tl_b_ready_i = 1;
    dut.tl_c_valid_i = 0;
    ClearWide(dut.tl_c_opcode_i);
    ClearWide(dut.tl_c_param_i);
    ClearWide(dut.tl_c_size_i);
    ClearWide(dut.tl_c_source_i);
    ClearWide(dut.tl_c_addr_i);
    ClearWide(dut.tl_c_line_i);
    ClearWide(dut.tl_c_dom_i);
    dut.tl_d_ready_i = 1;
    dut.tl_e_valid_i = 0;
    ClearWide(dut.tl_e_sink_i);

    dut.axi_arready_i = 1;
    dut.axi_rvalid_i = 0;
    dut.axi_rdata_i = 0;
    dut.axi_rresp_i = 0;
    dut.axi_rlast_i = 0;
    dut.axi_awready_i = 1;
    dut.axi_wready_i = 1;
    dut.axi_bvalid_i = 0;
    dut.axi_bresp_i = 0;

    dut.mbist_en_i = 0;
    dut.mbist_ce_i = 0;
    dut.mbist_we_i = 0;
    dut.mbist_sub_i = 0;
    dut.mbist_way_i = 0;
    dut.mbist_set_i = 0;
    ClearWide(dut.mbist_wdata_i);

    for (int i = 0; i < 4; ++i) {
      dut.clk_i = 0; dut.eval();
      dut.clk_i = 1; dut.eval();
    }
    dut.rst_i = 0;
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
  }

  void DriveAxiComb() {
    dut.axi_bvalid_i = b_pending && !hold_b;
    dut.axi_bresp_i  = (b_pending && inj_b_err) ? inj_b_resp : 0;
    if (r_act && !hold_r) {
      dut.axi_rvalid_i = 1;
      int widx = ((r_base >> 3) + r_beat) & 7;
      bool err_here = inj_r_err && (inj_r_beat < 0 || inj_r_beat == r_beat);
      dut.axi_rdata_i = err_here ? (0xBAD0BAD000000000ULL | static_cast<uint64_t>(r_beat))
                                 : GetDramWord((r_base & ~63ULL) + widx * 8);
      dut.axi_rresp_i = err_here ? inj_r_resp : 0;
      dut.axi_rlast_i = (r_beat == 7) ? 1 : 0;
    } else {
      dut.axi_rvalid_i = 0;
      dut.axi_rdata_i  = 0;
      dut.axi_rresp_i  = 0;
      dut.axi_rlast_i  = 0;
    }
  }

  void Step() {
    DriveAxiComb();
    dut.clk_i = 0;
    dut.eval();
    bool ar_fire = dut.axi_arvalid_o && dut.axi_arready_i;
    uint64_t ar_a = dut.axi_araddr_o;
    bool aw_fire = dut.axi_awvalid_o && dut.axi_awready_i;
    bool w_fire  = dut.axi_wvalid_o && dut.axi_wready_i;
    bool b_fire  = dut.axi_bvalid_i && dut.axi_bready_o;
    bool w_last  = dut.axi_wlast_o;
    uint64_t aw_v = dut.axi_awaddr_o;
    uint64_t wd_v = dut.axi_wdata_o;
    bool r_fire  = dut.axi_rvalid_i && dut.axi_rready_o;
    uint8_t r_rsp = dut.axi_rresp_i;
    uint8_t b_rsp = dut.axi_bresp_i;

    dut.clk_i = 1;
    dut.eval();

    if (dut.ras_uncorr_fault_o) sticky_ras_uncorr = true;
    if (b_fire) {
      b_pending = false;
      if (b_rsp != 0) ++b_err_cnt;
    }
    if (aw_fire) {
      aw_addr = aw_v;
      w_beat  = 0;
      ++aw_cnt;
    }
    if (w_fire) {
      if (!inj_b_err) {
        SetDramWord(aw_addr + 8ULL * w_beat, wd_v);
      }
      ++w_beat;
      if (w_last) b_pending = true;
    }
    if (ar_fire) {
      ++ar_cnt;
      r_act  = true;
      r_base = ar_a;
      r_beat = 0;
    } else if (r_fire) {
      if (r_rsp != 0) ++r_err_beats;
      if (r_beat == 7) r_act = false;
      else ++r_beat;
    }
  }

  void DrainWb(int max_cyc = 40) {
    for (int i = 0; i < max_cyc; ++i) {
      Step();
    }
  }

  void InjectMbistDbe(uint32_t set_idx, uint32_t dway, uint32_t sub_idx,
                      uint64_t flip_mask = 0x3ULL) {
    dut.mbist_en_i  = 1;
    dut.mbist_ce_i  = 1;
    dut.mbist_we_i  = 0;
    dut.mbist_sub_i = sub_idx;
    dut.mbist_way_i = dway;
    dut.mbist_set_i = set_idx;
    Step();
    uint64_t lo = GetField(dut.mbist_rdata_o, 0, 64) ^ flip_mask;
    uint64_t hi = GetField(dut.mbist_rdata_o, 64, 8);
    SetField(dut.mbist_wdata_i, 0, 64, lo);
    SetField(dut.mbist_wdata_i, 64, 8, hi);
    dut.mbist_we_i = 1;
    Step();
    dut.mbist_en_i = 0;
    dut.mbist_ce_i = 0;
    dut.mbist_we_i = 0;
    Step();
  }

  struct TxnRes {
    bool     ok       = false;
    int      lat      = -1;
    Line64B  line     = {};
    uint64_t word     = 0;
    uint8_t  d_opcode = 0;
    uint8_t  enc_mode = 0;
    uint8_t  beats    = 0;
    uint8_t  sink     = 0;
    uint8_t  max_ce   = 0;
    bool     denied   = false;
    bool     corrupt  = false;
    bool     healed   = false;
    bool     refetch  = false;
    bool     uncorr   = false;
    bool     fastlane = false;
  };

  TxnRes DoA(int master, uint64_t addr, uint8_t dom, uint8_t opcode = 4,
             uint8_t param = 0, uint64_t wdata = 0, uint8_t mask = 0xFF,
             bool auto_e_ack = true, bool service_peer_probe = false,
             const Line64B* peer_dirty_line = nullptr) {
    TxnRes res;
    bool a_sent = false;
    int cyc = 0;
    for (unsigned elapsed = 0; elapsed < 320 && cyc < 160; ++elapsed) {
      if (!a_sent) {
        dut.tl_a_valid_i = (1U << master);
        SetField(dut.tl_a_opcode_i, master * 3, 3, opcode);
        SetField(dut.tl_a_param_i,  master * 3, 3, param);
        SetField(dut.tl_a_size_i,   master * 3, 3, (opcode == 6 || opcode == 7) ? 6 : 3);
        SetField(dut.tl_a_source_i, master * 4, 4, 1 + master);
        SetField(dut.tl_a_addr_i,   master * 48, 48, addr);
        SetField(dut.tl_a_mask_i,   master * 8, 8, mask);
        SetField(dut.tl_a_data_i,   master * 64, 64, wdata);
        SetField(dut.tl_a_dom_i,    master * 2, 2, dom);
      } else {
        dut.tl_a_valid_i = 0;
      }
      DriveAxiComb();
      dut.clk_i = 0;
      dut.eval();
      bool a_fire = !a_sent && ((dut.tl_a_ready_o >> master) & 1U);
      bool d_fire = a_sent && dut.tl_d_valid_o && dut.tl_d_ready_i && (dut.tl_d_master_o == master) &&
                    (dut.tl_d_opcode_o != 6);
      bool probe = service_peer_probe && dut.tl_b_valid_o && dut.tl_b_ready_i;
      bool ack = service_peer_probe && (dut.tl_c_valid_i & dut.tl_c_ready_o);
      const unsigned target = dut.tl_b_master_o;
      const uint64_t probe_addr = dut.tl_b_addr_o;
      const unsigned probe_source = dut.tl_b_source_o;
      const unsigned probe_param = dut.tl_b_param_o;
      if (a_sent) {
        res.max_ce |= static_cast<uint8_t>(dut.data_subbank_ce_o);
      }
      if (d_fire) {
        res.ok       = true;
        res.d_opcode = dut.tl_d_opcode_o;
        res.enc_mode = dut.tl_d_enc_mode_o;
        res.beats    = dut.tl_d_link_beats_o;
        res.sink     = dut.tl_d_sink_o;
        res.denied   = dut.tl_d_denied_o != 0;
        res.corrupt  = dut.tl_d_corrupt_o != 0;
        res.word     = dut.tl_d_data_o;
        res.line     = GetW512(reinterpret_cast<const uint32_t*>(&dut.tl_d_line_o));
      }
      Step();
      if (ack) dut.tl_c_valid_i = 0;
      if (probe) {
        dut.tl_c_valid_i = 1U << target;
        SetField(dut.tl_c_opcode_i, target * 3, 3, peer_dirty_line ? 5 : 4);
        SetField(dut.tl_c_param_i, target * 3, 3, peer_dirty_line ? (probe_param == 2 ? 1 : 0) : 5);
        SetField(dut.tl_c_size_i, target * 3, 3, 6);
        SetField(dut.tl_c_source_i, target * 4, 4, probe_source);
        SetField(dut.tl_c_addr_i, target * 48, 48, probe_addr);
        if (peer_dirty_line)
          SetW512(reinterpret_cast<uint32_t*>(&dut.tl_c_line_i) + target * 16, *peer_dirty_line);
      }
      if (dut.ras_mbu_healed_o)   res.healed   = true;
      if (dut.ras_refetch_o)      res.refetch  = true;
      if (dut.ras_uncorr_fault_o) res.uncorr   = true;
      if (dut.pod_fastlane_hit_o) res.fastlane = true;
      if (a_sent || a_fire) ++cyc;
      if (a_fire) a_sent = true;
      if (d_fire) {
        res.lat = cyc;
        break;
      }
    }
    dut.tl_a_valid_i = 0;
    if (res.ok && auto_e_ack && (opcode == 6 || opcode == 7)) {
      dut.tl_e_valid_i = (1U << master);
      SetField(dut.tl_e_sink_i, master * 4, 4, res.sink);
      Step();
      dut.tl_e_valid_i = 0;
    }
    Step();
    return res;
  }

  bool SendReleaseData(int master, uint64_t addr, uint8_t dom, const Line64B& new_line) {
    bool c_accepted = false;
    bool d_acked    = false;
    for (int i = 0; i < 40 && !c_accepted; ++i) {
      dut.tl_c_valid_i = (1U << master);
      SetField(dut.tl_c_opcode_i, master * 3, 3, 7); // OP_C_RELEASE_DATA
      SetField(dut.tl_c_param_i,  master * 3, 3, 1); // TtoN
      SetField(dut.tl_c_size_i,   master * 3, 3, 6); // 64B
      SetField(dut.tl_c_source_i, master * 4, 4, 2 + master);
      SetField(dut.tl_c_addr_i,   master * 48, 48, addr);
      SetField(dut.tl_c_dom_i,    master * 2, 2, dom);
      SetW512(reinterpret_cast<uint32_t*>(&dut.tl_c_line_i) + master * 16, new_line);
      DriveAxiComb();
      dut.clk_i = 0;
      dut.eval();
      if ((dut.tl_c_ready_o >> master) & 1U) c_accepted = true;
      if (dut.tl_d_valid_o && dut.tl_d_opcode_o == 6 && dut.tl_d_master_o == master) d_acked = true;
      Step();
    }
    dut.tl_c_valid_i = 0;
    for (int i = 0; i < 30 && !d_acked; ++i) {
      DriveAxiComb();
      dut.clk_i = 0;
      dut.eval();
      if (dut.tl_d_valid_o && dut.tl_d_opcode_o == 6 && dut.tl_d_master_o == master) d_acked = true;
      Step();
    }
    if (c_accepted && d_acked && !inj_b_err) {
      ref_lines[addr & ~63ULL] = new_line;
    }
    DrainWb(25);
    return c_accepted && d_acked;
  }
};

#include "moxor_l2_writeback_cases.h"

// Stop on the actual D handshake, before the next idle edge can retire a scrub.
// Read the pending owner's identity from the simulated bank without forcing it.
static bool ReadToPendingScrub(BankAxiHarness& h, uint64_t pa, unsigned dom,
                               const Line64B& expected) {
  h.dut.tl_a_valid_i = 1;
  SetField(h.dut.tl_a_opcode_i, 0, 3, 4);
  SetField(h.dut.tl_a_param_i, 0, 3, 0);
  SetField(h.dut.tl_a_size_i, 0, 3, 3);
  SetField(h.dut.tl_a_source_i, 0, 4, 1);
  SetField(h.dut.tl_a_addr_i, 0, 48, pa);
  SetField(h.dut.tl_a_mask_i, 0, 8, 0xff);
  SetField(h.dut.tl_a_dom_i, 0, 2, dom);
  bool sent = false;
  for (unsigned i = 0; i < 80; ++i) {
    EvaluateBank(h);
    bool a_fire = (h.dut.tl_a_ready_o & h.dut.tl_a_valid_i & 1) != 0;
    bool d_fire = sent && h.dut.tl_d_valid_o && h.dut.tl_d_ready_i &&
                  h.dut.tl_d_master_o == 0 && h.dut.tl_d_opcode_o == 1;
    bool good = d_fire && !h.dut.tl_d_denied_o && !h.dut.tl_d_corrupt_o &&
                LinesEqual(GetW512(reinterpret_cast<const uint32_t*>(&h.dut.tl_d_line_o)), expected);
    h.Step();
    if (a_fire) {
      sent = true;
      h.dut.tl_a_valid_i = 0;
    }
    if (d_fire) {
      const auto* q = h.dut.rootp;
      return good && h.dut.ras_mbu_healed_o && q->mosaic_l2_bank__DOT__scrub_pend_q &&
             q->mosaic_l2_bank__DOT__scrub_dom_q == dom &&
             q->mosaic_l2_bank__DOT__scrub_set_q == ((pa >> 6) & 15) &&
             q->mosaic_l2_bank__DOT__scrub_tag_q == (pa >> 10);
    }
  }
  h.dut.tl_a_valid_i = 0;
  return false;
}

static void RunFullBankAuditSuite() {
  std::printf("========================================================================\n");
  std::printf(" MoXOR-L2 64B Full-Line Bank Audit (TAG_WAYS=4, DATA_WAYS=%d)\n", BANK_DATA_WAYS);
  std::printf("========================================================================\n");

  BankAxiHarness h;
  RunWritebackContainmentCases();

  // --------------------------------------------------------------------------
  // B0: Baseline Sanity (Write-Once Template, ZERO_0B, TPL_XOR_16B, Fast-Lane)
  // --------------------------------------------------------------------------
  h.Reset();
  const uint64_t kPteBase = 0x00000000200000CFULL;
  h.dut.tpl64_wr_valid_i = 1;
  h.dut.tpl64_wr_dom_i   = 0;
  h.dut.tpl64_wr_idx_i   = 0;
  h.dut.tpl64_wr_data_i  = kPteBase;
  h.Step();
  h.dut.tpl64_wr_data_i  = 0xBADBADBADBADBAD0ULL;
  h.dut.clk_i = 0; h.dut.eval();
  AUDIT_CHECK(h.dut.tpl_wr_reject_o == 1, "B0: T64 write-once immutability enforced");
  h.dut.tpl64_wr_valid_i = 0;
  h.Step();

  const Line64B zero_l = MakeZeroLine();
  const Line64B pte_l  = MakePteTpl16Line(kPteBase, 0x0240U);
  const Line64B star_l = MakeStar16Line(0xFFFFFFC080041200ULL, 0x11U, 0);
  const Line64B raw_l  = MakeRaw64Line(0x1111222233334444ULL);
  AUDIT_CHECK(AllWordsDistinct(pte_l) && AllWordsDistinct(star_l) && AllWordsDistinct(raw_l),
              "B0: All non-zero reference lines have 8 distinct 64-bit words");

  h.InitLine(0x0000ULL, zero_l);
  h.InitLine(0x0040ULL, pte_l);
  h.InitLine(0x0080ULL, raw_l);
  h.InitLine(0x00C0ULL, star_l);

  auto z_fill = h.DoA(0, 0x0000ULL, 0);
  auto z_hit  = h.DoA(0, 0x0000ULL, 0);
  AUDIT_CHECK(z_fill.ok && z_hit.ok && z_hit.enc_mode == 0 && z_hit.beats == 1 &&
              z_hit.max_ce == 0 && LinesEqual(z_hit.line, zero_l),
              "B0: ZERO_0B hit (mode=%u beats=%u CE=0x%02x)", z_hit.enc_mode, z_hit.beats, z_hit.max_ce);

  auto p_fill = h.DoA(0, 0x0040ULL, 0);
  auto p_hit  = h.DoA(0, 0x0040ULL, 0);
  AUDIT_CHECK(p_fill.ok && p_hit.ok && p_hit.enc_mode == 2 && p_hit.beats == 2 &&
              p_hit.max_ce == 0x03 && LinesEqual(p_hit.line, pte_l),
              "B0: TPL_XOR_16B 64B bit-exact (mode=%u beats=%u CE=0x%02x)",
              p_hit.enc_mode, p_hit.beats, p_hit.max_ce);

  h.dut.pod_fused_en_i    = 1;
  h.dut.pod_home_master_i = 0;
  auto s_fill = h.DoA(0, 0x00C0ULL, 0);
  auto s_hit  = h.DoA(0, 0x00C0ULL, 0);
  h.dut.pod_fused_en_i    = 0;
  AUDIT_CHECK(s_fill.ok && s_hit.ok && s_hit.enc_mode == 1 && s_hit.beats == 2 &&
              s_hit.fastlane && s_hit.lat < p_hit.lat && LinesEqual(s_hit.line, star_l),
              "B0: Pod-Elastic 3c fast-lane 64B bit-exact (lat=%d vs %d)", s_hit.lat, p_hit.lat);

  // --------------------------------------------------------------------------
  // B1 (Bug 1): ReleaseData & ProbeAckData Dedicated Way Lookup & Arbitration
  // --------------------------------------------------------------------------
  {
    h.Reset();
    const uint64_t kA = 0x1000ULL; // set 0
    const uint64_t kB = 0x1400ULL; // set 0 (same set!)
    const uint64_t kC = 0x1800ULL; // set 0
    const Line64B la     = MakeStar16Line(0x1000000000001100ULL, 0x10U, 0);
    const Line64B lb     = MakeStar16Line(0x2200000000002200ULL, 0x30U, 1);
    const Line64B lc     = MakeStar16Line(0x3300000000003300ULL, 0x50U, 2);
    const Line64B la_rel = MakeStar16Line(0x4400000000004400ULL, 0x70U, 3);
    const Line64B la_pa1 = MakeRaw64Line(0x5555666677778888ULL);
    const Line64B la_pa2 = MakeStar32Line(0x6600000000000000ULL, 0x123456U);
    AUDIT_CHECK(AllWordsDistinct(la) && AllWordsDistinct(lb) &&
                AllWordsDistinct(la_rel) && AllWordsDistinct(la_pa1) && AllWordsDistinct(la_pa2),
                "B1: All 8 words distinct in A, B, A_rel, A_pa1, A_pa2");

    h.InitLine(kA, la);
    h.InitLine(kB, lb);
    h.InitLine(kC, lc);

    // 1a. Master 0 acquires A (NtoT), Channel A then looks up same-set B, then Master 0 sends ReleaseData(A -> la_rel)
    auto acq_a = h.DoA(0, kA, 0, 6, 1);
    auto rd_b0 = h.DoA(0, kB, 0, 4, 0);
    AUDIT_CHECK(acq_a.ok && LinesEqual(acq_a.line, la) && rd_b0.ok && LinesEqual(rd_b0.line, lb),
                "B1a: Initial Acquire(A) and Get(B) match 64B ref");

    bool rel_ok = h.SendReleaseData(0, kA, 0, la_rel);
    AUDIT_CHECK(rel_ok && LinesEqual(h.GetDramLine(kA), la_rel),
                "B1a: ReleaseData(A) acked and wrote all 8 words to AXI DRAM");

    uint64_t ar0 = h.ar_cnt;
    auto rd_a1   = h.DoA(0, kA, 0, 4, 0);
    auto rd_b1   = h.DoA(0, kB, 0, 4, 0);
    AUDIT_CHECK(rd_a1.ok && LinesEqual(rd_a1.line, la_rel) &&
                rd_b1.ok && LinesEqual(rd_b1.line, lb) && (h.ar_cnt == ar0),
                "B1a: Re-read A returns new 64B A_rel & re-read B returns exact 64B B (0 misses)");

    // 1b. Solicited ProbeAckData on cross-master probe (Master 0 holds Trunk on A; Master 1 reads A while B is last looked up)
    auto acq_a_m0 = h.DoA(0, kA, 0, 6, 1);
    auto touch_b  = h.DoA(0, kB, 0, 4, 0);
    AUDIT_CHECK(acq_a_m0.ok && touch_b.ok, "B1b: Master 0 re-acquired A and looked up B");

    // Issue Master 1 Get(A); respond to TL-B Probe on Master 0 with ProbeAckData(la_pa1)
    bool a1_sent = false, b_seen = false, c_sent = false, d1_done = false;
    Line64B m1_got = {};
    for (int cyc = 0; cyc < 80 && !d1_done; ++cyc) {
      h.dut.tl_a_valid_i = a1_sent ? 0 : (1U << 1);
      if (!a1_sent) {
        SetField(h.dut.tl_a_opcode_i, 1 * 3, 3, 4);
        SetField(h.dut.tl_a_param_i,  1 * 3, 3, 0);
        SetField(h.dut.tl_a_size_i,   1 * 3, 3, 3);
        SetField(h.dut.tl_a_source_i, 1 * 4, 4, 5);
        SetField(h.dut.tl_a_addr_i,   1 * 48, 48, kA);
        SetField(h.dut.tl_a_mask_i,   1 * 8, 8, 0xFF);
        SetField(h.dut.tl_a_dom_i,    1 * 2, 2, 0);
      }
      if (b_seen && !c_sent) {
        h.dut.tl_c_valid_i = 1U << 0;
        SetField(h.dut.tl_c_opcode_i, 0, 3, 5); // OP_C_PROBE_ACK_DATA
        SetField(h.dut.tl_c_param_i,  0, 3, 1); // TtoB
        SetField(h.dut.tl_c_size_i,   0, 3, 6);
        SetField(h.dut.tl_c_source_i, 0, 4, 1);
        SetField(h.dut.tl_c_addr_i,   0, 48, kA);
        SetField(h.dut.tl_c_dom_i,    0, 2, 0);
        SetW512(reinterpret_cast<uint32_t*>(&h.dut.tl_c_line_i), la_pa1);
      } else {
        h.dut.tl_c_valid_i = 0;
      }
      h.DriveAxiComb();
      h.dut.clk_i = 0;
      h.dut.eval();
      if (!a1_sent && ((h.dut.tl_a_ready_o >> 1) & 1U)) a1_sent = true;
      if (h.dut.tl_b_valid_o && h.dut.tl_b_master_o == 0) b_seen = true;
      if (b_seen && !c_sent && (h.dut.tl_c_ready_o & 1U)) {
        c_sent = true;
        h.ref_lines[kA] = la_pa1;
      }
      if (a1_sent && h.dut.tl_d_valid_o && h.dut.tl_d_master_o == 1) {
        d1_done = true;
        m1_got  = GetW512(reinterpret_cast<const uint32_t*>(&h.dut.tl_d_line_o));
      }
      h.Step();
    }
    h.dut.tl_a_valid_i = 0;
    h.dut.tl_c_valid_i = 0;
    h.DrainWb(20);
    auto rd_a_after_pa1 = h.DoA(0, kA, 0, 4, 0);
    auto rd_b_after_pa1 = h.DoA(0, kB, 0, 4, 0);
    AUDIT_CHECK(b_seen && c_sent && d1_done && LinesEqual(m1_got, la_pa1) &&
                LinesEqual(h.GetDramLine(kA), la_pa1) &&
                LinesEqual(rd_a_after_pa1.line, la_pa1) &&
                LinesEqual(rd_b_after_pa1.line, lb),
                "B1b: Solicited ProbeAckData updated exact A way without clobbering B");

    // 1c. Concurrent SRAM port arbitration: inject unsolicited ProbeAckData(C -> lc) while Channel A is mid-read on B!
    bool b_req_accepted = false, c_arb_accepted = false, b_rsp_done = false;
    Line64B b_concurrent_got = {};
    const Line64B lc_new = MakeStar32Line(0x7700000000000000ULL, 0x654321U);
    for (int cyc = 0; cyc < 50 && !b_rsp_done; ++cyc) {
      h.dut.tl_a_valid_i = b_req_accepted ? 0 : 1U;
      if (!b_req_accepted) {
        SetField(h.dut.tl_a_opcode_i, 0, 3, 4);
        SetField(h.dut.tl_a_size_i,   0, 3, 3);
        SetField(h.dut.tl_a_source_i, 0, 4, 1);
        SetField(h.dut.tl_a_addr_i,   0, 48, kB);
        SetField(h.dut.tl_a_mask_i,   0, 8, 0xFF);
      }
      // Inject C-channel ProbeAckData on the cycle RIGHT AFTER Channel A enters ST_TAG_DIR/ST_DATA_RD!
      if (b_req_accepted && !c_arb_accepted) {
        h.dut.tl_c_valid_i = (1U << 1);
        SetField(h.dut.tl_c_opcode_i, 1 * 3, 3, 5); // ProbeAckData
        SetField(h.dut.tl_c_param_i,  1 * 3, 3, 0);
        SetField(h.dut.tl_c_size_i,   1 * 3, 3, 6);
        SetField(h.dut.tl_c_addr_i,   1 * 48, 48, kC);
        SetW512(reinterpret_cast<uint32_t*>(&h.dut.tl_c_line_i) + 16, lc_new);
      } else {
        h.dut.tl_c_valid_i = 0;
      }
      h.DriveAxiComb();
      h.dut.clk_i = 0;
      h.dut.eval();
      if (!b_req_accepted && (h.dut.tl_a_ready_o & 1U)) b_req_accepted = true;
      if (b_req_accepted && !c_arb_accepted && ((h.dut.tl_c_ready_o >> 1) & 1U)) {
        c_arb_accepted = true;
        h.ref_lines[kC] = lc_new;
      }
      if (b_req_accepted && h.dut.tl_d_valid_o && h.dut.tl_d_master_o == 0) {
        b_rsp_done = true;
        b_concurrent_got = GetW512(reinterpret_cast<const uint32_t*>(&h.dut.tl_d_line_o));
      }
      h.Step();
    }
    h.dut.tl_c_valid_i = 0;
    h.DrainWb(25);
    auto rd_c_conc = h.DoA(0, kC, 0, 4, 0);
    auto rd_b_conc = h.DoA(0, kB, 0, 4, 0);
    AUDIT_CHECK(c_arb_accepted && b_rsp_done && LinesEqual(b_concurrent_got, lb) &&
                LinesEqual(rd_c_conc.line, lc_new) && LinesEqual(rd_b_conc.line, lb),
                "B1c: Concurrent C ProbeAckData + A read SRAM port arbitration clean");
  }

  // --------------------------------------------------------------------------
  // B2 (Bug 2): Dirty RAW Authentic Buddy Provenance (All 4 Cases a/b/c/d)
  // --------------------------------------------------------------------------
  {
    const uint64_t kDirtyA = 0x1000ULL; // set 0
    const uint64_t kOtherB = 0x1040ULL; // set 1 (overwrites mshr_line_q!)
    const Line64B raw_a1 = MakeRaw64Line(0xCAFEBABE11223344ULL);
    const Line64B other_b = MakeStar16Line(0x2200000000002200ULL, 0x22U, 0);

    // Case 2a: Valid authentic buddy heals exact A (healed=1, refetch=0), then scrub -> 2nd read healed=0!
    h.Reset();
    h.dut.ras_mode_i = 1;
    h.InitLine(kDirtyA, raw_a1);
    h.InitLine(kOtherB, other_b);
    auto fill_da = h.DoA(0, kDirtyA, 0, 6, 1); // AcquireBlock NtoT -> dirty RAW_64B + buddy in dway 1
    auto fill_ob = h.DoA(0, kOtherB, 0, 4, 0); // Unrelated refill overwrites mshr_line_q!
    h.InjectMbistDbe(0, 0, 0, 0x3ULL);         // Corrupt primary dway 0 of set 0
    auto heal_da = h.DoA(0, kDirtyA, 0, 4, 0);
    h.DrainWb(5);
    auto post_scrub_da = h.DoA(0, kDirtyA, 0, 4, 0);
    AUDIT_CHECK(fill_da.ok && fill_ob.ok && heal_da.ok &&
                heal_da.healed && !heal_da.refetch && !heal_da.uncorr &&
                !heal_da.denied && !heal_da.corrupt &&
                LinesEqual(heal_da.line, raw_a1) &&
                post_scrub_da.ok && !post_scrub_da.healed && LinesEqual(post_scrub_da.line, raw_a1),
                "B2a: Valid authentic buddy healed exact 64B dirty RAW A (healed=1, refetch=0 -> 2nd healed=0)");

    // Case 2b: Buddy evicted/replaced -> dirty A reports ras_uncorr_fault_o=1 + denied=1 + corrupt=1!
    h.Reset();
    h.dut.ras_mode_i = 1;
    h.InitLine(kDirtyA, raw_a1);
    const Line64B raw_ev1 = MakeRaw64Line(0x777788889999AAAAULL);
    h.InitLine(0x1400ULL, raw_ev1); // Same set 0! Second dirty RAW_64B replaces/evicts A's buddy!
    auto f_a = h.DoA(0, kDirtyA, 0, 6, 1);
    auto f_e = h.DoA(0, 0x1400ULL, 0, 6, 1);
    h.InjectMbistDbe(0, 0, 0, 0x3ULL); // Corrupt A's primary dway 0
    uint64_t ar_b2b = h.ar_cnt;
    auto uncorr_ev = h.DoA(0, kDirtyA, 0, 4, 0);
    AUDIT_CHECK(f_a.ok && f_e.ok && uncorr_ev.ok &&
                !uncorr_ev.healed && !uncorr_ev.refetch && uncorr_ev.uncorr &&
                uncorr_ev.denied && uncorr_ev.corrupt && (h.ar_cnt == ar_b2b) &&
                LinesEqual(uncorr_ev.line, MakeZeroLine()),
                "B2b: Evicted/replaced buddy -> dirty RAW A reports uncorr=1 denied=1 corrupt=1 (0 refetch)");

    // Case 2c: Buddy invalidated (toggle ras_mode=0 + overwrite word 0 to v2 + ras_mode=1) -> uncorrectable!
    h.Reset();
    h.dut.ras_mode_i = 1;
    h.InitLine(kDirtyA, raw_a1);
    h.DoA(0, kDirtyA, 0, 6, 1); // Installs v1 + buddy(v1) in dway 1
    h.dut.ras_mode_i = 0;       // Invalidates buddy!
    h.DoA(0, kDirtyA, 0, 0, 0, raw_a1[0] ^ 0xFFULL, 0xFF); // Update word 0 -> v2 without buddy
    h.DrainWb(20);
    h.dut.ras_mode_i = 1;
    // Mark dirty in RAS mode? Even better: test direct ras_mode=0->1 invalidation on AcquireBlock line!
    h.Reset();
    h.dut.ras_mode_i = 1;
    h.InitLine(kDirtyA, raw_a1);
    h.DoA(0, kDirtyA, 0, 6, 1); // Dirty RAW_64B with buddy
    h.dut.ras_mode_i = 0;
    h.Step();                   // Clears buddy_valid_q while dirty A stays resident in dway 0!
    h.dut.ras_mode_i = 1;
    h.Step();
    h.InjectMbistDbe(0, 0, 0, 0x3ULL);
    auto uncorr_inv = h.DoA(0, kDirtyA, 0, 4, 0);
    AUDIT_CHECK(uncorr_inv.ok && !uncorr_inv.healed && !uncorr_inv.refetch &&
                uncorr_inv.uncorr && uncorr_inv.denied && uncorr_inv.corrupt &&
                LinesEqual(uncorr_inv.line, MakeZeroLine()),
                "B2c: Invalidated buddy -> dirty RAW A reports uncorr=1 denied=1 corrupt=1");

    // Case 2d: Buddy ALSO corrupted via MBIST -> uncorrectable!
    h.Reset();
    h.dut.ras_mode_i = 1;
    h.InitLine(kDirtyA, raw_a1);
    h.DoA(0, kDirtyA, 0, 6, 1);        // Primary in dway 0, buddy in dway 1
    h.InjectMbistDbe(0, 0, 0, 0x3ULL); // Corrupt primary dway 0
    h.InjectMbistDbe(0, 1, 2, 0x6ULL); // Corrupt buddy dway 1!
    auto uncorr_both = h.DoA(0, kDirtyA, 0, 4, 0);
    AUDIT_CHECK(uncorr_both.ok && !uncorr_both.healed && !uncorr_both.refetch &&
                uncorr_both.uncorr && uncorr_both.denied && uncorr_both.corrupt &&
                LinesEqual(uncorr_both.line, MakeZeroLine()),
                "B2d: Corrupted primary + corrupted buddy -> dirty RAW A reports uncorr=1 denied=1 corrupt=1");
  }

  // --------------------------------------------------------------------------
  // B3 (Bug 3): AXI SLVERR & DECERR Across First/Middle/Last Beats + BRESP
  // --------------------------------------------------------------------------
  {
    const int kBeats[3]    = {0, 3, 7};
    const uint8_t kResps[2] = {2, 3}; // 2=SLVERR, 3=DECERR

    for (int is_refetch = 0; is_refetch < 2; ++is_refetch) {
      for (int ri = 0; ri < 2; ++ri) {
        for (int bi = 0; bi < 3; ++bi) {
          h.Reset();
          h.dut.ras_mode_i = 1;
          const uint64_t pa = 0x2000ULL + static_cast<uint64_t>((is_refetch * 6 + ri * 3 + bi) * 64);
          const Line64B exp_line = MakeRaw64Line(0x30000ULL + pa);
          h.InitLine(pa, exp_line);

          if (is_refetch) {
            auto warm = h.DoA(0, pa, 0, 4, 0);
            AUDIT_CHECK(warm.ok && LinesEqual(warm.line, exp_line), "B3: Warm clean RAW line");
            uint32_t set_idx = (pa >> 6) & 0xFU;
            h.InjectMbistDbe(set_idx, 0, 0, 0x3ULL);
          }

          h.inj_r_err  = true;
          h.inj_r_beat = kBeats[bi];
          h.inj_r_resp = kResps[ri];
          uint64_t r_err_before = h.r_err_beats;
          auto err_rsp = h.DoA(0, pa, 0, 4, 0);
          h.inj_r_err  = false;

          uint64_t ar_before_retry = h.ar_cnt;
          auto clean_rsp = h.DoA(0, pa, 0, 4, 0);

          AUDIT_CHECK(err_rsp.ok && (is_refetch ? err_rsp.refetch : true) &&
                      (h.r_err_beats == r_err_before + 1) &&
                      err_rsp.denied && err_rsp.corrupt &&
                      LinesEqual(err_rsp.line, MakeZeroLine()) &&
                      (h.ar_cnt == ar_before_retry + 1) &&
                      clean_rsp.ok && !clean_rsp.denied && !clean_rsp.corrupt &&
                      LinesEqual(clean_rsp.line, exp_line),
                      "B3: is_refetch=%d resp=%u beat=%d denied/corrupt & clean recovery PASS",
                      is_refetch, kResps[ri], kBeats[bi]);
        }
      }
    }

    // Writeback BRESP SLVERR (2'b10) & DECERR (2'b11) on PutFull + ReleaseData
    for (uint8_t bresp_code : {uint8_t(2), uint8_t(3)}) {
      h.Reset();
      const uint64_t pa_wb = 0x3000ULL;
      const Line64B init_wb = MakeRaw64Line(0x9988776655443322ULL);
      h.InitLine(pa_wb, init_wb);
      h.DoA(0, pa_wb, 0, 4, 0);

      // Synchronous PutFull write-through BRESP error -> denied=1 & tag invalidated
      h.inj_b_err  = true;
      h.inj_b_resp = bresp_code;
      auto put_err = h.DoA(0, pa_wb, 0, 0, 0, 0xDEAD123456789ABCULL, 0xFF);
      h.inj_b_err  = false;
      uint64_t ar_wb = h.ar_cnt;
      auto reread_wb = h.DoA(0, pa_wb, 0, 4, 0);
      AUDIT_CHECK(put_err.ok && put_err.denied && !put_err.corrupt &&
                  (h.ar_cnt == ar_wb + 1) && LinesEqual(reread_wb.line, init_wb),
                  "B3: Synchronous PutFull AXI BRESP=%u propagated denied=1 & invalidated failed tag",
                  bresp_code);

      // Asynchronous ReleaseData writeback BRESP error -> flags ras_uncorr_fault_o
      h.sticky_ras_uncorr = false;
      h.inj_b_err  = true;
      h.inj_b_resp = bresp_code;
      const Line64B rel_wb = MakeStar16Line(0x7777000000001100ULL, 0x44U, 0);
      bool rel_done = h.SendReleaseData(0, pa_wb, 0, rel_wb);
      h.inj_b_err  = false;
      AUDIT_CHECK(rel_done && h.sticky_ras_uncorr,
                  "B3: Asynchronous ReleaseData AXI BRESP=%u flagged ras_uncorr_fault_o", bresp_code);
    }
  }

  // --------------------------------------------------------------------------
  // B4 (Bug 4): 4:4 & 4:2 Same-Set Residency, Growing Line & Eviction Suite
  // --------------------------------------------------------------------------
  {
    h.Reset();
    const uint64_t kS0 = 0x4000ULL;
    const uint64_t kS1 = 0x4400ULL;
    const uint64_t kS2 = 0x4800ULL;
    const uint64_t kS3 = 0x4C00ULL;
    const Line64B l0 = MakeStar16Line(0x1000000000001100ULL, 0x11U, 0);
    const Line64B l1 = MakeStar16Line(0x2200000000002200ULL, 0x22U, 1);
    const Line64B l2 = MakeStar16Line(0x3300000000003300ULL, 0x33U, 2);
    const Line64B l3 = MakeStar16Line(0x4400000000004400ULL, 0x44U, 3);

    h.InitLine(kS0, l0);
    h.InitLine(kS1, l1);
    h.InitLine(kS2, l2);
    h.InitLine(kS3, l3);

    // 4a. 3 same-set STAR_XOR_16B lines (and 4th!) — ZERO misses & ZERO aliasing in BOTH 4:4 and 4:2!
    h.DoA(0, kS0, 0);
    h.DoA(0, kS1, 0);
    h.DoA(0, kS2, 0);
    uint64_t ar_3star = h.ar_cnt;
    auto c0 = h.DoA(0, kS0, 0);
    auto c1 = h.DoA(0, kS1, 0);
    auto c2 = h.DoA(0, kS2, 0);
    AUDIT_CHECK((h.ar_cnt == ar_3star) &&
                LinesEqual(c0.line, l0) && LinesEqual(c1.line, l1) && LinesEqual(c2.line, l2),
                "B4a: 3 same-set STAR_XOR_16B lines 100%% resident (0 misses) on 4:%d", BANK_DATA_WAYS);

    h.DoA(0, kS3, 0);
    uint64_t ar_4star = h.ar_cnt;
    auto d0 = h.DoA(0, kS0, 0);
    auto d1 = h.DoA(0, kS1, 0);
    auto d2 = h.DoA(0, kS2, 0);
    auto d3 = h.DoA(0, kS3, 0);
    AUDIT_CHECK((h.ar_cnt == ar_4star) &&
                LinesEqual(d0.line, l0) && LinesEqual(d1.line, l1) &&
                LinesEqual(d2.line, l2) && LinesEqual(d3.line, l3),
                "B4a: All 4 same-set STAR_XOR_16B lines simultaneously resident (0 misses) on 4:%d!",
                BANK_DATA_WAYS);

    // 4b. Same-set ZERO_0B -> STAR16 -> STAR32 -> RAW_64B re-encoding, eviction & readback (Normal + RAS)
    for (int ras = 0; ras < 2; ++ras) {
      h.Reset();
      h.dut.ras_mode_i = ras;
      const Line64B g_zero   = MakeZeroLine();
      const Line64B g_star16 = MakeStar16Line(0x5500000000005500ULL, 0x19U, 0);
      const Line64B g_star32 = MakeStar32Line(0x6600000000000000ULL, 0x2468ACU);
      const Line64B g_raw64  = MakeRaw64Line(0x7777666655554444ULL + ras);

      h.InitLine(kS0, g_zero);
      h.InitLine(kS1, l1);
      h.InitLine(kS2, l2);

      // Populate S0 (ZERO_0B), S1 (STAR16), S2 (STAR16) in the same set
      h.DoA(0, kS0, 0);
      h.DoA(0, kS1, 0);
      h.DoA(0, kS2, 0);

      // Grow S0 -> STAR16 via ReleaseData, verify S0, S1, S2
      AUDIT_CHECK(h.SendReleaseData(0, kS0, 0, g_star16), "B4b: Grow ZERO->STAR16");
      AUDIT_CHECK(LinesEqual(h.DoA(0, kS0, 0).line, g_star16) &&
                  LinesEqual(h.DoA(0, kS1, 0).line, l1) &&
                  LinesEqual(h.DoA(0, kS2, 0).line, l2),
                  "B4b(ras=%d): After ZERO->STAR16 all 3 lines match 64B ref", ras);

      // Grow S0 -> STAR32 via ReleaseData, verify S0, S1, S2
      AUDIT_CHECK(h.SendReleaseData(0, kS0, 0, g_star32), "B4b: Grow STAR16->STAR32");
      AUDIT_CHECK(LinesEqual(h.DoA(0, kS0, 0).line, g_star32) &&
                  LinesEqual(h.DoA(0, kS1, 0).line, l1) &&
                  LinesEqual(h.DoA(0, kS2, 0).line, l2),
                  "B4b(ras=%d): After STAR16->STAR32 all 3 lines match 64B ref", ras);

      // Grow S0 -> RAW_64B via ReleaseData (in 4:2, cleanly evicts S2 sharing dway 0; in 4:4, 0 evictions!)
      AUDIT_CHECK(h.SendReleaseData(0, kS0, 0, g_raw64), "B4b: Grow STAR32->RAW64");
      uint64_t ar_pre_chk = h.ar_cnt;
      auto r_s0 = h.DoA(0, kS0, 0);
      auto r_s1 = h.DoA(0, kS1, 0);
      auto r_s2 = h.DoA(0, kS2, 0);
      uint64_t grow_misses = h.ar_cnt - ar_pre_chk;
      AUDIT_CHECK(LinesEqual(r_s0.line, g_raw64) &&
                  LinesEqual(r_s1.line, l1) &&
                  LinesEqual(r_s2.line, l2),
                  "B4b(ras=%d): After STAR32->RAW64 all 3 lines match 64B ref (misses=%llu)",
                  ras, static_cast<unsigned long long>(grow_misses));
      if (BANK_DATA_WAYS == 4) {
        AUDIT_CHECK(grow_misses == 0, "B4b(4:4, ras=%d): 0 misses across 3 lines after RAW64 growth", ras);
      }
    }

    // 4c. 5 same-set RAW_64B lines with PutFull modifications + capacity eviction + ReleaseData reuse
    h.Reset();
    std::array<uint64_t, 5> raw_pas = {0x5000ULL, 0x5400ULL, 0x5800ULL, 0x5C00ULL, 0x6000ULL};
    for (size_t i = 0; i < raw_pas.size(); ++i) {
      Line64B rl = MakeRaw64Line(0xABCDEF0000ULL + i * 97ULL);
      h.InitLine(raw_pas[i], rl);
      h.DoA(0, raw_pas[i], 0, 4, 0);
      uint64_t new_w3 = rl[3] ^ (0x5A5A5A5A00000000ULL | (i + 1));
      h.DoA(0, raw_pas[i] + 24ULL, 0, 0, 0, new_w3, 0xFF); // PutFull on word 3
      h.ref_lines[raw_pas[i]][3] = new_w3;
      h.DrainWb(20);
    }
    for (size_t i = 0; i < raw_pas.size(); ++i) {
      auto got = h.DoA(0, raw_pas[i], 0, 4, 0);
      AUDIT_CHECK(got.ok && LinesEqual(got.line, h.ref_lines[raw_pas[i]]),
                  "B4c: Post-eviction 64B readback of modified same-set line %zu exact", i);
    }
  }

  // --------------------------------------------------------------------------
  // B5 (Bug 5): Mirror-Healed SRAM Scrub & All 3 Stale-Scrub Race Cancellations
  // --------------------------------------------------------------------------
  {
    h.Reset();
    h.dut.tpl64_wr_valid_i = 1;
    h.dut.tpl64_wr_dom_i   = 0;
    h.dut.tpl64_wr_idx_i   = 0;
    h.dut.tpl64_wr_data_i  = kPteBase;
    h.Step();
    h.dut.tpl64_wr_valid_i = 0;
    h.dut.ras_mode_i       = 1;

    // 5a. Corrupt H0 (sub-banks 0..3) of mirrored TPL_XOR_16B, then H1 (sub-banks 4..7) of STAR_XOR_32B
    const uint64_t kMir0 = 0x0140ULL; // set 5
    const uint64_t kMir1 = 0x0180ULL; // set 6
    const Line64B mir_l0 = MakePteTpl16Line(kPteBase, 0x0777U);
    const Line64B mir_l1 = MakeStar32Line(0x8800000000000000ULL, 0x765432U);
    h.InitLine(kMir0, mir_l0);
    h.InitLine(kMir1, mir_l1);
    h.DoA(0, kMir0, 0);
    h.DoA(0, kMir1, 0);

    for (uint32_t sb = 0; sb < 4; ++sb) h.InjectMbistDbe(5, 0, sb, 0x3ULL);
    for (uint32_t sb = 4; sb < 8; ++sb) h.InjectMbistDbe(6, 0, sb, 0x5ULL);

    auto h0_r1 = h.DoA(0, kMir0, 0);
    auto h0_r2 = h.DoA(0, kMir0, 0);
    auto h1_r1 = h.DoA(0, kMir1, 0);
    auto h1_r2 = h.DoA(0, kMir1, 0);
    AUDIT_CHECK(h0_r1.healed && !h0_r2.healed &&
                LinesEqual(h0_r1.line, mir_l0) && LinesEqual(h0_r2.line, mir_l0),
                "B5a: H0 256b MBU 1st read healed=1 -> scrub -> 2nd read healed=0");
    AUDIT_CHECK(h1_r1.healed && !h1_r2.healed &&
                LinesEqual(h1_r1.line, mir_l1) && LinesEqual(h1_r2.line, mir_l1),
                "B5a: H1 256b MBU 1st read healed=1 -> scrub -> 2nd read healed=0");

    // Observe a pending scrub at a particular physical tag before presenting
    // the conflicting transaction. A final-data-only check can pass via AXI.
    const uint64_t scrub_pa = 0x0140;
    const auto victim = MakeStar16Line(0x5412345800000000ULL, 0x37, 0);
    const auto replacement = MakeStar16Line(0x91234abc00000000ULL, 0x55, 1);
    {
      h.Reset();
      h.dut.ras_mode_i = 1;
      h.InitLine(scrub_pa, victim);
      const auto owner = h.DoA(0, scrub_pa, 0, 6, 1);
      for (unsigned sb = 0; sb < 4; ++sb) h.InjectMbistDbe(5, 0, sb);
      const bool pending = ReadToPendingScrub(h, scrub_pa, 0, victim);
      DriveDirtyC(h, 7, scrub_pa, replacement);  // The real owner releases its full line.
      EvaluateBank(h);
      const auto* q = h.dut.rootp;
      const bool overlap = q->mosaic_l2_bank__DOT__scrub_pend_q &&
                           (h.dut.tl_c_valid_i & h.dut.tl_c_ready_o & 1) &&
                           q->mosaic_l2_bank__DOT__c_dirty_write_c &&
                           q->mosaic_l2_bank__DOT__c_target_tway_c == q->mosaic_l2_bank__DOT__scrub_tway_q &&
                           !q->mosaic_l2_bank__DOT__scrub_exec_c;
      h.Step();
      h.dut.tl_c_valid_i = 0;
      EvaluateBank(h);
      const bool cleared = !q->mosaic_l2_bank__DOT__scrub_pend_q;
      const bool ack = h.dut.tl_d_valid_o && h.dut.tl_d_opcode_o == 6 && h.dut.tl_d_master_o == 0;
      h.DrainWb(30);
      const auto ar_before = h.ar_cnt;
      const auto peer = h.DoA(1, scrub_pa, 0, 4, 0, 0, 0xff, true, true);
      AUDIT_CHECK(owner.ok && !owner.denied && pending && overlap && cleared && ack,
                  "B5b: pending scrub lost its exact tag on the owner's ReleaseData handshake");
      AUDIT_CHECK(peer.ok && !peer.denied && !peer.corrupt && h.ar_cnt == ar_before &&
                  LinesEqual(peer.line, replacement) && LinesEqual(h.GetDramLine(scrub_pa), replacement),
                  "B5b: peer hit exact newer 64B without AXI refill");
    }
    {
      h.Reset();
      h.dut.ras_mode_i = 1;
      h.InitLine(scrub_pa, victim);
      h.DoA(0, scrub_pa, 0);
      // ZERO lines occupy the remaining tags without evicting the physical
      // mirrored victim. The next full-line install must replace its tag.
      for (unsigned i = 1; i < 4; ++i) {
        const auto other = scrub_pa + i * 0x400;
        h.InitLine(other, MakeZeroLine());
        h.DoA(0, other, 0);
      }
      for (unsigned sb = 0; sb < 4; ++sb) h.InjectMbistDbe(5, 0, sb);
      const bool pending = ReadToPendingScrub(h, scrub_pa, 0, victim);
      const uint64_t base = scrub_pa + 0x1000;
      std::array<Line64B, 4> replacements;
      for (unsigned k = 0; k < replacements.size(); ++k) {
        replacements[k] = MakeRaw64Line(0xe0000 + k);
        h.InitLine(base + k * 0x400, MakeRaw64Line(0xb0000 + k));
      }
      DriveDirtyC(h, 5, base, replacements[0]);
      EvaluateBank(h);
      const auto* q = h.dut.rootp;
      const unsigned tw = q->mosaic_l2_bank__DOT__scrub_tway_q;
      const bool replacement_fires = (h.dut.tl_c_ready_o & h.dut.tl_c_valid_i & 1) &&
          q->mosaic_l2_bank__DOT__scrub_pend_q && !q->mosaic_l2_bank__DOT__scrub_exec_c &&
          q->mosaic_l2_bank__DOT__c_dirty_write_c &&
          (q->mosaic_l2_bank__DOT__c_target_tway_c == tw ||
           (q->mosaic_l2_bank__DOT__wr_evict_tways_c & (1U << tw)));
      h.Step();
      h.dut.tl_c_valid_i = 0;
      AUDIT_CHECK(pending && replacement_fires && !q->mosaic_l2_bank__DOT__scrub_pend_q,
                  "B5c: replacement of the pending scrub's physical owner cancelled the scrub");
      bool accepted = replacement_fires;
      for (unsigned k = 1; k < replacements.size(); ++k)
        accepted &= AcceptDirtyC(h, 5, base + k * 0x400, replacements[k]);
      h.DrainWb(45);
      bool backing_ok = true;
      for (unsigned k = 0; k < replacements.size(); ++k)
        backing_ok &= LinesEqual(h.GetDramLine(base + k * 0x400), replacements[k]);
      AUDIT_CHECK(accepted && backing_ok, "B5c: all four accepted replacements updated distinct backing values");
      // Check the newest resident first. Earlier RAWs may legitimately miss in 4:2.
      for (int k = 3; k >= 0; --k) {
        const auto ar_before = h.ar_cnt;
        const auto read = h.DoA(0, base + k * 0x400, 0);
        AUDIT_CHECK(read.ok && !read.denied && !read.corrupt && LinesEqual(read.line, replacements[k]) &&
                    (k != 3 || h.ar_cnt == ar_before), "B5c: replacement %d returned exact 64B", k);
      }
    }
    {
      h.Reset();
      h.dut.ras_mode_i = 1;
      h.InitLine(scrub_pa, victim);
      h.DoA(0, scrub_pa, 1);
      for (unsigned sb = 0; sb < 4; ++sb) h.InjectMbistDbe(5, 0, sb);
      const bool pending = ReadToPendingScrub(h, scrub_pa, 1, victim);
      h.dut.dom_flush_valid_i = 1;
      h.dut.dom_flush_id_i = 1;
      EvaluateBank(h);
      const auto* q = h.dut.rootp;
      const bool overlap = q->mosaic_l2_bank__DOT__scrub_pend_q && !q->mosaic_l2_bank__DOT__scrub_exec_c;
      h.Step();
      h.dut.dom_flush_valid_i = 0;
      const bool cleared = !q->mosaic_l2_bank__DOT__scrub_pend_q;
      h.InitLine(scrub_pa, replacement);
      const auto ar_before = h.ar_cnt;
      const auto after = h.DoA(0, scrub_pa, 1);
      AUDIT_CHECK(pending && overlap && cleared && after.ok && !after.denied && !after.corrupt &&
                  h.ar_cnt == ar_before + 1 && LinesEqual(after.line, replacement),
                  "B5d: matching domain flush suppressed scrub, cleared pending, forced exact refill");
    }
  }
}

#else // AUDIT_MODE_CLUSTER

// ============================================================================
// PART 2: REAL `w4_cluster_top` MULTI-CORE COHERENCE, RAS & AXI ERROR AUDIT
// ============================================================================
constexpr uint64_t kRamBase = 0x80000000ULL;
constexpr uint64_t kRamSize = 0x00200000ULL; // 2 MiB backing RAM

constexpr uint32_t X0 = 0, T0 = 5, T1 = 6, T2 = 7, S0 = 8, S1 = 9,
                   A0 = 10, A1 = 11, A2 = 12, A3 = 13, T3 = 28, T4 = 29;
constexpr uint32_t kCsrMtvec   = 0x305;
constexpr uint32_t kCsrMepc    = 0x341;
constexpr uint32_t kCsrMcause  = 0x342;
constexpr uint32_t kCsrMhartid = 0xF14;

// Uncacheable SoC MMIO addresses (bypass L1D & L2 completely!)
constexpr uint32_t kPlicPending0   = 0x0C001000U;
constexpr uint32_t kClusterCsrBase = 0x10020000U; // +0x60..+0x78 = MAILBOX0..3

class Rv64Asm {
 public:
  explicit Rv64Asm(uint64_t base) : base_(base) {}
  uint64_t Pc() const { return base_ + words_.size() * 4ULL; }
  size_t Count() const { return words_.size(); }
  void Emit(uint32_t w) { words_.push_back(w); }
  void Patch(size_t idx, uint32_t w) { words_[idx] = w; }

  static uint32_t Lui(uint32_t rd, uint32_t imm20) {
    return ((imm20 & 0xFFFFFU) << 12) | (rd << 7) | 0x37U;
  }
  static uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (rd << 7) | 0x13U;
  }
  static uint32_t Andi(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (7U << 12) | (rd << 7) | 0x13U;
  }
  static uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh) {
    return ((sh & 0x3FU) << 20) | (rs1 << 15) | (1U << 12) | (rd << 7) | 0x13U;
  }
  static uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh) {
    return ((sh & 0x3FU) << 20) | (rs1 << 15) | (5U << 12) | (rd << 7) | 0x13U;
  }
  static uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    return (rs2 << 20) | (rs1 << 15) | (6U << 12) | (rd << 7) | 0x33U;
  }
  static uint32_t Lwu(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (6U << 12) | (rd << 7) | 0x03U;
  }
  static uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm12) {
    return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) | (rs1 << 15) | (3U << 12) | (rd << 7) | 0x03U;
  }
  static uint32_t Sd(uint32_t rs1, uint32_t rs2, int32_t imm12) {
    uint32_t u = static_cast<uint32_t>(imm12) & 0xFFFU;
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (3U << 12) | ((u & 0x1FU) << 7) | 0x23U;
  }
  static uint32_t BType(uint32_t f3, uint32_t rs1, uint32_t rs2, int32_t off) {
    uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 12) & 1U) << 31) | (((u >> 5) & 0x3FU) << 25) |
           (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
           (((u >> 1) & 0xFU) << 8) | (((u >> 11) & 1U) << 7) | 0x63U;
  }
  static uint32_t Beq(uint32_t rs1, uint32_t rs2, int32_t off) { return BType(0U, rs1, rs2, off); }
  static uint32_t Bne(uint32_t rs1, uint32_t rs2, int32_t off) { return BType(1U, rs1, rs2, off); }
  static uint32_t Jal(uint32_t rd, int32_t off) {
    uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 20) & 1U) << 31) | (((u >> 1) & 0x3FFU) << 21) |
           (((u >> 11) & 1U) << 20) | (((u >> 12) & 0xFFU) << 12) | (rd << 7) | 0x6FU;
  }
  static uint32_t FenceRwRw() { return 0x0330000FU; }
  static uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
    return ((csr & 0xFFFU) << 20) | (rs1 << 15) | (1U << 12) | (rd << 7) | 0x73U;
  }
  static uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) {
    return ((csr & 0xFFFU) << 20) | (rs1 << 15) | (2U << 12) | (rd << 7) | 0x73U;
  }
  static uint32_t Mret() { return 0x30200073U; }
  static uint32_t Nop()  { return Addi(X0, X0, 0); }

  void EmitLi32(uint32_t rd, uint32_t val) {
    uint32_t hi = ((val + 0x800U) >> 12) & 0xFFFFFU;
    int32_t  lo = static_cast<int32_t>(val & 0xFFFU);
    if (lo >= 0x800) lo -= 0x1000;
    if (hi != 0U) {
      Emit(Lui(rd, hi));
      if (lo != 0) Emit(Addi(rd, rd, lo));
    } else {
      Emit(Addi(rd, X0, lo));
    }
  }
  void EmitLiU32(uint32_t rd, uint32_t val) {
    EmitLi32(rd, val);
    if ((val & 0x80000000U) != 0U) {
      Emit(Slli(rd, rd, 32));
      Emit(Srli(rd, rd, 32));
    }
  }
  void EmitLi64(uint32_t rd, uint32_t tmp, uint64_t val) {
    uint32_t hi32 = static_cast<uint32_t>(val >> 32);
    uint32_t lo32 = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
    if (hi32 == 0U) {
      EmitLiU32(rd, lo32);
      return;
    }
    EmitLi32(rd, hi32);
    Emit(Slli(rd, rd, 32));
    if (lo32 != 0U) {
      EmitLiU32(tmp, lo32);
      Emit(Or(rd, rd, tmp));
    }
  }
  void WriteToRam(std::vector<uint8_t>& ram) const {
    for (size_t i = 0; i < words_.size(); ++i) {
      size_t off = static_cast<size_t>((base_ - kRamBase) + i * 4ULL);
      uint32_t w = words_[i];
      ram[off + 0] = static_cast<uint8_t>(w & 0xFFU);
      ram[off + 1] = static_cast<uint8_t>((w >> 8) & 0xFFU);
      ram[off + 2] = static_cast<uint8_t>((w >> 16) & 0xFFU);
      ram[off + 3] = static_cast<uint8_t>((w >> 24) & 0xFFU);
    }
  }

 private:
  uint64_t base_;
  std::vector<uint32_t> words_;
};

// Bank hash matching mosaic_l2_coh_dir.sv for NUM_BANKS=2: bank = pa[6] ^ pa[12] ^ pa[18]
static inline uint32_t ClusterBank2(uint64_t pa) {
  return static_cast<uint32_t>(((pa >> 6) ^ (pa >> 12) ^ (pa >> 18)) & 1ULL);
}
static inline uint32_t ClusterSet(uint64_t pa) {
  return static_cast<uint32_t>((pa >> 6) & (CLUSTER_SETS - 1U));
}

struct RetirePoint {
  uint64_t pc = 0;
  unsigned visits = 0;
  void Sample(uint64_t retired_pc) {
    if (pc && retired_pc == pc) ++visits;
  }
};

// The archived marker-aware cluster predates this read-only audit pin.
template <typename Model>
static auto DeniedDirtyMask(const Model& dut, int) -> decltype(dut.tlc_deny_dirty_wb_obs_o) {
  return dut.tlc_deny_dirty_wb_obs_o;
}
template <typename Model>
static unsigned DeniedDirtyMask(const Model&, long) { return 0; }

struct SecondDirtyLine {
  uint64_t pa = 0;
  unsigned puts = 0, tagged = 0, denied = 0, word_mask = 0;
  unsigned ar = 0, ar_after_x_error = 0, aw = 0, w = 0, b = 0;
  unsigned cycle = 0, first_b_error = 0, first_clamp = 0, first_put = 0;
  RetirePoint first_fault, first_ok, owner_done, peer_new, peer_bad;
  bool Matches(uint64_t addr) const { return pa && (addr & ~63ULL) == pa; }
};

struct ClusterAuditHarness {
  std::unique_ptr<Vw4_cluster_top> dut;
  std::vector<uint8_t> mem;

  bool     rd_active = false;
  uint8_t  rd_id     = 0;
  uint64_t rd_addr   = 0;
  uint8_t  rd_len    = 0;
  uint8_t  rd_burst  = 0;
  uint8_t  rd_beat   = 0;

  bool     wr_aw_got = false;
  bool     wr_b_pend = false;
  uint8_t  wr_id     = 0;
  uint64_t wr_addr   = 0;
  uint8_t  wr_burst  = 0;
  uint8_t  wr_beat   = 0;

  // Address-selective AXI read error injection
  bool     inj_err_en   = false;
  uint64_t inj_err_line = 0;
  uint8_t  inj_err_beat = 0;
  uint8_t  inj_err_resp = 2;
  uint64_t r_err_beats  = 0;
  uint64_t ar_cnt       = 0;
  uint64_t aw_cnt       = 0;

  bool watch_writeback = false;
  uint64_t watched_line = 0;
  uint8_t write_response = 0;
  unsigned b_delay = 0, b_delay_left = 0;
  unsigned watched_ar = 0, watched_aw = 0, watched_w = 0, watched_b = 0;
  unsigned good_writes_before_error = 0, failed_b = 0, ar_after_failed_b = 0;
  unsigned owner_puts = 0, tagged_owner_puts = 0, owner_put_word_mask = 0;
  unsigned release_data_beats = 0, probe_data_beats = 0;
  uint64_t trap_loop_pc = 0;
  unsigned trap_loop_retires = 0;
  uint64_t old_loop_pc = 0;
  unsigned old_loop_retires = 0;
  SecondDirtyLine second;

  bool Watched(uint64_t pa) const {
    return watch_writeback && (pa & ~63ULL) == watched_line;
  }

  uint8_t TargetBresp() const {
    return Watched(wr_addr) && watched_b >= good_writes_before_error ? write_response : 0;
  }

  // Live L2 telemetry accumulators
  bool     seen_healed  = false;
  bool     seen_refetch = false;
  bool     seen_uncorr  = false;
  uint64_t tl_d_handshakes = 0;
  uint64_t tl_d_folded_beats_sum = 0;
  uint8_t  obs_ce_by_mode[8] = {};
  uint64_t obs_mode_cnt[8]   = {};
  uint64_t c_beat_fires[2]   = {0, 0};
  uint64_t rel_ack_fires[2]  = {0, 0};

  ClusterAuditHarness() : dut(std::make_unique<Vw4_cluster_top>()), mem(kRamSize, 0) {}

  void WriteLine(uint64_t pa, const Line64B& l) {
    uint64_t base = (pa & ~63ULL) - kRamBase;
    for (int w = 0; w < 8; ++w) {
      uint64_t v = l[w];
      for (int b = 0; b < 8; ++b) {
        mem[base + w * 8 + b] = static_cast<uint8_t>((v >> (b * 8)) & 0xFFU);
      }
    }
  }

  Line64B ReadLine(uint64_t pa) const {
    Line64B l;
    uint64_t base = (pa & ~63ULL) - kRamBase;
    for (int w = 0; w < 8; ++w) {
      uint64_t v = 0;
      for (int b = 0; b < 8; ++b) {
        v |= static_cast<uint64_t>(mem[base + w * 8 + b]) << (b * 8);
      }
      l[w] = v;
    }
    return l;
  }

  uint64_t ReadWord64(uint64_t addr) const {
    uint64_t a = addr & ~7ULL;
    if (a < kRamBase || (a - kRamBase) + 8ULL > mem.size()) return 0ULL;
    size_t off = static_cast<size_t>(a - kRamBase);
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    return v;
  }

  void WriteWord64(uint64_t addr, uint64_t data, uint8_t strb) {
    uint64_t a = addr & ~7ULL;
    if (a < kRamBase || (a - kRamBase) + 8ULL > mem.size()) return;
    size_t off = static_cast<size_t>(a - kRamBase);
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1U) mem[off + i] = static_cast<uint8_t>((data >> (8 * i)) & 0xFFU);
    }
  }

  static uint64_t BeatAddr(uint64_t base_addr, uint8_t burst, uint8_t beat) {
    if (burst == 2U) {
      uint64_t line = base_addr & ~63ULL;
      uint64_t word = ((base_addr >> 3) + beat) & 7ULL;
      return line | (word << 3);
    }
    return (base_addr & ~7ULL) + static_cast<uint64_t>(beat) * 8ULL;
  }

  void ClearStats() {
    seen_healed = false;
    seen_refetch = false;
    seen_uncorr = false;
    tl_d_handshakes = 0;
    tl_d_folded_beats_sum = 0;
    std::memset(obs_ce_by_mode, 0, sizeof(obs_ce_by_mode));
    std::memset(obs_mode_cnt, 0, sizeof(obs_mode_cnt));
    c_beat_fires[0] = c_beat_fires[1] = 0;
    rel_ack_fires[0] = rel_ack_fires[1] = 0;
  }

  void DriveComb() {
    dut->m_axi_arready_i = rd_active ? 0 : 1;
    dut->m_axi_rvalid_i  = rd_active ? 1 : 0;
    dut->m_axi_rid_i     = rd_id;
    bool err_here = rd_active && inj_err_en &&
                    ((rd_addr & ~63ULL) == (inj_err_line & ~63ULL)) &&
                    (rd_beat == inj_err_beat);
    dut->m_axi_rdata_i   = !rd_active ? 0ULL :
                           (err_here ? 0xDEADBAD0DEADBAD0ULL
                                     : ReadWord64(BeatAddr(rd_addr, rd_burst, rd_beat)));
    dut->m_axi_rresp_i   = err_here ? inj_err_resp : 0;
    dut->m_axi_rlast_i   = (rd_active && (rd_beat == rd_len)) ? 1 : 0;

    dut->m_axi_awready_i = (!wr_aw_got && !wr_b_pend) ? 1 : 0;
    dut->m_axi_wready_i  = (wr_aw_got && !wr_b_pend) ? 1 : 0;
    dut->m_axi_bvalid_i  = wr_b_pend && b_delay_left == 0;
    dut->m_axi_bid_i     = wr_id;
    dut->m_axi_bresp_i   = TargetBresp();
  }

  void Step() {
    DriveComb();
    dut->clk_i = 0;
    dut->eval();

    bool ar_f = !rd_active && dut->m_axi_arvalid_o && dut->m_axi_arready_i;
    uint8_t ar_id = dut->m_axi_arid_o;
    uint64_t ar_a = dut->m_axi_araddr_o;
    uint8_t ar_l  = dut->m_axi_arlen_o;
    uint8_t ar_b  = dut->m_axi_arburst_o;
    bool r_f      = rd_active && dut->m_axi_rvalid_i && dut->m_axi_rready_o;
    uint8_t r_rsp = dut->m_axi_rresp_i;

    bool aw_f     = !wr_aw_got && !wr_b_pend && dut->m_axi_awvalid_o && dut->m_axi_awready_i;
    uint8_t aw_id = dut->m_axi_awid_o;
    uint64_t aw_a = dut->m_axi_awaddr_o;
    uint8_t aw_b  = dut->m_axi_awburst_o;
    bool w_f      = wr_aw_got && !wr_b_pend && dut->m_axi_wvalid_o && dut->m_axi_wready_i;
    uint64_t w_d  = dut->m_axi_wdata_o;
    uint8_t w_s   = dut->m_axi_wstrb_o;
    bool w_last   = dut->m_axi_wlast_o;
    bool b_f      = wr_b_pend && dut->m_axi_bvalid_i && dut->m_axi_bready_o;

    uint16_t pre_ce   = dut->l2_bank_subbank_ce_o;
    uint8_t  pre_df   = dut->l2_tl_d_fire_obs_o;
    uint8_t  pre_db   = dut->l2_tl_d_link_beats_obs_o;
    uint8_t  pre_dm   = dut->l2_tl_d_enc_mode_obs_o;
    uint8_t  pre_cf   = dut->tlc_c_beat_fire_obs_o;
    uint8_t  pre_ra   = dut->tlc_rel_ack_fire_obs_o;
    if (dut->tlc_release_data_fire_obs_o & 1U) ++release_data_beats;
    if (dut->tlc_probe_data_fire_obs_o & 1U) ++probe_data_beats;
    const uint64_t owner_pa = uint64_t(dut->tlc_a_address_obs_o[0]) |
                              (uint64_t(dut->tlc_a_address_obs_o[1]) << 32);
    if ((dut->tlc_put_fire_obs_o & 1U) && Watched(owner_pa)) {
      ++owner_puts;
      if (dut->tlc_dirty_wb_obs_o & 1U) ++tagged_owner_puts;
      owner_put_word_mask |= 1U << ((owner_pa >> 3) & 7U);
    }
    if (second.pa) {
      ++second.cycle;
      if (dut->rst_ni && dut->sentinel_fault_o && dut->cluster_bus_clamp_o && !second.first_clamp)
        second.first_clamp = second.cycle;
      if (b_f && Watched(wr_addr) && TargetBresp() && !second.first_b_error)
        second.first_b_error = second.cycle;
      if ((dut->tlc_put_fire_obs_o & 1U) && second.Matches(owner_pa)) {
        if (!second.puts) second.first_put = second.cycle;
        ++second.puts;
        second.tagged += dut->tlc_dirty_wb_obs_o & 1U;
        second.denied += DeniedDirtyMask(*dut, 0) & 1U;
        second.word_mask |= 1U << ((owner_pa >> 3) & 7U);
      }
      second.ar += ar_f && second.Matches(ar_a);
      second.ar_after_x_error += ar_f && second.Matches(ar_a) && second.first_b_error;
      second.aw += aw_f && second.Matches(aw_a);
      second.w += w_f && second.Matches(wr_addr);
      second.b += b_f && second.Matches(wr_addr);
      if (dut->retire_valid_obs_o & 1U)
        second.owner_done.Sample(uint64_t(dut->retire_pc_obs_o[0]) |
                                 (uint64_t(dut->retire_pc_obs_o[1]) << 32));
    }
    const uint64_t peer_ret_pc = uint64_t(dut->retire_pc_obs_o[2]) |
                                 (uint64_t(dut->retire_pc_obs_o[3]) << 32);
    if (dut->retire_valid_obs_o & 2U) {
      if (trap_loop_pc && peer_ret_pc == trap_loop_pc) ++trap_loop_retires;
      if (old_loop_pc && peer_ret_pc == old_loop_pc) ++old_loop_retires;
      second.first_fault.Sample(peer_ret_pc);
      second.first_ok.Sample(peer_ret_pc);
      second.peer_new.Sample(peer_ret_pc);
      second.peer_bad.Sample(peer_ret_pc);
    }

    dut->clk_i = 1;
    dut->eval();

    if (dut->l2_bank_ras_healed_obs_o)  seen_healed  = true;
    if (dut->l2_bank_ras_refetch_obs_o) seen_refetch = true;
    if (dut->l2_bank_ras_uncorr_obs_o)  seen_uncorr  = true;

    for (int c = 0; c < 2; ++c) {
      if ((pre_cf >> c) & 1U) ++c_beat_fires[c];
      if ((pre_ra >> c) & 1U) ++rel_ack_fires[c];
      if ((pre_df >> c) & 1U) {
        ++tl_d_handshakes;
        uint8_t bts = (pre_db >> (c * 4)) & 0xFU;
        uint8_t md  = (pre_dm >> (c * 3)) & 0x7U;
        tl_d_folded_beats_sum += bts;
        ++obs_mode_cnt[md];
      }
    }
    // Sample bank 0 / bank 1 active read sub-bank CE masks
    for (int bk = 0; bk < 2; ++bk) {
      uint8_t ce = (pre_ce >> (bk * 8)) & 0xFFU;
      if (ce == 0x03) obs_ce_by_mode[1] |= ce;
      if (ce == 0x0F) obs_ce_by_mode[3] |= ce;
      if (ce == 0xFF) obs_ce_by_mode[5] |= ce;
    }

    if (ar_f) {
      if (Watched(ar_a)) {
        ++watched_ar;
        if (failed_b) ++ar_after_failed_b;
      }
      rd_active = true; rd_id = ar_id; rd_addr = ar_a; rd_len = ar_l; rd_burst = ar_b; rd_beat = 0;
      ++ar_cnt;
    } else if (r_f) {
      if (r_rsp != 0) ++r_err_beats;
      if (rd_beat == rd_len) rd_active = false;
      else ++rd_beat;
    }
    if (aw_f) {
      if (Watched(aw_a)) ++watched_aw;
      wr_aw_got = true; wr_id = aw_id; wr_addr = aw_a; wr_burst = aw_b; wr_beat = 0;
      ++aw_cnt;
    }
    if (w_f) {
      if (Watched(wr_addr)) ++watched_w;
      if (TargetBresp() == 0)
        WriteWord64(BeatAddr(wr_addr, wr_burst, wr_beat), w_d, w_s);
      if (w_last) {
        wr_aw_got = false;
        wr_b_pend = true;
        b_delay_left = Watched(wr_addr) ? b_delay : 0;
      }
      else ++wr_beat;
    } else if (b_f) {
      if (Watched(wr_addr)) {
        if (TargetBresp() != 0) ++failed_b;
        ++watched_b;
      }
      wr_b_pend = false;
    } else if (wr_b_pend && b_delay_left) {
      --b_delay_left;
    }
  }

  void ResetCluster(bool cache_en = true, uint8_t ras_mode = 0) {
    rd_active = false; wr_aw_got = false; wr_b_pend = false;
    inj_err_en = false;
    ClearStats();

    dut->clk_i                   = 0;
    dut->rst_ni                  = 0;
    dut->safety_rst_n_i          = 0;
    dut->scan_en_i               = 0;
    dut->test_mode_i             = 0;
    dut->dft_rst_bypass_i        = 0;
    dut->cache_en_i              = cache_en ? 1 : 0;
    dut->fab_dyn_i               = 0;
    dut->fab_sched_mode_i        = 0;
    dut->fe_bpu_en_i             = 1;
    dut->fe_fast_fetch_en_i      = 1;
    dut->ztso_force_en_i         = 0;
    dut->pg16k_en_i              = 0;
    dut->ras_mode_i              = ras_mode;
    dut->xver_skew_sel_i         = 0;
    dut->xver_audit_check_i      = 0;
    dut->xver_audit_reset_i      = 0;
    dut->xver_audit_group_b_i    = 0;
    dut->xver_scrub_ack_i        = 0;
    dut->xver_inj_core_mask_i    = 0;
    dut->xver_inj_data_xor_i     = 0;
    dut->sentinel_en_i           = 1;
    dut->sentinel_wdg_limit_i    = 0xFFF;
    dut->sentinel_inj_en_i       = 0;
    dut->sentinel_inj_sel_i      = 0;
    dut->sentinel_inj_dr_seu_i   = 0;
    dut->pod_fuse_req_i          = 0;
    dut->pod_split_req_i         = 0;
    dut->rtc_tick_i              = 1;
    dut->rtc_clk_i               = 0;
    dut->rtc_rst_n_i             = 1;
    dut->ext_irq_src_i           = 0;
    dut->ext_irq_edge_i          = 0;
    dut->imsic_csr_req_valid_i   = 0;
    dut->imsic_csr_req_op_i      = 0;
    dut->imsic_csr_req_hart_i    = 0;
    dut->imsic_csr_req_file_i    = 0;
    dut->imsic_csr_req_iselect_i = 0;
    dut->imsic_csr_req_wdata_i   = 0;
    dut->imsic_topei_claim_valid_i = 0;
    dut->imsic_topei_claim_hart_i  = 0;
    dut->imsic_topei_claim_file_i  = 0;
    dut->imsic_vgein_flat_i      = 0;
    dut->jtag_tck_i              = 0;
    dut->jtag_trst_n_i           = 0;
    dut->jtag_tms_i              = 1;
    dut->jtag_tdi_i              = 0;
    dut->uart_tx_ready_i         = 1;
    dut->uart_rx_valid_i         = 0;
    dut->uart_rx_data_i          = 0;
    dut->virtio_dma_req_ready_i  = 1;
    dut->virtio_dma_rsp_valid_i  = 0;
    dut->virtio_dma_rsp_rdata_i  = 0;
    dut->virtio_dma_rsp_err_i    = 0;
    dut->virtio_desc_ready_i     = 1;
    dut->virtio_used_valid_i     = 0;
    dut->virtio_used_queue_i     = 0;
    dut->virtio_used_id_i        = 0;
    dut->virtio_used_len_i       = 0;

    dut->l2_mbist_en_i           = 0;
    dut->l2_mbist_bank_i         = 0;
    dut->l2_mbist_ce_i           = 0;
    dut->l2_mbist_we_i           = 0;
    dut->l2_mbist_sub_i          = 0;
    dut->l2_mbist_way_i          = 0;
    dut->l2_mbist_set_i          = 0;
    std::memset(&dut->l2_mbist_wdata_i, 0, sizeof(dut->l2_mbist_wdata_i));
    dut->tlc_probe_dirty_i       = 0;
    std::memset(&dut->tlc_probe_wb_line_i, 0, sizeof(dut->tlc_probe_wb_line_i));
    dut->tlc_rel_req_valid_i     = 0;
    dut->tlc_rel_req_dirty_i     = 0;
    dut->tlc_rel_req_param_i     = 0;
    dut->tlc_rel_req_size_i      = 0;
    std::memset(&dut->tlc_rel_req_addr_i, 0, sizeof(dut->tlc_rel_req_addr_i));
    std::memset(&dut->tlc_rel_req_line_i, 0, sizeof(dut->tlc_rel_req_line_i));
    dut->tlc_c_stall_i           = 0;
    dut->l2_tpl64_wr_valid_i     = 0;
    dut->l2_tpl64_wr_idx_i       = 0;
    dut->l2_tpl64_wr_data_i      = 0;

    for (int i = 0; i < 8; ++i) Step();
    dut->safety_rst_n_i = 1;
    dut->jtag_trst_n_i  = 1;
    dut->rst_ni         = 1;
    for (int i = 0; i < 6; ++i) Step();
  }

  uint64_t ReadClusterL2Word0(uint32_t bank, uint32_t set_idx, uint32_t dway) {
    dut->l2_mbist_en_i   = 1;
    dut->l2_mbist_bank_i = bank;
    dut->l2_mbist_ce_i   = 1;
    dut->l2_mbist_we_i   = 0;
    dut->l2_mbist_sub_i  = 0;
    dut->l2_mbist_way_i  = dway;
    dut->l2_mbist_set_i  = set_idx;
    Step();
    uint32_t* rd_w = reinterpret_cast<uint32_t*>(&dut->l2_mbist_rdata_o);
    uint64_t lo = static_cast<uint64_t>(rd_w[0]) | (static_cast<uint64_t>(rd_w[1]) << 32);
    dut->l2_mbist_en_i = 0;
    dut->l2_mbist_ce_i = 0;
    Step();
    return lo;
  }

  void InjectClusterL2Dbe(uint32_t bank, uint32_t set_idx, uint32_t dway,
                          uint32_t sub_idx, uint64_t flip = 0x3ULL) {
    dut->l2_mbist_en_i   = 1;
    dut->l2_mbist_bank_i = bank;
    dut->l2_mbist_ce_i   = 1;
    dut->l2_mbist_we_i   = 0;
    dut->l2_mbist_sub_i  = sub_idx;
    dut->l2_mbist_way_i  = dway;
    dut->l2_mbist_set_i  = set_idx;
    Step();
    uint32_t* rd_w = reinterpret_cast<uint32_t*>(&dut->l2_mbist_rdata_o);
    uint32_t* wr_w = reinterpret_cast<uint32_t*>(&dut->l2_mbist_wdata_i);
    uint64_t lo = (static_cast<uint64_t>(rd_w[0]) | (static_cast<uint64_t>(rd_w[1]) << 32)) ^ flip;
    wr_w[0] = static_cast<uint32_t>(lo & 0xFFFFFFFFULL);
    wr_w[1] = static_cast<uint32_t>(lo >> 32);
    wr_w[2] = rd_w[2];
    dut->l2_mbist_we_i = 1;
    Step();
    dut->l2_mbist_en_i = 0;
    dut->l2_mbist_ce_i = 0;
    dut->l2_mbist_we_i = 0;
    Step();
  }

  bool WaitMbox0Eq(uint64_t expected, int max_cyc = 30000) {
    for (int i = 0; i < max_cyc; ++i) {
      if (dut->mailbox0_o == expected) return true;
      Step();
    }
    return false;
  }

  bool WaitMbox1Eq(uint64_t expected, int max_cyc = 30000) {
    for (int i = 0; i < max_cyc; ++i) {
      if (dut->mailbox1_o == expected) return true;
      Step();
    }
    return false;
  }

  // Signal RISC-V harts via uncacheable PLIC Pending word 0 (0x0C00_1000):
  // irq_src_i[3 + step] maps to PLIC source (4 + step) == bit (4 + step) of 0x0C00_1000!
  void SignalHostStep(uint32_t step) {
    dut->ext_irq_src_i |= (1ULL << (3U + step));
    Step();
    Step();
  }
};

// Emit uncacheable Cluster CSR mailbox write: mbox_idx in 0..3 -> 0x1002_0060 + 8*mbox_idx
static void EmitWriteMbox(Rv64Asm& cb, uint32_t mbox_idx, uint64_t val) {
  cb.EmitLi32(A2, kClusterCsrBase);
  cb.EmitLi64(T0, T1, val);
  cb.Emit(Rv64Asm::Sd(A2, T0, static_cast<int32_t>(0x60 + 8 * mbox_idx)));
}

// Emit spin-wait on uncacheable Cluster CSR mailbox == expected
static void EmitWaitMboxEq(Rv64Asm& cb, uint32_t mbox_idx, uint32_t expected) {
  cb.EmitLi32(A2, kClusterCsrBase);
  cb.EmitLi32(T1, expected);
  uint64_t loop_pc = cb.Pc();
  cb.Emit(Rv64Asm::Ld(T0, A2, static_cast<int32_t>(0x60 + 8 * mbox_idx)));
  cb.Emit(Rv64Asm::Bne(T0, T1, static_cast<int32_t>(loop_pc - cb.Pc())));
}

// Emit spin-wait on uncacheable PLIC Pending word 0 (0x0C00_1000) bit (4 + step) == 1
static void EmitWaitHostStep(Rv64Asm& cb, uint32_t step) {
  cb.EmitLi32(A1, kPlicPending0);
  uint64_t loop_pc = cb.Pc();
  cb.Emit(Rv64Asm::Lwu(T0, A1, 0));
  cb.Emit(Rv64Asm::Srli(T0, T0, 4U + step));
  cb.Emit(Rv64Asm::Andi(T0, T0, 1));
  cb.Emit(Rv64Asm::Beq(T0, X0, static_cast<int32_t>(loop_pc - cb.Pc())));
}

// Evict any dirty line matching `target_pa`'s L1D set out of WB-L1D to L2 -> AXI4 RAM
static void EmitEvictWbL1dLine(Rv64Asm& cb, uint64_t target_pa, uint64_t scratch_base = 0x80180000ULL) {
  const uint64_t set_off = target_pa & 0x1FC0ULL; // preserves bits [12:6] across 4/8-way L1D
  for (uint32_t k = 0; k < 8; ++k) {
    cb.EmitLiU32(A3, static_cast<uint32_t>(scratch_base + set_off + k * 0x2000ULL));
    cb.Emit(Rv64Asm::Ld(T0, A3, 0));
  }
  cb.Emit(Rv64Asm::FenceRwRw());
}

// Helper to emit 8x `sd` of a 64B line into `base_pa`
static void EmitStoreLine64(Rv64Asm& cb, uint64_t base_pa, const Line64B& l) {
  cb.EmitLiU32(S0, static_cast<uint32_t>(base_pa));
  for (int w = 0; w < 8; ++w) {
    cb.EmitLi64(T0, T1, l[w]);
    cb.Emit(Rv64Asm::Sd(S0, T0, w * 8));
  }
}

// Helper to emit 8x `ld` from `src_pa` and copy to `dst_pa`
static void EmitCopyLine64(Rv64Asm& cb, uint64_t src_pa, uint64_t dst_pa) {
  cb.EmitLiU32(S0, static_cast<uint32_t>(src_pa));
  cb.EmitLiU32(S1, static_cast<uint32_t>(dst_pa));
  for (int w = 0; w < 8; ++w) {
    cb.Emit(Rv64Asm::Ld(T0, S0, w * 8));
    cb.Emit(Rv64Asm::Sd(S1, T0, w * 8));
  }
}

static void RunRealClusterAuditSuite() {
  std::printf("========================================================================\n");
  std::printf(" Real w4_cluster_top Coherence, MoXOR-RAS & AXI-Error Audit (2C/2B 4:%d)\n", CLUSTER_DATA_WAYS);
  std::printf("========================================================================\n");

  ClusterAuditHarness ch;

  // --------------------------------------------------------------------------
  // CLUSTER TEST 1: Cross-Core Latest 64B Value & Dirty Writeback
  //   Part 1A: Core 0 (WB-L1D enabled!) writes 64B line A, accesses same-set
  //            lines B0..B7 to evict dirty A from L1D into L2; Core 1 reads all
  //            8 distinct words of A & B0!
  //   Part 1B: Bridge 0 8-beat C-channel ReleaseData assembler under C-channel
  //            backpressure stalls -> ReleaseAck -> Core 1 reads all 8 words!
  // --------------------------------------------------------------------------
  {
    std::fill(ch.mem.begin(), ch.mem.end(), 0);
    const uint64_t kLineA   = 0x80010000ULL;
    const uint64_t kLineB0  = 0x80012000ULL; // Same L1D set (+8 KiB stride)
    const uint64_t kLineB1  = 0x80014000ULL; // Same L1D & L2 set (+16 KiB stride)
    const uint64_t kLineB2  = 0x80016000ULL;
    const uint64_t kLineB3  = 0x80018000ULL;
    const uint64_t kLineB4  = 0x8001A000ULL;
    const uint64_t kLineRel = 0x80024000ULL;
    const uint64_t kOutA    = 0x80031000ULL;
    const uint64_t kOutB1   = 0x80031040ULL;
    const uint64_t kOutRel  = 0x80031080ULL;

    const Line64B la_new  = MakeStar16Line(0x1122334455667700ULL, 0x21U, 0);
    const Line64B lb1_val = MakeStar32Line(0x8877665544000000ULL, 0x345678U);
    const Line64B lb2_val = MakeRaw64Line(0x1010202030304040ULL);
    const Line64B lrel_v  = MakeRaw64Line(0xAABBCCDDEEFF0011ULL); // 8 distinct 64b words!

    ch.WriteLine(kLineA,  MakeRaw64Line(0x1111ULL)); // stale initial A
    ch.WriteLine(kLineB0, MakeRaw64Line(0x2222ULL));
    ch.WriteLine(kLineB1, lb1_val);
    ch.WriteLine(kLineB2, lb2_val);
    ch.WriteLine(kLineB3, MakeRaw64Line(0x3333ULL));
    ch.WriteLine(kLineB4, MakeRaw64Line(0x4444ULL));
    ch.WriteLine(kLineRel, MakeZeroLine());

    Rv64Asm cb(kRamBase);
    cb.Emit(Rv64Asm::Csrrs(A0, kCsrMhartid, X0));
    size_t br_c1 = cb.Count();
    cb.Emit(Rv64Asm::Nop()); // bne a0, x0, core1

    // Core 0: write all 8 words of la_new to kLineA, touch same-set lines kLineB0..B4 + L1D eviction
    // so dirty kLineA drains out of Core 0's WB-L1D into L2, then publish MAILBOX0 = 1!
    EmitStoreLine64(cb, kLineA, la_new);
    for (uint64_t bp : {kLineB0, kLineB1, kLineB2, kLineB3, kLineB4}) {
      cb.EmitLiU32(S0, static_cast<uint32_t>(bp));
      cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    }
    EmitEvictWbL1dLine(cb, kLineA, 0x80160000ULL);
    EmitWriteMbox(cb, 0, 1ULL);
    cb.Emit(Rv64Asm::Jal(X0, 0));

    // Core 1: wait MAILBOX0 == 1, copy kLineA -> kOutA & kLineB1 -> kOutB1, flush out of WB-L1D,
    // signal MAILBOX1 = 2; then wait HostStep(1), copy kLineRel -> kOutRel, flush, signal MAILBOX1 = 4!
    uint64_t c1_pc = cb.Pc();
    cb.Patch(br_c1, Rv64Asm::Bne(A0, X0, static_cast<int32_t>(c1_pc - (kRamBase + br_c1 * 4ULL))));
    EmitWaitMboxEq(cb, 0, 1U);

    EmitCopyLine64(cb, kLineA, kOutA);
    EmitCopyLine64(cb, kLineB1, kOutB1);
    EmitEvictWbL1dLine(cb, kOutA,  0x80180000ULL);
    EmitEvictWbL1dLine(cb, kOutB1, 0x801A0000ULL);
    EmitWriteMbox(cb, 1, 2ULL);

    EmitWaitHostStep(cb, 1U);
    EmitCopyLine64(cb, kLineRel, kOutRel);
    EmitEvictWbL1dLine(cb, kOutRel, 0x801C0000ULL);
    EmitWriteMbox(cb, 1, 4ULL);
    cb.Emit(Rv64Asm::Jal(X0, 0));

    cb.WriteToRam(ch.mem);
    ch.ResetCluster(/*cache_en=*/true, /*ras_mode=*/0);

    bool p1a_done = ch.WaitMbox1Eq(2ULL, 40000);
    AUDIT_CHECK(p1a_done && LinesEqual(ch.ReadLine(kOutA), la_new) &&
                LinesEqual(ch.ReadLine(kOutB1), lb1_val),
                "C1a: Core 0 wrote 64B A + accessed same-set B -> Core 1 read exact 64B A & B1");

    // Part 1B: Drive 8-beat C-channel ReleaseData(kLineRel, lrel_v) through Bridge 0 -> w4_cluster_top
    // 8-beat assembler while injecting C-channel stalls across early & late beats!
    uint64_t c0_beats_before = ch.c_beat_fires[0];
    uint64_t c0_ack_before   = ch.rel_ack_fires[0];
    ch.dut->tlc_rel_req_valid_i = 1U;
    ch.dut->tlc_rel_req_dirty_i = 1U;
    ch.dut->tlc_rel_req_param_i = 1U; // TtoN
    ch.dut->tlc_rel_req_size_i  = 6U; // 64B (8 beats!)
    uint32_t* addr_p = reinterpret_cast<uint32_t*>(&ch.dut->tlc_rel_req_addr_i);
    addr_p[0] = static_cast<uint32_t>(kLineRel & 0xFFFFFFFFULL);
    addr_p[1] = static_cast<uint32_t>(kLineRel >> 32);
    uint32_t* line_p = reinterpret_cast<uint32_t*>(&ch.dut->tlc_rel_req_line_i);
    for (int i = 0; i < 8; ++i) {
      line_p[i * 2 + 0] = static_cast<uint32_t>(lrel_v[i] & 0xFFFFFFFFULL);
      line_p[i * 2 + 1] = static_cast<uint32_t>(lrel_v[i] >> 32);
    }
    ch.dut->tlc_c_stall_i = 1U;
    ch.Step();
    ch.dut->tlc_rel_req_valid_i = 0U;
    for (int s = 0; s < 3; ++s) ch.Step();
    ch.dut->tlc_c_stall_i = 0U;
    for (int s = 0; s < 5; ++s) ch.Step();
    ch.dut->tlc_c_stall_i = 1U;
    for (int s = 0; s < 3; ++s) ch.Step();
    ch.dut->tlc_c_stall_i = 0U;
    for (int s = 0; s < 35; ++s) ch.Step();

    AUDIT_CHECK((ch.c_beat_fires[0] - c0_beats_before) == 8 &&
                (ch.rel_ack_fires[0] - c0_ack_before) == 1 &&
                LinesEqual(ch.ReadLine(kLineRel), lrel_v),
                "C1b: w4_cluster_top 8-beat C-channel assembler assembled all 8 distinct words under stalls (beats=%llu, acks=%llu)",
                static_cast<unsigned long long>(ch.c_beat_fires[0] - c0_beats_before),
                static_cast<unsigned long long>(ch.c_beat_fires[0] > c0_beats_before ? (ch.rel_ack_fires[0] - c0_ack_before) : 0));

    // Signal Core 1 via uncacheable PLIC step 1 to read kLineRel through L2!
    ch.SignalHostStep(1U);
    bool p1b_done = ch.WaitMbox1Eq(4ULL, 30000);
    AUDIT_CHECK(p1b_done && LinesEqual(ch.ReadLine(kOutRel), lrel_v),
                "C1b: Core 1 read back all 8 distinct 64-bit words assembled via C-channel ReleaseData");
  }

  // --------------------------------------------------------------------------
  // CLUSTER TEST 2: Real-Array Fault-Injection RAS Recovery & Error Reporting
  //   - Dirty RAW with a valid buddy, installed via eight beats of ProbeAckData,
  //     heals the exact 64B line
  //     from partner-way buddy (`healed=1, refetch=0`)
  //   - Mirror-healed compressed line scrubs SRAM -> 2nd read returns exact
  //     64B line with `healed=0`!
  //   - Dirty RAW w/o buddy (partner buddy way evicted by same-set contention!)
  //     reports `ras_uncorr_fault_o=1`, Core 0 Load Access Fault (`mcause=5`),
  //     AND `sentinel_fault_o=1` when sentinel enabled
  //   - Peer Core 1's unrelated 64B line U remains 100% intact throughout!
  // --------------------------------------------------------------------------
  {
    std::fill(ch.mem.begin(), ch.mem.end(), 0);
    const uint64_t kPeerU      = 0x80040080ULL; // Unrelated peer line
    const uint64_t kDirtyBuddy = 0x80041000ULL; // Private page 0x80041xxx
    const uint64_t kMirScrub   = 0x80042040ULL; // Mirrored STAR_XOR_16B line
    const uint64_t kDirtyNoBd  = 0x80043000ULL; // Private page 0x80043xxx
    // Both preserve the set. The first flips bank hash bit 18, the second preserves the bank.
    const uint64_t kEv0        = kDirtyNoBd + 0x40000ULL;
    const uint64_t kEv1        = kDirtyNoBd + 0x80000ULL;

    const uint32_t trap_log_pa = 0x80032380U; // independent from the target set
    const uint64_t kOutDB      = 0x80032100ULL;
    const uint64_t kOutM1      = 0x80032140ULL;
    const uint64_t kOutM2      = 0x80032180ULL;
    const uint64_t kOutPeerU   = 0x800321C0ULL;

    const Line64B peer_u_l   = MakeRaw64Line(0x7172737475767778ULL);
    const Line64B dirty_b_l  = MakeRaw64Line(0xA1B2C3D4E5F60718ULL);
    const Line64B mir_s_l    = MakeStar16Line(0xF0E0D0C0B0A09000ULL, 0x37U, 0);
    const Line64B dirty_nb_l = MakeRaw64Line(0x9988776655443322ULL);

    ch.WriteLine(kPeerU,      peer_u_l);
    ch.WriteLine(kDirtyBuddy, MakeZeroLine()); // Initial backing value before the writeback.
    ch.WriteLine(kMirScrub,   mir_s_l);
    ch.WriteLine(kDirtyNoBd,  MakeZeroLine());
    ch.WriteLine(kEv0,        MakeRaw64Line(0xE01ULL));
    ch.WriteLine(kEv1,        MakeRaw64Line(0xE02ULL));

    Rv64Asm cb(kRamBase);
    cb.Emit(Rv64Asm::Csrrs(A0, kCsrMhartid, X0));
    size_t br_c1 = cb.Count();
    cb.Emit(Rv64Asm::Nop());

    // Install Core 0 trap handler: increments upper 32b of MAILBOX3, records mcause in lower 32b, mepc += 4, mret!
    size_t mtvec_p0 = cb.Count();
    cb.Emit(Rv64Asm::Nop());
    cb.Emit(Rv64Asm::Nop());
    cb.Emit(Rv64Asm::Slli(T0, T0, 32));
    cb.Emit(Rv64Asm::Srli(T0, T0, 32));
    cb.Emit(Rv64Asm::Csrrw(X0, kCsrMtvec, T0));

    // Phase 1 (Core 0): claim PRCT_PRIV_CORE(0) on kDirtyBuddy & kDirtyNoBd, warm kMirScrub -> MAILBOX0 = 1
    cb.EmitLiU32(S0, static_cast<uint32_t>(kDirtyBuddy));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    cb.EmitLiU32(S0, static_cast<uint32_t>(kMirScrub));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    cb.EmitLiU32(S0, static_cast<uint32_t>(kDirtyNoBd));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 1ULL);

    // Phase 2 (Core 0): wait HostStep(2) -> read healed kDirtyBuddy -> kOutDB, 1st read kMirScrub -> kOutM1
    EmitWaitHostStep(cb, 2U);
    EmitCopyLine64(cb, kDirtyBuddy, kOutDB);
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 9);
    EmitWaitHostStep(cb, 9);
    EmitCopyLine64(cb, kMirScrub,   kOutM1);
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 2ULL);

    // Phase 3 (Core 0): wait HostStep(3) -> 2nd read of scrubbed kMirScrub -> kOutM2 (must have healed=0!)
    EmitWaitHostStep(cb, 3U);
    EmitCopyLine64(cb, kMirScrub, kOutM2);
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 3ULL);

    // Phase 4 (Core 0): wait HostStep(5) -> load kEv0 & kEv1 to evict kDirtyNoBd's buddy way!
    EmitWaitHostStep(cb, 5U);
    cb.EmitLiU32(S0, static_cast<uint32_t>(kEv0));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    cb.EmitLiU32(S0, static_cast<uint32_t>(kEv1));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 4ULL);

    // Phase 5 (Core 0): wait HostStep(6) -> load corrupted dirty-RAW w/o buddy -> Load Access Fault (mcause=5)!
    EmitWaitHostStep(cb, 6U);
    cb.EmitLiU32(S0, static_cast<uint32_t>(kDirtyNoBd));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 5ULL);

    // Phase 6 (Core 0): wait HostStep(8) -> with sentinel_en_i = 1, load again to verify Coh-Sentinel sticky fault!
    EmitWaitHostStep(cb, 8U);
    cb.EmitLiU32(S0, static_cast<uint32_t>(kDirtyNoBd));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    cb.Emit(Rv64Asm::Jal(X0, 0));

    // Core 0 Trap Handler -> writes uncacheable MAILBOX3 (+0x78) = ((cnt+1) << 32) | (mcause & 0xFFFF)
    uint64_t trap_pc = cb.Pc();
    {
      uint32_t hi = ((static_cast<uint32_t>(trap_pc) + 0x800U) >> 12) & 0xFFFFFU;
      int32_t  lo = static_cast<int32_t>(trap_pc & 0xFFFU);
      if (lo >= 0x800) lo -= 0x1000;
      cb.Patch(mtvec_p0 + 0, Rv64Asm::Lui(T0, hi));
      cb.Patch(mtvec_p0 + 1, Rv64Asm::Addi(T0, T0, lo));
    }
    cb.Emit(Rv64Asm::Csrrs(T2, kCsrMcause, X0));
    cb.Emit(Rv64Asm::Andi(T2, T2, 0xFF));
    cb.EmitLi32(T3, kClusterCsrBase);
    cb.Emit(Rv64Asm::Ld(T4, T3, 0x78));
    cb.Emit(Rv64Asm::Srli(T4, T4, 32));
    cb.Emit(Rv64Asm::Addi(T4, T4, 1));
    cb.Emit(Rv64Asm::Slli(T4, T4, 32));
    cb.Emit(Rv64Asm::Or(T4, T4, T2));
    cb.Emit(Rv64Asm::Sd(T3, T4, 0x78));
    // Keep the observable trap record in a different L2 set from the test line.
    cb.EmitLiU32(T3, trap_log_pa);
    cb.Emit(Rv64Asm::Sd(T3, T4, 0));
    cb.Emit(Rv64Asm::Csrrs(T2, kCsrMepc, X0));
    cb.Emit(Rv64Asm::Addi(T2, T2, 4));
    cb.Emit(Rv64Asm::Csrrw(X0, kCsrMepc, T2));
    cb.Emit(Rv64Asm::Mret());

    // Place Core 1 on its own dedicated 4 KiB code page (0x8000_2000) so Core 1 I-fetches
    // never probe Core 0's code page (0x8000_0000) while tlc_probe_dirty_i[0] is armed!
    uint64_t c1_tramp = cb.Pc();
    cb.Patch(br_c1, Rv64Asm::Bne(A0, X0, static_cast<int32_t>(c1_tramp - (kRamBase + br_c1 * 4ULL))));
    cb.Emit(Rv64Asm::Jal(X0, static_cast<int32_t>(0x80002000ULL - cb.Pc())));
    while (cb.Pc() < 0x80002000ULL) {
      cb.Emit(Rv64Asm::Nop());
    }
    cb.EmitLiU32(S0, static_cast<uint32_t>(kPeerU));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));

    EmitWaitHostStep(cb, 1U);
    cb.EmitLiU32(S0, static_cast<uint32_t>(kDirtyBuddy));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0)); // Triggers Probe(0) -> 8-beat ProbeAckData(dirty_b_l)!
    EmitWriteMbox(cb, 1, 1ULL);

    EmitWaitHostStep(cb, 4U);
    cb.EmitLiU32(S0, static_cast<uint32_t>(kDirtyNoBd));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0)); // Triggers Probe(0) -> 8-beat ProbeAckData(dirty_nb_l)!
    EmitWriteMbox(cb, 1, 2ULL);

    EmitWaitHostStep(cb, 7U);
    EmitCopyLine64(cb, kPeerU, kOutPeerU);
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 1, 3ULL);
    cb.Emit(Rv64Asm::Jal(X0, 0));

    cb.WriteToRam(ch.mem);
    ch.ResetCluster(/*cache_en=*/false, /*ras_mode=*/3);
    ch.dut->sentinel_en_i = 1;

    AUDIT_CHECK(ch.WaitMbox0Eq(1ULL, 30000), "C2: Phase 1 warm completed");

    // Arm Bridge 0 dirty ProbeAckData response with 8-word dirty_b_l, then wake Core 1 (step 1)!
    ch.dut->tlc_probe_dirty_i = 1U;
    {
      uint32_t* pw = reinterpret_cast<uint32_t*>(&ch.dut->tlc_probe_wb_line_i);
      for (int i = 0; i < 8; ++i) {
        pw[i * 2 + 0] = static_cast<uint32_t>(dirty_b_l[i] & 0xFFFFFFFFULL);
        pw[i * 2 + 1] = static_cast<uint32_t>(dirty_b_l[i] >> 32);
      }
    }
    ch.SignalHostStep(1U);
    AUDIT_CHECK(ch.WaitMbox1Eq(1ULL, 30000), "C2: Dirty RAW line + partner buddy installed via 8-beat ProbeAckData");
    ch.dut->tlc_probe_dirty_i = 0U;
    for (int s = 0; s < 8; ++s) ch.Step(); // Let background 1-cycle buddy write commit!

    // Locate kDirtyBuddy's primary dway (lowest way storing dirty_b_l[0]) and corrupt ONLY primary way!
    uint32_t db_bank = ClusterBank2(kDirtyBuddy);
    uint32_t db_set  = ClusterSet(kDirtyBuddy);
    uint32_t db_prim_way = CLUSTER_DATA_WAYS;
    for (uint32_t w = 0; w < CLUSTER_DATA_WAYS; ++w) {
      if (ch.ReadClusterL2Word0(db_bank, db_set, w) == dirty_b_l[0]) {
        db_prim_way = w;
        break;
      }
    }
    AUDIT_CHECK(db_prim_way < CLUSTER_DATA_WAYS, "C2: dirty buddy payload is present before MBIST");
    if (db_prim_way < CLUSTER_DATA_WAYS) ch.InjectClusterL2Dbe(db_bank, db_set, db_prim_way, 0, 0x3ULL);
    for (uint32_t w = 0; w < CLUSTER_DATA_WAYS; ++w) {
      for (uint32_t sb = 0; sb < 4; ++sb) {
        ch.InjectClusterL2Dbe(ClusterBank2(kMirScrub), ClusterSet(kMirScrub), w, sb, 0x3ULL);
      }
    }

    ch.ClearStats();
    ch.SignalHostStep(2U);
    AUDIT_CHECK(ch.WaitMbox0Eq(9) && ch.seen_healed && !ch.seen_uncorr && !ch.seen_refetch &&
                LinesEqual(ch.ReadLine(kOutDB), dirty_b_l), "C2a: dirty RAW read healed from buddy");
    ch.ClearStats();
    ch.watch_writeback = true;
    ch.watched_line = kMirScrub;
    const unsigned mirror_ar = ch.watched_ar;
    ch.SignalHostStep(9);
    AUDIT_CHECK(ch.WaitMbox0Eq(2), "C2: first mirrored line read completed");
    AUDIT_CHECK(ch.seen_healed && !ch.seen_uncorr && !ch.seen_refetch &&
                ch.watched_ar == mirror_ar && LinesEqual(ch.ReadLine(kOutM1), mir_s_l),
                "C2a: mirrored STAR16 first read healed in L2 and returned the exact line");

    std::printf("C2 mirror_first healed=%d refetch=%d target_AR=%u exact=%d\n",
                ch.seen_healed, ch.seen_refetch, ch.watched_ar - mirror_ar, LinesEqual(ch.ReadLine(kOutM1), mir_s_l));
    // Give scrub 4 idle cycles (already happened before MAILBOX0=2!), clear stats -> 2nd read MUST have healed=0!
    ch.ClearStats();
    ch.SignalHostStep(3U);
    AUDIT_CHECK(ch.WaitMbox0Eq(3ULL, 30000), "C2: Phase 3 2nd read after scrub completed");
    AUDIT_CHECK(!ch.seen_healed && !ch.seen_uncorr && !ch.seen_refetch && ch.watched_ar == mirror_ar &&
                LinesEqual(ch.ReadLine(kOutM2), mir_s_l),
                "C2b: Real cluster 2nd read after SRAM scrub returned exact 64B line with healed=0!");

    std::printf("C2 mirror_second healed=%d refetch=%d target_AR=%u exact=%d\n",
                ch.seen_healed, ch.seen_refetch, ch.watched_ar - mirror_ar, LinesEqual(ch.ReadLine(kOutM2), mir_s_l));
    // Now install dirty_nb_l into kDirtyNoBd via 8-beat ProbeAckData (step 4), then evict its buddy via kEv0+kEv1 (step 5)!
    ch.dut->tlc_probe_dirty_i = 1U;
    {
      uint32_t* pw = reinterpret_cast<uint32_t*>(&ch.dut->tlc_probe_wb_line_i);
      for (int i = 0; i < 8; ++i) {
        pw[i * 2 + 0] = static_cast<uint32_t>(dirty_nb_l[i] & 0xFFFFFFFFULL);
        pw[i * 2 + 1] = static_cast<uint32_t>(dirty_nb_l[i] >> 32);
      }
    }
    ch.watched_line = kDirtyNoBd;
    const unsigned before_b = ch.watched_b;
    ch.SignalHostStep(4U);
    AUDIT_CHECK(ch.WaitMbox1Eq(2ULL, 30000), "C2: Dirty RAW kDirtyNoBd installed via 8-beat ProbeAckData");
    ch.dut->tlc_probe_dirty_i = 0U;
    for (int s = 0; s < 8; ++s) ch.Step();

    AUDIT_CHECK(ch.watched_b == before_b + 1 && LinesEqual(ch.ReadLine(kDirtyNoBd), dirty_nb_l),
                "C2: dirty probe writeback completed and backing memory holds NEW");
    ch.SignalHostStep(5U);
    AUDIT_CHECK(ch.WaitMbox0Eq(4ULL, 30000), "C2: Partner buddy of kDirtyNoBd evicted by same-set contention");

    // Corrupt kDirtyNoBd's primary way; hold sentinel_en_i = 0 first so Core 0 trap handler & Peer Core 1 execute unimpeded!
    ch.dut->sentinel_en_i = 0;
    uint32_t nb_bank = ClusterBank2(kDirtyNoBd);
    uint32_t nb_set  = ClusterSet(kDirtyNoBd);
    unsigned matched_ways = 0;
    unsigned inject_way = CLUSTER_DATA_WAYS;
    for (uint32_t w = 0; w < CLUSTER_DATA_WAYS; ++w) {
      if (ch.ReadClusterL2Word0(nb_bank, nb_set, w) == dirty_nb_l[0]) {
        if (matched_ways == 0) inject_way = w;
        ++matched_ways;
      }
    }
    if (matched_ways) ch.InjectClusterL2Dbe(nb_bank, nb_set, inject_way, 0, 0x3ULL);
    ch.ClearStats();
    std::printf("C2 no_buddy matching_payload_ways=%u injected_way=%u\n", matched_ways, inject_way);
    AUDIT_CHECK(matched_ways == 1, "C2: only one physical way held the target dirty RAW payload before DBE");
    ch.SignalHostStep(6U);
    AUDIT_CHECK(ch.WaitMbox0Eq(5ULL, 30000), "C2: Phase 5 uncorrectable dirty RAW trap completed");
    uint64_t trap_info = ch.ReadWord64(trap_log_pa);
    uint64_t trap_cnt  = trap_info >> 32;
    uint64_t trap_mc   = trap_info & 0xFFFFULL;
    AUDIT_CHECK(ch.seen_uncorr && !ch.seen_refetch && (trap_cnt == 1ULL) && (trap_mc == 5ULL),
                "C2c: Dirty RAW w/o buddy triggered ras_uncorr=1 & Core 0 Load Access Fault (mcause=%llu)",
                static_cast<unsigned long long>(trap_mc));

    // Verify Peer Core 1's unrelated 64B line U is 100% intact!
    ch.SignalHostStep(7U);
    AUDIT_CHECK(ch.WaitMbox1Eq(3ULL, 30000) && LinesEqual(ch.ReadLine(kOutPeerU), peer_u_l),
                "C2d: Peer Core 1's unrelated 64B line U remained 100%% intact across RAS faults!");

    // Re-enable Coh-Sentinel and trigger once more -> prove sentinel_fault_o latches sticky!
    ch.dut->sentinel_en_i = 1;
    ch.SignalHostStep(8U);
    for (int i = 0; i < 4000 && !ch.dut->sentinel_fault_o; ++i) ch.Step();
    ch.watch_writeback = false;
    AUDIT_CHECK(ch.dut->sentinel_fault_o == 1,
                "C2e: Coh-Sentinel latched sticky fault on internal L2 uncorrectable RAS error");
  }

  // --------------------------------------------------------------------------
  // CLUSTER TEST 3: Downstream External AXI4 SLVERR / DECERR Propagation & Recovery
  // --------------------------------------------------------------------------
  {
    std::fill(ch.mem.begin(), ch.mem.end(), 0);
    const uint64_t kErrSlv  = 0x80050000ULL;
    const uint64_t kErrDec  = 0x80051000ULL;
    const uint64_t kTrInfo3 = 0x80033008ULL;
    const uint64_t kOutSlv  = 0x80033100ULL;
    const uint64_t kOutDec  = 0x80033140ULL;

    const Line64B slv_line = MakeRaw64Line(0x13579BDF2468ACE0ULL);
    const Line64B dec_line = MakeStar32Line(0xCAFE000000000000ULL, 0xABCDEFU);
    ch.WriteLine(kErrSlv, slv_line);
    ch.WriteLine(kErrDec, dec_line);

    Rv64Asm cb(kRamBase);
    cb.Emit(Rv64Asm::Csrrs(A0, kCsrMhartid, X0));
    size_t br_c1 = cb.Count();
    cb.Emit(Rv64Asm::Nop());

    size_t mtvec_p = cb.Count();
    cb.Emit(Rv64Asm::Nop());
    cb.Emit(Rv64Asm::Nop());
    cb.Emit(Rv64Asm::Slli(T0, T0, 32));
    cb.Emit(Rv64Asm::Srli(T0, T0, 32));
    cb.Emit(Rv64Asm::Csrrw(X0, kCsrMtvec, T0));

    // Attempt load from kErrSlv (AXI SLVERR on middle beat 3) -> traps -> MAILBOX0 = 1
    cb.EmitLiU32(S0, static_cast<uint32_t>(kErrSlv));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 1ULL);

    // Wait HostStep(1) -> attempt load from kErrDec (AXI DECERR on last beat 7) -> traps -> MAILBOX0 = 2
    EmitWaitHostStep(cb, 1U);
    cb.EmitLiU32(S0, static_cast<uint32_t>(kErrDec));
    cb.Emit(Rv64Asm::Ld(T0, S0, 0));
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 2ULL);

    // Wait HostStep(2) (errors cleared!) -> read full 64B of kErrSlv & kErrDec cleanly -> MAILBOX0 = 3
    EmitWaitHostStep(cb, 2U);
    EmitCopyLine64(cb, kErrSlv, kOutSlv);
    EmitCopyLine64(cb, kErrDec, kOutDec);
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 3ULL);
    cb.Emit(Rv64Asm::Jal(X0, 0));

    uint64_t trap_pc = cb.Pc();
    {
      uint32_t hi = ((static_cast<uint32_t>(trap_pc) + 0x800U) >> 12) & 0xFFFFFU;
      int32_t  lo = static_cast<int32_t>(trap_pc & 0xFFFU);
      if (lo >= 0x800) lo -= 0x1000;
      cb.Patch(mtvec_p + 0, Rv64Asm::Lui(T0, hi));
      cb.Patch(mtvec_p + 1, Rv64Asm::Addi(T0, T0, lo));
    }
    cb.Emit(Rv64Asm::Csrrs(T2, kCsrMcause, X0));
    cb.Emit(Rv64Asm::Andi(T2, T2, 0xFF));
    cb.EmitLiU32(T3, static_cast<uint32_t>(kTrInfo3));
    cb.Emit(Rv64Asm::Ld(T4, T3, 0));
    cb.Emit(Rv64Asm::Srli(T4, T4, 32));
    cb.Emit(Rv64Asm::Addi(T4, T4, 1));
    cb.Emit(Rv64Asm::Slli(T4, T4, 32));
    cb.Emit(Rv64Asm::Or(T4, T4, T2));
    cb.Emit(Rv64Asm::Sd(T3, T4, 0));
    cb.Emit(Rv64Asm::Csrrs(T2, kCsrMepc, X0));
    cb.Emit(Rv64Asm::Addi(T2, T2, 4));
    cb.Emit(Rv64Asm::Csrrw(X0, kCsrMepc, T2));
    cb.Emit(Rv64Asm::Mret());

    uint64_t c1_pc = cb.Pc();
    cb.Patch(br_c1, Rv64Asm::Bne(A0, X0, static_cast<int32_t>(c1_pc - (kRamBase + br_c1 * 4ULL))));
    cb.Emit(Rv64Asm::Jal(X0, 0));

    cb.WriteToRam(ch.mem);
    ch.ResetCluster(/*cache_en=*/false, /*ras_mode=*/0);

    // Inject SLVERR (2) on middle beat 3 of kErrSlv (with sentinel_en_i = 1!)
    ch.inj_err_en   = true;
    ch.inj_err_line = kErrSlv;
    ch.inj_err_beat = 3;
    ch.inj_err_resp = 2;
    AUDIT_CHECK(ch.WaitMbox0Eq(1ULL, 25000), "C3: SLVERR load completed");
    uint64_t tr1 = ch.ReadWord64(kTrInfo3);
    AUDIT_CHECK(((tr1 >> 32) == 1ULL) && ((tr1 & 0xFFFFULL) == 5ULL) &&
                ch.dut->sentinel_fault_o == 0,
                "C3a: External AXI SLVERR (beat 3) delivered mcause=5 to Core 0 (sentinel_fault=0)");

    // Inject DECERR (3) on last beat 7 of kErrDec!
    ch.inj_err_line = kErrDec;
    ch.inj_err_beat = 7;
    ch.inj_err_resp = 3;
    ch.SignalHostStep(1U);
    AUDIT_CHECK(ch.WaitMbox0Eq(2ULL, 25000), "C3: DECERR load completed");
    uint64_t tr2 = ch.ReadWord64(kTrInfo3);
    AUDIT_CHECK(((tr2 >> 32) == 2ULL) && ((tr2 & 0xFFFFULL) == 5ULL) &&
                ch.dut->sentinel_fault_o == 0,
                "C3b: External AXI DECERR (last beat 7) delivered mcause=5 to Core 0 (sentinel_fault=0)");

    // Clear AXI error -> verify fresh refill & 100% bit-exact 64B recovery!
    ch.inj_err_en = false;
    uint64_t ar_pre_rec = ch.ar_cnt;
    ch.SignalHostStep(2U);
    AUDIT_CHECK(ch.WaitMbox0Eq(3ULL, 25000), "C3: Post-error recovery completed");
    AUDIT_CHECK((ch.ar_cnt >= ar_pre_rec + 2) &&
                LinesEqual(ch.ReadLine(kOutSlv), slv_line) &&
                LinesEqual(ch.ReadLine(kOutDec), dec_line),
                "C3c: Clean 64B recovery after AXI SLVERR & DECERR cleared (fresh ARs=%llu)",
                static_cast<unsigned long long>(ch.ar_cnt - ar_pre_rec));
  }

  // --------------------------------------------------------------------------
  // CLUSTER TEST 4: Default 4:4 Interleaved Multi-Core Traffic Across Encoding
  // Lengths (ZERO_0B, STAR_XOR_16B, TPL_XOR_16B, STAR_XOR_32B, RAW_64B)
  // --------------------------------------------------------------------------
  {
    std::fill(ch.mem.begin(), ch.mem.end(), 0);
    const uint64_t kPteTpl   = 0x00000000200000CFULL;
    const uint64_t kM_Zero   = 0x80060000ULL;
    const uint64_t kM_Star16 = kM_Zero + 0x40000ULL;
    const uint64_t kM_Tpl16  = kM_Zero + 0x80000ULL;
    const uint64_t kM_Star32 = kM_Zero + 0xC0000ULL;
    const uint64_t kM_Raw64  = 0x80060080ULL;

    const uint64_t kOutBase0 = 0x80035000ULL;
    const uint64_t kOutBase1 = 0x80036000ULL;

    const Line64B lz  = MakeZeroLine();
    const Line64B ls1 = MakeStar16Line(0xAAAA000000001100ULL, 0x41U, 0);
    const Line64B lt1 = MakePteTpl16Line(kPteTpl, 0x0510U);
    const Line64B ls3 = MakeStar32Line(0xBBBB000000000000ULL, 0x13579BU);
    const Line64B lrw = MakeRaw64Line(0x1928374655647382ULL);

    ch.WriteLine(kM_Zero,   lz);
    ch.WriteLine(kM_Star16, ls1);
    ch.WriteLine(kM_Tpl16,  lt1);
    ch.WriteLine(kM_Star32, ls3);
    ch.WriteLine(kM_Raw64,  lrw);

    Rv64Asm cb(kRamBase);
    cb.Emit(Rv64Asm::Csrrs(A0, kCsrMhartid, X0));
    size_t br_c1 = cb.Count();
    cb.Emit(Rv64Asm::Nop());

    for (int pass = 0; pass < 2; ++pass) {
      EmitCopyLine64(cb, kM_Zero,   kOutBase0 + 0x000ULL);
      EmitCopyLine64(cb, kM_Star16, kOutBase0 + 0x040ULL);
      EmitCopyLine64(cb, kM_Tpl16,  kOutBase0 + 0x080ULL);
      EmitCopyLine64(cb, kM_Star32, kOutBase0 + 0x0C0ULL);
      EmitCopyLine64(cb, kM_Raw64,  kOutBase0 + 0x100ULL);
    }
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 0, 1ULL);
    cb.Emit(Rv64Asm::Jal(X0, 0));

    uint64_t c1_pc = cb.Pc();
    cb.Patch(br_c1, Rv64Asm::Bne(A0, X0, static_cast<int32_t>(c1_pc - (kRamBase + br_c1 * 4ULL))));
    for (int pass = 0; pass < 2; ++pass) {
      EmitCopyLine64(cb, kM_Raw64,  kOutBase1 + 0x100ULL);
      EmitCopyLine64(cb, kM_Star32, kOutBase1 + 0x0C0ULL);
      EmitCopyLine64(cb, kM_Tpl16,  kOutBase1 + 0x080ULL);
      EmitCopyLine64(cb, kM_Star16, kOutBase1 + 0x040ULL);
      EmitCopyLine64(cb, kM_Zero,   kOutBase1 + 0x000ULL);
    }
    cb.Emit(Rv64Asm::FenceRwRw());
    EmitWriteMbox(cb, 1, 1ULL);
    cb.Emit(Rv64Asm::Jal(X0, 0));

    cb.WriteToRam(ch.mem);
    ch.ResetCluster(/*cache_en=*/false, /*ras_mode=*/0);
    ch.dut->l2_tpl64_wr_valid_i = 1;
    ch.dut->l2_tpl64_wr_idx_i   = 0;
    ch.dut->l2_tpl64_wr_data_i  = kPteTpl;
    ch.Step();
    ch.dut->l2_tpl64_wr_valid_i = 0;
    ch.ClearStats();

    bool d0_ok = ch.WaitMbox0Eq(1ULL, 40000);
    bool d1_ok = ch.WaitMbox1Eq(1ULL, 40000);

    uint32_t hits   = ch.dut->l2_total_hits_o;
    uint32_t misses = ch.dut->l2_total_misses_o;
    uint32_t zhits  = ch.dut->l2_zero_hits_obs_o;
    uint32_t c16    = ch.dut->l2_total_comp_16b_o;
    uint32_t c32    = ch.dut->l2_total_comp_32b_o;

    std::printf(
        "  [C4 TELEMETRY] hits=%u misses=%u zero_hits=%u comp16_hits=%u comp32_hits=%u "
        "tl_d_handshakes=%llu folded_link_beats=%llu CE={16B:0x%02x, 32B:0x%02x, 64B:0x%02x}\n",
        hits, misses, zhits, c16, c32,
        static_cast<unsigned long long>(ch.tl_d_handshakes),
        static_cast<unsigned long long>(ch.tl_d_folded_beats_sum),
        ch.obs_ce_by_mode[1], ch.obs_ce_by_mode[3], ch.obs_ce_by_mode[5]);

    AUDIT_CHECK(d0_ok && d1_ok &&
                LinesEqual(ch.ReadLine(kOutBase0 + 0x000ULL), lz) &&
                LinesEqual(ch.ReadLine(kOutBase0 + 0x040ULL), ls1) &&
                LinesEqual(ch.ReadLine(kOutBase0 + 0x080ULL), lt1) &&
                LinesEqual(ch.ReadLine(kOutBase0 + 0x0C0ULL), ls3) &&
                LinesEqual(ch.ReadLine(kOutBase0 + 0x100ULL), lrw) &&
                LinesEqual(ch.ReadLine(kOutBase1 + 0x000ULL), lz) &&
                LinesEqual(ch.ReadLine(kOutBase1 + 0x040ULL), ls1) &&
                LinesEqual(ch.ReadLine(kOutBase1 + 0x080ULL), lt1) &&
                LinesEqual(ch.ReadLine(kOutBase1 + 0x0C0ULL), ls3) &&
                LinesEqual(ch.ReadLine(kOutBase1 + 0x100ULL), lrw),
                "C4a: Both Core 0 & Core 1 interleaved 64B readbacks across all 5 modes 100%% exact");
    AUDIT_CHECK(zhits > 0 && c16 > 0 && c32 > 0 &&
                ch.obs_ce_by_mode[1] == 0x03 &&
                ch.obs_ce_by_mode[3] == 0x0F &&
                ch.obs_ce_by_mode[5] == 0xFF,
                "C4b: Observed real sub-array CE masks (ZERO=0x00, 16B=0x03, 32B=0x0F, RAW=0xFF) & residency");
  }
}

// A failed AXI slave retains OLD. Hart 1 evicts the target, then either verifies
// all eight NEW words or publishes the exact trapping PC and mcause to MMIO.
enum class DirtyOrigin { Release, Probe, PrivateCache };

static void RunDirtyWriteback(uint8_t response, bool sentinel, unsigned delay, DirtyOrigin origin,
                              unsigned good_writes = 0) {
  const bool natural = origin == DirtyOrigin::PrivateCache;
  const bool solicited = origin != DirtyOrigin::Release;
  const uint32_t target = solicited ? 0x80041000U : 0x80020240U;
  constexpr uint32_t trap_vector = 0x80001000U;
  constexpr uint32_t probe_trap_vector = 0x80001200U;
  constexpr uint32_t peer_ready = 0x11;
  constexpr uint32_t mismatch = 0xBADU;
  constexpr uint32_t success = 0x600DU;
  ClusterAuditHarness h;
  Line64B old_line = MakeRaw64Line(0xabd12);
  Line64B new_line = MakeRaw64Line(0x6a959);
  h.WriteLine(target, old_line);
  h.watch_writeback = true;
  h.watched_line = target;
  h.b_delay = delay;
  h.good_writes_before_error = good_writes;

  Rv64Asm program(kRamBase);
  program.Emit(Rv64Asm::Csrrs(A0, kCsrMhartid, X0));
  const auto branch_peer = program.Count();
  program.Emit(Rv64Asm::Nop());
  program.EmitLiU32(S0, target);
  program.Emit(Rv64Asm::Ld(T0, S0, 0));
  if (natural) {
    EmitStoreLine64(program, target, new_line);
    program.Emit(Rv64Asm::FenceRwRw());
  }
  EmitWriteMbox(program, 0, 1);
  program.Emit(Rv64Asm::Jal(X0, 0));
  program.Patch(branch_peer, Rv64Asm::Bne(A0, X0, static_cast<int32_t>(
      program.Pc() - (kRamBase + 4 * branch_peer))));
  if (solicited) {
    // Separate private code pages before arming the owner's dirty probe.
    const uint32_t peer_start = 0x80002000U;
    program.Emit(Rv64Asm::Jal(X0, static_cast<int32_t>(peer_start - program.Pc())));
    while (program.Pc() < peer_start) program.Emit(Rv64Asm::Nop());
  }
  program.EmitLiU32(T0, trap_vector);
  program.Emit(Rv64Asm::Csrrw(X0, kCsrMtvec, T0));
  if (solicited) {
    program.Emit(Rv64Asm::Addi(S1, X0, 0));
    EmitWriteMbox(program, 1, peer_ready);
  }
  EmitWaitHostStep(program, 1);
  uint64_t probe_pc = 0;
  if (solicited) {
    program.EmitLiU32(S0, target);
    probe_pc = program.Pc();
    program.Emit(Rv64Asm::Ld(T0, S0, 0));
    // Force a cold observation after the owner handoff. In 4:2 RAS mode the
    // primary/buddy pair can survive a stream of same-set bypass refills.
    program.Emit((2U << 20) | (S0 << 15) | (2U << 12) | 0x0FU);  // cbo.flush (s0)
    program.Emit(Rv64Asm::FenceRwRw());
  }
  for (unsigned k = 1; k <= 10; ++k) {
    const uint32_t pa = target + k * 0x2000U;
    h.WriteLine(pa, MakeRaw64Line(0x271e00 + k));
    program.EmitLiU32(S0, pa);
    program.Emit(Rv64Asm::Ld(T0, S0, 0));
  }
  program.EmitLiU32(S0, target);
  const uint64_t watched_pc = program.Pc();
  std::array<size_t, 8> mismatch_branch{};
  for (unsigned word = 0; word < 8; ++word) {
    program.Emit(Rv64Asm::Ld(T0, S0, 8 * word));
    program.EmitLi64(T1, T2, new_line[word]);
    mismatch_branch[word] = program.Count();
    program.Emit(Rv64Asm::Nop());
  }
  EmitWriteMbox(program, 1, success);
  program.Emit(Rv64Asm::Jal(X0, 0));
  for (const auto pos : mismatch_branch)
    program.Patch(pos, Rv64Asm::Bne(T0, T1, static_cast<int32_t>(
        program.Pc() - (kRamBase + 4 * pos))));
  // On the historical bank, identify an exact OLD line separately from an
  // arbitrary mismatch. The commit observation also works with MMIO clamped.
  for (unsigned word = 0; word < 8; ++word) {
    program.Emit(Rv64Asm::Ld(T0, S0, 8 * word));
    program.EmitLi64(T1, T2, old_line[word]);
    mismatch_branch[word] = program.Count();
    program.Emit(Rv64Asm::Nop());
  }
  h.old_loop_pc = program.Pc();
  program.Emit(Rv64Asm::Jal(X0, 0));
  for (const auto pos : mismatch_branch)
    program.Patch(pos, Rv64Asm::Bne(T0, T1, static_cast<int32_t>(
        program.Pc() - (kRamBase + 4 * pos))));
  EmitWriteMbox(program, 1, mismatch);
  program.Emit(Rv64Asm::Jal(X0, 0));
  program.WriteToRam(h.mem);

  Rv64Asm trap(trap_vector);
  trap.Emit(Rv64Asm::Csrrs(T2, kCsrMepc, X0));
  if (solicited) {
    trap.EmitLiU32(T1, static_cast<uint32_t>(probe_pc));
    trap.Emit(Rv64Asm::Beq(T2, T1, static_cast<int32_t>(probe_trap_vector - trap.Pc())));
    // A second precise fault only counts if the triggering request faulted too.
    trap.Emit(Rv64Asm::Bne(S1, X0, 8));
    trap.Emit(Rv64Asm::Jal(X0, 0));
  }
  trap.EmitLiU32(T1, static_cast<uint32_t>(watched_pc));
  const auto bad_epc = trap.Count();
  trap.Emit(Rv64Asm::Nop());
  trap.Emit(Rv64Asm::Csrrs(T0, kCsrMcause, X0));
  trap.Emit(Rv64Asm::Addi(T1, X0, 5));
  const auto bad_cause = trap.Count();
  trap.Emit(Rv64Asm::Nop());
  // The sentinel clamps writes, including MMIO. Check both CSRs in the
  // hart and observe retirement of its success loop independently of stores.
  if (!sentinel) {
    trap.EmitLi32(A2, kClusterCsrBase);
    trap.Emit(Rv64Asm::Sd(A2, T2, 0x60));
    trap.Emit(Rv64Asm::Sd(A2, T0, 0x68));
  }
  h.trap_loop_pc = trap.Pc();
  trap.Emit(Rv64Asm::Jal(X0, 0));
  trap.Patch(bad_epc, Rv64Asm::Bne(T2, T1, static_cast<int32_t>(
      trap.Pc() - (trap_vector + bad_epc * 4))));
  trap.Patch(bad_cause, Rv64Asm::Bne(T0, T1, static_cast<int32_t>(
      trap.Pc() - (trap_vector + bad_cause * 4))));
  trap.Emit(Rv64Asm::Jal(X0, 0));
  trap.WriteToRam(h.mem);
  if (solicited) {
    Rv64Asm first_fault(probe_trap_vector);
    first_fault.Emit(Rv64Asm::Csrrs(T0, kCsrMcause, X0));
    first_fault.Emit(Rv64Asm::Addi(T1, X0, 5));
    first_fault.Emit(Rv64Asm::Beq(T0, T1, 8));
    first_fault.Emit(Rv64Asm::Jal(X0, 0));
    first_fault.Emit(Rv64Asm::Addi(S1, X0, 1));
    first_fault.Emit(Rv64Asm::Addi(T2, T2, 4));
    first_fault.Emit(Rv64Asm::Csrrw(X0, kCsrMepc, T2));
    first_fault.Emit(Rv64Asm::Mret());
    first_fault.WriteToRam(h.mem);
  }

  h.ResetCluster(natural || !solicited, solicited ? 3 : 0);
  h.dut->sentinel_en_i = sentinel;
  AUDIT_CHECK(h.WaitMbox0Eq(1) && (!solicited || h.WaitMbox1Eq(peer_ready)) && h.watched_ar == 1 &&
              h.watched_aw == 0 && LinesEqual(h.ReadLine(target), old_line),
              "dirty writeback: hart 0 warmed the target before fault injection");
  h.write_response = response;
  if (solicited) {
    if (!natural) {
      SetW512(reinterpret_cast<uint32_t*>(&h.dut->tlc_probe_wb_line_i), new_line);
      h.dut->tlc_probe_dirty_i = 1;
    }
    h.SignalHostStep(1);
  } else {
    h.dut->tlc_rel_req_valid_i = h.dut->tlc_rel_req_dirty_i = 1;
    h.dut->tlc_rel_req_param_i = 1;
    h.dut->tlc_rel_req_size_i = 6;
    h.dut->tlc_rel_req_addr_i[0] = target;
    h.dut->tlc_rel_req_addr_i[1] = 0;
    SetW512(reinterpret_cast<uint32_t*>(&h.dut->tlc_rel_req_line_i), new_line);
    h.Step();
    h.dut->tlc_rel_req_valid_i = 0;
  }
  for (unsigned i = 0; i < 4000 && !(h.watched_b && (solicited || h.rel_ack_fires[0])); ++i) h.Step();
  h.dut->tlc_probe_dirty_i = 0;
  h.Step();
  const unsigned beats = solicited ? h.probe_data_beats : h.release_data_beats;
  if (!natural) {
    AUDIT_CHECK(beats == 8 && h.rel_ack_fires[0] == unsigned(!solicited) &&
                h.watched_aw == 1 && h.watched_w == 8 && h.watched_b == 1,
                "dirty writeback: eight matching C beats, correct ack count, and one target writeback");
    AUDIT_CHECK(LinesEqual(h.ReadLine(target), response ? old_line : new_line),
                "dirty writeback: backing store reflects selected B response");
  }

  const unsigned warm_ar = h.watched_ar;
  if (!solicited) h.SignalHostStep(1);
  const bool error = response != 0;
  for (unsigned i = 0; i < 40000; ++i) {
    h.Step();
    if (h.old_loop_retires >= 2) break;
    if (error ? (h.trap_loop_retires >= 2 && (sentinel || h.dut->mailbox1_o == 5))
              : (h.dut->mailbox1_o == success || h.dut->mailbox1_o == mismatch)) break;
  }
  std::printf("C%d ways=4:%d B=%u delay=%u sentinel=%d C=%u ack=%llu"
              " AW=%u W=%u B_count=%u peer_AR=%u RAS=%d fault=%d trap_retires=%u old_line_retires=%u peer=0x%llx mbox_pc=0x%llx\n",
              natural ? 7 : (solicited ? 6 : 5), CLUSTER_DATA_WAYS, response, delay, sentinel, beats,
              static_cast<unsigned long long>(h.rel_ack_fires[0]), h.watched_aw, h.watched_w,
              h.watched_b, h.watched_ar - warm_ar, h.seen_uncorr, int(h.dut->sentinel_fault_o),
              h.trap_loop_retires, h.old_loop_retires,
              static_cast<unsigned long long>(h.dut->mailbox1_o),
              static_cast<unsigned long long>(h.dut->mailbox0_o));
  if (natural) {
    unsigned backing_new = 0;
    bool known_words = true;
    const auto backing = h.ReadLine(target);
    for (unsigned word = 0; word < 8; ++word) {
      if (backing[word] == new_line[word]) ++backing_new;
      else if (backing[word] != old_line[word]) known_words = false;
    }
    std::printf("NATURAL ways=4:%d B=%u delay=%u sentinel=%d good_before_error=%u"
                " puts=%u tagged=%u offset_mask=0x%x failed_B=%u AR_after_failed_B=%u backing_NEW_words=%u\n",
                CLUSTER_DATA_WAYS, response, delay, sentinel, good_writes, h.owner_puts, h.tagged_owner_puts,
                h.owner_put_word_mask, h.failed_b, h.ar_after_failed_b, backing_new);
    AUDIT_CHECK(!h.probe_data_beats && !h.release_data_beats && h.owner_puts > 0 &&
                h.owner_puts == h.tagged_owner_puts && (error || h.owner_put_word_mask == 0xff),
                "private dirty drain: hart 0 wrote a full line using tagged A Puts with zero injected C data");
    const unsigned expected_bursts = error ? good_writes + 1 : 8;
    AUDIT_CHECK(known_words && backing_new == (error ? good_writes : 8) &&
                h.watched_aw == expected_bursts && h.watched_w == 8 * expected_bursts &&
                h.watched_b == expected_bursts && h.failed_b == unsigned(error),
                "private dirty drain: exact committed words and AXI write responses");
  }
  const bool no_later_ar = natural ? h.ar_after_failed_b == 0 : h.watched_ar == warm_ar;
  AUDIT_CHECK(!h.old_loop_retires && (error ? (h.trap_loop_retires >= 2 && no_later_ar &&
                       (sentinel ? h.dut->cluster_bus_clamp_o && h.dut->mailbox1_o == (solicited ? peer_ready : 0)
                                 : h.dut->mailbox1_o == 5 && h.dut->mailbox0_o == watched_pc))
                    : (h.dut->mailbox1_o == success && h.watched_ar > warm_ar && h.trap_loop_retires == 0)),
              "dirty writeback: peer faults at the target load or verifies every NEW word");
  AUDIT_CHECK(h.seen_uncorr == error && bool(h.dut->sentinel_fault_o) == (sentinel && error),
              "dirty writeback: RAS and sentinel agree with injection");
}

// Compare in the hart so that a clamped MMIO store is never the result oracle.
static uint64_t EmitVerifyLine(Rv64Asm& code, uint32_t pa, const Line64B& line, uint64_t mismatch_pc) {
  code.EmitLiU32(S0, pa);
  const uint64_t first_load = code.Pc();
  for (unsigned word = 0; word < line.size(); ++word) {
    code.Emit(Rv64Asm::Ld(T0, S0, 8 * word));
    code.EmitLi64(T1, T2, line[word]);
    code.Emit(Rv64Asm::Beq(T0, T1, 8));
    code.Emit(Rv64Asm::Jal(X0, static_cast<int32_t>(mismatch_pc - code.Pc())));
  }
  return first_load;
}

static void RunSecondDirtyLine(uint8_t response, bool sentinel, bool same_bank) {
  constexpr uint32_t x = 0x80041000;
  const uint32_t y = same_bank ? x + 128 : x + 64;
  constexpr uint32_t peer_base = 0x80004000, old_check = 0x80004800;
  constexpr uint32_t bad_pc = 0x80004c00, trap_base = 0x80006000;
  const auto old_x = MakeRaw64Line(0x11a5), new_x = MakeRaw64Line(0x22b6);
  const auto old_y = MakeRaw64Line(0x33c7), new_y = MakeRaw64Line(0x44d8);
  ClusterAuditHarness h;
  auto& line = h.second;
  line.pa = y;
  h.watched_line = x;
  h.watch_writeback = true;
  h.b_delay = 9;
  h.WriteLine(x, old_x);
  h.WriteLine(y, old_y);
  constexpr uint32_t scratch = 0x80180000;
  for (unsigned i = 0; i < 8; ++i)
    h.WriteLine(scratch + (y & 0x1fc0) + i * 0x2000, MakeRaw64Line(0xc500 + i));

  Rv64Asm owner(kRamBase);
  owner.Emit(Rv64Asm::Csrrs(A0, kCsrMhartid, X0));
  owner.Emit(Rv64Asm::Beq(A0, X0, 8));
  owner.Emit(Rv64Asm::Jal(X0, static_cast<int32_t>(peer_base - owner.Pc())));
  for (const uint32_t pa : {x, y}) {
    owner.EmitLiU32(S0, pa);
    owner.Emit(Rv64Asm::Ld(T0, S0, 0));
    EmitStoreLine64(owner, pa, pa == x ? new_x : new_y);
  }
  owner.Emit(Rv64Asm::FenceRwRw());
  EmitVerifyLine(owner, x, new_x, bad_pc);
  EmitVerifyLine(owner, y, new_y, bad_pc);
  EmitWriteMbox(owner, 0, 1);
  EmitWaitHostStep(owner, 2);
  EmitEvictWbL1dLine(owner, y, scratch);
  line.owner_done.pc = owner.Pc();
  owner.Emit(Rv64Asm::Jal(X0, 0));
  owner.WriteToRam(h.mem);

  Rv64Asm peer(peer_base);
  peer.EmitLiU32(T0, trap_base);
  peer.Emit(Rv64Asm::Csrrw(X0, kCsrMtvec, T0));
  EmitWriteMbox(peer, 1, 1);
  EmitWaitHostStep(peer, 1);
  peer.EmitLiU32(S0, x);
  const uint64_t x_load = peer.Pc();
  peer.Emit(Rv64Asm::Ld(T0, S0, 0));
  peer.EmitLi64(T1, T2, new_x[0]);
  peer.Emit(Rv64Asm::Beq(T0, T1, 8));
  peer.Emit(Rv64Asm::Jal(X0, static_cast<int32_t>(bad_pc - peer.Pc())));
  line.first_ok.pc = peer.Pc();
  peer.Emit(Rv64Asm::Nop());
  const uint64_t after_x = peer.Pc();
  EmitWaitHostStep(peer, 3);
  const uint64_t y_load = EmitVerifyLine(peer, y, new_y, old_check);
  line.peer_new.pc = peer.Pc();
  peer.Emit(Rv64Asm::Jal(X0, 0));
  peer.WriteToRam(h.mem);
  Rv64Asm old(old_check);
  EmitVerifyLine(old, y, old_y, bad_pc);
  h.old_loop_pc = old.Pc();
  old.Emit(Rv64Asm::Jal(X0, 0));
  old.WriteToRam(h.mem);
  Rv64Asm bad(bad_pc);
  line.peer_bad.pc = bad.Pc();
  bad.Emit(Rv64Asm::Jal(X0, 0));
  bad.WriteToRam(h.mem);

  Rv64Asm trap(trap_base);
  trap.Emit(Rv64Asm::Csrrs(T0, kCsrMcause, X0));
  trap.Emit(Rv64Asm::Addi(T1, X0, 5));
  trap.Emit(Rv64Asm::Beq(T0, T1, 8));
  trap.Emit(Rv64Asm::Jal(X0, static_cast<int32_t>(bad_pc - trap.Pc())));
  trap.Emit(Rv64Asm::Csrrs(T0, kCsrMepc, X0));
  trap.EmitLiU32(T1, x_load);
  const auto check_y = trap.Count();
  trap.Emit(Rv64Asm::Nop());
  trap.EmitLiU32(T1, after_x);
  line.first_fault.pc = trap.Pc();
  trap.Emit(Rv64Asm::Csrrw(X0, kCsrMepc, T1));
  trap.Emit(Rv64Asm::Mret());
  trap.Patch(check_y, Rv64Asm::Bne(T0, T1, static_cast<int32_t>(trap.Pc() - (trap_base + 4 * check_y))));
  trap.EmitLiU32(T1, y_load);
  trap.Emit(Rv64Asm::Beq(T0, T1, 8));
  trap.Emit(Rv64Asm::Jal(X0, static_cast<int32_t>(bad_pc - trap.Pc())));
  h.trap_loop_pc = trap.Pc();
  trap.Emit(Rv64Asm::Jal(X0, 0));
  trap.WriteToRam(h.mem);

  h.ResetCluster(true, 3);
  h.dut->sentinel_en_i = sentinel;
  const bool ready = h.WaitMbox0Eq(1) && h.WaitMbox1Eq(1) &&
                     !h.owner_puts && !h.watched_aw && !line.aw && !line.puts &&
                     LinesEqual(h.ReadLine(x), old_x) && LinesEqual(h.ReadLine(y), old_y);
  AUDIT_CHECK(ready && ((ClusterBank2(x) == ClusterBank2(y)) == same_bank),
              "C8: hart 0 verified NEW in both private lines while both backing lines held OLD");
  h.write_response = response;  // Only the AXI slave for X can return the injected error.
  h.SignalHostStep(1);
  for (unsigned i = 0; i < 30000 && !line.first_ok.visits && !line.first_fault.visits; ++i) h.Step();
  const bool first_done = response ? line.first_fault.visits && !line.first_ok.visits :
                                     line.first_ok.visits && !line.first_fault.visits;
  const unsigned x_bursts = response ? 1 : 8;
  AUDIT_CHECK(first_done && h.watched_aw == x_bursts && h.watched_w == 8 * x_bursts &&
              h.owner_puts && h.tagged_owner_puts == h.owner_puts &&
              h.watched_b == x_bursts && h.failed_b == unsigned(response != 0) &&
              LinesEqual(h.ReadLine(x), response ? old_x : new_x) &&
              bool(h.dut->cluster_bus_clamp_o) == bool(response && sentinel),
              "C8: first line completed with the selected BRESP and hart 1 verified its load outcome");

  h.SignalHostStep(2);
  for (unsigned i = 0; i < 30000 && line.owner_done.visits < 2; ++i) h.Step();
  const auto y_ar_before_peer = line.ar;
  h.SignalHostStep(3);
  for (unsigned i = 0; i < 30000 && h.trap_loop_retires < 2 && h.old_loop_retires < 2 &&
       line.peer_new.visits < 2 && line.peer_bad.visits < 2; ++i) h.Step();
  const bool clamped = response && sentinel;
  const bool backing_old = LinesEqual(h.ReadLine(y), old_y);
  const bool backing_new = LinesEqual(h.ReadLine(y), new_y);
  const auto peer_ar = line.ar - y_ar_before_peer;
  std::printf("C8 ways=4:%d B=%u sentinel=%d owner_verified=%d X_bank=%u Y_bank=%u"
              " X_put=%u X_tag=%u X_AW=%u X_W=%u X_B=%u X_failed_B=%u X_fault=%u X_ok=%u X_B_error_cycle=%u"
              " clamp_cycle=%u Y_first_put_cycle=%u Y_put=%u Y_tag=%u Y_deny=%u Y_mask=0x%x"
              " Y_AW=%u Y_W=%u Y_B=%u Y_AR_after_X_error=%u Y_peer_AR=%u Y_backing_OLD=%d Y_backing_NEW=%d"
              " owner_done=%u Y_NEW=%u Y_OLD=%u Y_fault=%u Y_bad=%u X_pc=0x%llx Y_pc=0x%llx\n",
              CLUSTER_DATA_WAYS, response, sentinel, ready, ClusterBank2(x), ClusterBank2(y),
              h.owner_puts, h.tagged_owner_puts, h.watched_aw, h.watched_w, h.watched_b, h.failed_b, line.first_fault.visits,
              line.first_ok.visits, line.first_b_error, line.first_clamp, line.first_put,
              line.puts, line.tagged, line.denied, line.word_mask, line.aw, line.w, line.b,
              line.ar_after_x_error, peer_ar, backing_old, backing_new, line.owner_done.visits, line.peer_new.visits,
              h.old_loop_retires, h.trap_loop_retires, line.peer_bad.visits,
              static_cast<unsigned long long>(x_load), static_cast<unsigned long long>(y_load));
  std::fflush(stdout);  // Keep the observation intact when stderr reports a failing control.
  AUDIT_CHECK(!h.probe_data_beats && !h.release_data_beats && line.owner_done.visits >= 2 &&
              !line.peer_bad.visits && h.seen_uncorr == bool(response) &&
              bool(h.dut->sentinel_fault_o) == clamped && bool(h.dut->cluster_bus_clamp_o) == clamped,
              "C8: owner finished eviction, no injected C payload, sentinel and RAS match the injection");
  if (clamped) {
    AUDIT_CHECK(line.first_b_error && line.first_clamp >= line.first_b_error &&
                line.first_put >= line.first_clamp && line.puts == 8 && line.tagged == 8 &&
                line.denied == 8 && line.word_mask == 0xff && !line.aw && !line.w && !line.b &&
                backing_old && !line.ar_after_x_error && !peer_ar && h.trap_loop_retires >= 2 &&
                !h.old_loop_retires && !line.peer_new.visits,
                "C8: clamped Y reaches its bank without AXI writes and hart 1 faults precisely on Y");
  } else {
    AUDIT_CHECK(line.puts == 8 && line.tagged == 8 && !line.denied && line.word_mask == 0xff &&
                line.aw == 8 && line.w == 64 && line.b == 8 && backing_new &&
                line.peer_new.visits >= 2 && !h.old_loop_retires && !h.trap_loop_retires,
                "C8: healthy Y drains exactly once per word and hart 1 verified the full NEW line");
  }
}

#endif // AUDIT_MODE_CLUSTER

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
#ifdef AUDIT_MODE_CLUSTER
  const bool release_only = argc == 2 && std::strcmp(argv[1], "--writeback-only") == 0;
  const bool natural_only = argc == 2 && std::strcmp(argv[1], "--natural-writeback-only") == 0;
  const bool second_only = argc == 2 && std::strcmp(argv[1], "--second-dirty-only") == 0;
  if (argc == 1) RunRealClusterAuditSuite();
  if (argc == 1 || second_only)
    for (const bool same_bank : {false, true})
      for (const uint8_t response : {0, 2, 3})
        for (const bool sentinel : {false, true}) RunSecondDirtyLine(response, sentinel, same_bank);
  if (!second_only) {
    for (const uint8_t response : {0, 2, 3})
      for (const bool sentinel : {false, true})
        for (const unsigned delay : {0U, 9U}) {
          if (!natural_only) {
            RunDirtyWriteback(response, sentinel, delay, DirtyOrigin::Release);
            RunDirtyWriteback(response, sentinel, delay, DirtyOrigin::Probe);
          }
          if (!release_only) RunDirtyWriteback(response, sentinel, delay, DirtyOrigin::PrivateCache);
        }
    if (!release_only)
      for (const uint8_t response : {2, 3})
        for (const unsigned good_writes : {3U, 7U})
          RunDirtyWriteback(response, false, 9, DirtyOrigin::PrivateCache, good_writes);
  }
#else
  RunFullBankAuditSuite();
#endif
  std::printf("========================================================================\n");
  std::printf(" AUDIT SUMMARY: %d passed, %d failed -> %s\n",
              g_pass, g_fail, (g_fail == 0) ? "PASS" : "FAIL");
  std::printf("========================================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
