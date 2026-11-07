from pathlib import Path
import json
import subprocess
import sys
root=Path.cwd()
sys.path.insert(0,str(root/'tools'))
from run_sail_difftest import CALIBRATION_EXPECTATION
out_root=root/'results/controls/sail_reference/current_mstatus_mask'
rows=[]
for control in ['memory_byte','rd_value','pc','insn_bits','pc_after','csr_value','store_data','mstatus_reset_retained']:
    elf='build/sail_mstatus_write_unchanged.elf' if control=='mstatus_reset_retained' else 'build/vector_fp_slide_reference.elf'
    out=out_root/control
    command=[sys.executable,'tools/run_sail_difftest.py','--profile','p3','--elf',elf,'--case-id','nemu.vector_fp_slide','--out-dir',str(out),'--calibrate',control]
    run=subprocess.run(command,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
    print(run.stdout,end='',flush=True)
    record=json.loads((out/'run.json').read_text())
    expected={CALIBRATION_EXPECTATION[control]}
    if control=='csr_value': expected.add('CSR_MSTATUS_FIELD_MISMATCH')
    failures=record.get('failure_reasons',[])
    caught=run.returncode==1 and record.get('verdict')=='FAIL' and bool(failures) and failures[0]['reason'] in expected
    rows.append({'control':control,'command':command,'observed_exit':run.returncode,'record':str((out/'run.json').relative_to(root)),'caught':caught,'first_failure':failures[0] if failures else None})
out_root.mkdir(parents=True,exist_ok=True)
(out_root/'summary.json').write_text(json.dumps({'positives':['results/reference/sail_vector_fp_slide_mstatus_after/run.json','results/replays/sail_mstatus_write/positive_after/run.json'],'controls':rows,'all_caught':all(row['caught'] for row in rows)},indent=2)+'\n')
print('PASS all8 current Sail calibration controls' if all(row['caught'] for row in rows) else 'FAIL Sail calibration campaign')
sys.exit(0 if all(row['caught'] for row in rows) else 1)
