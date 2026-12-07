package dsp

F0_MIN :: 65
F0_MAX :: 1100

// yin: the pitch of YIN_N samples in Hz, 0 if there is none. `guard` is only ever off in tests.
yin :: proc(x: []f32, guard := true) -> f32 {
	W :: 1024
	TMIN :: SR / F0_MAX
	TMAX :: min(SR / F0_MIN, YIN_N - W - 1)
	assert(len(x) == YIN_N)
	d: [TMAX + 1]f32
	d[0] = 1
	run: f32
	for t in 1 ..= TMAX {
		s: f32
		a, b := x[:W], x[t:][:W]
		#no_bounds_check for j in 0 ..< W {
			v := a[j] - b[j]
			s += v * v
		}
		run += s
		d[t] = s * f32(t) / run if run > 0 else 1
	}
	for first in TMIN ..< TMAX {
		if d[first] >= 0.15 do continue
		t := first
		for t + 1 < TMAX && d[t + 1] < d[t] do t += 1
		// Octave-up guard: a weak H1 under a strong H2 makes half the period look valid.
		if guard && d[t] > 0.005 && 2 * t + 3 < TMAX {
			best := 2 * t - 3
			for u in 2 * t - 3 ..= 2 * t + 3 do if d[u] < d[best] do best = u
			if d[best] < d[t] * 0.6 do t = best
		}
		a, b, c := d[t - 1], d[t], d[t + 1]
		den := a - 2 * b + c
		shift := (a - c) / (2 * den) if den != 0 else 0
		return SR / (f32(t) + shift)
	}
	return 0
}

// high_octave_check: above 600 Hz, YIN can lock onto H2 of a high belted or screamed note whose first formant
// sits on H2 (Chester's "up" in Given Up: B4 with H2 30 dB over H1). If there are real partials at half the pitch
// and at one and a half times it, standing clear of the gaps between them, the note is the lower one. A high
// soprano note has nothing there, so it's left alone.
high_octave_check :: proc(db: []f32, p: f32) -> f32 {
	if p < 600 || p / 2 < F0_MIN do return p
	// YIN is coarse up here (a period is under 80 samples), so look for the lower note's own peak near p/2.
	f := peak_hz(db, p / 2, 0.07)
	gap := max(db_at(db, f / 2), db_at(db, 1.5 * f))
	if min(db_at(db, f), db_at(db, 3 * f)) > gap + 8 do return f
	return p
}

// peak_hz: the strongest peak within `within` (a fraction) of f, placed between bins by its neighbours.
peak_hz :: proc(db: []f32, f, within: f32) -> f32 {
	lo, hi := max(int(f * (1 - within) / BIN_HZ), 1), min(int(f * (1 + within) / BIN_HZ) + 1, len(db) - 2)
	b := lo
	for i in lo ..= hi do if db[i] > db[b] do b = i
	x, y, z := db[b - 1], db[b], db[b + 1]
	den := x - 2 * y + z
	return (f32(b) + ((x - z) / (2 * den) if den != 0 else 0)) * BIN_HZ
}

// yin_rough: for rough or screamed voice, where no dip in YIN's difference function is clean enough: the deepest
// dip, and how deep (0 perfect .. 1 none). Accept below ~0.5.
yin_rough :: proc(x: []f32) -> (f0, dip: f32) {
	W :: 1024
	TMIN :: SR / F0_MAX
	TMAX :: min(SR / F0_MIN, YIN_N - W - 1)
	assert(len(x) == YIN_N)
	d: [TMAX + 1]f32
	d[0] = 1
	run: f32
	for t in 1 ..= TMAX {
		s: f32
		a, b := x[:W], x[t:][:W]
		#no_bounds_check for j in 0 ..< W {
			v := a[j] - b[j]
			s += v * v
		}
		run += s
		d[t] = s * f32(t) / run if run > 0 else 1
	}
	best := TMIN
	for t in TMIN ..< TMAX do if d[t] < d[best] do best = t
	// Prefer the shortest period nearly as good (a dip at 2T is as deep as at T).
	for t in TMIN ..< best do if d[t] < d[best] * 1.15 && d[t] <= d[t - 1] && d[t] <= d[t + 1] {best = t; break}
	return SR / f32(best), d[best]
}

// octave_check, the octave-down guard: p is a faint subharmonic or hum that fooled YIN, and the note is 2p, if
// either p, 3p, 5p, 7p are on average far weaker than the even partials (18 dB), or p and 3p are both far below
// the strongest even partial (24 dB). The second catches a voice with only two or three real harmonics, where
// the room's noise at the higher places hides the difference in the average. A real note at p has its first or
// third harmonic within reach of its second, however the vowel is tuned.
octave_check :: proc(db: []f32, p: f32) -> f32 {
	if 2 * p > F0_MAX do return p
	odd, even: f32
	top: f32 = -200
	for k in 0 ..< 4 {
		odd += db_at(db, p * f32(2 * k + 1))
		e := db_at(db, p * f32(2 * k + 2))
		even += e
		top = max(top, e)
	}
	if odd / 4 < even / 4 - 18 do return 2 * p
	return 2 * p if max(db_at(db, p), db_at(db, 3 * p)) < top - 24 else p
}
