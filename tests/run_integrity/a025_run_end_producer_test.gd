extends SceneTree
## A0.2.5 (Stage 02.2-A): THE PREPARATION of the run-end transaction.
##
## Stage 02.2-A proves the PREPARATION side of the producer:
##
##   - the rewards are computed on an INDEPENDENT copy of the
##     MetaProfile: the published profile is never mutated, and the
##     copy shares no mutable array with its source;
##   - the unlock is drawn ONCE, and ONLY on a victory: a defeat
##     grants no unlock and spends no RNG at all;
##   - the target is ABSOLUTE and carries all five end_run fields;
##   - the transaction id follows the project contract, is stable and
##     distinguishes two run instances of one seed;
##   - the terminal DTO is built by the canonical v5 mapper, stamped
##     with run_status="finished" and the pending transaction, and it
##     passes BOTH validators;
##   - the preparation writes NOTHING to the disk.
##
## The scenarios of the PREPARATION:
##   P01 -- a victory with an available unlock;
##   P02 -- a defeat: no unlock and no RNG;
##   P03 -- every unit is already unlocked: no fictitious unlock;
##   P04 -- the upper bound of soul_currency;
##   P05 -- the source profile is unchanged;
##   P06 -- no shared mutable arrays;
##   P07 -- the terminal DTO passes both validators;
##   P08 -- the disk round-trip keeps the whole pending transaction;
##   P09 -- the saved RNG snapshot is the post-reward state;
##   P10 -- the reuse of the prepared data spends no RNG;
##   P11 -- the prepared txn_id and target are stable;
##   P12 -- one seed, two instance ids, two transactions.
##
## A0.2.5 (Stage 02.2-B): the EXECUTION of the prepared operation.
##
## The execution lands the PREPARED transaction in the order the
## durability requires: the durable terminal checkpoint with its
## pending transaction, the coherent read of the ACTUAL MetaProfile,
## the atomic meta commit, and the verified cleanup.
##
## The stage is decided by the DURABLE state and not by a memory flag:
## a retry repeats the part that did not land and NOTHING else. The
## producer never draws here and never mints an id here: the prepared
## transaction is FROZEN, and a retry writes the very same bytes.
##
## The scenarios of the EXECUTION:
##   P13 -- the terminal checkpoint FAILS to land, and the retry lands
##          the SAME prepared operation: no new RNG draw, no new id;
##   P14 -- the meta commit FAILS, and the retry applies ONLY the
##          missing commit: no new checkpoint, exactly one payment;
##   P15 -- the verified cleanup FAILS, and the retry repeats ONLY the
##          cleanup: the payment stays, the rewards are not credited a
##          second time;
##   P16 -- the six facts land in ONE profile: the absolute rewards,
##          the unlocks, the marker, the receipt, the completion proof
##          and the cleared pointer of the finished run;
##   P17 -- the frozen data survives the caller: the prepared
##          transaction is not recomputed, and a defeat grants nothing;
##   P18 -- the repeat after the full success is a no-op that confirms
##          the durable proofs, and a missing proof cannot recreate the
##          slot;
##   P19 -- the foreign content of the slot survives: another pending,
##          another target and another run instance of the same seed;
##   P20 -- an unreadable durable state is refused, not taken for an
##          absent one, and the retry reuses the pending checkpoint;
##   P21 -- the payment evidence is checked: the receipt, its digest,
##          its duplicates, the completion proof and the marker;
##   P22 -- the pointer of another run survives the commit, and the
##          commit is built from the read AFTER the checkpoint.
##
## Everything happens in ISOLATED directories. The production saves are
## never touched.

const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")
const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const RunEndStorageScript = preload("res://core/save/run_end_storage.gd")
const RunEndProducerScript = preload("res://core/progression/run_end_producer.gd")
const RunDomainStateScript = preload("res://core/progression/run_domain_state.gd")
const SaveSchemaV5Script = preload("res://core/save/save_schema_v5.gd")
const RunDomainSemanticValidatorScript = preload(
	"res://core/save/run_domain_semantic_validator.gd")
const RunTransactionOrderScript = preload("res://core/save/run_transaction_order.gd")
const RngServiceScript = preload("res://core/utils/rng_service.gd")
const UnitsMetaScript = preload("res://core/data/units_meta.gd")

const ISOLATED_DIR: String = "user://run_integrity_a025_run_end_producer/"

## The kind of the transaction under test.
const THE_KIND: String = "end_run"

var _passed: int = 0
var _failed: int = 0


func _init() -> void:
	await _run()
	# The summary is printed BEFORE the exit: the exit contract requires
	# the `else:` to sit IMMEDIATELY before the `quit(0)`, so nothing may
	# come between them. The two texts are unchanged.
	var theSummary: String = "=== %d passed, 0 failed ===" % _passed
	if _failed > 0:
		theSummary = "=== %d passed, %d FAILED ===" % [_passed, _failed]
	print(theSummary)
	if _failed > 0:
		quit(1)
	else:
		quit(0)


func _run() -> void:
	await _test_P01_a_victory_with_an_unlock()
	await _test_P02_a_defeat()
	await _test_P03_everything_is_unlocked()
	await _test_P04_the_soul_currency_bound()
	await _test_P05_the_source_profile_is_unchanged()
	await _test_P06_no_shared_mutable_arrays()
	await _test_P07_the_terminal_dto_passes_the_validators()
	await _test_P08_the_disk_round_trip()
	await _test_P09_the_rng_snapshot()
	await _test_P10_the_reuse_spends_no_rng()
	await _test_P11_the_prepared_transaction_is_stable()
	await _test_P12_one_seed_two_instances()
	_test_P13_checkpoint_failure()
	_test_P14_meta_failure()
	_test_P15_cleanup_failure()
	_test_P16_atomic_rewards()
	_test_P17_frozen_inputs()
	_test_P18_paid_noop()
	_test_P19_foreign_slots()
	_test_P20_unreadable_data()
	_test_P21_payment_evidence()
	_test_P22_other_pointer()


