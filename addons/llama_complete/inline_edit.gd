@tool
extends Node
## Inline edit (default Ctrl+I, like Copilot's inline chat): type an instruction
## in a small prompt box at the caret.
##
## - No selection: the generated code is shown as ghost text at the caret and
##   accepted like any suggestion (Tab / Shift+Tab / Ctrl+Right, Esc).
## - With a selection: the selected lines are rewritten. The result is shown as
##   a diff (old lines tinted red, new lines green); Tab or Ctrl+Enter replaces
##   the lines, Esc discards.
##
## Two ways to generate:
## - FIM: the instruction is written as a code comment at the caret and the FIM
##   model fills in the code. Works with the same base model as completions.
## - Chat: /v1/chat/completions with an instruct model.

enum Mode { FIM, CHAT }

const HISTORY_MAX := 30
const RED := Color(0.95, 0.3, 0.3, 0.16)
const GREEN := Color(0.3, 0.9, 0.45, 0.16)

var plugin # The EditorPlugin (untyped: its own methods are called).

var _box: PanelContainer
var _title: Label
var _input: LineEdit
var _status: Label
var _editor: CodeEdit
var _http: HTTPRequest
var _t0 := 0
var _history: PackedStringArray = []
var _history_pos := -1
var _restore_deselect := true

## The request being made: {mode, replace, from, to, line, col, indent, line_prefix, instruction}
var _job := {}
## Active rewrite preview: {editor, from, to, new_lines}
var preview := {}


func _process(_delta: float) -> void:
	if is_instance_valid(_http) and is_instance_valid(_status):
		_status.text = "Generating… %.1fs" % ((Time.get_ticks_msec() - _t0) / 1000.0)


func is_open() -> bool:
	return is_instance_valid(_box) and _box.visible


# --- Prompt box ---------------------------------------------------------------

## Opens the prompt box at the caret of [param ce].
func open(ce: CodeEdit) -> void:
	discard_preview()
	_cancel()
	_editor = ce
	var replace := ce.has_selection(0) and ce.get_caret_count() == 1
	var job := {
		"replace": replace,
		"line": ce.get_caret_line(0),
		"col": ce.get_caret_column(0),
	}
	if replace:
		var from := ce.get_selection_from_line(0)
		var to := ce.get_selection_to_line(0)
		# A selection ending at column 0 doesn't really include that line.
		if to > from and ce.get_selection_to_column(0) == 0:
			to -= 1
		job.from = from
		job.to = to
	_job = job

	_ensure_box(ce)
	_title.text = "Rewrite %d line%s:" % [job.to - job.from + 1, "" if job.to == job.from else "s"] if replace else "Generate:"
	_input.text = ""
	_input.editable = true
	_input.placeholder_text = "Describe the change (Enter to send, Esc to cancel, ↑ for history)" if replace \
		else "Describe the code to write here (Enter to send, Esc to cancel, ↑ for history)"
	_status.text = ""
	_history_pos = -1
	_place_box(ce, job.to if replace else job.line)
	_box.show()
	# Keep the selection visible while the prompt box has focus.
	_restore_deselect = ce.deselect_on_focus_loss_enabled
	ce.deselect_on_focus_loss_enabled = false
	_input.grab_focus()


func close_box(refocus := true) -> void:
	_cancel()
	if is_instance_valid(_box):
		_box.hide()
	if is_instance_valid(_editor):
		_editor.deselect_on_focus_loss_enabled = _restore_deselect
		if refocus:
			_editor.grab_focus()


