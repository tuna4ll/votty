package main

import "config"
import "gfx"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:time"
import "core:unicode/utf8"
import "term"
import "vendor:glfw"

// ctrl+shift+p: everything votty can do, found by typing; ">" runs a ctl command
Palette :: struct {
	open:     bool,
	projects: bool, // listing past projects instead of actions
	query:    [dynamic]u8,
	sel:      int,
	t0:       f64,
}

@(private = "file")
Pal_Kind :: enum u8 {
	Go,
	Ctl,
	Overview,
	Timeline,
	New,
	New_Agent,
	Reload,
	Waiting,
	Projects,
	Project,
	Record,
}

@(private = "file")
Pal_Item :: struct {
	label: string,
	hint:  string,
	kind:  Pal_Kind,
	node:  int,
	args:  []string,
	score: int,
	color: u32,
}

palette_free :: proc(app: ^App) {
	delete(app.pal.query)
}

// the palette listing past projects, each opening with its nodes
projects_open :: proc(app: ^App) {
	palette_toggle(app)
	app.pal.open = true
	app.pal.projects = true
}

palette_toggle :: proc(app: ^App) {
	p := &app.pal
	p.open = !p.open
	p.projects = false
	clear(&p.query)
	p.sel = 0
	p.t0 = fx_now()
	app.dirty = true
}

// how well the query matches as an in-order subsequence; -1 when it does not
@(private = "file")
fuzzy :: proc(q, s: string) -> int {
	if q == "" do return 0
	score, run, j := 0, 0, 0
	ls := strings.to_lower(s, context.temp_allocator)
	for ch in strings.to_lower(q, context.temp_allocator) {
		found := false
		for j < len(ls) {
			c, n := utf8.decode_rune_in_string(ls[j:])
			at := j
			j += n
			if c != ch {
				run = 0
				continue
			}
			run += 1
			score += 1 + run * 2
			if at == 0 || ls[at - 1] == ' ' do score += 4
			found = true
			break
		}
		if !found do return -1
	}
	return score - len(s) / 8
}

@(private = "file")
items :: proc(app: ^App) -> []Pal_Item {
	u := ui(app)
	q := strings.trim_space(string(app.pal.query[:]))
	out := make([dynamic]Pal_Item, context.temp_allocator)
	if app.pal.projects {
		home := os.get_env("HOME", context.temp_allocator)
		for pr in projects_list() {
			path := pr.root
			if strings.has_prefix(path, home) do path = fmt.tprintf("~%s", path[len(home):])
			hint := fmt.tprintf("%d node%s · %s", pr.nodes, "" if pr.nodes == 1 else "s", short_age(time.since(pr.used)))
			if pr.root == app.project do hint = "this window"
			it := Pal_Item{label = fmt.tprintf("%s  %s", filepath.base(pr.root), path), hint = hint, kind = .Project, args = slice.clone([]string{pr.root}, context.temp_allocator), color = u.green}
			it.score = fuzzy(q, it.label)
			if it.score >= 0 do append(&out, it)
		}
		return out[:]
	}
	if strings.has_prefix(q, ">") {
		cmd := strings.trim_space(q[1:])
		args, ok := split_quoted(cmd)
		if ok && len(args) > 0 do append(&out, Pal_Item{label = fmt.tprintf("votty ctl %s", cmd), hint = "run", kind = .Ctl, args = args, color = u.cyan})
		return out[:]
	}
	for ws in app.spaces {
		append(&out, Pal_Item{label = fmt.tprintf("Go to %s", string(ws.name[:])), hint = status_word(ws), kind = .Go, node = ws.id, color = accent(u, ws.id)})
	}
	append(&out, Pal_Item{label = "Overview", hint = "ctrl+shift+space", kind = .Overview, color = u.blue})
	append(&out, Pal_Item{label = "Timeline", hint = "every node over time", kind = .Timeline, color = u.blue})
	append(&out, Pal_Item{label = "Jump to the node that needs you", hint = "ctrl+shift+a", kind = .Waiting, color = u.yellow})
	append(&out, Pal_Item{label = "New node", kind = .New, color = u.green})
	append(&out, Pal_Item{label = "New agent node", hint = "commands show in a runs node", kind = .New_Agent, color = u.green})
	append(&out, Pal_Item{label = "Reload config", kind = .Reload, color = u.dim})
	append(&out, Pal_Item{label = "Open a recent project", hint = "o on the overview", kind = .Projects, color = u.green})
	append(&out, Pal_Item{label = "Stop recording" if app.rec.dir != "" else "Record the overview", hint = "saved as a GIF in your home folder", kind = .Record, color = u.red})
	target := app.ov.sel if app.ov.open && app.ov.sel != nil else cur_space(app)
	if target != nil {
		id := fmt.tprintf("%d", target.id)
		name := string(target.name[:])
		add :: proc(out: ^[dynamic]Pal_Item, label, hint: string, color: u32, args: ..string) {
			append(out, Pal_Item{label = label, hint = hint, kind = .Ctl, args = slice.clone(args, context.temp_allocator), color = color})
		}
		add(&out, fmt.tprintf("Review %s", name), "its changes", u.cyan, "review", id)
		add(&out, fmt.tprintf("Checkpoint %s", name), "save its working tree", u.cyan, "checkpoint", id, "from the palette")
		add(&out, fmt.tprintf("Roll back %s", name), "to its newest checkpoint", u.yellow, "rollback", id, "1")
		add(&out, fmt.tprintf("Merge %s", name), "into the main checkout, then close it", u.magenta, "merge", id, "--yes")
		add(&out, fmt.tprintf("Close %s", name), "", u.red, "close", id)
	}
	if q != "" {
		append(&out, Pal_Item{label = fmt.tprintf("Add task: %s", q), hint = "queue it", kind = .Ctl, args = slice.clone([]string{"task", "add", q}, context.temp_allocator), color = u.yellow})
	}
	keep := make([dynamic]Pal_Item, context.temp_allocator)
	for &it in out {
		if strings.has_prefix(it.label, "Add task") {
			it.score = -1000
			append(&keep, it)
			continue
		}
		it.score = fuzzy(q, it.label)
		if it.score >= 0 do append(&keep, it)
	}
	slice.stable_sort_by(keep[:], proc(a, b: Pal_Item) -> bool {return a.score > b.score})
	return keep[:]
}

