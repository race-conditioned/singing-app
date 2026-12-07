package app

// Session: the centre of the app. It listens all the time and judges nothing while you sing. One key keeps the last
// stretch as a take (or each phrase keeps itself); the take is split into its held notes, and each note is read
// for the things that turned out to matter: how firmly the folds close, how it arrives, how full the upper
// harmonics are, the forward band, how clean it is and how rough. A singer from the song list can be put beside
// any note: their harmonics as a ghost behind yours, their note and yours played one after the other at the same
// loudness, and your own note reshaped to their balance. Two more views set you against the singer note by note,
// and against yourself over the days.

import "../audio"
import "../dsp"
import "../song"
import "base:intrinsics"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import mu "vendor:microui"

// The palette: a dark stage, your voice in brass, the other singer as a pale ghost.
STAGE :: Color{.066, .086, .137, 1}
WING :: Color{.098, .125, .192, 1}
RULE :: Color{.18, .22, .31, 1}
BRASS :: Color{.886, .659, .235, 1}
GHOST :: Color{.63, .72, .86, 1}
PAPER :: Color{.93, .91, .86, 1}
MUTE :: Color{.55, .60, .69, 1}

@(rodata) S_KEEPS := [?]int{5, 10, 20, 40}
S_ROLL :: 41 // seconds always held
S_HARM :: 8

S_Hop :: struct {
	voiced, rough: bool, // rough: no clean pitch, but the rough-voice reader still found the note
	midi, level, clear, band, sub: f32,
	harm:   [S_HARM]f32,
}

// A held note of a take (or of a song): where it is, and what it measured once it had arrived.
S_Note :: struct {
	a, b:  int, // hops, b excluded
	midi:  int,
	secs:  f32,
	level: f32, // dBFS
	depth: f32, // dB the second harmonic stands over the first: the firmer the folds close, the higher
	early: f32, // the same over the first 0.3 s: how it arrived
	full:  f32, // harmonics 3 to 5, dB under the strongest
	band:  f32, // share of the sound in 1.4 to 2.1 kHz, dB
	clear: f32, // harmonics over the gaps between them, dB
	rough: f32, // share of the note with no clean pitch, 0 to 1
	sub:   f32, // a tone half way between the harmonics, dB against the strongest of the first two: a rattle
	harm:  [S_HARM]f32,
}

S_Take :: struct {
	date, clock: string,
	file:        string,
	secs:        f32,
	notes:       [dynamic]S_Note,
	trace:       [dynamic]f32, // the note heard every 20 ms, 0 where there was no voice
}

S_Player :: struct {
	buf:  []f32,
	pos:  i64, // atomic
	on:   bool, // atomic
	loop: bool,
}

Drill_Kind :: enum {None, Ladder, Below, Onset, Lips, Light}
@(rodata) DRILL_NAMES := [Drill_Kind]string{.None = "", .Ladder = "Belt ladder", .Below = "Arrive from below", .Onset = "Start on the note", .Lips = "Closed lips, then open", .Light = "Light, then lean"}
@(rodata) DRILL_HOW := [Drill_Kind]string {
	.None   = "",
	.Ladder = "A short call on the note, bright and wide. When it comes out firm and clean the note goes up a semitone. Add volume in small steps; if it gets rougher, stay.",
	.Below  = "Slide up into the note from a third under and hold it. \"Arrival\" shows whether it was firm from the first moment or let go and caught again.",
	.Onset  = "Start straight on the note from a consonant, no build. \"Arrival\" is the first third of a second.",
	.Lips   = "Find the note on nearly closed lips, then open to the vowel without changing anything in the throat.",
	.Light  = "Start the note light, in head voice, then lean into it until the second harmonic takes over.",
}

Studio :: struct {
	q:          dsp.Quality,
	re:         ^dsp.Analyser, // for reading a song's notes again
	roll:       [dynamic]S_Hop,
	roll_audio: [dynamic]f32,
	keep:       int, // seconds
	takes:      [dynamic]S_Take, // today's
	audio:      [dynamic][]f32, // per take; nil until wanted
	history:    [dynamic]S_Take, // earlier days, without sound
	loaded:     bool,
	sel, note:  int, // the take and the note in view, -1 none
	msg:        string,
	view:       enum {Take, Notes, Time},
	pitch:      int, // the note the Over time view follows
	// keeping each phrase by itself, and saying how it went with a sound
	auto, sound: bool,
	sung, quiet, span: int,
	last_midi:  f32,
	since:      int,
	drill:      Drill_Kind,
	target:     int,
	tone_left:  f32,
	// the other singer
	ref:        ^song.Song,
	ref_title:  string,
	ref_done:   bool,
	ref_notes:  [dynamic]S_Note,
	ref_pick:   int, // which of their notes is beside mine, -1 none
	choosing:   bool,
	scroll:     int,
	play:       S_Player,
	playing:    enum {None, Mine, Theirs, Both, Shaped, Three, Cue},
}

studio: ^Studio

studio_dir :: proc() -> string {
	return os.exists("/data/singing_tool") ? "/data/singing_tool/takes" : "takes"
}

studio_open :: proc() {
	if studio == nil {
		studio = new(Studio)
		dsp.quality_init(&studio.q)
		studio.re = new(dsp.Analyser)
		dsp.init(studio.re)
		studio.keep = 10
		studio.sel, studio.note, studio.ref_pick = -1, -1, -1
		studio.target = 67
	}
	s := studio
	if !s.loaded {
		s.loaded = true
		if !headless {
			date, _ := today()
			if dirs, err := os.read_all_directory_by_path(studio_dir(), context.temp_allocator); err == nil {
				for d in dirs {
					data, rerr := os.read_entire_file(fmt.tprintf("%s/takes.json", d.fullpath), context.allocator)
					if rerr != nil do continue
					list: [dynamic]S_Take
					if json.unmarshal(data, &list) != nil do continue
					for k in list do append(k.date == date ? &s.takes : &s.history, k)
				}
			}
			slice.sort_by(s.history[:], proc(a, b: S_Take) -> bool {return a.date < b.date || a.date == b.date && a.clock < b.clock})
			resize(&s.audio, len(s.takes))
			if len(s.takes) > 0 do studio_select(s, len(s.takes) - 1)
		}
	}
	intrinsics.atomic_store(&app.audio.synth_user, rawptr(s))
	intrinsics.atomic_store(&app.audio.synth, audio.Synth(studio_synth))
}

studio_close :: proc() {
	if studio == nil do return
	studio_stop(studio)
	notes_tone(0, false)
	if intrinsics.atomic_load(&app.audio.synth_user) == rawptr(studio) do intrinsics.atomic_store(&app.audio.synth, nil)
}

studio_synth :: proc(user: rawptr, out: []f32) {
	s := (^Studio)(user)
	for &v in out do v = 0
	if !intrinsics.atomic_load(&s.play.on) do return
	pos := intrinsics.atomic_load(&s.play.pos)
	buf := s.play.buf
	if len(buf) == 0 do return
	for &v in out {
		if pos >= i64(len(buf)) {
			if !s.play.loop {
				intrinsics.atomic_store(&s.play.on, false)
				break
			}
			pos = 0 // side by side goes round until stopped
		}
		v = buf[pos]
		pos += 1
	}
	intrinsics.atomic_store(&s.play.pos, pos)
}

studio_stop :: proc(s: ^Studio) {
	if intrinsics.atomic_load(&s.play.on) {
		intrinsics.atomic_store(&s.play.on, false)
		audio.hold(&app.audio)
	}
	s.playing = .None
}

