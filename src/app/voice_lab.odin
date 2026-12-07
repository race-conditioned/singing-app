package app

// The voice playground: the articulatory voice from src/voice, played live with every dial, and recorded as a
// track of dial movements that plays back exactly and exports to WAV.
//
// The voice runs on the audio thread (lab_synth). The UI hands it dials through a seqlock mailbox, so the audio
// thread never waits. While a track plays, the audio thread reads the track itself, so timing is sample exact.

import "../audio"
import "../dsp"
import "../voice"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import mu "vendor:microui"

Lab_Box :: struct {
	g:       voice.Gesture,
	pitch:   f64,
	body:    voice.Body,
	reset:   int, // bumped when the body changes: the voice restarts with it
	play:    int, // bumped to start the track
	playing: bool,
	play_from: f64, // seconds into the track
}

Lab_Page :: enum {Presets, Words, Tongue_Lips, Throat, Folds, Body, Practice}

Lab :: struct {
	// Audio thread
	v:          voice.Voice,
	got, got_reset, got_play: int,
	seq:        u64, // atomic; odd while the UI writes the box
	box:        Lab_Box,
	clock:      i64, // atomic: samples rendered
	play_t0:    i64,
	play_done:  bool, // atomic
	live_play:  bool, // audio thread: a track is playing
	out_ring:   [dsp.FFT_N]f32,
	glot_ring:  [4096]f32, // glottal area, mm², one per output sample
	ring_w:     u64, // atomic
	// UI
	ready:      bool,
	body_n:     int,
	body:       voice.Body,
	g:          voice.Gesture, // the dials
	breath:     f64, // lung pressure while sounding
	sounding:   bool, // breath on (button, key or mouse on the keyboard)
	held_by:    enum {None, Button, Key, Mouse},
	pitch:      f64,
	free_pitch: bool,
	base_note:  int, // lowest key on the keyboard
	reset:      int,
	page:       Lab_Page,
	track:      voice.Track,
	recording, playing: bool,
	rec_t0:     i64,
	play_n:     int,
	msg:        string,
	a:          dsp.Analyser,
	say:        [512]u8,
	say_len:    int,
	notes:      [512]u8,
	notes_len:  int,
	said:       string, // the phonemes, for display
	// Direct controls
	drag:       Drag,
	dragged:    rawptr,
	overlay:    enum {None, Pressure, Flow},
	// Measured on the audio thread, per section: mean and variance of pressure (Pa), mean |flow| (m³/s).
	p_mean, p_sq, u_abs: [voice.N_TRACT]f32,
	// The folds view: one cycle of glottal area, replayed slowly.
	cycle:      [2400]f32,
	cycle_n:    int,
	phase:      f64,
	open_frac:  f64,
	hover:      rawptr, // the handle under the mouse, for its hint
	drag_forms, last_want: [3]f64, // dragging a formant on the spectrum
	tube_s:     f64, // dragging on the tube: where, cm from the glottis
	ipa_hz:     [len(voice.IPA)][3]f64,
	ipa_body:   int,
	body_tweak: int, // bumped when a body knob turns
	vowel_now, vowel_second: int, // IPA vowels nearest the sound, and how far toward the second
	vowel_toward: f64,
	whisper:    bool,
	// A fitted phrase (voice_timeline.odin)
	tracks:     [2]voice.Track, // the singer's and mine
	has:        [2]bool,
	who:        int,
	timeline:   bool, // the timeline in place of the keyboard
	phrase_word: string,
	scrub:      bool, // held at scrub_t: controls edit the track there
	scrub_t:    f64,
	paused_g:   voice.Gesture,
	paused_pitch: f64,
	edited:     bool,
	sel_dial:   int, // offset into Gesture of the dial last touched, -1 none
	play_from:  f64,
	phrase_on:  bool, // the track shown is one of `tracks` (edits are kept when switching)
	// Following the song or the mic live (voice_follow.odin)
	follow:     Follow_Mode,
	follow_g:   voice.Gesture, // eased towards the latest fit
	follow_band, follow_hear: bool,
	follow_heard: [3]f64,
	follow_rate: f64,
	follow_f0:  f64, // the last pitch heard while following
	follow_full: bool, // showing the song's precomputed fit (folds included), not the live one
	has_moment: bool, // a note was taken: offer to hear its original
	strip_anchor: f64, // the song time at the middle of the words strip when a drag on it began
	prac:       Practice,
}

lab: ^Lab

lab_open :: proc() {
	if lab == nil {
		lab = new(Lab)
		l := lab
		l.body_n = 4
		l.body = voice.PRESETS[l.body_n]
		l.g = voice.sung(.AH, .Mix)
		l.breath = l.g.lung_pressure
		l.pitch = 220
		l.base_note = 48
		l.ipa_body = -1
		l.sel_dial = -1
		dsp.init(&l.a)
		voice.init(&l.v, l.body, silent(l.g))
		lab_send(l)
	}
	intrinsics.atomic_store(&app.audio.synth_user, rawptr(lab))
	intrinsics.atomic_store(&app.audio.synth, audio.Synth(lab_synth))
}

