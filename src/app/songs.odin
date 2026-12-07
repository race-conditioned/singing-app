package app

// The song list, and importing new ones (tools/import.py does the work).

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import mu "vendor:microui"

IMPORTER :: #directory + "../../tools/import.py"

Entry :: struct {dir, title: string}

Songs :: struct {
	data:        string, // where songs live
	list:        [dynamic]Entry,
	url:         [512]u8,
	url_len:     int,
	vocals_only: bool,
	importing:   bool,
	process:     os.Process,
	msg:         string,
}

songs_init :: proc(s: ^Songs) {
	s.data = os.get_env("SINGING_TOOL_DATA", context.allocator)
	if s.data == "" do s.data = "/data/singing_tool"
	songs_scan(s)
}

songs_scan :: proc(s: ^Songs) {
	for e in s.list {
		delete(e.dir)
		delete(e.title)
	}
	clear(&s.list)
	dirs, err := os.read_all_directory_by_path(fmt.tprintf("%s/songs", s.data), context.temp_allocator)
	if err != nil do return
	for d in dirs {
		title, terr := os.read_entire_file(fmt.tprintf("%s/title.txt", d.fullpath), context.allocator)
		if terr == nil do append(&s.list, Entry{strings.clone(d.fullpath), string(title)})
	}
	slice.sort_by(s.list[:], proc(a, b: Entry) -> bool {return a.title < b.title})
}

import_start :: proc(s: ^Songs) {
	url := strings.trim_space(string(s.url[:s.url_len]))
	if url == "" || s.importing do return
	out, oerr := os.create(fmt.tprintf("%s/import.log", s.data))
	errs, eerr := os.create(fmt.tprintf("%s/import.err", s.data))
	if oerr != nil || eerr != nil {
		say(s, fmt.tprintf("Can't write to %s", s.data))
		return
	}
	defer os.close(out)
	defer os.close(errs)
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, fmt.tprintf("%s/venv/bin/python", s.data), IMPORTER)
	if s.vocals_only do append(&cmd, "--vocals-only")
	append(&cmd, "--", url)
	p, err := os.process_start({command = cmd[:], stdout = out, stderr = errs})
	if err != nil {
		say(s, "Couldn't start the importer. Run tools/setup.sh first.")
		return
	}
	s.process, s.importing = p, true
}

import_poll :: proc(s: ^Songs) {
	if !s.importing do return
	say(s, last_line(fmt.tprintf("%s/import.log", s.data)))
	state, err := os.process_wait(s.process, 0)
	if err != nil || !state.exited do return
	s.importing = false
	if state.exit_code == 0 {
		say(s, "")
		s.url_len = 0
		songs_scan(s)
	} else do say(s, last_line(fmt.tprintf("%s/import.err", s.data)))
}

say :: proc(s: ^Songs, m: string) {
	delete(s.msg)
	s.msg = strings.clone(m)
}

last_line :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	t := strings.trim_space(string(data))
	return t[strings.last_index_byte(t, '\n') + 1:]
}

songs_draw :: proc(s: ^Songs) {
	text("Add a song", P, 76, 20, INK)
	text("Paste a YouTube link, or the path of an audio file", P, 102, 13, DIM)
	at(P, 118, g.w - 2 * P - 340, 32)
	enter := .SUBMIT in mu.textbox(&ui, s.url[:], &s.url_len)
	at(g.w - P - 330, 118, 210, 32)
	mu.checkbox(&ui, "Already vocals only", &s.vocals_only)
	at(g.w - P - 110, 118, 110, 32)
	if (button("Importing…" if s.importing else "Import", s.importing) || enter) do import_start(s)
	text(s.msg, P, 168, 13, AMBER if s.importing else FCOL[0])

	text("Songs", P, 210, 20, INK)
	if len(s.list) == 0 do text("None yet", P, 240, 14, DIM)
	for e, i in s.list {
		y := 230 + f32(i) * 42
		if y > g.h - 40 do break
		at(P, y, g.w - 2 * P, 36)
		if button(e.title) do game_open(e.dir)
	}
}
