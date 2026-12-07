package app

// Session: the centre of the app. It listens all the time and judges nothing while you sing. One key keeps the last
// stretch as a take (or each phrase keeps itself); the take is split into its held notes, and each note is read
// for the things that turned out to matter: how firmly the folds close, how it arrives, how full the upper
// harmonics are, the forward band, how clean it is and how rough. A singer from the song list can be put beside
// any note: their harmonics as a ghost behind yours, their note and yours played one after the other at the same
// loudness, and your own note reshaped to their balance. Two more views set you against the singer note by note,
// and against yourself over the days.

import "../audio"
import "../dsp"
import "../measure"
import "../song"
import "base:intrinsics"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"

@(rodata) S_KEEPS := [?]int{5, 10, 20, 40}
S_ROLL :: 41 // seconds always held
S_Take :: struct {
	date, clock: string,
	file:        string,
	secs:        f32,
	notes:       [dynamic]measure.Note,
	trace:       [dynamic]f32, // the note heard every 20 ms, 0 where there was no voice
}

S_Player :: struct {
	buf:  []f32,
	pos:  i64, // atomic
	on:   bool, // atomic
	loop: bool,
}

Drill_Kind :: enum {None, Ladder, Below, Onset, Lips, Light}
@(rodata) DRILL_NAMES := [Drill_Kind]string{.None = "", .Ladder = "Belt ladder", .Below = "Arrive from below", .Onset = "Start on the note", .Lips = "Closed lips, then open", .Light = "Light, then lean"}
@(rodata) DRILL_HOW := [Drill_Kind]string {
	.None   = "",
	.Ladder = "A short call on the note, bright and wide. When it comes out firm and clean the note goes up a semitone. Add volume in small steps; if it gets rougher, stay.",
	.Below  = "Slide up into the note from a third under and hold it. \"Arrival\" shows whether it was firm from the first moment or let go and caught again.",
	.Onset  = "Start straight on the note from a consonant, no build. \"Arrival\" is the first third of a second.",
	.Lips   = "Find the note on nearly closed lips, then open to the vowel without changing anything in the throat.",
	.Light  = "Start the note light, in head voice, then lean into it until the second harmonic takes over.",
}

Session :: struct {
	q:          dsp.Quality,
	re:         ^dsp.Analyser, // for reading a song's notes again
	roll:       [dynamic]measure.Hop,
	roll_audio: [dynamic]f32,
	keep:       int, // seconds
	takes:      [dynamic]S_Take, // today's
	audio:      [dynamic][]f32, // per take; nil until wanted
	history:    [dynamic]S_Take, // earlier days, without sound
	loaded:     bool,
	sel, note:  int, // the take and the note in view, -1 none
	msg:        string,
	view:       enum {Take, Notes, Time},
	pitch:      int, // the note the Over time view follows
	// keeping each phrase by itself, and saying how it went with a sound
	auto, sound: bool,
	sung, quiet, span: int,
	last_midi:  f32,
	since:      int,
	drill:      Drill_Kind,
	target:     int,
	tone_left:  f32,
	// the other singer
	ref:        ^song.Song,
	ref_title:  string,
	ref_done:   bool,
	ref_notes:  [dynamic]measure.Note,
	ref_pick:   int, // which of their notes is beside mine, -1 none
	choosing:   bool,
	scroll:     int,
	play:       S_Player,
	playing:    enum {None, Mine, Theirs, Both, Shaped, Three, Cue},
}

session: ^Session

session_dir :: proc() -> string {
	return os.exists("/data/singing_tool") ? "/data/singing_tool/takes" : "takes"
}

session_open :: proc() {
	if session == nil {
		session = new(Session)
		dsp.quality_init(&session.q)
		session.re = new(dsp.Analyser)
		dsp.init(session.re)
		session.keep = 10
		session.sel, session.note, session.ref_pick = -1, -1, -1
		session.target = 67
	}
	s := session
	if !s.loaded {
		s.loaded = true
		if !headless {
			date, _ := today()
			if dirs, err := os.read_all_directory_by_path(session_dir(), context.temp_allocator); err == nil {
				for d in dirs {
					data, rerr := os.read_entire_file(fmt.tprintf("%s/takes.json", d.fullpath), context.allocator)
					if rerr != nil do continue
					list: [dynamic]S_Take
					if json.unmarshal(data, &list) != nil do continue
					for k in list do append(k.date == date ? &s.takes : &s.history, k)
				}
			}
			slice.sort_by(s.history[:], proc(a, b: S_Take) -> bool {return a.date < b.date || a.date == b.date && a.clock < b.clock})
			resize(&s.audio, len(s.takes))
			if len(s.takes) > 0 do session_select(s, len(s.takes) - 1)
		}
	}
	intrinsics.atomic_store(&app.audio.synth_user, rawptr(s))
	intrinsics.atomic_store(&app.audio.synth, audio.Synth(session_synth))
}

