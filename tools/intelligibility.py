#!/usr/bin/env python3
"""Intelligibility of the articulatory voice: render fixed sentences with bin/voicedemo --say, transcribe them
with Whisper, and report word accuracy (1 - word error rate). Run with the venv's python:
    /data/singing_tool/venv/bin/python tools/intelligibility.py [OUT_DIR]
"""
import os, re, subprocess, sys, wave
import numpy as np
from faster_whisper import WhisperModel

SENTENCES = [
    "I heard a knock upon my door the other day.",
    "Please call Stella.",
    "Ask her to bring these things with her from the store.",
    "I'm tired of being what you want me to be.",
    "The birch canoe slid on the smooth planks.",
    "We like to sing a song about the sea.",
    "Glue the sheet to the dark blue background.",
    "It's easy to tell the depth of a well.",
    "These days a chicken leg is a rare dish.",
    "Rice is often served in round bowls.",
    "The juice of lemons makes fine punch.",
    "The box was thrown beside the parked truck.",
]

def words(s):
    return re.sub(r"[^a-z' ]", " ", s.lower()).split()

def errors(ref, hyp):
    d = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        prev, d[0] = d[0], i
        for j, h in enumerate(hyp, 1):
            prev, d[j] = d[j], min(d[j] + 1, d[j - 1] + 1, prev + (r != h))
    return d[len(hyp)]

def load16k(path):
    w = wave.open(path)
    x = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768
    n = np.arange(-48, 49)
    h = np.sinc(n / 3.4) * np.hamming(len(n))
    return np.convolve(x, h / h.sum(), "same")[::3].astype(np.float32)

out = sys.argv[1] if len(sys.argv) > 1 else "build/intelligibility"
os.makedirs(out, exist_ok=True)
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
model = WhisperModel("large-v3-turbo", device="cpu", compute_type="int8", cpu_threads=12,
                     download_root="/data/singing_tool/models/whisper")
total = wrong = 0
for i, s in enumerate(SENTENCES):
    path = os.path.join(out, f"s{i}.wav")
    subprocess.run([os.path.join(root, "bin/voicedemo"), "--say", s, path], check=True)
    segs, _ = model.transcribe(load16k(path), language="en", beam_size=5, vad_filter=False)
    hyp = " ".join(x.text.strip() for x in segs)
    e = errors(words(s), words(hyp))
    total += len(words(s))
    wrong += e
    print(f"{1 - e / len(words(s)):5.0%}  {s}\n       heard: {hyp}")
print(f"word accuracy {max(0, 1 - wrong / total):.0%} ({total - wrong} of {total} words)")
