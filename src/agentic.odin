package main

import "git"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "term"

// spawn NAME TASK: an agent node that starts on the task; a running agent of that name gets it as a message
spawn_agent :: proc(app: ^App, name, task, cwd: string, worktree: bool, branch, with, model, lead: string) -> (^Workspace, string) {
	if ws := node_arg(app, name); ws != nil && ws.agent_at != .None {
		append(&ws.inbox, fmt.aprintf("[votty task] %s", task))
		deliver_inbox(app, ws)
		return ws, ""
	}
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "You are a votty worker named %s", name)
	if lead != "" do fmt.sbprintf(&sb, "; your lead is node %s", lead)
	fmt.sbprintf(&sb, ". Task: %s\n", task)
	if worktree do strings.write_string(&sb, "Commit on your branch when it is done. ")
	if lead != "" do fmt.sbprintf(&sb, "When you finish or get stuck, tell your lead with `votty ctl msg %s \"<one line>\"`.", lead)
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, with if with == "codex" || with == "opencode" else "claude")
	if model != "" do append(&argv, "--model", model)
	if with == "opencode" do append(&argv, "--prompt")
	append(&argv, strings.to_string(sb))
	b := branch
	if worktree && b == "" do b = fmt.tprintf("agent/%s", name)
	ws, err := open_node_with(app, name, cwd, worktree, b, argv[:], false, true)
	if ws == nil do return nil, err
	add_tag(ws, "worker")
	if l := node_arg(app, lead); l != nil {
		ws.pos = l.pos + {f32(500 * (count_tag(app, "worker") % 3)), 420}
		pulse(app, l.id, ws.id, ui(app).green)
	}
	// worktrees votty made from the user's own repository skip the agent's trust question
	dir := node_dir(ws)
	if worktree || (app.project != "" && strings.has_prefix(dir, app.project)) do ws.trust_until = time.tick_add(time.tick_now(), 60 * time.Second)
	return ws, ""
}

@(private = "file")
count_tag :: proc(app: ^App, tag: string) -> int {
	n := 0
	for ws in app.spaces do if has_tag(ws, tag) do n += 1
	return n
}

screen_text :: proc(ws: ^Workspace) -> string {
	t := ws.tabs[ws.cur]
	if t == nil || t.focus == nil do return ""
	vt := t.focus.pane.vt
	top := term.last_line(vt) - vt.rows + 1
	return term.selection_text(vt, {top, 0}, {term.last_line(vt), vt.cols - 1}, context.temp_allocator)
}

// answers the folder trust question of a freshly spawned agent
trust_tick :: proc(app: ^App, ws: ^Workspace) {
	if time.tick_diff(time.tick_now(), ws.trust_until) <= 0 {
		ws.trust_until = {}
		return
	}
	screen := screen_text(ws)
	switch {
	case strings.contains(screen, "❯ Yes, I trust this folder"):
		node_input(app, ws, transmute([]u8)string("\r"))
		ws.trust_until = {}
	case strings.contains(screen, "Yes, I trust this folder"):
		node_input(app, ws, transmute([]u8)string("\x1bOB"))
	case strings.contains(screen, "Do you trust the contents of this directory"):
		node_input(app, ws, transmute([]u8)string("\r"))
		ws.trust_until = {}
	}
}

// goal NODE TEXT --check CMD: after every turn the check runs in its own node; failures go back to the agent
Goal :: struct {
	agent:  int,
	check:  int,
	text:   string,
	cmd:    string,
	max:    int,
	rounds: int,
	done:   bool,
}

goals_free :: proc(app: ^App) {
	for g in app.goals {
		delete(g.text)
		delete(g.cmd)
	}
	delete(app.goals)
}

