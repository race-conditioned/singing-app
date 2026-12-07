package app

// A scrolling spectrogram. Levels are kept per bin, so the axis, floor and size can change without losing the history.

import "../dsp"
import "core:math"
import sdl "vendor:sdl3"

COLS :: 2048 // 20 s
F_LOW :: 60
DB_LOW :: -140

Axis :: struct {
	linear: bool,
	top:    f32,
}

// axis_t: 0 at the bottom, 1 at the top.
axis_t :: proc(a: Axis, f: f32) -> f32 {
	return f / a.top if a.linear else math.ln(max(f, 1) / F_LOW) / math.ln(a.top / F_LOW)
}
axis_f :: proc(a: Axis, t: f32) -> f32 {
	return t * a.top if a.linear else F_LOW * math.pow(a.top / F_LOW, t)
}

Spectrogram :: struct {
	levels: [COLS][dsp.BINS]u8, // 0 = DB_LOW, 255 = 0 dB
	frames: [COLS]dsp.Frame,
	count:  int, // columns ever added
	tex:    ^sdl.Texture,
	rows:   i32,
	axis:   Axis,
	floor:  f32,
	span:   f32, // dB from black to white
	drawn:  int, // columns already in tex
	pixels: [dynamic][4]u8,
}

spec_add :: proc(s: ^Spectrogram, db: []f32, f: dsp.Frame) {
	c := s.count % COLS
	for v, i in db do s.levels[c][i] = u8(clamp((v - DB_LOW) * 255 / -DB_LOW, 0, 255))
	s.frames[c] = f
	s.count += 1
}

heat :: proc(t: f32) -> [4]u8 {
	Stop :: struct {t: f32, c: [3]f32}
	@(static, rodata) stops := [?]Stop{{0, {10, 12, 16}}, {.25, {38, 24, 82}}, {.45, {118, 32, 104}}, {.65, {214, 72, 52}}, {.85, {250, 172, 44}}, {1, {255, 246, 205}}}
	j := 0
	for j < len(stops) - 2 && t > stops[j + 1].t do j += 1
	a, b := stops[j], stops[j + 1]
	c := a.c + (b.c - a.c) * ((t - a.t) / (b.t - a.t))
	return {u8(c.r), u8(c.g), u8(c.b), 255}
}

// spec_draw: the newest column at the right edge, one logical pixel each.
spec_draw :: proc(s: ^Spectrogram, r: Rect, axis: Axis, floor: f32, span: f32 = 75) {
	rows := i32(r.h * g.scale)
	if rows < 1 do return
	if s.tex == nil || s.rows != rows || s.axis != axis || s.floor != floor || s.span != span {
		if s.rows != rows || s.tex == nil {
			if s.tex != nil do sdl.DestroyTexture(s.tex)
			s.tex = sdl.CreateTexture(g.r, .RGBA32, .STATIC, COLS, rows)
			sdl.SetTextureScaleMode(s.tex, .LINEAR)
		}
		s.rows, s.axis, s.floor, s.span, s.drawn = rows, axis, floor, span, 0
	}
	first := max(s.drawn, s.count - COLS)
	if first < s.count {
		lut: [256][4]u8
		for &c, i in lut do c = heat(clamp((f32(i) * -DB_LOW / 255 + DB_LOW - floor) / span, 0, 1))
		lo := make([][2]int, rows, context.temp_allocator)
		for &b, y in lo {
			b[0] = clamp(int(axis_f(axis, f32(int(rows) - y - 1) / f32(rows)) / dsp.BIN_HZ), 1, dsp.BINS - 1)
			b[1] = clamp(int(math.ceil(axis_f(axis, f32(int(rows) - y) / f32(rows)) / dsp.BIN_HZ)), b[0], dsp.BINS - 1)
		}
		resize(&s.pixels, int(rows))
		for n in first ..< s.count {
			c := n % COLS
			for &p, y in s.pixels {
				m: u8
				for b in lo[y][0] ..= lo[y][1] do m = max(m, s.levels[c][b])
				p = lut[m]
			}
			sdl.UpdateTexture(s.tex, &sdl.Rect{i32(c), 0, 1, rows}, raw_data(s.pixels), 4)
		}
		s.drawn = s.count
	}
	flush()
	shown := min(int(r.w), COLS, s.count)
	x := r.x + r.w - f32(shown)
	for n := s.count - shown; n < s.count; {
		c := n % COLS
		run := min(COLS - c, s.count - n)
		sdl.RenderTexture(g.r, s.tex, &sdl.FRect{f32(c), 0, f32(run), f32(rows)}, &sdl.FRect{x, r.y, f32(run), r.h})
		x += f32(run)
		n += run
	}
	x = r.x + r.w - f32(shown)
	for n in s.count - shown ..< s.count {
		f := &s.frames[n % COLS]
		if f.voiced do for v, k in f.forms {
			if v > 0 && v < axis.top do fill({x, r.y + r.h * (1 - axis_t(axis, v)) - 1.25, 1, 2.5}, FCOL[k])
		}
		x += 1
	}
}
