// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v4.0 Wave 1A -- Verilator Unit & Lockstep Parity Testbench
//   - `mosaic_uvrf`: UVRF_W=128 & 256, USE_ICS55_HARD_SRAM=0 == 1 bit-exact
//   - `mosaic_rename`: 48-RAT (`EXT_ARCH_REGS=16`, `DUAL_DST_MODE=1`,
//     `PIPE_RENAME=1`, `NUM_BR_CKPT=8`) across PRF=160 and PRF=192
// ============================================================================

#include "Vtb_w4_v40_uvrf_top.h"
#include "verilated.h"

#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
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

struct U128 {
    uint64_t lo = 0;
    uint64_t hi = 0;
    bool operator==(const U128& o) const { return lo == o.lo && hi == o.hi; }
    bool operator!=(const U128& o) const { return !(*this == o); }
};

struct U256 {
    uint64_t w[4] = {0, 0, 0, 0};
    bool operator==(const U256& o) const {
        return w[0] == o.w[0] && w[1] == o.w[1] && w[2] == o.w[2] && w[3] == o.w[3];
    }
    bool operator!=(const U256& o) const { return !(*this == o); }
};

static inline void set_w128(VlWide<4>& dst, const U128& v) {
    dst[0] = static_cast<uint32_t>(v.lo & 0xFFFFFFFFULL);
    dst[1] = static_cast<uint32_t>(v.lo >> 32);
    dst[2] = static_cast<uint32_t>(v.hi & 0xFFFFFFFFULL);
    dst[3] = static_cast<uint32_t>(v.hi >> 32);
}

static inline U128 get_w128(const VlWide<4>& src) {
    U128 v;
    v.lo = static_cast<uint64_t>(src[0]) | (static_cast<uint64_t>(src[1]) << 32);
    v.hi = static_cast<uint64_t>(src[2]) | (static_cast<uint64_t>(src[3]) << 32);
    return v;
}

static inline void set_w256(VlWide<8>& dst, const U256& v) {
    for (int i = 0; i < 4; ++i) {
        dst[2 * i]     = static_cast<uint32_t>(v.w[i] & 0xFFFFFFFFULL);
        dst[2 * i + 1] = static_cast<uint32_t>(v.w[i] >> 32);
    }
}

static inline U256 get_w256(const VlWide<8>& src) {
    U256 v;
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

static inline U128 fmt128(const U128& wd, const U128& oldd, uint8_t umode, uint8_t wid) {
    U128 r{0, 0};
    if (umode == UP_RV_NANBOX) {
        if (wid == W_32) {
            r.lo = (wd.lo & 0xFFFFFFFFULL) | (0xFFFFFFFFULL << 32);
            r.hi = 0;
        } else if (wid == W_64) {
            r.lo = wd.lo;
            r.hi = 0;
        } else {
            r = wd;
        }
    } else if (umode == UP_KEEP_128) {
        if (wid == W_32) {
            r.lo = (oldd.lo & 0xFFFFFFFF00000000ULL) | (wd.lo & 0xFFFFFFFFULL);
            r.hi = oldd.hi;
        } else if (wid == W_64) {
            r.lo = wd.lo;
            r.hi = oldd.hi;
        } else {
            r = wd;
        }
    } else {
        if (wid == W_32) {
            r.lo = wd.lo & 0xFFFFFFFFULL;
            r.hi = 0;
        } else if (wid == W_64) {
            r.lo = wd.lo;
            r.hi = 0;
        } else {
            r = wd;
        }
    }
    return r;
}

static inline U256 fmt256(const U256& wd, const U256& oldd, uint8_t umode, uint8_t wid) {
    U256 r{};
    if (umode == UP_RV_NANBOX) {
        if (wid == W_32) {
            r.w[0] = (wd.w[0] & 0xFFFFFFFFULL) | (0xFFFFFFFFULL << 32);
        } else if (wid == W_64) {
            r.w[0] = wd.w[0];
        } else if (wid == W_128) {
            r.w[0] = wd.w[0];
            r.w[1] = wd.w[1];
        } else {
            r = wd;
        }
    } else if (umode == UP_KEEP_128) {
        if (wid == W_32) {
            r = oldd;
            r.w[0] = (oldd.w[0] & 0xFFFFFFFF00000000ULL) | (wd.w[0] & 0xFFFFFFFFULL);
        } else if (wid == W_64) {
            r = oldd;
            r.w[0] = wd.w[0];
        } else if (wid == W_128) {
            r = oldd;
            r.w[0] = wd.w[0];
            r.w[1] = wd.w[1];
        } else {
            r = wd;
        }
    } else {
        if (wid == W_32) {
            r.w[0] = wd.w[0] & 0xFFFFFFFFULL;
        } else if (wid == W_64) {
            r.w[0] = wd.w[0];
        } else if (wid == W_128) {
            r.w[0] = wd.w[0];
            r.w[1] = wd.w[1];
        } else {
            r = wd;
        }
    }
    return r;
}

struct Harness {
    VerilatedContext ctx;
    Vtb_w4_v40_uvrf_top top;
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

    void zero_uv128() {
        top.uv128_overlay_i = 0;
        top.uv128_alloc_req_i = 0;
        top.uv128_alloc_arch_i = 0;
        top.uv128_alloc_is_vec_i = 0;
        top.uv128_alloc_is_ext_mirror_i = 0;
        top.uv128_alloc_upper_mode_i = 0;
        top.uv128_rs_arch_i = 0;
        top.uv128_rs_is_vec_i = 0;
        top.uv128_rs_is_ext_mirror_i = 0;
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
        set_w128(top.uv128_wb0_data_i, U128{0, 0});
        top.uv128_wb0_upper_mode_i = 0;
        top.uv128_wb0_width_i = 0;
        top.uv128_wb0_old_data_valid_i = 0;
        set_w128(top.uv128_wb0_old_data_i, U128{0, 0});
        top.uv128_wb1_valid_i = 0;
        top.uv128_wb1_tag_i = 0;
        top.uv128_wb1_old_tag_i = 0;
        set_w128(top.uv128_wb1_data_i, U128{0, 0});
        top.uv128_wb1_upper_mode_i = 0;
        top.uv128_wb1_width_i = 0;
        top.uv128_wb1_old_data_valid_i = 0;
        set_w128(top.uv128_wb1_old_data_i, U128{0, 0});
        top.uv128_mirror_wr_valid_i = 0;
        top.uv128_mirror_wr_idx_i = 0;
        top.uv128_mirror_wr_data_i = 0;
    }

    void zero_uv256() {
        top.uv256_overlay_i = 0;
        top.uv256_alloc_req_i = 0;
        top.uv256_alloc_arch_i = 0;
        top.uv256_alloc_is_vec_i = 0;
        top.uv256_alloc_is_ext_mirror_i = 0;
        top.uv256_alloc_upper_mode_i = 0;
        top.uv256_rs_arch_i = 0;
        top.uv256_rs_is_vec_i = 0;
        top.uv256_rs_is_ext_mirror_i = 0;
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
        top.uv256_wb0_width_i = 0;
        top.uv256_wb0_old_data_valid_i = 0;
        set_w256(top.uv256_wb0_old_data_i, U256{});
        top.uv256_wb1_valid_i = 0;
        top.uv256_wb1_tag_i = 0;
        top.uv256_wb1_old_tag_i = 0;
        set_w256(top.uv256_wb1_data_i, U256{});
        top.uv256_wb1_upper_mode_i = 0;
        top.uv256_wb1_width_i = 0;
        top.uv256_wb1_old_data_valid_i = 0;
        set_w256(top.uv256_wb1_old_data_i, U256{});
        top.uv256_mirror_wr_valid_i = 0;
        top.uv256_mirror_wr_idx_i = 0;
        top.uv256_mirror_wr_data_i = 0;
    }

    void zero_ren() {
        top.ren_s1_fire_i = 1;
        top.ren_s2_ready_i = 1;
        top.ren_alloc_req_i = 0;
        top.ren_alloc_rd6_i = 0;
        top.ren_alloc_is_fp_i = 0;
        top.ren_alloc_zero_i = 0;
        top.ren_alloc_mv_en_i = 0;
        top.ren_alloc_mv_src6_i = 0;
        for (int i = 0; i < 5; ++i) top.ren_rs_addr6_i[i] = 0;
        top.ren_rs_is_fp_i = 0;
        top.ren_wb0_valid_i = 0;
        top.ren_wb0_tag_i = 0;
        top.ren_wb0_gen_i = 0;
        top.ren_wb1_valid_i = 0;
        top.ren_wb1_tag_i = 0;
        top.ren_wb1_gen_i = 0;
        top.ren_commit_valid_i = 0;
        top.ren_commit_rd6_i = 0;
        top.ren_commit_is_fp_i = 0;
        top.ren_commit_tag_i = 0;
        top.ren_commit_gen_i = 0;
        top.ren_br_ckpt_take_i = 0;
        top.ren_br_ckpt_id_i = 0;
        top.ren_br_rec_valid_i = 0;
        top.ren_br_rec_id_i = 0;
        top.ren_flush_restore_i = 0;
    }

    void eval_check_parity(const char* ctx) {
        top.eval();
        if (top.rst_n_i) {
            if (!top.uv128_h0_eq_h1_o) {
                U128 h0r0 = get_w128(top.uv128_rd0_rsp_data_o);
                U128 h1r0 = get_w128(top.uv128_h1_rd0_rsp_data_o);
                U128 h0r1 = get_w128(top.uv128_rd1_rsp_data_o);
                U128 h1r1 = get_w128(top.uv128_h1_rd1_rsp_data_o);
                std::fprintf(stderr,
                             "FATAL: UVRF-128 H0 != H1 at cyc=%llu (%s) diff=0x%08x\n"
                             "  rd0: H0=%016llx_%016llx H1=%016llx_%016llx\n"
                             "  rd1: H0=%016llx_%016llx H1=%016llx_%016llx\n",
                             static_cast<unsigned long long>(cycles), ctx, top.uv128_h1_diff_o,
                             (unsigned long long)h0r0.hi, (unsigned long long)h0r0.lo,
                             (unsigned long long)h1r0.hi, (unsigned long long)h1r0.lo,
                             (unsigned long long)h0r1.hi, (unsigned long long)h0r1.lo,
                             (unsigned long long)h1r1.hi, (unsigned long long)h1r1.lo);
                std::exit(1);
            }
            if (!top.uv256_h0_eq_h1_o) {
                std::fprintf(stderr, "FATAL: UVRF-256 H0 != H1 parity mismatch at cycle %llu (%s)\n",
                             static_cast<unsigned long long>(cycles), ctx);
                std::exit(1);
            }
            parity_checks_128++;
            parity_checks_256++;
        }
    }

    void tick(const char* ctx_name = "tick") {
        top.clk_i = 0;
        top.eval();
        advance(200);
        eval_check_parity(ctx_name);
        top.clk_i = 1;
        top.eval();
        // Advance > Trcqx (86.4ps) so unmodified official ics55_ecos_sram_64x128_m4.v settles
        advance(300);
        top.clk_i = 0;
        top.eval();
        advance(100);
        eval_check_parity(ctx_name);
        cycles++;
    }

    void reset() {
        zero_uv128();
        zero_uv256();
        zero_ren();
        top.rst_n_i = 0;
        for (int i = 0; i < 4; ++i) tick("reset");
        top.rst_n_i = 1;
        eval_check_parity("post-reset");
    }
};

#define CHECK(cond, msg)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            std::fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg);                   \
            std::exit(1);                                                                          \
        }                                                                                          \
    } while (0)

static uint8_t uv_get_rat(const VlWide<14>& rat, int idx) {
    return static_cast<uint8_t>(get_bits(rat, idx * 7, 7));
}

