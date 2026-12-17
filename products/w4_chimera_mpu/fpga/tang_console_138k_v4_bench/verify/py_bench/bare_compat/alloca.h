/* SPDX-License-Identifier: Apache-2.0 */
#ifndef W15_BARE_ALLOCA_H_
#define W15_BARE_ALLOCA_H_
#ifndef alloca
#define alloca(n) __builtin_alloca(n)
#endif
#endif
