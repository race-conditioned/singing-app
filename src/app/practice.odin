package app

// Practice: drill a sound up a ladder of notes until it's in my own voice.
//
// A target is a saved set of dials (a note matched from a song, or anything made on the Voice screen). The ladder
// steps it from a comfortable note up to where it was sung. On each rung the model sings the target there ("Hear
// it"), I sing it back, and the attempt is scored against the target sung by the model on my own voice type at the
// pitch I actually sang: so the score is about technique (vowel, closure, brightness, grit), with pitch scored on
// its own. "What am I doing?" then matches my attempt's sound to dials, starting from the target's, and says which
// ones differ.

import "../audio"
import "../dsp"
import "../voice"
import "base:intrinsics"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:thread"
import mu "vendor:microui"

Target :: struct {
	name:   string,
	g:      voice.Gesture,
	pitch:  f64, // where it was sung
	source: string, // e.g. "Given Up at 58.93 s"
	rungs:  [dynamic]Rung_Dials, // the dials for other notes: adapted to keep the sound, or tweaked by hand
	adapted_by: int, // ADAPT_VERSION its adapted rungs were made with
}

// ADAPT_VERSION: bumped when adapting changes, so old adapted rungs are worked out again (hand-tweaked ones stay).
// 2: the folds, closure and grit stay put (1 let them go, and low notes came out blown open and raspy).
ADAPT_VERSION :: 2

Rung_Dials :: struct {
	midi:  int,
	body:  string, // the voice type they were worked out for
	g:     voice.Gesture,
	hand:  bool, // saved from the dials by hand (never replaced by adapting)
}

// rung_dials: the target's dials for this note on this voice type: as tweaked or adapted, else its own.
rung_dials :: proc(t: ^Target, midi: int, body: string) -> (g: voice.Gesture, kind: int) { 	// kind: 0 own, 1 adapted, 2 by hand
	for r in t.rungs do if r.midi == midi && r.body == body do return r.g, r.hand ? 2 : 1
	return t.g, 0
}

// has_rasp: whether a target has rasp, growl or grit to leave out at first.
has_rasp :: proc(g: voice.Gesture) -> bool {return g.false_folds > 0.5 || g.growl > 0.5 || g.jitter > 0.2}

// cleaned: the target without its rasp, growl and grit: the clean sound underneath, to get first.
cleaned :: proc(g: voice.Gesture) -> voice.Gesture {
	o := g
	o.false_folds, o.growl, o.jitter = 0, 0, 0
	return o
}

// practice_target: what to sing on this note: the target's dials for it (adapted or tweaked, if keeping the
// sound), cleaned of rasp if that's on, with breath to sing it.
practice_target :: proc(l: ^Lab, midi: int) -> voice.Gesture {
	p := &l.prac
	t := &p.targets[p.sel]
	g := t.g
	if p.adapt do g, _ = rung_dials(t, midi, voice.PRESETS[l.body_n].name)
	if p.clean do g = cleaned(g)
	if g.lung_pressure <= 0 do g.lung_pressure = 1.5
	return g
}

// ---- Adapting the target to each note of the ladder, in the background ----

Adapt_Job :: struct {
	target:  int,
	body:    voice.Body,
	base:    voice.Gesture,
	from_f0: f64,
	notes:   [dynamic]int,
	out:     [dynamic]voice.Gesture,
	next, finished: int, // atomic
	threads: [dynamic]^thread.Thread,
}

adapt_start :: proc(l: ^Lab) {
	p := &l.prac
	if p.adapting || !p.adapt || len(p.targets) == 0 do return
	t := &p.targets[p.sel]
	body := voice.PRESETS[l.body_n]
	j := &p.adapt_job
	clear(&j.notes)
	for m in p.low ..= p.high {
		if _, kind := rung_dials(t, m, body.name); kind == 0 do append(&j.notes, m)
	}
	if len(j.notes) == 0 do return
	j.target, j.body, j.base, j.from_f0 = p.sel, body, t.g, t.pitch
	if j.base.lung_pressure <= 0 do j.base.lung_pressure = 1.5
	resize(&j.out, len(j.notes))
	j.next, j.finished = 0, 0
	clear(&j.threads)
	p.adapting = true
	for _ in 0 ..< min(len(j.notes), 10) {
		append(&j.threads, thread.create_and_start_with_poly_data(j, proc(j: ^Adapt_Job) {
			for {
				i := intrinsics.atomic_add(&j.next, 1)
				if i >= len(j.notes) do return
				j.out[i], _ = voice.adapt_to_pitch(j.body, j.base, j.from_f0, midi_hz(f64(j.notes[i])))
				free_all(context.temp_allocator)
				intrinsics.atomic_add(&j.finished, 1)
			}
		}))
	}
}

adapt_poll :: proc(p: ^Practice) {
	if !p.adapting do return
	j := &p.adapt_job
	if intrinsics.atomic_load(&j.finished) < len(j.notes) do return
	for t in j.threads {thread.join(t); thread.destroy(t)}
	clear(&j.threads)
	p.adapting = false
	if j.target >= len(p.targets) do return
	t := &p.targets[j.target]
	for m, i in j.notes do append(&t.rungs, Rung_Dials{midi = m, body = strings.clone(j.body.name), g = j.out[i]})
	targets_save(p)
}

Attempt :: struct {
	ok:       bool,
	f0:       f64,
	cents:    f64, // from the rung's note
	score:    f64, // 0 .. 100
	parts:    [5]f64, // pitch, vowel, closure, brightness, grit: 0 .. 100
	diff:     [5]f64, // the raw differences behind them (cents, F1/F2 %, dB, dB, dB)
	hint_buf: [4][200]u8, // hints in fixed buffers: live coaching judges every frame
	hint_len: [4]int,
	n_hints:  int,
	f1_part, f2_part: f64, // the jaw (F1) and tongue (F2) on their own
	d1, d2:   f64, // F1, F2 % off (formant readings) or dB off (regions, high notes)
	me, want: voice.Note_Features,
	me_f, want_f: [3]f64, // formants
}

// Focus: practise one aspect at a time. The score, meters, positions and hints cover only it.
Focus :: enum {All, Vowel, Tongue, Jaw_Lips, Folds, Twang, Grit, Pitch}
FOCUS_NAMES := [Focus]string{.All = "All", .Vowel = "Vowel", .Tongue = "Tongue", .Jaw_Lips = "Jaw & lips", .Folds = "Folds", .Twang = "Twang", .Grit = "Grit", .Pitch = "Pitch"}
Aspect :: enum {Pitch, Jaw, Tongue, Folds, Twang, Grit}

