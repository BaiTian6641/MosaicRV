#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# W1.5 v5.6 UOC trace analyzer: replays `UL`/`UF` events emitted by
# mcu_bsram_uoc (-DV56_UOC_TRACE) through alternative index/replacement models.
import sys, collections

def segments(path):
    seg = []
    name = None
    for line in open(path, errors='replace'):
        if len(line) >= 2 and line[0] == 'U' and line[1] in 'LFSPXD' and (len(line) == 2 or line[2] in ' \n'):
            seg.append(line.split())
        elif '[V55_BENCH_ROW]' in line or '[WCET' in line or 'ROW' in line:
            yield line.strip()[:160], seg
            seg = []
    yield 'TAIL', seg

class Cache:
    def __init__(self, sets, ways, idxf, pol='lru', bias=False):
        self.sets, self.ways, self.idxf, self.pol, self.bias = sets, ways, idxf, pol, bias
        self.s = [collections.OrderedDict() for _ in range(sets)]
        self.h = self.m = 0
    def look(self, pc):
        st = self.s[self.idxf(pc)]
        if pc in st:
            st.move_to_end(pc); self.h += 1; return True
        self.m += 1; return False
    def fill(self, pc, val=0):
        st = self.s[self.idxf(pc)]
        if pc in st:
            st.move_to_end(pc); st[pc] = max(st[pc], val); return
        if len(st) >= self.ways:
            if self.bias:
                # prefer evicting non-learned (val==0) LRU-most entry
                vic = None
                for k, v in st.items():
                    if v == 0: vic = k; break
                if vic is None: vic = next(iter(st))
                del st[vic]
            else:
                st.popitem(last=False)
        st[pc] = val
    def learn(self, pc):
        st = self.s[self.idxf(pc)]
        if pc in st: st[pc] = 1

def idx_base(iw):
    def f(pc):
        return (((pc >> iw) ^ pc) & 1) << (iw - 1) | ((pc >> 1) & ((1 << (iw - 1)) - 1))
    return f

def idx_xor(iw):
    b = idx_base(iw)
    def f(pc):
        return b(pc) ^ ((pc >> (iw + 1)) & ((1 << iw) - 1))
    return f

def run(seg, models):
    for ev in seg:
        if ev[0] == 'UL':
            pc = int(ev[1], 16)
            for m in models.values(): m.look(pc)
        elif ev[0] == 'UF':
            pc = int(ev[1], 16)
            for m in models.values(): m.fill(pc)
        elif ev[0] == 'UX':
            pass

def main():
    path = sys.argv[1]
    want = sys.argv[2:] if len(sys.argv) > 2 else None
    for name, seg in segments(path):
        nl = sum(1 for e in seg if e[0] == 'UL')
        if nl < 1000: continue
        if want and not any(w in name for w in want): continue
        hits = sum(1 for e in seg if e[0] == 'UL' and e[2] == '1')
        print('=' * 100)
        print(name)
        print('  RTL lookups=%d hits=%d miss=%d hit%%=%.2f fills=%d sup=%d pair=%d flush=%d' % (
            nl, hits, nl - hits, 100.0 * hits / nl, sum(1 for e in seg if e[0] == 'UF'),
            sum(1 for e in seg if e[0] == 'US'), sum(1 for e in seg if e[0] == 'UP'),
            sum(1 for e in seg if e[0] == 'UX')))
        # distinct PCs, never-filled misses
        filled = set(int(e[1], 16) for e in seg if e[0] == 'UF')
        miss_pc = collections.Counter(int(e[1], 16) for e in seg if e[0] == 'UL' and e[2] == '0')
        nf = sum(c for p, c in miss_pc.items() if p not in filled)
        allpc = set(int(e[1], 16) for e in seg if e[0] == 'UL')
        print('  distinct lookup PCs=%d distinct filled=%d misses-at-never-filled-PCs=%d' % (len(allpc), len(filled), nf))
        print('  PC range %x..%x' % (min(allpc), max(allpc)))
        models = {
            'base512x2_lru': Cache(512, 2, idx_base(9)),
            'xor512x2_lru': Cache(512, 2, idx_xor(9)),
            'base256x4_lru': Cache(256, 4, idx_base(8)),
            'xor256x4_lru': Cache(256, 4, idx_xor(8)),
            'fa1024_lru': Cache(1, 1024, lambda pc: 0),
            'base2048x2_lru(4096)': Cache(2048, 2, idx_base(11)),
            'fa_inf': Cache(1, 1 << 30, lambda pc: 0),
        }
        run(seg, models)
        for k, m in models.items():
            print('  %-24s hit%%=%.2f miss=%d' % (k, 100.0 * m.h / max(1, m.h + m.m), m.m))
        print('  top miss PCs:', ' '.join('%x:%d' % (p, c) for p, c in miss_pc.most_common(12)))

if __name__ == '__main__':
    main()
