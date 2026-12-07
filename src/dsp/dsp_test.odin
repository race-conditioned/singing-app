package dsp

import "core:fmt"
import "core:math"
import "core:testing"

cents :: proc(a, b: f32) -> f32 {return 1200 * math.log2(a / b)}

@(private = "file")
run :: proc(x: []f32) -> (f: Frame) {
	a := new(Analyser)
	defer free(a)
	init(a)
	for at := 0; at + FFT_N <= len(x); at += HOP do f = analyse(a, x[at:][:FFT_N])
	return
}

@(test)
normal_voices :: proc(t: ^testing.T) {
	x := make([]f32, FFT_N + 8 * HOP)
	defer delete(x)
	tracts := [][]f32{{300, 2300, 3000, 3500}, {700, 1200, 2600, 3300}, {380, 950, 2400, 3300}}
	for f0 in ([]f32{110, 147, 196, 262, 330, 392, 440, 523, 659, 800}) {
		for tract in tracts {
			amps: [24]f32
			for &a, k in amps do if f32(k + 1) * f0 < 5500 do a = 0.03 * vowel_gain(f32(k + 1) * f0, tract) / f32(k + 1)
			partials(x, f0, amps[:])
			f := run(x)
			testing.expectf(t, f.voiced && abs(cents(f.f0, f0)) < 10, "%v Hz, F1 %v: read %v", f0, tract[0], f.f0)
		}
	}
}

// H2 far louder than H1: plain YIN reads an octave high.
@(test)
octave_up_guard :: proc(t: ^testing.T) {
	x := make([]f32, FFT_N + 8 * HOP)
	defer delete(x)
	for f0 in ([]f32{130, 175, 220, 262, 330, 392}) {
		partials(x, f0, {0.04, 0.3, 0.03, 0.05})
		raw := yin(x[len(x) - YIN_N:], guard = false)
		testing.expectf(t, abs(cents(raw, 2 * f0)) < 20, "%v Hz: signal doesn't reproduce the bug (%v)", f0, raw)
		f := run(x)
		testing.expectf(t, abs(cents(f.f0, f0)) < 10, "%v Hz: read %v", f0, f.f0)
	}
}

// A faint subharmonic under the note: YIN with the first guard reads an octave low.
@(test)
octave_down_guard :: proc(t: ^testing.T) {
	x := make([]f32, FFT_N + 8 * HOP)
	defer delete(x)
	for note in ([]f32{262, 330, 392, 440, 523}) {
		partials(x, note / 2, {0.025, 0.3, 0, 0.15, 0, 0.09, 0, 0.06})
		raw := yin(x[len(x) - YIN_N:])
		testing.expectf(t, abs(cents(raw, note / 2)) < 20, "%v Hz: signal doesn't reproduce the bug (%v)", note, raw)
		f := run(x)
		testing.expectf(t, abs(cents(f.f0, note)) < 10, "%v Hz: read %v", note, f.f0)
	}
}

@(test)
silence_and_noise_have_no_pitch :: proc(t: ^testing.T) {
	x := make([]f32, FFT_N)
	defer delete(x)
	testing.expect(t, !run(x).voiced)
	seed: u32 = 1
	for &v in x {
		seed ~= seed << 13;seed ~= seed >> 17;seed ~= seed << 5
		v = (f32(seed) / f32(max(u32)) - 0.5) * 0.3
	}
	testing.expect(t, !run(x).voiced)
}

@(test)
formants_low_and_high :: proc(t: ^testing.T) {
	x := make([]f32, FFT_N + 10 * HOP)
	defer delete(x)
	for tract in ([][]f32{{700, 1200, 2600, 3300}, {500, 1500, 2500, 3500}, {400, 2000, 2700, 3500}}) {
		for pitch in ([]proc(t: f64) -> f32{proc(t: f64) -> f32 {return 110}, proc(t: f64) -> f32 {return 262}, proc(t: f64) -> f32 {return 370}}) {
			vowel(x, pitch, tract)
			f := run(x)
			for k in 0 ..< 2 do testing.expectf(t, abs(f.forms[k] / tract[k] - 1) < 0.1, "%v Hz, F%v %v: read %v", pitch(0), k + 1, tract[k], f.forms[k])
		}
	}
}