lab_close :: proc() {
	if lab != nil do follow_stop(lab)
	intrinsics.atomic_store(&app.audio.synth, nil)
	if lab != nil do lab.sounding = false
}

silent :: proc(g: voice.Gesture) -> voice.Gesture {
	o := g
	o.lung_pressure = 0
	return o
}

// The dials as heard: breath only while sounding, pitch free if asked.
lab_now :: proc(l: ^Lab) -> (g: voice.Gesture, pitch: f64) {
	g = l.g
	g.lung_pressure = l.sounding ? l.breath : 0
	if l.whisper { 	// folds held apart: the air hisses through without setting them going
		g.adduction = 0
		g.devoice = 1
	}
	pitch = l.free_pitch ? 0 : l.pitch
	return
}

lab_send :: proc(l: ^Lab) {
	s := intrinsics.atomic_load(&l.seq)
	intrinsics.atomic_store(&l.seq, s + 1)
	l.box.g, l.box.pitch = lab_now(l)
	l.box.body = l.body
	l.box.reset = l.reset
	l.box.play = l.play_n
	l.box.playing = l.playing
	l.box.play_from = l.play_from
	intrinsics.atomic_store(&l.seq, s + 2)
}

// lab_synth runs on the audio thread.
lab_synth :: proc(user: rawptr, out: []f32) {
	l := (^Lab)(user)
	s1 := intrinsics.atomic_load(&l.seq)
	if s1 & 1 == 0 && int(s1) != l.got {
		b := l.box
		if intrinsics.atomic_load(&l.seq) == s1 {
			l.got = int(s1)
			if b.reset != l.got_reset {
				l.got_reset = b.reset
				voice.init(&l.v, b.body, silent(b.g))
			}
			if b.playing && b.play != l.got_play {
				l.got_play = b.play
				l.play_t0 = l.clock
				intrinsics.atomic_store(&l.play_done, false)
				g0, _ := voice.at(&l.track, 0)
				voice.init(&l.v, l.track.body, silent(g0))
			}
			l.live_play = b.playing
			if !b.playing {
				l.v.target = b.g
				l.v.pitch = b.pitch
			}
		}
	}
	BLOCK :: 48
	for i := 0; i < len(out); i += BLOCK {
		n := min(BLOCK, len(out) - i)
		if l.live_play && !intrinsics.atomic_load(&l.play_done) {
			t := f64(l.clock + i64(i) - l.play_t0) / voice.RATE
			l.v.target, l.v.pitch = voice.at(&l.track, t)
			if t > voice.length(&l.track) + 0.5 do intrinsics.atomic_store(&l.play_done, true)
		}
		voice.render(&l.v, out[i:][:n])
		w := intrinsics.atomic_load(&l.ring_w)
		for k in 0 ..< n {
			l.out_ring[(w + u64(k)) % len(l.out_ring)] = out[i + k]
			l.glot_ring[(w + u64(k)) % len(l.glot_ring)] = l.v.glottis[(l.v.glot_w - u64(n) + u64(k)) % len(l.v.glottis)]
		}
		intrinsics.atomic_store(&l.ring_w, w + u64(n))
		// Sound pressure and airflow along the tube, for the overlays: sampled once a block, which over many blocks
		// lands on every part of the cycle.
		for k in 0 ..< voice.N_TRACT {
			p := f32(l.v.net.P[k])
			l.p_mean[k] += 0.02 * (p - l.p_mean[k])
			dp := p - l.p_mean[k]
			l.p_sq[k] += 0.02 * (dp * dp - l.p_sq[k])
			l.u_abs[k] += 0.01 * (abs(f32(l.v.net.U[k])) - l.u_abs[k])
		}
	}
	for &x in out do x *= 1.6 // the voice is quiet by itself (about -21 dBFS); the output limiter catches peaks
	intrinsics.atomic_add(&l.clock, i64(len(out)))
}

// Keys on the computer keyboard, as on a tracker: z s x d c v g b h n j m for the lower octave, q 2 w 3 e r 5 t 6
// y 7 u i for the one above.
LAB_KEYS := [?]string{"z", "s", "x", "d", "c", "v", "g", "b", "h", "n", "j", "m", "q", "2", "w", "3", "e", "r", "5", "t", "6", "y", "7", "u", "i"}

lab_key :: proc(name: string, down: bool) -> bool {
	l := lab
	if l == nil do return false
	for k, i in LAB_KEYS do if k == name {
		if down {
			l.scrub = false // a played note isn't an edit to the phrase
			l.pitch = midi_hz(f64(l.base_note + i))
			l.sounding = true
			l.held_by = .Key
		} else if l.held_by == .Key && math.abs(l.pitch - midi_hz(f64(l.base_note + i))) < 0.01 {
			l.sounding = false
		}
		return true
	}
	return false
}

