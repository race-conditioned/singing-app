package measure

// One moment of a held note read as eight bars, and a reference singer's usual values for them on each pitch. The
// Find page shows these beside the singer's own range. They are the five plain qualities, with the top of the sound
// in two parts: the upper middle (2.1 to 3 kHz), which is what makes a voice sound filled in and rich above its
// ring, and the edge above it (3 to 4 kHz). A voice can have plenty of one and a hole where the other should be.
// Depth and Air came from a comparison the other six could not explain: two voices alike on all of them, one built
// on its second harmonic and one on its third, and one with far more above 4 kHz.

import "../dsp"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

Bar :: enum {
	Weight, // how far the strongest harmonic above the first and under 1.3 kHz stands over the first, dB
	Depth, // the second harmonic over the third, dB: above zero the sound is built on the second (rounder, deeper), below on the third (more open)
	Ring, // the strongest harmonic between 1.3 and 2.1 kHz, dB under the strongest of all
	Brightness, // the share of the sound in 1.4 to 2.1 kHz, dB
	Upper_Middle, // the share in 2.1 to 3 kHz, dB
	Edge, // the share in 3 to 4 kHz, dB
	Air, // the share in 4 to 8 kHz, dB: the voice's top, and as much the microphone and the mix as the voice
	Clean, // harmonics over the noise between them, dB
}

Reading :: [Bar]f32

RING_LO, RING_HI :: 1300, 2100 // where the ringing upper partner is looked for, Hz

// read_qualities: from the spectrum (dB per FFT bin) of a voiced moment at pitch f0. `clear` is the analyser's
// cleanness (harmonics over the gaps between them).
read_qualities :: proc(db: []f32, f0, clear: f32) -> (r: Reading) {
	// Weight was the second harmonic over the first, which read a voice whose core sits on the third harmonic
	// (Pavarotti at G#4) as light. The core is the strongest harmonic above the first and under the Ring band; one
	// inside the band is ring, not weight (counting it made a soprano's E5, all ring, read as heavy).
	top, ring, core: f32 = -200, -200, -200
	for k in 1 ..= 40 {
		hz := f32(k) * f0
		if hz > 4000 do break
		v := dsp.db_at(db, hz)
		top = max(top, v)
		if k > 1 && hz < RING_LO do core = max(core, v)
		if hz >= RING_LO && hz <= RING_HI do ring = max(ring, v)
	}
	if ring < -199 do ring = dsp.db_at(db, f0 * math.round(1700 / f0)) // a pitch so high no harmonic falls inside: the nearest
	r[.Weight] = (core > -199 ? core : dsp.db_at(db, 2 * f0)) - dsp.db_at(db, f0)
	r[.Depth] = dsp.db_at(db, 2 * f0) - dsp.db_at(db, 3 * f0)
	r[.Ring] = ring - top
	r[.Brightness] = band_share(db, 1400, 2100)
	r[.Upper_Middle] = band_share(db, 2100, 3000)
	r[.Edge] = band_share(db, 3000, 4000)
	r[.Air] = band_share(db, 4000, 8000)
	r[.Clean] = clear
	return
}

// open_vowel: the strongest harmonic is at 500 Hz or above, so the mouth is open ("ah", "air", "eh") and not closed
// ("ee", "oo"), where the first or second harmonic carries the sound. Singers are compared on open vowels only.
open_vowel :: proc(db: []f32, f0: f32) -> bool {
	top: f32 = -200
	at: f32
	for k in 1 ..= 12 {
		hz := f32(k) * f0
		if hz > 4000 do break
		if v := dsp.db_at(db, hz); v > top do top, at = v, hz
	}
	return at >= 500
}

// A singer's usual values on one pitch: the low quarter, the middle, the high quarter and the best (the level only a
// tenth of his readings pass) of each quality.
Singer_Note :: struct {
	n:    int, // readings behind it (about 30 ms each)
	q:    [Bar][4]f32,
	harm: [dsp.HARMONICS]f32, // middle harmonic levels, dB under the strongest
}