studio_start :: proc(s: ^Studio, out: [dynamic]f32, what: type_of(s.playing), loop: bool) {
	delete(s.play.buf)
	s.play.buf = out[:]
	s.play.loop = loop
	intrinsics.atomic_store(&s.play.pos, 0)
	s.playing = what
	intrinsics.atomic_store(&s.play.on, true)
}

// read_hop: one moment of sound as a hop. With no clean pitch but a voice still there, the rough-voice reader is
// tried, and believed only if it lands near `near` (the note just before).
read_hop :: proc(q: ^dsp.Quality, f: dsp.Frame, db: []f32, recent: []f32, near: f32) -> (k: S_Hop) {
	k.voiced, k.level = f.voiced, f.level
	f0 := f.f0
	if !f.voiced && f.level > -48 && near > 0 {
		r, dip := dsp.yin_rough(recent[len(recent) - dsp.YIN_N:])
		if dip < 0.55 && r > 0 {
			m := f32(hz_midi(f64(r)))
			for o in ([3]f32{0, -12, 12}) do if abs(m + o - near) < 1.2 {
				k.voiced, k.rough = true, true
				f0 = r * math.pow(2, o / 12)
				break
			}
		}
	}
	if !k.voiced do return
	k.midi = f32(hz_midi(f64(f0)))
	h := f.voiced ? f.harm : dsp.harmonic_levels(db, f0)
	for i in 0 ..< S_HARM do k.harm[i] = h[i]
	k.clear = dsp.quality(q, recent, f0).clear
	k.band = band_share(db, 1400, 2100)
	k.sub = max(dsp.db_at(db, 0.5 * f0), dsp.db_at(db, 1.5 * f0), dsp.db_at(db, 2.5 * f0)) - max(dsp.db_at(db, f0), dsp.db_at(db, 2 * f0))
	return
}

// studio_hear: the mic, every 10 ms. Nothing here is shown as a judgement; it only remembers.
studio_hear :: proc(hop: []f32) {
	s := studio
	if s == nil || app.screen != .Session do return
	k := read_hop(&s.q, app.live.a.frame, app.live.a.db[:], app.live.recent[:], s.since < 30 ? s.last_midi : 0)
	if k.voiced && !k.rough do s.last_midi, s.since = k.midi, 0
	else do s.since += 1
	append(&s.roll, k)
	append(&s.roll_audio, ..hop)
	if len(s.roll) > (S_ROLL + 1) * 100 {
		remove_range(&s.roll, 0, 100)
		remove_range(&s.roll_audio, 0, dsp.SR)
	}
	// each phrase by itself: once a second or more has been sung and 0.4 s of quiet follows, it is kept
	if intrinsics.atomic_load(&s.play.on) || app.audio.tone.f0 > 0 { 	// my own sounds aren't singing
		s.sung, s.quiet, s.span = 0, 0, 0
		return
	}
	if s.sung > 0 do s.span += 1
	if k.voiced {
		if s.sung == 0 do s.span = 1
		s.sung += 1
		s.quiet = 0
	} else if s.sung > 0 {
		s.quiet += 1
		if s.quiet >= 40 {
			if s.auto && s.sung >= 100 do studio_keep(s, min(s.span + 30, S_ROLL * 100))
			s.sung, s.quiet, s.span = 0, 0, 0
		}
	}
}

band_share :: proc(db: []f32, lo, hi: f32) -> f32 {
	sum :: proc(db: []f32, lo, hi: f32) -> (s: f32) {
		for b in int(lo / dsp.BIN_HZ) ..< min(int(hi / dsp.BIN_HZ), len(db)) do s += math.pow(10, db[b] / 10)
		return
	}
	return 10 * math.log10(sum(db, lo, hi) / max(sum(db, 60, 8000), 1e-20) + 1e-12)
}

// s_notes: the held notes in a run of hops. A note is a quarter of a second or more on one pitch; a short gap
// inside it (a consonant, a misread) doesn't end it.
s_notes :: proc(h: []S_Hop, out: ^[dynamic]S_Note, shortest := 25, gaps := 4) {
	i := 0
	for i < len(h) {
		if !h[i].voiced {
			i += 1
			continue
		}
		m := int(math.round(h[i].midi))
		last, gap := i, 0
		for j := i; j < len(h); j += 1 {
			if h[j].voiced && abs(h[j].midi - f32(m)) < 0.7 {
				last, gap = j, 0
			} else {
				gap += 1
				if gap > gaps do break
			}
		}
		if last + 1 - i >= shortest do append(out, s_measure(h, i, last + 1, m))
		i = last + 1
	}
}

s_med :: proc(col: ^[dynamic]f32) -> f32 {
	if len(col) == 0 do return 0
	slice.sort(col[:])
	return col[len(col) / 2]
}

// s_measure: a note read once it has arrived: its first 80 ms are left out, and so is any hop off the pitch.
s_measure :: proc(h: []S_Hop, a, b, m: int) -> (n: S_Note) {
	n.a, n.b, n.midi = a, b, m
	n.secs = f32(b - a) / 100
	from := a + 8 if b - a > 20 else a
	col := make([dynamic]f32, context.temp_allocator)
	on :: proc(k: S_Hop, m: int) -> bool {return k.voiced && abs(k.midi - f32(m)) < 0.7}
	Pick :: enum {Level, Depth, Full, Band, Clear, Sub}
	for what in Pick {
		clear(&col)
		for k in h[from:b] do if on(k, m) {
			switch what {
			case .Level: append(&col, k.level)
			case .Depth: append(&col, k.harm[1] - k.harm[0])
			case .Full: append(&col, (k.harm[2] + k.harm[3] + k.harm[4]) / 3)
			case .Band: append(&col, k.band)
			case .Clear: append(&col, k.clear)
			case .Sub: append(&col, k.sub)
			}
		}
		v := s_med(&col)
		switch what {
		case .Level: n.level = v
		case .Depth: n.depth = v
		case .Full: n.full = v
		case .Band: n.band = v
		case .Clear: n.clear = v
		case .Sub: n.sub = v
		}
	}
	clear(&col)
	for k in h[a:min(a + 30, b)] do if on(k, m) do append(&col, k.harm[1] - k.harm[0])
	n.early = s_med(&col)
	for i in 0 ..< S_HARM {
		clear(&col)
		for k in h[from:b] do if on(k, m) do append(&col, k.harm[i])
		n.harm[i] = s_med(&col)
	}
	bad := 0
	for k in h[a:b] do if !k.voiced || k.rough do bad += 1
	n.rough = f32(bad) / f32(max(b - a, 1))
	// A "note" whose first harmonic is all but absent is the note an octave up with a rattle under it: the folds
	// taking two cycles to repeat. Read it as that: its even harmonics are the real ones, its odd ones the rattle.
	if n.depth > 30 && m + 12 < 100 {
		old := n.harm
		n.midi = m + 12
		n.sub = max(old[0], old[2]) - max(old[1], old[3])
		for i in 0 ..< S_HARM do n.harm[i] = i < S_HARM / 2 ? old[2 * i + 1] : -40
		top: f32 = -200
		for v in n.harm[:S_HARM / 2] do top = max(top, v)
		for &v in n.harm[:S_HARM / 2] do v -= top
		n.depth = n.harm[1] - n.harm[0]
		n.early = n.depth
		n.full = (n.harm[2] + n.harm[3]) / 2
	}
	return
}

