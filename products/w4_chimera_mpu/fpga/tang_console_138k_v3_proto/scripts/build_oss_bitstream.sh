#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# build_oss_bitstream.sh -- Complete Open-Source Bitstream Flow for
# Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`, family `GW5AST-138C`)
#
# Pipeline (oss-cad-suite):
#   1. Verify RV64IMA RTOS BootROM image (`fw/rtos/firmware.hex`) exists
#   2. Synthesize full SoC via Yosys (`read_slang` + `synth_gowin -family gw5a`)
#      with 64 KiB initialized BSRAM BootROM + 256 KiB non-aliasing BSRAM RAM
#      (`DDR_SIM_WORDS=32768`, `SIM_DDR_LATENCY=0`, `DDR_COMPACT_MAP=1`)
#      and verify 0 `$dlatch/$adlatch/$dlatchsr/$div/$mod` + 32/32 BootROM INIT_RAMs
#   3. Place & Route via `nextpnr-himbaechel` (`--device GW5AST-LV138PG484AC1/I0`
#      `--vopt family=GW5AST-138C --freq 50`)
#   4. Pack compressed bitstream `.fs` via `gowin_pack -d GW5AST-138C --mspi_as_gpio -c`
#   5. Print resource summary, Fmax, `.fs` binary size, SHA-256, and flash commands
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEMO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${DEMO_DIR}/../../../.." && pwd)"
CORE_DIR="${REPO_ROOT}/rtl/core"
COMM_DIR="${REPO_ROOT}/rtl/common"
CFG_DIR="${DEMO_DIR}/config"
RTL_DIR="${DEMO_DIR}/rtl"

OSS_CAD_BIN="${OSS_CAD_BIN:-/Users/flare/mosaic-ref/eda/oss-cad-suite/bin}"
if [ -d "${OSS_CAD_BIN}" ]; then
  export PATH="${OSS_CAD_BIN}:${PATH}"
fi

BUILD_DIR="${BUILD_DIR:-${DEMO_DIR}/build/oss}"
mkdir -p "${BUILD_DIR}"

TOP="tang_console_138k_demo_top"
DEVICE="${GOWIN_DEVICE:-GW5AST-LV138PG484AC1/I0}"
FAMILY="${GOWIN_FAMILY:-GW5AST-138C}"
TARGET_FREQ="${TARGET_FREQ:-50}"
PIPE_MUL_EN="${PIPE_MUL_EN:-0}"
NANO_UOC_ENTRIES="${NANO_UOC_ENTRIES:-0}"
CST_FILE="${DEMO_DIR}/constraints/tang_console_138k_demo.cst"
INIT_HEX="${DEMO_DIR}/fw/rtos/firmware.hex"

JSON_NETLIST="${BUILD_DIR}/${TOP}.json"
PNR_JSON="${BUILD_DIR}/${TOP}_pnr.json"
BITSTREAM_FS="${BUILD_DIR}/${TOP}.fs"
SYNTH_LOG="${BUILD_DIR}/yosys_synth.log"
PNR_LOG="${BUILD_DIR}/nextpnr_himbaechel.log"
PACK_LOG="${BUILD_DIR}/gowin_pack.log"

for tool in yosys nextpnr-himbaechel gowin_pack; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "ERROR: Required tool '${tool}' not found in PATH (OSS_CAD_BIN=${OSS_CAD_BIN})." >&2
    exit 1
  fi
done

if [ ! -f "${INIT_HEX}" ]; then
  echo "=== [0/4] Building RV64IMA RTOS Firmware (${INIT_HEX}) ==="
  make -C "${DEMO_DIR}" fw
fi

RTL_FILES=(
  "${CORE_DIR}/mosaic_pkg.sv"
  "${COMM_DIR}/mosaic_icg.sv"
  "${CORE_DIR}/mosaic_decoder.sv"
  "${CORE_DIR}/mosaic_alu.sv"
  "${CORE_DIR}/mosaic_branch_cmp.sv"
  "${CORE_DIR}/mosaic_branch_target.sv"
  "${CORE_DIR}/mosaic_muldiv.sv"
  "${CORE_DIR}/mosaic_amo_alu.sv"
  "${CORE_DIR}/mosaic_chimera_nano_mcu_fe.sv"
  "${CORE_DIR}/mosaic_tile_l0_bank.sv"
  "${CORE_DIR}/mosaic_tile_l0.sv"
  "${RTL_DIR}/tang_bram_bootrom.sv"
  "${RTL_DIR}/tang_ddr3_subsys.sv"
  "${RTL_DIR}/tang_tile_l0_wb_bridge.sv"
  "${RTL_DIR}/tang_st7735s_spi_dma.sv"
  "${RTL_DIR}/tang_ws2812_ctrl.sv"
  "${RTL_DIR}/tang_gpio_btn_led.sv"
  "${RTL_DIR}/tang_spi_flash.sv"
  "${RTL_DIR}/tang_usb_cdc_soft.sv"
  "${RTL_DIR}/tang_uart_console.sv"
  "${RTL_DIR}/tang_nano_bsram_uoc.sv"
  "${RTL_DIR}/tang_vpu_128_fpga.sv"
  "${RTL_DIR}/rv64imacv_chimera_nano_core.sv"
  "${RTL_DIR}/tang_console_138k_demo_top.sv"
)

echo "=== [1/4] Yosys GW5A Synthesis (read_slang + synth_gowin -family gw5a -nowidelut) ==="
echo "    Yosys : $(yosys -V)"
echo "    Top   : ${TOP} (DDR_SIM_WORDS=32768, SIM_DDR_LATENCY=0, DDR_COMPACT_MAP=1, PIPE_MUL_EN=${PIPE_MUL_EN}, NANO_UOC_ENTRIES=${NANO_UOC_ENTRIES})"

