package app

// The game: the song's notes scroll towards the line; sing them.

import "../audio"
import "../dsp"
import "../song"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:slice"
import mu "vendor:microui"

SPEED :: 170 // pixels a second
NOW :: 0.3 // where the line is, across the highway
GRACE :: 6 // frames at a note's start that aren't scored
GREEN :: Color{.36, .85, .52, 1}
RED :: Color{1, .36, .34, 1}

Result :: struct {
	judged: bool,
	credit: f32, // 0..1
	off:    f32, // mean error in semitones
	vowel:  f32, // 0..1
}

Game :: struct {
	song:    ^song.Song,
	set_up:  bool,
	sung:    []f32, // my pitch at each of the song's frames (MIDI), 0 = silent
	forms:   [][3]f32, // my formants, likewise
	results: []Result,
	loop:    [2]i64, // song positions; no loop unless the second is later
	last:    int, // my latest frame
	shown:   f32, // the song time drawn at the line, in seconds
	lo, hi:  f32, // MIDI range
}

Score :: struct {
	points, streak, best, hit, judged: int,
	vowel: f32,
}

game_open :: proc(dir: string) {
	game_close()
	app.game.song = song.load(dir)
	app.screen = .Sing
}

game_close :: proc() {
	gm := &app.game
	audio.hold(&app.audio) // the audio thread must let go of the song first
	audio.source(&app.audio, nil, nil, 1)
	drill_close()
	song.destroy(gm.song)
	delete(gm.sung)
	delete(gm.forms)
	delete(gm.results)
	gm^ = {}
}

// use_song: play the song (not a take), at the chosen speed. Keeps the position.
use_song :: proc() {
	s := app.game.song
	v := song.Slow{s.vocal, s.backing}
	if app.speed != 100 {
		v = song.slow(s, app.speed)
		if v.vocal == nil {
			app.speed = 100
			v = {s.vocal, s.backing}
			app.live.msg = "This song has no slow version. Import it again."
		}
	}
	audio.source(&app.audio, v.vocal, v.backing, f64(app.speed) / 100)
}

speed_button :: proc() {
	if button(fmt.tprintf("Speed %d%%", app.speed), app.speed != 100) {
		app.speed = 75 if app.speed == 100 else 50 if app.speed == 75 else 100
		was := app.audio.playing && !app.audio.once
		use_song()
		intrinsics.atomic_store(&app.audio.playing, was)
	}
}

// game_ready finishes opening a song once it has loaded.
game_ready :: proc(gm: ^Game) -> bool {
	if gm.song == nil || !intrinsics.atomic_load(&gm.song.ready) || gm.song.failed do return false
	if gm.set_up do return true
	use_song()
	gm.sung = make([]f32, len(gm.song.frames))
	gm.forms = make([][3]f32, len(gm.song.frames))
	gm.results = make([]Result, len(gm.song.notes))
	// The range most notes sit in, so stray ones don't squash the rest
	gm.lo, gm.hi = 54, 72
	if n := len(gm.song.notes); n > 0 {
		m := make([]f32, n, context.temp_allocator)
		for v, i in gm.song.notes do m[i] = v.midi
		slice.sort(m)
		gm.lo, gm.hi = math.floor(m[n / 50]) - 3, math.ceil(m[n - 1 - n / 50]) + 3
	}
	gm.set_up = true
	return true
}

play_pause :: proc() {
	if !app.game.set_up do return
	if !app.audio.running do toggle_mic()
	e := &app.audio
	if e.playing {
		audio.hold(e)
		return
	}
	use_song()
	audio.hold(e)
	e.once, e.from, e.to = false, app.game.loop[0], app.game.loop[1]
	if e.pos >= i64(len(e.vocal)) do audio.seek(e, 0)
	intrinsics.atomic_store(&e.playing, e.running)
}

game_seek :: proc(seconds: f32) {
	audio.seek(&app.audio, i64(seconds * dsp.SR))
}

// error_at: how far pitch p is from the target, in semitones.
pitch_error :: proc(p, want: f32) -> f32 {
	d := p - want
	if app.live.set.any_octave do d -= 12 * math.round(d / 12)
	return d
}

