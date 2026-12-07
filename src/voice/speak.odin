package voice

import "core:strings"

// Speech and sung words: a string of phonemes (ARPAbet, as in the CMU pronouncing dictionary) becomes a track.
//
// A consonant is laid over the vowel that follows it: during the b of "bee" the tongue is already in ee, so as
// the lips open the formants glide from where the closure left them to ee. Those glides are what the ear uses to
// tell b from d from g, and they're the transitions to train.

Manner :: enum {Vowel, Diphthong, Stop, Nasal, Fricative, Affricate, Approximant, Aspirate, Silence}

Phone :: struct {
	name:      string,
	manner:    Manner,
	voiceless: bool,
	vowel:     Vowel, // vowels, and the start of a diphthong
	to:        Vowel, // the end of a diphthong
}

PHONES := [?]Phone {
	{"IY", .Vowel, false, .EE, .EE}, {"IH", .Vowel, false, .IH, .IH}, {"EH", .Vowel, false, .EH, .EH},
	{"AE", .Vowel, false, .AE, .AE}, {"AA", .Vowel, false, .AH, .AH}, {"AO", .Vowel, false, .AW, .AW},
	{"UH", .Vowel, false, .UH_HOOD, .UH_HOOD}, {"UW", .Vowel, false, .OO, .OO}, {"AH", .Vowel, false, .UH, .UH},
	{"ER", .Vowel, false, .UH, .UH},
	{"AY", .Diphthong, false, .AH, .IH}, {"EY", .Diphthong, false, .EH, .IH}, {"OW", .Diphthong, false, .AW, .UH_HOOD},
	{"AW", .Diphthong, false, .AH, .UH_HOOD}, {"OY", .Diphthong, false, .AW, .IH},
	{"P", .Stop, true, {}, {}}, {"B", .Stop, false, {}, {}}, {"T", .Stop, true, {}, {}}, {"D", .Stop, false, {}, {}},
	{"K", .Stop, true, {}, {}}, {"G", .Stop, false, {}, {}},
	{"M", .Nasal, false, {}, {}}, {"N", .Nasal, false, {}, {}}, {"NG", .Nasal, false, {}, {}},
	{"F", .Fricative, true, {}, {}}, {"V", .Fricative, false, {}, {}}, {"TH", .Fricative, true, {}, {}},
	{"DH", .Fricative, false, {}, {}}, {"S", .Fricative, true, {}, {}}, {"Z", .Fricative, false, {}, {}},
	{"SH", .Fricative, true, {}, {}}, {"ZH", .Fricative, false, {}, {}},
	{"CH", .Affricate, true, {}, {}}, {"JH", .Affricate, false, {}, {}},
	{"L", .Approximant, false, {}, {}}, {"R", .Approximant, false, {}, {}}, {"W", .Approximant, false, {}, {}},
	{"Y", .Approximant, false, {}, {}},
	{"HH", .Aspirate, true, {}, {}},
	{"_", .Silence, false, {}, {}},
}

find_phone :: proc(name: string) -> (Phone, bool) {
	n := strings.trim_right(name, "012") // CMU stress marks
	for p in PHONES do if p.name == n do return p, true
	return {}, false
}

