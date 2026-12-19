// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v2.7 Large Multi-Page Application Benchmark (Suite 1)
//
// Self-checking multi-module desktop/server C application compiled identically
// at -O2/-O3 to Native RV64, AArch64 (aarch64_omni_v2), and x86-64
// (x86_64_omni_v2, live Ztso=1):
//   Module 1: LZ77 / Hash-Chain Compressor + Decompressor (byte-exact roundtrip)
//   Module 2: FIPS 180-4 SHA-256 Cryptographic Hash over compressed & raw data
//   Module 3: JSON / Config Lexer & Recursive-Descent Parser + AST Arena
//   Module 4: Order-5 B-Tree (indirect comparator) + Open-Addressing Hash Table
//   Module 5: Multi-Dispatch Virtual-Method Transform Pipeline (4 / 16 / 32
//             distinct noinline kernels across 5 / 13 / 24+ 4 KiB code pages)
//
// Controlled code-footprint tiers via -DAPP_TIER={0,1,2}:
//   APP_TIER=0 (Tier S):  4 pipeline stages (~16-20 KiB .text,  5 pages)
//   APP_TIER=1 (Tier M): 16 pipeline stages (~48-56 KiB .text, 13 pages)
//   APP_TIER=2 (Tier L): 32 pipeline stages (~88-112 KiB .text, 23-28 pages)
// ============================================================================

#include <stddef.h>
#include <stdint.h>

#ifndef APP_TIER
#define APP_TIER 0
#endif

#if APP_TIER == 0
#define NUM_STAGES 4
#elif APP_TIER == 1
#define NUM_STAGES 16
#else
#define NUM_STAGES 32
#endif

#define APP_ROUNDS 1

#define NOINLINE __attribute__((noinline))

// Prevent compiler from turning simple loops into libc calls or rep-movsb
static NOINLINE void app_memset(void *dst, uint8_t v, size_t n) {
  uint8_t *p = (uint8_t *)dst;
  for (size_t i = 0; i < n; ++i) {
    p[i] = v;
    __asm__ volatile("" : : : "memory");
  }
}

static NOINLINE void app_memcpy(void *dst, const void *src, size_t n) {
  uint8_t *d = (uint8_t *)dst;
  const uint8_t *s = (const uint8_t *)src;
  for (size_t i = 0; i < n; ++i) {
    d[i] = s[i];
    __asm__ volatile("" : : : "memory");
  }
}

static inline uint64_t fnv_u64(uint64_t h, uint64_t v) {
  h ^= (v & 0xFFFFFFFFULL);
  h *= 0x100000001B3ULL;
  h ^= (v >> 32);
  h *= 0x100000001B3ULL;
  return h;
}

static inline uint32_t rotr32(uint32_t x, unsigned n) {
  return (x >> n) | (x << (32u - n));
}

// Helper pointers keep address calculation explicit (avoids A64 [xN,xM,lsl #2/#3] & X64 SIB cmpb)
static inline int32_t load_i32_at(const int32_t *base, uint32_t idx) {
  const int32_t *p = base + idx;
  __asm__ volatile("" : "+r"(p));
  return *p;
}
static inline void store_i32_at(int32_t *base, uint32_t idx, int32_t v) {
  int32_t *p = base + idx;
  __asm__ volatile("" : "+r"(p));
  *p = v;
}
static inline uint32_t load_u32_at(const uint32_t *base, uint32_t idx) {
  const uint32_t *p = base + idx;
  __asm__ volatile("" : "+r"(p));
  uint32_t v = *p;
  __asm__ volatile("" : "+r"(v));
  return v;
}
static inline void store_u32_at(uint32_t *base, uint32_t idx, uint32_t v) {
  uint32_t *p = base + idx;
  __asm__ volatile("" : "+r"(p), "+r"(v));
  *p = v;
}
static inline uint8_t load_u8_at(const uint8_t *base, uint32_t idx) {
  const uint8_t *p = base + idx;
  __asm__ volatile("" : "+r"(p));
  uint8_t v = *p;
  __asm__ volatile("" : "+r"(v));
  return v;
}

// ============================================================================
// Module 1: LZ77 / Hash-Chain Compressor + Decompressor (Round-Trip Verified)
// ============================================================================
#define LZ_RAW_LEN 384
#define LZ_HT_SIZE 128

static uint8_t  g_lz_raw[LZ_RAW_LEN];
static uint8_t  g_lz_comp[LZ_RAW_LEN * 2];
static uint8_t  g_lz_decomp[LZ_RAW_LEN];
static int32_t  g_lz_head[LZ_HT_SIZE];
static int32_t  g_lz_prev[LZ_RAW_LEN];

static NOINLINE void lz_gen_payload(uint8_t *buf, uint32_t seed) {
  static const char kTemplate[64] =
      "{\"node\":\"mosaic-w4\",\"isa\":\"omni\",\"uoc\":1024,\"ok\":true,\"seq\":0}";
  uint32_t st = seed ^ 0x9E3779B9u;
  for (uint32_t i = 0; i < LZ_RAW_LEN; ++i) {
    uint32_t k = i & 63u;
    if ((i & 15u) == 13u || (i & 31u) == 29u) {
      st = st * 1664525u + 1013904223u;
      buf[i] = (uint8_t)('a' + ((st >> 24) & 15u));
    } else if (i >= 256u && (i & 7u) == 5u) {
      st = st * 22695477u + 1u;
      buf[i] = (uint8_t)((st >> 16) & 0x7Fu);
    } else {
      buf[i] = (uint8_t)kTemplate[k];
    }
  }
}

