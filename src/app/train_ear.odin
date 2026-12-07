package app

// Ear training. A good note is played, then the same note with one quality taken down, and the job is to say which.
// The notes are the reference singer's clips (short held notes in the train folder's `ref`, named <singer>_<midi>.wav),
// and the five qualities are the ones the rest of the app measures, under plain names. The changed note is always
// set to the loudness of the original, so loudness is never the clue.

import "../dsp"
import "../measure"
import "base:intrinsics"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strings"

EAR_AMOUNTS := [?]f32{12, 8, 5} // dB taken off: obvious, medium, subtle
EAR_LEVELS := [?]string{"Obvious", "Medium", "Subtle"}

Ear_Words :: struct {
	name, less, lever: string,
}

@(rodata)
EAR_WORDS := [measure.Quality]Ear_Words {
	.Weight     = {"Weight", "Chest weight. With less of it the note sounds lighter and headier, less spoken.", "You change it at the folds: lean in, as if speaking the note. This is closure."},
	.Body       = {"Body", "The middle of the sound. With less of it the note sounds hollow, as if scooped out.", "You change it with the vowel: a shade more open, between your bright shape and your dark one."},
	.Brightness = {"Brightness", "The forward colour. With less of it the note sounds dull, as if a hand were over the mouth.", "You change it with the tongue: further forward and up. This is what the Whisper page tunes."},
	.Edge       = {"Edge", "The sharp ring on top. With less of it the note sounds soft and rounded off.", "You change it with twang: the narrow, bratty sound."},
	.Clean      = {"Clean", "How little breath is in it. With less of it the note sounds airy or husky.", "You change it with steadier air and firmer closure."},
}

Ear_Play :: enum {Original, Changed, Both}

Ear :: struct {
	files:   [dynamic]string, // clips in ref/
	scanned: bool,
	file:    int,
	f0:      f32,
	src, alt, both: [dynamic]f32,
	gain:    f32, // one playback gain for all three, so loudness is no clue
	what:    measure.Quality,
	level:   int,
	have:    bool,
	guess:   int, // -1: not answered yet
	right, asked: [measure.Quality]int,
	playing: Ear_Play,
	rounds:  int,
}

ear_scan :: proc(e: ^Ear) {
	e.scanned = true
	e.guess = -1
	dir, err := os.open(fmt.tprintf("%s/ref", train_dir()))
	if err != nil do return
	defer os.close(dir)
	infos, _ := os.read_dir(dir, -1, context.temp_allocator)
	for i in infos {
		// <singer>_<midi>.wav: a held note cut from a song
		n := i.name
		if !strings.has_suffix(n, ".wav") || len(n) < 8 || i.size > 6 * dsp.SR * 2 do continue
		d := n[len(n) - 6:len(n) - 4]
		if n[len(n) - 7] != '_' || d[0] < '0' || d[0] > '9' || d[1] < '0' || d[1] > '9' do continue
		append(&e.files, strings.clone(n))
	}
	slice.sort(e.files[:])
}

// ear_pitch: the note's pitch, as the middle of what the analyser reads across it.
ear_pitch :: proc(t: ^Train, x: []f32) -> f32 {
	if t.re == nil {
		t.re = new(dsp.Analyser)
		dsp.init(t.re)
	}
	f0s := make([dynamic]f32, context.temp_allocator)
	for at := 0; at + dsp.FFT_N <= len(x); at += 4 * dsp.HOP {
		f := dsp.analyse(t.re, x[at:][:dsp.FFT_N])
		if f.voiced do append(&f0s, f.f0)
	}
	if len(f0s) == 0 do return 0
	slice.sort(f0s[:])
	return f0s[len(f0s) / 2]
}

// ear_next: a new note and a new thing wrong with it.
ear_next :: proc(t: ^Train) {
	e := &t.ear
	if !e.scanned do ear_scan(e)
	if len(e.files) == 0 do return
	train_stop_play()
	for try in 0 ..< 8 {
		pick := rand.int_max(len(e.files))
		if pick == e.file && len(e.files) > 1 && try < 7 do continue
		data, err := os.read_entire_file(fmt.tprintf("%s/ref/%s", train_dir(), e.files[pick]), context.temp_allocator)
		if err != nil || len(data) <= 44 + 2 * dsp.SR / 2 do continue
		if data[22] != 1 || (cast(^u32le)&data[24])^ != dsp.SR do continue // mono, 48 kHz
		clear(&e.src)
		for s in slice.reinterpret([]i16, data[44:][:(len(data) - 44) / 2 * 2]) do append(&e.src, f32(s) / 32768)
		if len(e.src) > 3 * dsp.SR do resize(&e.src, 3 * dsp.SR)
		for i in 0 ..< 960 { 	// soft ends
			g := f32(i) / 960
			e.src[i] *= g
			e.src[len(e.src) - 1 - i] *= g
		}
		e.f0 = ear_pitch(t, e.src[:])
		if e.f0 <= 0 do continue
		e.file = pick
		e.what = rand.choice_enum(measure.Quality)
		alt := measure.worsen(e.src[:], e.f0, e.what, EAR_AMOUNTS[e.level], rand.uint64())
		defer delete(alt)
		clear(&e.alt);append(&e.alt, ..alt)
		clear(&e.both)
		append(&e.both, ..e.src[:])
		for _ in 0 ..< dsp.SR / 2 do append(&e.both, 0)
		append(&e.both, ..e.alt[:])
		peak: f32
		for v in e.src do peak = max(peak, abs(v))
		for v in e.alt do peak = max(peak, abs(v))
		e.gain = clamp(0.45 / max(peak, 1e-4), 0.2, 20)
		e.have, e.guess = true, -1
		e.rounds += 1
		ear_play(t, .Both)
		return
	}
	t.msg = "None of the clips in ref could be used: they need to be mono, 48 kHz, and a held note."
}

