// One full-duplex device at 48 kHz: plays the song and records the mic, with no processing. Every mic sample is stamped
// with the song position playing at that moment, so takes line up with the song. The audio thread writes a ring; the
// UI thread reads it.
//
// Song positions are samples of the song at its normal speed, whatever speed is playing.
package audio

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:time"
import ma "vendor:miniaudio"

RING :: 1 << 16 // 1.4 s

Stereo :: [2]i16

Engine :: struct {
	device:         ma.device,
	running:        bool,
	ring:           [RING]f32,
	stamps:         [RING]i32, // song position, -1 while paused
	written:        u64, // atomic
	read:           u64,
	// Change only after hold():
	vocal, backing: []Stereo,
	speed:          f64, // 0.5: this audio is the song stretched to twice its length
	once:           bool, // stop at `to` rather than loop
	// Atomic:
	playing:        bool,
	pos:            i64, // in this audio's own samples
	from, to:       i64, // song positions; no loop unless to > from
	vocal_vol, backing_vol: f32,
	master:         f32, // overall gain on everything played (0 is taken as 1)
	tone:           Tone, // the guide tone to play
	heard:          Tone, // audio thread only: what's playing, easing towards it
	phase:          f64,
	// A synthesiser mixed into the output, called on the audio thread. Set while stopped, or swap atomically.
	synth:          Synth,
	synth_user:     rawptr,
	ctx:            runtime.Context,
	scratch:        [8192]f32,
}

Synth :: proc(user: rawptr, out: []f32)

PARTIALS :: 24
Tone :: struct {
	f0:   f32,
	amps: [PARTIALS]f32, // all 0 = silent
}

start :: proc(e: ^Engine) -> bool {
	if e.running do return true
	cfg := ma.device_config_init(.duplex)
	cfg.capture.format = .f32
	cfg.capture.channels = 1
	cfg.playback.format = .f32
	cfg.playback.channels = 2
	cfg.sampleRate = 48000
	cfg.periodSizeInMilliseconds = 10
	cfg.dataCallback = on_audio
	cfg.pUserData = e
	e.ctx = context
	if ma.device_init(nil, &cfg, &e.device) != .SUCCESS do return false
	if ma.device_start(&e.device) != .SUCCESS {
		ma.device_uninit(&e.device)
		return false
	}
	e.read = intrinsics.atomic_load(&e.written)
	e.running = true
	return true
}

stop :: proc(e: ^Engine) {
	if !e.running do return
	ma.device_uninit(&e.device)
	e.running = false
}

// hold pauses, and returns once the audio thread has let go of the source.
hold :: proc(e: ^Engine) {
	intrinsics.atomic_store(&e.playing, false)
	if !e.running do return
	w := intrinsics.atomic_load(&e.written)
	for _ in 0 ..< 100 {
		// two callbacks: one may have begun before the pause
		if intrinsics.atomic_load(&e.written) > w + 2 * 480 do return
		time.sleep(2 * time.Millisecond)
	}
}

// source changes what plays, keeping the song position. Paused afterwards.
source :: proc(e: ^Engine, vocal, backing: []Stereo, speed: f64) {
	if raw_data(e.vocal) == raw_data(vocal) && len(e.vocal) == len(vocal) && e.speed == speed do return
	at := position(e)
	hold(e)
	e.vocal, e.backing, e.speed = vocal, backing, speed
	seek(e, at)
}

position :: proc(e: ^Engine) -> i64 {
	return i64(f64(intrinsics.atomic_load(&e.pos)) * e.speed)
}

seek :: proc(e: ^Engine, pos: i64) {
	if e.speed > 0 do intrinsics.atomic_store(&e.pos, clamp(i64(f64(pos) / e.speed), 0, i64(len(e.vocal))))
}

// play_once plays one stretch of the song and stops.
play_once :: proc(e: ^Engine, from, to: i64) {
	hold(e)
	e.from, e.to, e.once = from, to, true
	seek(e, from)
	intrinsics.atomic_store(&e.playing, e.running)
}

