# micod — 主计划 v0.1

> 2026-12-12 初稿。本文件是产品范围、需求和里程碑的唯一主入口。细节见 [调用协议](DELEGATION_SPEC.md)、[Agent 接入与会话归集](AGENT_INTEGRATION.md)、[界面与交互](UI_UX_SPEC.md)、[开源参考](OPEN_SOURCE_REFERENCES.md)。
>
> 需求来源标注：**用户** = 用户明确提出；**痛点** = 由“会话记录分散、回溯和查找繁琐”直接推出；**补充** = 为让需求成立而补充，用户可调整或删除。

## 1. 产品目标与范围

micod 是 macOS 原生的多 Agent 协作工具，面向本机单用户。它要解决两个问题：

1. **会话集中**：Codex、Claude Code、OpenCode、Antigravity 等 Agent 的对话分散在各自的存储中，回溯和查找都很繁琐。micod 以工作区为单位汇总所有会话，提供统一的阅读入口和全文搜索。
2. **Agent 调 Agent**：主 Agent 通过 micod 提供的工具调用其他 Agent。micod 负责启动子 Agent、记录调用关系，并实时展示整条开发链路。

核心原则：**调度权在模型，不在应用。** 方案、调用对象、调用时机、验收和迭代都由主 Agent 决定。micod 只提供调用工具（MCP 和命令行），并负责记录和展示，不内置调度引擎。

技术底线：Swift 6、AppKit + SwiftUI、macOS 14+、SwiftPM。不使用 Electron 和 WebView，不常驻后台服务器。依据是 `~/.agents/guides/app-design.md` 中“Mac 原生实现，轻量、占用低”的要求。

### 1.1 背景：为什么不直接用现有产品

用户目前通过本机的 `~/.local/bin/*-worker` 脚本和 `~/.agents/delegation/*.md` 指南调用各 Agent，问题是会话记录分散在多处。为此调研过以下现有产品（详见 [开源参考](OPEN_SOURCE_REFERENCES.md)）：

| 产品 | 已经做到的 | 不满足的地方 |
|---|---|---|
| Codeg | 会话归集（按目录、手动导入）、`@` 派活、“计划”功能（Show me first 确认） | 改派节点只能通过聊天；没有整条链路的总览图；导入要手动操作；Tauri 实现 |
| Orca | 编排命令、每个子 Agent 单独选 Agent 和模型 | 编排仍是实验功能，没有方案确认环节，也不做会话归集 |
| TriBody-Agents | 星盘可视化、派单光流 | 只是监工台，不真正调度 Agent，也不归集会话 |
| Vibe Island（用户已安装） | 准确的会话状态、一键跳回终端 | 看不出哪些会话属于同一项目，也看不出会话之间的调用关系 |

### 1.2 已确认的产品决定

| 决定 | 原因 |
|---|---|
| 由 Agent 调 Agent，应用不做调度引擎 | 用户明确要求：判断、追问、迭代交给模型，应用保持简单 |
| 子 Agent 的问题由父 Agent 回答 | 用户要求；父 Agent 掌握上下文，比找用户更有效 |
| 子任务交回后由主 Agent 验收并持续迭代，不设返工轮数上限，不停下来找用户 | 用户要求：“找我也没用，持续迭代就好” |
| 不开 git worktree，由主 Agent 确认改动 | 用户要求：项目不大，worktree 反而麻烦 |
| 默认权限完全放行，可切到各 Agent 的 Auto 模式，不做逐条审批 | 用户要求：逐条审批会反复唤醒父节点，速度太慢 |
| 可视化保持简约（调用树、泳道图、菜单栏），不做 3D 星盘或系统灵动岛 | 用户要求 |
| 第一版不做“把外部会话挂入链路” | 用户确认优先级低 |
| Antigravity 第一版只归集历史元数据，执行功能实测延后 | 当前没有额度 |
| 方案提交保留自动和审核两种模式，默认审核 | 用户要求两种模式都要有，默认值暂定为审核 |
| 会话页可以直接发消息，用各 Agent 的无头续接命令执行一轮，不接 ACP | 用户要求能发消息；无头续接已在 M0 跑通，最简单 |
| 删除会话走各 Agent 自己的删除命令，Claude Code 移到废纸篓；“移除”只在 micod 中隐藏 | 用户要求两种操作都要有 |
| 会话和编排的名称由一个 Agent 批量生成（默认 OpenCode），用户也可手动改名 | 用户认为现有名称不好；起名用的会话不出现在会话区 |
| 以客户端为主：在 micod 里新建会话、选主 Agent、对话和派活；micod 启动的 Agent 临时连接 micod MCP，不改全局配置 | 用户确认（2026-12-12）。终端里直接启动的会话仍按用户原有的委派规则，需要时再注册 |

