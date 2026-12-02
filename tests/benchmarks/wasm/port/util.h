// SPDX-License-Identifier: Apache-2.0
#ifndef MOSAIC_WASM_DHRY_UTIL_H_
#define MOSAIC_WASM_DHRY_UTIL_H_

extern volatile int g_dhry_runs;

#undef NUMBER_OF_RUNS
#define NUMBER_OF_RUNS g_dhry_runs

void setStats(int enable);
long wasm_dhry_time(void);

#define time(p) wasm_dhry_time()

#endif
