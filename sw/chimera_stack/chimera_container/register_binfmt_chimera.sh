#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# sw/chimera_stack/chimera_container/register_binfmt_chimera.sh
# W4 Chimera-Omni v3.1 Phase 6A -- Domain 2: Multi-ISA binfmt_misc Registration
#
# Registers Linux kernel `binfmt_misc` handlers for 7 guest binary formats so
# OCI / crun / libkrun containers transparently launch via the W4 Chimera-Omni
# v3.1 hardware pack runtime dispatcher (zero guest opcodes in RTL, R01 == 0):
#   1. chimera-aarch64   (ELF64 LE, EM_AARCH64   = 0x00B7)
#   2. chimera-x86_64    (ELF64 LE, EM_X86_64    = 0x003E)
#   3. chimera-x86_32    (ELF32 LE, EM_386       = 0x0003)
#   4. chimera-arm       (ELF32 LE, EM_ARM       = 0x0028, ARM / Thumb-2)
#   5. chimera-loong64   (ELF64 LE, EM_LOONGARCH = 0x0102)
#   6. chimera-mips64el  (ELF64 LE, EM_MIPS      = 0x0008)
#   7. chimera-wasm2     (WebAssembly binary magic \x00asm\x01\x00\x00\x00)
#
# Usage:
#   ./register_binfmt_chimera.sh [--dry-run] [--status] [--unregister]
#                                [--dispatcher /usr/local/bin/chimera-exec]
#                                [--flags POCF]
# ==============================================================================
set -euo pipefail

BINFMT_DIR="${BINFMT_DIR:-/proc/sys/fs/binfmt_misc}"
DISPATCHER="${CHIMERA_DISPATCHER:-/usr/local/bin/chimera-exec}"
BINFMT_FLAGS="${CHIMERA_BINFMT_FLAGS:-POCF}"
MODE="register"
DRY_RUN=0

usage() {
    cat <<'EOF'
Usage: register_binfmt_chimera.sh [OPTIONS]

Options:
  --dry-run              Print binfmt_misc registration records without writing /proc
  --status               Show registration status for all 7 Chimera v3.1 handlers
  --unregister           Remove all 7 Chimera v3.1 handlers from binfmt_misc
  --dispatcher PATH      Path to container guest dispatcher (default: /usr/local/bin/chimera-exec)
  --flags FLAGS          binfmt_misc flags (default: POCF = preserve-argv0, open-binary, credentials, fix-binary)
  -h, --help             Show this help message
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --status)
            MODE="status"
            shift
            ;;
        --unregister)
            MODE="unregister"
            shift
            ;;
        --dispatcher)
            if [ $# -lt 2 ]; then
                echo "ERROR: --dispatcher requires a path argument" >&2
                exit 2
            fi
            DISPATCHER="$2"
            shift 2
            ;;
        --flags)
            if [ $# -lt 2 ]; then
                echo "ERROR: --flags requires a value" >&2
                exit 2
            fi
            BINFMT_FLAGS="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

# Strict input validation (P2-1): reject binfmt_misc delimiter ':', whitespace,
# relative paths, or control characters in DISPATCHER and unknown chars in BINFMT_FLAGS!
if [[ ! "$DISPATCHER" =~ ^/[A-Za-z0-9._/+@-]+$ ]]; then
    echo "ERROR: Invalid --dispatcher path '${DISPATCHER}' (must be absolute, no ':', whitespace, or control chars)." >&2
    exit 2
fi
if [[ ! "$BINFMT_FLAGS" =~ ^[POCF]*$ ]]; then
    echo "ERROR: Invalid --flags '${BINFMT_FLAGS}' (only characters from [POCF] are permitted)." >&2
    exit 2
fi

# Format: name|isa_tag|magic|mask
# ELF mask checks: [0..3]=7f454c46, [4]=class, [5]=endian, [6]=version, [16..17]=ET_EXEC|ET_DYN, [18..19]=e_machine
ENTRIES=(
    'chimera-aarch64|aarch64|\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00|\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x00\x00\xfe\xff\xff\xff'
    'chimera-x86_64|x86_64|\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00|\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x00\x00\xfe\xff\xff\xff'
    'chimera-x86_32|x86_32|\x7fELF\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x03\x00|\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x00\x00\xfe\xff\xff\xff'
    'chimera-arm|arm_thumb2|\x7fELF\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x28\x00|\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x00\x00\xfe\xff\xff\xff'
    'chimera-loong64|loongarch64|\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x02\x01|\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x00\x00\xfe\xff\xff\xff'
    'chimera-mips64el|mips64el|\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x08\x00|\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x00\x00\xfe\xff\xff\xff'
    'chimera-wasm2|wasm2|\x00\x61\x73\x6d\x01\x00\x00\x00|\xff\xff\xff\xff\xff\xff\xff\xff'
)

if [ "$MODE" = "status" ]; then
    for row in "${ENTRIES[@]}"; do
        IFS='|' read -r name isa _magic _mask <<< "$row"
        if [ -f "${BINFMT_DIR}/${name}" ]; then
            state="$(head -n 1 "${BINFMT_DIR}/${name}" 2>/dev/null || echo unknown)"
            echo "[REGISTERED] ${name} (${isa}): ${state}"
        else
            echo "[ABSENT]     ${name} (${isa})"
        fi
    done
    exit 0
fi

if [ "$MODE" = "unregister" ]; then
    for row in "${ENTRIES[@]}"; do
        IFS='|' read -r name _isa _magic _mask <<< "$row"
        entry_path="${BINFMT_DIR}/${name}"
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "DRY-RUN: echo -1 > ${entry_path}"
        elif [ -w "$entry_path" ]; then
            echo -1 > "$entry_path"
            echo "[UNREGISTERED] ${name}"
        else
            echo "[SKIP] ${entry_path} not present or not writable"
        fi
    done
    exit 0
fi

# Register mode
if [ "$DRY_RUN" -eq 0 ]; then
    if [ ! -w "${BINFMT_DIR}/register" ]; then
        echo "ERROR: ${BINFMT_DIR}/register is not writable (mount binfmt_misc or run with CAP_SYS_ADMIN)." >&2
        echo "       Use --dry-run to inspect generated registration lines." >&2
        exit 1
    fi
fi

for row in "${ENTRIES[@]}"; do
    IFS='|' read -r name isa magic mask <<< "$row"
    interp="${DISPATCHER}-${isa}"
    record=":${name}:M:0:${magic}:${mask}:${interp}:${BINFMT_FLAGS}"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "${record}"
    else
        if [ -w "${BINFMT_DIR}/${name}" ]; then
            echo -1 > "${BINFMT_DIR}/${name}"
        fi
        printf '%s' "${record}" > "${BINFMT_DIR}/register"
        echo "[REGISTERED] ${name} -> ${interp} (flags=${BINFMT_FLAGS})"
    fi
done