session_close :: proc() {
	if session == nil do return
	session_stop(session)
	notes_tone(0, false)
	if intrinsics.atomic_load(&app.audio.synth_user) == rawptr(session) do intrinsics.atomic_store(&app.audio.synth, nil)
}

// session_hear: the mic, every 10 ms. Nothing here is shown as a judgement; it only remembers.
session_hear :: proc(hop: []f32) {
	s := session
	if s == nil || app.screen != .Session do return
	k := measure.read_hop(&s.q, app.live.a.frame, app.live.a.db[:], app.live.recent[:], s.since < 30 ? s.last_midi : 0)
	if k.voiced && !k.rough do s.last_midi, s.since = k.midi, 0
	else do s.since += 1
	append(&s.roll, k)
	append(&s.roll_audio, ..hop)
	if len(s.roll) > (S_ROLL + 1) * 100 {
		remove_range(&s.roll, 0, 100)
		remove_range(&s.roll_audio, 0, dsp.SR)
	}
	// each phrase by itself: once a second or more has been sung and 0.4 s of quiet follows, it is kept
	if intrinsics.atomic_load(&s.play.on) || app.audio.tone.f0 > 0 { 	// my own sounds aren't singing
		s.sung, s.quiet, s.span = 0, 0, 0
		return
	}
	if s.sung > 0 do s.span += 1
	if k.voiced {
		if s.sung == 0 do s.span = 1
		s.sung += 1
		s.quiet = 0
	} else if s.sung > 0 {
		s.quiet += 1
		if s.quiet >= 40 {
			if s.auto && s.sung >= 100 do session_keep(s, min(s.span + 30, S_ROLL * 100))
			s.sung, s.quiet, s.span = 0, 0, 0
		}
	}
}

// session_keep: the last stretch becomes a take. hops = 0 keeps the chosen number of seconds.
session_keep :: proc(s: ^Session, want := 0) {
	phrase := want > 0
	hops := min(want > 0 ? want : s.keep * 100, len(s.roll))
	if hops < 100 {
		if !phrase do s.msg = "Nothing heard yet. Check the mic is on, then sing and press space."
		return
	}
	h := s.roll[len(s.roll) - hops:]
	k: S_Take
	measure.held_notes(h, &k.notes)
	if len(k.notes) == 0 {
		if !phrase do s.msg = fmt.aprintf("No held note in the last %d seconds, so nothing was kept.", s.keep)
		return
	}
	k.date, k.clock = today()
	k.secs = f32(hops) / 100
	for i := 0; i < hops; i += 2 do append(&k.trace, h[i].voiced ? h[i].midi : 0)
	x := slice.clone(s.roll_audio[len(s.roll_audio) - hops * dsp.HOP:])
	if !headless {
		dir := fmt.tprintf("%s/%s", session_dir(), k.date)
		_ = os.make_directory(session_dir())
		_ = os.make_directory(dir)
		k.file = fmt.aprintf("take_%s%s_%d.wav", k.clock[:2], k.clock[3:], len(s.takes))
		take_write(fmt.tprintf("%s/%s", dir, k.file), x)
	}
	append(&s.takes, k)
	append(&s.audio, x)
	session_save(s)
	session_select(s, len(s.takes) - 1)
	s.msg = ""
	if s.drill != .None do drill_after(s)
	else if s.sound && s.note >= 0 do session_cue(s, verdict(s, k.notes[s.note]))
}

session_save :: proc(s: ^Session) {
	if headless || len(s.takes) == 0 do return
	date := s.takes[len(s.takes) - 1].date
	if data, err := json.marshal(s.takes[:], {pretty = false}, context.temp_allocator); err == nil {
		_ = os.write_entire_file(fmt.tprintf("%s/%s/takes.json", session_dir(), date), data)
	}
}

// session_select: a take comes into view, on its longest note (in a drill, the longest on the note being worked).
session_select :: proc(s: ^Session, i: int) {
	session_stop(s)
	s.sel, s.note = i, -1
	if i < 0 do return
	best: f32
	for n, j in s.takes[i].notes {
		v := n.secs + (s.drill != .None && n.midi == s.target ? 100 : 0)
		if v > best do best, s.note = v, j
	}
	session_match(s)
}

// session_audio: a take's sound, read from its file the first time it is wanted.
session_audio :: proc(s: ^Session, i: int) -> []f32 {
	if s.audio[i] == nil {
		k := s.takes[i]
		data, err := os.read_entire_file(fmt.tprintf("%s/%s/%s", session_dir(), k.date, k.file), context.allocator)
		if err != nil || len(data) <= 44 do return nil
		defer delete(data)
		pcm := slice.reinterpret([]i16, data[44:])
		x := make([]f32, len(pcm))
		for v, j in pcm do x[j] = f32(v) / 32768
		s.audio[i] = x
	}
	return s.audio[i]
}

