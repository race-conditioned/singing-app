package voice

import "../dsp"
import "core:math"

// Fitting the folds: how heavy they are (TA: chest weight) and how firmly they close (adduction). Formants can't
// tell; the balance of the harmonics can: heavy, firmly closed folds make strong upper harmonics against the
// fundamental, light or breathy ones a strong fundamental and a steep fall. With the mouth already fitted, each
// candidate is sung through the same airway at the same pitch, so the formants' share of the harmonic levels is
// accounted for, and the levels are compared with the recording's.

FOLD_GRID_TA := [?]f64{0, 0.3, 0.6, 0.9}
FOLD_GRID_ADD := [?]f64{0.35, 0.5, 0.65, 0.8}
FOLD_HARMONICS :: 8

// harmonics_of: H1-H8 of a gesture sung at f0, dB below the loudest, as the app's analyser measures them.
harmonics_of :: proc(b: Body, g: Gesture, f0: f64) -> (h: [FOLD_HARMONICS]f64, ok: bool) {
	h, _, ok = voice_measures(b, g, f0)
	return
}

// voice_measures: harmonics (as harmonics_of) and the ring (dsp.Frame.ring) of a gesture sung at f0.
voice_measures :: proc(b: Body, g: Gesture, f0: f64) -> (h: [FOLD_HARMONICS]f64, ring: f64, ok: bool) {
	v := new(Voice, context.temp_allocator)
	init(v, b, g)
	v.pitch = f0
	x := make([]f32, int(0.3 * RATE) + dsp.FFT_N, context.temp_allocator)
	render(v, x)
	a := new(dsp.Analyser, context.temp_allocator)
	dsp.init(a)
	f := dsp.analyse(a, x[len(x) - dsp.FFT_N:])
	f = dsp.analyse(a, x[len(x) - dsp.FFT_N:]) // the analyser smooths over frames; a second look settles it
	if !f.voiced do return
	for k in 0 ..< FOLD_HARMONICS do h[k] = f64(f.harm[k])
	return h, f64(f.ring), true
}

TWANG_GRID := [?]f64{0, 0.3, 0.6, 0.85}

// fit_twang: the twang (narrowing above the folds) whose ring best matches `ring` (dB), with the folds and
// mouth already fitted.
fit_twang :: proc(b: Body, g: Gesture, f0, ring: f64) -> (best: f64, err: f64) {
	err = math.F64_MAX
	for tw in TWANG_GRID {
		h := g
		h.twang = tw
		if h.lung_pressure == 0 do h.lung_pressure = 1.5
		_, r, ok := voice_measures(b, h, f0)
		if ok && abs(r - ring) < err {err = abs(r - ring); best = tw}
	}
	return
}

harmonic_error :: proc(a, b: [FOLD_HARMONICS]f64) -> f64 {
	e: f64
	for k in 0 ..< FOLD_HARMONICS {
		// Below -40 dB a harmonic is lost in noise or the recording's processing: don't count how far below.
		d := max(a[k], -40) - max(b[k], -40)
		e += d * d
	}
	return math.sqrt(e / FOLD_HARMONICS)
}

// fit_folds: the grid point whose harmonics best match `want` (dB below the loudest), then a finer look around
// it. Returns the gesture with ta and adduction set, and the rms error in dB.
fit_folds :: proc(b: Body, mouth: Gesture, f0: f64, want: [FOLD_HARMONICS]f64) -> (best: Gesture, err: f64) {
	err = math.F64_MAX
	best = mouth
	try :: proc(b: Body, mouth: Gesture, f0, ta, add: f64, want: [FOLD_HARMONICS]f64, best: ^Gesture, err: ^f64) {
		g := mouth
		g.ta, g.adduction = clamp(ta, 0, 1), clamp(add, 0, 1)
		if g.lung_pressure == 0 do g.lung_pressure = 1.5
		h, ok := harmonics_of(b, g, f0)
		if !ok do return
		e := harmonic_error(h, want)
		if e < err^ {err^ = e; best^ = g}
	}
	for ta in FOLD_GRID_TA do for add in FOLD_GRID_ADD do try(b, mouth, f0, ta, add, want, &best, &err)
	// Refine: half steps around the best.
	c := best
	for dt in ([]f64{-0.15, 0, 0.15}) do for da in ([]f64{-0.075, 0, 0.075}) {
		if dt == 0 && da == 0 do continue
		try(b, mouth, f0, c.ta + dt, c.adduction + da, want, &best, &err)
	}
	return
}
