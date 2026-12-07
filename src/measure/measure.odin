// Measuring a sung note: the part of the app that turns sound into figures, kept apart from the screens so it can be
// tested without a window. A recording becomes hops (10 ms each), hops become held notes, and each note is read for
// closure (the second harmonic over the first), fullness, the forward band, cleanness and roughness. Also here: the
// filter that reshapes a note to another singer's harmonic balance, and the reading of a whisper's bright bands.
package measure

import "../dsp"
import "core:math"
import "core:slice"

midi_of :: proc(hz: f32) -> f32 {return 69 + 12 * math.log2(hz / 440)}

HARM :: 8

Hop :: struct {
	voiced, rough: bool, // rough: no clean pitch, but the rough-voice reader still found the note
	midi, level, clear, band, sub: f32,
	harm:   [HARM]f32,
}

// A held note of a take (or of a song): where it is, and what it measured once it had arrived.
Note :: struct {
	a, b:  int, // hops, b excluded
	midi:  int,
	secs:  f32,
	level: f32, // dBFS
	depth: f32, // dB the second harmonic stands over the first: the firmer the folds close, the higher
	early: f32, // the same over the first 0.3 s: how it arrived
	full:  f32, // harmonics 3 to 5, dB under the strongest
	band:  f32, // share of the sound in 1.4 to 2.1 kHz, dB
	clear: f32, // harmonics over the gaps between them, dB
	rough: f32, // share of the note with no clean pitch, 0 to 1
	sub:   f32, // a tone half way between the harmonics, dB against the strongest of the first two: a rattle
	harm:  [HARM]f32,
}

// read_hop: one moment of sound as a hop. With no clean pitch but a voice still there, the rough-voice reader is
// tried, and believed only if it lands near `near` (the note just before).
read_hop :: proc(q: ^dsp.Quality, f: dsp.Frame, db: []f32, recent: []f32, near: f32) -> (k: Hop) {
	k.voiced, k.level = f.voiced, f.level
	f0 := f.f0
	if !f.voiced && f.level > -48 && near > 0 {
		r, dip := dsp.yin_rough(recent[len(recent) - dsp.YIN_N:])
		if dip < 0.55 && r > 0 {
			m := midi_of(r)
			for o in ([3]f32{0, -12, 12}) do if abs(m + o - near) < 1.2 {
				k.voiced, k.rough = true, true
				f0 = r * math.pow(2, o / 12)
				break
			}
		}
	}
	if !k.voiced do return
	k.midi = midi_of(f0)
	h := f.voiced ? f.harm : dsp.harmonic_levels(db, f0)
	for i in 0 ..< HARM do k.harm[i] = h[i]
	k.clear = dsp.quality(q, recent, f0).clear
	k.band = band_share(db, 1400, 2100)
	k.sub = max(dsp.db_at(db, 0.5 * f0), dsp.db_at(db, 1.5 * f0), dsp.db_at(db, 2.5 * f0)) - max(dsp.db_at(db, f0), dsp.db_at(db, 2 * f0))
	return
}

band_share :: proc(db: []f32, lo, hi: f32) -> f32 {
	sum :: proc(db: []f32, lo, hi: f32) -> (s: f32) {
		for b in int(lo / dsp.BIN_HZ) ..< min(int(hi / dsp.BIN_HZ), len(db)) do s += math.pow(10, db[b] / 10)
		return
	}
	return 10 * math.log10(sum(db, lo, hi) / max(sum(db, 60, 8000), 1e-20) + 1e-12)
}

// held_notes: the held notes in a run of hops. A note is a quarter of a second or more on one pitch; a short gap
// inside it (a consonant, a misread) doesn't end it.
held_notes :: proc(h: []Hop, out: ^[dynamic]Note, shortest := 25, gaps := 4) {
	i := 0
	for i < len(h) {
		if !h[i].voiced {
			i += 1
			continue
		}
		m := int(math.round(h[i].midi))
		last, gap := i, 0
		for j := i; j < len(h); j += 1 {
			if h[j].voiced && abs(h[j].midi - f32(m)) < 0.7 {
				last, gap = j, 0
			} else {
				gap += 1
				if gap > gaps do break
			}
		}
		if last + 1 - i >= shortest do append(out, read_note(h, i, last + 1, m))
		i = last + 1
	}
}

med :: proc(col: ^[dynamic]f32) -> f32 {
	if len(col) == 0 do return 0
	slice.sort(col[:])
	return col[len(col) / 2]
}

