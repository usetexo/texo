#!/usr/bin/env python3
"""Apply the recorded ctx patch without modifying the pinned upstream checkout."""
import hashlib
import json
import pathlib
import subprocess
import sys

source, output = (pathlib.Path(p).resolve() for p in sys.argv[1:])
root = pathlib.Path(__file__).resolve().parent.parent
metadata = json.loads((root / 'network/engine.json').read_text())['texo_patch']
original = source / metadata['source']
patch = root / metadata['path']
for path, expected in [(original, metadata['source_sha256']), (patch, metadata['sha256'])]:
    if hashlib.sha256(path.read_bytes()).hexdigest() != expected:
        raise SystemExit('network overlay input hash mismatch: ' + str(path))
output.mkdir(parents=True, exist_ok=True)
patched = output / 'local.go'
if patched.exists():
    patched.unlink()
subprocess.run(['patch', '-s', '-o', str(patched), str(original), str(patch)], check=True)
(output / 'overlay.json').write_text(json.dumps({'Replace': {str(original): str(patched)}}, indent=2) + '\n')
