package app

// Train, warm up: a scale from a low note up to a top and back, then again with the top a little higher, and so
// on, until the singer says the closure is starting to go. Nothing is judged: the singer decides when it is
// enough. The whole thing is recorded with the place of each round, so that what "falling out of closure" looks
// like in this voice can be worked out from the recordings later.

import "../dsp"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import mu "vendor:microui"

@(rodata) WARM_SOUNDS := [?]string{"lips nearly closed", "hum", "oo", "ee", "ah"}
@(rodata) WARM_PATTERNS := [?]string{"scale", "every semitone"}
@(rodata) WARM_SPEEDS := [?]string{"slow", "medium", "quick"}
@(rodata) WARM_PER := [?]f32{1.0, 0.65, 0.42} // seconds a note
@(rodata) WARM_GUIDES := [?]string{"every note", "first note only", "off"}
WARM_MAX :: 84

Warm_Round :: struct {
	top: int,
	at:  f32, // seconds into the recording
}

Warm_Read :: struct {
	h12, level: f32, // first harmonic over second, dB; loudness, dBFS
	n:          int,
}

Warm_Session :: struct {
	date, clock: string,
	file:        string,
	sound:       string,
	pattern:     string,
	low, top:    int, // top: the last range sung
	rounds:      int,
	secs:        f32,
	closure:     bool, // the closure went at least once
	speed:       string,
	marks:       [dynamic]Warm_Round,
	slips:       [dynamic]Warm_Round, // each time the singer said the closure was going: the range, and when
}

Warm :: struct {
	log:     [dynamic]Warm_Session,
	loaded:  bool,
	low, first, widen, times: int,
	done:    int, // rounds sung at this range
	slips:   [dynamic]Warm_Round,
	pattern, speed, sound, guide: int,
	on:      bool,
	phase:   enum {Cue, Ready, Sing, Rest},
	timer:   f32,
	top:     int,
	round:   int,
	again:   bool, // the next round keeps this range
	rest_keep: bool, // the range for the next round is already set
	seq:     [128]int,
	n, at:   int,
	audio:   [dynamic]f32,
	marks:   [dynamic]Warm_Round,
	trace:   [dynamic][2]f32, // this round: how far through it, and the note heard
	// What each note of the round measured (its onset left out), and the last such reading for each note, to set
	// against the same note held on its own.
	slot:    [128]Warm_Read,
	scale:   [128]Warm_Read,
	live:    Warm_Read, // the note being sung now, smoothed
	live_m:  int,
	live_n:  int,
}

warm_load :: proc(t: ^Train) {
	w := &t.warm
	w.loaded = true
	w.low, w.first, w.widen, w.times = 48, 55, 2, 2
	w.speed = 1
	if data, err := os.read_entire_file(fmt.tprintf("%s/warm.json", train_dir()), context.allocator); err == nil do _ = json.unmarshal(data, &w.log)
	// carry on with the settings of the last time
	if n := len(w.log); n > 0 {
		k := w.log[n - 1]
		w.low = k.low
		if len(k.marks) > 0 do w.first = k.marks[0].top
		for name, i in WARM_SOUNDS do if name == k.sound do w.sound = i
		for name, i in WARM_PATTERNS do if name == k.pattern do w.pattern = i
	}
}

warm_save :: proc(t: ^Train) {
	if t.no_save do return
	_ = os.make_directory(train_dir())
	if data, err := json.marshal(t.warm.log[:], {pretty = true}, context.temp_allocator); err == nil do _ = os.write_entire_file(fmt.tprintf("%s/warm.json", train_dir()), data)
}