// read_note: a note read once it has arrived: its first 80 ms are left out, and so is any hop off the pitch.
read_note :: proc(h: []Hop, a, b, m: int) -> (n: Note) {
	n.a, n.b, n.midi = a, b, m
	n.secs = f32(b - a) / 100
	from := a + 8 if b - a > 20 else a
	col := make([dynamic]f32, context.temp_allocator)
	on :: proc(k: Hop, m: int) -> bool {return k.voiced && abs(k.midi - f32(m)) < 0.7}
	Pick :: enum {Level, Depth, Full, Band, Clear, Sub}
	for what in Pick {
		clear(&col)
		for k in h[from:b] do if on(k, m) {
			switch what {
			case .Level: append(&col, k.level)
			case .Depth: append(&col, k.harm[1] - k.harm[0])
			case .Full: append(&col, (k.harm[2] + k.harm[3] + k.harm[4]) / 3)
			case .Band: append(&col, k.band)
			case .Clear: append(&col, k.clear)
			case .Sub: append(&col, k.sub)
			}
		}
		v := med(&col)
		switch what {
		case .Level: n.level = v
		case .Depth: n.depth = v
		case .Full: n.full = v
		case .Band: n.band = v
		case .Clear: n.clear = v
		case .Sub: n.sub = v
		}
	}
	clear(&col)
	for k in h[a:min(a + 30, b)] do if on(k, m) do append(&col, k.harm[1] - k.harm[0])
	n.early = med(&col)
	for i in 0 ..< HARM {
		clear(&col)
		for k in h[from:b] do if on(k, m) do append(&col, k.harm[i])
		n.harm[i] = med(&col)
	}
	bad := 0
	for k in h[a:b] do if !k.voiced || k.rough do bad += 1
	n.rough = f32(bad) / f32(max(b - a, 1))
	// A "note" whose first harmonic is all but absent is the note an octave up with a rattle under it: the folds
	// taking two cycles to repeat. Read it as that: its even harmonics are the real ones, its odd ones the rattle.
	if n.depth > 30 && m + 12 < 100 {
		old := n.harm
		n.midi = m + 12
		n.sub = max(old[0], old[2]) - max(old[1], old[3])
		for i in 0 ..< HARM do n.harm[i] = i < HARM / 2 ? old[2 * i + 1] : -40
		top: f32 = -200
		for v in n.harm[:HARM / 2] do top = max(top, v)
		for &v in n.harm[:HARM / 2] do v -= top
		n.depth = n.harm[1] - n.harm[0]
		n.early = n.depth
		n.full = (n.harm[2] + n.harm[3]) / 2
	}
	return
}

// reshape: my own note with each harmonic raised or lowered to their balance. It is my recording run through a
// filter that follows my harmonics, not a synthetic voice, so everything else about it stays mine.
reshape :: proc(x: []f32, f0: f32, gain_db: [HARM]f32) -> []f32 {
	hz: [HARM]f32
	gain_db := gain_db
	for &v, k in hz do v = f0 * f32(k + 1)
	return equalise(x, hz[:], gain_db[:])
}

// equalise: a sound with its level changed by frequency. The change is given at a few frequencies (rising), runs
// straight between them, and stays flat below the first and above the last. Nothing else about the sound moves.
equalise :: proc(x: []f32, hz: []f32, gain_db: []f32) -> []f32 {
	N :: 2048
	H :: N / 4
	@(static) tw: [N / 2]complex64
	@(static) win: [N]f32
	@(static) ready: bool
	if !ready {
		ready = true
		for i in 0 ..< N / 2 {
			t := -2 * math.PI * f64(i) / N
			tw[i] = complex(f32(math.cos(t)), f32(math.sin(t)))
		}
		for i in 0 ..< N do win[i] = f32(math.sin(math.PI * (f64(i) + 0.5) / N)) // root of a Hann window, twice
	}
	gain: [N / 2 + 1]f32
	last := len(hz) - 1
	for &gv, b in gain {
		f := f32(b) * dsp.SR / N
		db: f32
		switch {
		case f <= hz[0]: db = gain_db[0]
		case f >= hz[last]: db = gain_db[last]
		case:
			k := 0
			for k < last - 1 && f >= hz[k + 1] do k += 1
			db = gain_db[k] + (gain_db[k + 1] - gain_db[k]) * (f - hz[k]) / (hz[k + 1] - hz[k])
		}
		gv = math.pow(10, db / 20)
	}
	out := make([]f32, len(x))
	work: [N]complex64
	for at := -N + H; at < len(x); at += H {
		for i in 0 ..< N {
			p := at + i
			work[i] = complex(p >= 0 && p < len(x) ? x[p] * win[i] : 0, 0)
		}
		dsp.fft(work[:], tw[:])
		for b in 0 ..= N / 2 {
			work[b] *= complex(gain[b], 0)
			if b > 0 && b < N / 2 do work[N - b] *= complex(gain[b], 0)
		}
		for &c in work do c = conj(c)
		dsp.fft(work[:], tw[:])
		for i in 0 ..< N {
			p := at + i
			if p >= 0 && p < len(x) do out[p] += real(work[i]) / N * win[i] / 2 // four overlapping windows sum to 2
		}
	}
	return out
}

// pitch_stats: every note on one pitch in a set of takes: how many seconds, how much of it belted, and the middle
// closure, fullness and cleanness.
Pitch_Stat :: struct {
	secs, belted: f32,
	depth, full, clear: f32,
	n:    int,
}

pitch_stats :: proc(all: []Note) -> (out: [128]Pitch_Stat) {
	col: [3][dynamic]f32
	for &c in col do c = make([dynamic]f32, context.temp_allocator)
	for m in 36 ..< 96 {
		for &c in col do clear(&c)
		st := &out[m]
		for n in all do if n.midi == m {
			st.n += 1
			st.secs += n.secs
			if n.depth > 3 do st.belted += n.secs
			append(&col[0], n.depth);append(&col[1], n.full);append(&col[2], n.clear)
		}
		if st.n > 0 do st.depth, st.full, st.clear = med(&col[0]), med(&col[1]), med(&col[2])
	}
	return
}