// studio_keep: the last stretch becomes a take. hops = 0 keeps the chosen number of seconds.
studio_keep :: proc(s: ^Studio, want := 0) {
	phrase := want > 0
	hops := min(want > 0 ? want : s.keep * 100, len(s.roll))
	if hops < 100 {
		if !phrase do s.msg = "Nothing heard yet. Check the mic is on, then sing and press space."
		return
	}
	h := s.roll[len(s.roll) - hops:]
	k: S_Take
	s_notes(h, &k.notes)
	if len(k.notes) == 0 {
		if !phrase do s.msg = fmt.aprintf("No held note in the last %d seconds, so nothing was kept.", s.keep)
		return
	}
	k.date, k.clock = today()
	k.secs = f32(hops) / 100
	for i := 0; i < hops; i += 2 do append(&k.trace, h[i].voiced ? h[i].midi : 0)
	x := slice.clone(s.roll_audio[len(s.roll_audio) - hops * dsp.HOP:])
	if !headless {
		dir := fmt.tprintf("%s/%s", studio_dir(), k.date)
		_ = os.make_directory(studio_dir())
		_ = os.make_directory(dir)
		k.file = fmt.aprintf("take_%s%s_%d.wav", k.clock[:2], k.clock[3:], len(s.takes))
		take_write(fmt.tprintf("%s/%s", dir, k.file), x)
	}
	append(&s.takes, k)
	append(&s.audio, x)
	studio_save(s)
	studio_select(s, len(s.takes) - 1)
	s.msg = ""
	if s.drill != .None do drill_after(s)
	else if s.sound && s.note >= 0 do studio_cue(s, verdict(s, k.notes[s.note]))
}

studio_save :: proc(s: ^Studio) {
	if headless || len(s.takes) == 0 do return
	date := s.takes[len(s.takes) - 1].date
	if data, err := json.marshal(s.takes[:], {pretty = false}, context.temp_allocator); err == nil {
		_ = os.write_entire_file(fmt.tprintf("%s/%s/takes.json", studio_dir(), date), data)
	}
}

// studio_select: a take comes into view, on its longest note (in a drill, the longest on the note being worked).
studio_select :: proc(s: ^Studio, i: int) {
	studio_stop(s)
	s.sel, s.note = i, -1
	if i < 0 do return
	best: f32
	for n, j in s.takes[i].notes {
		v := n.secs + (s.drill != .None && n.midi == s.target ? 100 : 0)
		if v > best do best, s.note = v, j
	}
	studio_match(s)
}

// studio_audio: a take's sound, read from its file the first time it is wanted.
studio_audio :: proc(s: ^Studio, i: int) -> []f32 {
	if s.audio[i] == nil {
		k := s.takes[i]
		data, err := os.read_entire_file(fmt.tprintf("%s/%s/%s", studio_dir(), k.date, k.file), context.allocator)
		if err != nil || len(data) <= 44 do return nil
		defer delete(data)
		pcm := slice.reinterpret([]i16, data[44:])
		x := make([]f32, len(pcm))
		for v, j in pcm do x[j] = f32(v) / 32768
		s.audio[i] = x
	}
	return s.audio[i]
}

// ---- how it went, as a word and as a sound ----

Verdict :: struct {
	have:                 bool, // there was an earlier note on this pitch
	firmer, fuller, cleaner: f32, // dB against it
	clock:                string,
}

// verdict: this note against the last earlier one on the same pitch, today or before.
verdict :: proc(s: ^Studio, me: S_Note) -> (v: Verdict) {
	against :: proc(list: []S_Take, upto: int, me: S_Note) -> (v: Verdict) {
		for i := upto - 1; i >= 0; i -= 1 do for n in list[i].notes do if n.midi == me.midi {
			return {true, me.depth - n.depth, me.full - n.full, me.clear - n.clear, list[i].clock}
		}
		return
	}
	upto := s.sel if s.sel >= 0 else len(s.takes)
	v = against(s.takes[:], upto, me)
	if !v.have {
		v = against(s.history[:], len(s.history), me)
		if v.have do v.clock = "an earlier day"
	}
	return
}

studio_reading :: proc(s: ^Studio, me: S_Note) -> string {
	v := verdict(s, me)
	if !v.have do return fmt.tprintf("Your first %s.", midi_name(me.midi))
	part :: proc(v: f32, more, less: string) -> string {
		if abs(v) < 2 do return ""
		return fmt.tprintf("%.0f dB %s", abs(v), v > 0 ? more : less)
	}
	out := ""
	for p in ([3]string{part(v.firmer, "firmer", "lighter"), part(v.fuller, "fuller", "thinner"), part(v.cleaner, "cleaner", "rougher")}) {
		if p != "" do out = out == "" ? p : fmt.tprintf("%s, %s", out, p)
	}
	if out == "" do out = "about the same"
	return fmt.tprintf("Against your last %s (%s): %s.", midi_name(me.midi), v.clock, out)
}

// studio_cue: the verdict as a sound, so there is no need to look: two notes rising for firmer, falling for
// lighter, one for the same; a low note after them if it got rougher.
studio_cue :: proc(s: ^Studio, v: Verdict) {
	studio_stop(s)
	out := make([dynamic]f32)
	beep :: proc(out: ^[dynamic]f32, hz: f32, secs: f32 = 0.09) {
		n := int(secs * dsp.SR)
		for i in 0 ..< n {
			env := min(f32(i), f32(n - 1 - i), 400) / 400
			append(out, 0.07 * env * math.sin(2 * math.PI * hz * f32(i) / dsp.SR))
		}
		for _ in 0 ..< 1400 do append(out, 0)
	}
	for _ in 0 ..< 4800 do append(&out, 0)
	switch {
	case !v.have || abs(v.firmer) < 2: beep(&out, 660, 0.12)
	case v.firmer > 0: beep(&out, 660);beep(&out, 880)
	case: beep(&out, 660);beep(&out, 495)
	}
	if v.have && v.cleaner < -4 do beep(&out, 247, 0.16)
	studio_start(s, out, .Cue, false)
}

// drill_after: a drill's take has landed: say how it went, and on the ladder go up when it was firm and clean.
drill_after :: proc(s: ^Studio) {
	k := s.takes[len(s.takes) - 1]
	me: ^S_Note
	for &n in k.notes do if n.midi == s.target && (me == nil || n.secs > me.secs) do me = &n
	if me == nil {
		s.msg = fmt.aprintf("That wasn't on %s, so it doesn't count for the drill. It is kept all the same.", midi_name(s.target))
		return
	}
	v := verdict(s, me^)
	if s.sound do studio_cue(s, v)
	switch s.drill {
	case .None:
	case .Ladder:
		if me.depth >= 10 && me.clear >= 22 && !(v.have && v.cleaner < -4) {
			s.msg = fmt.aprintf("%s was firm and clean (closure %.0f). Up to %s.", midi_name(s.target), me.depth, midi_name(s.target + 1))
			s.target = min(s.target + 1, 84)
		} else if me.depth < 10 do s.msg = fmt.aprintf("%s: closure %.0f. Stay here; the second harmonic isn't leading by much yet.", midi_name(s.target), me.depth)
		else do s.msg = fmt.aprintf("%s: firm, but rougher than before. Stay here, a little less push.", midi_name(s.target))
	case .Below, .Onset:
		if me.early < me.depth - 5 do s.msg = fmt.aprintf("%s arrived light (closure %.0f) and firmed up to %.0f after about a third of a second.", midi_name(s.target), me.early, me.depth)
		else do s.msg = fmt.aprintf("%s was the same from its first moment (closure %.0f, then %.0f).", midi_name(s.target), me.early, me.depth)
	case .Lips, .Light:
		s.msg = fmt.aprintf("%s: closure %.0f, cleanness %.0f. %s", midi_name(s.target), me.depth, me.clear, studio_reading(s, me^))
	}
}

