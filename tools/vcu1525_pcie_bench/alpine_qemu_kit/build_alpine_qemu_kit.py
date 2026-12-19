#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Reproducible Alpine Linux riscv64 + QEMU User-Mode TCG (arm/aarch64/x86_64)
Staging Kit Builder for MosaicRV W4-Chimera-MPU (VCU1525 + DDR4 & QEMU virt).

What this script builds cleanly inside `--work-dir` (default: directory of this script):
  1. Downloads & SHA-256 checks official Alpine Linux riscv64 minirootfs,
     `main` + `community` APKINDEX.tar.gz, `linux-lts` kernel APK, and
     `qemu-arm` / `qemu-aarch64` / `qemu-x86_64` APKs with full transitive
     APKINDEX dependency resolution (zero missing .so libraries).
  2. Compiles 12 static musl Linux ELF binaries across all 4 ISAs
     (riscv64, arm/armv7-a, aarch64, x86_64) using `zig cc` (auto-fetched and
     SHA-256 verified into cache/ if not on PATH):
       - CoreMark 1.0  (exact canonical signature 0xE9F5E7141FD78E3A)
       - Dhrystone 2.2 (exact canonical signature 0x6B705F33111484FF)
       - Nested-JIT    (mmap RWX + dynamic codegen + 64 live SMC IC patch rounds)
  3. Packs self-contained `out/initramfs_alpine_qemu_rv64.cpio.gz` with:
       - Alpine riscv64 rootfs + /usr/bin/qemu-{arm,aarch64,x86_64}
       - /root/benchmarks/*.elf (all 12 static ELFs)
       - /root/run_qemu_4isa_bench.sh (4-ISA wall-time + peak RSS + signature verifier)
       - /init (auto-runs bench when `autorun_bench=1` on kernel cmdline, else interactive shell)
  4. Extracts `out/vmlinuz-lts` and uncompressed `out/Image` (for OpenSBI / QEMU).
  5. Compiles `w4_vcu1525_ddr4.dts` -> `out/w4_vcu1525_ddr4.dtb` (when `dtc` is available).
  6. Stages git-committable lightweight kit assets into `repo_stage/` (no giant blobs).
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import os
import pathlib
import platform
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import urllib.request
import zlib
from typing import Any

ALPINE_CDN = "https://dl-cdn.alpinelinux.org/alpine"
ZIG_VERSION = "0.17.1"
ZIG_META = {
    ("Darwin", "arm64"): (
        f"https://ziglang.org/download/{ZIG_VERSION}/zig-aarch64-macos-{ZIG_VERSION}.tar.xz",
        "75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d",
    ),
    ("Linux", "x86_64"): (
        f"https://ziglang.org/download/{ZIG_VERSION}/zig-x86_64-linux-{ZIG_VERSION}.tar.xz",
        "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a",
    ),
}

ISA_TARGETS = [
    ("riscv64", "riscv64-linux-musl", []),
    ("arm", "arm-linux-musleabihf", ["-mcpu=cortex_a7", "-marm"]),
    ("aarch64", "aarch64-linux-musl", []),
    ("x86_64", "x86_64-linux-musl", []),
]

INIT_SCRIPT = r"""#!/bin/sh
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /tmp /run
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
mount -t tmpfs tmpfs /run 2>/dev/null || true

hostname w4-alpine-rv64

echo "================================================================"
echo "MosaicRV W4 Alpine Linux riscv64 + QEMU User-Mode TCG Kit"
echo "================================================================"
uname -a
cat /etc/alpine-release 2>/dev/null | sed 's/^/Alpine Release: /'
grep -m1 -E '^(isa|mmu|uarch)' /proc/cpuinfo 2>/dev/null || true
echo "--- Installed QEMU User-Mode Translators ---"
for q in qemu-arm qemu-aarch64 qemu-x86_64; do
  if command -v "$q" >/dev/null 2>&1; then
    echo "[$q] $("$q" --version | head -n 1)"
  else
    echo "[$q] MISSING"
  fi
done

if grep -q "autorun_bench=1" /proc/cmdline; then
  echo ""
  echo ">>> autorun_bench=1 detected: launching /root/run_qemu_4isa_bench.sh <<<"
  /root/run_qemu_4isa_bench.sh
  RC=$?
  echo ">>> AUTORUN_BENCH_EXIT_CODE=$RC <<<"
  sync
  if grep -q "autopoweroff=1" /proc/cmdline; then
    echo ">>> autopoweroff=1: shutting down cleanly <<<"
    poweroff -f
  fi
fi

echo ""
echo "Dropping to interactive Alpine shell (run /root/run_qemu_4isa_bench.sh anytime)."
exec /bin/sh
"""

BENCH_RUNNER_SCRIPT = r"""#!/bin/sh
set -u

BENCH_DIR=/root/benchmarks
COREMARK_ITERS="${COREMARK_ITERS:-1}"
DHRY_REPS="${DHRY_REPS:-1}"
JIT_ROUNDS="${JIT_ROUNDS:-64}"
JIT_CALLS="${JIT_CALLS:-1024}"

PASS_CNT=0
FAIL_CNT=0
JIT_REF_SIG=""

echo "================================================================"
echo "4-ISA Benchmark Verification Matrix (native rv64 + QEMU TCG DBT)"
echo "  CoreMark iters=$COREMARK_ITERS | Dhrystone reps=$DHRY_REPS (x200 runs)"
echo "  Nested-JIT smc_rounds=$JIT_ROUNDS calls_per_round=$JIT_CALLS"
echo "================================================================"

run_one() {
  LABEL="$1"
  CMD="$2"
  EXPECT_TOKEN="$3"
  EXPECT_SIG="$4"

  T0=$(cat /proc/uptime | awk '{print $1}')
  OUT=$(eval "$CMD" 2>&1)
  RC=$?
  T1=$(cat /proc/uptime | awk '{print $1}')
  WALL_MS=$(awk -v a="$T0" -v b="$T1" 'BEGIN { printf "%d", (b - a) * 1000.0 }')

  echo "[$LABEL] rc=$RC wall_ms=$WALL_MS | $OUT"
  if [ "$RC" -ne 0 ]; then
    echo "  [FAIL] $LABEL exited with rc=$RC"
    FAIL_CNT=$((FAIL_CNT + 1))
    return 1
  fi
  echo "$OUT" | grep -q "$EXPECT_TOKEN" || {
    echo "  [FAIL] $LABEL missing token $EXPECT_TOKEN"
    FAIL_CNT=$((FAIL_CNT + 1))
    return 1
  }
  if [ -n "$EXPECT_SIG" ]; then
    echo "$OUT" | grep -q "sig=$EXPECT_SIG" || {
      echo "  [FAIL] $LABEL signature mismatch (expected sig=$EXPECT_SIG)"
      FAIL_CNT=$((FAIL_CNT + 1))
      return 1
    }
  fi
  PASS_CNT=$((PASS_CNT + 1))
  return 0
}

echo "--- 1. CoreMark 1.0 (Golden Signature: 0xE9F5E7141FD78E3A) ---"
run_one "coremark/riscv64-native" "$BENCH_DIR/coremark_linux_riscv64.elf $COREMARK_ITERS" "COREMARK_LINUX_PASS" "0xE9F5E7141FD78E3A"
run_one "coremark/arm-qemu"       "qemu-arm $BENCH_DIR/coremark_linux_arm.elf $COREMARK_ITERS" "COREMARK_LINUX_PASS" "0xE9F5E7141FD78E3A"
run_one "coremark/aarch64-qemu"   "qemu-aarch64 $BENCH_DIR/coremark_linux_aarch64.elf $COREMARK_ITERS" "COREMARK_LINUX_PASS" "0xE9F5E7141FD78E3A"
run_one "coremark/x86_64-qemu"    "qemu-x86_64 $BENCH_DIR/coremark_linux_x86_64.elf $COREMARK_ITERS" "COREMARK_LINUX_PASS" "0xE9F5E7141FD78E3A"

echo "--- 2. Dhrystone 2.2 (Golden Signature: 0x6B705F33111484FF) ---"
run_one "dhrystone/riscv64-native" "$BENCH_DIR/dhrystone_linux_riscv64.elf $DHRY_REPS" "DHRYSTONE_LINUX_PASS" "0x6B705F33111484FF"
run_one "dhrystone/arm-qemu"       "qemu-arm $BENCH_DIR/dhrystone_linux_arm.elf $DHRY_REPS" "DHRYSTONE_LINUX_PASS" "0x6B705F33111484FF"
run_one "dhrystone/aarch64-qemu"   "qemu-aarch64 $BENCH_DIR/dhrystone_linux_aarch64.elf $DHRY_REPS" "DHRYSTONE_LINUX_PASS" "0x6B705F33111484FF"
run_one "dhrystone/x86_64-qemu"    "qemu-x86_64 $BENCH_DIR/dhrystone_linux_x86_64.elf $DHRY_REPS" "DHRYSTONE_LINUX_PASS" "0x6B705F33111484FF"

echo "--- 3. Nested-JIT RWX + Live SMC Inline-Cache Patching (Cross-ISA Digest Match) ---"
JIT_OUT_RV=$( "$BENCH_DIR/nested_jit_linux_riscv64.elf" "$JIT_ROUNDS" "$JIT_CALLS" 2>&1 )
JIT_RC=$?
echo "[nested_jit/riscv64-native] rc=$JIT_RC | $JIT_OUT_RV"
if [ "$JIT_RC" -eq 0 ] && echo "$JIT_OUT_RV" | grep -q "NESTED_JIT_PASS"; then
  JIT_REF_SIG=$(echo "$JIT_OUT_RV" | sed -n 's/.*sig=\(0x[0-9A-Fa-f]*\).*/\1/p')
  PASS_CNT=$((PASS_CNT + 1))
  echo "  [INFO] Reference cross-ISA Nested-JIT digest = $JIT_REF_SIG"