明确不做：账号、云同步、多用户、团队协作；除用户确认的“删除会话”外，修改各 Agent 的原生会话存储。

## 2. 需求清单

### 2.1 协作（Agent 调 Agent）

| ID | 需求 | 来源 | 阶段 |
|---|---|---|---|
| F01 | 主模型可自选：用户在哪个 Agent 里发起需求，那个 Agent 就是主模型；micod 也提供“用指定 Agent 新建主会话”的入口 | 用户 | M2 |
| F02 | 主 Agent 先提交方案，拆成多个节点，每个节点写明预定交给哪个 Agent | 用户 | M2 |
| F03 | 自动执行模式：方案提交后立即生效，主 Agent 直接开始调用 | 用户 | M2 |
| F04 | 审核模式：用户在方案卡上修改每个节点的 Agent 和模型，确认后再执行 | 用户 | M2 |
| F05 | 由 Agent 调 Agent，而不是由应用调度 | 用户 | M0/M2 |
| F06 | 子 Agent 有问题时，由调用它的父 Agent 回答（续接同一子会话） | 用户 | M2 |
| F07 | 子 Agent 交回结果后由主 Agent 验收，不满意就续接会话继续迭代，不设轮数上限 | 用户 | M2 |
| F08 | 允许嵌套调用（子 Agent 再调用其他 Agent），层数有上限（默认 2），且不能调用与自己相同的 Agent | 补充：防止无限递归耗尽额度 | M2 |
| F09 | 实际调用与已确认方案不一致时，在界面上标记 | 补充：方案由模型执行，应用不强制，但偏差要可见 | M3 |
| F10 | 同一目录同时有多个子 Agent 在执行时给出提醒，不拦截 | 补充：不开 worktree 后唯一的互相覆盖风险 | M3 |

### 2.2 实时状态

| ID | 需求 | 来源 | 阶段 |
|---|---|---|---|
| F11 | 实时显示谁调用了谁（消息流向） | 用户 | M3 |
| F12 | 实时显示哪个 Agent 在工作、哪个节点在等待 | 用户 | M3 |
| F13 | 状态显示在菜单栏和主窗口侧边栏，风格简约，不做 3D 星盘或系统灵动岛 | 用户 | M3 |
| F14 | 能看出哪些会话属于同一个项目，以及它们之间的调用关系 | 用户 | M3 |
| F15 | 在 micod 之外直接打开的会话也显示实时状态（需要安装各 Agent 的钩子） | 补充 | 以后 |

### 2.3 会话归集

| ID | 需求 | 来源 | 阶段 |
|---|---|---|---|
| F16 | 按工作区汇总全部 Agent 的会话 | 用户 | M1 |
| F17 | 单独使用某个 Agent 开的会话也自动归入对应工作区 | 用户 | M1 |
| F18 | 自动同步：新会话无需手动导入 | 痛点 | M1 |
| F19 | 跨 Agent 全文搜索 | 痛点 | M1 |
| F20 | 统一的会话阅读视图 | 补充：各家原始格式不同 | M1 |
| F21 | 一键回到原 Agent 继续该会话（在内置终端或系统终端中执行 resume） | 补充 | M1 |
| F22 | 工作区按根目录前缀匹配；必要时按 git remote 地址匹配 | 补充：处理子目录和项目迁移 | M1 |
| F23 | 只读访问各 Agent 的原生存储，不直接写入；删除会话只经由该 Agent 自己的删除命令 | 补充：安全底线；删除为用户要求 | M1 / M4 |
| F24 | Antigravity 第一版只读取标题、工作区和时间，正文稍后解析 | 用户（当前无额度）+ 补充 | M1 |

### 2.4 链路

| ID | 需求 | 来源 | 阶段 |
|---|---|---|---|
| F25 | 同一需求的完整链路合并为一个有名称的链路 | 用户 | M2 |
| F26 | 链路的可视化总览：调用树和泳道图 | 用户 | M3 |
| F27 | 点击任意节点即可进入该 Agent 的对话 | 用户 | M3 |
| F28 | 链路名称由主 Agent 提交方案时给出，用户可修改 | 补充 | M2 |
| F29 | 把外部单独开的会话挂入链路，并自动推荐 | 补充 | 以后（用户确认第一版不做） |

### 2.5 Agent 接入

| ID | 需求 | 来源 | 阶段 |
|---|---|---|---|
| F30 | 支持 Codex、Claude Code、OpenCode 的调用执行 | 用户 | M0/M2 |
| F31 | 支持 Antigravity 的调用执行：实现命令模板，等有额度后再实测 | 用户 | M2（实测延后） |
| F32 | 后续扩展更多 Agent：只改登记表，不改代码 | 用户 | M2 |
| F33 | 默认权限为完全放行，可切换到各 Agent 的 Auto 模式，不做逐条审批 | 用户 | M2 |

