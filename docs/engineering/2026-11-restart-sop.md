---
id: restart-sop
type: runbook
status: active
system: infra
owner: hermes
updated: 2026-12-05
review_by: 2027-02-01
---

# 重启 SOP：`restart` 的级联与恢复

> 依据：2026-11-07 真机事故 —— 玩家在线时执行 `restart qb-core`，资源数 85 → **42**，
> 客户端刷一屏 `SCRIPT ERROR: No such export GetCoreObject in resource qb-core`，
> 经济/背包/车库等几十个功能静默失效（命令根本没注册，玩家只看到"没反应"）。

## 1. 为什么会这样

FXServer 的 `restart X` 会**先停掉所有把 X 写进依赖的资源**，然后只重启 X 自己 ——
被停的依赖方**不会**自动 `ensure` 回来。

被依赖最多的资源（`fxmanifest` 反向统计）：

| 资源 | 依赖它的资源数 |
|---|---|
| `qb-core` | 44 |
| `core-framework` | 29 |
| `oxmysql` | 19 |
| `production-freeze` | 10 |
| `qb-inventory` | 10 |

生产环境另一个坑：被停的资源可能已经在客户端加载完成，客户端再调 `exports['qb-core']`
就是上面那句 `No such export`，而且**不会自愈**（除非资源重新启动）。

## 2. 规则

1. **活服禁止** `restart qb-core` / `core-framework` / `oxmysql`。改这三个必须走整服重启。
2. 改了它们的代码、又必须验证时，按第 4 节的"整服重启"流程，在维护窗口做。
3. 叶子资源（`qb-garages`、`custom-police` 这类没人依赖的）可以热重启，但也要按第 3 节核对。
4. 改 `fxmanifest` **新增脚本文件**时必须 `refresh`（不是 `restart`），否则清单不重读。

## 3. 热重启叶子资源的流程

```bash
tcity-cmd -w 8 "restart <res>"      # Linux 布局
# Windows：python tools/dev/fivem_console.py "restart <res>" --wait 8
```

然后**立刻核对**（三条都过才算恢复）：

1. **server.cfg exec 的模块里 `ensure` 的资源全部在跑**（按集合判定，不按固定数字 ——
   地图资源 `fivem-map-*` 与 `dev.cfg` 的 `custom-testing`/`custom-agent-ops` 不该影响结果，
   真机实测资源总数 85/86 都出现过）：
   ```bash
   curl -s http://127.0.0.1:30130/info.json | jq '.resources | length'   # 只看总数
   ```
   少了就跑恢复脚本（它会做集合核对，缺一个就退出 1）：
   ```bash
   pwsh tools/dev/resync_modules.ps1            # Windows（RCON）
   tools/dev/resync_modules.sh                  # Linux（有 tcity-cmd 时自动执行）
   ```
2. **控制台无 `SCRIPT ERROR`**：尤其 `No such export`、`Execution of function reference`、
   `attempt to index a nil value`。
3. **关键命令还在**：被停资源注册的命令会一起消失（`/revive`、`/garages` 等）。
   抽查方法：控制台输入该命令，看是报"未知命令"还是正常执行。

## 3.5 ⚠️ `restart` 会连带停掉依赖它的资源

2026-11-08 实测：`restart qb-weapons` 之后，控制台紧跟着停了 **12 个**资源 ——
`qb-inventory`、`custom-justice`、`custom-police`、`custom-market`、`custom-cartel`、
`custom-storage`、`custom-mining`、`custom-certificates`、`qb-ambulancejob`、`qb-cityhall`、
`qb-management`、`qb-mechanicjob`。这些资源**不会自己回来**，`restart <名字>` 也没用
（控制台只会回一句 `Can't restart a stopped resource.`）。

所以每次 `restart` 一个被广泛依赖的资源后，必须做两步：

```bash
curl -s http://127.0.0.1:30130/info.json | jq '.resources | length'   # 掉了就补
python tools/dev/fivem_console.py "start qb-inventory"                 # 对每个被停的用 start，不是 restart
```

判定依据是**集合**不是数字（见上面第 1 条）；补完再跑一次 `resync_modules.ps1` 也可以，
它会把模块 cfg 里 `ensure` 的资源重新拉起。

2026-11-08 又实测到更狠的一次：`restart tcity-dashboard`（同批还有 `story-engine`）之后，
在线资源从 88 掉到 **52**，被停的 26 个里包括 `core-framework`、`custom-phone`、`custom-police`、
`custom-main`、`custom-logs`、`custom-economy`、`qb-phone`、`qb-drugs`、`qb-vehicleshop` 这类几乎
全服都挂在上面的资源。恢复必须**按依赖顺序分两轮** `start`（先 `core-framework` / `custom-logs` /
`custom-security` / `custom-main` / `custom-economy`，再起其余），一轮起不完 —— 第二轮是因为
第一轮里后起的资源会反过来依赖前面刚起来的那些。

经验值：`restart` 一个「被半个服 ensure 的资源」（`qb-core`、`core-framework`、`tcity-dashboard`、
`story-engine`）之后，**先看 info.json 的数量再决定要不要补**，不要接着 restart 下一个。

## 3.5 一键启动（2026-11-12 起，日常只用这条）

```powershell
.\start.cmd            # 起整套：Docker 引擎 → MariaDB → 等 3307 → FXServer → 自检
.\start.cmd -Status     # 只看状态，不动任何东西
.\start.cmd -Restart    # 优雅停服后重起（推荐改了 qb-core / 资源个数变化时用）
.\start.cmd -Stop       # 只停 FXServer（不影响 Docker/DB）
```

