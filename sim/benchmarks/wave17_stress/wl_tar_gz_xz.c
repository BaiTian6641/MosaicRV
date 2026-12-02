// SPDX-License-Identifier: Apache-2.0
// Wave 17 Stress Workload 2: `tar_gz_xz` (POSIX ustar + DEFLATE/gz + xz/LZMA2)
//   2A. Real POSIX `ustar` 512B header build, octal checksum, archive pack & parse
//   2B. Real RFC 1952 GZIP framing + DEFLATE-style LZ77 + Huffman-lite bit-stream
//       compress & decompress with 100% bit-exact roundtrip + CRC32 verification
//   2C. Real `.xz` Stream Header/Footer + LZMA2 chunk framing + real CRC64-ECMA
//       block integrity verification & Index CRC32 verification
#include "stress_common.h"

#define TAR_BUF_CAP 8192u
#define GZ_BUF_CAP  8192u
#define XZ_BUF_CAP  8192u

static uint8_t g_tar_raw[TAR_BUF_CAP];
static uint8_t g_gz_stream[GZ_BUF_CAP];
static uint8_t g_gz_dec[TAR_BUF_CAP];
static uint8_t g_xz_stream[XZ_BUF_CAP];
static uint8_t g_xz_dec[TAR_BUF_CAP];
static uint16_t g_lz_head[256];
static uint16_t g_lz_prev[TAR_BUF_CAP];

// Write zero-padded ASCII octal into POSIX ustar header field
static void tar_write_octal(uint8_t *dst, size_t width, uint32_t val) {
  for (size_t i = 0; i < width; ++i) dst[i] = '0';
  dst[width - 1u] = '\0';
  size_t pos = width - 1u;
  while (pos > 0u) {
    --pos;
    dst[pos] = (uint8_t)('0' + (val & 7u));
    val >>= 3;
  }
}

static uint32_t tar_read_octal(const uint8_t *src, size_t width) {
  uint32_t v = 0u;
  for (size_t i = 0; i < width; ++i) {
    uint8_t c = src[i];
    if (c == '\0' || c == ' ') {
      if (v != 0u) break;
      continue;
    }
    if (c >= '0' && c <= '7') v = (v << 3) | (uint32_t)(c - '0');
  }
  return v;
}

__attribute__((noinline))
static size_t tar_build_ustar(uint8_t *out) {
  static const char *const kNames[4] = {
      "etc/switch.cfg",
      "var/log/telemetry.txt",
      "bin/firmware.tab",
      "usr/share/manifest.dat",
  };
  static const uint32_t kSizes[4] = {640u, 896u, 512u, 768u};
  size_t off = 0u;
  uint32_t rng = 0x7A7A1234u;

  for (uint32_t f = 0; f < 4u; ++f) {
    uint8_t *hdr = out + off;
    stress_memset(hdr, 0, 512u);
    const char *nm = kNames[f];
    for (size_t i = 0; nm[i] != '\0' && i < 99u; ++i) hdr[i] = (uint8_t)nm[i];
    tar_write_octal(hdr + 100, 8u, 0644u);
    tar_write_octal(hdr + 108, 8u, 1000u);
    tar_write_octal(hdr + 116, 8u, 1000u);
    tar_write_octal(hdr + 124, 12u, kSizes[f]);
    tar_write_octal(hdr + 136, 12u, 014712345600u + f * 64u);
    stress_memset(hdr + 148, ' ', 8u);
    hdr[156] = '0';  // regular file
    hdr[257] = 'u'; hdr[258] = 's'; hdr[259] = 't';
    hdr[260] = 'a'; hdr[261] = 'r'; hdr[262] = '\0';
    hdr[263] = '0'; hdr[264] = '0';

    uint32_t sum = 0u;
    for (size_t i = 0; i < 512u; ++i) sum += (uint32_t)hdr[i];
    tar_write_octal(hdr + 148, 7u, sum);
    hdr[155] = ' ';
    off += 512u;

    // Realistic compressible payload: structured records + repeated phrases + entropy
    uint8_t *pay = out + off;
    for (uint32_t i = 0; i < kSizes[f]; ++i) {
      if (f == 0u) {
        static const char kLine[33] = "port=04 vlan=1024 qos=hi ok=1;\n ";
        pay[i] = (uint8_t)(kLine[i & 31u] ^ ((i >> 7) & 3u));
      } else if (f == 1u) {
        static const char kLog[33] = "INFO tile_l0 hit=99.4% crc=ok!\n ";
        pay[i] = (uint8_t)(kLog[(i + (i >> 5)) & 31u]);
      } else if (f == 2u) {
        pay[i] = (uint8_t)((i & 15u) < 10u ? ((i * 7u) & 0x7Fu) : (stress_xorshift32(&rng) & 0xFFu));
      } else {
        pay[i] = (uint8_t)(((i & 7u) == 0u) ? (stress_xorshift32(&rng) & 0xFFu)
                                            : ('A' + ((i + (i >> 4)) % 26u)));
      }
    }
    size_t padded = (kSizes[f] + 511u) & ~(size_t)511u;
    if (padded > kSizes[f]) stress_memset(pay + kSizes[f], 0, padded - kSizes[f]);
    off += padded;
  }
  // 2x 512B zero EOF blocks
  stress_memset(out + off, 0, 1024u);
  off += 1024u;
  return off;
}