### 2.6 会话操作

| ID | 需求 | 来源 | 阶段 |
|---|---|---|---|
| F34 | 在会话页直接发消息：用该 Agent 的无头续接命令执行一轮，回复实时显示，结束后以原生记录为准 | 用户 | M4 |
| F35 | 侧边栏区分多 Agent 编排和子代理：一条编排是一张可折叠的大卡片，折叠后仍能看出是多 Agent 会话；子代理以有序列表列在所属会话下，较多时折叠 | 用户 | M4 |
| F36 | 侧边栏管理工作区（设置、新建、删除）和会话（重命名、移除、删除）；“移除”只在 micod 中隐藏，可在设置中恢复；“删除”经由该 Agent 自己的删除命令 | 用户 | M4 |
| F37 | 由一个 Agent（默认 OpenCode）为会话和编排批量起名，起名用的会话不出现在会话区 | 用户 | M4 |
| F38 | 去掉“阅读 / 终端”切换：右键会话选择在内置终端或系统终端打开 | 用户 | M4 |
| F39 | 会话属于编排时，阅读页右上角显示编排胶囊，点开是紧凑的调用树和泳道图，点节点切换会话 | 用户 | M4 |
| F40 | micod 启动的主会话和子任务自动连接 micod MCP，并附一段“用 micod 委派”的说明，主 Agent 派出的子任务实时出现在侧边栏和泳道图 | 用户 | M4 |

## 3. 工程目录与选型

| 路径 | 职责 |
|---|---|
| `README.md` | 项目简介、运行入口 |
| `AGENTS.md` | 开发约定 |
| `Docs/` | 本计划和各专项规范 |
| `App/Package.swift` | Swift 6、macOS 14+；三个 target |
| `App/Sources/MicodCore/` | 纯 Swift 内核：`Models`、`Persistence`（GRDB + FTS5）、`Registry`（Agent 登记表）、`Runner`（启动子 Agent、解析输出）、`Delegation`（链路、方案、任务）、`Indexing`（各家会话解析器、工作区归类） |
| `App/Sources/MicodCLI/` | 命令行 `micod`：`mcp` 子命令（stdio MCP 服务）、`agents`、`delegate`、`wait`、`cancel`、`plan`、`index`，以及内部使用的 `run-task` |
| `App/Sources/MicodApp/` | 菜单栏、主窗口、方案审核、设置、通知 |
| `App/Tests/MicodCoreTests/` | 解析器 fixture、任务状态流转、偏离检测等核心测试 |
| `Resources/` | `Info.plist.template`、第三方许可证 |
| `Scripts/bundle.sh` | 构建、把 `micod` 打进应用包、签名、安装到 `/Applications` |

依赖（版本以 M0 实测为准，详见 [开源参考](OPEN_SOURCE_REFERENCES.md)）：
- 官方 MCP Swift SDK：stdio 服务端
- GRDB.swift：SQLite、迁移、FTS5
- swift-argument-parser：命令行

其余一律使用 Apple 原生 API：`Process`、FSEvents、Darwin notify、`UNUserNotificationCenter`、SwiftUI。

## 4. 系统架构

```mermaid
flowchart TD
  Main[主 Agent<br/>Claude Code / Codex / OpenCode / Antigravity] -->|MCP 工具或 micod 命令| CLI[micod 进程<br/>mcp / delegate / wait / plan]
  CLI -->|写入任务| DB[(micod.db<br/>SQLite WAL + FTS5)]
  CLI -->|派生独立进程| Runner[micod run-task]
  Runner -->|无头启动| Child[子 Agent 进程]
  Child -->|输出流| Runner
  Runner -->|事件、结果| DB
  Child -.->|嵌套调用| CLI
  Indexer[会话索引器<br/>只读各家原生存储] --> DB
  DB -->|Darwin notify 变更通知| App[micod.app<br/>菜单栏 + 主窗口]
  App -->|确认方案、取消任务| DB
```

- **没有常驻后台服务。** 每个子任务由一个独立的 `micod run-task` 进程执行，结果写入 SQLite（WAL 模式支持多进程读写）。主 Agent 结束不影响已派出的任务。
- **应用只负责读和展示。** 每次写入后，写入方发出 Darwin 通知 `app.micod.changed`，应用收到后刷新；应用打开期间用 FSEvents 增量索引各家会话。应用未运行时，下次启动会补扫。
- 应用写入的只有两类操作：确认或修改方案、取消任务。

## 5. 关键子系统

