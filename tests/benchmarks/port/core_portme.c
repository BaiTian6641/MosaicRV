// SPDX-License-Identifier: Apache-2.0
// Bare-metal CoreMark 1.0 + shared RAM console port for MosaicRV.
#include "bench_mmap.h"
#include "coremark.h"

#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

#if defined(VALIDATION_RUN) && VALIDATION_RUN
volatile ee_s32 seed1_volatile = 0x3415;
volatile ee_s32 seed2_volatile = 0x3415;
#else
volatile ee_s32 seed1_volatile = 0;
volatile ee_s32 seed2_volatile = 0;
#endif
volatile ee_s32 seed3_volatile = 0x66;
volatile ee_s32 seed4_volatile = ITERATIONS;
volatile ee_s32 seed5_volatile = 0;

ee_u32 default_num_contexts = 1;
volatile unsigned long mosaic_bench_status = 0;

static CORE_TICKS begin_tick = 0;
static CORE_TICKS end_tick = 0;
static uint64_t begin_instret = 0;
static uint64_t end_instret = 0;

void start_time(void) {
  begin_instret = bench_read_minstret();
  begin_tick = bench_read_mcycle();
}

void stop_time(void) {
  end_tick = bench_read_mcycle();
  end_instret = bench_read_minstret();
  volatile uint64_t *telem_cycles = (volatile uint64_t *)BENCH_TELEM_CYCLES;
  volatile uint64_t *telem_instret = (volatile uint64_t *)BENCH_TELEM_INSTRET;
  volatile uint64_t *telem_iters = (volatile uint64_t *)BENCH_TELEM_ITERS;
  *telem_cycles = end_tick - begin_tick;
  *telem_instret = end_instret - begin_instret;
  *telem_iters = (uint64_t)ITERATIONS;
}

CORE_TICKS get_time(void) {
  return end_tick - begin_tick;
}

// Virtual 100 MHz clock solely for CoreMark's time_in_secs reporting hook;
// real cycle & instret telemetry are recorded via mcycle/minstret.
secs_ret time_in_secs(CORE_TICKS ticks) {
  return (secs_ret)(ticks / 100000000ULL);
}

void portable_init(core_portable *p, int *argc, char *argv[]) {
  (void)argc;
  (void)argv;
  p->portable_id = 1;
  if (sizeof(ee_ptr_int) != sizeof(void *) || sizeof(ee_u32) != 4) {
    ee_printf("ERROR! port data type widths\n");
  }
}

static void console_putc(char c) {
  volatile uint64_t *len_ptr = (volatile uint64_t *)BENCH_CONSOLE_LEN;
  volatile uint8_t *buf = (volatile uint8_t *)BENCH_CONSOLE_BUF;
  uint64_t len = *len_ptr;
  if (len + 1u < BENCH_CONSOLE_CAP) {
    buf[len] = (uint8_t)c;
    buf[len + 1u] = 0;
    *len_ptr = len + 1u;
  }
}

static int console_str(const char *s) {
  int n = 0;
  if (!s) s = "(null)";
  while (*s) {
    console_putc(*s++);
    ++n;
  }
  return n;
}

static int console_num(uint64_t val, unsigned base, unsigned width, char pad, int upper) {
  char digits[32];
  const char *alpha = upper ? "0123456789ABCDEF" : "0123456789abcdef";
  unsigned n = 0;
  do {
    digits[n++] = alpha[val % base];
    val /= base;
  } while (val != 0);
  int count = (int)n;
  while (width > n) {
    console_putc(pad);
    --width;
    ++count;
  }
  while (n > 0) {
    console_putc(digits[--n]);
  }
  return count;
}

