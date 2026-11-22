// SPDX-License-Identifier: Apache-2.0
// Bare-metal port header for unmodified EEMBC CoreMark 1.0 on MosaicRV.
#ifndef MOSAIC_CORE_PORTME_H_
#define MOSAIC_CORE_PORTME_H_

#include <stddef.h>
#include <stdint.h>

#ifndef ITERATIONS
#define ITERATIONS 1
#endif

#ifndef TOTAL_DATA_SIZE
#define TOTAL_DATA_SIZE 2000
#endif

#define HAS_FLOAT       0
#define HAS_TIME_H      0
#define USE_CLOCK       0
#define HAS_STDIO       0
#define HAS_PRINTF      0
#define MAIN_HAS_NOARGC 1
#define MAIN_HAS_NORETURN 0
#define MULTITHREAD     1
#define USE_PTHREAD     0
#define USE_FORK        0
#define USE_SOCKET      0
#define SEED_METHOD     SEED_VOLATILE
#define MEM_METHOD      MEM_STATIC
#define MEM_LOCATION    "MosaicRV 2MiB RAM (static 2000B)"
#define COMPILER_VERSION "GCC " __VERSION__
#ifndef COMPILER_FLAGS
#define COMPILER_FLAGS "-O2 -mcmodel=medany -mno-relax -ffreestanding -fno-builtin -nostdlib"
#endif

typedef int16_t  ee_s16;
typedef uint16_t ee_u16;
typedef int32_t  ee_s32;
typedef uint32_t ee_u32;
typedef uint8_t  ee_u8;
typedef double   ee_f32;
typedef uintptr_t ee_ptr_int;
typedef size_t   ee_size_t;
typedef uint64_t CORE_TICKS;
#define CORETIMETYPE uint64_t

#define align_mem(x) ((void *)(4 + (((ee_ptr_int)(x) - 1) & ~(ee_ptr_int)3)))

typedef struct {
  ee_u8 portable_id;
} core_portable;

extern ee_u32 default_num_contexts;

void portable_init(core_portable *p, int *argc, char *argv[]);
void portable_fini(core_portable *p);
int ee_printf(const char *fmt, ...);

#endif  // MOSAIC_CORE_PORTME_H_
