from pathlib import Path
import gzip, subprocess as sp, os, hashlib, io, json, tarfile, sys, tempfile
# Use isolated objects and index. Never write to the D checkout or its Git store.
if sys.version_info < (3, 12) or not __debug__ or os.environ.get('PYTHONOPTIMIZE'):
    sys.exit('Use Python 3.12+ with assertions enabled.')
if any(os.environ.get(k) for k in ('GIT_DIR','GIT_INDEX_FILE','GIT_WORK_TREE','GIT_COMMON_DIR',
                                   'GIT_OBJECT_DIRECTORY','GIT_ALTERNATE_OBJECT_DIRECTORIES')):
    sys.exit('Do not override Git paths.')
q=Path(os.environ.get('D_TEST_TEMP_DIR',''))
if not q.is_absolute() or not q.is_dir() or q.resolve().is_relative_to(Path.cwd()):
    sys.exit('Set D_TEST_TEMP_DIR to a dedicated directory outside D.')
if Path(sp.check_output(['git','rev-parse','--show-toplevel'],text=True).strip()).resolve()!=Path.cwd():
    sys.exit('Run at the checkout root.')
objects=Path(sp.check_output(['git','rev-parse','--git-path','objects'],text=True).strip()).resolve(strict=True)
if os.pathsep in str(objects) or '\n' in str(objects) or str(objects).startswith('"'):
    sys.exit('Use a path supported by Git alternate object stores.')
qa=Path('docs/investigations/D-1.0-NONVISUAL-R5')
inc=gzip.decompress((qa/'stories260K.patch.gz').read_bytes())
assert hashlib.sha256(inc).hexdigest()=='afe9a6ff1d6dec3cd88ca4a6bf03a94e0955fa024a1385bf0b6437aa72e37c61'
a='6a94adb75948f3790df9ec55b11df24c70af270f'
f='6f897ce9b1a39726eb12a83835cdf0c76b74e955'
cat='Packages/UI/Sources/DWorkbench/Models/Resources/release-model-catalog.json'
paths=['D','DTests','scripts','ModelNodes','Packages/UI/Sources/UI/Resources/Localization','Packages/UI/Sources/DWorkbench/Models','Backends/MLX/Sources/DMLXBackend','docs/investigations/D-1.0-NONVISUAL-R3','docs/investigations/D-1.0-NONVISUAL-R4']
env=dict(os.environ)
def g(*args,stdin=None):
 return sp.check_output(['git',*args],env=env,input=stdin)
def read(ref,path):
 return g('show',ref+':'+path)
def parse(data):
 def unique(seq):
  assert len(seq)==len(dict(seq))
  return dict(seq)
 return json.loads(data, object_pairs_hook=unique)
with tempfile.TemporaryDirectory(dir=q.resolve(),prefix='r51-rebuild-') as wd:
 store=Path(wd)/'objects'
 store.mkdir()
 env.update(GIT_OBJECT_DIRECTORY=str(store),GIT_ALTERNATE_OBJECT_DIRECTORIES=str(objects),
            TMPDIR=wd, TMP=wd, TEMP=wd, D_TEST_TEMP_DIR=wd, GIT_OPTIONAL_LOCKS="0")
 env["GIT_INDEX_FILE"]=str(Path(wd)/'staging-index')
 for label,base,tree in [('A3+B4',a,'6a82c0679a5c764ee196d9e095d1b766b4fe9a1f'),('F+B',f,'58d7c5b5e8cb3996567d688ce906cab4b4cff9ed')]:
  g('read-tree',base)
  if base==a:
   g('apply','--cached','-',stdin=inc)
  else:
   g('apply','--cached',"--exclude=*/Localization/*.json",'-',stdin=inc)
   for lang in ['en','zh-Hans']:
    path='Packages/UI/Sources/UI/Resources/Localization/'+lang+'.json'
    av,bv,fv=(read(v,path) for v in (a,bt,f))
    ak,bk,fk=(parse(v)['strings'] for v in [av,bv,fv])
    diff = {k:bk[k] for k in bk.keys()-ak.keys()}
    assert not (diff.keys() & fk.keys()) and all(bk[k]==v for k,v in ak.items())
    tail=b'\n  }\n}\n'
    assert av.endswith(tail) and bv.startswith(av[:-len(tail)]) and fv.endswith(tail)
    out=fv[:-len(tail)]+bv[len(av)-len(tail):]
    assert parse(out)['strings']==fk|diff
    print(lang,len(diff),'added keys, preexisting unchanged')
    oid=g('hash-object','-w','--stdin',stdin=out).decode().strip()
    g('update-index','--cacheinfo','100644,'+oid+','+path)
  g('diff','--cached','--check',base)
  treefound=g('write-tree').decode().strip()
  assert treefound==tree,treefound
  if base==a:bt=tree
  old=parse(read(base,cat))['entries']
  new=parse(read(tree,cat))['entries']
  assert len(old)==20 and new[:-1]==old and len(new)==21
  print(label,treefound,hashlib.sha256(read(tree,cat)).hexdigest(),new[-1]['id'])
  print(g('diff','--numstat',base,tree,'--','D','DTests').decode())
  print('file count',len(g('diff','--name-only',base,tree).splitlines()),flush=True)
  root=Path(wd)/label
  root.mkdir(exist_ok=True)
  with tarfile.open(fileobj=io.BytesIO(g('archive',tree,'--',*paths))) as tf: tf.extractall(root,filter='data')
  print(sp.run([sys.executable,'-B','scripts/generate-text-nodes.py','--review'],cwd=root,env=env,capture_output=True,text=True,check=True).stdout,flush=True)