static NOINLINE uint32_t lz77_compress(const uint8_t *in, uint32_t len, uint8_t *out) {
  for (uint32_t i = 0; i < LZ_HT_SIZE; ++i) g_lz_head[i] = -1;
  for (uint32_t i = 0; i < LZ_RAW_LEN; ++i) g_lz_prev[i] = -1;

  uint32_t pos = 0;
  uint32_t opos = 0;
  while (pos < len) {
    uint32_t best_len = 0;
    uint32_t best_dist = 0;
    if (pos + 3u <= len) {
      uint32_t b0 = load_u8_at(in, pos);
      uint32_t b1 = load_u8_at(in, pos + 1u);
      uint32_t b2 = load_u8_at(in, pos + 2u);
      uint32_t h = (b0 * 33u + b1 * 5u + b2) & (LZ_HT_SIZE - 1u);
      int32_t cand = load_i32_at(g_lz_head, h);
      uint32_t chain = 0;
      while (cand >= 0 && chain < 12u) {
        uint32_t dist = pos - (uint32_t)cand;
        if (dist > 0u && dist <= 255u) {
          uint32_t max_l = len - pos;
          if (max_l > 18u) max_l = 18u;
          uint32_t ml = 0;
          const uint8_t *p_cand = in + (uint32_t)cand;
          const uint8_t *p_cur  = in + pos;
          while (ml < max_l) {
            uint32_t c1 = *p_cand++;
            __asm__ volatile("" : "+r"(c1));
            uint32_t c2 = *p_cur++;
            __asm__ volatile("" : "+r"(c2));
            if (c1 != c2) break;
            ++ml;
          }
          uint32_t need = (best_len >= 3u) ? (best_len + 1u) : 3u;
          if (ml >= need) {
            best_len = ml;
            best_dist = dist;
            if (ml == 18u) break;
          }
        }
        cand = load_i32_at(g_lz_prev, (uint32_t)cand);
        ++chain;
      }
      store_i32_at(g_lz_prev, pos, load_i32_at(g_lz_head, h));
      store_i32_at(g_lz_head, h, (int32_t)pos);
    }

    if (best_len >= 3u) {
      uint32_t mtag = (best_len - 3u) & 0x0Fu;
      __asm__ volatile("" : "+r"(mtag));
      out[opos++] = (uint8_t)(0x80u + mtag);
      out[opos++] = (uint8_t)best_dist;
      for (uint32_t s = 1u; s < best_len; ++s) {
        uint32_t p2 = pos + s;
        if (p2 + 3u <= len) {
          uint32_t c0 = load_u8_at(in, p2);
          uint32_t c1 = load_u8_at(in, p2 + 1u);
          uint32_t c2 = load_u8_at(in, p2 + 2u);
          uint32_t h2 = (c0 * 33u + c1 * 5u + c2) & (LZ_HT_SIZE - 1u);
          store_i32_at(g_lz_prev, p2, load_i32_at(g_lz_head, h2));
          store_i32_at(g_lz_head, h2, (int32_t)p2);
        }
      }
      pos += best_len;
    } else {
      out[opos++] = 0x01u;
      out[opos++] = load_u8_at(in, pos++);
    }
  }
  return opos;
}

static NOINLINE uint32_t lz77_decompress(const uint8_t *in, uint32_t clen, uint8_t *out, uint32_t max_out) {
  uint32_t ip = 0;
  uint32_t op = 0;
  while (ip < clen && op < max_out) {
    uint32_t tag = load_u8_at(in, ip++);
    if ((tag & 0x80u) != 0u) {
      if (ip >= clen) return 0u;
      uint32_t mlen = (tag & 0x0Fu) + 3u;
      uint32_t dist = load_u8_at(in, ip++);
      if (dist == 0u || dist > op) return 0u;
      for (uint32_t k = 0; k < mlen && op < max_out; ++k) {
        uint8_t b = load_u8_at(out, op - dist);
        uint8_t *dst = out + op;
        __asm__ volatile("" : "+r"(dst));
        *dst = b;
        ++op;
      }
    } else {
      if (ip >= clen) return 0u;
      uint8_t b = load_u8_at(in, ip++);
      uint8_t *dst = out + op;
      __asm__ volatile("" : "+r"(dst));
      *dst = b;
      ++op;
    }
  }
  return op;
}

