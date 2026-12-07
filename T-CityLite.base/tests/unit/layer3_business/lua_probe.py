"""tests/unit/layer3_business/lua_probe.py — 跑 Lua probe 并解析 `KEY|VALUE` 输出。

为什么单独一个模块：`test_shops_guards.py`、`test_quest_step_gate.py` 等一批业务测试
都要「用 lua5.4 真加载资源源码 → 收集 emit 出来的键值」。这段脚手架原本在每个测试文件里
复制一遍，SonarCloud 会把它算成新代码重复（阶段 D · C1 报过 15.8%）。

用法：

    from lua_probe import run_probe
    data = run_probe("shops_probe.lua", "[qb]/qb-shops", fixtures=Path(__file__).parent / "fixtures")

约定：probe 第一参数是资源目录；stdout 每行 `KEY|VALUE`，同名键保留第一条。
`HANDLER_ERROR|...` 视为失败（说明被测 handler 抛错了，不能当"没付钱"来读）。

第二类探针（taxi / bus 班次）stdout 最后一行是 JSON：用 `run_probe_process` +
`parse_probe` 跑与解析；反向注入用 `mutant_dir` / `stage_file` / `write_mutant_file`
（整棵资源树用 `prepare_mutant` 一次铺好）。
"""

from __future__ import annotations

import json
import shutil
import subprocess
from collections.abc import Iterable
from pathlib import Path

#: 仓库根（本文件在 T-CityLite.base/tests/unit/layer3_business/ 下）
BASE = Path(__file__).resolve().parents[3]

#: 优先 .exe：Windows 上裸名 lua5.4 可能被 ShellExecute 当成 .4 文档去弹窗。
LUA = shutil.which("lua5.4.exe") or shutil.which("lua5.4")

#: core-framework 的 DB 结果适配器。S4 之后写库调用点统一走 `Db.Insert/Db.Update`，
#: 所以加载写库模块的 harness 必须先把适配器读进来（顺序与 custom-police 的 manifest 一致）。
DB_ADAPTER = BASE / "resources" / "[standalone]" / "core-framework" / "server" / "db.lua"


#: custom-industry 的共享模块。加载顺序与 fxmanifest 的 server_scripts 一致：
#: org_id → cycle（S6 起 facility / production / sale 都要读阶段状态）。
INDUSTRY_ORG_ID = BASE / "resources" / "[custom]" / "custom-industry" / "server" / "org_id.lua"
INDUSTRY_CYCLE = BASE / "resources" / "[custom]" / "custom-industry" / "server" / "cycle.lua"


def load_with_db(stubs: str, source: Path, body: str, prereqs: tuple[Path, ...] = ()) -> str:
    """拼出「stubs → db.lua → prereqs → 被测源码 → body」的 Lua 脚本。

    这段拼装原本在 test_police_records/citations/evidence_writer 里各写一遍
    （同一段 10 行 × 3），SonarCloud 会算成新代码重复。

    `prereqs` 是被测源码依赖的**同资源共享模块**（先加载，顺序照 manifest）。
    """
    return (
        stubs + "\n"
        + DB_ADAPTER.read_text(encoding="utf-8") + "\n"
        + "".join(prereq.read_text(encoding="utf-8") + "\n" for prereq in prereqs)
        + source.read_text(encoding="utf-8") + "\n"
        + body
    )


def load_industry(stubs: str, source: Path, body: str) -> str:
    """custom-industry 专用：先加载 `server/org_id.lua` 与 `server/cycle.lua`，再加载被测文件。"""
    return load_with_db(stubs, source, body, prereqs=(INDUSTRY_ORG_ID, INDUSTRY_CYCLE))


def parse_output(out_text: str) -> dict[str, str]:
    """解析 `KEY|VALUE` 行；同名键保留第一条。

    各测试文件原本各抄一份 `parse()`（6 行 × 6 份），SonarCloud 会算成新代码重复。
    """
    data: dict[str, str] = {}
    for line in out_text.splitlines():
        key, sep, value = line.partition("|")
        if sep:
            data.setdefault(key.strip(), value.strip())
    return data


