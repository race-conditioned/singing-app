package app

// Train, shape: one of my own held notes, sustained, with its resonances to drag. The take is broken into its
// harmonics (their pitch and strength every 10 ms) and played back from those, looping, so it is my voice and my
// vibrato. Moving a resonance changes each harmonic's strength by what that resonance would add at its new place
// and take away at its old one; nothing else about the sound is touched. For hearing what each resonance does.

import "../audio"
import "../dsp"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:strings"
import mu "vendor:microui"

SHAPE_K :: 40

Shape_Frame :: struct {
	f0:  f32,
	amp: [SHAPE_K]f32,
}

Shaper :: struct {
	frames:  [dynamic]Shape_Frame,
	on:      bool, // atomic: sounding
	old, new: [3]f32, // the resonances as sung, and as dragged
	tilt:    f32, // dB per octave added above 1 kHz: what singing louder does to the upper harmonics
	bypass:  bool, // play it as sung
	norm:    f32,
	// the reference singer on the same note, sustained the same way, to hear one then the other
	his:     [dynamic]Shape_Frame,
	his_norm: f32,
	his_med: [SHAPE_K]f32,
	his_note: int,
	play_his: bool,
	match:   f32, // 0 .. 1: each of my harmonics moved this far towards his level
	// audio thread
	pos, dir: f64,
	phase:   [SHAPE_K]f64,
	a:       [SHAPE_K]f32,
	// UI
	file:    string,
	note:    int,
	drag:    int,
	med:     [SHAPE_K]f32, // each harmonic's middle amplitude
	f0:      f32,
}

shape_stop :: proc(t: ^Train) {
	if !intrinsics.atomic_load(&t.shape.on) do return
	intrinsics.atomic_store(&t.shape.on, false)
	audio.hold(&app.audio)
}

// shape_gain: what the changes do to a partial at f, as a factor.
shape_gain :: proc(s: ^Shaper, f: f32, k := -1) -> f32 {
	if s.bypass do return 1
	db := dsp.formant_move_db(s.old, s.new, f)
	if f > 1000 do db += s.tilt * math.log2(f / 1000)
	if s.match > 0 && k >= 0 && s.his_med[0] > 0 && s.med[k] > 0 && s.his_med[k] > 0 {
		// against the second harmonic, the strongest for both of us on these notes
		mine := s.med[k] / max(s.med[1], 1e-9)
		his := s.his_med[k] / max(s.his_med[1], 1e-9)
		db += s.match * 20 * math.log10(his / mine)
	}
	return math.pow(10, clamp(db, -40, 40) / 20)
}

// shape_synth: the audio thread.
shape_synth :: proc(s: ^Shaper, out: []f32) {
	frames := s.play_his ? s.his[:] : s.frames[:]
	norm := s.play_his ? s.his_norm : s.norm
	n := len(frames)
	if n < 4 do return
	if s.dir == 0 do s.dir = 1
	BLOCK :: 32
	target: [SHAPE_K]f32
	f0: f32
	for &v, i in out {
		if i % BLOCK == 0 {
			// to and fro through the take, so the loop has no seam
			s.pos += s.dir * BLOCK / f64(dsp.HOP)
			if s.pos >= f64(n - 1) {s.pos = max(f64(n - 1) - 0.001, 0); s.dir = -1}
			if s.pos <= 0 {s.pos = 0; s.dir = 1}
			j := int(s.pos)
			u := f32(s.pos - f64(j))
			a, b := &frames[j], &frames[min(j + 1, n - 1)]
			f0 = a.f0 + (b.f0 - a.f0) * u
			for k in 0 ..< SHAPE_K {
				f := f0 * f32(k + 1)
				target[k] = f < 10000 ? (a.amp[k] + (b.amp[k] - a.amp[k]) * u) * (s.play_his ? 1 : shape_gain(s, f, k)) * norm : 0
			}
		}
		sum: f32
		for k in 0 ..< SHAPE_K {
			s.a[k] += (target[k] - s.a[k]) * 0.004
			if s.a[k] < 1e-6 do continue
			s.phase[k] += f64(f0) * f64(k + 1) / dsp.SR
			s.phase[k] -= math.floor(s.phase[k])
			sum += s.a[k] * math.sin(f32(s.phase[k]) * math.TAU)
		}
		v = sum
	}
}

