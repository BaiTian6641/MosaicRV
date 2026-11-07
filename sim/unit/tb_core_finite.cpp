// ============================================================================
// tb_core_finite.cpp -- CASE=p0.finite_directed / CASE=p0.finite_random
//
// The p0 finite corpora on the integrated core, against the recorded host
// oracle.  Suites (docs/validation-plan.md §4, tasks V-025/V-036/V-037,
// implementation-plan I-080):
//
//   CASE=p0.finite_directed  scalar-directed-v1: the whole 256-case
//                            denominator, with per-instruction retire/trap
//                            event equality against the recorded trace,
//                            exact memory-transaction comparison, exact RAM
//                            bytes and declared functional bins.
//   CASE=p0.finite_random    scalar-random-v1: the whole 1000-seed
//                            denominator, one of the four deterministic
//                            memory-delay schedules per seed (seed mod 4),
//                            exact aggregate accounting and RAM bytes,
//                            plus the corpus's declared target coverage
//                            verified from observation: the ordered
//                            2048-target trace, RAW def-use count and
//                            distance re-decoded from the instruction
//                            bits, required exception bins, checkpoint
//                            landmarks.
//
// ------------------------------------------------------------ where truth lives
//
// Nothing in this driver knows an expected value.  The expectation chain is:
//
//   1. `python3 tools/host_oracle.py --all --p0-finite --finite-dir <dir>`
//      runs as a subprocess (exactly like CASE=programs.selfcheck_corpus
//      runs the programs oracle).  It exits 0 only when the oracle
//      re-derivation agrees with the recorded manifests and goldens.  A
//      non-zero exit fails the case before any DUT runs.
//   2. directed/random/meta manifest.json name the finite denominators
//      (256 + 1000 + 64 = 1320 rows) with budgets, schedules, seeds and
//      hashes; every manifest is loaded and integrity always covers all
//      three suites.
//   3. golden/<case>.json carries the expected event trace (directed), the
//      expected final RAM bytes, transaction log or counts, signature words
//      and the declared functional bins (random: also the frozen target
//      coverage metadata).
//   4. build/buildmanifest.json (stamped by the build) carries ELF/source
//      SHA-256 provenance for all 1320 instances; this driver re-hashes
//      every ELF, source and golden and refuses the run on any missing,
//      duplicate, extra or stale entry before any execution subset runs.
//
// The DUT is compared against those files, never against itself.
//
// ------------------------------------------------------------ what a run needs
//
// Per instance, on the same integrated core the other core cases drive:
//
//   * the image loads; every fetch address is resolved against the frozen
//     platform map -- an unmapped fetch gets an HONEST instruction-access-
//     fault response, never a fabricated instruction word;
//   * the data port talks to an ordered RAM/MMIO model with the instance's
//     memory-delay schedule (directed/meta: schedule 0; random: seed mod 4,
//     overridable per run for the V-037 four-schedule expansion);
//   * the run reaches the frozen exit protocol with TOHOST == EXACTLY 1;
//   * retire/trap events are sampled from the core's retire stream and
//     compared per field (pc, instruction bits, rd/value, store address,
//     CSR effect, trap cause/tval) -- a divergence is reported as a first
//     difference with index, field, expected and actual;
//   * expected faults are checked, never silently erased: every trap cause
//     the golden declares must be observed, and no undeclared trap may
//     appear.
//   * the whole observation/ledger/guard windows equal the golden bytes;
//   * the four signature words equal the golden words;
//   * declared functional bins are evaluated from OBSERVED retire, trap and
//     memory-request events.
//
// --------------------------------------------------- fail-closed denominator
//
// The denominator is the manifest.  A manifest not naming exactly the frozen
// count, a duplicate case id (within or across suites), an ELF missing from
// the build directory, a stale/foreign ELF in the build directory, a
// buildmanifest entry missing, extra, disagreeing with its manifest row, or
// disagreeing with the re-hashed ELF/source/golden files: all failures,
// never skips.  --finite-case selects a subset for triage, but the
// directory-level integrity checks always cover all 1320 instances of the
// three suites.
//
// ------------------------------------------------------------- calibration
//
// --finite-export-ref <dir> writes one reference bundle per selected
// instance (inputs, entry protocol, expected results pointer, event-field
// schema, model targets) so an independent NEMU/Sail calibration can be
// pointed at the same expectations.  It records calibration METADATA and
// never claims a calibration ran.
// ============================================================================

#include <dirent.h>
#include <verilated.h>

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"

#include "bus_reset_gate.h"
#include "elf_loader.h"
#include "mem_ref.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic_ref::DataMem;

namespace {

// Reset is held for this many rising edges; the same number every core case
// uses.
constexpr int kResetCycles = 4;
// After TOHOST lands, let the last stores settle.
constexpr int kSettleCycles = 8;
// No commit and no allocation for this long is a hang with a location.
constexpr uint64_t kStallCycles = 200000;

// Frozen finite-corpus addresses (tests/programs/p0_finite/finite.h; the
// Python layout table is authoritative and the manifests carry it).
constexpr uint64_t kHandlerBase = 0x80000200ull;
constexpr uint64_t kHandlerEnd = 0x80000400ull;
constexpr uint64_t kSignatureBase = 0x80000400ull;
constexpr int kSignatureWords = 4;
constexpr uint64_t kObsBase = 0x80001180ull;
constexpr int kObsBytes = 128;
constexpr uint64_t kLedgerCount = 0x80001100ull;
constexpr uint64_t kLedgerBase = 0x80001300ull;
constexpr int kLedgerSlotBytes = 32;
constexpr uint64_t kGuardLo = 0x80001140ull;
constexpr uint64_t kGuardHi = 0x80001B00ull;
constexpr int kGuardBytes = 64;
// Frozen random-suite target denominator (p0_finite_corpus.py TARGET_COUNT:
// the executed meaningful target instructions every random seed carries).
constexpr uint64_t kRandomTargetCount = 2048;

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string U64(uint64_t value) { return mosaic::Hex(value); }
std::string Dec(uint64_t value) { return std::to_string(value); }

std::string FindRepoRoot() {
  std::string dir = ".";
  for (int depth = 0; depth < 8; ++depth) {
    std::ifstream probe(dir + "/config/profiles/p0.json");
    if (probe) {
      char resolved[4096];
      if (realpath(dir.c_str(), resolved) != nullptr) return std::string(resolved);
      return dir;
    }
    dir += "/..";
  }
  Fail("setup", "cannot find the repository root: no config/profiles/p0.json "
                "above the working directory");
}

bool ReadFile(const std::string& path, std::string* out) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return false;
  std::ostringstream ss;
  ss << in.rdbuf();
  *out = ss.str();
  return true;
}

std::vector<std::string> SplitList(const std::string& text) {
  std::vector<std::string> out;
  std::string cur;
  for (char c : text) {
    if (c == ',') {
      if (!cur.empty()) out.push_back(cur);
      cur.clear();
    } else {
      cur.push_back(c);
    }
  }
  if (!cur.empty()) out.push_back(cur);
  return out;
}

// ------------------------------------------------------------- mini JSON ---
// Strict-enough reader for the finite corpora's own documents, shared with
// the other core corpus drivers.

class JValue {
 public:
  enum class Kind { kNull, kBool, kNumber, kString, kArray, kObject };

  Kind kind = Kind::kNull;
  bool boolean = false;
  uint64_t number = 0;
  bool negative = false;
  std::string text;
  std::vector<JValue> items;
  std::vector<std::pair<std::string, JValue>> fields;

  const JValue* Find(const std::string& key) const {
    for (const auto& field : fields) {
      if (field.first == key) return &field.second;
    }
    return nullptr;
  }
  const JValue& Must(const std::string& key, const std::string& where) const {
    const JValue* value = Find(key);
    if (value == nullptr) Fail(where, "missing key \"" + key + "\"");
    return *value;
  }
  const JValue& At(size_t index, const std::string& where) const {
    if (index >= items.size()) {
      Fail(where, "index " + Dec(index) + " out of " + Dec(items.size()));
    }
    return items[index];
  }
  size_t Size() const { return items.size(); }
  long long Int(const std::string& where) const {
    if (kind != Kind::kNumber) Fail(where, "expected a number");
    if (negative) {
      const uint64_t limit = UINT64_C(1) << 63;
      if (number > limit) Fail(where, "signed number out of range");
      return number == limit ? INT64_MIN : -static_cast<long long>(number);
    }
    if (number > INT64_MAX) Fail(where, "signed number out of range");
    return static_cast<long long>(number);
  }
  std::string Str(const std::string& where) const {
    if (kind != Kind::kString) Fail(where, "expected a string");
    return text;
  }
  bool Bool(const std::string& where) const {
    if (kind != Kind::kBool) Fail(where, "expected a boolean");
    return boolean;
  }
};

class JParser {
 public:
  explicit JParser(const std::string& text) : text_(text) {}

  JValue Parse(const std::string& where) {
    where_ = where;
    Skip();
    JValue value = ParseValue();
    Skip();
    if (pos_ != text_.size()) {
      Fail(where_, "trailing characters at offset " + Dec(pos_));
    }
    return value;
  }

 private:
  [[noreturn]] void Die(const std::string& what) {
    Fail(where_, what + " at offset " + Dec(pos_));
  }
  void Skip() {
    while (pos_ < text_.size() &&
           (text_[pos_] == ' ' || text_[pos_] == '\t' ||
            text_[pos_] == '\n' || text_[pos_] == '\r')) {
      ++pos_;
    }
  }
  char Peek() {
    if (pos_ >= text_.size()) Die("unexpected end of input");
    return text_[pos_];
  }
  void Expect(char c) {
    if (pos_ >= text_.size() || text_[pos_] != c) {
      Die(std::string("expected '") + c + "'");
    }
    ++pos_;
  }

  JValue ParseValue() {
    const char c = Peek();
    if (c == '{') return ParseObject();
    if (c == '[') return ParseArray();
    if (c == '"') return ParseString();
    if (c == 't' || c == 'f') return ParseBool();
    if (c == 'n') return ParseNull();
    return ParseNumber();
  }
  JValue ParseObject() {
    JValue value;
    value.kind = JValue::Kind::kObject;
    Expect('{');
    Skip();
    if (Peek() == '}') {
      ++pos_;
      return value;
    }
    while (true) {
      Skip();
      JValue key = ParseString();
      Skip();
      Expect(':');
      Skip();
      value.fields.emplace_back(key.text, ParseValue());
      Skip();
      const char c = Peek();
      if (c == ',') {
        ++pos_;
        continue;
      }
      Expect('}');
      break;
    }
    return value;
  }
  JValue ParseArray() {
    JValue value;
    value.kind = JValue::Kind::kArray;
    Expect('[');
    Skip();
    if (Peek() == ']') {
      ++pos_;
      return value;
    }
    while (true) {
      Skip();
      value.items.push_back(ParseValue());
      Skip();
      const char c = Peek();
      if (c == ',') {
        ++pos_;
        continue;
      }
      Expect(']');
      break;
    }
    return value;
  }
  JValue ParseString() {
    JValue value;
    value.kind = JValue::Kind::kString;
    Expect('"');
    while (true) {
      if (pos_ >= text_.size()) Die("unterminated string");
      const char c = text_[pos_++];
      if (c == '"') break;
      if (c != '\\') {
        value.text.push_back(c);
        continue;
      }
      if (pos_ >= text_.size()) Die("unterminated escape");
      const char e = text_[pos_++];
      switch (e) {
        case '"': value.text.push_back('"'); break;
        case '\\': value.text.push_back('\\'); break;
        case '/': value.text.push_back('/'); break;
        case 'n': value.text.push_back('\n'); break;
        case 't': value.text.push_back('\t'); break;
        case 'r': value.text.push_back('\r'); break;
        case 'b': value.text.push_back('\b'); break;
        case 'f': value.text.push_back('\f'); break;
        default: Die("unsupported escape");
      }
    }
    return value;
  }
  JValue ParseBool() {
    JValue value;
    value.kind = JValue::Kind::kBool;
    if (text_.compare(pos_, 4, "true") == 0) {
      value.boolean = true;
      pos_ += 4;
    } else if (text_.compare(pos_, 5, "false") == 0) {
      value.boolean = false;
      pos_ += 5;
    } else {
      Die("bad literal");
    }
    return value;
  }
  JValue ParseNull() {
    JValue value;
    value.kind = JValue::Kind::kNull;
    if (text_.compare(pos_, 4, "null") != 0) Die("bad literal");
    pos_ += 4;
    return value;
  }
  JValue ParseNumber() {
    JValue value;
    value.kind = JValue::Kind::kNumber;
    value.negative = pos_ < text_.size() && text_[pos_] == '-';
    if (value.negative) ++pos_;
    const size_t begin = pos_;
    while (pos_ < text_.size() &&
           std::isdigit(static_cast<unsigned char>(text_[pos_]))) {
      const uint64_t digit = static_cast<uint64_t>(text_[pos_] - '0');
      if (value.number > (UINT64_MAX - digit) / 10) {
        Die("integer exceeds the 64-bit range");
      }
      value.number = value.number * 10 + digit;
      ++pos_;
    }
    if (begin == pos_) Die("expected integer digits");
    if (value.negative && value.number > (UINT64_C(1) << 63)) {
      Die("negative integer exceeds the signed 64-bit range");
    }
    return value;
  }

  const std::string& text_;
  size_t pos_ = 0;
  std::string where_;
};

uint64_t JsonWord(const JValue& value, const std::string& where) {
  if (value.kind == JValue::Kind::kNumber) {
    return value.negative ? UINT64_C(0) - value.number : value.number;
  }
  if (value.kind == JValue::Kind::kString) {
    const std::string& text = value.text;
    if (text.rfind("0x", 0) == 0 || text.rfind("0X", 0) == 0) {
      if (text.size() == 2) Fail(where, "empty hexadecimal word");
      uint64_t word = 0;
      for (size_t i = 2; i < text.size(); ++i) {
        const unsigned char c = static_cast<unsigned char>(text[i]);
        const uint64_t digit = c >= '0' && c <= '9' ? c - '0'
                               : c >= 'a' && c <= 'f' ? c - 'a' + 10
                               : c >= 'A' && c <= 'F' ? c - 'A' + 10
                                                     : 16;
        if (digit > 15 || word > (UINT64_MAX >> 4)) {
          Fail(where, "invalid or overflowing hexadecimal word");
        }
        word = (word << 4) | digit;
      }
      return word;
    }
    Fail(where, "expected a 0x-prefixed word, got \"" + text + "\"");
  }
  Fail(where, "expected a word");
}

// ---------------------------------------------------------------- sha256 ---
// Compact FIPS 180-4 SHA-256, used only to re-verify the build provenance
// hashes against the files on disk (same implementation as the other corpus
// drivers).

class Sha256 {
 public:
  Sha256() { Reset(); }
  void Reset() {
    h_[0] = 0x6a09e667u;
    h_[1] = 0xbb67ae85u;
    h_[2] = 0x3c6ef372u;
    h_[3] = 0xa54ff53au;
    h_[4] = 0x510e527fu;
    h_[5] = 0x9b05688cu;
    h_[6] = 0x1f83d9abu;
    h_[7] = 0x5be0cd19u;
    total_ = 0;
    buffered_ = 0;
  }
  void Update(const uint8_t* data, size_t length) {
    total_ += length;
    while (length > 0) {
      const size_t take = std::min(length, sizeof(buf_) - buffered_);
      std::memcpy(buf_ + buffered_, data, take);
      buffered_ += take;
      data += take;
      length -= take;
      if (buffered_ == sizeof(buf_)) {
        Compress(buf_);
        buffered_ = 0;
      }
    }
  }
  std::string FinalHex() {
    const uint64_t bits = total_ * 8;
    const uint8_t one = 0x80;
    Update(&one, 1);
    const uint8_t zero = 0;
    while (buffered_ != 56) Update(&zero, 1);
    uint8_t tail[8];
    for (int i = 0; i < 8; i++) tail[i] = static_cast<uint8_t>(bits >> (56 - 8 * i));
    Update(tail, 8);
    std::string out;
    char text[3];
    for (int i = 0; i < 8; i++) {
      std::snprintf(text, sizeof(text), "%02x",
                    (h_[i] >> 24) & 0xFFu);
      out += text;
      std::snprintf(text, sizeof(text), "%02x", (h_[i] >> 16) & 0xFFu);
      out += text;
      std::snprintf(text, sizeof(text), "%02x", (h_[i] >> 8) & 0xFFu);
      out += text;
      std::snprintf(text, sizeof(text), "%02x", h_[i] & 0xFFu);
      out += text;
    }
    return out;
  }