// "I" on a high note: a quarter-second glide from "ah" to "ee", with vibrato.
@(test)
formants_follow_a_diphthong :: proc(t: ^testing.T) {
	x := make([]f32, SR)
	defer delete(x)
	at :: proc(t: f64) -> (f1, f2: f32) {
		u := f32(clamp((t - 0.35) / 0.25, 0, 1))
		return 720 - 340 * u, 1200 + 800 * u
	}
	phase: f64
	for &v, i in x {
		s := f64(i) / SR
		f0 := f32(330 * (1 + 0.02 * math.sin(s * 35)))
		phase += f64(f0) / SR
		f1, f2 := at(s)
		v = 0
		for k in 1 ..= 14 {
			v += 0.05 * vowel_gain(f32(k) * f0, {f1, f2, 2600, 3400}) / f32(k) * f32(math.sin(2 * math.PI * f64(k) * phase))
		}
	}
	a := new(Analyser)
	defer free(a)
	init(a)
	e1, e2: f32
	n := 0
	for end := FFT_N; end <= len(x); end += HOP {
		f := analyse(a, x[end - FFT_N:end])
		f1, f2 := at(f64(end - CENTRE - 2 * HOP) / SR)
		e1 += abs(f.forms[0] / f1 - 1)
		e2 += abs(f.forms[1] / f2 - 1)
		n += 1
	}
	e1, e2 = e1 / f32(n), e2 / f32(n)
	testing.expectf(t, e1 < 0.1 && e2 < 0.1, "mean error F1 %.0f%%, F2 %.0f%%", e1 * 100, e2 * 100)
}

@(test)
harmonics_and_alignment :: proc(t: ^testing.T) {
	x := make([]f32, FFT_N + 8 * HOP)
	defer delete(x)
	partials(x, 220, {0.1, 0.2, 0.02, 0.1})
	f := run(x)
	want := [4]f32{-6, 0, -20, -6}
	for w, k in want do testing.expectf(t, abs(f.harm[k] - w) < 1.5, "H%v: %v, want %v", k + 1, f.harm[k], w)

	testing.expect(t, alignment(830, 415) == Alignment{2, true, 0})
	testing.expect(t, alignment(620, 415) == Alignment{1, false, 0})
	testing.expect(t, alignment(200, 415) == Alignment{0, false, 0})
}

@(test)
quality_hears_noise_and_vibrato :: proc(t: ^testing.T) {
	q := new(Quality)
	defer free(q)
	quality_init(q)
	x := make([]f32, SR)
	defer delete(x)
	// clean on a low note and a high one: the same clearness; with noise, much less
	clear: [2]f32
	for f0, k in ([2]f32{147, 440}) {
		@(static) pitch: f32
		pitch = f0
		vowel(x, proc(t: f64) -> f32 {return pitch}, {700, 1150, 2600, 3300})
		clear[k] = quality(q, x[:FFT_N], f0).clear
	}
	testing.expect(t, clear[0] > 25 && clear[1] > 25 && abs(clear[0] - clear[1]) < 8, fmt.tprintf("clean: %v", clear))
	seed: u32 = 1
	for &v in x {
		seed = seed * 1664525 + 1013904223
		v += (f32(seed >> 8) / (1 << 24) - 0.5) * 0.02
	}
	noisy := quality(q, x[:FFT_N], 440).clear
	testing.expect(t, noisy < clear[1] - 6, fmt.tprintf("noisy %v against clean %v", noisy, clear[1]))

	m: [150]f32
	for &v, i in m do v = 60 + 0.5 * f32(math.sin(2 * math.PI * 5.5 * f64(i) / 100)) + 0.004 * f32(i)
	vb := vibrato(m[:])
	testing.expect(t, vb.ok && abs(vb.rate - 5.5) < 0.6 && abs(vb.extent - 50) < 8, fmt.tprintf("%v", vb))
	for &v, i in m do v = 60 + 0.004 * f32(i)
	testing.expect(t, !vibrato(m[:]).ok, "a straight note has no vibrato")
	// a note that is straight for two seconds, then blooms
	long: [350]f32
	for &v, i in long do v = 60 + (i > 200 ? 0.4 * f32(math.sin(2 * math.PI * 5 * f64(i) / 100)) : 0)
	vb = vibrato_best(long[:])
	testing.expect(t, vb.ok && abs(vb.rate - 5) < 0.6 && abs(vb.extent - 40) < 8 && vb.share > 0.3 && vb.share < 0.7, fmt.tprintf("bloom: %v", vb))
	for &v, i in long do v = 60 + 0.1 * f32(math.sin(2 * math.PI * 5 * f64(i) / 100))
	testing.expect(t, !vibrato_best(long[:]).ok, "a 10 cent wobble isn't vibrato")
}