ear_play :: proc(t: ^Train, what: Ear_Play) {
	e := &t.ear
	if !e.have {
		ear_next(t)
		return
	}
	e.playing = what
	switch what {
	case .Original: train_play(e.src[:], 0, e.gain)
	case .Changed: train_play(e.alt[:], 0, e.gain)
	case .Both: train_play(e.both[:], 0, e.gain)
	}
}

ear_answer :: proc(t: ^Train, q: measure.Quality) {
	e := &t.ear
	if !e.have || e.guess >= 0 do return
	e.guess = int(q)
	e.asked[e.what] += 1
	if q == e.what do e.right[e.what] += 1
}

ear_draw :: proc(t: ^Train, body: Rect) {
	e := &t.ear
	if !e.scanned do ear_scan(e)
	fill(body, WING)
	border(body, RULE)
	x, y := body.x + 28, body.y + 30
	text("Which quality was taken down?", x, y + 8, 26, PAPER, .Left, .Serif)
	text("You hear a good note, then the same note with one thing reduced. They are equally loud. Listen first, then say which.", x, y + 34, 13, MUTE)
	if len(e.files) == 0 {
		_ = wrapped(fmt.tprintf("There are no notes to play yet. Put short clips of a singer holding one note (mono, 48 kHz, one to three seconds) in %s/ref, named like radke_62.wav: the singer, then the note as a MIDI number. tools/analysis/refclip.py cuts them from an imported song.", train_dir()), x, y + 80, 620, 14, PAPER)
		return
	}
	y += 62
	on := intrinsics.atomic_load(&t.playing)
	at(x, y, 190, 38);if button("The good note (1)", on && e.playing == .Original) do ear_play(t, .Original)
	at(x + 198, y, 190, 38);if button("The other one (2)", on && e.playing == .Changed) do ear_play(t, .Changed)
	at(x + 396, y, 220, 38);if button("Both in turn (space)", on && e.playing == .Both) do ear_play(t, .Both)
	lx := x + 660
	text("How much is taken off", lx, y - 8, 11, MUTE)
	for name, i in EAR_LEVELS {
		at(lx + f32(i) * 94, y, 90, 38)
		if button(name, e.level == i) && e.level != i {
			e.level = i
			e.have = false
		}
	}
	y += 70
	if !e.have {
		at(x, y, 240, 44)
		if button("Start (enter)") do ear_next(t)
	} else {
		note := midi_name(int(hz_midi(f64(e.f0)) + 0.5))
		text(fmt.tprintf("Round %d: %s, a held %s", e.rounds, strings.trim_suffix(e.files[e.file], ".wav"), note), x, y - 6, 12, MUTE)
		y += 14
		for w, q in EAR_WORDS {
			row := Rect{x, y, 900, 50}
			answered := e.guess >= 0
			is_it, picked := answered && q == e.what, answered && int(q) == e.guess
			if is_it do fill({row.x - 10, row.y - 4, row.w + 20, row.h}, {.35, .85, .55, .12})
			else if picked do fill({row.x - 10, row.y - 4, row.w + 20, row.h}, {1, .36, .32, .12})
			at(row.x, row.y, 150, 40)
			if button(w.name, picked) do ear_answer(t, q)
			text(w.less, row.x + 168, row.y + 17, 13, is_it ? PAPER : MUTE)
			if is_it do text(w.lever, row.x + 168, row.y + 35, 12, GOOD)
			y += 58
		}
		y += 6
		if e.guess >= 0 {
			okay := e.guess == int(e.what)
			text(okay ? "Yes." : fmt.tprintf("It was %s.", EAR_WORDS[e.what].name), x, y + 12, 22, okay ? GOOD : BAD, .Left, .Serif)
			text("Listen to both again with that in mind, then go on.", x + 150, y + 10, 13, MUTE)
			at(x + 520, y - 12, 160, 40)
			if button("Next (enter)") do ear_next(t)
		} else {
			text("Not sure? Play them again as often as you like; there is no clock.", x, y + 10, 13, MUTE)
		}
	}
	// The tally: which qualities the ear already hears
	sx := body.x + body.w - 300
	sy := body.y + 190
	text("So far", sx, sy, 13, PAPER)
	total, good := 0, 0
	for w, q in EAR_WORDS {
		sy += 26
		total += e.asked[q]
		good += e.right[q]
		text(w.name, sx, sy, 13, MUTE)
		bar := Rect{sx + 90, sy - 9, 130, 8}
		fill(bar, STAGE)
		if e.asked[q] > 0 do fill({bar.x, bar.y, bar.w * f32(e.right[q]) / f32(e.asked[q]), bar.h}, BRASS)
		text(e.asked[q] > 0 ? fmt.tprintf("%d of %d", e.right[q], e.asked[q]) : "not yet", bar.x + bar.w + 10, sy, 12, MUTE)
	}
	sy += 34
	if total > 0 do text(fmt.tprintf("%d right of %d", good, total), sx, sy, 20, PAPER, .Left, .Serif)
	_ = wrapped("The ones you miss most are the ones to listen for in your own takes. Move to Medium when Obvious is easy.", sx, sy + 26, 260, 12, MUTE)
}
