package song

import "../dsp"
import "core:math"

// A word is several sounds ("o-ver-drive"). Each is found in the singer's version, then in mine, and compared on its own:
// nobody's syllables fall at exactly the same moments.

Sound :: struct {first, last: int} // frames, last excluded

// find_sounds splits a stretch of singing at silences, consonants and dips in loudness.
find_sounds :: proc(frames: []dsp.Frame, allocator := context.allocator) -> []Sound {
	SHORTEST :: 10
	DIP :: 6 // dB
	peak: f32 = -200
	for f in frames do if f.voiced do peak = max(peak, f.level)
	out := make([dynamic]Sound, allocator)
	longest: Sound
	for i := 0; i < len(frames); {
		on :: proc(f: dsp.Frame, peak: f32) -> bool {return f.voiced && f.level > peak - 20}
		if !on(frames[i], peak) {
			i += 1
			continue
		}
		end := i
		for end < len(frames) && (on(frames[end], peak) || end + 2 < len(frames) && on(frames[end + 2], peak)) do end += 1
		// within the run, cut where it dips and comes back
		first := i
		high, low: f32 = -200, 200
		at := i
		for k in i ..< end {
			v: f32 // smoothed, so vibrato doesn't cut a note up
			near := frames[max(k - 4, i):min(k + 5, end)]
			for f in near do v += f.level / f32(len(near))
			if v > high && low > high - DIP do high = v
			if v < low && k > first do low, at = v, k
			if v > low + DIP && high > low + DIP && at - first >= SHORTEST && end - at >= SHORTEST {
				append(&out, Sound{first, at})
				first, high, low = at, v, 200
			}
		}
		if end - first >= SHORTEST do append(&out, Sound{first, end})
		if end - i > longest.last - longest.first do longest = {i, end}
		i = end
	}
	if len(out) == 0 && longest.last - longest.first >= 5 do append(&out, longest)
	return out[:]
}

// find_in finds the singer's sounds in my take, by lining the two up (dynamic time warping).
// Each comes with its track laid on the singer's: point for point, the moment of mine that matches theirs, so my "v" is
// compared with their "v" even if I hold the vowel longer.
Found :: struct {
	at:    Sound,
	track: Track,
}

find_in :: proc(theirs: []dsp.Frame, sounds: []Sound, mine: []dsp.Frame, allocator := context.allocator) -> []Found {
	out := make([]Found, len(sounds), allocator)
	if len(sounds) == 0 do return out
	trim :: proc(f: []dsp.Frame) -> (first, last: int, peak: f32) {
		peak = -200
		for v in f do if v.voiced do peak = max(peak, v.level)
		first = -1
		for v, i in f do if v.voiced && v.level > peak - 20 {
			if first < 0 do first = i
			last = i + 1
		}
		return
	}
	a0, a1 := sounds[0].first, sounds[len(sounds) - 1].last
	_, _, pa := trim(theirs[a0:a1])
	b0, b1, pb := trim(mine)
	if b0 < 0 do return out
	n, m := a1 - a0, b1 - b0

	cost :: proc(a, b: dsp.Frame, pa, pb: f32) -> f32 {
		c := min(abs((a.level - pa) - (b.level - pb)) / 12, 1)
		if a.voiced != b.voiced do return c + 1.5
		if !a.voiced do return c
		c += min(abs(midi(a.f0) - midi(b.f0)) / 3, 1) * 0.7
		c += min(abs(math.ln(a.forms[0] / b.forms[0])) / 0.5, 1)
		c += min(abs(math.ln(a.forms[1] / b.forms[1])) / 0.5, 1)
		return c
	}
	SKEW :: 0.15 // a little dearer than keeping pace
	SKIP :: 0.5 // a frame, to leave out something extra I sang before or after
	d := make([]f32, n * m)
	defer delete(d)
	from := make([]u8, n * m) // 0 both moved on, 1 only theirs, 2 only mine
	defer delete(from)
	for i in 0 ..< n do for j in 0 ..< m {
		c := cost(theirs[a0 + i], mine[b0 + j], pa, pb)
		best, how := max(f32), u8(0)
		if i == 0 do best = f32(j) * SKIP
		if i > 0 && j > 0 do best = d[(i - 1) * m + j - 1]
		if i > 0 && d[(i - 1) * m + j] + SKEW < best do best, how = d[(i - 1) * m + j] + SKEW, 1
		if j > 0 && d[i * m + j - 1] + SKEW < best do best, how = d[i * m + j - 1] + SKEW, 2
		d[i * m + j], from[i * m + j] = best + c, how
	}
	// lo, hi: the frames of mine that match each of theirs
	lo, hi := make([]int, n), make([]int, n)
	defer delete(lo)
	defer delete(hi)
	for &v in hi do v = -1
	end := m - 1
	for j in 0 ..< m do if d[(n - 1) * m + j] + f32(m - 1 - j) * SKIP < d[(n - 1) * m + end] + f32(m - 1 - end) * SKIP do end = j
	for i, j := n - 1, end; i >= 0 && j >= 0; {
		if hi[i] < 0 do hi[i] = j
		lo[i] = j
		how := from[i * m + j]
		if i == 0 && how == 0 do break
		if how != 2 do i -= 1
		if how != 1 do j -= 1
	}
	for s, k in sounds {
		at := Sound{b0 + hi[s.first - a0], b0 + lo[s.last - 1 - a0] + 1}
		out[k].at = at
		first, last, _ := span(theirs[s.first:s.last])
		if at.last - at.first < 5 || last - first < 4 do continue
		t := &out[k].track
		t.seconds = f32(at.last - at.first) / 100
		for &p, i in t.points {
			r := s.first - a0 + first + int(math.round(f32(i) * f32(last - first) / (POINTS - 1)))
			n: f32
			for j in max(lo[r] - 1, 0) ..= min(hi[r] + 1, m - 1) {
				f := mine[b0 + j]
				if !f.voiced || f.forms[0] <= 0 do continue
				p.midi += midi(f.f0)
				p.forms += f.forms
				p.harm += f.harm
				p.ring += f.ring
				n += 1
			}
			if n > 0 do p = {true, p.midi / n, p.forms / n, p.harm / n, p.ring / n}
		}
	}
	return out
}
