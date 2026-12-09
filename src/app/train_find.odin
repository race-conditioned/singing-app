package app

// Train, find: the plain qualities of the sound as eight bars, live, while a note is held. For finding by feel a shape of the
// mouth that words don't reach: hold the note, move one thing slowly, and watch which bar moves. The green band on
// each bar is where the chosen singer's open vowels usually sit on the same note, or one vowel of theirs if one is
// chosen (see singers.odin). The chart beside them draws all six over the last ten seconds, each in its own colour.

import "../dsp"
import "../measure"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import mu "vendor:microui"

FIND_TRACE :: 1000 // 10 s
FIND_KEEPS := [?]int{5, 10, 20, 40, 60} // seconds kept: a note, a phrase, a long phrase, a whole passage
FIND_UP_LO, FIND_UP_HI :: 2100, 4000
BEST :: Color{.31, .784, 1, 1}
// one colour a bar, for its line in the chart
@(rodata) FIND_COLS := [measure.Bar]Color {
	.Weight       = {1, .6, .2, 1},
	.Depth        = {.8, .62, .45, 1},
	.Ring         = {.95, .85, .3, 1},
	.Brightness   = {.31, .784, 1, 1},
	.Upper_Middle = {.72, .55, 1, 1},
	.Edge         = {1, .45, .5, 1},
	.Air          = {.75, .8, .95, 1},
	.Clean        = {.5, .85, .5, 1},
}

Find :: struct {
	lo, hi:  f32, // the band, Hz
	now:     f32, // its share of the sound, dB, smoothed
	best:    f32, // the highest in the last few seconds
	best_age: f32,
	have:    bool,
	run:     int, // frames of voice in a row: the first third of a second is the onset, not the note
	q:       measure.Reading, // the six bars now, smoothed
	traces:  [measure.Bar][FIND_TRACE]f32, // newest last; 999 = no voice then
	show:    measure.Bar, // the one the trace follows
	tone:    ^dsp.Quality,
	singers: [dynamic]measure.Singer,
	who:     int,
	vowel:   measure.Vowel, // the vowel being sung, for the reference: .Open is every open vowel together
	clip:    string, // the chosen singer's clip near this note ("" if none), and what it was looked up for
	clip_who, clip_midi: int,
	clip_vowel: measure.Vowel,
	level:   [FIND_TRACE]f32,
	audio:   [dynamic]f32, // the last few seconds, to keep when it's found
	secs:    int, // how many of them to keep (0: not chosen yet, 10)
	kept:    int,
	ref_harm: [dsp.HARMONICS]f32,
	kept_files: [dynamic]string, // this session's and earlier kept takes, newest first
	scanned: bool,
	play:    [dynamic]f32,
	playing_file: string,
	fx:      os.Process, // the studio chain at work on a kept take (tools/analysis/studio.py)
	fx_busy: bool,
	fx_name: string, // the take it is working on, as "NAME+effects"
	fx_raw:  string, // and its path
	free:    bool, // singing freely: no one note and no one singer; the bars are judged against singers in general on whatever pitch is sung
	general: measure.Singer,
	sung:    int, // the pitch last sung, MIDI
	quiet:   int, // frames since the voice stopped: the bars stay up over a breath or a consonant
	look:    [dynamic]f32, // what the bars read while something plays: the take as sung, also under the effects
}

// find_playback: while a take or a singer's clip plays on the Find page, the hop from the microphone is swapped for
// the same moment of what is playing, so the bars, the chart and the harmonics move as they did when it was sung.
// Under the effects it is still the take as sung that is read: the chain's EQ and reverb are not the voice.
find_playback :: proc(hop: []f32) -> bool {
	t := train
	if t == nil || app.screen != .Train || t.page != .Find || !intrinsics.atomic_load(&t.playing) do return false
	f := &t.find
	if len(f.look) == 0 || raw_data(t.play_buf) != raw_data(f.play) do return false
	pos := int(intrinsics.atomic_load(&t.play_pos))
	for &v, i in hop {
		p := pos - len(hop) + i
		v = p >= 0 && p < len(f.look) ? f.look[p] : 0
	}
	return true
}

