#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Wave 17 5-Workload Multi-ISA Stress Suite: Build & Golden Verification Driver.

Builds and verifies all 5 freestanding C99 stress workloads:
  1. spec_like   (MCF-style graph walk + AST parser + hash/bsearch + 16x16 int matmul)
  2. tar_gz_xz   (POSIX ustar 512B + GZIP/DEFLATE LZ77 + XZ/LZMA2 + CRC32/CRC64-ECMA)
  3. lzma_7zip   (Adaptive 11-bit binary range coder + 4B hash-chain LZ77)
  4. mem_corners (Unaligned 8B/64B/4KB crossers + STLF + 4KB/64KB aliasing + Tile-L0 + atomics)
  5. net_switch  (L2/VLAN/IPv4/TCP-UDP parser + LPM Trie + XDP ACL VM + QoS WRR + CRC32)

Golden Oracles (strict Spike + V8):
  - Native RV64GC+B (`-march=rv64gc_zba_zbb_zbs -mno-strict-align -O2`): verified on `spike`
  - Standard W3C `.wasm` (`clang --target=wasm32 -mcpu=mvp -O2`): verified on `node` (V8)
  - Asserts 100% bit-exact 64-bit signature parity between Spike RV64 and Node.js V8!
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import subprocess
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[2]
PORT_DIR = REPO_ROOT / "tests" / "benchmarks" / "port"
BUILD_DIR = REPO_ROOT / "build" / "wave17_stress"

sys.path.insert(0, str(REPO_ROOT / "tools" / "chimera"))
import build_wasm_std_benchmarks as bmod  # noqa: E402
import emit_wasm_std_chimera_header as emod  # noqa: E402
import emit_wasm_std_sw_header as smod  # noqa: E402

RISCV_GCC = os.environ.get("RISCV_GCC", "/opt/homebrew/bin/riscv64-elf-gcc")
RISCV_OBJDUMP = os.environ.get("RISCV_OBJDUMP", "/opt/homebrew/bin/riscv64-elf-objdump")
SPIKE = os.environ.get(
    "SPIKE_BIN",
    str(pathlib.Path.home() / "mosaic-ref" / "install" / "bin" / "spike"),
)
WASM_CLANG = os.environ.get("WASM_CLANG", "/usr/bin/clang")
NODE = os.environ.get("NODE_BIN", "node")

WASM_LINEAR_PAGES = 8  # 512 KiB linear memory (fits 384 KiB mem_corners 6x64KiB arena)
WASM_LINEAR_BYTES = WASM_LINEAR_PAGES * 65536

WORKLOADS = [
    {"id": 1, "name": "spec_like",   "src": "wl_spec_like.c",   "tag": 0x5731375F53504543},
    {"id": 2, "name": "tar_gz_xz",   "src": "wl_tar_gz_xz.c",   "tag": 0x5731375F54475A58},
    {"id": 3, "name": "lzma_7zip",   "src": "wl_lzma_7zip.c",   "tag": 0x5731375F4C5A4D41},
    {"id": 4, "name": "mem_corners", "src": "wl_mem_corners.c", "tag": 0x5731375F4D454D43},
    {"id": 5, "name": "net_switch",  "src": "wl_net_switch.c",  "tag": 0x5731375F4E455453},
]


def run_cmd(cmd: list[str], cwd: pathlib.Path = REPO_ROOT) -> subprocess.CompletedProcess:
    proc = subprocess.run(
        cmd, cwd=str(cwd), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
    )
    if proc.returncode != 0:
        raise RuntimeError(f"Command failed (rc={proc.returncode}): {' '.join(cmd)}\n{proc.stdout}")
    return proc