// ---- the other singer ----

studio_ref :: proc(s: ^Studio, e: Entry) {
	studio_stop(s)
	if s.ref != nil do song.destroy(s.ref)
	s.ref = song.load(e.dir)
	s.ref_title = e.title
	s.ref_done = false
	s.ref_pick = -1
	clear(&s.ref_notes)
}

// studio_ref_poll: once the song is read, find its held notes, then go back to the sound of each for what the
// song's own analysis doesn't carry (the band, cleanness, the rattle), at up to six places along the note.
studio_ref_poll :: proc(s: ^Studio) {
	if s.ref == nil || s.ref_done || !intrinsics.atomic_load(&s.ref.ready) do return
	s.ref_done = true
	if s.ref.failed do return
	fr := s.ref.frames
	h := make([]S_Hop, len(fr))
	defer delete(h)
	for f, i in fr {
		h[i] = {voiced = f.voiced, level = f.level}
		if f.voiced {
			h[i].midi = f32(hz_midi(f64(f.f0)))
			for j in 0 ..< S_HARM do h[i].harm[j] = f.harm[j]
		}
	}
	s_notes(h, &s.ref_notes, 30, 10) // a record has grit and consonants a held practice note doesn't
	x: [dsp.FFT_N]f32
	v := s.ref.vocal
	col: [3][dynamic]f32
	for &c in col do c = make([dynamic]f32, context.temp_allocator)
	for &n in s.ref_notes {
		for &c in col do clear(&c)
		step := max((n.b - n.a - 10) / 6, 1)
		for i := n.a + 10; i < n.b; i += step {
			if !fr[i].voiced do continue
			start := i * dsp.HOP + song.LAG - dsp.FFT_N
			for &sample, j in x {
				p := start + j
				sample = (f32(v[p][0]) + f32(v[p][1])) / 65536 if p >= 0 && p < len(v) else 0
			}
			dsp.spectrum(s.re, x[:])
			db := s.re.db[:]
			f0 := fr[i].f0
			append(&col[0], band_share(db, 1400, 2100))
			append(&col[1], dsp.quality(&s.q, x[:], f0).clear)
			append(&col[2], max(dsp.db_at(db, 0.5 * f0), dsp.db_at(db, 1.5 * f0), dsp.db_at(db, 2.5 * f0)) - max(dsp.db_at(db, f0), dsp.db_at(db, 2 * f0)))
		}
		n.band, n.clear, n.sub = s_med(&col[0]), s_med(&col[1]), s_med(&col[2])
	}
	studio_match(s)
}

// studio_match: their note to put beside mine: the same pitch, sung the nearest way, and long.
studio_match :: proc(s: ^Studio) {
	s.ref_pick = -1
	if s.sel < 0 || s.note < 0 || len(s.ref_notes) == 0 do return
	me := s.takes[s.sel].notes[s.note]
	best: f32 = -1e9
	for n, i in s.ref_notes {
		if n.midi != me.midi do continue
		score := min(n.secs, 1.5) - abs(n.depth - me.depth) / 8
		if score > best do best, s.ref_pick = score, i
	}
}

ref_clip :: proc(s: ^Studio, n: S_Note) -> []f32 {
	v := s.ref.vocal
	a, b := clamp(n.a * dsp.HOP, 0, len(v)), clamp(n.b * dsp.HOP, 0, len(v))
	x := make([]f32, b - a)
	for i in 0 ..< b - a do x[i] = (f32(v[a + i][0]) + f32(v[a + i][1])) / 65536
	return x
}

// reshape: my own note with each harmonic raised or lowered to their balance. It is my recording run through a
// filter that follows my harmonics, not a synthetic voice, so everything else about it stays mine.
reshape :: proc(x: []f32, f0: f32, gain_db: [S_HARM]f32) -> []f32 {
	N :: 2048
	H :: N / 4
	@(static) tw: [N / 2]complex64
	@(static) win: [N]f32
	@(static) ready: bool
	if !ready {
		ready = true
		for i in 0 ..< N / 2 {
			t := -2 * math.PI * f64(i) / N
			tw[i] = complex(f32(math.cos(t)), f32(math.sin(t)))
		}
		for i in 0 ..< N do win[i] = f32(math.sin(math.PI * (f64(i) + 0.5) / N)) // root of a Hann window, twice
	}
	gain: [N / 2 + 1]f32
	for &gv, b in gain {
		p := f32(b) * dsp.SR / N / f0 // which harmonic this bin is at
		db: f32
		switch {
		case p <= 1: db = gain_db[0]
		case p >= S_HARM: db = gain_db[S_HARM - 1]
		case:
			k := int(p) - 1
			db = gain_db[k] + (gain_db[k + 1] - gain_db[k]) * (p - f32(k + 1))
		}
		gv = math.pow(10, db / 20)
	}
	out := make([]f32, len(x))
	work: [N]complex64
	for at := -N + H; at < len(x); at += H {
		for i in 0 ..< N {
			p := at + i
			work[i] = complex(p >= 0 && p < len(x) ? x[p] * win[i] : 0, 0)
		}
		dsp.fft(work[:], tw[:])
		for b in 0 ..= N / 2 {
			work[b] *= complex(gain[b], 0)
			if b > 0 && b < N / 2 do work[N - b] *= complex(gain[b], 0)
		}
		for &c in work do c = conj(c)
		dsp.fft(work[:], tw[:])
		for i in 0 ..< N {
			p := at + i
			if p >= 0 && p < len(x) do out[p] += real(work[i]) / N * win[i] / 2 // four overlapping windows sum to 2
		}
	}
	return out
}

// studio_play: my note, theirs, mine reshaped to their balance, or one after the other at the same loudness,
// round and round.
studio_play :: proc(s: ^Studio, what: type_of(s.playing)) {
	was := s.playing
	studio_stop(s)
	if was == what || s.sel < 0 || s.note < 0 do return
	level :: proc(x: []f32, out: ^[dynamic]f32) {
		sum: f32
		for v in x do sum += v * v
		gain := 0.1 / max(math.sqrt(sum / f32(max(len(x), 1))), 1e-5)
		fade := min(len(x) / 2, 1200)
		for v, i in x {
			g: f32 = 1
			if i < fade do g = f32(i) / f32(fade)
			if i >= len(x) - fade do g = f32(len(x) - 1 - i) / f32(fade)
			append(out, clamp(v * gain * g, -1, 1))
		}
	}
	quiet :: proc(out: ^[dynamic]f32, secs: f32) {
		for _ in 0 ..< int(secs * dsp.SR) do append(out, 0)
	}
	out := make([dynamic]f32)
	me := s.takes[s.sel].notes[s.note]
	all := studio_audio(s, s.sel)
	mine: []f32
	if all != nil do mine = all[clamp(me.a * dsp.HOP, 0, len(all)):clamp(me.b * dsp.HOP, 0, len(all))]
	theirs, shaped: []f32
	have := s.ref_pick >= 0 && s.ref_done && !s.ref.failed
	if have do theirs = ref_clip(s, s.ref_notes[s.ref_pick])
	if have && mine != nil && (what == .Shaped || what == .Three) {
		g: [S_HARM]f32
		them := s.ref_notes[s.ref_pick]
		for i in 0 ..< S_HARM do g[i] = clamp(them.harm[i] - me.harm[i], -18, 18)
		shaped = reshape(mine, f32(midi_hz(f64(me.midi))), g)
	}
	defer delete(theirs)
	defer delete(shaped)
	loop := what == .Both || what == .Three
	if (what == .Theirs || loop) && theirs != nil {
		level(theirs, &out)
		if loop do quiet(&out, 0.5)
	}
	if (what == .Mine || loop) && mine != nil {
		level(mine, &out)
		if loop do quiet(&out, what == .Three ? 0.5 : 0.8)
	}
	if (what == .Shaped || what == .Three) && shaped != nil {
		level(shaped, &out)
		if loop do quiet(&out, 0.8)
	}
	if len(out) == 0 {
		delete(out)
		return
	}
	studio_start(s, out, what, loop)
}

