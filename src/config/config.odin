package config

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../term"
import "vendor:glfw"

Action :: enum u8 {
	None,
	Copy,
	Paste,
	Search,
	Font_Up,
	Font_Down,
	Font_Reset,
	Scroll_Page_Up,
	Scroll_Page_Down,
	Scroll_Top,
	Scroll_Bottom,
	New_Tab,
	Close_Tab,
	Next_Tab,
	Prev_Tab,
	Tab_1, Tab_2, Tab_3, Tab_4, Tab_5, Tab_6, Tab_7, Tab_8, Tab_9,
	Split_Right,
	Split_Down,
	Close_Pane,
	Focus_Left,
	Focus_Right,
	Focus_Up,
	Focus_Down,
	Resize_Left,
	Resize_Right,
	Resize_Up,
	Resize_Down,
	New_Workspace,
	Close_Workspace,
	Next_Workspace,
	Prev_Workspace,
	Overview,
	Reload_Config,
	Jump_Waiting,
	Send_Output,
	Palette,
}

Binding :: struct {
	key:    i32,
	mods:   term.Mods,
	action: Action,
}

Config :: struct {
	font:          string,
	font_size:     f32,
	font_weight:   string,
	shell:         string,
	scrollback:    int,
	width, height: int, // cells
	fg, bg:        u32,
	cursor_color:  u32,
	cursor_shape:  term.Cursor_Shape,
	cursor_blink:  bool,
	palette:       [16]u32,
	palette_set:   [16]bool,
	opacity:       f32,
	bold_bright:   bool,
	platform:      string,
	persistent:    bool,
	integration:   bool, // inject prompt markers into bash and zsh
	restore:       bool, // reopen the nodes of the last session
	stats:         bool,
	image_memory:  int, // bytes for all panes together
	padding:       int,
	line_height:   f32,
	letter_spacing: int,
	selection:     u32,
	copy_on_select: bool,
	right_click:   Right_Click,
	scroll_lines:  int,
	word_chars:    string,
	tab_bar:       Tab_Bar,
	cwd:           string, // where the first node starts
	run_tabs:      int,
	max_agents:    int, // agent nodes the task queue keeps busy at once; 0 no limit
	animations:    bool,
	notify:        bool, // desktop notifications while the window is not focused
	env:           [dynamic]string, // KEY=value for every pane
	theme:         string,
	sources:       [dynamic]string, // files this config was read from
	bindings:      [dynamic]Binding,
}

Right_Click :: enum u8 {
	Copy_Paste, // copy a selection, otherwise paste
	Paste,
	None,
}

Tab_Bar :: enum u8 {
	Auto,
	Always,
	Never,
}

Setting :: struct {
	name: string,
	hint: string, // accepted values
	doc:  string,
	live: bool, // takes effect on reload, not only at startup
}

// every plain setting; prefixed ones (color0..15, env.NAME, bind KEYS) are handled apart
SETTINGS := [?]Setting {
	{"font", "fontconfig family", "font family", true},
	{"font_size", "4..200", "size in points", true},
	{"font_weight", "light, regular, medium, bold or a number", "weight of the regular face", true},
	{"line_height", "0.5..3", "cell height as a multiple of the font's", true},
	{"letter_spacing", "-4..32", "pixels added to the cell width", true},
	{"theme", "a built-in name or a file in the themes directory", "color scheme; later color settings override it", true},
	{"foreground", "#rrggbb", "default text color", true},
	{"background", "#rrggbb", "default background color", true},
	{"cursor_color", "#rrggbb", "cursor color", true},
	{"selection_color", "#rrggbb", "selection highlight", true},
	{"cursor_shape", "block, underline or bar", "cursor shape", true},
	{"cursor_blink", "true or false", "blink the cursor", true},
	{"opacity", "0..1", "background opacity, needs a value below 1 at startup", true},
	{"bold_is_bright", "true or false", "bold text uses the bright colors", true},
	{"padding", "0..100", "pixels around the text of a pane", true},
	{"tab_bar", "auto, always or never", "when to show the tab bar", true},
	{"copy_on_select", "true or false", "copy text as soon as it is selected", true},
	{"right_click", "copy_paste, paste or none", "what the right mouse button does", true},
	{"scroll_lines", "1..100", "lines per wheel notch", true},
	{"word_chars", "characters", "non alphanumerics a double click keeps in a word", true},
	{"run_tabs", "1..100", "finished commands kept in a runs node", true},
	{"max_agents", "0..100", "agent nodes the task queue keeps working at once, 0 for no limit", true},
	{"animations", "true or false", "move the overview, cards and edges smoothly", true},
	{"notify", "true or false", "desktop notifications when a node needs you or every agent is done", true},
	{"image_memory", "1..16384", "megabytes of images across all panes", true},
	{"shell", "path", "default shell for new panes", true},
	{"working_directory", "path", "where the first node starts", true},
	{"scrollback", "0..1000000", "history lines of new panes", true},
	{"shell_integration", "true or false", "report commands from bash and zsh", true},
	{"columns", "10..1000", "initial window width in cells", false},
	{"rows", "3..500", "initial window height in cells", false},
	{"restore_session", "true or false", "reopen the nodes of the last session", false},
	{"platform", "auto, x11 or wayland", "window system", false},
	{"persistent_buffers", "true or false", "write rows straight to mapped gpu memory", false},
	{"stats", "true or false", "print rendering statistics on exit", false},
}

