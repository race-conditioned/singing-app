package measure

import "../dsp"
import "core:testing"

// A spectrum with the given harmonic levels (dB) at f0, over a floor.
@(private = "file")
voice_db :: proc(db: []f32, f0: f32, levels: []f32, floor: f32 = -90) {
	for &v in db do v = floor
	for l, k in levels {
		b := int(f32(k + 1) * f0 / dsp.BIN_HZ + 0.5)
		if b < len(db) do db[b] = l
	}
}

@(test)
qualities_read_weight_and_the_ringing_partner :: proc(t: ^testing.T) {
	db: [dsp.BINS]f32
	// F4: the second harmonic, the strongest, 7 over the first, the fifth (1746 Hz) 6 under the strongest
	voice_db(db[:], 349.2, {-27, -20, -30, -34, -26, -50, -48, -55})
	r := read_qualities(db[:], 349.2, 44)
	near(t, r[.Weight], 7, 0.1, "weight")
	near(t, r[.Ring], -6, 0.1, "ringing partner")
	near(t, r[.Depth], 10, 0.1, "built on the second harmonic: 10 over the third")
	testing.expect(t, r[.Air] < -40, "nothing above 4 kHz")
	near(t, r[.Clean], 44, 0.1, "clean is passed through")
	// the core on the third harmonic and a weak second: still a heavy voice, 15 over the first
	voice_db(db[:], 415, {-27, -24, -12, -30, -34})
	near(t, read_qualities(db[:], 415, 44)[.Weight], 15, 0.1, "weight follows the core to the third harmonic")
	// E5, the third harmonic (1.98 kHz) far the strongest: that is ring, and the weight is the second over the first
	voice_db(db[:], 659, {-16, -11, 0, -15})
	near(t, read_qualities(db[:], 659, 44)[.Weight], 5, 0.1, "a ringing harmonic is not weight")
	// the first harmonic strongest: light, below zero
	voice_db(db[:], 587, {-12, -20, -22, -30})
	near(t, read_qualities(db[:], 587, 44)[.Weight], -8, 0.1, "a voice that is mostly its first harmonic")
	// harmonics 5 and 6 (1746, 2095 Hz) are the 1.4 to 2.1 kHz band; 7 and 8 the upper middle
	testing.expect(t, r[.Brightness] > -8 && r[.Brightness] < -6, "brightness is the share of harmonic 5")
	testing.expect(t, r[.Upper_Middle] < -25, "little upper middle")
	testing.expect(t, r[.Edge] < -40, "no edge")
}

// The hole: a voice with a strong peak above 3 kHz and nothing from 2.1 to 3 kHz reads as edge without upper middle,
// and filling harmonics 7 and 8 raises the upper middle alone.
@(test)
a_hole_in_the_upper_middle_shows :: proc(t: ^testing.T) {
	a, b: [dsp.BINS]f32
	voice_db(a[:], 349.2, {-27, -20, -30, -34, -26, -60, -60, -60, -32, -60})
	voice_db(b[:], 349.2, {-27, -20, -30, -34, -26, -60, -32, -32, -32, -60})
	ra, rb := read_qualities(a[:], 349.2, 40), read_qualities(b[:], 349.2, 40)
	testing.expect(t, ra[.Edge] > ra[.Upper_Middle] + 15, "edge with a hole under it")
	testing.expect(t, rb[.Upper_Middle] > ra[.Upper_Middle] + 15, "filled in")
	near(t, rb[.Weight], ra[.Weight], 0.1, "weight unchanged")
	near(t, rb[.Ring], ra[.Ring], 0.1, "ring unchanged")
}

@(test)
open_and_closed_vowels :: proc(t: ^testing.T) {
	db: [dsp.BINS]f32
	voice_db(db[:], 294, {-30, -22, -20, -35}) // strongest at 882 Hz
	testing.expect(t, open_vowel(db[:], 294), "ah is open")
	voice_db(db[:], 294, {-20, -32, -40, -45}) // strongest at 294 Hz
	testing.expect(t, !open_vowel(db[:], 294), "ee is closed")
}

@(test)
a_singer_is_summarised_and_read_back :: proc(t: ^testing.T) {
	c: Collector
	h: [dsp.HARMONICS]f32
	h[1] = -3
	for i in 0 ..< 81 {
		r: Reading
		r[.Weight] = f32(i) / 2 // 0 to 40: quarter 10, middle 20, three quarters 30
		r[.Brightness] = -10
		collect(&c, 65, r, h)
	}
	for _ in 0 ..< 20 do collect(&c, 70, Reading{}, h) // too few to be a reference
	s := summarise(&c, "Someone")
	n, at, ok := singer_near(&s, 66)
	testing.expect(t, ok && at == 65, "the nearest pitch with enough readings")
	near(t, n.q[.Weight][0], 10, 0.01, "low quarter")
	near(t, n.q[.Weight][1], 20, 0.01, "middle")
	near(t, n.q[.Weight][2], 30, 0.01, "high quarter")
	near(t, n.q[.Weight][3], 36, 0.01, "best")
	_, _, far := singer_near(&s, 70)
	testing.expect(t, !far, "twenty readings are not a reference")

	text := singers_text({s})
	defer delete(text)
	back := singers_parse(text)
	defer {
		for b in back do delete(b.name)
		delete(back)
	}
	testing.expect_value(t, len(back), 1)
	if len(back) != 1 do return
	testing.expect_value(t, back[0].name, "Someone")
	testing.expect_value(t, back[0].notes[65].n, 81)
	near(t, back[0].notes[65].q[.Weight][1], 20, 0.06, "middle, read back")
	near(t, back[0].notes[65].q[.Weight][3], 36, 0.06, "best, read back")
	near(t, back[0].notes[65].harm[1], -3, 0.06, "harmonics, read back")
}

