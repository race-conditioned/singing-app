package app

// Reference singers for the Find page: each one's usual values for the six bars on every pitch, measured from their imported
// songs with the same code that reads the microphone.
//   singing_tool --singer NAME SONG_ID [SONG_ID ...]   measure (or measure again) one singer
// A singer is measured twice over: every held open vowel together, and each vowel by itself, told from the words.
// The results are kept in singers.tsv in the data folder.

import "../dsp"
import "../measure"
import "../song"
import "../voice"
import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

data_dir :: proc() -> string {return os.exists("/data/singing_tool") ? "/data/singing_tool" : "."}
singers_path :: proc() -> string {return fmt.tprintf("%s/singers.tsv", data_dir())}

// The singers measured so far come with the source (refs/singers.tsv), so a fresh clone has ranges to show before any
// song is imported. Measuring a singer writes the data folder's own copy, which is read in its place from then on.
SINGERS_SHIPPED :: #directory + "../../refs/singers.tsv"

singers_load :: proc() -> [dynamic]measure.Singer {
	data, err := os.read_entire_file(singers_path(), context.allocator)
	if err != nil do data, err = os.read_entire_file(SINGERS_SHIPPED, context.allocator)
	if err != nil do return nil
	defer delete(data)
	return measure.singers_parse(string(data))
}

// What one pass over a singer's songs gathers: the open vowels together, each vowel by itself, and for each vowel and
// pitch the longest held word, to be cut as a clip to hear.
Singer_Pass :: struct {
	open:   measure.Collector,
	vowels: [measure.Vowel]measure.Collector,
	longest: [measure.Vowel][128]int, // frames, of the clip already written
	name:   string,
	clips:  int,
}

// singer_add: the open-vowel moments of the held notes in one song, and its held one-vowel words by vowel, into the
// pass. Returns seconds used for each.
singer_add :: proc(c: ^Singer_Pass, dir: string) -> (secs, vowel_secs: f32, ok: bool) {
	s := song.load(dir)
	defer song.destroy(s)
	for !intrinsics.atomic_load(&s.ready) do time.sleep(20 * time.Millisecond)
	if s.failed do return 0, 0, false
	fr := s.frames
	h := make([]measure.Hop, len(fr))
	defer delete(h)
	for f, i in fr {
		h[i] = {voiced = f.voiced, level = f.level}
		if f.voiced {
			h[i].midi = measure.midi_of(f.f0)
			for j in 0 ..< measure.HARM do h[i].harm[j] = f.harm[j]
		}
	}
	notes: [dynamic]measure.Note
	defer delete(notes)
	measure.held_notes(h, &notes, 30, 10)
	re := new(dsp.Analyser)
	defer free(re)
	dsp.init(re)
	q := new(dsp.Quality)
	defer free(q)
	dsp.quality_init(q)
	x: [dsp.FFT_N]f32
	v := s.vocal
	recent :: proc(x: []f32, v: []song.Stereo, frame: int) {
		start := frame * dsp.HOP + song.LAG - dsp.FFT_N
		for &sample, j in x {
			p := start + j
			sample = (f32(v[p][0]) + f32(v[p][1])) / 65536 if p >= 0 && p < len(v) else 0
		}
	}
	for n in notes do for i := n.a + 10; i < n.b; i += 3 {
		if !fr[i].voiced do continue
		recent(x[:], v, i)
		dsp.spectrum(re, x[:])
		f0 := fr[i].f0
		if !measure.open_vowel(re.db[:], f0) do continue
		r := measure.read_qualities(re.db[:], f0, dsp.quality(q, x[:], f0).clear)
		measure.collect(&c.open, int(measure.midi_of(f0) + 0.5), r, dsp.harmonic_levels(re.db[:], f0))
		secs += 0.03
	}
	// The vowels: each word of one vowel, where its pitch is held (within half a semitone of the word's middle pitch).
	voice.load_dict()
	for w in s.words {
		if w.last - w.first < 30 || w.last - w.first > 600 do continue
		ph, _ := voice.phonemes(w.text)
		vw, glide, known := measure.vowel_of(ph[:])
		if !known do continue
		a := w.first + 8 // past the consonant
		b := glide ? w.first + (w.last - w.first) * 6 / 10 : w.last - 5
		pitches := make([dynamic]f32, context.temp_allocator)
		for i in a ..< b do if fr[i].voiced do append(&pitches, measure.midi_of(fr[i].f0))
		if len(pitches) < 15 do continue
		slice.sort(pitches[:])
		mid := pitches[len(pitches) / 2]
		m := int(mid + 0.5)
		held := 0
		for i in a ..< b {
			if !fr[i].voiced || abs(measure.midi_of(fr[i].f0) - mid) > 0.5 do continue
			held += 1
			if (i - a) % 3 != 0 do continue
			recent(x[:], v, i)
			dsp.spectrum(re, x[:])
			// An open vowel has to sound open, as in the first pass: the words say "ah" for a breathy quiet line and for
			// a word the timing has wrong, and those dragged the "ah" range far under the singer's real one.
			if vw != .Ee && vw != .Ih && vw != .Oo && !measure.open_vowel(re.db[:], fr[i].f0) do continue
			r := measure.read_qualities(re.db[:], fr[i].f0, dsp.quality(q, x[:], fr[i].f0).clear)
			measure.collect(&c.vowels[vw], m, r, dsp.harmonic_levels(re.db[:], fr[i].f0), measure.VOWEL_SPREAD)
			vowel_secs += 0.03
		}
		// the longest hold of this vowel on this pitch is the one to hear
		if c.name != "" && m >= 0 && m < 128 && held >= 30 && held > c.longest[vw][m] {
			c.longest[vw][m] = held
			from := max((w.first - 10) * dsp.HOP + song.LAG, 0)
			to := min((min(w.last, w.first + 300) + 10) * dsp.HOP + song.LAG, len(v))
			clip := make([]f32, max(to - from, 0))
			defer delete(clip)
			for &sample, j in clip do sample = (f32(v[from + j][0]) + f32(v[from + j][1])) / 65536
			fade := min(dsp.SR / 50, len(clip) / 2)
			for j in 0 ..< fade {
				g := f32(j) / f32(fade)
				clip[j] *= g
				clip[len(clip) - 1 - j] *= g
			}
			_ = os.make_directory(fmt.tprintf("%s/ref", train_dir()))
			take_write(fmt.tprintf("%s/%s", train_dir(), singer_clip(c.name, vw, m)), clip)
			c.clips += 1
		}
	}
	return secs, vowel_secs, true
}

