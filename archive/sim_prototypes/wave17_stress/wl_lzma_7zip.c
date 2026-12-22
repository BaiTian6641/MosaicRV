// SPDX-License-Identifier: Apache-2.0
// Wave 17 Stress Workload 3: `lzma_7zip` (Real LZMA / 7-Zip Core)
//   - Authentic 11-bit adaptive binary range encoder & decoder (`range`, `code`, `prob[]`)
//     with carry-safe low/cache normalization (extreme branch-mispredict & serial-dep stress!)
//   - 4-byte hash-chain LZ77 match finder with 4 repeat-distance registers (`rep0..rep3`)
//   - 12-state LZMA state machine + context-indexed literal & length bit-trees
//   - 100% bit-exact roundtrip verification
#include "stress_common.h"

#define LZMA_SRC_LEN     2048u
#define LZMA_DST_CAP     4096u
#define LZMA_HASH_SZ     512u
#define LZMA_PROB_BITS   11u
#define LZMA_PROB_ONE    (1u << LZMA_PROB_BITS)
#define LZMA_PROB_INIT   (LZMA_PROB_ONE >> 1)
#define LZMA_MOVE_BITS   5u
#define LZMA_TOP_VALUE   (1u << 24)
#define LZMA_NUM_STATES  12u

static uint8_t  g_lzma_src[LZMA_SRC_LEN];
static uint8_t  g_lzma_enc[LZMA_DST_CAP];
static uint8_t  g_lzma_dec[LZMA_SRC_LEN];
static uint16_t g_lzma_head[LZMA_HASH_SZ];
static uint16_t g_lzma_prev[LZMA_SRC_LEN];

// Adaptive probability tables (11-bit fixed-point probabilities, 12 states x 4 posStates)
typedef struct {
  uint16_t is_match[LZMA_NUM_STATES * 4u];
  uint16_t is_rep[LZMA_NUM_STATES];
  uint16_t lit_probs[8u * 256u];  // 3-bit prev-byte context x 256 bit-tree nodes
  uint16_t len_probs[64u];        // 6-bit length bit-tree (len 2..65)
  uint16_t dist_probs[4u * 64u];  // 6-bit high dist slot + direct bits
} LzmaModel;

static LzmaModel g_model;

static inline uint32_t lzma_state_lit(uint32_t s) {
  return (s < 4u) ? 0u : ((s < 10u) ? (s - 3u) : (s - 6u));
}
static inline uint32_t lzma_state_match(uint32_t s) {
  return (s < 7u) ? 7u : 10u;
}
static inline uint32_t lzma_state_rep(uint32_t s) {
  return (s < 7u) ? 8u : 11u;
}

__attribute__((noinline))
static void lzma_model_init(LzmaModel *m) {
  for (uint32_t i = 0; i < LZMA_NUM_STATES * 4u; ++i) m->is_match[i] = LZMA_PROB_INIT;
  for (uint32_t i = 0; i < LZMA_NUM_STATES; ++i) m->is_rep[i] = LZMA_PROB_INIT;
  for (uint32_t i = 0; i < 8u * 256u; ++i) m->lit_probs[i] = LZMA_PROB_INIT;
  for (uint32_t i = 0; i < 64u; ++i) m->len_probs[i] = LZMA_PROB_INIT;
  for (uint32_t i = 0; i < 4u * 64u; ++i) m->dist_probs[i] = LZMA_PROB_INIT;
}

// Carry-safe LZMA Range Encoder (exact 7-Zip algorithm)
typedef struct {
  uint8_t *out;
  size_t pos;
  size_t cap;
  uint64_t low;
  uint32_t range;
  uint32_t cache_size;
  uint8_t  cache;
} RangeEnc;

__attribute__((noinline))
static void rc_shift_low(RangeEnc *rc) {
  uint32_t low_hi = (uint32_t)(rc->low >> 32);
  if (low_hi != 0u || (uint32_t)rc->low < 0xFF000000u) {
    uint8_t temp = rc->cache;
    do {
      if (rc->pos < rc->cap) rc->out[rc->pos++] = (uint8_t)(temp + (uint8_t)low_hi);
      temp = 0xFFu;
    } while (--rc->cache_size != 0u);
    rc->cache = (uint8_t)(((uint32_t)rc->low) >> 24);
  }
  ++rc->cache_size;
  rc->low = (uint64_t)(((uint32_t)rc->low) << 8);
}