focus_has :: proc(f: Focus, a: Aspect) -> bool {
	switch f {
	case .All: return true
	case .Vowel: return a == .Jaw || a == .Tongue
	case .Tongue: return a == .Tongue
	case .Jaw_Lips: return a == .Jaw
	case .Folds: return a == .Folds
	case .Twang: return a == .Twang
	case .Grit: return a == .Grit
	case .Pitch: return a == .Pitch
	}
	return false
}

hint_text :: proc(a: ^Attempt, i: int) -> string {return string(a.hint_buf[i][:a.hint_len[i]])}

Practice :: struct {
	focus:     Focus,
	clean:     bool, // practise the target without its rasp, growl and grit first
	clean_set: bool,
	targets:   [dynamic]Target,
	sel:       int,
	name:      [64]u8,
	name_len:  int,
	low, high: int, // the ladder, MIDI notes
	rung:      int, // MIDI note now
	best:      map[int]f64, // best score per rung, this session
	recording: bool,
	rec:       [dynamic]f32,
	rec_left:  f64, // seconds of recording left
	hearing:   f64, // seconds of the model singing left
	busy:      bool, // atomic: scoring
	done:      bool, // atomic
	result:    Attempt,
	job:       Score_Job,
	worker:    ^thread.Thread,
	// What am I doing?
	deep_busy, deep_done: bool, // atomic
	deep_progress: f64,
	deep:      [6]string,
	n_deep:    int,
	deep_job:  Deep_Job,
	deep_worker: ^thread.Thread,
	loaded:    bool,
	adapt:     bool, // keep the sound on every note (else the same dials everywhere)
	adapt_set: bool,
	adapting:  bool,
	adapt_job: Adapt_Job,
	no_save:   bool,
	// Live coaching
	live:      bool,
	ref:       [128]Ref_Note, // the target sung on each note (by MIDI), measured as my voice will be
	ref_key:   int,
	ref_busy:  bool, // atomic
	ref_done:  int, // atomic: notes done
	ref_job:   Ref_Job,
	ref_thread: ^thread.Thread,
	sm:        Attempt, // smoothed live measurements, judged
	sm_have:   bool,
	hold:      f64, // seconds held above the pass mark
	trail:     [60][2]f64, // my F1, F2, newest last
	trail_n:   int,
}

Ref_Note :: struct {
	ok:    bool,
	feat:  voice.Note_Features,
	forms: [3]f64,
}

Ref_Job :: struct {
	body:  voice.Body,
	low, high: int,
	g:     [128]voice.Gesture,
	out:   ^[128]Ref_Note,
	done:  ^int,
}

PASS :: 80.0 // score that moves the ladder up a rung

targets_path :: proc() -> string {
	return os.exists("/data/singing_tool") ? "/data/singing_tool/targets.json" : "targets.json"
}

targets_load :: proc(p: ^Practice) {
	p.loaded = true
	data, err := os.read_entire_file(targets_path(), context.allocator)
	if err != nil do return
	defer delete(data)
	_ = json.unmarshal(data, &p.targets)
	changed := false
	for &t in p.targets do if t.adapted_by < ADAPT_VERSION {
		for i := len(t.rungs) - 1; i >= 0; i -= 1 do if !t.rungs[i].hand do ordered_remove(&t.rungs, i)
		t.adapted_by = ADAPT_VERSION
		changed = true
	}
	if changed do targets_save(p)
}

targets_save :: proc(p: ^Practice) {
	if p.no_save do return // checks run without a display must never touch the real targets
	data, err := json.marshal(p.targets[:], {pretty = true}, context.temp_allocator)
	if err == nil do _ = os.write_entire_file(targets_path(), data)
}