// ---- how it went, as a word and as a sound ----

Verdict :: struct {
	have:                 bool, // there was an earlier note on this pitch
	firmer, fuller, cleaner: f32, // dB against it
	clock:                string,
}

// verdict: this note against the last earlier one on the same pitch, today or before.
verdict :: proc(s: ^Session, me: measure.Note) -> (v: Verdict) {
	against :: proc(list: []S_Take, upto: int, me: measure.Note) -> (v: Verdict) {
		for i := upto - 1; i >= 0; i -= 1 do for n in list[i].notes do if n.midi == me.midi {
			return {true, me.depth - n.depth, me.full - n.full, me.clear - n.clear, list[i].clock}
		}
		return
	}
	upto := s.sel if s.sel >= 0 else len(s.takes)
	v = against(s.takes[:], upto, me)
	if !v.have {
		v = against(s.history[:], len(s.history), me)
		if v.have do v.clock = "an earlier day"
	}
	return
}

session_reading :: proc(s: ^Session, me: measure.Note) -> string {
	v := verdict(s, me)
	if !v.have do return fmt.tprintf("Your first %s.", midi_name(me.midi))
	part :: proc(v: f32, more, less: string) -> string {
		if abs(v) < 2 do return ""
		return fmt.tprintf("%.0f dB %s", abs(v), v > 0 ? more : less)
	}
	out := ""
	for p in ([3]string{part(v.firmer, "firmer", "lighter"), part(v.fuller, "fuller", "thinner"), part(v.cleaner, "cleaner", "rougher")}) {
		if p != "" do out = out == "" ? p : fmt.tprintf("%s, %s", out, p)
	}
	if out == "" do out = "about the same"
	return fmt.tprintf("Against your last %s (%s): %s.", midi_name(me.midi), v.clock, out)
}

// session_cue: the verdict as a sound, so there is no need to look: two notes rising for firmer, falling for
// lighter, one for the same; a low note after them if it got rougher.
session_cue :: proc(s: ^Session, v: Verdict) {
	session_stop(s)
	out := make([dynamic]f32)
	beep :: proc(out: ^[dynamic]f32, hz: f32, secs: f32 = 0.09) {
		n := int(secs * dsp.SR)
		for i in 0 ..< n {
			env := min(f32(i), f32(n - 1 - i), 400) / 400
			append(out, 0.07 * env * math.sin(2 * math.PI * hz * f32(i) / dsp.SR))
		}
		for _ in 0 ..< 1400 do append(out, 0)
	}
	for _ in 0 ..< 4800 do append(&out, 0)
	switch {
	case !v.have || abs(v.firmer) < 2: beep(&out, 660, 0.12)
	case v.firmer > 0: beep(&out, 660);beep(&out, 880)
	case: beep(&out, 660);beep(&out, 495)
	}
	if v.have && v.cleaner < -4 do beep(&out, 247, 0.16)
	session_start(s, out, .Cue, false)
}

// drill_after: a drill's take has landed: say how it went, and on the ladder go up when it was firm and clean.
drill_after :: proc(s: ^Session) {
	k := s.takes[len(s.takes) - 1]
	me: ^measure.Note
	for &n in k.notes do if n.midi == s.target && (me == nil || n.secs > me.secs) do me = &n
	if me == nil {
		s.msg = fmt.aprintf("That wasn't on %s, so it doesn't count for the drill. It is kept all the same.", midi_name(s.target))
		return
	}
	v := verdict(s, me^)
	if s.sound do session_cue(s, v)
	switch s.drill {
	case .None:
	case .Ladder:
		if me.depth >= 10 && me.clear >= 22 && !(v.have && v.cleaner < -4) {
			s.msg = fmt.aprintf("%s was firm and clean (closure %.0f). Up to %s.", midi_name(s.target), me.depth, midi_name(s.target + 1))
			s.target = min(s.target + 1, 84)
		} else if me.depth < 10 do s.msg = fmt.aprintf("%s: closure %.0f. Stay here; the second harmonic isn't leading by much yet.", midi_name(s.target), me.depth)
		else do s.msg = fmt.aprintf("%s: firm, but rougher than before. Stay here, a little less push.", midi_name(s.target))
	case .Below, .Onset:
		if me.early < me.depth - 5 do s.msg = fmt.aprintf("%s arrived light (closure %.0f) and firmed up to %.0f after about a third of a second.", midi_name(s.target), me.early, me.depth)
		else do s.msg = fmt.aprintf("%s was the same from its first moment (closure %.0f, then %.0f).", midi_name(s.target), me.early, me.depth)
	case .Lips, .Light:
		s.msg = fmt.aprintf("%s: closure %.0f, cleanness %.0f. %s", midi_name(s.target), me.depth, me.clear, session_reading(s, me^))
	}
}

// ---- the other singer ----
