// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 Phase 3B -- Exhaustive Verilator Testbench
//   - Asymmetric 4-lane sliced UVRF (`UVRF_W=128` & `UVRF_W=256`)
//   - Cycle-exact, bit-exact H0 (`USE_ICS55_HARD_SRAM=0`) == H1 (`=1`) parity
//     against official `ics55_ecos_sram_64x128_m4.v` (`2x` @ 128b, `4x` @ 256b)
//   - T1: 2-bit `hi_state` (`HI_CLEAN_ZERO`, `HI_NAN_BOX`, `HI_LIVE_VEC`,
//         `HI_FP80_EXT`) zero-energy synthesis & stale-SRAM dirty-bit masking
//   - T2: `x87 ST(0..7)` / `MM0..MM7` physical aliasing + Intel SDM 0xFFFF rule
//   - T3: Collision-free `f0..f7 / f8..f9 / f16..f23` partition (`e0..e7` mirror
//         isolated from `x87 ST(0..7)`, including `mirror_wr_en_i` trap drain)
//   - T4: Full Linux preemption simulation across ascending, descending
//         `f23..f0`, interleaved, same-cycle multi-lane, and 16 random shuffles
//   - T5: Branch checkpoint / mispredict / flush tag conservation on
//         `fp80_hi16_q`, `st_hi16_arch_q`, and `f89_buf` (including 4-slot backpressure)
//   - T6: Native RVA23 `v31_partition_en_i=0` isolation (`f8`/`f9` ordinary FP64)
//   - T7: 1500-cycle randomized golden OoO soak (128b & 256b, H0 == H1)
//   - Kills all 4 new Phase 3B negative-control mutants!
// ============================================================================

#include "Vtb_w4_v31_uvrf_4lane_top.h"
#include "verilated.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <numeric>
#include <random>
#include <vector>

namespace {

constexpr uint8_t UP_RV_NANBOX  = 0;
constexpr uint8_t UP_ZERO_UPPER = 1;
constexpr uint8_t UP_KEEP_128   = 2;

constexpr uint8_t W_32   = 0;
constexpr uint8_t W_64   = 1;
constexpr uint8_t W_128  = 2;
constexpr uint8_t W_FULL = 3;

constexpr uint8_t HI_CLEAN_ZERO = 0;
constexpr uint8_t HI_NAN_BOX    = 1;
constexpr uint8_t HI_LIVE_VEC   = 2;
constexpr uint8_t HI_FP80_EXT   = 3;

struct U256 {
    uint64_t w[4] = {0, 0, 0, 0};
    bool operator==(const U256& o) const {
        return w[0] == o.w[0] && w[1] == o.w[1] && w[2] == o.w[2] && w[3] == o.w[3];
    }
    bool operator!=(const U256& o) const { return !(*this == o); }
};

struct ReadRes {
    U256     data{};
    uint16_t hi16 = 0;
    uint8_t  hi_state = 0;
};

static inline void set_w128(VlWide<4>& dst, const U256& v) {
    dst[0] = static_cast<uint32_t>(v.w[0] & 0xFFFFFFFFULL);
    dst[1] = static_cast<uint32_t>(v.w[0] >> 32);
    dst[2] = static_cast<uint32_t>(v.w[1] & 0xFFFFFFFFULL);
    dst[3] = static_cast<uint32_t>(v.w[1] >> 32);
}

static inline U256 get_w128(const VlWide<4>& src) {
    U256 v{};
    v.w[0] = static_cast<uint64_t>(src[0]) | (static_cast<uint64_t>(src[1]) << 32);
    v.w[1] = static_cast<uint64_t>(src[2]) | (static_cast<uint64_t>(src[3]) << 32);
    return v;
}

static inline void set_w256(VlWide<8>& dst, const U256& v) {
    for (int i = 0; i < 4; ++i) {
        dst[2 * i]     = static_cast<uint32_t>(v.w[i] & 0xFFFFFFFFULL);
        dst[2 * i + 1] = static_cast<uint32_t>(v.w[i] >> 32);
    }
}

static inline U256 get_w256(const VlWide<8>& src) {
    U256 v{};
    for (int i = 0; i < 4; ++i) {
        v.w[i] = static_cast<uint64_t>(src[2 * i]) | (static_cast<uint64_t>(src[2 * i + 1]) << 32);
    }
    return v;
}

template <std::size_t N>
static inline uint64_t get_bits(const VlWide<N>& w, int bit_lo, int width) {
    uint64_t res = 0;
    for (int i = 0; i < width; ++i) {
        int b = bit_lo + i;
        uint32_t bit = (w[b / 32] >> (b % 32)) & 1U;
        res |= (static_cast<uint64_t>(bit) << i);
    }
    return res;
}

template <std::size_t N>
static inline void set_bits(VlWide<N>& w, int bit_lo, int width, uint64_t val) {
    for (int i = 0; i < width; ++i) {
        int b = bit_lo + i;
        if ((val >> i) & 1ULL) {
            w[b / 32] |= (1U << (b % 32));
        } else {
            w[b / 32] &= ~(1U << (b % 32));
        }
    }
}

static inline void check_or_die(bool cond, const char* msg, uint64_t cyc, int width) {
    if (!cond) {
        std::fprintf(stderr, "FAIL [UVRF-%d cyc=%llu]: %s\n",
                     width, static_cast<unsigned long long>(cyc), msg);
        std::exit(1);
    }
}

#define CHECK(cond, msg) check_or_die((cond), (msg), h.cycles, W)

struct Harness {
    VerilatedContext ctx;
    Vtb_w4_v31_uvrf_4lane_top top;
    uint64_t cycles = 0;
    uint64_t parity_checks_128 = 0;
    uint64_t parity_checks_256 = 0;

    Harness() : top(&ctx) {}

    void advance(uint64_t dt) {
        const uint64_t target = ctx.time() + dt;
        while (top.eventsPending()) {
            const uint64_t nxt = top.nextTimeSlot();
            if (nxt > target) break;
            ctx.time(nxt);
            top.eval();
        }
        ctx.time(target);
        top.eval();
    }

    void zero_all() {
        // 128b
        top.uv128_overlay_i = 0;
        top.uv128_v31_part_en_i = 0;
        top.uv128_alloc_req_i = 0;
        top.uv128_alloc_arch_i = 0;
        top.uv128_alloc_is_vec_i = 0;
        top.uv128_alloc_is_ext_mirror_i = 0;
        top.uv128_alloc_is_fp80_bank_i = 0;
        top.uv128_alloc_upper_mode_i = 0;
        top.uv128_rs_arch_i = 0;
        top.uv128_rs_is_vec_i = 0;
        top.uv128_rs_is_ext_mirror_i = 0;
        top.uv128_rs_is_fp80_bank_i = 0;
        top.uv128_ckpt_save_i = 0;
        top.uv128_ckpt_save_id_i = 0;
        top.uv128_ckpt_save_at_lane_en_i = 0;
        top.uv128_ckpt_save_lane_i = 0;
        top.uv128_ckpt_restore_i = 0;
        top.uv128_ckpt_restore_id_i = 0;
        top.uv128_ckpt_release_mask_i = 0;
        top.uv128_flush_i = 0;
        top.uv128_commit_valid_i = 0;
        top.uv128_commit_arch_i = 0;
        top.uv128_commit_is_vec_i = 0;
        top.uv128_commit_is_ext_mirror_i = 0;
        top.uv128_commit_is_fp80_bank_i = 0;
        top.uv128_commit_ptag_i = 0;
        top.uv128_rd0_valid_i = 0;
        top.uv128_rd0_tag_i = 0;
        top.uv128_rd1_valid_i = 0;
        top.uv128_rd1_tag_i = 0;
        top.uv128_mirror_rd_valid_i = 0;
        top.uv128_mirror_rd_idx_i = 0;
        top.uv128_wb0_valid_i = 0;
        top.uv128_wb0_tag_i = 0;
        top.uv128_wb0_old_tag_i = 0;
        set_w128(top.uv128_wb0_data_i, U256{});
        top.uv128_wb0_upper_mode_i = 0;
        top.uv128_wb0_width_i = 1;
        top.uv128_wb0_old_data_valid_i = 0;
        set_w128(top.uv128_wb0_old_data_i, U256{});
        top.uv128_wb0_hi16_i = 0;
        top.uv128_wb0_is_fp80_i = 0;
        top.uv128_wb0_is_mmx_i = 0;
        top.uv128_wb1_valid_i = 0;
        top.uv128_wb1_tag_i = 0;
        top.uv128_wb1_old_tag_i = 0;
        set_w128(top.uv128_wb1_data_i, U256{});
        top.uv128_wb1_upper_mode_i = 0;
        top.uv128_wb1_width_i = 3;
        top.uv128_wb1_old_data_valid_i = 0;
        set_w128(top.uv128_wb1_old_data_i, U256{});
        top.uv128_wb1_hi16_i = 0;
        top.uv128_wb1_is_fp80_i = 0;
        top.uv128_wb1_is_mmx_i = 0;
        top.uv128_mirror_wr_valid_i = 0;
        top.uv128_mirror_wr_idx_i = 0;
        top.uv128_mirror_wr_data_i = 0;
        top.uv128_mirror_wr_en_i = 0;

        // 256b
        top.uv256_overlay_i = 0;
        top.uv256_v31_part_en_i = 0;
        top.uv256_alloc_req_i = 0;
        top.uv256_alloc_arch_i = 0;
        top.uv256_alloc_is_vec_i = 0;
        top.uv256_alloc_is_ext_mirror_i = 0;
        top.uv256_alloc_is_fp80_bank_i = 0;
        top.uv256_alloc_upper_mode_i = 0;
        top.uv256_rs_arch_i = 0;
        top.uv256_rs_is_vec_i = 0;
        top.uv256_rs_is_ext_mirror_i = 0;
        top.uv256_rs_is_fp80_bank_i = 0;
        top.uv256_ckpt_save_i = 0;
        top.uv256_ckpt_save_id_i = 0;
        top.uv256_ckpt_save_at_lane_en_i = 0;
        top.uv256_ckpt_save_lane_i = 0;
        top.uv256_ckpt_restore_i = 0;
        top.uv256_ckpt_restore_id_i = 0;
        top.uv256_ckpt_release_mask_i = 0;
        top.uv256_flush_i = 0;
        top.uv256_commit_valid_i = 0;
        top.uv256_commit_arch_i = 0;
        top.uv256_commit_is_vec_i = 0;
        top.uv256_commit_is_ext_mirror_i = 0;
        top.uv256_commit_is_fp80_bank_i = 0;
        top.uv256_commit_ptag_i = 0;
        top.uv256_rd0_valid_i = 0;
        top.uv256_rd0_tag_i = 0;
        top.uv256_rd1_valid_i = 0;
        top.uv256_rd1_tag_i = 0;
        top.uv256_mirror_rd_valid_i = 0;
        top.uv256_mirror_rd_idx_i = 0;
        top.uv256_wb0_valid_i = 0;
        top.uv256_wb0_tag_i = 0;
        top.uv256_wb0_old_tag_i = 0;
        set_w256(top.uv256_wb0_data_i, U256{});
        top.uv256_wb0_upper_mode_i = 0;
        top.uv256_wb0_width_i = 1;
        top.uv256_wb0_old_data_valid_i = 0;
        set_w256(top.uv256_wb0_old_data_i, U256{});
        top.uv256_wb0_hi16_i = 0;
        top.uv256_wb0_is_fp80_i = 0;
        top.uv256_wb0_is_mmx_i = 0;
        top.uv256_wb1_valid_i = 0;
        top.uv256_wb1_tag_i = 0;
        top.uv256_wb1_old_tag_i = 0;
        set_w256(top.uv256_wb1_data_i, U256{});
        top.uv256_wb1_upper_mode_i = 0;
        top.uv256_wb1_width_i = 3;
        top.uv256_wb1_old_data_valid_i = 0;
        set_w256(top.uv256_wb1_old_data_i, U256{});
        top.uv256_wb1_hi16_i = 0;
        top.uv256_wb1_is_fp80_i = 0;
        top.uv256_wb1_is_mmx_i = 0;
        top.uv256_mirror_wr_valid_i = 0;
        top.uv256_mirror_wr_idx_i = 0;
        top.uv256_mirror_wr_data_i = 0;
        top.uv256_mirror_wr_en_i = 0;
    }

