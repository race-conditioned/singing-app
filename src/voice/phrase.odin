package voice

// Fitting a whole phrase: the mouth every 10 ms (fit_track), then the folds, twang and distortion over short
// pieces of each voiced stretch, each piece sung through its fitted airway and compared with the recording. The
// result is a track that plays back like one recorded on the Voice screen, and can be edited the same way.

import "../dsp"
import "base:intrinsics"
import "core:math"
import "core:slice"
import "core:sync"
import "core:thread"

// Heard_Full: a frame of the recording with what the folds and distortion fits need besides the formants.
Heard_Full :: struct {
	using h: Heard,
	harm:    [FOLD_HARMONICS]f64,
	ring:    f64,
	rough:   f64, // dB between the harmonics and the gaps between them: low is rough (distortion, growl, breath)
	scream:  bool, // loud but too rough for a clean pitch: pitch and formants were estimated loosely
}

// envelope_formants: formants as the peaks of the spectrum smoothed over ~250 Hz. For a noisy source (a scream,
// a whisper) the spectrum is the envelope itself, so this works where harmonic-based fitting can't.
envelope_formants :: proc(db: []f32) -> (f: [3]f64) {
	N :: 700 // bins, to ~4.1 kHz
	pw: [N]f64
	for i in 0 ..< N do pw[i] = math.pow(10, f64(db[i]) / 10)
	bin_hz := f64(dsp.BIN_HZ)
	half := int(125 / bin_hz)
	env: [N]f64
	acc: f64
	for i in 0 ..< N + half {
		if i < N do acc += pw[i]
		if i - 2 * half - 1 >= 0 do acc -= pw[i - 2 * half - 1]
		if c := i - half; c >= 0 && c < N do env[c] = acc
	}
	pick :: proc(env: []f64, lo, hi: f64) -> f64 {
		a, b := int(lo / f64(dsp.BIN_HZ)), min(int(hi / f64(dsp.BIN_HZ)), len(env) - 2)
		best, at := -1.0, 0
		for i in max(a, 1) ..= b do if env[i] >= env[i - 1] && env[i] >= env[i + 1] && env[i] > best {best, at = env[i], i}
		return best > 0 ? f64(at) * f64(dsp.BIN_HZ) : 0
	}
	f[0] = pick(env[:], 250, 1100)
	f[1] = pick(env[:], max(f[0] + 250, 750), 2700)
	f[2] = pick(env[:], max(f[1] + 300, 1900), 3900)
	return
}

// valley_depth: how far, on average, the gaps halfway between harmonics sit below the harmonics either side, over
// the first 4 harmonics, dB. A clean voice has deep gaps; distortion fills them with subharmonics (which land
// exactly there) and noise. Only the low harmonics: vibrato smears the high ones across the gaps.
valley_depth :: proc(db: []f32, f0: f64) -> f64 {
	if f0 <= 0 do return 0
	peak :: proc(db: []f32, f: f64, w: f64) -> (top: f32) {
		top = -200
		lo, hi := int((f - w) / f64(dsp.BIN_HZ)), int((f + w) / f64(dsp.BIN_HZ))
		for i in max(lo, 0) ..= min(hi, len(db) - 1) do top = max(top, db[i])
		return
	}
	mean :: proc(db: []f32, f: f64, w: f64) -> f32 {
		lo, hi := int((f - w) / f64(dsp.BIN_HZ)), int((f + w) / f64(dsp.BIN_HZ))
		s: f64
		n := 0
		for i in max(lo, 0) ..= min(hi, len(db) - 1) {s += math.pow(10, f64(db[i]) / 10); n += 1}
		return f32(10 * math.log10(s / f64(max(n, 1)) + 1e-30))
	}
	sum: f64
	n := 0
	for k in 1 ..= 4 {
		if f64(k + 1) * f0 > 5000 do break
		a := peak(db, f64(k) * f0, 0.08 * f0)
		b := peak(db, f64(k + 1) * f0, 0.08 * f0)
		v := mean(db, (f64(k) + 0.5) * f0, 0.12 * f0)
		sum += f64(min(a, b) - v)
		n += 1
	}
	return n > 0 ? sum / f64(n) : 0
}

