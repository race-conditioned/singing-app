package voice

import "base:intrinsics"
import "core:math"
import "core:sync"
import "core:thread"

// Fitting: find the mouth and throat settings that give a sound. This is the first piece of working out what a
// singer is doing. Many settings give the same formants (round the lips or lower the larynx, and both lower
// them), so the fit prefers small moves away from a relaxed start.

// The dials a vowel fit may move, and their ranges.
Dial :: struct {
	offset: uintptr,
	lo, hi: f64,
}

VOWEL_DIALS := [?]Dial {
	{offset_of(Gesture, tongue_pos), -1, 1},
	{offset_of(Gesture, tongue_height), 0, 1},
	{offset_of(Gesture, tongue_root), -1, 1},
	{offset_of(Gesture, jaw), 0, 1}, // a scream's wider jaw (to JAW_MAX) is only for match_note: vowels don't need it
	{offset_of(Gesture, lip_open), 0.05, 1},
	{offset_of(Gesture, lip_round), 0, 1},
	{offset_of(Gesture, larynx), -1, 1},
}

dial :: proc(g: ^Gesture, d: Dial) -> ^f64 {return cast(^f64)(uintptr(g) + d.offset)}

// formant_error: how far a gesture's formants are from the target, in squared log ratio. F3 counts for less:
// it depends most on anatomy the singer can't change.
F3_WEIGHT := [3]f64{1, 1, 0.3}

formant_error :: proc(b: ^Body, g: ^Gesture, want: [3]f64) -> f64 {
	got := formants(b, g)
	w := F3_WEIGHT
	e: f64
	for k in 0 ..< 3 {
		if got[k] <= 0 do return 100
		e += w[k] * sq(math.ln(got[k] / want[k]))
	}
	return e
}

N_DIALS :: len(VOWEL_DIALS)

// A fit in progress: what's being matched, and an optional pull towards the previous frame's dials so a fitted
// movement stays smooth (the face can't jump between two shapes that sound alike).
Fit :: struct {
	b:      ^Body,
	base:   Gesture, // dials that aren't fitted (folds, velum, ...)
	want:   [3]f64,
	larynx: bool,
	prev:   [N_DIALS]f64,
	smooth: f64,
}

dials_of :: proc(g: Gesture) -> (x: [N_DIALS]f64) {
	g := g
	for d, i in VOWEL_DIALS do x[i] = dial(&g, d)^
	return
}

gesture_of :: proc(f: ^Fit, x: [N_DIALS]f64) -> Gesture {
	g := f.base
	for d, i in VOWEL_DIALS {
		if !f.larynx && d.offset == offset_of(Gesture, larynx) do continue
		dial(&g, d)^ = clamp(x[i], d.lo, d.hi)
	}
	return g
}

fit_cost :: proc(f: ^Fit, x: [N_DIALS]f64) -> f64 {
	pen: f64
	for d, i in VOWEL_DIALS do pen += sq(x[i] - clamp(x[i], d.lo, d.hi))
	g := gesture_of(f, x)
	// Prefer small, relaxed moves: a light pull towards a resting larynx and tongue root.
	reg := 0.002 * (sq(x[2]) + sq(x[6]))
	move: f64
	// The larynx moves slowly and the fit can't tell it from the lips by ear: make it sticky.
	if f.smooth > 0 do for i in 0 ..< N_DIALS do move += (i == 6 ? 8 : 1) * sq(x[i] - f.prev[i])
	return formant_error(f.b, &g, f.want) + 10 * pen + reg + f.smooth * move
}

