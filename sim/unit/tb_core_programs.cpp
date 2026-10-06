// ============================================================================
// tb_core_programs.cpp -- CASE=programs.selfcheck_corpus, suite programs-v1
// (docs/validation-plan.md §4, task V-074).
//
// The whole finite programs-v1 denominator, on the integrated core, against
// the recorded host oracle.
//
// The corpus is 12 bare-metal RV64IM workload programs (insertion-sort,
// heapsort, CRC-32, SHA-256, linked-list, binary-search, integer matmul,
// memcpy, overlapping memmove, a finite-state parser, prime-sieve, byte-RLE)
// x 3 frozen inputs (normal / boundary / adversarial) = 36 instances.  The
// ELFs are built from the generated sources `tools/host_oracle.py --record
// --programs` emits under tests/programs/prog/generated; the three instances
// of a program are the same source compiled with three declared input words.
//
// --------------------------------------------------------- where truth lives
//
// Nothing in this driver knows an expected value.  The expectation chain is:
//
//   1. `python3 tools/host_oracle.py --all --programs --prog-dir <dir>` is
//      run as a subprocess, exactly like CASE=core.corpus_sweep runs the p0
//      oracle.  It exits 0 only when the oracle re-derivation agrees with
//      the recorded manifest AND the per-program golden files.  A non-zero
//      exit fails this case before any DUT runs.
//   2. manifest.json (the record-time finite manifest) names all 36
//      instances with their inputs, signature words, work counts, result
//      buffer and guard regions.
//   3. golden/<program>.json carries the expected result bytes per instance
//      and the guard fills; build/buildmanifest.json (stamped by the build)
//      carries the ELF/source/golden SHA-256 provenance.
//
// The DUT is compared against those files word by word and byte by byte,
// never against itself.
//
// ---------------------------------------------------------- what a run needs
//
// Per instance, on the same integrated core the other core cases drive:
//
//   * the image loads and every loadable byte lands inside the frozen map;
//   * the program reaches the frozen exit protocol and the TOHOST word is
//     EXACTLY 1 (the pass code; any other non-zero word with bit 0 clear is
//     a FAIL code, so `passed()` alone would accept a nonzero exit word);
//   * mosaic_prog_status is 0 (no in-program check failure, no trap: a trap
//     records 0x80000000 | mcause there);
//   * the four signature words at 0x80000400 equal the golden words --
//     word 3 is the deterministic work count, so a DUT that takes a
//     different number of semantic steps fails here;
//   * the whole result buffer equals the golden result bytes, byte for byte
//     (the buffer tail is defined memory: crt0 zeroes it and the workload
//     must not touch it);
//   * both 64-byte guard regions still hold their fill (0xa5 low, 0x5a
//     high), byte for byte -- any stray store near a buffer is caught;
//   * instructions actually retired (the workload ran, not just the boot).
//
// --------------------------------------------------- fail-closed denominator
//
// The denominator is the manifest, and every divergence is a failure, never
// a skip: manifest not exactly 36 rows; duplicate (program, input) or ELF
// path; an ELF named by the manifest but missing from build/; an ELF in
// build/ that no manifest row names (stale/foreign instance); a
// buildmanifest row missing or disagreeing with the re-hashed ELF, source,
// inputs or golden on disk (stale build); a golden missing an instance or
// disagreeing with the manifest.  `--programs a,b.c` selects a subset for
// negative controls, but the directory-level integrity checks always cover
// the whole finite set.
// ============================================================================

#include <dirent.h>
#include <verilated.h>

#include <algorithm>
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

// The reference interpreter and the DUT's data memory live in mem_ref.h so
// that this case and the other core program cases cannot disagree about
// either.
using mosaic_ref::DataMem;

