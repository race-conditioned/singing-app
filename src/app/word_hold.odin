package app

// Learning one sound slowly: hold a frozen moment of it until my mouth is right, then follow it as it starts to move,
// then further, then faster.

import "../dsp"
import "../song"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:time"
import mu "vendor:microui"

Stage :: enum {Find, Move}

HOLD_TIME :: 1.5 // seconds to hold the frozen moment
LOCK_TIME :: 0.4 // seconds on the first vowel before it moves
ROOM :: 0.11 // F1 and F2, log ratio
PITCH_ROOM :: 0.75 // semitones

Hold :: struct {
	on:        bool,
	path:      []song.Point, // the singer's sound, every 10 ms, smoothed
	at, len:   int, // the stretch being learnt; len 0 = one frozen moment
	slow:      f32, // how many times slower than the singer
	stage:     Stage,
	held:      f32, // seconds right so far
	t:         f32, // frames into the move
	good, all: int,
	quiet:     int,
	smooth:    [4]dsp.History(9), // F1, F2, F3, pitch
	me:        [4]f32, // likewise, 0 = silent
	err:       [4]f32, // from the target, + higher. F3 is only shown: it depends too much on whose throat it is
	sum:       [2]f32, // of F1 and F2 errors over the move
	no_tone:   bool,
	shift:     f32, // semitones: learn it lower first
	msg:       string,
}

hold_start :: proc(d: ^Drill) {
	h := &app.hold
	hold_stop()
	if !app.audio.running do toggle_mic()
	sd := d.sounds[d.sel]
	frames := app.game.song.frames[d.first + sd.first:d.first + sd.last]
	path := make([dynamic]song.Point)
	for _, i in frames {
		p: song.Point
		n: f32
		for f in frames[max(i - 3, 0):min(i + 4, len(frames))] do if f.voiced && f.forms[0] > 0 {
			p.midi += song.midi(f.f0)
			p.forms += f.forms
			p.harm += f.harm
			p.ring += f.ring
			n += 1
		}
		if n > 0 do append(&path, song.Point{true, p.midi / n, p.forms / n, p.harm / n, p.ring / n})
	}
	if len(path) < 5 {
		delete(path)
		return
	}
	shift, no_tone := h.shift, h.no_tone
	h^ = {on = true, path = path[:], at = len(path) / 4, slow = 6, shift = shift, no_tone = no_tone}
	h.msg = "Sing along with the tone, and hold it. Breathe whenever you like."
}

hold_stop :: proc() {
	h := &app.hold
	app.audio.tone = {}
	delete(h.path)
	h^ = {shift = h.shift, no_tone = h.no_tone}
}

@(private = "file")
restart :: proc(h: ^Hold) {
	h.stage, h.held, h.t, h.good, h.all, h.sum = .Find, 0, 0, 0, 0, {}
}

@(private = "file")
target_at :: proc(h: ^Hold, t: f32) -> song.Point {
	i := clamp(h.at + int(t), 0, len(h.path) - 1)
	p, q, u := h.path[i], h.path[min(i + 1, len(h.path) - 1)], t - f32(int(t))
	return {true, math.lerp(p.midi, q.midi, u) + h.shift, p.forms + (q.forms - p.forms) * u, p.harm + (q.harm - p.harm) * u, math.lerp(p.ring, q.ring, u)}
}

// further: more of the sound; once it's whole, faster.
further :: proc(h: ^Hold) {
	restart(h)
	left := len(h.path) - h.at - h.len - 1
	if left > 0 {
		// enough to hear a change, 50 to 250 ms
		from := h.path[h.at + h.len].forms
		step := min(5, left)
		for step < min(25, left) {
			f := h.path[h.at + h.len + step].forms
			if max(abs(math.ln(f[0] / from[0])), abs(math.ln(f[1] / from[1]))) > 0.15 do break
			step += 1
		}
		if left - step < 5 do step = left
		h.len += step
		h.msg = "Good. Now hold the start until it's green, then follow it as it moves."
	} else if h.slow > 1 {
		h.slow = max(h.slow / 2, 1)
		h.msg = "Good. Same again, faster."
	} else do h.msg = "That's the whole sound at the singer's speed. Now sing the word: press space."
}

shorter :: proc(h: ^Hold) {
	restart(h)
	if h.slow < 6 do h.slow = min(h.slow * 2, 6)
	else do h.len = h.len - 12 if h.len > 16 else 0
}

