package main

import "git"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "gfx"

// a flow file names stages that run as agents, commands or questions, each once its needs are done:
//   limit N | budget TOKENS
//   stage NAME [agent=claude|codex|opencode] [model=M] [worktree] [needs=A,B] [each=STAGE|list:A,B|cmd:SHELL]
//              [best=N] [check=CMD] [retries=N] [serial] [onfail=PROMPT] [ask=QUESTION] [run=CMD] [-- PROMPT...]
// prompts, commands and questions fill in {task} {item} {node} {flow} and {result:STAGE}
Flow_Stage :: struct {
	name, agent, model, prompt, run, ask, check, each, onfail: string,
	needs:      []string,
	worktree:   bool,
	serial:     bool,
	retries:    int,
	best:       int,
}

Inst_State :: enum u8 {
	Queued,
	Running,
	Fixing, // a fixer agent works on it before the next try
	Done,
	Failed,
	Dropped, // lost a best-of-N
}

Flow_Inst :: struct {
	stage:   int,
	item:    string,
	src:     int, // the node of the earlier stage this instance works on
	node:    int,
	state:   Inst_State,
	attempt: int,
	result:  string,
	ask:     u64, // a gate's question
	sent:    bool, // a run stage's command was typed
	goal:    bool,
	fixer:   int,
	why:     string, // what failed last
}

Flow :: struct {
	id:        int,
	name:      string,
	file:      string,
	task:      string,
	dir:       string,
	lead:      string,
	home:      int,
	priority:  int,
	limit:         int,
	budget:        int,
	paused:        bool,
	budget_paused: bool,
	ended:         bool,
	stages:        [dynamic]Flow_Stage,
	expanded:      [dynamic]bool,
	listing:       [dynamic]bool, // a stage waiting for its each=cmd: list
	listing_at:    [dynamic]time.Tick,
	insts:         [dynamic]Flow_Inst,
}

flows_free :: proc(app: ^App) {
	for &f in app.flows do flow_free(&f)
	delete(app.flows)
}

@(private = "file")
flow_free :: proc(f: ^Flow) {
	delete(f.name)
	delete(f.file)
	delete(f.task)
	delete(f.dir)
	delete(f.lead)
	stages_free(&f.stages)
	delete(f.expanded)
	delete(f.listing)
	delete(f.listing_at)
	for i in f.insts do inst_free(i)
	delete(f.insts)
}

@(private = "file")
inst_free :: proc(i: Flow_Inst) {
	delete(i.item)
	delete(i.result)
	delete(i.why)
}

@(private = "file")
stage_free :: proc(s: Flow_Stage) {
	for x in ([]string{s.name, s.agent, s.model, s.prompt, s.run, s.ask, s.check, s.each, s.onfail}) do delete(x)
	for n in s.needs do delete(n)
	delete(s.needs)
}

@(private = "file")
stages_free :: proc(stages: ^[dynamic]Flow_Stage) {
	for s in stages do stage_free(s)
	delete(stages^)
}

