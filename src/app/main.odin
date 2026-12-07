// singing_tool
// singing_tool --shot out.bmp [low | songs [LINK] | sing SONG_DIR [CENTS] |
//     word SONG_DIR WORD [SUNG_WORD [mouth]] | hold SONG_DIR WORD SOUND | voice [PAGE] [TECHNIQUE...] | voice words TEXT [NOTES]]
//     headless: draws a synthetic voice, the song list, a song sung by its own singer (CENTS sharp), or a word practised
//     with the singer's own voice (singing SUNG_WORD instead), and saves a picture. Run with SDL_VIDEO_DRIVER=offscreen.
package app

import "../audio"
import "../dsp"
import "../voice"
import "core:encoding/json"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import mu "vendor:microui"
import sdl "vendor:sdl3"

Screen :: enum {Session, Live, Songs, Sing, Word, Voice, Train}

App :: struct {
	screen: Screen,
	audio:  audio.Engine,
	live:   Live,
	songs:  Songs,
	game:   Game,
	drill:  Drill,
	hold:   Hold,
	delay:  Delay,
	speed:  int, // percent
	more:   bool, // the older screens are showing in the bar
}

app: ^App

NAV_END: f32 = 420 // where a screen's own toolbar starts: after the screen buttons, set each frame

toggle_mic :: proc() {
	app.live.msg = ""
	if app.audio.running do audio.stop(&app.audio)
	else if !audio.start(&app.audio) do app.live.msg = "Couldn't open the microphone and speakers. Check the defaults in your sound settings."
}

main :: proc() {
	shot := len(os.args) > 2 && os.args[1] == "--shot"
	if !sdl.Init({.VIDEO}) || !gfx_init("Singing tool", 1400, 900, shot) {
		fmt.eprintln("Couldn't open a window:", sdl.GetError())
		os.exit(1)
	}
	ui_init()
	app = new(App)
	app.speed, app.audio.speed = 100, 1
	l := &app.live
	dsp.init(&l.a)
	l.set = DEFAULTS
	songs_init(&app.songs)
	if shot {
		screenshot(os.args[2], os.args[3:])
		return
	}

	path := fmt.aprintf("%ssettings.json", cstring(sdl.GetPrefPath("", "singing_tool")))
	if data, err := os.read_entire_file(path, context.allocator); err == nil {
		if json.unmarshal(data, &l.set) != nil do l.set = DEFAULTS
	}
	saved := l.set
	_ = sdl.StartTextInput(g.window)
	toggle_mic()
	defer audio.stop(&app.audio)
	studio_open()

	last := time.tick_now()
	for {
		e: sdl.Event
		for sdl.PollEvent(&e) {
			if e.type == .QUIT do return
			if e.type == .KEY_DOWN && !e.key.repeat && ui.focus_id == 0 {
				switch e.key.key {
				case sdl.K_SPACE:
					if app.screen == .Live do l.frozen = !l.frozen
					if app.screen == .Session do studio_keep(studio)
					if app.screen == .Sing do play_pause()
					if app.screen == .Word do drill_go(&app.drill)
					if app.screen == .Train && train.page == .Siren do train_toggle_rec()
					if app.screen == .Train && train.page == .Notes do notes_go(train)
					if app.screen == .Train && train.page == .Find do find_keep(train)
					if app.screen == .Train && train.page == .Shape do shape_toggle(train)
					if app.screen == .Train && train.page == .Breath do breath_go(train)
					if app.screen == .Train && train.page == .Warm do warm_go(train)
				case sdl.K_LEFT:
					if app.screen == .Train && (train.page == .Notes || train.page == .Find || train.page == .Breath && !train.breath.armed) && !train.recording do train.notes.note = max(train.notes.note - train.notes.step, train.notes.low)
					if app.screen == .Sing do game_seek(f32(audio.position(&app.audio)) / dsp.SR - 5)
				case sdl.K_RIGHT:
					if app.screen == .Train && (train.page == .Notes || train.page == .Find || train.page == .Breath && !train.breath.armed) && !train.recording do train.notes.note = min(train.notes.note + train.notes.step, train.notes.high)
					if app.screen == .Sing do game_seek(f32(audio.position(&app.audio)) / dsp.SR + 5)
				}
			}
			ui_event(&e)
		}
		if app.audio.running do for {
			hop: [dsp.HOP]f32
			stamp, ok := audio.read(&app.audio, hop[:])
			if !ok do break
			hear(hop[:], stamp)
		}
		import_poll(&app.songs)
		delay_poll()
		draw(f32(time.duration_seconds(time.tick_lap_time(&last))))
		sdl.RenderPresent(g.r)
		if l.set != saved && ui.mouse_down_bits == {} {
			saved = l.set
			if data, err := json.marshal(l.set, allocator = context.temp_allocator); err == nil do _ = os.write_entire_file(path, data)
		}
		free_all(context.temp_allocator)
	}
}