namespace {

// Reset is held for this many rising edges; the same number every core case
// uses.
constexpr int kResetCycles = 4;
// After the program writes TOHOST, let the last stores land.
constexpr int kSettleCycles = 8;
// No commit and no allocation for this long is a hang with a location.
constexpr uint64_t kStallCycles = 200000;
// The frozen protocol addresses (config/profiles/p0.json -> test_protocol).
constexpr uint64_t kTohost = 0x80001000ull;
constexpr uint64_t kSignatureBase = 0x80000400ull;
constexpr int kSignatureWords = 4;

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

// ------------------------------------------------------------- mini JSON ---
// Strict-enough reader for the corpus's own documents (manifest.json,
// golden/<program>.json, build/buildmanifest.json).  Objects keep insertion
// order; every lookup failure names the key.

class JValue {
 public:
  enum class Kind { kNull, kBool, kNumber, kString, kArray, kObject };

  Kind kind = Kind::kNull;
  bool boolean = false;
  long long number = 0;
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
  long long Int(const std::string& where) const {
    if (kind != Kind::kNumber) Fail(where, "expected a number");
    return number;
  }
  std::string Str(const std::string& where) const {
    if (kind != Kind::kString) Fail(where, "expected a string");
    return text;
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
    if (text_.compare(pos_, 4, "null") != 0) Die("bad literal");
    pos_ += 4;
    return value;
  }
  JValue ParseNumber() {
    JValue value;
    value.kind = JValue::Kind::kNumber;
    size_t begin = pos_;
    while (pos_ < text_.size() &&
           (std::isdigit(static_cast<unsigned char>(text_[pos_])) ||
            text_[pos_] == '-' || text_[pos_] == '+')) {
      ++pos_;
    }
    if (begin == pos_) Die("expected a value");
    value.number = std::strtoll(text_.c_str() + begin, nullptr, 10);
    return value;
  }