# -----------------------------------------------------------------------------
# The helpers
# -----------------------------------------------------------------------------

## The check of one assertion. A failure is REPORTED, never raised: the
## suite runs every scenario, so one defect does not hide the others.
func _check(theCondition: bool, theLabel: String, theDetail: String = "") -> void:
	if theCondition:
		_passed += 1
	else:
		_failed += 1
		print("FAIL: %s%s" % [theLabel,
			"" if theDetail == "" else " -- %s" % theDetail])


## A FRESH isolated directory. The old content is removed, so a rerun of
## the suite starts from the same state.
func _theFreshDir(theName: String) -> String:
	var theDir: String = ISOLATED_DIR + theName
	_theRemoveTree(theDir)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(theDir))
	return theDir


## Removes a directory and everything under it.
func _theRemoveTree(thePath: String) -> void:
	var theDir: DirAccess = DirAccess.open(thePath)
	if theDir == null:
		return
	theDir.list_dir_begin()
	var theName: String = theDir.get_next()
	while theName != "":
		if theName != "." and theName != "..":
			var theFull: String = thePath.path_join(theName)
			if DirAccess.dir_exists_absolute(theFull):
				_theRemoveTree(theFull)
			else:
				DirAccess.remove_absolute(theFull)
		theName = theDir.get_next()
	theDir.list_dir_end()
	DirAccess.remove_absolute(thePath)


## The number of files in a directory (0 when it does not exist).
func _theFileCount(thePath: String) -> int:
	var theCount: int = 0
	var theDir: DirAccess = DirAccess.open(thePath)
	if theDir == null:
		return 0
	theDir.list_dir_begin()
	var theName: String = theDir.get_next()
	while theName != "":
		if theName != "." and theName != "..":
			theCount += 1
		theName = theDir.get_next()
	theDir.list_dir_end()
	return theCount


## A meta profile with the given counters and unlocked units.
func _theProfile(theTotalRuns: int, theTotalWins: int, theSoul: int,
		theBestRound: int, theUnits: Array) -> Object:
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.total_runs = theTotalRuns
	theProfile.total_wins = theTotalWins
	theProfile.soul_currency = theSoul
	theProfile.best_round = theBestRound
	theProfile.current_run_seed = 4242
	theProfile.run_instance_seq = 3
	var theList: Array[StringName] = [] as Array[StringName]
	for theUnit in theUnits:
		theList.append(StringName(str(theUnit)))
	theProfile.unlocked_units = theList
	return theProfile


## The live state of one run.
func _theState(theSeed: int, theRound: int, theInstance: String) -> Object:
	var theState = RunDomainStateScript.new()
	theState.seed = theSeed
	theState.round_index = theRound
	theState.run_instance_id = theInstance
	theState.gold = 10
	return theState


## The pieces of the checkpoint, as the mapper receives them.
func _theCheckpoint(thePhase: String = "prep") -> Dictionary:
	return {
		"wire_phase": thePhase,
		"unit_shop": {} as Dictionary,
		"merchant": {} as Dictionary,
		"map": {} as Dictionary,
		"reward": {} as Dictionary,
	}


## The producer over ISOLATED storage. The storage carries the
## repository and the MetaStore together, so the durable proof of the
## later stages is read from the very store the commit was written to.
func _theProducer(theName: String) -> Dictionary:
	var theRuns: String = _theFreshDir(theName + "_runs")
	var theMeta: String = _theFreshDir(theName + "_meta")
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRuns)
	var theStore: Object = MetaStoreScript.new(theMeta)
	var theStorage: Object = RunEndStorageScript.new(theRepository, theStore)
	return {
		"producer": RunEndProducerScript.new(theStorage),
		"runs_dir": theRuns,
		"meta_dir": theMeta,
	}


## Every field of a profile, as plain data: the comparison must not
## depend on the identity of a container.
func _theProfileFields(theProfile: Object) -> Dictionary:
	var theUnits: Array = []
	for theUnit in theProfile.unlocked_units:
		theUnits.append(str(theUnit))
	var theEnemies: Array = []
	for theEnemy in theProfile.unlocked_enemies:
		theEnemies.append(str(theEnemy))
	var theReceipts: Array = []
	for theReceipt in theProfile.applied_meta_receipts:
		theReceipts.append(JSON.stringify(theReceipt))
	var theCompleted: Array = []
	for theInstance in theProfile.completed_run_instance_ids:
		theCompleted.append(str(theInstance))
	return {
		"version": int(theProfile.version),
		"unlocked_units": theUnits,
		"unlocked_enemies": theEnemies,
		"total_runs": int(theProfile.total_runs),
		"total_wins": int(theProfile.total_wins),
		"best_round": int(theProfile.best_round),
		"total_units_killed": int(theProfile.total_units_killed),
		"soul_currency": int(theProfile.soul_currency),
		"current_run_seed": int(theProfile.current_run_seed),
		"run_instance_seq": int(theProfile.run_instance_seq),
		"applied_meta_txn_id": str(theProfile.applied_meta_txn_id),
		"last_run_instance_id": str(theProfile.last_run_instance_id),
		"applied_meta_receipts": theReceipts,
		"completed_run_instance_ids": theCompleted,
		"battle_speed": float(theProfile.battle_speed),
		"show_damage_numbers": bool(theProfile.show_damage_numbers),
	}


## The prepared operation of a successful preparation.
func _thePrepared(theResult: Dictionary) -> Dictionary:
	return theResult.get("prepared", {}) as Dictionary


