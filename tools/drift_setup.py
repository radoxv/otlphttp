#!/usr/bin/env python3
"""Explicit owner-controlled DRIFT bootstrap; never auto-approve."""
import argparse
import shutil
import subprocess
from verify_drift import verified_cli
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
UP = ROOT / '.vendor/drift'
REV = (ROOT / 'tools/drift/revision').read_text().strip()
def run(*args, cwd=ROOT):
    subprocess.run(args, cwd=cwd, check=True)
def verify():
    got = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=UP, text=True).strip()
    if got != REV:
        raise SystemExit('DRIFT checkout revision mismatch')
    if subprocess.check_output(['git', 'status', '--porcelain'], cwd=UP, text=True).strip():
        raise SystemExit('DRIFT checkout is modified')
p = argparse.ArgumentParser(description=__doc__)
p.add_argument('action', choices=['fetch', 'check', 'governance'])
a = p.parse_args()
if a.action == 'fetch':
    if UP.exists():
        verify()
    else:
        UP.parent.mkdir(exist_ok=True)
        run('git', 'clone', '--no-checkout', 'https://github.com/rad-ox/drift.git', str(UP))
        run('git', 'checkout', '--detach', REV, cwd=UP)
        verify()
elif a.action == 'check':
    cli = verified_cli()
    run(cli, 'check', '.drift')
    print('All .drift drafts checked. Owner must review and run drift approve explicitly.')
else:
    verify()
    target = ROOT / 'governance'
    if target.exists():
        raise SystemExit('governance already exists; no overwrite')
    target.mkdir()
    for sub in ['workflows/drift-protected-gate.yml', 'workflows/drift-blackbox-acceptance.yml', 'governance/ruleset-anti-false-green.json', 'governance/CODEOWNERS.drift']:
        shutil.copyfile(UP / 'templates' / sub, target / Path(sub).name)
    shutil.copyfile(UP / 'LICENSE', target / 'LICENSE.upstream')
    print('Inactive templates copied. Follow docs/governance.md before activation.')
