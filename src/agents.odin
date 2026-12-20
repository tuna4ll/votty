package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"

// the skill every agent started inside votty gets: claude through a plugin, codex as instructions
SKILL_MD :: `---
name: votty
description: Use inside the votty terminal (VOTTY_NODE is set) to split work across parallel agent nodes on their own git worktrees, run tests, builds and servers in nodes the user can watch, follow workers, ask the user and merge the results. Use it for any task with independent parts, any long running command, or when the user mentions votty, nodes, workers or the overview.
---

# Working in votty

You run inside votty, a terminal where every workspace is a node on a canvas. The user watches
every node live on the overview, with its state: running, done, failed or waiting for them.
` + "`votty ctl`" + ` drives it. ` + "`self`" + ` is your own node.

## Your role

- **Worker**: your first message came from another node (it starts with "Task" or says you are a
  votty worker). Do only that task, in your own directory. Commit your work on your branch when
  it is done. If you were given a task id, finish with ` + "`votty ctl task done ID --result \"<one line>\"`" + `.
  To ask or tell the lead something, ` + "`votty ctl msg LEAD \"<text>\"`" + ` (the node named in your task).
  Never type into other nodes, never merge.
- **Lead**: the user talks to you directly. You plan, do small things yourself, and hand
  independent parts to workers. The steps below are for the lead.

## Lead playbook

1. **Decide.** A change in one place or a few files: do it yourself. Two or more parts that do
   not touch the same files (API and UI, two modules, code and docs): use workers, at most four.
2. **Write the plan** where the user sees it, one item per part: ` + "`votty ctl plan add \"rate limit the API\"`" + `.
   Once a part's worker exists, link the item to it with ` + "`--node NAME`" + ` on add; merging that node ticks it.
   Tick other items with ` + "`votty ctl plan done N`" + `.
3. **Start a worker per part**, each on its own worktree and branch:
   ` + "`votty ctl spawn api \"<what, where, how to check it>\" --worktree --lead <your node name>`" + `.
   It writes the worker's first prompt, answers the folder trust question and places it under you.
   Add ` + "`--with codex`" + ` when the user asks for Codex, ` + "`--with opencode`" + ` for OpenCode. Name nodes after their part.
   Also spawn helpers when they save time: a reviewer for a finished worker (` + "`--with codex`" + ` if
   it was written by Claude), a test writer next to an implementer, or a node that reproduces a bug first.
4. **Set the goal.** ` + "`votty ctl goal api \"<done when>\" --check \"make test\"`" + ` runs the check after each
   of the worker's turns and sends failures back to it until it passes (8 rounds at most).
   For the whole job, set a goal on yourself the same way and keep going until it passes.
5. **Follow them.** ` + "`votty ctl wait NAME --timeout 540`" + ` returns when the worker's turn or command ends;
   call it again until it is done. ` + "`votty ctl list`" + ` shows every node's state and note.
   A node in "waiting" needs the user: tell them which one (they jump there with Ctrl+Shift+A).
   To tell a worker something while it runs, ` + "`votty ctl msg NAME \"<text>\"`" + `: it reaches the agent
   between its steps. Never type into an agent with ` + "`send`" + `.
   Never run ` + "`votty ctl events`" + `: it streams forever.
6. **Review.** ` + "`votty ctl status NAME --json`" + ` lists the changed files; read the diff with
   ` + "`git -C <worktree> diff main...HEAD`" + `. ` + "`votty ctl review NAME`" + ` opens it for the user.
7. **Merge only with consent.** ` + "`votty ctl ask self \"Merge feat/api into main?\" --options yes,no`" + `,
   and on yes ` + "`votty ctl merge NAME --yes`" + `. It refuses uncommitted work; have the worker commit.
8. **Report** in a few lines what each worker did and what is merged.

## Flows

For a job with fixed steps, write a flow file and run it with ` + "`votty ctl flow run FILE \"<task>\"`" + `:
` + "```" + `
limit 3
stage plan   -- "Split {task} into independent parts. votty ctl result set self '{\"items\":[...]}'"
stage build  each=plan worktree check="make test" retries=3 -- "Do {item}, part of {task}. Commit when done."
stage review each=build agent=codex -- "Review the changes of node {node} (votty ctl diff {node})."
stage ok     needs=review ask="Merge every part of {task}?"
stage land   each=build needs=ok serial run="votty ctl merge {node} --yes --rebase" retries=1 onfail="Rebase this branch onto main and resolve the conflicts, then commit."
` + "```" + `
A stage runs once its needs and its each= stage are done. ` + "`each=STAGE`" + ` gives one instance per node of
that stage, or per entry of its result's items; ` + "`each=list:a,b`" + ` and ` + "`each=cmd:SHELL`" + ` (one per output line)
work too. ` + "`best=3`" + ` runs three copies and keeps the smallest change that passed. ` + "`votty ctl flow show ID`" + `
follows it. When you are a worker, end with ` + "`votty ctl result set self '<json>'`" + `.

## Running things

- Builds, test suites and servers go in their own node, never in yours:
  ` + "`votty ctl new --bg --name server -- npm run dev`" + `, then ` + "`votty ctl read server --lines 20`" + `.
- A one-off command the user should see: ` + "`votty run -- make test`" + ` (output and exit status come back to you).
- Interactive programs: start them in a node, drive them with ` + "`votty ctl send NODE TEXT --enter`" + `,
  read them with ` + "`votty ctl read NODE --lines N`" + `.

## Rules

- Only type into nodes you started. ` + "`votty ctl list`" + ` shows the user's own nodes too.
- Ask with ` + "`votty ctl ask`" + ` before anything hard to undo: merges, closing nodes with work, deploys.
- Close workers once their branch is merged: ` + "`votty ctl close NAME`" + `.

## Commands

| command | does |
|---|---|
| ` + "`list`" + ` / ` + "`status NODE [--json]`" + ` | nodes, state, note, branch, changes |
| ` + "`new [--name N] [--cwd D] [--bg] [--worktree BRANCH] [--agent] [-- CMD...]`" + ` | open a node, prints its id |
| ` + "`send NODE TEXT [--enter] [--wait]`" + ` / ` + "`paste NODE TEXT`" + ` | type into a node |
| ` + "`spawn NAME TASK [--worktree] [--with codex] [--lead NODE]`" + ` | start an agent on a task |
| ` + "`goal NODE TEXT --check CMD [--max N]`" + ` | keep an agent going until CMD passes |
| ` + "`flow run FILE TASK`" + ` / ` + "`flow show ID`" + ` | run and follow a flow file |
| ` + "`result set self TEXT`" + ` / ` + "`result get NODE`" + ` / ` + "`wait NODE --result`" + ` | hand a result on, read it, wait for it |
| ` + "`watcher`" + ` | a cheap agent that reacts to stuck nodes, failures and overlapping edits |
| ` + "`trigger add change PATH\\|every 1h\\|ci -- CMD`" + ` | run a ctl command on file changes, a schedule or failed CI |
| ` + "`msg NODE TEXT`" + ` | message an agent node, delivered between its steps |
| ` + "`read NODE --last`" + ` / ` + "`read NODE --lines N`" + ` | its last command's output, or its screen |
| ` + "`wait NODE [--idle S] [--timeout S]`" + ` | until its next command or agent turn ends |
| ` + "`history NODE`" + ` | commands and turns it ran, with exit codes |
| ` + "`link FROM TO after CMD`" + ` / ` + "`pipe`" + ` / ` + "`pipe-fail`" + `, ` + "`unlink FROM [TO]`" + ` | edges between nodes |
| ` + "`task add TEXT --tag T`" + ` / ` + "`task list`" + ` / ` + "`task done ID`" + ` | a queue that idle agents tagged T take from |
| ` + "`tag NODE TAG`" + ` | group nodes; ` + "`@TAG`" + ` addresses all of them |
| ` + "`plan add TEXT [--node NAME]`" + ` / ` + "`plan done N`" + ` / ` + "`plan list`" + ` | the checklist on the overview |
| ` + "`board set KEY TEXT`" + ` | notes on the overview for the user and every node |
| ` + "`ask NODE QUESTION --options A,B`" + ` / ` + "`notify NODE TEXT`" + ` | get the user |
| ` + "`diff NODE [N]`" + ` | what an agent changed in its Nth newest turn |
| ` + "`review NODE`" + ` / ` + "`merge NODE --yes`" + ` / ` + "`checkpoints NODE`" + ` / ` + "`rollback NODE N`" + ` | git |
| ` + "`close NODE`" + ` / ` + "`rename NODE NAME`" + ` / ` + "`focus NODE`" + ` | housekeeping |
`

