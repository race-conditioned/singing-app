package app

// Drawings for the voice playground: the airway seen from the side, the spectrum, the vowel chart and the folds.

import "../dsp"
import "../voice"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:strings"

CYAN :: Color{.35, .78, 1, 1}
TONGUE :: Color{.45, .95, .55, 1}
LIP :: Color{1, .45, .75, 1}
AIR :: Color{.35, .78, 1, .16}

// The airway's midline: up the throat, round a bend at the back of the mouth, forward to the lips. Points are in
// cm from the glottis; n is the unit normal towards the back wall (throat wall, soft and hard palate).
Airway :: struct {
	K:      f32, // px per cm
	origin: Vec, // the glottis, px
	rise, arc, R: f32,
}
BACK :: 0.9 // cm from the midline to the back wall

airway_at :: proc(a: ^Airway, s: f32) -> (p, n: Vec) {
	switch {
	case s < a.rise:
		p, n = {0, -s}, {-1, 0}
	case s < a.rise + a.arc:
		t := (s - a.rise) / a.R // 0 .. π/2
		c := Vec{a.R, -a.rise}
		p, n = c + {-a.R * math.cos(t), -a.R * math.sin(t)}, {-math.cos(t), -math.sin(t)}
	case:
		p, n = {a.R + (s - a.rise - a.arc), -a.rise - a.R}, {0, -1}
	}
	return a.origin + p * a.K, n
}
// A point `gap` cm off the back wall, at s, in px.
airway_wall :: proc(a: ^Airway, s, gap: f32) -> Vec {
	p, n := airway_at(a, s)
	return p + n * (BACK - gap) * a.K
}
along :: proc(n: Vec) -> Vec {return {-n.y, n.x}} // towards the lips

// gap_at: the midsagittal gap (area ÷ width), cm, at s.
width_at :: proc(b: ^voice.Body, sh: ^voice.Shape, s: f64) -> f64 {
	switch {
	case s < sh.s_e: return 1.5
	case s < sh.s_v - 1: return b.pharynx_width
	case s < sh.s_t: return b.palate_width
	}
	return b.mouth_width * 0.7
}
gap_at :: proc(b: ^voice.Body, sh: ^voice.Shape, s: f64) -> f64 {
	k := clamp(int(s / sh.length * voice.N_TRACT), 0, voice.N_TRACT - 1)
	return sh.area[k] / width_at(b, sh, s)
}

// overlay_colour: a section's colour for the sound pressure or airflow overlay, `t` from 0 (none) to 1 (most).
overlay_colour :: proc(level: f32) -> Color {
	t := clamp(level, 0, 1)
	return {math.lerp(f32(.2), 1, t), math.lerp(f32(.5), .55, t), math.lerp(f32(1), .1, t), .12 + .55 * t}
}

// section_levels: each section's level for the overlay, 0 .. 1 (sound pressure in dB over 30 dB; airflow linear).
section_levels :: proc(l: ^Lab) -> (lv: [voice.N_TRACT]f32, on: bool) {
	switch l.overlay {
	case .None: return
	case .Pressure:
		top: f32 = 1e-12
		for i in 0 ..< voice.N_TRACT do top = max(top, l.p_sq[i])
		for i in 0 ..< voice.N_TRACT do lv[i] = 1 + 10 * math.log10(max(l.p_sq[i], 1e-20) / top) / 30
	case .Flow:
		top: f32 = 1e-12
		for i in 0 ..< voice.N_TRACT do top = max(top, l.u_abs[i] / f32(max(l.v.net.area[i], 1e-7)))
		for i in 0 ..< voice.N_TRACT do lv[i] = l.u_abs[i] / f32(max(l.v.net.area[i], 1e-7)) / top // particle speed
	}
	return lv, true
}