 private:
  static uint32_t Rotr(uint32_t x, int r) {
    return (x >> r) | (x << (32 - r));
  }
  void Compress(const uint8_t* block) {
    static const uint32_t k[64] = {
        0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu,
        0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u, 0xd807aa98u, 0x12835b01u,
        0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u,
        0xc19bf174u, 0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
        0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau, 0x983e5152u,
        0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u,
        0x06ca6351u, 0x14292967u, 0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu,
        0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
        0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u,
        0xd6990624u, 0xf40e3585u, 0x106aa070u, 0x19a4c116u, 0x1e376c08u,
        0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu,
        0x682e6ff3u, 0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
        0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u};
    uint32_t w[64];
    for (int t = 0; t < 16; t++) {
      w[t] = (static_cast<uint32_t>(block[4 * t]) << 24) |
             (static_cast<uint32_t>(block[4 * t + 1]) << 16) |
             (static_cast<uint32_t>(block[4 * t + 2]) << 8) |
             static_cast<uint32_t>(block[4 * t + 3]);
    }
    for (int t = 16; t < 64; t++) {
      const uint32_t s0 = Rotr(w[t - 15], 7) ^ Rotr(w[t - 15], 18) ^ (w[t - 15] >> 3);
      const uint32_t s1 = Rotr(w[t - 2], 17) ^ Rotr(w[t - 2], 19) ^ (w[t - 2] >> 10);
      w[t] = w[t - 16] + s0 + w[t - 7] + s1;
    }
    uint32_t a = h_[0], b = h_[1], c = h_[2], d = h_[3];
    uint32_t e = h_[4], f = h_[5], g = h_[6], h = h_[7];
    for (int t = 0; t < 64; t++) {
      const uint32_t s1 = Rotr(e, 6) ^ Rotr(e, 11) ^ Rotr(e, 25);
      const uint32_t ch = (e & f) ^ (~e & g);
      const uint32_t t1 = h + s1 + ch + k[t] + w[t];
      const uint32_t s0 = Rotr(a, 2) ^ Rotr(a, 13) ^ Rotr(a, 22);
      const uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
      const uint32_t t2 = s0 + maj;
      h = g; g = f; f = e; e = d + t1;
      d = c; c = b; b = a; a = t1 + t2;
    }
    h_[0] += a; h_[1] += b; h_[2] += c; h_[3] += d;
    h_[4] += e; h_[5] += f; h_[6] += g; h_[7] += h;
  }

  uint32_t h_[8];
  uint8_t buf_[64];
  size_t buffered_ = 0;
  uint64_t total_ = 0;
};

std::string Sha256Hex(const std::string& content) {
  Sha256 sha;
  sha.Update(reinterpret_cast<const uint8_t*>(content.data()), content.size());
  return sha.FinalHex();
}

std::string Sha256File(const std::string& path, const std::string& where) {
  std::string content;
  if (!ReadFile(path, &content)) Fail(where, "cannot read " + path);
  return Sha256Hex(content);
}

// ----------------------------------------------------------- program image
// Like the programs corpus image, but the fetch rule is honest: a fetch from
// an address no executable region covers is a FAULT, not a fabricated word.

class ProgImage {
 public:
  bool LoadElf(const std::string& path, std::string* detail) {
    mosaic::Image image;
    const mosaic::LoadStatus status = mosaic::LoadElf(path, &image, detail);
    if (status != mosaic::LoadStatus::kOk) {
      *detail = std::string("ELF refused: ") + mosaic::LoadStatusName(status) +
                ": " + *detail;
      return false;
    }
    elf_ = image;
    entry_ = image.entry;
    return true;
  }

  // Returns false when the fetch must fault: the address is outside every
  // region, or the covering region is not executable.  A fetch INSIDE RAM
  // without ELF bytes reads the RAM's zero fill (an honest illegal word),
  // exactly like the reference model.
  bool FetchWord(uint64_t addr, uint32_t* word) const {
    if (!InExecutableRegion(addr)) return false;
    *word = ReadRamWord(addr);
    return true;
  }

  uint32_t ImageWord(uint64_t addr) const {
    return ReadRamWord(addr);
  }

  uint64_t entry() const { return entry_; }
  const mosaic::Image& elf() const { return elf_; }

 private:
  uint32_t ReadRamWord(uint64_t addr) const {
    uint32_t word = 0;
    for (int b = 0; b < 4; b++) {
      auto it = bytes_.find(addr + b);
      const uint8_t byte = (it == bytes_.end()) ? 0 : it->second;
      word |= static_cast<uint32_t>(byte) << (8 * b);
    }
    return word;
  }

  static bool InExecutableRegion(uint64_t addr) {
    if (addr >= MOSAIC_BOOT_ROM_BASE &&
        addr < MOSAIC_BOOT_ROM_BASE + MOSAIC_BOOT_ROM_SIZE) return true;
    if (addr >= MOSAIC_RAM_BASE && addr < MOSAIC_RAM_BASE + MOSAIC_RAM_SIZE) {
      return true;
    }
    return false;
  }

  void IndexSegments() {
    for (const mosaic::Segment& seg : elf_.segments) {
      for (uint64_t off = 0; off < seg.filesz; ++off) {
        bytes_[seg.vaddr + off] = seg.data[off];
      }
    }
  }

  std::map<uint64_t, uint8_t> bytes_;
  mosaic::Image elf_;
  uint64_t entry_ = 0;

 public:
  // IndexSegments must run after LoadElf; expose it as part of loading.
  void Finalize() { IndexSegments(); }
};

// -------------------------------------------------------- instruction memory
// One fixed-latency fetch response queue with honest faults.  All bus
// decisions route through the shared BusResetGate (V-010).

class FiniteImem {
 public:
  struct Request {
    uint64_t addr = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };
  struct Response {
    Request req;
    uint32_t word = 0;
    bool fault = false;
  };

  explicit FiniteImem(const ProgImage* img) : img_(img) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
  }
  bool HasResponse() const { return !ready_.empty(); }
  const Response& Front() const { return ready_.front(); }
  void PopResponse() { ready_.pop_front(); }

  void Accept(uint64_t addr, uint32_t id, uint32_t epoch) {
    Response rsp;
    rsp.req = Request{addr, id, epoch};
    rsp.fault = !img_->FetchWord(addr, &rsp.word);
    inflight_.push_back(Entry{rsp, 1});
  }

  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left == 0) {
        ready_.push_back(inflight_[i].rsp);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

 private:
  struct Entry {
    Response rsp;
    int left = 0;
  };
  const ProgImage* img_;
  std::deque<Entry> inflight_;
  std::deque<Response> ready_;
};

// -------------------------------------------------------------- data memory
// The ordered RAM/MMIO endpoint's other side, with the instance's
// memory-delay schedule.  Mirrors mem_ref.h's DataMem lane rules: the
// payload is the aligned doubleword, a store applies its strobes to that
// window, a faulting access has no effect, and every accepted transaction is
// logged so the checker can compare the memory request stream exactly.

class FiniteDataMem {
 public:
  struct Request {
    bool we = false;
    uint64_t addr = 0;
    uint32_t size = 0;
    uint32_t wstrb = 0;
    uint64_t wdata = 0;
    uint64_t macro_id = 0;
    uint32_t owner = 0;
    bool device = false;
  };
  struct Rsp {
    uint64_t rdata = 0;
    bool fault = false;
  };
  struct Txn {
    bool we = false;
    uint64_t addr = 0;
    uint32_t size = 0;
    uint32_t wstrb = 0;
    uint64_t wdata = 0;
    bool fault = false;
    uint64_t macro_id = 0;
    uint64_t pc = 0;
    uint64_t accepted_cycle = 0;
    uint64_t kill_cycle = UINT64_MAX;
    bool matched = false;
    bool device = false;
    bool killed = false;
  };

  FiniteDataMem(mosaic::MemoryModel* mem, int load_latency, int store_latency,
                uint32_t identity_bits)
      : mem_(mem),
        load_latency_(load_latency < 0 ? 0 : load_latency),
        store_latency_(store_latency < 0 ? 0 : store_latency),
        lifetimes_(size_t{1} << identity_bits) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
    txns_.clear();
    std::fill(lifetimes_.begin(), lifetimes_.end(), Lifetime{});
    errors_.clear();
    trap_cycle_ = UINT64_MAX;
  }

  bool HasResponse() const { return !ready_.empty(); }
  const Rsp& CurrentResponse() const { return ready_.front(); }
  void PopResponse() { ready_.pop_front(); }
  const std::vector<Txn>& txns() const { return txns_; }
  const std::vector<std::string>& errors() const { return errors_; }
  uint64_t live_load_count() const {
    uint64_t n = 0;
    for (const Txn& t : txns_) n += !t.we && t.matched ? 1 : 0;
    return n;
  }
  uint64_t store_count() const {
    uint64_t n = 0;
    for (const Txn& t : txns_) n += t.we ? 1 : 0;
    return n;
  }

  void Accept(const Request& req, uint64_t cycle) {
    Txn t;
    t.we = req.we;
    t.addr = req.addr;
    t.size = 1u << req.size;
    t.wstrb = req.wstrb;
    t.wdata = req.wdata;
    t.macro_id = req.macro_id;
    t.device = req.device;
    t.accepted_cycle = cycle;
    if (req.owner != 1) {
      errors_.push_back("MEMORY_OWNER_MISMATCH: p0 scalar beat is not endpoint-owned");
    }
    Lifetime& slot = lifetimes_.at(req.macro_id);
    if (req.we) {
      t.matched = slot.store_pending;
      t.pc = slot.store_pc;
      slot.store_pending = false;
      if (!t.matched) {
        errors_.push_back("MEMORY_UNCOMMITTED_WRITE: accepted store lacks retirement");
      }
    } else if (trap_cycle_ == cycle) {
      MarkKilled(&t, cycle);
    } else {
      if (slot.read != kNoRequest) {
        errors_.push_back("MEMORY_DUPLICATE_READ_ID: active macro requested twice");
      }
      slot.read = txns_.size();
    }
    Rsp rsp = Perform(req, t.fault);
    txns_.push_back(t);
    const int latency = req.we ? store_latency_ : load_latency_;
    inflight_.push_back(Entry{rsp, latency});
  }

  void Retire(uint64_t macro_id, uint64_t pc, bool load, bool store,
              bool trap, uint64_t cause, uint64_t cycle) {
    Lifetime& slot = lifetimes_.at(macro_id);
    if (store) {
      if (slot.store_pending) {
        errors_.push_back("MEMORY_STORE_ID_REUSE: retired store has not drained");
      }
      slot.store_pc = pc;
      slot.store_pending = true;
    }
    if (load) {
      if (slot.read != kNoRequest) {
        Txn& request = txns_[slot.read];
        request.pc = pc;
        request.matched = true;
        slot.read = kNoRequest;
      } else if (!trap || cause == 5) {
        errors_.push_back("MEMORY_MISSING_READ_ID: retired load lacks an accepted beat");
      }
    }
    if (trap) {
      // In-order traps retire after every older load. Only younger accepted
      // reads remain unmatched; those lifetimes end at this observed trap.
      trap_cycle_ = cycle;
      for (Lifetime& active : lifetimes_) {
        if (active.read == kNoRequest) continue;
        Txn& request = txns_[active.read];
        MarkKilled(&request, cycle);
        active.read = kNoRequest;
      }
    }
  }

  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left <= 0) {
        ready_.push_back(inflight_[i].rsp);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

 private:
  static constexpr size_t kNoRequest = static_cast<size_t>(-1);
  struct Lifetime {
    size_t read = kNoRequest;
    uint64_t store_pc = 0;
    bool store_pending = false;
  };
  struct Entry {
    Rsp rsp;
    int left = 0;
  };

  void MarkKilled(Txn* request, uint64_t cycle) {
    request->killed = true;
    request->kill_cycle = cycle;
    const auto contains = [&](uint64_t base, uint64_t extent) {
      const uint64_t offset = request->addr - base;
      return offset < extent && request->size <= extent - offset;
    };
    const bool idempotent = contains(MOSAIC_BOOT_ROM_BASE, MOSAIC_BOOT_ROM_SIZE) ||
                            contains(MOSAIC_RAM_BASE, MOSAIC_RAM_SIZE);
    if (request->we || request->matched || request->device || !idempotent) {
      errors_.push_back(
          "MEMORY_KILLED_SIDE_EFFECT: only observed trap-killed idempotent reads "
          "may lack retirement");
    }
  }

  uint64_t ReadWindow(uint64_t base, bool* ok) {
    uint64_t value = 0;
    *ok = true;
    for (unsigned i = 0; i < 8; ++i) {
      uint64_t byte = 0;
      const mosaic::AccessStatus st = mem_->Read(base + i, 1, &byte);
      if (st != mosaic::AccessStatus::kOk) {
        *ok = false;
        return 0;
      }
      value |= (byte & 0xffull) << (8 * i);
    }
    return value;
  }

  Rsp Perform(const Request& req, bool& fault) {
    Rsp rsp;
    const uint64_t base = req.addr & ~UINT64_C(7);
    bool ok = true;
    if (req.we) {
      if (req.size > 3) {
        rsp.fault = fault = true;
        return rsp;
      }
      const unsigned bytes = 1u << req.size;
      const unsigned offset = req.addr & 7;
      const uint32_t strobes = ((1u << bytes) - 1u) << offset;
      if (offset + bytes > 8 || req.wstrb != strobes) {
        rsp.fault = fault = true;
        return rsp;
      }
      const uint64_t mask = bytes == 8
                                ? UINT64_MAX
                                : (UINT64_C(1) << (8 * bytes)) - 1;
      const uint64_t value = (req.wdata >> (8 * offset)) & mask;
      // Preserve the architectural width at the platform boundary. A bus
      // lane window is not an eight-byte device write or read-modify-write.
      const mosaic::AccessStatus st = mem_->Write(req.addr, bytes, value);
      rsp.fault = (st != mosaic::AccessStatus::kOk);
      fault = rsp.fault;
      rsp.rdata = 0;
      return rsp;
    }
    rsp.rdata = ReadWindow(base, &ok);
    rsp.fault = !ok;
    fault = !ok;
    rsp.rdata = ok ? rsp.rdata : 0;
    return rsp;
  }

  mosaic::MemoryModel* mem_;
  int load_latency_;
  int store_latency_;
  std::deque<Entry> inflight_;
  std::deque<Rsp> ready_;
  std::vector<Txn> txns_;
  std::vector<Lifetime> lifetimes_;
  std::vector<std::string> errors_;
  uint64_t trap_cycle_ = UINT64_MAX;
};

// ------------------------------------------------------------ retire events
// The canonical per-instruction observation, one struct per lane event.

struct ObservedEvent {
  uint64_t macro_id = 0;
  uint64_t pc = 0;
  uint32_t insn = 0;
  bool has_insn = false;
  bool reg_we = false;
  uint32_t rd = 0;
  uint64_t value = 0;
  bool is_store = false;
  uint64_t store_addr = 0;
  uint64_t store_data = 0;
  uint32_t store_size = 0;  // architectural bytes, not the tap's size code
  bool csr_we = false;
  uint32_t csr_addr = 0;
  uint64_t csr_value = 0;
  bool trap = false;
  uint64_t cause = 0;
  uint64_t tval = 0;
  uint32_t seq = 0;
  uint64_t cycle = 0;
};

