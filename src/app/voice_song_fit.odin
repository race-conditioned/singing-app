package app

// The whole song fitted ahead of time, so following it shows exactly the shape of the sound being heard instead
// of chasing it. Two stages, both in the background and both saved in the song's folder:
//   1. the mouth and larynx for every 10 ms frame, from the song's own analysis, on all cores (seconds);
//   2. the folds, closure, distortion, twang (and high notes' vowels) for every ~120 ms piece (minutes: a song
//      is fitted once, and pieces fill in as they're done).

import "../dsp"
import "../song"
import "../voice"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"

SONG_FIT_VERSION :: 3

Song_Fit :: struct {
	dir:       string,
	body:      voice.Body,
	keys:      []voice.Key, // one per song frame; folds fields filled in by stage 2
	mouth:     bool, // atomic: stage 1 done
	pieces:    []voice.Piece,
	done:      []bool, // per piece: its folds are in keys
	pieces_done: int, // atomic
	progress:  f64, // atomic, stage 1
	running:   bool, // atomic: stop asked when false
	worker:    ^thread.Thread,
	save_lock: sync.Mutex,
	scale:     f64,
}

sfit: Song_Fit

song_fit_path :: proc(dir: string, body: ^voice.Body) -> string {
	return fmt.aprintf("%s/voicefit_%s.bin", dir, body.name)
}

// song_fit_start: fit (or load) the open song for this body. Does nothing if it's already the one fitted.
song_fit_start :: proc(body: voice.Body) {
	s := app.game.song
	if !app.game.set_up || len(s.frames) == 0 do return
	if sfit.dir == s.dir && sfit.body.name == body.name && sfit.worker != nil do return
	song_fit_stop()
	delete(sfit.keys); delete(sfit.pieces); delete(sfit.done)
	sfit = {dir = s.dir, body = body}
	intrinsics.atomic_store(&sfit.running, true)
	sfit.worker = thread.create_and_start_with_poly_data(&sfit, song_fit_work)
}

song_fit_stop :: proc() {
	if sfit.worker == nil do return
	intrinsics.atomic_store(&sfit.running, false)
	thread.join(sfit.worker)
	thread.destroy(sfit.worker)
	sfit.worker = nil
}

// What's saved: a header, the keys, and which pieces are done (so stage 2 picks up where it stopped).
Fit_Header :: struct {
	magic:   [4]u8,
	version: u32,
	key_size, n_keys, n_pieces: u32,
	scale:   f64,
}

song_fit_save :: proc(f: ^Song_Fit, scale: f64) {
	sync.lock(&f.save_lock)
	defer sync.unlock(&f.save_lock)
	h := Fit_Header{magic = {'V', 'F', 'I', 'T'}, version = SONG_FIT_VERSION, key_size = size_of(voice.Key), n_keys = u32(len(f.keys)), n_pieces = u32(len(f.pieces)), scale = scale}
	data := make([dynamic]u8, context.temp_allocator)
	append(&data, ..slice.bytes_from_ptr(&h, size_of(h)))
	append(&data, ..slice.to_bytes(f.keys))
	append(&data, ..slice.to_bytes(f.pieces))
	append(&data, ..slice.to_bytes(f.done))
	path := song_fit_path(f.dir, &f.body)
	defer delete(path)
	_ = os.write_entire_file(path, data[:])
}

song_fit_load :: proc(f: ^Song_Fit, n_frames: int) -> (scale: f64, ok: bool) {
	path := song_fit_path(f.dir, &f.body)
	defer delete(path)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return
	defer delete(data)
	if len(data) < size_of(Fit_Header) do return
	h := (^Fit_Header)(raw_data(data))^
	if h.magic != {'V', 'F', 'I', 'T'} || h.version != SONG_FIT_VERSION || h.key_size != size_of(voice.Key) || int(h.n_keys) != n_frames do return
	at := size_of(Fit_Header)
	nk, np := int(h.n_keys), int(h.n_pieces)
	if len(data) != at + nk * size_of(voice.Key) + np * size_of(voice.Piece) + np do return
	f.keys = make([]voice.Key, nk)
	copy(slice.to_bytes(f.keys), data[at:][:nk * size_of(voice.Key)])
	at += nk * size_of(voice.Key)
	f.pieces = make([]voice.Piece, np)
	copy(slice.to_bytes(f.pieces), data[at:][:np * size_of(voice.Piece)])
	at += np * size_of(voice.Piece)
	f.done = make([]bool, np)
	copy(slice.to_bytes(f.done), data[at:][:np])
	return h.scale, true
}

