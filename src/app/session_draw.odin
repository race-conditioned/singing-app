package app

// Session: drawing. The take with its notes, the note-by-note and over-time views, and the other singer's panel.

import "../measure"
import "base:intrinsics"
import "core:fmt"
import "core:slice"
import mu "vendor:microui"

depth_word :: proc(d: f32) -> string {
	switch {
	case d > 15: return "A deep belt: the second harmonic far over the first"
	case d > 8: return "Belted: the second harmonic leads"
	case d > 3: return "Firm: the second harmonic just leads"
	case d > -3: return "Even: the first two harmonics level"
	}
	return "Light: the first harmonic leads"
}

// rough_word: what kind of roughness a note has, if any.
rough_word :: proc(n: measure.Note) -> string {
	switch {
	case n.sub > -14: return "A rattle: a tone sits between the harmonics, every other cycle different"
	case n.rough > 0.25 && n.clear < 18: return "Rasp: noise over the note, with the pitch still under it"
	case n.rough > 0.25: return "Breaks up: the pitch drops out for part of it"
	case n.clear < 14: return "Airy or noisy, but steady"
	}
	return ""
}

session_draw :: proc(s: ^Session, dt: f32) {
	session_ref_poll(s)
	if !intrinsics.atomic_load(&s.play.on) do s.playing = .None
	if s.tone_left > 0 {
		s.tone_left -= dt
		if s.tone_left <= 0 do notes_tone(0, false)
	}
	fill({0, 52, g.w, g.h - 52}, STAGE)
	LEFT :: 232
	RIGHT :: 348
	top: f32 = 52
	left := Rect{0, top, LEFT, g.h - top}
	right := Rect{g.w - RIGHT, top, RIGHT, g.h - top}
	mid := Rect{LEFT, top, g.w - LEFT - RIGHT, g.h - top}
	fill(left, WING)
	fill(right, WING)
	fill({left.w, top, 1, left.h}, RULE)
	fill({right.x, top, 1, right.h}, RULE)

	// ---- the bar across the top: the mic, and keeping ----
	x: f32 = NAV_END + 10
	live := app.audio.running
	text("Listening", x, 26, 13, live ? PAPER : MUTE)
	m := Rect{x + 70, 22, 90, 8}
	fill(m, RULE)
	if live && len(s.roll) > 0 do fill({m.x, m.y, m.w * clamp((s.roll[len(s.roll) - 1].level + 70) / 60, 0, 1), m.h}, BRASS)
	x += 172
	if !live {
		at(x, 10, 92, 32)
		if button("Start mic") do toggle_mic()
		x += 98
	}
	at(x, 10, 184, 32)
	if button(fmt.tprintf("Keep the last %d s (space)", s.keep)) do session_keep(s)
	x += 188
	for secs in S_KEEPS {
		at(x, 10, 40, 32)
		if button(fmt.tprintf("%d s", secs), s.keep == secs) do s.keep = secs
		x += 42
	}
	x += 8
	at(x, 10, 150, 32)
	if button("Keep each phrase", s.auto) do s.auto = !s.auto
	x += 154
	at(x, 10, 130, 32)
	if button("Say it in sound", s.sound) do s.sound = !s.sound

	// ---- left: today's takes, and the drills under them ----
	text("Takes", left.x + 18, left.y + 26, 20, PAPER, .Left, .Serif_Bold)
	DRILLS :: 5 * 30 + 44
	y := left.y + 52
	if len(s.takes) == 0 {
		y = wrapped("Sing without looking here. When something is worth a second look, press space and the last few seconds become a take.", left.x + 18, y + 4, left.w - 36, 13, MUTE)
	}
	for i := len(s.takes) - 1; i >= 0; i -= 1 {
		if y + 50 > left.y + left.h - DRILLS do break
		k := s.takes[i]
		row := Rect{left.x, y, left.w, 48}
		on := i == s.sel
		if on do fill(row, {BRASS.r, BRASS.g, BRASS.b, .12})
		if on do fill({row.x, row.y, 3, row.h}, BRASS)
		lo, hi := 200, 0
		for n in k.notes do lo, hi = min(lo, n.midi), max(hi, n.midi)
		text(k.clock, row.x + 18, row.y + 16, 15, on ? PAPER : MUTE, .Left, .Serif)
		span := lo == hi ? midi_name(lo) : fmt.tprintf("%s to %s", midi_name(lo), midi_name(hi))
		text(span, row.x + 70, row.y + 16, 14, PAPER)
		text(fmt.tprintf("%d held note%s, %.0f s", len(k.notes), len(k.notes) == 1 ? "" : "s", k.secs), row.x + 70, row.y + 34, 12, MUTE)
		if mouse_pressed() && inside(row, mouse_at()) && !on {
			session_select(s, i)
			s.view = .Take
		}
		y += 50
	}
	{
		dy := left.y + left.h - DRILLS
		fill({left.x, dy, left.w, 1}, RULE)
		text("Drills", left.x + 18, dy + 22, 16, PAPER, .Left, .Serif_Bold)
		dy += 38
		mu.push_id(&ui, "drills")
		for d in Drill_Kind {
			if d == .None do continue
			at(left.x + 14, dy, left.w - 28, 26)
			if button(DRILL_NAMES[d], s.drill == d) {
				s.drill = s.drill == d ? .None : d
				if s.drill != .None do s.auto, s.sound = true, true
				s.msg = ""
			}
			dy += 30
		}
		mu.pop_id(&ui)
	}

	// ---- right: the other singer ----
	session_ref_draw(s, right)

	// ---- middle ----
	c := Rect{mid.x + 28, mid.y + 22, mid.w - 56, mid.h - 44}
	if s.msg != "" do wrapped(s.msg, c.x, g.h - 26, c.w, 13, BRASS)
	{
		// three ways to look, top right of the middle
		vx := c.x + c.w - 318
		mu.push_id(&ui, "views")
		@(static, rodata) names := [3]string{"This take", "Note by note", "Over time"}
		for name, i in names {
			at(vx, c.y - 4, 102, 28)
			if button(name, int(s.view) == i) do s.view = type_of(s.view)(i)
			vx += 106
		}
		mu.pop_id(&ui)
	}
	if s.drill != .None {
		// the drill in hand: what to do, and the note it is on
		d := Rect{c.x, c.y + 34, c.w, 74}
		fill(d, {BRASS.r, BRASS.g, BRASS.b, .07})
		fill({d.x, d.y, 3, d.h}, BRASS)
		text(DRILL_NAMES[s.drill], d.x + 16, d.y + 18, 17, PAPER, .Left, .Serif_Bold)
		wrapped(DRILL_HOW[s.drill], d.x + 16, d.y + 40, d.w - 250, 12, MUTE)
		mu.push_id(&ui, "drill")
		bx := d.x + d.w - 226
		at(bx, d.y + 10, 28, 26);if button("<") do s.target = max(s.target - 1, 40)
		text(midi_name(s.target), bx + 60, d.y + 24, 24, BRASS, .Centre, .Serif_Bold)
		at(bx + 92, d.y + 10, 28, 26);if button(">") do s.target = min(s.target + 1, 84)
		at(bx + 128, d.y + 10, 84, 26)
		if button("Hear it") {
			notes_tone(s.target, true)
			s.tone_left = 1.0
		}
		mu.pop_id(&ui)
		c.y += 104
		c.h -= 104
	}
	switch s.view {
	case .Take: session_take_draw(s, c)
	case .Notes: session_notes_draw(s, c)
	case .Time: session_time_draw(s, c)
	}
}

