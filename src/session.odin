package main

import "git"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "term"

// one record per line, fields split by tabs with \ escapes:
//   node ID X Y NAME           a workspace on the canvas
//   tab ID TREE...             a tab of that node: L CWD for a pane, S STACK RATIO then both children
//   edge FROM TO KIND COMMAND
//   tag ID TAG | watch ID QUIET_NS MAX_NS REPEAT TOKENS | board KEY TEXT
//   task ID STATE NODE TAG AFTER TEXT RESULT
//   rule ID EVENT TARGET MAX FIRED COMMAND...
//   resume ID TAB COMMAND      an agent to bring back in that tab
//   plan DONE NODE TEXT
//   goal AGENT CHECK MAX ROUNDS DONE TEXT COMMAND
//   trigger ID KIND ARG COMMAND...
//   current ID
// the first line, root PATH, names the project the file belongs to
state_dir :: proc() -> string {
	if x := os.get_env("XDG_STATE_HOME", context.temp_allocator); x != "" do return fmt.tprintf("%s/votty", x)
	return fmt.tprintf("%s/.local/state/votty", os.get_env("HOME", context.temp_allocator))
}

// every project keeps its own nodes, in a file named after its root
session_path :: proc(root: string) -> string {
	return fmt.tprintf("%s/projects/%16x", state_dir(), hash.fnv64a(transmute([]u8)root))
}

// the repository a directory belongs to, or the directory; empty for the home directory and /
project_root :: proc(dir: string) -> string {
	if dir == "" do return ""
	root := dir
	if top, code := git.run_capture({"git", "-C", dir, "rev-parse", "--show-toplevel"}); code == 0 && top != "" do root = strings.trim_space(top)
	home := os.get_env("HOME", context.temp_allocator)
	if root == "/" || strings.trim_right(root, "/") == strings.trim_right(home, "/") do return ""
	return root
}

Project :: struct {
	root:  string,
	nodes: int,
	used:  time.Time,
}

// saved projects, most recently used first
projects_list :: proc() -> []Project {
	out := make([dynamic]Project, context.temp_allocator)
	fis, err := os.read_all_directory_by_path(fmt.tprintf("%s/projects", state_dir()), context.temp_allocator)
	if err != nil do return nil
	for fi in fis {
		data, rerr := os.read_entire_file(fi.fullpath, context.temp_allocator)
		if rerr != nil do continue
		text := string(data)
		p := Project{used = fi.modification_time}
		for line in strings.split_lines_iterator(&text) {
			if strings.has_prefix(line, "root\t") do p.root = unfield(line[5:])
			if strings.has_prefix(line, "node\t") do p.nodes += 1
		}
		if p.root != "" && os.is_dir(p.root) do append(&out, p)
	}
	slice.sort_by(out[:], proc(a, b: Project) -> bool {return time.diff(b.used, a.used) > 0})
	return out[:]
}

// the single session file of older versions becomes the session of the project its first node was in
session_migrate :: proc() {
	old := fmt.tprintf("%s/session", state_dir())
	data, err := os.read_entire_file(old, context.temp_allocator)
	if err != nil do return
	text := string(data)
	root := ""
	for line in strings.split_lines_iterator(&text) {
		f := strings.split(line, "\t", context.temp_allocator)
		if f[0] == "tab" && len(f) > 3 && f[2] == "L" {
			root = project_root(unfield(f[3]))
			break
		}
	}
	if root == "" do return
	path := session_path(root)
	if !os.exists(path) {
		os.make_directory_all(path[:strings.last_index_byte(path, '/')])
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, "root")
		field(&sb, root)
		strings.write_byte(&sb, '\n')
		strings.write_bytes(&sb, data)
		if os.write_entire_file(path, transmute([]u8)strings.to_string(sb)) != nil do return
	}
	os.rename(old, fmt.tprintf("%s.old", old))
}

field :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '\t')
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\\':
			strings.write_string(sb, "\\\\")
		case '\t':
			strings.write_string(sb, "\\t")
		case '\n':
			strings.write_string(sb, "\\n")
		case:
			strings.write_byte(sb, s[i])
		}
	}
}

