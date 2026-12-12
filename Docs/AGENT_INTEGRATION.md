# Agent 接入与会话归集 v0.1

> 规定 Agent 登记表、无头运行方式、MCP 注册、原生会话存储的解析与工作区归类。调用协议见 [DELEGATION_SPEC.md](DELEGATION_SPEC.md)。
>
> 本文的命令参数于 2026-12-11 在开发机上用 `--help` 核实，2026-12-12 M0 实际运行确认（Claude Code 2.1.345、codex-cli 0.177.1、opencode 2.5.1；agy 1.5.29 当前无额度，只核对了帮助文本）。实测细节和样本字段见 [OPEN_SOURCE_REFERENCES.md §4](OPEN_SOURCE_REFERENCES.md)。

## 1. 登记表 `agents.json`

每个 Agent 一条记录。Runner、`list_agents` 和设置界面都只读这张表。接入新 Agent 只需追加一条，不改代码。默认版本以常量写在 MicodCore 里，`agents.json` 不存在时写出到 `~/Library/Application Support/micod/agents.json`，之后只读这个文件。

```json
{
  "id": "codex",
  "name": "Codex",
  "executable": "codex",
  "enabled": true,
  "unavailable_reason": null,
  "output": "codex-jsonl",
  "start": ["exec", "--json", "--skip-git-repo-check", "-C", "{cwd}", "{permission}", "{model?:-m}", "-"],
  "resume": ["exec", "resume", "{session_id}", "--json", "--skip-git-repo-check", "{permission}", "{model?:-m}", "-"],
  "permission": {
    "full": ["--dangerously-bypass-approvals-and-sandbox"],
    "auto": ["--approve-for-me"]
  },
  "terminal_resume": ["resume", "{session_id}"],
  "history": "codex"
}
```

- `enabled` 为 `false` 的 Agent 不出现在 `list_agents` 中。`unavailable_reason` 不为空时，Agent 仍会列出但标为不可用，`delegate` 会直接返回这个原因；用于额度暂时用完等情况，在设置中切换。Antigravity 默认填“当前无额度”。
- `output` 指定输出解析器，由代码内置，目前有四个：`claude-stream-json`、`codex-jsonl`、`opencode-json`、`agy-stream-json`。新 Agent 可以复用已有的解析器；如果输出格式不同，就需要新增一个解析器（这是唯一需要改代码的情况）。
- `history` 指定会话索引器，可以为空，为空表示不归集历史会话。
- 占位符：`{cwd}`、`{session_id}`、`{permission}`（展开为当前权限模式对应的参数）、`{model?:-m}`（指定了模型才展开成 `-m <model>`）。任务内容一律写入标准输入后关闭；Codex 模板里的 `-` 是字面量，表示从标准输入读。
- 可执行文件的查找顺序：登记表中的绝对路径 → 用户登录 shell 的 `PATH`（从 `zsh -lc 'command -v …'` 取得）。

## 2. 无头运行

| Agent | 新开会话 | 续接 | 完全放行 | Auto 模式 | 会话 ID 来源 |
|---|---|---|---|---|---|
| Claude Code | `claude -p --output-format stream-json --verbose`（`--verbose` 必须加，否则直接报错） | 加 `--resume <id>`，会话 ID 不变 | `--permission-mode bypassPermissions` | `--permission-mode auto` | 每行都带 `session_id`；`system/init` 一定有 |
| Codex | `codex exec --json --skip-git-repo-check -C <cwd> -` | `codex exec resume <id> --json --skip-git-repo-check -`（没有 `-C`，靠子进程工作目录），线程 ID 不变 | `--dangerously-bypass-approvals-and-sandbox` | `--approve-for-me`（自动审核，配合 workspace-write 沙箱） | 第一行 `thread.started` 的 `thread_id` |
| OpenCode | `opencode run --standalone --format json`（必须加 `--standalone`，见下） | 加 `--session <id>`，会话 ID 不变 | `--auto` | `--auto` | 每行顶层的 `sessionID` |
| Antigravity | `agy -p --output-format stream-json` | `--conversation <id>` | `--dangerously-skip-permissions` | `--mode auto` | `conversation_id`；当前没有额度，待实测（包括能否从 stdin 读任务） |

