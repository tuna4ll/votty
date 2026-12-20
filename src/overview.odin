package main

import "config"
import "gfx"
import "git"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "term"
import gl "vendor:OpenGL"
import stbiw "vendor:stb/image"
import "vendor:glfw"

CARD_W :: 360

Overview :: struct {
	open:      bool,
	sel:       ^Workspace,
	pan:       [2]f32, // framebuffer pixels
	zoom:      f32,
	target:    gfx.Target,
	drag:      enum u8 {
		None,
		Node,
		Pan,
	},
	grab:      [2]f32, // mouse position when the drag began
	grab_pos:  [2]f32, // node position or pan when the drag began
	moved:     bool,
	click_at:  f64,
	renaming:  bool, // editing text: a node name, or an after edge command
	fresh:     bool, // the first typed char replaces the old name
	link:      struct {
		active: bool,
		kind:   Edge_Kind,
		from:   int,
		to:     int, // target waiting for its command
	},
	edit:      [dynamic]u8,
	close_at:  time.Tick, // first press of a two step close
	close_id:  int,
	hide_history: bool,
	answering:    bool, // typing a free text answer for the selected node
	hover:        int, // node under the mouse
	cam_from:     Cam,
	roamed:       bool, // the user panned or zoomed, so new nodes do not refit the view
	fitted:       int, // how many nodes the view was last fitted to
	cam_to:       Cam,
	cam_t0:       f64,
	cam_dur:      f64,
	cam_active:   bool,
	cam_then:     Cam_Then,
	cam_node:     int,
	timeline:     bool,
	timeline_t0:  f64,
	span:         int, // index into TIMELINE_SPANS
	task_anchor:  [2]f32, // where tasks sit in the sidebar, flights start there
}

overview_free :: proc(app: ^App) {
	gfx.target_free(&app.ov.target)
	delete(app.ov.edit)
}

ov_scale :: proc(app: ^App) -> f32 {return app.ov.zoom * app.scale}

// card rectangle in framebuffer pixels and the height of its thumbnail
card_rect :: proc(app: ^App, ws: ^Workspace) -> (x, y, w, h, thumb: f32) {
	s := ov_scale(app)
	fw, fh := glfw.GetFramebufferSize(app.win)
	w = CARD_W * s
	thumb = w * f32(fh) / f32(max(fw, 1))
	h = f32(app.f.cell_h + 8) + thumb + f32(app.f.cell_h + 6)
	x = ws.pos.x * s + app.ov.pan.x
	y = ws.pos.y * s + app.ov.pan.y
	return
}

// the overview grows out of the current node and shrinks back into it
overview_toggle :: proc(app: ^App) {
	ov := &app.ov
	if ov.open {
		if ov.cam_then != .None do return
		ov.timeline = false
		cur := cur_space(app)
		if cur == nil {
			ov.open = false
			return
		}
		cam_go(app, cam_fill(app, cur), 0.32, .Close)
		return
	}
	if ov.zoom == 0 do ov.zoom = 1
	ov.open = true
	ov.sel = cur_space(app)
	ov.drag = .None
	ov.roamed = false
	ov.fitted = len(app.spaces)
	to := fit_cam(app)
	if cur := cur_space(app); cur != nil {
		start := cam_fill(app, cur)
		ov.pan, ov.zoom = start.pan, start.zoom
	}
	cam_go(app, to, 0.42)
	app.dirty = true
}

center_on :: proc(app: ^App, ws: ^Workspace) {
	fw, fh := glfw.GetFramebufferSize(app.win)
	s := ov_scale(app)
	w := CARD_W * s
	_, _, _, h, _ := card_rect(app, ws)
	cam_go(app, {{f32(fw) / 2 - ws.pos.x * s - w / 2, f32(fh) / 2 - ws.pos.y * s - h / 2}, app.ov.zoom}, 0.3)
}

