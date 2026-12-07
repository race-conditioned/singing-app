package app

// Training my own voice, one ingredient at a time.
//
// Siren: slide up and back on one vowel. Only the pitch shows while singing; afterwards the take is replayed with
// its clearness, ring and loudness drawn against what the bottom of the slide promised, and the note where each
// first gives way.
//
// Your voice: a few deliberate contrasts (clean against breathy, bright against dark, ...) which show which of
// the tool's measures can actually hear the difference in this voice, on this mic, in this room.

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
import sdl "vendor:sdl3"

Measure :: enum {Clear, Cpp, Ring, Alpha, H12, Level, H1}
N_MEASURES :: len(Measure)

Tk :: struct { 	// 10 ms of a take
	voiced: bool,
	midi:   f32,
	m:      [Measure]f32,
	f1, f2, f3: f32,
}

Contrast :: enum {Clean, Breathy, Dark, Bright, Light, Heavy, Straight, Vibrato, Speak}
@(rodata) CONTRAST_NAMES := [Contrast]string{.Clean = "Clean", .Breathy = "Breathy", .Dark = "Dark", .Bright = "Bright", .Light = "Light", .Heavy = "Heavy", .Straight = "Straight", .Vibrato = "Vibrato", .Speak = "Speaking"}
@(rodata) CONTRAST_HOW := [Contrast]string {
	.Clean    = "Your normal, easy \"ah\" on a comfortable note. This is also today's baseline.",
	.Breathy  = "The same note with air leaking through it, like a sigh.",
	.Dark     = "The same note, dull and hooty: a yawn in it.",
	.Bright   = "The same note, bright and brassy: a bratty \"nyah\".",
	.Light    = "The same note, light and soft: as thin as it will go.",
	.Heavy    = "The same note, full and thick: a firm speaking-voice call.",
	.Straight = "The same note with no wobble at all.",
	.Vibrato  = "The same note with vibrato.",
	.Speak    = "Not singing: read something aloud for ten seconds in your everyday speaking voice. Where a voice speaks says something about its type.",
}

Sample :: struct {
	have:       bool,
	date:       string,
	midi:       f32,
	med, sd:    [N_MEASURES]f32,
	vib_ok:     bool,
	vib_rate:   f32,
	vib_extent: f32,
}

Baseline :: struct {
	date: string,
	midi: f32,
	med:  [N_MEASURES]f32,
}

Profile :: struct {
	samples:   [len(Contrast)]Sample,
	baselines: [dynamic]Baseline, // one clean "ah" a day
}

Siren_Entry :: struct { 	// one siren in the log
	date, clock: string,
	file:        string,
	secs:        f32,
	low, high:   int,
	clear_to:    int, // the highest note reached with the tone still clear (0 = not judged)
	ring_to:     int,
	flips:       int,
}

Break_Kind :: enum {Flip, Cut, Louder, Quieter} // the pitch jumped, the voice cut out, or the loudness stepped

Break :: struct {
	i:        int, // frame
	from, to: f32, // semitones
	kind:     Break_Kind,
	db:       f32, // the step in loudness
	rising:   bool, // on the way up
}

Strip :: struct {
	m:        Measure,
	name:     string,
	low, high: f32, // how far below and above what's expected is still fine, dB
	slope:    f32, // expected change per octave up, dB
	lost:     string,
}

Review :: struct {
	ok:       bool, // enough of a slide to judge
	lo, hi:   f32, // semitones covered
	anchor_midi: f32,
	strips:   [3]Strip,
	anchor:   [3]f32,
	sm:       [3][dynamic]f32, // each strip's measure, smoothed
	out:      [3][dynamic]bool, // outside its corridor
	note_dev: [3][128]f32,
	note_down: [2][128]bool, // the worse reading for the tone came on the way down
	note_has: [128]bool,
	first:    [3]int, // the first note going up where it leaves the corridor (0 = holds)
	breaks:   [dynamic]Break,
	findings: [12]string,
	n:        int,
	first_thing: string,
}

Train :: struct {
	page:      enum {Notes, Find, Shape, Breath, Vowels, Siren, Voice, Warm, Whisper, Ear},
	whisper:   Whisper,
	ear:       Ear,
	warm:      Warm,
	breath:    Breath,
	shape:     Shaper,
	find:      Find,
	notes:     Notes,
	q:         dsp.Quality,
	re:        ^dsp.Analyser, // for measuring a frame again
	now:       Tk,
	noise:     f32, // the quietest the room has been lately, dBFS
	// A take: recorded, or loaded from the log
	x:         [dynamic]f32,
	tk:        [dynamic]Tk,
	recording: bool,
	kind:      int, // -1: a siren; else the Contrast being recorded
	wait:      f32, // seconds until recording starts
	have:      bool,
	rv:        Review,
	// Playback, on the audio thread
	playing:   bool, // atomic
	play_pos:  i64, // atomic
	seek:      i64, // atomic: -1 = no request
	play_buf:  []f32,
	gain:      f32,
	demo:      []f32,
	demo_done: bool, // atomic
	demo_thread: ^thread.Thread,
	on_demo:   bool,
	profile:   Profile,
	log:       [dynamic]Siren_Entry,
	loaded:    bool,
	no_save:   bool,
	msg:       string,
}

train: ^Train
headless: bool // a check without a display: nothing of mine is written

SIREN_MAX :: 30 // seconds
CONTRAST_SECS :: 3
contrast_secs :: proc(kind: int) -> int {return kind == int(Contrast.Speak) ? 10 : CONTRAST_SECS}

train_dir :: proc() -> string {
	return os.exists("/data/singing_tool") ? "/data/singing_tool/train" : "train"
}

today :: proc() -> (date, clock: string) {
	ticks: sdl.Time
	dt: sdl.DateTime
	if !sdl.GetCurrentTime(&ticks) || !sdl.TimeToDateTime(ticks, &dt, true) do return "0000-00-00", "00:00"
	return fmt.aprintf("%04d-%02d-%02d", dt.year, dt.month, dt.day), fmt.aprintf("%02d:%02d", dt.hour, dt.minute)
}

train_open :: proc() {
	if train == nil {
		train = new(Train)
		t := train
		dsp.quality_init(&t.q)
		t.kind = -1
		t.seek = -1
		t.gain = 1
	}
	t := train
	if headless do t.no_save = true
	if !t.loaded {
		t.loaded = true
		notes_load(t)
		if data, err := os.read_entire_file(fmt.tprintf("%s/profile.json", train_dir()), context.allocator); err == nil do _ = json.unmarshal(data, &t.profile)
		if data, err := os.read_entire_file(fmt.tprintf("%s/log.json", train_dir()), context.allocator); err == nil do _ = json.unmarshal(data, &t.log)
	}
	if t.demo_thread == nil do t.demo_thread = thread.create_and_start_with_poly_data(t, demo_render)
	intrinsics.atomic_store(&app.audio.synth_user, rawptr(t))
	intrinsics.atomic_store(&app.audio.synth, audio.Synth(train_synth))
}