hold_hear :: proc(h: ^Hold, f: dsp.Frame) {
	if !f.voiced || f.level < -50 {
		h.quiet += 1
		if h.quiet == 15 {
			h.me = {}
			for &s in h.smooth do s.n = 0
			if h.stage == .Move do restart(h)
		}
		return
	}
	h.quiet = 0
	for v, i in ([4]f32{f.forms[0], f.forms[1], f.forms[2], song.midi(f.f0)}) do h.me[i] = dsp.push(&h.smooth[i], v)

	// While it moves, anywhere it has been in the last third of a second counts: that's reaction time.
	best := max(f32)
	for back in 0 ..< (8 if h.stage == .Move else 1) {
		p := target_at(h, max(h.t - f32(back) * 5 / h.slow, 0))
		e := [4]f32{math.ln(h.me[0] / p.forms[0]), math.ln(h.me[1] / p.forms[1]), math.ln(h.me[2] / p.forms[2]), h.me[3] - p.midi}
		if app.live.set.any_octave do e[3] -= 12 * math.round(e[3] / 12)
		if c := max(abs(e[0]) / ROOM, abs(e[1]) / ROOM, abs(e[3]) / PITCH_ROOM); c < best do best, h.err = c, e
	}
	ok := best <= 1
	switch h.stage {
	case .Find:
		h.held = h.held + 0.01 if ok else max(h.held - 0.02, 0)
		if h.len == 0 {
			if h.held >= HOLD_TIME do further(h)
		} else if h.held >= LOCK_TIME {
			h.stage = .Move
			h.msg = "Follow it"
		}
	case .Move:
		h.t += 1 / h.slow
		h.all += 1
		if ok do h.good += 1
		h.sum += {h.err[0], h.err[1]}
		if h.t < f32(h.len) do return
		share, sum := f32(h.good) / f32(h.all), h.sum / f32(h.all)
		if share >= 0.7 do further(h)
		else {
			restart(h)
			j := 0 if abs(sum[0]) > abs(sum[1]) else 1
			h.msg = fmt.aprintf("%.0f%% of the way on target. Try again: your F%d was mostly too %s.", share * 100, j + 1, "high" if sum[j] > 0 else "low")
		}
	}
}

hold_draw :: proc(h: ^Hold, l: ^Live, left: f32) {
	x := left
	row :: proc(x: ^f32, w: f32) {
		at(x^, 254, w, 30)
		x^ += w + 8
	}
	row(&x, 80);if button("Easier") do shorter(h)
	row(&x, 80);if button("Further") do further(h)
	tone := !h.no_tone
	row(&x, 116);mu.checkbox(&ui, "Guide tone", &tone)
	h.no_tone = !tone
	row(&x, 190);mu.slider(&ui, &h.shift, -12, 0, 1, "Pitch %.0f semitones")
	text(fmt.tprintf("%.0f ms of %d ms, %.1f× slower", f32(h.len) * 10, len(h.path) * 10, h.slow) if h.len > 0 else "One frozen moment", x + 8, 269, 14, DIM)

	now := target_at(h, h.t)
	hz := 440 * math.pow(2, (now.midi - 69) / 12)
	// the guide tone: the singer's vowel at this moment
	tone_now: type_of(app.audio.tone)
	if !h.no_tone {
		tone_now.f0 = hz
		sum: f32
		for &a, k in tone_now.amps do if f := f32(k + 1) * hz; f < 6000 {
			a = math.pow(10, dsp.tract_db(now.forms, f) / 20)
			sum += a
		}
		for &a in tone_now.amps do a *= 0.22 / sum
	}
	app.audio.tone = tone_now

	top: f32 = 294
	hgt := g.h - top - P
	w := math.floor((g.w - 2 * P - GAP) * 0.62)
	each := (hgt * 0.76 - 3 * GAP) / 4
	for k in 0 ..< 4 do gauge(h, k, now, {P, top + f32(k) * (each + GAP), w, each})

	// where we are in the sound; click to start from another moment
	r := panel({P, top + hgt * 0.76 + GAP, w, hgt * 0.24 - GAP}, "The singer's F1 and F2 · click to choose the moment you start from")
	n := f32(len(h.path))
	fill({r.x + f32(h.at) / n * r.w, r.y, max(f32(h.len) / n * r.w, 3), r.h}, {1, .69, .125, .25})
	for p, i in h.path do if i > 0 do for k in 0 ..< 2 {
		y_of :: proc(r: Rect, f: f32) -> f32 {return r.y + r.h * (1 - math.ln(f / 250) / math.ln(f32(2800.0 / 250.0)))}
		line({r.x + f32(i - 1) / n * r.w, y_of(r, h.path[i - 1].forms[k])}, {r.x + f32(i) / n * r.w, y_of(r, p.forms[k])}, 2.5, FCOL[k])
	}
	fill({r.x + (f32(h.at) + h.t) / n * r.w - 1, r.y, 2, r.h}, INK)
	if m := (Vec{f32(ui.mouse_pos.x), f32(ui.mouse_pos.y)}); .LEFT in ui.mouse_pressed_bits && inside(r, m) {
		h.at, h.len, h.slow = clamp(int((m.x - r.x) / r.w * n), 0, len(h.path) - 1), 0, 6
		restart(h)
	}

	rx := P + w + GAP
	r = panel({rx, top, g.w - P - rx, hgt * 0.55}, fmt.tprintf("Put the white dot in the ring · like “%s”", like(now.forms)))
	vowel_chart(r)
	for p, i in h.path[h.at:min(h.at + h.len + 1, len(h.path))] do if i > 0 {
		q := h.path[h.at + i - 1].forms
		line(vowel_pos(r, q[0], q[1]), vowel_pos(r, p.forms[0], p.forms[1]), 4, {1, .69, .125, .5})
	}
	c := vowel_pos(r, now.forms[0], now.forms[1])
	ring(c, 20, 3, AMBER)
	need: f32 = HOLD_TIME if h.len == 0 else LOCK_TIME
	if h.stage == .Find do ring(c, 20 + 14 * (1 - min(h.held / need, 1)), 2, {.36, .85, .52, min(h.held / need * 2, 1)})
	if h.me[0] > 0 do disc(vowel_pos(r, h.me[0], h.me[1]), 8, {1, 1, 1, 1})

	// my spectrum, with the formants to hit as bands
	r = panel({rx, top + hgt * 0.55 + GAP, g.w - P - rx, hgt * 0.45 - GAP}, "Your sound now · bands: the formants to hit")
	axis := Axis{false, 4000}
	for f, k in now.forms {
		x0, x1 := r.x + r.w * axis_t(axis, f * (1 - ROOM)), r.x + r.w * axis_t(axis, f * (1 + ROOM))
		c := FCOL[k]
		fill({x0, r.y + 18, x1 - x0, r.h - 34}, {c.r, c.g, c.b, .28})
	}
	spectrum_panel(l, r, axis)
}

