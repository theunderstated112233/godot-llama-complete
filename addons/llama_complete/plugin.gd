@tool
extends EditorPlugin
## Inline fill-in-the-middle completion for Godot's script editor.
##
## Talks to a llama.cpp server through its native /infill endpoint (which uses
## the model's own FIM tokens and repo-level context), or to any server that
## exposes an OpenAI-compatible /v1/completions endpoint using a FIM prompt
## template. Suggestions are shown as ghost text at the caret.
##
## Keys while a suggestion is visible:
##   Tab          accept the whole suggestion
##   Shift+Tab    accept the next line
##   Ctrl+Right   accept the next word (Option+Right on macOS)
##   Esc          dismiss
## While Godot's autocomplete popup is open the suggestion stays visible (first
## line only); Tab accepts it and closes the popup, Enter picks the popup item.
## The trigger shortcut (default Alt+Backslash) requests a suggestion manually.
## The inline edit shortcut (default Ctrl+I) asks for code from an instruction;
## see inline_edit.gd.
##
## llama-server router mode (started without a model) is detected via
## GET /props. Requests then name the configured model and use
## ?autoload=false, so an unloaded model fails fast; the plugin loads it with
## POST /models/load, shows progress, and retries once it is ready.

const GhostOverlay := preload("res://addons/llama_complete/ghost_overlay.gd")
const SettingsPanel := preload("res://addons/llama_complete/settings_panel.gd")
const InlineEdit := preload("res://addons/llama_complete/inline_edit.gd")

## Emitted when the request status changes; used by the settings panel.
signal status_changed(state: Status, text: String)
## Emitted when a server probe finishes. ok is false if the server is unreachable.
signal probe_finished(ok: bool, error: String)
## Emitted when router_mode or router_models changes.
signal router_changed
## Emitted when a router model load started by load_model() finishes.
signal model_ready(model: String, ok: bool, message: String)

const PREFIX := "llama_complete/"
const OVERLAY_META := &"_llama_complete_overlay"
const MODEL_LOAD_TIMEOUT_MS := 600000

enum Backend { INFILL, OPENAI_COMPLETIONS }
enum Accept { ALL, LINE, WORD }
enum Status { IDLE, BUSY, OK, ERROR, OFF }