else
  FAIL_CNT=$((FAIL_CNT + 1))
fi

run_one "nested_jit/arm-qemu"     "qemu-arm $BENCH_DIR/nested_jit_linux_arm.elf $JIT_ROUNDS $JIT_CALLS" "NESTED_JIT_PASS" "$JIT_REF_SIG"
run_one "nested_jit/aarch64-qemu" "qemu-aarch64 $BENCH_DIR/nested_jit_linux_aarch64.elf $JIT_ROUNDS $JIT_CALLS" "NESTED_JIT_PASS" "$JIT_REF_SIG"
run_one "nested_jit/x86_64-qemu"  "qemu-x86_64 $BENCH_DIR/nested_jit_linux_x86_64.elf $JIT_ROUNDS $JIT_CALLS" "NESTED_JIT_PASS" "$JIT_REF_SIG"

echo "--- 4. Peak RSS & Wall Time Check (busybox time -v) ---"
for pair in "riscv64-native:$BENCH_DIR/coremark_linux_riscv64.elf" "arm-qemu:qemu-arm $BENCH_DIR/coremark_linux_arm.elf" "aarch64-qemu:qemu-aarch64 $BENCH_DIR/coremark_linux_aarch64.elf" "x86_64-qemu:qemu-x86_64 $BENCH_DIR/coremark_linux_x86_64.elf"; do
  LBL="${pair%%:*}"
  CMDLINE="${pair#*:}"
  if busybox time -v true >/dev/null 2>&1; then
    RSS=$(busybox time -v $CMDLINE "$COREMARK_ITERS" 2>&1 | awk -F: '/Maximum resident set size/ {gsub(/^[ \t]+/, "", $2); print $2}')
    echo "  [outer-rss/$LBL] max_rss_kb=${RSS:-n/a}"
  fi
