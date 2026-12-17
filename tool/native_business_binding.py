#!/usr/bin/env python3
"""Source/binary sidecar for the standard Texo product, outside its signature.

The desktop packager can reuse that exact native executable in a service-only
bundle. No App launch, install, credential lookup or network access.
"""
import argparse,hashlib,json,os,plistlib,subprocess
from pathlib import Path

def sha(path):
    value=hashlib.sha256()
    with path.open('rb') as f:
        while data:=f.read(1<<20):value.update(data)
    return value.hexdigest()

def sources(root):
    values={}
    for directory,children,files in os.walk(root/'app'):
        children[:]=[n for n in children if n not in ['.build','Vendor','.swiftpm']]
        for name in files:
            path=Path(directory)/name
            if name!='kernel_build.h':values[str(path.relative_to(root))]=sha(path)
    return dict(sorted(values.items()))

def digest(values):return hashlib.sha256(json.dumps(values,sort_keys=True).encode()).hexdigest()

def main():
    p=argparse.ArgumentParser();p.add_argument('action',choices=['digest','bind']);p.add_argument('--root',type=Path,required=True);p.add_argument('--app',type=Path);p.add_argument('--expect');p.add_argument('--output',type=Path);a=p.parse_args()
    values=sources(a.root);input_sha=digest(values)
    if a.action=='digest':print(input_sha);return
    if not a.app or not a.output or a.expect!=input_sha:raise SystemExit('Native business inputs changed; no binding written')
    info=plistlib.loads((a.app/'Contents/Info.plist').read_bytes());build=info.get('CFBundleVersion');core=info.get('TexoCoreBuildSHA')
    if not build or build=='unknown' or not core or core=='unknown':raise SystemExit('Exact Native/Core versions required')
    if info.get('TexoNativeBusinessInputSHA')!=input_sha:raise SystemExit('Native Info does not bind this source input')
    directory=a.app/'Contents/MacOS'
    result={'format':1,'inputSHA256':input_sha,'sources':values,'sourceCommit':subprocess.check_output(['git','rev-parse','HEAD'],cwd=a.root,text=True).strip(),'buildSHA':build,'coreBuildSHA':core,'nativeSHA256':sha(directory/'TexoApp'),'coreBinaries':{n:sha(directory/n) for n in ['texo']},'generatorSHA256':sha(Path(__file__)),'installed':False,'published':False,'launched':False}
    a.output.write_text(json.dumps(result,indent=2)+'\n')

if __name__=='__main__':main()