func _ensure_box(ce: CodeEdit) -> void:
	if is_instance_valid(_box) and _box.get_parent() == ce:
		return
	if is_instance_valid(_box):
		_box.queue_free()
	var theme := EditorInterface.get_editor_theme()
	var scale := EditorInterface.get_editor_scale()
	_box = PanelContainer.new()
	_box.add_theme_stylebox_override(&"panel", theme.get_stylebox(&"panel", &"PopupMenu"))
	_box.z_index = 2
	var row := HBoxContainer.new()
	_box.add_child(row)
	_title = Label.new()
	_title.add_theme_color_override(&"font_color", theme.get_color(&"accent_color", &"Editor"))
	row.add_child(_title)
	_input = LineEdit.new()
	_input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_input.custom_minimum_size.x = 320 * scale
	_input.text_submitted.connect(_on_submit)
	_input.gui_input.connect(_on_input_key)
	_input.focus_exited.connect(func() -> void:
		# Clicking back into the code cancels an idle prompt (not a running request).
		if is_open() and not is_instance_valid(_http):
			close_box(false))
	row.add_child(_input)
	_status = Label.new()
	_status.add_theme_color_override(&"font_color", theme.get_color(&"font_disabled_color", &"Editor"))
	row.add_child(_status)
	ce.add_child(_box, false, Node.INTERNAL_MODE_BACK)
	_box.hide()


func _place_box(ce: CodeEdit, line: int) -> void:
	var scale := EditorInterface.get_editor_scale()
	var lh := ce.get_line_height()
	var r := ce.get_rect_at_line_column(line, 0)
	var y := float(r.position.y + lh) if r.position.y >= 0 else ce.size.y * 0.3
	var x := float(ce.get_total_gutter_width())
	var w := minf(ce.size.x - x - 24 * scale, 760 * scale)
	_box.size = Vector2(w, 0)
	_box.reset_size()
	var h := _box.get_combined_minimum_size().y
	if y + h > ce.size.y:
		y = maxf(0.0, y - lh - h) # No room below the line: open above it.
	_box.position = Vector2(x, y)
	_box.size.x = w


func _on_input_key(event: InputEvent) -> void:
	var k := event as InputEventKey
	if k == null or not k.pressed:
		return
	match k.keycode:
		KEY_ESCAPE:
			close_box()
			plugin._set_status(plugin.Status.IDLE, "Inline edit cancelled")
		KEY_UP, KEY_DOWN:
			if _history.is_empty() or not _input.editable:
				return
			if k.keycode == KEY_UP:
				_history_pos = mini(_history_pos + 1, _history.size() - 1)
			else:
				_history_pos = maxi(_history_pos - 1, -1)
			_input.text = "" if _history_pos < 0 else _history[_history.size() - 1 - _history_pos]
			_input.caret_column = _input.text.length()
		_:
			return
	_input.accept_event()


func _on_submit(text: String) -> void:
	var instruction := text.strip_edges()
	if instruction == "" or is_instance_valid(_http):
		return
	if _history.is_empty() or _history[_history.size() - 1] != instruction:
		_history.append(instruction)
		if _history.size() > HISTORY_MAX:
			_history.remove_at(0)
	_job.instruction = instruction
	_input.editable = false
	_send()


# --- Requests -----------------------------------------------------------------

