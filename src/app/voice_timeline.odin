package app

// A fitted phrase on the Voice screen: the singer's and my take, each fitted with voice.fit_phrase (mouth every
// 10 ms; folds, twang and distortion per ~120 ms; high notes' vowels by their harmonics), shown as a timeline.
// Click or drag on it to scrub: the voice holds that moment, and every control on the screen then edits the
// track around it. Play plays from there; "Original" plays the recording it was fitted to.

import "../audio"
import "../dsp"
import "../voice"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:reflect"
import "core:thread"

Label :: struct {
	t:     f64,
	sym:   string, // IPA vowel
	harm:  bool, // picked by its harmonics (a high note) rather than read from the formants
	rough: int, // 0 clean, 1 rasp (false folds), 2 growl
}

Phrase_Job :: struct {
	busy, done: bool, // atomic
	have:       [2]bool, // singer, me
	pcm:        [2][]f32,
	orig:       [2][]audio.Stereo,
	fit:        [2]^voice.Phrase_Fit,
	labels:     [2][dynamic]Label,
	body:       voice.Body,
	word:       string,
	worker:     ^thread.Thread,
}

phrase_job: Phrase_Job

mono :: proc(x: []audio.Stereo) -> []f32 {
	out := make([]f32, len(x))
	for v, i in x do out[i] = (f32(v[0]) + f32(v[1])) / 65536
	return out
}

// phrase_start: fit the block the Word screen shows: the singer's, and my shown take if there is one.
phrase_start :: proc(d: ^Drill, take: ^Take, word: string) {
	j := &phrase_job
	if intrinsics.atomic_load(&j.busy) do return
	if j.worker != nil {thread.destroy(j.worker); j.worker = nil}
	for k in 0 ..< 2 {
		delete(j.pcm[k]); delete(j.orig[k]); delete(j.labels[k])
		if j.fit[k] != nil {free(j.fit[k]); j.fit[k] = nil}
		j.pcm[k], j.orig[k], j.have[k] = nil, nil, false
	}
	v := app.game.song.vocal
	from, to := clamp(d.first * dsp.HOP, 0, len(v)), clamp(d.last * dsp.HOP, 0, len(v))
	if to - from < dsp.HOP * 10 do return
	j.orig[0] = make([]audio.Stereo, to - from)
	copy(j.orig[0], v[from:to])
	j.have[0] = true
	if take != nil && len(take.pcm) > 0 {
		j.orig[1] = make([]audio.Stereo, len(take.pcm))
		copy(j.orig[1], take.pcm)
		j.have[1] = true
	}
	for k in 0 ..< 2 do if j.have[k] do j.pcm[k] = mono(j.orig[k])
	j.body = lab_body()
	j.word = word
	intrinsics.atomic_store(&j.done, false)
	intrinsics.atomic_store(&j.busy, true)
	j.worker = thread.create_and_start_with_poly_data(j, proc(j: ^Phrase_Job) {
		for k in 0 ..< 2 do if j.have[k] {
			j.fit[k] = new(voice.Phrase_Fit)
			voice.fit_phrase(j.body, j.pcm[k], 12, j.fit[k])
			j.labels[k] = phrase_labels(j.fit[k])
		}
		intrinsics.atomic_store(&j.done, true)
		intrinsics.atomic_store(&j.busy, false)
	})
}

// phrase_progress: 0 .. 1 over both fits.
phrase_progress :: proc() -> f64 {
	j := &phrase_job
	p, n: f64
	for k in 0 ..< 2 do if j.have[k] {
		n += 1
		if j.fit[k] != nil do p += intrinsics.atomic_load(&j.fit[k].progress)
	}
	return n > 0 ? p / n : 0
}

// phrase_labels: the vowel and roughness of each fitted piece, for the timeline.
phrase_labels :: proc(f: ^voice.Phrase_Fit) -> (out: [dynamic]Label) {
	hz: [len(voice.IPA)][3]f64
	for &v, i in voice.IPA {
		g := v.g
		hz[i] = voice.formants(&f.body, &g)
	}
	for p in f.pieces {
		mid := (p.from + p.to) / 2
		l := Label{t = f64(mid) * 0.01}
		if p.vowel >= 0 {
			l.sym, l.harm = voice.IPA[p.vowel].sym, true
		} else {
			b, _, _ := voice.nearest_vowel(hz[:], f.heard[mid].forms)
			if b >= 0 do l.sym = voice.IPA[b].sym
		}
		l.rough = p.g.growl > 0.5 ? 2 : (p.g.false_folds > 0.8 ? 1 : 0)
		append(&out, l)
	}
	return
}

