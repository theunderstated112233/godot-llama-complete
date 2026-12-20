@tool
extends VBoxContainer
## Bottom-panel UI for the plugin: a status bar, a connection test and every
## setting. Values are stored in EditorSettings, so this panel and
## Editor Settings → Llama Complete always show the same thing.

const LABELS := {
	"general/debounce_ms": "Debounce",
	"general/trigger_shortcut": "Trigger shortcut",
	"general/max_line_suffix": "Max chars after caret",
	"general/tab_accepts_over_popup": "Tab beats autocomplete",
	"server/backend": "Backend",
	"server/endpoint": "Endpoint",
	"server/api_key": "API key",
	"server/model": "Model",
	"server/load_model_on_demand": "Load model on demand",
	"server/timeout_s": "Timeout",
	"server/fim_template": "FIM template",
	"context/prefix_lines": "Lines before caret",
	"context/suffix_lines": "Lines after caret",
	"context/include_open_scripts": "Include open scripts",
	"context/open_scripts_max_chars": "Open scripts budget (chars)",
	"generation/n_predict": "Max tokens",
	"generation/temperature": "Temperature",
	"generation/t_max_prompt_ms": "Prompt time limit",
	"generation/t_max_predict_ms": "Generation time limit",
	"debug/log_requests": "Log requests to Output",
	"inline/shortcut": "Shortcut",
	"inline/mode": "Generate with",
	"inline/chat_model": "Chat model",
	"inline/max_tokens": "Max tokens",
	"inline/temperature": "Temperature",
	"inline/timeout_s": "Timeout",
	"inline/disable_thinking": "Disable thinking",
}

const TOOLTIPS := {
	"general/debounce_ms": "How long typing must pause before a suggestion is requested.",
	"general/trigger_shortcut": "Requests a suggestion immediately. Examples: Alt+Backslash, Ctrl+Shift+Space.",
	"general/max_line_suffix": "Don't auto-trigger when more than this many non-blank characters follow the caret on its line. The shortcut still works.",
	"general/tab_accepts_over_popup": "When Godot's autocomplete popup and a suggestion are both showing, Tab accepts the suggestion (Enter still picks the popup item).\nTurn off to give Tab to the popup.",
	"server/backend": "llama.cpp /infill uses the model's own FIM tokens and sends open scripts as context.\nOpenAI-compatible /v1/completions builds the prompt from the FIM template below.",
	"server/endpoint": "Base URL of the server, e.g. http://127.0.0.1:8012",
	"server/api_key": "Sent as 'Authorization: Bearer <key>' (llama-server --api-key). Leave empty if not needed.",
	"server/model": "Which model to use. Required when llama-server runs in router mode (started without -m); pick one from ▾.\nOptional for a single-model server.",
	"server/load_model_on_demand": "Router mode: when the chosen model isn't loaded, load it (POST /models/load), show progress, and retry the suggestion once it's ready.\nWhen off, suggestions fail until you load the model yourself.",
	"server/fim_template": "Used only by the /v1/completions backend. {prefix} and {suffix} are replaced with the code around the caret.",
	"context/include_open_scripts": "Send the other scripts open in the script editor as extra context (llama.cpp /infill only).",
	"context/open_scripts_max_chars": "Total characters of other open scripts to send.",
	"generation/n_predict": "Maximum number of tokens per suggestion. The model usually stops earlier on its own (end of the block), and the generation time limit below also caps it.",
	"generation/temperature": "Used only by the /v1/completions backend.",
	"generation/t_max_prompt_ms": "llama.cpp: stop processing the prompt after this long (0 = no limit).",
	"generation/t_max_predict_ms": "llama.cpp: stop generating after this long, once a full line exists (0 = no limit).",
	"inline/shortcut": "Opens the inline edit prompt at the caret. Replaces Godot's Ctrl+I (Auto Indent) while the plugin is enabled; change it here to keep Auto Indent.",
	"inline/mode": "FIM model: your instruction is written as a code comment and the completion model writes the code. Works with the same base model as suggestions.\nChat model: uses /v1/chat/completions; needs an instruct model (e.g. Qwen2.5-Coder-Instruct).",
	"inline/chat_model": "Model for Chat mode (e.g. an instruct model on a router). Empty = the Model above.",
	"inline/max_tokens": "Maximum tokens generated for an inline edit.",
	"inline/temperature": "Used by Chat mode and the /v1/completions backend.",
	"inline/disable_thinking": "Chat mode: ask reasoning models (Qwen3.x and similar) to answer without thinking first, via chat_template_kwargs.enable_thinking=false. Much faster (about 1 s instead of 11 s on Qwen3.8-27B).",
	"inline/timeout_s": "Inline edits can be long, and in router mode the model may need loading first.",
	"debug/log_requests": "Print every request, its timing and the result to the Output panel.",
}

