package measure

import "../dsp"
import "core:math"
import "core:testing"

// A smooth spectrum with a resonance at each given frequency, dB per FFT bin up to 4.1 kHz.
@(private = "file")
shaped :: proc(forms: []f32, env: []f32) {
	for &v, b in env {
		f := f32(b) * dsp.BIN_HZ
		p: f32 = 1e-4
		for fc in forms {
			x := (f - fc) / 70
			p += 1 / (1 + x * x)
		}
		v = 10 * math.log10(p)
	}
}

@(test)
bands_are_found_where_they_are :: proc(t: ^testing.T) {
	env: [700]f32
	shaped({700, 1568, 2600}, env[:])
	out: [8]f32
	n := bands(env[:], out[:])
	testing.expect_value(t, n, 3)
	if n != 3 do return
	near(t, out[0], 700, 12, "first band")
	near(t, out[1], 1568, 12, "second band")
	near(t, out[2], 2600, 12, "third band")
}

@(test)
a_flat_spectrum_has_no_bands :: proc(t: ^testing.T) {
	env: [700]f32
	for &v in env do v = -80
	out: [8]f32
	testing.expect_value(t, bands(env[:], out[:]), 0)
}

@(test)
envelope_smooths_without_moving :: proc(t: ^testing.T) {
	pow, env: [700]f32
	for &v in pow do v = 1e-9
	centre := bin(1568)
	for b in centre - 3 ..= centre + 3 do pow[b] = 1e-5
	envelope(pow[:], env[:], 8)
	top := 0
	for v, b in env do if v > env[top] do top = b
	testing.expect(t, abs(top - centre) <= 8, "the bump stays where it was")
	testing.expect(t, env[centre] - env[centre + 60] > 20, "and still stands clear of the floor")
}

// Which band a vowel is tuned by depends on the target: high targets take the second band, low ones the top of the
// low pair, and a lone low band is the pair merged.
@(test)
the_tuned_band :: proc(t: ^testing.T) {
	f1, f2 := second_band({700, 1568, 2600}, 91) // "eh" on G6
	near(t, f1, 700, 0.1, "first")
	near(t, f2, 1568, 0.1, "second")
	_, f2 = second_band({400, 1976, 2900}, 95) // "ee": the third band is not taken
	near(t, f2, 1976, 0.1, "ee")
	_, f2 = second_band({1568, 2600}, 91) // no low band: the lowest is the second
	near(t, f2, 1568, 0.1, "no first band")
	f1, f2 = second_band({900, 2600}, 88) // "ah" with the pair merged
	near(t, f2, 900, 0.1, "merged pair")
	near(t, f1, 0, 0.1, "and no separate first")
	_, f2 = second_band({400, 2700}, 91) // only a low first band and a third: nothing to tune
	near(t, f2, 0, 0.1, "nothing")
	f1, f2 = second_band({550, 880, 2500}, 81) // "oh" on A5
	near(t, f1, 550, 0.1, "oh first")
	near(t, f2, 880, 0.1, "oh second")
	_, f2 = second_band({894, 2442}, 81) // the same vowel with the pair read as one
	near(t, f2, 894, 0.1, "oh merged")
}
