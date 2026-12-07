package voice

import "core:math"

// Gesture: everything that moves while singing. Mostly 0..1, or -1..1 where there are two directions.
Gesture :: struct {
	// Tongue
	tongue_pos:      f64, // -1 low in the throat (ah) .. 0 soft palate (oo) .. 1 hard palate (ee)
	tongue_height:   f64, // 0 lying low .. 1 touching
	tongue_root:     f64, // -1 pulled back into the throat .. 1 pushed forward (wider throat)
	tongue_tip:      f64, // 0 down .. 1 sealed against the roof (t, d, n); ~0.9 a hissing gap (s)
	tip_place:       f64, // where the tip goes: -1 the teeth (th) .. 0 the ridge behind them (t, s) .. 1 further back (sh)
	tongue_back:     f64, // the back of the tongue against the soft palate: 1 sealed (k, g, ng)
	rhotic:          f64, // the bunched American r: tongue drawn up behind the ridge and back into the throat
	// Jaw and lips
	jaw:             f64, // 0 closed .. 1 wide open (a vowel) .. 1.6 dropped as far as a scream
	lip_open:        f64, // 0 closed .. 1 wide
	lip_round:       f64, // pushed forward and narrowed
	lip_spread:      f64, // smile: pulled back and wide
	lips_closed:     f64, // 1 sealed (p, b, m); ~0.9 the lip-to-teeth gap of f and v
	cheeks:          f64, // raised cheeks: firmer walls at the front of the mouth
	// Throat
	larynx:          f64, // -1 low .. 1 high, about ±1.5 cm; up to 1.67 (2.5 cm up) for belting and screaming
	twang:           f64, // narrowing of the tube just above the folds
	pharynx_squeeze: f64, // the throat walls drawn in
	velum:           f64, // 0 shut .. 1 open to the nose
	// Folds and breath
	ct:              f64, // stretches the folds: pitch, and thinner folds. Below 0: let go slack (fry)
	ta:              f64, // shortens and thickens them: chest weight
	adduction:       f64, // 0 apart .. 0.5 just touching .. 1 pressed
	breath_gap:      f64, // leak at the back of the glottis, cm²
	devoice:         f64, // folds pulled apart to stop voicing: 1 for p, t, k, s, f, h
	asymmetry:       f64, // left and right folds tuned differently: roughness, subharmonics
	jitter:          f64, // cycle-to-cycle irregularity of the folds' tension and the breath behind them, with more
	                      // breath noise: fills the gaps between harmonics with grit (a gravelly, fry-edged tone)
	false_folds:     f64, // the false folds drawn in: 0 well apart .. ~0.8 close enough to buzz .. 1 shut
	false_tension:   f64, // how taut they are: sets their own vibration rate, so how they lock to the true folds
	growl:           f64, // the aryepiglottic folds drawn in: past ~0.8 they flap, a low growl
	growl_tension:   f64, // their rate, as a share of the pitch
	lung_pressure:   f64, // kPa above the air outside. ~0.5 soft, 1 normal, 2-4 belting
}

NEUTRAL :: Gesture {
	tongue_height = 0.25,
	jaw = 0.3, lip_open = 0.4,
	adduction = 0.55, ta = 0.5,
	lung_pressure = 1,
}

N_TRACT :: 40 // sections, glottis to lips

// Where the bunched r narrows: shares of the mouth (from the uvula) and of the throat (from the epilarynx).
RH_PALATE := 0.4
RH_THROAT := 0.3
RH_SQUEEZE := [2]f64{0.96, 0.75} // gives ~500/1250/1690 Hz, the American er (Peterson & Barney 490/1350/1690)

Shape :: struct {
	length:   f64, // cm, glottis to lips
	area:     [N_TRACT]f64, // cm², section 0 is just above the folds
	velum_at: int, // section where the nose branches off
	epi_at:   int, // section where the piriform sinuses open
	port:     f64, // cm², into the nose
	cheeks:   f64,
	s_e, s_v, s_t: f64, // cm from the glottis: top of the epilarynx, uvula, teeth
	s_c, s_tip:    f64, // cm from the glottis: the middle of the tongue body, and the tongue tip's place
}