// keeps the selected card on screen
reveal_card :: proc(app: ^App, ws: ^Workspace) {
	fw, fh := glfw.GetFramebufferSize(app.win)
	x, y, w, h, _ := card_rect(app, ws)
	if x < 0 || y < 0 || x + w > f32(fw) || y + h > f32(fh) do center_on(app, ws)
}

open_node :: proc(app: ^App, ws: ^Workspace) {
	i := space_index(app, ws)
	if i < 0 do return
	if app.ov.open && animate(app) {
		app.ov.sel = ws
		app.ov.timeline = false
		cam_go(app, cam_fill(app, ws), 0.32, .Open, ws.id)
		return
	}
	app.ov.open = false
	app.ov.renaming = false
	switch_space(app, i)
}

// the node nearest to the selection in a direction
step_selection :: proc(app: ^App, d: Dir) {
	sel := app.ov.sel
	if sel == nil {
		if len(app.spaces) > 0 do app.ov.sel = app.spaces[0]
		return
	}
	dirs := [Dir][2]f32 {
		.Left  = {-1, 0},
		.Right = {1, 0},
		.Up    = {0, -1},
		.Down  = {0, 1},
	}
	v := dirs[d]
	best: ^Workspace
	best_score := f32(math.F32_MAX)
	for ws in app.spaces {
		if ws == sel do continue
		dx, dy := ws.pos.x - sel.pos.x, ws.pos.y - sel.pos.y
		along := dx * v.x + dy * v.y
		if along <= 0 do continue
		across := abs(dx * v.y - dy * v.x)
		// prefer nodes straight ahead
		score := along + 2 * across
		if score < best_score do best, best_score = ws, score
	}
	if best != nil {
		app.ov.sel = best
		reveal_card(app, best)
	}
}

close_space :: proc(app: ^App, ws: ^Workspace) {
	cur := cur_space(app)
	i := space_index(app, ws)
	if i < 0 do return
	app.space = i
	close_workspace(app)
	if cur != ws {
		if j := space_index(app, cur); j >= 0 do app.space = j
	}
	layout(app)
}

status_label :: proc(app: ^App, ws: ^Workspace) -> (text: string, color: u32) {
	st, _ := space_status(ws)
	u := ui(app)
	switch st {
	case .Waiting:
		return "needs you", u.yellow
	case .Running:
		return "working" if ws.agent_at == .Working else "running", u.blue
	case .Done:
		return fmt.tprintf("✓ %s", short_duration(ws.duration)), u.green
	case .Failed:
		return fmt.tprintf("✗ exit %d", ws.exit_code), u.red
	case .Idle:
	}
	return "idle", u.dim
}

short_duration :: proc(d: time.Duration) -> string {
	ms := int(d / time.Millisecond)
	switch {
	case ms < 100:
		return "<0.1s"
	case ms < 60_000:
		return fmt.tprintf("%.1fs", f64(ms) / 1000)
	}
	return fmt.tprintf("%dm%02ds", ms / 60_000, ms / 1000 % 60)
}

// zooms and pans so every node is on screen
fit_all :: proc(app: ^App) {
	c := fit_cam(app)
	app.ov.pan, app.ov.zoom = c.pan, c.zoom
}

// the camera fit_all would set, leaving the current one alone
fit_cam :: proc(app: ^App) -> Cam {
	keep := Cam{app.ov.pan, app.ov.zoom}
	fit_now(app)
	out := Cam{app.ov.pan, app.ov.zoom}
	app.ov.pan, app.ov.zoom = keep.pan, keep.zoom
	return out
}

