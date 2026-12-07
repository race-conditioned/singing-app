package app

// Train, note by note: a held note at a time, a few attempts each, so each note is judged by what I can do on it
// rather than by what happens while sliding through. The attempts build a map of the voice across its range.

import "../audio"
import "../dsp"
import "base:intrinsics"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import mu "vendor:microui"

NOTE_KIND :: 100 // Train.kind while a note attempt is being recorded

Note_Take :: struct {
	date, clock: string,
	file:        string,
	vowel:       string,
	midi:        int, // the note asked for
	sung:        f32, // semitones, the middle of what was sung
	steady:      f32, // cents the pitch wanders either side of its own line
	secs:        f32,
	level, clear, ring, h1: f32,
	f1, f2:      f32, // 0 when the note is too high to read them
	vib_ok:      bool,
	vib_rate, vib_extent: f32,
	vib_share:   f32, // the part of the note with vibrato
	loud:        string, // how it was sung: quiet, normal or full
	harm:        [NOTE_HARM]f32, // each harmonic's level, dB under the strongest, over the held part
	n_harm:      int, // how many lie under 5 kHz
	ver:         int, // how it was measured: older takes are measured again from their recordings
}

NOTE_VER :: 5
NOTE_HARM :: 24

Notes :: struct {
	takes:  [dynamic]Note_Take,
	low, high, step: int,
	note:   int,
	vowel:  int,
	loud:   int,
	auto:   bool, // run through the range: each attempt leads to the next
	per:    int, // attempts on each note in a run-through
	next_in: f32, // seconds until the next attempt starts by itself
	redo, redone: int, // catching up: the next take to look at, and how many were measured again
	phase:  enum {Idle, Tone, Settle, Listen, Sing},
	timer:  f32,
	silent: int,
	sel:    int, // the take last made or clicked, -1 none
	play:   [dynamic]f32,
	today:  string,
}

@(rodata) NOTE_VOWELS := [?]string{"ah", "eh", "ee", "oh", "oo"}
@(rodata) NOTE_LOUD := [?]string{"quiet", "normal", "full"}

Note_Row :: struct {
	name, unit, hint: string,
}
@(rodata) NOTE_ROWS := [6]Note_Row {
	{"Loudness", "dB", "how loud the note came out"},
	{"Clearness", "dB", "harmonics over the gaps between them: lower is airy or rough"},
	{"Ring", "dB", "2.5 to 4 kHz against the low end"},
	{"Fundamental", "dB", "how much of the sound is the first harmonic"},
	{"Pitch", "cents", "the middle of the note, off the note asked for"},
	{"Vibrato", "cents", "how far the pitch swings either side; green when it is a regular vibrato"},
}
@(rodata) NOTE_DRAWN := [5]int{0, 1, 2, 4, 5} // the fundamental's share is in the harmonics picture

note_value :: proc(k: ^Note_Take, row: int) -> f32 {
	switch row {
	case 0: return k.level
	case 1: return k.clear
	case 2: return k.ring
	case 3: return k.h1
	case 4: return clamp((k.sung - f32(k.midi)) * 100, -150, 150)
	}
	return min(k.vib_extent, 150)
}

notes_load :: proc(t: ^Train) {
	n := &t.notes
	n.low, n.high, n.step, n.note, n.sel = 45, 72, 1, 57, -1
	n.loud = 1
	n.per = 2
	n.today, _ = today()
	if data, err := os.read_entire_file(fmt.tprintf("%s/notes.json", train_dir()), context.allocator); err == nil do _ = json.unmarshal(data, &n.takes)
	for &k in n.takes do if k.loud == "" do k.loud = NOTE_LOUD[0] // the first run, late at night
	n.redo = 0
}

// notes_catch_up: attempts measured an older way are measured again from their recordings, one each frame so
// the window keeps drawing. True while there is more to do.
notes_catch_up :: proc(t: ^Train) -> bool {
	n := &t.notes
	if n.redo >= len(n.takes) do return false
	if t.recording || intrinsics.atomic_load(&t.playing) do return true
	for n.redo < len(n.takes) {
		k := &n.takes[n.redo]
		n.redo += 1
		if k.ver >= NOTE_VER || k.file == "" do continue
		if take_analyse(t, fmt.tprintf("%s/%s", train_dir(), k.file)) do _ = note_measure(t, k)
		k.ver = NOTE_VER
		n.redone += 1
		break
	}
	if n.redo >= len(n.takes) {
		if n.redone > 0 {
			clear(&t.x)
			clear(&t.tk)
			t.have = false
			notes_save(t)
		}
		return false
	}
	return true
}