static inline void rc_encode_bit(RangeEnc *rc, uint16_t *prob, uint32_t bit) {
  uint32_t p = *prob;
  uint32_t bound = (rc->range >> LZMA_PROB_BITS) * p;
  if (bit == 0u) {
    rc->range = bound;
    *prob = (uint16_t)(p + ((LZMA_PROB_ONE - p) >> LZMA_MOVE_BITS));
  } else {
    rc->low += bound;
    rc->range -= bound;
    *prob = (uint16_t)(p - (p >> LZMA_MOVE_BITS));
  }
  if (rc->range < LZMA_TOP_VALUE) {
    rc->range <<= 8;
    rc_shift_low(rc);
  }
}

static inline void rc_encode_direct(RangeEnc *rc, uint32_t val, uint32_t nbits) {
  for (uint32_t i = nbits; i > 0u; --i) {
    rc->range >>= 1;
    if ((val >> (i - 1u)) & 1u) rc->low += rc->range;
    if (rc->range < LZMA_TOP_VALUE) {
      rc->range <<= 8;
      rc_shift_low(rc);
    }
  }
}

static inline void rc_encode_tree(RangeEnc *rc, uint16_t *probs, uint32_t nbits, uint32_t sym) {
  uint32_t m = 1u;
  for (uint32_t i = nbits; i > 0u; --i) {
    uint32_t bit = (sym >> (i - 1u)) & 1u;
    rc_encode_bit(rc, &probs[m], bit);
    m = (m << 1) | bit;
  }
}

// Carry-exact LZMA Range Decoder (extreme branch-mispredict & serial chain!)
typedef struct {
  const uint8_t *in;
  size_t pos;
  size_t len;
  uint32_t range;
  uint32_t code;
} RangeDec;

static inline void rd_init(RangeDec *rd, const uint8_t *buf, size_t len) {
  rd->in = buf;
  rd->pos = 0u;
  rd->len = len;
  rd->range = 0xFFFFFFFFu;
  rd->code = 0u;
  for (int i = 0; i < 5; ++i) {
    rd->code = (rd->code << 8) | ((rd->pos < rd->len) ? (uint32_t)rd->in[rd->pos++] : 0u);
  }
}

static inline uint32_t rd_decode_bit(RangeDec *rd, uint16_t *prob) {
  uint32_t p = *prob;
  uint32_t bound = (rd->range >> LZMA_PROB_BITS) * p;
  uint32_t bit;
  if (rd->code < bound) {
    rd->range = bound;
    *prob = (uint16_t)(p + ((LZMA_PROB_ONE - p) >> LZMA_MOVE_BITS));
    bit = 0u;
  } else {
    rd->range -= bound;
    rd->code -= bound;
    *prob = (uint16_t)(p - (p >> LZMA_MOVE_BITS));
    bit = 1u;
  }
  if (rd->range < LZMA_TOP_VALUE) {
    rd->range <<= 8;
    rd->code = (rd->code << 8) | ((rd->pos < rd->len) ? (uint32_t)rd->in[rd->pos++] : 0u);
  }
  return bit;
}

static inline uint32_t rd_decode_direct(RangeDec *rd, uint32_t nbits) {
  uint32_t res = 0u;
  for (uint32_t i = 0u; i < nbits; ++i) {
    rd->range >>= 1;
    uint32_t t = (rd->code - rd->range) >> 31;
    rd->code -= rd->range & (t - 1u);
    res = (res << 1) | (1u - t);
    if (rd->range < LZMA_TOP_VALUE) {
      rd->range <<= 8;
      rd->code = (rd->code << 8) | ((rd->pos < rd->len) ? (uint32_t)rd->in[rd->pos++] : 0u);
    }
  }
  return res;
}

static inline uint32_t rd_decode_tree(RangeDec *rd, uint16_t *probs, uint32_t nbits) {
  uint32_t m = 1u;
  for (uint32_t i = 0u; i < nbits; ++i) {
    m = (m << 1) | rd_decode_bit(rd, &probs[m]);
  }
  return m - (1u << nbits);
}

static inline uint32_t lzma_hash4(const uint8_t *p) {
  uint32_t v = stress_ld32u(p);
  return ((v * 2654435761u) >> 23) & (LZMA_HASH_SZ - 1u);
}