// singer_clip: where a singer's clip of one vowel on one pitch is kept, under the recordings folder.
singer_clip :: proc(name: string, v: measure.Vowel, midi: int) -> string {
	return fmt.tprintf("ref/%s_%s_%d.wav", strings.to_lower(name, context.temp_allocator), measure.VOWEL_NAMES[v], midi)
}

// singer_command: `--singer NAME SONG...`. A song is a folder, or the name of one in the songs folder.
singer_command :: proc(args: []string) {
	if len(args) < 2 {
		fmt.eprintln("singing_tool --singer NAME SONG_ID [SONG_ID ...]")
		os.exit(1)
	}
	c := new(Singer_Pass)
	c.name = args[0]
	for a in args[1:] {
		dir := os.exists(a) ? a : fmt.tprintf("%s/songs/%s", data_dir(), a)
		secs, vowel_secs, ok := singer_add(c, dir)
		if !ok {
			fmt.eprintfln("Couldn't read %s", dir)
			os.exit(1)
		}
		fmt.printfln("%s: %.0f s of open vowels on held notes, %.0f s of held one-vowel words", a, secs, vowel_secs)
		free_all(context.temp_allocator)
	}
	s := measure.summarise(&c.open, args[0])
	old := singers_load()
	all: [dynamic]measure.Singer
	for x in old do if x.name != s.name do append(&all, x)
	append(&all, s)
	vowel_notes: [measure.Vowel]int
	for v in measure.Vowel {
		if v == .Open do continue
		vs := measure.summarise(&c.vowels[v], args[0], v)
		for n in vs.notes do if n.n >= measure.SINGER_FEW do vowel_notes[v] += 1
		append(&all, vs)
	}
	text := measure.singers_text(all[:])
	if os.write_entire_file(singers_path(), transmute([]u8)text) != nil {
		fmt.eprintln("Couldn't write", singers_path())
		os.exit(1)
	}
	fmt.printfln("%-6s %5s  %-14s %-14s %-14s %-14s %-14s %-14s %-14s %-14s", "note", "secs", "weight", "depth", "ring", "brightness", "upper middle", "edge", "air", "clean")
	for n, m in s.notes {
		if n.n < measure.SINGER_FEW do continue
		b := strings.builder_make(context.temp_allocator)
		for q in measure.Bar do fmt.sbprintf(&b, " %-14s", fmt.tprintf("%.0f %.0f %.0f %.0f", n.q[q][0], n.q[q][1], n.q[q][2], n.q[q][3]))
		fmt.printfln("%-6s %5s %s", midi_name(m), fmt.tprintf("%.1f", f32(n.n) * 0.03), strings.to_string(b))
	}
	fmt.print("Pitches with a reference, by vowel:")
	for v in measure.Vowel do if v != .Open do fmt.printf(" %s %d", measure.VOWEL_NAMES[v], vowel_notes[v])
	fmt.printfln("\n%d clips cut to %s/ref", c.clips, train_dir())
	fmt.println("Saved to", singers_path())
}