train_close :: proc() {
	if train == nil do return
	train_stop_play()
	shape_stop(train)
	notes_cancel(train)
	warm_finish(train)
	whisper_leave(train)
	if intrinsics.atomic_load(&app.audio.synth_user) == rawptr(train) do intrinsics.atomic_store(&app.audio.synth, nil)
}

train_save :: proc(t: ^Train) {
	if t.no_save do return
	_ = os.make_directory(train_dir())
	if data, err := json.marshal(t.profile, {pretty = true}, context.temp_allocator); err == nil do _ = os.write_entire_file(fmt.tprintf("%s/profile.json", train_dir()), data)
	if data, err := json.marshal(t.log[:], {pretty = true}, context.temp_allocator); err == nil do _ = os.write_entire_file(fmt.tprintf("%s/log.json", train_dir()), data)
}

// demo_render: the model sliding up and back, lightening as it rises, for "Hear an example".
demo_render :: proc(t: ^Train) {
	SECS :: 9
	v := new(voice.Voice)
	defer free(v)
	low, high := voice.sung(.AH, .Mix), voice.sung(.AH, .Head)
	voice.init(v, voice.TENOR, low)
	x := make([]f32, voice.RATE * SECS)
	for i := 0; i < len(x); i += 120 {
		s := f64(i) / voice.RATE
		u := s < 0.4 || s > SECS - 0.4 ? 0 : 0.5 - 0.5 * math.cos(2 * math.PI * (s - 0.4) / (SECS - 0.8))
		g := low
		voice.lerp_gesture(&g, &high, clamp(u * 1.2 - 0.2, 0, 0.8))
		g.lung_pressure = s > SECS - 0.3 ? 0 : low.lung_pressure
		v.target = g
		v.pitch = midi_hz(48 + 19 * u) // C3 to G4
		voice.render(v, x[i:][:120])
	}
	peak: f32
	for s in x do peak = max(peak, abs(s))
	if peak > 0 do for &s in x do s *= 0.4 / peak
	t.demo = x
	intrinsics.atomic_store(&t.demo_done, true)
}

// train_synth plays a take back. Audio thread.
train_synth :: proc(user: rawptr, out: []f32) {
	t := (^Train)(user)
	for &v in out do v = 0
	if intrinsics.atomic_load(&t.shape.on) {
		shape_synth(&t.shape, out)
		return
	}
	if !intrinsics.atomic_load(&t.playing) do return
	pos := intrinsics.atomic_load(&t.play_pos)
	if s := intrinsics.atomic_exchange(&t.seek, -1); s >= 0 do pos = s
	buf := t.play_buf
	for &v in out {
		if pos >= i64(len(buf)) {
			intrinsics.atomic_store(&t.playing, false)
			break
		}
		v = buf[pos] * t.gain
		pos += 1
	}
	intrinsics.atomic_store(&t.play_pos, pos)
}

train_stop_play :: proc() {
	t := train
	if !intrinsics.atomic_load(&t.playing) do return
	intrinsics.atomic_store(&t.playing, false)
	audio.hold(&app.audio) // the audio thread has let go of the buffer
}

train_play :: proc(buf: []f32, from: int, gain: f32 = 0) {
	t := train
	train_stop_play()
	if len(buf) == 0 do return
	peak: f32
	for s in buf do peak = max(peak, abs(s))
	t.gain = gain > 0 ? gain : clamp(0.5 / max(peak, 1e-4), 1, 20)
	t.play_buf = buf
	intrinsics.atomic_store(&t.seek, i64(clamp(from, 0, len(buf) - 1)))
	intrinsics.atomic_store(&t.playing, true)
}

tk_of :: proc(t: ^Train, f: dsp.Frame, recent: []f32) -> (k: Tk) {
	k.voiced = f.voiced
	k.m[.Level] = f.level
	if !f.voiced do return
	k.midi = f32(hz_midi(f64(f.f0)))
	q := dsp.quality(&t.q, recent, f.f0)
	k.m[.Clear], k.m[.Cpp], k.m[.Alpha] = q.clear, q.cpp, q.alpha
	k.m[.Ring] = f.ring
	k.m[.H12] = f.harm[0] - f.harm[1]
	sum: f32
	for h in f.harm do sum += math.pow(10, h / 10)
	k.m[.H1] = f.harm[0] - 10 * math.log10(sum) // the first harmonic's share of the first ten
	k.f1, k.f2, k.f3 = f.forms[0], f.forms[1], f.forms[2]
	return
}

// train_hear: the mic (called from `hear`, after the live analysis of the same hop).
train_hear :: proc(hop: []f32) {
	t := train
	if t == nil || app.screen != .Train do return
	f := app.live.a.frame
	t.now = tk_of(t, f, app.live.recent[:])
	if t.page == .Find do find_hear(t, hop)
	if t.page == .Whisper do whisper_hear(t, hop)
	if t.page == .Breath do breath_hear(t, hop)
	if t.page == .Warm do warm_hear(t, hop)
	if !f.voiced do t.noise = f.level if t.noise == 0 || f.level < t.noise else t.noise + 0.003
	if !t.recording do return
	if t.kind == NOTE_KIND {
		notes_hear(t, hop)
		return
	}
	if t.wait > 0 {
		t.wait -= f32(dsp.HOP) / dsp.SR
		return
	}
	append(&t.x, ..hop)
	append(&t.tk, t.now)
	limit := t.kind < 0 ? SIREN_MAX : contrast_secs(t.kind)
	if len(t.tk) >= limit * 100 do train_stop_rec()
}

train_rec :: proc(kind: int) {
	t := train
	train_stop_play()
	clear(&t.x)
	clear(&t.tk)
	t.kind = kind
	t.have = false
	t.on_demo = false
	t.wait = kind < 0 ? 0 : 0.8
	t.msg = ""
	t.recording = true
}

train_stop_rec :: proc() {
	t := train
	if !t.recording do return
	t.recording = false
	if t.kind >= 0 {
		contrast_done(t, Contrast(t.kind))
		return
	}
	voiced := 0
	for k in t.tk do if k.voiced do voiced += 1
	if voiced < 100 {
		t.msg = "I didn't hear a second of singing in that. Is the mic on?"
		return
	}
	t.have = true
	review(t)
	e: Siren_Entry
	e.date, e.clock = today()
	e.secs = f32(len(t.tk)) / 100
	e.low, e.high = int(math.round(t.rv.lo)), int(math.round(t.rv.hi))
	for b in t.rv.breaks do if b.kind == .Flip || b.kind == .Cut do e.flips += 1
	if t.rv.ok {
		e.clear_to = t.rv.first[0] > 0 ? t.rv.first[0] - 1 : e.high
		e.ring_to = t.rv.first[1] > 0 ? t.rv.first[1] - 1 : e.high
	}
	if !t.no_save {
		_ = os.make_directory(train_dir())
		e.file = fmt.aprintf("siren_%s_%s_%d.wav", e.date, strings.concatenate({e.clock[:2], e.clock[3:]}, context.temp_allocator), len(t.log))
		take_write(fmt.tprintf("%s/%s", train_dir(), e.file), t.x[:])
	}
	append(&t.log, e)
	train_save(t)
}