// phrase_poll: when the fits are in, put them on the Voice screen and go there.
phrase_poll :: proc() {
	j := &phrase_job
	if !intrinsics.atomic_load(&j.done) do return
	intrinsics.atomic_store(&j.done, false)
	lab_open()
	l := lab
	for k in 0 ..< 2 {
		delete(l.tracks[k].keys)
		l.tracks[k] = {}
		l.has[k] = j.have[k] && j.fit[k] != nil
		if l.has[k] {
			l.tracks[k] = j.fit[k].track
			l.tracks[k].keys = clone_keys(j.fit[k].track.keys[:])
		}
	}
	l.timeline = true
	l.phrase_word = j.word
	l.phrase_on = false // nothing of the old phrase to keep
	l.edited = false
	lab_show(l, 0)
	app.screen = .Voice
}

clone_keys :: proc(k: []voice.Key) -> [dynamic]voice.Key {
	out := make([dynamic]voice.Key, len(k))
	copy(out[:], k)
	return out
}

// lab_show: make the singer's (0) or my (1) fitted track the one heard and edited, scrubbed to its start.
lab_show :: proc(l: ^Lab, who: int) {
	if !l.has[who] do return
	if l.phrase_on && l.has[l.who] { 	// keep the edits made to the one shown
		delete(l.tracks[l.who].keys)
		l.tracks[l.who].keys = clone_keys(l.track.keys[:])
	}
	l.who = who
	delete(l.track.keys)
	l.track = l.tracks[who]
	l.track.keys = clone_keys(l.tracks[who].keys[:]) // the shown track owns its keys; recording over it is safe
	l.phrase_on = true
	l.body = l.track.body
	l.reset += 1
	l.playing = false
	scrub_to(l, 0.05)
}

scrub_to :: proc(l: ^Lab, t: f64) {
	if len(l.track.keys) == 0 do return
	l.scrub = true
	l.scrub_t = clamp(t, 0, voice.length(&l.track))
	g, p := voice.at(&l.track, l.scrub_t)
	if g.lung_pressure > 0 do l.breath = g.lung_pressure
	g.lung_pressure = l.g.lung_pressure
	l.g = g
	if p > 0 do l.pitch = p
	l.free_pitch = p <= 0
	l.paused_g, l.paused_pitch = l.g, l.pitch
}

// scrub_edit: while scrubbed to a moment, any change to the dials (from any control) is written into the track
// around it, fading out over EDIT_SPAN either side.
EDIT_SPAN :: 0.12
scrub_edit :: proc(l: ^Lab) {
	if !l.scrub || l.playing || len(l.track.keys) == 0 do return
	N :: size_of(voice.Gesture) / size_of(f64)
	now := transmute([N]f64)l.g
	was := transmute([N]f64)l.paused_g
	// Breath while scrubbed is the Breathe button's, not an edit.
	lung := offset_of(voice.Gesture, lung_pressure) / size_of(f64)
	now[lung], was[lung] = 0, 0
	delta := now - was
	ratio := l.paused_pitch > 0 && l.pitch > 0 ? l.pitch / l.paused_pitch : 1
	if delta == {} && ratio == 1 do return
	for &k in l.track.keys {
		w := abs(k.t - l.scrub_t) / EDIT_SPAN
		if w >= 1 do continue
		f := 0.5 + 0.5 * math.cos(math.PI * w)
		kg := transmute([N]f64)k.g
		kg += delta * f
		k.g = transmute(voice.Gesture)kg
		if k.pitch > 0 do k.pitch *= math.pow(ratio, f)
	}
	l.paused_g, l.paused_pitch = l.g, l.pitch
	l.edited = true
}

// dial_name: the Gesture field at this offset.
dial_name :: proc(off: uintptr) -> string {
	for f in reflect.struct_fields_zipped(voice.Gesture) do if f.offset == off do return f.name
	return ""
}

