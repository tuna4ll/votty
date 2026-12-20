package git

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// runs a program without a shell and returns what it printed with its exit status
run_capture :: proc(argv: []string, allocator := context.temp_allocator) -> (out: string, code: int) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return "", -1
	cargv := make([]cstring, len(argv) + 1, context.temp_allocator)
	for a, i in argv do cargv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	pid := posix.fork()
	if pid < 0 {
		posix.close(fds[0])
		posix.close(fds[1])
		return "", -1
	}
	if pid == 0 {
		posix.dup2(fds[1], 1)
		posix.dup2(fds[1], 2)
		posix.close(fds[0])
		posix.close(fds[1])
		posix.execvp(cargv[0], raw_data(cargv))
		posix._exit(127)
	}
	posix.close(fds[1])
	buf: [4096]u8
	sb := strings.builder_make(allocator)
	for {
		n := posix.read(fds[0], &buf[0], len(buf))
		if n < 0 {
			if posix.errno() == .EINTR do continue
			break
		}
		if n == 0 do break
		if len(sb.buf) < 1 << 20 do strings.write_bytes(&sb, buf[:n])
	}
	posix.close(fds[0])
	st: i32
	for posix.waitpid(pid, &st, {}) < 0 && posix.errno() == .EINTR {}
	code = int((st >> 8) & 0xff) if st & 0x7f == 0 else 128 + int(st & 0x7f)
	return strings.trim_space(strings.to_string(sb)), code
}

@(private = "file")
worktree_counter: int

// adds a git worktree next to the repository that holds dir; branch defaults to votty/node-N
make_worktree :: proc(dir, branch: string) -> (path: string, err: string) {
	if dir == "" do return "", "no directory to start from"
	root, code := run_capture({"git", "-C", dir, "rev-parse", "--show-toplevel"})
	if code != 0 do return "", fmt.tprintf("not a git repository: %s", dir)
	b := branch
	if b == "" {
		worktree_counter += 1
		b = fmt.tprintf("votty/node-%d-%d", posix.getpid(), worktree_counter)
	}
	if strings.has_prefix(b, "-") do return "", "bad branch name"
	slug, _ := strings.replace_all(b, "/", "-", context.temp_allocator)
	parent := root[:max(strings.last_index_byte(root, '/'), 0)]
	target := fmt.tprintf("%s/%s-%s", parent, filepath.base(root), slug)
	msg: string
	msg, code = run_capture({"git", "-C", root, "worktree", "add", "-b", b, target})
	if code != 0 && branch != "" {
		// the branch may already exist
		msg, code = run_capture({"git", "-C", root, "worktree", "add", target, b})
	}
	if code != 0 do return "", fmt.tprintf("git worktree add failed: %s", msg)
	return target, ""
}

@(private = "file")
git_head :: proc(dir: string) -> (branch: string, detached: bool, ok: bool) {
	d := dir
	for d != "" && d != "/" {
		dot := fmt.tprintf("%s/.git", d)
		head := ""
		if os.is_dir(dot) {
			head = fmt.tprintf("%s/HEAD", dot)
		} else if data, err := os.read_entire_file(dot, context.temp_allocator); err == nil {
			// worktrees point at their git dir from a file
			s := strings.trim_space(string(data))
			if strings.has_prefix(s, "gitdir: ") {
				gdir := s[8:]
				if !filepath.is_abs(gdir) do gdir, _ = filepath.join({d, gdir}, context.temp_allocator)
				head = fmt.tprintf("%s/HEAD", gdir)
			}
		}
		if head != "" {
			data, err := os.read_entire_file(head, context.temp_allocator)
			if err != nil do return "", false, false
			s := strings.trim_space(string(data))
			if strings.has_prefix(s, "ref: refs/heads/") do return s[16:], false, true
			return s[:min(len(s), 8)], true, true
		}
		i := strings.last_index_byte(d, '/')
		d = d[:max(i, 0)]
	}
	return "", false, false
}

// the checked out branch of the repository holding dir, read from .git without running git
git_branch :: proc(dir: string) -> string {
	b, _, ok := git_head(dir)
	return b if ok else ""
}

Diff_Stat :: struct {
	files:      int `json:"files"`,
	insertions: int `json:"insertions"`,
	deletions:  int `json:"deletions"`,
	untracked:  int `json:"untracked"`,
}

