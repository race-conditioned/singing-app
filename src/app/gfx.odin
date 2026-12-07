package app

// 2D drawing on SDL_Renderer: antialiased lines and shapes, and text in any size. Coordinates are logical pixels.

import "core:math"
import sdl "vendor:sdl3"
import tt "vendor:stb/truetype"

Vec :: [2]f32
Color :: [4]f32
Rect :: struct {x, y, w, h: f32}
Align :: enum {Left, Centre, Right}

ATLAS :: 2048

Glyph :: struct {
	x, y, w, h: f32, // in the atlas, px
	ox, oy:     f32, // from the pen on the baseline, px
	advance:    f32,
}
Glyph_Key :: struct {r: rune, px: i32, face: Face}

// Face: the plain sans of the whole app, or the engraver's serif (roman and bold) of printed music, used for note
// names and the large readings.
Face :: enum u8 {Sans, Serif, Serif_Bold}

Gfx :: struct {
	window:  ^sdl.Window,
	r:       ^sdl.Renderer,
	scale:   f32, // device pixels per logical pixel
	w, h:    f32,
	atlas:   ^sdl.Texture,
	fonts:   [4]tt.fontinfo, // 0 sans, 1 fills in what any other lacks, 2 serif, 3 serif bold
	glyphs:  map[Glyph_Key]Glyph,
	pack:    [3]i32, // next x, y, row height
	verts:   [dynamic]sdl.Vertex,
	idx:     [dynamic]i32,
}

g: Gfx

gfx_init :: proc(title: cstring, w, h: i32, hidden := false) -> bool {
	flags := sdl.WindowFlags{.RESIZABLE, .HIGH_PIXEL_DENSITY}
	if hidden do flags += {.HIDDEN}
	if !sdl.CreateWindowAndRenderer(title, w, h, flags, &g.window, &g.r) do return false
	sdl.SetRenderVSync(g.r, 1)
	sdl.SetRenderDrawBlendMode(g.r, sdl.BLENDMODE_BLEND)
	g.atlas = sdl.CreateTexture(g.r, .RGBA32, .STATIC, ATLAS, ATLAS)
	sdl.SetTextureBlendMode(g.atlas, sdl.BLENDMODE_BLEND)
	white: [8 * 8 * 4]u8 = 255
	sdl.UpdateTexture(g.atlas, &sdl.Rect{0, 0, 8, 8}, &white, 8 * 4)
	g.pack = {10, 0, 10}
	@(static, rodata) noto := #load("../../assets/NotoSans-Regular.ttf")
	@(static, rodata) dejavu := #load("../../assets/DejaVuSans.ttf")
	@(static, rodata) serif := #load("../../assets/C059-Roman.otf")
	@(static, rodata) serif_bold := #load("../../assets/C059-Bold.otf")
	ok := bool(tt.InitFont(&g.fonts[0], raw_data(noto), 0)) && bool(tt.InitFont(&g.fonts[1], raw_data(dejavu), 0))
	return ok && bool(tt.InitFont(&g.fonts[2], raw_data(serif), tt.GetFontOffsetForIndex(raw_data(serif), 0))) && bool(tt.InitFont(&g.fonts[3], raw_data(serif_bold), tt.GetFontOffsetForIndex(raw_data(serif_bold), 0)))
}

frame_begin :: proc() {
	g.scale = max(sdl.GetWindowDisplayScale(g.window), 1)
	pw, ph: i32
	sdl.GetCurrentRenderOutputSize(g.r, &pw, &ph)
	g.w, g.h = f32(pw) / g.scale, f32(ph) / g.scale
	sdl.SetRenderScale(g.r, g.scale, g.scale)
	sdl.SetRenderDrawColor(g.r, 17, 22, 35, 255)
	sdl.RenderClear(g.r)
}

flush :: proc() {
	if len(g.idx) > 0 do sdl.RenderGeometry(g.r, g.atlas, raw_data(g.verts), i32(len(g.verts)), raw_data(g.idx), i32(len(g.idx)))
	clear(&g.verts)
	clear(&g.idx)
}

clip :: proc(r: Rect) {
	flush()
	sdl.SetRenderClipRect(g.r, &sdl.Rect{i32(r.x), i32(r.y), i32(r.w), i32(r.h)})
}
unclip :: proc() {
	flush()
	sdl.SetRenderClipRect(g.r, nil)
}

@(private = "file")
vert :: proc(p: Vec, c: Color, uv := Vec{4, 4}) {
	append(&g.verts, sdl.Vertex{{p.x, p.y}, sdl.FColor(c), {uv.x / ATLAS, uv.y / ATLAS}})
}
@(private = "file")
quad_idx :: proc() {
	b := i32(len(g.verts))
	append(&g.idx, b, b + 1, b + 2, b, b + 2, b + 3)
}

fill :: proc(r: Rect, c: Color) {
	quad_idx()
	vert({r.x, r.y}, c);vert({r.x + r.w, r.y}, c);vert({r.x + r.w, r.y + r.h}, c);vert({r.x, r.y + r.h}, c)
}

// quad: a filled four-sided shape, corners in order.
quad :: proc(a, b, c, d: Vec, col: Color) {
	quad_idx()
	vert(a, col);vert(b, col);vert(c, col);vert(d, col)
}

border :: proc(r: Rect, c: Color) {
	fill({r.x, r.y, r.w, 1}, c);fill({r.x, r.y + r.h - 1, r.w, 1}, c)
	fill({r.x, r.y + 1, 1, r.h - 2}, c);fill({r.x + r.w - 1, r.y + 1, 1, r.h - 2}, c)
}

