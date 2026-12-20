package main

import "config"
import "gfx"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"
import "term"
import "vendor:glfw"

app_of :: proc "contextless" (w: glfw.WindowHandle) -> ^App {
	return (^App)(glfw.GetWindowUserPointer(w))
}

to_mods :: proc "contextless" (m: i32) -> (out: term.Mods) {
	if m & glfw.MOD_SHIFT != 0 do out += {.Shift}
	if m & glfw.MOD_ALT != 0 do out += {.Alt}
	if m & glfw.MOD_CONTROL != 0 do out += {.Ctrl}
	if m & glfw.MOD_SUPER != 0 do out += {.Super}
	return
}

map_key :: proc(key: i32) -> term.Key {
	switch key {
	case glfw.KEY_ENTER:
		return .Enter
	case glfw.KEY_TAB:
		return .Tab
	case glfw.KEY_BACKSPACE:
		return .Backspace
	case glfw.KEY_ESCAPE:
		return .Escape
	case glfw.KEY_UP:
		return .Up
	case glfw.KEY_DOWN:
		return .Down
	case glfw.KEY_RIGHT:
		return .Right
	case glfw.KEY_LEFT:
		return .Left
	case glfw.KEY_HOME:
		return .Home
	case glfw.KEY_END:
		return .End
	case glfw.KEY_INSERT:
		return .Insert
	case glfw.KEY_DELETE:
		return .Delete
	case glfw.KEY_PAGE_UP:
		return .Page_Up
	case glfw.KEY_PAGE_DOWN:
		return .Page_Down
	case glfw.KEY_F1 ..= glfw.KEY_F12:
		return term.Key(int(term.Key.F1) + int(key - glfw.KEY_F1))
	case glfw.KEY_KP_0 ..= glfw.KEY_KP_EQUAL:
		return term.Key(int(term.Key.KP_0) + int(key - glfw.KEY_KP_0))
	}
	return .None
}

// the character a key produces in the active layout, used for ctrl combos
key_char :: proc(key, scancode: i32) -> rune {
	name := glfw.GetKeyName(key, scancode)
	if len(name) > 0 {
		for r in name do return r
	}
	switch key {
	case glfw.KEY_SPACE:
		return ' '
	case glfw.KEY_A ..= glfw.KEY_Z:
		return 'a' + rune(key - glfw.KEY_A)
	case glfw.KEY_0 ..= glfw.KEY_9:
		return '0' + rune(key - glfw.KEY_0)
	}
	return 0
}

on_key :: proc "c" (w: glfw.WindowHandle, key, scancode, action, mods: i32) {
	app := app_of(w)
	context = app.ctx
	m := to_mods(mods)
	app.mods = m
	if key == glfw.KEY_LEFT_CONTROL || key == glfw.KEY_RIGHT_CONTROL do update_hover(app)
	if action == glfw.RELEASE do return
	if len(app.recap) > 0 {
		recap_close(app)
		app.skip_char = true
		return
	}
	if user_present(app) {
		app.skip_char = true
		return
	}
	app.skip_char = false
	if config.lookup_binding(&app.cfg, key, m) == .Palette {
		palette_toggle(app)
		app.skip_char = true
		return
	}
	if app.pal.open {
		palette_key(app, key, m)
		return
	}
	if app.ov.open && app.ov.cam_then != .None do cam_finish(app)
	if app.ov.open {
		overview_key(app, key, m)
		if !app.ov.renaming do app.skip_char = true
		return
	}
	if fp := focused(app); fp != nil && fp.searching && search_key(app, fp, key, m) {
		app.skip_char = true
		return
	}
	if handle_shortcut(app, key, m) {
		app.skip_char = true
		return
	}
	p := focused(app)
	if p == nil do return
	out := make([dynamic]u8, context.temp_allocator)
	if k := map_key(key); k != .None {
		term.encode_key(p.vt, k, m, &out)
	} else if .Ctrl in m {
		// ctrl combos produce no char event, encode them here
		if ch := key_char(key, scancode); ch != 0 {
			term.encode_char(ch, m - {.Shift}, &out)
			app.skip_char = true
		}
	}
	pane_input(app, p, out[:])
}

on_char :: proc "c" (w: glfw.WindowHandle, ch: rune) {
	app := app_of(w)
	context = app.ctx
	if app.skip_char {
		app.skip_char = false
		return
	}
	if app.pal.open {
		palette_char(app, ch)
		return
	}
	if app.ov.open {
		overview_char(app, ch)
		return
	}
	p := focused(app)
	if p == nil do return
	if p.searching {
		b, n := utf8.encode_rune(ch)
		append(&p.query, ..b[:n])
		restart_search(p)
		app.dirty = true
		return
	}
	out := make([dynamic]u8, context.temp_allocator)
	term.encode_char(ch, app.mods & {.Alt}, &out)
	pane_input(app, p, out[:])
}

