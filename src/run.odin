package main

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "term"

// votty run puts a command in a visible node and streams it back to the caller.
// after "ok\n" the stream is frames: 'D' u32le length then output bytes, and one
// final 'X' i32le exit status.

RUN_QUEUE_MAX :: 16 << 20
ENV_SEP :: "\x1e"
SHIM_NAME :: "votty-sh"

Run_Stream :: struct {
	conn:   posix.FD,
	active: bool,
	queue:  [dynamic]u8,
}

run_attach :: proc(p: ^Pane, conn: posix.FD) {
	flags := posix.fcntl(conn, .GETFL)
	posix.fcntl(conn, .SETFL, flags | posix.O_NONBLOCK)
	p.run = {conn = conn, active = true}
	append(&p.run.queue, "ok\n")
	run_flush(p)
}

run_forward :: proc(p: ^Pane, data: []u8) {
	if !p.run.active || len(data) == 0 do return
	if len(p.run.queue) > RUN_QUEUE_MAX {
		// a caller that stopped reading loses the stream, not the command
		run_detach(p)
		return
	}
	hdr: [5]u8
	hdr[0] = 'D'
	endian.put_u32(hdr[1:], .Little, u32(len(data)))
	append(&p.run.queue, ..hdr[:])
	append(&p.run.queue, ..data)
	run_flush(p)
}

@(private = "file")
run_flush :: proc(p: ^Pane) {
	for len(p.run.queue) > 0 {
		n := posix.write(p.run.conn, raw_data(p.run.queue), uint(len(p.run.queue)))
		if n < 0 {
			if posix.errno() == .EAGAIN do return
			run_detach(p)
			return
		}
		remove_range(&p.run.queue, 0, int(n))
	}
}

// the command is done: send its status and let the caller go
run_finish :: proc(p: ^Pane, code: int) {
	if !p.run.active do return
	tail: [5]u8
	tail[0] = 'X'
	endian.put_i32(tail[1:], .Little, i32(code))
	append(&p.run.queue, ..tail[:])
	// keep the socket non-blocking and flush with a short bounded poll
	pfd := posix.pollfd{fd = p.run.conn, events = {.OUT}}
	for _ in 0 ..< 5 {
		run_flush(p)
		if !p.run.active || len(p.run.queue) == 0 do break
		if posix.poll(&pfd, 1, 10) <= 0 do break
	}
	run_detach(p)
}

run_detach :: proc(p: ^Pane) {
	if p.run.active do posix.close(p.run.conn)
	p.run.active = false
	delete(p.run.queue)
	p.run.queue = {}
}

// keeps the stream moving; a caller that went away takes its command down with it
run_check :: proc(app: ^App, p: ^Pane) {
	if !p.run.active do return
	run_flush(p)
	if !p.run.active || !client_gone(p.run.conn) do return
	run_detach(p)
	if !p.exited {
		term.pty_kill(p.pty, .SIGHUP)
		term.pty_kill(p.pty, .SIGTERM)
		term.feed(p.vt, transmute([]u8)string("\r\n\x1b[2m[stopped: the caller gave up]\x1b[0m"))
		app.dirty = true
	}
}

// a tab running argv in an existing node, which stays where it is on screen
add_run_tab :: proc(app: ^App, ws: ^Workspace, cwd: string, argv: []string) -> ^Pane {
	prev := cur_space(app)
	app.space = space_index(app, ws)
	defer {
		if i := space_index(app, prev); i >= 0 do app.space = i
		layout(app)
	}
	append(&ws.tabs, new(Tab))
	_, _, w, h := tab_area(app)
	n := make_leaf(app, w, h, cwd, argv)
	if n == nil {
		free(pop(&ws.tabs))
		return nil
	}
	t := ws.tabs[len(ws.tabs) - 1]
	t.root, t.focus = n, n
	ws.cur = len(ws.tabs) - 1
	return n.pane
}

// closes the oldest finished runs once a runs node holds too many
@(private = "file")
trim_runs :: proc(app: ^App, ws: ^Workspace) {
	for len(ws.tabs) > app.cfg.run_tabs {
		victim: ^Tab
		for t in ws.tabs {
			finished := true
			for n in tab_panes(t) do if !n.pane.exited do finished = false
			if finished {
				victim = t
				break
			}
		}
		if victim == nil do return
		for n in tab_panes(victim) do remove_pane(app, n.pane)
	}
}

