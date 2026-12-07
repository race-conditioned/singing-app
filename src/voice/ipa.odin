package voice

import "core:math"

// The IPA vowel chart: every vowel symbol with a mouth shape that makes it on this model. The ten English vowels
// are the VOWELS presets (fitted to Peterson & Barney); the rest were fitted by `voicedemo --ipa` to textbook
// formants for men, with the lips held to the symbol's rounding so the fit couldn't swap lips for tongue. Open
// front a and ɶ fall short: this tract's F1 tops out near 700 Hz with the tongue that low.

IPA_Vowel :: struct {
	sym:  string,
	eg:   string, // a word with it
	kind: string, // height, backness, rounding
	g:    Gesture,
}

IPA := [?]IPA_Vowel {
	{"i", "see", "front close", {tongue_pos = 0.75, tongue_height = 1.00, tongue_root = 0.19, jaw = 0.01, lip_open = 0.97, lip_round = 0.08}},
	{"y", "French tu", "front close, rounded", {tongue_pos = 0.88, tongue_height = 0.97, tongue_root = 0.10, jaw = 0.04, lip_open = 0.12, lip_round = 0.67}},
	{"ɪ", "sit", "near-close front", {tongue_pos = 0.79, tongue_height = 0.97, tongue_root = 0.00, jaw = 0.29, lip_open = 0.51, lip_round = 0.01}},
	{"ʏ", "German Hütte", "near-close front, rounded", {tongue_pos = 0.82, tongue_height = 0.90, tongue_root = -0.24, jaw = 0.23, lip_open = 0.16, lip_round = 0.65}},
	{"e", "French été", "close-mid front", {tongue_pos = 0.73, tongue_height = 0.92, tongue_root = 0.02, jaw = 0.12, lip_open = 1.00, lip_round = 0.03}},
	{"ø", "French peu", "close-mid front, rounded", {tongue_pos = 0.79, tongue_height = 0.74, tongue_root = 0.03, jaw = 0.03, lip_open = 0.22, lip_round = 0.56}},
	{"ɛ", "bed", "open-mid front", {tongue_pos = 0.76, tongue_height = 0.86, tongue_root = -0.08, jaw = 0.75, lip_open = 0.98, lip_round = 0.01}},
	{"œ", "French cœur", "open-mid front, rounded", {tongue_pos = 0.67, tongue_height = 0.70, tongue_root = -0.35, jaw = 0.91, lip_open = 0.59, lip_round = 0.59}},
	{"æ", "cat", "near-open front", {tongue_pos = 0.67, tongue_height = 0.73, tongue_root = -0.81, jaw = 1.00, lip_open = 1.00, lip_round = 0.00}},
	{"a", "French patte", "open front", {tongue_pos = -0.30, tongue_height = 0.00, tongue_root = -0.48, jaw = 1.00, lip_open = 1.00, lip_round = 0.00}},
	{"ɶ", "Swedish (rare)", "open front, rounded", {tongue_pos = -0.45, tongue_height = 0.00, tongue_root = -1.00, jaw = 0.99, lip_open = 0.60, lip_round = 0.55}},
	{"ɨ", "Russian ты", "close central", {tongue_pos = 0.54, tongue_height = 0.98, tongue_root = -0.09, jaw = 0.00, lip_open = 0.35, lip_round = 0.07}},
	{"ʉ", "Australian goose", "close central, rounded", {tongue_pos = 0.83, tongue_height = 0.88, tongue_root = -0.01, jaw = 0.18, lip_open = 0.06, lip_round = 0.79}},
	{"ɘ", "(between)", "close-mid central", {tongue_pos = 0.47, tongue_height = 1.00, tongue_root = 0.01, jaw = 0.32, lip_open = 0.39, lip_round = 0.02}},
	{"ɵ", "Swedish full", "close-mid central, rounded", {tongue_pos = 0.63, tongue_height = 0.84, tongue_root = -0.03, jaw = 0.53, lip_open = 0.18, lip_round = 0.67}},
	{"ə", "about", "mid central", {tongue_pos = 0.2, tongue_height = 0.3, jaw = 0.3, lip_open = 0.45}},
	{"ɜ", "British nurse", "open-mid central", {tongue_pos = 0.43, tongue_height = 0.57, tongue_root = -0.02, jaw = 0.48, lip_open = 0.35, lip_round = 0.06}},
	{"ɞ", "(rare)", "open-mid central, rounded", {tongue_pos = -1.00, tongue_height = 0.49, tongue_root = 0.47, jaw = 0.50, lip_open = 0.53, lip_round = 0.67}},
	{"ɐ", "German Butter", "near-open central", {tongue_pos = -0.74, tongue_height = 0.00, tongue_root = 0.08, jaw = 1.00, lip_open = 0.67, lip_round = 0.05}},
	{"ɯ", "Japanese u", "close back, unrounded", {tongue_pos = 0.33, tongue_height = 1.00, tongue_root = -0.20, jaw = 0.00, lip_open = 0.35, lip_round = 0.08}},
	{"u", "goose", "close back, rounded", {tongue_pos = 0.55, tongue_height = 0.95, tongue_root = 0.16, jaw = 0.02, lip_open = 0.10, lip_round = 0.97}},
	{"ʊ", "foot", "near-close back, rounded", {tongue_pos = -1.00, tongue_height = 0.80, tongue_root = 0.04, jaw = 0.56, lip_open = 0.12, lip_round = 0.67}},
	{"ɤ", "Korean 어", "close-mid back, unrounded", {tongue_pos = 0.16, tongue_height = 1.00, tongue_root = -0.64, jaw = 0.23, lip_open = 0.35, lip_round = 0.08}},
	{"o", "French beau", "close-mid back, rounded", {tongue_pos = -0.82, tongue_height = 0.97, tongue_root = -0.00, jaw = 0.16, lip_open = 0.21, lip_round = 1.00}},
	{"ʌ", "cup", "open-mid back, unrounded", {tongue_pos = -1.00, tongue_height = 0.34, tongue_root = 0.05, jaw = 0.82, lip_open = 1.00, lip_round = 0.59}},
	{"ɔ", "thought", "open-mid back, rounded", {tongue_pos = -1.00, tongue_height = 0.96, tongue_root = -0.06, jaw = 0.05, lip_open = 0.63, lip_round = 0.42}},
	{"ɑ", "father", "open back, unrounded", {tongue_pos = -1.00, tongue_height = 0.99, tongue_root = -0.32, jaw = 0.79, lip_open = 1.00, lip_round = 0.03}},
	{"ɒ", "British lot", "open back, rounded", {tongue_pos = -1.00, tongue_height = 1.00, tongue_root = -0.85, jaw = 0.66, lip_open = 0.60, lip_round = 0.55}},
}

// nearest_vowel: which of the vowels (their formants on this body in `hz`) is closest to `f`, and the runner-up
// with how far along the way to it `f` is (0 at the nearest, 0.5 halfway).
nearest_vowel :: proc(hz: [][3]f64, f: [3]f64) -> (best, second: int, toward: f64) {
	W := [3]f64{1, 1, 0.25}
	d := make([]f64, len(hz), context.temp_allocator)
	best, second = -1, -1
	for h, i in hz {
		for k in 0 ..< 3 do if h[k] > 0 && f[k] > 0 do d[i] += W[k] * sq(math.ln(f[k] / h[k]))
		if best < 0 || d[i] < d[best] {second = best; best = i} else if second < 0 || d[i] < d[second] do second = i
	}
	if best < 0 || second < 0 do return
	a, b := math.sqrt(d[best]), math.sqrt(d[second])
	toward = a / max(a + b, 1e-9)
	return
}