// codex runs shell commands in a sandbox that cannot reach the votty socket
CODEX_NOTE :: "# votty in Codex\n\nYour shell sandbox cannot reach votty, so `votty ctl` fails there. Use the votty MCP tools instead: each command below is a tool with the same name and arguments (list, status, new, send, read, wait, link, task_add, board_set, ask, review, merge, close and the rest).\n\n"

SESSION_NOTE :: "You run inside the votty terminal, where the user watches every node live. Always run tests, builds and other commands the user would want to see with `votty run -- <command>` instead of directly: it runs them in your node's runs node and gives you the output and exit status. Start servers and watchers in their own node with `votty ctl new --bg --name server -- <command>` and read them with `votty ctl read server --lines 20`. Load the votty skill before splitting work across workers."

OPENCODE_SESSION_NOTE :: "Run inside the votty terminal, where the user watches every node live. Run tests, builds and other commands the user should see with `votty run -- <command>` instead of directly. Start servers and watchers in their own node with `votty ctl new --bg --name server -- <command>` and read them with `votty ctl read server --lines 20`. Load the votty skill before splitting work across workers. Messages from other nodes arrive between your turns."

OPENCODE_PLUGIN_TS :: `import { Plugin } from "@opencode/plugin"
import { execFile } from "node:child_process"
import { readFileSync } from "node:fs"
import { join } from "node:path"

const NODE = process.env.VOTTY_NODE || ""
const BIN = process.env.VOTTY_BIN || ""
const EXE = BIN ? join(BIN, "votty") : "votty"
let NOTE = ""
try {
	NOTE = readFileSync(join(import.meta.dir, "votty-note.txt"), "utf8").trim()
} catch (e) {}

function ctl(args, timeout) {
	return new Promise(function (resolve) {
		execFile(EXE, ["ctl"].concat(args), { timeout: timeout || 60000, maxBuffer: 1048576 }, function (err, stdout, stderr) {
			const out = ((stdout || "") + (stderr || "")).trim()
			resolve({ ok: !err, out: out })
		})
	})
}

export default Plugin.define({
	id: "votty",
	async setup(ctx) {
		if (!NODE) return
		const tops = new Map()
		const seen = new Set()
		const busy = new Map()
		const pending = new Map()
		let asking = false

		async function isTop(sid) {
			if (tops.has(sid)) return tops.get(sid)
			let top = false
			try {
				const s = await ctx.session.get({ sessionID: sid })
				top = s && s.parentID ? false : true
			} catch (e) {
				top = false
			}
			tops.set(sid, top)
			return top
		}

		await ctl(["agent", NODE, "Resume", ""])

		await ctx.session.hook("prompt", async function (e) {
			if (!(await isTop(e.sessionID))) return
			if (!seen.has(e.sessionID)) {
				seen.add(e.sessionID)
				await ctl(["agent", NODE, "Resume", e.sessionID])
			}
			await ctl(["agent", NODE, "UserPromptSubmit", ""])
		})

		await ctx.session.hook("context", function (e) {
			if (NOTE && Array.isArray(e.system) && !e.system.some(function (m) { return m && m.type === "text" && m.text === NOTE })) {
				e.system.push({ type: "text", text: NOTE })
			}
		})

		try {
			const path = join(import.meta.dir, "votty.md")
			const content = readFileSync(path, "utf8")
			await ctx.skill.transform(function (editor) {
				editor.add({ id: "votty", name: "votty", description: "Work with votty nodes, workers and the overview", path: path, content: content })
			})
		} catch (e) {}

		await ctx.tool.hook("execute.before", async function (e) {
			const input = e.input || {}
			const pick = input.command || input.filePath || input.file_path || input.path || input.url || input.pattern || input.description
			let what = e.tool
			if (pick) what = e.tool + ": " + String(pick)
			if (what.length > 200) what = what.slice(0, 200)
			const r = await ctl(["agent", NODE, "PreToolUse", what])
			if (!r.ok && r.out.indexOf("token budget") >= 0) throw new Error(r.out)
		})

		async function onExec(type, data) {
			const sid = data.sessionID
			const top = await isTop(sid)
			if (type === "session.execution.started") {
				if (top) {
					busy.set(sid, (busy.get(sid) || 0) + 1)
					await ctl(["agent", NODE, "UserPromptSubmit", ""])
				}
				return
			}
			if (top) {
				const n = (busy.get(sid) || 0) - 1
				if (n > 0) busy.set(sid, n)
				else busy.delete(sid)
			}
			if (!top) return
			if (busy.size > 0) return
			const inbox = await ctl(["inbox", NODE])
			if (inbox.ok && inbox.out !== "") {
				try {
					await ctx.session.prompt({ sessionID: sid, text: inbox.out })
					return
				} catch (e) {}
			}
			let tokens = 0
			try {
				const s = await ctx.session.get({ sessionID: sid })
				if (s && s.tokens) tokens = s.tokens.input + s.tokens.output + s.tokens.cache.write
			} catch (e) {}
			await ctl(["agent", NODE, "Stop", tokens > 0 ? String(tokens) : ""])
		}

		async function onAsked(data) {
			if (asking) return
			asking = true
			const sid = data.sessionID
			pending.set(data.id, sid)
			const what = data.action + ": " + (data.resources || []).join(" ")
			const r = await ctl(["ask", NODE, what, "--options", "allow,deny", "--permission", "--timeout", "3600"], 3700000)
			pending.delete(data.id)
			asking = false
			const ans = r.out.trim().toLowerCase()
			if (!r.ok || (ans !== "allow" && ans !== "deny")) return
			try {
				const list = await ctx.permission.list({ sessionID: sid })
				const still = Array.isArray(list) && list.some(function (p) { return p.id === data.id })
				if (still) await ctx.permission.reply({ sessionID: sid, requestID: data.id, decision: ans === "allow" ? "once" : "reject" })
			} catch (e) {}
		}

		async function onReplied(data) {
			if (!pending.has(data.requestID)) return
			await ctl(["answer", NODE, data.reply === "reject" ? "deny" : "allow"])
		}

		const ac = new AbortController()
		;(async function () {
			try {
				const it = ctx.event.subscribe({
					types: [
						"session.execution.started",
						"session.execution.succeeded",
						"session.execution.failed",
						"session.execution.interrupted",
						"permission.asked",
						"permission.replied",
					],
					signal: ac.signal,
				})
				for await (const ev of it) {
					const type = ev.type
					const data = ev.data
					if (type === "permission.asked") {
						void onAsked(data)
					} else if (type === "permission.replied") {
						void onReplied(data)
					} else {
						await onExec(type, data)
					}
				}
			} catch (e) {}
		})()

		return async function () {
			ac.abort()
			await ctl(["agent", NODE, "SessionEnd", ""])
		}
	},
})
`

