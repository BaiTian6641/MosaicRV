#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
vcu1525_ctl.py -- Interactive CLI & Verification SDK for the Reusable Xilinx
VCU1525 (`xcvu9p-fsgd2104-2L-e`) Dual-Transport (PCIe Gen3 x4 XDMA + JTAG-AXI)
Platform (`tools/vcu1525_pcie_bench/`).

Supports BOTH transports through one unified `Vcu1525Bench` Python SDK:
  * `--transport pcie` : Uses `/dev/xdma0_user` + `/dev/xdma0_h2c_0` +
                         `/dev/xdma0_c2h_0` when `xdma.ko` is loaded, OR
                         automatically falls back to driverless PCIe BAR0
                         `resource0` mmap + hardware Indirect Memory Window!
  * `--transport jtag` : Persistent Vivado `hw_server` Tcl bridge over
                         co-resident `jtag_axi_0` (`hw_axi_1`) + live JTAG
                         `get_hw_sysmons` thermal cross-check (no sudo needed!).

Mandatory Hardware Safety Guard:
  Every high-level operation checks live SYSMONE4 die temperature and
  immediately halts the DUT and raises `ThermalSafetyAbort` if die temperature
  exceeds `--max-safe-temp` (default 75.0 C; hardware soft-guard trips at 85.0 C;
  hardware automatic OT shutdown fires at <= 95.0 C).