func _send() -> void:
	var ce := _editor
	var mode := int(plugin.get_setting("inline/mode"))
	var replace: bool = _job.replace
	var first_line: int = _job.from if replace else _job.line
	var cur_line := ce.get_line(first_line)
	var indent := _leading_ws(cur_line)
	var line_prefix := "" if replace else cur_line.substr(0, _job.col)
	# Text to put before the generated code on the caret line. Only needed when
	# the caret sits in (or before) the indentation of a blank line.
	var lead := ""
	if not replace and line_prefix.strip_edges() == "":
		if line_prefix == "" and cur_line.strip_edges() == "":
			# Column 0 of a blank line: Godot often leaves no indentation there.
			indent = _guess_indent(ce, _job.line)
		else:
			indent = line_prefix if line_prefix != "" else indent
		lead = indent.substr(line_prefix.length()) if indent.begins_with(line_prefix) else ""
	_job.mode = mode
	_job.indent = indent
	_job.line_prefix = line_prefix
	_job.lead = lead
	_job.line_rest_blank = replace or cur_line.substr(_job.col).strip_edges() == ""

	var n_before := int(plugin.get_setting("context/prefix_lines"))
	var n_after := int(plugin.get_setting("context/suffix_lines"))
	var before_end: int = _job.from if replace else _job.line # exclusive
	var after_start: int = _job.to + 1 if replace else _job.line + 1
	var before := _join_lines(ce, maxi(0, before_end - n_before), before_end)
	var after := _join_lines(ce, after_start, mini(ce.get_line_count(), after_start + n_after))
	var selected := _join_lines(ce, _job.from, _job.to + 1) if replace else ""
	var instruction: String = _job.instruction

	var url: String
	var body: Dictionary
	var base: String = plugin.server_base()
	var model := str(plugin.get_setting("server/model")).strip_edges()

	if mode == Mode.FIM:
		# The instruction becomes a comment right above the code to generate.
		var prefix := before
		if replace:
			prefix += indent + "# Original code:\n"
			for l in selected.split("\n"):
				prefix += indent + "# " + l.strip_edges(false, true).trim_prefix(indent) + "\n"
			prefix += indent + "# Rewritten code (" + instruction.replace("\n", " ") + "):\n"
		else:
			prefix += indent + "# " + instruction.replace("\n", " ") + "\n"
		var middle: String = indent if replace else _job.line_prefix + lead
		# Indentation-only middles are left out (see plugin.gd strip_caret_indent).
		_job.ws_middle = middle if middle.strip_edges() == "" else ""
		if _job.ws_middle != "":
			middle = ""
		var suffix: String = ("" if replace else cur_line.substr(_job.col)) + "\n" + after
		if int(plugin.get_setting("server/backend")) == 0:
			url = base + "/infill"
			body = {
				"input_prefix": prefix,
				"input_suffix": suffix,
				"input_extra": plugin._gather_extra_context(),
				"prompt": middle,
				"n_predict": int(plugin.get_setting("inline/max_tokens")),
				"n_indent": indent.length(),
				"top_k": 40,
				"top_p": 0.99,
				"samplers": ["top_k", "top_p", "infill"],
				"cache_prompt": true,
				"stream": false,
			}
		else:
			url = base + "/v1/completions"
			body = {
				"prompt": plugin._fill_template(str(plugin.get_setting("server/fim_template")), {"prefix": prefix + middle, "suffix": suffix}),
				"max_tokens": int(plugin.get_setting("inline/max_tokens")),
				"temperature": float(plugin.get_setting("inline/temperature")),
				"stream": false,
			}
	else:
		var chat_model := str(plugin.get_setting("inline/chat_model")).strip_edges()
		if chat_model != "":
			model = chat_model
		var path: String = ""
		var script: Script = EditorInterface.get_script_editor().get_current_script()
		if script:
			path = script.resource_path
		var user := "File: %s\n```gdscript\n" % (path if path != "" else "(unsaved)")
		if replace:
			user += before + "<SELECTION>\n" + selected + "\n</SELECTION>\n" + after
			user += "```\n\nInstruction: %s\n\nRewrite the code between <SELECTION> and </SELECTION> following the instruction. Reply with only the new code for that part, with its indentation, in one ```gdscript block. Do not repeat code outside the selection." % instruction
		else:
			user += before + _job.line_prefix + "<CURSOR>" + cur_line.substr(_job.col) + "\n" + after
			user += "```\n\nInstruction: %s\n\nWrite the code to insert at <CURSOR> following the instruction. Reply with only that code, in one ```gdscript block. Do not repeat code before or after <CURSOR>." % instruction
		url = base + "/v1/chat/completions"
		body = {
			"messages": [
				{"role": "system", "content": "You are a coding assistant inside the Godot 4 script editor. Write GDScript 2.0 for Godot 4.x (typed GDScript, @export, @onready, signal.connect(callable)). Follow the user's instruction exactly and answer with code only."},
				{"role": "user", "content": user},
			],
			"max_tokens": int(plugin.get_setting("inline/max_tokens")),
			"temperature": float(plugin.get_setting("inline/temperature")),
			"stream": false,
		}
		if plugin.get_setting("inline/disable_thinking"):
			# Reasoning models (Qwen3.x...) otherwise think for many seconds first.
			body["chat_template_kwargs"] = {"enable_thinking": false}
		_job.before_anchor = _last_nonblank(before + _job.line_prefix)
		_job.after_anchor = _first_nonblank(cur_line.substr(_job.col) + "\n" + after) if not replace else _first_nonblank(after)
	if model != "":
		body["model"] = model

	_http = HTTPRequest.new()
	_http.timeout = float(plugin.get_setting("inline/timeout_s"))
	add_child(_http)
	_http.request_completed.connect(_on_response.bind(_http))
	_t0 = Time.get_ticks_msec()
	plugin._set_status(plugin.Status.BUSY, "Inline edit: generating…")
	if plugin.get_setting("debug/log_requests"):
		print_rich("[b][llama_complete][/b] inline edit (%s, %s): POST %s" % ["FIM" if mode == Mode.FIM else "chat", "rewrite" if replace else "insert", url])
	var err := _http.request(url, plugin.request_headers(), HTTPClient.METHOD_POST, JSON.stringify(body))
	if err != OK:
		_fail("could not start request: " + error_string(err))


