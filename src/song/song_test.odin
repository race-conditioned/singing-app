package song

import "../dsp"
import "core:math"
import "core:testing"

@(private = "file")
hz :: proc(m: f32) -> f32 {return 440 * math.pow(2, (m - 69) / 12)}

@(test)
notes_from_pitch :: proc(t: ^testing.T) {
	frames: [400]dsp.Frame
	for &f, i in frames {
		vibrato := 0.6 * math.sin(f32(i) * math.TAU / 18)
		f.level = -20
		switch {
		case i < 100: f.f0, f.voiced = hz(60 + vibrato), true // one long note with wide vibrato
		case i < 200: f.f0, f.voiced = hz(62), true // steps up with no gap
		case i < 220: // breath
		case i < 300: f.f0, f.voiced = hz(62), true // the same note again
		case i < 305: f.f0, f.voiced = hz(70), true // a blip
		case i >= 320: f.f0, f.voiced, f.level = hz(62), true, -70 // reverb
		}
	}
	notes := find_notes(frames[:])
	defer delete(notes)
	testing.expectf(t, len(notes) == 3, "%v", notes)
	if len(notes) != 3 do return
	for want, i in ([3]Note{{0, 100, 60}, {100, 200, 62}, {220, 300, 62}}) {
		n := notes[i]
		testing.expectf(t, abs(n.first - want.first) <= 8 && abs(n.last - want.last) <= 8 && abs(n.midi - want.midi) < 0.15, "%v, want %v", n, want)
	}
}

@(test)
words_are_trimmed :: proc(t: ^testing.T) {
	frames: [300]dsp.Frame
	for &f, i in frames do if i >= 10 && i < 90 || i >= 150 && i < 200 do f.voiced, f.level, f.f0 = true, -20, 200
	// "I" is stretched back over the silence and the end of "day"
	words := find_words(frames[:], "0.00\t0.60\tday\n0.60\t2.10\tI\n")
	defer {
		for w in words do delete(w.text)
		delete(words)
	}
	testing.expectf(t, len(words) == 2 && words[0] == Word{10, 90, "day"} && words[1] == Word{150, 200, "I"}, "%v", words)
	// "I" runs 4 frames past where it's said to end, before the h of "heard"
	for &f in frames do f = {}
	for run in ([][2]int{{70, 89}, {101, 126}}) do for k in run[0] ..< run[1] do frames[k] = {voiced = true, level = -20, f0 = 200}
	two := find_words(frames[:], "0.29\t0.85\tI\n0.85\t1.27\theard\n")
	defer {
		for w in two do delete(w.text)
		delete(two)
	}
	testing.expectf(t, len(two) == 2 && two[0] == Word{70, 89, "I"} && two[1] == Word{101, 126, "heard"}, "%v", two)
	free_all(context.temp_allocator)
}

@(test)
takes_are_compared :: proc(t: ^testing.T) {
	// the same glide sung slower and later matches; a vowel that doesn't move doesn't
	glide :: proc(out: []dsp.Frame, from, n: int, moves: f32) {
		for &f, i in out[from:][:n] {
			u := f32(i) / f32(n - 1) * moves
			f = {voiced = true, level = -20, f0 = 330, forms = {720 - 340 * u, 1200 + 800 * u, 2600}}
		}
	}
	a, b, c: [100]dsp.Frame
	glide(a[:], 10, 30, 1)
	glide(b[:], 40, 50, 1)
	glide(c[:], 40, 50, 0)
	ta, tb, tc := track(a[:]), track(b[:]), track(c[:])
	same, stuck := match(&tb, &ta, false), match(&tc, &ta, false)
	testing.expectf(t, same.vowel > 0.97 && same.pitch > 0.97, "%v", same)
	// holding "ah" and missing only the final glide costs something, and the advice is about the end
	late: [100]dsp.Frame
	for &f, i in late[10:60] {
		u := clamp((f32(i) - 42) / 7, 0, 1)
		f = {voiced = true, level = -20, f0 = 330, forms = {850 - 300 * u, 1350 + 450 * u, 2600}}
	}
	held := late
	for &f in held[10:60] do f.forms = {850, 1350, 2600}
	tl, th := track(late[:]), track(held[:])
	missed := match(&th, &tl, false)
	testing.expectf(t, missed.vowel < 0.92 && missed.off[2][0] > 0.12 && abs(missed.off[1][0]) < 0.03, "%v", missed)
	testing.expectf(t, stuck.vowel < 0.6 && stuck.off[2][0] > 0.3 && stuck.off[2][1] < -0.3, "%v", stuck)
}

// Two syllables and a closing consonant, sung back with the first vowel held three times as long, after a stray noise.
@(test)
sounds_are_found_in_a_take :: proc(t: ^testing.T) {
	say :: proc(out: []dsp.Frame, at: ^int, n: int, f1, f2, level: f32) {
		for &f in out[at^:][:n] do f = {voiced = level > -60, level = level, f0 = 294, forms = {f1, f2, 2600}}
		at^ += n
	}
	a, b: [260]dsp.Frame
	for &f in a do f.level = -80
	for &f in b do f.level = -80
	i, j := 0, 0
	say(a[:], &i, 25, 500, 850, -20);say(a[:], &i, 8, 0, 0, -70);say(a[:], &i, 40, 700, 1300, -20);say(a[:], &i, 12, 400, 1800, -20)
	say(b[:], &j, 8, 300, 2300, -24);say(b[:], &j, 6, 0, 0, -70)
	say(b[:], &j, 75, 500, 850, -30);say(b[:], &j, 12, 0, 0, -80);say(b[:], &j, 40, 700, 1300, -30);say(b[:], &j, 60, 400, 1800, -30)
	sounds := find_sounds(a[:i])
	defer delete(sounds)
	testing.expectf(t, len(sounds) == 2, "%v", sounds)
	found := find_in(a[:i], sounds, b[:j])
	defer delete(found)
	for &f, k in found {
		ref := track(a[sounds[k].first:sounds[k].last])
		m := match(&f.track, &ref, false)
		testing.expectf(t, m.vowel > 0.93, "sound %v at %v: %v", k, f.at, m)
	}
}