expand_home :: proc(path: string, allocator := context.temp_allocator) -> string {
	if !strings.has_prefix(path, "~") do return strings.clone(path, allocator)
	return strings.concatenate({os.get_env("HOME", context.temp_allocator), path[1:]}, allocator)
}

DEFAULT_BINDINGS := [?]struct {
	keys:   string,
	action: Action,
} {
	{"ctrl+shift+c", .Copy},
	{"ctrl+shift+v", .Paste},
	{"ctrl+shift+f", .Search},
	{"ctrl+shift+equal", .Font_Up},
	{"ctrl+shift+minus", .Font_Down},
	{"ctrl+shift+0", .Font_Reset},
	{"shift+page_up", .Scroll_Page_Up},
	{"shift+page_down", .Scroll_Page_Down},
	{"shift+home", .Scroll_Top},
	{"shift+end", .Scroll_Bottom},
	{"ctrl+shift+t", .New_Tab},
	{"ctrl+shift+q", .Close_Tab},
	{"ctrl+shift+right", .Next_Tab},
	{"ctrl+shift+left", .Prev_Tab},
	{"ctrl+shift+1", .Tab_1},
	{"ctrl+shift+2", .Tab_2},
	{"ctrl+shift+3", .Tab_3},
	{"ctrl+shift+4", .Tab_4},
	{"ctrl+shift+5", .Tab_5},
	{"ctrl+shift+6", .Tab_6},
	{"ctrl+shift+7", .Tab_7},
	{"ctrl+shift+8", .Tab_8},
	{"ctrl+shift+9", .Tab_9},
	{"ctrl+shift+e", .Split_Right},
	{"ctrl+shift+o", .Split_Down},
	{"ctrl+shift+w", .Close_Pane},
	{"ctrl+shift+h", .Focus_Left},
	{"ctrl+shift+l", .Focus_Right},
	{"ctrl+shift+k", .Focus_Up},
	{"ctrl+shift+j", .Focus_Down},
	{"ctrl+shift+alt+h", .Resize_Left},
	{"ctrl+shift+alt+l", .Resize_Right},
	{"ctrl+shift+alt+k", .Resize_Up},
	{"ctrl+shift+alt+j", .Resize_Down},
	{"ctrl+shift+n", .New_Workspace},
	{"ctrl+shift+x", .Close_Workspace},
	{"ctrl+shift+page_down", .Next_Workspace},
	{"ctrl+shift+page_up", .Prev_Workspace},
	{"ctrl+shift+space", .Overview},
	{"ctrl+shift+r", .Reload_Config},
	{"ctrl+shift+a", .Jump_Waiting},
	{"ctrl+shift+s", .Send_Output},
	{"ctrl+shift+p", .Palette},
}