## The detail of a repository result: the text of its first diagnostic.
func _theDetail(theResult: RefCounted) -> String:
	if theResult == null:
		return ""
	var theDiagnostics: Array = theResult.diagnostics
	if theDiagnostics.is_empty():
		return ""
	var theFirst: Object = theDiagnostics[0]
	return str(theFirst.detail)


# -----------------------------------------------------------------------------
# P01 -- a victory with an available unlock
# -----------------------------------------------------------------------------

func _test_P01_a_victory_with_an_unlock() -> void:
	print("[P01] a victory with an unlock")
	RngServiceScript.seed_run(70001)
	var theProfile: Object = _theProfile(3, 1, 50, 2, [&"warrior", &"archer"])
	var theState: Object = _theState(111, 3, "111:1")
	var theSetup: Dictionary = _theProducer("p01")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P01] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	_check(thePrepared.get("won", false) == true,
		"[P01] the prepared operation records the victory")
	_check(int(thePrepared.get("seed", 0)) == 111,
		"[P01] the prepared operation carries the seed")
	_check(str(thePrepared.get("run_instance_id", "")) == "111:1",
		"[P01] the prepared operation carries the run instance")
	_check(str(thePrepared.get("kind", "")) == THE_KIND,
		"[P01] the prepared operation carries the kind")
	var theGranted: Array = thePrepared.get("unlocked", []) as Array
	_check(theGranted.size() == 1,
		"[P01] exactly one unlock was granted",
		"the granted: %s" % str(theGranted))
	if theGranted.size() == 1:
		var theId: String = str(theGranted[0])
		_check(theId != "", "[P01] the granted unit has a name")
		_check(UnitsMetaScript.all_ids().has(StringName(theId)),
			"[P01] the granted unit is a real unit",
			"the granted: %s" % theId)
		_check(not (theId in ["warrior", "archer"]),
			"[P01] the granted unit was not unlocked before")
	var theTarget: Dictionary = thePrepared.get("target", {}) as Dictionary
	_check(int(theTarget.get("total_runs", 0)) == 4,
		"[P01] the target counts the run")
	_check(int(theTarget.get("total_wins", 0)) == 2,
		"[P01] the target counts the win")
	_check(int(theTarget.get("best_round", 0)) == 3,
		"[P01] the target carries the best round")
	if theGranted.size() == 1:
		_check((theTarget.get("unlocked_units", []) as Array).has(str(theGranted[0])),
			"[P01] the target carries the granted unlock")
	# The preparation writes NOTHING.
	_check(_theFileCount(str(theSetup.get("runs_dir", ""))) == 0,
		"[P01] the preparation wrote no checkpoint")
	_check(_theFileCount(str(theSetup.get("meta_dir", ""))) == 0,
		"[P01] the preparation wrote no profile")


# -----------------------------------------------------------------------------
# P02 -- a defeat: no unlock and no RNG
# -----------------------------------------------------------------------------

func _test_P02_a_defeat() -> void:
	print("[P02] a defeat")
	RngServiceScript.seed_run(70002)
	var theBefore: int = RngServiceScript.get_draw_count()
	var theProfile: Object = _theProfile(5, 2, 10, 1, [&"warrior"])
	var theState: Object = _theState(222, 5, "222:1")
	var theSetup: Dictionary = _theProducer("p02")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		false, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P02] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	_check((thePrepared.get("unlocked", []) as Array).is_empty(),
		"[P02] a defeat grants no unlock",
		"the granted: %s" % str(thePrepared.get("unlocked", [])))
	var theTarget: Dictionary = thePrepared.get("target", {}) as Dictionary
	_check((theTarget.get("unlocked_units", []) as Array).is_empty(),
		"[P02] the target carries no unlock")
	_check(int(theTarget.get("total_wins", -1)) == 2,
		"[P02] the target does not count a win")
	_check(int(theTarget.get("total_runs", 0)) == 6,
		"[P02] the target counts the run")
	_check(int(theTarget.get("soul_currency", 0)) == 15,
		"[P02] the target counts the souls of the round")
	var theAfter: int = RngServiceScript.get_draw_count()
	_check(theAfter == theBefore,
		"[P02] a defeat spent no RNG on the unlock",
		"the draws: %d -> %d" % [theBefore, theAfter])


# -----------------------------------------------------------------------------
# P03 -- every unit is already unlocked: no fictitious unlock
# -----------------------------------------------------------------------------

func _test_P03_everything_is_unlocked() -> void:
	print("[P03] everything is unlocked")
	RngServiceScript.seed_run(70003)
	var theAll: Array = []
	for theId in UnitsMetaScript.all_ids():
		theAll.append(str(theId))
	var theProfile: Object = _theProfile(1, 1, 0, 1, theAll)
	var theState: Object = _theState(333, 4, "333:1")
	var theSetup: Dictionary = _theProducer("p03")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P03] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	_check((thePrepared.get("unlocked", []) as Array).is_empty(),
		"[P03] there is no fictitious unlock",
		"the granted: %s" % str(thePrepared.get("unlocked", [])))
	var theTarget: Dictionary = thePrepared.get("target", {}) as Dictionary
	_check((theTarget.get("unlocked_units", []) as Array).is_empty(),
		"[P03] the target carries no unlock")
	_check(int(theTarget.get("total_wins", 0)) == 2,
		"[P03] the win is still counted")
	_check(int(theTarget.get("total_runs", 0)) == 2,
		"[P03] the run is still counted")


# -----------------------------------------------------------------------------
# P04 -- the upper bound of soul_currency
# -----------------------------------------------------------------------------

