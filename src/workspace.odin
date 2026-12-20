package main

import "gfx"
import "git"
import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "term"
import "vendor:glfw"

GAP :: 2

// binary layout tree; leaves own a pane
Node :: struct {
	parent:     ^Node,
	pane:       ^Pane,
	stack:      bool, // children laid out top and bottom
	ratio:      f32,
	kids:       [2]^Node,
	x, y, w, h: int,
}

Tab :: struct {
	root:  ^Node,
	focus: ^Node,
}

// a workspace is a node on the overview canvas
Workspace :: struct {
	tabs:      [dynamic]^Tab,
	cur:       int,
	id:        int, // stable, used by votty ctl
	name:      [dynamic]u8,
	pos:       [2]f32, // canvas position at zoom 1
	attention: bool, // something happened the user has not seen
	note:      [dynamic]u8, // last notification text
	exit_code: int,
	has_exit:  bool,
	finished:  int, // commands finished in this node
	duration:  time.Duration,
	history:   [dynamic]Cmd_Record,
	ask:       Question,
	watch:     Watch,
	diff:      git.Diff_Stat,
	diff_ok:   bool,
	diff_at:   time.Tick,
	tags:      [dynamic]string,
	agent:     bool, // panes get the votty-sh $SHELL so commands show up in a runs node
	agent_at:  Agent_State, // reported by the agent's own hooks
	screen_agent: bool, // an agent without hooks, whose state is read off its screen
	screen_miss:  int,
	screen_asking: bool,
	turn_at:   time.Tick,
	turn_time: time.Time,
	fx:        Node_Fx,
	tokens:    int, // the agent's session so far: input, output and cache writes
	resume:     [dynamic]u8, // the command that brings the agent's conversation back after a restart
	resume_tab: int,
	resume_due: bool, // typed into resume_tab once its shell shows a prompt
	inbox:      [dynamic]string, // messages from other nodes the agent has not seen yet
	trust_until: time.Tick, // a spawned agent's folder trust question is answered until then
	recap_tokens: int, // tokens already counted in the recap
	result:       [dynamic]u8, // what the node hands to the next stage, usually JSON
	result_seq:   int,
}

Agent_State :: enum u8 {
	None,
	Working,
	Idle,
}

Board_Entry :: struct {
	key:  string,
	text: string,
	by:   int, // node that wrote it, 0 for outside votty
	at:   time.Time,
}

board_set :: proc(app: ^App, key, text: string, by: int) {
	for &e in app.board do if e.key == key {
		delete(e.text)
		e.text = strings.clone(text)
		e.by, e.at = by, time.now()
		return
	}
	append(&app.board, Board_Entry{strings.clone(key), strings.clone(text), by, time.now()})
}

board_remove :: proc(app: ^App, key: string) -> bool {
	for e, i in app.board do if e.key == key {
		delete(e.key)
		delete(e.text)
		ordered_remove(&app.board, i)
		return true
	}
	return false
}

board_free :: proc(app: ^App) {
	for e in app.board {
		delete(e.key)
		delete(e.text)
	}
	delete(app.board)
	for p in app.plan do delete(p.text)
	delete(app.plan)
}

Plan_Item :: struct {
	text: string,
	node: int, // the node doing it; its merge ticks the item
	done: bool,
}

plan_done_for :: proc(app: ^App, node: int) {
	for &p in app.plan do if p.node == node do p.done = true
	app.dirty = true
}

has_tag :: proc(ws: ^Workspace, tag: string) -> bool {
	for t in ws.tags do if t == tag do return true
	return false
}

add_tag :: proc(ws: ^Workspace, tag: string) {
	if tag != "" && !has_tag(ws, tag) do append(&ws.tags, strings.clone(tag))
}

remove_tag :: proc(ws: ^Workspace, tag: string) {
	for t, i in ws.tags do if t == tag {
		delete(t)
		ordered_remove(&ws.tags, i)
		return
	}
}

// limits that flag a node as stuck; zero means off
Watch :: struct {
	quiet:        time.Duration, // busy but silent this long
	max:          time.Duration, // one command running this long
	repeat:       int, // the same command failing this many times in a row
	tokens:       int, // an agent using more tokens than this
	tokens_fired: bool,
	quiet_fired:  bool,
	max_fired:    u64, // command start count the max alarm fired for
}