// take_write: 16-bit mono WAV at 48 kHz, as recorded.
take_write :: proc(path: string, x: []f32) {
	data := make([]u8, 44 + 2 * len(x))
	defer delete(data)
	put :: proc(b: []u8, at: int, v: u32, n: int) {for i in 0 ..< n do b[at + i] = u8(v >> (8 * u32(i)))}
	copy(data[0:], "RIFF")
	put(data, 4, u32(36 + 2 * len(x)), 4)
	copy(data[8:], "WAVEfmt ")
	put(data, 16, 16, 4);put(data, 20, 1, 2);put(data, 22, 1, 2)
	put(data, 24, dsp.SR, 4);put(data, 28, dsp.SR * 2, 4);put(data, 32, 2, 2);put(data, 34, 16, 2)
	copy(data[36:], "data")
	put(data, 40, u32(2 * len(x)), 4)
	for s, i in x do put(data, 44 + 2 * i, u32(u16(i16(clamp(s, -1, 1) * 32767))), 2)
	_ = os.write_entire_file(path, data)
}

// take_analyse: a recording read into t.x and measured into t.tk, as the mic's would be.
take_analyse :: proc(t: ^Train, path: string) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil || len(data) < 44 + 2 * dsp.FFT_N do return false
	defer delete(data)
	pcm := slice.reinterpret([]i16, data[44:])
	clear(&t.x)
	clear(&t.tk)
	for v in pcm do append(&t.x, f32(v) / 32768)
	a := new(dsp.Analyser)
	defer free(a)
	dsp.init(a)
	recent := make([]f32, dsp.FFT_N)
	defer delete(recent)
	for at := 0; at + dsp.HOP <= len(t.x); at += dsp.HOP {
		copy(recent, recent[dsp.HOP:])
		copy(recent[dsp.FFT_N - dsp.HOP:], t.x[at:][:dsp.HOP])
		append(&t.tk, tk_of(t, dsp.analyse(a, recent), recent))
	}
	return true
}

// take_load: an earlier siren, analysed again.
take_load :: proc(t: ^Train, path: string) -> bool {
	train_stop_play()
	if !take_analyse(t, path) do return false
	t.kind = -1
	t.have = true
	t.on_demo = false
	review(t)
	return true
}

// retone: frame j's tone measured again from the recording, now that its pitch is known better.
retone :: proc(t: ^Train, j: int) {
	end := (j + 1) * dsp.HOP
	if end > len(t.x) do return
	if t.re == nil {
		t.re = new(dsp.Analyser)
		dsp.init(t.re)
	}
	win := make([]f32, dsp.FFT_N, context.temp_allocator) // silence before the start of the recording
	have := min(end, dsp.FFT_N)
	copy(win[dsp.FFT_N - have:], t.x[end - have:end])
	k := &t.tk[j]
	f0 := f32(midi_hz(f64(k.midi)))
	q := dsp.quality(&t.q, win, f0)
	k.m[.Clear], k.m[.Cpp] = q.clear, q.cpp
	dsp.spectrum(t.re, win)
	harm := dsp.harmonic_levels(t.re.db[:], f0)
	k.m[.H12] = harm[0] - harm[1]
	sum: f32
	for h in harm do sum += math.pow(10, h / 10)
	k.m[.H1] = harm[0] - 10 * math.log10(sum)
	k.f1, k.f2 = 0, 0 // read at the wrong pitch
}

median :: proc(v: []f32) -> f32 {
	if len(v) == 0 do return 0
	slice.sort(v)
	return v[len(v) / 2]
}

// contrast_done: what one of the "Your voice" sounds measured as.
contrast_done :: proc(t: ^Train, c: Contrast) {
	vals: [Measure][dynamic]f32
	for &v in vals do v = make([dynamic]f32, context.temp_allocator)
	midi := make([dynamic]f32, context.temp_allocator)
	for k, i in t.tk {
		if !k.voiced || i < 40 do continue // the first moments are the onset
		for m in Measure do append(&vals[m], k.m[m])
		append(&midi, k.midi)
	}
	if len(midi) < 100 {
		t.msg = "I need a second or more of steady sound. Try again?"
		return
	}
	s := &t.profile.samples[c]
	s^ = {}
	s.have = true
	s.date, _ = today()
	for m in Measure {
		med := median(vals[m][:])
		dev := make([]f32, len(vals[m]), context.temp_allocator)
		for v, i in vals[m] do dev[i] = abs(v - med)
		s.med[int(m)], s.sd[int(m)] = med, 1.4826 * median(dev)
	}
	mid := make([]f32, len(midi), context.temp_allocator)
	copy(mid, midi[:])
	s.midi = median(mid)
	// vibrato over the last second and a half
	vb := dsp.vibrato(midi[max(0, len(midi) - 150):])
	s.vib_ok, s.vib_rate, s.vib_extent = vb.ok, vb.rate, vb.extent
	if !t.no_save { 	// every sound is kept, to study by hand
		_ = os.make_directory(train_dir())
		name := c == .Speak ? "speak" : fmt.tprintf("voice_%s", CONTRAST_NAMES[c])
		take_write(fmt.tprintf("%s/%s_%s.wav", train_dir(), name, s.date), t.x[:])
	}
	if c == .Clean {
		b := Baseline{date = s.date, midi = s.midi, med = s.med}
		if n := len(t.profile.baselines); n > 0 && t.profile.baselines[n - 1].date == s.date do t.profile.baselines[n - 1] = b
		else do append(&t.profile.baselines, b)
	}
	train_save(t)
}

Hears :: struct {
	a, b:  Contrast,
	m:     Measure,
	sign:  f32, // which way b should differ from a
	label: string,
}
@(rodata) HEARS := [?]Hears {
	{.Clean, .Breathy, .Clear, -1, "Clearness, by the gaps between harmonics"},
	{.Clean, .Breathy, .Cpp, -1, "Clearness, by the cepstral peak"},
	{.Dark, .Bright, .Ring, 1, "Ring (2.5 to 4 kHz)"},
	{.Dark, .Bright, .Alpha, 1, "Brightness (everything above 1 kHz)"},
	{.Light, .Heavy, .H12, -1, "Weight (first harmonic against the second)"},
	{.Light, .Heavy, .Level, 1, "Loudness"},
}

// separation: how many spreads apart the two sounds are on this measure, in the expected direction.
separation :: proc(p: ^Profile, h: Hears) -> (d: f32, ok: bool) {
	a, b := &p.samples[h.a], &p.samples[h.b]
	if !a.have || !b.have do return
	i := int(h.m)
	spread := math.sqrt((a.sd[i] * a.sd[i] + b.sd[i] * b.sd[i]) / 2 + 0.25)
	return h.sign * (b.med[i] - a.med[i]) / spread, true
}