## [setting, default, type, hint, hint_string]
const SETTINGS := [
	["general/enabled", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["general/auto_trigger", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["general/debounce_ms", 250, TYPE_INT, PROPERTY_HINT_RANGE, "0,5000,10,suffix:ms"],
	["general/trigger_shortcut", "Alt+Backslash", TYPE_STRING, PROPERTY_HINT_PLACEHOLDER_TEXT, "e.g. Alt+Backslash, Ctrl+Shift+Space"],
	["general/max_line_suffix", 8, TYPE_INT, PROPERTY_HINT_RANGE, "0,200,1"],
	["general/tab_accepts_over_popup", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["server/backend", Backend.INFILL, TYPE_INT, PROPERTY_HINT_ENUM, "llama.cpp /infill,OpenAI-compatible /v1/completions"],
	["server/endpoint", "http://127.0.0.1:8012", TYPE_STRING, PROPERTY_HINT_PLACEHOLDER_TEXT, "http://127.0.0.1:8012"],
	["server/api_key", "", TYPE_STRING, PROPERTY_HINT_PASSWORD, ""],
	["server/model", "", TYPE_STRING, PROPERTY_HINT_PLACEHOLDER_TEXT, "required in router mode"],
	["server/load_model_on_demand", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["server/timeout_s", 10.0, TYPE_FLOAT, PROPERTY_HINT_RANGE, "1,120,0.5,suffix:s"],
	["server/fim_template", "<|fim_prefix|>{prefix}<|fim_suffix|>{suffix}<|fim_middle|>", TYPE_STRING, PROPERTY_HINT_MULTILINE_TEXT, ""],
	["context/prefix_lines", 256, TYPE_INT, PROPERTY_HINT_RANGE, "0,8192,1"],
	["context/suffix_lines", 64, TYPE_INT, PROPERTY_HINT_RANGE, "0,8192,1"],
	["context/include_open_scripts", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["context/open_scripts_max_chars", 16000, TYPE_INT, PROPERTY_HINT_RANGE, "0,500000,100"],
	["generation/n_predict", 512, TYPE_INT, PROPERTY_HINT_RANGE, "1,4096,1"],
	["generation/temperature", 0.1, TYPE_FLOAT, PROPERTY_HINT_RANGE, "0,2,0.01"],
	["generation/t_max_prompt_ms", 500, TYPE_INT, PROPERTY_HINT_RANGE, "0,60000,10,suffix:ms"],
	["generation/t_max_predict_ms", 3000, TYPE_INT, PROPERTY_HINT_RANGE, "0,60000,10,suffix:ms"],
	["inline/shortcut", "Ctrl+I", TYPE_STRING, PROPERTY_HINT_PLACEHOLDER_TEXT, "e.g. Ctrl+I"],
	["inline/mode", 0, TYPE_INT, PROPERTY_HINT_ENUM, "FIM model (instruction as comment),Chat model (/v1/chat/completions)"],
	["inline/chat_model", "", TYPE_STRING, PROPERTY_HINT_PLACEHOLDER_TEXT, "same as Model"],
	["inline/max_tokens", 512, TYPE_INT, PROPERTY_HINT_RANGE, "16,8192,1"],
	["inline/temperature", 0.2, TYPE_FLOAT, PROPERTY_HINT_RANGE, "0,2,0.01"],
	["inline/timeout_s", 120.0, TYPE_FLOAT, PROPERTY_HINT_RANGE, "5,600,1,suffix:s"],
	["inline/disable_thinking", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["debug/log_requests", false, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
]

## Bumped when a default changes; see _migrate_settings().
const SETTINGS_VERSION := 2
## [version that changed it, key, old default]
const MIGRATIONS := [
	[2, "generation/n_predict", 128],
	[2, "generation/t_max_predict_ms", 1000],
]

var _cfg := {}
var _trigger := {}
var _inline_trigger := {}
var _inline: Node
var _word_re := RegEx.create_from_string("^(\\s*\\w+|\\s*[^\\w\\s]+|\\s+)")

var _editor: CodeEdit
var _debounce: Timer
var _http: HTTPRequest
var _serial := 0
var _pending := {}
var _edit_version := 0
var _text_dirty := false
var _caret_dirty := false
var _last_error := ""
var _panel: Control
var _panel_button: Button
var status_state := Status.IDLE
var status_text := "Idle"

## True when the endpoint is a llama-server in router mode.
var router_mode := false
## Models known to the router: [{id, status, failed, exit_code}].
var router_models: Array = []
var _probing := false
var _probe_key := ""
var _loading_model := ""
var _load_started := 0
var _load_seen_loading := false
var _retry_after_load := false
var _retry_manual := false

# Suggestion state. The suggestion is anchored at the caret position it was
# requested for; typing characters that match it just shortens it.
var _suggestion := ""
var _anchor_full := ""
var _anchor_line := -1
var _anchor_prefix := ""
var _anchor_suffix := ""


func _enter_tree() -> void:
	_register_settings()
	_migrate_settings()
	_load_settings()
	EditorInterface.get_editor_settings().settings_changed.connect(_load_settings)
	_debounce = Timer.new()
	_debounce.one_shot = true
	_debounce.timeout.connect(_request_completion.bind(false))
	add_child(_debounce)
	_inline = InlineEdit.new()
	_inline.plugin = self
	add_child(_inline)
	_panel = SettingsPanel.new()
	_panel.plugin = self
	_panel_button = add_control_to_bottom_panel(_panel, "Llama Complete")
	_set_status(Status.IDLE if _cfg["general/enabled"] else Status.OFF, "Idle" if _cfg["general/enabled"] else "Disabled")
	_probe_key = _server_key()
	probe_server.call_deferred()


func _exit_tree() -> void:
	var es := EditorInterface.get_editor_settings()
	if es.settings_changed.is_connected(_load_settings):
		es.settings_changed.disconnect(_load_settings)
	_cancel_request()
	_detach_editor()
	var se := EditorInterface.get_script_editor()
	if se:
		for base in se.get_open_script_editors():
			var ce := base.get_base_editor()
			if ce and ce.has_meta(OVERLAY_META):
				var ov: Node = ce.get_meta(OVERLAY_META)
				if is_instance_valid(ov):
					ov.queue_free()
				ce.remove_meta(OVERLAY_META)
	if is_instance_valid(_debounce):
		_debounce.queue_free()
	if is_instance_valid(_inline):
		_inline.close_box(false)
		_inline.queue_free()
	if is_instance_valid(_panel):
		remove_control_from_bottom_panel(_panel)
		_panel.queue_free()


func _process(_delta: float) -> void:
	_track_editor()
	if _editor == null:
		return
	if _text_dirty:
		_text_dirty = false
		_caret_dirty = false
		_on_text_change()
	elif _caret_dirty:
		_caret_dirty = false
		_on_caret_move()
	if _suggestion != "":
		_redraw()


# --- Settings -----------------------------------------------------------------

func _register_settings() -> void:
	var es := EditorInterface.get_editor_settings()
	for s in SETTINGS:
		var path: String = PREFIX + s[0]
		if not es.has_setting(path):
			es.set_setting(path, s[1])
		es.set_initial_value(path, s[1], false)
		es.add_property_info({"name": path, "type": s[2], "hint": s[3], "hint_string": s[4]})


## EditorSettings keep their stored value when a default changes, so settings
## still at an old default are moved to the new one, once per version.
func _migrate_settings() -> void:
	var path := EditorInterface.get_editor_paths().get_config_dir().path_join("llama_complete.cfg")
	var cf := ConfigFile.new()
	cf.load(path)
	var version := int(cf.get_value("settings", "version", 1))
	if version >= SETTINGS_VERSION:
		return
	var es := EditorInterface.get_editor_settings()
	for m in MIGRATIONS:
		var key: String = m[1]
		if version < int(m[0]) and es.has_setting(PREFIX + key) and es.get_setting(PREFIX + key) == m[2]:
			for s in SETTINGS:
				if s[0] == key:
					es.set_setting(PREFIX + key, s[1])
	cf.set_value("settings", "version", SETTINGS_VERSION)
	cf.save(path)


func _load_settings() -> void:
	var es := EditorInterface.get_editor_settings()
	for s in SETTINGS:
		var path: String = PREFIX + s[0]
		_cfg[s[0]] = es.get_setting(path) if es.has_setting(path) else s[1]
	_trigger = _parse_shortcut(str(_cfg["general/trigger_shortcut"]))
	_inline_trigger = _parse_shortcut(str(_cfg["inline/shortcut"]))
	if not _cfg["general/enabled"]:
		_cancel_request()
		_dismiss()
		_set_status(Status.OFF, "Disabled")
	elif status_state == Status.OFF:
		_set_status(Status.IDLE, "Idle")
	# Re-detect router mode when the server changes.
	if is_inside_tree() and _probe_key != "" and _server_key() != _probe_key:
		_probe_key = _server_key()
		_loading_model = ""
		probe_server.call_deferred()


func _server_key() -> String:
	return server_base() + "|" + str(_cfg["server/api_key"])


## Settings metadata, for the panel: [key, default, type, hint, hint_string].
func get_settings_meta() -> Array:
	return SETTINGS


func get_setting(key: String) -> Variant:
	return _cfg.get(key)


func set_setting(key: String, value: Variant) -> void:
	# Emits EditorSettings.settings_changed, which reloads _cfg.
	EditorInterface.get_editor_settings().set_setting(PREFIX + key, value)


## Endpoint with any API path the user may have pasted stripped off.
func server_base() -> String:
	var base := str(_cfg["server/endpoint"]).strip_edges().trim_suffix("/")
	for suffix in ["/infill", "/completions", "/v1"]:
		base = base.trim_suffix(suffix)
	return base


func request_headers() -> PackedStringArray:
	var headers := PackedStringArray(["Content-Type: application/json"])
	var key := str(_cfg["server/api_key"]).strip_edges()
	if key != "":
		headers.append("Authorization: Bearer " + key)
	return headers


# --- Server probing and router mode -------------------------------------------

## Detects whether the endpoint is a llama-server router (GET /props reports
## role "router") and, if so, fetches its model list. Emits probe_finished.
func probe_server() -> void:
	if _probing:
		return
	_probing = true
	var base := server_base()
	_fetch(HTTPClient.METHOD_GET, base + "/props", null, func(ok: bool, code: int, json: Variant, msg: String) -> void:
		if not ok and (code == 0 or code == 401 or code == 403):
			_probing = false
			var err := "can't reach %s (%s)" % [base, msg] if code == 0 else "unauthorized (HTTP %d): check the API key" % code
			probe_finished.emit(false, err)
			return
		# Servers without /props (vLLM, LM Studio...) are simply not routers.
		var is_router: bool = ok and json is Dictionary and json.get("role", "") == "router"
		router_mode = is_router
		if not is_router:
			router_models = []
			_probing = false
			router_changed.emit()
			probe_finished.emit(true, "")
			return
		refresh_router_models(func() -> void:
			_probing = false
			probe_finished.emit(true, "")))


## Refreshes router_models from GET /models, then calls done (if valid).
func refresh_router_models(done := Callable()) -> void:
	_fetch(HTTPClient.METHOD_GET, server_base() + "/models", null, func(ok: bool, _code: int, json: Variant, _msg: String) -> void:
		if ok and json is Dictionary:
			var models := []
			for m in json.get("data", []):
				if not (m is Dictionary and m.has("id")):
					continue
				var st: Variant = m.get("status", {})
				var entry := {"id": str(m.id), "status": "", "failed": false, "exit_code": null}
				if st is Dictionary:
					entry.status = str(st.get("value", ""))
					entry.failed = bool(st.get("failed", false))
					entry.exit_code = st.get("exit_code", null)
				models.append(entry)
			router_models = models
		router_changed.emit()
		if done.is_valid():
			done.call())


## The router's entry for a model id, or an empty Dictionary.
func router_model(id: String) -> Dictionary:
	for m in router_models:
		if m.id == id:
			return m
	return {}


## True if a router model can serve requests right away (sleeping models wake on request).
func router_model_ready(id: String) -> bool:
	var m := router_model(id)
	return not m.is_empty() and m.status in ["loaded", "sleeping"]


func is_loading_model() -> bool:
	return _loading_model != ""


## Asks the router to load a model and polls until it is ready. Emits model_ready.
func load_model(model: String) -> void:
	if model == "" or _loading_model == model:
		return
	_loading_model = model
	_load_started = Time.get_ticks_msec()
	_load_seen_loading = false
	_set_status(Status.BUSY, "Loading model %s…" % model)
	_fetch(HTTPClient.METHOD_POST, server_base() + "/models/load", {"model": model}, func(ok: bool, _code: int, _json: Variant, msg: String) -> void:
		if _loading_model != model:
			return
		if ok or msg.contains("already running"):
			_poll_load()
		else:
			_finish_load(model, false, "could not load %s: %s" % [model, msg]))


func _poll_load() -> void:
	var model := _loading_model
	if model == "" or not is_inside_tree():
		return
	refresh_router_models(func() -> void:
		if _loading_model != model:
			return
		var m := router_model(model)
		var elapsed := Time.get_ticks_msec() - _load_started
		if m.is_empty():
			_finish_load(model, false, "model '%s' is not on this router" % model)
		elif m.status in ["loaded", "sleeping"]:
			_finish_load(model, true, "")
		elif m.status == "unloaded" and m.failed and (_load_seen_loading or elapsed > 5000):
			_finish_load(model, false, "%s failed to load (exit code %s), see the llama-server log" % [model, str(m.exit_code)])
		elif elapsed > MODEL_LOAD_TIMEOUT_MS:
			_finish_load(model, false, "timed out loading %s" % model)
		else:
			if m.status in ["loading", "downloading"]:
				_load_seen_loading = true
			_set_status(Status.BUSY, "Loading model %s… %ds" % [model, elapsed / 1000])
			get_tree().create_timer(0.5).timeout.connect(_poll_load))


func _finish_load(model: String, ok: bool, msg: String) -> void:
	_loading_model = ""
	var retry := _retry_after_load
	var manual := _retry_manual
	_retry_after_load = false
	_retry_manual = false
	if ok:
		_clear_error()
		_set_status(Status.IDLE, "Model %s loaded" % model)
	else:
		_report_error(msg)
	model_ready.emit(model, ok, msg)
	# Ask again for the suggestion that triggered the load.
	if ok and retry and is_instance_valid(_editor) and _editor.has_focus():
		_request_completion(manual)


## Small JSON request helper: cb(ok, http_code, json_or_null, error_message).
func _fetch(method: int, url: String, body: Variant, cb: Callable) -> void:
	var http := HTTPRequest.new()
	http.timeout = float(_cfg["server/timeout_s"])
	add_child(http)
	http.request_completed.connect(func(result: int, code: int, _h: PackedStringArray, raw: PackedByteArray) -> void:
		http.queue_free()
		if result != HTTPRequest.RESULT_SUCCESS:
			cb.call(false, 0, null, _result_name(result))
			return
		var text := raw.get_string_from_utf8()
		var json := _parse_json(text)
		var ok := code >= 200 and code < 300
		cb.call(ok, code, json, "" if ok else _error_message(code, text, json)))
	var err := http.request(url, request_headers(), method, JSON.stringify(body) if body != null else "")
	if err != OK:
		http.queue_free()
		cb.call(false, 0, null, error_string(err))


func _parse_json(text: String) -> Variant:
	if text.is_empty():
		return null
	var j := JSON.new()
	return j.data if j.parse(text) == OK else null


## The message from an OpenAI/llama.cpp style error body, or the raw text.
func _error_message(code: int, text: String, json: Variant) -> String:
	if json is Dictionary:
		var e: Variant = json.get("error")
		if e is Dictionary and e.has("message"):
			return str(e.message)
		if e is String:
			return e
	return "HTTP %d: %s" % [code, text.left(300)]


func _set_status(state: Status, text: String) -> void:
	status_state = state
	status_text = text
	status_changed.emit(state, text)


func _parse_shortcut(text: String) -> Dictionary:
	var sc := {"key": KEY_NONE, "ctrl": false, "alt": false, "shift": false, "meta": false}
	for raw in text.split("+", false):
		var part := raw.strip_edges()
		match part.to_lower():
			"ctrl", "control":
				sc.ctrl = true
			"alt", "option", "opt":
				sc.alt = true
			"shift":
				sc.shift = true
			"meta", "cmd", "command", "super", "win":
				sc.meta = true
			"\\":
				sc.key = KEY_BACKSLASH
			_:
				sc.key = OS.find_keycode_from_string(part)
	return sc


func _matches_trigger(k: InputEventKey) -> bool:
	return _matches_shortcut(k, _trigger)


func _matches_shortcut(k: InputEventKey, sc: Dictionary) -> bool:
	if sc.is_empty() or sc.key == KEY_NONE:
		return false
	if k.keycode != sc.key and k.physical_keycode != sc.key:
		return false
	return k.ctrl_pressed == sc.ctrl and k.alt_pressed == sc.alt \
		and k.shift_pressed == sc.shift and k.meta_pressed == sc.meta


# --- Editor tracking ----------------------------------------------------------

func _track_editor() -> void:
	if _editor != null and not is_instance_valid(_editor):
		_editor = null
		_reset_suggestion()
	var ce: CodeEdit = null
	var se := EditorInterface.get_script_editor()
	if se:
		var base := se.get_current_editor()
		if base:
			ce = base.get_base_editor() as CodeEdit
	if ce == _editor:
		return
	_detach_editor()
	_editor = ce
	if ce:
		ce.text_changed.connect(_on_text_changed)
		ce.caret_changed.connect(_on_caret_changed)
		ce.gui_input.connect(_on_gui_input)
		_ensure_overlay(ce)


func _detach_editor() -> void:
	_debounce.stop()
	_cancel_request()
	if is_instance_valid(_inline):
		if _inline.is_open():
			_inline.close_box(false)
		_inline.discard_preview()
	if is_instance_valid(_editor):
		if _editor.text_changed.is_connected(_on_text_changed):
			_editor.text_changed.disconnect(_on_text_changed)
		if _editor.caret_changed.is_connected(_on_caret_changed):
			_editor.caret_changed.disconnect(_on_caret_changed)
		if _editor.gui_input.is_connected(_on_gui_input):
			_editor.gui_input.disconnect(_on_gui_input)
		_dismiss()
	_reset_suggestion()
	_editor = null
	_text_dirty = false
	_caret_dirty = false


func _ensure_overlay(ce: CodeEdit) -> void:
	if ce.has_meta(OVERLAY_META) and is_instance_valid(ce.get_meta(OVERLAY_META)):
		return
	var ov := GhostOverlay.new()
	ov.plugin = self
	ce.add_child(ov, false, Node.INTERNAL_MODE_BACK)
	ov.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	ce.set_meta(OVERLAY_META, ov)


func _redraw() -> void:
	if is_instance_valid(_editor) and _editor.has_meta(OVERLAY_META):
		var ov: Node = _editor.get_meta(OVERLAY_META)
		if is_instance_valid(ov):
			(ov as CanvasItem).queue_redraw()


## Called by the overlay.
func get_ghost_text(ce: CodeEdit) -> String:
	if ce != _editor:
		return ""
	return _suggestion


## Called by the overlay: draws the inline-edit rewrite diff, if one is pending.
func draw_edit_preview(ov: Control, ce: CodeEdit) -> bool:
	if not is_instance_valid(_inline) or not _inline.has_preview_for(ce):
		return false
	_inline.draw_preview(ov, ce, get_ghost_colors())
	return true


## Called by inline_edit.gd: show generated code as a normal suggestion.
func show_inline_suggestion(text: String, ms: int) -> void:
	_cancel_request()
	_debounce.stop()
	if not is_instance_valid(_editor):
		return
	_set_anchor(text)
	_set_status(Status.OK, "Inline edit ready (%.1fs): Tab to accept, Esc to discard" % (ms / 1000.0))


## Called by the overlay: whether Godot's autocomplete popup is showing.
func completion_popup_open() -> bool:
	return _completion_popup_open()


## Called by the overlay.
func get_ghost_colors() -> Dictionary:
	var es := EditorInterface.get_editor_settings()
	var bg: Color = es.get_setting("text_editor/theme/highlighting/background_color")
	var cur: Color = es.get_setting("text_editor/theme/highlighting/current_line_color")
	var text: Color = es.get_setting("text_editor/theme/highlighting/text_color")
	return {
		"background": bg,
		"current_line": bg.blend(cur),
		"text": text,
		"ghost": text.lerp(bg, 0.55),
	}


func _completion_popup_open() -> bool:
	return is_instance_valid(_editor) and _editor.get_code_completion_selected_index() != -1


# --- Events -------------------------------------------------------------------

func _on_text_changed() -> void:
	_text_dirty = true
	_edit_version += 1


func _on_caret_changed() -> void:
	_caret_dirty = true


func _on_gui_input(event: InputEvent) -> void:
	var k := event as InputEventKey
	if k == null or not k.pressed or not _cfg["general/enabled"]:
		return
	if _inline.handle_editor_key(k):
		_editor.accept_event()
		return
	if _matches_shortcut(k, _inline_trigger):
		_editor.accept_event()
		_debounce.stop()
		_cancel_request()
		_dismiss()
		_inline.open(_editor)
		return
	if _matches_trigger(k):
		_editor.accept_event()
		_debounce.stop()
		_request_completion(true)
		return
	if _suggestion == "":
		return
	var popup := _completion_popup_open()
	var word_mod := k.alt_pressed if OS.get_name() == "macOS" else k.ctrl_pressed
	var kind: Accept
	match k.keycode:
		KEY_TAB:
			if k.ctrl_pressed or k.alt_pressed or k.meta_pressed:
				return
			if popup and not k.shift_pressed and not _cfg["general/tab_accepts_over_popup"]:
				return # Let Tab pick the autocomplete item.
			kind = Accept.LINE if k.shift_pressed else Accept.ALL
		KEY_RIGHT:
			if not word_mod or k.shift_pressed:
				return
			kind = Accept.WORD
		KEY_ESCAPE:
			if popup:
				return # First Esc closes the autocomplete popup.
			_cancel_request()
			_dismiss()
			_editor.accept_event()
			return
		_:
			return
	if popup:
		_editor.cancel_code_completion()
	_accept(kind)
	_editor.accept_event()


func _on_text_change() -> void:
	if is_instance_valid(_inline):
		_inline.on_text_changed()
	if not _cfg["general/enabled"]:
		return
	if _suggestion != "" and _try_consume_typed():
		return
	_dismiss()
	_cancel_request()
	if _cfg["general/auto_trigger"] and _can_auto_trigger():
		_debounce.start(maxf(0.001, _cfg["general/debounce_ms"] / 1000.0))
	else:
		_debounce.stop()


func _on_caret_move() -> void:
	if _suggestion == "":
		# The caret moved without an edit: drop requests made for the old spot.
		_debounce.stop()
		_cancel_request()
		return
	var typed: Variant = _typed_since_anchor()
	if typed == null or _anchor_full.substr(str(typed).length()) != _suggestion:
		_dismiss()


# --- Suggestion state ---------------------------------------------------------

## Returns what was typed on the anchor line since the suggestion was shown,
## or null if the caret/line no longer match the anchor.
func _typed_since_anchor() -> Variant:
	var ce := _editor
	if ce.get_caret_count() != 1 or ce.has_selection(0):
		return null
	if ce.get_caret_line(0) != _anchor_line or _anchor_line >= ce.get_line_count():
		return null
	var line := ce.get_line(_anchor_line)
	var col := ce.get_caret_column(0)
	var pre := line.substr(0, col)
	var post := line.substr(col)
	if post != _anchor_suffix or not pre.begins_with(_anchor_prefix):
		return null
	return pre.substr(_anchor_prefix.length())


func _try_consume_typed() -> bool:
	var typed: Variant = _typed_since_anchor()
	if typed == null:
		return false
	var t: String = typed
	if t.length() >= _anchor_full.length() or not _anchor_full.begins_with(t):
		return false
	_suggestion = _anchor_full.substr(t.length())
	_redraw()
	return true


func _set_anchor(suggestion: String) -> void:
	var line := _editor.get_caret_line(0)
	var col := _editor.get_caret_column(0)
	var text := _editor.get_line(line)
	_anchor_line = line
	_anchor_prefix = text.substr(0, col)
	_anchor_suffix = text.substr(col)
	_anchor_full = suggestion
	_suggestion = suggestion
	_redraw()


func _reset_suggestion() -> void:
	_suggestion = ""
	_anchor_full = ""
	_anchor_line = -1


func _dismiss() -> void:
	var had := _suggestion != ""
	_reset_suggestion()
	if had:
		_redraw()


func _accept(kind: Accept) -> void:
	var text := _suggestion
	var part := text
	match kind:
		Accept.LINE:
			var nl := text.find("\n")
			if nl != -1:
				part = text.substr(0, nl + 1)
		Accept.WORD:
			var m := _word_re.search(text)
			if m:
				part = m.get_string()
	var rest := text.substr(part.length())
	_editor.begin_complex_operation()
	_editor.insert_text_at_caret(part, 0)
	_editor.end_complex_operation()
	if rest == "":
		_dismiss() # The resulting text change will trigger a follow-up request.
	else:
		_set_anchor(rest)


# --- Requests -----------------------------------------------------------------

func _can_auto_trigger() -> bool:
	var ce := _editor
	if not is_instance_valid(ce) or not ce.is_visible_in_tree() or not ce.editable:
		return false
	if ce.get_caret_count() != 1 or ce.has_selection(0):
		return false
	var line := ce.get_line(ce.get_caret_line(0))
	var after := line.substr(ce.get_caret_column(0)).strip_edges()
	return after.length() <= int(_cfg["general/max_line_suffix"])


func _cancel_request() -> void:
	if is_instance_valid(_http):
		_http.cancel_request()
		_http.queue_free()
	_http = null
	_pending = {}
	if status_state == Status.BUSY and _loading_model == "":
		_set_status(Status.IDLE, "Idle")


func _request_completion(manual: bool) -> void:
	if not _cfg["general/enabled"] or not is_instance_valid(_editor):
		return
	var ce := _editor
	if not ce.is_visible_in_tree() or not ce.editable:
		return
	if ce.get_caret_count() != 1 or ce.has_selection(0):
		return
	if not manual and not _can_auto_trigger():
		return
	_cancel_request()

	var model := str(_cfg["server/model"]).strip_edges()
	var query := ""
	if router_mode:
		if model == "":
			_report_error("llama-server is in router mode: choose a model in the Llama Complete panel")
			return
		if _loading_model != "":
			# Retry once the model is up instead of queueing requests behind the load.
			_retry_after_load = true
			_retry_manual = _retry_manual or manual
			return
		# Fail fast instead of blocking while the router loads the model.
		query = "?autoload=false"

	var ctx := _build_context()
	# When only indentation precedes the caret, leave it out of the FIM middle:
	# some models (e.g. Qwen3.x) repeat it, doubling the indent. The model then
	# writes the line from column 0 and _strip_caret_indent() removes the part
	# that is already typed.
	var ws_middle: String = ctx.middle if str(ctx.middle).strip_edges() == "" else ""
	var fim_middle: String = "" if ws_middle != "" else ctx.middle
	var backend := int(_cfg["server/backend"])
	var url: String
	var body: Dictionary
	if backend == Backend.INFILL:
		url = server_base() + "/infill" + query
		body = {
			"input_prefix": ctx.input_prefix,
			"input_suffix": ctx.input_suffix,
			"input_extra": ctx.extra,
			"prompt": fim_middle,
			"n_predict": int(_cfg["generation/n_predict"]),
			"n_indent": ctx.indent,
			"top_k": 40,
			"top_p": 0.99,
			"samplers": ["top_k", "top_p", "infill"],
			"stream": false,
			"cache_prompt": true,
			"t_max_prompt_ms": int(_cfg["generation/t_max_prompt_ms"]),
			"t_max_predict_ms": int(_cfg["generation/t_max_predict_ms"]),
			"response_fields": ["content", "timings/prompt_n", "timings/predicted_n", "timings/prompt_ms", "timings/predicted_ms"],
		}
	else:
		url = server_base() + "/v1/completions" + query
		body = {
			"prompt": _fill_template(str(_cfg["server/fim_template"]), {
				"prefix": ctx.input_prefix + fim_middle,
				"suffix": ctx.input_suffix,
			}),
			"max_tokens": int(_cfg["generation/n_predict"]),
			"temperature": float(_cfg["generation/temperature"]),
			"stream": false,
		}
	if model != "":
		body["model"] = model

	var headers := request_headers()

	_serial += 1
	_http = HTTPRequest.new()
	# Not threaded on purpose: cancelling a threaded HTTPRequest blocks the main
	# thread until the server answers, which stalls the editor on every keystroke
	# typed while a request is in flight. Non-threaded cancel just closes the
	# socket, which also makes llama-server stop generating.
	_http.use_threads = false
	_http.timeout = float(_cfg["server/timeout_s"])
	add_child(_http)
	_http.request_completed.connect(_on_request_completed.bind(_serial, _http))
	_pending = {
		"serial": _serial,
		"editor": ce,
		"version": _edit_version,
		"line": ctx.line,
		"col": ctx.col,
		"line_suffix": ctx.line_suffix,
		"ws_middle": ws_middle,
		"next_line": ctx.next_line,
		"backend": backend,
		"model": model,
		"manual": manual,
		"t0": Time.get_ticks_msec(),
	}
	if _cfg["debug/log_requests"]:
		print_rich("[b][llama_complete][/b] POST ", url, " (prefix %d chars, suffix %d chars, %d extra chunks)" % [
			str(ctx.input_prefix).length() + str(ctx.middle).length(),
			str(ctx.input_suffix).length(), ctx.extra.size()])
	_set_status(Status.BUSY, "Requesting…")
	var err := _http.request(url, headers, HTTPClient.METHOD_POST, JSON.stringify(body))
	if err != OK:
		_report_error("could not start request to %s: %s" % [url, error_string(err)])
		_cancel_request()


func _build_context() -> Dictionary:
	var ce := _editor
	var cl := ce.get_caret_line(0)
	var cc := ce.get_caret_column(0)
	var n := ce.get_line_count()
	var line := ce.get_line(cl)

	var pre := PackedStringArray()
	for i in range(maxi(0, cl - int(_cfg["context/prefix_lines"])), cl):
		pre.append(ce.get_line(i))
	var input_prefix := "\n".join(pre) + ("\n" if pre.size() > 0 else "")
	var middle := line.substr(0, cc)

	var suf := PackedStringArray([line.substr(cc)])
	var next_line := ""
	for i in range(cl + 1, mini(n, cl + 1 + int(_cfg["context/suffix_lines"]))):
		var l := ce.get_line(i)
		suf.append(l)
		if next_line == "" and l.strip_edges() != "":
			next_line = l
	var input_suffix := "\n".join(suf) + "\n"

	var indent := 0
	while indent < middle.length() and (middle[indent] == "\t" or middle[indent] == " "):
		indent += 1

	return {
		"line": cl,
		"col": cc,
		"input_prefix": input_prefix,
		"middle": middle,
		"input_suffix": input_suffix,
		"line_suffix": line.substr(cc),
		"next_line": next_line,
		"indent": indent,
		"extra": _gather_extra_context(),
	}


## Other open scripts, passed as input_extra so the model sees related code.
## Kept in a stable order so llama.cpp can reuse its KV cache between requests.
func _gather_extra_context() -> Array:
	var extra := []
	if not _cfg["context/include_open_scripts"]:
		return extra
	var budget := int(_cfg["context/open_scripts_max_chars"])
	var se := EditorInterface.get_script_editor()
	if se == null or budget <= 0:
		return extra
	var current := se.get_current_script()
	for s in se.get_open_scripts():
		if budget <= 0:
			break
		if s == null or s == current:
			continue
		var src: String = s.source_code
		if src.strip_edges() == "":
			continue
		src = src.substr(0, budget)
		budget -= src.length()
		extra.append({"filename": s.resource_path.trim_prefix("res://"), "text": src})
	return extra


## Substitutes {prefix}/{suffix} in one pass so code containing those
## placeholder strings is left alone.
func _fill_template(tpl: String, values: Dictionary) -> String:
	var out := ""
	var i := 0
	while i < tpl.length():
		var replaced := false
		if tpl[i] == "{":
			for k in values:
				var token := "{" + str(k) + "}"
				if tpl.substr(i, token.length()) == token:
					out += str(values[k])
					i += token.length()
					replaced = true
					break
		if not replaced:
			out += tpl[i]
			i += 1
	return out


func _on_request_completed(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray, serial: int, http: HTTPRequest) -> void:
	if is_instance_valid(http):
		http.queue_free()
	if http == _http:
		_http = null
	if _pending.is_empty() or serial != _pending.serial:
		return
	var p := _pending
	_pending = {}

	if result != HTTPRequest.RESULT_SUCCESS:
		_report_error("request to %s failed (%s)" % [_cfg["server/endpoint"], _result_name(result)])
		return
	var text := body.get_string_from_utf8()
	var json: Variant = _parse_json(text)
	if code < 200 or code >= 300:
		var msg := _error_message(code, text, json)
		if msg == "model is not loaded":
			if _cfg["server/load_model_on_demand"]:
				_retry_after_load = true
				_retry_manual = _retry_manual or p.manual
				load_model(p.model)
			else:
				_report_error("model %s is not loaded on the router: load it, or turn on Load model on demand" % p.model)
			return
		if msg == "model name is missing from the request":
			# Router mode that the probe missed (e.g. the server was restarted as a router).
			router_mode = true
			refresh_router_models()
			_report_error("llama-server is in router mode: choose a model in the Llama Complete panel")
			return
		_report_error("HTTP %d: %s" % [code, msg] if not msg.begins_with("HTTP ") else msg)
		return
	if typeof(json) != TYPE_DICTIONARY:
		_report_error("unexpected response: %s" % text.left(400))
		return
	var content := ""
	if p.backend == Backend.INFILL:
		content = str(json.get("content", ""))
	else:
		var choices: Variant = json.get("choices", [])
		if choices is Array and not (choices as Array).is_empty() and choices[0] is Dictionary:
			content = str(choices[0].get("text", ""))
	_clear_error()
	var ms := Time.get_ticks_msec() - int(p.t0)
	var tok: Variant = json.get("timings/predicted_n", json.get("timings", {}).get("predicted_n", json.get("usage", {}).get("completion_tokens", null)))
	var stats := "%d ms" % ms
	if tok != null:
		stats += " · %d tokens" % int(tok)

	if _cfg["debug/log_requests"]:
		# response_fields flattens nested keys, e.g. "timings/prompt_n".
		var t: Dictionary = json.get("timings", {})
		print_rich("[b][llama_complete][/b] %d ms, prompt %s tok, predicted %s tok: %s" % [
			Time.get_ticks_msec() - int(p.t0),
			json.get("timings/prompt_n", t.get("prompt_n", "?")),
			json.get("timings/predicted_n", t.get("predicted_n", "?")),
			JSON.stringify(content)])

	# Discard if the user has moved on since the request was made.
	var ce := _editor
	var stale: bool = not is_instance_valid(ce) or ce != p.editor or _edit_version != p.version
	if not stale:
		stale = ce.get_caret_count() != 1 or ce.has_selection(0) \
			or ce.get_caret_line(0) != p.line or ce.get_caret_column(0) != p.col
	if stale:
		_set_status(Status.IDLE, "Discarded (caret moved): " + stats)
		return

	content = _postprocess(content, p)
	if content != "":
		_set_anchor(content)
		_set_status(Status.OK, "Suggestion: " + stats)
	else:
		_set_status(Status.OK, "No suggestion: " + stats)


## [param content] was generated for a line starting at column 0, but the
## caret already sits after [param ws]. Drop the indentation that is already
## there; if the model chose a shallower indent, keep the user's.
## On an otherwise blank line ([param blank_line]), leading empty lines are
## dropped too: models sometimes skip the caret line and start on the next.
static func strip_caret_indent(content: String, ws: String, blank_line := false) -> String:
	if ws == "":
		return content
	if blank_line:
		while content.contains("\n") and content.get_slice("\n", 0).strip_edges() == "":
			content = content.substr(content.find("\n") + 1)
	if content.begins_with(ws):
		return content.substr(ws.length())
	var i := 0
	while i < content.length() and (content[i] == " " or content[i] == "\t"):
		i += 1
	return content.substr(i)


func _postprocess(content: String, p: Dictionary) -> String:
	content = content.replace("\r\n", "\n")
	content = strip_caret_indent(content, p.get("ws_middle", ""), str(p.line_suffix).strip_edges() == "")
	# Trailing whitespace/newlines are never useful as ghost text.
	content = content.rstrip(" \t\n")
	if content.strip_edges() == "":
		return ""
	var line_suffix: String = p.line_suffix
	var lines := content.split("\n")
	# Model re-typed the rest of the current line, e.g. the ")" after the caret.
	if lines.size() == 1 and line_suffix.strip_edges() != "" and content.ends_with(line_suffix):
		content = content.left(content.length() - line_suffix.length())
		lines = content.split("\n")
	# Model repeated the next line of the file as its last line.
	var next_line: String = p.next_line
	if next_line != "" and lines[lines.size() - 1].strip_edges() == next_line.strip_edges():
		if lines.size() == 1:
			return ""
		lines.resize(lines.size() - 1)
		content = "\n".join(lines).rstrip(" \t\n")
	if content.strip_edges() == "":
		return ""
	return content


func _report_error(msg: String) -> void:
	_set_status(Status.ERROR, msg)
	# Only report when the error changes, so a stopped server doesn't spam the log.
	if msg == _last_error:
		return
	_last_error = msg
	push_warning("[llama_complete] " + msg)


func _clear_error() -> void:
	if _last_error != "":
		print_rich("[b][llama_complete][/b] server reachable again")
	_last_error = ""


func _result_name(result: int) -> String:
	match result:
		HTTPRequest.RESULT_CANT_CONNECT:
			return "can't connect: is llama-server running?"
		HTTPRequest.RESULT_CANT_RESOLVE:
			return "can't resolve host"
		HTTPRequest.RESULT_CONNECTION_ERROR:
			return "connection error"
		HTTPRequest.RESULT_TIMEOUT:
			return "timed out"
		HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR:
			return "TLS handshake error"
		HTTPRequest.RESULT_NO_RESPONSE:
			return "no response"
	return "result %d" % result