int ee_printf(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  int n = 0;
  while (*fmt) {
    if (*fmt != '%') {
      console_putc(*fmt++);
      ++n;
      continue;
    }
    ++fmt;
    int left_align = 0;
    char pad = ' ';
    unsigned width = 0;
    int lcount = 0;
    while (*fmt == '-' || *fmt == '0') {
      if (*fmt == '-') left_align = 1;
      else if (*fmt == '0' && !left_align) pad = '0';
      ++fmt;
    }
    while (*fmt >= '0' && *fmt <= '9') {
      width = width * 10u + (unsigned)(*fmt - '0');
      ++fmt;
    }
    while (*fmt == 'l') {
      ++lcount;
      ++fmt;
    }
    char kind = *fmt ? *fmt++ : '\0';
    if (!kind) break;
    if (kind == 's') {
      const char *s = va_arg(ap, const char *);
      if (!s) s = "(null)";
      unsigned slen = 0;
      while (s[slen]) ++slen;
      if (!left_align) {
        while (width > slen) {
          console_putc(' ');
          --width;
          ++n;
        }
      }
      n += console_str(s);
      if (left_align) {
        while (width > slen) {
          console_putc(' ');
          --width;
          ++n;
        }
      }
    } else if (kind == 'c') {
      console_putc((char)va_arg(ap, int));
      ++n;
    } else if (kind == 'd' || kind == 'i') {
      int64_t v = (lcount >= 2) ? (int64_t)va_arg(ap, long long)
                : (lcount == 1) ? (int64_t)va_arg(ap, long)
                                : (int64_t)va_arg(ap, int);
      uint64_t u;
      if (v < 0) {
        console_putc('-');
        ++n;
        u = 0ULL - (uint64_t)v;
        if (width > 0) --width;
      } else {
        u = (uint64_t)v;
      }
      n += console_num(u, 10u, width, pad, 0);
    } else if (kind == 'u' || kind == 'x' || kind == 'X') {
      uint64_t u = (lcount >= 2) ? (uint64_t)va_arg(ap, unsigned long long)
                 : (lcount == 1) ? (uint64_t)va_arg(ap, unsigned long)
                                 : (uint64_t)va_arg(ap, unsigned int);
      n += console_num(u, (kind == 'u') ? 10u : 16u, width, pad, (kind == 'X'));
    } else if (kind == 'p') {
      uintptr_t p = (uintptr_t)va_arg(ap, void *);
      n += console_str("0x");
      n += console_num((uint64_t)p, 16u, 16u, '0', 0);
    } else if (kind == '%') {
      console_putc('%');
      ++n;
    } else {
      console_putc('?');
      ++n;
    }
  }
  va_end(ap);
  return n;
}

static int buf_contains(const volatile uint8_t *buf, uint64_t len, const char *needle) {
  size_t nlen = 0;
  while (needle[nlen]) ++nlen;
  if (nlen == 0 || len < nlen) return 0;
  for (uint64_t i = 0; i + nlen <= len; ++i) {
    size_t j = 0;
    while (j < nlen && (char)buf[i + j] == needle[j]) ++j;
    if (j == nlen) return 1;
  }
  return 0;
}