// clarity_measure: the clearness measure that hears this voice's breathiness best.
clarity_measure :: proc(p: ^Profile) -> Measure {
	a, ok1 := separation(p, HEARS[0])
	b, ok2 := separation(p, HEARS[1])
	return .Cpp if ok1 && ok2 && b > a + 1 else .Clear
}

// fix_slips: a short stretch read an octave (or a twelfth) off, with the line carrying on either side of it, is
// the pitch reader slipping, not the voice. Put it back, and measure the tone there again at the right pitch.
fix_slips :: proc(t: ^Train) -> (fixed: int) {
	n := len(t.tk)
	last := -1
	for i := 0; i < n; i += 1 {
		k := t.tk[i]
		if !k.voiced do continue
		if last >= 0 && i - last < 30 {
			base := t.tk[last].midi
			slip: f32
			for o in ([4]f32{12, -12, 19, -19}) do if abs(k.midi - base - o) < 1.5 do slip = o
			if slip != 0 {
				// does the line come back?
				back := -1
				for j in i + 1 ..< min(i + 50, n) {
					if t.tk[j].voiced && abs(t.tk[j].midi - base) < 2 + 0.1 * f32(j - last) {back = j; break}
				}
				if back > 0 {
					for j in i ..< back {
						kj := &t.tk[j]
						if !kj.voiced do continue
						kj.midi -= slip
						fixed += 1
						retone(t, j)
					}
					i = back - 1
					continue
				}
			}
		}
		last = i
	}
	return
}

