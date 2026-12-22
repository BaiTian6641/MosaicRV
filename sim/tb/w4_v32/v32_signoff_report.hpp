// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v32/v32_signoff_report.hpp
// Lightweight Verilator Verification Harness Check & Machine-Readable JSON
// Receipt Emitter for Chimera v3.2 Signoff (`results/signoff/v32/`).
// ============================================================================

#ifndef MOSAIC_V32_SIGNOFF_REPORT_HPP_
#define MOSAIC_V32_SIGNOFF_REPORT_HPP_

#include <cstdint>
#include <cstdio>
#include <fstream>
#include <iomanip>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace v32_tb {

struct MetricEntry {
  std::string key;
  std::string json_val;
};

struct TestCaseReceipt {
  std::string name;
  int         checks = 0;
  int         fails  = 0;
  uint64_t    cycles = 0;
  uint64_t    trace_hash = 0;
  std::vector<MetricEntry> metrics;
};

class SuiteReporter {
 public:
  explicit SuiteReporter(std::string suite_name, std::string build_mode)
      : suite_name_(std::move(suite_name)), build_mode_(std::move(build_mode)) {}

  void begin_case(const std::string& name) {
    cases_.push_back(TestCaseReceipt{name, 0, 0, 0, 0, {}});
    std::printf("\n=== [%s | %s] %s ===\n",
                suite_name_.c_str(), build_mode_.c_str(), name.c_str());
  }

  bool check(bool cond, const std::string& msg) {
    if (cases_.empty()) begin_case("default");
    auto& c = cases_.back();
    ++c.checks;
    ++total_checks_;
    if (cond) {
      ++total_pass_;
      std::printf("  [PASS] %s\n", msg.c_str());
      return true;
    } else {
      ++c.fails;
      ++total_fail_;
      std::fprintf(stderr, "  [FAIL] %s\n", msg.c_str());
      return false;
    }
  }

  bool check_eq(uint64_t got, uint64_t exp, const std::string& msg) {
    if (got == exp) {
      return check(true, msg);
    }
    std::ostringstream oss;
    oss << msg << " (got=0x" << std::hex << got << " exp=0x" << exp << ")";
    return check(false, oss.str());
  }

  void add_metric_u64(const std::string& key, uint64_t val) {
    if (cases_.empty()) begin_case("default");
    cases_.back().metrics.push_back({key, std::to_string(val)});
  }

  void add_metric_hex64(const std::string& key, uint64_t val) {
    if (cases_.empty()) begin_case("default");
    std::ostringstream oss;
    oss << "\"0x" << std::hex << std::setw(16) << std::setfill('0') << val << "\"";
    cases_.back().metrics.push_back({key, oss.str()});
  }

  void add_metric_dbl(const std::string& key, double val) {
    if (cases_.empty()) begin_case("default");
    std::ostringstream oss;
    oss << std::fixed << std::setprecision(4) << val;
    cases_.back().metrics.push_back({key, oss.str()});
  }

  void add_metric_str(const std::string& key, const std::string& val) {
    if (cases_.empty()) begin_case("default");
    cases_.back().metrics.push_back({key, "\"" + val + "\""});
  }

  void finish_case(uint64_t cycles, uint64_t trace_hash) {
    if (cases_.empty()) return;
    cases_.back().cycles = cycles;
    cases_.back().trace_hash = trace_hash;
  }

  int total_checks() const { return total_checks_; }
  int total_pass() const { return total_pass_; }
  int total_fail() const { return total_fail_; }

  bool write_json(const std::string& path, uint64_t overall_hash, uint64_t overall_cycles) const {
    std::ofstream out(path);
    if (!out) return false;
    out << "{\n";
    out << "  \"suite\": \"" << suite_name_ << "\",\n";
    out << "  \"build_mode\": \"" << build_mode_ << "\",\n";
    out << "  \"status\": \"" << (total_fail_ == 0 && total_checks_ > 0 ? "PASS" : "FAIL") << "\",\n";
    out << "  \"total_checks\": " << total_checks_ << ",\n";
    out << "  \"total_pass\": " << total_pass_ << ",\n";
    out << "  \"total_fail\": " << total_fail_ << ",\n";
    out << "  \"total_cycles\": " << overall_cycles << ",\n";
    out << "  \"trace_hash\": \"0x" << std::hex << std::setw(16) << std::setfill('0')
        << overall_hash << std::dec << "\",\n";
    out << "  \"cases\": [\n";
    for (size_t i = 0; i < cases_.size(); ++i) {
      const auto& c = cases_[i];
      out << "    {\n";
      out << "      \"name\": \"" << c.name << "\",\n";
      out << "      \"status\": \"" << (c.fails == 0 && c.checks > 0 ? "PASS" : "FAIL") << "\",\n";
      out << "      \"checks\": " << c.checks << ",\n";
      out << "      \"fails\": " << c.fails << ",\n";
      out << "      \"cycles\": " << c.cycles << ",\n";
      out << "      \"trace_hash\": \"0x" << std::hex << std::setw(16) << std::setfill('0')
          << c.trace_hash << std::dec << "\",\n";
      out << "      \"metrics\": {";
      for (size_t m = 0; m < c.metrics.size(); ++m) {
        if (m > 0) out << ", ";
        out << "\"" << c.metrics[m].key << "\": " << c.metrics[m].json_val;
      }
      out << "}\n";
      out << "    }" << (i + 1 < cases_.size() ? "," : "") << "\n";
    }
    out << "  ]\n";
    out << "}\n";
    return bool(out);
  }

  void print_summary(uint64_t overall_hash, uint64_t overall_cycles) const {
    std::printf("\n--------------------------------------------------------------------\n");
    std::printf("SUITE=%s MODE=%s CHECKS=%d PASS=%d FAIL=%d CYCLES=%llu FE_TRACE_HASH=0x%016llx\n",
                suite_name_.c_str(), build_mode_.c_str(),
                total_checks_, total_pass_, total_fail_,
                static_cast<unsigned long long>(overall_cycles),
                static_cast<unsigned long long>(overall_hash));
    std::printf("--------------------------------------------------------------------\n");
  }

 private:
  std::string suite_name_;
  std::string build_mode_;
  std::vector<TestCaseReceipt> cases_;
  int total_checks_ = 0;
  int total_pass_   = 0;
  int total_fail_   = 0;
};

} // namespace v32_tb

#endif // MOSAIC_V32_SIGNOFF_REPORT_HPP_
