// A reference song: its audio, the singer's analysis every 10 ms, and the notes to sing.
package song

import "../dsp"
import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:thread"

// An analysis describes the sound about this many samples before the end of its window (YIN's centre plus the
// median's delay). Subtracted from the reference and the mic alike.
LAG :: 2304

Stereo :: [2]i16

Song :: struct {
	title:          string,
	vocal, backing: []Stereo, // backing is empty for vocals-only songs
	frames:         []dsp.Frame, // frame i is the sound at i * 10 ms
	notes:          []Note,
	words:          []Word, // empty if they weren't found
	slow:           [2]Slow, // 0.75 and 0.5, loaded when first wanted
	ready:          bool, // atomic: loaded and analysed
	failed:         bool,
	dir:            string,
	worker:         ^thread.Thread,
}

Note :: struct {
	first, last: int, // frames, last excluded
	midi:        f32,
}

Word :: struct {
	first, last: int, // frames, last excluded
	text:        string,
}

Slow :: struct {vocal, backing: []Stereo}

midi :: proc(f: f32) -> f32 {return 69 + 12 * math.log2(f / 440)}

// load returns at once; wait for `ready`.
load :: proc(dir: string) -> ^Song {
	s := new(Song)
	s.dir = strings.clone(dir)
	s.worker = thread.create_and_start_with_poly_data(s, load_now)
	return s
}

destroy :: proc(s: ^Song) {
	if s == nil do return
	thread.destroy(s.worker) // waits for it
	for v in s.slow {
		delete(v.vocal)
		delete(v.backing)
	}
	for w in s.words do delete(w.text)
	delete(s.words)
	delete(s.title);delete(s.vocal);delete(s.backing);delete(s.frames);delete(s.notes);delete(s.dir)
	free(s)
}

@(private)
pcm :: proc(dir, name: string) -> []Stereo {
	data, err := os.read_entire_file(fmt.tprintf("%s/%s", dir, name), context.allocator)
	return slice.reinterpret([]Stereo, data) if err == nil else nil
}

// slow: the song at 75 or 50% speed; nil if it was imported without.
slow :: proc(s: ^Song, percent: int) -> Slow {
	v := &s.slow[0 if percent == 75 else 1]
	if v.vocal == nil {
		v.vocal = pcm(s.dir, fmt.tprintf("vocal.%d.pcm", percent))
		v.backing = pcm(s.dir, fmt.tprintf("backing.%d.pcm", percent))
	}
	return v^
}

@(private)
load_now :: proc(s: ^Song) {
	defer intrinsics.atomic_store(&s.ready, true)
	title, _ := os.read_entire_file(fmt.tprintf("%s/title.txt", s.dir), context.allocator)
	s.title = string(title)
	s.vocal = pcm(s.dir, "vocal.pcm")
	s.backing = pcm(s.dir, "backing.pcm")
	if len(s.vocal) == 0 {
		s.failed = true
		return
	}
	s.frames = analyse(s.vocal)
	s.notes = find_notes(s.frames)
	text, _ := os.read_entire_file(fmt.tprintf("%s/words.txt", s.dir), context.temp_allocator)
	s.words = find_words(s.frames, string(text))
	free_all(context.temp_allocator)
}

analyse :: proc(pcm: []Stereo) -> []dsp.Frame {
	WORKERS :: 12
	WARM :: 10 // frames run first to fill the medians
	Job :: struct {
		pcm:      []Stereo,
		out:      []dsp.Frame,
		from, to: int,
	}
	out := make([]dsp.Frame, len(pcm) / dsp.HOP)
	jobs: [WORKERS]Job
	threads: [WORKERS]^thread.Thread
	for &j, i in jobs {
		j = {pcm, out, len(out) * i / WORKERS, len(out) * (i + 1) / WORKERS}
		threads[i] = thread.create_and_start_with_poly_data(&j, proc(j: ^Job) {
			a := new(dsp.Analyser)
			defer free(a)
			dsp.init(a)
			x: [dsp.FFT_N]f32
			for n in max(j.from - WARM, 0) ..< j.to {
				start := n * dsp.HOP + LAG - dsp.FFT_N
				for &v, i in x {
					k := start + i
					v = (f32(j.pcm[k][0]) + f32(j.pcm[k][1])) / 65536 if k >= 0 && k < len(j.pcm) else 0
				}
				f := dsp.analyse(a, x[:])
				if n >= j.from do j.out[n] = f
			}
		})
	}
	for t in threads do thread.destroy(t)
	return out
}