// review: judges the take as a slide. Each measure is compared with what it was at the bottom of the slide.
review :: proc(t: ^Train) {
	rv := &t.rv
	for &b in rv.sm do clear(&b)
	for &b in rv.out do clear(&b)
	clear(&rv.breaks)
	rv.n = 0
	rv.ok = false
	rv.first = {}
	rv.first_thing = ""
	rv.note_has = {}
	n := len(t.tk)
	if n == 0 do return

	fix_slips(t)
	// The faint start and tail of a take aren't singing to judge: nothing more than 8 dB under the quiet end of it.
	{
		lv := make([dynamic]f32, context.temp_allocator)
		for k in t.tk do if k.voiced do append(&lv, k.m[.Level])
		if len(lv) < 50 do return
		slice.sort(lv[:])
		floor := lv[len(lv) / 5] - 8
		for &k in t.tk do if k.voiced && k.m[.Level] < floor do k.voiced = false
	}
	first_v, last_v := -1, 0
	for k, i in t.tk do if k.voiced {
		if first_v < 0 do first_v = i
		last_v = i
	}
	edge :: proc(i, first_v, last_v: int) -> bool {return i < first_v + 50 || i > last_v - 50}

	clarity := clarity_measure(&t.profile)
	rv.strips = {
		{m = clarity, name = "Clearness", low = clarity == .Cpp ? -4 : -6, high = 99, slope = clarity == .Cpp ? -4 : 0, lost = "the tone turns airy or rough"},
		{m = .Ring, name = "Ring", low = -10, high = 99, lost = "the ring drops out"},
		{m = .Level, name = "Loudness", low = -10, high = 9, lost = "it goes quiet"},
	}

	// the range covered: 2nd to 98th percentile of the voiced pitch
	ms := make([dynamic]f32, context.temp_allocator)
	for k in t.tk do if k.voiced do append(&ms, k.midi)
	if len(ms) < 50 do return
	slice.sort(ms[:])
	rv.lo, rv.hi = ms[len(ms) / 50], ms[len(ms) - 1 - len(ms) / 50]

	// smoothed over 150 ms
	W :: 7
	win := make([dynamic]f32, context.temp_allocator)
	for s, si in rv.strips {
		resize(&rv.sm[si], n)
		resize(&rv.out[si], n)
		for i in 0 ..< n {
			clear(&win)
			for j in max(i - W, 0) ..= min(i + W, n - 1) do if t.tk[j].voiced do append(&win, t.tk[j].m[s.m])
			rv.sm[si][i] = median(win[:]) if len(win) > 0 else 0
		}
	}

	// breaks: the pitch jumps (compared across 110 ms, each side a median, so one misread frame isn't a flip), or
	// the voice cuts out mid-slide
	side :: proc(tk: []Tk, a, b: int, level := false) -> (m: f32, ok: bool) {
		v: [20]f32
		c := 0
		for j in max(a, 0) ..= min(b, len(tk) - 1) do if tk[j].voiced && c < len(v) {v[c] = level ? tk[j].m[.Level] : tk[j].midi; c += 1}
		if c < 4 do return
		slice.sort(v[:c])
		return v[c / 2], true
	}
	near :: proc(rv: ^Review, at: int, within := 40) -> bool {
		for b in rv.breaks do if abs(at - b.i) <= within do return true
		return false
	}
	rising :: proc(tk: []Tk, i: int) -> bool {
		a, ok1 := side(tk, i - 30, i - 11)
		b, ok2 := side(tk, i + 11, i + 30)
		return ok1 && ok2 && b > a
	}
	last_voiced := -1
	for i := 0; i < n; i += 1 {
		k := t.tk[i]
		if !k.voiced do continue
		gap := i - last_voiced
		if last_voiced >= 0 && gap > 6 && gap < 45 {
			// a short hole with the level still up is the voice cutting out, not a breath
			loud := true
			for j in last_voiced + 1 ..< i do if t.tk[j].m[.Level] < t.tk[last_voiced].m[.Level] - 25 do loud = false
			at := (i + last_voiced) / 2
			if loud && !near(rv, at) && !edge(at, first_v, last_v) do append(&rv.breaks, Break{i = at, from = t.tk[last_voiced].midi, to = k.midi, kind = .Cut, rising = rising(t.tk[:], at)})
		}
		last_voiced = i
		before, ok1 := side(t.tk[:], i - 9, i - 2)
		after, ok2 := side(t.tk[:], i + 2, i + 9)
		if !ok1 || !ok2 || abs(after - before) < 2.5 do continue
		// the sharpest point of this jump
		best, at := abs(after - before), i
		for j in i + 1 ..< min(i + 12, n) {
			b0, o1 := side(t.tk[:], j - 9, j - 2)
			a0, o2 := side(t.tk[:], j + 2, j + 9)
			if o1 && o2 && abs(a0 - b0) > best do best, at, before, after = abs(a0 - b0), j, b0, a0
		}
		if !near(rv, at) && !edge(at, first_v, last_v) do append(&rv.breaks, Break{i = at, from = before, to = after, kind = .Flip, rising = after > before})
		i = at + 12
	}
	// a step in loudness with the pitch carrying on: a change of gear
	for i := 10; i < n - 10; i += 1 {
		if !t.tk[i].voiced do continue
		before, ok1 := side(t.tk[:], i - 9, i - 2, true)
		after, ok2 := side(t.tk[:], i + 2, i + 9, true)
		if !ok1 || !ok2 || abs(after - before) < 5 do continue
		best, at := abs(after - before), i
		for j in i + 1 ..< min(i + 12, n) {
			b0, o1 := side(t.tk[:], j - 9, j - 2, true)
			a0, o2 := side(t.tk[:], j + 2, j + 9, true)
			if o1 && o2 && abs(a0 - b0) > best do best, at, before, after = abs(a0 - b0), j, b0, a0
		}
		if !near(rv, at, 12) && !edge(at, first_v, last_v) {
			m, _ := side(t.tk[:], at - 4, at + 4)
			append(&rv.breaks, Break{i = at, from = m, to = m, kind = after > before ? .Louder : .Quieter, db = after - before, rising = rising(t.tk[:], at)})
		}
		i = at + 12
	}
	slice.sort_by(rv.breaks[:], proc(a, b: Break) -> bool {return a.i < b.i})

	if rv.hi - rv.lo < 5 {
		rv.findings[0] = fmt.aprintf("You covered %s to %s. Slide over at least a fourth for me to compare the top with the bottom.", midi_name(int(math.round(rv.lo))), midi_name(int(math.round(rv.hi))))
		rv.n = 1
		return
	}
	rv.ok = true
	rv.anchor_midi = rv.lo + 0.2 * (rv.hi - rv.lo)
	top_of_anchor := rv.lo + 0.4 * (rv.hi - rv.lo)
	for s, si in rv.strips {
		clear(&win)
		for k, i in t.tk do if k.voiced && k.midi <= top_of_anchor do append(&win, rv.sm[si][i])
		rv.anchor[si] = median(win[:])
		// per frame and per note. The way up and the way down are kept apart for the tone: a note that breaks
		// up going up and is clean coming down is not a clean note, and pooled together it would look like one.
		apex := 0
		for k, i in t.tk do if k.voiced && k.midi > t.tk[apex].midi do apex = i
		by: [2][128][dynamic]f32
		for k, i in t.tk {
			if !k.voiced do continue
			d := rv.sm[si][i] - (rv.anchor[si] + s.slope * (k.midi - rv.anchor_midi) / 12)
			rv.out[si][i] = d < s.low || d > s.high
			note := clamp(int(math.round(k.midi)), 0, 127)
			way := si < 2 && i > apex ? 1 : 0
			if by[way][note] == nil do by[way][note] = make([dynamic]f32, context.temp_allocator)
			append(&by[way][note], d)
		}
		for note in 0 ..< 128 {
			set := false
			for way in 0 ..< 2 do if len(by[way][note]) >= 8 {
				d := median(by[way][note][:])
				defer set = true
				if !set || d < rv.note_dev[si][note] {
					rv.note_dev[si][note] = d
					if si < 2 do rv.note_down[si][note] = way == 1
				}
				rv.note_has[note] = true
			}
		}
		// the first note above the easy part where it has gone, and stays gone on the next
		for note in int(top_of_anchor) + 1 ..< 127 {
			if !rv.note_has[note] do continue
			d := rv.note_dev[si][note]
			gone := d < s.low
			next := !rv.note_has[note + 1] || rv.note_dev[si][note + 1] < s.low * 0.7
			if gone && next {rv.first[si] = note; break}
		}
	}

	add :: proc(rv: ^Review, s: string) {
		if rv.n < len(rv.findings) {rv.findings[rv.n] = s; rv.n += 1}
	}
	top := int(math.round(rv.hi))
	add(rv, fmt.aprintf("You covered %s to %s.", midi_name(int(math.round(rv.lo))), midi_name(top)))
	lowest, what := 999, ""
	for s, si in rv.strips[:2] {
		if f := rv.first[si]; f > 0 {
			add(rv, fmt.aprintf("%s: holds to %s. From %s %s %s (%+.0f dB).", s.name, midi_name(f - 1), midi_name(f), rv.note_down[si][f] ? "on the way down" : "on the way up", s.lost, rv.note_dev[si][f]))
			if f < lowest do lowest, what = f, s.lost
		} else do add(rv, fmt.aprintf("%s: holds all the way to %s.", s.name, midi_name(top)))
	}
	// loudness: gone quiet, or much louder at the top than the bottom (weight carried up)
	{
		most, at := f32(0), 0
		for note in int(top_of_anchor) + 1 ..= top do if rv.note_has[note] && rv.note_dev[2][note] > most do most, at = rv.note_dev[2][note], note
		if most > 9 do add(rv, fmt.aprintf("Loudness: %.0f dB louder at %s than at the bottom. That's weight being carried up.", most, midi_name(at)))
		else if f := rv.first[2]; f > 0 {
			add(rv, fmt.aprintf("Loudness: even to %s. From %s it goes quiet (%+.0f dB).", midi_name(f - 1), midi_name(f), rv.note_dev[2][f]))
			if f < lowest do lowest, what = f, "it goes quiet"
		} else do add(rv, fmt.aprintf("Loudness: even all the way (within %.0f dB).", max(most, 3)))
	}
	jumps, cuts, gears := 0, 0, 0
	for b in rv.breaks {
		at := int(math.round(min(b.from, b.to)))
		way := b.rising ? "on the way up" : "on the way down"
		say := ""
		switch b.kind {
		case .Flip:
			jumps += 1
			if jumps > 3 do continue
			add(rv, fmt.aprintf("The pitch jumps from %s to %s %s: a flip, if you didn't mean it.", midi_name(int(math.round(b.from))), midi_name(int(math.round(b.to))), way))
			say = "the pitch jumps"
		case .Cut:
			if f32(at) <= top_of_anchor do continue // a low note dropping out at the bottom isn't the lesson here
			cuts += 1
			if cuts > 2 do continue
			add(rv, fmt.aprintf("The voice cuts out at %s %s.", midi_name(at), way))
			say = "the voice cuts out"
		case .Louder:
			gears += 1
			if gears > 3 do continue
			add(rv, fmt.aprintf("At %s %s it suddenly gets %.0f dB louder: a change of gear.", midi_name(at), way, b.db))
			say = "a sudden jump in loudness"
		case .Quieter:
			gears += 1
			if gears > 3 do continue
			add(rv, fmt.aprintf("At %s %s it suddenly drops %.0f dB%s.", midi_name(at), way, -b.db, b.rising ? "" : ": the gear letting go"))
			if b.rising do say = "a sudden drop in loudness"
		}
		if say != "" && at < lowest do lowest, what = at, say
	}
	if lowest < 999 do rv.first_thing = fmt.aprintf("First thing: %s is where it first changes (%s). Click just before it to hear it, then slide again, lighter, to one note above it.", midi_name(lowest), what)
	else do rv.first_thing = fmt.aprintf("Nothing gave way up to %s. Next time, go a little higher, or try another vowel.", midi_name(top))
}

// ---- Drawing ----

BAD :: Color{1, .36, .32, 1}
GOOD :: Color{.35, .85, .55, 1}