const SECTIONS := ["server", "general", "inline", "generation", "context", "debug"]
const SECTION_TITLES := {
	"server": "Server",
	"general": "Behaviour",
	"inline": "Inline edit (Ctrl+I)",
	"generation": "Generation",
	"context": "Context",
	"debug": "Debug",
}
## Shown in the toolbar instead of the grid.
const TOOLBAR_KEYS := ["general/enabled", "general/auto_trigger", "general/tab_accepts_over_popup"]

var plugin: EditorPlugin

var _controls := {} # key -> Control
var _refreshing := false
var _enabled_btn: CheckButton
var _auto_btn: CheckButton
var _status_dot: Label
var _status_label: Label
var _test_btn: Button
var _test_label: Label
var _model_menu: MenuButton
var _http: HTTPRequest
var _test_steps: Array = []
var _test_info := {}
var _section_titles := {}


func _ready() -> void:
	if plugin == null:
		return
	var scale := EditorInterface.get_editor_scale()
	custom_minimum_size = Vector2(0, 180 * scale)
	name = "LlamaComplete"
	_build_toolbar()
	add_child(HSeparator.new())
	_build_settings(scale)
	_refresh()
	_on_status(plugin.status_state, plugin.status_text)
	plugin.status_changed.connect(_on_status)
	plugin.router_changed.connect(_on_router_changed)
	EditorInterface.get_editor_settings().settings_changed.connect(_refresh)
	_on_router_changed()


func _exit_tree() -> void:
	var es := EditorInterface.get_editor_settings()
	if es.settings_changed.is_connected(_refresh):
		es.settings_changed.disconnect(_refresh)
	if is_instance_valid(plugin) and plugin.status_changed.is_connected(_on_status):
		plugin.status_changed.disconnect(_on_status)
	if is_instance_valid(plugin) and plugin.router_changed.is_connected(_on_router_changed):
		plugin.router_changed.disconnect(_on_router_changed)


# --- Building -----------------------------------------------------------------

