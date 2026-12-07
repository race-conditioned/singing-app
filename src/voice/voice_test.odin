package voice

import "../dsp"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:testing"

uniform :: proc(n: ^Net, b: ^Body, length, area: f64) {
	sh: Shape
	sh.length = length
	for &a in sh.area do a = area
	sh.velum_at, sh.epi_at = 20, 4
	net_init(n, 96000)
	net_params(n, b, &sh)
}

@(test)
uniform_tube_resonates_at_odd_quarter_waves :: proc(t: ^testing.T) {
	n := new(Net)
	defer free(n)
	b := TENOR
	b.piriform_area = 0 // no side branch: the textbook tube
	uniform(n, &b, 17.5, 3)
	n.L[PIR0] = 0
	f: [4]f64
	peaks(n, 150, 5000, f[:])
	fmt.println("uniform 17.5 cm:", f)
	for want, k in ([]f64{500, 1500, 2500}) do testing.expectf(t, abs(f[k] - want) / want < 0.06, "F%d %v, want about %v", k + 1, f[k], want)
}

// sing renders a voice for secs and returns the second half.
sing :: proc(b: Body, g: Gesture, pitch: f64, secs := 0.6) -> []f32 {
	v := new(Voice)
	defer free(v)
	init(v, b, g)
	v.pitch = pitch
	x := make([]f32, int(secs * RATE))
	render(v, x)
	h := len(x) / 2
	copy(x, x[h:])
	return x[:len(x) - h]
}

Measure :: struct {
	f0, cq, h1h2, peak, rms: f64,
	forms: [3]f32, // read from the sound by the app's analyser
	want:  [3]f64, // from the tube itself
}

// measure sings a gesture and reads it back: pitch and formants as the app hears them, closed quotient from
// the glottal flow, and the difference between the first two harmonics.
measure :: proc(b: Body, g: Gesture, pitch: f64, secs := 0.5) -> (m: Measure) {
	v := new(Voice)
	defer free(v)
	init(v, b, g)
	v.pitch = pitch
	x := make([]f32, int(secs * RATE))
	defer delete(x)
	render(v, x[:len(x) - dsp.FFT_N])
	closed, total: int
	for i in len(x) - dsp.FFT_N ..< len(x) {
		render(v, x[i:][:1])
		total += 1
		if v.net.U_g < 5e-6 do closed += 1 // below 5 cm³/s
	}
	m.cq = f64(closed) / f64(total)
	w := x[len(x) - dsp.FFT_N:]
	for s in w {m.peak = max(m.peak, abs(f64(s))); m.rms += f64(s) * f64(s)}
	m.rms = math.sqrt(m.rms / f64(len(w)))
	a := new(dsp.Analyser)
	defer free(a)
	dsp.init(a)
	f: dsp.Frame
	for at := len(x) - dsp.FFT_N - 6 * dsp.HOP; at + dsp.FFT_N <= len(x); at += dsp.HOP do f = dsp.analyse(a, x[at:][:dsp.FFT_N])
	m.f0 = f64(f.f0)
	m.forms = f.forms
	m.h1h2 = f64(f.harm[0] - f.harm[1])
	m.want = formants(&v.body, &v.now)
	return
}

// Peterson & Barney (1952), averages for men and women.
PB_MEN := [?][3]f64{{270, 2290, 3010}, {390, 1990, 2550}, {530, 1840, 2480}, {660, 1720, 2410}, {730, 1090, 2440}, {570, 840, 2410}, {440, 1020, 2240}, {300, 870, 2240}, {640, 1190, 2390}}
PB_WOMEN := [?][3]f64{{310, 2790, 3310}, {430, 2480, 3070}, {610, 2330, 2990}, {860, 2050, 2850}, {850, 1220, 2810}, {590, 920, 2710}, {470, 1160, 2680}, {370, 950, 2670}, {760, 1400, 2780}}
PB_NAMES := [?]string{"i (heed)", "ɪ (hid)", "ɛ (head)", "æ (had)", "ɑ (hod)", "ɔ (hawed)", "ʊ (hood)", "u (who'd)", "ʌ (hud)"}

@(test)
vowels_are_reachable :: proc(t: ^testing.T) {
	bodies := [2]Body{TENOR, PRESETS[10]}
	tables := [2][]([3]f64){PB_MEN[:], PB_WOMEN[:]}
	for b, bi in bodies {
		b := b
		for want, i in tables[bi] {
			g, _ := fit_vowel(&b, want)
			got := formants(&b, &g)
			fmt.printfln("%-18s %-10s want %v got %.0f  pos %.2f ht %.2f root %.2f jaw %.2f lips %.2f round %.2f lar %.2f",
				b.name, PB_NAMES[i], want, got, g.tongue_pos, g.tongue_height, g.tongue_root, g.jaw, g.lip_open, g.lip_round, g.larynx)
			for k in 0 ..< 2 do testing.expectf(t, abs(got[k] / want[k] - 1) < 0.08, "%s %s F%d %.0f, want %.0f", b.name, PB_NAMES[i], k + 1, got[k], want[k])
		}
	}
}


@(test)
pitch_comes_out_where_asked :: proc(t: ^testing.T) {
	cases := [?]struct {r: Register, notes: []f64} {
		{.Chest, {110, 196, 262, 392}},
		{.Mix, {196, 330, 440}},
		{.Head, {262, 392, 523}},
		{.Falsetto, {262, 392, 523}},
		{.Belt, {196, 392, 466}},
	}
	for c in cases {
		for p in c.notes {
			m := measure(TENOR, sung(.AH, c.r), p, 0.4)
			testing.expectf(t, abs(m.f0 / p - 1) < 0.01, "%v at %v Hz: sang %.1f", c.r, p, m.f0)
		}
	}
}

@(test)
registers_differ_at_the_folds :: proc(t: ^testing.T) {
	cq: [Register]f64
	for r in ([]Register{.Chest, .Head, .Falsetto}) {
		m := measure(TENOR, sung(.AH, r), 196, 0.4)
		cq[r] = m.cq
	}
	fmt.printfln("closed for: chest %.2f head %.2f falsetto %.2f of each cycle", cq[.Chest], cq[.Head], cq[.Falsetto])
	testing.expect(t, cq[.Falsetto] < 0.05, "falsetto shouldn't close fully")
	testing.expect(t, cq[.Head] < cq[.Chest] - 0.03, "head voice should close for less of each cycle than chest")
}

