"""Shared pieces for the analysis scripts: reading a recording, finding the pitch of a moment, and measuring
its harmonics. numpy only.

Recordings are looked for where the app keeps them: $SINGING_DATA/train, else /data/singing_tool/train if that
exists, else ./train. Every script takes a file path, or nothing for the newest recording there."""
import glob, os, sys, wave
import numpy as np

DATA = os.environ.get('SINGING_DATA') or ('/data/singing_tool' if os.path.exists('/data/singing_tool') else '.')
TRAIN = DATA + '/train/'
NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B']

def note_name(midi):
    m = int(round(midi)); return f"{NAMES[m % 12]}{m // 12 - 1}"

def midi_of(hz):
    return 69 + 12 * np.log2(hz / 440)

def newest():
    files = glob.glob(TRAIN + '*.wav')
    if not files: sys.exit(f"No recordings in {TRAIN}")
    return max(files, key=os.path.getmtime)

def path_arg(i=1):
    """The file named on the command line (a path, or a name inside the train folder), or the newest recording."""
    if len(sys.argv) > i and not sys.argv[i].replace('.', '').isdigit():
        p = sys.argv[i]; return p if os.path.exists(p) else TRAIN + p
    return newest()

sr=48000; N=8192; P=65536; hz=sr/P
def load(f):
    w=wave.open(f); x=np.frombuffer(w.readframes(w.getnframes()),dtype='<i2')/32768
    return x.reshape(-1,w.getnchannels()).mean(axis=1) if w.getnchannels()>1 else x
def f0of(s):
    s=s-s.mean(); a=np.fft.irfft(np.abs(np.fft.rfft(s*np.hanning(len(s)),2*len(s)))**2)
    a/=a[0]+1e-12; lo,hi=int(sr/700),int(sr/80); k=lo+np.argmax(a[lo:hi]); return sr/k,a[k]
def meas(s,f0):
    sp=np.abs(np.fft.rfft(s*np.hanning(N),P))**2
    pk=lambda f: sp[int(f*0.97/hz):int(f*1.03/hz)+1].max()
    H=np.array([pk(f0*k) for k in range(1,9)])
    noise=np.median([sp[int(f0*(k+.5)/hz)-20:int(f0*(k+.5)/hz)+20].mean() for k in range(1,6)])
    band=10*np.log10(sp[int(1400/hz):int(2100/hz)].sum()/sp[int(80/hz):int(5000/hz)].sum())
    return 10*np.log10(H/H.max()),10*np.log10(H[:5].max()/noise),band