func _build_toolbar() -> void:
	var bar := HBoxContainer.new()
	add_child(bar)

	_enabled_btn = CheckButton.new()
	_enabled_btn.text = "Enabled"
	_enabled_btn.toggled.connect(func(on: bool) -> void: _commit("general/enabled", on))
	bar.add_child(_enabled_btn)
	_controls["general/enabled"] = _enabled_btn

	_auto_btn = CheckButton.new()
	_auto_btn.text = "Auto-trigger"
	_auto_btn.tooltip_text = "Request suggestions automatically while typing. When off, only the shortcut requests them."
	_auto_btn.toggled.connect(func(on: bool) -> void: _commit("general/auto_trigger", on))
	bar.add_child(_auto_btn)
	_controls["general/auto_trigger"] = _auto_btn

	var tab_btn := CheckButton.new()
	tab_btn.text = "Tab beats autocomplete"
	tab_btn.tooltip_text = TOOLTIPS["general/tab_accepts_over_popup"]
	tab_btn.toggled.connect(func(on: bool) -> void: _commit("general/tab_accepts_over_popup", on))
	bar.add_child(tab_btn)
	_controls["general/tab_accepts_over_popup"] = tab_btn

	bar.add_child(VSeparator.new())
	_status_dot = Label.new()
	_status_dot.text = "●"
	bar.add_child(_status_dot)
	_status_label = Label.new()
	_status_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_status_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_status_label.mouse_filter = Control.MOUSE_FILTER_PASS
	bar.add_child(_status_label)

	_test_label = Label.new()
	_test_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_test_label.custom_minimum_size.x = 120 * EditorInterface.get_editor_scale()
	_test_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_test_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_test_label.mouse_filter = Control.MOUSE_FILTER_PASS
	bar.add_child(_test_label)

	_test_btn = Button.new()
	_test_btn.text = "Test connection"
	_test_btn.tooltip_text = "Check the server is reachable, see which model it runs and whether it supports fill-in-the-middle."
	_test_btn.pressed.connect(_test_connection)
	bar.add_child(_test_btn)

	var reset := Button.new()
	reset.text = "Reset to defaults"
	reset.pressed.connect(_reset_defaults)
	bar.add_child(reset)


func _build_settings(scale: float) -> void:
	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	add_child(scroll)
	var flow := HFlowContainer.new()
	flow.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	flow.add_theme_constant_override(&"h_separation", int(24 * scale))
	flow.add_theme_constant_override(&"v_separation", int(12 * scale))
	scroll.add_child(flow)

	var meta: Array = plugin.get_settings_meta()
	var bold := EditorInterface.get_editor_theme().get_font(&"bold", &"EditorFonts")
	for section in SECTIONS:
		var box := VBoxContainer.new()
		box.custom_minimum_size.x = 360 * scale
		var title := Label.new()
		title.text = SECTION_TITLES[section]
		_section_titles[section] = title
		if bold:
			title.add_theme_font_override(&"font", bold)
		box.add_child(title)
		var grid := GridContainer.new()
		grid.columns = 2
		grid.add_theme_constant_override(&"h_separation", int(8 * scale))
		box.add_child(grid)
		var count := 0
		for s in meta:
			var key: String = s[0]
			if not key.begins_with(section + "/") or key in TOOLBAR_KEYS:
				continue
			var label := Label.new()
			label.text = LABELS.get(key, key.get_slice("/", 1).capitalize())
			label.tooltip_text = TOOLTIPS.get(key, "")
			label.mouse_filter = Control.MOUSE_FILTER_PASS
			grid.add_child(label)
			var control := _make_control(key, s[1], s[2], s[3], s[4], scale)
			control.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			control.tooltip_text = TOOLTIPS.get(key, "")
			grid.add_child(control)
			count += 1
		if count > 0:
			flow.add_child(box)
		else:
			box.free()