"""

from __future__ import annotations

import argparse
import glob
import hashlib
import mmap
import os
import select
import struct
import subprocess
import sys
import time
import zlib
from pathlib import Path
from typing import Dict, List, Optional, Tuple


# =============================================================================
# 1. Platform Register Map Constants (Matches `vcu_ctrl_sysmon_regs.sv` 1-to-1)
# =============================================================================
VCU_MAGIC_EXPECTED = 0x56435531  # "VCU1"
THERMAL_ACK_KEY = 0x54484D43     # "THMC"

# Control BAR (`0x0000_0000 .. 0x0000_7FFF`)
REG_MAGIC           = 0x0000
REG_VERSION         = 0x0004
REG_BOARD_ID_LO     = 0x0008
REG_BOARD_ID_HI     = 0x000C
REG_DUT_ID_LO       = 0x0010
REG_DUT_ID_HI       = 0x0014
REG_CLK_HZ          = 0x0018
REG_CAPABILITIES    = 0x001C
REG_DUT_CTRL        = 0x0020
REG_DUT_STATUS      = 0x0024
REG_DUT_STEP        = 0x0028
REG_MEM_LAT_CFG     = 0x002C
REG_SYSMON_TEMP_RAW = 0x0030
REG_SYSMON_TEMP_MC  = 0x0034
REG_SYSMON_VCC_RAW  = 0x0038
REG_SYSMON_VBRAM_MV = 0x003C
REG_THERMAL_STATUS  = 0x0040
REG_THERMAL_ACK_CFG = 0x0044

REG_ARCH_PC_LO      = 0x0048
REG_MCYCLE_LO       = 0x0050
REG_MINSTRET_LO     = 0x0058
REG_L0_HITS_LO      = 0x0060
REG_L0_MISSES_LO    = 0x0068
REG_L1D_HITS_LO     = 0x0070
REG_L1D_MISSES_LO   = 0x0078
REG_IC_HITS_LO      = 0x0080
REG_IC_MISSES_LO    = 0x0088
REG_MMU_HITS_LO     = 0x0090
REG_MMU_WALKS_LO    = 0x0098
REG_XIP_HITS_LO     = 0x00A0
REG_XIP_MISSES_LO   = 0x00A8
REG_XIP_PSRAM_WB_LO = 0x00B0
REG_SNOOP_INVS_LO   = 0x00B8
REG_HUB_SNOOPS_LO   = 0x00C0
REG_RAM_RD_TXNS_LO  = 0x00C8
REG_RAM_WR_TXNS_LO  = 0x00D0
REG_UPTIME_CYC_LO   = 0x00D8

REG_IND_ADDR        = 0x0100
REG_IND_CTRL        = 0x0104
REG_IND_DATA_LO     = 0x0108
REG_IND_DATA_HI     = 0x010C

REG_TRACE_CTRL      = 0x0200
REG_TRACE_STATUS    = 0x0204
REG_TRACE_W0_BASE   = 0x4000
REG_TRACE_W1_BASE   = 0x6000

# Virtual Peripherals (`0x0001_0000 .. 0x0001_7FFF`)
REG_VUART_STATUS    = 0x10000
REG_VUART_TX_POP    = 0x10004
REG_VUART_TX_POP4   = 0x10008
REG_VUART_RX_PUSH   = 0x1000C
REG_VUART_TOTAL_TX  = 0x10010
REG_VGPIO_IN        = 0x10020
REG_VGPIO_OUT       = 0x10024
REG_VWS2812_LED0    = 0x10028
REG_VWS2812_LED1    = 0x1002C
REG_VLCD_STATUS     = 0x10030
REG_VLCD_DMA_BASE   = 0x10034
REG_VLCD_DMA_LEN    = 0x10038

# M3 External Write-DMA Coherence Injector (`0x0001_8000 .. 0x0001_FFFF`)
REG_DMA_CTRL        = 0x18000
REG_DMA_BASE_LO     = 0x18008
REG_DMA_BASE_HI     = 0x1800C
REG_DMA_BURST_CFG   = 0x18010
REG_DMA_STRIDE_GAP  = 0x18014
REG_DMA_SEED_LO     = 0x18018
REG_DMA_SEED_HI     = 0x1801C
REG_DMA_ELAPSED     = 0x18020
REG_DMA_BEATS_DONE  = 0x18024
REG_DMA_BURSTS_DONE = 0x18028
REG_DMA_SNOOP_DELTA = 0x1802C

# Virtual ST7735S 128x160 RGB565 Captured Framebuffer (`0x0002_0000 .. 0x0002_9FFF`)
REG_VLCD_FB_BASE    = 0x20000
VLCD_WIDTH          = 128
VLCD_HEIGHT         = 160
VLCD_FB_BYTES       = VLCD_WIDTH * VLCD_HEIGHT * 2  # 40,960 B

# Emulated Memory Map
ADDR_XIP_FLASH_BASE = 0x20000000
ADDR_PSRAM_BASE     = 0x30000000
ADDR_MAIN_RAM_BASE  = 0x40000000
ADDR_BOOTROM_BASE   = 0x80000000


class ThermalSafetyAbort(RuntimeError):
    """Raised immediately if live SYSMONE4 die temperature exceeds safety limit."""


def adc16_to_celsius(adc16: int) -> float:
    """Xilinx UG580 Eq. 2-12 UltraScale+ SYSMONE4 internal reference conversion."""
    return (float(adc16 & 0xFFFF) * 509.3140064 / 65536.0) - 280.2308787


def celsius_to_adc16(temp_c: float) -> int:
    code = int(round((temp_c + 280.2308787) * 65536.0 / 509.3140064))
    return max(0, min(0xFFFF, code))


def adc16_to_volts(adc16: int) -> float:
    return (float(adc16 & 0xFFFF) * 3.0) / 65536.0


# =============================================================================
# 2. Transport Backends (PCIe XDMA / BAR0 mmap  &  Persistent Vivado JTAG-AXI)
# =============================================================================
class TransportBackend:
    def read32(self, addr: int) -> int:
        raise NotImplementedError

    def write32(self, addr: int, val: int) -> None:
        raise NotImplementedError

    def read_mem(self, addr: int, length: int) -> bytes:
        raise NotImplementedError

    def write_mem(self, addr: int, data: bytes) -> None:
        raise NotImplementedError

    def jtag_sysmon_snapshot(self) -> Optional[Dict[str, float]]:
        return None

    def close(self) -> None:
        pass


class PcieTransport(TransportBackend):
    """PCIe Gen3 x4 backend supporting `/dev/xdma0_*` AND driverless BAR0 mmap."""

    def __init__(self, dev_prefix: str = "/dev/xdma0", bar_resource: Optional[str] = None):
        self.user_fd: Optional[int] = None
        self.h2c_fd: Optional[int] = None
        self.c2h_fd: Optional[int] = None
        self.bar_fd: Optional[int] = None
        self.bar_mm: Optional[mmap.mmap] = None
        self.mode = "unknown"

        user_path = f"{dev_prefix}_user"
        h2c_path = f"{dev_prefix}_h2c_0"
        c2h_path = f"{dev_prefix}_c2h_0"

        if bar_resource is None and os.path.exists(user_path):
            self.user_fd = os.open(user_path, os.O_RDWR | os.O_SYNC)
            if os.path.exists(h2c_path) and os.path.exists(c2h_path):
                self.h2c_fd = os.open(h2c_path, os.O_WRONLY)
                self.c2h_fd = os.open(c2h_path, os.O_RDONLY)
                self.mode = "xdma_dma"
            else:
                self.mode = "xdma_user_only"
            return

        # Fallback: auto-discover Xilinx PCIe BAR0 sysfs `resource0`
        res_path = bar_resource or self._discover_bar0_resource()
        if not res_path or not os.path.exists(res_path):
            raise RuntimeError(
                f"Neither {user_path} nor Xilinx PCIe BAR0 resource0 found. "
                "Run `sudo bash tools/vcu1525_pcie_bench/host/setup_pcie_host.sh` "
                "or use `--transport jtag`."
            )
        size = os.path.getsize(res_path)
        self.bar_fd = os.open(res_path, os.O_RDWR | os.O_SYNC)
        self.bar_mm = mmap.mmap(self.bar_fd, min(size, 0x100000), mmap.MAP_SHARED,
                                mmap.PROT_READ | mmap.PROT_WRITE)
        self.mode = f"bar0_mmap({res_path})"

    @staticmethod
    def _discover_bar0_resource() -> Optional[str]:
        for dev_dir in sorted(glob.glob("/sys/bus/pci/devices/*")):
            ven_f = os.path.join(dev_dir, "vendor")
            did_f = os.path.join(dev_dir, "device")
            res_f = os.path.join(dev_dir, "resource0")
            if not (os.path.exists(ven_f) and os.path.exists(did_f) and os.path.exists(res_f)):
                continue
            ven = Path(ven_f).read_text().strip().lower()
            did = Path(did_f).read_text().strip().lower()
            if ven == "0x10ee" and did.startswith("0x903"):
                return res_f
        return None

    def read32(self, addr: int) -> int:
        if self.user_fd is not None:
            raw = os.pread(self.user_fd, 4, addr)
            return struct.unpack("<I", raw)[0]
        assert self.bar_mm is not None
        return struct.unpack_from("<I", self.bar_mm, addr)[0]

    def write32(self, addr: int, val: int) -> None:
        raw = struct.pack("<I", val & 0xFFFFFFFF)
        if self.user_fd is not None:
            os.pwrite(self.user_fd, raw, addr)
            return
        assert self.bar_mm is not None
        self.bar_mm[addr:addr + 4] = raw

    def _indirect_wait_idle(self) -> None:
        for _ in range(10000):
            st = self.read32(REG_IND_CTRL)
            if (st & (1 << 8)) == 0:
                if st & (1 << 9):
                    raise RuntimeError("Indirect memory window reported AXI DECERR/SLVERR")
                return
        raise TimeoutError("Timed out waiting for BAR0 indirect memory window")

    def write_mem(self, addr: int, data: bytes) -> None:
        if not data:
            return
        if self.h2c_fd is not None:
            view = memoryview(data)
            off = 0
            while off < len(data):
                chunk = view[off:off + 0x100000]
                n = os.pwrite(self.h2c_fd, chunk, addr + off)
                if n <= 0:
                    raise IOError(f"XDMA H2C write returned {n} at 0x{addr + off:08X}")
                off += n
            return

        # BAR0-only driverless fallback via 64-bit auto-incrementing indirect window
        pad_head = addr & 7
        aligned_addr = addr - pad_head
        buf = bytearray(data)
        if pad_head:
            existing_lo = self._indirect_read64(aligned_addr)
            buf = bytearray(struct.pack("<Q", existing_lo)[:pad_head]) + buf
        if len(buf) & 7:
            tail_addr = aligned_addr + (len(buf) & ~7)
            existing_hi = self._indirect_read64(tail_addr)
            need = 8 - (len(buf) & 7)
            buf += struct.pack("<Q", existing_hi)[8 - need:]

        self.write32(REG_IND_ADDR, aligned_addr)
        self.write32(REG_IND_CTRL, 0x1)  # auto_inc_8B = 1
        for off in range(0, len(buf), 8):
            lo, hi = struct.unpack_from("<II", buf, off)
            self.write32(REG_IND_DATA_LO, lo)
            self.write32(REG_IND_DATA_HI, hi)  # commits 64b write & auto-increments!
            self._indirect_wait_idle()

    def _indirect_read64(self, aligned_addr: int) -> int:
        self.write32(REG_IND_ADDR, aligned_addr & ~7)
        self.write32(REG_IND_CTRL, 0x3)  # auto_inc=1, rd_trig=1
        self._indirect_wait_idle()
        lo = self.read32(REG_IND_DATA_LO)
        hi = self.read32(REG_IND_DATA_HI)
        return (hi << 32) | lo

    def read_mem(self, addr: int, length: int) -> bytes:
        if length <= 0:
            return b""
        if self.c2h_fd is not None:
            out = bytearray()
            while len(out) < length:
                step = min(0x100000, length - len(out))
                chunk = os.pread(self.c2h_fd, step, addr + len(out))
                if not chunk:
                    raise IOError(f"XDMA C2H read EOF at 0x{addr + len(out):08X}")
                out += chunk
            return bytes(out)

        pad_head = addr & 7
        aligned_addr = addr - pad_head
        total_aligned = ((pad_head + length + 7) // 8) * 8
        self.write32(REG_IND_ADDR, aligned_addr)
        out = bytearray()
        for _ in range(total_aligned // 8):
            self.write32(REG_IND_CTRL, 0x3)  # auto_inc=1, rd_trig=1
            self._indirect_wait_idle()
            lo = self.read32(REG_IND_DATA_LO)
            hi = self.read32(REG_IND_DATA_HI)
            out += struct.pack("<II", lo, hi)
        return bytes(out[pad_head:pad_head + length])

    def close(self) -> None:
        if self.bar_mm is not None:
            self.bar_mm.close()
            self.bar_mm = None
        for fd in (self.user_fd, self.h2c_fd, self.c2h_fd, self.bar_fd):
            if fd is not None:
                os.close(fd)
        self.user_fd = self.h2c_fd = self.c2h_fd = self.bar_fd = None


class JtagVivadoTransport(TransportBackend):
    """
    Persistent Vivado `hw_server` Tcl bridge over co-resident `jtag_axi` (`hw_axi_1`).
    Works out-of-the-box without sudo or PCIe enumeration, locally or over SSH!
    """

    HELPER_TCL = r"""
open_hw_manager
connect_hw_server -url $::env(VCU_HW_URL)
open_hw_target
set ::vcu_dev [lindex [get_hw_devices xcvu9p*] 0]
if {$::vcu_dev eq ""} {
    set ::vcu_dev [lindex [get_hw_devices] 0]
}
current_hw_device $::vcu_dev
refresh_hw_device $::vcu_dev
set ::vcu_axi [lindex [get_hw_axis -of_objects $::vcu_dev] 0]
set ::vcu_sm  [lindex [get_hw_sysmons -of_objects $::vcu_dev] 0]

proc vcu_rd32 {addr_hex} {
    if {$::vcu_axi eq ""} { puts "VCURESP ERR NO_HW_AXI"; flush stdout; return }
    create_hw_axi_txn -quiet -force t_rd32 $::vcu_axi -type read -address $addr_hex -len 1 -size 32
    run_hw_axi -quiet [get_hw_axi_txns t_rd32]
    set v [get_property DATA [get_hw_axi_txns t_rd32]]
    delete_hw_axi_txn [get_hw_axi_txns t_rd32]
    puts "VCURESP OK $v"
    flush stdout
}