// reads a flow file; the error names the line
flow_parse :: proc(text: string, stages: ^[dynamic]Flow_Stage, limit, budget: ^int) -> string {
	rest := text
	n := 0
	for raw in strings.split_lines_iterator(&rest) {
		n += 1
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' do continue
		f, qok := split_quoted(line)
		if !qok do return fmt.tprintf("line %d: unbalanced quotes", n)
		switch f[0] {
		case "limit", "budget":
			if len(f) < 2 do return fmt.tprintf("line %d: %s needs a number", n, f[0])
			v, ok := strconv.parse_int(f[1], 10)
			if !ok || v < 0 do return fmt.tprintf("line %d: bad %s", n, f[0])
			if f[0] == "limit" {limit^ = v} else {budget^ = v}
		case "stage":
			if len(f) < 2 do return fmt.tprintf("line %d: stage needs a name", n)
			s := Flow_Stage{name = strings.clone(f[1])}
			needs := make([dynamic]string)
			added := false
			defer if !added {
				s.needs = needs[:]
				stage_free(s)
			}
			for i := 2; i < len(f); i += 1 {
				w := f[i]
				eq := strings.index_byte(w, '=')
				key, val := w, ""
				if eq > 0 do key, val = w[:eq], w[eq + 1:]
				switch key {
				case "--":
					replace(&s.prompt, strings.join(f[i + 1:], " ", context.temp_allocator))
					i = len(f)
				case "agent":
					if val != "claude" && val != "codex" && val != "opencode" do return fmt.tprintf("line %d: agent must be claude, codex or opencode", n)
					replace(&s.agent, val)
				case "model":
					replace(&s.model, val)
				case "run":
					replace(&s.run, val)
				case "ask":
					replace(&s.ask, val)
				case "check":
					replace(&s.check, val)
				case "each":
					replace(&s.each, val)
				case "onfail":
					replace(&s.onfail, val)
				case "needs":
					for x in strings.split(val, ",", context.temp_allocator) do if x != "" do append(&needs, strings.clone(x))
				case "worktree":
					s.worktree = true
				case "serial":
					s.serial = true
				case "retries", "best":
					v, ok := strconv.parse_int(val, 10)
					if !ok || v < 0 || v > 20 do return fmt.tprintf("line %d: bad %s", n, key)
					if key == "retries" {s.retries = v} else {s.best = v}
				case:
					return fmt.tprintf("line %d: unknown option %q", n, w)
				}
			}
			s.needs = needs[:]
			kinds := int(s.prompt != "") + int(s.run != "") + int(s.ask != "")
			append(stages, s)
			added = true
			if kinds != 1 do return fmt.tprintf("line %d: a stage has one of -- PROMPT, run= or ask=", n)
			if s.agent == "" && s.prompt != "" do stages[len(stages) - 1].agent = strings.clone("claude")
		case:
			return fmt.tprintf("line %d: unknown %q; lines are limit, budget or stage", n, f[0])
		}
	}
	if len(stages) == 0 do return "the flow has no stages"
	for s, i in stages {
		for need in s.needs do if stage_index(stages[:], need) < 0 || stage_index(stages[:], need) >= i do return fmt.tprintf("stage %s needs %q, which is not an earlier stage", s.name, need)
		e := s.each
		if e != "" && !strings.has_prefix(e, "list:") && !strings.has_prefix(e, "cmd:") && (stage_index(stages[:], e) < 0 || stage_index(stages[:], e) >= i) do return fmt.tprintf("stage %s: each=%s is not an earlier stage, list: or cmd:", s.name, e)
	}
	return ""
}

@(private = "file")
stage_index :: proc(stages: []Flow_Stage, name: string) -> int {
	for s, i in stages do if s.name == name do return i
	return -1
}

flow_start :: proc(app: ^App, file, task, lead, dir: string, priority: int) -> (^Flow, string) {
	data, err := os.read_entire_file(file, context.temp_allocator)
	if err != nil do return nil, fmt.tprintf("cannot read %s", file)
	f := Flow{priority = priority}
	if e := flow_parse(string(data), &f.stages, &f.limit, &f.budget); e != "" {
		stages_free(&f.stages)
		return nil, e
	}
	app.flow_seq += 1
	f.id = app.flow_seq
	f.name = strings.clone(strings.trim_suffix(filepath.base(file), ".flow"))
	f.file, f.task, f.lead, f.dir = strings.clone(file), strings.clone(task), strings.clone(lead), strings.clone(dir)
	resize(&f.expanded, len(f.stages))
	resize(&f.listing, len(f.stages))
	resize(&f.listing_at, len(f.stages))
	home := new_workspace(app, dir, nil, fmt.tprintf("flow %s", f.name), false)
	if home == nil {
		flow_free(&f)
		return nil, "cannot open the flow node"
	}
	add_tag(home, "flow")
	set_note(home, task)
	f.home = home.id
	append(&app.flows, f)
	return &app.flows[len(app.flows) - 1], ""
}

// how many stage instances hold an agent or a command right now
@(private = "file")
busy :: proc(f: ^Flow, stage := -1) -> int {
	n := 0
	for i in f.insts {
		if stage >= 0 && i.stage != stage do continue
		if (i.state == .Running || i.state == .Fixing) && f.stages[i.stage].ask == "" do n += 1
	}
	return n
}

flows_tick :: proc(app: ^App) {
	// higher priority flows get free slots first when flow_max limits them all
	order := make([dynamic]int, context.temp_allocator)
	for _, i in app.flows do append(&order, i)
	flows := app.flows[:]
	for i := 1; i < len(order); i += 1 do for j := i; j > 0 && flows[order[j]].priority > flows[order[j - 1]].priority; j -= 1 do order[j], order[j - 1] = order[j - 1], order[j]
	total := 0
	for &f in app.flows do total += busy(&f)
	for k in order {
		f := &app.flows[k]
		if f.ended do continue
		if space_of(app, f.home) == nil {
			f.ended = true
			continue
		}
		flow_step(app, f, &total)
	}
}