hear :: proc(hop: []f32, stamp: i32) {
	if app.delay.on {
		delay_hear(hop, stamp)
		return
	}
	if app.screen != .Live do app.live.frozen = false
	live_feed(&app.live, hop)
	practice_hear(hop)
	train_hear(hop)
	studio_hear(hop)
	#partial switch app.screen {
	case .Sing: game_hear(&app.game, app.live.a.frame, stamp)
	case .Word:
		if app.hold.on do hold_hear(&app.hold, app.live.a.frame)
		else do drill_hear(&app.drill, hop, app.live.a.frame)
	}
}

draw :: proc(dt: f32) {
	phrase_poll()
	frame_begin()
	mu.begin(&ui)
	full := mu.Rect{0, 0, i32(g.w), i32(g.h)}
	if mu.begin_window(&ui, "main", full, {.NO_TITLE, .NO_RESIZE, .NO_SCROLL, .NO_FRAME, .NO_CLOSE}) {
		mu.get_current_container(&ui).rect = full
		x: f32 = P
		// Four places, and the older screens behind "More": the bar had grown to fourteen buttons.
		Place :: struct {
			name: string,
			s:    Screen,
			w:    f32,
		}
		@(static, rodata) places := [?]Place{{"Session", .Session, 82}, {"Practice", .Train, 84}, {"Voice model", .Voice, 104}, {"Songs", .Songs, 70}, {"Live scope", .Live, 92}, {"Sing along", .Sing, 94}, {"Word", .Word, 62}}
		older := app.screen == .Live || app.screen == .Sing || app.screen == .Word
		for pl, i in places {
			if i == 4 {
				place(&x, 58)
				if button("More", app.more || older) do app.more = !app.more
				if !app.more && !older do break
			}
			name, s := pl.name, pl.s
			place(&x, pl.w)
			if button(name, app.screen == s) && app.screen != s {
				app.screen = s
				audio.hold(&app.audio)
				app.drill.phase, app.drill.rest = .Idle, 0
				hold_stop()
				if s == .Voice do lab_open()
				else do lab_close()
				if s == .Train do train_open()
				else do train_close()
				if s == .Session do studio_open()
				else do studio_close()
				if s == .Sing && app.drill.open { 	// back to the song, at the word just practised
					use_song()
					audio.seek(&app.audio, i64(app.drill.first) * dsp.HOP)
				}
			}
		}
		NAV_END = x + 4
		// Master volume, top right where the toolbar leaves room (Voice, Word); it applies everywhere.
		if app.screen == .Voice || app.screen == .Word {
			vs := &app.live.set
			at(g.w - P - 170, 14, 170, 24)
			mu.push_id(&ui, "volume")
			mu.slider(&ui, &vs.volume_db, -24, 12, 0, fmt.tprintf("Volume %s%%.0f dB", vs.volume_db > 0.5 ? "+" : ""))
			mu.pop_id(&ui)
		}
		intrinsics.atomic_store(&app.audio.master, f32(math.pow(10, f64(app.live.set.volume_db) / 20)))
		// Each screen's widgets in their own id scope: microui tells buttons apart by label, so a "Sing" button on
		// a screen would otherwise be the same button as the Sing tab.
		mu.push_id(&ui, uintptr(app.screen) + 1)
		switch app.screen {
		case .Session: studio_draw(studio, dt)
		case .Live: live_draw(&app.live)
		case .Songs: songs_draw(&app.songs)
		case .Sing: game_draw(&app.game, &app.live, dt)
		case .Word: drill_draw(&app.drill, &app.live, dt)
		case .Voice: lab_draw(lab, dt)
		case .Train: train_draw(train, dt)
		}
		mu.pop_id(&ui)
		mu.end_window(&ui)
	}
	mu.end(&ui)
	ui_draw()
	flush()
}