func _make_control(key: String, default: Variant, type: int, hint: int, hint_string: String, scale: float) -> Control:
	match type:
		TYPE_BOOL:
			var cb := CheckBox.new()
			cb.text = "On"
			cb.toggled.connect(func(on: bool) -> void: _commit(key, on))
			_controls[key] = cb
			return cb
		TYPE_INT, TYPE_FLOAT:
			if hint == PROPERTY_HINT_ENUM:
				var ob := OptionButton.new()
				for item in hint_string.split(","):
					ob.add_item(item)
				ob.item_selected.connect(func(i: int) -> void:
					_commit(key, i)
					_update_backend_dependent())
				_controls[key] = ob
				return ob
			var sb := SpinBox.new()
			sb.rounded = type == TYPE_INT
			sb.allow_greater = true
			var parts := hint_string.split(",")
			if parts.size() >= 3:
				sb.min_value = parts[0].to_float()
				sb.max_value = parts[1].to_float()
				sb.step = parts[2].to_float()
			for extra in parts.slice(3):
				if extra.begins_with("suffix:"):
					sb.suffix = extra.trim_prefix("suffix:")
			sb.value_changed.connect(func(v: float) -> void: _commit(key, int(v) if type == TYPE_INT else v))
			_controls[key] = sb
			return sb
		_:
			if hint == PROPERTY_HINT_MULTILINE_TEXT:
				var te := TextEdit.new()
				te.custom_minimum_size.y = 52 * scale
				te.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
				te.text_changed.connect(func() -> void: _commit(key, te.text))
				_controls[key] = te
				return te
			var le := LineEdit.new()
			le.secret = hint == PROPERTY_HINT_PASSWORD
			le.placeholder_text = hint_string if hint == PROPERTY_HINT_PLACEHOLDER_TEXT else ""
			le.text_changed.connect(func(t: String) -> void: _commit(key, t))
			_controls[key] = le
			if key == "server/model":
				# Model field gets a dropdown filled by "Test connection".
				var row := HBoxContainer.new()
				le.size_flags_horizontal = Control.SIZE_EXPAND_FILL
				row.add_child(le)
				_model_menu = MenuButton.new()
				_model_menu.text = "▾"
				_model_menu.tooltip_text = "Models reported by the server (press Test connection to refresh)."
				_model_menu.flat = false
				_model_menu.get_popup().add_item("(press Test connection)")
				_model_menu.get_popup().set_item_disabled(0, true)
				_model_menu.get_popup().index_pressed.connect(_on_model_picked)
				_model_menu.about_to_popup.connect(func() -> void:
					if plugin.router_mode:
						plugin.refresh_router_models())
				row.add_child(_model_menu)
				return row
			return le


# --- Syncing ------------------------------------------------------------------

func _commit(key: String, value: Variant) -> void:
	if _refreshing or plugin == null:
		return
	if plugin.get_setting(key) == value:
		return
	plugin.set_setting(key, value)


## Pull values from the plugin into the controls. Controls being edited keep
## their content so typing isn't interrupted.
func _refresh() -> void:
	if plugin == null:
		return
	_refreshing = true
	for key in _controls:
		var c: Control = _controls[key]
		var v: Variant = plugin.get_setting(key)
		if v == null:
			continue
		if c is BaseButton and c.toggle_mode:
			(c as BaseButton).set_pressed_no_signal(bool(v))
		elif c is OptionButton:
			if (c as OptionButton).selected != int(v):
				(c as OptionButton).select(int(v))
		elif c is SpinBox:
			var sb := c as SpinBox
			if not sb.get_line_edit().has_focus() and sb.value != float(v):
				sb.value = float(v) # Emits value_changed, which _refreshing ignores; also updates the text.
		elif c is LineEdit:
			var le := c as LineEdit
			if not le.has_focus() and le.text != str(v):
				le.text = str(v)
		elif c is TextEdit:
			var te := c as TextEdit
			if not te.has_focus() and te.text != str(v):
				te.text = str(v)
	_refreshing = false
	_update_backend_dependent()


func _update_backend_dependent() -> void:
	var infill: bool = int(plugin.get_setting("server/backend")) == 0
	for key in ["server/fim_template", "generation/temperature"]:
		_set_row_enabled(key, not infill)
	for key in ["context/include_open_scripts", "context/open_scripts_max_chars", "generation/t_max_prompt_ms", "generation/t_max_predict_ms"]:
		_set_row_enabled(key, infill)
	_set_row_enabled("server/load_model_on_demand", plugin.router_mode)
	var chat: bool = int(plugin.get_setting("inline/mode")) == 1
	_set_row_enabled("inline/chat_model", chat)
	_set_row_enabled("inline/disable_thinking", chat)
	_set_row_enabled("inline/temperature", chat or not infill)
	var title: Label = _section_titles.get("inline")
	if title:
		title.text = "Inline edit (%s)" % str(plugin.get_setting("inline/shortcut"))


