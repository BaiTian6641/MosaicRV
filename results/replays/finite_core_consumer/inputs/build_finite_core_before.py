import json
import sys
from pathlib import Path
sys.path.insert(0,str(Path.cwd()/'tools'))
import run_unit
case = 'p0.finite_random'
registry = run_unit.load_registry()
entry = registry['cases'][case]
run_unit.VERILATOR_FLAGS[run_unit.VERILATOR_FLAGS.index('--build-jobs')+1] = '6'
log, identity = run_unit.build_case('p0',case,entry)
out = Path('results/replays/finite_core_consumer/before')
out.mkdir(parents=True,exist_ok=True)
(out/'build.log').write_text(log)
(out/'build_identity.json').write_text(json.dumps(identity,indent=2)+'\n')
print('Compiled real p0 finite Core consumer before checkpoint/tail repairs')
print('binary:',Path('build/p0/unit')/case/case)
print('sha256:',identity['test_binary_sha256'])