// lab_live: whether the drawings take drags (not while a track plays or a voice is being followed).
lab_live :: proc(l: ^Lab) -> bool {return !l.playing && l.follow == .Off}

midi_hz :: proc(m: f64) -> f64 {return 440 * math.pow(2, (m - 69) / 12)}

lab_draw :: proc(l: ^Lab, dt: f32) {
	l.hover = nil
	// Toolbar
	x: f32 = NAV_END
	place(&x, 84)
	if button(l.sounding && l.held_by == .Button ? "Breathing" : "Breathe", l.sounding) {
		l.sounding = !l.sounding
		l.held_by = .Button
	}
	place(&x, 76)
	if button("Whisper", l.whisper) do l.whisper = !l.whisper
	place(&x, 86)
	if button("Free pitch", l.free_pitch) do l.free_pitch = !l.free_pitch
	place(&x, 98)
	if button("Follow song", l.follow == .Song) {
		if l.follow == .Song do follow_stop(l)
		else do follow_start(l, .Song)
	}
	place(&x, 88)
	if button("Follow mic", l.follow == .Mic) {
		if l.follow == .Mic do follow_stop(l)
		else do follow_start(l, .Mic)
	}
	x += 12
	place(&x, 70)
	if button(l.recording ? "Stop rec" : "Record", l.recording) && !l.playing {
		l.recording = !l.recording
		if l.recording {
			l.phrase_on, l.scrub = false, false
			clear(&l.track.keys)
			l.track.body = l.body
			l.rec_t0 = intrinsics.atomic_load(&l.clock)
			l.msg = ""
		} else do l.msg = fmt.aprintf("Recorded %.1f s", voice.length(&l.track))
	}
	place(&x, 56)
	if button(l.playing ? "Stop" : "Play", l.playing) && !l.recording && len(l.track.keys) > 1 {
		l.playing = !l.playing
		if l.playing {
			l.play_n += 1
			l.play_from = l.scrub ? l.scrub_t : 0
			if l.play_from >= voice.length(&l.track) - 0.05 do l.play_from = 0
			l.scrub = false
		}
	}
	place(&x, 56)
	if button("Save") do lab_save(l, false)
	place(&x, 64)
	if button("Export") do lab_save(l, true)
	place(&x, 56)
	if button("Load") do lab_load(l)
	if l.playing && intrinsics.atomic_load(&l.play_done) do l.playing = false
	status := l.msg
	if l.recording do status = fmt.tprintf("Recording %.1f s", f64(intrinsics.atomic_load(&l.clock) - l.rec_t0) / voice.RATE)
	if l.playing do status = fmt.tprintf("Playing %.1f / %.1f s", f64(intrinsics.atomic_load(&l.clock) - l.play_t0) / voice.RATE, voice.length(&l.track))
	if !app.audio.running do status = "Sound is off: the speakers didn't open (see Live)."
	if room := g.w - P - 180 - (x + 8); room > 60 { 	// up to the volume slider
		for len(status) > 0 && text_width(status, 13) > room do status = status[:len(status) - 1]
		text(status, x + 8, 30, 13, DIM)
	}

	// Record what is heard, once per frame.
	if l.recording {
		g, p := lab_now(l)
		append(&l.track.keys, voice.Key{t = f64(intrinsics.atomic_load(&l.clock) - l.rec_t0) / voice.RATE, pitch = p, g = g})
	}
	moment_poll(l)
	match_poll(l)
	// Following: the shown mouth comes from the live fit; with "Hear model" the voice sings it too.
	follow_shown: voice.Gesture
	follow_f0: f64
	if l.follow != .Off {
		fg, f0, voiced := follow_update(l, dt)
		follow_shown = l.g
		for d in voice.VOWEL_DIALS do voice.dial(&follow_shown, d)^ = voice.dial(&fg, d)^
		if l.follow_full { 	// the precomputed fit has the folds, distortion and the rest too
			lung := follow_shown.lung_pressure
			follow_shown = fg
			follow_shown.lung_pressure = lung
			if fg.lung_pressure > 0 do l.breath = fg.lung_pressure
		}
		follow_f0 = f0
		if l.follow_hear {
			l.g = follow_shown
			if f0 > 0 do l.pitch = f0
			l.free_pitch = false
			l.sounding = voiced
			l.held_by = .None
		} else if l.held_by == .None do l.sounding = false
	}
	lab_send(l) // while a track plays the audio thread ignores the dials and reads the track

	// What's being heard: during playback, the track's dials.
	gs, pitch := lab_now(l)
	body := l.body
	if l.playing {
		t := f64(intrinsics.atomic_load(&l.clock) - l.play_t0) / voice.RATE
		gs, pitch = voice.at(&l.track, t)
		body = l.track.body
	}
	if l.follow != .Off {
		gs, pitch = follow_shown, follow_f0
		body = fol.body
	}
	sh := voice.shape(&body, &gs)
	net := new(voice.Net, context.temp_allocator)
	voice.net_init(net, voice.INNER)
	voice.net_params(net, &body, &sh)
	forms: [3]f64
	voice.peaks(net, 150, 5000, forms[:])

	top: f32 = 56
	keys_h: f32 = l.follow != .Off ? 120 : (l.timeline && len(l.track.keys) > 1 ? 190 : 86)
	H := g_h() - top - keys_h - 2 * P
	left := Rect{P, top, clamp(g.w * 0.33, 420, 640), H}
	ipa_now(l, &body, forms)
	// Coaching: the target's shape over mine, and its spot on the vowel chart.
	ghost: voice.Shape
	target_forms: [3]f64
	tg, tf, coaching := live_target(l)
	if coaching {
		ghost = voice.shape(&body, &tg)
		target_forms = tf
	}
	head_draw(l, panel(left, coaching ? "AIRWAY  you · amber: target" : "AIRWAY  glottis to lips"), &body, &sh, forms, pitch, coaching ? &ghost : nil)
	at(left.x + left.w - 262, left.y + 6, 120, 20)
	if button("Sound pressure", l.overlay == .Pressure) do l.overlay = l.overlay == .Pressure ? .None : .Pressure
	at(left.x + left.w - 136, left.y + 6, 124, 20)
	if button("Airflow", l.overlay == .Flow) do l.overlay = l.overlay == .Flow ? .None : .Flow
	mid := Rect{left.x + left.w + P, top, clamp(g.w * 0.33, 400, 600), 0}
	tube := Rect{mid.x, top, mid.w, 124}
	tube_draw(l, panel(tube, "TUBE  glottis to lips"), &body, &sh)
	folds := Rect{mid.x, tube.y + tube.h + P, mid.w, 200}
	folds_view(l, panel(folds, "VOCAL FOLDS  from above"), &body, dt)
	spec := Rect{mid.x, folds.y + folds.h + P, mid.w, 160}
	spectrum_draw(l, panel(spec, coaching ? "SPECTRUM  your voice · formant goals" : "SPECTRUM  tube and sound"), net, &body, forms, target_forms)
	chart := Rect{mid.x, spec.y + spec.h + P, mid.w, left.y + left.h - spec.y - spec.h - P}
	lab_vowels(l, panel(chart, "VOWELS  F1 / F2"), &body, forms, target_forms)
	right := Rect{mid.x + mid.w + P, top, g.w - mid.x - mid.w - 2 * P, left.h}
	mu.push_id(&ui, "dials") // the panels' buttons apart from the toolbar's (both have a Play)
	dials_draw(l, panel(right, "VOICE"), dt)
	mu.pop_id(&ui)
	mu.push_id(&ui, "bottom")
	defer mu.pop_id(&ui)
	if l.follow != .Off do follow_bar(l, Rect{P, g_h() - keys_h - P, g.w - 2 * P, keys_h}, dt)
	else if l.timeline && len(l.track.keys) > 1 do timeline_draw(l, Rect{P, g_h() - keys_h - P, g.w - 2 * P, keys_h})
	else {
		keyboard(l, Rect{P, g_h() - keys_h - P, g.w - 2 * P, keys_h})
		if l.has[0] {
			at(g.w - P - 110, g_h() - keys_h - P - 28, 110, 24)
			if button("Timeline") do l.timeline = true
		}
		if l.has_moment {
			at(g.w - P - 290, g_h() - keys_h - P - 28, 170, 24)
			if button("Hear the original note") do moment_hear()
		}
	}
	// The dial being turned is the one the timeline draws.
	if l.drag != .None && l.dragged != nil {
		off := int(uintptr(l.dragged)) - int(uintptr(&l.g))
		if off >= 0 && off < size_of(voice.Gesture) do l.sel_dial = off
	}
	scrub_edit(l)
	drag_end(l)
}