// shape: the tube from the folds to the lips, as areas along its length.
//
// The tract is described by a coordinate s, in cm from the glottis, along the curved midline. Each region is a
// channel whose area is width × gap: the gap is the distance from the tongue (or other moving surface) to the
// fixed wall opposite, and the width comes from the body. The tongue body is one bump that can be placed
// anywhere along the wall from low in the throat to the hard palate; a tongue pushed forward and up leaves the
// throat wider, one pulled back fills it.
LARYNX_MAX :: 1.67 // the larynx dial past 1 (1.5 cm up) rises to 2.5 cm, as in belting and screaming
JAW_MAX :: 1.6 // jaw and lips past 1 open as wide as a scream; spoken and sung vowels stay at or below 1
LIPS_MAX :: 1.5

shape :: proc(b: ^Body, g: ^Gesture) -> (sh: Shape) {
	lar := clamp(g.larynx, -1, LARYNX_MAX)
	ph := b.pharynx_length - 1.5 * lar - 0.3 * g.twang
	lips := b.lip_thickness * (1 + 0.8 * g.lip_round - 0.35 * g.lip_spread)
	s_e := b.epilarynx_length
	s_v := s_e + ph
	s_t := s_v + b.oral_length // teeth
	sh.length = s_t + lips
	sh.s_e, sh.s_v, sh.s_t = s_e, s_v, s_t
	sh.velum_at = clamp(int(s_v / sh.length * N_TRACT), 2, N_TRACT - 4)
	sh.epi_at = clamp(int(s_e / sh.length * N_TRACT), 1, N_TRACT - 4)
	sh.port = clamp(g.velum, 0, 1) * 1.2 * (1 - 0.6 * b.adenoids)
	sh.cheeks = g.cheeks

	// Where the tongue body is closest to the wall, along s.
	pos := clamp(g.tongue_pos, -1, 1)
	anchors := [4]f64{s_e + 0.45 * ph, s_v - 0.6, s_v + 0.25 * b.oral_length, s_v + 0.66 * b.oral_length}
	c: f64
	switch {
	case pos < 0:
		c = math.lerp(anchors[1], anchors[0], -pos)
	case pos < 0.5:
		c = math.lerp(anchors[1], anchors[2], pos / 0.5)
	case:
		c = math.lerp(anchors[2], anchors[3], (pos - 0.5) / 0.5)
	}
	sh.s_c = c
	sh.s_tip = s_t - 0.6 - 0.9 * clamp(g.tip_place, 0, 1) + 0.45 * clamp(-g.tip_place, 0, 1)
	jaw := clamp(g.jaw, 0, JAW_MAX) // past 1: a screaming jaw, dropped further than any spoken vowel
	height := clamp(g.tongue_height, 0, 1) * (1 - 0.35 * jaw) // the tongue rides on the jaw
	forward := clamp(pos, 0, 1) * height // tongue pushed up and forward
	// How long the narrow part is: a tongue pushed up and forward lies along most of the palate.
	width_c := (2.0 + 1.3 * forward) * b.oral_length / 7
	back := clamp(-pos, 0, 1)
	crowd := b.tongue_size

	for i in 0 ..< N_TRACT {
		s := (f64(i) + 0.5) * sh.length / N_TRACT
		a: f64
		switch {
		case s < s_e: // epilarynx
			a = b.epilarynx_area * (1 - 0.8 * clamp(g.twang, 0, 1))
			a *= 1 - 0.3 * g.ta * clamp(g.adduction - 0.5, 0, 0.5) // pressed phonation narrows it a little too
		case s < s_t: // throat and mouth
			in_mouth := smooth(s_v - 1.0, s_v + 1.0, s)
			// The fixed wall opposite the tongue: back of the throat, then the soft and hard palate.
			wall := math.lerp(b.pharynx_depth, b.palate_height + 0.6, in_mouth)
			width := math.lerp(b.pharynx_width * (1 - 0.45 * clamp(g.pharynx_squeeze, 0, 1)), b.palate_width, in_mouth)
			// Tonsils sit at the side walls where the throat turns into the mouth.
			width *= 1 - 0.45 * b.tonsils * math.exp(-sq((s - (s_v - 0.3)) / 1.2))
			// The jaw opens the mouth more towards the front.
			wall += in_mouth * jaw * 1.4 * clamp((s - s_v) / b.oral_length, 0, 1)
			// Resting tongue, made thicker if the tongue is big for the mouth.
			gap := wall * (1.05 - 0.15 * crowd)
			// Tongue root and the mass that moves with the tongue body.
			throat := (1 - in_mouth) * smooth(s_e - 0.5, s_e + 1, s)
			gap *= 1 + throat * (0.35 * clamp(g.tongue_root, -1, 1) + 0.7 * forward - 0.25 * back * (1 - height))
			gap *= 1 + in_mouth * 0.6 * back * smooth(c, c + 2, s)
			// The tongue body itself: flat-topped, since the tongue lies along the palate or throat wall over a
			// few cm rather than touching at a point.
			bump := height * math.exp(-sq(sq((s - c) / width_c)))
			gap *= 1 - 0.97 * bump
			// Tongue tip: at the teeth, the ridge behind them, or further back. At 1 the middle ~6 mm is fully
			// sealed, which always covers a whole section, so a stop can't leak.
			tip_at := s_t - 0.6 - 0.9 * clamp(g.tip_place, 0, 1) + 0.45 * clamp(-g.tip_place, 0, 1)
			gap *= 1 - clamp(g.tongue_tip, 0, 1) * min(1, 1.1 * math.exp(-sq(sq((s - tip_at) / 0.55))))
			// Bunched r: a narrowing under the hard palate and another low in the throat, at once. With rounded
			// lips that puts a squeeze at all three of F3's pressure nodes, which pulls F3 down to ~1700 Hz.
			rh := clamp(g.rhotic, 0, 1)
			if rh > 0 {
				gap *= 1 - RH_SQUEEZE[0] * rh * math.exp(-sq((s - (s_v + RH_PALATE * b.oral_length)) / 1.1))
				gap *= 1 - RH_SQUEEZE[1] * rh * math.exp(-sq((s - (s_e + RH_THROAT * ph)) / 1.3))
			}
			// The back of the tongue against the soft palate (k, g, ng).
			gap *= 1 - clamp(g.tongue_back, 0, 1) * min(1, 1.1 * math.exp(-sq(sq((s - anchors[2]) / 0.9))))
			// Raised cheeks narrow the sides of the mouth a little.
			width *= 1 - 0.12 * clamp(g.cheeks, 0, 1) * in_mouth
			a = 0.85 * width * gap
		case: // lips
			open := clamp(g.lip_open, 0, LIPS_MAX) * 1.4 + 0.3 * jaw
			wide := b.mouth_width * (1 - 0.55 * clamp(g.lip_round, 0, 1) + 0.25 * clamp(g.lip_spread, 0, 1))
			a = 0.7 * wide * open * (1 - clamp(g.lips_closed, 0, 1))
		}
		sh.area[i] = max(a, 0)
	}
	// Smooth the joins between regions, as tissue would.
	tmp := sh.area
	for i in 1 ..< N_TRACT - 1 do sh.area[i] = min(tmp[i], 0.25 * tmp[i - 1] + 0.5 * tmp[i] + 0.25 * tmp[i + 1])
	return
}