unfield :: proc(s: string) -> string {
	if strings.index_byte(s, '\\') < 0 do return s
	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			i += 1
			switch s[i] {
			case 't':
				strings.write_byte(&sb, '\t')
			case 'n':
				strings.write_byte(&sb, '\n')
			case:
				strings.write_byte(&sb, s[i])
			}
			continue
		}
		strings.write_byte(&sb, s[i])
	}
	return strings.to_string(sb)
}

@(private = "file")
write_tree :: proc(sb: ^strings.Builder, n: ^Node) {
	if n.pane != nil {
		field(sb, "L")
		field(sb, term.pty_cwd(n.pane.pty, context.temp_allocator))
		return
	}
	field(sb, "S")
	field(sb, "1" if n.stack else "0")
	field(sb, fmt.tprintf("%.3f", n.ratio))
	write_tree(sb, n.kids[0])
	write_tree(sb, n.kids[1])
}

session_save :: proc(app: ^App) {
	if app.project == "" do return
	// closing every node means the next start is a fresh one
	if len(app.spaces) == 0 {
		os.remove(session_path(app.project))
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "root")
	field(&sb, app.project)
	strings.write_byte(&sb, '\n')
	for ws in app.spaces {
		strings.write_string(&sb, "node")
		field(&sb, fmt.tprintf("%d", ws.id))
		field(&sb, fmt.tprintf("%.0f", ws.pos.x))
		field(&sb, fmt.tprintf("%.0f", ws.pos.y))
		field(&sb, string(ws.name[:]))
		strings.write_byte(&sb, '\n')
		for t in ws.tags {
			strings.write_string(&sb, "tag")
			field(&sb, fmt.tprintf("%d", ws.id))
			field(&sb, t)
			strings.write_byte(&sb, '\n')
		}
		if w := ws.watch; w.quiet > 0 || w.max > 0 || w.repeat > 0 || w.tokens > 0 {
			fmt.sbprintf(&sb, "watch\t%d\t%d\t%d\t%d\t%d\n", ws.id, i64(w.quiet), i64(w.max), w.repeat, w.tokens)
		}
		if ws.agent_at != .None && len(ws.resume) > 0 {
			fmt.sbprintf(&sb, "resume\t%d\t%d", ws.id, ws.resume_tab)
			field(&sb, string(ws.resume[:]))
			strings.write_byte(&sb, '\n')
		}
		for t in ws.tabs {
			strings.write_string(&sb, "tab")
			field(&sb, fmt.tprintf("%d", ws.id))
			write_tree(&sb, t.root)
			strings.write_byte(&sb, '\n')
		}
	}
	for e in app.edges {
		strings.write_string(&sb, "edge")
		field(&sb, fmt.tprintf("%d", e.from))
		field(&sb, fmt.tprintf("%d", e.to))
		kinds := [Edge_Kind]string {
			.Pipe  = "pipe",
			.After     = "after",
			.Pipe_Fail = "pipe-fail",
			.Runs      = "runs",
		}
		field(&sb, kinds[e.kind])
		field(&sb, string(e.command[:]))
		strings.write_byte(&sb, '\n')
	}
	for p in app.plan {
		fmt.sbprintf(&sb, "plan\t%d\t%d", 1 if p.done else 0, p.node)
		field(&sb, p.text)
		strings.write_byte(&sb, '\n')
	}
	for e in app.board {
		strings.write_string(&sb, "board")
		field(&sb, e.key)
		field(&sb, e.text)
		strings.write_byte(&sb, '\n')
	}
	words := TASK_WORDS
	for t in app.tasks {
		fmt.sbprintf(&sb, "task\t%d\t%s\t%d", t.id, words[t.state], t.node)
		field(&sb, t.tag)
		after := make([dynamic]string, context.temp_allocator)
		for a in t.after do append(&after, fmt.tprintf("%d", a))
		field(&sb, strings.join(after[:], ",", context.temp_allocator))
		field(&sb, t.text)
		field(&sb, t.result)
		strings.write_byte(&sb, '\n')
	}
	for g in app.goals {
		fmt.sbprintf(&sb, "goal\t%d\t%d\t%d\t%d\t%d", g.agent, g.check, g.max, g.rounds, 1 if g.done else 0)
		field(&sb, g.text)
		field(&sb, g.cmd)
		strings.write_byte(&sb, '\n')
	}
	for t in app.triggers {
		fmt.sbprintf(&sb, "trigger\t%d", t.id)
		field(&sb, t.kind)
		field(&sb, t.arg)
		for a in t.action do field(&sb, a)
		strings.write_byte(&sb, '\n')
	}
	flows_save(app, &sb)
	for r in app.rules {
		fmt.sbprintf(&sb, "rule\t%d", r.id)
		field(&sb, r.event)
		field(&sb, r.target)
		fmt.sbprintf(&sb, "\t%d\t%d", r.max, r.fired)
		for a in r.action do field(&sb, a)
		strings.write_byte(&sb, '\n')
	}
	if ws := cur_space(app); ws != nil do fmt.sbprintf(&sb, "current\t%d\n", ws.id)
	path := session_path(app.project)
	dir := path[:strings.last_index_byte(path, '/')]
	os.make_directory_all(dir)
	// write then rename so a crash never leaves half a session
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, transmute([]u8)strings.to_string(sb)) != nil do return
	os.rename(tmp, path)
}

