extends Control
## Корневой scene — содержит MainMenu + BattleScene как sub-views.
## Переключает visibility между ними без queue_free.
##
## Это решает Sprint 3 race condition где MainMenu._start_battle_scene
## queue_free'ил root children и add_child'ил BattleScene, ломая reward modal
## в Web build (event connections с старыми instances).

const MainMenuScript = preload("res://scenes/main_menu/main_menu.gd")
const RunLaunchRequestScript = preload("res://core/progression/run_launch_request.gd")
const SaveServiceScript = preload("res://core/save/save_service.gd")

var _main_menu: Control = null
var _battle_scene: Control = null
var _current_view: String = "main_menu"


func _ready() -> void:
    _build_main_menu()
    show_main_menu()


func _build_main_menu() -> void:
    _main_menu = MainMenuScript.new()
    _main_menu.name = "MainMenu"
    # A0.2.4: the recovery is injected BEFORE the menu enters the
    # tree: the menu settles the unfinished transactions before it
    # reads the profile.
    _main_menu.set_recovery_callable(Callable(self, "_theRecoveryCall"))
    add_child(_main_menu)
    _main_menu.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
    _main_menu.run_requested.connect(show_battle_scene)


func _build_battle_scene(request: RunLaunchRequestScript) -> void:
    var packed: PackedScene = load("res://scenes/battle/battle_scene.tscn") as PackedScene
    if packed == null:
        push_error("RootScene: failed to load battle_scene.tscn")
        return
    _battle_scene = packed.instantiate()
    _battle_scene.name = "BattleScene"
    # The launch request travels to the scene as a meta. The scene
    # does not decide whether the run is new or resumed: it hands the
    # request to the RunController, which does.
    _battle_scene.set_meta("launch_request", request)
    add_child(_battle_scene)
    _battle_scene.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)


func show_main_menu() -> void:
    _current_view = "main_menu"
    if _main_menu != null:
        _main_menu.visible = true
    if _battle_scene != null:
        _battle_scene.visible = false


func show_battle_scene(request: RunLaunchRequestScript) -> void:
    _current_view = "battle"
    if _main_menu != null:
        _main_menu.visible = false
    if _battle_scene == null:
        _build_battle_scene(request)
    elif _battle_scene != null:
        _battle_scene.visible = true
        if _battle_scene.has_method("apply_launch_request"):
            _battle_scene.apply_launch_request(request)


func show_main_menu_after_battle() -> void:
    # Game over / user pressed R - возврат в MainMenu.
    if _battle_scene != null:
        _battle_scene.visible = false
    if _main_menu != null:
        _main_menu.visible = true
        if _main_menu.has_method("refresh"):
            _main_menu.refresh()
    _current_view = "main_menu"


func get_current_view() -> String:
    return _current_view


func get_battle_scene() -> Control:
    return _battle_scene


func get_main_menu() -> Control:
    return _main_menu


## A0.2.4: the startup recovery.
##
## The recovery settles the unfinished transactions BEFORE the menu
## reads the profile. The injection is EXPLICIT: the menu never
## reaches for the production storage by itself, so a headless test
## that builds the menu on its own cannot touch the production saves.
func _theRecoveryCall() -> Dictionary:
    return SaveServiceScript.recover_pending_transactions()
