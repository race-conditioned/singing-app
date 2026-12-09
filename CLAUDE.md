# Working on this project

A tool for analysing a singing voice and training it against reference singers. Odin, SDL3, microui, miniaudio;
analysis scripts in Python (numpy only).

## If you are here to help someone with their voice

Read `docs/coaching.md` first. It describes the loop (record, measure, say one thing in plain words, play it next
to the target, try again), the five plain qualities to talk in (Weight, Body, Brightness, Edge, Clean), what worked
for the first singer, and the mistakes to avoid when advising. The scripts in `tools/analysis` do the measuring:

    python3 tools/analysis/notes.py [FILE]      # held notes and their harmonics; newest recording if no file
    python3 tools/analysis/rough.py [FILE]      # roughness over time
    python3 tools/analysis/whisper.py [FILE]    # a Whisper-page take: the whisper's bands, then the sung notes
    python3 tools/analysis/stitch.py OUT CLIP…  # clips side by side at matched loudness
    python3 tools/analysis/studio.py IN OUT     # a take through a rough studio chain
    python3 tools/analysis/refclip.py …         # cut a reference note from an imported song

Recordings are in `<data>/train`, songs in `<data>/songs`, where `<data>` is `/data/singing_tool` if it exists and
the working directory otherwise. Give the singer a command to play a clip; you cannot hear it, so say so.

## If you are here to change the code

    ./build.sh            # bin/singing_tool
    ./build.sh test       # every package's tests
    SDL_VIDEO_DRIVER=offscreen bin/singing_tool --shot out.bmp train whisper=91:take.wav   # a check without a window
    bin/singing_tool --singer NAME SONG_ID [SONG_ID ...]   # measure a reference singer for the Find page's bars

- `src/dsp`: the analyser (pitch, formants, harmonics). `src/measure`: notes, closure, the reshaping filter, whisper
  bands, ear-training changes; no window needed, and tested. `src/voice`: the synthetic voice. `src/song`: imported
  songs. `src/audio`: the device. `src/app`: the screens, one file or group of files per screen
  (`session*`, `train*` for Practice, `voice_*`, `sing_*`, `word_*`).
- Check a screen with the headless `--shot` mode and look at the picture. Do not open a window on the user's desktop.
- Checks and tests must never write to the user's recordings. The check mode sets a no-save flag; keep it that way.
- Anything that turns sound into a number belongs in `src/measure` (or `src/dsp`) with a test, because a silent
  mistake there misleads the singer.
- Build to `build/next/` and move the binary into `bin/` only when it works; the app may be running.