// game_hear: one analysed mic frame. stamp is the song position playing when it ended.
game_hear :: proc(gm: ^Game, f: dsp.Frame, stamp: i32) {
	if !gm.set_up || stamp < 0 do return
	late := f64(app.live.set.latency_ms * dsp.SR / 1000 + song.LAG) * app.audio.speed
	i := (int(stamp) - int(late)) / dsp.HOP
	if i < 0 || i >= len(gm.sung) do return
	if i < gm.last { 	// went back: sing it again
		slice.zero(gm.sung[i:])
		for n, k in gm.song.notes do if n.last > i do gm.results[k] = {}
		gm.last = i
	}
	if i - gm.last > 50 do gm.last = i // jumped ahead: what was skipped isn't judged
	gm.sung[i] = song.midi(f.f0) if f.voiced else 0
	gm.forms[i] = f.forms
	for n, k in gm.song.notes {
		if n.last > gm.last && n.last <= i do gm.results[k] = judge(gm, n)
	}
	gm.last = i
}

judge :: proc(gm: ^Game, n: song.Note) -> (r: Result) {
	r.judged = true
	heard: f32
	for i in n.first + GRACE ..< n.last {
		p := gm.sung[i]
		if p == 0 do continue
		off := pitch_error(p, n.midi)
		r.off += off
		heard += 1
		// the nearest of the singer's vowels within 60 ms, as nobody is exactly in time
		v: f32
		for j in ([3]int{i - 6, i, i + 6}) {
			f := gm.song.frames[clamp(j, n.first, n.last - 1)]
			if f.voiced && f.forms[0] > 0 && gm.forms[i][0] > 0 do v = max(v, song.vowel_match(gm.forms[i], f.forms))
		}
		r.vowel += v
		// following the singer's own slides and vibrato counts too
		e := min(abs(off), abs(pitch_error(p, song.midi(gm.song.frames[i].f0))))
		r.credit += 1 if e <= 0.5 else 0.5 if e <= 1 else 0
	}
	r.credit /= f32(n.last - n.first - GRACE)
	if heard > 0 do r.off, r.vowel = r.off / heard, r.vowel / heard
	return
}

score :: proc(gm: ^Game) -> (s: Score) {
	for r in gm.results {
		if !r.judged do continue
		s.judged += 1
		if r.credit >= 0.6 {
			s.hit += 1
			s.streak += 1
		} else do s.streak = 0
		s.best = max(s.best, s.streak)
		// half for the pitch, half for the vowel (which counts only as far as the pitch is right)
		s.points += int(math.round(r.credit * (50 + 50 * r.vowel))) * multiplier(s.streak)
		s.vowel += r.vowel
	}
	if s.judged > 0 do s.vowel /= f32(s.judged)
	return
}
multiplier :: proc(streak: int) -> int {return 1 + min(streak / 8, 3)}