train_draw :: proc(t: ^Train, dt: f32) {
	x: f32 = NAV_END
	if t.page != .Shape do shape_stop(t)
	if t.page != .Breath do t.breath.armed = false
	if t.page != .Warm do warm_finish(t)
	if t.page != .Whisper do whisper_leave(t)
	place(&x, 78);if button("Warm up", t.page == .Warm) && !t.recording do t.page = .Warm
	place(&x, 60);if button("Notes", t.page == .Notes) && !t.recording do t.page = .Notes
	place(&x, 54);if button("Find", t.page == .Find) && !t.recording do t.page = .Find
	place(&x, 76);if button("Whisper", t.page == .Whisper) && !t.recording do t.page = .Whisper
	place(&x, 48);if button("Ear", t.page == .Ear) && !t.recording do t.page = .Ear
	place(&x, 62);if button("Shape", t.page == .Shape) && !t.recording do t.page = .Shape
	place(&x, 66);if button("Breath", t.page == .Breath) && !t.recording do t.page = .Breath
	place(&x, 66);if button("Vowels", t.page == .Vowels) && !t.recording do t.page = .Vowels
	place(&x, 58);if button("Siren", t.page == .Siren) && !t.recording do t.page = .Siren
	place(&x, 92);if button("Your voice", t.page == .Voice) && !t.recording {t.page = .Voice; train_stop_play()}
	// The mic, always in view: loudness means nothing unless the setup is the same each time.
	{
		mx := x + 16
		text("Mic", mx, 26, 12, DIM)
		m := Rect{mx + 30, 22, 120, 8}
		fill(m, EDGE)
		if app.audio.running do fill({m.x, m.y, m.w * clamp((t.now.m[.Level] + 70) / 60, 0, 1), m.h}, t.now.m[.Level] > -3 ? BAD : AMBER)
		if app.audio.running do text(fmt.tprintf("room %.0f dB · keep the mic a hand's width away, with automatic gain off", t.noise), m.x + m.w + 12, 26, 12, t.noise > -45 ? BAD : DIM)
		else {
			at(m.x + m.w + 12, 10, 100, 32)
			if button("Start mic") do toggle_mic()
		}
	}
	if notes_catch_up(t) do t.msg = fmt.tprintf("Measuring earlier attempts again, a better way: %d of %d…", t.notes.redo, len(t.notes.takes))
	else if strings.has_prefix(t.msg, "Measuring earlier") do t.msg = ""
	if t.msg != "" do text(t.msg, P + 4, g.h - 7, 12, FCOL[0])
	body := Rect{P, 52, g.w - 2 * P, g.h - 52 - P - 8}
	switch t.page {
	case .Notes: notes_draw(t, body, dt)
	case .Find: find_draw(t, body)
	case .Whisper: whisper_draw(t, body)
	case .Ear: ear_draw(t, body)
	case .Shape: shape_draw(t, body)
	case .Breath: breath_draw(t, body)
	case .Warm: warm_draw(t, body)
	case .Vowels: vowels_draw(t, body)
	case .Siren: siren_draw(t, body)
	case .Voice: voice_page_draw(t, body)
	}
}

