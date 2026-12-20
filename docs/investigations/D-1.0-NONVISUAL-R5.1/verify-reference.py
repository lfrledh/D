import hashlib, subprocess as sp, re
from pathlib import Path
if not __debug__ or Path("run").exists() or Path("run").is_symlink():
 raise SystemExit("Use an empty output location and enable assertions.")
expected={"run.c":"9c4f2d5c6ae01b71726d1cc37530d71e60bff0ec7cc012565f16a43c1ca658bd","stories260K.bin":"b0a507e7ad0f626624f17112325e66691f9076d622e1d3274d103d00299f2696","tok512.bin":"037cb335abb25d1fa9e8ecae30ed2a3a8ace9302862ebcdc05d51a6bbb10c312"}
for f, h in expected.items():
 d=Path(f).read_bytes()
 assert hashlib.sha256(d).hexdigest()==h
 print(f,len(d),'verified')
sp.run(['cc','-O2','-ffp-contract=off','run.c','-lm','-o','run'],check=True)
for i,(txt,n,h) in enumerate([('Once upon a time',759,'5a6831eb4c3ea83999f097ad041bd164fe95d47160eca38e4674df17e343b60c'),('Once upon a time\n\nContent:\nA red ball',636,'23a3eafdd2099c1bd274477faf01fd322432152b48a9415bf830bc35f4005450')],1):
 raw=sp.check_output(['./run','stories260K.bin','-z','tok512.bin','-i',txt,'-t','0','-p','1','-n','512'],timeout=20)
 assert raw.startswith(txt.encode()) and raw.endswith(b'\n')
 d=raw[len(txt.encode()):-1]
 print(i,len(d),hashlib.sha256(d).hexdigest(),'match',len(d)==n and hashlib.sha256(d).hexdigest()==h)
 assert len(d)==n and hashlib.sha256(d).hexdigest()==h