@(private = "file")
fit_now :: proc(app: ^App) {
	if len(app.spaces) == 0 do return
	fw, fh := glfw.GetFramebufferSize(app.win)
	lo := [2]f32{math.F32_MAX, math.F32_MAX}
	hi := [2]f32{-math.F32_MAX, -math.F32_MAX}
	app.ov.zoom = 1
	app.ov.pan = {}
	for ws in app.spaces {
		_, _, w, h, _ := card_rect(app, ws)
		s := ov_scale(app)
		lo = {min(lo.x, ws.pos.x), min(lo.y, ws.pos.y)}
		hi = {max(hi.x, ws.pos.x + w / s), max(hi.y, ws.pos.y + h / s)}
	}
	size := hi - lo
	// keep the help bar and the sidebar clear
	reserve := f32(app.f.cell_h + 14)
	side := sidebar_width(app, int(fw))
	avail := [2]f32{(f32(fw) - side) * 0.9, (f32(fh) - reserve) * 0.88}
	app.ov.zoom = clamp(min(avail.x / (size.x * app.scale), avail.y / (size.y * app.scale)), 0.3, 1.5)
	s := ov_scale(app)
	app.ov.pan = {(f32(fw) - side - size.x * s) / 2 - lo.x * s, (f32(fh) - reserve - size.y * s) / 2 - lo.y * s}
}

os_home :: proc() -> string {
	return os.get_env("HOME", context.temp_allocator)
}