@(private = "file")
flow_step :: proc(app: ^App, f: ^Flow, total: ^int) {
	home := space_of(app, f.home)
	if f.budget > 0 && !f.paused {
		spent := 0
		for i in f.insts do if ws := space_of(app, i.node); ws != nil do spent += ws.tokens
		if spent > f.budget {
			f.paused = true
			f.budget_paused = true
			flow_say(app, f, fmt.tprintf("paused: %s of %s tokens spent; flow resume %d goes on", short_count(spent), short_count(f.budget), f.id), true)
		}
	}
	for s, si in f.stages {
		if f.expanded[si] do continue
		ready := true
		deps := make([dynamic]string, context.temp_allocator)
		append(&deps, ..s.needs)
		if stage_index(f.stages[:], s.each) >= 0 do append(&deps, s.each)
		for need in deps {
			switch stage_state(f, stage_index(f.stages[:], need)) {
			case .Done:
			case .Failed:
				f.expanded[si] = true
				ready = false
			case .Queued, .Running, .Fixing, .Dropped:
				ready = false
			}
		}
		if ready do expand(app, f, si)
	}
	for &inst in f.insts {
		s := &f.stages[inst.stage]
		switch inst.state {
		case .Queued:
			if f.paused do continue
			if s.ask == "" {
				if f.limit > 0 && busy(f) >= f.limit do continue
				if app.flow_max > 0 && total^ >= app.flow_max do continue
				if s.serial && busy(f, inst.stage) > 0 do continue
				total^ += 1
			}
			inst_start(app, f, &inst)
		case .Running:
			inst_poll(app, f, &inst)
		case .Fixing:
			fx := space_of(app, inst.fixer)
			if fx == nil || (fx.agent_at == .Idle && fx.finished > 0) {
				if fx != nil do close_space(app, fx)
				inst.fixer = 0
				inst.state, inst.sent = .Running, false
			}
		case .Done, .Failed, .Dropped:
		}
	}
	for s, si in f.stages do if s.best > 1 && f.expanded[si] do pick_best(app, f, si)
	if f.ended do return
	all_done := true
	for _, si in f.stages {
		st := stage_state(f, si)
		if st == .Failed {
			f.ended = true
			flow_say(app, f, fmt.tprintf("stage %s failed", f.stages[si].name), true)
			return
		}
		if !f.expanded[si] || (st != .Done) do all_done = false
	}
	if all_done {
		f.ended = true
		flow_say(app, f, "done", false)
	}
	if home != nil do app.dirty = true
}

@(private = "file")
flow_say :: proc(app: ^App, f: ^Flow, text: string, attention: bool) {
	home := space_of(app, f.home)
	if home == nil do return
	set_note(home, fmt.tprintf("%s: %s", f.name, text))
	if attention do home.attention = true
	emit_event(app, "flow", home, fmt.tprintf("%s %s", f.name, text))
}

// a stage is done when every instance is, failed when one gave up, else still going
@(private = "file")
stage_state :: proc(f: ^Flow, si: int) -> Inst_State {
	if si < 0 do return .Failed
	if !f.expanded[si] do return .Queued
	state := Inst_State.Done
	for i in f.insts {
		if i.stage != si do continue
		switch i.state {
		case .Failed:
			if f.stages[si].best <= 1 do return .Failed
		case .Queued, .Running, .Fixing:
			state = .Running
		case .Done, .Dropped:
		}
	}
	if state == .Done && f.stages[si].best > 1 {
		won := false
		for i in f.insts do if i.stage == si && i.state == .Done do won = true
		if !won do return .Failed
	}
	return state
}