def run_probe_process(
    probe_path: Path,
    *args: Path | str,
    timeout: int = 90,
) -> subprocess.CompletedProcess[str]:
    """按「解释器 + 探针 + 参数」跑一个 Lua 探针，返回原始进程结果。

    与 `run_probe` 的分工：本函数不解析 `KEY|VALUE`、不判断 handler 语义，
    给输出协议不同（例如 stdout 最后一行是 JSON）的探针用。
    """
    assert LUA is not None, "需要 lua5.4"
    argv = [LUA, probe_path.as_posix()]
    argv.extend(arg.as_posix() if isinstance(arg, Path) else str(arg) for arg in args)
    return subprocess.run(
        argv,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
    )


def parse_probe(proc: subprocess.CompletedProcess[str]) -> dict:
    """解析探针 stdout 的最后一行 JSON（允许探针先打日志行）。"""
    lines = [line for line in proc.stdout.splitlines() if line.strip().startswith("{")]
    assert lines, f"探针没有输出 JSON：\nstdout={proc.stdout}\nstderr={proc.stderr}"
    return json.loads(lines[-1])


def failed_names(data: dict) -> set[str]:
    """探针 JSON 里 `ok=false` 的用例名集合。"""
    return {row["name"] for row in data["results"] if not row["ok"]}


def assert_probe_ok(
    proc: subprocess.CompletedProcess[str], what: str = "探针"
) -> dict:
    """要求探针退出 0 且所有用例 ok；失败时把失败用例逐条带进断言消息。"""
    assert proc.returncode == 0, f"{what}失败：\n{proc.stdout}\n{proc.stderr}"
    data = parse_probe(proc)
    assert data["ok"] is True and data["failed"] == 0, (
        "有用例失败：\n"
        + "\n".join(
            f"  {row['name']}: {row['detail']}" for row in data["results"] if not row["ok"]
        )
    )
    return data


def mutant_dir(tmp_path: Path, name: str = "mutant-resource") -> Path:
    """创建反向注入用的临时资源/模块根目录。"""
    root = tmp_path / name
    root.mkdir(parents=True, exist_ok=True)
    return root


def stage_file(src: Path, root: Path, relative: str | Path) -> Path:
    """把 `src` 原样复制到 `root/relative`（自动建父目录），返回目标路径。"""
    dst = root / relative
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)
    return dst


def write_mutant_file(src: Path, dst: Path, old: str, new: str) -> Path:
    """把 `src` 里 `old` 的首次出现替换成 `new`，写到 `dst`（自动建父目录）。"""
    text = src.read_text(encoding="utf-8")
    assert old in text, f"反向注入的目标不存在（代码形状变了）：{old!r}"
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text(text.replace(old, new, 1), encoding="utf-8")
    return dst


def prepare_mutant(
    tmp_path: Path,
    files: Iterable[tuple[Path, str | Path]],
    mutate_src: Path,
    mutate_relative: str | Path,
    old: str,
    new: str,
    *,
    name: str = "mutant-resource",
) -> Path:
    """搭一棵临时资源树：先把 `files` 原样铺到各自的相对路径，再写一份被改的源文件。

    `files` 是 `(源文件, 相对目标路径)`；`mutate_src` 也会被复制后再覆盖成变异版本。
    """
    root = mutant_dir(tmp_path, name)
    for src, relative in files:
        stage_file(src, root, relative)
    write_mutant_file(mutate_src, root / mutate_relative, old, new)
    return root


def run_probe(
    probe: str,
    resource_path: str,
    fixtures: Path | None = None,
    timeout: int = 90,
    extra_args: list[str] | None = None,
) -> dict[str, str]:
    """跑一个离线 Lua probe，返回 `{KEY: VALUE}`。

    `resource_path` 是相对 `T-CityLite.base/resources/` 的路径，
    例如 `[qb]/qb-shops` 或 `[custom]/custom-quest`。
    """
    probe_path = (fixtures or (Path(__file__).resolve().parent / "fixtures")) / probe
    proc = run_probe_process(
        probe_path,
        BASE / "resources" / resource_path,
        *(extra_args or []),
        timeout=timeout,
    )
    assert proc.returncode == 0, f"probe 失败：{proc.stderr} / {proc.stdout}"

    data = parse_output(proc.stdout)
    if "HANDLER_ERROR" in data:
        raise AssertionError(f"handler 抛错：{data['HANDLER_ERROR']}")
    return data