@(private = "file")
find_read :: proc(path: string, into: ^[dynamic]f32) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil || len(data) <= 44 do return false
	defer delete(data)
	clear(into)
	pcm := slice.reinterpret([]i16, data[44:])
	if data[22] == 2 { 	// stereo (the studio chain's): the two sides together, as this plays one channel
		for i := 0; i + 1 < len(pcm); i += 2 do append(into, (f32(pcm[i]) + f32(pcm[i + 1])) / 65536)
	} else do for s in pcm do append(into, f32(s) / 32768)
	return true
}

FIND_STUDIO :: #directory + "../../tools/analysis/studio.py"
find_fx_path :: proc() -> string {return fmt.tprintf("%s/singing_tool_effects.wav", os.get_env("XDG_RUNTIME_DIR", context.temp_allocator) != "" ? os.get_env("XDG_RUNTIME_DIR", context.temp_allocator) : "/tmp")}

// find_fx: a kept take through the studio chain (not the reshaped harmonics: the take as sung, with the noise taken
// down, EQ, compression, doubling and reverb). The chain takes a second or two, so it runs beside the app and the
// result is played when it is done. It is written outside the recordings.
find_fx :: proc(t: ^Train, path, name: string) {
	f := &t.find
	if f.fx_busy do return
	train_stop_play()
	p, err := os.process_start({command = {"python3", FIND_STUDIO, path, find_fx_path()}})
	if err != nil {
		t.msg = "Couldn't start the studio chain (it needs python3 with numpy)."
		return
	}
	delete(f.fx_name)
	delete(f.fx_raw)
	f.fx, f.fx_busy, f.fx_name, f.fx_raw = p, true, fmt.aprintf("%s+effects", name), strings.clone(path)
}

find_fx_poll :: proc(t: ^Train) {
	f := &t.find
	if !f.fx_busy do return
	state, err := os.process_wait(f.fx, 0)
	if err != nil || !state.exited do return // not done yet
	f.fx_busy = false
	if state.exit_code != 0 {
		t.msg = "The studio chain failed on that take."
		return
	}
	find_play(t, find_fx_path(), f.fx_name)
	find_read(f.fx_raw, &f.look)
}

Find_Ref :: struct {
	midi:      int,
	med, high: f32, // the band's share: typical, and at his brightest (90th percentile)
	up_med, up_high: f32, // the upper band's
	harm:      [dsp.HARMONICS]f32,
}

// Ronnie Radke's open vowels ("ah", "uh" shapes) in two piano versions, by note; band 1.4 to 2.1 kHz.
FIND_WHO :: "Radke"
@(rodata) FIND_REFS := [?]Find_Ref {
	{60, -13.6, -6.7, -19.2, -15.7, {-10, -4, 0, -7, -8, -13, -21, -30, -26, -24}},
	{62, -10.6, -3.3, -18.8, -14.3, {-13, 0, -6, -11, -10, -21, -29, -28, -22, -29}},
	{63, -10.6, -3.2, -19.8, -13.1, {-8, 0, -7, -13, -9, -23, -27, -30, -26, -36}},
	{65, -11.2, -4.7, -20.5, -13.9, {-9, 0, -8, -7, -20, -28, -30, -29, -38, -40}},
	{67, -8.9, -1.5, -15.8, -10.8, {-10, 0, -8, -8, -21, -26, -22, -30, -30, -23}},
	{68, -13.2, -5.2, -17.0, -10.6, {-12, 0, -6, -12, -21, -22, -23, -33, -24, -23}},
}

find_ref :: proc(midi: int) -> (r: Find_Ref, ok: bool) {
	best := 99
	for f in FIND_REFS do if abs(f.midi - midi) < best {
		best, r, ok = abs(f.midi - midi), f, true
	}
	return r, ok && best <= 2
}

find_init :: proc(f: ^Find) {
	if f.lo != 0 do return
	f.lo, f.hi = 1400, 2100
	f.show = .Brightness
	for &tr in f.traces do for &v in tr do v = 999
	for &v in f.level do v = -100
	f.best_age = 99
	f.tone = new(dsp.Quality)
	dsp.quality_init(f.tone)
	f.singers = singers_load()
	for s, i in f.singers do if s.vowel == .Open { 	// the first singer, unless the usual one is there
		f.who = i
		break
	}
	for s, i in f.singers do if s.name == FIND_WHO && s.vowel == .Open do f.who = i
	f.clip_who = -1
	f.general = measure.singers_general(f.singers[:])
	f.sung = 65
}