// turns a ready stage into its instances, one per item
@(private = "file")
expand :: proc(app: ^App, f: ^Flow, si: int) {
	s := f.stages[si]
	Item :: struct {
		text: string,
		src:  int,
	}
	items := make([dynamic]Item, context.temp_allocator)
	switch {
	case s.each == "":
		append(&items, Item{})
	case strings.has_prefix(s.each, "list:"):
		for x in strings.split(s.each[5:], ",", context.temp_allocator) do if x != "" do append(&items, Item{x, 0})
	case strings.has_prefix(s.each, "cmd:"):
		out := fmt.tprintf("%s/flow-%d-%d-%d.list", integration_dir(), os.get_pid(), f.id, si)
		err_out := fmt.tprintf("%s.err", out)
		if !f.listing[si] {
			f.listing[si] = true
			f.listing_at[si] = time.tick_now()
			os.remove(out)
			os.remove(err_out)
			spawn_detached({"sh", "-c", "if (cd \"$1\" && sh -c \"$2\") > \"$3.tmp\" 2>/dev/null; then mv \"$3.tmp\" \"$3\"; else rm -f \"$3.tmp\"; : > \"$3.err\"; fi", "sh", f.dir, fill(app, f, s.each[4:], {}), out})
			return
		}
		data, err := os.read_entire_file(out, context.temp_allocator)
		if err != nil {
			if _, eerr := os.read_entire_file(err_out, context.temp_allocator); eerr == nil {
				os.remove(err_out)
				f.listing[si] = false
				f.expanded[si] = true
				append(&f.insts, Flow_Inst{stage = si, state = .Failed, why = strings.clone("each=cmd failed")})
				return
			}
			if time.tick_since(f.listing_at[si]) > time.Minute {
				f.listing[si] = false
				f.expanded[si] = true
				append(&f.insts, Flow_Inst{stage = si, state = .Failed, why = strings.clone("each=cmd timed out")})
				return
			}
			return
		}
		os.remove(out)
		f.listing[si] = false
		text := string(data)
		for line in strings.split_lines_iterator(&text) do if l := strings.trim_space(line); l != "" do append(&items, Item{l, 0})
	case:
		src := stage_index(f.stages[:], s.each)
		done := make([dynamic]^Flow_Inst, context.temp_allocator)
		for &i in f.insts do if i.stage == src && i.state == .Done do append(&done, &i)
		if len(done) == 1 && len(result_items(done[0].result)) > 0 {
			for x in result_items(done[0].result) do append(&items, Item{x, done[0].node})
		} else {
			for i in done {
				name := i.item
				if ws := space_of(app, i.node); ws != nil do name = string(ws.name[:])
				append(&items, Item{name, i.node})
			}
		}
	}
	f.expanded[si] = true
	copies := max(s.best, 1)
	for it in items do for _ in 0 ..< copies do append(&f.insts, Flow_Inst{stage = si, item = strings.clone(it.text), src = it.src})
}

// the parts a result lists: {"items": [...]} or a JSON array of strings
@(private = "file")
result_items :: proc(result: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	v, err := json.parse_string(result, allocator = context.temp_allocator)
	if err != nil do return nil
	arr: json.Array
	#partial switch x in v {
	case json.Array:
		arr = x
	case json.Object:
		if a, ok := x["items"].(json.Array); ok do arr = a
	}
	for e in arr {
		#partial switch x in e {
		case json.String:
			append(&out, x)
		case json.Object:
			if t, ok := x["name"].(json.String); ok do append(&out, t)
			else if t2, ok2 := x["title"].(json.String); ok2 do append(&out, t2)
		}
	}
	return out[:]
}

@(private = "file")
fill :: proc(app: ^App, f: ^Flow, text: string, inst: ^Flow_Inst) -> string {
	s := text
	s, _ = strings.replace_all(s, "{task}", f.task, context.temp_allocator)
	s, _ = strings.replace_all(s, "{flow}", f.name, context.temp_allocator)
	if inst != nil {
		s, _ = strings.replace_all(s, "{item}", inst.item, context.temp_allocator)
		node := inst.item
		if src := space_of(app, inst.src); src != nil do node = string(src.name[:])
		s, _ = strings.replace_all(s, "{node}", node, context.temp_allocator)
	}
	pos := 0
	for pos < len(s) {
		rel := strings.index(s[pos:], "{result:")
		if rel < 0 do break
		at := pos + rel
		end := strings.index_byte(s[at:], '}')
		if end < 0 do break
		name := s[at + 8:at + end]
		si := stage_index(f.stages[:], name)
		parts := make([dynamic]string, context.temp_allocator)
		for i in f.insts do if i.stage == si && i.state == .Done && i.result != "" do append(&parts, i.result)
		rep := strings.join(parts[:], "\n", context.temp_allocator)
		s = fmt.tprintf("%s%s%s", s[:at], rep, s[at + end + 1:])
		pos = at + len(rep)
	}
	return s
}

@(private = "file")
inst_name :: proc(f: ^Flow, inst: ^Flow_Inst, index: int) -> string {
	s := f.stages[inst.stage]
	slug := make([dynamic]u8, context.temp_allocator)
	for c in transmute([]u8)inst.item {
		if len(slug) >= 16 do break
		switch c {
		case 'a' ..= 'z', '0' ..= '9':
			append(&slug, c)
		case 'A' ..= 'Z':
			append(&slug, c + 32)
		case:
			if len(slug) > 0 && slug[len(slug) - 1] != '-' do append(&slug, '-')
		}
	}
	name := s.name if len(slug) == 0 else fmt.tprintf("%s-%s", s.name, strings.trim_right(string(slug[:]), "-"))
	if s.best > 1 do name = fmt.tprintf("%s-%d", name, index % s.best + 1)
	return fmt.tprintf("%d-%s", f.id, name)
}