// note_fold: the note asked for is known, so a frame read an octave or a twelfth away from it is the pitch reader
// slipping (it happens when the second harmonic is much the strongest). Put back, and its tone measured again.
note_fold :: proc(t: ^Train, target: int) {
	for &k, j in t.tk {
		if !k.voiced do continue
		d := k.midi - f32(target)
		for o in ([6]f32{12, -12, 19, -19, 24, -24}) do if abs(d - o) < 2 {
			k.midi -= o
			retone(t, j)
			break
		}
	}
}

// note_measure: what the attempt in t.tk measures as.
note_measure :: proc(t: ^Train, k: ^Note_Take) -> bool {
	note_fold(t, k.midi)
	v := make([dynamic]Tk, context.temp_allocator)
	for f in t.tk do if f.voiced do append(&v, f)
	if len(v) < 90 do return false
	body := v[25:len(v) - 5] // past the onset, and before the release
	k.secs = f32(len(v)) / 100
	col := make([]f32, len(body), context.temp_allocator)
	med :: proc(body: []Tk, col: []f32, m: Measure) -> f32 {
		for b, i in body do col[i] = b.m[m]
		return median(col)
	}
	k.level, k.clear, k.ring, k.h1 = med(body, col, .Level), med(body, col, .Clear), med(body, col, .Ring), med(body, col, .H1)
	for b, i in body do col[i] = b.midi
	vb := dsp.vibrato_best(col)
	k.vib_ok, k.vib_rate, k.vib_extent, k.vib_share = vb.ok, vb.rate, vb.extent, vb.share
	k.steady = dsp.vibrato(col).extent / math.SQRT_TWO
	k.sung = median(col)
	k.f1, k.f2 = 0, 0
	if k.sung < 67 { 	// formants can be read below about G4
		c := 0
		for b in body do if b.f1 > 0 {col[c] = b.f1; c += 1}
		if c > len(body) / 2 {
			k.f1 = median(col[:c])
			c = 0
			for b in body do if b.f2 > 0 {col[c] = b.f2; c += 1}
			k.f2 = median(col[:c])
		}
	}
	// The harmonics over the held part: power at each multiple of the pitch, every 80 ms.
	{
		if t.re == nil {
			t.re = new(dsp.Analyser)
			dsp.init(t.re)
		}
		pw: [NOTE_HARM]f64
		win := make([]f32, dsp.FFT_N, context.temp_allocator)
		seen := 0
		for f, j in t.tk {
			if !f.voiced do continue
			seen += 1
			if seen <= 25 || seen > len(v) - 5 || seen % 8 != 0 do continue
			end := (j + 1) * dsp.HOP
			if end > len(t.x) do break
			for &w in win do w = 0
			have := min(end, dsp.FFT_N)
			copy(win[dsp.FFT_N - have:], t.x[end - have:end])
			dsp.spectrum(t.re, win)
			f0 := f32(midi_hz(f64(f.midi)))
			for h in 0 ..< NOTE_HARM do if f32(h + 1) * f0 < 5000 do pw[h] += math.pow(10, f64(dsp.db_at(t.re.db[:], f32(h + 1) * f0)) / 10)
		}
		top: f64
		k.n_harm = 0
		for p, h in pw do if p > 0 {
			top = max(top, p)
			k.n_harm = h + 1
		}
		for p, h in pw do k.harm[h] = p > 0 ? f32(10 * math.log10(p / top)) : -99
	}
	k.ver = NOTE_VER
	return true
}

notes_save :: proc(t: ^Train) {
	if t.no_save do return
	_ = os.make_directory(train_dir())
	if data, err := json.marshal(t.notes.takes[:], {pretty = true}, context.temp_allocator); err == nil do _ = os.write_entire_file(fmt.tprintf("%s/notes.json", train_dir()), data)
}