session_take_draw :: proc(s: ^Session, c: Rect) {
	if s.sel < 0 {
		text("Nothing kept yet", c.x, c.y + 40, 34, PAPER, .Left, .Serif_Bold)
		wrapped("This page listens the whole time and marks nothing while you sing. Sit back, look away, sing. Press space afterwards and it shows what the notes were made of.", c.x, c.y + 86, min(c.w, 560), 15, MUTE)
		return
	}
	k := s.takes[s.sel]
	text(fmt.tprintf("Take at %s", k.clock), c.x, c.y + 12, 26, PAPER, .Left, .Serif_Bold)

	// the line of the take: time left to right, pitch up, a block for each held note
	rb := Rect{c.x, c.y + 44, c.w, 132}
	fill(rb, {0, 0, 0, .18})
	lo, hi: f32 = 200, 0
	for n in k.notes do lo, hi = min(lo, f32(n.midi)), max(hi, f32(n.midi))
	lo, hi = lo - 4, hi + 4
	py :: proc(r: Rect, lo, hi, m: f32) -> f32 {return r.y + r.h * (1 - (m - lo) / (hi - lo))}
	for mm := int(lo) + 1; mm < int(hi) + 1; mm += 1 {
		if mm % 12 != 0 && mm % 12 != 4 && mm % 12 != 7 && hi - lo > 10 do continue
		yy := py(rb, lo, hi, f32(mm))
		fill({rb.x, yy, rb.w, 1}, {1, 1, 1, .05})
		text(midi_name(mm), rb.x + 6, yy - 8, 10, MUTE)
	}
	for v, i in k.trace {
		if v <= lo || v >= hi do continue
		fill({rb.x + rb.w * f32(i) / f32(len(k.trace)) - 1, py(rb, lo, hi, v) - 1, 2, 2}, {PAPER.r, PAPER.g, PAPER.b, .45})
	}
	hops := max(int(k.secs * 100), 1)
	for n, i in k.notes {
		x0, x1 := rb.x + rb.w * f32(n.a) / f32(hops), rb.x + rb.w * f32(n.b) / f32(hops)
		yy := py(rb, lo, hi, f32(n.midi))
		blk := Rect{x0, yy - 9, max(x1 - x0, 6), 18}
		on := i == s.note
		fill(blk, on ? BRASS : Color{BRASS.r, BRASS.g, BRASS.b, .35})
		if x1 - x0 > 30 do text(midi_name(n.midi), x0 + 5, yy, 11, on ? STAGE : PAPER)
		hit := Rect{x0, rb.y, max(x1 - x0, 6), rb.h}
		if mouse_pressed() && inside(hit, mouse_at()) && !on {
			session_stop(s)
			s.note = i
			session_match(s)
		}
	}
	if s.note < 0 do return
	me := k.notes[s.note]

	// the note in view: its name, what it is made of, and how it reads
	ny := rb.y + rb.h + 30
	text(midi_name(me.midi), c.x, ny + 26, 72, BRASS, .Left, .Serif_Bold)
	nx := c.x + text_width(midi_name(me.midi), 72, .Serif_Bold) + 22
	text(fmt.tprintf("held %.1f s", me.secs), nx, ny + 4, 15, PAPER)
	text(depth_word(me.depth), nx, ny + 25, 15, PAPER)
	rw := rough_word(me)
	if rw != "" do text(rw, nx, ny + 46, 13, GHOST)
	wrapped(session_reading(s, me), nx, ny + (rw != "" ? 66 : 48), c.x + c.w - nx, 13, MUTE)

	them: ^measure.Note
	if s.ref_pick >= 0 && s.ref_pick < len(s.ref_notes) do them = &s.ref_notes[s.ref_pick]

	// the stack: eight harmonics, mine solid, theirs as a pale outline behind
	st := Rect{c.x, ny + 104, min(c.w * 0.42, 360), c.y + c.h - (ny + 104) - 34}
	if st.h > 110 {
		text("Harmonics 1 to 8, strongest at the top", st.x, st.y - 12, 12, MUTE)
		RANGE :: 40
		bw := st.w / measure.HARM
		for db := 0; db <= RANGE; db += 10 {
			yy := st.y + st.h * f32(db) / RANGE
			fill({st.x, yy, st.w, 1}, {1, 1, 1, .06})
			text(fmt.tprintf("%d", -db), st.x + st.w + 6, yy, 10, MUTE)
		}
		for i in 0 ..< measure.HARM {
			bx := st.x + bw * f32(i)
			if them != nil {
				h := st.h * (1 - clamp(-them.harm[i] / RANGE, 0, 1))
				border({bx + 4, st.y + st.h - h, bw - 8, max(h, 2)}, GHOST)
				fill({bx + 4, st.y + st.h - h, bw - 8, max(h, 2)}, {GHOST.r, GHOST.g, GHOST.b, .10})
			}
			h := st.h * (1 - clamp(-me.harm[i] / RANGE, 0, 1))
			fill({bx + bw * 0.3, st.y + st.h - h, bw * 0.4, max(h, 2)}, BRASS)
			text(fmt.tprintf("%d", i + 1), bx + bw / 2, st.y + st.h + 12, 12, MUTE, .Centre, .Serif)
		}
	}

	// the readings, mine and theirs
	rx := st.x + st.w + 56
	ry := ny + 100
	row :: proc(x, y: f32, name, what: string, mine: f32, them: ^f32, digits := "%.0f") {
		text(name, x, y, 14, PAPER)
		text(what, x, y + 17, 11, MUTE)
		text(fmt.tprintf(digits, mine), x + 290, y + 6, 26, BRASS, .Right, .Serif_Bold)
		if them != nil do text(fmt.tprintf(digits, them^), x + 370, y + 6, 26, GHOST, .Right, .Serif)
	}
	if rx + 370 < c.x + c.w + 20 {
		text("you", rx + 290, ry - 14, 12, BRASS, .Right)
		if them != nil do text("them", rx + 370, ry - 14, 12, GHOST, .Right)
		STEP :: 50
		rough_me := me.rough * 100
		rough_them: f32
		if them != nil do rough_them = them.rough * 100
		row(rx, ry + 12, "Closure", "2nd harmonic over the 1st, dB", me.depth, them != nil ? &them.depth : nil)
		row(rx, ry + 12 + STEP, "Arrival", "the same, in the first 0.3 s", me.early, them != nil ? &them.early : nil)
		row(rx, ry + 12 + 2 * STEP, "Fullness", "harmonics 3 to 5, dB under the top", me.full, them != nil ? &them.full : nil)
		row(rx, ry + 12 + 3 * STEP, "Forward band", "share at 1.4 to 2.1 kHz, dB", me.band, them != nil ? &them.band : nil)
		row(rx, ry + 12 + 4 * STEP, "Cleanness", "harmonics over the noise, dB", me.clear, them != nil ? &them.clear : nil)
		row(rx, ry + 12 + 5 * STEP, "Rough", "percent of the note with no clean pitch", rough_me, them != nil ? &rough_them : nil)
		row(rx, ry + 12 + 6 * STEP, "Loudness", "dBFS at this mic position", me.level, nil)
	}
}

