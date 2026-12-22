/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/chimera_stack/thunklibs/chimera_thunk_abi.h
 * W4 Chimera-Omni v3.1 Phase 6A -- Domain 3: ThunkLibs Zero-Copy Native ABI
 *
 * Implements the U -> U 1-cycle zero-kernel-trap native thunk bridge using:
 *   - Guest UOP_CALL_NATIVE (SYS_OP_CALL_NATIVE=7) / Custom-0 CALL_NATIVE:
 *       Atomically swaps x2 (guest SP) <-> e6 (native SP), saves mode_key to
 *       uchimera_saved_mode (0x803) and return PC to uchimera_ret_pc (0x804),
 *       clears scfg_chimera.mode_key -> 0, and transfers to native RV64 PC.
 *   - Native CHIMERA.RET (encoding 0x0200000B, Custom-0 funct7=1):
 *       Atomically swaps x2 <-> e6 back, restores mode_key from 0x803, and
 *       resumes guest execution at 0x804 with ZERO kernel traps.
 *
 * Zero hardcoded guest opcodes (R01 == 0). Zero middle-dot characters.
 * ============================================================================
 */

#ifndef MOSAIC_W4_V31_CHIMERA_THUNK_ABI_H_
#define MOSAIC_W4_V31_CHIMERA_THUNK_ABI_H_

/* Custom-0 opcode encodings matching rtl/core/backend/mosaic_core.sv */
#ifdef __ASSEMBLER__
#define CHIMERA_INSN_RET_DEFAULT    0x0200000B
#define THUNKLIB_MAGIC              0x54484B33
#define THUNKLIB_VERSION            0x00030100
#define THUNKLIB_HEADER_BYTES       64
#define THUNKLIB_JUMP_TABLE_OFF     0x40
#define THUNKLIB_DISPATCH_OFF       0x60
#define THUNKLIB_ENTRY_COUNT        8
#define THUNKLIB_DEFAULT_MILLI_BASE 0x80008000
#else
#define CHIMERA_INSN_RET_DEFAULT    0x0200000BU /* CHIMERA.RET x0 */
#define THUNKLIB_MAGIC              0x54484B33U /* "THK3" */
#define THUNKLIB_VERSION            0x00030100U /* v3.1.0 */
#define THUNKLIB_HEADER_BYTES       64U
#define THUNKLIB_JUMP_TABLE_OFF     0x40U
#define THUNKLIB_DISPATCH_OFF       0x60U
#define THUNKLIB_ENTRY_COUNT        8U
#define THUNKLIB_DEFAULT_MILLI_BASE 0x80008000ULL
#endif
#define CHIMERA_SYS_OP_CALL_NATIVE  7U

/* Fixed ThunkLibs entry IDs (callable at THUNK_BASE + 0x40 + 4 * ID) */
#define THUNK_ID_NOP_PING           0U /* Pure CALL_NATIVE/CHIMERA.RET latency probe */
#define THUNK_ID_MEMCPY             1U /* RVV 1.0 via milli_rep_movsb */
#define THUNK_ID_MEMSET             2U /* RVV 1.0 via milli_rep_stosb */
#define THUNK_ID_SIN_FP80           3U /* FP80 via milli_fsin */
#define THUNK_ID_ATAN2_FP80         4U /* FP80 via milli_fpatan */
#define THUNK_ID_CRC32C             5U /* Native RV64 Castagnoli CRC-32C */
#define THUNK_ID_POSIX_WRITE        6U /* Zero-copy shared-memory POSIX write */
#define THUNK_ID_VULKAN_SUBMIT      7U /* Zero-copy shared-memory Vulkan submit */

/* Header field byte offsets for assembly */
#define THUNK_HDR_OFF_MAGIC         0x00
#define THUNK_HDR_OFF_VERSION       0x04
#define THUNK_HDR_OFF_ENTRY_COUNT   0x08
#define THUNK_HDR_OFF_FLAGS         0x0C
#define THUNK_HDR_OFF_MILLI_BASE    0x10

/* Millicode jump table offsets (matching sw/millicode/millicode_abi.h) */
#define THUNK_MILLI_JMP_FSIN        (0x80 + 4 * 0)
#define THUNK_MILLI_JMP_FPATAN      (0x80 + 4 * 4)
#define THUNK_MILLI_JMP_REP_MOVSB   (0x80 + 4 * 10)
#define THUNK_MILLI_JMP_REP_STOSB   (0x80 + 4 * 11)