Singer :: struct {
	name:  string,
	vowel: Vowel, // .Open: every open vowel together, as before; the rest are one vowel each, from the words
	notes: [128]Singer_Note,
}

// The vowel of a held word. Open is not a vowel: it is the old reference, every held open vowel whatever the word.
Vowel :: enum {Open, Ee, Ih, Eh, A, Ah, Uh, Aw, Oh, Oo}
VOWEL_NAMES := [Vowel]string{.Open = "open", .Ee = "ee", .Ih = "ih", .Eh = "eh", .A = "a", .Ah = "ah", .Uh = "uh", .Aw = "aw", .Oh = "oh", .Oo = "oo"}
VOWEL_SPREAD :: 2 // a vowel's readings count for the pitches this many semitones either side: one vowel is too little per pitch

// vowel_of: the vowel a word is held on, from its phonemes (CMU style, "S T EY1"), for words with one vowel only: in
// a longer word there is no telling which syllable the note is held on. A glide ("ay", "ow") is held on its first
// sound, and `glide` says to leave the end of the word out.
vowel_of :: proc(phonemes: []string) -> (v: Vowel, glide, ok: bool) {
	n := 0
	for p in phonemes {
		if len(p) < 3 || p[len(p) - 1] < '0' || p[len(p) - 1] > '2' do continue
		n += 1
		switch p[:len(p) - 1] {
		case "IY": v = .Ee
		case "IH": v = .Ih
		case "EH": v = .Eh
		case "EY": v, glide = .Eh, true
		case "AE": v = .A
		case "AA": v = .Ah
		case "AY", "AW": v, glide = .Ah, true
		case "AH": v = .Uh
		case "AO": v = .Aw
		case "OY": v, glide = .Aw, true
		case "OW": v, glide = .Oh, true
		case "UW", "UH": v = .Oo
		case: return .Open, false, false // "er": coloured by the r
		}
	}
	return v, glide, n == 1
}

// singer_find: the singer of this name measured on this vowel, or nil.
singer_find :: proc(all: []Singer, name: string, v: Vowel) -> ^Singer {
	for &s in all do if s.name == name && s.vowel == v do return &s
	return nil
}

SINGER_FEW :: 50 // readings (1.5 s): fewer than this on a pitch is not a reference

Collector :: struct {
	q:    [128][Bar][dynamic]f32,
	harm: [128][dsp.HARMONICS][dynamic]f32,
}

// collect: one reading on a pitch, and on the pitches `spread` semitones either side of it.
collect :: proc(c: ^Collector, midi: int, r: Reading, harm: [dsp.HARMONICS]f32, spread := 0) {
	for m in midi - spread ..= midi + spread {
		if m < 0 || m > 127 do continue
		for v, q in r do append(&c.q[m][q], v)
		for v, k in harm do append(&c.harm[m][k], v)
	}
}

@(private)
quantile :: proc(sorted: []f32, p: f32) -> f32 {
	if len(sorted) == 0 do return 0
	x := p * f32(len(sorted) - 1)
	i := int(x)
	if i + 1 >= len(sorted) do return sorted[len(sorted) - 1]
	return sorted[i] + (sorted[i + 1] - sorted[i]) * (x - f32(i))
}

// summarise: the collector's readings as a singer, and the collector emptied.
summarise :: proc(c: ^Collector, name: string, vowel := Vowel.Open) -> (s: Singer) {
	s.name, s.vowel = name, vowel
	for m in 0 ..< 128 {
		n := &s.notes[m]
		n.n = len(c.q[m][.Weight])
		for q in Bar {
			col := c.q[m][q][:]
			slice.sort(col)
			if n.n > 0 do n.q[q] = {quantile(col, 0.25), quantile(col, 0.5), quantile(col, 0.75), quantile(col, 0.9)}
			delete(c.q[m][q])
			c.q[m][q] = nil
		}
		for k in 0 ..< dsp.HARMONICS {
			col := c.harm[m][k][:]
			slice.sort(col)
			n.harm[k] = quantile(col, 0.5)
			delete(c.harm[m][k])
			c.harm[m][k] = nil
		}
	}
	return
}

