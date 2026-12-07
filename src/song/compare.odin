package song

import "../dsp"
import "core:math"

// Comparing one sound, sung by two people: each is stretched to the same length, from where the voice starts to where it
// ends, so a slower or later take still lines up.

POINTS :: 48
EDGE :: 8 // points in the start and the end. Singers hold a diphthong's first vowel and glide in the last moment, so the
// ends are scored apart from the long middle

Point :: struct {
	ok:    bool,
	midi:  f32,
	forms: [3]f32,
	harm:  [dsp.HARMONICS]f32, // dB below the loudest harmonic
	ring:  f32, // dB, see dsp.Frame
}

Track :: struct {
	points:  [POINTS]Point,
	seconds: f32, // 0 = nothing sung
}

// span: the first and last frames sung.
@(private)
span :: proc(frames: []dsp.Frame) -> (first, last: int, peak: f32) {
	first, last, peak = -1, -1, -200
	for f in frames do if f.voiced do peak = max(peak, f.level)
	for f, i in frames do if f.voiced && f.level > peak - 25 {
		if first < 0 do first = i
		last = i
	}
	return
}

track :: proc(frames: []dsp.Frame) -> (t: Track) {
	sung :: proc(f: dsp.Frame, peak: f32) -> bool {return f.voiced && f.level > peak - 25}
	first, last, peak := span(frames)
	if last - first < 4 do return
	t.seconds = f32(last - first + 1) / 100
	for &p, i in t.points {
		at := f32(i) * f32(last - first) / (POINTS - 1)
		k := min(int(at), last - first - 1)
		a, b, u := frames[first + k], frames[first + k + 1], at - f32(k)
		if !sung(a, peak) do a = b
		if !sung(b, peak) do b = a
		if sung(a, peak) && a.forms[0] > 0 && b.forms[0] > 0 do p = {true, math.lerp(midi(a.f0), midi(b.f0), u), a.forms + (b.forms - a.forms) * u, a.harm + (b.harm - a.harm) * u, math.lerp(a.ring, b.ring, u)}
	}
	return
}

// vowel_match: 1 = the same vowel, 0 = a different one. F1 and F2 may be 8% out: voices differ that much.
vowel_match :: proc(mine, theirs: [3]f32) -> f32 {
	m: f32
	for k in 0 ..< 2 do m += 0.5 * clamp(1 - (abs(math.ln(mine[k] / theirs[k])) - 0.08) / 0.27, 0, 1)
	return m
}

Match :: struct {
	vowel, pitch: f32, // 0..1; the vowel is half the middle, a quarter each end
	cents:        f32, // mean, + sharp
	off:          [3][2]f32, // start, middle, end: how far F1 and F2 are from the singer's (log ratio, + higher)
}

match :: proc(mine, theirs: ^Track, any_octave: bool) -> (m: Match) {
	n: f32
	part, vowel: [3]f32
	for a, i in mine.points {
		b := theirs.points[i]
		if !a.ok || !b.ok do continue
		d := a.midi - b.midi
		if any_octave do d -= 12 * math.round(d / 12)
		m.cents += d * 100
		m.pitch += clamp(1 - (abs(d) - 0.4) / 1.2, 0, 1)
		n += 1
		k := 0 if i < EDGE else 2 if i >= POINTS - EDGE else 1
		part[k] += 1
		vowel[k] += vowel_match(a.forms, b.forms)
		for &v, j in m.off[k] do v += math.ln(a.forms[j] / b.forms[j])
	}
	if n == 0 do return
	m.cents /= n
	m.pitch /= n
	total: f32
	for &v, k in m.off do if part[k] > 0 {
		v /= part[k]
		share: f32 = 0.5 if k == 1 else 0.25
		m.vowel += share * vowel[k] / part[k]
		total += share
	}
	m.vowel /= total
	return
}
