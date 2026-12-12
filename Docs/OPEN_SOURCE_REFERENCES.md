# micod 开源参考与依赖 v0.1

> 2026-12-11 调研，2026-12-12 M0 实测后更新 §2、§4。Star 数只反映调研当天的状态，不代表成熟度结论。

## 1. 产品参考

| 项目 | 许可证 | 借鉴什么 | 不借鉴什么 |
|---|---|---|---|
| [spacering-net/codeg](https://github.com/spacering-net/codeg)（v0.54.0，Rust + Tauri） | Apache-2.0，可以参考代码，须保留版权声明 | 委派工具的设计：异步派出 + 等待 + 续接 + 取消（`codeg-mcp/src/tool_schema.json`）；四家会话解析器（`codeg-history/src/parsers/`，特别是 Antigravity）；父子会话字段；“计划”的步骤结构和 Show me first 确认交互 | 个人助手层（大脑、人格、记忆）、看板、浏览器和电脑操控 |
| [stablyai/orca](https://github.com/stablyai/orca) | MIT | 子 Agent 汇报时唤醒总指挥的事件驱动思路、嵌套层数上限、每个子 Agent 单独指定 Agent 和模型 | worktree 编排、运行（Run）和邮箱（mailbox）模型 |
| [AFangTeam/TriBody-Agents](https://github.com/AFangTeam/TriBody-Agents) | MIT | “派单 / 回执”的事件表达、任务说明的四段结构（原话、目标与不做的事、验收标准、已核实证据） | 3D 星盘、额度关口、要求 Agent 自己上报事件的方式 |
| [KKKKhazix/khazix-skills · agent-cast](https://github.com/KKKKhazix/khazix-skills/tree/main/agent-cast) | MIT | 用登记表描述各家命令；子 Agent 回复的固定格式；用环境变量阻止递归调用；跳过自身；用模拟 Agent 跑测试 | 内置场景模板、只读快照比对（本项目默认完全放行） |
| [卡兹克：Claude、GPT 和 Gemini 协同](https://x.com/Khazix0918/status/2124680457623425334)（文章） | — | 按模型特长分工；小活不派；独立出方案时不给对方看自己的草稿；子 Agent 结论先核实再用。这些写进 MCP instructions（DELEGATION_SPEC §2） | 具体的模型性格判断，由用户按自己的体验写进全局规则 |
| Vibe Island（用户已安装） | — | 菜单栏 / 刘海屏常驻状态、一键跳回终端的使用体验 | 无法体现项目归属和调用关系，这正是 micod 要补上的 |
| [Octane0411/open-vibe-island](https://github.com/Octane0411/open-vibe-island) | GPL-3.0，**只借鉴思路，不复制代码** | 各家 Agent 的钩子接法（留给“以后”的外部会话实时状态）、跳回终端的思路 | 灵动岛形态 |
| [realfishsam/agent-notch](https://github.com/realfishsam/agent-notch) | MIT | 不装钩子的兜底检测（进程 + 会话文件写入时间）、子会话折叠在父会话下 | 刘海屏形态 |
| Caby（本机 `/Users/michael.li/Projects/Caby`） | 自有项目 | 原生 Markdown 渲染与代码高亮、`bundle.sh` 打包签名流程、SQLite 持久化习惯、AGENTS.md 开发约定 | 划词、OCR 等与本项目无关的部分 |
| 开发机上的 `~/.local/bin/*-worker` | 自有脚本 | 各家无头调用的参数、续接会话、在 Ghostty 中打开标签页 | 默认完全放行以外的权限包装 |

## 2. 依赖

| 依赖 | 许可证 | 固定版本（M0） | 用途 |
|---|---|---|---|
| [modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk) | Apache-2.0（正在从 MIT 迁移，部分贡献仍是 MIT） | 0.12.1（不用 1.0.0-rc.1：它要求 macOS 15） | `micod mcp` 的 stdio 服务端 |
| [groue/GRDB.swift](https://github.com/groue/GRDB.swift) | MIT | 7.12.1 | SQLite、迁移、WAL、FTS5 |
| [apple/swift-argument-parser](https://github.com/apple/swift-argument-parser) | Apache-2.0 | 1.8.2 | `micod` 的子命令 |
| [migueldeicaza/SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) | MIT | 1.10.1（1.12 起带 `.metal` 着色器，只装 Command Line Tools 编译不了；1.99.x 用到 26.5 SDK 没有的 `RawSpan.load`） | 内置终端（`LocalProcessTerminalView`），用户 2026-12-12 同意引入 |

四个依赖都在 `Package.swift` 里用 `exact:` 固定。Agent 图标（`Resources/AgentIcons/*.svg`）取自 codeg 的 `docs/images/agents/`（Apache-2.0，许可证与出处见 `Resources/Licenses/codeg.txt`；各家标志归其所有者，只用来标识对应的 Agent），用 `NSImage` 直接加载 SVG，单色图按模板图渲染。swift-sdk 带进来的间接依赖：swift-nio 2.106.0、swift-log 1.18.0、swift-system 1.9.1、swift-atomics 1.3.1、swift-collections 1.7.7（均为 Apache-2.0），mattt/eventsource 1.6.1（MIT）。打包时把这些许可证一并放进 `Resources/Licenses`。

不引入其他依赖。终端模拟用 SwiftTerm，不嵌入 Ghostty（没有可直接嵌入的库，要从 Zig 源码编译 GhosttyKit）。进程管理用 Foundation `Process` / `posix_spawn`，文件监听用 FSEvents，跨进程通知用 Darwin notify，通知用 `UNUserNotificationCenter`，界面用 SwiftUI + AppKit。调用树的布局按 §3 的规则自己实现，不引入图布局库。

## 3. 调用树布局

调用树是一棵树，不是一般的图（续接的多轮已经合并成一个节点），所以使用简单的分层树布局：
- 深度决定列；
- 同一父节点的子节点按开始时间从上到下排列；
- 父节点在垂直方向上居中于它的子节点。

新增节点只追加，不移动已有节点。没有必要引入 dagre 或 elk 之类的通用图布局库。

## 4. M0 实测记录

2026-12-12，开发机 macOS 27.2，Swift 6.4.2（Command Line Tools，默认 SDK 27.2），Claude Code 2.1.345、codex-cli 0.177.1、opencode 2.5.1。

**编译**：三个依赖在 macOS 14 部署目标下用默认 SDK（27.2）`swift build` / `swift test`（Swift Testing）通过，CLI 不涉及 Caby 遇到的 SwiftUI 宏问题；M1 加入界面后再确认是否需要改用 26.5 SDK。

**无头运行**（新开、续接、取会话 ID、取最终回复、失败输出，三家全部跑通）：
- Claude Code：`-p --output-format stream-json` 必须同时加 `--verbose`。每行带 `session_id`；续接后 ID 不变。最终回复在 `result` 行的 `result` 字段；失败时同一行 `is_error: true`、退出码 1。用户的 SessionStart 钩子在无头模式下也会运行（`system/hook_*` 行）。
- Codex：首行 `{"type":"thread.started","thread_id":…}`；续接后 ID 不变。回复是 `item.completed` 中 `type: agent_message` 的项，最终一条 `phase: final_answer`；命令和 MCP 调用分别是 `command_execution`、`mcp_tool_call` 项。失败是 `turn.failed` / 顶层 `error`，退出码 1。不在 git 仓库内需要 `--skip-git-repo-check`。
- OpenCode：每行顶层 `sessionID`（`ses_…`），事件为 `step_start`、`text`、`tool_use`、`step_finish`（`reason: tool-calls / stop`）、`error`。会话记录在 `opencode.db` 的 `session_v2.directory` 为进程工作目录。默认连接后台服务，需加 `--standalone`（见 AGENT_INTEGRATION §2）。
- 精简后的样本放在 `App/Tests/MicodCoreTests/Fixtures/`。

**MCP 客户端行为**（用一个记录全部请求的探针服务实测）：
- 三家都先发 `server/discover`，收到 -32601 后回落到 `initialize`（Claude、OpenCode 用 2025-11-25，Codex 用 2025-06-18）。
- swift-sdk 0.12.1 把 `ClientCapabilities.experimental` 声明为 `[String: String]`，Codex 发来的是 `{"codex/auth-change": {}}`，解码失败导致连接不上。处理：`micod mcp` 用一个包装 `StdioTransport` 的 Transport，在交给 SDK 前删掉 `initialize` 请求里的 `capabilities.experimental`。1.0.0-rc.1 已改成 `[String: Value]`，但要求 macOS 15。
- 环境变量：Claude、OpenCode 原样传给 MCP 子进程；Codex 只传白名单（`HOME`、`LOGNAME`、`PATH`、`SHELL`、`TMPDIR`、`USER` 等），可用 `env_vars` 配置放行。
- 工具调用阻塞上限：Codex 300 秒（超时报错并发送 `notifications/cancelled`）；Claude、OpenCode 590 秒正常。

**父会话识别**：原计划的三种办法都不需要。三家都能直接拿到调用方会话 ID，采用办法见 DELEGATION_SPEC §7：Claude Code 用环境变量 `CLAUDE_CODE_SESSION_ID`；Codex 用 `tools/call` 的 `_meta.threadId`；OpenCode 用 `_meta["ai.opencode/sessionID"]`。调用方 Agent 由 `initialize` 的 `clientInfo.name` 判断。SessionStart 钩子映射和“最近会话文件”兜底不实现。

**验收**：通过。均在临时 `MICOD_HOME` 下用真实 Agent 运行：
- 主验收：`claude -p --mcp-config`（临时加载 micod）收到“让 Codex 列出当前目录的文件”，调用 `delegate(agent: codex)` 和 `wait`，拿到 Codex 的 `ls -la` 结果。`micod.db` 中链路 `root_agent = claude`、`root_session_id` 与任务 `parent_session_id` 都等于该 Claude 会话 ID，任务 `child_session_id` 为 Codex 线程 ID，事件依次为 delegated → started → session_bound → activity → finished。注意：用户全局 `~/.claude/CLAUDE.md` 的 Agent Delegation 规则会让 Claude 改用 `codex-worker`，验收时用 `--append-system-prompt` 指定使用 micod 工具；全局规则按 PLAN §7 在 M2 后再改。
- 命令行 `micod delegate` / `wait`：Claude、OpenCode、Codex 各新开一轮并续接一轮，续接后子会话 ID 不变，回复正确。
- Codex 和 OpenCode 作为主 Agent 调用 micod：均连接成功（Codex 依赖上面的 initialize 兼容处理），链路的 `root_session_id` 分别为 Codex 线程 ID 和 OpenCode 会话 ID。
- 嵌套调用（子 Agent 再调 micod）需要子 Agent 能加载 micod MCP，留到 M2 验收。

**未解决 / 待实测**：
- Antigravity：无额度，无头输出、stdin 输入、MCP 注册和会话 ID 来源均待实测；登记表中默认标为不可用。
- “在终端继续”的四条命令只核对了帮助文本，M1 实现时实跑。
- 全局注册命令（AGENT_INTEGRATION §3）未执行，M0 只用临时加载；正式注册在设置界面经用户确认后执行。
