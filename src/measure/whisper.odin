package measure

// A whisper is noise through the mouth with nothing from the folds, so the bright bands in its spectrum are the
// mouth's resonances alone. These read them.

import "../dsp"
import "core:math"

// envelope: a power spectrum (linear, one value per FFT bin) smoothed over `k` bins either side, in dB.
envelope :: proc(pow: []f32, env: []f32, k: int) {
	n := len(pow)
	sum: f32
	for b in 0 ..< min(k, n) do sum += pow[b]
	for b in 0 ..< n {
		if b + k < n do sum += pow[b + k]
		if b - k - 1 >= 0 do sum -= pow[b - k - 1]
		count := min(b + k, n - 1) - max(b - k, 0) + 1
		env[b] = 10 * math.log10(max(sum, 0) / f32(count) + 1e-20)
	}
}

// bands: the bright bands of a smoothed spectrum between 250 Hz and 3 kHz, lowest first, in Hz. A band counts when
// it is the highest point for 150 Hz either side, stands 3 dB clear of the dip on each side of it, and is within
// 25 dB of the strongest.
bands :: proc(env: []f32, out: []f32) -> (n: int) {
	lo, hi := bin(250), min(bin(3000), len(env) - 1)
	top: f32 = -200
	for b in lo ..= hi do top = max(top, env[b])
	for b in lo ..= hi {
		v := env[b]
		if v < top - 25 do continue
		peak := true
		for k in max(b - 25, 1) ..= min(b + 25, len(env) - 1) do if env[k] > v || env[k] == v && k < b {
			peak = false
			break
		}
		if !peak do continue
		left, right := v, v
		for k in max(b - 70, 12) ..< b do left = min(left, env[k])
		for k in b + 1 ..= min(b + 70, len(env) - 1) do right = min(right, env[k])
		if v - left < 3 || v - right < 3 do continue
		// The top of the band, to a fraction of a bin
		a, c := env[b - 1], env[min(b + 1, len(env) - 1)]
		d := a - 2 * v + c
		off := d != 0 ? clamp(0.5 * (a - c) / d, -0.5, 0.5) : 0
		if n < len(out) {
			out[n] = (f32(b) + off) * dsp.BIN_HZ
			n += 1
		}
	}
	return
}

// second_band: which of the bands is the one a vowel is tuned by, given the pitch being tuned to (MIDI).
// For the back vowels (targets under C6) the two low bands sit close and often read as one, so the answer is the
// highest band under 1.35 kHz, whether that is the second by itself or the pair together. Otherwise the first band
// is the lowest one under 1.2 kHz and the second is the next above it; with no band that low the lowest is the
// second already, and a lone low band above 600 Hz is the two merged. 0 = none.
second_band :: proc(peaks: []f32, target: int) -> (f1, f2: f32) {
	if target < 84 {
		for p in peaks do if p < 1350 {
			if f2 > 0 do f1 = f2
			f2 = p
		}
		return
	}
	i := 0
	if len(peaks) > 0 && peaks[0] < 1200 {
		f1 = peaks[0]
		i = 1
	}
	for ; i < len(peaks); i += 1 do if peaks[i] > f1 + 150 && peaks[i] < 2400 {
		f2 = peaks[i]
		break
	}
	if f2 == 0 && f1 > 600 do f1, f2 = 0, f1
	return
}

bin :: proc(hz: f32) -> int {return int(hz / dsp.BIN_HZ)}