parse_duration :: proc(s: string) -> (time.Duration, bool) {
	if s == "" do return 0, false
	unit := time.Second
	num := s
	switch s[len(s) - 1] {
	case 's':
		num = s[:len(s) - 1]
	case 'm':
		unit, num = time.Minute, s[:len(s) - 1]
	case 'h':
		unit, num = time.Hour, s[:len(s) - 1]
	}
	v, ok := strconv.parse_f64(num)
	if !ok || v < 0 do return 0, false
	return time.Duration(v * f64(unit)), true
}

@(private = "file")
stuck :: proc(app: ^App, ws: ^Workspace, why: string) {
	ws.attention = true
	set_note(ws, why)
	emit_event(app, "stuck", ws, why)
	if !app.focused do glfw.RequestWindowAttention(app.win)
	app.dirty = true
}

// checks every node's watch limits
watch_tick :: proc(app: ^App) {
	triggers_tick(app)
	flows_tick(app)
	record_tick(app)
	for ws in app.spaces {
		if ws.screen_agent do screen_state(app, ws)
		if ws.resume_due do resume_agent(app, ws)
		if len(ws.inbox) > 0 do deliver_inbox(app, ws)
		if ws.trust_until != {} do trust_tick(app, ws)
		w := &ws.watch
		if w.quiet == 0 && w.max == 0 do continue
		t := ws.tabs[ws.cur]
		if t == nil || t.focus == nil do continue
		p := t.focus.pane
		sh := &p.vt.shell
		// busy: a command is running, or a program other than the shell holds the terminal
		running := sh.state == .Running
		prog := term.pty_foreground(p.pty, context.temp_allocator)
		busy := !p.exited && (running || (prog != "" && prog != filepath.base(app.shell)))
		if w.quiet > 0 {
			silent := time.tick_since(last_output(ws))
			if busy && silent >= w.quiet && !w.quiet_fired && ws.agent_at != .Idle {
				w.quiet_fired = true
				stuck(app, ws, fmt.tprintf("no output for %s", short_duration(silent)))
			}
			if silent < w.quiet do w.quiet_fired = false
		}
		if w.max > 0 && running && p.cmd_tick != {} && time.tick_since(p.cmd_tick) >= w.max && w.max_fired != sh.started {
			w.max_fired = sh.started
			stuck(app, ws, fmt.tprintf("command running for %s", short_duration(time.tick_since(p.cmd_tick))))
		}
	}
}

over_budget :: proc(ws: ^Workspace) -> bool {
	return ws.watch.tokens > 0 && ws.tokens > ws.watch.tokens
}

watch_tokens :: proc(app: ^App, ws: ^Workspace) {
	if !over_budget(ws) || ws.watch.tokens_fired do return
	ws.watch.tokens_fired = true
	stuck(app, ws, fmt.tprintf("used %d tokens, over the budget of %d", ws.tokens, ws.watch.tokens))
}

// how many times in a row the last command has failed
failing_streak :: proc(ws: ^Workspace) -> int {
	if len(ws.history) == 0 do return 0
	last := ws.history[len(ws.history) - 1]
	n := 0
	#reverse for e in ws.history {
		if e.exit == 0 || e.command != last.command do break
		n += 1
	}
	return n
}

// after a failure: has the same command failed repeat times in a row?
watch_repeat :: proc(app: ^App, ws: ^Workspace) {
	n := ws.watch.repeat
	if n < 2 || failing_streak(ws) != n do return
	stuck(app, ws, fmt.tprintf("%q failed %d times in a row", ws.history[len(ws.history) - 1].command, n))
}

// a question an agent is blocked on; serial ties the answer to its waiter
Question :: struct {
	serial:  u64,
	text:    [dynamic]u8,
	options: [dynamic]string,
	answer:  [dynamic]u8,
	done:    bool,
	permission: bool, // an agent asks to run a tool; opening the node hands it back to the agent's own prompt
	codex:      bool, // answered by keys into codex's approval prompt instead of a waiting client
}

question_clear :: proc(q: ^Question) {
	for o in q.options do delete(o)
	clear(&q.options)
	clear(&q.text)
	q.serial = 0
	q.permission, q.codex = false, false
}

// gives the pending question its answer; the waiting ctl client gets it on the next pass
answer_question :: proc(app: ^App, ws: ^Workspace, text: string) -> bool {
	q := &ws.ask
	if q.serial == 0 do return false
	clear(&q.answer)
	append(&q.answer, text)
	q.done = true
	ws.attention = false
	set_note(ws, fmt.tprintf("answered: %s", text))
	emit_event(app, "answered", ws, text)
	app.dirty = true
	return true
}