// Verilator hands a wide port over as a `VlWide` indexed in 32-bit words,
// two per 64-bit lane; narrow ports arrive as plain scalars (the same
// helpers the corpus driver uses).
template <typename Wide>
uint64_t PayloadLane(const Wide& wide, uint32_t lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}
inline uint64_t PayloadLane(uint64_t value, uint32_t /*lane*/) { return value; }


struct Geometry {
  uint32_t xlen = 0;
  uint32_t retire_width = 0;
  uint32_t seq_w = 0;
  uint32_t rob_entries = 0;
  uint32_t rob_index_w = 0;
  uint32_t rob_gen_w = 0;
  uint32_t prf_tag_w = 0;
  uint32_t uop_index_w = 0;
  uint32_t retire_id_w = 0;
  uint64_t reset_vector = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.xlen = dut->o_geom_xlen_o;
  g.retire_width = dut->o_geom_retire_width_o;
  g.seq_w = dut->o_geom_seq_w_o;
  g.rob_entries = dut->o_geom_rob_entries_o;
  g.rob_index_w = dut->o_geom_rob_index_w_o;
  g.rob_gen_w = dut->o_geom_rob_gen_w_o;
  g.prf_tag_w = dut->o_geom_prf_tag_w_o;
  g.uop_index_w = dut->o_geom_uop_index_w_o;
  g.retire_id_w = dut->o_geom_ret_id_w_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  return g;
}

// ----------------------------------------------------------------- one run
// Same clock discipline as every core driver; bus decisions route through
// the shared reset gate; events are sampled once per cycle from the retire
// stream.

struct Outcome {
  bool finished = false;
  uint64_t tohost = 0;
  bool passed = false;
  bool timed_out = false;
  bool stalled = false;
  uint64_t cycles = 0;
  uint64_t commit_counter = 0;
  uint64_t redirect_counter = 0;
  uint64_t recovering_counter = 0;
  uint64_t illegal_counter = 0;
  uint64_t muldiv_counter = 0;
  uint64_t wb_stale_counter = 0;
  uint64_t wb_dup_counter = 0;
  uint64_t fab_grant_counter = 0;
  uint64_t fab_reason_counter = 0;
  uint64_t fab_bp_counter = 0;
  uint64_t fab_reconfig_counter = 0;
  uint64_t c0_alu_counter = 0;
  uint64_t c1_alu_counter = 0;
  uint64_t c0_br_counter = 0;
  uint64_t c1_br_counter = 0;
  std::vector<ObservedEvent> events;
  std::string stop_reason;
};

class Runner {
 public:
  explicit Runner(Vmosaic_core_tb* dut) : dut_(dut) {}

  Outcome Run(const ProgImage& image, mosaic::MemoryModel* mem,
              FiniteDataMem* dmem, uint64_t max_cycles) {
    Outcome out;
    standing_failures_.clear();
    FiniteImem imem(&image);
    imem.Reset();
    dmem->Reset();
    cycles_ = 0;
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    last_progress_ = 0;
    last_seq_ = 0;
    have_seq_ = false;

    dut_->clk = 0;
    dut_->rst = 1;
    dut_->eval();
    for (int i = 0; i < kResetCycles; i++) Cycle(true, &imem, dmem, &out);

    while (true) {
      Cycle(false, &imem, dmem, &out);
      if (mem->finished()) {
        out.finished = true;
        break;
      }
      if (cycles_ >= max_cycles) {
        out.timed_out = true;
        out.stop_reason = "cycle budget " + Dec(max_cycles) + " exhausted";
        break;
      }
      if (cycles_ - last_progress_ > kStallCycles) {
        out.stalled = true;
        out.stop_reason = "no commit or allocation for " + Dec(kStallCycles) +
                          " cycles";
        break;
      }
    }
    for (int i = 0; i < kSettleCycles; i++) Cycle(false, &imem, dmem, &out);

    out.cycles = cycles_;
    if (mem->finished()) {
      out.tohost = mem->exit_code();
      out.passed = mem->passed();
    }
    out.commit_counter = dut_->o_commit_o;
    out.redirect_counter = dut_->o_redirect_o;
    out.recovering_counter = dut_->o_recovering_o;
    out.illegal_counter = dut_->o_illegal_o;
    out.muldiv_counter = dut_->o_muldiv_o;
    out.wb_stale_counter = dut_->o_wb_stale_o;
    out.wb_dup_counter = dut_->o_wb_dup_o;
    out.fab_grant_counter = dut_->o_fab_grant_ctr_o;
    out.fab_reason_counter = dut_->o_fab_reason_ctr_o[2];
    out.fab_bp_counter = dut_->o_fab_bp_captured_o;
    out.fab_reconfig_counter = dut_->o_fab_reconfig_o;
    if (dut_->o_geom_clusters_o >= 1) {
      out.c0_alu_counter = dut_->o_c_alu_o[0];
      out.c0_br_counter = dut_->o_c_br_o[0];
    }
    if (dut_->o_geom_clusters_o >= 2) {
      out.c1_alu_counter = dut_->o_c_alu_o[1];
      out.c1_br_counter = dut_->o_c_br_o[1];
    }
    return out;
  }

 private:
  void SampleEvents(uint32_t mask, const Geometry& g, Outcome* out) {
    for (uint32_t lane = 0; lane < g.retire_width && lane < 32; lane++) {
      if ((mask & (1u << lane)) == 0) continue;
      ObservedEvent e;
      const uint64_t event_id = mosaic::PackedField(dut_->ev_id_o, lane,
                                                   g.retire_id_w);
      const uint64_t generation = event_id >> g.prf_tag_w;
      const uint64_t index = (dut_->o_dbg_head_index_o + lane) % g.rob_entries;
      // ev_id's low field is the destination PRF tag, not the ROB index.
      // Reuse the prototype driver's dense ROB-head lane observation.
      e.macro_id = (generation << g.rob_index_w) | index;
      e.pc = PayloadLane(dut_->ev_pc_o, lane);
      e.insn = static_cast<uint32_t>(
          mosaic::PackedField(dut_->ev_insn_o, lane, 32));
      e.has_insn = true;
      e.reg_we = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1) != 0;
      e.rd = static_cast<uint32_t>(
          mosaic::PackedField(dut_->ev_rd_o, lane, 5));
      e.value = PayloadLane(dut_->ev_value_o, lane);
      e.is_store = mosaic::PackedField(dut_->ev_store_o, lane, 1) != 0;
      e.store_addr = PayloadLane(dut_->ev_store_addr_o, lane);
      e.store_data = PayloadLane(dut_->ev_store_data_o, lane);
      e.store_size = 1u << mosaic::PackedField(dut_->ev_store_size_o, lane, 3);
      e.csr_we = mosaic::PackedField(dut_->ev_csr_we_o, lane, 1) != 0;
      e.csr_addr = static_cast<uint32_t>(
          mosaic::PackedField(dut_->ev_csr_addr_o, lane, 12));
      e.csr_value = PayloadLane(dut_->ev_csr_value_o, lane);
      e.trap = mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0;
      e.cause = PayloadLane(dut_->ev_trap_cause_o, lane);
      e.tval = PayloadLane(dut_->ev_trap_tval_o, lane);
      e.seq = static_cast<uint32_t>(
          mosaic::PackedField(dut_->ev_seq_o, lane, g.seq_w));
      e.cycle = cycles_;
      out->events.push_back(e);
    }
  }

  void Cycle(bool rst, FiniteImem* imem, FiniteDataMem* dmem, Outcome* out) {
    const Geometry& g = g_;
    dut_->rst = rst ? 1 : 0;
    dut_->fab_dyn_i = fab_dyn_ ? 1 : 0;
    dut_->fab_sched_mode_i = fab_sched_mode_;
    dut_->cache_en_i = 0;
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 0;
    dut_->loc_snoop_all_i = 0;
    dut_->vec_coalesce_dis_i = 0;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;
    dut_->imem_req_ready_i = 1;
    if (imem->HasResponse()) {
      const FiniteImem::Response& r = imem->Front();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = r.word;
      dut_->imem_rsp_fault_i = r.fault ? 1 : 0;
      dut_->imem_rsp_id_i = r.req.id;
      dut_->imem_rsp_epoch_i = r.req.epoch;
      dut_->imem_rsp_len_i = 4;
    } else {
      dut_->imem_rsp_valid_i = 0;
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }

    dut_->dmem_req_ready_i = 1;
    if (dmem->HasResponse()) {
      const FiniteDataMem::Rsp& r = dmem->CurrentResponse();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = r.rdata;
      dut_->dmem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_valid_i = 0;
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }

    for (uint32_t c = 0; c < dut_->o_geom_clusters_o; c++) {
      dut_->arb_req_valid_i[c] = 0;
    }
    dut_->arb_head_valid_i = 0;
    dut_->arb_head_retire_i = 0;
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = 0;
    dut_->ext_write_valid_i = 0;
    dut_->ext_write_addr_i = 0;
    dut_->ext_write_bytes_i = 0;

    dut_->eval();

    // Standing invariant: the retire lanes form a dense prefix and the
    // sequence strictly increases (V-013's per-hart program order).
    const uint32_t ret_mask = static_cast<uint32_t>(dut_->ev_valid_o) &
                              ((g.retire_width >= 32)
                                   ? 0xFFFFFFFFu
                                   : ((1u << g.retire_width) - 1u));
    if (!rst && (ret_mask & (ret_mask + 1u)) != 0) {
      standing_failures_.push_back(
          "retirement valid lanes form a dense prefix: ev_valid=" +
          Dec(ret_mask));
    }
    const size_t first_event = out->events.size();
    if (!rst) SampleEvents(ret_mask, g, out);
    for (size_t i = first_event; i < out->events.size(); ++i) {
      const ObservedEvent& e = out->events[i];
      dmem->Retire(e.macro_id, e.pc, (e.insn & 0x7F) == 0x03,
                   e.is_store, e.trap, e.cause, e.cycle);
      if (!have_seq_) {
        have_seq_ = true;
      } else {
        const uint32_t prev = last_seq_;
        const uint32_t dist = (e.seq - prev) & ((1u << g.seq_w) - 1u);
        if (dist == 0 || dist >= (1u << (g.seq_w - 1))) {
          standing_failures_.push_back(
              "the retire sequence strictly increases: prev seq=" +
              Dec(prev) + " now=" + Dec(e.seq));
        }
      }
      last_seq_ = e.seq;
    }

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      imem->Accept(dut_->imem_req_addr_o, dut_->imem_req_id_o,
                   dut_->imem_req_epoch_o);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
        (dut_->imem_rsp_ready_o != 0)) {
      imem->PopResponse();
    }
    imem->Advance();

    if (bus_reset_.MayAccept(rst, (dut_->dmem_req_valid_o != 0) &&
                                      (dut_->dmem_req_ready_i != 0))) {
      FiniteDataMem::Request r;
      r.we = dut_->dmem_req_we_o != 0;
      r.addr = dut_->dmem_req_addr_o;
      r.size = dut_->dmem_req_size_o;
      r.wstrb = dut_->dmem_req_wstrb_o;
      r.wdata = dut_->dmem_req_wdata_o;
      const uint64_t identity = dut_->o_mem_dmem_id_o >> g.uop_index_w;
      const uint64_t generation = identity & ((UINT64_C(1) << g.rob_gen_w) - 1);
      const uint64_t index = (identity >> g.rob_gen_w) &
                             ((UINT64_C(1) << g.rob_index_w) - 1);
      r.macro_id = (generation << g.rob_index_w) | index;
      r.owner = dut_->o_mem_req_owner_o;
      r.device = dut_->o_mem_dmem_dev_o != 0;
      dmem->Accept(r, cycles_);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
        (dut_->dmem_rsp_ready_o != 0)) {
      dmem->PopResponse();
    }
    dmem->Advance();

    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;

    const bool progressed = (dut_->o_commit_o != last_commit_) ||
                            (dut_->o_wb_pub_valid_o != 0) ||
                            (dut_->o_dbg_alloc_ctr_o != last_alloc_);
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) last_progress_ = cycles_;
  }


 public:
  const std::vector<std::string>& standing_failures() const {
    return standing_failures_;
  }
  void Configure(const Geometry& g) { g_ = g; }
  void SetFabricMode(bool fab_dyn, uint8_t sched_mode) {
    fab_dyn_ = fab_dyn;
    fab_sched_mode_ = sched_mode;
  }

 private:
  Vmosaic_core_tb* dut_;
  mosaic::BusResetGate bus_reset_;
  Geometry g_;
  bool fab_dyn_ = true;
  uint8_t fab_sched_mode_ = 0;
  uint64_t cycles_ = 0;
  uint32_t last_commit_ = 0;
  uint32_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  uint32_t last_seq_ = 0;
  bool have_seq_ = false;
  std::vector<std::string> standing_failures_;
};

// ------------------------------------------------------- golden documents

struct Instance {
  std::string case_id;
  std::string suite;
  std::string source;
  std::string source_sha256;
  std::string golden;
  std::string golden_sha256;
  std::string elf;
  uint64_t budget_cycles = 0;
  uint64_t budget_retires = 0;
  int seed = 0;
  int schedule = 0;
};

struct BuildEntry {
  std::string case_id;
  std::string suite;
  std::string elf;
  std::string elf_sha256;
  std::string source;
  std::string source_sha256;
  std::string golden;
};

struct GoldenDoc {
  std::vector<std::array<uint64_t, 15>> events;
  std::string obs_hex;
  std::string uart_hex;
  std::string ledger_hex;
  int ledger_used = 0;
  std::string guard_lo_hex;
  std::string guard_hi_hex;
  uint64_t sig[kSignatureWords] = {0, 0, 0, 0};
  uint64_t boot_dynamic = 0;
  uint64_t body_dynamic = 0;
  uint64_t handler_dynamic = 0;
  uint64_t tohost_store_pc = 0;
  uint64_t park_pc = 0;
  uint64_t case_entry = 0;
  uint64_t case_begin = 0;
  uint64_t case_end = 0;
  std::map<std::string, uint64_t> class_counts;
  std::map<std::string, uint64_t> cause_counts;
  uint64_t tail_class_is_store = 0;
  bool has_tail_class = false;
  uint64_t load_txn_count = 0;
  uint64_t store_txn_count = 0;
  struct Txn {
    uint64_t pc = 0;
    uint64_t we = 0;
    uint64_t addr = 0;
    uint64_t size = 0;
    uint64_t wstrb = 0;
    uint64_t wdata = 0;
    uint64_t fault = 0;
    bool prebus = false;
  };
  std::vector<Txn> txn_log;
  struct Bin {
    std::string kind;
    // gpr_final
    uint32_t reg = 0;
    uint64_t value = 0;
    // insn_eq
    bool has_word = false;
    uint32_t word = 0;
    uint64_t count = 0;
    // trap_cause_eq
    uint64_t cause = 0;
    // mmio_write_eq
    uint64_t addr = 0;
    // counter_min
    std::string counter;
    uint64_t min_value = 0;
  };
  std::vector<Bin> bins;
  int schedule = 0;
  // Random-suite target coverage, declared independently by the corpus and
  // verified here against the observed retire stream (never reprinted).
  struct TargetCheckpoint {
    std::string name;
    uint64_t obs_word = 0;
    uint64_t target_index = 0;
  };
  struct Coverage {
    bool present = false;
    uint64_t target_count = 0;
    std::vector<uint64_t> target_pcs;                  // complete inventory
    std::vector<std::pair<uint64_t, uint64_t>> target_trace;  // pc, insn
    static constexpr uint64_t kNoInsnBits = UINT64_MAX;
    uint64_t raw_pairs = 0;
    bool has_min_distance = false;
    uint64_t min_def_use_distance = 0;
    std::vector<std::pair<uint64_t, uint64_t>> required_causes;  // cause, min
    std::vector<TargetCheckpoint> checkpoints;
  };
  Coverage coverage;
};

