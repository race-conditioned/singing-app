"""Cut a held note out of an imported song's vocal, as a reference clip for the Find and Ear pages.
   refclip.py SONG_ID START END SINGER MIDI

Writes <data>/train/ref/<singer>_<midi>.wav (mono, 48 kHz). Pick one to three seconds of one steady note on an open
vowel; the Session screen's "Beside you" panel shows where a singer's held notes are."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import wave
import numpy as np
from voice import DATA, TRAIN, sr

song, a, b, who, midi = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), sys.argv[4], int(sys.argv[5])
v = np.fromfile(f"{DATA}/songs/{song}/vocal.pcm", dtype='<i2').reshape(-1, 2).mean(axis=1)[int(a * sr):int(b * sr)] / 32768
os.makedirs(TRAIN + 'ref', exist_ok=True)
out = f"{TRAIN}ref/{who}_{midi}.wav"
w = wave.open(out, 'wb'); w.setnchannels(1); w.setsampwidth(2); w.setframerate(sr)
w.writeframes((np.clip(v, -1, 1) * 32767).astype('<i2').tobytes()); w.close()
print(f"{len(v) / sr:.1f} s -> {out}")