// hear_full: the analyser's frames (10 ms apart) of a recording, mono at 48 kHz.
hear_full :: proc(x: []f32, allocator := context.allocator) -> []Heard_Full {
	a := new(dsp.Analyser, context.temp_allocator)
	dsp.init(a)
	out := make([dynamic]Heard_Full, allocator)
	padded := make([]f32, len(x) + dsp.FFT_N, context.temp_allocator)
	copy(padded[dsp.FFT_N - dsp.CENTRE:], x)
	loud := -200.0
	for at := 0; at + dsp.FFT_N <= len(padded); at += dsp.HOP {
		f := dsp.analyse(a, padded[at:][:dsp.FFT_N])
		h: Heard_Full
		h.voiced, h.level, h.f0 = f.voiced, f64(f.level), f64(f.f0)
		h.forms = {f64(f.forms[0]), f64(f.forms[1]), f64(f.forms[2])}
		for k in 0 ..< FOLD_HARMONICS do h.harm[k] = f64(f.harm[k])
		h.ring = f64(f.ring)
		if f.voiced do h.rough = valley_depth(a.db[:], h.f0)
		loud = max(loud, h.level)
		// Loud and unpitched: maybe a scream. Keep what's needed to read it loosely.
		if !f.voiced && h.level > -40 {
			p, dip := dsp.yin_rough(padded[at:][:dsp.FFT_N][dsp.FFT_N - dsp.YIN_N:])
			h.f0 = dip < 0.6 ? f64(dsp.high_octave_check(a.db[:], p)) : 0
			h.forms = envelope_formants(a.db[:])
			h.rough = h.f0 > 0 ? valley_depth(a.db[:], h.f0) : 0
			h.scream = true
		}
		append(&out, h)
	}
	// A scream is as loud as the singing round it; quieter unpitched frames are breaths and consonants.
	last_f0 := 0.0
	for &h in out {
		if h.scream && h.level > loud - 15 && h.forms[0] > 0 && h.forms[1] > 0 {
			h.voiced = true
			if h.f0 <= 0 do h.f0 = last_f0
			h.rough = min(h.rough, 3) // the gaps are full: that's why the pitch couldn't be read
		} else do h.scream = false
		if h.voiced && h.f0 > 0 do last_f0 = h.f0
	}
	return out[:]
}

// voice_measures_full: harmonics, ring and valley depth of a gesture sung at f0.
voice_measures_full :: proc(b: Body, g: Gesture, f0: f64) -> (h: [FOLD_HARMONICS]f64, ring, rough: f64, ok: bool) {
	v := new(Voice, context.temp_allocator)
	init(v, b, g)
	v.pitch = f0
	x := make([]f32, int(0.3 * RATE) + dsp.FFT_N, context.temp_allocator)
	render(v, x)
	a := new(dsp.Analyser, context.temp_allocator)
	dsp.init(a)
	f := dsp.analyse(a, x[len(x) - dsp.FFT_N:])
	f = dsp.analyse(a, x[len(x) - dsp.FFT_N:])
	if !f.voiced do return
	for k in 0 ..< FOLD_HARMONICS do h[k] = f64(f.harm[k])
	return h, f64(f.ring), valley_depth(a.db[:], f0), true
}

// distortion_for: jitter, false folds and growl for how full the gaps between harmonics are (valley_depth, dB),
// as measured on recordings. A perfectly clean voice leaves them ~30 dB or more below the harmonics; jitter (cycle
// to cycle irregularity, calibrated on Chester's belted "up": ~16 dB, jitter ~0.5) fills them part way; rasp and
// growl fill them right up. The model's own clean voice is far cleaner than any recording, so this is read off the
// recording rather than matched against the model. Reverb and breathiness can read as a little jitter.
distortion_for :: proc(depth: f64) -> (jitter, false_folds, growl: f64) {
	jitter = clamp((32 - depth) / 32, 0, 1)
	switch {
	case depth >= 10: return
	case depth >= 6: return jitter, 0.84, 0 // light rasp
	case depth >= 3: return jitter, 0.9, 0 // heavy rasp
	case depth >= 1: return jitter, 0.92, 0.93 // rasp and growl
	}
	return jitter, 0.88, 0.95 // gaps filled right up: growl
}

// Piece: a short stretch of voice whose folds are fitted as one.
Piece :: struct {
	from, to: int, // frames
	mouth:    Gesture,
	f0:       f64,
	harm:     [FOLD_HARMONICS]f64,
	ring:     f64,
	rough:    f64,
	// Results
	g:        Gesture,
	err:      f64,
	vowel:    int, // the IPA vowel picked by its harmonics (high notes), or -1 if the formants were used
}