sq :: proc(x: f64) -> f64 {return x * x}

smooth :: proc(a, b, x: f64) -> f64 {
	t := clamp((x - a) / (b - a), 0, 1)
	return t * t * (3 - 2 * t)
}

// Register presets: only the fold and breath dials. Combine with a vowel with `with_folds`.
Register :: enum {Chest, Mix, Head, Falsetto, Belt, Breathy, Pressed, Fry, Speech}

// Breath pressures are what singers use at moderate loudness in the middle of the range; higher notes need more.
REGISTERS := [Register]Gesture {
	.Chest    = {ta = 0.85, adduction = 0.62, lung_pressure = 1.8},
	.Mix      = {ta = 0.5, adduction = 0.58, lung_pressure = 1.5},
	.Head     = {ta = 0.2, adduction = 0.55, lung_pressure = 1.3},
	.Falsetto = {ta = 0.0, adduction = 0.4, breath_gap = 0.03, lung_pressure = 1.0},
	.Belt     = {ta = 0.9, adduction = 0.75, lung_pressure = 3.0, larynx = 0.5, twang = 0.4},
	.Breathy  = {ta = 0.4, adduction = 0.3, breath_gap = 0.06, lung_pressure = 1.0},
	.Pressed  = {ta = 0.7, adduction = 0.85, lung_pressure = 2.5},
	// Slack folds, very little breath: uneven pulses around 50 Hz. Only just above 0.3 kPa it turns into ordinary
	// voice, as real fry does. Sing it with the pitch left free (pitch 0).
	// Conversation: heavier folds than singing, much less breath.
	.Speech   = {ta = 0.75, adduction = 0.6, lung_pressure = 0.8},
	.Fry      = {ct = -0.5, ta = 0.3, adduction = 0.7, lung_pressure = 0.3, asymmetry = 0.3},
}