// head_draw: the tube along the bent midline. The back wall is drawn fixed; the front wall is the tongue and jaw,
// as far from it as the midsagittal gap says. Handles on the tongue, tongue tip, jaw, lips, larynx and soft
// palate can be dragged.
head_draw :: proc(l: ^Lab, r: Rect, b: ^voice.Body, sh: ^voice.Shape, forms: [3]f64, pitch: f64, ghost: ^voice.Shape = nil) {
	a := Airway{K = min(r.w / 13.5, r.h / 14), R = 1.6}
	a.arc = a.R * math.PI / 2
	a.rise = f32(sh.s_v) - a.arc / 2
	a.origin = {r.x + 3.2 * a.K, r.y + r.h - 1.2 * a.K}
	N :: voice.N_TRACT
	seg := f32(sh.length) / N
	outer, inner: [N + 1]Vec
	for i in 0 ..= N {
		s := f32(i) * seg
		outer[i] = airway_wall(&a, s, 0)
		inner[i] = airway_wall(&a, s, f32(sh.area[min(i, N - 1)] / width_at(b, sh, f64(s))))
	}
	lv, over := section_levels(l)
	for i in 0 ..< N do quad(outer[i], outer[i + 1], inner[i + 1], inner[i], over ? overlay_colour(lv[i]) : AIR)
	for i in 0 ..< N {
		s := f64(i) * f64(seg)
		line(outer[i], outer[i + 1], 2, s >= sh.s_t ? LIP : CYAN)
		line(inner[i], inner[i + 1], 2, s >= sh.s_t ? LIP : (s < sh.s_e ? CYAN : TONGUE))
	}
	// The target's shape, as an amber outline over mine (live coaching): the tongue and jaw side, the lips, and
	// where its larynx sits.
	if ghost != nil {
		gs := f32(ghost.length) / N
		prev: Vec
		for i in 0 ..= N {
			s := f32(i) * gs
			p := airway_wall(&a, s, f32(ghost.area[min(i, N - 1)] / width_at(b, ghost, f64(s))))
			if i > 0 do line(prev, p, 2.5, AMBER * {1, 1, 1, .85})
			prev = p
		}
		// Larynx height: the glottis of the target, along the throat.
		dl := (f32(sh.length) - f32(ghost.length)) // a shorter tube: a higher larynx
		gp, _ := airway_at(&a, dl)
		line(gp - {0.6 * a.K, 0}, gp + {0.9 * a.K, 0}, 2.5, AMBER)
		text("target larynx", gp.x + 0.9 * a.K + 4, gp.y + 4, 10, AMBER)
	}
	// Nose: a tube above the palate, opened by lowering the soft palate.
	pv, nv := airway_at(&a, f32(sh.s_v))
	nose0 := pv + nv * (BACK + 0.3) * a.K
	pn, _ := airway_at(&a, f32(sh.s_t) + 0.8)
	nose1 := pn + Vec{0, -(BACK + 1.6) * a.K}
	port := f32(sh.port / 1.2)
	dashed(nose0, nose1, 1.5, CYAN * {1, 1, 1, .4 + .6 * port})
	text("NOSE", nose1.x - 40, nose1.y - 10, 11, DIM)
	// Teeth.
	gap_t := f32(gap_at(b, sh, sh.s_t))
	up := airway_wall(&a, f32(sh.s_t), 0)
	low := airway_wall(&a, f32(sh.s_t), gap_t)
	fill({up.x - 2, up.y, 4, 0.5 * a.K}, INK)
	fill({low.x - 2, low.y - 0.5 * a.K, 4, 0.5 * a.K}, INK)
	// Folds at the bottom, opening with the glottal area; false folds just above.
	w := intrinsics.atomic_load(&l.ring_w)
	area := l.glot_ring[(w - 1) % len(l.glot_ring)] // mm²
	half := clamp(area / 15, 0, 1) * 0.45 * a.K
	gy := a.origin.y
	cx := (outer[0].x + inner[0].x) / 2
	line({outer[0].x, gy}, {cx - half, gy}, 3, INK)
	line({inner[0].x, gy}, {cx + half, gy}, 3, INK)
	if fa := l.v.net.false_area; fa >= 0 {
		y := (outer[1].y + outer[2].y) / 2
		h := f32(clamp(fa * 1e6 / 40, 0, 1)) * 0.45 * a.K
		line({outer[1].x, y}, {cx - h, y}, 2, AMBER)
		line({inner[1].x, y}, {cx + h, y}, 2, AMBER)
		text("false folds", inner[1].x + 8, y + 4, 11, AMBER)
	}
	text("folds", inner[0].x + 12, gy + 4, 11, INK)
	text("epilarynx", inner[3].x + 22, inner[3].y + 4, 11, DIM)
	text("throat", outer[N / 4].x - 44, outer[N / 4].y, 11, DIM)

	// Handles. Each drag is split into a part along the airway (towards the lips) and a part across it (towards
	// the back wall, or the palate in the mouth).
	g := &l.g
	live := lab_live(l)
	split :: proc(d, n: Vec, K: f32) -> (ds, dn: f64) {
		return f64((d.x * along(n).x + d.y * along(n).y) / K), f64((d.x * n.x + d.y * n.y) / K)
	}
	// Tongue body: along moves where it bunches, across raises it.
	{
		s := f32(sh.s_c)
		_, n := airway_at(&a, s)
		if d, held := handle(l, &g.tongue_pos, airway_wall(&a, s, f32(gap_at(b, sh, sh.s_c))), TONGUE, live); held {
			ds, dn := split(d, n, a.K)
			g.tongue_height = clamp(g.tongue_height + dn / 1.3, 0, 1)
			if ds != 0 do g.tongue_pos = tongue_pos_for(b, g, sh.s_c + ds)
		}
	}
	// Tongue tip: across raises it to the roof, along moves where it touches.
	{
		s := f32(sh.s_tip)
		_, n := airway_at(&a, s)
		if d, held := handle(l, &g.tongue_tip, airway_wall(&a, s, f32(gap_at(b, sh, sh.s_tip))) + Vec{0, 6}, TONGUE * {.7, 1, .8, 1}, live); held {
			ds, dn := split(d, n, a.K)
			g.tongue_tip = clamp(g.tongue_tip + dn / 0.8, 0, 1)
			g.tip_place = clamp(g.tip_place - ds / 0.9, -1, 1)
		}
	}
	// Jaw: at the lower teeth; down opens.
	{
		_, n := airway_at(&a, f32(sh.s_t))
		if d, held := handle(l, &g.jaw, low + Vec{-0.5 * a.K, 1.1 * a.K}, JAW_C, live); held {
			_, dn := split(d, n, a.K)
			g.jaw = clamp(g.jaw - dn / 1.4, 0, voice.JAW_MAX)
		}
	}
	// Lips: down opens; forward rounds (pouts), back spreads (smiles).
	{
		s := f32(sh.length)
		_, n := airway_at(&a, s)
		lip_p := airway_wall(&a, s, f32(gap_at(b, sh, sh.length - 0.01))) + Vec{0.5 * a.K, 0}
		if d, held := handle(l, &g.lip_open, lip_p, LIP, live); held {
			ds, dn := split(d, n, a.K)
			g.lip_open = clamp(g.lip_open - dn / 1.2, 0, voice.LIPS_MAX)
			rs := g.lip_round - g.lip_spread + ds / 1.0
			g.lip_round, g.lip_spread = clamp(rs, 0, 1), clamp(-rs, 0, 1)
		}
	}
	// Larynx: up and down.
	if d, held := handle(l, &g.larynx, {cx, gy + 0.7 * a.K}, CYAN, live); held {
		g.larynx = clamp(g.larynx - f64(d.y / a.K) / 1.5, -1, voice.LARYNX_MAX)
	}
	// Soft palate: drag down to lower it (opens the nose).
	if d, held := handle(l, &g.velum, nose0, INK, live); held {
		g.velum = clamp(g.velum + f64(d.y / a.K) / 1.0, 0, 1)
	}

	// Twang: the epilarynx's front wall; in narrows it.
	{
		s := f32(sh.s_e) * 0.55
		_, n := airway_at(&a, s)
		if d, held := handle(l, &g.twang, airway_wall(&a, s, f32(gap_at(b, sh, f64(s)))), CYAN * {1, 1, 1, .8}, live); held {
			_, dn := split(d, n, a.K)
			g.twang = clamp(g.twang + dn / 0.5, 0, 1)
		}
	}
	// Throat walls: the back wall of the throat; forward squeezes it.
	{
		s := f32(sh.s_e) + 0.5 * (f32(sh.s_v) - f32(sh.s_e))
		_, n := airway_at(&a, s)
		if d, held := handle(l, &g.pharynx_squeeze, airway_wall(&a, s, -0.25), CYAN * {1, 1, 1, .8}, live); held {
			_, dn := split(d, n, a.K)
			g.pharynx_squeeze = clamp(g.pharynx_squeeze - dn / 0.8, 0, 1)
		}
	}
	// Tongue root, low in the throat: back narrows the throat, forward opens it.
	{
		s := f32(sh.s_e) + 0.6
		_, n := airway_at(&a, s)
		if d, held := handle(l, &g.tongue_root, airway_wall(&a, s, f32(gap_at(b, sh, f64(s)))), TONGUE * {1, 1, 1, .8}, live); held {
			_, dn := split(d, n, a.K)
			g.tongue_root = clamp(g.tongue_root - dn / 0.6, -1, 1)
		}
	}
	// The vowel this is nearest to, top left.
	if l.vowel_now >= 0 {
		v := voice.IPA[l.vowel_now]
		disc({r.x + 4, r.y + 30}, 3.5, AMBER)
		text("VOWEL", r.x + 14, r.y + 30, 11, INK)
		text(v.sym, r.x, r.y + 66, 40, AMBER)
		text(fmt.tprintf("as in %s", v.eg), r.x + 50, r.y + 58, 11, DIM)
		if l.vowel_toward > 0.2 do text(fmt.tprintf("leaning %.0f%% to %s", 100 * l.vowel_toward, voice.IPA[l.vowel_second].sym), r.x + 50, r.y + 74, 11, DIM)
	}

	// Readings, top right.
	ry := r.y + 10
	rx := r.x + r.w - 118
	for f, k in forms {
		text(fmt.tprintf("F%d", k + 1), rx, ry, 13, AMBER)
		text(fmt.tprintf("%4.0f", f), rx + 80, ry, 15, AMBER, .Right)
		text("Hz", rx + 86, ry, 11, AMBER * {1, 1, 1, .7})
		ry += 21
	}
	ry += 10
	lip_area := sh.area[N - 1]
	f0 := l.v.folds.f0
	for s in ([]string {
			fmt.tprintf("TRACT  %.1f cm", sh.length),
			fmt.tprintf("MOUTH  %.1f cm²", lip_area),
			fmt.tprintf("F0  %.0f Hz", pitch > 0 ? pitch : f0),
			fmt.tprintf("LUNGS  %.1f cmH₂O", (l.sounding ? l.breath : 0) * 10.2),
			fmt.tprintf("LARYNX  %+.1f cm", 1.5 * g.larynx),
		}) {
		text(s, rx + 104, ry, 11, DIM, .Right)
		ry += 16
	}
	text(b.name, rx + 104, ry, 11, DIM, .Right)

	// Big readings, lower right, as on the face of the instrument.
	min_a := 100.0
	for i in 0 ..< N {
		s := (f64(i) + 0.5) * sh.length / N
		if s > sh.s_e && s < sh.s_t do min_a = min(min_a, sh.area[i])
	}
	bx := a.origin.x + 2.2 * a.K
	by := a.origin.y - 5.2 * a.K
	col := max((r.x + r.w - bx) / 2, 90)
	big_reading(bx, by, "TONGUE", fmt.tprintf("%.2f", min_a), "cm²", TONGUE)
	big_reading(bx + col, by, "JAW", fmt.tprintf("%.1f", gap_t), "cm", JAW_C)
	big_reading(bx, by + 2.4 * a.K, "LIPS", fmt.tprintf("%.1f", gap_at(b, sh, sh.length - 0.01)), "cm", LIP)
	big_reading(bx + col, by + 2.4 * a.K, "SOFT PALATE", port > 0.05 ? fmt.tprintf("%.0f%%", port * 100) : "SHUT", "", INK)
	if live do text("drag the targets", r.x, r.y + 4, 11, DIM * {1, 1, 1, .7})
	// Name what's under the mouse, so the targets can be found.
	if live && l.drag == .None {
		for hint in ([]struct {p: rawptr, name: string} {
			{&g.tongue_pos, "tongue body: along moves it, across raises it"}, {&g.tongue_tip, "tongue tip: up to the roof, along to place it"},
			{&g.jaw, "jaw: down opens"}, {&g.lip_open, "lips: down opens, forward rounds, back smiles"},
			{&g.larynx, "larynx: up or down"}, {&g.velum, "soft palate: down opens the nose"}, {&g.twang, "epilarynx: in for twang"},
			{&g.pharynx_squeeze, "throat wall: forward squeezes"}, {&g.tongue_root, "tongue root: back narrows the throat"},
		}) {
			if l.hover == hint.p do text(hint.name, r.x, r.y + r.h + 2, 11, INK)
		}
	}
}