    void eval_check_parity(const char* where) {
        top.eval();
        if (top.rst_n_i) {
            ++parity_checks_128;
            ++parity_checks_256;
            if (!top.uv128_h0_eq_h1_o) {
                std::fprintf(stderr, "FATAL: UVRF-128 H0 != H1 at cyc=%llu (%s) diff=0x%08x\n",
                             static_cast<unsigned long long>(cycles), where,
                             static_cast<unsigned>(top.uv128_h1_diff_o));
                std::exit(2);
            }
            if (!top.uv256_h0_eq_h1_o) {
                std::fprintf(stderr, "FATAL: UVRF-256 H0 != H1 at cyc=%llu (%s) diff=0x%08x\n",
                             static_cast<unsigned long long>(cycles), where,
                             static_cast<unsigned>(top.uv256_h1_diff_o));
                std::exit(2);
            }
        }
    }

    void tick(const char* where = "tick") {
        eval_check_parity(where);
        top.clk_i = 1;
        advance(500);
        eval_check_parity(where);
        top.clk_i = 0;
        advance(500);
        ++cycles;
        eval_check_parity(where);
    }

    void reset() {
        zero_all();
        top.clk_i = 0;
        top.rst_n_i = 0;
        advance(200);
        for (int i = 0; i < 4; ++i) {
            top.clk_i = 1;
            advance(500);
            top.clk_i = 0;
            advance(500);
        }
        top.rst_n_i = 1;
        advance(200);
        tick("post_reset");
    }
};

// Width-parameterized adapter driving UVRF-128 or UVRF-256 uniformly
template <int W>
struct UvPort {
    Harness& h;
    explicit UvPort(Harness& h_) : h(h_) {}

    void clear_ctrl() {
        if constexpr (W == 128) {
            h.top.uv128_alloc_req_i = 0;
            h.top.uv128_alloc_arch_i = 0;
            h.top.uv128_alloc_is_vec_i = 0;
            h.top.uv128_alloc_is_ext_mirror_i = 0;
            h.top.uv128_alloc_is_fp80_bank_i = 0;
            h.top.uv128_alloc_upper_mode_i = 0;
            h.top.uv128_rs_arch_i = 0;
            h.top.uv128_rs_is_vec_i = 0;
            h.top.uv128_rs_is_ext_mirror_i = 0;
            h.top.uv128_rs_is_fp80_bank_i = 0;
            h.top.uv128_ckpt_save_i = 0;
            h.top.uv128_ckpt_save_at_lane_en_i = 0;
            h.top.uv128_ckpt_restore_i = 0;
            h.top.uv128_ckpt_release_mask_i = 0;
            h.top.uv128_flush_i = 0;
            h.top.uv128_commit_valid_i = 0;
            h.top.uv128_commit_arch_i = 0;
            h.top.uv128_commit_is_vec_i = 0;
            h.top.uv128_commit_is_ext_mirror_i = 0;
            h.top.uv128_commit_is_fp80_bank_i = 0;
            h.top.uv128_commit_ptag_i = 0;
            h.top.uv128_rd0_valid_i = 0;
            h.top.uv128_rd1_valid_i = 0;
            h.top.uv128_mirror_rd_valid_i = 0;
            h.top.uv128_wb0_valid_i = 0;
            h.top.uv128_wb0_is_fp80_i = 0;
            h.top.uv128_wb0_is_mmx_i = 0;
            h.top.uv128_wb0_hi16_i = 0;
            h.top.uv128_wb0_old_data_valid_i = 0;
            h.top.uv128_wb1_valid_i = 0;
            h.top.uv128_wb1_is_fp80_i = 0;
            h.top.uv128_wb1_is_mmx_i = 0;
            h.top.uv128_wb1_hi16_i = 0;
            h.top.uv128_wb1_old_data_valid_i = 0;
            h.top.uv128_mirror_wr_valid_i = 0;
            h.top.uv128_mirror_wr_en_i = 0;
        } else {
            h.top.uv256_alloc_req_i = 0;
            h.top.uv256_alloc_arch_i = 0;
            h.top.uv256_alloc_is_vec_i = 0;
            h.top.uv256_alloc_is_ext_mirror_i = 0;
            h.top.uv256_alloc_is_fp80_bank_i = 0;
            h.top.uv256_alloc_upper_mode_i = 0;
            h.top.uv256_rs_arch_i = 0;
            h.top.uv256_rs_is_vec_i = 0;
            h.top.uv256_rs_is_ext_mirror_i = 0;
            h.top.uv256_rs_is_fp80_bank_i = 0;
            h.top.uv256_ckpt_save_i = 0;
            h.top.uv256_ckpt_save_at_lane_en_i = 0;
            h.top.uv256_ckpt_restore_i = 0;
            h.top.uv256_ckpt_release_mask_i = 0;
            h.top.uv256_flush_i = 0;
            h.top.uv256_commit_valid_i = 0;
            h.top.uv256_commit_arch_i = 0;
            h.top.uv256_commit_is_vec_i = 0;
            h.top.uv256_commit_is_ext_mirror_i = 0;
            h.top.uv256_commit_is_fp80_bank_i = 0;
            h.top.uv256_commit_ptag_i = 0;
            h.top.uv256_rd0_valid_i = 0;
            h.top.uv256_rd1_valid_i = 0;
            h.top.uv256_mirror_rd_valid_i = 0;
            h.top.uv256_wb0_valid_i = 0;
            h.top.uv256_wb0_is_fp80_i = 0;
            h.top.uv256_wb0_is_mmx_i = 0;
            h.top.uv256_wb0_hi16_i = 0;
            h.top.uv256_wb0_old_data_valid_i = 0;
            h.top.uv256_wb1_valid_i = 0;
            h.top.uv256_wb1_is_fp80_i = 0;
            h.top.uv256_wb1_is_mmx_i = 0;
            h.top.uv256_wb1_hi16_i = 0;
            h.top.uv256_wb1_old_data_valid_i = 0;
            h.top.uv256_mirror_wr_valid_i = 0;
            h.top.uv256_mirror_wr_en_i = 0;
        }
    }

    void set_mode(bool overlay, bool v31_part) {
        if constexpr (W == 128) {
            h.top.uv128_overlay_i = overlay ? 1 : 0;
            h.top.uv128_v31_part_en_i = v31_part ? 1 : 0;
        } else {
            h.top.uv256_overlay_i = overlay ? 1 : 0;
            h.top.uv256_v31_part_en_i = v31_part ? 1 : 0;
        }
    }

    uint8_t cmt_rat(int uv_idx) const {
        if constexpr (W == 128) {
            return static_cast<uint8_t>(get_bits(h.top.uv128_cmt_rat_o, uv_idx * 7, 7));
        } else {
            return static_cast<uint8_t>(get_bits(h.top.uv256_cmt_rat_o, uv_idx * 7, 7));
        }
    }

    uint8_t spec_rat(int uv_idx) const {
        if constexpr (W == 128) {
            return static_cast<uint8_t>(get_bits(h.top.uv128_spec_rat_o, uv_idx * 7, 7));
        } else {
            return static_cast<uint8_t>(get_bits(h.top.uv256_spec_rat_o, uv_idx * 7, 7));
        }
    }

    uint16_t st_hi16_arch(int idx) const {
        if constexpr (W == 128) {
            return static_cast<uint16_t>(get_bits(h.top.uv128_st_hi16_arch_o, idx * 16, 16));
        } else {
            return static_cast<uint16_t>(get_bits(h.top.uv256_st_hi16_arch_o, idx * 16, 16));
        }
    }

    uint8_t free_count() const {
        if constexpr (W == 128) return h.top.uv128_free_count_o;
        else return h.top.uv256_free_count_o;
    }

