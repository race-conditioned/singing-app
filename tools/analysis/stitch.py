"""Clips set side by side at the same loudness, for comparing by ear. The output is stereo; a mono clip sits in
the middle.
   stitch.py OUT.wav CLIP [CLIP ...]

Each CLIP is FILE:START:END in seconds (a path, or a name inside the train folder). A bare number is a pause of
that many seconds (the default pause between clips is 0.5). Example: the singer's note, then mine, twice:
   stitch.py /tmp/ab.wav ref/radke_67.wav:0.1:2.1 find_x.wav:29.2:30.4 1.2 ref/radke_67.wav:0.1:2.1 find_x.wav:29.2:30.4"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import wave
import numpy as np
from voice import load, sr, TRAIN

def stereo(f):
    w = wave.open(f); x = np.frombuffer(w.readframes(w.getnframes()), dtype='<i2') / 32768
    x = x.reshape(-1, w.getnchannels())
    return x[:, :2] if x.shape[1] > 1 else np.repeat(x, 2, axis=1)

def clip(spec, pad=0.06):
    f, a, b = spec.rsplit(':', 2); a, b = float(a), float(b)
    x = stereo(f if os.path.exists(f) else TRAIN + f)
    x = x[max(int((a - pad) * sr), 0):min(int((b + pad) * sr), len(x))].copy()
    x *= 0.12 / (np.sqrt(np.mean(x.mean(axis=1) ** 2)) + 1e-9)
    n = int(0.03 * sr); ramp = np.linspace(0, 1, n)[:, None]; x[:n] *= ramp; x[-n:] *= ramp[::-1]
    return x

parts = []; sound = False
for arg in sys.argv[2:]:
    try:
        parts.append(np.zeros((int(float(arg) * sr), 2))); sound = False
    except ValueError:
        if sound: parts.append(np.zeros((int(0.5 * sr), 2)))
        parts.append(clip(arg)); sound = True
y = np.clip(np.concatenate(parts + [np.zeros((sr, 2))]), -1, 1)
w = wave.open(sys.argv[1], 'wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(sr)
w.writeframes((y * 32767).astype('<i2').tobytes()); w.close()
print(f"{len(y) / sr:.1f} s -> {sys.argv[1]}")
