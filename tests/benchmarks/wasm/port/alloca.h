// SPDX-License-Identifier: Apache-2.0
#ifndef MOSAIC_WASM_DHRY_ALLOCA_H_
#define MOSAIC_WASM_DHRY_ALLOCA_H_

#include <stddef.h>
void *wasm_dhry_alloc(size_t n);
#define alloca(n) wasm_dhry_alloc(n)

#endif
