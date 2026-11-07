import json
import sys
from pathlib import Path
sys.path.insert(0,str(Path.cwd()/'tools'))
import run_unit
entry=run_unit.load_registry()['cases']['p0.finite_random']
run_unit.VERILATOR_FLAGS[run_unit.VERILATOR_FLAGS.index('--build-jobs')+1]='6'
run_unit.VERILATOR_FLAGS[run_unit.VERILATOR_FLAGS.index('-CFLAGS')+1]+=' -g -O0'
log,identity=run_unit.build_case('p0','p0.finite_random.debug',entry)
out=Path('results/replays/finite_core_consumer/debug')
out.mkdir(parents=True,exist_ok=True)
(out/'build.log').write_text(log)
(out/'build_identity.json').write_text(json.dumps(identity,indent=2)+'\n')
print('Diagnostic-only native debug binary built; no case execution or acceptance')
print('binary: build/p0/unit/p0.finite_random.debug/p0.finite_random.debug')
