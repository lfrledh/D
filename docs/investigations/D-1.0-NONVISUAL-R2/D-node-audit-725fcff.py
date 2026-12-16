"""D 1.0 非视觉验收补充实验，基线 725fcff。
在 D 仓库根目录用 Python 3.12 运行，无需下载模型。只写入临时夹具。
前两类正常操作 new_qwen2 和 withdraw_both 应成功。same_repo 演示已知限制。
另外五类均演示生成阶段目前允许的问题输入，ACCEPTED 仅表示 generate() 成功。
此脚本不更新发行摘要，不构建 App，不代表权重能够加载。适配新版后请更新断言。
"""
import json, hashlib, runpy
from pathlib import Path
t=runpy.run_path('scripts/tests/test_text_nodes.py')
gen, res, cat, lang, tool, write = [t[k] for k in ('generate','RES','CATALOG','LANG','TOOLS','write')]
for case in ['new_qwen2','same_repo','withdraw_both','reserved','lost_shard','wrong_family','source_mismatch','stale_id']:
    fixture=t['TextNodes']()
    fixture.setUp()
    try:
        root=fixture.root
        baseline=gen(root)
        assert all((tool['ROOT']/k).read_bytes()==v.encode() for k,v in baseline.items())
        f=fixture.file
        if case in {'new_qwen2','same_repo'}: f=fixture.nodes/'qwen25-0.5b-q4/node.json'
        n=json.loads(f.read_bytes())
        mf=root/res/n['manifest']
        m=json.loads(mf.read_bytes())
        rev=m['revision']
        if case in {'new_qwen2','same_repo'}:
            repo='example/audit-extension'
            if case=='same_repo':
                repo=m['repository']
                write(f,dict(n,offered=False))
            newrev='c'*40
            ident='audit-extension'
            n.update(id=ident,profileIndex=100,catalogIndex=20,manifest=ident+'.json',previouslyVerified=False)
            f=fixture.nodes/ident/'node.json'
            f.parent.mkdir()
            mf=root/res/n['manifest']
            n=json.loads(json.dumps(n).replace(m['repository'],repo).replace(rev,newrev))
            m.update(repository=repo,revision=newrev,directoryName='AuditExtension',source=f'https://huggingface.co/{repo}/tree/{newrev}')
            next(a for a in m['files'] if a['name'].endswith('.safetensors'))['checksum']='7'*64
            for l in ('en.json','zh-Hans.json'):
                lf=root/lang/l
                strings=json.loads(lf.read_bytes())
                for x in ('spec','memory'): strings['strings'][f'modelManagement.catalog.{ident}.'+x]='QA'
                write(lf,strings)
        elif case=='withdraw_both':
            other=fixture.nodes/'qwen35-9b-bf16/node.json'
            write(other,dict(json.loads(other.read_bytes()),offered=False))
            n.update(offered=False)
        elif case=='reserved':
            n.update(offered=False)
            next(x for x in m['files'] if x['name']=='README.md')['name']='.download.lock'
        elif case=='lost_shard':
            files=m['files']
            m['files']=[x for x in files if x['name']!='model-00001-of-00002.safetensors']
            assert len(m['files'])==len(files)-1
        elif case=='wrong_family':
            n['operation']='d.model.qwen38-27b'
            n['scale']['billions']='27'
        elif case=='source_mismatch':
            next(x for x in n['acquisitionDisclosure']['components'] if x['id']=='weights')['sources'][0]['url']='https://example.org/other'
        elif case=='stale_id':
            m.update(revision='b'*40,source=m['source'].replace(rev,'b'*40))
            next(a for a in m['files'] if a['name'].endswith('.safetensors'))['checksum']='6'*64
        if case in {'lost_shard','reserved','new_qwen2','same_repo','stale_id'}:
            write(mf,m)
            n['manifestSHA256']=hashlib.sha256(mf.read_bytes()).hexdigest()
        write(f,n)
        try:
            out=gen(root)
            entries=json.loads(out[cat])['entries']
            tool['check_image_contracts'](tool['ROOT'],json.loads(out[cat]))
            if case=='new_qwen2':
                assert out==gen(root) and len(entries)==21 and entries[:-1]==json.loads(baseline[cat])['entries']
                assert 'catalogID: "audit-extension", offered: true, factory: .qwen2' in out[tool['INDEX']]
                write(f,dict(n,offered=False))
                gone=gen(root)
                assert gone[cat]==out[cat] and gone[tool['BACKEND']]==out[tool['BACKEND']]
                assert 'catalogID: "audit-extension", offered: false' in gone[tool['INDEX']]
            if case=='withdraw_both':
                assert out[cat]==baseline[cat] and out[tool['BACKEND']]==baseline[tool['BACKEND']] and out[tool['INDEX']].count('offered: false')==2
            if case=='wrong_family': assert '"'+rev+'": ("27B", 4)' in out[tool['BACKEND']]
            if case=='stale_id': assert not any(e.get('workflowIdentity')=='text:'+rev for e in entries)
            print(case,'ACCEPTED',len(entries),'catalog unchanged',out[cat]==baseline[cat])
        except ValueError as e:print(case,'REJECTED',e)
    finally:fixture.doCleanups()
