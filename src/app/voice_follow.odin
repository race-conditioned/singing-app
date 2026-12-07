package app

// Following a voice live on the Voice screen: while the song plays (or while I sing into the mic), a worker
// thread keeps fitting the mouth and throat to the formants being heard, 30-40 times a second, each fit starting
// from the last, and the airway, tube and vowel chart show the result. Only the mouth, tongue, jaw, lips and larynx
// follow: fitting the folds and distortion takes seconds per piece (see "Model the phrase" for those).

import "../audio"
import "../dsp"
import "../voice"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"

Follow_Mode :: enum {Off, Song, Mic}

Follower :: struct {
	lock:     sync.Mutex,
	running:  bool, // atomic
	body:     voice.Body,
	want:     [3]f64, // formants heard, under lock
	voiced:   bool,
	seq:      int, // bumped with each new frame
	g:        voice.Gesture, // the latest fit, under lock
	err:      f64,
	fits:     int, // atomic: fits made, for the rate shown
	worker:   ^thread.Thread,
}

fol: Follower

// follow_start: begin following the song or the mic, with the tract length set from that voice's F3.
follow_start :: proc(l: ^Lab, mode: Follow_Mode) {
	follow_stop(l)
	if mode == .Song && !app.game.set_up {
		l.msg = "Open a song first (Songs)."
		return
	}
	body := l.body
	if mode == .Song {
		f3s := make([dynamic]f64, context.temp_allocator)
		for f in app.game.song.frames do if f.voiced && f.forms[2] > 0 do append(&f3s, f64(f.forms[2]))
		if len(f3s) > 20 {
			slice.sort(f3s[:])
			sum: f64
			for v in f3s[len(f3s) / 4:3 * len(f3s) / 4] do sum += v
			body, _ = voice.body_for_f3(l.body, sum / f64(3 * len(f3s) / 4 - len(f3s) / 4))
		}
	}
	fol.body = body
	if mode == .Song do song_fit_start(l.body) // the whole song, ahead of time: no lag once it's in
	fol.g = l.g
	fol.seq = 0
	l.follow = mode
	l.follow_g = l.g
	l.sounding = false
	l.msg = ""
	if !app.audio.running do toggle_mic()
	if mode == .Song {
		use_song()
		app.audio.vocal_vol, app.audio.backing_vol = 1, l.follow_band ? 0.7 : 0
		if !app.audio.playing do play_pause()
	}
	intrinsics.atomic_store(&fol.running, true)
	fol.worker = thread.create_and_start_with_poly_data(&fol, follow_work)
}

follow_stop :: proc(l: ^Lab) {
	// Keep what was being shown: the dials take the followed mouth and larynx, and the pitch, so stopping on a
	// note leaves its shape to play with.
	if l.follow != .Off && !l.prac.live {
		for d in voice.VOWEL_DIALS do voice.dial(&l.g, d)^ = voice.dial(&l.follow_g, d)^
		if l.follow_f0 > 0 {l.pitch = l.follow_f0; l.free_pitch = false}
		if l.follow == .Song && l.body != fol.body {l.body = fol.body; l.reset += 1}
	}
	if fol.worker != nil {
		intrinsics.atomic_store(&fol.running, false)
		thread.join(fol.worker)
		thread.destroy(fol.worker)
		fol.worker = nil
	}
	if l.follow == .Song && app.audio.playing do audio.hold(&app.audio)
	l.follow = .Off
}

