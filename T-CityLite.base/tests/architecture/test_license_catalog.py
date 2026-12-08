"""执照目录自洽性 —— 任务要求的执照必须真的能拿到。

背景：欧卡模板写 `min_license = 'heavy'`，危险品单查 `HasLicense(src, 'hazmat')`。
这两条路只要有一头没接上，玩家就会遇到「要求持证，但全城没有发证渠道」的死锁：

  * `custom-certificates` 的 `Config.CertificateTypes` 是**唯一**发证白名单
    （`IsValidCertType` 直接查它），漏一个类型 = `GrantLicense` 永远失败；
  * `qb-cityhall` 买证只给物品、不写 `licences.<type>` 时，`HasLicense` 读到 false，
    玩家手里捏着证件照片却接不了单；
  * 证件物品名没进 `qb-core/shared/items.lua` 时，`AddItem` 静默失败。

反向校验（名字带 rejects）：把某个类型的 config 条目抽掉、或把 cityhall 的
发证调用删掉，`catalog_problems` 必须报错。
"""

from __future__ import annotations

import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[2]

CERT_CONFIG = BASE / "resources/[custom]/custom-certificates/config.lua"
CERT_SERVER = BASE / "resources/[custom]/custom-certificates/server/main.lua"
QUEST_CONFIGS = BASE / "resources/[custom]/custom-quest/config/quests"
QUEST_SERVER = BASE / "resources/[custom]/custom-quest/server"
ITEMS = BASE / "resources/[qb]/qb-core/shared/items.lua"
CITYHALL_CONFIG = BASE / "resources/[qb]/qb-cityhall/config.lua"
CITYHALL_SERVER = BASE / "resources/[qb]/qb-cityhall/server/main.lua"

#: 代码里按字面量查的执照类型（不写在模板的 min_license 上）。
HARDCODED_LICENSE_USERS = {
    "hazmat": QUEST_SERVER / "quest_logistics_city.lua",
}


def _read(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def certificate_types(config_text: str | None = None) -> dict[str, dict[str, str]]:
    """解析 Config.CertificateTypes：{type: {label/item/cost}}。"""
    text = config_text if config_text is not None else _read(CERT_CONFIG)
    body = text.split("Config.CertificateTypes", 1)[-1]
    types: dict[str, dict[str, str]] = {}
    for match in re.finditer(
        r"^\s{4}(\w+)\s*=\s*\{(.*?)^\s{4}\}", body, re.S | re.M
    ):
        name, chunk = match.group(1), match.group(2)
        fields: dict[str, str] = {}
        for field in ("label", "item", "cost"):
            hit = re.search(rf"{field}\s*=\s*'?([^,'\n]+)'?", chunk)
            if hit:
                fields[field] = hit.group(1).strip()
        types[name] = fields
    return types


def template_license_requirements(text: str | None = None) -> set[str]:
    """任务模板里 `min_license = 'x'` 出现过的全部类型。"""
    if text is None:
        text = "\n".join(
            _read(path) for path in sorted(QUEST_CONFIGS.glob("*.lua"))
        )
    return set(re.findall(r"min_license\s*=\s*'([a-z_]+)'", text))


def catalog_problems(
    cert_config_text: str | None = None,
    quest_text: str | None = None,
    items_text: str | None = None,
    cityhall_server_text: str | None = None,
) -> list[str]:
    """返回执照目录不自洽的问题清单；空列表 = 通过。"""
    problems: list[str] = []
    types = certificate_types(cert_config_text)
    required = template_license_requirements(quest_text)
    required |= set(HARDCODED_LICENSE_USERS)

    for name in sorted(required):
        if name not in types:
            problems.append(
                f"任务要求 `{name}` 执照，但 custom-certificates 没登记该类型"
                "（GrantLicense 永远失败，玩家无法持证）"
            )

    items = items_text if items_text is not None else _read(ITEMS)
    for name, fields in sorted(types.items()):
        item = fields.get("item")
        if not item:
            problems.append(f"执照类型 `{name}` 缺 item 字段，无法发实体证件")
            continue
        if not re.search(rf"^\s+{re.escape(item)}\s*=", items, re.M):
            problems.append(
                f"执照类型 `{name}` 的物品 `{item}` 不在 qb-core/shared/items.lua"
            )

    cityhall = (
        cityhall_server_text
        if cityhall_server_text is not None
        else _read(CITYHALL_SERVER)
    )
    if "custom-certificates" not in cityhall or "GrantLicense" not in cityhall:
        problems.append(
            "qb-cityhall 买证没有调用 custom-certificates:GrantLicense —— "
            "只发物品不写 licences.<type>，HasLicense 仍为 false"
        )

    return problems


# ---------------------------------------------------------------- 反向校验
# 每条都先断言真实仓库干净，再注入坏形状断言必须报错：
# 既是回归护栏，也是「会红」的证明（不新增 gate_coverage 的未证明规则）。


def test_missing_cert_type_mutation_rejects():
    baseline = catalog_problems()
    assert not baseline, "\n".join(baseline)
    assert "hazmat" in certificate_types()

    text = _read(CERT_CONFIG)
    mutated = re.sub(
        r"^\s{4}hazmat\s*=\s*\{.*?^\s{4}\},\n",
        "",
        text,
        flags=re.S | re.M,
    )
    problems = catalog_problems(cert_config_text=mutated)
    assert any("hazmat" in item for item in problems), problems


def test_missing_item_definition_mutation_rejects():
    baseline = catalog_problems()
    assert not baseline, "\n".join(baseline)

    mutated = _read(ITEMS).replace("heavy_license", "renamed_heavy_license")
    problems = catalog_problems(items_text=mutated)
    assert any("heavy" in item for item in problems), problems


def test_cityhall_without_grant_mutation_rejects():
    baseline = catalog_problems()
    assert not baseline, "\n".join(baseline)

    mutated = _read(CITYHALL_SERVER).replace("GrantLicense", "NoopGrant")
    problems = catalog_problems(cityhall_server_text=mutated)
    assert any("qb-cityhall" in item for item in problems), problems
