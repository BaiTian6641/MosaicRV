// GENERATED FILE - do not edit.
// Produced by tools/gen_manifest.py --profile p3
// Source of truth: config/profiles/p3.json and everything it references.
// Any edit here is lost on the next build and will not match the manifest.

// Several RTL files include this header, so it needs a guard. Without one the
// package is defined once per including file; Verilator dedupes packages and
// tolerates it, while slang correctly reports a duplicate definition. That
// difference is exactly why more than one tool reads this source.
`ifndef MOSAIC_CFG_PKG_SV_
`define MOSAIC_CFG_PKG_SV_

/* verilator lint_off DECLFILENAME */
package mosaic_cfg_pkg;

  // This package is compiled into every file that includes it, and a warning is
  // a failure in this project. No consumer names every constant -- the RAM base
  // is unused in the frontend, the fetch depth in the CSR file -- so the
  // unused-parameter check is silenced here, once, rather than by a workaround
  // in every including module.
  /* verilator lint_off UNUSEDPARAM */

  localparam int unsigned MOSAIC_PROFILE_INDEX = 3;
  localparam int unsigned MOSAIC_XLEN           = 64;
  localparam int unsigned MOSAIC_HARTS          = 2;
  localparam int unsigned MOSAIC_CLUSTERS       = 2;
  localparam int unsigned MOSAIC_ARCH_INT_REGS  = 32;

  // Derived from the advertised capability list, not from the claimed list:
  // an extension whose implementation has not delivered is not in misa.
  localparam logic [63:0] MOSAIC_MISA_RESET = 64'h800000000020112d;
  localparam logic [63:0] MOSAIC_RESET_VECTOR = 64'h0000000080000000;

  // IALIGN: 16 when the profile claims C, else 32 (config_check.ialign).
  localparam int unsigned MOSAIC_IALIGN = 16;

  // Frontend
  localparam int unsigned MOSAIC_FETCH_OUTSTANDING = 4;
  localparam int unsigned MOSAIC_BTB_ENTRIES       = 128;
  localparam int unsigned MOSAIC_BPU_ENTRIES       = 1024;
  localparam int unsigned MOSAIC_RAS_ENTRIES       = 16;
  localparam int unsigned MOSAIC_TARGET_QUANTUM    = 32;
  localparam int unsigned MOSAIC_DECODE_WIDTH     = 4;
  localparam int unsigned MOSAIC_IDEC_QUEUE_ENTRIES = 32;

  // Rename / commit
  localparam int unsigned MOSAIC_RENAME_WIDTH = 4;
  localparam int unsigned MOSAIC_DISPATCH_WIDTH = 4;
  localparam int unsigned MOSAIC_RETIRE_WIDTH = 4;
  localparam int unsigned MOSAIC_ROB_ENTRIES = 128;
  localparam int unsigned MOSAIC_ROB_INDEX_W = $clog2(128);
  localparam int unsigned MOSAIC_MAX_UOPS_PER_MACRO = 8;

  // Integer PRF: allocated from a free list, so the depth need not be a
  // power of two; only the bank decode has to be unambiguous.
  localparam int unsigned MOSAIC_INT_PRF_ENTRIES = 160;
  localparam int unsigned MOSAIC_INT_PRF_TAG_W   = $clog2(160);
  localparam int unsigned MOSAIC_PRF_BANKS       = 4;
  localparam int unsigned MOSAIC_PRF_BANK_W      = $clog2(4);

  // Execution fabric
  localparam int unsigned MOSAIC_IQ_ENTRIES      = 16;
  localparam int unsigned MOSAIC_ALU_PER_CLUSTER = 2;
  localparam int unsigned MOSAIC_MULDIV_UNITS    = 2;
  localparam int unsigned MOSAIC_RESULT_FIFO     = 4;
  localparam int unsigned MOSAIC_REMOTE_LATENCY  = 2;
  localparam int unsigned MOSAIC_FP_UNITS        = 1;
  localparam int unsigned MOSAIC_VEC_UNITS       = 1;
  localparam int unsigned MOSAIC_VEC_LANES       = 1;
  localparam int unsigned MOSAIC_VEC_VLEN        = 128;

  // LSU
  localparam int unsigned MOSAIC_LSU_UNITS  = 3;
  localparam int unsigned MOSAIC_LQ_ENTRIES = 32;
  localparam int unsigned MOSAIC_SQ_ENTRIES = 24;

  // L1 caches. Size = sets * ways * line_bytes; a profile with no `caches`
  // block gets the historical direct-mapped 32-byte stand-in above.
  localparam int unsigned MOSAIC_CACHE_LINE_BYTES = 64;
  localparam int unsigned MOSAIC_L1I_SETS         = 256;
  localparam int unsigned MOSAIC_L1I_WAYS         = 4;
  localparam int unsigned MOSAIC_L1D_SETS         = 256;
  localparam int unsigned MOSAIC_L1D_WAYS         = 4;
  localparam int unsigned MOSAIC_MSHR_ENTRIES     = 4;

  // Vector (advertised: V is in the advertised capability list)
  localparam int unsigned MOSAIC_VLEN        = 128;
  localparam int unsigned MOSAIC_ELEN        = 64;
  localparam int unsigned MOSAIC_VRF_BANKS   = 32;
  localparam int unsigned MOSAIC_VRF_BANK_B  = 16;

  // PMP: entries and grain from the profile geometry (Priv v1.12 2.7.1).
  localparam int unsigned MOSAIC_PMP_ENTRIES     = 16;
  localparam int unsigned MOSAIC_PMP_GRAIN_BYTES = 4;
  localparam int unsigned MOSAIC_PMP_G           = 0;
  localparam int unsigned MOSAIC_PMP_CFG_COUNT   = 2;
  // Flat observability widths for the entry arrays. One bit when the profile
  // implements no entries, because a zero-width vector is not a vector.
  localparam int unsigned MOSAIC_PMP_ENTRY_CFG_W  = 128;
  localparam int unsigned MOSAIC_PMP_ENTRY_ADDR_W = 1024;
  // The CSR numbers are fixed by the ISA (priv-csrs.tex, "CSR number
  // assignments": 0x3A0 & MRW & pmpcfg0, 0x3B0 & MRW & pmpaddr0), so they
  // are emitted here rather than written into the RTL. On RV64 only the
  // even-numbered pmpcfg registers are legal, so entry group k is 0x3A0+2k.
  localparam logic [11:0] MOSAIC_PMPCFG_ADDR_BASE  = 12'h3a0;
  localparam logic [11:0] MOSAIC_PMPADDR_ADDR_BASE = 12'h3b0;

  // Physical memory map
  localparam logic [63:0] MOSAIC_BOOT_ROM_BASE               = 64'h0000000000000000;
  localparam logic [63:0] MOSAIC_BOOT_ROM_SIZE               = 64'h0000000000001000;
  localparam logic [63:0] MOSAIC_DEBUG_BASE                  = 64'h0000000000001000;
  localparam logic [63:0] MOSAIC_DEBUG_SIZE                  = 64'h0000000000001000;
  localparam logic [63:0] MOSAIC_TEST_HARNESS_BASE           = 64'h0000000000102000;
  localparam logic [63:0] MOSAIC_TEST_HARNESS_SIZE           = 64'h0000000000000010;
  localparam logic [63:0] MOSAIC_CLINT_BASE                  = 64'h0000000002000000;
  localparam logic [63:0] MOSAIC_CLINT_SIZE                  = 64'h0000000000010000;
  localparam logic [63:0] MOSAIC_PLIC_BASE                   = 64'h000000000c000000;
  localparam logic [63:0] MOSAIC_PLIC_SIZE                   = 64'h0000000004000000;
  localparam logic [63:0] MOSAIC_UART_BASE                   = 64'h0000000010000000;
  localparam logic [63:0] MOSAIC_UART_SIZE                   = 64'h0000000000001000;
  localparam logic [63:0] MOSAIC_VIRTIO_BASE                 = 64'h0000000010001000;
  localparam logic [63:0] MOSAIC_VIRTIO_SIZE                 = 64'h0000000000001000;
  localparam logic [63:0] MOSAIC_APLIC_BASE                  = 64'h0000000010010000;
  localparam logic [63:0] MOSAIC_APLIC_SIZE                  = 64'h0000000000010000;
  localparam logic [63:0] MOSAIC_CLUSTER_CSR_BASE            = 64'h0000000010020000;
  localparam logic [63:0] MOSAIC_CLUSTER_CSR_SIZE            = 64'h0000000000001000;
  localparam logic [63:0] MOSAIC_IMSIC_BASE                  = 64'h0000000024000000;
  localparam logic [63:0] MOSAIC_IMSIC_SIZE                  = 64'h0000000002000000;
  localparam logic [63:0] MOSAIC_RAM_BASE                    = 64'h0000000080000000;
  localparam logic [63:0] MOSAIC_RAM_SIZE                    = 64'h0000000080000000;
  localparam logic [63:0] MOSAIC_DDR4_HI_BASE                = 64'h0000000100000000;
  localparam logic [63:0] MOSAIC_DDR4_HI_SIZE                = 64'h0000000080000000;

  // Cacheability, from each region's own `cacheable` flag (config/memory/).
  localparam bit MOSAIC_BOOT_ROM_CACHEABLE = 1'b0;
  localparam bit MOSAIC_DEBUG_CACHEABLE = 1'b0;
  localparam bit MOSAIC_TEST_HARNESS_CACHEABLE = 1'b0;
  localparam bit MOSAIC_CLINT_CACHEABLE = 1'b0;
  localparam bit MOSAIC_PLIC_CACHEABLE = 1'b0;
  localparam bit MOSAIC_UART_CACHEABLE = 1'b0;
  localparam bit MOSAIC_VIRTIO_CACHEABLE = 1'b0;
  localparam bit MOSAIC_APLIC_CACHEABLE = 1'b0;
  localparam bit MOSAIC_CLUSTER_CSR_CACHEABLE = 1'b0;
  localparam bit MOSAIC_IMSIC_CACHEABLE = 1'b0;
  localparam bit MOSAIC_RAM_CACHEABLE = 1'b1;
  localparam bit MOSAIC_DDR4_HI_CACHEABLE = 1'b1;

  // The cacheability predicate: the platform map, asked directly. The
  // region bounds are emitted as whole literals so the comparison is one
  // unsigned 64-bit compare with no arithmetic in the RTL.
  function automatic logic mosaic_pa_cacheable(input logic [63:0] pa);
    mosaic_pa_cacheable = 1'b0;
    if (pa < 64'h0000000000001000)
      mosaic_pa_cacheable = MOSAIC_BOOT_ROM_CACHEABLE;
    if ((pa >= 64'h0000000000001000) && (pa < 64'h0000000000002000))
      mosaic_pa_cacheable = MOSAIC_DEBUG_CACHEABLE;
    if ((pa >= 64'h0000000000102000) && (pa < 64'h0000000000102010))
      mosaic_pa_cacheable = MOSAIC_TEST_HARNESS_CACHEABLE;
    if ((pa >= 64'h0000000002000000) && (pa < 64'h0000000002010000))
      mosaic_pa_cacheable = MOSAIC_CLINT_CACHEABLE;
    if ((pa >= 64'h000000000c000000) && (pa < 64'h0000000010000000))
      mosaic_pa_cacheable = MOSAIC_PLIC_CACHEABLE;
    if ((pa >= 64'h0000000010000000) && (pa < 64'h0000000010001000))
      mosaic_pa_cacheable = MOSAIC_UART_CACHEABLE;
    if ((pa >= 64'h0000000010001000) && (pa < 64'h0000000010002000))
      mosaic_pa_cacheable = MOSAIC_VIRTIO_CACHEABLE;
    if ((pa >= 64'h0000000010010000) && (pa < 64'h0000000010020000))
      mosaic_pa_cacheable = MOSAIC_APLIC_CACHEABLE;
    if ((pa >= 64'h0000000010020000) && (pa < 64'h0000000010021000))
      mosaic_pa_cacheable = MOSAIC_CLUSTER_CSR_CACHEABLE;
    if ((pa >= 64'h0000000024000000) && (pa < 64'h0000000026000000))
      mosaic_pa_cacheable = MOSAIC_IMSIC_CACHEABLE;
    if ((pa >= 64'h0000000080000000) && (pa < 64'h0000000100000000))
      mosaic_pa_cacheable = MOSAIC_RAM_CACHEABLE;
    if ((pa >= 64'h0000000100000000) && (pa < 64'h0000000180000000))
      mosaic_pa_cacheable = MOSAIC_DDR4_HI_CACHEABLE;
  endfunction

  // Device and idempotency, from each region's own kind/device/idempotent
  // fields (config/memory/). A region is a device when it is MMIO, names a
  // device, or the map marks it non-idempotent.
  localparam bit MOSAIC_BOOT_ROM_IS_DEVICE      = 1'b0;
  localparam bit MOSAIC_BOOT_ROM_IDEMPOTENT     = 1'b1;
  localparam bit MOSAIC_DEBUG_IS_DEVICE         = 1'b1;
  localparam bit MOSAIC_DEBUG_IDEMPOTENT        = 1'b0;
  localparam bit MOSAIC_TEST_HARNESS_IS_DEVICE  = 1'b1;
  localparam bit MOSAIC_TEST_HARNESS_IDEMPOTENT = 1'b0;
  localparam bit MOSAIC_CLINT_IS_DEVICE         = 1'b1;
  localparam bit MOSAIC_CLINT_IDEMPOTENT        = 1'b0;
  localparam bit MOSAIC_PLIC_IS_DEVICE          = 1'b1;
  localparam bit MOSAIC_PLIC_IDEMPOTENT         = 1'b0;
  localparam bit MOSAIC_UART_IS_DEVICE          = 1'b1;
  localparam bit MOSAIC_UART_IDEMPOTENT         = 1'b0;
  localparam bit MOSAIC_VIRTIO_IS_DEVICE        = 1'b1;
  localparam bit MOSAIC_VIRTIO_IDEMPOTENT       = 1'b0;
  localparam bit MOSAIC_APLIC_IS_DEVICE         = 1'b1;
  localparam bit MOSAIC_APLIC_IDEMPOTENT        = 1'b0;
  localparam bit MOSAIC_CLUSTER_CSR_IS_DEVICE   = 1'b1;
  localparam bit MOSAIC_CLUSTER_CSR_IDEMPOTENT  = 1'b0;
  localparam bit MOSAIC_IMSIC_IS_DEVICE         = 1'b1;
  localparam bit MOSAIC_IMSIC_IDEMPOTENT        = 1'b0;
  localparam bit MOSAIC_RAM_IS_DEVICE           = 1'b0;
  localparam bit MOSAIC_RAM_IDEMPOTENT          = 1'b1;
  localparam bit MOSAIC_DDR4_HI_IS_DEVICE       = 1'b0;
  localparam bit MOSAIC_DDR4_HI_IDEMPOTENT      = 1'b1;

  // The device predicate: the platform map, asked directly. An address no
  // region covers is not a device -- it is a fault -- so this answers 0 for
  // it; `mosaic_pa_normal` is the predicate that refuses it (idempotency).
  function automatic logic mosaic_pa_device(input logic [63:0] pa);
    mosaic_pa_device = 1'b0;
    if (pa < 64'h0000000000001000)
      mosaic_pa_device = MOSAIC_BOOT_ROM_IS_DEVICE;
    if ((pa >= 64'h0000000000001000) && (pa < 64'h0000000000002000))
      mosaic_pa_device = MOSAIC_DEBUG_IS_DEVICE;
    if ((pa >= 64'h0000000000102000) && (pa < 64'h0000000000102010))
      mosaic_pa_device = MOSAIC_TEST_HARNESS_IS_DEVICE;
    if ((pa >= 64'h0000000002000000) && (pa < 64'h0000000002010000))
      mosaic_pa_device = MOSAIC_CLINT_IS_DEVICE;
    if ((pa >= 64'h000000000c000000) && (pa < 64'h0000000010000000))
      mosaic_pa_device = MOSAIC_PLIC_IS_DEVICE;
    if ((pa >= 64'h0000000010000000) && (pa < 64'h0000000010001000))
      mosaic_pa_device = MOSAIC_UART_IS_DEVICE;
    if ((pa >= 64'h0000000010001000) && (pa < 64'h0000000010002000))
      mosaic_pa_device = MOSAIC_VIRTIO_IS_DEVICE;
    if ((pa >= 64'h0000000010010000) && (pa < 64'h0000000010020000))
      mosaic_pa_device = MOSAIC_APLIC_IS_DEVICE;
    if ((pa >= 64'h0000000010020000) && (pa < 64'h0000000010021000))
      mosaic_pa_device = MOSAIC_CLUSTER_CSR_IS_DEVICE;
    if ((pa >= 64'h0000000024000000) && (pa < 64'h0000000026000000))
      mosaic_pa_device = MOSAIC_IMSIC_IS_DEVICE;
    if ((pa >= 64'h0000000080000000) && (pa < 64'h0000000100000000))
      mosaic_pa_device = MOSAIC_RAM_IS_DEVICE;
    if ((pa >= 64'h0000000100000000) && (pa < 64'h0000000180000000))
      mosaic_pa_device = MOSAIC_DDR4_HI_IS_DEVICE;
  endfunction

  // Idempotency: an address no region covers answers 0 (not idempotent),
  // because an uncovered access is a fault and nothing about it may be
  // merged.
  function automatic logic mosaic_pa_idempotent(input logic [63:0] pa);
    mosaic_pa_idempotent = 1'b0;
    if (pa < 64'h0000000000001000)
      mosaic_pa_idempotent = MOSAIC_BOOT_ROM_IDEMPOTENT;
    if ((pa >= 64'h0000000000001000) && (pa < 64'h0000000000002000))
      mosaic_pa_idempotent = MOSAIC_DEBUG_IDEMPOTENT;
    if ((pa >= 64'h0000000000102000) && (pa < 64'h0000000000102010))
      mosaic_pa_idempotent = MOSAIC_TEST_HARNESS_IDEMPOTENT;
    if ((pa >= 64'h0000000002000000) && (pa < 64'h0000000002010000))
      mosaic_pa_idempotent = MOSAIC_CLINT_IDEMPOTENT;
    if ((pa >= 64'h000000000c000000) && (pa < 64'h0000000010000000))
      mosaic_pa_idempotent = MOSAIC_PLIC_IDEMPOTENT;
    if ((pa >= 64'h0000000010000000) && (pa < 64'h0000000010001000))
      mosaic_pa_idempotent = MOSAIC_UART_IDEMPOTENT;
    if ((pa >= 64'h0000000010001000) && (pa < 64'h0000000010002000))
      mosaic_pa_idempotent = MOSAIC_VIRTIO_IDEMPOTENT;
    if ((pa >= 64'h0000000010010000) && (pa < 64'h0000000010020000))
      mosaic_pa_idempotent = MOSAIC_APLIC_IDEMPOTENT;
    if ((pa >= 64'h0000000010020000) && (pa < 64'h0000000010021000))
      mosaic_pa_idempotent = MOSAIC_CLUSTER_CSR_IDEMPOTENT;
    if ((pa >= 64'h0000000024000000) && (pa < 64'h0000000026000000))
      mosaic_pa_idempotent = MOSAIC_IMSIC_IDEMPOTENT;
    if ((pa >= 64'h0000000080000000) && (pa < 64'h0000000100000000))
      mosaic_pa_idempotent = MOSAIC_RAM_IDEMPOTENT;
    if ((pa >= 64'h0000000100000000) && (pa < 64'h0000000180000000))
      mosaic_pa_idempotent = MOSAIC_DDR4_HI_IDEMPOTENT;
  endfunction

  // Normal memory: idempotent and not a device. This is the coalescer's
  // predicate. Cacheability is deliberately *not* part of it: the baseline
  // profile advertises its RAM as uncacheable (there is no cache in p0),
  // yet that RAM is exactly the normal, idempotent memory a coalesced
  // line request is legal for. Gating on cacheability would refuse the
  // normal memory the card requires and coalesce nothing in p0.
  function automatic logic mosaic_pa_normal(input logic [63:0] pa);
    mosaic_pa_normal = mosaic_pa_idempotent(pa) && !mosaic_pa_device(pa);
  endfunction

  localparam logic [63:0] MOSAIC_RAM_TOTAL_SIZE              = 64'h0000000100000000;

  function automatic logic mosaic_pa_is_ram(input logic [63:0] pa);
    mosaic_pa_is_ram = 1'b0;
    if ((pa >= 64'h0000000080000000) && (pa < 64'h0000000100000000))
      mosaic_pa_is_ram = 1'b1;
    if ((pa >= 64'h0000000100000000) && (pa < 64'h0000000180000000))
      mosaic_pa_is_ram = 1'b1;
  endfunction

  /* verilator lint_on UNUSEDPARAM */

endpackage : mosaic_cfg_pkg
/* verilator lint_on DECLFILENAME */

`endif  // MOSAIC_CFG_PKG_SV_
