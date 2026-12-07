package app

// Practising one sound: hear the singer, sing it back, and see my formants over theirs.

import "../audio"
import "../dsp"
import "../song"
import "../voice"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:thread"
import "core:time"
import mu "vendor:microui"

Phase :: enum {Idle, Listen, Sing}

Take :: struct {
	pcm:          []audio.Stereo,
	frames:       []dsp.Frame,
	number:       int,
	parts:        []Part, // one per sound
	vowel, pitch: f32, // over all of them
}

Part :: struct {
	at:    song.Sound, // where the sound is in the take
	track: song.Track,
	match: song.Match,
}

Drill :: struct {
	open:        bool,
	word:        int,
	first, last: int, // the block, in frames
	sounds:      []song.Sound, // the singer's, from the start of the block
	refs:        []song.Track, // likewise
	sel:         int, // the sound shown
	reply:       bool, // after the singer's sound, play mine
	phase:       Phase,
	again:       bool, // keep going round
	rest:        f32, // seconds until the next round
	rec:         [dynamic]audio.Stereo, // since the singing phase began
	began, quiet, hops, skip: int,
	takes:       [dynamic]Take,
	shown:       int, // the take drawn, -1 = none
	msg:         string,
	drag:        int, // 1 = the block's start, 2 = its end
	mouth:       bool, // show the estimated mouth and throat instead of the vowel chart
	anat:        Anatomy,
}

// Anatomy: the mouth and throat dials fitted to one sound's start, middle and end, the singer's and mine. The
// fits take a second or two, so they run on a thread.
Anatomy :: struct {
	key:     [2]int, // take, sound
	busy:    bool, // atomic
	done:    bool, // atomic
	g:       [2][3]voice.Gesture, // [singer, me][start, middle, end]
	ok:      [2][3]bool,
	want:    [2][3][3]f64,
	harm:    [2][voice.FOLD_HARMONICS]f64, // middle of the sound
	f0:      [2]f64,
	ring:    [2]f64,
	folds:   [2]bool, // fitted
	body:    [2]voice.Body, // the singer's and mine: tract length calibrated from each voice's median F3
	scale:   [2]f64,
	f3:      [2]f64, // the mean F3s they came from
	vowel:   [2][3]Heard_Vowel, // the IPA vowel each one's start, middle and end are nearest
	worker:  ^thread.Thread,
}

anatomy_start :: proc(d: ^Drill, take: ^Take) {
	a := &d.anat
	key := [2]int{d.shown, d.sel}
	if a.key == key && (a.done || a.busy) do return
	if intrinsics.atomic_load(&a.busy) do return
	if a.worker != nil {
		thread.join(a.worker)
		thread.destroy(a.worker)
		a.worker = nil
	}
	a.key, a.done, a.ok, a.folds = key, false, {}, {}
	a.harm[0], a.f0[0], a.ring[0] = part_voice(&d.refs[d.sel])
	if take != nil && take.parts[d.sel].track.seconds > 0 do a.harm[1], a.f0[1], a.ring[1] = part_voice(&take.parts[d.sel].track)
	else do a.f0[1] = 0
	// Each voice's tract length, from its typical F3: the singer over the whole song, me over all my takes.
	median_f3 :: proc(frames: ..[]dsp.Frame) -> f64 {
		v := make([dynamic]f32, context.temp_allocator)
		for fs in frames do for f in fs do if f.voiced && f.forms[2] > 0 do append(&v, f.forms[2])
		if len(v) < 20 do return 0
		// The middle half's mean, not the median: the analyser's F3 comes on a coarse grid, and a median would
		// land on one grid point for everybody.
		slice.sort(v[:])
		sum: f64
		for x in v[len(v) / 4:3 * len(v) / 4] do sum += f64(x)
		return sum / f64(3 * len(v) / 4 - len(v) / 4)
	}
	mine := make([dynamic][]dsp.Frame, context.temp_allocator)
	for t in d.takes do append(&mine, t.frames)
	a.f3 = {median_f3(app.game.song.frames), median_f3(..mine[:])}
	a.body[0], a.scale[0] = voice.body_for_f3(lab_body(), a.f3[0])
	a.body[1], a.scale[1] = voice.body_for_f3(lab_body(), a.f3[1])
	for k in 0 ..< 3 {
		r := part_hz(&d.refs[d.sel], k)
		a.want[0][k] = {f64(r[0]), f64(r[1]), f64(r[2])}
		if take != nil && take.parts[d.sel].track.seconds > 0 {
			m := part_hz(&take.parts[d.sel].track, k)
			a.want[1][k] = {f64(m[0]), f64(m[1]), f64(m[2])}
		} else do a.want[1][k] = {}
	}
	intrinsics.atomic_store(&a.busy, true)
	// The singer's start, middle and end as one smooth movement; then mine as the smallest change from the singer
	// that explains my sound. Fitted separately, the two could land on different but equally good explanations
	// (lips for larynx, jaw for tongue), and the differences shown would be the fit's, not ours.
	a.worker = thread.create_and_start_with_poly_data(a, proc(a: ^Anatomy) {
		have := false
		last: voice.Gesture
		for k in 0 ..< 3 {
			w := a.want[0][k]
			if w[0] <= 0 || w[1] <= 0 do continue
			if w[2] <= w[1] do w[2] = w[1] * 1.4
			g: voice.Gesture
			if !have do g, _ = voice.fit_vowel(&a.body[0], w)
			else do g, _ = voice.fit_next(&a.body[0], w, last)
			a.g[0][k], a.ok[0][k] = g, true
			last, have = g, true
		}
		for k in 0 ..< 3 {
			w := a.want[1][k]
			if w[0] <= 0 || w[1] <= 0 || !a.ok[0][k] do continue
			if w[2] <= w[1] do w[2] = w[1] * 1.4
			g, e := voice.fit_next(&a.body[1], w, a.g[0][k], 0.01)
			if e > 0.004 { // too far from the singer for a small change: a fresh fit, pulled towards theirs
				g2, e2 := voice.fit_vowel(&a.body[1], w, a.g[0][k])
				if e2 < e do g = g2
			}
			a.g[1][k], a.ok[1][k] = g, true
		}
		// The folds, over the middle of the sound: chest weight and closure, from the balance of the harmonics.
		for who in 0 ..< 2 do if a.ok[who][1] && a.f0[who] > 60 {
			g, _ := voice.fit_folds(a.body[who], a.g[who][1], a.f0[who], a.harm[who])
			a.g[who][1].ta, a.g[who][1].adduction = g.ta, g.adduction
			tw, _ := voice.fit_twang(a.body[who], a.g[who][1], a.f0[who], a.ring[who])
			a.g[who][1].twang = tw
			a.folds[who] = true
		}
		// Which IPA vowel each part is, on each voice's own body.
		for who in 0 ..< 2 {
			hz: [len(voice.IPA)][3]f64
			for &v, i in voice.IPA {
				g := v.g
				hz[i] = voice.formants(&a.body[who], &g)
			}
			for k in 0 ..< 3 {
				a.vowel[who][k] = {best = -1, second = -1}
				if a.want[who][k][0] > 0 && a.want[who][k][1] > 0 {
					b, s, t := voice.nearest_vowel(hz[:], a.want[who][k])
					a.vowel[who][k] = {b, s, t}
				}
			}
		}
		free_all(context.temp_allocator)
		intrinsics.atomic_store(&a.done, true)
		intrinsics.atomic_store(&a.busy, false)
	})
}

