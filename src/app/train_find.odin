package app

// Train, find: one region of the sound, live, while a note is held. For finding by feel a shape of the mouth that
// words don't reach: hold the note, move one thing slowly, and watch what lifts the bar. The lines on it are where a
// reference singer's open vowels sit on the same note.

import "../dsp"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import mu "vendor:microui"

FIND_TRACE :: 1000 // 10 s
FIND_KEEPS := [?]int{5, 10, 20} // seconds kept: a note, a phrase, a long phrase
FIND_UP_LO, FIND_UP_HI :: 2100, 4000

Find :: struct {
	lo, hi:  f32, // the band, Hz
	now:     f32, // its share of the sound, dB, smoothed
	best:    f32, // the highest in the last few seconds
	best_age: f32,
	have:    bool,
	run:     int, // frames of voice in a row: the first third of a second is the onset, not the note
	trace:   [FIND_TRACE]f32, // newest last; 1 = no voice then
	level:   [FIND_TRACE]f32,
	audio:   [dynamic]f32, // the last few seconds, to keep when it's found
	secs:    int, // how many of them to keep (0: not chosen yet, 10)
	kept:    int,
	ref_harm: [dsp.HARMONICS]f32,
	up_now, up_best: f32, // the upper band (2.1 to 4 kHz), the same way
	kept_files: [dynamic]string, // this session's and earlier kept takes, newest first
	scanned: bool,
	play:    [dynamic]f32,
	playing_file: string,
}

Find_Ref :: struct {
	midi:      int,
	med, high: f32, // the band's share: typical, and at his brightest (90th percentile)
	up_med, up_high: f32, // the upper band's
	harm:      [dsp.HARMONICS]f32,
}

// Ronnie Radke's open vowels ("ah", "uh" shapes) in two piano versions, by note; band 1.4 to 2.1 kHz.
FIND_WHO :: "Radke"
@(rodata) FIND_REFS := [?]Find_Ref {
	{60, -13.6, -6.7, -19.2, -15.7, {-10, -4, 0, -7, -8, -13, -21, -30, -26, -24}},
	{62, -10.6, -3.3, -18.8, -14.3, {-13, 0, -6, -11, -10, -21, -29, -28, -22, -29}},
	{63, -10.6, -3.2, -19.8, -13.1, {-8, 0, -7, -13, -9, -23, -27, -30, -26, -36}},
	{65, -11.2, -4.7, -20.5, -13.9, {-9, 0, -8, -7, -20, -28, -30, -29, -38, -40}},
	{67, -8.9, -1.5, -15.8, -10.8, {-10, 0, -8, -8, -21, -26, -22, -30, -30, -23}},
	{68, -13.2, -5.2, -17.0, -10.6, {-12, 0, -6, -12, -21, -22, -23, -33, -24, -23}},
}

find_ref :: proc(midi: int) -> (r: Find_Ref, ok: bool) {
	best := 99
	for f in FIND_REFS do if abs(f.midi - midi) < best {
		best, r, ok = abs(f.midi - midi), f, true
	}
	return r, ok && best <= 2
}

find_init :: proc(f: ^Find) {
	if f.lo != 0 do return
	f.lo, f.hi = 1400, 2100
	for &v in f.trace do v = 1
	for &v in f.level do v = -100
	f.best_age = 99
}

find_hear :: proc(t: ^Train, hop: []f32) {
	f := &t.find
	find_init(f)
	append(&f.audio, ..hop)
	if len(f.audio) > (FIND_KEEPS[len(FIND_KEEPS) - 1] + 1) * dsp.SR do remove_range(&f.audio, 0, dsp.SR)
	copy(f.trace[:], f.trace[1:])
	copy(f.level[:], f.level[1:])
	fr := app.live.a.frame
	f.level[FIND_TRACE - 1] = fr.level
	f.run = fr.voiced ? f.run + 1 : 0
	if f.run < 35 { 	// no voice, or the breath and click of its start, which are bright whatever the vowel
		f.trace[FIND_TRACE - 1] = 1
		f.have = false
		f.best_age += 0.01
		return
	}
	db := app.live.a.db[:]
	sum :: proc(db: []f32, lo, hi: f32) -> (s: f32) {
		for b in int(lo / dsp.BIN_HZ) ..< min(int(hi / dsp.BIN_HZ), len(db)) do s += math.pow(10, db[b] / 10)
		return
	}
	v := 10 * math.log10(sum(db, f.lo, f.hi) / max(sum(db, 60, 8000), 1e-20) + 1e-12)
	fresh := f.best_age > 6
	f.now = f.have ? f.now + (v - f.now) * 0.2 : v
	f.have = true
	f.trace[FIND_TRACE - 1] = f.now
	up := 10 * math.log10(sum(db, FIND_UP_LO, FIND_UP_HI) / max(sum(db, 60, 8000), 1e-20) + 1e-12)
	f.up_now = fresh ? up : f.up_now + (up - f.up_now) * 0.2
	if fresh || f.up_now > f.up_best do f.up_best = f.up_now
	f.best_age += 0.01
	if fresh || f.now > f.best || f.best_age > 6 do f.best, f.best_age = f.now, 0
}