// ---- drawing ----

depth_word :: proc(d: f32) -> string {
	switch {
	case d > 15: return "A deep belt: the second harmonic far over the first"
	case d > 8: return "Belted: the second harmonic leads"
	case d > 3: return "Firm: the second harmonic just leads"
	case d > -3: return "Even: the first two harmonics level"
	}
	return "Light: the first harmonic leads"
}

// rough_word: what kind of roughness a note has, if any.
rough_word :: proc(n: S_Note) -> string {
	switch {
	case n.sub > -14: return "A rattle: a tone sits between the harmonics, every other cycle different"
	case n.rough > 0.25 && n.clear < 18: return "Rasp: noise over the note, with the pitch still under it"
	case n.rough > 0.25: return "Breaks up: the pitch drops out for part of it"
	case n.clear < 14: return "Airy or noisy, but steady"
	}
	return ""
}

studio_draw :: proc(s: ^Studio, dt: f32) {
	studio_ref_poll(s)
	if !intrinsics.atomic_load(&s.play.on) do s.playing = .None
	if s.tone_left > 0 {
		s.tone_left -= dt
		if s.tone_left <= 0 do notes_tone(0, false)
	}
	fill({0, 52, g.w, g.h - 52}, STAGE)
	LEFT :: 232
	RIGHT :: 348
	top: f32 = 52
	left := Rect{0, top, LEFT, g.h - top}
	right := Rect{g.w - RIGHT, top, RIGHT, g.h - top}
	mid := Rect{LEFT, top, g.w - LEFT - RIGHT, g.h - top}
	fill(left, WING)
	fill(right, WING)
	fill({left.w, top, 1, left.h}, RULE)
	fill({right.x, top, 1, right.h}, RULE)

	// ---- the bar across the top: the mic, and keeping ----
	x: f32 = NAV_END + 10
	live := app.audio.running
	text("Listening", x, 26, 13, live ? PAPER : MUTE)
	m := Rect{x + 70, 22, 90, 8}
	fill(m, RULE)
	if live && len(s.roll) > 0 do fill({m.x, m.y, m.w * clamp((s.roll[len(s.roll) - 1].level + 70) / 60, 0, 1), m.h}, BRASS)
	x += 172
	if !live {
		at(x, 10, 92, 32)
		if button("Start mic") do toggle_mic()
		x += 98
	}
	at(x, 10, 184, 32)
	if button(fmt.tprintf("Keep the last %d s (space)", s.keep)) do studio_keep(s)
	x += 188
	for secs in S_KEEPS {
		at(x, 10, 40, 32)
		if button(fmt.tprintf("%d s", secs), s.keep == secs) do s.keep = secs
		x += 42
	}
	x += 8
	at(x, 10, 150, 32)
	if button("Keep each phrase", s.auto) do s.auto = !s.auto
	x += 154
	at(x, 10, 130, 32)
	if button("Say it in sound", s.sound) do s.sound = !s.sound

	// ---- left: today's takes, and the drills under them ----
	text("Takes", left.x + 18, left.y + 26, 20, PAPER, .Left, .Serif_Bold)
	DRILLS :: 5 * 30 + 44
	y := left.y + 52
	if len(s.takes) == 0 {
		y = wrapped("Sing without looking here. When something is worth a second look, press space and the last few seconds become a take.", left.x + 18, y + 4, left.w - 36, 13, MUTE)
	}
	for i := len(s.takes) - 1; i >= 0; i -= 1 {
		if y + 50 > left.y + left.h - DRILLS do break
		k := s.takes[i]
		row := Rect{left.x, y, left.w, 48}
		on := i == s.sel
		if on do fill(row, {BRASS.r, BRASS.g, BRASS.b, .12})
		if on do fill({row.x, row.y, 3, row.h}, BRASS)
		lo, hi := 200, 0
		for n in k.notes do lo, hi = min(lo, n.midi), max(hi, n.midi)
		text(k.clock, row.x + 18, row.y + 16, 15, on ? PAPER : MUTE, .Left, .Serif)
		span := lo == hi ? midi_name(lo) : fmt.tprintf("%s to %s", midi_name(lo), midi_name(hi))
		text(span, row.x + 70, row.y + 16, 14, PAPER)
		text(fmt.tprintf("%d held note%s, %.0f s", len(k.notes), len(k.notes) == 1 ? "" : "s", k.secs), row.x + 70, row.y + 34, 12, MUTE)
		if mouse_pressed() && inside(row, mouse_at()) && !on {
			studio_select(s, i)
			s.view = .Take
		}
		y += 50
	}
	{
		dy := left.y + left.h - DRILLS
		fill({left.x, dy, left.w, 1}, RULE)
		text("Drills", left.x + 18, dy + 22, 16, PAPER, .Left, .Serif_Bold)
		dy += 38
		mu.push_id(&ui, "drills")
		for d in Drill_Kind {
			if d == .None do continue
			at(left.x + 14, dy, left.w - 28, 26)
			if button(DRILL_NAMES[d], s.drill == d) {
				s.drill = s.drill == d ? .None : d
				if s.drill != .None do s.auto, s.sound = true, true
				s.msg = ""
			}
			dy += 30
		}
		mu.pop_id(&ui)
	}

	// ---- right: the other singer ----
	studio_ref_draw(s, right)

	// ---- middle ----
	c := Rect{mid.x + 28, mid.y + 22, mid.w - 56, mid.h - 44}
	if s.msg != "" do wrapped(s.msg, c.x, g.h - 26, c.w, 13, BRASS)
	{
		// three ways to look, top right of the middle
		vx := c.x + c.w - 318
		mu.push_id(&ui, "views")
		@(static, rodata) names := [3]string{"This take", "Note by note", "Over time"}
		for name, i in names {
			at(vx, c.y - 4, 102, 28)
			if button(name, int(s.view) == i) do s.view = type_of(s.view)(i)
			vx += 106
		}
		mu.pop_id(&ui)
	}
	if s.drill != .None {
		// the drill in hand: what to do, and the note it is on
		d := Rect{c.x, c.y + 34, c.w, 74}
		fill(d, {BRASS.r, BRASS.g, BRASS.b, .07})
		fill({d.x, d.y, 3, d.h}, BRASS)
		text(DRILL_NAMES[s.drill], d.x + 16, d.y + 18, 17, PAPER, .Left, .Serif_Bold)
		wrapped(DRILL_HOW[s.drill], d.x + 16, d.y + 40, d.w - 250, 12, MUTE)
		mu.push_id(&ui, "drill")
		bx := d.x + d.w - 226
		at(bx, d.y + 10, 28, 26);if button("<") do s.target = max(s.target - 1, 40)
		text(midi_name(s.target), bx + 60, d.y + 24, 24, BRASS, .Centre, .Serif_Bold)
		at(bx + 92, d.y + 10, 28, 26);if button(">") do s.target = min(s.target + 1, 84)
		at(bx + 128, d.y + 10, 84, 26)
		if button("Hear it") {
			notes_tone(s.target, true)
			s.tone_left = 1.0
		}
		mu.pop_id(&ui)
		c.y += 104
		c.h -= 104
	}
	switch s.view {
	case .Take: studio_take_draw(s, c)
	case .Notes: studio_notes_draw(s, c)
	case .Time: studio_time_draw(s, c)
	}
}