func _test_P04_the_soul_currency_bound() -> void:
	print("[P04] the soul currency bound")
	RngServiceScript.seed_run(70004)
	var theProfile: Object = _theProfile(1, 0, 99990, 1, [&"warrior"])
	var theState: Object = _theState(444, 20, "444:1")
	var theSetup: Dictionary = _theProducer("p04")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		false, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P04] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var theTarget: Dictionary = _thePrepared(theResult).get(
		"target", {}) as Dictionary
	_check(int(theTarget.get("soul_currency", 0)) == 99999,
		"[P04] the souls are capped at the balance bound",
		"the souls: %d" % int(theTarget.get("soul_currency", 0)))
	_check(int(theProfile.soul_currency) == 99990,
		"[P04] the source profile keeps its souls")


# -----------------------------------------------------------------------------
# P05 -- the source profile is unchanged
# -----------------------------------------------------------------------------

func _test_P05_the_source_profile_is_unchanged() -> void:
	print("[P05] the source profile")
	RngServiceScript.seed_run(70005)
	var theProfile: Object = _theProfile(7, 3, 123, 4, [&"warrior", &"archer"])
	var theBefore: String = JSON.stringify(_theProfileFields(theProfile))
	var theState: Object = _theState(555, 6, "555:1")
	var theSetup: Dictionary = _theProducer("p05")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P05] the preparation succeeded",
		str(theResult.get("reason", "")))
	var theAfter: String = JSON.stringify(_theProfileFields(theProfile))
	_check(theBefore == theAfter,
		"[P05] the source profile is unchanged",
		"before: %s / after: %s" % [theBefore, theAfter])


# -----------------------------------------------------------------------------
# P06 -- no shared mutable arrays
# -----------------------------------------------------------------------------

func _test_P06_no_shared_mutable_arrays() -> void:
	print("[P06] no shared mutable arrays")
	RngServiceScript.seed_run(70006)
	var theProfile: Object = _theProfile(2, 1, 40, 1, [&"warrior"])
	var theState: Object = _theState(666, 2, "666:1")
	var theSetup: Dictionary = _theProducer("p06")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P06] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	var theTarget: Dictionary = thePrepared.get("target", {}) as Dictionary
	var theDto: Dictionary = thePrepared.get("dto", {}) as Dictionary
	# The SOURCE array is mutated AFTER the preparation: the prepared
	# data must not move with it.
	var theUnits: Array[StringName] = theProfile.unlocked_units
	theUnits.append(&"sentinel")
	_check(not ((theTarget.get("unlocked_units", []) as Array) as Array).has("sentinel"),
		"[P06] the target does not share the profile's unlock array")
	_check((theProfile.unlocked_units as Array).has(&"sentinel"),
		"[P06] the profile's own array is still its own")
	_check(((theDto.get("units", []) as Array) as Array).size() == theState.units.size(),
		"[P06] the DTO carries the state's own unit count")
	# The aliasing that matters: the granted unit must be in the COPY
	# only. A copy that shared the profile's array would have granted
	# the unit INTO the published profile.
	var theGranted: Array = thePrepared.get("unlocked", []) as Array
	if theGranted.size() == 1:
		_check(not (theProfile.unlocked_units as Array).has(
				StringName(str(theGranted[0]))),
			"[P06] the granted unit did not reach the published profile",
			"the granted: %s" % str(theGranted[0]))


# -----------------------------------------------------------------------------
# P07 -- the terminal DTO passes both validators
# -----------------------------------------------------------------------------

func _test_P07_the_terminal_dto_passes_the_validators() -> void:
	print("[P07] the terminal DTO")
	RngServiceScript.seed_run(70007)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(777, 2, "777:1")
	var theSetup: Dictionary = _theProducer("p07")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P07] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	var theDto: Dictionary = thePrepared.get("dto", {}) as Dictionary
	_check(not theDto.is_empty(), "[P07] the terminal DTO was built")
	var theShape: Dictionary = SaveSchemaV5Script.validate_shape(theDto)
	_check(bool(theShape.get("success", false)),
		"[P07] the terminal DTO passes the shape validation",
		"the diagnostics: %s" % str(theShape.get("diagnostics", [])))
	var theSemantic: Dictionary = RunDomainSemanticValidatorScript.validate(theDto)
	_check(bool(theSemantic.get("success", false)),
		"[P07] the terminal DTO passes the semantic validation",
		"the diagnostics: %s" % str(theSemantic.get("diagnostics", [])))
	_check(str(theDto.get("run_status", "")) == "finished",
		"[P07] the DTO is terminal",
		"the status: %s" % str(theDto.get("run_status", "")))
	_check(str(theDto.get("phase", "")) in SaveSchemaV5Script.RESUMABLE_PHASES,
		"[P07] the DTO keeps a resumable wire phase",
		"the phase: %s" % str(theDto.get("phase", "")))
	var thePending: Dictionary = theDto.get("pending_txn", {}) as Dictionary
	_check(thePending.size() == 3,
		"[P07] the pending transaction carries exactly three keys",
		"the pending: %s" % str(thePending.keys()))
	_check(thePending.has("txn_id") and thePending.has("kind")
			and thePending.has("target"),
		"[P07] the pending transaction carries the closed key set")
	_check(str(thePending.get("txn_id", "")) == str(thePrepared.get("txn_id", "")),
		"[P07] the pending transaction names the prepared transaction")
	_check(str(thePending.get("kind", "")) == THE_KIND,
		"[P07] the pending transaction is an end_run")
	_check(JSON.stringify(thePending.get("target", {}))
			== JSON.stringify(thePrepared.get("target", {})),
		"[P07] the pending transaction carries the prepared target")


# -----------------------------------------------------------------------------
# P08 -- the disk round-trip keeps the whole pending transaction
# -----------------------------------------------------------------------------

