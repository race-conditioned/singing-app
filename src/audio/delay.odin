package audio

import "core:math"

// Measures the delay from speaker to mic: plays clicks, and finds them in the recording.

@(private)
CLICKS, CLICK_N, MAX_DELAY :: 6, 480, 48000 * 4 / 10
CLICK_LENGTH :: 48000 * 3 // of the whole recording, samples

@(private)
click_at :: proc(k: int) -> int {return 12000 + k * 17000 + k * k * 700} // uneven, so one can't be taken for the next

@(private)
click :: proc(i: int) -> f32 { 	// a 10 ms chirp, 1 to 6 kHz
	t := f32(i) / CLICK_N
	return math.sin(math.TAU * 0.01 * (1000 * t + 2500 * t * t)) * (0.5 - 0.5 * math.cos(math.TAU * t))
}

clicks :: proc() -> []Stereo {
	out := make([]Stereo, CLICK_LENGTH)
	for k in 0 ..< CLICKS do for i in 0 ..< CLICK_N do out[click_at(k) + i] = i16(click(i) * 16000)
	return out
}

// find_delay: mic is the recording from the moment the clicks began playing. False if they can't be heard.
find_delay :: proc(mic: []f32) -> (samples: int, ok: bool) {
	shape: [CLICK_N]f32
	for &v, i in shape do v = click(i)
	best, sum: f32
	for lag in 0 ..< MAX_DELAY {
		c: f32
		for k in 0 ..< CLICKS {
			at := click_at(k) + lag
			if at + CLICK_N > len(mic) do continue
			for v, i in mic[at:][:CLICK_N] do c += v * shape[i]
		}
		c = abs(c)
		sum += c
		if c > best do best, samples = c, lag
	}
	return samples, best > 12 * sum / MAX_DELAY
}