Cmd_Record :: struct {
	command:  string,
	started:  time.Time,
	duration: time.Duration,
	exit:     int,
}

HISTORY_MAX :: 200

record_command :: proc(ws: ^Workspace, command: string, started: time.Time, duration: time.Duration, exit: int) {
	if len(ws.history) >= HISTORY_MAX {
		delete(ws.history[0].command)
		ordered_remove(&ws.history, 0)
	}
	append(&ws.history, Cmd_Record{strings.clone(command), started, duration, exit})
}

Node_Status :: enum u8 {
	Idle,
	Running,
	Done,
	Failed,
	Waiting,
}

// what a node shows on the overview, from its panes
space_status :: proc(ws: ^Workspace) -> (st: Node_Status, progress: term.Progress) {
	running := false
	for t in ws.tabs do for n in tab_panes(t) {
		p := n.pane
		sh := &p.vt.shell
		if sh.state == .Running || (sh.state == .Unknown && time.tick_since(p.out_tick) < 1500 * time.Millisecond && p.out_tick != {}) do running = true
		if p.vt.progress.state != 0 do progress = p.vt.progress
	}
	for t in ws.tabs do if tab_running(t) do running = true
	switch {
	case ws.attention:
		st = .Waiting
	case ws.agent_at == .Idle:
		st = .Done
	case running, ws.agent_at == .Working:
		st = .Running
	case ws.has_exit:
		st = .Done if ws.exit_code == 0 else .Failed
	}
	return
}

space_of :: proc(app: ^App, id: int) -> ^Workspace {
	for ws in app.spaces do if ws.id == id do return ws
	return nil
}

space_index :: proc(app: ^App, ws: ^Workspace) -> int {
	for s, i in app.spaces do if s == ws do return i
	return -1
}

free_space :: proc(ws: ^Workspace) {
	for t in ws.tags do delete(t)
	delete(ws.tags)
	question_clear(&ws.ask)
	delete(ws.ask.options)
	delete(ws.ask.text)
	delete(ws.ask.answer)
	for h in ws.history do delete(h.command)
	delete(ws.history)
	delete(ws.tabs)
	delete(ws.name)
	delete(ws.note)
	delete(ws.resume)
	for m in ws.inbox do delete(m)
	delete(ws.inbox)
	delete(ws.result)
	free(ws)
}

Dir :: enum u8 {
	Left,
	Right,
	Up,
	Down,
}

cur_space :: proc(app: ^App) -> ^Workspace {
	if len(app.spaces) == 0 do return nil
	return app.spaces[app.space]
}

cur_tab :: proc(app: ^App) -> ^Tab {
	ws := cur_space(app)
	if ws == nil || len(ws.tabs) == 0 do return nil
	return ws.tabs[ws.cur]
}

focused :: proc(app: ^App) -> ^Pane {
	t := cur_tab(app)
	if t == nil || t.focus == nil do return nil
	return t.focus.pane
}

leaves :: proc(n: ^Node, out: ^[dynamic]^Node) {
	if n == nil do return
	if n.pane != nil {
		append(out, n)
		return
	}
	leaves(n.kids[0], out)
	leaves(n.kids[1], out)
}

// every pane in every workspace, valid until the next tree change
all_panes :: proc(app: ^App) -> []^Pane {
	nodes := make([dynamic]^Node, context.temp_allocator)
	for ws in app.spaces do for t in ws.tabs do leaves(t.root, &nodes)
	out := make([]^Pane, len(nodes), context.temp_allocator)
	for n, i in nodes do out[i] = n.pane
	return out
}

tab_panes :: proc(t: ^Tab) -> []^Node {
	nodes := make([dynamic]^Node, context.temp_allocator)
	leaves(t.root, &nodes)
	return nodes[:]
}

show_tab_bar :: proc(app: ^App) -> bool {
	if app.cfg.tab_bar != .Auto do return app.cfg.tab_bar == .Always
	return len(app.spaces) > 1 || (cur_space(app) != nil && len(cur_space(app).tabs) > 1)
}

bar_height :: proc(app: ^App) -> int {
	return app.f.cell_h + 4 if show_tab_bar(app) else 0
}

// size a new pane will get when it replaces the whole tab area
tab_area :: proc(app: ^App) -> (x, y, w, h: int) {
	fw, fh := glfw.GetFramebufferSize(app.win)
	bh := bar_height(app)
	return 0, bh, int(fw), int(fh) - bh
}

