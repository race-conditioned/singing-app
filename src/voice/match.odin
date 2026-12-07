package voice

// Matching a held note by its sound: render candidate gestures and adjust the mouth, throat, folds, jitter and
// breath until the model's spectrum matches the recording's. Formant fitting only sees where the peaks of the
// airway are; this sees what's heard: every harmonic's level, the brightness in each band, and how full the gaps
// between harmonics are. It's what turning the dials by ear would do, with a lot more patience.

import "../dsp"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:sync"
import "core:thread"

MATCH_HARMONICS :: 10

Note_Features :: struct {
	harm:  [MATCH_HARMONICS]f64, // dB below the loudest harmonic
	bands: [4]f64, // dB of 1-2, 2-3, 3-4.5, 4.5-8 kHz against 50 Hz-8 kHz
	depth: f64, // valley_depth: harmonics over the gaps between them
}

// note_features: of a held note (mono, 48 kHz, at least 0.2 s) at f0, from its average spectrum.
note_features :: proc(x: []f32, f0: f64) -> (nf: Note_Features, ok: bool) {
	if len(x) < dsp.FFT_N || f0 <= 0 do return
	a := new(dsp.Analyser, context.temp_allocator)
	dsp.init(a)
	acc := make([]f64, len(a.db), context.temp_allocator)
	n := 0
	for at := 0; at + dsp.FFT_N <= len(x); at += 2048 {
		dsp.spectrum(a, x[at:][:dsp.FFT_N])
		for v, i in a.db do acc[i] += math.pow(10, f64(v) / 10)
		n += 1
	}
	db := make([]f32, len(acc), context.temp_allocator)
	for v, i in acc do db[i] = f32(10 * math.log10(v / f64(n) + 1e-30))
	return features_from_db(db, f0), true
}

// features_from_db: note_features of one spectrum (dB per FFT bin), e.g. the live analyser's.
features_from_db :: proc(db: []f32, f0: f64) -> (nf: Note_Features) {
	bin := f64(dsp.BIN_HZ)
	peak :: proc(db: []f32, f, bin: f64) -> f64 {
		top: f32 = -300
		for i in max(int(f * 0.96 / bin), 0) ..= min(int(f * 1.04 / bin) + 1, len(db) - 1) do top = max(top, db[i])
		return f64(top)
	}
	band :: proc(db: []f32, lo, hi, bin: f64) -> f64 {
		s: f64
		c := 0
		for i in int(lo / bin) ..< min(int(hi / bin), len(db)) {s += math.pow(10, f64(db[i]) / 10); c += 1}
		return 10 * math.log10(s / f64(max(c, 1)) + 1e-30)
	}
	top := -300.0
	for k in 0 ..< MATCH_HARMONICS {
		nf.harm[k] = peak(db, f64(k + 1) * f0, bin)
		top = max(top, nf.harm[k])
	}
	for &h in nf.harm do h -= top
	all := band(db, 50, 8000, bin)
	edges := [5]f64{1000, 2000, 3000, 4500, 8000}
	for k in 0 ..< 4 do nf.bands[k] = band(db, edges[k], edges[k + 1], bin) - all
	nf.depth = valley_depth(db, f0)
	return
}

// render_features: a gesture sung at f0 for half a second, measured as note_features over its second half.
render_features :: proc(b: Body, g: Gesture, f0: f64) -> (Note_Features, bool) {
	v := new(Voice, context.temp_allocator)
	init(v, b, g)
	v.pitch = f0
	x := make([]f32, int(0.5 * RATE), context.temp_allocator)
	render(v, x)
	return note_features(x[int(0.18 * RATE):], f0)
}

// feature_distance: how different two notes sound, roughly in dB.
feature_distance :: proc(a, b: Note_Features) -> f64 {
	h: f64
	for k in 0 ..< MATCH_HARMONICS {
		// Below -45 dB a harmonic is lost in noise, the room or the recording's processing.
		d := max(a.harm[k], -45) - max(b.harm[k], -45)
		h += d * d
	}
	bd: f64
	for k in 0 ..< 4 do bd += sq(a.bands[k] - b.bands[k])
	return math.sqrt(h / MATCH_HARMONICS) + 0.5 * math.sqrt(bd / 4) + 0.25 * abs(a.depth - b.depth)
}

