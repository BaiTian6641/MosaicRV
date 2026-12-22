#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Conflict-Aware Chimera UOC Set-Alias Analyzer & Minimal Layout Stagger Tool.

Models the exact skewed-XOR set-indexing & round-robin replacement behavior of
`rtl/core/chimera/mosaic_chimera_uop_cache.sv` (default 512 entries, 4 ways, 128 sets,
`SET_W=7`, `TAG_PC_LO=7`, optional `UOC_WAY4_HI_XOR_EN`), detects hard 4-way
alias overflows (e.g. 1/2/4/8/16 MiB stride collisions) and partial way-slot
contention via bipartite maximum matching + RR simulation, and computes minimal
alignment-preserving byte-padding offsets to eliminate UOC conflict thrashing
at ZERO hardware cost.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import random
from typing import Dict, Iterable, List, Optional, Sequence, Tuple


@dataclass(frozen=True)
class UocConfig:
    entries: int = 512
    ways: int = 4
    skewed_xor_ways: bool = True
    way4_hi_xor_en: bool = False

    @property
    def sets(self) -> int:
        return max(1, self.entries // max(1, self.ways))

    @property
    def set_w(self) -> int:
        return max(1, (self.sets - 1).bit_length())

    @property
    def tag_pc_lo(self) -> int:
        return self.set_w

    @property
    def way4_hi_lo(self) -> int:
        return 20 if (20 + self.set_w) <= 32 else (32 - self.set_w)


@dataclass(frozen=True)
class HotBlock:
    name: str
    base_pc: int
    size_bytes: int = 16
    align: int = 4
    weight: float = 1.0
    # Relative superblock entry offsets within this block (default [0]).
    entry_offsets: Tuple[int, ...] = (0,)


def base_set_hash(pc: int, cfg: UocConfig) -> int:
    """Alignment-agnostic bijective base set hash (`pc[SET_W-1:0] ^ pc[SET_W+1:2]`)."""
    mask = (1 << cfg.set_w) - 1
    pc32 = pc & 0xFFFFFFFF
    return (pc32 & mask) ^ ((pc32 >> 2) & mask)


def skewed_set_hash(pc: int, way: int, cfg: UocConfig) -> int:
    """Exact bit-for-bit Python model of `mosaic_chimera_uop_cache.sv::skewed_set_hash`."""
    mask = (1 << cfg.set_w) - 1
    pc32 = pc & 0xFFFFFFFF
    base_v = base_set_hash(pc32, cfg)
    skew_v = 0
    if cfg.skewed_xor_ways:
        w = way & 3
        if w == 1:
            skew_v = (pc32 >> (cfg.tag_pc_lo + 2)) & mask
        elif w == 2:
            skew_v = (pc32 >> (cfg.tag_pc_lo + 4)) & mask
        elif w == 3:
            skew_v = (pc32 >> (cfg.tag_pc_lo + 6)) & mask
            if cfg.way4_hi_xor_en:
                skew_v ^= (pc32 >> cfg.way4_hi_lo) & mask
    return base_v ^ skew_v


def candidate_slots(pc: int, cfg: UocConfig) -> Tuple[int, ...]:
    """Return physical slot indices `(way * SETS + set)` for all ways."""
    return tuple(w * cfg.sets + skewed_set_hash(pc, w, cfg) for w in range(cfg.ways))


def _bipartite_max_matching(adj: Sequence[Sequence[int]]) -> Tuple[int, Dict[int, int]]:
    """Exact Kuhn augmenting-path maximum matching: left=entries, right=physical UOC slots."""
    match_r: Dict[int, int] = {}

    def dfs(u: int, seen: set[int]) -> bool:
        for v in adj[u]:
            if v in seen:
                continue
            seen.add(v)
            if v not in match_r or dfs(match_r[v], seen):
                match_r[v] = u
                return True
        return False

    matched = 0
    for u in range(len(adj)):
        if dfs(u, set()):
            matched += 1
    return matched, match_r


def simulate_uoc_rr(
    trace_pcs: Sequence[int],
    cfg: UocConfig,
    *,
    warmup_passes: int = 1,
    measure_passes: int = 8,
) -> Dict[str, int]:
    """Cycle-exact functional model of `mosaic_chimera_uop_cache.sv` tag & RR replacement."""
    valid = [False] * (cfg.ways * cfg.sets)
    tags = [0] * (cfg.ways * cfg.sets)
    rr_way = [0] * cfg.sets
    tag_shift = cfg.tag_pc_lo

    def access(pc: int) -> bool:
        pc32 = pc & 0xFFFFFFFF
        tag = pc32 >> tag_shift
        slots = candidate_slots(pc32, cfg)
        for s in slots:
            if valid[s] and tags[s] == tag:
                return True
        # Miss -> refill using exact comb_rf_way policy (empty way first, else rr_way[base_set])
        bset = base_set_hash(pc32, cfg)
        chosen_w: Optional[int] = None
        for w in range(cfg.ways):
            if not valid[slots[w]]:
                chosen_w = w
                break
        if chosen_w is None:
            chosen_w = rr_way[bset]
        s_rf = slots[chosen_w]
        valid[s_rf] = True
        tags[s_rf] = tag
        if cfg.ways > 1:
            rr_way[bset] = 0 if (chosen_w == cfg.ways - 1) else (chosen_w + 1)
        return False

    for _ in range(warmup_passes):
        for pc in trace_pcs:
            access(pc)

    hits = 0
    misses = 0
    for _ in range(measure_passes):
        for pc in trace_pcs:
            if access(pc):
                hits += 1
            else:
                misses += 1
    return {"hits": hits, "misses": misses, "accesses": hits + misses}


def analyze_layout(
    blocks: Sequence[HotBlock],
    cfg: UocConfig = UocConfig(),
    offsets: Optional[Sequence[int]] = None,
) -> Dict[str, object]:
    """Analyze UOC set-alias conflicts, bipartite feasibility, and RR miss rate."""
    if offsets is None:
        offsets = [0] * len(blocks)
    assert len(offsets) == len(blocks)

    entry_pcs: List[int] = []
    entry_weights: List[float] = []
    entry_labels: List[str] = []
    entry_slots: List[Tuple[int, ...]] = []
    slot_to_entries: Dict[int, List[int]] = {}
    full_tuple_groups: Dict[Tuple[int, ...], List[int]] = {}

    for bi, (blk, delta) in enumerate(zip(blocks, offsets)):
        for off in blk.entry_offsets:
            pc = (blk.base_pc + delta + off) & 0xFFFFFFFF
            idx = len(entry_pcs)
            slots = candidate_slots(pc, cfg)
            entry_pcs.append(pc)
            entry_weights.append(blk.weight)
            entry_labels.append(f"{blk.name}+0x{off:x}")
            entry_slots.append(slots)
            for s in slots:
                slot_to_entries.setdefault(s, []).append(idx)
            full_tuple_groups.setdefault(slots, []).append(idx)

    matched, _ = _bipartite_max_matching(entry_slots)
    overflow_entries = len(entry_pcs) - matched

    shared_slots = {s: ids for s, ids in slot_to_entries.items() if len(ids) > 1}
    weighted_slot_contention = 0.0
    for ids in shared_slots.values():
        for i in range(len(ids)):
            for j in range(i + 1, len(ids)):
                weighted_slot_contention += entry_weights[ids[i]] * entry_weights[ids[j]]

    full_alias_cliques = [
        {
            "slots": list(tup),
            "size": len(ids),
            "entries": [entry_labels[i] for i in ids],
            "pcs_hex": [f"0x{entry_pcs[i]:08x}" for i in ids],
        }
        for tup, ids in full_tuple_groups.items()
        if len(ids) > cfg.ways
    ]

    rr = simulate_uoc_rr(entry_pcs, cfg, warmup_passes=2, measure_passes=16) if entry_pcs else {
        "hits": 0, "misses": 0, "accesses": 0
    }
    rr_hit_rate = (100.0 * rr["hits"] / rr["accesses"]) if rr["accesses"] > 0 else 100.0

    return {
        "config": {
            "entries": cfg.entries,
            "ways": cfg.ways,
            "sets": cfg.sets,
            "set_w": cfg.set_w,
            "skewed_xor_ways": cfg.skewed_xor_ways,
            "way4_hi_xor_en": cfg.way4_hi_xor_en,
        },
        "num_blocks": len(blocks),
        "num_superblocks": len(entry_pcs),
        "max_bipartite_matching": matched,
        "overflow_entries": overflow_entries,
        "feasible_zero_conflict": (overflow_entries == 0),
        "shared_slot_count": len(shared_slots),
        "weighted_slot_contention": round(weighted_slot_contention, 6),
        "full_alias_cliques": full_alias_cliques,
        "rr_sim_hits": rr["hits"],
        "rr_sim_misses": rr["misses"],
        "rr_sim_hit_rate_pct": round(rr_hit_rate, 3),
        "total_padding_bytes": int(sum(offsets)),
        "max_padding_bytes": int(max(offsets)) if offsets else 0,
    }


def compute_stagger_offsets(
    blocks: Sequence[HotBlock],
    cfg: UocConfig = UocConfig(),
    *,
    max_pad_bytes: int = 512,
    keep_same_page: bool = True,
    page_bytes: int = 4096,
) -> Tuple[List[int], Dict[str, object]]:
    """Compute minimal alignment-preserving byte padding offsets to eliminate UOC aliasing.

    Algorithm:
      1. Order hot blocks by descending weight (hottest blocks claim minimal padding first;
         the hottest block stays at offset 0 whenever possible).
      2. Greedily place each block at the smallest `align`-aligned `delta in [0, max_pad_bytes]`
         that minimizes:
           (a) hard bipartite matching deficit (must be 0 whenever achievable),
           (b) RR-conflict risk / shared-slot pressure against already-placed superblocks,
           (c) page crossing penalty (if `keep_same_page` is True),
           (d) byte padding `delta` (preferring exact 0 bytes when conflict-free!).
      3. Perform a local refinement pass to re-check whether any block with residual RR misses
         can move to a zero-miss offset within `max_pad_bytes`.
    """
    n = len(blocks)
    if n == 0:
        return [], analyze_layout(blocks, cfg, [])

    order = sorted(range(n), key=lambda i: (-blocks[i].weight, i))
    offsets = [0] * n
    placed_slots_weight: Dict[int, float] = {}
    placed_slot_cnt: Dict[int, int] = {}
    placed_adj: List[Tuple[int, ...]] = []

    for bi in order:
        blk = blocks[bi]
        align = max(1, blk.align)
        base_page = blk.base_pc // page_bytes
        best_key: Optional[Tuple[int, float, int, int, int]] = None
        best_delta = 0
        best_slots_list: List[Tuple[int, ...]] = []

        for delta in range(0, max_pad_bytes + 1, align):
            new_pc = (blk.base_pc + delta) & 0xFFFFFFFF
            end_page = (new_pc + max(1, blk.size_bytes) - 1) // page_bytes
            crosses_page = 1 if (keep_same_page and (end_page != base_page)) else 0

            cand_entries: List[Tuple[int, ...]] = []
            internal_overlap = 0
            local_seen: set[int] = set()
            w_pen = 0.0
            cnt_pen = 0
            for off in blk.entry_offsets:
                slots = candidate_slots(new_pc + off, cfg)
                cand_entries.append(slots)
                for s in slots:
                    if s in local_seen:
                        internal_overlap += 1
                    local_seen.add(s)
                    if s in placed_slots_weight:
                        w_pen += blk.weight * placed_slots_weight[s]
                        cnt_pen += placed_slot_cnt[s]

            # Fast exact feasibility check only when there is any slot overlap
            if cnt_pen == 0 and internal_overlap == 0:
                deficit = 0
            else:
                test_adj = placed_adj + cand_entries
                m, _ = _bipartite_max_matching(test_adj)
                deficit = len(test_adj) - m

            key = (deficit, round(w_pen, 6), cnt_pen + internal_overlap, crosses_page, delta)
            if best_key is None or key < best_key:
                best_key = key
                best_delta = delta
                best_slots_list = cand_entries
                if deficit == 0 and cnt_pen == 0 and internal_overlap == 0 and crosses_page == 0:
                    break  # Provably optimal (0 conflict, 0 page cross, minimal delta)!

        offsets[bi] = best_delta
        for slots in best_slots_list:
            placed_adj.append(slots)
            for s in slots:
                placed_slots_weight[s] = placed_slots_weight.get(s, 0.0) + blk.weight
                placed_slot_cnt[s] = placed_slot_cnt.get(s, 0) + 1

    report = analyze_layout(blocks, cfg, offsets)

    # Refinement pass if RR replacement still encounters misses despite feasible matching
    if report["rr_sim_misses"] > 0:
        for bi in reversed(order):
            blk = blocks[bi]
            align = max(1, blk.align)
            base_page = blk.base_pc // page_bytes
            cur_rep = report
            best_d = offsets[bi]
            best_score = (
                int(cur_rep["overflow_entries"]),
                int(cur_rep["rr_sim_misses"]),
                int(cur_rep["shared_slot_count"]),
                best_d,
            )
            for delta in range(0, max_pad_bytes + 1, align):
                if delta == offsets[bi]:
                    continue
                if keep_same_page:
                    end_p = ((blk.base_pc + delta) + max(1, blk.size_bytes) - 1) // page_bytes
                    if end_p != base_page:
                        continue
                trial = list(offsets)
                trial[bi] = delta
                rep = analyze_layout(blocks, cfg, trial)
                sc = (
                    int(rep["overflow_entries"]),
                    int(rep["rr_sim_misses"]),
                    int(rep["shared_slot_count"]),
                    delta,
                )
                if sc < best_score:
                    best_score = sc
                    best_d = delta
                    report = rep
                    if sc[0] == 0 and sc[1] == 0 and sc[2] == 0:
                        break
            offsets[bi] = best_d
            if report["rr_sim_misses"] == 0:
                break

    return offsets, report


def verify_bijectivity(cfg: UocConfig, sample_hi_tags: int = 64) -> bool:
    """Prove `skewed_set_hash` is a strict 1-to-1 bijection on `pc[SET_W-1:0]` for fixed tag."""
    rng = random.Random(27301)
    n_lo = 1 << cfg.set_w
    test_tags = [0, 1, 0x15, 0x3F, (1 << (32 - cfg.tag_pc_lo)) - 1]
    for _ in range(sample_hi_tags):
        test_tags.append(rng.randrange(0, 1 << (32 - cfg.tag_pc_lo)))
    for tag in test_tags:
        hi = tag << cfg.tag_pc_lo
        for way in range(cfg.ways):
            seen = {skewed_set_hash(hi | lo, way, cfg) for lo in range(n_lo)}
            if len(seen) != n_lo:
                return False
    return True


def run_self_test() -> Dict[str, object]:
    cfg_stock = UocConfig(entries=512, ways=4, skewed_xor_ways=True, way4_hi_xor_en=False)
    cfg_xor4 = UocConfig(entries=512, ways=4, skewed_xor_ways=True, way4_hi_xor_en=True)

    # 1. Bijectivity proofs (0 extra tag bits!)
    assert verify_bijectivity(cfg_stock), "Stock skewed_set_hash bijectivity failed"
    assert verify_bijectivity(cfg_xor4), "Way-4 PC[26:20] XOR skewed_set_hash bijectivity failed"

    # 2. Astra 5-block 1/2/4/8/16 MiB stride aliasing vs software stagger vs Way-4 XOR
    stride_results = {}
    for kib in (128, 256, 512, 1024, 2048, 4096, 8192, 16384):
        blks = [HotBlock(f"blk{i}", 0x00040000 + i * kib * 1024, size_bytes=16, align=4) for i in range(5)]
        rep_stock = analyze_layout(blks, cfg_stock)
        rep_xor4 = analyze_layout(blks, cfg_xor4)
        offs, rep_stag = compute_stagger_offsets(blks, cfg_stock)
        if kib >= 1024:
            assert rep_stock["overflow_entries"] == 1 and rep_stock["rr_sim_misses"] > 0, f"{kib}KiB should overflow"
            assert rep_xor4["overflow_entries"] == 0 and rep_xor4["rr_sim_misses"] == 0, f"{kib}KiB xor4 should resolve"
        else:
            assert rep_stock["overflow_entries"] == 0 and rep_stock["rr_sim_misses"] == 0
        assert rep_stag["overflow_entries"] == 0 and rep_stag["rr_sim_misses"] == 0
        assert rep_stag["shared_slot_count"] == 0
        stride_results[f"{kib}KiB"] = {
            "stock_overflow": rep_stock["overflow_entries"],
            "stock_rr_hit_pct": rep_stock["rr_sim_hit_rate_pct"],
            "xor4_rr_hit_pct": rep_xor4["rr_sim_hit_rate_pct"],
            "stagger_offsets": offs,
            "stagger_total_pad_bytes": rep_stag["total_padding_bytes"],
            "stagger_rr_hit_pct": rep_stag["rr_sim_hit_rate_pct"],
        }

    # 3. Exact adversarial Way-4 XOR cancellation ring:
    #    PC[17:0] == 0 (Ways 0..2 collide to set 0) and PC[26:25] == PC[19:18] (Way-3 XOR cancels to set 0!).
    adv_vas = (0x02040000, 0x060C0000, 0x0A040000, 0x08000000, 0x04080000)
    adv_blks = [HotBlock(f"adv{b}", adv_vas[b], 16, 4) for b in range(5)]
    adv_stock = analyze_layout(adv_blks, cfg_stock)
    adv_xor4 = analyze_layout(adv_blks, cfg_xor4)
    adv_offs, adv_stag = compute_stagger_offsets(adv_blks, cfg_xor4)
    adv_stag_stock = analyze_layout(adv_blks, cfg_stock, adv_offs)
    assert adv_stock["overflow_entries"] == 0 and adv_stock["rr_sim_misses"] == 0
    assert adv_xor4["overflow_entries"] == 1 and adv_xor4["rr_sim_hit_rate_pct"] == 0.0
    assert adv_stag["rr_sim_misses"] == 0 and adv_stag["shared_slot_count"] == 0
    assert adv_stag_stock["rr_sim_misses"] == 0 and adv_stag_stock["shared_slot_count"] == 0

    # 4. Randomized ASLR 20-seed multi-block sweep (including 1 MiB page-aligned modules)
    rng = random.Random(20261213)
    aslr_ok = 0
    aslr_stock_fail = 0
    aslr_xor4_fail = 0
    for seed in range(20):
        base = (rng.randrange(1, 128) << 20) | (rng.randrange(0, 16) << 12)
        blks = [
            HotBlock(f"m{i}", base + i * (1 << 20), size_bytes=32, align=4, weight=1.0 / (i + 1), entry_offsets=(0, 16))
            for i in range(6)
        ]
        rs = analyze_layout(blks, cfg_stock)
        rx = analyze_layout(blks, cfg_xor4)
        _, rst = compute_stagger_offsets(blks, cfg_stock)
        if rs["rr_sim_misses"] > 0:
            aslr_stock_fail += 1
        if rx["rr_sim_misses"] > 0:
            aslr_xor4_fail += 1
        assert rst["overflow_entries"] == 0 and rst["rr_sim_misses"] == 0
        aslr_ok += 1

    # 5. Skewed hotspot distribution (8 hot loops of varying sizes 16B..64B, weights 40%..2%)
    weights = [0.40, 0.25, 0.15, 0.08, 0.05, 0.03, 0.02, 0.02]
    sizes = [64, 48, 32, 32, 16, 16, 16, 16]
    hot_blks = [
        HotBlock(
            f"hot{i}",
            0x00100000 + i * 0x00100000,
            size_bytes=sizes[i],
            align=4,
            weight=weights[i],
            entry_offsets=tuple(range(0, sizes[i], 16)),
        )
        for i in range(8)
    ]
    hot_stock = analyze_layout(hot_blks, cfg_stock)
    hot_xor4 = analyze_layout(hot_blks, cfg_xor4)
    hot_offs, hot_stag = compute_stagger_offsets(hot_blks, cfg_stock)
    assert hot_stock["overflow_entries"] > 0
    assert hot_stag["overflow_entries"] == 0 and hot_stag["rr_sim_misses"] == 0

    return {
        "status": "PASS",
        "bijectivity_stock": True,
        "bijectivity_way4_xor": True,
        "strides": stride_results,
        "adversarial_way4_cancel": {
            "stock_rr_hit_pct": adv_stock["rr_sim_hit_rate_pct"],
            "xor4_rr_hit_pct": adv_xor4["rr_sim_hit_rate_pct"],
            "stagger_offsets": adv_offs,
            "stagger_rr_hit_pct": adv_stag["rr_sim_hit_rate_pct"],
        },
        "aslr_20seed_6x2sb": {
            "seeds_tested": 20,
            "stock_thrash_seeds": aslr_stock_fail,
            "xor4_thrash_seeds": aslr_xor4_fail,
            "stagger_zero_miss_seeds": aslr_ok,
        },
        "skewed_8loop_hotspot": {
            "num_superblocks": hot_stock["num_superblocks"],
            "stock_overflow": hot_stock["overflow_entries"],
            "stock_rr_hit_pct": hot_stock["rr_sim_hit_rate_pct"],
            "xor4_overflow": hot_xor4["overflow_entries"],
            "xor4_rr_hit_pct": hot_xor4["rr_sim_hit_rate_pct"],
            "stagger_offsets": hot_offs,
            "stagger_total_pad_bytes": hot_stag["total_padding_bytes"],
            "stagger_rr_hit_pct": hot_stag["rr_sim_hit_rate_pct"],
        },
    }


def _load_blocks_json(path: str) -> List[HotBlock]:
    data = json.loads(open(path, "r", encoding="utf-8").read())
    out: List[HotBlock] = []
    for item in data["blocks"]:
        pc_raw = item["base_pc"]
        pc = int(pc_raw, 0) if isinstance(pc_raw, str) else int(pc_raw)
        offs = tuple(int(o, 0) if isinstance(o, str) else int(o) for o in item.get("entry_offsets", [0]))
        out.append(HotBlock(
            name=str(item["name"]),
            base_pc=pc,
            size_bytes=int(item.get("size_bytes", 16)),
            align=int(item.get("align", 4)),
            weight=float(item.get("weight", 1.0)),
            entry_offsets=offs,
        ))
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--self-test", action="store_true", help="Run built-in verification suite")
    ap.add_argument("--analyze", type=str, default=None, help="JSON block-list file to analyze")
    ap.add_argument("--stagger", type=str, default=None, help="JSON block-list file to stagger")
    ap.add_argument("--way4-hi-xor", action="store_true", help="Model UOC_WAY4_HI_XOR_EN=1")
    ap.add_argument("--max-pad", type=int, default=512, help="Max per-block byte padding")
    args = ap.parse_args()

    if args.self_test:
        res = run_self_test()
        print(json.dumps(res, indent=2))
        return 0

    cfg = UocConfig(way4_hi_xor_en=args.way4_hi_xor)
    if args.analyze:
        blks = _load_blocks_json(args.analyze)
        print(json.dumps(analyze_layout(blks, cfg), indent=2))
        return 0
    if args.stagger:
        blks = _load_blocks_json(args.stagger)
        before = analyze_layout(blks, cfg)
        offs, after = compute_stagger_offsets(blks, cfg, max_pad_bytes=args.max_pad)
        print(json.dumps({
            "before": before,
            "stagger_offsets": [
                {"name": b.name, "base_pc": f"0x{b.base_pc:08x}", "pad_bytes": d, "new_pc": f"0x{b.base_pc + d:08x}"}
                for b, d in zip(blks, offs)
            ],
            "after": after,
        }, indent=2))
        return 0

    ap.print_help()
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
