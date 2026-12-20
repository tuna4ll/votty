package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "gfx"
import "vendor:glfw"

// what happened while the user was away, shown as a card when they come back
Recap_Kind :: enum u8 {
	Turn,
	Opened,
	Goal_Met,
	Goal_Failed,
	Merged,
	Stuck,
	Asked,
	Failed,
	Closed,
}

Recap_Event :: struct {
	at:     time.Tick,
	kind:   Recap_Kind,
	text:   string,
	tokens: int,
}

Recap_Row :: struct {
	text:  string,
	color: u32,
}

// unfocused for a minute, or focused but untouched for five, counts as away
AWAY_UNFOCUSED :: time.Minute
AWAY_IDLE :: 5 * time.Minute

recap_free :: proc(app: ^App) {
	for e in app.recap_log do delete(e.text)
	delete(app.recap_log)
	recap_close(app)
	delete(app.recap)
	delete(app.rec.dir)
}

recap_close :: proc(app: ^App) {
	for r in app.recap do delete(r.text)
	clear(&app.recap)
	app.dirty = true
}

recap_note :: proc(app: ^App, kind: string, ws: ^Workspace, extra: string) {
	name := string(ws.name[:])
	e := Recap_Event{at = time.tick_now()}
	switch kind {
	case "finished":
		if ws.agent_at != .None {
			e.kind = .Turn
			e.tokens = max(ws.tokens - ws.recap_tokens, 0)
			ws.recap_tokens = ws.tokens
		} else if ws.exit_code != 0 {
			cmd := ws.history[len(ws.history) - 1].command if len(ws.history) > 0 else "a command"
			e.kind, e.text = .Failed, fmt.aprintf("%s: `%s` failed (exit %d)", name, cmd, ws.exit_code)
		} else do return
	case "exited":
		if ws.exit_code == 0 do return
		e.kind, e.text = .Failed, fmt.aprintf("%s exited %d", name, ws.exit_code)
	case "opened":
		e.kind, e.text = .Opened, fmt.aprintf("%s opened", name)
	case "flow":
		e.kind = .Goal_Met if strings.has_suffix(extra, "done") else .Goal_Failed
		e.text = fmt.aprintf("flow %s", extra)
	case "goal":
		e.kind = .Goal_Met if strings.has_prefix(extra, "met") else .Goal_Failed
		e.text = fmt.aprintf("%s goal %s", name, extra)
	case "merged":
		e.kind, e.text = .Merged, fmt.aprintf("%s merged %s", name, extra)
	case "stuck":
		e.kind, e.text = .Stuck, fmt.aprintf("%s looked stuck: %s", name, extra)
	case "ask", "permission", "notify":
		e.kind, e.text = .Asked, fmt.aprintf("%s asked: %s", name, extra)
	case "closed":
		e.kind, e.text = .Closed, fmt.aprintf("%s closed", name)
	case:
		return
	}
	if len(app.recap_log) >= 500 {
		for x in app.recap_log[:100] do delete(x.text)
		remove_range(&app.recap_log, 0, 100)
	}
	append(&app.recap_log, e)
}

recap_rows :: proc(app: ^App, since: time.Tick) -> []Recap_Row {
	u := ui(app)
	rows := make([dynamic]Recap_Row, context.temp_allocator)
	turns, tokens, opened, failed := 0, 0, 0, 0
	events := make([dynamic]Recap_Event, context.temp_allocator)
	for e in app.recap_log {
		if time.tick_diff(since, e.at) < 0 do continue
		#partial switch e.kind {
		case .Turn:
			turns += 1
			tokens += e.tokens
			continue
		case .Opened:
			opened += 1
		case .Failed, .Goal_Failed:
			failed += 1
		}
		append(&events, e)
	}
	waiting := make([dynamic]Recap_Row, context.temp_allocator)
	for ws in app.spaces {
		if ws.ask.serial == 0 && !ws.attention do continue
		append(&waiting, Recap_Row{fmt.tprintf("%s waits for you: %s", string(ws.name[:]), string(ws.note[:]) if len(ws.note) > 0 else "a question"), u.yellow})
	}
	if turns == 0 && len(events) == 0 && len(waiting) == 0 do return nil
	append(&rows, Recap_Row{fmt.tprintf("While you were away · %s", short_duration(time.tick_since(since))), u.cyan})
	parts := make([dynamic]string, context.temp_allocator)
	if turns > 0 do append(&parts, fmt.tprintf("%d agent turn%s", turns, "" if turns == 1 else "s"))
	if tokens > 0 do append(&parts, fmt.tprintf("%s tokens", short_count(tokens)))
	if opened > 0 do append(&parts, fmt.tprintf("%d node%s opened", opened, "" if opened == 1 else "s"))
	if failed > 0 do append(&parts, fmt.tprintf("%d failure%s", failed, "" if failed == 1 else "s"))
	if len(parts) > 0 do append(&rows, Recap_Row{strings.join(parts[:], " · ", context.temp_allocator), u.dim})
	SHOWN :: 12
	if len(events) > SHOWN do append(&rows, Recap_Row{fmt.tprintf("… %d earlier", len(events) - SHOWN), u.faint})
	for e in events[max(len(events) - SHOWN, 0):] {
		c := u.blue
		#partial switch e.kind {
		case .Goal_Met, .Merged:
			c = u.green
		case .Goal_Failed, .Failed:
			c = u.red
		case .Stuck, .Asked:
			c = u.yellow
		case .Closed:
			c = u.faint
		}
		append(&rows, Recap_Row{fmt.tprintf("%s ago  %s", short_duration(time.tick_since(e.at)), e.text), c})
	}
	append(&rows, ..waiting[:])
	return rows[:]
}

