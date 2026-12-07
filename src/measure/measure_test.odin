package measure

import "../dsp"
import "core:math"
import "core:testing"

@(private = "file")
hop :: proc(midi: f32, h1, h2: f32, voiced := true) -> (k: Hop) {
	k.voiced, k.midi, k.level = voiced, midi, -20
	k.harm = {h1, h2, -10, -12, -14, -30, -30, -30}
	k.band, k.clear, k.sub = -9, 50, -40
	return
}

near :: proc(t: ^testing.T, got, want, within: f32, what: string, loc := #caller_location) {
	testing.expectf(t, abs(got - want) <= within, "%s: got %.2f, want %.2f (within %.2f)", what, got, want, within, loc = loc)
}

// A note carries on through a short gap, a note under a quarter of a second is not a note, and a new pitch is a new note.
@(test)
notes_are_split_on_pitch_and_gaps :: proc(t: ^testing.T) {
	h: [dynamic]Hop
	defer delete(h)
	for _ in 0 ..< 40 do append(&h, hop(62, -15, 0))
	for _ in 0 ..< 3 do append(&h, hop(0, 0, 0, false)) // a consonant
	for _ in 0 ..< 30 do append(&h, hop(62.2, -15, 0))
	for _ in 0 ..< 10 do append(&h, hop(0, 0, 0, false))
	for _ in 0 ..< 20 do append(&h, hop(67, -15, 0)) // 0.2 s: too short
	for _ in 0 ..< 10 do append(&h, hop(0, 0, 0, false))
	for _ in 0 ..< 30 do append(&h, hop(69.3, -8, 0))
	out: [dynamic]Note
	defer delete(out)
	held_notes(h[:], &out)
	testing.expect_value(t, len(out), 2)
	if len(out) != 2 do return
	testing.expect_value(t, out[0].midi, 62)
	testing.expect_value(t, out[0].a, 0)
	testing.expect_value(t, out[0].b, 73)
	near(t, out[0].secs, 0.73, 0.001, "length")
	testing.expect_value(t, out[1].midi, 69)
	near(t, out[1].depth, 8, 0.01, "closure of the second note")
	// A song is read with longer gaps allowed: two runs on one pitch, 8 hops apart, are one note there and two here.
	clear(&h)
	for _ in 0 ..< 40 do append(&h, hop(64, -10, 0))
	for _ in 0 ..< 8 do append(&h, hop(0, 0, 0, false))
	for _ in 0 ..< 40 do append(&h, hop(64, -10, 0))
	clear(&out)
	held_notes(h[:], &out)
	testing.expect_value(t, len(out), 2)
	clear(&out)
	held_notes(h[:], &out, 30, 10)
	testing.expect_value(t, len(out), 1)
	if len(out) == 1 do testing.expect_value(t, out[0].b, 88)
}

// Closure is read once the note has arrived; how it arrived is kept apart.
@(test)
closure_and_arrival :: proc(t: ^testing.T) {
	h: [dynamic]Hop
	defer delete(h)
	for _ in 0 ..< 30 do append(&h, hop(62, -5, 0)) // arrives light
	for _ in 0 ..< 90 do append(&h, hop(62, -18, 0)) // then closes
	n := read_note(h[:], 0, len(h), 62)
	near(t, n.depth, 18, 0.01, "closure")
	near(t, n.early, 5, 0.01, "arrival")
	near(t, n.full, -12, 0.01, "fullness: harmonics 3 to 5")
	near(t, n.band, -9, 0.01, "forward band")
	near(t, n.rough, 0, 0.001, "roughness")
	near(t, n.harm[0], -18, 0.01, "first harmonic")
}

// The share of a note with no clean pitch.
@(test)
rough_share :: proc(t: ^testing.T) {
	h: [dynamic]Hop
	defer delete(h)
	for i in 0 ..< 100 {
		k := hop(62, -10, 0)
		k.rough = i % 4 == 0
		append(&h, k)
	}
	n := read_note(h[:], 0, len(h), 62)
	near(t, n.rough, 0.25, 0.001, "rough share")
}