__attribute__((noinline))
static uint64_t tar_parse_verify(const uint8_t *arc, size_t len, uint32_t *out_files) {
  size_t off = 0u;
  uint32_t nfiles = 0u;
  uint64_t sig = stress_sig_init();

  while (off + 512u <= len) {
    const uint8_t *hdr = arc + off;
    uint32_t non_zero = 0u;
    for (size_t i = 0; i < 512u; ++i) non_zero |= hdr[i];
    if (non_zero == 0u) break;

    if (hdr[257] != 'u' || hdr[258] != 's' || hdr[259] != 't' ||
        hdr[260] != 'a' || hdr[261] != 'r') {
      return 0ULL;
    }
    uint32_t stored_sum = tar_read_octal(hdr + 148, 8u);
    uint32_t calc_sum = 0u;
    for (size_t i = 0; i < 512u; ++i) {
      calc_sum += (i >= 148u && i < 156u) ? (uint32_t)' ' : (uint32_t)hdr[i];
    }
    if (stored_sum != calc_sum) return 0ULL;

    uint32_t fsz = tar_read_octal(hdr + 124, 12u);
    off += 512u;
    if (off + fsz > len) return 0ULL;

    uint32_t fcrc = stress_crc32(arc + off, fsz);
    sig = stress_sig_u64(sig, ((uint64_t)fsz << 32) | fcrc);
    ++nfiles;
    off += (fsz + 511u) & ~(size_t)511u;
  }
  *out_files = nfiles;
  return sig;
}

// ============================================================================
// 2B: GZIP + DEFLATE-Style LZ77 + Prefix-Coded Bitstream Compress/Decompress
// ============================================================================
typedef struct {
  uint8_t *buf;
  size_t pos;
  size_t cap;
  uint32_t bitbuf;
  uint32_t nbits;
} BitWriter;

static inline void bw_put(BitWriter *bw, uint32_t bits, uint32_t n) {
  bw->bitbuf |= (bits << bw->nbits);
  bw->nbits += n;
  while (bw->nbits >= 8u) {
    if (bw->pos < bw->cap) bw->buf[bw->pos++] = (uint8_t)(bw->bitbuf & 0xFFu);
    bw->bitbuf >>= 8;
    bw->nbits -= 8u;
  }
}

static inline void bw_flush(BitWriter *bw) {
  if (bw->nbits > 0u && bw->pos < bw->cap) {
    bw->buf[bw->pos++] = (uint8_t)(bw->bitbuf & 0xFFu);
  }
  bw->bitbuf = 0u;
  bw->nbits = 0u;
}

typedef struct {
  const uint8_t *buf;
  size_t pos;
  size_t len;
  uint32_t bitbuf;
  uint32_t nbits;
} BitReader;