// keys while the overview is open; everything is consumed
overview_key :: proc(app: ^App, key: i32, m: term.Mods) {
	ov := &app.ov
	app.dirty = true
	if ov.renaming {
		switch key {
		case glfw.KEY_ENTER, glfw.KEY_KP_ENTER:
			if ov.answering {
				if ov.sel != nil && len(ov.edit) > 0 do answer_question(app, ov.sel, string(ov.edit[:]))
				ov.answering = false
			} else if ov.link.to != 0 {
				if len(ov.edit) > 0 do add_edge(app, ov.link.from, ov.link.to, .After, string(ov.edit[:]))
				ov.link = {}
			} else if ov.sel != nil && len(ov.edit) > 0 {
				clear(&ov.sel.name)
				append(&ov.sel.name, ..ov.edit[:])
			}
			ov.renaming = false
		case glfw.KEY_ESCAPE:
			ov.renaming = false
			ov.answering = false
			ov.link = {}
		case glfw.KEY_BACKSPACE:
			ov.fresh = false
			n := len(ov.edit)
			for n > 0 {
				n -= 1
				if ov.edit[n] & 0xc0 != 0x80 do break
			}
			resize(&ov.edit, n)
		}
		return
	}
	if ov.link.active && (key == glfw.KEY_ESCAPE || key == glfw.KEY_ENTER || key == glfw.KEY_KP_ENTER) {
		if key != glfw.KEY_ESCAPE do finish_link(app)
		ov.link.active = false
		return
	}
	action := config.lookup_binding(&app.cfg, key, m)
	if ov.timeline && (key == glfw.KEY_ESCAPE || key == glfw.KEY_T) {
		ov.timeline = false
		return
	}
	if ov.timeline && (key == glfw.KEY_LEFT || key == glfw.KEY_RIGHT || key == glfw.KEY_LEFT_BRACKET || key == glfw.KEY_RIGHT_BRACKET) {
		step := -1 if key == glfw.KEY_LEFT || key == glfw.KEY_LEFT_BRACKET else 1
		ov.span = clamp(ov.span + step, 0, len(TIMELINE_SPANS) - 1)
		ov.timeline_t0 = fx_now()
		return
	}
	if action == .Overview || key == glfw.KEY_ESCAPE {
		overview_toggle(app)
		return
	}
	if action == .Jump_Waiting {
		jump_waiting(app)
		return
	}
	sel := ov.sel
	moves := [4]i32{glfw.KEY_LEFT, glfw.KEY_RIGHT, glfw.KEY_UP, glfw.KEY_DOWN}
	for k, i in moves {
		if key != k do continue
		if .Shift in m && sel != nil {
			deltas := [4][2]f32{{-40, 0}, {40, 0}, {0, -40}, {0, 40}}
			sel.pos += deltas[i]
		} else {
			step_selection(app, Dir(i))
		}
		return
	}
	if sel != nil && sel.ask.serial != 0 {
		// a question takes the digit keys, and enter for a typed answer
		if key >= glfw.KEY_1 && key <= glfw.KEY_9 && int(key - glfw.KEY_1) < len(sel.ask.options) && m == {} {
			answer_question(app, sel, sel.ask.options[key - glfw.KEY_1])
			app.skip_char = true
			return
		}
		if (key == glfw.KEY_ENTER || key == glfw.KEY_KP_ENTER) && len(sel.ask.options) == 0 {
			ov.renaming = true
			ov.answering = true
			ov.fresh = false
			clear(&ov.edit)
			return
		}
	}
	if m & {.Ctrl, .Alt, .Super} != {} do return
	switch key {
	case glfw.KEY_ENTER, glfw.KEY_KP_ENTER:
		if sel != nil do open_node(app, sel)
	case glfw.KEY_V:
		if sel == nil do return
		if rv, err := open_review(app, sel, ""); rv != nil {
			ov.sel = rv
		} else {
			set_note(sel, err)
		}
	case glfw.KEY_O:
		projects_open(app)
	case glfw.KEY_D:
		if sel == nil do return
		if dv, err := open_turn_diff(app, sel, 1); dv != nil {
			ov.sel = dv
		} else {
			set_note(sel, err)
		}
	case glfw.KEY_H, glfw.KEY_B:
		ov.hide_history = !ov.hide_history
	case glfw.KEY_T:
		ov.timeline = true
		ov.timeline_t0 = fx_now()
	case glfw.KEY_F:
		ov.roamed = false
		cam_go(app, fit_cam(app), 0.35)
	case glfw.KEY_TAB:
		if len(app.spaces) > 0 {
			i := space_index(app, sel) if sel != nil else -1
			ov.sel = app.spaces[(i + 1) % len(app.spaces)]
			reveal_card(app, ov.sel)
		}
	case glfw.KEY_N:
		if ws := new_workspace(app, activate = false); ws != nil {
			if sel != nil do ws.pos = sel.pos + {420, 0}
			ov.sel = ws
		}
	case glfw.KEY_W:
		// a new node on its own git worktree of the selected node's repository
		if sel == nil do return
		t := sel.tabs[sel.cur]
		if t == nil || t.focus == nil do return
		dir, err := git.make_worktree(term.pty_cwd(t.focus.pane.pty, context.temp_allocator), "")
		if err != "" {
			set_note(sel, err)
			return
		}
		if ws := new_workspace(app, dir, nil, filepath.base(dir), false); ws != nil {
			ws.pos = sel.pos + {0, 380}
			ov.sel = ws
		}
	case glfw.KEY_R:
		if sel != nil {
			ov.renaming = true
			ov.fresh = true
			clear(&ov.edit)
			append(&ov.edit, ..sel.name[:])
			app.skip_char = true
		}
	case glfw.KEY_P, glfw.KEY_A:
		// pick a target with the arrows, enter links it
		if sel == nil do return
		ov.link = {active = true, kind = .Pipe if key == glfw.KEY_P else .After, from = sel.id}
	case glfw.KEY_U:
		if sel != nil do remove_edges(app, sel.id, from_only = true)
	case glfw.KEY_S:
		if sel != nil do send_output(app, sel)
	case glfw.KEY_X, glfw.KEY_DELETE:
		// closing kills the shells, so it takes a second press
		if sel == nil do return
		if ov.close_id == sel.id && ov.close_at != {} && time.tick_since(ov.close_at) < 2 * time.Second {
			ov.close_at = {}
			ov.close_id = 0
			close_space(app, sel)
			ov.sel = cur_space(app)
			if len(app.spaces) == 0 do ov.open = false
		} else {
			ov.close_at = time.tick_now()
			ov.close_id = sel.id
			set_note(sel, "press x again to close this node")
		}
	}
}

overview_char :: proc(app: ^App, ch: rune) {
	if !app.ov.renaming do return
	if app.ov.fresh do clear(&app.ov.edit)
	app.ov.fresh = false
	b, n := utf8.encode_rune(ch)
	append(&app.ov.edit, ..b[:n])
	app.dirty = true
}

