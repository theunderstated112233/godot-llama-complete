@tool
extends Control
## Draws the pending suggestion as "ghost text" on top of a CodeEdit.
##
## Godot's CodeEdit has no API for virtual text, so this overlay paints the
## suggestion itself: the first line starts at the caret, following lines start
## at the left edge of the text area and temporarily cover the real lines below.
## The original rest of the caret line is redrawn after the last ghost line so
## the preview shows what the code will look like once accepted.

var plugin: EditorPlugin


func _init() -> void:
	mouse_filter = MOUSE_FILTER_IGNORE
	focus_mode = FOCUS_NONE
	clip_contents = true
	z_index = 1


func _draw() -> void:
	if not is_instance_valid(plugin):
		return
	var ce := get_parent() as CodeEdit
	if ce == null:
		return
	if plugin.draw_edit_preview(self, ce):
		return
	var text: String = plugin.get_ghost_text(ce)
	if text.is_empty():
		return
	if ce.get_caret_count() != 1 or not ce.is_caret_visible(0):
		return

	var line := ce.get_caret_line(0)
	var col := ce.get_caret_column(0)
	var caret_rect := ce.get_rect_at_line_column(line, col)
	if caret_rect.position.x < 0 and caret_rect.position.y < 0:
		return # Caret line is not on screen.

	var font := ce.get_theme_font(&"font")
	var font_size := ce.get_theme_font_size(&"font_size")
	var line_h := float(ce.get_line_height())
	var top := float(caret_rect.position.y)
	var baseline_off := (line_h - font.get_height(font_size)) * 0.5 + font.get_ascent(font_size)
	var caret_x := ce.get_caret_draw_pos(0).x

	var margin_left := ceilf(ce.get_theme_stylebox(&"normal").get_margin(SIDE_LEFT))
	var line_start_x := ce.get_total_gutter_width() + margin_left - ce.scroll_horizontal
	var tab_w := maxf(1.0, font.get_char_size(32, font_size).x * ce.indent_size)

	var right := size.x
	var vbar := ce.get_v_scroll_bar()
	if vbar and vbar.visible:
		right -= vbar.size.x
	var text_left := float(ce.get_total_gutter_width())

	var colors: Dictionary = plugin.get_ghost_colors()
	var bg: Color = colors.background
	var cur_bg: Color = colors.current_line
	var ghost: Color = colors.ghost
	var normal: Color = colors.text

	var lines := text.split("\n")
	var line_suffix := ce.get_line(line).substr(col)
	# Godot draws its autocomplete popup below (or above) the caret line, in the
	# same canvas item as the code. Only the caret line is safe to paint then.
	var truncated := false
	if plugin.completion_popup_open() and lines.size() > 1:
		lines = PackedStringArray([lines[0]])
		truncated = true

	for i in lines.size():
		var y := top + i * line_h
		if y > size.y:
			break
		var x0 := caret_x if i == 0 else line_start_x
		# Cover whatever is underneath so the ghost text is readable.
		if i == 0:
			if line_suffix != "" or lines.size() > 1 or truncated:
				draw_rect(Rect2(caret_x, y, right - caret_x, line_h), cur_bg)
		else:
			draw_rect(Rect2(text_left, y, right - text_left, line_h), bg)
		var x := _draw_tabbed(font, font_size, lines[i], x0, line_start_x, y + baseline_off, tab_w, ghost)
		if truncated:
			draw_string(font, Vector2(x, y + baseline_off), " …", HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, ghost)
		elif i == lines.size() - 1 and line_suffix != "":
			_draw_tabbed(font, font_size, line_suffix, x, line_start_x, y + baseline_off, tab_w, normal)


## Draws [param s], expanding tabs to the editor's tab stops. Returns the x after the text.
func _draw_tabbed(font: Font, font_size: int, s: String, x: float, line_start_x: float, baseline: float, tab_w: float, color: Color) -> float:
	var parts := s.split("\t")
	for i in parts.size():
		if i > 0:
			var rel := x - line_start_x
			x = line_start_x + (floorf((rel + 0.5) / tab_w) + 1.0) * tab_w
		var part := parts[i]
		if part != "":
			draw_string(font, Vector2(x, baseline), part, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, color)
			x += font.get_string_size(part, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size).x
	return x