@(test)
simulation_rings_at_the_tubes_formants :: proc(t: ^testing.T) {
	// Push one sample of air into the closed-glottis tract and listen to it ring: its peaks must be the
	// formants that the frequency-domain solver reports for the same tube.
	N :: 16384
	for v in Vowel {
		n := new(Net)
		defer free(n)
		net_init(n, INNER)
		b := TENOR
		g := VOWELS[v]
		sh := shape(&b, &g)
		net_params(n, &b, &sh)
		want: [3]f64
		peaks(n, 150, 5000, want[:])
		x := make([]complex64, N)
		defer delete(x)
		for i in 0 ..< N {
			n.inject = i == 0 ? 1e-3 : 0
			x[i] = complex(f32(net_step(n, {}, 0)), 0)
		}
		tw := make([]complex64, N / 2)
		defer delete(tw)
		for i in 0 ..< N / 2 {
			a := -2 * math.PI * f64(i) / N
			tw[i] = complex(f32(math.cos(a)), f32(math.sin(a)))
		}
		dsp.fft(x, tw)
		// The output is the rate of change of flow; divide by frequency to get flow, as the solver reports.
		HZ := f64(INNER) / N
		mag := make([]f64, N / 2)
		defer delete(mag)
		for i in 1 ..< N / 2 do mag[i] = math.ln(f64(abs(x[i])) / (f64(i) * HZ) + 1e-30)
		got: [3]f64
		k := 0
		for i in int(150 / HZ) ..< int(5000 / HZ) {
			// A real peak stands 3 dB (0.35 in ln) above the lowest point within 250 Hz on each side; this
			// skips ripples in broad valleys.
			w := int(250 / HZ)
			lo_l, lo_r := mag[i], mag[i]
			for j in max(1, i - w) ..< i do lo_l = min(lo_l, mag[j])
			for j in i + 1 ..= i + w do lo_r = min(lo_r, mag[j])
			if k < 3 && mag[i] > mag[i - 1] && mag[i] >= mag[i + 1] && mag[i] - lo_l > 0.35 && mag[i] - lo_r > 0.35 {
				d := mag[i - 1] - 2 * mag[i] + mag[i + 1]
				got[k] = (f64(i) + 0.5 * (mag[i - 1] - mag[i + 1]) / d) * HZ
				k += 1
			}
		}
		for j in 0 ..< 2 do testing.expectf(t, abs(got[j] / want[j] - 1) < 0.02, "%s: rings at %.0f, solver says %.0f", VOWEL_NAMES[v], got, want)
		// F3 can be a weak, broad bump (ee's is): only ask for a local peak near it.
		near := false
		for i in int(0.98 * want[2] / HZ) ..= int(1.02 * want[2] / HZ) do near ||= mag[i] > mag[i - 1] && mag[i] >= mag[i + 1]
		testing.expectf(t, near, "%s: no peak near F3 %.0f", VOWEL_NAMES[v], want[2])
	}
}

@(test)
bigger_bodies_sound_lower :: proc(t: ^testing.T) {
	order := [?]int{0, 2, 4, 7, 11} // bass, baritone, lyric tenor, contralto, light soprano
	prev: [3]f64
	for i in order {
		b := PRESETS[i]
		g := VOWELS[.AH]
		f := formants(&b, &g)
		testing.expectf(t, f[0] > prev[0] && f[1] > prev[1], "%s: ah at %v, not above the voice before (%v)", b.name, f, prev)
		prev = f
	}
}

@(test)
resonances_below_the_folds :: proc(t: ^testing.T) {
	// Measured in adults with accelerometers: men about 530-620 and 1300-1500 Hz, women about 620-720 and
	// 1450-1750 Hz (Cranen & Boves 1987; Chi & Sonderegger 2007; Lulich 2010).
	cases := [?]struct {b: int, lo1, hi1, lo2, hi2: f64} {{0, 500, 620, 1250, 1500}, {4, 530, 640, 1300, 1550}, {10, 620, 740, 1450, 1800}}
	for c in cases {
		b := PRESETS[c.b]
		n := new(Net)
		defer free(n)
		net_init(n, INNER)
		g := NEUTRAL
		sh := shape(&b, &g)
		net_params(n, &b, &sh)
		f: [2]f64
		peaks(n, 200, 3000, f[:], below = true)
		testing.expectf(t, f[0] > c.lo1 && f[0] < c.hi1 && f[1] > c.lo2 && f[1] < c.hi2, "%s: %v", b.name, f)
	}
}

// Probes print what the model does rather than check it; they wrote the vowel table and tuned the airway.
// Run with -define:VOICE_PROBES=true.
// subharmonic_db: energy halfway between harmonics (at k+½ times f0) relative to the harmonics, dB.
subharmonic_db :: proc(x: []f32, f0: f64) -> f64 {
	a := new(dsp.Analyser)
	defer free(a)
	dsp.init(a)
	dsp.spectrum(a, x[len(x) - dsp.FFT_N:])
	h, s: f64
	for k in 1 ..= 6 {
		h += math.pow(10, f64(dsp.db_at(a.db[:], f32(f64(k) * f0))) / 10)
		s += math.pow(10, f64(dsp.db_at(a.db[:], f32((f64(k) + 0.5) * f0))) / 10)
	}
	return 10 * math.log10(s / h)
}

@(test)
fry_pulses_slowly_and_unevenly :: proc(t: ^testing.T) {
	v := new(Voice)
	defer free(v)
	init(v, TENOR, sung(.AH, .Fry))
	x := make([]f32, RATE)
	defer delete(x)
	render(v, x) // a second to settle
	pulses, last, was := 0, 0, false
	gaps: [dynamic]int
	defer delete(gaps)
	for i in 0 ..< RATE / 2 {
		render(v, x[i:][:1])
		open := v.net.U_g > 20e-6
		if open && !was {
			if last > 0 do append(&gaps, i - last)
			last = i
			pulses += 1
		}
		was = open
	}
	lo, hi := max(int), 0
	for gp in gaps {lo = min(lo, gp); hi = max(hi, gp)}
	fmt.printfln("fry: %d pulses in 0.5 s, gaps %.1f to %.1f ms", pulses, f64(lo) / RATE * 1000, f64(hi) / RATE * 1000)
	testing.expect(t, pulses >= 10 && pulses <= 40, "fry should pulse at roughly 20-80 Hz")
	testing.expect(t, f64(hi) > 1.5 * f64(lo), "fry pulses should be uneven")
}