// tongue_pos_for: the tongue position dial that puts the middle of the tongue at s cm from the glottis.
tongue_pos_for :: proc(b: ^voice.Body, g: ^voice.Gesture, s: f64) -> f64 {
	lo, hi := -1.0, 1.0
	t := g^
	for _ in 0 ..< 24 {
		t.tongue_pos = (lo + hi) / 2
		sh := voice.shape(b, &t)
		if sh.s_c < s do lo = t.tongue_pos
		else do hi = t.tongue_pos
	}
	return (lo + hi) / 2
}

// tube_draw: the same tube straightened out, as round sections of the same area, with the nose branching off.
tube_draw :: proc(l: ^Lab, r: Rect, b: ^voice.Body, sh: ^voice.Shape) {
	N :: voice.N_TRACT
	mid := r.y + r.h * 0.62
	RMAX: f32 = 2.0 // cm radius at the panel's half height
	ky := r.h * 0.36 / RMAX
	x_of :: proc(r: Rect, s, L: f64) -> f32 {return r.x + 10 + (r.w - 20) * f32(s / L)}
	lv, over := section_levels(l)
	prev_t, prev_b: Vec
	for i in 0 ..= N {
		k := min(i, N - 1)
		rad := f32(math.sqrt(sh.area[k] / math.PI)) * ky
		x := x_of(r, f64(i) * sh.length / N, sh.length)
		pt, pb := Vec{x, mid - rad}, Vec{x, mid + rad}
		if i > 0 {
			quad(prev_t, pt, pb, prev_b, over ? overlay_colour(lv[k]) : AIR)
			col := f64(i) * sh.length / N > sh.s_t ? LIP : CYAN
			line(prev_t, pt, 1.5, col)
			line(prev_b, pb, 1.5, col)
		}
		prev_t, prev_b = pt, pb
	}
	// Nose branch.
	vx := x_of(r, sh.s_v, sh.length)
	top := mid - f32(math.sqrt(sh.area[sh.velum_at] / math.PI)) * ky
	port := f32(sh.port / 1.2)
	ny := r.y + 14
	dashed({vx, top}, {vx, ny}, 1, CYAN * {1, 1, 1, .3 + .7 * port})
	dashed({vx, ny}, {r.x + r.w - 40, ny}, 1, CYAN * {1, 1, 1, .3 + .7 * port})
	text(port > 0.05 ? fmt.tprintf("VELUM OPEN %.0f%%", port * 100) : "VELUM SHUT", vx + 6, ny - 6, 10, DIM)
	text("NOSE", r.x + r.w - 36, ny, 10, DIM)
	// Drag on the tube: up and down widens or narrows whatever is there (epilarynx: twang; throat: tongue root;
	// mouth: the tongue, which also follows sideways; lips: opening). The glottis end drags sideways: the larynx.
	mo := mouse_at()
	part :: proc(s: f64, sh: ^voice.Shape) -> (int, string) {
		switch {
		case s < 0.5: return 0, "glottis end: sideways raises or lowers the larynx"
		case s < sh.s_e: return 1, "epilarynx: narrow it for twang"
		case s < sh.s_v - 1: return 2, "throat: tongue root back or forward"
		case s < sh.s_t: return 3, "mouth: the tongue (sideways moves it)"
		}
		return 4, "lips: open or close"
	}
	if lab_live(l) && inside(r, mo) && l.drag == .None {
		_, name := part(f64((mo.x - r.x - 10) / (r.w - 20)) * sh.length, sh)
		text(name, r.x + 140, r.y - 14, 10, INK)
	}
	if lab_live(l) && holding(l, .Handle, &l.p_mean, inside(r, mo)) {
		g := &l.g
		if mouse_pressed() {
			l.tube_s = clamp(f64((mo.x - r.x - 10) / (r.w - 20)), 0, 1) * sh.length
			if p, _ := part(l.tube_s, sh); p == 3 do g.tongue_pos = tongue_pos_for(b, g, l.tube_s)
		}
		d := mouse_moved()
		wider := -f64(d.y) * (mo.y < mid ? 1 : -1) / f64(r.h * 0.36) // > 0: dragged away from the middle
		p, name := part(l.tube_s, sh)
		switch p {
		case 0: g.larynx = clamp(g.larynx + f64(d.x) / f64(r.w - 20) * sh.length / 1.5, -1, 1)
		case 1: g.twang = clamp(g.twang - wider * 1.5, 0, 1)
		case 2: g.tongue_root = clamp(g.tongue_root + wider * 2, -1, 1)
		case 3:
			g.tongue_height = clamp(g.tongue_height - wider * 1.5, 0, 1)
			if d.x != 0 {
				l.tube_s = clamp(l.tube_s + f64(d.x) / f64(r.w - 20) * sh.length, sh.s_v - 1, sh.s_t)
				g.tongue_pos = tongue_pos_for(b, g, l.tube_s)
			}
		case 4: g.lip_open = clamp(g.lip_open + wider * 1.5, 0, voice.LIPS_MAX)
		}
		x := x_of(r, l.tube_s, sh.length)
		line({x, r.y + 20}, {x, r.y + r.h - 14}, 1, INK)
		text(name, r.x + 140, r.y - 14, 10, INK)
	}
	for m in ([]struct {s: f64, name: string}{{0, "GLOTTIS"}, {sh.s_e, "EPILARYNX"}, {sh.s_v, "VELUM"}, {sh.s_t, "TEETH"}}) {
		x := x_of(r, m.s, sh.length)
		fill({x, r.y + r.h - 12, 1, 5}, DIM)
		text(m.name, x, r.y + r.h + 2, 9, DIM, m.s == 0 ? .Left : .Centre)
	}
}
// spectrum_draw: the tube's response (what the airway does to any sound) and the sound actually coming out.
spectrum_draw :: proc(l: ^Lab, r: Rect, net: ^voice.Net, b: ^voice.Body, forms: [3]f64, goal: [3]f64 = {}) {
	LO, HI :: 80.0, 6000.0
	x_of :: proc(r: Rect, f: f64) -> f32 {return r.x + r.w * f32(math.ln(f / LO) / math.ln(HI / LO))}
	for f in ([]f64{100, 200, 500, 1000, 2000, 5000}) {
		x := x_of(r, f)
		fill({x, r.y, 1, r.h}, GRID)
		text(f >= 1000 ? fmt.tprintf("%.0fk", f / 1000) : fmt.tprintf("%.0f", f), x + 3, r.y + r.h - 4, 10, DIM)
	}
	// Live sound.
	w := intrinsics.atomic_load(&l.ring_w)
	x: [dsp.FFT_N]f32
	for i in 0 ..< dsp.FFT_N do x[i] = l.out_ring[(w + u64(i)) % dsp.FFT_N]
	dsp.spectrum(&l.a, x[:])
	db := goal[0] > 0 ? app.live.a.db[:] : l.a.db[:] // coaching: my voice, from the mic
	prev: Vec
	for px := 0; px <= int(r.w); px += 1 {
		f := LO * math.pow(HI / LO, f64(px) / f64(r.w))
		bin := f32(f) / dsp.BIN_HZ
		b0 := int(bin)
		db := math.lerp(db[b0], db[b0 + 1], bin - f32(b0))
		y := r.y + r.h * clamp((-20 - db) / 80, 0, 1)
		p := Vec{r.x + f32(px), y}
		if px > 0 do line(prev, p, 1.2, Color{1, 1, 1, .35})
		prev = p
	}
	// Tube response, scaled to sit in the panel.
	resp: [256]f64
	peak: f64 = -1e9
	for i in 0 ..< len(resp) {
		f := LO * math.pow(HI / LO, f64(i) / f64(len(resp) - 1))
		resp[i] = 20 * math.log10(voice.response(net, f) + 1e-12)
		peak = max(peak, resp[i])
	}
	for i in 1 ..< len(resp) {
		a := Vec{r.x + r.w * f32(i - 1) / f32(len(resp) - 1), r.y + r.h * f32(clamp((peak + 4 - resp[i - 1]) / 50, 0, 1))}
		b := Vec{r.x + r.w * f32(i) / f32(len(resp) - 1), r.y + r.h * f32(clamp((peak + 4 - resp[i]) / 50, 0, 1))}
		line(a, b, 2, AMBER)
	}
	// Coaching: where my formants should be on this note (the target's, as the analyser hears them), and where
	// they are (the analyser on the mic).
	if goal[0] > 0 {
		heard := l.prac.sm.me_f
		for k in 0 ..< 3 do if goal[k] > 0 {
			gx := x_of(r, goal[k])
			fill({gx - 1, r.y, 3, r.h - 14}, AMBER * {1, 1, 1, .35})
			text(fmt.tprintf("F%d goal %.0f", k + 1, goal[k]), gx + 4, r.y + 20 + f32(k) * 13, 10, AMBER)
			if l.prac.sm_have && heard[k] > 0 {
				hx := x_of(r, heard[k])
				fill({hx - 1, r.y + r.h * 0.4, 2, r.h * 0.6 - 14}, FCOL[1])
				line({hx, r.y + r.h * 0.55}, {gx, r.y + r.h * 0.55}, 1.5, FCOL[1] * {1, 1, 1, .6})
			}
		}
		text("amber: goal · blue: you", r.x + r.w, r.y - 14, 10, DIM, .Right)
		return
	}
	m := mouse_at()
	for f, k in forms do if f > 0 {
		fx := x_of(r, f)
		dashed({fx, r.y + 10}, {fx, r.y + r.h - 14}, 1, AMBER * {1, 1, 1, .5})
		hit := math.abs(m.x - fx) < 9 && m.y > r.y - 6 && m.y < r.y + r.h
		held := lab_live(l) && holding(l, .Handle, &l.drag_forms[k], hit)
		if hit do l.hover = &l.drag_forms[k]
		tri := held || hit ? f32(7) : 5
		quad({fx - tri, r.y - 2}, {fx + tri, r.y - 2}, {fx, r.y + tri}, {fx, r.y + tri}, AMBER)
		text(fmt.tprintf("F%d", k + 1), fx + 8, r.y + 2, 11, AMBER)
		// Dragging a formant refits the mouth (tongue, jaw, lips; not the larynx) to move it there, keeping the
		// other two where they were.
		if held {
			if mouse_pressed() do l.drag_forms = forms
			LO_, HI_ :: 80.0, 6000.0
			want := l.drag_forms
			want[k] = LO_ * math.pow(HI_ / LO_, f64((m.x - r.x) / r.w))
			if k > 0 do want[k] = max(want[k], want[k - 1] * 1.15)
			if k < 2 do want[k] = min(want[k], want[k + 1] / 1.15)
			if want != l.last_want {
				l.last_want = want
				fit, _ := voice.fit_next(b, want, l.g, 0.0005, 40, false)
				for d in voice.VOWEL_DIALS do voice.dial(&l.g, d)^ = voice.dial(&fit, d)^
			}
			fw := x_of(r, want[k])
			line({fw, r.y}, {fw, r.y + r.h - 14}, 1.5, INK)
			text(fmt.tprintf("want %.0f Hz", want[k]), fw + 4, r.y + 24, 11, INK)
		}
	}
	if l.drag == .None && lab_live(l) && r.w > 0 do for k in 0 ..< 3 do if l.hover == &l.drag_forms[k] do text("drag a formant: the mouth is refitted to move it", r.x, r.y + r.h + 2, 10, INK)
	text("amber: airway   white: sound", r.x + r.w - 170, r.y - 14, 11, DIM)
}