// A "note" with almost no first harmonic is the note an octave up with a rattle under it.
@(test)
rattle_is_read_an_octave_up :: proc(t: ^testing.T) {
	h: [dynamic]Hop
	defer delete(h)
	for _ in 0 ..< 60 {
		k := hop(55, 0, 0)
		k.harm = {-40, 0, -35, -6, -38, -12, -40, -20}
		append(&h, k)
	}
	n := read_note(h[:], 0, len(h), 55)
	testing.expect_value(t, n.midi, 67)
	near(t, n.harm[0], 0, 0.01, "the real first harmonic")
	near(t, n.harm[1], -6, 0.01, "the real second harmonic")
	near(t, n.depth, -6, 0.01, "closure after refolding")
	near(t, n.sub, -35, 0.01, "the rattle, against the real harmonics")
}

@(test)
band_share_of_a_flat_spectrum :: proc(t: ^testing.T) {
	db := make([]f32, dsp.BINS)
	defer delete(db)
	for &v in db do v = -60
	// 1.4 to 2.1 kHz is 700 Hz of the 7940 Hz counted
	near(t, band_share(db, 1400, 2100), 10 * math.log10(f32(700.0 / 7940.0)), 0.1, "share")
	for b in bin(1400) ..< bin(2100) do db[b] = -40
	testing.expect(t, band_share(db, 1400, 2100) > -1, "a band 20 dB over the rest is nearly all of it")
}

@(private = "file")
tone :: proc(f0: f32, amps: []f32, secs: f32) -> []f32 {
	x := make([]f32, int(secs * dsp.SR))
	for &v, i in x do for a, k in amps do v += a * f32(math.sin(2 * math.PI * f64(f0) * f64(k + 1) * f64(i) / dsp.SR))
	return x
}

// The level of one frequency over the middle of a signal, dB.
@(private = "file")
level_at :: proc(x: []f32, hz: f32) -> f32 {
	re, im: f64
	a, b := len(x) / 4, 3 * len(x) / 4
	for i in a ..< b {
		w := 0.5 - 0.5 * math.cos(2 * math.PI * f64(i - a) / f64(b - a))
		p := 2 * math.PI * f64(hz) * f64(i) / dsp.SR
		re += f64(x[i]) * w * math.cos(p)
		im += f64(x[i]) * w * math.sin(p)
	}
	return f32(10 * math.log10(re * re + im * im + 1e-30))
}

// The reshaping filter moves each harmonic by the amount asked and leaves the rest alone.
@(test)
reshape_moves_each_harmonic :: proc(t: ^testing.T) {
	f0: f32 = 220
	x := tone(f0, {0.1, 0.1, 0.1, 0.1, 0.1}, 2)
	defer delete(x)
	gains := [HARM]f32{6, 0, -12, 3, 0, 0, 0, 0}
	y := reshape(x, f0, gains)
	defer delete(y)
	for k in 0 ..< 5 {
		hz := f0 * f32(k + 1)
		near(t, level_at(y, hz) - level_at(x, hz), gains[k], 0.6, "change at a harmonic")
	}
	same := reshape(x, f0, {})
	defer delete(same)
	worst: f32
	for i in len(x) / 4 ..< 3 * len(x) / 4 do worst = max(worst, abs(same[i] - x[i]))
	testing.expectf(t, worst < 0.002, "no gain should leave the sound as it was: worst difference %.4f", worst)
}

// A sung note, through the analyser, read as a hop: the pitch, and the second harmonic over the first.
@(test)
a_hop_from_real_analysis :: proc(t: ^testing.T) {
	f0: f32 = 293.66 // D4
	x := tone(f0, {0.02, 0.2, 0.06, 0.03}, 0.6) // first harmonic 20 dB under the second
	defer delete(x)
	a := new(dsp.Analyser)
	defer free(a)
	dsp.init(a)
	q := new(dsp.Quality)
	defer free(q)
	dsp.quality_init(q)
	k: Hop
	for at := 0; at + dsp.FFT_N <= len(x); at += dsp.HOP {
		recent := x[at:][:dsp.FFT_N]
		k = read_hop(q, dsp.analyse(a, recent), a.db[:], recent, 0)
	}
	testing.expect(t, k.voiced, "a steady tone is voiced")
	testing.expect(t, !k.rough, "and not rough")
	near(t, k.midi, 62, 0.1, "pitch")
	near(t, k.harm[1] - k.harm[0], 20, 1.0, "closure")
	testing.expect(t, k.sub < -30, "no tone between the harmonics")
}

