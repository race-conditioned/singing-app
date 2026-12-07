package app

// Train, breath: one note held on one breath, timed. Air can't be measured at a mic, but how long a breath lasts
// at a given loudness can, and so can whether the tone stays clean while it lasts. The same note on a sound with
// the lips nearly closed (which helps the folds) and on an open vowel (which doesn't) shows what the folds leak
// when they are on their own.

import "../dsp"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import mu "vendor:microui"

@(rodata) BREATH_SOUNDS := [?]string{"lips nearly closed", "oo", "uh", "ah"}

Breath_Take :: struct {
	date, clock: string,
	file:        string,
	midi:        int,
	sound:       string,
	secs:        f32,
	level:       f32, // dBFS, the middle of it
	wander:      f32, // dB the loudness moved either side
	clear:       f32, // gaps between harmonics, dB: the first half and the last quarter
	clear_end:   f32,
	h12:         f32, // first harmonic over the second, dB
	cents:       f32, // off the note
}

Breath :: struct {
	takes:   [dynamic]Breath_Take,
	loaded:  bool,
	sound:   int,
	armed:   bool,
	holding: bool,
	run:     int,
	silent:  int,
	audio:   [dynamic]f32,
	level, clear, h12, midi: [dynamic]f32, // per 10 ms of the hold
	sm_clear, sm_h12: f32,
	last:    int, // the take just made, -1 none
}

breath_load :: proc(t: ^Train) {
	b := &t.breath
	b.loaded = true
	b.last = -1
	b.sound = 3
	if data, err := os.read_entire_file(fmt.tprintf("%s/breath.json", train_dir()), context.allocator); err == nil do _ = json.unmarshal(data, &b.takes)
}

breath_save :: proc(t: ^Train) {
	if t.no_save do return
	_ = os.make_directory(train_dir())
	if data, err := json.marshal(t.breath.takes[:], {pretty = true}, context.temp_allocator); err == nil do _ = os.write_entire_file(fmt.tprintf("%s/breath.json", train_dir()), data)
}

breath_go :: proc(t: ^Train) {
	b := &t.breath
	if b.armed {
		if b.holding do breath_done(t)
		b.armed, b.holding = false, false
		return
	}
	if !app.audio.running && !t.no_save {
		t.msg = "The mic is off: press Start mic."
		return
	}
	train_stop_play()
	clear(&b.audio);clear(&b.level);clear(&b.clear);clear(&b.h12);clear(&b.midi)
	b.armed, b.holding, b.run, b.silent = true, false, 0, 0
	t.msg = ""
}

breath_hear :: proc(t: ^Train, hop: []f32) {
	b := &t.breath
	k := t.now
	if k.voiced {
		b.sm_clear += (k.m[.Clear] - b.sm_clear) * 0.1
		b.sm_h12 += (k.m[.H12] - b.sm_h12) * 0.1
	}
	if !b.armed do return
	b.run = k.voiced ? b.run + 1 : 0
	if !b.holding {
		// keep a little before the voice, for the onset
		append(&b.audio, ..hop)
		if len(b.audio) > 30 * dsp.HOP do remove_range(&b.audio, 0, dsp.HOP)
		if b.run >= 10 do b.holding = true
		return
	}
	append(&b.audio, ..hop)
	b.silent = k.voiced ? 0 : b.silent + 1
	if k.voiced {
		append(&b.level, k.m[.Level])
		append(&b.clear, k.m[.Clear])
		append(&b.h12, k.m[.H12])
		append(&b.midi, k.midi)
	}
	if b.silent > 40 || len(b.level) > 150 * 100 do breath_done(t)
}

breath_done :: proc(t: ^Train) {
	b := &t.breath
	b.armed, b.holding = false, false
	n := len(b.level)
	if n < 300 {
		t.msg = "Under three seconds: not counted."
		return
	}
	k: Breath_Take
	k.date, k.clock = today()
	k.midi = t.notes.note
	k.sound = BREATH_SOUNDS[b.sound]
	k.secs = f32(n) / 100
	col := make([]f32, n, context.temp_allocator)
	copy(col, b.level[:])
	k.level = median(col)
	for v, i in b.level do col[i] = abs(v - k.level)
	k.wander = 1.4826 * median(col)
	copy(col[:n / 2], b.clear[:n / 2])
	k.clear = median(col[:n / 2])
	q := n - n / 4
	copy(col[:n - q], b.clear[q:])
	k.clear_end = median(col[:n - q])
	copy(col, b.h12[:])
	k.h12 = median(col)
	copy(col, b.midi[:])
	// the note may be read an octave off on a sound with one strong harmonic: fold it
	m := median(col)
	for abs(m - f32(k.midi)) > 6 do m += m < f32(k.midi) ? 12 : -12
	k.cents = (m - f32(k.midi)) * 100
	if !t.no_save {
		_ = os.make_directory(train_dir())
		k.file = fmt.aprintf("breath_%s_%s%s_%d_%d.wav", k.date, k.clock[:2], k.clock[3:], k.midi, len(b.takes))
		take_write(fmt.tprintf("%s/%s", train_dir(), k.file), b.audio[:])
	}
	append(&b.takes, k)
	b.last = len(b.takes) - 1
	breath_save(t)
}