static uint8_t ren_get_map_tag(const VlWide<16>& m, int idx) {
    return static_cast<uint8_t>(get_bits(m, idx * 16, 8));
}

static uint8_t ren_get_ext_tag(const VlWide<8>& m, int ext_idx) {
    return static_cast<uint8_t>(get_bits(m, ext_idx * 16, 8));
}

// ============================================================================
// Suite 1: UVRF 128-bit Directed + Randomized Lockstep (H0 == H1)
// ============================================================================
void test_uvrf_128(Harness& h) {
    h.reset();
    CHECK(h.top.uv128_free_count_o == 32, "UV128 reset free_count == 32");

    // --- T1: Native Mode f/v complete independence + separate dirty bits ---
    h.zero_uv128();
    h.top.uv128_overlay_i = 0;
    // Lane 0: f10, Lane 1: v10, Lane 2: f0, Lane 3: v0
    h.top.uv128_alloc_req_i = 0xF;
    h.top.uv128_alloc_arch_i = (10U << 0) | (10U << 5) | (0U << 10) | (0U << 15);
    h.top.uv128_alloc_is_vec_i = 0b1010;
    h.top.uv128_alloc_is_ext_mirror_i = 0;
    h.top.uv128_alloc_upper_mode_i = (UP_RV_NANBOX << 0) | (UP_RV_NANBOX << 2) |
                                     (UP_ZERO_UPPER << 4) | (UP_KEEP_128 << 6);
    // Lane 1 rs0 reads v10 (must NOT bypass from lane 0's f10!)
    h.top.uv128_rs_arch_i = (10ULL << 15); // s=3 (lane 1, rs0)
    h.top.uv128_rs_is_vec_i = (1U << 3);
    h.eval_check_parity("uv128_t1_alloc");

    CHECK(h.top.uv128_alloc_accepted_o == 0xF, "T1 all 4 lanes accepted");
    CHECK(((h.top.uv128_alloc_uv_idx_o >> 0) & 0x3F) == 10, "T1 lane0 uv_idx == 10 (f10)");
    CHECK(((h.top.uv128_alloc_uv_idx_o >> 6) & 0x3F) == 42, "T1 lane1 uv_idx == 42 (v10)");
    CHECK(((h.top.uv128_alloc_uv_idx_o >> 12) & 0x3F) == 0, "T1 lane2 uv_idx == 0 (f0)");
    CHECK(((h.top.uv128_alloc_uv_idx_o >> 18) & 0x3F) == 32, "T1 lane3 uv_idx == 32 (v0)");
    CHECK(h.top.uv128_alloc_needs_old_o == 0b1000, "T1 only lane3 UP_KEEP_128 needs_old");
    CHECK(((h.top.uv128_rs_bypass_o >> 3) & 1) == 0, "T1 native f10 must NOT bypass v10");
    CHECK(get_bits(h.top.uv128_rs_ptag_o, 21, 7) == 42, "T1 native v10 reads old v10 tag 42");

    uint8_t tf10 = (h.top.uv128_alloc_new_ptag_o >> 0) & 0x7F;
    uint8_t tv10 = (h.top.uv128_alloc_new_ptag_o >> 7) & 0x7F;
    uint8_t tf0  = (h.top.uv128_alloc_new_ptag_o >> 14) & 0x7F;
    uint8_t tv0  = (h.top.uv128_alloc_new_ptag_o >> 21) & 0x7F;
    CHECK(tf10 != tv10 && tf10 != tf0 && tv10 != tv0, "T1 distinct ptags");
    h.tick("uv128_t1_alloc_clk");
    CHECK(h.top.uv128_free_count_o == 28, "T1 free_count == 28");

    // Verify native mode rejects ext_mirror alloc/commit and direct mirror ports
    h.zero_uv128();
    h.top.uv128_overlay_i = 0;
    h.top.uv128_alloc_req_i = 0b0001;
    h.top.uv128_alloc_is_ext_mirror_i = 0b0001;
    h.top.uv128_mirror_wr_valid_i = 1;
    h.top.uv128_mirror_wr_idx_i = 2;
    h.top.uv128_mirror_wr_data_i = 0xDEADBEEFCAFEBABEULL;
    h.top.uv128_mirror_rd_valid_i = 1;
    h.top.uv128_mirror_rd_idx_i = 2;
    h.top.uv128_commit_valid_i = 0b0001;
    h.top.uv128_commit_is_ext_mirror_i = 0b0001;
    h.top.uv128_commit_ptag_i = tf0;
    h.eval_check_parity("uv128_t1_native_reject_mirror");
    CHECK(h.top.uv128_alloc_accepted_o == 0, "T1 native rejects ext_mirror alloc");
    CHECK(h.top.uv128_commit_accepted_o == 0, "T1 native rejects ext_mirror commit");
    CHECK(h.top.uv128_mirror_wr_ready_o == 0, "T1 native rejects mirror_wr");
    CHECK(h.top.uv128_mirror_rd_ready_o == 0, "T1 native rejects mirror_rd");
    CHECK(h.top.uv128_fs_dirty_o == 0 && h.top.uv128_vs_dirty_o == 0, "T1 no dirty on rejected mirror");
    h.tick("uv128_t1_reject_clk");

    // Write f10 (32b NaN-box on even bank) & v10 (128b full on odd bank) simultaneously!
    h.zero_uv128();
    h.top.uv128_wb0_valid_i = 1;
    h.top.uv128_wb0_tag_i = tf10;
    set_w128(h.top.uv128_wb0_data_i, U128{0xAAAA55553F800000ULL, 0x123456789ABCDEF0ULL});
    h.top.uv128_wb0_upper_mode_i = UP_RV_NANBOX;
    h.top.uv128_wb0_width_i = W_32;

    h.top.uv128_wb1_valid_i = 1;
    h.top.uv128_wb1_tag_i = tv10;
    set_w128(h.top.uv128_wb1_data_i, U128{0x1122334455667788ULL, 0x99AABBCCDDEEFF00ULL});
    h.top.uv128_wb1_upper_mode_i = UP_RV_NANBOX;
    h.top.uv128_wb1_width_i = W_FULL;
    h.eval_check_parity("uv128_t1_wb");
    CHECK(h.top.uv128_wb0_ready_o == 1 && h.top.uv128_wb1_ready_o == 1, "T1 dual-bank wb0+wb1 conflict-free");
    h.tick("uv128_t1_wb_clk");

    // Read f10 and v10 simultaneously (different banks) and verify exact NaN-box vs 128b vector
    h.zero_uv128();
    h.top.uv128_rd0_valid_i = 1;
    h.top.uv128_rd0_tag_i = tf10;
    h.top.uv128_rd1_valid_i = 1;
    h.top.uv128_rd1_tag_i = tv10;
    h.eval_check_parity("uv128_t1_rd");
    CHECK(h.top.uv128_rd0_ready_o == 1 && h.top.uv128_rd1_ready_o == 1, "T1 dual-bank rd0+rd1 conflict-free");
    h.tick("uv128_t1_rd_clk");
    CHECK(h.top.uv128_rd0_rsp_valid_o == 1 && h.top.uv128_rd1_rsp_valid_o == 1, "T1 rd responses valid");
    U128 rf10 = get_w128(h.top.uv128_rd0_rsp_data_o);
    U128 rv10 = get_w128(h.top.uv128_rd1_rsp_data_o);
    CHECK((rf10 == U128{0xFFFFFFFF3F800000ULL, 0ULL}), "T1 UP_RV_NANBOX 32b exact");
    CHECK((rv10 == U128{0x1122334455667788ULL, 0x99AABBCCDDEEFF00ULL}), "T1 v10 128b isolated exact");

    // Commit f10 alone -> fs_dirty=1, vs_dirty=0; then commit v10 alone -> fs_dirty=0, vs_dirty=1
    h.zero_uv128();
    h.top.uv128_commit_valid_i = 0b0001;
    h.top.uv128_commit_arch_i = 10;
    h.top.uv128_commit_is_vec_i = 0;
    h.top.uv128_commit_ptag_i = tf10;
    h.eval_check_parity("uv128_t1_cmt_f10");
    CHECK(h.top.uv128_fs_dirty_o == 1 && h.top.uv128_vs_dirty_o == 0, "T1 native f10 commit sets fs_dirty only");
    h.tick("uv128_t1_cmt_f10_clk");
    CHECK(h.top.uv128_free_count_o == 29, "T1 f10 commit frees old tag 10");

    h.zero_uv128();
    h.top.uv128_commit_valid_i = 0b0001;
    h.top.uv128_commit_arch_i = 10;
    h.top.uv128_commit_is_vec_i = 1;
    h.top.uv128_commit_ptag_i = tv10;
    h.eval_check_parity("uv128_t1_cmt_v10");
    CHECK(h.top.uv128_fs_dirty_o == 0 && h.top.uv128_vs_dirty_o == 1, "T1 native v10 commit sets vs_dirty only");
    h.tick("uv128_t1_cmt_v10_clk");
    CHECK(h.top.uv128_free_count_o == 30, "T1 v10 commit frees old tag 42");

    // --- T2: Guest Unified Overlay Mode + e0..e7 <-> f0..f7 Mirror ---
    h.zero_uv128();
    h.top.uv128_overlay_i = 1;
    // Lane 0: scalar FP arch 5 -> uv_rat[37]; Lane 1: vector SIMD reads arch 5 -> MUST RAW bypass!
    // Lane 2: ext_mirror arch 3 -> uv_rat[3] (f3)
    h.top.uv128_alloc_req_i = 0b0101;
    h.top.uv128_alloc_arch_i = (5U << 0) | (3U << 10);
    h.top.uv128_alloc_is_vec_i = 0b0000;
    h.top.uv128_alloc_is_ext_mirror_i = 0b0100;
    h.top.uv128_alloc_upper_mode_i = (UP_ZERO_UPPER << 0) | (UP_ZERO_UPPER << 4);
    // Lane 1 rs0 (s=3): vector SIMD arch 5
    h.top.uv128_rs_arch_i = (5ULL << 15);
    h.top.uv128_rs_is_vec_i = (1U << 3);
    h.eval_check_parity("uv128_t2_overlay");
    CHECK(((h.top.uv128_alloc_uv_idx_o >> 0) & 0x3F) == 37, "T2 guest scalar FP routes to uv_rat[37]");
    CHECK(((h.top.uv128_alloc_uv_idx_o >> 12) & 0x3F) == 3, "T2 guest ext_mirror e3 routes to uv_rat[3]");
    uint8_t tg5 = (h.top.uv128_alloc_new_ptag_o >> 0) & 0x7F;
    uint8_t te3 = (h.top.uv128_alloc_new_ptag_o >> 14) & 0x7F;
    CHECK(((h.top.uv128_rs_bypass_o >> 3) & 1) == 1, "T2 guest scalar->vector RAW bypass");
    CHECK(get_bits(h.top.uv128_rs_ptag_o, 21, 7) == tg5, "T2 guest vector sees scalar FP new tag");
    h.tick("uv128_t2_overlay_clk");

    // Commit guest scalar FP -> vs_dirty=1, fs_dirty=0!
    h.zero_uv128();
    h.top.uv128_overlay_i = 1;
    h.top.uv128_commit_valid_i = 0b0001;
    h.top.uv128_commit_arch_i = 5;
    h.top.uv128_commit_is_vec_i = 0;
    h.top.uv128_commit_is_ext_mirror_i = 0;
    h.top.uv128_commit_ptag_i = tg5;
    h.eval_check_parity("uv128_t2_cmt_guest_fp");
    CHECK(h.top.uv128_vs_dirty_o == 1 && h.top.uv128_fs_dirty_o == 0, "T2 guest scalar FP sets vs_dirty only");
    h.tick("uv128_t2_cmt_guest_fp_clk");

    // Commit guest ext_mirror e3 -> fs_dirty=1, vs_dirty=0!
    h.zero_uv128();
    h.top.uv128_overlay_i = 1;
    h.top.uv128_commit_valid_i = 0b0001;
    h.top.uv128_commit_arch_i = 3;
    h.top.uv128_commit_is_ext_mirror_i = 1;
    h.top.uv128_commit_ptag_i = te3;
    h.eval_check_parity("uv128_t2_cmt_mirror");
    CHECK(h.top.uv128_fs_dirty_o == 1 && h.top.uv128_vs_dirty_o == 0, "T2 ext_mirror commit sets fs_dirty only");
    h.tick("uv128_t2_cmt_mirror_clk");

    // Direct e0..e7 <-> f0..f7 mirror write/read all 8 registers!
    for (int e = 0; e < 8; ++e) {
        uint64_t val = 0xE000000000000000ULL | (static_cast<uint64_t>(e) << 40) | (0x123456789ULL + e * 77);
        h.zero_uv128();
        h.top.uv128_overlay_i = 1;
        h.top.uv128_mirror_wr_valid_i = 1;
        h.top.uv128_mirror_wr_idx_i = e;
        h.top.uv128_mirror_wr_data_i = val;
        h.eval_check_parity("uv128_t2_mirror_wr");
        CHECK(h.top.uv128_mirror_wr_ready_o == 1, "T2 direct mirror_wr accepted");
        CHECK(h.top.uv128_fs_dirty_o == 1 && h.top.uv128_vs_dirty_o == 0, "T2 direct mirror_wr asserts fs_dirty");
        h.tick("uv128_t2_mirror_wr_clk");
    }
    for (int e = 0; e < 8; ++e) {
        uint64_t exp = 0xE000000000000000ULL | (static_cast<uint64_t>(e) << 40) | (0x123456789ULL + e * 77);
        h.zero_uv128();
        h.top.uv128_overlay_i = 1;
        h.top.uv128_mirror_rd_valid_i = 1;
        h.top.uv128_mirror_rd_idx_i = e;
        h.eval_check_parity("uv128_t2_mirror_rd");
        CHECK(h.top.uv128_mirror_rd_ready_o == 1, "T2 direct mirror_rd accepted");
        h.tick("uv128_t2_mirror_rd_clk");
        CHECK(h.top.uv128_mirror_rd_rsp_valid_o == 1, "T2 mirror_rd rsp valid");
        CHECK(h.top.uv128_mirror_rd_rsp_data_o == exp, "T2 mirror_rd exact 64b match");
    }

    // --- T3: Upper-Bit Policies (UP_ZERO_UPPER + UP_KEEP_128 external & internal RMW) ---
    // Seed tg5 with full 128b pattern, then allocate two dependent UP_KEEP_128 uops on arch 5
    U128 seed{0xFEDCBA9876543210ULL, 0xCAFEBABE01234567ULL};
    h.zero_uv128();
    h.top.uv128_overlay_i = 1;
    h.top.uv128_wb0_valid_i = 1;
    h.top.uv128_wb0_tag_i = tg5;
    set_w128(h.top.uv128_wb0_data_i, seed);
    h.top.uv128_wb0_upper_mode_i = UP_RV_NANBOX;
    h.top.uv128_wb0_width_i = W_FULL;
    h.tick("uv128_t3_seed");

    // Allocate 3 lanes on guest arch 5: lane 0 UP_KEEP_128, lane 1 UP_KEEP_128 (WAW chain!), lane 2 UP_ZERO_UPPER
    h.zero_uv128();
    h.top.uv128_overlay_i = 1;
    h.top.uv128_alloc_req_i = 0b0111;
    h.top.uv128_alloc_arch_i = (5U << 0) | (5U << 5) | (5U << 10);
    h.top.uv128_alloc_upper_mode_i = (UP_KEEP_128 << 0) | (UP_KEEP_128 << 2) | (UP_ZERO_UPPER << 4);
    h.eval_check_parity("uv128_t3_alloc");
    uint8_t tk1 = (h.top.uv128_alloc_new_ptag_o >> 0) & 0x7F;
    uint8_t tk2 = (h.top.uv128_alloc_new_ptag_o >> 7) & 0x7F;
    uint8_t tz1 = (h.top.uv128_alloc_new_ptag_o >> 14) & 0x7F;
    CHECK(((h.top.uv128_alloc_old_ptag_o >> 0) & 0x7F) == tg5, "T3 lane0 old_ptag == tg5");
    CHECK(((h.top.uv128_alloc_old_ptag_o >> 7) & 0x7F) == tk1, "T3 lane1 WAW old_ptag == tk1");
    CHECK(h.top.uv128_alloc_needs_old_o == 0b0011, "T3 lanes 0,1 need old_ptag; lane2 UP_ZERO_UPPER does not");
    h.tick("uv128_t3_alloc_clk");

    // Step 1: Internal 1-cycle RMW (old_data_valid=0) on tk1 reading tg5, writing 32-bit low word!
    U128 w_k1_in{0x99999999AABBCCDDULL, 0x7777777766666666ULL};
    U128 exp_k1 = fmt128(w_k1_in, seed, UP_KEEP_128, W_32);
    h.zero_uv128();
    h.top.uv128_wb0_valid_i = 1;
    h.top.uv128_wb0_tag_i = tk1;
    h.top.uv128_wb0_old_tag_i = tg5;
    set_w128(h.top.uv128_wb0_data_i, w_k1_in);
    h.top.uv128_wb0_upper_mode_i = UP_KEEP_128;
    h.top.uv128_wb0_width_i = W_32;
    h.top.uv128_wb0_old_data_valid_i = 0;
    h.eval_check_parity("uv128_t3_rmw1");
    CHECK(h.top.uv128_wb0_ready_o == 1, "T3 internal RMW1 accepted");
    h.tick("uv128_t3_rmw1_clk");

    // Step 2 (BACK-TO-BACK!): On the VERY NEXT CYCLE as RMW1 drains tk1, issue RMW2 for tk2 reading tk1
    // (tests live incoming-writeback-to-RMW bypass!) writing 64-bit low dword!
    U128 w_k2_in{0x13579BDF2468ACE0ULL, 0x0ULL};
    U128 exp_k2 = fmt128(w_k2_in, exp_k1, UP_KEEP_128, W_64);
    h.zero_uv128();
    h.top.uv128_wb1_valid_i = 1;
    h.top.uv128_wb1_tag_i = tk2;
    h.top.uv128_wb1_old_tag_i = tk1;
    set_w128(h.top.uv128_wb1_data_i, w_k2_in);
    h.top.uv128_wb1_upper_mode_i = UP_KEEP_128;
    h.top.uv128_wb1_width_i = W_64;
    h.top.uv128_wb1_old_data_valid_i = 0;
    // Also write tz1 with UP_ZERO_UPPER 32-bit in parallel (if bank free)
    h.eval_check_parity("uv128_t3_rmw2");
    CHECK(h.top.uv128_wb1_ready_o == 1, "T3 back-to-back RMW2 accepted via bypass");
    h.tick("uv128_t3_rmw2_clk");

    // Drain RMW2 + write tz1 UP_ZERO_UPPER 32b + read tk1 and tk2 simultaneously!
    U128 w_z1_in{0xFFFFFFFF11223344ULL, 0xFFFFFFFFFFFFFFFFULL};
    h.zero_uv128();
    h.top.uv128_wb0_valid_i = 1;
    h.top.uv128_wb0_tag_i = tz1;
    set_w128(h.top.uv128_wb0_data_i, w_z1_in);
    h.top.uv128_wb0_upper_mode_i = UP_ZERO_UPPER;
    h.top.uv128_wb0_width_i = W_32;
    h.top.uv128_rd0_valid_i = 1;
    h.top.uv128_rd0_tag_i = tk1;
    h.top.uv128_rd1_valid_i = 1;
    h.top.uv128_rd1_tag_i = tk2;
    h.eval_check_parity("uv128_t3_read_k1_k2");
    // Retry tz1 on next cycle if bank-conflicted with draining RMW2
    bool tz1_done = h.top.uv128_wb0_ready_o;
    CHECK(h.top.uv128_rd0_ready_o == 1 && h.top.uv128_rd1_ready_o == 1, "T3 read tk1 & bypass tk2");
    h.tick("uv128_t3_read_k1_k2_clk");
    CHECK(get_w128(h.top.uv128_rd0_rsp_data_o) == exp_k1, "T3 UP_KEEP_128 32b internal RMW exact");
    CHECK(get_w128(h.top.uv128_rd1_rsp_data_o) == exp_k2, "T3 back-to-back UP_KEEP_128 64b RMW exact");

    if (!tz1_done) {
        h.zero_uv128();
        h.top.uv128_wb0_valid_i = 1;
        h.top.uv128_wb0_tag_i = tz1;
        set_w128(h.top.uv128_wb0_data_i, w_z1_in);
        h.top.uv128_wb0_upper_mode_i = UP_ZERO_UPPER;
        h.top.uv128_wb0_width_i = W_32;
        h.eval_check_parity("uv128_t3_tz1_retry");
        CHECK(h.top.uv128_wb0_ready_o == 1, "T3 tz1 retry accepted");
        h.tick("uv128_t3_tz1_retry_clk");
    }
    h.zero_uv128();
    h.top.uv128_rd0_valid_i = 1;
    h.top.uv128_rd0_tag_i = tz1;
    h.tick("uv128_t3_rd_tz1");
    CHECK((get_w128(h.top.uv128_rd0_rsp_data_o) == U128{0x0000000011223344ULL, 0ULL}),
          "T3 UP_ZERO_UPPER 32b exact");

    // --- T4: Same-bank WBUF deferral -> WBUF bypass -> WBUF drain -> SRAM read ---
    // Choose two tags in Bank 0 (even tags): 0 and 2 (both committed, non-free!)
    U128 d_t0{0x0102030405060708ULL, 0x090A0B0C0D0E0F10ULL};
    U128 d_t2{0xA1A2A3A4A5A6A7A8ULL, 0xA9AAABACADAEAF00ULL};
    // Write tag 0 AND read tag 4 (same bank 0) simultaneously -> forces tag 0 into wbuf[0]!
    h.zero_uv128();
    h.top.uv128_wb0_valid_i = 1;
    h.top.uv128_wb0_tag_i = 0;
    set_w128(h.top.uv128_wb0_data_i, d_t0);
    h.top.uv128_wb0_upper_mode_i = UP_RV_NANBOX;
    h.top.uv128_wb0_width_i = W_FULL;
    h.top.uv128_rd0_valid_i = 1;
    h.top.uv128_rd0_tag_i = 4; // bank 0, different row
    h.eval_check_parity("uv128_t4_defer");
    CHECK(h.top.uv128_wb0_ready_o == 1 && h.top.uv128_rd0_ready_o == 1, "T4 same-bank R+W accepted via wbuf");
    h.tick("uv128_t4_defer_clk");

    // Next cycle: read tag 0 (hits wbuf[0]!) while ALSO writing tag 2 (drains tag 0 -> SRAM, loads tag 2 -> wbuf[0]!)
    h.zero_uv128();
    h.top.uv128_wb0_valid_i = 1;
    h.top.uv128_wb0_tag_i = 2;
    set_w128(h.top.uv128_wb0_data_i, d_t2);
    h.top.uv128_wb0_upper_mode_i = UP_RV_NANBOX;
    h.top.uv128_wb0_width_i = W_FULL;
    h.top.uv128_rd0_valid_i = 1;
    h.top.uv128_rd0_tag_i = 0;
    h.top.uv128_rd1_valid_i = 1;
    h.top.uv128_rd1_tag_i = 2;
    h.eval_check_parity("uv128_t4_drain_and_byp");
    CHECK(h.top.uv128_wb0_ready_o == 1 && h.top.uv128_rd0_ready_o == 1 && h.top.uv128_rd1_ready_o == 1,
          "T4 wbuf bypass + incoming bypass + wbuf drain all in 1 cycle");
    h.tick("uv128_t4_drain_and_byp_clk");
    CHECK(get_w128(h.top.uv128_rd0_rsp_data_o) == d_t0, "T4 wbuf[0] bypass exact");
    CHECK(get_w128(h.top.uv128_rd1_rsp_data_o) == d_t2, "T4 incoming wb0 bypass exact");

    // Idle 1 cycle so wbuf[0] (tag 2) drains to SRAM, then read tag 0 and tag 2 back from SRAM
    h.zero_uv128();
    h.tick("uv128_t4_idle_drain");
    h.top.uv128_rd0_valid_i = 1;
    h.top.uv128_rd0_tag_i = 0;
    h.tick("uv128_t4_sram_rd0");
    CHECK(get_w128(h.top.uv128_rd0_rsp_data_o) == d_t0, "T4 tag 0 drained to hard SRAM exact");
    h.top.uv128_rd0_valid_i = 1;
    h.top.uv128_rd0_tag_i = 2;
    h.tick("uv128_t4_sram_rd2");
    CHECK(get_w128(h.top.uv128_rd0_rsp_data_o) == d_t2, "T4 tag 2 drained to hard SRAM exact");

    // --- T5: O(1) Branch Checkpoints (NUM_BR_CKPT=8), Nested Restore & Full Flush ---
    h.reset();
    // Save checkpoint 0 mid-group at lane 1 of a 4-lane alloc!
    h.zero_uv128();
    h.top.uv128_alloc_req_i = 0xF;
    h.top.uv128_alloc_arch_i = (1U << 0) | (2U << 5) | (3U << 10) | (4U << 15);
    h.top.uv128_ckpt_save_i = 1;
    h.top.uv128_ckpt_save_id_i = 0;
    h.top.uv128_ckpt_save_at_lane_en_i = 1;
    h.top.uv128_ckpt_save_lane_i = 1;
    h.eval_check_parity("uv128_t5_save0");
    uint8_t c_t1 = (h.top.uv128_alloc_new_ptag_o >> 0) & 0x7F;
    uint8_t c_t2 = (h.top.uv128_alloc_new_ptag_o >> 7) & 0x7F;
    uint8_t c_t3 = (h.top.uv128_alloc_new_ptag_o >> 14) & 0x7F;
    uint8_t c_t4 = (h.top.uv128_alloc_new_ptag_o >> 21) & 0x7F;
    h.tick("uv128_t5_save0_clk");
    CHECK(h.top.uv128_free_count_o == 28, "T5 free_count == 28 after 4 allocs");
    CHECK(h.top.uv128_ckpt_valid_o == 0x01, "T5 ckpt 0 valid");

    // Diverge further and save nested checkpoint 5 at end of group
    h.zero_uv128();
    h.top.uv128_alloc_req_i = 0xF;
    h.top.uv128_alloc_arch_i = (5U << 0) | (6U << 5) | (7U << 10) | (8U << 15);
    h.top.uv128_ckpt_save_i = 1;
    h.top.uv128_ckpt_save_id_i = 5;
    h.tick("uv128_t5_save5_clk");
    CHECK(h.top.uv128_free_count_o == 24, "T5 free_count == 24");
    CHECK(h.top.uv128_ckpt_valid_o == 0x21, "T5 ckpt 0 and 5 valid");

    // Diverge past ckpt 5 + commit pre-ckpt0 tag c_t1 (f1) while BOTH ckpts are live!
    h.zero_uv128();
    h.top.uv128_alloc_req_i = 0b0011;
    h.top.uv128_alloc_arch_i = (9U << 0) | (10U << 5);
    h.top.uv128_commit_valid_i = 0b0001;
    h.top.uv128_commit_arch_i = 1;
    h.top.uv128_commit_ptag_i = c_t1;
    h.tick("uv128_t5_diverge_cmt");
    CHECK(h.top.uv128_free_count_o == 23, "T5 +1 commit free -2 alloc == 23");

    // Restore nested ckpt 5 -> reclaims f9, f10 (2 tags -> 25), keeps ckpt 0 & c_t1..c_t4!
    h.zero_uv128();
    h.top.uv128_ckpt_restore_i = 1;
    h.top.uv128_ckpt_restore_id_i = 5;
    h.tick("uv128_t5_restore5");
    CHECK(h.top.uv128_free_count_o == 25, "T5 restore ckpt 5 reclaims 2 tags -> 25");
    CHECK(h.top.uv128_ckpt_valid_o == 0x01, "T5 ckpt 5 cleared, ckpt 0 preserved");
    CHECK(uv_get_rat(h.top.uv128_spec_rat_o, 3) == c_t3, "T5 f3 preserved at ckpt 5");
    CHECK(uv_get_rat(h.top.uv128_spec_rat_o, 9) == 9, "T5 f9 restored to original tag 9");

    // Restore older ckpt 0 -> reclaims f3, f4, f5, f6, f7, f8 (6 tags -> 31), keeps c_t1 (committed) & c_t2!
    h.zero_uv128();
    h.top.uv128_ckpt_restore_i = 1;
    h.top.uv128_ckpt_restore_id_i = 0;
    h.tick("uv128_t5_restore0");
    CHECK(h.top.uv128_free_count_o == 31, "T5 restore ckpt 0 reclaims 6 tags -> 31 (c_t2 still spec)");
    CHECK(h.top.uv128_ckpt_valid_o == 0x00, "T5 all ckpts cleared");
    CHECK(uv_get_rat(h.top.uv128_spec_rat_o, 1) == c_t1, "T5 f1 kept");
    CHECK(uv_get_rat(h.top.uv128_spec_rat_o, 2) == c_t2, "T5 f2 kept");
    CHECK(uv_get_rat(h.top.uv128_spec_rat_o, 3) == 3 && uv_get_rat(h.top.uv128_spec_rat_o, 4) == 4,
          "T5 mid-group lanes 2..3 after ckpt0 lane 1 reclaimed");
    (void)c_t4;

    // Full flush -> reclaims c_t2 -> free_count == 32, spec_rat == cmt_rat!
    h.zero_uv128();
    h.top.uv128_flush_i = 1;
    h.tick("uv128_t5_flush");
    CHECK(h.top.uv128_free_count_o == 32, "T5 full flush restores 32 free tags");
    CHECK(uv_get_rat(h.top.uv128_spec_rat_o, 1) == c_t1, "T5 committed f1 survives flush");
    CHECK(uv_get_rat(h.top.uv128_spec_rat_o, 2) == 2, "T5 uncommitted f2 restored on flush");

    // --- T6: 2,000-Cycle Randomized Golden-Model Stress Soak (H0 == H1) ---
    h.reset();
    std::mt19937_64 rng(0x40A128FACEBEEFULL);
    std::array<U128, 96> g_mem{};
    std::array<bool, 96> g_live{};
    std::array<uint8_t, 64> g_spec{};
    std::array<uint8_t, 64> g_cmt{};
    for (int i = 0; i < 64; ++i) {
        g_spec[i] = i;
        g_cmt[i] = i;
        g_live[i] = true;
    }
    struct Inflight {
        uint8_t uv_idx;
        uint8_t arch;
        bool is_vec;
        bool is_mir;
        bool overlay;
        uint8_t tag;
        uint8_t old_tag;
        uint8_t umode;
        uint8_t width;
        bool written;
        bool rmw_pending;
        U128 rmw_val;
    };
    std::deque<Inflight> rob;

    bool exp_rd0_v = false, exp_rd1_v = false, exp_mrd_v = false;
    U128 exp_rd0_d{}, exp_rd1_d{};
    uint64_t exp_mrd_d = 0;
    bool dut_rmw_busy = false;
    uint8_t dut_rmw_tag = 0;
    U128 dut_rmw_merged{};

    for (int cyc = 0; cyc < 2000; ++cyc) {
        // Check 1-cycle read responses from previous cycle
        if (exp_rd0_v) {
            CHECK(h.top.uv128_rd0_rsp_valid_o == 1, "T6 rd0 rsp valid");
            CHECK(get_w128(h.top.uv128_rd0_rsp_data_o) == exp_rd0_d, "T6 rd0 rsp golden data exact");
        }
        if (exp_rd1_v) {
            CHECK(h.top.uv128_rd1_rsp_valid_o == 1, "T6 rd1 rsp valid");
            CHECK(get_w128(h.top.uv128_rd1_rsp_data_o) == exp_rd1_d, "T6 rd1 rsp golden data exact");
        }
        if (exp_mrd_v) {
            CHECK(h.top.uv128_mirror_rd_rsp_valid_o == 1, "T6 mirror_rd rsp valid");
            CHECK(h.top.uv128_mirror_rd_rsp_data_o == exp_mrd_d, "T6 mirror_rd rsp golden data exact");
        }

        h.zero_uv128();
        bool overlay = (rng() % 2) != 0;
        h.top.uv128_overlay_i = overlay ? 1 : 0;

        // Occasional full flush (every ~120 cycles when no pending RMW ambiguity)
        bool do_flush = ((rng() % 120) == 0) && !rob.empty();
        if (do_flush) {
            h.top.uv128_flush_i = 1;
            h.eval_check_parity("uv128_t6_flush");
            for (const auto& e : rob) {
                g_live[e.tag] = false;
                g_mem[e.tag] = U128{0, 0};
            }
            rob.clear();
            g_spec = g_cmt;
            dut_rmw_busy = false;
            exp_rd0_v = exp_rd1_v = exp_mrd_v = false;
            h.tick("uv128_t6_flush_clk");
            CHECK(h.top.uv128_free_count_o == 32, "T6 post-flush free_count == 32");
            continue;
        }

        // 1. Commit up to 2 oldest written ROB entries whose mode matches current overlay
        uint8_t c_valid = 0, c_vec = 0, c_mir = 0;
        uint32_t c_arch = 0, c_ptag = 0;
        int c_cnt = 0;
        for (int k = 0; k < 2 && !rob.empty(); ++k) {
            auto& hd = rob.front();
            if (!hd.written || hd.rmw_pending || hd.overlay != overlay) break;
            if (dut_rmw_busy && (dut_rmw_tag == hd.tag || dut_rmw_tag == g_cmt[hd.uv_idx])) break;
            // Don't free a tag still referenced by another ROB entry's old_tag
            uint8_t freed = g_cmt[hd.uv_idx];
            bool needed_by_older = false;
            for (size_t i = 1; i < rob.size(); ++i) {
                if (rob[i].old_tag == freed && !rob[i].written) {
                    needed_by_older = true;
                    break;
                }
            }
            if (needed_by_older) break;
            c_valid |= (1U << k);
            c_arch  |= (static_cast<uint32_t>(hd.arch) << (5 * k));
            c_vec   |= (hd.is_vec ? (1U << k) : 0);
            c_mir   |= (hd.is_mir ? (1U << k) : 0);
            c_ptag  |= (static_cast<uint32_t>(hd.tag) << (7 * k));
            c_cnt++;
            // Defer state update until after eval
            break;
        }
        h.top.uv128_commit_valid_i = c_valid;
        h.top.uv128_commit_arch_i = c_arch;
        h.top.uv128_commit_is_vec_i = c_vec;
        h.top.uv128_commit_is_ext_mirror_i = c_mir;
        h.top.uv128_commit_ptag_i = c_ptag;

        // 2. Allocate 0..3 new uops if free_count >= 8
        int n_alloc = (h.top.uv128_free_count_o >= 8 && rob.size() < 24) ? static_cast<int>(rng() % 4) : 0;
        uint8_t a_req = 0, a_vec = 0, a_mir = 0, a_um = 0;
        uint32_t a_arch = 0;
        std::array<uint8_t, 4> a_wid{};
        for (int k = 0; k < n_alloc; ++k) {
            bool is_m = overlay && ((rng() % 5) == 0);
            bool is_v = !is_m && ((rng() % 2) != 0);
            uint8_t ar = is_m ? static_cast<uint8_t>(rng() % 8) : static_cast<uint8_t>(rng() % 32);
            uint8_t um = is_m ? UP_ZERO_UPPER : static_cast<uint8_t>(rng() % 3);
            uint8_t wd = is_m ? W_64 : static_cast<uint8_t>(rng() % 4);
            a_req  |= (1U << k);
            a_arch |= (static_cast<uint32_t>(ar) << (5 * k));
            a_vec  |= (is_v ? (1U << k) : 0);
            a_mir  |= (is_m ? (1U << k) : 0);
            a_um   |= (um << (2 * k));
            a_wid[k] = wd;
        }
        h.top.uv128_alloc_req_i = a_req;
        h.top.uv128_alloc_arch_i = a_arch;
        h.top.uv128_alloc_is_vec_i = a_vec;
        h.top.uv128_alloc_is_ext_mirror_i = a_mir;
        h.top.uv128_alloc_upper_mode_i = a_um;

        // 3. Pick up to 2 unwritten ROB entries whose old_tag is written (if UP_KEEP_128) for wb0/wb1
        int wb_idx[2] = {-1, -1};
        U128 wb_raw[2];
        bool wb_ext_old[2] = {false, false};
        for (size_t i = 0; i < rob.size() && (wb_idx[0] < 0 || wb_idx[1] < 0); ++i) {
            if (rob[i].written || rob[i].rmw_pending) continue;
            // If UP_KEEP_128, ensure old_tag is already written (not pending RMW)
            bool old_in_rob_unwritten = false;
            for (size_t j = 0; j < i; ++j) {
                if (rob[j].tag == rob[i].old_tag && (!rob[j].written || rob[j].rmw_pending)) {
                    old_in_rob_unwritten = true;
                    break;
                }
            }
            if (rob[i].umode == UP_KEEP_128 && old_in_rob_unwritten) continue;
            if (wb_idx[0] < 0) wb_idx[0] = static_cast<int>(i);
            else if (rob[i].tag != rob[wb_idx[0]].tag) wb_idx[1] = static_cast<int>(i);
        }
        for (int p = 0; p < 2; ++p) {
            if (wb_idx[p] >= 0) {
                auto& e = rob[wb_idx[p]];
                wb_raw[p] = U128{rng(), rng()};
                wb_ext_old[p] = ((rng() % 2) == 0);
                if (p == 0) {
                    h.top.uv128_wb0_valid_i = 1;
                    h.top.uv128_wb0_tag_i = e.tag;
                    h.top.uv128_wb0_old_tag_i = e.old_tag;
                    set_w128(h.top.uv128_wb0_data_i, wb_raw[p]);
                    h.top.uv128_wb0_upper_mode_i = e.umode;
                    h.top.uv128_wb0_width_i = e.width;
                    h.top.uv128_wb0_old_data_valid_i = wb_ext_old[p] ? 1 : 0;
                    set_w128(h.top.uv128_wb0_old_data_i, g_mem[e.old_tag]);
                } else {
                    h.top.uv128_wb1_valid_i = 1;
                    h.top.uv128_wb1_tag_i = e.tag;
                    h.top.uv128_wb1_old_tag_i = e.old_tag;
                    set_w128(h.top.uv128_wb1_data_i, wb_raw[p]);
                    h.top.uv128_wb1_upper_mode_i = e.umode;
                    h.top.uv128_wb1_width_i = e.width;
                    h.top.uv128_wb1_old_data_valid_i = wb_ext_old[p] ? 1 : 0;
                    set_w128(h.top.uv128_wb1_old_data_i, g_mem[e.old_tag]);
                }
            }
        }

        // 4. Optional direct mirror write & read in overlay mode (avoid colliding with committed tag freeing)
        uint8_t mwr_idx = static_cast<uint8_t>(rng() % 8);
        uint64_t mwr_data = rng();
        bool try_mwr = overlay && ((rng() % 4) == 0);
        if (try_mwr && !(c_cnt > 0 && rob.front().uv_idx == mwr_idx)) {
            h.top.uv128_mirror_wr_valid_i = 1;
            h.top.uv128_mirror_wr_idx_i = mwr_idx;
            h.top.uv128_mirror_wr_data_i = mwr_data;
        }
        uint8_t mrd_idx = static_cast<uint8_t>(rng() % 8);
        if (overlay && ((rng() % 3) == 0)) {
            h.top.uv128_mirror_rd_valid_i = 1;
            h.top.uv128_mirror_rd_idx_i = mrd_idx;
        }

        // 5. Random reads on live tags
        uint8_t r0_tag = g_spec[rng() % 64];
        uint8_t r1_tag = g_spec[rng() % 64];
        h.top.uv128_rd0_valid_i = 1;
        h.top.uv128_rd0_tag_i = r0_tag;
        h.top.uv128_rd1_valid_i = 1;
        h.top.uv128_rd1_tag_i = r1_tag;

        h.eval_check_parity("uv128_t6_eval");

        // Compute effective same-cycle write values for golden read predictions!
        std::array<U128, 96> eff_mem = g_mem;
        if (dut_rmw_busy) {
            eff_mem[dut_rmw_tag] = dut_rmw_merged;
        }
        bool next_rmw_busy = false;
        uint8_t next_rmw_tag = 0;
        U128 next_rmw_merged{};
        for (int p = 0; p < 2; ++p) {
            bool rdy = (p == 0) ? h.top.uv128_wb0_ready_o : h.top.uv128_wb1_ready_o;
            if (wb_idx[p] >= 0 && rdy) {
                auto& e = rob[wb_idx[p]];
                bool is_rmw = (e.umode == UP_KEEP_128) && (e.width == W_32 || e.width == W_64) && !wb_ext_old[p];
                if (is_rmw) {
                    e.rmw_pending = true;
                    next_rmw_busy = true;
                    next_rmw_tag = e.tag;
                    next_rmw_merged = fmt128(wb_raw[p], eff_mem[e.old_tag], UP_KEEP_128, e.width);
                } else {
                    U128 val = fmt128(wb_raw[p], g_mem[e.old_tag], e.umode, e.width);
                    eff_mem[e.tag] = val;
                    e.written = true;
                }
            }
        }
        if (h.top.uv128_mirror_wr_ready_o) {
            uint8_t mt = g_cmt[mwr_idx];
            eff_mem[mt] = U128{mwr_data, 0ULL};
        }

        // Complete draining RMW from previous cycle
        if (dut_rmw_busy) {
            for (auto& e : rob) {
                if (e.rmw_pending && e.tag == dut_rmw_tag) {
                    e.rmw_pending = false;
                    e.written = true;
                }
            }
        }

        exp_rd0_v = h.top.uv128_rd0_ready_o;
        exp_rd0_d = eff_mem[r0_tag];
        exp_rd1_v = h.top.uv128_rd1_ready_o;
        exp_rd1_d = eff_mem[r1_tag];
        exp_mrd_v = h.top.uv128_mirror_rd_ready_o;
        exp_mrd_d = eff_mem[g_cmt[mrd_idx]].lo;

        // Commit golden state update
        g_mem = eff_mem;
        if (c_cnt > 0 && (h.top.uv128_commit_accepted_o & 1)) {
            auto hd = rob.front();
            rob.pop_front();
            uint8_t old_cmt = g_cmt[hd.uv_idx];
            g_cmt[hd.uv_idx] = hd.tag;
            if (old_cmt != hd.tag) {
                g_live[old_cmt] = false;
                g_mem[old_cmt] = U128{0, 0};
            }
        }

        // Alloc golden state update
        for (int k = 0; k < n_alloc; ++k) {
            if ((h.top.uv128_alloc_accepted_o >> k) & 1) {
                uint8_t uv = (h.top.uv128_alloc_uv_idx_o >> (6 * k)) & 0x3F;
                uint8_t nt = (h.top.uv128_alloc_new_ptag_o >> (7 * k)) & 0x7F;
                uint8_t ot = (h.top.uv128_alloc_old_ptag_o >> (7 * k)) & 0x7F;
                CHECK(ot == g_spec[uv], "T6 alloc old_ptag matches golden spec_rat");
                g_spec[uv] = nt;
                g_live[nt] = true;
                g_mem[nt] = U128{0, 0};
                rob.push_back(Inflight{
                    uv,
                    static_cast<uint8_t>((a_arch >> (5 * k)) & 0x1F),
                    ((a_vec >> k) & 1) != 0,
                    ((a_mir >> k) & 1) != 0,
                    overlay,
                    nt,
                    ot,
                    static_cast<uint8_t>((a_um >> (2 * k)) & 3),
                    a_wid[k],
                    false,
                    false,
                    U128{0, 0}
                });
            }
        }

        dut_rmw_busy = next_rmw_busy;
        dut_rmw_tag = next_rmw_tag;
        dut_rmw_merged = next_rmw_merged;

        h.tick("uv128_t6_clk");

        // Verify RAT & free_count exact match
        int live_cnt = 0;
        for (int t = 0; t < 96; ++t) live_cnt += g_live[t] ? 1 : 0;
        CHECK(h.top.uv128_free_count_o == (96 - live_cnt), "T6 free_count exact");
        for (int a = 0; a < 64; ++a) {
            CHECK(uv_get_rat(h.top.uv128_spec_rat_o, a) == g_spec[a], "T6 spec_rat exact");
            CHECK(uv_get_rat(h.top.uv128_cmt_rat_o, a) == g_cmt[a], "T6 cmt_rat exact");
        }
    }

    std::printf("  [PASS] UVRF-128 (T1..T6, 2000-cycle golden soak, H0==H1 parity checks=%llu)\n",
                static_cast<unsigned long long>(h.parity_checks_128));
}

