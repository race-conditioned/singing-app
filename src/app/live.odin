package app

// Live mode: what the mic hears now.

import "../dsp"
import "core:fmt"
import "core:math"
import mu "vendor:microui"

P :: 14 // margin
GAP :: 10

INK :: Color{.93, .91, .86, 1}
DIM :: Color{.55, .60, .69, 1}
AMBER :: Color{.886, .659, .235, 1}
PANEL :: Color{.098, .125, .192, 1}
EDGE :: Color{.18, .22, .31, 1}
GRID :: Color{1, 1, 1, .07}
@(rodata) FCOL := [3]Color{{1, .42, .29, 1}, {.31, .784, 1, 1}, {.72, .55, 1, 1}}
@(rodata) NOTES := [12]string{"C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"}

Vowel :: struct {s: string, f1, f2: f32, like: string}
@(rodata) VOWELS := [?]Vowel{{"i", 342, 2322, "beat"}, {"ɪ", 427, 2034, "bit"}, {"e", 476, 2089, "bait"}, {"ɛ", 580, 1799, "bet"}, {"æ", 588, 1952, "bat"}, {"ɑ", 768, 1333, "father"}, {"ɔ", 652, 997, "law"}, {"o", 497, 910, "go"}, {"ʊ", 469, 1122, "book"}, {"u", 378, 997, "boot"}, {"ʌ", 623, 1200, "cup"}, {"ɝ", 474, 1379, "bird"}}

Settings :: struct { 	// saved between runs
	target_hz:   [3]f32, // 0 = none
	target_harm: [3]f32, // the same targets as multiples of f0
	follow:      bool, // targets follow the pitch: use target_harm
	ref_f0:      f32, // 0 = no captured profile
	ref_harm:    [dsp.HARMONICS]f32,
	linear:      bool,
	top:         f32,
	floor:       f32,
	latency_ms:  f32, // speaker to mic, round trip
	guide, band: f32, // volumes
	any_octave:  bool,
	volume_db:   f32, // master volume; 0 dB (the default, and what older settings files read as) is unchanged
}
DEFAULTS :: Settings{target_hz = {519, 831, 1245}, target_harm = {2, 3, 0}, top = 5000, floor = -100, latency_ms = 80, guide = 0.6, band = 0.8}

Live :: struct {
	a:       dsp.Analyser,
	recent:  [dsp.FFT_N]f32,
	spec:    Spectrogram,
	trail:   [80][2]f32, // F1, F2
	trail_n: int,
	frozen:  bool,
	msg:     string,
	set:     Settings,
}

live_feed :: proc(l: ^Live, hop: []f32) {
	copy(l.recent[:], l.recent[len(hop):])
	copy(l.recent[len(l.recent) - len(hop):], hop)
	if l.frozen do return
	f := dsp.analyse(&l.a, l.recent[:])
	spec_add(&l.spec, l.a.db[:], f)
	if f.voiced && f.forms[0] > 0 && f.forms[1] > 0 {
		l.trail[l.trail_n % len(l.trail)] = {f.forms[0], f.forms[1]}
		l.trail_n += 1
	}
}

target :: proc(l: ^Live, k: int) -> f32 {
	return l.set.target_harm[k] * l.a.frame.f0 if l.set.follow else l.set.target_hz[k]
}

capture :: proc(l: ^Live) {
	f := &l.a.frame
	if f.f0 == 0 || f.forms[0] == 0 {
		l.msg = "Nothing to capture yet: sing a sustained note first."
		return
	}
	for v, k in f.forms {
		l.set.target_hz[k] = math.round(v)
		l.set.target_harm[k] = math.round(v / f.f0 * 100) / 100
	}
	l.set.ref_f0, l.set.ref_harm = f.f0, f.harm
	l.msg = ""
}