// character_distance: how different two notes' character is, for notes at different pitches, where harmonic
// levels can't be compared one for one: the balance across frequency bands, the fundamental against the 2nd
// harmonic, and how full the gaps between harmonics are. Keeping these while the pitch moves is what a singer's
// vowel modification does (a belt keeps F1 on H2 as it climbs, so the jaw opens going up).
character_distance :: proc(a, b: Note_Features, depth := true) -> f64 {
	bd: f64
	for k in 0 ..< 4 do bd += sq(a.bands[k] - b.bands[k])
	h12 := (max(a.harm[0], -45) - a.harm[1]) - (max(b.harm[0], -45) - b.harm[1])
	return math.sqrt(bd / 4) + 0.5 * abs(h12) + (depth ? 0.25 * abs(a.depth - b.depth) : 0)
}

// match_range: the range of dial i in this match.
match_range :: proc(m: ^Match, i: int) -> (lo, hi: f64) {
	if m.lo[i] == 0 && m.hi[i] == 0 do return MATCH_DIALS[i].lo, MATCH_DIALS[i].hi
	return m.lo[i], m.hi[i]
}

// The dials a match moves, and their ranges.
MATCH_DIALS := [?]Dial {
	{offset_of(Gesture, tongue_pos), -1, 1},
	{offset_of(Gesture, tongue_height), 0, 1},
	{offset_of(Gesture, tongue_root), -1, 1},
	{offset_of(Gesture, jaw), 0, JAW_MAX},
	{offset_of(Gesture, lip_open), 0.05, LIPS_MAX},
	{offset_of(Gesture, lip_round), 0, 1},
	{offset_of(Gesture, lip_spread), 0, 1},
	{offset_of(Gesture, larynx), -1, LARYNX_MAX},
	{offset_of(Gesture, twang), 0, 1},
	{offset_of(Gesture, pharynx_squeeze), 0, 1},
	{offset_of(Gesture, ta), 0, 1},
	{offset_of(Gesture, adduction), 0.1, 1},
	{offset_of(Gesture, jitter), 0, 1},
	{offset_of(Gesture, lung_pressure), 0.6, 4.5},
}
M :: len(MATCH_DIALS)

Match :: struct {
	character: bool, // compare by character_distance (another pitch) rather than feature_distance
	no_depth:  bool, // leave the gap depth out (it measures differently at another pitch)
	lo, hi:    [M]f64, // the ranges this match may use (0, 0: the dial's own)
	b:     Body,
	f0:    f64,
	want:  Note_Features,
	base:  Gesture, // the dials not matched (false folds, growl, ...)
	start: [M]f64,
}

match_gesture :: proc(m: ^Match, x: [M]f64) -> Gesture {
	g := m.base
	for d, i in MATCH_DIALS {
		lo, hi := match_range(m, i)
		dial(&g, d)^ = clamp(x[i], lo, hi)
	}
	return g
}

match_cost :: proc(m: ^Match, x: [M]f64) -> f64 {
	pen: f64
	for d, i in MATCH_DIALS {
		lo, hi := match_range(m, i)
		pen += sq((x[i] - clamp(x[i], lo, hi)) / (d.hi - d.lo))
	}
	// A light pull towards where it started: of the shapes that sound alike, keep the nearest.
	pull: f64
	for d, i in MATCH_DIALS do pull += sq((x[i] - m.start[i]) / (d.hi - d.lo))
	got, ok := render_features(m.b, match_gesture(m, x), m.f0)
	free_all(context.temp_allocator)
	if !ok do return 1e3
	d := m.character ? character_distance(got, m.want, !m.no_depth) : feature_distance(got, m.want)
	return d + 50 * pen + 0.1 * pull
}