notes_tone :: proc(midi: int, on: bool) {
	tone: audio.Tone
	if on {
		tone.f0 = f32(midi_hz(f64(midi)))
		tone.amps[0], tone.amps[1], tone.amps[2] = 0.12, 0.04, 0.015
	}
	app.audio.tone = tone
}

// notes_go: the note is played, then the next thing sung is the attempt.
notes_go :: proc(t: ^Train, tone := true) {
	n := &t.notes
	n.next_in = 0
	if n.redo < len(n.takes) do return // still catching up
	if t.recording {
		notes_cancel(t)
		n.auto = false
		return
	}
	if !app.audio.running && tone {
		t.msg = "The mic is off: press Start mic."
		return
	}
	train_stop_play()
	clear(&t.x)
	clear(&t.tk)
	t.kind = NOTE_KIND
	t.msg = ""
	t.recording = true
	n.silent = 0
	if tone {
		notes_tone(n.note, true)
		n.phase, n.timer = .Tone, 0.9
	} else do n.phase, n.timer = .Listen, 6
}

notes_cancel :: proc(t: ^Train) {
	notes_tone(0, false)
	t.recording = false
	t.notes.phase = .Idle
}

notes_hear :: proc(t: ^Train, hop: []f32) {
	n := &t.notes
	dt := f32(dsp.HOP) / dsp.SR
	n.timer -= dt
	switch n.phase {
	case .Idle:
	case .Tone:
		if n.timer <= 0 {
			notes_tone(0, false)
			n.phase, n.timer = .Settle, 0.3
		}
	case .Settle:
		if n.timer <= 0 do n.phase, n.timer = .Listen, 6
	case .Listen:
		if t.now.voiced do n.phase = .Sing
		else if n.timer <= 0 {
			notes_cancel(t)
			n.auto = false
			t.msg = "I didn't hear you start. Press space and sing after the note."
		}
	case .Sing:
	}
	if n.phase == .Listen { 	// keep the last 0.3 s, so the attempt has its onset: the breath or the click before the note
		append(&t.x, ..hop)
		append(&t.tk, t.now)
		if len(t.tk) > 30 {
			ordered_remove(&t.tk, 0)
			remove_range(&t.x, 0, dsp.HOP)
		}
	}
	if n.phase != .Sing do return
	append(&t.x, ..hop)
	append(&t.tk, t.now)
	n.silent = t.now.voiced ? 0 : n.silent + 1
	if n.silent > 35 || len(t.tk) >= 430 do note_done(t)
}

note_done :: proc(t: ^Train) {
	n := &t.notes
	notes_cancel(t)
	k: Note_Take
	k.date, k.clock = today()
	k.vowel = NOTE_VOWELS[n.vowel]
	k.loud = NOTE_LOUD[n.loud]
	k.midi = n.note
	if !note_measure(t, &k) {
		t.msg = "Too short to judge: hold the note for a second and a half or more."
		if n.auto do n.next_in = 1.2
		return
	}
	if !t.no_save {
		_ = os.make_directory(train_dir())
		k.file = fmt.aprintf("note_%s_%s%s_%d_%d.wav", k.date, k.clock[:2], k.clock[3:], k.midi, len(n.takes))
		take_write(fmt.tprintf("%s/%s", train_dir(), k.file), t.x[:])
	}
	append(&n.takes, k)
	n.sel = len(n.takes) - 1
	clear(&n.play)
	append(&n.play, ..t.x[:])
	notes_save(t)
	if n.auto { 	// on to the next attempt, or the next note
		have := 0
		for &o in n.takes do if s, now := note_shown(n, &o); s && now && o.midi == n.note do have += 1
		if have >= n.per {
			if n.note + n.step > n.high {
				n.auto = false
				t.msg = "That's the top of the range you set. Run finished."
				return
			}
			n.note += n.step
		}
		n.next_in = 0.9
	}
}

note_play :: proc(t: ^Train, i: int) {
	n := &t.notes
	n.sel = i
	k := n.takes[i]
	if k.file == "" do return
	data, err := os.read_entire_file(fmt.tprintf("%s/%s", train_dir(), k.file), context.allocator)
	if err != nil || len(data) <= 44 {
		t.msg = "That recording is gone."
		return
	}
	defer delete(data)
	train_stop_play()
	clear(&n.play)
	for s in slice.reinterpret([]i16, data[44:]) do append(&n.play, f32(s) / 32768)
	train_play(n.play[:], 0)
}

