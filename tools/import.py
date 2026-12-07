"""Import a song: import.py [--vocals-only] URL-or-file
Redo the words and slow versions of one already imported: import.py --extras SONG_DIR

Writes songs/<id>/ under the data folder:
  vocal.pcm    the singer, s16le stereo 48 kHz
  backing.pcm  everything else (not with --vocals-only)
  *.75.pcm, *.50.pcm   the same, slower, at the same pitch
  words.txt    start, end (seconds) and text of each word, tab separated
  title.txt    written last, so a folder without it is an unfinished import
Progress goes to stdout, one line per step.
"""
import argparse, hashlib, os, pathlib, re, subprocess, sys

DATA = pathlib.Path(os.environ.get("SINGING_TOOL_DATA", "/data/singing_tool"))
os.environ.setdefault("TORCH_HOME", str(DATA / "models"))


def say(s):
    print(s, flush=True)


def decode(src, rate):
    import numpy as np
    p = subprocess.run(["ffmpeg", "-v", "error", "-i", str(src), "-vn", "-ac", "2", "-ar", str(rate), "-f", "f32le", "-"], capture_output=True)
    if p.returncode:
        sys.exit("Couldn't read the audio: " + p.stderr.decode()[-200:])
    return np.frombuffer(p.stdout, np.float32).reshape(-1, 2)


def write(path, x, rate):
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "f32le", "-ac", "2", "-ar", str(rate), "-i", "-", "-ar", "48000", "-f", "s16le", str(path)],
                   input=x.astype("float32").tobytes(), check=True)


def separate(x):
    """x: (samples, 2) at 44.1 kHz. Returns the vocal and the rest."""
    import torch
    from demucs.apply import apply_model
    from demucs.pretrained import get_model
    model = get_model("htdemucs_ft").eval()
    t = torch.from_numpy(x.copy()).T
    mean, std = t.mean(), t.std() + 1e-8
    dev = "cuda" if torch.cuda.is_available() else "cpu"
    def run(dev):
        with torch.no_grad():
            return apply_model(model, ((t - mean) / std)[None], device=dev, split=True, overlap=0.25)[0]
    try:
        out = run(dev)
    except torch.OutOfMemoryError:  # something else is using the GPU
        torch.cuda.empty_cache()
        say("Separating the vocal from the band (GPU busy: this will take a few minutes)")
        out = run("cpu")
    vocal = (out[model.sources.index("vocals")].cpu() * std + mean).T.numpy()
    return vocal, x - vocal


def slow_versions(out):
    """Both stems go through one stretch, so they stay in time with each other."""
    import numpy as np, soundfile as sf
    stems = [n for n in ("vocal", "backing") if (out / f"{n}.pcm").exists()]
    x = np.concatenate([np.fromfile(out / f"{n}.pcm", np.int16).reshape(-1, 2) for n in stems], axis=1)
    sf.write(out / "full.wav", x, 48000, subtype="PCM_16")
    jobs = [(p, subprocess.Popen(["rubberband", "-3", "-q", "-t", str(100 / p), str(out / "full.wav"), str(out / f"{p}.wav")])) for p in (75, 50)]
    yield
    for p, job in jobs:
        if job.wait():
            sys.exit("Rubber Band couldn't make the slow version")
        y, _ = sf.read(out / f"{p}.wav", dtype="int16")
        for i, n in enumerate(stems):
            y[:, 2 * i:2 * i + 2].tofile(out / f"{n}.{p}.pcm")
        (out / f"{p}.wav").unlink()
    (out / "full.wav").unlink()


def words(out):
    import numpy as np
    from faster_whisper import WhisperModel
    p = subprocess.run(["ffmpeg", "-v", "error", "-f", "s16le", "-ar", "48000", "-ac", "2", "-i", str(out / "vocal.pcm"), "-ac", "1", "-ar", "16000", "-f", "f32le", "-"], capture_output=True, check=True)
    model = WhisperModel("large-v3-turbo", device="cpu", compute_type="int8", cpu_threads=12, download_root=str(DATA / "models" / "whisper"))
    segments, _ = model.transcribe(np.frombuffer(p.stdout, np.float32), word_timestamps=True, condition_on_previous_text=False, vad_filter=True)
    lines = [f"{w.start:.2f}\t{w.end:.2f}\t{w.word.strip()}" for s in segments for w in s.words]
    (out / "words.txt").write_text("\n".join(lines))


def extras(out):
    say("Finding the words and making slow versions")
    slow = slow_versions(out)
    next(slow)
    words(out)
    next(slow, None)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--vocals-only", action="store_true", help="the recording is already just the singer")
    ap.add_argument("--extras", action="store_true")
    ap.add_argument("source")
    a = ap.parse_args()
    if a.extras:
        return extras(pathlib.Path(a.source))

    local = pathlib.Path(a.source).expanduser()
    if a.source.startswith(("http://", "https://")):
        import yt_dlp
        say("Downloading")
        opts = {"format": "bestaudio/best", "noplaylist": True, "quiet": True, "noprogress": True, "no_warnings": True,
                "js_runtimes": {"node": {}}, "outtmpl": str(DATA / "songs" / "%(id)s" / "source.%(ext)s")}
        try:
            with yt_dlp.YoutubeDL(opts) as y:
                info = y.extract_info(a.source)
                src = pathlib.Path(info["requested_downloads"][0]["filepath"])
        except yt_dlp.utils.DownloadError as e:
            sys.exit("Download failed: " + re.sub(r"\x1b\[[0-9;]*m", "", str(e))[:200])
        title, out = info["title"], src.parent
    elif local.is_file():
        src, title = local, local.stem
        out = DATA / "songs" / ("file-" + hashlib.sha1(str(local.resolve()).encode()).hexdigest()[:10])
        out.mkdir(parents=True, exist_ok=True)
    else:
        sys.exit("Not a link or a file: " + a.source)

    (out / "backing.pcm").unlink(missing_ok=True)
    if a.vocals_only:
        say("Converting")
        write(out / "vocal.pcm", decode(src, 48000), 48000)
    else:
        say("Separating the vocal from the band")
        vocal, rest = separate(decode(src, 44100))
        write(out / "vocal.pcm", vocal, 44100)
        write(out / "backing.pcm", rest, 44100)
    extras(out)
    (out / "title.txt").write_text(title)
    say("Done")


main()