with_folds :: proc(vowel: Gesture, r: Register) -> Gesture {
	g := vowel
	f := REGISTERS[r]
	g.ta, g.adduction, g.breath_gap, g.lung_pressure = f.ta, f.adduction, f.breath_gap, f.lung_pressure
	g.ct, g.asymmetry = f.ct, max(g.asymmetry, f.asymmetry)
	g.larynx += f.larynx
	g.twang = max(g.twang, f.twang)
	return g
}

// Vowels, fitted to Peterson & Barney's averages for men on the lyric tenor with the larynx at rest (see
// print_vowel_presets in the tests). They're positions relative to the body, so the same vowel on a bass or a
// soprano comes out with that body's formants.
Vowel :: enum {EE, IH, EH, AE, AH, AW, UH_HOOD, OO, UH, SCHWA}

VOWEL_NAMES := [Vowel]string {
	.EE = "ee (heed)", .IH = "ih (hid)", .EH = "eh (head)", .AE = "a (had)", .AH = "ah (father)",
	.AW = "aw (hawed)", .UH_HOOD = "oo (hood)", .OO = "oo (who'd)", .UH = "uh (hud)", .SCHWA = "schwa (about)",
}

VOWEL_SHORT := [Vowel]string{.EE = "ee", .IH = "ih", .EH = "eh", .AE = "a", .AH = "ah", .AW = "aw", .UH_HOOD = "ʊ", .OO = "oo", .UH = "uh", .SCHWA = "ə"}

VOWELS := [Vowel]Gesture {
	.EE      = {tongue_pos = 0.75, tongue_height = 1.00, tongue_root = 0.19, jaw = 0.01, lip_open = 0.97, lip_round = 0.08},
	.IH      = {tongue_pos = 0.79, tongue_height = 0.97, tongue_root = 0.00, jaw = 0.29, lip_open = 0.51, lip_round = 0.01},
	.EH      = {tongue_pos = 0.76, tongue_height = 0.86, tongue_root = -0.08, jaw = 0.75, lip_open = 0.98, lip_round = 0.01},
	.AE      = {tongue_pos = 0.67, tongue_height = 0.73, tongue_root = -0.81, jaw = 1.00, lip_open = 1.00, lip_round = 0.00},
	.AH      = {tongue_pos = -1.00, tongue_height = 0.99, tongue_root = -0.32, jaw = 0.79, lip_open = 1.00, lip_round = 0.03},
	.AW      = {tongue_pos = -1.00, tongue_height = 0.96, tongue_root = -0.06, jaw = 0.05, lip_open = 0.63, lip_round = 0.42},
	.UH_HOOD = {tongue_pos = -1.00, tongue_height = 0.80, tongue_root = 0.04, jaw = 0.56, lip_open = 0.12, lip_round = 0.67},
	.OO      = {tongue_pos = 0.55, tongue_height = 0.95, tongue_root = 0.16, jaw = 0.02, lip_open = 0.10, lip_round = 0.97},
	.UH      = {tongue_pos = -1.00, tongue_height = 0.34, tongue_root = 0.05, jaw = 0.82, lip_open = 1.00, lip_round = 0.59},
	// Unstressed and relaxed: everything near rest (about 500, 1500, 2500 Hz, the uniform tube).
	.SCHWA   = {tongue_pos = 0.2, tongue_height = 0.3, jaw = 0.3, lip_open = 0.45},
}

// sung: a vowel in a register.
sung :: proc(v: Vowel, r: Register) -> Gesture {return with_folds(VOWELS[v], r)}
