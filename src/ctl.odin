package main

import "config"
import "git"
import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "term"
import "vendor:glfw"

// requests are one line of fields split by FIELD_SEP, with \ and newlines escaped
FIELD_SEP :: '\x1f'
CTL_MAX_REQUEST :: 4 << 20

Ctl_Request :: struct {
	conn: posix.FD,
	args: []string,
}

Ctl_Waiter :: struct {
	conn:     posix.FD,
	node:     int,
	finished: int, // the node's finish count when the wait began
	idle:     time.Duration, // resolve once the node has been quiet this long
	ask:      u64, // question serial this waiter wants the answer to
	result:   int, // resolve once the node's result_seq passes this; -1 does not wait for a result
	deadline: time.Tick,
}

Ctl :: struct {
	path:    string,
	listen:  posix.FD,
	wake:    [2]posix.FD,
	reader:  ^thread.Thread,
	lock:    sync.Mutex,
	queue:   [dynamic]Ctl_Request,
	waiters: [dynamic]Ctl_Waiter,
	subs:    [dynamic]posix.FD, // connections streaming events
}

escape_field :: proc(s: string, sb: ^strings.Builder) {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\\':
			strings.write_string(sb, "\\\\")
		case '\n':
			strings.write_string(sb, "\\n")
		case FIELD_SEP:
			strings.write_string(sb, "\\u")
		case:
			strings.write_byte(sb, s[i])
		}
	}
}

unescape_field :: proc(s: string, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			i += 1
			switch s[i] {
			case 'n':
				strings.write_byte(&sb, '\n')
			case 'u':
				strings.write_byte(&sb, FIELD_SEP)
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
unix_addr :: proc(path: string) -> (addr: posix.sockaddr_un, ok: bool) {
	if len(path) >= len(addr.sun_path) do return
	addr.sun_family = .UNIX
	for i in 0 ..< len(path) do addr.sun_path[i] = c.char(path[i])
	return addr, true
}

ctl_start :: proc(app: ^App) -> bool {
	c := &app.ctl
	dir := integration_dir()
	// sockets of instances that died without cleaning up
	if fis, err := os.read_all_directory_by_path(dir, context.temp_allocator); err == nil {
		for fi in fis {
			if !strings.has_prefix(fi.name, "ctl-") || !strings.has_suffix(fi.name, ".sock") do continue
			pid, ok := strconv.parse_int(fi.name[4:len(fi.name) - 5], 10)
			if ok && posix.kill(posix.pid_t(pid), {}) != .OK && posix.errno() == .ESRCH do os.remove(fi.fullpath)
		}
	}
	c.path = fmt.aprintf("%s/ctl-%d.sock", dir, posix.getpid())
	addr, ok := unix_addr(c.path)
	if !ok do return false
	c.listen = posix.socket(.UNIX, .STREAM)
	if c.listen < 0 do return false
	posix.fcntl(c.listen, .SETFD, posix.FD_CLOEXEC)
	posix.unlink(strings.clone_to_cstring(c.path, context.temp_allocator))
	if posix.bind(c.listen, (^posix.sockaddr)(&addr), size_of(addr)) != .OK || posix.listen(c.listen, 16) != .OK {
		posix.close(c.listen)
		return false
	}
	posix.chmod(strings.clone_to_cstring(c.path, context.temp_allocator), {.IRUSR, .IWUSR})
	if posix.pipe(&c.wake) != .OK {
		posix.close(c.listen)
		posix.unlink(strings.clone_to_cstring(c.path, context.temp_allocator))
		delete(c.path)
		c.path = ""
		return false
	}
	for fd in c.wake do posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	c.reader = thread.create_and_start_with_data(c, ctl_accept_loop)
	return true
}

ctl_stop :: proc(app: ^App) {
	c := &app.ctl
	if c.reader == nil do return
	one := [1]u8{1}
	posix.write(c.wake[1], raw_data(one[:]), 1)
	thread.join(c.reader)
	thread.destroy(c.reader)
	posix.close(c.listen)
	posix.close(c.wake[0])
	posix.close(c.wake[1])
	posix.unlink(strings.clone_to_cstring(c.path, context.temp_allocator))
	for r in c.queue {
		posix.close(r.conn)
		free_request(r)
	}
	for w in c.waiters do posix.close(w.conn)
	for fd in c.subs do posix.close(fd)
	delete(c.queue)
	delete(c.waiters)
	delete(c.subs)
	delete(c.path)
}

// accepts connections and reads one request from each; the main loop answers
@(private = "file")
ctl_accept_loop :: proc(data: rawptr) {
	c := (^Ctl)(data)
	// requests cross threads, so they live on the plain heap on both sides
	context.allocator = runtime.heap_allocator()
	fds := [2]posix.pollfd{{fd = c.listen, events = {.IN}}, {fd = c.wake[0], events = {.IN}}}
	buf: [4096]u8
	for {
		if posix.poll(raw_data(fds[:]), 2, -1) < 0 do continue
		if .IN in fds[1].revents do return
		if .IN not_in fds[0].revents do continue
		conn := posix.accept(c.listen, nil, nil)
		if conn < 0 do continue
		posix.fcntl(conn, .SETFD, posix.FD_CLOEXEC)
		line := make([dynamic]u8)
		complete := false
		pfd := [1]posix.pollfd{{fd = conn, events = {.IN}}}
		for len(line) < CTL_MAX_REQUEST {
			// a client that stalls is dropped
			if posix.poll(raw_data(pfd[:]), 1, 2000) <= 0 do break
			n := posix.read(conn, &buf[0], len(buf))
			if n <= 0 do break
			append(&line, ..buf[:n])
			if i := strings.index_byte(string(line[:]), '\n'); i >= 0 {
				resize(&line, i)
				complete = true
				break
			}
		}
		if !complete {
			posix.close(conn)
			delete(line)
			continue
		}
		parts := strings.split(string(line[:]), "\x1f", context.temp_allocator)
		args := make([]string, len(parts))
		for p, i in parts do args[i] = unescape_field(p)
		delete(line)
		free_all(context.temp_allocator)
		sync.lock(&c.lock)
		append(&c.queue, Ctl_Request{conn, args})
		sync.unlock(&c.lock)
		glfw.PostEmptyEvent()
	}
}

@(private = "file")
reply :: proc(conn: posix.FD, ok: bool, body: string) {
	s := fmt.tprintf("%s\n%s", "ok" if ok else "error", body)
	data := transmute([]u8)s
	for len(data) > 0 {
		n := posix.write(conn, raw_data(data), uint(len(data)))
		if n <= 0 do break
		data = data[n:]
	}
	posix.close(conn)
}

@(private = "file")
free_request :: proc(r: Ctl_Request) {
	heap := runtime.heap_allocator()
	for a in r.args do delete(a, heap)
	delete(r.args, heap)
}

// answers queued requests and expired or satisfied waits; runs on the main thread
ctl_process :: proc(app: ^App) {
	c := &app.ctl
	if c.reader == nil do return
	sync.lock(&c.lock)
	reqs := c.queue
	c.queue = {}
	sync.unlock(&c.lock)
	for r in reqs {
		res := ctl_handle(app, r.args)
		switch {
		case res.subscribe:
			// the connection stays open and receives one json line per event
			flags := posix.fcntl(r.conn, .GETFL)
			posix.fcntl(r.conn, .SETFL, flags | posix.O_NONBLOCK)
			send_all(r.conn, "ok\n")
			append(&c.subs, r.conn)
		case res.run != nil:
			run_attach(res.run, r.conn)
		case res.wait.node != 0:
			w := res.wait
			w.conn = r.conn
			append(&c.waiters, w)
		case:
			reply(r.conn, res.ok, res.body)
		}
		free_request(r)
	}
	delete(reqs)
	task_dispatch(app)
	rules_run(app)
	ctl_resolve(app)
}

@(private = "file")
send_all :: proc(conn: posix.FD, s: string) -> bool {
	data := transmute([]u8)s
	for len(data) > 0 {
		n := posix.write(conn, raw_data(data), uint(len(data)))
		if n <= 0 do return false
		data = data[n:]
	}
	return true
}

// tells every subscriber about something that happened to a node
emit_event :: proc(app: ^App, kind: string, ws: ^Workspace, extra := "") {
	rules_notice(app, kind, ws, extra)
	desktop_notice(app, kind, ws, extra)
	agentic_notice(app, kind, ws, extra)
	recap_note(app, kind, ws, extra)
	flow_notice(app, kind, ws, extra)
	c := &app.ctl
	if len(c.subs) == 0 do return
	Event :: struct {
		event:  string `json:"event"`,
		node:   int `json:"node"`,
		name:   string `json:"name"`,
		status: string `json:"status"`,
		exit:   Maybe(int) `json:"exit"`,
		text:   string `json:"text,omitempty"`,
	}
	ev := Event{kind, ws.id, string(ws.name[:]), status_word(ws), nil, extra}
	if ws.has_exit do ev.exit = ws.exit_code
	data, err := json.marshal(ev, allocator = context.temp_allocator)
	if err != nil do return
	line := fmt.tprintf("%s\n", string(data))
	#reverse for fd, i in c.subs {
		// a subscriber that cannot keep up or went away is dropped
		if !send_all(fd, line) {
			posix.close(fd)
			unordered_remove(&c.subs, i)
		}
	}
}

emit_board :: proc(app: ^App, key, text: string) {
	c := &app.ctl
	if len(c.subs) == 0 do return
	Event :: struct {
		event: string `json:"event"`,
		key:   string `json:"key"`,
		text:  string `json:"text"`,
	}
	data, err := json.marshal(Event{"board", key, text}, allocator = context.temp_allocator)
	if err != nil do return
	line := fmt.tprintf("%s\n", string(data))
	#reverse for fd, i in c.subs {
		if !send_all(fd, line) {
			posix.close(fd)
			unordered_remove(&c.subs, i)
		}
	}
}

