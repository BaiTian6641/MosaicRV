// SPDX-License-Identifier: Apache-2.0
#ifndef MOSAIC_DHRY_UTIL_H_
#define MOSAIC_DHRY_UTIL_H_

#ifdef MOSAIC_DHRY_RUNS
#undef NUMBER_OF_RUNS
#define NUMBER_OF_RUNS MOSAIC_DHRY_RUNS
#endif

#define read_csr(name)                                                         \
  ({                                                                           \
    unsigned long _val;                                                        \
    __asm__ volatile("csrr %0, " #name : "=r"(_val));                          \
    _val;                                                                      \
  })

void setStats(int enable);

#endif  // MOSAIC_DHRY_UTIL_H_