// ============================================================================
// Suite 2: UVRF 256-bit Directed + Randomized Lockstep (H0 == H1, 4x 64x128)
// ============================================================================
void test_uvrf_256(Harness& h) {
    h.reset();
    CHECK(h.top.uv256_free_count_o == 32, "UV256 reset free_count == 32");

    // Seed v4 (tag 36, bank 0) with full 256-bit pattern
    U256 seed256{{0x1111222233334444ULL, 0x5555666677778888ULL,
                  0x9999AAAABBBBCCCCULL, 0xDDDDEEEEFFFF0123ULL}};
    h.zero_uv256();
    h.top.uv256_wb1_valid_i = 1;
    h.top.uv256_wb1_tag_i = 36;
    set_w256(h.top.uv256_wb1_data_i, seed256);
    h.top.uv256_wb1_upper_mode_i = UP_RV_NANBOX;
    h.top.uv256_wb1_width_i = W_FULL;
    h.tick("uv256_seed");

    // Allocate 4 new tags on v4:
    //   lane0: UP_KEEP_128 (32b RMW -> must preserve [255:32] including [255:128]!)
    //   lane1: UP_KEEP_128 (128b RMW -> must preserve [255:128]!)
    //   lane2: UP_ZERO_UPPER (128b -> must zero [255:128]!)
    //   lane3: UP_RV_NANBOX (32b -> [63:32]=FFFF_FFFF, [255:64]=0!)
    h.zero_uv256();
    h.top.uv256_alloc_req_i = 0xF;
    h.top.uv256_alloc_arch_i = (4U << 0) | (4U << 5) | (4U << 10) | (4U << 15);
    h.top.uv256_alloc_is_vec_i = 0xF;
    h.top.uv256_alloc_upper_mode_i = (UP_KEEP_128 << 0) | (UP_KEEP_128 << 2) |
                                     (UP_ZERO_UPPER << 4) | (UP_RV_NANBOX << 6);
    h.eval_check_parity("uv256_alloc");
    uint8_t t0 = (h.top.uv256_alloc_new_ptag_o >> 0) & 0x7F;
    uint8_t t1 = (h.top.uv256_alloc_new_ptag_o >> 7) & 0x7F;
    uint8_t t2 = (h.top.uv256_alloc_new_ptag_o >> 14) & 0x7F;
    uint8_t t3 = (h.top.uv256_alloc_new_ptag_o >> 21) & 0x7F;
    h.tick("uv256_alloc_clk");

    // Internal RMW 32-bit on t0 (old=36)
    U256 d0{{0xDEAD000012345678ULL, 0xAAAAULL, 0xBBBBULL, 0xCCCCULL}};
    U256 exp0 = fmt256(d0, seed256, UP_KEEP_128, W_32);
    h.zero_uv256();
    h.top.uv256_wb0_valid_i = 1;
    h.top.uv256_wb0_tag_i = t0;
    h.top.uv256_wb0_old_tag_i = 36;
    set_w256(h.top.uv256_wb0_data_i, d0);
    h.top.uv256_wb0_upper_mode_i = UP_KEEP_128;
    h.top.uv256_wb0_width_i = W_32;
    h.top.uv256_wb0_old_data_valid_i = 0;
    h.tick("uv256_rmw0");

    // Back-to-back internal RMW 128-bit on t1 (old=t0) -> preserves [255:128]!
    U256 d1{{0x0F0E0D0C0B0A0908ULL, 0x0706050403020100ULL, 0ULL, 0ULL}};
    U256 exp1 = fmt256(d1, exp0, UP_KEEP_128, W_128);
    h.zero_uv256();
    h.top.uv256_wb1_valid_i = 1;
    h.top.uv256_wb1_tag_i = t1;
    h.top.uv256_wb1_old_tag_i = t0;
    set_w256(h.top.uv256_wb1_data_i, d1);
    h.top.uv256_wb1_upper_mode_i = UP_KEEP_128;
    h.top.uv256_wb1_width_i = W_128;
    h.top.uv256_wb1_old_data_valid_i = 0;
    h.tick("uv256_rmw1");

    // Let RMW1 drain while writing t2 (UP_ZERO_UPPER 128b) and t3 (UP_RV_NANBOX 32b)
    U256 d2{{0xAAAABBBBCCCCDDDDULL, 0x1111222233334444ULL, 0xFFFFFFFFFFFFFFFFULL, 0xFFFFFFFFFFFFFFFFULL}};
    U256 d3{{0xBBBBBBBB3F800000ULL, 0xEEEEEEEEEEEEEEEEULL, 0xCCCCCCCCCCCCCCCCULL, 0xDDDDDDDDDDDDDDDDULL}};
    U256 exp2 = fmt256(d2, U256{}, UP_ZERO_UPPER, W_128);
    U256 exp3 = fmt256(d3, U256{}, UP_RV_NANBOX, W_32);
    h.zero_uv256();
    h.tick("uv256_drain_rmw1");

    h.zero_uv256();
    h.top.uv256_wb0_valid_i = 1;
    h.top.uv256_wb0_tag_i = t2;
    set_w256(h.top.uv256_wb0_data_i, d2);
    h.top.uv256_wb0_upper_mode_i = UP_ZERO_UPPER;
    h.top.uv256_wb0_width_i = W_128;
    h.top.uv256_wb1_valid_i = 1;
    h.top.uv256_wb1_tag_i = t3;
    set_w256(h.top.uv256_wb1_data_i, d3);
    h.top.uv256_wb1_upper_mode_i = UP_RV_NANBOX;
    h.top.uv256_wb1_width_i = W_32;
    h.tick("uv256_wb_t2_t3");

    // Read back all 4 tags and verify bit-exact 256-bit data (and H0 == H1!)
    h.zero_uv256();
    h.top.uv256_rd0_valid_i = 1;
    h.top.uv256_rd0_tag_i = t0;
    h.top.uv256_rd1_valid_i = 1;
    h.top.uv256_rd1_tag_i = t1;
    h.tick("uv256_rd_t0_t1");
    CHECK(get_w256(h.top.uv256_rd0_rsp_data_o) == exp0, "UV256 UP_KEEP_128 32b preserves [255:32]");
    CHECK(get_w256(h.top.uv256_rd1_rsp_data_o) == exp1, "UV256 UP_KEEP_128 128b preserves [255:128]");

    h.zero_uv256();
    h.top.uv256_rd0_valid_i = 1;
    h.top.uv256_rd0_tag_i = t2;
    h.top.uv256_rd1_valid_i = 1;
    h.top.uv256_rd1_tag_i = t3;
    h.tick("uv256_rd_t2_t3");
    CHECK(get_w256(h.top.uv256_rd0_rsp_data_o) == exp2, "UV256 UP_ZERO_UPPER 128b zeroes [255:128]");
    CHECK(get_w256(h.top.uv256_rd1_rsp_data_o) == exp3, "UV256 UP_RV_NANBOX 32b exact");

    // 1,000-cycle randomized 256-bit storage/bypass/RMW lockstep soak
    h.reset();
    std::mt19937_64 rng(0x40A256DEADCAFEULL);
    std::array<U256, 96> g_mem{};
    bool rd0_v = false, rd1_v = false;
    U256 rd0_exp{}, rd1_exp{};
    bool rmw_busy = false;
    uint8_t rmw_tag = 0;
    U256 rmw_val{};

    for (int cyc = 0; cyc < 1000; ++cyc) {
        if (rd0_v) {
            CHECK(h.top.uv256_rd0_rsp_valid_o == 1, "UV256 soak rd0 valid");
            CHECK(get_w256(h.top.uv256_rd0_rsp_data_o) == rd0_exp, "UV256 soak rd0 golden match");
        }
        if (rd1_v) {
            CHECK(h.top.uv256_rd1_rsp_valid_o == 1, "UV256 soak rd1 valid");
            CHECK(get_w256(h.top.uv256_rd1_rsp_data_o) == rd1_exp, "UV256 soak rd1 golden match");
        }

        h.zero_uv256();
        uint8_t w0_t = static_cast<uint8_t>(rng() % 64);
        uint8_t w1_t = static_cast<uint8_t>(rng() % 64);
        if (w1_t == w0_t) w1_t = (w0_t + 1) % 64;
        uint8_t w0_ot = static_cast<uint8_t>(rng() % 64);
        uint8_t w1_ot = static_cast<uint8_t>(rng() % 64);
        U256 w0_d{{rng(), rng(), rng(), rng()}};
        U256 w1_d{{rng(), rng(), rng(), rng()}};
        uint8_t w0_um = static_cast<uint8_t>(rng() % 3);
        uint8_t w1_um = static_cast<uint8_t>(rng() % 3);
        uint8_t w0_wd = static_cast<uint8_t>(rng() % 4);
        uint8_t w1_wd = static_cast<uint8_t>(rng() % 4);
        bool w0_ext = (rng() % 2) != 0;
        bool w1_ext = (rng() % 2) != 0;

        bool en0 = (rng() % 3) != 0;
        bool en1 = (rng() % 3) != 0;
        if (en0) {
            h.top.uv256_wb0_valid_i = 1;
            h.top.uv256_wb0_tag_i = w0_t;
            h.top.uv256_wb0_old_tag_i = w0_ot;
            set_w256(h.top.uv256_wb0_data_i, w0_d);
            h.top.uv256_wb0_upper_mode_i = w0_um;
            h.top.uv256_wb0_width_i = w0_wd;
            h.top.uv256_wb0_old_data_valid_i = w0_ext ? 1 : 0;
            set_w256(h.top.uv256_wb0_old_data_i, g_mem[w0_ot]);
        }
        if (en1) {
            h.top.uv256_wb1_valid_i = 1;
            h.top.uv256_wb1_tag_i = w1_t;
            h.top.uv256_wb1_old_tag_i = w1_ot;
            set_w256(h.top.uv256_wb1_data_i, w1_d);
            h.top.uv256_wb1_upper_mode_i = w1_um;
            h.top.uv256_wb1_width_i = w1_wd;
            h.top.uv256_wb1_old_data_valid_i = w1_ext ? 1 : 0;
            set_w256(h.top.uv256_wb1_old_data_i, g_mem[w1_ot]);
        }
        uint8_t r0_t = static_cast<uint8_t>(rng() % 64);
        uint8_t r1_t = static_cast<uint8_t>(rng() % 64);
        h.top.uv256_rd0_valid_i = 1;
        h.top.uv256_rd0_tag_i = r0_t;
        h.top.uv256_rd1_valid_i = 1;
        h.top.uv256_rd1_tag_i = r1_t;
        h.eval_check_parity("uv256_soak_eval");

        std::array<U256, 96> eff = g_mem;
        if (rmw_busy) eff[rmw_tag] = rmw_val;
        bool n_rmw_busy = false;
        uint8_t n_rmw_tag = 0;
        U256 n_rmw_val{};
        if (en0 && h.top.uv256_wb0_ready_o) {
            if (w0_um == UP_KEEP_128 && w0_wd != W_FULL && !w0_ext) {
                n_rmw_busy = true;
                n_rmw_tag = w0_t;
                n_rmw_val = fmt256(w0_d, eff[w0_ot], UP_KEEP_128, w0_wd);
            } else {
                eff[w0_t] = fmt256(w0_d, g_mem[w0_ot], w0_um, w0_wd);
            }
        }
        if (en1 && h.top.uv256_wb1_ready_o) {
            if (w1_um == UP_KEEP_128 && w1_wd != W_FULL && !w1_ext) {
                n_rmw_busy = true;
                n_rmw_tag = w1_t;
                n_rmw_val = fmt256(w1_d, eff[w1_ot], UP_KEEP_128, w1_wd);
            } else {
                eff[w1_t] = fmt256(w1_d, g_mem[w1_ot], w1_um, w1_wd);
            }
        }
        rd0_v = h.top.uv256_rd0_ready_o;
        rd0_exp = eff[r0_t];
        rd1_v = h.top.uv256_rd1_ready_o;
        rd1_exp = eff[r1_t];
        g_mem = eff;
        rmw_busy = n_rmw_busy;
        rmw_tag = n_rmw_tag;
        rmw_val = n_rmw_val;
        h.tick("uv256_soak_clk");
    }

    std::printf("  [PASS] UVRF-256 (directed + 1000-cycle golden soak, H0==H1 parity checks=%llu)\n",
                static_cast<unsigned long long>(h.parity_checks_256));
}

