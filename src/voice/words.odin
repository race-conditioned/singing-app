package voice

import "core:math"
import "core:os"
import "core:strings"
import "core:unicode"

// Words to phonemes, with the CMU Pronouncing Dictionary (BSD licence; /data/singing_tool/models/cmudict).

DICT_PATH :: "/data/singing_tool/models/cmudict/cmudict.dict"

dict: map[string]string // word -> "HH ER1 D"; the first pronunciation listed

load_dict :: proc(path := DICT_PATH) -> bool {
	if len(dict) > 0 do return true
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return false
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		sp := strings.index_byte(line, ' ')
		if sp <= 0 do continue
		word := line[:sp]
		if strings.contains_rune(word, '(') do continue // alternate pronunciations
		pron := line[sp + 1:]
		if hash := strings.index(pron, " #"); hash >= 0 do pron = pron[:hash] // comments
		dict[word] = pron
	}
	return len(dict) > 0
}

// phonemes: the text as phonemes, with "_" for a pause at punctuation. Unknown words are returned too.
phonemes :: proc(text: string, allocator := context.temp_allocator) -> (out: [dynamic]string, unknown: [dynamic]string) {
	out = make([dynamic]string, allocator)
	unknown = make([dynamic]string, allocator)
	load_dict()
	word := strings.builder_make(allocator)
	flush :: proc(word: ^strings.Builder, out, unknown: ^[dynamic]string) {
		w := strings.to_string(word^)
		if len(w) == 0 do return
		if pron, ok := dict[w]; ok {
			for p in strings.split(pron, " ", context.temp_allocator) do append(out, p)
		} else do append(unknown, strings.clone(w, context.temp_allocator))
		strings.builder_reset(word)
	}
	for r in text {
		switch {
		case unicode.is_letter(r) || r == '\'':
			strings.write_rune(&word, unicode.to_lower(r))
		case r == ',' || r == '.' || r == ';' || r == '?' || r == '!' || r == '\n':
			flush(&word, &out, &unknown)
			if len(out) > 0 && out[len(out) - 1] != "_" do append(&out, "_")
		case:
			flush(&word, &out, &unknown)
		}
	}
	flush(&word, &out, &unknown)
	return
}

// note_hz: "E4", "F#3", "Bb4" to Hz; 0 if it isn't a note.
note_hz :: proc(s: string) -> f64 {
	if len(s) < 2 do return 0
	base: int
	switch unicode.to_upper(rune(s[0])) {
	case 'C': base = 0
	case 'D': base = 2
	case 'E': base = 4
	case 'F': base = 5
	case 'G': base = 7
	case 'A': base = 9
	case 'B': base = 11
	case: return 0
	}
	i := 1
	if s[i] == '#' {base += 1; i += 1} else if s[i] == 'b' {base -= 1; i += 1}
	if i >= len(s) do return 0
	octave := int(s[i] - '0')
	if s[i] == '-' || octave < 0 || octave > 9 do return 0
	midi := 12 * (octave + 1) + base
	return 440 * math.pow(2, f64(midi - 69) / 12)
}