@(test)
false_folds_add_grit_and_keep_the_note :: proc(t: ^testing.T) {
	for p in ([]f64{196, 392}) {
		clean := sung(.AH, .Mix)
		clean.lung_pressure = 2
		grit := with(clean, .Heavy_Distortion)
		a := sing(TENOR, clean, p, 0.5)
		defer delete(a)
		b := sing(TENOR, grit, p, 0.5)
		defer delete(b)
		sa, sb := subharmonic_db(a, p), subharmonic_db(b, p)
		fmt.printfln("%v Hz: between harmonics %.1f dB clean, %.1f dB with false folds", p, sa, sb)
		testing.expectf(t, sa < -35 && sb > -15, "%v Hz: clean %.1f, grit %.1f", p, sa, sb)
	}
}

when #config(VOICE_PROBES, false) {

	@(test)
	print_vowel_presets :: proc(t: ^testing.T) {
		b := TENOR
		for want, i in PB_MEN {
			g, _ := fit_vowel(&b, want, larynx = false)
			got := formants(&b, &g)
			fmt.printfln("\t{{tongue_pos = %.2f, tongue_height = %.2f, tongue_root = %.2f, jaw = %.2f, lip_open = %.2f, lip_round = %.2f}}, // %s %.0f", g.tongue_pos, g.tongue_height, g.tongue_root, g.jaw, g.lip_open, g.lip_round, PB_NAMES[i], got)
		}
	}


	@(test)
	print_voice_types :: proc(t: ^testing.T) {
		for &b in PRESETS {
			fmt.printf("%-20s", b.name)
			for v in ([]Vowel{.EE, .AH, .OO}) {
				g := VOWELS[v]
				fmt.printf("  %s %.0f", VOWEL_NAMES[v][:2], formants(&b, &g))
			}
			neutral := NEUTRAL
			n: Net
			net_init(&n, INNER)
			sh := shape(&b, &neutral)
			net_params(&n, &b, &sh)
			sg: [3]f64
			peaks(&n, 200, 3000, sg[:], below = true)
			fmt.printfln("  below folds %.0f", sg)
		}
	}
	NEUTRAL_G := NEUTRAL


	@(test)
	probe_asymmetry :: proc(t: ^testing.T) {
		for lp in ([]f64{0.8, 1.8, 3}) {
			fmt.printf("%.1f kPa:", lp)
			for a in ([]f64{0, 0.4, 0.6, 0.8, 1}) {
				g := sung(.AH, .Chest)
				g.asymmetry, g.lung_pressure = a, lp
				x := sing(TENOR, g, 0, 0.5)
				defer delete(x)
				m := measure(TENOR, g, 0, 0.5)
				fmt.printf("  a %.1f: f0 %.0f sub %.1f dB", a, m.f0, subharmonic_db(x, m.f0))
			}
			fmt.println()
		}
	}




}