g_h :: proc() -> f32 {return g.h}

lab_save :: proc(l: ^Lab, wav: bool) {
	if len(l.track.keys) < 2 {
		l.msg = "Record something first."
		return
	}
	dir := "/data/singing_tool/voice_tracks"
	if !os.exists("/data/singing_tool") do dir = "voice_tracks"
	_ = os.make_directory_all(dir)
	stamp := time.now()
	y, mo, d := time.date(stamp)
	h, mi, s := time.clock(stamp)
	name := fmt.tprintf("take_%04d%02d%02d_%02d%02d%02d", y, int(mo), d, h, mi, s)
	json_path, _ := filepath.join({dir, fmt.tprintf("%s.json", name)}, context.temp_allocator)
	last, _ := filepath.join({dir, "last.json"}, context.temp_allocator)
	ok := voice.save_track(&l.track, json_path) && voice.save_track(&l.track, last)
	l.msg = ok ? fmt.aprintf("Saved %s", json_path) : "Couldn't save."
	if wav && ok {
		x := voice.render_track(&l.track, context.temp_allocator)
		wav_path, _ := filepath.join({dir, fmt.tprintf("%s.wav", name)}, context.temp_allocator)
		l.msg = voice.write_wav(wav_path, x) ? fmt.aprintf("Exported %s", wav_path) : "Couldn't write the WAV."
	}
}