// singer_near: the singer's values on this pitch, or on the nearest pitch within two semitones that has enough.
singer_near :: proc(s: ^Singer, midi: int) -> (n: Singer_Note, at: int, ok: bool) {
	for d in 0 ..= 2 do for sign in ([2]int{1, -1}) {
		m := midi + sign * d
		if m >= 0 && m < 128 && s.notes[m].n >= SINGER_FEW do return s.notes[m], m, true
	}
	return
}

// singers_general: no one singer, for singing freely: on each pitch the middle, across the singers who have it, of their
// low quarters, their middles, their high quarters and their bests. So q[0] is where a professional's ordinary notes
// start ("ok"), q[1] their usual ("good"), q[2] their strong notes ("great"). A pitch needs three singers; the open
// vowels only.
GENERAL_SINGERS :: 3
singers_general :: proc(all: []Singer) -> (g: Singer) {
	g.name = "Singers in general"
	for m in 0 ..< 128 {
		col: [dynamic]f32
		defer delete(col)
		mid :: proc(col: ^[dynamic]f32) -> f32 {
			slice.sort(col[:])
			return quantile(col[:], 0.5)
		}
		count := 0
		for s in all do if s.vowel == .Open && s.notes[m].n >= SINGER_FEW do count += 1
		if count < GENERAL_SINGERS do continue
		n := &g.notes[m]
		n.n = SINGER_FEW
		for q in Bar do for k in 0 ..< 4 {
			clear(&col)
			for s in all do if s.vowel == .Open && s.notes[m].n >= SINGER_FEW do append(&col, s.notes[m].q[q][k])
			n.q[q][k] = mid(&col)
		}
		for h in 0 ..< dsp.HARMONICS {
			clear(&col)
			for s in all do if s.vowel == .Open && s.notes[m].n >= SINGER_FEW do append(&col, s.notes[m].harm[h])
			n.harm[h] = mid(&col)
		}
	}
	return
}

// singers_text / singers_parse: the file the singers are kept in. One line per singer and pitch:
// name (or name:vowel for one vowel), midi, readings, thirty-two values (low, middle, high, best for each of the eight bars), ten harmonic levels; tabs.
singers_text :: proc(all: []Singer) -> string {
	b := strings.builder_make()
	for s in all do for n, m in s.notes {
		if n.n == 0 do continue
		if s.vowel == .Open do fmt.sbprintf(&b, "%s\t%d\t%d", s.name, m, n.n)
		else do fmt.sbprintf(&b, "%s:%s\t%d\t%d", s.name, VOWEL_NAMES[s.vowel], m, n.n)
		for q in Bar do for v in n.q[q] do fmt.sbprintf(&b, "\t%.1f", v)
		for v in n.harm do fmt.sbprintf(&b, "\t%.1f", v)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

singers_parse :: proc(text: string) -> (all: [dynamic]Singer) {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) != 3 + 4 * len(Bar) + dsp.HARMONICS do continue
		m, ok := strconv.parse_int(f[1])
		if !ok || m < 0 || m > 127 do continue
		name, vowel := f[0], Vowel.Open
		if c := strings.last_index_byte(name, ':'); c >= 0 {
			known := false
			for vn, v in VOWEL_NAMES do if vn == name[c + 1:] do vowel, known = v, true
			if !known do continue
			name = name[:c]
		}
		s := singer_find(all[:], name, vowel)
		if s == nil {
			append(&all, Singer{name = strings.clone(name), vowel = vowel})
			s = &all[len(all) - 1]
		}
		n := &s.notes[m]
		n.n, _ = strconv.parse_int(f[2])
		i := 3
		for q in Bar do for k in 0 ..< 4 {
			n.q[q][k], _ = strconv.parse_f32(f[i])
			i += 1
		}
		for k in 0 ..< dsp.HARMONICS {
			n.harm[k], _ = strconv.parse_f32(f[i])
			i += 1
		}
	}
	return
}