when #config(VOICE_PROBES, false) {
	// The app's analyser, listening to the simulation, against the formants the tube is shaped for. On
	// 2026-12-05 it misread oo and aw at 110-147 Hz by 50-170% and found nothing in ee below 262 Hz.
	@(test)
	probe_analyser :: proc(t: ^testing.T) {
		for v in ([]Vowel{.AH, .AW, .UH, .UH_HOOD, .OO, .EE, .EH}) {
			fmt.printf("%-12s", VOWEL_NAMES[v])
			for p in ([]f64{110, 147, 196, 262, 330, 392}) {
				m := measure(TENOR, sung(v, .Mix), p, 0.35)
				fmt.printf(" | %3.0f: F1 %+4.0f%% F2 %+4.0f%%", p, 100 * (f64(m.forms[0]) / m.want[0] - 1), 100 * (f64(m.forms[1]) / m.want[1] - 1))
			}
			fmt.println()
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_false_folds :: proc(t: ^testing.T) {
		for pitch in ([]f64{196, 392}) do for tension in ([]f64{0, 0.15, 0.3}) {
			fmt.printf("%v Hz tension %.2f:", pitch, tension)
			for sq in ([]f64{0, 0.8, 0.85, 0.9, 0.95}) {
				g := sung(.AH, .Mix)
				g.false_folds, g.false_tension, g.lung_pressure = sq, tension, 2
				x := sing(TENOR, g, pitch, 0.5)
				defer delete(x)
				rms: f64
				for s in x do rms += f64(s) * f64(s)
				fmt.printf("  sq %.2f: sub %5.1f dB", sq, subharmonic_db(x, pitch))
			}
			fmt.println()
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_false_pitch :: proc(t: ^testing.T) {
		cases := [?][2]f64{{0, 0}, {0.85, 0}, {0.9, 0}, {0.95, 0.3}, {0.75, 0.6}, {0.9, 0.6}}
		for c in cases {
			g := sung(.AH, .Mix)
			g.false_folds, g.false_tension, g.lung_pressure = c[0], c[1], 2
			v := new(Voice)
			defer free(v)
			init(v, TENOR, g)
			v.pitch = 196
			x := make([]f32, RATE / 2)
			defer delete(x)
			render(v, x)
			// Period-to-period variation of the true folds.
			m := measure(TENOR, g, 196, 0.5)
			fmt.printfln("squeeze %.2f tension %.1f: folds at %.0f Hz, heard %.0f Hz, false folds open %.2f mm2, sub %.1f dB", c[0], c[1], v.folds.f0, m.f0, v.net.false_area * 1e6, subharmonic_db(x, 196))
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_fry :: proc(t: ^testing.T) {
		cases: [dynamic][3]f64
		defer delete(cases)
		for ta in ([]f64{0.3, 0.6}) do for add in ([]f64{0.55, 0.7, 0.85}) do for lp in ([]f64{0.3, 0.6}) do append(&cases, [3]f64{ta, add, lp})
		for c in cases {
			g := sung(.AH, .Chest)
			g.ct, g.ta, g.adduction, g.lung_pressure, g.asymmetry = -0.5, c[0], c[1], c[2], 0.3
			v := new(Voice)
			defer free(v)
			init(v, TENOR, g)
			x := make([]f32, RATE)
			defer delete(x)
			render(v, x)
			// Pulse-to-pulse periods of the glottal flow, as a list.
			periods: [dynamic]f64
			defer delete(periods)
			last, was_open := 0, false
			for i in 0 ..< RATE / 2 {
				render(v, x[i:][:1])
				open := v.net.U_g > 20e-6
				if open && !was_open {
					if last > 0 do append(&periods, f64(i - last) / RATE * 1000)
					last = i
				}
				was_open = open
			}
			fmt.printf("ta %.1f add %.2f %.2f kPa: %d pulses in 0.5 s, periods ms:", c[0], c[1], c[2], len(periods))
			for p, i in periods do if i < 10 do fmt.printf(" %.1f", p)
			fmt.println()
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_twang :: proc(t: ^testing.T) {
		b := TENOR
		for tq, i in ([]Maybe(Technique){nil, .Yawn, .Twang}) {
			g := sung(.AH, .Mix)
			if x, ok := tq.?; ok do apply(&g, x)
			n := new(Net)
			defer free(n)
			net_init(n, INNER)
			sh := shape(&b, &g)
			net_params(n, &b, &sh)
			names := []string{"mix", "yawn", "twang"}
			fmt.printf("%-6s", names[i])
			for f in ([]f64{500, 1000, 1500, 2000, 2500, 3000, 3500, 4000}) do fmt.printf(" %4.0f:%6.1f", f, 20 * math.log10(response(n, f)))
			fmt.printfln("  epi %.2f cm2 pharynx %.2f", sh.area[2], sh.area[12])
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_low_chest :: proc(t: ^testing.T) {
		v := new(Voice)
		defer free(v)
		init(v, TENOR, sung(.AH, .Chest))
		v.pitch = 110
		x := make([]f32, 2400)
		defer delete(x)
		for i in 0 ..< 10 {
			render(v, x)
			fmt.printfln("%3d ms: ct %.2f tune %.2f folds %.0f Hz k1 %.1f", i * 50, v.now.ct, v.folds.tune, v.folds.f0, v.folds.k[0][0])
		}
	}
}

// Frame-by-frame view of a spoken track, every 10 ms: voicing (glottal flow swing), loudness, hiss share above
// 4 kHz, and pressure in the mouth just behind the lips.
Speech_Frame :: struct {
	t, swing, rms, hiss, mouth: f64,
}

speech_frames :: proc(tr: ^Track) -> []Speech_Frame {
	v := new(Voice)
	defer free(v)
	g0, _ := at(tr, 0)
	init(v, tr.body, g0)
	n := int((length(tr) + 0.1) * RATE)
	HOP :: RATE / 100
	out := make([dynamic]Speech_Frame)
	x: [HOP]f32
	hp: f64
	for i := 0; i + HOP <= n; i += HOP {
		lo, hi: f64 = 1e9, -1e9
		rms, hiss, mouth: f64
		for k in 0 ..< HOP / 24 {
			v.target, v.pitch = at(tr, f64(i + k * 24) / RATE)
			render(v, x[k * 24:][:24])
			lo = min(lo, v.net.U_g)
			hi = max(hi, v.net.U_g)
			mouth = max(mouth, v.net.P[LIPS - 3])
		}
		prev := x[0]
		for s in x {
			rms += f64(s) * f64(s)
			// crude high-pass: first difference twice emphasises the top octaves
			d := f64(s - prev)
			hp = d
			hiss += hp * hp
			prev = s
		}
		append(&out, Speech_Frame{f64(i) / RATE, (hi - lo) * 1e6, rms, hiss / max(rms, 1e-12), mouth})
	}
	return out[:]
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_consonants :: proc(t: ^testing.T) {
		for word in ([]string{"AA P AA", "AA B AA", "AA M AA", "AA S AA", "AA T AA"}) {
			ph := strings.split(word, " ", context.temp_allocator)
			tr := speak(TENOR, ph, sung(.AH, .Mix), 130)
			defer delete(tr.keys)
			fr := speech_frames(&tr)
			defer delete(fr)
			fmt.printfln("== %s", word)
			for f in fr do if f.t > 0.12 && f.t < 0.42 do fmt.printfln("  %3.0f ms  voicing %5.0f cm3/s  level %6.1f dB  hiss %5.2f  mouth %5.0f Pa", f.t * 1000, f.swing, 10 * math.log10(f.rms / 480 + 1e-12), f.hiss, f.mouth)
		}
	}
}

@(test)
consonants_bend_the_formants_the_known_ways :: proc(t: ^testing.T) {
	// Formants a moment after release (the closure at 70%) against the vowel itself.
	b := TENOR
	release :: proc(b: ^Body, v: Vowel, c: string) -> [3]f64 {
		g := VOWELS[v]
		constrict(&g, c)
		g.lips_closed *= 0.75
		g.tongue_tip *= 0.75
		g.tongue_back *= 0.75
		return formants(b, &g)
	}
	for v in ([]Vowel{.AH, .EH, .OO}) {
		g := VOWELS[v]
		vowel := formants(&b, &g)
		fb, fd, fg := release(&b, v, "B"), release(&b, v, "D"), release(&b, v, "G")
		fmt.printfln("%-12s vowel F2 %4.0f | after b %4.0f  d %4.0f  g %4.0f (F3 %4.0f, gap %4.0f)", VOWEL_NAMES[v], vowel[1], fb[1], fd[1], fg[1], fg[2], fg[2] - fg[1])
		// Labial: everything lower, so F2 rises into the vowel.
		testing.expectf(t, fb[1] < vowel[1], "%s: F2 after b %v should be below the vowel's %v", VOWEL_NAMES[v], fb[1], vowel[1])
		// Velar: F2 and F3 pinched together, closer than in the vowel (before front and central vowels; before
		// back rounded ones the closure moves back and the pinch goes).
		if v != .OO do testing.expectf(t, fg[2] - fg[1] < vowel[2] - vowel[1], "%s: no velar pinch (%v vs %v)", VOWEL_NAMES[v], fg[2] - fg[1], vowel[2] - vowel[1])
	}
	// Alveolar: F2 heads for ~1700-1800 Hz, so it starts above a back vowel's F2.
	g := VOWELS[.AH]
	ah := formants(&b, &g)
	fd := release(&b, .AH, "D")
	testing.expectf(t, fd[1] > ah[1], "d before ah: F2 %v should start above the vowel's %v", fd[1], ah[1])
}

@(test)
voicing_and_hiss_in_consonants :: proc(t: ^testing.T) {
	frames :: proc(word: string) -> []Speech_Frame {
		tr := speak(TENOR, strings.split(word, " ", context.temp_allocator), sung(.AH, .Mix), 130)
		defer delete(tr.keys)
		return speech_frames(&tr)
	}
	worst :: proc(f: []Speech_Frame, lo, hi: f64) -> (voicing, hiss: f64) {
		voicing = 1e9
		for x in f do if x.t >= lo && x.t <= hi {voicing = min(voicing, x.swing); hiss = max(hiss, x.hiss)}
		return
	}
	p, b, s := frames("AA P AA"), frames("AA B AA"), frames("AA S AA")
	defer {delete(p); delete(b); delete(s)}
	// Frames wholly inside the closure (~0.165-0.225 s): the release frame's dip isn't the closure's voicing.
	vp, _ := worst(p, 0.18, 0.21)
	vb, _ := worst(b, 0.18, 0.21)
	_, hs := worst(s, 0.18, 0.26)
	fmt.printfln("glottal flow swing in the closure: p %.0f, b %.0f cm³/s; hiss in s %.2f", vp, vb, hs)
	testing.expect(t, vp < 200, "p should stop the voice")
	// Voicing fades through a b closure as air fills the mouth (the weak "voice bar" of spectrograms), but it
	// shouldn't stop the way it does for p.
	testing.expect(t, vb > 200 && vb > 3 * vp, "b should keep voicing through the closure")
	testing.expect(t, hs > 1, "s should hiss")
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_blowup :: proc(t: ^testing.T) {
		ph, _ := phonemes("I heard a knock upon my door")
		fmt.println(ph)
		tr := speak(TENOR, ph[:], sung(.AH, .Mix), 125)
		defer delete(tr.keys)
		v := new(Voice)
		defer free(v)
		g0, _ := at(&tr, 0)
		init(v, tr.body, g0)
		x: [240]f32
		for i := 0; i < int(1.2 * RATE); i += 240 {
			v.target, v.pitch = at(&tr, f64(i) / RATE)
			render(v, x[:])
			pmax: f64
			for p in v.net.P do pmax = max(pmax, abs(p))
			rms: f32
			for s in x do rms += s * s
			g := v.now
			if i % 1200 == 0 || pmax > 5000 || pmax != pmax do fmt.printfln("%4.0f ms Pmax %8.0f rms %.4f Ug %6.0f tip %.2f back %.2f lips %.2f dev %.2f velum %.2f false %.4f", f64(i) / 48, pmax, rms / 240, v.net.U_g * 1e6, g.tongue_tip, g.tongue_back, g.lips_closed, g.devoice, g.velum, v.net.false_area)
			if pmax != pmax do break
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_nasal :: proc(t: ^testing.T) {
		for c in 0 ..< 3 {
			v := new(Voice)
			defer free(v)
			g := sung(.AH, .Mix)
			init(v, TENOR, g)
			v.pitch = 125
			x: [240]f32
			worst: f64
			for i in 0 ..< 200 {
				if i == 40 {
					v.target.velum = 1
					if c >= 1 do v.target.tongue_tip = 1
					if c == 2 do v.target.lips_closed = 1
				}
				render(v, x[:])
				for p in v.net.P do worst = max(worst, abs(p))
				if worst != worst || worst > 1e5 {
					fmt.printfln("case %d: blew up at %d ms (velum %.2f port %.3f cm2)", c, i * 5, v.now.velum, v.shape.port)
					break
				}
			}
			fmt.printfln("case %d: worst pressure %.0f Pa", c, worst)
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_blowup_detail :: proc(t: ^testing.T) {
		ph, _ := phonemes("I heard a knock")
		tr := speak(TENOR, ph[:], sung(.AH, .Mix), 125)
		defer delete(tr.keys)
		v := new(Voice)
		defer free(v)
		g0, _ := at(&tr, 0)
		init(v, tr.body, g0)
		x: [48]f32
		for i := 0; i < int(0.74 * RATE); i += 48 {
			v.target, v.pitch = at(&tr, f64(i) / RATE)
			render(v, x[:])
			if i < int(0.66 * RATE) do continue
			worst, at_node := 0.0, 0
			for p, k in v.net.P do if abs(p) > worst {worst = abs(p); at_node = k}
			n := &v.net
			fmt.printfln("%5.1f ms |P| %9.0f at node %d (parent %d) port %.3f velum_at %d  A[%d]=%.3f A[%d]=%.3f L=%.2e C=%.2e", f64(i) / 48, worst, at_node, n.parent[at_node], v.shape.port, v.shape.velum_at, at_node, n.area[at_node] * 1e4, n.parent[at_node] >= 0 ? n.parent[at_node] : 0, n.parent[at_node] >= 0 ? n.area[n.parent[at_node]] * 1e4 : 0, n.L[at_node], n.C[at_node])
			if worst > 1e6 do break
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_static_n :: proc(t: ^testing.T) {
		ph, _ := phonemes("I heard a knock")
		tr := speak(TENOR, ph[:], sung(.AH, .Mix), 125)
		defer delete(tr.keys)
		for tip in ([]f64{0.9, 0.95, 0.97, 0.99, 0.995}) {
			ms := 700.0
			g, p := at(&tr, ms / 1000)
			g.tongue_tip = tip
			v := new(Voice)
			defer free(v)
			init(v, TENOR, g)
			v.pitch = p
			x: [240]f32
			worst := 0.0
			for _ in 0 ..< 200 {
				render(v, x[:])
				for q in v.net.P do worst = max(worst, abs(q))
				if worst > 1e5 || worst != worst do break
			}
			fmt.printfln("held at %v ms: worst %.0f Pa  tip %.2f velum %.2f pos %.2f ht %.2f jaw %.2f lips %.2f min area %.3f", ms, worst, g.tongue_tip, g.velum, g.tongue_pos, g.tongue_height, g.jaw, g.lip_open, min_area(&v.shape))
		}
	}
	min_area :: proc(sh: ^Shape) -> f64 {
		m: f64 = 1e9
		for a in sh.area do m = min(m, a)
		return m
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_ramps :: proc(t: ^testing.T) {
		ph, _ := phonemes("I heard a knock")
		tr := speak(TENOR, ph[:], sung(.AH, .Mix), 125)
		defer delete(tr.keys)
		base, p := at(&tr, 0.70)
		cases := [?]string{"tip 0.4->1, nose open", "nose 0->1, tip shut", "both together", "tip 1->0.4 nose open"}
		for name, c in cases {
			v := new(Voice)
			defer free(v)
			a, b := base, base
			switch c {
			case 0: a.tongue_tip = 0.4
			case 1: a.velum = 0
			case 2: a.tongue_tip, a.velum = 0.4, 0
			case 3: a, b = b, a; b.tongue_tip = 0.4
			}
			init(v, TENOR, a)
			v.pitch = p
			x: [48]f32
			worst := 0.0
			for i in 0 ..< 1000 {
				k := clamp(f64(i - 200) / 30, 0, 1) // a 30 ms move after 200 ms
				g := a
				lerp_gesture(&g, &b, k)
				v.target = g
				render(v, x[:])
				for q in v.net.P do worst = max(worst, abs(q))
				if worst > 1e5 || worst != worst {
					fmt.printfln("%s: blew up at %d ms", name, i)
					break
				}
			}
			fmt.printfln("%s: worst %.0f Pa", name, worst)
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_from :: proc(t: ^testing.T) {
		ph, _ := phonemes("I heard a knock")
		tr := speak(TENOR, ph[:], sung(.AH, .Mix), 125)
		defer delete(tr.keys)
		for c in ([][2]f64{{0, 0}, {0, 1}}) {
			start := c[0]
			if c[1] == 1 do for &k in tr.keys do k.g.devoice = 0
			v := new(Voice)
			defer free(v)
			g0, _ := at(&tr, start)
			init(v, TENOR, g0)

			x: [48]f32
			worst := 0.0
			blew := -1.0
			for i := int(start * RATE); i < int(0.8 * RATE); i += 48 {
				v.target, v.pitch = at(&tr, f64(i) / RATE)
				render(v, x[:])
				for q in v.net.P do worst = max(worst, abs(q))
				if worst > 1e5 || worst != worst {blew = f64(i) / RATE; break}
			}
			fmt.printfln("from %.2f s, tune %.2f: worst %.0f Pa%s", start, c[1], worst, blew > 0 ? fmt.tprintf(", blew up at %.3f s", blew) : "")
			// What the folds are doing at the end.
			fmt.printfln("   tune %.2f f0 %.0f  wall_q max %.2e", v.folds.tune, v.folds.f0, max_abs(v.net.wall_q[:]))
		}
	}
	max_abs :: proc(x: []f64) -> (m: f64) {
		for v in x do m = max(m, abs(v))
		return
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_trace :: proc(t: ^testing.T) {
		ph, _ := phonemes("I heard a knock")
		tr := speak(TENOR, ph[:], sung(.AH, .Mix), 125)
		defer delete(tr.keys)
		v := new(Voice)
		defer free(v)
		g0, _ := at(&tr, 0)
		init(v, TENOR, g0)
		x: [1]f32
		for i := 0; i < int(0.712 * RATE); i += 1 {
			if i % 24 == 0 do v.target, v.pitch = at(&tr, f64(i) / RATE)
			render(v, x[:])
			if i >= int(0.6985 * RATE) && i % 2 == 0 {
				n := &v.net
				fd := &v.folds
				a1 := fd.rest[0] + fd.length * (fd.x[0][0] + fd.x[1][0])
				a2 := fd.rest[1] + fd.length * (fd.x[0][1] + fd.x[1][1])
				worst, wn := 0.0, 0
				for p, k in n.P do if abs(p) > worst {worst = abs(p); wn = k}
				fmt.printfln("%.4f Ug %8.0f a1 %7.2f a2 %7.2f Psub %7.0f P0 %7.0f worst %9.0f@%d U[%d] %8.1f L %.2e R %.2e area %.4f", f64(i) / RATE, n.U_g * 1e6, a1 * 1e6, a2 * 1e6, n.P[SUB0], n.P[0], worst, wn, wn, n.U[wn] * 1e6, n.L[wn], n.R[wn], n.br_area[wn] * 1e4)
				if worst > 1e6 do break
			}
		}
	}
}

// onset_ms: after `devoiced` seconds with the folds pulled apart, how long until they vibrate again (flow swing
// over 300 cm³/s within a 5 ms window).
onset_ms :: proc(b: Body, g: Gesture, pitch: f64) -> f64 {
	v := new(Voice)
	defer free(v)
	off := g
	off.devoice = 1
	init(v, b, off)
	v.pitch = pitch
	x: [240]f32
	for _ in 0 ..< 40 do render(v, x[:]) // 200 ms devoiced
	v.target = g
	for i in 0 ..< 100 {
		lo, hi: f64 = 1e9, -1e9
		for k in 0 ..< 10 {
			render(v, x[k * 24:][:24])
			lo = min(lo, v.net.U_g)
			hi = max(hi, v.net.U_g)
		}
		if (hi - lo) * 1e6 > 300 do return f64(i) * 5
	}
	return 500
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_onset :: proc(t: ^testing.T) {
		for r in ([]Register{.Chest, .Mix, .Head}) do fmt.printfln("%v at 125 Hz: voice back %.0f ms after devoicing ends", r, onset_ms(TENOR, sung(.AH, r), 125))
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_er :: proc(t: ^testing.T) {
		b := TENOR
		g := VOWELS[.UH]
		constrict(&g, "R")
		fmt.printfln("current R shape: %.0f", formants(&b, &g))
		for rh in ([]f64{0.6, 0.8, 1}) {
			h := g
			h.rhotic = rh
			fmt.printfln("  rhotic %.1f: %.0f", rh, formants(&b, &h))
		}
		start := NEUTRAL
		start.tongue_tip, start.tip_place = 0.5, 1
		F3_WEIGHT = {1, 1, 1}
		best, _ := fit_vowel(&b, {490, 1350, 1690}, start)
		F3_WEIGHT = {1, 1, 0.3}
		f := formants(&b, &best)
		fmt.printfln("fitted: %.0f  pos %.2f ht %.2f root %.2f jaw %.2f lips %.2f round %.2f larynx %.2f", f, best.tongue_pos, best.tongue_height, best.tongue_root, best.jaw, best.lip_open, best.lip_round, best.larynx)
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_r_grid :: proc(t: ^testing.T) {
		b := TENOR
		best := [3]f64{1e9, 0, 0}
		for pal := 0.0; pal <= 0.9; pal += 0.1 do for thr := 0.0; thr <= 1.0; thr += 0.1 {
			RH_PALATE, RH_THROAT = pal, thr
			g := VOWELS[.UH]
			constrict(&g, "R")
			f := formants(&b, &g)
			if f[2] < best[0] && f[1] > 1000 && f[1] < 1700 do best = {f[2], pal, thr}
		}
		RH_PALATE, RH_THROAT = best[1], best[2]
		g := VOWELS[.UH]
		constrict(&g, "R")
		fmt.printfln("lowest F3 %.0f at palate %.1f throat %.1f: %.0f", best[0], best[1], best[2], formants(&b, &g))
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_r_squeeze :: proc(t: ^testing.T) {
		b := TENOR
		for a in ([]f64{0.85, 0.92, 0.96}) do for c in ([]f64{0.6, 0.75, 0.9}) {
			RH_SQUEEZE = {a, c}
			g := VOWELS[.UH]
			constrict(&g, "R")
			fmt.printfln("palate %.2f throat %.2f: %.0f", a, c, formants(&b, &g))
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_s_area :: proc(t: ^testing.T) {
		b := TENOR
		for c in ([]string{"S", "SH", "F", "TH"}) {
			g := VOWELS[.IH]
			g.lung_pressure = 0.8
			constrict(&g, c)
			sh := shape(&b, &g)
			m: f64 = 1e9
			for a in sh.area do m = min(m, a)
			fmt.printfln("%s: narrowest %.3f cm²", c, m)
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_l :: proc(t: ^testing.T) {
		b := TENOR
		for v in ([]Vowel{.EH, .AH, .IH}) {
			g := VOWELS[v]
			constrict(&g, "L")
			fmt.printfln("L before %s: %.0f", VOWEL_SHORT[v], formants(&b, &g))
			for tip in ([]f64{0.93, 0.96, 0.98}) do for pos in ([]f64{-0.5, -0.2}) {
				h := VOWELS[v]
				h.tongue_tip, h.tip_place, h.tongue_pos, h.tongue_height = tip, 0, pos, 0.6
				h.jaw = min(h.jaw, 0.15)
				fmt.printfln("   tip %.2f body %+.1f: %.0f", tip, pos, formants(&b, &h))
			}
		}
	}
}

// band_db: level of x between lo and hi Hz relative to everything below 1 kHz.
band_db :: proc(x: []f32, lo, hi: f64) -> f64 {
	a := new(dsp.Analyser)
	defer free(a)
	dsp.init(a)
	dsp.spectrum(a, x[len(x) - dsp.FFT_N:])
	sum :: proc(db: []f32, lo, hi: f64) -> (s: f64) {
		for d, i in db do if f64(i) * f64(dsp.BIN_HZ) >= lo && f64(i) * f64(dsp.BIN_HZ) < hi do s += math.pow(10, f64(d) / 10)
		return
	}
	return 10 * math.log10(sum(a.db[:], lo, hi) / sum(a.db[:], 50, 1000))
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_tilt :: proc(t: ^testing.T) {
		for v in ([]Vowel{.AH, .EH, .IH}) {
			x := sing(TENOR, sung(v, .Speech), 120, 0.6)
			defer delete(x)
			fmt.printfln("%-3s 1-3k %6.1f  3-6k %6.1f  6-12k %6.1f dB below the first kHz", VOWEL_SHORT[v], band_db(x, 1000, 3000), band_db(x, 3000, 6000), band_db(x, 6000, 12000))
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_w :: proc(t: ^testing.T) {
		b := TENOR
		for v in ([]Vowel{.AH, .IH, .EH}) {
			g := VOWELS[v]
			constrict(&g, "W")
			sh := shape(&b, &g)
			fmt.printfln("W before %s: %.0f  lip area %.2f cm²", VOWEL_SHORT[v], formants(&b, &g), sh.area[N_TRACT - 1])
		}
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_s_spectrum :: proc(t: ^testing.T) {
		for word in ([]string{"AA S AA", "AA SH AA", "AA HH AA", "AA F AA"}) {
			tr := speak(TENOR, strings.split(word, " ", context.temp_allocator), sung(.AH, .Speech), 120)
			defer delete(tr.keys)
			x := render_track(&tr)
			defer delete(x)
			// The consonant's middle: ~0.05 s lead-in + 0.17 s vowel + half the consonant.
			mid := int(0.27 * RATE)
			seg := x[mid - dsp.FFT_N / 2:][:dsp.FFT_N]
			fmt.printfln("%-9s <1k 0 | 1-3k %6.1f | 3-5k %6.1f | 5-8k %6.1f | 8-12k %6.1f dB", word, band_db(seg, 1000, 3000), band_db(seg, 3000, 5000), band_db(seg, 5000, 8000), band_db(seg, 8000, 12000))
		}
	}
}

// hear_all: the app's analyser over a recording, one frame per 10 ms.
hear_all :: proc(x: []f32, allocator := context.allocator) -> []Heard {
	a := new(dsp.Analyser)
	defer free(a)
	dsp.init(a)
	out := make([dynamic]Heard, allocator)
	padded := make([]f32, len(x) + dsp.FFT_N, context.temp_allocator)
	copy(padded[dsp.FFT_N - dsp.CENTRE:], x)
	for at := 0; at + dsp.FFT_N <= len(padded); at += dsp.HOP {
		f := dsp.analyse(a, padded[at:][:dsp.FFT_N])
		append(&out, Heard{voiced = f.voiced, level = f64(f.level), f0 = f64(f.f0), forms = {f64(f.forms[0]), f64(f.forms[1]), f64(f.forms[2])}})
	}
	return out[:]
}

@(test)
a_fitted_copy_sounds_like_the_original :: proc(t: ^testing.T) {
	// A glide through three vowels, sung, analysed like a recording, fitted, and the fit sung back.
	src: Track
	src.body = TENOR
	defer delete(src.keys)
	q := sung(.AH, .Mix)
	q.lung_pressure = 0
	append(&src.keys, Key{0, 196, q}, Key{0.1, 196, sung(.AH, .Mix)}, Key{0.4, 196, sung(.AH, .Mix)}, Key{0.8, 196, sung(.EH, .Mix)}, Key{1.1, 196, sung(.AE, .Mix)}, Key{1.4, 196, sung(.AE, .Mix)})
	x := render_track(&src)
	defer delete(x)
	heard := hear_all(x)
	defer delete(heard)
	fit, made := fit_track(TENOR, heard)
	defer {delete(fit.keys); delete(made)}
	y := render_track(&fit)
	defer delete(y)
	again := hear_all(y)
	defer delete(again)
	// Compare, frame by frame, where both are voiced and inside the glide.
	errs: [2][dynamic]f64
	defer {delete(errs[0]); delete(errs[1])}
	for i in 20 ..< min(len(heard), len(again), 140) {
		h, g := heard[i], again[i]
		if !h.voiced || !g.voiced || h.forms[0] == 0 || g.forms[0] == 0 do continue
		for k in 0 ..< 2 do append(&errs[k], abs(g.forms[k] / h.forms[k] - 1))
	}
	med :: proc(v: []f64) -> f64 {
		s := slice.clone(v, context.temp_allocator)
		slice.sort(s)
		return len(s) > 0 ? s[len(s) / 2] : 1
	}
	e1, e2 := med(errs[0][:]), med(errs[1][:])
	fmt.printfln("refit vs original, as the analyser hears them: F1 off by %.1f%%, F2 by %.1f%% (median over %d frames)", 100 * e1, 100 * e2, len(errs[0]))
	testing.expect(t, len(errs[0]) > 60, "too few voiced frames to compare")
	testing.expect(t, e1 < 0.08 && e2 < 0.06, "the fitted copy should have the original's formants")
}

@(test)
folds_can_be_told_from_the_sound :: proc(t: ^testing.T) {
	// Sing chest and head on the same vowel and note, measure their harmonics, and fit the folds back.
	mouth := VOWELS[.AH]
	for c in ([][3]f64{{0.85, 0.62, 196}, {0.2, 0.55, 196}, {0.85, 0.62, 147}, {0.2, 0.5, 330}}) {
		g := mouth
		g.ta, g.adduction, g.lung_pressure = c[0], c[1], 1.5
		want, ok := harmonics_of(TENOR, g, c[2])
		testing.expect(t, ok)
		fit, e := fit_folds(TENOR, mouth, c[2], want)
		fmt.printfln("sang ta %.2f closure %.2f at %v Hz; fitted ta %.2f closure %.2f (harmonics off by %.1f dB)", c[0], c[1], c[2], fit.ta, fit.adduction, e)
		testing.expectf(t, abs(fit.ta - c[0]) < 0.35, "ta %v fitted as %v", c[0], fit.ta)
	}
}

@(test)
twang_can_be_told_from_the_sound :: proc(t: ^testing.T) {
	for tw in ([]f64{0, 0.85}) {
		g := sung(.AH, .Mix)
		g.twang = tw
		_, ring, ok := voice_measures(TENOR, g, 220)
		testing.expect(t, ok)
		fit, _ := fit_twang(TENOR, sung(.AH, .Mix), 220, ring)
		fmt.printfln("sang twang %.2f (ring %.1f dB), fitted %.2f", tw, ring, fit)
		testing.expectf(t, abs(fit - tw) < 0.31, "twang %v fitted as %v", tw, fit)
	}
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_growl :: proc(t: ^testing.T) {
		for p in ([]f64{147, 262}) do for tension in ([]f64{0, 0.2}) {
			fmt.printf("%v Hz tension %.1f:", p, tension)
			for gr in ([]f64{0, 0.8, 0.85, 0.9, 0.95}) {
				g := sung(.AH, .Chest)
				g.growl, g.growl_tension, g.lung_pressure = gr, tension, 2.5
				x := sing(TENOR, g, p, 0.5)
				defer delete(x)
				fmt.printf("  %.2f: sub %5.1f dB", gr, subharmonic_db(x, p))
			}
			fmt.println()
		}
	}
}

@(test)
growl_adds_low_rattle_and_keeps_the_note :: proc(t: ^testing.T) {
	for p in ([]f64{147, 262}) {
		clean := sung(.AH, .Chest)
		clean.lung_pressure = 2.5
		v := new(Voice)
		defer free(v)
		init(v, TENOR, with(clean, .Growl))
		v.pitch = p
		x := make([]f32, RATE * 3 / 2) // growl loads the folds; give the pitch a moment to settle
		defer delete(x)
		render(v, x)
		a := sing(TENOR, clean, p, 0.5)
		defer delete(a)
		sa, sb := subharmonic_db(a, p), subharmonic_db(x, p)
		fmt.printfln("%v Hz: between harmonics %.1f dB clean, %.1f dB growled; true folds at %.0f Hz", p, sa, sb, v.folds.f0)
		testing.expectf(t, sa < -35 && sb > -15, "%v Hz: clean %.1f, growl %.1f", p, sa, sb)
		testing.expectf(t, abs(v.folds.f0 / p - 1) < 0.08, "%v Hz: the folds drifted to %.0f", p, v.folds.f0)
	}
}

@(test)
tract_length_from_f3 :: proc(t: ^testing.T) {
	// A bass's relaxed F3, given to a tenor body, should stretch it about as long as the bass's.
	bass := PRESETS[0]
	g := VOWELS[.SCHWA]
	f3 := formants(&bass, &g)[2]
	_, k := body_for_f3(TENOR, f3)
	tenor_len := TENOR.pharynx_length + TENOR.oral_length + TENOR.epilarynx_length
	bass_len := bass.pharynx_length + bass.oral_length + bass.epilarynx_length
	fmt.printfln("bass F3 %.0f: tenor stretched by %.3f (bass is %.3f times as long)", f3, k, bass_len / tenor_len)
	testing.expect(t, abs(k - bass_len / tenor_len) < 0.05)
}

when #config(VOICE_PROBES, false) {
	@(test)
	probe_cq_registers :: proc(t: ^testing.T) {
		for r in ([]Register{.Falsetto, .Head, .Mix, .Chest, .Pressed, .Belt}) {
			fmt.printf("%-9v", r)
			for p in ([]f64{196, 330}) {
				m := measure(TENOR, sung(.AH, r), p, 0.4)
				fmt.printf("  %v Hz: CQ %.2f H1-H2 %5.1f%s", p, m.cq, m.h1h2, abs(m.f0 / p - 1) < 0.02 ? "" : " (pitch off)")
			}
			fmt.println()
		}
	}
}
