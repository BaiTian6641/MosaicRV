// SPDX-License-Identifier: Apache-2.0
#ifndef MOSAIC_WASM_DHRY_STDIO_H_
#define MOSAIC_WASM_DHRY_STDIO_H_

int wasm_noop_printf(const char *, ...);
#define printf wasm_noop_printf

#endif