// pixels per window unit: the content scale, or the buffer scale where the
// platform reports the content scale late (wayland before the surface enters an output)
window_scale :: proc(win: glfw.WindowHandle) -> f32 {
	sx, _ := glfw.GetWindowContentScale(win)
	ww, _ := glfw.GetWindowSize(win)
	fw, _ := glfw.GetFramebufferSize(win)
	return max(sx, f32(fw) / f32(max(ww, 1)), 1)
}

update_scale :: proc(app: ^App) {
	s := window_scale(app.win)
	if s == app.scale do return
	app.scale = s
	set_font_size(app, app.f.size)
}

on_resize :: proc "c" (w: glfw.WindowHandle, width, height: i32) {
	app := app_of(w)
	context = app.ctx
	update_scale(app)
	layout(app)
}

on_scale :: proc "c" (w: glfw.WindowHandle, sx, sy: f32) {
	app := app_of(w)
	context = app.ctx
	update_scale(app)
}

on_refresh :: proc "c" (w: glfw.WindowHandle) {
	app := app_of(w)
	context = app.ctx
	app.dirty = true
}

set_font_size :: proc(app: ^App, size: f32) {
	gfx.fonts_set_size(&app.f, size, app.scale)
	layout(app)
}

install_callbacks :: proc(app: ^App) {
	glfw.SetKeyCallback(app.win, on_key)
	glfw.SetCharCallback(app.win, on_char)
	glfw.SetFramebufferSizeCallback(app.win, on_resize)
	glfw.SetWindowContentScaleCallback(app.win, on_scale)
	glfw.SetWindowRefreshCallback(app.win, on_refresh)
	glfw.SetMouseButtonCallback(app.win, on_mouse_button)
	glfw.SetCursorPosCallback(app.win, on_cursor_pos)
	glfw.SetScrollCallback(app.win, on_scroll)
	glfw.SetWindowFocusCallback(app.win, on_focus)
}

handle_shortcut :: proc(app: ^App, key: i32, m: term.Mods) -> bool {
	action := config.lookup_binding(&app.cfg, key, m)
	if action == .None do return false
	return run_action(app, action)
}

run_action :: proc(app: ^App, action: config.Action) -> bool {
	#partial switch action {
	case .New_Tab:
		new_tab(app)
	case .Close_Tab:
		close_tab(app)
	case .Next_Tab:
		if ws := cur_space(app); ws != nil do switch_tab(app, ws.cur + 1)
	case .Prev_Tab:
		if ws := cur_space(app); ws != nil do switch_tab(app, ws.cur - 1)
	case .Tab_1 ..= .Tab_9:
		ws := cur_space(app)
		i := int(action - .Tab_1)
		if ws == nil || i >= len(ws.tabs) do return false
		switch_tab(app, i)
	case .Split_Right:
		split(app, false)
	case .Split_Down:
		split(app, true)
	case .Close_Pane:
		if p := focused(app); p != nil do remove_pane(app, p)
	case .Focus_Left ..= .Focus_Down:
		move_focus(app, Dir(action - .Focus_Left))
	case .Resize_Left ..= .Resize_Down:
		resize_split(app, Dir(action - .Resize_Left))
	case .New_Workspace:
		new_workspace(app)
	case .Close_Workspace:
		close_workspace(app)
	case .Next_Workspace:
		switch_space(app, app.space + 1)
	case .Prev_Workspace:
		switch_space(app, app.space - 1)
	case .Overview:
		overview_toggle(app)
	case .Reload_Config:
		config_reload(app)
	case .Jump_Waiting:
		jump_waiting(app)
	case .Send_Output:
		if ws := cur_space(app); ws != nil do send_output(app, ws)
	case:
		return pane_action(app, action)
	}
	app.dirty = true
	return true
}