func _cancel() -> void:
	if is_instance_valid(_http):
		_http.cancel_request()
		_http.queue_free()
	_http = null


func _on_response(result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray, http: HTTPRequest) -> void:
	if http != _http:
		return
	_http = null
	http.queue_free()
	var ms := Time.get_ticks_msec() - _t0
	if result != HTTPRequest.RESULT_SUCCESS:
		_fail("request failed (%s)" % plugin._result_name(result))
		return
	var text := raw.get_string_from_utf8()
	var json: Variant = plugin._parse_json(text)
	if code < 200 or code >= 300:
		_fail(plugin._error_message(code, text, json))
		return
	if not json is Dictionary:
		_fail("unexpected response: " + text.left(200))
		return
	var out := ""
	if _job.mode == Mode.CHAT:
		var choices: Variant = json.get("choices", [])
		if choices is Array and not choices.is_empty():
			out = str(choices[0].get("message", {}).get("content", ""))
		out = _strip_thinking(out)
		out = _extract_code(out)
		out = _trim_echoed_context(out, _job.get("before_anchor", ""), _job.get("after_anchor", ""))
	elif json.has("content"):
		out = str(json.content)
	else:
		var choices: Variant = json.get("choices", [])
		if choices is Array and not choices.is_empty():
			out = str(choices[0].get("text", ""))
	out = out.replace("\r\n", "\n").rstrip(" \t\n")
	if plugin.get_setting("debug/log_requests"):
		print_rich("[b][llama_complete][/b] inline edit %d ms: %s" % [ms, JSON.stringify(out)])
	if out.strip_edges() == "":
		_fail("the model returned no code; try rephrasing")
		return
	close_box()
	var ce := _editor
	if not is_instance_valid(ce):
		return
	if _job.replace:
		var new_text: String = _job.indent + plugin.strip_caret_indent(out, _job.get("ws_middle", ""), true) if _job.mode == Mode.FIM else _reindent(out, _job.indent, ce, true)
		preview = {"editor": ce, "from": _job.from, "to": _job.to, "new_lines": new_text.split("\n")}
		ce.deselect()
		ce.set_caret_line(_job.from)
		ce.set_caret_column(0)
		ce.adjust_viewport_to_caret()
		plugin._set_status(plugin.Status.OK, "Rewrite ready (%.1fs): Tab or Ctrl+Enter to apply, Esc to discard" % (ms / 1000.0))
		plugin._redraw()
	else:
		ce.set_caret_line(_job.line)
		ce.set_caret_column(_job.col)
		var insert := out
		if _job.mode == Mode.FIM and _job.get("ws_middle", "") != "":
			# Generated from column 0: drop the indentation the line already has.
			# ws_middle = what the line has (line_prefix) + the indent we add (lead).
			insert = plugin.strip_caret_indent(out, _job.ws_middle, _job.get("line_rest_blank", true))
			plugin.show_inline_suggestion(_job.lead + insert, ms)
			return
		if _job.mode == Mode.CHAT:
			insert = _reindent(out, _job.indent, ce, false)
		plugin.show_inline_suggestion(_job.lead + insert, ms)


