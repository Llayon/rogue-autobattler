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

# Настройки.
@export var battle_speed: float = 1.0   # 1.0 / 2.0 / 4.0
@export var show_damage_numbers: bool = true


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
		"battle_speed": battle_speed,
		"show_damage_numbers": show_damage_numbers,
	}