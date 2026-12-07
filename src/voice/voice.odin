package voice

import "core:math"
import "core:simd/x86"

// A voice: a body, the gesture it is moving towards, and the simulation. Renders at 48 kHz; inside, everything
// runs at twice that, which keeps formants accurate to well under 1% up to 5 kHz.

RATE :: 48000
OVER :: 2
INNER :: RATE * OVER
CONTROL :: 24
FAST_MS :: f64(#config(FAST_MS, 6)) // time constant of the fast movers, ms // inner samples between updates of the tube and folds
TAPS :: 31

Voice :: struct {
	body:     Body,
	target:   Gesture, // where the dials are
	now:      Gesture, // where the voice is: follows the target over ~15 ms, as muscles do
	pitch:    f64, // Hz; 0 leaves ct to the gesture
	net:      Net,
	folds:    Folds,
	false_folds: FalseFolds,
	ae_folds:    FalseFolds,
	shape:    Shape,
	fir:      [TAPS]f64,
	hist:     [TAPS]f64,
	pos:      int,
	tick:     int,
	air_used: f64, // litres
	glottis:  [4096]f32, // glottal area per output sample, mm², for display
	glot_w:   u64,
	measured: int, // the period measurement last acted on
	started:  bool,
	// Jitter: slow random processes (about one cycle long) on tension, the two sides' balance, and breath.
	jit:      [3]f64,
	jit_rng:  u64,
	shimmer:  f64, // breath multiplier this step
}

init :: proc(v: ^Voice, b: Body, g := NEUTRAL) {
	v^ = {}
	v.body = b
	v.jit_rng = 0x2545F4914F6CDD1D
	v.shimmer = 1
	v.target = g
	v.now = g
	v.now.lung_pressure = 0
	net_init(&v.net, INNER)
	v.folds.tune = 1
	// Low-pass for the 2:1 decimation: windowed sinc at 21 kHz.
	fc := 21000.0 / INNER
	sum: f64
	for i in 0 ..< TAPS {
		t := f64(i - TAPS / 2)
		s := t == 0 ? 2 * fc : math.sin(2 * math.PI * fc * t) / (math.PI * t)
		w := 0.42 - 0.5 * math.cos(2 * math.PI * f64(i) / (TAPS - 1)) + 0.08 * math.cos(4 * math.PI * f64(i) / (TAPS - 1))
		v.fir[i] = s * w
		sum += s * w
	}
	for &x in v.fir do x /= sum
	update(v)
}

OUT_GAIN :: 0.06

render :: proc(v: ^Voice, out: []f32) {
	// As the sound dies away, pressures decay into denormal numbers, which the CPU handles very slowly. Flush
	// them to zero while rendering (FTZ and DAZ), and put the caller's setting back after.
	when ODIN_ARCH == .amd64 {
		csr := get_csr()
		set_csr(csr | 0x8040)
		defer set_csr(csr)
	}
	for &o in out {
		acc: f64
		for k in 0 ..< OVER {
			if v.tick % CONTROL == 0 do update(v)
			v.tick += 1
			n := &v.net
			gl := fold_step(&v.folds, n.h, n.P[SUB0], n.P[0], n.U_g)
			n.false_area = false_step(&v.false_folds, n.h, n.P[FALSE_AT - 1], n.P[FALSE_AT], n.U[FALSE_AT])
			n.false_thick = v.false_folds.thick
			n.ae_area = false_step(&v.ae_folds, n.h, n.P[n.ae_at - 1], n.P[n.ae_at], n.U[n.ae_at])
			n.ae_thick = v.ae_folds.thick
			s := net_step(n, gl, v.now.lung_pressure * 1000 * v.shimmer)
			v.air_used += n.U_g * n.h * 1000
			v.hist[v.pos] = s
			v.pos = (v.pos + 1) % TAPS
			if k == OVER - 1 {
				for i in 0 ..< TAPS do acc += v.fir[i] * v.hist[(v.pos + i) % TAPS]
			}
		}
		o = f32(clamp(acc * OUT_GAIN, -1, 1))
		f := &v.folds
		a := max(min(f.rest[0] + f.length * (f.x[0][0] + f.x[1][0]), f.rest[1] + f.length * (f.x[0][1] + f.x[1][1])), 0) + f.gap
		v.glottis[v.glot_w % len(v.glottis)] = f32(a * 1e6)
		v.glot_w += 1
	}
}

// update moves the gesture towards the target and sets the tube and folds from it.
@(private = "file")
update :: proc(v: ^Voice) {
	a := 1 - math.exp(-f64(CONTROL) / (0.015 * INNER))
	if !v.started { // breath takes ~40 ms to build
		v.started = true
	}
	lerp_gesture(&v.now, &v.target, a)
	// Faster movers: opening and closing the glottis, and the lips and tongue tip sealing and releasing.
	fast := 1 - math.exp(-f64(CONTROL) / (FAST_MS / 1000 * INNER))
	for p in ([]^f64{&v.now.devoice, &v.now.lips_closed, &v.now.tongue_tip, &v.now.tongue_back}) {
		to := (^f64)(uintptr(&v.target) + (uintptr(p) - uintptr(&v.now)))
		p^ += (to^ - p^) * (fast - a) / (1 - a) // on top of the step lerp_gesture already took
	}
	v.now.lung_pressure += (v.target.lung_pressure - v.now.lung_pressure) * (1 - math.exp(-f64(CONTROL) / (0.04 * INNER)))
	fd := &v.folds
	if v.pitch > 0 {
		// Learn how far the folds are from the string estimate, a little each cycle.
		if fd.last_cross != f64(v.measured) && fd.period > 0 && fd.clock - fd.last_cross < 3 * fd.period {
			v.measured = int(fd.last_cross)
			got := INNER / fd.period
			if got > 0.5 * v.pitch && got < 2 * v.pitch do fd.tune = clamp(fd.tune * math.pow(v.pitch / got, 0.25), 0.3, 3)
		}
		v.now.ct = ct_for(&v.body, v.pitch, v.now.ta)
		v.target.ct = v.now.ct
	}
	if fd.period > 0 do fd.f0 = INNER / fd.period
	v.shape = shape(&v.body, &v.now)
	net_params(&v.net, &v.body, &v.shape)
	// Voicing masks most of the glottal hiss, so it's kept low; spread for h or a whisper, the hiss is the sound.
	v.net.aspirate = GLOTTAL_NOISE * (1 + ASPIRATE_SPREAD * clamp(v.now.devoice, 0, 1))
	fold_params(fd, &v.body, &v.now)
	// Jitter. Each process changes over about a cycle, so the folds' period and pulse size wander from one cycle
	// to the next: tension by up to ±2% (both sides) and ±1.5% (one side against the other), breath by ±10%.
	// Calibrated so 1 fills the gaps between harmonics about as much as Chester's belted "up" (~15-20 dB).
	if j := clamp(v.now.jitter, 0, 1); j > 0 {
		f0 := v.pitch > 0 ? v.pitch : max(fd.f0, 80)
		c := min(f64(CONTROL) * f0 / INNER, 1)
		for &x in v.jit do x += c * (gauss(&v.jit_rng) * math.sqrt(2 / c) - x)
		for side in 0 ..< 2 {
			k := 1 + j * (0.02 * v.jit[0] + (side == 0 ? 0.015 : -0.015) * v.jit[1])
			fd.k[side] *= max(k, 0.5)
		}
		v.shimmer = max(1 + j * 0.1 * v.jit[2], 0.3)
		v.net.aspirate *= 1 + 5 * j
	} else do v.shimmer = 1
	false_params(&v.false_folds, &v.body, &v.now, v.pitch > 0 ? v.pitch : fd.f0)
	ae_params(&v.ae_folds, &v.body, &v.now, v.pitch > 0 ? v.pitch : fd.f0)
}

ASPIRATE_SPREAD :: f64(#config(ASPIRATE_SPREAD, 9))

lerp_gesture :: proc(now, to: ^Gesture, a: f64) {
	p := cast([^]f64)now
	q := cast([^]f64)to
	for i in 0 ..< size_of(Gesture) / size_of(f64) do p[i] += (q[i] - p[i]) * a
}

when ODIN_ARCH == .amd64 {
	@(enable_target_feature = "sse", private = "file")
	get_csr :: proc() -> u32 {return x86._mm_getcsr()}
	@(enable_target_feature = "sse", private = "file")
	set_csr :: proc(v: u32) {x86._mm_setcsr(v)}
}
