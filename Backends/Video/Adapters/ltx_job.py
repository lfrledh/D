"""Offline LTX 2.3 execution in a new private task directory.

This is an adapter entry, not a second queue or an App asset store. The host
must hold D's heavy execution and model-use leases until this process drains.
The private candidate is never published/overwritten into a user's project here.
"""
from __future__ import annotations
import argparse
import hashlib
import json
import os
from pathlib import Path
import signal
import stat
import sys
import threading

from ltx_admission import admit_ltx23
from ltx_plan import build_plan
from owned_video_process import run_owned


def _write_json(path, value):
    with path.open('x', encoding='utf-8') as f:
        json.dump(value, f, ensure_ascii=False, indent=2, allow_nan=False)
        f.write('\n')


def _digest(path):
    with path.open('rb') as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise ValueError('Expected a regular file')
        h=hashlib.sha256()
        for b in iter(lambda:f.read(4*1024*1024),b''):h.update(b)
        return h.hexdigest()


def _confirm_tokenizer_patch(engine, *, streaming_gemma4=False, streaming_gemma3=False):
    # This entry targets a prepared CPython 3.12 local runtime. No model imports
    # or site discovery from the caller's current environment.
    root=engine.parent.parent/'lib/python3.12/site-packages'
    names=['ltx-reject-token-truncation.json']
    if streaming_gemma4 or streaming_gemma3:
        names.extend(['ltx25-gemma4-streaming.json', 'ltx23-gemma3-streaming.json'])
    names.append('ltx-raw.json')
    expected = {}
    for name in names:
        record=json.loads((Path(__file__).parent/'Patches'/name).read_bytes())
        if record['commit'] != '1724ca673d59f023a8a95efee06e5d36d61c2765':
            raise ValueError('LTX source patch revision differs')
        for row in record['files']:
            if row['path'] in expected and expected[row['path']] != row['before_sha256']:
                raise ValueError('LTX ordered source patch baseline differs')
            expected[row['path']] = row['after_sha256']
    for relative, digest in expected.items():
        path=root/relative.split('/src/',1)[1]
        # The packaged engine relocates the now tool-free upstream metadata module.
        if path.parent == root / 'ltx_core_mlx/utils' and path.stem == 'ffmpeg' and not os.path.lexists(path):
            path = path.with_name('media_info.py')
        if path.is_symlink() or _digest(path)!=digest:
            raise ValueError('LTX source patch is missing or changed: '+str(path))
    return record['commit']


def raw_outputs(directory, request, *, h3, cancelled):
    """Describe engine bytes, never certify a movie. Inspect both open descriptors and names."""
    video = directory / 'frames.rgb'
    audio = directory / 'audio.pcm'
    rate, stride = (32000, 8) if h3 else (48000, 4)
    size = request['width'] * request['height'] * request['frames'] * 3
    duration = request['frames'] / request['fps']
    tolerance = 1 / request['fps'] + 2048 / rate

    def identity(info):
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError('Expected independent raw files')
        return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)

    def digest(path, expected):
        hasher = hashlib.sha256()
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), 'rb') as source:
            if identity(os.fstat(source.fileno())) != expected:
                raise ValueError('Raw input changed before reading')
            remaining = expected[2]
            while remaining:
                if cancelled():
                    raise InterruptedError('Cancelled during raw output check')
                block = source.read(min(remaining, 1024 * 1024))
                if not block:
                    raise ValueError('Truncated raw output')
                remaining -= len(block)
                hasher.update(block)
            if source.read(1) or identity(os.fstat(source.fileno())) != expected:
                raise ValueError('Raw output changed during read')
        return hasher.hexdigest()

    v, a = identity(video.lstat()), identity(audio.lstat())
    if size != v[2] or size <= 0:
        raise ValueError('Unexpected RGB frame data length')
    count, tail = divmod(a[2], stride)
    if tail or count <= 0 or abs(duration - count / rate) > tolerance:
        raise ValueError('PCM format or duration differs from request')
    result = dict(video_file=video.name, video_sha256=digest(video, v),
                  audio_file=audio.name, audio_sha256=digest(audio, a),
                  audio_sample_rate=rate, audio_samples=count)
    if (identity(video.lstat()), identity(audio.lstat())) != (v, a):
        raise ValueError('Raw output changed during check')
    if cancelled():
        raise InterruptedError('Cancelled after raw output check')
    return result