line :: proc(a, b: Vec, width: f32, c: Color) {
	d := b - a
	l := math.sqrt(d.x * d.x + d.y * d.y)
	if l < 1e-4 do return
	n := Vec{-d.y, d.x} / l
	px := 1 / g.scale
	core := max(width - px, 0) / 2
	edge := core + px
	clear_c := Color{c.r, c.g, c.b, 0}
	strip :: proc(a, b, n: Vec, o0, o1: f32, c0, c1: Color) {
		quad_idx()
		vert(a + n * o0, c0);vert(b + n * o0, c0);vert(b + n * o1, c1);vert(a + n * o1, c1)
	}
	strip(a, b, n, -edge, -core, clear_c, c)
	if core > 0 do strip(a, b, n, -core, core, c, c)
	strip(a, b, n, core, edge, c, clear_c)
}

dashed :: proc(a, b: Vec, width: f32, c: Color, on: f32 = 6, off: f32 = 5) {
	d := b - a
	l := math.sqrt(d.x * d.x + d.y * d.y)
	for t: f32 = 0; t < l; t += on + off do line(a + d * (t / l), a + d * (min(t + on, l) / l), width, c)
}

disc :: proc(p: Vec, radius: f32, c: Color) {
	N :: 20
	px := 1 / g.scale
	b := i32(len(g.verts))
	vert(p, c)
	for i in 0 ..< N {
		s, co := math.sincos(f32(i) * math.TAU / N)
		vert(p + {co, s} * max(radius - px / 2, 0), c)
		vert(p + {co, s} * (radius + px / 2), {c.r, c.g, c.b, 0})
	}
	for i in i32(0) ..< N {
		i0, i1 := b + 1 + 2 * i, b + 1 + 2 * ((i + 1) % N)
		append(&g.idx, b, i0, i1, i0, i0 + 1, i1 + 1, i0, i1 + 1, i1)
	}
}

ring :: proc(p: Vec, radius, width: f32, c: Color) {
	N :: 28
	for i in 0 ..< N {
		s0, c0 := math.sincos(f32(i) * math.TAU / N)
		s1, c1 := math.sincos(f32(i + 1) * math.TAU / N)
		line(p + {c0, s0} * radius, p + {c1, s1} * radius, width, c)
	}
}

@(private = "file")
glyph :: proc(r: rune, px: i32, face := Face.Sans) -> Glyph {
	key := Glyph_Key{r, px, face}
	if v, ok := g.glyphs[key]; ok do return v
	font := &g.fonts[face == .Sans ? 0 : face == .Serif ? 2 : 3]
	if tt.FindGlyphIndex(font, r) == 0 do font = &g.fonts[tt.FindGlyphIndex(&g.fonts[0], r) != 0 ? 0 : 1]
	s := tt.ScaleForMappingEmToPixels(font, f32(px))
	adv, lsb, x0, y0, x1, y1: i32
	tt.GetCodepointHMetrics(font, r, &adv, &lsb)
	tt.GetCodepointBitmapBox(font, r, s, s, &x0, &y0, &x1, &y1)
	w, h := x1 - x0, y1 - y0
	out := Glyph{ox = f32(x0), oy = f32(y0), advance = f32(adv) * s, w = f32(w), h = f32(h)}
	if w > 0 && h > 0 {
		if g.pack.x + w + 1 > ATLAS do g.pack = {0, g.pack.y + g.pack.z + 1, 0}
		if g.pack.y + h + 1 > ATLAS { 	// full (many window scales): start again
			flush()
			clear(&g.glyphs)
			g.pack = {10, 0, 10}
		}
		gray := make([]u8, w * h, context.temp_allocator)
		rgba := make([][4]u8, w * h, context.temp_allocator)
		tt.MakeCodepointBitmap(font, raw_data(gray), w, h, w, s, s, r)
		for v, i in gray do rgba[i] = {255, 255, 255, v}
		sdl.UpdateTexture(g.atlas, &sdl.Rect{g.pack.x, g.pack.y, w, h}, raw_data(rgba), w * 4)
		out.x, out.y = f32(g.pack.x), f32(g.pack.y)
		g.pack.x += w + 1
		g.pack.z = max(g.pack.z, h)
	}
	g.glyphs[key] = out
	return out
}

text_width :: proc(s: string, size: f32, face := Face.Sans) -> (w: f32) {
	px := i32(math.round(size * g.scale))
	for r in s do w += glyph(r, px, face).advance
	return w / g.scale
}

// text: y is the middle of the line.
text :: proc(s: string, x, y, size: f32, c: Color, align := Align.Left, face := Face.Sans) {
	px := i32(math.round(size * g.scale))
	pen := x * g.scale
	switch align {
	case .Left:
	case .Centre: pen -= text_width(s, size, face) * g.scale / 2
	case .Right: pen -= text_width(s, size, face) * g.scale
	}
	base := math.round((y + size * 0.36) * g.scale)
	for r in s {
		q := glyph(r, px, face)
		if q.w > 0 {
			x0, y0 := math.round(pen + q.ox) / g.scale, (base + q.oy) / g.scale
			x1, y1 := x0 + q.w / g.scale, y0 + q.h / g.scale
			quad_idx()
			vert({x0, y0}, c, {q.x, q.y});vert({x1, y0}, c, {q.x + q.w, q.y})
			vert({x1, y1}, c, {q.x + q.w, q.y + q.h});vert({x0, y1}, c, {q.x, q.y + q.h})
		}
		pen += q.advance
	}
}