// quiet: the agent was told about the check in its first prompt, and may not have started yet
goal_add :: proc(app: ^App, ws: ^Workspace, text, cmd: string, max_rounds: int, quiet := false) -> string {
	if !quiet && ws.agent_at == .None do return fmt.tprintf("node %s runs no agent", string(ws.name[:]))
	name := fmt.tprintf("%s check", string(ws.name[:]))
	check := node_arg(app, name)
	if check == nil {
		check = new_workspace(app, node_dir(ws), nil, name, false)
		if check == nil do return "cannot open the check node"
		check.pos = ws.pos + {-500, 420}
	}
	add_edge(app, ws.id, check.id, .After, cmd)
	append(&app.goals, Goal{ws.id, check.id, strings.clone(text), strings.clone(cmd), max_rounds, 0, false})
	if quiet do return ""
	append(&ws.inbox, fmt.aprintf("[votty goal] %s\nAfter each of your turns votty runs `%s` in node %s; when it fails you get its output as a message. Keep going until it passes. Use workers (votty ctl spawn) for parts that can run in parallel.", text, cmd, name))
	deliver_inbox(app, ws)
	set_note(ws, fmt.tprintf("goal: %s", text))
	return ""
}

@(private = "file")
drop_goal_edge :: proc(app: ^App, agent, check: int) {
	for g in app.goals do if !g.done && g.agent == agent && g.check == check do return
	#reverse for &e, i in app.edges {
		if e.from == agent && e.to == check && e.kind == .After {
			delete(e.command)
			ordered_remove(&app.edges, i)
		}
	}
	app.dirty = true
}

@(private = "file")
goal_notice :: proc(app: ^App, kind: string, ws: ^Workspace) {
	if kind == "closed" {
		for &g in app.goals {
			if g.done || g.check != ws.id do continue
			g.done = true
			drop_goal_edge(app, g.agent, g.check)
		}
		return
	}
	if kind != "finished" do return
	for &g in app.goals {
		if g.done || g.check != ws.id do continue
		agent := space_of(app, g.agent)
		if agent == nil {
			g.done = true
			drop_goal_edge(app, g.agent, g.check)
			continue
		}
		if ws.exit_code == 0 {
			g.done = true
			drop_goal_edge(app, g.agent, g.check)
			set_note(agent, fmt.tprintf("goal met: %s", g.text))
			emit_event(app, "goal", agent, fmt.tprintf("met: %s", g.text))
			continue
		}
		g.rounds += 1
		if g.rounds >= g.max {
			g.done = true
			drop_goal_edge(app, g.agent, g.check)
			agent.attention = true
			set_note(agent, fmt.tprintf("goal gave up after %d rounds", g.rounds))
			emit_event(app, "goal", agent, fmt.tprintf("gave up after %d rounds: %s", g.rounds, g.text))
			continue
		}
		append(&agent.inbox, fmt.aprintf("[votty goal check failed, round %d of %d] `%s` exited %d:\n%s", g.rounds, g.max, g.cmd, ws.exit_code, tail_lines(node_output(ws), 80)))
		deliver_inbox(app, agent)
		pulse(app, ws.id, agent.id, ui(app).red)
	}
}

tail_lines :: proc(s: string, n: int) -> string {
	lines := strings.split_lines(strings.trim_right_space(s), context.temp_allocator)
	return strings.join(lines[max(len(lines) - n, 0):], "\n", context.temp_allocator)
}

// the watcher: a cheap agent that hears about stuck nodes, failures, finished turns and overlapping edits
WATCHER_TASK :: `You are the votty watcher. You get messages starting with [votty event] about other nodes.
For each one decide quickly and act with votty ctl, then stop and wait for the next message:
- a node looks stuck: read it (votty ctl read NODE --lines 30); if it is an agent, send it a hint with votty ctl msg; if a command hangs, tell its lead.
- a command or test failed in a node no agent is fixing: start a fixer with votty ctl spawn fixer "<what failed and how to check it>" --lead <the node's lead or lead>.
- a worker finished: if it changed code, start a reviewer with votty ctl spawn review-NAME "Review the changes of node NAME (votty ctl diff NAME) and message NAME with concrete problems" --with codex.
- two workers changed the same files: message both and their lead so they agree before merging.
Never merge, close nodes or type into nodes with send. Keep every reply to one line.`