make_leaf :: proc(app: ^App, w, h: int, cwd := "", command: []string = nil) -> ^Node {
	cols := max((w - 2 * pad(app)) / app.f.cell_w, 1)
	rows := max((h - 2 * pad(app)) / app.f.cell_h, 1)
	p := pane_open(app, cols, rows, cwd, command)
	if p == nil do return nil
	p.space = cur_space(app)
	n := new(Node)
	n.pane = p
	p.node = n
	return n
}

focused_cwd :: proc(app: ^App) -> string {
	p := focused(app)
	if p == nil do return app.cfg.cwd
	return term.pty_cwd(p.pty, context.temp_allocator)
}

new_tab :: proc(app: ^App) -> bool {
	ws := cur_space(app)
	if ws == nil do return false
	cwd := focused_cwd(app)
	// the bar may appear with the second tab
	append(&ws.tabs, new(Tab))
	_, _, w, h := tab_area(app)
	n := make_leaf(app, w, h, cwd)
	if n == nil {
		free(pop(&ws.tabs))
		return false
	}
	t := ws.tabs[len(ws.tabs) - 1]
	t.root = n
	t.focus = n
	ws.cur = len(ws.tabs) - 1
	layout(app)
	return true
}

// opens a node; it becomes the current workspace unless activate is false
new_workspace :: proc(app: ^App, cwd := "", command: []string = nil, name := "", activate := true, agent := false) -> ^Workspace {
	dir := cwd if cwd != "" else focused_cwd(app)
	prev := app.space
	ws := new(Workspace)
	app.next_id += 1
	ws.id = app.next_id
	ws.agent = agent
	if agent do add_tag(ws, "agent")
	append(&ws.name, name if name != "" else fmt.tprintf("node %d", ws.id))
	// place it next to the last node on the canvas
	if len(app.spaces) > 0 {
		last := app.spaces[len(app.spaces) - 1].pos
		ws.pos = {last.x + 500, last.y}
		if ws.pos.x > 1000 do ws.pos = {0, last.y + 380}
	}
	append(&app.spaces, ws)
	app.space = len(app.spaces) - 1
	_, _, w, h := tab_area(app)
	n := make_leaf(app, w, h, dir, command)
	if n == nil {
		pop(&app.spaces)
		free_space(ws)
		app.space = clamp(prev, 0, max(len(app.spaces) - 1, 0))
		return nil
	}
	n.pane.space = ws
	t := new(Tab)
	t.root = n
	t.focus = n
	append(&ws.tabs, t)
	if !activate do app.space = prev
	layout(app)
	emit_event(app, "opened", ws)
	return ws
}

split :: proc(app: ^App, stack: bool) {
	t := cur_tab(app)
	if t == nil || t.focus == nil do return
	old := t.focus
	w := old.w / 2 if !stack else old.w
	h := old.h / 2 if stack else old.h
	n := make_leaf(app, w, h, focused_cwd(app))
	if n == nil do return
	// the old leaf becomes the first child of a new split node
	parent := new(Node)
	parent.parent = old.parent
	parent.stack = stack
	parent.ratio = 0.5
	parent.kids = {old, n}
	if old.parent == nil {
		t.root = parent
	} else {
		k := 0 if old.parent.kids[0] == old else 1
		old.parent.kids[k] = parent
	}
	old.parent = parent
	n.parent = parent
	t.focus = n
	layout(app)
}

// detaches a pane's leaf from its tab and frees the pane; empty tabs and workspaces go too
remove_pane :: proc(app: ^App, p: ^Pane) {
	n := p.node
	for ws, wi in app.spaces {
		for t, ti in ws.tabs {
			found := false
			for l in tab_panes(t) do if l == n do found = true
			if !found do continue
			if n.parent == nil {
				t.root = nil
				t.focus = nil
				free(t)
				ordered_remove(&ws.tabs, ti)
				ws.cur = clamp(ws.cur, 0, max(len(ws.tabs) - 1, 0))
			} else {
				parent := n.parent
				sib := parent.kids[1] if parent.kids[0] == n else parent.kids[0]
				sib.parent = parent.parent
				if parent.parent == nil {
					t.root = sib
				} else {
					k := 0 if parent.parent.kids[0] == parent else 1
					parent.parent.kids[k] = sib
				}
				free(parent)
				if t.focus == n {
					first := sib
					for first.pane == nil do first = first.kids[0]
					t.focus = first
				}
			}
			if len(ws.tabs) == 0 {
				ghost(app, ws)
				if app.ov.sel == ws do app.ov.sel = nil
				emit_event(app, "closed", ws)
				remove_edges(app, ws.id)
				ordered_remove(&app.spaces, wi)
				free_space(ws)
				app.space = clamp(app.space, 0, max(len(app.spaces) - 1, 0))
			}
			if app.drag == p do app.drag = nil
			app.drag_split = nil
			pane_close(app, p)
			free(n)
			layout(app)
			return
		}
	}
}