midi_name :: proc(m: int) -> string {
	@(static, rodata) names := [12]string{"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
	return fmt.tprintf("%s%d", names[((m % 12) + 12) % 12], m / 12 - 1)
}

hz_midi :: proc(f: f64) -> f64 {return 69 + 12 * math.log2(f / 440)}

// practice_hear: the mic, while an attempt is being recorded (called from `hear`).
practice_hear :: proc(hop: []f32) {
	if lab == nil do return
	p := &lab.prac
	if p.recording do append(&p.rec, ..hop)
}

// ---- Scoring an attempt ----

Score_Job :: struct {
	focus:  Focus,
	x:      []f32,
	body:   voice.Body,
	target: voice.Gesture,
	rung:   f64, // Hz
	out:    Attempt,
}

// The steadiest half second of the attempt: voiced throughout, with the least pitch wobble.
steady :: proc(heard: []voice.Heard_Full) -> (from, to: int, ok: bool) {
	W :: 40
	best := max(f64)
	for i := 0; i + W <= len(heard); i += 2 {
		sum, sum2: f64
		n := 0
		for h in heard[i:][:W] {
			if !h.voiced || h.scream || h.f0 <= 0 do continue
			m := hz_midi(h.f0)
			sum += m
			sum2 += m * m
			n += 1
		}
		if n < W * 4 / 5 do continue // a few rough or unpitched frames are fine
		v := sum2 / f64(n) - (sum / f64(n)) * (sum / f64(n))
		if v < best {best, from, to, ok = v, i, i + W, true}
	}
	return
}

score_attempt :: proc(j: ^Score_Job) {
	a := &j.out
	a^ = {}
	heard := voice.hear_full(j.x, context.temp_allocator)
	from, to, ok := steady(heard)
	if !ok do return
	f0s := make([]f64, to - from, context.temp_allocator)
	fs: [3][]f64
	for k in 0 ..< 3 do fs[k] = make([]f64, to - from, context.temp_allocator)
	n := 0
	for h in heard[from:to] do if h.voiced && !h.scream && h.f0 > 0 {
		f0s[n] = h.f0
		for k in 0 ..< 3 do fs[k][n] = h.forms[k]
		n += 1
	}
	med :: proc(v: []f64) -> f64 {slice.sort(v); return v[len(v) / 2]}
	a.f0 = med(f0s[:n])
	for k in 0 ..< 3 do a.me_f[k] = med(fs[k][:n])
	// hear_full's frames describe the sound CENTRE samples before each window's end, starting at 0.
	seg := j.x[clamp(from * dsp.HOP, 0, len(j.x)):clamp(to * dsp.HOP + dsp.FFT_N / 2, 0, len(j.x))]
	me, mok := voice.note_features(seg, a.f0)
	g := j.target
	if g.lung_pressure <= 0 do g.lung_pressure = 1.5
	want, wok := voice.render_features(j.body, g, a.f0)
	if !mok || !wok do return
	a.me, a.want = me, want
	// The target's formants as the same analyser hears them, so a reading bias cancels out.
	{
		v := new(voice.Voice, context.temp_allocator)
		voice.init(v, j.body, g)
		v.pitch = a.f0
		y := make([]f32, int(0.6 * voice.RATE), context.temp_allocator)
		voice.render(v, y)
		th := voice.hear_full(y[int(0.15 * voice.RATE):], context.temp_allocator)
		ts: [3][dynamic]f64
		for k in 0 ..< 3 do ts[k] = make([dynamic]f64, context.temp_allocator)
		for h in th do if h.voiced && !h.scream do for k in 0 ..< 3 do append(&ts[k], h.forms[k])
		if len(ts[0]) > 3 {
			for k in 0 ..< 3 do a.want_f[k] = med(ts[k][:])
		} else {
			b := j.body
			a.want_f = voice.formants(&b, &g)
		}
	}
	a.ok = true
	judge_attempt(a, j.rung, j.focus)
}

// judge_attempt: the score, its parts and the hints, from what was measured (me, me_f, f0) and the target there (want,
// want_f). Used for a recorded attempt and, every frame, for live coaching.
judge_attempt :: proc(a: ^Attempt, rung: f64, focus := Focus.All) {
	me, want := a.me, a.want
	a.parts, a.diff = {}, {}
	a.n_hints = 0
	// Pitch: cents from the rung.
	a.cents = 1200 * math.log2(a.f0 / rung)
	a.diff[0] = a.cents
	a.parts[0] = clamp(100 - abs(a.cents), 0, 100)
	// Vowel (the mouth's resonances): H2-H10 against the target's at the same pitch, so they sit at the same
	// frequencies; formant readings at these pitches can land on different harmonics for the same vowel. Also
	// summed by region: up to 1 kHz (F1: the jaw), 1-2 kHz (F2: the tongue, lips).
	region :: proc(me, want: voice.Note_Features, f0, lo, hi: f64) -> (d: f64, n: int) {
		for k in 1 ..< voice.MATCH_HARMONICS {
			f := f64(k + 1) * f0
			if f < lo || f >= hi do continue
			d += max(me.harm[k], -45) - max(want.harm[k], -45)
			n += 1
		}
		if n > 0 do d /= f64(n)
		return
	}
	rms: f64
	for k in 1 ..< voice.MATCH_HARMONICS do rms += voice.sq(max(me.harm[k], -45) - max(want.harm[k], -45))
	rms = math.sqrt(rms / (voice.MATCH_HARMONICS - 1))
	a.diff[1] = rms
	a.parts[1] = clamp(100 - 5 * rms, 0, 100)
	r1, n1 := region(me, want, a.f0, 0, 1000)
	r2, n2 := region(me, want, a.f0, 1000, 2000)
	// Closure: the fundamental against the 2nd harmonic. More H1 is breathier or lighter.
	h12 := (me.harm[0] - me.harm[1]) - (want.harm[0] - want.harm[1])
	a.diff[2] = h12
	a.parts[2] = clamp(100 - 6 * abs(h12), 0, 100)
	// Brightness: 2-4.5 kHz against the whole.
	br := ((me.bands[1] + me.bands[2]) - (want.bands[1] + want.bands[2])) / 2
	a.diff[3] = br
	a.parts[3] = clamp(100 - 6 * abs(br), 0, 100)
	// Grit: how full the gaps between harmonics are (deeper gaps: cleaner).
	gr := me.depth - want.depth
	a.diff[4] = gr
	a.parts[4] = clamp(100 - 5 * abs(gr), 0, 100)
	// The jaw (F1) and the tongue (F2) on their own. Below ~400 Hz the formant readings are good, so they say it
	// (with the numbers); above, harmonics are too sparse to read formants, and the region that's too weak or
	// strong says it.
	formants := a.f0 < 400 && a.me_f[0] > 0 && a.want_f[0] > 0
	if formants {
		a.d1 = 100 * (a.me_f[0] / a.want_f[0] - 1)
		a.d2 = 100 * (a.me_f[1] / a.want_f[1] - 1)
		a.f1_part = clamp(100 - 4 * abs(a.d1), 0, 100)
		a.f2_part = clamp(100 - 4 * abs(a.d2), 0, 100)
	} else {
		a.d1, a.d2 = n1 > 0 ? r1 : 0, n2 > 0 ? r2 : 0
		a.f1_part = clamp(100 - 6 * abs(a.d1), 0, 100)
		a.f2_part = clamp(100 - 6 * abs(a.d2), 0, 100)
	}
	switch focus {
	case .All: a.score = 0.15 * a.parts[0] + 0.3 * a.parts[1] + 0.2 * a.parts[2] + 0.2 * a.parts[3] + 0.15 * a.parts[4]
	case .Vowel: a.score = 0.5 * a.parts[1] + 0.25 * a.f1_part + 0.25 * a.f2_part
	case .Tongue: a.score = a.f2_part
	case .Jaw_Lips: a.score = a.f1_part
	case .Folds: a.score = a.parts[2]
	case .Twang: a.score = a.parts[3]
	case .Grit: a.score = a.parts[4]
	case .Pitch: a.score = a.parts[0]
	}
	// Hints in the focus, biggest first.
	Hint :: struct {weight: f64, text: string}
	hs := make([dynamic]Hint, context.temp_allocator)
	add :: proc(hs: ^[dynamic]Hint, f: Focus, as: Aspect, w: f64, t: string) {if focus_has(f, as) do append(hs, Hint{w, t})}
	if abs(a.cents) > 30 do add(&hs, focus, .Pitch, abs(a.cents) / 10, a.cents > 0 ? fmt.tprintf("%.0f cents sharp", a.cents) : fmt.tprintf("%.0f cents flat", -a.cents))
	if formants {
		if abs(a.d1) > 8 do add(&hs, focus, .Jaw, abs(a.d1) / 2, a.d1 < 0 ? fmt.tprintf("Open more: drop the jaw (F1 %.0f → %.0f)", a.me_f[0], a.want_f[0]) : fmt.tprintf("Close a little: less jaw (F1 %.0f → %.0f)", a.me_f[0], a.want_f[0]))
		if abs(a.d2) > 8 do add(&hs, focus, .Tongue, abs(a.d2) / 2, a.d2 < 0 ? fmt.tprintf("Tongue further forward, or smile (F2 %.0f → %.0f)", a.me_f[1], a.want_f[1]) : fmt.tprintf("Tongue further back, or round the lips (F2 %.0f → %.0f)", a.me_f[1], a.want_f[1]))
	} else {
		if abs(a.d1) > 4 do add(&hs, focus, .Jaw, abs(a.d1), a.d1 < 0 ? "Open more: drop the jaw (too little below 1 kHz)" : "Close a little: less jaw (too much below 1 kHz)")
		if abs(a.d2) > 4 do add(&hs, focus, .Tongue, abs(a.d2), a.d2 < 0 ? "Tongue further forward, or smile (too little at 1-2 kHz)" : "Tongue further back, or round a little (too much at 1-2 kHz)")
	}
	if abs(h12) > 4 do add(&hs, focus, .Folds, abs(h12), h12 > 0 ? "Press the folds together more: less air, firmer onset" : "Ease the folds: less pressed, a little more air")
	if abs(br) > 3 do add(&hs, focus, .Twang, abs(br), br < 0 ? "Brighter: more twang (narrow just above the folds)" : "Darker: less twang, more space in the throat")
	if abs(gr) > 5 do add(&hs, focus, .Grit, abs(gr) / 2, gr > 0 ? "Add grit: more air pressure and a rougher edge" : "Too rough: cleaner tone, less squeeze")
	slice.sort_by(hs[:], proc(x, y: Hint) -> bool {return x.weight > y.weight})
	for h in hs[:min(len(hs), len(a.hint_buf))] {
		a.hint_len[a.n_hints] = copy(a.hint_buf[a.n_hints][:], h.text)
		a.n_hints += 1
	}
}

practice_score :: proc(l: ^Lab) {
	p := &l.prac
	if intrinsics.atomic_load(&p.busy) || len(p.rec) < dsp.FFT_N do return
	if p.worker != nil {thread.destroy(p.worker); p.worker = nil}
	delete(p.job.x)
	p.job = {focus = p.focus, x = slice.clone(p.rec[:]), body = voice.PRESETS[l.body_n], target = practice_target(l, p.rung), rung = midi_hz(f64(p.rung))}
	intrinsics.atomic_store(&p.done, false)
	intrinsics.atomic_store(&p.busy, true)
	p.worker = thread.create_and_start_with_poly_data(p, proc(p: ^Practice) {
		score_attempt(&p.job)
		intrinsics.atomic_store(&p.done, true)
		intrinsics.atomic_store(&p.busy, false)
	})
}

// ---- What am I doing? ----

Deep_Job :: struct {
	body:   voice.Body,
	f0:     f64,
	me:     voice.Note_Features,
	target: voice.Gesture,
	got:    voice.Gesture,
	cost:   f64,
}

DIAL_WORDS := [?]struct {
	off:        uintptr,
	name:       string,
	less, more: string,
} {
	{offset_of(voice.Gesture, tongue_pos), "Tongue", "further back", "further forward"},
	{offset_of(voice.Gesture, tongue_height), "Tongue height", "lower", "higher"},
	{offset_of(voice.Gesture, tongue_root), "Tongue root", "pulled back", "further forward"},
	{offset_of(voice.Gesture, jaw), "Jaw", "more closed", "more open"},
	{offset_of(voice.Gesture, lip_open), "Lips", "more closed", "more open"},
	{offset_of(voice.Gesture, lip_round), "Lips", "less rounded", "more rounded"},
	{offset_of(voice.Gesture, lip_spread), "Smile", "less", "more"},
	{offset_of(voice.Gesture, larynx), "Larynx", "lower", "higher"},
	{offset_of(voice.Gesture, twang), "Twang", "less", "more"},
	{offset_of(voice.Gesture, pharynx_squeeze), "Throat walls", "more open", "more squeezed"},
	{offset_of(voice.Gesture, ta), "Fold weight", "lighter (more head)", "heavier (more chest)"},
	{offset_of(voice.Gesture, adduction), "Closure", "lighter, airier", "firmer, more pressed"},
	{offset_of(voice.Gesture, jitter), "Grit", "less", "more"},
	{offset_of(voice.Gesture, lung_pressure), "Breath pressure", "less", "more"},
}

practice_deep :: proc(l: ^Lab) {
	p := &l.prac
	if intrinsics.atomic_load(&p.deep_busy) || !p.result.ok do return
	if p.deep_worker != nil {thread.destroy(p.deep_worker); p.deep_worker = nil}
	t := p.job.target
	if t.lung_pressure <= 0 do t.lung_pressure = 1.5
	p.deep_job = {body = voice.PRESETS[l.body_n], f0 = p.result.f0, me = p.result.me, target = t}
	intrinsics.atomic_store(&p.deep_progress, 0)
	intrinsics.atomic_store(&p.deep_done, false)
	intrinsics.atomic_store(&p.deep_busy, true)
	p.deep_worker = thread.create_and_start_with_poly_data(p, proc(p: ^Practice) {
		j := &p.deep_job
		// From the target, and from a relaxed middle: the nearest explanation of my sound to the target's wins
		// when they sound alike, so the differences shown are mine, not the fit's.
		starts := []voice.Gesture{j.target, voice.with_folds(j.target, .Mix)}
		j.got, j.cost = voice.match_note(j.body, j.f0, j.me, starts, 350, &p.deep_progress)
		intrinsics.atomic_store(&p.deep_done, true)
		intrinsics.atomic_store(&p.deep_busy, false)
	})
}

deep_poll :: proc(p: ^Practice) {
	if !intrinsics.atomic_load(&p.deep_done) do return
	intrinsics.atomic_store(&p.deep_done, false)
	j := &p.deep_job
	Diff :: struct {i: int, d: f64}
	ds := make([dynamic]Diff, context.temp_allocator)
	for w, i in DIAL_WORDS {
		var := voice.MATCH_DIALS[0]
		for md in voice.MATCH_DIALS do if md.offset == w.off do var = md
		a := (^f64)(uintptr(&j.got) + w.off)^
		b := (^f64)(uintptr(&j.target) + w.off)^
		append(&ds, Diff{i, (a - b) / (var.hi - var.lo)})
	}
	slice.sort_by(ds[:], proc(x, y: Diff) -> bool {return abs(x.d) > abs(y.d)})
	p.n_deep = 0
	for d in ds {
		if abs(d.d) < 0.1 || p.n_deep >= len(p.deep) do break
		w := DIAL_WORDS[d.i]
		delete(p.deep[p.n_deep])
		p.deep[p.n_deep] = fmt.aprintf("%s: yours %s (%+.0f%% of its range)", w.name, d.d > 0 ? w.more : w.less, 100 * d.d)
		p.n_deep += 1
	}
	if p.n_deep == 0 {
		delete(p.deep[0])
		p.deep[0] = strings.clone("Your sound fits the target's dials closely.")
		p.n_deep = 1
	}
}

// ---- The page ----

practice_draw :: proc(l: ^Lab, r: Rect, dt: f32) {
	p := &l.prac
	if !p.loaded do targets_load(p)
	if p.low == 0 {p.low, p.high, p.rung = 64, 71, 64} // E4 .. B4
	if intrinsics.atomic_load(&p.done) {
		intrinsics.atomic_store(&p.done, false)
		p.result = p.job.out
		if p.result.ok {
			p.best[p.rung] = max(p.best[p.rung], p.result.score)
		}
	}
	deep_poll(p)
	adapt_poll(p)
	if !p.adapt_set {p.adapt, p.adapt_set = true, true}
	w := r.w
	y := r.y
	// Save the current dials as a target.
	text("Targets: saved settings to practise", r.x, y + 8, 12, DIM)
	y += 18
	at(r.x, y, w * 0.6, 26)
	mu.push_id(&ui, "target name")
	mu.textbox(&ui, p.name[:], &p.name_len)
	mu.pop_id(&ui)
	at(r.x + w * 0.6 + 6, y, w * 0.4 - 6, 26)
	if button("Save these dials") {
		name := strings.trim_space(string(p.name[:p.name_len]))
		if name == "" do name = fmt.tprintf("Target %d", len(p.targets) + 1)
		g := l.g
		g.lung_pressure = l.breath
		append(&p.targets, Target{name = strings.clone(name), g = g, pitch = l.pitch, source = strings.clone(l.phrase_word), adapted_by = ADAPT_VERSION})
		p.sel = len(p.targets) - 1
		p.name_len = 0
		targets_save(p)
		hm := int(math.round(hz_midi(l.pitch)))
		if hm > 40 && hm < 90 {p.high = hm; p.low = hm - 7; p.rung = p.low}
	}
	y += 32
	if len(p.targets) == 0 {
		wrap_text("Set the dials to a sound (Follow song → Match the sound is the quickest way), name it, and save it here. Then practise it up a ladder of notes.", r.x, y + 4, w, 12, DIM)
		return
	}
	p.sel = clamp(p.sel, 0, len(p.targets) - 1)
	cols :: 3
	bw := (w - 8) / cols
	for t, i in p.targets {
		at(r.x + f32(i % cols) * (bw + 4), y + f32(i / cols) * 28, bw, 24)
		mu.push_id(&ui, uintptr(i + 1000))
		if button(t.name, i == p.sel) && p.sel != i {p.sel = i; p.clean_set = false}
		mu.pop_id(&ui)
	}
	y += f32((len(p.targets) + cols - 1) / cols) * 28 + 6
	t := &p.targets[p.sel]
	text(fmt.tprintf("%s: sung at %s%s", t.name, midi_name(int(math.round(hz_midi(t.pitch)))), t.source != "" ? fmt.tprintf(", from %s", t.source) : ""), r.x, y + 6, 11, DIM)
	at(r.x + w - 140, y - 2, 66, 20)
	if button("Load") {
		rg, _ := rung_dials(t, p.rung, voice.PRESETS[l.body_n].name)
		if !p.adapt do rg = t.g
		l.g = rg; l.breath = max(rg.lung_pressure, 0.5); l.pitch = midi_hz(f64(p.rung)); l.free_pitch = false
	}
	at(r.x + w - 70, y - 2, 70, 20)
	if button("Delete") {ordered_remove(&p.targets, p.sel); targets_save(p); return}
	y += 22

	// The ladder.
	text("Ladder", r.x, y + 8, 12, DIM)
	lx := r.x + 60
	step_btn :: proc(x: f32, y: f32, label: string, id: int) -> bool {
		at(x, y, 22, 20)
		mu.push_id(&ui, uintptr(id))
		defer mu.pop_id(&ui)
		return button(label)
	}
	if step_btn(lx, y, "-", 1) do p.low = max(p.low - 1, 36)
	text(midi_name(p.low), lx + 30, y + 10, 13, INK)
	if step_btn(lx + 62, y, "+", 2) do p.low = min(p.low + 1, p.high)
	text("to", lx + 92, y + 10, 12, DIM)
	if step_btn(lx + 114, y, "-", 3) do p.high = max(p.high - 1, p.low)
	text(midi_name(p.high), lx + 144, y + 10, 13, INK)
	if step_btn(lx + 176, y, "+", 4) do p.high = min(p.high + 1, 88)
	p.rung = clamp(p.rung, p.low, p.high)
	y += 26
	at(r.x, y, w, 20)
	if button(p.adapt ? "On: keep the sound on each note (dials adapted per note)" : "Off: the same dials on every note", p.adapt) do p.adapt = !p.adapt
	if p.adapt && !p.adapting do adapt_start(l)
	y += 24
	// Clean first: a target with rasp is practised without it until the clean sound is there.
	if !p.clean_set {p.clean, p.clean_set = has_rasp(t.g), true}
	if has_rasp(t.g) {
		at(r.x, y, w, 20)
		if button(p.clean ? "Clean first: on (rasp, growl and grit left out for now)" : "Clean first: off (with the rasp)", p.clean) do p.clean = !p.clean
		y += 24
	}
	// Focus: one aspect at a time.
	text("Focus", r.x, y + 9, 12, DIM)
	{
		per_row := w < 600 ? 4 : len(Focus)
		fw := (w - 44 - f32(per_row - 1) * 3) / f32(per_row)
		for f, i in Focus {
			at(r.x + 44 + f32(int(i) % per_row) * (fw + 3), y + f32(int(i) / per_row) * 23, fw, 20)
			if button(FOCUS_NAMES[f], p.focus == f) do p.focus = f
		}
		y += f32((len(Focus) + per_row - 1) / per_row) * 23 + 5
	}
	if p.adapting do text(fmt.tprintf("Working out each note's dials to keep the sound: %d/%d…", intrinsics.atomic_load(&p.adapt_job.finished), len(p.adapt_job.notes)), r.x, y - 2, 11, CYAN)
	n := p.high - p.low + 1
	cw := min((w - 4) / f32(n), 56)
	for i in 0 ..< n {
		m := p.low + i
		c := Rect{r.x + f32(i) * cw, y, cw - 3, 30}
		best, had := p.best[m]
		col := had ? (best >= PASS ? GREEN : (best >= 50 ? AMBER : RED)) : Color{1, 1, 1, .08}
		fill(c, col * {1, 1, 1, m == p.rung ? 0.9 : 0.35})
		if m == p.rung do border(c, INK)
		text(midi_name(m), c.x + c.w / 2, c.y + 10, 11, INK, .Centre)
		if _, kind := rung_dials(t, m, voice.PRESETS[l.body_n].name); kind > 0 && p.adapt do disc({c.x + c.w - 6, c.y + 6}, 2.5, kind == 2 ? LIP : CYAN)
		if had do text(fmt.tprintf("%.0f", best), c.x + c.w / 2, c.y + 23, 10, INK, .Centre)
		if mouse_pressed() && inside(c, mouse_at()) do p.rung = m
	}
	y += 38

	// Hear it / Sing.
	bw2 := (w - 12) / 4
	hz := midi_hz(f64(p.rung))
	at(r.x, y, bw2, 28)
	if button(p.hearing > 0 ? "Playing…" : "Hear it", p.hearing > 0) && !p.recording {
		l.g = t.g
		l.breath = max(t.g.lung_pressure, 0.5)
		l.pitch = hz
		l.free_pitch = false
		l.sounding = true
		l.held_by = .Button
		p.hearing = 1.5
	}
	at(r.x + bw2 + 4, y, bw2, 28)
	if button(p.recording ? fmt.tprintf("Singing… %.1f", p.rec_left) : "Sing", p.recording) {
		if p.recording do p.rec_left = 0
		else {
			if !app.audio.running do toggle_mic()
			clear(&p.rec)
			p.recording = true
			p.rec_left = 3
			l.sounding = false
		}
	}
	at(r.x + 2 * (bw2 + 4), y, bw2, 28)
	if button(p.live ? "Stop coaching" : "Live coach", p.live) {
		if p.live do live_stop(l)
		else do live_start(l)
	}
	at(r.x + 3 * (bw2 + 4), y, bw2, 28)
	db := intrinsics.atomic_load(&p.deep_busy)
	if button(db ? fmt.tprintf("Working… %.0f%%", 100 * intrinsics.atomic_load(&p.deep_progress)) : (w > 520 ? "What am I doing?" : "Analyse me"), db) && !db do practice_deep(l)
	y += 34
	// Fine-tuning one note by hand: Load it, turn the dials, save them for this note.
	{
		hw := (w - 4) / 2
		bname := voice.PRESETS[l.body_n].name
		at(r.x, y, hw, 22)
		if button(fmt.tprintf("Save the dials for %s", midi_name(p.rung))) {
			for i := len(t.rungs) - 1; i >= 0; i -= 1 do if t.rungs[i].midi == p.rung && t.rungs[i].body == bname do ordered_remove(&t.rungs, i)
			g := l.g
			g.lung_pressure = l.breath
			append(&t.rungs, Rung_Dials{midi = p.rung, body = strings.clone(bname), g = g, hand = true})
			targets_save(p)
		}
		at(r.x + hw + 4, y, hw, 22)
		if button(fmt.tprintf("Re-adapt %s", midi_name(p.rung))) && !p.adapting {
			for i := len(t.rungs) - 1; i >= 0; i -= 1 do if t.rungs[i].midi == p.rung && t.rungs[i].body == bname do ordered_remove(&t.rungs, i)
			targets_save(p)
		}
		y += 28
	}
	if p.hearing > 0 {
		p.hearing -= f64(dt)
		if p.hearing <= 0 && l.held_by == .Button do l.sounding = false
	}
	if p.recording {
		p.rec_left -= f64(dt)
		if p.rec_left <= 0 {
			p.recording = false
			practice_score(l)
		}
		// Live: pitch against the rung.
		f := app.live.a.frame
		if f.voiced {
			c := 1200 * math.log2(f64(f.f0) / hz)
			text(fmt.tprintf("now %s %+.0f cents", midi_name(int(math.round(hz_midi(f64(f.f0))))), c), r.x, y + 8, 14, abs(c) < 30 ? GREEN : AMBER)
		} else do text("sing the note…", r.x, y + 8, 14, DIM)
		y += 24
	}
	if !app.audio.running do text("The mic is off: Sing or Live coach turns it on.", r.x, y + 8, 11, DIM)
	if p.live {
		live_update(l, dt)
		coach_draw(l, r, y)
		return
	}

	// The last attempt.
	if intrinsics.atomic_load(&p.busy) {
		text("Scoring…", r.x, y + 16, 14, DIM)
		return
	}
	a := &p.result
	if a.f0 == 0 && !a.ok {
		if len(p.rec) > 0 && !p.recording do text("Couldn't find a held note in that: hold it steady for half a second.", r.x, y + 16, 12, AMBER)
		return
	}
	y += 6
	sc := a.score
	text(fmt.tprintf("%.0f", sc), r.x, y + 22, 40, sc >= PASS ? GREEN : (sc >= 50 ? AMBER : RED))
	text(sc >= PASS ? "Pass: on to the next note" : "Again", r.x + 70, y + 14, 13, INK)
	text(fmt.tprintf("sung %s (%.0f Hz)", midi_name(int(math.round(hz_midi(a.f0)))), a.f0), r.x + 70, y + 32, 11, DIM)
	if sc >= PASS && p.rung < p.high {
		at(r.x + w - 120, y + 6, 120, 24)
		if button("Up a note") {p.rung += 1; a^ = {}}
	}
	y += 50
	@(static, rodata) names := [5]string{"Pitch", "Vowel", "Closure", "Brightness", "Grit"}
	units := [5]string{fmt.tprintf("%+.0f cents", a.diff[0]), w > 520 ? fmt.tprintf("harmonics %.0f dB off · F1 %.0f / %.0f, F2 %.0f / %.0f", a.diff[1], a.me_f[0], a.want_f[0], a.me_f[1], a.want_f[1]) : fmt.tprintf("%.0f dB off", a.diff[1]), fmt.tprintf("H1−H2 %+.0f dB", a.diff[2]), fmt.tprintf("%+.0f dB", a.diff[3]), fmt.tprintf("gaps %+.0f dB", a.diff[4])}
	aspects := [5]Aspect{.Pitch, .Jaw, .Folds, .Twang, .Grit} // the vowel bar stands for jaw and tongue together
	for k in 0 ..< 5 {
		if k > 0 && !focus_has(p.focus, aspects[k]) && !(k == 1 && focus_has(p.focus, .Tongue)) do continue
		text(names[k], r.x, y + 8, 12, INK)
		bar := Rect{r.x + 80, y + 4, w * 0.35, 8}
		fill(bar, GRID)
		v := f32(a.parts[k] / 100)
		fill({bar.x, bar.y, bar.w * v, bar.h}, v >= 0.7 ? GREEN : (v >= 0.5 ? AMBER : RED))
		text(units[k], bar.x + bar.w + 8, y + 8, 11, DIM)
		y += 20
	}
	y += 6
	for i in 0 ..< a.n_hints {
		text(fmt.tprintf("• %s", hint_text(a, i)), r.x, y + 8, 12, AMBER)
		y += 18
	}
	if p.n_deep > 0 && !db {
		y += 6
		text("What you're doing, against the target:", r.x, y + 8, 12, DIM)
		y += 18
		for i in 0 ..< p.n_deep {
			text(p.deep[i], r.x, y + 8, 12, INK)
			y += 18
		}
	}
	_ = audio.Stereo{}
}

// ---- Live coaching ----

// ref_key_now: what the reference table depends on.
ref_key_now :: proc(l: ^Lab) -> int {
	p := &l.prac
	n := 0
	if len(p.targets) > 0 do n = len(p.targets[p.sel].rungs)
	return p.sel * 1000003 + n * 1009 + l.body_n * 101 + p.low * 7 + p.high * 3 + (p.adapt ? 1 : 0) + (p.clean ? 500009 : 0)
}

// ref_start: the target, with each note's dials, sung and measured on every note from a little below the ladder
// to a little above it, in the background (a few seconds).
ref_start :: proc(l: ^Lab) {
	p := &l.prac
	if intrinsics.atomic_load(&p.ref_busy) || len(p.targets) == 0 do return
	if p.ref_thread != nil {thread.join(p.ref_thread); thread.destroy(p.ref_thread); p.ref_thread = nil}
	p.ref_key = ref_key_now(l)
	t := &p.targets[p.sel]
	j := &p.ref_job
	j.body = voice.PRESETS[l.body_n]
	j.low, j.high = max(p.low - 4, 24), min(p.high + 4, 100)
	for m in j.low ..= j.high {
		g := t.g
		if p.adapt {
			// The nearest note with its own dials.
			best := 999
			for r in t.rungs do if r.body == j.body.name && abs(r.midi - m) < best {best = abs(r.midi - m); g = r.g}
		}
		if p.clean do g = cleaned(g)
		if g.lung_pressure <= 0 do g.lung_pressure = 1.5
		j.g[m] = g
	}
	for &r in p.ref do r = {}
	j.out, j.done = &p.ref, &p.ref_done
	intrinsics.atomic_store(&p.ref_done, 0)
	intrinsics.atomic_store(&p.ref_busy, true)
	p.ref_thread = thread.create_and_start_with_poly_data(j, proc(j: ^Ref_Job) {
		for m in j.low ..= j.high {
			f0 := midi_hz(f64(m))
			v := new(voice.Voice, context.temp_allocator)
			voice.init(v, j.body, j.g[m])
			v.pitch = f0
			y := make([]f32, int(0.6 * voice.RATE), context.temp_allocator)
			voice.render(v, y)
			r: Ref_Note
			r.feat, r.ok = voice.note_features(y[int(0.2 * voice.RATE):], f0)
			th := voice.hear_full(y[int(0.15 * voice.RATE):], context.temp_allocator)
			fs: [3][dynamic]f64
			for k in 0 ..< 3 do fs[k] = make([dynamic]f64, context.temp_allocator)
			for h in th do if h.voiced && !h.scream do for k in 0 ..< 3 do append(&fs[k], h.forms[k])
			if len(fs[0]) > 2 do for k in 0 ..< 3 {slice.sort(fs[k][:]); r.forms[k] = fs[k][len(fs[k]) / 2]}
			else {
				b := j.body; g := j.g[m]
				r.forms = voice.formants(&b, &g)
			}
			j.out[m] = r
			free_all(context.temp_allocator)
			intrinsics.atomic_add(j.done, 1)
		}
		intrinsics.atomic_store(&lab.prac.ref_busy, false)
	})
}

// live_start / live_stop: coach from the mic, continuously.
live_start :: proc(l: ^Lab) {
	p := &l.prac
	if len(p.targets) == 0 do return
	// Fit and compare on my own voice type.
	l.body = voice.PRESETS[l.body_n]
	l.reset += 1
	p.live = true
	p.sm_have = false
	p.hold = 0
	p.trail_n = 0
	follow_start(l, .Mic)
	if ref_key_now(l) != p.ref_key || p.ref_done == 0 do ref_start(l)
}

live_stop :: proc(l: ^Lab) {
	follow_stop(l) // while live is still set, so it doesn't copy the followed shape onto the dials
	l.prac.live = false
}

// live_update: once a frame while coaching: measure, smooth over ~0.25 s, and judge against the target there.
live_update :: proc(l: ^Lab, dt: f32) {
	p := &l.prac
	if l.follow != .Mic {p.live = false; return}
	if ref_key_now(l) != p.ref_key && !intrinsics.atomic_load(&p.ref_busy) do ref_start(l)
	f := app.live.a.frame
	if !f.voiced || p.hearing > 0 || f.f0 <= 0 {
		p.hold = max(p.hold - f64(dt), 0)
		return
	}
	f0 := f64(f.f0)
	m := clamp(int(math.round(hz_midi(f0))), 0, 127)
	ref := p.ref[m]
	if !ref.ok do return
	me := voice.features_from_db(app.live.a.db[:], f0)
	forms := [3]f64{f64(f.forms[0]), f64(f.forms[1]), f64(f.forms[2])}
	a := 1 - math.exp(-f64(dt) / 0.25)
	s := &p.sm
	if !p.sm_have {
		s.me, s.me_f, s.f0 = me, forms, f0
		p.sm_have = true
	} else {
		for k in 0 ..< voice.MATCH_HARMONICS do s.me.harm[k] += (me.harm[k] - s.me.harm[k]) * a
		for k in 0 ..< 4 do s.me.bands[k] += (me.bands[k] - s.me.bands[k]) * a
		s.me.depth += (me.depth - s.me.depth) * a
		for k in 0 ..< 3 do if forms[k] > 0 do s.me_f[k] += (forms[k] - s.me_f[k]) * a
		s.f0 *= math.pow(f0 / s.f0, a)
	}
	s.want, s.want_f = ref.feat, ref.forms
	s.ok = true
	judge_attempt(s, midi_hz(f64(p.rung)), p.focus)
	if s.score >= PASS do p.hold += f64(dt)
	else do p.hold = max(p.hold - f64(dt) * 0.5, 0)
	if p.hold >= 1 {
		p.best[p.rung] = max(p.best[p.rung], s.score)
	}
	// Trail for the vowel chart.
	if forms[0] > 0 && forms[1] > 0 {
		copy(p.trail[:len(p.trail) - 1], p.trail[1:])
		p.trail[len(p.trail) - 1] = {s.me_f[0], s.me_f[1]}
		p.trail_n = min(p.trail_n + 1, len(p.trail))
	}
}

// live_target: the target's dials on the note being practised, for the drawings.
live_target :: proc(l: ^Lab) -> (g: voice.Gesture, forms: [3]f64, ok: bool) {
	p := &l.prac
	if !p.live || len(p.targets) == 0 do return
	g = practice_target(l, p.rung)
	r := p.ref[clamp(p.rung, 0, 127)]
	if r.ok do forms = r.forms
	return g, forms, true
}

// centred_bar: a meter centred on the target: left too little, right too much, green near the middle.
centred_bar :: proc(x, y, w: f32, v, span: f64) {
	fill({x, y, w, 8}, GRID)
	fill({x + w / 2 - 1, y - 2, 2, 12}, INK * {1, 1, 1, .6})
	t := f32(clamp(v / span, -1, 1))
	c := abs(t) < 0.25 ? GREEN : (abs(t) < 0.6 ? AMBER : RED)
	if t >= 0 do fill({x + w / 2, y, w / 2 * t, 8}, c)
	else do fill({x + w / 2 + w / 2 * t, y, -w / 2 * t, 8}, c)
}

// coach_draw: the coaching panel while singing.
coach_draw :: proc(l: ^Lab, r: Rect, y0: f32) {
	p := &l.prac
	y := y0
	w := r.w
	rb := intrinsics.atomic_load(&p.ref_busy)
	if rb {
		text(fmt.tprintf("Preparing the target on each note… %d", intrinsics.atomic_load(&p.ref_done)), r.x, y + 8, 12, CYAN)
		y += 20
	}
	s := &p.sm
	f := app.live.a.frame
	if !p.sm_have || !f.voiced {
		text(p.hearing > 0 ? "Listening to the target…" : fmt.tprintf("Sing %s and hold it: the airway on the left is you, the amber outline the target.", midi_name(p.rung)), r.x, y + 10, 13, DIM)
		if !p.sm_have do return
		y += 22
	}
	// Score and hold.
	sc := s.score
	text(fmt.tprintf("%.0f", sc), r.x, y + 22, 40, sc >= PASS ? GREEN : (sc >= 50 ? AMBER : RED))
	text(p.hold >= 1 ? "Got it: hold on, or go up a note" : fmt.tprintf("%s: hold above %.0f for a second (%.1f s)", FOCUS_NAMES[p.focus], PASS, p.hold), r.x + 70, y + 14, 12, INK)
	text(fmt.tprintf("singing %s, %+.0f cents from %s", midi_name(int(math.round(hz_midi(s.f0)))), s.cents, midi_name(p.rung)), r.x + 70, y + 32, 11, DIM)
	if p.hold >= 1 && p.rung < p.high {
		at(r.x + w - 110, y + 6, 110, 24)
		if button("Up a note") {p.rung += 1; p.hold = 0}
	}
	y += 50
	// Sound: centred on the target.
	bx := r.x + 92
	bw := w * 0.42
	Row :: struct {as: Aspect, name: string, v, span: f64, detail: string}
	rows := [?]Row {
		{.Pitch, "Pitch", s.cents, 100, fmt.tprintf("%+.0f cents", s.cents)},
		{.Jaw, "F1 (jaw)", 100 * (s.me_f[0] / max(s.want_f[0], 1) - 1), 25, fmt.tprintf("%.0f → %.0f Hz", s.me_f[0], s.want_f[0])},
		{.Tongue, "F2 (tongue)", 100 * (s.me_f[1] / max(s.want_f[1], 1) - 1), 25, fmt.tprintf("%.0f → %.0f Hz", s.me_f[1], s.want_f[1])},
		{.Folds, "Closure", s.diff[2], 12, fmt.tprintf("H1−H2 %+.0f dB (right: airier)", s.diff[2])},
		{.Twang, "Brightness", s.diff[3], 10, fmt.tprintf("%+.0f dB (left: needs twang)", s.diff[3])},
		{.Grit, "Grit", -s.diff[4], 12, fmt.tprintf("%+.0f dB (left: too clean)", -s.diff[4])},
	}
	for row in rows {
		// Pitch is always shown (a note sung off its rung changes everything else); the rest only in the focus.
		if row.as != .Pitch && !focus_has(p.focus, row.as) do continue
		text(row.name, r.x, y + 6, 12, INK)
		centred_bar(bx, y + 2, bw, row.v, row.span)
		text(row.detail, bx + bw + 8, y + 6, 11, DIM)
		y += 19
	}
	// Positions: my live fit against the target's dials.
	tg, _, _ := live_target(l)
	me := l.follow_g
	y += 6
	text("Positions (estimated from your sound): amber target · blue you", r.x, y + 6, 11, DIM)
	y += 16
	Pos :: struct {as: Aspect, name: string, off: uintptr, lo, hi: f64, low, high: string}
	pos := [?]Pos {
		{.Tongue, "Tongue", offset_of(voice.Gesture, tongue_pos), -1, 1, "back", "front"},
		{.Tongue, "Tongue height", offset_of(voice.Gesture, tongue_height), 0, 1, "low", "high"},
		{.Jaw, "Jaw", offset_of(voice.Gesture, jaw), 0, voice.JAW_MAX, "closed", "open"},
		{.Jaw, "Lips", offset_of(voice.Gesture, lip_open), 0, voice.LIPS_MAX, "closed", "open"},
		{.Jaw, "Rounding", offset_of(voice.Gesture, lip_round), 0, 1, "spread", "round"},
		{.Twang, "Larynx", offset_of(voice.Gesture, larynx), -1, voice.LARYNX_MAX, "low", "high"},
	}
	Big :: struct {name, more, less: string, d: f64}
	biggest := Big{d = 0}
	for ps in pos {
		if !focus_has(p.focus, ps.as) && !(p.focus == .All) do continue
		get :: proc(g: ^voice.Gesture, off: uintptr) -> f64 {return (^f64)(uintptr(g) + off)^}
		tv := get(&tg, ps.off)
		mv := get(&me, ps.off)
		text(ps.name, r.x, y + 6, 12, INK)
		bar := Rect{bx, y + 2, bw, 8}
		fill(bar, GRID)
		xt := bar.x + bar.w * f32((tv - ps.lo) / (ps.hi - ps.lo))
		xm := bar.x + bar.w * f32((mv - ps.lo) / (ps.hi - ps.lo))
		disc({xt, bar.y + 4}, 5, AMBER)
		disc({xm, bar.y + 4}, 4, FCOL[1])
		text(ps.low, bar.x + bar.w + 8, y + 6, 10, DIM)
		text(ps.high, bar.x + bar.w + 50, y + 6, 10, DIM)
		d := (tv - mv) / (ps.hi - ps.lo)
		if abs(d) > abs(biggest.d) do biggest = {ps.name, ps.high, ps.low, d}
		y += 19
	}
	// What to change now.
	y += 8
	text("Now:", r.x, y + 6, 12, DIM)
	y += 18
	n := 0
	for i in 0 ..< s.n_hints {
		if n >= 3 do break
		text(fmt.tprintf("• %s", hint_text(s, i)), r.x, y + 6, 13, AMBER)
		y += 19
		n += 1
	}
	if abs(biggest.d) > 0.15 && n < 3 {
		text(fmt.tprintf("• %s: %s (estimated from the sound)", biggest.name, biggest.d > 0 ? biggest.more : biggest.less), r.x, y + 6, 13, AMBER)
		y += 19
		n += 1
	}
	if n == 0 do text("• Close: hold it there.", r.x, y + 6, 13, GREEN)
}