// warm_seq: the notes of a round, up to the top and back.
warm_seq :: proc(w: ^Warm) {
	w.n = 0
	add :: proc(w: ^Warm, m: int) {
		if w.n < len(w.seq) {w.seq[w.n] = m; w.n += 1}
	}
	if w.pattern == 1 {
		for m in w.low ..= w.top do add(w, m)
	} else {
		MAJOR := [7]int{0, 2, 4, 5, 7, 9, 11}
		for oct := 0;; oct += 12 {
			over := false
			for d in MAJOR {
				m := w.low + oct + d
				if m > w.top {over = true; break}
				add(w, m)
			}
			if over do break
		}
		if w.seq[w.n - 1] != w.top do add(w, w.top)
	}
	for i := w.n - 2; i >= 0 && w.n < len(w.seq); i -= 1 do add(w, w.seq[i])
}

warm_round :: proc(t: ^Train) {
	w := &t.warm
	warm_seq(w)
	clear(&w.trace)
	w.slot = {}
	append(&w.marks, Warm_Round{w.top, f32(len(w.audio)) / dsp.SR})
	w.at = 0
	w.phase, w.timer = .Cue, 0.9
	if w.guide != 2 do notes_tone(w.low, true)
	else do w.phase, w.timer = .Ready, 0.6
}

// warm_go: start, or stop without saying the closure went.
warm_go :: proc(t: ^Train) {
	w := &t.warm
	if w.on {
		warm_finish(t)
		return
	}
	if !app.audio.running && !t.no_save {
		t.msg = "The mic is off: press Start mic."
		return
	}
	train_stop_play()
	clear(&w.audio);clear(&w.marks);clear(&w.slips)
	w.on, w.again, w.round, w.done = true, false, 0, 0
	w.top = max(w.first, w.low + 2)
	t.msg = ""
	warm_round(t)
}

// warm_slip: the closure is going. Noted, and the range drops back two steps, so the warm-up carries on underneath.
warm_slip :: proc(t: ^Train) {
	w := &t.warm
	if !w.on do return
	append(&w.slips, Warm_Round{w.top, f32(len(w.audio)) / dsp.SR})
	notes_tone(0, false)
	w.top = max(w.top - 2 * w.widen, w.low + 2)
	w.again, w.done = false, 0
	w.round += 1
	w.phase, w.timer = .Rest, 2.5
	w.rest_keep = true
}

warm_finish :: proc(t: ^Train) {
	w := &t.warm
	if !w.on do return
	w.on = false
	notes_tone(0, false)
	// a start that was stopped before the first round was sung isn't a warm-up
	if w.round == 0 && w.phase != .Rest do return
	k: Warm_Session
	k.date, k.clock = today()
	k.sound, k.pattern = WARM_SOUNDS[w.sound], WARM_PATTERNS[w.pattern]
	k.low, k.top = w.low, w.top
	k.rounds = len(w.marks)
	k.secs = f32(len(w.audio)) / dsp.SR
	k.closure = len(w.slips) > 0
	k.speed = WARM_SPEEDS[w.speed]
	for m in w.marks do append(&k.marks, m)
	for m in w.slips do append(&k.slips, m)
	if !t.no_save {
		_ = os.make_directory(train_dir())
		k.file = fmt.aprintf("warm_%s_%s%s_%d.wav", k.date, k.clock[:2], k.clock[3:], len(w.log))
		for os.exists(fmt.tprintf("%s/%s", train_dir(), k.file)) do k.file = fmt.aprintf("x%s", k.file)
		take_write(fmt.tprintf("%s/%s", train_dir(), k.file), w.audio[:])
	}
	append(&w.log, k)
	warm_save(t)
}