@(private = "file")
run_item :: proc(app: ^App, it: Pal_Item) {
	switch it.kind {
	case .Go:
		if ws := space_of(app, it.node); ws != nil {
			if app.ov.open {
				open_node(app, ws)
			} else {
				switch_space(app, space_index(app, ws))
			}
		}
	case .Overview:
		overview_toggle(app)
	case .Timeline:
		if !app.ov.open do overview_toggle(app)
		app.ov.timeline = true
		app.ov.timeline_t0 = fx_now()
	case .Waiting:
		jump_waiting(app)
	case .New:
		ws := new_workspace(app, activate = !app.ov.open)
		if ws != nil && app.ov.open do app.ov.sel = ws
	case .New_Agent:
		ws := new_workspace(app, activate = !app.ov.open, agent = true)
		if ws != nil && app.ov.open do app.ov.sel = ws
	case .Reload:
		config_reload(app)
	case .Projects:
		projects_open(app)
	case .Project:
		open_project(app, it.args[0])
	case .Record:
		args := []string{"record", "start"}
		if app.rec.dir != "" {
			y, mo, d := time.date(time.now())
			h, mi, s := time.clock(time.now())
			args = {"record", "stop", fmt.tprintf("%s/votty-%04d%02d%02d-%02d%02d%02d.gif", os.get_env("HOME", context.temp_allocator), y, int(mo), d, h, mi, s)}
		}
		res := ctl_handle(app, args)
		set_toast(app, res.body if !res.ok || args[1] == "stop" else "recording the overview")
	case .Ctl:
		for a in it.args do if a == "--wait" do return
		switch it.args[0] {
		case "ask", "wait", "events", "run":
			set_toast(app, fmt.tprintf("%s needs a terminal: use votty ctl", it.args[0]))
			return
		}
		res := ctl_handle(app, it.args)
		body := strings.trim_space(res.body)
		if !res.ok {
			set_toast(app, body if body != "" else "failed")
		} else if body != "" {
			set_toast(app, strings.split_lines(body, context.temp_allocator)[0])
		}
	}
}

palette_key :: proc(app: ^App, key: i32, m: term.Mods) {
	p := &app.pal
	app.dirty = true
	switch key {
	case glfw.KEY_ESCAPE:
		p.open = false
	case glfw.KEY_ENTER, glfw.KEY_KP_ENTER:
		list := items(app)
		p.open = false
		if len(list) > 0 do run_item(app, list[clamp(p.sel, 0, len(list) - 1)])
	case glfw.KEY_TAB:
		if .Shift in m {
			p.sel = max(p.sel - 1, 0)
		} else {
			list := items(app)
			p.sel = min(p.sel + 1, max(len(list) - 1, 0))
		}
	case glfw.KEY_DOWN:
		list := items(app)
		p.sel = min(p.sel + 1, max(len(list) - 1, 0))
	case glfw.KEY_UP:
		p.sel = max(p.sel - 1, 0)
	case glfw.KEY_BACKSPACE:
		n := len(p.query)
		for n > 0 {
			n -= 1
			if p.query[n] & 0xc0 != 0x80 do break
		}
		resize(&p.query, n)
		p.sel = 0
	case:
		if config.lookup_binding(&app.cfg, key, m) == .Paste {
			for r in glfw.GetClipboardString(app.win) {
				if !unicode.is_print(r) do continue
				b, n := utf8.encode_rune(r)
				append(&p.query, ..b[:n])
			}
			p.sel = 0
		}
	}
}