song_fit_work :: proc(f: ^Song_Fit) {
	s := app.game.song
	frames := s.frames
	// The singer's tract length, from their F3 over the song.
	f3s := make([dynamic]f64, context.temp_allocator)
	for fr in frames do if fr.voiced && fr.forms[2] > 0 do append(&f3s, f64(fr.forms[2]))
	scale := 1.0
	if len(f3s) > 20 {
		slice.sort(f3s[:])
		sum: f64
		for v in f3s[len(f3s) / 4:3 * len(f3s) / 4] do sum += v
		f.body, scale = voice.body_for_f3(f.body, sum / f64(3 * len(f3s) / 4 - len(f3s) / 4))
	}
	f.scale = scale
	if _, ok := song_fit_load(f, len(frames)); ok {
		intrinsics.atomic_store(&f.progress, 1)
		intrinsics.atomic_store(&f.mouth, true)
		n := 0
		for d in f.done do if d do n += 1
		intrinsics.atomic_store(&f.pieces_done, n)
	} else {
		// Stage 1: the mouth, every frame.
		heard := make([]voice.Heard, len(frames))
		defer delete(heard)
		for fr, i in frames do heard[i] = {voiced = fr.voiced, level = f64(fr.level), f0 = f64(fr.f0), forms = {f64(fr.forms[0]), f64(fr.forms[1]), f64(fr.forms[2])}}
		tr := voice.fit_track_parallel(f.body, heard, 16, &f.progress)
		f.keys = make([]voice.Key, len(frames))
		copy(f.keys, tr.keys[:])
		delete(tr.keys)
		// The pieces for stage 2: voiced stretches cut into ~120 ms, with what the folds fit needs.
		pieces := make([dynamic]voice.Piece)
		for i := 0; i < len(frames); {
			if !frames[i].voiced {i += 1; continue}
			j := i
			for j < len(frames) && frames[j].voiced do j += 1
			n := j - i
			if n >= 4 {
				cuts := max(1, (n + voice.PIECE_FRAMES / 2) / voice.PIECE_FRAMES)
				for c in 0 ..< cuts do append(&pieces, voice.Piece{from = i + c * n / cuts, to = i + (c + 1) * n / cuts})
			}
			i = j
		}
		f.pieces = pieces[:]
		f.done = make([]bool, len(f.pieces))
		for &p in f.pieces do piece_measure(&p, frames, s.vocal, f.keys)
		intrinsics.atomic_store(&f.mouth, true)
		song_fit_save(f, scale)
	}
	// Stage 2: the folds, a piece at a time on half the cores, saved now and then.
	Job :: struct {
		f:    ^Song_Fit,
		next: int,
	}
	job := Job{f = f}
	work :: proc(j: ^Job) {
		for intrinsics.atomic_load(&j.f.running) {
			i := sync.atomic_add(&j.next, 1)
			if i >= len(j.f.pieces) do return
			if j.f.done[i] do continue
			p := &j.f.pieces[i]
			voice.fit_piece(j.f.body, p)
			for k in p.from ..< min(p.to, len(j.f.keys)) {
				g := &j.f.keys[k].g
				g.ta, g.adduction, g.twang = p.g.ta, p.g.adduction, p.g.twang
				g.false_folds, g.false_tension, g.growl, g.growl_tension = p.g.false_folds, p.g.false_tension, p.g.growl, p.g.growl_tension
				g.jitter = p.g.jitter
				if p.vowel >= 0 {
					lung := g.lung_pressure
					g^ = voice.with_vowel(g^, p.vowel)
					g.ta, g.adduction, g.twang = p.g.ta, p.g.adduction, p.g.twang
					g.false_folds, g.false_tension, g.growl, g.growl_tension = p.g.false_folds, p.g.false_tension, p.g.growl, p.g.growl_tension
					g.jitter = p.g.jitter
					g.lung_pressure = lung
				}
				if g.growl > 0.5 && g.lung_pressure > 0 do g.lung_pressure = max(g.lung_pressure, 2.5)
			}
			j.f.done[i] = true
			// Saved every 40 pieces, so closing the app loses little.
			if intrinsics.atomic_add(&j.f.pieces_done, 1) % 40 == 39 do song_fit_save(j.f, j.f.scale)
			free_all(context.temp_allocator)
		}
	}
	ts := make([dynamic]^thread.Thread, context.temp_allocator)
	for _ in 0 ..< 10 do append(&ts, thread.create_and_start_with_poly_data(&job, work))
	saved := intrinsics.atomic_load(&f.pieces_done)
	for t in ts {
		thread.join(t)
		thread.destroy(t)
	}
	if intrinsics.atomic_load(&f.pieces_done) != saved do song_fit_save(f, scale)
}