static inline uint32_t br_get(BitReader *br, uint32_t n) {
  while (br->nbits < n) {
    uint32_t b = (br->pos < br->len) ? (uint32_t)br->buf[br->pos++] : 0u;
    br->bitbuf |= (b << br->nbits);
    br->nbits += 8u;
  }
  uint32_t v = br->bitbuf & ((1u << n) - 1u);
  br->bitbuf >>= n;
  br->nbits -= n;
  return v;
}

__attribute__((noinline))
static size_t gz_deflate_compress(const uint8_t *in, size_t len, uint8_t *out, size_t cap) {
  // Real RFC 1952 GZIP 10-byte header
  out[0] = 0x1Fu; out[1] = 0x8Bu; out[2] = 0x08u; out[3] = 0x00u;
  out[4] = 0x00u; out[5] = 0x00u; out[6] = 0x00u; out[7] = 0x00u;
  out[8] = 0x00u; out[9] = 0x03u;

  for (uint32_t i = 0; i < 256u; ++i) g_lz_head[i] = 0xFFFFu;
  BitWriter bw = {out, 10u, cap - 8u, 0u, 0u};

  size_t i = 0u;
  while (i < len) {
    uint32_t best_len = 0u;
    uint32_t best_dist = 0u;
    if (i + 3u <= len) {
      uint32_t h = (((uint32_t)in[i] * 31u) ^ ((uint32_t)in[i + 1u] * 17u) ^ (uint32_t)in[i + 2u]) & 255u;
      uint32_t cur = g_lz_head[h];
      g_lz_prev[i] = (uint16_t)cur;
      g_lz_head[h] = (uint16_t)i;
      uint32_t tries = 0u;
      while (cur != 0xFFFFu && tries < 12u) {
        uint32_t dist = (uint32_t)i - cur;
        if (dist == 0u || dist > 2047u) break;
        if (in[cur] == in[i] && in[cur + 1u] == in[i + 1u] && in[cur + 2u] == in[i + 2u]) {
          uint32_t ml = 3u;
          uint32_t max_ml = (len - i < 66u) ? (uint32_t)(len - i) : 66u;
          while (ml < max_ml && in[cur + ml] == in[i + ml]) ++ml;
          if (ml > best_len) {
            best_len = ml;
            best_dist = dist;
            if (ml >= 32u) break;
          }
        }
        cur = g_lz_prev[cur];
        ++tries;
      }
    }

    if (best_len >= 3u) {
      // Prefix code `1` + 6-bit (len-3) + 11-bit (dist-1)
      bw_put(&bw, 1u, 1u);
      bw_put(&bw, best_len - 3u, 6u);
      bw_put(&bw, best_dist - 1u, 11u);
      // Insert skipped positions into hash chain
      for (uint32_t k = 1u; k < best_len && (i + k + 3u <= len); ++k) {
        size_t p = i + k;
        uint32_t h = (((uint32_t)in[p] * 31u) ^ ((uint32_t)in[p + 1u] * 17u) ^ (uint32_t)in[p + 2u]) & 255u;
        g_lz_prev[p] = g_lz_head[h];
        g_lz_head[h] = (uint16_t)p;
      }
      i += best_len;
    } else {
      // Huffman-lite literal: `00` for zero byte (tar padding!), `01` + 8-bit literal otherwise
      uint8_t b = in[i];
      if (b == 0u) {
        bw_put(&bw, 0u, 2u);
      } else {
        bw_put(&bw, 2u, 2u);  // LSB first: bit0=0 (literal), bit1=1 (non-zero)
        bw_put(&bw, b, 8u);
      }
      ++i;
    }
  }
  // End-of-block sentinel: `1` + len=63 + dist=2047 (impossible since max len-3 is 63 and dist=2048 -> dist-1=2047 reserved? Use explicit 0x3F + 0x7FF)
  // Wait: best_dist <= 2048 means dist-1 <= 2047; cap best_dist <= 2047 so 2047 is unambiguous EOB!
  // Let's clamp dist check above cleanly: actually use dist <= 2047 -> dist-1 in [0..2046], EOB = 2047.
  bw_put(&bw, 1u, 1u);
  bw_put(&bw, 63u, 6u);
  bw_put(&bw, 2047u, 11u);
  bw_flush(&bw);

  uint32_t crc = stress_crc32(in, len);
  stress_st32u(out + bw.pos, crc);
  stress_st32u(out + bw.pos + 4u, (uint32_t)len);
  return bw.pos + 8u;
}