warm_hear :: proc(t: ^Train, hop: []f32) {
	w := &t.warm
	// the note being sung, whether or not a round is running: steady for a fifth of a second before it counts
	if k := t.now; k.voiced {
		m := int(k.midi + 0.5)
		if m != w.live_m || abs(k.midi - f32(m)) > 0.4 do w.live_m, w.live_n = m, 0
		w.live_n += 1
		if w.live_n == 12 do w.live.h12, w.live.level = k.m[.H12], k.m[.Level]
		if w.live_n > 12 {
			w.live.h12 += (k.m[.H12] - w.live.h12) * 0.08
			w.live.level += (k.m[.Level] - w.live.level) * 0.08
		}
	} else do w.live_n = 0
	if !w.on do return
	if len(w.audio) < 30 * 60 * dsp.SR do append(&w.audio, ..hop)
	per := WARM_PER[w.speed]
	w.timer -= f32(dsp.HOP) / dsp.SR
	switch w.phase {
	case .Cue:
		if w.timer <= 0 {
			notes_tone(0, false)
			w.phase, w.timer = .Ready, 0.5
		}
	case .Ready:
		if w.timer <= 0 {
			w.phase, w.timer = .Sing, per
			if w.guide == 0 do notes_tone(w.seq[0], true)
		}
	case .Sing:
		if t.now.voiced {
			// a sound with one strong harmonic can be read an octave off: fold it to the note being sung
			m := t.now.midi
			for o in ([2]f32{-12, 12}) do if abs(m + o - f32(w.seq[w.at])) < 1.5 do m += o
			append(&w.trace, [2]f32{(f32(w.at) + 1 - w.timer / per) / f32(w.n), m})
			// measured once the note has arrived: not the first eighth of a second, and not while still sliding
			if w.timer < per - 0.12 && abs(m - f32(w.seq[w.at])) < 0.6 {
				r := &w.slot[w.at]
				r.h12 += t.now.m[.H12]
				r.level += t.now.m[.Level]
				r.n += 1
			}
		}
		if w.timer <= 0 {
			if r := w.slot[w.at]; r.n >= 12 do w.scale[w.seq[w.at]] = {r.h12 / f32(r.n), r.level / f32(r.n), r.n}
			w.at += 1
			if w.at >= w.n {
				w.at = w.n - 1
				notes_tone(0, false)
				w.phase, w.timer = .Rest, 2.5
			} else {
				w.timer += per
				if w.guide == 0 do notes_tone(w.seq[w.at], true)
			}
		}
	case .Rest:
		if w.timer <= 0 {
			if w.rest_keep do w.rest_keep = false
			else {
				w.done += 1
				if w.again do w.done -= 1
				else if w.done >= w.times {
					w.top = min(w.top + w.widen, WARM_MAX)
					w.done = 0
				}
				w.again = false
				w.round += 1
			}
			warm_round(t)
		}
	}
}

