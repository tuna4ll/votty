package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// votty mcp: votty ctl as typed tools over the model context protocol on stdio

Mcp_Param :: struct {
	name:     string,
	kind:     string, // string, integer, number, boolean or array (of strings)
	doc:      string,
	flag:     string, // empty: positional; "--": everything after it
	required: bool,
}

Mcp_Tool :: struct {
	name:   string,
	doc:    string,
	cmd:    []string,
	params: []Mcp_Param,
}

@(private = "file")
NODE :: Mcp_Param{"node", "string", "node id or name; self is the node you run in", "", true}

MCP_TOOLS := [?]Mcp_Tool {
	{"list", "every node with status, program, branch, cwd and note", {"list", "--json"}, {{"tag", "string", "only nodes with this tag", "--tag", false}}},
	{"status", "one node in detail, including a read cursor and the branch's changes", {"status", "--json"}, {NODE}},
	{"history", "commands a node ran, with exit codes and durations", {"history", "--json"}, {NODE, {"limit", "integer", "how many", "--limit", false}}},
	{"new", "open a node and return its id", {"new"}, {
			{"name", "string", "node name", "--name", false},
			{"cwd", "string", "working directory", "--cwd", false},
			{"worktree", "string", "give it its own git worktree on this branch (empty for a generated one)", "--worktree", false},
			{"agent", "boolean", "route the commands its programs run into a runs node", "--agent", false},
			{"background", "boolean", "do not switch to it", "--bg", false},
			{"command", "array", "program and arguments to run instead of a shell", "--", false},
		}},
	{"send", "type text into a node", {"send"}, {
			NODE,
			{"text", "string", "text to type", "", true},
			{"enter", "boolean", "press Enter after it", "--enter", false},
			{"wait", "boolean", "return when the command finishes, failing when it fails", "--wait", false},
		}},
	{"paste", "bracketed paste into a node, safe for multi-line text", {"paste"}, {NODE, {"text", "string", "text to paste", "", true}, {"enter", "boolean", "press Enter after it", "--enter", false}}},
	{"read", "text of a node: the screen, the last command's output, or lines after a cursor", {"read", "--json"}, {
			NODE,
			{"last", "boolean", "only the last finished command's output", "--last", false},
			{"lines", "integer", "the last N lines", "--lines", false},
			{"since", "integer", "lines after this cursor", "--since", false},
		}},
	{"wait", "block until the node's next command finishes or it is quiet", {"wait"}, {NODE, {"idle", "number", "seconds of quiet that count as done", "--idle", false}, {"result", "boolean", "wait for the node's next result instead", "--result", false}, {"timeout", "number", "give up after seconds", "--timeout", false}}},
	{"notify", "flag a node as needing the user, with a message", {"notify"}, {NODE, {"text", "string", "message", "", true}}},
	{"spawn", "start an agent on a task, optionally on its own git worktree; a running agent of that name gets the task as a message", {"spawn"}, {
			{"name", "string", "node name", "", true},
			{"task", "string", "what to do, where, and how to check it", "", true},
			{"cwd", "string", "working directory", "--cwd", false},
			{"worktree", "boolean", "its own worktree and branch", "--worktree", false},
			{"branch", "string", "branch name for its worktree", "--branch", false},
			{"with", "string", "claude, codex or opencode", "--with", false},
			{"model", "string", "model for the agent", "--model", false},
			{"lead", "string", "node the agent reports to", "--lead", false},
		}},
	{"goal", "keep an agent working until a check command passes", {"goal"}, {NODE, {"text", "string", "the goal", "", true}, {"check", "string", "command that passes when the goal is met", "--check", true}, {"max", "integer", "most rounds", "--max", false}}},
	{"watcher", "start the watcher agent told about stuck nodes, failures, finished turns and overlapping edits", {"watcher"}, {{"with", "string", "claude, codex or opencode", "--with", false}, {"model", "string", "model for the watcher", "--model", false}}},
	{"trigger_add", "run a ctl command when files change, on a schedule or when CI fails", {"trigger", "add"}, {
			{"kind", "string", "change, every or ci", "", true},
			{"arg", "string", "path for change, duration (>= 1m) for every, or optional branch for ci", "", false},
			{"command", "array", "ctl command fields; {text} becomes what happened", "--", true},
		}},
	{"trigger_list", "every trigger with how often it fired", {"trigger", "list"}, {}},
	{"trigger_rm", "drop a trigger", {"trigger", "rm"}, {{"id", "integer", "trigger id", "", true}}},
	{"msg", "message another agent node; it reaches the agent between its steps or as its next prompt", {"msg"}, {NODE, {"text", "string", "message", "", true}}},
	{"ask", "ask the user a question and block until answered", {"ask"}, {
			NODE,
			{"question", "string", "the question", "", true},
			{"options", "string", "comma separated choices", "--options", false},
			{"timeout", "number", "give up after seconds", "--timeout", false},
		}},
	{"answer", "answer another node's pending question", {"answer"}, {NODE, {"text", "string", "the answer or an option number", "", true}}},
	{"board_set", "write a shared board entry", {"board", "set"}, {{"key", "string", "entry name", "", true}, {"text", "string", "content", "", true}}},
	{"board_get", "read a shared board entry", {"board", "get"}, {{"key", "string", "entry name", "", true}}},
	{"board_rm", "drop a shared board entry", {"board", "rm"}, {{"key", "string", "entry name", "", true}}},
	{"board_list", "every shared board entry", {"board", "list", "--json"}, {}},
	{"plan_add", "add an item to the plan checklist on the overview", {"plan", "add"}, {{"text", "string", "the item", "", true}, {"node", "string", "node doing it; merging it ticks the item", "--node", false}}},
	{"plan_done", "tick a plan item", {"plan", "done"}, {{"n", "integer", "item number", "", true}}},
	{"plan_list", "the plan checklist", {"plan", "list"}, {}},
	{"plan_clear", "clear the plan checklist", {"plan", "clear"}, {}},
	{"result_set", "leave this node's result for the stages or lead that wait on it, usually JSON", {"result", "set"}, {NODE, {"text", "string", "the result", "", true}}},
	{"result_get", "a node's result", {"result", "get"}, {NODE}},
	{"flow_run", "run a flow file of stages: agents, commands and questions", {"flow", "run"}, {
			{"file", "string", "path of the .flow file", "", true},
			{"task", "string", "what the flow works on", "", true},
			{"priority", "integer", "higher runs first when agents are limited", "--priority", false},
			{"lead", "string", "node the flow's agents report to", "--lead", false},
		}},
	{"flow_check", "check a flow file and list its stages", {"flow", "check"}, {{"file", "string", "path of the .flow file", "", true}}},
	{"flow_list", "every flow with its state and task", {"flow", "list"}, {}},
	{"flow_show", "a flow's stages and their instances", {"flow", "show"}, {{"id", "string", "flow id or name", "", true}}},
	{"flow_pause", "pause a flow", {"flow", "pause"}, {{"id", "string", "flow id or name", "", true}}},
	{"flow_resume", "resume a paused flow", {"flow", "resume"}, {{"id", "string", "flow id or name", "", true}}},
	{"flow_stop", "stop a flow", {"flow", "stop"}, {{"id", "string", "flow id or name", "", true}}},
	{"flow_max", "limit or show concurrent agents across all flows (0 for no limit)", {"flow", "max"}, {{"n", "integer", "most agents at once across all flows", "", false}}},
	{"link", "add an edge: pipe, or after with the command to run in the target", {"link"}, {
			{"from", "string", "source node", "", true},
			{"to", "string", "target node", "", true},
			{"kind", "string", "pipe, pipe-fail or after", "", true},
			{"command", "string", "command for an after link", "", false},
		}},
	{"unlink", "remove edges from a node, or to one target", {"unlink"}, {{"from", "string", "source node", "", true}, {"to", "string", "target node (omit to drop all outgoing edges)", "", false}}},
	{"tag", "add tags to a node", {"tag"}, {NODE, {"tags", "array", "tags", "", true}}},
	{"untag", "remove tags from a node", {"untag"}, {NODE, {"tags", "array", "tags", "", true}}},
	{"watch", "flag a node as stuck when silent, slow or failing repeatedly", {"watch"}, {
			NODE,
			{"quiet", "string", "busy but silent this long, like 10m", "--quiet", false},
			{"max", "string", "one command running this long", "--max", false},
			{"repeat", "integer", "the same command failing this many times", "--repeat", false},
			{"tokens", "integer", "an agent using more tokens than this; its tools are refused after", "--tokens", false},
			{"off", "boolean", "turn watching off", "--off", false},
		}},
	{"merge", "after the user approves, merge a node's worktree branch into the main checkout, close it and drop the worktree", {"merge"}, {
			NODE,
			{"into", "string", "branch the main checkout must have out", "--into", false},
			{"keep", "boolean", "keep the node and its worktree", "--keep", false},
			{"rebase", "boolean", "rebase onto the target branch before merging", "--rebase", false},
		}},
	{"checkpoint", "save the node's working tree, untracked files included", {"checkpoint"}, {NODE, {"label", "string", "what it is", "", false}}},
	{"checkpoints", "the node's checkpoints, newest first", {"checkpoints", "--json"}, {NODE}},
	{"rollback", "restore the node's working tree and branch to a checkpoint; the current state is saved first", {"rollback"}, {NODE, {"n", "integer", "1 is the newest checkpoint", "", true}}},
	{"review", "open a node paging this node's changes for the user", {"review"}, {NODE, {"base", "string", "base branch", "--base", false}}},
	{"diff", "what the agent in a node changed in one turn", {"diff"}, {NODE, {"n", "integer", "1 for the newest turn", "", false}}},
	{"close", "close a node", {"close"}, {NODE}},
	{"rule_on", "run a ctl command whenever a node emits an event; ok and failed match finished commands", {"on"}, {
			{"event", "string", "finished, ok, failed, exited, stuck, attention, ask, task_done...", "", true},
			{"target", "string", "node, @tag or *", "", true},
			{"max", "integer", "turn off after this many runs", "--max", false},
			{"command", "array", "ctl command fields; {node} {name} {text} {exit} {last} are filled in", "--", true},
		}},
	{"rules", "every rule with how often it ran", {"rules", "--json"}, {}},
	{"rule_off", "drop a rule", {"off"}, {{"id", "integer", "rule id", "", true}}},
	{"task_add", "queue a task; tagged tasks are handed to idle agent nodes with that tag", {"task", "add"}, {
			{"text", "string", "what to do", "", true},
			{"tag", "string", "nodes with this tag take it", "--tag", false},
			{"after", "string", "comma separated task ids that must be done first", "--after", false},
		}},
	{"task_list", "every task with its state and node", {"task", "list", "--json"}, {}},
	{"task_claim", "take the next ready task for a node", {"task", "claim"}, {NODE}},
	{"task_done", "mark a task done", {"task", "done"}, {{"id", "integer", "task id", "", true}, {"result", "string", "one line outcome", "--result", false}}},
	{"task_fail", "mark a task failed", {"task", "fail"}, {{"id", "integer", "task id", "", true}, {"result", "string", "why", "--result", false}}},
	{"task_rm", "drop a task", {"task", "rm"}, {{"id", "integer", "task id", "", true}}},
}

