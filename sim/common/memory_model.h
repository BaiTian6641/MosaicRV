// Sparse physical memory plus the p0 platform devices.
//
// The memory model is driven entirely by the generated constants in
// `mosaic_platform.h`, so the harness, the firmware and the RTL read the same
// frozen map. Anything the map does not cover raises an access fault rather than
// silently reading as zero: a permissive memory model hides exactly the bugs
// this project is trying to find.

#ifndef MOSAIC_MEMORY_MODEL_H_
#define MOSAIC_MEMORY_MODEL_H_

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <map>
#include <string>
#include <vector>

#include "elf_loader.h"

namespace mosaic {

enum class AccessStatus {
  kOk,
  kAccessFault,       // no region covers the address, or the region denies it
  kReadOnly,          // write to a read-only region (boot_rom)
  kUnaligned,         // misaligned access under the frozen policy
  kDeviceError,       // device rejected the access
};

const char* AccessStatusName(AccessStatus status);

// ============================================================================
// Checkpoint encoding primitives (V-039 mid-run save/restore replay).
//
// The snapshot's external state is an explicit, portable byte encoding, never a
// memcpy of STL objects or pointers: scalars use explicit little-endian,
// fixed-width bytes independent of host representation, every container is
// length-prefixed against a stated
// bound, and a reader refuses to walk past its buffer or continue after an
// error. No pointer, allocator state or STL internal representation is ever in
// the stream. Writers append; readers are constructed over an exact byte span
// and must be consumed to the end by whoever owns that span.
// ============================================================================
class CheckpointWriter {
 public:
  void U8(uint8_t value) { buf_.push_back(value); }
  void U32(uint32_t value) { Word(value, 4); }
  void U64(uint64_t value) { Word(value, 8); }
  void I32(int32_t value) { U32(static_cast<uint32_t>(value)); }
  void I64(int64_t value) { U64(static_cast<uint64_t>(value)); }
  void Bool(bool value) { U8(value ? 1 : 0); }
  void Bytes(const void* data, size_t count) {
    if (count == 0) return;
    const uint8_t* p = static_cast<const uint8_t*>(data);
    buf_.insert(buf_.end(), p, p + count);
  }
  void Str(const std::string& value) {
    U64(value.size());
    Bytes(value.data(), value.size());
  }
  const std::vector<uint8_t>& data() const { return buf_; }
  size_t size() const { return buf_.size(); }

 private:
  void Word(uint64_t value, unsigned bytes) {
    for (unsigned i = 0; i < bytes; ++i)
      U8(static_cast<uint8_t>(value >> (8 * i)));
  }
  std::vector<uint8_t> buf_;
};

class CheckpointReader {
 public:
  CheckpointReader(const uint8_t* data, size_t size) : data_(data), size_(size) {}

  bool U8(uint8_t* value) {
    if (!Need(1)) return false;
    *value = data_[at_++];
    return true;
  }
  bool U32(uint32_t* value) {
    uint64_t raw = 0;
    if (!Word(&raw, 4)) return false;
    *value = static_cast<uint32_t>(raw);
    return true;
  }
  bool U64(uint64_t* value) { return Word(value, 8); }
  bool I32(int32_t* value) {
    uint32_t raw = 0;
    if (!U32(&raw)) return false;
    *value = raw <= INT32_MAX ? static_cast<int32_t>(raw)
                             : -1 - static_cast<int32_t>(~raw);
    return true;
  }
  bool I64(int64_t* value) {
    uint64_t raw = 0;
    if (!U64(&raw)) return false;
    *value = raw <= INT64_MAX ? static_cast<int64_t>(raw)
                             : -1 - static_cast<int64_t>(~raw);
    return true;
  }
  bool Bool(bool* value) {
    uint8_t raw = 0;
    if (!U8(&raw)) return false;
    if (raw > 1) return Fail("boolean byte is not 0 or 1");
    *value = (raw != 0);
    return true;
  }
  bool Bytes(void* out, size_t count) {
    if (!Need(count)) return false;
    if (count == 0) return true;
    std::memcpy(out, data_ + at_, count);
    at_ += count;
    return true;
  }
  bool Str(std::string* value, size_t max_len) {
    uint64_t len = 0;
    if (!U64(&len)) return false;
    if (len > max_len) return Fail("string length exceeds its bound");
    value->resize(static_cast<size_t>(len));
    return Bytes(value->data(), static_cast<size_t>(len));
  }
  bool Count(uint64_t* value, uint64_t max_count) {
    if (!U64(value)) return false;
    if (*value > max_count) return Fail("container length exceeds its bound");
    return true;
  }
  bool AtEnd() const { return error_.empty() && at_ == size_; }
  bool Skip(size_t count) {
    if (!Need(count)) return false;
    at_ += count;
    return true;
  }
  size_t consumed() const { return at_; }
  size_t remaining() const { return size_ - at_; }
  const std::string& error() const { return error_; }

