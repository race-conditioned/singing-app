package dsp

// Voice quality that needs no formants, so it reads the same on any note: how clear the tone is (cepstral peak
// prominence: breath and roughness lower it), where the energy sits (alpha ratio: bright against dull), and
// vibrato. A 43 ms window, short enough that a slide in pitch doesn't smear the harmonics.

import "core:math"

Q_N :: 2048
Q_HZ :: f32(SR) / Q_N
Q_BINS :: 256 // the spectrum up to 6 kHz
Q_CEP :: 2 * Q_BINS
Q_LONG :: 4096

Quality :: struct {
	window: [Q_N]f32,
	tw:     [Q_N / 2]complex64,
	tw2:    [Q_CEP / 2]complex64,
	work:   [Q_N]complex64,
	cep:    [Q_CEP]complex64,
	db:     [Q_N / 2]f32,
	long:   [Q_LONG]complex64,
	tw_long: [Q_LONG / 2]complex64,
}

Tone :: struct {
	cpp:   f32, // dB: the cepstral peak above the trend. About 5 breathy, 12+ clear
	clear: f32, // dB: harmonics above the gaps between them, up to 4 kHz
	alpha: f32, // dB: energy 1-5 kHz against 50 Hz-1 kHz
}

quality_init :: proc(q: ^Quality) {
	for i in 0 ..< Q_N do q.window[i] = f32(0.5 - 0.5 * math.cos(2 * math.PI * f64(i) / Q_N))
	for i in 0 ..< Q_N / 2 {
		t := -2 * math.PI * f64(i) / Q_N
		q.tw[i] = complex(f32(math.cos(t)), f32(math.sin(t)))
	}
	for i in 0 ..< Q_LONG / 2 {
		t := -2 * math.PI * f64(i) / Q_LONG
		q.tw_long[i] = complex(f32(math.cos(t)), f32(math.sin(t)))
	}
	for i in 0 ..< Q_CEP / 2 {
		t := -2 * math.PI * f64(i) / Q_CEP
		q.tw2[i] = complex(f32(math.cos(t)), f32(math.sin(t)))
	}
}

// quality: of the last Q_N samples, which sound at f0 (0 = unknown: the cepstral peak is searched for).
quality :: proc(q: ^Quality, all: []f32, f0: f32) -> (t: Tone) {
	x := all[len(all) - Q_N:]
	for v, i in x do q.work[i] = complex(v * q.window[i], 0)
	fft(q.work[:], q.tw[:])
	for &d, i in q.db {
		c := q.work[i] / Q_N
		d = 10 * math.log10(real(c) * real(c) + imag(c) * imag(c) + 1e-14)
	}
	t.alpha = band_ratio_hz(q.db[:], Q_HZ, 1000, 5000, 50, 1000)

	// Cepstrum: the spectrum up to 6 kHz, mirrored so its transform is real. A voice's harmonics are a ripple in
	// the spectrum every f0, which shows as one peak; noise has no such ripple.
	mean: f32
	for b in 0 ..< Q_BINS do mean += q.db[b]
	mean /= Q_BINS
	for b in 0 ..< Q_BINS {
		q.cep[b] = complex(q.db[b] - mean, 0)
		q.cep[Q_CEP - 1 - b] = q.cep[b]
	}
	fft(q.cep[:], q.tw2[:])
	LO, HI :: 10, 220 // periods of 1200 Hz down to 55 Hz
	c: [HI + 1]f32
	for k in LO ..= HI do c[k] = 20 * math.log10(abs(q.cep[k]) / Q_CEP + 1e-9)
	// the trend, by least squares
	sx, sy, sxx, sxy: f32
	for k in LO ..= HI {
		sx += f32(k);sy += c[k];sxx += f32(k) * f32(k);sxy += f32(k) * c[k]
	}
	n := f32(HI - LO + 1)
	slope := (n * sxy - sx * sy) / (n * sxx - sx * sx)
	icept := (sy - slope * sx) / n
	a, b := LO, HI
	if f0 > 0 {
		k0 := f32(Q_CEP) * Q_HZ / f0
		a, b = clamp(int(k0 * 0.88) - 1, LO, HI), clamp(int(k0 * 1.12) + 2, LO, HI)
	}
	top: f32 = -200
	for k in a ..= b do top = max(top, c[k] - (icept + slope * f32(k)))
	t.cpp = top

	// Clearness by the gaps: a window ten periods long whatever the note, so the harmonics are equally sharp on
	// a low note and a high one and the depth of the gaps between them means the same thing.
	if f0 > 60 {
		L := clamp(int(10 * SR / f0), 512, Q_LONG)
		tail := all[len(all) - L:]
		for i in 0 ..< Q_LONG {
			q.long[i] = i < L ? complex(tail[i] * f32(0.5 - 0.5 * math.cos(2 * math.PI * f64(i) / f64(L))), 0) : 0
		}
		fft(q.long[:], q.tw_long[:])
		hz := f32(SR) / Q_LONG
		level :: proc(c: complex64) -> f32 {return real(c) * real(c) + imag(c) * imag(c)}
		// Only between harmonics that carry the sound (within 30 dB of the strongest): where the voice has
		// nothing, there is no gap to measure, only the room.
		peaks: [64]f32
		np, strongest := 0, f32(0)
		for h := 1; f32(h) * f0 < 4000 && np < len(peaks); h += 1 {
			c := f32(h) * f0 / hz
			for i in int(c - 0.06 * f0 / hz) ..= int(c + 0.06 * f0 / hz) + 1 do peaks[np] = max(peaks[np], level(q.long[i]))
			strongest = max(strongest, peaks[np])
			np += 1
		}
		sum: f32
		m := 0
		for h in 1 ..< np {
			weaker := min(peaks[h - 1], peaks[h])
			if weaker < strongest * 0.001 do continue
			lo, hi := int((f32(h) + 0.38) * f0 / hz + 0.5), int((f32(h) + 0.62) * f0 / hz + 0.5)
			v: f32
			for i in lo ..= hi do v += level(q.long[i])
			sum += 10 * math.log10(weaker / (v / f32(hi - lo + 1) + 1e-20) + 1e-20)
			m += 1
		}
		if m > 0 do t.clear = sum / f32(m)
	}
	return
}

