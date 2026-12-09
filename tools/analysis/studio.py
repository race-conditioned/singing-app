"""A rough studio chain for a dry room recording, to hear a take the way a finished vocal is heard.
   studio.py IN OUT [START END] [light | mid]

"light" is a gentler pass for when the full chain sounds pushed: less compression (2:1), no presence lift, half the
doubling and reverb, and more headroom under the limiter. "mid" sits half way between light and the full chain.

Noise reduction learned from the take's own silences, high-pass, EQ, de-esser, one slow compressor, a doubled copy
left and right for width, a short plate-style reverb in stereo, and a look-ahead limiter. The output is stereo. It
is a guess at an ordinary rock vocal chain, not a copy of any record.

The noise reduction works fully only in the gaps. While the voice sounds it takes off 6 dB at most, so the low
harmonics and the grain between harmonics stay: an earlier version learned its "noise" from quiet singing and
took 9 dB off the first harmonic."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np, wave, sys
from voice import load, sr
amt=0.0 if 'light' in sys.argv else 0.5 if 'mid' in sys.argv else 1.0   # how much of the full chain
mix=lambda lo,hi: lo+(hi-lo)*amt
sys.argv=[a for a in sys.argv if a not in ('light','mid')]
x=load(sys.argv[1]); x=x-np.mean(x)
# --- noise reduction: spectral gate, the noise learned from the quietest 15% of frames
M=2048; hop=512; win=np.sqrt(np.hanning(M+1)[:M])
pad=np.concatenate([np.zeros(M),x,np.zeros(M)]); nf=(len(pad)-M)//hop
S=np.array([np.fft.rfft(pad[i*hop:i*hop+M]*win) for i in range(nf)]); A=np.abs(S)
en=20*np.log10(A.sum(axis=1)+1e-9); loud=np.percentile(en,95)
quiet=en<loud-30                                                # real silence only, never quiet singing
if quiet.sum()<8: quiet=en<=np.percentile(en,3)                 # a take with no silence: its very quietest moments
noise=np.median(A[quiet],axis=0)+1e-9
floor=np.where(en>loud-24,0.5,0.1)[:,None]                      # 6 dB at most under the voice, 20 dB in the gaps
g=np.clip((A-1.6*noise)/(A+1e-12),floor,1)
k=np.ones(5)/5; g=np.apply_along_axis(lambda v:np.convolve(v,k,'same'),1,g)   # across frequency
g2=g.copy(); g2[1:]=np.maximum(g2[1:],0.6*g[:-1]); g2[:-1]=np.maximum(g2[:-1],0.6*g[1:]); g=g2   # hold across time: no chirping
y=np.zeros(len(pad)); 
for i in range(nf): y[i*hop:i*hop+M]+=np.fft.irfft(S[i]*g[i],M)*win
x=y[M:M+len(x)]
if len(sys.argv)>4: x=x[int(float(sys.argv[3])*sr):int(float(sys.argv[4])*sr)]
def eq(x,fn):
    X=np.fft.rfft(x); f=np.fft.rfftfreq(len(x),1/sr); return np.fft.irfft(X*10**(fn(f)/20),len(x))
bell=lambda f,fc,gdb,q: gdb/(1+((f/fc-fc/np.maximum(f,1))*q)**2)
x=eq(x,lambda f:-24*np.clip(np.log2(90/np.maximum(f,1)),0,4)+bell(f,280,-1.5,1.2)+bell(f,3000,mix(0,2.5),0.9)+mix(0,1.5)*np.clip(np.log2(np.maximum(f,1)/9000),0,1)-40*np.clip(np.log2(np.maximum(f,1)/15000),0,1))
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
e=env(x,15,180); top=np.percentile(e,97); x=x*gain(len(x),-np.clip(e-(top-mix(10,16)),0,None)*(1-1/mix(2.0,3.0)))
x/=np.max(np.abs(x))+1e-9
def plate(seed):
    n=int(1.5*sr); t=np.arange(n)/sr; h=np.random.default_rng(seed).standard_normal(n)*np.exp(-t/0.24)
    h=eq(h,lambda f:-24*np.clip(np.log2(300/np.maximum(f,1)),0,3)-10*np.clip(np.log2(np.maximum(f,1)/4500),0,3))
    h=np.concatenate([np.zeros(int(0.025*sr)),h]); return h/np.sqrt(np.sum(h**2))
def conv(x,h):
    n=len(x)+len(h); return np.fft.irfft(np.fft.rfft(x,n)*np.fft.rfft(h,n),n)
# --- width: a copy on each side, a few milliseconds late and drifting slowly, as a doubled vocal is
def late(x,ms,depth,rate,phase):
    n=np.arange(len(x)); d=(ms+depth*np.sin(2*np.pi*rate*n/sr+phase))*sr/1000
    return np.interp(n-d,n,x,left=0)
dl=late(x,11,1.2,0.31,0); dr=late(x,17,1.2,0.23,2.1); dbl=mix(0.10,0.19)
wet=mix(0.08,0.14); tail=np.zeros(int(1.525*sr)); z=lambda v: np.concatenate([v,tail])
L=z(x+dbl*dl-0.05*dr)+wet*conv(x,plate(1)); R=z(x+dbl*dr-0.05*dl)+wet*conv(x,plate(2))
y=np.stack([L,R],axis=1)
# --- limiter: look ahead 5 ms, gain only, so nothing is clipped or folded
pk=np.max(np.abs(y),axis=1); W=240; n=len(pk)//W*W
blk=pk[:n].reshape(-1,W).max(axis=1); blk=np.maximum(blk,np.concatenate([blk[1:],blk[-1:]]))   # this block and the next
thr=np.percentile(blk,99.5)*mix(1.0,0.75); gl=np.minimum(1,thr/np.maximum(blk,1e-9))
gs=np.empty_like(gl); v=1.0
for i,q in enumerate(gl):
    v=q if q<v else v+(q-v)*0.02
    gs[i]=v
y=y*np.interp(np.arange(len(y)),np.arange(len(gs))*W,gs)[:,None]
y=y/np.max(np.abs(y))*mix(0.6,0.89)
w=wave.open(sys.argv[2],'wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(sr); w.writeframes((y*32767).astype('<i2').tobytes()); w.close()
h=4800; lv=np.array([20*np.log10(np.sqrt(np.mean(y[i:i+h]**2))+1e-9) for i in range(0,len(y)-h,h)])
print(f"{len(y)/sr:.1f} s; loud parts {np.percentile(lv,90):.0f} dB, gaps {np.percentile(lv,8):.0f} dB; samples over 0.88: {np.mean(np.abs(y)>0.88)*100:.3f}%")