def execute(request, *, engine, model, text_encoder, run_directory,
            timeout_seconds, cancel_event):
    engine,model,text_encoder,run_directory=map(Path,(engine,model,text_encoder,run_directory))
    if not all(p.is_absolute() for p in [engine,model,text_encoder,run_directory]):raise ValueError('All paths must be explicit and absolute')
    for p in [engine]:
        if not p.is_file() or not os.access(p,os.X_OK):raise ValueError('Local executable missing: '+str(p))
    actual=run_directory.resolve()
    for protected in [model.resolve(),text_encoder.resolve(),engine.parent.parent.resolve()]:
        if actual==protected or protected in actual.parents or actual in protected.parents:raise ValueError('Task directory overlaps protected model/runtime')
    if cancel_event.is_set():raise InterruptedError('Cancelled before resource admission')
    # Hash and inspect pinned packs before any GPU/model code. May be slow on SSD.
    admission=admit_ltx23(request['profile'],model=model,text_encoder=text_encoder,cancelled=cancel_event.is_set)
    if cancel_event.is_set():raise InterruptedError('Cancelled after resource admission')
    upstream=_confirm_tokenizer_patch(engine, streaming_gemma3=request['stream_weights'])
    run_directory.mkdir(mode=0o700,exist_ok=False)
    for name in ['cache','tmp','engine-log']:(run_directory/name).mkdir(mode=0o700)
    output=run_directory/'frames.rgb'
    plan=build_plan(request,engine=engine,model=model,text_encoder=text_encoder,output=output)
    # Same installed CLI function and arguments; this small entry pins tempfile
    # before upstream imports so disk failure cannot silently move audio to /tmp.
    python=engine.parent/'python'
    if not python.is_file() or not os.access(python,os.X_OK):raise ValueError('Prepared LTX Python is unavailable')
    argv=[str(python),'-B',str(Path(__file__).parent/'ltx_engine_entry.py'),*plan['argv'][1:]]
    plan['actual_argv']=argv
    env={'PATH':'/usr/bin:/bin','LANG':'en_US.UTF-8','LC_ALL':'en_US.UTF-8',
         'PYTHONNOUSERSITE':'1','PYTHONDONTWRITEBYTECODE':'1','HF_HUB_OFFLINE':'1','TRANSFORMERS_OFFLINE':'1',
         'HF_HOME':str(run_directory/'cache/hf'),'XDG_CACHE_HOME':str(run_directory/'cache'),
         'TMPDIR':str(run_directory/'tmp'),'LTX2_GEMMA_MAX_LENGTH':'1024'}
    _write_json(run_directory/'request.json',request)
    _write_json(run_directory/'admission.json',admission)
    _write_json(run_directory/'plan.json',plan)
    def run(argv,label,timeout):
        return run_owned(argv,cwd=str(run_directory),environment=env,log_directory=str(run_directory/label),
                         timeout_seconds=timeout,grace_seconds=5,cancel_event=cancel_event)
    result=run(argv,'engine-log',timeout_seconds)
    record={'schema':'d.ltx.private-raw.v2','request':request,'engine_source':upstream,
            'engine_process':result,'published':False}
    if result['status']!='success':
        _write_json(run_directory/'result.json',record);return record
    try:
        record.update(raw_outputs(run_directory, request, h3=False, cancelled=cancel_event.is_set))
    except Exception as error:
        record['verification_error']={'type':type(error).__name__,'message':str(error)}
        _write_json(run_directory/'result.json',record)
        raise
    _write_json(run_directory/'result.json',record)
    return record


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    for field in ['request','engine','model','text-encoder','run-directory']:parser.add_argument('--'+field,required=True)
    parser.add_argument('--timeout',type=float,default=1800)
    args=parser.parse_args();event=threading.Event()
    for sig in [signal.SIGINT,signal.SIGTERM]:signal.signal(sig,lambda signum,frame:event.set())
    with Path(args.request).open('rb') as f:raw=f.read(1024*1024+1)
    if len(raw)>1024*1024:raise ValueError('Request exceeds 1 MiB')
    result=execute(json.loads(raw),engine=args.engine,model=args.model,text_encoder=args.text_encoder,
                   run_directory=args.run_directory,
                   timeout_seconds=args.timeout,cancel_event=event)
    print(json.dumps({'status':result['engine_process']['status'],'published':False}),flush=True)
    return 0 if 'video_sha256' in result else 2

if __name__=='__main__':
    try:sys.exit(main())
    except Exception as error:
        print(type(error).__name__+': '+str(error),file=sys.stderr,flush=True)
        sys.exit(2)