pane_action :: proc(app: ^App, action: config.Action) -> bool {
	p := focused(app)
	if p == nil do return false
	t := p.vt
	#partial switch action {
	case .Copy:
		copy_selection(app, p)
	case .Paste:
		paste(app, p)
	case .Search:
		p.searching = true
		restart_search(p)
	case .Font_Up:
		set_font_size(app, app.f.size + 1)
	case .Font_Down:
		set_font_size(app, app.f.size - 1)
	case .Font_Reset:
		set_font_size(app, app.cfg.font_size)
	case .Scroll_Page_Up, .Scroll_Page_Down, .Scroll_Top, .Scroll_Bottom:
		// full screen apps get these keys themselves
		if t.scr != &t.primary do return false
		#partial switch action {
		case .Scroll_Page_Up:
			term.scroll_view(t, t.rows - 1)
		case .Scroll_Page_Down:
			term.scroll_view(t, -(t.rows - 1))
		case .Scroll_Top:
			term.scroll_view(t, t.hist.count)
		case .Scroll_Bottom:
			term.scroll_view(t, -t.view)
		}
	case:
		return false
	}
	app.dirty = true
	return true
}

// mouse position in framebuffer pixels
mouse_px :: proc(app: ^App) -> (x, y: f64) {
	mx, my := app.mouse_x, app.mouse_y
	ww, _ := glfw.GetWindowSize(app.win)
	fw, _ := glfw.GetFramebufferSize(app.win)
	k := f64(fw) / f64(max(ww, 1))
	return mx * k, my * k
}

// cell under the mouse, clamped to the pane grid
mouse_cell :: proc(app: ^App, p: ^Pane) -> (col, row: int) {
	mx, my := mouse_px(app)
	col = int((mx - f64(p.x + pad(app))) / f64(app.f.cell_w))
	row = int((my - f64(p.y + pad(app))) / f64(app.f.cell_h))
	return clamp(col, 0, p.vt.cols - 1), clamp(row, 0, p.vt.rows - 1)
}

// the dragged pane, or the one under the mouse
mouse_pane :: proc(app: ^App) -> ^Pane {
	if app.drag != nil do return app.drag
	mx, my := mouse_px(app)
	n := pane_at(app, int(mx), int(my))
	return n.pane if n != nil else nil
}

reports_mouse :: proc(app: ^App, p: ^Pane) -> bool {
	// shift bypasses reporting so text can still be selected
	return p.vt.modes & term.MOUSE_MODES != {} && .Shift not_in app.mods
}

on_mouse_button :: proc "c" (w: glfw.WindowHandle, button, action, mods: i32) {
	app := app_of(w)
	context = app.ctx
	if action == glfw.PRESS {
		if len(app.recap) > 0 {
			recap_close(app)
			return
		}
		if user_present(app) do return
	}
	app.mods = to_mods(mods)
	if app.pal.open {
		if action == glfw.PRESS {
			app.pal.open = false
			app.dirty = true
		}
		return
	}
	if app.ov.open {
		overview_button(app, button, action)
		return
	}
	mx, my := mouse_px(app)
	if action == glfw.PRESS && my < f64(bar_height(app)) {
		for h in app.tab_hits do if f32(mx) >= h.x0 && f32(mx) < h.x1 do switch_tab(app, h.tab)
		for h in app.dot_hits do if f32(mx) >= h.x0 && f32(mx) < h.x1 do switch_space(app, h.tab)
		return
	}
	if action == glfw.PRESS && button == glfw.MOUSE_BUTTON_LEFT {
		if n := divider_at(app, int(mx), int(my)); n != nil {
			app.drag_split = n
			return
		}
	}
	if app.drag_split != nil && action == glfw.RELEASE {
		app.drag_split = nil
		return
	}
	if action == glfw.PRESS && button == glfw.MOUSE_BUTTON_LEFT && app.hover.pane != nil {
		open_url(app.hover.url)
		return
	}
	p := mouse_pane(app)
	if p == nil do return
	if action == glfw.PRESS {
		focus_node(app, p.node)
		app.drag = p
	} else {
		app.drag = nil
	}
	col, row := mouse_cell(app, p)
	// glfw orders buttons left, right, middle
	btns := [3]int{0, 2, 1}
	if button > 2 do return
	btn := btns[button]
	if reports_mouse(app, p) {
		out := make([dynamic]u8, context.temp_allocator)
		ev: term.Mouse_Event = .Press if action == glfw.PRESS else .Release
		term.encode_mouse(p.vt, ev, btn, col, row, app.mods, &out)
		p.mouse_btn = btn if action == glfw.PRESS else -1
		p.mouse_cell = {col, row}
		if len(out) > 0 do term.pty_write(p.pty, out[:])
		return
	}
	t := p.vt
	pos := term.Pos{t.hist.total - t.view + row, col}
	switch btn {
	case 0:
		if action == glfw.PRESS {
			now := glfw.GetTime()
			if now - app.click_time < 0.4 && pos == app.click_pos {
				app.clicks = app.clicks % 3 + 1
			} else {
				app.clicks = 1
			}
			app.click_time = now
			app.click_pos = pos
			p.sel.mode = Sel_Mode(app.clicks - 1)
			p.sel.anchor = pos
			p.sel.dragging = true
			p.sel.active = p.sel.mode != .Char
			extend_selection(app, p, pos)
		} else {
			p.sel.dragging = false
			if app.cfg.copy_on_select do copy_selection(app, p)
		}
	case 1:
		if action == glfw.PRESS do paste(app, p)
	case 2:
		// right click copies a selection, or pastes when there is none
		if action != glfw.PRESS || app.cfg.right_click == .None do break
		if p.sel.active && app.cfg.right_click == .Copy_Paste {
			copy_selection(app, p)
			p.sel.active = false
		} else {
			paste(app, p)
		}
	}
	app.dirty = true
}

