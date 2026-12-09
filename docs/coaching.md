# Coaching notes: how this tool is used, and what was learned with it

This is a record of two days of work between one singer (a tenor, aiming at modern rock vocals) and Claude, written
so that someone else can clone the repository and run the same process on their own voice with their own Claude.
It has three parts: the loop we worked in, what we learned, and how to advise a singer from the measurements.

Nothing here is a singing method. It is what happened to work for one voice, with the measurements that showed it
working. Treat every "lever" below as something to try and then measure, not as a rule.

## The loop

1. **Sing first, look after.** The singer records a short take (the Find or Whisper page keeps the last 5 to 60
   seconds on space). They sing best looking away from the screen, so nothing is judged while they sing.
2. **Measure the take.** Claude runs the scripts in `tools/analysis` on the newest recording.
3. **Say one or two things, in plain words.** What got better against the last take, and what is still missing.
   A table of numbers is fine as backing, but the sentence the singer acts on should be in the five plain
   qualities below.
4. **Let them hear it.** Stitch the best moment next to the target singer on the same note, at the same loudness
   (`stitch.py`). The singer's ear decides whether the measurement means anything.
5. **Try again.** The singer changes one thing and records another take. Go to 2.

Takes two to ten minutes apart, compared against each other, were worth far more than comparisons across days.
Twenty-odd rounds of this in one evening moved the voice further than anything before it.

When a way of looking at recordings proves useful by hand, build it into the app. The Whisper and Ear pages and the
Session readings all started as one-off scripts.

## Five plain qualities

The singer does not need to think in harmonics. These five names cover almost everything we measured, and the Ear
page (Practice > Ear) trains the ear to tell them apart.

| Quality | What you hear when it is missing | What is measured | What moves it |
|---|---|---|---|
| Weight | lighter, headier, less spoken | the first harmonic against the strongest one above it under 1.3 kHz (usually the second; "closure", in dB) | the folds: leaning in, speaking the note |
| Body | hollow, scooped out | the third harmonic | the vowel: a shade more open or closed |
| Brightness | dull, a hand over the mouth | the share of sound in 1.4 to 2.1 kHz | the tongue: forward and up |
| Edge | soft, rounded off | the share of sound above about 2.1 kHz | twang |
| Clean | airy, husky | harmonics against the noise between them | steady air, firm closure |

The Find page shows these as eight bars: the top of the sound is split into Upper middle (2.1 to 3 kHz) and Edge
(3 to 4 kHz), and two were added when a singer heard a difference the others did not explain. Depth is the second
harmonic over the third: above zero the sound is built on the second (rounder, deeper), below zero on the third
(more open); it moves with the vowel's shape. Air is the share above 4 kHz, which is as much the microphone as the
voice. A bar is green only from the reference singer's usual value up (for Weight and Depth, inside their middle
half): green from the bottom of their range told the singer they had arrived when they had not.

Typical figures, so the numbers mean something:

- **Weight (closure):** 0 to 5 dB is a light, heady setting. 8 to 13 is a moderate, speech-like weight. 17 to 24 is
  a full belt. More is not better; each singer has a usual range and it differs by note.
- **Brightness:** the 1.4 to 2.1 kHz share is around -9 dB for a bright rock vocal and around -20 dB for a dull one.
- **Clean:** 50 dB and up is very clean in a quiet room; under 35 has audible breath or roughness.

One finding that surprised us: what this singer's ear called "body" or "meat" tracked Weight, not the third
harmonic. Ask what a word means to the singer before assuming, and check it with two clips.

## The voice in four controls

Everything above comes down to four things that can be moved separately:

1. **How firmly the folds close** (Weight, and most of Clean).
2. **Where the first resonance sits.** On an open vowel in a belt it sits on the second harmonic.
3. **Where the second resonance sits.** On the third harmonic it gives Body; higher, it gives Brightness.
4. **Twang**, which lifts everything above about 2 kHz.

The most useful single discovery was that 1 and 3 are separate. A dull sound can be the tongue and not the folds,
and a whisper shows which, because a whisper has no fold vibration at all.