// mouth_panel: the fitted dials, one row each; amber the singer, blue me; small marks for the start and end,
// big for the middle.
Heard_Vowel :: struct {
	best, second: int, // into voice.IPA; -1 if nothing heard
	toward:       f64, // 0 squarely the best .. 0.5 halfway to the second
}

// vowel_name: "ɔ" or "ɔ→ʌ" when it's well on the way to another.
vowel_name :: proc(v: Heard_Vowel) -> string {
	if v.best < 0 do return "–"
	if v.toward > 0.3 do return fmt.tprintf("%s→%s", voice.IPA[v.best].sym, voice.IPA[v.second].sym)
	return voice.IPA[v.best].sym
}

mouth_panel :: proc(d: ^Drill, r: Rect) {
	a := &d.anat
	if !intrinsics.atomic_load(&a.done) {
		text("Working out the mouth and throat…", r.x, r.y + 14, 14, DIM)
		return
	}
	Row :: struct {name: string, offset: uintptr, lo, hi: f64, low, high: string}
	@(static, rodata) rows := [?]Row {
		{"Tongue", offset_of(voice.Gesture, tongue_pos), -1, 1, "back", "front"},
		{"Tongue height", offset_of(voice.Gesture, tongue_height), 0, 1, "low", "high"},
		{"Tongue root", offset_of(voice.Gesture, tongue_root), -1, 1, "pulled back", "forward"},
		{"Jaw", offset_of(voice.Gesture, jaw), 0, 1, "closed", "open"},
		{"Lips", offset_of(voice.Gesture, lip_open), 0, 1, "closed", "open"},
		{"Lips rounded", offset_of(voice.Gesture, lip_round), 0, 1, "spread", "rounded"},
		{"Larynx", offset_of(voice.Gesture, larynx), -1, 1, "low", "high"},
		{"Twang (rough)", offset_of(voice.Gesture, twang), 0, 1, "none", "strong"},
		{"Fold weight", offset_of(voice.Gesture, ta), 0, 1, "light (head)", "heavy (chest)"},
		{"Closure (rough)", offset_of(voice.Gesture, adduction), 0, 1, "breathy", "pressed"},
	}
	get :: proc(g: ^voice.Gesture, off: uintptr) -> f64 {return (^f64)(uintptr(g) + off)^}
	// The vowels, as IPA: start, middle, end.
	{
		x := r.x
		text("Vowel", x, r.y + 10, 13, INK)
		x += 110
		for who in 0 ..< 2 {
			c := who == 0 ? AMBER : FCOL[1]
			text(who == 0 ? "singer" : "you", x, r.y + 10, 11, c)
			x += who == 0 ? 42 : 30
			for k in 0 ..< 3 {
				text(vowel_name(a.vowel[who][k]), x, r.y + 10, k == 1 ? 18 : 13, c)
				x += k == 1 ? 46 : 38
			}
			x += 16
		}
		if v := a.vowel[0][1]; v.best >= 0 {
			text(fmt.tprintf("singer's middle: %s, as in %s", voice.IPA[v.best].kind, voice.IPA[v.best].eg), r.x + 110, r.y + 28, 10, DIM)
		}
	}
	r := r
	r.y += 36
	r.h -= 36
	rh := min(f32(34), (r.h - 96) / f32(len(rows)))
	biggest, at_row := 0.0, -1
	for row, i in rows {
		y := r.y + f32(i) * rh
		text(row.name, r.x, y + 12, 13, INK)
		bar := Rect{r.x + 110, y + 6, r.w - 120, 8}
		fill(bar, GRID)
		if rh >= 30 {
			text(row.low, bar.x, y + 26, 10, DIM)
			text(row.high, bar.x + bar.w, y + 26, 10, DIM, .Right)
		} else if inside({r.x, y, r.w, rh}, mouse_at()) { 	// cramped: name the ends under the mouse only
			text(row.low, bar.x, y + rh + 2, 10, INK)
			text(row.high, bar.x + bar.w, y + rh + 2, 10, INK, .Right)
		}
		folds_row := row.offset == offset_of(voice.Gesture, ta) || row.offset == offset_of(voice.Gesture, adduction) || row.offset == offset_of(voice.Gesture, twang)
		for who in 0 ..< 2 do for k in 0 ..< 3 do if a.ok[who][k] && (!folds_row || (k == 1 && a.folds[who])) {
			v := get(&a.g[who][k], row.offset)
			x := bar.x + bar.w * f32((v - row.lo) / (row.hi - row.lo))
			c := who == 0 ? AMBER : FCOL[1]
			disc({x, bar.y + 4 + (who == 0 ? -3 : 3)}, k == 1 ? 5 : 2.5, c)
		}
		if a.ok[0][1] && a.ok[1][1] && (!folds_row || a.folds[0] && a.folds[1]) {
			diff := (get(&a.g[1][1], row.offset) - get(&a.g[0][1], row.offset)) / (row.hi - row.lo)
			if abs(diff) > abs(biggest) do biggest, at_row = diff, i
		}
	}
	y := r.y + f32(len(rows)) * rh + 4
	take: ^Take = &d.takes[d.shown] if d.shown >= 0 && d.shown < len(d.takes) else nil
	bw := (r.w - 8) / 2
	at(r.x, y, bw, 24)
	if button("Model of the singer") do lab_play(model_track(a, 0, &d.refs[d.sel]))
	if a.ok[1][1] && take != nil {
		at(r.x + bw + 8, y, bw, 24)
		if button("Model of you") do lab_play(model_track(a, 1, &take.parts[d.sel].track))
	}
	y += 30
	if at_row >= 0 && abs(biggest) > 0.1 {
		row := rows[at_row]
		text(fmt.tprintf("Biggest difference in the middle: %s, yours more %s", row.name, biggest > 0 ? row.high : row.low), r.x, y + 10, 13, AMBER)
	} else if a.ok[1][1] do text("The middle of the sound matches closely.", r.x, y + 10, 13, GREEN)
	else do text("Sing it to compare.", r.x, y + 10, 13, DIM)
	text(fmt.tprintf("Tract length from F3: singer %.2f×, you %.2f× the lyric tenor's.", a.scale[0], a.scale[1]), r.x, y + 28, 11, DIM)
	y += 14
	text("Estimated from sound: lips and larynx can stand in for each other; closure is a rough guess;", r.x, y + 28, 11, DIM)
	text("fold weight leans on the harmonic balance, which mics and record EQ also tilt.", r.x, y + 42, 11, DIM)
}