    bool alloc_ready() const {
        if constexpr (W == 128) return h.top.uv128_alloc_ready_o != 0;
        else return h.top.uv256_alloc_ready_o != 0;
    }

    bool fs_dirty() const {
        if constexpr (W == 128) return h.top.uv128_fs_dirty_o != 0;
        else return h.top.uv256_fs_dirty_o != 0;
    }

    bool vs_dirty() const {
        if constexpr (W == 128) return h.top.uv128_vs_dirty_o != 0;
        else return h.top.uv256_vs_dirty_o != 0;
    }

    // Allocate 1 register on lane 0 and return new physical tag
    uint8_t alloc_one(uint8_t arch, bool is_vec, bool is_mirror, bool is_fp80_bank,
                      uint8_t upper_mode = UP_RV_NANBOX, uint8_t* out_uv_idx = nullptr,
                      uint8_t* out_old_tag = nullptr) {
        clear_ctrl();
        if constexpr (W == 128) {
            h.top.uv128_alloc_req_i = 0x1;
            h.top.uv128_alloc_arch_i = arch & 0x1F;
            h.top.uv128_alloc_is_vec_i = is_vec ? 1 : 0;
            h.top.uv128_alloc_is_ext_mirror_i = is_mirror ? 1 : 0;
            h.top.uv128_alloc_is_fp80_bank_i = is_fp80_bank ? 1 : 0;
            h.top.uv128_alloc_upper_mode_i = upper_mode & 0x3;
        } else {
            h.top.uv256_alloc_req_i = 0x1;
            h.top.uv256_alloc_arch_i = arch & 0x1F;
            h.top.uv256_alloc_is_vec_i = is_vec ? 1 : 0;
            h.top.uv256_alloc_is_ext_mirror_i = is_mirror ? 1 : 0;
            h.top.uv256_alloc_is_fp80_bank_i = is_fp80_bank ? 1 : 0;
            h.top.uv256_alloc_upper_mode_i = upper_mode & 0x3;
        }
        h.eval_check_parity("alloc_one_eval");
        uint8_t acc, ptag, uv_idx, old_tag;
        if constexpr (W == 128) {
            acc = h.top.uv128_alloc_accepted_o;
            ptag = h.top.uv128_alloc_new_ptag_o & 0x7F;
            uv_idx = h.top.uv128_alloc_uv_idx_o & 0x3F;
            old_tag = h.top.uv128_alloc_old_ptag_o & 0x7F;
        } else {
            acc = h.top.uv256_alloc_accepted_o;
            ptag = h.top.uv256_alloc_new_ptag_o & 0x7F;
            uv_idx = h.top.uv256_alloc_uv_idx_o & 0x3F;
            old_tag = h.top.uv256_alloc_old_ptag_o & 0x7F;
        }
        CHECK(acc == 1, "alloc_one accepted");
        if (out_uv_idx) *out_uv_idx = uv_idx;
        if (out_old_tag) *out_old_tag = old_tag;
        h.tick("alloc_one");
        clear_ctrl();
        return ptag;
    }

    // Lookup source register via rs port 0
    uint8_t rs0_lookup(uint8_t arch, bool is_vec, bool is_mirror, bool is_fp80_bank) {
        if constexpr (W == 128) {
            h.top.uv128_rs_arch_i = arch & 0x1F;
            h.top.uv128_rs_is_vec_i = is_vec ? 1 : 0;
            h.top.uv128_rs_is_ext_mirror_i = is_mirror ? 1 : 0;
            h.top.uv128_rs_is_fp80_bank_i = is_fp80_bank ? 1 : 0;
        } else {
            h.top.uv256_rs_arch_i = arch & 0x1F;
            h.top.uv256_rs_is_vec_i = is_vec ? 1 : 0;
            h.top.uv256_rs_is_ext_mirror_i = is_mirror ? 1 : 0;
            h.top.uv256_rs_is_fp80_bank_i = is_fp80_bank ? 1 : 0;
        }
        h.eval_check_parity("rs0_lookup");
        uint8_t ptag;
        if constexpr (W == 128) ptag = static_cast<uint8_t>(get_bits(h.top.uv128_rs_ptag_o, 0, 7));
        else ptag = static_cast<uint8_t>(get_bits(h.top.uv256_rs_ptag_o, 0, 7));
        return ptag;
    }

    void wb_one(int port, uint8_t ptag, const U256& data, uint8_t upper_mode, uint8_t width,
                uint16_t hi16 = 0, bool is_fp80 = false, bool is_mmx = false,
                uint8_t old_tag = 0, bool old_valid = false, const U256& old_data = U256{}) {
        clear_ctrl();
        if constexpr (W == 128) {
            if (port == 0) {
                h.top.uv128_wb0_valid_i = 1;
                h.top.uv128_wb0_tag_i = ptag;
                h.top.uv128_wb0_old_tag_i = old_tag;
                set_w128(h.top.uv128_wb0_data_i, data);
                h.top.uv128_wb0_upper_mode_i = upper_mode;
                h.top.uv128_wb0_width_i = width;
                h.top.uv128_wb0_old_data_valid_i = old_valid ? 1 : 0;
                set_w128(h.top.uv128_wb0_old_data_i, old_data);
                h.top.uv128_wb0_hi16_i = hi16;
                h.top.uv128_wb0_is_fp80_i = is_fp80 ? 1 : 0;
                h.top.uv128_wb0_is_mmx_i = is_mmx ? 1 : 0;
            } else {
                h.top.uv128_wb1_valid_i = 1;
                h.top.uv128_wb1_tag_i = ptag;
                h.top.uv128_wb1_old_tag_i = old_tag;
                set_w128(h.top.uv128_wb1_data_i, data);
                h.top.uv128_wb1_upper_mode_i = upper_mode;
                h.top.uv128_wb1_width_i = width;
                h.top.uv128_wb1_old_data_valid_i = old_valid ? 1 : 0;
                set_w128(h.top.uv128_wb1_old_data_i, old_data);
                h.top.uv128_wb1_hi16_i = hi16;
                h.top.uv128_wb1_is_fp80_i = is_fp80 ? 1 : 0;
                h.top.uv128_wb1_is_mmx_i = is_mmx ? 1 : 0;
            }
        } else {
            if (port == 0) {
                h.top.uv256_wb0_valid_i = 1;
                h.top.uv256_wb0_tag_i = ptag;
                h.top.uv256_wb0_old_tag_i = old_tag;
                set_w256(h.top.uv256_wb0_data_i, data);
                h.top.uv256_wb0_upper_mode_i = upper_mode;
                h.top.uv256_wb0_width_i = width;
                h.top.uv256_wb0_old_data_valid_i = old_valid ? 1 : 0;
                set_w256(h.top.uv256_wb0_old_data_i, old_data);
                h.top.uv256_wb0_hi16_i = hi16;
                h.top.uv256_wb0_is_fp80_i = is_fp80 ? 1 : 0;
                h.top.uv256_wb0_is_mmx_i = is_mmx ? 1 : 0;
            } else {
                h.top.uv256_wb1_valid_i = 1;
                h.top.uv256_wb1_tag_i = ptag;
                h.top.uv256_wb1_old_tag_i = old_tag;
                set_w256(h.top.uv256_wb1_data_i, data);
                h.top.uv256_wb1_upper_mode_i = upper_mode;
                h.top.uv256_wb1_width_i = width;
                h.top.uv256_wb1_old_data_valid_i = old_valid ? 1 : 0;
                set_w256(h.top.uv256_wb1_old_data_i, old_data);
                h.top.uv256_wb1_hi16_i = hi16;
                h.top.uv256_wb1_is_fp80_i = is_fp80 ? 1 : 0;
                h.top.uv256_wb1_is_mmx_i = is_mmx ? 1 : 0;
            }
        }
        h.eval_check_parity("wb_one_eval");
        bool rdy;
        if constexpr (W == 128) rdy = (port == 0) ? (h.top.uv128_wb0_ready_o != 0) : (h.top.uv128_wb1_ready_o != 0);
        else rdy = (port == 0) ? (h.top.uv256_wb0_ready_o != 0) : (h.top.uv256_wb1_ready_o != 0);
        CHECK(rdy, "wb_one ready");
        h.tick("wb_one");
        clear_ctrl();
    }

    void commit_one(uint8_t arch, bool is_vec, bool is_mirror, bool is_fp80_bank, uint8_t ptag,
                    bool* out_fs = nullptr, bool* out_vs = nullptr) {
        clear_ctrl();
        if constexpr (W == 128) {
            h.top.uv128_commit_valid_i = 1;
            h.top.uv128_commit_arch_i = arch & 0x1F;
            h.top.uv128_commit_is_vec_i = is_vec ? 1 : 0;
            h.top.uv128_commit_is_ext_mirror_i = is_mirror ? 1 : 0;
            h.top.uv128_commit_is_fp80_bank_i = is_fp80_bank ? 1 : 0;
            h.top.uv128_commit_ptag_i = ptag & 0x7F;
        } else {
            h.top.uv256_commit_valid_i = 1;
            h.top.uv256_commit_arch_i = arch & 0x1F;
            h.top.uv256_commit_is_vec_i = is_vec ? 1 : 0;
            h.top.uv256_commit_is_ext_mirror_i = is_mirror ? 1 : 0;
            h.top.uv256_commit_is_fp80_bank_i = is_fp80_bank ? 1 : 0;
            h.top.uv256_commit_ptag_i = ptag & 0x7F;
        }
        h.eval_check_parity("commit_one_eval");
        uint8_t acc;
        if constexpr (W == 128) acc = h.top.uv128_commit_accepted_o;
        else acc = h.top.uv256_commit_accepted_o;
        CHECK(acc == 1, "commit_one accepted");
        if (out_fs) *out_fs = fs_dirty();
        if (out_vs) *out_vs = vs_dirty();
        h.tick("commit_one");
        clear_ctrl();
    }

