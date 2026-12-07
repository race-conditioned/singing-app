#+feature using-stmt
// voicedemo DIR: renders the articulatory voice to WAV files in DIR, to listen to what the model does.
package voicedemo

import "../dsp"
import "../voice"
import "core:fmt"
import "core:math"
import "core:os"
import "core:reflect"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

Take :: struct {
	v:   ^voice.Voice,
	out: [dynamic]f32,
}

start :: proc(t: ^Take, b: voice.Body, g: voice.Gesture) {
	if t.v == nil do t.v = new(voice.Voice)
	voice.init(t.v, b, g)
}

// hold renders secs with the dials where they are now; the voice moves to them as muscles would.
hold :: proc(t: ^Take, secs: f64) {
	n := int(secs * voice.RATE)
	at := len(t.out)
	resize(&t.out, at + n)
	voice.render(t.v, t.out[at:])
}

perform :: proc(t: ^Take, g: voice.Gesture, pitch, secs: f64) {
	t.v.target = g
	t.v.pitch = pitch
	hold(t, secs)
}

// rest stops the breath for a moment between examples.
rest :: proc(t: ^Take, secs := 0.35) {
	t.v.target.lung_pressure = 0
	hold(t, secs)
}

// glide moves pitch and gesture together over secs, in small steps.
glide :: proc(t: ^Take, a, b: voice.Gesture, p0, p1, secs: f64) {
	STEPS :: 40
	for i in 0 ..< STEPS {
		k := (f64(i) + 0.5) / STEPS
		g := a
		to := b
		voice.lerp_gesture(&g, &to, k)
		perform(t, g, p0 * math.pow(p1 / p0, k), secs / STEPS)
	}
}

note :: proc(midi: f64) -> f64 {return 440 * math.pow(2, (midi - 69) / 12)}

save :: proc(t: ^Take, dir, name: string) {
	// Normalise to -3 dBFS with a short fade at each end.
	peak: f32
	for x in t.out do peak = max(peak, abs(x))
	g := peak > 0 ? 0.7 / peak : 1
	fade := min(len(t.out) / 2, 480)
	pcm := make([]i16, len(t.out))
	defer delete(pcm)
	for x, i in t.out {
		f := g
		if i < fade do f *= f32(i) / f32(fade)
		if len(t.out) - 1 - i < fade do f *= f32(len(t.out) - 1 - i) / f32(fade)
		pcm[i] = i16(clamp(x * f, -1, 1) * 32767)
	}
	path, _ := filepath.join({dir, name}, context.temp_allocator)
	header := wav_header(len(pcm))
	data := make([dynamic]u8)
	defer delete(data)
	append(&data, ..header[:])
	append(&data, ..(cast([^]u8)raw_data(pcm))[:2 * len(pcm)])
	if err := os.write_entire_file(path, data[:]); err != nil {
		fmt.eprintln("couldn't write", path, err)
		os.exit(1)
	}
	fmt.printfln("%-28s %.1f s", name, f64(len(pcm)) / voice.RATE)
	clear(&t.out)
}