// simplex: Nelder-Mead from `start`, first steps of `step`.
simplex :: proc(f: ^Fit, start: [N_DIALS]f64, step: f64, iters: int) -> ([N_DIALS]f64, f64) {
	N :: N_DIALS
	pts: [N + 1][N]f64
	val: [N + 1]f64
	for i in 0 ..= N {
		pts[i] = start
		if i > 0 do pts[i][i - 1] += step
		val[i] = fit_cost(f, pts[i])
	}
	for _ in 0 ..< iters {
		for i in 1 ..= N do for j := i; j > 0 && val[j] < val[j - 1]; j -= 1 {
			pts[j], pts[j - 1] = pts[j - 1], pts[j]
			val[j], val[j - 1] = val[j - 1], val[j]
		}
		if val[N] - val[0] < 1e-7 do break
		c: [N]f64
		for i in 0 ..< N do c += pts[i]
		c /= N
		r := c + (c - pts[N])
		fr := fit_cost(f, r)
		switch {
		case fr < val[0]:
			e := c + 2 * (c - pts[N])
			fe := fit_cost(f, e)
			if fe < fr {pts[N], val[N] = e, fe} else {pts[N], val[N] = r, fr}
		case fr < val[N - 1]:
			pts[N], val[N] = r, fr
		case:
			k := c + 0.5 * (pts[N] - c)
			fk := fit_cost(f, k)
			if fk < val[N] {
				pts[N], val[N] = k, fk
			} else {
				for i in 1 ..= N {
					pts[i] = pts[0] + 0.5 * (pts[i] - pts[0])
					val[i] = fit_cost(f, pts[i])
				}
			}
		}
	}
	for i in 1 ..= N do if val[i] < val[0] {pts[0], val[0] = pts[i], val[i]}
	return pts[0], val[0]
}

// fit_vowel: the vowel dials for these formants, from a few starting shapes, keeping the best. `start` supplies
// the dials that aren't fitted (folds, velum, and so on).
fit_vowel :: proc(b: ^Body, want: [3]f64, start := NEUTRAL, larynx := true) -> (best: Gesture, err: f64) {
	SEEDS :: [?][N_DIALS]f64 {
		{0.8, 0.8, 0.3, 0.2, 0.4, 0, 0}, // ee
		{0.1, 0.8, 0, 0.2, 0.2, 0.8, 0}, // oo
		{-0.7, 0.6, -0.3, 0.7, 0.7, 0, 0}, // ah
		{0.5, 0.4, 0, 0.5, 0.6, 0, 0}, // eh
		{0, 0.3, 0, 0.4, 0.4, 0.3, 0}, // neutral
	}
	f := Fit{b = b, base = start, want = want, larynx = larynx}
	err = math.F64_MAX
	seeds := SEEDS
	for s in seeds {
		x, e := simplex(&f, s, 0.25, 250)
		if e < err {err = e; best = gesture_of(&f, x)}
	}
	return
}

// fit_next: the next frame of a movement: a short search from the last frame's dials, pulled towards them.
fit_next :: proc(b: ^Body, want: [3]f64, last: Gesture, smooth := 0.02, iters := 80, larynx := true) -> (Gesture, f64) {
	f := Fit{b = b, base = last, want = want, larynx = larynx, prev = dials_of(last), smooth = smooth}
	x, e := simplex(&f, f.prev, 0.08, iters)
	return gesture_of(&f, x), e
}

// Heard: what the analyser hears in one 10 ms frame of a recording.
Heard :: struct {
	voiced: bool,
	level:  f64, // dBFS
	f0:     f64,
	forms:  [3]f64,
}

// fit_track: a recording's frames (10 ms apart) as a track for this body. Pitch and loudness are copied; the
// mouth and throat are fitted to the formants, frame by frame, each starting from the last. The folds keep
// `voice`'s settings (fitting them is still to do). Returns the formants the fitted track makes, for checking.
fit_track :: proc(body: Body, frames: []Heard, voice := Gesture{}, allocator := context.allocator, loudest := -200.0, fast := false) -> (tr: Track, made: [][3]f64) {
	b := body
	base := voice
	if base == {} do base = with_folds(VOWELS[.SCHWA], .Mix)
	tr.body = body
	tr.keys = make([dynamic]Key, allocator)
	made = make([][3]f64, len(frames), allocator)
	loud := loudest // the level breath is measured from; by default this stretch's loudest
	if loud <= -200 do for h in frames do if h.voiced do loud = max(loud, h.level)
	last := base
	have := false
	quiet := base
	quiet.lung_pressure = 0
	// fast: when a frame's fit is stuck, restart from the nearest IPA vowel (one short search) rather than from
	// five shapes (a long one). For whole songs.
	ipa_hz: [len(IPA)][3]f64
	if fast do for &v, i in IPA {
		g := v.g
		ipa_hz[i] = formants(&b, &g)
	}
	for h, i in frames {
		t := f64(i) * 0.01
		if !h.voiced || h.forms[0] <= 0 || h.forms[1] <= 0 {
			q := last
			q.lung_pressure = 0
			append(&tr.keys, Key{t = t, pitch = 0, g = q})
			continue
		}
		want := h.forms
		if want[2] <= want[1] do want[2] = want[1] * 1.4
		g: Gesture
		if fast {
			start := have ? last : base
			e: f64
			g, e = fit_next(&b, want, start, have ? 0.02 : 0, have ? 40 : 60)
			if e > 0.004 {
				n, _, _ := nearest_vowel(ipa_hz[:], want)
				if n >= 0 {
					g2, e2 := fit_next(&b, want, with_vowel(start, n), 0, 60)
					if e2 < e do g = g2
				}
			}
			have = true
		} else if !have {
			g, _ = fit_vowel(&b, want, base)
			have = true
		} else {
			e: f64
			g, e = fit_next(&b, want, last)
			// Stuck (a short search can't get from one tongue position to a very different one): search afresh.
			if e > 0.004 {
				g2, e2 := fit_vowel(&b, want, last)
				if e2 < e do g = g2
			}
		}
		// Loudness: sound pressure rises about 9 dB per doubling of breath pressure.
		g.lung_pressure = base.lung_pressure * math.pow(2, (h.level - loud) / 9)
		append(&tr.keys, Key{t = t, pitch = h.f0, g = g})
		made[i] = formants(&b, &g)
		last = g
	}
	return
}