palette_char :: proc(app: ^App, ch: rune) {
	if !unicode.is_print(ch) do return
	b, n := utf8.encode_rune(ch)
	append(&app.pal.query, ..b[:n])
	app.pal.sel = 0
	app.dirty = true
}

draw_palette :: proc(app: ^App, w, h: int) {
	p := &app.pal
	if !p.open do return
	r := &app.r
	f := &app.f
	u := ui(app)
	e := ease_out(f32((fx_now() - p.t0) / 0.18)) if animate(app) else 1
	if e < 1 do app.dirty = true
	gfx.push_rect(r, 0, 0, f32(w), f32(h), gfx.pack(0x000000, 0.35 * e))
	gfx.flush_rects(r, .Solid)
	list := items(app)
	p.sel = clamp(p.sel, 0, max(len(list) - 1, 0))
	rows := min(len(list), 10)
	lh := f32(f.cell_h) + 10
	pw := min(f32(w) * 0.6, f32(f.cell_w * 90))
	ph := lh * f32(rows) + lh + 26
	px := (f32(w) - pw) / 2
	py := f32(h) * 0.16 - 8 * (1 - e)
	gfx.push_rect(r, px, py, pw, ph, gfx.pack(u.card, e))
	gfx.push_rect(r, px + 1, py + lh + 12, pw - 2, 1, gfx.pack(u.line, e))
	box(r, px, py, pw, ph, gfx.pack(u.cyan, e))
	first := max(p.sel - rows + 1, 0)
	for i in 0 ..< rows {
		if first + i != p.sel do continue
		gfx.push_rect(r, px + 1, py + lh + 18 + lh * f32(i), pw - 2, lh, gfx.pack(list[first + i].color, e))
	}
	gfx.flush_rects(r, .Solid)
	q := string(p.query[:])
	nx := gfx.draw_text(r, f, px + 22, py + 15, "›", gfx.pack(u.cyan, e))
	if q == "" {
		hint := "open a recent project with its nodes" if p.projects else "go to a node, run an action, add a task, or > ctl command"
		gfx.draw_text(r, f, nx + f32(f.cell_w), py + 15, hint, gfx.pack(u.faint, e), px + pw - 20)
	} else {
		cx := gfx.draw_text(r, f, nx + f32(f.cell_w), py + 15, q, gfx.pack(u.fg, e), px + pw - 20)
		if app.blink_on {
			gfx.push_rect(r, cx + 1, py + 15, f32(f.cell_w), f32(f.cell_h), gfx.pack(u.fg, 0.8 * e))
			gfx.flush_rects(r, .Solid)
		}
	}
	for i in 0 ..< rows {
		it := list[first + i]
		y := py + lh + 18 + lh * f32(i) + 5
		hx := px + pw - 24 - f32(gfx.text_width(f, it.hint))
		on := first + i == p.sel
		bx := gfx.draw_text(r, f, px + 22, y, "▌", gfx.pack(u.bg if on else it.color, e))
		gfx.draw_text(r, f, bx + 4, y, it.label, gfx.pack(u.bg if on else u.fg, e), hx - 12)
		gfx.draw_text(r, f, hx, y, it.hint, gfx.pack(u.bg if on else u.faint, e))
	}
	if len(list) == 0 do gfx.draw_text(r, f, px + 22, py + lh + 23, "no saved project yet: start votty inside one" if p.projects && q == "" else "nothing matches", gfx.pack(u.faint, e))
	gfx.flush_glyphs(r, f)
}

// a project opens in its own window; a window that is just one fresh node makes way for it
open_project :: proc(app: ^App, root: string) {
	if root == app.project do return
	spawn_detached({"sh", "-c", "cd \"$1\" && exec \"$2\"", "sh", root, self_exe()})
	if app.project == "" && len(app.spaces) == 1 && app.spaces[0].finished == 0 && len(app.spaces[0].tabs) == 1 do quit_requested = true
}
