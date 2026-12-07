"""Roughness, a fifth of a second at a time.   rough.py [FILE] [STEP_SECONDS]

periodic: 1 is a clean pitch. "half-tones": tones half way between the harmonics, dB against the strongest harmonic
(a rattle: the folds taking two cycles to repeat). "over floor": how far the harmonics stand above the noise between
them. Each moment is called clean, rasp with the note intact, rough with the note weak, or broken up."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np,sys,glob,os
from voice import *
f=path_arg(); x=load(f); print(os.path.basename(f),len(x)/sr)
step=float(sys.argv[2]) if len(sys.argv)>2 else 0.2
nm=note_name
def look(s,prev=None):
    lvl=20*np.log10(np.sqrt(np.mean(s**2))+1e-9)
    sp=np.abs(np.fft.rfft(s*np.hanning(N),P))**2
    best=None
    for f0 in np.arange(200,520,1.0):
        e=sum(sp[int(f0*k/hz)-3:int(f0*k/hz)+4].max() for k in range(1,7))
        if prev: e*=1.5 if abs(12*np.log2(f0/prev))<1.5 else 1.0   # stay near the last note unless clearly elsewhere
        if best is None or e>best[0]: best=(e,f0)
    f0=best[1]
    pk=lambda fq,w=0.03: sp[int(fq*(1-w)/hz):int(fq*(1+w)/hz)+1].max()
    H=np.array([pk(f0*k) for k in range(1,7)])
    sub=np.array([pk(f0*(k+0.5),0.02) for k in range(0,5)])
    noise=np.median([np.median(sp[int(f0*(k+.2)/hz):int(f0*(k+.8)/hz)]) for k in range(1,8)])
    fa,p=f0of(s)
    return lvl,f0,p,10*np.log10(H/H.max()),10*np.log10(sub.max()/H.max()),10*np.log10(H[:5].max()/noise)
t=0; prev=None; R=[]
while t<len(x)/sr-0.2:
    s=x[int(t*sr):int(t*sr)+N]
    if len(s)==N and 20*np.log10(np.sqrt(np.mean(s**2))+1e-9)>-44:
        lvl,f0,p,H,sub,snr=look(s,prev); prev=f0
        kind="clean" if p>=0.9 and snr>=42 else ("rasp, note intact" if p>=0.7 and snr>=28 else ("rough, note weak" if snr>=20 else "broken up"))
        R.append((t,kind,lvl,H[1]-H[0] if np.argmax(H)>0 else 0))
        print(f"{t:5.1f} {nm(69+12*np.log2(f0/440)):4s} lvl {lvl:4.0f} periodic {p:.2f} | "+" ".join(f"{h:4.0f}" for h in H)+f" | half-tones {sub:4.0f} | over floor {snr:3.0f} | {kind}")
    else: prev=None
    t+=step
from collections import Counter
c=Counter(r[1] for r in R); print({k:f"{v*step:.1f}s" for k,v in c.items()})