close_tab :: proc(app: ^App) {
	t := cur_tab(app)
	if t == nil do return
	for l in tab_panes(t) do remove_pane(app, l.pane)
}

close_workspace :: proc(app: ^App) {
	ws := cur_space(app)
	if ws == nil do return
	for len(app.spaces) > 0 && cur_space(app) == ws {
		close_tab(app)
	}
}

layout_node :: proc(app: ^App, n: ^Node, x, y, w, h: int) {
	n.x, n.y, n.w, n.h = x, y, w, h
	if n.pane != nil {
		pane_layout(app, n.pane, x, y, w, h)
		return
	}
	if n.stack {
		h0 := max(int(f32(h - GAP) * n.ratio), 1)
		layout_node(app, n.kids[0], x, y, w, h0)
		layout_node(app, n.kids[1], x, y + h0 + GAP, w, max(h - h0 - GAP, 1))
	} else {
		w0 := max(int(f32(w - GAP) * n.ratio), 1)
		layout_node(app, n.kids[0], x, y, w0, h)
		layout_node(app, n.kids[1], x + w0 + GAP, y, max(w - w0 - GAP, 1), h)
	}
}

layout :: proc(app: ^App) {
	app.dirty = true
	t := cur_tab(app)
	if t == nil || t.root == nil do return
	x, y, w, h := tab_area(app)
	layout_node(app, t.root, x, y, w, h)
	update_title(app)
}

update_title :: proc(app: ^App) {
	p := focused(app)
	title := "votty"
	if p != nil && len(p.vt.title) > 0 do title = string(p.vt.title[:])
	glfw.SetWindowTitle(app.win, strings.clone_to_cstring(title, context.temp_allocator))
}

// the closest pane whose edge touches the focused one in a direction
move_focus :: proc(app: ^App, d: Dir) {
	t := cur_tab(app)
	if t == nil || t.focus == nil do return
	f := t.focus
	best: ^Node
	best_dist, best_overlap := max(int), -1
	for c in tab_panes(t) {
		if c == f do continue
		dist, overlap: int
		switch d {
		case .Left:
			dist = f.x - (c.x + c.w)
			overlap = min(f.y + f.h, c.y + c.h) - max(f.y, c.y)
		case .Right:
			dist = c.x - (f.x + f.w)
			overlap = min(f.y + f.h, c.y + c.h) - max(f.y, c.y)
		case .Up:
			dist = f.y - (c.y + c.h)
			overlap = min(f.x + f.w, c.x + c.w) - max(f.x, c.x)
		case .Down:
			dist = c.y - (f.y + f.h)
			overlap = min(f.x + f.w, c.x + c.w) - max(f.x, c.x)
		}
		if dist < 0 || overlap <= 0 do continue
		if dist < best_dist || (dist == best_dist && overlap > best_overlap) {
			best, best_dist, best_overlap = c, dist, overlap
		}
	}
	if best != nil do focus_node(app, best)
}

focus_node :: proc(app: ^App, n: ^Node) {
	t := cur_tab(app)
	if t == nil || t.focus == n do return
	// panes that asked for focus reports learn about the change
	if t.focus != nil && .Focus_Events in t.focus.pane.vt.modes do term.pty_write(t.focus.pane.pty, transmute([]u8)string("\x1b[O"))
	if .Focus_Events in n.pane.vt.modes do term.pty_write(n.pane.pty, transmute([]u8)string("\x1b[I"))
	t.focus = n
	update_title(app)
	app.dirty = true
}

// moves the nearest divider of the matching orientation
resize_split :: proc(app: ^App, d: Dir) {
	t := cur_tab(app)
	if t == nil || t.focus == nil do return
	stack := d == .Up || d == .Down
	for n := t.focus.parent; n != nil; n = n.parent {
		if n.stack != stack do continue
		delta: f32 = 0.05 if d == .Right || d == .Down else -0.05
		n.ratio = clamp(n.ratio + delta, 0.1, 0.9)
		layout(app)
		return
	}
}