- **调用协议**：MCP 工具、命令行、任务状态、方案流程、嵌套限制、父会话识别、数据表。见 [DELEGATION_SPEC.md](DELEGATION_SPEC.md)。
- **Agent 接入与会话归集**：登记表格式、各家无头命令、输出解析、权限参数、MCP 注册、原生存储解析、工作区归类。见 [AGENT_INTEGRATION.md](AGENT_INTEGRATION.md)。
- **界面**：菜单栏、主窗口、链路视图、方案审核、设置。见 [UI_UX_SPEC.md](UI_UX_SPEC.md)。

数据目录 `~/Library/Application Support/micod/`：
- `micod.db`：工作区、会话索引、消息全文、链路、方案、任务、事件
- `agents.json`：Agent 登记表（不存在时由 micod 写出内置的默认版本，之后由用户维护）
- `device-settings.json`：默认权限模式、方案默认模式、嵌套上限、子 Agent 前置说明等命令行也要读的本机偏好（窗口尺寸、选中项等界面状态由应用存在 UserDefaults）
- `logs/<task-id>.log`：子 Agent 的原始输出，便于排查

## 6. 里程碑

| 阶段 | 内容 | 验收 |
|---|---|---|
| **M0 可行性验证** | ① Runner：Codex、Claude Code、OpenCode 均能以无头模式新开会话、续接会话，并取得会话 ID 和最终回复；② 最小 MCP 服务（只有 `delegate` 和 `wait`），注册到 Claude Code；③ 验证父会话识别的三种办法，至少一种可用；④ 确认依赖版本和许可证 | 在终端对 Claude Code 说“让 Codex 列出当前目录的文件”。Claude 通过工具拿到结果，`micod.db` 中有一条带父子关系的任务记录。结论写回 [OPEN_SOURCE_REFERENCES.md §4](OPEN_SOURCE_REFERENCES.md) |
| **M1 会话归集** | 四家索引器（Antigravity 仅元数据）、工作区归类、FTS5 搜索、FSEvents 增量同步、主窗口的工作区与会话列表、会话阅读视图、“在终端继续” | 打开 micod，在 CareerHub 下能看到 Claude、Codex、OpenCode 的历史会话，能搜索、能阅读，能跳回终端续聊 |
| **M2 Agent 调 Agent** | 完整工具集和命令行、方案提交（自动和审核两种模式）、方案审核界面、嵌套层数和同类限制、权限模式、Antigravity 命令模板、菜单栏状态 | 完整跑通一条链路：Claude 提交方案 → 用户在方案卡上把一个节点改派给 OpenCode → 确认 → Codex 和 OpenCode 分别执行 → Claude 验收，并续接其中一个子会话追问一轮 |
| **M3 链路视图** | 调用树、泳道图、节点检查器、偏离方案标记、同目录并发提醒、通知 | 对 M2 的链路，两种视图都能看清全过程；点击任意节点可以看到任务说明、结果和完整对话 |
| **M4 会话操作** | F34–F40：发消息、新建会话、侧边栏编排卡片与子代理列表、工作区和会话管理、Agent 起名、右键打开终端、编排胶囊、自动连接 micod MCP | 在 micod 里新建一个 Claude 会话，让它把一项工作派给 OpenCode，子任务实时出现在侧边栏和泳道图；在一个 Claude 会话里发消息并看到回复；侧边栏中 M2 的链路是一张编排卡片，Claude 子代理以有序列表列在会话下；移除、删除、改名、起名、内置和系统终端打开各操作一次 |
| **以后** | 外部会话的实时状态（钩子）、把外部会话挂入链路、Antigravity 正文解析和执行实测、通过 ACP 与 Agent 实时交互（权限确认、中途打断） | 按需排期 |

讨论过但暂未纳入，需要时再评估：各 Agent 额度与用量显示、工作流模板、链路导出为 Markdown 报告、远程 SSH 主机（如 `lab`）上的会话、按节点类型内置的场景模板（参考 agent-cast）。

## 7. 已定默认值

| 项目 | 默认 | 说明 |
|---|---|---|
| 名称 | micod；命令行 `micod`；应用包 `micod.app`；Swift target 前缀 `Micod` | 用户指定 |
| 项目位置 | `/Users/michael.li/Projects/micod` | |
| 嵌套上限 | 2 层（主 → 子 → 孙） | 可在设置中修改 |
| 方案默认模式 | 审核 | 可在设置中改为自动，主 Agent 提交时也可指定 |
| 权限模式 | 完全放行 | 可切换为各 Agent 的 Auto 模式 |
| 开发分工 | Claude 会话负责拆分任务、调用 Codex、审查和提交；Codex 负责写代码 | 用户指定；Codex 通过 `codex-worker` 调用，见 `~/.agents/delegation/codex.md` |
| 全局委派规则 | 不改动 | micod 启动的会话通过临时参数连接 micod 并附委派说明。若要让终端里启动的会话也走 micod，再经用户同意注册 MCP、修改 `~/.claude/CLAUDE.md` 等文件里的 Agent Delegation |