void LoadManifestRows(const std::string& path,
                      const std::string& doc_suite,
                      const std::string& suite,
                      size_t expected_rows,
                      std::vector<Instance>* out) {
  std::string text;
  if (!ReadFile(path, &text)) {
    Fail("manifest", "cannot read " + path + "; run the record flow");
  }
  JParser parser(text);
  const JValue root = parser.Parse(path);
  const std::string where = "manifest:" + suite;
  if (root.Must("suite", where).Str(where) != doc_suite) {
    Fail(where, "manifest suite mismatch: expected " + doc_suite + ", got " +
                    root.Must("suite", where).Str(where));
  }
  if (static_cast<long long>(root.Must("instance_count", where).Int(where)) !=
          static_cast<long long>(expected_rows) ||
      root.Must("rows", where).Size() != expected_rows) {
    Fail(where, "manifest declares " +
                    Dec(static_cast<uint64_t>(
                        root.Must("rows", where).Size())) +
                    " rows; the finite denominator is " + Dec(expected_rows));
  }
  const JValue& rows = root.Must("rows", where);
  std::map<std::string, int> seen;
  for (size_t i = 0; i < rows.Size(); i++) {
    const JValue& row = rows.At(i, where);
    const std::string rowwhere = where + "[" + Dec(i) + "]";
    Instance inst;
    inst.case_id = row.Must("case_id", rowwhere).Str(rowwhere);
    inst.suite = suite;
    inst.source = row.Must("source", rowwhere).Str(rowwhere);
    inst.source_sha256 = row.Must("source_sha256", rowwhere).Str(rowwhere);
    inst.golden = row.Must("golden", rowwhere).Str(rowwhere);
    inst.golden_sha256 =
        row.Must("golden_sha256", rowwhere).Str(rowwhere);
    inst.elf = row.Must("elf", rowwhere).Str(rowwhere);
    const JValue& budget = row.Must("budget", rowwhere);
    inst.budget_cycles =
        static_cast<uint64_t>(budget.Must("cycles", rowwhere).Int(rowwhere));
    inst.budget_retires =
        static_cast<uint64_t>(budget.Must("retires", rowwhere).Int(rowwhere));
    if (suite == "random") {
      inst.seed = static_cast<int>(row.Must("seed", rowwhere).Int(rowwhere));
      inst.schedule =
          static_cast<int>(row.Must("schedule", rowwhere).Int(rowwhere));
    }
    if (seen[inst.case_id]++ > 0) {
      Fail(where, "duplicate instance " + inst.case_id);
    }
    if (seen[inst.elf]++ > 0) {
      Fail(where, "duplicate ELF path " + inst.elf);
    }
    out->push_back(inst);
  }
}

// The doc-level suite id each recorded manifest carries and its frozen
// row denominator.
const char* SuiteDocId(const std::string& suite) {
  if (suite == "directed") return "scalar-directed-v1";
  if (suite == "random") return "scalar-random-v1";
  if (suite == "meta") return "metamorphic-v1-inputs";
  Fail("manifest", "unknown finite suite " + suite);
}

size_t SuiteRows(const std::string& suite) {
  if (suite == "directed") return 256;
  if (suite == "random") return 1000;
  if (suite == "meta") return 64;  // 256 + 1000 + 64 = the 1320 corpus
  Fail("manifest", "unknown finite suite " + suite);
}

GoldenDoc LoadGolden(const std::string& path, const std::string& suite) {
  std::string text;
  if (!ReadFile(path, &text)) Fail("golden", "cannot read " + path);
  JParser parser(text);
  const JValue root = parser.Parse(path);
  const std::string where = "golden";
  GoldenDoc doc;
  const JValue& sig = root.Must("sig", where);
  if (sig.Size() != kSignatureWords) Fail(where, "expected 4 sig words");
  for (size_t i = 0; i < sig.Size(); i++) {
    doc.sig[i] = JsonWord(sig.At(i, where), where);
  }
  doc.obs_hex = root.Must("obs_hex", where).Str(where);
  doc.uart_hex = root.Must("uart_hex", where).Str(where);
  doc.ledger_hex = root.Must("ledger_hex", where).Str(where);
  doc.ledger_used =
      static_cast<int>(root.Must("ledger_used", where).Int(where));
  doc.guard_lo_hex = root.Must("guard_lo_hex", where).Str(where);
  doc.guard_hi_hex = root.Must("guard_hi_hex", where).Str(where);
  doc.boot_dynamic =
      static_cast<uint64_t>(root.Must("boot_dynamic", where).Int(where));
  doc.body_dynamic =
      static_cast<uint64_t>(root.Must("body_dynamic", where).Int(where));
  doc.handler_dynamic =
      static_cast<uint64_t>(root.Must("handler_dynamic", where).Int(where));
  doc.tohost_store_pc =
      JsonWord(root.Must("tohost_store_pc", where), where);
  doc.park_pc = JsonWord(root.Must("park_pc", where), where);
  doc.case_entry = JsonWord(root.Must("case_entry", where), where);
  if (suite == "directed") {
    const JValue& region = root.Must("case_region", where);
    doc.case_begin = JsonWord(region.Must("begin", where), where);
    doc.case_end = JsonWord(region.Must("end", where), where);
    if ((doc.case_begin & 3) != 0 || (doc.case_end & 3) != 0 ||
        doc.case_begin < doc.case_entry || doc.case_end <= doc.case_begin) {
      Fail(where, "GOLDEN_CASE_REGION_INVALID: expected aligned scenario bounds");
    }
  }
  if (doc.obs_hex.size() != 2 * kObsBytes) {
    Fail(where, "obs_hex is not the 128-byte window");
  }

  auto load_counts = [&](const char* key) {
    std::map<std::string, uint64_t> counts;
    const JValue* field = root.Find(key);
    if (field == nullptr) return counts;
    if (field->kind != JValue::Kind::kObject) {
      Fail(where, std::string(key) + " must be an object");
    }
    for (const auto& entry : field->fields) {
      if (entry.second.kind != JValue::Kind::kNumber ||
          (entry.second.negative && entry.second.number != 0)) {
        Fail(where, std::string(key) + " values must be nonnegative numbers");
      }
      counts[entry.first] = entry.second.number;
    }
    return counts;
  };
  doc.class_counts = load_counts("class_counts");
  doc.cause_counts = load_counts("cause_counts");
  if (suite == "random") {
    doc.class_counts = load_counts("class_counts_excl_final");
    doc.has_tail_class = root.Find("tail_class") != nullptr &&
                         root.Must("tail_class", where).kind ==
                             JValue::Kind::kString;
    doc.load_txn_count =
        static_cast<uint64_t>(root.Must("load_txn_count", where).Int(where));
    doc.store_txn_count =
        static_cast<uint64_t>(root.Must("store_txn_count", where).Int(where));
    doc.schedule =
        static_cast<int>(root.Must("schedule", where).Int(where));
    // The corpus's independently declared/executed target metadata.  It is
    // frozen at record; the consumer re-derives every bin from observation.
    const JValue* cov = root.Find("coverage");
    if (cov == nullptr || cov->kind != JValue::Kind::kObject) {
      Fail(where, "random golden declares no target coverage; record with "
                  "the coverage-emitting corpus");
    }
    doc.coverage.present = true;
    const std::string cwhere = where + ".coverage";
    doc.coverage.target_count = static_cast<uint64_t>(
        cov->Must("target_count", cwhere).Int(cwhere));
    const JValue& pcs = cov->Must("target_pcs", cwhere);
    if (pcs.kind != JValue::Kind::kArray || pcs.Size() == 0) {
      Fail(cwhere, "target_pcs must be a non-empty array");
    }
    for (size_t i = 0; i < pcs.Size(); i++) {
      doc.coverage.target_pcs.push_back(JsonWord(pcs.At(i, cwhere), cwhere));
    }
    const JValue& trace = cov->Must("target_trace", cwhere);
    if (trace.kind != JValue::Kind::kArray || trace.Size() == 0) {
      Fail(cwhere, "target_trace must be a non-empty array");
    }
    for (size_t i = 0; i < trace.Size(); i++) {
      const JValue& row = trace.At(i, cwhere);
      const std::string rowwhere = cwhere + "[" + Dec(i) + "]";
      if (row.kind != JValue::Kind::kArray || row.Size() != 2) {
        Fail(rowwhere, "target trace rows carry [pc, insn]");
      }
      uint64_t insn = GoldenDoc::Coverage::kNoInsnBits;
      if (row.At(1, rowwhere).kind != JValue::Kind::kNull) {
        insn = JsonWord(row.At(1, rowwhere), rowwhere);
      }
      doc.coverage.target_trace.emplace_back(
          JsonWord(row.At(0, rowwhere), rowwhere), insn);
    }
    doc.coverage.raw_pairs =
        static_cast<uint64_t>(cov->Must("raw_pairs", cwhere).Int(cwhere));
    const JValue* min_dist = cov->Find("min_def_use_distance");
    if (min_dist != nullptr && min_dist->kind != JValue::Kind::kNull) {
      doc.coverage.has_min_distance = true;
      doc.coverage.min_def_use_distance =
          static_cast<uint64_t>(min_dist->Int(cwhere));
    }
    const JValue& causes = cov->Must("required_causes", cwhere);
    if (causes.kind != JValue::Kind::kObject || causes.fields.empty()) {
      Fail(cwhere, "required_causes must be a non-empty cause->minimum map");
    }
    for (const auto& entry : causes.fields) {
      if (entry.first.empty() ||
          entry.first.find_first_not_of("0123456789") != std::string::npos) {
        Fail(cwhere, "required_causes keys must be cause numbers, got \"" +
                         entry.first + "\"");
      }
      const uint64_t cause =
          std::strtoull(entry.first.c_str(), nullptr, 10);
      doc.coverage.required_causes.emplace_back(
          cause, static_cast<uint64_t>(entry.second.Int(cwhere)));
    }
    const JValue& ckpts = cov->Must("checkpoints", cwhere);
    if (ckpts.kind != JValue::Kind::kArray || ckpts.Size() == 0) {
      Fail(cwhere, "checkpoints must be a non-empty array");
    }
    for (size_t i = 0; i < ckpts.Size(); i++) {
      const JValue& cj = ckpts.At(i, cwhere);
      const std::string rowwhere = cwhere + "[" + Dec(i) + "]";
      GoldenDoc::TargetCheckpoint ckpt;
      const JValue* name = cj.Find("name");
      ckpt.name = name != nullptr && name->kind == JValue::Kind::kString
                      ? name->text
                      : "ckpt" + Dec(i);
      ckpt.obs_word = JsonWord(cj.Must("obs_word", rowwhere), rowwhere);
      ckpt.target_index = static_cast<uint64_t>(
          cj.Must("target_index", rowwhere).Int(rowwhere));
      doc.coverage.checkpoints.push_back(ckpt);
    }
  }
  if (suite == "directed") {
    // The tail-race rule applies to every suite: the count comparison uses
    // the declared counts excluding the final TOHOST store event.
    doc.class_counts = load_counts("class_counts_excl_final");
  } else if (suite == "meta") {
    // Metamorphic golden declares class_counts including the final TOHOST store.
    auto store_it = doc.class_counts.find("store");
    if (store_it != doc.class_counts.end() && store_it->second > 0) {
      store_it->second -= 1;
    }
  }
  if (suite == "directed" || suite == "meta") {
    const JValue& txns = root.Must("txn_log", where);
    doc.txn_log.resize(txns.Size());
    for (size_t i = 0; i < txns.Size(); i++) {
      const JValue& t = txns.At(i, where);
      GoldenDoc::Txn& row = doc.txn_log[i];
      row.pc = JsonWord(t.Must("pc", where), where);
      row.we = static_cast<uint64_t>(t.Must("we", where).Int(where));
      row.addr = JsonWord(t.Must("addr", where), where);
      row.size = static_cast<uint64_t>(t.Must("size", where).Int(where));
      if (row.size != 1 && row.size != 2 && row.size != 4 && row.size != 8) {
        Fail(where, "GOLDEN_MEMORY_WIDTH_INVALID: expected 1/2/4/8 bytes");
      }
      row.wstrb = static_cast<uint64_t>(t.Must("wstrb", where).Int(where));
      row.wdata = JsonWord(t.Must("wdata", where), where);
      row.fault = static_cast<uint64_t>(t.Must("fault", where).Int(where));
      const uint64_t prebus = JsonWord(t.Must("prebus", where), where);
      if (prebus > 1 || (prebus != 0 && (row.we != 1 || row.fault != 1))) {
        Fail(where, "GOLDEN_REFUSAL_INVALID: only faulting stores are prebus");
      }
      row.prebus = prebus != 0;
    }
  }
  if (suite == "directed") {
    const JValue& events = root.Must("events", where);
    doc.events.resize(events.Size());
    for (size_t i = 0; i < events.Size(); i++) {
      const JValue& row = events.At(i, where);
      if (row.Size() != 15) Fail(where, "event rows carry 15 fields");
      std::array<uint64_t, 15>& values = doc.events[i];
      for (size_t f = 0; f < row.Size(); f++) {
        if (row.At(f, where).kind == JValue::Kind::kNull) {
          values[f] = UINT64_MAX;  // "no instruction bits" marker
        } else {
          values[f] = JsonWord(row.At(f, where), where);
        }
      }
    }
    const JValue* bins = root.Find("bins");
    if (bins != nullptr) {
      for (size_t i = 0; i < bins->Size(); i++) {
        const JValue& bj = bins->At(i, where);
        GoldenDoc::Bin bin;
        bin.kind = bj.Must("kind", where).Str(where);
        if (bin.kind == "gpr_final") {
          bin.reg = static_cast<uint32_t>(bj.Must("reg", where).Int(where));
          bin.value = JsonWord(bj.Must("value", where), where);
        } else if (bin.kind == "insn_eq") {
          bin.word = static_cast<uint32_t>(
              JsonWord(bj.Must("word", where), where));
          bin.count = static_cast<uint64_t>(bj.Must("count", where).Int(where));
        } else if (bin.kind == "trap_cause_eq") {
          bin.cause = static_cast<uint64_t>(
              bj.Must("cause", where).Int(where));
          bin.count = static_cast<uint64_t>(bj.Must("count", where).Int(where));
        } else if (bin.kind == "mem_load_eq" ||
                   bin.kind == "mem_store_eq") {
          bin.count = static_cast<uint64_t>(bj.Must("count", where).Int(where));
        } else if (bin.kind == "mmio_write_eq") {
          bin.addr = JsonWord(bj.Must("addr", where), where);
          bin.count = static_cast<uint64_t>(bj.Must("count", where).Int(where));
        } else if (bin.kind == "counter_min") {
          bin.counter = bj.Must("counter", where).Str(where);
          bin.min_value =
              static_cast<uint64_t>(bj.Must("value", where).Int(where));
        } else {
          Fail(where, "unknown bin kind " + bin.kind);
        }
        doc.bins.push_back(bin);
      }
    }
  }
  return doc;
}

// ------------------------------------------------------------- per case

struct CaseVerdict {
  bool ok = false;
  std::string detail;
  std::string status;  // PASS / FAIL / TIMEOUT / STALL
};

std::string BytesToHex(mosaic::MemoryModel* mem, uint64_t address,
                       size_t length, const std::string& where) {
  static const char* kDigits = "0123456789abcdef";
  std::string out;
  for (size_t i = 0; i < length; i++) {
    uint64_t got = 0;
    if (mem->Read(address + i, 1, &got) != mosaic::AccessStatus::kOk) {
      Fail(where, "byte read at " + U64(address + i) + " faulted");
    }
    out.push_back(kDigits[(got >> 4) & 0xF]);
    out.push_back(kDigits[got & 0xF]);
  }
  return out;
}