drill_open :: proc(word: int) {
	d := &app.drill
	audio.hold(&app.audio)
	drill_close()
	w := app.game.song.words[word]
	d.open, d.word, d.first, d.last, d.shown = true, word, w.first, w.last, -1
	app.screen = .Word
	split(d)
	load_takes(d)
}

drill_close :: proc() {
	d := &app.drill
	hold_stop()
	for t in d.takes {
		delete(t.pcm)
		delete(t.frames)
		delete(t.parts)
	}
	delete(d.takes)
	delete(d.rec)
	delete(d.sounds)
	delete(d.refs)
	d^ = {again = d.again}
}

// split finds the block's sounds, and compares every take with them again.
@(private = "file")
split :: proc(d: ^Drill) {
	delete(d.sounds)
	delete(d.refs)
	frames := app.game.song.frames[d.first:d.last]
	d.sounds = song.find_sounds(frames)
	d.refs = make([]song.Track, len(d.sounds))
	for s, i in d.sounds do d.refs[i] = song.track(frames[s.first:s.last])
	d.sel = clamp(d.sel, 0, max(len(d.sounds) - 1, 0))
	for &t in d.takes do grade(d, &t)
}

@(private = "file")
grade :: proc(d: ^Drill, t: ^Take) {
	delete(t.parts)
	t.parts = make([]Part, len(d.sounds))
	t.vowel, t.pitch = 0, 0
	total: f32
	for found, i in song.find_in(app.game.song.frames[d.first:d.last], d.sounds, t.frames, context.temp_allocator) {
		p := &t.parts[i]
		p.at, p.track = found.at, found.track
		p.match = song.match(&p.track, &d.refs[i], app.live.set.any_octave)
		t.vowel += p.match.vowel * d.refs[i].seconds
		t.pitch += p.match.pitch * d.refs[i].seconds
		total += d.refs[i].seconds
	}
	if total > 0 do t.vowel, t.pitch = t.vowel / total, t.pitch / total
}

@(private = "file")
takes_dir :: proc() -> string {return fmt.tprintf("%s/takes", app.game.song.dir)}

// load_takes: takes are files named first-last-time.pcm; those of mostly the same stretch belong to this block.
@(private = "file")
load_takes :: proc(d: ^Drill) {
	files, err := os.read_all_directory_by_path(takes_dir(), context.temp_allocator)
	if err != nil do return
	slice.sort_by(files, proc(a, b: os.File_Info) -> bool {return a.name[strings.last_index_byte(a.name, '-') + 1:] < b.name[strings.last_index_byte(b.name, '-') + 1:]})
	for f in files {
		part := strings.split(f.name, "-", context.temp_allocator)
		if len(part) != 3 do continue
		a, _ := strconv.parse_int(part[0])
		b, _ := strconv.parse_int(part[1])
		if min(b, d.last) - max(a, d.first) < (max(b, d.last) - min(a, d.first)) * 6 / 10 do continue
		if data, rerr := os.read_entire_file(f.fullpath, context.allocator); rerr == nil do add_take(d, slice.reinterpret([]audio.Stereo, data))
	}
}

