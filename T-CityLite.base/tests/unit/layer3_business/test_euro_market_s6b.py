"""S6b（#585）—— 欧卡市场出口：GetSupply / InjectSupply + 交付去向三分支 + 供给回馈价格。

分两层：
  • 静态契约：market service 注册两个新 export；交付去向三分支的 owner 用既有
    trucking_co / lspd（custom-storage 已登记，不新增 owner）；所有货单 cargo id
    都有物品定义（否则入仓会被 qb-inventory 拒绝）。
  • 运行时探针（fixtures/euro_market_probe.lua）：真加载 market config/main + cargo +
    logistics validators，验钳制/日上限/调用方/价格回馈/三分支/幂等/拒收。

三条反向用例各自把源码改成错误形状，探针必须红：
  1. 去掉 ±5% 钳制；
  2. 去掉日上限；
  3. 交付去向写死成 market（忽略 consignee）。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent

MARKET_CONFIG = BASE / "resources/[custom]/custom-market/config.lua"
MARKET_MAIN = BASE / "resources/[custom]/custom-market/server/main.lua"
CARGO = BASE / "resources/[custom]/custom-quest/server/quest_logistics_cargo.lua"
VALIDATORS = BASE / "resources/[custom]/custom-quest/server/quest_logistics_validators.lua"
LOGISTICS_CONFIG = BASE / "resources/[custom]/custom-quest/config/quests/quest_logistics.lua"
FIXTURE = Path(__file__).resolve().parent / "fixtures" / "euro_market_probe.lua"

sys.path.insert(0, str(REPO / "tools" / "dev"))
import quest_econ  # noqa: E402  # type: ignore[reportMissingImports]

from lua_probe import failed_names, parse_probe, run_probe_process  # noqa: E402

EURO_IDS = (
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


def _run_probe(market_main: Path = MARKET_MAIN):
    return run_probe_process(FIXTURE, MARKET_CONFIG, market_main, CARGO, VALIDATORS)


def _probe_data(proc):
    return parse_probe(proc)


# ---------------------------------------------------------------------------
# 静态契约
# ---------------------------------------------------------------------------

def market_service_methods(source: str) -> set[str]:
    match = re.search(r"Bus\.RegisterService\s*\(\s*'market'\s*,\s*\{", source)
    assert match, "找不到 Bus.RegisterService('market', ...) 注册块"
    block = quest_econ._braced_block(source, match.end() - 1)
    assert block, "market 服务注册块不完整"
    return set(re.findall(r"^\s*([A-Za-z_]\w*)\s*=", block, re.M))


def consignee_owners(source: str) -> dict[str, str]:
    match = re.search(r"local\s+CONSIGNEE_ORG\s*=\s*\{", source)
    assert match, "cargo 模块没有 CONSIGNEE_ORG 表"
    block = quest_econ._braced_block(source, match.end() - 1)
    assert block, "CONSIGNEE_ORG 不完整"
    return dict(re.findall(r"(\w+)\s*=\s*'([^']+)'", block))


def cargo_item_ids(source: str) -> set[str]:
    return set(re.findall(r"\w+\s*=\s*cargoItem\s*\(\s*'([^']+)'", source))


def manifest_cargo_ids() -> set[str]:
    text = LOGISTICS_CONFIG.read_text(encoding="utf-8")
    blocks = quest_econ.template_blocks(text)
    cargo: set[str] = set()
    for quest_id in EURO_IDS:
        block = blocks.get(quest_id)
        assert block, f"quest_econ 切不出模板：{quest_id}"
        match = re.search(r"logistics_manifest\s*=\s*\{", block)
        assert match, f"{quest_id}: 缺 logistics_manifest"
        manifest = quest_econ._braced_block(block, match.end() - 1)
        cargo_match = re.search(r"\bcargo\s*=\s*'([^']+)'", manifest)
        assert cargo_match, f"{quest_id}: manifest 缺 cargo"
        cargo.add(cargo_match.group(1))
    return cargo


def test_market_registers_supply_exports():
    methods = market_service_methods(MARKET_MAIN.read_text(encoding="utf-8"))
    assert {"GetSupply", "InjectSupply"} <= methods, (
        f"market service 缺 GetSupply/InjectSupply（现有 {sorted(methods)}）")


def test_consignee_branches_use_existing_storage_owners():
    owners = consignee_owners(CARGO.read_text(encoding="utf-8"))
    assert owners == {
        "market": "trucking_co",
        "storage": "trucking_co",
        "police_seized": "lspd",
    }, f"交付去向 owner 不对：{owners}"
    # trucking_co / lspd 已在 custom-storage/config.lua 登记；这里只是把事实钉住。
    storage_config = (BASE / "resources/[custom]/custom-storage/config.lua").read_text(
        encoding="utf-8")
    assert "trucking_co = {" in storage_config
    assert "lspd = {" in storage_config


def test_every_manifest_cargo_has_an_item_definition():
    items = cargo_item_ids(CARGO.read_text(encoding="utf-8"))
    missing = manifest_cargo_ids() - items
    assert not missing, f"货单 cargo 没有物品定义，入仓会被 qb-inventory 拒绝：{sorted(missing)}"


def test_delivery_validator_settles_the_consignee():
    source = VALIDATORS.read_text(encoding="utf-8")
    assert "QuestLogisticsCargo.SettleDelivery" in source, (
        "交付步没有调用交付去向结算（consignee 三分支不会生效）")
    assert "QuestLogisticsCargo.OutletBaseAmount" in source, (
        "结算没有读取交付去向的黑市价基数")


# ---------------------------------------------------------------------------
# 运行时探针（正向 + 三条反向）
# ---------------------------------------------------------------------------

def test_euro_market_probe_passes():
    proc = _run_probe()
    data = _probe_data(proc)
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    assert data["ok"] is True and data["failed"] == 0, (
        "有用例失败：\n"
        + "\n".join(f"  {row['name']}: {row['detail']}"
                    for row in data["results"] if not row["ok"])
    )
    names = {row["name"] for row in data["results"]}
    assert {
        "inject_clamped_to_five", "inject_clamp_logs",
        "daily_cap_rejects_extra_inject", "daily_cap_keeps_supply_flat",
        "daily_cap_logs_only", "daily_cap_resets_next_day",
        "inject_rejects_foreign_caller", "supply_fallback_for_non_commodity_cargo",
        "cold_chain_shortage_premium", "buy_uses_supply_adjusted_price",
        "market_delivery_stores_to_trucking_co", "market_delivery_creates_storage_container",
        "market_delivery_injects_supply_three",
        "market_delivery_updates_supply_state", "market_delivery_moves_price_down",
        "storage_delivery_does_not_inject",
        "police_delivery_stores_to_lspd", "police_delivery_black_market_price",
        "delivery_is_idempotent", "rejected_delivery_does_not_store",
    } <= names, "探针没有覆盖关键判据"


def test_inject_clamp_mutation_rejects(tmp_path: Path):
    """反向 1：去掉 ±5% 钳制 → 传入 200 不再落到 5，探针必须红。"""
    old = (
        "    if delta > maxAbs then\n"
        "        delta, clampedTo = maxAbs, maxAbs\n"
        "    elseif delta < -maxAbs then\n"
        "        delta, clampedTo = -maxAbs, -maxAbs\n"
        "    end\n"
    )
    source = MARKET_MAIN.read_text(encoding="utf-8")
    assert old in source, "钳制代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "market_main_no_clamp.lua"
    mutant.write_text(source.replace(old, "    -- mutated: clamp removed\n", 1),
                      encoding="utf-8")

    proc = _run_probe(mutant)
    assert proc.returncode != 0, "去掉钳制后探针仍然通过"
    assert "inject_clamped_to_five" in failed_names(_probe_data(proc))


def test_daily_cap_mutation_rejects(tmp_path: Path):
    """反向 2：去掉日上限 → 同日第 4 次 +5 仍然生效，探针必须红。"""
    old = (
        "    if delta > 0 and state.supplyInjectedToday + delta > dailyCap + 1e-9 then\n"
        "        -- 日上限：只记日志，不写状态（supply 不再上涨）。\n"
        "        print(('[market] ⛔ InjectSupply 日上限 cargo=%s 今日已注入 +%.2f%% / 上限 +%.0f%%，'\n"
        "            .. '本次 %+.2f%% 不生效'):format(cargo, state.supplyInjectedToday, dailyCap, delta))\n"
        "        return false, 0, 'daily_cap'\n"
        "    end\n"
    )
    source = MARKET_MAIN.read_text(encoding="utf-8")
    assert old in source, "日上限代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "market_main_no_daily_cap.lua"
    mutant.write_text(source.replace(old, "    -- mutated: daily cap removed\n", 1),
                      encoding="utf-8")

    proc = _run_probe(mutant)
    assert proc.returncode != 0, "去掉日上限后探针仍然通过"
    assert "daily_cap_rejects_extra_inject" in failed_names(_probe_data(proc))


def test_hardcoded_market_consignee_mutation_rejects(tmp_path: Path):
    """反向 3：交付去向写死 market（忽略 consignee）→ storage/police 分支必须红。"""
    old = "    local consignee = QuestLogisticsCargo.ConsigneeOf(manifest)\n"
    source = CARGO.read_text(encoding="utf-8")
    assert old in source, "交付去向解析代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "quest_logistics_cargo_hardcoded_market.lua"
    mutant.write_text(source.replace(old, "    local consignee = 'market'  -- mutated\n", 1),
                      encoding="utf-8")

    proc = run_probe_process(FIXTURE, MARKET_CONFIG, MARKET_MAIN, mutant, VALIDATORS)
    assert proc.returncode != 0, "交付去向写死 market 后探针仍然通过"
    missing = failed_names(_probe_data(proc))
    assert "storage_delivery_does_not_inject" in missing, (
        f"storage 分支没有抓到写死 market：{sorted(missing)}")