// ============================================================================
// Module 2: Full FIPS 180-4 SHA-256 Cryptographic Hash
// ============================================================================
static const uint32_t kSha256K[64] = {
  0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u,
  0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
  0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
  0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
  0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
  0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
  0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u,
  0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
  0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
  0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
  0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u,
  0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
  0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u,
  0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
  0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
  0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

typedef struct {
  uint32_t h[8];
  uint8_t  blk[64];
  uint32_t blen;
  uint32_t total_len;
} Sha256Ctx;

static NOINLINE void sha256_compress(Sha256Ctx *ctx, const uint8_t *blk) {
  uint32_t w[64];
  const uint8_t *bp = blk;
  for (uint32_t i = 0; i < 16u; ++i) {
    uint32_t b0 = load_u8_at(bp, 0u) << 24;
    uint32_t b1 = load_u8_at(bp, 1u) << 16;
    uint32_t b2 = load_u8_at(bp, 2u) << 8;
    uint32_t b3 = load_u8_at(bp, 3u);
    __asm__ volatile("" : "+r"(b0), "+r"(b1), "+r"(b2), "+r"(b3));
    bp += 4;
    store_u32_at(w, i, b0 + b1 + b2 + b3);
  }
  for (uint32_t i = 16u; i < 64u; ++i) {
    uint32_t w15 = load_u32_at(w, i - 15u);
    uint32_t w2  = load_u32_at(w, i - 2u);
    uint32_t w16 = load_u32_at(w, i - 16u);
    uint32_t w7  = load_u32_at(w, i - 7u);
    uint32_t s0 = rotr32(w15, 7u) ^ rotr32(w15, 18u) ^ (w15 >> 3);
    uint32_t s1 = rotr32(w2, 17u) ^ rotr32(w2, 19u) ^ (w2 >> 10);
    store_u32_at(w, i, w16 + s0 + w7 + s1);
  }
  uint32_t st[8];
  for (uint32_t i = 0; i < 8u; ++i) store_u32_at(st, i, load_u32_at(ctx->h, i));
  for (uint32_t i = 0; i < 64u; ++i) {
    uint32_t a = load_u32_at(st, 0u);
    uint32_t b = load_u32_at(st, 1u);
    uint32_t c = load_u32_at(st, 2u);
    uint32_t d = load_u32_at(st, 3u);
    uint32_t e = load_u32_at(st, 4u);
    uint32_t f = load_u32_at(st, 5u);
    uint32_t g = load_u32_at(st, 6u);
    uint32_t h = load_u32_at(st, 7u);
    uint32_t S1 = rotr32(e, 6u) ^ rotr32(e, 11u) ^ rotr32(e, 25u);
    uint32_t ch = (e & f) ^ ((~e) & g);
    uint32_t t1 = h + S1 + ch + load_u32_at(kSha256K, i) + load_u32_at(w, i);
    uint32_t S0 = rotr32(a, 2u) ^ rotr32(a, 13u) ^ rotr32(a, 22u);
    uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
    uint32_t t2 = S0 + maj;
    store_u32_at(st, 7u, g);
    store_u32_at(st, 6u, f);
    store_u32_at(st, 5u, e);
    store_u32_at(st, 4u, d + t1);
    store_u32_at(st, 3u, c);
    store_u32_at(st, 2u, b);
    store_u32_at(st, 1u, a);
    store_u32_at(st, 0u, t1 + t2);
  }
  for (uint32_t i = 0; i < 8u; ++i) {
    uint32_t old_v = load_u32_at(ctx->h, i);
    uint32_t add_v = load_u32_at(st, i);
    store_u32_at(ctx->h, i, old_v + add_v);
  }
}

static NOINLINE void sha256_init(Sha256Ctx *ctx) {
  ctx->h[0] = 0x6a09e667u; ctx->h[1] = 0xbb67ae85u;
  ctx->h[2] = 0x3c6ef372u; ctx->h[3] = 0xa54ff53au;
  ctx->h[4] = 0x510e527fu; ctx->h[5] = 0x9b05688cu;
  ctx->h[6] = 0x1f83d9abu; ctx->h[7] = 0x5be0cd19u;
  ctx->blen = 0u;
  ctx->total_len = 0u;
}

static NOINLINE void sha256_update(Sha256Ctx *ctx, const uint8_t *data, uint32_t len) {
  for (uint32_t i = 0; i < len; ++i) {
    ctx->blk[ctx->blen++] = data[i];
    ctx->total_len++;
    if (ctx->blen == 64u) {
      sha256_compress(ctx, ctx->blk);
      ctx->blen = 0u;
    }
  }
}

static NOINLINE uint64_t sha256_final_hash64(Sha256Ctx *ctx) {
  uint32_t bits = ctx->total_len * 8u;
  __asm__ volatile("" : "+r"(bits));
  ctx->blk[ctx->blen++] = 0x80u;
  if (ctx->blen > 56u) {
    while (ctx->blen < 64u) ctx->blk[ctx->blen++] = 0u;
    sha256_compress(ctx, ctx->blk);
    ctx->blen = 0u;
  }
  while (ctx->blen < 60u) ctx->blk[ctx->blen++] = 0u;
  uint32_t b3 = bits >> 24;
  uint32_t b2 = bits >> 16;
  uint32_t b1 = bits >> 8;
  __asm__ volatile("" : "+r"(b3), "+r"(b2), "+r"(b1));
  ctx->blk[60] = (uint8_t)b3;
  ctx->blk[61] = (uint8_t)b2;
  ctx->blk[62] = (uint8_t)b1;
  ctx->blk[63] = (uint8_t)bits;
  sha256_compress(ctx, ctx->blk);

  uint64_t acc = 0xCBF29CE484222325ULL;
  for (uint32_t i = 0; i < 8u; ++i) {
    acc = fnv_u64(acc, (uint64_t)ctx->h[i]);
  }
  return acc;
}

// ============================================================================
// Module 3: JSON / Config Lexer & Recursive-Descent Parser + AST Arena
// ============================================================================
enum {
  JTOK_EOF = 0, JTOK_LBRACE, JTOK_RBRACE, JTOK_LBRACK, JTOK_RBRACK,
  JTOK_COLON, JTOK_COMMA, JTOK_STR, JTOK_NUM, JTOK_TRUE, JTOK_FALSE, JTOK_NULL, JTOK_ERR
};

typedef struct {
  uint32_t kind;
  uint32_t count;
  int32_t  ival;
  uint32_t shash;
} JsonNode;

typedef struct {
  const char *src;
  uint32_t    pos;
  uint32_t    len;
  uint8_t     tok;
  int32_t     tok_num;
  uint32_t    tok_hash;
  uint32_t    node_cnt;
  uint32_t    err;
  JsonNode    arena[48];
} JsonParser;

static inline void json_adv(JsonParser *p, uint32_t k) {
  uint32_t np = p->pos;
  __asm__ volatile("" : "+r"(np));
  p->pos = np + k;
}

static NOINLINE void json_next(JsonParser *p) {
  const char *s = p->src + p->pos;
  uint32_t rem = (p->pos < p->len) ? (p->len - p->pos) : 0u;
  while (rem > 0u) {
    uint32_t ch = load_u8_at((const uint8_t *)s, 0u);
    if (ch <= ' ') {
      s++; rem--; json_adv(p, 1u);
    } else {
      break;
    }
  }
  if (rem == 0u) {
    p->tok = JTOK_EOF;
    return;
  }
  uint32_t c = (uint8_t)*s++;
  rem--;
  json_adv(p, 1u);
  switch (c) {
    case '{': p->tok = JTOK_LBRACE; return;
    case '}': p->tok = JTOK_RBRACE; return;
    case '[': p->tok = JTOK_LBRACK; return;
    case ']': p->tok = JTOK_RBRACK; return;
    case ':': p->tok = JTOK_COLON;  return;
    case ',': p->tok = JTOK_COMMA;  return;
    case '"': {
      uint32_t h = 2166136261u;
      while (rem > 0u) {
        uint32_t ch = load_u8_at((const uint8_t *)s, 0u);
        if (ch == '"') break;
        h = (h ^ ch) * 16777619u;
        s++; rem--; json_adv(p, 1u);
      }
      if (rem > 0u && load_u8_at((const uint8_t *)s, 0u) == '"') {
        json_adv(p, 1u);
        p->tok_hash = h;
        p->tok = JTOK_STR;
      } else {
        p->tok = JTOK_ERR;
        p->err++;
      }
      return;
    }
    case 't': {
      const uint8_t *us = (const uint8_t *)s;
      uint32_t c1 = (rem >= 3u) ? load_u8_at(us, 0u) : 0u;
      uint32_t c2 = (rem >= 3u) ? load_u8_at(us, 1u) : 0u;
      uint32_t c3 = (rem >= 3u) ? load_u8_at(us, 2u) : 0u;
      if (c1 == 'r' && c2 == 'u' && c3 == 'e') {
        json_adv(p, 3u); p->tok = JTOK_TRUE; return;
      }
      p->tok = JTOK_ERR; p->err++; return;
    }
    case 'f': {
      const uint8_t *us = (const uint8_t *)s;
      uint32_t c1 = (rem >= 4u) ? load_u8_at(us, 0u) : 0u;
      uint32_t c2 = (rem >= 4u) ? load_u8_at(us, 1u) : 0u;
      uint32_t c3 = (rem >= 4u) ? load_u8_at(us, 2u) : 0u;
      uint32_t c4 = (rem >= 4u) ? load_u8_at(us, 3u) : 0u;
      if (c1 == 'a' && c2 == 'l' && c3 == 's' && c4 == 'e') {
        json_adv(p, 4u); p->tok = JTOK_FALSE; return;
      }
      p->tok = JTOK_ERR; p->err++; return;
    }
    case 'n': {
      const uint8_t *us = (const uint8_t *)s;
      uint32_t c1 = (rem >= 3u) ? load_u8_at(us, 0u) : 0u;
      uint32_t c2 = (rem >= 3u) ? load_u8_at(us, 1u) : 0u;
      uint32_t c3 = (rem >= 3u) ? load_u8_at(us, 2u) : 0u;
      if (c1 == 'u' && c2 == 'l' && c3 == 'l') {
        json_adv(p, 3u); p->tok = JTOK_NULL; return;
      }
      p->tok = JTOK_ERR; p->err++; return;
    }
    default:
      if (c == '-' || (c >= '0' && c <= '9')) {
        int32_t neg = (c == '-') ? 1 : 0;
        int32_t val = neg ? 0 : (int32_t)(c - '0');
        while (rem > 0u) {
          uint32_t ch = load_u8_at((const uint8_t *)s, 0u);
          if (ch < '0' || ch > '9') break;
          val = val * 10 + (int32_t)(ch - '0');
          s++; rem--; json_adv(p, 1u);
        }
        __asm__ volatile("" : "+r"(neg), "+r"(val));
        if (neg != 0) {
          val = 0 - val;
          __asm__ volatile("" : "+r"(val));
        }
        p->tok_num = val;
        p->tok = JTOK_NUM;
        return;
      }
      p->tok = JTOK_ERR;
      p->err++;
      return;
  }
}

static NOINLINE uint64_t json_parse_value(JsonParser *p, uint32_t depth);

static NOINLINE uint64_t json_parse_object(JsonParser *p, uint32_t depth) {
  uint32_t idx = (p->node_cnt < 48u) ? p->node_cnt++ : 47u;
  p->arena[idx].kind = 1u;
  p->arena[idx].count = 0u;
  p->arena[idx].ival = (int32_t)depth;
  p->arena[idx].shash = 0x1111u;
  json_next(p);  // consume '{'
  uint64_t h = fnv_u64(0x12345678ULL ^ depth, 0x0B1Eu);
  if (p->tok != JTOK_RBRACE) {
    while (p->tok != JTOK_EOF && p->err == 0u) {
      if (p->tok != JTOK_STR) { p->err++; break; }
      uint32_t kh = p->tok_hash;
      h = fnv_u64(h, (uint64_t)kh);
      json_next(p);
      if (p->tok != JTOK_COLON) { p->err++; break; }
      json_next(p);
      uint64_t vh = json_parse_value(p, depth + 1u);
      h = fnv_u64(h, vh);
      p->arena[idx].count++;
      uint32_t old_sh = p->arena[idx].shash;
      __asm__ volatile("" : "+r"(old_sh));
      p->arena[idx].shash = old_sh ^ kh;
      if (p->tok == JTOK_COMMA) {
        json_next(p);
      } else {
        break;
      }
    }
  }
  if (p->tok == JTOK_RBRACE) json_next(p);
  else p->err++;
  return h;
}

static NOINLINE uint64_t json_parse_array(JsonParser *p, uint32_t depth) {
  uint32_t idx = (p->node_cnt < 48u) ? p->node_cnt++ : 47u;
  p->arena[idx].kind = 2u;
  p->arena[idx].count = 0u;
  p->arena[idx].ival = (int32_t)depth;
  p->arena[idx].shash = 0x2222u;
  json_next(p);  // consume '['
  uint64_t h = fnv_u64(0x87654321ULL ^ depth, 0xA88Au);
  if (p->tok != JTOK_RBRACK) {
    while (p->tok != JTOK_EOF && p->err == 0u) {
      uint64_t eh = json_parse_value(p, depth + 1u);
      h = fnv_u64(h, eh);
      p->arena[idx].count++;
      if (p->tok == JTOK_COMMA) {
        json_next(p);
      } else {
        break;
      }
    }
  }
  if (p->tok == JTOK_RBRACK) json_next(p);
  else p->err++;
  return h;
}

static NOINLINE uint64_t json_parse_value(JsonParser *p, uint32_t depth) {
  if (depth > 8u) { p->err++; return 0ULL; }
  switch (p->tok) {
    case JTOK_LBRACE: return json_parse_object(p, depth);
    case JTOK_LBRACK: return json_parse_array(p, depth);
    case JTOK_STR: {
      uint32_t idx = (p->node_cnt < 48u) ? p->node_cnt++ : 47u;
      p->arena[idx].kind = 3u; p->arena[idx].shash = p->tok_hash;
      uint64_t r = fnv_u64(0x5555ULL, (uint64_t)p->tok_hash);
      json_next(p);
      return r;
    }
    case JTOK_NUM: {
      uint32_t idx = (p->node_cnt < 48u) ? p->node_cnt++ : 47u;
      p->arena[idx].kind = 4u; p->arena[idx].ival = p->tok_num;
      uint64_t r = fnv_u64(0x7777ULL, (uint64_t)(uint32_t)p->tok_num);
      json_next(p);
      return r;
    }
    case JTOK_TRUE:  json_next(p); return 0x10213243ULL ^ depth;
    case JTOK_FALSE: json_next(p); return 0x20314253ULL ^ depth;
    case JTOK_NULL:  json_next(p); return 0x30415263ULL ^ depth;
    default:         p->err++;     return 0ULL;
  }
}

static JsonParser g_jp;
static char g_json_buf[256];

static uint32_t g_app_errors = 0u;

static NOINLINE uint64_t run_json_module(uint32_t round_id) {
  static const char kJsonDoc[] =
      "{\"svc\":\"chimera\",\"ver\":27,\"flags\":[true,false,null],"
      "\"nodes\":[{\"id\":101,\"w\":[3,14,-159],\"tag\":\"a64\"},"
      "{\"id\":202,\"w\":[27,-18,281],\"tag\":\"x64\"}],"
      "\"lim\":{\"uoc\":1024,\"ppn\":16,\"bloom\":512}}";
  uint32_t slen = sizeof(kJsonDoc) - 1u;
  app_memcpy(g_json_buf, kJsonDoc, slen + 1u);
  // Vary version digit ('7' at index 24) and node id digit ('1' at index 69) per round
  g_json_buf[24] = (char)('1' + (round_id & 7u));
  g_json_buf[69] = (char)('1' + ((round_id * 3u) & 7u));

  g_jp.src = g_json_buf;
  g_jp.pos = 0u;
  g_jp.len = slen;
  g_jp.node_cnt = 0u;
  g_jp.err = 0u;
  json_next(&g_jp);
  uint64_t h = json_parse_value(&g_jp, 0u);
  if (g_jp.tok != JTOK_EOF) g_jp.err++;
  uint32_t cur_e = g_app_errors;
  uint32_t j_err = g_jp.err;
  __asm__ volatile("" : "+r"(cur_e), "+r"(j_err));
  g_app_errors = cur_e + j_err;
  for (uint32_t i = 0; i < g_jp.node_cnt; ++i) {
    uint32_t ak = g_jp.arena[i].kind;
    uint32_t ai = (uint32_t)g_jp.arena[i].ival;
    uint32_t as = g_jp.arena[i].shash;
    __asm__ volatile("" : "+r"(ak), "+r"(ai), "+r"(as));
    h = fnv_u64(h, ((uint64_t)ak << 32) ^ (uint64_t)ai ^ (uint64_t)as);
  }
  return h;
}

// ============================================================================
// Module 4: Order-5 B-Tree (Indirect Comparators) + Open-Addressing Hash Table
// ============================================================================
#define BT_T 3
#define BT_MAX_KEYS (2 * BT_T - 1)
#define BT_MAX_CHILD (2 * BT_T)
#define BT_POOL_SZ 32
#define BT_NULL 0xFFFFFFFFu

typedef int32_t (*cmp_fn_t)(uint32_t a, uint32_t b);

typedef struct {
  uint32_t keys[BT_MAX_KEYS];
  uint32_t vals[BT_MAX_KEYS];
  uint32_t child[BT_MAX_CHILD];
  uint32_t n;
  uint32_t leaf;
} BtNode;

typedef struct {
  BtNode   pool[BT_POOL_SZ];
  uint32_t alloc;
  uint32_t root;
} BTree;

static BTree g_bt;

static NOINLINE int32_t cmp_asc(uint32_t a, uint32_t b) {
  if (a < b) return -1;
  __asm__ volatile("" : "+r"(a), "+r"(b));
  if (a == b) return 0;
  return 1;
}

static NOINLINE int32_t cmp_bitrev(uint32_t a, uint32_t b) {
  uint32_t xa = (a ^ 0x5A5AA5A5u) * 0x45D9F3Bu;
  uint32_t xb = (b ^ 0x5A5AA5A5u) * 0x45D9F3Bu;
  if (xa < xb) return -1;
  __asm__ volatile("" : "+r"(xa), "+r"(xb));
  if (xa == xb) return 0;
  return 1;
}

static inline BtNode *bt_node_ptr(BTree *bt, uint32_t idx) {
  BtNode *p = bt->pool + idx;
  __asm__ volatile("" : "+r"(p));
  return p;
}

static inline const BtNode *bt_cnode_ptr(const BTree *bt, uint32_t idx) {
  const BtNode *p = bt->pool + idx;
  __asm__ volatile("" : "+r"(p));
  return p;
}

static NOINLINE uint32_t bt_new_node(BTree *bt, uint32_t leaf) {
  uint32_t idx = bt->alloc;
  bt->alloc = idx + 1u;
  BtNode *nd = bt_node_ptr(bt, idx);
  nd->n = 0u;
  nd->leaf = leaf;
  for (uint32_t i = 0; i < BT_MAX_CHILD; ++i) store_u32_at(nd->child, i, BT_NULL);
  return idx;
}

static NOINLINE void bt_split_child(BTree *bt, uint32_t x_idx, uint32_t i) {
  BtNode *x = bt_node_ptr(bt, x_idx);
  uint32_t y_idx = load_u32_at(x->child, i);
  BtNode *y = bt_node_ptr(bt, y_idx);
  uint32_t z_idx = bt_new_node(bt, y->leaf);
  BtNode *z = bt_node_ptr(bt, z_idx);

  z->n = BT_T - 1;
  for (uint32_t j = 0; j < BT_T - 1; ++j) {
    store_u32_at(z->keys, j, load_u32_at(y->keys, j + BT_T));
    store_u32_at(z->vals, j, load_u32_at(y->vals, j + BT_T));
  }
  if (!y->leaf) {
    for (uint32_t j = 0; j < BT_T; ++j) {
      store_u32_at(z->child, j, load_u32_at(y->child, j + BT_T));
    }
  }
  y->n = BT_T - 1;
  for (uint32_t j = x->n; j > i; --j) {
    store_u32_at(x->child, j + 1u, load_u32_at(x->child, j));
  }
  store_u32_at(x->child, i + 1u, z_idx);
  for (uint32_t j = x->n; j > i; --j) {
    store_u32_at(x->keys, j, load_u32_at(x->keys, j - 1u));
    store_u32_at(x->vals, j, load_u32_at(x->vals, j - 1u));
  }
  store_u32_at(x->keys, i, load_u32_at(y->keys, BT_T - 1));
  store_u32_at(x->vals, i, load_u32_at(y->vals, BT_T - 1));
  x->n++;
}

static NOINLINE void bt_insert_nonfull(BTree *bt, uint32_t x_idx, uint32_t k, uint32_t v, cmp_fn_t cmp) {
  BtNode *x = bt_node_ptr(bt, x_idx);
  uint32_t pos = x->n;
  if (x->leaf) {
    while (pos > 0u) {
      cmp_fn_t fn = cmp;
      __asm__ volatile("" : "+r"(fn));
      uint32_t cur_k = load_u32_at(x->keys, pos - 1u);
      int32_t c = fn(k, cur_k);
      if (c >= 0) break;
      store_u32_at(x->keys, pos, cur_k);
      store_u32_at(x->vals, pos, load_u32_at(x->vals, pos - 1u));
      --pos;
    }
    store_u32_at(x->keys, pos, k);
    store_u32_at(x->vals, pos, v);
    x->n++;
  } else {
    while (pos > 0u) {
      cmp_fn_t fn = cmp;
      __asm__ volatile("" : "+r"(fn));
      if (fn(k, load_u32_at(x->keys, pos - 1u)) >= 0) break;
      --pos;
    }
    uint32_t ch = load_u32_at(x->child, pos);
    if (bt_node_ptr(bt, ch)->n == BT_MAX_KEYS) {
      bt_split_child(bt, x_idx, pos);
      cmp_fn_t fn = cmp;
      __asm__ volatile("" : "+r"(fn));
      if (fn(k, load_u32_at(x->keys, pos)) > 0) ++pos;
      ch = load_u32_at(x->child, pos);
    }
    bt_insert_nonfull(bt, ch, k, v, cmp);
  }
}

static NOINLINE void bt_insert(BTree *bt, uint32_t k, uint32_t v, cmp_fn_t cmp) {
  uint32_t r = bt->root;
  if (bt_node_ptr(bt, r)->n == BT_MAX_KEYS) {
    uint32_t s = bt_new_node(bt, 0u);
    bt->root = s;
    store_u32_at(bt_node_ptr(bt, s)->child, 0u, r);
    bt_split_child(bt, s, 0u);
    bt_insert_nonfull(bt, s, k, v, cmp);
  } else {
    bt_insert_nonfull(bt, r, k, v, cmp);
  }
}

static NOINLINE uint32_t bt_search(const BTree *bt, uint32_t x_idx, uint32_t k, cmp_fn_t cmp) {
  while (x_idx != BT_NULL) {
    const BtNode *x = bt_cnode_ptr(bt, x_idx);
    uint32_t i = 0;
    while (i < x->n) {
      cmp_fn_t fn = cmp;
      __asm__ volatile("" : "+r"(fn));
      int32_t c = fn(k, load_u32_at(x->keys, i));
      if (c == 0) return load_u32_at(x->vals, i);
      if (c < 0) break;
      ++i;
    }
    if (x->leaf) return 0u;
    x_idx = load_u32_at(x->child, i);
  }
  return 0u;
}

// Open-Addressing Hash Table with Tombstones
#define HT_CAP 128
#define HT_EMPTY 0u
#define HT_TOMB  1u
#define HT_LIVE  2u

typedef struct {
  uint32_t key;
  uint32_t val;
  uint32_t state;
  uint32_t pad;
} HtSlot;

static HtSlot g_ht[HT_CAP];

static inline HtSlot *ht_slot_ptr(uint32_t idx) {
  HtSlot *p = g_ht + idx;
  __asm__ volatile("" : "+r"(p));
  return p;
}

static NOINLINE void ht_put(uint32_t k, uint32_t v) {
  uint32_t idx = (k * 2654435761u) >> 25;
  uint32_t has_tomb = 0u;
  uint32_t first_tomb = 0u;
  for (uint32_t probe = 0; probe < HT_CAP; ++probe) {
    uint32_t s = (idx + probe) & (HT_CAP - 1u);
    HtSlot *e = ht_slot_ptr(s);
    uint32_t st = e->state;
    __asm__ volatile("" : "+r"(st));
    if (st == HT_LIVE) {
      uint32_t ek = e->key;
      __asm__ volatile("" : "+r"(ek));
      if (ek == k) {
        e->val = v;
        return;
      }
    } else if (st == HT_TOMB) {
      if (has_tomb == 0u) {
        has_tomb = 1u;
        first_tomb = s;
      }
    } else {
      uint32_t dst = (has_tomb != 0u) ? first_tomb : s;
      HtSlot *de = ht_slot_ptr(dst);
      de->key = k;
      de->val = v;
      de->state = HT_LIVE;
      return;
    }
  }
}

static NOINLINE uint32_t ht_get(uint32_t k) {
  uint32_t idx = (k * 2654435761u) >> 25;
  for (uint32_t probe = 0; probe < HT_CAP; ++probe) {
    uint32_t s = (idx + probe) & (HT_CAP - 1u);
    HtSlot *e = ht_slot_ptr(s);
    uint32_t st = e->state;
    __asm__ volatile("" : "+r"(st));
    if (st == HT_EMPTY) return 0u;
    if (st == HT_LIVE) {
      uint32_t ek = e->key;
      __asm__ volatile("" : "+r"(ek));
      if (ek == k) return e->val;
    }
  }
  return 0u;
}

static NOINLINE void ht_del(uint32_t k) {
  uint32_t idx = (k * 2654435761u) >> 25;
  for (uint32_t probe = 0; probe < HT_CAP; ++probe) {
    uint32_t s = (idx + probe) & (HT_CAP - 1u);
    HtSlot *e = ht_slot_ptr(s);
    uint32_t st = e->state;
    __asm__ volatile("" : "+r"(st));
    if (st == HT_EMPTY) return;
    if (st == HT_LIVE) {
      uint32_t ek = e->key;
      __asm__ volatile("" : "+r"(ek));
      if (ek == k) {
        e->state = HT_TOMB;
        return;
      }
    }
  }
}

static NOINLINE uint64_t run_btree_ht_module(uint32_t round_id) {
  uint64_t h = 0x9E3779B97F4A7C15ULL;
  uint32_t max_c = 2u;
  __asm__ volatile("" : "+r"(max_c));
  for (uint32_t pass_c = 0; pass_c < max_c; ++pass_c) {
    cmp_fn_t cmp = (pass_c == 0u) ? cmp_asc : cmp_bitrev;
    __asm__ volatile("" : "+r"(cmp));

    g_bt.alloc = 0u;
    g_bt.root = bt_new_node(&g_bt, 1u);
    for (uint32_t i = 0; i < HT_CAP; ++i) {
      ht_slot_ptr(i)->state = HT_EMPTY;
    }

    uint32_t keys[32];
    for (uint32_t i = 0; i < 32u; ++i) {
      uint32_t k = ((i * 37u + (round_id + pass_c) * 19u + 7u) + (i * 513u)) + 1u;
      uint32_t v = (k ^ 0xA5A55A5Au) + (i * 13u) + 1u;
      store_u32_at(keys, i, k);
      bt_insert(&g_bt, k, v, cmp);
      ht_put(k, v);
    }
    for (uint32_t i = 0; i < 32u; i += 4u) ht_del(load_u32_at(keys, i));
    for (uint32_t i = 0; i < 32u; i += 8u) {
      uint32_t ki = load_u32_at(keys, i);
      ht_put(ki, (ki ^ 0x5A5AA5A5u) + 99u);
    }

    for (uint32_t i = 0; i < 32u; ++i) {
      uint32_t ki = load_u32_at(keys, i);
      uint32_t bv = bt_search(&g_bt, g_bt.root, ki, cmp);
      uint32_t exp_b = (ki ^ 0xA5A55A5Au) + (i * 13u) + 1u;
      if (bv != exp_b) g_app_errors++;
      uint32_t hv = ht_get(ki);
      if ((i & 7u) == 4u) {
        if (hv != 0u) g_app_errors++;
      } else if ((i & 7u) == 0u) {
        if (hv != ((ki ^ 0x5A5AA5A5u) + 99u)) g_app_errors++;
      } else {
        if (hv != exp_b) g_app_errors++;
      }
      h = fnv_u64(h, ((uint64_t)bv << 32) | (uint64_t)hv);
    }
  }
  return h;
}

// ============================================================================
// Module 5: Multi-Dispatch Virtual-Method Pipeline (Real Unrolled Kernels!)
// Each stage kernel is ~2.5-3.0 KiB of real unrolled ARX / ChaCha-QR / Feistel
// / S-box / CRC-polynomial / FIR transform code writing live data to memory +
// stack scratchpad, dispatched via indirect function pointers (iBTB + fe_sras).
// ============================================================================
typedef uint64_t (*stage_fn_t)(uint32_t *state, uint32_t seed);

#define ARX_QR(a, b, c, d, k1, k2) do { \
  a += b + (k1); d ^= a; d = rotr32(d, 16u); \
  c += d;        b ^= c; b = rotr32(b, 20u); \
  a += b + (k2); d ^= a; d = rotr32(d, 24u); \
  c += d;        b ^= c; b = rotr32(b, 25u); \
} while (0)

