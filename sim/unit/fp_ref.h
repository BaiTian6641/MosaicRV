// RISC-V F 2.2, Subnormal Arithmetic: tininess is detected after rounding.
// The host supplies rounded bits and inexactness, not this architectural policy.
#ifndef MOSAIC_UNIT_FP_REF_H_
#define MOSAIC_UNIT_FP_REF_H_

#include <cstdint>

namespace mosaic_ref {

inline uint32_t AfterRoundingFlags(uint32_t flags, uint64_t bits, bool single) {
  constexpr uint32_t kNx = 1u << 0;
  constexpr uint32_t kUf = 1u << 1;
  const uint64_t exponent_mask = single ? 0x7F800000ull : 0x7FF0000000000000ull;
  const uint32_t underflow =
      ((flags & kNx) != 0 && (bits & exponent_mask) == 0) ? kUf : 0;
  return (flags & ~kUf) | underflow;
}

}  // namespace mosaic_ref

#endif  // MOSAIC_UNIT_FP_REF_H_