KEY_NAMES := [?]struct {
	name: string,
	key:  i32,
} {
	{"space", glfw.KEY_SPACE},
	{"enter", glfw.KEY_ENTER},
	{"tab", glfw.KEY_TAB},
	{"escape", glfw.KEY_ESCAPE},
	{"backspace", glfw.KEY_BACKSPACE},
	{"insert", glfw.KEY_INSERT},
	{"delete", glfw.KEY_DELETE},
	{"left", glfw.KEY_LEFT},
	{"right", glfw.KEY_RIGHT},
	{"up", glfw.KEY_UP},
	{"down", glfw.KEY_DOWN},
	{"page_up", glfw.KEY_PAGE_UP},
	{"page_down", glfw.KEY_PAGE_DOWN},
	{"home", glfw.KEY_HOME},
	{"end", glfw.KEY_END},
	{"equal", glfw.KEY_EQUAL},
	{"plus", glfw.KEY_EQUAL},
	{"minus", glfw.KEY_MINUS},
	{"comma", glfw.KEY_COMMA},
	{"period", glfw.KEY_PERIOD},
	{"slash", glfw.KEY_SLASH},
	{"semicolon", glfw.KEY_SEMICOLON},
	{"apostrophe", glfw.KEY_APOSTROPHE},
	{"grave", glfw.KEY_GRAVE_ACCENT},
	{"bracket_left", glfw.KEY_LEFT_BRACKET},
	{"bracket_right", glfw.KEY_RIGHT_BRACKET},
	{"backslash", glfw.KEY_BACKSLASH},
}

parse_keys :: proc(s: string) -> (b: Binding, ok: bool) {
	rest := s
	for part in strings.split_iterator(&rest, "+") {
		p := strings.to_lower(strings.trim_space(part), context.temp_allocator)
		switch p {
		case "ctrl", "control":
			b.mods += {.Ctrl}
		case "shift":
			b.mods += {.Shift}
		case "alt":
			b.mods += {.Alt}
		case "super":
			b.mods += {.Super}
		case:
			if b.key != 0 do return b, false
			switch {
			case len(p) == 1 && p[0] >= 'a' && p[0] <= 'z':
				b.key = glfw.KEY_A + i32(p[0] - 'a')
			case len(p) == 1 && p[0] >= '0' && p[0] <= '9':
				b.key = glfw.KEY_0 + i32(p[0] - '0')
			case len(p) >= 2 && p[0] == 'f':
				n, nok := strconv.parse_int(p[1:])
				if !nok || n < 1 || n > 12 do return b, false
				b.key = glfw.KEY_F1 + i32(n - 1)
			case:
				for k in KEY_NAMES do if k.name == p do b.key = k.key
				if b.key == 0 do return b, false
			}
		}
	}
	return b, b.key != 0
}

config_defaults :: proc(c: ^Config) {
	c.font = strings.clone("monospace")
	c.font_size = 11
	c.scrollback = 10000
	c.width = 100
	c.height = 30
	c.fg = term.DEFAULT_FG
	c.bg = term.DEFAULT_BG
	c.cursor_color = term.DEFAULT_FG
	c.cursor_blink = true
	c.opacity = 1
	c.bold_bright = true
	c.platform = strings.clone("auto")
	c.persistent = true
	c.integration = true
	c.restore = true
	c.image_memory = 320 << 20
	c.padding = 4
	c.line_height = 1
	c.selection = 0x5577aa
	c.scroll_lines = 3
	c.word_chars = strings.clone(term.WORD_CHARS)
	c.run_tabs = 8
	c.animations = true
	c.notify = true
	for d in DEFAULT_BINDINGS {
		b, _ := parse_keys(d.keys)
		b.action = d.action
		append(&c.bindings, b)
	}
}

config_destroy :: proc(c: ^Config) {
	delete(c.font)
	delete(c.font_weight)
	delete(c.shell)
	delete(c.platform)
	delete(c.word_chars)
	delete(c.cwd)
	delete(c.theme)
	for e in c.env do delete(e)
	delete(c.env)
	for f in c.sources do delete(f)
	delete(c.sources)
	delete(c.bindings)
}