extend_selection :: proc(app: ^App, p: ^Pane, pos: term.Pos) {
	s := &p.sel
	a, b := term.ordered(s.anchor, pos)
	switch s.mode {
	case .Char:
		if pos != s.anchor do s.active = true
	case .Word:
		a, _ = term.word_bounds(p.vt, a, app.cfg.word_chars)
		_, b = term.word_bounds(p.vt, b, app.cfg.word_chars)
	case .Line:
		a, _ = term.line_bounds(p.vt, a)
		_, b = term.line_bounds(p.vt, b)
	}
	s.a, s.b = a, b
}

on_cursor_pos :: proc "c" (w: glfw.WindowHandle, x, y: f64) {
	app := app_of(w)
	context = app.ctx
	app.mouse_x, app.mouse_y = x, y
	if app.ov.open {
		overview_motion(app)
		return
	}
	mx, my := mouse_px(app)
	if app.drag_split != nil {
		drag_divider(app, app.drag_split, int(mx), int(my))
		return
	}
	kind := 0
	if app.drag == nil {
		if n := divider_at(app, int(mx), int(my)); n != nil do kind = 2 if n.stack else 1
	}
	if kind != app.cursor_kind && app.cursor_kind != 3 {
		app.cursor_kind = kind
		glfw.SetCursor(app.win, app.cursors[kind])
	}
	update_hover(app)
	p := mouse_pane(app)
	if p == nil do return
	col, row := mouse_cell(app, p)
	if reports_mouse(app, p) {
		if col == p.mouse_cell.x && row == p.mouse_cell.y do return
		p.mouse_cell = {col, row}
		out := make([dynamic]u8, context.temp_allocator)
		btn := p.mouse_btn if p.mouse_btn >= 0 else 3
		term.encode_mouse(p.vt, .Motion, btn, col, row, app.mods, &out)
		if len(out) > 0 do term.pty_write(p.pty, out[:])
		return
	}
	if p.sel.dragging {
		t := p.vt
		// drag past the edges scrolls the view
		if my < f64(p.y) do term.scroll_view(t, 1)
		if my > f64(p.y + p.h) do term.scroll_view(t, -1)
		extend_selection(app, p, {t.hist.total - t.view + row, col})
		app.dirty = true
	}
}

on_scroll :: proc "c" (w: glfw.WindowHandle, dx, dy: f64) {
	app := app_of(w)
	context = app.ctx
	if app.pal.open do return
	if app.ov.open {
		overview_scroll(app, dy)
		return
	}
	p := mouse_pane(app)
	if p == nil do return
	app.scroll_acc += dy
	notches := int(app.scroll_acc)
	if notches == 0 do return
	app.scroll_acc -= f64(notches)
	t := p.vt
	out := make([dynamic]u8, context.temp_allocator)
	if reports_mouse(app, p) {
		col, row := mouse_cell(app, p)
		for _ in 0 ..< abs(notches) do term.encode_mouse(t, .Press, 4 if notches > 0 else 5, col, row, app.mods, &out)
	} else if t.scr == &t.alt {
		// alternate scroll: wheel becomes cursor keys in full screen apps
		for _ in 0 ..< abs(notches) * app.cfg.scroll_lines do term.encode_key(t, .Up if notches > 0 else .Down, {}, &out)
	} else {
		term.scroll_view(t, notches * app.cfg.scroll_lines)
		app.dirty = true
	}
	if len(out) > 0 do term.pty_write(p.pty, out[:])
}

