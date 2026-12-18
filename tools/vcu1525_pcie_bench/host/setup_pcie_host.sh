#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# setup_pcie_host.sh -- One-Time Root Helper Script for Fedora / Linux Host
# PCIe Gen3 x4 Enumeration & Xilinx XDMA Kernel Driver Loading on VCU1525.
#
# Run once on the FPGA host (`fedora-ms-02-ultra`) with sudo AFTER programming
# the VCU1525 PCIe Gen3 x4 bitstream over JTAG:
#   sudo bash tools/vcu1525_pcie_bench/host/setup_pcie_host.sh
# ==============================================================================
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Please run this one-time PCIe host setup script with sudo:"
  echo "  sudo bash $0"
  exit 1
fi

WORK_DIR="${XDMA_BUILD_DIR:-/tmp/xilinx_dma_ip_drivers}"
KVER="$(uname -r)"
KDIR="/lib/modules/${KVER}/build"

echo "=== [1/4] Rescanning Linux PCIe Bus for Xilinx VCU1525 XDMA (10ee:9034) ==="
# If an old Xilinx endpoint exists in a stale link state, remove and rescan cleanly
for dev in /sys/bus/pci/devices/*; do
  [[ -f "${dev}/vendor" ]] || continue
  ven="$(cat "${dev}/vendor")"
  did="$(cat "${dev}/device")"
  if [[ "${ven}" == "0x10ee" ]]; then
    bdf="$(basename "${dev}")"
    echo "  Found existing Xilinx PCIe endpoint ${bdf} (${ven}:${did}); refreshing..."
    echo 1 > "${dev}/remove" || true
  fi
done
sleep 0.5
echo 1 > /sys/bus/pci/rescan
sleep 1.0

XIL_BDF="$(lspci -d 10ee: | head -n 1 | awk '{print $1}' || true)"
if [[ -z "${XIL_BDF}" ]]; then
  echo "WARNING: No Xilinx PCIe endpoint (10ee:*) detected after warm PCIe rescan."
  echo "         Note: Many x86 motherboards disable empty PCIe root ports during BIOS POST"
  echo "         if the FPGA had no PCIe bitstream loaded at power-on. Perform a warm host"
  echo "         reboot (keeping 12V ATX power on so the VCU1525 retains its JTAG SRAM"
  echo "         bitstream!) and re-run this script."
  exit 2
fi

echo "  Detected Xilinx PCIe endpoint:"
lspci -vv -s "${XIL_BDF}" | grep -E "10ee|LnkCap|LnkSta|Region" || true

# Enable PCI bus-mastering & memory space for raw BAR0 fallback as well
setpci -s "${XIL_BDF}" COMMAND=0x0006 || true

echo "=== [2/4] Building Xilinx Open-Source XDMA Kernel Driver for ${KVER} ==="
if [[ ! -d "${KDIR}" ]]; then
  echo "ERROR: Kernel headers missing at ${KDIR}. Install kernel-devel-${KVER}."
  exit 3
fi

if [[ ! -d "${WORK_DIR}/XDMA/linux-kernel/xdma" ]]; then
  rm -rf "${WORK_DIR}"
  git clone --depth 1 https://github.com/Xilinx/dma_ip_drivers.git "${WORK_DIR}"
fi

make -C "${WORK_DIR}/XDMA/linux-kernel/xdma" clean
make -C "${WORK_DIR}/XDMA/linux-kernel/xdma" -j"$(nproc)"

echo "=== [3/4] Loading xdma.ko with Non-Root Lab Device Permissions ==="
if lsmod | grep -q '^xdma '; then
  rmmod xdma || true
fi
insmod "${WORK_DIR}/XDMA/linux-kernel/xdma/xdma.ko" poll_mode=1
sleep 0.5

chmod 0666 /dev/xdma0_* 2>/dev/null || true
chmod 0666 "/sys/bus/pci/devices/0000:${XIL_BDF}/resource0" 2>/dev/null || true

echo "=== [4/4] Verifying /dev/xdma0_* Device Nodes ==="
ls -la /dev/xdma0_*
echo "SUCCESS: VCU1525 PCIe Gen3 x4 XDMA is ready! Test without sudo:"
echo "  python3 tools/vcu1525_pcie_bench/host/vcu1525_ctl.py --transport pcie info"
