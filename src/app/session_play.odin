package app

// Session: the other singer beside a take, and everything that plays: my note, theirs, both in turn, and my own
// note reshaped to their balance.

import "../audio"
import "../dsp"
import "../measure"
import "../song"
import "base:intrinsics"
import "core:math"

session_synth :: proc(user: rawptr, out: []f32) {
	s := (^Session)(user)
	for &v in out do v = 0
	if !intrinsics.atomic_load(&s.play.on) do return
	pos := intrinsics.atomic_load(&s.play.pos)
	buf := s.play.buf
	if len(buf) == 0 do return
	for &v in out {
		if pos >= i64(len(buf)) {
			if !s.play.loop {
				intrinsics.atomic_store(&s.play.on, false)
				break
			}
			pos = 0 // side by side goes round until stopped
		}
		v = buf[pos]
		pos += 1
	}
	intrinsics.atomic_store(&s.play.pos, pos)
}

session_stop :: proc(s: ^Session) {
	if intrinsics.atomic_load(&s.play.on) {
		intrinsics.atomic_store(&s.play.on, false)
		audio.hold(&app.audio)
	}
	s.playing = .None
}

session_start :: proc(s: ^Session, out: [dynamic]f32, what: type_of(s.playing), loop: bool) {
	delete(s.play.buf)
	s.play.buf = out[:]
	s.play.loop = loop
	intrinsics.atomic_store(&s.play.pos, 0)
	s.playing = what
	intrinsics.atomic_store(&s.play.on, true)
}

session_ref :: proc(s: ^Session, e: Entry) {
	session_stop(s)
	if s.ref != nil do song.destroy(s.ref)
	s.ref = song.load(e.dir)
	s.ref_title = e.title
	s.ref_done = false
	s.ref_pick = -1
	clear(&s.ref_notes)
}

// session_ref_poll: once the song is read, find its held notes, then go back to the sound of each for what the
// song's own analysis doesn't carry (the band, cleanness, the rattle), at up to six places along the note.
session_ref_poll :: proc(s: ^Session) {
	if s.ref == nil || s.ref_done || !intrinsics.atomic_load(&s.ref.ready) do return
	s.ref_done = true
	if s.ref.failed do return
	fr := s.ref.frames
	h := make([]measure.Hop, len(fr))
	defer delete(h)
	for f, i in fr {
		h[i] = {voiced = f.voiced, level = f.level}
		if f.voiced {
			h[i].midi = f32(hz_midi(f64(f.f0)))
			for j in 0 ..< measure.HARM do h[i].harm[j] = f.harm[j]
		}
	}
	measure.held_notes(h, &s.ref_notes, 30, 10) // a record has grit and consonants a held practice note doesn't
	x: [dsp.FFT_N]f32
	v := s.ref.vocal
	col: [3][dynamic]f32
	for &c in col do c = make([dynamic]f32, context.temp_allocator)
	for &n in s.ref_notes {
		for &c in col do clear(&c)
		step := max((n.b - n.a - 10) / 6, 1)
		for i := n.a + 10; i < n.b; i += step {
			if !fr[i].voiced do continue
			start := i * dsp.HOP + song.LAG - dsp.FFT_N
			for &sample, j in x {
				p := start + j
				sample = (f32(v[p][0]) + f32(v[p][1])) / 65536 if p >= 0 && p < len(v) else 0
			}
			dsp.spectrum(s.re, x[:])
			db := s.re.db[:]
			f0 := fr[i].f0
			append(&col[0], measure.band_share(db, 1400, 2100))
			append(&col[1], dsp.quality(&s.q, x[:], f0).clear)
			append(&col[2], max(dsp.db_at(db, 0.5 * f0), dsp.db_at(db, 1.5 * f0), dsp.db_at(db, 2.5 * f0)) - max(dsp.db_at(db, f0), dsp.db_at(db, 2 * f0)))
		}
		n.band, n.clear, n.sub = measure.med(&col[0]), measure.med(&col[1]), measure.med(&col[2])
	}
	session_match(s)
}

// session_match: their note to put beside mine: the same pitch, sung the nearest way, and long.
session_match :: proc(s: ^Session) {
	s.ref_pick = -1
	if s.sel < 0 || s.note < 0 || len(s.ref_notes) == 0 do return
	me := s.takes[s.sel].notes[s.note]
	best: f32 = -1e9
	for n, i in s.ref_notes {
		if n.midi != me.midi do continue
		score := min(n.secs, 1.5) - abs(n.depth - me.depth) / 8
		if score > best do best, s.ref_pick = score, i
	}
}

ref_clip :: proc(s: ^Session, n: measure.Note) -> []f32 {
	v := s.ref.vocal
	a, b := clamp(n.a * dsp.HOP, 0, len(v)), clamp(n.b * dsp.HOP, 0, len(v))
	x := make([]f32, b - a)
	for i in 0 ..< b - a do x[i] = (f32(v[a + i][0]) + f32(v[a + i][1])) / 65536
	return x
}

// session_play: my note, theirs, mine reshaped to their balance, or one after the other at the same loudness,
// round and round.
session_play :: proc(s: ^Session, what: type_of(s.playing)) {
	was := s.playing
	session_stop(s)
	if was == what || s.sel < 0 || s.note < 0 do return
	level :: proc(x: []f32, out: ^[dynamic]f32) {
		sum: f32
		for v in x do sum += v * v
		gain := 0.1 / max(math.sqrt(sum / f32(max(len(x), 1))), 1e-5)
		fade := min(len(x) / 2, 1200)
		for v, i in x {
			g: f32 = 1
			if i < fade do g = f32(i) / f32(fade)
			if i >= len(x) - fade do g = f32(len(x) - 1 - i) / f32(fade)
			append(out, clamp(v * gain * g, -1, 1))
		}
	}
	quiet :: proc(out: ^[dynamic]f32, secs: f32) {
		for _ in 0 ..< int(secs * dsp.SR) do append(out, 0)
	}
	out := make([dynamic]f32)
	me := s.takes[s.sel].notes[s.note]
	all := session_audio(s, s.sel)
	mine: []f32
	if all != nil do mine = all[clamp(me.a * dsp.HOP, 0, len(all)):clamp(me.b * dsp.HOP, 0, len(all))]
	theirs, shaped: []f32
	have := s.ref_pick >= 0 && s.ref_done && !s.ref.failed
	if have do theirs = ref_clip(s, s.ref_notes[s.ref_pick])
	if have && mine != nil && (what == .Shaped || what == .Three) {
		g: [measure.HARM]f32
		them := s.ref_notes[s.ref_pick]
		for i in 0 ..< measure.HARM do g[i] = clamp(them.harm[i] - me.harm[i], -18, 18)
		shaped = measure.reshape(mine, f32(midi_hz(f64(me.midi))), g)
	}
	defer delete(theirs)
	defer delete(shaped)
	loop := what == .Both || what == .Three
	if (what == .Theirs || loop) && theirs != nil {
		level(theirs, &out)
		if loop do quiet(&out, 0.5)
	}
	if (what == .Mine || loop) && mine != nil {
		level(mine, &out)
		if loop do quiet(&out, what == .Three ? 0.5 : 0.8)
	}
	if (what == .Shaped || what == .Three) && shaped != nil {
		level(shaped, &out)
		if loop do quiet(&out, 0.8)
	}
	if len(out) == 0 {
		delete(out)
		return
	}
	session_start(s, out, what, loop)
}

// ---- drawing ----