follow_work :: proc(f: ^Follower) {
	// Every IPA vowel's formants on this body: when the fit falls behind a fast change, it restarts from the
	// nearest one instead of crawling across.
	hz: [len(voice.IPA)][3]f64
	for &v, i in voice.IPA {
		g := v.g
		hz[i] = voice.formants(&f.body, &g)
	}
	done := -1
	last: voice.Gesture
	sync.lock(&f.lock)
	last = f.g
	sync.unlock(&f.lock)
	for intrinsics.atomic_load(&f.running) {
		sync.lock(&f.lock)
		want, voiced, seq := f.want, f.voiced, f.seq
		sync.unlock(&f.lock)
		if seq == done || !voiced || want[0] <= 0 || want[1] <= 0 {
			time.sleep(2 * time.Millisecond)
			continue
		}
		done = seq
		if want[2] <= want[1] do want[2] = want[1] * 1.4
		g, e := voice.fit_next(&f.body, want, last, 0.01, 40)
		if e > 0.012 {
			b, _, _ := voice.nearest_vowel(hz[:], want)
			if b >= 0 {
				g2, e2 := voice.fit_next(&f.body, want, voice.with_vowel(last, b), 0, 70)
				if e2 < e do g, e = g2, e2
			}
		}
		last = g
		sync.lock(&f.lock)
		f.g, f.err = g, e
		sync.unlock(&f.lock)
		intrinsics.atomic_add(&f.fits, 1)
		free_all(context.temp_allocator)
	}
}

// follow_frame: what's being heard now, from the song's analysis at the play position or from the mic.
follow_frame :: proc(l: ^Lab) -> dsp.Frame {
	if l.follow == .Mic do return app.live.a.frame
	fr := app.game.song.frames
	i := int(audio.position(&app.audio) / dsp.HOP)
	if i < 0 || i >= len(fr) do return {}
	return fr[i]
}

// follow_update: once a frame on the UI thread: hand the worker the latest formants, and ease the gesture shown
// towards its latest fit. Returns the gesture to draw and the pitch heard.
follow_update :: proc(l: ^Lab, dt: f32) -> (g: voice.Gesture, f0: f64, voiced: bool) {
	// The song fitted ahead of time: the dials at the moment being heard (the play position less the time the
	// sound takes to reach the speakers), folds and all where they're done.
	if l.follow == .Song {
		heard_at := f64(audio.position(&app.audio)) / dsp.SR - f64(app.live.set.latency_ms) / 2000
		if fg, ok := song_fit_at(max(heard_at, 0)); ok {
			fr := app.game.song.frames
			i := clamp(int(heard_at / 0.01), 0, len(fr) - 1)
			f := fr[i] if len(fr) > 0 else dsp.Frame{}
			l.follow_g = fg
			l.follow_full = true
			l.follow_heard = {f64(f.forms[0]), f64(f.forms[1]), f64(f.forms[2])}
			if f.voiced && f.f0 > 0 do l.follow_f0 = f64(f.f0)
			return fg, f.voiced ? f64(f.f0) : 0, f.voiced
		}
	}
	l.follow_full = false
	f := follow_frame(l)
	sync.lock(&fol.lock)
	fol.want = {f64(f.forms[0]), f64(f.forms[1]), f64(f.forms[2])}
	fol.voiced = f.voiced
	fol.seq += 1
	fit := fol.g
	sync.unlock(&fol.lock)
	// Ease over ~40 ms, so the drawing moves like a mouth rather than jumping with each fit.
	a := 1 - math.exp(-f64(dt) / 0.04)
	if dt <= 0 do a = 1
	voice.lerp_gesture(&l.follow_g, &fit, a)
	l.follow_heard = fol.want
	if f.voiced && f.f0 > 0 do l.follow_f0 = f64(f.f0)
	return l.follow_g, f.voiced ? f64(f.f0) : 0, f.voiced
}