func _fail(msg: String) -> void:
	_cancel()
	if is_instance_valid(_input):
		_input.editable = true
		_input.grab_focus()
	if is_instance_valid(_status):
		_status.text = msg
		_status.tooltip_text = msg
	plugin._set_status(plugin.Status.ERROR, "Inline edit: " + msg)


# --- Rewrite preview ----------------------------------------------------------

func has_preview_for(ce: CodeEdit) -> bool:
	return not preview.is_empty() and preview.editor == ce


func apply_preview() -> void:
	if preview.is_empty():
		return
	var ce: CodeEdit = preview.editor
	var p := preview
	preview = {}
	if not is_instance_valid(ce):
		return
	var to: int = p.to
	var last := ce.get_line(to)
	ce.begin_complex_operation()
	ce.deselect()
	ce.select(p.from, 0, to, last.length())
	ce.delete_selection()
	ce.insert_text_at_caret("\n".join(p.new_lines))
	ce.end_complex_operation()
	plugin._set_status(plugin.Status.OK, "Rewrite applied (Ctrl+Z to undo)")
	plugin._redraw()


func discard_preview() -> void:
	if preview.is_empty():
		return
	preview = {}
	plugin._redraw()


## Called when the code changes: a stale preview would apply to the wrong lines.
func on_text_changed() -> void:
	if not preview.is_empty():
		discard_preview()
		plugin._set_status(plugin.Status.IDLE, "Rewrite discarded (code changed)")


## Returns true if the key was handled.
func handle_editor_key(k: InputEventKey) -> bool:
	if preview.is_empty() or not has_preview_for(plugin._editor):
		return false
	match k.keycode:
		KEY_TAB, KEY_ENTER, KEY_KP_ENTER:
			if k.keycode != KEY_TAB and not (k.ctrl_pressed or k.meta_pressed):
				return false
			if k.keycode == KEY_TAB and (k.shift_pressed or k.ctrl_pressed or k.alt_pressed):
				return false
			apply_preview()
			return true
		KEY_ESCAPE:
			discard_preview()
			plugin._set_status(plugin.Status.IDLE, "Rewrite discarded")
			return true
	return false


## Draws the rewrite diff on [param ov] (the ghost overlay of the editor).
func draw_preview(ov, ce: CodeEdit, colors: Dictionary) -> void:
	var r := ce.get_rect_at_line_column(preview.from, 0)
	if r.position.y < 0 and r.position.x < 0:
		return
	var font := ce.get_theme_font(&"font")
	var fs := ce.get_theme_font_size(&"font_size")
	var lh := float(ce.get_line_height())
	var base_off := (lh - font.get_height(fs)) * 0.5 + font.get_ascent(fs)
	var left := float(ce.get_total_gutter_width())
	var right: float = ov.size.x
	var vbar := ce.get_v_scroll_bar()
	if vbar and vbar.visible:
		right -= vbar.size.x
	var line_start_x := left + ceilf(ce.get_theme_stylebox(&"normal").get_margin(SIDE_LEFT)) - ce.scroll_horizontal
	var tab_w := maxf(1.0, font.get_char_size(32, fs).x * ce.indent_size)
	var top := float(r.position.y)
	var n_old: int = preview.to - preview.from + 1
	for i in n_old:
		ov.draw_rect(Rect2(left, top + i * lh, right - left, lh), RED)
	var new_lines: PackedStringArray = preview.new_lines
	for j in new_lines.size():
		var y := top + (n_old + j) * lh
		if y > ov.size.y:
			break
		ov.draw_rect(Rect2(left, y, right - left, lh), colors.background)
		ov.draw_rect(Rect2(left, y, right - left, lh), GREEN)
		ov._draw_tabbed(font, fs, new_lines[j], line_start_x, line_start_x, y + base_off, tab_w, colors.text)
	var hint := "  Tab: apply · Esc: discard  "
	var hs := font.get_string_size(hint, HORIZONTAL_ALIGNMENT_LEFT, -1, fs)
	var hx: float = right - hs.x - 8
	ov.draw_rect(Rect2(hx, top, hs.x, lh), colors.background)
	ov.draw_string(font, Vector2(hx, top + base_off), hint, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, colors.ghost)