warm_draw :: proc(t: ^Train, body: Rect) {
	w := &t.warm
	if !w.loaded do warm_load(t)
	SIDE :: 400
	main := Rect{body.x, body.y, body.w - SIDE - GAP, body.h}
	side := Rect{main.x + main.w + GAP, body.y, SIDE, body.h}
	fill(main, PANEL);border(main, EDGE)
	fill(side, PANEL);border(side, EDGE)
	mu.push_id(&ui, "warm")
	defer mu.pop_id(&ui)

	// ---- the settings: two rows ----
	stepper :: proc(name: string, x: ^f32, y: f32, v: ^int, lo, hi: int, locked: bool) {
		mu.push_id(&ui, name)
		defer mu.pop_id(&ui)
		text(name, x^, y + 17, 12, DIM)
		x^ += text_width(name, 12) + 8
		at(x^, y, 26, 30);if button("<") && !locked do v^ = max(v^ - 1, lo)
		text(midi_name(v^), x^ + 52, y + 17, 18, INK, .Centre)
		at(x^ + 78, y, 26, 30);if button(">") && !locked do v^ = min(v^ + 1, hi)
		x^ += 122
	}
	choice :: proc(name: string, names: []string, x: ^f32, y: f32, v: ^int, locked: bool) {
		mu.push_id(&ui, name)
		defer mu.pop_id(&ui)
		text(name, x^, y + 17, 12, DIM)
		x^ += text_width(name, 12) + 8
		for s, i in names {
			bw := text_width(s, UI_SIZE) + 20
			at(x^, y, bw, 30)
			if button(s, v^ == i) && !locked do v^ = i
			x^ += bw + 4
		}
		x^ += 14
	}
	x, y := main.x + 12, main.y + 10
	stepper("From", &x, y, &w.low, 36, 60, w.on)
	w.first = clamp(w.first, w.low + 2, w.low + 24)
	stepper("first up to", &x, y, &w.first, w.low + 2, w.low + 24, w.on)
	choice("By", WARM_PATTERNS[:], &x, y, &w.pattern, w.on)
	{
		n := w.times - 1
		choice("Each range", {"x1", "x2", "x3"}, &x, y, &n, false)
		w.times = n + 1
		wide := w.widen - 1
		choice("then up", {"1", "2 semitones"}, &x, y, &wide, false)
		w.widen = wide + 1
	}
	x, y = main.x + 12, y + 38
	choice("On", WARM_SOUNDS[:], &x, y, &w.sound, w.on)
	choice("Speed", WARM_SPEEDS[:], &x, y, &w.speed, false)
	choice("Guide", WARM_GUIDES[:], &x, y, &w.guide, false)

	// ---- start, and the three things to say while it runs ----
	y += 46
	x = main.x + 12
	if !w.on {
		at(x, y, 170, 40)
		if button("Start (space)") do warm_go(t)
		text("Gently. Each round the top goes a little higher. You decide when it is enough.", x + 186, y + 22, 13, DIM)
	} else {
		at(x, y, 300, 40)
		if button("Closure is going: drop back a bit") do warm_slip(t)
		at(x + 310, y, 200, 40)
		if button("Stay on this range", w.again) do w.again = !w.again
		at(x + 520, y, 150, 40)
		if button("Finish (space)") do warm_go(t)
	}

	// ---- the round ----
	y += 62
	if !w.on && w.n == 0 {
		w.top = max(w.first, w.low + 2)
		warm_seq(w)
	}
	head := fmt.tprintf("Round %d: %s up to %s and back", w.round + 1, midi_name(w.low), midi_name(w.top))
	if !w.on do head = fmt.tprintf("First round: %s up to %s and back", midi_name(w.low), midi_name(max(w.first, w.low + 2)))
	text(head, main.x + 14, y, 24, INK)
	if w.on {
		say := ""
		switch w.phase {
		case .Cue: say = "Listen: your first note"
		case .Ready: say = "Ready"
		case .Sing: say = fmt.tprintf("Sing: %s", midi_name(w.seq[w.at]))
		case .Rest:
			next := w.top
			if !w.rest_keep && !w.again && w.done + 1 >= w.times do next = min(w.top + w.widen, WARM_MAX)
			say = fmt.tprintf("Breathe. Next up to %s%s.", midi_name(next), next == w.top && !w.rest_keep ? " again" : "")
		}
		text(say, main.x + main.w - 14, y, 20, AMBER, .Right)
	}
	r := Rect{main.x + 14, y + 26, main.w - 28, main.h - (y + 26 - main.y) - 14 - 74}
	if r.h > 80 && w.n > 0 {
		fill(r, {1, 1, 1, .02});border(r, EDGE)
		lo, hi := f32(w.low) - 1.5, f32(w.top) + 1.5
		row := r.h / (hi - lo)
		ypos :: proc(r: Rect, lo, hi, m: f32) -> f32 {return r.y + r.h * (1 - (m - lo) / (hi - lo))}
		// note names down the left, where there is room
		every := 1
		for row * f32(every) < 16 do every += 1
		for m := w.low; m <= w.top; m += every {
			yy := ypos(r, lo, hi, f32(m))
			fill({r.x + 40, yy, r.w - 40, 1}, {1, 1, 1, .05})
			text(midi_name(m), r.x + 8, yy, 11, DIM)
		}
		cw := (r.w - 48) / f32(w.n)
		for m, i in w.seq[:w.n] {
			yy := ypos(r, lo, hi, f32(m))
			h := clamp(row * 0.7, 4, 22)
			box := Rect{r.x + 44 + cw * f32(i) + 1, yy - h / 2, cw - 2, h}
			now := w.on && w.phase == .Sing && i == w.at
			done := w.on && (w.phase == .Rest || w.phase == .Sing && i < w.at)
			fill(box, now ? AMBER : done ? Color{1, 1, 1, .1} : Color{.31, .784, 1, .3})
		}
		// where the voice went: shown, not marked
		for p in w.trace {
			xx := r.x + 44 + (r.w - 48) * clamp(p[0], 0, 1)
			yy := ypos(r, lo, hi, clamp(p[1], lo, hi))
			fill({xx - 1.5, yy - 1.5, 3, 3}, INK)
		}
	}

	// ---- what each note measured, and the note being sung now against it ----
	if r.h > 80 && w.n > 0 {
		sy := r.y + r.h + 16
		text("1st/2nd", r.x, sy, 11, DIM)
		text("loud", r.x, sy + 16, 11, DIM)
		cw := (r.w - 48) / f32(w.n)
		for i in 0 ..< w.n {
			k := w.slot[i]
			if k.n < 12 do continue
			cx := r.x + 44 + cw * (f32(i) + 0.5)
			text(fmt.tprintf("%.0f", k.h12 / f32(k.n)), cx, sy, 11, INK, .Centre)
			text(fmt.tprintf("%.0f", k.level / f32(k.n)), cx, sy + 16, 11, DIM, .Centre)
		}
		sy += 38
		if w.live_n > 12 && t.now.voiced {
			say := fmt.tprintf("Now %s: 1st over 2nd harmonic %.0f dB, loudness %.0f.", midi_name(w.live_m), w.live.h12, w.live.level)
			if k := w.scale[clamp(w.live_m, 0, 127)]; k.n > 0 do say = fmt.tprintf("%s   In the scale it was %.0f dB at loudness %.0f.", say, k.h12, k.level)
			text(say, r.x, sy, 14, AMBER)
		} else do text("1st/2nd: the first harmonic over the second, in dB. A lower number is a firmer fold setting, a higher one lighter. Compare one sound with itself only. Hold any note on its own to set it against the scale.", r.x, sy, 11, DIM)
	}

	// ---- earlier warm-ups ----
	sy := side.y + 20
	text("Earlier warm-ups (newest first)", side.x + 14, sy, 13, DIM)
	sy += 22
	if len(w.log) == 0 do sy = wrapped("None yet. Each one is recorded whole, with where each round began, so we can look later at what changes as the range grows.", side.x + 14, sy + 6, side.w - 28, 12, DIM)
	remove := -1
	for i := len(w.log) - 1; i >= 0; i -= 1 {
		k := w.log[i]
		if sy + 46 > side.y + side.h do break
		text(fmt.tprintf("%s %s  %s, %s", k.date[5:], k.clock, k.sound, k.pattern), side.x + 14, sy + 8, 13, INK)
		high := k.top
		for m in k.marks do high = max(high, m.top)
		how := fmt.tprintf("up to %s", midi_name(high))
		if len(k.slips) > 0 {
			how = fmt.tprintf("%s · closure went at", how)
			for m in k.slips do how = fmt.tprintf("%s %s", how, midi_name(m.top))
		} else if k.closure do how = fmt.tprintf("%s · closure went there", how)
		text(fmt.tprintf("%d rounds, %.0f min %02.0f s · %s", k.rounds, k.secs / 60 - 0.5 if k.secs >= 60 else 0, f32(int(k.secs) % 60), how), side.x + 14, sy + 26, 11, k.closure ? GOOD : DIM)
		mu.push_id(&ui, uintptr(i + 1))
		at(side.x + side.w - 56, sy, 44, 20)
		if button("Drop") && !w.on do remove = i
		mu.pop_id(&ui)
		sy += 46
	}
	if remove >= 0 {
		if fl := w.log[remove].file; fl != "" && !t.no_save do _ = os.remove(fmt.tprintf("%s/%s", train_dir(), fl))
		ordered_remove(&w.log, remove)
		warm_save(t)
	}
}