@(private = "file")
inst_start :: proc(app: ^App, f: ^Flow, inst: ^Flow_Inst) {
	s := f.stages[inst.stage]
	home := space_of(app, f.home)
	index := 0
	for &i in f.insts {
		if &i == inst do break
		if i.stage == inst.stage do index += 1
	}
	cwd := f.dir
	if src := space_of(app, inst.src); src != nil do cwd = node_dir(src)
	inst.state = .Running
	switch {
	case s.ask != "":
		if home == nil || home.ask.serial != 0 {
			inst.state = .Queued
			return
		}
		app.ask_seq += 1
		q := &home.ask
		q.serial, q.done = app.ask_seq, false
		append(&q.text, fill(app, f, s.ask, inst))
		append(&q.options, strings.clone("yes"), strings.clone("no"))
		inst.ask = q.serial
		home.attention = true
		set_note(home, string(q.text[:]))
		emit_event(app, "ask", home, string(q.text[:]))
	case s.run != "":
		ws := new_workspace(app, cwd, nil, inst_name(f, inst, index), false)
		if ws == nil {
			inst.state = .Failed
			return
		}
		place(app, f, inst, ws, index)
		inst.node = ws.id
	case:
		prompt := fill(app, f, s.prompt, inst)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, prompt)
		if s.check != "" do fmt.sbprintf(&sb, "\nWhen you finish a turn votty runs `%s`; its failures come back to you as messages until it passes.", s.check)
		strings.write_string(&sb, "\nWhen you are done, leave a short JSON result for the next stages with `votty ctl result set self '<json>'`; to hand out parts of the work, put them in an \"items\" array of strings.")
		ws, err := spawn_agent(app, inst_name(f, inst, index), strings.to_string(sb), cwd, s.worktree, "", s.agent, s.model, f.lead)
		if ws == nil {
			inst.state = .Failed
			replace(&inst.why, err)
			return
		}
		place(app, f, inst, ws, index)
		inst.node = ws.id
		if s.check != "" {
			goal_add(app, ws, prompt, s.check, s.retries + 1, true)
			inst.goal = true
		}
	}
}

@(private = "file")
place :: proc(app: ^App, f: ^Flow, inst: ^Flow_Inst, ws: ^Workspace, index: int) {
	add_tag(ws, fmt.tprintf("flow-%d", f.id))
	if home := space_of(app, f.home); home != nil {
		ws.pos = home.pos + {f32(500 * index), f32(420 * (inst.stage + 1))}
		pulse(app, home.id, ws.id, ui(app).green)
	}
}

@(private = "file")
replace :: proc(s: ^string, v: string) {
	delete(s^)
	s^ = strings.clone(v)
}

@(private = "file")
inst_poll :: proc(app: ^App, f: ^Flow, inst: ^Flow_Inst) {
	s := f.stages[inst.stage]
	if s.ask != "" {
		home := space_of(app, f.home)
		if home == nil || home.ask.serial != inst.ask {
			inst.state = .Queued
			return
		}
		if !home.ask.done do return
		yes := string(home.ask.answer[:]) == "yes"
		question_clear(&home.ask)
		inst.state = .Done if yes else .Failed
		if !yes do replace(&inst.why, "the user said no")
		return
	}
	ws := space_of(app, inst.node)
	if ws == nil {
		// a merged node closes itself; anything else that vanished failed
		if inst.state == .Running do inst.state = .Failed
		return
	}
	if s.run != "" && !inst.sent {
		t := ws.tabs[ws.cur]
		if t == nil || t.focus == nil || t.focus.pane.vt.shell.state != .Prompt do return
		inst.sent = true
		inst.attempt += 1
		node_input(app, ws, transmute([]u8)fmt.tprintf("%s\r", fill(app, f, s.run, inst)))
	}
}