// run [--node NAME] [--from ID] [--title T] [--cwd D] [--env K=V\x1e...] -- ARGV
run_request :: proc(app: ^App, raw: []string) -> Ctl_Result {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, ..raw)
	opt :: proc(args: ^[dynamic]string, name: string) -> string {
		for a, i in args {
			if a == "--" do break
			if a == name && i + 1 < len(args) {
				v := args[i + 1]
				ordered_remove(args, i + 1)
				ordered_remove(args, i)
				return v
			}
		}
		return ""
	}
	name := opt(&args, "--node")
	from := opt(&args, "--from")
	title := opt(&args, "--title")
	cwd := opt(&args, "--cwd")
	env_s := opt(&args, "--env")
	real := opt(&args, "--shell")
	argv: []string
	for a, i in args do if a == "--" {
		argv = args[i + 1:]
		break
	}
	if len(argv) == 0 do return {ok = false, body = "usage: run [--node NAME] -- COMMAND..."}
	caller := node_arg(app, from) if from != "" else nil
	if name == "" do name = fmt.tprintf("%s runs", string(caller.name[:])) if caller != nil else "runs"
	if cwd == "" || !os.is_dir(cwd) do cwd = ""

	// commands inside a run use the real shell, never the shim again
	env := make([dynamic]string, context.temp_allocator)
	append(&env, "VOTTY_IN_RUN=1")
	if real != "" do append(&env, fmt.tprintf("SHELL=%s", real))
	if env_s != "" do for e in strings.split(env_s, ENV_SEP, context.temp_allocator) do if e != "" do append(&env, e)
	app.spawn_env = env[:]
	defer app.spawn_env = nil

	ws := node_arg(app, name)
	pane: ^Pane
	if ws == nil {
		ws = new_workspace(app, cwd, argv, name, false)
		if ws == nil do return {ok = false, body = "cannot start the command"}
		pane = ws.tabs[0].root.pane
		if caller != nil {
			ws.pos = caller.pos + {0, 520}
			add_edge(app, caller.id, ws.id, .Runs)
		}
	} else {
		pane = add_run_tab(app, ws, cwd, argv)
		if pane == nil do return {ok = false, body = "cannot start the command"}
		trim_runs(app, ws)
	}
	if caller != nil do pulse(app, caller.id, ws.id, ui(app).faint)
	if title == "" do title = strings.join(argv, " ", context.temp_allocator)
	clear(&pane.vt.title)
	append(&pane.vt.title, truncate_runes(title, 200))
	// history shows what the caller asked for, not the shell wrapping it
	for a in pane.argv do delete(a)
	delete(pane.argv)
	pane.argv = make([]string, 1)
	pane.argv[0] = strings.clone(title)
	set_note(ws, fmt.tprintf("$ %s", title))
	emit_event(app, "run", ws, title)
	app.dirty = true
	return {ok = true, run = pane}
}

// the command line an agent's shell wrapper eventually evals, for titles
command_title :: proc(script: string) -> string {
	s := strings.trim_space(script)
	// wrappers like `source snapshot && eval 'cmd' && pwd -P >| file`
	if i := strings.index(s, "eval '"); i >= 0 {
		rest := s[i + 6:]
		if j := strings.last_index(rest, "' "); j > 0 do return unquote_single(rest[:j])
		if strings.has_suffix(rest, "'") do return unquote_single(rest[:len(rest) - 1])
	}
	return s
}

@(private = "file")
unquote_single :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, `'"'"'`, "'", context.temp_allocator)
	out, _ = strings.replace_all(out, `'\''`, "'", context.temp_allocator)
	return out
}

// strips terminal control from a run's output when nobody is looking at a terminal
Plain_Filter :: struct {
	state: enum u8 {
		Text,
		Esc,
		Csi,
		Str,
		Str_Esc,
	},
}

plain_write :: proc(f: ^Plain_Filter, data: []u8, out: ^[dynamic]u8) {
	for b in data {
		switch f.state {
		case .Text:
			switch b {
			case 0x1b:
				f.state = .Esc
			case '\r', 0x07, 0x0e, 0x0f:
			case:
				append(out, b)
			}
		case .Esc:
			switch b {
			case '[':
				f.state = .Csi
			case ']', 'P', '_', '^', 'X':
				f.state = .Str
			case:
				f.state = .Text
			}
		case .Csi:
			if b >= 0x40 && b <= 0x7e do f.state = .Text
		case .Str:
			if b == 0x07 do f.state = .Text
			if b == 0x1b do f.state = .Str_Esc
		case .Str_Esc:
			f.state = .Text if b == '\\' else .Str
		}
	}
}

// votty run [--node NAME] [--title T] -- COMMAND...: runs it in a node and mirrors it here
run_client :: proc(args: []string) -> int {
	node, title, shell := "", "", ""
	i := 0
	for i < len(args) {
		switch args[i] {
		case "--node", "--title":
			if i + 1 >= len(args) {
				i = len(args)
				break
			}
			if args[i] == "--node" {node = args[i + 1]} else {title = args[i + 1]}
			i += 2
			continue
		case "--":
			i += 1
		}
		break
	}
	argv := args[i:]
	if len(argv) == 0 {
		fmt.eprintln("usage: votty run [--node NAME] [--title T] -- COMMAND...")
		return 2
	}
	fd := ctl_open()
	if fd < 0 {
		fmt.eprintln("votty run: no running votty found")
		return 127
	}
	return run_remote(fd, argv, node, title, shell)
}