// gauge: my formant (or pitch) against the target, the green zone.
gauge :: proc(h: ^Hold, k: int, now: song.Point, box: Rect) {
	@(static, rodata) titles := [4]string{"F1", "F2", "F3 · not scored", "Pitch"}
	fill(box, PANEL)
	border(box, EDGE)
	r := Rect{box.x + 12, box.y, box.w - 24, box.h}
	text(titles[k], r.x, r.y + 16, 15, FCOL[k] if k < 3 else INK)
	want := fmt.tprintf("target %.0f Hz", now.forms[k]) if k < 3 else fmt.tprintf("target %s", note_name(440 * math.pow(2, (now.midi - 69) / 12)))
	text(want, r.x + r.w, r.y + 18, 18, AMBER, .Right)

	mid := r.x + r.w / 2
	bar := Rect{r.x, r.y + r.h * 0.58, r.w, 10}
	unit := r.w / 10 // one `room`
	fill(bar, EDGE)
	fill({mid - unit, bar.y, 2 * unit, bar.h}, {.36, .85, .52, .45})
	if h.me[0] == 0 {
		text("sing", mid, r.y + 20, 20, DIM, .Centre)
		return
	}
	e := h.err[k] / (PITCH_ROOM if k == 3 else ROOM)
	c := grade_colour(abs(e))
	disc({mid + clamp(e, -4.8, 4.8) * unit, bar.y + 5}, 10, c)
	if k < 3 do text(fmt.tprintf("you %.0f Hz  (%+.0f)", h.me[k], h.me[k] - now.forms[k]), mid, r.y + 20, 20, c, .Centre)
	else do text(fmt.tprintf("you %s  (%+.0f cents)", note_name(440 * math.pow(2, (h.me[k] - 69) / 12)), h.err[k] * 100), mid, r.y + 20, 20, c, .Centre)
	if k < 2 && abs(e) > 1 do text(fmt.tprintf("often: %s", how_to_fix(k, e > 0)), mid, bar.y + 23, 13, DIM, .Centre)
}

// hold_check (headless): a synthetic singer who follows the target, to see every step can be passed, then one who holds
// the wrong vowel, to see that it can't.
hold_check :: proc(args: []string) {
	game_open(args[1])
	for !game_ready(&app.game) && !app.game.song.failed do time.sleep(5 * time.Millisecond)
	n, _ := strconv.parse_int(args[2])
	drill_open(n)
	d, h := &app.drill, &app.hold
	d.sel, _ = strconv.parse_int(args[3])
	for wrong in ([2]bool{true, false}) {
		hold_start(d)
		phase: f64
		steps, was_len, was_slow := 0, h.len, h.slow
		ticks := 0
		for ; ticks < 12000 && !(h.slow == 1 && h.at + h.len == len(h.path) - 1); ticks += 1 {
			p := target_at(h, h.t)
			if wrong do p.forms = {p.forms[0] * 0.75, p.forms[1] * 1.3, p.forms[2]}
			hz := 440 * math.pow(2, (p.midi - 69) / 12)
			hop: [dsp.HOP]f32
			for &v in hop {
				phase += f64(hz) / dsp.SR
				for k := 1; f32(k) * hz < 5000; k += 1 do v += 0.04 * dsp.vowel_gain(f32(k) * hz, {p.forms[0], p.forms[1], p.forms[2], 3500}) / f32(k) * f32(math.sin(math.TAU * f64(k) * phase))
			}
			hear(hop[:], -1)
			if h.len != was_len || h.slow != was_slow do steps += 1
			was_len, was_slow = h.len, h.slow
			if !wrong && steps == 3 && h.stage == .Move && h.t > f32(h.len) / 2 && len(args) > 4 do return // for the picture
		}
		fmt.printfln("%s: %d steps passed in %.0f s, now %d of %d ms at %.1f× slower", "wrong vowel" if wrong else "right vowel", steps, f32(ticks) / 100, h.len * 10, len(h.path) * 10, h.slow)
	}
}