// the branch a node's work is compared against: origin's default, else main or master
default_base :: proc(dir: string) -> string {
	if out, code := run_capture({"git", "-C", dir, "rev-parse", "--abbrev-ref", "origin/HEAD"}); code == 0 && out != "" do return out
	for b in ([]string{"main", "master"}) {
		if _, code := run_capture({"git", "-C", dir, "rev-parse", "--verify", "--quiet", b}); code == 0 do return b
	}
	return "HEAD"
}

// where the branch left base, so a diff shows only this node's work
merge_base :: proc(dir, base: string) -> string {
	out, code := run_capture({"git", "-C", dir, "merge-base", base, "HEAD"})
	return out if code == 0 && out != "" else "HEAD"
}

// changes since the merge base, committed or not, plus untracked files
diff_stat :: proc(dir: string) -> (st: Diff_Stat, ok: bool) {
	if git_branch(dir) == "" do return
	base := merge_base(dir, default_base(dir))
	out, code := run_capture({"git", "-C", dir, "diff", "--shortstat", base})
	if code != 0 do return
	// "3 files changed, 120 insertions(+), 8 deletions(-)"
	for part in strings.split(out, ",", context.temp_allocator) {
		f := strings.fields(part, context.temp_allocator)
		if len(f) < 2 do continue
		n, _ := strconv.parse_int(f[0], 10)
		switch {
		case strings.has_prefix(f[1], "file"):
			st.files = n
		case strings.has_prefix(f[1], "insertion"):
			st.insertions = n
		case strings.has_prefix(f[1], "deletion"):
			st.deletions = n
		}
	}
	untracked, ucode := run_capture({"git", "-C", dir, "ls-files", "--others", "--exclude-standard"})
	if ucode == 0 && untracked != "" do st.untracked = strings.count(untracked, "\n") + 1
	return st, true
}

diff_label :: proc(st: Diff_Stat) -> string {
	if st == {} do return ""
	s := fmt.tprintf("%df +%d −%d", st.files, st.insertions, st.deletions)
	if st.untracked > 0 do s = fmt.tprintf("%s ?%d", s, st.untracked)
	return s
}

@(private = "file")
CHECKPOINT_SH :: `set -e
cd "$1"
git rev-parse --verify -q HEAD >/dev/null
idx=$(mktemp "$(git rev-parse --git-path votty-index.XXXXXX)")
trap 'rm -f "$idx"' EXIT
cp "$(git rev-parse --git-path index)" "$idx" 2>/dev/null || rm -f "$idx"
GIT_INDEX_FILE="$idx" git add -A
tree=$(GIT_INDEX_FILE="$idx" git write-tree)
last=$(git for-each-ref --sort=-refname --count=1 --format='%(objectname)' "refs/votty/$2/")
if [ -n "$last" ] && [ "$(git rev-parse "$last^{tree}")" = "$tree" ] && [ "$(git rev-parse "$last^")" = "$(git rev-parse HEAD)" ]; then
	git rev-parse --short "$last"
	exit 0
fi
c=$(git commit-tree "$tree" -p HEAD -m "$3")
git update-ref "refs/votty/$2/$(date +%s%N)" "$c"
git rev-parse --short "$c"`

@(private = "file")
ROLLBACK_SH :: `set -e
cd "$1"
git reset -q --hard "$2^"
git clean -fdq
git read-tree -u --reset "$2"
git reset -q`

// saves the whole working tree, untracked files included, under refs/votty/NODE without touching it
checkpoint :: proc(dir: string, node: int, label: string) -> (sha: string, ok: bool) {
	out, code := run_capture({"sh", "-c", CHECKPOINT_SH, "sh", dir, fmt.tprintf("%d", node), label})
	return out, code == 0
}

Checkpoint :: struct {
	sha:   string `json:"sha"`,
	label: string `json:"label"`,
	age:   string `json:"age"`,
}

checkpoints :: proc(dir: string, node: int) -> []Checkpoint {
	out, code := run_capture({"git", "-C", dir, "for-each-ref", "--sort=-refname", "--format=%(objectname:short)%09%(creatordate:relative)%09%(contents:subject)", fmt.tprintf("refs/votty/%d/", node)})
	list := make([dynamic]Checkpoint, context.temp_allocator)
	if code != 0 do return nil
	for line in strings.split_lines(out, context.temp_allocator) {
		f := strings.split_n(line, "\t", 3, context.temp_allocator)
		if len(f) == 3 do append(&list, Checkpoint{f[0], f[2], f[1]})
	}
	return list[:]
}

