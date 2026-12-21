class_name MetaProfile extends Resource
## Глобальный профиль игрока: разблокировки, статистика, настройки.
## Сохраняется отдельно от рана.

const SAVE_VERSION: int = 1

@export var version: int = SAVE_VERSION

# Разблокированные unit_def id.
@export var unlocked_units: Array[StringName] = [&"warrior", &"archer", &"goblin"]
@export var unlocked_enemies: Array[StringName] = [&"goblin"]

# Статистика за всё время.
@export var total_runs: int = 0
@export var total_wins: int = 0
@export var best_round: int = 0
@export var total_units_killed: int = 0

# Мета-валюта.
@export var soul_currency: int = 0

# S3.3: pointer на текущий активный ран. 0 = нет активного.
# Устанавливается при save_run, сбрасывается на _end_run.
# Один активный ран в момент времени — singleplayer roguelike pattern.
@export var current_run_seed: int = 0

# A0.2.2: the durable counter of the RUN INSTANCES.
#
# The `run_id` is `"run_<seed>"` and the slot is `run_<seed>.tres`, so
# the SAME seed maps to the SAME slot. The counter is what tells two
# runs with the same seed APART: the instance id is
# "<seed>:<run_instance_seq>".
#
# It is durable (it lives in the profile, which outlives every run)
# and MONOTONIC: the counter is only ever incremented, and the id is
# reserved BEFORE the first checkpoint of the new run.
@export var run_instance_seq: int = 0

# A0.2.4: the durable marker of the LAST APPLIED meta transaction.
#
# The marker is the `txn_id` of the transaction whose meta part this
# profile already carries. It is what makes the application
# EXACTLY-ONCE: a transaction whose id equals the marker has already
# been applied, so a second application is refused instead of paying
# the reward twice.
#
# An EMPTY marker means "no known applied meta transaction". It is
# also the state of every profile written before A0.2.4: the field
# did not exist then, and the loader keeps the script's default for a
# property the file does not carry.
#
# The marker is written in the SAME atomic MetaStore write as the
# absolute target values, so the marker and the rewards can never be
# separated on the disk.
@export var applied_meta_txn_id: String = ""

# A0.2.5: the id of the run instance whose completion this profile
# carries LAST.
#
# Its role is LIMITED (the owner's review): it identifies the MOST
# RECENT completed run, so it can detect the PHANTOM of that run. It
# CANNOT prove anything about an arbitrary older instance -- a single
# slot is overwritten by every later completion. The proof for an old
# instance is the completion ledger below.
#
# It is EMPTY in every profile written before A0.2.5: the field did not
# exist then, and the loader keeps the script's default.
@export var last_run_instance_id: String = ""

# A0.2.5: the RECEIPTS of the applied meta transactions.
#
# A receipt proves that ONE transaction was applied, with the exact
# target it carried. The watermark (`applied_meta_txn_id`) proves that
# only for the LAST transaction: after a newer one is applied, the
# watermark says nothing about an older one -- and an older one can
# still be resurrected from an old generation. The receipts are what
# settle such a historical transaction WITHOUT paying it again.
#
# Each receipt is {"txn_id", "kind", "target_digest"}.
@export var applied_meta_receipts: Array[Dictionary] = []

# A0.2.5: the LEDGER of completed run instances.
#
# A receipt proves that a TRANSACTION was paid; it says nothing about
# whether a CHECKPOINT may be destroyed -- the save may still hold an
# unfinished active run. The ledger is the separate proof for that: it
# names the run instances whose completion is already committed.
#
# It is a LEDGER and not a watermark: a watermark would be overwritten by
# every later completion and could then prove only the most recent one
# -- the same defect the counterexample exposed, one level down.
#
# Each entry is "<seed>:<instance_seq>".
@export var completed_run_instance_ids: Array[String] = []

# Настройки.
@export var battle_speed: float = 1.0   # 1.0 / 2.0 / 4.0
@export var show_damage_numbers: bool = true


## The receipts, copied BY HAND into a typed array.
##
## `Array.duplicate()` does not keep the element type on every Godot
## build, and a profile whose array lost its type would not load back.
func _theReceiptsCopy() -> Array[Dictionary]:
	var theOut: Array[Dictionary] = [] as Array[Dictionary]
	for theReceipt in applied_meta_receipts:
		theOut.append(theReceipt.duplicate(true))
	return theOut


## The completion ledger, copied BY HAND into a typed array.
func _theCompletedCopy() -> Array[String]:
	var theOut: Array[String] = [] as Array[String]
	for theInstance in completed_run_instance_ids:
		theOut.append(str(theInstance))
	return theOut


func to_dict() -> Dictionary:
	return {
		"version": version,
		"unlocked_units": unlocked_units.duplicate(),
		"unlocked_enemies": unlocked_enemies.duplicate(),
		"total_runs": total_runs,
		"total_wins": total_wins,
		"best_round": best_round,
		"total_units_killed": total_units_killed,
		"soul_currency": soul_currency,
		"current_run_seed": current_run_seed,
		"run_instance_seq": run_instance_seq,
		"applied_meta_txn_id": applied_meta_txn_id,
		"last_run_instance_id": last_run_instance_id,
		"applied_meta_receipts": _theReceiptsCopy(),
		"completed_run_instance_ids": _theCompletedCopy(),
		"battle_speed": battle_speed,
		"show_damage_numbers": show_damage_numbers,
	}