// timeline_draw: the fitted phrase. Lanes: vowels (starred: read from the harmonics of a high note) and roughness;
// pitch; breath; and the dial last touched.
timeline_draw :: proc(l: ^Lab, r: Rect) {
	fill(r, PANEL);border(r, EDGE)
	tr := &l.track
	T := max(voice.length(tr), 0.1)
	// Header: whose, and the original.
	x := r.x + 8
	hdr :: proc(x: ^f32, y, w: f32) {at(x^, y, w, 22); x^ += w + 6}
	text(l.phrase_on ? fmt.tprintf("PHRASE  %s", l.phrase_word) : "TAKE", x, r.y + 13, 12, DIM)
	x += 150
	if l.has[0] {hdr(&x, r.y + 2, 70);if button("Singer", l.phrase_on && l.who == 0) do lab_show(l, 0)}
	if l.has[1] {hdr(&x, r.y + 2, 70);if button("You", l.phrase_on && l.who == 1) do lab_show(l, 1)}
	hdr(&x, r.y + 2, 120)
	if button("Original audio") && l.phrase_on {
		o := phrase_job.orig[l.who]
		if len(o) > 0 {
			audio.source(&app.audio, o, nil, 1)
			app.audio.vocal_vol, app.audio.backing_vol = 1, 0
			audio.play_once(&app.audio, 0, i64(len(o)))
		}
	}
	hdr(&x, r.y + 2, 110);if button("Keyboard") do l.timeline = false
	t_now := l.scrub_t
	if l.playing do t_now = f64(intrinsics.atomic_load(&l.clock) - l.play_t0) / voice.RATE
	text(fmt.tprintf("%.2f / %.2f s%s", t_now, T, l.edited ? "  · edited" : ""), r.x + r.w - 10, r.y + 13, 12, DIM, .Right)

	plot := Rect{r.x + 8, r.y + 46, r.w - 16, r.h - 54}
	x_of :: proc(p: Rect, t, T: f64) -> f32 {return p.x + p.w * f32(t / T)}
	// Vowel and roughness lane.
	labels := phrase_job.labels[l.who][:] if l.phrase_on && l.has[l.who] else nil
	last_x: f32 = -100
	for lb in labels {
		lx := x_of(plot, lb.t, T)
		if lb.rough > 0 do fill({lx - plot.w * f32(0.06 / T), plot.y - 18, plot.w * f32(0.12 / T), 4}, lb.rough == 2 ? RED : AMBER)
		if lx - last_x < 18 do continue
		text(lb.harm ? fmt.tprintf("%s*", lb.sym) : lb.sym, lx, plot.y - 8, 13, lb.harm ? AMBER : INK, .Centre)
		last_x = lx
	}
	fill(plot, Color{0, 0, 0, .25})
	// Breath, as a shaded floor.
	N := int(plot.w / 2)
	prev_b, prev_p, prev_d: Vec
	for i in 0 ..= N {
		t := T * f64(i) / f64(N)
		g, p := voice.at(tr, t)
		px := plot.x + plot.w * f32(i) / f32(N)
		bh := plot.h * 0.35 * f32(clamp(g.lung_pressure / 4, 0, 1))
		fill({px, plot.y + plot.h - bh, plot.w / f32(N) + 0.5, bh}, CYAN * {1, 1, 1, .15})
		if p > 0 {
			py := plot.y + plot.h * (1 - f32(math.ln(p / 70) / math.ln(1100.0 / 70)))
			pp := Vec{px, py}
			if i > 0 && prev_p.y != 0 do line(prev_p, pp, 1.5, AMBER)
			prev_p = pp
		} else do prev_p = {}
		if l.sel_dial >= 0 {
			v := (transmute([size_of(voice.Gesture) / 8]f64)g)[l.sel_dial / 8]
			dp := Vec{px, plot.y + plot.h * (1 - f32(clamp((v + 1) / 2, 0, 1)))}
			if i > 0 do line(prev_d, dp, 1.2, TONGUE)
			prev_d = dp
		}
		_ = prev_b
	}
	text("pitch", plot.x + 4, plot.y + 8, 10, AMBER)
	text("breath", plot.x + 4, plot.y + plot.h - 8, 10, CYAN)
	if l.sel_dial >= 0 do text(fmt.tprintf("%s (−1 .. 1)", dial_name(uintptr(l.sel_dial))), plot.x + 48, plot.y + 8, 10, TONGUE)
	// Playhead.
	hx := x_of(plot, t_now, T)
	line({hx, plot.y - 20}, {hx, plot.y + plot.h}, 1.5, INK)
	// Scrub.
	m := mouse_at()
	if holding(l, .Handle, &l.scrub_t, inside(plot, m)) {
		if l.playing do l.playing = false
		scrub_to(l, f64((m.x - plot.x) / plot.w) * T)
		if !l.sounding {l.sounding = true; l.held_by = .Mouse}
	} else if l.held_by == .Mouse && l.sounding && !mouse_down() do l.sounding = false
	if inside(plot, m) && l.drag == .None do text("drag to scrub · let go and turn any control to edit this moment · Play plays from here", plot.x + plot.w, plot.y + 8, 10, INK, .Right)
}
