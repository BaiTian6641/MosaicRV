#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# sw/chimera_stack/u200_ddr4_bringup/run_u200_bringup.sh
# Non-Sudo Alveo U200 (`xcu200-fsgd2104-2-e`) + 8 GiB Lexar DDR4 Bring-Up Driver
#
# Integrates with remote Vivado 2026.2 server `baitian6641@192.168.8.235` and
# pre-staged Alpine Linux + QEMU kit `/home/baitian6641/vcu1525_alpine_kit/`.
#
# Safety & Governance Rules:
#   - NEVER invokes `sudo` automatically! Generates an explicit one-time root
#     script (`--emit-root-pcie-script`) for PCIe bus rescan & `xdma.ko` load.
#   - Enforces `MAX_SAFE_TEMP_C=75.0` watchdog on all JTAG operations.
#   - Strictly targets `xcu200-fsgd2104-2-e` (unlocked by ALVEO license),
#     PCIe Gen3 x4, and Lexar 8 GiB DDR4-3200 Non-ECC 1Rx8 UDIMM (<= 2400 MT/s).
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

REMOTE_HOST="${U200_REMOTE_HOST:-baitian6641@192.168.8.235}"
REMOTE_WORKSPACE="${U200_REMOTE_WORKSPACE:-/home/baitian6641/mosaicrv_u200_v31}"
REMOTE_ALPINE_KIT="${U200_REMOTE_ALPINE_KIT:-/home/baitian6641/vcu1525_alpine_kit}"
VIVADO_SETTINGS="${U200_VIVADO_SETTINGS:-/opt/AMD/2026.2/Vivado/settings64.sh}"

FPGA_PART="${FPGA_PART:-xcu200-fsgd2104-2-e}"
DDR4_CHANNEL="${DDR4_CHANNEL:-C0}"
DDR4_SPEED_MT="${DDR4_SPEED_MT:-2400}"
MAX_SAFE_TEMP_C="${MAX_SAFE_TEMP_C:-75.0}"
JOBS="${JOBS:-12}"

usage() {
    cat <<'EOF'
Usage: run_u200_bringup.sh <COMMAND> [OPTIONS]

Commands:
  --check-host             Verify SSH, Vivado 2026.2, FT4232H JTAG, PCIe, and Alpine kit (no sudo)
  --sync                   Rsync W4 v3.1 software stack & bring-up kit to remote server
  --build                  Run remote Vivado 2026.2 batch synthesis/PnR/bitstream (non-sudo)
  --probe-ddr4             Run remote JTAG SYSMONE4 <=75C check + DDR4 C0/C1 calibration probe
  --stage-alpine-dtb       Compile & sync w4_v31_u200_ddr4_8g.dtb into remote Alpine kit dir
  --emit-root-pcie-script  Write explicit one-time root helper script for PCIe rescan + xdma.ko
  -h, --help               Show this help

Environment overrides:
  U200_REMOTE_HOST         default: baitian6641@192.168.8.235
  DDR4_CHANNEL             C0 (default) or C1
  DDR4_SPEED_MT            2400 (default) or 2133 (strictly <= 2400 MT/s)
  MAX_SAFE_TEMP_C          default: 75.0
  JOBS                     default: 12
EOF
}

if [ $# -lt 1 ]; then
    usage >&2
    exit 2
fi

CMD="$1"
shift

case "$CMD" in
    -h|--help)
        usage
        exit 0
        ;;
    --check-host)
        echo "=== Checking Alveo U200 Host (${REMOTE_HOST}, non-sudo) ==="
        ssh -o BatchMode=yes -o ConnectTimeout=8 "${REMOTE_HOST}" bash -s <<EOF
