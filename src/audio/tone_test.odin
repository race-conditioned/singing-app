package audio

import "core:testing"
import ma "vendor:miniaudio"

// The guide tone, through the real audio callback: a safe level, no clicks, and silence afterwards.
@(test)
guide_tone :: proc(t: ^testing.T) {
	e, d := new(Engine), new(ma.device)
	defer free(e)
	defer free(d)
	e.speed = 1
	d.pUserData = e
	e.tone.f0 = 300
	for &a, k in e.tone.amps do a = 0.22 / PARTIALS if k < PARTIALS else 0
	out: [480][2]f32
	mic: [480]f32
	peak, jump, last, sum: f32
	for block in 0 ..< 300 {
		if block == 100 do e.tone.f0 = 330 // moves
		if block == 200 do e.tone = {} // stops
		on_audio(d, &out, &mic, 480)
		for v in out {
			peak = max(peak, abs(v[0]))
			jump = max(jump, abs(v[0] - last))
			last = v[0]
			if block >= 50 && block < 200 do sum += v[0] * v[0]
		}
	}
	testing.expectf(t, peak > 0.02 && peak < 0.3, "peak %v", peak)
	testing.expectf(t, sum > 0, "silent")
	testing.expectf(t, jump < 0.15, "clicks: jumped by %v in one sample", jump)
	testing.expectf(t, last == 0 && e.heard.f0 == 0, "still sounding: %v", last)
}
