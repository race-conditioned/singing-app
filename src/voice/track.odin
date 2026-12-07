package voice

import "core:encoding/json"
import "core:math"
import "core:os"

// A performance: every dial and the pitch over time, recorded from the playground or written by hand. Played
// back, it's the same voice doing the same things, sample for sample.

Key :: struct {
	t:     f64, // seconds from the start
	pitch: f64, // Hz; 0 leaves pitch to the folds
	g:     Gesture,
}

Track :: struct {
	body: Body,
	keys: [dynamic]Key,
}

// at: the dials at time t, between the keys either side.
at :: proc(tr: ^Track, t: f64) -> (g: Gesture, pitch: f64) {
	k := tr.keys[:]
	if len(k) == 0 do return NEUTRAL, 0
	if t <= k[0].t do return k[0].g, k[0].pitch
	if t >= k[len(k) - 1].t do return k[len(k) - 1].g, k[len(k) - 1].pitch
	lo, hi := 0, len(k) - 1
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if k[mid].t <= t do lo = mid
		else do hi = mid
	}
	a, b := k[lo], k[hi]
	f := (t - a.t) / max(b.t - a.t, 1e-9)
	g = a.g
	lerp_gesture(&g, &b.g, f)
	// Pitch moves in log steps, and only glides between two sounding notes.
	switch {
	case a.pitch > 0 && b.pitch > 0: pitch = a.pitch * math.pow(b.pitch / a.pitch, f)
	case: pitch = f < 0.5 ? a.pitch : b.pitch
	}
	return
}

length :: proc(tr: ^Track) -> f64 {return len(tr.keys) > 0 ? tr.keys[len(tr.keys) - 1].t : 0}

save_track :: proc(tr: ^Track, path: string) -> bool {
	data, err := json.marshal(tr^, {pretty = true}, context.temp_allocator)
	if err != nil do return false
	return os.write_entire_file(path, data) == nil
}

load_track :: proc(tr: ^Track, path: string) -> bool {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return false
	return json.unmarshal(data, tr) == nil
}

// render_track: the whole performance, offline, with a second of tail.
render_track :: proc(tr: ^Track, allocator := context.allocator) -> []f32 {
	v := new(Voice, context.temp_allocator)
	g, _ := at(tr, 0)
	init(v, tr.body, g)
	n := int((length(tr) + 1) * RATE)
	out := make([]f32, n, allocator)
	BLOCK :: 120 // 2.5 ms
	for i := 0; i < n; i += BLOCK {
		v.target, v.pitch = at(tr, f64(i) / RATE)
		render(v, out[i:min(i + BLOCK, n)])
	}
	return out
}

// write_wav: 16-bit mono at RATE, normalised to -3 dBFS with 10 ms fades.
write_wav :: proc(path: string, x: []f32) -> bool {
	peak: f32
	for s in x do peak = max(peak, abs(s))
	gain := peak > 0 ? 0.7 / peak : 1
	fade := min(len(x) / 2, RATE / 100)
	data := make([]u8, 44 + 2 * len(x), context.temp_allocator)
	put :: proc(b: []u8, at: int, v: u32, n: int) {for i in 0 ..< n do b[at + i] = u8(v >> (8 * u32(i)))}
	copy(data[0:], "RIFF")
	put(data, 4, u32(36 + 2 * len(x)), 4)
	copy(data[8:], "WAVEfmt ")
	put(data, 16, 16, 4)
	put(data, 20, 1, 2) // PCM
	put(data, 22, 1, 2) // mono
	put(data, 24, RATE, 4)
	put(data, 28, RATE * 2, 4)
	put(data, 32, 2, 2)
	put(data, 34, 16, 2)
	copy(data[36:], "data")
	put(data, 40, u32(2 * len(x)), 4)
	for s, i in x {
		f := gain
		if i < fade do f *= f32(i) / f32(fade)
		if len(x) - 1 - i < fade do f *= f32(len(x) - 1 - i) / f32(fade)
		put(data, 44 + 2 * i, u32(u16(i16(clamp(s * f, -1, 1) * 32767))), 2)
	}
	return os.write_entire_file(path, data) == nil
}