all_my_notes :: proc(s: ^Session) -> []measure.Note {
	out := make([dynamic]measure.Note, context.temp_allocator)
	for k in s.history do for n in k.notes do append(&out, n)
	for k in s.takes do for n in k.notes do append(&out, n)
	return out[:]
}

// session_notes_draw: you and the singer, pitch by pitch.
session_notes_draw :: proc(s: ^Session, c: Rect) {
	text("Note by note", c.x, c.y + 12, 26, PAPER, .Left, .Serif_Bold)
	me := measure.pitch_stats(all_my_notes(s))
	them: [128]measure.Pitch_Stat
	have := s.ref != nil && s.ref_done && !s.ref.failed
	if have do them = measure.pitch_stats(s.ref_notes[:])
	y := wrapped(have ? "Every held note you have kept, against every held note in the song. Closure is the middle value on each pitch; \"belted\" is the share of the time the second harmonic led." : "Every held note you have kept. Choose a singer on the right to set theirs beside it.", c.x, c.y + 44, min(c.w, 640), 13, MUTE) + 16
	x0 := c.x + 64
	bw := c.w - 64 - 250
	text("closure", c.x, y, 11, MUTE)
	for d := 0; d <= 30; d += 10 do text(fmt.tprintf("%d dB", d), x0 + bw * f32(d) / 30, y, 11, MUTE, .Centre)
	text("you", x0 + bw + 70, y, 11, BRASS, .Right)
	if have do text("them", x0 + bw + 190, y, 11, GHOST, .Right)
	y += 16
	rows := 0
	for m := 84; m >= 48; m -= 1 {
		if me[m].n == 0 && them[m].n == 0 do continue
		if y + 30 > c.y + c.h do break
		rows += 1
		text(midi_name(m), c.x, y + 13, 18, PAPER, .Left, .Serif_Bold)
		for d := 0; d <= 30; d += 10 do fill({x0 + bw * f32(d) / 30, y, 1, 26}, {1, 1, 1, .05})
		if them[m].n > 0 {
			w := bw * clamp(them[m].depth / 30, 0, 1)
			border({x0, y + 2, max(w, 2), 22}, GHOST)
			fill({x0, y + 2, max(w, 2), 22}, {GHOST.r, GHOST.g, GHOST.b, .10})
			text(fmt.tprintf("%.0f, %.0f%% belted, %.0f s", them[m].depth, them[m].belted / max(them[m].secs, 0.01) * 100, them[m].secs), x0 + bw + 190, y + 13, 11, GHOST, .Right)
		}
		if me[m].n > 0 {
			w := bw * clamp(me[m].depth / 30, 0, 1)
			fill({x0, y + 8, max(w, 2), 10}, BRASS)
			text(fmt.tprintf("%.0f, %d note%s", me[m].depth, me[m].n, me[m].n == 1 ? "" : "s"), x0 + bw + 70, y + 13, 11, BRASS, .Right)
		}
		y += 30
	}
	if rows == 0 do text("Nothing kept yet.", c.x, y + 20, 15, MUTE)
}

