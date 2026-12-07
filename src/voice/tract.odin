package voice

import "core:math"

// The airway as a network of short tube sections, simulated in the time domain (after Maeda 1982 and
// Birkholz 2007). Each section holds air that compresses (a capacitance) and walls that give (a mass-spring-damper
// to ground); between sections, air has mass (an inductance) and friction. Unlike a waveguide, section lengths
// can change smoothly, so the tube can lengthen as the larynx drops.
//
// The network is two trees joined at the glottis. Above: the tract to the lips, with the piriform sinuses near
// the bottom, and the nose (with a sinus) off the soft palate. Below: the windpipe and bronchi to the lungs.
// Every step is solved exactly with the trapezoid rule: each tree is folded onto its root, the nonlinear glottis
// between the two roots is solved on its own, and the answer is pushed back out.

RHO :: 1.14 // kg/m³, warm humid air
C_SOUND :: 350.0 // m/s
MU :: 1.86e-5 // Pa·s
NU :: MU / RHO
CM :: 0.01
CM2 :: 1e-4
CM3 :: 1e-6

N_PIR :: 4
N_NASAL :: 14
N_SUB :: 16
PIR0 :: N_TRACT
NASAL0 :: PIR0 + N_PIR
SINUS :: NASAL0 + N_NASAL
SUB0 :: SINUS + 1
N_NODES :: SUB0 + N_SUB
LIPS :: N_TRACT - 1
SWITCH_DAMP :: #config(SWITCH_DAMP, true)
THETA :: 0.52 // see net_step
GLOTTAL_NOISE :: f64(#config(GLOTTAL_NOISE, 0.1)) // aspiration at the glottis, relative to frication
NOISE_CAP :: f64(#config(NOISE_CAP, 300))
FALSE_AT :: 2 // the false folds sit between tract sections 1 and 2, ~0.7 cm above the glottis
NOSE :: NASAL0 + N_NASAL - 1

Net :: struct {
	h:          f64, // time step, s
	parent:     [N_NODES]int, // -1 for the two roots; parents come before children
	// Per node
	area:       [N_NODES]f64, // m²
	length:     [N_NODES]f64, // m
	C:          [N_NODES]f64,
	P:          [N_NODES]f64,
	I:          [N_NODES]f64, // net inflow at the last step
	wall_M, wall_R, wall_K, wall_U, wall_q: [N_NODES]f64,
	rad_R, rad_L, rad_UL: [N_NODES]f64, // radiation load, lips and nostrils only
	// Per branch: the branch from parent[i] to i is stored at i
	L, R, U, br_area: [N_NODES]f64,
	noise:      [N_NODES]f64, // series pressure source this step
	nz:         [N_NODES][2]f64, // noise filter states
	jet:        [N_TRACT]f64, // smoothed |flow| through each narrow place
	teeth_at:   int, // first section at or past the teeth
	// Scratch
	G, J, a, b, Pold, wall_a, wall_b: [N_NODES]f64,
	// Glottis and lungs
	U_g:        f64,
	lung_U:     f64,
	rng:        u64,
	out_prev:   f64,
	inject:     f64, // flow pushed in just above the glottis this step (tests)
	was_closed: [N_NODES]bool, // per branch, last step
	joined:     bool, // side branches attached
	// False folds: when active (area >= 0) they set the branch at FALSE_AT each step, like a second glottis.
	false_area:  f64,
	false_thick: f64,
	// Aryepiglottic folds (growl): the same, at the top of the epilarynx.
	ae_at:       int,
	ae_area:     f64,
	ae_thick:    f64,
	// Aspiration gain at the glottis: GLOTTAL_NOISE while voicing, more as the glottis is spread (h, whisper).
	aspirate:    f64,
}

net_init :: proc(n: ^Net, rate: f64) {
	n^ = {}
	n.h = 1 / rate
	n.rng = 0x9E3779B97F4A7C15
	for i in 0 ..< N_NODES do n.parent[i] = i - 1
	n.parent[0] = -1
	n.parent[SUB0] = -1
	n.parent[SINUS] = NASAL0 + 5
	n.false_area = -1
	n.ae_area = -1
	n.aspirate = GLOTTAL_NOISE
}

// net_params sets the tube from a body and shape. Called every few samples as the gesture moves.
net_params :: proc(n: ^Net, b: ^Body, sh: ^Shape) {
	// Where the nose and the piriform sinuses join is anatomy: fixed the first time, never moved while the
	// simulation runs (moving a branch would book its flow against the wrong section and blow up).
	if !n.joined {
		n.joined = true
		n.parent[PIR0] = sh.epi_at
		n.parent[NASAL0] = sh.velum_at
		n.ae_at = max(sh.epi_at, FALSE_AT + 2)
	}
	soft := b.wall_softness
	n.teeth_at = int(sh.s_t / sh.length * N_TRACT)
	seg := sh.length * CM / N_TRACT
	for i in 0 ..< N_TRACT {
		n.area[i] = sh.area[i] * CM2
		n.length[i] = seg
	}
	for i in 0 ..< N_PIR {
		n.area[PIR0 + i] = b.piriform_area * CM2
		n.length[PIR0 + i] = b.piriform_length * CM / N_PIR
	}
	NASAL_SHAPE :: [N_NASAL]f64{0.7, 0.9, 1.1, 1.3, 1.5, 1.6, 1.6, 1.5, 1.35, 1.2, 1.0, 0.85, 0.7, 0.6}
	nasal := NASAL_SHAPE
	for i in 0 ..< N_NASAL {
		a := nasal[i] * b.nasal_area
		if i < 4 do a *= 1 - 0.6 * b.adenoids
		n.area[NASAL0 + i] = a * CM2
		n.length[NASAL0 + i] = b.nasal_length * CM / N_NASAL
	}
	// The sinus is a closed volume behind a small opening: one capacitance.
	n.area[SINUS] = 1 * CM2
	n.length[SINUS] = b.sinus_volume * CM3 / n.area[SINUS]
	// Windpipe, then bronchi whose total cross-section grows quickly. The last sections are very lossy, which
	// stands in for the branching airways absorbing the sound.
	for i in 0 ..< N_SUB {
		t := f64(i)
		a, l: f64
		if i < 10 {
			a = b.trachea_area * (i == 0 ? 0.8 : 1) // conus just below the folds
			l = 1.4 * b.trachea_length / 10 // windpipe and main bronchi
		} else {
			a = b.trachea_area * math.pow(1.8, t - 9)
			l = 1.3 * b.trachea_length / 12
		}
		n.area[SUB0 + i] = a * CM2
		n.length[SUB0 + i] = l * CM
	}

	for i in 0 ..< N_NODES {
		a := max(n.area[i], 1e-3 * CM2)
		l := n.length[i]
		n.C[i] = a * l / (RHO * C_SOUND * C_SOUND)
		// Walls. Per unit area: mass, resistance, stiffness (Ishizaka et al. 1975). The nose and bronchi have far
		// more surface than a round tube; the cheeks firm up the front of the mouth.
		perim := 2 * math.sqrt(math.PI * a)
		k_wall, m_wall, r_wall := 4e5 / soft, 15 * soft, 1.2e4 * soft
		switch {
		case i >= NASAL0 && i < SINUS:
			perim *= 3
		case i >= SUB0 + 10:
			perim *= 2 + f64(i - SUB0 - 10)
			r_wall *= 3
		case i > N_TRACT / 2 && i < N_TRACT:
			k_wall *= 1 + 2 * sh.cheeks
		case i == SINUS:
			perim = 0
		}
		S := perim * l
		if S > 0 {
			n.wall_M[i], n.wall_R[i], n.wall_K[i] = m_wall / S, r_wall / S, k_wall / S
		} else {
			n.wall_M[i] = 0
		}
		n.rad_R[i], n.rad_L[i] = 0, 0
	}
	for r in ([]int{LIPS, NOSE}) {
		a := max(n.area[r], 1e-3 * CM2)
		n.rad_R[r] = 128 * RHO * C_SOUND / (9 * math.PI * math.PI * a)
		n.rad_L[r] = 8 * RHO / (3 * math.PI * math.sqrt(math.PI * a))
	}
	// Branches: air mass and friction between the middles of two sections.
	for i in 0 ..< N_NODES {
		p := n.parent[i]
		if p < 0 do continue
		ap, ai := n.area[p], n.area[i]
		lp, li := n.length[p], n.length[i]
		switch i {
		case NASAL0: // velopharyngeal port
			ap, lp = sh.port * CM2, 1 * CM
		case PIR0:
			lp = 0
		case SINUS: // ostium
			ap, lp, ai, li = 0.15 * CM2, 0.6 * CM, 0.15 * CM2, 0
		}
		amin := min(ap, ai)
		n.br_area[i] = amin
		if amin < 1e-3 * CM2 {
			n.L[i] = 0 // closed
			continue
		}
		n.L[i] = RHO * (lp / (2 * ap) + li / (2 * ai))
		n.R[i] = 8 * math.PI * MU * (lp / (2 * ap * ap) + li / (2 * ai * ai))
		if i == SINUS do n.R[i] *= 20
		if i >= SUB0 + 10 do n.R[i] *= 4
	}
}

// The lungs push air through a resistance into the bottom of the bronchi.
LUNG_R :: 3e5 // Pa·s/m³ (Ishizaka & Flanagan's order)
LUNG_L :: 1.0e2

Glottis :: struct {
	area:      f64, // m², narrowest point including the posterior gap
	thickness: f64, // m, for the air mass in the glottis
	length:    f64, // m
}

// net_step advances one sample. lung is the lung pressure (Pa). Returns the radiated sound: the rate of change of
// the flow leaving the lips and nostrils, which is what a microphone in front of the face picks up.
net_step :: proc(n: ^Net, gl: Glottis, lung: f64) -> f64 {
	h := n.h
	// Noise at narrow places: turbulence when the Reynolds number is high (after Flanagan; Birkholz). It acts in
	// the section just downstream, where the jet hits.
	for &x in n.noise do x = 0
	if n.false_area >= 0 do n.br_area[FALSE_AT] = n.false_area
	if n.ae_area >= 0 do n.br_area[n.ae_at] = n.ae_area
	// The noise follows the jet's flow smoothed over ~1 ms, never the flow it has just disturbed: driven by the
	// instantaneous flow, noise ∝ U² feeds itself and runs away.
	k := 1 - math.exp(-h / 0.001)
	n.jet[0] += (abs(n.U_g) - n.jet[0]) * k
	n.noise[1] += n.aspirate * shaped(n, 1, turbulence(n, n.jet[0], gl.area))
	for i in 1 ..< N_TRACT - 1 {
		n.jet[i] += (abs(n.U[i]) - n.jet[i]) * k
		if n.L[i] > 0 && n.br_area[i] < 0.5 * CM2 {
			// A jet aimed at the teeth (s, sh, f, th) hits an obstacle: louder, and brighter.
			teeth := i >= n.teeth_at - 4
			n.noise[i + 1] += (teeth ? 2.5 : 1) * shaped(n, i + 1, turbulence(n, n.jet[i], n.br_area[i]), teeth)
		}
	}

	// Companion models: each element becomes a conductance and a current. The θ-method with θ a little over ½
	// (½ is the trapezoid rule): the trapezoid never damps ringing at the highest frequencies the steps can hold,
	// and as the tube changes shape, that ringing gets pumped until it blows up. θ = 0.52 kills it within ~30
	// samples and adds only ~10 Hz of bandwidth at 3 kHz.
	TH :: THETA
	for i in 0 ..< N_NODES {
		n.Pold[i] = n.P[i]
		g := n.C[i] / (TH * h)
		j := g * n.P[i] + (1 - TH) / TH * n.I[i]
		if n.wall_M[i] > 0 {
			M, R, K := n.wall_M[i], n.wall_R[i], n.wall_K[i]
			D := M / h + R * TH + K * TH * TH * h
			n.wall_a[i] = TH / D
			n.wall_b[i] = ((1 - TH) * n.P[i] + n.wall_U[i] * (M / h - R * (1 - TH) - K * TH * (1 - TH) * h) - K * n.wall_q[i]) / D
			g += n.wall_a[i]
			j -= n.wall_b[i]
		}
		if n.rad_R[i] > 0 {
			gl := TH * h / n.rad_L[i]
			g += 1 / n.rad_R[i] + gl
			j -= n.rad_UL[i] + (1 - TH) * h / n.rad_L[i] * n.P[i]
		}
		n.G[i], n.J[i] = g, j
		p := n.parent[i]
		if i == 0 do n.J[0] += n.inject
		n.a[i], n.b[i] = 0, 0
		closed := n.L[i] == 0 || (i == FALSE_AT && n.false_area >= 0 && n.false_area < 1e-9) || (i == n.ae_at && n.ae_area >= 0 && n.ae_area < 1e-9)
		if SWITCH_DAMP && p >= 0 && closed != n.was_closed[i] {
			// The tube just sealed or opened here: take this step as backward Euler at both ends (drop the last
			// step's inflow), which damps the jolt.
			n.was_closed[i] = closed
			n.J[i] -= (1 - TH) / TH * n.I[i]
			n.J[p] -= (1 - TH) / TH * n.I[p]
			n.I[p] = 0
			if closed do n.U[i] = 0
		}
		if p < 0 || n.L[i] == 0 do continue
		// Friction rises with flow at narrow places (jet losses).
		R := n.R[i]
		L := n.L[i]
		if i == FALSE_AT && n.false_area >= 0 {
			A := n.false_area
			if A < 1e-9 do continue // shut
			L += RHO * n.false_thick / A
			R += 12 * MU * n.false_thick * 0.016 * 0.016 / (A * A * A)
		}
		if i == n.ae_at && n.ae_area >= 0 {
			A := n.ae_area
			if A < 1e-9 do continue // shut
			L += RHO * n.ae_thick / A
			R += 12 * MU * n.ae_thick * 0.012 * 0.012 / (A * A * A)
		}
		if n.br_area[i] < 1 * CM2 do R += 0.5 * RHO * abs(n.U[i]) / (n.br_area[i] * n.br_area[i])
		den := L / h + R * TH
		n.a[i] = TH / den
		n.b[i] = ((1 - TH) * (n.P[p] - n.P[i]) + n.noise[i] + n.U[i] * (L / h - R * (1 - TH))) / den
	}
	// Lungs into the bottom of the bronchi.
	last := N_NODES - 1
	lden := LUNG_L / h + LUNG_R * TH
	la := TH / lden
	lb := ((1 - TH) * (lung - n.P[last]) + n.lung_U * (LUNG_L / h - LUNG_R * (1 - TH))) / lden
	n.G[last] += la
	n.J[last] += la * lung + lb
	// Fold every node onto its parent, leaves first.
	for i := N_NODES - 1; i >= 0; i -= 1 {
		p := n.parent[i]
		a, G := n.a[i], n.G[i]
		if p < 0 || a == 0 do continue
		n.G[p] += a * G / (G + a)
		n.J[p] -= (n.b[i] * G - a * n.J[i]) / (G + a)
	}
	// The glottis between the two roots: Bernoulli loss, viscous loss and the mass of the air in it, solved
	// exactly. With P_sub = (J_s - U)/G_s and P_sup = (J_t + U)/G_t, the loss equation is a quadratic in U.
	U: f64
	if gl.area > 1e-10 {
		Gs, Gt := n.G[SUB0], n.G[0]
		E := n.J[SUB0] / Gs - n.J[0] / Gt
		Lg := RHO * gl.thickness / gl.area
		Rv := 12 * MU * gl.thickness * gl.length * gl.length / (gl.area * gl.area * gl.area)
		qa := 1.2 * RHO / (2 * gl.area * gl.area)
		qb := Lg / h + Rv + 1 / Gs + 1 / Gt
		rhs := E + Lg * n.U_g / h
		U = 2 * rhs / (qb + math.sqrt(qb * qb + 4 * qa * abs(rhs)))
	}
	n.U_g = U
	n.P[SUB0] = (n.J[SUB0] - U) / n.G[SUB0]
	n.P[0] = (n.J[0] + U) / n.G[0]
	for i in 1 ..< N_NODES {
		p := n.parent[i]
		if p < 0 do continue
		a := n.a[i]
		n.P[i] = (n.J[i] + n.b[i] + a * n.P[p]) / (n.G[i] + a)
		n.U[i] = a * (n.P[p] - n.P[i]) + n.b[i]
	}
	// New flows, and each node's net inflow for the next step.
	n.lung_U = la * (lung - n.P[last]) + lb
	for i in 0 ..< N_NODES do n.I[i] = 0
	for i in 0 ..< N_NODES {
		p := n.parent[i]
		if p < 0 do continue
		n.I[i] += n.U[i]
		n.I[p] -= n.U[i]
	}
	n.I[SUB0] -= U
	n.I[0] += U
	n.I[last] += n.lung_U
	out: f64
	for i in 0 ..< N_NODES {
		if n.wall_M[i] > 0 {
			Uw := n.wall_a[i] * n.P[i] + n.wall_b[i]
			n.wall_q[i] += h * (THETA * Uw + (1 - THETA) * n.wall_U[i])
			n.wall_U[i] = Uw
			n.I[i] -= Uw
		}
		if n.rad_R[i] > 0 {
			n.rad_UL[i] += h / n.rad_L[i] * (THETA * n.P[i] + (1 - THETA) * n.Pold[i])
			Ur := n.P[i] / n.rad_R[i] + n.rad_UL[i]
			n.I[i] -= Ur
			out += Ur
		}
	}
	d := (out - n.out_prev) / h
	n.out_prev = out
	return d
}

// turbulence: a random pressure for a jet of flow U through area A (Pa), zero below the critical Reynolds number.
turbulence :: proc(n: ^Net, U, A: f64) -> f64 {
	if A <= 0 do return 0
	re := abs(U) * 1.128 / (math.sqrt(A) * NU)
	RC :: 1700
	NOISE :: 4e-7
	if re <= RC do return 0
	// Capped well below what drives the jet: turbulence can't put back more than the flow brings.
	return min(NOISE * (re * re - RC * RC), NOISE_CAP) * gauss(&n.rng)
}

// shaped: turbulence noise is strongest in the low kHz and falls off above (Stevens 1998, ch. 2). A band-pass
// biquad per place, centred near 2.5 kHz; 5.5 kHz where the jet hits the teeth.
shaped :: proc(n: ^Net, at: int, x: f64, teeth := false) -> f64 {
	@(static) bands: [2][5]f64
	if bands[0][0] == 0 {
		for centre, k in ([2]f64{2500, 5500}) {
			w := 2 * math.PI * centre * n.h
			alpha := math.sin(w) / (2 * 0.6)
			a0 := 1 + alpha
			bands[k] = {alpha / a0, 0, -alpha / a0, -2 * math.cos(w) / a0, (1 - alpha) / a0}
		}
	}
	co := bands[teeth ? 1 : 0]
	z := &n.nz[at]
	y := co[0] * x + z[0]
	z[0] = co[1] * x - co[3] * y + z[1]
	z[1] = co[2] * x - co[4] * y
	return y
}

gauss :: proc(s: ^u64) -> f64 {
	sum: f64
	for _ in 0 ..< 4 {
		s^ ~= s^ << 13
		s^ ~= s^ >> 7
		s^ ~= s^ << 17
		sum += f64(s^ >> 11) / f64(u64(1) << 53)
	}
	return (sum - 2) * 1.732
}