studio_take_draw :: proc(s: ^Studio, c: Rect) {
	if s.sel < 0 {
		text("Nothing kept yet", c.x, c.y + 40, 34, PAPER, .Left, .Serif_Bold)
		wrapped("This page listens the whole time and marks nothing while you sing. Sit back, look away, sing. Press space afterwards and it shows what the notes were made of.", c.x, c.y + 86, min(c.w, 560), 15, MUTE)
		return
	}
	k := s.takes[s.sel]
	text(fmt.tprintf("Take at %s", k.clock), c.x, c.y + 12, 26, PAPER, .Left, .Serif_Bold)

	// the line of the take: time left to right, pitch up, a block for each held note
	rb := Rect{c.x, c.y + 44, c.w, 132}
	fill(rb, {0, 0, 0, .18})
	lo, hi: f32 = 200, 0
	for n in k.notes do lo, hi = min(lo, f32(n.midi)), max(hi, f32(n.midi))
	lo, hi = lo - 4, hi + 4
	py :: proc(r: Rect, lo, hi, m: f32) -> f32 {return r.y + r.h * (1 - (m - lo) / (hi - lo))}
	for mm := int(lo) + 1; mm < int(hi) + 1; mm += 1 {
		if mm % 12 != 0 && mm % 12 != 4 && mm % 12 != 7 && hi - lo > 10 do continue
		yy := py(rb, lo, hi, f32(mm))
		fill({rb.x, yy, rb.w, 1}, {1, 1, 1, .05})
		text(midi_name(mm), rb.x + 6, yy - 8, 10, MUTE)
	}
	for v, i in k.trace {
		if v <= lo || v >= hi do continue
		fill({rb.x + rb.w * f32(i) / f32(len(k.trace)) - 1, py(rb, lo, hi, v) - 1, 2, 2}, {PAPER.r, PAPER.g, PAPER.b, .45})
	}
	hops := max(int(k.secs * 100), 1)
	for n, i in k.notes {
		x0, x1 := rb.x + rb.w * f32(n.a) / f32(hops), rb.x + rb.w * f32(n.b) / f32(hops)
		yy := py(rb, lo, hi, f32(n.midi))
		blk := Rect{x0, yy - 9, max(x1 - x0, 6), 18}
		on := i == s.note
		fill(blk, on ? BRASS : Color{BRASS.r, BRASS.g, BRASS.b, .35})
		if x1 - x0 > 30 do text(midi_name(n.midi), x0 + 5, yy, 11, on ? STAGE : PAPER)
		hit := Rect{x0, rb.y, max(x1 - x0, 6), rb.h}
		if mouse_pressed() && inside(hit, mouse_at()) && !on {
			studio_stop(s)
			s.note = i
			studio_match(s)
		}
	}
	if s.note < 0 do return
	me := k.notes[s.note]

	// the note in view: its name, what it is made of, and how it reads
	ny := rb.y + rb.h + 30
	text(midi_name(me.midi), c.x, ny + 26, 72, BRASS, .Left, .Serif_Bold)
	nx := c.x + text_width(midi_name(me.midi), 72, .Serif_Bold) + 22
	text(fmt.tprintf("held %.1f s", me.secs), nx, ny + 4, 15, PAPER)
	text(depth_word(me.depth), nx, ny + 25, 15, PAPER)
	rw := rough_word(me)
	if rw != "" do text(rw, nx, ny + 46, 13, GHOST)
	wrapped(studio_reading(s, me), nx, ny + (rw != "" ? 66 : 48), c.x + c.w - nx, 13, MUTE)

	them: ^S_Note
	if s.ref_pick >= 0 && s.ref_pick < len(s.ref_notes) do them = &s.ref_notes[s.ref_pick]

	// the stack: eight harmonics, mine solid, theirs as a pale outline behind
	st := Rect{c.x, ny + 104, min(c.w * 0.42, 360), c.y + c.h - (ny + 104) - 34}
	if st.h > 110 {
		text("Harmonics 1 to 8, strongest at the top", st.x, st.y - 12, 12, MUTE)
		RANGE :: 40
		bw := st.w / S_HARM
		for db := 0; db <= RANGE; db += 10 {
			yy := st.y + st.h * f32(db) / RANGE
			fill({st.x, yy, st.w, 1}, {1, 1, 1, .06})
			text(fmt.tprintf("%d", -db), st.x + st.w + 6, yy, 10, MUTE)
		}
		for i in 0 ..< S_HARM {
			bx := st.x + bw * f32(i)
			if them != nil {
				h := st.h * (1 - clamp(-them.harm[i] / RANGE, 0, 1))
				border({bx + 4, st.y + st.h - h, bw - 8, max(h, 2)}, GHOST)
				fill({bx + 4, st.y + st.h - h, bw - 8, max(h, 2)}, {GHOST.r, GHOST.g, GHOST.b, .10})
			}
			h := st.h * (1 - clamp(-me.harm[i] / RANGE, 0, 1))
			fill({bx + bw * 0.3, st.y + st.h - h, bw * 0.4, max(h, 2)}, BRASS)
			text(fmt.tprintf("%d", i + 1), bx + bw / 2, st.y + st.h + 12, 12, MUTE, .Centre, .Serif)
		}
	}

	// the readings, mine and theirs
	rx := st.x + st.w + 56
	ry := ny + 100
	row :: proc(x, y: f32, name, what: string, mine: f32, them: ^f32, digits := "%.0f") {
		text(name, x, y, 14, PAPER)
		text(what, x, y + 17, 11, MUTE)
		text(fmt.tprintf(digits, mine), x + 290, y + 6, 26, BRASS, .Right, .Serif_Bold)
		if them != nil do text(fmt.tprintf(digits, them^), x + 370, y + 6, 26, GHOST, .Right, .Serif)
	}
	if rx + 370 < c.x + c.w + 20 {
		text("you", rx + 290, ry - 14, 12, BRASS, .Right)
		if them != nil do text("them", rx + 370, ry - 14, 12, GHOST, .Right)
		STEP :: 50
		rough_me := me.rough * 100
		rough_them: f32
		if them != nil do rough_them = them.rough * 100
		row(rx, ry + 12, "Closure", "2nd harmonic over the 1st, dB", me.depth, them != nil ? &them.depth : nil)
		row(rx, ry + 12 + STEP, "Arrival", "the same, in the first 0.3 s", me.early, them != nil ? &them.early : nil)
		row(rx, ry + 12 + 2 * STEP, "Fullness", "harmonics 3 to 5, dB under the top", me.full, them != nil ? &them.full : nil)
		row(rx, ry + 12 + 3 * STEP, "Forward band", "share at 1.4 to 2.1 kHz, dB", me.band, them != nil ? &them.band : nil)
		row(rx, ry + 12 + 4 * STEP, "Cleanness", "harmonics over the noise, dB", me.clear, them != nil ? &them.clear : nil)
		row(rx, ry + 12 + 5 * STEP, "Rough", "percent of the note with no clean pitch", rough_me, them != nil ? &rough_them : nil)
		row(rx, ry + 12 + 6 * STEP, "Loudness", "dBFS at this mic position", me.level, nil)
	}
}