short_count :: proc(n: int) -> string {
	if n >= 1_000_000 do return fmt.tprintf("%.1fM", f64(n) / 1e6)
	if n >= 1000 do return fmt.tprintf("%dk", n / 1000)
	return fmt.tprintf("%d", n)
}

recap_open :: proc(app: ^App, since: time.Tick) -> bool {
	rows := recap_rows(app, since)
	if len(rows) == 0 do return false
	recap_close(app)
	for r in rows do append(&app.recap, Recap_Row{strings.clone(r.text), r.color})
	return true
}

// any key, click or the window coming back; true when it opened the recap
user_present :: proc(app: ^App) -> bool {
	now := time.tick_now()
	since, gap := app.present_at, AWAY_IDLE
	if app.away_from != {} do since, gap = app.away_from, AWAY_UNFOCUSED
	app.present_at, app.away_from = now, {}
	if since == {} || time.tick_diff(since, now) < gap do return false
	return recap_open(app, since)
}

user_left :: proc(app: ^App) {
	if app.away_from == {} do app.away_from = time.tick_now()
}

draw_recap :: proc(app: ^App, w, h: int) {
	if len(app.recap) == 0 do return
	r := &app.r
	f := &app.f
	u := ui(app)
	gfx.push_rect(r, 0, 0, f32(w), f32(h), gfx.pack(0x000000, 0.35))
	gfx.flush_rects(r, .Solid)
	lh := f32(f.cell_h) + 8
	pw := min(f32(w) * 0.7, f32(f.cell_w * 100))
	ph := lh * f32(len(app.recap) + 1) + 36
	px := (f32(w) - pw) / 2
	py := f32(h) * 0.14
	gfx.push_rect(r, px, py, pw, ph, gfx.pack(u.card, 1))
	box(r, px, py, pw, ph, gfx.pack(u.cyan, 1))
	gfx.flush_rects(r, .Solid)
	y := py + 16
	for row, i in app.recap {
		x := px + 22
		if i > 1 do x = gfx.draw_text(r, f, x, y, "▌", gfx.pack(row.color, 1)) + 6
		gfx.draw_text(r, f, x, y, row.text, gfx.pack(row.color if i < 2 else u.fg, 1), px + pw - 20)
		y += lh
	}
	gfx.draw_text(r, f, px + 22, y + 4, "any key to close · votty ctl recap shows it again", gfx.pack(u.faint, 1))
	gfx.flush_glyphs(r, f)
}

// record start [--every 2s] | record stop FILE.gif|FILE.mp4 [--fps 10]: a sped up film of the overview
Recorder :: struct {
	dir:    string,
	every:  time.Duration,
	next:   time.Tick,
	frames: int,
	since:  time.Tick,
}

record_tick :: proc(app: ^App) {
	rec := &app.rec
	if rec.dir == "" || time.tick_diff(time.tick_now(), rec.next) > 0 do return
	rec.next = time.tick_add(time.tick_now(), rec.every)
	record_frame(app, fmt.tprintf("%s/%05d.png", rec.dir, rec.frames))
	rec.frames += 1
}

// draws the overview fitted to every node into the back buffer and saves it without showing it
@(private = "file")
record_frame :: proc(app: ^App, path: string) {
	fw, fh := glfw.GetFramebufferSize(app.win)
	ov := &app.ov
	pan, zoom, fitted := ov.pan, ov.zoom, ov.fitted
	if !ov.open {
		cam := fit_cam(app)
		ov.pan, ov.zoom = cam.pan, cam.zoom
		ov.fitted = len(app.spaces)
	}
	draw_overview(app, int(fw), int(fh))
	app.shot = path
	take_shot(app, int(fw), int(fh))
	app.shot = ""
	gfx.end_frame(&app.r)
	if !ov.open do ov.pan, ov.zoom, ov.fitted = pan, zoom, fitted
	app.dirty = true
}

