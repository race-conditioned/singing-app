package voice

import "core:math"

// The same network as net_step, solved at one frequency at a time. Used to read off formants and the
// resonances below the folds without rendering any sound, which makes fitting fast.

// response: flow out of the lips and nose per unit flow through the glottis, at f Hz. The glottis is treated as
// closed (an ideal flow source), as for formants.
response :: proc(n: ^Net, f: f64) -> f64 {
	G: [N_NODES]complex128
	a: [N_NODES]complex128
	fold(n, f, G[:], a[:], 0, SUB0)
	P: [N_NODES]complex128
	P[0] = 1 / G[0]
	for i in 1 ..< SUB0 {
		p := n.parent[i]
		if a[i] != 0 do P[i] = a[i] * P[p] / (G[i] + a[i])
	}
	w := 2 * math.PI * f
	u: complex128
	for r in ([]int{LIPS, NOSE}) do u += P[r] * (1 / complex(n.rad_R[r], 0) + 1 / complex(0, w * n.rad_L[r]))
	return abs(u)
}

// impedance_below: the airway below the folds as seen from the glottis, |P/U| at f Hz. Its peaks are the
// subglottal resonances.
impedance_below :: proc(n: ^Net, f: f64) -> f64 {
	G: [N_NODES]complex128
	a: [N_NODES]complex128
	fold(n, f, G[:], a[:], SUB0, N_NODES)
	return abs(1 / G[SUB0])
}

// fold: admittance of every node in [from, to) with its children folded in. The lung end is a resistance to
// a fixed pressure, like the time-domain model.
@(private = "file")
fold :: proc(n: ^Net, f: f64, G, a: []complex128, from, to: int) {
	w := 2 * math.PI * f
	jw := complex(0, w)
	for i in from ..< to {
		g := jw * complex(n.C[i], 0)
		if n.wall_M[i] > 0 do g += 1 / (jw * complex(n.wall_M[i], 0) + complex(n.wall_R[i], 0) + complex(n.wall_K[i], 0) / jw)
		if n.rad_R[i] > 0 do g += 1 / complex(n.rad_R[i], 0) + 1 / (jw * complex(n.rad_L[i], 0))
		G[i] = g
		if n.parent[i] >= 0 && n.L[i] > 0 do a[i] = 1 / (jw * complex(n.L[i], 0) + complex(n.R[i], 0))
	}
	if to == N_NODES do G[N_NODES - 1] += 1 / (jw * complex(LUNG_L, 0) + complex(LUNG_R, 0))
	for i := to - 1; i > from; i -= 1 {
		p := n.parent[i]
		if p < 0 || a[i] == 0 do continue
		G[p] += a[i] * G[i] / (G[i] + a[i])
	}
}

// peaks: the first few resonance peaks of a response between lo and hi Hz.
peaks :: proc(n: ^Net, lo, hi: f64, out: []f64, below := false) -> int {
	STEP :: 8.0
	count := 0
	prev2, prev := 0.0, 0.0
	for f := lo; f <= hi && count < len(out); f += STEP {
		v := below ? impedance_below(n, f) : response(n, f)
		v = math.ln(v + 1e-30)
		if f > lo + STEP && prev > prev2 && prev >= v {
			// Parabola through the three points.
			d := prev2 - 2 * prev + v
			off := d != 0 ? 0.5 * (prev2 - v) / d : 0
			out[count] = f - STEP + off * STEP
			count += 1
		}
		prev2, prev = prev, v
	}
	return count
}

// peaks_fast: as peaks, for the airway's response only: a 24 Hz scan, then each peak refined with a parabola
// through three points 4 Hz apart around the first guess. Formant peaks are 40 Hz wide or more, so the coarse scan
// can't step over one, and the refined value matches the 8 Hz scan's to about a hertz at a third of the cost.
peaks_fast :: proc(n: ^Net, lo, hi: f64, out: []f64) -> int {
	STEP :: 24.0
	at :: proc(n: ^Net, f: f64) -> f64 {return math.ln(response(n, f) + 1e-30)}
	vertex :: proc(a, b, c, x, h: f64) -> f64 {
		d := a - 2 * b + c
		return x + (d != 0 ? 0.5 * (a - c) / d : 0) * h
	}
	count := 0
	prev2, prev := 0.0, 0.0
	for f := lo; f <= hi && count < len(out); f += STEP {
		v := at(n, f)
		if f > lo + STEP && prev > prev2 && prev >= v {
			guess := clamp(vertex(prev2, prev, v, f - STEP, STEP), f - 2 * STEP, f)
			H :: 4.0
			out[count] = vertex(at(n, guess - H), at(n, guess), at(n, guess + H), guess, H)
			count += 1
		}
		prev2, prev = prev, v
	}
	return count
}

// formants of a body and gesture, F1-F3.
formants :: proc(b: ^Body, g: ^Gesture) -> (out: [3]f64) {
	n: Net
	net_init(&n, 96000)
	sh := shape(b, g)
	net_params(&n, b, &sh)
	peaks_fast(&n, 150, 5000, out[:])
	return
}