def sha256_file(p: pathlib.Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def build_rv64_elf(wl: dict) -> pathlib.Path:
    name = wl["name"]
    sub = BUILD_DIR / "rv64" / name
    sub.mkdir(parents=True, exist_ok=True)
    elf = BUILD_DIR / "rv64" / f"{name}_rv64gcb.elf"

    # RV64GC + Zba/Zbb/Zbs (B) with RVA23 Zicclsm hardware unaligned access (-mno-strict-align)
    march = "rv64gc_zba_zbb_zbs"
    mabi = "lp64d"
    cflags = [
        "-O2", "-std=c99",
        f"-march={march}", f"-mabi={mabi}",
        "-mcmodel=medany", "-mno-relax", "-mno-strict-align",
        "-ffreestanding", "-fno-builtin", "-nostdlib",
        "-ffunction-sections", "-fdata-sections",
        "-Wall", "-Wextra", "-Werror",
        f"-DWAVE17_WL_ID={wl['id']}",
        f"-I{PORT_DIR}", f"-I{SCRIPT_DIR}",
    ]

    obj_start = sub / "00_start.o"
    obj_wl = sub / f"01_{name}.o"
    obj_hr = sub / "02_rv64_harness.o"

    run_cmd([RISCV_GCC] + cflags + ["-c", str(PORT_DIR / "start.S"), "-o", str(obj_start)])
    run_cmd([RISCV_GCC] + cflags + ["-c", str(SCRIPT_DIR / wl["src"]), "-o", str(obj_wl)])
    run_cmd([RISCV_GCC] + cflags + ["-c", str(SCRIPT_DIR / "rv64_harness.c"), "-o", str(obj_hr)])

    run_cmd([
        RISCV_GCC, f"-march={march}", f"-mabi={mabi}",
        "-mcmodel=medany", "-mno-relax", "-nostdlib",
        "-Wl,--gc-sections", "-Wl,--build-id=none",
        f"-T{PORT_DIR / 'bench.ld'}",
        str(obj_start), str(obj_wl), str(obj_hr),
        "-o", str(elf),
    ])
    return elf


def verify_spike(wl: dict, elf: pathlib.Path) -> dict:
    sig_file = BUILD_DIR / "rv64" / f"{wl['name']}.spike.sig"
    if sig_file.exists():
        sig_file.unlink()
    run_cmd([
        SPIKE,
        "--isa=rv64gc_zba_zbb_zbs_zicntr_zihpm",
        "--pc=0x80000000",
        "-m0x80000000:0x200000",
        f"+signature={sig_file}",
        "+signature-granularity=8",
        str(elf),
    ])
    lines = [ln.strip() for ln in sig_file.read_text(encoding="utf-8").splitlines() if ln.strip()]
    if len(lines) != 4:
        raise RuntimeError(f"Spike signature count mismatch for {wl['name']}: {lines}")
    words = [int(x, 16) for x in lines]
    if words[0] != wl["tag"] or words[1] == 0 or words[2] != ((wl["id"] << 32) | 1) or words[3] != 0x5741564531374F4B:
        raise RuntimeError(f"Spike golden check failed for {wl['name']}: {[hex(w) for w in words]}")
    return {
        "elf": str(elf),
        "elf_bytes": elf.stat().st_size,
        "elf_sha256": sha256_file(elf),
        "sig_u64": f"0x{words[1]:016x}",
        "sig_words": [f"0x{w:016x}" for w in words],
    }


def build_wasm(wl: dict) -> tuple[pathlib.Path, dict]:
    name = wl["name"]
    sub = BUILD_DIR / "wasm" / name
    sub.mkdir(parents=True, exist_ok=True)
    wasm_path = BUILD_DIR / "wasm" / f"{name}_w3c.wasm"

    cflags = [
        "--target=wasm32", "-mcpu=mvp", "-O2", "-std=c99",
        "-ffreestanding", "-fno-builtin", "-nostdlib",
        "-Wall", "-Wextra", "-Werror",
        f"-DWAVE17_WL_ID={wl['id']}",
        f"-I{SCRIPT_DIR}",
    ]
    obj_wl = sub / f"00_{name}.o"
    obj_hr = sub / "01_wasm_harness.o"
    run_cmd([WASM_CLANG] + cflags + ["-c", str(SCRIPT_DIR / wl["src"]), "-o", str(obj_wl)])
    run_cmd([WASM_CLANG] + cflags + ["-c", str(SCRIPT_DIR / "wasm_harness.c"), "-o", str(obj_hr)])

    bmod.LINEAR_MEM_PAGES = WASM_LINEAR_PAGES
    bmod.LINEAR_MEM_BYTES = WASM_LINEAR_BYTES
    wasm_bytes = bmod.link_wasm_objects([obj_wl, obj_hr], exports=["run_workload"])
    wasm_path.write_bytes(wasm_bytes)
    stats = bmod.analyze_wasm_opcodes(wasm_bytes)
    return wasm_path, stats


def verify_node_v8(wasm_path: pathlib.Path, expected_sig_hex: str) -> dict:
    js = r"""
const fs = require('fs');
const { performance } = require('perf_hooks');
const bytes = fs.readFileSync(process.argv[1]);
if (!WebAssembly.validate(bytes)) throw new Error('W3C WebAssembly.validate() FAILED');
const t0 = performance.now();
const mod = new WebAssembly.Module(bytes);
const inst = new WebAssembly.Instance(mod);
const t1 = performance.now();
const sig = BigInt.asUintN(64, inst.exports.run_workload());
const t2 = performance.now();
// Warm determinism check (10 runs)
const t3 = performance.now();
for (let i = 0; i < 10; i++) {
  const s2 = BigInt.asUintN(64, inst.exports.run_workload());
  if (s2 !== sig) throw new Error('Non-deterministic Wasm signature on warm run!');
}
const t4 = performance.now();
console.log(JSON.stringify({
  valid_w3c: true,
  sig_u64: '0x' + sig.toString(16).padStart(16, '0'),
  cold_inst_ms: +(t1 - t0).toFixed(4),
  cold_run_ms: +(t2 - t1).toFixed(4),
  warm_run_us: +(((t4 - t3) * 1000.0) / 10.0).toFixed(3),
  node_version: process.version,
  v8_version: process.versions.v8,
}));
"""
    proc = run_cmd([NODE, "-e", js, str(wasm_path)])
    res = json.loads(proc.stdout)
    if res["sig_u64"].lower() != expected_sig_hex.lower():
        raise RuntimeError(
            f"Spike vs Node.js V8 signature mismatch on {wasm_path.name}: "
            f"V8={res['sig_u64']} != Spike={expected_sig_hex}"
        )
    return res


def emit_wasm_stress_header(wasm_paths: dict[str, pathlib.Path], golden_sigs: dict[str, str]) -> pathlib.Path:
    hdr_path = BUILD_DIR / "wasm_stress_data.h"
    hw = emod.lower_pack_with_std_fixes()

    lines: list[str] = [
        "// SPDX-License-Identifier: Apache-2.0",
        "// AUTO-GENERATED by sim/benchmarks/wave17_stress/build_and_verify.py",
        "#pragma once",
        "#include <cstdint>",
        "#include <string>",
        "#include <unordered_map>",
        "#include <vector>",
        "",
        "namespace wasm_stress_chimera {",
        f"constexpr uint64_t kLinmemLimit = {WASM_LINEAR_BYTES}ULL;",
        f"constexpr uint64_t kManifestSw0 = 0x{hw['manifest']['sw0']:016X}ULL;",
        f"constexpr uint64_t kManifestSw1 = 0x{hw['manifest']['sw1']:016X}ULL;",
        f"constexpr uint64_t kManifestSw2 = 0x{hw['manifest']['sw2']:016X}ULL;",
        f"constexpr uint64_t kManifestSw3 = 0x{hw['manifest']['sw3']:016X}ULL;",
        f"constexpr uint64_t kLutCtrlWord = 0x{hw['lut_ctrl_word']:016X}ULL;",
        "",
        "struct LutEntry { uint16_t idx; uint64_t sw0, sw1, sw2; };",
        "struct CamEntry { uint16_t idx; uint64_t mask, pat, ctrl, desc, imm; };",
        "struct TplEntry { uint16_t idx; uint64_t word; };",
        "struct CfNode { uint32_t pc; uint8_t kind; uint32_t cont_pc; int32_t else_pc; int32_t end_pc; };",
        "struct BrTableInfo { uint32_t pc; uint32_t insn_bytes; std::vector<uint32_t> targets; };",
        "struct WasmFunc {",
        "  uint32_t n_params = 0, n_locals = 0, n_results = 0, code_base = 0;",
        "  std::vector<uint8_t> code;",
        "  std::unordered_map<uint32_t, CfNode> cf;",
        "  std::unordered_map<uint32_t, BrTableInfo> br_tables;",
        "};",
        "struct StressWasmModule {",
        "  std::string name;",
        "  uint64_t expected_sig = 0;",
        "  uint32_t global0_init = 0x4000u;",
        "  std::unordered_map<std::string, uint32_t> exports;",
        "  std::vector<uint32_t> table_funcs;",
        "  std::vector<uint8_t> init_mem;",
        "  std::vector<WasmFunc> funcs;",
        "};",
        "",
        "inline const std::vector<LutEntry>& GetLutEntries() {",
        "  static const std::vector<LutEntry> v = {",
    ]
    for idx, sw0, sw1, sw2 in hw["lut_entries"]:
        lines.append(f"    {{{idx}u, 0x{sw0:016X}ULL, 0x{sw1:016X}ULL, 0x{sw2:016X}ULL}},")
    lines += [
        "  };",
        "  return v;",
        "}",
        "inline const std::vector<CamEntry>& GetCamEntries() {",
        "  static const std::vector<CamEntry> v = {",
    ]
    for idx, mask, pat, ctrl, desc, imm in hw["cam_entries"]:
        lines.append(
            f"    {{{idx}u, 0x{mask:016X}ULL, 0x{pat:016X}ULL, 0x{ctrl:016X}ULL, "
            f"0x{desc:016X}ULL, 0x{imm:016X}ULL}},"
        )
    lines += [
        "  };",
        "  return v;",
        "}",
        "inline const std::vector<uint64_t>& GetParseVmProg() {",
        "  static const std::vector<uint64_t> v = {",
    ]
    for insn in hw["parsevm_prog"]:
        lines.append(f"    0x{insn:016X}ULL,")
    lines += [
        "  };",
        "  return v;",
        "}",
        "inline const std::vector<TplEntry>& GetTplEntries() {",
        "  static const std::vector<TplEntry> v = {",
    ]
    for idx, word in hw["tpl_words"]:
        lines.append(f"    {{{idx}u, 0x{word:016X}ULL}},")
    lines += ["  };", "  return v;", "}", ""]

    max_locals_all = 0
    for wl in WORKLOADS:
        name = wl["name"]
        mod = smod.parse_wasm_module(wasm_paths[name])
        exp_sig = int(golden_sigs[name], 16)
        lines.append(f"inline const StressWasmModule& Get_{name}() {{")
        lines.append("  static const StressWasmModule m = []() {")
        lines.append("    StressWasmModule mod;")
        lines.append(f'    mod.name = "{name}";')
        lines.append(f"    mod.expected_sig = 0x{exp_sig:016X}ULL;")
        lines.append(f"    mod.global0_init = {mod['globals_init'][0]}u;")
        for ename, eidx in sorted(mod["exports"].items()):
            lines.append(f'    mod.exports["{ename}"] = {eidx}u;')
        lines.append(f"    mod.init_mem.assign({WASM_LINEAR_BYTES}u, 0);")
        for addr, chunk in mod["data_segs"]:
            hex_b = ", ".join(f"0x{b:02X}" for b in chunk)
            lines.append(f"    {{ static const uint8_t seg[] = {{{hex_b}}};")
            lines.append(f"      for (size_t i = 0; i < {len(chunk)}u; ++i) mod.init_mem[{addr}u + i] = seg[i]; }}")
        lines.append(f"    mod.funcs.resize({len(mod['funcs'])}u);")
        code_cursor = 0
        for fi, f in enumerate(mod["funcs"]):
            max_locals_all = max(max_locals_all, f["n_locals"])
            cf_nodes, br_tables = emod.parse_cf_and_brtables(f["code"])
            hex_c = ", ".join(f"0x{b:02X}" for b in f["code"])
            lines.append(f"    {{ auto& fn = mod.funcs[{fi}];")
            lines.append(
                f"      fn.n_params = {f['n_params']}u; fn.n_locals = {f['n_locals']}u; "
                f"fn.n_results = {f['n_results']}u; fn.code_base = {code_cursor}u;"
            )
            code_cursor = (code_cursor + len(f["code"]) + 15) & ~15
            lines.append(f"      static const uint8_t code_{fi}[] = {{{hex_c}}};")
            lines.append(f"      fn.code.assign(code_{fi}, code_{fi} + {len(f['code'])}u);")
            for pc, kind, cont_pc, else_pc, end_pc in cf_nodes:
                lines.append(f"      fn.cf[{pc}u] = CfNode{{{pc}u, {kind}u, {cont_pc}u, {else_pc}, {end_pc}}};")
            for pc, tot_b, targets in br_tables:
                t_str = ", ".join(f"{t}u" for t in targets)
                lines.append(f"      fn.br_tables[{pc}u] = BrTableInfo{{{pc}u, {tot_b}u, {{{t_str}}}}};")
            lines.append("    }")
        lines.append("    return mod;")
        lines.append("  }();")
        lines.append("  return m;")
        lines.append("}")
        lines.append("")

    lines.append("}  // namespace wasm_stress_chimera")
    hdr_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"[emit] {hdr_path} ({hdr_path.stat().st_size} bytes, max_wasm_locals={max_locals_all})")
    return hdr_path


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--golden-only", action="store_true", help="Only build and verify Spike + Node V8 golden")
    _args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    golden: dict[str, dict] = {"workloads": {}}
    wasm_paths: dict[str, pathlib.Path] = {}
    golden_sigs: dict[str, str] = {}
    all_wasm_ops: set[str] = set()

    for wl in WORKLOADS:
        name = wl["name"]
        elf = build_rv64_elf(wl)
        sp = verify_spike(wl, elf)
        wasm_p, wstats = build_wasm(wl)
        v8 = verify_node_v8(wasm_p, sp["sig_u64"])
        wasm_paths[name] = wasm_p
        golden_sigs[name] = sp["sig_u64"]
        all_wasm_ops.update(wstats["opcodes_hex"])
        golden["workloads"][name] = {
            "id": wl["id"],
            "golden_sig": sp["sig_u64"],
            "rv64_spike": sp,
            "wasm_stats": wstats,
            "wasm_node_v8": v8,
        }
        print(
            f"[MATCH] {name:12s}: sig={sp['sig_u64']} | "
            f"RV64={sp['elf_bytes']:6d}B (Spike OK) | "
            f"Wasm={wstats['wasm_bytes']:5d}B ({wstats['n_functions']} fns, "
            f"{wstats['static_op_count']} ops, Node V8 OK, warm={v8['warm_run_us']}us)"
        )

    print(f"[wasm] Union of distinct opcodes ({len(all_wasm_ops)}): {' '.join(sorted(all_wasm_ops))}")
    emit_wasm_stress_header(wasm_paths, golden_sigs)
    golden_path = BUILD_DIR / "golden_manifest.json"
    golden_path.write_text(json.dumps(golden, indent=2) + "\n", encoding="utf-8")
    print(f"[done] Wrote {golden_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