card_at :: proc(app: ^App, mx, my: f32) -> ^Workspace {
	if sel := app.ov.sel; sel != nil {
		x, y, w, h, _ := card_rect(app, sel)
		if mx >= x && mx < x + w && my >= y && my < y + h do return sel
	}
	#reverse for ws in app.spaces {
		if ws == app.ov.sel do continue
		x, y, w, h, _ := card_rect(app, ws)
		if mx >= x && mx < x + w && my >= y && my < y + h do return ws
	}
	return nil
}

overview_button :: proc(app: ^App, button, action: i32) {
	ov := &app.ov
	mx, my := mouse_px(app)
	m := [2]f32{f32(mx), f32(my)}
	app.dirty = true
	if button != glfw.MOUSE_BUTTON_LEFT do return
	if action == glfw.RELEASE {
		ov.drag = .None
		return
	}
	if ov.cam_then != .None do return
	ws := card_at(app, m.x, m.y)
	now := glfw.GetTime()
	if ws != nil && ws == ov.sel && now - ov.click_at < 0.4 {
		open_node(app, ws)
		return
	}
	ov.click_at = now
	ov.grab = m
	ov.moved = false
	cam_cancel(app)
	if ws != nil {
		ov.sel = ws
		ov.drag = .Node
		ov.grab_pos = ws.pos
	} else {
		ov.drag = .Pan
		ov.grab_pos = ov.pan
	}
}

overview_motion :: proc(app: ^App) {
	ov := &app.ov
	mx, my := mouse_px(app)
	hover := card_at(app, f32(mx), f32(my))
	id := hover.id if hover != nil else 0
	if id != ov.hover {
		ov.hover = id
		app.dirty = true
	}
	if ov.drag == .None do return
	d := [2]f32{f32(mx), f32(my)} - ov.grab
	switch ov.drag {
	case .Node:
		if ov.sel != nil do ov.sel.pos = ov.grab_pos + d / ov_scale(app)
	case .Pan:
		ov.pan = ov.grab_pos + d
		ov.roamed = true
	case .None:
	}
	app.dirty = true
}

overview_scroll :: proc(app: ^App, dy: f64) {
	ov := &app.ov
	if ov.cam_then != .None do return
	cam_cancel(app)
	mx, my := mouse_px(app)
	old := ov_scale(app)
	ov.zoom = clamp(ov.zoom * (1.1 if dy > 0 else 1 / 1.1), 0.3, 2.5)
	ov.roamed = true
	k := ov_scale(app) / old
	// zoom around the mouse
	ov.pan = {f32(mx) - (f32(mx) - ov.pan.x) * k, f32(my) - (f32(my) - ov.pan.y) * k}
	app.dirty = true
}

// the next node that needs attention, after the current one
jump_waiting :: proc(app: ^App) {
	n := len(app.spaces)
	start := space_index(app, app.ov.sel if app.ov.open && app.ov.sel != nil else cur_space(app))
	for k in 1 ..= n {
		ws := app.spaces[(start + k) % n]
		if !ws.attention do continue
		if app.ov.open {
			app.ov.sel = ws
			center_on(app, ws)
			app.dirty = true
		} else {
			switch_space(app, (start + k) % n)
		}
		return
	}
}

Edge_Kind :: enum u8 {
	Pipe, // send output on request
	After, // run a command when the source succeeds
	Pipe_Fail, // paste the output and press enter when the source fails
	Runs, // the source's commands run in the target
}

Edge :: struct {
	from, to: int, // node ids
	kind:     Edge_Kind,
	command:  [dynamic]u8,
}

add_edge :: proc(app: ^App, from, to: int, kind: Edge_Kind, command := "") -> bool {
	if from == to || space_of(app, from) == nil || space_of(app, to) == nil do return false
	for &e in app.edges {
		if e.from == from && e.to == to && e.kind == kind {
			clear(&e.command)
			append(&e.command, command)
			return true
		}
	}
	e := Edge{from = from, to = to, kind = kind}
	append(&e.command, command)
	append(&app.edges, e)
	app.dirty = true
	return true
}