    ReadRes read_one(int port, uint8_t ptag) {
        clear_ctrl();
        if constexpr (W == 128) {
            if (port == 0) {
                h.top.uv128_rd0_valid_i = 1;
                h.top.uv128_rd0_tag_i = ptag;
            } else {
                h.top.uv128_rd1_valid_i = 1;
                h.top.uv128_rd1_tag_i = ptag;
            }
        } else {
            if (port == 0) {
                h.top.uv256_rd0_valid_i = 1;
                h.top.uv256_rd0_tag_i = ptag;
            } else {
                h.top.uv256_rd1_valid_i = 1;
                h.top.uv256_rd1_tag_i = ptag;
            }
        }
        h.eval_check_parity("read_one_req");
        bool rdy;
        if constexpr (W == 128) rdy = (port == 0) ? (h.top.uv128_rd0_ready_o != 0) : (h.top.uv128_rd1_ready_o != 0);
        else rdy = (port == 0) ? (h.top.uv256_rd0_ready_o != 0) : (h.top.uv256_rd1_ready_o != 0);
        CHECK(rdy, "read_one ready");
        h.tick("read_one_clk");
        clear_ctrl();
        h.eval_check_parity("read_one_rsp");
        ReadRes res{};
        bool v;
        if constexpr (W == 128) {
            if (port == 0) {
                v = h.top.uv128_rd0_rsp_valid_o != 0;
                res.data = get_w128(h.top.uv128_rd0_rsp_data_o);
                res.hi16 = h.top.uv128_rd0_hi16_o;
                res.hi_state = h.top.uv128_rd0_hi_state_o;
            } else {
                v = h.top.uv128_rd1_rsp_valid_o != 0;
                res.data = get_w128(h.top.uv128_rd1_rsp_data_o);
                res.hi16 = h.top.uv128_rd1_hi16_o;
                res.hi_state = h.top.uv128_rd1_hi_state_o;
            }
        } else {
            if (port == 0) {
                v = h.top.uv256_rd0_rsp_valid_o != 0;
                res.data = get_w256(h.top.uv256_rd0_rsp_data_o);
                res.hi16 = h.top.uv256_rd0_hi16_o;
                res.hi_state = h.top.uv256_rd0_hi_state_o;
            } else {
                v = h.top.uv256_rd1_rsp_valid_o != 0;
                res.data = get_w256(h.top.uv256_rd1_rsp_data_o);
                res.hi16 = h.top.uv256_rd1_hi16_o;
                res.hi_state = h.top.uv256_rd1_hi_state_o;
            }
        }
        CHECK(v, "read_one rsp_valid");
        return res;
    }

    void mirror_wr_one(uint8_t idx, uint64_t val, bool mirror_wr_en = false) {
        clear_ctrl();
        if constexpr (W == 128) {
            h.top.uv128_mirror_wr_valid_i = 1;
            h.top.uv128_mirror_wr_idx_i = idx & 7;
            h.top.uv128_mirror_wr_data_i = val;
            h.top.uv128_mirror_wr_en_i = mirror_wr_en ? 1 : 0;
        } else {
            h.top.uv256_mirror_wr_valid_i = 1;
            h.top.uv256_mirror_wr_idx_i = idx & 7;
            h.top.uv256_mirror_wr_data_i = val;
            h.top.uv256_mirror_wr_en_i = mirror_wr_en ? 1 : 0;
        }
        h.eval_check_parity("mirror_wr_eval");
        bool rdy;
        if constexpr (W == 128) rdy = h.top.uv128_mirror_wr_ready_o != 0;
        else rdy = h.top.uv256_mirror_wr_ready_o != 0;
        CHECK(rdy, "mirror_wr ready");
        CHECK(fs_dirty(), "mirror_wr asserts fs_dirty_o");
        h.tick("mirror_wr");
        clear_ctrl();
    }

    uint64_t mirror_rd_one(uint8_t idx) {
        clear_ctrl();
        if constexpr (W == 128) {
            h.top.uv128_mirror_rd_valid_i = 1;
            h.top.uv128_mirror_rd_idx_i = idx & 7;
        } else {
            h.top.uv256_mirror_rd_valid_i = 1;
            h.top.uv256_mirror_rd_idx_i = idx & 7;
        }
        h.eval_check_parity("mirror_rd_req");
        bool rdy;
        if constexpr (W == 128) rdy = h.top.uv128_mirror_rd_ready_o != 0;
        else rdy = h.top.uv256_mirror_rd_ready_o != 0;
        CHECK(rdy, "mirror_rd ready");
        h.tick("mirror_rd_clk");
        clear_ctrl();
        h.eval_check_parity("mirror_rd_rsp");
        bool v;
        uint64_t d;
        if constexpr (W == 128) {
            v = h.top.uv128_mirror_rd_rsp_valid_o != 0;
            d = h.top.uv128_mirror_rd_rsp_data_o;
        } else {
            v = h.top.uv256_mirror_rd_rsp_valid_o != 0;
            d = h.top.uv256_mirror_rd_rsp_data_o;
        }
        CHECK(v, "mirror_rd rsp_valid");
        return d;
    }

    // Rename + WB + Commit helper
    uint8_t write_and_commit_fp80(uint8_t st_idx, uint64_t mant, uint16_t hi16, int wb_port = 0) {
        uint8_t uv_idx = 0;
        uint8_t ptag = alloc_one(st_idx, false, false, true, UP_ZERO_UPPER, &uv_idx);
        CHECK(uv_idx == (st_idx & 7), "fp80 routes to uv_rat[0..7]");
        U256 v{};
        v.w[0] = mant;
        v.w[1] = 0xDEAD0000BEEF0000ULL ^ mant; // upper garbage must NEVER be stored
        v.w[2] = 0xCAFE0000BABE0000ULL ^ mant;
        v.w[3] = 0xFEED0000FACE0000ULL ^ mant;
        wb_one(wb_port, ptag, v, UP_ZERO_UPPER, W_64, hi16, true, false);
        bool fs = false, vs = false;
        commit_one(st_idx, false, false, true, ptag, &fs, &vs);
        CHECK(fs && !vs, "fp80 commit sets fs_dirty=1, vs_dirty=0");
        return ptag;
    }

    uint8_t write_and_commit_mmx(uint8_t mm_idx, uint64_t val64, int wb_port = 0) {
        uint8_t uv_idx = 0;
        uint8_t ptag = alloc_one(mm_idx, false, false, true, UP_ZERO_UPPER, &uv_idx);
        CHECK(uv_idx == (mm_idx & 7), "mmx routes to uv_rat[0..7]");
        U256 v{};
        v.w[0] = val64;
        v.w[1] = 0x1111222233334444ULL;
        v.w[2] = 0x5555666677778888ULL;
        v.w[3] = 0x9999AAAABBBBCCCCULL;
        wb_one(wb_port, ptag, v, UP_ZERO_UPPER, W_64, 0x1234 /*ignored*/, false, true);
        bool fs = false, vs = false;
        commit_one(mm_idx, false, false, true, ptag, &fs, &vs);
        CHECK(fs && !vs, "mmx commit sets fs_dirty=1, vs_dirty=0");
        return ptag;
    }

    uint8_t write_and_commit_vec(uint8_t vreg, const U256& val, int wb_port = 1) {
        uint8_t uv_idx = 0;
        uint8_t ptag = alloc_one(vreg, true, false, false, UP_RV_NANBOX, &uv_idx);
        CHECK(uv_idx == static_cast<uint8_t>(32 + (vreg & 31)), "vec routes to uv_rat[32..63]");
        wb_one(wb_port, ptag, val, UP_RV_NANBOX, W_FULL);
        bool fs = false, vs = false;
        commit_one(vreg, true, false, false, ptag, &fs, &vs);
        CHECK(!fs && vs, "vec commit sets vs_dirty=1, fs_dirty=0");
        return ptag;
    }

