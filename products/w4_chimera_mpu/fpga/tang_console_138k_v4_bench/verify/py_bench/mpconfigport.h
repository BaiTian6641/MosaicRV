/* SPDX-License-Identifier: Apache-2.0 */
/* MicroPython ports/embed configuration for bare-metal W1.5 (Lake Wingra) RV64IMACBF+Zicond (lp64, NO FP64) */

#include <port/mpconfigport_common.h>

/* Standard MCU Core Python feature level (bytearray, const folding, tuple assign, exceptions, GC) */
#define MICROPY_CONFIG_ROM_LEVEL                (MICROPY_CONFIG_ROM_LEVEL_CORE_FEATURES)

/* Core compiler, GC, and arbitrary-precision integer (MPZ) support */
#define MICROPY_ENABLE_COMPILER                 (1)
#define MICROPY_ENABLE_GC                       (1)
#define MICROPY_PY_GC                           (1)
#define MICROPY_PY_SYS                          (0)
#define MICROPY_PY_IO                           (0)
#define MICROPY_PY_BUILTINS_OPEN                (0)
#define MICROPY_ENABLE_EXTERNAL_IMPORT          (0)

/* CRITICAL ISA RULE: NO FP64 D extension on W1.5; integer-only MCU MicroPython */
#define MICROPY_FLOAT_IMPL                      (MICROPY_FLOAT_IMPL_NONE)
#define MICROPY_LONGINT_IMPL                    (MICROPY_LONGINT_IMPL_MPZ)

/* Standard MCU MicroPython bytecode VM performance optimizations */
#define MICROPY_OPT_COMPUTED_GOTO               (1)
#define MICROPY_OPT_LOAD_ATTR_FAST_PATH         (1)
#define MICROPY_OPT_MAP_LOOKUP_CACHE            (1)

/* Exact heap peak telemetry via m_get_peak_bytes_allocated() */
#define MICROPY_MALLOC_USES_ALLOCATED_SIZE      (1)
#define MICROPY_MEM_STATS                       (1)

/* Freestanding bare-metal errno definitions */
#define MICROPY_USE_INTERNAL_ERRNO              (1)
