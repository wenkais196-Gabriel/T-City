#!/usr/bin/env python3
"""产业参数扫描：出售阈值 × 库存升级 × 建厂模式（13 周，驱动**真实 Lua**）。

为什么要有它（#429）：`docs/plan/industry-ops/10-plan.md` 曾写「库存升级每级 +900 时囤货与
卖光打平（+0.6%）」—— 那个结论来自一个**没有建模「每季配额用完即弃」**的 Python 模型。
用仓库内的真 Lua 仿真重跑，卖光是 **+72%**，结论整个反了。

要在配置上做判断就不能只看一组数：至少要同时看「阈值 × 是否升级库存 × 建厂模式」，
而且数字必须可复现。本脚本复用 `run_sim` 的驱动链（真 Lua、假 DB），自己只负责
组合参数、落盘、并给出可判红的结论。

用法::

    python tools/dev/industry_sim/sweep.py                      # 默认网格 → out/industry_sweep.json
    python tools/dev/industry_sim/sweep.py --weeks 13 --out C:/tmp/sweep.json
    python tools/dev/industry_sim/sweep.py --self-check         # 同网格跑两遍，逐字节比对

退出码：0 正常 / 2 「卖光支配囤货」这条不变量被打破（数据变了就得重新看文档）。
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import run_sim  # noqa: E402  （同目录脚本，按路径导入）

# 默认网格：9 次仿真（1 个卖光基线 + 4 阈值 × 2 库存开关），单次约 1–5 秒。
DEFAULT_THRESHOLDS = (1.0, 1.1, 1.2, 1.4)


def _row(label: str, tag: dict, summary: dict) -> dict:
    """把一次仿真的摘要压成一行（字段名固定，便于 diff 两次运行）。"""
    return {
        "label": label,
        "price_threshold": tag.get("price_threshold"),
        "upgrade_stock": tag.get("upgrade_stock"),
        "build_mode": tag.get("build_mode"),
        "quarter_revenue": summary.get("quarter_revenue"),
        "workstations": summary.get("workstations"),
        "stock_level": summary.get("stock_level"),
        "total_withdrawals": summary.get("total_withdrawals"),
        "total_tax_burned": summary.get("total_tax_burned"),
    }


def sweep(weeks: int = 13, thresholds=DEFAULT_THRESHOLDS) -> list[dict]:
    """跑默认网格，返回按 label 排序的行（不写文件，便于测试与 --self-check）。"""
    rows: list[dict] = []

    # 基线：能卖就卖（不升级库存、不按阈值等）。#429 的对照就是它。
    _, summary = run_sim.run_simulation(policy="max", weeks=weeks)
    rows.append(_row("max/sell-always", {"build_mode": "affordable"}, summary))

    for threshold in thresholds:
        for upgrade in (False, True):
            spec = {
                "sell_mode": "price",
                "price_threshold": threshold,
                "upgrade_stock": upgrade,
                "build_mode": "after_upgrade" if upgrade else "affordable",
                "bootstrap": True,
            }
            label = f"threshold={threshold:.1f}/stock={'up' if upgrade else 'off'}"
            _, summary = run_sim.run_simulation(policy="hoard", weeks=weeks, spec=spec)
            rows.append(
                _row(
                    label,
                    {
                        "price_threshold": threshold,
                        "upgrade_stock": upgrade,
                        "build_mode": spec["build_mode"],
                    },
                    summary,
                )
            )

    rows.sort(key=lambda row: row["label"])
    return rows


def verdict(rows: list[dict]) -> tuple[bool, str]:
    """可判红的结论：卖光是否支配所有「等价格」组合。"""
    baseline = next(row for row in rows if row["label"] == "max/sell-always")
    best = max(
        (row for row in rows if row["label"] != "max/sell-always"),
        key=lambda row: row["quarter_revenue"] or 0,
    )
    base_rev = baseline["quarter_revenue"] or 0
    best_rev = best["quarter_revenue"] or 0
    ratio = (best_rev / base_rev) if base_rev else 0.0
    ok = base_rev > best_rev
    text = (
        f"卖光 {base_rev:,} vs 最好的等价格 {best['label']} {best_rev:,}"
        f"（{ratio:.1%}）→ {'SELL-ALL WINS' if ok else 'HOARD WINS'}"
    )
    return ok, text


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="产业参数扫描（驱动真实 Lua）")
    parser.add_argument("--weeks", type=int, default=13, help="仿真周数（默认 13 = 一个季度）")
    parser.add_argument(
        "--out",
        type=Path,
        default=Path(__file__).resolve().parents[3] / "out" / "industry_sweep.json",
        help="结果 JSON 路径（默认 out/industry_sweep.json）",
    )
    parser.add_argument("--self-check", action="store_true", help="同网格跑两遍并逐字节比对")
    args = parser.parse_args(argv)

    rows = sweep(weeks=args.weeks)
    ok, text = verdict(rows)

    if args.self_check:
        again = sweep(weeks=args.weeks)
        if json.dumps(rows, ensure_ascii=False, sort_keys=True) != json.dumps(
            again, ensure_ascii=False, sort_keys=True
        ):
            print("[sweep] 不可复现：同参数两次结果不一致", file=sys.stderr)
            return 1
        print("[sweep] self-check: 两次结果逐字节一致")

    for row in rows:
        print(
            f"{row['label']:<28} revenue={row['quarter_revenue']:>10,} "
            f"workstations={row['workstations']:>2} stock_level={row['stock_level']}"
        )
    print(f"[sweep] {text}")

    out_path = run_sim._safe_output_path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(
        json.dumps({"weeks": args.weeks, "rows": rows}, ensure_ascii=False, indent=2, sort_keys=True)
        + "\n",
        encoding="utf-8",
    )
    print(f"[sweep] 结果已写入 {out_path}")
    return 0 if ok else 2


if __name__ == "__main__":
    raise SystemExit(main())