@(private = "file")
mcp_argv :: proc(t: Mcp_Tool, a: json.Object) -> (argv: []string, err: string) {
	out := make([dynamic]string, context.temp_allocator)
	tail := make([dynamic]string, context.temp_allocator)
	append(&out, ..t.cmd)
	flags := make([dynamic]string, context.temp_allocator)
	for p in t.params {
		v, has := a[p.name]
		if !has || v == nil {
			if p.required do return nil, fmt.tprintf("missing %s", p.name)
			continue
		}
		words := make([dynamic]string, context.temp_allocator)
		#partial switch x in v {
		case json.String:
			append(&words, string(x))
		case json.Integer:
			append(&words, fmt.tprintf("%d", x))
		case json.Float:
			append(&words, fmt.tprintf("%v", x))
		case json.Boolean:
			if x do append(&flags, p.flag)
			continue
		case json.Array:
			for e in x {
				s, ok := e.(json.String)
				if !ok do return nil, fmt.tprintf("%s takes strings", p.name)
				append(&words, string(s))
			}
		case:
			return nil, fmt.tprintf("bad %s", p.name)
		}
		switch p.flag {
		case "":
			for w in words do if w != "" || p.required do append(&out, w)
		case "--":
			append(&tail, "--")
			append(&tail, ..words[:])
		case:
			append(&flags, p.flag)
			for w in words do if w != "" do append(&flags, w)
		}
	}
	append(&out, ..flags[:])
	append(&out, ..tail[:])
	return out[:], ""
}