wav_header :: proc(samples: int) -> (h: [44]u8) {
	put32 :: proc(h: []u8, at: int, v: u32) {for i in 0 ..< 4 do h[at + i] = u8(v >> (8 * u32(i)))}
	put16 :: proc(h: []u8, at: int, v: u16) {for i in 0 ..< 2 do h[at + i] = u8(v >> (8 * u16(i)))}
	bytes := u32(2 * samples)
	copy(h[0:], "RIFF")
	put32(h[:], 4, 36 + bytes)
	copy(h[8:], "WAVEfmt ")
	put32(h[:], 16, 16)
	put16(h[:], 20, 1) // PCM
	put16(h[:], 22, 1) // mono
	put32(h[:], 24, voice.RATE)
	put32(h[:], 28, voice.RATE * 2)
	put16(h[:], 32, 2)
	put16(h[:], 34, 16)
	copy(h[36:], "data")
	put32(h[:], 40, bytes)
	return
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "--bench" {
		v := new(voice.Voice)
		voice.init(v, voice.TENOR, voice.sung(.AH, .Chest))
		v.pitch = 196
		x := make([]f32, voice.RATE * 2)
		t := time.tick_now()
		voice.render(v, x)
		fmt.println("singing 2 s:", time.tick_since(t))
		v.target.lung_pressure = 0
		t = time.tick_now()
		voice.render(v, x)
		fmt.println("silent 2 s:", time.tick_since(t))
		return
	}
	if len(os.args) == 2 && os.args[1] == "--ipa" { // fit the IPA vowels' textbook formants, print them as source
		Want :: struct {sym: string, f: [3]f64}
		wants := [?]Want {
			{"e", {390, 2150, 2650}}, {"y", {290, 1850, 2150}}, {"ʏ", {380, 1600, 2150}}, {"ø", {400, 1600, 2250}},
			{"œ", {560, 1450, 2300}}, {"a", {800, 1450, 2500}}, {"ɶ", {720, 1150, 2350}}, {"ɒ", {640, 900, 2450}},
			{"ɤ", {450, 1150, 2450}}, {"o", {400, 760, 2400}}, {"ɯ", {330, 1300, 2400}}, {"ɨ", {330, 1650, 2400}},
			{"ʉ", {320, 1450, 2200}}, {"ɘ", {430, 1550, 2450}}, {"ɵ", {430, 1300, 2300}}, {"ɜ", {560, 1450, 2450}},
			{"ɞ", {560, 1200, 2350}}, {"ɐ", {680, 1300, 2450}},
		}
		b := voice.TENOR
		voice.F3_WEIGHT = {1, 1, 0.7}
		keep := voice.VOWEL_DIALS
		for w in wants {
			// Rounding is part of what the symbol says: hold the lips to it, so the fit can't swap lips for tongue.
			voice.VOWEL_DIALS = keep
			switch w.sym {
			case "y", "ʏ", "ø", "œ", "ɶ", "ɒ", "o", "ʉ", "ɵ", "ɞ":
				voice.VOWEL_DIALS[5].lo = 0.55
				voice.VOWEL_DIALS[4].hi = 0.6
			case:
				voice.VOWEL_DIALS[5].hi = 0.08
				voice.VOWEL_DIALS[4].lo = 0.35
			}
			g, e := voice.fit_vowel(&b, w.f, voice.NEUTRAL, false)
			got := voice.formants(&b, &g)
			fmt.printfln("\t{{\"%s\", {{tongue_pos = %.2f, tongue_height = %.2f, tongue_root = %.2f, jaw = %.2f, lip_open = %.2f, lip_round = %.2f}}}}, // want %v got [%.0f %.0f %.0f] err %.4f",
				w.sym, g.tongue_pos, g.tongue_height, g.tongue_root, g.jaw, g.lip_open, g.lip_round, w.f, got[0], got[1], got[2], e)
		}
		return
	}
	if len(os.args) >= 5 && os.args[1] == "--vowel-by-harmonics" { // IN FROM TO [BODY]: rank IPA vowels by harmonic match
		x := read_audio(os.args[2])
		from, _ := strconv.parse_f64(os.args[3])
		to, _ := strconv.parse_f64(os.args[4])
		cut := x[int(from * voice.RATE):int(to * voice.RATE)]
		heard := voice.hear_full(cut)
		f0s := make([dynamic]f64)
		hs: [voice.FOLD_HARMONICS][dynamic]f64
		f3s := make([dynamic]f64)
		for h in heard do if h.voiced && !h.scream {
			append(&f0s, h.f0)
			append(&f3s, h.forms[2])
			for k in 0 ..< voice.FOLD_HARMONICS do append(&hs[k], h.harm[k])
		}
		med :: proc(v: []f64) -> f64 {slice.sort(v); return v[len(v) / 2]}
		f0 := med(f0s[:])
		want: [voice.FOLD_HARMONICS]f64
		for k in 0 ..< voice.FOLD_HARMONICS do want[k] = med(hs[k][:])
		b, scale := voice.body_for_f3(voice.TENOR, med(f3s[:]))
		fmt.printfln("%.2f-%.2f s: f0 %.0f Hz, harmonics %v, tract %.2f×", from, to, f0, want, scale)
		Res :: struct {i: int, err: f64, ta: f64, h: [voice.FOLD_HARMONICS]f64}
		res := make([dynamic]Res)
		for &v, i in voice.IPA {
			// The folds are fitted for each vowel too: a vowel can't win by a fold setting the others weren't given.
			g := voice.with_folds(v.g, .Belt)
			best, e := voice.fit_folds(b, g, f0, want)
			h, _ := voice.harmonics_of(b, best, f0)
			append(&res, Res{i, e, best.ta, h})
			free_all(context.temp_allocator)
		}
		slice.sort_by(res[:], proc(a, b: Res) -> bool {return a.err < b.err})
		for r in res[:10] do fmt.printfln("  %-3s %-28s err %4.1f dB  weight %.2f  H %v", voice.IPA[r.i].sym, voice.IPA[r.i].kind, r.err, r.ta, r.h)
		return
	}
	if len(os.args) >= 5 && os.args[1] == "--match" { // IN FROM TO [SCALE]: match a held note by its sound
		x := read_audio(os.args[2])
		from, _ := strconv.parse_f64(os.args[3])
		to, _ := strconv.parse_f64(os.args[4])
		b := voice.TENOR
		if len(os.args) > 5 {sc, _ := strconv.parse_f64(os.args[5]); b = voice.scale_tract(b, sc)}
		cut := x[int(from * voice.RATE):int(to * voice.RATE)]
		heard := voice.hear_full(cut)
		f0s := make([dynamic]f64)
		for h in heard do if h.voiced && !h.scream do append(&f0s, h.f0)
		slice.sort(f0s[:])
		f0 := f0s[len(f0s) / 2]
		want, _ := voice.note_features(cut, f0)
		ear := voice.sung(.AH, .Mix)
		ear.lung_pressure, ear.ta, ear.adduction, ear.jitter, ear.larynx, ear.twang = 4, 0, 0.28, 0.49, 0.47, 0.47
		ear.false_folds, ear.growl, ear.growl_tension = 0.62, 0.09, 0.39
		ear.tongue_pos, ear.tongue_height, ear.tongue_root, ear.jaw, ear.lip_open, ear.lip_spread, ear.cheeks = -0.97, 0.87, -0.85, 1, 1, 0.98, 1
		wide := ear
		wide.tongue_pos, wide.tongue_height, wide.tongue_root, wide.jaw, wide.lip_open, wide.larynx, wide.pharynx_squeeze, wide.lip_spread = 0.68, 0.99, -0.9, 1.38, 1.47, 1.67, 1, 0
		fitted := voice.with_vowel(voice.sung(.AH, .Mix), 26) // ɑ
		fitted.larynx, fitted.ta, fitted.adduction, fitted.lung_pressure = 1, 0.15, 0.72, 1.4
		starts := []voice.Gesture{ear, wide, fitted, voice.sung(.AH, .Belt)}
		names := []string{"your dials", "wide front", "fitted ɑ", "belt ah"}
		for s, i in starts {
			got, _ := voice.render_features(b, s, f0)
			fmt.printfln("start %-10s distance %.1f", names[i], voice.feature_distance(got, want))
		}
		t0 := time.tick_now()
		voice.MATCH_VERBOSE = true
		best, cost := voice.match_note(b, f0, want, starts, 900)
		got, _ := voice.render_features(b, best, f0)
		fmt.printfln("matched in %v: distance %.1f (cost %.1f)", time.tick_since(t0), voice.feature_distance(got, want), cost)
		fmt.printfln("  harmonics  want %v\n             got  %v", want.harm, got.harm)
		fmt.printfln("  bands      want %v got %v   gaps want %.1f got %.1f", want.bands, got.bands, want.depth, got.depth)
		g := best
		fmt.printfln("  dials: tongue %.2f height %.2f root %.2f jaw %.2f lips %.2f round %.2f smile %.2f larynx %.2f twang %.2f squeeze %.2f | weight %.2f closure %.2f jitter %.2f breath %.2f",
			g.tongue_pos, g.tongue_height, g.tongue_root, g.jaw, g.lip_open, g.lip_round, g.lip_spread, g.larynx, g.twang, g.pharynx_squeeze, g.ta, g.adduction, g.jitter, g.lung_pressure)
		v := new(voice.Voice)
		voice.init(v, b, best)
		v.pitch = f0
		y := make([]f32, voice.RATE * 2)
		voice.render(v, y)
		_ = voice.write_wav("/tmp/claude-1000/s/378340061833/scratchpad/matched.wav", y[voice.RATE / 4:])
		return
	}
	if len(os.args) >= 5 && os.args[1] == "--reach" { // F1 F2 F3 [SCALE]: can the tenor's mouth make these formants?
		want: [3]f64
		for k in 0 ..< 3 do want[k], _ = strconv.parse_f64(os.args[2 + k])
		b := voice.TENOR
		if len(os.args) > 5 {sc, _ := strconv.parse_f64(os.args[5]); b = voice.scale_tract(b, sc)}
		start := voice.NEUTRAL
		if len(os.args) > 6 {sq, _ := strconv.parse_f64(os.args[6]); start.pharynx_squeeze = sq}
		g, e := voice.fit_vowel(&b, want, start)
		got := voice.formants(&b, &g)
		fmt.printfln("want %v got [%.0f %.0f %.0f] err %.4f\n  tongue %.2f height %.2f root %.2f jaw %.2f lips %.2f round %.2f larynx %.2f", want, got[0], got[1], got[2], e, g.tongue_pos, g.tongue_height, g.tongue_root, g.jaw, g.lip_open, g.lip_round, g.larynx)
		return
	}
	if len(os.args) >= 4 && os.args[1] == "--adapt" { // FROM_HZ TO_HZ [field=value ...]: keep a sound's character at another pitch
		g := voice.sung(.AH, .Mix)
		from, _ := strconv.parse_f64(os.args[2])
		to, _ := strconv.parse_f64(os.args[3])
		b := voice.scale_tract(voice.TENOR, 0.93)
		for a in os.args[4:] {
			name, _, val := strings.partition(a, "=")
			v, _ := strconv.parse_f64(val)
			if name == "vowel" {for &iv, i in voice.IPA do if iv.sym == val do g = voice.with_vowel(g, i)}
			else do for f in reflect.struct_fields_zipped(voice.Gesture) do if f.name == name do (^f64)(uintptr(&g) + f.offset)^ = v
		}
		show :: proc(name: string, b: voice.Body, g: voice.Gesture, f0: f64) {
			b := b; g := g
			f := voice.formants(&b, &g)
			fmt.printfln("  %-8s f0 %4.0f  F1 %4.0f (%.2f×f0) F2 %4.0f | tongue %+.2f height %.2f root %+.2f jaw %.2f lips %.2f larynx %+.2f twang %.2f | weight %.2f closure %.2f jitter %.2f breath %.2f",
				name, f0, f[0], f[0] / f0, f[1], g.tongue_pos, g.tongue_height, g.tongue_root, g.jaw, g.lip_open, g.larynx, g.twang, g.ta, g.adduction, g.jitter, g.lung_pressure)
		}
		show("target", b, g, from)
		t0 := time.tick_now()
		a, c := voice.adapt_to_pitch(b, g, from, to)
		show("adapted", b, a, to)
		same, _ := voice.render_features(b, g, to)
		want, _ := voice.render_features(b, g, from)
		got, _ := voice.render_features(b, a, to)
		fmt.printfln("  character distance: same dials %.1f, adapted %.1f (cost %.1f, %v)", voice.character_distance(same, want), voice.character_distance(got, want), c, time.tick_since(t0))
		return
	}
	if len(os.args) >= 4 && os.args[1] == "--pitch" { // TARGET_HZ WAV...: how each stage of the pitch reader reads a held note
		want, _ := strconv.parse_f64(os.args[2])
		for path in os.args[3:] {
			x := read_audio(path)
			a := new(dsp.Analyser)
			dsp.init(a)
			n, raw_ok, oct_ok, fin_ok, unv := 0, 0, 0, 0, 0
			near :: proc(f: f32, want: f64) -> bool {return abs(12 * math.log2(f64(f) / want)) < 1.5}
			shown := 0
			for at := 0; at + dsp.FFT_N <= len(x); at += dsp.HOP {
				w := x[at:][:dsp.FFT_N]
				dsp.spectrum(a, w)
				p := dsp.yin(w[dsp.FFT_N - dsp.YIN_N:])
				n += 1
				if p <= 0 {unv += 1; continue}
				o := dsp.octave_check(a.db[:], p)
				f := dsp.high_octave_check(a.db[:], o)
				if near(p, want) do raw_ok += 1
				if near(o, want) do oct_ok += 1
				if near(f, want) do fin_ok += 1
				else if shown < 4 {
					shown += 1
					for k in 1 ..= 8 do fmt.printf(" %d:%.0f", k, dsp.db_at(a.db[:], p * f32(k)))
					fmt.println()
					fmt.printfln("   %.2f s: yin %.0f -> %.0f -> %.0f   H at want: %.0f %.0f %.0f %.0f dB; at want/2: %.0f, 1.5want: %.0f", f64(at) / dsp.SR, p, o, f, dsp.db_at(a.db[:], f32(want)), dsp.db_at(a.db[:], f32(2 * want)), dsp.db_at(a.db[:], f32(3 * want)), dsp.db_at(a.db[:], f32(4 * want)), dsp.db_at(a.db[:], f32(want / 2)), dsp.db_at(a.db[:], f32(1.5 * want)))
				}
			}
			fmt.printfln("%s: %d frames, %d unpitched; right after yin %d, after octave_check %d, final %d", filepath.base(path), n, unv, raw_ok, oct_ok, fin_ok)
		}
		return
	}
	if len(os.args) >= 3 && os.args[1] == "--quality" { // WAV...: the tone measures, every quarter second
		for path in os.args[2:] {
			x := read_audio(path)
			a := new(dsp.Analyser)
			dsp.init(a)
			q := new(dsp.Quality)
			dsp.quality_init(q)
			fmt.println(path)
			acc: [6][dynamic]f32
			for at := 0; at + dsp.FFT_N <= len(x); at += dsp.HOP {
				f := dsp.analyse(a, x[at:][:dsp.FFT_N])
				if f.voiced {
					t := dsp.quality(q, x[at:][:dsp.FFT_N], f.f0)
					for v, i in ([6]f32{f.f0, t.cpp, t.clear, t.alpha, f.ring, f.harm[0] - f.harm[1]}) do append(&acc[i], v)
				}
				if (at / dsp.HOP) % 25 == 24 && len(acc[0]) > 8 {
					fmt.printf("  %5.2f s", f64(at) / dsp.SR)
					for &c, i in acc {
						slice.sort(c[:])
						names := [6]string{"f0", "cpp", "clear", "alpha", "ring", "h1-h2"}
						fmt.printf("  %s %6.1f", names[i], c[len(c) / 2])
						clear(&c)
					}
					fmt.println()
				}
			}
		}
		return
	}
	if len(os.args) >= 5 && os.args[1] == "--siren" { // OUT.wav LOW HIGH [breathy=MIDI] [flip=MIDI] [vowel=SYM]: slide up and back (MIDI notes)
		g := voice.sung(.AH, .Mix)
		lo, _ := strconv.parse_f64(os.args[3])
		hi, _ := strconv.parse_f64(os.args[4])
		breathy, flip := 999.0, 999.0
		for a in os.args[5:] {
			name, _, val := strings.partition(a, "=")
			v, _ := strconv.parse_f64(val)
			switch name {
			case "breathy": breathy = v
			case "flip": flip = v
			case "vowel": for &iv, i in voice.IPA do if iv.sym == val do g = voice.with_vowel(g, i)
			}
		}
		v := new(voice.Voice)
		voice.init(v, voice.TENOR, g)
		SECS :: 10
		x := make([]f32, voice.RATE * SECS)
		for i := 0; i < len(x); i += 120 {
			t := f64(i) / voice.RATE
			u := t < 0.5 ? 0 : t > SECS - 0.5 ? 0 : 0.5 - 0.5 * math.cos(2 * math.PI * (t - 0.5) / (SECS - 1))
			m := lo + (hi - lo) * u
			h := g
			if m > breathy do h.breath_gap = 0.1
			if m > flip do m += 5
			v.target = h
			v.pitch = 440 * math.pow(2, (m - 69) / 12)
			voice.render(v, x[i:][:120])
		}
		_ = voice.write_wav(os.args[2], x)
		return
	}
	if len(os.args) >= 4 && os.args[1] == "--gesture" { // OUT.wav F0 [field=value ...] [body=N] [scale=K]: sing a held note
		g := voice.sung(.AH, .Mix)
		f0, _ := strconv.parse_f64(os.args[3])
		b := voice.TENOR
		for a in os.args[4:] {
			name, _, val := strings.partition(a, "=")
			v, _ := strconv.parse_f64(val)
			switch name {
			case "body": b = voice.PRESETS[clamp(int(v), 0, len(voice.PRESETS) - 1)]
			case "scale": b = voice.scale_tract(b, v)
			case "vowel": for &iv, i in voice.IPA do if iv.sym == val do g = voice.with_vowel(g, i)
			case:
				for f in reflect.struct_fields_zipped(voice.Gesture) do if f.name == name do (^f64)(uintptr(&g) + f.offset)^ = v
			}
		}
		v := new(voice.Voice)
		voice.init(v, b, g)
		v.pitch = f0
		x := make([]f32, voice.RATE * 2)
		voice.render(v, x)
		_ = voice.write_wav(os.args[2], x[voice.RATE / 2:])
		fmt.printfln("wrote %s: %v at %.0f Hz", os.args[2], g, f0)
		return
	}
	if len(os.args) >= 4 && os.args[1] == "--phrase" { // --phrase IN.pcm|wav OUT_PREFIX [FROM TO] [BODY]: mouth, folds, distortion
		phrase_file(os.args[2], os.args[3], os.args[4:])
		return
	}
	if len(os.args) >= 4 && os.args[1] == "--fit" { // --fit IN.pcm|IN.wav OUT_PREFIX [FROM TO] [BODY]
		fit_file(os.args[2], os.args[3], os.args[4:])
		return
	}
	if len(os.args) >= 4 && os.args[1] == "--say" { // --say TEXT OUT.wav [SLOWER]
		ph, unknown := voice.phonemes(os.args[2])
		if len(unknown) > 0 do fmt.eprintln("not in the dictionary:", unknown)
		tm := voice.SPEECH
		if len(os.args) > 4 {
			k := 1.0
			switch os.args[4] {case "1.3": k = 1.3; case "1.6": k = 1.6; case "2": k = 2}
			tm.vowel *= k; tm.stressed *= k; tm.consonant *= k; tm.fricative *= k; tm.closure *= k
		}
		tr := voice.speak(voice.TENOR, ph[:], voice.sung(.AH, .Speech), 120, tm)
		x := voice.render_track(&tr)
		_ = voice.write_wav(os.args[3], x)
		return
	}
	if len(os.args) != 2 {
		fmt.eprintln("usage: voicedemo DIR")
		os.exit(2)
	}
	dir := os.args[1]
	_ = os.make_directory_all(dir)
	t: Take
	using voice

	// 1. The nine vowels, tenor, mix voice, A3.
	start(&t, TENOR, sung(.AH, .Mix))
	for v in Vowel {
		perform(&t, sung(v, .Mix), 220, 0.9)
		rest(&t, 0.25)
	}
	save(&t, dir, "01_vowels_tenor.wav")

	// 2. Registers on "ah" at G4, where you're working: chest, mix, head, falsetto, belt.
	start(&t, TENOR, sung(.AH, .Chest))
	for r in ([]Register{.Chest, .Mix, .Head, .Falsetto, .Belt}) {
		perform(&t, sung(.AH, r), 392, 1.3)
		rest(&t)
	}
	save(&t, dir, "02_registers_G4.wav")

	// 3. A slow glide from C3 to C5 and back on "ah", mix voice, with more breath as it rises.
	start(&t, TENOR, sung(.AH, .Mix))
	lo, hi := sung(.AH, .Mix), sung(.AH, .Mix)
	lo.lung_pressure, hi.lung_pressure = 1.0, 2.2
	glide(&t, lo, hi, note(48), note(72), 3)
	glide(&t, hi, lo, note(72), note(48), 3)
	save(&t, dir, "03_siren_C3_C5.wav")

	// 4. Every voice type on "ah" in the middle of its own range.
	middles := [?]f64{note(48), note(50), note(52), note(55), note(57), note(57), note(60), note(60), note(62), note(65), note(67), note(69)}
	for &b, i in PRESETS {
		start(&t, b, sung(.AH, .Mix))
		perform(&t, sung(.AH, .Mix), middles[i], 1.2)
		rest(&t)
		fmt.printf("  %s at %.0f Hz\n", b.name, middles[i])
		save(&t, dir, fmt.tprintf("04_type_%02d.wav", i + 1))
	}

	// 5. The same note (C4) and vowel from five bodies: only the anatomy differs.
	for i in ([]int{0, 2, 4, 7, 10}) {
		start(&t, PRESETS[i], sung(.AH, .Head))
		perform(&t, sung(.AH, .Head), note(60), 1.2)
		rest(&t)
	}
	save(&t, dir, "05_same_C4_bass_bari_tenor_alto_soprano.wav")

	// 6. "I" as a diphthong (ah to ee) on E4, then held on each half.
	start(&t, TENOR, sung(.AH, .Mix))
	perform(&t, sung(.AH, .Mix), note(64), 0.45)
	glide(&t, sung(.AH, .Mix), sung(.EE, .Mix), note(64), note(64), 0.25)
	perform(&t, sung(.EE, .Mix), note(64), 0.4)
	rest(&t)
	save(&t, dir, "06_diphthong_I.wav")

	// 7. Throat and face settings on "ah", E4: neutral, twang, low larynx, high larynx, smile.
	start(&t, TENOR, sung(.AH, .Mix))
	twang, low, high, smile := sung(.AH, .Mix), sung(.AH, .Mix), sung(.AH, .Mix), sung(.AH, .Mix)
	twang.twang = 0.9
	low.larynx = -1
	high.larynx = 1
	smile.lip_spread, smile.cheeks = 1, 1
	for g in ([]Gesture{sung(.AH, .Mix), twang, low, high, smile}) {
		perform(&t, g, note(64), 1.1)
		rest(&t)
	}
	save(&t, dir, "07_neutral_twang_lowlarynx_highlarynx_smile.wav")

	// 8. Breathy, then rough (left and right folds tuned apart).
	start(&t, TENOR, sung(.AH, .Breathy))
	perform(&t, sung(.AH, .Breathy), note(57), 1.2)
	rest(&t)
	rough := sung(.AH, .Chest)
	rough.asymmetry, rough.lung_pressure = 0.6, 0.8
	start(&t, TENOR, rough) // pitch left to the folds, which is where the roughness appears
	perform(&t, rough, 0, 1.5)
	rest(&t)
	save(&t, dir, "08_breathy_then_rough.wav")

	// 9. The Chester tutorial on "ah" at E4: mix, then yawn, twang, nose nasality, angry dog, smile, constricted.
	start(&t, TENOR, sung(.AH, .Mix))
	perform(&t, sung(.AH, .Mix), note(64), 1)
	rest(&t)
	for tq in ([]Technique{.Yawn, .Twang, .Nasal, .Angry_Dog, .Smile, .Constricted}) {
		perform(&t, with(sung(.AH, .Mix), tq), note(64), 1)
		rest(&t)
	}
	save(&t, dir, "09_chester_tones_E4.wav")

	// 10. Fry, then fry distortion on G4 in mix with twang: clean, fry distortion, heavy.
	fry := sung(.AH, .Fry)
	start(&t, TENOR, fry)
	perform(&t, fry, 0, 1.5)
	rest(&t)
	save(&t, dir, "10a_fry.wav")
	base := with(sung(.AH, .Mix), .Twang)
	base.lung_pressure = 2
	start(&t, TENOR, base)
	for g in ([]Gesture{base, with(base, .Fry_Distortion), with(base, .Heavy_Distortion)}) {
		perform(&t, g, note(67), 1.3)
		rest(&t)
	}
	save(&t, dir, "10b_G4_clean_fry_distortion_heavy.wav")

	// 11. His register exercise on one note (F4): flip between head and chest, faster and faster.
	start(&t, TENOR, sung(.AH, .Head))
	for k in 0 ..< 12 {
		d := 0.45 - 0.03 * f64(k)
		perform(&t, sung(.AH, .Head), note(65), d)
		perform(&t, sung(.AH, .Chest), note(65), d)
	}
	perform(&t, sung(.AH, .Mix), note(65), 1)
	rest(&t)
	save(&t, dir, "11_head_chest_flips_F4.wav")

	// 12. Speech, then the same words sung.
	for line, i in ([]string{"I heard a knock upon my door the other day.", "I'm tired of being what you want me to be."}) {
		ph, unknown := phonemes(line)
		if len(unknown) > 0 do fmt.println("  not in the dictionary:", unknown)
		tr := speak(TENOR, ph[:], sung(.AH, .Mix), 125)
		x := render_track(&tr)
		_ = write_wav(fmt.tprintf("%s/12_spoken_%d.wav", dir, i + 1), x)
		fmt.printfln("12_spoken_%d.wav             %.1f s", i + 1, f64(len(x)) / RATE)
		delete(x)
		delete(tr.keys)
	}
	{
		ph, _ := phonemes("I'm tired of being what you want me to be")
		// One note per vowel.
		notes := []string{"E4", "E4", "D4", "E4", "E4", "G4", "E4", "D4", "D4", "B3", "B3"}
		pitch := make([]f64, len(notes))
		length := make([]f64, len(notes))
		for n, i in notes {pitch[i] = note_hz(n); length[i] = i == len(notes) - 1 ? 0.9 : 0.28}
		tr := speak(TENOR, ph[:], with(sung(.AH, .Mix), .Twang), 0, prosody = {pitch = pitch, length = length})
		x := render_track(&tr)
		_ = write_wav(fmt.tprintf("%s/13_sung_line.wav", dir), x)
		fmt.printfln("13_sung_line.wav             %.1f s", f64(len(x)) / RATE)
		g := with(with(sung(.AH, .Mix), .Twang), .Fry_Distortion)
		tr2 := speak(TENOR, ph[:], g, 0, prosody = {pitch = pitch, length = length})
		x2 := render_track(&tr2)
		_ = write_wav(fmt.tprintf("%s/14_sung_line_distorted.wav", dir), x2)
		fmt.printfln("14_sung_line_distorted.wav   %.1f s", f64(len(x2)) / RATE)
		g3 := with(sung(.AH, .Chest), .Growl)
		tr3 := speak(TENOR, ph[:], g3, 0, prosody = {pitch = pitch, length = length})
		x3 := render_track(&tr3)
		_ = write_wav(fmt.tprintf("%s/15_sung_line_growl.wav", dir), x3)
		fmt.printfln("15_sung_line_growl.wav       %.1f s", f64(len(x3)) / RATE)
	}
}