@(private = "file")
Tree_Reader :: struct {
	fields: []string,
	at:     int,
}

@(private = "file")
next :: proc(r: ^Tree_Reader) -> (string, bool) {
	if r.at >= len(r.fields) do return "", false
	r.at += 1
	return unfield(r.fields[r.at - 1]), true
}

// builds a layout tree; leaves open shells in their saved directories
@(private = "file")
read_tree :: proc(app: ^App, r: ^Tree_Reader, depth := 0) -> ^Node {
	if depth > 32 do return nil
	kind, ok := next(r)
	if !ok do return nil
	switch kind {
	case "L":
		cwd, cok := next(r)
		if !cok do return nil
		if !os.is_dir(cwd) do cwd = ""
		_, _, w, h := tab_area(app)
		return make_leaf(app, w, h, cwd)
	case "S":
		stack_s, sok := next(r)
		ratio_s, rok := next(r)
		if !sok || !rok do return nil
		a := read_tree(app, r, depth + 1)
		b := read_tree(app, r, depth + 1)
		// a side that failed to open collapses into the other
		if a == nil || b == nil do return a if a != nil else b
		n := new(Node)
		n.stack = stack_s == "1"
		ratio, _ := strconv.parse_f32(ratio_s)
		n.ratio = clamp(ratio, 0.1, 0.9)
		n.kids = {a, b}
		a.parent = n
		b.parent = n
		return n
	}
	return nil
}

@(private = "file")
first_leaf :: proc(n: ^Node) -> ^Node {
	n := n
	for n.pane == nil do n = n.kids[0]
	return n
}

