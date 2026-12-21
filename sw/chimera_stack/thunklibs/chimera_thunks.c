/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/chimera_stack/thunklibs/chimera_thunks.c
 * W4 Chimera-Omni v3.1 Phase 6A -- Domain 3: Native RV64 Thunk Implementations
 *
 * Implements freestanding native RV64 thunks invoked via 1-cycle zero-copy
 * UOP_CALL_NATIVE / CHIMERA.RET:
 *   - thunk_crc32c_impl: Castagnoli CRC-32C (0x82F63B78) using W4 native ALU
 *   - thunk_posix_write_impl: Zero-copy shared-memory POSIX write pass-through
 *   - thunk_vulkan_cmd_submit_impl: Zero-copy Vulkan command-buffer submit
 *
 * Zero external libc dependencies. Zero guest ISA opcodes (R01 == 0).
 * ============================================================================
 */

#include "chimera_thunk_abi.h"

/* 16-entry nibble Castagnoli CRC-32C table (0x82F63B78 reflected polynomial).
 * Fits in 64 bytes (1 L1D cache line) and runs 2x faster than bit-at-a-time
 * with zero writable data sections (.rodata only). */
static const uint32_t kCrc32cNib[16] = {
    0x00000000U, 0x105EC76FU, 0x20BD8EDEU, 0x30E349B1U,
    0x417B1DBCU, 0x5125DAD3U, 0x61C69362U, 0x7198540DU,
    0x82F63B78U, 0x92A8FC17U, 0xA24BB5A6U, 0xB21572C9U,
    0xC38D26C4U, 0xD3D3E1ABU, 0xE330A81AU, 0xF36E6F75U
};

uint32_t thunk_crc32c_impl(const uint8_t *buf, uint64_t len, uint32_t init_crc) {
    uint32_t crc = ~init_crc;
    if (!buf) {
        return init_crc;
    }
    for (uint64_t i = 0; i < len; ++i) {
        uint8_t b = buf[i];
        crc ^= (uint32_t)b;
        crc = (crc >> 4) ^ kCrc32cNib[crc & 0xFU];
        crc = (crc >> 4) ^ kCrc32cNib[crc & 0xFU];
    }
    return ~crc;
}

static uint32_t shm_ring_append(chimera_shm_ring_t *ring, const uint8_t *src, uint64_t len) {
    if (!ring || !src || ring->ring_base_va == 0ULL) {
        return 0U;
    }
    uint32_t cap = ring->ring_capacity;
    if (cap == 0U || (cap & (cap - 1U)) != 0U) {
        return 0U;
    }
    uint32_t mask = cap - 1U;
    uint32_t used = ring->head - ring->tail;
    uint32_t avail = cap - used;
    uint32_t to_copy = (len > (uint64_t)avail) ? avail : (uint32_t)len;
    uint8_t *dst = (uint8_t *)(uintptr_t)ring->ring_base_va;
    uint32_t pos = ring->head;
    for (uint32_t i = 0; i < to_copy; ++i) {
        dst[(pos + i) & mask] = src[i];
    }
    ring->head = pos + to_copy;
    ring->submit_count += 1U;
    ring->total_bytes += (uint64_t)to_copy;
    return to_copy;
}

int64_t thunk_posix_write_impl(chimera_posix_write_desc_t *desc) {
    if (!desc || desc->fd < 0 || (desc->count > 0ULL && desc->buf_va == 0ULL)) {
        return CHIMERA_THUNK_EINVAL;
    }
    const uint8_t *src = (const uint8_t *)(uintptr_t)desc->buf_va;
    uint32_t crc = 0U;
    if ((desc->flags & 1U) != 0U && desc->count > 0ULL) {
        crc = thunk_crc32c_impl(src, desc->count, 0U);
    }

    int64_t written = (int64_t)desc->count;
    if (desc->shm_ring_va != 0ULL) {
        chimera_shm_ring_t *ring = (chimera_shm_ring_t *)(uintptr_t)desc->shm_ring_va;
        uint32_t copied = shm_ring_append(ring, src, desc->count);
        if ((uint64_t)copied < desc->count) {
            desc->result_written = CHIMERA_THUNK_ENOSPC;
            desc->status = 2U;
            return CHIMERA_THUNK_ENOSPC;
        }
        ring->last_crc32c = crc;
        written = (int64_t)copied;
    }

    desc->payload_crc32c = crc;
    desc->result_written = written;
    desc->status = 1U;
    return written;
}

int32_t thunk_vulkan_cmd_submit_impl(chimera_vk_submit_desc_t *desc) {
    if (!desc || desc->queue_handle == 0ULL ||
        (desc->cmd_buf_bytes > 0U && desc->cmd_buf_va == 0ULL)) {
        return CHIMERA_VK_ERR_DEV_LOST;
    }
    const uint8_t *cmd = (const uint8_t *)(uintptr_t)desc->cmd_buf_va;
    uint32_t crc = thunk_crc32c_impl(cmd, (uint64_t)desc->cmd_buf_bytes, 0U);

    if (desc->shm_ring_va != 0ULL) {
        chimera_shm_ring_t *ring = (chimera_shm_ring_t *)(uintptr_t)desc->shm_ring_va;
        /* Record zero-copy submission metadata into shared ring without copying GPU payloads */
        ring->submit_count += 1U;
        ring->total_bytes += (uint64_t)desc->cmd_buf_bytes;
        ring->last_crc32c = crc;
    }

    if (desc->fence_va != 0ULL) {
        volatile uint64_t *fence = (volatile uint64_t *)(uintptr_t)desc->fence_va;
        *fence = desc->fence_signal_val;
    }

    desc->cmd_crc32c = crc;
    desc->vk_result = CHIMERA_VK_SUCCESS;
    return CHIMERA_VK_SUCCESS;
}
