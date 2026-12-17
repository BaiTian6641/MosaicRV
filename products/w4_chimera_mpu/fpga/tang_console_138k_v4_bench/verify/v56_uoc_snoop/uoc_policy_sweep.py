#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# W1.5 v5.6 UOC replacement/index design-space sweep over `UL`/`UF`/`US`/`UP`
# trace events (2-way skewed-associative vs set-associative variants).
import sys, collections
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from uoc_trace_analyze import segments

IW = 9
SETS = 1 << IW
M = SETS - 1

def i_base(pc):
    return ((((pc >> IW) ^ pc) & 1) << (IW - 1)) | ((pc >> 1) & ((1 << (IW - 1)) - 1))

def f_hi(pc):
    return (pc >> (IW + 1)) & M

def f_hi2(pc):
    return (pc >> (2 * IW + 1)) & M

def rev9(x):
    return int('{:09b}'.format(x)[::-1], 2)

HASH = {
    'base': i_base,
    'xor': lambda pc: i_base(pc) ^ f_hi(pc),
    'xorrev': lambda pc: i_base(pc) ^ rev9(f_hi(pc)),
    'xor2': lambda pc: i_base(pc) ^ f_hi(pc) ^ f_hi2(pc),
    'xorrot': lambda pc: i_base(pc) ^ (((f_hi(pc) << 4) | (f_hi(pc) >> 5)) & M),
}

class Skew:
    """2-way (optionally skewed) cache. pol: 'lru' (per-candidate timestamps, ideal),
    'nru' (per-entry 1b), 'plru0' (1b per idx0), 'plru_set' (classic per-set bit, requires h0==h1)."""
    def __init__(self, h0, h1, pol, learned_bias=False):
        self.h = (HASH[h0], HASH[h1])
        self.pol = pol
        self.bias = learned_bias
        self.tag = [[None] * SETS, [None] * SETS]
        self.ts = [[0] * SETS, [0] * SETS]
        self.ru = [[0] * SETS, [0] * SETS]
        self.lrn = [[0] * SETS, [0] * SETS]
        self.p0 = [0] * SETS
        self.ag = [[0] * SETS, [0] * SETS]
        self.ep = 0
        self.E = int(pol[3:]) if pol.startswith('age') else 0
        self.t = 0
        self.hits = self.miss = 0
        self.last = None  # (way, idx) of last hit for learn marking
    def _idx(self, pc):
        return self.h[0](pc), self.h[1](pc)
    def look(self, pc):
        self.t += 1
        if self.E and (self.t % self.E) == 0: self.ep = (self.ep + 1) & 3
        i = self._idx(pc)
        for w in (0, 1):
            if self.tag[w][i[w]] == pc:
                if self.E: self.ag[w][i[w]] = self.ep
                self.hits += 1
                self.ts[w][i[w]] = self.t
                self.ru[w][i[w]] = 1
                self.p0[i[0]] = 1 if w == 0 else 0  # victim = !w
                self.last = (w, i[w])
                return True
        self.miss += 1
        self.last = None
        return False
    def learn(self):
        if self.last: self.lrn[self.last[0]][self.last[1]] = 1
    def fill(self, pc):
        self.t += 1
        i = self._idx(pc)
        for w in (0, 1):
            if self.tag[w][i[w]] == pc:
                self.ts[w][i[w]] = self.t
                return
        # empty-way first
        cand = [w for w in (0, 1) if self.tag[w][i[w]] is None]
        if cand:
            v = cand[0]
        else:
            if self.bias:
                l0, l1 = self.lrn[0][i[0]], self.lrn[1][i[1]]
                if l0 != l1:
                    v = 0 if l1 else 1
                    self._put(v, i[v], pc); return
            if self.pol == 'lru':
                v = 0 if self.ts[0][i[0]] <= self.ts[1][i[1]] else 1
            elif self.pol == 'nru':
                r0, r1 = self.ru[0][i[0]], self.ru[1][i[1]]
                if r0 and r1:
                    self.ru[0][i[0]] = 0; self.ru[1][i[1]] = 0
                    v = 1 if self.ts[0][i[0]] > self.ts[1][i[1]] else 0  # tie -> fall back
                    v = (self.t & 1)
                elif r0:
                    v = 1
                else:
                    v = 0
            elif self.pol == 'plru0':
                v = self.p0[i[0]]
            elif self.pol.startswith('age'):
                # 2-bit epoch stamps per entry, epoch advances every E events
                a0 = (self.ep - self.ag[0][i[0]]) & 3
                a1 = (self.ep - self.ag[1][i[1]]) & 3
                if a0 != a1:
                    v = 0 if a0 > a1 else 1
                else:
                    v = self.p0[i[0]]
            elif self.pol == 'rand':
                v = (self.t * 2654435761 >> 7) & 1
            else:
                raise ValueError(self.pol)
        self._put(v, i[v], pc)
        self.p0[i[0]] = 1 - v
    def _put(self, w, idx, pc):
        if self.pol.startswith('age'): self.ag[w][idx] = self.ep
        self.tag[w][idx] = pc
        self.ts[w][idx] = self.t
        self.ru[w][idx] = 1
        self.lrn[w][idx] = 0