 private:
  bool Need(size_t count) {
    if (!error_.empty()) return false;
    if (count > size_ - at_) return Fail("read past the end of the section");
    return true;
  }
  bool Word(uint64_t* value, unsigned bytes) {
    if (!Need(bytes)) return false;
    uint64_t raw = 0;
    for (unsigned i = 0; i < bytes; ++i)
      raw |= static_cast<uint64_t>(data_[at_++]) << (8 * i);
    *value = raw;
    return true;
  }
  bool Fail(const std::string& why) {
    if (error_.empty()) error_ = why;
    return false;
  }

  const uint8_t* data_;
  size_t size_;
  size_t at_ = 0;
  std::string error_;
};

struct DeviceEvent {
  uint64_t address;
  uint64_t value;
  bool is_write;
};

class MemoryModel {
 public:
  MemoryModel();

  // Copies the image's loadable segments into memory. Returns false and fills
  // `detail` if a segment lands outside the declared map, which means the image
  // was linked against a different memory map than the one this profile froze.
  bool LoadImage(const Image& image, std::string* detail);

  void SetInputWord(uint64_t value) { input_word_ = value; }

  AccessStatus Read(uint64_t address, unsigned size, uint64_t* value);
  AccessStatus Write(uint64_t address, unsigned size, uint64_t value);

  // Reads the program signature words written at MOSAIC_SIGNATURE_ADDR.
  bool ReadSignature(std::vector<uint64_t>* words) const;

  // --------------------------------------------------------------------
  // V-039 checkpoint round trip over the FULL external state of this model:
  // every materialized RAM/ROM page (not an image-relative delta), the exit
  // protocol (finished/passed/exit_code), the FROMHOST input word, the access
  // fault counter, buffered UART output and the complete device-event record.
  // The frozen region map is not serialized -- it is re-derived by the
  // constructor -- but its identity is fingerprinted into the stream, so a
  // snapshot taken under a different memory map is rejected, not silently
  // re-based onto it.
  //
  // RestoreCheckpoint validates version, page size, fingerprint and every
  // bound BEFORE committing anything: it fills local structures and swaps them
  // in only after the whole section decoded cleanly.
  // --------------------------------------------------------------------
  void SaveCheckpoint(CheckpointWriter* writer) const;
  bool RestoreCheckpoint(CheckpointReader* reader, std::string* detail);

  // Identity of the frozen region map (names, bases, sizes, kinds, permissions).
  uint64_t StateFingerprint() const;

  bool finished() const { return finished_; }
  bool passed() const { return passed_; }
  uint64_t exit_code() const { return exit_code_; }
  uint64_t access_fault_count() const { return access_faults_; }

  const std::vector<DeviceEvent>& device_events() const { return device_events_; }
  const std::string& uart_output() const { return uart_; }

 private:
  enum class RegionKind { kRam, kRom, kUart, kTestHarness, kClint };

  struct Region {
    const char* name;
    uint64_t base;
    uint64_t size;
    RegionKind kind;
    bool writable;
    bool executable;
    bool readable;
  };

  const Region* Lookup(uint64_t address) const;

  uint8_t* BytePointer(uint64_t address);
  const uint8_t* BytePointer(uint64_t address) const;

  std::map<uint64_t, std::vector<uint8_t>> pages_;
  std::vector<Region> regions_;

  bool finished_ = false;
  bool passed_ = false;
  uint64_t exit_code_ = 0;
  uint64_t input_word_ = 0;
  uint64_t access_faults_ = 0;
  std::string uart_;
  std::vector<DeviceEvent> device_events_;
};

}  // namespace mosaic

#endif  // MOSAIC_MEMORY_MODEL_H_