// find_keep: the last five seconds, saved for study.
find_keep :: proc(t: ^Train) {
	f := &t.find
	if len(f.audio) < dsp.SR do return
	if t.no_save {
		t.msg = "Kept (not saved in a check)."
		return
	}
	_ = os.make_directory(train_dir())
	date, clock := today()
	if f.secs == 0 do f.secs = 10
	from := max(len(f.audio) - f.secs * dsp.SR, 0)
	name := fmt.tprintf("find_%s_%s%s_%s_%d.wav", date, clock[:2], clock[3:], midi_name(t.notes.note), f.kept)
	take_write(fmt.tprintf("%s/%s", train_dir(), name), f.audio[from:])
	f.kept += 1
	inject_at(&f.kept_files, 0, strings.clone(name))
	t.msg = fmt.aprintf("Kept the last %d seconds as %s (best there: %.0f dB).", f.secs, name, f.best)
}

// find_play: a kept take, or the reference singer's clip.
find_play :: proc(t: ^Train, path, name: string) {
	f := &t.find
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil || len(data) <= 44 {
		t.msg = "That recording isn't there."
		return
	}
	defer delete(data)
	train_stop_play()
	clear(&f.play)
	for s in slice.reinterpret([]i16, data[44:]) do append(&f.play, f32(s) / 32768)
	f.playing_file = name
	train_play(f.play[:], 0)
}

find_scan :: proc(f: ^Find) {
	f.scanned = true
	dir, err := os.open(train_dir())
	if err != nil do return
	defer os.close(dir)
	infos, _ := os.read_dir(dir, -1, context.temp_allocator)
	for i in infos do if strings.has_prefix(i.name, "find_") && strings.has_suffix(i.name, ".wav") do append(&f.kept_files, strings.clone(i.name))
	slice.sort_by(f.kept_files[:], proc(a, b: string) -> bool {return a > b})
}