// add_take takes ownership of pcm; false if there's no singing in it.
@(private = "file")
add_take :: proc(d: ^Drill, pcm: []audio.Stereo) -> bool {
	t := Take{pcm = pcm, frames = song.analyse(pcm), number = len(d.takes) + 1}
	if whole := song.track(t.frames); whole.seconds == 0 {
		delete(pcm)
		delete(t.frames)
		return false
	}
	grade(d, &t)
	append(&d.takes, t)
	d.shown = len(d.takes) - 1
	// show the sound that needs the most work
	for p, i in t.parts do if p.match.vowel < t.parts[d.sel].match.vowel do d.sel = i
	return true
}

drill_go :: proc(d: ^Drill) {
	if !d.open do return
	hold_stop()
	if d.phase != .Idle || d.rest > 0 { 	// stop
		audio.hold(&app.audio)
		d.phase, d.rest = .Idle, 0
		return
	}
	drill_listen(d)
	if app.audio.running do d.phase = .Listen
}

@(private = "file")
drill_listen :: proc(d: ^Drill) {
	if !app.audio.running do toggle_mic()
	use_song()
	app.audio.vocal_vol, app.audio.backing_vol = 1, 0
	d.msg = ""
	// from just before the first sound (its consonant), not the tail of the word before
	a, b := d.first, d.last
	if n := len(d.sounds); n > 0 do a, b = max(a, d.first + d.sounds[0].first - 12), min(b, d.first + d.sounds[n - 1].last + 15)
	audio.play_once(&app.audio, i64(a) * dsp.HOP, i64(b) * dsp.HOP)
}

@(private = "file")
drill_sing :: proc(d: ^Drill, skip_ms: f32) {
	audio.hold(&app.audio)
	clear(&d.rec)
	d.phase, d.began, d.quiet, d.hops, d.skip = .Sing, -1, 0, 0, int(skip_ms / 10)
}

// drill_hear: the mic, one hop at a time. A take ends after a third of a second of quiet.
drill_hear :: proc(d: ^Drill, hop: []f32, f: dsp.Frame) {
	if d.phase != .Sing do return
	if d.skip > 0 { 	// the end of the singer may still be coming out of the speakers
		d.skip -= 1
		return
	}
	for v in hop do append(&d.rec, audio.Stereo(i16(clamp(v, -1, 1) * 32767)))
	d.hops += 1
	sung := f.voiced && f.level > -50
	if d.began < 0 {
		d.quiet = d.quiet + 1 if sung else 0
		if d.quiet >= 4 do d.began, d.quiet = d.hops, 0
		else if d.hops > 600 {
			d.phase = .Idle
			d.msg = "I didn't hear you. Check the mic, then try again."
		}
		return
	}
	d.quiet = 0 if sung else d.quiet + 1
	if d.quiet < 35 && d.hops - d.began < 800 do return

	d.phase = .Idle
	from := max(d.began - 25, 0) * dsp.HOP
	to := min((d.hops - d.quiet + 12) * dsp.HOP, len(d.rec))
	pcm := slice.clone(d.rec[from:to])
	if !add_take(d, pcm) {
		d.msg = "That was too short to measure. Try again."
		return
	}
	_ = os.make_directory(takes_dir())
	path := fmt.tprintf("%s/%d-%d-%d.pcm", takes_dir(), d.first, d.last, time.to_unix_nanoseconds(time.now()) / 1e6)
	if os.write_entire_file(path, slice.to_bytes(pcm)) != nil do d.msg = "Couldn't save that take."
	if d.again do d.rest = 1.5
}

// like: the everyday word whose vowel is nearest.
like :: proc(f: [3]f32) -> string {
	best, at := max(f32), 0
	for v, i in VOWELS {
		a, b := math.ln(f[0] / v.f1), math.ln(f[1] / v.f2)
		if e := a * a + b * b; e < best do best, at = e, i
	}
	return VOWELS[at].like
}

// sound_name: the vowel it starts on and, if that's different, ends on.
sound_name :: proc(t: ^song.Track) -> string {
	mean :: proc(p: []song.Point) -> (f: [3]f32, ok: bool) {
		n: f32
		for v in p do if v.ok {
			f += v.forms
			n += 1
		}
		return f / max(n, 1), n > 0
	}
	a, ok1 := mean(t.points[song.EDGE:song.POINTS / 2])
	b, ok2 := mean(t.points[song.POINTS - song.EDGE:])
	if !ok1 || !ok2 do return "unclear"
	from, to := like(a), like(b)
	return fmt.tprintf("“%s” to “%s”", from, to) if from != to else fmt.tprintf("“%s”", from)
}

EDGE_ROOM :: 0.16 // how far off counts as right, as a log ratio. The ends are less exact than the middle
MIDDLE_ROOM :: 0.1

grade_colour :: proc(e: f32) -> Color {return GREEN if e <= 1 else AMBER if e <= 2 else RED}

// part_error: 1 = as far off as is still right.
part_error :: proc(m: song.Match, k: int) -> f32 {
	return max(abs(m.off[k][0]), abs(m.off[k][1])) / (MIDDLE_ROOM if k == 1 else EDGE_ROOM)
}

how_to_fix :: proc(formant: int, high: bool) -> string {
	if formant == 0 do return "close your mouth a bit" if high else "open your mouth more"
	return "tongue further back" if high else "tongue further forward"
}