@(private = "file")
watcher_node :: proc(app: ^App) -> ^Workspace {
	for ws in app.spaces do if has_tag(ws, "watcher") && ws.agent_at != .None do return ws
	return nil
}

@(private = "file")
watcher_notice :: proc(app: ^App, kind: string, ws: ^Workspace, extra: string) {
	w := watcher_node(app)
	if w == nil || ws == w || has_tag(ws, "watcher") do return
	// a goal's check node already reports to its own agent
	for g in app.goals do if !g.done && g.check == ws.id && kind == "finished" do return
	name := string(ws.name[:])
	msg := ""
	switch kind {
	case "stuck":
		msg = fmt.tprintf("%s looks stuck: %s", name, extra)
	case "finished":
		if ws.agent_at != .None {
			msg = fmt.tprintf("%s finished a turn", name)
			if other := overlap(app, ws); other != "" do msg = fmt.tprintf("%s; it changed the same files as %s", msg, other)
		} else if ws.exit_code != 0 {
			cmd := ws.history[len(ws.history) - 1].command if len(ws.history) > 0 else "a command"
			msg = fmt.tprintf("`%s` failed in %s (exit %d):\n%s", cmd, name, ws.exit_code, tail_lines(node_output(ws), 30))
		}
	case "goal":
		msg = fmt.tprintf("%s goal %s", name, extra)
	}
	if msg == "" || len(w.inbox) >= 20 do return
	append(&w.inbox, fmt.aprintf("[votty event] %s", msg))
	deliver_inbox(app, w)
}

// another worktree agent whose branch touches a file this one changed
@(private = "file")
overlap :: proc(app: ^App, ws: ^Workspace) -> string {
	mine := changed_files(node_dir(ws))
	if len(mine) == 0 do return ""
	for o in app.spaces {
		if o == ws || o.agent_at == .None || node_dir(o) == node_dir(ws) do continue
		for f in changed_files(node_dir(o)) do for m in mine do if f == m do return fmt.tprintf("%s (%s)", string(o.name[:]), f)
	}
	return ""
}

@(private = "file")
changed_files :: proc(dir: string) -> []string {
	if git.git_branch(dir) == "" do return nil
	base := git.merge_base(dir, git.default_base(dir))
	out, code := git.run_capture({"git", "-C", dir, "diff", "--name-only", base})
	if code != 0 do return nil
	trimmed := strings.trim_space(out)
	if trimmed == "" do return nil
	return strings.split_lines(trimmed, context.temp_allocator)
}

agentic_notice :: proc(app: ^App, kind: string, ws: ^Workspace, extra: string) {
	goal_notice(app, kind, ws)
	watcher_notice(app, kind, ws, extra)
}

// trigger add change PATH | every DURATION | ci [BRANCH] -- COMMAND: outside events run a ctl command
Trigger :: struct {
	id:      int,
	kind:    string,
	arg:     string,
	action:  []string, // ctl fields; {text} becomes what happened
	every:   time.Duration,
	next:    time.Tick,
	probing: bool,
	started: time.Tick,
	last:    string, // the ci run already reported
	fired:   int,
}

triggers_free :: proc(app: ^App) {
	for t in app.triggers do trigger_free(t)
	delete(app.triggers)
}

@(private = "file")
trigger_free :: proc(t: Trigger) {
	delete(t.kind)
	delete(t.arg)
	delete(t.last)
	for a in t.action do delete(a)
	delete(t.action)
}

trigger_add :: proc(app: ^App, id: int, kind, arg: string, action: []string) -> (int, string) {
	if len(action) == 0 do return 0, "a trigger needs a ctl command to run"
	for r in RULE_REFUSED do if action[0] == r do return 0, fmt.tprintf("%s cannot run from a trigger", r)
	t: Trigger
	switch kind {
	case "change":
		if !os.is_dir(arg) && !os.exists(arg) do return 0, fmt.tprintf("no such path %q", arg)
		t.every = 2 * time.Second
	case "every":
		d, ok := parse_duration(arg)
		if !ok || d < time.Minute do return 0, "every needs a duration of at least 1m, like 30m or 1h"
		t.every = d
		t.next = time.tick_add(time.tick_now(), d)
	case "ci":
		t.every = 2 * time.Minute
	case:
		return 0, "kind must be change, every or ci"
	}
	t.kind = strings.clone(kind)
	t.arg = strings.clone(arg)
	t.id = id if id > 0 else app.trigger_seq + 1
	app.trigger_seq = max(app.trigger_seq, t.id)
	t.action = make([]string, len(action))
	for a, i in action do t.action[i] = strings.clone(a)
	append(&app.triggers, t)
	return t.id, ""
}