三家都从标准输入读任务内容。最终回复和错误的取法：

| Agent | 最终回复 | 失败 |
|---|---|---|
| Claude Code | `result` 行，`is_error` 为 false 时取 `result`（其后还可能有 `system/task_summary` 行） | `result` 行 `is_error` 为 true，退出码 1，`result` 即错误说明 |
| Codex | 最后一条 `item.completed` 且 `item.type == agent_message`（`phase == final_answer`） | `turn.failed.error.message` 或顶层 `type == error`；`item.type == error` 只是警告 |
| OpenCode | `step_finish` 且 `reason == stop` 的那一步里累积的 `text` | 顶层 `type == error` 的 `error.message`，退出码 1 |

- **OpenCode 的后台服务**：`opencode run` 默认连接后台服务（`opencode service`）。服务在运行时，MCP 子进程由服务启动，拿不到 Runner 注入的环境变量；`--standalone` 让每次运行使用私有服务，环境变量能正常传到 MCP 子进程。

解析器统一输出以下几种事件，Runner 只关心这些：

| 事件 | 用途 |
|---|---|
| `session(id)` | 写入 `task.child_session_id` |
| `activity(summary)` | 节流后写入 `event`，用于界面显示“正在做什么”，最多每 5 秒一条 |
| `final(text)` | 子 Agent 的最后一条回复，写入 `task.result` |
| `error(message)` | 写入 `task.error` |

- 子进程的工作目录设为任务的 `cwd`。环境变量继承用户登录 shell 的环境，再加上 [DELEGATION_SPEC.md §6](DELEGATION_SPEC.md) 中的 `MICOD_*` 变量。
- 不设置 `--model` 时使用各 Agent 自己的默认模型。
- 退出码非 0 且没有 `final`：状态记为 `failed`，`error` 取原始日志最后 2000 个字符。

## 3. MCP 注册

主 Agent 和子 Agent 都需要能访问 `micod mcp`。设置界面提供“注册到 Agent”的入口：先显示将要执行的命令，用户确认后才执行，并且可以撤销。

| Agent | 注册命令（已核对帮助文本；M0 测试只用临时加载，未写入全局配置） | 临时加载（测试用） |
|---|---|---|
| Claude Code | `claude mcp add --scope user micod -- <micod 路径> mcp` | `claude --mcp-config <file.json>`（`{"mcpServers":{"micod":{"command":…,"args":["mcp"]}}}`） |
| Codex | `codex mcp add micod -- <micod 路径> mcp` | `codex exec -c 'mcp_servers.micod.command="…"' -c 'mcp_servers.micod.args=["mcp"]'` |
| OpenCode | `opencode mcp add --global micod -- <micod 路径> mcp` | 环境变量 `OPENCODE_CONFIG=<file.json>`（`{"mcp":{"micod":{"type":"local","command":[…,"mcp"]}}}`，与全局配置合并） |
| Antigravity | `agy mcp add micod <micod 路径> mcp` | 待实测 |

- MCP 子进程的环境变量：Claude Code 和 OpenCode 把自身环境原样传给 MCP 子进程；Codex 只传白名单（`HOME`、`PATH`、`SHELL`、`TMPDIR`、`USER` 等），其他变量需要在该服务的配置里写 `env_vars = [...]`。因此 `micod mcp` 识别嵌套调用不依赖 `MICOD_*` 环境变量，见 [DELEGATION_SPEC.md §7](DELEGATION_SPEC.md)。
- 三家都会先发 `server/discover`（2026-07-28 新协议的探测），收到 -32601 后回落到 `initialize`。
- 阻塞时长：Codex 的 MCP 工具调用超过 300 秒报超时；Claude Code、OpenCode 阻塞 590 秒正常返回。`wait` 的上限据此定为 280 秒。
- `micod` 可执行文件放在应用包的 `Contents/Helpers/micod` 中。设置里的“安装命令行工具”会在 `~/.local/bin/micod` 建立软链接。
- 只新增 micod 自己的条目，不修改、不删除用户已有的配置项（例如现有的 Vibe Island 和 herdr 钩子）。

## 4. 会话索引器

只读访问原生存储。SQLite 来源以 `mode=ro` 打开，不加写锁；文件来源按修改时间增量读取。

