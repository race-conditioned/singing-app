# Reference singers

`singers.tsv` holds each singer's usual values for the Find page's eight bars, on every pitch they hold long enough
to measure: the open vowels together, and single vowels where there was enough material. It is measurements only.
No audio is kept here: the recordings belong to their owners, so the clips behind "Hear Radke" have to be cut on
your own machine from songs you import yourself.

The app reads `singers.tsv` from the data folder (`/data/singing_tool`, or the working directory) and falls back to
this copy when there is none. Measuring a singer writes the data folder's copy.

## Measuring them again

Import each song (Songs screen, or `tools/import.py LINK`), then run the command. The ids are YouTube video ids,
which is also the name of each song's folder. Measuring cuts the clips to hear into `<data>/train/ref`.

    bin/singing_tool --singer Radke 2nWmBJxW9q0 ESOjt2_yJrU z7BW18UkX7o UsJHTKXpFzo qMXESlny4-I hX0lhueeib8 uCA-Ll2CJFQ jakpo7tj7Qw SEbxwmjScr8 a7_e_NY-f3g Tk9TM7-eTmw
    bin/singing_tool --singer Chester 0xyxtzD54rM dHtwZ07N1ic
    bin/singing_tool --singer Flood QY8fTXF58XA
    bin/singing_tool --singer Leto 74s3WXMZZ3Y
    bin/singing_tool --singer Maphra r6L-GUOAhGo
    bin/singing_tool --singer Mercury _Jtpf8N5IDE
    bin/singing_tool --singer Quinn UeNA9xWJ1Gk
    bin/singing_tool --singer Woodland qfe8NvYSPmY
    bin/singing_tool --singer Pavarotti IyeuH1aj4xQ
    bin/singing_tool --singer Swims LKRTvOw9gqw
    bin/singing_tool --singer Eden IKaNodcBiLA

Notes on what is in the file as shipped:

- Radke's last song (`Tk9TM7-eTmw`) has two guest singers. It was measured from a copy with 1:56 to 3:56 of the
  vocal silenced, which is where the guests sing according to one lyric page. Measured whole, it mixes three voices.
- Flood is one live one-take performance. A second song of his was left out because another singer shares it.
- A singer with one song has ranges on few pitches and almost no single vowels. Slow or stripped-back songs give far
  more held notes than fast ones.
- A song id that starts with `-` is taken for an option: give the folder's path in its place.