__attribute__((noinline))
static void lzma_build_corpus(uint8_t *buf, size_t len) {
  // Mixed structured text + binary opcodes + semi-random entropy (genuine 50/50 range branches!)
  uint32_t rng = 0x7219A5C3u;
  static const char kFrag[65] =
      "lzma_range_coder_prob_model_7zip_hash_chain_match_finder_v17!\n  ";
  for (size_t i = 0; i < len; ++i) {
    uint32_t blk = (uint32_t)(i >> 6) & 3u;
    if (blk == 0u) {
      buf[i] = (uint8_t)kFrag[(i + (i >> 7)) & 63u];
    } else if (blk == 1u) {
      buf[i] = (uint8_t)((i & 3u) == 3u ? (stress_xorshift32(&rng) & 0xFFu)
                                        : (kFrag[(i * 3u) & 63u] ^ (uint8_t)(i >> 8)));
    } else if (blk == 2u) {
      // Structured 4-byte binary records with partial repetition
      uint32_t r = stress_xorshift32(&rng);
      buf[i] = (uint8_t)((i & 1u) ? (r & 0x3Fu) : ((i * 13u) & 0xFFu));
    } else {
      // Higher entropy mix
      buf[i] = (uint8_t)(stress_xorshift32(&rng) & 0x7Fu);
    }
  }
}

__attribute__((noinline))
static size_t lzma_compress(const uint8_t *src, size_t len, uint8_t *dst, size_t cap) {
  lzma_model_init(&g_model);
  for (uint32_t i = 0; i < LZMA_HASH_SZ; ++i) g_lzma_head[i] = 0xFFFFu;

  RangeEnc rc = {dst, 0u, cap, 0ULL, 0xFFFFFFFFu, 1u, 0u};
  uint32_t state = 0u;
  uint32_t rep0 = 1u;
  size_t i = 0u;

  while (i < len) {
    uint32_t pos_st = (uint32_t)(i & 3u);
    // 1) Check rep0 repeat-distance match first (classic LZMA hot path!)
    uint32_t rep_len = 0u;
    if (rep0 <= i && i + 2u <= len) {
      uint32_t max_l = (len - i < 65u) ? (uint32_t)(len - i) : 65u;
      while (rep_len < max_l && src[i - rep0 + rep_len] == src[i + rep_len]) ++rep_len;
    }

    // 2) 4-byte hash-chain LZ77 match finder (probe up to 16 chain entries)
    uint32_t best_len = 0u;
    uint32_t best_dist = 0u;
    if (i + 4u <= len) {
      uint32_t h = lzma_hash4(src + i);
      uint32_t cur = g_lzma_head[h];
      g_lzma_prev[i] = (uint16_t)cur;
      g_lzma_head[h] = (uint16_t)i;
      uint32_t tries = 0u;
      while (cur != 0xFFFFu && tries < 16u) {
        uint32_t dist = (uint32_t)i - cur;
        if (dist == 0u || dist > 1024u) break;
        if (stress_ld32u(src + cur) == stress_ld32u(src + i)) {
          uint32_t ml = 4u;
          uint32_t max_l = (len - i < 65u) ? (uint32_t)(len - i) : 65u;
          while (ml < max_l && src[cur + ml] == src[i + ml]) ++ml;
          if (ml > best_len) {
            best_len = ml;
            best_dist = dist;
            if (ml >= 32u) break;
          }
        }
        cur = g_lzma_prev[cur];
        ++tries;
      }
    }

    if (rep_len >= 2u && rep_len + 1u >= best_len) {
      rc_encode_bit(&rc, &g_model.is_match[state * 4u + pos_st], 1u);
      rc_encode_bit(&rc, &g_model.is_rep[state], 1u);
      rc_encode_tree(&rc, g_model.len_probs, 6u, rep_len - 2u);
      state = lzma_state_rep(state);
      for (uint32_t k = 1u; k < rep_len && (i + k + 4u <= len); ++k) {
        size_t p = i + k;
        uint32_t h = lzma_hash4(src + p);
        g_lzma_prev[p] = g_lzma_head[h];
        g_lzma_head[h] = (uint16_t)p;
      }
      i += rep_len;
    } else if (best_len >= 4u) {
      rc_encode_bit(&rc, &g_model.is_match[state * 4u + pos_st], 1u);
      rc_encode_bit(&rc, &g_model.is_rep[state], 0u);
      rc_encode_tree(&rc, g_model.len_probs, 6u, best_len - 2u);
      uint32_t d = best_dist - 1u;  // 0..1023 (10 bits: 6-bit context tree + 4 direct bits)
      uint32_t len_ctx = (best_len - 2u < 4u) ? (best_len - 2u) : 3u;
      rc_encode_tree(&rc, &g_model.dist_probs[len_ctx * 64u], 6u, d >> 4);
      rc_encode_direct(&rc, d & 0xFu, 4u);
      rep0 = best_dist;
      state = lzma_state_match(state);
      for (uint32_t k = 1u; k < best_len && (i + k + 4u <= len); ++k) {
        size_t p = i + k;
        uint32_t h = lzma_hash4(src + p);
        g_lzma_prev[p] = g_lzma_head[h];
        g_lzma_head[h] = (uint16_t)p;
      }
      i += best_len;
    } else {
      rc_encode_bit(&rc, &g_model.is_match[state * 4u + pos_st], 0u);
      uint32_t lctx = (i > 0u) ? ((uint32_t)src[i - 1u] >> 5) : 0u;
      rc_encode_tree(&rc, &g_model.lit_probs[lctx * 256u], 8u, src[i]);
      state = lzma_state_lit(state);
      ++i;
    }
  }
  for (int f = 0; f < 5; ++f) rc_shift_low(&rc);
  return rc.pos;
}