lab_load :: proc(l: ^Lab) {
	dir := os.exists("/data/singing_tool") ? "/data/singing_tool/voice_tracks" : "voice_tracks"
	last, _ := filepath.join({dir, "last.json"}, context.temp_allocator)
	tr: voice.Track
	if !voice.load_track(&tr, last) {
		l.msg = "Nothing saved yet."
		return
	}
	l.phrase_on, l.scrub = false, false
	delete(l.track.keys)
	l.track = tr
	l.msg = fmt.aprintf("Loaded the last take, %.1f s", voice.length(&l.track))
}

// lab_words: the typed text as a track, spoken or sung, and play it.
lab_words :: proc(l: ^Lab, sing: bool) {
	if l.recording || l.playing do return
	text := string(l.say[:l.say_len])
	ph, unknown := voice.phonemes(text)
	if len(ph) == 0 {
		l.said = len(voice.dict) == 0 ? "The pronouncing dictionary is missing: /data/singing_tool/models/cmudict" : "Type some words first."
		return
	}
	base, _ := lab_now(l)
	base.lung_pressure = l.breath
	pr: voice.Prosody
	pitch := l.pitch
	if sing {
		// Notes: "E4" or "E4:0.6" (seconds); without notes every syllable gets the keyboard's note.
		pitches := make([dynamic]f64, context.temp_allocator)
		lengths := make([dynamic]f64, context.temp_allocator)
		for tok in strings.fields(string(l.notes[:l.notes_len]), context.temp_allocator) {
			name, _, secs := strings.partition(tok, ":")
			hz := voice.note_hz(name)
			if hz == 0 do continue
			d, ok := strconv.parse_f64(secs)
			append(&pitches, hz)
			append(&lengths, ok ? d : 0.4)
		}
		vowels := 0
		for p in ph do if q, ok := voice.find_phone(p); ok && (q.manner == .Vowel || q.manner == .Diphthong) do vowels += 1
		for len(pitches) < vowels {append(&pitches, len(pitches) > 0 ? pitches[len(pitches) - 1] : l.pitch); append(&lengths, 0.4)}
		pr = {pitch = pitches[:], length = lengths[:]}
		pitch = 0
	}
	l.phrase_on, l.scrub = false, false
	delete(l.track.keys)
	l.track = voice.speak(l.body, ph[:], base, pitch, voice.SPEECH, pr)
	l.playing = true
	l.play_n += 1
	b := strings.builder_make(context.temp_allocator)
	for p in ph do fmt.sbprintf(&b, "%s ", p)
	if len(unknown) > 0 do fmt.sbprintf(&b, "\nNot in the dictionary (skipped): %v", unknown)
	delete(l.said)
	l.said = strings.clone(strings.to_string(b))
}

wrap_text :: proc(s: string, x, y, w, size: f32, c: Color) {
	line := strings.builder_make(context.temp_allocator)
	yy := y
	for word in strings.fields(s, context.temp_allocator) {
		if text_width(strings.to_string(line), size) + text_width(word, size) > w {
			text(strings.to_string(line), x, yy, size, c)
			strings.builder_reset(&line)
			yy += size + 6
		}
		strings.write_string(&line, word)
		strings.write_byte(&line, ' ')
	}
	text(strings.to_string(line), x, yy, size, c)
}

// ---- Dials ----

lab_dial :: proc(y: ^f32, x, w: f32, label: string, v: ^f64, lo, hi: f64) -> bool {
	at(x, y^, w, 24)
	y^ += 28
	f := f32(v^)
	mu.push_id(&ui, label)
	changed := .CHANGE in mu.slider(&ui, &f, f32(lo), f32(hi), 0, fmt.tprintf("%s  %%.2f", label))
	mu.pop_id(&ui)
	if changed do v^ = f64(f)
	return changed
}