uint64_t ReadWord(mosaic::MemoryModel* mem, uint64_t address,
                  const std::string& where) {
  uint64_t value = 0;
  if (mem->Read(address, 8, &value) != mosaic::AccessStatus::kOk) {
    Fail(where, "word read at " + U64(address) + " faulted");
  }
  return value;
}

// The consumer shares the oracle's exact taxonomy so per-class counts are a
// comparison, not a re-derivation.
std::string InsnClass(uint32_t word) {
  const uint32_t opcode = word & 0x7F;
  const uint32_t f3 = (word >> 12) & 7;
  const uint32_t f7 = (word >> 25) & 0x7F;
  if (opcode == 0x33) return f7 == 1 ? "muldiv" : "alu_rr";
  if (opcode == 0x3B) return f7 == 1 ? "muldiv" : "alu_w";
  if (opcode == 0x1B) return "alu_w";
  if (opcode == 0x13) return (f3 == 1 || f3 == 5) ? "shift" : "alu_ri";
  if (opcode == 0x37) return "lui";
  if (opcode == 0x17) return "auipc";
  if (opcode == 0x63) return "branch";
  if (opcode == 0x6F) return "jal";
  if (opcode == 0x67) return "jalr";
  if (opcode == 0x03) return "load";
  if (opcode == 0x23) return "store";
  if (opcode == 0x73) return f3 == 0 ? "system" : "csr";
  return "other";
}

// Counting helpers cover only the first `usable_count` events: the caller
// accounts for the final TOHOST store (whose sampling races the run end)
// without copying the retire vector.
std::map<std::string, uint64_t> CountClasses(
    const std::vector<ObservedEvent>& events, size_t usable_count) {
  if (usable_count > events.size()) usable_count = events.size();
  std::map<std::string, uint64_t> counts;
  for (size_t i = 0; i < usable_count; i++) {
    if (events[i].trap && events[i].cause == 1) {
      counts["fetch_fault"] += 1;
    } else {
      counts[InsnClass(events[i].insn)] += 1;
    }
  }
  return counts;
}

std::map<std::string, uint64_t> CountCauses(
    const std::vector<ObservedEvent>& events, size_t usable_count) {
  if (usable_count > events.size()) usable_count = events.size();
  std::map<std::string, uint64_t> counts;
  for (size_t i = 0; i < usable_count; i++) {
    if (events[i].trap) counts["cause_" + Dec(events[i].cause)] += 1;
  }
  return counts;
}

// Reconstruct the committed GPR file from the observed retire stream (the
// last architectural writer of each register wins).
std::array<uint64_t, 32> ReconstructRegs(
    const std::vector<ObservedEvent>& events) {
  std::array<uint64_t, 32> regs = {};
  for (const ObservedEvent& e : events) {
    if (e.trap) continue;
    if (e.reg_we && e.rd != 0) regs[e.rd] = e.value;
  }
  return regs;
}

bool HexToBytes(const std::string& hex, std::vector<uint8_t>* out) {
  if (hex.size() % 2 != 0) return false;
  out->clear();
  for (size_t i = 0; i < hex.size(); i += 2) {
    auto digit = [](char c) -> int {
      if (c >= '0' && c <= '9') return c - '0';
      if (c >= 'a' && c <= 'f') return c - 'a' + 10;
      if (c >= 'A' && c <= 'F') return c - 'A' + 10;
      return -1;
    };
    const int hi = digit(hex[i]);
    const int lo = digit(hex[i + 1]);
    if (hi < 0 || lo < 0) return false;
    out->push_back(static_cast<uint8_t>((hi << 4) | lo));
  }
  return true;
}

// Checks shared by every suite: exit protocol, RAM windows, signature words.
void CheckCommon(const Instance& inst, const GoldenDoc& golden,
                 mosaic::MemoryModel* mem, const Outcome& out,
                 std::vector<std::string>* problems) {
  const std::string where = inst.case_id;
  if (!out.finished || !out.passed || out.tohost != 1) {
    problems->push_back("protocol: TOHOST=" + U64(out.tohost) +
                        " finished=" + (out.finished ? "1" : "0"));
    return;
  }
  if (out.commit_counter < golden.boot_dynamic + golden.body_dynamic) {
    problems->push_back(
        "commit counter " + Dec(out.commit_counter) +
        " is below the declared boot+body dynamic minimum " +
        Dec(golden.boot_dynamic + golden.body_dynamic));
  }
  const std::string& uart = mem->uart_output();
  bool uart_matches = uart.size() * 2 == golden.uart_hex.size();
  static const char kHex[] = "0123456789abcdef";
  for (size_t i = 0; uart_matches && i < uart.size(); ++i) {
    const unsigned byte = static_cast<unsigned char>(uart[i]);
    uart_matches = golden.uart_hex[2 * i] == kHex[byte >> 4] &&
                   golden.uart_hex[2 * i + 1] == kHex[byte & 15];
  }
  if (!uart_matches) {
    problems->push_back("UART_BYTE_SEQUENCE_MISMATCH: actual device bytes "
                        "differ from the independent oracle");
  }
  if (BytesToHex(mem, kObsBase, kObsBytes, where) != golden.obs_hex) {
    problems->push_back("observation window bytes differ from the golden");
  }
  if (golden.ledger_used > 0) {
    if (BytesToHex(mem, kLedgerBase,
                   static_cast<size_t>(golden.ledger_used) * kLedgerSlotBytes,
                   where) != golden.ledger_hex) {
      problems->push_back("ledger slot bytes differ from the golden");
    }
  }
  const uint64_t ledger_count = ReadWord(mem, kLedgerCount, where);
  if (ledger_count != static_cast<uint64_t>(golden.ledger_used)) {
    problems->push_back("ledger count " + Dec(ledger_count) +
                        " disagrees with the golden " +
                        Dec(static_cast<uint64_t>(golden.ledger_used)));
  }
  if (BytesToHex(mem, kGuardLo, kGuardBytes, where) != golden.guard_lo_hex ||
      BytesToHex(mem, kGuardHi, kGuardBytes, where) != golden.guard_hi_hex) {
    problems->push_back("a guard region is not zero: a stray store landed "
                        "in the data window");
  }
  for (int w = 0; w < kSignatureWords; w++) {
    const uint64_t got = ReadWord(mem, kSignatureBase + 8u * w, where);
    if (got != golden.sig[w]) {
      problems->push_back("sig" + Dec(w) + ": DUT " + U64(got) +
                          ", golden " + U64(golden.sig[w]));
    }
  }
}

// Directed: full per-instruction event equality with the recorded trace.
// The trace's last event is the TOHOST store; whether the core samples that
// event before the run ends is a race, so the comparison accepts a run that
// observed exactly one event fewer -- and only that one -- and any post-trace
// event must sit in the handler's park loop.
void CheckDirectedTrace(const Instance& inst, const GoldenDoc& golden,
                        const Outcome& out,
                        std::vector<std::string>* problems) {
  const std::vector<ObservedEvent>& observed = out.events;
  const size_t expected = golden.events.size();
  if (observed.size() > expected) {
    // Any event beyond the recorded trace must be the handler park loop.
    for (size_t i = expected; i < observed.size(); i++) {
      if (observed[i].pc != golden.park_pc) {
        problems->push_back(
            "the retire stream outran the reference: retire " +
            Dec(expected) + " at pc " + U64(observed[i].pc) +
            " has no counterpart in the recorded trace");
        return;
      }
    }
  }
  const size_t comparable = std::min(observed.size(), expected);
  static const char* kFieldNames[15] = {
      "pc", "insn", "reg_we", "rd", "value", "is_store", "store_addr",
      "store_data", "store_size", "csr_we", "csr_addr", "csr_value",
      "trap", "cause", "tval"};
  for (size_t i = 0; i < comparable; i++) {
    const std::array<uint64_t, 15>& want = golden.events[i];
    const ObservedEvent& got = observed[i];
    const uint64_t got_fields[15] = {
        got.pc,
        got.insn,
        static_cast<uint64_t>(got.reg_we),
        got.rd,
        got.value,
        static_cast<uint64_t>(got.is_store),
        got.store_addr,
        got.store_data,
        got.store_size,
        static_cast<uint64_t>(got.csr_we),
        got.csr_addr,
        got.csr_value,
        static_cast<uint64_t>(got.trap),
        got.cause,
        got.tval};
    const bool insn_present = want[1] != UINT64_MAX;
    for (int f = 0; f < 15; f++) {
      if (f == 1 && !insn_present) continue;  // fetch faults carry no bits
      if ((f == 6 || f == 7 || f == 8) && !got.is_store) continue;
      if ((f == 3 || f == 4) && !got.reg_we) continue;
      if ((f == 13 || f == 14) && !got.trap) continue;
      // A retire with no CSR write carries no valid csr_addr/csr_value on
      // the event bus: those fields are invalid payload there and are
      // ignored.  When a write did occur, csr_value is the architectural
      // post-state (the rd writeback of a CSR read stays the old value).
      if ((f == 10 || f == 11) && !got.csr_we) continue;
      uint64_t observed_field = got_fields[f];
      uint64_t expected_field = want[f];
      if (f == 7) {
        const uint64_t bytes = want[8];
        if (bytes != 1 && bytes != 2 && bytes != 4 && bytes != 8) {
          Fail("golden", "invalid architectural store width");
        }
        const uint64_t mask = bytes == 8 ? UINT64_MAX
                                        : (UINT64_C(1) << (8 * bytes)) - 1;
        observed_field &= mask;
        expected_field = (expected_field >> (8 * (want[6] & 7))) & mask;
      }
      if (observed_field != expected_field) {
        problems->push_back(
            "first difference at retire " + Dec(i) + " field " +
            kFieldNames[f] + ": expected " + U64(expected_field) + ", got " +
            U64(observed_field) + " (pc " + U64(got.pc) + ")");
        return;
      }
    }
    if (got.trap && got.reg_we) {
      problems->push_back("first difference at retire " + Dec(i) +
                          ": a trap event carries a register writeback");
      return;
    }
  }
  if (observed.size() + 1 == expected) {
    // The one unsampled event must be exactly the TOHOST store: the run
    // ended at the same boundary its retirement would have been sampled.
    return;
  }
  if (observed.size() + 1 < expected) {
    problems->push_back(
        "the run observed " + Dec(observed.size()) + " of " +
        Dec(expected) +
        " expected events; only the final TOHOST store may go unsampled");
  }
}

void CheckCounts(const Instance& inst, const GoldenDoc& golden,
                 const std::vector<ObservedEvent>& events,
                 size_t usable_count, std::vector<std::string>* problems) {
  std::map<std::string, uint64_t> observed_classes =
      CountClasses(events, usable_count);
  for (const auto& entry : golden.class_counts) {
    const uint64_t got = observed_classes[entry.first];
    if (got != entry.second) {
      problems->push_back("class count " + entry.first + ": observed " +
                          Dec(got) + ", declared " + Dec(entry.second));
    }
    observed_classes.erase(entry.first);
  }
  for (const auto& entry : observed_classes) {
    if (entry.second != 0) {
      problems->push_back("undeclared class events: " + entry.first + " x " +
                          Dec(entry.second));
    }
  }
  std::map<std::string, uint64_t> observed_causes =
      CountCauses(events, usable_count);
  for (const auto& entry : golden.cause_counts) {
    const uint64_t got = observed_causes[entry.first];
    if (got != entry.second) {
      problems->push_back("trap count " + entry.first + ": observed " +
                          Dec(got) + ", declared " + Dec(entry.second));
    }
    observed_causes.erase(entry.first);
  }
  for (const auto& entry : observed_causes) {
    if (entry.second != 0) {
      problems->push_back("undeclared trap " + entry.first + " x " +
                          Dec(entry.second));
    }
  }
}

void CheckTxnLog(const Instance& inst, const GoldenDoc& golden,
                 const FiniteDataMem* dmem,
                 std::vector<std::string>* problems) {
  // Loads issue in order; committed stores drain in order. Their mutual
  // interleaving is not ISA order, and PMA-rejected stores never reach the bus.
  const std::vector<FiniteDataMem::Txn>& txns = dmem->txns();
  std::array<size_t, 2> next = {};
  const auto advance = [&](size_t cursor, bool we) {
    while (cursor < golden.txn_log.size() &&
           ((golden.txn_log[cursor].we != 0) != we ||
            golden.txn_log[cursor].prebus)) {
      ++cursor;
    }
    return cursor;
  };
  for (size_t i = 0; i < txns.size(); ++i) {
    const FiniteDataMem::Txn& got = txns[i];
    if (got.killed) continue;  // Validated idempotent read; actual trap ended its ID.
    const size_t stream = got.we ? 1 : 0;
    const size_t index = advance(next[stream], got.we);
    if (index == golden.txn_log.size()) {
      problems->push_back("MEMORY_UNEXPECTED_REQUEST: " + Dec(i) +
                          " addr=" + U64(got.addr) +
                          " we=" + (got.we ? "1" : "0"));
      return;
    }
    const GoldenDoc::Txn& want = golden.txn_log[index];
    uint64_t data_mask = 0;
    if (got.we) {
      const uint64_t bytes = want.size == 8
                                 ? UINT64_MAX
                                 : (UINT64_C(1) << (8 * want.size)) - 1;
      data_mask = bytes << (8 * (want.addr & 7));
    }
    if (got.pc != want.pc || got.addr != want.addr || got.size != want.size ||
        got.fault != (want.fault != 0) ||
        (got.we && (got.wstrb != want.wstrb ||
                    ((got.wdata ^ want.wdata) & data_mask) != 0))) {
      problems->push_back("MEMORY_REQUEST_MISMATCH: bus " + Dec(i) +
                          " ISA pc=" + U64(want.pc) +
                          " addr=" + U64(got.addr) + "/" + U64(want.addr) +
                          " we=" + (got.we ? "1" : "0") +
                          " size=" + Dec(got.size) + "/" + Dec(want.size) +
                          " wstrb=" + Dec(got.wstrb) + "/" + Dec(want.wstrb) +
                          " wdata=" + U64(got.wdata) + "/" + U64(want.wdata) +
                          " fault=" + (got.fault ? "1" : "0") + "/" +
                          Dec(want.fault));
      return;
    }
    next[stream] = index + 1;
  }
  for (size_t stream = 0; stream < next.size(); ++stream) {
    const size_t index = advance(next[stream], stream != 0);
    if (index != golden.txn_log.size()) {
      const GoldenDoc::Txn& want = golden.txn_log[index];
      problems->push_back("MEMORY_MISSING_REQUEST: ISA pc=" + U64(want.pc) +
                          " addr=" + U64(want.addr) +
                          " we=" + (stream ? "1" : "0"));
      return;
    }
  }
}

