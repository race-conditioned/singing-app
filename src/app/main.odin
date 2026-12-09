// singing_tool
// singing_tool --shot out.bmp [low | songs [LINK] | sing SONG_DIR [CENTS] |
//     word SONG_DIR WORD [SUNG_WORD [mouth]] | hold SONG_DIR WORD SOUND | voice [PAGE] [TECHNIQUE...] | voice words TEXT [NOTES]]
//     headless: draws a synthetic voice, the song list, a song sung by its own singer (CENTS sharp), or a word practised
//     with the singer's own voice (singing SUNG_WORD instead), and saves a picture. Run with SDL_VIDEO_DRIVER=offscreen.
// singing_tool --singer NAME SONG_ID [SONG_ID ...]
//     measures a reference singer's imported songs for the Find page (see singers.odin).
package app

import "../audio"
import "../dsp"
import "core:encoding/json"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:os"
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
	if len(os.args) > 1 && os.args[1] == "--singer" { 	// measure a reference singer's songs; no window
		singer_command(os.args[2:])
		return
	}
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
	session_open()

	last := time.tick_now()
	for {
		e: sdl.Event
		for sdl.PollEvent(&e) {
			if e.type == .QUIT do return
			if e.type == .KEY_DOWN && !e.key.repeat && ui.focus_id == 0 {
				switch e.key.key {
				case sdl.K_SPACE:
					if app.screen == .Live do l.frozen = !l.frozen
					if app.screen == .Session do session_keep(session)
					if app.screen == .Sing do play_pause()
					if app.screen == .Word do drill_go(&app.drill)
					if app.screen == .Train && train.page == .Siren do train_toggle_rec()
					if app.screen == .Train && train.page == .Notes do notes_go(train)
					if app.screen == .Train && train.page == .Find do find_keep(train)
					if app.screen == .Train && train.page == .Whisper do whisper_keep(train)
					if app.screen == .Train && train.page == .Ear do ear_play(train, .Both)
					if app.screen == .Train && train.page == .Shape do shape_toggle(train)
					if app.screen == .Train && train.page == .Breath do breath_go(train)
					if app.screen == .Train && train.page == .Warm do warm_go(train)
				case sdl.K_1:
					if app.screen == .Train && train.page == .Ear do ear_play(train, .Original)
				case sdl.K_2:
					if app.screen == .Train && train.page == .Ear do ear_play(train, .Changed)
				case sdl.K_RETURN:
					if app.screen == .Train && train.page == .Whisper do whisper_tone(train)
					if app.screen == .Train && train.page == .Ear do ear_next(train)
				case sdl.K_LEFT:
					if app.screen == .Train && train.page == .Whisper do whisper_set(&train.whisper, train.whisper.target - 1)
					if app.screen == .Train && (train.page == .Notes || train.page == .Find || train.page == .Breath && !train.breath.armed) && !train.recording do train.notes.note = max(train.notes.note - train.notes.step, train.notes.low)
					if app.screen == .Sing do game_seek(f32(audio.position(&app.audio)) / dsp.SR - 5)
				case sdl.K_RIGHT:
					if app.screen == .Train && train.page == .Whisper do whisper_set(&train.whisper, train.whisper.target + 1)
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
	find_playback(hop) // a take playing on the Find page is read in place of the microphone
	live_feed(&app.live, hop)
	practice_hear(hop)
	train_hear(hop)
	session_hear(hop)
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
				if s == .Session do session_open()
				else do session_close()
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
		case .Session: session_draw(session, dt)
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
