"""S6e（#588）—— 欧卡城市关系：路检 / 罚没 heat / 代运 / 劫货隔离。

分两层：
  • 静态契约：
      - 路检复用 custom-police 既有 `police:server:autoAlert`（0 新 net event），
        同一玩家同一单最多 1 次 + 10 分钟冷却；
      - 罚没交付把 `heat` 写进玩家 metadata（0 新表）；
      - 代运押金随单（A 退/B 扣）、计时与里程从转移点重新计、每单最多 1 次；
      - 劫货只对黑市/罚没单开放，PVE 挂车 state bag 标 hijackable=false；
      - `euro_v2_blackmarket` 是唯一显式 `hijackable = true` 的模板。
  • 运行时探针（fixtures/euro_city_probe.lua）：真加载 validators + tiers + city，
    验触发条件、频控、heat、代运账本、劫货没收、挂车 state bag。

三条反向用例各自把源码改成错误形状，探针必须红：
  1. 删掉路检频控（每次采样都触发）；
  2. 代运不重置 startedAt/routeKm（B 白拿 A 跑的一半）；
  3. 把 PVE 单也判成可劫。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
QUEST = BASE / "resources/[custom]/custom-quest"
CITY = QUEST / "server/quest_logistics_city.lua"
VALIDATORS = QUEST / "server/quest_logistics_validators.lua"
CARGO = QUEST / "server/quest_logistics_cargo.lua"
MANIFEST = QUEST / "fxmanifest.lua"
REGISTRY = QUEST / "server/quest_entity_registry.lua"
MAIN = QUEST / "server/main.lua"
MANAGER = QUEST / "server/quest_manager.lua"
CLIENT = QUEST / "client/quest_logistics_client.lua"
LOGISTICS_CONFIG = QUEST / "config/quests/quest_logistics.lua"
FIXTURE = Path(__file__).resolve().parent / "fixtures" / "euro_city_probe.lua"

sys.path.insert(0, str(REPO / "tools" / "dev"))
import quest_econ  # noqa: E402  # type: ignore[reportMissingImports]

from lua_probe import failed_names, parse_probe, run_probe_process  # noqa: E402

LEGACY_IDS = (
    "euro_trucking_steel",
    "euro_trucking_heavy_trailer",
    "euro_fuel_tanker",
    "euro_container_haul",
    "euro_car_transport",
    "euro_refrigerated",
    "euro_oversized_construction",
    "euro_timber_haul",
    "euro_multi_stop_courier",
)
PVE_IDS = LEGACY_IDS + ("euro_v2_reefer",)


# ---------------------------------------------------------------------------
# 静态契约
# ---------------------------------------------------------------------------

def _blocks() -> dict[str, str]:
    return quest_econ.template_blocks(LOGISTICS_CONFIG.read_text(encoding="utf-8"))


def hijackable_templates(blocks: dict[str, str]) -> list[str]:
    return [
        quest_id for quest_id, block in blocks.items()
        if re.search(r"\bhijackable\s*=\s*true\b", block)
    ]


def test_only_blackmarket_is_explicitly_hijackable():
    blocks = _blocks()
    assert hijackable_templates(blocks) == ["euro_v2_blackmarket"], (
        f"只允许黑市单显式 hijackable=true，实际：{hijackable_templates(blocks)}")
    black = blocks["euro_v2_blackmarket"]
    assert re.search(r"\bconsignee\s*=\s*'police_seized'", black)


def test_legacy_and_reefer_are_pve_by_default():
    blocks = _blocks()
    for quest_id in PVE_IDS:
        assert quest_id in blocks, f"quest_econ 切不出模板：{quest_id}"
        assert not re.search(r"\bhijackable\s*=\s*true\b", blocks[quest_id]), (
            f"{quest_id}: PVE 单不许被标成可劫")


def test_city_module_reuses_existing_police_event_and_has_cooldown():
    source = CITY.read_text(encoding="utf-8")
    assert "police:server:autoAlert" in source, (
        "路检没有复用 custom-police 既有事件（0 新 net event 的既有入口）")
    assert "RegisterNetEvent" not in source, "city 模块新增了 net event"
    assert re.search(r"ROAD_CHECK_COOLDOWN_SEC\s*=\s*10\s*\*\s*60", source), (
        "路检冷却不是 10 分钟")
    assert "already_checked" in source and "FrequencyStatus" in source, (
        "路检缺「同一玩家同一单最多一次」的去重")


def test_city_module_writes_heat_to_player_metadata():
    source = CITY.read_text(encoding="utf-8")
    assert "HEAT_METADATA_KEY = 'heat'" in source
    assert "SetMetaData" in source, "heat 没有写进玩家 metadata"
    assert "metadata" in source
    assert "CREATE TABLE" not in source and "INSERT INTO" not in source, (
        "heat 不许新建表（写玩家 metadata）")


def test_validators_sample_road_check_at_delivery_and_expose_transfer_helpers():
    source = VALIDATORS.read_text(encoding="utf-8")
    assert "QuestLogisticsCity.MaybeRoadCheck" in source, (
        "交付步没有路检兜底采样")
    for helper in (
        "ForfeitLogisticsDeposit",
        "ChargeLogisticsDeposit",
        "GetLogisticsRecord",
        "MoveRunRecord",
        "MoveRunBinding",
    ):
        assert helper in source, f"validators 缺 S6e helper：{helper}"
    assert "record.forfeited" in source and "押金不退" in source, (
        "劫货押金没收没有接进终结算路")


def test_cargo_marks_heat_for_seized_delivery():
    source = CARGO.read_text(encoding="utf-8")
    assert "police_seized" in source
    assert "QuestLogisticsCity.MarkPlayerHeat" in source, (
        "罚没交付没有写 heat 标记")
    assert "outlet.evidence = true" in source, "罚没交付没有标记证物去向"


def test_transfer_resets_clock_and_mileage_and_is_limited_to_once():
    source = CITY.read_text(encoding="utf-8")
    assert "startedAt = now" in source, "代运没有重置计时（B 会继承 A 的 elapsed）"
    assert "routeKm = routeKm" in source, "代运没有从转移点重算里程"
    assert "transferCount" in source and "只能代运一次" in source
    assert "RouteKmFrom" in source


def test_trailer_isolation_is_wired():
    registry = REGISTRY.read_text(encoding="utf-8")
    assert "TransferOwner" in registry, "实体注册表不能随代运换 owner"
    main = MAIN.read_text(encoding="utf-8")
    assert "QuestLogisticsCity.MarkTrailer" in main, (
        "registerTrailer 没有写挂车 state bag（PVE 隔离不会生效）")

    client = CLIENT.read_text(encoding="utf-8")
    for token in ("questHijackable", "questOwner", "SetEntityLocallyInvisible",
                  "SetVehicleDoorsLockedForPlayer"):
        assert token in client, f"客户端挂车隔离缺 {token}"


def test_manifest_registers_city_module():
    text = MANIFEST.read_text(encoding="utf-8")
    assert "server/quest_logistics_city.lua" in text, "city 模块没进 fxmanifest"


def test_hijack_reason_is_localized():
    manager = MANAGER.read_text(encoding="utf-8")
    assert "cargo_hijacked" in manager and "押金不退" in manager, (
        "劫货失败原因没有中文文案")


def test_city_exports_hijack_and_transfer_for_existing_crime_flow():
    source = CITY.read_text(encoding="utf-8")
    assert "'HijackLogisticsCargo'" in source, "劫货没有可被 custom-crime 调用的服务端导出"
    assert "'TransferLogisticsQuest'" in source, "代运没有服务端导出"


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

def _run(city: Path = CITY):
    return run_probe_process(FIXTURE, VALIDATORS,
                             QUEST / "server/quest_logistics_tiers.lua", city)


def test_euro_city_probe_passes():
    proc = _run()
    data = parse_probe(proc)
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    assert data["ok"] is True and data["failed"] == 0, (
        "有用例失败：\n"
        + "\n".join(f"  {row['name']}: {row['detail']}"
                    for row in data["results"] if not row["ok"])
    )
    names = {row["name"] for row in data["results"]}
    assert {
        "road_check_reason_overload", "road_check_reason_hazard_without_license",
        "road_check_reason_hazard_with_license_is_clear", "road_check_reason_seized",
        "road_check_reason_plain_cargo_is_clear",
        "seized_order_triggers_police_once", "same_order_never_triggers_twice",
        "road_check_player_cooldown_blocks_new_order",
        "road_check_cooldown_expires_after_ten_minutes",
        "heat_metadata_written_and_read", "heat_raises_inspection_chance",
        "heat_roll_is_probabilistic",
        "transfer_moves_deposit_from_a_to_b",
        "transfer_restarts_clock_and_mileage_from_transfer_point",
        "transfer_binding_follows_the_order",
        "transfer_is_limited_to_once_per_order",
        "transfer_rejected_before_cargo_loaded",
        "blackmarket_order_is_hijackable",
        "hijack_voids_blackmarket_order_and_forfeits_deposit",
        "forfeited_deposit_is_not_refunded_at_terminal_settlement",
        "pve_order_cannot_be_hijacked",
        "pve_trailer_state_bag_is_not_hijackable",
        "blackmarket_trailer_state_bag_is_hijackable",
    } <= names, "探针没有覆盖关键判据"


# ---------------------------------------------------------------------------
# 反向用例 1：路检无频控（每次采样都触发）→ 探针必须红
# ---------------------------------------------------------------------------

def test_road_check_without_frequency_control_mutation_rejects(tmp_path: Path):
    old = (
        "    local allowed, why = QuestLogisticsCity.FrequencyStatus(citizenid, questId, now)\n"
        "    if not allowed then return false, why end\n"
    )
    text = CITY.read_text(encoding="utf-8")
    assert old in text, "路检频控代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "city_no_frequency.lua"
    mutant.write_text(text.replace(old, "    -- mutated: frequency guard removed\n", 1),
                      encoding="utf-8")

    proc = _run(mutant)
    assert proc.returncode != 0, "去掉频控后探针仍然通过 —— 每次采样都会派警"
    failed = failed_names(parse_probe(proc))
    assert "same_order_never_triggers_twice" in failed
    assert "road_check_player_cooldown_blocks_new_order" in failed


# ---------------------------------------------------------------------------
# 反向用例 2：代运不重置计时/里程（B 白拿 A 跑的一半）→ 探针必须红
# ---------------------------------------------------------------------------

def test_transfer_without_mileage_reset_mutation_rejects(tmp_path: Path):
    old = (
        "            startedAt = now,\n"
        "            routeKm = routeKm,\n"
    )
    text = CITY.read_text(encoding="utf-8")
    assert old in text, "代运重置代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "city_transfer_no_reset.lua"
    mutant.write_text(text.replace(
        old,
        "            startedAt = record.startedAt or now,  -- mutated\n"
        "            routeKm = record.routeKm or routeKm,\n", 1),
        encoding="utf-8")

    proc = _run(mutant)
    assert proc.returncode != 0, "代运不重置计时/里程后探针仍然通过"
    assert "transfer_restarts_clock_and_mileage_from_transfer_point" in failed_names(
        parse_probe(proc))


# ---------------------------------------------------------------------------
# 反向用例 3：PVE 单也判成可劫 → 探针必须红
# ---------------------------------------------------------------------------

def test_pve_hijack_mutation_rejects(tmp_path: Path):
    old = (
        "    if type(template) == 'table' and template.hijackable == true then\n"
        "        return true\n"
        "    end\n"
        "    return false\n"
        "end\n"
    )
    text = CITY.read_text(encoding="utf-8")
    assert old in text, "劫货判定形状变了，反向注入目标不存在"
    mutant = tmp_path / "city_all_hijackable.lua"
    mutant.write_text(text.replace(
        old, "    return true  -- mutated: PVE treated as hijackable\nend\n", 1),
        encoding="utf-8")

    proc = _run(mutant)
    assert proc.returncode != 0, "PVE 单也能被劫后探针仍然通过"
    failed = failed_names(parse_probe(proc))
    assert "pve_order_cannot_be_hijacked" in failed
    assert "pve_trailer_state_bag_is_not_hijackable" in failed
