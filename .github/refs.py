from pathlib import Path
import re,sys
build=Path(sys.argv[1])
names=r'arc4random|_sig_func|lib_a-signal|libc.a\(signal|_getentropy|lib_a-raise|_raise_r|_signal_r|lib_a-arc4|__cxa_throw'
if (build/'why.tsv').exists():
    lines=[s.split('\t') for s in (build/'why.tsv').read_text().splitlines()[1:]]
    roots={v for u,v,s in lines if re.search(names,v+' '+s)}
    for i in range(16):
        more={u for u,v,s in lines if v in roots}
        if more<=roots: break
        roots.update(more)
    for u,v,s in lines:
        if v in roots:
            print('EXTRACT',u.split('/')[-1],v.split('/')[-1],s[:120])
for i,line in enumerate((build/'openwatt.map').read_text(errors='replace').splitlines()):
    if re.search(names,line):
        print('REF',line.strip()[-170:])