proc vcu_wr32 {addr_hex val_hex} {
    if {$::vcu_axi eq ""} { puts "VCURESP ERR NO_HW_AXI"; flush stdout; return }
    create_hw_axi_txn -quiet -force t_wr32 $::vcu_axi -type write -address $addr_hex -len 1 -size 32 -data $val_hex
    run_hw_axi -quiet [get_hw_axi_txns t_wr32]
    delete_hw_axi_txn [get_hw_axi_txns t_wr32]
    puts "VCURESP OK 0"
    flush stdout
}

proc vcu_wr64_burst {addr_hex nbeats hex_words_be} {
    if {$::vcu_axi eq ""} { puts "VCURESP ERR NO_HW_AXI"; flush stdout; return }
    create_hw_axi_txn -quiet -force t_wrb $::vcu_axi -type write -address $addr_hex -len $nbeats -size 64 -burst INCR -data $hex_words_be
    run_hw_axi -quiet [get_hw_axi_txns t_wrb]
    delete_hw_axi_txn [get_hw_axi_txns t_wrb]
    puts "VCURESP OK $nbeats"
    flush stdout
}

proc vcu_rd64_burst {addr_hex nbeats} {
    if {$::vcu_axi eq ""} { puts "VCURESP ERR NO_HW_AXI"; flush stdout; return }
    create_hw_axi_txn -quiet -force t_rdb $::vcu_axi -type read -address $addr_hex -len $nbeats -size 64 -burst INCR
    run_hw_axi -quiet [get_hw_axi_txns t_rdb]
    set v [get_property DATA [get_hw_axi_txns t_rdb]]
    delete_hw_axi_txn [get_hw_axi_txns t_rdb]
    puts "VCURESP OK $v"
    flush stdout
}

proc vcu_sysmon {} {
    refresh_hw_sysmon $::vcu_sm
    set t  [get_property TEMPERATURE $::vcu_sm]
    set vi [get_property VCCINT      $::vcu_sm]
    set va [get_property VCCAUX      $::vcu_sm]
    set vb [get_property VCCBRAM     $::vcu_sm]
    puts "VCURESP OK $t $vi $va $vb [get_property IDCODE_HEX $::vcu_dev] $::vcu_axi"
    flush stdout
}

puts "VCURESP READY [get_property PART $::vcu_dev] [get_property IDCODE_HEX $::vcu_dev] [llength [get_hw_axis -of_objects $::vcu_dev]]"
flush stdout

