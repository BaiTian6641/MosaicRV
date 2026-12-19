/* SPDX-License-Identifier: Apache-2.0 */
/* Linux timing/run-count overrides included immediately after dhrystone.h in dhrystone_main.c. */
#ifndef MOSAIC_LINUX_DHRY_UTIL_H_
#define MOSAIC_LINUX_DHRY_UTIL_H_

#include <stdint.h>

long dhry_linux_now_ns(void);
void setStats(int enable);

#undef NUMBER_OF_RUNS
#define NUMBER_OF_RUNS 200

#undef CLOCK_TYPE
#define CLOCK_TYPE "clock_gettime(CLOCK_MONOTONIC)"

#undef HZ
#define HZ 1000000000

#undef Too_Small_Time
#define Too_Small_Time 1

#undef Start_Timer
#define Start_Timer() Begin_Time = dhry_linux_now_ns()

#undef Stop_Timer
#define Stop_Timer() End_Time = dhry_linux_now_ns()

#endif /* MOSAIC_LINUX_DHRY_UTIL_H_ */