// newest output time across a node's panes
last_output :: proc(ws: ^Workspace) -> time.Tick {
	last: time.Tick
	for t in ws.tabs do for n in tab_panes(t) do if time.tick_diff(last, n.pane.out_tick) > 0 do last = n.pane.out_tick
	return last
}

// answers waits whose node finished, went quiet, closed or ran out of time
ctl_resolve :: proc(app: ^App) {
	c := &app.ctl
	#reverse for w, i in c.waiters {
		ws := space_of(app, w.node)
		switch {
		case client_gone(w.conn):
			// the asker was interrupted, so its question is withdrawn
			posix.close(w.conn)
			if ws != nil && w.ask != 0 && ws.ask.serial == w.ask {
				question_clear(&ws.ask)
				ws.attention = false
				app.dirty = true
			}
		case ws == nil:
			reply(w.conn, false, "node closed")
		case w.ask != 0:
			if ws.ask.serial != w.ask {
				reply(w.conn, false, "question replaced")
			} else if ws.ask.done {
				reply(w.conn, true, string(ws.ask.answer[:]))
				question_clear(&ws.ask)
			} else if w.deadline != {} && time.tick_diff(w.deadline, time.tick_now()) > 0 {
				reply(w.conn, false, "timeout")
				question_clear(&ws.ask)
				ws.attention = false
			} else {
				continue
			}
		case w.idle > 0 && time.tick_since(last_output(ws)) >= w.idle:
			reply(w.conn, true, "idle")
		case w.result >= 0 && w.ask == 0 && w.idle == 0 && w.finished < 0:
			if ws.result_seq <= w.result {
				if w.deadline != {} && time.tick_diff(w.deadline, time.tick_now()) > 0 do reply(w.conn, false, "timeout")
				else do continue
			} else do reply(w.conn, true, string(ws.result[:]))
		case w.idle == 0 && ws.finished > w.finished:
			reply(w.conn, ws.exit_code == 0, fmt.tprintf("exit %d", ws.exit_code))
		case w.deadline != {} && time.tick_diff(w.deadline, time.tick_now()) > 0:
			reply(w.conn, false, "timeout")
		case:
			continue
		}
		unordered_remove(&c.waiters, i)
	}
}

// true when the other end hung up while we were holding its connection
client_gone :: proc(conn: posix.FD) -> bool {
	pfd := [1]posix.pollfd{{fd = conn, events = {.IN}}}
	if posix.poll(raw_data(pfd[:]), 1, 0) <= 0 do return false
	return .HUP in pfd[0].revents || .ERR in pfd[0].revents || .IN in pfd[0].revents
}

// the soonest moment a wait can resolve on its own, so the main loop wakes for it
ctl_next_deadline :: proc(app: ^App) -> (f64, bool) {
	best := f64(-1)
	consider :: proc(best: ^f64, at: time.Tick) {
		d := max(time.duration_seconds(time.tick_diff(time.tick_now(), at)), 0)
		if best^ < 0 || d < best^ do best^ = d
	}
	for w in app.ctl.waiters {
		if w.deadline != {} do consider(&best, w.deadline)
		if w.idle > 0 {
			if ws := space_of(app, w.node); ws != nil do consider(&best, time.tick_add(last_output(ws), w.idle))
		}
	}
	return best, best >= 0
}

flag :: proc(args: ^[dynamic]string, name: string) -> bool {
	for a, i in args {
		if a == "--" do return false
		if a == name {
			ordered_remove(args, i)
			return true
		}
	}
	return false
}

option :: proc(args: ^[dynamic]string, name: string) -> (string, bool) {
	for a, i in args {
		if a == "--" do break
		if a == name && i + 1 < len(args) {
			v := args[i + 1]
			ordered_remove(args, i + 1)
			ordered_remove(args, i)
			return v, true
		}
	}
	return "", false
}

// a node by id or by name
node_arg :: proc(app: ^App, s: string) -> ^Workspace {
	if id, ok := strconv.parse_int(s, 10); ok do return space_of(app, id)
	for ws in app.spaces do if string(ws.name[:]) == s do return ws
	return nil
}

status_word :: proc(ws: ^Workspace) -> string {
	st, _ := space_status(ws)
	switch st {
	case .Waiting:
		return "waiting"
	case .Running:
		return "running"
	case .Done:
		return "done"
	case .Failed:
		return "failed"
	case .Idle:
	}
	return "idle"
}

Node_Info :: struct {
	id:          int `json:"id"`,
	name:        string `json:"name"`,
	status:      string `json:"status"`,
	exit:        Maybe(int) `json:"exit"`,
	duration_ms: int `json:"duration_ms"`,
	cwd:         string `json:"cwd"`,
	branch:      string `json:"branch"`,
	program:     string `json:"program"`,
	note:        string `json:"note"`,
	attention:   bool `json:"attention"`,
	question:    string `json:"question,omitempty"`,
	tags:        []string `json:"tags"`,
	changes:     Maybe(git.Diff_Stat) `json:"changes"`,
	idle_ms:     int `json:"idle_ms"`,
	tabs:        int `json:"tabs"`,
	current:     bool `json:"current"`,
	cursor:      int `json:"cursor"`, // where read --since picks up
	agent:       string `json:"agent,omitempty"`,
	tokens:      int `json:"tokens,omitempty"`,
}

node_dir :: proc(ws: ^Workspace) -> string {
	t := ws.tabs[ws.cur]
	if t == nil || t.focus == nil do return ""
	return term.pty_cwd(t.focus.pane.pty, context.temp_allocator)
}

