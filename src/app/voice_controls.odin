package app

// Direct controls for the voice playground: rotary knobs, and handles dragged on the drawings themselves (the
// tongue, jaw, lips, larynx and soft palate on the airway; a point on the vowel chart).

import "core:fmt"
import "core:math"

JAW_C :: Color{1, .42, .3, 1}
FOLD_C :: Color{.92, .93, .95, 1}
BODY_C :: Color{.68, .58, 1, 1}

Drag :: enum {None, Knob, Handle, Vowel}

mouse_at :: proc() -> Vec {return {f32(ui.mouse_pos.x), f32(ui.mouse_pos.y)}}
mouse_moved :: proc() -> Vec {return {f32(ui.mouse_delta.x), f32(ui.mouse_delta.y)}}
mouse_pressed :: proc() -> bool {return .LEFT in ui.mouse_pressed_bits}
mouse_down :: proc() -> bool {return .LEFT in ui.mouse_down_bits}

// drag_end: let go of whatever was held once the button is up.
drag_end :: proc(l: ^Lab) {
	if !mouse_down() {l.drag = .None; l.dragged = nil}
}

// holding: whether this control (identified by a pointer to what it changes) is held, starting the hold if the
// press landed on it.
holding :: proc(l: ^Lab, kind: Drag, id: rawptr, hit: bool) -> bool {
	if mouse_pressed() && hit && l.drag == .None {
		l.drag = kind
		l.dragged = id
	}
	return l.drag == kind && l.dragged == id
}

// arc: part of a circle, angles in radians clockwise from the right.
arc :: proc(c: Vec, radius, a0, a1, width: f32, col: Color) {
	n := max(int(math.abs(a1 - a0) / 0.12), 1)
	prev := c + Vec{math.cos(a0), math.sin(a0)} * radius
	for i in 1 ..= n {
		a := a0 + (a1 - a0) * f32(i) / f32(n)
		p := c + Vec{math.cos(a), math.sin(a)} * radius
		line(prev, p, width, col)
		prev = p
	}
}

Knob_Opts :: struct {
	unit:   string,
	scale:  f64, // shown value = value × scale
	digits: int,
	log:    bool, // turn in ratios (pitch)
}

// knob: a rotary dial centred at c. Drag up or down (shift for fine), or scroll over it. Shows the label above
// and the value below, in the knob's colour.
knob :: proc(l: ^Lab, c: Vec, label: string, v: ^f64, lo, hi: f64, col: Color, o := Knob_Opts{scale = 1, digits = 2}) -> bool {
	RAD :: 19
	m := mouse_at()
	d := m - c
	over := d.x * d.x + d.y * d.y < (RAD + 8) * (RAD + 8)
	// Where the value sits, 0 .. 1.
	frac :: proc(x, lo, hi: f64, log: bool) -> f64 {
		if log do return clamp(math.ln(x / lo) / math.ln(hi / lo), 0, 1)
		return clamp((x - lo) / (hi - lo), 0, 1)
	}
	from :: proc(x, lo, hi: f64, log: bool) -> f64 {
		t := clamp(x, 0, 1)
		if log do return lo * math.pow(hi / lo, t)
		return lo + (hi - lo) * t
	}
	t := frac(v^, lo, hi, o.log)
	changed := false
	if holding(l, .Knob, v, over) {
		fine := .SHIFT in ui.key_down_bits ? 0.2 : 1.0
		dt := -f64(mouse_moved().y) / 180 * fine
		if dt != 0 {v^ = from(t + dt, lo, hi, o.log); changed = true}
	} else if over && ui.scroll_delta.y != 0 {
		v^ = from(t - f64(ui.scroll_delta.y) / 30 / 40, lo, hi, o.log)
		changed = true
		ui.scroll_delta.y = 0
	}
	t = frac(v^, lo, hi, o.log)
	A0 :: math.PI * 0.75
	SWEEP :: math.PI * 1.5
	held := l.drag == .Knob && l.dragged == v
	arc(c, RAD, A0, A0 + SWEEP, 3, Color{1, 1, 1, .10})
	// From zero when the range spans it (larynx, tongue root): the arc shows which way.
	t0: f64 = lo < 0 && hi > 0 && !o.log ? frac(0, lo, hi, false) : 0
	a, b := f32(min(t, t0)), f32(max(t, t0))
	if b > a do arc(c, RAD, A0 + SWEEP * a, A0 + SWEEP * b, 3, col)
	ang := A0 + SWEEP * f32(t)
	dir := Vec{math.cos(ang), math.sin(ang)}
	line(c + dir * 6, c + dir * (RAD - 5), 2, col)
	ring(c, RAD - 9, 1, col * {1, 1, 1, held || over ? .9 : .45})
	text(label, c.x, c.y - RAD - 12, 11, col * {1, 1, 1, .9}, .Centre)
	shown := v^ * (o.scale == 0 ? 1 : o.scale)
	s := o.digits == 0 ? fmt.tprintf("%.0f", shown) : (o.digits == 1 ? fmt.tprintf("%.1f", shown) : fmt.tprintf("%.2f", shown))
	text(o.unit == "" ? s : fmt.tprintf("%s %s", s, o.unit), c.x, c.y + RAD + 12, 14, held ? INK : col, .Centre)
	return changed
}

// Knobs: lays knobs out in a grid.
Knobs :: struct {
	r:    Rect,
	cols: int,
	n:    int,
	y:    f32,
}
KNOB_H :: 86

knobs_start :: proc(r: Rect, y: f32, cols := 4) -> Knobs {return {r = r, cols = cols, y = y}}

knob_at :: proc(k: ^Knobs) -> Vec {
	cw := k.r.w / f32(k.cols)
	c := Vec{k.r.x + cw * (f32(k.n % k.cols) + 0.5), k.y + KNOB_H * f32(k.n / k.cols) + 34}
	k.n += 1
	return c
}

knobs_end :: proc(k: ^Knobs) -> f32 {return k.y + KNOB_H * f32((k.n + k.cols - 1) / k.cols)}

// section: starts a new row of knobs under a heading.
knob_section :: proc(k: ^Knobs, title: string) {
	k.y = knobs_end(k) + (k.n > 0 ? 6 : 0)
	k.n = 0
	text(title, k.r.x, k.y + 6, 12, DIM)
	k.y += 24
}

// handle: a target drawn on the airway that can be grabbed. Returns how far the mouse moved while it's held.
handle :: proc(l: ^Lab, id: rawptr, p: Vec, col: Color, enabled := true) -> (Vec, bool) {
	m := mouse_at()
	d := m - p
	over := enabled && d.x * d.x + d.y * d.y < 14 * 14
	held := enabled && holding(l, .Handle, id, over)
	if over do l.hover = id
	R: f32 = held || over ? 8 : 6
	ring(p, R, 1.5, col)
	line(p - {R + 4, 0}, p - {R - 3, 0}, 1.5, col)
	line(p + {R - 3, 0}, p + {R + 4, 0}, 1.5, col)
	line(p - {0, R + 4}, p - {0, R - 3}, 1.5, col)
	line(p + {0, R - 3}, p + {0, R + 4}, 1.5, col)
	if held do disc(p, 2.5, col)
	return held ? mouse_moved() : {}, held
}

// big_reading: a large number with its label, as on the airway panel.
big_reading :: proc(x, y: f32, label, value, unit: string, col: Color) {
	disc({x + 4, y}, 3.5, col)
	text(label, x + 14, y, 11, INK)
	text(value, x, y + 34, 34, col)
	if unit != "" do text(unit, x + text_width(value, 34) + 6, y + 44, 11, col)
}

