class_name SaveService extends RefCounted
## Удобные обёртки над SaveManager для meta и runs.
##
## Хранит пути в одном месте — чтобы не дублировать строки в callers.
##
## Phase 1 / T3C adds the v4 persistence façade (`save_run_v4` /
## `load_run_v4`) that hands a v4 DTO to the hardened
## `RunSaveRepository`. The legacy Resource-based APIs
## (`save_run` / `load_run`) stay in place until T3D switches
## `RunController` over to the v4 pipeline.

const RunSaveRepositoryScript = preload(
	"res://core/save/run_save_repository.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")


# --------------------------------------------------------------------
# Legacy Resource APIs (kept until T3D)
# --------------------------------------------------------------------


static func save_meta(profile: MetaProfile) -> bool:
	if profile == null:
		return false
	# A0.1 / D1: the profile is written through the ATOMIC store --
	# temp -> verify -> commit-old -> swap -> verify -> cleanup. The
	# baseline wrote it directly with `ResourceSaver.save()`, so a
	# crash during the write truncated the file and the loader then
	# silently replaced the player's progress with a default profile.
	return _meta_store().save_meta(profile)


static func load_meta() -> MetaProfile:
	# A0.1 / D1: the load goes through the atomic store, so an
	# interrupted write is RECOVERED instead of silently reset.
	#
	# The three outcomes must not be confused:
	#
	#   the file never existed -> a NEW default profile (the first run)
	#   the file is valid        -> the profile
	#   the file is DAMAGED      -> the store returns null; the caller
	#                              must know, because the data is still
	#                              on the disk and a default profile
	#                              would DESTROY it.
	#
	# `load_meta_result()` carries the distinction; `load_meta()`
	# keeps its historical signature.
	var theResult: Dictionary = load_meta_result()
	if bool(theResult["ok"]):
		var theProfile: Variant = theResult["profile"]
		if theProfile is MetaProfile:
			return theProfile
	# A damaged profile: the default is NOT written back, so the
	# player's data survives for a manual repair.
	GameLog.error("save", "the meta profile could not be loaded",
		{"reason": str(theResult["reason"])})
	return MetaProfile.new()


## The structured result of a meta load.
##
##   ok       -> the profile was loaded (or never existed)
##   profile  -> the MetaProfile, when ok
##   existed  -> whether a profile FILE was on the disk
##   reason   -> why the load failed, when it did
static func load_meta_result() -> Dictionary:
	var theStore: Object = _meta_store()
	var theProfile: Variant = theStore.load_meta()
	if theProfile is MetaProfile:
		# A0.1: the store tells whether a FILE was on the disk, so
		# "the first run" is distinguishable from "the profile was
		# read".
		return {
			"ok": true,
			"profile": theProfile,
			"existed": bool(theStore.get("last_load_existed")),
			"reason": "",
		}
	# The store returns null only when the file EXISTED and could not
	# be recovered.
	return {
		"ok": false,
		"profile": null,
		"existed": true,
		"reason": str(theStore.get("last_error")),
	}


## The atomic meta store over the production directory.
##
## A0.1: the test seam. A test points the service at a store over an
## ISOLATED directory, so the production path (`save_meta` /
## `load_meta`) is exercised without touching the real saves. It is
## null in production.
static var _meta_store_override: Object = null


## The store the service writes through.
static func _meta_store() -> Object:
	if _meta_store_override != null:
		return _meta_store_override
	return MetaStoreScript.new(SaveSvc.SAVE_DIR)


## A0.1: the test seam. A test points the service at a store over an
## isolated directory; `null` restores the production store.
static func set_meta_store_for_test(theStore: Object) -> void:
	_meta_store_override = theStore


static func save_run(run: RunState) -> bool:
	if run == null:
		return false
	# A0.2.2: the override is honoured here too. The v1 façade writes
	# through the legacy `SaveSvc` path, so a test that redirects the
	# runs tree would otherwise write into the production one.
	if _repository_override != null:
		return SaveSvc.save_resource(run,
			_repository_override.run_path(run.seed))
	return SaveSvc.save_resource(run, SaveSvc.run_path(run.seed))


static func load_run(seed_value: int) -> RunState:
	var thePath: String = SaveSvc.run_path(seed_value)
	if _repository_override != null:
		thePath = _repository_override.run_path(seed_value)
	var res: Resource = SaveSvc.load_resource(thePath)
	if res == null:
		return null
	if res is RunState:
		return res
	return null



# --------------------------------------------------------------------
# Phase 1 / T3C — v4 persistence façade
# --------------------------------------------------------------------
#
# SaveService does NOT know about RunDomainState / RunUnit /
# RunItem. The mapper (RunStateV4Mapper) owns the boundary
# between the live domain and the v4 DTO; this façade owns only
# the persistence DTO shape and the call into RunSaveRepository.
#
# Returned objects are SaveLoadResult RefCounted instances. They
# preserve the typed status and diagnostics the hardened
# repository already produces. The façade NEVER collapses the
# result to a bool.

## Produces a fresh `RunSaveRepository` pointing at the default
## `SaveSvc.RUNS_DIR`. Used by the production `save_run_v4` /
## `load_run_v4` paths. Tests should NOT call this; they should
## pass their own repository into the `_with_repository` seam.
## A0.2.2: the repository override for the tests.
##
## The production path builds its repository over `SaveSvc.RUNS_DIR` --
## the REAL `user://saves/runs`. A test that exercises the production
## path (the service's own load/save/delete) would write into the
## developer's save tree and leave the files behind.
##
## The override points the service at a temporary directory instead. It
## is the SAME seam idea as `set_meta_store_for_test`: the test injects
## the storage, the production path stays intact.
static var _repository_override: RefCounted = null