// ipa_now: which IPA vowel the current formants are nearest, for the readouts. The vowels' formants are worked
// out again whenever the body changes.
ipa_now :: proc(l: ^Lab, b: ^voice.Body, forms: [3]f64) {
	key := l.body_n + 1000 * l.reset + 7 * l.body_tweak
	if l.ipa_body != key {
		l.ipa_body = key
		for &v, i in voice.IPA {
			g := v.g
			l.ipa_hz[i] = voice.formants(b, &g)
		}
	}
	l.vowel_now, l.vowel_second, l.vowel_toward = -1, -1, 0
	if forms[0] > 0 do l.vowel_now, l.vowel_second, l.vowel_toward = voice.nearest_vowel(l.ipa_hz[:], forms)
}

// lab_vowels: the IPA vowel chart, F1 down and F2 right-to-left as phoneticians draw it, with every vowel where it
// falls on this body; English vowels are brighter. Click or drag on it to move the mouth between vowels: the
// dials are blended from the vowels nearest the point.
lab_vowels :: proc(l: ^Lab, r: Rect, b: ^voice.Body, forms: [3]f64, target: [3]f64 = {}) {
	pos :: proc(r: Rect, f1, f2: f64) -> Vec {
		x := r.x + r.w * f32(clamp(1 - math.ln(f2 / 650) / math.ln(2600.0 / 650), 0, 1))
		y := r.y + r.h * f32(clamp(math.ln(f1 / 230) / math.ln(900.0 / 230), 0, 1))
		return {x, y}
	}
	N :: len(voice.IPA)
	pts: [N]Vec
	near := l.vowel_now
	for v, i in voice.IPA {
		pts[i] = pos(r, l.ipa_hz[i][0], l.ipa_hz[i][1])
		english := !strings.contains(v.eg, " ") && !strings.has_prefix(v.eg, "(")
		col := english ? INK : DIM * {1, 1, 1, .8}
		if i == near do col = AMBER
		disc(pts[i], 2, col)
		text(v.sym, pts[i].x + 4, pts[i].y - 7, i == near ? 16 : 13, col)
	}
	m := mouse_at()
	over := inside(r, m) && lab_live(l)
	if holding(l, .Vowel, &l.ipa_hz, over) {
		wsum: f64
		mix: [voice.N_DIALS]f64
		for v, i in voice.IPA {
			d := pts[i] - m
			w := 1 / math.pow(f64(d.x * d.x + d.y * d.y) + 9, 1.6)
			mix += voice.dials_of(v.g) * w
			wsum += w
		}
		mix /= wsum
		g := &l.g
		for d, i in voice.VOWEL_DIALS do if d.offset != offset_of(voice.Gesture, larynx) do voice.dial(g, d)^ = mix[i]
		g.lip_spread, g.tongue_tip, g.lips_closed, g.rhotic = 0, 0, 0, 0
		line(m - {6, 0}, m + {6, 0}, 1.5, AMBER)
		line(m - {0, 6}, m + {0, 6}, 1.5, AMBER)
	} else if over && l.drag == .None {
		// Name the vowel under the mouse.
		best, bd := -1, f32(1e9)
		for p, i in pts {
			d := (p - m).x * (p - m).x + (p - m).y * (p - m).y
			if d < bd {best, bd = i, d}
		}
		if best >= 0 && bd < 400 do text(fmt.tprintf("%s  %s · as in %s", voice.IPA[best].sym, voice.IPA[best].kind, voice.IPA[best].eg), r.x + r.w, r.y - 14, 11, INK, .Right)
	}
	// Coaching: the target's spot, and my last couple of seconds as a trail.
	if target[0] > 0 {
		pt := pos(r, target[0], target[1])
		quad(pt + {0, -9}, pt + {9, 0}, pt + {0, 9}, pt + {-9, 0}, AMBER)
		text("target", pt.x + 11, pt.y + 4, 11, AMBER)
		pr := &l.prac
		for i in len(pr.trail) - pr.trail_n ..< len(pr.trail) {
			v := pr.trail[i]
			if v[0] > 0 do disc(pos(r, v[0], v[1]), 2.2, FCOL[1] * {1, 1, 1, f32(i - (len(pr.trail) - pr.trail_n) + 1) / f32(max(pr.trail_n, 1))})
		}
		if pr.sm_have {
			pm := pos(r, pr.sm.me_f[0], pr.sm.me_f[1])
			disc(pm, 6, FCOL[1])
			line(pm, pt, 1, FCOL[1] * {1, 1, 1, .5})
		}
	}
	if forms[0] > 0 && target[0] <= 0 {
		p := pos(r, forms[0], forms[1])
		ring(p, 8, 2, TONGUE)
		line(p - {12, 0}, p - {5, 0}, 1.5, TONGUE)
		line(p + {5, 0}, p + {12, 0}, 1.5, TONGUE)
	}
	// What's being made, in the title row.
	if near >= 0 && !(over && l.drag == .None) {
		v := voice.IPA[near]
		lean := l.vowel_toward > 0.2 ? fmt.tprintf(" · %.0f%% toward %s", 200 * l.vowel_toward, voice.IPA[l.vowel_second].sym) : ""
		line_ := fmt.tprintf("%s, as in %s%s", v.kind, v.eg, lean)
		if text_width(line_, 11) > r.w - 150 do line_ = fmt.tprintf("as in %s%s", v.eg, lean)
		text(line_, r.x + r.w - 30, r.y - 14, 11, DIM, .Right)
		text(v.sym, r.x + r.w, r.y - 14, 20, AMBER, .Right)
	}
	text("F1", r.x - 4, r.y + r.h + 2, 10, DIM)
	text("F2  front ← → back   ·  click or drag to move between vowels", r.x + 20, r.y + r.h + 2, 10, DIM)
}