switch_tab :: proc(app: ^App, i: int) {
	ws := cur_space(app)
	if ws == nil || len(ws.tabs) == 0 do return
	ws.cur = (i + len(ws.tabs)) % len(ws.tabs)
	layout(app)
}

switch_space :: proc(app: ^App, i: int) {
	if len(app.spaces) == 0 do return
	app.space = (i + len(app.spaces)) % len(app.spaces)
	ws := app.spaces[app.space]
	// a runs node opens on the command that is running now
	runs := false
	for e in app.edges do if e.kind == .Runs && e.to == ws.id do runs = true
	if runs && !tab_running(ws.tabs[ws.cur]) {
		#reverse for t, ti in ws.tabs do if tab_running(t) {
			ws.cur = ti
			break
		}
	}
	if ws.ask.permission && !ws.ask.done {
		if ws.ask.codex do question_clear(&ws.ask)
		else do answer_question(app, ws, "terminal")
	}
	// looking at a node acknowledges what happened there
	ws.attention = false
	layout(app)
}

pane_at :: proc(app: ^App, x, y: int) -> ^Node {
	t := cur_tab(app)
	if t == nil do return nil
	for n in tab_panes(t) {
		if x >= n.x && x < n.x + n.w && y >= n.y && y < n.y + n.h do return n
	}
	return nil
}

Tab_Hit :: struct {
	x0, x1: f32,
	tab:    int,
}

draw_tab_bar :: proc(app: ^App) {
	clear(&app.tab_hits)
	clear(&app.dot_hits)
	if !show_tab_bar(app) do return
	r := &app.r
	f := &app.f
	u := ui(app)
	fw, _ := glfw.GetFramebufferSize(app.win)
	h := f32(bar_height(app))
	ws := cur_space(app)
	if ws == nil do return
	acc := accent(u, ws.id)
	gfx.push_rect(r, 0, 0, f32(fw), h, gfx.pack(u.head, 1))
	gfx.push_rect(r, 0, h - 1, f32(fw), 1, gfx.pack(u.line, 1))
	gfx.flush_rects(r, .Solid)
	labels := make([dynamic]string, context.temp_allocator)
	for t, i in ws.tabs {
		title := "shell"
		if t.focus != nil && len(t.focus.pane.vt.title) > 0 do title = string(t.focus.pane.vt.title[:])
		title = truncate_runes(title, 24)
		append(&labels, fmt.tprintf("  %d %s  ", i + 1, title))
	}
	// on the right: one dot per node in its state's color, the current one ringed
	d := f32(f.cell_h) * 0.42
	gap := d * 1.25
	name := string(ws.name[:])
	right := f32(gfx.text_width(f, name)) + 16 + f32(len(app.spaces)) * (d + gap)
	sx := f32(fw) - right
	x: f32 = 0
	for l, i in labels {
		w := f32(gfx.text_width(f, l))
		if i == ws.cur do gfx.push_rect(r, x, 0, w, h, gfx.pack(acc, 1))
		append(&app.tab_hits, Tab_Hit{x, x + w, i})
		x += w + 1
	}
	dx := sx
	now := app.fx.now
	for sp, i in app.spaces {
		cx, cy := dx + d / 2, h / 2
		c := fx_color(&sp.fx)
		if sp.fx.seen == .Idle do c = u.faint
		if sp.attention && app.blink_on do c = u.yellow
		if ping := f32(now - sp.fx.ping); ping >= 0 && ping < 0.3 do c = accent(u, sp.id)
		gfx.push_rect(r, cx - d / 2, cy - d / 2, d, d, gfx.pack(c, 1))
		if sp == ws do gfx.push_rect(r, cx - d / 2, cy + d / 2 + 2, d, 2, gfx.pack(acc, 1))
		append(&app.dot_hits, Tab_Hit{dx - gap / 2, dx + d + gap / 2, i})
		dx += d + gap
	}
	gfx.flush_rects(r, .Solid)
	x = 0
	for l, i in labels {
		color := gfx.pack(u.bg, 1) if i == ws.cur else gfx.pack(u.dim, 1)
		x = gfx.draw_text(r, f, x, 2, l, color, sx) + 1
	}
	gfx.draw_text(r, f, dx + 6, 2, name, gfx.pack(acc, 1))
	gfx.flush_glyphs(r, f)
}