// part_hz: F1-F3 over the start, middle or end.
part_hz :: proc(t: ^song.Track, k: int) -> (f: [3]f32) {
	n: f32
	for p, i in t.points do if p.ok && k == (0 if i < song.EDGE else 2 if i >= song.POINTS - song.EDGE else 1) {
		f += p.forms
		n += 1
	}
	return f / max(n, 1)
}

// model_track: the fitted start, middle and end of a sound as a track, along the sound's own pitch.
model_track :: proc(a: ^Anatomy, who: int, t: ^song.Track) -> (tr: voice.Track) {
	tr.body = a.body[who]
	g := a.g[who]
	for k in 0 ..< 3 do if !a.ok[who][k] do g[k] = a.g[who][1]
	for k in 0 ..< 3 do g[k].ta, g[k].adduction, g[k].twang, g[k].lung_pressure = g[1].ta, g[1].adduction, g[1].twang, 1.5
	quiet := g[0]
	quiet.lung_pressure = 0
	append(&tr.keys, voice.Key{0, 0, quiet})
	dur := f64(max(t.seconds, 0.3))
	for p, i in t.points {
		if !p.ok do continue
		k := i < song.EDGE ? 0 : i >= song.POINTS - song.EDGE ? 2 : 1
		at := 0.05 + dur * f64(i) / (song.POINTS - 1)
		append(&tr.keys, voice.Key{at, 440 * math.pow(2, (f64(p.midi) - 69) / 12), g[k]})
	}
	last := tr.keys[len(tr.keys) - 1]
	last.t += 0.05
	last.g.lung_pressure = 0
	append(&tr.keys, last)
	return
}

// part_voice: the harmonic levels and pitch (Hz) over the middle of a sound.
part_voice :: proc(t: ^song.Track) -> (h: [voice.FOLD_HARMONICS]f64, f0, ring: f64) {
	n: f64
	for p, i in t.points do if p.ok && i >= song.EDGE && i < song.POINTS - song.EDGE {
		for k in 0 ..< voice.FOLD_HARMONICS do h[k] += f64(p.harm[k])
		f0 += 440 * math.pow(2, (f64(p.midi) - 69) / 12)
		ring += f64(p.ring)
		n += 1
	}
	if n == 0 do return
	for &x in h do x /= n
	return h, f0 / n, ring / n
}

// advice: the formant furthest out, and what often causes it.
advice :: proc(p: ^Part, ref: ^song.Track) -> (what, hint: string) {
	@(static, rodata) when_ := [3]string{"Start", "Middle", "End"}
	m := p.match
	worst, k := f32(1), -1
	for i in 0 ..< 3 do if e := part_error(m, i); e > worst do worst, k = e, i
	if k >= 0 {
		j := 0 if abs(m.off[k][0]) > abs(m.off[k][1]) else 1
		high := m.off[k][j] > 0
		return fmt.tprintf("%s: F%d too %s, %.0f Hz (singer %.0f)", when_[k], j + 1, "high" if high else "low", part_hz(&p.track, k)[j], part_hz(ref, k)[j]), fmt.tprintf("often: %s", how_to_fix(j, high))
	}
	if abs(m.cents) > 35 do return fmt.tprintf("Formants right, pitch a bit %s", "sharp" if m.cents > 0 else "flat"), ""
	return "Right", ""
}