node_info :: proc(app: ^App, ws: ^Workspace) -> (n: Node_Info) {
	n.id = ws.id
	n.name = string(ws.name[:])
	n.status = status_word(ws)
	if ws.has_exit do n.exit = ws.exit_code
	n.duration_ms = int(ws.duration / time.Millisecond)
	n.note = string(ws.note[:])
	n.attention = ws.attention
	if ws.ask.serial != 0 do n.question = string(ws.ask.text[:])
	n.tags = ws.tags[:]
	n.tabs = len(ws.tabs)
	n.current = ws == cur_space(app)
	words := [Agent_State]string {
		.None    = "",
		.Working = "working",
		.Idle    = "idle",
	}
	n.agent = words[ws.agent_at]
	n.tokens = ws.tokens
	if last := last_output(ws); last != {} do n.idle_ms = int(time.tick_since(last) / time.Millisecond)
	if t := ws.tabs[ws.cur]; t != nil && t.focus != nil {
		p := t.focus.pane
		n.cwd = term.pty_cwd(p.pty, context.temp_allocator)
		n.branch = git.git_branch(n.cwd)
		n.program = term.pty_foreground(p.pty, context.temp_allocator)
		n.cursor = read_end(p.vt)
		// fresh numbers for the asker, not the overview's cached ones
		if st, ok := git.diff_stat(n.cwd); ok do n.changes = st
	}
	return
}

node_line :: proc(app: ^App, ws: ^Workspace) -> string {
	n := node_info(app, ws)
	exit := fmt.tprintf("%d", ws.exit_code) if ws.has_exit else "-"
	return fmt.tprintf("%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s", n.id, n.name, n.status, exit, n.program, n.branch, n.cwd, n.note)
}

to_json :: proc(v: any) -> string {
	data, err := json.marshal(v, {pretty = false}, context.temp_allocator)
	if err != nil do return "null"
	return string(data)
}

// the line reads stop at: the cursor's line on the main screen, the bottom on the alternate one
read_end :: proc(vt: ^term.Term) -> int {
	if vt.scr == &vt.alt do return term.last_line(vt) + 1
	return vt.hist.total + vt.cur.y
}

CTL_HELP :: `commands (NODE is an id or a name, "self" inside votty):
  list [--tag T] [--json]                one line per node: id name status exit program branch cwd note
  status NODE [--json]
  history NODE [--limit N] [--json]      commands the node ran: start, exit, duration, command line
  new [--name N] [--cwd D] [--bg] [--agent] [--worktree [BRANCH]] [-- CMD...]
                                         --agent: commands its programs run through $SHELL -c
                                         show up live in a "NAME runs" node
                                         prints the new id; --worktree gives it its own git worktree
  up FILE                                create the nodes and links a team file describes
  close NODE | rename NODE NAME | focus NODE | overview
  send NODE TEXT [--enter] [--wait]      type into a node; TEXT - reads stdin;
                                         --wait returns when that command finishes
  paste NODE TEXT                        bracketed paste into a node
  flow run FILE TASK [--priority N] [--lead NODE]
                                         run a flow file: stages of agents, commands and questions
  flow check FILE | flow list | flow show ID | flow pause|resume|stop ID | flow max N
                                         check a file, follow flows, limit agents across all flows
  result set NODE TEXT | result get NODE what a node hands on, usually JSON; wait NODE --result waits for it
  show | hide                            show or hide the window of a votty started with --headless
  recap [--since 30m] [--show]           what happened while you were away (the card votty shows when you return)
  record start [--every 2s] | record stop FILE.gif|FILE.mp4 [--fps 10] | record status
                                         film the overview and turn it into a sped up GIF or video
  spawn NAME TASK [--worktree] [--branch B] [--cwd D] [--with claude|codex|opencode] [--model M] [--lead NODE]
                                         start an agent on a task (on its own worktree with --worktree);
                                         an agent of that name already running gets it as a message
  goal NODE TEXT --check COMMAND [--max ROUNDS]
                                         keep the agent going: after each turn COMMAND runs in a check
                                         node and its failures go back to the agent, up to ROUNDS times
  watcher [--with claude|codex|opencode] [--model M]
                                         a cheap agent told about stuck nodes, failures, finished turns
                                         and workers editing the same files
  trigger add change PATH|every DURATION|ci [BRANCH] -- COMMAND...  | trigger list | trigger rm ID
                                         run a ctl command when files change, on a schedule or when CI
                                         fails; {text} becomes what happened
  msg NODE TEXT                          message another agent: an idle one gets it as its prompt,
                                         a busy Claude between two steps, a busy Codex when its turn ends
  read NODE [--last | --lines N | --since CURSOR] [--json]
                                         screen text, the last command's output, or
                                         lines after a cursor (--json returns the next cursor)
  wait NODE [--idle SECONDS] [--result] [--timeout SECONDS]
                                         until the next command finishes, the node is quiet, or a result is set
  link FROM TO pipe|pipe-fail|after [CMD] | unlink FROM [TO]
                                         pipe-fail pastes FROM's output into TO and submits it
                                         whenever a command in FROM fails
  on EVENT NODE|@TAG|* [--max N] -- COMMAND...
                                         run a ctl command on an event (ok and failed match finished
                                         commands); {node} {name} {text} {exit} {last} are filled in
  rules [--json] | off ID                list or drop rules
  notify NODE TEXT                       flag a node as needing attention
  snapshot NODE FILE.png                 save a picture of the node, for agents that read images
  screenshot FILE.png                    save a picture of the whole window as it is now
  tag NODE TAG... | untag NODE TAG...    group nodes; @TAG addresses all of them in send, paste
                                         and notify, and list --tag TAG filters
  projects [--show]                      saved projects, newest first; --show opens the picker
  plan add TEXT [--node NAME] | plan done N | plan list | plan clear
                                         the lead's checklist on the overview; merging a node
                                         ticks its items
  board set KEY TEXT | get KEY | rm KEY | list [--json]
                                         a shared board every node and the overview can see
  review NODE [--base BRANCH]            open a node paging the node's changes since it left BRANCH
  watch NODE [--quiet DUR] [--max DUR] [--repeat N] [--tokens N] [--off]
                                         flag the node as stuck when busy but silent, a command
                                         runs too long, the same command keeps failing, or its
                                         agent uses more tokens (its tools are then refused)
  merge NODE [--into BRANCH] [--rebase] [--keep] [--yes]
                                         after the user approves, merge the node's worktree branch
                                         into the main checkout, close the node and drop the worktree
  checkpoint NODE [LABEL] | checkpoints NODE [--json] | rollback NODE N
                                         save, list and restore the node's working tree; agents
                                         with hooks get one after every turn
  diff NODE [N]                          what the agent changed in its Nth newest turn
  ask NODE QUESTION [--options A,B,C] [--timeout S]
                                         block until the user answers; prints the answer
  answer NODE TEXT|N                     answer a pending question (N picks an option)
  task add TEXT [--tag T] [--after ID,ID] | list [--json] | claim NODE | done|fail ID [--result TEXT] | rm ID
                                         a task queue; tagged tasks go to idle agent nodes with the tag
  events                                 stream node events as json lines
  config get KEY | set KEY VALUE [--save] | unset KEY | list [--json] | reload
                                         read or change settings live; --save writes the file
  config path | check [FILE] | init [--force] | themes
                                         these work without a running votty
also: votty run [--node NAME] [--title T] -- CMD...   run a command where the user can watch it
      votty mcp                          these commands as MCP tools on stdio`

Ctl_Result :: struct {
	ok:        bool,
	body:      string,
	wait:      Ctl_Waiter,
	subscribe: bool,
	run:       ^Pane, // the connection streams this pane's output until it exits
}

