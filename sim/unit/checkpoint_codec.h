// ============================================================================
// checkpoint_codec.h -- identity hashing for the V-039 mid-run snapshot.
//
// Used only by builds that opt in (Verilator `--savable` plus
// -DMOSAIC_TB_CHECKPOINT, i.e. tools/run_p0_replay.py's dedicated builds). The
// snapshot file itself is a VerilatedSave stream (generated full-RTL state)
// wrapping one length-prefixed envelope produced with the explicit portable
// primitives in memory_model.h; this header adds the SHA-256 the envelope uses
// to bind the immutable inputs the snapshot is only allowed to resume under:
//
//   * the exact ELF image bytes (the image is re-read in the resumed process,
//     but only under a matching hash -- it is never silently reloaded as
//     "close enough");
//   * the whole decoded envelope, printed as the capture's snapshot id so the
//     runner can bind the file it hashed to the bytes the DUT state came from.
//
// The hash here is an honest, self-contained SHA-256 (FIPS 180-4). It is a
// boundary check, not the only one: the runner independently hashes the whole
// snapshot file, and VerilatedSave/Restore carry their own header/trailer.
// ============================================================================

#ifndef MOSAIC_UNIT_CHECKPOINT_CODEC_H_
#define MOSAIC_UNIT_CHECKPOINT_CODEC_H_

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace mosaic {

class Sha256 {
 public:
  Sha256() { Reset(); }

  void Update(const void* data, size_t size) {
    const uint8_t* p = static_cast<const uint8_t*>(data);
    while (size > 0) {
      if (pending_ == 0 && size >= 64) {
        Compress(p);
        p += 64;
        size -= 64;
        total_ += 64;
        continue;
      }
      buffer_[pending_++] = *p++;
      size--;
      total_++;
      if (pending_ == 64) {
        Compress(buffer_);
        pending_ = 0;
      }
    }
  }

  void Finish(uint8_t out[32]) {
    const uint64_t bits = total_ * 8;
    const uint8_t one = 0x80;
    Update(&one, 1);
    const uint8_t zero = 0;
    while (pending_ != 56) Update(&zero, 1);
    const uint8_t length[8] = {
        static_cast<uint8_t>(bits >> 56), static_cast<uint8_t>(bits >> 48),
        static_cast<uint8_t>(bits >> 40), static_cast<uint8_t>(bits >> 32),
        static_cast<uint8_t>(bits >> 24), static_cast<uint8_t>(bits >> 16),
        static_cast<uint8_t>(bits >> 8), static_cast<uint8_t>(bits)};
    // Update() would re-count these bytes; write them directly instead.
    std::memcpy(buffer_ + 56, length, 8);
    Compress(buffer_);
    pending_ = 0;
    for (int i = 0; i < 8; ++i) {
      out[i * 4 + 0] = static_cast<uint8_t>(state_[i] >> 24);
      out[i * 4 + 1] = static_cast<uint8_t>(state_[i] >> 16);
      out[i * 4 + 2] = static_cast<uint8_t>(state_[i] >> 8);
      out[i * 4 + 3] = static_cast<uint8_t>(state_[i]);
    }
  }

 private:
  void Reset() {
    state_[0] = 0x6a09e667u;
    state_[1] = 0xbb67ae85u;
    state_[2] = 0x3c6ef372u;
    state_[3] = 0xa54ff53au;
    state_[4] = 0x510e527fu;
    state_[5] = 0x9b05688cu;
    state_[6] = 0x1f83d9abu;
    state_[7] = 0x5be0cd19u;
    pending_ = 0;
    total_ = 0;
  }

  static uint32_t Rotr(uint32_t value, int bits) {
    return (value >> bits) | (value << (32 - bits));
  }

  void Compress(const uint8_t* block);

  uint32_t state_[8];
  uint8_t buffer_[64];
  size_t pending_;
  uint64_t total_;
};

inline const uint32_t kSha256K[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u,
    0x923f82a4u, 0xab1c5ed5u, 0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
    0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u, 0xe49b69c1u, 0xefbe4786u,
    0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u,
    0x06ca6351u, 0x14292967u, 0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
    0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u, 0xa2bfe8a1u, 0xa81a664bu,
    0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au,
    0x5b9cca4fu, 0x682e6ff3u, 0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
    0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u,
};

inline void Sha256::Compress(const uint8_t* block) {
  uint32_t w[64];
  for (int i = 0; i < 16; ++i) {
    w[i] = (static_cast<uint32_t>(block[i * 4 + 0]) << 24) |
           (static_cast<uint32_t>(block[i * 4 + 1]) << 16) |
           (static_cast<uint32_t>(block[i * 4 + 2]) << 8) |
           static_cast<uint32_t>(block[i * 4 + 3]);
  }
  for (int i = 16; i < 64; ++i) {
    const uint32_t s0 = Rotr(w[i - 15], 7) ^ Rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
    const uint32_t s1 = Rotr(w[i - 2], 17) ^ Rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }
  uint32_t a = state_[0], b = state_[1], c = state_[2], d = state_[3];
  uint32_t e = state_[4], f = state_[5], g = state_[6], h = state_[7];
  for (int i = 0; i < 64; ++i) {
    const uint32_t s1 = Rotr(e, 6) ^ Rotr(e, 11) ^ Rotr(e, 25);
    const uint32_t ch = (e & f) ^ (~e & g);
    const uint32_t t1 = h + s1 + ch + kSha256K[i] + w[i];
    const uint32_t s0 = Rotr(a, 2) ^ Rotr(a, 13) ^ Rotr(a, 22);
    const uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
    const uint32_t t2 = s0 + maj;
    h = g;
    g = f;
    f = e;
    e = d + t1;
    d = c;
    c = b;
    b = a;
    a = t1 + t2;
  }
  state_[0] += a;
  state_[1] += b;
  state_[2] += c;
  state_[3] += d;
  state_[4] += e;
  state_[5] += f;
  state_[6] += g;
  state_[7] += h;
}

inline std::string Sha256Hex(const uint8_t* data, size_t size) {
  Sha256 hash;
  hash.Update(data, size);
  uint8_t digest[32];
  hash.Finish(digest);
  char text[65];
  for (int i = 0; i < 32; ++i) {
    std::snprintf(text + i * 2, 3, "%02x", digest[i]);
  }
  return std::string(text, 64);
}

inline bool ReadFileBytes(const std::string& path, std::vector<uint8_t>* out) {
  std::FILE* handle = std::fopen(path.c_str(), "rb");
  if (handle == nullptr) return false;
  out->clear();
  uint8_t chunk[65536];
  size_t got = 0;
  while ((got = std::fread(chunk, 1, sizeof(chunk), handle)) > 0) {
    out->insert(out->end(), chunk, chunk + got);
  }
  const bool ok = (std::ferror(handle) == 0);
  std::fclose(handle);
  return ok;
}

}  // namespace mosaic

#endif  // MOSAIC_UNIT_CHECKPOINT_CODEC_H_
