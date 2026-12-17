#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# W1.5 v5.6 UOC sweep #2: "miss episode" metric (~= cold dispatches) over set-assoc hashes,
# skewed ways and small FF victim buffers.
import sys, collections
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from uoc_trace_analyze import segments
from uoc_policy_sweep import HASH, Skew, VictimWrap, i_base, f_hi, rev9, M

def rot(x, r):
    return ((x << r) | (x >> (9 - r))) & M

HASH['xrev'] = lambda pc: i_base(pc) ^ rev9(f_hi(pc))
HASH['xrev2'] = lambda pc: i_base(pc) ^ rev9(f_hi(pc)) ^ ((pc >> 19) & M)
HASH['xrot3'] = lambda pc: i_base(pc) ^ rot(f_hi(pc), 3)
HASH['xrot5'] = lambda pc: i_base(pc) ^ rot(f_hi(pc), 5)
HASH['xrevx'] = lambda pc: i_base(pc) ^ rev9(f_hi(pc)) ^ f_hi(pc)

def main():
    path = sys.argv[1]
    want = sys.argv[2:]
    cfgs = [
        ('base', lambda: Skew('base', 'base', 'lru')),
        ('xor', lambda: Skew('xor', 'xor', 'lru')),
        ('xrev', lambda: Skew('xrev', 'xrev', 'lru')),
        ('xrev2', lambda: Skew('xrev2', 'xrev2', 'lru')),
        ('xrot3', lambda: Skew('xrot3', 'xrot3', 'lru')),
        ('xrot5', lambda: Skew('xrot5', 'xrot5', 'lru')),
        ('xrevx', lambda: Skew('xrevx', 'xrevx', 'lru')),
        ('skew base/xrev LRU-ideal', lambda: Skew('base', 'xrev', 'lru')),
        ('skew xor/xrev LRU-ideal', lambda: Skew('xor', 'xrev', 'lru')),
        ('xrev+vc4', lambda: VictimWrap(Skew('xrev', 'xrev', 'lru'), 4)),
        ('xrev+vc8', lambda: VictimWrap(Skew('xrev', 'xrev', 'lru'), 8)),
        ('xrev+vc16', lambda: VictimWrap(Skew('xrev', 'xrev', 'lru'), 16)),
        ('base+vc16', lambda: VictimWrap(Skew('base', 'base', 'lru'), 16)),
    ]
    for name, seg in segments(path):
        nl = sum(1 for e in seg if e[0] == 'UL')
        if nl < 1000: continue
        if want and not all(w in name for w in want): continue
        print('=' * 80)
        print(name[:100])
        ms = [(n, f(), [0]) for n, f in cfgs]
        last = None
        for e in seg:
            k = e[0]
            if k == 'UL':
                pc = int(e[1], 16)
                for _, m, ep in ms:
                    h = m.look(pc)
                    if not h and last != pc: ep[0] += 1
                last = pc
            elif k == 'UF':
                pc = int(e[1], 16)
                for _, m, _ in ms: m.fill(pc)
        print('  RTL dispatches(UD)=%d' % len(set()) if False else '', end='')
        for n, m, ep in ms:
            print('  %-26s miss-episodes=%7d  lookup-hit%%=%.2f' % (n, ep[0], 100.0 * m.hits / max(1, m.hits + m.miss)))

if __name__ == '__main__':
    main()