@(private = "file")
fail :: proc(msg: string, args: ..any) -> Ctl_Result {
	return {ok = false, body = fmt.tprintf(msg, ..args)}
}

@(private = "file")
done :: proc(body := "") -> Ctl_Result {
	return {ok = true, body = body}
}

ctl_handle :: proc(app: ^App, raw: []string) -> Ctl_Result {
	if len(raw) == 0 do return fail(CTL_HELP)
	args := make([dynamic]string, context.temp_allocator)
	append(&args, ..raw[1:])
	app.dirty = true
	as_json := flag(&args, "--json")
	switch raw[0] {
	case "help":
		return done(CTL_HELP)
	case "list":
		tag, has_tag_filter := option(&args, "--tag")
		nodes := make([dynamic]^Workspace, context.temp_allocator)
		for ws in app.spaces do if !has_tag_filter || has_tag(ws, tag) do append(&nodes, ws)
		if as_json {
			infos := make([]Node_Info, len(nodes), context.temp_allocator)
			for ws, i in nodes do infos[i] = node_info(app, ws)
			return done(to_json(infos))
		}
		sb := strings.builder_make(context.temp_allocator)
		for ws in nodes do fmt.sbprintf(&sb, "%s\n", node_line(app, ws))
		return done(strings.to_string(sb))
	case "overview":
		overview_toggle(app)
		return done()
	case "events":
		return {ok = true, subscribe = true}
	case "board":
		if len(args) < 1 do return fail("usage: board set|get|rm KEY [TEXT] | board list")
		from, _ := option(&args, "--from")
		by, _ := strconv.parse_int(from, 10)
		switch args[0] {
		case "set":
			if len(args) < 3 do return fail("usage: board set KEY TEXT")
			text := strings.join(args[2:], " ", context.temp_allocator)
			board_set(app, args[1], text, by)
			emit_board(app, args[1], text)
			return done()
		case "get":
			if len(args) < 2 do return fail("usage: board get KEY")
			for e in app.board do if e.key == args[1] do return done(e.text)
			return fail("no board entry %q", args[1])
		case "rm":
			if len(args) < 2 || !board_remove(app, args[1]) do return fail("no board entry")
			emit_board(app, args[1], "")
			return done()
		case "list":
			if as_json {
				Entry :: struct {
					key:  string `json:"key"`,
					text: string `json:"text"`,
					by:   int `json:"by"`,
					at:   string `json:"at"`,
				}
				out := make([]Entry, len(app.board), context.temp_allocator)
				for e, i in app.board do out[i] = {e.key, e.text, e.by, iso_time(e.at)}
				return done(to_json(out))
			}
			sb := strings.builder_make(context.temp_allocator)
			for e in app.board do fmt.sbprintf(&sb, "%s\t%s\n", e.key, e.text)
			return done(strings.to_string(sb))
		}
		return fail("usage: board set|get|rm KEY [TEXT] | board list")
	case "projects":
		if flag(&args, "--show") {
			projects_open(app)
			return done()
		}
		sb := strings.builder_make(context.temp_allocator)
		for pr in projects_list() do fmt.sbprintf(&sb, "%s\t%d\t%s\n", pr.root, pr.nodes, iso_time(pr.used))
		return done(strings.to_string(sb))
	case "plan":
		usage :: "usage: plan add TEXT [--node NAME] | plan done N | plan list | plan clear"
		if len(args) < 1 do return fail(usage)
		node_s, _ := option(&args, "--node")
		switch args[0] {
		case "add":
			if len(args) < 2 do return fail(usage)
			item := Plan_Item{text = strings.clone(strings.join(args[1:], " ", context.temp_allocator))}
			if node_s != "" {
				ws := node_arg(app, node_s)
				if ws == nil do return fail("no such node %q", node_s)
				item.node = ws.id
			}
			append(&app.plan, item)
			app.dirty = true
			return done(fmt.tprintf("%d", len(app.plan)))
		case "done":
			n, nok := strconv.parse_int(args[1] if len(args) > 1 else "", 10)
			if !nok || n < 1 || n > len(app.plan) do return fail(usage)
			app.plan[n - 1].done = true
			app.dirty = true
			return done()
		case "list":
			sb := strings.builder_make(context.temp_allocator)
			for p, i in app.plan {
				who := ""
				if ws := space_of(app, p.node); ws != nil do who = string(ws.name[:])
				fmt.sbprintf(&sb, "%d\t%s\t%s\t%s\n", i + 1, "done" if p.done else "open", who, p.text)
			}
			return done(strings.to_string(sb))
		case "clear":
			for p in app.plan do delete(p.text)
			clear(&app.plan)
			app.dirty = true
			return done()
		}
		return fail(usage)
	case "run":
		return run_request(app, args[:])
	case "screenshot":
		if len(args) < 1 || !strings.has_suffix(args[0], ".png") do return fail("usage: screenshot FILE.png")
		if err := screenshot(app, args[0]); err != "" do return fail("%s", err)
		return done(args[0])
	case "task":
		return task_command(app, &args, as_json)
	case "on", "off", "rules":
		return rule_command(app, raw[0], &args, as_json)
	case "spawn", "goal", "watcher", "trigger":
		return agentic_command(app, raw[0], &args)
	case "record":
		return recording_command(app, &args)
	case "flow":
		return flow_command(app, &args)
	case "show", "hide":
		if raw[0] == "show" {glfw.ShowWindow(app.win)} else {glfw.HideWindow(app.win)}
		return done()
	case "result":
		if len(args) < 2 || (args[0] != "set" && args[0] != "get") do return fail("usage: result set NODE TEXT | result get NODE")
		ws := node_arg(app, args[1])
		if ws == nil do return fail("no such node %q", args[1])
		if args[0] == "get" do return done(string(ws.result[:]))
		text := strings.join(args[2:], " ", context.temp_allocator)
		if t := strings.trim_space(text); strings.has_prefix(t, "{") || strings.has_prefix(t, "[") {
			if _, jerr := json.parse_string(t, allocator = context.temp_allocator); jerr != nil do return fail("the result looks like JSON but does not parse: %v", jerr)
		}
		clear(&ws.result)
		append(&ws.result, text)
		ws.result_seq += 1
		emit_event(app, "result", ws, text)
		return done()
	case "recap":
		show := flag(&args, "--show")
		since := app.away_from if app.away_from != {} else app.present_at
		if s, has := option(&args, "--since"); has {
			d, ok := parse_duration(s)
			if !ok do return fail("bad --since")
			since = time.tick_add(time.tick_now(), -d)
		}
		if show {
			if !recap_open(app, since) do return done("nothing happened")
			return done()
		}
		sb := strings.builder_make(context.temp_allocator)
		for r in recap_rows(app, since) do fmt.sbprintf(&sb, "%s\n", r.text)
		return done(strings.to_string(sb) if strings.builder_len(sb) > 0 else "nothing happened\n")
	case "config":
		return config_command(app, args[:], as_json)
	case "up":
		if len(args) < 2 do return fail("usage: up FILE")
		return team_up(app, args[0], args[1])
	case "new":
		name, _ := option(&args, "--name")
		cwd, _ := option(&args, "--cwd")
		bg := flag(&args, "--bg")
		agent := flag(&args, "--agent")
		branch, has_branch := "", false
		for a, i in args {
			if a == "--" do break
			if a != "--worktree" do continue
			has_branch = true
			if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "--") {
				branch = args[i + 1]
				ordered_remove(&args, i + 1)
			}
			ordered_remove(&args, i)
			break
		}
		cmd: []string
		for a, i in args do if a == "--" {
			cmd = args[i + 1:]
			break
		}
		ws, err := open_node_with(app, name, cwd, has_branch, branch, cmd, !bg, agent)
		if ws == nil do return fail("%s", err)
		return done(fmt.tprintf("%d", ws.id))
	case "link":
		if len(args) < 3 do return fail("usage: link FROM TO pipe|after [CMD]")
		a, b := node_arg(app, args[0]), node_arg(app, args[1])
		if a == nil || b == nil do return fail("no such node")
		kind: Edge_Kind
		switch args[2] {
		case "pipe":
			kind = .Pipe
		case "pipe-fail":
			kind = .Pipe_Fail
		case "after":
			kind = .After
			if len(args) < 4 do return fail("an after link needs a command")
		case:
			return fail("kind must be pipe, pipe-fail or after")
		}
		cmd := strings.join(args[3:], " ", context.temp_allocator) if len(args) > 3 else ""
		if !add_edge(app, a.id, b.id, kind, cmd) do return fail("cannot link a node to itself")
		return done()
	case "unlink":
		if len(args) < 1 do return fail("usage: unlink FROM [TO]")
		a := node_arg(app, args[0])
		if a == nil do return fail("no such node")
		if len(args) > 1 {
			b := node_arg(app, args[1])
			if b == nil do return fail("no such node")
			#reverse for &e, i in app.edges do if e.from == a.id && e.to == b.id {
				delete(e.command)
				ordered_remove(&app.edges, i)
			}
		} else {
			remove_edges(app, a.id, from_only = true)
		}
		return done()
	}
	// @tag fans send, paste and notify out to every node with the tag
	if len(args) > 0 && strings.has_prefix(args[0], "@") {
		tag := args[0][1:]
		switch raw[0] {
		case "send", "paste", "notify":
			if flag(&args, "--wait") do return fail("--wait needs a single node")
			count := 0
			for ws in app.spaces {
				if !has_tag(ws, tag) do continue
				sub := make([dynamic]string, context.temp_allocator)
				append(&sub, raw[0], fmt.tprintf("%d", ws.id))
				append(&sub, ..args[1:])
				res := ctl_handle(app, sub[:])
				if !res.ok do return res
				count += 1
			}
			if count == 0 do return fail("no node tagged %q", tag)
			return done(fmt.tprintf("%d", count))
		}
		return fail("%s takes one node; @%s selects many", raw[0], tag)
	}
	// everything else acts on one node
	if len(args) < 1 do return fail("usage: %s NODE ...", raw[0])
	ws := node_arg(app, args[0])
	if ws == nil do return fail("no such node %q", args[0])
	rest := args[1:]
	pane: ^Pane
	if t := ws.tabs[ws.cur]; t != nil && t.focus != nil do pane = t.focus.pane
	switch raw[0] {
	case "close":
		close_space(app, ws)
		return done()
	case "rename":
		if len(rest) < 1 do return fail("usage: rename NODE NAME")
		clear(&ws.name)
		append(&ws.name, strings.join(rest, " ", context.temp_allocator))
		return done()
	case "focus":
		open_node(app, ws)
		return done()
	case "history":
		limit_s, has_limit := option(&args, "--limit")
		limit := 20
		if has_limit {
			v, vok := strconv.parse_int(limit_s, 10)
			if !vok || v < 1 do return fail("bad --limit")
			limit = v
		}
		h := ws.history[max(len(ws.history) - limit, 0):]
		if as_json {
			Entry :: struct {
				command:     string `json:"command"`,
				started:     string `json:"started"`,
				duration_ms: int `json:"duration_ms"`,
				exit:        int `json:"exit"`,
			}
			out := make([]Entry, len(h), context.temp_allocator)
			for e, i in h do out[i] = {e.command, iso_time(e.started), int(e.duration / time.Millisecond), e.exit}
			return done(to_json(out))
		}
		sb := strings.builder_make(context.temp_allocator)
		for e in h do fmt.sbprintf(&sb, "%s\t%d\t%s\t%s\n", iso_time(e.started), e.exit, short_duration(e.duration), e.command)
		return done(strings.to_string(sb))
	case "status":
		if as_json do return done(to_json(node_info(app, ws)))
		return done(node_line(app, ws))
	case "ask":
		opts_s, has_opts := option(&args, "--options")
		timeout_s, has_timeout := option(&args, "--timeout")
		permission := flag(&args, "--permission")
		rest = args[1:]
		if len(rest) < 1 do return fail("usage: ask NODE QUESTION [--options A,B] [--timeout S]")
		if ws.ask.serial != 0 do return fail("node %s is already asking", string(ws.name[:]))
		deadline: time.Tick
		if has_timeout {
			secs, sok := strconv.parse_f64(timeout_s)
			if !sok || !(secs > 0 && secs <= 86400 * 365) do return fail("bad --timeout")
			deadline = time.tick_add(time.tick_now(), time.Duration(secs * f64(time.Second)))
		}
		app.ask_seq += 1
		q := &ws.ask
		q.serial = app.ask_seq
		q.done = false
		q.permission = permission
		append(&q.text, strings.join(rest, " ", context.temp_allocator))
		if has_opts {
			for part in strings.split_iterator(&opts_s, ",") {
				o := strings.trim_space(part)
				if o != "" && len(q.options) < 9 do append(&q.options, strings.clone(o))
			}
		}
		w := Ctl_Waiter{node = ws.id, ask = q.serial, deadline = deadline, result = -1}
		ws.attention = true
		set_note(ws, string(q.text[:]))
		emit_event(app, "permission" if permission else "ask", ws, string(q.text[:]))
		if !app.focused do glfw.RequestWindowAttention(app.win)
		return {ok = true, wait = w}
	case "snapshot":
		if len(rest) < 1 do return fail("usage: snapshot NODE FILE.png")
		path := rest[0]
		if !strings.has_suffix(path, ".png") do return fail("the file must end in .png")
		if err := snapshot_node(app, ws, path); err != "" do return fail("%s", err)
		return done(path)
	case "tag", "untag":
		for t in rest {
			if raw[0] == "tag" {add_tag(ws, t)} else {remove_tag(ws, t)}
		}
		return done(strings.join(ws.tags[:], " ", context.temp_allocator))
	case "review":
		base, _ := option(&args, "--base")
		rv, err := open_review(app, ws, base)
		if rv == nil do return fail("%s", err)
		return done(fmt.tprintf("%d", rv.id))
	case "watch":
		w := &ws.watch
		if flag(&args, "--off") {
			w^ = {}
			return done()
		}
		for name in ([]string{"--quiet", "--max"}) {
			v, has := option(&args, name)
			if !has do continue
			d, dok := parse_duration(v)
			if !dok do return fail("bad %s %q (use 30s, 10m, 1h)", name, v)
			if name == "--quiet" do w.quiet = d
			if name == "--max" do w.max = d
		}
		if v, has := option(&args, "--tokens"); has {
			n, nok := strconv.parse_int(v, 10)
			if !nok || n < 0 do return fail("bad --tokens")
			w.tokens, w.tokens_fired = n, false
		}
		if v, has := option(&args, "--repeat"); has {
			n, nok := strconv.parse_int(v, 10)
			if !nok || n < 0 do return fail("bad --repeat")
			w.repeat = n
		}
		w.quiet_fired = false
		return done(fmt.tprintf("quiet %s, max %s, repeat %d, tokens %d", short_duration(w.quiet) if w.quiet > 0 else "off", short_duration(w.max) if w.max > 0 else "off", w.repeat, w.tokens))
	case "answer":
		if len(rest) < 1 do return fail("usage: answer NODE TEXT|NUMBER")
		if ws.ask.serial == 0 do return fail("node %s is not asking anything", string(ws.name[:]))
		text := strings.join(rest, " ", context.temp_allocator)
		if n, nok := strconv.parse_int(text, 10); nok && n >= 1 && n <= len(ws.ask.options) do text = ws.ask.options[n - 1]
		answer_question(app, ws, text)
		return done()
	case "agent":
		if len(rest) < 1 do return fail("usage: agent NODE EVENT [TEXT]")
		return agent_event(app, ws, rest[0], strings.join(rest[1:], " ", context.temp_allocator))
	case "checkpoint":
		label := strings.join(rest, " ", context.temp_allocator) if len(rest) > 0 else "manual"
		sha, ok := git.checkpoint(node_dir(ws), ws.id, label)
		if !ok do return fail("cannot checkpoint: the node is not in a git repository with a commit")
		return done(sha)
	case "diff":
		n := 1
		if len(rest) > 0 {
			v, vok := strconv.parse_int(rest[0], 10)
			if !vok || v < 1 do return fail("usage: diff NODE [N] (1 is the newest turn)")
			n = v
		}
		dir := node_dir(ws)
		from, to, _, ok := git.turn_range(dir, ws.id, n)
		if !ok do return fail("no turn %d saved for node %s", n, string(ws.name[:]))
		out, code := git.run_capture({"git", "-C", dir, "diff", "--stat", "--patch", from, to})
		if code != 0 do return fail("%s", out)
		return done(out)
	case "checkpoints":
		list := git.checkpoints(node_dir(ws), ws.id)
		if as_json do return done(to_json(list))
		sb := strings.builder_make(context.temp_allocator)
		for c, i in list do fmt.sbprintf(&sb, "%d\t%s\t%s\t%s\n", i + 1, c.sha, c.age, c.label)
		return done(strings.to_string(sb))
	case "rollback":
		if len(rest) < 1 do return fail("usage: rollback NODE N (1 is the newest checkpoint)")
		list := git.checkpoints(node_dir(ws), ws.id)
		n, nok := strconv.parse_int(rest[0], 10)
		if !nok || n < 1 || n > len(list) do return fail("no checkpoint %q; checkpoints NODE lists them", rest[0])
		if err := git.rollback(node_dir(ws), ws.id, list[n - 1].sha); err != "" do return fail("%s", err)
		set_note(ws, fmt.tprintf("rolled back to %s", list[n - 1].label))
		emit_event(app, "rollback", ws, list[n - 1].sha)
		return done(list[n - 1].sha)
	case "merge":
		into, _ := option(&args, "--into")
		keep := flag(&args, "--keep")
		rebase := flag(&args, "--rebase")
		if !flag(&args, "--yes") do return fail("merge needs the user's approval: votty ctl merge asks for it, --yes skips asking")
		top, branch, err := git.merge_worktree(node_dir(ws), into, rebase)
		if err != "" {
			ws.attention = true
			set_note(ws, strings.split_lines(err, context.temp_allocator)[0])
			emit_event(app, "attention", ws, err)
			return fail("%s", err)
		}
		emit_event(app, "merged", ws, branch)
		plan_done_for(app, ws.id)
		if keep do return done(fmt.tprintf("merged %s", branch))
		close_space(app, ws)
		if why := git.remove_worktree(top, branch); why != "" do return done(fmt.tprintf("merged %s; kept its worktree: %s", branch, why))
		return done(fmt.tprintf("merged %s and removed its worktree", branch))
	case "msg":
		from, _ := option(&args, "--from")
		rest = args[1:]
		if len(rest) < 1 do return fail("usage: msg NODE TEXT")
		if ws.agent_at == .None do return fail("node %s runs no agent; use send", string(ws.name[:]))
		sender := "the user"
		if src := node_arg(app, from); src != nil do sender = string(src.name[:])
		append(&ws.inbox, fmt.aprintf("[votty message from %s] %s", sender, strings.join(rest, " ", context.temp_allocator)))
		if src := node_arg(app, from); src != nil do pulse(app, src.id, ws.id, ui(app).yellow)
		deliver_inbox(app, ws)
		return done()
	case "inbox":
		return done(take_inbox(ws))
	case "notify":
		text := strings.join(rest, " ", context.temp_allocator)
		set_note(ws, text)
		ws.attention = true
		emit_event(app, "attention", ws, text)
		if !app.focused do glfw.RequestWindowAttention(app.win)
		return done()
	case "send", "paste":
		enter := flag(&args, "--enter")
		and_wait := flag(&args, "--wait")
		rest = args[1:]
		if len(rest) < 1 do return fail("nothing to send")
		if pane == nil do return fail("node has no pane")
		text := strings.join(rest, " ", context.temp_allocator)
		out := make([dynamic]u8, context.temp_allocator)
		if raw[0] == "paste" {
			term.encode_paste(pane.vt, text, &out)
		} else {
			append(&out, text)
		}
		if enter do append(&out, '\r')
		node_input(app, ws, out[:])
		// registering before the command can finish avoids racing a separate wait
		if and_wait do return {ok = true, wait = {node = ws.id, finished = ws.finished}}
		return done()
	case "read":
		if pane == nil do return fail("node has no pane")
		vt := pane.vt
		last := flag(&args, "--last")
		lines_s, has_lines := option(&args, "--lines")
		since_s, has_since := option(&args, "--since")
		end := read_end(vt)
		text: string
		switch {
		case last:
			text = term.last_output(vt, context.temp_allocator)
		case has_since:
			since, sok := strconv.parse_int(since_s, 10)
			if !sok do return fail("bad --since")
			// lines that left history are gone; start at the oldest one kept
			lo := clamp(since, term.first_line(vt), end)
			if lo < end do text = strings.trim_right(term.selection_text(vt, {lo, 0}, {end - 1, vt.cols - 1}, context.temp_allocator), "\n ")
		case:
			n := vt.rows
			if has_lines {
				v, vok := strconv.parse_int(lines_s, 10)
				if !vok || v < 1 do return fail("bad --lines")
				n = v
			}
			hi := end if vt.scr == &vt.alt else end + 1
			lo := max(hi - n, term.first_line(vt))
			text = strings.trim_right(term.selection_text(vt, {lo, 0}, {hi - 1, vt.cols - 1}, context.temp_allocator), "\n ")
		}
		if as_json {
			Read :: struct {
				text:   string `json:"text"`,
				cursor: int `json:"cursor"`,
			}
			return done(to_json(Read{text, end}))
		}
		return done(text)
	case "wait":
		timeout_s, has_timeout := option(&args, "--timeout")
		idle_s, has_idle := option(&args, "--idle")
		w := Ctl_Waiter{node = ws.id, finished = ws.finished, result = -1}
		if flag(&args, "--result") do w.finished, w.result = -1, ws.result_seq
		if has_timeout {
			secs, sok := strconv.parse_f64(timeout_s)
			if !sok || secs < 0 do return fail("bad --timeout")
			w.deadline = time.tick_add(time.tick_now(), time.Duration(secs * f64(time.Second)))
		}
		if has_idle {
			secs, sok := strconv.parse_f64(idle_s)
			if !sok || secs <= 0 do return fail("bad --idle")
			w.idle = time.Duration(secs * f64(time.Second))
		}
		return {ok = true, wait = w}
	}
	return fail("unknown command %q\n%s", raw[0], CTL_HELP)
}