  const std::string& text_;
  size_t pos_ = 0;
  std::string where_;
};

// ---------------------------------------------------------------- sha256 ---
// Compact FIPS 180-4 SHA-256, used only to re-verify the build provenance
// hashes against the files on disk.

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

std::string Sha256File(const std::string& path, const std::string& where) {
  std::string content;
  if (!ReadFile(path, &content)) Fail(where, "cannot read " + path);
  Sha256 sha;
  sha.Update(reinterpret_cast<const uint8_t*>(content.data()), content.size());
  return sha.FinalHex();
}

uint64_t ParseHexWord(const std::string& text, const std::string& where) {
  if (text.size() < 2 || (text[0] != '0') ||
      (text[1] != 'x' && text[1] != 'X')) {
    Fail(where, "expected a 0x-prefixed word, got \"" + text + "\"");
  }
  return std::strtoull(text.c_str() + 2, nullptr, 16);
}

// ---------------------------------------------------------- corpus documents

struct GuardSpec {
  std::string symbol;
  uint64_t bytes = 0;
  uint8_t fill = 0;
};

struct Instance {
  std::string program;
  int input = 0;
  std::string name;       // "<program>.i<input>"
  std::string kind;
  std::string elf;        // relative to the generated dir
  uint64_t a = 0, b = 0, c = 0;
  uint64_t sig[kSignatureWords] = {0, 0, 0, 0};
  uint64_t work = 0;
  std::string res_symbol;
  uint64_t res_size = 0;
  std::vector<GuardSpec> guards;
};

struct GoldenInstance {
  int input = 0;
  uint64_t sig[kSignatureWords] = {0, 0, 0, 0};
  uint64_t work = 0;
  std::string result_hex;
};

struct BuildEntry {
  std::string elf;
  std::string elf_sha256;
  std::string source;
  std::string source_sha256;
  std::string inputs;
  std::string inputs_sha256;
  std::string golden;
  std::string golden_sha256;
};

std::string InstanceName(const std::string& program, int input) {
  return program + ".i" + std::to_string(input);
}

uint64_t ParseGuardFill(const std::string& text, const std::string& where) {
  return ParseHexWord(text, where);
}

std::vector<Instance> LoadManifest(const std::string& path,
                                   const std::string& prog_dir) {
  std::string text;
  if (!ReadFile(path, &text)) {
    Fail("manifest", "cannot read " + path + "; run the record flow");
  }
  JParser parser(text);
  const JValue root = parser.Parse(path);
  const std::string where = "manifest";
  if (root.Must("corpus", where).Str(where) != "programs-v1-36") {
    Fail(where, "corpus is not programs-v1-36");
  }
  const long long count = root.Must("program_count", where).Int(where);
  const JValue& rows = root.Must("programs", where);
  if (count != 36 || static_cast<long long>(rows.items.size()) != 36) {
    Fail(where, "manifest declares " + Dec(static_cast<uint64_t>(count)) +
                    " instance(s) with " + Dec(rows.items.size()) +
                    " rows; the finite denominator is 36");
  }
  std::map<std::string, int> seen_pair;
  std::map<std::string, int> seen_elf;
  std::vector<Instance> out;
  for (size_t i = 0; i < rows.items.size(); i++) {
    const JValue& row = rows.At(i, where);
    const std::string rowwhere = "manifest[" + Dec(i) + "]";
    Instance inst;
    inst.program = row.Must("program", rowwhere).Str(rowwhere);
    inst.input = static_cast<int>(row.Must("input", rowwhere).Int(rowwhere));
    inst.name = InstanceName(inst.program, inst.input);
    inst.kind = row.Must("kind", rowwhere).Str(rowwhere);
    inst.elf = row.Must("elf", rowwhere).Str(rowwhere);
    inst.a = ParseHexWord(row.Must("a", rowwhere).Str(rowwhere), rowwhere);
    inst.b = ParseHexWord(row.Must("b", rowwhere).Str(rowwhere), rowwhere);
    inst.c = ParseHexWord(row.Must("c", rowwhere).Str(rowwhere), rowwhere);
    const JValue& sig = row.Must("sig", rowwhere);
    if (sig.items.size() != kSignatureWords) {
      Fail(rowwhere, "expected 4 signature words");
    }
    for (int w = 0; w < kSignatureWords; w++) {
      inst.sig[w] = ParseHexWord(sig.At(w, rowwhere).Str(rowwhere), rowwhere);
    }
    inst.work = static_cast<uint64_t>(
        row.Must("work", rowwhere).Int(rowwhere));
    inst.res_symbol = row.Must("res_symbol", rowwhere).Str(rowwhere);
    inst.res_size = static_cast<uint64_t>(
        row.Must("res_size", rowwhere).Int(rowwhere));
    const JValue& guards = row.Must("guards", rowwhere);
    for (size_t g = 0; g < guards.items.size(); g++) {
      const JValue& gj = guards.At(g, rowwhere);
      GuardSpec spec;
      spec.symbol = gj.Must("symbol", rowwhere).Str(rowwhere);
      spec.bytes = static_cast<uint64_t>(
          gj.Must("bytes", rowwhere).Int(rowwhere));
      spec.fill = static_cast<uint8_t>(ParseGuardFill(
          gj.Must("fill", rowwhere).Str(rowwhere), rowwhere));
      inst.guards.push_back(spec);
    }
    if (seen_pair[inst.name]++ > 0) {
      Fail(where, "duplicate instance " + inst.name);
    }
    if (seen_elf[inst.elf]++ > 0) {
      Fail(where, "duplicate ELF path " + inst.elf);
    }
    if (inst.res_size == 0) Fail(rowwhere, "empty result buffer");
    if (inst.guards.size() != 2) Fail(rowwhere, "expected 2 guard regions");
    out.push_back(inst);
  }
  (void)prog_dir;
  return out;
}

std::map<std::string, GoldenInstance> LoadGolden(const std::string& path,
                                                 const Instance& inst) {
  std::string text;
  if (!ReadFile(path, &text)) {
    Fail("golden", "cannot read " + path);
  }
  JParser parser(text);
  const JValue root = parser.Parse(path);
  const std::string where = "golden:" + inst.program;
  if (root.Must("program", where).Str(where) != inst.program) {
    Fail(where, "golden names program " +
                    root.Must("program", where).Str(where));
  }
  if (root.Must("res_symbol", where).Str(where) != inst.res_symbol ||
      static_cast<uint64_t>(root.Must("res_size", where).Int(where)) !=
          inst.res_size) {
    Fail(where, "result buffer disagrees with the manifest");
  }
  const JValue& guards = root.Must("guards", where);
  if (guards.items.size() != inst.guards.size()) {
    Fail(where, "guard count disagrees with the manifest");
  }
  for (size_t g = 0; g < guards.items.size(); g++) {
    const JValue& gj = guards.At(g, where);
    const GuardSpec& spec = inst.guards[g];
    if (gj.Must("symbol", where).Str(where) != spec.symbol ||
        static_cast<uint64_t>(gj.Must("bytes", where).Int(where)) !=
            spec.bytes ||
        ParseGuardFill(gj.Must("fill", where).Str(where), where) !=
            spec.fill) {
      Fail(where, "guard " + spec.symbol + " disagrees with the manifest");
    }
  }
  std::map<std::string, GoldenInstance> out;
  const JValue& instances = root.Must("instances", where);
  for (size_t i = 0; i < instances.items.size(); i++) {
    const JValue& gj = instances.At(i, where);
    GoldenInstance golden;
    golden.input =
        static_cast<int>(gj.Must("input", where).Int(where));
    const JValue& sig = gj.Must("sig", where);
    if (sig.items.size() != kSignatureWords) Fail(where, "expected 4 words");
    for (int w = 0; w < kSignatureWords; w++) {
      golden.sig[w] = ParseHexWord(sig.At(w, where).Str(where), where);
    }
    golden.work =
        static_cast<uint64_t>(gj.Must("work", where).Int(where));
    golden.result_hex = gj.Must("result_hex", where).Str(where);
    if (golden.result_hex.size() != 2 * inst.res_size) {
      Fail(where, "result_hex is " + Dec(golden.result_hex.size()) +
                      " hex digits, expected " + Dec(2 * inst.res_size));
    }
    out[InstanceName(inst.program, golden.input)] = golden;
  }
  if (out.find(inst.name) == out.end()) {
    Fail(where, "no golden instance " + inst.name);
  }
  return out;
}

std::map<std::string, BuildEntry> LoadBuildManifest(const std::string& path) {
  std::string text;
  if (!ReadFile(path, &text)) {
    Fail("buildmanifest",
         "cannot read " + path + "; build with `make -C <prog-dir> all`");
  }
  JParser parser(text);
  const JValue root = parser.Parse(path);
  const std::string where = "buildmanifest";
  const long long count = root.Must("instance_count", where).Int(where);
  const JValue& rows = root.Must("entries", where);
  if (count != 36 || static_cast<long long>(rows.items.size()) != 36) {
    Fail(where, "buildmanifest declares " + Dec(static_cast<uint64_t>(count)) +
                    " instance(s) with " + Dec(rows.items.size()) +
                    " rows; the finite denominator is 36");
  }
  std::map<std::string, BuildEntry> out;
  for (size_t i = 0; i < rows.items.size(); i++) {
    const JValue& row = rows.At(i, where);
    const std::string rowwhere = "buildmanifest[" + Dec(i) + "]";
    BuildEntry entry;
    const std::string program = row.Must("program", rowwhere).Str(rowwhere);
    const int input =
        static_cast<int>(row.Must("input", rowwhere).Int(rowwhere));
    entry.elf = row.Must("elf", rowwhere).Str(rowwhere);
    entry.elf_sha256 = row.Must("elf_sha256", rowwhere).Str(rowwhere);
    entry.source = row.Must("source", rowwhere).Str(rowwhere);
    entry.source_sha256 = row.Must("source_sha256", rowwhere).Str(rowwhere);
    entry.inputs = row.Must("inputs", rowwhere).Str(rowwhere);
    entry.inputs_sha256 = row.Must("inputs_sha256", rowwhere).Str(rowwhere);
    entry.golden = row.Must("golden", rowwhere).Str(rowwhere);
    entry.golden_sha256 = row.Must("golden_sha256", rowwhere).Str(rowwhere);
    const std::string name = InstanceName(program, input);
    if (out.find(name) != out.end()) {
      Fail(where, "duplicate buildmanifest entry " + name);
    }
    out[name] = entry;
  }
  return out;
}

// --------------------------------------------------------- program image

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
    for (const mosaic::Segment& seg : image.segments) {
      for (uint64_t off = 0; off + 4 <= seg.memsz; off += 4) {
        uint32_t word = 0;
        for (uint64_t b = 0; b < 4; b++) {
          if (off + b < seg.filesz) {
            word |= static_cast<uint32_t>(seg.data[off + b]) << (8 * b);
          }
        }
        words_[seg.vaddr + off] = word;
      }
    }
    return !words_.empty();
  }

  uint32_t Word(uint64_t addr) const {
    auto it = words_.find(addr);
    return (it == words_.end()) ? 0x00000073u : it->second;
  }

  uint64_t entry() const { return entry_; }
  const mosaic::Image& elf() const { return elf_; }

 private:
  std::map<uint64_t, uint32_t> words_;
  mosaic::Image elf_;
  uint64_t entry_ = 0;
};

