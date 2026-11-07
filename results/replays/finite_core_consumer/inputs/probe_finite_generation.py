import sys
import time
from pathlib import Path
sys.path.insert(0, str(Path.cwd() / 'tools'))
from mosaic import p0_finite_corpus as corpus
from mosaic import p0_finite_emit as emit
start = time.monotonic()
for case in corpus.DIRECTED():
    print('DIRECTED', case['id'], flush=True)
    built = corpus.directed_case_program(case)
    results = corpus.run_case(built)
    emit.directed_golden(case, built, results)
print('DIRECTED_PASS elapsed', time.monotonic()-start, flush=True)
for seed in [0,1,2,3,998,999]:
    print('RANDOM',seed,flush=True)
    generated = corpus.generate_random(seed)
    built = corpus.random_case_program(generated)
    results = corpus.run_case(built)
    emit.random_golden(generated,built,results)
    print('SEED_PASS',seed,'targets',len(generated['coverage']['target_trace']),'elapsed',time.monotonic()-start,flush=True)
