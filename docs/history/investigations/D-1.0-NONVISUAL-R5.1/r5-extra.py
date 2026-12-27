"""Run python3.12 -B /path/to/r5-extra.py from D f8638b0.
Read-only D input, temporary model fixtures. No weights or model execution.
New module approval only simulated in disposable fixture, as in repository tests.
"""
import json, hashlib, shutil, subprocess
from pathlib import Path
import sys
sys.path.insert(0,str(Path.cwd()))
from scripts.tests.test_registered_text import RegisteredText, read, write, generate, tools, CATALOG, INDEX
from scripts.tests.test_model_materials import ModelMaterials

def simulate_review(f,entry,module):
    h=read(f.history)
    h["releases"].append({"source":"fixture","added":{entry["id"]:tools["module_registration_digest"](entry,module)}})
    write(f.history,h)

def attempt(f,name,base=None):
    try:
        out=generate(f.root,require_review=True)
    except ValueError as err:
        print(name,'REJECTED',err)
        return
    print(name,'ACCEPTED', "changed " + str([p.name for p in out if out[p]!=base[p]]) if base else '')
    return out

def cli_check(f,name,repin_catalog=False):
    # Run the repository's real strict CLI with a separate disposable root.
    script=f.root/'scripts/generate-text-nodes.py'
    script.parent.mkdir(exist_ok=True)
    shutil.copyfile(tools['ROOT']/'scripts/generate-text-nodes.py',script)
    for key in ['INDEX','BACKEND']:
        path=tools[key]
        (f.root/path).parent.mkdir(parents=True,exist_ok=True)
        shutil.copyfile(tools['ROOT']/path,f.root/path)
    if repin_catalog:
        f.stamp.write_text(hashlib.sha256(f.catalog.read_bytes()).hexdigest()+'\n')
    p=subprocess.run([sys.executable,'-B',str(script),'--review'],cwd=f.root,capture_output=True,text=True)
    print('cli',name,'ACCEPTED' if p.returncode==0 else 'REJECTED',p.returncode)
    return p.returncode

def dev_profile(f):
    assert cli_check(f,'original')==0
    for ident in ('flux2-klein-4b-q8','flux2-dev-bf16'):
        cat = json.loads(f.before[CATALOG])
        entry = next(e for e in cat['entries'] if e['id']==ident)
        entry['acquisitionDisclosure']['access']='publicRepo'
        write(f.catalog,cat)
        cli_check(f,ident+'-invalid-access-with-new-catalog-stamp',True)

def originals(f):
    base = attempt(f,'original-20')
    assert base and len(read(f.catalog)['entries'])==20
    for ident in ('flux2-klein-4b-q8','flux2-dev-bf16'):
        cat = read(f.catalog)
        entry = next(e for e in cat['entries'] if e['id']==ident)
        disclosure=entry['acquisitionDisclosure']
        summary=disclosure['summaryKey']
        apache='modelAcquisition.summary.apache'
        disclosure['summaryKey']=apache
        write(f.catalog,cat)
        attempt(f,ident+'-apache-summary-key',base)
        f.catalog.write_bytes(base[CATALOG].encode())
        path=f.locales[1]
        for field,src,dst in [('claims',summary,apache),('spec','modelManagement.catalog.'+ident+'.spec','modelManagement.catalog.flux2-klein-4b-bf16.spec' if ident.endswith('q8') else 'modelManagement.catalog.flux2-klein-4b-q8.spec')]:
            d=read(path)
            d['strings'][src]=d['strings'][dst]
            write(path,d)
            attempt(f,ident+'-wrong-zh-'+field,base)
            cli_check(f,ident+"-wrong-zh-"+field)
            path.write_bytes((tools["ROOT"]/path.relative_to(f.root)).read_bytes())
    assert generate(f.root,require_review=True)==base

def register_text(f):
    e,m=f.add_text_module()
    simulate_review(f,e,m)
    attempt(f,'text-base',f.before)

def text_name(f,engine):
    f.engine=engine
    e,m=f.add_text_module()
    simulate_review(f,e,m)
    result=attempt(f,'signed-text-backendID-'+engine,f.before)
    if result:
        assert 'backendID: "'+engine+'"' in result[INDEX]

def register_image(f):
    stamp=CATALOG.with_suffix('.sha256')
    (f.root/stamp).write_bytes((tools["ROOT"]/stamp).read_bytes())
    e,m=f.module()
    simulate_review(f,e,m)
    base=attempt(f,'image-base')
    assert base
    e['offered']=False
    write(f.root/CATALOG,f.original)
    out=attempt(f,'image-legacy-offered-in-catalog',base)
    if out:
        assert any(e['id'] in line and "offered: true" in line for line in out[INDEX].splitlines())
    e.pop('offered')
    write(f.root/CATALOG,f.original)
    write(f.root/e['provenance'],dict(m,offered=False))
    out=attempt(f,'image-offered-in-module',base)
    assert any(e['id'] in line and "offered: false" in line for line in out[INDEX].splitlines())

def run(cls,func,*args):
    f=cls()
    try:
        f.setUp()
        func(f,*args)
    finally:
        f.doCleanups()

if __name__=='__main__':
    run(RegisteredText,originals)
    run(RegisteredText,dev_profile)
    run(RegisteredText,register_text)
    for engine in ['qwen2','mlx.text','mlx.image.flux2-klein']:
        run(RegisteredText,text_name,engine)
    run(ModelMaterials,register_image)