// drops edges touching a node, or only those leaving it
remove_edges :: proc(app: ^App, id: int, from_only := false) {
	#reverse for &e, i in app.edges {
		if e.from == id || (!from_only && e.to == id) {
			delete(e.command)
			ordered_remove(&app.edges, i)
		}
	}
	app.dirty = true
}

edges_free :: proc(app: ^App) {
	for &e in app.edges do delete(e.command)
	delete(app.edges)
}

finish_link :: proc(app: ^App) {
	ov := &app.ov
	if ov.sel == nil || ov.sel.id == ov.link.from do return
	if ov.link.kind == .Pipe {
		add_edge(app, ov.link.from, ov.sel.id, .Pipe)
		return
	}
	// an after edge needs the command it will run
	ov.link.to = ov.sel.id
	ov.renaming = true
	ov.fresh = false
	clear(&ov.edit)
}

set_note :: proc(ws: ^Workspace, text: string) {
	clear(&ws.note)
	append(&ws.note, text)
}

// what a node offers downstream: its selection, else its last command output
node_output :: proc(ws: ^Workspace) -> string {
	t := ws.tabs[ws.cur]
	if t == nil || t.focus == nil do return ""
	p := t.focus.pane
	if p.sel.active do return term.selection_text(p.vt, p.sel.a, p.sel.b, context.temp_allocator)
	return term.last_output(p.vt, context.temp_allocator)
}

node_input :: proc(app: ^App, ws: ^Workspace, data: []u8) {
	t := ws.tabs[ws.cur]
	if t == nil || t.focus == nil do return
	term.pty_write(t.focus.pane.pty, data)
	app.dirty = true
}

// pastes a node's output into every node its pipe edges point at
send_output :: proc(app: ^App, ws: ^Workspace) {
	text := node_output(ws)
	if text == "" {
		set_note(ws, "nothing to send: select text or finish a command")
		return
	}
	sent := 0
	for e in app.edges {
		if e.from != ws.id || e.kind != .Pipe do continue
		dst := space_of(app, e.to)
		if dst == nil do continue
		t := dst.tabs[dst.cur]
		if t == nil || t.focus == nil do continue
		out := make([dynamic]u8, context.temp_allocator)
		term.encode_paste(t.focus.pane.vt, text, &out)
		node_input(app, dst, out[:])
		set_note(dst, fmt.tprintf("received %d bytes from %s", len(text), string(ws.name[:])))
		pulse(app, ws.id, dst.id, ui(app).blue)
		dst.attention = dst != cur_space(app) || app.ov.open
		sent += 1
	}
	set_note(ws, fmt.tprintf("sent to %d node%s", sent, "" if sent == 1 else "s") if sent > 0 else "no pipe edges from this node")
}

// a finished command starts the after edges of its node when it succeeded, and feeds
// its output through pipe-fail edges when it failed, until watch --repeat calls it stuck
run_after_edges :: proc(app: ^App, ws: ^Workspace, code: int) {
	if code != 0 && ws.watch.repeat >= 2 && failing_streak(ws) >= ws.watch.repeat do return
	for e in app.edges {
		if e.from != ws.id || e.kind != (.After if code == 0 else .Pipe_Fail) do continue
		dst := space_of(app, e.to)
		if dst == nil do continue
		if code == 0 {
			cmd := fmt.tprintf("%s\r", string(e.command[:]))
			node_input(app, dst, transmute([]u8)cmd)
			set_note(dst, fmt.tprintf("started by %s", string(ws.name[:])))
			pulse(app, ws.id, dst.id, ui(app).green)
			continue
		}
		t := dst.tabs[dst.cur]
		text := node_output(ws)
		if t == nil || t.focus == nil || text == "" do continue
		out := make([dynamic]u8, context.temp_allocator)
		term.encode_paste(t.focus.pane.vt, fmt.tprintf("%s failed (exit %d):\n%s", string(ws.name[:]), code, text), &out)
		append(&out, '\r')
		node_input(app, dst, out[:])
		set_note(dst, fmt.tprintf("failure from %s", string(ws.name[:])))
		pulse(app, ws.id, dst.id, ui(app).red)
	}
}

