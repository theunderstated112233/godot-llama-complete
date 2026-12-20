extends Node2D

@export var speed: float = 200.0
var velocity := Vector2.ZERO


func _process(delta: float) -> void:
	var input := Input.get_vector("ui_left", "ui_right", "ui_up", "ui_down")
	velocity = input * speed
	position += velocity * delta


# Put the caret on the empty line below and wait, or press Alt+Backslash.
func clamp_to_screen() -> void:
	pass