# --- Text helpers -------------------------------------------------------------

static func _join_lines(ce: CodeEdit, from: int, to: int) -> String:
	var out := ""
	for i in range(from, to):
		out += ce.get_line(i) + "\n"
	return out


## Indentation for a new line at [param line]: the previous non-blank line's,
## one level deeper if that line opens a block (ends with ":").
static func _guess_indent(ce: CodeEdit, line: int) -> String:
	for i in range(line - 1, -1, -1):
		var l := ce.get_line(i)
		if l.strip_edges() == "":
			continue
		var ws := _leading_ws(l)
		if l.strip_edges(false, true).ends_with(":"):
			ws += " ".repeat(ce.indent_size) if ce.indent_use_spaces else "\t"
		return ws
	return ""


static func _leading_ws(s: String) -> String:
	var i := 0
	while i < s.length() and (s[i] == "\t" or s[i] == " "):
		i += 1
	return s.substr(0, i)


static func _first_nonblank(s: String) -> String:
	for l in s.split("\n"):
		if l.strip_edges() != "":
			return l.strip_edges()
	return ""


static func _last_nonblank(s: String) -> String:
	var lines := s.split("\n")
	for i in range(lines.size() - 1, -1, -1):
		if lines[i].strip_edges() != "":
			return lines[i].strip_edges()
	return ""


## Removes <think>…</think> blocks some servers leave in the reply text.
static func _strip_thinking(reply: String) -> String:
	var re := RegEx.create_from_string("(?s)<think>.*?</think>")
	reply = re.sub(reply, "", true)
	var open := reply.find("<think>")
	if open != -1:
		reply = reply.substr(0, open) # Unterminated: the budget ran out mid-thought.
	return reply


## The first fenced code block of a chat reply, or the reply itself.
static func _extract_code(reply: String) -> String:
	var start := reply.find("```")
	if start == -1:
		return reply
	var nl := reply.find("\n", start)
	if nl == -1:
		return reply
	var end := reply.find("```", nl)
	return reply.substr(nl + 1, (end if end != -1 else reply.length()) - nl - 1)


## Chat models often repeat surrounding code. If the reply contains the line
## before the cursor and/or the line after it, keep only what lies between.
static func _trim_echoed_context(code: String, before_anchor: String, after_anchor: String) -> String:
	var lines := code.split("\n")
	var start := 0
	var end := lines.size()
	if before_anchor != "":
		for i in lines.size():
			if lines[i].strip_edges() == before_anchor:
				start = i + 1
	if after_anchor != "":
		for i in range(start, lines.size()):
			if lines[i].strip_edges() == after_anchor:
				end = i
				break
	if start >= end:
		return code
	return "\n".join(lines.slice(start, end))


## Re-indents [param code] to [param base] using the editor's indent style.
## The first line gets no indent unless [param indent_first] (the caret is
## already past the indentation when inserting).
static func _reindent(code: String, base: String, ce: CodeEdit, indent_first: bool) -> String:
	var size := maxi(1, ce.indent_size)
	var lines := code.split("\n")
	var cols := []
	var min_cols := 1 << 30
	for l in lines:
		var c := 0
		var i := 0
		while i < l.length() and (l[i] == " " or l[i] == "\t"):
			c += size if l[i] == "\t" else 1
			i += 1
		cols.append([c, l.substr(i)])
		if l.strip_edges() != "":
			min_cols = mini(min_cols, c)
	if min_cols == 1 << 30:
		min_cols = 0
	var out := PackedStringArray()
	for idx in lines.size():
		var c: int = cols[idx][0]
		var rest: String = cols[idx][1]
		if rest == "":
			out.append("")
			continue
		var extra := maxi(0, c - min_cols)
		var levels := extra / size
		var spaces := extra % size
		var ind := (" ".repeat(size * levels) if ce.indent_use_spaces else "\t".repeat(levels)) + " ".repeat(spaces)
		var prefix := base if (idx > 0 or indent_first) else ""
		out.append(prefix + ind + rest)
	return "\n".join(out)