@(test)
pitch_stats_by_note :: proc(t: ^testing.T) {
	all := []Note{{midi = 62, secs = 1, depth = 10, full = -8, clear = 50}, {midi = 62, secs = 2, depth = 2, full = -6, clear = 40}, {midi = 62, secs = 1, depth = 14, full = -10, clear = 60}, {midi = 67, secs = 3, depth = 20}}
	st := pitch_stats(all)
	testing.expect_value(t, st[62].n, 3)
	near(t, st[62].secs, 4, 0.001, "seconds on D4")
	near(t, st[62].belted, 2, 0.001, "seconds of it with closure over 3 dB")
	near(t, st[62].depth, 10, 0.001, "middle closure")
	testing.expect_value(t, st[67].n, 1)
	testing.expect_value(t, st[60].n, 0)
}

@(private = "file")
band_level :: proc(x: []f32, lo, hi: f32) -> f32 {
	s: f64
	for hz := lo; hz <= hi; hz += 25 do s += math.pow(10, f64(level_at(x, hz)) / 10)
	return f32(10 * math.log10(s + 1e-30))
}

// Each ear-training change takes down the thing it names, leaves the others, and keeps the loudness.
@(test)
worsen_changes_one_thing :: proc(t: ^testing.T) {
	f0: f32 = 293.66
	amps: [12]f32
	for &a in amps do a = 0.03
	x := tone(f0, amps[:], 1.5)
	defer delete(x)
	rms :: proc(x: []f32) -> f32 {
		s: f64
		for v in x do s += f64(v) * f64(v)
		return f32(10 * math.log10(s / f64(len(x))))
	}
	h :: proc(x: []f32, f0: f32, k: int) -> f32 {return level_at(x, f0 * f32(k))}
	{
		y := worsen(x, f0, .Weight, 10)
		defer delete(y)
		near(t, rms(y), rms(x), 0.1, "loudness after Weight")
		near(t, (h(y, f0, 1) - h(y, f0, 2)) - (h(x, f0, 1) - h(x, f0, 2)), 10, 1, "first harmonic against the second")
		near(t, h(y, f0, 5) - h(y, f0, 2), h(x, f0, 5) - h(x, f0, 2), 0.5, "the rest is left alone")
	}
	{
		y := worsen(x, f0, .Body, 10)
		defer delete(y)
		near(t, (h(y, f0, 3) - h(y, f0, 2)) - (h(x, f0, 3) - h(x, f0, 2)), -10, 1, "third harmonic")
		near(t, h(y, f0, 5) - h(y, f0, 2), h(x, f0, 5) - h(x, f0, 2), 0.5, "fifth harmonic untouched")
	}
	{
		y := worsen(x, f0, .Brightness, 10)
		defer delete(y)
		near(t, (h(y, f0, 6) - h(y, f0, 2)) - (h(x, f0, 6) - h(x, f0, 2)), -10, 1, "a harmonic at 1.76 kHz")
		near(t, h(y, f0, 3) - h(y, f0, 2), h(x, f0, 3) - h(x, f0, 2), 0.5, "body untouched")
		near(t, h(y, f0, 10) - h(y, f0, 2), h(x, f0, 10) - h(x, f0, 2), 0.5, "edge untouched")
	}
	{
		y := worsen(x, f0, .Edge, 10)
		defer delete(y)
		near(t, (h(y, f0, 10) - h(y, f0, 2)) - (h(x, f0, 10) - h(x, f0, 2)), -10, 1, "a harmonic at 2.9 kHz")
		near(t, h(y, f0, 6) - h(y, f0, 2), h(x, f0, 6) - h(x, f0, 2), 0.5, "brightness untouched")
	}
	{
		y := worsen(x, f0, .Clean, 12)
		defer delete(y)
		near(t, rms(y), rms(x), 0.1, "loudness after Clean")
		// between two harmonics there was nothing; now there is breath
		gap_before, gap_after := band_level(x, 1.4 * f0, 1.6 * f0), band_level(y, 1.4 * f0, 1.6 * f0)
		testing.expectf(t, gap_after > gap_before + 20, "noise between the harmonics: %.0f dB before, %.0f after", gap_before, gap_after)
		near(t, h(y, f0, 3) - h(y, f0, 2), h(x, f0, 3) - h(x, f0, 2), 1, "the harmonics keep their balance")
	}
}