## What worked, and what it was for

Each row is something measured as missing, the thing the singer did (in their own words where they had them), and
what the next take showed.

| Missing | What the singer did | What changed |
|---|---|---|
| Brightness on open vowels | Whisper tuning (Practice > Whisper): whisper the vowel and move the tongue until the bright band sits on the target line, then sing through that shape | The forward band rose by more than 10 dB on the same note at the same loudness |
| The tuned shape was lost on "ah" as the voice started | Approached it from the front vowels: tune "ee", then "ay", then "eh", opening the jaw a little each time | The shape held into singing on the front vowels first, then on "ah" |
| Brightness vanished whenever volume was added | "The tip of my tongue touching the bottom of my front teeth", to stop the tongue pulling back | The loudest note of the next take kept its top |
| Weight | "Focusing on more closure, with a bit of a smile"; entering a high note light and leaning in; starting on nearly closed lips and opening | Closure rose from about 10 to 15-19 dB with the brightness kept |
| Weight when singing quietly | Nothing special: there turned out to be a volume floor. Above it the folds stayed closed; about 8 dB lower they let go | Quiet closed singing became possible, which matters for practising at home |
| Position lost in the middle of a phrase | Stopped, found the position again, and went on, instead of singing through | Each stretch after a pause was better than the one before |
| Position lost on particular words | Sang with fewer consonants, vowels held long and consonants late | Notes got longer and steadier. Words ending in "ng" are a trap: the tongue heads for the consonant early |
| Edge | Twang | The region above 2.1 kHz rose by about 9 dB; it did not by itself give Brightness |
| A gentle quiet voice like the target's | Let go further than felt right | The target's quiet voice was itself a light setting. The singer had been holding on to too much |

Things that did not work for this singer: lowering the larynx to get depth (it hurt and did not give the sound),
dragging the heavy setting upward at full volume, and large jumps in volume. Small steps of volume worked.

On rasp: the first attempts showed it holding only where the note underneath was firmly closed, and the target
singers differ in where they use it (one mostly from G#4 upward, another through the low and middle range). The
singer stopped when it began to hurt, and we left it until the clean voice was settled. That order seems right.

## Running it on a new voice

1. **Set up.** `./build.sh`, then `tools/setup.sh` for the song importer. Recordings and songs go under
   `/data/singing_tool` if that folder exists, otherwise in the working directory.
2. **Import two or three songs** by singers the person wants to sound like (Songs screen). Isolated or live vocals
   are easier to read than a dense mix.
3. **Cut reference notes.** On the Session screen, "Beside you" shows where a singer's held notes are. Use
   `tools/analysis/refclip.py` to save a few as `ref/<singer>_<midi>.wav`, across the range. The Find and Ear pages
   use these.
   Then measure each singer for the Find page's bars: `bin/singing_tool --singer NAME SONG_ID [SONG_ID ...]`
   (the song ids are the folder names under `songs`). The page then shows the five qualities live against that
   singer's usual range on the same note.
   The same command also measures each vowel by itself, from the held one-vowel words in the song's transcript, and
   cuts a clip of the longest hold of each (`ref/<singer>_<vowel>_<midi>.wav`). On the Find page, pick the vowel
   being sung and the ranges are that vowel's alone: a singer's "ee" has the first harmonic leading and far more
   upper middle than their "ah", so judging one against the other misleads. One vowel is little material: it takes
   several slow songs before most notes have a range.
4. **Find where the voice changes.** A warm-up (Practice > Warm up), then a siren (Practice > Siren). Note where it
   gets rough or flips. Most male voices have two such places about a fourth apart (see the table below).
5. **Record held notes** on an open vowel around the first change, the second, and a tone above it. Measure with
   `notes.py` and set them beside the reference singer's same notes. Which of the five qualities is short, and on
   which notes?
6. **Pick the largest gap and one lever for it**, and go round the loop.
7. **Do the Ear page** for a few minutes at some point early on. A singer who can hear the five qualities needs far
   less explaining.

## How to advise (for Claude)

- **Measure before you claim, and say when you have not.** Several confident statements in these two days were
  wrong: reading a stronger first harmonic as "more base" (it is the lighter setting); saying every earlier take had
  been dull when one had not; guessing that the singer's "body" meant the third harmonic; assuming their quiet
  singing fell short of the target's when it was holding too much. Each was caught by going back to the recordings.
  Correct yourself plainly when this happens.
- **Trust the singer's ear.** It was ahead of the measurements more than once ("the tone drops out going up to G4"
  turned out to be a 10 dB fall in a band that was not being measured). When they hear something the numbers do
  not show, look for what you are not measuring.
