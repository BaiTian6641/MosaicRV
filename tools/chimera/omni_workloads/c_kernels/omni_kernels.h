/* SPDX-License-Identifier: Apache-2.0 */
/* Freestanding same-C-source benchmark kernels for Chimera-Omni Wave 25.
 * Compiled identically across RVA23 (GCC 16.2), x86-64, AArch64, Thumb-2,
 * and Wasm32 (Clang 21) for apples-to-apples codegen & cycle evaluation.
 */
#ifndef OMNI_KERNELS_H_
#define OMNI_KERNELS_H_

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

uint32_t omni_crc32_bench(uint32_t n_bytes, uint32_t seed);
uint32_t omni_mat_vec_dot(uint32_t rounds);
uint32_t omni_state_fsm_crc(uint32_t steps, uint32_t seed);
uint32_t omni_bitmanip_mix(uint32_t iters, uint32_t seed);
uint64_t omni_run_all(void);

#ifdef __cplusplus
}
#endif

#endif /* OMNI_KERNELS_H_ */