draw_borders :: proc(app: ^App) {
	t := cur_tab(app)
	if t == nil do return
	nodes := tab_panes(t)
	if len(nodes) < 2 do return
	r := &app.r
	gfx.no_clip(r)
	for n in nodes {
		if n == t.focus do continue
		gfx.push_rect(r, f32(n.x), f32(n.y), f32(n.w), f32(n.h), gfx.pack(0x000000, 0.18))
	}
	// gaps between panes double as dividers
	f := t.focus
	c := gfx.pack(accent(ui(app), cur_space(app).id), 1)
	gfx.push_rect(r, f32(f.x), f32(f.y), f32(f.w), 1, c)
	gfx.push_rect(r, f32(f.x), f32(f.y + f.h - 1), f32(f.w), 1, c)
	gfx.push_rect(r, f32(f.x), f32(f.y), 1, f32(f.h), c)
	gfx.push_rect(r, f32(f.x + f.w - 1), f32(f.y), 1, f32(f.h), c)
	gfx.flush_rects(r, .Solid)
}

// the split whose divider is under x, y; the gap is widened a little to be grabbable
divider_at :: proc(app: ^App, x, y: int) -> ^Node {
	t := cur_tab(app)
	if t == nil do return nil
	hit :: proc(n: ^Node, x, y: int) -> ^Node {
		if n == nil || n.pane != nil do return nil
		a, b := n.kids[0], n.kids[1]
		SLOP :: 3
		if n.stack {
			if x >= n.x && x < n.x + n.w && y >= a.y + a.h - SLOP && y < b.y + SLOP do return n
		} else {
			if y >= n.y && y < n.y + n.h && x >= a.x + a.w - SLOP && x < b.x + SLOP do return n
		}
		if r := hit(a, x, y); r != nil do return r
		return hit(b, x, y)
	}
	return hit(t.root, x, y)
}

drag_divider :: proc(app: ^App, n: ^Node, x, y: int) {
	r := f32(x - n.x) / f32(max(n.w - GAP, 1)) if !n.stack else f32(y - n.y) / f32(max(n.h - GAP, 1))
	r = clamp(r, 0.1, 0.9)
	if r == n.ratio do return
	n.ratio = r
	layout(app)
}

// refreshes one stale change summary per call, so git never runs for every node in one frame
refresh_diffs :: proc(app: ^App) {
	oldest: ^Workspace
	for ws in app.spaces {
		if time.tick_since(ws.diff_at) < 3 * time.Second do continue
		if oldest == nil || time.tick_diff(ws.diff_at, oldest.diff_at) > 0 do oldest = ws
	}
	if oldest == nil do return
	oldest.diff_at = time.tick_now()
	t := oldest.tabs[oldest.cur]
	if t == nil || t.focus == nil || t.focus.pane.exited do return
	st, ok := git.diff_stat(term.pty_cwd(t.focus.pane.pty, context.temp_allocator))
	if ok != oldest.diff_ok || st != oldest.diff do app.dirty = true
	oldest.diff, oldest.diff_ok = st, ok
}

// opens a node next to ws that pages through its changes against base
open_review :: proc(app: ^App, ws: ^Workspace, base: string) -> (^Workspace, string) {
	t := ws.tabs[ws.cur]
	if t == nil || t.focus == nil do return nil, "node has no pane"
	dir := term.pty_cwd(t.focus.pane.pty, context.temp_allocator)
	if git.git_branch(dir) == "" do return nil, "not in a git repository"
	b := base if base != "" else git.default_base(dir)
	from := git.merge_base(dir, b)
	cmd := []string{"git", "-C", dir, "-c", "color.ui=always", "diff", from}
	rv := new_workspace(app, dir, cmd, fmt.tprintf("review %s", string(ws.name[:])), false)
	if rv == nil do return nil, "cannot open the review node"
	rv.pos = ws.pos + {0, 380}
	return rv, ""
}

// a node paging what the agent changed in one turn, 1 being the newest
open_turn_diff :: proc(app: ^App, ws: ^Workspace, n: int) -> (^Workspace, string) {
	dir := node_dir(ws)
	from, to, label, ok := git.turn_range(dir, ws.id, n)
	if !ok do return nil, "no agent turn saved for this node yet"
	cmd := []string{"git", "-C", dir, "-c", "color.ui=always", "diff", from, to}
	rv := new_workspace(app, dir, cmd, fmt.tprintf("%s: %s", string(ws.name[:]), label), false)
	if rv == nil do return nil, "cannot open the diff node"
	rv.pos = ws.pos + {0, 380}
	return rv, ""
}