live_draw :: proc(l: ^Live) {
	w := g.w - 2 * P
	set := &l.set
	axis := Axis{set.linear, set.top}
	f := &l.a.frame

	{
		x: f32 = NAV_END
		place(&x, 100);if button("Mic on" if app.audio.running else "Start mic", app.audio.running) do toggle_mic()
		place(&x, 120);if button("Frozen" if l.frozen else "Freeze (space)", l.frozen) do l.frozen = !l.frozen
		place(&x, 140);if button("Capture as target") do capture(l)
		place(&x, 170);mu.checkbox(&ui, "Targets follow pitch", &set.follow)
		place(&x, 100);if button("Axis: linear" if set.linear else "Axis: log") do set.linear = !set.linear
		place(&x, 110);if button(fmt.tprintf("Top: %.0f Hz", set.top)) do set.top = 5000 if set.top == 3000 else 8000 if set.top == 5000 else 3000
		place(&x, 150);mu.slider(&ui, &set.floor, -130, -60, 1, "Floor %.0f dB")
		text(l.msg, P + 4, g.h - 7, 12, FCOL[0])

		// readouts
		cw := (w - 3 * GAP) / 4
		for i in 0 ..< 4 {
			r := Rect{P + f32(i) * (cw + GAP), 52, cw, 112}
			fill(r, PANEL);border(r, EDGE)
			if i == 0 do pitch_card(l, r)
			else do formant_card(l, r, i - 1)
		}
	}

	rest := g.h - 174 - P
	sr := Rect{P, 174, w, math.floor(rest * 0.52)}
	clip(sr)
	spec_draw(&l.spec, sr, axis, set.floor)
	for v in ([]f32{100, 200, 300, 500, 1000, 2000, 3000, 5000, 8000}) {
		if v >= axis.top do continue
		y := sr.y + sr.h * (1 - axis_t(axis, v))
		fill({sr.x, y, sr.w, 1}, GRID)
		text(hz_label(v), sr.x + 6, y - 8, 11, {.9, .91, .925, .6})
	}
	for k in 0 ..< 3 {
		v := target(l, k)
		if v < F_LOW || v > axis.top do continue
		y := sr.y + sr.h * (1 - axis_t(axis, v))
		dashed({sr.x + 40, y}, {sr.x + sr.w, y}, 1.5, FCOL[k])
		text(fmt.tprintf("target F%d", k + 1), sr.x + sr.w - 8, y - 9, 11, FCOL[k], .Right)
	}
	unclip()
	border(sr, EDGE)

	y := sr.y + sr.h + GAP
	h := g.h - P - y
	u := (w - 2 * GAP) / 3.5
	spectrum_panel(l, panel({P, y, 1.5 * u, h}, "Spectrum, your harmonics, and the estimated vocal-tract filter"), axis)
	title := "Harmonic strengths (dB below the loudest)"
	if set.ref_f0 > 0 do title = fmt.tprintf("Harmonic strengths · white: target, sung at %s", note_name(set.ref_f0))
	harmonics_panel(l, &set.ref_harm if set.ref_f0 > 0 else nil, panel({P + 1.5 * u + GAP, y, u, h}, title))
	vowel_panel(l, target(l, 0), target(l, 1), panel({P + 2.5 * u + 2 * GAP, y, u, h}, "Vowel map (average spoken male vowels)"))
	if f.f0 == 0 do text("Sing a steady note", sr.x + sr.w / 2, sr.y + sr.h / 2, 15, DIM, .Centre)
}

hz_label :: proc(f: f32) -> string {
	return fmt.tprintf("%.0fk", f / 1000) if f >= 1000 else fmt.tprintf("%.0f", f)
}

note_of :: proc(f: f32) -> (midi: int, cents: f32) {
	m := 69 + 12 * math.log2(f / 440)
	n := math.round(m)
	return int(n), (m - n) * 100
}
note_name :: proc(f: f32) -> string {
	m, _ := note_of(f)
	return fmt.tprintf("%s%d", NOTES[m %% 12], m / 12 - 1)
}

align_label :: proc(f, f0: f32) -> string {
	a := dsp.alignment(f, f0)
	if a.on do return fmt.tprintf("on H%d", a.harmonic)
	return fmt.tprintf("H%d–H%d", a.harmonic, a.harmonic + 1) if a.harmonic > 0 else "below H1"
}

fade :: proc(l: ^Live, c: Color) -> Color {
	return c if l.a.frame.voiced || l.frozen else {c.r, c.g, c.b, c.a * 0.35}
}