HOOK_EVENTS :: [?]string{"SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Notification", "Stop", "SessionEnd"}

// subcommands that are not a session, so they run untouched
CLAUDE_TOOLS :: "accept-program|agents|attach|auth|auto-mode|doctor|gateway|import|install|logs|mcp|plugin|purge|respawn|rm|setup-token|stop|ultrareview|update"
CODEX_TOOLS :: "agents|exec|e|review|login|logout|mcp|plugin|mcp-server|app-server|remote-control|completion|update|doctor|sandbox|debug|apply|a|queue|archive|delete|migrate-rollouts|unarchive|cloud|exec-server|features|help"
OPENCODE_TOOLS :: "auth|run|serve|service|api|debug|plugin|mcp|models|session|stats|upgrade|update|uninstall|acp|machine|pair|reload|mini"

// read only votty commands claude may run without asking
CLAUDE_ALLOWED :: [?]string{"list", "status", "read", "history", "wait", "board", "notify", "ask", "task", "checkpoints", "msg", "diff", "plan", "spawn", "goal", "result", "flow"}
CODEX_ALLOWED :: [?]string{"list", "status", "read", "history", "wait", "board_set", "board_get", "board_list", "notify", "ask", "task_add", "task_list", "task_claim", "task_done", "task_fail", "checkpoints", "msg", "diff", "plan_add", "plan_done", "plan_list", "spawn", "goal", "result_set", "result_get", "flow_run", "flow_show"}

