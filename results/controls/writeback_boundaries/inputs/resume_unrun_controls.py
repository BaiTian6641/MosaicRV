import hashlib, json, pathlib, subprocess, sys
root = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0,str(root/'tools'))
import run_fp_controls as builder
import run_unit
from mosaic import build_identity
case = 'wb.same_bank_many_producers'
entry = run_unit.load_registry()['cases'][case]
controls = [(None,None),('STALE_WRITES','PRF write port'),('DUP_WRITES','PRF write port'),('ROB_STALE_WRITES','PRF write port'),('WAKE_NO_WRITE','wu_valid'),('SAMEBANK_DROP','never published'),('RT_TAG_ONLY','ready-table'),('WR_CTR_PUB','o_wr_ctr')]
results = json.loads((root/'results/controls/writeback_boundaries/summary.json').read_text())['records']
shipping = results[0]['binary_sha256']
stale_log = (root/'results/controls/writeback_boundaries/STALE_WRITES/run.log').read_text()
results[1]['first_failure'] = next(line for line in stale_log.splitlines() if line.startswith('MISMATCH'))
results[1]['accepted'] = results[1]['observed_exit'] == 1 and results[1]['binary_sha256'] != shipping and 'PRF write port' in results[1]['first_failure'] and results[1]['inputs_unchanged'] and '-DMOSAIC_WB_MUTANT_STALE_WRITES' in results[1]['build_command']
assert results[0]['accepted'] and results[1]['accepted']
for name,semantic in controls[2:]:
    label = name or 'shipping'
    define = 'MOSAIC_WB_MUTANT_'+name if name else None
    build = root/'build/p0/wb_boundary_controls'/label
    out = root/'results/controls/writeback_boundaries'/label
    design = build_identity.design_description(str(root),'p0')
    sources = build_identity.case_source_hashes(str(root),entry,run_unit.SHARED_CPP)
    out.mkdir(parents=True,exist_ok=True)
    log = builder.build('p0',case,entry,[define] if define else [],str(build))
    (out/'build.log').write_text(log)
    binary = build/case
    digest = hashlib.sha256(binary.read_bytes()).hexdigest()
    command = [str(binary),'--case',case,'--out',str(out),'--seed','1','--max-cycles',str(entry.get('max_cycles',100000))]
    observed = subprocess.run(command,cwd=root,capture_output=True,text=True,timeout=120)
    runlog = observed.stdout+observed.stderr
    first = next((line for line in runlog.splitlines() if line.startswith('MISMATCH')), builder.first_failure(runlog))
    record = {'label':label,'define':define,'build_command':(build/'build_command.txt').read_text(),'run_command':command,'binary_sha256':digest,'observed_exit':observed.returncode,'first_failure':first}
    record['design_build_id'] = build_identity.description_id(design)
    record['source_sha256'] = sources
    record['inputs_unchanged'] = design == build_identity.design_description(str(root),'p0') and sources == build_identity.case_source_hashes(str(root),entry,run_unit.SHARED_CPP)
    (out/'run.log').write_text(runlog)
    if name is None:
        accepted = observed.returncode==0 and ('RESULT PASS '+case) in runlog and record['inputs_unchanged']
        shipping = digest
    else:
        accepted = observed.returncode==1 and digest!=shipping and semantic in first and ('RESULT FAIL '+case) in runlog and ('-D'+define) in record['build_command'] and record['inputs_unchanged']
    record['accepted'] = accepted
    results.append(record)
    (out/'observation.json').write_text(json.dumps(record,indent=1)+'\n')
    print(label,'PASS' if accepted else 'MISS',first,flush=True)
    if not accepted:
        break
summary = {'scope':'actual WB durable-value/identity/holding/count boundaries; obsolete EARLY_WAKE unauthorized-write alias removed, no full RVA claim','records':results}
(root/'results/controls/writeback_boundaries/summary.json').write_text(json.dumps(summary,indent=1)+'\n')
sys.exit(0 if len(results)==len(controls) and all(row['accepted'] for row in results) else 1)