// what happened to a node, for the instance it runs
flow_notice :: proc(app: ^App, kind: string, ws: ^Workspace, extra: string) {
	for &f in app.flows {
		if f.ended do continue
		for &inst in f.insts {
			if inst.node != ws.id || inst.state != .Running do continue
			s := f.stages[inst.stage]
			switch {
			case s.run != "" && kind == "finished" && inst.sent:
				if ws.exit_code == 0 {
					finish(&inst, ws)
				} else if inst.attempt <= s.retries {
					replace(&inst.why, tail_lines(node_output(ws), 40))
					inst.sent = false
					if s.onfail != "" do start_fixer(app, &f, &inst, ws)
				} else {
					inst.state = .Failed
					replace(&inst.why, tail_lines(node_output(ws), 40))
				}
			case s.prompt != "" && inst.goal && kind == "goal":
				if strings.has_prefix(extra, "met") {finish(&inst, ws)} else {
					inst.state = .Failed
					replace(&inst.why, extra)
				}
			case s.prompt != "" && !inst.goal && kind == "finished":
				finish(&inst, ws)
			case kind == "closed":
				inst.state = .Failed
			}
		}
	}
}

@(private = "file")
finish :: proc(inst: ^Flow_Inst, ws: ^Workspace) {
	inst.state = .Done
	replace(&inst.result, string(ws.result[:]))
}

@(private = "file")
start_fixer :: proc(app: ^App, f: ^Flow, inst: ^Flow_Inst, ws: ^Workspace) {
	s := f.stages[inst.stage]
	cwd := node_dir(ws)
	if src := space_of(app, inst.src); src != nil do cwd = node_dir(src)
	task := fmt.tprintf("%s\n`%s` failed in node %s:\n%s", fill(app, f, s.onfail, inst), fill(app, f, s.run, inst), string(ws.name[:]), inst.why)
	fx, _ := spawn_agent(app, fmt.tprintf("%s-fix", string(ws.name[:])), task, cwd, false, "", "claude", "", f.lead)
	if fx == nil do return
	add_tag(fx, fmt.tprintf("flow-%d", f.id))
	fx.pos = ws.pos + {0, 420}
	inst.fixer = fx.id
	inst.state = .Fixing
}

// of the copies that passed, the smallest change wins; the others are closed with their worktrees kept
@(private = "file")
pick_best :: proc(app: ^App, f: ^Flow, si: int) {
	Cand :: struct {
		inst: ^Flow_Inst,
		size: int,
	}
	done := make(map[string]int, context.temp_allocator)
	contested := false
	for i in f.insts {
		if i.stage != si do continue
		if i.state == .Queued || i.state == .Running || i.state == .Fixing do return
		if i.state != .Done do continue
		done[i.item] += 1
		if done[i.item] > 1 do contested = true
	}
	if !contested do return
	groups := make(map[string][dynamic]Cand, context.temp_allocator)
	for &i in f.insts {
		if i.stage != si || i.state != .Done do continue
		size := max(int)
		if ws := space_of(app, i.node); ws != nil {
			dir := node_dir(ws)
			out, _ := git.run_capture({"git", "-C", dir, "diff", "--numstat", git.merge_base(dir, git.default_base(dir))})
			size = 0
			for line in strings.split_lines(out, context.temp_allocator) {
				p := strings.fields(line, context.temp_allocator)
				if len(p) < 2 do continue
				a, _ := strconv.parse_int(p[0])
				d, _ := strconv.parse_int(p[1])
				size += a + d
			}
		}
		if i.item not_in groups do groups[i.item] = make([dynamic]Cand, context.temp_allocator)
		append(&groups[i.item], Cand{&i, size})
	}
	for _, list in groups {
		if len(list) < 2 do continue
		best := 0
		for c, k in list do if c.size < list[best].size do best = k
		for c, k in list {
			if k == best do continue
			c.inst.state = .Dropped
			if ws := space_of(app, c.inst.node); ws != nil do close_space(app, ws)
		}
	}
}