run_remote :: proc(fd: posix.FD, argv: []string, node, title, shell: string) -> int {
	cwd, _ := os.get_working_directory(context.temp_allocator)
	env, _ := os.environ(context.temp_allocator)
	req := make([dynamic]string, context.temp_allocator)
	append(&req, "run", "--cwd", cwd, "--env", strings.join(env, ENV_SEP, context.temp_allocator))
	if node != "" do append(&req, "--node", node)
	if title != "" do append(&req, "--title", title)
	if shell != "" do append(&req, "--shell", shell)
	if from := os.get_env("VOTTY_NODE", context.temp_allocator); from != "" do append(&req, "--from", from)
	append(&req, "--")
	append(&req, ..argv)
	line := transmute([]u8)ctl_encode(req[:])
	for len(line) > 0 {
		n := posix.write(fd, raw_data(line), uint(len(line)))
		if n <= 0 do return 127
		line = line[n:]
	}
	plain := !posix.isatty(1)
	filter: Plain_Filter
	buf := make([dynamic]u8, context.temp_allocator)
	out := make([dynamic]u8, context.temp_allocator)
	chunk: [65536]u8
	header := true
	for {
		n := posix.read(fd, &chunk[0], len(chunk))
		if n <= 0 do break
		append(&buf, ..chunk[:n])
		if header {
			s := string(buf[:])
			nl := strings.index_byte(s, '\n')
			if nl < 0 do continue
			if s[:nl] != "ok" {
				fmt.eprintln("votty run:", strings.trim_space(s[nl + 1:]))
				return 127
			}
			remove_range(&buf, 0, nl + 1)
			header = false
		}
		for len(buf) >= 5 {
			if buf[0] == 'X' {
				code, _ := endian.get_i32(buf[1:5], .Little)
				posix.close(fd)
				return int(code)
			}
			size, _ := endian.get_u32(buf[1:5], .Little)
			if len(buf) < 5 + int(size) do break
			data := buf[5:5 + size]
			if plain {
				clear(&out)
				plain_write(&filter, data, &out)
				os.write(os.stdout, out[:])
			} else {
				os.write(os.stdout, data)
			}
			remove_range(&buf, 0, 5 + int(size))
		}
	}
	posix.close(fd)
	fmt.eprintln("votty run: votty went away before the command finished")
	return 1
}

// votty-sh: a $SHELL for agents; `-c` commands run in a votty node, anything else is the real shell
shim_main :: proc(args: []string) -> int {
	real := os.get_env("VOTTY_REAL_SHELL", context.temp_allocator)
	if real == "" do real = "/bin/sh"
	has_c := false
	script := ""
	for a, i in args {
		if a == "--" || len(a) == 0 || a[0] != '-' do break
		if a == "-c" || (len(a) > 1 && a[1] != '-' && strings.contains_rune(a, 'c')) {
			has_c = true
			if i + 1 < len(args) do script = args[i + 1]
			break
		}
	}
	inside := os.get_env("VOTTY_IN_RUN", context.temp_allocator) != ""
	// votty's own commands (hooks, ctl, mcp) never get a runs tab
	words := strings.fields(script, context.temp_allocator)
	own := len(words) > 0 && filepath.base(words[0]) == "votty"
	if has_c && !inside && !own {
		if fd := ctl_open(); fd >= 0 {
			argv := make([dynamic]string, context.temp_allocator)
			append(&argv, real)
			append(&argv, ..args)
			return run_remote(fd, argv[:], "", command_title(script), real)
		}
	}
	// no votty to show it in: behave exactly like the real shell
	cargv := make([]cstring, len(args) + 2, context.temp_allocator)
	cargv[0] = strings.clone_to_cstring(real, context.temp_allocator)
	for a, i in args do cargv[i + 1] = strings.clone_to_cstring(a, context.temp_allocator)
	posix.execv(cargv[0], raw_data(cargv))
	fmt.eprintln("votty-sh: cannot run", real)
	return 127
}

// a stable path to the shim, linked to this binary in the private runtime directory
shim_path :: proc() -> string {
	self: [4096]u8
	n, err := linux.readlink("/proc/self/exe", self[:])
	if err != nil || n <= 0 do return ""
	link := fmt.tprintf("%s/%s", integration_dir(), SHIM_NAME)
	target := string(self[:n])
	existing: [4096]u8
	m, lerr := linux.readlink(strings.clone_to_cstring(link, context.temp_allocator), existing[:])
	if lerr != nil || string(existing[:m]) != target {
		os.remove(link)
		if linux.symlink(strings.clone_to_cstring(target, context.temp_allocator), strings.clone_to_cstring(link, context.temp_allocator)) != nil do return ""
	}
	return link
}

// the environment that routes an agent's commands through votty run
agent_env :: proc(app: ^App) -> []string {
	shim := shim_path()
	if shim == "" do return nil
	env := make([]string, 2, context.temp_allocator)
	env[0] = fmt.tprintf("SHELL=%s", shim)
	env[1] = fmt.tprintf("VOTTY_REAL_SHELL=%s", app.shell)
	return env
}