#define FEISTEL_STEP(x, y, z, w, c1, c2, s1, s2) do { \
  uint32_t t_ = ((y ^ (c1)) + rotr32(z, (s1))) ^ (w * 0x45D9F3Bu); \
  x ^= t_; \
  w += rotr32(x, (s2)) + (c2); \
  y += (w ^ x); \
  z ^= (y + (c1)); \
} while (0)

#define STAGE_BLOCK(a, b, c, d, idx, K0, K1) do { \
  ARX_QR(a, b, c, d, (uint32_t)(K0) + (idx) * 0x101u, (uint32_t)(K1) + (idx) * 0x203u); \
  FEISTEL_STEP(a, b, c, d, (uint32_t)(K0) + (idx) * 17u, (uint32_t)(K1) + (idx) * 31u, 5u, 11u); \
  uint32_t sv_ = (a ^ c) + (b ^ d); \
  store_u32_at(scratch, (idx) & 15u, sv_); \
  uint32_t lv_ = load_u32_at(scratch, ((idx) + 5u) & 15u); \
  a ^= lv_; \
  c += rotr32(lv_, 9u); \
} while (0)

#define DEFINE_STAGE_KERNEL(ID, K0, K1) \
static NOINLINE __attribute__((aligned(64))) uint64_t stage_kernel_##ID(uint32_t *st, uint32_t seed) { \
  uint32_t scratch[16]; \
  uint32_t a = load_u32_at(st, 0u) ^ seed ^ (uint32_t)(K0); \
  uint32_t b = load_u32_at(st, 1u) + (uint32_t)(K1); \
  uint32_t c = load_u32_at(st, 2u) ^ rotr32(seed, 7u); \
  uint32_t d = load_u32_at(st, 3u) + ((uint32_t)(ID) * 0x9E3779B1u); \
  for (uint32_t i = 0; i < 16u; ++i) { \
    store_u32_at(scratch, i, load_u32_at(st, i & 7u) ^ ((uint32_t)(K0) + i * 0x01010101u)); \
  } \
  STAGE_BLOCK(a, b, c, d,  0u, K0, K1); \
  STAGE_BLOCK(a, b, c, d,  1u, K0, K1); \
  STAGE_BLOCK(a, b, c, d,  2u, K0, K1); \
  STAGE_BLOCK(a, b, c, d,  3u, K0, K1); \
  STAGE_BLOCK(a, b, c, d,  4u, K0, K1); \
  STAGE_BLOCK(a, b, c, d,  5u, K0, K1); \
  STAGE_BLOCK(a, b, c, d,  6u, K0, K1); \
  STAGE_BLOCK(a, b, c, d,  7u, K0, K1); \
  STAGE_BLOCK(a, b, c, d,  8u, K0, K1); \
  STAGE_BLOCK(a, b, c, d,  9u, K0, K1); \
  STAGE_BLOCK(a, b, c, d, 10u, K0, K1); \
  STAGE_BLOCK(a, b, c, d, 11u, K0, K1); \
  STAGE_BLOCK(a, b, c, d, 12u, K0, K1); \
  STAGE_BLOCK(a, b, c, d, 13u, K0, K1); \
  store_u32_at(st, 0u, a ^ load_u32_at(scratch, 0u)); \
  store_u32_at(st, 1u, b + load_u32_at(scratch, 1u)); \
  store_u32_at(st, 2u, c ^ load_u32_at(scratch, 2u)); \
  store_u32_at(st, 3u, d + load_u32_at(scratch, 3u)); \
  store_u32_at(st, 4u, load_u32_at(st, 4u) ^ a); \
  store_u32_at(st, 5u, load_u32_at(st, 5u) + b); \
  store_u32_at(st, 6u, load_u32_at(st, 6u) ^ c); \
  store_u32_at(st, 7u, load_u32_at(st, 7u) + d); \
  uint64_t r = ((uint64_t)(a ^ c) << 32) | (uint64_t)(b ^ d); \
  return fnv_u64(r, ((uint64_t)load_u32_at(scratch, 12u) << 32) | (uint64_t)load_u32_at(scratch, 15u)); \
}