static int parse_hex16_after(const volatile uint8_t *buf, uint64_t len,
                             const char *prefix, uint16_t *out) {
  size_t plen = 0;
  while (prefix[plen]) ++plen;
  if (len < plen + 4u) return 0;
  for (uint64_t i = 0; i + plen + 4u <= len; ++i) {
    size_t j = 0;
    while (j < plen && (char)buf[i + j] == prefix[j]) ++j;
    if (j == plen) {
      uint16_t val = 0;
      for (size_t k = 0; k < 4; ++k) {
        char ch = (char)buf[i + plen + k];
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
  }
  return 0;
}

void portable_fini(core_portable *p) {
  p->portable_id = 0;

  const volatile uint64_t *len_ptr = (const volatile uint64_t *)BENCH_CONSOLE_LEN;
  const volatile uint8_t *buf = (const volatile uint8_t *)BENCH_CONSOLE_BUF;
  uint64_t len = *len_ptr;
  if (len >= BENCH_CONSOLE_CAP) len = BENCH_CONSOLE_CAP - 1u;

  uint16_t seedcrc = 0, crclist = 0, crcmatrix = 0, crcstate = 0, crcfinal = 0;
  int has_seed = parse_hex16_after(buf, len, "seedcrc          : 0x", &seedcrc);
  int has_list = parse_hex16_after(buf, len, "[0]crclist       : 0x", &crclist);
  int has_mat  = parse_hex16_after(buf, len, "[0]crcmatrix     : 0x", &crcmatrix);
  int has_st   = parse_hex16_after(buf, len, "[0]crcstate      : 0x", &crcstate);
  int has_fin  = parse_hex16_after(buf, len, "[0]crcfinal      : 0x", &crcfinal);

  int errors = 0;
  if (!has_seed || !has_list || !has_mat || !has_st || !has_fin) ++errors;
  if (buf_contains(buf, len, "ERROR! list crc")) ++errors;
  if (buf_contains(buf, len, "ERROR! matrix crc")) ++errors;
  if (buf_contains(buf, len, "ERROR! state crc")) ++errors;
  if (buf_contains(buf, len, "ERROR! Data type")) ++errors;
  if (buf_contains(buf, len, "list_head structure too big")) ++errors;
  if (buf_contains(buf, len, "Cannot validate")) ++errors;

  if (seedcrc == 0xe9f5u) {
    if (crclist != 0xe714u || crcmatrix != 0x1fd7u || crcstate != 0x8e3au) ++errors;
  } else if (seedcrc == 0x18f2u) {
    if (crclist != 0xe3c1u || crcmatrix != 0x0747u || crcstate != 0x8d84u) ++errors;
  } else {
    ++errors;
  }

  uint64_t timed_cycles = end_tick - begin_tick;
  uint64_t timed_instret = end_instret - begin_instret;

  volatile uint64_t *sig = (volatile uint64_t *)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x434f524500000000ULL | (uint64_t)(uint32_t)errors;
  sig[1] = ((uint64_t)seedcrc << 48) | ((uint64_t)crclist << 32) |
           ((uint64_t)crcmatrix << 16) | (uint64_t)crcstate;
  sig[2] = ((uint64_t)crcfinal << 32) | (uint64_t)(uint32_t)ITERATIONS;
  sig[3] = (errors == 0) ? BENCH_STAMP_COREMARK : (0xBAD0C0DE00000000ULL | (uint64_t)(uint32_t)errors);

  if (errors == 0) {
    ee_printf(
        "COREMARK_PASS_STAMP=0x%016llx iterations=%u timed_cycles=%llu timed_instret=%llu "
        "seedcrc=0x%04x crclist=0x%04x crcmatrix=0x%04x crcstate=0x%04x crcfinal=0x%04x\n",
        (unsigned long long)BENCH_STAMP_COREMARK,
        (unsigned int)ITERATIONS,
        (unsigned long long)timed_cycles,
        (unsigned long long)timed_instret,
        seedcrc, crclist, crcmatrix, crcstate, crcfinal);
  } else {
    ee_printf(
        "COREMARK_FAIL errors=%d iterations=%u timed_cycles=%llu timed_instret=%llu "
        "seedcrc=0x%04x crclist=0x%04x crcmatrix=0x%04x crcstate=0x%04x crcfinal=0x%04x\n",
        errors, (unsigned int)ITERATIONS,
        (unsigned long long)timed_cycles,
        (unsigned long long)timed_instret,
        seedcrc, crclist, crcmatrix, crcstate, crcfinal);
  }

  mosaic_bench_status = (unsigned long)errors;
}

__attribute__((optimize("no-tree-loop-distribute-patterns")))
void *memcpy(void *destination, const void *source, size_t n) {
  unsigned char *d = (unsigned char *)destination;
  const unsigned char *s = (const unsigned char *)source;
  for (size_t i = 0; i < n; ++i) d[i] = s[i];
  return destination;
}

__attribute__((optimize("no-tree-loop-distribute-patterns")))
void *memset(void *destination, int value, size_t n) {
  unsigned char *d = (unsigned char *)destination;
  for (size_t i = 0; i < n; ++i) d[i] = (unsigned char)value;
  return destination;
}

__attribute__((optimize("no-tree-loop-distribute-patterns")))
void *memmove(void *destination, const void *source, size_t n) {
  unsigned char *d = (unsigned char *)destination;
  const unsigned char *s = (const unsigned char *)source;
  if ((uintptr_t)d < (uintptr_t)s) {
    for (size_t i = 0; i < n; ++i) d[i] = s[i];
  } else if ((uintptr_t)d > (uintptr_t)s) {
    for (size_t i = n; i > 0; --i) d[i - 1] = s[i - 1];
  }
  return destination;
}