// shape_load: a recording of one held note, broken into harmonics.
shape_load :: proc(t: ^Train, path, name: string, note: int) -> bool {
	s := &t.shape
	shape_stop(t)
	train_stop_play()
	if !take_analyse(t, path) do return false
	// the pitch asked for is known near enough: put back frames read an octave off, then keep the held part
	ms := make([dynamic]f32, context.temp_allocator)
	for k in t.tk do if k.voiced do append(&ms, k.midi)
	if len(ms) < 80 do return false
	centre := note
	if centre == 0 do centre = int(math.round(median(ms[:])))
	note_fold(t, centre)
	clear(&ms)
	for k in t.tk do if k.voiced do append(&ms, k.midi)
	mid := median(ms[:])
	first, last := -1, -1
	for k, i in t.tk do if k.voiced && abs(k.midi - mid) < 1.5 {
		if first < 0 do first = i
		last = i
	}
	first += 30;last -= 10 // past the onset, before the release
	if last - first < 60 do return false
	clear(&s.frames)
	f1s, f2s, f3s := make([dynamic]f32, context.temp_allocator), make([dynamic]f32, context.temp_allocator), make([dynamic]f32, context.temp_allocator)
	peak: f32
	for i in first ..= last {
		k := t.tk[i]
		end := (i + 1) * dsp.HOP
		if !k.voiced || abs(k.midi - mid) > 1.5 || end < dsp.Q_N || end > len(t.x) do continue
		fr: Shape_Frame
		fr.f0 = f32(midi_hz(f64(k.midi)))
		dsp.harmonic_amps(&t.q, t.x[end - dsp.Q_N:end], fr.f0, fr.amp[:])
		sum: f32
		for a in fr.amp do sum += a
		peak = max(peak, sum)
		append(&s.frames, fr)
		if k.f1 > 0 && k.f2 > 0 && k.f3 > 0 {
			append(&f1s, k.f1);append(&f2s, k.f2);append(&f3s, k.f3)
		}
	}
	if len(s.frames) < 50 do return false
	s.norm = 0.35 / max(peak, 1e-6)
	s.old = {650, 1200, 2600}
	if len(f1s) > 10 do s.old = {median(f1s[:]), median(f2s[:]), median(f3s[:])}
	s.new = s.old
	s.tilt = 0
	s.bypass = false
	col := make([]f32, len(s.frames), context.temp_allocator)
	for k in 0 ..< SHAPE_K {
		for fr, i in s.frames do col[i] = fr.amp[k]
		s.med[k] = median(col)
	}
	for fr, i in s.frames do col[i] = fr.f0
	s.f0 = median(col)
	s.file = strings.clone(name)
	s.note = int(math.round(mid))
	s.pos, s.dir = 0, 1
	s.drag = -1
	s.match = 0
	s.play_his = false
	shape_his(t)
	clear(&t.x)
	clear(&t.tk)
	t.have = false
	return true
}

// shape_his: the reference singer's clip for this note (or the nearest with one), as frames.
shape_his :: proc(t: ^Train) {
	s := &t.shape
	clear(&s.his)
	s.his_med = {}
	ref, ok := find_ref(s.note)
	if !ok do return
	if !take_analyse(t, fmt.tprintf("%s/ref/radke_%d.wav", train_dir(), ref.midi)) do return
	note_fold(t, ref.midi)
	peak: f32
	run := 0
	for k, i in t.tk {
		end := (i + 1) * dsp.HOP
		run = k.voiced && abs(k.midi - f32(ref.midi)) < 1.2 ? run + 1 : 0
		if run < 8 || end < dsp.Q_N || end > len(t.x) do continue // past each piece's onset
		fr: Shape_Frame
		fr.f0 = f32(midi_hz(f64(k.midi)))
		dsp.harmonic_amps(&t.q, t.x[end - dsp.Q_N:end], fr.f0, fr.amp[:])
		sum: f32
		for a in fr.amp do sum += a
		peak = max(peak, sum)
		append(&s.his, fr)
	}
	if len(s.his) < 20 {
		clear(&s.his)
		return
	}
	s.his_norm = 0.35 / max(peak, 1e-6)
	s.his_note = ref.midi
	col := make([]f32, len(s.his), context.temp_allocator)
	for k in 0 ..< SHAPE_K {
		for fr, i in s.his do col[i] = fr.amp[k]
		s.his_med[k] = median(col)
	}
}