void CheckBins(const Instance& inst, const GoldenDoc& golden,
               const Outcome& out, const FiniteDataMem* dmem,
               std::vector<std::string>* problems) {
  const auto in_case = [&](const ObservedEvent& e) {
    return e.pc >= golden.case_begin && e.pc < golden.case_end;
  };
  uint64_t loads = 0;
  uint64_t stores = 0;
  for (const ObservedEvent& e : out.events) {
    if (!in_case(e) || e.trap) continue;
    if ((e.insn & 0x7F) == 0x03) ++loads;
    if (e.is_store) ++stores;
  }
  std::array<uint64_t, 32> regs = ReconstructRegs(out.events);
  for (const GoldenDoc::Bin& bin : golden.bins) {
    if (bin.kind == "gpr_final") {
      if (regs.at(bin.reg) != bin.value) {
        problems->push_back("bin gpr_final x" + Dec(bin.reg) + ": observed " +
                            U64(regs.at(bin.reg)) + ", declared " +
                            U64(bin.value));
      }
    } else if (bin.kind == "insn_eq") {
      uint64_t got = 0;
      for (const ObservedEvent& e : out.events) {
        if (in_case(e) && e.insn == bin.word) ++got;
      }
      if (got != bin.count) {
        problems->push_back("bin insn_eq " + U64(bin.word) + ": observed " +
                            Dec(got) + ", declared " + Dec(bin.count));
      }
    } else if (bin.kind == "trap_cause_eq") {
      uint64_t got = 0;
      for (const ObservedEvent& e : out.events) {
        if ((in_case(e) || e.cause == 1) && e.trap && e.cause == bin.cause) ++got;
      }
      if (got != bin.count) {
        problems->push_back("bin trap_cause_eq " + Dec(bin.cause) +
                            ": observed " + Dec(got) + ", declared " +
                            Dec(bin.count));
      }
    } else if (bin.kind == "mem_load_eq") {
      if (loads != bin.count) {
        problems->push_back("bin mem_load_eq: observed " +
                            Dec(loads) + ", declared " +
                            Dec(bin.count));
      }
    } else if (bin.kind == "mem_store_eq") {
      if (stores != bin.count) {
        problems->push_back("bin mem_store_eq: observed " +
                            Dec(stores) + ", declared " +
                            Dec(bin.count));
      }
    } else if (bin.kind == "mmio_write_eq") {
      uint64_t got = 0;
      for (const FiniteDataMem::Txn& t : dmem->txns()) {
        if (t.we && t.addr == bin.addr) got += 1;
      }
      if (got != bin.count) {
        problems->push_back("bin mmio_write_eq " + U64(bin.addr) +
                            ": observed " + Dec(got) + ", declared " +
                            Dec(bin.count));
      }
    } else if (bin.kind == "counter_min") {
      uint64_t got = 0;
      if (bin.counter == "redirect") got = out.redirect_counter;
      else if (bin.counter == "recover") got = out.recovering_counter;
      else if (bin.counter == "illegal") got = out.illegal_counter;
      else if (bin.counter == "muldiv") got = out.muldiv_counter;
      else if (bin.counter == "wb_stale") got = out.wb_stale_counter;
      else if (bin.counter == "wb_dup") got = out.wb_dup_counter;
      else problems->push_back("bin counter_min names unknown counter " +
                               bin.counter);
      if (got < bin.min_value) {
        problems->push_back("bin counter_min " + bin.counter + ": observed " +
                            Dec(got) + ", required at least " +
                            Dec(bin.min_value));
      }
    }
  }
}

// Independent RV64IM/Zicsr register-field decode.  The corpus declares its
// dependency bins from the ISA model; this consumer re-derives sources and
// destinations from the DUT's observed instruction bits, never from the
// golden's numbers.
struct RegUse {
  bool rs1 = false;
  bool rs2 = false;
  bool writes_rd = false;
};

RegUse DecodeRegUse(uint32_t insn) {
  const uint32_t opcode = insn & 0x7F;
  const uint32_t f3 = (insn >> 12) & 7;
  RegUse use;
  switch (opcode) {
    case 0x33:  // R
    case 0x3B:  // R W-form
      use.rs1 = use.rs2 = use.writes_rd = true;
      break;
    case 0x63:  // branch
      use.rs1 = use.rs2 = true;
      break;
    case 0x23:  // store
      use.rs1 = use.rs2 = true;
      break;
    case 0x03:  // load
    case 0x13:  // op-imm
    case 0x1B:  // op-imm W-form
    case 0x67:  // jalr
      use.rs1 = use.writes_rd = true;
      break;
    case 0x37:  // lui
    case 0x17:  // auipc
    case 0x6F:  // jal
      use.writes_rd = true;
      break;
    case 0x73:  // system / Zicsr
      if (f3 != 0) {
        // csrrw/csrrs/csrrc read rs1; the immediate forms read the 5-bit
        // zimm field, which is not a register.  Every form writes rd.
        use.rs1 = f3 <= 3;
        use.writes_rd = true;
      }
      break;
    default:  // fence/fence.i and anything outside the profile: no GPR use
      break;
  }
  return use;
}

// Verify the corpus's declared target coverage against what the core
// actually retired.  Everything here is derived from observation and then
// compared with the frozen metadata; a missing or unobserved bin fails even
// when the aggregate class/cause counts agree.
void CheckTargetCoverage(const Instance& inst, const GoldenDoc& golden,
                         const Outcome& out,
                         std::vector<std::string>* problems) {
  (void)inst;  // the caller prefixes every problem with the case id
  const GoldenDoc::Coverage& cov = golden.coverage;
  if (!cov.present) {
    problems->push_back("coverage: the golden declares no target coverage");
    return;
  }
  if (cov.target_count != kRandomTargetCount) {
    problems->push_back(
        "coverage target_count: declared " + Dec(cov.target_count) +
        ", the frozen denominator is " + Dec(kRandomTargetCount));
    return;
  }
  if (cov.target_trace.size() != cov.target_count) {
    problems->push_back("coverage target_trace: " +
                        Dec(cov.target_trace.size()) + " rows for " +
                        Dec(cov.target_count) + " declared targets");
    return;
  }
  // The complete target-slot inventory: distinct, covering every trace row,
  // with no row outside it.
  std::map<uint64_t, bool> slot;
  for (const uint64_t pc : cov.target_pcs) {
    if (slot.find(pc) != slot.end()) {
      problems->push_back("coverage target_pcs: duplicate entry " + U64(pc));
      return;
    }
    slot[pc] = false;
  }
  for (const auto& row : cov.target_trace) {
    auto found = slot.find(row.first);
    if (found == slot.end()) {
      problems->push_back("coverage target_trace: retire pc " + U64(row.first) +
                          " is not in the declared target-slot inventory");
      return;
    }
    found->second = true;
  }
  for (const auto& entry : slot) {
    if (!entry.second) {
      problems->push_back("coverage target_pcs: declared slot " +
                          U64(entry.first) + " never executes in the trace");
      return;
    }
  }

  // Filter the observed retire stream by the declared inventory.  This is
  // the actual target count, not a retired-count or aggregate substitute.
  std::vector<const ObservedEvent*> observed;
  observed.reserve(cov.target_trace.size());
  for (const ObservedEvent& e : out.events) {
    if (slot.find(e.pc) != slot.end()) observed.push_back(&e);
  }
  if (observed.size() != cov.target_count) {
    problems->push_back("coverage target executions: observed " +
                        Dec(observed.size()) + ", declared " +
                        Dec(cov.target_count));
    return;
  }

  // Ordered trace equality: the corpus executed meaningful targets in this
  // order; the core must retire them in the same order with the same bits.
  for (size_t i = 0; i < cov.target_trace.size(); i++) {
    const auto& want = cov.target_trace[i];
    const ObservedEvent& got = *observed[i];
    if (got.pc != want.first) {
      problems->push_back("coverage target trace[" + Dec(i) +
                          "]: observed pc " + U64(got.pc) + ", declared " +
                          U64(want.first));
      return;
    }
    if (want.second != GoldenDoc::Coverage::kNoInsnBits) {
      if (!got.has_insn) {
        problems->push_back("coverage target trace[" + Dec(i) + "] at pc " +
                            U64(got.pc) +
                            ": retired without instruction bits");
        return;
      }
      if (got.insn != want.second) {
        problems->push_back("coverage target trace[" + Dec(i) + "] at pc " +
                            U64(got.pc) + ": observed insn " + U64(got.insn) +
                            ", declared " + U64(want.second));
        return;
      }
    }
  }

  // Dependency bins, re-derived: walk the observed targets in order, decode
  // sources/destinations, and measure RAW def-use distance in executed
  // target steps.  Distance is relative to the target trace only; defs
  // before the first target are unknown to both sides by construction.
  uint64_t raw_pairs = 0;
  bool have_min = false;
  uint64_t min_distance = 0;
  std::map<uint32_t, size_t> last_def;
  for (size_t t = 0; t < observed.size(); t++) {
    const ObservedEvent& e = *observed[t];
    const uint32_t rs1 = (e.insn >> 15) & 0x1F;
    const uint32_t rs2 = (e.insn >> 20) & 0x1F;
    const uint32_t rd = (e.insn >> 7) & 0x1F;
    const RegUse use = DecodeRegUse(e.insn);
    if (use.rs1 && rs1 != 0) {
      auto def = last_def.find(rs1);
      if (def != last_def.end()) {
        raw_pairs += 1;
        const uint64_t distance = t - def->second;
        if (!have_min || distance < min_distance) {
          have_min = true;
          min_distance = distance;
        }
      }
    }
    if (use.rs2 && rs2 != 0) {
      auto def = last_def.find(rs2);
      if (def != last_def.end()) {
        raw_pairs += 1;
        const uint64_t distance = t - def->second;
        if (!have_min || distance < min_distance) {
          have_min = true;
          min_distance = distance;
        }
      }
    }
    // A def exists only where the event actually wrote back: x0 never
    // holds a value and a trapping slot (faulting load, illegal word)
    // architecturally writes nothing, though its operand reads still
    // count as uses above.
    if (use.writes_rd && rd != 0 && e.reg_we) last_def[rd] = t;
  }
  if (raw_pairs != cov.raw_pairs) {
    problems->push_back("coverage raw_pairs: observed " + Dec(raw_pairs) +
                        ", declared " + Dec(cov.raw_pairs));
    return;
  }
  if (have_min != cov.has_min_distance ||
      (have_min && min_distance != cov.min_def_use_distance)) {
    problems->push_back("coverage min_def_use_distance: observed " +
                        (have_min ? Dec(min_distance) : std::string("none")) +
                        ", declared " +
                        (cov.has_min_distance
                             ? Dec(cov.min_def_use_distance)
                             : std::string("none")));
    return;
  }

  // Required exception bins: an unobserved required cause fails even when
  // the declared cause counts happen to match the observation.
  {
    std::map<uint64_t, uint64_t> seen_causes;
    for (const ObservedEvent& e : out.events) {
      if (e.trap) seen_causes[e.cause] += 1;
    }
    for (const auto& bin : cov.required_causes) {
      const uint64_t got = seen_causes[bin.first];
      if (got < bin.second) {
        problems->push_back("coverage required cause " + Dec(bin.first) +
                            ": observed " + Dec(got) + ", required at least " +
                            Dec(bin.second));
        return;
      }
    }
  }

  // Checkpoint landmarks: each fold's observation write must be observed
  // exactly once, positioned after exactly the declared number of executed
  // targets (setup and handler stay outside the target count).
  for (const GoldenDoc::TargetCheckpoint& ckpt : cov.checkpoints) {
    size_t stores = 0;
    auto store_pos = out.events.end();
    for (auto it = out.events.begin(); it != out.events.end(); ++it) {
      if (it->is_store && it->store_addr == kObsBase + 8 * ckpt.obs_word) {
        stores += 1;
        store_pos = it;
      }
    }
    if (stores != 1 || store_pos == out.events.end()) {
      problems->push_back("coverage checkpoint " + ckpt.name + " (obs word " +
                          U64(ckpt.obs_word) + "): observed " +
                          Dec(stores) + " observation writes, expected 1");
      return;
    }
    size_t targets_before = 0;
    for (auto it = out.events.begin(); it != store_pos; ++it) {
      if (slot.find(it->pc) != slot.end()) targets_before += 1;
    }
    if (targets_before != ckpt.target_index) {
      problems->push_back("coverage checkpoint " + ckpt.name +
                          ": fired after " + Dec(targets_before) +
                          " target executions, declared " +
                          Dec(ckpt.target_index));
      return;
    }
  }
}

void CheckMetaRetireStreamEq(const std::vector<ObservedEvent>& ref,
                             size_t ref_usable,
                             const std::vector<ObservedEvent>& got,
                             size_t got_usable,
                             const std::string& sched_name,
                             std::vector<std::string>* problems) {
  if (got_usable != ref_usable) {
    problems->push_back("metamorphic schedule " + sched_name +
                        " usable retire count " + Dec(got_usable) +
                        " != fixed schedule " + Dec(ref_usable));
    return;
  }
  for (size_t i = 0; i < ref_usable; ++i) {
    const ObservedEvent& a = ref[i];
    const ObservedEvent& b = got[i];
    if (a.pc != b.pc || a.insn != b.insn || a.reg_we != b.reg_we ||
        (a.reg_we && (a.rd != b.rd || a.value != b.value)) ||
        a.is_store != b.is_store ||
        (a.is_store && (a.store_addr != b.store_addr ||
                        a.store_size != b.store_size)) ||
        a.csr_we != b.csr_we ||
        (a.csr_we && (a.csr_addr != b.csr_addr ||
                      a.csr_value != b.csr_value)) ||
        a.trap != b.trap ||
        (a.trap && (a.cause != b.cause || a.tval != b.tval))) {
      problems->push_back("metamorphic schedule " + sched_name +
                          " diverged at retire " + Dec(i) + " pc=" +
                          U64(b.pc) + " (ref pc=" + U64(a.pc) + ")");
      return;
    }
    if (a.is_store) {
      const uint64_t bytes = a.store_size;
      const uint64_t mask = bytes >= 8 ? UINT64_MAX
                                       : ((UINT64_C(1) << (8 * bytes)) - 1);
      if ((a.store_data & mask) != (b.store_data & mask)) {
        problems->push_back("metamorphic schedule " + sched_name +
                            " store_data diverged at retire " + Dec(i) +
                            " pc=" + U64(b.pc));
        return;
      }
    }
  }
}

// -------------------------------------------------------------------- main

struct FiniteArgs {
  std::string finite_dir;
  std::string cases;
  int schedule_override = -1;
  std::string export_ref;
};

}  // namespace

