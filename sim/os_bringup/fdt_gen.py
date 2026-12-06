#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Pure-Python Flattened Device Tree (FDT v17 / .dtb) Generator & Validator
for MosaicRV `w4_cluster_top` Multi-Core Clusters (1 / 2 / 4 / 6 / 8 Cores).

Generates standards-compliant big-endian Devicetree Blob (.dtb, magic
0xd00dfeed, version 17, last_comp_version 16) matching the exact physical
memory map of `products/w4_chimera_mpu/cluster/w4_cluster_top.sv`:
  - /cpus                  : 1/2/4/6/8 RV64 harts, Sv48, mosaic,pg16k-capable,
                             per-hart interrupt-controller + next-level-cache
  - /cpus/l2-cache         : MoXOR-L2 shared coherent L2 cache
  - /memory@80000000       : Coherent main memory (default 2 MiB sim / custom)
  - /soc/clint@02000000    : ACLINT v1.0 (MSWI + MTIMER + SSWI, 64 KiB)
  - /soc/plic@0c000000     : PLIC v1.0 (64 IRQ sources, 2*N contexts, 64 MiB)
  - /soc/serial@10000000   : 16550A UART (4-byte reg-shift=2, IRQ 1, 4 KiB)
  - /soc/virtio_mmio@10001000 : VirtIO v2 MMIO blk transport (IRQ 2, 4 KiB)
  - /soc/aplic@10010000    : AIA APLIC wired-to-MSI forwarder (64 KiB)
  - /soc/cluster-csr@10020000 : Cluster RAS/Debug/Telemetry CSR block (4 KiB)
  - /soc/imsics@24000000   : AIA IMSIC M-mode interrupt files (16 MiB)
  - /soc/imsics@25000000   : AIA IMSIC S-mode + GEILEN=4 guest files (16 MiB)