screenshot :: proc(path: string, args: []string) {
	headless = true
	l := &app.live
	mode := args[0] if len(args) > 0 else ""
	switch mode {
	case "songs":
		app.screen = .Songs
		if len(args) > 1 { 	// import this first
			sg := &app.songs
			sg.url_len = copy(sg.url[:], args[1])
			sg.vocals_only = true
			import_start(sg)
			for sg.importing {
				import_poll(sg)
				time.sleep(50 * time.Millisecond)
			}
			fmt.println("import:", len(sg.list), "songs;", sg.msg)
		}
	case "sing":
		game_open(args[1])
		gm := &app.game
		for !game_ready(gm) && !gm.song.failed do time.sleep(5 * time.Millisecond)
		cents: f64
		if len(args) > 2 do cents, _ = strconv.parse_f64(args[2])
		speed := math.pow(2, cents / 1200)
		l.set.latency_ms = 0
		// in 1 s blocks, each resampled from its own start, so the pitch changes but the timing holds
		for at := 0; at < 21 * dsp.SR; at += dsp.HOP {
			hop: [dsp.HOP]f32
			for &v, i in hop {
				t := at + i
				block := t / dsp.SR * dsp.SR
				k := min(block + int(f64(t - block) * speed), len(gm.song.vocal) - 1)
				v = (f32(gm.song.vocal[k][0]) + f32(gm.song.vocal[k][1])) / 65536
			}
			hear(hop[:], i32(at + dsp.HOP))
		}
		audio.seek(&app.audio, 21 * dsp.SR)
		total, off: f32
		n := 0
		for r in gm.results do if r.judged {
			total += r.credit
			off += r.off
			n += 1
		}
		fmt.printfln("%v  mean credit %.2f, mean error %+.0f cents", score(gm), total / f32(n), off / f32(n) * 100)
	case "voice": // voice [page] [technique...]: the playground after half a second of singing
		app.screen = .Voice
		lab_open()
		l := lab
		if len(args) > 1 do for name, p in ([Lab_Page]string{.Presets = "presets", .Words = "words", .Tongue_Lips = "mouth", .Throat = "throat", .Folds = "folds", .Body = "body", .Practice = "practice"}) do if name == args[1] do l.page = p
		if l.page == .Words && len(args) > 2 { // voice words "TEXT" [NOTES]: sing if notes are given, else speak
			l.say_len = copy(l.say[:], args[2])
			if len(args) > 3 do l.notes_len = copy(l.notes[:], args[3])
			l.g = voice.with_folds(l.g, len(args) > 3 ? .Mix : .Speech)
			l.breath = l.g.lung_pressure
			if len(args) <= 3 do l.pitch = 120
			lab_words(l, len(args) > 3)
			lab_send(l)
			buf: [480]f32
			for _ in 0 ..< 120 do lab_synth(l, buf[:]) // 1.2 s in
		} else do for a in args[min(2, len(args)):] {
			if a == "pressure" do l.overlay = .Pressure
			if a == "airflow" do l.overlay = .Flow
			if a == "whisper" do l.whisper = true
			if strings.has_prefix(a, "coach=") { 	// coach=WAV: feed it through the mic path with live coaching on (belt ah at E4)
				data, _ := os.read_entire_file(a[6:], context.allocator)
				pcm := slice.reinterpret([]i16, data[44:])
				p := &l.prac
				p.loaded, p.no_save = true, true
				clear(&p.targets)
				append(&p.targets, Target{name = "belt ah", g = voice.sung(.AH, .Belt), pitch = midi_hz(64)})
				p.low, p.high, p.rung = 62, 66, 64
				p.adapt = false
				p.adapt_set = true
				if f := os.get_env("FOCUS", context.temp_allocator); f != "" do for name, fo in FOCUS_NAMES do if name == f do p.focus = fo
				l.page = .Practice
				live_start(l)
				for intrinsics.atomic_load(&p.ref_busy) do time.sleep(50 * time.Millisecond)
				hop: [dsp.HOP]f32
				n := 0
				for i := 0; i + dsp.HOP <= len(pcm); i += dsp.HOP {
					for k in 0 ..< dsp.HOP do hop[k] = f32(pcm[i + k]) / 32768
					hear(hop[:], -1)
					n += 1
					if n % 2 == 0 {draw(0.02); time.sleep(5 * time.Millisecond)}
				}
				sm := p.sm
				fmt.printfln("live score %.0f (hold %.1f s) parts %v", sm.score, p.hold, sm.parts)
				fmt.printfln("  F %.0f %.0f -> %.0f %.0f  closure %+.0f  bright %+.0f  grit %+.0f", sm.me_f[0], sm.me_f[1], sm.want_f[0], sm.want_f[1], sm.diff[2], sm.diff[3], sm.diff[4])
				for i in 0 ..< sm.n_hints do fmt.println("  hint:", hint_text(&sm, i))
				fmt.printfln("  my fitted mouth: tongue %.2f height %.2f jaw %.2f lips %.2f larynx %.2f", l.follow_g.tongue_pos, l.follow_g.tongue_height, l.follow_g.jaw, l.follow_g.lip_open, l.follow_g.larynx)
			}
			if strings.has_prefix(a, "attempt=") { 	// attempt=WAV: score it against a belt "ah" target at E4
				data, _ := os.read_entire_file(a[8:], context.allocator)
				pcm := slice.reinterpret([]i16, data[44:])
				p := &l.prac
				p.loaded = true
				p.no_save = true
				clear(&p.targets)
				append(&p.targets, Target{name = "belt ah", g = voice.sung(.AH, .Belt), pitch = midi_hz(64)})
				p.low, p.high, p.rung = 62, 66, 64
				clear(&p.rec)
				for v in pcm do append(&p.rec, f32(v) / 32768)
				p.job = {x = p.rec[:], body = voice.PRESETS[l.body_n], target = p.targets[0].g, rung = midi_hz(64)}
				score_attempt(&p.job)
				p.result = p.job.out
				r := p.result
				fmt.printfln("score %.0f  parts %v  diffs %v  f0 %.0f me F %v want F %v ok %v", r.score, r.parts, r.diff, r.f0, r.me_f, r.want_f, r.ok)
				for i in 0 ..< r.n_hints do fmt.println("  hint:", hint_text(&r, i))
				l.page = .Practice
				if os.get_env("WAIT_ADAPT", context.temp_allocator) != "" {
					t0 := time.tick_now()
					draw(0.02)
					for p.adapting && time.tick_since(t0) < 300 * time.Second {draw(0.02); time.sleep(100 * time.Millisecond)}
					fmt.printfln("adapted in %v:", time.tick_since(t0))
					for rd in p.targets[0].rungs do fmt.printfln("  %s: jaw %.2f lips %.2f larynx %+.2f closure %.2f breath %.2f", midi_name(rd.midi), rd.g.jaw, rd.g.lip_open, rd.g.larynx, rd.g.adduction, rd.g.lung_pressure)
				}
			}
			if strings.has_prefix(a, "follow=") { 	// follow=SONG_DIR@SECONDS: follow the song there for half a second
				dir, _, secs := strings.partition(a[7:], "@")
				game_open(dir)
				for !game_ready(&app.game) do time.sleep(5 * time.Millisecond)
				app.screen = .Voice // opening a song goes to Sing
				follow_start(l, .Song)
				{
					t0 := time.tick_now()
					for !intrinsics.atomic_load(&sfit.mouth) && time.tick_since(t0) < 300 * time.Second do time.sleep(100 * time.Millisecond)
					fmt.printfln("song mouth fitted in %v: %d frames, %d pieces", time.tick_since(t0), len(sfit.keys), len(sfit.pieces))
				}
				t, _ := strconv.parse_f64(secs)
				for i in 0 ..< 30 {
					game_seek(f32(t + f64(i) * 0.02))
					draw(0.02)
					time.sleep(20 * time.Millisecond)
				}
				fmt.printfln("frames %d, position %d, speed %v, follow %v, frame %v", len(app.game.song.frames), audio.position(&app.audio), app.audio.speed, l.follow, app.game.song.frames[4950].forms)
				if len(args) > 3 && args[3] == "match" {
					match_start(l)
					for !intrinsics.atomic_load(&matcher.done) do time.sleep(200 * time.Millisecond)
					draw(0.02)
					fmt.println(l.msg)
				}
				if len(args) > 3 && args[3] == "take" {
					moment_start(l)
					for !intrinsics.atomic_load(&moment.done) do time.sleep(100 * time.Millisecond)
					draw(0.02)
					fmt.println(l.msg)
					fmt.printfln("dials: tongue %.2f height %.2f jaw %.2f lips %.2f round %.2f larynx %.2f | ta %.2f add %.2f false %.2f growl %.2f twang %.2f | breath %.2f pitch %.0f", l.g.tongue_pos, l.g.tongue_height, l.g.jaw, l.g.lip_open, l.g.lip_round, l.g.larynx, l.g.ta, l.g.adduction, l.g.false_folds, l.g.growl, l.g.twang, l.breath, l.pitch)
				}
				if os.get_env("WAIT_FOLDS", context.temp_allocator) != "" {
					t1 := time.tick_now()
					time.sleep(60 * time.Second)
					fmt.printfln("after %v of stage 2: %s", time.tick_since(t1), song_fit_status())
				}
				fmt.printfln("precomputed: %v  %s", l.follow_full, song_fit_status())
				fmt.printfln("following at %.2f s: heard %v, %.0f fits/s, fit err %.4f", t, l.follow_heard, l.follow_rate, fol.err)
			}
			if strings.has_prefix(a, "drag=") { // drag=X,Y,DX,DY: press at X,Y, move by DX,DY, let go (checks the controls)
				v: [4]i32
				for p, i in strings.split(a[5:], ",", context.temp_allocator) do if i < 4 {n, _ := strconv.parse_int(p); v[i] = i32(n)}
				before := l.g
				draw(0);draw(0) // microui learns the window's rect and the hovered container over a frame or two
				mu.input_mouse_move(&ui, v[0], v[1]);draw(0)
				mu.input_mouse_down(&ui, v[0], v[1], .LEFT);draw(0)
				for k in 1 ..= 4 {mu.input_mouse_move(&ui, v[0] + v[2] * i32(k) / 4, v[1] + v[3] * i32(k) / 4);draw(0)}
				mu.input_mouse_up(&ui, v[0] + v[2], v[1] + v[3], .LEFT);draw(0)
				for d in voice.VOWEL_DIALS do if voice.dial(&before, d)^ != voice.dial(&l.g, d)^ do fmt.printf("%v ", d.offset)
				fmt.printfln("\nscreen %v, practice recording %v", app.screen, l.prac.recording)
				fmt.printfln("before %v\nafter  %v", voice.dials_of(before), voice.dials_of(l.g))
				fmt.printfln("tip %.2f/%.2f place %.2f/%.2f velum %.2f/%.2f spread %.2f/%.2f pitch %.1f", before.tongue_tip, l.g.tongue_tip, before.tip_place, l.g.tip_place, before.velum, l.g.velum, before.lip_spread, l.g.lip_spread, l.pitch)
				fmt.printfln("ta %.2f/%.2f add %.2f/%.2f leak %.3f/%.3f false %.2f/%.2f twang %.2f/%.2f squeeze %.2f/%.2f", before.ta, l.g.ta, before.adduction, l.g.adduction, before.breath_gap, l.g.breath_gap, before.false_folds, l.g.false_folds, before.twang, l.g.twang, before.pharynx_squeeze, l.g.pharynx_squeeze)
				b := l.body
				fmt.printfln("formants %v -> %v", voice.formants(&b, &before), voice.formants(&b, &l.g))
			}
			for name, t in voice.TECHNIQUE_NAMES do if name[:3] == a[:3] do voice.apply(&l.g, t)
		}
		l.breath = max(l.breath, l.g.lung_pressure)
		l.sounding = true
		lab_send(l)
		buf: [480]f32
		for _ in 0 ..< 60 do lab_synth(l, buf[:])
		{
			rms: f64
			for x in l.out_ring do rms += f64(x * x)
			fmt.printfln("output rms %.4f, folds at %.0f Hz, glottal area now %.1f mm²", math.sqrt(rms / len(l.out_ring)), l.v.folds.f0, l.glot_ring[(l.ring_w - 1) % len(l.glot_ring)])
		}
	case "session": // session [WAV] [ref=SONG_DIR] [note=N]: a recording fed through the mic path and kept; nothing is saved
		app.screen = .Session
		studio_open()
		st := studio
		clear(&st.takes);clear(&st.audio)
		st.sel, st.note = -1, -1
		for a in args[1:] {
			if strings.has_prefix(a, "ref=") {
				studio_ref(st, Entry{a[4:], a[4:]})
				for !intrinsics.atomic_load(&st.ref.ready) do time.sleep(20 * time.Millisecond)
				studio_ref_poll(st)
				fmt.println("reference notes:", len(st.ref_notes))
			} else if strings.has_prefix(a, "note=") {
				st.note, _ = strconv.parse_int(a[5:])
				studio_match(st)
			} else if strings.has_prefix(a, "keep=") {
				st.keep, _ = strconv.parse_int(a[5:])
			} else if strings.has_prefix(a, "view=") {
				v, _ := strconv.parse_int(a[5:])
				st.view = type_of(st.view)(v)
			} else if strings.has_prefix(a, "drill=") {
				v, _ := strconv.parse_int(a[6:])
				st.drill = Drill_Kind(v)
			} else if strings.has_prefix(a, "target=") {
				st.target, _ = strconv.parse_int(a[7:])
			} else if a == "play" { 	// builds them, you, you with their balance; says how loud each third came out
				studio_play(st, .Three)
				fmt.printfln("side by side: %.1f s, playing %v", f32(len(st.play.buf)) / dsp.SR, st.playing)
				studio_stop(st)
			} else {
				data, _ := os.read_entire_file(a, context.allocator)
				pcm := slice.reinterpret([]i16, data[44:])
				hop: [dsp.HOP]f32
				for i := 0; i + dsp.HOP <= len(pcm); i += dsp.HOP {
					for k in 0 ..< dsp.HOP do hop[k] = f32(pcm[i + k]) / 32768
					hear(hop[:], -1)
				}
				studio_keep(st)
				if st.sel >= 0 do for n in st.takes[st.sel].notes do fmt.printfln("  %s %.2fs closure %.0f (arrives %.0f) full %.0f band %.0f clear %.0f rough %.0f%% sub %.0f lvl %.0f %s", midi_name(n.midi), n.secs, n.depth, n.early, n.full, n.band, n.clear, n.rough * 100, n.sub, n.level, rough_word(n))
				else do fmt.println("no take:", st.msg)
			}
		}
		if st.sel >= 0 && st.note >= 0 && st.ref_pick >= 0 do fmt.printfln("beside %s: their note at %d s, closure %.0f full %.0f", midi_name(st.takes[st.sel].notes[st.note].midi), st.ref_notes[st.ref_pick].a / 100, st.ref_notes[st.ref_pick].depth, st.ref_notes[st.ref_pick].full)
	case "train": // train [voice] [siren=WAV] [c=N:WAV ...]: a siren, or the contrast sounds, fed through the mic path
		app.screen = .Train
		train_open()
		t := train
		t.no_save = true
		clear(&t.log)
		t.profile = {}
		feed :: proc(path: string) {
			data, _ := os.read_entire_file(path, context.allocator)
			pcm := slice.reinterpret([]i16, data[44:])
			hop: [dsp.HOP]f32
			for i := 0; i + dsp.HOP <= len(pcm); i += dsp.HOP {
				for k in 0 ..< dsp.HOP do hop[k] = f32(pcm[i + k]) / 32768
				hear(hop[:], -1)
			}
		}
		if os.get_env("REMEASURE", context.temp_allocator) != "" do for notes_catch_up(t) {}
		else do t.notes.redo = len(t.notes.takes)
		if os.get_env("REMEASURE", context.temp_allocator) != "" do for k in t.notes.takes {
			fmt.printfln("%s sung %+.2f wander %.0fc lvl %.1f clear %.1f ring %.1f h1 %.1f F1 %.0f F2 %.0f vib %v %.1f/%.0f share %.2f %s", midi_name(k.midi), k.sung - f32(k.midi), k.steady, k.level, k.clear, k.ring, k.h1, k.f1, k.f2, k.vib_ok, k.vib_rate, k.vib_extent, k.vib_share, k.vowel)
		}
		if os.get_env("REMEASURE", context.temp_allocator) == "" do clear(&t.notes.takes)
		else {
			t.notes.loud = 0
			t.notes.low, t.notes.high, t.notes.note = 41, 72, 62
		}
		t.page = os.get_env("REMEASURE", context.temp_allocator) == "" ? .Siren : .Notes
		if os.get_env("REMEASURE", context.temp_allocator) == "vowels" do t.page = .Vowels
		for a in args[1:] {
			if a == "voice" do t.page = .Voice
			if a == "auto" do t.notes.auto, t.notes.per = true, 1
			if a == "vowels" do t.page = .Vowels
			if strings.has_prefix(a, "warm") { 	// warm or warm=WAV: the warm-up, with a recording fed through the mic path
				t.page = .Warm
				warm_load(t)
				clear(&t.warm.log)
				if len(a) > 5 {
					if top, ok := strconv.parse_int(os.get_env("WARM_TOP", context.temp_allocator)); ok do t.warm.first = top
					warm_go(t)
					feed(a[5:])
					fmt.printfln("round %d, top %s, %d notes, phase %v, trace %d", t.warm.round + 1, midi_name(t.warm.top), t.warm.n, t.warm.phase, len(t.warm.trace))
				}
			}
			if strings.has_prefix(a, "breath=") { 	// breath=MIDI:SOUND:WAV: a hold fed through the mic path
				parts := strings.split(a[7:], ":", context.temp_allocator)
				t.page = .Breath
				breath_load(t)
				clear(&t.breath.takes)
				t.notes.note, _ = strconv.parse_int(parts[0])
				t.breath.sound, _ = strconv.parse_int(parts[1])
				breath_go(t)
				feed(parts[2])
				hop: [dsp.HOP]f32
				for _ in 0 ..< 60 do hear(hop[:], -1)
				if nn := len(t.breath.takes); nn > 0 do fmt.printfln("%v", t.breath.takes[nn - 1])
				else do fmt.println("no take:", t.msg)
			}
			if strings.has_prefix(a, "shape=") { 	// shape=WAV [f2=HZ] [tilt=DB] [out=WAV]: sustain it, move F2, write 3 s of the result
				t.page = .Shape
				ok := shape_load(t, a[6:], "check", 0)
				sh := &t.shape
				fmt.printfln("loaded %v: %d frames, note %s, f0 %.1f, resonances %.0f %.0f %.0f", ok, len(sh.frames), midi_name(sh.note), sh.f0, sh.old[0], sh.old[1], sh.old[2])
				fmt.printfln("as sung: forward %.1f dB, upper %.1f dB", shape_share(sh, 1400, 2100), shape_share(sh, 2100, 4000))
			}
			if strings.has_prefix(a, "f2=") {v, _ := strconv.parse_f32(a[3:]); t.shape.new[1] = v}
			if strings.has_prefix(a, "tilt=") {v, _ := strconv.parse_f32(a[5:]); t.shape.tilt = v}
			if strings.has_prefix(a, "match=") {v, _ := strconv.parse_f32(a[6:]); t.shape.match = v}
			if a == "his" do t.shape.play_his = true
			if a == "mine" do t.shape.play_his = false
			if strings.has_prefix(a, "out=") {
				sh := &t.shape
				fmt.printfln("changed: forward %.1f dB, upper %.1f dB", shape_share(sh, 1400, 2100), shape_share(sh, 2100, 4000))
				y := make([]f32, 3 * dsp.SR)
				for i := 0; i < len(y); i += 480 do shape_synth(sh, y[i:][:480])
				take_write(a[4:], y)
			}
			if strings.has_prefix(a, "find=") { 	// find=MIDI:WAV: the live band meter while that plays into the mic
				num, _, wav := strings.partition(a[5:], ":")
				t.page = .Find
				t.notes.note, _ = strconv.parse_int(num)
				feed(wav)
				fmt.printfln("band now %.1f dB, best lately %.1f dB", t.find.now, t.find.best)
			}
			if strings.has_prefix(a, "v=") do t.notes.vowel, _ = strconv.parse_int(a[2:])
			if strings.has_prefix(a, "n=") { 	// n=MIDI:WAV: an attempt at that note
				num, _, wav := strings.partition(a[2:], ":")
				t.page = .Notes
				t.notes.note, _ = strconv.parse_int(num)
				notes_go(t, false)
				feed(wav)
				hop: [dsp.HOP]f32
				for _ in 0 ..< 60 do hear(hop[:], -1)
				if nn := len(t.notes.takes); nn > 0 {
					k := t.notes.takes[nn - 1]
					fmt.printfln("%s %s: sung %+.2f, %.1f s, %d harmonics, recording %.2f s; now on %s, next in %.1f s, auto %v", midi_name(k.midi), k.vowel, k.sung - f32(k.midi), k.secs, k.n_harm, f32(len(t.x)) / dsp.SR, midi_name(t.notes.note), t.notes.next_in, t.notes.auto)
				}
				else do fmt.println(t.msg)
			}
			if strings.has_prefix(a, "c=") {
				n, _ := strconv.parse_int(a[2:3])
				train_rec(n)
				t.wait = 0
				feed(a[4:])
				train_stop_rec()
				sm := t.profile.samples[n]
				fmt.printfln("%s: %s  med %v  sd %v  vibrato %v %.1f Hz %.0f cents", CONTRAST_NAMES[Contrast(n)], midi_name(int(sm.midi + 0.5)), sm.med, sm.sd, sm.vib_ok, sm.vib_rate, sm.vib_extent)
			}
			if strings.has_prefix(a, "siren=") {
				train_rec(-1)
				feed(a[6:])
				train_stop_rec()
				fmt.println(t.rv.first_thing)
				for i in 0 ..< t.rv.n do fmt.println("  ", t.rv.findings[i])
				for b in t.rv.breaks do fmt.printfln("   break at %.2f s: %.1f -> %.1f %v %+.1f dB", f32(b.i) / 100, b.from, b.to, b.kind, b.db)
				if os.get_env("NOTES", context.temp_allocator) != "" do for note in 40 ..< 90 {
					acc: [Measure][dynamic]f32
					for k in t.tk do if k.voiced && int(math.round(k.midi)) == note do for m in Measure do append(&acc[m], k.m[m])
					if len(acc[.Clear]) < 8 do continue
					fmt.printfln("   %s  clear %.1f  cpp %.1f  ring %.1f  level %.1f", midi_name(note), median(acc[.Clear][:]), median(acc[.Cpp][:]), median(acc[.Ring][:]), median(acc[.Level][:]))
				}
			}
		}
		if os.get_env("DEMO", context.temp_allocator) != "" { 	// wait for the example and say how it reads
			t0 := time.tick_now()
			for !intrinsics.atomic_load(&t.demo_done) do time.sleep(50 * time.Millisecond)
			fmt.printfln("example ready in %v: %.1f s", time.tick_since(t0), f32(len(t.demo)) / dsp.SR)
			wav := fmt.tprintf("%s.demo.wav", path)
			take_write(wav, t.demo)
			take_load(t, wav)
			fmt.println(t.rv.first_thing)
			for i in 0 ..< t.rv.n do fmt.println("  ", t.rv.findings[i])
		}
		for h in HEARS do if d, ok := separation(&t.profile, h); ok do fmt.printfln("%s: %.1f spreads", h.label, d)
		if p := os.get_env("AT", context.temp_allocator); p != "" { 	// hover there
			draw(0);draw(0)
			xy := strings.split(p, ",", context.temp_allocator)
			mx, _ := strconv.parse_int(xy[0])
			my, _ := strconv.parse_int(xy[1])
			mu.input_mouse_move(&ui, i32(mx), i32(my))
		}
	case "word": drill_check(args)
	case "phrase": // phrase SONG_DIR WORD [TAKE_FROM_WORD]: model the word's block, show it on the Voice screen scrubbed halfway
		game_open(args[1])
		for !game_ready(&app.game) do time.sleep(5 * time.Millisecond)
		n, _ := strconv.parse_int(args[2])
		drill_open(n)
		d := &app.drill
		phrase_start(d, nil, app.game.song.words[n].text)
		t0 := time.tick_now()
		for !intrinsics.atomic_load(&phrase_job.done) do time.sleep(200 * time.Millisecond)
		fmt.printfln("modelled %q in %v", app.game.song.words[n].text, time.tick_since(t0))
		phrase_poll()
		l := lab
		for lb in phrase_job.labels[0] do fmt.printf("%.2f:%s%s ", lb.t, lb.sym, lb.rough == 2 ? "(growl)" : lb.rough == 1 ? "(rasp)" : "")
		fmt.println()
		draw(0)
		scrub_to(l, voice.length(&l.track) * 0.6)
		l.sounding = true
		lab_send(l)
		buf: [480]f32
		for _ in 0 ..< 60 do lab_synth(l, buf[:])
		if len(args) > 3 { 	// check an edit: turn the jaw knob while scrubbed
			before, _ := voice.at(&l.track, l.scrub_t)
			l.g.jaw += 0.3
			scrub_edit(l)
			after, _ := voice.at(&l.track, l.scrub_t)
			far, _ := voice.at(&l.track, l.scrub_t + 0.3)
			fmt.printfln("edit: jaw at the scrub %.2f -> %.2f; 0.3 s away %.2f", before.jaw, after.jaw, far.jaw)
		}
	case "hold": hold_check(args)
	case:
		x := make([]f32, 14 * dsp.SR)
		if mode == "low" do dsp.vowel(x, proc(t: f64) -> f32 {return 147 * f32(math.pow(2, 0.03 * math.sin(t * 34) / 2))}, {650, 1100, 2600, 3300})
		else do dsp.vowel(x, proc(t: f64) -> f32 {
			step := math.floor(t / 2)
			return 262 * f32(math.pow(2, (step * 2 + 0.3 * math.sin(t * 34)) / 12))
		}, {519, 831, 2500, 3300})
		for i := 0; i + dsp.HOP <= len(x); i += dsp.HOP {
			hear(x[i:][:dsp.HOP], -1)
			if i / dsp.HOP == 500 do capture(l)
		}
		l.set.follow = mode != "low"
	}
	for _ in 0 ..< 3 do draw(0)
	s := sdl.RenderReadPixels(g.r, nil)
	if s == nil || !sdl.SaveBMP(s, strings.clone_to_cstring(path)) do fmt.eprintln("No picture:", sdl.GetError())
}

