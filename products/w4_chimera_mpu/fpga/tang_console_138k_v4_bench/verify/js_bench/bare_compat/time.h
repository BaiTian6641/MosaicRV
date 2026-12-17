/* SPDX-License-Identifier: Apache-2.0 */
#ifndef _JS_BARE_TIME_H_
#define _JS_BARE_TIME_H_
#include <stdint.h>
typedef int64_t time_t;
typedef int64_t suseconds_t;
struct timespec { time_t tv_sec; long tv_nsec; };
struct tm {
    int tm_sec, tm_min, tm_hour, tm_mday, tm_mon, tm_year;
    int tm_wday, tm_yday, tm_isdst;
    long tm_gmtoff;
    const char *tm_zone;
};
#define CLOCK_REALTIME  0
#define CLOCK_MONOTONIC 1
int clock_gettime(int clk_id, struct timespec *tp);
struct tm *gmtime(const time_t *timep);
struct tm *localtime(const time_t *timep);
struct tm *localtime_r(const time_t *timep, struct tm *result);
time_t mktime(struct tm *tm);
#endif