@(private = "file")
mcp_tools_json :: proc() -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"tools":[`)
	for t, i in MCP_TOOLS {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `{{"name":%s,"description":%s,"inputSchema":{{"type":"object","properties":{{`, to_json(t.name), to_json(t.doc))
		req := make([dynamic]string, context.temp_allocator)
		for p, j in t.params {
			if j > 0 do strings.write_byte(&sb, ',')
			items := `,"items":{"type":"string"}` if p.kind == "array" else ""
			fmt.sbprintf(&sb, `%s:{{"type":%s,"description":%s%s}}`, to_json(p.name), to_json(p.kind), to_json(p.doc), items)
			if p.required do append(&req, to_json(p.name))
		}
		fmt.sbprintf(&sb, `}},"required":[%s]}}}}`, strings.join(req[:], ",", context.temp_allocator))
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

@(private = "file")
mcp_answer :: proc(msg: json.Object) -> (result: string, err: string) {
	method, _ := msg["method"].(json.String)
	params, _ := msg["params"].(json.Object)
	switch method {
	case "initialize":
		version, _ := params["protocolVersion"].(json.String)
		if version == "" do version = "2025-06-18"
		return fmt.tprintf(`{{"protocolVersion":%s,"capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"votty","version":"1"}}}}`, to_json(string(version))), ""
	case "ping":
		return "{}", ""
	case "tools/list":
		return mcp_tools_json(), ""
	case "tools/call":
		name, _ := params["name"].(json.String)
		args, _ := params["arguments"].(json.Object)
		for t in MCP_TOOLS {
			if t.name != name do continue
			argv, aerr := mcp_argv(t, args)
			ok: bool
			body := aerr
			if aerr == "" {
				fixed, perr := ctl_prepare(argv)
				body = perr
				if perr == "" do ok, body = ctl_call(fixed)
			}
			if body == "" do body = "ok"
			return fmt.tprintf(`{{"content":[{{"type":"text","text":%s}}],"isError":%v}}`, to_json(body), !ok), ""
		}
		return "", fmt.tprintf("unknown tool %q", name)
	}
	return "", "method not found"
}

mcp_main :: proc() -> int {
	buf: [65536]u8
	pending := make([dynamic]u8)
	defer delete(pending)
	for {
		n, rerr := os.read(os.stdin, buf[:])
		if rerr != nil || n <= 0 do return 0
		append(&pending, ..buf[:n])
		for {
			nl := strings.index_byte(string(pending[:]), '\n')
			if nl < 0 do break
			line := strings.trim_space(string(pending[:nl]))
			if line != "" do mcp_message(line)
			remove_range(&pending, 0, nl + 1)
			free_all(context.temp_allocator)
		}
	}
}

@(private = "file")
mcp_message :: proc(line: string) {
	v, perr := json.parse(transmute([]u8)line, parse_integers = true, allocator = context.temp_allocator)
	msg, ok := v.(json.Object)
	if perr != nil || !ok {
		os.write_string(os.stdout, `{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}` + "\n")
		return
	}
	id, has_id := msg["id"]
	if !has_id do return
	idj, _ := json.marshal(id, allocator = context.temp_allocator)
	result, err := mcp_answer(msg)
	out: string
	if err != "" {
		out = fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32601,"message":%s}}}}`, string(idj), to_json(err))
	} else {
		out = fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, string(idj), result)
	}
	os.write_string(os.stdout, out)
	os.write_string(os.stdout, "\n")
}