config_path :: proc(allocator := context.temp_allocator) -> string {
	if x := os.get_env("XDG_CONFIG_HOME", context.temp_allocator); x != "" {
		return strings.concatenate({x, "/votty/config"}, allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	return strings.concatenate({home, "/.config/votty/config"}, allocator)
}

@(private = "file")
parse_bool :: proc(v: string) -> (bool, bool) {
	switch v {
	case "true", "yes", "on", "1":
		return true, true
	case "false", "no", "off", "0":
		return false, true
	}
	return false, false
}

MAX_INCLUDE_DEPTH :: 8

// a missing main file is fine; bad lines are collected and skipped
config_load :: proc(c: ^Config, path: string, errors: ^[dynamic]string, depth := 0) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		if depth > 0 do append(errors, fmt.tprintf("%s: cannot read this file", path))
		return
	}
	append(&c.sources, strings.clone(path))
	text := string(data)
	n := 0
	for raw in strings.split_lines_iterator(&text) {
		n += 1
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' do continue
		eq := strings.index_byte(line, '=')
		if eq < 0 {
			append(errors, fmt.tprintf("%s:%d: expected key = value", path, n))
			continue
		}
		key := strings.trim_space(line[:eq])
		val := strings.trim_space(line[eq + 1:])
		if key == "include" {
			// relative includes follow the file that names them
			inc := expand_home(val)
			if !strings.has_prefix(inc, "/") {
				if slash := strings.last_index_byte(path, '/'); slash >= 0 {
					inc = fmt.tprintf("%s/%s", path[:slash], inc)
				}
			}
			if depth >= MAX_INCLUDE_DEPTH {
				append(errors, fmt.tprintf("%s:%d: includes nested too deeply", path, n))
			} else {
				config_load(c, inc, errors, depth + 1)
			}
			continue
		}
		if msg := config_set(c, key, val); msg != "" do append(errors, fmt.tprintf("%s:%d: %s", path, n, msg))
	}
}

find_setting :: proc(name: string) -> ^Setting {
	for &st in SETTINGS do if st.name == name do return &st
	return nil
}

// applies one setting; the result explains a rejected one and is empty on success
config_set :: proc(c: ^Config, key, val: string) -> string {
	if config_apply(c, key, val) do return ""
	if st := find_setting(key); st != nil do return fmt.tprintf("bad value %q for %s, expected %s", val, key, st.hint)
	if strings.has_prefix(key, "bind ") do return fmt.tprintf("bad binding %q = %q", key[5:], val)
	if strings.has_prefix(key, "color") do return fmt.tprintf("bad %s, expected #rrggbb and color0..color15", key)
	if strings.has_prefix(key, "env.") do return fmt.tprintf("bad environment variable %q", key[4:])
	// point at the closest name for a typo
	best, best_d := "", 4
	for st in SETTINGS {
		d := strings.levenshtein_distance(key, st.name, context.temp_allocator)
		if d < best_d do best, best_d = st.name, d
	}
	if best != "" do return fmt.tprintf("unknown setting %q, did you mean %s?", key, best)
	return fmt.tprintf("unknown setting %q", key)
}