// fit_file: fit the articulatory voice to a stretch of a recording (48 kHz, stereo 16-bit .pcm as the app
// stores songs and takes, or a 16-bit .wav) and write the fit, its resynthesis and the original stretch.
fit_file :: proc(path, out: string, rest: []string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("can't read", path)
		os.exit(1)
	}
	x: [dynamic]f32
	if strings.has_suffix(path, ".wav") {
		ch := int(data[22])
		pcm := slice.reinterpret([]i16, data[44:])
		for i := 0; i + ch <= len(pcm); i += ch do append(&x, f32(pcm[i]) / 32768)
	} else {
		pcm := slice.reinterpret([][2]i16, data)
		for v in pcm do append(&x, (f32(v[0]) + f32(v[1])) / 65536)
	}
	from, to := 0.0, f64(len(x)) / voice.RATE
	body := voice.TENOR
	if len(rest) >= 2 {
		from, _ = strconv.parse_f64(rest[0])
		to, _ = strconv.parse_f64(rest[1])
	}
	if len(rest) >= 3 {
		n, _ := strconv.parse_int(rest[2])
		body = voice.PRESETS[clamp(n, 0, len(voice.PRESETS) - 1)]
	}
	cut := x[clamp(int(from * voice.RATE), 0, len(x)):clamp(int(to * voice.RATE), 0, len(x))]
	heard := hear(cut)
	tr, made := voice.fit_track(body, heard)
	y := voice.render_track(&tr)
	_ = voice.write_wav(fmt.tprintf("%s_original.wav", out), cut)
	_ = voice.write_wav(fmt.tprintf("%s_fit.wav", out), y)
	_ = voice.save_track(&tr, fmt.tprintf("%s.json", out))
	fmt.printfln("%s, %.2f-%.2f s, as a %s", path, from, to, body.name)
	fmt.println("  time   pitch   heard F1  F2    fit F1  F2  | tongue pos  height  root   jaw  lips round larynx")
	for h, i in heard {
		if i % 5 != 0 || !h.voiced do continue
		g, _ := voice.at(&tr, f64(i) * 0.01)
		fmt.printfln("  %4.2f  %4.0f    %4.0f %4.0f    %4.0f %4.0f  |  %+5.2f    %4.2f  %+5.2f  %4.2f  %4.2f  %4.2f  %+5.2f",
			f64(i) * 0.01, h.f0, h.forms[0], h.forms[1], made[i][0], made[i][1], g.tongue_pos, g.tongue_height, g.tongue_root, g.jaw, g.lip_open, g.lip_round, g.larynx)
	}
	fmt.printfln("wrote %s.json, %s_fit.wav, %s_original.wav", out, out, out)
}