// constrict: the consonant's own closure or narrowing, laid over `g` (the neighbouring vowel's shape).
constrict :: proc(g: ^Gesture, name: string) {
	switch name {
	case "P", "B", "M":
		g.lips_closed = 1
	case "T", "D", "N":
		g.tongue_tip, g.tip_place = 1, 0
		g.jaw = min(g.jaw, 0.3)
		// Raising the tip to the ridge pulls the tongue body forward, out of the throat: this is why F2 after d
		// heads for ~1700-1800 Hz whatever the vowel (the alveolar locus).
		g.tongue_pos = max(g.tongue_pos, 0.45)
		g.tongue_height = min(g.tongue_height, 0.75)
	case "K", "G", "NG":
		g.tongue_back = 1
	case "F", "V":
		g.lips_closed = 0.955 // lower lip to upper teeth, ~0.07 cm²
		g.jaw = min(g.jaw, 0.15)
	case "TH", "DH":
		g.tongue_tip, g.tip_place = 0.96, -1
		g.jaw = min(g.jaw, 0.2)
	case "S", "Z":
		g.tongue_tip, g.tip_place = 0.975, 0 // a groove of ~0.07 cm² (Stevens 1998)
		g.jaw = min(g.jaw, 0.08)
		g.lip_spread = max(g.lip_spread, 0.3)
	case "CH", "JH":
		// The stop part of an affricate: sealed just behind the ridge; speak() then releases it into sh / zh.
		g.tongue_tip, g.tip_place = 1, 0.6
		g.jaw = min(g.jaw, 0.12)
		g.lip_round = max(g.lip_round, 0.4)
	case "SH", "ZH":
		g.tongue_tip, g.tip_place = 0.92, 1
		g.jaw = min(g.jaw, 0.12)
		g.lip_round = max(g.lip_round, 0.5)
	case "L":
		// Tip on the ridge, air round the sides, back of the tongue raised (English "dark" l): ~400/1070/2850 Hz.
		// A 1-D tube can't have side channels; a tip gap of the same total area gives the same formants.
		// Before a front vowel (please, leave) the tongue body stays forward: the "clear" l.
		g.tongue_tip, g.tip_place = 0.96, 0
		if g.tongue_pos < 0.5 do g.tongue_pos, g.tongue_height = -0.2, 0.6
		g.jaw = min(g.jaw, 0.15)
	case "R":
		g.tongue_pos, g.tongue_height = 0.3, 0.5
		g.rhotic = 1
		g.lip_round = max(g.lip_round, 0.6)
		g.lip_open = min(g.lip_open, 0.4)
	case "W":
		// Lips nearly closed and rounded (~0.15 cm²): the jaw has to stay up, whatever vowel comes next.
		g.lip_round, g.lip_open = 1, 0.04
		g.jaw = min(g.jaw, 0.1)
		g.tongue_pos, g.tongue_height = -0.2, 0.9
	case "Y":
		g.tongue_pos, g.tongue_height = 0.8, 1
		g.jaw = min(g.jaw, 0.05)
	}
	if name == "M" || name == "N" || name == "NG" do g.velum = 1
}

// Timing, seconds.
Timing :: struct {
	vowel, stressed, consonant, fricative, closure, aspiration, glide: f64,
}

SPEECH :: Timing{vowel = 0.11, stressed = 0.17, consonant = 0.075, fricative = 0.115, closure = 0.065, aspiration = 0.01, glide = 0.035}

// Prosody gives each vowel (in order) its pitch and, for singing, its length; 0 = use the timing.
Prosody :: struct {
	pitch:  []f64,
	length: []f64,
}

