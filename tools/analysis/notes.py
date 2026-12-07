"""Held notes in a recording, each with its first six harmonics (dB under the strongest), cleanness and the
forward band, then the middle value per pitch.   notes.py [FILE]

Reading the columns: the first number is the first harmonic. The further it sits under the second (0 in most
rows), the firmer the folds are closing ("closure", heard as chest weight). Harmonic 3 is the body. "band" is the
share of the sound in 1.4 to 2.1 kHz (brightness); around -9 is bright, around -20 is dull."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np,sys,glob,os
from voice import *
f=path_arg(); x=load(f); print(os.path.basename(f),len(x)/sr)
nm=note_name
rows=[]
for i in range(0,len(x)-N,4800):
    s=x[i:i+N]; lvl=20*np.log10(np.sqrt(np.mean(s**2))+1e-9)
    if lvl<-42: continue
    fa,p=f0of(s)
    if p<0.75 or not 110<fa<560: continue
    sp=np.abs(np.fft.rfft(s*np.hanning(N),P))**2
    pk=lambda fq: sp[int(fq*0.97/hz):int(fq*1.03/hz)+1].max()
    # octave-down guard: if odd multiples of fa are all far below the even ones, the true pitch is 2*fa
    odd=max(pk(fa),pk(3*fa),pk(5*fa)); even=max(pk(2*fa),pk(4*fa))
    f0=2*fa if odd<even/300 else fa
    # refine on the strongest low harmonic
    h=np.array([pk(f0*k) for k in range(1,7)])
    H,cl,bd=meas(s,f0); rows.append((i/sr,f0,lvl,10*np.log10(h/h.max()),cl,bd))
g=[];cur=[]
for r in rows+[None]:
    if r is not None and (not cur or (r[0]-cur[-1][0]<0.15 and abs(12*np.log2(r[1]/cur[-1][1]))<0.7)): cur.append(r)
    else:
        if len(cur)>=4: g.append(cur)
        cur=[r] if r is not None else []
print(f"voiced {len(rows)*0.1:.0f} s; held notes {len(g)}")
by={}
for c in g:
    H=np.median([r[3] for r in c],axis=0); f0=np.median([r[1] for r in c]); n=nm(69+12*np.log2(f0/440)); by.setdefault(n,[]).append(H)
    print(f"{c[0][0]:5.1f} {len(c)*0.1:3.1f}s {n:4s} lvl {np.median([r[2] for r in c]):4.0f} | "+" ".join(f"{v:4.0f}" for v in H)+f" | clean {np.median([r[4] for r in c]):3.0f} band {np.median([r[5] for r in c]):5.1f}")
print("by note (median):")
for n,v in by.items(): print(f"  {n:4s} x{len(v)}: "+" ".join(f"{q:4.0f}" for q in np.median(np.array(v),axis=0)))
