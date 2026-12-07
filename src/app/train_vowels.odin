package app

// Train, vowels: where my own vowels sit, from the held notes. Each attempt below G4 is a dot at its first two
// resonances (F1 down the page, F2 across, as on a vowel chart), and each vowel's dots are joined from its lowest
// note to its highest, so the drift of the vowel as the pitch rises is a line.

import "core:fmt"
import "core:math"
import "core:slice"

@(rodata) VOWEL_COLS := [len(NOTE_VOWELS)]Color{{1, .69, .125, 1}, {.55, .85, .4, 1}, {.31, .784, 1, 1}, {1, .45, .4, 1}, {.72, .55, 1, 1}}

vowels_draw :: proc(t: ^Train, body: Rect) {
	n := &t.notes
	SIDE :: 420
	main := Rect{body.x, body.y, body.w - SIDE - GAP, body.h}
	side := Rect{main.x + main.w + GAP, body.y, SIDE, body.h}
	fill(main, PANEL);border(main, EDGE)
	fill(side, PANEL);border(side, EDGE)
	text("Your vowels, from the held notes (below G4)", main.x + 14, main.y + 20, 13, DIM)
	text("grey letters: average spoken male vowels · each line runs from a vowel's lowest note to its highest", main.x + 14, main.y + 38, 12, DIM)
	r := Rect{main.x + 60, main.y + 76, main.w - 90, main.h - 126}
	border(r, EDGE)
	for f1: f32 = 300; f1 <= 900; f1 += 100 {
		p := vowel_pos(r, f1, 2600)
		fill({r.x, p.y, r.w, 1}, GRID)
		text(fmt.tprintf("%.0f", f1), r.x - 8, p.y, 10, DIM, .Right)
	}
	for f2: f32 = 800; f2 <= 2400; f2 += 400 {
		p := vowel_pos(r, 200, f2)
		fill({p.x, r.y, 1, r.h}, GRID)
		text(fmt.tprintf("%.0f", f2), p.x, r.y + r.h + 12, 10, DIM, .Centre)
	}
	text("F1 (Hz): open ↓", main.x + 10, r.y - 8, 11, DIM)
	text("F2 (Hz): front ← → back", r.x + r.w / 2, r.y + r.h + 30, 11, DIM, .Centre)
	vowel_chart(r)

	sy := side.y + 20
	text("By vowel", side.x + 14, sy, 13, DIM)
	sy += 24
	m := mouse_at()
	hover := -1
	any := false
	for name, vi in NOTE_VOWELS {
		// this vowel's attempts, by note
		Pt :: struct {midi: int, f1, f2: f32, n: int}
		pts: [128]Pt
		for &k, i in n.takes {
			if k.vowel != name || k.f1 <= 0 || k.f2 <= 0 do continue
			// A resonance can only be read off harmonics that are there: with fewer than four within 30 dB of the
			// strongest (a high "oo" is nearly a pure tone), the reading is a guess, and is left off.
			strong := 0
			for h in 0 ..< k.n_harm do if k.harm[h] > -30 do strong += 1
			if k.n_harm > 0 && strong < 4 do continue
			p := vowel_pos(r, k.f1, k.f2)
			disc(p, 3, VOWEL_COLS[vi] * {1, 1, 1, .45})
			if abs(m.x - p.x) < 6 && abs(m.y - p.y) < 6 do hover = i
			q := &pts[clamp(k.midi, 0, 127)]
			q.f1 += k.f1;q.f2 += k.f2;q.n += 1
		}
		prev: Vec
		first, last := -1, -1
		f1s, f2s := make([dynamic]f32, context.temp_allocator), make([dynamic]f32, context.temp_allocator)
		for &q, midi in pts {
			if q.n == 0 do continue
			q.f1 /= f32(q.n);q.f2 /= f32(q.n)
			p := vowel_pos(r, q.f1, q.f2)
			if first >= 0 do line(prev, p, 2, VOWEL_COLS[vi])
			else do first = midi
			prev, last = p, midi
			if midi <= 60 { 	// the vowel itself: up to C4, before it is modified
				append(&f1s, q.f1)
				append(&f2s, q.f2)
			}
		}
		if first < 0 do continue
		any = true
		a, b := vowel_pos(r, pts[first].f1, pts[first].f2), vowel_pos(r, pts[last].f1, pts[last].f2)
		text(fmt.tprintf("%s %s", name, midi_name(first)), a.x + 8, a.y - 8, 12, VOWEL_COLS[vi])
		if last != first {
			ring(b, 5, 1.5, VOWEL_COLS[vi])
			text(midi_name(last), b.x + 8, b.y + 10, 12, VOWEL_COLS[vi])
		}
		disc({side.x + 20, sy}, 4, VOWEL_COLS[vi])
		text(fmt.tprintf("\"%s\"   %s to %s", name, midi_name(first), midi_name(last)), side.x + 32, sy, 14, INK)
		if len(f1s) > 0 {
			slice.sort(f1s[:]);slice.sort(f2s[:])
			f1, f2 := f1s[len(f1s) / 2], f2s[len(f2s) / 2]
			near, best := 0, f32(1e9)
			for v, i in VOWELS {
				d := math.abs(math.log2(f1 / v.f1)) * 2 + math.abs(math.log2(f2 / v.f2))
				if d < best do best, near = d, i
			}
			text(fmt.tprintf("up to C4: F1 %.0f, F2 %.0f Hz · nearest spoken vowel: %s (as in \"%s\")", f1, f2, VOWELS[near].s, VOWELS[near].like), side.x + 32, sy + 18, 12, DIM)
		}
		// the drift from bottom to top
		d1, d2 := pts[last].f1 - pts[first].f1, pts[last].f2 - pts[first].f2
		if last - first >= 5 do text(fmt.tprintf("from %s to %s: F1 %+.0f, F2 %+.0f Hz", midi_name(first), midi_name(last), d1, d2), side.x + 32, sy + 34, 12, DIM)
		sy += 62
	}
	if !any do wrapped("Nothing yet: sing some held notes on the Notes page, on two or three vowels. Each appears here at its own resonances.", side.x + 14, sy, side.w - 28, 13, DIM)
	else {
		sy += 6
		sy = wrapped("How to read it: down the page the mouth is more open (F1 higher); to the left the tongue is further forward (F2 higher). A vowel that keeps its place as the notes rise is being held; one whose line wanders is being changed, on purpose or not.", side.x + 14, sy, side.w - 28, 12, DIM) + 6
		wrapped("The readings get rougher towards G4, where the harmonics are too far apart to show the resonance between them. Notes with fewer than four real harmonics are left off: there is nothing to read the resonances from.", side.x + 14, sy, side.w - 28, 12, DIM)
	}
	if hover >= 0 {
		k := n.takes[hover]
		text(fmt.tprintf("%s on \"%s\": F1 %.0f, F2 %.0f", midi_name(k.midi), k.vowel, k.f1, k.f2), m.x + 12, m.y - 10, 12, INK)
		if mouse_pressed() && !t.recording do note_play(t, hover)
	}
}
