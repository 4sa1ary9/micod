# micod

micod 是 macOS 原生的多 Agent 协作工具，主要做两件事：

- **会话集中**：以工作区为单位，汇总 Codex、Claude Code、OpenCode、Antigravity 的全部会话，支持统一阅读、全文搜索，并能一键回到原 Agent 继续对话。
- **Agent 调 Agent**：主 Agent 通过 micod 提供的 MCP 工具（或 `micod` 命令行）调用其他 Agent。micod 负责启动子 Agent、记录调用关系，并用调用树和泳道图展示整条开发链路。

调度权在模型：由主 Agent 决定方案、调用对象、时机、验收和迭代，micod 只提供工具、负责记录和展示。

## 状态

- M0 可行性验证完成：`micod mcp`（`delegate` / `wait`）、`micod run-task` 和 Claude Code、Codex、OpenCode 的无头调用已跑通，实测记录见 [开源参考 §4](Docs/OPEN_SOURCE_REFERENCES.md)。
- M1 会话归集完成：四家会话的索引、工作区归类、全文搜索、主窗口阅读和“在终端继续”。
- M2 Agent 调 Agent 完成：六个 MCP 工具和对应命令行、方案审核窗口、菜单栏状态、设置里的通用 / Agent / 协作三页。验收链路（Claude 提交方案 → 审核时把一个节点改派给 OpenCode → Codex 和 OpenCode 执行 → Claude 验收并续接 Codex 子会话）已用真实 Agent 跑通。
- M3 链路视图完成：侧边栏链路入口、调用树、泳道图、节点检查器（任务 / 结果 / 对话、取消任务）、偏离与同目录并发标记、系统通知，以及会话、菜单栏到链路的跳转。

产品范围和阶段验收见 [主计划](Docs/PLAN.md)。

## 开发文档

1. [主计划](Docs/PLAN.md)
2. [调用协议](Docs/DELEGATION_SPEC.md)
3. [Agent 接入与会话归集](Docs/AGENT_INTEGRATION.md)
4. [界面与交互](Docs/UI_UX_SPEC.md)
5. [开源参考与依赖](Docs/OPEN_SOURCE_REFERENCES.md)

开发约定见 [AGENTS.md](AGENTS.md)。

## 运行（实现后）

需要 Swift 6 工具链。部署目标为 macOS 14。

```zsh
./Scripts/bundle.sh --install && open /Applications/micod.app
```

首次启动后，到「设置 → Agent」中安装命令行工具，并把 micod 注册到要使用的 Agent。
