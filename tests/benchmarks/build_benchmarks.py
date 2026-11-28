#!/usr/bin/env python3
"""Verify vendor benchmark integrity, build bare-metal ELFs, and cross-check
all 7 ELFs against Spike golden execution + signature verification (ZERO QEMU).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import subprocess
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
BENCH_DIR = REPO_ROOT / "tests" / "benchmarks"
VENDOR_DIR = BENCH_DIR / "vendor"
PORT_DIR = BENCH_DIR / "port"
ELF_DIR = BENCH_DIR / "elf"
OBJ_DIR = REPO_ROOT / "build" / "benchmarks"
GOLDEN_PATH = BENCH_DIR / "golden_spike.json"

GCC = os.environ.get("RISCV_GCC", "/opt/homebrew/bin/riscv64-elf-gcc")
OBJDUMP = os.environ.get("RISCV_OBJDUMP", "/opt/homebrew/bin/riscv64-elf-objdump")
READELF = os.environ.get("RISCV_READELF", "/opt/homebrew/bin/riscv64-elf-readelf")
SPIKE = os.environ.get(
    "SPIKE_BIN",
    str(pathlib.Path.home() / "mosaic-ref" / "install" / "bin" / "spike"),
)

STAMP_COREMARK = 0x434F52454D41524B
STAMP_DHRYSTONE = 0x4448525953544F4E
STAMP_FPVEC = 0x46505645434F4B31
STAMP_GENERAL = 0x47454E5354524553


def sha256_file(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify_vendors() -> dict[str, dict[str, str]]:
    verified: dict[str, dict[str, str]] = {}
    for suite in ("coremark", "dhrystone"):
        suite_dir = VENDOR_DIR / suite
        meta_path = suite_dir / "source.json"
        if not meta_path.is_file():
            raise RuntimeError(f"missing {meta_path}")
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        unmod = meta.get("unmodified_files", {})
        if not unmod:
            raise RuntimeError(f"empty unmodified_files in {meta_path}")
        verified[suite] = {}
        for rel, expected in sorted(unmod.items()):
            target = suite_dir / rel
            if not target.is_file():
                raise RuntimeError(f"missing vendor file: {target}")
            actual = sha256_file(target)
            if actual != expected:
                raise RuntimeError(
                    f"SHA-256 mismatch for {target}: expected {expected}, got {actual}"
                )
            verified[suite][rel] = actual
        print(f"[vendor] {suite}: {len(unmod)}/{len(unmod)} files SHA-256 verified")
    return verified


def run_cmd(cmd: list[str], cwd: pathlib.Path = REPO_ROOT) -> subprocess.CompletedProcess:
    proc = subprocess.run(
        cmd,
        cwd=str(cwd),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"command failed (rc={proc.returncode}): {' '.join(cmd)}\n{proc.stdout}"
        )
    return proc


def build_elf(spec: dict) -> pathlib.Path:
    name = spec["name"]
    march = spec["march"]
    mabi = spec["mabi"]
    extra_cflags = spec.get("extra_cflags", [])
    sources = spec["sources"]
    includes = spec.get("includes", [])

    build_sub = OBJ_DIR / name
    build_sub.mkdir(parents=True, exist_ok=True)
    ELF_DIR.mkdir(parents=True, exist_ok=True)

    common_flags = [
        "-O2",
        f"-march={march}",
        f"-mabi={mabi}",
        "-mcmodel=medany",
        "-mno-relax",
        "-ffreestanding",
        "-fno-builtin",
        "-nostdlib",
        "-ffunction-sections",
        "-fdata-sections",
        "-Wall",
        f"-I{PORT_DIR}",
    ] + [f"-I{inc}" for inc in includes]

    objs: list[pathlib.Path] = []
    for idx, src_entry in enumerate(sources):
        src_path, per_file_flags = src_entry
        obj_path = build_sub / f"{idx:02d}_{src_path.stem}.o"
        cmd = [GCC] + common_flags + extra_cflags + per_file_flags + [
            "-c",
            str(src_path),
            "-o",
            str(obj_path),
        ]
        run_cmd(cmd)
        objs.append(obj_path)

    elf_path = ELF_DIR / f"{name}.elf"
    link_cmd = [
        GCC,
        f"-march={march}",
        f"-mabi={mabi}",
        "-mcmodel=medany",
        "-mno-relax",
        "-nostdlib",
        "-Wl,--gc-sections",
        "-Wl,--build-id=none",
        f"-T{PORT_DIR / 'bench.ld'}",
    ] + [str(o) for o in objs] + ["-o", str(elf_path)]
    run_cmd(link_cmd)

    # Audit ELF static alignment and ISA invariants
    if "c" not in march.split("_")[0].replace("rv64", ""):
        # Verify zero 16-bit compressed instructions in non-RVC builds
        dis = run_cmd([OBJDUMP, "-d", "--no-show-raw-insn", str(elf_path)]).stdout
        raw_dis = run_cmd([OBJDUMP, "-d", str(elf_path)]).stdout
        for line in raw_dis.splitlines():
            if ":\t" in line:
                parts = line.split("\t")
                if len(parts) >= 2:
                    hex_bytes = parts[1].strip().replace(" ", "")
                    if len(hex_bytes) == 4:
                        raise RuntimeError(
                            f"non-RVC ELF {elf_path.name} contains 16-bit instruction: {line}"
                        )
        del dis

    print(f"[build] {elf_path.relative_to(REPO_ROOT)} ({elf_path.stat().st_size} bytes)")
    return elf_path


def verify_spike(spec: dict, elf_path: pathlib.Path) -> dict:
    name = spec["name"]
    spike_isa = spec["spike_isa"]
    sig_file = OBJ_DIR / f"{name}.spike.sig"
    if sig_file.exists():
        sig_file.unlink()

    cmd = [
        SPIKE,
        f"--isa={spike_isa}",
        "--pc=0x80000000",
        "-m0x80000000:0x200000",
        f"+signature={sig_file}",
        "+signature-granularity=8",
        str(elf_path),
    ]
    proc = run_cmd(cmd)
    if not sig_file.is_file():
        raise RuntimeError(f"Spike did not produce signature file for {name}")
    lines = [ln.strip() for ln in sig_file.read_text(encoding="utf-8").splitlines() if ln.strip()]
    if len(lines) != 4:
        raise RuntimeError(f"Expected 4 signature words for {name}, got {len(lines)}: {lines}")
    words = [int(ln, 16) for ln in lines]

    expect_fn = spec["check_sig"]
    expect_fn(words)

    print(
        f"[spike] {name}: PASS sig=[{', '.join(f'0x{w:016x}' for w in words)}]"
    )
    return {
        "elf": str(elf_path.relative_to(REPO_ROOT)),
        "elf_sha256": sha256_file(elf_path),
        "kind": spec["kind"],
        "profile_target": spec["profile_target"],
        "march": spec["march"],
        "mabi": spec["mabi"],
        "spike_isa": spike_isa,
        "spike_stdout": proc.stdout.strip(),
        "signature_words": [f"0x{w:016x}" for w in words],
    }


def check_coremark_sig(expected_crc_word: int, expected_iters: int):
    def _chk(words: list[int]) -> None:
        if words[0] != 0x434F524500000000:
            raise RuntimeError(f"CoreMark sig[0] unexpected: 0x{words[0]:016x}")
        if words[1] != expected_crc_word:
            raise RuntimeError(
                f"CoreMark CRC word mismatch: got 0x{words[1]:016x}, expected 0x{expected_crc_word:016x}"
            )
        if (words[2] & 0xFFFFFFFF) != expected_iters:
            raise RuntimeError(
                f"CoreMark iterations mismatch: got {words[2] & 0xffffffff}, expected {expected_iters}"
            )
        if words[3] != STAMP_COREMARK:
            raise RuntimeError(f"CoreMark PASS_STAMP mismatch: 0x{words[3]:016x}")
    return _chk


def check_dhrystone_sig(expected_runs: int):
    def _chk(words: list[int]) -> None:
        if words[0] != 0x4448525900170000:
            raise RuntimeError(f"Dhrystone sig[0] unexpected: 0x{words[0]:016x}")
        if words[2] != ((expected_runs << 32) | 23):
            raise RuntimeError(f"Dhrystone sig[2] unexpected: 0x{words[2]:016x}")
        if words[3] != STAMP_DHRYSTONE:
            raise RuntimeError(f"Dhrystone PASS_STAMP mismatch: 0x{words[3]:016x}")
    return _chk


def check_fpvec_sig(words: list[int]) -> None:
    if words[0] != 0x4650564300050000:
        raise RuntimeError(f"fp_vec sig[0] unexpected: 0x{words[0]:016x}")
    if words[1] != 0x79706656CBB33240:
        raise RuntimeError(f"fp_vec combined hash mismatch: 0x{words[1]:016x}")
    if words[2] != 0x000000050000001F:
        raise RuntimeError(f"fp_vec pass mask mismatch: 0x{words[2]:016x}")
    if words[3] != STAMP_FPVEC:
        raise RuntimeError(f"fp_vec PASS_STAMP mismatch: 0x{words[3]:016x}")


def check_general_sig(words: list[int]) -> None:
    if words[0] != 0x4753545200060000:
        raise RuntimeError(f"general_stress sig[0] unexpected: 0x{words[0]:016x}")
    if words[1] == 0:
        raise RuntimeError("general_stress combined hash unexpectedly zero")
    if words[2] != 0x000000060000003F:
        raise RuntimeError(f"general_stress pass mask mismatch: 0x{words[2]:016x}")
    if words[3] != STAMP_GENERAL:
        raise RuntimeError(f"general_stress PASS_STAMP mismatch: 0x{words[3]:016x}")


def benchmark_specs() -> list[dict]:
    cm_dir = VENDOR_DIR / "coremark"
    dh_dir = VENDOR_DIR / "dhrystone"
    dh_port = PORT_DIR / "dhry_port"

    cm_sources = [
        (PORT_DIR / "start.S", []),
        (PORT_DIR / "core_portme.c", ["-fno-tree-loop-distribute-patterns"]),
        (cm_dir / "core_list_join.c", []),
        (cm_dir / "core_main.c", []),
        (cm_dir / "core_matrix.c", []),
        (cm_dir / "core_state.c", []),
        (cm_dir / "core_util.c", []),
    ]
    dh_sources = [
        (PORT_DIR / "start.S", []),
        (PORT_DIR / "core_portme.c", ["-fno-tree-loop-distribute-patterns"]),
        (dh_port / "check.c", []),
        (dh_dir / "dhrystone.c", ["-std=gnu89", "-Wno-implicit-int"]),
        (dh_dir / "dhrystone_main.c", [
            "-std=gnu89",
            "-Wno-implicit-int",
            "-Wno-implicit-function-declaration",
            "-Wno-return-mismatch",
            "-Dmain=dhrystone_main",
        ]),
    ]
    fp_sources = [
        (PORT_DIR / "start.S", []),
        (PORT_DIR / "core_portme.c", ["-fno-tree-loop-distribute-patterns"]),
        (PORT_DIR / "fp_vec_bench.c", ["-fno-math-errno", "-fno-tree-vectorize"]),
    ]
    general_sources = [
        (PORT_DIR / "start.S", []),
        (PORT_DIR / "core_portme.c", ["-fno-tree-loop-distribute-patterns"]),
        (PORT_DIR / "general_stress.c", ["-fno-math-errno", "-fno-tree-vectorize"]),
    ]

    im_flags = ["-mstrict-align"]
    return [
        {
            "name": "coremark_perf_rv64im",
            "kind": "coremark",
            "profile_target": "p0",
            "march": "rv64im_zicsr_zifencei",
            "mabi": "lp64",
            "spike_isa": "rv64im_zicsr_zifencei_zicntr",
            "extra_cflags": im_flags + ["-DITERATIONS=1"],
            "includes": [cm_dir],
            "sources": cm_sources,
            "check_sig": check_coremark_sig(0xE9F5E7141FD78E3A, 1),
        },
        {
            "name": "coremark_val_rv64im",
            "kind": "coremark",
            "profile_target": "p0",
            "march": "rv64im_zicsr_zifencei",
            "mabi": "lp64",
            "spike_isa": "rv64im_zicsr_zifencei_zicntr",
            "extra_cflags": im_flags + ["-DITERATIONS=1", "-DVALIDATION_RUN=1"],
            "includes": [cm_dir],
            "sources": cm_sources,
            "check_sig": check_coremark_sig(0x18F2E3C107478D84, 1),
        },
        {
            "name": "coremark_perf2_rv64im",
            "kind": "coremark",
            "profile_target": "p0",
            "march": "rv64im_zicsr_zifencei",
            "mabi": "lp64",
            "spike_isa": "rv64im_zicsr_zifencei_zicntr",
            "extra_cflags": im_flags + ["-DITERATIONS=2"],
            "includes": [cm_dir],
            "sources": cm_sources,
            "check_sig": check_coremark_sig(0xE9F5E7141FD78E3A, 2),
        },
        {
            "name": "dhrystone_rv64im",
            "kind": "dhrystone",
            "profile_target": "p0",
            "march": "rv64im_zicsr_zifencei",
            "mabi": "lp64",
            "spike_isa": "rv64im_zicsr_zifencei_zicntr",
            "extra_cflags": im_flags + ["-DNUMBER_OF_RUNS=200", "-DMOSAIC_DHRY_RUNS=200"],
            "includes": [dh_port, dh_dir, cm_dir],
            "sources": dh_sources,
            "check_sig": check_dhrystone_sig(200),
        },
        {
            "name": "coremark_perf_rv64gc",
            "kind": "coremark",
            "profile_target": "p3",
            "march": "rv64imafdc_zicsr_zifencei",
            "mabi": "lp64d",
            "spike_isa": "rv64gc_zicntr",
            "extra_cflags": ["-DITERATIONS=1"],
            "includes": [cm_dir],
            "sources": cm_sources,
            "check_sig": check_coremark_sig(0xE9F5E7141FD78E3A, 1),
        },
        {
            "name": "dhrystone_rv64gc",
            "kind": "dhrystone",
            "profile_target": "p3",
            "march": "rv64imafdc_zicsr_zifencei",
            "mabi": "lp64d",
            "spike_isa": "rv64gc_zicntr",
            "extra_cflags": ["-DNUMBER_OF_RUNS=200", "-DMOSAIC_DHRY_RUNS=200"],
            "includes": [dh_port, dh_dir, cm_dir],
            "sources": dh_sources,
            "check_sig": check_dhrystone_sig(200),
        },
        {
            "name": "fp_vec_bench_rv64gcv",
            "kind": "fp_vec",
            "profile_target": "p3",
            # Note: mosaic_decoder.sv leaves compressed D (c.fld/c.fsd/c.fldsp/c.fsdsp)
            # unimplemented (see mosaic_decoder.sv:206), so omit 'c' here while still
            # verifying full RV64IMAFDV (hard-float D + RVV 1.0) on p3 + Spike.
            "march": "rv64imafdv_zicsr_zifencei",
            "mabi": "lp64d",
            "spike_isa": "rv64gcv_zicntr",
            "extra_cflags": [],
            "includes": [cm_dir],
            "sources": fp_sources,
            "check_sig": check_fpvec_sig,
        },
        {
            "name": "general_stress_rv64gcv",
            "kind": "general_stress",
            "profile_target": "p3",
            "march": "rv64imafdv_zicsr_zifencei_zba_zbb_zbs_zicond",
            "mabi": "lp64d",
            "spike_isa": "rv64gcv_zicntr_zba_zbb_zbs_zicond",
            "extra_cflags": ["-O2"],
            "includes": [cm_dir],
            "sources": general_sources,
            "check_sig": check_general_sig,
        },
        {
            "name": "coremark_perf_rva23",
            "kind": "coremark",
            "profile_target": "p3",
            "march": "rv64imafdc_zicsr_zifencei_zba_zbb_zbs_zicond_zcb",
            "mabi": "lp64d",
            "spike_isa": "rv64gc_zicntr_zba_zbb_zbs_zicond_zcb",
            "extra_cflags": ["-O3", "-funroll-loops", "-DITERATIONS=1"],
            "includes": [cm_dir],
            "sources": cm_sources,
            "check_sig": check_coremark_sig(0xE9F5E7141FD78E3A, 1),
        },
        {
            "name": "dhrystone_rva23",
            "kind": "dhrystone",
            "profile_target": "p3",
            "march": "rv64imafdc_zicsr_zifencei_zba_zbb_zbs_zicond_zcb",
            "mabi": "lp64d",
            "spike_isa": "rv64gc_zicntr_zba_zbb_zbs_zicond_zcb",
            "extra_cflags": ["-O3", "-funroll-loops", "-DNUMBER_OF_RUNS=200", "-DMOSAIC_DHRY_RUNS=200"],
            "includes": [dh_port, dh_dir, cm_dir],
            "sources": dh_sources,
            "check_sig": check_dhrystone_sig(200),
        },
    ]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--no-spike", action="store_true", help="skip Spike golden verification")
    args = parser.parse_args()

    for tool_name, tool_path in (("riscv64-elf-gcc", GCC), ("riscv64-elf-objdump", OBJDUMP)):
        if not pathlib.Path(tool_path).is_file():
            print(f"ERROR: missing tool {tool_name} at {tool_path}", file=sys.stderr)
            return 2
    if not args.no_spike and not pathlib.Path(SPIKE).is_file():
        print(f"ERROR: missing Spike simulator at {SPIKE}", file=sys.stderr)
        return 2

    vendor_hashes = verify_vendors()
    records: dict[str, dict] = {}
    for spec in benchmark_specs():
        elf_path = build_elf(spec)
        if args.no_spike:
            records[spec["name"]] = {
                "elf": str(elf_path.relative_to(REPO_ROOT)),
                "elf_sha256": sha256_file(elf_path),
                "kind": spec["kind"],
                "profile_target": spec["profile_target"],
                "march": spec["march"],
                "mabi": spec["mabi"],
            }
        else:
            records[spec["name"]] = verify_spike(spec, elf_path)

    doc = {
        "schema_version": 1,
        "vendor_sha256": vendor_hashes,
        "spike_bin": SPIKE,
        "gcc_bin": GCC,
        "benchmarks": records,
    }
    GOLDEN_PATH.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    print(f"[done] wrote {GOLDEN_PATH.relative_to(REPO_ROOT)} ({len(records)} benchmarks)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
