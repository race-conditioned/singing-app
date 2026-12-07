package measure

// Ear training: a good note with one quality taken down, for learning to hear which. The five qualities are the ones
// the readings of a note are made of, under the names a singer would use for them.

import "core:math"
import "core:math/rand"

Quality :: enum {
	Weight, // chest weight: how far the first harmonic sits under the second (closure at the folds)
	Body, // the middle of the sound: the third harmonic
	Brightness, // the forward band, 1.4 to 2.1 kHz, set by the tongue
	Edge, // everything above 2.3 kHz: ring, twang
	Clean, // how little breath noise is in it
}

// worsen: the note with one quality taken down by `amount` dB, at the loudness it had. `f0` is the note's pitch.
worsen :: proc(x: []f32, f0: f32, q: Quality, amount: f32, seed: u64 = 1) -> []f32 {
	y: []f32
	switch q {
	case .Weight: // the first harmonic comes up towards the second: lighter, headier
		y = equalise(x, {1.3 * f0, 1.7 * f0}, {amount, 0})
	case .Body:
		y = equalise(x, {2.4 * f0, 2.8 * f0, 3.2 * f0, 3.6 * f0}, {0, -amount, -amount, 0})
	case .Brightness:
		y = equalise(x, {1250, 1400, 2100, 2300}, {0, -amount, -amount, 0})
	case .Edge:
		y = equalise(x, {2100, 2400}, {0, -amount})
	case .Clean: // breath: noise that follows the loudness of the note, shaped like a whisper
		noise := make([]f32, len(x))
		defer delete(noise)
		gen := rand.create(seed)
		context.random_generator = rand.default_random_generator(&gen)
		for &v in noise do v = rand.float32_range(-1, 1)
		shaped := equalise(noise, {300, 1000, 3000, 8000}, {-14, 0, -4, -14})
		defer delete(shaped)
		y = make([]f32, len(x))
		env: f32
		rel := math.pow(10, (-30 + 1.5 * amount) / 20) / 0.33 // amount 12: 12 dB under the note; 5: 22 dB under
		for v, i in x {
			env += (abs(v) - env) * 0.002 // about 10 ms
			y[i] = v + shaped[i] * env * rel
		}
	}
	a, b: f64
	for v in x do a += f64(v) * f64(v)
	for v in y do b += f64(v) * f64(v)
	if b > 0 {
		g := f32(math.sqrt(a / b))
		for &v in y do v *= g
	}
	return y
}
