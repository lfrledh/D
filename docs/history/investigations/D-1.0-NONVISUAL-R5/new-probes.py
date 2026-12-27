"""D @ b7c7857 extra generator probes. From root of D run python3 -B /path/to/new-probes.py.
Only temp copies are edited. No downloads, Swift, app run or verification of model files.
Review simulations append one synthetic registration to a TEMP copy of the history, as in repo tests.
"""
import hashlib, json, sys
from pathlib import Path
sys.path.insert(0, str(Path.cwd()))
from scripts.tests.test_text_nodes import TextNodes, CATALOG, LANG, TOOLS, generate, write

def load(p):
    return json.loads(p.read_bytes())

def digest(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True, separators=(',',':')).encode()).hexdigest()

def simulate_review(f,e,module=None):
    p=f.nodes/'published-recipes.json'
    records=load(p)
    pin=TOOLS['registration_digest'](e,{})
    if module:
        pin=digest([pin,{k:v for k,v in module.items() if k!='offered'}])
    records['releases'].append({'source':'simulation','added':{e['id']:pin}})
    write(p,records)

def examine(f,name,strict=True,base=None):
    try:
        out=generate(f.root,require_review=strict)
    except ValueError as exc:
        print(name,'REJECTED',exc)
        return
    delta='' if base is None else 'changed outputs: '+str([p.name for p in out if out[p]!=base.get(p)])
    print(name,'ACCEPTED',delta)
    return out

def offers(f):
    base=examine(f,'normal-20')
    cat=load(f.root/CATALOG)
    for ident in ['flux2-klein-4b-q8','flux2-dev-bf16']:
        e=next(i for i in cat['entries'] if i['id']==ident)
        p=f.root/e['provenance']
        orig=load(p)
        write(p,dict(orig,offered=False))
        examine(f,ident+'-withdraw',base=base)
        write(p,orig)
    e=next(i for i in cat['entries'] if i['id']=='flux2-klein-4b-q8')
    other=next(i for i in cat['entries'] if i['id']=='flux2-klein-4b-bf16')
    d=e['acquisitionDisclosure']
    d['summaryKey']=other['acquisitionDisclosure']['summaryKey']
    write(f.root/CATALOG,cat)
    examine(f,'q8-unverified-with-bf16-summary',base=base)

def shards(f):
    cat,e,m=f.add_klein()
    assert examine(f,'normal-add',False)
    for size in (9,128):
        for doc in (e,m):
            shards=[x for x in doc['files'] if x['path'].endswith('.safetensors')]
            for i,x in enumerate(shards):
                x.update(size=size,sha256=hashlib.sha256(bytes([i+1])*size).hexdigest())
        write(f.root/CATALOG,cat)
        write(f.root/e['provenance'],m)
        examine(f,'all-%dx%d-byte-shards'%(len(shards),size),False)
    examine(f,'strict-before-simulated-review')
    simulate_review(f,e)
    examine(f,'strict-after-simulated-review')

def module(f):
    cat=load(f.root/CATALOG)
    src=next(i for i in cat['entries'] if i['id']=='flux2-klein-4b-q8')
    p=f.root/'ModelNodes/Image/local-study/module.json'
    p.parent.mkdir(parents=True)
    files=[dict(path='parameters.bin',size=32,digestAlgorithm='sha256',sha256='c'*64)]
    revision='c'*40
    disclosure=json.loads(json.dumps(src['acquisitionDisclosure']).replace(src['revision'],revision).replace(src['repository'],'Example/Study'))
    e=dict(src,id='local-study',repository='Example/Study',revision=revision,files=files,
           workflowIdentity='image:'+revision,title='Study',provenance=p.relative_to(f.root).as_posix(),
           modelSpec='Study CPU F32',acquisitionDisclosure=disclosure)
    e.pop('imageProfile')
    cat['entries'].append(e)
    write(f.root/CATALOG,cat)
    for loc in ('en','zh-Hans'):
        lang=f.root/LANG/(loc+'.json')
        o=load(lang)
        for key in ('memory','spec'):
            o['strings']['modelManagement.catalog.local-study.'+key]='Study CPU F32'
        write(lang,o)
    m=dict(backendID='org.study.cpu',version='1.0',recipe='linear-v1',device='CPU',precision='F32',
           operationVersion=1,operation=e['workflowProfileID'],identity=e['workflowIdentity'],offered=True,filesSHA256=digest(files))
    write(p,m)
    simulate_review(f,e,m)
    base=examine(f,'normal-f32-module')
    k='modelManagement.catalog.local-study.spec'
    old=o['strings'][k]
    o['strings'][k]='FLUX.2 Klein 4B · Q8'
    write(lang,o)
    examine(f,'f32-module-chinese-spec-is-klein-q8',base=base)
    o['strings'][k]=old
    write(lang,o)
    e['acquisitionDisclosure']=dict(disclosure,checkedAt='2026-02-29')
    write(f.root/CATALOG,cat)
    examine(f,'f32-module-invalid-date',base=base)
    e['acquisitionDisclosure']=src['acquisitionDisclosure']
    write(f.root/CATALOG,cat)
    examine(f,'f32-module-source-is-klein-q8',base=base)
    # Reuse backend, with new v2 API, leaving v1 registration available.
    e['acquisitionDisclosure']=disclosure
    folder=f.root/'ModelNodes/Image/local-study-next'
    folder.mkdir(parents=True)
    file2=folder/'module.json'
    rev2='e'*40
    e2=json.loads(json.dumps(e).replace(revision,rev2).replace('local-study','local-study-next'))
    # Ensure distinct identities, payloads, summaries and metadata.
    e2['files'][0].update(size=64,sha256='e'*64)
    e2['title']='Study Next'
    m2=dict(m,identity=e2['workflowIdentity'],filesSHA256=digest(e2['files']),version='2.0')
    cat['entries'].append(e2)
    write(f.root/CATALOG,cat)
    write(file2,m2)
    for loc in ('en','zh-Hans'):
        lang=f.root/LANG/(loc+'.json')
        o=load(lang)
        for key in ('memory','spec'):
            o['strings']['modelManagement.catalog.local-study-next.'+key]='Study Next CPU F32'
        write(lang,o)
    simulate_review(f,e2,m2)
    out=examine(f,'same-backend-mixed-versions-1-and-2',base=base)
    if out:
        lines=[line for line in out[TOOLS['INDEX']].splitlines() if 'org.study.cpu' in line]
        assert len(lines)==2 and all('offered: true' in line for line in lines)
        assert all(any('version: "' + v + '"' in line for line in lines) for v in ['1.0','2.0'])

for group in [offers,shards,module]:
    fixture=TextNodes()
    fixture.setUp()
    try:
        stamp=CATALOG.with_suffix('.sha256')
        (fixture.root/stamp).write_bytes((Path.cwd()/stamp).read_bytes())
        group(fixture)
    finally:
        fixture.doCleanups()