// drops a runtime override of a setting; true when there was one
@(private = "file")
drop_override :: proc(app: ^App, key: string) -> bool {
	dropped := false
	#reverse for o, i in app.overrides {
		eq := strings.index_byte(o, '=')
		if eq >= 0 && strings.trim_space(o[:eq]) == key {
			delete(o)
			ordered_remove(&app.overrides, i)
			dropped = true
		}
	}
	return dropped
}

@(private = "file")
config_command :: proc(app: ^App, args: []string, as_json: bool) -> Ctl_Result {
	rest := make([dynamic]string, context.temp_allocator)
	append(&rest, ..args)
	save := flag(&rest, "--save")
	if len(rest) < 1 do return fail("usage: config reload | get KEY | set KEY VALUE [--save] | unset KEY | list [--json] | path | check [FILE] | init [--force] | themes")
	key := rest[1] if len(rest) > 1 else ""
	switch rest[0] {
	case "reload":
		config_reload(app)
		if len(app.toast) > 0 do return done(string(app.toast[:]))
		return done()
	case "get":
		if v, ok := config.config_value(&app.cfg, key); ok do return done(v)
		return fail("unknown setting %q", key)
	case "set":
		if len(rest) < 3 do return fail("usage: config set KEY VALUE [--save]")
		value := strings.join(rest[2:], " ", context.temp_allocator)
		// a bad value must be refused before it reaches the file
		scratch: config.Config
		config.config_defaults(&scratch)
		msg := config.config_set(&scratch, key, value)
		config.config_destroy(&scratch)
		if msg != "" do return fail("%s", msg)
		drop_override(app, key)
		if save {
			if err := config.config_save(app.cfg_file, key, value); err != "" do return fail("%s", err)
		} else {
			append(&app.overrides, fmt.aprintf("%s=%s", key, value))
		}
		config_reload(app)
		if st := config.find_setting(key); st != nil && !st.live do return done(fmt.tprintf("%s applies to the next start", key))
		return done()
	case "unset":
		if !drop_override(app, key) do return fail("%s is not overridden", key)
		config_reload(app)
		return done()
	case "list":
		Entry :: struct {
			name:    string `json:"name"`,
			value:   string `json:"value"`,
			default: string `json:"default"`,
			hint:    string `json:"hint"`,
			doc:     string `json:"doc"`,
			live:    bool `json:"live"`,
		}
		def: config.Config
		config.config_defaults(&def)
		defer config.config_destroy(&def)
		out := make([]Entry, len(config.SETTINGS), context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)
		for st, i in config.SETTINGS {
			v, _ := config.config_value(&app.cfg, st.name)
			d, _ := config.config_value(&def, st.name)
			out[i] = {st.name, strings.clone(v, context.temp_allocator), strings.clone(d, context.temp_allocator), st.hint, st.doc, st.live}
			fmt.sbprintf(&sb, "%s = %s%s\n", st.name, v, "" if v == d else fmt.tprintf("  (default %s)", d))
		}
		if as_json do return done(to_json(out))
		return done(strings.to_string(sb))
	}
	return fail("unknown config command %q", rest[0])
}