@(private = "file")
config_apply :: proc(c: ^Config, key, val: string) -> bool {
	color :: proc(v: string) -> (u32, bool) {
		return term.parse_color(v)
	}
	switch {
	case key == "font":
		if val == "" do return false
		delete(c.font)
		c.font = strings.clone(val)
	case key == "font_weight":
		// fontconfig names like light, regular, medium, semibold or a number
		for ch in val do if !(ch >= 'a' && ch <= 'z') && !(ch >= '0' && ch <= '9') do return false
		delete(c.font_weight)
		c.font_weight = strings.clone(val)
	case key == "font_size":
		v, ok := strconv.parse_f32(val)
		if !ok || v < 4 || v > 200 do return false
		c.font_size = v
	case key == "shell":
		delete(c.shell)
		c.shell = strings.clone(val)
	case key == "scrollback":
		v, ok := strconv.parse_int(val)
		if !ok || v < 0 || v > 1_000_000 do return false
		c.scrollback = v
	case key == "columns":
		v, ok := strconv.parse_int(val)
		if !ok || v < 10 || v > 1000 do return false
		c.width = v
	case key == "rows":
		v, ok := strconv.parse_int(val)
		if !ok || v < 3 || v > 500 do return false
		c.height = v
	case key == "foreground":
		c.fg = color(val) or_return
	case key == "background":
		c.bg = color(val) or_return
	case key == "cursor_color":
		c.cursor_color = color(val) or_return
	case key == "cursor_shape":
		switch val {
		case "block":
			c.cursor_shape = .Block
		case "underline":
			c.cursor_shape = .Underline
		case "bar", "beam":
			c.cursor_shape = .Bar
		case:
			return false
		}
	case key == "cursor_blink":
		c.cursor_blink = parse_bool(val) or_return
	case key == "opacity":
		v, ok := strconv.parse_f32(val)
		if !ok || v < 0 || v > 1 do return false
		c.opacity = v
	case key == "bold_is_bright":
		c.bold_bright = parse_bool(val) or_return
	case key == "image_memory":
		v, ok := strconv.parse_int(val)
		if !ok || v < 1 || v > 16384 do return false
		c.image_memory = v << 20
	case key == "restore_session":
		c.restore = parse_bool(val) or_return
	case key == "notify":
		c.notify = parse_bool(val) or_return
	case key == "shell_integration":
		c.integration = parse_bool(val) or_return
	case key == "stats":
		c.stats = parse_bool(val) or_return
	case key == "persistent_buffers":
		c.persistent = parse_bool(val) or_return
	case key == "platform":
		if val != "auto" && val != "x11" && val != "wayland" do return false
		delete(c.platform)
		c.platform = strings.clone(val)
	case key == "theme":
		apply_theme(c, val) or_return
		delete(c.theme)
		c.theme = strings.clone(val)
	case key == "padding":
		v, ok := strconv.parse_int(val)
		if !ok || v < 0 || v > 100 do return false
		c.padding = v
	case key == "line_height":
		v, ok := strconv.parse_f32(val)
		if !ok || v < 0.5 || v > 3 do return false
		c.line_height = v
	case key == "letter_spacing":
		v, ok := strconv.parse_int(val)
		if !ok || v < -4 || v > 32 do return false
		c.letter_spacing = v
	case key == "selection_color":
		c.selection = color(val) or_return
	case key == "copy_on_select":
		c.copy_on_select = parse_bool(val) or_return
	case key == "right_click":
		switch val {
		case "copy_paste":
			c.right_click = .Copy_Paste
		case "paste":
			c.right_click = .Paste
		case "none":
			c.right_click = .None
		case:
			return false
		}
	case key == "scroll_lines":
		v, ok := strconv.parse_int(val)
		if !ok || v < 1 || v > 100 do return false
		c.scroll_lines = v
	case key == "word_chars":
		delete(c.word_chars)
		c.word_chars = strings.clone(val)
	case key == "tab_bar":
		switch val {
		case "auto":
			c.tab_bar = .Auto
		case "always":
			c.tab_bar = .Always
		case "never":
			c.tab_bar = .Never
		case:
			return false
		}
	case key == "working_directory":
		delete(c.cwd)
		c.cwd = strings.clone(expand_home(val))
	case key == "run_tabs":
		v, ok := strconv.parse_int(val)
		if !ok || v < 1 || v > 100 do return false
		c.run_tabs = v
	case key == "animations":
		c.animations = parse_bool(val) or_return
	case key == "max_agents":
		v, ok := strconv.parse_int(val)
		if !ok || v < 0 || v > 100 do return false
		c.max_agents = v
	case strings.has_prefix(key, "env."):
		name := key[4:]
		if name == "" || strings.contains_any(name, "= \t") do return false
		prefix := strings.concatenate({name, "="}, context.temp_allocator)
		for e, i in c.env do if strings.has_prefix(e, prefix) {
			delete(e)
			ordered_remove(&c.env, i)
			break
		}
		append(&c.env, strings.concatenate({name, "=", val}))
	case strings.has_prefix(key, "color"):
		i, ok := strconv.parse_int(key[5:])
		if !ok || i < 0 || i > 15 do return false
		c.palette[i] = color(val) or_return
		c.palette_set[i] = true
	case strings.has_prefix(key, "bind "):
		b := parse_keys(strings.trim_space(key[5:])) or_return
		action := Action.None
		if val != "none" {
			found := false
			for a in Action {
				name, _ := fmt.enum_value_to_string(a)
				if strings.equal_fold(name, val) {
					action = a
					found = true
				}
			}
			if !found do return false
		}
		// a later binding for the same keys replaces the earlier one
		for i := len(c.bindings) - 1; i >= 0; i -= 1 {
			if c.bindings[i].key == b.key && c.bindings[i].mods == b.mods do ordered_remove(&c.bindings, i)
		}
		b.action = action
		if action != .None do append(&c.bindings, b)
	case:
		return false
	}
	return true
}