// find_general: singers in general on the nearest pitch they have, however far: a guide, not one singer's range.
find_general :: proc(f: ^Find, midi: int) -> (n: measure.Singer_Note, at: int, ok: bool) {
	for d in 0 ..< 128 do for sign in ([2]int{1, -1}) {
		m := midi + sign * d
		if m >= 0 && m < 128 && f.general.notes[m].n > 0 do return f.general.notes[m], m, true
	}
	return
}

// The steps of a bar when singing freely, from the general reference: under its "ok", ok, good, great. Weight is not
// better for being more, so its steps are named for what they are.
FIND_STEP_COLS := [4]Color{{.55, .58, .66, 1}, AMBER, GOOD, BEST}
find_step :: proc(v: f32, his: [4]f32) -> int {return v >= his[2] ? 3 : v >= his[1] ? 2 : v >= his[0] ? 1 : 0}
find_step_name :: proc(k: measure.Bar, step: int) -> string {
	@(static, rodata) weight := [4]string{"light", "medium", "heavy", "full"}
	@(static, rodata) depth := [4]string{"open", "even", "round", "deep"}
	@(static, rodata) rest := [4]string{"low", "ok", "good", "great"}
	return k == .Weight ? weight[step] : k == .Depth ? depth[step] : rest[step]
}

find_hear :: proc(t: ^Train, hop: []f32) {
	f := &t.find
	find_init(f)
	if !intrinsics.atomic_load(&t.playing) do append(&f.audio, ..hop) // what is played back is not a new take to keep
	if len(f.audio) > (FIND_KEEPS[len(FIND_KEEPS) - 1] + 1) * dsp.SR do remove_range(&f.audio, 0, dsp.SR)
	for &tr in f.traces do copy(tr[:], tr[1:])
	copy(f.level[:], f.level[1:])
	fr := app.live.a.frame
	f.level[FIND_TRACE - 1] = fr.level
	f.run = fr.voiced ? f.run + 1 : 0
	// No voice, or the breath and click of its start, which are bright whatever the vowel. A held note waits a third
	// of a second; a sung line can't, with a new start on every word, and the bars stay up over the gaps between.
	if f.run < (f.free ? 10 : 35) {
		for &tr in f.traces do tr[FIND_TRACE - 1] = 999
		f.quiet += 1
		if f.quiet > 60 do f.have = false
		f.best_age += 0.01
		return
	}
	f.quiet = 0
	f.sung = int(measure.midi_of(fr.f0) + 0.5)
	r := measure.read_qualities(app.live.a.db[:], fr.f0, dsp.quality(f.tone, app.live.recent[:], fr.f0).clear)
	fresh := f.best_age > 6
	for v, k in r {
		f.q[k] = f.have ? f.q[k] + (v - f.q[k]) * (f.free ? 0.1 : 0.2) : v // a sung line moves faster than a held note: steadier bars
		f.traces[k][FIND_TRACE - 1] = f.q[k]
	}
	f.now = f.q[.Brightness]
	f.have = true
	f.best_age += 0.01
	if fresh || f.now > f.best || f.best_age > 6 do f.best, f.best_age = f.now, 0
}

// find_ok: is this value where the singer's is? Weight and Depth have to be inside the singer's middle half (heavier
// or deeper is a different sound, not a better one). The rest have to reach the singer's usual: the bottom of the
// band is only where their weakest quarter starts, and green from there told the user they were there when they
// were not.
find_ok :: proc(k: measure.Bar, v: f32, his: [4]f32) -> bool {
	if k == .Weight || k == .Depth do return v >= his[0] && v <= his[2]
	return v >= his[1]
}

// find_keep: the last five seconds, saved for study.
find_keep :: proc(t: ^Train) {
	f := &t.find
	if len(f.audio) < dsp.SR do return
	if t.no_save {
		t.msg = "Kept (not saved in a check)."
		return
	}
	_ = os.make_directory(train_dir())
	date, clock := today()
	if f.secs == 0 do f.secs = 10
	from := max(len(f.audio) - f.secs * dsp.SR, 0)
	name := fmt.tprintf("find_%s_%s%s_%s_%d.wav", date, clock[:2], clock[3:], midi_name(t.notes.note), f.kept)
	take_write(fmt.tprintf("%s/%s", train_dir(), name), f.audio[from:])
	f.kept += 1
	inject_at(&f.kept_files, 0, strings.clone(name))
	t.msg = fmt.aprintf("Kept the last %d seconds as %s (best there: %.0f dB).", f.secs, name, f.best)
}