pitch_card :: proc(l: ^Live, r: Rect) {
	f := &l.a.frame
	text("Pitch", r.x + 14, r.y + 17, 13, DIM)
	if f.f0 > 0 {
		_, c := note_of(f.f0)
		text(note_name(f.f0), r.x + 14, r.y + 48, 32, fade(l, INK))
		text(fmt.tprintf("%+.0f cents", c), r.x + 90, r.y + 52, 18, fade(l, INK))
		text(fmt.tprintf("%.1f Hz · H2 %.0f · H3 %.0f", f.f0, 2 * f.f0, 3 * f.f0), r.x + 14, r.y + 82, 13, DIM)
	} else do text("–", r.x + 14, r.y + 48, 32, DIM)
	m := Rect{r.x + 14, r.y + 98, r.w - 28, 4}
	fill(m, EDGE)
	if app.audio.running do fill({m.x, m.y, m.w * clamp((f.level + 70) / 60, 0, 1), m.h}, AMBER)
}

// formant_card: above APPROX_F0 the harmonic a formant sits on is the main reading, and its Hz only approximate.
formant_card :: proc(l: ^Live, r: Rect, k: int) {
	@(static, rodata) names := [3]string{"F1 · jaw, openness", "F2 · tongue front–back, lips", "F3 · finer shaping"}
	f := &l.a.frame
	set := &l.set
	text(names[k], r.x + 14, r.y + 17, 13, FCOL[k])
	if v := f.forms[k]; v > 0 {
		hz, al := fmt.tprintf("%.0f", v), align_label(v, f.f0)
		big, small := hz, al
		if f.f0 > dsp.APPROX_F0 do big, small = al, fmt.tprintf("≈ %s Hz", hz)
		text(big, r.x + 14, r.y + 46, 28, fade(l, INK))
		text(small, r.x + 24 + text_width(big, 28), r.y + 50, 13, DIM)
	} else do text("–", r.x + 14, r.y + 46, 28, DIM)
	text("target", r.x + 14, r.y + 88, 13, DIM)
	at(r.x + 60, r.y + 75, 84, 26)
	if set.follow do mu.number(&ui, &set.target_harm[k], 0.01, "H × %.2f")
	else do mu.number(&ui, &set.target_hz[k], 1, "%.0f Hz")
	set.target_hz[k], set.target_harm[k] = max(set.target_hz[k], 0), max(set.target_harm[k], 0)
	if t := target(l, k); t > 0 && f.forms[k] > 0 do text(fmt.tprintf("%+.0f Hz", f.forms[k] - t), r.x + 154, r.y + 88, 13, fade(l, INK))
}

spectrum_panel :: proc(l: ^Live, r: Rect, axis: Axis) {
	f := &l.a.frame
	set := &l.set
	if l.spec.count == 0 do return
	top, bottom := r.y + 18, r.y + r.h - 16
	y_of :: proc(db, floor, top, bottom: f32) -> f32 {return clamp(bottom - (db - floor) / 90 * (bottom - top), top, bottom)}
	if f.f0 > 0 {
		last: f32 = -100
		for k := 1; f32(k) * f.f0 < axis.top; k += 1 {
			x := r.x + r.w * axis_t(axis, f32(k) * f.f0)
			fill({x, top, 1, bottom - top}, fade(l, {1, .69, .125, .35}))
			if x - last > 30 {
				text(fmt.tprintf("H%d", k), x, r.y + r.h - 5, 11, fade(l, AMBER), .Centre)
				last = x
			}
		}
	}
	peak: f32 = -200
	prev: Vec
	for i in 0 ..< int(r.w) {
		lo := clamp(int(axis_f(axis, f32(i) / r.w) / dsp.BIN_HZ), 1, dsp.BINS - 1)
		hi := clamp(int(math.ceil(axis_f(axis, f32(i + 1) / r.w) / dsp.BIN_HZ)), lo, dsp.BINS - 1)
		m: f32 = -200
		for b in lo ..= hi do m = max(m, l.a.db[b])
		peak = max(peak, m)
		p := Vec{r.x + f32(i), y_of(m, set.floor, top, bottom)}
		if i > 0 do line(prev, p, 1, {.9, .91, .925, .75})
		prev = p
	}
	if f.f0 > 0 && f.forms[0] > 0 {
		env := make([]f32, int(r.w) / 2, context.temp_allocator)
		high: f32 = -200
		for &v, i in env {
			v = dsp.tract_db(f.forms, max(axis_f(axis, f32(2 * i) / r.w), 100))
			high = max(high, v)
		}
		for i in 1 ..< len(env) {
			if axis_f(axis, f32(2 * i) / r.w) > 5000 do break
			line({r.x + f32(2 * i - 2), y_of(env[i - 1] - high + peak + 3, set.floor, top, bottom)}, {r.x + f32(2 * i), y_of(env[i] - high + peak + 3, set.floor, top, bottom)}, 2, fade(l, AMBER))
		}
	}
	for v, k in f.forms {
		if v <= 0 || v > axis.top do continue
		x := r.x + r.w * axis_t(axis, v)
		text(fmt.tprintf("F%d", k + 1), x, r.y + 4, 12, fade(l, FCOL[k]), .Centre)
		fill({x - 1, r.y + 12, 2, 6}, fade(l, FCOL[k]))
	}
}