siren_draw :: proc(t: ^Train, body: Rect) {
	SIDE :: 380
	main := Rect{body.x, body.y, body.w - SIDE - GAP, body.h}
	side := Rect{main.x + main.w + GAP, body.y, SIDE, body.h}
	fill(main, PANEL);border(main, EDGE)

	// controls
	bx := main.x + 12
	at(bx, main.y + 10, 150, 30)
	if button(t.recording ? "Stop (space)" : "Record a siren (space)", t.recording) do train_toggle_rec()
	bx += 158
	playing := intrinsics.atomic_load(&t.playing)
	if t.have && !t.recording {
		at(bx, main.y + 10, 90, 30)
		if button(playing && !t.on_demo ? "Stop" : "Play it back", playing && !t.on_demo) {
			if playing do train_stop_play()
			else {t.on_demo = false; train_play(t.x[:], 0)}
		}
		bx += 98
	}
	at(bx, main.y + 10, 130, 30)
	if intrinsics.atomic_load(&t.demo_done) {
		if button(playing && t.on_demo ? "Stop the example" : "Hear an example", playing && t.on_demo) {
			if playing && t.on_demo do train_stop_play()
			else if !t.recording {t.on_demo = true; train_play(t.demo, 0)}
		}
	} else do text("preparing an example…", bx + 4, main.y + 26, 12, DIM)
	how := "Slide from an easy low note up as far as stays easy, and back down, on one vowel. Light: let it thin out as you rise."
	if t.recording do how = "Only the pitch shows while you sing. Listen and feel; the rest comes after."
	else if t.have do how = "Click anywhere on the slide to hear it from there. Red is where a measure left what the bottom of the slide promised."
	text(how, main.x + 14, main.y + 58, 12, DIM)

	inner := Rect{main.x + 12, main.y + 76, main.w - 24, main.h - 88}
	n := len(t.tk)
	if n == 0 && !t.recording {
		text("Nothing recorded yet", inner.x + inner.w / 2, inner.y + inner.h / 2, 15, DIM, .Centre)
	} else {
		rv := &t.rv
		review_on := t.have && !t.recording
		strips_h: f32 = review_on && rv.ok ? 3 * 78 + 56 : 0
		pr := Rect{inner.x + 44, inner.y, inner.w - 44, inner.h - strips_h - 8}
		span := max(n, t.recording ? 1000 : 100)
		x_of :: proc(r: Rect, i, span: int) -> f32 {return r.x + r.w * f32(i) / f32(span)}

		// pitch
		lo, hi: f32 = 45, 69
		if review_on do lo, hi = rv.lo, rv.hi
		else {
			first := true
			for k in t.tk do if k.voiced {
				if first do lo, hi, first = k.midi, k.midi, false
				lo, hi = min(lo, k.midi), max(hi, k.midi)
			}
			if first do lo, hi = 48, 67
		}
		lo, hi = math.floor(lo - 2), math.ceil(hi + 2)
		if hi - lo < 14 do hi = lo + 14
		y_of :: proc(r: Rect, m, lo, hi: f32) -> f32 {return r.y + r.h * (1 - (m - lo) / (hi - lo))}
		for m := int(lo); m <= int(hi); m += 1 {
			y := y_of(pr, f32(m), lo, hi)
			pc := ((m % 12) + 12) % 12
			natural := pc == 0 || pc == 2 || pc == 4 || pc == 5 || pc == 7 || pc == 9 || pc == 11
			fill({pr.x, y, pr.w, 1}, {1, 1, 1, pc == 0 ? .16 : natural ? .07 : .03})
			if natural && (pr.h / (hi - lo) > 9 || pc == 0 || pc == 7) do text(midi_name(m), pr.x - 8, y, 11, pc == 0 ? INK : DIM, .Right)
		}
		clip(pr)
		prev: Vec
		prev_ok := false
		for k, i in t.tk {
			if !k.voiced {prev_ok = false; continue}
			p := Vec{x_of(pr, i, span), y_of(pr, k.midi, lo, hi)}
			bad := false
			if review_on && rv.ok do for si in 0 ..< 3 do bad ||= rv.out[si][i]
			if prev_ok && abs(p.y - prev.y) < pr.h / 4 do line(prev, p, 2.5, bad ? BAD : INK)
			prev, prev_ok = p, true
		}
		if review_on do for b in rv.breaks {
			p := Vec{x_of(pr, b.i, span), y_of(pr, (b.from + b.to) / 2, lo, hi)}
			line({p.x, y_of(pr, b.from, lo, hi)}, {p.x, y_of(pr, b.to, lo, hi)}, 1.5, AMBER)
			label := "jump"
			switch b.kind {
			case .Flip:
			case .Cut: label = "cuts out"
			case .Louder, .Quieter:
				label = fmt.tprintf("%+.0f dB", b.db)
				ring(p, 6, 1.5, AMBER)
				p.y += 18
			}
			text(label, p.x + 8, p.y, 11, AMBER)
		}
		unclip()
		border(pr, EDGE)
		if t.recording {
			if t.wait > 0 do text("Ready…", pr.x + pr.w / 2, pr.y + 20, 15, AMBER, .Centre)
			else do text(fmt.tprintf("%.0f s", f32(n) / 100), pr.x + pr.w - 8, pr.y + 14, 13, AMBER, .Right)
			if t.now.voiced do text(midi_name(int(math.round(t.now.midi))), pr.x + 10, pr.y + 22, 26, INK)
		}

		// the strips
		cursor := -1
		if review_on {
			if intrinsics.atomic_load(&t.playing) && !t.on_demo do cursor = int(intrinsics.atomic_load(&t.play_pos) / dsp.HOP)
			m := mouse_at()
			all := Rect{pr.x, pr.y, pr.w, inner.y + inner.h - pr.y}
			hover := -1
			if m.x >= all.x && m.x < all.x + all.w && m.y >= all.y && m.y < all.y + all.h do hover = clamp(int((m.x - pr.x) / pr.w * f32(span)), 0, n - 1)
			if hover >= 0 && mouse_pressed() {
				t.on_demo = false
				train_play(t.x[:], hover * dsp.HOP)
			}
			if rv.ok {
				y := pr.y + pr.h + 8
				for s, si in rv.strips {
					r := Rect{pr.x, y, pr.w, 70}
					fill(r, {1, 1, 1, .02});border(r, EDGE)
					text(s.name, inner.x, r.y + 12, 12, INK)
					// the corridor, about the level the bottom of the slide set
					SPAN :: 30 // dB shown
					v_of :: proc(r: Rect, d: f32) -> f32 {return clamp(r.y + r.h * (0.4 - d / SPAN), r.y, r.y + r.h)}
					top_d := min(s.high, SPAN * 0.4)
					fill({r.x, v_of(r, top_d), r.w, v_of(r, s.low) - v_of(r, top_d)}, {.35, .85, .55, .08})
					fill({r.x, v_of(r, 0), r.w, 1}, {1, 1, 1, .12})
					pv: Vec
					pv_ok := false
					for k, i in t.tk {
						if !k.voiced {pv_ok = false; continue}
						d := rv.sm[si][i] - (rv.anchor[si] + s.slope * (k.midi - rv.anchor_midi) / 12)
						p := Vec{x_of(r, i, span), v_of(r, d)}
						if pv_ok do line(pv, p, 1.5, rv.out[si][i] ? BAD : GOOD)
						pv, pv_ok = p, true
					}
					show := hover if hover >= 0 else cursor
					if show >= 0 && show < n && t.tk[show].voiced {
						d := rv.sm[si][show] - (rv.anchor[si] + s.slope * (t.tk[show].midi - rv.anchor_midi) / 12)
						text(fmt.tprintf("%+.0f dB", d), inner.x, r.y + 30, 13, rv.out[si][show] ? BAD : DIM)
					}
					y += 78
				}
				// by note: where each gives way
				text("By note", inner.x, y + 22, 12, INK)
				n0, n1 := int(math.round(rv.lo)), int(math.round(rv.hi))
				cw := min(pr.w / f32(n1 - n0 + 1), 44)
				for note in n0 ..= n1 {
					cx := pr.x + f32(note - n0) * cw
					if !rv.note_has[note] do continue
					for s, si in rv.strips {
						d := rv.note_dev[si][note]
						c := GOOD
						if d < s.low || d > s.high do c = BAD
						else if d < s.low * 0.6 do c = AMBER
						fill({cx + 1, y + 4 + f32(si) * 11, cw - 2, 9}, c * {1, 1, 1, .8})
					}
					if cw > 22 || ((note % 12) + 12) % 12 == 0 do text(midi_name(note), cx + cw / 2, y + 46, 10, DIM, .Centre)
				}
			}
			for at in ([2]int{cursor, hover}) do if at >= 0 {
				cx := x_of(pr, at, span)
				fill({cx, pr.y, 1, inner.y + inner.h - pr.y - (rv.ok ? 56 : 0)}, {1, 1, 1, at == cursor ? .6 : .2})
			}
			if hover >= 0 && t.tk[hover].voiced do text(midi_name(int(math.round(t.tk[hover].midi))), x_of(pr, hover, span) + 6, pr.y + 12, 13, INK)
		}
	}

	// findings and earlier takes
	fill(side, PANEL);border(side, EDGE)
	y := side.y + 20
	text("What I heard", side.x + 14, y, 13, DIM)
	y += 22
	if t.have && !t.recording {
		y = wrapped(t.rv.first_thing, side.x + 14, y, side.w - 28, 14, AMBER) + 8
		for i in 0 ..< t.rv.n do y = wrapped(t.rv.findings[i], side.x + 14, y, side.w - 28, 13, INK) + 6
		y += 4
		y = wrapped("Trust your ears over the red: replay it. The lines only show where something changed, not whether it was wrong.", side.x + 14, y, side.w - 28, 12, DIM)
	} else do y = wrapped("Sing a siren and it shows here: how far up the tone stays clear, where the ring goes, where the voice flips.", side.x + 14, y, side.w - 28, 13, DIM)

	y = max(y + 20, side.y + side.h * 0.5)
	text("Earlier sirens", side.x + 14, y, 13, DIM)
	y += 18
	mu.push_id(&ui, "log")
	shown := 0
	for i := len(t.log) - 1; i >= 0 && y < side.y + side.h - 30; i -= 1 {
		e := t.log[i]
		line1 := fmt.tprintf("%s %s   %s–%s", e.date[5:], e.clock, midi_name(e.low), midi_name(e.high))
		text(line1, side.x + 14, y + 8, 12, INK)
		line2 := e.clear_to > 0 ? fmt.tprintf("clear to %s · ring to %s%s", midi_name(e.clear_to), midi_name(e.ring_to), e.flips > 0 ? fmt.tprintf(" · %d jump%s", e.flips, e.flips > 1 ? "s" : "") : "") : "too short to judge"
		text(line2, side.x + 14, y + 24, 12, DIM)
		if e.file != "" {
			at(side.x + side.w - 70, y + 2, 56, 24)
			mu.push_id(&ui, uintptr(i + 1))
			if button("Open") && !t.recording {
				if !take_load(t, fmt.tprintf("%s/%s", train_dir(), e.file)) do t.msg = "That recording is gone."
			}
			mu.pop_id(&ui)
		}
		y += 42
		shown += 1
	}
	mu.pop_id(&ui)
	if shown == 0 do text("None yet.", side.x + 14, y + 8, 12, DIM)
}