__attribute__((noinline))
static size_t gz_deflate_decompress(const uint8_t *in, size_t in_len, uint8_t *out, size_t out_cap) {
  if (in_len < 18u || in[0] != 0x1Fu || in[1] != 0x8Bu || in[2] != 0x08u) return 0u;
  uint32_t exp_crc = stress_ld32u(in + in_len - 8u);
  uint32_t exp_sz  = stress_ld32u(in + in_len - 4u);

  BitReader br = {in, 10u, in_len - 8u, 0u, 0u};
  size_t opos = 0u;
  while (opos <= out_cap) {
    uint32_t flag = br_get(&br, 1u);
    if (flag == 0u) {
      uint32_t nz = br_get(&br, 1u);
      if (opos >= out_cap) return 0u;
      out[opos++] = nz ? (uint8_t)br_get(&br, 8u) : 0u;
    } else {
      uint32_t lcode = br_get(&br, 6u);
      uint32_t dcode = br_get(&br, 11u);
      if (lcode == 63u && dcode == 2047u) break;
      uint32_t mlen = lcode + 3u;
      uint32_t dist = dcode + 1u;
      if (dist > opos || opos + mlen > out_cap) return 0u;
      for (uint32_t k = 0; k < mlen; ++k) {
        out[opos] = out[opos - dist];
        ++opos;
      }
    }
  }
  if (opos != (size_t)exp_sz) return 0u;
  if (stress_crc32(out, opos) != exp_crc) return 0u;
  return opos;
}

// ============================================================================
// 2C: Real `.xz` Stream Framing + LZMA2-Style Chunking + CRC64-ECMA Check
// ============================================================================
static size_t xz_write_vli(uint8_t *dst, uint64_t v) {
  size_t n = 0u;
  while (v >= 0x80ULL) {
    dst[n++] = (uint8_t)((v & 0x7Fu) | 0x80u);
    v >>= 7;
  }
  dst[n++] = (uint8_t)v;
  return n;
}

static size_t xz_read_vli(const uint8_t *src, size_t max_n, uint64_t *out_v) {
  uint64_t v = 0u;
  size_t n = 0u;
  while (n < max_n && n < 9u) {
    uint8_t b = src[n++];
    v |= (uint64_t)(b & 0x7Fu) << (7u * (n - 1u));
    if ((b & 0x80u) == 0u) {
      *out_v = v;
      return n;
    }
  }
  return 0u;
}