// opens a node, optionally on a fresh worktree; the error explains a nil node
open_node_with :: proc(app: ^App, name, cwd: string, worktree: bool, branch: string, cmd: []string, activate: bool, agent := false) -> (^Workspace, string) {
	dir, label := cwd, name
	if worktree {
		wt, err := git.make_worktree(cwd if cwd != "" else focused_cwd(app), branch)
		if err != "" do return nil, err
		dir = wt
		if label == "" do label = filepath.base(wt)
	}
	ws := new_workspace(app, dir, cmd, label, activate, agent)
	if ws == nil do return nil, "cannot start the node"
	if app.ov.open do app.ov.sel = ws
	return ws, ""
}

// sockets to try: this node's votty, else every instance of this user, newest first
ctl_socket_paths :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	if p := os.get_env("VOTTY_SOCKET", context.temp_allocator); p != "" {
		append(&out, p)
		return out[:]
	}
	Found :: struct {
		path: string,
		at:   time.Time,
	}
	found := make([dynamic]Found, context.temp_allocator)
	if fis, err := os.read_all_directory_by_path(integration_dir(), context.temp_allocator); err == nil {
		for fi in fis do if strings.has_prefix(fi.name, "ctl-") && strings.has_suffix(fi.name, ".sock") do append(&found, Found{fi.fullpath, fi.modification_time})
	}
	slice.sort_by(found[:], proc(a, b: Found) -> bool {return time.diff(b.at, a.at) > 0})
	for f in found do append(&out, f.path)
	return out[:]
}