// follow_bar: the bottom strip while following: play/pause and the song's words around the play position
// (click to jump), or a note for the mic.
follow_bar :: proc(l: ^Lab, r: Rect, dt: f32) {
	fill(r, PANEL);border(r, EDGE)
	x := r.x + 8
	hb :: proc(x: ^f32, y, w: f32) {at(x^, y, w, 24); x^ += w + 6}
	if l.follow == .Song {
		hb(&x, r.y + 6, 90);if button(app.audio.playing ? "Pause" : "Play", app.audio.playing) do play_pause()
		hb(&x, r.y + 6, 96);if button("With band", l.follow_band) {
			l.follow_band = !l.follow_band
			app.audio.backing_vol = l.follow_band ? 0.7 : 0
		}
	}
	if l.follow == .Song {
		busy := intrinsics.atomic_load(&moment.busy)
		hb(&x, r.y + 6, 130);if button(busy ? "Fitting…" : "Take this note", busy) && !busy do moment_start(l)
		mbusy := intrinsics.atomic_load(&matcher.busy)
		hb(&x, r.y + 6, 150);if button(mbusy ? fmt.tprintf("Matching… %.0f%%", 100 * intrinsics.atomic_load(&matcher.progress)) : "Match the sound", mbusy) && !mbusy do match_start(l)
	}
	hb(&x, r.y + 6, 110);if button("Hear model", l.follow_hear) do l.follow_hear = !l.follow_hear
	hb(&x, r.y + 6, 110);if button("Stop following") do follow_stop(l)
	rate := intrinsics.atomic_exchange(&fol.fits, 0)
	l.follow_rate += (f64(rate) / max(f64(dt), 1e-3) - l.follow_rate) * 0.05
	h := l.follow_heard
	status := song_fit_status()
	if l.follow == .Mic || !l.follow_full do status = fmt.tprintf("live fit: %.0f fits/s, mouth and larynx only%s", l.follow_rate, status != "" ? fmt.tprintf("  ·  %s", status) : "")
	text(fmt.tprintf("heard F1 %.0f  F2 %.0f  F3 %.0f Hz  ·  %s", h[0], h[1], h[2], status), x + 8, r.y + 18, 11, DIM)
	if l.follow == .Mic {
		text("Sing: the airway follows your voice.", r.x + 8, r.y + 52, 14, INK)
		return
	}
	// Words within ±4 s of the play position; click one to jump there.
	strip := Rect{r.x + 8, r.y + 38, r.w - 16, r.h - 46}
	fill(strip, Color{0, 0, 0, .25})
	now := f64(audio.position(&app.audio)) / dsp.SR
	W :: 4.0
	x_of :: proc(s: Rect, t, now: f64) -> f32 {return s.x + s.w * f32((t - now + W) / (2 * W))}
	m := mouse_at()
	for w in app.game.song.words {
		t0, t1 := f64(w.first) * 0.01, f64(w.last) * 0.01
		if t1 < now - W || t0 > now + W do continue
		a, b := x_of(strip, t0, now), x_of(strip, t1, now)
		box := Rect{max(a, strip.x), strip.y + 6, min(b, strip.x + strip.w) - max(a, strip.x), strip.h - 12}
		on := now >= t0 && now < t1
		fill(box, on ? AMBER * {1, 1, 1, .35} : Color{1, 1, 1, .06})
		text(w.text, box.x + 4, box.y + box.h / 2, 13, on ? INK : DIM)
	}
	// Click anywhere to jump there; drag to scrub (the song pauses, and the airway shows that moment).
	if holding(l, .Handle, &l.follow_rate, inside(strip, m)) {
		if mouse_pressed() && app.audio.playing do audio.hold(&app.audio)
		if mouse_pressed() do l.strip_anchor = now
		t := l.strip_anchor + f64((m.x - strip.x) / strip.w) * 2 * W - W
		game_seek(f32(max(t, 0)))
	}
	if inside(strip, m) && l.drag == .None do text("click or drag to pick a moment, then Take this note", strip.x + strip.w - 4, strip.y + strip.h - 8, 10, INK, .Right)
	px := x_of(strip, now, now)
	line({px, strip.y}, {px, strip.y + strip.h}, 1.5, INK)
	text(fmt.tprintf("%d:%04.1f", int(now) / 60, math.mod(now, 60)), px + 4, strip.y + 10, 11, INK)
}

// ---- Take this note: the full fit of one moment of the song, loaded onto the dials ----

Moment :: struct {
	busy, done: bool, // atomic
	pcm:        []f32,
	at:         f64, // seconds into the song
	centre:     int, // frame of the moment within pcm
	body:       voice.Body,
	fit:        voice.Phrase_Fit,
	piece:      voice.Piece,
	ok:         bool,
	worker:     ^thread.Thread,
	from, to:   i64, // the stretch, in song samples, for "Hear the original"
}

