#!/usr/bin/env python3
"""Generate the build manifest and the generated SystemVerilog config package.

    python3 tools/gen_manifest.py --profile p0

Produces, under ``build/<profile>/``:

* ``manifest.json``   — profile, ISA string, misa, memory map, CSR inventory,
                        input hashes and tool versions. This is the single file the
                        DUT build, the compiler flags and the reference model all
                        quote, so they cannot drift apart.
* ``rtl/mosaic_cfg_pkg.svh`` — synthesisable ``localparam`` constants derived
                        from exactly the same inputs.
* ``rtl/mosaic_csr_pkg.svh`` — the CSR implementation table: one address, reset
                        value, write mask and write-legality flag per CSR, decoded
                        from config/csr/mode_m.json. The CSR file includes it and
                        carries no second copy of any of those numbers.
* ``rtl/filelist.f``         — the ordered source list handed to Verilator/Yosys.

If the configuration does not check out, **no** manifest is written and the exit
status is non-zero. A failed configuration must never leave behind a manifest
that a later build could mistake for a good one. The same holds for the lockstep
declaration (config/safety/lockstep.json, I-087): while no replica/comparator
implementation exists (I-088..I-091 undelivered), a profile that requests
`dcls-lockstep` or `tmr-lockstep` fails the config gate, and this generator
additionally refuses to emit anything rather than silently producing an
ordinary single-core build for a requested lockstep profile. Pass
``--config-root`` to point the check at a sandboxed config tree (the negative-
control pattern); the default is the repository ``config/``.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from mosaic import config_check  # noqa: E402

BUILD_ROOT = os.path.join(config_check.REPO_ROOT, "build")
RTL_ROOT = os.path.join(config_check.REPO_ROOT, "rtl")

# The ordered source list is derived from the tree, not from a hand-maintained
# list per directory. The hand-written lists were a second copy of a fact the
# tree already states, and they had gone stale: `rtl/core/filelist.f` named 9 of
# the 20 modules in that directory, and the generator's own path join made the
# generated file empty, so the manifest reported "rtl sources: 0" while the
# per-directory lists looked populated. One source of truth is the directory.
#
# Order matters: a package must precede every module that refers to its types,
# and a package that `` `include ``s another must follow it. Packages are
# therefore emitted first, in name order (which satisfies the inclusion order for
# this tree), then the modules.
def _is_package_source(path: str) -> bool:
    try:
        with open(path, errors="replace") as handle:
            text = handle.read()
    except OSError:
        return False
    has_package = re.search(r"^\s*package\s+[A-Za-z_]", text, re.MULTILINE) is not None
    has_module = re.search(r"^\s*module\s+[A-Za-z_]", text, re.MULTILINE) is not None
    return has_package and not has_module


def _tool_version(command) -> str:
    try:
        out = subprocess.run(
            command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=30
        )
        text = out.stdout.decode("utf-8", "replace").strip().splitlines()
        return text[0] if text else ""
    except (OSError, subprocess.SubprocessError):
        return ""


def tool_versions() -> dict:
    return {
        "verilator": _tool_version(["verilator", "--version"]),
        "yosys": _tool_version(["yosys", "-V"]),
        "riscv_gcc": _tool_version(["riscv64-elf-gcc", "--version"]),
        "python": sys.version.split()[0],
        "make": _tool_version(["make", "--version"]),
        "slang_tidy": _tool_version(["slang-tidy", "--version"]),
    }


def _hex64(value: int) -> str:
    return "64'h%016x" % value


def render_sv_package(bundle: config_check.Bundle, advertised) -> str:
    profile = bundle.profile
    geometry = bundle.geometry
    xlen = profile["xlen"]
    misa = config_check.misa_value(advertised, xlen)
    lines = []
    add = lines.append
    add("// GENERATED FILE - do not edit.")
    add("// Produced by tools/gen_manifest.py --profile %s" % bundle.name)
    add("// Source of truth: config/profiles/%s.json and everything it references." % bundle.name)
    add("// Any edit here is lost on the next build and will not match the manifest.")
    add("")
    add("// Several RTL files include this header, so it needs a guard. Without one the")
    add("// package is defined once per including file; Verilator dedupes packages and")
    add("// tolerates it, while slang correctly reports a duplicate definition. That")
    add("// difference is exactly why more than one tool reads this source.")
    add("`ifndef MOSAIC_CFG_PKG_SV_")
    add("`define MOSAIC_CFG_PKG_SV_")
    add("")
    add("/* verilator lint_off DECLFILENAME */")
    add("package mosaic_cfg_pkg;")
    add("")
    add("  // This package is compiled into every file that includes it, and a warning is")
    add("  // a failure in this project. No consumer names every constant -- the RAM base")
    add("  // is unused in the frontend, the fetch depth in the CSR file -- so the")
    add("  // unused-parameter check is silenced here, once, rather than by a workaround")
    add("  // in every including module.")
    add("  /* verilator lint_off UNUSEDPARAM */")
    add("")
    add("  localparam int unsigned MOSAIC_PROFILE_INDEX = %d;" % config_check.PROFILE_ORDER.index(bundle.name))
    add("  localparam int unsigned MOSAIC_XLEN           = %d;" % xlen)
    add("  localparam int unsigned MOSAIC_HARTS          = %d;" % profile["harts"])
    add("  localparam int unsigned MOSAIC_CLUSTERS       = %d;" % geometry["fabric"]["clusters"])
    add("  localparam int unsigned MOSAIC_ARCH_INT_REGS  = 32;")
    add("")
    add("  // Derived from the advertised capability list, not from the claimed list:")
    add("  // an extension whose implementation has not delivered is not in misa.")
    add("  localparam logic [63:0] MOSAIC_MISA_RESET = %s;" % _hex64(misa))
    add("  localparam logic [63:0] MOSAIC_RESET_VECTOR = %s;" % _hex64(profile["reset"]["reset_vector"]))
    add("")
    # The instruction-address alignment is a property of the profile, derived from
    # whether it claims C (see config_check.ialign). It is emitted here, next to
    # misa, so the value the CSR masks are built from is visible in the same place
    # as the capability that decides it.
    add("  // IALIGN: 16 when the profile claims C, else 32 (config_check.ialign).")
    add("  localparam int unsigned MOSAIC_IALIGN = %d;" % config_check.ialign(bundle))
    add("")
    add("  // Frontend")
    add("  localparam int unsigned MOSAIC_FETCH_OUTSTANDING = %d;" % geometry["frontend"]["fetch_outstanding"])
    add("  localparam int unsigned MOSAIC_BTB_ENTRIES       = %d;" % geometry["frontend"]["btb_entries"])
    add("  localparam int unsigned MOSAIC_BPU_ENTRIES       = %d;" % geometry["frontend"]["bpu_entries"])
    add("  localparam int unsigned MOSAIC_RAS_ENTRIES       = %d;" % geometry["frontend"]["ras_entries"])
    add("  localparam int unsigned MOSAIC_TARGET_QUANTUM    = %d;" % geometry["frontend"]["target_quantum"])
    # S-1/S-2. `decode_width` and `idec_queue_entries` are consumed by the RTL
    # now: the front end assembles and decodes up to MOSAIC_DECODE_WIDTH
    # instructions per cycle (rtl/core/backend/mosaic_core.sv, `g_dec`), and the
    # decoded-instruction queue's depth is MOSAIC_IDEC_QUEUE_ENTRIES
    # (rtl/core/frontend/mosaic_idec_queue.sv). An absent key means the historical literal
    # -- 1 control word per cycle and an 8-entry queue -- so a geometry that does
    # not mention them generates exactly the machine it generated before the keys
    # existed.
    add("  localparam int unsigned MOSAIC_DECODE_WIDTH     = %d;"
        % geometry["frontend"].get("decode_width", 1))
    add("  localparam int unsigned MOSAIC_IDEC_QUEUE_ENTRIES = %d;"
        % geometry["frontend"].get("idec_queue_entries", 8))
    add("")
    add("  // Rename / commit")
    add("  localparam int unsigned MOSAIC_RENAME_WIDTH = %d;" % geometry["rename"]["rename_width"])
    add("  localparam int unsigned MOSAIC_DISPATCH_WIDTH = %d;" % geometry["rename"]["dispatch_width"])
    # S-3. The retire width was `rename.dispatch_width` by derivation, which made
    # the commit width impossible to set independently. `rob.commit_width` is now
    # the source; an absent key still means dispatch_width, so every existing
    # geometry generates the constant it generated before.
    add("  localparam int unsigned MOSAIC_RETIRE_WIDTH = %d;"
        % geometry["rob"].get("commit_width", geometry["rename"]["dispatch_width"]))
    add("  localparam int unsigned MOSAIC_ROB_ENTRIES = %d;" % geometry["rob"]["entries"])
    add("  localparam int unsigned MOSAIC_ROB_INDEX_W = $clog2(%d);" % geometry["rob"]["entries"])
    add("  localparam int unsigned MOSAIC_MAX_UOPS_PER_MACRO = %d;" % geometry["rob"]["max_uops_per_macro"])
    add("")
    add("  // Integer PRF: allocated from a free list, so the depth need not be a")
    add("  // power of two; only the bank decode has to be unambiguous.")
    add("  localparam int unsigned MOSAIC_INT_PRF_ENTRIES = %d;" % geometry["int_prf"]["entries"])
    add("  localparam int unsigned MOSAIC_INT_PRF_TAG_W   = $clog2(%d);" % geometry["int_prf"]["entries"])
    add("  localparam int unsigned MOSAIC_PRF_BANKS       = %d;" % geometry["int_prf"]["banks"])
    add("  localparam int unsigned MOSAIC_PRF_BANK_W      = $clog2(%d);" % geometry["int_prf"]["banks"])
    add("")
    add("  // Execution fabric")
    add("  localparam int unsigned MOSAIC_IQ_ENTRIES      = %d;" % geometry["fabric"]["iq_entries_per_cluster"])
    add("  localparam int unsigned MOSAIC_ALU_PER_CLUSTER = %d;" % geometry["fabric"]["alu_per_cluster"])
    add("  localparam int unsigned MOSAIC_MULDIV_UNITS    = %d;" % geometry["fabric"]["mul_div_units"])
    add("  localparam int unsigned MOSAIC_RESULT_FIFO     = %d;" % geometry["fabric"]["result_fifo_per_cluster"])
    add("  localparam int unsigned MOSAIC_REMOTE_LATENCY  = %d;" % geometry["fabric"]["remote_link_latency"])
    # Independent scalar FP and E-by-L vector executor pools.
    add("  localparam int unsigned MOSAIC_FP_UNITS        = %d;"
        % geometry["fabric"].get("fp_units", 1))
    add("  localparam int unsigned MOSAIC_VEC_UNITS       = %d;"
        % geometry["fabric"].get("vec_units", 1))
    add("  localparam int unsigned MOSAIC_VEC_LANES       = %d;"
        % (geometry.get("vector") or {}).get("lanes", 1))
    add("  localparam int unsigned MOSAIC_VEC_VLEN        = %d;"
        % (geometry.get("vector") or {}).get("vlen", 128))
    add("")
    add("  // LSU")
    add("  localparam int unsigned MOSAIC_LSU_UNITS  = %d;" % geometry["lsu"]["units"])
    add("  localparam int unsigned MOSAIC_LQ_ENTRIES = %d;" % geometry["lsu"]["lq_entries"])
    add("  localparam int unsigned MOSAIC_SQ_ENTRIES = %d;" % geometry["lsu"]["sq_entries"])
    add("")

    # The L1s. A profile with a `caches` block declares the geometry the RTL
    # must build; a profile without one (p0) implements no cache at all, but the
    # RTL still has to *elaborate* a cache module, so the historical
    # direct-mapped 32-byte/8-set stand-in is emitted. That keeps a cache-off
    # profile byte-identical to the machine it built before this block existed,
    # while a profile that declares caches gets exactly what it declared --
    # `line_bytes`, `sets` and `ways` are all consumed by the cache and MSHR,
    # not merely written down.
    caches = geometry.get("caches")
    if caches:
        line_bytes = int(caches["line_bytes"])
        l1i_sets   = int(caches["l1i_sets"])
        l1i_ways   = int(caches["l1i_ways"])
        l1d_sets   = int(caches["l1d_sets"])
        l1d_ways   = int(caches["l1d_ways"])
        mshrs      = int(caches["mshrs"])
    else:
        line_bytes, l1i_sets, l1i_ways, l1d_sets, l1d_ways, mshrs = 32, 8, 1, 8, 1, 4
    add("  // L1 caches. Size = sets * ways * line_bytes; a profile with no `caches`")
    add("  // block gets the historical direct-mapped 32-byte stand-in above.")
    add("  localparam int unsigned MOSAIC_CACHE_LINE_BYTES = %d;" % line_bytes)
    add("  localparam int unsigned MOSAIC_L1I_SETS         = %d;" % l1i_sets)
    add("  localparam int unsigned MOSAIC_L1I_WAYS         = %d;" % l1i_ways)
    add("  localparam int unsigned MOSAIC_L1D_SETS         = %d;" % l1d_sets)
    add("  localparam int unsigned MOSAIC_L1D_WAYS         = %d;" % l1d_ways)
    add("  localparam int unsigned MOSAIC_MSHR_ENTRIES     = %d;" % mshrs)
    add("")

    if "V" in advertised:
        vector = geometry["vector"]
        add("  // Vector (advertised: V is in the advertised capability list)")
        add("  localparam int unsigned MOSAIC_VLEN        = %d;" % vector["vlen"])
        add("  localparam int unsigned MOSAIC_ELEN        = %d;" % vector["elen"])
        add("  localparam int unsigned MOSAIC_VRF_BANKS   = %d;" % vector["vrf_banks"])
        add("  localparam int unsigned MOSAIC_VRF_BANK_B  = %d;" % vector["vrf_bank_bytes"])
        add("")

    # PMP: the entry count and the grain are a platform decision, so they come
    # from the profile's geometry file and never from the RTL. A profile with no
    # `pmp` block implements no entries at all (Priv v1.12: "Implementations may
    # implement zero, 16, or 64 PMP entries"), which is the honest description of
    # an M-only profile that has no less-privileged mode to protect.
    pmp = geometry.get("pmp")
    entries = int(pmp["entries"]) if pmp else 0
    grain = int(pmp["granularity_bytes"]) if pmp else 4
    g = 0
    while (1 << (g + 2)) < grain:
        g += 1
    if (1 << (g + 2)) != grain:
        raise SystemExit("geometry pmp.granularity_bytes must be a power of two >= 4")
    add("  // PMP: entries and grain from the profile geometry (Priv v1.12 2.7.1).")
    add("  localparam int unsigned MOSAIC_PMP_ENTRIES     = %d;" % entries)
    add("  localparam int unsigned MOSAIC_PMP_GRAIN_BYTES = %d;" % grain)
    add("  localparam int unsigned MOSAIC_PMP_G           = %d;" % g)
    add("  localparam int unsigned MOSAIC_PMP_CFG_COUNT   = %d;" % ((entries + 7) // 8))
    add("  // Flat observability widths for the entry arrays. One bit when the profile")
    add("  // implements no entries, because a zero-width vector is not a vector.")
    add("  localparam int unsigned MOSAIC_PMP_ENTRY_CFG_W  = %d;"
        % (1 if entries == 0 else entries * 8))
    add("  localparam int unsigned MOSAIC_PMP_ENTRY_ADDR_W = %d;"
        % (1 if entries == 0 else entries * 64))
    add("  // The CSR numbers are fixed by the ISA (priv-csrs.tex, \"CSR number")
    add("  // assignments\": 0x3A0 & MRW & pmpcfg0, 0x3B0 & MRW & pmpaddr0), so they")
    add("  // are emitted here rather than written into the RTL. On RV64 only the")
    add("  // even-numbered pmpcfg registers are legal, so entry group k is 0x3A0+2k.")
    add("  localparam logic [11:0] MOSAIC_PMPCFG_ADDR_BASE  = 12'h3a0;")
    add("  localparam logic [11:0] MOSAIC_PMPADDR_ADDR_BASE = 12'h3b0;")
    add("")

    add("  // Physical memory map")
    for region in sorted(bundle.memory["regions"], key=lambda r: r["base"]):
        base_name = "MOSAIC_%s_BASE" % region["name"].upper()
        size_name = "MOSAIC_%s_SIZE" % region["name"].upper()
        add("  localparam logic [63:0] %-34s = %s;" % (base_name, _hex64(region["base"])))
        add("  localparam logic [63:0] %-34s = %s;" % (size_name, _hex64(region["size"])))
    add("")
    # Cacheability is a property of the *platform map*, not of the RTL. The flag
    # is emitted per region, straight from the region's own `cacheable` field, and
    # `mosaic_pa_cacheable` answers for an address by asking the map. A predicate
    # written into the RTL instead would be a second opinion about the map: it
    # would keep caching a region the map had just declared volatile, which is
    # exactly the class of defect the SoC's device decode already paid for once.
    # An address no region covers is not cacheable -- it is a fault, and nothing
    # about it may be cached.
    add("  // Cacheability, from each region's own `cacheable` flag (config/memory/).")
    for region in sorted(bundle.memory["regions"], key=lambda r: r["base"]):
        cache_name = "MOSAIC_%s_CACHEABLE" % region["name"].upper()
        add("  localparam bit %s = 1'b%d;" % (cache_name, 1 if region["cacheable"] else 0))
    add("")
    add("  // The cacheability predicate: the platform map, asked directly. The")
    add("  // region bounds are emitted as whole literals so the comparison is one")
    add("  // unsigned 64-bit compare with no arithmetic in the RTL.")
    add("  function automatic logic mosaic_pa_cacheable(input logic [63:0] pa);")
    add("    mosaic_pa_cacheable = 1'b0;")
    for region in sorted(bundle.memory["regions"], key=lambda r: r["base"]):
        name = region["name"].upper()
        end = region["base"] + region["size"]
        if region["base"] == 0:
            # A region at address zero has a lower bound that is always true
            # (`pa >= 0` is constant for an unsigned address), which the linter
            # reports; only the upper bound is meaningful.
            add("    if (pa < %s)" % _hex64(end))
        else:
            add("    if ((pa >= %s) && (pa < %s))" % (_hex64(region["base"]), _hex64(end)))
        add("      mosaic_pa_cacheable = MOSAIC_%s_CACHEABLE;" % name)
    add("  endfunction")
    add("")
    # A *device* region is one the map declares MMIO, names a backing device, or
    # marks non-idempotent. The predicate below is the map's answer, not the
    # RTL's: a request that is not normal, idempotent memory must never be
    # coalesced, because a merged request cannot preserve a device's side effects
    # or its per-access semantics. `mosaic_pa_normal` is the single predicate the
    # vector coalescer asks; it is emitted here so the coalescer and the SoC
    # device decode cannot disagree about where a device lives.
    add("  // Device and idempotency, from each region's own kind/device/idempotent")
    add("  // fields (config/memory/). A region is a device when it is MMIO, names a")
    add("  // device, or the map marks it non-idempotent.")
    for region in sorted(bundle.memory["regions"], key=lambda r: r["base"]):
        name = region["name"].upper()
        is_device = (region.get("kind") == "mmio" or "device" in region
                     or not region.get("idempotent", True))
        add("  localparam bit %-30s = 1'b%d;" % ("MOSAIC_%s_IS_DEVICE" % name,
                                                 1 if is_device else 0))
        add("  localparam bit %-30s = 1'b%d;" % ("MOSAIC_%s_IDEMPOTENT" % name,
                                                 1 if region.get("idempotent", True) else 0))
    add("")
    add("  // The device predicate: the platform map, asked directly. An address no")
    add("  // region covers is not a device -- it is a fault -- so this answers 0 for")
    add("  // it; `mosaic_pa_normal` is the predicate that refuses it (idempotency).")
    add("  function automatic logic mosaic_pa_device(input logic [63:0] pa);")
    add("    mosaic_pa_device = 1'b0;")
    for region in sorted(bundle.memory["regions"], key=lambda r: r["base"]):
        name = region["name"].upper()
        end = region["base"] + region["size"]
        if region["base"] == 0:
            add("    if (pa < %s)" % _hex64(end))
        else:
            add("    if ((pa >= %s) && (pa < %s))" % (_hex64(region["base"]), _hex64(end)))
        add("      mosaic_pa_device = MOSAIC_%s_IS_DEVICE;" % name)
    add("  endfunction")
    add("")
    add("  // Idempotency: an address no region covers answers 0 (not idempotent),")
    add("  // because an uncovered access is a fault and nothing about it may be")
    add("  // merged.")
    add("  function automatic logic mosaic_pa_idempotent(input logic [63:0] pa);")
    add("    mosaic_pa_idempotent = 1'b0;")
    for region in sorted(bundle.memory["regions"], key=lambda r: r["base"]):
        name = region["name"].upper()
        end = region["base"] + region["size"]
        if region["base"] == 0:
            add("    if (pa < %s)" % _hex64(end))
        else:
            add("    if ((pa >= %s) && (pa < %s))" % (_hex64(region["base"]), _hex64(end)))
        add("      mosaic_pa_idempotent = MOSAIC_%s_IDEMPOTENT;" % name)
    add("  endfunction")
    add("")
    add("  // Normal memory: idempotent and not a device. This is the coalescer's")
    add("  // predicate. Cacheability is deliberately *not* part of it: the baseline")
    add("  // profile advertises its RAM as uncacheable (there is no cache in p0),")
    add("  // yet that RAM is exactly the normal, idempotent memory a coalesced")
    add("  // line request is legal for. Gating on cacheability would refuse the")
    add("  // normal memory the card requires and coalesce nothing in p0.")
    add("  function automatic logic mosaic_pa_normal(input logic [63:0] pa);")
    add("    mosaic_pa_normal = mosaic_pa_idempotent(pa) && !mosaic_pa_device(pa);")
    add("  endfunction")
    add("")
    # Contiguous RAM span and full-map RAM predicate: covers multi-region NAPOT
    # DDR4 maps (e.g., 4 GiB = 2 GiB @ 0x8000_0000 + 2 GiB @ 0x1_0000_0000) so
    # vector-scalar L1D eligibility, H-ext guest stores, NB-L1D/WCB/Tile-L0, and
    # SoC RAM decode never silently drop upper RAM regions beyond MOSAIC_RAM_SIZE.
    ram_regions = sorted(
        [r for r in bundle.memory["regions"] if r.get("kind") == "ram"],
        key=lambda r: r["base"],
    )
    ram_base = ram_regions[0]["base"] if ram_regions else 0
    ram_contig_end = ram_base
    for rr in ram_regions:
        if rr["base"] == ram_contig_end:
            ram_contig_end = rr["base"] + rr["size"]
    ram_total_size = ram_contig_end - ram_base
    add("  localparam logic [63:0] %-34s = %s;" % (
        "MOSAIC_RAM_TOTAL_SIZE", _hex64(ram_total_size)))
    add("")
    add("  function automatic logic mosaic_pa_is_ram(input logic [63:0] pa);")
    add("    mosaic_pa_is_ram = 1'b0;")
    for rr in ram_regions:
        end = rr["base"] + rr["size"]
        if rr["base"] == 0:
            add("    if (pa < %s)" % _hex64(end))
        else:
            add("    if ((pa >= %s) && (pa < %s))" % (_hex64(rr["base"]), _hex64(end)))
        add("      mosaic_pa_is_ram = 1'b1;")
    add("  endfunction")
    add("")
    add("  /* verilator lint_on UNUSEDPARAM */")
    add("")
    add("endpackage : mosaic_cfg_pkg")
    add("/* verilator lint_on DECLFILENAME */")
    add("")
    add("`endif  // MOSAIC_CFG_PKG_SV_")
    add("")
    return "\n".join(lines)


def render_sv_id_package(bundle: config_check.Bundle) -> str:
    """Emit the identity package from the frozen contracts.

    Every width here comes from evaluating `config/contracts/interfaces.json`
    against this profile's geometry. If the geometry shrinks, a width shrinks
    with it and check_contracts.py proves the modulus still exceeds twice the
    maximum compare distance -- nothing here is a hand-typed constant.
    """
    import check_contracts

    contract_root = os.path.join(config_check.CONFIG_ROOT, "contracts")
    contracts = check_contracts.load_contract("interfaces.json", contract_root)
    counters_doc = check_contracts.load_contract("counters.json", contract_root)
    if contracts is None or counters_doc is None:
        raise SystemExit("config/contracts is missing; refusing to emit an identity package")

    namespace = check_contracts.build_namespace(bundle)
    evaluator = check_contracts.ExpressionEvaluator(
        namespace, contracts.get("expression_namespace", [])
    )

    widths: dict = {}
    justified: dict = {}
    for interface in contracts["interfaces"]:
        for field in interface["identity_fields"]:
            name = field["name"]
            width = evaluator.evaluate(field["expr"])
            if name in widths and widths[name] != width:
                raise SystemExit(
                    "contract field %s is used with two different widths (%d and %d); "
                    "one identity must have one width" % (name, widths[name], width)
                )
            widths[name] = width
            justified[name] = field.get("why", "")

    lines = []
    add = lines.append
    add("// GENERATED FILE - do not edit.")
    add("// Produced by tools/gen_manifest.py --profile %s from config/contracts/." % bundle.name)
    add("// Widths are evaluated from the profile geometry; tools/check_contracts.py")
    add("// proves every counter modulus exceeds twice the maximum compare distance.")
    add("//")
    add("// Several RTL files include this header in one compilation unit, so it needs an")
    add("// include guard. Without one the package is defined once per including file;")
    add("// the simulator dedupes packages and tolerates it, while slang reports a")
    add("// duplicate definition, and both tools read this source precisely because")
    add("// they disagree.")
    # Note for whoever edits these lines: a comment line whose first word is
    # `Verilator` (or `verilator`) is a *metacomment* to Verilator and is parsed
    # as a pragma, so `// Verilator dedupes ...` in generated RTL is a hard
    # error (BADVLTPRAGMA) in every file that includes this header. The word may
    # appear mid-line; it may not begin the comment.
    add("")
    add("`ifndef MOSAIC_ID_PKG_SV_")
    add("`define MOSAIC_ID_PKG_SV_")
    add("")
    add("package mosaic_id_pkg;")
    add("")
    add("  // This package is compiled into every file that includes it, and a warning")
    add("  // is a failure in this project. The identity functions below use only some")
    add("  // of their arguments' fields, and a consumer names only some of the")
    add("  // constants, so the unused-signal and unused-parameter checks are silenced")
    add("  // here rather than at every include site.")
    add("  /* verilator lint_off UNUSEDSIGNAL */")
    add("  /* verilator lint_off UNUSEDPARAM */")
    add("")
    add("  // ---- identity field widths ----")
    for name in sorted(widths):
        add("  localparam int unsigned MOSAIC_ID_W_%-12s = %d;" % (name.upper(), widths[name]))
    add("")
    add("  // ---- counter moduli (expressions from config/contracts/counters.json) ----")
    for counter in counters_doc["counters"]:
        bits = evaluator.evaluate(counter["expression"])
        add("  // %s: modulus %d, at most %s live"
            % (counter["name"], bits, counter["max_live_expr"]))
        add("  localparam int unsigned MOSAIC_CNT_W_%-16s = %d;" % (counter["name"].upper(), bits))
    add("")
    add("  // ---- composite identities ----")
    add("  typedef struct packed {")
    add("    logic [MOSAIC_ID_W_HART-1:0]     hart;")
    add("    logic [MOSAIC_ID_W_ROB_INDEX-1:0] rob_index;")
    add("    logic [MOSAIC_ID_W_ROB_GEN-1:0]   rob_gen;")
    add("    logic [MOSAIC_ID_W_UOP_INDEX-1:0] uop_index;")
    add("  } macro_id_t;")
    add("")
    add("  typedef struct packed {")
    add("    logic [MOSAIC_ID_W_HART-1:0]   hart;")
    add("    logic [MOSAIC_ID_W_PRF_TAG-1:0] prf_tag;")
    add("    logic [MOSAIC_ID_W_PRF_GEN-1:0] prf_gen;")
    add("  } prf_id_t;")
    add("")
    add("  // A macro identity matches only when the generation agrees. Comparing the")
    add("  // wrapping ROB index alone would let a squashed macro's late completion act")
    add("  // on the macro that has since taken the same entry.")
    add("  function automatic logic macro_id_eq(input macro_id_t a, input macro_id_t b);")
    add("    return (a.hart == b.hart) && (a.rob_gen == b.rob_gen) &&")
    add("           (a.rob_index == b.rob_index) && (a.uop_index == b.uop_index);")
    add("  endfunction")
    add("")
    add("  function automatic logic macro_id_live(input macro_id_t a, input macro_id_t b);")
    add("    return (a.hart == b.hart) && (a.rob_gen == b.rob_gen) && (a.rob_index == b.rob_index);")
    add("  endfunction")
    add("")
    add("  // Age comparison. The sequence modulus strictly exceeds twice the largest")
    add("  // distance two live uops can be separated by, so the sign of the modular")
    add("  // difference is unambiguous and no extra tag bit is needed.")
    add("  function automatic logic seq_older(input logic [MOSAIC_CNT_W_UOP_SEQUENCE-1:0] a,")
    add("                                        input logic [MOSAIC_CNT_W_UOP_SEQUENCE-1:0] b);")
    add("    logic [MOSAIC_CNT_W_UOP_SEQUENCE-1:0] diff;")
    add("    begin")
    add("      diff = a - b;")
    add("      seq_older = (|diff) && (diff[MOSAIC_CNT_W_UOP_SEQUENCE-1]);")
    add("    end")
    add("  endfunction")
    add("")
    add("  /* verilator lint_on UNUSEDPARAM */")
    add("  /* verilator lint_on UNUSEDSIGNAL */")
    add("")
    add("endpackage : mosaic_id_pkg")
    add("")
    add("`endif  // MOSAIC_ID_PKG_SV_")
    add("")
    return "\n".join(lines)


def _bit_mask(specs, width: int, where: str) -> int:
    """Turn the table's "msb:lsb" / "bit" strings into one integer mask.

    The table is the only place these numbers live; this function is a decoder,
    not a second copy. A range that does not fit the declared width is a hard
    error rather than a silent truncation, because a truncated mask would make
    the RTL accept a write it should refuse.
    """
    mask = 0
    for spec in specs or []:
        if ":" in spec:
            msb_text, lsb_text = spec.split(":", 1)
            msb, lsb = int(msb_text), int(lsb_text)
        else:
            msb = lsb = int(spec)
        if not (0 <= lsb <= msb < width):
            raise SystemExit(
                "csr %s: bit range %r does not fit a %d-bit register" % (where, spec, width)
            )
        for bit in range(lsb, msb + 1):
            mask |= 1 << bit
    return mask


# Registers whose only legal value is zero because this profile implements no
# privilege mode for the value to name. The clause is in each row's spec_clause:
# "p0 is M-only ... so no synchronous exception can occur in a less privileged
# mode and every bit is WARL whose only legal value is 0" (medeleg) and "With no
# S or U mode there is no delegation target, so every bit is WARL whose only
# legal value is 0" (mideleg). The rule is keyed on the *profile*, not on a
# hand-edited mask, so a profile that adds S or U gets the writable register back
# from the same table without anyone editing this file.
NO_TARGET_WITHOUT_LESS_PRIVILEGE = ("medeleg", "mideleg")

# Fields that only exist when a less-privileged mode exists. The CSR tables are
# shared by every profile, so a field whose whole meaning is "the previous/next
# privilege of a trap, and the memory-privilege override that only a mode below
# M can be overridden to" is described once and narrowed here for a profile that
# has no such mode. Narrowing rather than forbidding keeps one table and one
# rule; the alternative -- a second p0-only table -- is the second copy of a
# fact this generator exists to prevent.
#
#   mstatus.MPP [12:11]  previous privilege: read-only 3 when the only mode is M
#                        (Priv v1.12: "MPP ... implementations that support only
#                        M-mode may hardwire MPP to 3").
#   mstatus.SPP [8]      previous privilege for a trap into S-mode; there is no
#                        S-mode to return to.
#   mstatus.MPRV [17]    "MPRV is read-only 0 if U-mode is not supported."
#   mstatus.SUM [18]     "The SUM ... bit ... permissions apply only to S-mode";
#                        there is no S-mode.
#   mstatus.MXR [19]     same argument as SUM: it selects S-mode's ability to
#                        read a page with execute-only permission.
#   mstatus.TVM [20]     traps S-mode's satp access; no S-mode.
#   mstatus.TW [21]      traps WFI in a less-privileged mode; none exists.
#   mstatus.TSR [22]     traps SRET in S-mode; there is no S-mode.
#   mie/mip bits 9, 5, 1 (SEIE/STIE/SSIE and SEIP/STIP/SSIP) are the supervisor
#                        interrupt enables and pending bits; with no S-mode the
#                        only legal value of each is 0.
#   mcounteren [31:0]    gates counter access *from a less-privileged mode*
#                        (Priv v1.12: "When the CY, TM, IR ... bit in mcounteren
#                        is clear, attempts to read ... while executing in
#                        U-mode will cause an illegal instruction exception";
#                        the HPMn bits 31:3 gate the hpmcounter3..31 shadows the
#                        Zihpm rows implement). With no S or U mode there is no
#                        access to gate and every bit's only legal value is 0.
LESS_PRIVILEGE_ONLY_FIELDS = {
    "mstatus": ("12:11", "8", "17", "18", "19", "20", "21", "22"),
    "mie": ("9", "5", "1"),
    "mip": ("9", "5", "1"),
    "mcounteren": ("31:0",),
}


def _bit_list_mask(specs) -> int:
    """Mask of a raw "msb:lsb"/"bit" list, without any width checking.

    ``_bit_mask`` validates a range against a register width and is the right
    function for a table's own fields; this one is used to subtract bits that
    the table declares from a mask that has already been validated.
    """
    mask = 0
    for spec in specs or []:
        if ":" in spec:
            msb_text, lsb_text = spec.split(":", 1)
            msb, lsb = int(msb_text), int(lsb_text)
        else:
            msb = lsb = int(spec)
        for bit in range(lsb, msb + 1):
            mask |= 1 << bit
    return mask


def collect_csrs(bundle: config_check.Bundle) -> list:
    """Every CSR this profile implements, once, with its privilege visibility.

    The two CSR tables answer the same question from two sides: mode_m.json lists
    a register in the block of each *privilege mode from which it may be
    accessed*, so a register several modes share (the cycle/time/instret counter
    shadows are readable from M, S and U) appears in more than one block. The
    register itself is one register, so the blocks are merged here by name, and
    two entries for one address that disagree about anything else are a hard
    error rather than a silent last-wins.

    The merged record carries the set of modes, which is what the RTL needs and
    what the testbench checks. The access *rule*, though, is not taken from this
    list: the ISA encodes the minimum privilege of a CSR in its own address
    (bits [9:8] for reads, [11:10] for writes), so the generated package states
    that too, decoded from the address, and the model and the RTL both use it.
    The mode blocks are the implementation statement; the address is the rule.
    """
    profile = bundle.profile
    order = {name: level for level, name in enumerate(("U", "S", "H", "M"))}

    merged = {}
    for table in bundle.csr_tables:
        for block in table["modes"]:
            mode = block["mode"]
            if mode not in order:
                raise SystemExit("csr table declares unknown privilege mode %r" % mode)
            for csr in block["csrs"]:
                key = csr["name"]
                record = merged.get(key)
                if record is None:
                    record = dict(csr)
                    record["modes"] = set()
                    merged[key] = record
                else:
                    for field in ("address", "width", "access", "behavior", "reset",
                                  "writable_fields", "wpri_fields",
                                  "unmodifiable_bits", "ialign_bits"):
                        if record.get(field) != csr.get(field):
                            raise SystemExit(
                                "csr %s: the %s block and an earlier block disagree "
                                "about %s (%r vs %r); one register has one definition"
                                % (key, mode, field, record.get(field), csr.get(field))
                            )
                record["modes"].add(mode)

    csrs = sorted(merged.values(), key=lambda csr: csr["address"])
    for csr in csrs:
        address = csr["address"]
        # Priv v1.12, "CSR Address Mapping Conventions": csr[9:8] is the lowest
        # privilege level that can access the register, and csr[11:10] is 11 for
        # a read-only register and something else for a read/write one. So the
        # read privilege and the write privilege (when a write is allowed at all)
        # are both csr[9:8]: a write is illegal from a mode below it *and*
        # illegal everywhere when the address says read-only.
        csr["min_priv_r"] = (address >> 8) & 0x3
        csr["min_priv_w"] = 3 if ((address >> 10) & 0x3) == 0x3 else csr["min_priv_r"]
        read_only_addr = csr["min_priv_w"] == 3 and csr["min_priv_r"] != 3
        for mode in csr["modes"]:
            if order[mode] < csr["min_priv_r"]:
                raise SystemExit(
                    "csr %s (0x%03x): declared accessible from %s, but the address "
                    "reserves access to privilege %d and above"
                    % (csr["name"], address, mode, csr["min_priv_r"])
                )
        if csr["access"] != "ro":
            if read_only_addr:
                raise SystemExit(
                    "csr %s (0x%03x): the table declares it writable but the address "
                    "encodes a read-only register" % (csr["name"], address)
                )
            if order[max(csr["modes"], key=lambda m: order[m])] < csr["min_priv_w"]:
                raise SystemExit(
                    "csr %s (0x%03x): declared writable from a mode below the address's "
                    "access privilege %d" % (csr["name"], address, csr["min_priv_w"])
                )
    return csrs


def _ialign_writable_mask(csr, ialign: int) -> int:
    """The bits a PC-valued register's IALIGN leaves writable.

    A program-counter register declares its alignment bits with ``ialign_bits``
    ("1:0" for mepc/sepc). Bit 0 is always read-only zero; bit 1 is read-only zero
    exactly when IALIGN=32 (Priv v1.12: "the two low bits are always zero" only
    "on implementations that support only IALIGN=32"). IALIGN is derived from
    whether the profile claims C, so the table never freezes this decision --
    freezing it is the inconsistency EX-034 recorded.
    """
    align = _bit_list_mask(csr.get("ialign_bits", ()))
    # Drop bit 0 (always zero) and, when IALIGN=32, bit 1 as well.
    return ((align >> 1) << 1) if ialign == 16 else 0


# Capability-derived delegation and interrupt bits. Like the IALIGN rule, these
# follow the profile's claimed capabilities rather than being frozen in the
# shared CSR tables (which every profile reads), and the tables' own
# writable_fields keep their p0-shaped declaration.
#
#   * medeleg[12], [13] and [15] -- the instruction/load/store page faults. A
#     profile may delegate them only if it implements address translation, and
#     the signal for translation is the `satp` CSR in the profile's own CSR
#     table (I-045). medeleg[11] (ECALL from M-mode) is never writable: the
#     specification says so outright ("In particular, medeleg[11] is read-only
#     zero"), because an exception taken in M-mode is never delegated.
#   * mideleg[5] (STI) and mie[5]/mip[5] (STIE/STIP) -- the supervisor timer.
#     They exist in a profile with S-mode, where the platform timer raises STIP;
#     a profile without a less-privileged mode keeps them read-only zero.
#   * mie[13]/mip[13] (LCOFIE/LCOFIP) and sie[13]/sip[13] -- the Sscofpmf local
#     count-overflow interrupt. The signal that a profile implements it is the
#     `scountovf` CSR in its own CSR tables, the same derivation as `satp` for
#     translation: Sscofpmf is what makes LCOFIP/LCOFIE exist at all
#     (src/priv/machine.adoc norm:mip_lcofip_mie_lcofie_rdonly0: "If the
#     Sscofpmf extension is not implemented, mip.lcofip and mie.lcofie are
#     read-only zeros").
PAGE_FAULT_DELEGATION_BITS = (12, 13, 15)
SUPERVISOR_TIMER_BIT = 5
SUPERVISOR_EXT_BIT = 9
MACHINE_EXT_BIT = 11
COUNT_OVERFLOW_BIT = 13
# mstatus.MPV (bit 39) and mstatus.GVA (bit 38), added by the hypervisor
# extension (src/hypervisor.tex mstatus figure "Additional machine status
# register (mstatus) for RV64 when the hypervisor extension is implemented").
MSTATUS_HYPERVISOR_BITS = (1 << 38) | (1 << 39)
# The delegation bits the hypervisor extension adds. Guest-page faults (20/21/23),
# VS-mode ECALL (10, KVM guest SBI hypercalls), and virtual-instruction traps (22)
# may be delegated from M to HS under medeleg (src/hypervisor.tex L2703-L2705 &
# Table "Exception codes"), while remaining read-only zero in hedeleg.
HYPERVISOR_MEDELEG_BITS = (1 << 10) | (1 << 20) | (1 << 21) | (1 << 22) | (1 << 23)
# The VS-level interrupt bits run the other way. With H, mideleg bits 2/6/10
# (VSSIP/VSTIP/VSEIP) are read-only one, not writable: "When the hypervisor
# extension is implemented, bits 10, 6, and 2 of mideleg (corresponding to the
# standard VS-level interrupts) are each read-only one ... VS-level interrupts
# and guest external interrupts are always delegated past M-mode to HS-mode"
# (src/hypervisor.tex L2263-L2271). A read-only-one bit is one in the reset
# value and absent from the write mask, so the read view, the reset and the
# write canonicalisation agree in a single build; the profiles without H keep
# the bits read-only zero (not one), which is why this is a reset derivation
# and not a table edit. Keyed on the same H signal as the rest.
HYPERVISOR_MIDELEG_BITS = (1 << 2) | (1 << 6) | (1 << 10)


def _bits_mask(bits) -> int:
    mask = 0
    for bit in bits:
        mask |= 1 << bit
    return mask


def has_translation(csrs) -> bool:
    """Whether this profile implements address translation.

    The signal is the profile's own CSR table owning `satp`; a profile without
    it cannot raise a page fault, so its page-fault delegation bits stay
    read-only zero. This is the same kind of derivation as the IALIGN rule: the
    fact comes from the profile's claimed capabilities, not from a hand-edited
    mask that someone has to remember to change back.
    """
    return any(csr["name"] == "satp" for csr in csrs)


def has_count_overflow(csrs) -> bool:
    """Whether this profile implements Sscofpmf.

    The signal is the profile's own CSR table owning `scountovf`, the same
    derivation as `has_translation` reading `satp`: the Sscofpmf extension is
    exactly what adds that register, and LCOFIP/LCOFIE are read-only zero
    without it.
    """
    return any(csr["name"] == "scountovf" for csr in csrs)


def has_hypervisor(csrs) -> bool:
    """Whether this profile implements the H extension.

    The signal is the profile's own CSR table owning ``hstatus``, the same
    derivation as ``satp`` for translation and ``scountovf`` for Sscofpmf. H is
    exactly what makes ``mstatus`` grow the MPV and GVA fields (Hypervisor
    chapter, "The hypervisor extension adds two fields, MPV and GVA, to the
    mstatus register"), so those bits are writable precisely in the profile
    whose table carries the H CSR block.
    """
    return any(csr["name"] == "hstatus" for csr in csrs)


def derived_writable_bits(csr, less_privileged: bool, translation: bool,
                          count_overflow: bool = False,
                          hypervisor: bool = False) -> int:
    """Writable bits a profile's own capabilities add to a CSR's table mask.

    The tables are shared by every profile, so a bit whose legality depends on
    the profile cannot live in the table alone. These are additions (the IALIGN
    rule's mirror): a capability the table does not freeze because p0 does not
    have it, restored from the profile's privilege list and its CSR set.
    """
    name = csr["name"]
    extra = 0
    if name == "medeleg" and translation:
        extra |= _bits_mask(PAGE_FAULT_DELEGATION_BITS)
    if name in ("mideleg", "mie", "mip") and less_privileged:
        extra |= (1 << SUPERVISOR_TIMER_BIT) | (1 << SUPERVISOR_EXT_BIT)
    if name == "mie" and less_privileged:
        extra |= 1 << MACHINE_EXT_BIT
    if name == "sie" and less_privileged:
        extra |= 1 << SUPERVISOR_EXT_BIT
    if name in ("mie", "mip", "sie", "sip") and count_overflow:
        extra |= 1 << COUNT_OVERFLOW_BIT
    # mstatus.MPV (bit 39) and mstatus.GVA (bit 38) exist only with the
    # hypervisor extension (src/hypervisor.tex "The hypervisor extension adds
    # two fields, MPV and GVA, to the mstatus register"; MPV L2175-L2180, GVA
    # L2182-L2188). mode_m.json therefore declares them WPRI -- the correct
    # single description for the profiles without H -- and H restores them.
    if name == "mstatus" and hypervisor:
        extra |= MSTATUS_HYPERVISOR_BITS
    if name == "medeleg" and hypervisor:
        extra |= HYPERVISOR_MEDELEG_BITS
    return extra


def derived_reset_bits(csr, hypervisor: bool = False) -> int:
    """Bits a profile's own capabilities force set in a CSR's reset value.

    The mirror of ``derived_writable_bits`` for a read-only-one field. The
    tables are shared by every profile, so a bit whose value depends on the
    profile cannot live in the table alone: with H, mideleg bits 2/6/10 are
    read-only one (src/hypervisor.tex L2263-L2271), while without H the same
    shared row must keep them read-only zero. Emitting them in the reset value
    and keeping them out of the write mask is what makes the read view, the
    reset and the write path agree from one build; the derivation reads the
    profile's own H CSR table, the same signal ``has_hypervisor`` uses.
    """
    if csr["name"] == "mideleg" and hypervisor:
        return HYPERVISOR_MIDELEG_BITS
    return 0


def effective_csr_wmask(csr, less_privileged: bool, ialign: int,
                        translation: bool = False,
                        count_overflow: bool = False,
                        hypervisor: bool = False) -> int:
    """The write mask a profile actually gets for one CSR.

    Two rules narrow the table, both keyed on the profile and not on a
    hand-edited mask: a delegation register whose target mode does not exist has
    no legal value but zero, and a field whose whole meaning is a less-privileged
    mode is read-only when there is no such mode. Two rules *widen* it, and both
    follow the profile's claimed capabilities: the alignment bits of a PC-valued
    register (the profile's IALIGN) and the delegation/interrupt bits a
    translation unit or an S-mode raises (``derived_writable_bits``).
    """
    if csr["access"] == "ro":
        return 0
    width = csr["width"]
    wmask = _bit_mask(csr.get("writable_fields", []), width,
                      "csr %s writable_fields" % csr["name"])
    wmask |= _ialign_writable_mask(csr, ialign)
    wmask |= derived_writable_bits(csr, less_privileged, translation,
                                   count_overflow, hypervisor)
    if less_privileged:
        return wmask
    if csr["name"] in NO_TARGET_WITHOUT_LESS_PRIVILEGE:
        return 0
    narrowed = _bit_list_mask(LESS_PRIVILEGE_ONLY_FIELDS.get(csr["name"], ()))
    return wmask & ~narrowed


def effective_csr_reset(csr, misa_reset: int, hypervisor: bool = False) -> int:
    """The reset value a profile actually gets for one CSR.

    misa is derived from the advertised capability list, and a read-only-one
    field a profile's own capabilities force (``derived_reset_bits``) is ORed
    into the table's value. Both derivations are keyed on the profile, so the
    emitted reset cannot disagree with the emitted write mask: a bit that is
    read-only one here is absent from ``effective_csr_wmask``.
    """
    reset = misa_reset if csr["name"] == "misa" else csr["reset"]
    return reset | derived_reset_bits(csr, hypervisor)


def render_sv_csr_package(bundle: config_check.Bundle) -> str:
    """Emit the CSR implementation table as a synthesisable package.

    Every address, reset value, writable-bit mask and write-legality flag the CSR
    file needs comes from ``config/csr/mode_m.json`` -- the same file
    tools/check_profile.py validates -- so the RTL and the configuration checker
    cannot disagree about which CSRs exist or which bits of them software may
    change. The RTL names these constants; it does not repeat one of the numbers.

    Access modes map to a mask and a legality flag, and nothing else is derived
    here:

      * ``ro`` / ``fixed``      -> write mask 0, write illegal
      * ``rw`` / ``rwr``        -> write mask = writable_fields, write legal
      * ``wpri_fields``         -> never writable and read back zero, so they are
                                   absent from the write mask by construction.

    The one rule that is not a mask projection is the delegation registers and the
    fields that only exist for a less-privileged mode: with no S or U mode there
    is no delegation target and no less-privileged mode for MPP/SPP/MPRV/SUM/MXR/
    TVM/TW/TSR to name, so those bits collapse to "the only legal value is 0".
    That is applied by ``effective_csr_wmask``, from the profile's own privilege
    list, rather than being written into the RTL as a second opinion.

    The mirror rule is ``effective_csr_reset``: a bit a profile's own
    capabilities force to a read-only value -- mideleg bits 2/6/10 are read-only
    one with H (src/hypervisor.tex L2263-L2271) -- is set in the emitted reset
    and kept out of the emitted write mask, so the read view, the reset and the
    write canonicalisation agree from one build and the RTL carries no copy of
    the value.

    Three further constants are emitted per register and they are the ones the
    access check reads:

      * ``MOSAIC_CSR_MODES_<NAME>``      the modes the table declares this
                                         register accessible from, bit i = level i
                                         (U=0, S=1, M=3);
      * ``MOSAIC_CSR_MINPRIV_R/W_<NAME>`` the ISA's own minimum privilege for a
                                         read and for a write, decoded from the
                                         register's address bits [9:8]/[11:10].
    """
    profile = bundle.profile
    less_privileged = bool([mode for mode in profile["privilege_modes"] if mode in ("S", "U")])
    ialign = config_check.ialign(bundle)
    csrs = collect_csrs(bundle)
    translation = has_translation(csrs)
    count_overflow = has_count_overflow(csrs)
    hypervisor = has_hypervisor(csrs)
    modes_list = list(profile["privilege_modes"])
    # misa is *derived*, not table-frozen: its extension bits are exactly the
    # advertised capability list (the same derivation the build manifest uses),
    # so the value the CSR file reports and the value the manifest publishes
    # cannot disagree. The table's own `reset` row was the last hand-kept copy
    # of this fact and had already drifted (it lacked A and C at p1).
    advertised, _pending = config_check.advertised_capabilities(bundle)
    misa_reset = config_check.misa_value(advertised, profile["xlen"])

    # The HPM counter shadows (Zihpm). A profile that implements no HPM counter
    # still implements hpmcounter3..31 as read-only-zero shadows, so the RTL
    # decodes the whole block from one range instead of naming 29 constants. The
    # ISA fixes the addresses as the contiguous block 0xC03..0xC1F, so a table
    # with a hole in it is a configuration error rather than a narrower range.
    hpm_addrs = sorted(csr["address"] for csr in csrs if csr["name"].startswith("hpmcounter"))
    if hpm_addrs and hpm_addrs != list(range(hpm_addrs[0], hpm_addrs[-1] + 1)):
        raise SystemExit("the hpmcounter rows of profile %s are not contiguous: %s"
                         % (bundle.name, hpm_addrs))
    # Sscofpmf overflows the implemented hpmcounters, so a profile that declares
    # scountovf without a single hpmcounter row is a configuration that cannot
    # mean anything -- reject it here rather than compile RTL that names a
    # counter the profile does not have.
    if any(csr["name"] == "scountovf" for csr in csrs) and not hpm_addrs:
        raise SystemExit("profile %s declares scountovf (Sscofpmf) but no hpmcounter row"
                         % bundle.name)

    lines = []
    add = lines.append
    add("// GENERATED FILE - do not edit.")
    add("// Produced by tools/gen_manifest.py --profile %s from the profile's CSR tables." % bundle.name)
    add("//")
    add("// One address, one reset value and one write mask per CSR, decoded from the")
    add("// implementation tables that tools/check_profile.py validates. The CSR file")
    add("// names these constants and carries no second copy of any of them.")
    add("//")
    add("//   MOSAIC_CSR_WMASK_<NAME>        bits software may change (writable_fields)")
    add("//   MOSAIC_CSR_WRITE_LEGAL_<NAME>  whether a write to the register is legal")
    add("//                                  at all (access mode != ro)")
    add("//   MOSAIC_CSR_MODES_<NAME>        modes the table declares it accessible from,")
    add("//                                  bit i = privilege level i")
    add("//   MOSAIC_CSR_MINPRIV_R/W_<NAME>  the minimum privilege a read/write needs,")
    add("//                                  decoded from the register's own address")
    add("//")
    add("// Bits in a WARL/WPRI register that are neither listed as writable nor as")
    add("// write-preserve-zero are reset-only: they read back their reset value.")
    add("")
    add("`ifndef MOSAIC_CSR_PKG_SV_")
    add("`define MOSAIC_CSR_PKG_SV_")
    add("")
    # The RTL has to *compile out* the registers a profile does not have: a
    # reference to a constant the package does not declare is a compile error,
    # not a zero. So which modes exist also travels as a preprocessor flag, from
    # the same profile list the masks above are narrowed from.
    add("// Which privilege modes this profile implements. Both the flags and the")
    add("// MOSAIC_CSR_HAS_S/HAS_U/H localparams below come from the same list, so the")
    add("// RTL cannot be built for a profile whose registers it names.")
    if "S" in modes_list:
        add("`define MOSAIC_CSR_HAS_S")
    if "U" in modes_list:
        add("`define MOSAIC_CSR_HAS_U")
    # The hypervisor CSR block (H-level and VS-level CSRs) exists exactly when the
    # profile claims the H privilege level. The RTL names MOSAIC_CSR_ADDR_HSTATUS
    # and friends only under this flag, so a profile whose table has no H block
    # compiles the whole block out rather than referencing an undeclared constant.
    if "H" in modes_list:
        add("`define MOSAIC_CSR_HAS_H")
    # Ssstateen (the RVA23 named extension, provided with Smstateen's machine
    # level): a profile whose tables declare the state-enable CSRs gets the
    # decode, the registers and the gates; one that does not compiles the whole
    # block out, so an undeclared stateen address stays an illegal instruction
    # instead of becoming silently readable.
    if any(csr["name"].startswith(("mstateen", "sstateen", "hstateen")) for csr in csrs):
        add("`define MOSAIC_CSR_HAS_STATEEN")
    # Same compile-out rule for the Zihpm counter shadows: a profile whose
    # tables declare no hpmcounter row has no MOSAIC_CSR_HPM_FIRST/LAST to name,
    # and the CSR file must not name a constant this package does not declare.
    if hpm_addrs:
        add("`define MOSAIC_CSR_HAS_HPM")
    # Same compile-out rule for the two RVA23 supervisor extensions. `stimecmp`
    # is the CSR Sstc adds; `scountovf` is the CSR Sscofpmf adds. A profile whose
    # tables declare neither (p0) compiles their RTL out entirely.
    if any(csr["name"] == "stimecmp" for csr in csrs):
        add("`define MOSAIC_CSR_HAS_STIMECMP")
    if count_overflow:
        add("`define MOSAIC_CSR_HAS_SSCOFPMF")
    add("")
    add("package mosaic_csr_pkg;")
    add("")
    add("  // This package is compiled into every file that includes it, and a warning is")
    add("  // a failure in this project. The CSR file names only the constants its own")
    add("  // roles need and the testbench table uses the rest, so both the unused-")
    add("  // parameter and unused-signal checks are silenced here rather than at each")
    add("  // include site.")
    add("  /* verilator lint_off UNUSEDPARAM */")
    add("  /* verilator lint_off UNUSEDSIGNAL */")
    add("")
    add("  localparam int unsigned MOSAIC_CSR_COUNT = %d;" % len(csrs))
    add("")
    add("  // Privilege levels, and which of them this profile implements. The RTL reads")
    add("  // \"is there a mode below M\" from here rather than naming a profile.")
    add("  localparam logic [1:0] MOSAIC_PRIV_U = 2'd0;")
    add("  localparam logic [1:0] MOSAIC_PRIV_S = 2'd1;")
    add("  // The hypervisor level H sits between S and M in the CSR privilege")
    add("  // ordering (src/priv-csrs.tex L36-L37): HS-mode is more privileged than")
    add("  // VS-mode, and csr[9:8] = 2 is the lowest level that may access the H and")
    add("  // VS CSRs. The CSR file elevates the nominal S mode to this level when H")
    add("  // is implemented, which is how HS-mode reaches the H CSRs.")
    add("  localparam logic [1:0] MOSAIC_PRIV_H = 2'd2;")
    add("  localparam logic [1:0] MOSAIC_PRIV_M = 2'd3;")
    add("  localparam logic MOSAIC_CSR_HAS_S = 1'b%d;" % (1 if "S" in modes_list else 0))
    add("  localparam logic MOSAIC_CSR_HAS_U = 1'b%d;" % (1 if "U" in modes_list else 0))
    add("  localparam logic MOSAIC_CSR_HAS_H = 1'b%d;" % (1 if "H" in modes_list else 0))
    add("  localparam logic [1:0] MOSAIC_PRIV_LEAST = 2'd%d;"
        % (0 if "U" in modes_list else (1 if "S" in modes_list else 3)))
    if hpm_addrs:
        add("")
        add("  // The Zihpm counter shadows this profile implements, as one range: the ISA")
        add("  // fixes them at 0xC03..0xC1F, and a profile that implements no HPM counter")
        add("  // implements every one of them as read-only zero. This range is what the")
        add("  // CSR file decodes and what its counter gate gates; the per-register")
        add("  // constants below name the same addresses for the testbench.")
        add("  localparam logic [11:0] MOSAIC_CSR_HPM_FIRST = 12'h%03x;" % hpm_addrs[0])
        add("  localparam logic [11:0] MOSAIC_CSR_HPM_LAST  = 12'h%03x;" % hpm_addrs[-1])
    add("")

    for csr in csrs:
        name = csr["name"].upper()
        width = csr["width"]
        access = csr["access"]
        write_legal = access != "ro"
        wmask = effective_csr_wmask(csr, less_privileged, ialign, translation,
                                    count_overflow, hypervisor)
        note = ""
        table_wmask = 0
        if write_legal:
            table_wmask = _bit_mask(csr.get("writable_fields", []), width,
                                    "csr %s writable_fields" % csr["name"]) \
                          | _ialign_writable_mask(csr, ialign) \
                          | derived_writable_bits(csr, less_privileged, translation,
                                                 count_overflow, hypervisor)
        if table_wmask != wmask:
            note = ("  // %s: the table declares bits 0x%X writable, but profile %s has no\n"
                    "  // less-privileged mode for them to name, so every bit is WARL whose\n"
                    "  // only legal value is 0; writes are accepted and canonicalise to 0."
                    % (csr["name"], table_wmask & ~wmask, bundle.name))
        modes_mask = 0
        for mode in csr["modes"]:
            modes_mask |= {"U": 1 << 0, "S": 1 << 1, "H": 1 << 2, "M": 1 << 3}[mode]
        add("  // ---------------------------------------------------------------- %s" % csr["name"])
        reset_value = effective_csr_reset(csr, misa_reset, hypervisor)
        add("  // 0x%03X, %d-bit, access %s, %s, reset 0x%X, modes %s"
            % (csr["address"], width, access, csr["behavior"], reset_value,
               "/".join(sorted(csr["modes"]))))
        if note:
            add(note)
        add("  localparam logic [11:0] MOSAIC_CSR_ADDR_%-11s = 12'h%03x;"
            % (name, csr["address"]))
        add("  localparam logic [63:0] MOSAIC_CSR_RESET_%-10s = %s;"
            % (name, _hex64(reset_value)))
        add("  localparam logic [63:0] MOSAIC_CSR_WMASK_%-10s = %s;"
            % (name, _hex64(wmask)))
        if csr["name"] == "mip":
            # Read-visibility mask for mip: strictly separates read-only
            # hardware-driven pending bits (MEIP bit 11, plus SEIP bit 9 when
            # S-mode exists) from software-writable bits (WMASK_MIP).
            mip_rmask = wmask | (1 << MACHINE_EXT_BIT)
            if less_privileged:
                mip_rmask |= 1 << SUPERVISOR_EXT_BIT
            add("  localparam logic [63:0] MOSAIC_CSR_RMASK_MIP        = %s;"
                % _hex64(mip_rmask))
        add("  localparam logic        MOSAIC_CSR_WRITE_LEGAL_%-2s = 1'b%d;"
            % (name, 1 if write_legal else 0))
        add("  localparam logic [3:0]  MOSAIC_CSR_MODES_%-7s = 4'b%s;"
            % (name, format(modes_mask, "04b")))
        add("  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_R_%-5s = 2'd%d;"
            % (name, csr["min_priv_r"]))
        add("  localparam logic [1:0]  MOSAIC_CSR_MINPRIV_W_%-5s = 2'd%d;"
            % (name, csr["min_priv_w"]))
        add("")

    add("  /* verilator lint_on UNUSEDSIGNAL */")
    add("  /* verilator lint_on UNUSEDPARAM */")
    add("")
    add("endpackage : mosaic_csr_pkg")
    add("")
    add("`endif  // MOSAIC_CSR_PKG_SV_")
    add("")
    return "\n".join(lines)


def render_csr_header(bundle: config_check.Bundle) -> str:
    """Emit the CSR implementation table for the C++ testbench.

    The unit test's independent model needs the same addresses, reset values and
    write masks the RTL uses. Hand-copying them into sim/unit/tb_csr.cpp would be
    a second copy of a configured number -- the thing this project refuses -- so
    they arrive from the same decode of the same table. What stays independent is
    the model's *behaviour*: the WARL canonicalisation, the trap/MRET field
    transitions, the boundary priority and the counter arithmetic are written
    from the contract prose in rtl/core/backend/mosaic_csr.sv and share no code with it.
    """
    profile = bundle.profile
    less_privileged = bool([mode for mode in profile["privilege_modes"] if mode in ("S", "U")])
    ialign = config_check.ialign(bundle)
    csrs = collect_csrs(bundle)
    translation = has_translation(csrs)
    count_overflow = has_count_overflow(csrs)
    hypervisor = has_hypervisor(csrs)

    lines = []
    add = lines.append
    add("// GENERATED FILE - do not edit.")
    add("// Produced by tools/gen_manifest.py --profile %s from the profile's CSR tables." % bundle.name)
    add("//")
    add("// The unit test's shadow model reads its table from here so there is exactly")
    add("// one copy of every CSR address, reset value and write mask in the tree; the")
    add("// model's behaviour is written independently from the RTL's contract.")
    add("")
    add("#ifndef MOSAIC_CSR_TABLE_H_")
    add("#define MOSAIC_CSR_TABLE_H_")
    add("")
    add("#include <stdint.h>")
    add("")
    mip_csr = next((c for c in csrs if c["name"] == "mip"), None)
    mip_wmask_h = (
        effective_csr_wmask(mip_csr, less_privileged, ialign, translation,
                            count_overflow, hypervisor)
        if mip_csr else 0
    )
    mip_rmask_h = mip_wmask_h | (1 << MACHINE_EXT_BIT) | ((1 << SUPERVISOR_EXT_BIT) if less_privileged else 0)
    add("#define MOSAIC_CSR_COUNT %d" % len(csrs))
    add("#define MOSAIC_CSR_RMASK_MIP UINT64_C(0x%016x)" % mip_rmask_h)
    add("")
    add("typedef struct {")
    add("  const char *name;")
    add("  const char *role;         /* what the register is (config_check.CSR_ROLES) */")
    add("  uint16_t    addr;         /* 12-bit CSR number */")
    add("  uint64_t    reset;        /* reset value */")
    add("  uint64_t    wmask;        /* bits software may change */")
    add("  uint8_t     write_legal;  /* 0 = a write is an illegal CSR access */")
    add("  uint8_t     min_priv_r;   /* minimum privilege a read needs */")
    add("  uint8_t     min_priv_w;   /* minimum privilege a write needs */")
    add("} mosaic_csr_desc_t;")
    add("")
    add("static const mosaic_csr_desc_t MOSAIC_CSR_TABLE[MOSAIC_CSR_COUNT] = {")
    for csr in csrs:
        access = csr["access"]
        write_legal = access != "ro"
        wmask = effective_csr_wmask(csr, less_privileged, ialign, translation,
                                    count_overflow, hypervisor)
        reset = effective_csr_reset(csr, csr["reset"], hypervisor)
        add('  { "%s", "%s", 0x%03x, UINT64_C(0x%016x), UINT64_C(0x%016x), %d, %d, %d },'
            % (csr["name"], csr["role"], csr["address"], reset, wmask,
               1 if write_legal else 0, csr["min_priv_r"], csr["min_priv_w"]))
    add("};")
    add("")
    add("#endif  // MOSAIC_CSR_TABLE_H_")
    add("")
    return "\n".join(lines)


def render_csr_rules_header(bundle: config_check.Bundle) -> str:
    """Emit the V-017 rule ledger as a C++ table for CASE=csr.rule_ledger.

    The case is *generated* from the ledger: the driver walks this table, emits
    one stimulus per example, and asserts at the end that every rule was visited.
    A rule therefore cannot be silently skipped -- it would leave the coverage
    count short and fail the case -- and the ledger, not the driver, is the one
    place that says what each relationship is.
    """
    ledger = bundle.csr_rules
    lines = []
    add = lines.append
    add("// GENERATED FILE - do not edit.")
    add("// Produced by tools/gen_manifest.py --profile %s from config/csr/rule_ledger.json." % bundle.name)
    add("//")
    add("// One rule per legality relationship and two examples per rule (positive and")
    add("// negative). The driver builds its program from MOSAIC_CSR_EXAMPLES and its")
    add("// coverage assertion from MOSAIC_CSR_RULE_IDS, so a rule that is added to the")
    add("// ledger without a reachable example fails the case.")
    add("")
    add("#ifndef MOSAIC_CSR_RULES_H_")
    add("#define MOSAIC_CSR_RULES_H_")
    add("")
    add("#include <stdint.h>")
    add("")

    rules = []
    examples = []
    if ledger is not None and ledger.get("profile") == bundle.name:
        rules = ledger["rules"]
        for rindex, rule in enumerate(rules):
            for negative, tag in ((0, "positive"), (1, "negative")):
                examples.append((rindex, negative, rule, rule[tag]))

    add("#define MOSAIC_CSR_RULE_COUNT %d" % len(rules))
    add("#define MOSAIC_CSR_EXAMPLE_COUNT %d" % len(examples))
    add("")
    add("enum { MOSAIC_RULE_STRICT = 0, MOSAIC_RULE_WARL_ALLOWED = 1,")
    add("       MOSAIC_RULE_READ_ONLY = 2, MOSAIC_RULE_ALIAS = 3,")
    add("       MOSAIC_RULE_PERMISSION = 4 };")
    add("enum { MOSAIC_EX_CSRRW = 0, MOSAIC_EX_CSRRS = 1, MOSAIC_EX_CSRRC = 2,")
    add("       MOSAIC_EX_CSRR = 3 };")
    add("enum { MOSAIC_EXP_READ = 0, MOSAIC_EXP_RANGE = 1, MOSAIC_EXP_ADVANCE = 2,")
    add("       MOSAIC_EXP_CANARY = 3 };")
    add("")
    add("typedef struct {")
    add("  uint16_t address;")
    add("  uint8_t  kind;")
    add("  const char *field;")
    add("  const char *clause;")
    add("} mosaic_csr_rule_desc_t;")
    add("")
    add("typedef struct {")
    add("  uint16_t rule;          /* index into MOSAIC_CSR_RULE_IDS */")
    add("  uint8_t  negative;      /* 0 = positive example, 1 = negative */")
    add("  uint8_t  op;            /* MOSAIC_EX_* */")
    add("  uint8_t  traps;         /* illegal-instruction exceptions required */")
    add("  uint8_t  expect_mode;   /* MOSAIC_EXP_* */")
    add("  uint8_t  pre_read;")
    add("  uint8_t  has_forbid;")
    add("  uint16_t target;        /* the CSR the read is aimed at */")
    add("  uint16_t write_target;  /* the CSR the write is aimed at */")
    add("  uint64_t write;")
    add("  uint64_t expect_lo;     /* read/range-min/canary, or advance min_delta */")
    add("  uint64_t expect_hi;     /* range max */")
    add("  uint16_t advance_gap;   /* instructions between the two advance reads */")
    add("  uint64_t forbid;")
    add("} mosaic_csr_example_t;")
    add("")
    if rules:
        add("static const char *const MOSAIC_CSR_RULE_IDS[MOSAIC_CSR_RULE_COUNT] = {")
        for rule in rules:
            add('  "%s",' % rule["id"])
        add("};")
        add("")
        add("static const mosaic_csr_rule_desc_t MOSAIC_CSR_RULES[MOSAIC_CSR_RULE_COUNT] = {")
        kind_index = {"strict": 0, "warl_allowed": 1, "read_only": 2, "alias": 3,
                      "permission": 4}
        for rule in rules:
            add('  { 0x%03x, %d, "%s",'
                % (rule["address"], kind_index[rule["kind"]], rule["field"]))
            add('    "%s" },' % rule["clause"].replace("\\", "\\\\").replace('"', '\\"'))
        add("};")
        add("")
        add("static const mosaic_csr_example_t MOSAIC_CSR_EXAMPLES[MOSAIC_CSR_EXAMPLE_COUNT] = {")
        op_index = {"csrrw": 0, "csrrs": 1, "csrrc": 2, "csrr": 3}
        for rindex, negative, rule, example in examples:
            target = int(example.get("target", "0x%03x" % rule["address"]), 16)
            write_target = int(example.get("write_target", "0x%03x" % target), 16)
            exp = example["expect"]
            if "read" in exp:
                mode, lo, hi, gap = 0, int(exp["read"], 16), 0, 0
            elif "range" in exp:
                mode, lo, hi, gap = 1, int(exp["range"][0], 16), int(exp["range"][1], 16), 0
            elif "advance" in exp:
                mode, lo, hi, gap = 2, int(exp["advance"]["min_delta"]), 0, int(exp["advance"]["gap"])
            else:
                mode, lo, hi, gap = 3, int(exp["canary"], 16), 0, 0
            forbid = int(example["forbid"], 16) if "forbid" in example else 0
            add("  { %d, %d, %d, %d, %d, %d, %d, 0x%03x, 0x%03x,"
                % (rindex, negative, op_index[example["op"]], example["traps"], mode,
                   1 if example.get("pre_read") else 0, 1 if "forbid" in example else 0,
                   target, write_target))
            add("    UINT64_C(0x%016x), UINT64_C(0x%016x), UINT64_C(0x%016x), %d, UINT64_C(0x%016x) },"
                % (int(example["write"], 16), lo, hi, gap, forbid))
        add("};")
    else:
        # No ledger for this profile: the case must fail rather than pass
        # vacuously, so the tables exist but the counts are zero.
        add("static const char *const MOSAIC_CSR_RULE_IDS[1] = { \"(no ledger)\" };")
        add("static const mosaic_csr_rule_desc_t MOSAIC_CSR_RULES[1] = { { 0, 0, \"\", \"\" } };")
        add("static const mosaic_csr_example_t MOSAIC_CSR_EXAMPLES[1] = { { 0, 0, 0, 0, 0, 0, 0, 0, 0,")
        add("  UINT64_C(0), UINT64_C(0), UINT64_C(0), 0, UINT64_C(0) } };")
    add("")
    add("#endif  // MOSAIC_CSR_RULES_H_")
    add("")
    return "\n".join(lines)


def render_platform_header(bundle: config_check.Bundle) -> str:
    """Emit the C-visible platform contract for the simulation harness.

    The memory map and the test protocol reach the harness as generated constants
    rather than as a JSON file parsed at run time, so the harness, the firmware
    and the RTL cannot disagree about where TOHOST lives.
    """
    protocol = bundle.profile["test_protocol"]
    lines = []
    add = lines.append
    add("// GENERATED FILE - do not edit.")
    add("// Produced by tools/gen_manifest.py --profile %s." % bundle.name)
    add("// The memory map and test protocol come from the frozen profile configuration.")
    add("#ifndef MOSAIC_PLATFORM_H_")
    add("#define MOSAIC_PLATFORM_H_")
    add("")
    add("#include <stdint.h>")
    add("")
    add("#define MOSAIC_PROFILE_NAME \"%s\"" % bundle.name)
    add("#define MOSAIC_RESET_VECTOR UINT64_C(0x%x)" % bundle.profile["reset"]["reset_vector"])
    add("")
    add("// ---- core sizing inputs (host reference models) ----")
    for name, value in (
        ("XLEN", bundle.profile["xlen"]),
        ("RENAME_WIDTH", bundle.geometry["rename"]["rename_width"]),
        ("DISPATCH_WIDTH", bundle.geometry["rename"]["dispatch_width"]),
        ("IQ_ENTRIES", bundle.geometry["fabric"]["iq_entries_per_cluster"]),
        ("ALU_PER_CLUSTER", bundle.geometry["fabric"]["alu_per_cluster"]),
        ("MULDIV_UNITS", bundle.geometry["fabric"]["mul_div_units"]),
        ("LSU_UNITS", bundle.geometry["lsu"]["units"]),
        ("VEC_UNITS", bundle.geometry["fabric"].get("vec_units", 1)),
        ("VEC_LANES", (bundle.geometry.get("vector") or {}).get("lanes", 1)),
        ("ROB_ENTRIES", bundle.geometry["rob"]["entries"]),
        ("RETIRE_WIDTH", bundle.geometry["rob"].get(
            "commit_width", bundle.geometry["rename"]["dispatch_width"])),
        ("MAX_UOPS_PER_MACRO", bundle.geometry["rob"]["max_uops_per_macro"]),
        ("INT_PRF_ENTRIES", bundle.geometry["int_prf"]["entries"]),
    ):
        add("#define MOSAIC_CFG_%s %d" % (name, value))
    add("")
    add("// ---- instruction-address alignment (profile property) ----")
    add("// Derived from whether the profile claims C; the CSR write masks of the")
    add("// PC-valued registers follow it (config_check.ialign).")
    add("#define MOSAIC_IALIGN %d" % config_check.ialign(bundle))
    add("")
    # The LR/SC reservation set is a *platform* declaration (config/profiles/
    # <profile>.json), cross-checked against the ACT reference declaration where
    # one ships. It travels here so CASE=lrsc.reservation_progress checks the
    # RTL against the declaration rather than against the RTL's own constant.
    reservation = bundle.profile["reservation"]
    add("// ---- LR/SC reservation set (platform declaration) ----")
    add("// The size below is the profile's declaration, not the RTL's granule")
    add("// constant: the case takes its expected set from here and checks the RTL.")
    add("#define MOSAIC_RESERVATION_SET_SIZE_EXP %d" % reservation["set_size_exp"])
    add("#define MOSAIC_RESERVATION_SET_BYTES %d" % (1 << reservation["set_size_exp"]))
    add("#define MOSAIC_RESERVATION_REQUIRE_EXACT_ADDR %d"
        % (1 if reservation["require_exact_addr"] else 0))
    add("")
    add("// ---- physical memory map ----")
    for region in sorted(bundle.memory["regions"], key=lambda r: r["base"]):
        upper = "MOSAIC_%s_BASE" % region["name"].upper()
        add("#define %-34s UINT64_C(0x%016x)" % (upper, region["base"]))
        add("#define MOSAIC_%-30s UINT64_C(0x%016x)" % (region["name"].upper() + "_SIZE", region["size"]))
        add("#define MOSAIC_%-30s %d" % (region["name"].upper() + "_CACHEABLE",
                                        1 if region["cacheable"] else 0))
        add("#define MOSAIC_%-30s %d" % (region["name"].upper() + "_ATOMIC_GRANULE",
                                        region["atomic_granule"]))
    add("")
    add("// ---- test protocol (must match tests/programs and rtl/soc) ----")
    add("#define MOSAIC_TOHOST          UINT64_C(0x%x)" % protocol["tohost"])
    add("#define MOSAIC_FROMHOST        UINT64_C(0x%x)" % protocol["fromhost"])
    add("#define MOSAIC_SIGNATURE_ADDR  UINT64_C(0x%x)" % protocol["signature"])
    add("#define MOSAIC_SIGNATURE_WORDS %d" % protocol["signature_words"])
    add("#define MOSAIC_TEST_PASS_CODE  UINT32_C(%d)" % protocol["pass_code"])
    add("")
    add("#endif  // MOSAIC_PLATFORM_H_")
    add("")
    return "\n".join(lines)


def _collect_filelist() -> list:
    """Every RTL source under rtl/, packages first, then modules.

    Derived from the tree rather than from a hand-maintained list: see the note
    above `_is_package_source`. The old implementation joined each group's
    repo-relative path onto RTL_ROOT, so `rtl/core/filelist.f` became
    `rtl/rtl/core/filelist.f`, every group was skipped, and the generated list
    was silently empty -- a manifest that reports zero sources while the design
    has twenty is worse than no manifest, because downstream tools trust it.
    """
    found = []
    for base, dirs, files in os.walk(RTL_ROOT):
        dirs[:] = [d for d in dirs if d != "build"]
        for name in files:
            if name.endswith((".sv", ".v")):
                found.append(os.path.join(base, name))
    found.sort()
    packages = [path for path in found if _is_package_source(path)]
    modules = [path for path in found if path not in packages]
    return packages + modules


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True)
    parser.add_argument("--out", help="output directory (default build/<profile>)")
    parser.add_argument(
        "--config-root",
        help="config tree to check against (default: the repository config/); "
        "used by sandboxed negative controls",
    )
    parser.add_argument(
        "--memory-map",
        help="optional memory map JSON overriding profile memory_map_file "
        "(e.g. config/memory/vcu1525_ddr4.json)",
    )
    args = parser.parse_args()

    bundle = config_check.load(
        args.profile,
        config_root=args.config_root,
        memory_map_override=args.memory_map,
    )
    if not bundle.ok:
        for problem in bundle.problems:
            print("ERROR %s" % problem, file=sys.stderr)
        print(
            "refusing to write a build manifest for a configuration that does not check out",
            file=sys.stderr,
        )
        return 1

    # Lockstep fail-closed gate (I-087). The config gate above already rejects
    # an undelivered lockstep request; this second check is the generator's own
    # contract: it must never emit the ordinary-core packages for a profile
    # whose declaration requests redundancy hardware that does not exist.
    safety_mode = config_check.declared_safety_mode(bundle)
    if safety_mode != "none":
        print(
            "ERROR lockstep declaration for %s requests mode %r; no replica/comparator/"
            "shared-domain implementation or acceptance exists (I-088..I-091, V-081..V-084 "
            "undelivered), so this generator refuses to emit an ordinary single-core build "
            "for a requested lockstep profile (docs/stage-9-lockstep-safety.md)"
            % (args.profile, safety_mode),
            file=sys.stderr,
        )
        return 1
    safety_decl = bundle.safety["profiles"][args.profile]

    advertised, pending = config_check.advertised_capabilities(bundle)
    out_dir = args.out or os.path.join(BUILD_ROOT, args.profile)
    rtl_out = os.path.join(out_dir, "rtl")
    os.makedirs(rtl_out, exist_ok=True)

    manifest = {
        "schema_version": 1,
        "profile": args.profile,
        "xlen": bundle.profile["xlen"],
        "isa_string": config_check.isa_string(advertised, bundle.profile["xlen"]),
        "isa_string_claimed": config_check.isa_string(
            bundle.profile["isa_target"]["extensions"], bundle.profile["xlen"]
        ),
        "misa_reset": config_check.misa_value(advertised, bundle.profile["xlen"]),
        "ialign": config_check.ialign(bundle),
        "claimed_capabilities": bundle.profile["isa_target"]["extensions"],
        "advertised_capabilities": advertised,
        "not_yet_implemented": pending,
        "privilege_modes": bundle.profile["privilege_modes"],
        "harts": bundle.profile["harts"],
        "misalignment": bundle.profile["misalignment"],
        "safety": {
            "mode": safety_mode,
            "protected_harts": safety_decl["protected_harts"],
            "protected_resources": safety_decl["protected_resources"],
            "declaration": "config/safety/lockstep.json",
        },
        "reset_vector": bundle.profile["reset"]["reset_vector"],
        "memory_map": [
            {
                "name": region["name"],
                "base": region["base"],
                "size": region["size"],
                "kind": region["kind"],
                "cacheable": region["cacheable"],
                "atomic_granule": region["atomic_granule"],
            }
            for region in sorted(bundle.memory["regions"], key=lambda r: r["base"])
        ],
        "csr_count": bundle.csr_count,
        "geometry": bundle.geometry,
        "tool_versions": tool_versions(),
        "input_hashes": bundle.input_hashes,
    }

    manifest_path = os.path.join(out_dir, "manifest.json")
    with open(manifest_path, "w") as handle:
        json.dump(manifest, handle, indent=2, sort_keys=True)
        handle.write("\n")

    sv_path = os.path.join(rtl_out, "mosaic_cfg_pkg.svh")
    with open(sv_path, "w") as handle:
        handle.write(render_sv_package(bundle, advertised))

    id_path = os.path.join(rtl_out, "mosaic_id_pkg.svh")
    with open(id_path, "w") as handle:
        handle.write(render_sv_id_package(bundle))

    csr_path = os.path.join(rtl_out, "mosaic_csr_pkg.svh")
    with open(csr_path, "w") as handle:
        handle.write(render_sv_csr_package(bundle))

    sim_out = os.path.join(out_dir, "sim")
    os.makedirs(sim_out, exist_ok=True)
    with open(os.path.join(sim_out, "mosaic_platform.h"), "w") as handle:
        handle.write(render_platform_header(bundle))

    with open(os.path.join(sim_out, "mosaic_csr_table.h"), "w") as handle:
        handle.write(render_csr_header(bundle))

    with open(os.path.join(sim_out, "mosaic_csr_rules.h"), "w") as handle:
        handle.write(render_csr_rules_header(bundle))

    sources = _collect_filelist()
    list_path = os.path.join(rtl_out, "filelist.f")
    with open(list_path, "w") as handle:
        for source in sources:
            handle.write("%s\n" % os.path.relpath(source, config_check.REPO_ROOT))

    print("profile %s: wrote %s" % (args.profile, os.path.relpath(manifest_path, config_check.REPO_ROOT)))
    print("  isa_string      : %s" % manifest["isa_string"])
    print("  misa reset      : 0x%016x" % manifest["misa_reset"])
    print("  safety mode     : %s" % safety_mode)
    print("  advertised      : %s" % (", ".join(advertised) or "(none yet)"))
    print("  not yet impl    : %s" % (", ".join(pending) or "(none)"))
    print("  rtl sources     : %d" % len(sources))
    return 0


if __name__ == "__main__":
    sys.exit(main())