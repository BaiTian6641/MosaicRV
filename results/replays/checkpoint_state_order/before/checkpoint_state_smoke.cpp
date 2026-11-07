#include <cstdio>
#include <cstring>
#include <limits>
#include <string>
#include <vector>
#include "memory_model.h"
#include "mem_ref.h"
#include "checkpoint_codec.h"

int main() {
  int failures = 0;
  auto check = [&](bool ok, const char* what) {
    if (!ok) { std::fprintf(stderr, "FAIL %s\n", what); ++failures; }
  };
  mosaic::CheckpointWriter words;
  words.U32(0x01020304);
  words.I32(INT32_MIN);
  words.U64(0x0102030405060708ULL);
  words.I64(INT64_MIN);
  const unsigned char wire[] = {4,3,2,1,0,0,0,128,8,7,6,5,4,3,2,1,0,0,0,0,0,0,0,128};
  check(words.size() == sizeof(wire) && std::memcmp(words.data().data(), wire, sizeof(wire)) == 0,
        "fixed little-endian signed-boundary representation");
  mosaic::CheckpointReader word_reader(words.data().data(), words.size());
  uint32_t u32; int32_t i32; uint64_t u64; int64_t i64;
  check(word_reader.U32(&u32) && word_reader.I32(&i32) && word_reader.U64(&u64) &&
        word_reader.I64(&i64) && word_reader.AtEnd() && u32 == 0x01020304 &&
        i32 == INT32_MIN && u64 == 0x0102030405060708ULL && i64 == INT64_MIN,
        "signed-boundary decoding");
  const unsigned char invalid_bool[] = {2, 1};
  mosaic::CheckpointReader sticky(invalid_bool, sizeof(invalid_bool));
  bool flag; uint8_t byte;
  check(!sticky.Bool(&flag) && !sticky.U8(&byte) && !sticky.AtEnd(),
        "malformed boolean remains a sticky error");

  mosaic::MemoryModel source, restored;
  const uint64_t ram = MOSAIC_RAM_BASE + 0x3000;
  check(source.Write(ram, 8, 0x1122334455667788ULL) == mosaic::AccessStatus::kOk, "RAM setup");
  source.SetInputWord(0xfedcba9876543210ULL);
  source.Write(MOSAIC_UART_BASE, 1, 'A');
  source.Write(MOSAIC_UART_BASE, 1, 'B');
  uint64_t value;
  check(source.Read(0x40000000, 8, &value) == mosaic::AccessStatus::kAccessFault, "fault setup");
  source.Write(MOSAIC_TOHOST, 8, MOSAIC_TEST_PASS_CODE);
  mosaic::CheckpointWriter memory_bytes;
  source.SaveCheckpoint(&memory_bytes);
  mosaic::CheckpointReader memory_reader(memory_bytes.data().data(), memory_bytes.size());
  std::string detail;
  const bool memory_ok = restored.RestoreCheckpoint(&memory_reader, &detail);
  if (!memory_ok) std::fprintf(stderr, "MEMORY_DETAIL %s\n", detail.c_str());
  check(memory_ok, "nonempty UART/device/protocol state restores");
  if (memory_ok) {
    restored.Read(ram, 8, &value);
    check(value == 0x1122334455667788ULL, "restored architectural RAM value");
    restored.Read(MOSAIC_FROMHOST, 8, &value);
    check(value == 0xfedcba9876543210ULL, "restored input device value");
    check(restored.uart_output() == "AB" && restored.finished() && restored.passed() &&
          restored.exit_code() == 1 && restored.access_fault_count() == 1,
          "restored UART, termination and fault counter");
    check(restored.device_events().size() == source.device_events().size(), "device event count");
    for (size_t i = 0; i < restored.device_events().size(); ++i) {
      const auto& got = restored.device_events()[i];
      const auto& want = source.device_events()[i];
      check(got.address == want.address && got.value == want.value && got.is_write == want.is_write,
            "restored consequential device event");
    }
  }

  mosaic::MemoryModel endpoint_memory, resumed_memory;
  mosaic_ref::DataMem endpoint(&endpoint_memory, 3), resumed(&resumed_memory, 3);
  mosaic_ref::DataMem::Request request;
  request.addr = ram; request.size = 3;
  endpoint_memory.Write(ram, 8, 0x11);
  endpoint.Accept(request, 9);
  endpoint.Advance(); endpoint.Advance(); endpoint.Advance();
  endpoint_memory.Write(ram, 8, 0x22);
  endpoint.Accept(request, 10);
  endpoint.Advance();
  endpoint_memory.Write(ram, 8, 0x33);
  endpoint.Accept(request, 11);
  mosaic::CheckpointWriter endpoint_bytes;
  endpoint.SaveCheckpoint(&endpoint_bytes);
  mosaic::CheckpointReader endpoint_reader(endpoint_bytes.data().data(), endpoint_bytes.size());
  const bool endpoint_ok = resumed.RestoreCheckpoint(&endpoint_reader, &detail);
  if (!endpoint_ok) std::fprintf(stderr, "ENDPOINT_DETAIL %s\n", detail.c_str());
  check(endpoint_ok, "mixed ready and inflight transactions restore");
  if (endpoint_ok) {
    check(resumed.HasResponse() && resumed.CurrentResponse().rdata == 0x11 &&
          !resumed.CurrentResponse().fault, "saved ready response uses acceptance-time value");
    resumed.PopResponse();
    resumed.Advance();
    check(!resumed.HasResponse(), "remaining delay is preserved");
    resumed.Advance();
    check(resumed.HasResponse() && resumed.CurrentResponse().rdata == 0x22,
          "older pending response reaches its exact remaining delay");
    resumed.PopResponse();
    resumed.Advance();
    check(resumed.HasResponse() && resumed.CurrentResponse().rdata == 0x33,
          "younger pending response retains data and order");
    resumed.PopResponse();
    check(resumed.Quiescent() && resumed.txns().size() == 3 && resumed.txns()[0].cycle == 9 &&
          resumed.txns()[1].cycle == 10 && resumed.txns()[2].cycle == 11,
          "drain and accepted-event cursor survive resume");
  }
  mosaic::Sha256 sha;
  sha.Update("abc", 3);
  uint8_t digest[32]; sha.Finish(digest);
  std::printf("SHA256_ABC ");
  for (uint8_t b : digest) std::printf("%02x", b);
  std::printf("\n");
  std::printf("%s checkpoint-state failures=%d\n", failures ? "FAIL" : "PASS", failures);
  return failures != 0;
}