// -------------------------------------------------------- instruction memory

class Imem {
 public:
  struct Request {
    uint64_t addr = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };

  explicit Imem(const ProgImage* img) : img_(img) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
  }

  bool HasResponse() const { return !ready_.empty(); }
  const Request& Response() const { return ready_.front(); }
  uint32_t ResponseWord() const { return img_->Word(ready_.front().addr); }

  void Accept(uint64_t addr, uint32_t id, uint32_t epoch) {
    inflight_.push_back(Entry{Request{addr, id, epoch}, 1});
  }

  void PopResponse() { ready_.pop_front(); }

  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left == 0) {
        ready_.push_back(inflight_[i].req);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

 private:
  struct Entry {
    Request req;
    int left = 0;
  };
  const ProgImage* img_;
  std::deque<Entry> inflight_;
  std::deque<Request> ready_;
};

struct Geometry {
  uint32_t xlen = 0;
  uint64_t reset_vector = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.xlen = dut->o_geom_xlen_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  return g;
}

// ----------------------------------------------------------------- one run

struct Outcome {
  bool finished = false;
  uint64_t tohost = 0;
  bool passed = false;
  bool timed_out = false;
  bool stalled = false;
  uint64_t cycles = 0;
  uint64_t retires = 0;
};

class Runner {
 public:
  explicit Runner(Vmosaic_core_tb* dut) : dut_(dut) {}