`start-tcity.ps1` 把顺序固定成四步，每步都有超时和明确报错：

| 步骤 | 判据 | 为什么必须显式等 |
|---|---|---|
| Docker 引擎 | `docker info` 退出码 0 | 引擎没起时 `docker start` 直接报 npipe 错误；MariaDB 也就整个不存在 |
| 容器 `tcity-mariadb` | `State.Status == running` 且 `mariadb-admin ping` 通 | 端口先开、InnoDB 还在恢复，ping 才代表真的能查 |
| 数据库端口 | 从 `server.cfg` 的 `mysql_connection_string` 解析 host:port（当前 `3307`） | 端口写死在脚本里迟早过期 |
| FXServer | `http://127.0.0.1:30130/info.json` 资源数稳定 20 秒 + 关键资源齐全 + 日志无 `SCRIPT ERROR` / `awaitConnection failed` | **oxmysql 不会自己重试**：抢在 MariaDB 就绪前连一次失败，就得整服重起（中途 `restart oxmysql` 会连带停掉 qb-core 等 41 个依赖） |

真机事故背景：关掉 Docker Desktop 后 MariaDB 一起没了，FXServer 照样起得来、`oxmysql` 卡在
`connect ETIMEDOUT`，表现是"服务器在跑但所有要库的功能空转"。

### 3.5.1 三个假信号（2026-12-05 补齐）

| 场景 | 旧行为 | 现在 |
|---|---|---|
| FXServer 拉起后几秒内退出（端口冲突 / licence 429 / `server.cfg` 写错） | 打印 `已拉起（PID…）` 就往下走，端口不通时静默 `exit 0` | 拉起后等 30 秒看 30130；进程已退则打印 `exit=N` + 日志尾 20 行并 `exit 1` |
| Docker 引擎停掉（容器与 FXServer 跟着退） | `-Status` 只报「端口不开」，看着像端口冲突 | 引擎那行直接写「引擎停 → 容器停 → FXServer 跟着退」；FXServer 段单独报进程是否存在（**只数服务端本体**：FiveM 为崩溃转储派生的 `-parentpid:<父PID>` 子进程不算第二实例） |
| **自检脚本自己崩**（冷启动瞬间 `info.json` 形状异常 → `The property 'Count' cannot be found`） | 把「服务端已起来」报成启动失败 | `Get-ResourceList` 缺字段/连不上时返回**空数组**，调用方用 `@(...).Length` 判空；`Wait-Ready` 外面包一层 try/catch，**只有**「启动自检未通过」「服务端在 N 秒内没有响应」这两种真问题才 `exit 1`，其他异常打黄字继续 |
| `restart <res>` 的 RCON 5 秒无回执 | 工具打印 `timed out … is rcon_password set`，像失败 | 去控制台日志尾部找 `Started resource <res>`（**先剥 ANSI 转义再比**（整行相等，或以 `] <marker>` 结尾）—— 真机原始字节是 `[38;5;125m[      rcon/resources] [0m[0mStarted resource x`，颜色码就夹在 `] ` 和正文之间；不做子串匹配，防 `custom-quest-old` 误判）；找到算成功，找不到才 `exit 5`；`--require-ack` 可强制要回执 |

判定原则：**端口/日志这些「效果」才算数，PID 与 RCON 回执都不算**。

## 4. 整服重启（唯一安全的重启 qb-core 方式）

```bash
# 1) 停：让所有玩家落盘（quit 会走 ForceSave）
python tools/dev/fivem_console.py "quit" --wait 3
# 2) 等进程完全退出（别在残留进程上再起一个，会烧 licence 配额）
# 3) 起
cd T-CityLite.base && E:/FXServer/FXServer.exe +exec server.cfg
# 4) 等到"Started resource"刷完，核对资源数 = 85
# 5) 核对顺序没有漂移（server.cfg 不入库，这一条会拿本地那份跟 boot.json 比）
python tools/dev/boot_cfg.py --check --server-cfg T-CityLite.base/server.cfg
```

启动顺序的事实来源是 `T-CityLite.base/configs/boot.json`（模块 exec 顺序）+ 各模块 cfg 里的 `ensure` 行，
`tools/dev/boot_cfg.py` 按 fxmanifest 的 `dependency` 校验「依赖先于使用」。**改顺序要改这三处之一并跑
`--check`**，不要只在 cfg 里挪一行就完事 —— 顺序注释不参与判定。

### 4.1 `restart` 之后的补资源（自动化）

`restart <res>` 会连带停掉所有依赖它的资源（实测 `restart core-framework` 把 85 → 54），
按依赖顺序手工 `start` 很容易漏。用工具按 boot.json 的顺序补齐：

```bash
python tools/dev/restart_sweep.py     # 算差集 + 按序列 start + 复核在线数
```

它读的是 `configs/boot.json` 展开出的启动序列，所以顺序与 `boot_cfg.py --check` 一致。

## 5. 静默失效的排查清单

症状是"功能没反应"，日志里未必有错误 —— 按这个顺序查：

1. 资源数是否 85（少一个就可能少一整片功能）；
2. 客户端 F8 是否刷 `No such export ...`；
3. 该功能的命令/事件是否还注册着（资源被停 → 命令不存在）；
4. `custom-logs` 的审计文件最近有没有新行（审计断了说明桥接资源挂了）。

## 6. 已知未自动化

- `resync_modules.ps1` 只做 `exec` + 资源数核对，**不验证命令是否注册**（第 3 条第 3 点的
  抽查仍是人工）。
- 停机窗口内的玩家落盘依赖 `quit` 的 ForceSave；如果进程被强杀，最多丢 15 分钟（脏池刷盘周期 900s）。