@(test)
the_vowel_of_a_word :: proc(t: ^testing.T) {
	v, glide, ok := vowel_of({"S", "IY1"})
	testing.expect(t, ok && v == .Ee && !glide, "see is ee")
	v, glide, ok = vowel_of({"T", "AY1", "M"})
	testing.expect(t, ok && v == .Ah && glide, "time is held on ah, and glides")
	_, _, ok = vowel_of({"EH1", "V", "ER0", "IY0"})
	testing.expect(t, !ok, "three syllables: no telling which is held")
	_, _, ok = vowel_of({"HH", "ER1", "D"})
	testing.expect(t, !ok, "er is left out")
}

@(test)
a_vowel_is_kept_beside_the_singer :: proc(t: ^testing.T) {
	c: Collector
	h: [dsp.HARMONICS]f32
	r: Reading
	r[.Weight] = -12
	for _ in 0 ..< 60 do collect(&c, 65, r, h, VOWEL_SPREAD)
	ee := summarise(&c, "Someone", .Ee)
	testing.expect_value(t, ee.notes[63].n, 60) // two semitones away still has it
	testing.expect_value(t, ee.notes[62].n, 0)
	for _ in 0 ..< 60 do collect(&c, 65, Reading{}, h)
	open := summarise(&c, "Someone")
	text := singers_text({open, ee})
	defer delete(text)
	back := singers_parse(text)
	defer {
		for b in back do delete(b.name)
		delete(back)
	}
	testing.expect_value(t, len(back), 2)
	s := singer_find(back[:], "Someone", .Ee)
	testing.expect(t, s != nil, "the vowel is found by name")
	if s != nil do near(t, s.notes[67].q[.Weight][1], -12, 0.06, "and reads back")
	o := singer_find(back[:], "Someone", .Open)
	testing.expect(t, o != nil && o.notes[65].n == 60 && o.notes[64].n == 0, "the open reference is as before")
}

@(test)
singers_in_general :: proc(t: ^testing.T) {
	all: [4]Singer
	for &s, i in all {
		s.notes[65].n = SINGER_FEW
		s.notes[65].q[.Ring] = {f32(-20 + i), f32(-10 + i), f32(-5 + i), 0}
		if i < 2 do s.notes[67].n = SINGER_FEW // two singers are not enough
	}
	all[3].vowel = .Ee // one vowel of somebody's is not a singer
	all[3].notes[65].q[.Ring] = {50, 50, 50, 50}
	g := singers_general(all[:])
	near(t, g.notes[65].q[.Ring][0], -19, 0.01, "ok: the middle of their low quarters")
	near(t, g.notes[65].q[.Ring][1], -9, 0.01, "good: the middle of their middles")
	near(t, g.notes[65].q[.Ring][2], -4, 0.01, "great: the middle of their high quarters")
	testing.expect_value(t, g.notes[67].n, 0)
	_, _, ok := singer_near(&g, 65)
	testing.expect(t, ok, "and it is looked up like a singer")
}

@(test)
depth_and_air :: proc(t: ^testing.T) {
	db: [dsp.BINS]f32
	// D4: the first two harmonics level and the third 7 over them: an open sound, depth under zero
	voice_db(db[:], 294, {-7, -7, 0, -14, -8})
	near(t, read_qualities(db[:], 294, 40)[.Depth], -7, 0.1, "built on the third harmonic")
	near(t, read_qualities(db[:], 294, 40)[.Weight], 7, 0.1, "and the weight still follows the strongest")
	// the same with harmonics at 4.4 and 5.9 kHz as strong as the first: air
	a: [dsp.BINS]f32
	voice_db(a[:], 294, {-7, -7, 0, -14, -8, -60, -60, -60, -60, -60, -60, -60, -60, -60, -7, -60, -60, -60, -60, -7})
	testing.expect(t, read_qualities(a[:], 294, 40)[.Air] > read_qualities(db[:], 294, 40)[.Air] + 20, "air is the 4 to 8 kHz share")
	near(t, read_qualities(a[:], 294, 40)[.Ring], read_qualities(db[:], 294, 40)[.Ring], 0.1, "and nothing else moves")
}