@(private)
band_ratio_hz :: proc(db: []f32, bin_hz, lo, hi, lo2, hi2: f32) -> f32 {
	sum :: proc(db: []f32, bin_hz, lo, hi: f32) -> (s: f32) {
		for b in int(lo / bin_hz) ..< min(int(hi / bin_hz), len(db)) do s += math.pow(10, db[b] / 10)
		return
	}
	return 10 * math.log10(sum(db, bin_hz, lo, hi) / max(sum(db, bin_hz, lo2, hi2), 1e-20) + 1e-20)
}

Vibrato :: struct {
	ok:     bool, // a regular wobble was found
	rate:   f32, // Hz
	extent: f32, // cents either side of the note
	even:   f32, // how regular the swing is, 0 .. 1
	share:  f32, // vibrato_best: the part of the note that has it
}

// vibrato: of a stretch of pitch, in semitones, one value every 10 ms (about a second is best). The slide of
// the note itself is taken out first.
vibrato :: proc(midi: []f32) -> (v: Vibrato) {
	n := len(midi)
	if n < 60 do return
	sx, sy, sxx, sxy: f64
	for m, i in midi {
		sx += f64(i);sy += f64(m);sxx += f64(i) * f64(i);sxy += f64(i) * f64(m)
	}
	slope := (f64(n) * sxy - sx * sy) / (f64(n) * sxx - sx * sx)
	icept := (sy - slope * sx) / f64(n)
	r := make([]f64, n, context.temp_allocator)
	power: f64
	for m, i in midi {
		r[i] = f64(m) - (icept + slope * f64(i))
		power += r[i] * r[i]
	}
	if power <= 0 do return
	best, lag := 0.0, 0
	for l in 11 ..= 28 { 	// 9 Hz down to 3.6 Hz
		if l >= n / 2 do break
		s, e0, e1: f64
		for i in 0 ..< n - l {
			s += r[i] * r[i + l];e0 += r[i] * r[i];e1 += r[i + l] * r[i + l]
		}
		if c := s / math.sqrt(e0 * e1 + 1e-12); c > best do best, lag = c, l
	}
	v.extent = f32(math.sqrt(2 * power / f64(n)) * 100)
	if lag > 0 do v.rate = 100 / f32(lag)
	v.even = f32(best)
	v.ok = best > 0.5 && v.extent > 12 && lag > 11 && lag < 28
	return
}

// vibrato_best: of a held note, which may start straight and bloom, or wobble only in part: each second of it is
// looked at by itself (every 100 ms), and the most regular one that qualifies gives the rate and extent. Without
// one, the whole note's movement is returned, not ok.
vibrato_best :: proc(midi: []f32) -> (v: Vibrato) {
	W :: 100
	if len(midi) < W do return vibrato(midi)
	total, with := 0, 0
	for i := 0; i + W <= len(midi); i += 10 {
		w := vibrato(midi[i:][:W])
		total += 1
		if !w.ok do continue
		with += 1
		if !v.ok || w.even > v.even do v = w
	}
	// One lucky second of a small wobble isn't vibrato: it has to last (30% of the note) and to swing (20 cents).
	if !v.ok || f32(with) < 0.3 * f32(total) || v.extent < 20 {
		v = vibrato(midi)
		v.ok = false
		return
	}
	v.share = f32(with) / f32(total)
	return
}

// harmonic_amps: the amplitude of each harmonic of f0 (out[0] the first) in the last Q_N samples, in the
// samples' own units; 0 above 10 kHz.
harmonic_amps :: proc(q: ^Quality, all: []f32, f0: f32, out: []f32) {
	x := all[len(all) - Q_N:]
	for v, i in x do q.work[i] = complex(v * q.window[i], 0)
	fft(q.work[:], q.tw[:])
	for &o, h in out {
		f := f32(h + 1) * f0
		o = 0
		if f > 10000 do continue
		c := int(f / Q_HZ + 0.5)
		r := max(1, int(0.2 * f0 / Q_HZ))
		for b in max(c - r, 1) ..= min(c + r, Q_N / 2 - 1) do o = max(o, abs(q.work[b]))
		o *= 4.0 / Q_N // a Hann window halves a sine's peak
	}
}