self_exe :: proc() -> string {
	buf: [4096]u8
	n, err := linux.readlink("/proc/self/exe", buf[:])
	if err != nil || n <= 0 do return "votty"
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

// the first program called name on PATH that is not one of the wrappers
@(private = "file")
find_real :: proc(name, bin: string) -> string {
	return fmt.tprintf(
		"real=; IFS=:; for d in $PATH; do case \"$d\" in '%s'|*/votty-[0-9]*/bin) continue;; esac; [ -x \"$d/%s\" ] && {{ real=$d/%s; break; }}; done; unset IFS\n[ -n \"$real\" ] || {{ echo 'votty: %s is not installed' >&2; exit 127; }}\n",
		bin, name, name, name,
	)
}

// writes the claude and opencode plugins, the codex instructions and wrappers that start all three with them;
// returns the wrappers' directory, which goes first on every pane's PATH
agent_kit :: proc() -> string {
	dir := integration_dir()
	exe := self_exe()
	bin := fmt.tprintf("%s/bin", dir)
	plugin := fmt.tprintf("%s/claude-plugin", dir)
	opencode_plugin := fmt.tprintf("%s/opencode-plugin", dir)
	for d in ([]string{bin, plugin, opencode_plugin, fmt.tprintf("%s/.claude-plugin", plugin), fmt.tprintf("%s/skills", plugin), fmt.tprintf("%s/skills/votty", plugin), fmt.tprintf("%s/hooks", plugin)}) {
		os.make_directory(d, USER_ONLY)
	}
	write_if_changed(fmt.tprintf("%s/.claude-plugin/plugin.json", plugin), "{\"name\": \"votty\", \"description\": \"Work with votty nodes, workers and the overview\", \"version\": \"1.0.0\"}\n")
	write_if_changed(fmt.tprintf("%s/skills/votty/SKILL.md", plugin), SKILL_MD)
	write_if_changed(fmt.tprintf("%s/index.ts", opencode_plugin), OPENCODE_PLUGIN_TS)
	write_if_changed(fmt.tprintf("%s/votty.md", opencode_plugin), SKILL_MD)
	write_if_changed(fmt.tprintf("%s/votty-note.txt", opencode_plugin), OPENCODE_SESSION_NOTE)
	hooks := strings.builder_make(context.temp_allocator)
	strings.write_string(&hooks, "{\"hooks\": {")
	for ev, i in HOOK_EVENTS {
		// a permission request waits for the user on the overview
		timeout := 3600 if ev == "PermissionRequest" else 60
		fmt.sbprintf(&hooks, "%s\"%s\": [{{\"hooks\": [{{\"type\": \"command\", \"command\": \"'%s' ctl hook %s\", \"timeout\": %d}}]}}]", ", " if i > 0 else "", ev, exe, ev, timeout)
	}
	strings.write_string(&hooks, "}}\n")
	write_if_changed(fmt.tprintf("%s/hooks/hooks.json", plugin), strings.to_string(hooks))
	allow := strings.builder_make(context.temp_allocator)
	strings.write_string(&allow, "{\"permissions\": {\"allow\": [")
	for c, i in CLAUDE_ALLOWED do fmt.sbprintf(&allow, "%s\"Bash(votty ctl %s:*)\"", ", " if i > 0 else "", c)
	strings.write_string(&allow, "]}}\n")
	settings := fmt.tprintf("%s/claude-settings.json", dir)
	write_if_changed(settings, strings.to_string(allow))
	codex_md := fmt.tprintf("%s/codex-instructions.md", dir)
	skill := SKILL_MD
	write_if_changed(codex_md, strings.concatenate({CODEX_NOTE, skill[strings.index(skill[3:], "---") + 7:]}, context.temp_allocator))

	claude := fmt.tprintf(
		"#!/bin/sh\n%scase \"$1\" in %s) exec \"$real\" \"$@\";; esac\nexec \"$real\" --plugin-dir '%s' --settings '%s' \"$@\"\n",
		find_real("claude", bin), CLAUDE_TOOLS, plugin, settings,
	)
	approve := strings.builder_make(context.temp_allocator)
	for t in CODEX_ALLOWED do fmt.sbprintf(&approve, "-c 'mcp_servers.votty.tools.%s.approval_mode=\"approve\"' ", t)
	codex := fmt.tprintf(
		"#!/bin/sh\n%scase \"$1\" in %s) exec \"$real\" \"$@\";; esac\nreport() {{ [ -n \"$VOTTY_NODE\" ] && '%s' ctl agent \"$VOTTY_NODE\" \"$1\" </dev/null >/dev/null 2>&1; }}\ntrap '' INT\nreport Screen\n\"$real\" -c \"developer_instructions='''$(cat '%s')'''\" -c 'tui.notifications=[\"approval-requested\"]' -c check_for_update_on_startup=false -c \"mcp_servers.votty.command='%s'\" -c 'mcp_servers.votty.args=[\"mcp\"]' -c 'mcp_servers.votty.env_vars=[\"VOTTY_SOCKET\",\"VOTTY_NODE\"]' -c 'mcp_servers.votty.tool_timeout_sec=600' %s\"$@\"\ns=$?\nreport SessionEnd\nexit $s\n",
		find_real("codex", bin), CODEX_TOOLS, exe, codex_md, exe, strings.to_string(approve),
	)
	opencode := fmt.tprintf(
		"#!/bin/sh\n%scase \"$1\" in %s) exec \"$real\" \"$@\";; esac\nOPENCODE_CONFIG_CONTENT='{{\"plugins\":[\"%s\"]}}' exec \"$real\" --standalone \"$@\"\n",
		find_real("opencode", bin), OPENCODE_TOOLS, opencode_plugin,
	)
	for w in ([][2]string{{"claude", claude}, {"codex", codex}, {"opencode", opencode}}) {
		path := fmt.tprintf("%s/%s", bin, w[0])
		write_if_changed(path, w[1])
		os.chmod(path, {.Read_User, .Write_User, .Execute_User})
	}
	link := fmt.tprintf("%s/votty", bin)
	if target, _ := os.read_link(link, context.temp_allocator); target != exe {
		os.remove(link)
		os.symlink(exe, link)
	}
	return bin
}

// votty ctl hook EVENT: what a Claude Code hook runs; it never fails the agent
hook_client :: proc(args: []string) -> int {
	node := os.get_env("VOTTY_NODE", context.temp_allocator)
	if len(args) < 1 || node == "" do return 0
	data, _ := os.read_entire_file(os.stdin, context.temp_allocator)
	v, _ := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	in_obj, _ := v.(json.Object)
	text: json.String
	switch args[0] {
	case "SessionStart":
		// stdout of this hook becomes part of Claude's context
		fmt.println(SESSION_NOTE)
		text, _ = in_obj["session_id"].(json.String)
	case "PreToolUse":
		text, _ = in_obj["tool_name"].(json.String)
	case "Notification":
		text, _ = in_obj["message"].(json.String)
	case "PermissionRequest":
		return permission_hook(node, in_obj)
	case "PostToolUse":
		if ok, msgs := ctl_call({"inbox", node}); ok && msgs != "" do print_hook_json(struct {
				hookSpecificOutput: Hook_Context,
			}{Hook_Context{"PostToolUse", msgs}})
		return 0
	}
	// messages that arrive as the turn ends keep the agent going
	if args[0] == "Stop" {
		if ok, msgs := ctl_call({"inbox", node}); ok && msgs != "" {
			print_hook_json(struct {
				decision, reason: string,
			}{"block", msgs})
			return 0
		}
	}
	if args[0] == "Stop" {
		path, _ := in_obj["transcript_path"].(json.String)
		text = json.String(fmt.tprintf("%d", transcript_tokens(string(path))))
	}
	ok, body := ctl_call({"agent", node, args[0], string(text)})
	// exit 2 makes Claude Code refuse the tool and show the agent why
	if !ok && args[0] == "PreToolUse" && strings.has_prefix(body, "token budget") {
		fmt.eprintln(body)
		return 2
	}
	return 0
}

// tokens a Claude Code session used: input, output and cache writes, once per message
@(private = "file")
transcript_tokens :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return 0
	seen := make(map[string]bool, allocator = context.temp_allocator)
	total := 0
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if !strings.contains(line, `"usage"`) do continue
		v, perr := json.parse_string(line, parse_integers = true, allocator = context.temp_allocator)
		if perr != nil do continue
		msg, _ := v.(json.Object)["message"].(json.Object)
		usage, _ := msg["usage"].(json.Object)
		id, _ := msg["id"].(json.String)
		if usage == nil || seen[id] do continue
		seen[id] = true
		for k in ([]string{"input_tokens", "output_tokens", "cache_creation_input_tokens"}) {
			n, _ := usage[k].(json.Integer)
			total += int(n)
		}
	}
	return total
}

// asks on the node's card; nothing printed leaves the decision to Claude's own prompt
@(private = "file")
permission_hook :: proc(node: string, in_obj: json.Object) -> int {
	tool, _ := in_obj["tool_name"].(json.String)
	input, _ := in_obj["tool_input"].(json.Object)
	what := string(tool)
	for key in ([]string{"command", "file_path", "url", "pattern"}) {
		if v, ok := input[key].(json.String); ok {
			what = fmt.tprintf("%s: %s", tool, v)
			break
		}
	}
	ok, answer := ctl_call({"ask", node, what, "--options", "allow,deny", "--permission"})
	if !ok || (answer != "allow" && answer != "deny") do return 0
	if answer == "allow" {
		fmt.println(`{"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": {"behavior": "allow"}}}`)
	} else {
		fmt.println(`{"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": {"behavior": "deny", "message": "The user denied this from the votty overview."}}}`)
	}
	return 0
}

Hook_Context :: struct {
	hookEventName:     string,
	additionalContext: string,
}

@(private = "file")
print_hook_json :: proc(out: any) {
	data, err := json.marshal(out, allocator = context.temp_allocator)
	if err == nil do fmt.println(string(data))
}