// ============================================================================
// Suite 3: 48-RAT `mosaic_rename` (EXT_ARCH_REGS=16, DUAL_DST=1, PIPE_RENAME=1,
//          NUM_BR_CKPT=8, PRF=160 & PRF=192)
// ============================================================================
void test_rename_48rat(Harness& h) {
    h.reset();
    const uint32_t prf_entries = h.top.o_ren_entries;
    const uint32_t init_free   = prf_entries - 48;
    CHECK(h.top.ren_free_count_o == init_free, "R1 initial free_count == PRF - 48");

    // Check reset RAT identity: x0..x31 -> 0..31, e0..e15 -> 32..47
    for (int a = 0; a < 32; ++a) {
        CHECK(ren_get_map_tag(h.top.ren_dbg_spec_map_o, a) == a, "R1 reset x[a] spec == a");
        CHECK(ren_get_map_tag(h.top.ren_dbg_cmt_map_o, a) == a, "R1 reset x[a] cmt == a");
    }
    for (int e = 0; e < 16; ++e) {
        CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, e) == (32 + e), "R1 reset e[e] spec == 32+e");
        CHECK(ren_get_ext_tag(h.top.ren_dbg_cmt_map_ext_o, e) == (32 + e), "R1 reset e[e] cmt == 32+e");
    }

    // --- R1 + R2: x0 stays hardwired zero while e0 (32) is a real renamed register,
    //     plus 8-lane DUAL_DST_MODE=1 intra-group RAW/WAW across x, e0..e7, e8..e15 ---
    // Cycle T (S1):
    //   Macro 0 (lanes 0,1): dst0 = x0 (0), dst1 = e0 (32)
    //   Macro 1 (lanes 2,3): rs0 = x0 (0), rs1 = e0 (32), rs2 = e8 (40); dst0 = e7 (39), dst1 = e8 (40)
    //   Macro 2 (lanes 4,5): rs0 = e7 (39), rs1 = e8 (40), rs2 = e0 (32); dst0 = e0 (32 WAW!), dst1 = e15 (47)
    //   Macro 3 (lanes 6,7): rs0 = e0 (32), rs1 = e15 (47), rs2 = x5 (5); dst0 = x5 (5), dst1 = e3 (35)
    h.zero_ren();
    h.top.ren_alloc_req_i = 0xFF;
    uint64_t rd6 = 0;
    const uint8_t dsts[8] = {0, 32, 39, 40, 32, 47, 5, 35};
    for (int k = 0; k < 8; ++k) rd6 |= (static_cast<uint64_t>(dsts[k]) << (6 * k));
    h.top.ren_alloc_rd6_i = rd6;
    // Sources for even lanes 0 (s=0..2), 2 (s=6..8), 4 (s=12..14), 6 (s=18..20)
    set_bits(h.top.ren_rs_addr6_i, 6 * 6, 6, 0);   // M1 rs0 = x0
    set_bits(h.top.ren_rs_addr6_i, 7 * 6, 6, 32);  // M1 rs1 = e0 (bypass from lane 1!)
    set_bits(h.top.ren_rs_addr6_i, 8 * 6, 6, 40);  // M1 rs2 = e8 (old tag 40!)
    set_bits(h.top.ren_rs_addr6_i, 12 * 6, 6, 39); // M2 rs0 = e7 (bypass from lane 2!)
    set_bits(h.top.ren_rs_addr6_i, 13 * 6, 6, 40); // M2 rs1 = e8 (bypass from lane 3!)
    set_bits(h.top.ren_rs_addr6_i, 14 * 6, 6, 32); // M2 rs2 = e0 (bypass from lane 1!)
    set_bits(h.top.ren_rs_addr6_i, 18 * 6, 6, 32); // M3 rs0 = e0 (bypass from lane 4 WAW!)
    set_bits(h.top.ren_rs_addr6_i, 19 * 6, 6, 47); // M3 rs1 = e15 (bypass from lane 5!)
    set_bits(h.top.ren_rs_addr6_i, 20 * 6, 6, 5);  // M3 rs2 = x5 (old tag 5!)
    h.tick("ren48_r2_s1");

    // Cycle T+1 (S2): Inspect S2 outputs & take branch checkpoint 2 at lane 3 (after M1: e0, e7, e8)!
    h.zero_ren();
    h.top.ren_br_ckpt_take_i = (1U << 3);
    h.top.ren_br_ckpt_id_i   = (2U << (3 * 3));
    h.eval_check_parity("ren48_r2_s2");

    CHECK(h.top.ren_alloc_accepted_o == 0xFF, "R2 all 8 dual-dst lanes accepted in S2");
    CHECK(h.top.ren_alloc_is_x0_o == 0x01, "R1 ONLY lane0 (x0) is_x0; lane1 (e0) is NOT x0!");
    CHECK(h.top.ren_alloc_new_valid_o == 0xFE, "R1 lanes 1..7 get physical tags");

    uint8_t t_lane[8], g_lane[8];
    for (int k = 0; k < 8; ++k) {
        t_lane[k] = static_cast<uint8_t>((h.top.ren_alloc_new_tag_o >> (8 * k)) & 0xFF);
        g_lane[k] = static_cast<uint8_t>((h.top.ren_alloc_new_gen_o >> (8 * k)) & 0xFF);
    }
    CHECK(((h.top.ren_alloc_new_valid_o >> 0) & 1) == 0, "R1 x0 has alloc_new_valid == 0");
    CHECK(t_lane[1] >= 48 && t_lane[1] < prf_entries, "R1 e0 gets real free physical tag >= 48");
    // Verify intra-group RAW/WAW bypass across all 48 regs!
    CHECK(((h.top.ren_rs_is_x0_o >> 6) & 1) == 1, "R2 M1 rs0 (x0) is_x0");
    CHECK(((h.top.ren_rs_is_x0_o >> 7) & 1) == 0, "R2 M1 rs1 (e0) NOT is_x0");
    CHECK(((h.top.ren_rs_bypass_o >> 7) & 1) == 1 && get_bits(h.top.ren_rs_tag_o, 7 * 8, 8) == t_lane[1],
          "R2 M1 rs1 bypasses e0 from lane 1");
    CHECK(((h.top.ren_rs_bypass_o >> 8) & 1) == 0 && get_bits(h.top.ren_rs_tag_o, 8 * 8, 8) == 40,
          "R2 M1 rs2 reads old e8 tag 40");
    CHECK(((h.top.ren_rs_bypass_o >> 12) & 1) == 1 && get_bits(h.top.ren_rs_tag_o, 12 * 8, 8) == t_lane[2],
          "R2 M2 rs0 bypasses e7 from lane 2");
    CHECK(((h.top.ren_rs_bypass_o >> 13) & 1) == 1 && get_bits(h.top.ren_rs_tag_o, 13 * 8, 8) == t_lane[3],
          "R2 M2 rs1 bypasses e8 from lane 3");
    CHECK(((h.top.ren_rs_bypass_o >> 14) & 1) == 1 && get_bits(h.top.ren_rs_tag_o, 14 * 8, 8) == t_lane[1],
          "R2 M2 rs2 bypasses first e0 from lane 1");
    CHECK(((h.top.ren_rs_bypass_o >> 18) & 1) == 1 && get_bits(h.top.ren_rs_tag_o, 18 * 8, 8) == t_lane[4],
          "R2 M3 rs0 bypasses younger WAW e0 from lane 4");
    CHECK(((h.top.ren_rs_bypass_o >> 19) & 1) == 1 && get_bits(h.top.ren_rs_tag_o, 19 * 8, 8) == t_lane[5],
          "R2 M3 rs1 bypasses e15 from lane 5");
    CHECK(((h.top.ren_rs_bypass_o >> 20) & 1) == 0 && get_bits(h.top.ren_rs_tag_o, 20 * 8, 8) == 5,
          "R2 M3 rs2 reads old x5 tag 5");
    h.tick("ren48_r2_s2_clk");

    CHECK(h.top.ren_free_count_o == (init_free - 7), "R2 free_count == PRF - 48 - 7");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 0) == t_lane[4], "R2 spec e0 == lane 4 WAW winner");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 7) == t_lane[2], "R2 spec e7 == lane 2");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 8) == t_lane[3], "R2 spec e8 == lane 3");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 15) == t_lane[5], "R2 spec e15 == lane 5");
    CHECK(ren_get_map_tag(h.top.ren_dbg_spec_map_o, 5) == t_lane[6], "R2 spec x5 == lane 6");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 3) == t_lane[7], "R2 spec e3 == lane 7");

    // --- R3: Branch Checkpoint 2 Restore (reclaims lanes 4..7, preserves lanes 0..3!) ---
    h.zero_ren();
    h.top.ren_br_rec_valid_i = 1;
    h.top.ren_br_rec_id_i = 2;
    h.tick("ren48_r3_restore_ckpt2");

    CHECK(h.top.ren_free_count_o == (init_free - 3), "R3 ckpt2 restore reclaims 4 tags (lanes 4..7) -> init-3");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 0) == t_lane[1], "R3 e0 restored to lane 1!");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 7) == t_lane[2], "R3 e7 preserved at lane 2!");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 8) == t_lane[3], "R3 e8 preserved at lane 3!");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 15) == 47, "R3 e15 restored to 47!");
    CHECK(ren_get_map_tag(h.top.ren_dbg_spec_map_o, 5) == 5, "R3 x5 restored to 5!");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 3) == 35, "R3 e3 restored to 35!");

    // --- R4: Persistent e0..e7 Commit Telemetry (`commit_ext_persist_*`) ---
    // Commit lanes 0..3 (x0, e0, e7, e8) + test FP f4 on lane 4:
    //   ONLY e0 (lane 1, idx=0) and e7 (lane 2, idx=7) MUST assert commit_ext_persist_v_o!
    //   x0 (lane 0), e8 (lane 3, scratch!), and f4 (lane 4, FP!) MUST keep commit_ext_persist_v_o == 0!
    h.zero_ren();
    h.top.ren_commit_valid_i = 0b00011111;
    uint64_t crd6 = (0ULL << 0) | (32ULL << 6) | (39ULL << 12) | (40ULL << 18) | (4ULL << 24);
    h.top.ren_commit_rd6_i = crd6;
    h.top.ren_commit_is_fp_i = 0b00010000;
    h.top.ren_commit_tag_i = (static_cast<uint64_t>(t_lane[0]) << 0) |
                             (static_cast<uint64_t>(t_lane[1]) << 8) |
                             (static_cast<uint64_t>(t_lane[2]) << 16) |
                             (static_cast<uint64_t>(t_lane[3]) << 24) |
                             (4ULL << 32);
    h.top.ren_commit_gen_i = (static_cast<uint64_t>(g_lane[0]) << 0) |
                             (static_cast<uint64_t>(g_lane[1]) << 8) |
                             (static_cast<uint64_t>(g_lane[2]) << 16) |
                             (static_cast<uint64_t>(g_lane[3]) << 24);
    h.eval_check_parity("ren48_r4_commit");
    CHECK(h.top.ren_commit_x0_dropped_o == 0b00000001, "R4 x0 dropped, e0 NOT dropped");
    CHECK(h.top.ren_commit_accepted_o == 0b00011110, "R4 e0, e7, e8, f4 accepted");
    CHECK(h.top.ren_commit_ext_persist_v_o == 0b00000110,
          "R4 ONLY e0 (lane 1) & e7 (lane 2) assert commit_ext_persist_v_o (NOT x0, e8, f4!)");
    CHECK(((h.top.ren_commit_ext_persist_idx_o >> 3) & 7) == 0, "R4 lane1 persist idx == 0 (e0)");
    CHECK(((h.top.ren_commit_ext_persist_idx_o >> 6) & 7) == 7, "R4 lane2 persist idx == 7 (e7)");
    CHECK(((h.top.ren_commit_ext_persist_tag_o >> 8) & 0xFF) == t_lane[1], "R4 lane1 persist tag == t_lane[1]");
    CHECK(((h.top.ren_commit_ext_persist_tag_o >> 16) & 0xFF) == t_lane[2], "R4 lane2 persist tag == t_lane[2]");
    h.tick("ren48_r4_commit_c1");
    // C2 pipeline cycle frees old committed tags 32, 39, 40 back to free pool!
    h.zero_ren();
    h.tick("ren48_r4_commit_c2");
    CHECK(h.top.ren_free_count_o == init_free, "R4 after C2 release free_count == PRF - 48");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_cmt_map_ext_o, 0) == t_lane[1], "R4 cmt e0 updated");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_cmt_map_ext_o, 7) == t_lane[2], "R4 cmt e7 updated");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_cmt_map_ext_o, 8) == t_lane[3], "R4 cmt e8 updated");

    // --- R5: Move-Elimination & Zero-Idiom across e0..e15 + Full Flush ---
    // Lane 0: zero-idiom e12 (44) -> tag 0; Lane 2: mv e4 (36) <- e7 (39) -> aliases t_lane[2]!
    // Lane 4: normal alloc e14 (46)
    h.zero_ren();
    h.top.ren_alloc_req_i = 0b00011111; // dense prefix lanes 0..4 (lanes 1,3 dummy x0)
    h.top.ren_alloc_rd6_i = (44ULL << 0) | (0ULL << 6) | (36ULL << 12) | (0ULL << 18) | (46ULL << 24);
    h.top.ren_alloc_zero_i = 0b00000001;
    h.top.ren_alloc_mv_en_i = 0b00000100;
    h.top.ren_alloc_mv_src6_i = (39ULL << 12); // mv e4 <- e7 (39)
    h.tick("ren48_r5_elim_s1");
    h.zero_ren();
    h.eval_check_parity("ren48_r5_elim_s2");
    CHECK(h.top.ren_alloc_accepted_o == 0b00011111, "R5 elim group accepted");
    CHECK(h.top.ren_alloc_new_valid_o == 0b00010000, "R5 zero-idiom e12 & mv e4 consume 0 tags; only e14 allocates");
    h.tick("ren48_r5_elim_s2_clk");
    CHECK(h.top.ren_free_count_o == (init_free - 1), "R5 only lane4 (e14) consumed a physical tag");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 12) == 0, "R5 spec e12 == 0");
    CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, 4) == t_lane[2], "R5 spec e4 == t_lane[2]");

    // Full flush restores spec_map == cmt_map across ALL 48 integer arch regs & restores free_count!
    h.zero_ren();
    h.top.ren_flush_restore_i = 1;
    h.tick("ren48_r5_flush");
    CHECK(h.top.ren_free_count_o == init_free, "R5 full flush restores free_count == PRF - 48");
    for (int a = 0; a < 32; ++a) {
        CHECK(ren_get_map_tag(h.top.ren_dbg_spec_map_o, a) ==
                  ren_get_map_tag(h.top.ren_dbg_cmt_map_o, a),
              "R5 post-flush spec[x] == cmt[x]");
    }
    for (int e = 0; e < 16; ++e) {
        CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, e) ==
                  ren_get_ext_tag(h.top.ren_dbg_cmt_map_ext_o, e),
              "R5 post-flush spec[e] == cmt[e]");
    }

    // --- R6: 500-Cycle Randomized 48-RAT Golden Stress Soak ---
    h.reset();
    std::mt19937_64 rng(0x48A48F00ULL ^ prf_entries);
    std::array<uint8_t, 48> g_spec{}, g_cmt{};
    for (int i = 0; i < 48; ++i) {
        g_spec[i] = i;
        g_cmt[i] = i;
    }
    struct RenOp {
        uint8_t rd6;
        uint8_t tag;
        uint8_t gen;
    };
    std::deque<RenOp> rob;
    std::array<bool, 8> ckpt_v{};
    std::array<std::array<uint8_t, 48>, 8> ckpt_spec{};
    std::array<size_t, 8> ckpt_rob_sz{};

    for (int iter = 0; iter < 500; ++iter) {
        int action = static_cast<int>(rng() % 100);
        if (action < 8 && !rob.empty()) {
            // Full flush
            h.zero_ren();
            h.top.ren_flush_restore_i = 1;
            h.tick("ren48_r6_flush");
            h.zero_ren();
            h.tick("ren48_r6_flush_settle");
            rob.clear();
            g_spec = g_cmt;
            ckpt_v.fill(false);
            CHECK(h.top.ren_free_count_o == init_free, "R6 post-flush free_count == PRF - 48");
        } else if (action < 22) {
            // Restore random active checkpoint
            int cid = -1;
            for (int c = 0; c < 8; ++c) {
                if (ckpt_v[c]) { cid = c; break; }
            }
            if (cid >= 0) {
                h.zero_ren();
                h.top.ren_br_rec_valid_i = 1;
                h.top.ren_br_rec_id_i = cid;
                h.tick("ren48_r6_restore");
                rob.resize(ckpt_rob_sz[cid]);
                g_spec = ckpt_spec[cid];
                // Invalidate this and any younger checkpoints
                for (int c = 0; c < 8; ++c) {
                    if (ckpt_v[c] && ckpt_rob_sz[c] >= ckpt_rob_sz[cid]) ckpt_v[c] = false;
                }
            }
        } else if (action < 62 && h.top.ren_free_count_o >= 16 && rob.size() < 48) {
            // Allocate 2..8 lanes in S1 -> S2 (with optional checkpoint save in S2)
            int n_lanes = 2 * (1 + static_cast<int>(rng() % 4)); // 2, 4, 6, or 8
            h.zero_ren();
            h.top.ren_alloc_req_i = static_cast<uint8_t>((1U << n_lanes) - 1U);
            uint64_t rds = 0;
            std::array<uint8_t, 8> rdv{};
            for (int k = 0; k < n_lanes; ++k) {
                rdv[k] = static_cast<uint8_t>(rng() % 48);
                rds |= (static_cast<uint64_t>(rdv[k]) << (6 * k));
            }
            h.top.ren_alloc_rd6_i = rds;
            h.tick("ren48_r6_s1");

            // Check S2 & optionally save a free checkpoint slot on last lane
            int save_cid = -1;
            if ((rng() % 4) == 0) {
                for (int c = 0; c < 8; ++c) {
                    if (!ckpt_v[c]) { save_cid = c; break; }
                }
            }
            h.zero_ren();
            if (save_cid >= 0) {
                h.top.ren_br_ckpt_take_i = (1U << (n_lanes - 1));
                h.top.ren_br_ckpt_id_i   = (static_cast<uint32_t>(save_cid) << (3 * (n_lanes - 1)));
            }
            h.eval_check_parity("ren48_r6_s2");
            CHECK(h.top.ren_alloc_accepted_o == ((1U << n_lanes) - 1U), "R6 alloc accepted");
            for (int k = 0; k < n_lanes; ++k) {
                uint8_t nt = static_cast<uint8_t>((h.top.ren_alloc_new_tag_o >> (8 * k)) & 0xFF);
                uint8_t ng = static_cast<uint8_t>((h.top.ren_alloc_new_gen_o >> (8 * k)) & 0xFF);
                if (rdv[k] == 0) {
                    CHECK(((h.top.ren_alloc_is_x0_o >> k) & 1) == 1 &&
                              ((h.top.ren_alloc_new_valid_o >> k) & 1) == 0,
                          "R6 x0 invariant");
                } else {
                    CHECK(((h.top.ren_alloc_is_x0_o >> k) & 1) == 0 && nt >= 1 && nt < prf_entries,
                          "R6 non-x0 (incl e0..e15) gets real tag");
                    g_spec[rdv[k]] = nt;
                    rob.push_back(RenOp{rdv[k], nt, ng});
                }
            }
            if (save_cid >= 0) {
                ckpt_v[save_cid] = true;
                ckpt_spec[save_cid] = g_spec;
                ckpt_rob_sz[save_cid] = rob.size();
            }
            h.tick("ren48_r6_s2_clk");
        } else if (!rob.empty()) {
            // Commit up to 4 oldest ROB entries that are older than ALL active checkpoints!
            size_t min_ckpt_sz = rob.size();
            for (int c = 0; c < 8; ++c) {
                if (ckpt_v[c] && ckpt_rob_sz[c] < min_ckpt_sz) min_ckpt_sz = ckpt_rob_sz[c];
            }
            int n_cmt = static_cast<int>(std::min<size_t>(min_ckpt_sz, 4));
            if (n_cmt > 0) {
                h.zero_ren();
                uint8_t cv = 0;
                uint64_t crd = 0, ctag = 0, cgen = 0;
                uint8_t exp_pv = 0;
                for (int k = 0; k < n_cmt; ++k) {
                    auto op = rob[k];
                    cv   |= (1U << k);
                    crd  |= (static_cast<uint64_t>(op.rd6) << (6 * k));
                    ctag |= (static_cast<uint64_t>(op.tag) << (8 * k));
                    cgen |= (static_cast<uint64_t>(op.gen) << (8 * k));
                    if (op.rd6 >= 32 && op.rd6 <= 39) exp_pv |= (1U << k);
                }
                h.top.ren_commit_valid_i = cv;
                h.top.ren_commit_rd6_i = crd;
                h.top.ren_commit_tag_i = ctag;
                h.top.ren_commit_gen_i = cgen;
                h.eval_check_parity("ren48_r6_cmt");
                CHECK(h.top.ren_commit_ext_persist_v_o == exp_pv, "R6 exact e0..e7 persist telemetry");
                for (int k = 0; k < n_cmt; ++k) {
                    auto op = rob.front();
                    rob.pop_front();
                    if (op.rd6 >= 32 && op.rd6 <= 39) {
                        CHECK(((h.top.ren_commit_ext_persist_idx_o >> (3 * k)) & 7) == (op.rd6 - 32),
                              "R6 persist idx exact");
                        CHECK(((h.top.ren_commit_ext_persist_tag_o >> (8 * k)) & 0xFF) == op.tag,
                              "R6 persist tag exact");
                    }
                    g_cmt[op.rd6] = op.tag;
                }
                for (int c = 0; c < 8; ++c) {
                    if (ckpt_v[c]) ckpt_rob_sz[c] -= static_cast<size_t>(n_cmt);
                }
                h.tick("ren48_r6_cmt_c1");
                // Allow C2 release to complete
                h.zero_ren();
                h.tick("ren48_r6_cmt_c2");
            }
        }

        // Verify ALL 48 speculative & committed RAT entries match golden model every iteration!
        for (int a = 0; a < 32; ++a) {
            CHECK(ren_get_map_tag(h.top.ren_dbg_spec_map_o, a) == g_spec[a], "R6 spec[x] golden");
            CHECK(ren_get_map_tag(h.top.ren_dbg_cmt_map_o, a) == g_cmt[a], "R6 cmt[x] golden");
        }
        for (int e = 0; e < 16; ++e) {
            CHECK(ren_get_ext_tag(h.top.ren_dbg_spec_map_ext_o, e) == g_spec[32 + e], "R6 spec[e] golden");
            CHECK(ren_get_ext_tag(h.top.ren_dbg_cmt_map_ext_o, e) == g_cmt[32 + e], "R6 cmt[e] golden");
        }
    }

    // Final flush & exact free-list conservation check
    h.zero_ren();
    h.top.ren_flush_restore_i = 1;
    h.tick("ren48_r6_final_flush");
    h.zero_ren();
    h.tick("ren48_r6_final_settle");
    CHECK(h.top.ren_free_count_o == init_free, "R6 final free_count == PRF - 48 (zero tag leak!)");

    std::printf("  [PASS] 48-RAT mosaic_rename (PRF=%u, DUAL_DST=1, PIPE_RENAME=1, NUM_BR_CKPT=8, R1..R6 500-iter soak)\n",
                prf_entries);
}

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Harness h;
    h.reset();
    std::printf("=== W4 v4.0 Wave 1A UVRF & 48-RAT Verilator Verification (PRF=%u) ===\n",
                h.top.o_ren_entries);
    test_uvrf_128(h);
    test_uvrf_256(h);
    test_rename_48rat(h);
    std::printf("=== ALL PASS (total_cycles=%llu, H0==H1_128=%llu, H0==H1_256=%llu, PRF=%u) ===\n",
                static_cast<unsigned long long>(h.cycles),
                static_cast<unsigned long long>(h.parity_checks_128),
                static_cast<unsigned long long>(h.parity_checks_256),
                h.top.o_ren_entries);
    return 0;
}