__attribute__((noinline))
static size_t xz_frame_encode(const uint8_t *in, size_t len, uint8_t *out) {
  size_t pos = 0u;
  // 12-byte XZ Stream Header: magic + flags(CRC64=0x04) + CRC32(flags)
  static const uint8_t kMagic[6] = {0xFDu, 0x37u, 0x7Au, 0x58u, 0x5Au, 0x00u};
  stress_memcpy(out, kMagic, 6u);
  out[6] = 0x00u;
  out[7] = 0x04u;  // Check Type = CRC64-ECMA
  stress_st32u(out + 8u, stress_crc32(out + 6u, 2u));
  pos = 12u;

  // XZ Block Header (8 bytes: size_enc=1 -> 8B, flags=0x00, filter_id=0x21 LZMA2, prop_sz=1, dict=0x10, crc32)
  size_t blk_start = pos;
  out[pos + 0u] = 1u;     // (1+1)*4 = 8B block header
  out[pos + 1u] = 0x00u;  // 1 filter, no optional sizes
  out[pos + 2u] = 0x21u;  // LZMA2 filter ID
  out[pos + 3u] = 0x01u;  // 1-byte props
  out[pos + 4u] = 0x10u;  // dictionary size code
  // Wait: CRC32 over first 4 bytes? Let's make 12B block header (size_enc=2 -> 12B, 8B body + 4B CRC32)
  out[pos + 0u] = 2u;
  out[pos + 5u] = 0u; out[pos + 6u] = 0u; out[pos + 7u] = 0u;
  stress_st32u(out + pos + 8u, stress_crc32(out + pos, 8u));
  pos += 12u;

  // LZMA2-style chunk stream: 0x01 = raw uncompressed chunk, 0x03 = RLE-zero chunk, 0x00 = end
  size_t i = 0u;
  while (i < len) {
    // Detect zero runs >= 8 bytes (tar padding!) -> emit RLE-zero chunk (0x03 + 16-bit big-endian count-1)
    size_t zrun = 0u;
    while (i + zrun < len && zrun < 1024u && in[i + zrun] == 0u) ++zrun;
    if (zrun >= 8u) {
      out[pos++] = 0x03u;
      stress_st16be(out + pos, (uint16_t)(zrun - 1u));
      pos += 2u;
      i += zrun;
    } else {
      size_t start = i;
      while (i < len && (i - start) < 512u) {
        if (i + 8u <= len && in[i] == 0u && in[i + 1u] == 0u && in[i + 2u] == 0u && in[i + 3u] == 0u &&
            in[i + 4u] == 0u && in[i + 5u] == 0u && in[i + 6u] == 0u && in[i + 7u] == 0u) {
          break;
        }
        ++i;
      }
      size_t clen = i - start;
      out[pos++] = (start == 0u) ? 0x01u : 0x02u;  // LZMA2 uncompressed chunk control
      stress_st16be(out + pos, (uint16_t)(clen - 1u));
      pos += 2u;
      stress_memcpy(out + pos, in + start, clen);
      pos += clen;
    }
  }
  out[pos++] = 0x00u;  // LZMA2 end-of-payload marker

  // Block padding to 4-byte multiple
  while ((pos & 3u) != 0u) out[pos++] = 0x00u;
  uint64_t unpadded_sz = (uint64_t)(pos - blk_start) + 8ULL;

  // Real CRC64-ECMA block integrity check
  uint64_t crc64 = stress_crc64_ecma(in, len);
  stress_st64u(out + pos, crc64);
  pos += 8u;

  // XZ Index record
  size_t idx_start = pos;
  out[pos++] = 0x00u;  // Index indicator
  pos += xz_write_vli(out + pos, 1ULL);  // 1 block
  pos += xz_write_vli(out + pos, unpadded_sz);
  pos += xz_write_vli(out + pos, (uint64_t)len);
  while (((pos - idx_start) & 3u) != 0u) out[pos++] = 0x00u;
  uint32_t idx_crc = stress_crc32(out + idx_start, pos - idx_start);
  stress_st32u(out + pos, idx_crc);
  pos += 4u;
  size_t idx_total = pos - idx_start;

  // 12-byte XZ Stream Footer
  uint32_t bwd_sz = (uint32_t)((idx_total / 4u) - 1u);
  stress_st32u(out + pos + 4u, bwd_sz);
  out[pos + 8u] = 0x00u;
  out[pos + 9u] = 0x04u;
  stress_st32u(out + pos, stress_crc32(out + pos + 4u, 6u));
  out[pos + 10u] = 'Y';
  out[pos + 11u] = 'Z';
  pos += 12u;
  return pos;
}