func _set_row_enabled(key: String, on: bool) -> void:
	var c: Control = _controls.get(key)
	if c == null:
		return
	c.modulate.a = 1.0 if on else 0.45
	var holder: Control = c if c.get_parent() is GridContainer else c.get_parent()
	var grid := holder.get_parent()
	if grid is GridContainer:
		var label := grid.get_child(holder.get_index() - 1) as Control
		if label:
			label.modulate.a = 1.0 if on else 0.45


func _on_status(state: int, text: String) -> void:
	var colors := [
		Color(0.6, 0.6, 0.6),   # IDLE
		Color(0.95, 0.75, 0.2), # BUSY
		Color(0.35, 0.8, 0.4),  # OK
		Color(0.95, 0.35, 0.3), # ERROR
		Color(0.45, 0.45, 0.45),# OFF
	]
	_status_dot.add_theme_color_override(&"font_color", colors[clampi(state, 0, colors.size() - 1)])
	_status_label.text = text
	_status_label.tooltip_text = text


func _reset_defaults() -> void:
	for s in plugin.get_settings_meta():
		plugin.set_setting(s[0], s[1])
	_refresh()


func _on_model_picked(index: int) -> void:
	var popup := _model_menu.get_popup()
	var id := str(popup.get_item_metadata(index))
	plugin.set_setting("server/model", id)
	_refresh()
	# In router mode, start loading the picked model now so the first suggestion is fast.
	if plugin.router_mode and plugin.get_setting("server/load_model_on_demand") and not plugin.router_model_ready(id):
		plugin.load_model(id)


func _on_router_changed() -> void:
	var le: LineEdit = _controls.get("server/model")
	if le:
		le.placeholder_text = "required: pick a model from ▾" if plugin.router_mode else "optional"
	if plugin.router_mode:
		_fill_model_menu(plugin.router_models)
	_update_backend_dependent()


# --- Connection test ----------------------------------------------------------
# First the plugin probes the server (GET /props) to detect router mode.
#   Single model: GET /props (model), GET /v1/models, POST /infill or /v1/completions
#   Router:       GET /models, load the chosen model if needed, POST /infill or /v1/completions

func _test_connection() -> void:
	var base: String = plugin.server_base()
	_test_btn.disabled = true
	_test_steps = []
	_test_info = {}
	_set_test_result(Color(0.95, 0.75, 0.2), "Testing " + base + " …")
	plugin.probe_server()
	var r: Array = await plugin.probe_finished
	if not r[0]:
		_fail_test(r[1])
		return
	if plugin.router_mode:
		await _test_router()
		return
	var infill: bool = int(plugin.get_setting("server/backend")) == 0
	if infill:
		_test_steps.append({"name": "props", "method": HTTPClient.METHOD_GET, "url": base + "/props"})
	_test_steps.append({"name": "models", "method": HTTPClient.METHOD_GET, "url": base + "/v1/models"})
	_test_steps.append(_generation_step(""))
	_run_next_step()


func _test_router() -> void:
	_test_info.router = true
	var model := str(plugin.get_setting("server/model")).strip_edges()
	var n: int = plugin.router_models.size()
	if model == "":
		_test_btn.disabled = false
		_set_test_result(Color(0.95, 0.75, 0.2), "Router mode · %d models · pick a model from ▾" % n)
		return
	if plugin.router_model(model).is_empty():
		_fail_test("router has no model '%s' (%d models available, see ▾)" % [model, n])
		return
	_test_info.model_path = model
	if not plugin.router_model_ready(model):
		_set_test_result(Color(0.95, 0.75, 0.2), "Router mode · loading %s…" % model)
		plugin.load_model(model)
		while true:
			var r: Array = await plugin.model_ready
			if r[0] != model:
				continue
			if not r[1]:
				_fail_test(r[2])
				return
			break
	_test_steps = [_generation_step("?autoload=false")]
	_run_next_step()


