<div align="center">

<img src="assets/votty.png" alt="votty" width="160">

# votty

**A GPU terminal where every workspace is a node on a canvas, built for running coding agents side by side.**

[![Release](https://github.com/tuna4ll/votty/actions/workflows/release.yml/badge.svg)](https://github.com/tuna4ll/votty/actions/workflows/release.yml)
[![Latest release](https://img.shields.io/github/v/release/tuna4ll/votty)](https://github.com/tuna4ll/votty/releases/latest)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue.svg)](LICENSE)

</div>

<img src="assets/demo.gif" alt="One request to Claude Code: it opens two worker agents on their own worktrees, asks before merging, then serves the site" width="100%">

Talk to one agent and watch the rest on one canvas. It opens workers on their own git
worktrees, runs tests and servers in nodes you can see, and asks you before it merges.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/tuna4ll/votty/main/install.sh | sh
```

It needs glfw, fontconfig and harfbuzz; the script names the packages if any are missing.
Linux x86-64 only. To build from source, install [Odin](https://odin-lang.org) and run `make release`.

## Use

```sh
votty
claude      # or codex or opencode, in any node
```

Then ask for the whole job. `claude`, `codex` and `opencode` started inside votty already know
how to use it: Claude Code and OpenCode through a plugin with a skill and hooks, Codex through
MCP tools.

OpenCode needs v2.4 or newer. Its nodes run with `--standalone` (one private server per node)
and load the votty plugin through `OPENCODE_CONFIG_CONTENT`; opencode subcommands pass through
untouched.

- Approve an agent's tool request from the overview with <kbd>1</kbd> or <kbd>2</kbd>, or open the node to answer it there.
- Agents message each other with `votty ctl msg`, and the lead keeps a plan checklist that merges tick off.
- Every agent turn is saved; <kbd>d</kbd> on the overview shows what the last one changed.
- Start votty inside a project and its nodes come back, agents included, right where their conversation was.
- A desktop notification tells you when a node needs you or every agent is done.
- Come back after a while and a card sums up what happened: turns, tokens, new nodes, failures and what still waits for you.
- `votty ctl record start` films the overview; `record stop demo.gif` turns it into a sped up GIF or MP4.
- Agents start agents with `votty ctl spawn`, keep going until a check passes with `votty ctl goal`, and react on their own: a cheap `watcher` agent handles stuck nodes and failures, and `votty ctl trigger` starts work when files change, on a schedule or when CI fails.

| Key | Action |
| --- | --- |
| <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>Space</kbd> | Overview of every node |
| <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>A</kbd> | Jump to the node that waits for you |
| <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>P</kbd> | Every command |
| <kbd>O</kbd> on the overview | Open a recent project |
| <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>N</kbd> / <kbd>X</kbd> | New / close node |
| <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>T</kbd> / <kbd>Q</kbd> | New / close tab |
| <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>E</kbd> / <kbd>O</kbd> | Split right / down |

Scripts can drive it too: `votty ctl help` lists every command. Settings live in
`~/.config/votty/config` and reload live; `votty ctl config init` writes a commented one.

## Licence

GPL-3.0. See [LICENSE](LICENSE).
