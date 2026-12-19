#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Builds Suite 2 (Nested-JIT + 32-Epoch PIC SMC Benchmark) for:
  - Host reference oracle (golden 64-bit digest)
  - Native RV64 (-O3, JIT_MODE=0 Interp & JIT_MODE=1 RV64-JIT)
  - AArch64 flat image (@ 0x1000, JIT_MODE=0 Interp & JIT_MODE=1 AArch64 Nested-JIT)
  - x86-64 flat image  (@ 0x1000, JIT_MODE=0 Interp & JIT_MODE=1 x86-64 Nested-JIT)
"""
from __future__ import annotations

import hashlib
import json
import os
import pathlib
import subprocess
import sys
import tempfile

THIS_DIR = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(THIS_DIR))
from build_suite1 import build_elf64_flat_image

BASE = pathlib.Path(os.environ.get("W4_BENCH_OUT", "/tmp/w4_largeapp_jit_bench"))
REPO = THIS_DIR.parents[2]
SRC = THIS_DIR / "nested_jit_bench.c"
OUT_S2 = BASE / "suite2_bins"
OUT_S2.mkdir(parents=True, exist_ok=True)


def compute_host_golden() -> str:
    harness = f"""
#include <stdio.h>
#include <stdint.h>
#define BUILD_HOST_ORACLE 1
#define JIT_MODE 0
#include "{SRC}"
int main(void) {{
  uint64_t d = run_suite2(0);
  printf("0x%016llx\\n", (unsigned long long)d);
  return d == 0ULL ? 1 : 0;
}}
"""
    with tempfile.TemporaryDirectory() as td:
        cpath = os.path.join(td, "host_s2.c")
        opath = os.path.join(td, "host_s2")
        pathlib.Path(cpath).write_text(harness, encoding="utf-8")
        subprocess.run(["/usr/bin/clang", "-O2", cpath, "-o", opath], check=True)
        return subprocess.check_output([opath], text=True).strip()


def build_rv64(mode: int, tag: str) -> dict:
    port_dir = REPO / "tests/benchmarks/port"
    elf_path = OUT_S2 / f"rv64_nested_{tag}.elf"
    cmd = [
        "riscv64-elf-gcc",
        "-march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond_zcb",
        "-mabi=lp64", "-O3", "-mcmodel=medany", "-mno-relax",
        "-ffunction-sections", "-fdata-sections", "-ffreestanding", "-fno-builtin",
        f"-I{port_dir}", "-DBUILD_NATIVE_RV64", f"-DJIT_MODE={mode}",
        "-T", str(port_dir / "bench.ld"),
        "-nostdlib", "-Wl,--gc-sections",
        str(port_dir / "start.S"), str(SRC),
        "-lgcc", "-o", str(elf_path),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"rv64 {tag} failed:\n{r.stderr}")
    sha = hashlib.sha256(elf_path.read_bytes()).hexdigest()
    return {"path": str(elf_path), "sha256": sha}


def main() -> int:
    golden = compute_host_golden()
    print(f"[SUITE 2 ORACLE] golden_sig={golden}")

    a64_flags = [
        "--target=aarch64-none-elf",
        "-mgeneral-regs-only",
        "-ffixed-x18",
        "-ffixed-x23", "-ffixed-x24", "-ffixed-x25", "-ffixed-x26", "-ffixed-x27", "-ffixed-x28",
        "-fomit-frame-pointer",
    ]
    x64_flags = [
        "--target=x86_64-none-elf",
        "-mcmodel=small",
        "-mno-sse", "-mno-mmx", "-mno-avx", "-mno-red-zone",
        "-fomit-frame-pointer",
    ]

    meta = {"golden_sig": golden, "modes": {}}
    for mode, tag in [(0, "interp"), (1, "jit")]:
        rv = build_rv64(mode, tag)
        a64 = build_elf64_flat_image(f"a64_{tag}", "aarch64", [str(SRC)], a64_flags, [f"-DJIT_MODE={mode}"])
        x64 = build_elf64_flat_image(f"x64_{tag}", "x86_64", [str(SRC)], x64_flags, [f"-DJIT_MODE={mode}"])

        a64_p = OUT_S2 / f"a64_nested_{tag}.bin"
        x64_p = OUT_S2 / f"x64_nested_{tag}.bin"
        a64_p.write_bytes(a64["blob"])
        x64_p.write_bytes(x64["blob"])

        a64_sha = hashlib.sha256(a64["blob"]).hexdigest()
        x64_sha = hashlib.sha256(x64["blob"]).hexdigest()
        meta["modes"][tag] = {
            "rv64": rv,
            "aarch64": {
                "path": str(a64_p), "sha256": a64_sha, "text_bytes": a64["text_bytes"],
                "text_pages": a64["text_pages"], "rw_start_va": a64["rw_start_va"],
                "rw_len": a64["rw_len"], "end_va": a64["end_va"],
            },
            "x86_64": {
                "path": str(x64_p), "sha256": x64_sha, "text_bytes": x64["text_bytes"],
                "text_pages": x64["text_pages"], "rw_start_va": x64["rw_start_va"],
                "rw_len": x64["rw_len"], "end_va": x64["end_va"],
            },
        }
        print(f"[SUITE 2 {tag:6s}] A64 .text={a64['text_bytes']:5d}B rw=0x{a64['rw_start_va']:x}+0x{a64['rw_len']:x} | "
              f"X64 .text={x64['text_bytes']:5d}B rw=0x{x64['rw_start_va']:x}+0x{x64['rw_len']:x}")

    (OUT_S2 / "suite2_manifest.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