@(private = "file")
RECORD_ENCODE :: `d=$1; out=$2; fps=$3; note=$4
trap 'rm -rf -- "$d"' EXIT
case "$out" in
*.gif) ffmpeg -y -loglevel error -framerate "$fps" -i "$d/%05d.png" -vf "scale='min(1280,iw)':-2:flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4" "$d/out.gif" && mv -- "$d/out.gif" "$out" ;;
*) ffmpeg -y -loglevel error -framerate "$fps" -i "$d/%05d.png" -vf "scale='min(1920,iw)':-2" -c:v libx264 -pix_fmt yuv420p "$d/out.mp4" && mv -- "$d/out.mp4" "$out" ;;
esac && [ "$note" = 1 ] && notify-send -a votty -- "Recording saved" "$out"`

recording_command :: proc(app: ^App, args: ^[dynamic]string) -> Ctl_Result {
	rec := &app.rec
	USAGE :: "usage: record start [--every 2s] | record stop FILE.gif|FILE.mp4 [--fps 10] | record status"
	if len(args) < 1 do return {ok = false, body = USAGE}
	switch args[0] {
	case "start":
		every_s, has := option(args, "--every")
		every := 2 * time.Second
		if has {
			d, ok := parse_duration(every_s)
			if !ok || d < time.Second do return {ok = false, body = "--every needs at least 1s"}
			every = d
		}
		if rec.dir != "" do return {ok = false, body = "already recording"}
		if !on_path("ffmpeg") do return {ok = false, body = "recording needs ffmpeg"}
		// shortcut: frames are full size PNGs on disk, about 10 MB a minute at 2s; downscale if long recordings matter
		dir := fmt.tprintf("%s/record-%d-%d", state_dir(), os.get_pid(), time.time_to_unix(time.now()))
		if os.make_directory_all(dir) != nil do return {ok = false, body = fmt.tprintf("cannot create %s", dir)}
		rec^ = {dir = strings.clone(dir), every = every, next = time.tick_now(), since = time.tick_now()}
		app.dirty = true
		return {ok = true, body = dir}
	case "stop":
		fps_s, has_fps := option(args, "--fps")
		fps := 10
		if has_fps {
			n, ok := strconv.parse_int(fps_s, 10)
			if !ok || n < 1 || n > 60 do return {ok = false, body = "bad --fps"}
			fps = n
		}
		if rec.dir == "" do return {ok = false, body = "not recording"}
		if len(args) < 2 || !(strings.has_suffix(args[1], ".gif") || strings.has_suffix(args[1], ".mp4")) do return {ok = false, body = USAGE}
		if rec.frames == 0 do return {ok = false, body = "no frames yet"}
		spawn_detached({"sh", "-c", RECORD_ENCODE, "sh", rec.dir, args[1], fmt.tprintf("%d", fps), "1" if app.cfg.notify else "0"})
		body := fmt.tprintf("encoding %d frames into %s", rec.frames, args[1])
		delete(rec.dir)
		rec^ = {}
		app.dirty = true
		return {ok = true, body = body}
	case "status":
		if rec.dir == "" do return {ok = true, body = "not recording"}
		return {ok = true, body = fmt.tprintf("recording: %d frames over %s", rec.frames, short_duration(time.tick_since(rec.since)))}
	}
	return {ok = false, body = USAGE}
}

@(private = "file")
on_path :: proc(name: string) -> bool {
	for d in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) {
		if d == "" do continue
		cp := strings.clone_to_cstring(fmt.tprintf("%s/%s", d, name), context.temp_allocator)
		st: posix.stat_t
		if posix.stat(cp, &st) == .OK && posix.S_ISREG(st.st_mode) && posix.access(cp, {.X_OK}) == .OK do return true
	}
	return false
}

draw_rec_badge :: proc(app: ^App, w, h: int) {
	if app.rec.dir == "" do return
	r := &app.r
	f := &app.f
	u := ui(app)
	text := fmt.tprintf("● rec %s", short_duration(time.tick_since(app.rec.since)))
	tw := f32(gfx.text_width(f, text) + 20)
	x := f32(w) - tw - 12
	y := f32(h - f.cell_h - 22)
	if app.ov.open do y -= f32(f.cell_h + 12)
	gfx.push_rect(r, x, y, tw, f32(f.cell_h + 10), gfx.pack(u.head, 1))
	box(r, x, y, tw, f32(f.cell_h + 10), gfx.pack(u.red, 1))
	gfx.flush_rects(r, .Solid)
	gfx.draw_text(r, f, x + 10, y + 5, text, gfx.pack(u.red, 1))
	gfx.flush_glyphs(r, f)
}