@(private = "file")
probe_out :: proc(t: ^Trigger) -> string {
	return fmt.tprintf("%s/trigger-%d-%d.out", integration_dir(), os.get_pid(), t.id)
}

// probes run in the background and leave their findings in a file, so the window never waits on git or gh
@(private = "file")
PROBE_CHANGE :: `if [ -d "$1" ]; then
	cd -- "$1" 2>/dev/null || exit 0
	if [ -f "$2" ]; then find . -newer "$2" -type f -not -path './.git/*' -not -path '*/node_modules/*' -not -path '*/target/*' 2>/dev/null | head -20; fi
elif [ -e "$1" ]; then
	p=$1
	case "$p" in /*|./*) ;; *) p="./$p" ;; esac
	if [ -f "$2" ]; then find -H "$p" -maxdepth 0 -newer "$2" 2>/dev/null; fi
else
	exit 0
fi
touch -- "$2"`

@(private = "file")
PROBE_CI :: `cd "$1" 2>/dev/null || exit 0
b=$2; [ -n "$b" ] || b=$(git rev-parse --abbrev-ref HEAD)
gh run list --branch "$b" --limit 1 --json databaseId,conclusion,workflowName,url -q '.[0] | select(.conclusion=="failure") | "\(.databaseId) \(.workflowName) failed: \(.url)"'`

triggers_tick :: proc(app: ^App) {
	for &t in app.triggers {
		out := probe_out(&t)
		if t.probing {
			data, err := os.read_entire_file(out, context.temp_allocator)
			if err != nil {
				if time.tick_since(t.started) > time.Minute do t.probing = false
				continue
			}
			os.remove(out)
			t.probing = false
			text := strings.trim_space(string(data))
			if t.kind == "ci" {
				id := strings.split_n(text, " ", 2, context.temp_allocator)[0]
				if text == "" || id == t.last do continue
				delete(t.last)
				t.last = strings.clone(id)
			}
			if text != "" do trigger_fire(app, &t, text)
			continue
		}
		if time.tick_diff(time.tick_now(), t.next) > 0 do continue
		t.next = time.tick_add(time.tick_now(), t.every)
		switch t.kind {
		case "every":
			trigger_fire(app, &t, fmt.tprintf("every %s", t.arg))
		case "change", "ci":
			probe := PROBE_CHANGE if t.kind == "change" else PROBE_CI
			second := fmt.tprintf("%s.stamp", out) if t.kind == "change" else t.arg
			dir := t.arg if t.kind == "change" else app.project
			if dir == "" do continue
			t.probing, t.started = true, time.tick_now()
			spawn_detached({"sh", "-c", fmt.tprintf("out=\"$1\"; shift; (%s) > \"$out.tmp\" 2>/dev/null; mv \"$out.tmp\" \"$out\"", probe), "sh", out, dir, second})
		}
	}
}

@(private = "file")
trigger_fire :: proc(app: ^App, t: ^Trigger, text: string) {
	t.fired += 1
	// a burst of changes settles before the next look
	if t.kind == "change" do t.next = time.tick_add(time.tick_now(), 10 * time.Second)
	fields := make([]string, len(t.action), context.temp_allocator)
	for a, i in t.action do fields[i], _ = strings.replace_all(a, "{text}", text, context.temp_allocator)
	res := ctl_handle(app, fields)
	if !res.ok do set_toast(app, fmt.tprintf("trigger %d: %s", t.id, res.body))
}

