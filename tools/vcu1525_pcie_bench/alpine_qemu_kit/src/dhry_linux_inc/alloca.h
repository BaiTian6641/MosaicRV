/* SPDX-License-Identifier: Apache-2.0 */
/* Static-pool alloca shim for Dhrystone 2.2 so Ptr_Glob/Next_Ptr_Glob remain valid after dhrystone_main(). */
#ifndef MOSAIC_LINUX_DHRY_ALLOCA_H_
#define MOSAIC_LINUX_DHRY_ALLOCA_H_

#include <stddef.h>

void *dhry_static_alloc(size_t n);
#define alloca(n) dhry_static_alloc(n)

#endif /* MOSAIC_LINUX_DHRY_ALLOCA_H_ */