// body_for_f3: the body with its tract length set so that a relaxed vowel's F3 is `f3`. Across many vowels a
// voice's median F3 sits near its relaxed-vowel F3 and depends mostly on tract length, so this calibrates a body
// to a voice before fitting what it does; otherwise a longer tract would be read as a lower larynx.
body_for_f3 :: proc(b: Body, f3: f64) -> (Body, f64) {
	if f3 <= 0 do return b, 1
	lo, hi := 0.75, 1.3
	g := VOWELS[.SCHWA]
	for _ in 0 ..< 30 {
		mid := (lo + hi) / 2
		s := scale_tract(b, mid)
		if formants(&s, &g)[2] > f3 do lo = mid // too short: lengthen
		else do hi = mid
	}
	k := (lo + hi) / 2
	return scale_tract(b, k), k
}

// fit_track_parallel: fit_track over a long recording, cut at gaps of 50 ms or more into stretches fitted at the
// same time on `threads` threads. Each stretch starts afresh, which is what fit_track does after a gap anyway.
fit_track_parallel :: proc(body: Body, frames: []Heard, threads := 8, progress: ^f64 = nil, allocator := context.allocator) -> (tr: Track) {
	loud := -200.0
	for h in frames do if h.voiced do loud = max(loud, h.level)
	Stretch :: struct {from, to: int, keys: []Key}
	stretches := make([dynamic]Stretch, context.temp_allocator)
	start := 0
	gap := 0
	for h, i in frames {
		if h.voiced {gap = 0; continue}
		gap += 1
		if gap == 5 && i - 4 > start + 1 {
			append(&stretches, Stretch{from = start, to = i - 4})
			start = i - 4
		}
	}
	append(&stretches, Stretch{from = start, to = len(frames)})
	Job :: struct {
		body:      Body,
		frames:    []Heard,
		stretches: []Stretch,
		loud:      f64,
		next, done: int,
		progress:  ^f64,
	}
	job := Job{body = body, frames = frames, stretches = stretches[:], loud = loud, progress = progress}
	work :: proc(j: ^Job) {
		for {
			i := sync.atomic_add(&j.next, 1)
			if i >= len(j.stretches) do return
			s := &j.stretches[i]
			t, _ := fit_track(j.body, j.frames[s.from:s.to], {}, context.allocator, j.loud, fast = true)
			s.keys = t.keys[:]
			free_all(context.temp_allocator)
			d := sync.atomic_add(&j.done, 1) + 1
			if j.progress != nil do intrinsics.atomic_store(j.progress, f64(d) / f64(len(j.stretches)))
		}
	}
	ts := make([dynamic]^thread.Thread, context.temp_allocator)
	for _ in 0 ..< max(threads, 1) do append(&ts, thread.create_and_start_with_poly_data(&job, work))
	for t in ts {thread.join(t); thread.destroy(t)}
	tr.body = body
	tr.keys = make([dynamic]Key, 0, len(frames), allocator)
	for s in stretches {
		for k in s.keys {
			k := k
			k.t += f64(s.from) * 0.01
			append(&tr.keys, k)
		}
		delete(s.keys)
	}
	return
}