set -euo pipefail
hostname
uname -a
source "${VIVADO_SETTINGS}"
vivado -version | head -n 2
echo "--- USB JTAG (FT4232H 0403:6011) ---"
lsusb | grep -i 0403 || true
echo "--- PCIe Xilinx Devices (10ee) ---"
lspci | grep -i -E "xilinx|10ee" || true
echo "--- Pre-staged Alpine Linux + QEMU Kit ---"
ls -lh "${REMOTE_ALPINE_KIT}" || true
EOF
        ;;
    --sync)
        echo "=== Syncing W4 v3.1 Bring-Up Kit & Manifest Dependencies to ${REMOTE_HOST}:${REMOTE_WORKSPACE} ==="
        ssh -o BatchMode=yes "${REMOTE_HOST}" "mkdir -p '${REMOTE_WORKSPACE}/sw/chimera_stack' '${REMOTE_WORKSPACE}/products/w4_chimera_mpu/scripts' '${REMOTE_WORKSPACE}/products/w4_chimera_mpu/sku' '${REMOTE_WORKSPACE}/products/w4_chimera_mpu/config' '${REMOTE_WORKSPACE}/tools' '${REMOTE_WORKSPACE}/config'"
        rsync -az --delete \
            --exclude 'build/' \
            --exclude '.git/' \
            --exclude '__pycache__/' \
            "${REPO_ROOT}/sw/chimera_stack/" \
            "${REMOTE_HOST}:${REMOTE_WORKSPACE}/sw/chimera_stack/"
        rsync -az \
            "${REPO_ROOT}/products/w4_chimera_mpu/scripts/gen_product_manifest.py" \
            "${REMOTE_HOST}:${REMOTE_WORKSPACE}/products/w4_chimera_mpu/scripts/"
        rsync -az \
            "${REPO_ROOT}/products/w4_chimera_mpu/sku/" \
            "${REMOTE_HOST}:${REMOTE_WORKSPACE}/products/w4_chimera_mpu/sku/"
        rsync -az \
            "${REPO_ROOT}/products/w4_chimera_mpu/config/" \
            "${REMOTE_HOST}:${REMOTE_WORKSPACE}/products/w4_chimera_mpu/config/"
        rsync -az \
            "${REPO_ROOT}/tools/gen_manifest.py" \
            "${REMOTE_HOST}:${REMOTE_WORKSPACE}/tools/"
        rsync -az --delete \
            "${REPO_ROOT}/config/" \
            "${REMOTE_HOST}:${REMOTE_WORKSPACE}/config/"
        echo "Sync complete."
        ;;
    --build)
        if [ "${DDR4_SPEED_MT}" -gt 2400 ]; then
            echo "ERROR: DDR4_SPEED_MT=${DDR4_SPEED_MT} exceeds safe 2400 MT/s limit!" >&2
            exit 2
        fi
        echo "=== Launching Remote Vivado 2026.2 Build (${FPGA_PART}, DDR4=${DDR4_CHANNEL}@${DDR4_SPEED_MT}MT/s) ==="
        ssh -o BatchMode=yes "${REMOTE_HOST}" bash -s <<EOF
set -euo pipefail
source "${VIVADO_SETTINGS}"
export REPO_ROOT="${REMOTE_WORKSPACE}"
export BUILD_DIR="${REMOTE_WORKSPACE}/build/u200_${DDR4_CHANNEL}_${DDR4_SPEED_MT}"
export FPGA_PART="${FPGA_PART}"
export DDR4_CHANNEL="${DDR4_CHANNEL}"
export DDR4_SPEED_MT="${DDR4_SPEED_MT}"
export JOBS="${JOBS}"
vivado -mode batch -nojournal -nolog \
    -source "${REMOTE_WORKSPACE}/sw/chimera_stack/u200_ddr4_bringup/build_u200_w4_v31_ddr4.tcl"
EOF
        ;;
    --probe-ddr4)
        echo "=== Running Remote JTAG SYSMONE4 (<=${MAX_SAFE_TEMP_C} C) + DDR4 Calibration Probe ==="
        ssh -o BatchMode=yes "${REMOTE_HOST}" bash -s <<EOF
