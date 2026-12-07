package audio

import "core:testing"

@(test)
finds_the_delay :: proc(t: ^testing.T) {
	c := clicks()
	defer delete(c)
	mic := make([]f32, len(c))
	defer delete(mic)
	seed: u32 = 5
	noise :: proc(seed: ^u32) -> f32 {
		seed^ ~= seed^ << 13;seed^ ~= seed^ >> 17;seed^ ~= seed^ << 5
		return f32(seed^) / f32(max(u32)) - 0.5
	}
	for &v, i in mic do v = noise(&seed) * 0.02 + (f32(c[i - 4321][0]) / 32768 * 0.05 if i >= 4321 else 0)
	d, ok := find_delay(mic)
	testing.expectf(t, ok && abs(d - 4321) < 5, "%v %v", d, ok)
	for &v in mic do v = noise(&seed) * 0.02
	_, ok = find_delay(mic)
	testing.expect(t, !ok, "heard clicks in noise")
}