// session_time_draw: one pitch followed over the days (the best, the middle, and how far apart the attempts were),
// and today take by take, where tiring shows as a falling line.
session_time_draw :: proc(s: ^Session, c: Rect) {
	text("Over time", c.x, c.y + 12, 26, PAPER, .Left, .Serif_Bold)
	all := all_my_notes(s)
	st := measure.pitch_stats(all)
	// the pitches there is something to show for, most sung first
	order := make([dynamic]int, context.temp_allocator)
	for m in 36 ..< 96 do if st[m].n > 0 do append(&order, m)
	if len(order) == 0 {
		wrapped("Nothing kept yet. Once there are takes, this follows one note over the days: your best, your usual, and how far apart the attempts are.", c.x, c.y + 50, min(c.w, 560), 14, MUTE)
		return
	}
	@(static) counts: [128]int
	for m in 0 ..< 128 do counts[m] = st[m].n
	slice.sort_by(order[:], proc(a, b: int) -> bool {return counts[a] > counts[b]})
	if s.pitch == 0 || st[s.pitch].n == 0 do s.pitch = order[0]
	x := c.x
	mu.push_id(&ui, "pitches")
	for m, i in order {
		if i >= 12 do break
		at(x, c.y + 36, 52, 26)
		if button(midi_name(m), s.pitch == m) do s.pitch = m
		x += 56
	}
	mu.pop_id(&ui)

	// by day
	Day :: struct {
		date: string,
		v:    [dynamic]f32,
	}
	days := make([dynamic]Day, context.temp_allocator)
	add :: proc(days: ^[dynamic]Day, list: []S_Take, pitch: int) {
		for k in list do for n in k.notes do if n.midi == pitch {
			if len(days) == 0 || days[len(days) - 1].date != k.date do append(days, Day{k.date, make([dynamic]f32, context.temp_allocator)})
			append(&days[len(days) - 1].v, n.depth)
		}
	}
	add(&days, s.history[:], s.pitch)
	add(&days, s.takes[:], s.pitch)
	ch := Rect{c.x + 30, c.y + 96, c.w - 30, (c.h - 96) * 0.46}
	text(fmt.tprintf("%s by day: closure, the best (top of the line), the usual (dot) and the least (bottom)", midi_name(s.pitch)), c.x, ch.y - 14, 12, MUTE)
	fill(ch, {0, 0, 0, .18})
	LO :: -10
	HI :: 30
	yv :: proc(r: Rect, v: f32) -> f32 {return r.y + r.h * (1 - (clamp(v, LO, HI) - LO) / (HI - LO))}
	for d := LO; d <= HI; d += 10 {
		fill({ch.x, yv(ch, f32(d)), ch.w, 1}, {1, 1, 1, d == 0 ? .14 : .05})
		text(fmt.tprintf("%d", d), ch.x - 8, yv(ch, f32(d)), 10, MUTE, .Right)
	}
	first := max(len(days) - 21, 0)
	slot := ch.w / f32(max(len(days) - first, 7))
	for d, i in days[first:] {
		slice.sort(d.v[:])
		cx := ch.x + slot * (f32(i) + 0.5)
		fill({cx - 1, yv(ch, d.v[len(d.v) - 1]), 2, max(yv(ch, d.v[0]) - yv(ch, d.v[len(d.v) - 1]), 2)}, {BRASS.r, BRASS.g, BRASS.b, .5})
		disc({cx, yv(ch, d.v[len(d.v) / 2])}, 4, BRASS)
		text(len(d.date) >= 10 ? d.date[5:] : d.date, cx, ch.y + ch.h + 12, 10, MUTE, .Centre)
		text(fmt.tprintf("%d", len(d.v)), cx, ch.y + 10, 10, MUTE, .Centre)
	}

	// today, take by take
	t2 := Rect{ch.x, ch.y + ch.h + 64, ch.w, c.y + c.h - (ch.y + ch.h + 64) - 20}
	if t2.h < 60 do return
	text(fmt.tprintf("%s today, in the order sung: a falling line is the voice tiring", midi_name(s.pitch)), c.x, t2.y - 14, 12, MUTE)
	fill(t2, {0, 0, 0, .18})
	for d := LO; d <= HI; d += 10 {
		fill({t2.x, yv(t2, f32(d)), t2.w, 1}, {1, 1, 1, d == 0 ? .14 : .05})
		text(fmt.tprintf("%d", d), t2.x - 8, yv(t2, f32(d)), 10, MUTE, .Right)
	}
	pts := make([dynamic]Vec, context.temp_allocator)
	clocks := make([dynamic]string, context.temp_allocator)
	for k in s.takes do for n in k.notes do if n.midi == s.pitch {
		append(&pts, Vec{0, n.depth})
		append(&clocks, k.clock)
	}
	if len(pts) == 0 {
		text("Not sung today.", t2.x + 12, t2.y + 20, 13, MUTE)
		return
	}
	prev: Vec
	for &p, i in pts {
		p = {t2.x + t2.w * (f32(i) + 0.5) / f32(max(len(pts), 8)), yv(t2, p.y)}
		if i > 0 do line(prev, p, 1.5, {BRASS.r, BRASS.g, BRASS.b, .6})
		disc(p, 3.5, BRASS)
		if i == 0 || i == len(pts) - 1 do text(clocks[i], p.x, t2.y + t2.h + 12, 10, MUTE, .Centre)
		prev = p
	}
}