drill_draw :: proc(d: ^Drill, l: ^Live, dt: f32) {
	if !d.open {
		text("Click a word under the notes (Sing, above) to practise it", g.w / 2, g.h / 2, 16, DIM, .Centre)
		return
	}
	s := app.game.song
	if d.phase == .Listen && !app.audio.playing do drill_sing(d, l.set.latency_ms + 80)
	if d.rest > 0 {
		d.rest -= dt
		if d.rest <= 0 {
			d.rest = 0
			drill_go(d)
		}
	}
	if d.reply && !app.audio.playing {
		d.reply = false
		if d.shown >= 0 && d.sel < len(d.takes[d.shown].parts) do play_take(d, d.takes[d.shown].parts[d.sel].at)
	}

	x: f32 = NAV_END
	place(&x, 200);if button("Stop (space)" if d.phase != .Idle || d.rest > 0 else "Listen, then sing (space)", d.phase != .Idle) do drill_go(d)
	place(&x, 80);if button("Just sing") && d.phase == .Idle {
		hold_stop()
		drill_sing(d, 0)
	}
	place(&x, 110);mu.checkbox(&ui, "Keep going", &d.again)
	place(&x, 96);speed_button()
	place(&x, 120);if button("Previous word") && d.word > 0 {
		drill_open(d.word - 1)
		return
	}
	place(&x, 94);if button("Next word") && d.word + 1 < len(s.words) {
		drill_open(d.word + 1)
		return
	}

	word := s.words[d.word].text
	text(word, P, 78, 36, INK)
	tx := P + text_width(word, 36) + 24
	take: ^Take = &d.takes[d.shown] if d.shown >= 0 && d.shown < len(d.takes) else nil
	switch {
	case app.hold.on: text(app.hold.msg, tx, 80, 18, AMBER)
	case d.phase == .Listen: text("Listen…", tx, 80, 18, AMBER)
	case d.phase == .Sing: text("Your turn: sing it", tx, 80, 18, GREEN)
	case d.msg != "": text(d.msg, tx, 80, 18, FCOL[0])
	case len(d.sounds) == 0: text("There's no clear note in this stretch. Drag its edges below.", tx, 80, 18, FCOL[0])
	case take == nil: text("Listen, then sing it back", tx, 80, 18, DIM)
	case: text(fmt.tprintf("Take %d: vowels %.0f%%, pitch %.0f%%", take.number, take.vowel * 100, take.pitch * 100), tx, 80, 18, INK)
	}
	block_strip(d, {P, 106, g.w - 2 * P, 44})
	if len(d.sounds) == 0 do return

	// one card for each sound in the word
	m := Vec{f32(ui.mouse_pos.x), f32(ui.mouse_pos.y)}
	cw := (g.w - 2 * P - GAP * f32(len(d.sounds) - 1)) / f32(len(d.sounds))
	for _, i in d.sounds {
		r := Rect{P + f32(i) * (cw + GAP), 160, cw, 84}
		fill(r, {.1, .118, .15, 1} if i == d.sel else PANEL)
		border(r, AMBER if i == d.sel else EDGE)
		text(fmt.tprintf("Sound %d: %s", i + 1, sound_name(&d.refs[i])), r.x + 12, r.y + 17, 14, DIM)
		if take != nil {
			mt := take.parts[i].match
			if take.parts[i].track.seconds == 0 do text("Not heard in this take", r.x + 12, r.y + 43, 18, DIM)
			else {
				what, hint := advice(&take.parts[i], &d.refs[i])
				size: f32 = 17
				for size > 11 && text_width(what, size) > r.w - 24 do size -= 1
				text(what, r.x + 12, r.y + 38, size, INK)
				text(hint, r.x + 12, r.y + 56, 12, DIM)
				for k in 0 ..< 3 { 	// start, middle, end
					bw := (r.w - 24) / 3
					fill({r.x + 12 + f32(k) * bw, r.y + 71, bw - 3, 6}, grade_colour(part_error(mt, k)))
				}
			}
		}
		if .LEFT in ui.mouse_pressed_bits && inside(r, m) && i != d.sel {
			hold_stop()
			d.sel = i
		}
	}

	x = P
	row :: proc(x: ^f32, w: f32) {
		at(x^, 254, w, 30)
		x^ += w + 8
	}
	row(&x, 190);if button("Learn this sound slowly", app.hold.on) && d.phase == .Idle {
		if app.hold.on do hold_stop()
		else do hold_start(d)
	}
	if app.hold.on {
		hold_draw(&app.hold, l, x)
		return
	}
	row(&x, 220);if button("Hear the singer, then you" if take != nil else "Hear the singer") && d.phase == .Idle {
		use_song()
		app.audio.vocal_vol, app.audio.backing_vol = 1, 0
		sd := d.sounds[d.sel]
		audio.play_once(&app.audio, i64(d.first + sd.first) * dsp.HOP, i64(d.first + sd.last) * dsp.HOP)
		d.reply = take != nil
	}
	row(&x, 90);if button("Mouth", d.mouth) do d.mouth = !d.mouth
	{
		busy := intrinsics.atomic_load(&phrase_job.busy)
		label := busy ? fmt.tprintf("Modelling… %.0f%%", 100 * phrase_progress()) : (take != nil ? "Model the phrase (singer and you)" : "Model the phrase")
		row(&x, 250);if button(label, busy) && !busy {
			w := app.game.song.words[d.word].text
			phrase_start(d, take, w)
		}
	}
	text("Bars: start, middle, end of the sound. Green is right.", x + 6, 269, 13, DIM)

	top: f32 = 294
	h := g.h - top - P
	w := math.floor((g.w - 2 * P - GAP) * 0.62)
	ref := &d.refs[d.sel]
	mine: ^song.Track = &take.parts[d.sel].track if take != nil && d.phase == .Idle else nil
	each := (h - 3 * GAP) / 4
	@(static, rodata) titles := [4]string{"F1", "F2", "F3 · not scored", "Pitch"}
	for k in 0 ..< 4 do compare_plot(ref, mine, k, {P, top + f32(k) * (each + GAP), w, each}, titles[k])

	rx, rw := P + w + GAP, g.w - 2 * P - w - GAP
	if d.mouth {
		anatomy_start(d, take if d.phase == .Idle else nil)
		mouth_panel(d, panel({rx, top, rw, h * 0.62}, "Mouth and throat · amber: the singer · blue: you"))
	} else {
		r := panel({rx, top, rw, h * 0.62}, "Vowel · amber: the singer · blue: you · dot: the end")
		vowel_chart(r)
		vowel_path(ref, r, AMBER, 5)
		if mine != nil do vowel_path(mine, r, FCOL[1], 3)
		if f := l.a.frame; d.phase == .Sing && f.voiced do disc(vowel_pos(r, f.forms[0], f.forms[1]), 6, {1, 1, 1, 1})
	}

	r := panel({rx, top + h * 0.62 + GAP, rw, h * 0.38 - GAP}, "Takes · click one to hear it")
	if len(d.takes) == 0 do text("None yet", r.x, r.y + 14, 14, DIM)
	best := 0
	for t, i in d.takes do if t.vowel + t.pitch > d.takes[best].vowel + d.takes[best].pitch do best = i
	y: f32
	#reverse for t, i in d.takes {
		if y + 28 > r.h do break
		at(r.x, r.y + y, r.w, 25)
		if button(fmt.tprintf("Take %d%s · vowels %.0f%% · pitch %.0f%%", t.number, " (best)" if i == best && len(d.takes) > 1 else "", t.vowel * 100, t.pitch * 100), i == d.shown) && d.phase == .Idle {
			d.shown = i
			play_take(d, {0, len(t.frames)})
		}
		y += 28
	}
}