harmonics_panel :: proc(l: ^Live, ref: ^[dsp.HARMONICS]f32, r: Rect) {
	f := &l.a.frame
	if f.f0 == 0 do return
	top, bottom := r.y + 14, r.y + r.h - 28
	y_of :: proc(db, top, bottom: f32) -> f32 {return top + min(1, -db / 40) * (bottom - top)}
	for db: f32 = 0; db >= -40; db -= 10 do fill({r.x, y_of(db, top, bottom), r.w, 1}, GRID)
	bw := r.w / dsp.HARMONICS
	for v, k in f.harm {
		x := r.x + f32(k) * bw
		hf := f32(k + 1) * f.f0
		c, near := AMBER, -1
		for fm, j in f.forms do if fm > 0 && abs(fm - hf) < 0.15 * f.f0 do near = j
		y := y_of(v, top, bottom)
		if near >= 0 {
			c = FCOL[near]
			text(fmt.tprintf("F%d", near + 1), x + bw / 2, y - 7, 11, fade(l, c), .Centre)
		}
		fill({x + bw * .18, y, bw * .64, bottom - y}, fade(l, c))
		if ref != nil do fill({x + bw * .08, y_of(ref[k], top, bottom) - 1, bw * .84, 2}, {1, 1, 1, 1})
		text(fmt.tprintf("H%d", k + 1), x + bw / 2, bottom + 10, 11, INK, .Centre)
		if bw > 30 do text(fmt.tprintf("%.0f", hf), x + bw / 2, bottom + 23, 10, DIM, .Centre)
	}
}

vowel_pos :: proc(r: Rect, f1, f2: f32) -> Vec {
	return {r.x + clamp((2600 - f2) / 2000, 0, 1) * r.w, r.y + clamp((f1 - 200) / 800, 0, 1) * r.h}
}

vowel_chart :: proc(r: Rect) {
	for v in VOWELS {
		p := vowel_pos(r, v.f1, v.f2)
		text(v.s, p.x, p.y, 16, {.9, .91, .925, .45}, .Centre)
	}
	text("front", r.x, r.y + r.h - 4, 11, DIM)
	text("back", r.x + r.w, r.y + r.h - 4, 11, DIM, .Right)
	text("open ↓", r.x + r.w, r.y + 6, 11, DIM, .Right)
}

vowel_panel :: proc(l: ^Live, t1, t2: f32, r: Rect) {
	vowel_chart(r)
	if t1 > 0 && t2 > 0 do ring(vowel_pos(r, t1, t2), 9, 1.5, AMBER)
	n := min(l.trail_n, len(l.trail))
	for i in 0 ..< n {
		v := l.trail[(l.trail_n - n + i) % len(l.trail)]
		disc(vowel_pos(r, v[0], v[1]), 2.2, {.31, .784, 1, f32(i + 1) / f32(n) * .6})
	}
	if f := &l.a.frame; n > 0 && (f.voiced || l.frozen) do disc(vowel_pos(r, f.forms[0], f.forms[1]), 5, {1, 1, 1, 1})
}

panel :: proc(r: Rect, title: string) -> Rect {
	fill(r, PANEL);border(r, EDGE)
	text(title, r.x + 12, r.y + 16, 13, DIM)
	return {r.x + 12, r.y + 30, r.w - 24, r.h - 40}
}

// place: the next toolbar widget.
place :: proc(x: ^f32, w: f32) {
	at(x^, 10, w, 32)
	x^ += w + 8
}