// spawn, goal, watcher and trigger as ctl commands
agentic_command :: proc(app: ^App, verb: string, args: ^[dynamic]string) -> Ctl_Result {
	switch verb {
	case "spawn":
		cwd, _ := option(args, "--cwd")
		with, _ := option(args, "--with")
		model, _ := option(args, "--model")
		lead, _ := option(args, "--lead")
		branch, has_branch := option(args, "--branch")
		worktree := flag(args, "--worktree") || has_branch
		if len(args) < 2 do return {ok = false, body = "usage: spawn NAME TASK [--worktree] [--branch B] [--cwd D] [--with claude|codex|opencode] [--model M] [--lead NODE]"}
		if cwd == "" do cwd = app.project
		ws, err := spawn_agent(app, args[0], strings.join(args[1:], " ", context.temp_allocator), cwd, worktree, branch, with, model, lead)
		if ws == nil do return {ok = false, body = err}
		return {ok = true, body = fmt.tprintf("%d", ws.id)}
	case "goal":
		check, _ := option(args, "--check")
		max_s, has_max := option(args, "--max")
		if len(args) < 2 || check == "" do return {ok = false, body = "usage: goal NODE TEXT --check COMMAND [--max ROUNDS]"}
		ws := node_arg(app, args[0])
		if ws == nil do return {ok = false, body = fmt.tprintf("no such node %q", args[0])}
		rounds := 8
		if has_max {
			n, ok := strconv.parse_int(max_s, 10)
			if !ok || n < 1 do return {ok = false, body = "bad --max"}
			rounds = n
		}
		if err := goal_add(app, ws, strings.join(args[1:], " ", context.temp_allocator), check, rounds); err != "" do return {ok = false, body = err}
		return {ok = true}
	case "watcher":
		with, _ := option(args, "--with")
		model, has_model := option(args, "--model")
		if !has_model && with != "codex" && with != "opencode" do model = "haiku"
		if w := watcher_node(app); w != nil do return {ok = true, body = fmt.tprintf("%d", w.id)}
		ws, err := spawn_agent(app, "watcher", WATCHER_TASK, app.project, false, "", with, model, "")
		if ws == nil do return {ok = false, body = err}
		add_tag(ws, "watcher")
		return {ok = true, body = fmt.tprintf("%d", ws.id)}
	case "trigger":
		if len(args) < 1 do return {ok = false, body = TRIGGER_USAGE}
		switch args[0] {
		case "add":
			sep := -1
			for a, i in args do if a == "--" {
				sep = i
				break
			}
			if sep < 2 do return {ok = false, body = TRIGGER_USAGE}
			arg := args[2] if sep > 2 else ""
			if args[1] == "change" && arg != "" && !strings.has_prefix(arg, "/") && app.project != "" do arg = fmt.tprintf("%s/%s", app.project, arg)
			id, err := trigger_add(app, 0, args[1], arg, args[sep + 1:])
			if id == 0 do return {ok = false, body = err}
			return {ok = true, body = fmt.tprintf("%d", id)}
		case "rm":
			if len(args) < 2 do return {ok = false, body = TRIGGER_USAGE}
			id, _ := strconv.parse_int(args[1], 10)
			for t, i in app.triggers do if t.id == id {
				trigger_free(t)
				ordered_remove(&app.triggers, i)
				return {ok = true}
			}
			return {ok = false, body = fmt.tprintf("no trigger %q", args[1])}
		case "list":
			sb := strings.builder_make(context.temp_allocator)
			for t in app.triggers do fmt.sbprintf(&sb, "%d\t%s %s\t%d\t%s\n", t.id, t.kind, t.arg, t.fired, strings.join(t.action, " ", context.temp_allocator))
			return {ok = true, body = strings.to_string(sb)}
		}
		return {ok = false, body = TRIGGER_USAGE}
	}
	return {ok = false, body = "unknown command"}
}

TRIGGER_USAGE :: "usage: trigger add change PATH|every DURATION|ci [BRANCH] -- COMMAND... | trigger list | trigger rm ID"