// match_from: Nelder-Mead from one start, `evals` renders at most.
match_from :: proc(m: ^Match, start: Gesture, evals: int) -> (best: Gesture, cost: f64) {
	g := start
	for d, i in MATCH_DIALS {
		lo, hi := match_range(m, i)
		m.start[i] = clamp(dial(&g, d)^, lo, hi)
	}
	pts: [M + 1][M]f64
	val: [M + 1]f64
	used := 0
	for i in 0 ..= M {
		pts[i] = m.start
		if i > 0 {
			lo, hi := match_range(m, i - 1)
			step := 0.15 * (hi - lo) // 0 for a pinned dial: the simplex never moves it
			pts[i][i - 1] += pts[i][i - 1] + step <= hi ? step : -step
		}
		val[i] = match_cost(m, pts[i]); used += 1
	}
	for used < evals {
		for i in 1 ..= M do for j := i; j > 0 && val[j] < val[j - 1]; j -= 1 {
			pts[j], pts[j - 1] = pts[j - 1], pts[j]
			val[j], val[j - 1] = val[j - 1], val[j]
		}
		if val[M] - val[0] < 0.02 do break
		c: [M]f64
		for i in 0 ..< M do c += pts[i]
		c /= M
		r := c + (c - pts[M])
		fr := match_cost(m, r); used += 1
		switch {
		case fr < val[0]:
			e := c + 2 * (c - pts[M])
			fe := match_cost(m, e); used += 1
			if fe < fr {pts[M], val[M] = e, fe} else {pts[M], val[M] = r, fr}
		case fr < val[M - 1]:
			pts[M], val[M] = r, fr
		case:
			k := c + 0.5 * (pts[M] - c)
			fk := match_cost(m, k); used += 1
			if fk < val[M] {
				pts[M], val[M] = k, fk
			} else {
				for i in 1 ..= M {
					pts[i] = pts[0] + 0.5 * (pts[i] - pts[0])
					val[i] = match_cost(m, pts[i]); used += 1
				}
			}
		}
	}
	for i in 1 ..= M do if val[i] < val[0] {pts[0], val[0] = pts[i], val[i]}
	return match_gesture(m, pts[0]), val[0]
}

// match_note: the gesture whose sound best matches `want`, from several starts at once (one thread each).
// `progress` (0 .. 1) is updated as the starts finish.
match_note :: proc(b: Body, f0: f64, want: Note_Features, starts: []Gesture, evals := 400, progress: ^f64 = nil) -> (best: Gesture, cost: f64) {
	Run :: struct {
		m:      Match,
		start:  Gesture,
		evals:  int,
		best:   Gesture,
		cost:   f64,
		done:   ^int,
		n:      int,
		progress: ^f64,
	}
	done := 0
	runs := make([]Run, len(starts), context.temp_allocator)
	ts := make([]^thread.Thread, len(starts), context.temp_allocator)
	for s, i in starts {
		runs[i] = {m = {b = b, f0 = f0, want = want, base = s}, start = s, evals = evals, done = &done, n = len(starts), progress = progress}
		ts[i] = thread.create_and_start_with_poly_data(&runs[i], proc(r: ^Run) {
			r.best, r.cost = match_from(&r.m, r.start, r.evals)
			d := sync.atomic_add(r.done, 1) + 1
			if r.progress != nil do intrinsics.atomic_store(r.progress, f64(d) / f64(r.n))
		})
	}
	cost = math.F64_MAX
	for t, i in ts {
		thread.join(t)
		thread.destroy(t)
		if MATCH_VERBOSE do fmt_cost(i, runs[i].cost)
		if runs[i].cost < cost {cost = runs[i].cost; best = runs[i].best}
	}
	return
}

MATCH_VERBOSE := false
fmt_cost :: proc(i: int, c: f64) {fmt.printfln("  start %d ended at %.1f", i, c)}

// adapt_to_pitch: the target, moved to another pitch so that it keeps its character there (see
// character_distance), staying as near the target's dials as it can.
//
// Only what a singer modifies between notes moves: the mouth, larynx and twang, and breath a little (±25%). The
// folds (weight, closure) and grit stay as they were: left free, the match made low notes breathy and raspy to
// imitate how a high note's harmonics sit, which is the pitch, not the sound.
adapt_to_pitch :: proc(b: Body, target: Gesture, from_f0, to_f0: f64, evals := 250) -> (g: Gesture, cost: f64) {
	want, ok := render_features(b, target, from_f0)
	if !ok do return target, 0
	m := Match{character = true, no_depth = true, b = b, f0 = to_f0, want = want, base = target}
	t := target
	for d, i in MATCH_DIALS {
		v := dial(&t, d)^
		switch d.offset {
		case offset_of(Gesture, ta), offset_of(Gesture, adduction), offset_of(Gesture, jitter):
			m.lo[i], m.hi[i] = v, v
		case offset_of(Gesture, lung_pressure):
			m.lo[i], m.hi[i] = v * 0.8, v * 1.25
		}
	}
	return match_from(&m, target, evals)
}