// shown: whether a take belongs on the map (this vowel), and whether it is of the run being sung now (today, at
// this loudness). The others stay as faint dots to compare with.
note_shown :: proc(n: ^Notes, k: ^Note_Take) -> (shown, now: bool) {
	return k.vowel == NOTE_VOWELS[n.vowel], k.date == n.today && k.loud == NOTE_LOUD[n.loud]
}

// note_medians: per note, the middle of today's attempts on each row.
note_medians :: proc(n: ^Notes) -> (med: [128][6]f32, has: [128]int) {
	vals: [128][6][8]f32
	for &k in n.takes {
		if s, now := note_shown(n, &k); !s || !now do continue
		m := clamp(k.midi, 0, 127)
		if has[m] >= 8 do continue
		for row in 0 ..< 6 do vals[m][row][has[m]] = note_value(&k, row)
		has[m] += 1
	}
	for m in 0 ..< 128 do if has[m] > 0 do for row in 0 ..< 6 {
		c := vals[m][row]
		slice.sort(c[:has[m]])
		med[m][row] = has[m] % 2 == 1 ? c[has[m] / 2] : (c[has[m] / 2 - 1] + c[has[m] / 2]) / 2
	}
	return
}

notes_draw :: proc(t: ^Train, body: Rect, dt: f32) {
	n := &t.notes
	SIDE :: 400
	main := Rect{body.x, body.y, body.w - SIDE - GAP, body.h}
	side := Rect{main.x + main.w + GAP, body.y, SIDE, body.h}
	fill(main, PANEL);border(main, EDGE)
	fill(side, PANEL);border(side, EDGE)
	mu.push_id(&ui, "notes")
	defer mu.pop_id(&ui)

	// controls
	x := main.x + 12
	y := main.y + 10
	step :: proc(x: ^f32, y: f32, label: string, v: ^int, lo, hi: int, id: uintptr) {
		text(label, x^, y + 16, 12, DIM)
		x^ += text_width(label, 12) + 6
		mu.push_id(&ui, id)
		at(x^, y, 24, 28);if button("-") do v^ = max(v^ - 1, lo)
		text(midi_name(v^), x^ + 50, y + 16, 14, INK, .Centre)
		at(x^ + 76, y, 24, 28);if button("+") do v^ = min(v^ + 1, hi)
		mu.pop_id(&ui)
		x^ += 112
	}
	step(&x, y, "From", &n.low, 36, n.high - 2, 1)
	step(&x, y, "to", &n.high, n.low + 2, 96, 2)
	at(x, y, 110, 28);if button(n.step == 1 ? "every note" : "whole steps") do n.step = 3 - n.step
	x += 126
	text("Vowel", x, y + 16, 12, DIM)
	x += 44
	for name, i in NOTE_VOWELS {
		at(x, y, 40, 28)
		if button(name, n.vowel == i) do n.vowel = i
		x += 44
	}
	x += 10
	text("Sung", x, y + 16, 12, DIM)
	x += 38
	for name, i in NOTE_LOUD {
		at(x, y, 58, 28)
		if button(name, n.loud == i) do n.loud = i
		x += 62
	}
	n.note = clamp(n.note, n.low, n.high)

	y += 40
	x = main.x + 12
	at(x, y, 30, 34);if button("<") && !t.recording do n.note = max(n.note - n.step, n.low)
	text(midi_name(n.note), x + 76, y + 20, 30, INK, .Centre)
	at(x + 122, y, 30, 34);if button(">") && !t.recording do n.note = min(n.note + n.step, n.high)
	x += 166
	at(x, y, 110, 34)
	if button("Hear the note") && !t.recording {
		notes_tone(n.note, true)
		n.timer = 0.9
		n.phase = .Idle
	}
	if !t.recording && app.audio.tone.f0 > 0 {
		n.timer -= 1.0 / 60
		if n.timer <= 0 do notes_tone(0, false)
	}
	x += 118
	at(x, y, 150, 34)
	if button(t.recording && t.kind == NOTE_KIND ? "Cancel (space)" : "Sing it (space)", t.recording && t.kind == NOTE_KIND) do notes_go(t)
	x += 158
	at(x, y, 118, 34)
	if button(n.auto ? "Stop the run" : "Run through", n.auto) {
		if n.auto {
			n.auto = false
			n.next_in = 0
			if t.recording do notes_cancel(t)
		} else if !t.recording {
			n.auto = true
			notes_go(t)
			if !t.recording do n.auto = false
		}
	}
	x += 122
	at(x, y, 40, 34)
	if button(fmt.tprintf("x%d", n.per)) do n.per = n.per % 3 + 1
	x += 52
	if n.auto && !t.recording && n.next_in > 0 {
		n.next_in -= dt > 0 ? dt : 1.0 / 60
		if n.next_in <= 0 do notes_go(t)
	}
	status := "Space: one attempt. Run through: every note in turn."
	sc := DIM
	if t.recording && t.kind == NOTE_KIND {
		sc = AMBER
		switch n.phase {
		case .Idle:
		case .Tone, .Settle: status = fmt.tprintf("Listen… %s", midi_name(n.note))
		case .Listen: status = "Now sing it"
		case .Sing: status = fmt.tprintf("Singing… %.1f s   %s", f32(len(t.tk)) / 100, t.now.voiced ? fmt.tprintf("%s %+.0f cents", midi_name(int(math.round(t.now.midi))), (t.now.midi - math.round(t.now.midi)) * 100) : "")
		}
	}
	text(status, x, y + 20, 13, sc)

	// the map: one column per note, one row per measure
	chart := Rect{main.x + 118, y + 50, main.w - 132, main.h - (y + 50 - main.y) - 34}
	cols := n.high - n.low + 1
	cw := chart.w / f32(cols)
	harm_h := math.floor(chart.h * 0.36)
	row_h := (chart.h - harm_h - 5 * 8) / 5
	med, has := note_medians(n)
	fill({chart.x + f32(n.note - n.low) * cw, chart.y, cw, chart.h}, {1, .69, .125, .07})
	m := mouse_at()
	hover_take := -1
	// The harmonics picture: each note's harmonics at their own frequencies. A resonance of the mouth shows as a
	// level band of strong harmonics across neighbouring notes; the harmonics themselves climb with the pitch.
	{
		r := Rect{chart.x, chart.y, chart.w, harm_h}
		fill(r, {1, 1, 1, .02});border(r, EDGE)
		text("Harmonics", main.x + 12, r.y + 14, 13, INK)
		text("by frequency;", main.x + 12, r.y + 32, 11, DIM)
		text("bright = strong", main.x + 12, r.y + 46, 11, DIM)
		F_LO, F_HI :: 80.0, 5000.0
		fy :: proc(r: Rect, f: f64) -> f32 {return r.y + r.h * f32(1 - math.ln(f / F_LO) / math.ln(F_HI / F_LO))}
		for f in ([]f64{100, 200, 500, 1000, 2000, 3000}) {
			fill({r.x, fy(r, f), r.w, 1}, GRID)
			text(hz_label(f32(f)), chart.x - 8, fy(r, f), 10, DIM, .Right)
		}
		// each note: the run being sung if it has an attempt there, else the latest other one, faint
		pick: [128]int
		for &pk in pick do pk = -1
		for &k, i in n.takes {
			s, now := note_shown(n, &k)
			if !s || k.n_harm == 0 || k.midi < n.low || k.midi > n.high do continue
			cur := pick[k.midi]
			cur_now := false
			if cur >= 0 do _, cur_now = note_shown(n, &n.takes[cur])
			if cur < 0 || now || !cur_now do pick[k.midi] = i
			if i == n.sel do pick[k.midi] = i
		}
		if n.sel >= 0 && n.sel < len(n.takes) && n.takes[n.sel].n_harm > 0 do if s, _ := note_shown(n, &n.takes[n.sel]); s do pick[clamp(n.takes[n.sel].midi, 0, 127)] = n.sel
		clip(r)
		for note in n.low ..= n.high {
			i := pick[note]
			if i < 0 do continue
			k := &n.takes[i]
			_, now := note_shown(n, k)
			cx := r.x + (f32(note - n.low) + 0.5) * cw
			f0 := midi_hz(f64(k.sung))
			strongest := 0
			for h in 0 ..< k.n_harm do if k.harm[h] > k.harm[strongest] do strongest = h
			for h in 0 ..< k.n_harm {
				f := f0 * f64(h + 1)
				if f > F_HI do break
				a := clamp(1 + k.harm[h] / 36, 0, 1) // 0 dB bright, -36 dB gone
				if a <= 0.02 do continue
				c := h == strongest ? AMBER : Color{.45, .8, 1, 1}
				half := min(cw * 0.36, 12)
				fill({cx - half, fy(r, f) - 1.5 - 2 * a, 2 * half, 3 + 4 * a}, c * {1, 1, 1, a * a * (now ? 1 : 0.45)})
			}
			if cw > 16 do text(fmt.tprintf("%d", strongest + 1), cx, fy(r, f0 * f64(strongest + 1)) - 10, 10, AMBER * {1, 1, 1, now ? 1 : 0.5}, .Centre)
		}
		unclip()
	}
	for row, slot in NOTE_DRAWN {
		r := Rect{chart.x, chart.y + harm_h + 8 + f32(slot) * (row_h + 8), chart.w, row_h}
		fill(r, {1, 1, 1, .02});border(r, EDGE)
		text(NOTE_ROWS[row].name, main.x + 12, r.y + 14, 13, INK)
		// the range shown: what's there, with room
		lo, hi: f32 = 1e9, -1e9
		for &k in n.takes do if s, _ := note_shown(n, &k); s && k.midi >= n.low && k.midi <= n.high {
			v := note_value(&k, row)
			lo, hi = min(lo, v), max(hi, v)
		}
		if lo > hi do lo, hi = -10, 10
		if row == 4 do lo, hi = min(lo, -50), max(hi, 50)
		if row == 5 do lo, hi = 0, max(hi, 60)
		pad := max((14 - (hi - lo)) / 2, 2)
		if row != 5 do lo, hi = lo - pad, hi + pad
		y_of :: proc(r: Rect, v, lo, hi: f32) -> f32 {return r.y + r.h * (1 - (v - lo) / (hi - lo))}
		text(fmt.tprintf("%.0f", hi), chart.x - 8, r.y + 8, 10, DIM, .Right)
		text(fmt.tprintf("%.0f %s", lo, NOTE_ROWS[row].unit), chart.x - 8, r.y + r.h - 6, 10, DIM, .Right)
		if row == 4 do fill({r.x, y_of(r, 0, lo, hi), r.w, 1}, {1, 1, 1, .18})
		// today's middle, joined up
		prev: Vec
		prev_ok := false
		for note in n.low ..= n.high {
			if has[note] == 0 {prev_ok = false; continue}
			p := Vec{r.x + (f32(note - n.low) + 0.5) * cw, y_of(r, med[note][row], lo, hi)}
			if prev_ok do line(prev, p, 1.5, {.35, .85, .55, .7})
			prev, prev_ok = p, true
		}
		count: [128]int
		for &k, i in n.takes {
			s, now := note_shown(n, &k)
			if !s || k.midi < n.low || k.midi > n.high do continue
			c := count[k.midi]
			if now do count[k.midi] += 1
			p := Vec{r.x + (f32(k.midi - n.low) + 0.5) * cw + (now ? f32(c % 5 - 1) * min(cw * 0.16, 6) : 0), y_of(r, note_value(&k, row), lo, hi)}
			col := now ? INK : Color{.9, .91, .925, .25}
			if i == n.sel do col = AMBER
			if row == 5 && k.vib_ok && i != n.sel do col = now ? GOOD : GOOD * {1, 1, 1, .35}
			disc(p, i == n.sel ? 4.5 : 3, col)
			if abs(m.x - p.x) < 6 && abs(m.y - p.y) < 6 do hover_take = i
		}
	}
	for note in n.low ..= n.high {
		cx := chart.x + (f32(note - n.low) + 0.5) * cw
		pc := ((note % 12) + 12) % 12
		natural := pc == 0 || pc == 2 || pc == 4 || pc == 5 || pc == 7 || pc == 9 || pc == 11
		if cw > 26 || (natural && cw > 14) || pc == 0 do text(midi_name(note), cx, chart.y + chart.h + 14, 11, note == n.note ? AMBER : pc == 0 ? INK : DIM, .Centre)
	}
	if mouse_pressed() && !t.recording {
		if hover_take >= 0 {
			n.note = n.takes[hover_take].midi
			note_play(t, hover_take)
		} else if m.x >= chart.x && m.x < chart.x + chart.w && m.y >= chart.y && m.y < chart.y + chart.h + 24 do n.note = n.low + int((m.x - chart.x) / cw)
	}

	// this note's attempts
	sy := side.y + 20
	text(fmt.tprintf("%s on \"%s\", %s: today's attempts", midi_name(n.note), NOTE_VOWELS[n.vowel], NOTE_LOUD[n.loud]), side.x + 14, sy, 13, DIM)
	sy += 20
	shown := 0
	remove := -1
	for &k, i in n.takes {
		s, now := note_shown(n, &k)
		if !s || !now || k.midi != n.note do continue
		shown += 1
		if i == n.sel do fill({side.x + 6, sy - 4, side.w - 12, 58}, {1, .69, .125, .08})
		cents := (k.sung - f32(k.midi)) * 100
		where_ := abs(cents) > 600 ? fmt.tprintf("sang %s", midi_name(int(math.round(k.sung)))) : fmt.tprintf("%+.0f cents", cents)
		wobble := k.vib_ok ? fmt.tprintf("vibrato %.1f a second, %.0f cents%s", k.vib_rate, k.vib_extent, k.vib_share < 0.6 ? fmt.tprintf(", in %.0f%% of the note", k.vib_share * 100) : "") : fmt.tprintf("no regular vibrato (moves %.0f cents)", k.vib_extent)
		text(fmt.tprintf("%d.  %s · %s", shown, where_, wobble), side.x + 14, sy + 8, 13, INK)
		strongest := 0
		for h in 0 ..< k.n_harm do if k.harm[h] > k.harm[strongest] do strongest = h
		text(fmt.tprintf("loud %.0f · clear %.0f · ring %.0f dB · strongest: H%d (%.0f Hz)", k.level, k.clear, k.ring, strongest + 1, midi_hz(f64(k.sung)) * f64(strongest + 1)), side.x + 14, sy + 26, 12, DIM)
		if k.f1 > 0 do text(fmt.tprintf("F1 %.0f · F2 %.0f Hz", k.f1, k.f2), side.x + 14, sy + 42, 12, DIM)
		mu.push_id(&ui, uintptr(i + 1))
		if k.file != "" {
			at(side.x + side.w - 112, sy + 36, 50, 20)
			if button("Play") && !t.recording do note_play(t, i)
		}
		at(side.x + side.w - 56, sy + 36, 44, 20)
		if button("Drop") && !t.recording do remove = i
		mu.pop_id(&ui)
		sy += 62
	}
	if remove >= 0 {
		train_stop_play()
		if f := n.takes[remove].file; f != "" && !t.no_save do _ = os.remove(fmt.tprintf("%s/%s", train_dir(), f))
		ordered_remove(&n.takes, remove)
		n.sel = -1
		notes_save(t)
	}
	if shown == 0 do sy = wrapped("None yet. Two or three attempts on each note give a fair picture: the line on the map runs through the middle of them.", side.x + 14, sy + 8, side.w - 28, 12, DIM)

	// the same note on each vowel: which harmonics each one brings out
	{
		latest: [len(NOTE_VOWELS)]int
		for &l in latest do l = -1
		kinds := 0
		for &k, i in n.takes do if k.midi == n.note && k.n_harm > 0 do for name, vi in NOTE_VOWELS do if name == k.vowel {
			if latest[vi] < 0 do kinds += 1
			latest[vi] = i
		}
		if kinds >= 2 {
			sy += 14
			text(fmt.tprintf("%s on each vowel: harmonics 1 to 8", midi_name(n.note)), side.x + 14, sy, 13, DIM)
			sy += 14
			bx := side.x + 14
			H :: 64
			for li, vi in latest {
				if li < 0 do continue
				k := &n.takes[li]
				strongest := 0
				for h in 0 ..< k.n_harm do if k.harm[h] > k.harm[strongest] do strongest = h
				for h in 0 ..< min(8, k.n_harm) {
					bh := H * clamp(1 + k.harm[h] / 36, 0.03, 1)
					fill({bx + f32(h) * 8, sy + H - bh, 6, bh}, h == strongest ? AMBER : Color{.45, .8, 1, .8})
				}
				text(NOTE_VOWELS[vi], bx + 32, sy + H + 12, 12, vi == n.vowel ? INK : DIM, .Centre)
				bx += 74
			}
			sy += H + 22
		}
	}

	sy = max(sy + 16, side.y + side.h * 0.5)
	text("Across the range (this run)", side.x + 14, sy, 13, DIM)
	sy += 22
	lines := notes_findings(n, &med, &has)
	if len(lines) == 0 do sy = wrapped("Sing four or more notes and I'll say what stands out: the weakest and strongest, where the tone changes, where the mechanism switches.", side.x + 14, sy, side.w - 28, 12, DIM)
	for l in lines do sy = wrapped(l, side.x + 14, sy, side.w - 28, 13, INK) + 6
	if hover_take >= 0 {
		k := n.takes[hover_take]
		text(fmt.tprintf("%s %s · click to hear", k.date[5:], k.clock), m.x + 12, m.y - 10, 11, AMBER)
	}
}