card_w :: proc(app: ^App) -> f32 {return CARD_W * ov_scale(app)}

// trims s to at most max_runes runes on a UTF-8 boundary, optionally ending with an ellipsis
truncate_runes :: proc(s: string, max_runes: int, ellipsis := false) -> string {
	if max_runes <= 0 do return ""
	count := 0
	cut := 0
	for _, i in s {
		if count == max_runes {
			return fmt.tprintf("%s…", s[:cut]) if ellipsis else s[:i]
		}
		if ellipsis && count == max_runes - 1 do cut = i
		count += 1
	}
	return s
}

short_age :: proc(d: time.Duration) -> string {
	s := max(int(d / time.Second), 0)
	switch {
	case s < 60:
		return fmt.tprintf("%ds ago", s)
	case s < 3600:
		return fmt.tprintf("%dm ago", s / 60)
	case s < 86400:
		return fmt.tprintf("%dh ago", s / 3600)
	}
	return fmt.tprintf("%dd ago", s / 86400)
}

// renders a node's current tab offscreen and writes it to a png
snapshot_node :: proc(app: ^App, ws: ^Workspace, path: string) -> string {
	t := ws.tabs[ws.cur]
	if t == nil || t.root == nil do return "node has no pane"
	fw, fh := glfw.GetFramebufferSize(app.win)
	w, h := int(fw), int(fh)
	r := &app.r
	gfx.wait_gpu(r)
	tx, ty, tw, th := tab_area(app)
	layout_node(app, t.root, tx, ty, tw, th)
	bg := t.focus.pane.vt.bg if t.focus != nil else app.cfg.bg
	gfx.target_begin(r, &app.ov.target, w, h, bg)
	r.opacity = 1
	for n in tab_panes(t) do draw_pane(app, n.pane, false)
	r.opacity = app.cfg.opacity
	pixels := make([]u8, w * h * 4, context.temp_allocator)
	gl.PixelStorei(gl.PACK_ALIGNMENT, 1)
	gl.ReadPixels(0, 0, i32(w), i32(h), gl.RGBA, gl.UNSIGNED_BYTE, raw_data(pixels))
	gfx.target_end(r, &app.ov.target, w, h)
	r.fence = gl.FenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0)
	if cur := cur_space(app); cur != nil do layout(app)
	app.dirty = true
	return write_gl_png(path, pixels, w, h)
}

// what the window shows, drawn once more and read back before it is presented
screenshot :: proc(app: ^App, path: string) -> string {
	app.shot = path
	defer app.shot = ""
	render(app)
	return app.shot_err
}

// called by render before swapping when a screenshot is pending
take_shot :: proc(app: ^App, w, h: int) {
	pixels := make([]u8, w * h * 4, context.temp_allocator)
	gl.PixelStorei(gl.PACK_ALIGNMENT, 1)
	gl.ReadBuffer(gl.BACK)
	gl.ReadPixels(0, 0, i32(w), i32(h), gl.RGBA, gl.UNSIGNED_BYTE, raw_data(pixels))
	app.shot_err = write_gl_png(app.shot, pixels, w, h)
}

@(private = "file")
write_gl_png :: proc(path: string, pixels: []u8, w, h: int) -> string {
	// gl rows run bottom up, png rows top down
	stride := w * 4
	flipped := make([]u8, len(pixels), context.temp_allocator)
	for y in 0 ..< h do copy(flipped[y * stride:(y + 1) * stride], pixels[(h - 1 - y) * stride:(h - y) * stride])
	for i := 3; i < len(flipped); i += 4 do flipped[i] = 255
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if stbiw.write_png(cpath, i32(w), i32(h), 4, raw_data(flipped), i32(stride)) == 0 do return fmt.tprintf("cannot write %s", path)
	return ""
}