// find_play: a kept take, or the reference singer's clip.
find_play :: proc(t: ^Train, path, name: string) {
	f := &t.find
	train_stop_play()
	if !find_read(path, &f.play) {
		t.msg = "That recording isn't there."
		return
	}
	clear(&f.look)
	append(&f.look, ..f.play[:])
	f.playing_file = name
	train_play(f.play[:], 0)
}

find_scan :: proc(f: ^Find) {
	f.scanned = true
	dir, err := os.open(train_dir())
	if err != nil do return
	defer os.close(dir)
	infos, _ := os.read_dir(dir, -1, context.temp_allocator)
	for i in infos do if strings.has_prefix(i.name, "find_") && strings.has_suffix(i.name, ".wav") do append(&f.kept_files, strings.clone(i.name))
	slice.sort_by(f.kept_files[:], proc(a, b: string) -> bool {return a > b})
}

find_draw :: proc(t: ^Train, body: Rect) {
	f := &t.find
	n := &t.notes
	find_init(f)
	find_fx_poll(t)
	if !f.scanned do find_scan(f)
	fill(body, PANEL);border(body, EDGE)
	mu.push_id(&ui, "find")
	defer mu.pop_id(&ui)
	x, y := body.x + 12, body.y + 10
	if !f.free {
		at(x, y, 30, 34);if button("<") do n.note = max(n.note - 1, 36)
	}
	text(midi_name(f.free ? f.sung : n.note), x + 76, y + 20, 30, f.free ? DIM : INK, .Centre)
	if !f.free {
		at(x + 122, y, 30, 34);if button(">") do n.note = min(n.note + 1, 96)
	}
	x += 166
	at(x, y, 96, 34)
	if button("Freestyle", f.free) do f.free = !f.free
	x += 104
	if !f.free {
		at(x, y, 110, 34)
		if button("Hear the note") {
			notes_tone(n.note, true)
			n.timer = 1.2
		}
	}
	if app.audio.tone.f0 > 0 {
		n.timer -= 1.0 / 60
		if n.timer <= 0 do notes_tone(0, false)
	}
	x += 118
	at(x, y, 200, 34)
	if f.secs == 0 do f.secs = 10
	if button(fmt.tprintf("Keep the last %d s (space)", f.secs)) do find_keep(t)
	x += 204
	for secs in FIND_KEEPS {
		at(x, y, 44, 34)
		if button(fmt.tprintf("%d s", secs), f.secs == secs) do f.secs = secs
		x += 46
	}
	x += 6
	who: ^measure.Singer
	his: measure.Singer_Note
	his_midi: int
	has_ref: bool
	vowel_name := measure.VOWEL_NAMES[f.vowel]
	if f.free {
		who = &f.general
		his, his_midi, has_ref = find_general(f, f.sung)
	} else if len(f.singers) > 0 {
		who = &f.singers[f.who % len(f.singers)]
		at(x, y, 150, 34)
		if button(fmt.tprintf("Against %s", who.name)) { 	// the next singer: the vowels of one are further entries of the same name
			for _ in 0 ..< len(f.singers) {
				f.who = (f.who + 1) % len(f.singers)
				if f.singers[f.who].vowel == .Open do break
			}
			who = &f.singers[f.who]
		}
		x += 156
		ref := f.vowel == .Open ? who : measure.singer_find(f.singers[:], who.name, f.vowel)
		if ref != nil do his, his_midi, has_ref = measure.singer_near(ref, n.note)
	}
	if f.free {
		delete(f.clip)
		f.clip, f.clip_who = "", -1
	} else if who != nil && (f.clip_who != f.who || f.clip_midi != n.note || f.clip_vowel != f.vowel) { 	// a clip near this note, if one was cut
		f.clip_who, f.clip_midi, f.clip_vowel = f.who, n.note, f.vowel
		delete(f.clip)
		f.clip = ""
		for d in ([5]int{0, 1, -1, 2, -2}) {
			name := f.vowel == .Open ? fmt.tprintf("ref/%s_%d.wav", strings.to_lower(who.name, context.temp_allocator), n.note + d) : singer_clip(who.name, f.vowel, n.note + d)
			if os.exists(fmt.tprintf("%s/%s", train_dir(), name)) {
				f.clip = strings.clone(name)
				break
			}
		}
	}
	if who != nil && f.clip != "" {
		at(x, y, 150, 34)
		on := intrinsics.atomic_load(&t.playing) && f.playing_file == f.clip
		if button(on ? "Stop" : f.vowel == .Open ? fmt.tprintf("Hear %s", who.name) : fmt.tprintf("Hear %s on \"%s\"", who.name, vowel_name), on) {
			if on do train_stop_play()
			else do find_play(t, fmt.tprintf("%s/%s", train_dir(), f.clip), f.clip)
		}
		x += 156
	}

	// the vowel being sung: the reference is then that vowel of the singer's alone
	if f.free {
		text("Sing anything. Each bar is judged against professional singers in general on the pitch you are on: grey low, amber ok, green good, blue great.", body.x + 12, body.y + 58, 12, DIM)
		text("Weight and Depth are named, not judged: heavier or deeper is a different sound, not a better one. Air is mostly the microphone.", body.x + 12, body.y + 74, 12, DIM)
	} else {
		vx, vy := body.x + 12, body.y + 52
		text("Vowel", vx, vy + 13, 12, DIM)
		vx += 48
		for v in measure.Vowel {
			w: f32 = v == .Open ? 96 : 40
			at(vx, vy, w, 26)
			if button(v == .Open ? "Any open" : measure.VOWEL_NAMES[v], f.vowel == v) do f.vowel = v
			vx += w + 4
		}
		if who != nil && f.vowel != .Open && !has_ref do text(fmt.tprintf("Too little of %s held on \"%s\" near %s: no range to show.", who.name, vowel_name, midi_name(n.note)), vx + 8, vy + 13, 12, AMBER)
		else do text("Bars: you now. Green band: the singer's usual range here. Blue line: their best. Click a bar's name to mark it in the chart.", vx + 8, vy + 13, 12, DIM)
	}

	top, bottom := body.y + (f.free ? 124 : 106), body.y + body.h - 40
	Scale :: struct {
		name:   string,
		lo, hi: f32,
	}
	@(static, rodata) scales := [measure.Bar]Scale {
		.Weight     = {"Weight", -20, 30}, // below zero: the first harmonic leads, as on "ee"
		.Depth      = {"Depth", -20, 20}, // zero: the second and third harmonics level
		.Ring       = {"Ring", -30, 0},
		.Brightness = {"Bright", -34, 0},
		.Upper_Middle = {"Up mid", -40, -4},
		.Edge       = {"Edge", -40, -4},
		.Air        = {"Air", -46, -10},
		.Clean      = {"Clean", 0, 40},
	}
	y_of :: proc(v: f32, sc: Scale, top, bottom: f32) -> f32 {return bottom - (clamp(v, sc.lo, sc.hi) - sc.lo) / (sc.hi - sc.lo) * (bottom - top)}

	// the bars
	BW, GAP :: 54, 8
	for sc, k in scales {
		bar := Rect{body.x + 14 + f32(int(k)) * (BW + GAP), top, BW, bottom - top}
		fill(bar, {1, 1, 1, .03});border(bar, EDGE)
		if has_ref && f.free { 	// the steps, as tinted stretches of the bar
			edges := [5]f32{bottom, y_of(his.q[k][0], sc, top, bottom), y_of(his.q[k][1], sc, top, bottom), y_of(his.q[k][2], sc, top, bottom), top}
			for step in 1 ..< 4 {
				c := FIND_STEP_COLS[step]
				c.a = .16
				fill({bar.x + 1, edges[step + 1], bar.w - 2, max(edges[step] - edges[step + 1], 0)}, c)
				fill({bar.x + 1, edges[step] - 1, bar.w - 2, 1}, FIND_STEP_COLS[step] * {1, 1, 1, .7})
			}
			if f.have {
				step := find_step(f.q[k], his.q[k])
				yy := y_of(f.q[k], sc, top, bottom)
				fill({bar.x + 13, yy, bar.w - 26, bottom - yy}, FIND_STEP_COLS[step])
				text(fmt.tprintf("%.0f", f.q[k]), bar.x + bar.w / 2, top - 22, 16, FIND_STEP_COLS[step], .Centre)
				text(find_step_name(k, step), bar.x + bar.w / 2, top - 7, 11, FIND_STEP_COLS[step], .Centre)
			}
		} else if has_ref {
			a, b := y_of(his.q[k][2], sc, top, bottom), y_of(his.q[k][0], sc, top, bottom)
			fill({bar.x + 1, a, bar.w - 2, max(b - a, 2)}, {.35, .85, .55, .2})
			fill({bar.x - 3, y_of(his.q[k][1], sc, top, bottom) - 1, bar.w + 6, 2}, GOOD)
			fill({bar.x - 3, y_of(his.q[k][3], sc, top, bottom) - 1, bar.w + 6, 3}, BEST) // his biggest sounds
		}
		if f.have && !(has_ref && f.free) {
			ok := has_ref && find_ok(k, f.q[k], his.q[k])
			yy := y_of(f.q[k], sc, top, bottom)
			fill({bar.x + 13, yy, bar.w - 26, bottom - yy}, ok ? GOOD : AMBER)
			text(fmt.tprintf("%.0f", f.q[k]), bar.x + bar.w / 2, top - 12, 18, has_ref && f.q[k] >= his.q[k][3] ? BEST : ok ? GOOD : INK, .Centre)
		}
		if k == .Brightness && f.best_age < 6 && f.best > sc.lo {
			yy := y_of(f.best, sc, top, bottom)
			fill({bar.x + 10, yy - 1, bar.w - 20, 2}, INK)
		}
		fill({bar.x, bottom + 3, bar.w, 3}, FIND_COLS[k]) // its colour in the chart
		at(bar.x - 3, bottom + 8, bar.w + 6, 24)
		if button(sc.name, f.show == k) do f.show = k
	}

	// the last ten seconds of all six, each on its own scale; the grid and the singer's lines are the chosen one's
	sc := scales[f.show]
	col := FIND_COLS[f.show]
	tr := Rect{body.x + 14 + len(measure.Bar) * (BW + GAP) + 26, top, 0, bottom - top}
	tr.w = body.x + body.w - 380 - tr.x
	fill(tr, {1, 1, 1, .02});border(tr, EDGE)
	for i in 0 ..= 6 {
		v := sc.lo + (sc.hi - sc.lo) * f32(i) / 6
		yy := y_of(v, sc, top, bottom)
		fill({tr.x, yy, tr.w, 1}, GRID)
		text(fmt.tprintf("%.0f", v), tr.x - 5, yy, 10, col, .Right)
	}
	{ 	// above the chart: which colour is which
		text("The last ten seconds of every bar, each in the colour under its name. Marked:", tr.x, top - 12, 11, DIM)
		text(sc.name, tr.x + 432, top - 12, 11, col)
	}
	if who == nil {
		text("No singers measured yet. Run: singing_tool --singer NAME SONG_ID", tr.x + 8, top + 12, 11, DIM)
	} else if has_ref && f.free {
		for step in 1 ..< 4 {
			yy := y_of(his.q[f.show][step - 1], sc, top, bottom)
			dashed({tr.x, yy}, {tr.x + tr.w, yy}, 1.2, FIND_STEP_COLS[step])
			text(fmt.tprintf("%s from %.0f", find_step_name(f.show, step), his.q[f.show][step - 1]), tr.x + tr.w - 6, yy - 9, 11, FIND_STEP_COLS[step], .Right)
		}
	} else if has_ref {
		for v, i in ([2]f32{his.q[f.show][1], his.q[f.show][3]}) {
			yy := y_of(v, sc, top, bottom)
			if i == 0 do dashed({tr.x, yy}, {tr.x + tr.w, yy}, 1.5, col)
			else do dashed({tr.x, yy}, {tr.x + tr.w, yy}, 1.5, col, 2, 4)
			text(i == 0 ? fmt.tprintf("%s, typical %.0f", who.name, v) : fmt.tprintf("%s at their best %.0f", who.name, v), tr.x + tr.w - 6, yy - 9, 11, col, .Right)
		}
		if his_midi != n.note do text(fmt.tprintf("(%s's %s: too little on %s)", who.name, midi_name(his_midi), midi_name(n.note)), tr.x + 8, top + 12, 11, DIM)
	} else if f.vowel == .Open do text(fmt.tprintf("No held open vowels of %s near this note.", who.name), tr.x + 8, top + 12, 11, DIM)
	for pass in 0 ..< 2 do for trace, k in f.traces { 	// the chosen one last, on top
		if (k == f.show) != (pass == 1) do continue
		ks := scales[k]
		c := FIND_COLS[k]
		if pass == 0 do c.a = .6
		prev: Vec
		prev_ok := false
		for v, i in trace {
			if v > 900 {prev_ok = false; continue}
			p := Vec{tr.x + tr.w * f32(i) / (FIND_TRACE - 1), y_of(v, ks, top, bottom)}
			if prev_ok do line(prev, p, pass == 1 ? 2.5 : 1.2, c)
			prev, prev_ok = p, true
		}
	}
	// loudness underneath, so that "more" by pushing shows for what it is
	{
		lr := Rect{tr.x, bottom + 6, tr.w, 26}
		text("loudness", tr.x + 4, lr.y + 6, 10, DIM)
		pv: Vec
		for v, i in f.level {
			p := Vec{lr.x + lr.w * f32(i) / (FIND_TRACE - 1), lr.y + lr.h * (1 - clamp((v + 60) / 50, 0, 1))}
			if i > 0 do line(pv, p, 1, DIM)
			pv = p
		}
	}
	fr := app.live.a.frame
	if fr.voiced {
		m, c := note_of(fr.f0)
		if f.free do text(midi_name(m), tr.x + 8, bottom - 12, 14, INK) // no note to be on: the cents would read as a judgement
		else do text(fmt.tprintf("%s %+.0f cents", midi_name(m), c), tr.x + 8, bottom - 12, 14, m == n.note ? INK : BAD)
	}

	// the harmonics now, against his
	hp := Rect{body.x + body.w - 360, top, 346, math.floor((bottom - top) * 0.56)}
	fill(hp, {1, 1, 1, .02});border(hp, EDGE)
	text("Your harmonics now", hp.x + 10, hp.y + 14, 12, DIM)
	if has_ref {
		f.ref_harm = his.harm
		if f.free do text(fmt.tprintf("white lines: singers in general on %s", midi_name(his_midi)), hp.x + 10, hp.y + 30, 11, DIM)
		else if f.vowel == .Open do text(fmt.tprintf("white lines: %s's open vowels on %s", who.name, midi_name(his_midi)), hp.x + 10, hp.y + 30, 11, DIM)
		else do text(fmt.tprintf("white lines: %s's \"%s\" around %s", who.name, vowel_name, midi_name(his_midi)), hp.x + 10, hp.y + 30, 11, DIM)
	}
	harmonics_panel(&app.live, has_ref ? &f.ref_harm : nil, {hp.x + 8, hp.y + 44, hp.w - 16, hp.h - 54})

	// kept takes on this note, to hear the old shape against the new
	kp := Rect{hp.x, hp.y + hp.h + 8, hp.w, bottom - (hp.y + hp.h + 8)}
	fill(kp, {1, 1, 1, .02});border(kp, EDGE)
	text(f.free ? "Kept (newest first)" : fmt.tprintf("Kept on %s (newest first)", midi_name(n.note)), kp.x + 10, kp.y + 14, 12, DIM)
	ky := kp.y + 30
	tag := fmt.tprintf("_%s_", midi_name(n.note))
	shown := 0
	for name, i in f.kept_files {
		if !f.free && !strings.contains(name, tag) do continue
		if ky + 26 > kp.y + kp.h do break
		on := intrinsics.atomic_load(&t.playing) && f.playing_file == name
		// find_DATE_HHMM_NOTE_N.wav
		label := len(name) > 20 ? fmt.tprintf("%s  %s:%s", name[10:15], name[16:18], name[18:20]) : name
		text(label, kp.x + 10, ky + 12, 12, on ? AMBER : INK)
		mu.push_id(&ui, uintptr(i + 1))
		at(kp.x + kp.w - 176, ky, 58, 22)
		if button(on ? "Stop" : "Play", on) {
			if on do train_stop_play()
			else do find_play(t, fmt.tprintf("%s/%s", train_dir(), name), name)
		}
		// the same take through the studio chain
		fx_name := fmt.tprintf("%s+effects", name)
		working := f.fx_busy && f.fx_name == fx_name
		fx_on := intrinsics.atomic_load(&t.playing) && f.playing_file == fx_name
		at(kp.x + kp.w - 114, ky, 102, 22)
		if button(working ? "Working..." : fx_on ? "Stop" : "With effects", working || fx_on) {
			if fx_on do train_stop_play()
			else if !working do find_fx(t, fmt.tprintf("%s/%s", train_dir(), name), name)
		}
		mu.pop_id(&ui)
		ky += 26
		shown += 1
	}
	if shown == 0 do text(fmt.tprintf("None yet: space keeps the last %d seconds.", f.secs), kp.x + 10, ky + 10, 11, DIM)
}