func _test_P08_the_disk_round_trip() -> void:
	print("[P08] the disk round-trip")
	RngServiceScript.seed_run(70008)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(888, 3, "888:1")
	var theSetup: Dictionary = _theProducer("p08")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P08] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	var theDto: Dictionary = thePrepared.get("dto", {}) as Dictionary
	var theSeed: int = int(thePrepared.get("seed", 0))
	# The repository is the ONLY writer here: the isolated one, over
	# the isolated runs directory.
	var theRuns: String = _theFreshDir("p08_slot")
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRuns)
	var theWritten: RefCounted = theRepository.save_run_v5(theSeed, theDto)
	_check(not theWritten.is_error(),
		"[P08] the terminal checkpoint was written",
		"the detail: %s" % _theDetail(theWritten))
	# The read-back goes through the repository's OWN slot probe: it is
	# the same normalisation the recovery reads the slot with.
	var theSlot: Dictionary = theRepository.slot_state(theSeed)
	_check(bool(theSlot.get("ok", false)),
		"[P08] the terminal checkpoint was read back",
		"the error: %s" % str(theSlot.get("error", "")))
	if not bool(theSlot.get("ok", false)):
		return
	var theBack: Dictionary = theSlot.get("dto", {}) as Dictionary
	_check(str(theBack.get("run_status", "")) == "finished",
		"[P08] the terminal status survived the round-trip",
		"the status: %s" % str(theBack.get("run_status", "")))
	var thePending: Dictionary = theSlot.get("pending", {}) as Dictionary
	_check(str(thePending.get("txn_id", "")) == str(thePrepared.get("txn_id", "")),
		"[P08] the pending txn_id survived the round-trip")
	_check(str(thePending.get("kind", "")) == THE_KIND,
		"[P08] the pending kind survived the round-trip")
	var theTarget: Dictionary = thePending.get("target", {}) as Dictionary
	var theWanted: Dictionary = thePrepared.get("target", {}) as Dictionary
	for theKey in SaveSchemaV5Script.PENDING_TXN_TARGET_KEYS:
		if theKey == "unlocked_units":
			_check((theTarget.get("unlocked_units", []) as Array).size()
					== (theWanted.get("unlocked_units", []) as Array).size(),
				"[P08] the target's unlock list survived the round-trip")
		else:
			_check(int(theTarget.get(theKey, -1)) == int(theWanted.get(theKey, -2)),
				"[P08] the target's %s survived the round-trip" % theKey,
				"the disk: %s / the prepared: %s"
					% [str(theTarget.get(theKey, "")), str(theWanted.get(theKey, ""))])


# -----------------------------------------------------------------------------
# P09 -- the saved RNG snapshot is the post-reward state
# -----------------------------------------------------------------------------

func _test_P09_the_rng_snapshot() -> void:
	print("[P09] the RNG snapshot")
	RngServiceScript.seed_run(70009)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(999, 3, "999:1")
	var theSetup: Dictionary = _theProducer("p09")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P09] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	var theRng: Dictionary = thePrepared.get("rng", {}) as Dictionary
	var theLive: Dictionary = RngServiceScript.snapshot()
	_check(int(theRng.get("seed", -1)) == int(theLive.get("seed", -2)),
		"[P09] the saved seed is the live seed")
	_check(int(theRng.get("state", -1)) == int(theLive.get("state", -2)),
		"[P09] the saved state is the live state",
		"the saved: %s / the live: %s"
			% [str(theRng.get("state", "")), str(theLive.get("state", ""))])
	_check(RngServiceScript.get_draw_count() > 0,
		"[P09] the victory spent RNG on the unlock")
	var theDtoRng: Dictionary = (thePrepared.get("dto", {}) as Dictionary).get(
		"rng", {}) as Dictionary
	_check(str(theDtoRng.get("state", "")) == SaveSchemaV5Script.encode_int64(
			int(theRng.get("state", 0))),
		"[P09] the checkpoint carries the RNG continuation of the draw")


# -----------------------------------------------------------------------------
# P10 -- the reuse of the prepared data spends no RNG
# -----------------------------------------------------------------------------

func _test_P10_the_reuse_spends_no_rng() -> void:
	print("[P10] the reuse")
	RngServiceScript.seed_run(70010)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(1010, 3, "1010:1")
	var theSetup: Dictionary = _theProducer("p10")
	var theProducer: Object = theSetup.get("producer")
	var theFirst: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theFirst.get("ok", false)),
		"[P10] the preparation succeeded",
		str(theFirst.get("reason", "")))
	var theAfterFirst: int = RngServiceScript.get_draw_count()
	var theSecond: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theSecond.get("ok", false)),
		"[P10] the repeat of the preparation is accepted",
		str(theSecond.get("reason", "")))
	var theAfterSecond: int = RngServiceScript.get_draw_count()
	_check(theAfterSecond == theAfterFirst,
		"[P10] the repeat spent no RNG",
		"the draws: %d -> %d" % [theAfterFirst, theAfterSecond])


# -----------------------------------------------------------------------------
# P11 -- the prepared txn_id and target are stable
# -----------------------------------------------------------------------------

func _test_P11_the_prepared_transaction_is_stable() -> void:
	print("[P11] the stability")
	RngServiceScript.seed_run(70011)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(1111, 3, "1111:1")
	var theSetup: Dictionary = _theProducer("p11")
	var theProducer: Object = theSetup.get("producer")
	var theFirst: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	var theSecond: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theSecond.get("ok", false)),
		"[P11] the repeat of the preparation is accepted",
		str(theSecond.get("reason", "")))
	var theOne: Dictionary = _thePrepared(theFirst)
	var theTwo: Dictionary = _thePrepared(theSecond)
	_check(str(theOne.get("txn_id", "")) == str(theTwo.get("txn_id", "")),
		"[P11] the prepared txn_id is stable",
		"the first: %s / the second: %s"
			% [str(theOne.get("txn_id", "")), str(theTwo.get("txn_id", ""))])
	_check(JSON.stringify(theOne.get("target", {}))
			== JSON.stringify(theTwo.get("target", {})),
		"[P11] the prepared target is stable")
	_check(JSON.stringify(theOne.get("unlocked", []))
			== JSON.stringify(theTwo.get("unlocked", [])),
		"[P11] the prepared unlock result is stable")


