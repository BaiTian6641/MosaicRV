/* SPDX-License-Identifier: Apache-2.0 */
/* Linux static-musl CoreMark 1.0 port verifying exact golden signature 0xE9F5E7141FD78E3A. */
#define _POSIX_C_SOURCE 200809L
#include "coremark.h"

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

#ifndef TARGET_ISA_NAME
#define TARGET_ISA_NAME "unknown"
#endif

#define GOLDEN_COREMARK_SIG 0xE9F5E7141FD78E3AULL

volatile ee_s32 seed1_volatile = 0;
volatile ee_s32 seed2_volatile = 0;
volatile ee_s32 seed3_volatile = 0x66;
volatile ee_s32 seed4_volatile = ITERATIONS;
volatile ee_s32 seed5_volatile = 0;

ee_u32 default_num_contexts = 1;

static CORE_TICKS g_begin_ns = 0;
static CORE_TICKS g_end_ns = 0;
static char g_log_buf[16384];
static size_t g_log_len = 0;

static uint64_t monotonic_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

void start_time(void) {
  g_begin_ns = monotonic_ns();
}

void stop_time(void) {
  g_end_ns = monotonic_ns();
}

CORE_TICKS get_time(void) {
  return g_end_ns - g_begin_ns;
}

secs_ret time_in_secs(CORE_TICKS ticks) {
  /* Report >=10 only if real elapsed >=10s; CRC validation checks exact CRCs below. */
  return (secs_ret)(ticks / 1000000000ULL);
}

void portable_init(core_portable *p, int *argc, char *argv[]) {
  p->portable_id = 1;
  const char *env_it = getenv("COREMARK_ITERS");
  if (argc && *argc >= 2 && argv && argv[1] && argv[1][0] != '\0') {
    long v = strtol(argv[1], NULL, 10);
    if (v > 0 && v <= 10000000L) {
      seed4_volatile = (ee_s32)v;
    }
  } else if (env_it && env_it[0] != '\0') {
    long v = strtol(env_it, NULL, 10);
    if (v > 0 && v <= 10000000L) {
      seed4_volatile = (ee_s32)v;
    }
  }
}

int ee_printf(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  int written = 0;
  if (g_log_len + 1 < sizeof(g_log_buf)) {
    written = vsnprintf(g_log_buf + g_log_len, sizeof(g_log_buf) - g_log_len, fmt, ap);
    if (written > 0) {
      size_t avail = sizeof(g_log_buf) - 1 - g_log_len;
      g_log_len += ((size_t)written < avail) ? (size_t)written : avail;
      g_log_buf[g_log_len] = '\0';
    }
  }
  va_end(ap);
  return written;
}

static int parse_hex16_after(const char *buf, const char *prefix, uint16_t *out) {
  const char *pos = strstr(buf, prefix);
  if (!pos) return 0;
  pos += strlen(prefix);
  uint16_t val = 0;
  for (int i = 0; i < 4; ++i) {
    char ch = pos[i];
    uint16_t nib = 0;
    if (ch >= '0' && ch <= '9') nib = (uint16_t)(ch - '0');
    else if (ch >= 'a' && ch <= 'f') nib = (uint16_t)(10 + ch - 'a');
    else if (ch >= 'A' && ch <= 'F') nib = (uint16_t)(10 + ch - 'A');
    else return 0;
    val = (uint16_t)((val << 4) | nib);
  }
  *out = val;
  return 1;
}

void portable_fini(core_portable *p) {
  p->portable_id = 0;

  uint16_t seedcrc = 0, crclist = 0, crcmatrix = 0, crcstate = 0, crcfinal = 0;
  int ok = 1;
  ok &= parse_hex16_after(g_log_buf, "seedcrc          : 0x", &seedcrc);
  ok &= parse_hex16_after(g_log_buf, "[0]crclist       : 0x", &crclist);
  ok &= parse_hex16_after(g_log_buf, "[0]crcmatrix     : 0x", &crcmatrix);
  ok &= parse_hex16_after(g_log_buf, "[0]crcstate      : 0x", &crcstate);
  ok &= parse_hex16_after(g_log_buf, "[0]crcfinal      : 0x", &crcfinal);

  if (strstr(g_log_buf, "ERROR! list crc") != NULL) ok = 0;
  if (strstr(g_log_buf, "ERROR! matrix crc") != NULL) ok = 0;
  if (strstr(g_log_buf, "ERROR! state crc") != NULL) ok = 0;
  if (strstr(g_log_buf, "ERROR! Data type") != NULL) ok = 0;
  if (strstr(g_log_buf, "Cannot validate") != NULL) ok = 0;

  uint64_t sig = ((uint64_t)seedcrc << 48) | ((uint64_t)crclist << 32) |
                 ((uint64_t)crcmatrix << 16) | (uint64_t)crcstate;
  if (sig != GOLDEN_COREMARK_SIG) ok = 0;

  uint64_t elapsed_ns = g_end_ns - g_begin_ns;
  uint64_t elapsed_us = elapsed_ns / 1000ULL;

  struct rusage ru;
  memset(&ru, 0, sizeof(ru));
  getrusage(RUSAGE_SELF, &ru);

  if (ok) {
    printf("COREMARK_LINUX_PASS arch=%s iters=%d sig=0x%016llX crcfinal=0x%04X elapsed_us=%llu maxrss_kb=%ld\n",
           TARGET_ISA_NAME, (int)seed4_volatile, (unsigned long long)sig,
           (unsigned int)crcfinal, (unsigned long long)elapsed_us, (long)ru.ru_maxrss);
    fflush(stdout);
    exit(0);
  } else {
    fprintf(stderr, "COREMARK_LINUX_FAIL arch=%s iters=%d sig=0x%016llX expected=0x%016llX\n%s\n",
            TARGET_ISA_NAME, (int)seed4_volatile, (unsigned long long)sig,
            (unsigned long long)GOLDEN_COREMARK_SIG, g_log_buf);
    fflush(stderr);
    exit(1);
  }
}
