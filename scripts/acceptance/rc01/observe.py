"""D-RC-01 ordinary, isolated QA. Read-only samples. No model lookup or user projects."""
from pathlib import Path
import hashlib,os,subprocess as sp,json,time,re,sys,datetime

def sha256(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f,'sha256').hexdigest()

def read(path):
    return json.loads(path.read_bytes())

def rss_kib(pid,app):
    table={}
    for row in sp.check_output(['ps','-A','-o','pid=,ppid=,rss=,comm='],text=True).splitlines():
        fields=row.strip().split(None,3)
        if len(fields)==4 and fields[2].isdigit():
            table[int(fields[0])]=(int(fields[1]),int(fields[2]),fields[3])
    if pid not in table or table[pid][2]!=str(app):
        return None
    group={pid}
    for _ in range(16):
        kids={p for p,x in table.items() if x[0] in group}
        if kids.issubset(group):
            break
        group.update(kids)
    return table[pid][1],sum(table[p][1] for p in group-{pid})

class Run:
    def __init__(self,e,pid,exe,tag,photos=(),project=None):
        self.root=Path(e).resolve(strict=True)
        self.pid=pid
        self.exe=str(exe)
        self.photos=tuple(photos)
        product=(self.root/'SHA-product').read_text().strip()
        if (not re.fullmatch('[a-f0-9]{40}',product) or not re.fullmatch('[a-zA-Z0-9-]+',tag) or
            self.exe!=str(self.root/'candidates/qa'/product/'D.app/Contents/MacOS/D') or
            not rss_kib(pid,exe)):
            raise RuntimeError('not the current isolated QA')
        self.out=self.root/'evidence'/tag
        self.out.mkdir(mode=0o700)
        self.proof={'tag':tag,'sha':product,'pid':pid,'created':datetime.datetime.now().isoformat(),'inputs':{},'calls':[]}
        scratch=Path.home()/('Library/Containers/first-test.D.preview.rc01qav'+product[:8])/'Data/Library/Application Support/D/Quick Creations.dproject'
        self.q=scratch
        if project is not None:
            q=Path(project)
            if q.parent!=self.root/'qa' or q.suffix!='.dproject' or q.resolve(strict=True)!=q:
                raise ValueError('project must belong to this QA run')
            self.q=q
        if self.q.resolve(strict=True)!=self.q:
            raise RuntimeError('unexpected workspace')
        # External engines stage inputs in the application scratch store even
        # when the saved history belongs to a named project.
        self.tasks=scratch/'Tasks'
        if self.tasks.resolve()!=self.tasks:
            raise RuntimeError('unexpected task directory')
        self.history=self.q/'ChatHistory'
        self.initial=set(self.tasks.iterdir()) if self.tasks.is_dir() else set()
        self.old={f.name for f in self.history.glob('*.json')}
        self.runs=set(x['id'] for x in self.quick())
        self.start=time.monotonic()
        self.peak=[0,0];self.frames=set()
        self.sample()
    def quick(self):
        f=self.q/'quick-creation.json'
        return read(f)['runs'] if f.exists() else []
    def frames_check(self):
        for a in set(self.tasks.iterdir())-self.initial:
            if not self.photos or a in self.frames or a.is_symlink() or not (a/'request.json').is_file():
                continue
            payload=read(a/'request.json')
            r=payload['request']
            if not a.name.startswith(payload['run_id']+'-') or not r.get('first_frame'):
                continue
            frames={}
            for label,name in zip(('first','last'),self.photos):
                if not re.fullmatch('[A-Za-z0-9-]+[.](jpg|heic|png)',name):
                    raise ValueError(name)
                x=r[label+'_frame']
                frame=a/(label+'-frame.png')
                prepared=a/(label+'-prepared.rgb')
                if not prepared.is_file():
                    prepared=a/(label+'-prepared.png')
                if (frame.is_symlink() or prepared.is_symlink() or
                    sha256(frame)!=x['content_sha256'] or sha256(prepared)!=x['prepared_sha256']):
                    raise ValueError('mismatched frames')
                orig=self.root/'tests/import'/name
                args=[self.root/'tools/Photos','compare',orig,frame,str(max(r['width'],r['height']))]
                check=json.loads(sp.run(args,capture_output=True).stdout)
                frames[label]=dict(original=sha256(orig),request=x,comparison=check,
                                   preparedMatchesRGB=prepared.suffix=='.rgb' and check.get('actual',{}).get('rgbSHA256')==x['prepared_sha256'],
                                   preparedMatchesPNG=prepared.suffix=='.png' and x['content_sha256']==x['prepared_sha256'])
            self.proof['inputs'][a.name]={'frames':frames,'request':payload}
            (self.out/(a.name+'.json')).write_text(json.dumps(self.proof['inputs'][a.name],indent=2))
            self.frames.add(a)
    def sample(self):
        t=time.monotonic()-self.start
        sample=rss_kib(self.pid,self.exe)
        if sample is None:
            raise RuntimeError('QA ended')
        self.peak=list(map(max,sample,self.peak))
        with (self.out/'rss-kib.csv').open('a') as f:
            f.write(f'{t:.3f},{sample[0]},{sample[1]}\n')
        if self.photos and not self.frames:
            try:self.frames_check()
            except (FileNotFoundError,KeyError,json.JSONDecodeError) as e:
                self.proof['transient']=str(type(e))
        return t
    def finish(self,status):
        self.proof.update(elapsed=time.monotonic()-self.start,peakKiB=self.peak,status=status)
        for x in self.quick():
            if x['id'] in self.runs:continue
            self.proof['calls'].append({k:x.get(k) for k in ('id','createdAt','status','installationID','outputs','candidates','executionRecords','draft')})
        for f in sorted(self.history.glob('*.json')):
            if f.name in self.old:continue
            a=read(f).get('attempt',{})
            if a:
                self.proof['calls'].append(dict(id=a['id'],status=a['status'],end=a.get('languageEnd'),pageSHA256=sha256(f),
                    parameters=a['node']['parameters'],response=a.get('response'),records=a.get('executionRecords')))
        (self.out/'receipt.json').write_text(json.dumps(self.proof,indent=2))
        print(status,round(self.proof['elapsed'],1),self.peak,[(c['status'],c.get('end')) for c in self.proof['calls']][-3:])