flow_command :: proc(app: ^App, args: ^[dynamic]string) -> Ctl_Result {
	USAGE :: "usage: flow run FILE TASK [--priority N] [--lead NODE] | flow list | flow show ID | flow pause ID | flow resume ID | flow stop ID | flow max N"
	if len(args) < 1 do return {ok = false, body = USAGE}
	verb := args[0]
	pick :: proc(app: ^App, args: ^[dynamic]string) -> ^Flow {
		if len(args) < 2 do return nil
		id, _ := strconv.parse_int(args[1], 10)
		for &f in app.flows do if f.id == id || f.name == args[1] do return &f
		return nil
	}
	switch verb {
	case "run":
		prio_s, has_prio := option(args, "--priority")
		lead, _ := option(args, "--lead")
		if len(args) < 3 do return {ok = false, body = USAGE}
		prio := 0
		if has_prio {
			n, ok := strconv.parse_int(prio_s, 10)
			if !ok do return {ok = false, body = "bad --priority"}
			prio = n
		}
		if l := node_arg(app, lead); l == nil || l.agent_at == .None do lead = ""
		dir := app.project
		if dir == "" do dir = filepath.dir(args[1])
		f, err := flow_start(app, args[1], strings.join(args[2:], " ", context.temp_allocator), lead, dir, prio)
		if f == nil do return {ok = false, body = err}
		return {ok = true, body = fmt.tprintf("%d", f.id)}
	case "check":
		if len(args) < 2 do return {ok = false, body = USAGE}
		data, err := os.read_entire_file(args[1], context.temp_allocator)
		if err != nil do return {ok = false, body = fmt.tprintf("cannot read %s", args[1])}
		stages: [dynamic]Flow_Stage
		limit, budget: int
		defer stages_free(&stages)
		if e := flow_parse(string(data), &stages, &limit, &budget); e != "" do return {ok = false, body = e}
		sb := strings.builder_make(context.temp_allocator)
		for s in stages do fmt.sbprintf(&sb, "%s\t%s\tneeds %s\n", s.name, s.agent if s.prompt != "" else ("run" if s.run != "" else "ask"), strings.join(s.needs, ",", context.temp_allocator) if len(s.needs) > 0 else "-")
		return {ok = true, body = strings.to_string(sb)}
	case "list":
		sb := strings.builder_make(context.temp_allocator)
		for &f in app.flows do fmt.sbprintf(&sb, "%d\t%s\t%s\t%s\n", f.id, f.name, flow_word(&f), f.task)
		return {ok = true, body = strings.to_string(sb)}
	case "show":
		f := pick(app, args)
		if f == nil do return {ok = false, body = "no such flow"}
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "%s: %s (%s)\n", f.name, f.task, flow_word(f))
		for s, si in f.stages {
			fmt.sbprintf(&sb, "%s\t%s\n", s.name, stage_word(f, si))
			for i in f.insts {
				if i.stage != si do continue
				name := ""
				if ws := space_of(app, i.node); ws != nil do name = string(ws.name[:])
				fmt.sbprintf(&sb, "  %v\t%s\t%s", i.state, name, i.item)
				if i.result != "" do fmt.sbprintf(&sb, "\tresult %s", i.result)
				if i.why != "" && i.state == .Failed do fmt.sbprintf(&sb, "\twhy %s", strings.split_lines(i.why, context.temp_allocator)[0])
				strings.write_byte(&sb, '\n')
			}
		}
		return {ok = true, body = strings.to_string(sb)}
	case "pause", "resume", "stop":
		f := pick(app, args)
		if f == nil do return {ok = false, body = "no such flow"}
		switch verb {
		case "pause":
			f.paused = true
		case "resume":
			f.paused = false
			if f.budget_paused {
				f.budget_paused = false
				f.budget = 0
			}
		case "stop":
			f.ended = true
		}
		return {ok = true}
	case "max":
		if len(args) < 2 do return {ok = true, body = fmt.tprintf("%d", app.flow_max)}
		n, ok := strconv.parse_int(args[1], 10)
		if !ok || n < 0 do return {ok = false, body = "bad number"}
		app.flow_max = n
		return {ok = true}
	}
	return {ok = false, body = USAGE}
}

flow_word :: proc(f: ^Flow) -> string {
	if f.paused do return "paused"
	if !f.ended do return "running"
	for _, si in f.stages do if stage_state(f, si) == .Failed do return "failed"
	all := true
	for e in f.expanded do if !e do all = false
	return "done" if all else "stopped"
}

stage_word :: proc(f: ^Flow, si: int) -> string {
	n, done := 0, 0
	for i in f.insts do if i.stage == si && i.state != .Dropped {
		n += 1
		if i.state == .Done do done += 1
	}
	if !f.expanded[si] do return "waiting" if !f.listing[si] else "listing"
	switch stage_state(f, si) {
	case .Done:
		return fmt.tprintf("done %d/%d", done, n)
	case .Failed:
		return fmt.tprintf("failed %d/%d", done, n)
	case .Queued, .Running, .Fixing, .Dropped:
	}
	return fmt.tprintf("running %d/%d", done, n)
}

