#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Build script for the real C Supervisor Micro-Kernel (`linux_preflight_kernel.c`
+ `linux_preflight_entry.S` + `linux_preflight.ld`) using `riscv64-elf-gcc`.

Compiles with `-march=rv64imac_zicsr_zifencei_zicbom_zacas_sstc -mabi=lp64 -O2
-ffreestanding -nostdlib`, extracts `.text`/`.rodata`/`.data` (@ 0x8002_0000)
and `.user_tasks` (@ PA 0x8003_0000, VMA 0x4177_0000), and emits a C++17 header
for `sim/tb/w4_v31/tb_w22_os_cluster_boot.cpp` (`--preflight-4k` / `--preflight-16k`).
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent


def find_toolchain() -> tuple[str, str]:
    for prefix in ("riscv64-elf-", "riscv64-unknown-elf-"):
        gcc = shutil.which(prefix + "gcc")
        objcopy = shutil.which(prefix + "objcopy")
        if gcc and objcopy:
            return gcc, objcopy
    raise RuntimeError("No riscv64-elf-gcc / riscv64-unknown-elf-gcc toolchain found in PATH")


def fmt_cpp_array(name: str, data: bytes) -> str:
    lines = [f"static constexpr uint8_t {name}[{len(data)}] = {{"]
    for i in range(0, len(data), 16):
        chunk = ", ".join(f"0x{b:02X}" for b in data[i : i + 16])
        lines.append(f"    {chunk},")
    lines.append("};")
    return "\n".join(lines)


def build_preflight(out_header: Path, out_dir: Path | None) -> int:
    gcc, objcopy = find_toolchain()
    ld_script = SCRIPT_DIR / "linux_preflight.ld"
    entry_s = SCRIPT_DIR / "linux_preflight_entry.S"
    kernel_c = SCRIPT_DIR / "linux_preflight_kernel.c"

    with tempfile.TemporaryDirectory() as td_str:
        td = Path(td_str)
        elf = td / "linux_preflight.elf"
        kern_bin = td / "preflight_kernel.bin"
        user_bin = td / "preflight_user.bin"

        cmd = [
            gcc,
            "-march=rv64imac_zicsr_zifencei_zicbom_zacas_sstc",
            "-mabi=lp64",
            "-mcmodel=medany",
            "-O2",
            "-ffreestanding",
            "-nostdlib",
            "-fno-builtin",
            "-Wall",
            "-Wextra",
            "-Werror",
            f"-T{ld_script}",
            str(entry_s),
            str(kernel_c),
            "-o",
            str(elf),
        ]
        res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if res.returncode != 0:
            sys.stderr.write(f"GCC build failed:\n{res.stdout}\n")
            return res.returncode

        subprocess.run(
            [
                objcopy,
                "-O",
                "binary",
                "--only-section=.text",
                "--only-section=.rodata",
                "--only-section=.data",
                str(elf),
                str(kern_bin),
            ],
            check=True,
        )
        subprocess.run(
            [
                objcopy,
                "-O",
                "binary",
                "--only-section=.user_tasks",
                str(elf),
                str(user_bin),
            ],
            check=True,
        )

        k_bytes = kern_bin.read_bytes()
        u_bytes = user_bin.read_bytes()
        assert len(k_bytes) <= 0xD000, f"Preflight kernel image too large: {len(k_bytes)}"
        assert len(u_bytes) <= 0x4000, f"Preflight user image too large: {len(u_bytes)}"

        if out_dir is not None:
            out_dir.mkdir(parents=True, exist_ok=True)
            (out_dir / "linux_preflight.elf").write_bytes(elf.read_bytes())
            (out_dir / "preflight_kernel.bin").write_bytes(k_bytes)
            (out_dir / "preflight_user.bin").write_bytes(u_bytes)

        out_header.parent.mkdir(parents=True, exist_ok=True)
        hdr = f"""// GENERATED FILE -- DO NOT EDIT MANUALLY
// Built by sim/os_bringup/build_preflight_c.py using {Path(gcc).name}
#pragma once

#include <cstdint>

namespace w22_preflight_c {{

static constexpr uint64_t kKernelBase      = 0x80020000ULL;
static constexpr uint64_t kUserTasksPa     = 0x80030000ULL;
static constexpr uint64_t kDoneMagic4kHi   = 0x5046344B00000000ULL;
static constexpr uint64_t kDoneMagic16kHi  = 0x5046313600000000ULL;
static constexpr uint32_t kExpectedMask    = 0x000000FFU;

{fmt_cpp_array('kPreflightKernelBytes', k_bytes)}

{fmt_cpp_array('kPreflightUserBytes', u_bytes)}

}}  // namespace w22_preflight_c
"""
        out_header.write_text(hdr, encoding="utf-8")
        print(
            f"C Preflight Micro-Kernel OK ({Path(gcc).name}): "
            f"kernel={len(k_bytes)}B @0x80020000, user_tasks={len(u_bytes)}B @0x80030000 -> {out_header}"
        )
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="Build C Linux/OpenSBI Preflight Micro-Kernel")
    ap.add_argument(
        "--emit-cpp-header",
        type=Path,
        default=Path("build/w22_os_boot/w22_preflight_c_data.h"),
    )
    ap.add_argument("--out-dir", type=Path, default=None)
    args = ap.parse_args()
    return build_preflight(args.emit_cpp_header, args.out_dir)


if __name__ == "__main__":
    sys.exit(main())