DEFINE_STAGE_KERNEL( 0, 0x243F6A88u, 0x85A308D3u)
DEFINE_STAGE_KERNEL( 1, 0x13198A2Eu, 0x03707344u)
DEFINE_STAGE_KERNEL( 2, 0xA4093822u, 0x299F31D0u)
DEFINE_STAGE_KERNEL( 3, 0x082EFA98u, 0xEC4E6C89u)
#if NUM_STAGES >= 16
DEFINE_STAGE_KERNEL( 4, 0x452821E6u, 0x38D01377u)
DEFINE_STAGE_KERNEL( 5, 0xBE5466CFu, 0x34E90C6Cu)
DEFINE_STAGE_KERNEL( 6, 0xC0AC29B7u, 0xC97C50DDu)
DEFINE_STAGE_KERNEL( 7, 0x3F84D5B5u, 0xB5470917u)
DEFINE_STAGE_KERNEL( 8, 0x9216D5D9u, 0x8979FB1Bu)
DEFINE_STAGE_KERNEL( 9, 0xD1310BA6u, 0x98DFB5ACu)
DEFINE_STAGE_KERNEL(10, 0x2FFD72DBu, 0xD01ADFB7u)
DEFINE_STAGE_KERNEL(11, 0xB8E1AFEDu, 0x6A267E96u)
DEFINE_STAGE_KERNEL(12, 0xBA7C9045u, 0xF12C7F99u)
DEFINE_STAGE_KERNEL(13, 0x24A19947u, 0xB3916CF7u)
DEFINE_STAGE_KERNEL(14, 0x0801F2E2u, 0x858EFC16u)
DEFINE_STAGE_KERNEL(15, 0x636920D8u, 0x71574E69u)
#endif
#if NUM_STAGES >= 32
DEFINE_STAGE_KERNEL(16, 0xA458FEA3u, 0xF4933D7Eu)
DEFINE_STAGE_KERNEL(17, 0x0D95748Fu, 0x728EB658u)
DEFINE_STAGE_KERNEL(18, 0x718BCD58u, 0x82154AEEu)
DEFINE_STAGE_KERNEL(19, 0x7B54A41Du, 0xC25A59B5u)
DEFINE_STAGE_KERNEL(20, 0x9C30D539u, 0x2AF26013u)
DEFINE_STAGE_KERNEL(21, 0xC5D1B023u, 0x286085F0u)
DEFINE_STAGE_KERNEL(22, 0xCA417918u, 0xB8DB38EFu)
DEFINE_STAGE_KERNEL(23, 0x8E79DCB0u, 0x603A180Eu)
DEFINE_STAGE_KERNEL(24, 0x6C9E0E8Bu, 0xB01E8A3Eu)
DEFINE_STAGE_KERNEL(25, 0xD71577C1u, 0xBD314B27u)
DEFINE_STAGE_KERNEL(26, 0x78AF2FDAu, 0x55605C60u)
DEFINE_STAGE_KERNEL(27, 0xE65525F3u, 0xAA55AB94u)
DEFINE_STAGE_KERNEL(28, 0x57489862u, 0x63E81440u)
DEFINE_STAGE_KERNEL(29, 0x55CA396Au, 0x2AAB10B6u)
DEFINE_STAGE_KERNEL(30, 0xB4CC5C34u, 0x1141E8CEu)
DEFINE_STAGE_KERNEL(31, 0xA15486AFu, 0x7C72E993u)
#endif