## The request that proves generation (and, for /infill, FIM support) works.
func _generation_step(query: String) -> Dictionary:
	var base: String = plugin.server_base()
	var model := str(plugin.get_setting("server/model")).strip_edges()
	var body: Dictionary
	var step: Dictionary
	if int(plugin.get_setting("server/backend")) == 0:
		body = {"input_prefix": "func add(a, b):\n", "input_suffix": "\n", "prompt": "\t", "n_predict": 8}
		step = {"name": "infill", "url": base + "/infill" + query}
	else:
		body = {"prompt": "# hello", "max_tokens": 4, "stream": false}
		step = {"name": "completions", "url": base + "/v1/completions" + query}
	if model != "":
		body["model"] = model
	step.method = HTTPClient.METHOD_POST
	step.body = body
	return step


func _run_next_step() -> void:
	if _test_steps.is_empty():
		_finish_test()
		return
	var step: Dictionary = _test_steps.pop_front()
	if is_instance_valid(_http):
		_http.queue_free()
	_http = HTTPRequest.new()
	_http.timeout = float(plugin.get_setting("server/timeout_s"))
	add_child(_http)
	_http.request_completed.connect(_on_step_done.bind(step))
	var data := JSON.stringify(step.body) if step.has("body") else ""
	var err := _http.request(step.url, plugin.request_headers(), step.method, data)
	if err != OK:
		_fail_test("could not start request: " + error_string(err))


func _on_step_done(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray, step: Dictionary) -> void:
	if result != HTTPRequest.RESULT_SUCCESS:
		_fail_test("can't reach %s (%s)" % [plugin.server_base(), plugin._result_name(result)])
		return
	var text := body.get_string_from_utf8()
	var json: Variant = plugin._parse_json(text)
	match step.name:
		"props":
			if code == 200 and json is Dictionary:
				_test_info.model_path = str(json.get("model_path", "")).get_file()
		"models":
			if code == 200 and json is Dictionary:
				var models := []
				for m in json.get("data", []):
					if m is Dictionary and m.has("id"):
						models.append({"id": str(m.id), "status": ""})
				_test_info.models = models
				_fill_model_menu(models)
			elif code == 401:
				_fail_test("unauthorized (HTTP 401): check the API key")
				return
		"infill", "completions":
			if code < 200 or code >= 300:
				var msg: String = plugin._error_message(code, text, json)
				if step.name == "infill" and code == 404:
					msg = "server has no /infill endpoint; is this llama.cpp? Try the /v1/completions backend."
				_fail_test(msg)
				return
	_run_next_step()


func _finish_test() -> void:
	_test_btn.disabled = false
	var parts := PackedStringArray(["Connected"])
	if _test_info.get("router", false):
		parts.append("router")
	var model: String = _test_info.get("model_path", "")
	if model == "" and not (_test_info.get("models", []) as Array).is_empty():
		model = _test_info.models[0].id
	if model != "":
		parts.append(model)
	if int(plugin.get_setting("server/backend")) == 0:
		parts.append("FIM supported")
	_set_test_result(Color(0.35, 0.8, 0.4), " · ".join(parts))


func _fail_test(msg: String) -> void:
	_test_steps = []
	_test_btn.disabled = false
	_set_test_result(Color(0.95, 0.35, 0.3), msg)


func _set_test_result(color: Color, text: String) -> void:
	_test_label.add_theme_color_override(&"font_color", color)
	_test_label.text = text
	_test_label.tooltip_text = text


## models: [{id, status}]; status is shown next to the id when known (router mode).
func _fill_model_menu(models: Array) -> void:
	if _model_menu == null:
		return
	var popup := _model_menu.get_popup()
	popup.clear()
	if models.is_empty():
		popup.add_item("(server reported no models)")
		popup.set_item_disabled(0, true)
		return
	var current := str(plugin.get_setting("server/model"))
	for m in models:
		var label: String = m.id
		if str(m.get("status", "")) != "":
			label += "   (" + str(m.status) + ")"
		popup.add_radio_check_item(label)
		var i := popup.item_count - 1
		popup.set_item_metadata(i, m.id)
		popup.set_item_checked(i, m.id == current)
