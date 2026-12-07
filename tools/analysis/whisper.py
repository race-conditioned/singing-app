"""A take from the Whisper page: for each stretch, either the whisper's bright bands (Hz and note name) or, where
it is sung, the note and its harmonics.   whisper.py [FILE]

In a whisper the middle band of three is the one being tuned. Compare where it sat in the whisper with which
harmonic is strong in the singing that follows: if the tuned shape carried over, the strong upper harmonic is at
the same frequency."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np,sys,glob,os
from voice import *
f=path_arg()
x=load(f); print(os.path.basename(f),len(x)/sr)
nm=note_name
h=4800; lv=np.array([20*np.log10(np.sqrt(np.mean(x[i:i+h]**2))+1e-9) for i in range(0,len(x)-h,h)])
floor=np.percentile(lv,10); print("floor %.0f dB"%floor)
def bands(seg):
    # averaged power spectrum, smoothed 47 Hz either side
    M=8192; ps=np.zeros(M//2+1); n=0
    for i in range(0,len(seg)-M,M//4): ps+=np.abs(np.fft.rfft(seg[i:i+M]*np.hanning(M)))**2; n+=1
    if n==0: return [],None
    k=8; e=10*np.log10(np.convolve(ps/n,np.ones(2*k+1)/(2*k+1),'same')+1e-20); bh=sr/M
    out=[]
    for b in range(int(250/bh),int(3200/bh)):
        if e[b]==e[b-25:b+26].max() and e[b]-e[max(b-70,12):b].min()>=3 and e[b]-e[b:b+71].min()>=3 and e[b]>e[int(250/bh):int(3200/bh)].max()-25: out.append((b*bh,e[b]))
    return out,e
t=0; step=0.4
while t<len(x)/sr-step:
    seg=x[int(t*sr):int((t+step)*sr)]; l=20*np.log10(np.sqrt(np.mean(seg**2))+1e-9)
    if l>floor+8:
        f0,p=f0of(seg[:N]) if len(seg)>=N else (0,0)
        if p>0.75 and 80<f0<600:
            H,cl,b=meas(seg[:N],f0)
            print(f"{t:5.1f} sung {nm(69+12*np.log2(f0/440)):4s} lvl {l:4.0f} | "+" ".join(f"{v:4.0f}" for v in H[:7])+f" | band {b:5.1f}")
        else:
            bs,e=bands(seg)
            print(f"{t:5.1f} whisper   lvl {l:4.0f} | bands "+", ".join(f"{fq:4.0f} Hz ({nm(69+12*np.log2(fq/440))})" for fq,_ in bs))
    t+=step