train_toggle_rec :: proc() {
	t := train
	if t.recording do train_stop_rec()
	else if !app.audio.running do t.msg = "The mic is off: press Start mic."
	else if t.notes.redo >= len(t.notes.takes) do train_rec(-1)
}

// wrapped: text broken at spaces to fit `w`; returns the y after the last line.
wrapped :: proc(s: string, x, y, w, size: f32, c: Color) -> f32 {
	y := y
	rest := s
	for len(rest) > 0 {
		cut, last := len(rest), -1
		for i in 0 ..< len(rest) {
			if rest[i] != ' ' do continue
			if text_width(rest[:i], size) > w {
				cut = last if last > 0 else i
				break
			}
			last = i
		}
		if cut == len(rest) && last > 0 && text_width(rest, size) > w do cut = last
		text(rest[:cut], x, y, size, c)
		y += size + 5
		rest = strings.trim_left(rest[cut:], " ")
	}
	return y
}

voice_page_draw :: proc(t: ^Train, body: Rect) {
	W :: 640
	left := Rect{body.x, body.y, W, body.h}
	right := Rect{body.x + W + GAP, body.y, body.w - W - GAP, body.h}
	fill(left, PANEL);border(left, EDGE)
	fill(right, PANEL);border(right, EDGE)
	p := &t.profile
	y := left.y + 20
	text("Teach the tool your voice", left.x + 14, y, 13, DIM)
	y = wrapped("Sing each of these for three seconds, all on the same comfortable note and vowel. Exaggerate the difference: the point is to find out which of them the tool can hear.", left.x + 14, y + 22, left.w - 28, 12, DIM) + 6
	mu.push_id(&ui, "contrasts")
	for c in Contrast {
		s := &p.samples[c]
		rec := t.recording && t.kind == int(c)
		row := Rect{left.x + 10, y, left.w - 20, 58}
		if rec do fill(row, {1, .69, .125, .08})
		text(CONTRAST_NAMES[c], row.x + 6, row.y + 16, 14, INK)
		wrapped(CONTRAST_HOW[c], row.x + 90, row.y + 16, row.w - 220, 12, DIM)
		at(row.x + row.w - 118, row.y + 4, 112, 26)
		mu.push_id(&ui, uintptr(int(c) + 1))
		if button(rec ? "Stop" : s.have ? "Again" : c == .Speak ? "Record 10 s" : "Record 3 s", rec) {
			if rec do t.recording = false
			else if !t.recording && app.audio.running do train_rec(int(c))
		}
		mu.pop_id(&ui)
		if rec {
			msg := t.wait > 0 ? "Ready…" : fmt.tprintf("%s… %.1f s", c == .Speak ? "speaking" : "singing", f32(contrast_secs(int(c))) - f32(len(t.tk)) / 100)
			text(msg, row.x + row.w - 118, row.y + 46, 12, AMBER)
		} else if s.have {
			text(fmt.tprintf("%s · %s", midi_name(int(math.round(s.midi))), s.date[5:]), row.x + row.w - 118, row.y + 46, 12, GOOD)
		}
		y += 62
	}
	mu.pop_id(&ui)

	y = right.y + 20
	text("What the tool can hear in your voice", right.x + 14, y, 13, DIM)
	y += 26
	any := false
	for h in HEARS {
		d, ok := separation(p, h)
		text(h.label, right.x + 14, y, 13, INK)
		text(fmt.tprintf("%s against %s", CONTRAST_NAMES[h.a], CONTRAST_NAMES[h.b]), right.x + 14, y + 17, 12, DIM)
		if ok {
			any = true
			a, b := p.samples[h.a].med[int(h.m)], p.samples[h.b].med[int(h.m)]
			verdict, c := "can't tell them apart", BAD
			if d >= 2 do verdict, c = "hears it clearly", GOOD
			else if d >= 1 do verdict, c = "hears it faintly", AMBER
			text(verdict, right.x + 330, y, 13, c)
			text(fmt.tprintf("%.1f against %.1f dB", a, b), right.x + 330, y + 17, 12, DIM)
		} else do text("record both first", right.x + 330, y, 12, DIM)
		y += 44
	}
	{
		a, b := &p.samples[Contrast.Straight], &p.samples[Contrast.Vibrato]
		text("Vibrato", right.x + 14, y, 13, INK)
		text("Straight against Vibrato", right.x + 14, y + 17, 12, DIM)
		if a.have && b.have {
			any = true
			if b.vib_ok && !a.vib_ok {
				text("hears it clearly", right.x + 330, y, 13, GOOD)
				text(fmt.tprintf("%.1f a second, %.0f cents either side", b.vib_rate, b.vib_extent), right.x + 330, y + 17, 12, DIM)
			} else if b.vib_ok {
				text("hears a wobble in both", right.x + 330, y, 13, AMBER)
				text(fmt.tprintf("straight: %.0f cents; vibrato: %.0f cents", a.vib_extent, b.vib_extent), right.x + 330, y + 17, 12, DIM)
			} else {
				text("no regular vibrato found", right.x + 330, y, 13, BAD)
				text(fmt.tprintf("the pitch moved %.0f cents, but not evenly", b.vib_extent), right.x + 330, y + 17, 12, DIM)
			}
		} else do text("record both first", right.x + 330, y, 12, DIM)
		y += 52
	}
	note := "A measure that can't tell two of your own deliberate sounds apart won't be used to judge you."
	if any do note = fmt.tprintf("%s The siren uses clearness by %s.", note, clarity_measure(p) == .Cpp ? "the cepstral peak" : "the gaps between harmonics")
	y = wrapped(note, right.x + 14, y, right.w - 28, 12, DIM) + 14
	if n := len(p.baselines); n > 0 {
		text(fmt.tprintf("Baselines: %d day%s (the clean \"ah\")", n, n > 1 ? "s" : ""), right.x + 14, y, 13, DIM)
		y += 20
		for i := n - 1; i >= max(0, n - 6); i -= 1 {
			b := p.baselines[i]
			text(fmt.tprintf("%s   %s   clearness %.0f · ring %.0f · level %.0f dB", b.date, midi_name(int(math.round(b.midi))), b.med[int(Measure.Clear)], b.med[int(Measure.Ring)], b.med[int(Measure.Level)]), right.x + 14, y, 12, INK)
			y += 18
		}
	}
}