breath_draw :: proc(t: ^Train, body: Rect) {
	b := &t.breath
	n := &t.notes
	if !b.loaded do breath_load(t)
	SIDE :: 470
	main := Rect{body.x, body.y, body.w - SIDE - GAP, body.h}
	side := Rect{main.x + main.w + GAP, body.y, SIDE, body.h}
	fill(main, PANEL);border(main, EDGE)
	fill(side, PANEL);border(side, EDGE)
	mu.push_id(&ui, "breath")
	defer mu.pop_id(&ui)
	x, y := main.x + 12, main.y + 10
	at(x, y, 30, 34);if button("<") && !b.armed do n.note = max(n.note - 1, 36)
	text(midi_name(n.note), x + 76, y + 20, 30, INK, .Centre)
	at(x + 122, y, 30, 34);if button(">") && !b.armed do n.note = min(n.note + 1, 96)
	x += 166
	at(x, y, 110, 34)
	if button("Hear the note") && !b.armed {
		notes_tone(n.note, true)
		n.timer = 1.2
	}
	if app.audio.tone.f0 > 0 {
		n.timer -= 1.0 / 60
		if n.timer <= 0 do notes_tone(0, false)
	}
	x += 122
	for name, i in BREATH_SOUNDS {
		w := text_width(name, UI_SIZE) + 22
		at(x, y, w, 34)
		if button(name, b.sound == i) && !b.armed do b.sound = i
		x += w + 4
	}
	x += 8
	at(x, y, 150, 34)
	if button(b.holding ? "Stop (space)" : b.armed ? "Waiting for you…" : "Start (space)", b.armed) do breath_go(t)
	text("One breath, one note, an easy steady volume. Stop when it wavers: don't squeeze out the end.", main.x + 14, y + 52, 12, DIM)

	// the clock
	secs := f32(len(b.level)) / 100
	if !b.armed && b.last >= 0 do secs = b.takes[b.last].secs
	text(fmt.tprintf("%.1f", secs), main.x + main.w / 2, main.y + 150, 96, b.holding ? AMBER : INK, .Centre)
	text("seconds", main.x + main.w / 2, main.y + 210, 14, DIM, .Centre)

	// three meters
	meter :: proc(r: Rect, name, left, right: string, v, lo, hi: f32, on: bool, mark: f32 = -999, mark_label := "") {
		text(name, r.x, r.y - 10, 13, INK)
		fill(r, {1, 1, 1, .04});border(r, EDGE)
		text(left, r.x, r.y + r.h + 12, 11, DIM)
		text(right, r.x + r.w, r.y + r.h + 12, 11, DIM, .Right)
		if mark > -900 {
			mx := r.x + r.w * clamp((mark - lo) / (hi - lo), 0, 1)
			fill({mx - 1, r.y - 4, 2, r.h + 8}, GOOD)
			text(mark_label, mx, r.y + r.h + 12, 11, GOOD, .Centre)
		}
		if !on do return
		px := r.x + r.w * clamp((v - lo) / (hi - lo), 0, 1)
		fill({px - 4, r.y + 2, 8, r.h - 4}, AMBER)
		text(fmt.tprintf("%.0f", v), px, r.y - 10, 12, AMBER, .Centre)
	}
	live := t.now.voiced
	mw := main.w - 120
	mx := main.x + 60
	// what the last hold on this note and sound measured, as the mark to match
	prev_level: f32 = -999
	for k in b.takes do if k.midi == n.note do prev_level = k.level
	meter({mx, main.y + 270, mw, 26}, "Loudness", "quiet", "loud", t.now.m[.Level], -55, -5, live, prev_level, "last hold here")
	meter({mx, main.y + 350, mw, 26}, "Tone", "scratchy or airy", "clean", b.sm_clear, 5, 40, live)
	meter({mx, main.y + 430, mw, 26}, "Folds", "pressed", "letting air through", b.sm_h12, -20, 25, live)
	text("Folds: the first harmonic against the second. It also shifts with the vowel, so compare like with like.", mx, main.y + 482, 11, DIM)

	// the hold just made: loudness and tone through it
	if n_l := len(b.level); n_l > 100 {
		r := Rect{mx, main.y + 520, mw, main.h - 560}
		if r.h > 60 {
			fill(r, {1, 1, 1, .02});border(r, EDGE)
			text("This hold: loudness (white) and tone (green), start to end", r.x + 8, r.y + 12, 11, DIM)
			pl, pc: Vec
			for i := 0; i < n_l; i += max(n_l / int(r.w), 1) {
				xx := r.x + r.w * f32(i) / f32(n_l)
				a := Vec{xx, r.y + r.h * (1 - clamp((b.level[i] + 55) / 50, 0, 1))}
				// tone over a quarter second: frame by frame it jumps about
				cs: f32
				cn := 0
				for j in max(i - 12, 0) ..< min(i + 13, n_l) {cs += b.clear[j]; cn += 1}
				c := Vec{xx, r.y + r.h * (1 - clamp((cs / f32(cn) - 5) / 35, 0, 1))}
				if i > 0 {
					line(pl, a, 1.5, INK)
					line(pc, c, 1.5, GOOD)
				}
				pl, pc = a, c
			}
		}
	}

	// the log for this note
	sy := side.y + 20
	text(fmt.tprintf("%s: one breath on each sound", midi_name(n.note)), side.x + 14, sy, 13, DIM)
	sy += 22
	best: [len(BREATH_SOUNDS)]f32
	for k in b.takes do if k.midi == n.note do for name, i in BREATH_SOUNDS do if name == k.sound do best[i] = max(best[i], k.secs)
	for name, i in BREATH_SOUNDS {
		text(name, side.x + 14, sy + 8, 13, i == b.sound ? INK : DIM)
		if best[i] > 0 {
			bw := (side.w - 230) * min(best[i] / 60, 1)
			fill({side.x + 160, sy, bw, 16}, i == 0 ? Color{.31, .784, 1, .8} : AMBER * {1, 1, 1, .8})
			text(fmt.tprintf("%.0f s", best[i]), side.x + 166 + bw, sy + 8, 13, INK)
		} else do text("not yet", side.x + 160, sy + 8, 12, DIM)
		sy += 24
	}
	if best[0] > 0 && best[3] > 0 {
		sy += 6
		sy = wrapped(fmt.tprintf("\"ah\" lasts %.0f%% as long as the closed-lip sound. Closed lips slow the air by themselves, so it will never be 100%%; what matters is this number rising over days, at the same loudness.", best[3] / best[0] * 100), side.x + 14, sy + 6, side.w - 28, 12, INK)
	}
	sy += 14
	text("Every hold on this note (newest first)", side.x + 14, sy, 13, DIM)
	sy += 18
	remove := -1
	for i := len(b.takes) - 1; i >= 0; i -= 1 {
		k := b.takes[i]
		if k.midi != n.note do continue
		if sy + 44 > side.y + side.h do break
		if i == b.last do fill({side.x + 6, sy - 4, side.w - 12, 42}, {1, .69, .125, .08})
		text(fmt.tprintf("%s %s  %s: %.1f s", k.date[5:], k.clock, k.sound, k.secs), side.x + 14, sy + 8, 13, INK)
		fade := k.clear_end - k.clear
		text(fmt.tprintf("loud %.0f (±%.1f) · tone %.0f, %s · folds %+.0f · %+.0f cents", k.level, k.wander, k.clear, fade < -4 ? fmt.tprintf("%.0f by the end", k.clear_end) : "held to the end", k.h12, k.cents), side.x + 14, sy + 26, 11, DIM)
		mu.push_id(&ui, uintptr(i + 1))
		at(side.x + side.w - 56, sy, 44, 20)
		if button("Drop") && !b.armed do remove = i
		mu.pop_id(&ui)
		sy += 46
	}
	if remove >= 0 {
		if fl := b.takes[remove].file; fl != "" && !t.no_save do _ = os.remove(fmt.tprintf("%s/%s", train_dir(), fl))
		ordered_remove(&b.takes, remove)
		b.last = -1
		breath_save(t)
	}
}