class VictimWrap:
    def __init__(self, inner, n):
        self.c = inner; self.n = n; self.v = collections.OrderedDict(); self.hits = self.miss = 0
        self.vh = 0
    def look(self, pc):
        if self.c.look(pc):
            self.hits += 1; return True
        if pc in self.v:
            self.hits += 1; self.vh += 1; self.c.miss -= 1
            del self.v[pc]
            self._fill_inner(pc)
            return True
        self.miss += 1; return False
    def _fill_inner(self, pc):
        i = self.c._idx(pc)
        ev = None
        # find what will be evicted
        old = (self.c.tag[0][i[0]], self.c.tag[1][i[1]])
        self.c.fill(pc)
        new = (self.c.tag[0][i[0]], self.c.tag[1][i[1]])
        for o, n in zip(old, new):
            if o is not None and o != n: ev = o
        if ev is not None:
            self.v[ev] = 1
            if len(self.v) > self.n: self.v.popitem(last=False)
    def fill(self, pc):
        if pc in self.v: del self.v[pc]
        self._fill_inner(pc)
    def learn(self):
        self.c.learn()

def main():
    path = sys.argv[1]
    cfgs = [
        ('xrev/xrev lru', lambda: Skew('xorrev', 'xorrev', 'lru')),
        ('skew base/xrev lru', lambda: Skew('base', 'xorrev', 'lru')),
        ('skew base/xrev plru0', lambda: Skew('base', 'xorrev', 'plru0')),
        ('skew base/xrev age256', lambda: Skew('base', 'xorrev', 'age256')),
        ('skew base/xrev age1024', lambda: Skew('base', 'xorrev', 'age1024')),
        ('skew xor/xrev age256', lambda: Skew('xor', 'xorrev', 'age256')),
        ('skew xor/xrev age1024', lambda: Skew('xor', 'xorrev', 'age1024')),
        ('skew xor/xrev age4096', lambda: Skew('xor', 'xorrev', 'age4096')),
        ('base/base lru (=RTL ideal)', lambda: Skew('base', 'base', 'lru')),
        ('base/base plru0 (RTL-like)', lambda: Skew('base', 'base', 'plru0')),
        ('xor/xor lru', lambda: Skew('xor', 'xor', 'lru')),
        ('xor/xor plru0', lambda: Skew('xor', 'xor', 'plru0')),
        ('skew base/xor lru', lambda: Skew('base', 'xor', 'lru')),
        ('skew base/xor nru', lambda: Skew('base', 'xor', 'nru')),
        ('skew base/xor plru0', lambda: Skew('base', 'xor', 'plru0')),
        ('skew xor/xorrev lru', lambda: Skew('xor', 'xorrev', 'lru')),
        ('skew xor/xorrev plru0', lambda: Skew('xor', 'xorrev', 'plru0')),
        ('skew xor/xorrot plru0', lambda: Skew('xor', 'xorrot', 'plru0')),
        ('skew xor/xorrot nru', lambda: Skew('xor', 'xorrot', 'nru')),
        ('skew xor/xorrev plru0+bias', lambda: Skew('xor', 'xorrev', 'plru0', True)),
        ('xor/xor plru0+bias', lambda: Skew('xor', 'xor', 'plru0', True)),
        ('skew xor/xorrev plru0+vc8', lambda: VictimWrap(Skew('xor', 'xorrev', 'plru0'), 8)),
        ('xor/xor plru0+vc16', lambda: VictimWrap(Skew('xor', 'xor', 'plru0'), 16)),
    ]
    want = sys.argv[2:]
    for name, seg in segments(path):
        nl = sum(1 for e in seg if e[0] == 'UL')
        if nl < 1000: continue
        if want and not any(w in name for w in want): continue
        print('=' * 90)
        print(name[:100])
        hits = sum(1 for e in seg if e[0] == 'UL' and e[2] == '1')
        print('  RTL hit%%=%.2f miss=%d' % (100.0 * hits / nl, nl - hits))
        ms = [(n, f()) for n, f in cfgs]
        for e in seg:
            k = e[0]
            if k == 'UL':
                pc = int(e[1], 16)
                for _, m in ms: m.look(pc)
            elif k == 'UF':
                pc = int(e[1], 16)
                for _, m in ms: m.fill(pc)
            elif k == 'US' or k == 'UP':
                for _, m in ms: m.learn()
        for n, m in ms:
            print('  %-30s hit%%=%.2f miss=%d' % (n, 100.0 * m.hits / max(1, m.hits + m.miss), m.miss))

if __name__ == '__main__':
    main()