int main(int argc, char** argv) {
  FiniteArgs finite;
  std::vector<char*> filtered;
  filtered.push_back(argv[0]);
  for (int i = 1; i < argc; ++i) {
    const std::string flag = argv[i];
    const bool has_value = (i + 1) < argc;
    if (flag == "--finite-dir" && has_value) {
      finite.finite_dir = argv[++i];
    } else if (flag == "--finite-case" && has_value) {
      finite.cases = argv[++i];
    } else if (flag == "--finite-schedule" && has_value) {
      finite.schedule_override = std::atoi(argv[++i]);
    } else if (flag == "--finite-export-ref" && has_value) {
      finite.export_ref = argv[++i];
    } else {
      filtered.push_back(argv[i]);
      if (has_value && (flag == "--case" || flag == "--out" ||
                        flag == "--image" || flag == "--expect" ||
                        flag == "--seed" || flag == "--max-cycles")) {
        filtered.push_back(argv[++i]);
      }
    }
  }

  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(static_cast<int>(filtered.size()),
                              filtered.data(), &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  const std::string suite =
      options.case_id == "p0.finite_directed"
          ? "directed"
          : (options.case_id == "p0.finite_random"
                 ? "random"
                 : (options.case_id == "p0.finite_metamorphic"
                        ? "meta"
                        : std::string()));
  if (suite.empty()) {
    std::fprintf(stderr,
                 "%s: this binary runs CASE=p0.finite_directed, "
                 "CASE=p0.finite_random, or CASE=p0.finite_metamorphic\n",
                 options.case_id.c_str());
    return mosaic::kExitUsage;
  }

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") +
                                Verilated::productVersion());
  Vmosaic_core_tb dut;

  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    const Geometry geometry = ReadGeometry(&dut);
    const std::string repo = FindRepoRoot();

    if (geometry.xlen != 64) Fail("geometry", "the profile is not 64-bit");
    if (geometry.rob_entries == 0 || geometry.rob_index_w == 0 ||
        geometry.rob_gen_w == 0 ||
        geometry.rob_index_w + geometry.rob_gen_w >= sizeof(size_t) * 8 ||
        geometry.retire_id_w < geometry.prf_tag_w + geometry.rob_gen_w) {
      Fail("geometry", "MEMORY_ID_GEOMETRY_INVALID: cannot observe full ROB lifetime");
    }
    if (geometry.reset_vector != 0x80000000ull) {
      Fail("geometry", "the reset vector is not the corpus link base: " +
                           U64(geometry.reset_vector));
    }

    const std::string finite_dir =
        finite.finite_dir.empty()
            ? (repo + "/tests/programs/p0_finite/generated")
            : finite.finite_dir;
    const std::string build_dir = finite_dir + "/build";

    std::printf("CASE %s -- p0 finite corpora on the out-of-order core\n",
                options.case_id.c_str());
    std::printf("  reset vector %s, TOHOST %s, corpus dir %s\n",
                U64(geometry.reset_vector).c_str(),
                U64(0x80001000ull).c_str(), finite_dir.c_str());

    // ---- 1. the oracle must agree with the recorded documents before
    // anything runs.
    const std::string oracle_cmd =
        "python3 " + repo + "/tools/host_oracle.py --all --p0-finite "
        "--finite-dir " + finite_dir + " 2>&1";
    std::FILE* pipe = popen(oracle_cmd.c_str(), "r");
    if (pipe == nullptr) Fail("oracle", "cannot run the oracle subprocess");
    std::string oracle_output;
    char chunk[4096];
    size_t got;
    while ((got = std::fread(chunk, 1, sizeof(chunk), pipe)) > 0) {
      oracle_output.append(chunk, got);
    }
    const int oracle_status = pclose(pipe);
    if (oracle_status != 0) {
      std::string tail = oracle_output;
      if (tail.size() > 400) tail = tail.substr(tail.size() - 400);
      Fail("oracle", "`host_oracle.py --all --p0-finite` exited " +
                         Dec(static_cast<uint64_t>(oracle_status)) +
                         ":\n" + tail);
    }

    // ---- 2. the three suite manifests are the denominator: 256 directed +
    // 1000 random + 64 metamorphic inputs = the 1320-instance corpus.  This
    // binary runs only its own suite, but every integrity check below
    // covers the whole finite set.
    std::vector<Instance> manifest;
    LoadManifestRows(finite_dir + "/" + suite + "/manifest.json",
                     SuiteDocId(suite), suite, SuiteRows(suite), &manifest);
    std::vector<Instance> corpus = manifest;
    for (const char* other : {"directed", "random", "meta"}) {
      if (other == suite) continue;
      LoadManifestRows(finite_dir + "/" + other + "/manifest.json",
                       SuiteDocId(other), other, SuiteRows(other), &corpus);
    }
    {
      std::map<std::string, std::string> case_owner;
      std::map<std::string, std::string> elf_owner;
      std::map<std::string, std::string> golden_owner;
      for (const Instance& inst : corpus) {
        if (!case_owner.emplace(inst.case_id, inst.suite).second) {
          Fail("manifest", "duplicate case id across suites: " +
                               inst.case_id);
        }
        if (!elf_owner.emplace(inst.elf, inst.suite).second) {
          Fail("manifest", "duplicate ELF path across suites: " + inst.elf);
        }
        if (!golden_owner.emplace(inst.golden, inst.suite).second) {
          Fail("manifest",
               "duplicate golden path across suites: " + inst.golden);
        }
      }
      if (corpus.size() != 1320) {
        Fail("manifest", "the finite corpus names " + Dec(corpus.size()) +
                             " instances; the frozen denominator is 1320");
      }
    }

    // ---- 3. the build directory must contain exactly the corpus's ELFs:
    // no stale file, no missing instance, no duplicate, in any suite.
    std::map<std::string, bool> elf_expected;
    for (const Instance& inst : corpus) elf_expected[inst.elf] = false;
    DIR* dir = opendir(build_dir.c_str());
    if (dir == nullptr) {
      Fail("build", "cannot open " + build_dir +
                        "; build with `make -C " + finite_dir + " all`");
    }
    struct dirent* entry;
    while ((entry = readdir(dir)) != nullptr) {
      const std::string name = entry->d_name;
      if (name.size() <= 4 ||
          name.compare(name.size() - 4, 4, ".elf") != 0) {
        continue;
      }
      const std::string rel = "build/" + name;
      auto it = elf_expected.find(rel);
      if (it == elf_expected.end()) {
        closedir(dir);
        Fail("build", "stale instance: " + rel +
                          " is in the build directory but names no manifest "
                          "row");
      }
      if (it->second) {
        closedir(dir);
        Fail("build", "duplicate instance file " + rel);
      }
      it->second = true;
    }
    closedir(dir);
    for (const auto& item : elf_expected) {
      if (!item.second) {
        Fail("build", "missing instance: the manifest names " + item.first +
                          " but it is not in the build directory");
      }
    }

    // ---- 4. build provenance for the WHOLE 1320-instance corpus: every
    // ELF/source/golden is re-hashed and matched against its stamped entry
    // -- identity and paths included -- before any execution subset is
    // chosen.  Duplicate, missing and extra entries are all failures.
    std::map<std::string, BuildEntry> build_entries;
    {
      const std::string buildmanifest_path =
          build_dir + "/buildmanifest.json";
      const std::string where = "buildmanifest";
      std::string text;
      if (!ReadFile(buildmanifest_path, &text)) {
        Fail(where,
             "cannot read " + buildmanifest_path +
                 "; build with `make -C " + finite_dir + " all`");
      }
      JParser parser(text);
      const JValue root = parser.Parse(buildmanifest_path);
      const long long count =
          root.Must("instance_count", where).Int(where);
      const JValue& rows = root.Must("entries", where);
      // 256 directed + 1000 random + 64 metamorphic inputs.
      if (count != 1320 || static_cast<long long>(rows.Size()) != 1320) {
        Fail(where, "buildmanifest declares " +
                        Dec(static_cast<uint64_t>(count)) +
                        " instance(s) with " + Dec(rows.Size()) +
                        " rows; the finite corpus stamps 1320");
      }
      for (size_t i = 0; i < rows.Size(); i++) {
        const JValue& row = rows.At(i, where);
        BuildEntry be;
        be.case_id = row.Must("case_id", where).Str(where);
        be.suite = row.Must("suite", where).Str(where);
        be.elf = row.Must("elf", where).Str(where);
        be.elf_sha256 = row.Must("elf_sha256", where).Str(where);
        be.source = row.Must("source", where).Str(where);
        be.source_sha256 = row.Must("source_sha256", where).Str(where);
        be.golden = row.Must("golden", where).Str(where);
        if (build_entries.count(be.elf) != 0) {
          Fail(where, "duplicate build entry for " + be.elf);
        }
        build_entries[be.elf] = be;
      }
      // Entry <-> manifest row identity: every entry names exactly one row
      // with the same id, suite, source and golden; every row has an entry.
      std::map<std::string, const Instance*> row_by_elf;
      for (const Instance& inst : corpus) row_by_elf[inst.elf] = &inst;
      for (const auto& item : build_entries) {
        const BuildEntry& be = item.second;
        auto found = row_by_elf.find(be.elf);
        if (found == row_by_elf.end()) {
          Fail(where, "extra build entry: " + be.elf +
                          " names no manifest row");
        }
        const Instance& inst = *found->second;
        if (be.case_id != inst.case_id) {
          Fail(where, "build entry for " + be.elf + " names case " +
                          be.case_id + "; the manifest row names " +
                          inst.case_id);
        }
        if (be.suite != inst.suite) {
          Fail(where, "build entry for " + be.elf + " names suite " +
                          be.suite + "; the manifest row names " +
                          inst.suite);
        }
        if (be.source != inst.source) {
          Fail(where, "build entry for " + inst.case_id +
                          " names source " + be.source +
                          "; the manifest row names " + inst.source);
        }
        if (be.golden != inst.golden) {
          Fail(where, "build entry for " + inst.case_id +
                          " names golden " + be.golden +
                          "; the manifest row names " + inst.golden);
        }
        row_by_elf.erase(found);
      }
      if (!row_by_elf.empty()) {
        Fail(where, "missing build entry for " + row_by_elf.begin()->first);
      }
      // Full-denominator re-hash across all three suites, golden hashes
      // included: a stale or tampered file anywhere fails the run even when
      // its instance is not selected.
      for (const Instance& inst : corpus) {
        const std::string pwhere = "provenance:" + inst.case_id;
        const BuildEntry& be = build_entries.at(inst.elf);
        if (Sha256File(finite_dir + "/" + inst.elf, pwhere) !=
            be.elf_sha256) {
          Fail(pwhere, "stale instance: " + inst.elf +
                           " does not match the stamped ELF hash");
        }
        if (Sha256File(finite_dir + "/" + inst.source, pwhere) !=
            be.source_sha256) {
          Fail(pwhere, "stale build: " + inst.source +
                           " changed after the build was stamped");
        }
        if (Sha256File(finite_dir + "/" + inst.source, pwhere) !=
            inst.source_sha256) {
          Fail(pwhere, "stale record: " + inst.source +
                           " does not match the recorded manifest hash");
        }
        if (Sha256File(finite_dir + "/" + inst.golden, pwhere) !=
            inst.golden_sha256) {
          Fail(pwhere, "stale record: " + inst.golden +
                           " does not match the recorded golden hash");
        }
      }
    }

    // ---- 5. selection: a subset only through --finite-case.  It limits
    // the DUT runs below; the integrity checks above always cover all 1320.
    std::vector<Instance> selected;
    if (!finite.cases.empty()) {
      std::map<std::string, bool> wanted;
      for (const std::string& name : SplitList(finite.cases)) {
        wanted[name] = true;
      }
      for (const Instance& inst : manifest) {
        if (wanted.count(inst.case_id) != 0) selected.push_back(inst);
      }
      if (selected.size() != wanted.size()) {
        Fail("selection", "--finite-case names an instance no manifest row "
                          "matches");
      }
    } else {
      selected = manifest;
    }

    // ---- 6. calibration export: metadata only, never a claim.
    if (!finite.export_ref.empty()) {
      for (const Instance& inst : selected) {
        const std::string golden_path = finite_dir + "/" + inst.golden;
        std::string golden_text;
        if (!ReadFile(golden_path, &golden_text)) {
          Fail("export", "cannot read " + golden_path);
        }
        std::string out_path = finite.export_ref + "/" + inst.case_id +
                               ".ref.json";
        std::ostringstream out;
        out << "{\n"
            << "  \"calibration_bundle_schema\": 1,\n"
            << "  \"case_id\": \"" << inst.case_id << "\",\n"
            << "  \"suite\": \"" << inst.suite << "\",\n"
            << "  \"elf\": \"" << inst.elf << "\",\n"
            << "  \"elf_sha256\": \""
            << Sha256File(finite_dir + "/" + inst.elf, "export") << "\",\n"
            << "  \"golden\": \"" << inst.golden << "\",\n"
            << "  \"entry_protocol\": \"reset vector 0x80000000, TOHOST "
               "0x80001000 == 1 ends the run as PASS\",\n"
            << "  \"event_fields\": [\"pc\", \"insn\", \"reg_we\", \"rd\", "
               "\"value\", \"is_store\", \"store_addr\", \"store_data\", "
               "\"store_size\", \"csr_we\", "
               "\"csr_addr\", \"csr_value\", \"trap\", \"cause\", "
               "\"tval\"],\n"
            << "  \"budget_cycles\": " << inst.budget_cycles << ",\n"
            << "  \"budget_retires\": " << inst.budget_retires << ",\n"
            << "  \"targets\": [\"nemu\", \"sail\", \"spike\"],\n"
            << "  \"calibrated\": false,\n"
            << "  \"calibrated_by\": null,\n"
            << "  \"note\": \"inputs and expected results for an "
               "INDEPENDENT reference-model calibration; this bundle does "
               "not claim any calibration has run\"\n"
            << "}\n";
        std::ofstream handle(out_path, std::ios::binary);
        if (!handle) Fail("export", "cannot write " + out_path);
        handle << out.str();
      }
      std::printf("  exported %zu reference bundles to %s\n",
                  selected.size(), finite.export_ref.c_str());
      return reporter.Finish(
          "PASS", "exported " + Dec(selected.size()) +
                      " finite reference bundles; no DUT run requested");
    }

    // ---- 7. run the selected instances on the core.
    Runner runner(&dut);
    runner.Configure(geometry);
    int passed = 0;
    int ran = 0;
    std::ostringstream records;

    for (const Instance& inst : selected) {
      GoldenDoc golden = LoadGolden(finite_dir + "/" + inst.golden, suite);
      ProgImage image;
      std::string load_detail;
      if (!image.LoadElf(finite_dir + "/" + inst.elf, &load_detail)) {
        reporter.Check(false, inst.case_id + ": " + load_detail);
        std::printf("  FAIL %-28s %s\n", inst.case_id.c_str(),
                    load_detail.c_str());
        records << "{\"case_id\":\"" << inst.case_id
                << "\",\"status\":\"FAIL\",\"detail\":\"load refused\"}\n";
        continue;
      }
      image.Finalize();

      if (suite == "meta") {
        static const char* kSchedNames[4] = {"fixed", "local", "remote",
                                             "reconfigured"};
        int s_begin = 0;
        int s_end = 4;
        if (finite.schedule_override >= 0) {
          if (finite.schedule_override > 3) {
            Fail("schedule",
                 "--finite-schedule must name a declared schedule 0..3");
          }
          s_begin = finite.schedule_override;
          s_end = finite.schedule_override + 1;
        }
        ++ran;
        const uint64_t cycle_budget = options.max_cycles < inst.budget_cycles
                                          ? options.max_cycles
                                          : inst.budget_cycles;
        std::array<Outcome, 4> outs;
        std::array<size_t, 4> usable_counts = {};
        std::vector<std::string> problems;
        std::string status = "PASS";

        for (int s = s_begin; s < s_end; ++s) {
          const std::string sprefix = std::string(kSchedNames[s]) + ": ";
          mosaic::MemoryModel mem;
          std::string mem_detail;
          if (!mem.LoadImage(image.elf(), &mem_detail)) {
            problems.push_back(sprefix + mem_detail);
            status = "FAIL";
            break;
          }
          FiniteDataMem dmem(&mem, 1, 1,
                             geometry.rob_index_w + geometry.rob_gen_w);
          runner.SetFabricMode(s != 0, static_cast<uint8_t>(s));
          outs[s] = runner.Run(image, &mem, &dmem, cycle_budget);
          const Outcome& out = outs[s];

          std::vector<std::string> sched_problems;
          for (const std::string& problem : dmem.errors()) {
            sched_problems.push_back(problem);
          }
          for (const FiniteDataMem::Txn& request : dmem.txns()) {
            if (!request.matched && !request.killed) {
              sched_problems.push_back(
                  "MEMORY_UNMATCHED_LIFETIME: accepted request id=" +
                  U64(request.macro_id) + " never retired or trapped");
            }
          }
          if (!runner.standing_failures().empty()) {
            for (const std::string& text : runner.standing_failures()) {
              sched_problems.push_back("standing invariant: " + text);
            }
          }
          if (out.timed_out) {
            status = "TIMEOUT";
            sched_problems.push_back("timed out: " + out.stop_reason);
          } else if (out.stalled) {
            status = "STALL";
            sched_problems.push_back("stalled: " + out.stop_reason);
          } else {
            CheckCommon(inst, golden, &mem, out, &sched_problems);
            bool tail_store_observed = false;
            size_t usable_count = out.events.size();
            for (size_t i = 0; i < out.events.size(); ++i) {
              const ObservedEvent& e = out.events[i];
              if (!e.trap && e.is_store && e.store_addr == 0x80001000ull) {
                tail_store_observed = true;
                usable_count = i;
                if (e.pc != golden.tohost_store_pc) {
                  sched_problems.push_back(
                      "the sampled TOHOST store retired at pc " + U64(e.pc) +
                      ", declared " + U64(golden.tohost_store_pc));
                }
                for (size_t j = i + 1; j < out.events.size(); ++j) {
                  const ObservedEvent& tail = out.events[j];
                  if (tail.pc != golden.park_pc || tail.insn != 0x0000006fu ||
                      tail.trap || tail.reg_we || tail.is_store ||
                      tail.csr_we) {
                    sched_problems.push_back(
                        "unexpected post-TOHOST architectural event");
                    break;
                  }
                }
                break;
              }
            }
            usable_counts[s] = usable_count;
            CheckCounts(inst, golden, out.events, usable_count,
                        &sched_problems);
            CheckTxnLog(inst, golden, &dmem, &sched_problems);
            if (!tail_store_observed && out.finished &&
                out.events.size() + 1 <
                    golden.boot_dynamic + golden.body_dynamic) {
              sched_problems.push_back(
                  "the run observed too few retire events");
            }
            uint64_t handler_events = 0;
            for (size_t i = 0; i < usable_count; ++i) {
              const ObservedEvent& e = out.events[i];
              if (e.pc >= kHandlerBase && e.pc < kHandlerEnd) {
                handler_events += 1;
              }
            }
            if (tail_store_observed) ++handler_events;
            const uint64_t declared = golden.handler_dynamic;
            bool handler_ok = handler_events == declared;
            if (!handler_ok && handler_events + 1 == declared &&
                out.finished) {
              handler_ok = true;
            }
            if (!handler_ok) {
              sched_problems.push_back("handler dynamic events: observed " +
                                       Dec(handler_events) + ", declared " +
                                       Dec(declared));
            }
          }
          for (const std::string& p : sched_problems) {
            problems.push_back(sprefix + p);
          }
          if (!sched_problems.empty() && status == "PASS") status = "FAIL";
        }

        if (problems.empty() && s_begin == 0 && s_end == 4) {
          for (int s = 1; s < 4; ++s) {
            CheckMetaRetireStreamEq(outs[0].events, usable_counts[0],
                                    outs[s].events, usable_counts[s],
                                    kSchedNames[s], &problems);
          }
          if (outs[0].fab_grant_counter != 0) {
            problems.push_back("fixed schedule had non-zero fab_grant_counter");
          }
          if (outs[1].fab_grant_counter == 0 ||
              outs[2].fab_grant_counter == 0 ||
              outs[3].fab_grant_counter == 0) {
            problems.push_back(
                "dynamic metamorphic schedule had zero fab_grant_counter");
          }
          const bool local_vs_remote_diff =
              (outs[1].c0_alu_counter != outs[2].c0_alu_counter) ||
              (outs[1].c1_alu_counter != outs[2].c1_alu_counter) ||
              (outs[1].c0_br_counter != outs[2].c0_br_counter) ||
              (outs[1].c1_br_counter != outs[2].c1_br_counter) ||
              (outs[1].fab_bp_counter != outs[2].fab_bp_counter) ||
              (outs[1].cycles != outs[2].cycles);
          if (!local_vs_remote_diff) {
            problems.push_back(
                "local and remote schedules produced identical cluster "
                "execution and cycle profiles");
          }
          if (outs[3].fab_reconfig_counter == 0) {
            problems.push_back(
                "reconfigured schedule produced zero ownership transitions");
          }
          if (outs[0].fab_reconfig_counter != 0 ||
              outs[1].fab_reconfig_counter != 0 ||
              outs[2].fab_reconfig_counter != 0) {
            problems.push_back(
                "non-reconfigured schedule produced unexpected ownership "
                "transitions");
          }
          if (!problems.empty() && status == "PASS") status = "FAIL";
        }

        std::string first_difference;
        if (!problems.empty()) first_difference = problems[0];
        if (status == "PASS") {
          ++passed;
          reporter.Check(true, inst.case_id);
          std::printf(
              "  PASS %-28s fixed=%llu local=%llu remote=%llu reconf=%llu "
              "(reconfigs=%llu)\n",
              inst.case_id.c_str(),
              static_cast<unsigned long long>(outs[s_begin].cycles),
              static_cast<unsigned long long>(outs[s_end == 4 ? 1 : s_begin].cycles),
              static_cast<unsigned long long>(outs[s_end == 4 ? 2 : s_begin].cycles),
              static_cast<unsigned long long>(outs[s_end == 4 ? 3 : s_begin].cycles),
              static_cast<unsigned long long>(
                  outs[s_end == 4 ? 3 : s_begin].fab_reconfig_counter));
        } else {
          reporter.Check(false, inst.case_id + ": " + first_difference);
          std::printf("  %s %-28s %s\n", status.c_str(), inst.case_id.c_str(),
                      first_difference.c_str());
        }
        records << "{\"case_id\":\"" << inst.case_id << "\",\"status\":\""
                << status << "\",\"cycles_fixed\":"
                << static_cast<unsigned long long>(outs[s_begin].cycles)
                << ",\"cycles_local\":"
                << static_cast<unsigned long long>(
                       outs[s_end == 4 ? 1 : s_begin].cycles)
                << ",\"cycles_remote\":"
                << static_cast<unsigned long long>(
                       outs[s_end == 4 ? 2 : s_begin].cycles)
                << ",\"cycles_reconfigured\":"
                << static_cast<unsigned long long>(
                       outs[s_end == 4 ? 3 : s_begin].cycles)
                << ",\"reconfigs\":"
                << static_cast<unsigned long long>(
                       outs[s_end == 4 ? 3 : s_begin].fab_reconfig_counter)
                << ",\"events\":"
                << static_cast<unsigned long long>(outs[s_begin].events.size())
                << ",\"first_difference\":\""
                << (first_difference.empty() ? "" : first_difference) << "\"}\n";
        continue;
      }

      mosaic::MemoryModel mem;
      std::string mem_detail;
      if (!mem.LoadImage(image.elf(), &mem_detail)) {
        reporter.Check(false, inst.case_id + ": " + mem_detail);
        std::printf("  FAIL %-28s %s\n", inst.case_id.c_str(),
                    mem_detail.c_str());
        records << "{\"case_id\":\"" << inst.case_id
                << "\",\"status\":\"FAIL\",\"detail\":\"image refused\"}\n";
        continue;
      }

      int load_latency = 1;
      int store_latency = 1;
      if (suite == "random") {
        int schedule = inst.schedule;
        std::string note;
        if (finite.schedule_override >= 0) {
          if (finite.schedule_override > 3) {
            Fail("schedule", "--finite-schedule must name a declared "
                             "schedule 0..3");
          }
          schedule = finite.schedule_override;
          note = " (override)";
        }
        // The four declared schedules; the canonical rule is seed mod 4.
        static const int kLoadLat[4] = {1, 3, 1, 6};
        static const int kStoreLat[4] = {1, 1, 3, 6};
        load_latency = kLoadLat[schedule];
        store_latency = kStoreLat[schedule];
        (void)note;
      }
      FiniteDataMem dmem(&mem, load_latency, store_latency,
                         geometry.rob_index_w + geometry.rob_gen_w);

      ++ran;
      const uint64_t cycle_budget = options.max_cycles < inst.budget_cycles
                                        ? options.max_cycles
                                        : inst.budget_cycles;
      const Outcome out = runner.Run(image, &mem, &dmem, cycle_budget);

      std::vector<std::string> problems;
      for (const std::string& problem : dmem.errors()) problems.push_back(problem);
      for (const FiniteDataMem::Txn& request : dmem.txns()) {
        if (!request.matched && !request.killed) {
          problems.push_back("MEMORY_UNMATCHED_LIFETIME: accepted request id=" +
                             U64(request.macro_id) + " never retired or trapped");
        }
      }
      std::string status = "PASS";
      if (runner.standing_failures().size() > 0) {
        for (const std::string& text : runner.standing_failures()) {
          problems.push_back("standing invariant: " + text);
        }
      }
      if (out.timed_out) {
        status = "TIMEOUT";
        problems.push_back("timed out: " + out.stop_reason);
      } else if (out.stalled) {
        status = "STALL";
        problems.push_back("stalled: " + out.stop_reason);
      } else {
        CheckCommon(inst, golden, &mem, out, &problems);
        if (suite == "directed") {
          CheckDirectedTrace(inst, golden, out, &problems);
          // Countable events: the trace prefix minus the final TOHOST
          // store -- the same accounting the golden uses.  The tail is
          // excluded by index, never by copying the retire vector.
          const size_t trace = golden.events.size();
          const size_t usable_count =
              out.events.size() >= trace ? (trace >= 1 ? trace - 1 : 0)
                                         : out.events.size();
          CheckCounts(inst, golden, out.events, usable_count, &problems);
          CheckTxnLog(inst, golden, &dmem, &problems);
          CheckBins(inst, golden, out, &dmem, &problems);
          if (golden.class_counts.empty()) {
            problems.push_back("golden declares no class counts");
          }
        } else {
          // Random: tail-race-aware aggregate accounting, then the
          // declared target-coverage bins from actual observations.
          bool tail_store_observed = false;
          size_t usable_count = out.events.size();
          for (size_t i = 0; i < out.events.size(); ++i) {
            const ObservedEvent& e = out.events[i];
            if (!e.trap && e.is_store && e.store_addr == 0x80001000ull) {
              tail_store_observed = true;
              usable_count = i;
              if (e.pc != golden.tohost_store_pc) {
                problems.push_back("the sampled TOHOST store retired at pc " +
                                   U64(e.pc) + ", declared " +
                                   U64(golden.tohost_store_pc));
              }
              for (size_t j = i + 1; j < out.events.size(); ++j) {
                const ObservedEvent& tail = out.events[j];
                if (tail.pc != golden.park_pc || tail.insn != 0x0000006fu ||
                    tail.trap || tail.reg_we || tail.is_store || tail.csr_we) {
                  problems.push_back("unexpected post-TOHOST architectural event");
                  break;
                }
              }
              break;
            }
          }
          CheckCounts(inst, golden, out.events, usable_count, &problems);
          CheckTargetCoverage(inst, golden, out, &problems);
          if (dmem.live_load_count() != golden.load_txn_count) {
            problems.push_back("load transactions: observed " +
                               Dec(dmem.live_load_count()) + ", declared " +
                               Dec(golden.load_txn_count));
          }
          if (dmem.store_count() != golden.store_txn_count) {
            problems.push_back("store transactions: observed " +
                               Dec(dmem.store_count()) + ", declared " +
                               Dec(golden.store_txn_count));
          }
          if (!tail_store_observed && out.finished &&
              out.events.size() + 1 <
                  golden.boot_dynamic + golden.body_dynamic) {
            problems.push_back("the run observed too few retire events");
          }
          uint64_t handler_events = 0;
          for (size_t i = 0; i < usable_count; ++i) {
            const ObservedEvent& e = out.events[i];
            if (e.pc >= kHandlerBase && e.pc < kHandlerEnd) handler_events += 1;
          }
          if (tail_store_observed) ++handler_events;
          const uint64_t declared = golden.handler_dynamic;
          bool handler_ok = handler_events == declared;
          if (!handler_ok && handler_events + 1 == declared && out.finished) {
            // The final handler store event may go unsampled at the same
            // boundary the TOHOST write lands.
            handler_ok = true;
          }
          if (!handler_ok) {
            problems.push_back("handler dynamic events: observed " +
                               Dec(handler_events) + ", declared " +
                               Dec(declared));
          }
        }
        if (!problems.empty()) status = "FAIL";
      }

      std::string first_difference;
      if (!problems.empty()) first_difference = problems[0];
      if (status == "PASS") {
        ++passed;
        reporter.Check(true, inst.case_id);
        std::printf("  PASS %-28s cycles=%-8llu events=%-7llu\n",
                    inst.case_id.c_str(),
                    static_cast<unsigned long long>(out.cycles),
                    static_cast<unsigned long long>(out.events.size()));
      } else {
        reporter.Check(false, inst.case_id + ": " + first_difference);
        std::printf("  %s %-28s %s\n", status.c_str(),
                    inst.case_id.c_str(), first_difference.c_str());
        std::printf("  STATE commit=%u alloc=%u head=%016llx complete=%u "
                    "mepc=%016llx mcause=%llu mtval=%016llx\n",
                    dut.o_commit_o, dut.o_dbg_alloc_ctr_o,
                    static_cast<unsigned long long>(dut.o_dbg_head_pc_o),
                    static_cast<unsigned>(dut.o_dbg_head_complete_o),
                    static_cast<unsigned long long>(dut.o_csr_mepc_o),
                    static_cast<unsigned long long>(dut.o_csr_mcause_o),
                    static_cast<unsigned long long>(dut.o_csr_mtval_o));
        const auto print_event = [&out](size_t index) {
          const ObservedEvent& e = out.events[index];
          std::printf("  EVENT index=%zu cycle=%llu pc=%016llx insn=%08x "
                      "gpr=%u:x%u:%016llx store=%u:%016llx "
                      "csr=%u:%03x:%016llx trap=%u:%llu:%016llx\n",
                      index, static_cast<unsigned long long>(e.cycle),
                      static_cast<unsigned long long>(e.pc), e.insn,
                      static_cast<unsigned>(e.reg_we), e.rd,
                      static_cast<unsigned long long>(e.value),
                      static_cast<unsigned>(e.is_store),
                      static_cast<unsigned long long>(e.store_addr),
                      static_cast<unsigned>(e.csr_we), e.csr_addr,
                      static_cast<unsigned long long>(e.csr_value),
                      static_cast<unsigned>(e.trap),
                      static_cast<unsigned long long>(e.cause),
                      static_cast<unsigned long long>(e.tval));
        };
        const size_t first_end = out.events.size() < 32 ? out.events.size() : 32;
        for (size_t i = 0; i < first_end; ++i) print_event(i);
        const size_t tail_start = out.events.size() > 16
                                      ? out.events.size() - 16
                                      : 0;
        const size_t tail_begin = tail_start > first_end ? tail_start : first_end;
        for (size_t i = tail_begin; i < out.events.size(); ++i) print_event(i);
        // Preserve the first fault and its handler transition, rather than
        // only the tail of a recursively faulting run.
        for (size_t i = first_end; i < tail_begin; ++i) {
          if (!out.events[i].trap) continue;
          const size_t begin = i > first_end + 8 ? i - 8 : first_end;
          const size_t end = i + 96 < tail_begin ? i + 96 : tail_begin;
          for (size_t j = begin; j < end; ++j) print_event(j);
          break;
        }
      }
      records << "{\"case_id\":\"" << inst.case_id << "\",\"status\":\""
              << status << "\",\"cycles\":"
              << static_cast<unsigned long long>(out.cycles)
              << ",\"events\":"
              << static_cast<unsigned long long>(out.events.size())
              << ",\"first_difference\":\""
              << (first_difference.empty() ? "" : first_difference)
              << "\"}\n";
    }

    // Per-instance records, for the run's evidence directory.
    {
      const std::string records_path = options.out_dir.empty()
                                           ? "finite_instances.jsonl"
                                           : options.out_dir +
                                                 "/finite_instances.jsonl";
      std::ofstream handle(records_path, std::ios::binary);
      if (handle) handle << records.str();
    }

    const std::string detail =
        Dec(static_cast<uint64_t>(passed)) + "/" +
        Dec(static_cast<uint64_t>(ran)) + " " + suite +
        " instances reached TOHOST == 1 with the declared events, bytes "
        "and bins";
    const bool ok = passed == ran &&
                    ran == static_cast<int>(selected.size()) &&
                    runner.standing_failures().empty();
    return reporter.Finish(ok ? "PASS" : "FAIL", detail);
  } catch (const Failure& f) {
    std::fprintf(stderr, "CHECK FAILED: %s\n", f.what.c_str());
    return reporter.Finish("FAIL", f.what);
  }
}
