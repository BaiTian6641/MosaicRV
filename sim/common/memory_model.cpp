#include "memory_model.h"

#include <cstdio>
#include <utility>

#include "mosaic_platform.h"

namespace mosaic {
namespace {

const uint64_t kPageSize = 4096;

}  // namespace

const char* AccessStatusName(AccessStatus status) {
  switch (status) {
    case AccessStatus::kOk: return "ok";
    case AccessStatus::kAccessFault: return "access-fault";
    case AccessStatus::kReadOnly: return "read-only";
    case AccessStatus::kUnaligned: return "unaligned";
    case AccessStatus::kDeviceError: return "device-error";
  }
  return "unknown";
}

MemoryModel::MemoryModel() {
  regions_ = {
      {"boot_rom", MOSAIC_BOOT_ROM_BASE, MOSAIC_BOOT_ROM_SIZE, RegionKind::kRom, false, true, true},
      {"uart", MOSAIC_UART_BASE, MOSAIC_UART_SIZE, RegionKind::kUart, true, false, true},
      {"test_harness", MOSAIC_TEST_HARNESS_BASE, MOSAIC_TEST_HARNESS_SIZE,
       RegionKind::kTestHarness, true, false, true},
      {"clint", MOSAIC_CLINT_BASE, MOSAIC_CLINT_SIZE, RegionKind::kClint, true, false, true},
      {"ram", MOSAIC_RAM_BASE, MOSAIC_RAM_SIZE, RegionKind::kRam, true, true, true},
  };
}

const MemoryModel::Region* MemoryModel::Lookup(uint64_t address) const {
  for (const Region& region : regions_) {
    if (address >= region.base && address < region.base + region.size) return &region;
  }
  return nullptr;
}

uint8_t* MemoryModel::BytePointer(uint64_t address) {
  const uint64_t page_index = address / kPageSize;
  auto it = pages_.find(page_index);
  if (it == pages_.end()) {
    std::vector<uint8_t> page(kPageSize, 0);
    it = pages_.emplace(page_index, std::move(page)).first;
  }
  return &it->second[address % kPageSize];
}

const uint8_t* MemoryModel::BytePointer(uint64_t address) const {
  const uint64_t page_index = address / kPageSize;
  auto it = pages_.find(page_index);
  if (it == pages_.end()) return nullptr;
  return &it->second[address % kPageSize];
}

bool MemoryModel::LoadImage(const Image& image, std::string* detail) {
  for (const Segment& segment : image.segments) {
    for (uint64_t offset = 0; offset < segment.memsz; ++offset) {
      const uint64_t address = segment.vaddr + offset;
      const Region* region = Lookup(address);
      if (region == nullptr) {
        char text[192];
        std::snprintf(text, sizeof(text),
                      "image segment at 0x%llx covers 0x%llx, which is outside the %s memory map",
                      static_cast<unsigned long long>(segment.vaddr),
                      static_cast<unsigned long long>(address), MOSAIC_PROFILE_NAME);
        *detail = text;
        return false;
      }
    }
    for (uint64_t i = 0; i < segment.filesz; ++i) {
      *BytePointer(segment.vaddr + i) = segment.data[i];
    }
    // The memsz-filesz tail is .bss: explicit zero, not a whole-memory reset.
    for (uint64_t i = segment.filesz; i < segment.memsz; ++i) {
      *BytePointer(segment.vaddr + i) = 0;
    }
  }
  detail->clear();
  return true;
}

AccessStatus MemoryModel::Read(uint64_t address, unsigned size, uint64_t* value) {
  if (size != 1 && size != 2 && size != 4 && size != 8) return AccessStatus::kUnaligned;
  if (address % size != 0) return AccessStatus::kUnaligned;

  const Region* region = Lookup(address);
  if (region == nullptr || !region->readable) {
    ++access_faults_;
    return AccessStatus::kAccessFault;
  }
  // The whole access must lie inside one region; straddling a boundary would let
  // a single instruction see two different PMA rules.
  if (address + size > region->base + region->size) {
    ++access_faults_;
    return AccessStatus::kAccessFault;
  }

  if (address == MOSAIC_FROMHOST) {
    *value = input_word_;
    return AccessStatus::kOk;
  }
  if (region->kind == RegionKind::kTestHarness) {
    // The device region is mapped but this build defines no registers in it: the
    // protocol moved into RAM. An access here faults rather than silently
    // returning zero, so firmware written against the old placement fails loudly.
    ++access_faults_;
    return AccessStatus::kAccessFault;
  }
  if (region->kind == RegionKind::kClint) {
    *value = 0;
    return AccessStatus::kOk;
  }

  uint64_t result = 0;
  for (unsigned i = 0; i < size; ++i) {
    const uint8_t byte = *BytePointer(address + i);
    result |= static_cast<uint64_t>(byte) << (8 * i);
  }
  *value = result;
  return AccessStatus::kOk;
}

AccessStatus MemoryModel::Write(uint64_t address, unsigned size, uint64_t value) {
  if (size != 1 && size != 2 && size != 4 && size != 8) return AccessStatus::kUnaligned;
  if (address % size != 0) return AccessStatus::kUnaligned;

  const Region* region = Lookup(address);
  if (region == nullptr) {
    ++access_faults_;
    return AccessStatus::kAccessFault;
  }
  if (!region->writable) {
    ++access_faults_;
    return AccessStatus::kReadOnly;
  }
  if (address + size > region->base + region->size) {
    ++access_faults_;
    return AccessStatus::kAccessFault;
  }

  // Protocol notification observes an ordinary RAM store. The word must also
  // remain readable as RAM for HTIF polling and independent memory comparison.
  if (address == MOSAIC_TOHOST) {
    if (value != 0) {
      finished_ = true;
      passed_ = (value & 1u) != 0;
      exit_code_ = value;
    }
  }
  if (address == MOSAIC_FROMHOST) {
    device_events_.push_back({address, value, true});
    input_word_ = value;  // lets a program hand data back to the harness
    return AccessStatus::kOk;
  }

  device_events_.push_back({address, value, true});

  switch (region->kind) {
    case RegionKind::kUart:
      if (size == 1) uart_.push_back(static_cast<char>(value & 0xff));
      else if (address == MOSAIC_UART_BASE) {
        for (unsigned i = 0; i < size; ++i) {
          uart_.push_back(static_cast<char>((value >> (8 * i)) & 0xff));
        }
      }
      return AccessStatus::kOk;

    case RegionKind::kTestHarness:
      if (address == MOSAIC_TOHOST) {
        if (value != 0) {
          finished_ = true;
          passed_ = (value & 1u) != 0;
          exit_code_ = value;
        }
        return AccessStatus::kOk;
      }
      if (address == MOSAIC_FROMHOST) {
        input_word_ = value;  // lets a program hand data back to the harness
        return AccessStatus::kOk;
      }
      ++access_faults_;
      return AccessStatus::kAccessFault;

    case RegionKind::kClint:
    case RegionKind::kRam:
    case RegionKind::kRom:
      for (unsigned i = 0; i < size; ++i) {
        *BytePointer(address + i) = static_cast<uint8_t>((value >> (8 * i)) & 0xff);
      }
      return AccessStatus::kOk;
  }
  return AccessStatus::kAccessFault;
}

bool MemoryModel::ReadSignature(std::vector<uint64_t>* words) const {
  words->clear();
  for (int i = 0; i < MOSAIC_SIGNATURE_WORDS; ++i) {
    const uint64_t address = MOSAIC_SIGNATURE_ADDR + static_cast<uint64_t>(i) * 8;
    const Region* region = Lookup(address);
    if (region == nullptr || !region->readable) return false;
    uint64_t value = 0;
    for (unsigned b = 0; b < 8; ++b) {
      const uint8_t* byte = BytePointer(address + b);
      if (byte == nullptr) return false;
      value |= static_cast<uint64_t>(*byte) << (8 * b);
    }
    words->push_back(value);
  }
  return true;
}

// ============================================================================
// V-039 checkpoint round trip. The encoding is versioned and explicit; every
// count is bounded so a corrupt or hostile stream is rejected, never trusted.
// ============================================================================

namespace {

// Bump when the encoding below changes incompatibly; older snapshots are then
// rejected instead of misread.
constexpr uint32_t kMemoryCheckpointVersion = 1;

// Generous but real bounds: a snapshot holds at most every page of the frozen
// map, and the harness's audit trails are bounded by the run's cycle budget.
constexpr uint64_t kMaxPages = 1u << 20;
constexpr uint64_t kMaxUartBytes = 1u << 24;
constexpr uint64_t kMaxDeviceEvents = 1u << 24;

uint64_t Fnv1a64(uint64_t hash, const void* data, size_t size) {
  const uint8_t* p = static_cast<const uint8_t*>(data);
  for (size_t i = 0; i < size; ++i) {
    hash ^= p[i];
    hash *= UINT64_C(0x100000001b3);
  }
  return hash;
}

uint64_t Fnv1a64Word(uint64_t hash, uint64_t word) {
  uint8_t bytes[8];
  for (unsigned i = 0; i < 8; ++i)
    bytes[i] = static_cast<uint8_t>(word >> (8 * i));
  return Fnv1a64(hash, bytes, sizeof(bytes));
}

}  // namespace

uint64_t MemoryModel::StateFingerprint() const {
  uint64_t hash = UINT64_C(0xcbf29ce484222325);
  hash = Fnv1a64Word(hash, regions_.size());
  for (const Region& region : regions_) {
    hash = Fnv1a64(hash, region.name, std::strlen(region.name));
    hash = Fnv1a64Word(hash, region.base);
    hash = Fnv1a64Word(hash, region.size);
    hash = Fnv1a64Word(hash, static_cast<uint64_t>(region.kind));
    hash = Fnv1a64Word(hash, region.writable ? 1 : 0);
    hash = Fnv1a64Word(hash, region.executable ? 1 : 0);
    hash = Fnv1a64Word(hash, region.readable ? 1 : 0);
  }
  return hash;
}

void MemoryModel::SaveCheckpoint(CheckpointWriter* writer) const {
  writer->U32(kMemoryCheckpointVersion);
  writer->U32(static_cast<uint32_t>(kPageSize));
  writer->U64(StateFingerprint());
  writer->U64(pages_.size());
  for (const auto& page : pages_) {
    writer->U64(page.first);
    writer->Bytes(page.second.data(), page.second.size());
  }
  writer->Bool(finished_);
  writer->Bool(passed_);
  writer->U64(exit_code_);
  writer->U64(input_word_);
  writer->U64(access_faults_);
  writer->U64(uart_.size());
  writer->Bytes(uart_.data(), uart_.size());
  writer->U64(device_events_.size());
  for (const DeviceEvent& event : device_events_) {
    writer->U64(event.address);
    writer->U64(event.value);
    writer->Bool(event.is_write);
  }
}

bool MemoryModel::RestoreCheckpoint(CheckpointReader* reader, std::string* detail) {
  uint32_t version = 0;
  uint32_t page_size = 0;
  uint64_t fingerprint = 0;
  uint64_t page_count = 0;
  if (!reader->U32(&version) || !reader->U32(&page_size) || !reader->U64(&fingerprint) ||
      !reader->Count(&page_count, kMaxPages)) {
    *detail = "memory-model checkpoint header truncated: " + reader->error();
    return false;
  }
  if (version != kMemoryCheckpointVersion) {
    *detail = "memory-model checkpoint version " + std::to_string(version) +
              " is not the supported version " + std::to_string(kMemoryCheckpointVersion);
    return false;
  }
  if (page_size != kPageSize) {
    *detail = "memory-model checkpoint page size " + std::to_string(page_size) +
              " does not match this build's " + std::to_string(kPageSize);
    return false;
  }
  if (fingerprint != StateFingerprint()) {
    *detail = "memory-model checkpoint was taken under a different region map "
              "(fingerprint mismatch): the snapshot is incompatible with this build";
    return false;
  }

  // Decode everything into locals and commit only on a clean section: a
  // rejected snapshot must never leave the model half-restored.
  std::map<uint64_t, std::vector<uint8_t>> pages;
  for (uint64_t i = 0; i < page_count; ++i) {
    uint64_t index = 0;
    if (!reader->U64(&index)) {
      *detail = "memory-model checkpoint page table truncated: " + reader->error();
      return false;
    }
    if (index > UINT64_MAX / kPageSize || pages.count(index) != 0) {
      *detail = "memory-model checkpoint page index is overflowing or duplicated";
      return false;
    }
    const uint64_t base = index * kPageSize;
    const Region* region = Lookup(base);
    if (region == nullptr || base + kPageSize > region->base + region->size) {
      char text[64];
      std::snprintf(text, sizeof(text), "0x%llx", static_cast<unsigned long long>(base));
      *detail = std::string("memory-model checkpoint names page ") + text +
                ", which is not a full page of the frozen map";
      return false;
    }
    std::vector<uint8_t> bytes(kPageSize);
    if (!reader->Bytes(bytes.data(), bytes.size())) {
      char text[64];
      std::snprintf(text, sizeof(text), "0x%llx", static_cast<unsigned long long>(base));
      *detail = std::string("memory-model checkpoint page ") + text +
                " truncated: " + reader->error();
      return false;
    }
    pages.emplace(index, std::move(bytes));
  }

  bool finished = false;
  bool passed = false;
  uint64_t exit_code = 0;
  uint64_t input_word = 0;
  uint64_t access_faults = 0;
  uint64_t uart_size = 0;
  uint64_t event_count = 0;
  if (!reader->Bool(&finished) || !reader->Bool(&passed) || !reader->U64(&exit_code) ||
      !reader->U64(&input_word) || !reader->U64(&access_faults) ||
      !reader->Count(&uart_size, kMaxUartBytes)) {
    *detail = "memory-model checkpoint protocol state truncated: " + reader->error();
    return false;
  }
  std::string uart(uart_size, '\0');
  if (!reader->Bytes(uart.data(), uart.size())) {
    *detail = "memory-model checkpoint UART buffer truncated: " + reader->error();
    return false;
  }
  if (!reader->Count(&event_count, kMaxDeviceEvents)) {
    *detail = "memory-model checkpoint device-event count truncated: " + reader->error();
    return false;
  }
  std::vector<DeviceEvent> events;
  events.reserve(static_cast<size_t>(event_count));
  for (uint64_t i = 0; i < event_count; ++i) {
    DeviceEvent event;
    uint8_t is_write = 0;
    if (!reader->U64(&event.address) || !reader->U64(&event.value) || !reader->U8(&is_write)) {
      *detail = "memory-model checkpoint device events truncated: " + reader->error();
      return false;
    }
    if (is_write > 1) {
      *detail = "memory-model checkpoint device event flag is not 0 or 1";
      return false;
    }
    event.is_write = (is_write != 0);
    events.push_back(event);
  }
  if (!reader->AtEnd()) {
    *detail = "memory-model checkpoint section has " +
              std::to_string(reader->remaining()) + " trailing bytes";
    return false;
  }

  pages_ = std::move(pages);
  finished_ = finished;
  passed_ = passed;
  exit_code_ = exit_code;
  input_word_ = input_word;
  access_faults_ = access_faults;
  uart_ = std::move(uart);
  device_events_ = std::move(events);
  return true;
}

}  // namespace mosaic