| Agent | 来源 | 会话 ID | 工作目录 | 标题 | 父子关系 |
|---|---|---|---|---|---|
| Claude Code | `~/.claude/projects/<编码路径>/<id>.jsonl` | 文件名，或行内的 `sessionId` | 行内的 `cwd` | 首条用户消息（截断） | `<id>/subagents/agent-*.jsonl` |
| Codex | `~/.codex/sessions/年/月/日/rollout-*.jsonl`；元数据优先取 `~/.codex/state_5.sqlite` 的 `threads` 表 | `threads.id` | `threads.cwd` | `threads.title` 或 `first_user_message` | `threads.attached_thread_parent_id` |
| OpenCode | `~/.local/share/opencode/opencode.db`：`session_v2` 表，消息在 `session_message`、`session_part` 表 | `session_v2.id` | `directory` | `title` | `parent_id` |
| Antigravity | 两处、结构相同，都要读：`~/.gemini/antigravity/conversation_summaries.db`（桌面应用和 IDE，开发机上有 109 条）和 `~/.gemini/antigravity-cli/conversation_summaries.db`（`agy` 命令行，8 条），均为 `conversation_summaries` 表 | `conversation_id` | `workspace_uris`（`file://` URI 列表） | `title` | `parent_conversation_id` |

- Claude Code 桌面应用和 Codex 桌面应用的会话与命令行共用上述存储，不需要单独处理。
- 数据库文件名里带的版本号（如 `state_5`）一旦变化，索引器要按“文件不存在”处理：在设置里显示“该 Agent 的存储格式已变化”，同时不影响其他 Agent。
- Antigravity 的对话正文在上述两个目录各自的 `conversations/<id>.db` 中，以 protobuf 存储，第一版不解析，阅读视图只显示元数据和“在终端继续”。需要时可以参考 Codeg 的 `codeg-history/src/parsers/antigravity`（Apache-2.0）。
- 统一消息模型：`role`（user / assistant / tool）、`kind`（text / tool_call / tool_result / thinking）、`text`、`ts`。工具调用只保留名称和简短参数摘要，工具结果截断到 4000 个字符，以免索引膨胀。
- 解析失败的会话只跳过该条，并在设置的“索引状态”里计数，不中断整体索引。
- 每个解析器配一份精简的真实样本 fixture（去除个人内容后放进 `App/Tests/MicodCoreTests/Fixtures/`）。

## 5. 增量同步

- 应用运行时用 FSEvents 监听：`~/.claude/projects`、`~/.codex/sessions`、`~/.codex/state_5.sqlite*`、`~/.local/share/opencode/opencode.db*`、`~/.gemini/antigravity/conversation_summaries.db*`、`~/.gemini/antigravity-cli/conversation_summaries.db*`。事件做 2 秒防抖后增量处理。
- 每个来源记录上次处理到的位置：文件来源记 `(路径, 修改时间, 已读字节数)`，SQLite 来源记各表的最大更新时间。
- 应用启动时补扫一次。`micod index` 命令可以手动全量或增量索引。

## 6. 工作区归类

- 工作区 = 名称 + 根目录列表 + git remote 列表。
- 会话的 `cwd` 落在某个根目录内（前缀匹配，取最长匹配），就归入该工作区。否则用 `cwd` 所在仓库的 `origin` 地址匹配工作区的 git remote 列表。仍未匹配，则归入“未归类”。
- 首次启动时，按已有会话的 `cwd` 列出常用目录，用户勾选后即生成工作区；之后可以随时增删根目录和重命名。
- 一个工作区可以包含多个根目录，例如前后端分属两个仓库的情况。

## 7. 在终端继续

在 Ghostty 中新开一个标签页，切到会话的 `cwd`，执行登记表的 `terminal_resume`：

| Agent | 命令（M0 已核对帮助文本，M1 实现时在终端实跑确认） |
|---|---|
| Claude Code | `claude --resume <id>` |
| Codex | `codex resume <id>` |
| OpenCode | `opencode --session <id>` |
| Antigravity | `agy --conversation <id>` |

打开 Ghostty 标签页的做法参考开发机上 `~/.local/bin/codex-worker` 的 `launch_in_ghostty`（AppleScript）。没有安装 Ghostty 时改用 Terminal.app。
