package app

// microui glue: input, style and drawing.

import "core:strings"
import mu "vendor:microui"
import sdl "vendor:sdl3"

UI_SIZE :: 14

ui: mu.Context

ui_init :: proc() {
	mu.init(&ui, proc(_: rawptr, s: string) -> bool {
		return sdl.SetClipboardText(strings.clone_to_cstring(s, context.temp_allocator))
	}, proc(_: rawptr) -> (string, bool) {
		c := sdl.GetClipboardText()
		defer sdl.free(c)
		return strings.trim_space(strings.clone_from_cstring(cstring(c), context.temp_allocator)), c != nil
	})
	ui.text_width = proc(_: mu.Font, s: string) -> i32 {return i32(text_width(s, UI_SIZE) + 0.5)}
	ui.text_height = proc(_: mu.Font) -> i32 {return UI_SIZE + 4}
	c := &ui.style.colors
	c[.TEXT] = {237, 232, 219, 255}
	c[.BORDER] = {52, 63, 90, 255}
	c[.BUTTON] = {31, 40, 62, 255}
	c[.BUTTON_HOVER] = {43, 55, 84, 255}
	c[.BUTTON_FOCUS] = {58, 72, 106, 255}
	c[.BASE] = {25, 32, 50, 255}
	c[.BASE_HOVER] = {34, 43, 66, 255}
	c[.BASE_FOCUS] = {43, 55, 84, 255}
}

ui_event :: proc(e: ^sdl.Event) {
	// window coordinates to ours
	k := sdl.GetWindowPixelDensity(g.window) / max(g.scale, 1)
	button :: proc(b: u8) -> (mu.Mouse, bool) {
		switch b {
		case sdl.BUTTON_LEFT: return .LEFT, true
		case sdl.BUTTON_RIGHT: return .RIGHT, true
		}
		return .LEFT, false
	}
	key :: proc(k: sdl.Keycode) -> (mu.Key, bool) {
		switch k {
		case sdl.K_LSHIFT, sdl.K_RSHIFT: return .SHIFT, true
		case sdl.K_LCTRL, sdl.K_RCTRL: return .CTRL, true
		case sdl.K_BACKSPACE: return .BACKSPACE, true
		case sdl.K_DELETE: return .DELETE, true
		case sdl.K_RETURN, sdl.K_KP_ENTER: return .RETURN, true
		case sdl.K_LEFT: return .LEFT, true
		case sdl.K_RIGHT: return .RIGHT, true
		case sdl.K_HOME: return .HOME, true
		case sdl.K_END: return .END, true
		case sdl.K_A: return .A, true
		case sdl.K_X: return .X, true
		case sdl.K_C: return .C, true
		case sdl.K_V: return .V, true
		}
		return .SHIFT, false
	}
	#partial switch e.type {
	case .MOUSE_MOTION: mu.input_mouse_move(&ui, i32(e.motion.x * k), i32(e.motion.y * k))
	case .MOUSE_BUTTON_DOWN: if b, ok := button(e.button.button); ok do mu.input_mouse_down(&ui, i32(e.button.x * k), i32(e.button.y * k), b)
	case .MOUSE_BUTTON_UP: if b, ok := button(e.button.button); ok do mu.input_mouse_up(&ui, i32(e.button.x * k), i32(e.button.y * k), b)
	case .MOUSE_WHEEL: mu.input_scroll(&ui, 0, i32(e.wheel.y * -30))
	case .TEXT_INPUT: mu.input_text(&ui, string(e.text.text))
	case .KEY_DOWN: if v, ok := key(e.key.key); ok do mu.input_key_down(&ui, v)
	case .KEY_UP: if v, ok := key(e.key.key); ok do mu.input_key_up(&ui, v)
	}
}

ui_draw :: proc() {
	col :: proc(c: mu.Color) -> Color {return {f32(c.r), f32(c.g), f32(c.b), f32(c.a)} / 255}
	rect :: proc(r: mu.Rect) -> Rect {return {f32(r.x), f32(r.y), f32(r.w), f32(r.h)}}
	cmd: ^mu.Command
	for v in mu.next_command_iterator(&ui, &cmd) {
		#partial switch c in v {
		case ^mu.Command_Clip: if c.rect.w > 100000 do unclip(); else do clip(rect(c.rect))
		case ^mu.Command_Rect: fill(rect(c.rect), col(c.color))
		case ^mu.Command_Text: text(c.str, f32(c.pos.x), f32(c.pos.y) + UI_SIZE / 2 + 2, UI_SIZE, col(c.color))
		case ^mu.Command_Icon:
			r := rect(c.rect)
			m := Vec{r.x + r.w / 2, r.y + r.h / 2}
			if c.id == .CHECK {
				line(m + {-5, 0}, m + {-1, 4}, 2, AMBER)
				line(m + {-1, 4}, m + {5, -4}, 2, AMBER)
			}
		}
	}
	unclip()
}

// at places the next widget.
at :: proc(x, y, w, h: f32) {
	mu.layout_set_next(&ui, {i32(x), i32(y), i32(w), i32(h)}, false)
}

// button: lit while `on`.
button :: proc(label: string, on := false) -> bool {
	old := ui.style.colors
	if on {
		ui.style.colors[.BUTTON] = {226, 168, 60, 255}
		ui.style.colors[.BUTTON_HOVER] = {238, 188, 92, 255}
		ui.style.colors[.BUTTON_FOCUS] = {238, 188, 92, 255}
		ui.style.colors[.TEXT] = {20, 16, 0, 255}
	}
	hit := .SUBMIT in mu.button(&ui, label)
	ui.style.colors = old
	return hit
}
