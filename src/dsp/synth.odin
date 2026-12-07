package dsp

import "core:math"

// Synthetic voices, for the tests and the headless demo.

// partials: a sum of sines at k*f0 with the given amplitudes.
partials :: proc(out: []f32, f0: f32, amps: []f32) {
	for &v, i in out {
		v = 0
		for a, k in amps do v += a * f32(math.sin(2 * math.PI * f64(f0) * f64(k + 1) * f64(i) / SR + f64(k * k)))
	}
}

// vowel_gain: the response of a vocal tract with these formants at f.
vowel_gain :: proc(f: f32, formants: []f32) -> f32 {
	g: f32 = 1
	for c in formants {
		bw := 50 + c * 0.04
		g *= c * c / math.sqrt(math.pow(c * c - f * f, 2) + math.pow(bw * f, 2))
	}
	return g
}

// vowel: a sung vowel; `pitch` gives f0 at each time in seconds.
vowel :: proc(out: []f32, pitch: proc(t: f64) -> f32, formants: []f32) {
	phase: f64
	for &v, i in out {
		f0 := pitch(f64(i) / SR)
		phase += f64(f0) / SR
		v = 0
		for k := 1; f32(k) * f0 < 5500; k += 1 {
			f := f32(k) * f0
			v += vowel_gain(f, formants) / f32(k) * f32(math.sin(2 * math.PI * f64(k) * phase))
		}
		v *= 0.05
	}
}