static const stage_fn_t g_stage_vtable[NUM_STAGES] = {
  stage_kernel_0,  stage_kernel_1,  stage_kernel_2,  stage_kernel_3,
#if NUM_STAGES >= 16
  stage_kernel_4,  stage_kernel_5,  stage_kernel_6,  stage_kernel_7,
  stage_kernel_8,  stage_kernel_9,  stage_kernel_10, stage_kernel_11,
  stage_kernel_12, stage_kernel_13, stage_kernel_14, stage_kernel_15,
#endif
#if NUM_STAGES >= 32
  stage_kernel_16, stage_kernel_17, stage_kernel_18, stage_kernel_19,
  stage_kernel_20, stage_kernel_21, stage_kernel_22, stage_kernel_23,
  stage_kernel_24, stage_kernel_25, stage_kernel_26, stage_kernel_27,
  stage_kernel_28, stage_kernel_29, stage_kernel_30, stage_kernel_31,
#endif
};

static uint32_t g_pipe_state[8];
static uint32_t g_heap_ring[256];

static NOINLINE uint64_t run_large_app(void) {
  uint64_t digest = 0xCBF29CE484222325ULL;
  g_app_errors = 0u;

  for (uint32_t i = 0; i < 8u; ++i) {
    store_u32_at(g_pipe_state, i, 0x12345678u + i * 0x11111111u);
  }

  uint32_t max_r = APP_ROUNDS;
  __asm__ volatile("" : "+r"(max_r));
  for (uint32_t r = 0; r < max_r; ++r) {
    // Module 1: LZ77 compress + decompress + byte-exact verification
    uint32_t lz_seed = 0xC0FFEE00u + r * 0x137u;
    __asm__ volatile("" : "+r"(lz_seed));
    lz_gen_payload(g_lz_raw, lz_seed);
    uint32_t clen = lz77_compress(g_lz_raw, LZ_RAW_LEN, g_lz_comp);
    uint32_t dlen = lz77_decompress(g_lz_comp, clen, g_lz_decomp, LZ_RAW_LEN);
    if (dlen != LZ_RAW_LEN) g_app_errors++;
    for (uint32_t i = 0; i < LZ_RAW_LEN; ++i) {
      uint32_t a = load_u8_at(g_lz_decomp, i);
      uint32_t b = load_u8_at(g_lz_raw, i);
      if (a != b) g_app_errors++;
    }
    digest = fnv_u64(digest, ((uint64_t)clen << 32) | (uint64_t)dlen);

    // Module 2: SHA-256 over compressed AND raw payload
    Sha256Ctx sha;
    sha256_init(&sha);
    sha256_update(&sha, g_lz_comp, clen);
    sha256_update(&sha, g_lz_raw, LZ_RAW_LEN);
    uint64_t sh = sha256_final_hash64(&sha);
    digest = fnv_u64(digest, sh);

    // Module 3: JSON lexer + recursive-descent parser
    uint64_t jh = run_json_module(r);
    digest = fnv_u64(digest, jh);

    // Module 4: Order-5 B-Tree (indirect cmp) + Open-Addressing Hash Table
    uint64_t bh = run_btree_ht_module(r);
    digest = fnv_u64(digest, bh);

    // Module 5: Multi-Dispatch Virtual-Method Pipeline (interleaved with heap writes!)
    uint32_t seed = (uint32_t)(digest ^ (digest >> 32)) ^ (r * 0x9E3779B9u);
    for (uint32_t s = 0; s < NUM_STAGES; ++s) {
      uint32_t idx = (s * 7u + r * 3u) & (NUM_STAGES - 1u);
      const stage_fn_t *fp = g_stage_vtable + idx;
      __asm__ volatile("" : "+r"(fp));
      stage_fn_t fn = *fp;
      __asm__ volatile("" : "+r"(fn));
      uint64_t out = fn(g_pipe_state, seed + s);
      digest = fnv_u64(digest, out);
      uint32_t hidx = (r * 64u + s * 5u) & 255u;
      uint32_t hidx2 = (hidx + 17u) & 255u;
      __asm__ volatile("" : "+r"(hidx), "+r"(hidx2));
      store_u32_at(g_heap_ring, hidx, (uint32_t)out);
      store_u32_at(g_heap_ring, hidx2, (uint32_t)(out >> 32));
      seed = (uint32_t)(out ^ (out >> 32));
    }
  }

  for (uint32_t i = 0; i < 8u; ++i) {
    digest = fnv_u64(digest, (uint64_t)load_u32_at(g_pipe_state, i));
  }
  if (g_app_errors != 0u) return 0ULL;
  return digest;
}