Zero external dependencies (no `dtc` required). Includes a full binary FDT
parser and `--self-test` validator across all supported core counts.
"""

from __future__ import annotations

import argparse
import struct
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

# FDT v17 constants (Devicetree Specification)
FDT_MAGIC = 0xD00DFEED
FDT_VERSION = 17
FDT_LAST_COMP_VERSION = 16
FDT_BEGIN_NODE = 0x00000001
FDT_END_NODE = 0x00000002
FDT_PROP = 0x00000003
FDT_NOP = 0x00000004
FDT_END = 0x00000009

VALID_NUM_CORES = (1, 2, 4, 6, 8)
VALID_NUM_BANKS = (2, 4, 8)

# Canonical w4_cluster_top.sv Physical Memory Map
ADDR_BOOTROM_BASE = 0x0000_0000
ADDR_BOOTROM_SIZE = 0x0000_1000
ADDR_ACLINT_BASE = 0x0200_0000
ADDR_ACLINT_SIZE = 0x0001_0000
ADDR_PLIC_BASE = 0x0C00_0000
ADDR_PLIC_SIZE = 0x0400_0000
ADDR_UART_BASE = 0x1000_0000
ADDR_UART_SIZE = 0x0000_1000
ADDR_VIRTIO_BASE = 0x1000_1000
ADDR_VIRTIO_SIZE = 0x0000_1000
ADDR_APLIC_BASE = 0x1001_0000
ADDR_APLIC_SIZE = 0x0001_0000
ADDR_CLUSTER_CSR_BASE = 0x1002_0000
ADDR_CLUSTER_CSR_SIZE = 0x0000_1000
ADDR_IMSIC_M_BASE = 0x2400_0000
ADDR_IMSIC_M_SIZE = 0x0100_0000
ADDR_IMSIC_S_BASE = 0x2500_0000
ADDR_IMSIC_S_SIZE = 0x0100_0000
ADDR_RAM_BASE = 0x8000_0000
DEFAULT_RAM_SIZE = 0x0020_0000  # 2 MiB matching MOSAIC_RAM_SIZE

# Wired interrupt source IDs (w4_cluster_top.sv)
IRQ_UART = 1
IRQ_VIRTIO = 2
IRQ_CLUSTER_RAS = 3
NUM_IRQ_SOURCES = 64

# Canonical RV64 RVA23 ISA string (neutral open ISA naming)
MOSAIC_ISA_STRING = (
    "rv64imafdcv_zicbom_zicboz_zicntr_zicsr_zifencei_zihpm_"
    "zba_zbb_zbs_zacas_zabha_zalasr_ztso_svpbmt_sstc_smaia_ssaia"
)


def align4(n: int) -> int:
    return (n + 3) & ~3


def align8(n: int) -> int:
    return (n + 7) & ~7


def prop_empty() -> bytes:
    return b""


def prop_u32(*vals: int) -> bytes:
    return b"".join(struct.pack(">I", v & 0xFFFFFFFF) for v in vals)


def prop_u64(*vals: int) -> bytes:
    return b"".join(struct.pack(">Q", v & 0xFFFFFFFFFFFFFFFF) for v in vals)


def prop_str(*strings: str) -> bytes:
    return b"".join(s.encode("ascii") + b"\x00" for s in strings)


def prop_reg64(*pairs: tuple[int, int]) -> bytes:
    out = bytearray()
    for base, size in pairs:
        out += struct.pack(">QQ", base & 0xFFFFFFFFFFFFFFFF, size & 0xFFFFFFFFFFFFFFFF)
    return bytes(out)


@dataclass
class FdtNode:
    name: str
    props: list[tuple[str, bytes]] = field(default_factory=list)
    children: list[FdtNode] = field(default_factory=list)

    def add_prop(self, name: str, data: bytes) -> None:
        self.props.append((name, data))

    def add_child(self, child: FdtNode) -> FdtNode:
        self.children.append(child)
        return child

    def prop_map(self) -> dict[str, bytes]:
        return {k: v for k, v in self.props}

    def find_child(self, name: str) -> FdtNode | None:
        for ch in self.children:
            if ch.name == name:
                return ch
        return None


class FdtBuilder:
    """Encodes an FdtNode tree into a standards-compliant FDT v17 binary blob."""

    def __init__(self, boot_cpuid_phys: int = 0) -> None:
        self.boot_cpuid_phys = boot_cpuid_phys
        self._strings = bytearray()
        self._str_offsets: dict[str, int] = {}

    def _intern_string(self, name: str) -> int:
        if name not in self._str_offsets:
            self._str_offsets[name] = len(self._strings)
            self._strings += name.encode("ascii") + b"\x00"
        return self._str_offsets[name]

    def _emit_node(self, node: FdtNode, out: bytearray) -> None:
        out += struct.pack(">I", FDT_BEGIN_NODE)
        name_bytes = node.name.encode("ascii") + b"\x00"
        out += name_bytes
        pad = align4(len(name_bytes)) - len(name_bytes)
        if pad:
            out += b"\x00" * pad

        for prop_name, prop_val in node.props:
            name_off = self._intern_string(prop_name)
            out += struct.pack(">III", FDT_PROP, len(prop_val), name_off)
            out += prop_val
            vpad = align4(len(prop_val)) - len(prop_val)
            if vpad:
                out += b"\x00" * vpad

        for child in node.children:
            self._emit_node(child, out)

        out += struct.pack(">I", FDT_END_NODE)

    def compile(
        self,
        root: FdtNode,
        mem_rsv: list[tuple[int, int]] | None = None,
    ) -> bytes:
        self._strings = bytearray()
        self._str_offsets = {}

        struct_buf = bytearray()
        self._emit_node(root, struct_buf)
        struct_buf += struct.pack(">I", FDT_END)

        # Header is 40 bytes (10 x uint32), naturally 8-byte aligned
        header_size = 40
        off_mem_rsvmap = align8(header_size)

        rsv_buf = bytearray()
        for addr, size in (mem_rsv or []):
            rsv_buf += struct.pack(">QQ", addr, size)
        rsv_buf += struct.pack(">QQ", 0, 0)  # Required terminator

        off_dt_struct = align4(off_mem_rsvmap + len(rsv_buf))
        size_dt_struct = len(struct_buf)
        off_dt_strings = off_dt_struct + size_dt_struct
        size_dt_strings = len(self._strings)
        totalsize = align8(off_dt_strings + size_dt_strings)

        blob = bytearray()
        blob += struct.pack(
            ">IIIIIIIIII",
            FDT_MAGIC,
            totalsize,
            off_dt_struct,
            off_dt_strings,
            off_mem_rsvmap,
            FDT_VERSION,
            FDT_LAST_COMP_VERSION,
            self.boot_cpuid_phys,
            size_dt_strings,
            size_dt_struct,
        )
        assert len(blob) == off_mem_rsvmap
        blob += rsv_buf
        assert len(blob) == off_dt_struct
        blob += struct_buf
        assert len(blob) == off_dt_strings
        blob += self._strings
        if len(blob) < totalsize:
            blob += b"\x00" * (totalsize - len(blob))
        assert len(blob) == totalsize
        return bytes(blob)


def build_cluster_fdt_tree(
    num_cores: int = 2,
    num_banks: int | None = None,
    l2_ways: int = 4,
    l2_sets: int = 32,
    ram_size: int = DEFAULT_RAM_SIZE,
    enable_xor_comp: int = 1,
    enable_xver_ras: int = 1,
    clock_hz: int = 100_000_000,
    timebase_hz: int = 10_000_000,
    pg16k: int = 1,
) -> FdtNode:
    """Build the complete Devicetree node hierarchy for MosaicRV `w4_cluster_top`."""
    if num_cores not in VALID_NUM_CORES:
        raise ValueError(f"num_cores={num_cores} must be in {VALID_NUM_CORES}")
    if num_banks is None:
        num_banks = 2 if num_cores <= 2 else (4 if num_cores <= 6 else 8)
    if num_banks not in VALID_NUM_BANKS:
        raise ValueError(f"num_banks={num_banks} must be in {VALID_NUM_BANKS}")
    if pg16k not in (0, 1):
        raise ValueError(f"pg16k={pg16k} must be 0 or 1")

    # Deterministic phandle allocation
    ph_l2 = 1
    ph_plic = 2
    ph_aplic = 3
    ph_imsic_m = 4
    ph_imsic_s = 5
    ph_cpu_intc = [10 + h for h in range(num_cores)]

    root = FdtNode("")
    root.add_prop("#address-cells", prop_u32(2))
    root.add_prop("#size-cells", prop_u32(2))
    root.add_prop("compatible", prop_str("mosaic,w4-cluster"))
    root.add_prop("model", prop_str(f"MosaicRV W4-Chimera {num_cores}-Core Cluster"))

    # /chosen
    chosen = root.add_child(FdtNode("chosen"))
    chosen.add_prop("stdout-path", prop_str("/soc/serial@10000000:115200n8"))
    chosen.add_prop(
        "bootargs",
        prop_str(f"console=ttyS0,115200 earlycon=sbi pg16k={pg16k}"),
    )

    # /memory@80000000
    mem = root.add_child(FdtNode("memory@80000000"))
    mem.add_prop("device_type", prop_str("memory"))
    mem.add_prop("reg", prop_reg64((ADDR_RAM_BASE, ram_size)))

    # /cpus
    cpus = root.add_child(FdtNode("cpus"))
    cpus.add_prop("#address-cells", prop_u32(1))
    cpus.add_prop("#size-cells", prop_u32(0))
    cpus.add_prop("timebase-frequency", prop_u32(timebase_hz))
    cpus.add_prop("mosaic,pg16k-capable", prop_empty())

    for h in range(num_cores):
        cpu = cpus.add_child(FdtNode(f"cpu@{h}"))
        cpu.add_prop("device_type", prop_str("cpu"))
        cpu.add_prop("reg", prop_u32(h))
        cpu.add_prop("status", prop_str("okay"))
        cpu.add_prop("compatible", prop_str("mosaic,w4-chimera-mpu", "riscv"))
        cpu.add_prop("riscv,isa", prop_str(MOSAIC_ISA_STRING))
        cpu.add_prop("mmu-type", prop_str("riscv,sv48"))
        cpu.add_prop("mosaic,pg16k-capable", prop_empty())
        cpu.add_prop("mosaic,pg16k-csr", prop_u32(0x7C2))
        cpu.add_prop("clock-frequency", prop_u32(clock_hz))
        cpu.add_prop("i-cache-block-size", prop_u32(64))
        cpu.add_prop("d-cache-block-size", prop_u32(64))
        cpu.add_prop("i-cache-sets", prop_u32(256))
        cpu.add_prop("d-cache-sets", prop_u32(256))
        cpu.add_prop("i-cache-size", prop_u32(256 * 4 * 64))
        cpu.add_prop("d-cache-size", prop_u32(256 * 4 * 64))
        cpu.add_prop("next-level-cache", prop_u32(ph_l2))

        intc = cpu.add_child(FdtNode("interrupt-controller"))
        intc.add_prop("#interrupt-cells", prop_u32(1))
        intc.add_prop("interrupt-controller", prop_empty())
        intc.add_prop("compatible", prop_str("riscv,cpu-intc"))
        intc.add_prop("phandle", prop_u32(ph_cpu_intc[h]))

    # /cpus/l2-cache (MoXOR-L2 shared coherent L2)
    l2_size_bytes = num_banks * l2_ways * l2_sets * 64
    l2 = cpus.add_child(FdtNode("l2-cache"))
    l2.add_prop("compatible", prop_str("mosaic,moxor-l2-cache", "cache"))
    l2.add_prop("cache-level", prop_u32(2))
    l2.add_prop("cache-unified", prop_empty())
    l2.add_prop("cache-line-size", prop_u32(64))
    l2.add_prop("cache-block-size", prop_u32(64))
    l2.add_prop("cache-sets", prop_u32(l2_sets * num_banks))
    l2.add_prop("cache-size", prop_u32(l2_size_bytes))
    l2.add_prop("mosaic,num-banks", prop_u32(num_banks))
    l2.add_prop("mosaic,xor-comp-mode", prop_u32(enable_xor_comp))
    l2.add_prop("mosaic,xver-ras-en", prop_u32(enable_xver_ras))
    l2.add_prop("phandle", prop_u32(ph_l2))

    # /soc
    soc = root.add_child(FdtNode("soc"))
    soc.add_prop("#address-cells", prop_u32(2))
    soc.add_prop("#size-cells", prop_u32(2))
    soc.add_prop("compatible", prop_str("simple-bus"))
    soc.add_prop("ranges", prop_empty())

    # /soc/clint@2000000 (ACLINT v1.0: MSWI + MTIMER + SSWI at 0x0200_0000)
    clint_irqs: list[int] = []
    for h in range(num_cores):
        clint_irqs.extend([ph_cpu_intc[h], 3, ph_cpu_intc[h], 7])  # MSI=3, MTI=7
    clint = soc.add_child(FdtNode("clint@2000000"))
    clint.add_prop(
        "compatible",
        prop_str("mosaic,aclint-1.0", "riscv,aclint-mswi", "riscv,clint0"),
    )
    clint.add_prop(
        "reg",
        prop_reg64(
            (ADDR_ACLINT_BASE, ADDR_ACLINT_SIZE),
            (ADDR_ACLINT_BASE + 0x4000, 0x8000),
            (ADDR_ACLINT_BASE + 0xC000, 0x4000),
        ),
    )
    clint.add_prop("reg-names", prop_str("aclint-all", "mtimer", "sswi"))
    clint.add_prop("interrupts-extended", prop_u32(*clint_irqs))

    # /soc/plic@c000000 (PLIC v1.0 at 0x0C00_0000, 64 sources, 2*N contexts: M=11, S=9)
    plic_irqs: list[int] = []
    for h in range(num_cores):
        plic_irqs.extend([ph_cpu_intc[h], 11, ph_cpu_intc[h], 9])
    plic = soc.add_child(FdtNode("plic@c000000"))
    plic.add_prop("#interrupt-cells", prop_u32(1))
    plic.add_prop("#address-cells", prop_u32(0))
    plic.add_prop("compatible", prop_str("mosaic,plic-1.0", "riscv,plic0"))
    plic.add_prop("interrupt-controller", prop_empty())
    plic.add_prop("reg", prop_reg64((ADDR_PLIC_BASE, ADDR_PLIC_SIZE)))
    plic.add_prop("riscv,ndev", prop_u32(NUM_IRQ_SOURCES))
    plic.add_prop("interrupts-extended", prop_u32(*plic_irqs))
    plic.add_prop("phandle", prop_u32(ph_plic))

    # /soc/serial@10000000 (UART 16550A, 4B stride reg-shift=2, IRQ 1)
    uart = soc.add_child(FdtNode("serial@10000000"))
    uart.add_prop("compatible", prop_str("ns16550a"))
    uart.add_prop("reg", prop_reg64((ADDR_UART_BASE, ADDR_UART_SIZE)))
    uart.add_prop("reg-shift", prop_u32(2))
    uart.add_prop("reg-io-width", prop_u32(4))
    uart.add_prop("clock-frequency", prop_u32(clock_hz))
    uart.add_prop("interrupt-parent", prop_u32(ph_plic))
    uart.add_prop("interrupts", prop_u32(IRQ_UART))

    # /soc/virtio_mmio@10001000 (VirtIO v2 MMIO split-VQ block transport, IRQ 2)
    virtio = soc.add_child(FdtNode("virtio_mmio@10001000"))
    virtio.add_prop("compatible", prop_str("virtio,mmio"))
    virtio.add_prop("reg", prop_reg64((ADDR_VIRTIO_BASE, ADDR_VIRTIO_SIZE)))
    virtio.add_prop("interrupt-parent", prop_u32(ph_plic))
    virtio.add_prop("interrupts", prop_u32(IRQ_VIRTIO))
    virtio.add_prop("dma-coherent", prop_empty())

    # /soc/aplic@10010000 (AIA APLIC wired-to-MSI forwarder)
    aplic = soc.add_child(FdtNode("aplic@10010000"))
    aplic.add_prop("#interrupt-cells", prop_u32(2))
    aplic.add_prop("compatible", prop_str("riscv,aplic"))
    aplic.add_prop("interrupt-controller", prop_empty())
    aplic.add_prop("reg", prop_reg64((ADDR_APLIC_BASE, ADDR_APLIC_SIZE)))
    aplic.add_prop("riscv,num-sources", prop_u32(NUM_IRQ_SOURCES))
    aplic.add_prop("msi-parent", prop_u32(ph_imsic_m))
    aplic.add_prop("phandle", prop_u32(ph_aplic))

    # /soc/cluster-csr@10020000 (MosaicRV Cluster RAS/Debug/Telemetry CSRs)
    ccsr = soc.add_child(FdtNode("cluster-csr@10020000"))
    ccsr.add_prop("compatible", prop_str("mosaic,w4-cluster-csr"))
    ccsr.add_prop("reg", prop_reg64((ADDR_CLUSTER_CSR_BASE, ADDR_CLUSTER_CSR_SIZE)))
    ccsr.add_prop("interrupt-parent", prop_u32(ph_plic))
    ccsr.add_prop("interrupts", prop_u32(IRQ_CLUSTER_RAS))

    # /soc/imsics@24000000 (AIA IMSIC M-mode files)
    imsic_m_irqs: list[int] = []
    for h in range(num_cores):
        imsic_m_irqs.extend([ph_cpu_intc[h], 11])
    imsic_m = soc.add_child(FdtNode("imsics@24000000"))
    imsic_m.add_prop("#interrupt-cells", prop_u32(0))
    imsic_m.add_prop("compatible", prop_str("riscv,imsics"))
    imsic_m.add_prop("interrupt-controller", prop_empty())
    imsic_m.add_prop("msi-controller", prop_empty())
    imsic_m.add_prop("reg", prop_reg64((ADDR_IMSIC_M_BASE, ADDR_IMSIC_M_SIZE)))
    imsic_m.add_prop("riscv,num-ids", prop_u32(255))
    imsic_m.add_prop("interrupts-extended", prop_u32(*imsic_m_irqs))
    imsic_m.add_prop("phandle", prop_u32(ph_imsic_m))

    # /soc/imsics@25000000 (AIA IMSIC S-mode + GEILEN=4 Guest files)
    imsic_s_irqs: list[int] = []
    for h in range(num_cores):
        imsic_s_irqs.extend([ph_cpu_intc[h], 9])
    imsic_s = soc.add_child(FdtNode("imsics@25000000"))
    imsic_s.add_prop("#interrupt-cells", prop_u32(0))
    imsic_s.add_prop("compatible", prop_str("riscv,imsics"))
    imsic_s.add_prop("interrupt-controller", prop_empty())
    imsic_s.add_prop("msi-controller", prop_empty())
    imsic_s.add_prop("reg", prop_reg64((ADDR_IMSIC_S_BASE, ADDR_IMSIC_S_SIZE)))
    imsic_s.add_prop("riscv,num-ids", prop_u32(255))
    imsic_s.add_prop("riscv,guest-index-bits", prop_u32(3))
    imsic_s.add_prop("interrupts-extended", prop_u32(*imsic_s_irqs))
    imsic_s.add_prop("phandle", prop_u32(ph_imsic_s))

    return root


def generate_dtb(
    num_cores: int = 2,
    num_banks: int | None = None,
    l2_ways: int = 4,
    l2_sets: int = 32,
    ram_size: int = DEFAULT_RAM_SIZE,
    enable_xor_comp: int = 1,
    enable_xver_ras: int = 1,
    pg16k: int = 1,
) -> bytes:
    tree = build_cluster_fdt_tree(
        num_cores=num_cores,
        num_banks=num_banks,
        l2_ways=l2_ways,
        l2_sets=l2_sets,
        ram_size=ram_size,
        enable_xor_comp=enable_xor_comp,
        enable_xver_ras=enable_xver_ras,
        pg16k=pg16k,
    )
    return FdtBuilder(boot_cpuid_phys=0).compile(tree)


# ============================================================================
# Independent Binary FDT v17 Parser & Validator (for --self-test)
# ============================================================================
def parse_dtb(blob: bytes) -> tuple[dict[str, int], list[tuple[int, int]], FdtNode]:
    if len(blob) < 40:
        raise ValueError(f"DTB too short: {len(blob)} bytes")

    fields = struct.unpack(">IIIIIIIIII", blob[:40])
    hdr = {
        "magic": fields[0],
        "totalsize": fields[1],
        "off_dt_struct": fields[2],
        "off_dt_strings": fields[3],
        "off_mem_rsvmap": fields[4],
        "version": fields[5],
        "last_comp_version": fields[6],
        "boot_cpuid_phys": fields[7],
        "size_dt_strings": fields[8],
        "size_dt_struct": fields[9],
    }

    if hdr["magic"] != FDT_MAGIC:
        raise ValueError(f"Bad FDT magic: 0x{hdr['magic']:08x}")
    if hdr["totalsize"] != len(blob):
        raise ValueError(
            f"FDT totalsize mismatch: header={hdr['totalsize']} actual={len(blob)}"
        )
    if hdr["version"] < 17 or hdr["last_comp_version"] > 17:
        raise ValueError(
            f"Unsupported FDT version={hdr['version']} comp={hdr['last_comp_version']}"
        )
    if hdr["off_mem_rsvmap"] % 8 != 0:
        raise ValueError("off_mem_rsvmap not 8-byte aligned")
    if hdr["off_dt_struct"] % 4 != 0:
        raise ValueError("off_dt_struct not 4-byte aligned")

    # Parse memory reservation block
    rsv_list: list[tuple[int, int]] = []
    pos = hdr["off_mem_rsvmap"]
    while True:
        if pos + 16 > len(blob):
            raise ValueError("Unterminated mem_rsvmap block")
        addr, size = struct.unpack(">QQ", blob[pos : pos + 16])
        pos += 16
        if addr == 0 and size == 0:
            break
        rsv_list.append((addr, size))

    # Parse structure block
    s_off = hdr["off_dt_struct"]
    s_end = s_off + hdr["size_dt_struct"]
    str_off = hdr["off_dt_strings"]
    str_end = str_off + hdr["size_dt_strings"]
    if s_end > len(blob) or str_end > len(blob):
        raise ValueError("FDT section extends past totalsize")

    def read_cstr_at(offset: int) -> str:
        end = blob.index(b"\x00", offset, str_end)
        return blob[offset:end].decode("ascii")

    stack: list[FdtNode] = []
    root: FdtNode | None = None
    p = s_off
    saw_end = False

    while p < s_end:
        tok = struct.unpack(">I", blob[p : p + 4])[0]
        p += 4
        if tok == FDT_NOP:
            continue
        elif tok == FDT_BEGIN_NODE:
            nul = blob.index(b"\x00", p, s_end)
            name = blob[p:nul].decode("ascii")
            p = align4(nul + 1)
            node = FdtNode(name)
            if stack:
                stack[-1].add_child(node)
            else:
                if root is not None:
                    raise ValueError("Multiple root nodes in FDT")
                root = node
            stack.append(node)
        elif tok == FDT_PROP:
            if not stack:
                raise ValueError("FDT_PROP outside node")
            plen, nameoff = struct.unpack(">II", blob[p : p + 8])
            p += 8
            pval = blob[p : p + plen]
            p = align4(p + plen)
            pname = read_cstr_at(str_off + nameoff)
            stack[-1].add_prop(pname, pval)
        elif tok == FDT_END_NODE:
            if not stack:
                raise ValueError("Unbalanced FDT_END_NODE")
            stack.pop()
        elif tok == FDT_END:
            saw_end = True
            break
        else:
            raise ValueError(f"Unknown FDT token 0x{tok:08x} at offset {p - 4}")

    if not saw_end or stack or root is None:
        raise ValueError("Malformed FDT structure termination")
    if p != s_end:
        raise ValueError(f"Trailing bytes in dt_struct: p={p} s_end={s_end}")

    return hdr, rsv_list, root


def decode_reg64(raw: bytes) -> list[tuple[int, int]]:
    if len(raw) % 16 != 0:
        raise ValueError(f"reg property length {len(raw)} not multiple of 16")
    return [
        struct.unpack(">QQ", raw[i : i + 16]) for i in range(0, len(raw), 16)
    ]


def decode_u32_list(raw: bytes) -> list[int]:
    if len(raw) % 4 != 0:
        raise ValueError(f"u32 list length {len(raw)} not multiple of 4")
    return [struct.unpack(">I", raw[i : i + 4])[0] for i in range(0, len(raw), 4)]


def decode_str_list(raw: bytes) -> list[str]:
    if not raw or raw[-1:] != b"\x00":
        raise ValueError("String list missing NUL terminator")
    return [s.decode("ascii") for s in raw[:-1].split(b"\x00")]


def format_dts(node: FdtNode, indent: int = 0) -> str:
    pad = "    " * indent
    header = "/ {" if indent == 0 and node.name == "" else f"{pad}{node.name} {{"
    lines = [header]
    for pname, pval in node.props:
        if len(pval) == 0:
            lines.append(f"{pad}    {pname};")
        elif (
            pname
            in (
                "compatible",
                "model",
                "device_type",
                "status",
                "riscv,isa",
                "mmu-type",
                "stdout-path",
                "bootargs",
                "reg-names",
            )
        ):
            strs = ", ".join(f'"{s}"' for s in decode_str_list(pval))
            lines.append(f"{pad}    {pname} = {strs};")
        elif len(pval) % 4 == 0:
            cells = " ".join(f"0x{v:x}" for v in decode_u32_list(pval))
            lines.append(f"{pad}    {pname} = <{cells}>;")
        else:
            hx = " ".join(f"{b:02x}" for b in pval)
            lines.append(f"{pad}    {pname} = [{hx}];")
    for ch in node.children:
        lines.append(format_dts(ch, indent + 1))
    lines.append(f"{pad}}};")
    return "\n".join(lines)


def validate_cluster_dtb(blob: bytes, expected_cores: int, expected_ram_size: int = DEFAULT_RAM_SIZE) -> dict[str, Any]:
    hdr, rsv, root = parse_dtb(blob)
    assert hdr["magic"] == FDT_MAGIC
    assert hdr["version"] == 17
    assert hdr["last_comp_version"] == 16
    assert rsv == []
    assert root.name == ""

    # Validate /memory@80000000
    mem = root.find_child("memory@80000000")
    assert mem is not None, "Missing /memory@80000000"
    assert decode_reg64(mem.prop_map()["reg"]) == [(ADDR_RAM_BASE, expected_ram_size)]

    # Validate /cpus and every cpu@h + interrupt-controller + l2-cache
    cpus = root.find_child("cpus")
    assert cpus is not None, "Missing /cpus"
    assert "mosaic,pg16k-capable" in cpus.prop_map()
    l2 = cpus.find_child("l2-cache")
    assert l2 is not None, "Missing /cpus/l2-cache"
    l2_phandle = decode_u32_list(l2.prop_map()["phandle"])[0]
    assert "mosaic,moxor-l2-cache" in decode_str_list(l2.prop_map()["compatible"])

    intc_phandles: list[int] = []
    cpu_nodes = [c for c in cpus.children if c.name.startswith("cpu@")]
    assert len(cpu_nodes) == expected_cores, f"Expected {expected_cores} cpus, got {len(cpu_nodes)}"
    for h, cpu in enumerate(cpu_nodes):
        pm = cpu.prop_map()
        assert cpu.name == f"cpu@{h}"
        assert decode_u32_list(pm["reg"]) == [h]
        assert decode_str_list(pm["mmu-type"]) == ["riscv,sv48"]
        assert "mosaic,pg16k-capable" in pm
        assert decode_u32_list(pm["next-level-cache"]) == [l2_phandle]
        intc = cpu.find_child("interrupt-controller")
        assert intc is not None, f"Missing interrupt-controller on cpu@{h}"
        assert decode_str_list(intc.prop_map()["compatible"]) == ["riscv,cpu-intc"]
        intc_phandles.append(decode_u32_list(intc.prop_map()["phandle"])[0])
    assert len(set(intc_phandles)) == expected_cores, "Duplicate cpu-intc phandles"

    # Validate /soc peripherals against exact w4_cluster_top.sv address map
    soc = root.find_child("soc")
    assert soc is not None, "Missing /soc"

    expected_mmio = {
        "clint@2000000": (ADDR_ACLINT_BASE, ADDR_ACLINT_SIZE),
        "plic@c000000": (ADDR_PLIC_BASE, ADDR_PLIC_SIZE),
        "serial@10000000": (ADDR_UART_BASE, ADDR_UART_SIZE),
        "virtio_mmio@10001000": (ADDR_VIRTIO_BASE, ADDR_VIRTIO_SIZE),
        "aplic@10010000": (ADDR_APLIC_BASE, ADDR_APLIC_SIZE),
        "cluster-csr@10020000": (ADDR_CLUSTER_CSR_BASE, ADDR_CLUSTER_CSR_SIZE),
        "imsics@24000000": (ADDR_IMSIC_M_BASE, ADDR_IMSIC_M_SIZE),
        "imsics@25000000": (ADDR_IMSIC_S_BASE, ADDR_IMSIC_S_SIZE),
    }
    for node_name, (exp_base, exp_sz) in expected_mmio.items():
        node = soc.find_child(node_name)
        assert node is not None, f"Missing /soc/{node_name}"
        regs = decode_reg64(node.prop_map()["reg"])
        assert regs[0] == (exp_base, exp_sz), (
            f"/soc/{node_name} reg[0]={regs[0]} != {(exp_base, exp_sz)}"
        )

    # Verify PLIC, CLINT, APLIC, IMSIC phandle cross-references
    plic = soc.find_child("plic@c000000")
    assert plic is not None
    plic_ph = decode_u32_list(plic.prop_map()["phandle"])[0]
    assert len(decode_u32_list(plic.prop_map()["interrupts-extended"])) == 4 * expected_cores

    clint = soc.find_child("clint@2000000")
    assert clint is not None
    assert len(decode_u32_list(clint.prop_map()["interrupts-extended"])) == 4 * expected_cores

    uart = soc.find_child("serial@10000000")
    assert uart is not None
    assert decode_str_list(uart.prop_map()["compatible"]) == ["ns16550a"]
    assert decode_u32_list(uart.prop_map()["interrupt-parent"]) == [plic_ph]
    assert decode_u32_list(uart.prop_map()["interrupts"]) == [IRQ_UART]

    virtio = soc.find_child("virtio_mmio@10001000")
    assert virtio is not None
    assert decode_str_list(virtio.prop_map()["compatible"]) == ["virtio,mmio"]
    assert decode_u32_list(virtio.prop_map()["interrupt-parent"]) == [plic_ph]
    assert decode_u32_list(virtio.prop_map()["interrupts"]) == [IRQ_VIRTIO]
    assert "dma-coherent" in virtio.prop_map()

    imsic_m = soc.find_child("imsics@24000000")
    aplic = soc.find_child("aplic@10010000")
    assert imsic_m is not None and aplic is not None
    assert decode_u32_list(aplic.prop_map()["msi-parent"]) == decode_u32_list(
        imsic_m.prop_map()["phandle"]
    )

    return {
        "num_cores": expected_cores,
        "totalsize": hdr["totalsize"],
        "struct_bytes": hdr["size_dt_struct"],
        "strings_bytes": hdr["size_dt_strings"],
        "soc_nodes": len(soc.children),
    }


def run_self_test() -> int:
    print("=== MosaicRV FDT v17 Generator Self-Test (NUM_CORES in {1,2,4,6,8}, PG16K in {0,1}) ===")
    for pg16k in (1, 0):
        for nc in VALID_NUM_CORES:
            blob = generate_dtb(num_cores=nc, pg16k=pg16k)
            info = validate_cluster_dtb(blob, expected_cores=nc)
            print(
                f"  [PASS] NUM_CORES={nc} PG16K={pg16k}: DTB magic=0xd00dfeed v17 "
                f"totalsize={info['totalsize']}B (struct={info['struct_bytes']}B, "
                f"strings={info['strings_bytes']}B, soc_nodes={info['soc_nodes']})"
            )
    print("PASS: All 10 cluster DTB topologies (4KB + 16KB) generated and binary-validated (0 errors).")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(
        description="MosaicRV w4_cluster_top Pure-Python FDT (.dtb) Generator"
    )
    ap.add_argument("--num-cores", type=int, default=2, choices=VALID_NUM_CORES)
    ap.add_argument("--num-banks", type=int, default=None, choices=VALID_NUM_BANKS)
    ap.add_argument("--l2-ways", type=int, default=4)
    ap.add_argument("--l2-sets", type=int, default=32)
    ap.add_argument(
        "--ram-size",
        type=lambda s: int(s, 0),
        default=DEFAULT_RAM_SIZE,
        help="Main memory size in bytes (default: 0x200000 = 2 MiB)",
    )
    ap.add_argument("--enable-xor-comp", type=int, default=1, choices=(0, 1, 2))
    ap.add_argument("--enable-xver-ras", type=int, default=1, choices=(0, 1))
    ap.add_argument("--pg16k", type=int, default=1, choices=(0, 1))
    ap.add_argument("--out", type=Path, default=None, help="Output .dtb file path")
    ap.add_argument("--dump-dts", action="store_true", help="Print human-readable DTS")
    ap.add_argument(
        "--self-test",
        action="store_true",
        help="Generate & binary-parse DTBs for NUM_CORES in {1,2,4,6,8}",
    )
    args = ap.parse_args()

    if args.self_test:
        return run_self_test()

    blob = generate_dtb(
        num_cores=args.num_cores,
        num_banks=args.num_banks,
        l2_ways=args.l2_ways,
        l2_sets=args.l2_sets,
        ram_size=args.ram_size,
        enable_xor_comp=args.enable_xor_comp,
        enable_xver_ras=args.enable_xver_ras,
        pg16k=args.pg16k,
    )
    info = validate_cluster_dtb(
        blob, expected_cores=args.num_cores, expected_ram_size=args.ram_size
    )

    if args.dump_dts:
        _, _, root = parse_dtb(blob)
        print("/dts-v1/;\n")
        print(format_dts(root))

    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_bytes(blob)
        print(
            f"Wrote {args.out} ({info['totalsize']} bytes, "
            f"NUM_CORES={args.num_cores}, magic=0xd00dfeed, v17)."
        )
    elif not args.dump_dts:
        print(
            f"Generated valid FDT v17 ({info['totalsize']} bytes, "
            f"NUM_CORES={args.num_cores}); pass --out or --dump-dts."
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