// the flow panel of the overview sidebar
draw_flows :: proc(app: ^App, x0, x1: f32, y: ^f32, bottom, lh, a: f32) {
	u := ui(app)
	r := &app.r
	f := &app.f
	for &fl in app.flows {
		if y^ + lh >= bottom - 4 do return
		word := flow_word(&fl)
		c := u.blue
		switch word {
		case "done":
			c = u.green
		case "failed":
			c = u.red
		case "paused", "stopped":
			c = u.yellow
		}
		section(app, u, x0, x1, y, fmt.tprintf("Flow %s", fl.name), word, c, a)
		for s, si in fl.stages {
			if y^ + lh >= bottom - 4 do break
			w := stage_word(&fl, si)
			mark, mc := "○", u.faint
			switch {
			case strings.has_prefix(w, "done"):
				mark, mc = "✓", u.green
			case strings.has_prefix(w, "failed"):
				mark, mc = "✗", u.red
			case strings.has_prefix(w, "running"), w == "listing":
				mark, mc = "●", u.blue
				if s.ask != "" do mark, mc = "?", u.yellow
			}
			wx := x1 - f32(gfx.text_width(f, w))
			nx := gfx.draw_text(r, f, x0, y^, mark, gfx.pack(mc, a))
			gfx.draw_text(r, f, nx + f32(f.cell_w), y^, s.name, gfx.pack(u.fg, a), wx - f32(f.cell_w))
			gfx.draw_text(r, f, wx, y^, w, gfx.pack(u.dim, a))
			y^ += lh
		}
		y^ += 8
	}
}

flows_rows :: proc(app: ^App) -> int {
	n := 0
	for f in app.flows do n += 1 + len(f.stages)
	return n
}

// flow and finst lines of the session file
flows_save :: proc(app: ^App, sb: ^strings.Builder) {
	fmt.sbprintf(sb, "flowmax\t%d\n", app.flow_max)
	for &f in app.flows {
		if f.ended do continue
		fmt.sbprintf(sb, "flow\t%d\t%d\t%d\t%d\t%d", f.id, f.home, f.priority, 1 if f.paused else 0, f.budget)
		field(sb, f.file)
		field(sb, f.task)
		field(sb, f.lead)
		field(sb, f.dir)
		strings.write_string(sb, "\t")
		for e in f.expanded do strings.write_byte(sb, '1' if e else '0')
		strings.write_byte(sb, '\n')
		for i in f.insts {
			fmt.sbprintf(sb, "finst\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d", f.id, i.stage, int(i.state), i.attempt, i.node, i.src, 1 if i.goal else 0, i.fixer)
			field(sb, i.item)
			field(sb, i.result)
			strings.write_byte(sb, '\n')
		}
	}
}

flows_load_line :: proc(app: ^App, f: []string) {
	num :: proc(s: string) -> int {
		n, _ := strconv.parse_int(s)
		return n
	}
	switch f[0] {
	case "flowmax":
		if len(f) > 1 do app.flow_max = num(f[1])
	case "flow":
		if len(f) < 11 do return
		data, err := os.read_entire_file(unfield(f[6]), context.temp_allocator)
		if err != nil do return
		fl := Flow{id = num(f[1]), home = num(f[2]), priority = num(f[3]), paused = f[4] == "1"}
		if flow_parse(string(data), &fl.stages, &fl.limit, &fl.budget) != "" {
			stages_free(&fl.stages)
			return
		}
		if b := num(f[5]); b != fl.budget do fl.budget = b
		fl.file, fl.task, fl.lead, fl.dir = strings.clone(unfield(f[6])), strings.clone(unfield(f[7])), strings.clone(unfield(f[8])), strings.clone(unfield(f[9]))
		fl.name = strings.clone(strings.trim_suffix(filepath.base(fl.file), ".flow"))
		resize(&fl.expanded, len(fl.stages))
		resize(&fl.listing, len(fl.stages))
		for c, i in f[10] do if i < len(fl.expanded) do fl.expanded[i] = c == '1'
		app.flow_seq = max(app.flow_seq, fl.id)
		append(&app.flows, fl)
	case "finst":
		if len(f) < 11 do return
		for &fl in app.flows {
			if fl.id != num(f[1]) do continue
			i := Flow_Inst{stage = num(f[2]), state = Inst_State(num(f[3])), attempt = num(f[4]), node = num(f[5]), src = num(f[6]), goal = f[7] == "1", fixer = num(f[8])}
			if i.stage >= len(fl.stages) do return
			i.item, i.result = strings.clone(unfield(f[9])), strings.clone(unfield(f[10]))
			// a question or a typed command did not survive the restart
			if i.state == .Running && (fl.stages[i.stage].ask != "" || fl.stages[i.stage].run != "") do i.state, i.sent = .Queued if fl.stages[i.stage].ask != "" else .Running, false
			append(&fl.insts, i)
		}
	}
}
