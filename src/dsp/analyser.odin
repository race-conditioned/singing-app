// Voice analysis, ported from prototype/Formant Scope.html. Everything runs at 48 kHz; devices and files are resampled
// before they get here. Live mode and offline analysis share analyse().
package dsp

import "core:math"
import "core:slice"

SR :: 48000
HOP :: 480 // 10 ms
FFT_N :: 8192
BINS :: FFT_N / 2
BIN_HZ :: f32(SR) / FFT_N
YIN_N :: 2048
CENTRE :: 1350 // YIN describes the sound about this many samples before the end
HARMONICS :: 10
SILENCE_DB :: -55
APPROX_F0 :: 400 // above this, formants are less certain: too few harmonics to place them

Frame :: struct {
	voiced: bool,
	level:  f32, // RMS, dBFS
	f0:     f32, // f0, forms and harm keep their last voiced values while unvoiced
	forms:  [3]f32, // 0 = not found yet
	harm:   [HARMONICS]f32, // dB below the loudest harmonic
	ring:   f32, // dB: energy 2.5-4 kHz against 100 Hz-1 kHz (the singer's ring, twang)
}

Analyser :: struct {
	frame:    Frame,
	db:       [BINS]f32, // spectrum, dBFS
	f0_hist:  History(5),
	form_hist: [3]History(5),
	window:   [FFT_N]f32,
	twiddle:  [FFT_N / 2]complex64,
	work:     [FFT_N]complex64,
}

History :: struct($N: int) {
	v: [N]f32,
	n: int,
}

// push adds a value, dropping the oldest when full, and returns the median.
push :: proc(h: ^History($N), x: f32) -> f32 {
	if h.n == N {
		copy(h.v[:], h.v[1:])
		h.n -= 1
	}
	h.v[h.n] = x
	h.n += 1
	s := h.v
	slice.sort(s[:h.n])
	return s[h.n / 2]
}

init :: proc(a: ^Analyser) {
	for i in 0 ..< FFT_N {
		t := 2 * math.PI * f64(i) / FFT_N
		a.window[i] = f32(0.42 - 0.5 * math.cos(t) + 0.08 * math.cos(2 * t))
	}
	for i in 0 ..< FFT_N / 2 {
		t := -2 * math.PI * f64(i) / FFT_N
		a.twiddle[i] = complex(f32(math.cos(t)), f32(math.sin(t)))
	}
}

// analyse takes the latest FFT_N samples and returns the frame at their end.
analyse :: proc(a: ^Analyser, x: []f32) -> Frame {
	assert(len(x) == FFT_N)
	spectrum(a, x)
	f := &a.frame
	recent := x[FFT_N - YIN_N:]
	sum: f32
	for v in recent do sum += v * v
	f.level = 20 * math.log10(math.sqrt(sum / YIN_N) + 1e-9)

	f.voiced = false
	if f.level > SILENCE_DB {
		if p := yin(recent); p > 0 {
			f.f0 = push(&a.f0_hist, high_octave_check(a.db[:], octave_check(a.db[:], p)))
			f.voiced = true
		}
	}
	if !f.voiced {
		a.f0_hist.n = 0
		for &h in a.form_hist do h.n = 0
		return f^
	}
	found := tract_fit(x, FFT_N - CENTRE, f.f0, f.forms if a.form_hist[0].n > 0 else {})
	for v, k in found do f.forms[k] = push(&a.form_hist[k], v)
	f.harm = harmonic_levels(a.db[:], f.f0)
	f.ring = band_ratio(a.db[:], 2500, 4000, 100, 1000)
	return f^
}

spectrum :: proc(a: ^Analyser, x: []f32) {
	for v, i in x do a.work[i] = complex(v * a.window[i], 0)
	fft(a.work[:], a.twiddle[:])
	for &d, i in a.db {
		c := a.work[i] / FFT_N
		d = 10 * math.log10(real(c) * real(c) + imag(c) * imag(c) + 1e-20)
	}
}

// fft: in place, radix 2; tw holds the first half of the unit circle.
fft :: proc(a, tw: []complex64) {
	n, j := len(a), 0
	for i in 1 ..< n {
		bit := n >> 1
		for j & bit != 0 {
			j ~= bit
			bit >>= 1
		}
		j ~= bit
		if i < j do a[i], a[j] = a[j], a[i]
	}
	for size := 2; size <= n; size *= 2 {
		half, step := size / 2, n / size
		for s := 0; s < n; s += size {
			for k in 0 ..< half {
				u, t := a[s + k], a[s + half + k] * tw[k * step]
				a[s + k], a[s + half + k] = u + t, u - t
			}
		}
	}
}

// db_at: the peak within 3% of f.
db_at :: proc(db: []f32, f: f32) -> f32 {
	c := f / BIN_HZ
	r := max(2, math.round(c * 0.03))
	m: f32 = -200
	for b in max(0, int(math.round(c - r))) ..= min(len(db) - 1, int(math.round(c + r))) do m = max(m, db[b])
	return m
}

harmonic_levels :: proc(db: []f32, f0: f32) -> (out: [HARMONICS]f32) {
	top: f32 = -200
	for &v, k in out {
		v = db_at(db, f32(k + 1) * f0)
		top = max(top, v)
	}
	for &v in out do v -= top
	return
}

Alignment :: struct {
	harmonic: int, // on this harmonic, or between it and the next (0 = below H1)
	on:       bool,
	offset:   f32, // Hz from the harmonic, when on it
}

// alignment: which harmonic a formant sits on ("on" = within 12% of f0).
alignment :: proc(f, f0: f32) -> Alignment {
	r := f / f0
	n := math.round(r)
	if n >= 1 && abs(f - n * f0) < 0.12 * f0 do return {int(n), true, f - n * f0}
	return {int(r), false, 0}
}

// band_ratio: power between lo and hi against power between lo2 and hi2, dB.
band_ratio :: proc(db: []f32, lo, hi, lo2, hi2: f32) -> f32 {
	sum :: proc(db: []f32, lo, hi: f32) -> (s: f32) {
		for b in int(lo / BIN_HZ) ..< min(int(hi / BIN_HZ), len(db)) do s += math.pow(10, db[b] / 10)
		return
	}
	return 10 * math.log10(sum(db, lo, hi) / max(sum(db, lo2, hi2), 1e-20) + 1e-20)
}