find_draw :: proc(t: ^Train, body: Rect) {
	f := &t.find
	n := &t.notes
	find_init(f)
	if !f.scanned do find_scan(f)
	fill(body, PANEL);border(body, EDGE)
	mu.push_id(&ui, "find")
	defer mu.pop_id(&ui)
	x, y := body.x + 12, body.y + 10
	at(x, y, 30, 34);if button("<") do n.note = max(n.note - 1, 36)
	text(midi_name(n.note), x + 76, y + 20, 30, INK, .Centre)
	at(x + 122, y, 30, 34);if button(">") do n.note = min(n.note + 1, 96)
	x += 166
	at(x, y, 110, 34)
	if button("Hear the note") {
		notes_tone(n.note, true)
		n.timer = 1.2
	}
	if app.audio.tone.f0 > 0 {
		n.timer -= 1.0 / 60
		if n.timer <= 0 do notes_tone(0, false)
	}
	x += 118
	at(x, y, 200, 34)
	if f.secs == 0 do f.secs = 10
	if button(fmt.tprintf("Keep the last %d s (space)", f.secs)) do find_keep(t)
	x += 204
	for secs in FIND_KEEPS {
		at(x, y, 44, 34)
		if button(fmt.tprintf("%d s", secs), f.secs == secs) do f.secs = secs
		x += 46
	}
	x += 6
	ref0, has0 := find_ref(n.note)
	if has0 {
		at(x, y, 110, 34)
		his := fmt.tprintf("ref/radke_%d.wav", ref0.midi)
		on := intrinsics.atomic_load(&t.playing) && f.playing_file == his
		if button(on ? "Stop" : fmt.tprintf("Hear his %s", midi_name(ref0.midi)), on) {
			if on do train_stop_play()
			else do find_play(t, fmt.tprintf("%s/%s", train_dir(), his), his)
		}
		x += 118
	}
	text(fmt.tprintf("Watching %.1f to %.1f kHz: harmonics 5 to 7 on D4, where your sound stops and %s's carries on.", f.lo / 1000, f.hi / 1000, FIND_WHO), x, y + 12, 12, DIM)
	text("Hold the note at an easy volume and move one thing at a time, slowly: tongue, jaw, lips. Try sliding from \"eh\" towards \"ah\".", x, y + 28, 12, DIM)

	ref, has_ref := find_ref(n.note)
	LO, HI :: -34.0, 0.0
	top, bottom := body.y + 70, body.y + body.h - 40
	y_of :: proc(v: f32, top, bottom: f32) -> f32 {return bottom - (clamp(v, LO, HI) - LO) / (HI - LO) * (bottom - top)}

	// the bar
	bar := Rect{body.x + 70, top, 110, bottom - top}
	fill(bar, {1, 1, 1, .03});border(bar, EDGE)
	for v := f32(LO); v <= HI; v += 6 {
		yy := y_of(v, top, bottom)
		text(fmt.tprintf("%.0f", v), bar.x - 8, yy, 10, DIM, .Right)
		fill({bar.x, yy, bar.w, 1}, GRID)
	}
	text("dB of the", body.x + 10, top - 4, 10, DIM)
	text("whole sound", body.x + 10, top + 8, 10, DIM)
	good := has_ref && f.have && f.now >= ref.med
	if f.have {
		yy := y_of(f.now, top, bottom)
		fill({bar.x + 4, yy, bar.w - 8, bottom - yy}, good ? GOOD : AMBER)
		text(fmt.tprintf("%.0f dB", f.now), bar.x + bar.w + 86, bottom - 30, 34, good ? GOOD : INK)
	}
	if f.best_age < 6 && f.best > LO {
		yy := y_of(f.best, top, bottom)
		fill({bar.x - 4, yy - 1, bar.w + 8, 2}, INK)
		text(fmt.tprintf("best lately %.0f", f.best), bar.x + bar.w + 86, yy, 11, INK)
	}

	text("forward", bar.x + bar.w / 2, bottom + 14, 11, INK, .Centre)
	text("1.4-2.1 kHz", bar.x + bar.w / 2, bottom + 28, 10, DIM, .Centre)
	// the upper band beside it: what volume and a firmer closure bring
	{
		ub := Rect{bar.x + bar.w + 16, top, 60, bottom - top}
		fill(ub, {1, 1, 1, .03});border(ub, EDGE)
		ok := has_ref && f.have && f.up_now >= ref.up_med
		if f.have {
			yy := y_of(f.up_now, top, bottom)
			fill({ub.x + 4, yy, ub.w - 8, bottom - yy}, ok ? GOOD : Color{.31, .784, 1, .9})
			text(fmt.tprintf("%.0f", f.up_now), ub.x + ub.w / 2, top + 14, 16, ok ? GOOD : INK, .Centre)
		}
		if has_ref do for v, i in ([2]f32{ref.up_med, ref.up_high}) {
			yy := y_of(v, top, bottom)
			fill({ub.x - 3, yy - 1, ub.w + 6, 2}, i == 0 ? GOOD : Color{.31, .784, 1, 1})
		}
		text("upper", ub.x + ub.w / 2, bottom + 14, 11, INK, .Centre)
		text("2.1-4 kHz", ub.x + ub.w / 2, bottom + 28, 10, DIM, .Centre)
	}
	// the last ten seconds
	tr := Rect{bar.x + bar.w + 230, top, body.w - (bar.x - body.x) - bar.w - 230 - 380, bottom - top}
	fill(tr, {1, 1, 1, .02});border(tr, EDGE)
	if has_ref {
		for v, i in ([2]f32{ref.med, ref.high}) {
			yy := y_of(v, top, bottom)
			dashed({bar.x, yy}, {tr.x + tr.w, yy}, 1.5, i == 0 ? GOOD : Color{.31, .784, 1, 1})
			text(i == 0 ? fmt.tprintf("%s, typical %.0f", FIND_WHO, v) : fmt.tprintf("%s at his brightest %.0f", FIND_WHO, v), tr.x + tr.w - 6, yy - 9, 11, i == 0 ? GOOD : Color{.31, .784, 1, 1}, .Right)
		}
		if ref.midi != n.note do text(fmt.tprintf("(lines are his %s: no open vowels of his on %s)", midi_name(ref.midi), midi_name(n.note)), tr.x + 8, top + 12, 11, DIM)
	} else do text("No reference near this note.", tr.x + 8, top + 12, 11, DIM)
	prev: Vec
	prev_ok := false
	for v, i in f.trace {
		if v > 0.5 {prev_ok = false; continue}
		p := Vec{tr.x + tr.w * f32(i) / (FIND_TRACE - 1), y_of(v, top, bottom)}
		if prev_ok do line(prev, p, 2, has_ref && v >= ref.med ? GOOD : AMBER)
		prev, prev_ok = p, true
	}
	// loudness underneath, so that "more" by pushing shows for what it is
	{
		lr := Rect{tr.x, bottom + 6, tr.w, 26}
		text("loudness", tr.x - 8, lr.y + 13, 10, DIM, .Right)
		pv: Vec
		for v, i in f.level {
			p := Vec{lr.x + lr.w * f32(i) / (FIND_TRACE - 1), lr.y + lr.h * (1 - clamp((v + 60) / 50, 0, 1))}
			if i > 0 do line(pv, p, 1, DIM)
			pv = p
		}
	}
	fr := app.live.a.frame
	if fr.voiced {
		m, c := note_of(fr.f0)
		text(fmt.tprintf("%s %+.0f cents", midi_name(m), c), tr.x + 8, bottom - 12, 14, m == n.note ? INK : BAD)
	}

	// the harmonics now, against his
	hp := Rect{body.x + body.w - 360, top, 346, math.floor((bottom - top) * 0.56)}
	fill(hp, {1, 1, 1, .02});border(hp, EDGE)
	text("Your harmonics now", hp.x + 10, hp.y + 14, 12, DIM)
	if has_ref {
		f.ref_harm = ref.harm
		text(fmt.tprintf("white lines: %s's open vowels on %s", FIND_WHO, midi_name(ref.midi)), hp.x + 10, hp.y + 30, 11, DIM)
	}
	harmonics_panel(&app.live, has_ref ? &f.ref_harm : nil, {hp.x + 8, hp.y + 44, hp.w - 16, hp.h - 54})

	// kept takes on this note, to hear the old shape against the new
	kp := Rect{hp.x, hp.y + hp.h + 8, hp.w, bottom - (hp.y + hp.h + 8)}
	fill(kp, {1, 1, 1, .02});border(kp, EDGE)
	text(fmt.tprintf("Kept on %s (newest first)", midi_name(n.note)), kp.x + 10, kp.y + 14, 12, DIM)
	ky := kp.y + 30
	tag := fmt.tprintf("_%s_", midi_name(n.note))
	shown := 0
	for name, i in f.kept_files {
		if !strings.contains(name, tag) do continue
		if ky + 26 > kp.y + kp.h do break
		on := intrinsics.atomic_load(&t.playing) && f.playing_file == name
		// find_DATE_HHMM_NOTE_N.wav
		label := len(name) > 20 ? fmt.tprintf("%s  %s:%s", name[10:15], name[16:18], name[18:20]) : name
		text(label, kp.x + 10, ky + 12, 12, on ? AMBER : INK)
		mu.push_id(&ui, uintptr(i + 1))
		at(kp.x + kp.w - 70, ky, 58, 22)
		if button(on ? "Stop" : "Play", on) {
			if on do train_stop_play()
			else do find_play(t, fmt.tprintf("%s/%s", train_dir(), name), name)
		}
		mu.pop_id(&ui)
		ky += 26
		shown += 1
	}
	if shown == 0 do text(fmt.tprintf("None yet: space keeps the last %d seconds.", f.secs), kp.x + 10, ky + 10, 11, DIM)
}