// speak: phonemes to a track. `base` carries the voice (folds, breath, techniques); `pitch` is the speaking
// pitch, which falls through the phrase and lifts on stressed vowels, unless prosody gives notes.
speak :: proc(body: Body, phones: []string, base: Gesture, pitch: f64, t := SPEECH, prosody := Prosody{}) -> (tr: Track) {
	tr.body = body
	list := make([dynamic]Phone, context.temp_allocator)
	stress := make([dynamic]bool, context.temp_allocator)
	phones_text := make([dynamic]string, context.temp_allocator)
	for s in phones {
		if p, ok := find_phone(s); ok {
			append(&list, p)
			append(&stress, strings.has_suffix(s, "1"))
			append(&phones_text, s)
		}
	}
	vowels := 0
	for p in list do if p.manner == .Vowel || p.manner == .Diphthong do vowels += 1

	now := 0.0
	key :: proc(tr: ^Track, at, pitch: f64, g: Gesture) {append(&tr.keys, Key{t = at, pitch = pitch, g = g})}
	quiet := base
	quiet.lung_pressure = 0
	key(&tr, 0, pitch, quiet)
	now = 0.05

	// The vowel whose shape a consonant sits on: the next one, or the last if none follows.
	next_vowel :: proc(list: []Phone, i: int) -> Gesture {
		for j in i ..< len(list) do if list[j].manner == .Vowel || list[j].manner == .Diphthong do return VOWELS[list[j].vowel]
		for j := i - 1; j >= 0; j -= 1 do if list[j].manner == .Vowel || list[j].manner == .Diphthong do return VOWELS[list[j].to]
		return VOWELS[.UH]
	}
	shape_of :: proc(base: Gesture, mouth: Gesture) -> Gesture {
		g := mouth
		copy_voice(&g, base)
		return g
	}
	v := 0
	f0 := pitch
	for p, i in list {
		// Speech pitch: a gentle fall over the phrase, a lift on stress.
		if v < len(prosody.pitch) && prosody.pitch[v] > 0 do f0 = prosody.pitch[v]
		else if pitch > 0 do f0 = pitch * (1.12 - 0.22 * f64(v) / f64(max(vowels, 1))) * (stress[i] ? 1.08 : 1)
		switch p.manner {
		case .Silence:
			key(&tr, now + 0.02, f0, quiet)
			now += 0.2
			key(&tr, now, f0, quiet)
		case .Vowel, .Diphthong:
			dur := stress[i] ? t.stressed : t.vowel
			if v < len(prosody.length) && prosody.length[v] > 0 do dur = prosody.length[v]
			vowel := p.vowel
			// Unstressed ah (CMU's AH0) is a schwa; other unstressed vowels drift a third of the way to it.
			unstressed := strings.has_suffix(phones_text[i], "0")
			if p.name == "AH" && unstressed do vowel = .SCHWA
			a := shape_of(base, VOWELS[vowel])
			if unstressed && p.manner == .Vowel && vowel != .SCHWA {
				sch := VOWELS[.SCHWA]
				lerp_gesture(&a, &sch, 0.33)
				copy_voice(&a, base)
			}
			if p.name == "ER" do constrict(&a, "R")
			key(&tr, now + t.glide, f0, a)
			if p.manner == .Diphthong {
				// Most of the time on the first vowel; the glide comes late (as singers do it).
				b := shape_of(base, VOWELS[p.to])
				key(&tr, now + 0.65 * dur, f0, a)
				key(&tr, now + dur, f0, b)
			} else do key(&tr, now + dur, f0, a)
			now += dur
			v += 1
		case .Stop, .Nasal, .Fricative, .Affricate, .Approximant, .Aspirate:
			g := shape_of(base, next_vowel(list[:], i))
			if p.manner != .Aspirate do constrict(&g, p.name)
			if p.voiceless do g.devoice = 1
			if p.manner == .Stop && !p.voiceless {
				// To keep voicing through b, d, g the throat makes room for the air: the larynx drops a little and
				// the tongue root comes forward, so the pressure behind the closure rises more slowly.
				g.larynx -= 0.35
				g.tongue_root = min(g.tongue_root + 0.5, 1)
			}
			hold := p.manner == .Stop ? t.closure : (p.manner == .Fricative ? t.fricative : t.consonant)
			if p.manner == .Affricate do hold = t.closure
			key(&tr, now + 0.015, f0, g) // closing is quick
			key(&tr, now + hold, f0, g)
			now += hold
			if p.manner == .Affricate { // release into the matching fricative
				fr := g
				constrict(&fr, p.name == "CH" ? "SH" : "ZH")
				fr.tongue_tip = 0.92
				key(&tr, now + 0.01, f0, fr)
				key(&tr, now + 0.06, f0, fr)
				now += 0.06
			}
			if p.voiceless && (p.manner == .Stop || p.manner == .Affricate) {
				// Aspiration: open, but the folds are still apart for a moment after the release.
				open := shape_of(base, next_vowel(list[:], i + 1))
				open.devoice = 1
				key(&tr, now + 0.01, f0, open)
				key(&tr, now + t.aspiration, f0, open)
				now += t.aspiration
			}
		}
	}
	key(&tr, now + 0.06, f0, quiet)
	return
}

// copy_voice: the folds, breath and throat settings of `from`, on top of a mouth shape.
copy_voice :: proc(to: ^Gesture, from: Gesture) {
	to.ct, to.ta, to.adduction, to.breath_gap, to.asymmetry = from.ct, from.ta, from.adduction, from.breath_gap, from.asymmetry
	to.lung_pressure, to.false_folds, to.false_tension = from.lung_pressure, from.false_folds, from.false_tension
	to.larynx, to.twang, to.pharynx_squeeze, to.cheeks = from.larynx, from.twang, from.pharynx_squeeze, from.cheeks
	to.lip_spread = max(to.lip_spread, from.lip_spread)
	to.velum = max(to.velum, from.velum)
}