// read fills out with the next mic samples; false if there aren't that many yet. stamp is the song position at their end.
read :: proc(e: ^Engine, out: []f32) -> (stamp: i32, ok: bool) {
	w := intrinsics.atomic_load_explicit(&e.written, .Acquire)
	if w - e.read > RING / 2 do e.read = w - RING / 4 // fell behind (window hidden, say): skip ahead
	if w - e.read < u64(len(out)) do return
	for &v, i in out do v = e.ring[(e.read + u64(i)) % RING]
	e.read += u64(len(out))
	return e.stamps[(e.read - 1) % RING], true
}

// limit: unchanged up to 0.8, then bends smoothly towards 1, so turning the volume up rounds the loudest peaks
// instead of clipping them.
@(private)
limit :: #force_inline proc "contextless" (x: f32) -> f32 {
	a := abs(x)
	if a <= 0.8 do return x
	y := 0.8 + 0.2 * (1 - math.exp(-(a - 0.8) / 0.2))
	return x < 0 ? -y : y
}

@(private)
on_audio :: proc "c" (d: ^ma.device, output, input: rawptr, frames: u32) {
	FADE :: 240 // 5 ms, so a cut-out stretch doesn't click
	e := (^Engine)(d.pUserData)
	src, dst := ([^]f32)(input), ([^][2]f32)(output)
	playing := intrinsics.atomic_load(&e.playing)
	was := intrinsics.atomic_load(&e.pos)
	pos, w := was, e.written
	a, b: i64
	if playing {
		a = i64(f64(intrinsics.atomic_load(&e.from)) / e.speed)
		b = i64(f64(intrinsics.atomic_load(&e.to)) / e.speed)
	}
	gv, gb := intrinsics.atomic_load(&e.vocal_vol), intrinsics.atomic_load(&e.backing_vol)
	gm := intrinsics.atomic_load(&e.master)
	if gm <= 0 do gm = 1
	syn: []f32
	if fn := intrinsics.atomic_load(&e.synth); fn != nil && int(frames) <= len(e.scratch) {
		context = e.ctx
		syn = e.scratch[:frames]
		fn(intrinsics.atomic_load(&e.synth_user), syn)
	}
	for i in 0 ..< u64(frames) {
		out: [2]f32
		e.stamps[(w + i) % RING] = i32(f64(pos) * e.speed) if playing else -1
		if playing {
			if pos < i64(len(e.vocal)) {
				v := e.vocal[pos]
				out += {f32(v[0]), f32(v[1])} * gv / 32768
			}
			if pos < i64(len(e.backing)) {
				v := e.backing[pos]
				out += {f32(v[0]), f32(v[1])} * gb / 32768
			}
			if e.once do out *= clamp(f32(min(pos - a, b - pos)) / FADE, 0, 1)
			pos += 1
			if b > a && pos == b && !e.once do pos = a
			if pos >= i64(len(e.vocal)) || e.once && pos >= b {
				playing = false
				intrinsics.atomic_store(&e.playing, false)
			}
		}
		if t := &e.heard; t.f0 > 0 || e.tone.f0 > 0 {
			if t.f0 == 0 do t.f0 = e.tone.f0
			if e.tone.f0 > 0 do t.f0 += (e.tone.f0 - t.f0) * 0.001
			e.phase += f64(t.f0) / 48000
			e.phase -= f64(int(e.phase))
			sum, left: f32
			for &a, k in t.amps {
				a += (e.tone.amps[k] - a) * 0.001
				left += a
				if a > 1e-5 do sum += a * math.sin(f32(e.phase) * math.TAU * f32(k + 1))
			}
			if left < 1e-4 && e.tone.f0 == 0 do t^ = {}
			out += sum
		}
		if syn != nil do out += syn[i]
		if dst != nil do dst[i] = {limit(out[0] * gm), limit(out[1] * gm)}
		e.ring[(w + i) % RING] = src[i] if src != nil else 0
	}
	if pos != was do intrinsics.atomic_compare_exchange_strong(&e.pos, was, pos) // unless the UI has just moved it
	intrinsics.atomic_store_explicit(&e.written, w + u64(frames), .Release)
}