set -euo pipefail
source "${VIVADO_SETTINGS}"
export MAX_SAFE_TEMP_C="${MAX_SAFE_TEMP_C}"
export BITSTREAM_C0="${REMOTE_WORKSPACE}/build/u200_C0_${DDR4_SPEED_MT}/u200_w4_v31_ddr4_C0_${DDR4_SPEED_MT}.bit"
export PROBES_C0="${REMOTE_WORKSPACE}/build/u200_C0_${DDR4_SPEED_MT}/u200_w4_v31_ddr4_C0_${DDR4_SPEED_MT}.ltx"
export BITSTREAM_C1="${REMOTE_WORKSPACE}/build/u200_C1_${DDR4_SPEED_MT}/u200_w4_v31_ddr4_C1_${DDR4_SPEED_MT}.bit"
export PROBES_C1="${REMOTE_WORKSPACE}/build/u200_C1_${DDR4_SPEED_MT}/u200_w4_v31_ddr4_C1_${DDR4_SPEED_MT}.ltx"
vivado -mode batch -nojournal -nolog \
    -source "${REMOTE_WORKSPACE}/sw/chimera_stack/u200_ddr4_bringup/probe_ddr4_channel_cal.tcl"
EOF
        ;;
    --stage-alpine-dtb)
        DTS_SRC="${REPO_ROOT}/sw/chimera_stack/chimera_vm/w4_v31_u200_ddr4_8g.dts"
        DTB_TMP="/tmp/w4_v31_u200_ddr4_8g.dtb"
        if ! command -v dtc >/dev/null 2>&1; then
            echo "ERROR: dtc not found locally." >&2
            exit 1
        fi
        dtc -I dts -O dtb -o "${DTB_TMP}" "${DTS_SRC}"
        scp "${DTS_SRC}" "${DTB_TMP}" "${REMOTE_HOST}:${REMOTE_ALPINE_KIT}/"
        rm -f "${DTB_TMP}"
        echo "Staged w4_v31_u200_ddr4_8g.dts/.dtb to ${REMOTE_HOST}:${REMOTE_ALPINE_KIT}/"
        ;;
    --emit-root-pcie-script)
        OUT_SCRIPT="${1:-${SCRIPT_DIR}/one_time_root_pcie_rescan.sh}"
        cat > "${OUT_SCRIPT}" <<'EOS'
#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Explicit ONE-TIME root helper script for Alveo U200 PCIe Gen3 x4 rescan &
# Xilinx XDMA kernel driver bring-up on `fedora-ms-02-ultra` (192.168.8.235).
# Run manually by operator:  sudo bash one_time_root_pcie_rescan.sh
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run this one-time host setup script manually with root privileges." >&2
    exit 1
fi

echo "=== [1/4] Removing stale Xilinx 10ee:9034 PCIe functions (if any) ==="
for dev in /sys/bus/pci/devices/*; do
    if [ -f "${dev}/vendor" ] && [ "$(cat "${dev}/vendor")" = "0x10ee" ]; then
        echo "Removing ${dev}..."
        echo 1 > "${dev}/remove" || true
    fi
done

echo "=== [2/4] Triggering PCIe Bus Rescan ==="
echo 1 > /sys/bus/pci/rescan
sleep 1
lspci -vv -d 10ee:9034 | head -n 30 || echo "WARN: 10ee:9034 not yet visible; verify bitstream programmed."

echo "=== [3/4] Loading Xilinx xdma.ko (if installed) ==="
if modinfo xdma >/dev/null 2>&1; then
    modprobe -r xdma || true
    modprobe xdma
    ls -l /dev/xdma0_* || true
else
    echo "INFO: xdma kernel module not installed; userspace BAR0 mmap remains available."
fi

echo "=== [4/4] Setting non-root user permissions for baitian6641 ==="
for devnode in /dev/xdma0_*; do
    if [ -e "${devnode}" ]; then
        chgrp baitian6641 "${devnode}" || true
        chmod 0660 "${devnode}" || true
    fi
done
echo "PCIe Gen3 x4 host setup complete."
EOS
        chmod +x "${OUT_SCRIPT}"
        echo "Emitted explicit one-time root PCIe rescan script: ${OUT_SCRIPT}"
        ;;
    *)
        echo "ERROR: Unknown command: ${CMD}" >&2
        usage >&2
        exit 2
        ;;
esac