on_focus :: proc "c" (w: glfw.WindowHandle, has_focus: i32) {
	app := app_of(w)
	context = app.ctx
	app.focused = has_focus != 0
	app.dirty = true
	if app.focused do user_present(app)
	else do user_left(app)
	p := focused(app)
	if p != nil && .Focus_Events in p.vt.modes {
		term.pty_write(p.pty, transmute([]u8)string("\x1b[I" if app.focused else "\x1b[O"))
	}
}

paste :: proc(app: ^App, p: ^Pane) {
	s := glfw.GetClipboardString(app.win)
	if s == "" do return
	out := make([dynamic]u8, context.temp_allocator)
	term.encode_paste(p.vt, s, &out)
	pane_input(app, p, out[:])
}

copy_selection :: proc(app: ^App, p: ^Pane) {
	if !p.sel.active do return
	s := term.selection_text(p.vt, p.sel.a, p.sel.b, context.temp_allocator)
	glfw.SetClipboardString(app.win, strings.clone_to_cstring(s, context.temp_allocator))
}

restart_search :: proc(p: ^Pane) {
	t := p.vt
	term.search_start(t, &p.search, string(p.query[:]), t.hist.total - t.view + t.rows - 1)
}

// keys while the search bar is open; returns true when consumed
search_key :: proc(app: ^App, p: ^Pane, key: i32, m: term.Mods) -> bool {
	app.dirty = true
	switch key {
	case glfw.KEY_ESCAPE:
		p.searching = false
		p.search.found = false
	case glfw.KEY_ENTER, glfw.KEY_KP_ENTER:
		term.search_next(p.vt, &p.search, 1 if .Shift in m else -1)
	case glfw.KEY_UP:
		term.search_next(p.vt, &p.search, -1)
	case glfw.KEY_DOWN:
		term.search_next(p.vt, &p.search, 1)
	case glfw.KEY_BACKSPACE:
		n := len(p.query)
		for n > 0 {
			n -= 1
			if p.query[n] & 0xc0 != 0x80 do break
		}
		resize(&p.query, n)
		restart_search(p)
	case glfw.KEY_C:
		if m != {.Alt} do return false
		p.search.case_sensitive = !p.search.case_sensitive
		restart_search(p)
	case:
		#partial switch config.lookup_binding(&app.cfg, key, m) {
		case .Search:
			p.searching = false
			p.search.found = false
			return true
		case .Paste:
			append(&p.query, glfw.GetClipboardString(app.win))
			restart_search(p)
			return true
		}
		// swallow other control combos so they do not leak into the shell
		return m & {.Ctrl, .Alt, .Super} != {} || map_key(key) != .None
	}
	return true
}

ctrl_held :: proc(app: ^App) -> bool {
	return glfw.GetKey(app.win, glfw.KEY_LEFT_CONTROL) == glfw.PRESS || glfw.GetKey(app.win, glfw.KEY_RIGHT_CONTROL) == glfw.PRESS
}

// tracks the link under the mouse while ctrl is held
update_hover :: proc(app: ^App) {
	h := &app.hover
	old_pane, old_a, old_b := h.pane, h.a, h.b
	h.pane = nil
	p: ^Pane
	if ctrl_held(app) && app.drag == nil && app.drag_split == nil do p = mouse_pane(app)
	if p != nil {
		col, row := mouse_cell(app, p)
		t := p.vt
		if url, a, b, ok := term.url_at(t, {t.hist.total - t.view + row, col}); ok {
			delete(h.url)
			h.url, h.pane, h.a, h.b = url, p, a, b
		}
	}
	kind := 3 if h.pane != nil else 0
	if kind != app.cursor_kind && (kind == 3 || app.cursor_kind == 3) {
		app.cursor_kind = kind
		glfw.SetCursor(app.win, app.cursors[kind])
	}
	if h.pane != old_pane || h.a != old_a || h.b != old_b do app.dirty = true
}

// hands a url to xdg-open in a detached grandchild so nothing is left to reap
open_url :: proc(url: string) {
	if url == "" || url[0] == '-' do return
	spawn_detached({"xdg-open", url})
}

spawn_detached :: proc(args: []string) {
	argv := make([]cstring, len(args) + 1, context.temp_allocator)
	for a, i in args do argv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	pid := posix.fork()
	if pid < 0 do return
	if pid == 0 {
		posix.setsid()
		if posix.fork() == 0 {
			null := posix.open("/dev/null", {.RDWR})
			posix.dup2(null, 0)
			posix.dup2(null, 1)
			posix.dup2(null, 2)
			posix.execvp(argv[0], raw_data(argv[:]))
		}
		posix._exit(0)
	}
	st: i32
	posix.waitpid(pid, &st, {})
}