// play_take plays part of the shown take, about as loud as the singer.
@(private = "file")
play_take :: proc(d: ^Drill, part: song.Sound) {
	t := &d.takes[d.shown]
	if !app.audio.running do toggle_mic()
	peak: i32 = 1
	for v in t.pcm do peak = max(peak, abs(i32(v[0])))
	audio.source(&app.audio, t.pcm, nil, 1)
	app.audio.vocal_vol = clamp(20000 / f32(peak), 0.5, 12)
	audio.play_once(&app.audio, i64(part.first) * dsp.HOP, i64(part.last) * dsp.HOP)
}

// compare_plot: the singer as a band, me as a line that's green where it's right. kind: 0-2 F1-F3, 3 pitch. Point at it
// to read the values there.
compare_plot :: proc(ref, mine: ^song.Track, kind: int, box: Rect, title: string) {
	value :: proc(p: song.Point, kind: int) -> f32 {return p.midi / 12 if kind == 3 else math.log2(p.forms[kind])}
	label :: proc(p: song.Point, kind: int) -> string {
		return note_name(440 * math.pow(2, (p.midi - 69) / 12)) if kind == 3 else fmt.tprintf("%.0f Hz", p.forms[kind])
	}
	fill(box, PANEL)
	border(box, EDGE)
	r := Rect{box.x + 58, box.y + 26, box.w - 70, box.h - 34}
	text(title, box.x + 12, box.y + 14, 14, FCOL[kind] if kind < 3 else INK)

	room: f32 = 0.4 / 12 if kind == 3 else 0.14 // octaves: 10%
	lo, hi: f32 = 1000, -1000
	for p in ref.points do if p.ok do lo, hi = min(lo, value(p, kind)), max(hi, value(p, kind))
	if hi < lo do return
	if mine != nil {
		a, b := lo - 0.5, hi + 0.5
		for p in mine.points do if p.ok do lo, hi = min(lo, max(value(p, kind), a)), max(hi, min(value(p, kind), b))
	}
	lo, hi = lo - 1.5 * room, hi + 1.5 * room
	y_of :: proc(r: Rect, v, lo, hi: f32) -> f32 {return r.y + r.h * (1 - (v - lo) / (hi - lo))}

	if kind < 3 {
		gap: f32 = 100 if kind == 0 else 250
		last: f32 = 1e9
		for f := gap; f < 4000; f += gap {
			y := y_of(r, math.log2(f), lo, hi)
			if y < r.y || y > r.y + r.h || last - y < 16 do continue
			fill({r.x, y, r.w, 1}, GRID)
			text(fmt.tprintf("%.0f", f), r.x - 8, y, 11, DIM, .Right)
			last = y
		}
	} else do for m := math.ceil(lo * 12); m <= hi * 12; m += 1 {
		y := y_of(r, m / 12, lo, hi)
		fill({r.x, y, r.w, 1}, GRID)
		text(fmt.tprintf("%s%d", NOTES[int(m) %% 12], int(m) / 12 - 1), r.x - 8, y, 11, DIM, .Right)
	}

	clip(r)
	step := r.w / (song.POINTS - 1)
	for p, i in ref.points do if i > 0 && p.ok && ref.points[i - 1].ok {
		a, b := value(ref.points[i - 1], kind), value(p, kind)
		x := r.x + f32(i - 1) * step
		fill({x, y_of(r, (a + b) / 2 + room, lo, hi), step, r.h * 2 * room / (hi - lo)}, {1, .69, .125, .2})
		line({x, y_of(r, a, lo, hi)}, {x + step, y_of(r, b, lo, hi)}, 1.5, {1, .69, .125, .8})
	}
	if mine != nil do for p, i in mine.points do if i > 0 && p.ok && mine.points[i - 1].ok {
		a, b := value(mine.points[i - 1], kind), value(p, kind)
		c := DIM
		if t := ref.points[i]; t.ok do c = grade_colour(abs(b - value(t, kind)) / room)
		x := r.x + f32(i - 1) * step
		line({x, y_of(r, a, lo, hi)}, {x + step, y_of(r, b, lo, hi)}, 3.5, c)
	}
	unclip()

	// the values where the mouse is: on every plot at once, since they share the time axis
	m := Vec{f32(ui.mouse_pos.x), f32(ui.mouse_pos.y)}
	i := clamp(int((m.x - r.x) / step + 0.5), 0, song.POINTS - 1)
	if m.x < r.x || m.x > r.x + r.w || m.y < 294 do return
	fill({r.x + f32(i) * step, r.y, 1, r.h}, {1, 1, 1, .5})
	if p := ref.points[i]; p.ok do text(fmt.tprintf("singer %s", label(p, kind)), box.x + box.w - 150, box.y + 14, 14, AMBER, .Right)
	if mine != nil && mine.points[i].ok do text(fmt.tprintf("you %s", label(mine.points[i], kind)), box.x + box.w - 12, box.y + 14, 14, INK, .Right)
}

vowel_path :: proc(t: ^song.Track, r: Rect, c: Color, width: f32) {
	end: Vec
	for p, i in t.points {
		if !p.ok do continue
		end = vowel_pos(r, p.forms[0], p.forms[1])
		if i > 0 && t.points[i - 1].ok {
			q := t.points[i - 1].forms
			line(vowel_pos(r, q[0], q[1]), end, width, {c.r, c.g, c.b, .75})
		}
	}
	if end != {} do disc(end, width + 3, c)
}