dials_draw :: proc(l: ^Lab, r: Rect, dt: f32) {
	@(static, rodata) pages := [Lab_Page]string{.Presets = "Presets", .Words = "Words", .Tongue_Lips = "Mouth", .Throat = "Throat", .Folds = "Folds", .Body = "Body", .Practice = "Practice"}
	x := r.x
	pw := (r.w - f32(len(Lab_Page) - 1) * 4) / f32(len(Lab_Page))
	for name, p in pages {
		at(x, r.y, pw, 26)
		if button(name, l.page == p) do l.page = p
		x += pw + 4
	}
	y := r.y + 36
	w := r.w
	g := &l.g
	switch l.page {
	case .Presets:
		text("Voice type", r.x, y + 8, 12, DIM);y += 16
		cols :: 3
		bw := (w - 8) / cols
		for &b, i in voice.PRESETS {
			at(r.x + f32(i % cols) * (bw + 4), y + f32(i / cols) * 28, bw, 24)
			if button(b.name, l.body_n == i) {
				l.body_n = i
				l.body = b
				l.reset += 1
				l.base_note = i < 7 ? 48 - (i < 3 ? 5 : 0) : 55
			}
		}
		y += 4 * 28 + 10
		text("Vowel", r.x, y + 8, 12, DIM);y += 16
		for v, i in voice.Vowel {
			at(r.x + f32(i % cols) * (bw + 4), y + f32(i / cols) * 28, bw, 24)
			if button(voice.VOWEL_NAMES[v]) {
				keep := g^
				g^ = voice.VOWELS[v]
				copy_folds(g, &keep)
			}
		}
		y += 3 * 28 + 10
		text("Register", r.x, y + 8, 12, DIM);y += 16
		for rg, i in voice.Register {
			at(r.x + f32(i % 4) * ((w - 12) / 4 + 4), y + f32(i / 4) * 28, (w - 12) / 4, 24)
			if button(fmt.tprintf("%v", rg)) {
				g^ = voice.with_folds(g^, rg)
				l.breath = g.lung_pressure
				l.free_pitch = rg == .Fry
			}
		}
		y += 2 * 28 + 10
		text("Technique (adds to the current dials)", r.x, y + 8, 12, DIM);y += 16
		for tq, i in voice.Technique {
			at(r.x + f32(i % 2) * ((w - 4) / 2 + 4), y + f32(i / 2) * 28, (w - 4) / 2, 24)
			if button(voice.TECHNIQUE_NAMES[tq]) {
				voice.apply(g, tq)
				l.breath = max(l.breath, g.lung_pressure)
			}
		}
		y += 5 * 28 + 6
		at(r.x, y, (w - 4) / 2, 24)
		if button("Reset dials") {
			g^ = voice.sung(.AH, .Mix)
			l.breath = g.lung_pressure
		}
	case .Words:
		text("Say or sing (the current dials set the voice)", r.x, y + 8, 12, DIM)
		y += 18
		at(r.x, y, w, 28)
		mu.push_id(&ui, "say")
		mu.textbox(&ui, l.say[:], &l.say_len)
		mu.pop_id(&ui)
		y += 36
		text("Notes, one per syllable: E4 E4 D4:0.6 ... (blank: the keyboard's note)", r.x, y + 8, 12, DIM)
		y += 18
		at(r.x, y, w, 28)
		mu.push_id(&ui, "notes")
		mu.textbox(&ui, l.notes[:], &l.notes_len)
		mu.pop_id(&ui)
		y += 36
		at(r.x, y, (w - 8) / 3, 26)
		if button("Speak") do lab_words(l, false)
		at(r.x + (w - 8) / 3 + 4, y, (w - 8) / 3, 26)
		if button("Sing") do lab_words(l, true)
		at(r.x + 2 * ((w - 8) / 3 + 4), y, (w - 8) / 3, 26)
		if button("Speech voice") {
			g^ = voice.with_folds(g^, .Speech)
			l.breath = g.lung_pressure
			l.pitch = l.body_n < 7 ? 120 : 210
		}
		y += 40
		if len(l.said) > 0 do wrap_text(l.said, r.x, y, w, 12, DIM)
	case .Tongue_Lips:
		k := knobs_start(r, y)
		knob_section(&k, "Tongue")
		knob(l, knob_at(&k), "BACK–FRONT", &g.tongue_pos, -1, 1, TONGUE)
		knob(l, knob_at(&k), "HEIGHT", &g.tongue_height, 0, 1, TONGUE)
		knob(l, knob_at(&k), "ROOT", &g.tongue_root, -1, 1, TONGUE)
		knob(l, knob_at(&k), "R (BUNCHED)", &g.rhotic, 0, 1, TONGUE)
		knob(l, knob_at(&k), "TIP UP", &g.tongue_tip, 0, 1, TONGUE * {.7, 1, .8, 1})
		knob(l, knob_at(&k), "TIP PLACE", &g.tip_place, -1, 1, TONGUE * {.7, 1, .8, 1})
		knob(l, knob_at(&k), "TONGUE BACK", &g.tongue_back, 0, 1, TONGUE * {.7, 1, .8, 1})
		knob_section(&k, "Jaw and lips")
		knob(l, knob_at(&k), "JAW", &g.jaw, 0, voice.JAW_MAX, JAW_C)
		knob(l, knob_at(&k), "LIPS OPEN", &g.lip_open, 0, voice.LIPS_MAX, LIP)
		knob(l, knob_at(&k), "ROUND", &g.lip_round, 0, 1, LIP)
		knob(l, knob_at(&k), "SMILE", &g.lip_spread, 0, 1, LIP)
		knob(l, knob_at(&k), "LIPS SHUT", &g.lips_closed, 0, 1, LIP)
		knob(l, knob_at(&k), "CHEEKS UP", &g.cheeks, 0, 1, LIP)
		y = knobs_end(&k) + 8
		wrap_text("Tip place: −1 teeth · 0 ridge · 1 further back. Drag a knob up or down (shift: fine), or scroll over it. The targets on the airway drag too.", r.x, y, w, 11, DIM)
	case .Throat:
		k := knobs_start(r, y)
		knob_section(&k, "Throat")
		knob(l, knob_at(&k), "LARYNX", &g.larynx, -1, voice.LARYNX_MAX, CYAN, {unit = "cm", scale = 1.5, digits = 1})
		knob(l, knob_at(&k), "TWANG", &g.twang, 0, 1, CYAN)
		knob(l, knob_at(&k), "SQUEEZE", &g.pharynx_squeeze, 0, 1, CYAN)
		knob(l, knob_at(&k), "SOFT PALATE", &g.velum, 0, 1, INK)
		knob_section(&k, "Distortion: false folds (starts near 0.85, slack)")
		knob(l, knob_at(&k), "FALSE FOLDS", &g.false_folds, 0, 1, AMBER)
		knob(l, knob_at(&k), "TENSION", &g.false_tension, 0, 1, AMBER)
		knob_section(&k, "Growl: aryepiglottic folds (starts near 0.9)")
		knob(l, knob_at(&k), "GROWL", &g.growl, 0, 1, RED)
		knob(l, knob_at(&k), "TENSION", &g.growl_tension, 0, 1, RED)
	case .Folds:
		k := knobs_start(r, y)
		knob_section(&k, "Breath and pitch")
		knob(l, knob_at(&k), "BREATH", &l.breath, 0, 4, FOLD_C, {unit = "cmH₂O", scale = 10.2, digits = 0})
		if l.free_pitch do knob(l, knob_at(&k), "STRETCH (CT)", &g.ct, -0.6, 1.3, FOLD_C)
		else do knob(l, knob_at(&k), "PITCH", &l.pitch, 40, 1200, FOLD_C, {unit = "Hz", scale = 1, digits = 0, log = true})
		knob_section(&k, "The folds")
		knob(l, knob_at(&k), "WEIGHT (TA)", &g.ta, 0, 1, FOLD_C)
		knob(l, knob_at(&k), "CLOSURE", &g.adduction, 0, 1, FOLD_C)
		knob(l, knob_at(&k), "LEAK", &g.breath_gap, 0, 0.1, FOLD_C, {unit = "cm²", scale = 1, digits = 2})
		knob(l, knob_at(&k), "MISMATCH", &g.asymmetry, 0, 1, FOLD_C)
		knob(l, knob_at(&k), "JITTER", &g.jitter, 0, 1, AMBER)
		knob(l, knob_at(&k), "DEVOICE", &g.devoice, 0, 1, FOLD_C)
		y = knobs_end(&k) + 8
		if !l.free_pitch do wrap_text(fmt.tprintf("Stretch (CT) follows the pitch: %.2f. Free pitch lets you set it.", l.v.now.ct), r.x, y, w, 11, DIM)
		wrap_text("Weight: 0 thin (head), 1 thick (chest). Closure: how hard the folds are pressed together. Jitter: cycle-to-cycle grit and breath noise (Chester's belted \"up\" is about 0.5).", r.x, y + 34, w, 11, DIM)
	case .Practice:
		practice_draw(l, {r.x, y, r.w, r.y + r.h - y}, dt)
	case .Body:
		bd := &l.body
		k := knobs_start(r, y)
		changed := false
		knob_section(&k, "Larynx")
		changed |= knob(l, knob_at(&k), "FOLD LENGTH", &bd.fold_length, 0.7, 2.0, BODY_C, {unit = "cm", scale = 1, digits = 2})
		changed |= knob(l, knob_at(&k), "FOLD THICK", &bd.fold_thickness, 0.15, 0.45, BODY_C, {unit = "cm", scale = 1, digits = 2})
		changed |= knob(l, knob_at(&k), "FALSE FOLDS", &bd.false_fold_size, 0.5, 1.5, BODY_C)
		changed |= knob(l, knob_at(&k), "EPILARYNX", &bd.epilarynx_length, 1.5, 3.5, BODY_C, {unit = "cm", scale = 1, digits = 1})
		knob_section(&k, "Throat")
		changed |= knob(l, knob_at(&k), "EPI AREA", &bd.epilarynx_area, 0.4, 2, BODY_C, {unit = "cm²", scale = 1, digits = 1})
		changed |= knob(l, knob_at(&k), "LENGTH", &bd.pharynx_length, 4, 9, BODY_C, {unit = "cm", scale = 1, digits = 1})
		changed |= knob(l, knob_at(&k), "DEPTH", &bd.pharynx_depth, 1, 2.5, BODY_C, {unit = "cm", scale = 1, digits = 1})
		changed |= knob(l, knob_at(&k), "TONSILS", &bd.tonsils, 0, 1, BODY_C)
		knob_section(&k, "Mouth and nose")
		changed |= knob(l, knob_at(&k), "LENGTH", &bd.oral_length, 5, 9, BODY_C, {unit = "cm", scale = 1, digits = 1})
		changed |= knob(l, knob_at(&k), "PALATE HIGH", &bd.palate_height, 0.5, 1.8, BODY_C, {unit = "cm", scale = 1, digits = 1})
		changed |= knob(l, knob_at(&k), "PALATE WIDE", &bd.palate_width, 2.4, 4, BODY_C, {unit = "cm", scale = 1, digits = 1})
		changed |= knob(l, knob_at(&k), "MOUTH WIDE", &bd.mouth_width, 3.5, 5.5, BODY_C, {unit = "cm", scale = 1, digits = 1})
		changed |= knob(l, knob_at(&k), "TONGUE SIZE", &bd.tongue_size, 0.8, 1.3, BODY_C)
		changed |= knob(l, knob_at(&k), "NOSE", &bd.nasal_area, 1, 3, BODY_C, {unit = "cm²", scale = 1, digits = 1})
		changed |= knob(l, knob_at(&k), "WALLS SOFT", &bd.wall_softness, 0.5, 2, BODY_C)
		if changed do l.body_tweak += 1 // the vowel chart moves with the body
	}
}

