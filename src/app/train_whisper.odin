package app

// Whisper tuning. A whisper is noise through the mouth, with nothing from the folds, so its bright bands are the
// mouth's resonances and nothing else. Each vowel has a pitch its second band should sit on (Kenneth Bozeman's
// chart); the page draws that pitch as a line across a scrolling picture of the sound and says where the band is.
// The pitch tuned to is not the pitch that will be sung.

import "../dsp"
import "../measure"
import "core:fmt"
import "core:math"
import "core:os"

W_TOP :: 4000 // Hz shown
W_BINS :: 700 // bins kept, to 4.1 kHz
W_REF :: -40 // where the loudest part of each column is drawn, dB
W_TOL :: 70 // cents either side that count as on the line: a whisper's band is wide

Whisper_Target :: struct {
	name: string,
	midi: int,
}

W_TARGETS := [?]Whisper_Target{{"oo", 79}, {"oh", 81}, {"aw", 83}, {"ah", 86}, {"bright ah", 88}, {"eh", 91}, {"ay", 93}, {"ee", 95}}

Whisper :: struct {
	spec:    ^Spectrogram,
	target:  int, // MIDI
	pow:     [W_BINS]f32, // power, smoothed over time
	env:     [W_BINS]f32, // dB, smoothed over frequency too
	track:   [COLS]f32, // the second band at each column of the picture, 0 = none
	peaks:   [8]f32,
	np:      int,
	f1, f2:  f32,
	have:    bool,
	sung:    bool, // read from a sung note, not a whisper
	hist:    dsp.History(9),
	held:    f32, // seconds on the line
	off:     f32, // seconds since it left the line
	best:    f32, // longest hold since the target last changed
	top:     f32, // the loudest bin, followed: straight up, and back down at 50 dB a second
	tone:    f32, // seconds of the played note left
	tone_on: bool,
	audio:   [dynamic]f32, // the last minute, to keep
	secs:    int, // how much of it space keeps
	kept:    int,
}

whisper_init :: proc(w: ^Whisper) {
	if w.spec != nil do return
	w.spec = new(Spectrogram)
	w.target = 91
	w.top = -60
	w.secs = 20
}

whisper_set :: proc(w: ^Whisper, midi: int) {
	whisper_init(w)
	w.target = clamp(midi, 72, 100)
	w.held, w.best = 0, 0
}

whisper_tone :: proc(t: ^Train) {
	w := &t.whisper
	whisper_init(w)
	notes_tone(w.target, true)
	w.tone, w.tone_on = 1.2, true
}

whisper_leave :: proc(t: ^Train) {
	w := &t.whisper
	if w.tone_on do notes_tone(0, false)
	w.tone_on = false
}

whisper_hear :: proc(t: ^Train, hop: []f32) {
	w := &t.whisper
	whisper_init(w)
	append(&w.audio, ..hop)
	if len(w.audio) > 61 * dsp.SR do remove_range(&w.audio, 0, dsp.SR)
	fr := app.live.a.frame
	db := app.live.a.db[:]
	// Each column is drawn against how loud the sound is at that moment, so a whisper and a sung note both fill the
	// picture and singing does not leave the whisper after it too dark to see. Quiet is held 26 dB down.
	loud := fr.level > max(t.noise + 8, -72) && !w.tone_on
	now: f32 = -200
	for b in wbin(150) ..< W_BINS do now = max(now, db[b])
	w.top = max(now, w.top - 0.5, loud ? -200 : now + 26)
	shown: [dsp.BINS]f32 = ---
	for &v, b in shown do v = b < W_BINS ? db[b] - w.top + W_REF : -200
	spec_add(w.spec, shown[:], dsp.Frame{})
	col := (w.spec.count - 1) % COLS
	w.track[col] = 0
	for b in 0 ..< W_BINS do w.pow[b] += (math.pow(10, db[b] / 10) - w.pow[b]) * 0.04 // about a quarter of a second
	measure.envelope(w.pow[:], w.env[:], 8) // 47 Hz either side
	if !loud {
		w.have, w.held, w.hist.n, w.np = false, 0, 0, 0
		return
	}
	w.np = measure.bands(w.env[:], w.peaks[:])
	f1, f2: f32
	w.sung = fr.voiced
	if fr.voiced do f1, f2 = fr.forms[0], fr.forms[1]
	else do f1, f2 = measure.second_band(w.peaks[:w.np], w.target)
	if f2 <= 0 {
		w.have, w.held = false, 0
		return
	}
	w.f1 = f1
	w.f2 = dsp.push(&w.hist, f2)
	w.have = w.hist.n >= 4
	if !w.have do return
	w.track[col] = w.f2
	if abs(whisper_cents(w)) <= W_TOL {
		w.held += 0.01
		w.off = 0
		w.best = max(w.best, w.held)
	} else {
		w.off += 0.01 // a whisper flickers: only a fifth of a second off the line ends the hold
		if w.off > 0.2 do w.held = 0
	}
}