game_draw :: proc(gm: ^Game, l: ^Live, dt: f32) {
	if !game_ready(gm) {
		m := "Choose a song first (Songs, above)"
		if gm.song != nil do m = "Couldn't read that song. Try importing it again." if gm.song.failed && intrinsics.atomic_load(&gm.song.ready) else "Finding the notes…"
		text(m, g.w / 2, g.h / 2, 16, DIM, .Centre)
		return
	}
	e := &app.audio
	set := &l.set
	intrinsics.atomic_store(&e.vocal_vol, set.guide)
	intrinsics.atomic_store(&e.backing_vol, set.band)

	heard := f32(audio.position(e)) / dsp.SR - (set.latency_ms / 2000 * f32(e.speed) if e.playing else 0)
	if e.playing do gm.shown += dt * f32(e.speed)
	gm.shown = heard if abs(heard - gm.shown) > 0.15 || !e.playing else gm.shown + (heard - gm.shown) * 0.08
	length := f32(len(gm.song.frames)) / 100

	// toolbar
	x: f32 = NAV_END
	place(&x, 100);if button("Pause" if e.playing else "Play (space)", e.playing) do play_pause()
	place(&x, 66);if button("Restart") do game_seek(f32(gm.loop[0]) / dsp.SR if gm.loop[1] > gm.loop[0] else 0)
	place(&x, 84);if button("Loop start") {
		gm.loop = {audio.position(e), 0}
		e.to = 0
	}
	place(&x, 76);if button("Loop end", gm.loop[1] > gm.loop[0]) {
		if at := audio.position(e); gm.loop[1] > gm.loop[0] do gm.loop[1], e.to = 0, 0
		else if at > gm.loop[0] + dsp.SR / 2 {
			gm.loop[1] = at
			e.from, e.to = gm.loop[0], gm.loop[1]
			audio.seek(e, gm.loop[0])
		}
	}
	place(&x, 96);speed_button()
	place(&x, 90);mu.slider(&ui, &set.guide, 0, 1, 0.05, "Singer %.1f")
	if len(gm.song.backing) > 0 {
		place(&x, 84);mu.slider(&ui, &set.band, 0, 1, 0.05, "Band %.1f")
	}
	place(&x, 104);mu.slider(&ui, &set.latency_ms, 0, 400, 1, "Delay %.0f ms")
	place(&x, 78);if button("Set delay", app.delay.on) do delay_start()
	place(&x, 120);mu.checkbox(&ui, "Any octave", &set.any_octave)

	// score
	s := score(gm)
	text(app.live.msg if app.live.msg != "" else gm.song.title, P, 64, 14, AMBER if app.live.msg != "" else DIM)
	text(fmt.tprintf("%d", s.points), P, 94, 32, INK)
	if s.judged > 0 do text(fmt.tprintf("%d%% of notes hit · vowels %.0f%%", s.hit * 100 / s.judged, s.vowel * 100), P + 150, 98, 16, INK)
	if s.streak > 1 do text(fmt.tprintf("%d in a row  ×%d", s.streak, multiplier(s.streak)), P + 420, 98, 16, AMBER)
	if l.a.frame.voiced do text(note_name(l.a.frame.f0), g.w - P, 88, 32, INK, .Right)
	else do text(fmt.tprintf("best streak %d", s.best), g.w - P, 96, 14, DIM, .Right)

	overview(gm, {P, 120, g.w - 2 * P, 34}, length)
	bottom: f32 = 230
	highway(gm, {P, 164, g.w - 2 * P, g.h - 164 - bottom - GAP - P})

	// tone: mine against the singer's at the same moment
	ref := gm.song.frames[clamp(gm.last, 0, len(gm.song.frames) - 1)]
	y := g.h - bottom - P
	u := (g.w - 2 * P - 2 * GAP) / 3
	active := ref.voiced
	harmonics_panel(l, &ref.harm if active else nil, panel({P, y, u, bottom}, "Harmonic strengths · white: the singer"))
	vowel_panel(l, ref.forms[0] if active else 0, ref.forms[1] if active else 0, panel({P + u + GAP, y, u, bottom}, "Vowel map · ring: the singer"))
	r := panel({P + 2 * (u + GAP), y, u, bottom}, "Where the formants sit")
	text("you", r.x + r.w * .45, r.y + 14, 13, DIM, .Centre)
	text("singer", r.x + r.w * .8, r.y + 14, 13, DIM, .Centre)
	for k in 0 ..< 3 {
		ry := r.y + 50 + f32(k) * 44
		text(fmt.tprintf("F%d", k + 1), r.x + 10, ry, 18, FCOL[k])
		me := &l.a.frame
		if me.voiced && me.forms[k] > 0 do text(align_label(me.forms[k], me.f0), r.x + r.w * .45, ry, 18, INK, .Centre)
		if active && ref.forms[k] > 0 do text(align_label(ref.forms[k], ref.f0), r.x + r.w * .8, ry, 18, INK, .Centre)
	}
}

result_colour :: proc(r: Result) -> Color {
	if !r.judged do return {.35, .42, .56, 1}
	return GREEN if r.credit >= 0.6 else AMBER if r.credit >= 0.3 else {.62, .27, .28, 1}
}

// overview: the whole song; click to go there.
overview :: proc(gm: ^Game, r: Rect, length: f32) {
	fill(r, PANEL)
	if gm.loop[1] > gm.loop[0] {
		a, b := f32(gm.loop[0]) / dsp.SR / length, f32(gm.loop[1]) / dsp.SR / length
		fill({r.x + a * r.w, r.y, (b - a) * r.w, r.h}, {1, .69, .125, .2})
	} else if gm.loop[0] > 0 do fill({r.x + f32(gm.loop[0]) / dsp.SR / length * r.w, r.y, 2, r.h}, AMBER)
	for n, i in gm.song.notes {
		t := clamp((n.midi - gm.lo) / (gm.hi - gm.lo), 0, 1)
		fill({r.x + f32(n.first) / 100 / length * r.w, r.y + (r.h - 3) * (1 - t), max(f32(n.last - n.first) / 100 / length * r.w, 1), 3}, result_colour(gm.results[i]))
	}
	fill({r.x + gm.shown / length * r.w - 1, r.y, 2, r.h}, INK)
	border(r, EDGE)
	m := Vec{f32(ui.mouse_pos.x), f32(ui.mouse_pos.y)}
	if .LEFT in ui.mouse_pressed_bits && inside(r, m) do game_seek((m.x - r.x) / r.w * length)
}

