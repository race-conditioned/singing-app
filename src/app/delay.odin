package app

// Measuring the delay from speaker to mic.

import "../audio"
import "../dsp"
import "core:fmt"

Delay :: struct {
	armed, on: bool,
	clicks:    []audio.Stereo,
	mic:       []f32, // by song position
	last:      int, // latest position heard
	after:     int, // samples heard since the clicks ended
	back:      i64, // where the song was
}

delay_start :: proc() {
	d := &app.delay
	if d.on do return
	if !d.armed {
		d.armed = true
		app.live.msg = "Hold one side of your headphones against the mic, then press Set delay again."
		return
	}
	if !app.audio.running do toggle_mic()
	if !app.audio.running do return
	if d.clicks == nil do d.clicks = audio.clicks()
	delete(d.mic)
	d.armed, d.on, d.mic, d.last, d.after = false, true, make([]f32, audio.CLICK_LENGTH), 0, 0
	app.live.msg = "Listening for the clicks…"
	d.back = audio.position(&app.audio)
	audio.source(&app.audio, d.clicks, nil, 1)
	app.audio.vocal_vol = 1
	audio.play_once(&app.audio, 0, audio.CLICK_LENGTH)
}

delay_hear :: proc(hop: []f32, stamp: i32) {
	d := &app.delay
	if stamp < 0 {
		if d.last > 0 do d.after += len(hop)
		return
	}
	d.last = int(stamp)
	start := int(stamp) + 1 - len(hop)
	for v, i in hop do if k := start + i; k >= 0 && k < len(d.mic) do d.mic[k] = v
}

delay_poll :: proc() {
	d := &app.delay
	if !d.on || d.after == 0 && (app.audio.playing || d.last == 0) do return
	d.on = false
	use_song()
	audio.seek(&app.audio, d.back)
	if n, ok := audio.find_delay(d.mic); ok {
		app.live.set.latency_ms = f32(n) * 1000 / dsp.SR
		app.live.msg = fmt.aprintf("Delay set to %.0f ms.", app.live.set.latency_ms)
	} else do app.live.msg = "Couldn't hear the clicks. Turn the volume up, or hold the headphones closer to the mic."
}