moment: Moment

MOMENT_HALF :: 0.18 // seconds either side of the play position

// moment_start: pause the song and fit everything about the sound at the play position, on a thread.
moment_start :: proc(l: ^Lab) {
	m := &moment
	if intrinsics.atomic_load(&m.busy) do return
	if app.audio.playing do audio.hold(&app.audio)
	if m.worker != nil {thread.destroy(m.worker); m.worker = nil}
	v := app.game.song.vocal
	pos := audio.position(&app.audio)
	half := i64(MOMENT_HALF * dsp.SR)
	m.from, m.to = clamp(pos - half, 0, i64(len(v))), clamp(pos + half, 0, i64(len(v)))
	if m.to - m.from < half do return
	delete(m.pcm)
	m.pcm = mono(v[m.from:m.to])
	m.at = f64(pos) / dsp.SR
	m.centre = int((pos - m.from) / dsp.HOP)
	m.body = fol.body
	m.ok = false
	intrinsics.atomic_store(&m.done, false)
	intrinsics.atomic_store(&m.busy, true)
	l.msg = "Fitting the note: mouth, folds, distortion…"
	m.worker = thread.create_and_start_with_poly_data(m, proc(m: ^Moment) {
		m.fit = {}
		voice.fit_phrase(m.body, m.pcm, 4, &m.fit, calibrate = false)
		// The piece that covers the moment, or the nearest one.
		best, dist := -1, max(int)
		for p, i in m.fit.pieces {
			d := m.centre < p.from ? p.from - m.centre : (m.centre >= p.to ? m.centre - p.to + 1 : 0)
			if d < dist {best, dist = i, d}
		}
		if best >= 0 {m.piece = m.fit.pieces[best]; m.ok = true}
		intrinsics.atomic_store(&m.done, true)
		intrinsics.atomic_store(&m.busy, false)
	})
}

// moment_poll: when the fit is in, stop following and put the note on the dials.
moment_poll :: proc(l: ^Lab) {
	m := &moment
	if !intrinsics.atomic_load(&m.done) do return
	intrinsics.atomic_store(&m.done, false)
	if !m.ok {
		l.msg = "No sung note there: move to the middle of one."
		return
	}
	follow_stop(l)
	p := m.piece
	g := p.g
	// The breath the fit gave this frame (from its loudness), at least enough to sing.
	k := clamp((p.from + p.to) / 2, 0, len(m.fit.track.keys) - 1)
	lung := max(m.fit.track.keys[k].g.lung_pressure, 1.2)
	if g.growl > 0.5 do lung = max(lung, 2.5)
	g.lung_pressure = lung
	l.g = g
	l.breath = lung
	l.pitch = p.f0
	l.free_pitch = false
	if l.body != m.body {l.body = m.body; l.reset += 1}
	what := p.vowel >= 0 ? fmt.tprintf("%s (by its harmonics)", voice.IPA[p.vowel].sym) : "vowel from formants"
	rough := g.growl > 0.5 ? "rasp and growl" : (g.false_folds > 0.8 ? "rasp" : (g.jitter > 0.15 ? fmt.tprintf("jitter %.2f", g.jitter) : "clean"))
	l.msg = fmt.aprintf("Took the note at %.2f s: %.0f Hz, %s, fold weight %.2f, closure %.2f, %s. Breathe to hear it.", m.at, p.f0, what, g.ta, g.adduction, rough)
	l.has_moment = true
}

// moment_hear: the stretch of the recording that was fitted.
moment_hear :: proc() {
	m := &moment
	if m.to <= m.from do return
	use_song()
	app.audio.vocal_vol, app.audio.backing_vol = 1, 0
	audio.play_once(&app.audio, m.from, m.to)
}

// ---- Match the sound: adjust the dials until the model sounds like the note at the play position ----

Matcher :: struct {
	busy, done: bool, // atomic
	progress:   f64,
	body:       voice.Body,
	f0:         f64,
	want:       voice.Note_Features,
	starts:     [4]voice.Gesture,
	best:       voice.Gesture,
	cost, from_mine: f64,
	got:        voice.Note_Features,
	at:         f64,
	worker:     ^thread.Thread,
}