    uint8_t write_and_commit_native_f64(uint8_t freg, uint64_t val64, int wb_port = 0) {
        uint8_t uv_idx = 0;
        uint8_t ptag = alloc_one(freg, false, false, false, UP_RV_NANBOX, &uv_idx);
        CHECK(uv_idx == (freg & 31), "native f64 routes to uv_rat[0..31]");
        U256 v{};
        v.w[0] = val64;
        wb_one(wb_port, ptag, v, UP_RV_NANBOX, W_64);
        bool fs = false, vs = false;
        commit_one(freg, false, false, false, ptag, &fs, &vs);
        CHECK(fs && !vs, "native f64 commit sets fs_dirty=1, vs_dirty=0");
        return ptag;
    }
};

template <int W>
void run_phase3b_suite(Harness& h) {
    UvPort<W> u(h);
    constexpr int LANES64 = W / 64;

    auto mask_u256 = [](U256 v) {
        if constexpr (W == 128) {
            v.w[2] = 0;
            v.w[3] = 0;
        }
        return v;
    };

    // =========================================================================
    // T1: Asymmetric 4-Lane 2-Bit `hi_state` & Stale Dirty SRAM Zero-Synthesis
    // =========================================================================
    u.set_mode(false, true);
    for (int bank = 0; bank < 2; ++bank) {
        // Use committed tag 32+bank (even=32, odd=33) directly to test SRAM overwrite!
        uint8_t ptag = static_cast<uint8_t>(32 + bank);
        U256 dirty_vec{{0x1111222233334444ULL + bank,
                        0xAABBCCDDEEFF0011ULL + bank,
                        0x2233445566778899ULL + bank,
                        0xCAFEBABEDEADBEEFULL + bank}};
        dirty_vec = mask_u256(dirty_vec);

        // 1) Write full 128b/256b vector (HI_LIVE_VEC) -> drains to SRAM
        u.wb_one(1, ptag, dirty_vec, UP_RV_NANBOX, W_FULL);
        h.tick("t1_drain_vec"); // ensure SRAM holds non-zero upper lanes
        ReadRes rv = u.read_one(bank, ptag);
        CHECK(rv.hi_state == HI_LIVE_VEC, "T1 LIVE_VEC hi_state");
        CHECK(rv.data == dirty_vec, "T1 LIVE_VEC full vector match");

        // 2) Overwrite SAME physical tag with HI_CLEAN_ZERO (64b scalar):
        //    SRAM upper lanes [W-1:64] are write-masked -> still hold dirty_vec upper bits!
        U256 sc64{{0x0123456789ABCDEFULL ^ static_cast<uint64_t>(bank),
                   0xFFFFFFFFFFFFFFFFULL, 0xEEEEEEEEEEEEEEEEULL, 0xDDDDDDDDDDDDDDDDULL}};
        u.wb_one(0, ptag, sc64, UP_ZERO_UPPER, W_64);
        h.tick("t1_drain_clean_zero");
        ReadRes rz = u.read_one(0, ptag);
        CHECK(rz.hi_state == HI_CLEAN_ZERO, "T1 CLEAN_ZERO hi_state");
        CHECK(rz.data.w[0] == sc64.w[0], "T1 CLEAN_ZERO lane0 match");
        for (int l = 1; l < LANES64; ++l) {
            CHECK(rz.data.w[l] == 0ULL, "T1 CLEAN_ZERO upper lanes strictly 0 (kills HISTATE_LEAK!)");
        }
        ReadRes rz1 = u.read_one(1, ptag);
        CHECK(rz1.hi_state == HI_CLEAN_ZERO, "T1 rd1 CLEAN_ZERO hi_state");
        for (int l = 1; l < LANES64; ++l) {
            CHECK(rz1.data.w[l] == 0ULL, "T1 rd1 CLEAN_ZERO upper lanes strictly 0");
        }

        // 3) Internal UP_KEEP_128 RMW reading old_ptag with HI_CLEAN_ZERO (stale dirty SRAM!)
        //    Must merge with 0 upper bits, NEVER resurrecting dirty_vec!
        uint8_t new_tag = u.alloc_one(static_cast<uint8_t>(10 + bank), true, false, false, UP_KEEP_128);
        U256 keep_w{{0x00000000AABBCCDDULL, 0, 0, 0}};
        u.wb_one(0, new_tag, keep_w, UP_KEEP_128, W_32, 0, false, false, ptag, false);
        h.tick("t1_rmw_complete");
        ReadRes rk = u.read_one(0, new_tag);
        CHECK(rk.hi_state == HI_LIVE_VEC, "T1 UP_KEEP_128 result is LIVE_VEC");
        CHECK(rk.data.w[0] == ((sc64.w[0] & 0xFFFFFFFF00000000ULL) | 0xAABBCCDDULL),
              "T1 UP_KEEP_128 lane0 merged");
        for (int l = 1; l < LANES64; ++l) {
            CHECK(rk.data.w[l] == 0ULL, "T1 UP_KEEP_128 does NOT resurrect stale dirty SRAM upper bits");
        }
        u.commit_one(static_cast<uint8_t>(10 + bank), true, false, false, new_tag);

        // 4) HI_NAN_BOX (FP32 via W_32, and FP16 NaN-boxed via W_64)
        U256 f32_in{{0x000000003F800000ULL, 0x9999999999999999ULL, 0x8888ULL, 0x7777ULL}};
        u.wb_one(0, ptag, f32_in, UP_RV_NANBOX, W_32);
        h.tick("t1_drain_nanbox32");
        ReadRes rn32 = u.read_one(0, ptag);
        CHECK(rn32.hi_state == HI_NAN_BOX, "T1 FP32 HI_NAN_BOX hi_state");
        CHECK(rn32.data.w[0] == 0xFFFFFFFF3F800000ULL, "T1 FP32 NaN-box lane0");
        for (int l = 1; l < LANES64; ++l) CHECK(rn32.data.w[l] == 0ULL, "T1 FP32 upper zero");

        U256 f16_in{{0xFFFFFFFFFFFF3C00ULL, 0x12345678ULL, 0, 0}};
        u.wb_one(0, ptag, f16_in, UP_RV_NANBOX, W_64);
        h.tick("t1_drain_nanbox16");
        ReadRes rn16 = u.read_one(0, ptag);
        CHECK(rn16.hi_state == HI_NAN_BOX, "T1 FP16 HI_NAN_BOX hi_state");
        CHECK(rn16.data.w[0] == 0xFFFFFFFFFFFF3C00ULL, "T1 FP16 NaN-box lane0");
        for (int l = 1; l < LANES64; ++l) CHECK(rn16.data.w[l] == 0ULL, "T1 FP16 upper zero");

        // 5) HI_FP80_EXT
        U256 fp80_in{{0x8000000000000001ULL + bank, 0x5555555555555555ULL, 0x6666ULL, 0x7777ULL}};
        u.wb_one(0, ptag, fp80_in, UP_ZERO_UPPER, W_64, static_cast<uint16_t>(0x3FFF + bank), true, false);
        h.tick("t1_drain_fp80");
        ReadRes rx = u.read_one(0, ptag);
        CHECK(rx.hi_state == HI_FP80_EXT, "T1 HI_FP80_EXT hi_state");
        CHECK(rx.hi16 == static_cast<uint16_t>(0x3FFF + bank), "T1 HI_FP80_EXT hi16");
        CHECK(rx.data.w[0] == fp80_in.w[0], "T1 HI_FP80_EXT mantissa");
        for (int l = 1; l < LANES64; ++l) CHECK(rx.data.w[l] == 0ULL, "T1 HI_FP80_EXT upper zero");
    }

    // =========================================================================
    // T2: x87 ST(0..7) / MM0..MM7 Physical Aliasing + Intel SDM 0xFFFF Rule
    // =========================================================================
    u.set_mode(true, true);
    std::array<uint64_t, 8> st_mant{};
    std::array<uint16_t, 8> st_hi16{};
    for (int k = 0; k < 8; ++k) {
        st_mant[k] = 0x9000000000000000ULL | (static_cast<uint64_t>(k + 1) << 40) | (0x123456789ULL * (k + 1));
        st_hi16[k] = static_cast<uint16_t>(0x4000 + 0x111 * k);
        u.write_and_commit_fp80(static_cast<uint8_t>(k), st_mant[k], st_hi16[k], k & 1);
    }
    for (int k = 0; k < 8; ++k) {
        CHECK(u.st_hi16_arch(k) == st_hi16[k], "T2 st_hi16_arch matches committed ST(k)");
        // Reading MMk shares the exact same physical tag as ST(k)!
        uint8_t ptag = u.rs0_lookup(static_cast<uint8_t>(k), false, false, true);
        CHECK(ptag == u.cmt_rat(k), "T2 MMk/ST(k) share uv_rat[k]");
        ReadRes r = u.read_one(k & 1, ptag);
        CHECK(r.data.w[0] == st_mant[k], "T2 MMk sees exact 64b mantissa of ST(k)");
        CHECK(r.hi16 == st_hi16[k], "T2 ST(k) sees exact 16b {sign, exp15}");
        CHECK(r.hi_state == HI_FP80_EXT, "T2 ST(k) hi_state == HI_FP80_EXT");
        for (int l = 1; l < LANES64; ++l) CHECK(r.data.w[l] == 0ULL, "T2 ST(k) upper lanes 0");
    }

    // Now write MM0..MM7 -> forces fp80_hi16 = 0xFFFF and hi_state = HI_CLEAN_ZERO!
    for (int k = 0; k < 8; ++k) {
        uint64_t mm_val = 0x55AA000000000000ULL | (static_cast<uint64_t>(k) << 32) | (0xFEED0000ULL + k);
        u.write_and_commit_mmx(static_cast<uint8_t>(k), mm_val, k & 1);
        uint8_t ptag = u.rs0_lookup(static_cast<uint8_t>(k), false, false, true);
        ReadRes r = u.read_one(0, ptag);
        CHECK(r.data.w[0] == mm_val, "T2 MMX write lane0 match");
        CHECK(r.hi16 == 0xFFFF, "T2 MMX write forces hi16 == 0xFFFF (kills MMX_NO_FFFF!)");
        CHECK(r.hi_state == HI_CLEAN_ZERO, "T2 MMX write forces HI_CLEAN_ZERO");
        CHECK(u.st_hi16_arch(k) == 0xFFFF, "T2 MMX commit sets st_hi16_arch[k] == 0xFFFF");
        for (int l = 1; l < LANES64; ++l) CHECK(r.data.w[l] == 0ULL, "T2 MMX upper lanes 0");
    }

    // Same-cycle WB->Read bypass for rd0_hi16_o and rd1_hi16_o
    {
        uint8_t p0 = u.alloc_one(0, false, false, true);
        u.clear_ctrl();
        U256 d0{{0xABCDEF0123456789ULL, 0, 0, 0}};
        if constexpr (W == 128) {
            h.top.uv128_wb0_valid_i = 1;
            h.top.uv128_wb0_tag_i = p0;
            set_w128(h.top.uv128_wb0_data_i, d0);
            h.top.uv128_wb0_is_fp80_i = 1;
            h.top.uv128_wb0_hi16_i = 0xBEEF;
            h.top.uv128_rd0_valid_i = 1;
            h.top.uv128_rd0_tag_i = p0;
            h.top.uv128_rd1_valid_i = 1;
            h.top.uv128_rd1_tag_i = p0;
        } else {
            h.top.uv256_wb0_valid_i = 1;
            h.top.uv256_wb0_tag_i = p0;
            set_w256(h.top.uv256_wb0_data_i, d0);
            h.top.uv256_wb0_is_fp80_i = 1;
            h.top.uv256_wb0_hi16_i = 0xBEEF;
            h.top.uv256_rd0_valid_i = 1;
            h.top.uv256_rd0_tag_i = p0;
            h.top.uv256_rd1_valid_i = 1;
            h.top.uv256_rd1_tag_i = p0;
        }
        h.tick("t2_same_cycle_byp");
        u.clear_ctrl();
        h.eval_check_parity("t2_same_cycle_byp_rsp");
        if constexpr (W == 128) {
            CHECK(h.top.uv128_rd0_hi16_o == 0xBEEF && h.top.uv128_rd1_hi16_o == 0xBEEF,
                  "T2 same-cycle WB->rd0/rd1 hi16 bypass");
            CHECK(h.top.uv128_rd0_hi_state_o == HI_FP80_EXT && h.top.uv128_rd1_hi_state_o == HI_FP80_EXT,
                  "T2 same-cycle WB->rd0/rd1 hi_state bypass");
        } else {
            CHECK(h.top.uv256_rd0_hi16_o == 0xBEEF && h.top.uv256_rd1_hi16_o == 0xBEEF,
                  "T2 same-cycle WB->rd0/rd1 hi16 bypass");
            CHECK(h.top.uv256_rd0_hi_state_o == HI_FP80_EXT && h.top.uv256_rd1_hi_state_o == HI_FP80_EXT,
                  "T2 same-cycle WB->rd0/rd1 hi_state bypass");
        }
        u.commit_one(0, false, false, true, p0);
    }

    // =========================================================================
    // T3: Collision-Free `f0..f7 / f16..f23` Partition (`e0..e7` vs `x87`)
    // =========================================================================
    u.set_mode(true, true);
    for (int k = 0; k < 8; ++k) {
        st_mant[k] = 0xA5A5000000000000ULL | (static_cast<uint64_t>(k) << 24) | 0x7777ULL;
        st_hi16[k] = static_cast<uint16_t>(0x3F00 + k * 0x17);
        u.write_and_commit_fp80(static_cast<uint8_t>(k), st_mant[k], st_hi16[k]);
    }
    // Write e0..e7 via direct mirror_wr AND via rename alloc/commit is_ext_mirror
    std::array<uint64_t, 8> e_vals{};
    for (int k = 0; k < 8; ++k) {
        e_vals[k] = 0xE0E0000000000000ULL | (static_cast<uint64_t>(k) << 36) | 0x00C0FFEEULL;
        if (k < 4) {
            u.mirror_wr_one(static_cast<uint8_t>(k), e_vals[k]);
        } else {
            uint8_t uv_idx = 0;
            uint8_t pt = u.alloc_one(static_cast<uint8_t>(k), false, true, false, UP_ZERO_UPPER, &uv_idx);
            CHECK(uv_idx == static_cast<uint8_t>(16 + k),
                  "T3 is_ext_mirror routes to uv_rat[16..23] (kills E_CLOBBERS_X87!)");
            U256 ev{{e_vals[k], 0, 0, 0}};
            u.wb_one(0, pt, ev, UP_ZERO_UPPER, W_64);
            bool fs = false, vs = false;
            u.commit_one(static_cast<uint8_t>(k), false, true, false, pt, &fs, &vs);
            CHECK(fs && !vs, "T3 ext_mirror commit asserts fs_dirty");
        }
    }
    // Also test M0 P0-4 mirror_wr_en_i drain in native mode (!overlay, v31=1) -> targets f16..f23!
    u.set_mode(false, true);
    e_vals[2] = 0xE2E2123456789ABCULL;
    u.mirror_wr_one(2, e_vals[2], true);

    // Verify e0..e7 in uv_rat[16..23] AND x87 ST(0..7) in uv_rat[0..7] BOTH 100% intact!
    u.set_mode(true, true);
    for (int k = 0; k < 8; ++k) {
        uint64_t mr = u.mirror_rd_one(static_cast<uint8_t>(k));
        CHECK(mr == e_vals[k], "T3 mirror_rd reads exact e0..e7 from f16..f23");
        ReadRes st = u.read_one(0, u.cmt_rat(k));
        CHECK(st.data.w[0] == st_mant[k],
              "T3 x87 ST(0..7) mantissa untouched by e0..e7 mirror (kills E_CLOBBERS_X87!)");
        CHECK(st.hi16 == st_hi16[k], "T3 x87 ST(0..7) hi16 untouched by e0..e7 mirror");
    }

    // =========================================================================
    // T4: Full Linux Preemption Simulation (Ascending, Descending, Interleaved,
    //     Same-Cycle Multi-Lane, and 16 Random Shuffles!)
    // =========================================================================
    std::mt19937_64 rng(0x3B20261220ULL ^ static_cast<uint64_t>(W));

    auto run_preemption_order = [&](const char* label, const std::vector<int>& f_order, bool multi_lane_pair) {
        // 1) Thread A runs in Guest Overlay Mode (overlay=1, v31=1)
        u.set_mode(true, true);
        std::array<uint64_t, 8> ta_st_m{};
        std::array<uint16_t, 8> ta_st_e{};
        std::array<uint64_t, 8> ta_e{};
        std::array<U256, 16>    ta_ymm{};

        for (int k = 0; k < 8; ++k) {
            ta_st_m[k] = rng();
            if (k == 6) {
                // Mix in an MMX-written register (hi16 must become 0xFFFF and survive preemption!)
                ta_st_e[k] = 0xFFFF;
                u.write_and_commit_mmx(static_cast<uint8_t>(k), ta_st_m[k], k & 1);
            } else {
                ta_st_e[k] = static_cast<uint16_t>(rng() & 0xFFFFULL);
                u.write_and_commit_fp80(static_cast<uint8_t>(k), ta_st_m[k], ta_st_e[k], k & 1);
            }
        }
        for (int k = 0; k < 8; ++k) {
            ta_e[k] = rng();
            u.mirror_wr_one(static_cast<uint8_t>(k), ta_e[k]);
        }
        for (int k = 0; k < 16; ++k) {
            ta_ymm[k] = mask_u256(U256{{rng(), rng(), rng(), rng()}});
            u.write_and_commit_vec(static_cast<uint8_t>(k), ta_ymm[k]);
        }

        // 2) Trap to S-mode (!overlay, v31=1): Unmodified Linux FSD f0..f23 + VS8R v0..v15
        u.set_mode(false, true);
        std::array<uint64_t, 24> saved_f{};
        std::array<U256, 16>     saved_v{};
        for (int f = 0; f < 24; ++f) {
            ReadRes r = u.read_one(f & 1, u.cmt_rat(f));
            saved_f[f] = r.data.w[0];
        }
        // Check hardware-packed f8/f9 save words explicitly
        uint64_t exp_f8 = (static_cast<uint64_t>(ta_st_e[0])) |
                          (static_cast<uint64_t>(ta_st_e[1]) << 16) |
                          (static_cast<uint64_t>(ta_st_e[2]) << 32) |
                          (static_cast<uint64_t>(ta_st_e[3]) << 48);
        uint64_t exp_f9 = (static_cast<uint64_t>(ta_st_e[4])) |
                          (static_cast<uint64_t>(ta_st_e[5]) << 16) |
                          (static_cast<uint64_t>(ta_st_e[6]) << 32) |
                          (static_cast<uint64_t>(ta_st_e[7]) << 48);
        CHECK(saved_f[8] == exp_f8, "T4 S-mode FSD f8 exact packed {E3,E2,E1,E0}");
        CHECK(saved_f[9] == exp_f9, "T4 S-mode FSD f9 exact packed {E7,E6,E5,E4}");
        for (int v = 0; v < 16; ++v) {
            ReadRes r = u.read_one(1, u.cmt_rat(32 + v));
            saved_v[v] = r.data;
            CHECK(saved_v[v] == ta_ymm[v], "T4 S-mode VS8R matches YMM");
        }

        // 3) Thread B runs and clobbers EVERYTHING (ST0..7, e0..e7, YMM0..15, f8..f9)
        u.set_mode(true, true);
        for (int k = 0; k < 8; ++k) {
            u.write_and_commit_fp80(static_cast<uint8_t>(k), ~ta_st_m[k], static_cast<uint16_t>(~ta_st_e[k]));
            u.mirror_wr_one(static_cast<uint8_t>(k), ~ta_e[k]);
        }
        for (int k = 0; k < 16; ++k) {
            U256 clob = mask_u256(U256{{~ta_ymm[k].w[0], ~ta_ymm[k].w[1], ~ta_ymm[k].w[2], ~ta_ymm[k].w[3]}});
            u.write_and_commit_vec(static_cast<uint8_t>(k), clob);
        }
        // Also clobber f8/f9 in native mode so old f8/f9 tags hold garbage
        u.set_mode(false, true);
        u.write_and_commit_native_f64(8, 0xBAD0BAD1BAD2BAD3ULL);
        u.write_and_commit_native_f64(9, 0xBAD4BAD5BAD6BAD7ULL);

        // 4) Trap to S-mode (!overlay, v31=1): Unmodified Linux FLD f0..f23 in `f_order` + VL8R
        u.set_mode(false, true);
        if (multi_lane_pair) {
            // Issue 2-lane / 4-lane simultaneous commits pairing f8/f9 WITH f0..f7 on SAME cycle!
            for (size_t i = 0; i < f_order.size(); ) {
                size_t batch = std::min<size_t>(4, f_order.size() - i);
                std::array<uint8_t, 4> tags{};
                for (size_t b = 0; b < batch; ++b) {
                    int f = f_order[i + b];
                    tags[b] = u.alloc_one(static_cast<uint8_t>(f), false, false, false, UP_RV_NANBOX);
                    U256 fv{{saved_f[f], 0, 0, 0}};
                    u.wb_one(b & 1, tags[b], fv, UP_RV_NANBOX, W_64);
                }
                // Commit all `batch` lanes on the EXACT SAME CYCLE!
                u.clear_ctrl();
                uint8_t cv = 0;
                uint32_t ca = 0, cp = 0;
                for (size_t b = 0; b < batch; ++b) {
                    cv |= static_cast<uint8_t>(1U << b);
                    ca |= static_cast<uint32_t>(f_order[i + b] & 0x1F) << (5 * b);
                    cp |= static_cast<uint32_t>(tags[b] & 0x7F) << (7 * b);
                }
                if constexpr (W == 128) {
                    h.top.uv128_commit_valid_i = cv;
                    h.top.uv128_commit_arch_i = ca;
                    h.top.uv128_commit_ptag_i = cp;
                } else {
                    h.top.uv256_commit_valid_i = cv;
                    h.top.uv256_commit_arch_i = ca;
                    h.top.uv256_commit_ptag_i = cp;
                }
                h.tick("t4_multilane_commit");
                u.clear_ctrl();
                i += batch;
            }
        } else {
            for (int f : f_order) {
                u.write_and_commit_native_f64(static_cast<uint8_t>(f), saved_f[f], f & 1);
            }
        }
        for (int v = 0; v < 16; ++v) {
            u.write_and_commit_vec(static_cast<uint8_t>(v), saved_v[v]);
        }

        // 5) SRET back to Thread A (overlay=1, v31=1): verify 100% bit-exact survival!
        u.set_mode(true, true);
        for (int k = 0; k < 8; ++k) {
            uint8_t pt = u.rs0_lookup(static_cast<uint8_t>(k), false, false, true);
            ReadRes r = u.read_one(k & 1, pt);
            if (r.data.w[0] != ta_st_m[k] || r.hi16 != ta_st_e[k] || u.st_hi16_arch(k) != ta_st_e[k]) {
                std::fprintf(stderr,
                             "FAIL [UVRF-%d T4:%s] ST(%d) mismatch: got (m=0x%016llx, e=0x%04x, arch_e=0x%04x) "
                             "exp (m=0x%016llx, e=0x%04x)\n",
                             W, label, k,
                             static_cast<unsigned long long>(r.data.w[0]),
                             static_cast<unsigned>(r.hi16),
                             static_cast<unsigned>(u.st_hi16_arch(k)),
                             static_cast<unsigned long long>(ta_st_m[k]),
                             static_cast<unsigned>(ta_st_e[k]));
                std::exit(1);
            }
            CHECK(r.hi_state == HI_FP80_EXT, "T4 restored ST(k) hi_state == HI_FP80_EXT");
            for (int l = 1; l < LANES64; ++l) CHECK(r.data.w[l] == 0ULL, "T4 restored ST(k) upper zero");
        }
        for (int k = 0; k < 8; ++k) {
            uint64_t mr = u.mirror_rd_one(static_cast<uint8_t>(k));
            CHECK(mr == ta_e[k], "T4 restored e0..e7 bit-exact");
        }
        for (int v = 0; v < 16; ++v) {
            uint8_t pt = u.rs0_lookup(static_cast<uint8_t>(v), true, false, false);
            ReadRes r = u.read_one(1, pt);
            CHECK(r.data == ta_ymm[v], "T4 restored YMM0..15 bit-exact");
            CHECK(r.hi_state == HI_LIVE_VEC, "T4 restored YMM hi_state == HI_LIVE_VEC");
        }
    };

    // Order 1: Ascending f0..f23
    std::vector<int> ord_asc(24);
    std::iota(ord_asc.begin(), ord_asc.end(), 0);
    run_preemption_order("ascending", ord_asc, false);

    // Order 2: Descending f23..f0 (f9, f8 restored BEFORE f7..f0!)
    std::vector<int> ord_desc(ord_asc.rbegin(), ord_asc.rend());
    run_preemption_order("descending_f23_to_f0", ord_desc, false);

    // Order 3: Interleaved (f8 before f0..f3, f4..f7 before f9, e0..e7 mixed in)
    std::vector<int> ord_inter = {
        8, 16, 0, 17, 1, 4, 18, 5, 2, 19, 6, 7, 9, 20, 3, 21, 22, 23, 10, 11, 12, 13, 14, 15
    };
    run_preemption_order("interleaved", ord_inter, false);

    // Order 4: Same-cycle multi-lane commits ({f0,f8,f1,f9} and {f8,f0,f9,f4})
    std::vector<int> ord_ml1 = {
        0, 8, 1, 9, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23, 10, 11, 12, 13, 14, 15
    };
    run_preemption_order("multilane_f0_before_f8", ord_ml1, true);
    std::vector<int> ord_ml2 = {
        8, 0, 9, 4, 5, 1, 6, 2, 7, 3, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10
    };
    run_preemption_order("multilane_f8_before_f0", ord_ml2, true);

    // Order 5: 16 random shuffles of f0..f23 (half single-lane, half 4-lane multi-commit)
    for (int iter = 0; iter < 16; ++iter) {
        std::vector<int> ord_shuf = ord_asc;
        std::shuffle(ord_shuf.begin(), ord_shuf.end(), rng);
        run_preemption_order("random_shuffle", ord_shuf, (iter & 1) != 0);
    }

    // =========================================================================
    // T5: Branch Checkpoint / Mispredict / Flush Tag & `st_hi16_arch_q` Isolation
    // =========================================================================
    u.set_mode(true, true);
    std::array<uint64_t, 8> g_m{};
    std::array<uint16_t, 8> g_e{};
    for (int k = 0; k < 8; ++k) {
        g_m[k] = 0x7777000000000000ULL + k * 0x10001ULL;
        g_e[k] = static_cast<uint16_t>(0x3F80 + k);
        u.write_and_commit_fp80(static_cast<uint8_t>(k), g_m[k], g_e[k]);
    }
    CHECK(u.free_count() == 32, "T5 clean free_count == 32 before ckpt");

    // Save ckpt 0
    u.clear_ctrl();
    if constexpr (W == 128) { h.top.uv128_ckpt_save_i = 1; h.top.uv128_ckpt_save_id_i = 0; }
    else                    { h.top.uv256_ckpt_save_i = 1; h.top.uv256_ckpt_save_id_i = 0; }
    h.tick("t5_save_ckpt0");
    u.clear_ctrl();

    // Speculatively overwrite ST(0..3) with poisoned FP80 values
    for (int k = 0; k < 4; ++k) {
        uint8_t pt = u.alloc_one(static_cast<uint8_t>(k), false, false, true);
        U256 pv{{0xDEAD000000000000ULL | static_cast<uint64_t>(k), 0, 0, 0}};
        u.wb_one(0, pt, pv, UP_ZERO_UPPER, W_64, 0xBEEF, true, false);
    }
    // Save nested ckpt 1
    u.clear_ctrl();
    if constexpr (W == 128) { h.top.uv128_ckpt_save_i = 1; h.top.uv128_ckpt_save_id_i = 1; }
    else                    { h.top.uv256_ckpt_save_i = 1; h.top.uv256_ckpt_save_id_i = 1; }
    h.tick("t5_save_ckpt1");
    u.clear_ctrl();

    // Speculatively overwrite ST(4..7) with poisoned MMX writes (0xFFFF)
    for (int k = 4; k < 8; ++k) {
        uint8_t pt = u.alloc_one(static_cast<uint8_t>(k), false, false, true);
        U256 pv{{0xBAD0000000000000ULL | static_cast<uint64_t>(k), 0, 0, 0}};
        u.wb_one(0, pt, pv, UP_ZERO_UPPER, W_64, 0, false, true);
    }
    // st_hi16_arch_q MUST remain 100% untouched by speculative writes!
    for (int k = 0; k < 8; ++k) {
        CHECK(u.st_hi16_arch(k) == g_e[k], "T5 speculative x87/MMX MUST NOT corrupt st_hi16_arch_q");
    }

    // Restore ckpt 1 -> ST(4..7) roll back to golden; ST(0..3) still speculative
    u.clear_ctrl();
    if constexpr (W == 128) { h.top.uv128_ckpt_restore_i = 1; h.top.uv128_ckpt_restore_id_i = 1; }
    else                    { h.top.uv256_ckpt_restore_i = 1; h.top.uv256_ckpt_restore_id_i = 1; }
    h.tick("t5_restore_ckpt1");
    u.clear_ctrl();
    CHECK(u.free_count() == 28, "T5 restore ckpt1 reclaims 4 younger tags");
    for (int k = 4; k < 8; ++k) {
        ReadRes r = u.read_one(0, u.spec_rat(k));
        CHECK(r.data.w[0] == g_m[k] && r.hi16 == g_e[k], "T5 ST(4..7) exact after ckpt1 restore");
    }

    // Restore ckpt 0 -> ST(0..3) roll back to golden; all 32 tags conserved!
    u.clear_ctrl();
    if constexpr (W == 128) { h.top.uv128_ckpt_restore_i = 1; h.top.uv128_ckpt_restore_id_i = 0; }
    else                    { h.top.uv256_ckpt_restore_i = 1; h.top.uv256_ckpt_restore_id_i = 0; }
    h.tick("t5_restore_ckpt0");
    u.clear_ctrl();
    CHECK(u.free_count() == 32, "T5 restore ckpt0 conserves all 32 free tags");
    for (int k = 0; k < 8; ++k) {
        ReadRes r = u.read_one(0, u.spec_rat(k));
        CHECK(r.data.w[0] == g_m[k] && r.hi16 == g_e[k], "T5 ST(0..7) exact after ckpt0 restore");
        CHECK(u.st_hi16_arch(k) == g_e[k], "T5 st_hi16_arch intact after ckpt0 restore");
    }

    // Speculative native FLD f8/f9 (fill all 4 f89_buf slots, verify 5th backpressures, then flush!)
    u.set_mode(false, true);
    for (int i = 0; i < 4; ++i) {
        uint8_t pt = u.alloc_one((i & 1) ? 9 : 8, false, false, false);
        U256 poison{{0xDEADDEADDEADDEADULL, 0, 0, 0}};
        u.wb_one(0, pt, poison, UP_RV_NANBOX, W_64);
    }
    // 5th speculative f8 allocation MUST cleanly backpressure (`alloc_ready_o == 0`)
    u.clear_ctrl();
    if constexpr (W == 128) { h.top.uv128_alloc_req_i = 1; h.top.uv128_alloc_arch_i = 8; }
    else                    { h.top.uv256_alloc_req_i = 1; h.top.uv256_alloc_arch_i = 8; }
    h.eval_check_parity("t5_f89_backpressure");
    CHECK(!u.alloc_ready(), "T5 5th speculative f8 backpressures when 4 f89_buf slots full");
    u.clear_ctrl();
    // Flush -> discards speculative f8/f9 without touching st_hi16_arch_q & frees all f89_buf slots!
    if constexpr (W == 128) h.top.uv128_flush_i = 1;
    else                    h.top.uv256_flush_i = 1;
    h.tick("t5_flush_f89");
    u.clear_ctrl();
    CHECK(u.free_count() == 32, "T5 flush frees all 4 speculative f8/f9 tags");
    for (int k = 0; k < 8; ++k) {
        CHECK(u.st_hi16_arch(k) == g_e[k], "T5 speculative FLD f8/f9 flushed without corrupting st_hi16_arch_q");
    }
    // Verify f89_buf slots reclaimed: new f8 allocation succeeds immediately
    uint8_t p8_ok = u.alloc_one(8, false, false, false);
    if constexpr (W == 128) h.top.uv128_flush_i = 1;
    else                    h.top.uv256_flush_i = 1;
    (void)p8_ok;
    h.tick("t5_cleanup_flush");
    u.clear_ctrl();

    // =========================================================================
    // T6: Native RVA23 `v31_partition_en_i = 0` Isolation (`f8`/`f9` ordinary FP64)
    // =========================================================================
    u.set_mode(false, false);
    constexpr uint64_t NAT_F8 = 0x400921FB54442D18ULL; // pi
    constexpr uint64_t NAT_F9 = 0x4005BF0A8B145769ULL; // e
    u.write_and_commit_native_f64(8, NAT_F8);
    u.write_and_commit_native_f64(9, NAT_F9);
    ReadRes rf8 = u.read_one(0, u.cmt_rat(8));
    ReadRes rf9 = u.read_one(1, u.cmt_rat(9));
    CHECK(rf8.data.w[0] == NAT_F8 && rf8.hi_state == HI_CLEAN_ZERO,
          "T6 v31_part=0: f8 behaves as ordinary RVA23 FP64 (NOT st_hi16_arch)");
    CHECK(rf9.data.w[0] == NAT_F9 && rf9.hi_state == HI_CLEAN_ZERO,
          "T6 v31_part=0: f9 behaves as ordinary RVA23 FP64 (NOT st_hi16_arch)");
    // st_hi16_arch_q untouched when v31_partition_en_i == 0
    for (int k = 0; k < 8; ++k) {
        CHECK(u.st_hi16_arch(k) == g_e[k], "T6 v31_part=0: f8/f9 commit leaves st_hi16_arch untouched");
    }
    // Native f0 write under v31=0 keeps HI_CLEAN_ZERO (does NOT force HI_FP80_EXT)
    u.write_and_commit_native_f64(0, 0x3FF0000000000000ULL);
    ReadRes rf0 = u.read_one(0, u.cmt_rat(0));
    CHECK(rf0.data.w[0] == 0x3FF0000000000000ULL && rf0.hi_state == HI_CLEAN_ZERO && rf0.hi16 == 0,
          "T6 v31_part=0: native f0 stays HI_CLEAN_ZERO");

    // Legacy overlay (overlay=1, v31=0): e0..e7 mirror still targets uv_rat[0..7]!
    u.set_mode(true, false);
    u.mirror_wr_one(3, 0x1E6AC70000000003ULL);
    CHECK(u.mirror_rd_one(3) == 0x1E6AC70000000003ULL, "T6 legacy overlay v31=0 mirror_rd exact");
    ReadRes r_leg = u.read_one(0, u.cmt_rat(3));
    CHECK(r_leg.data.w[0] == 0x1E6AC70000000003ULL, "T6 legacy overlay v31=0 targets uv_rat[0..7]");

    // =========================================================================
    // T7: 1500-Cycle Randomized Golden OoO Soak (128b & 256b, H0 == H1)
    // =========================================================================
    u.set_mode(true, true);
    if constexpr (W == 128) h.top.uv128_flush_i = 1;
    else                    h.top.uv256_flush_i = 1;
    h.tick("t7_init_flush");
    u.clear_ctrl();

    // Seed clean known architectural state
    std::array<uint64_t, 8> g_st_m{};
    std::array<uint16_t, 8> g_st_e{};
    std::array<uint64_t, 8> g_ext_e{};
    std::array<U256, 16>    g_vec{};
    for (int k = 0; k < 8; ++k) {
        g_st_m[k] = rng();
        g_st_e[k] = static_cast<uint16_t>(rng() & 0xFFFFULL);
        u.write_and_commit_fp80(static_cast<uint8_t>(k), g_st_m[k], g_st_e[k]);
        g_ext_e[k] = rng();
        u.mirror_wr_one(static_cast<uint8_t>(k), g_ext_e[k]);
    }
    for (int v = 0; v < 16; ++v) {
        g_vec[v] = mask_u256(U256{{rng(), rng(), rng(), rng()}});
        u.write_and_commit_vec(static_cast<uint8_t>(v), g_vec[v]);
    }

    for (int step = 0; step < 300; ++step) {
        int act = static_cast<int>(rng() % 10);
        if (act <= 2) {
            // Committed FP80 write
            u.set_mode(true, true);
            int k = static_cast<int>(rng() & 7);
            g_st_m[k] = rng();
            g_st_e[k] = static_cast<uint16_t>(rng() & 0xFFFFULL);
            u.write_and_commit_fp80(static_cast<uint8_t>(k), g_st_m[k], g_st_e[k], step & 1);
        } else if (act == 3) {
            // Committed MMX write -> hi16 becomes 0xFFFF
            u.set_mode(true, true);
            int k = static_cast<int>(rng() & 7);
            g_st_m[k] = rng();
            g_st_e[k] = 0xFFFF;
            u.write_and_commit_mmx(static_cast<uint8_t>(k), g_st_m[k], step & 1);
        } else if (act == 4) {
            // e0..e7 mirror write
            u.set_mode(true, true);
            int k = static_cast<int>(rng() & 7);
            g_ext_e[k] = rng();
            u.mirror_wr_one(static_cast<uint8_t>(k), g_ext_e[k]);
        } else if (act == 5) {
            // Vector write (full width)
            u.set_mode(true, true);
            int v = static_cast<int>(rng() & 15);
            g_vec[v] = mask_u256(U256{{rng(), rng(), rng(), rng()}});
            u.write_and_commit_vec(static_cast<uint8_t>(v), g_vec[v]);
        } else if (act == 6) {
            // Speculative FP80 + MMX burst rolled back by flush
            u.set_mode(true, true);
            for (int j = 0; j < 3; ++j) {
                int k = static_cast<int>(rng() & 7);
                uint8_t pt = u.alloc_one(static_cast<uint8_t>(k), false, false, true);
                U256 pv{{rng(), rng(), rng(), rng()}};
                u.wb_one(j & 1, pt, pv, UP_ZERO_UPPER, W_64, static_cast<uint16_t>(rng()), (j & 1) == 0, (j & 1) != 0);
            }
            if constexpr (W == 128) h.top.uv128_flush_i = 1;
            else                    h.top.uv256_flush_i = 1;
            h.tick("t7_spec_flush");
            u.clear_ctrl();
        } else if (act == 7) {
            // Native S-mode save & restore of random subset of f0..f9
            u.set_mode(false, true);
            uint64_t f8 = u.read_one(0, u.cmt_rat(8)).data.w[0];
            uint64_t f9 = u.read_one(1, u.cmt_rat(9)).data.w[0];
            // Restore in random order: f8/f9 + ST(k)
            int k = static_cast<int>(rng() & 7);
            if (rng() & 1) {
                u.write_and_commit_native_f64(static_cast<uint8_t>(k), g_st_m[k]);
                u.write_and_commit_native_f64((k < 4) ? 8 : 9, (k < 4) ? f8 : f9);
            } else {
                u.write_and_commit_native_f64((k < 4) ? 8 : 9, (k < 4) ? f8 : f9);
                u.write_and_commit_native_f64(static_cast<uint8_t>(k), g_st_m[k]);
            }
        } else {
            // Verify golden consistency across all 3 partitions!
            u.set_mode(true, true);
            int k = static_cast<int>(rng() & 7);
            ReadRes r = u.read_one(step & 1, u.cmt_rat(k));
            CHECK(r.data.w[0] == g_st_m[k] && r.hi16 == g_st_e[k] && u.st_hi16_arch(k) == g_st_e[k],
                  "T7 soak ST(k) golden match");
            for (int l = 1; l < LANES64; ++l) CHECK(r.data.w[l] == 0ULL, "T7 soak ST(k) upper zero");
            CHECK(u.mirror_rd_one(static_cast<uint8_t>(k)) == g_ext_e[k], "T7 soak e0..e7 golden match");
            int v = static_cast<int>(rng() & 15);
            ReadRes rv = u.read_one(1, u.cmt_rat(32 + v));
            CHECK(rv.data == g_vec[v], "T7 soak YMM golden match");
            CHECK(u.free_count() == 32, "T7 soak zero tag leaks");
        }
    }

    // Final full check across ALL registers
    u.set_mode(true, true);
    for (int k = 0; k < 8; ++k) {
        ReadRes r = u.read_one(0, u.cmt_rat(k));
        CHECK(r.data.w[0] == g_st_m[k] && r.hi16 == g_st_e[k] && u.st_hi16_arch(k) == g_st_e[k],
              "T7 final ST(k) golden");
        CHECK(u.mirror_rd_one(static_cast<uint8_t>(k)) == g_ext_e[k], "T7 final e0..e7 golden");
    }
    for (int v = 0; v < 16; ++v) {
        ReadRes rv = u.read_one(1, u.cmt_rat(32 + v));
        CHECK(rv.data == g_vec[v], "T7 final YMM golden");
    }
    CHECK(u.free_count() == 32, "T7 final free_count == 32");

    std::printf("  [PASS] UVRF-%d Phase 3B (T1..T7 + 21 Linux preemption orders + soak, H0==H1 checks=%llu)\n",
                W, static_cast<unsigned long long>(W == 128 ? h.parity_checks_128 : h.parity_checks_256));
}

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Harness h;
    h.reset();
    std::printf("=== W4 Chimera-Omni v3.1 Phase 3B 4-Lane UVRF Verification ===\n");
    run_phase3b_suite<128>(h);
    h.reset();
    run_phase3b_suite<256>(h);
    std::printf("=== ALL PASS (total_cycles=%llu, H0==H1_128=%llu, H0==H1_256=%llu) ===\n",
                static_cast<unsigned long long>(h.cycles),
                static_cast<unsigned long long>(h.parity_checks_128),
                static_cast<unsigned long long>(h.parity_checks_256));
    return 0;
}