// pitch_stats: every note on one pitch in a set of takes: how many seconds, how much of it belted, and the middle
// closure, fullness and cleanness.
Pitch_Stat :: struct {
	secs, belted: f32,
	depth, full, clear: f32,
	n:    int,
}

pitch_stats :: proc(notes: []S_Note) -> (out: [128]Pitch_Stat) {
	col: [3][dynamic]f32
	for &c in col do c = make([dynamic]f32, context.temp_allocator)
	for m in 36 ..< 96 {
		for &c in col do clear(&c)
		st := &out[m]
		for n in notes do if n.midi == m {
			st.n += 1
			st.secs += n.secs
			if n.depth > 3 do st.belted += n.secs
			append(&col[0], n.depth);append(&col[1], n.full);append(&col[2], n.clear)
		}
		if st.n > 0 do st.depth, st.full, st.clear = s_med(&col[0]), s_med(&col[1]), s_med(&col[2])
	}
	return
}

all_my_notes :: proc(s: ^Studio) -> []S_Note {
	out := make([dynamic]S_Note, context.temp_allocator)
	for k in s.history do for n in k.notes do append(&out, n)
	for k in s.takes do for n in k.notes do append(&out, n)
	return out[:]
}

// studio_notes_draw: you and the singer, pitch by pitch.
studio_notes_draw :: proc(s: ^Studio, c: Rect) {
	text("Note by note", c.x, c.y + 12, 26, PAPER, .Left, .Serif_Bold)
	me := pitch_stats(all_my_notes(s))
	them: [128]Pitch_Stat
	have := s.ref != nil && s.ref_done && !s.ref.failed
	if have do them = pitch_stats(s.ref_notes[:])
	y := wrapped(have ? "Every held note you have kept, against every held note in the song. Closure is the middle value on each pitch; \"belted\" is the share of the time the second harmonic led." : "Every held note you have kept. Choose a singer on the right to set theirs beside it.", c.x, c.y + 44, min(c.w, 640), 13, MUTE) + 16
	x0 := c.x + 64
	bw := c.w - 64 - 250
	text("closure", c.x, y, 11, MUTE)
	for d := 0; d <= 30; d += 10 do text(fmt.tprintf("%d dB", d), x0 + bw * f32(d) / 30, y, 11, MUTE, .Centre)
	text("you", x0 + bw + 70, y, 11, BRASS, .Right)
	if have do text("them", x0 + bw + 190, y, 11, GHOST, .Right)
	y += 16
	rows := 0
	for m := 84; m >= 48; m -= 1 {
		if me[m].n == 0 && them[m].n == 0 do continue
		if y + 30 > c.y + c.h do break
		rows += 1
		text(midi_name(m), c.x, y + 13, 18, PAPER, .Left, .Serif_Bold)
		for d := 0; d <= 30; d += 10 do fill({x0 + bw * f32(d) / 30, y, 1, 26}, {1, 1, 1, .05})
		if them[m].n > 0 {
			w := bw * clamp(them[m].depth / 30, 0, 1)
			border({x0, y + 2, max(w, 2), 22}, GHOST)
			fill({x0, y + 2, max(w, 2), 22}, {GHOST.r, GHOST.g, GHOST.b, .10})
			text(fmt.tprintf("%.0f, %.0f%% belted, %.0f s", them[m].depth, them[m].belted / max(them[m].secs, 0.01) * 100, them[m].secs), x0 + bw + 190, y + 13, 11, GHOST, .Right)
		}
		if me[m].n > 0 {
			w := bw * clamp(me[m].depth / 30, 0, 1)
			fill({x0, y + 8, max(w, 2), 10}, BRASS)
			text(fmt.tprintf("%.0f, %d note%s", me[m].depth, me[m].n, me[m].n == 1 ? "" : "s"), x0 + bw + 70, y + 13, 11, BRASS, .Right)
		}
		y += 30
	}
	if rows == 0 do text("Nothing kept yet.", c.x, y + 20, 15, MUTE)
}

// studio_time_draw: one pitch followed over the days (the best, the middle, and how far apart the attempts were),
// and today take by take, where tiring shows as a falling line.
studio_time_draw :: proc(s: ^Studio, c: Rect) {
	text("Over time", c.x, c.y + 12, 26, PAPER, .Left, .Serif_Bold)
	all := all_my_notes(s)
	st := pitch_stats(all)
	// the pitches there is something to show for, most sung first
	order := make([dynamic]int, context.temp_allocator)
	for m in 36 ..< 96 do if st[m].n > 0 do append(&order, m)
	if len(order) == 0 {
		wrapped("Nothing kept yet. Once there are takes, this follows one note over the days: your best, your usual, and how far apart the attempts are.", c.x, c.y + 50, min(c.w, 560), 14, MUTE)
		return
	}
	@(static) counts: [128]int
	for m in 0 ..< 128 do counts[m] = st[m].n
	slice.sort_by(order[:], proc(a, b: int) -> bool {return counts[a] > counts[b]})
	if s.pitch == 0 || st[s.pitch].n == 0 do s.pitch = order[0]
	x := c.x
	mu.push_id(&ui, "pitches")
	for m, i in order {
		if i >= 12 do break
		at(x, c.y + 36, 52, 26)
		if button(midi_name(m), s.pitch == m) do s.pitch = m
		x += 56
	}
	mu.pop_id(&ui)

	// by day
	Day :: struct {
		date: string,
		v:    [dynamic]f32,
	}
	days := make([dynamic]Day, context.temp_allocator)
	add :: proc(days: ^[dynamic]Day, list: []S_Take, pitch: int) {
		for k in list do for n in k.notes do if n.midi == pitch {
			if len(days) == 0 || days[len(days) - 1].date != k.date do append(days, Day{k.date, make([dynamic]f32, context.temp_allocator)})
			append(&days[len(days) - 1].v, n.depth)
		}
	}
	add(&days, s.history[:], s.pitch)
	add(&days, s.takes[:], s.pitch)
	ch := Rect{c.x + 30, c.y + 96, c.w - 30, (c.h - 96) * 0.46}
	text(fmt.tprintf("%s by day: closure, the best (top of the line), the usual (dot) and the least (bottom)", midi_name(s.pitch)), c.x, ch.y - 14, 12, MUTE)
	fill(ch, {0, 0, 0, .18})
	LO :: -10
	HI :: 30
	yv :: proc(r: Rect, v: f32) -> f32 {return r.y + r.h * (1 - (clamp(v, LO, HI) - LO) / (HI - LO))}
	for d := LO; d <= HI; d += 10 {
		fill({ch.x, yv(ch, f32(d)), ch.w, 1}, {1, 1, 1, d == 0 ? .14 : .05})
		text(fmt.tprintf("%d", d), ch.x - 8, yv(ch, f32(d)), 10, MUTE, .Right)
	}
	first := max(len(days) - 21, 0)
	slot := ch.w / f32(max(len(days) - first, 7))
	for d, i in days[first:] {
		slice.sort(d.v[:])
		cx := ch.x + slot * (f32(i) + 0.5)
		fill({cx - 1, yv(ch, d.v[len(d.v) - 1]), 2, max(yv(ch, d.v[0]) - yv(ch, d.v[len(d.v) - 1]), 2)}, {BRASS.r, BRASS.g, BRASS.b, .5})
		disc({cx, yv(ch, d.v[len(d.v) / 2])}, 4, BRASS)
		text(len(d.date) >= 10 ? d.date[5:] : d.date, cx, ch.y + ch.h + 12, 10, MUTE, .Centre)
		text(fmt.tprintf("%d", len(d.v)), cx, ch.y + 10, 10, MUTE, .Centre)
	}

	// today, take by take
	t2 := Rect{ch.x, ch.y + ch.h + 64, ch.w, c.y + c.h - (ch.y + ch.h + 64) - 20}
	if t2.h < 60 do return
	text(fmt.tprintf("%s today, in the order sung: a falling line is the voice tiring", midi_name(s.pitch)), c.x, t2.y - 14, 12, MUTE)
	fill(t2, {0, 0, 0, .18})
	for d := LO; d <= HI; d += 10 {
		fill({t2.x, yv(t2, f32(d)), t2.w, 1}, {1, 1, 1, d == 0 ? .14 : .05})
		text(fmt.tprintf("%d", d), t2.x - 8, yv(t2, f32(d)), 10, MUTE, .Right)
	}
	pts := make([dynamic]Vec, context.temp_allocator)
	clocks := make([dynamic]string, context.temp_allocator)
	for k in s.takes do for n in k.notes do if n.midi == s.pitch {
		append(&pts, Vec{0, n.depth})
		append(&clocks, k.clock)
	}
	if len(pts) == 0 {
		text("Not sung today.", t2.x + 12, t2.y + 20, 13, MUTE)
		return
	}
	prev: Vec
	for &p, i in pts {
		p = {t2.x + t2.w * (f32(i) + 0.5) / f32(max(len(pts), 8)), yv(t2, p.y)}
		if i > 0 do line(prev, p, 1.5, {BRASS.r, BRASS.g, BRASS.b, .6})
		disc(p, 3.5, BRASS)
		if i == 0 || i == len(pts) - 1 do text(clocks[i], p.x, t2.y + t2.h + 12, 10, MUTE, .Centre)
		prev = p
	}
}

