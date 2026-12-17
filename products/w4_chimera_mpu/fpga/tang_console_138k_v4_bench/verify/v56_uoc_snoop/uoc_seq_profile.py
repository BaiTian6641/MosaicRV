#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# W1.5 v5.6 dynamic UOC entry-mix & un-folded adjacent-sequence profiler (UL hit stream).
import sys, collections
sys.path.insert(0, __file__.rsplit('/', 1)[0])
from uoc_trace_analyze import segments

SK = ['PAIR_RR', 'PAIR_RI', 'ALU_RR', 'ALU_RI', 'MEM_LD', 'MEM_ST', 'CMP_BR', 'MRK_RUN']
F2 = {0: 'lget', 1: 'lset', 2: 'ltee', 3: 'l3', 4: 'gget', 5: 'gset', 6: 'l6', 7: 'l7'}
F5 = {0: 'block', 1: 'loop', 2: 'if', 3: 'else', 4: 'end', 5: 'br', 6: 'br_if', 7: 'br_table',
      8: 'return', 9: 'call', 10: 'call_ind', 11: 'cf11'}

def kind(ir):
    op = ir & 0x7f
    f3 = (ir >> 12) & 7
    sub = (ir >> 15) & 31
    if op == 0x2b:
        k = SK[(ir >> 7) & 7]
        return 'S.' + k
    if op == 0x0b:
        if f3 == 0:
            return {0: 'alu', 1: 'mul', 2: 'cmp', 7: 'rot'}.get(sub, 'f0s%d' % sub)
        if f3 == 1: return 'const'
        if f3 == 2: return F2[sub & 7] + ('V' if sub < 4 and False else '')
        if f3 == 3: return 'st' if (ir >> 15) & 1 else 'ld'
        if f3 == 4: return 'ret4'
        if f3 == 5: return F5.get(sub, 'cf%d' % sub)
        if f3 == 6: return 'g%d' % sub
        if f3 == 7: return 'simd'
    return 'op%02x' % op

def main():
    path = sys.argv[1]
    want = sys.argv[2:]
    for name, seg in segments(path):
        nl = sum(1 for e in seg if e[0] == 'UL')
        if nl < 1000: continue
        if want and not all(w in name for w in want): continue
        print('=' * 90)
        print(name[:110])
        mix = collections.Counter()
        pairs = collections.Counter()
        prev = None
        nhit = 0
        for e in seg:
            if e[0] != 'UL': continue
            if e[2] != '1':
                continue
            pc = int(e[1], 16); ir = int(e[3], 16); ln = int(e[4]); p2v = e[5] == '1'; p2 = int(e[6], 16)
            k0 = kind(ir)
            nhit += 1
            mix[k0] += 1
            seq = [k0]
            if p2v:
                k1 = kind(p2); mix['p2:' + k1] += 1; seq.append(k1)
            if prev is not None and prev[0] == pc:
                pairs[(prev[1], seq[0])] += 1
            if len(seq) == 2:
                pairs[(seq[0] + '|', seq[1])] += 1
            prev = (pc + ln if not p2v else None, seq[-1])
        print('  hits=%d' % nhit)
        print('  entry mix:', ', '.join('%s=%d' % kv for kv in mix.most_common(40)))
        print('  top sequential (A -> B) un-merged adjacencies:')
        for (a, b), c in pairs.most_common(40):
            print('    %-14s -> %-14s %d' % (a, b, c))

if __name__ == '__main__':
    main()