# -----------------------------------------------------------------------------
# P12 -- one seed, two instance ids, two transactions
# -----------------------------------------------------------------------------

func _test_P12_one_seed_two_instances() -> void:
	print("[P12] one seed, two instances")
	RngServiceScript.seed_run(70012)
	var theProfileA: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theStateA: Object = _theState(1212, 3, "1212:1")
	var theSetupA: Dictionary = _theProducer("p12_a")
	var theProducerA: Object = theSetupA.get("producer")
	var theFirst: Dictionary = theProducerA.prepare(
		true, theProfileA, theStateA, _theCheckpoint())
	_check(bool(theFirst.get("ok", false)),
		"[P12] the first preparation succeeded",
		str(theFirst.get("reason", "")))
	var theProfileB: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theStateB: Object = _theState(1212, 3, "1212:2")
	var theSetupB: Dictionary = _theProducer("p12_b")
	var theProducerB: Object = theSetupB.get("producer")
	var theSecond: Dictionary = theProducerB.prepare(
		true, theProfileB, theStateB, _theCheckpoint())
	_check(bool(theSecond.get("ok", false)),
		"[P12] the second preparation succeeded",
		str(theSecond.get("reason", "")))
	var theOne: Dictionary = _thePrepared(theFirst)
	var theTwo: Dictionary = _thePrepared(theSecond)
	_check(str(theOne.get("txn_id", "")) != str(theTwo.get("txn_id", "")),
		"[P12] two run instances of one seed have two transactions",
		"the first: %s / the second: %s"
			% [str(theOne.get("txn_id", "")), str(theTwo.get("txn_id", ""))])
	var theParsedA: Dictionary = RunTransactionOrderScript.parse(
		str(theOne.get("txn_id", "")))
	_check(bool(theParsedA.get("ok", false)),
		"[P12] the prepared transaction id is well formed",
		"the reason: %s" % str(theParsedA.get("reason", "")))
	_check(int(theParsedA.get("seed", 0)) == 1212,
		"[P12] the prepared transaction names the seed")
	_check(str(theParsedA.get("kind", "")) == THE_KIND,
		"[P12] the prepared transaction is an end_run")
	_check(RunTransactionOrderScript.belongs_to_run_instance(
			str(theOne.get("txn_id", "")), str(theOne.get("run_instance_id", ""))),
		"[P12] the prepared transaction belongs to its run instance")
	_check(not RunTransactionOrderScript.belongs_to_run_instance(
			str(theOne.get("txn_id", "")), str(theTwo.get("run_instance_id", ""))),
		"[P12] the transaction of one instance is not the other's")


# Stage 02.2-B. Both adapters forward to the real isolated filesystem.
const Recovery = preload("res://core/save/run_transaction_recovery.gd")
const FaultOps = preload("res://tests/save_repository/support/run_save_file_ops_fault.gd")
const Receipts = preload("res://core/save/run_transaction_receipt_reader.gd")


func _execution(number: int, victory: bool = true, gate: bool = false) -> Dictionary:
	var seed_value := 884000 + number
	var name := "exec_%d" % number
	var run_ops := FaultOps.new()
	var meta_ops := FaultOps.new()
	var repo := RunSaveRepositoryScript.new(_theFreshDir(name + "_runs/"), run_ops)
	var meta_dir := _theFreshDir(name + "_meta/")
	var store: MetaStoreScript = _GateStore.new(meta_dir) if gate else MetaStoreScript.new(meta_dir)
	store.ops = meta_ops
	var pair := RunEndStorageScript.new(repo, store)
	var producer := RunEndProducerScript.new(pair)
	var profile: Object = _theProfile(3, 1, 50, 2, [&"warrior", &"archer"])
	profile.current_run_seed = seed_value
	_check(pair.write_meta(profile), "[P%d] durable initial profile" % number)
	var live := _theState(seed_value, 3, "%d:3" % seed_value)
	RngServiceScript.seed_run(70001)
	var parts := _theCheckpoint()
	if number == 17:
		parts.map["visited"] = [1]
	var prepared_result := producer.prepare(victory, profile, live, parts)
	_check(prepared_result.ok, "[P%d] prepared" % number, str(prepared_result.get("reason")))
	return {
		"seed": seed_value, "producer": producer, "repo": repo, "store": store,
		"run_ops": run_ops, "meta_ops": meta_ops, "profile": profile,
		"parts": parts, "op": prepared_result.prepared, "path": repo.run_path(seed_value),
		"meta": store.meta_path(), "rng": RngServiceScript.snapshot_runtime(),
	}


func _expect_execution(f: Dictionary, state: String, ok: bool) -> Dictionary:
	var result: Dictionary = f.producer.execute()
	_check(result.get("state") == state and result.get("ok") == ok,
		"[%d] expected %s" % [f.seed, state], str(result.get("state")))
	_check(RngServiceScript.snapshot_runtime() == f.rng, "[%d] execution spent no RNG" % f.seed)
	return result


func _expect_unchanged(f: Dictionary, state: String) -> void:
	var checkpoint := FileAccess.get_sha256(f.path)
	var profile := FileAccess.get_sha256(f.meta)
	_check(checkpoint != "" and profile != "", "both fixtures exist")
	_expect_execution(f, state, false)
	_check(FileAccess.get_sha256(f.path) == checkpoint, "preserved checkpoint")
	_check(FileAccess.get_sha256(f.meta) == profile, "preserved profile")


