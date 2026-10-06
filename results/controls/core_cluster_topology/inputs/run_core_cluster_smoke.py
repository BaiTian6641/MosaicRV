import json, pathlib, subprocess, sys
sandbox = pathlib.Path(sys.argv[1])
root = sandbox.parent.parent
profile_path = sandbox / 'config/profiles/p2.json'
geometry_path = sandbox / 'config/geometry/p2.json'
profile = json.loads(profile_path.read_text())
geometry = json.loads(geometry_path.read_text())
results = []
for count in (1, 2, 3, 4):
    profile['clusters'] = count
    geometry['fabric']['clusters'] = count
    profile_path.write_text(json.dumps(profile, indent=1) + '\n')
    geometry_path.write_text(json.dumps(geometry, indent=1) + '\n')
    generation = subprocess.run([sys.executable, str(sandbox / 'tools/gen_manifest.py'), '--profile', 'p2'], cwd=sandbox, capture_output=True, text=True)
    if generation.returncode:
        print(generation.stdout + generation.stderr, flush=True)
        sys.exit(generation.returncode)
    for case in ('fp.precise_flags_and_boxing', 'rvv.fp_core'):
        run = subprocess.run([sys.executable, str(sandbox / 'tools/run_unit.py'), '--profile', 'p2', '--case', case], cwd=sandbox, capture_output=True, text=True)
        print('clusters=%d %s' % (count, run.stdout), flush=True)
        destination = root / 'results/controls/core_cluster_topology' / ('count%d' % count) / case
        destination.mkdir(parents=True, exist_ok=True)
        record_path = sandbox / 'results/unit' / case / 'p2/result.json'
        record = json.loads(record_path.read_text()) if record_path.exists() else None
        item = {'clusters': count, 'case': case, 'observed_exit': run.returncode, 'stdout': run.stdout, 'stderr': run.stderr, 'record': record}
        (destination / 'observation.json').write_text(json.dumps(item, indent=1) + '\n')
        results.append(item)
        if run.returncode:
            sys.exit(run.returncode)
    (root / 'results/controls/core_cluster_topology' / ('count%d' % count) / 'profile.json').write_text(profile_path.read_text())
    (root / 'results/controls/core_cluster_topology' / ('count%d' % count) / 'geometry.json').write_text(geometry_path.read_text())
(root / 'results/controls/core_cluster_topology/summary.json').write_text(json.dumps({'scope': 'same scalar/vector FP programs at ordinary generated logical-p2 cluster counts1..4; not full fabric/RVA23 sign-off', 'results': results}, indent=1) + '\n')
print('PASS eight real Core consumers across cluster counts1..4', flush=True)