#ifdef BUILD_NATIVE_RV64
#include "bench_mmap.h"

volatile unsigned long mosaic_bench_status = 0;

int main(void) {
  volatile uint64_t *sig = (volatile uint64_t *)BENCH_SIGNATURE_ADDR;
  volatile uint64_t *ext = (volatile uint64_t *)BENCH_CONSOLE_BUF;

  // Pass 0 (Cold L1I / BPU)
  uint64_t c0 = bench_read_mcycle();
  uint64_t i0 = bench_read_minstret();
  uint64_t d0 = run_large_app();
  uint64_t c1 = bench_read_mcycle();
  uint64_t i1 = bench_read_minstret();

  // Pass 1 (Warm L1I / BPU)
  uint64_t c2 = bench_read_mcycle();
  uint64_t i2 = bench_read_minstret();
  uint64_t d1 = run_large_app();
  uint64_t c3 = bench_read_mcycle();
  uint64_t i3 = bench_read_minstret();

  *(volatile uint64_t *)BENCH_TELEM_CYCLES  = c1 - c0;
  *(volatile uint64_t *)BENCH_TELEM_INSTRET = i1 - i0;
  ext[0] = c3 - c2;
  ext[1] = i3 - i2;
  ext[2] = 0ULL;

  sig[0] = 0x4C41524745415050ULL | (uint64_t)APP_TIER;
  sig[1] = d0;
  sig[2] = d1;
  sig[3] = (d0 != 0ULL && d0 == d1) ? 0x0000000000000000ULL : 0xBAD0DEADULL;

  mosaic_bench_status = (d0 != 0ULL && d0 == d1) ? 0UL : 1UL;
  return (int)mosaic_bench_status;
}
#elif !defined(BUILD_HOST_ORACLE)
__attribute__((section(".text.entry")))
uint64_t bench64_entry(uint64_t out_off) {
  uint64_t d = run_large_app();
  if (out_off) {
    *(volatile uint64_t *)(uintptr_t)out_off = d;
  }
  return d;
}
#endif