## Points the service at a repository over the given directory.
##
## The argument is a DIRECTORY (e.g. "user://my_test_tree/runs/"), not
## a repository instance: the test injects the STORAGE, and the
## repository -- with its whole commit protocol -- stays the
## production one.
static func set_runs_dir_for_test(theDir: String) -> void:
	if theDir == "":
		_repository_override = null
		return
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(theDir))
	_repository_override = RunSaveRepositoryScript.new(theDir)


## Clears the runs-directory override.
static func clear_runs_dir_for_test() -> void:
	_repository_override = null


static func _run_repository() -> RefCounted:
	if _repository_override != null:
		return _repository_override
	return RunSaveRepositoryScript.new(SaveSvc.RUNS_DIR)


## Saves a v4 DTO for `seed_value` through a fresh
## `RunSaveRepository`. The DTO shape must be valid v4; the
## repository validates it. Returns a `SaveLoadResult`.
static func save_run_v4(seed_value: int, dto: Dictionary) -> RefCounted:
	return _save_run_v4_with_repository(seed_value, dto, _run_repository())


## Loads a v4 DTO (or migrates legacy v1) for `seed_value`
## through a fresh `RunSaveRepository`. Returns a
## `SaveLoadResult` whose `data` is the canonical v4 DTO when the
## status is `OK`.
static func load_run_v4(seed_value: int) -> RefCounted:
	return _load_run_v4_with_repository(seed_value, _run_repository())


## Saves a canonical v5 checkpoint DTO for `seed_value`.
##
## The repository handles the atomic write, the temp verification, the
## commit swap and the post-commit validation — the v5 path reuses the
## SAME hardened mechanism as the v4 path.
static func save_run_v5(seed_value: int, dto: Dictionary) -> RefCounted:
	return _save_run_v5_with_repository(seed_value, dto, _run_repository())


## Loads a canonical v5 checkpoint DTO for `seed_value`.
##
## A file written as v4 is returned as its v4 DTO: the migration to v5
## is a checkpoint-layer decision, made by the caller that knows the
## runtime state. The repository never invents checkpoint data.
static func load_run_v5(seed_value: int) -> RefCounted:
	return _load_run_v5_with_repository(seed_value, _run_repository())


## Test-only seam, mirroring the v4 ones.
static func _save_run_v5_with_repository(
		seed_value: int, dto: Dictionary,
		repository: RefCounted) -> RefCounted:
	return repository.save_run_v5(seed_value, dto)


static func _load_run_v5_with_repository(
		seed_value: int,
		repository: RefCounted) -> RefCounted:
	return repository.load_run(seed_value)


## Test-only seam. Production must use `save_run_v4` /
## `load_run_v4`. Tests pass a repository pointing at an isolated
## temp directory so they do not touch `user://saves/runs`.
static func _save_run_v4_with_repository(
		seed_value: int, dto: Dictionary,
		repository: RefCounted) -> RefCounted:
	return repository.save_run(seed_value, dto)


static func _load_run_v4_with_repository(
		seed_value: int,
		repository: RefCounted) -> RefCounted:
	return repository.load_run(seed_value)


# === S3.3: Save/Load в середине рана ===

## Проверяет, существует ли файл сохранения для этого seed.
static func has_run(seed_value: int) -> bool:
	if seed_value == 0:
		return false
	# A0.2.2: the override is honoured here too, so a test that
	# redirects the runs tree sees ITS OWN tree and not the
	# production one.
	if _repository_override != null:
		return _repository_override.has_run(seed_value)
	return FileAccess.file_exists(SaveSvc.run_path(seed_value))


## Удаляет файл сохранения. Возвращает true если файл был удалён.
## Removes the run file of a finished run through a repository.
##
## The production call goes through the production repository; a test
## injects one over a temporary directory.
static func _delete_run_with_repository(seed_value: int, repository: Object) -> bool:
	if repository == null:
		return false
	return bool(repository.delete_run(seed_value))


## Removes the whole slot of a finished run.
##
## A0.2.2 / D4: this delegates to the repository, like every other
## operation of the service. The previous implementation removed ONLY
## the target file, so the `.commit-old` stayed behind and the
## repository's own recovery path ("target missing + valid commit-old
## -> restore") RESURRECTED the deleted slot on the next load.
##
## The one mechanism means the production path and the test path are
## the same code: a test can no longer pass while the production
## behaves differently.
static func delete_run(seed_value: int) -> bool:
	if seed_value == 0:
		return false
	return _run_repository().delete_run(seed_value)


## Возвращает seed активного рана из MetaProfile (0 если нет).
static func get_current_run_seed(profile: MetaProfile) -> int:
	if profile == null:
		return 0
	return profile.current_run_seed


## Проверяет, есть ли активный ран и существует ли файл для него.
## Используется UI для кнопки "Continue".
static func has_active_run(profile: MetaProfile) -> bool:
	if profile == null or profile.current_run_seed == 0:
		return false
	return has_run(profile.current_run_seed)


## S3.3: список всех сохранённых ранов (по seed). Используется для UI browse.
## Возвращает Array[int] — seed'ы найденных run_<N>.tres файлов.
static func list_runs() -> Array[int]:
	# R-07: the parser of the `run_<seed>.tres` format lives in ONE
	# place -- the repository owns the FILE FORMAT and this service
	# owns the PATHS. The service already preloads the repository, so
	# the dependency points this way and the two parsers cannot
	# drift.
	if _repository_override != null:
		return _repository_override.list_saved_seeds()
	return RunSaveRepositoryScript.list_saved_seeds_in(SaveSvc.RUNS_DIR)