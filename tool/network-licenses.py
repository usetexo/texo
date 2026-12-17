#!/usr/bin/env python3
"""Collect network engine and ctx application compression licenses."""
import io,json,os,pathlib,subprocess,sys,tarfile
source,output=map(pathlib.Path,sys.argv[1:])
data=subprocess.check_output(['go','list','-tags=ts_include_cli','-deps','-json','./cmd/tailscaled'],cwd=source,text=True)
decoder=json.JSONDecoder();modules={};offset=0
while offset<len(data):
    while offset<len(data) and data[offset].isspace(): offset+=1
    if offset==len(data): break
    package,offset=decoder.raw_decode(data,offset)
    module=package.get('Module')
    if module and module.get('Dir'): modules[module['Path']]=module
with tarfile.open(output,'w:gz') as archive:
    root=pathlib.Path(__file__).resolve().parent.parent
    for file in ['network/engine.json','network/operator.patch','network/compression-LICENSES.txt']:
        archive.add(root/file,arcname='texo/'+pathlib.Path(file).name,recursive=False)
    for name,module in sorted(modules.items()):
        directory=pathlib.Path(module['Dir']);prefix=name.replace('/','_')
        files=[p for p in directory.iterdir() if p.is_file() and p.name.upper().startswith(('LICENSE','COPYING','NOTICE','AUTHORS'))]
        for file in files: archive.add(file,arcname=prefix+'/'+file.name,recursive=False)
    goroot=pathlib.Path(subprocess.check_output(['go','env','GOROOT'],text=True).strip())
    archive.add(goroot/'LICENSE',arcname='go/LICENSE',recursive=False)
    manifest=json.dumps({name:{k:v for k,v in m.items() if k in ('Path','Version','Sum')} for name,m in modules.items()},indent=2).encode()
    info=tarfile.TarInfo('modules.json');info.size=len(manifest);info.mode=0o644;archive.addfile(info,io.BytesIO(manifest))