// folds_view: the folds seen from above, slowed down 100 times, and the glottal area over the last 40 ms.
folds_view :: proc(l: ^Lab, r: Rect, b: ^voice.Body, dt: f32) {
	f0 := l.v.folds.f0
	// One cycle, caught fresh each time the slow replay comes round.
	l.phase += f64(dt) * max(f0, 1) / 100
	if l.phase >= 1 || l.cycle_n == 0 {
		l.phase -= math.floor(l.phase)
		n := clamp(int(48000 / max(f0, 20)), 16, len(l.cycle))
		w := intrinsics.atomic_load(&l.ring_w)
		open := 0
		for i in 0 ..< n {
			l.cycle[i] = l.glot_ring[(w - u64(n) + u64(i)) % len(l.glot_ring)]
			if l.cycle[i] > 0.05 do open += 1
		}
		l.cycle_n = n
		l.open_frac = f64(open) / f64(n)
	}
	area := l.cycle[min(int(l.phase * f64(l.cycle_n)), l.cycle_n - 1)] // mm²
	R := min(r.h / 2 - 6, r.w * 0.2)
	c := Vec{r.x + R + 4, r.y + r.h / 2 + 4}
	ring(c, R, 1.5, CYAN)
	ring(c, R - 5, 1, CYAN * {1, 1, 1, .4})
	text("FRONT", c.x + 12, c.y - R + 10, 9, DIM)
	text("BACK", c.x + R * 0.45, c.y + R * 0.8, 9, DIM)
	// The slit runs front (top) to back (bottom). Its width follows the area: mean width = area ÷ length.
	y0, y1 := c.y - R * 0.62, c.y + R * 0.5
	L := y1 - y0
	px_mm := L / f32(b.fold_length * 10)
	wmean := area / f32(b.fold_length * 10) * px_mm
	g := &l.g
	K :: 16
	// The true folds' bodies: bulkier with more weight (TA). The arytenoids at the back swing in as the folds are
	// pressed together; a gap between them (a posterior chink) is a breath leak. The false folds, above, are
	// drawn in amber over the true folds as they close in.
	ta := f32(clamp(g.ta, 0, 1))
	add := f32(clamp(g.adduction, 0, 1))
	fa := l.v.net.false_area
	fo: f32 = fa >= 0 ? clamp(f32(fa * 1e6) / 60, 0, 1) : 1
	ary := R * (0.14 + 0.16 * (1 - add)) // arytenoids' distance from the middle
	for side in ([]f32{-1, 1}) {
		prev_e, prev_o, prev_f: Vec
		for i in 0 ..= K {
			t := f32(i) / K
			bulge := math.sin(math.PI * math.pow(t, 0.8)) // widest a little behind the middle
			ex := wmean * 1.5 * bulge
			e := Vec{c.x + side * ex, y0 + L * t}
			o := Vec{c.x + side * (ex + (R * 0.08 + R * 0.22 * ta) * (0.35 + 0.65 * bulge) + (ary - R * 0.14) * t), y0 + L * t}
			f := Vec{c.x + side * (R * 0.04 + R * 0.55 * fo) * (0.3 + 0.7 * bulge), y0 + L * t}
			if i > 0 {
				quad(prev_e, e, o, prev_o, FOLD_C * {1, 1, 1, .22})
				line(prev_e, e, 2, FOLD_C)
				line(prev_o, o, 1, FOLD_C * {1, 1, 1, .5})
				line(prev_f, f, 1.5, AMBER * {1, 1, 1, .7})
			}
			prev_e, prev_o, prev_f = e, o, f
		}
	}
	// Leak: a triangle between the arytenoids.
	leak := f32(clamp(g.breath_gap / 0.1, 0, 1))
	if leak > 0.01 do quad({c.x, y1 - L * 0.25}, {c.x + R * 0.12 * leak, y1}, {c.x - R * 0.12 * leak, y1}, {c.x, y1 - L * 0.25}, CYAN * {1, 1, 1, .5})
	live := lab_live(l)
	// Front (where the folds join): up stretches them, raising the pitch.
	if d, held := handle(l, &l.pitch, {c.x, y0 - 6}, FOLD_C, live); held {
		if l.free_pitch do g.ct = clamp(g.ct - f64(d.y) / 150, -0.6, 1.3)
		else do l.pitch = clamp(l.pitch * math.pow(2, -f64(d.y) / 60), 40, 1200)
	}
	// Arytenoids: towards the middle presses the folds together.
	for side, i in ([]f32{-1, 1}) {
		if d, held := handle(l, &l.cycle[i], {c.x + side * ary, y1 + R * 0.1}, CYAN, live); held do g.adduction = clamp(g.adduction - f64(side * d.x / (R * 0.6)), 0, 1)
	}
	// Leak: down opens a gap at the back.
	if d, held := handle(l, &g.breath_gap, {c.x, c.y + R * 0.84}, CYAN * {1, 1, 1, .7}, live); held do g.breath_gap = clamp(g.breath_gap + f64(d.y / (R * 0.8)) * 0.1, 0, 0.1)
	// Weight: the right fold's outer edge; outwards makes the folds thicker (more TA, chest).
	if d, held := handle(l, &g.ta, {c.x + wmean * 1.5 + R * 0.08 + R * 0.22 * ta + (ary - R * 0.14) * 0.55, y0 + L * 0.55}, FOLD_C, live); held do g.ta = clamp(g.ta + f64(d.x / (R * 0.6)), 0, 1)
	// False folds: the left one; inwards draws them in (distortion).
	if d, held := handle(l, &g.false_folds, {c.x - (R * 0.04 + R * 0.55 * fo), y0 + L * 0.55}, AMBER, live); held do g.false_folds = clamp(g.false_folds + f64(d.x / (R * 0.5)), 0, 1)
	if live && l.drag == .None {
		for hint in ([]struct {p: rawptr, name: string} {
			{&l.pitch, "front: up stretches the folds (pitch)"}, {&l.cycle[0], "arytenoids: in presses the folds together"},
			{&l.cycle[1], "arytenoids: in presses the folds together"}, {&g.breath_gap, "back: down opens a breath leak"},
			{&g.ta, "fold edge: out makes them thicker (chest)"}, {&g.false_folds, "false folds: in for distortion"},
		}) {
			if l.hover == hint.p do text(hint.name, r.x + 150, r.y - 14, 10, INK)
		}
	}
	// Readings beside it, and the area over time.
	tx := c.x + R + 14
	text("SLOWED 100×", tx, r.y + 6, 10, DIM)
	text(fmt.tprintf("OPEN %.0f%%", l.open_frac * 100), tx, r.y + 22, 12, INK)
	text(fmt.tprintf("%.1f mm²", area), tx + 84, r.y + 22, 12, INK)
	text(fmt.tprintf("%.0f Hz", f0), tx + 160, r.y + 22, 12, INK)
	folds_draw(l, {tx, r.y + 36, r.x + r.w - tx, r.h - 36})
}

// folds_draw: glottal area over the last 40 ms. Flat at zero is closed: chest closes for longer than head,
// falsetto never quite closes, fry pulses irregularly.
folds_draw :: proc(l: ^Lab, r: Rect) {
	N :: 1920 // 40 ms
	w := intrinsics.atomic_load(&l.ring_w)
	top: f32 = 1
	for i in 0 ..< N do top = max(top, l.glot_ring[(w - N + u64(i)) % len(l.glot_ring)])
	prev: Vec
	for i in 0 ..< N {
		a := l.glot_ring[(w - N + u64(i)) % len(l.glot_ring)]
		p := Vec{r.x + r.w * f32(i) / N, r.y + r.h - r.h * a / top}
		if i > 0 do line(prev, p, 1.2, INK)
		prev = p
	}
	text(fmt.tprintf("area, last 40 ms · peak %.1f mm²", top), r.x, r.y + r.h + 6, 9, DIM)
}