HIGH_F0 :: 380 // above this, harmonics are too far apart to read formants from: match vowels by harmonics instead

// with_vowel: g with the mouth of IPA vowel i (the larynx and everything else kept).
with_vowel :: proc(g: Gesture, i: int) -> Gesture {
	o := g
	v := IPA[i].g
	for d in VOWEL_DIALS do if d.offset != offset_of(Gesture, larynx) do dial(&o, d)^ = dial(&v, d)^
	o.lip_spread = 0
	return o
}

// vowel_by_harmonics: on a high note, which IPA vowel (with folds fitted to it) sings harmonics most like `want`.
// Every vowel is sung with the base's folds first; the closest few then get their own fold fit, so a vowel can't
// lose just because of a fold setting.
vowel_by_harmonics :: proc(b: Body, f0: f64, want: [FOLD_HARMONICS]f64, base: Gesture) -> (best: Gesture, which: int, err: f64) {
	N :: len(IPA)
	errs: [N]f64
	order: [N]int
	for i in 0 ..< N {
		order[i] = i
		g := with_vowel(base, i)
		if g.lung_pressure == 0 do g.lung_pressure = 1.5
		h, ok := harmonics_of(b, g, f0)
		errs[i] = ok ? harmonic_error(h, want) : 1e9
	}
	for i in 1 ..< N do for j := i; j > 0 && errs[order[j]] < errs[order[j - 1]]; j -= 1 do order[j], order[j - 1] = order[j - 1], order[j]
	err = math.F64_MAX
	which = order[0]
	best = with_vowel(base, which)
	for i in order[:4] {
		g, e := fit_folds(b, with_vowel(base, i), f0, want)
		if e < err {err, best, which = e, g, i}
	}
	return
}

// fit_piece: folds (weight and closure) from the harmonics, distortion from the gaps between them, then twang.
fit_piece :: proc(b: Body, p: ^Piece) {
	p.vowel = -1
	g: Gesture
	err: f64
	if p.f0 > HIGH_F0 && p.rough >= 12 { 	// a clean high note: the vowel from the harmonics
		g, p.vowel, err = vowel_by_harmonics(b, p.f0, p.harm, p.mouth)
	} else do g, err = fit_folds(b, p.mouth, p.f0, p.harm)
	g.jitter, g.false_folds, g.growl = distortion_for(p.rough)
	if g.false_folds > 0 do g.false_tension = 0.3
	if g.growl > 0 do g.growl_tension = 0.2
	g.twang, _ = fit_twang(b, g, p.f0, p.ring)
	p.g, p.err = g, err
}

PIECE_FRAMES :: 12 // 120 ms

Phrase_Fit :: struct {
	track:    Track,
	heard:    []Heard_Full,
	made:     [][3]f64,
	body:     Body,
	scale:    f64,
	pieces:   []Piece,
	progress: f64, // atomic-ish: 0 .. 1
}

