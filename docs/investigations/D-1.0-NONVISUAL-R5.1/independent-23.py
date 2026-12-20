"""From D at f8638b0 run with Python 3.12 -B and D_TEST_TEMP_DIR outside the source tree.
Independent catalog integration experiment, not a build or a Swift model run.
"""
from pathlib import Path
import gzip, json, hashlib, sys, subprocess as sp, runpy, tempfile, tarfile, io, os
pin='f8638b0c6378832be587cfe0fb96fcff16cb6b48'
root=Path.cwd()
r5=Path('docs/investigations/D-1.0-NONVISUAL-R5')
kit=runpy.run_path(str(r5/'verify-current.py'))
r4=kit['AUDIT']
cat=kit['CATALOG']
hist=Path('ModelNodes/Text/published-recipes.json')
def check():
    assert sys.version_info >= (3,12) and __debug__
    assert sp.check_output(['git','rev-parse','HEAD']).decode().strip()==pin
    assert not any(os.environ.get(k) for k in ('GIT_DIR','GIT_WORK_TREE','GIT_INDEX_FILE','GIT_COMMON_DIR','GIT_OBJECT_DIRECTORY'))
    for d in ('scripts','ModelNodes','Packages/UI/Sources/UI/Resources/Localization',str(r5)):
        assert not sp.check_output(['git','status','--porcelain','--',d])
def load(path):return json.loads(path.read_bytes())
def save(path,obj):path.write_text(json.dumps(obj,ensure_ascii=False,indent=2)+'\n')
def sha(data):return hashlib.sha256(data).hexdigest()
def audit(dst, revision=pin):
    def git(*args,stdin=None):sp.run(['git',*args],input=stdin,cwd=dst,check=True)
    def py(*args):
        p=sp.run([sys.executable,'-B',*args],cwd=dst,capture_output=True,text=True,env=dict(os.environ,D_TEST_TEMP_DIR=str(dst.parent),TMPDIR=str(dst.parent)))
        if p.returncode or '-m' in args:print(p.stdout,p.stderr,flush=True)
        p.check_returncode()
    archive=sp.check_output(['git','archive',revision,'--',*kit['INPUTS'],str(r5)])
    with tarfile.open(fileobj=io.BytesIO(archive)) as t:t.extractall(dst,filter='data')
    git('init','-q')
    def review(n):
        before=load(dst/cat)['entries']
        assert len(before)==n
        gen='scripts/generate-text-nodes.py'
        py(gen,'--write')
        py(gen,'--review')
        first=load(dst/cat)['entries']
        assert before==first
        digest=sha((dst/cat).read_bytes())
        py(gen,'--write')
        assert digest==sha((dst/cat).read_bytes())
        print(n,first[-1]['id'],digest,flush=True)
        return first
    old=review(20)
    for n,patch in enumerate(('coder','chain22'),21):
        delta=gzip.decompress((dst/r4/(patch+'.patch.gz')).read_bytes())
        opts=['--exclude=*generated.swift','--exclude=D/AppModelModules.swift']
        if n==22:
            kit['apply_ink_strings'](dst,delta)
            opts+=['--exclude=*/Localization/*.json']
        git('apply',*opts,'--whitespace=nowarn','-',stdin=delta)
        nextrows=review(n)
        assert nextrows[:-1]==old
        old=nextrows
    data=gzip.decompress((dst/r5/'stories260K.patch.gz').read_bytes())
    assert sha(data)=='afe9a6ff1d6dec3cd88ca4a6bf03a94e0955fa024a1385bf0b6437aa72e37c61'
    # Retrieve the audited Tiny registration and its labels over the frozen base.
    with tempfile.TemporaryDirectory(dir=dst.parent) as bdir:
        tmp=Path(bdir)
        arr=sp.check_output(['git','archive','6a94adb75948f3790df9ec55b11df24c70af270f','--',*kit['INPUTS']])
        with tarfile.open(fileobj=io.BytesIO(arr)) as t:t.extractall(tmp,filter='data')
        sp.run(['git','init','-q'],cwd=tmp,check=True)
        sp.run(['git','apply','-'],input=data,cwd=tmp,check=True)
        git('apply','--include=ModelNodes/TextModules/*','-',stdin=data)
        for name,key in ((cat,'entries'),(hist,'releases')):
            original=load(dst/name)
            full=load(tmp/name)
            original[key].append(full[key][-1])
            save(dst/name,original)
        for lang in ('en','zh-Hans'):
            fn=Path('Packages/UI/Sources/UI/Resources/Localization')/(lang+'.json')
            v=load(dst/fn)
            extra={k:i for k,i in load(tmp/fn)['strings'].items() if k not in v['strings']}
            assert len(extra)==19
            v['strings'].update(extra)
            save(dst/fn,v)
    # The original Tiny-only package had 21 items. Pin the combined 23-entry fixture's actual catalog for subsequent extension tests.
    reviewlog=load(dst/hist)
    assert list(reviewlog['releases'][-1]['added'])==['tinystory-260k-f32']
    actual=sha((dst/cat).read_bytes())
    reviewlog['releases'][-1].update(catalogSHA256=actual, source='temporary-23-entry-integration')
    save(dst/hist,reviewlog)
    (dst/cat.with_suffix('.sha256')).write_text(actual+'\n')
    rows=review(23)
    assert rows[:-1]==old and rows[-1]['id']=='tinystory-260k-f32'
    py('-m','unittest',*kit['SUITES'])
    assert load(dst/cat)['entries']==rows
    print('OK - catalog only, no application, runtime, model weights or private inputs')
if __name__=='__main__':
    check()
    base=Path(os.environ['D_TEST_TEMP_DIR']).resolve()
    assert base.is_dir() and not base.is_relative_to(root)
    with tempfile.TemporaryDirectory(dir=base) as w:
        dst=Path(w)/'merged'
        dst.mkdir()
        audit(dst)
