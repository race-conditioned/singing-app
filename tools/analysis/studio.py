"""A rough studio chain for a dry room recording, to hear a take the way a finished vocal is heard.
   studio.py IN OUT [START END]

Noise reduction learned from the take's own quiet moments, high-pass, EQ, de-esser, one slow compressor, a short
plate-style reverb in stereo, and a look-ahead limiter. It is a guess at an ordinary rock vocal chain, not a copy of
any record. Noise reduction also thins rasp a little."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np, wave, sys
from voice import load, sr
x=load(sys.argv[1]); x=x-np.mean(x)
# --- noise reduction: spectral gate, the noise learned from the quietest 15% of frames
M=2048; hop=512; win=np.sqrt(np.hanning(M+1)[:M])
pad=np.concatenate([np.zeros(M),x,np.zeros(M)]); nf=(len(pad)-M)//hop
S=np.array([np.fft.rfft(pad[i*hop:i*hop+M]*win) for i in range(nf)]); A=np.abs(S)
en=A.sum(axis=1); quiet=en<=np.percentile(en,15); noise=A[quiet].mean(axis=0)+1e-9
g=np.clip((A-1.8*noise)/(A+1e-12),0.1,1)                       # at most 20 dB down
k=np.ones(5)/5; g=np.apply_along_axis(lambda v:np.convolve(v,k,'same'),1,g)   # across frequency
g2=g.copy(); g2[1:]=np.maximum(g2[1:],0.6*g[:-1]); g2[:-1]=np.maximum(g2[:-1],0.6*g[1:]); g=g2   # hold across time: no chirping
y=np.zeros(len(pad)); 
for i in range(nf): y[i*hop:i*hop+M]+=np.fft.irfft(S[i]*g[i],M)*win
x=y[M:M+len(x)]
if len(sys.argv)>4: x=x[int(float(sys.argv[3])*sr):int(float(sys.argv[4])*sr)]
def eq(x,fn):
    X=np.fft.rfft(x); f=np.fft.rfftfreq(len(x),1/sr); return np.fft.irfft(X*10**(fn(f)/20),len(x))
bell=lambda f,fc,gdb,q: gdb/(1+((f/fc-fc/np.maximum(f,1))*q)**2)
x=eq(x,lambda f:-24*np.clip(np.log2(90/np.maximum(f,1)),0,4)+bell(f,280,-2.5,1.2)+bell(f,3000,2.5,0.9)+1.5*np.clip(np.log2(np.maximum(f,1)/9000),0,1)-40*np.clip(np.log2(np.maximum(f,1)/15000),0,1))
B=48
def env(x,att,rel):
    p=np.sqrt(np.mean(x[:len(x)//B*B].reshape(-1,B)**2,axis=1)+1e-12); e=np.empty_like(p); v=p[0]
    a=np.exp(-1/att); r=np.exp(-1/rel)
    for i,q in enumerate(p):
        v=a*v+(1-a)*q if q>v else r*v+(1-r)*q
        e[i]=v
    return 20*np.log10(e+1e-9)
gain=lambda n,gdb: 10**(np.interp(np.arange(n),np.arange(len(gdb))*B+B/2,gdb)/20)
# --- de-esser: the 5 to 10 kHz band is turned down when it gets within 14 dB of the whole voice
X=np.fft.rfft(x); f=np.fft.rfftfreq(len(x),1/sr); m=((f>5000)&(f<10500)).astype(float); m=np.convolve(m,np.ones(400)/400,'same')
hi=np.fft.irfft(X*m,len(x)); lo=x-hi
eh=env(hi,2,60); ea=env(x,2,60); cut=-np.clip((eh-ea)+14,0,10)
x=lo+hi*gain(len(x),cut)
# --- compressor: 3:1, slow enough not to bend the waveform
e=env(x,15,180); top=np.percentile(e,97); x=x*gain(len(x),-np.clip(e-(top-16),0,None)*(1-1/3.0))
x/=np.max(np.abs(x))+1e-9
def plate(seed):
    n=int(1.5*sr); t=np.arange(n)/sr; h=np.random.default_rng(seed).standard_normal(n)*np.exp(-t/0.24)
    h=eq(h,lambda f:-24*np.clip(np.log2(300/np.maximum(f,1)),0,3)-10*np.clip(np.log2(np.maximum(f,1)/4500),0,3))
    h=np.concatenate([np.zeros(int(0.025*sr)),h]); return h/np.sqrt(np.sum(h**2))
def conv(x,h):
    n=len(x)+len(h); return np.fft.irfft(np.fft.rfft(x,n)*np.fft.rfft(h,n),n)
wet=0.13; tail=np.zeros(int(1.525*sr))
L=np.concatenate([x,tail])+wet*conv(x,plate(1)); R=np.concatenate([x,tail])+wet*conv(x,plate(2))
y=np.stack([L,R],axis=1)
# --- limiter: look ahead 5 ms, gain only, so nothing is clipped or folded
pk=np.max(np.abs(y),axis=1); W=240; n=len(pk)//W*W
blk=pk[:n].reshape(-1,W).max(axis=1); blk=np.maximum(blk,np.concatenate([blk[1:],blk[-1:]]))   # this block and the next
thr=np.percentile(blk,99.5)*0.75; gl=np.minimum(1,thr/np.maximum(blk,1e-9))
gs=np.empty_like(gl); v=1.0
for i,q in enumerate(gl):
    v=q if q<v else v+(q-v)*0.02
    gs[i]=v
y=y*np.interp(np.arange(len(y)),np.arange(len(gs))*W,gs)[:,None]
y=y/np.max(np.abs(y))*0.89
w=wave.open(sys.argv[2],'wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(sr); w.writeframes((y*32767).astype('<i2').tobytes()); w.close()
h=4800; lv=np.array([20*np.log10(np.sqrt(np.mean(y[i:i+h]**2))+1e-9) for i in range(0,len(y)-h,h)])
print(f"{len(y)/sr:.1f} s; loud parts {np.percentile(lv,90):.0f} dB, gaps {np.percentile(lv,8):.0f} dB; samples over 0.88: {np.mean(np.abs(y)>0.88)*100:.3f}%")