// block_strip: the song around the block; drag its edges.
block_strip :: proc(d: ^Drill, r: Rect) {
	s := app.game.song
	SPAN :: 400 // frames
	w := s.words[d.word]
	start := (w.first + w.last - SPAN) / 2
	x_of :: proc(r: Rect, start, frame: int) -> f32 {return r.x + f32(frame - start) / SPAN * r.w}
	fill(r, PANEL)
	clip(r)
	for i in max(start, 0) ..< min(start + SPAN, len(s.frames)) {
		f := s.frames[i]
		h := clamp((f.level + 55) / 50, 0, 1) * (r.h - 22)
		fill({x_of(r, start, i), r.y + r.h - h, r.w / SPAN + 0.5, h}, {.31, .784, 1, .45} if f.voiced else {.5, .5, .5, .3})
	}
	a, b := x_of(r, start, d.first), x_of(r, start, d.last)
	fill({a, r.y, b - a, r.h}, {1, .69, .125, .18})
	fill({a - 1, r.y, 3, r.h}, AMBER)
	fill({b - 1, r.y, 3, r.h}, AMBER)
	for v, i in s.words do if v.last > start && v.first < start + SPAN do text(v.text, x_of(r, start, v.first) + 4, r.y + 10, 13, INK if i == d.word else DIM)
	unclip()
	border(r, EDGE)

	m := Vec{f32(ui.mouse_pos.x), f32(ui.mouse_pos.y)}
	if .LEFT in ui.mouse_pressed_bits && inside(r, m) && d.phase == .Idle {
		if abs(m.x - a) < 10 do d.drag = 1
		if abs(m.x - b) < 10 && abs(m.x - b) < abs(m.x - a) do d.drag = 2
	}
	if d.drag == 0 do return
	frame := clamp(start + int((m.x - r.x) / r.w * SPAN), 0, len(s.frames))
	if d.drag == 1 do d.first = min(frame, d.last - 8)
	else do d.last = max(frame, d.first + 8)
	if .LEFT not_in ui.mouse_down_bits {
		d.drag = 0
		hold_stop()
		split(d)
	}
}

// drill_check (headless): practises a word with the singer's own voice as the mic, through the whole recording path.
drill_check :: proc(args: []string) {
	game_open(args[1])
	for !game_ready(&app.game) {
		if app.game.song.failed {
			fmt.eprintln("Can't read that song")
			return
		}
		time.sleep(5 * time.Millisecond)
	}
	words := app.game.song.words
	n, _ := strconv.parse_int(args[2])
	sung := n
	if len(args) > 3 do sung, _ = strconv.parse_int(args[3])
	drill_open(n)
	d := &app.drill
	drill_sing(d, 0)
	w := words[sung]
	sung_pcm := app.game.song.vocal[w.first * dsp.HOP:w.last * dsp.HOP]
	for at := -30 * dsp.HOP; d.phase == .Sing; at += dsp.HOP {
		hop: [dsp.HOP]f32
		for &v, i in hop do if k := at + i; k >= 0 && k < len(sung_pcm) do v = (f32(sung_pcm[k][0]) + f32(sung_pcm[k][1])) / 65536
		hear(hop[:], -1)
	}
	mu.input_mouse_move(&ui, 560, 500)
	d.shown, d.sel = 0, len(d.sounds) - 1 // for the picture: the oldest take
	fmt.printfln("%s sung as %s: %d sounds. %s", words[n].text, words[sung].text, len(d.sounds), d.msg)
	if len(args) > 4 && args[4] == "mouth" { // and the estimated mouth for the shown sound
		d.mouth = true
		anatomy_start(d, &d.takes[d.shown])
		for !intrinsics.atomic_load(&d.anat.done) do time.sleep(20 * time.Millisecond)
		for who in 0 ..< 2 {
			tr := model_track(&d.anat, who, who == 0 ? &d.refs[d.sel] : &d.takes[d.shown].parts[d.sel].track)
			x := voice.render_track(&tr, context.temp_allocator)
			path := fmt.tprintf("build/model_%s.wav", who == 0 ? "singer" : "you")
			if voice.write_wav(path, x) do fmt.printfln("  wrote %s (%.2f s)", path, f64(len(x)) / voice.RATE)
		}
		fmt.printfln("  tract length from F3: singer %.3f (F3 %.0f), you %.3f (%.0f) times the lyric tenor's", d.anat.scale[0], d.anat.f3[0], d.anat.scale[1], d.anat.f3[1])
		parts := [3]string{"start", "middle", "end"}
		for who in 0 ..< 2 do for k in 0 ..< 3 do if d.anat.ok[who][k] {
			g := d.anat.g[who][k]
			fmt.printfln("  %s %s: vowel %s (F %.0f %.0f %.0f)", who == 0 ? "singer" : "you   ", parts[k], vowel_name(d.anat.vowel[who][k]), d.anat.want[who][k][0], d.anat.want[who][k][1], d.anat.want[who][k][2])
			fmt.printfln("  %s %s: tongue %+.2f height %.2f jaw %.2f lips %.2f round %.2f larynx %+.2f%s", who == 0 ? "singer" : "you   ", parts[k], g.tongue_pos, g.tongue_height, g.jaw, g.lip_open, g.lip_round, g.larynx, k == 1 && d.anat.folds[who] ? fmt.tprintf("  folds: weight %.2f closure %.2f twang %.2f", g.ta, g.adduction, g.twang) : "")
		}
	}
	for t in d.takes {
		fmt.printfln("take %d: vowels %.0f%%, pitch %.0f%%", t.number, t.vowel * 100, t.pitch * 100)
		for &p, i in t.parts {
			what, hint := advice(&p, &d.refs[i])
			fmt.printfln("   %s: %s %s", sound_name(&d.refs[i]), what, hint)
		}
	}
}