read_audio :: proc(path: string) -> []f32 {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("can't read", path)
		os.exit(1)
	}
	x: [dynamic]f32
	if strings.has_suffix(path, ".wav") {
		ch := int(data[22])
		pcm := slice.reinterpret([]i16, data[44:])
		for i := 0; i + ch <= len(pcm); i += ch do append(&x, f32(pcm[i]) / 32768)
	} else {
		pcm := slice.reinterpret([][2]i16, data)
		for v in pcm do append(&x, (f32(v[0]) + f32(v[1])) / 65536)
	}
	return x[:]
}

phrase_file :: proc(path, out: string, rest: []string) {
	x := read_audio(path)
	from, to := 0.0, f64(len(x)) / voice.RATE
	body := voice.TENOR
	if len(rest) >= 2 {
		from, _ = strconv.parse_f64(rest[0])
		to, _ = strconv.parse_f64(rest[1])
	}
	if len(rest) >= 3 {
		n, _ := strconv.parse_int(rest[2])
		body = voice.PRESETS[clamp(n, 0, len(voice.PRESETS) - 1)]
	}
	cut := x[clamp(int(from * voice.RATE), 0, len(x)):clamp(int(to * voice.RATE), 0, len(x))]
	t0 := time.tick_now()
	pf := new(voice.Phrase_Fit)
	voice.fit_phrase(body, cut, 16, pf)
	fmt.printfln("%s %.2f-%.2f s: %d pieces fitted in %v; tract %.2f× the %s", path, from, to, len(pf.pieces), time.tick_since(t0), pf.scale, body.name)
	fmt.println("  time    f0   F1   F2   F3  vowel  | weight closure twang false growl | rough(heard) err dB")
	for p in pf.pieces {
		mid := (p.from + p.to) / 2
		h := pf.heard[mid]
		fmt.printfln("  %5.2f  %4.0f %4.0f %4.0f %4.0f  %-5s  |  %.2f   %.2f   %.2f   %.2f  %.2f  |  %5.1f   %4.1f",
			from + f64(mid) * 0.01, p.f0, h.forms[0], h.forms[1], h.forms[2], p.vowel >= 0 ? fmt.tprintf("%s*", voice.IPA[p.vowel].sym) : ipa_of(&pf.body, h.forms), p.g.ta, p.g.adduction, p.g.twang, p.g.false_folds, p.g.growl, p.rough, min(p.err, 99))
	}
	if os.get_env("FRAMES", context.temp_allocator) != "" {
		for h, i in pf.heard do if i % 4 == 0 do fmt.printfln("  frame %5.2f %s level %5.1f f0 %4.0f F %4.0f %4.0f %4.0f rough %5.1f ring %5.1f", from + f64(i) * 0.01, h.voiced ? "V" : "-", h.level, h.f0, h.forms[0], h.forms[1], h.forms[2], h.rough, h.ring)
	}
	y := voice.render_track(&pf.track)
	_ = voice.write_wav(fmt.tprintf("%s_original.wav", out), cut)
	_ = voice.write_wav(fmt.tprintf("%s_fit.wav", out), y)
	_ = voice.save_track(&pf.track, fmt.tprintf("%s.json", out))
	fmt.printfln("wrote %s.json, %s_fit.wav, %s_original.wav", out, out, out)
}

ipa_of :: proc(b: ^voice.Body, f: [3]f64) -> string {
	@(static) hz: [len(voice.IPA)][3]f64
	@(static) done: bool
	if !done {
		for &v, i in voice.IPA {g := v.g; hz[i] = voice.formants(b, &g)}
		done = true
	}
	if f[0] <= 0 do return "-"
	best, _, _ := voice.nearest_vowel(hz[:], f)
	return voice.IPA[best].sym
}

hear :: proc(x: []f32) -> []voice.Heard {
	a := new(dsp.Analyser)
	dsp.init(a)
	out := make([dynamic]voice.Heard)
	padded := make([]f32, len(x) + dsp.FFT_N)
	copy(padded[dsp.FFT_N - dsp.CENTRE:], x)
	for at := 0; at + dsp.FFT_N <= len(padded); at += dsp.HOP {
		f := dsp.analyse(a, padded[at:][:dsp.FFT_N])
		append(&out, voice.Heard{voiced = f.voiced, level = f64(f.level), f0 = f64(f.f0), forms = {f64(f.forms[0]), f64(f.forms[1]), f64(f.forms[2])}})
	}
	return out[:]
}