/* Status codes */
#define CHIMERA_THUNK_OK            0
#define CHIMERA_THUNK_EINVAL        (-22)
#define CHIMERA_THUNK_ENOSPC        (-28)
#define CHIMERA_VK_SUCCESS          0
#define CHIMERA_VK_ERR_DEV_LOST     (-4)

/* Descriptor completion status values */
#define THUNK_STATUS_DONE           1U
#define THUNK_STATUS_ENOSPC         2U
#define THUNK_STATUS_EINVAL         3U

#ifndef __ASSEMBLER__

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 64-byte PIC ThunkLibs image header at offset 0x00 */
typedef struct {
    uint32_t magic;            /* 0x00: THUNKLIB_MAGIC ("THK3") */
    uint32_t version;          /* 0x04: THUNKLIB_VERSION (0x00030100) */
    uint32_t entry_count;      /* 0x08: THUNKLIB_ENTRY_COUNT (8) */
    uint32_t flags;            /* 0x0C: feature bits */
    uint64_t millicode_base;   /* 0x10: Physical/virtual base of 16 KiB Millicode ROM */
    uint64_t reserved[5];      /* 0x18..0x3F: zero */
} chimera_thunk_header_t;

/* Zero-copy shared-memory ring header for POSIX / Vulkan host pass-through */
typedef struct {
    uint64_t ring_base_va;     /* Base address of shared byte ring buffer */
    uint32_t ring_capacity;    /* Power-of-two byte capacity */
    uint32_t head;             /* Producer byte cursor */
    uint32_t tail;             /* Consumer byte cursor */
    uint32_t submit_count;     /* Monotonic zero-copy submission count */
    uint64_t total_bytes;      /* Cumulative bytes transferred */
    uint64_t last_crc32c;      /* Castagnoli CRC-32C of most recent payload */
} chimera_shm_ring_t;

/* Zero-copy POSIX write(fd, buf, count) pass-through descriptor */
typedef struct {
    int32_t  fd;               /* File descriptor (e.g. 1=stdout) */
    uint32_t flags;            /* Bit 0: compute CRC-32C over payload */
    uint64_t buf_va;           /* Guest/shared zero-copy buffer address */
    uint64_t count;            /* Requested byte count */
    uint64_t shm_ring_va;      /* Pointer to chimera_shm_ring_t */
    int64_t  result_written;   /* Output: bytes written or negative errno */
    uint32_t payload_crc32c;   /* Output: CRC-32C if flags[0]=1 */
    uint32_t status;           /* Output: 1=DONE, 2=ENOSPC, 3=EINVAL */
} chimera_posix_write_desc_t;

/* Zero-copy Vulkan vkQueueSubmit pass-through descriptor */
typedef struct {
    uint64_t queue_handle;     /* Guest/host VkQueue handle */
    uint64_t cmd_buf_va;       /* Zero-copy command buffer pointer */
    uint32_t cmd_buf_bytes;    /* Command stream size in bytes */
    uint32_t wait_sem_count;   /* Wait semaphore count */
    uint64_t fence_va;         /* Pointer to uint64_t fence/timeline value */
    uint64_t fence_signal_val; /* Value written atomically on submit completion */
    uint64_t shm_ring_va;      /* Pointer to chimera_shm_ring_t */
    int32_t  vk_result;        /* Output: CHIMERA_VK_SUCCESS (0) */
    uint32_t cmd_crc32c;       /* Output: command stream Castagnoli CRC-32C */
} chimera_vk_submit_desc_t;

/* Native C implementations linked into chimera_thunks binary */
uint32_t thunk_crc32c_impl(const uint8_t *buf, uint64_t len, uint32_t init_crc);
int64_t  thunk_posix_write_impl(chimera_posix_write_desc_t *desc);
int32_t  thunk_vulkan_cmd_submit_impl(chimera_vk_submit_desc_t *desc);

#ifdef __cplusplus
}
#endif

#endif /* !__ASSEMBLER__ */
#endif /* MOSAIC_W4_V31_CHIMERA_THUNK_ABI_H_ */