copy_folds :: proc(to, from: ^voice.Gesture) {
	to.ct, to.ta, to.adduction, to.breath_gap, to.asymmetry = from.ct, from.ta, from.adduction, from.breath_gap, from.asymmetry
	to.lung_pressure, to.false_folds, to.false_tension = from.lung_pressure, from.false_folds, from.false_tension
	to.larynx, to.twang, to.pharynx_squeeze, to.velum, to.cheeks = from.larynx, from.twang, from.pharynx_squeeze, from.velum, from.cheeks
}

// ---- Keyboard ----

keyboard :: proc(l: ^Lab, r: Rect) {
	fill(r, PANEL);border(r, EDGE)
	at(r.x + 6, r.y + 6, 28, 24)
	if button("-") do l.base_note = max(l.base_note - 12, 24)
	at(r.x + 6, r.y + 34, 28, 24)
	if button("+") do l.base_note = min(l.base_note + 12, 84)
	kx := r.x + 40
	whites := 0
	for i in 0 ..= 24 do if !is_black(l.base_note + i) do whites += 1
	kw := (r.w - 46) / f32(whites)
	mouse := Vec{f32(ui.mouse_pos.x), f32(ui.mouse_pos.y)}
	down := .LEFT in ui.mouse_down_bits
	hit := -1
	// White keys, then black on top.
	for pass in 0 ..< 2 {
		wx := kx
		for i in 0 ..= 24 {
			n := l.base_note + i
			black := is_black(n)
			if !black {
				if pass == 0 {
					k := Rect{wx, r.y + 4, kw - 2, r.h - 8}
					lit := l.sounding && math.abs(l.pitch - midi_hz(f64(n))) < 0.5
					fill(k, lit ? AMBER : Color{.82, .84, .87, 1})
					if n % 12 == 0 do text(fmt.tprintf("C%d", n / 12 - 1), k.x + 4, k.y + k.h - 10, 11, DIM)
					if inside(k, mouse) do hit = n
				}
				wx += kw
			} else if pass == 1 {
				k := Rect{wx - kw * 0.3, r.y + 4, kw * 0.6, (r.h - 8) * 0.6}
				lit := l.sounding && math.abs(l.pitch - midi_hz(f64(n))) < 0.5
				fill(k, lit ? AMBER : Color{.1, .11, .13, 1})
				if inside(k, mouse) do hit = n
			}
		}
	}
	if down && hit >= 0 && (l.held_by == .Mouse || !l.sounding || inside(r, mouse)) {
		if !(l.sounding && l.held_by == .Mouse) || math.abs(l.pitch - midi_hz(f64(hit))) > 0.01 {
			l.pitch = midi_hz(f64(hit))
			l.sounding = true
			l.held_by = .Mouse
		}
	} else if !down && l.held_by == .Mouse && l.sounding {
		l.sounding = false
	}
}

is_black :: proc(n: int) -> bool {
	switch n % 12 {
	case 1, 3, 6, 8, 10: return true
	}
	return false
}


// lab_body: the body chosen in the playground (the lyric tenor until one is picked), for fitting.
lab_body :: proc() -> voice.Body {return lab != nil ? lab.body : voice.TENOR}

// lab_play: play a track through the playground's voice from any screen (the Word screen's "Model" buttons).
lab_play :: proc(tr: voice.Track) {
	lab_open()
	l := lab
	if l.recording do return
	l.phrase_on, l.scrub = false, false
	delete(l.track.keys)
	l.track = tr
	l.body = tr.body
	l.playing = true
	l.play_n += 1
	lab_send(l)
}