lookup_binding :: proc(c: ^Config, key: i32, mods: term.Mods) -> Action {
	for b in c.bindings do if b.key == key && b.mods == mods do return b.action
	return .None
}

// the current value of a setting as it would be written in the file
config_value :: proc(c: ^Config, key: string) -> (string, bool) {
	hex :: proc(v: u32) -> string {return fmt.tprintf("#%06x", v)}
	yes :: proc(v: bool) -> string {return "true" if v else "false"}
	num :: proc(v: int) -> string {return fmt.tprintf("%d", v)}
	real :: proc(v: f32) -> string {return fmt.tprintf("%g", v)}
	switch key {
	case "font":
		return c.font, true
	case "font_size":
		return real(c.font_size), true
	case "font_weight":
		return c.font_weight, true
	case "line_height":
		return real(c.line_height), true
	case "letter_spacing":
		return num(c.letter_spacing), true
	case "theme":
		return c.theme, true
	case "foreground":
		return hex(c.fg), true
	case "background":
		return hex(c.bg), true
	case "cursor_color":
		return hex(c.cursor_color), true
	case "selection_color":
		return hex(c.selection), true
	case "cursor_shape":
		names := [term.Cursor_Shape]string {
			.Block     = "block",
			.Underline = "underline",
			.Bar       = "bar",
		}
		return names[c.cursor_shape], true
	case "cursor_blink":
		return yes(c.cursor_blink), true
	case "opacity":
		return real(c.opacity), true
	case "bold_is_bright":
		return yes(c.bold_bright), true
	case "padding":
		return num(c.padding), true
	case "tab_bar":
		names := [Tab_Bar]string {
			.Auto   = "auto",
			.Always = "always",
			.Never  = "never",
		}
		return names[c.tab_bar], true
	case "copy_on_select":
		return yes(c.copy_on_select), true
	case "right_click":
		names := [Right_Click]string {
			.Copy_Paste = "copy_paste",
			.Paste      = "paste",
			.None       = "none",
		}
		return names[c.right_click], true
	case "scroll_lines":
		return num(c.scroll_lines), true
	case "word_chars":
		return c.word_chars, true
	case "run_tabs":
		return num(c.run_tabs), true
	case "max_agents":
		return num(c.max_agents), true
	case "animations":
		return yes(c.animations), true
	case "image_memory":
		return num(c.image_memory >> 20), true
	case "shell":
		return c.shell, true
	case "working_directory":
		return c.cwd, true
	case "scrollback":
		return num(c.scrollback), true
	case "shell_integration":
		return yes(c.integration), true
	case "columns":
		return num(c.width), true
	case "rows":
		return num(c.height), true
	case "restore_session":
		return yes(c.restore), true
	case "notify":
		return yes(c.notify), true
	case "platform":
		return c.platform, true
	case "persistent_buffers":
		return yes(c.persistent), true
	case "stats":
		return yes(c.stats), true
	}
	if strings.has_prefix(key, "color") {
		i, ok := strconv.parse_int(key[5:])
		if ok && i >= 0 && i < 16 {
			if c.palette_set[i] do return hex(c.palette[i]), true
			def: [256]u32
			term.default_palette(&def)
			return hex(def[i]), true
		}
	}
	if strings.has_prefix(key, "env.") {
		prefix := strings.concatenate({key[4:], "="}, context.temp_allocator)
		for e in c.env do if strings.has_prefix(e, prefix) do return e[len(prefix):], true
	}
	return "", false
}