@(private = "file")
is_hex_sha :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) do return false
	}
	return true
}

// puts the working tree and branch back to a checkpoint, saving the current state first
rollback :: proc(dir: string, node: int, sha: string) -> string {
	if !is_hex_sha(sha) do return "invalid checkpoint sha"
	if _, ok := checkpoint(dir, node, "before rollback"); !ok do return "cannot save the current state"
	if out, code := run_capture({"sh", "-c", ROLLBACK_SH, "sh", dir, sha}); code != 0 do return fmt.tprintf("rollback failed: %s", out)
	return ""
}

// merges a node's worktree branch into the branch its main checkout has out
merge_worktree :: proc(dir, into: string, rebase := false) -> (top, branch, err: string) {
	code: int
	top, code = run_capture({"git", "-C", dir, "rev-parse", "--show-toplevel"})
	if code != 0 do return "", "", "not a git repository"
	own, _ := run_capture({"git", "-C", top, "rev-parse", "--absolute-git-dir"})
	common, _ := run_capture({"git", "-C", top, "rev-parse", "--path-format=absolute", "--git-common-dir"})
	if own == common do return "", "", "the node is not on a linked worktree"
	main := filepath.dir(common)
	b, detached, ok := git_head(top)
	if !ok || detached || b == "" do return "", "", "the worktree has no branch checked out"
	branch = b
	if dirty, _ := run_capture({"git", "-C", top, "status", "--porcelain"}); dirty != "" do return "", "", "the node has uncommitted changes; commit them first"
	target, main_detached, main_ok := git_head(main)
	if !main_ok || main_detached || target == "" do return "", "", "the main checkout has no branch checked out"
	if into != "" && into != target do return "", "", fmt.tprintf("the main checkout has %s out, not %s", target, into)
	if dirty, _ := run_capture({"git", "-C", main, "status", "--porcelain", "--untracked-files=no"}); dirty != "" do return "", "", "the main checkout has uncommitted changes"
	// a merge queue puts each branch on top of what landed before it
	if rebase {
		if _, rcode := run_capture({"git", "-C", top, "rebase", target}); rcode != 0 {
			conflicts, _ := run_capture({"git", "-C", top, "diff", "--name-only", "--diff-filter=U"})
			run_capture({"git", "-C", top, "rebase", "--abort"})
			return "", "", fmt.tprintf("rebasing %s onto %s conflicts in:\n%s", branch, target, conflicts)
		}
	}
	if out, mcode := run_capture({"git", "-C", main, "merge", "--no-ff", "--no-edit", branch}); mcode != 0 {
		conflicts, _ := run_capture({"git", "-C", main, "diff", "--name-only", "--diff-filter=U"})
		run_capture({"git", "-C", main, "merge", "--abort"})
		if conflicts != "" do return "", "", fmt.tprintf("merging %s into %s conflicts in:\n%s", branch, target, conflicts)
		return "", "", fmt.tprintf("git merge failed: %s", out)
	}
	return top, branch, ""
}

// drops a merged worktree and its branch; the reason when git refuses
remove_worktree :: proc(top, branch: string) -> string {
	common, code := run_capture({"git", "-C", top, "rev-parse", "--path-format=absolute", "--git-common-dir"})
	if code != 0 || common == "" do return "cannot find main repository for worktree"
	main := filepath.dir(common)
	if out, rcode := run_capture({"git", "-C", main, "worktree", "remove", top}); rcode != 0 do return out
	if out, bcode := run_capture({"git", "-C", main, "branch", "-d", branch}); bcode != 0 do return out
	return ""
}

// the two trees around the agent's Nth newest turn: the checkpoint before it, or the commit it started from
turn_range :: proc(dir: string, node, n: int) -> (from, to, label: string, ok: bool) {
	list := checkpoints(dir, node)
	if n < 1 || n > len(list) do return
	to, label = list[n - 1].sha, list[n - 1].label
	from = list[n].sha if n < len(list) else fmt.tprintf("%s^", to)
	return from, to, label, true
}