done

echo "================================================================"
echo "BENCH_SUMMARY pass=$PASS_CNT fail=$FAIL_CNT total=$((PASS_CNT + FAIL_CNT))"
echo "================================================================"
[ "$FAIL_CNT" -eq 0 ]
"""


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download_cached(url: str, dest: pathlib.Path, expected_sha256: str | None = None) -> pathlib.Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.is_file():
        if expected_sha256 is None or sha256_file(dest) == expected_sha256:
            return dest
        dest.unlink()
    print(f"[fetch] {url} -> {dest.name}", flush=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    req = urllib.request.Request(url, headers={"User-Agent": "MosaicRV-W4-Kit/1.0"})
    with urllib.request.urlopen(req, timeout=120) as resp, tmp.open("wb") as out:
        shutil.copyfileobj(resp, out)
    if expected_sha256 is not None:
        got = sha256_file(tmp)
        if got != expected_sha256:
            tmp.unlink(missing_ok=True)
            raise RuntimeError(f"SHA-256 mismatch for {url}: got {got}, expected {expected_sha256}")
    tmp.replace(dest)
    return dest


def ensure_zig(cache_dir: pathlib.Path, zig_bin_override: str | None) -> pathlib.Path:
    if zig_bin_override:
        p = pathlib.Path(zig_bin_override)
        if p.is_file():
            return p
    found = shutil.which("zig")
    if found:
        return pathlib.Path(found)
    key = (platform.system(), platform.machine())
    if key not in ZIG_META:
        raise RuntimeError(f"Unsupported host {key} for auto-Zig fetch; pass --zig-bin")
    url, expected_sha = ZIG_META[key]
    tar_path = cache_dir / pathlib.Path(url).name
    download_cached(url, tar_path, expected_sha)
    zig_dir = cache_dir / f"zig-{ZIG_VERSION}"
    zig_exe = zig_dir / "zig"
    if not zig_exe.is_file():
        print(f"[extract] {tar_path.name} -> {zig_dir}", flush=True)
        tmp_dir = cache_dir / f".tmp_zig_{ZIG_VERSION}"
        if tmp_dir.exists():
            shutil.rmtree(tmp_dir)
        tmp_dir.mkdir(parents=True)
        subprocess.run(["tar", "-xf", str(tar_path), "-C", str(tmp_dir)], check=True)
        inner = next(tmp_dir.iterdir())
        if zig_dir.exists():
            shutil.rmtree(zig_dir)
        inner.rename(zig_dir)
        shutil.rmtree(tmp_dir, ignore_errors=True)
    return zig_exe


def parse_apkindex(tar_gz_path: pathlib.Path, repo: str) -> dict[str, dict[str, Any]]:
    pkgs: dict[str, dict[str, Any]] = {}
    with tarfile.open(tar_gz_path, "r:gz") as tf:
        raw = tf.extractfile("APKINDEX").read().decode("utf-8", errors="replace")
    for blk in raw.split("\n\n"):
        blk = blk.strip()
        if not blk:
            continue
        meta: dict[str, str] = {}
        for line in blk.splitlines():
            if ":" in line:
                k, v = line.split(":", 1)
                meta[k] = v
        name = meta.get("P")
        if not name:
            continue
        deps = [tok for tok in meta.get("D", "").split() if tok and not tok.startswith("!")]
        provs = [tok for tok in meta.get("p", "").split() if tok]
        pkgs[name] = {
            "name": name,
            "version": meta.get("V", ""),
            "size": int(meta.get("S", "0") or "0"),
            "installed_size": int(meta.get("I", "0") or "0"),
            "deps": deps,
            "provides": provs,
            "repo": repo,
        }
    return pkgs


def strip_version_constraint(tok: str) -> str:
    return re.split(r"[<>=~]", tok, maxsplit=1)[0]


def resolve_apk_deps(
    requested: list[str],
    index: dict[str, dict[str, Any]],
    preinstalled_names: set[str],
) -> list[dict[str, Any]]:
    provides_map: dict[str, str] = {}
    for pname, info in index.items():
        provides_map[pname] = pname
        for ptok in info["provides"]:
            base = strip_version_constraint(ptok)
            provides_map.setdefault(base, pname)

    resolved: list[dict[str, Any]] = []
    seen: set[str] = set()
    queue: list[str] = list(requested)

    while queue:
        tok = queue.pop(0)
        base = strip_version_constraint(tok)
        if base in preinstalled_names or base in ("/bin/sh", "so:libc.musl-riscv64.so.1"):
            continue
        pkg_name = provides_map.get(base)
        if not pkg_name:
            raise RuntimeError(f"Unresolved Alpine riscv64 APK dependency: {tok}")
        if pkg_name in seen or pkg_name in preinstalled_names:
            continue
        seen.add(pkg_name)
        info = index[pkg_name]
        resolved.append(info)
        for dep in info["deps"]:
            queue.append(dep)
    return resolved


def extract_apk_data_tar(apk_path: pathlib.Path, dest_dir: pathlib.Path) -> list[str]:
    """Alpine .apk files are concatenated gzip streams (signature + control + data).
    Decode each gzip stream cleanly using zlib.decompressobj(unused_data), skip
    .SIGN/.PKGINFO metadata entries, and extract all payload files cleanly.
    """
    raw = apk_path.read_bytes()
    extracted: list[str] = []
    pos = 0
    streams: list[bytes] = []
    while pos < len(raw):
        dec = zlib.decompressobj(wbits=16 + zlib.MAX_WBITS)
        chunk = dec.decompress(raw[pos:]) + dec.flush()
        consumed = (len(raw) - pos) - len(dec.unused_data)
        if consumed <= 0:
            break
        streams.append(chunk)
        pos += consumed

    for blob in streams:
        try:
            with tarfile.open(fileobj=io.BytesIO(blob), mode="r:") as tf:
                members = tf.getmembers()
                for m in members:
                    if m.name.startswith("."):
                        continue
                    target = dest_dir / m.name.lstrip("/")
                    if m.isdir():
                        target.mkdir(parents=True, exist_ok=True)
                    elif m.issym():
                        target.parent.mkdir(parents=True, exist_ok=True)
                        if target.exists() or target.is_symlink():
                            target.unlink()
                        os.symlink(m.linkname, target)
                    elif m.islnk():
                        target.parent.mkdir(parents=True, exist_ok=True)
                        src_lnk = dest_dir / m.linkname.lstrip("/")
                        if target.exists() or target.is_symlink():
                            target.unlink()
                        if src_lnk.exists():
                            os.link(src_lnk, target)
                    elif m.isreg():
                        target.parent.mkdir(parents=True, exist_ok=True)
                        with tf.extractfile(m) as src_f, target.open("wb") as out_f:
                            shutil.copyfileobj(src_f, out_f)
                        os.chmod(target, m.mode & 0o777)
                        extracted.append(m.name)
        except tarfile.TarError:
            continue
    return extracted


def fetch_latest_minirootfs(branch: str, cache_dir: pathlib.Path) -> tuple[pathlib.Path, str, str]:
    rel_url = f"{ALPINE_CDN}/{branch}/releases/riscv64/latest-releases.yaml"
    rel_yaml = urllib.request.urlopen(rel_url, timeout=30).read().decode("utf-8")
    blocks = rel_yaml.split("\n-\n")
    for blk in blocks:
        if "flavor: alpine-minirootfs" in blk:
            m_file = re.search(r"file:\s*(\S+)", blk)
            m_sha = re.search(r"sha256:\s*([0-9a-f]{64})", blk)
            m_ver = re.search(r"version:\s*(\S+)", blk)
            if m_file and m_sha and m_ver:
                fname = m_file.group(1)
                sha = m_sha.group(1)
                ver = m_ver.group(1)
                url = f"{ALPINE_CDN}/{branch}/releases/riscv64/{fname}"
                path = download_cached(url, cache_dir / fname, sha)
                return path, ver, sha
    raise RuntimeError(f"Could not find alpine-minirootfs in {rel_url}")


def compile_4isa_benchmarks(
    zig_exe: pathlib.Path,
    src_dir: pathlib.Path,
    vendor_root: pathlib.Path,
    out_bench_dir: pathlib.Path,
) -> dict[str, dict[str, Any]]:
    out_bench_dir.mkdir(parents=True, exist_ok=True)
    cm_vendor = vendor_root / "coremark"
    dh_vendor = vendor_root / "dhrystone"
    if not (cm_vendor / "core_main.c").is_file() or not (dh_vendor / "dhrystone.c").is_file():
        raise RuntimeError(f"Missing vendor CoreMark/Dhrystone sources under {vendor_root}")

    zig_cache = out_bench_dir.parent / ".zig_cache"
    zig_cache.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["ZIG_GLOBAL_CACHE_DIR"] = str(zig_cache / "global")
    env["ZIG_LOCAL_CACHE_DIR"] = str(zig_cache / "local")

    built: dict[str, dict[str, Any]] = {}

    for isa, triple, extra_arch_flags in ISA_TARGETS:
        # 1. CoreMark 1.0
        cm_out = out_bench_dir / f"coremark_linux_{isa}.elf"
        cm_cmd = [
            str(zig_exe), "cc",
            "-target", triple,
            "-static", "-O2", "-s",
            f"-DTARGET_ISA_NAME=\"{isa}\"",
            "-DITERATIONS=1",
            "-DTOTAL_DATA_SIZE=2000",
            f"-I{src_dir}",
            f"-I{cm_vendor}",
            *extra_arch_flags,
            str(src_dir / "coremark_linux_portme.c"),
            str(cm_vendor / "core_list_join.c"),
            str(cm_vendor / "core_main.c"),
            str(cm_vendor / "core_matrix.c"),
            str(cm_vendor / "core_state.c"),
            str(cm_vendor / "core_util.c"),
            "-o", str(cm_out),
        ]
        subprocess.run(cm_cmd, env=env, check=True)
        built[cm_out.name] = {"isa": isa, "kind": "coremark", "bytes": cm_out.stat().st_size, "sha256": sha256_file(cm_out)}
        print(f"[cc] {cm_out.name} ({cm_out.stat().st_size} bytes)", flush=True)

        # 2. Dhrystone 2.2
        dh_out = out_bench_dir / f"dhrystone_linux_{isa}.elf"
        dh_cmd = [
            str(zig_exe), "cc",
            "-target", triple,
            "-static", "-O2", "-s",
            "-std=gnu89",
            "-Wno-implicit-int",
            "-Wno-implicit-function-declaration",
            "-Wno-return-mismatch",
            "-Wno-return-type",
            "-Wno-gcc-compat",
            "-Wno-deprecated-non-prototype",
            "-DMSC_CLOCK",
            f"-DTARGET_ISA_NAME=\"{isa}\"",
            f"-I{src_dir / 'dhry_linux_inc'}",
            f"-I{dh_vendor}",
            *extra_arch_flags,
            str(src_dir / "dhrystone_linux_main.c"),
            str(dh_vendor / "dhrystone.c"),
            "-o", str(dh_out),
        ]
        # Compile dhrystone_main.c with -Dmain=dhrystone_main into an object first
        dh_main_obj = zig_cache / f"dhrystone_main_{isa}.o"
        subprocess.run([
            str(zig_exe), "cc",
            "-target", triple,
            "-O2", "-std=gnu89",
            "-Wno-implicit-int",
            "-Wno-implicit-function-declaration",
            "-Wno-return-mismatch",
            "-Wno-return-type",
            "-Wno-gcc-compat",
            "-Wno-deprecated-non-prototype",
            "-DMSC_CLOCK",
            "-Dmain=dhrystone_main",
            f"-I{src_dir / 'dhry_linux_inc'}",
            f"-I{dh_vendor}",
            *extra_arch_flags,
            "-c", str(dh_vendor / "dhrystone_main.c"),
            "-o", str(dh_main_obj),
        ], env=env, check=True)
        subprocess.run(dh_cmd + [str(dh_main_obj)], env=env, check=True)
        built[dh_out.name] = {"isa": isa, "kind": "dhrystone", "bytes": dh_out.stat().st_size, "sha256": sha256_file(dh_out)}
        print(f"[cc] {dh_out.name} ({dh_out.stat().st_size} bytes)", flush=True)

        # 3. Nested-JIT (RWX + live SMC inline-cache patching)
        jit_out = out_bench_dir / f"nested_jit_linux_{isa}.elf"
        jit_cmd = [
            str(zig_exe), "cc",
            "-target", triple,
            "-static", "-O2", "-s",
            f"-DTARGET_ISA_NAME=\"{isa}\"",
            *extra_arch_flags,
            str(src_dir / "nested_jit_linux.c"),
            "-o", str(jit_out),
        ]
        subprocess.run(jit_cmd, env=env, check=True)
        built[jit_out.name] = {"isa": isa, "kind": "nested_jit", "bytes": jit_out.stat().st_size, "sha256": sha256_file(jit_out)}
        print(f"[cc] {jit_out.name} ({jit_out.stat().st_size} bytes)", flush=True)

    return built


def pack_cpio_gz(rootfs_dir: pathlib.Path, out_cpio_gz: pathlib.Path) -> None:
    """Create a Linux newc (SVR4) initramfs cpio.gz with root/root ownership."""
    out_cpio_gz.parent.mkdir(parents=True, exist_ok=True)
    # Build deterministic sorted relative path list
    entries: list[str] = ["."]
    for root, dirs, files in os.walk(rootfs_dir):
        dirs.sort()
        files.sort()
        rel_root = os.path.relpath(root, rootfs_dir)
        for d in dirs:
            entries.append(d if rel_root == "." else f"{rel_root}/{d}")
        for f in files:
            entries.append(f if rel_root == "." else f"{rel_root}/{f}")

    # Pure-Python SVR4 newc cpio writer so ownership is always uid=0/gid=0 and
    # works identically on macOS and Linux without BSD vs GNU cpio flag quirks!
    ino = 1
    buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=buf, compresslevel=6, mtime=0) as gz:
        def write_entry(name: str, mode: int, data: bytes, nlink: int = 1) -> None:
            nonlocal ino
            name_b = name.encode("utf-8") + b"\x00"
            hdr = (
                f"070701"
                f"{ino:08X}"
                f"{mode:08X}"
                f"{0:08X}"       # uid 0
                f"{0:08X}"       # gid 0
                f"{nlink:08X}"
                f"{0:08X}"       # mtime 0
                f"{len(data):08X}"
                f"{0:08X}"       # devmajor
                f"{0:08X}"       # devminor
                f"{0:08X}"       # rdevmajor
                f"{0:08X}"       # rdevminor
                f"{len(name_b):08X}"
                f"{0:08X}"       # check
            ).encode("ascii")
            ino += 1
            gz.write(hdr)
            gz.write(name_b)
            pad_hdr = (4 - ((len(hdr) + len(name_b)) % 4)) % 4
            if pad_hdr:
                gz.write(b"\x00" * pad_hdr)
            if data:
                gz.write(data)
                pad_dat = (4 - (len(data) % 4)) % 4
                if pad_dat:
                    gz.write(b"\x00" * pad_dat)

        for rel in entries:
            if rel == ".":
                continue
            full = rootfs_dir / rel
            st = os.lstat(full)
            if stat.S_ISLNK(st.st_mode):
                link_target = os.readlink(full).encode("utf-8")
                write_entry(rel, stat.S_IFLNK | 0o777, link_target, 1)
            elif stat.S_ISDIR(st.st_mode):
                write_entry(rel, stat.S_IFDIR | (st.st_mode & 0o777), b"", 2)
            elif stat.S_ISREG(st.st_mode):
                write_entry(rel, stat.S_IFREG | (st.st_mode & 0o777), full.read_bytes(), 1)

        write_entry("TRAILER!!!", 0, b"", 1)

    out_cpio_gz.write_bytes(buf.getvalue())


def main() -> int:
    parser = argparse.ArgumentParser(description="Build W4 Alpine Linux riscv64 + QEMU TCG Staging Kit")
    parser.add_argument("--alpine-branch", default="v3.23", help="Alpine release branch (default: v3.23; Linux 6.18 LTS + QEMU 10.1.5)")
    parser.add_argument("--work-dir", default=str(pathlib.Path(__file__).resolve().parent))
    parser.add_argument("--repo-root", default="/Users/flare/MosaicRV", help="Read-only MosaicRV repo for vendor CoreMark/Dhrystone")
    parser.add_argument("--zig-bin", default="", help="Optional path to zig executable")
    args = parser.parse_args()

    work_dir = pathlib.Path(args.work_dir).resolve()
    cache_dir = work_dir / "cache"
    src_dir = work_dir / "src"
    out_dir = work_dir / "out"
    rootfs_dir = work_dir / "work_rootfs"
    kernel_extract_dir = work_dir / "work_kernel"
    bench_out_dir = out_dir / "benchmarks"
    repo_stage_dir = work_dir / "repo_stage"

    cache_dir.mkdir(parents=True, exist_ok=True)
    out_dir.mkdir(parents=True, exist_ok=True)

    # Locate unmodified vendor CoreMark 1.0 & Dhrystone 2.2
    vendor_root = pathlib.Path(args.repo_root) / "tests" / "benchmarks" / "vendor"
    if not (vendor_root / "coremark" / "core_main.c").is_file():
        vendor_root = src_dir / "vendor"
    if not (vendor_root / "coremark" / "core_main.c").is_file():
        raise RuntimeError("Cannot locate unmodified vendor CoreMark/Dhrystone sources")

    # 1. Fetch Alpine minirootfs & APKINDEX
    branch = args.alpine_branch
    minirootfs_tar, alpine_ver, minirootfs_sha = fetch_latest_minirootfs(branch, cache_dir)
    print(f"[alpine] branch={branch} version={alpine_ver} minirootfs={minirootfs_tar.name}", flush=True)

    apk_index: dict[str, dict[str, Any]] = {}
    for repo in ("main", "community"):
        idx_path = cache_dir / f"APKINDEX_{branch}_{repo}.tar.gz"
        download_cached(f"{ALPINE_CDN}/{branch}/{repo}/riscv64/APKINDEX.tar.gz", idx_path)
        apk_index.update(parse_apkindex(idx_path, repo))

    # 2. Download & extract linux-lts kernel APK
    k_info = apk_index["linux-lts"]
    k_fname = f"linux-lts-{k_info['version']}.apk"
    k_apk = download_cached(
        f"{ALPINE_CDN}/{branch}/{k_info['repo']}/riscv64/{k_fname}",
        cache_dir / k_fname,
    )
    if kernel_extract_dir.exists():
        shutil.rmtree(kernel_extract_dir)
    kernel_extract_dir.mkdir(parents=True)
    extract_apk_data_tar(k_apk, kernel_extract_dir)
    vmlinuz_src = kernel_extract_dir / "boot" / "vmlinuz-lts"
    if not vmlinuz_src.is_file():
        raise RuntimeError(f"vmlinuz-lts not found inside {k_fname}")
    vmlinuz_out = out_dir / "vmlinuz-lts"
    shutil.copy2(vmlinuz_src, vmlinuz_out)
    # Also emit uncompressed RISC-V Image if vmlinuz-lts is gzip-compressed
    raw_k = vmlinuz_out.read_bytes()
    image_out = out_dir / "Image"
    if raw_k[:2] == b"\x1f\x8b":
        image_out.write_bytes(gzip.decompress(raw_k))
    else:
        shutil.copy2(vmlinuz_out, image_out)
    print(
        f"[kernel] linux-lts {k_info['version']}: vmlinuz-lts={vmlinuz_out.stat().st_size}B "
        f"Image={image_out.stat().st_size}B",
        flush=True,
    )

    # 3. Extract Alpine minirootfs
    if rootfs_dir.exists():
        shutil.rmtree(rootfs_dir)
    rootfs_dir.mkdir(parents=True)
    with tarfile.open(minirootfs_tar, "r:gz") as tf:
        for m in tf.getmembers():
            if m.isdev() or m.isfifo():
                continue
            target = rootfs_dir / m.name.lstrip("./")
            if m.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif m.issym():
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.exists() or target.is_symlink():
                    target.unlink()
                os.symlink(m.linkname, target)
            elif m.islnk():
                target.parent.mkdir(parents=True, exist_ok=True)
                src_lnk = rootfs_dir / m.linkname.lstrip("./")
                if target.exists() or target.is_symlink():
                    target.unlink()
                if src_lnk.exists():
                    os.link(src_lnk, target)
            elif m.isreg():
                target.parent.mkdir(parents=True, exist_ok=True)
                with tf.extractfile(m) as src_f, target.open("wb") as out_f:
                    shutil.copyfileobj(src_f, out_f)
                os.chmod(target, m.mode & 0o777)

    # Determine already-installed packages inside minirootfs
    preinstalled: set[str] = set()
    installed_db = rootfs_dir / "lib" / "apk" / "db" / "installed"
    if installed_db.is_file():
        for line in installed_db.read_text(encoding="utf-8", errors="replace").splitlines():
            if line.startswith("P:"):
                preinstalled.add(line[2:].strip())
            elif line.startswith("p:"):
                for tok in line[2:].split():
                    preinstalled.add(strip_version_constraint(tok))

    # 4. Resolve & install qemu-arm, qemu-aarch64, qemu-x86_64 (+ transitive deps)
    want_pkgs = ["qemu-arm", "qemu-aarch64", "qemu-x86_64"]
    resolved_pkgs = resolve_apk_deps(want_pkgs, apk_index, preinstalled)
    installed_apk_summary: list[dict[str, Any]] = []
    for pinfo in resolved_pkgs:
        fname = f"{pinfo['name']}-{pinfo['version']}.apk"
        apk_path = download_cached(
            f"{ALPINE_CDN}/{branch}/{pinfo['repo']}/riscv64/{fname}",
            cache_dir / fname,
        )
        files = extract_apk_data_tar(apk_path, rootfs_dir)
        installed_apk_summary.append({
            "name": pinfo["name"],
            "version": pinfo["version"],
            "repo": pinfo["repo"],
            "apk_bytes": apk_path.stat().st_size,
            "deps": pinfo["deps"],
            "files": files,
        })
        print(f"[apk] installed {pinfo['name']}-{pinfo['version']} ({len(files)} files, deps={pinfo['deps']})", flush=True)

    # 5. Compile all 12 static musl Linux ELF binaries across 4 ISAs
    zig_exe = ensure_zig(cache_dir, args.zig_bin or None)
    print(f"[zig] using {zig_exe}", flush=True)
    built_elfs = compile_4isa_benchmarks(zig_exe, src_dir, vendor_root, bench_out_dir)

    # Copy ELFs + runner + /init into rootfs
    dst_bench = rootfs_dir / "root" / "benchmarks"
    dst_bench.mkdir(parents=True, exist_ok=True)
    for elf_name in sorted(built_elfs.keys()):
        shutil.copy2(bench_out_dir / elf_name, dst_bench / elf_name)
        os.chmod(dst_bench / elf_name, 0o755)

    runner_path = rootfs_dir / "root" / "run_qemu_4isa_bench.sh"
    runner_path.write_text(BENCH_RUNNER_SCRIPT, encoding="utf-8")
    os.chmod(runner_path, 0o755)

    init_path = rootfs_dir / "init"
    init_path.write_text(INIT_SCRIPT, encoding="utf-8")
    os.chmod(init_path, 0o755)

    # 6. Pack initramfs_alpine_qemu_rv64.cpio.gz
    initramfs_out = out_dir / "initramfs_alpine_qemu_rv64.cpio.gz"
    pack_cpio_gz(rootfs_dir, initramfs_out)
    print(f"[initramfs] {initramfs_out} ({initramfs_out.stat().st_size} bytes)", flush=True)

    # 7. Compile w4_vcu1525_ddr4.dts -> .dtb using dtc if present
    dts_path = work_dir / "w4_vcu1525_ddr4.dts"
    dtb_out = out_dir / "w4_vcu1525_ddr4.dtb"
    dtc_bin = shutil.which("dtc")
    dtc_ok = False
    if dtc_bin and dts_path.is_file():
        subprocess.run([dtc_bin, "-I", "dts", "-O", "dtb", "-o", str(dtb_out), str(dts_path)], check=True)
        dtc_ok = True
        print(f"[dtc] compiled {dtb_out} ({dtb_out.stat().st_size} bytes)", flush=True)

    # 8. Populate lightweight git-committable repo_stage/ (NO giant kernel/initramfs/zig blobs!)
    if repo_stage_dir.exists():
        shutil.rmtree(repo_stage_dir)
    (repo_stage_dir / "src" / "dhry_linux_inc").mkdir(parents=True, exist_ok=True)
    (repo_stage_dir / "benchmarks").mkdir(parents=True, exist_ok=True)

    for rel in [
        "build_alpine_qemu_kit.py",
        "w4_vcu1525_ddr4.dts",
        "README.md",
        "src/core_portme.h",
        "src/coremark_linux_portme.c",
        "src/dhrystone_linux_main.c",
        "src/nested_jit_linux.c",
        "src/dhry_linux_inc/alloca.h",
        "src/dhry_linux_inc/util.h",
    ]:
        src_f = work_dir / rel
        if src_f.is_file():
            dst_f = repo_stage_dir / rel
            dst_f.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src_f, dst_f)

    for elf_name in sorted(built_elfs.keys()):
        shutil.copy2(bench_out_dir / elf_name, repo_stage_dir / "benchmarks" / elf_name)

    if dtb_out.is_file():
        shutil.copy2(dtb_out, repo_stage_dir / "w4_vcu1525_ddr4.dtb")

    manifest = {
        "alpine_branch": branch,
        "alpine_version": alpine_ver,
        "minirootfs_file": minirootfs_tar.name,
        "minirootfs_sha256": minirootfs_sha,
        "kernel_pkg": f"linux-lts-{k_info['version']}",
        "vmlinuz_bytes": vmlinuz_out.stat().st_size,
        "vmlinuz_sha256": sha256_file(vmlinuz_out),
        "image_bytes": image_out.stat().st_size,
        "image_sha256": sha256_file(image_out),
        "initramfs_bytes": initramfs_out.stat().st_size,
        "initramfs_sha256": sha256_file(initramfs_out),
        "dtc_compiled": dtc_ok,
        "dtb_bytes": dtb_out.stat().st_size if dtb_out.is_file() else 0,
        "installed_apks": installed_apk_summary,
        "benchmarks": built_elfs,
    }
    (out_dir / "kit_manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    (repo_stage_dir / "kit_manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print("[done] Alpine riscv64 + QEMU TCG kit built successfully!", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