// rebuilds the saved nodes; false when there was nothing usable
session_load :: proc(app: ^App) -> bool {
	if app.project == "" do return false
	data, err := os.read_entire_file(session_path(app.project), context.temp_allocator)
	if err != nil do return false
	current := -1
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		f := strings.split(line, "\t", context.temp_allocator)
		switch f[0] {
		case "node":
			if len(f) < 5 do continue
			id, ok := strconv.parse_int(f[1])
			if !ok || id <= 0 || space_of(app, id) != nil do continue
			x, _ := strconv.parse_f32(f[2])
			y, _ := strconv.parse_f32(f[3])
			ws := new(Workspace)
			ws.id = id
			ws.pos = {x, y}
			append(&ws.name, unfield(f[4]))
			append(&app.spaces, ws)
			app.next_id = max(app.next_id, id)
		case "tab":
			if len(f) < 3 do continue
			id, _ := strconv.parse_int(f[1])
			ws := space_of(app, id)
			if ws == nil do continue
			app.space = space_index(app, ws)
			r := Tree_Reader{f[2:], 0}
			root := read_tree(app, &r)
			if root == nil do continue
			for l in tab_panes_of(root) do l.pane.space = ws
			t := new(Tab)
			t.root = root
			t.focus = first_leaf(root)
			append(&ws.tabs, t)
		case "tag":
			if len(f) < 3 do continue
			id, _ := strconv.parse_int(f[1])
			if ws := space_of(app, id); ws != nil {
				tag := unfield(f[2])
				add_tag(ws, tag)
				// agent nodes come back routing their commands again
				if tag == "agent" do ws.agent = true
			}
		case "watch":
			if len(f) < 5 do continue
			id, _ := strconv.parse_int(f[1])
			ws := space_of(app, id)
			if ws == nil do continue
			q, _ := strconv.parse_i64(f[2])
			mx, _ := strconv.parse_i64(f[3])
			rp, _ := strconv.parse_int(f[4])
			ws.watch = {quiet = time.Duration(q), max = time.Duration(mx), repeat = rp}
			if len(f) > 5 do ws.watch.tokens, _ = strconv.parse_int(f[5])
		case "board":
			if len(f) < 3 do continue
			board_set(app, unfield(f[1]), unfield(f[2]), 0)
		case "edge":
			if len(f) < 5 do continue
			from, _ := strconv.parse_int(f[1])
			to, _ := strconv.parse_int(f[2])
			kind := Edge_Kind.After
			if f[3] == "pipe" do kind = .Pipe
			if f[3] == "runs" do kind = .Runs
			if f[3] == "pipe-fail" do kind = .Pipe_Fail
			add_edge(app, from, to, kind, unfield(f[4]))
		case "task":
			if len(f) < 8 do continue
			id, ok := strconv.parse_int(f[1])
			if !ok || task_of(app, id) != nil do continue
			after := make([dynamic]int, context.temp_allocator)
			for a in strings.split(f[5], ",", context.temp_allocator) do if n, aok := strconv.parse_int(a); aok do append(&after, n)
			t := task_add(app, id, unfield(f[6]), unfield(f[4]), after[:])
			t.result = strings.clone(unfield(f[7]))
			for w, st in TASK_WORDS do if w == f[2] do t.state = st
			t.node, _ = strconv.parse_int(f[3])
		case "flow", "finst", "flowmax":
			flows_load_line(app, f)
		case "rule":
			if len(f) < 7 do continue
			id, ok := strconv.parse_int(f[1])
			if !ok do continue
			action := make([]string, len(f) - 6, context.temp_allocator)
			for a, i in f[6:] do action[i] = unfield(a)
			mx, _ := strconv.parse_int(f[4])
			fired, _ := strconv.parse_int(f[5])
			if rid, _ := rule_add(app, id, unfield(f[2]), unfield(f[3]), action, mx); rid > 0 do app.rules[len(app.rules) - 1].fired = fired
		case "goal":
			if len(f) < 8 do continue
			g: Goal
			g.agent, _ = strconv.parse_int(f[1])
			g.check, _ = strconv.parse_int(f[2])
			g.max, _ = strconv.parse_int(f[3])
			g.rounds, _ = strconv.parse_int(f[4])
			g.done = f[5] == "1"
			g.text, g.cmd = strings.clone(unfield(f[6])), strings.clone(unfield(f[7]))
			append(&app.goals, g)
		case "trigger":
			if len(f) < 5 do continue
			id, ok := strconv.parse_int(f[1])
			if !ok do continue
			action := make([]string, len(f) - 4, context.temp_allocator)
			for a, i in f[4:] do action[i] = unfield(a)
			trigger_add(app, id, unfield(f[2]), unfield(f[3]), action)
		case "plan":
			if len(f) < 4 do continue
			node, _ := strconv.parse_int(f[2])
			append(&app.plan, Plan_Item{strings.clone(unfield(f[3])), node, f[1] == "1"})
		case "resume":
			if len(f) < 4 do continue
			id, _ := strconv.parse_int(f[1])
			ws := space_of(app, id)
			if ws == nil do continue
			ws.resume_tab, _ = strconv.parse_int(f[2])
			append(&ws.resume, unfield(f[3]))
			ws.resume_due = true
		case "current":
			if len(f) > 1 do current, _ = strconv.parse_int(f[1])
		}
	}
	// nodes whose tabs all failed to open are dropped
	#reverse for ws, i in app.spaces {
		if len(ws.tabs) > 0 do continue
		remove_edges(app, ws.id)
		ordered_remove(&app.spaces, i)
		free_space(ws)
	}
	if len(app.spaces) == 0 do return false
	app.space = 0
	if ws := space_of(app, current); ws != nil do app.space = space_index(app, ws)
	layout(app)
	return true
}

tab_panes_of :: proc(root: ^Node) -> []^Node {
	nodes := make([dynamic]^Node, context.temp_allocator)
	leaves(root, &nodes)
	return nodes[:]
}
