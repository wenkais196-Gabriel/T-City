---
id: engineering-templates-multi-agent-task
type: meta
status: active
system: meta
owner: hermes
updated: 2026-12-09
review_by: 2027-04-30
---

# 任务书 · <切片名>

> 写给一个 Writer（tools/dev/agent_run.sh 起的 CC print mode，独立 worktree）。**一页以内**，不解释背景，只给可执行约束。
> 写者只能碰「文件集」；「契约」改了立刻停；「验收命令」原文贴回，否则按未完成。

## 1. 范围（一句话）
<只做什么，不做别的>

## 2. 文件集（写者只能修改这些）
<!-- 示例形状故意不加反引号：断链闸门会把反引号里的 xxx/yyy 当真实路径解析 -->
- T-CityLite.base/resources/[custom]/<资源名>/server/<文件>.lua
- T-CityLite.base/resources/[custom]/<资源名>/client/<文件>.lua
- T-CityLite.base/tests/unit/<层>/<test 文件>.py

## 3. 契约（不可改；改了先叫停）
- net event：<名字>，参数 (id, payload)，服务端复验 id 与距离
- 表：唯一写者是 <资源名>（见 table_owners.json）
- NUI 消息：{ action, data } 经 fetchNui / requestAppQuery

## 4. 分级与阶段
- 级别：L1 / L2 / L3 / L4（判不准按高一级，理由写在计划里）
- 阶段：R（不需要则写省略理由）→ P → D → V → S

## 5. 验收命令（逐条贴回原文输出）
```bash
cd T-CityLite.base && python3 -m pytest tests/unit/<路径> -q
luac5.4 -p <每个改过的 lua 文件>
# 改前端时（在 custom-phone/web 下）：
npx svelte-check --tsconfig ./tsconfig.app.json
```

## 6. 先红后绿
- 先写测试并确认它**红**（贴红的那段输出）
- 再实现到绿（贴绿的那段输出）
- 反向注入：把实现短路一次，确认测试变红，再还原（贴证据）

## 7. 禁止
- `git add -A`；改白名单/预算/闸门来让测试变绿；杀进程；动 `server.cfg`；提交凭据
- 改「文件集」之外的文件（需要就得先回来说）

## 8. 交付
- 分支：wt/<切片>（由 tools/dev/agent_run.sh 建）；commit 按「问题/范围/验证」
- `CHANGELOG.md` 一行；涉及文档的同步更新
- 结束时附 `git diff --stat`；不要自行合并