func _test_P13_checkpoint_failure() -> void:
	var f := _execution(13)
	var active: Dictionary = f.op.dto.duplicate(true)
	active.pending_txn = {}
	active.run_status = "active"
	_check(not f.repo.save_run_v5(f.seed, active).is_error(), "[P13] active slot")
	f.run_ops.fail_methods[&"write_bytes_and_flush"] = true
	_expect_unchanged(f, "checkpoint_failed")
	f.run_ops.fail_methods.clear()
	_expect_execution(f, "applied", true)
	_check(f.repo.get_save_count() == 2 and not f.repo.slot_is_occupied(f.seed),
		"[P13] one active and one terminal checkpoint")
	_check(f.store.load_meta().total_runs == 4, "[P13] retry committed once")


func _test_P14_meta_failure() -> void:
	var f := _execution(14)
	var before := FileAccess.get_sha256(f.meta)
	f.meta_ops.fail_methods[&"rename"] = true
	_expect_execution(f, "meta_write_failed", false)
	_check(FileAccess.get_sha256(f.meta) == before, "[P14] original profile survived")
	var slot: Dictionary = f.repo.slot_state(f.seed)
	_check(slot.ok and slot.pending.txn_id == f.op.txn_id and slot.dto.run_status == "finished",
		"[P14] terminal evidence survived")
	_check(FileAccess.get_file_as_bytes(f.path) ==
		RunSaveRepositoryScript.serialize_canonical_bytes(f.op.dto), "[P14] frozen bytes")
	f.meta_ops.fail_methods.clear()
	f.run_ops.fail_methods[&"write_bytes_and_flush"] = true
	_expect_execution(f, "applied", true)
	_check(f.repo.get_save_count() == 1 and not f.repo.slot_is_occupied(f.seed),
		"[P14] meta retry skipped the checkpoint")
	_check(f.store.load_meta().total_runs == 4, "[P14] paid exactly once")


func _test_P15_cleanup_failure() -> void:
	var f := _execution(15)
	f.run_ops.fail_methods[&"remove"] = true
	var result := _expect_execution(f, "cleanup_pending", false)
	_check(result.get("rewards_applied", false) and result.get("cleanup_pending", false),
		"[P15] commit and cleanup distinguished")
	_check(f.repo.has_run(f.seed) and f.store.load_meta().applied_meta_txn_id == f.op.txn_id,
		"[P15] marker and checkpoint coexist")
	var paid := FileAccess.get_sha256(f.meta)
	f.run_ops.fail_methods.clear()
	f.meta_ops.fail_methods[&"rename"] = true
	_expect_execution(f, "cleanup_completed", true)
	_check(FileAccess.get_sha256(f.meta) == paid and f.repo.get_save_count() == 1,
		"[P15] cleanup alone")
	_check(not f.repo.slot_is_occupied(f.seed), "[P15] terminal generation removed")


func _test_P16_atomic_rewards() -> void:
	var f := _execution(16)
	var original := _theProfileFields(f.profile)
	var swaps := int(f.meta_ops._calls.get(&"rename", 0))
	var result := _expect_execution(f, "applied", true)
	var profile: Object = f.store.load_meta()
	_check(result.get("rewards_applied", false) and result.get("cleanup_completed", false),
		"[P16] rewards and cleanup confirmed")
	_check(int(f.meta_ops._calls.get(&"rename", 0)) == swaps + 2, "[P16] one preserve/swap")
	_check(_theProfileFields(f.profile) == original, "[P16] live profile unchanged")
	for key in Receipts.TARGET_NUMERIC_FIELDS:
		_check(profile.get(key) == f.op.target[key], "[P16] absolute " + key)
	_check(f.op.unlocked.size() == 1 and profile.unlocked_units.has(StringName(f.op.unlocked[0]))
		and profile.unlocked_units.has(&"warrior"), "[P16] unlock union")
	_check(profile.current_run_seed == 0 and profile.last_run_instance_id == f.op.run_instance_id,
		"[P16] completed run pointer")
	_check(profile.applied_meta_txn_id == f.op.txn_id and profile.applied_meta_receipts.size() == 1
		and profile.applied_meta_receipts[0] == Receipts.make_receipt(f.op.txn_id, THE_KIND, f.op.target)
		and profile.completed_run_instance_ids == [f.op.run_instance_id], "[P16] both proofs")


func _test_P17_frozen_inputs() -> void:
	var f := _execution(17, false)
	var empty := RunEndProducerScript.new(f.producer.storage())
	_check(empty.execute().get("state") == "not_prepared", "[P17] prepare required")
	var expected: Dictionary = f.producer.prepared()
	f.parts.map.visited.append(2)
	_check(f.producer.prepared().dto == expected.dto, "[P17] no nested input aliases")
	f.op.target.soul_currency = 99999
	f.op.dto.pending_txn.txn_id = "1:1:0:end_run"
	f.op.dto.pending_txn.target.unlocked_units.append("cleric")
	_expect_execution(f, "applied", true)
	var profile: Object = f.store.load_meta()
	_check(profile.applied_meta_txn_id == expected.txn_id
		and profile.soul_currency == expected.target.soul_currency
		and profile.total_wins == 1 and profile.unlocked_units == f.profile.unlocked_units,
		"[P17] defeat and frozen data survived caller mutation")