// a connection to the first votty that answers; -1 when none is running
ctl_open :: proc() -> posix.FD {
	for p in ctl_socket_paths() do if fd := ctl_connect(p); fd >= 0 do return fd
	return -1
}

// connects to votty; -1 when it is not running
ctl_connect :: proc(path: string) -> posix.FD {
	addr, ok := unix_addr(path)
	if !ok do return -1
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return -1
	if posix.connect(fd, (^posix.sockaddr)(&addr), size_of(addr)) != .OK {
		posix.close(fd)
		return -1
	}
	return fd
}

// one request line from fields
ctl_encode :: proc(args: []string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for a, i in args {
		if i > 0 do strings.write_rune(&sb, FIELD_SEP)
		escape_field(a, &sb)
	}
	strings.write_byte(&sb, '\n')
	return strings.to_string(sb)
}

// rewrites what only the caller can resolve: relative files, team files and self
ctl_prepare :: proc(argv: []string) -> (out: []string, err: string) {
	args := argv
	if len(args) > 1 && args[0] == "screenshot" && !strings.has_prefix(args[1], "/") {
		cwd, _ := os.get_working_directory(context.temp_allocator)
		fixed := make([]string, 2, context.temp_allocator)
		fixed[0], fixed[1] = args[0], fmt.tprintf("%s/%s", cwd, args[1])
		args = fixed
	}
	if len(args) > 2 && args[0] == "snapshot" && !strings.has_prefix(args[2], "/") {
		// the file is relative to the caller, not to votty
		// the file does not exist yet, so join instead of resolving it
		cwd, _ := os.get_working_directory(context.temp_allocator)
		fixed := make([]string, 3, context.temp_allocator)
		fixed[0], fixed[1], fixed[2] = args[0], args[1], fmt.tprintf("%s/%s", cwd, args[2])
		args = fixed
	}
	if len(args) > 2 && args[0] == "record" && args[1] == "stop" && !strings.has_prefix(args[2], "/") {
		cwd, _ := os.get_working_directory(context.temp_allocator)
		fixed := slice.clone(args, context.temp_allocator)
		fixed[2] = fmt.tprintf("%s/%s", cwd, args[2])
		args = fixed
	}
	if len(args) > 2 && args[0] == "flow" && (args[1] == "run" || args[1] == "check") {
		fixed := make([dynamic]string, context.temp_allocator)
		append(&fixed, ..args)
		if !strings.has_prefix(args[2], "/") {
			cwd, _ := os.get_working_directory(context.temp_allocator)
			fixed[2] = fmt.tprintf("%s/%s", cwd, args[2])
		}
		node := os.get_env("VOTTY_NODE", context.temp_allocator)
		has_lead := false
		for a in args do if a == "--lead" do has_lead = true
		if args[1] == "run" && node != "" && !has_lead do append(&fixed, "--lead", node)
		args = fixed[:]
	}
	if len(args) > 1 && args[0] == "msg" {
		if node := os.get_env("VOTTY_NODE", context.temp_allocator); node != "" {
			fixed := make([dynamic]string, context.temp_allocator)
			append(&fixed, ..args)
			append(&fixed, "--from", node)
			args = fixed[:]
		}
	}
	if len(args) > 0 && args[0] == "up" {
		// the file is read here so relative paths resolve against it
		if len(args) < 2 do return nil, "usage: up FILE"
		data, rerr := os.read_entire_file(args[1], context.temp_allocator)
		if rerr != nil do return nil, fmt.tprintf("cannot read %s", args[1])
		abs, _ := filepath.abs(args[1], context.temp_allocator)
		fixed := make([]string, 3, context.temp_allocator)
		fixed[0], fixed[1], fixed[2] = "up", string(data), filepath.dir(abs)
		args = fixed
	}
	node := os.get_env("VOTTY_NODE", context.temp_allocator)
	res := make([dynamic]string, context.temp_allocator)
	for a in args {
		if a == "self" && node == "" do return nil, "self only works inside votty"
		append(&res, node if a == "self" else a)
	}
	// board entries remember which node wrote them
	if len(args) > 1 && args[0] == "board" && args[1] == "set" && node != "" do append(&res, "--from", node)
	if len(res) > 1 && res[0] == "merge" && !slice.contains(res[:], "--yes") {
		target := ""
		for i := 1; i < len(res); i += 1 {
			if res[i] == "--into" {
				i += 1
				continue
			}
			if strings.has_prefix(res[i], "--") do continue
			target = res[i]
			break
		}
		if target != "" {
			ok, answer := ctl_call({"ask", target, "Merge this node's branch into the main checkout and close the node?", "--options", "yes,no"})
			if !ok || answer != "yes" do return nil, "merge not approved"
			append(&res, "--yes")
		}
	}
	return res[:], ""
}