  Outcome Run(const ProgImage& image, mosaic::MemoryModel* mem,
              uint64_t max_cycles) {
    Outcome out;
    Imem imem(&image);
    DataMem dmem(mem);
    imem.Reset();
    dmem.Reset();
    cycles_ = 0;
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    last_progress_ = 0;

    dut_->clk = 0;
    dut_->rst = 1;
    dut_->eval();
    for (int i = 0; i < kResetCycles; i++) Cycle(true, &imem, &dmem);
    // The commit counter resets with the core: its value at the end of THIS
    // run is this run's retired instruction count.

    while (true) {
      Cycle(false, &imem, &dmem);
      if (mem->finished()) {
        out.finished = true;
        break;
      }
      if (cycles_ >= max_cycles) {
        out.timed_out = true;
        break;
      }
      if (cycles_ - last_progress_ > kStallCycles) {
        out.stalled = true;
        break;
      }
    }
    for (int i = 0; i < kSettleCycles; i++) Cycle(false, &imem, &dmem);

    out.cycles = cycles_;
    if (mem->finished()) {
      out.tohost = mem->exit_code();
      out.passed = mem->passed();
    }
    out.retires = dut_->o_commit_o;
    return out;
  }

 private:
  void Cycle(bool rst, Imem* imem, DataMem* dmem) {
    dut_->rst = rst ? 1 : 0;
    dut_->imem_req_ready_i = 1;
    if (imem->HasResponse()) {
      const Imem::Request& r = imem->Response();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = static_cast<uint32_t>(imem->ResponseWord());
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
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
      const DataMem::Rsp& r = dmem->CurrentResponse();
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

    dut_->eval();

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
      DataMem::Request r;
      r.we = dut_->dmem_req_we_o != 0;
      r.addr = dut_->dmem_req_addr_o;
      r.size = dut_->dmem_req_size_o;
      r.wstrb = dut_->dmem_req_wstrb_o;
      r.wdata = dut_->dmem_req_wdata_o;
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

  Vmosaic_core_tb* dut_;
  mosaic::BusResetGate bus_reset_;
  uint64_t cycles_ = 0;
  uint32_t last_commit_ = 0;
  uint32_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
};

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

// ------------------------------------------------------------ memory checks

// Byte-by-byte reads against the DUT's memory model.  Returns the first
// differing offset in `first_bad` (if differ).
bool BytesMatch(mosaic::MemoryModel* mem, uint64_t address,
                const std::string& expected_hex, const std::string& where,
                long long* first_bad) {
  auto hex_digit = [&where](char c) -> int {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    Fail(where, "bad hex digit");
  };
  const size_t bytes = expected_hex.size() / 2;
  for (size_t i = 0; i < bytes; i++) {
    const uint8_t want = static_cast<uint8_t>(
        (hex_digit(expected_hex[2 * i]) << 4) |
        hex_digit(expected_hex[2 * i + 1]));
    uint64_t got = 0;
    if (mem->Read(address + i, 1, &got) != mosaic::AccessStatus::kOk) {
      Fail(where, "byte read at " + U64(address + i) +
                      " faulted (address outside the frozen map?)");
    }
    if (got != want) {
      *first_bad = static_cast<long long>(i);
      return false;
    }
  }
  *first_bad = -1;
  return true;
}

uint64_t ReadWord(mosaic::MemoryModel* mem, uint64_t address,
                  const std::string& where) {
  uint64_t value = 0;
  if (mem->Read(address, 8, &value) != mosaic::AccessStatus::kOk) {
    Fail(where, "word read at " + U64(address) + " faulted");
  }
  return value;
}

uint64_t SymbolAddress(const mosaic::Image& image, const std::string& symbol,
                       const std::string& where) {
  const mosaic::Symbol* sym = image.FindSymbol(symbol);
  if (sym == nullptr) {
    Fail(where, "the image has no symbol " + symbol +
                    " (built from a different runtime?)");
  }
  return sym->value;
}

}  // namespace

int main(int argc, char** argv) {
  std::string programs_arg;
  std::string prog_dir_arg;
  std::vector<char*> filtered;
  filtered.push_back(argv[0]);
  for (int i = 1; i < argc; ++i) {
    const std::string flag = argv[i];
    const bool has_value = (i + 1) < argc;
    if (flag == "--programs" && has_value) {
      programs_arg = argv[++i];
    } else if (flag == "--prog-dir" && has_value) {
      prog_dir_arg = argv[++i];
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
    if (geometry.reset_vector != 0x80000000ull) {
      Fail("geometry", "the reset vector is not the corpus link base: " +
                           U64(geometry.reset_vector));
    }

    const std::string prog_dir =
        prog_dir_arg.empty()
            ? (repo + "/tests/programs/prog/generated")
            : prog_dir_arg;
    const std::string build_dir = prog_dir + "/build";

    std::printf("CASE programs.selfcheck_corpus -- programs-v1 workloads on "
                "the out-of-order core\n");
    std::printf("  reset vector %s, TOHOST %s, corpus dir %s\n",
                U64(geometry.reset_vector).c_str(), U64(kTohost).c_str(),
                prog_dir.c_str());

    // ---- 1. the oracle is the expectation: it must agree with the recorded
    // manifest and goldens before anything runs.
    const std::string oracle_cmd =
        "python3 " + repo + "/tools/host_oracle.py --all --programs "
        "--prog-dir " + prog_dir + " 2>&1";
    std::FILE* pipe = popen(oracle_cmd.c_str(), "r");
    if (pipe == nullptr) {
      Fail("oracle", "cannot run the host oracle subprocess");
    }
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
      Fail("oracle", "`tools/host_oracle.py --all --programs` exited " +
                         Dec(static_cast<uint64_t>(oracle_status)) +
                         "; the oracle disagrees with the recorded manifest "
                         "or the golden files:\n" + tail);
    }

    // ---- 2. the finite manifest is the denominator.
    const std::vector<Instance> manifest =
        LoadManifest(prog_dir + "/manifest.json", prog_dir);

    // ---- 3. selection: a subset only through --programs.
    std::vector<Instance> selected;
    if (!programs_arg.empty()) {
      const std::vector<std::string> names = SplitList(programs_arg);
      for (const std::string& name : names) {
        bool matched = false;
        for (const Instance& inst : manifest) {
          if (inst.name == name || inst.program == name) {
            selected.push_back(inst);
            matched = true;
          }
        }
        if (!matched) {
          Fail("selection", "--programs names " + name +
                                " but no manifest instance matches it");
        }
      }
    } else {
      selected = manifest;
    }

    // ---- 4. the build directory must contain exactly the manifest's ELFs:
    // a missing instance and a stale/foreign instance are both failures.
    std::map<std::string, bool> elf_expected;
    for (const Instance& inst : manifest) {
      elf_expected[inst.elf] = false;
    }
    DIR* dir = opendir(build_dir.c_str());
    if (dir == nullptr) {
      Fail("build", "cannot open " + build_dir +
                        "; build with `make -C " + prog_dir + " all`");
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

    // ---- 5. build provenance: hashes must match the files on disk.
    const std::map<std::string, BuildEntry> build_entries =
        LoadBuildManifest(build_dir + "/buildmanifest.json");
    std::map<std::string, GoldenInstance> goldens;
    for (const Instance& inst : selected) {
      auto it = build_entries.find(inst.name);
      if (it == build_entries.end()) {
        Fail("buildmanifest", "no build entry for " + inst.name);
      }
      const BuildEntry& entry = it->second;
      const std::string where = "provenance:" + inst.name;
      const std::string elf_hash =
          Sha256File(prog_dir + "/" + inst.elf, where);
      if (elf_hash != entry.elf_sha256) {
        Fail(where, "stale instance: " + inst.elf +
                        " does not match the recorded ELF hash");
      }
      if (Sha256File(prog_dir + "/" + entry.source, where) !=
          entry.source_sha256) {
        Fail(where, "stale build: " + entry.source +
                        " changed after the build was stamped");
      }
      if (Sha256File(prog_dir + "/" + entry.inputs, where) !=
          entry.inputs_sha256) {
        Fail(where, "stale build: " + entry.inputs +
                        " changed after the build was stamped");
      }
      if (Sha256File(prog_dir + "/" + entry.golden, where) !=
          entry.golden_sha256) {
        Fail(where, "stale build: " + entry.golden +
                        " changed after the build was stamped");
      }
      // ---- 6. the golden document must agree with the manifest row.
      const std::string golden_path = prog_dir + "/golden/" +
                                      inst.program + ".json";
      std::map<std::string, GoldenInstance> golden =
          LoadGolden(golden_path, inst);
      const GoldenInstance& g = golden[inst.name];
      if (g.work != inst.work) {
        Fail("golden:" + inst.name,
             "work count disagrees with the manifest: golden " +
                 U64(g.work) + ", manifest " + U64(inst.work));
      }
      for (int w = 0; w < kSignatureWords; w++) {
        if (g.sig[w] != inst.sig[w]) {
          Fail("golden:" + inst.name,
               "signature word " + Dec(w) + " disagrees with the manifest");
        }
      }
      goldens[inst.name] = g;
    }

    // ---- 7. run the selected instances on the core.
    Runner runner(&dut);
    int passed = 0;
    int ran = 0;

    for (const Instance& inst : selected) {
      const std::string where = inst.name + " (" + inst.kind + ")";
      const std::string elf_path = prog_dir + "/" + inst.elf;
      ProgImage image;
      std::string load_detail;
      if (!image.LoadElf(elf_path, &load_detail)) {
        reporter.Check(false, where + ": " + load_detail);
        std::printf("  FAIL %-24s %s\n", inst.name.c_str(),
                    load_detail.c_str());
        continue;
      }

      mosaic::MemoryModel mem;
      std::string mem_detail;
      if (!mem.LoadImage(image.elf(), &mem_detail)) {
        reporter.Check(false, where + ": " + mem_detail);
        std::printf("  FAIL %-24s %s\n", inst.name.c_str(),
                    mem_detail.c_str());
        continue;
      }

      ++ran;
      const Outcome out = runner.Run(image, &mem, options.max_cycles);
      const GoldenInstance& golden = goldens[inst.name];

      std::string detail;
      bool ok = true;
      if (!out.finished) {
        ok = false;
        detail = out.timed_out
                     ? "timed out after " + Dec(options.max_cycles) +
                           " cycles"
                     : out.stalled ? "stalled with no forward progress"
                                   : "did not reach the exit protocol";
      } else if (out.tohost != 1) {
        // The frozen pass code is EXACTLY 1: any other non-zero word with
        // bit 0 clear is a FAIL code, and memory_model passed() would have
        // accepted a mere odd bit.
        ok = false;
        detail = "protocol: TOHOST word is " + U64(out.tohost) +
                 ", the pass code is exactly 1";
      } else {
        // prog_status must be clean (0): in-program guard/semantic checks
        // and the fatal trap handler all record there.
        const uint64_t status_address =
            SymbolAddress(image.elf(), "mosaic_prog_status", where);
        const uint64_t status = ReadWord(&mem, status_address, where);
        if (status != 0) {
          ok = false;
          if ((status & 0x80000000ull) != 0) {
            detail = "trapped: mcause=" + Dec(status & 0xFFull);
          } else {
            detail = "in-program check " + Dec(status >> 16) +
                     " failed at byte offset " + Dec(status & 0xFFFFull);
          }
        }
      }

      if (ok) {
        // signature words, work count included
        for (int w = 0; w < kSignatureWords && ok; w++) {
          const uint64_t got =
              ReadWord(&mem, kSignatureBase + 8u * w, where);
          if (got != golden.sig[w]) {
            ok = false;
            detail = "sig" + Dec(w) + ": DUT " + U64(got) + ", golden " +
                     U64(golden.sig[w]) +
                     (w == 3 ? " (the work count)" : "");
          }
        }
      }
      if (ok) {
        // the whole result buffer, byte for byte
        const uint64_t res_address =
            SymbolAddress(image.elf(), inst.res_symbol, where);
        long long first_bad = -1;
        if (!BytesMatch(&mem, res_address, golden.result_hex, where,
                        &first_bad)) {
          ok = false;
          detail = "result byte " + Dec(first_bad) + " at " +
                   U64(res_address + first_bad) + " differs from the golden";
        }
      }
      if (ok) {
        // both guard regions, byte for byte
        for (const GuardSpec& guard : inst.guards) {
          const uint64_t guard_address =
              SymbolAddress(image.elf(), guard.symbol, where);
          std::string fill_hex;
          char pair[3];
          std::snprintf(pair, sizeof(pair), "%02x", guard.fill);
          fill_hex.append(pair);
          fill_hex += pair;
          std::string want(guard.bytes * 2, '0');
          for (size_t b = 0; b < want.size(); b++) want[b] = fill_hex[b % 2];
          long long first_bad = -1;
          if (!BytesMatch(&mem, guard_address, want, where, &first_bad)) {
            ok = false;
            detail = "guard " + guard.symbol + " byte " + Dec(first_bad) +
                     " at " + U64(guard_address + first_bad) +
                     " is not the fill byte (a stray store landed there)";
            break;
          }
        }
      }
      if (ok && out.retires == 0) {
        ok = false;
        detail = "no instruction retired; the workload never ran";
      }

      if (ok) {
        ++passed;
        reporter.Check(true, where);
        std::printf(
            "  PASS %-24s work=%-6llu retires=%-7llu cycles=%llu\n",
            inst.name.c_str(), static_cast<unsigned long long>(inst.work),
            static_cast<unsigned long long>(out.retires),
            static_cast<unsigned long long>(out.cycles));
      } else {
        reporter.Check(false, where + ": " + detail);
        std::printf("  FAIL %-24s %s\n", inst.name.c_str(),
                    detail.c_str());
      }
    }

    const std::string detail = Dec(static_cast<uint64_t>(passed)) + "/" +
                               Dec(static_cast<uint64_t>(ran)) +
                               " programs-v1 instances reached TOHOST == 1 "
                               "with golden signatures, bytes and guards";
    return reporter.Finish(passed == ran && ran == static_cast<int>(selected.size())
                               ? "PASS" : "FAIL", detail);
  } catch (const Failure& f) {
    std::fprintf(stderr, "CHECK FAILED: %s\n", f.what.c_str());
    return reporter.Finish("FAIL", f.what);
  }
}