# Use oss-cad-suite bundled slang plugin (`-m slang`) when available, else YOSYS_SLANG_SO
SLANG_MOD="slang"
if ! yosys -m slang -p "help read_slang" >/dev/null 2>&1; then
  SLANG_MOD="${YOSYS_SLANG_SO:-/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so}"
fi

(
  cd "${DEMO_DIR}"
  yosys -m "${SLANG_MOD}" -p "
    read_slang --std 1800-2017 --single-unit -D SYNTHESIS \
      -I ${CFG_DIR} -I ${COMM_DIR} -I ${CORE_DIR} -I ${RTL_DIR} \
      -G DDR_SIM_WORDS=32768 -G SIM_DDR_LATENCY=0 -G DDR_COMPACT_MAP=1 \
      -G PIPE_MUL_EN=${PIPE_MUL_EN} -G NANO_UOC_ENTRIES=${NANO_UOC_ENTRIES} \
      --top ${TOP} ${RTL_FILES[*]};
    proc; opt_clean;
    setattr -unset ram_style */*way_tag_q*;
    log === PRE_MAP_HYGIENE_CHECK ===;
    stat;
    log === POST_GW5A_SYNTH ===;
    synth_gowin -family gw5a -nowidelut -top ${TOP} -run begin:begin;
    proc; check; flatten; tribuf -logic; deminout; opt_expr; check; opt_clean;
    opt -nodffe -nosdff; fsm; opt; wreduce; peepopt; opt_clean;
    alumacc; opt; memory -nomap; opt_clean;
    synth_gowin -family gw5a -nowidelut -top ${TOP} -run map_ram:end -json ${JSON_NETLIST}
  " 2>&1 | tee "${SYNTH_LOG}"
)

echo "=== [2/4] Hygiene & BootROM INIT_RAM Verification ==="
python3 - "${SYNTH_LOG}" "${JSON_NETLIST}" << 'PYEOF'
import json, re, sys
log_path, json_path = sys.argv[1], sys.argv[2]
log = open(log_path, encoding="utf-8").read()
forbidden = ("$dlatch", "$adlatch", "$dlatchsr", "$div", "$mod")
for bad in forbidden:
    if re.search(rf"^\s*\d+\s+{re.escape(bad)}\s*$", log, re.MULTILINE):
        sys.exit(f"FAIL: Forbidden cell {bad} detected in synthesis log!")
d = json.load(open(json_path, encoding="utf-8"))
cells = d["modules"]["tang_console_138k_demo_top"]["cells"]
brams = [c for c in cells.values() if c["type"] in ("SP", "SPX9", "DP", "DPX9", "SDP", "SDPX9", "SPB", "DPB", "SDPB", "SDPX9B")]
nz = sum(1 for c in brams if any("1" in str(v) for k, v in c.get("parameters", {}).items() if k.startswith("INIT_RAM_")))
print(f"PASS: Hygiene clean (0 $dlatch/$adlatch/$dlatchsr/$div/$mod); BSRAMs={len(brams)}, with non-zero INIT_RAM={nz}")
if nz < 32:
    sys.exit(f"FAIL: Expected >=32 initialized BootROM BSRAM cells, found only {nz}!")
PYEOF

echo "=== [3/4] Place & Route via nextpnr-himbaechel (${DEVICE}, ${FAMILY}, ${TARGET_FREQ} MHz, router2) ==="
PNR_EXTRA_FLAGS="${PNR_EXTRA_FLAGS:---placer-heap-beta 0.25 --router router2 --timing-allow-fail}"
nextpnr-himbaechel \
  --json "${JSON_NETLIST}" \
  --write "${PNR_JSON}" \
  --device "${DEVICE}" \
  --vopt "family=${FAMILY}" \
  --vopt "cst=${CST_FILE}" \
  --freq "${TARGET_FREQ}" \
  ${PNR_EXTRA_FLAGS} \
  2>&1 | tee "${PNR_LOG}"

echo "=== [4/4] Packing GW5AST-138C Bitstream (${BITSTREAM_FS}) ==="
gowin_pack -d "${FAMILY}" --mspi_as_gpio --cpu_as_gpio -c -o "${BITSTREAM_FS}" "${PNR_JSON}" 2>&1 | tee "${PACK_LOG}"

python3 - "${BITSTREAM_FS}" << 'PYEOF'
import hashlib, os, sys
fs = sys.argv[1]
raw = open(fs, "rb").read()
sha = hashlib.sha256(raw).hexdigest()
lines = [l.strip() for l in raw.decode("ascii", "ignore").splitlines() if l.strip() and not l.startswith("//")]
bits = sum(len(l) for l in lines)
print(f"PASS: Bitstream packed -> {fs}")
print(f"      ASCII .fs size : {os.path.getsize(fs):,} bytes")
print(f"      Binary payload : {bits // 8:,} bytes ({bits / 8 / 1024 / 1024:.2f} MiB)")
print(f"      SHA-256 (.fs)  : {sha}")
PYEOF

echo ""
echo "Flash to Tang Console 138K SRAM (volatile test):"
echo "  openFPGALoader -b tangconsole ${BITSTREAM_FS}"
echo "Flash to Tang Console 138K SPI Flash (permanent W25Q64 burn + verify + cold reload):"
echo "  openFPGALoader -b tangconsole -f --verify ${BITSTREAM_FS}"
echo "  openFPGALoader -b tangconsole -r"