// his_formants: the reference singer's open-vowel resonances on a note (0 if none near).
his_formants :: proc(midi: int) -> (f1, f2: f32) {
	switch midi {
	case 59, 60, 61: return 740, 1311
	case 62: return 655, 1444
	case 63: return 655, 1530
	case 64, 65, 66: return 710, 1388
	case 67: return 783, 1525
	case 68, 69: return 835, 1404
	}
	return
}

// shape_share: a band's share of the sound as it is now set, dB.
shape_share :: proc(s: ^Shaper, lo, hi: f32, sung := false) -> f32 {
	band, total: f32
	for a, k in s.med {
		f := s.f0 * f32(k + 1)
		g := sung ? 1 : shape_gain(s, f, k)
		p := a * a * g * g
		total += p
		if f >= lo && f < hi do band += p
	}
	return 10 * math.log10(band / max(total, 1e-20) + 1e-12)
}

shape_toggle :: proc(t: ^Train) {
	s := &t.shape
	if intrinsics.atomic_load(&s.on) do shape_stop(t)
	else if len(s.frames) > 0 {
		train_stop_play()
		intrinsics.atomic_store(&s.on, true)
	}
}

shape_draw :: proc(t: ^Train, body: Rect) {
	s := &t.shape
	f := &t.find
	if !f.scanned do find_scan(f)
	SIDE :: 360
	main := Rect{body.x, body.y, body.w - SIDE - GAP, body.h}
	side := Rect{main.x + main.w + GAP, body.y, SIDE, body.h}
	fill(main, PANEL);border(main, EDGE)
	fill(side, PANEL);border(side, EDGE)
	mu.push_id(&ui, "shape")
	defer mu.pop_id(&ui)

	// the takes to choose from: kept on the Find page, and the held notes
	sy := side.y + 20
	text("Your takes", side.x + 14, sy, 13, DIM)
	sy += 16
	row :: proc(t: ^Train, side: Rect, sy: ^f32, label, path, name: string, note: int, id: uintptr) {
		s := &t.shape
		on := s.file == name
		text(label, side.x + 14, sy^ + 12, 12, on ? AMBER : INK)
		mu.push_id(&ui, id)
		at(side.x + side.w - 70, sy^, 58, 22)
		if button(on ? "Loaded" : "Use", on) && !on {
			if !shape_load(t, path, name, note) do t.msg = "That take is too short or unsteady to sustain."
			else do intrinsics.atomic_store(&s.on, true)
		}
		mu.pop_id(&ui)
		sy^ += 26
	}
	shown := 0
	for name, i in f.kept_files {
		if sy + 26 > side.y + side.h * 0.5 do break
		label := len(name) > 22 ? fmt.tprintf("kept %s:%s  %s", name[16:18], name[18:20], name[21:strings.index_byte(name[21:], '_') + 21]) : name
		row(t, side, &sy, label, fmt.tprintf("%s/%s", train_dir(), name), name, 0, uintptr(i + 1))
		shown += 1
	}
	sy += 8
	for i := len(t.notes.takes) - 1; i >= 0; i -= 1 {
		k := t.notes.takes[i]
		if k.file == "" || sy + 26 > side.y + side.h - 150 do continue
		if shown > 40 do break
		row(t, side, &sy, fmt.tprintf("%s \"%s\" %s  %s %s", midi_name(k.midi), k.vowel, k.loud, k.date[5:], k.clock), fmt.tprintf("%s/%s", train_dir(), k.file), k.file, k.midi, uintptr(10000 + i))
		shown += 1
	}
	if shown == 0 do wrapped("None yet: keep a take on the Find page, or sing a held note on the Notes page.", side.x + 14, sy + 8, side.w - 28, 12, DIM)
	hy := side.y + side.h - 140
	text("What moves each one (mostly)", side.x + 14, hy, 12, DIM)
	hy = wrapped("F1 up: jaw down, mouth more open. Down: more closed.", side.x + 14, hy + 18, side.w - 28, 12, FCOL[0])
	hy = wrapped("F2 up: tongue further forward, towards \"eh\" or the \"a\" in \"hat\"; lips spread. Down: tongue back, lips rounder.", side.x + 14, hy + 2, side.w - 28, 12, FCOL[1])
	wrapped("F3: the tongue tip and the lips; lower with rounding or an \"r\"-like curl.", side.x + 14, hy + 2, side.w - 28, 12, FCOL[2])

	if len(s.frames) == 0 {
		text("Choose a take on the right: it plays as one sustained note, in your voice, with its resonances to drag.", main.x + main.w / 2, main.y + main.h / 2, 14, DIM, .Centre)
		return
	}
	// controls
	x, y := main.x + 12, main.y + 10
	on := intrinsics.atomic_load(&s.on)
	at(x, y, 120, 34);if button(on ? "Stop (space)" : "Play (space)", on) do shape_toggle(t)
	x += 128
	at(x, y, 130, 34);if button(s.bypass ? "As you sang it" : "With your changes", s.bypass) do s.bypass = !s.bypass
	x += 138
	at(x, y, 80, 34);if button("Reset") do s.new, s.tilt, s.match = s.old, 0, 0
	x += 88
	h1, h2 := his_formants(s.note)
	if h2 > 0 {
		at(x, y, 150, 34)
		if button(fmt.tprintf("Move F2 to %s's", FIND_WHO)) do s.new[1] = h2
		x += 158
	}
	at(x, y + 4, 300, 26)
	mu.slider(&ui, &s.tilt, -6, 12, 0.5, "Upper harmonics %+.1f dB/octave")
	cx := main.x + 12
	if len(s.his) > 0 {
		at(cx, y + 40, 170, 30)
		if button(s.play_his ? fmt.tprintf("Hearing %s (%s)", FIND_WHO, midi_name(s.his_note)) : fmt.tprintf("Hear %s on %s", FIND_WHO, midi_name(s.his_note)), s.play_his) {
			s.play_his = !s.play_his
			if !intrinsics.atomic_load(&s.on) do shape_toggle(t)
		}
		cx += 178
		at(cx, y + 42, 300, 26)
		pct := s.match * 100
		mu.slider(&ui, &pct, 0, 100, 5, "My harmonics towards his: %.0f%%")
		s.match = pct / 100
		cx += 312
	}
	text(s.play_his ? fmt.tprintf("His clip, sustained the same way as yours (%.1f s of it, so it loops quickly).", f32(len(s.his)) / 100) : "At 100% it is your voice with his balance of harmonics.", cx, y + 56, 12, s.play_his ? GOOD : DIM)

	// the spectrum: each harmonic as a bar, the resonances as lines to drag
	r := Rect{main.x + 50, main.y + 124, main.w - 70, main.h - 218}
	fill(r, {1, 1, 1, .02});border(r, EDGE)
	axis := Axis{false, 5000}
	fx :: proc(r: Rect, a: Axis, hz: f32) -> f32 {return r.x + r.w * axis_t(a, hz)}
	for hz in ([]f32{200, 500, 1000, 2000, 3000, 4000}) {
		xx := fx(r, axis, hz)
		fill({xx, r.y, 1, r.h}, GRID)
		text(hz_label(hz), xx, r.y + r.h + 12, 10, DIM, .Centre)
	}
	DB :: 50
	top_amp: f32
	for a in s.med do top_amp = max(top_amp, a)
	now_top: f32
	for a, k in s.med do now_top = max(now_top, a * shape_gain(s, s.f0 * f32(k + 1), k))
	ref, has_ref := find_ref(s.note)
	for a, k in s.med {
		hz := s.f0 * f32(k + 1)
		if hz > axis.top do break
		xx := fx(r, axis, hz)
		sung := 20 * math.log10(a / max(top_amp, 1e-9) + 1e-6)
		now := 20 * math.log10(a * shape_gain(s, hz, k) / max(now_top, 1e-9) + 1e-6)
		yy := r.y + r.h * clamp(-now / DB, 0, 1)
		fill({xx - 5, yy, 10, r.y + r.h - yy}, AMBER * {1, 1, 1, .85})
		ys := r.y + r.h * clamp(-sung / DB, 0, 1)
		fill({xx - 8, ys - 1, 16, 2}, {.9, .91, .925, .55}) // as sung
		if s.his_med[k] > 0 {
			his_top: f32
			for h in s.his_med do his_top = max(his_top, h)
			yr := r.y + r.h * clamp(-20 * math.log10(s.his_med[k] / his_top + 1e-6) / DB, 0, 1)
			fill({xx - 8, yr - 1, 16, 2}, GOOD)
		}
		if k < 12 do text(fmt.tprintf("%d", k + 1), xx, r.y + r.h - 8, 10, {0, 0, 0, .8}, .Centre)
	}
	text("bars: as it sounds now · grey ticks: as you sang it" if len(s.his) == 0 else fmt.tprintf("bars: as it sounds now · grey ticks: as you sang it · green ticks: %s's clip on %s", FIND_WHO, midi_name(s.his_note)), r.x + 8, r.y + 12, 11, DIM)
	// his resonances, to aim at
	if h2 > 0 do for hz, k in ([2]f32{h1, h2}) {
		xx := fx(r, axis, hz)
		dashed({xx, r.y + 22}, {xx, r.y + r.h}, 1, GOOD)
		text(fmt.tprintf("his F%d", k + 1), xx, r.y + 30 + f32(k) * 12, 10, GOOD, .Centre)
	}
	// mine, to drag
	m := mouse_at()
	if !mouse_down() do s.drag = -1
	for k in 0 ..< 3 {
		xo := fx(r, axis, s.old[k])
		fill({xo, r.y + 22, 1, r.h - 22}, FCOL[k] * {1, 1, 1, .3})
		xx := fx(r, axis, s.new[k])
		over := abs(m.x - xx) < 9 && m.y > r.y - 26 && m.y < r.y + r.h
		if mouse_pressed() && over && s.drag < 0 do s.drag = k
		held := s.drag == k
		if held {
			lo: f32 = k == 0 ? 250 : s.new[k - 1] + 150
			hi: f32 = k == 2 ? 4000 : s.new[k + 1] - 150
			s.new[k] = clamp(axis_f(axis, (m.x - r.x) / r.w), lo, hi)
			xx = fx(r, axis, s.new[k])
		}
		fill({xx - (held || over ? 1.5 : 1), r.y - 4, held || over ? 3 : 2, r.h + 4}, FCOL[k])
		fill({xx - 26, r.y - 26, 52, 20}, FCOL[k] * {1, 1, 1, held || over ? 1 : .8})
		text(fmt.tprintf("F%d %.0f", k + 1, s.new[k]), xx, r.y - 16, 11, {0, 0, 0, 1}, .Centre)
	}
	// what it does to the two bands
	by := r.y + r.h + 34
	bands := [2][2]f32{{1400, 2100}, {FIND_UP_LO, FIND_UP_HI}}
	names := [2]string{"Forward band (1.4-2.1 kHz)", "Upper band (2.1-4 kHz)"}
	for b, i in bands {
		now, sung := shape_share(s, b[0], b[1]), shape_share(s, b[0], b[1], true)
		line1 := fmt.tprintf("%s: %.0f dB now, %.0f as sung", names[i], now, sung)
		if has_ref do line1 = fmt.tprintf("%s · %s typically %.0f on %s", line1, FIND_WHO, i == 0 ? ref.med : ref.up_med, midi_name(ref.midi))
		text(line1, r.x, by + f32(i) * 20, 13, i == 0 ? INK : DIM)
	}
	text(fmt.tprintf("moved: F1 %+.0f, F2 %+.0f, F3 %+.0f Hz from where you sang them (%.0f, %.0f, %.0f)", s.new[0] - s.old[0], s.new[1] - s.old[1], s.new[2] - s.old[2], s.old[0], s.old[1], s.old[2]), r.x, by + 44, 12, DIM)
}
