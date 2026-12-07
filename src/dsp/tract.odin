package dsp

import "core:math"

// Formants, from how loud each harmonic is: finds the vocal tract (F1-F3) whose response best explains the levels.
// Unlike LPC it knows the spectrum is only sampled at k*f0, so it doesn't snap to harmonics on high notes. Levels are
// measured over a few cycles, so it follows diphthongs.

@(private)
TOP :: 3800 // Hz: harmonics above this aren't used
@(private)
MAX_H :: 40
@(private)
CYCLES :: 5

@(private)
N1, N2, N3 :: 36, 40, 12 // search grid

// res_db: one resonance's gain at f.
@(private)
res_db :: proc(f, c: f32) -> f32 {
	bw := 50 + c * 0.04
	d := c * c - f * f
	return 10 * math.log10(c * c * c * c / (d * d + bw * bw * f * f))
}

// tract_db: the vocal tract's response at f, with a typical source's slope (no absolute reference).
tract_db :: proc(forms: [3]f32, f: f32) -> f32 {
	return res_db(f, forms[0]) + res_db(f, forms[1]) + res_db(f, forms[2]) + res_db(f, 3500) + res_db(f, 4500) - 6 * math.log2(f / 100)
}

// formant_move_db: how the level at f changes when the three resonances move from `old` to `new`, the rest of the
// sound staying as it is.
formant_move_db :: proc(old, new: [3]f32, f: f32) -> (db: f32) {
	for k in 0 ..< 3 do db += res_db(f, new[k]) - res_db(f, old[k])
	return
}

// short_harmonics: dB of each harmonic up to TOP over CYCLES cycles around `centre`.
@(private)
short_harmonics :: proc(x: []f32, centre: int, f0: f32) -> (out: [MAX_H]f32, n: int) {
	n = clamp(int(TOP / f0), 3, MAX_H)
	w: [CYCLES * SR / F0_MIN + 1]f32
	size := min(int(CYCLES * SR / f0), len(x), len(w)) // f0 can come in under F0_MIN (a rough voice's guess)
	start := clamp(centre - size / 2, 0, len(x) - size)
	for i in 0 ..< size {
		t := math.TAU * (f32(i) + 0.5) / f32(size)
		w[i] = x[start + i] * (0.42 - 0.5 * math.cos(t) + 0.08 * math.cos(2 * t))
	}
	for k in 0 ..< n {
		s, c := math.sincos(math.TAU * f32(k + 1) * f0 / SR)
		turn, at := complex(c, s), complex64(1)
		sum: complex64
		for v in w[:size] {
			sum += at * complex(v, 0)
			at *= turn
		}
		p := (real(sum) * real(sum) + imag(sum) * imag(sum)) / (f32(size) * f32(size))
		out[k] = 10 * math.log10(p + 1e-16)
	}
	return
}

// tract_fit: formants of the voice at f0 around sample `centre`. prev (0 = none) is the last frame's answer, which breaks
// near-ties.
tract_fit :: proc(x: []f32, centre: int, f0: f32, prev: [3]f32) -> (out: [3]f32) {
	level, n := short_harmonics(x, centre, f0)
	top: f32 = -200
	for v in level[:n] do top = max(top, v)

	// Fit what's left after a typical source (-12 dB/oct, +6 from the lips) and the higher formants, over any gain and a
	// source slope held near the typical one. Loud harmonics count most.
	weight, slope: [MAX_H]f32
	sw, swx, sxx: f32
	for k in 0 ..< n {
		f := f32(k + 1) * f0
		weight[k] = clamp(1 + (level[k] - top) / 50, 0.03, 1)
		slope[k] = math.log2(f32(k + 1))
		level[k] += 6 * slope[k] - res_db(f, 3500) - res_db(f, 4500)
		sw += weight[k]
		swx += weight[k] * slope[k]
	}
	for k in 0 ..< n {
		slope[k] -= swx / sw
		sxx += weight[k] * slope[k] * slope[k]
	}
	sxx += 2

	c1: [N1]f32
	c2: [N2]f32
	c3: [N3]f32
	for &v, i in c1 do v = 240 * math.pow(f32(4.2), f32(i) / (N1 - 1)) // to 1000 Hz
	for &v, i in c2 do v = 600 * math.pow(f32(4.4), f32(i) / (N2 - 1)) // to 2640
	for &v, i in c3 do v = 2000 * math.pow(f32(1.7), f32(i) / (N3 - 1)) // to 3400
	best := max(f32)
	search :: proc(c1, c2, c3: []f32, level, weight, slope: []f32, f0, sw, sxx: f32, prev: [3]f32, best: ^f32, out: ^[3]f32) {
		n := len(level)
		lowest := min(0.95 * f0, 900) // singers keep F1 at or above the pitch
		r1: [N1][MAX_H]f32
		r2: [N2][MAX_H]f32
		r3: [N3][MAX_H]f32
		for k in 0 ..< n {
			f := f32(k + 1) * f0
			for c, i in c1 do r1[i][k] = res_db(f, c)
			for c, i in c2 do r2[i][k] = res_db(f, c)
			for c, i in c3 do r3[i][k] = res_db(f, c)
		}
		for f3, i3 in c3 do for f2, i2 in c2 {
			if f2 > f3 * 0.87 do continue
			rest: [MAX_H]f32
			for k in 0 ..< n do rest[k] = level[k] - r3[i3][k] - r2[i2][k]
			for f1, i1 in c1 {
				if f1 > f2 * 0.8 || f1 < lowest do continue
				s, sx, ss: f32
				#no_bounds_check for k in 0 ..< n {
					e := rest[k] - r1[i1][k]
					w := weight[k] * e
					s += w
					sx += w * slope[k]
					ss += w * e
				}
				cost := ss - s * s / sw - sx * sx / sxx
				if prev[0] > 0 {
					a, b, c := math.ln(f1 / prev[0]), math.ln(f2 / prev[1]), math.ln(f3 / prev[2])
					cost += 300 * (a * a + b * b + 0.5 * c * c)
				}
				if cost < best^ {
					best^ = cost
					out^ = {f1, f2, f3}
				}
			}
		}
	}
	search(c1[:], c2[:], c3[:], level[:n], weight[:n], slope[:n], f0, sw, sxx, prev, &best, &out)
	// again, finer, around the best
	near1, near2: [7]f32
	near3: [3]f32
	for &v, i in near1 do v = out[0] * (1 + 0.012 * f32(i - 3))
	for &v, i in near2 do v = out[1] * (1 + 0.012 * f32(i - 3))
	for &v, i in near3 do v = out[2] * (1 + 0.02 * f32(i - 1))
	search(near1[:], near2[:], near3[:], level[:n], weight[:n], slope[:n], f0, sw, sxx, prev, &best, &out)
	return
}