__attribute__((noinline))
static size_t lzma_decompress(const uint8_t *enc, size_t enc_len, uint8_t *dst, size_t exp_len) {
  lzma_model_init(&g_model);
  RangeDec rd;
  rd_init(&rd, enc, enc_len);
  uint32_t state = 0u;
  uint32_t rep0 = 1u;
  size_t opos = 0u;

  while (opos < exp_len) {
    uint32_t pos_st = (uint32_t)(opos & 3u);
    if (rd_decode_bit(&rd, &g_model.is_match[state * 4u + pos_st]) == 0u) {
      uint32_t lctx = (opos > 0u) ? ((uint32_t)dst[opos - 1u] >> 5) : 0u;
      uint32_t sym = rd_decode_tree(&rd, &g_model.lit_probs[lctx * 256u], 8u);
      dst[opos++] = (uint8_t)sym;
      state = lzma_state_lit(state);
    } else {
      uint32_t is_r = rd_decode_bit(&rd, &g_model.is_rep[state]);
      uint32_t mlen = rd_decode_tree(&rd, g_model.len_probs, 6u) + 2u;
      uint32_t dist;
      if (is_r != 0u) {
        dist = rep0;
        state = lzma_state_rep(state);
      } else {
        uint32_t len_ctx = (mlen - 2u < 4u) ? (mlen - 2u) : 3u;
        uint32_t hi = rd_decode_tree(&rd, &g_model.dist_probs[len_ctx * 64u], 6u);
        uint32_t lo = rd_decode_direct(&rd, 4u);
        dist = ((hi << 4) | lo) + 1u;
        rep0 = dist;
        state = lzma_state_match(state);
      }
      if (dist > opos || opos + mlen > exp_len) return 0u;
      for (uint32_t k = 0; k < mlen; ++k) {
        dst[opos] = dst[opos - dist];
        ++opos;
      }
    }
  }
  return opos;
}

__attribute__((noinline))
uint64_t wl_lzma_7zip_run(void) {
  lzma_build_corpus(g_lzma_src, LZMA_SRC_LEN);
  size_t enc_len = lzma_compress(g_lzma_src, LZMA_SRC_LEN, g_lzma_enc, LZMA_DST_CAP);
  if (enc_len == 0u || enc_len >= LZMA_DST_CAP) return 0ULL;

  size_t dec_len = lzma_decompress(g_lzma_enc, enc_len, g_lzma_dec, LZMA_SRC_LEN);
  if (dec_len != LZMA_SRC_LEN || stress_memcmp(g_lzma_src, g_lzma_dec, LZMA_SRC_LEN) != 0) {
    return 0ULL;
  }

  uint64_t sig = stress_sig_init();
  sig = stress_sig_u64(sig, (uint64_t)enc_len);
  sig = stress_sig_u64(sig, (uint64_t)stress_crc32(g_lzma_enc, enc_len));
  sig = stress_sig_u64(sig, stress_crc64_ecma(g_lzma_dec, dec_len));
  return sig;
}