// one request and its answer; streams are left to the caller
ctl_call :: proc(args: []string) -> (ok: bool, body: string) {
	fd := ctl_open()
	if fd < 0 do return false, "no running votty found"
	resp := ctl_exchange(fd, args, false)
	nl := strings.index_byte(resp, '\n')
	if nl < 0 do return false, "no answer"
	return resp[:nl] == "ok", strings.trim_right(resp[nl + 1:], "\n")
}

@(private = "file")
ctl_exchange :: proc(fd: posix.FD, args: []string, streaming: bool) -> string {
	req := transmute([]u8)ctl_encode(args)
	for len(req) > 0 {
		n := posix.write(fd, raw_data(req), uint(len(req)))
		if n <= 0 do break
		req = req[n:]
	}
	resp := make([dynamic]u8, context.temp_allocator)
	buf: [65536]u8
	for {
		n := posix.read(fd, &buf[0], len(buf))
		if n <= 0 do break
		append(&resp, ..buf[:n])
		// events are printed as they arrive, after the status line
		if streaming {
			s := string(resp[:])
			nl := strings.index_byte(s, '\n')
			if nl < 0 do continue
			if s[:nl] != "ok" do break
			if nl + 1 < len(s) do os.write(os.stdout, resp[nl + 1:])
			resize(&resp, nl + 1)
		}
	}
	posix.close(fd)
	return string(resp[:])
}

// votty ctl ...: sends one request to the running instance and prints the answer
ctl_client :: proc(argv: []string) -> int {
	if len(argv) > 0 {
		switch argv[0] {
		case "hook":
			return hook_client(argv[1:])
		case "config":
			if len(argv) > 1 {
				if code, handled := config.config_local(argv[1:]); handled do return code
			}
		}
	}
	args, err := ctl_prepare(argv)
	if err != "" {
		fmt.eprintln("votty ctl:", err)
		return 1
	}
	for a, i in args {
		if a == "-" && i > 0 && (args[0] == "send" || args[0] == "paste" || (args[0] == "board" && i == 3)) {
			data, _ := os.read_entire_file(os.stdin, context.temp_allocator)
			args[i] = string(data)
		}
	}
	ok: bool
	body: string
	if len(args) > 0 && args[0] == "events" {
		fd := ctl_open()
		if fd < 0 {
			fmt.eprintln("votty ctl: no running votty found")
			return 1
		}
		resp := ctl_exchange(fd, args, true)
		nl := strings.index_byte(resp, '\n')
		ok, body = nl >= 0 && resp[:nl] == "ok", resp[nl + 1:] if nl >= 0 else "no answer"
	} else {
		ok, body = ctl_call(args)
	}
	if !ok {
		fmt.eprintln("votty ctl:", body)
		return 1
	}
	if body != "" do fmt.println(strings.trim_right(body, "\n"))
	return 0
}

iso_time :: proc(t: time.Time) -> string {
	y, mo, d := time.date(t)
	h, mi, sec := time.clock(t)
	return fmt.tprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, int(mo), d, h, mi, sec)
}

// what an agent reports about itself, through its hooks or, for codex, what its screen shows
agent_event :: proc(app: ^App, ws: ^Workspace, event, text: string) -> Ctl_Result {
	switch event {
	case "SessionStart":
		ws.agent_at = .Idle
		if session_id_ok(text) do set_resume(ws, fmt.tprintf("claude --resume %s", text))
	case "Resume":
		if ws.agent_at == .None do ws.agent_at = .Idle
		if session_id_ok(text) do set_resume(ws, fmt.tprintf("opencode --session %s", text))
	case "Screen":
		ws.agent_at = .Idle
		ws.screen_agent = true
		// shortcut: codex filters --last by directory, so two codex nodes in one directory resume the same one
		set_resume(ws, "codex resume --last")
	case "UserPromptSubmit":
		// hooks from a project and from the plugin can both report the same turn
		if ws.agent_at == .Working do return done()
		ws.agent_at = .Working
		ws.attention, ws.has_exit = false, false
		ws.turn_at = time.tick_now()
		ws.turn_time = time.now()
		emit_event(app, "started", ws)
	case "PreToolUse":
		ws.agent_at = .Working
		if over_budget(ws) do return fail("token budget exceeded: %d used of %d. Stop and report to the user.", ws.tokens, ws.watch.tokens)
		set_note(ws, text)
		emit_event(app, "tool", ws, text)
	case "Notification":
		// a finished turn already shows as done; the idle reminder is not a request
		if ws.agent_at == .Idle && strings.contains(text, "waiting for your input") do return done()
		set_note(ws, text)
		ws.attention = true
		emit_event(app, "attention", ws, text)
		if !app.focused do glfw.RequestWindowAttention(app.win)
	case "Stop":
		if ws.agent_at != .Working do return done()
		ws.agent_at = .Idle
		ws.attention = false
		ws.exit_code, ws.has_exit = 0, true
		ws.finished += 1
		ws.duration = time.tick_since(ws.turn_at) if ws.turn_at != {} else 0
		if ws.turn_time != {} do record_command(ws, "agent turn", ws.turn_time, ws.duration, 0)
		set_note(ws, "turn finished")
		if n, nok := strconv.parse_int(text, 10); nok do ws.tokens = n
		if dir := node_dir(ws); git.git_branch(dir) != "" do git.checkpoint(dir, ws.id, fmt.tprintf("turn %d", ws.finished))
		watch_tokens(app, ws)
		emit_event(app, "finished", ws)
		run_after_edges(app, ws, 0)
	case "SessionEnd":
		ws.agent_at = .None
		ws.screen_agent = false
		clear(&ws.resume)
	case:
		return fail("unknown agent event %q", event)
	}
	return done()
}

// a desktop notification when something needs the user and they are looking elsewhere
desktop_notice :: proc(app: ^App, kind: string, ws: ^Workspace, extra: string) {
	if !app.cfg.notify || app.focused do return
	name := string(ws.name[:])
	switch kind {
	case "attention", "stuck", "ask", "notify", "permission":
		spawn_detached({"notify-send", "-a", "votty", "-u", "critical", fmt.tprintf("%s needs you", name), extra})
	case "goal", "flow":
		spawn_detached({"notify-send", "-a", "votty", fmt.tprintf("%s %s", name, kind), extra})
	case "finished":
		if ws.agent_at == .None do return
		for o in app.spaces do if o.agent_at == .Working do return
		spawn_detached({"notify-send", "-a", "votty", "every agent is done", fmt.tprintf("%s finished last", name)})
	}
}

// the resume command is typed into a shell at the next start, so only plain ids get into it
session_id_ok :: proc(id: string) -> bool {
	if id == "" || len(id) > 128 do return false
	for c in transmute([]u8)id {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			return false
		}
	}
	return true
}