func _test_P18_paid_noop() -> void:
	var f := _execution(18)
	_expect_execution(f, "applied", true)
	var paid := FileAccess.get_sha256(f.meta)
	f.meta_ops.fail_methods[&"rename"] = true
	f.run_ops.fail_methods[&"write_bytes_and_flush"] = true
	var result := _expect_execution(f, "already_applied", true)
	_check(result.get("already_applied", false) and not result.get("rewards_applied", true),
		"[P18] duplicate success reports no new payment")
	_check(f.repo.get_save_count() == 1 and not f.repo.slot_is_occupied(f.seed)
		and FileAccess.get_sha256(f.meta) == paid, "[P18] no resurrection or write")

	f.meta_ops.fail_methods.clear()
	var broken: Object = f.store.load_meta()
	broken.applied_meta_receipts.clear()
	_check(f.store.save_meta(broken), "[P18] remove payment proof")
	_expect_execution(f, "receipt_conflict", false)
	_check(not f.repo.slot_is_occupied(f.seed), "[P18] missing proof cannot recreate slot")


func _test_P19_foreign_slots() -> void:
	for mode in ["pending", "active", "changed_target", "other_slot"]:
		var f := _execution(19)
		var dto: Dictionary = f.op.dto.duplicate(true)
		var slot_seed: int = f.seed
		if mode == "active":
			dto.pending_txn = {}
			dto.run_status = "active"
			dto.run_instance_id = "%d:4" % f.seed
		elif mode == "changed_target":
			dto.pending_txn.target.soul_currency += 1
		else:
			if mode == "other_slot":
				slot_seed += 100
				dto.seed = slot_seed
				dto.run_id = "run_%d" % slot_seed
				dto.run_instance_id = "%d:3" % slot_seed
			dto.pending_txn.txn_id = "%s:1:end_run" % dto.run_instance_id
		_check(not f.repo.save_run_v5(slot_seed, dto).is_error(), "[P19] fixture " + mode)
		f.path = f.repo.run_path(slot_seed)
		_expect_unchanged(f, "slot_conflict" if mode == "active" else "pending_conflict")
		_check(f.repo.get_save_count() == 1, "[P19] no new checkpoint " + mode)


func _test_P20_unreadable_data() -> void:
	var f := _execution(20)
	_check(not f.repo.save_run_v5(f.seed, f.op.dto).is_error(), "[P20] pending fixture")
	f.run_ops.fail_methods[&"read_bytes"] = true
	_expect_unchanged(f, "slot_unreadable")
	f.run_ops.fail_methods.clear()
	f.meta_ops.fail_methods[&"read_bytes"] = true
	_expect_unchanged(f, "meta_unreadable")
	f.meta_ops.fail_methods.clear()
	var before := FileAccess.get_sha256(f.path)
	_check(DirAccess.remove_absolute(ProjectSettings.globalize_path(f.meta)) == OK,
		"[P20] remove reserved profile")
	_expect_execution(f, "meta_unreadable", false)
	_check(not FileAccess.file_exists(f.meta) and FileAccess.get_sha256(f.path) == before,
		"[P20] missing profile not recreated")

	var gated := _execution(20, true, true)
	gated.store.fail_gate = true
	var initial := FileAccess.get_sha256(gated.meta)
	_expect_execution(gated, "meta_unreadable", false)
	_check(gated.repo.has_run(gated.seed) and FileAccess.get_sha256(gated.meta) == initial,
		"[P20] failed commit read preserved the pending and original profile")
	_expect_execution(gated, "applied", true)
	_check(gated.repo.get_save_count() == 1, "[P20] retry used existing pending")


func _test_P21_payment_evidence() -> void:
	for mode in ["receipt", "digest", "duplicate", "completion", "marker", "completed"]:
		var f := _execution(21)
		_check(not f.repo.save_run_v5(f.seed, f.op.dto).is_error(), "[P21] terminal slot")
		var paid := Recovery.apply_absolute(f.profile, f.op.target, f.op.txn_id)
		var profile: Object = Recovery.apply_completion_proof(
			paid, f.op.run_instance_id, "finished").profile
		profile.current_run_seed = 0
		match mode:
			"receipt":
				profile.applied_meta_receipts.clear()
			"digest":
				profile.applied_meta_receipts[0].target_digest = "wrong"
			"duplicate":
				var extra: Dictionary = profile.applied_meta_receipts[0].duplicate(true)
				extra.kind = "treasure"
				profile.applied_meta_receipts.append(extra)
			"completion":
				profile.completed_run_instance_ids.clear()
			"marker":
				profile.applied_meta_txn_id = ""
			"completed":
				profile.applied_meta_txn_id = ""
				profile.applied_meta_receipts.clear()
		_check(f.store.save_meta(profile), "[P21] altered " + mode)
		var expected := "receipt_conflict"
		if mode == "completion":
			expected = "missing_completion"
		elif mode == "marker":
			expected = "marker_conflict"
		elif mode == "completed":
			expected = "already_completed"
		_expect_unchanged(f, expected)


func _test_P22_other_pointer() -> void:
	var f := _execution(22)
	var fresh: Object = f.store.load_meta()
	fresh.current_run_seed = 444
	fresh.total_units_killed = 987
	fresh.unlocked_units.append(&"goblin")
	_check(f.store.save_meta(fresh), "[P22] profile changed after preparation")
	_expect_execution(f, "applied", true)
	var after: Object = f.store.load_meta()
	_check(after.current_run_seed == 444 and after.total_units_killed == 987
		and after.unlocked_units.has(&"goblin") and after.total_runs == 4,
		"[P22] committed from the current durable profile")

	var gated := _execution(22, true, true)
	_expect_execution(gated, "applied", true)
	_check(gated.store.load_meta().total_units_killed == 654,
		"[P22] committed from the read after checkpoint")


# Simulate a change between the preflight read and the commit read. The
# redirected read still loads the real isolated file through MetaStore.
class _GateStore extends MetaStoreScript:
	var reads := 0
	var fail_gate := false

	func load_meta() -> Object:
		reads += 1
		var loaded := super.load_meta()
		if reads == 2:
			if fail_gate:
				return null
			loaded.total_units_killed = 654
		return loaded