// codex shows "esc to interrupt" while it works and "esc to cancel" while it asks;
// two quiet checks in a row end the turn
@(private = "file")
screen_state :: proc(app: ^App, ws: ^Workspace) {
	t := ws.tabs[ws.cur]
	if t == nil || t.focus == nil do return
	vt := t.focus.pane.vt
	top := term.last_line(vt) - vt.rows + 1
	screen := term.selection_text(vt, {top, 0}, {term.last_line(vt), vt.cols - 1}, context.temp_allocator)
	// an approval prompt waits for the user
	asking := strings.contains(screen, "esc to cancel")
	q := &ws.ask
	if q.codex && q.done {
		node_input(app, ws, transmute([]u8)string("\r" if string(q.answer[:]) == "allow" else "\x1b"))
		question_clear(q)
	}
	if asking != ws.screen_asking {
		ws.screen_asking = asking
		if asking && q.serial == 0 {
			app.ask_seq += 1
			q.serial, q.done, q.permission, q.codex = app.ask_seq, false, true, true
			append(&q.text, codex_request(screen))
			append(&q.options, strings.clone("allow"), strings.clone("deny"))
			ws.attention = true
			set_note(ws, string(q.text[:]))
			emit_event(app, "permission", ws, string(q.text[:]))
		} else if !asking {
			if q.codex do question_clear(q)
			ws.attention = false
		}
	}
	working := asking || strings.contains(screen, "esc to interrupt")
	if working {
		ws.screen_miss = 0
		if ws.agent_at != .Working do agent_event(app, ws, "UserPromptSubmit", "")
	} else if ws.agent_at == .Working {
		ws.screen_miss += 1
		if ws.screen_miss >= 2 do agent_event(app, ws, "Stop", "")
	}
	app.dirty = true
}

// the command or change codex wants approved, from its prompt
@(private = "file")
codex_request :: proc(screen: string) -> string {
	s := screen
	for line in strings.split_lines_iterator(&s) {
		l := strings.trim_space(line)
		if strings.has_prefix(l, "$ ") do return l
	}
	return "codex asks for approval"
}

set_resume :: proc(ws: ^Workspace, command: string) {
	clear(&ws.resume)
	append(&ws.resume, command)
	ws.resume_tab = ws.cur
}

@(private = "file")
resume_agent :: proc(app: ^App, ws: ^Workspace) {
	if ws.resume_tab >= len(ws.tabs) || len(ws.resume) == 0 {
		ws.resume_due = false
		return
	}
	t := ws.tabs[ws.resume_tab]
	if t.focus == nil || t.focus.pane.vt.shell.state != .Prompt do return
	ws.resume_due = false
	term.pty_write(t.focus.pane.pty, transmute([]u8)fmt.tprintf("%s\r", string(ws.resume[:])))
}

// an idle agent gets its messages as its next prompt; a busy one picks them up from its hooks
deliver_inbox :: proc(app: ^App, ws: ^Workspace) {
	if ws.agent_at != .Idle || ws.ask.serial != 0 do return
	t := ws.tabs[ws.cur]
	if t == nil || t.focus == nil do return
	out := make([dynamic]u8, context.temp_allocator)
	term.encode_paste(t.focus.pane.vt, take_inbox(ws), &out)
	append(&out, '\r')
	term.pty_write(t.focus.pane.pty, out[:])
}

take_inbox :: proc(ws: ^Workspace) -> string {
	text := strings.join(ws.inbox[:], "\n\n", context.temp_allocator)
	for m in ws.inbox do delete(m)
	clear(&ws.inbox)
	return text
}

tab_running :: proc(t: ^Tab) -> bool {
	for n in tab_panes(t) {
		p := n.pane
		// a pane started with a command has no shell to report it, so it runs until it exits
		if !p.exited && (p.vt.shell.state == .Running || (p.vt.shell.state == .Unknown && len(p.argv) > 0)) do return true
	}
	return false
}

// a runs edge whose target runs a command right now
runs_busy :: proc(app: ^App, e: Edge) -> bool {
	if e.kind != .Runs do return false
	dst := space_of(app, e.to)
	if dst == nil do return false
	for t in dst.tabs do if tab_running(t) do return true
	return false
}