// notes_findings: what stands out across today's notes.
notes_findings :: proc(n: ^Notes, med: ^[128][6]f32, has: ^[128]int) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	notes := make([dynamic]int, context.temp_allocator)
	for note in n.low ..= n.high do if has[note] > 0 do append(&notes, note)
	if len(notes) < 4 do return out[:]
	mid :: proc(notes: []int, med: ^[128][6]f32, row: int) -> f32 {
		v := make([]f32, len(notes), context.temp_allocator)
		for note, i in notes do v[i] = med[note][row]
		return median(v)
	}
	// loudness
	{
		lo, hi := notes[0], notes[0]
		for note in notes {
			if med[note][0] < med[lo][0] do lo = note
			if med[note][0] > med[hi][0] do hi = note
		}
		if d := med[hi][0] - med[lo][0]; d > 6 do append(&out, fmt.tprintf("Loudness: strongest on %s, weakest on %s, %.0f dB apart.", midi_name(hi), midi_name(lo), d))
		else do append(&out, fmt.tprintf("Loudness: even, within %.0f dB.", d))
	}
	for row in 1 ..= 2 {
		typical := mid(notes[:], med, row)
		worst := notes[0]
		for note in notes do if med[note][row] < med[worst][row] do worst = note
		if d := med[worst][row] - typical; d < -6 {
			append(&out, fmt.tprintf("%s: lowest on %s, %.0f dB under your usual.", NOTE_ROWS[row].name, midi_name(worst), -d))
		} else do append(&out, fmt.tprintf("%s: even across these notes.", NOTE_ROWS[row].name))
	}
	// the mechanism: the biggest step in the fundamental's share between neighbouring notes
	{
		best, at := f32(0), -1
		for i in 1 ..< len(notes) {
			if notes[i] - notes[i - 1] > 2 do continue
			if d := med[notes[i]][3] - med[notes[i - 1]][3]; abs(d) > abs(best) do best, at = d, i
		}
		if at > 0 && abs(best) >= 6 do append(&out, fmt.tprintf("Between %s and %s the fundamental's share %s %.0f dB: the sound changes character there (lighter above, if it rises).", midi_name(notes[at - 1]), midi_name(notes[at]), best > 0 ? "rises" : "falls", abs(best)))
	}
	// pitch
	{
		off := make([dynamic]string, context.temp_allocator)
		for note in notes do if c := med[note][4]; abs(c) > 30 do append(&off, fmt.tprintf("%s %+.0f", midi_name(note), c))
		if len(off) > 0 {
			s := "Pitch, off by more than 30 cents:"
			for o, i in off do if i < 6 do s = fmt.tprintf("%s %s%s", s, o, i < min(len(off), 6) - 1 ? "," : ".")
			append(&out, s)
		} else do append(&out, "Pitch: within 30 cents on every note.")
	}
	return out[:]
}