whisper_cents :: proc(w: ^Whisper) -> f32 {
	return 1200 * math.log2(w.f2 / f32(midi_hz(f64(w.target))))
}

whisper_draw :: proc(t: ^Train, body: Rect) {
	w := &t.whisper
	whisper_init(w)
	if w.tone_on {
		w.tone -= 1.0 / 60
		if w.tone <= 0 {
			notes_tone(0, false)
			w.tone_on = false
		}
	}
	x, y := body.x, body.y + 4
	for k in W_TARGETS {
		bw := text_width(k.name, 14) + 52
		at(x, y, bw, 34)
		if button(fmt.tprintf("%s  %s", k.name, midi_name(k.midi)), w.target == k.midi) do whisper_set(w, k.midi)
		x += bw + 4
	}
	x += 10
	at(x, y, 34, 34)
	if button("<") do whisper_set(w, w.target - 1)
	x += 38
	at(x, y, 34, 34)
	if button(">") do whisper_set(w, w.target + 1)
	x += 46
	at(x, y, 170, 34)
	if button("Hear the note (enter)", w.tone_on) do whisper_tone(t)
	x += 180
	at(x, y, 190, 34)
	if button(fmt.tprintf("Keep the last %d s (space)", w.secs)) do whisper_keep(t)
	x += 194
	for secs in FIND_KEEPS {
		at(x, y, 44, 34)
		if button(fmt.tprintf("%d s", secs), w.secs == secs) do w.secs = secs
		x += 46
	}
	hz := f32(midi_hz(f64(w.target)))
	text("Whisper the vowel and move your tongue until the bright band sits on the line. The line is where the mouth is tuned, not the note you will sing.", body.x, y + 54, 12, MUTE)

	side: f32 = 300
	r := Rect{body.x + 86, body.y + 78, math.floor(body.w - 86 - side - 150), body.h - 78 - 26}
	axis := Axis{linear = true, top = W_TOP}
	fy :: proc(r: Rect, f: f32) -> f32 {return r.y + r.h * (1 - f / W_TOP)}
	fill(r, {.04, .05, .07, 1})
	spec_draw(w.spec, r, axis, W_REF - 34, 36)
	border(r, RULE)
	// The vowels' pitches down the left, like the keys beside his picture
	for k in W_TARGETS {
		on := k.midi == w.target
		ky := fy(r, f32(midi_hz(f64(k.midi))))
		fill({r.x - 6, ky - 0.5, 6, 1}, on ? BRASS : RULE)
		text(fmt.tprintf("%s %s", k.name, midi_name(k.midi)), r.x - 10, ky + 4, 11, on ? BRASS : MUTE, .Right)
	}
	for f := f32(500); f < W_TOP; f += 500 {
		text(fmt.tprintf("%.0f", f), r.x + r.w - 4, fy(r, f) + 4, 10, {.55, .60, .69, .7}, .Right)
	}
	text("Hz", r.x + r.w - 4, r.y + 14, 10, {.55, .60, .69, .7}, .Right)
	// The second band as it was read, column by column
	shown := min(int(r.w), COLS, w.spec.count)
	px := r.x + r.w - f32(shown)
	for n in w.spec.count - shown ..< w.spec.count {
		if v := w.track[n % COLS]; v > 0 && v < W_TOP do fill({px, fy(r, v) - 1.5, 1, 3}, PAPER)
		px += 1
	}
	// The sound now, on the same scale, so a band and the line can be compared directly
	e := Rect{r.x + r.w + 10, r.y, 130, r.h}
	fill(e, WING)
	border(e, RULE)
	text("now", e.x + 6, e.y + 14, 11, MUTE)
	prev: Vec
	etop: f32 = -200
	for b in wbin(150) ..< W_BINS do etop = max(etop, w.env[b])
	for b in wbin(120) ..< W_BINS {
		f := f32(b) * dsp.BIN_HZ
		if f > W_TOP do break
		p := Vec{e.x + 4 + (e.w - 10) * clamp((w.env[b] - etop + 30) / 32, 0, 1), fy(e, f)}
		if prev != {} do line(prev, p, 1.5, w.have ? GHOST : RULE)
		prev = p
	}
	if w.have {
		for i in 0 ..< w.np do fill({e.x + e.w - 12, fy(e, w.peaks[i]) - 0.5, 8, 1}, MUTE)
		fill({e.x + e.w - 16, fy(e, w.f2) - 1.5, 14, 3}, PAPER)
	}
	ly := fy(r, hz)
	matched := w.have && abs(whisper_cents(w)) <= W_TOL
	fill({r.x, ly - 1, r.w + 10 + e.w, 2}, matched ? GOOD : BRASS)
	text(fmt.tprintf("%s, %.0f Hz", midi_name(w.target), hz), r.x + 8, ly - 7, 12, matched ? GOOD : BRASS)
	text("the last few seconds, newest on the right", r.x, r.y + r.h + 16, 11, MUTE)

	// The reading
	sx := e.x + e.w + 22
	sy := r.y + 8
	text("Your second band", sx, sy + 6, 12, MUTE)
	if !w.have {
		text("—", sx, sy + 62, 52, RULE, .Left, .Serif)
		msg := w.tone_on ? "Listening to the note." : "Nothing to read yet. Whisper a vowel, loud enough to hear across a room."
		_ = wrapped(msg, sx, sy + 96, side - 30, 13, MUTE)
	} else {
		c := whisper_cents(w)
		m := int(math.round(hz_midi(f64(w.f2))))
		text(midi_name(m), sx, sy + 66, 52, matched ? GOOD : PAPER, .Left, .Serif)
		text(fmt.tprintf("%.0f Hz, %s", w.f2, w.sung ? "sung" : "whispered"), sx, sy + 96, 12, MUTE)
		// Needle: six semitones either side
		n := Rect{sx, sy + 122, side - 40, 10}
		fill(n, WING)
		border(n, RULE)
		tw := n.w * W_TOL / 1200
		fill({n.x + n.w / 2 - tw, n.y, 2 * tw, n.h}, {.35, .85, .55, .25})
		fill({n.x + n.w / 2 - 0.5, n.y - 4, 1, n.h + 8}, BRASS)
		disc({n.x + n.w / 2 + n.w / 2 * clamp(c / 600, -1, 1), n.y + n.h / 2}, 7, matched ? GOOD : PAPER)
		text("under", n.x, n.y + 26, 11, MUTE)
		text("over", n.x + n.w, n.y + 26, 11, MUTE, .Right)
		head, how: string
		semis := abs(c) / 100
		switch {
		case matched:
			head = "On the line."
			how = fmt.tprintf("Held for %.1f s. Keep the tongue exactly there, then sing a note through it.", w.held)
		case c < 0:
			head = fmt.tprintf("%.1f semitones under the line.", semis)
			how = w.target >= 84 ? "Raise the back of your tongue a little, towards \"ee\"." : "Round your lips a little less."
		case:
			head = fmt.tprintf("%.1f semitones over the line.", semis)
			how = w.target >= 84 ? "Let the back of your tongue down a little, towards \"ah\"." : "Round your lips a little more."
		}
		text(head, sx, sy + 180, 15, matched ? GOOD : PAPER)
		_ = wrapped(how, sx, sy + 202, side - 30, 13, MUTE)
		if w.f1 > 0 do text(fmt.tprintf("first band %.0f Hz", w.f1), sx, sy + 262, 11, MUTE)
	}
	if w.best > 0 do text(fmt.tprintf("Longest on the line: %.1f s", w.best), sx, sy + 286, 12, MUTE)
	hy := r.y + r.h - 150
	text("How to use it", sx, hy, 12, PAPER)
	_ = wrapped("Pick a vowel, hear its note, then whisper and slide from \"uh\" towards \"ee\" and back until the band meets the line. High targets move with the back of the tongue; the three low ones move with lip rounding. Singing shows here too: a harmonic on the line is what the tuning is for.", sx, hy + 20, side - 30, 12, MUTE)
}

// whisper_keep: the last while, whispers and singing together, saved to look at afterwards.
whisper_keep :: proc(t: ^Train) {
	w := &t.whisper
	whisper_init(w)
	if len(w.audio) < dsp.SR do return
	if t.no_save {
		t.msg = "Kept (not saved in a check)."
		return
	}
	_ = os.make_directory(train_dir())
	date, clock := today()
	name: string
	for {
		name = fmt.tprintf("whisper_%s_%s%s_%s_%d.wav", date, clock[:2], clock[3:], midi_name(w.target), w.kept)
		w.kept += 1
		if !os.exists(fmt.tprintf("%s/%s", train_dir(), name)) do break
	}
	from := max(len(w.audio) - w.secs * dsp.SR, 0)
	take_write(fmt.tprintf("%s/%s", train_dir(), name), w.audio[from:])
	t.msg = fmt.aprintf("Kept the last %d seconds as %s.", min(w.secs, len(w.audio) / dsp.SR), name)
}

wbin :: proc(f: f32) -> int {return int(f / dsp.BIN_HZ)}