// writes key = value into the file: over its last active line, else at the end
config_save :: proc(path, key, value: string) -> string {
	// a dotfile symlink stays a symlink: the rename happens next to its target
	real := path
	if abs, err := os.get_absolute_path(path, context.temp_allocator); err == nil do real = abs
	resolved := false
	for _ in 0 ..< 16 {
		target, err := os.read_link(real, context.temp_allocator)
		if err != nil {
			resolved = true
			break
		}
		if !strings.has_prefix(target, "/") {
			dir := real[:max(strings.last_index_byte(real, '/'), 0)]
			target = fmt.tprintf("%s/%s", dir, target)
		}
		if abs, aerr := os.get_absolute_path(target, context.temp_allocator); aerr == nil {
			real = abs
		} else {
			real = target
		}
	}
	if !resolved do return fmt.tprintf("too many symlinks resolving %s", path)
	data, _ := os.read_entire_file(real, context.temp_allocator)
	lines := strings.split(string(data), "\n", context.temp_allocator)
	entry := fmt.tprintf("%s = %s", key, value)
	found := -1
	for l, i in lines {
		t := strings.trim_space(l)
		eq := strings.index_byte(t, '=')
		if t == "" || t[0] == '#' || eq < 0 do continue
		if strings.trim_space(t[:eq]) == key do found = i
	}
	out := strings.builder_make(context.temp_allocator)
	text := string(data)
	if found >= 0 {
		for l, i in lines {
			if i > 0 do strings.write_byte(&out, '\n')
			strings.write_string(&out, entry if i == found else l)
		}
	} else {
		strings.write_string(&out, text)
		if len(text) > 0 && !strings.has_suffix(text, "\n") do strings.write_byte(&out, '\n')
		strings.write_string(&out, entry)
		strings.write_byte(&out, '\n')
	}
	os.make_directory_all(real[:max(strings.last_index_byte(real, '/'), 0)])
	tmp := strings.concatenate({real, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, transmute([]u8)strings.to_string(out)) != nil do return fmt.tprintf("cannot write %s", tmp)
	if os.rename(tmp, real) != nil do return fmt.tprintf("cannot replace %s", real)
	return ""
}

// a commented file listing every setting with its default
config_template :: proc() -> string {
	c: Config
	config_defaults(&c)
	defer config_destroy(&c)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "# votty configuration: key = value, later lines win.\n# saved changes apply at once; settings marked [restart] need a new window.\n# include = other.conf pulls in another file, env.NAME = value sets a variable\n# for every pane, color0..color15 set the palette.\n\n")
	for st in SETTINGS {
		value, _ := config_value(&c, st.name)
		fmt.sbprintf(&sb, "# %s (%s)%s\n# %s = %s\n\n", st.doc, st.hint, "" if st.live else " [restart]", st.name, value)
	}
	strings.write_string(&sb, "# keyboard shortcuts: bind KEYS = action, or none to free the keys\n")
	for b in DEFAULT_BINDINGS {
		name, _ := fmt.enum_value_to_string(b.action)
		fmt.sbprintf(&sb, "# bind %s = %s\n", b.keys, strings.to_lower(name, context.temp_allocator))
	}
	return strings.to_string(sb)
}

// votty ctl config commands that need no running votty
config_local :: proc(args: []string) -> (code: int, handled: bool) {
	if len(args) == 0 do return 0, false
	switch args[0] {
	case "path":
		fmt.println(config_path())
		return 0, true
	case "themes":
		for n in theme_names() do fmt.println(n)
		return 0, true
	case "check":
		path := args[1] if len(args) > 1 else config_path()
		c: Config
		config_defaults(&c)
		defer config_destroy(&c)
		errors := make([dynamic]string, context.temp_allocator)
		config_load(&c, path, &errors)
		for e in errors do fmt.eprintln(e)
		if len(errors) > 0 do return 1, true
		if len(c.sources) == 0 {
			fmt.println("no config file at", path, "- using the defaults")
		} else {
			fmt.printfln("ok: %d file%s", len(c.sources), "" if len(c.sources) == 1 else "s")
		}
		return 0, true
	case "init":
		force := len(args) > 1 && args[1] == "--force"
		path := config_path()
		if os.exists(path) && !force {
			fmt.eprintln("votty ctl:", path, "already exists; --force replaces it")
			return 1, true
		}
		os.make_directory_all(path[:strings.last_index_byte(path, '/')])
		if os.write_entire_file(path, transmute([]u8)config_template()) != nil {
			fmt.eprintln("votty ctl: cannot write", path)
			return 1, true
		}
		fmt.println("wrote", path)
		return 0, true
	}
	return 0, false
}