// fit_phrase: a recording (mono, 48 kHz) as a track on `body`, its tract length first calibrated to the voice's
// F3. `threads` pieces are fitted at once.
fit_phrase :: proc(body: Body, x: []f32, threads := 8, out: ^Phrase_Fit, allocator := context.allocator, calibrate := true) {
	context.allocator = allocator
	out.heard = hear_full(x)
	// Tract length from the trimmed mean F3 of the voiced frames.
	f3s := make([dynamic]f64, context.temp_allocator)
	for h in out.heard do if h.voiced && h.forms[2] > 0 do append(&f3s, h.forms[2])
	slice.sort(f3s[:])
	f3: f64
	if len(f3s) >= 8 {
		for v in f3s[len(f3s) / 4:3 * len(f3s) / 4] do f3 += v
		f3 /= f64(3 * len(f3s) / 4 - len(f3s) / 4)
	}
	out.body, out.scale = body, 1
	if calibrate do out.body, out.scale = body_for_f3(body, f3)
	plain := make([]Heard, len(out.heard), context.temp_allocator)
	for h, i in out.heard do plain[i] = h.h
	out.track, out.made = fit_track(out.body, plain)
	intrinsics.atomic_store(&out.progress, 0.2)

	// Pieces: voiced stretches cut into ~120 ms, the last piece of a stretch taking any short remainder.
	pieces := make([dynamic]Piece)
	for i := 0; i < len(out.heard); {
		if !out.heard[i].voiced {i += 1; continue}
		j := i
		for j < len(out.heard) && out.heard[j].voiced do j += 1
		n := j - i
		if n >= 4 {
			cuts := max(1, (n + PIECE_FRAMES / 2) / PIECE_FRAMES)
			for c in 0 ..< cuts do append(&pieces, Piece{from = i + c * n / cuts, to = i + (c + 1) * n / cuts})
		}
		i = j
	}
	for &p in pieces {
		mid := (p.from + p.to) / 2
		p.mouth = out.track.keys[mid].g
		f0s := make([dynamic]f64, context.temp_allocator)
		ring := make([dynamic]f64, context.temp_allocator)
		rough := make([dynamic]f64, context.temp_allocator)
		hs: [FOLD_HARMONICS][dynamic]f64
		for k in 0 ..< FOLD_HARMONICS do hs[k] = make([dynamic]f64, context.temp_allocator)
		for h in out.heard[p.from:p.to] {
			append(&f0s, h.f0)
			append(&ring, h.ring)
			append(&rough, h.rough)
			for k in 0 ..< FOLD_HARMONICS do append(&hs[k], h.harm[k])
		}
		med :: proc(v: []f64) -> f64 {slice.sort(v); return v[len(v) / 2]}
		p.f0, p.ring, p.rough = med(f0s[:]), med(ring[:]), med(rough[:])
		for k in 0 ..< FOLD_HARMONICS do p.harm[k] = med(hs[k][:])
	}
	out.pieces = pieces[:]

	// Fit the pieces on a few threads.
	Job :: struct {
		fit:  ^Phrase_Fit,
		next: int, // atomic
		done: int, // atomic
	}
	job := Job{fit = out}
	work :: proc(j: ^Job) {
		for {
			i := sync.atomic_add(&j.next, 1)
			if i >= len(j.fit.pieces) do return
			fit_piece(j.fit.body, &j.fit.pieces[i])
			free_all(context.temp_allocator)
			d := sync.atomic_add(&j.done, 1) + 1
			intrinsics.atomic_store(&j.fit.progress, 0.2 + 0.8 * f64(d) / f64(len(j.fit.pieces)))
		}
	}
	ts := make([dynamic]^thread.Thread, context.temp_allocator)
	for _ in 0 ..< max(threads, 1) do append(&ts, thread.create_and_start_with_poly_data(&job, work))
	for t in ts {thread.join(t); thread.destroy(t)}

	// Spread each piece's folds over its frames, blending between neighbouring pieces' middles.
	if len(out.pieces) > 0 {
		for &k, i in out.track.keys {
			// The pieces either side of this frame's time.
			prev, next := -1, -1
			for p, pi in out.pieces {
				c := (p.from + p.to) / 2
				if c <= i do prev = pi
				if c > i && next < 0 do next = pi
			}
			a := prev >= 0 ? prev : next
			b := next >= 0 ? next : prev
			f := 0.0
			if a != b {
				ca, cb := f64(out.pieces[a].from + out.pieces[a].to) / 2, f64(out.pieces[b].from + out.pieces[b].to) / 2
				f = clamp((f64(i) - ca) / (cb - ca), 0, 1)
			}
			pa, pb := out.pieces[a].g, out.pieces[b].g
			// High notes: the mouth comes from the vowel picked by harmonics, over the piece's own frames.
			for p in out.pieces do if p.vowel >= 0 && i >= p.from && i < p.to {
				lung := k.g.lung_pressure
				k.g = with_vowel(k.g, p.vowel)
				k.g.lung_pressure = lung
			}
			k.g.ta = math.lerp(pa.ta, pb.ta, f)
			k.g.adduction = math.lerp(pa.adduction, pb.adduction, f)
			k.g.twang = math.lerp(pa.twang, pb.twang, f)
			k.g.false_folds = math.lerp(pa.false_folds, pb.false_folds, f)
			k.g.false_tension = math.lerp(pa.false_tension, pb.false_tension, f)
			k.g.growl = math.lerp(pa.growl, pb.growl, f)
			k.g.growl_tension = math.lerp(pa.growl_tension, pb.growl_tension, f)
			k.g.jitter = math.lerp(pa.jitter, pb.jitter, f)
			// Growl needs the breath behind it.
			if k.g.growl > 0.5 && k.g.lung_pressure > 0 do k.g.lung_pressure = max(k.g.lung_pressure, 2.5 * k.g.growl / 0.93)
		}
	}
	intrinsics.atomic_store(&out.progress, 1)
}
