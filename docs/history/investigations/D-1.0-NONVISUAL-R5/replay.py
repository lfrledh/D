"""Run from D repository. Python 3.12+, Git. Use temporary extracts of the R4 commit only."""
import gzip, io, os, re, subprocess as sp, sys, tarfile, tempfile
from pathlib import Path

pin = "b7c7857b2ca293b632582ba3994bc3fe817eaf5c"
here = Path(__file__).resolve().parent
repo = Path.cwd()
assets = Path("docs/investigations/D-1.0-NONVISUAL-R4")
parts = ["D/AppModelModules.swift", "ModelNodes", "scripts", "Backends/MLX/Sources/DMLXBackend",
         "Packages/UI/Sources/DWorkbench/Models", "Packages/UI/Sources/UI/Resources/Localization",
         "docs/investigations/D-1.0-NONVISUAL-R3",str(assets)]
if sys.version_info < (3,12):
    sys.exit("Please use Python 3.12 or later.")
def run(args,cwd=repo,**kwargs):
    return sp.run(args,cwd=cwd,check=True,stdout=sp.PIPE,**kwargs).stdout
archive=run(["git","archive","--format=tar",pin,"--",*parts])
for control in [False,True]:
    with tempfile.TemporaryDirectory(prefix="d-r4-replay-") as tmp:
        root=Path(tmp).resolve()
        with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
            tar.extractall(root,filter="data")
        env=dict(os.environ,TMPDIR=str(root))
        def delta(data):
            run(["git","--git-dir="+str(root/".git"),"--work-tree="+str(root),
                "apply","--whitespace=nowarn","-"],cwd=root,input=data)
        run(["git","init","--quiet"],cwd=root)
        if control: delta((here/"test-control.diff").read_bytes())
        else:
            print("Configuration examples on frozen source")
            print(run([sys.executable,"-B",str(here/"new-probes.py")],cwd=root,env=env).decode())
        for count,patch in [(20,''),(21,'coder'),(22,'chain22')]:
            if patch:
                delta(gzip.decompress((root/assets/(patch+'.patch.gz')).read_bytes()))
            result=run([sys.executable,"-B","scripts/generate-text-nodes.py"],cwd=root,env=env)
            p=sp.run([sys.executable,"-B","-m","unittest","-v","scripts.tests.test_text_nodes"],
                     cwd=root,stdout=sp.PIPE,stderr=sp.STDOUT,text=True,env=env)
            failed=set(re.findall(r'^(?:FAIL|ERROR): (test_\w+)',p.stdout,re.M))
            n=re.search(r"Ran (\d+) tests",p.stdout)
            if not n:
                sys.exit(p.stdout[-1500:])
            total=int(n[1])
            print(("control" if control else "original"),count,result.decode().strip().split()[-1],f"passed={total-len(failed)}/{total}")
            for name in sorted(failed):
                print("   ",name)
            if total!=19 or len(failed)!=(0 if control else {20:0,21:2,22:10}[count]) or (p.returncode!=0)!=bool(failed):
                sys.exit(p.stdout[-1600:])
print("Reproduced both test matrices. This comparison does not execute Swift or any model.")