// find_gate: the level under which a frame is reverb or breath, not singing.
@(private)
find_gate :: proc(frames: []dsp.Frame) -> f32 {
	levels := make([]f32, len(frames))
	defer delete(levels)
	for f, i in frames do levels[i] = f.level
	slice.sort(levels)
	return levels[len(levels) * 95 / 100] - 35 if len(levels) > 0 else 0
}
@(private)
sung :: proc(f: dsp.Frame, gate: f32) -> bool {return f.voiced && f.level > gate}

// find_words reads words.txt and trims each word to where it's sung. The times in it are rough: a word's start is often
// stretched back over a silence, into the end of the word before.
find_words :: proc(frames: []dsp.Frame, text: string) -> []Word {
	GAP :: 20
	gate := find_gate(frames)
	words: [dynamic]Word
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		f := strings.split_n(line, "\t", 3, context.temp_allocator)
		if len(f) < 3 do continue
		from, ok1 := strconv.parse_f64(f[0])
		to, ok2 := strconv.parse_f64(f[1])
		if !ok1 || !ok2 do continue
		lo, hi := clamp(int(from * 100), 0, len(frames)), clamp(int(to * 100), 0, len(frames))
		// the last stretch of singing in it
		first, last := -1, -1
		for i := hi - 1; i >= lo; i -= 1 {
			if !sung(frames[i], gate) do continue
			if last < 0 do last = i + 1
			else if first - i > GAP && last - first >= 5 {
				// what's before the gap is the end of the previous word
				if n := len(words); n > 0 && words[n - 1].last >= lo - 5 do words[n - 1].last = i + 1
				break
			}
			first = i
		}
		// a scrap at the start, joined to the previous word and cut off by a consonant, is that word's tail
		if n := len(words); n > 0 && first >= 0 && first <= lo + 1 && words[n - 1].last >= lo - 1 {
			end := first
			for end < last && sung(frames[end], gate) do end += 1
			next := end
			for next < last && !sung(frames[next], gate) do next += 1
			if end - first <= 8 && next - end >= 5 && last - next >= 5 {
				words[n - 1].last = end
				first = next
			}
		}
		if last < 0 do first, last = lo, hi
		if last - first < 5 do first, last = max(lo, first - 5), min(len(frames), last + 5)
		append(&words, Word{first, last, strings.clone(f[2])})
	}
	shrink(&words)
	return words[:]
}

// find_notes splits the pitch into sustained notes. Vibrato stays one note; a step of more than 0.7 semitones, or a gap,
// starts another.
find_notes :: proc(frames: []dsp.Frame) -> []Note {
	SMOOTH :: 10 // frames each side: a little over one cycle of vibrato in all
	BREAK :: 5
	SHORTEST :: 12
	gate := find_gate(frames)
	notes: [dynamic]Note
	add :: proc(notes: ^[dynamic]Note, frames: []dsp.Frame, first, last: int) {
		if last - first < SHORTEST do return
		p := make([]f32, last - first)
		defer delete(p)
		for &v, i in p do v = midi(frames[first + i].f0)
		slice.sort(p)
		append(notes, Note{first, last, p[len(p) / 2]})
	}
	for i := 0; i < len(frames); {
		if !sung(frames[i], gate) {
			i += 1
			continue
		}
		end := i
		for end < len(frames) && sung(frames[end], gate) do end += 1

		first, away := i, 0
		sum: f32
		for k in i ..< end {
			w: [2 * SMOOTH + 1]f32
			n := 0
			for j in max(i, k - SMOOTH) ..< min(end, k + SMOOTH + 1) {
				w[n] = midi(frames[j].f0)
				n += 1
			}
			slice.sort(w[:n])
			p := w[n / 2]
			if count := k - first - away; count > 0 && abs(p - sum / f32(count)) > 0.7 {
				away += 1
				if away == BREAK {
					add(&notes, frames, first, k - BREAK + 1)
					first, away, sum = k - BREAK + 1, 0, p * BREAK
				}
			} else {
				sum += p * f32(away + 1) // frames that strayed and came back count too
				away = 0
			}
		}
		add(&notes, frames, first, end)
		i = end
	}
	shrink(&notes)
	return notes[:]
}