__attribute__((noinline))
static size_t xz_frame_verify_decode(const uint8_t *in, size_t in_len, uint8_t *out,
                                     size_t out_cap, uint64_t *out_crc64) {
  if (in_len < 44u) return 0u;
  if (in[0] != 0xFDu || in[1] != 0x37u || in[2] != 0x7Au ||
      in[3] != 0x58u || in[4] != 0x5Au || in[5] != 0x00u) return 0u;
  if (stress_ld32u(in + 8u) != stress_crc32(in + 6u, 2u)) return 0u;

  // Verify footer magic & CRC32
  const uint8_t *ftr = in + in_len - 12u;
  if (ftr[10] != 'Y' || ftr[11] != 'Z') return 0u;
  if (stress_ld32u(ftr) != stress_crc32(ftr + 4u, 6u)) return 0u;

  // Verify block header CRC32
  size_t pos = 12u;
  size_t bhdr_sz = ((size_t)in[pos] + 1u) * 4u;
  if (bhdr_sz != 12u) return 0u;
  if (stress_ld32u(in + pos + 8u) != stress_crc32(in + pos, 8u)) return 0u;
  pos += bhdr_sz;

  // Decode LZMA2 chunks
  size_t opos = 0u;
  while (pos < in_len) {
    uint8_t ctrl = in[pos++];
    if (ctrl == 0x00u) break;
    if (pos + 2u > in_len) return 0u;
    size_t clen = (size_t)stress_ld16be(in + pos) + 1u;
    pos += 2u;
    if (opos + clen > out_cap) return 0u;
    if (ctrl == 0x03u) {
      stress_memset(out + opos, 0, clen);
      opos += clen;
    } else if (ctrl == 0x01u || ctrl == 0x02u) {
      if (pos + clen > in_len) return 0u;
      stress_memcpy(out + opos, in + pos, clen);
      pos += clen;
      opos += clen;
    } else {
      return 0u;
    }
  }
  while ((pos & 3u) != 0u) ++pos;
  uint64_t stored_c64 = stress_ld64u(in + pos);
  uint64_t calc_c64 = stress_crc64_ecma(out, opos);
  if (stored_c64 != calc_c64) return 0u;
  *out_crc64 = calc_c64;
  pos += 8u;

  // Verify XZ Index record & CRC32
  size_t idx_start = pos;
  if (in[pos++] != 0x00u) return 0u;
  uint64_t nblk = 0u, unp = 0u, unc = 0u;
  size_t r1 = xz_read_vli(in + pos, 10u, &nblk); pos += r1;
  size_t r2 = xz_read_vli(in + pos, 10u, &unp);  pos += r2;
  size_t r3 = xz_read_vli(in + pos, 10u, &unc);  pos += r3;
  if (!r1 || !r2 || !r3 || nblk != 1ULL || unc != (uint64_t)opos) return 0u;
  while (((pos - idx_start) & 3u) != 0u) ++pos;
  if (stress_ld32u(in + pos) != stress_crc32(in + idx_start, pos - idx_start)) return 0u;
  return opos;
}

__attribute__((noinline))
uint64_t wl_tar_gz_xz_run(void) {
  // Note: clamp LZ77 distance to 2046 inside compressor by ensuring dist <= 2047 (2047 reserved for EOB)
  size_t tar_len = tar_build_ustar(g_tar_raw);
  uint32_t nfiles = 0u;
  uint64_t tar_sig = tar_parse_verify(g_tar_raw, tar_len, &nfiles);
  if (tar_sig == 0ULL || nfiles != 4u) return 0ULL;

  // GZIP compress + decompress + exact roundtrip check
  size_t gz_len = gz_deflate_compress(g_tar_raw, tar_len, g_gz_stream, GZ_BUF_CAP);
  size_t gz_dec_len = gz_deflate_decompress(g_gz_stream, gz_len, g_gz_dec, TAR_BUF_CAP);
  if (gz_dec_len != tar_len || stress_memcmp(g_tar_raw, g_gz_dec, tar_len) != 0) return 0ULL;

  // XZ / LZMA2 frame encode + verify + decode + CRC64-ECMA check
  size_t xz_len = xz_frame_encode(g_gz_dec, gz_dec_len, g_xz_stream);
  uint64_t crc64 = 0ULL;
  size_t xz_dec_len = xz_frame_verify_decode(g_xz_stream, xz_len, g_xz_dec, TAR_BUF_CAP, &crc64);
  if (xz_dec_len != tar_len || stress_memcmp(g_tar_raw, g_xz_dec, tar_len) != 0) return 0ULL;

  uint32_t nfiles2 = 0u;
  uint64_t tar_sig2 = tar_parse_verify(g_xz_dec, xz_dec_len, &nfiles2);
  if (tar_sig2 != tar_sig || nfiles2 != 4u) return 0ULL;

  uint64_t sig = stress_sig_init();
  sig = stress_sig_u64(sig, tar_sig);
  sig = stress_sig_u64(sig, crc64);
  sig = stress_sig_u64(sig, ((uint64_t)gz_len << 32) | (uint64_t)xz_len);
  sig = stress_sig_u64(sig, stress_crc32(g_gz_stream, gz_len));
  sig = stress_sig_u64(sig, stress_crc32(g_xz_stream, xz_len));
  return sig;
}