session_ref_draw :: proc(s: ^Session, r: Rect) {
	mu.push_id(&ui, "ref")
	defer mu.pop_id(&ui)
	x, y := r.x + 20, r.y + 26
	text("Beside you", x, y, 20, PAPER, .Left, .Serif_Bold)
	y += 30
	if s.ref == nil && !s.choosing {
		y = wrapped("Put a singer next to your note: their harmonics behind yours, and their note played before yours at the same loudness.", x, y, r.w - 40, 13, MUTE)
		y += 10
	}
	if s.ref != nil {
		y = wrapped(s.ref_title, x, y, r.w - 40, 14, GHOST) + 6
		if !s.ref_done do text("Reading the song…", x, y + 8, 13, MUTE)
		else if s.ref.failed do text("That song couldn't be read.", x, y + 8, 13, MUTE)
		else do text(fmt.tprintf("%d held notes found", len(s.ref_notes)), x, y + 8, 12, MUTE)
		y += 26
	}
	at(x, y, 150, 30)
	if button(s.choosing ? "Close the list" : s.ref == nil ? "Choose a singer" : "Change singer") do s.choosing = !s.choosing
	y += 42
	if s.choosing {
		if len(app.songs.list) == 0 do wrapped("No songs yet. Import one on the Songs page and it appears here.", x, y, r.w - 40, 13, MUTE)
		if inside(r, mouse_at()) do s.scroll = clamp(s.scroll + int(ui.scroll_delta.y / 30), 0, max(len(app.songs.list) - 1, 0))
		for i in s.scroll ..< len(app.songs.list) {
			if y + 34 > r.y + r.h do break
			e := app.songs.list[i]
			row := Rect{r.x + 1, y, r.w - 1, 32}
			if inside(row, mouse_at()) {
				fill(row, {GHOST.r, GHOST.g, GHOST.b, .10})
				if mouse_pressed() {
					session_ref(s, e)
					s.choosing = false
				}
			}
			title := e.title
			for len(title) > 8 && text_width(title, 13) > r.w - 44 do title = title[:len(title) - 4]
			text(title, x, y + 16, 13, PAPER)
			y += 32
		}
		return
	}
	if s.ref == nil || !s.ref_done || s.ref.failed || s.sel < 0 || s.note < 0 || s.view != .Take do return
	me := s.takes[s.sel].notes[s.note]

	// play
	fill({r.x + 1, y - 8, r.w - 1, 1}, RULE)
	y += 6
	half := (r.w - 48) / 2
	if s.ref_pick >= 0 {
		at(x, y, r.w - 40, 34)
		if button(s.playing == .Both ? "Stop" : "Them, then you, round and round", s.playing == .Both) do session_play(s, .Both)
		y += 38
		at(x, y, r.w - 40, 34)
		if button(s.playing == .Three ? "Stop " : "…then you with their balance", s.playing == .Three) do session_play(s, .Three)
		y += 40
		at(x, y, half, 28)
		if button("Them alone", s.playing == .Theirs) do session_play(s, .Theirs)
		at(x + half + 8, y, half, 28)
		if button("You alone", s.playing == .Mine) do session_play(s, .Mine)
		y += 32
		at(x, y, r.w - 40, 28)
		if button("You with their balance, alone", s.playing == .Shaped) do session_play(s, .Shaped)
		y += 34
		y = wrapped("\"With their balance\" is your own recording with each harmonic raised or lowered to match theirs. It shows what the harmonics alone would change.", x, y + 6, r.w - 40, 11, MUTE) + 6
	} else {
		at(x, y, 140, 30)
		if button("Play your note", s.playing == .Mine) do session_play(s, .Mine)
		y += 40
		y = wrapped(fmt.tprintf("No held %s in this song. Pick another note of yours, or another singer.", midi_name(me.midi)), x, y + 4, r.w - 40, 13, MUTE) + 8
	}

	// their notes on this pitch: pick which one sits beside mine
	text(fmt.tprintf("Their %s, longest first", midi_name(me.midi)), x, y + 6, 12, MUTE)
	y += 24
	idx := make([dynamic]int, context.temp_allocator)
	for n, i in s.ref_notes do if n.midi == me.midi do append(&idx, i)
	slice.sort_by(idx[:], proc(a, b: int) -> bool {return session.ref_notes[a].secs > session.ref_notes[b].secs})
	for i in idx {
		if y + 40 > r.y + r.h do break
		n := s.ref_notes[i]
		row := Rect{r.x + 1, y, r.w - 1, 38}
		on := i == s.ref_pick
		if on do fill(row, {GHOST.r, GHOST.g, GHOST.b, .13})
		if on do fill({row.x, row.y, 3, row.h}, GHOST)
		at_s := n.a / 100
		text(fmt.tprintf("%d:%02d", at_s / 60, at_s % 60), x, y + 12, 15, on ? PAPER : MUTE, .Left, .Serif)
		text(fmt.tprintf("%.1f s", n.secs), x + 58, y + 12, 13, PAPER)
		text(fmt.tprintf("closure %.0f, fullness %.0f, cleanness %.0f", n.depth, n.full, n.clear), x + 58, y + 28, 11, MUTE)
		if mouse_pressed() && inside(row, mouse_at()) && !on {
			session_stop(s)
			s.ref_pick = i
		}
		y += 40
	}
}
