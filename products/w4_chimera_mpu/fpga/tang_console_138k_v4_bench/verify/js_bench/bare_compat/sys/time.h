/* SPDX-License-Identifier: Apache-2.0 */
#ifndef _JS_BARE_SYS_TIME_H_
#define _JS_BARE_SYS_TIME_H_
#include <time.h>
struct timeval { time_t tv_sec; suseconds_t tv_usec; };
struct timezone { int tz_minuteswest; int tz_dsttime; };
int gettimeofday(struct timeval *tv, struct timezone *tz);
#endif