studio_ref_draw :: proc(s: ^Studio, r: Rect) {
	mu.push_id(&ui, "ref")
	defer mu.pop_id(&ui)
	x, y := r.x + 20, r.y + 26
	text("Beside you", x, y, 20, PAPER, .Left, .Serif_Bold)
	y += 30
	if s.ref == nil && !s.choosing {
		y = wrapped("Put a singer next to your note: their harmonics behind yours, and their note played before yours at the same loudness.", x, y, r.w - 40, 13, MUTE)
		y += 10
	}
	if s.ref != nil {
		y = wrapped(s.ref_title, x, y, r.w - 40, 14, GHOST) + 6
		if !s.ref_done do text("Reading the song…", x, y + 8, 13, MUTE)
		else if s.ref.failed do text("That song couldn't be read.", x, y + 8, 13, MUTE)
		else do text(fmt.tprintf("%d held notes found", len(s.ref_notes)), x, y + 8, 12, MUTE)
		y += 26
	}
	at(x, y, 150, 30)
	if button(s.choosing ? "Close the list" : s.ref == nil ? "Choose a singer" : "Change singer") do s.choosing = !s.choosing
	y += 42
	if s.choosing {
		if len(app.songs.list) == 0 do wrapped("No songs yet. Import one on the Songs page and it appears here.", x, y, r.w - 40, 13, MUTE)
		if inside(r, mouse_at()) do s.scroll = clamp(s.scroll + int(ui.scroll_delta.y / 30), 0, max(len(app.songs.list) - 1, 0))
		for i in s.scroll ..< len(app.songs.list) {
			if y + 34 > r.y + r.h do break
			e := app.songs.list[i]
			row := Rect{r.x + 1, y, r.w - 1, 32}
			if inside(row, mouse_at()) {
				fill(row, {GHOST.r, GHOST.g, GHOST.b, .10})
				if mouse_pressed() {
					studio_ref(s, e)
					s.choosing = false
				}
			}
			title := e.title
			for len(title) > 8 && text_width(title, 13) > r.w - 44 do title = title[:len(title) - 4]
			text(title, x, y + 16, 13, PAPER)
			y += 32
		}
		return
	}
	if s.ref == nil || !s.ref_done || s.ref.failed || s.sel < 0 || s.note < 0 || s.view != .Take do return
	me := s.takes[s.sel].notes[s.note]

	// play
	fill({r.x + 1, y - 8, r.w - 1, 1}, RULE)
	y += 6
	half := (r.w - 48) / 2
	if s.ref_pick >= 0 {
		at(x, y, r.w - 40, 34)
		if button(s.playing == .Both ? "Stop" : "Them, then you, round and round", s.playing == .Both) do studio_play(s, .Both)
		y += 38
		at(x, y, r.w - 40, 34)
		if button(s.playing == .Three ? "Stop " : "…then you with their balance", s.playing == .Three) do studio_play(s, .Three)
		y += 40
		at(x, y, half, 28)
		if button("Them alone", s.playing == .Theirs) do studio_play(s, .Theirs)
		at(x + half + 8, y, half, 28)
		if button("You alone", s.playing == .Mine) do studio_play(s, .Mine)
		y += 32
		at(x, y, r.w - 40, 28)
		if button("You with their balance, alone", s.playing == .Shaped) do studio_play(s, .Shaped)
		y += 34
		y = wrapped("\"With their balance\" is your own recording with each harmonic raised or lowered to match theirs. It shows what the harmonics alone would change.", x, y + 6, r.w - 40, 11, MUTE) + 6
	} else {
		at(x, y, 140, 30)
		if button("Play your note", s.playing == .Mine) do studio_play(s, .Mine)
		y += 40
		y = wrapped(fmt.tprintf("No held %s in this song. Pick another note of yours, or another singer.", midi_name(me.midi)), x, y + 4, r.w - 40, 13, MUTE) + 8
	}

	// their notes on this pitch: pick which one sits beside mine
	text(fmt.tprintf("Their %s, longest first", midi_name(me.midi)), x, y + 6, 12, MUTE)
	y += 24
	idx := make([dynamic]int, context.temp_allocator)
	for n, i in s.ref_notes do if n.midi == me.midi do append(&idx, i)
	slice.sort_by(idx[:], proc(a, b: int) -> bool {return studio.ref_notes[a].secs > studio.ref_notes[b].secs})
	for i in idx {
		if y + 40 > r.y + r.h do break
		n := s.ref_notes[i]
		row := Rect{r.x + 1, y, r.w - 1, 38}
		on := i == s.ref_pick
		if on do fill(row, {GHOST.r, GHOST.g, GHOST.b, .13})
		if on do fill({row.x, row.y, 3, row.h}, GHOST)
		at_s := n.a / 100
		text(fmt.tprintf("%d:%02d", at_s / 60, at_s % 60), x, y + 12, 15, on ? PAPER : MUTE, .Left, .Serif)
		text(fmt.tprintf("%.1f s", n.secs), x + 58, y + 12, 13, PAPER)
		text(fmt.tprintf("closure %.0f, fullness %.0f, cleanness %.0f", n.depth, n.full, n.clear), x + 58, y + 28, 11, MUTE)
		if mouse_pressed() && inside(row, mouse_at()) && !on {
			studio_stop(s)
			s.ref_pick = i
		}
		y += 40
	}
}