- **One thing at a time, in the plain words.** "Brighter than the last one, still light" is what gets acted on.
- **Compare like with like.** The same vowel, the same note, the same mic position. A harmonic that happens to sit
  on a resonance makes one note look brighter than its neighbour with no change in the voice. A singer's own vowels
  (their accent) are the baseline, not a textbook's.
- **Loudness figures only compare within one setup.** Distance and direction from the mic change them; ratios
  between harmonics are much less affected. Reference clips come from finished studio vocals, which are brighter
  on top than a room recording of the same voice.
- **Show, don't only tell.** A loudness-matched clip next to the target is worth more than a table.
- **Never present a display or a number as judging pitch steadiness** unless that is what was asked for.
- **Leave health advice to the singer unless they raise it.** If they say something hurt, take it seriously and
  suggest stopping that thing for the day.
- **Do not quote song lyrics** in the conversation; refer to words by their place in the phrase.
- **Know the traps in the scripts.** A pitch reader can land an octave low when the odd harmonics are weak (a
  "G3" with no first harmonic is a G4). "Closure" reads low when the strongest harmonic is the third, not the
  second. A share-of-sound figure rises when anything else falls.

## Reference figures

**Second-resonance targets for whisper tuning** (Kenneth Bozeman's chart; the pitch tuned to is not the pitch sung):
oo G5, oh A5, aw B5, ah D6 (classical) or E6 (brighter), eh G6, ay A6, ee B6. On D4, the fifth harmonic is at G6.

**Where male voices usually change** (Richard Miller's figures; zones, not exact notes, and they move with vowel
and volume):

| Voice | First | Second |
|---|---|---|
| Light tenor | E4 | A4 |
| Lyric tenor | D4 | G4 |
| Spinto tenor | C#4 | F#4 |
| Dramatic tenor | C4 | F4 |
| Lyric baritone | B3 | E4 |
| Dramatic baritone | Bb3 | Eb4 |
| Bass-baritone | A3 | D4 |
| Bass | Ab3 | Db4 |

**Singers measured so far** (closure in dB on belted open vowels, from one or two songs each, so rough):

| Singer | Weight | Character |
|---|---|---|
| Ronnie Radke | 6 to 15, moderate and very consistent | Bright through the middle; second resonance near G6 on D4-D#4 |
| Matt Flood | about 6 at D4 rising to 24 at C5 | Thin middle, weight saved for the top; rasp mostly from G#4 up |
| Chester Bennington | 11 at D4 to 20 at A4 | Fuller upper harmonics; rough through the low and middle range |
| Jared Leto | 17 to 22 from D4 | The deepest belt of the group |
| Kellin Quinn | 10 to 15 | The highest and brightest |
| Freddie Mercury | lightens at F#4-G4, belts A4-B4 at 19 to 20 | The most ring |
| Maphra | belts F#4 to B4 at 10 to 20 | Almost nothing above the third harmonic |
| Lucas Woodland | 12 to 25 from F4 to C5 | Keeps the forward band strong throughout |

## Still open

- Carrying the quality of the middle notes upward: on this singer the region from 2.1 to 3 kHz falls away between
  D#4 and G4 while Weight jumps. The plan is a semitone at a time.
- How much of an evening's gain is still there the next day. Nothing here has been tested across days yet.
- Rasp, on a closed note, where the target singers use it.
- The same qualities while imitating different singers, so the result is a set of controls and not one sound.