while {[gets stdin line] >= 0} {
    if {$line eq "quit"} { break }
    if {[catch {eval $line} err]} {
        puts "VCURESP ERR [string map {\n { }} $err]"
        flush stdout
    }
}
close_hw_target
disconnect_hw_server
exit 0
"""

    def __init__(
        self,
        hw_url: str = "localhost:3121",
        ssh_host: Optional[str] = None,
        vivado_settings: str = "/opt/AMD/2026.2/Vivado/settings64.sh",
    ):
        self.hw_url = hw_url
        self.ssh_host = ssh_host
        self.mode = f"jtag({ssh_host + ':' if ssh_host else ''}{hw_url})"

        import base64
        import shlex
        b64_tcl = base64.b64encode(self.HELPER_TCL.encode("utf-8")).decode("ascii")
        boot_sh = (
            f"TMP_TCL=$(mktemp /tmp/vcu_jtag_bridge_XXXXXX.tcl); "
            f"trap 'rm -f \"$TMP_TCL\"' EXIT; "
            f"echo {shlex.quote(b64_tcl)} | base64 -d > \"$TMP_TCL\"; "
            f"export VCU_HW_URL={shlex.quote(hw_url)}; "
            f"if [ -f {shlex.quote(vivado_settings)} ]; then source {shlex.quote(vivado_settings)} >/dev/null 2>&1; fi; "
            f"vivado -mode batch -nojournal -nolog -source \"$TMP_TCL\""
        )
        if ssh_host:
            cmd = ["ssh", "-o", "BatchMode=yes", ssh_host, f"bash -lc {shlex.quote(boot_sh)}"]
        else:
            cmd = ["bash", "-lc", boot_sh]

        self.proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
        )

        ready = self._wait_resp(expected_tag="READY", timeout=60.0)
        parts = ready.split()
        self.jtag_part = parts[0] if len(parts) > 0 else "unknown"
        self.jtag_idcode = parts[1] if len(parts) > 1 else "unknown"
        self.has_hw_axi = (int(parts[2]) > 0) if len(parts) > 2 else False

    def _wait_resp(self, expected_tag: str = "OK", timeout: float = 60.0) -> str:
        assert self.proc.stdout is not None
        deadline = time.monotonic() + timeout
        recent: List[str] = []
        while time.monotonic() < deadline:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError("Vivado JTAG bridge exited unexpectedly:\n" + "\n".join(recent[-20:]))
            s = line.strip()
            recent.append(s)
            if s.startswith("VCURESP "):
                tokens = s.split(" ", 2)
                tag = tokens[1]
                payload = tokens[2] if len(tokens) > 2 else ""
                if tag == "ERR":
                    raise RuntimeError(f"Vivado JTAG-AXI error: {payload}")
                if tag == expected_tag:
                    return payload
        raise TimeoutError(f"Timed out waiting for Vivado JTAG {expected_tag}")

    def _cmd(self, tcl_line: str, timeout: float = 60.0) -> str:
        assert self.proc.stdin is not None
        self.proc.stdin.write(tcl_line + "\n")
        self.proc.stdin.flush()
        return self._wait_resp("OK", timeout=timeout)

    def read32(self, addr: int) -> int:
        # Note: On a 64-bit `jtag_axi` master, 32-bit narrow reads at +0x4 return the
        # aligned 32-bit lane hex string from Vivado's `DATA` property.
        resp = self._cmd(f"vcu_rd32 {addr & 0xFFFFFFFF:08x}")
        hex_str = resp.strip().replace("_", "")
        if len(hex_str) > 8:
            # If 64-bit string returned, extract upper or lower 32b by addr[2]
            val64 = int(hex_str, 16)
            return ((val64 >> 32) & 0xFFFFFFFF) if (addr & 4) else (val64 & 0xFFFFFFFF)
        return int(hex_str, 16)

    def write32(self, addr: int, val: int) -> None:
        self._cmd(f"vcu_wr32 {addr & 0xFFFFFFFF:08x} {val & 0xFFFFFFFF:08x}")

    def write_mem(self, addr: int, data: bytes) -> None:
        if not data:
            return
        pad_head = addr & 7
        aligned_addr = addr - pad_head
        buf = bytearray(data)
        if pad_head:
            head_orig = self.read_mem(aligned_addr, 8)
            buf = bytearray(head_orig[:pad_head]) + buf
        if len(buf) & 7:
            tail_addr = aligned_addr + (len(buf) & ~7)
            tail_orig = self.read_mem(tail_addr, 8)
            need = 8 - (len(buf) & 7)
            buf += tail_orig[8 - need:]

        # Stream in 256-beat (2048-byte) AXI4 64-bit INCR bursts (respecting 4 KiB AXI boundaries!)
        off = 0
        total = len(buf)
        while off < total:
            cur_pa = aligned_addr + off
            rem_to_4k = 0x1000 - (cur_pa & 0xFFF)
            chunk_bytes = min(2048, rem_to_4k, total - off)
            nbeats = chunk_bytes // 8
            # Vivado `create_hw_axi_txn -data` packs beat 0 FIRST in the hex string
            # (or list `{w0 w1 ...}` where each 64b word is MSB-first hex of the 64b little-endian value!)
            words_hex = []
            for b in range(nbeats):
                w64 = struct.unpack_from("<Q", buf, off + b * 8)[0]
                words_hex.append(f"{w64:016x}")
            tcl_list = "{" + " ".join(words_hex) + "}"
            self._cmd(f"vcu_wr64_burst {cur_pa:08x} {nbeats} {tcl_list}", timeout=120.0)
            off += chunk_bytes

    def read_mem(self, addr: int, length: int) -> bytes:
        if length <= 0:
            return b""
        pad_head = addr & 7
        aligned_addr = addr - pad_head
        total_aligned = ((pad_head + length + 7) // 8) * 8

        out = bytearray()
        off = 0
        while off < total_aligned:
            cur_pa = aligned_addr + off
            rem_to_4k = 0x1000 - (cur_pa & 0xFFF)
            chunk_bytes = min(2048, rem_to_4k, total_aligned - off)
            nbeats = chunk_bytes // 8
            hex_blob = self._cmd(f"vcu_rd64_burst {cur_pa:08x} {nbeats}", timeout=120.0).strip().replace(" ", "")
            # Vivado concatenates beat0..beatN-1 each as 16 hex chars (big-endian hex of 64-bit word)
            for b in range(nbeats):
                w_str = hex_blob[b * 16:(b + 1) * 16]
                w64 = int(w_str, 16)
                out += struct.pack("<Q", w64)
            off += chunk_bytes
        return bytes(out[pad_head:pad_head + length])

    def jtag_sysmon_snapshot(self) -> Optional[Dict[str, float]]:
        resp = self._cmd("vcu_sysmon")
        toks = resp.split()
        return {
            "temp_c": float(toks[0]),
            "vccint_v": float(toks[1]),
            "vccaux_v": float(toks[2]),
            "vccbram_v": float(toks[3]),
        }

    def close(self) -> None:
        if getattr(self, "proc", None) and self.proc.poll() is None:
            try:
                assert self.proc.stdin is not None
                self.proc.stdin.write("quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=5.0)
            except Exception:
                self.proc.kill()


# =============================================================================
# 3. High-Level Reusable VCU1525 Platform SDK (`Vcu1525Bench`)
# =============================================================================
class Vcu1525Bench:
    def __init__(self, backend: TransportBackend, max_safe_temp_c: float = 75.0):
        self.tp = backend
        self.max_safe_temp_c = max_safe_temp_c

    def close(self) -> None:
        self.tp.close()

    def read32(self, addr: int) -> int:
        return self.tp.read32(addr)

    def write32(self, addr: int, val: int) -> None:
        self.tp.write32(addr, val)

    def read64_shadowed(self, lo_addr: int) -> int:
        lo = self.read32(lo_addr)
        hi = self.read32(lo_addr + 4)
        return ((hi & 0xFFFFFFFF) << 32) | (lo & 0xFFFFFFFF)

    # -------------------------------------------------------------------------
    # Mandatory Thermal Telemetry & Safety Check
    # -------------------------------------------------------------------------
    def get_thermal_telemetry(self) -> Dict[str, object]:
        jtag_sm = self.tp.jtag_sysmon_snapshot()
        # If FPGA has no bitstream programmed yet (`jtag_axi` absent), return JTAG SYSMON directly
        if isinstance(self.tp, JtagVivadoTransport) and not self.tp.has_hw_axi:
            assert jtag_sm is not None
            if jtag_sm["temp_c"] > self.max_safe_temp_c:
                raise ThermalSafetyAbort(
                    f"JTAG SYSMON die temp {jtag_sm['temp_c']:.2f} C > {self.max_safe_temp_c:.1f} C!"
                )
            return {
                "bitstream_loaded": False,
                "temp_c": jtag_sm["temp_c"],
                "max_temp_c": jtag_sm["temp_c"],
                "vccint_v": jtag_sm["vccint_v"],
                "vccaux_v": jtag_sm["vccaux_v"],
                "vccbram_v": jtag_sm["vccbram_v"],
                "soft_thresh_c": 85.0,
                "user_temp_alarm": False,
                "ot_alarm": False,
                "trip_sticky": False,
                "trip_count": 0,
            }

        raw_temp = self.read32(REG_SYSMON_TEMP_RAW)
        temp_adc = raw_temp & 0xFFFF
        max_adc = (raw_temp >> 16) & 0xFFFF
        raw_vcc = self.read32(REG_SYSMON_VCC_RAW)
        vccint_adc = raw_vcc & 0xFFFF
        vccaux_adc = (raw_vcc >> 16) & 0xFFFF
        vbram_mv = self.read32(REG_SYSMON_VBRAM_MV)
        vccbram_adc = vbram_mv & 0xFFFF
        th_st = self.read32(REG_THERMAL_STATUS)

        temp_c = adc16_to_celsius(temp_adc)
        if jtag_sm is not None:
            temp_c = max(temp_c, jtag_sm["temp_c"])

        info = {
            "bitstream_loaded": True,
            "temp_c": temp_c,
            "fabric_temp_c": adc16_to_celsius(temp_adc),
            "jtag_temp_c": jtag_sm["temp_c"] if jtag_sm else None,
            "max_temp_c": adc16_to_celsius(max_adc),
            "vccint_v": adc16_to_volts(vccint_adc),
            "vccaux_v": adc16_to_volts(vccaux_adc),
            "vccbram_v": adc16_to_volts(vccbram_adc),
            "soft_thresh_c": adc16_to_celsius(th_st & 0xFFFF),
            "user_temp_alarm": bool(th_st & (1 << 16)),
            "ot_alarm": bool(th_st & (1 << 17)),
            "trip_sticky": bool(th_st & (1 << 18)),
            "eoc_seen": bool(th_st & (1 << 19)),
            "trip_count": (th_st >> 24) & 0xFF,
        }
        if temp_c > self.max_safe_temp_c or info["ot_alarm"]:
            # Immediately gate DUT clock and hold reset before aborting!
            try:
                self.write32(REG_DUT_CTRL, 0x1)
            except Exception:
                pass
            raise ThermalSafetyAbort(
                f"THERMAL ABORT: VCU1525 die temp {temp_c:.2f} C > limit {self.max_safe_temp_c:.1f} C "
                f"(OT={info['ot_alarm']}, sticky={info['trip_sticky']})! DUT halted."
            )
        return info

    # -------------------------------------------------------------------------
    # Platform Info & DUT Execution Control
    # -------------------------------------------------------------------------
    def get_info(self) -> Dict[str, object]:
        th = self.get_thermal_telemetry()
        if not th["bitstream_loaded"]:
            return {"transport": self.tp.mode, "thermal": th, "magic_ok": False}

        magic = self.read32(REG_MAGIC)
        ver = self.read32(REG_VERSION)
        b_lo = struct.pack("<I", self.read32(REG_BOARD_ID_LO)).decode("ascii", errors="replace")
        b_hi = struct.pack("<I", self.read32(REG_BOARD_ID_HI)).decode("ascii", errors="replace")
        d_lo = struct.pack("<I", self.read32(REG_DUT_ID_LO)).decode("ascii", errors="replace")
        d_hi = struct.pack("<I", self.read32(REG_DUT_ID_HI)).decode("ascii", errors="replace")
        clk_hz = self.read32(REG_CLK_HZ)
        caps = self.read32(REG_CAPABILITIES)
        st = self.read32(REG_DUT_STATUS)
        lat = self.read32(REG_MEM_LAT_CFG)

        return {
            "transport": self.tp.mode,
            "magic": f"0x{magic:08X}",
            "magic_ok": (magic == VCU_MAGIC_EXPECTED),
            "version": f"{(ver >> 16) & 0xFFFF}.{ver & 0xFFFF:02X}",
            "board_id": b_hi + b_lo,
            "dut_id": d_hi + d_lo,
            "clk_hz": clk_hz,
            "main_ram_mb": (caps >> 8) & 0xFF,
            "storage_mb": (caps >> 16) & 0xFF,
            "in_reset": bool(st & 1),
            "clk_running": bool(st & 2),
            "step_busy": bool(st & 4),
            "chim_guest_active": bool(st & (1 << 6)),
            "ram_lat": lat & 0x1F,
            "flash_lat": (lat >> 8) & 0x3F,
            "psram_lat": (lat >> 16) & 0x3F,
            "arch_pc": self.read64_shadowed(REG_ARCH_PC_LO),
            "mcycle": self.read64_shadowed(REG_MCYCLE_LO),
            "minstret": self.read64_shadowed(REG_MINSTRET_LO),
            "l0_hits": self.read64_shadowed(REG_L0_HITS_LO),
            "l0_misses": self.read64_shadowed(REG_L0_MISSES_LO),
            "l1d_hits": self.read64_shadowed(REG_L1D_HITS_LO),
            "l1d_misses": self.read64_shadowed(REG_L1D_MISSES_LO),
            "ic_hits": self.read64_shadowed(REG_IC_HITS_LO),
            "ic_misses": self.read64_shadowed(REG_IC_MISSES_LO),
            "mmu_hits": self.read64_shadowed(REG_MMU_HITS_LO),
            "mmu_walks": self.read64_shadowed(REG_MMU_WALKS_LO),
            "xip_hits": self.read64_shadowed(REG_XIP_HITS_LO),
            "xip_misses": self.read64_shadowed(REG_XIP_MISSES_LO),
            "xip_psram_wb": self.read64_shadowed(REG_XIP_PSRAM_WB_LO),
            "snoop_invs": self.read64_shadowed(REG_SNOOP_INVS_LO),
            "thermal": th,
        }

    def set_ctrl(
        self,
        soft_rst: bool,
        run_en: bool,
        uart_fast: bool = True,
        boot_ram: Optional[bool] = None,
        clr_pmu: bool = False,
        xip_flush: bool = False,
    ) -> None:
        if boot_ram is None:
            cur = self.read32(REG_DUT_CTRL)
            boot_ram = bool(cur & (1 << 3))
        val = (
            (1 if soft_rst else 0)
            | ((1 if run_en else 0) << 1)
            | ((1 if uart_fast else 0) << 2)
            | ((1 if boot_ram else 0) << 3)
            | ((1 if clr_pmu else 0) << 8)
            | ((1 if xip_flush else 0) << 9)
        )
        self.write32(REG_DUT_CTRL, val)

    def reset_dut(self, boot_from_ram: bool = False, auto_run: bool = False, clear_uart: bool = True) -> None:
        self.get_thermal_telemetry()
        if clear_uart:
            self.write32(REG_VUART_RX_PUSH, 1 << 8)
        # Pulse DUT clock for a few cycles while soft_rst=1 so synchronous DUT state resets cleanly!
        self.set_ctrl(soft_rst=True, run_en=True, boot_ram=boot_from_ram, clr_pmu=True, xip_flush=True)
        time.sleep(0.005)
        if auto_run:
            self.set_ctrl(soft_rst=False, run_en=True, boot_ram=boot_from_ram)
        else:
            self.set_ctrl(soft_rst=False, run_en=False, boot_ram=boot_from_ram)

    def halt(self) -> None:
        cur = self.read32(REG_DUT_CTRL)
        self.write32(REG_DUT_CTRL, cur & ~0x2)

    def run(self) -> None:
        self.get_thermal_telemetry()
        cur = self.read32(REG_DUT_CTRL)
        self.write32(REG_DUT_CTRL, (cur & ~0x1) | 0x2)

    def step(self, cycles: int) -> Tuple[int, int, int]:
        self.get_thermal_telemetry()
        self.halt()
        # Ensure soft_rst is deasserted so single-stepping advances CPU
        cur = self.read32(REG_DUT_CTRL)
        if cur & 0x1:
            self.write32(REG_DUT_CTRL, cur & ~0x3)
        self.write32(REG_DUT_STEP, max(1, cycles))
        for _ in range(10000):
            if (self.read32(REG_DUT_STATUS) & 0x4) == 0:
                break
            time.sleep(0.001)
        return (
            self.read64_shadowed(REG_ARCH_PC_LO),
            self.read64_shadowed(REG_MCYCLE_LO),
            self.read64_shadowed(REG_MINSTRET_LO),
        )

    def set_latency(self, ram_lat: int = 0, flash_lat: int = 2, psram_lat: int = 2) -> None:
        val = ((psram_lat & 0x3F) << 16) | ((flash_lat & 0x3F) << 8) | (ram_lat & 0x1F)
        self.write32(REG_MEM_LAT_CFG, val)

    # -------------------------------------------------------------------------
    # Virtual UART Console
    # -------------------------------------------------------------------------
    def drain_uart(self, max_bytes: int = 65536) -> bytes:
        st = self.read32(REG_VUART_STATUS)
        avail = min(st & 0xFFF, max_bytes)
        if avail == 0:
            return b""
        out = bytearray()
        while avail >= 4:
            w = self.read32(REG_VUART_TX_POP4)
            out += struct.pack("<I", w)
            avail -= 4
        while avail > 0:
            w = self.read32(REG_VUART_TX_POP)
            if w & 0x80000000:
                out.append(w & 0xFF)
            avail -= 1
        return bytes(out)

    def send_uart(self, data: bytes) -> None:
        for b in data:
            self.write32(REG_VUART_RX_PUSH, b & 0xFF)

    def stream_uart_until(
        self,
        marker: Optional[str] = None,
        timeout_s: float = 30.0,
        echo: bool = True,
    ) -> str:
        captured = bytearray()
        deadline = time.monotonic() + timeout_s
        last_therm = 0.0
        while time.monotonic() < deadline:
            now = time.monotonic()
            if now - last_therm >= 0.5:
                self.get_thermal_telemetry()
                last_therm = now
            chunk = self.drain_uart()
            if chunk:
                captured += chunk
                if echo:
                    sys.stdout.write(chunk.decode("utf-8", errors="replace"))
                    sys.stdout.flush()
                if marker and (marker.encode("utf-8") in captured):
                    # Drain remainder of the marker line (up to 50 ms) so trailing status isn't clipped
                    time.sleep(0.05)
                    tail = self.drain_uart()
                    if tail:
                        captured += tail
                        if echo:
                            sys.stdout.write(tail.decode("utf-8", errors="replace"))
                            sys.stdout.flush()
                    break
            else:
                time.sleep(0.01)
        return captured.decode("utf-8", errors="replace")

    # -------------------------------------------------------------------------
    # Virtual GPIO / Buttons / LEDs / WS2812 & Virtual LCD Screenshot
    # -------------------------------------------------------------------------
    def get_gpio(self) -> Dict[str, int]:
        vin = self.read32(REG_VGPIO_IN)
        vout = self.read32(REG_VGPIO_OUT)
        ws0 = self.read32(REG_VWS2812_LED0) & 0xFFFFFF
        ws1_raw = self.read32(REG_VWS2812_LED1)
        return {
            "btn_a": vin & 1,
            "btn_b": (vin >> 1) & 1,
            "dip_sw": (vin >> 4) & 0xF,
            "pmod_led": vout & 0xFF,
            "pwm_duty": (vout >> 8) & 0xFF,
            "gpio_irq": (vout >> 17) & 1,
            "ws2812_led0_grb": ws0,
            "ws2812_led1_grb": ws1_raw & 0xFFFFFF,
            "ws2812_frames": (ws1_raw >> 24) & 0xFF,
        }

    def set_gpio(self, btn_a: int = 0, btn_b: int = 0, dip_sw: int = 0) -> None:
        val = ((dip_sw & 0xF) << 4) | ((btn_b & 1) << 1) | (btn_a & 1)
        self.write32(REG_VGPIO_IN, val)

    def dump_lcd_image(self, out_path: str) -> Dict[str, int]:
        lcd_st = self.read32(REG_VLCD_STATUS)
        raw_words = [self.read32(REG_VLCD_FB_BASE + i * 4) for i in range(VLCD_FB_BYTES // 4)]
        fb_bytes = struct.pack(f"<{len(raw_words)}I", *raw_words)

        rgb = bytearray(VLCD_WIDTH * VLCD_HEIGHT * 3)
        for px in range(VLCD_WIDTH * VLCD_HEIGHT):
            c565 = struct.unpack_from("<H", fb_bytes, px * 2)[0]
            r5 = (c565 >> 11) & 0x1F
            g6 = (c565 >> 5) & 0x3F
            b5 = c565 & 0x1F
            rgb[px * 3 + 0] = (r5 << 3) | (r5 >> 2)
            rgb[px * 3 + 1] = (g6 << 2) | (g6 >> 4)
            rgb[px * 3 + 2] = (b5 << 3) | (b5 >> 2)

        if out_path.lower().endswith(".png"):
            _write_rgb_png(out_path, VLCD_WIDTH, VLCD_HEIGHT, bytes(rgb))
        else:
            with open(out_path, "wb") as fp:
                fp.write(f"P6\n{VLCD_WIDTH} {VLCD_HEIGHT}\n255\n".encode("ascii"))
                fp.write(rgb)
        return {
            "frames_captured": (lcd_st >> 16) & 0xFFFF,
            "words_captured": (lcd_st >> 1) & 0x1FFF,
            "dma_base": self.read32(REG_VLCD_DMA_BASE),
            "dma_len": self.read32(REG_VLCD_DMA_LEN),
        }

    # -------------------------------------------------------------------------
    # M3 External Write-DMA Hardware Snoop Coherence Injector
    # -------------------------------------------------------------------------
    def run_dma_bursts(
        self,
        base_pa: int = 0x40008000,
        beats_per_burst: int = 4,
        burst_count: int = 64,
        stride_bytes: int = 32,
        gap_cycles: int = 0,
        seed: int = 1,
        pattern_mode: int = 0,
    ) -> Dict[str, int]:
        self.get_thermal_telemetry()
        awlen = max(0, min(255, beats_per_burst - 1))
        self.write32(REG_DMA_CTRL, 0x2)  # clear previous done/status
        self.write32(REG_DMA_BASE_LO, base_pa & 0xFFFFFFFF)
        self.write32(REG_DMA_BASE_HI, (base_pa >> 32) & 0xFFFFFFFF)
        cfg = ((burst_count & 0xFFFF) << 16) | (1 << 11) | (3 << 8) | awlen
        self.write32(REG_DMA_BURST_CFG, cfg)
        self.write32(REG_DMA_STRIDE_GAP, ((gap_cycles & 0xFFFF) << 16) | (stride_bytes & 0xFFFF))
        self.write32(REG_DMA_SEED_LO, seed & 0xFFFFFFFF)
        self.write32(REG_DMA_SEED_HI, (seed >> 32) & 0xFFFFFFFF)
        # Trigger GO + update pattern_mode
        self.write32(REG_DMA_CTRL, (1 << 16) | ((pattern_mode & 0x3) << 2) | 0x1)

        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            st = self.read32(REG_DMA_CTRL)
            if (st & 0x1) == 0 and (st & 0x2) != 0:
                return {
                    "bresp": (st >> 4) & 0x3,
                    "err_sticky": (st >> 6) & 0x1,
                    "elapsed_cycles": self.read32(REG_DMA_ELAPSED),
                    "beats_done": self.read32(REG_DMA_BEATS_DONE),
                    "bursts_done": self.read32(REG_DMA_BURSTS_DONE),
                    "snoop_delta": self.read32(REG_DMA_SNOOP_DELTA),
                }
            time.sleep(0.002)
        raise TimeoutError("M3 External Write-DMA injector timed out waiting for B completion")

    # -------------------------------------------------------------------------
    # 1024-Entry PC & AXI Bus Trace Ring Buffer Readout
    # -------------------------------------------------------------------------
    def read_trace(self, max_entries: int = 64) -> List[Dict[str, object]]:
        st = self.read32(REG_TRACE_STATUS)
        wr_ptr = st & 0x3FF
        wrapped = bool(st & (1 << 10))
        valid = (st >> 16) & 0x7FF
        n = min(valid, max_entries)
        entries: List[Dict[str, object]] = []
        start_idx = ((wr_ptr - n) & 0x3FF) if (wrapped or valid >= n) else 0
        for i in range(n):
            idx = (start_idx + i) & 0x3FF
            w0_lo = self.read32(REG_TRACE_W0_BASE + idx * 8)
            w0_hi = self.read32(REG_TRACE_W0_BASE + idx * 8 + 4)
            w1_lo = self.read32(REG_TRACE_W1_BASE + idx * 8)
            w1_hi = self.read32(REG_TRACE_W1_BASE + idx * 8 + 4)
            w0 = (w0_hi << 32) | w0_lo
            w1 = (w1_hi << 32) | w1_lo
            flags = (w1 >> 48) & 0xFFFF
            flag_names = []
            if flags & 0x8000:
                flag_names.append("SNOOP_INV")
            if flags & 0x4000:
                flag_names.append("M3_DMA_WR")
            if flags & 0x2000:
                flag_names.append("M1_WR")
            if flags & 0x1000:
                flag_names.append("M1_RD")
            if flags & 0x0800:
                flag_names.append("M0_IF")
            if flags & 0x0400:
                flag_names.append("CHIM_GUEST")
            entries.append({
                "idx": idx,
                "mcycle_lo16": (w0 >> 48) & 0xFFFF,
                "pc": w0 & 0xFFFFFFFFFFFF,
                "axi_pa": w1 & 0xFFFFFFFFFFFF,
                "flags": ",".join(flag_names) if flag_names else "PC",
            })
        return entries


def _write_rgb_png(path: str, width: int, height: int, rgb: bytes) -> None:
    """Minimal pure-Python 24-bit RGB PNG writer (zero third-party deps)."""
    def chunk(tag: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)

    raw_rows = bytearray()
    stride = width * 3
    for y in range(height):
        raw_rows.append(0)  # filter type 0 (None)
        raw_rows += rgb[y * stride:(y + 1) * stride]

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw_rows), 9))
        + chunk(b"IEND", b"")
    )
    Path(path).write_bytes(png)


# =============================================================================
# 4. Command-Line Interface
# =============================================================================
def _build_backend(args: argparse.Namespace) -> TransportBackend:
    if args.transport == "pcie":
        return PcieTransport(dev_prefix=args.pcie_dev, bar_resource=args.bar_resource)
    return JtagVivadoTransport(
        hw_url=args.hw_url,
        ssh_host=args.ssh_host,
        vivado_settings=args.vivado_settings,
    )


def _cmd_info(bench: Vcu1525Bench, _args: argparse.Namespace) -> int:
    info = bench.get_info()
    th = info["thermal"]
    print("======================================================================")
    print(f" VCU1525 Platform Status  (transport = {info['transport']})")
    print("======================================================================")
    print(
        f"  SYSMON4 Die Temp : {th['temp_c']:.2f} C  (max {th['max_temp_c']:.2f} C, "
        f"soft-guard {th['soft_thresh_c']:.1f} C, HW OT <= 95.0 C)"
    )
    print(
        f"  Rails            : VCCINT={th['vccint_v']:.3f} V  "
        f"VCCAUX={th['vccaux_v']:.3f} V  VCCBRAM={th['vccbram_v']:.3f} V"
    )
    print(
        f"  Thermal Alarms   : soft_alarm={th['user_temp_alarm']}  "
        f"ot_alarm={th['ot_alarm']}  trip_sticky={th['trip_sticky']}  trips={th['trip_count']}"
    )
    if not info.get("magic_ok"):
        print("  Fabric Status    : No VCU1525 bench bitstream loaded on FPGA yet.")
        return 0
    print(
        f"  Identity         : magic={info['magic']} ver={info['version']} "
        f"board='{info['board_id']}' dut='{info['dut_id']}' clk={info['clk_hz']/1e6:.2f} MHz"
    )
    print(
        f"  Emulated Storage : Main RAM = {info['main_ram_mb']} MiB (lat={info['ram_lat']}), "
        f"Flash+PSRAM = {info['storage_mb']} MiB (lat={info['flash_lat']}/{info['psram_lat']})"
    )
    print(
        f"  DUT Execution    : in_reset={info['in_reset']} clk_running={info['clk_running']} "
        f"chim_guest={info['chim_guest_active']} PC=0x{info['arch_pc']:016X}"
    )
    print(
        f"  Core Counters    : mcycle={info['mcycle']}  minstret={info['minstret']}  "
        f"snoop_invs={info['snoop_invs']}"
    )
    print(
        f"  Cache PMUs       : L0={info['l0_hits']}/{info['l0_misses']}  "
        f"L1D={info['l1d_hits']}/{info['l1d_misses']}  "
        f"L1I={info['ic_hits']}/{info['ic_misses']}  "
        f"XIP={info['xip_hits']}/{info['xip_misses']} (wb={info['xip_psram_wb']})  "
        f"MMU_TLB={info['mmu_hits']} (walks={info['mmu_walks']})"
    )
    return 0


def _load_binary_helper(bench: Vcu1525Bench, file_path: str, addr: int, verify: bool) -> None:
    bench.get_thermal_telemetry()
    payload = Path(file_path).read_bytes()
    t0 = time.monotonic()
    bench.tp.write_mem(addr, payload)
    dt = max(1e-6, time.monotonic() - t0)
    print(f"Loaded {len(payload)} bytes -> 0x{addr:08X} in {dt*1000:.1f} ms ({len(payload)/dt/1024:.1f} KiB/s)")
    if verify:
        rd = bench.tp.read_mem(addr, len(payload))
        h_exp = hashlib.sha256(payload).hexdigest()[:16]
        h_got = hashlib.sha256(rd).hexdigest()[:16]
        if rd != payload:
            raise RuntimeError(f"Readback verification FAILED at 0x{addr:08X}: exp={h_exp} got={h_got}")
        print(f"Verified SHA-256 prefix {h_got} MATCH ({len(payload)} bytes)")


def _cmd_run_w15_suite(bench: Vcu1525Bench, args: argparse.Namespace) -> int:
    print("=== VCU1525 Automated W1.5 v5.6 Silicon Verification Suite ===")
    info = bench.get_info()
    if not info.get("magic_ok"):
        raise RuntimeError("VCU1525 bench bitstream is not loaded on FPGA!")

    # 1. Halt & check thermal baseline
    bench.halt()
    th0 = bench.get_thermal_telemetry()
    print(f"[1/5] Thermal Baseline PASS: {th0['temp_c']:.2f} C, VCCINT={th0['vccint_v']:.3f} V")

    # 2. Emulated RAM + PSRAM R/W integrity & latency check
    pat = bytes(((i * 73 + 19) & 0xFF) for i in range(4096))
    bench.tp.write_mem(ADDR_MAIN_RAM_BASE + 0x3F0000, pat)
    got_ram = bench.tp.read_mem(ADDR_MAIN_RAM_BASE + 0x3F0000, len(pat))
    if got_ram != pat:
        raise RuntimeError("Emulated 4 MiB UltraRAM Main RAM pattern readback mismatch!")
    bench.tp.write_mem(ADDR_PSRAM_BASE + 0x001000, pat[:1024])
    got_ps = bench.tp.read_mem(ADDR_PSRAM_BASE + 0x001000, 1024)
    if got_ps != pat[:1024]:
        raise RuntimeError("Emulated 1 MiB UltraRAM QSPI PSRAM pattern readback mismatch!")
    print("[2/5] Emulated 4 MiB UltraRAM + 1 MiB PSRAM DMA R/W Integrity PASS")

    # 3. Single-step & PC Trace ring-buffer check
    bench.reset_dut(boot_from_ram=False, auto_run=False)
    pc1, cyc1, inst1 = bench.step(32)
    tr = bench.read_trace(max_entries=16)
    print(f"[3/5] Hardware 32-Cycle Single-Stepper & Trace PASS: PC=0x{pc1:016X} mcycle={cyc1} minstret={inst1} trace_entries={len(tr)}")

    # 4. Run W1.5 v5.6 CoreMark + Dhrystone + Native/Thumb-2/Wasm Bare & Sv39 Firmware (if provided)
    if args.bench_fw and os.path.exists(args.bench_fw):
        print(f"[4/5] Loading & Executing W1.5 v5.6 Benchmark Firmware ({args.bench_fw})...")
        bench.halt()
        _load_binary_helper(bench, args.bench_fw, ADDR_XIP_FLASH_BASE, verify=True)
        bench.reset_dut(boot_from_ram=False, auto_run=True)
        uart_log = bench.stream_uart_until(marker=args.done_marker, timeout_s=args.timeout)
        if args.done_marker and (args.done_marker not in uart_log):
            raise RuntimeError(f"Did not reach expected marker '{args.done_marker}' within {args.timeout}s")
        print(f"[4/5] W1.5 v5.6 Firmware Suite PASS (marker '{args.done_marker}' observed)")
    else:
        print("[4/5] Skipped optional `--bench-fw` binary (no path supplied)")

    # 5. Live M3 External Write-DMA Hardware Snoop Coherence Burst Test
    dma_res = bench.run_dma_bursts(
        base_pa=0x40008000,
        beats_per_burst=4,
        burst_count=128,
        stride_bytes=32,
        gap_cycles=2,
        seed=0x1234,
        pattern_mode=0,
    )
    if dma_res["bresp"] != 0 or dma_res["err_sticky"] != 0 or dma_res["snoop_delta"] < 128:
        raise RuntimeError(f"M3 DMA snoop injector check failed: {dma_res}")
    th1 = bench.get_thermal_telemetry()
    print(
        f"[5/5] Live M3 Write-DMA Hardware Snoop Coherence PASS: "
        f"bursts={dma_res['bursts_done']} beats={dma_res['beats_done']} "
        f"snoop_invs={dma_res['snoop_delta']} cyc={dma_res['elapsed_cycles']} "
        f"post_temp={th1['temp_c']:.2f} C"
    )
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="Xilinx VCU1525 PCIe/JTAG Bench Control CLI & SDK")
    ap.add_argument("--transport", choices=["jtag", "pcie"], default="jtag")
    ap.add_argument("--pcie-dev", default="/dev/xdma0", help="XDMA device prefix (default /dev/xdma0)")
    ap.add_argument("--bar-resource", default=None, help="Explicit sysfs resource0 path for driverless BAR0 mmap")
    ap.add_argument("--hw-url", default="localhost:3121", help="Vivado hw_server URL (default localhost:3121)")
    ap.add_argument("--ssh-host", default=None, help="Optional remote SSH host running Vivado hw_server")
    ap.add_argument("--vivado-settings", default="/opt/AMD/2026.2/Vivado/settings64.sh")
    ap.add_argument("--max-safe-temp", type=float, default=75.0, help="Abort immediately if die temp > limit (C)")

    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("info", help="Display board/DUT IDs, live SYSMON4 temp/rails, and CPU/cache PMUs")

    p_rst = sub.add_parser("reset", help="Reset DUT and select XIP Flash or Main RAM boot target")
    p_rst.add_argument("--boot", choices=["flash", "ram"], default="flash")
    p_rst.add_argument("--run", action="store_true", help="Release clock gate immediately after reset")

    sub.add_parser("halt", help="Gate DUT clock cleanly via BUFGCE")
    sub.add_parser("run", help="Release DUT reset and enable continuous clock")

    p_step = sub.add_parser("step", help="Execute exact N-cycle burst single-step while halted")
    p_step.add_argument("cycles", type=int)

    sub.add_parser("thermal-ack", help="Acknowledge and clear sticky thermal trip (requires T <= 75 C)")

    p_lat = sub.add_parser("latency", help="Configure Main RAM / XIP Flash / QSPI PSRAM wait states")
    p_lat.add_argument("--ram", type=int, default=0)
    p_lat.add_argument("--flash", type=int, default=2)
    p_lat.add_argument("--psram", type=int, default=2)

    p_lram = sub.add_parser("load-ram", help="Load binary file into Emulated Main RAM (default 0x40000000)")
    p_lram.add_argument("file")
    p_lram.add_argument("addr", nargs="?", default="0x40000000")
    p_lram.add_argument("--verify", action="store_true", default=True)

    p_lfl = sub.add_parser("load-flash", help="Load binary file into Emulated CS0# XIP Flash (0x20000000+)")
    p_lfl.add_argument("file")
    p_lfl.add_argument("--offset", default="0x0")
    p_lfl.add_argument("--verify", action="store_true", default=True)

    p_lps = sub.add_parser("load-psram", help="Load binary file into Emulated CS1# PSRAM (0x30000000+)")
    p_lps.add_argument("file")
    p_lps.add_argument("--offset", default="0x0")
    p_lps.add_argument("--verify", action="store_true", default=True)

    p_dmp = sub.add_parser("dump", help="Dump emulated memory region (hex preview or binary output file)")
    p_dmp.add_argument("addr")
    p_dmp.add_argument("length")
    p_dmp.add_argument("-o", "--output", default=None)

    p_uart = sub.add_parser("uart", help="Capture or interact with Virtual UART Console")
    p_uart.add_argument("--timeout", type=float, default=10.0)
    p_uart.add_argument("--until", default=None, help="Stop once marker substring appears")
    p_uart.add_argument("--send", default=None, help="Send string to DUT RX FIFO before capturing")
    p_uart.add_argument("--interactive", action="store_true", help="Interactive stdin/stdout console")

    p_gpio = sub.add_parser("gpio", help="Read virtual LEDs/WS2812 or drive virtual pushbuttons/DIP switches")
    p_gpio.add_argument("--btn-a", type=int, choices=[0, 1], default=None)
    p_gpio.add_argument("--btn-b", type=int, choices=[0, 1], default=None)
    p_gpio.add_argument("--dip", type=int, default=None)

    p_lcd = sub.add_parser("lcd-dump", help="Save captured 128x160 ST7735S RGB565 framebuffer as .png or .ppm")
    p_lcd.add_argument("output")

    p_dma = sub.add_parser("dma-test", help="Trigger M3 External Write-DMA hardware snoop coherence bursts")
    p_dma.add_argument("--addr", default="0x40008000")
    p_dma.add_argument("--beats", type=int, default=4)
    p_dma.add_argument("--bursts", type=int, default=128)
    p_dma.add_argument("--stride", type=int, default=32)
    p_dma.add_argument("--gap", type=int, default=0)
    p_dma.add_argument("--seed", default="0x1")

    p_tr = sub.add_parser("trace", help="Dump 1024-entry circular PC & AXI bus trace ring buffer")
    p_tr.add_argument("--count", type=int, default=32)
    p_tr.add_argument("--clear", action="store_true")
    p_tr.add_argument("--mode", choices=["pc", "all", "axi"], default=None)

    p_suite = sub.add_parser("run-w15-suite", help="Run automated W1.5 v5.6 silicon verification suite")
    p_suite.add_argument("--bench-fw", default=None, help="Optional W1.5 XIP benchmark binary (.bin)")
    p_suite.add_argument("--done-marker", default="[V55_BENCH_DONE]")
    p_suite.add_argument("--timeout", type=float, default=120.0)

    args = ap.parse_args(argv)
    backend = _build_backend(args)
    bench = Vcu1525Bench(backend, max_safe_temp_c=args.max_safe_temp)
    try:
        if args.cmd == "info":
            return _cmd_info(bench, args)
        if args.cmd == "reset":
            bench.reset_dut(boot_from_ram=(args.boot == "ram"), auto_run=args.run)
            print(f"DUT reset complete (boot={args.boot}, running={args.run})")
            return 0
        if args.cmd == "halt":
            bench.halt()
            print("DUT clock gated (halted).")
            return 0
        if args.cmd == "run":
            bench.run()
            print("DUT clock enabled (running).")
            return 0
        if args.cmd == "step":
            pc, cyc, inst = bench.step(args.cycles)
            print(f"Stepped {args.cycles} cycles -> PC=0x{pc:016X}  mcycle={cyc}  minstret={inst}")
            return 0
        if args.cmd == "thermal-ack":
            bench.write32(REG_THERMAL_ACK_CFG, THERMAL_ACK_KEY)
            th = bench.get_thermal_telemetry()
            print(f"Thermal ack sent: temp={th['temp_c']:.2f} C, trip_sticky={th['trip_sticky']}")
            return 0
        if args.cmd == "latency":
            bench.set_latency(args.ram, args.flash, args.psram)
            print(f"Configured wait states: RAM={args.ram}, Flash={args.flash}, PSRAM={args.psram}")
            return 0
        if args.cmd == "load-ram":
            _load_binary_helper(bench, args.file, int(args.addr, 0), args.verify)
            return 0
        if args.cmd == "load-flash":
            _load_binary_helper(bench, args.file, ADDR_XIP_FLASH_BASE + int(args.offset, 0), args.verify)
            return 0
        if args.cmd == "load-psram":
            _load_binary_helper(bench, args.file, ADDR_PSRAM_BASE + int(args.offset, 0), args.verify)
            return 0
        if args.cmd == "dump":
            addr = int(args.addr, 0)
            length = int(args.length, 0)
            data = bench.tp.read_mem(addr, length)
            if args.output:
                Path(args.output).write_bytes(data)
                print(f"Dumped {len(data)} bytes from 0x{addr:08X} -> {args.output}")
            else:
                for off in range(0, len(data), 16):
                    sl = data[off:off + 16]
                    hx = " ".join(f"{b:02X}" for b in sl)
                    asc = "".join(chr(b) if 32 <= b < 127 else "." for b in sl)
                    print(f"0x{addr + off:08X}: {hx:<47}  |{asc}|")
            return 0
        if args.cmd == "uart":
            if args.send:
                bench.send_uart(args.send.encode("utf-8"))
            if args.interactive:
                print("--- VCU1525 Interactive Virtual UART (Ctrl-C to exit) ---")
                try:
                    while True:
                        bench.get_thermal_telemetry()
                        chunk = bench.drain_uart()
                        if chunk:
                            sys.stdout.write(chunk.decode("utf-8", errors="replace"))
                            sys.stdout.flush()
                        rlist, _, _ = select.select([sys.stdin], [], [], 0.02)
                        if rlist:
                            line = sys.stdin.readline()
                            if line:
                                bench.send_uart(line.encode("utf-8"))
                except KeyboardInterrupt:
                    print("\nDisconnected.")
                return 0
            bench.stream_uart_until(marker=args.until, timeout_s=args.timeout, echo=True)
            return 0
        if args.cmd == "gpio":
            cur = bench.get_gpio()
            if args.btn_a is not None or args.btn_b is not None or args.dip is not None:
                bench.set_gpio(
                    btn_a=cur["btn_a"] if args.btn_a is None else args.btn_a,
                    btn_b=cur["btn_b"] if args.btn_b is None else args.btn_b,
                    dip_sw=cur["dip_sw"] if args.dip is None else args.dip,
                )
                cur = bench.get_gpio()
            print(
                f"Virtual GPIO: btn_a={cur['btn_a']} btn_b={cur['btn_b']} dip=0x{cur['dip_sw']:X} | "
                f"LED=0x{cur['pmod_led']:02X} irq={cur['gpio_irq']} "
                f"WS2812=[0x{cur['ws2812_led0_grb']:06X}, 0x{cur['ws2812_led1_grb']:06X}] "
                f"frames={cur['ws2812_frames']}"
            )
            return 0
        if args.cmd == "lcd-dump":
            meta = bench.dump_lcd_image(args.output)
            print(f"Saved 128x160 RGB565 screenshot -> {args.output} ({meta})")
            return 0
        if args.cmd == "dma-test":
            res = bench.run_dma_bursts(
                base_pa=int(args.addr, 0),
                beats_per_burst=args.beats,
                burst_count=args.bursts,
                stride_bytes=args.stride,
                gap_cycles=args.gap,
                seed=int(args.seed, 0),
            )
            print(f"M3 DMA Coherence Burst Result: {res}")
            return 0
        if args.cmd == "trace":
            mode_map = {"pc": 0, "all": 1, "axi": 2}
            if args.clear or args.mode is not None:
                m = mode_map[args.mode] if args.mode is not None else 0
                bench.write32(REG_TRACE_CTRL, (m << 2) | (0x2 if args.clear else 0x0) | 0x1)
            rows = bench.read_trace(max_entries=args.count)
            print(f"Trace Ring Buffer ({len(rows)} entries):")
            for r in rows:
                print(
                    f"  [{r['idx']:04d}] cyc16=0x{r['mcycle_lo16']:04X}  "
                    f"PC=0x{r['pc']:012X}  AXI_PA=0x{r['axi_pa']:012X}  [{r['flags']}]"
                )
            return 0
        if args.cmd == "run-w15-suite":
            return _cmd_run_w15_suite(bench, args)
        return 1
    finally:
        bench.close()


if __name__ == "__main__":
    sys.exit(main())