// piece_measure: pitch, harmonics and ring from the song's analysis, and how full the gaps between harmonics
// are from one spectrum of the vocal at the piece's middle; the mouth from stage 1.
piece_measure :: proc(p: ^voice.Piece, frames: []dsp.Frame, vocal: []song.Stereo, keys: []voice.Key) {
	med :: proc(v: []f64) -> f64 {slice.sort(v); return v[len(v) / 2]}
	n := p.to - p.from
	f0s := make([]f64, n, context.temp_allocator)
	ring := make([]f64, n, context.temp_allocator)
	hs: [voice.FOLD_HARMONICS][]f64
	for k in 0 ..< voice.FOLD_HARMONICS do hs[k] = make([]f64, n, context.temp_allocator)
	for i in 0 ..< n {
		fr := frames[p.from + i]
		f0s[i], ring[i] = f64(fr.f0), f64(fr.ring)
		for k in 0 ..< voice.FOLD_HARMONICS do hs[k][i] = f64(fr.harm[k])
	}
	p.f0, p.ring = med(f0s), med(ring)
	for k in 0 ..< voice.FOLD_HARMONICS do p.harm[k] = med(hs[k])
	mid := (p.from + p.to) / 2
	p.mouth = keys[mid].g
	// The spectrum ending where frame `mid` is described (song.LAG before the window's end).
	end := mid * dsp.HOP + song.LAG
	a := new(dsp.Analyser, context.temp_allocator)
	dsp.init(a)
	x := make([]f32, dsp.FFT_N, context.temp_allocator)
	for i in 0 ..< dsp.FFT_N {
		k := end - dsp.FFT_N + i
		if k >= 0 && k < len(vocal) do x[i] = (f32(vocal[k][0]) + f32(vocal[k][1])) / 65536
	}
	dsp.spectrum(a, x)
	p.rough = voice.valley_depth(a.db[:], p.f0)
	free_all(context.temp_allocator)
}

// song_fit_at: the fitted dials at song time t (s), between frames; ok false until stage 1 is done.
song_fit_at :: proc(t: f64) -> (g: voice.Gesture, ok: bool) {
	if !intrinsics.atomic_load(&sfit.mouth) || len(sfit.keys) == 0 do return
	x := t / 0.01
	i := clamp(int(x), 0, len(sfit.keys) - 1)
	j := min(i + 1, len(sfit.keys) - 1)
	g = sfit.keys[i].g
	b := sfit.keys[j].g
	voice.lerp_gesture(&g, &b, clamp(x - f64(i), 0, 1))
	return g, true
}

// song_fit_status: a line for the follow bar.
song_fit_status :: proc() -> string {
	if sfit.worker == nil && !intrinsics.atomic_load(&sfit.mouth) do return ""
	if !intrinsics.atomic_load(&sfit.mouth) do return fmt.tprintf("fitting the song's mouth: %.0f%%", 100 * intrinsics.atomic_load(&sfit.progress))
	n := len(sfit.pieces)
	d := intrinsics.atomic_load(&sfit.pieces_done)
	if d >= n do return "song fitted: mouth, folds, distortion"
	return fmt.tprintf("song fitted: mouth ✓ · folds %d/%d (%.0f%%)", d, n, 100 * f64(d) / f64(max(n, 1)))
}

_ :: math
