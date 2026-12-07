package voice

import "core:math"
import "core:slice"

// Vocal folds: a lower and an upper mass on each side (Ishizaka & Flanagan 1972, as simplified by Steinecke &
// Herzel 1995, which lets the left and right folds differ). Air pressure pushes them apart; springs, collisions
// and the Bernoulli suction of the airflow close them.
//
// The masses and springs come from muscle settings, following the rules of Titze & Story (2002): the
// cricothyroid (CT) stretches the folds, making them longer, thinner and stiffer, so pitch rises; the
// thyroarytenoid (TA) shortens them and makes them thicker and deeper in vibration, which is what chest voice is;
// the adductors close the gap between them. Pitch is not set directly: it comes out of the physics.

TISSUE :: 1040.0 // kg/m³
DAMP := [2]f64{0.05, 0.1} // damping ratios, lower and upper mass
DIVERGE :: f64(#config(DIVERGE, 0))
PRESS :: f64(#config(PRESS, 2))
ZIP :: f64(#config(ZIP, 0)) // mm², see fold_step
CONTACT :: f64(#config(CONTACT, 2.5)) // tissue in contact is this much stiffer. Softer lets closure last; 12 bounced the folds apart at once

Folds :: struct {
	x, v:   [2][2]f64, // [side][lower, upper] displacement from rest, m; positive opens
	// Set by fold_params
	m, k, r, c, d: [2][2]f64,
	kc:     [2]f64,
	length: f64,
	rest:   [2]f64, // rest area at the lower and upper mass, m²
	gap:    f64, // posterior leak, m²
	// Pitch control
	tune:   f64, // stiffness correction learnt from the measured pitch
	mean:   f64,
	last_cross: f64, // sample index of the last upward crossing
	period: f64, // samples
	clock:  f64,
	f0:     f64,
	prev_pos: f64,
	periods:  [3]f64,
	np:       int,
	was_shut: bool,
	closed_recently: int,
}

// string_f0: the pitch a stretched fold would have as a string (Titze): f = (1/2L)·√(σ/ρ).
string_f0 :: proc(b: ^Body, ct, ta: f64) -> (f, strain, length: f64) {
	strain = max(0.2 * (3 * ct - ta) - 0.04, -0.4) // folds shorten by 40% at most
	length = b.fold_length * CM * (1 + strain)
	// Passive tissue stiffens exponentially with stretch; TA adds active stress to the part that vibrates.
	sigma := 18e3 * math.exp(6.5 * strain) * b.fold_stiffness + 60e3 * ta * ta * 0.3
	f = 1 / (2 * length) * math.sqrt(sigma / TISSUE)
	return
}

// ct_for: the CT setting that gives f Hz with this much TA, before the learnt correction.
ct_for :: proc(b: ^Body, f, ta: f64) -> f64 {
	lo, hi := 0.0, 1.3 // slack (below 0) is for fry with the pitch left free; the pitch can rise there again
	for _ in 0 ..< 40 {
		mid := (lo + hi) / 2
		g, _, _ := string_f0(b, mid, ta)
		if g < f do lo = mid
		else do hi = mid
	}
	return (lo + hi) / 2
}

fold_params :: proc(fd: ^Folds, b: ^Body, g: ^Gesture) {
	ta := clamp(g.ta, 0, 1)
	f, strain, L := string_f0(b, g.ct, ta)
	if fd.tune == 0 do fd.tune = 1
	f *= fd.tune
	fd.length = L
	// Thicker and deeper with TA, thinner when stretched.
	T := b.fold_thickness * CM * (0.55 + 0.65 * ta) / (1 + 0.8 * strain)
	D := b.fold_depth * CM * (0.5 + 0.7 * ta) / (1 + 0.3 * strain)
	share := 0.7 + 0.12 * ta // the lower mass carries more of the thickness in chest voice
	w := 2 * math.PI * f
	asym := clamp(g.asymmetry, 0, 1)
	for side in 0 ..< 2 {
		q := side == 1 ? 1 - 0.45 * asym : 1.0 // the right fold is slacker and heavier
		d1, d2 := T * share, T * (1 - share)
		m1, m2 := TISSUE * L * d1 * D / q, TISSUE * L * d2 * D / q
		// Natural frequency of the lower mass near the string pitch; the upper mass is softer. In thick (chest)
		// folds the two edges are more loosely coupled, so the upper edge lags the lower: the glottis closes from
		// below while the top is still closing, which lengthens closure and sharpens it (the vertical phase
		// difference of the body-cover model).
		k1 := m1 * w * w * 0.6 * q * q
		k2 := m2 * w * w * 0.45 * q * q
		fd.m[side] = {m1, m2}
		fd.k[side] = {k1, k2}
		fd.kc[side] = k1 * (0.5 - 0.38 * ta)
		fd.d[side] = {d1, d2}
		fd.c[side] = {CONTACT * k1, CONTACT * k2}
		fd.r[side] = {2 * DAMP[0] * math.sqrt(m1 * k1), 2 * DAMP[1] * math.sqrt(m2 * k2)}
	}
	// Adduction sets the gap at rest; closure happens during the vibration (Ishizaka & Flanagan). The gap is
	// measured in units of how far 1 kPa pushes the lower mass, so a setting means the same thing at any pitch:
	// stiffer, higher folds swing less, and a fixed gap would be a clamp up high and a chasm down low.
	// Around 0.5 the folds rest a hair apart, as in normal voice; towards 1 they overlap (pressed); towards 0
	// they're too far apart to meet (breathy, then a whisper).
	swing := 1000 * L * fd.d[0][0] / fd.k[0][0]
	add := clamp(g.adduction, 0, 1) * (1 - clamp(g.devoice, 0, 1))
	half := (0.6 - add) * 2 * swing
	// Pressing hard (past 0.7) squeezes the folds together faster still: pressed voice and belt hold closure
	// for longer than chest (closed for ~0.4 of the cycle against ~0.37 here; head ~0.27).
	if add > 0.7 do half = (0.6 - 0.7) * 2 * swing + (0.7 - add) * 2 * PRESS * swing
	// The upper edge rests a little further out in thin folds (a convergent glottis) and, with DIVERGE, a little
	// further in for thick ones: a divergent glottis, which holds closure for longer (Titze 2006, ch. 4).
	fd.rest = {2 * L * half, 2 * L * (half + swing * (0.1 * (1 - ta) - DIVERGE * ta))}
	// Devoicing opens the back of the glottis wide (the arytenoids swing apart): ~0.6 cm² for p, t, k, s, f, h.
	fd.gap = (max(g.breath_gap, 0) + 0.6 * clamp(g.devoice, 0, 1)) * CM2
}

// fold_step advances the folds one sample. P_sub, P_sup: pressure below and above; U: flow through the glottis.
fold_step :: proc(fd: ^Folds, h, P_sub, P_sup, U: f64) -> Glottis {
	L := fd.length
	a1 := fd.rest[0] + L * (fd.x[0][0] + fd.x[1][0])
	a2 := fd.rest[1] + L * (fd.x[0][1] + fd.x[1][1])
	amin := min(a1, a2)
	// Pressure on each mass. Closed below: the full pressure from beneath on the lower mass. Closed above only:
	// the space between the edges is at the pressure below. Open: Bernoulli in the lower part, and the air
	// leaves the folds as a jet at the narrowest point, at the pressure above.
	p1, p2: f64
	switch {
	case a1 <= 0:
		p1, p2 = P_sub, P_sup
	case a2 <= 0:
		p1, p2 = P_sub, P_sub
	case:
		p1 = P_sub - 0.5 * RHO * (U / a1) * (U / a1)
		p1 = max(p1, P_sup)
		p2 = P_sup
	}
	for side in 0 ..< 2 {
		x, v := &fd.x[side], &fd.v[side]
		m, k, r, c, d := fd.m[side], fd.k[side], fd.r[side], fd.c[side], fd.d[side]
		kc := fd.kc[side]
		F := [2]f64{p1 * L * d[0], p2 * L * d[1]}
		areas := [2]f64{a1, a2}
		for i in 0 ..< 2 {
			o := 1 - i
			f := F[i] - k[i] * x[i] - kc * (x[i] - x[o]) - r[i] * v[i]
			if areas[i] < 0 { // in contact: tissue pushes back, and the contact damps
				f -= c[i] * areas[i] / (2 * L)
				f -= 2 * math.sqrt(m[i] * k[i]) * v[i]
			}
			v[i] += f / m[i] * h
		}
		for i in 0 ..< 2 do x[i] += v[i] * h
	}
	// Measure the pitch: from the moments the glottis opens, or, for folds that never close (falsetto, breathy),
	// upward crossings of the lower mass's average position. The period is the median of the last three, so a
	// growl or fry pulling single cycles about doesn't throw the pitch control.
	fd.clock += 1
	pos := fd.x[0][0]
	prev := fd.mean
	fd.mean += (pos - fd.mean) * 0.002
	closes := fd.closed_recently > 0
	cross := closes ? (fd.was_shut && amin > 0) : (fd.prev_pos <= prev && pos > fd.mean)
	if amin <= 0 do fd.closed_recently = 2 * INNER / 100 // 20 ms
	else if fd.closed_recently > 0 do fd.closed_recently -= 1
	fd.was_shut = amin <= 0
	if cross {
		if fd.last_cross > 0 {
			p := fd.clock - fd.last_cross
			if p > 20 {
				fd.periods[fd.np % len(fd.periods)] = p
				fd.np += 1
				m := fd.periods
				n := min(fd.np, len(m))
				slice.sort(m[:n])
				fd.period = m[n / 2]
			}
		}
		fd.last_cross = fd.clock
	}
	fd.prev_pos = pos
	// Real folds close like a zip, from one end, over a millisecond or so; two masses close along their whole
	// length at once, which sprays high frequencies. A smooth floor (soft-plus of width ZIP) instead of a hard
	// cut at zero area stands in for the zip.
	eps := ZIP * 1e-6
	open := 0.5 * (amin + math.sqrt(amin * amin + eps * eps))
	return {area = open + fd.gap, thickness = fd.d[0][0] + fd.d[0][1], length = L}
}

// False (ventricular) folds: a pair of looser, heavier folds just above the true ones. Squeezed in, they narrow
// the airway (constriction); close enough, the flow sets them vibrating too, usually at half the true folds'
// rate or chaotically, which is the grit of fry distortion and many screams (Bailly, Henrich & Pelorson 2010).
// One mass per side, driven by the pressure in the gap between them.
FalseFolds :: struct {
	x, v:   [2]f64,
	m, k, r, c: f64,
	length, thick, rest: f64,
	active: bool,
}

false_params :: proc(ff: ^FalseFolds, b: ^Body, g: ^Gesture, f0: f64) {
	ff.active = g.false_folds > 0.05
	size := b.false_fold_size
	ff.length = 1.1 * b.fold_length * CM
	ff.thick = 0.35 * CM * size
	depth := 0.3 * CM * size
	ff.m = TISSUE * ff.length * ff.thick * depth
	// Their own rate, as a share of the true folds' pitch: slack (0) is about a third of it, so they fall into
	// buzzing at half the pitch; tauter, they pull towards the pitch itself. Singers retune them with the note.
	f := max(f0, 60) * (0.35 + 0.6 * clamp(g.false_tension, 0, 1))
	ff.k = ff.m * sq(2 * math.PI * f)
	ff.r = 2 * 0.1 * math.sqrt(ff.m * ff.k)
	ff.c = CONTACT * ff.k
	// Half-gap at rest: 2.2 mm apart when relaxed, touching at 0.9, pressed beyond.
	ff.rest = 2 * ff.length * (0.9 - clamp(g.false_folds, 0, 1)) * 2.2e-3
}

// false_step: P_below and P_above are the pressures either side, U the flow between them. Returns the open area.
false_step :: proc(ff: ^FalseFolds, h, P_below, P_above, U: f64) -> f64 {
	if !ff.active {
		ff.x, ff.v = {}, {}
		return -1
	}
	L := ff.length
	A := ff.rest + L * (ff.x[0] + ff.x[1])
	p := A > 0 ? max(P_below - 0.5 * RHO * sq(U / A), P_above - 200) : P_below
	F := p * L * ff.thick
	for side in 0 ..< 2 {
		f := F - ff.k * ff.x[side] - ff.r * ff.v[side]
		if A < 0 do f -= ff.c * A / (2 * L) + 2 * math.sqrt(ff.m * ff.k) * ff.v[side]
		ff.v[side] += f / ff.m * h
	}
	for side in 0 ..< 2 do ff.x[side] += ff.v[side] * h
	return max(A, 0)
}

// Aryepiglottic folds: the soft rim at the top of the larynx tube, drawn in by the sphincter that also makes
// twang. Close enough, they flap in the airflow at a low, irregular rate: the growl of death-metal and many
// metalcore screams (Sakakibara et al. 2004). Heavier and floppier than the false folds; same model.
ae_params :: proc(ff: ^FalseFolds, b: ^Body, g: ^Gesture, f0: f64) {
	ff.active = g.growl > 0.05
	size := b.ae_fold_size
	ff.length = 1.2 * CM * size
	ff.thick = 0.5 * CM * size
	depth := 0.4 * CM * size
	ff.m = TISSUE * ff.length * ff.thick * depth
	f := max(f0, 60) * (0.22 + 0.5 * clamp(g.growl_tension, 0, 1))
	ff.k = ff.m * sq(2 * math.PI * f)
	ff.r = 2 * 0.15 * math.sqrt(ff.m * ff.k)
	ff.c = CONTACT * ff.k
	ff.rest = 2 * ff.length * (0.9 - clamp(g.growl, 0, 1)) * 3e-3
}