highway :: proc(gm: ^Game, r: Rect) {
	fill(r, {.045, .052, .07, 1})
	clip(r)
	lane := r.h / (gm.hi - gm.lo)
	y_of :: proc(gm: ^Game, r: Rect, m: f32) -> f32 {return r.y + r.h * (1 - (m - gm.lo) / (gm.hi - gm.lo))}
	now := r.x + r.w * NOW
	x_of :: proc(gm: ^Game, now: f32, frame: f32) -> f32 {return now + (frame / 100 - gm.shown) * SPEED}
	for m := gm.lo; m <= gm.hi; m += 1 {
		y := y_of(gm, r, m)
		natural := len(NOTES[int(m) % 12]) == 1
		fill({r.x, y, r.w, 1}, {1, 1, 1, .07 if natural else .03})
		if natural do text(fmt.tprintf("%s%d", NOTES[int(m) % 12], int(m) / 12 - 1), r.x + 8, y, 11, DIM)
	}
	h := clamp(lane * 0.85, 8, 26)
	for n, i in gm.song.notes {
		x0, x1 := x_of(gm, now, f32(n.first)), x_of(gm, now, f32(n.last))
		if x1 < r.x || x0 > r.x + r.w do continue
		res := gm.results[i]
		c := result_colour(res)
		y := y_of(gm, r, n.midi)
		bar := Rect{x0, y - h / 2, x1 - x0 - 1, h}
		fill(bar, {c.r, c.g, c.b, .45})
		border(bar, c)
		if res.judged do fill({bar.x, bar.y + bar.h + 2, bar.w * res.vowel, 3}, FCOL[1])
		if res.judged && res.credit > 0 && abs(res.off) > 0.3 do text("flat" if res.off < 0 else "sharp", (x0 + x1) / 2, y - h / 2 - 9, 11, c, .Centre)
	}
	first := max(int((gm.shown - r.w * NOW / SPEED) * 100), 0)
	// the singer's actual pitch, then mine
	for pass in 0 ..< 2 {
		prev: Vec
		joined := false
		end := min(int((gm.shown + r.w / SPEED) * 100), len(gm.sung)) if pass == 0 else min(gm.last + 1, len(gm.sung))
		for i in first ..< end {
			f := gm.song.frames[i]
			p := gm.sung[i]
			if pass == 0 do p = song.midi(f.f0) if f.voiced && f.level > -50 else 0
			if p == 0 {
				joined = false
				continue
			}
			c := Color{.9, .91, .925, .3}
			if pass == 1 {
				c = {.31, .784, 1, 1}
				if f.voiced {
					off := pitch_error(p, song.midi(f.f0))
					if app.live.set.any_octave do p = song.midi(f.f0) + off
					c = GREEN if abs(off) <= 0.5 else AMBER if abs(off) <= 1 else RED
				}
			}
			q := Vec{x_of(gm, now, f32(i)), y_of(gm, r, p)}
			if joined && abs(q.y - prev.y) < 1.5 * lane do line(prev, q, 1.2 if pass == 0 else 3.5, c)
			prev, joined = q, true
		}
		if pass == 1 && joined do disc(prev, 6, {1, 1, 1, 1})
	}
	fill({now - 1, r.y, 2, r.h}, {1, 1, 1, .55})
	// the words: click one to practise it
	strip := Rect{r.x, r.y + r.h - 30, r.w, 30}
	fill(strip, {.067, .078, .102, .9})
	m := Vec{f32(ui.mouse_pos.x), f32(ui.mouse_pos.y)}
	for w, i in gm.song.words {
		x0, x1 := x_of(gm, now, f32(w.first)), x_of(gm, now, f32(w.last))
		if x1 < r.x || x0 > r.x + r.w do continue
		box := Rect{x0, strip.y + 3, max(x1 - x0 - 1, text_width(w.text, 14) + 6), 24}
		over := inside(box, m) && inside(r, m)
		fill(box, {1, .69, .125, .25} if over else {1, 1, 1, .06})
		text(w.text, x0 + 4, strip.y + 15, 14, INK)
		if over && .LEFT in ui.mouse_pressed_bits do drill_open(i)
	}
	unclip()
	border(r, EDGE)
}

inside :: proc(r: Rect, p: Vec) -> bool {return p.x >= r.x && p.x < r.x + r.w && p.y >= r.y && p.y < r.y + r.h}