matcher: Matcher

// match_start: the note at the play position (±0.3 s), matched from my dials, the song's fit there, the nearest
// IPA vowel to what's heard, and a belt.
match_start :: proc(l: ^Lab) {
	m := &matcher
	if intrinsics.atomic_load(&m.busy) do return
	if app.audio.playing do audio.hold(&app.audio)
	if m.worker != nil {thread.destroy(m.worker); m.worker = nil}
	v := app.game.song.vocal
	pos := audio.position(&app.audio)
	half := i64(0.3 * dsp.SR)
	from, to := clamp(pos - half, 0, i64(len(v))), clamp(pos + half, 0, i64(len(v)))
	fr := app.game.song.frames
	f0s := make([dynamic]f64, context.temp_allocator)
	for i in int(from / dsp.HOP) ..< min(int(to / dsp.HOP), len(fr)) do if fr[i].voiced do append(&f0s, f64(fr[i].f0))
	if len(f0s) < 5 || to - from < dsp.FFT_N {
		l.msg = "No held note there: move to the middle of one."
		return
	}
	slice.sort(f0s[:])
	m.f0 = f0s[len(f0s) / 2]
	x := mono(v[from:to])
	defer delete(x)
	ok: bool
	m.want, ok = voice.note_features(x, m.f0)
	if !ok do return
	m.body = fol.body
	m.at = f64(pos) / dsp.SR
	mine := l.g
	mine.lung_pressure = max(l.breath, 0.8)
	m.starts[0] = mine
	if g, have := song_fit_at(m.at); have {
		if g.lung_pressure <= 0 do g.lung_pressure = 1.5
		m.starts[1] = g
	} else do m.starts[1] = voice.sung(.AH, .Mix)
	m.starts[2] = voice.with_vowel(m.starts[1], 26) // ɑ, wide open
	m.starts[2].jaw, m.starts[2].larynx = 1, 0.6
	m.starts[3] = voice.sung(.AH, .Belt)
	intrinsics.atomic_store(&m.progress, 0)
	intrinsics.atomic_store(&m.done, false)
	intrinsics.atomic_store(&m.busy, true)
	l.msg = "Matching the sound (about a minute)…"
	m.worker = thread.create_and_start_with_poly_data(m, proc(m: ^Matcher) {
		mine, _ := voice.render_features(m.body, m.starts[0], m.f0)
		m.from_mine = voice.feature_distance(mine, m.want)
		m.best, m.cost = voice.match_note(m.body, m.f0, m.want, m.starts[:], 600, &m.progress)
		m.got, _ = voice.render_features(m.body, m.best, m.f0)
		intrinsics.atomic_store(&m.done, true)
		intrinsics.atomic_store(&m.busy, false)
	})
}

match_poll :: proc(l: ^Lab) {
	m := &matcher
	if !intrinsics.atomic_load(&m.done) do return
	intrinsics.atomic_store(&m.done, false)
	follow_stop(l)
	l.g = m.best
	l.breath = m.best.lung_pressure
	l.pitch = m.f0
	l.free_pitch = false
	if l.body != m.body {l.body = m.body; l.reset += 1}
	// Name the harmonic furthest off, so it's clear what's still missing.
	worst, wd := 0, 0.0
	for k in 0 ..< voice.MATCH_HARMONICS {
		d := max(m.got.harm[k], -45) - max(m.want.harm[k], -45)
		if abs(d) > abs(wd) do worst, wd = k, d
	}
	l.msg = fmt.aprintf("Matched the note at %.2f s: %.1f dB off (your dials were %.1f). Furthest: harmonic %d (%.0f Hz), %+.0f dB. Breathe to hear it.", m.at, voice.feature_distance(m.got, m.want), m.from_mine, worst + 1, f64(worst + 1) * m.f0, wd)
	moment.from, moment.to = i64((m.at - 0.3) * dsp.SR), i64((m.at + 0.3) * dsp.SR)
	l.has_moment = true
}
