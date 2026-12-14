# Agent 接入与会话归集 v0.1

> 规定 Agent 登记表、无头运行方式、MCP 注册、原生会话存储的解析与工作区归类。调用协议见 [DELEGATION_SPEC.md](DELEGATION_SPEC.md)。
>
> 本文的命令参数于 2026-12-11 在开发机上用 `--help` 核实，2026-12-12 M0 实际运行确认，会话存储格式于同日 M1 核对（Claude Code 2.1.345、codex-cli 0.177.1、opencode 2.5.1；agy 1.5.29 当前无额度，只核对了帮助文本）。实测细节和样本字段见 [OPEN_SOURCE_REFERENCES.md §4](OPEN_SOURCE_REFERENCES.md)。

## 1. 登记表 `agents.json`

每个 Agent 一条记录。Runner、`list_agents` 和设置界面都只读这张表。接入新 Agent 只需追加一条，不改代码。默认版本以常量写在 MicodCore 里，`agents.json` 不存在时写出到 `~/Library/Application Support/micod/agents.json`，旧登记表缺少的模型、思考强度、删除参数与 MCP 挂载模板在读取时从内置模板补齐。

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
  "terminal_resume": ["resume", "{session_id}"]
}
```

- `enabled` 为 `false` 的 Agent 不出现在 `list_agents` 中。`unavailable_reason` 不为空时，Agent 仍会列出但标为不可用，`delegate` 会直接返回这个原因；用于额度暂时用完等情况，在设置中切换。Antigravity 默认填“当前无额度”。
- `output` 指定输出解析器，由代码内置，目前有四个：`claude-stream-json`、`codex-jsonl`、`opencode-json`、`agy-stream-json`。新 Agent 可以复用已有的解析器；如果输出格式不同，就需要新增一个解析器（这是唯一需要改代码的情况）。
- `delete` 是删除命令的参数模板。Codex 用 `delete --force <id>`，OpenCode 用 `session delete <id>` 并删除子会话，Antigravity 仅对 CLI 存储用 `conversations clean <id> --yes`。Claude Code 的 `{trash}` 将主文件和同名目录或单个子代理的 JSONL 与元数据移到废纸篓。仅在用户确认后执行，成功后同步对应来源。
- 会话索引器按 Agent ID 内置（Claude Code、Codex、OpenCode、Antigravity 各一个，见 §4），不由登记表配置。
- `mcp` 和 `mcp_env` 是 micod 启动 Agent 时临时挂上 micod MCP 的参数和环境变量模板，见 §3。
- 占位符：`{cwd}`、`{session_id}`、`{permission}`（展开为当前权限模式对应的参数）、`{model?:-m}`（指定了模型才展开成 `-m <model>`）。任务内容一律写入标准输入后关闭；Codex 模板里的 `-` 是字面量，表示从标准输入读。
- 可执行文件的查找顺序：登记表中的绝对路径 → 用户登录 shell 的 `PATH`（从 `zsh -lc 'command -v …'` 取得）。

## 2. 无头运行

阅读页首条消息使用 `start` 模板并绑定输出中的会话 ID，后续使用 `resume`。两者都在会话工作目录从 stdin 传入原文，复用输出解析器，不加前置说明，发送本身不创建任务或链路。

| Agent | 新开会话 | 续接 | 完全放行 | Auto 模式 | 会话 ID 来源 |
|---|---|---|---|---|---|
| Claude Code | `claude -p --output-format stream-json --verbose`（`--verbose` 必须加，否则直接报错） | 加 `--resume <id>`，会话 ID 不变 | `--permission-mode bypassPermissions` | `--permission-mode auto` | 每行都带 `session_id`；`system/init` 一定有 |
| Codex | `codex exec --json --skip-git-repo-check -C <cwd> -` | `codex exec resume <id> --json --skip-git-repo-check -`（没有 `-C`，靠子进程工作目录），线程 ID 不变 | `--dangerously-bypass-approvals-and-sandbox` | `--approve-for-me`（自动审核，配合 workspace-write 沙箱） | 第一行 `thread.started` 的 `thread_id` |
| OpenCode | `opencode run --standalone --format json`（必须加 `--standalone`，见下） | 加 `--session <id>`，会话 ID 不变 | `--auto` | `--auto` | 每行顶层的 `sessionID` |
| Antigravity | `agy -p --output-format stream-json` | `--conversation <id>` | `--dangerously-skip-permissions` | `--mode auto` | `conversation_id`；当前没有额度，待实测（包括能否从 stdin 读任务） |

阅读页只通过原生命令改变历史或文件，保留源会话。用户消息的 `fork_after_id` 指向上一轮结束位置，`checkpoint_id` 指向本轮文件检查点。

- Claude Code 在 `--resume` 基础上加 `--resume-session-at <上条 assistant UUID> --fork-session`。仅向阅读页启动的 Claude 进程传入 `CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING=1`。有匹配的 `file-history-snapshot` 时，确认后单独运行 `claude -p --resume <id> --rewind-files <user UUID>`，不传 prompt。
- Codex 通过 `codex app-server --listen stdio://` 的 `thread/fork` 传入上一轮完成事件的 `lastTurnId`，再用 `exec resume` 续接返回的新线程。
- OpenCode 的 `run --session <id> --fork` 只复制完整会话。Antigravity 暂无历史操作。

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

### 跨应用续接

- Claude Code 实测，交互 CLI 开着时 `-p --resume` 可以成功写入，但原进程下一轮仍从旧父节点写起，JSONL 出现两个相同 `parentUuid` 的分支。退出 CLI、从 micod 追加再重开 CLI，能读到新消息。桌面端的会话列表与 CLI 不完全相同，不能假定它能搜到 CLI 会话或自动刷新。检查 `~/.claude/sessions/*.json` 中的 `sessionId` 和存活的 PID，按 `entrypoint` 区分桌面端和 CLI。
- Codex 实测，CLI 占用时 `exec resume` 报 `already has an active writer` 并退出。CLI 重开可读到 micod 创建的对话。app-server 可能在 CLI 退出后继续持有写锁。用 `lsof` 查 Codex 是否打开 `~/.codex/thread-writer-locks/<id>.lock`，仅有文件不代表占用。
- 打开会话、应用回到前台、原地追加前和启动终端前检查，Claude 恢复文件前也检查。检测到占用时阻止写入，不终止外部进程。检测是当前时点的快照，不保证跨进程互斥。OpenCode 和 Antigravity 暂无外部占用检测。

### 输入补全与本地能力

- 文件来自会话工作目录。Git 工作树用 `git ls-files --cached --others --exclude-standard -z`，最多读取 1 MiB、列出 1 万项。其他目录最多遍历 1 万项。插入相对路径 `@path`，含空格时加引号。micod 不展开文件内容，读取由 Agent 决定。
- Claude 读取用户和项目 `.claude/{commands,skills}`、已启用的本地插件。实测 `-p` 展开 `/stop-slop` 并识别 `@AGENTS.md`。索引把 Skill 的命令名与参数还原为用户消息，跳过注入的 Skill 正文。MCP 来自 `~/.claude.json` 和 `.mcp.json`。
- Codex 读取用户 `.codex/skills`、用户和项目 `.agents/skills`、`~/.codex/config.toml` 声明的 MCP 与已启用插件缓存。实测 `exec` 收到 `$stop-slop` 后读取对应 SKILL.md 和引用文件。
- OpenCode 读取用户 `.config/opencode/skills`、项目 `.opencode/skills` 和两级 `.agents/skills`、`.claude/skills`，从 `opencode.json(c)` 提取 MCP。实测 `run --standalone` 收到 `/stop-slop` 后由模型调用 skill 工具。Codex 和 OpenCode 的提示由模型识别，不保证强制执行，不列交互式专用命令。
- Antigravity 读取 `~/.gemini/config/{skills,mcp_config.json}`、两级 `.agents/skills` 和项目 `.agent/skills`。无头执行待实测。能力列表只反映本机静态配置，不代表 MCP 已连接。

## 3. MCP 挂载与注册

micod 启动的 Agent 进程默认临时挂上 `micod mcp`，不写各 Agent 的全局配置：会话页发消息、新建会话，以及还能继续委派的子任务（深度小于嵌套上限）。命名会话不挂。挂载方式写在登记表的 `mcp`（追加的参数，Codex 放在末尾的 `-` 之前）和 `mcp_env`（追加的环境变量）中，占位符 `{micod}` 为 micod 可执行文件（App 内是 `Contents/Helpers/micod`，命令行进程是自身），`{instructions}` 为一段固定说明，`{instructions_file}` 为写有该说明的 `session-instructions.md`。替换时转义反斜杠、引号和换行，以便放进 JSON 或 TOML 字符串。

固定说明告诉 Agent：本会话由 micod 启动，需要其他 Agent 参与时用 micod 的工具，不用 `~/.agents/delegation` 指南里的 `*-worker` 脚本。用户全局规则会把委派引向这些脚本，M0 验收时不加说明的 Claude 改用了 `codex-worker`。

| Agent | micod 启动时临时挂载（2026-12-12 实测） | 注册到全局配置（设置界面，用户确认后执行） |
|---|---|---|
| Claude Code | `--mcp-config '{"mcpServers":{"micod":{"command":…,"args":["mcp"]}}}' --append-system-prompt-file <说明文件>` | `claude mcp add --scope user micod -- <micod 路径> mcp` |
| Codex | `-c 'mcp_servers.micod.command="…"' -c 'mcp_servers.micod.args=["mcp"]' -c 'developer_instructions="…"'`（0.177 标注 `-c` 已弃用，但仍生效） | `codex mcp add micod -- <micod 路径> mcp` |
| OpenCode | 环境变量 `OPENCODE_CONFIG_CONTENT='{"mcp":{"servers":{"micod":{"type":"local","command":[…,"mcp"]}}},"instructions":[<说明文件>]}'`，与全局配置合并 | `opencode mcp add --global micod -- <micod 路径> mcp` |
| Antigravity | 待实测 | `agy mcp add micod <micod 路径> mcp` |

- 实测：Claude Code 与 OpenCode 真实运行时都能看到 micod 的 6 个工具和说明；Codex 用 `codex -c … mcp list` 确认配置生效，真实运行待额度恢复后实测。OpenCode 2.x 的 `mcp add` 写入 `mcp.servers.<name>`，micod 用同样的结构；`opencode mcp list` 看不到环境变量和项目里的配置，要用 `run --standalone` 验证。
- Claude Code 默认开启 `--system-prompt-snapshot`：记录会话首轮的系统提示，之后续接时原样发送。因此在终端里开始、再到 micod 续聊的 Claude 会话能用 micod 的工具，但收不到这段说明；在 micod 里新建的会话不受影响。
- 只有希望终端里直接启动的会话也能委派时，才需要注册到全局配置：设置界面先显示将要执行的命令，用户确认后才执行，并且可以撤销。
- MCP 子进程的环境变量：Claude Code 和 OpenCode 把自身环境原样传给 MCP 子进程；Codex 只传白名单（`HOME`、`PATH`、`SHELL`、`TMPDIR`、`USER` 等），其他变量需要在该服务的配置里写 `env_vars = [...]`。因此 `micod mcp` 识别嵌套调用不依赖 `MICOD_*` 环境变量，见 [DELEGATION_SPEC.md §7](DELEGATION_SPEC.md)。
- 三家都会先发 `server/discover`（2026-07-28 新协议的探测），收到 -32601 后回落到 `initialize`。
- 阻塞时长：Codex 的 MCP 工具调用超过 300 秒报超时；Claude Code、OpenCode 阻塞 590 秒正常返回。`wait` 的上限据此定为 280 秒。
- `micod` 可执行文件放在应用包的 `Contents/Helpers/micod` 中。设置里的“安装命令行工具”会在 `~/.local/bin/micod` 建立软链接。
- 只新增 micod 自己的条目，不修改、不删除用户已有的配置项（例如现有的 Vibe Island 和 herdr 钩子）。
- 撤销注册：Claude Code 用 `claude mcp remove --scope user micod`，Codex 用 `codex mcp remove micod`，Antigravity 用 `agy mcp remove micod`。OpenCode 没有 `mcp remove` 子命令，设置页只显示配置文件位置，由用户手动删除 `mcp.micod`。
- 注册状态只读检测：Claude 看 `~/.claude.json` 的 `mcpServers.micod`，Codex 看 `~/.codex/config.toml` 的 `[mcp_servers.micod]`，OpenCode 看 `~/.config/opencode/opencode.json(c)` 的 `mcp.micod`，Antigravity 看 `agy mcp list` 的输出（待实测）。

## 4. 会话索引器

只读访问原生存储。SQLite 来源以 `file:<路径>?mode=ro` 的 URI 打开，不加写锁，每轮同步用完即关；文件来源按修改时间和大小判断是否变化。以下规则于 2026-12-12 M1 按开发机上的真实存储核对。

| Agent | 来源 | 会话 ID | 工作目录 | 标题 | 父子关系 |
|---|---|---|---|---|---|
| Claude Code | `~/.claude/projects/<编码路径>/<id>.jsonl` | 文件名 | 文件中第一个非空 `cwd` | 最后一条 `custom-title` > 最后一条 `summary` > 首条用户消息首行（截断 80 字） | 子代理在 `<id>/subagents/agent-<agentId>.jsonl`，ID 记为 `<id>/<agentId>`，标题取同名 `.meta.json` 的 `description` |
| Codex | `~/.codex/state_5.sqlite` 的 `threads` 表 + `rollout_path` 指向的 JSONL | `threads.id` | `threads.cwd` | `name` > `title` > `first_user_message` > 子代理的 `agent_path` 末段或 `agent_nickname` | 优先取 `source.subagent.thread_spawn.parent_thread_id`，缺失时取 `attached_thread_parent_id` |
| OpenCode | `~/.local/share/opencode/opencode.db`：`session_v2`、`session_message`、`session_part` 三张表 | `session_v2.id` | `directory` | `title` | `parent_id` |
| Antigravity | `~/.gemini/antigravity/conversation_summaries.db`（桌面应用和 IDE）和 `~/.gemini/antigravity-cli/conversation_summaries.db`（`agy` 命令行），都是 `conversation_summaries` 表 | `conversation_id` | `workspace_uris`（JSON 数组的 `file://` URI）的第一个 | `title`，为空取 `preview` 首行 | `parent_conversation_id`（空串表示无） |

- 会话在 micod 中的 ID 为 `<agent>:<原生 ID>`，agent 取登记表的 id（Antigravity 为 `agy`）。
- micod 派出的子会话（task 表中的 `child_session_id`），首条消息以子 Agent 前置说明开头，标题改用链路中的节点标题（方案节点标题，没有方案时取任务说明的第一句），与调用树一致。
- 原生归档与 micod 的移除记录分开保存。Claude 桌面端只读 `~/Library/Application Support/Claude/claude-code-sessions/<账号>/<组织>/local_*.json`，`isArchived` 同时作用于 `cliSessionId` 和 `priorCliSessionIds`。单个元数据文件不可读时跳过该文件，继续索引其他记录。不把 `spawnedFrom` 分叉当作子代理。纯 CLI 会话没有归档标记。
- Codex 读取 `threads.archived`，OpenCode 以 `session_v2.time_archived` 非空为已归档。每次同步重新判断，正文未变也更新。Antigravity 两个库的 `status` 和二进制 `raw_summary` 未找到可确认的归档标记，暂不推断。
- 从可见根会话递归纳入原生子代理。父会话缺失、被移除或归档时，整支子代理不可见。取消归档后仍尊重 micod 的移除记录。
- Claude 被续接或分叉出的会话会复制子代理记录，agentId 会重复，所以子代理的原生 ID 带上父会话 ID。
- 统一消息模型：`role`（user / assistant / tool）、`kind`（text / tool_call / tool_result / thinking）、`text`、`ts`。工具调用只保留名称和简短参数摘要（优先取 command、cmd、file_path、path、pattern、query、description，截断 200 字），工具结果截断到 4000 个字符，以免索引膨胀。
- 用户消息去除独占一行的 `pasted_content` 包装标签，保留粘贴正文。
- 各家消息的取舍：
  - **Claude**：只看 `type` 为 user / assistant 的行；跳过 `isMeta`、`isCompactSummary`、主会话文件中的 `isSidechain` 行，以及以 `<command-name>`、`<command-message>`、`<local-command-` 开头的用户行；以 `<task-notification>`、`<system-reminder>` 开头的用户行是 Claude Code 注入的通知，记为工具结果，不作为用户消息；空的 thinking（真实数据中常见，只有签名）不入库。体积很大的 `attachment`、`api-request` 行先按顶层 `type` 字段预判，不做 JSON 解码。
  - **Codex**：只看 `response_item` 行。用户消息按 `internal_chat_message_metadata_passthrough.content_item_kinds` 保留 `user.text` 和 `user.image`。没有该字段的旧数据跳过 AGENTS.md、环境上下文、权限说明等段。同一条用户消息的各段按顺序合并，图片显示为 `[图片]`，去掉图片包装标签。上一轮 `task_complete` 的 `turn_id` 作为整条消息的分叉锚点。`reasoning` 只取 `summary` 文本（只有加密内容时跳过）。`function_call` / `custom_tool_call` 为工具调用，对应的 `*_output` 为工具结果。子代理之间的 `agent_message` 是加密的，跳过。
  - **OpenCode**：`session_message` 中 type 为 user 的取 `data.text`；assistant 的正文在 `session_part`：`text`、`reasoning`、`tool`（`state.input` 为调用，`state.content` 或 `state.output` 为结果）。`synthetic`、`system`、`idle` 类型跳过。
  - **Antigravity**：只取元数据。桌面应用未运行时，库是 WAL 格式但没有 `-shm` / `-wal` 文件，`mode=ro` 打开会报 SQLITE_CANTOPEN，此时改用 `immutable=1` 打开。对话正文在两个目录各自的 `conversations/<id>.db` 中，以 protobuf 存储，第一版不解析；需要时可以参考 Codeg 的 `codeg-history/src/parsers/antigravity`（Apache-2.0）。
- 存储文件不存在：视为未安装该 Agent，不算错误。文件存在但表或列不存在（例如文件名里的版本号 `state_5` 变了）：在设置的“索引”页显示“该 Agent 的存储格式已变化”，不影响其他 Agent。
- 单个会话解析失败只跳过该条，并在“索引”页计数，不中断整体索引。来源中已不存在的会话从索引中删除。
- 每个解析器配一份精简的真实样本 fixture（去除个人内容），放在 `App/Tests/MicodCoreTests/Fixtures/stores/`。

## 5. 增量同步

- 应用运行时用 FSEvents 监听：`~/.claude/projects`、Claude 桌面端的 `claude-code-sessions`、`~/.codex/sessions`，以及 `state_5.sqlite`、`opencode.db`、两个 `conversation_summaries.db` 所在目录中这些库文件及其 `-wal` / `-shm` 的变化。事件做 2 秒防抖后增量处理。
- 增量判断：
  - JSONL 文件记录 `(路径, 修改时间, 大小)`，有变化就整文件重新解析，替换该会话的消息。不按字节偏移追加解析：标题、cwd 可能出现在文件任意位置，整文件重解析更简单，速度也足够。
  - Codex 每轮读取整张 `threads` 表（只有元数据，很快），rollout 文件按上一条判断。
  - OpenCode 按会话的 `time_updated` 是否比已索引的新来判断。
  - Antigravity 每轮读取元数据。
- 每个会话的写入单独成一个事务，避免长时间阻塞 `run-task` 进程的写入。一轮同步结束后，如果有变化，只发一次 `app.micod.changed`。
- 实测：开发机首轮全量索引约 10 秒（Claude 147、Codex 210、OpenCode 15、Antigravity 109 个会话，共 3 万条消息），无变化的增量轮次低于 0.1 秒。
- 应用启动时补扫一次。`micod index [--full]` 命令可以手动增量或全量索引。
- 全文搜索使用 FTS5 的 `trigram` 分词（unicode61 不切中文）。查询不足 3 个字符时，trigram 无法匹配，改为对正文做 `instr` 扫描。

### 标题来源与自动起名

- Claude 的自定义标题、摘要和子代理描述，Codex 的 `name`，OpenCode、Antigravity 的 `title` 记为原生标题。其他回退标题和未命名的编排可自动起名，micod 委派会话沿用节点标题。
- 索引同步后选择最近 30 天内活动的待命名项，每次最多 20 项。会话首选自己的 Agent，编排首选根会话的 Agent。首选不支持无痕起名或不可用时，取顺位中首个可用者。首选相同的项目合为一批。
- 自动起名、立即起名和重新起名共用顺位。执行失败或结果校验失败时，原批次按顺位从上到下交给其他可用 Agent，每批每家最多一次。已成功的批次保留。某批全部失败时汇总各家错误并暂停自动起名。
- 用实际执行者的 `start` 模板、Auto 权限和起名专用设置，在 micod 数据目录的 `naming/` 下执行。Claude Code 默认模型 `haiku`，Codex 默认推理强度 `low`。此目录和子目录下的会话均不入索引。
- 起名不挂载 micod MCP。Claude Code 追加 `--no-session-persistence --settings '{"disableAllHooks":true}' --strict-mcp-config`，Codex 在 stdin 占位符前追加 `--ephemeral --disable hooks --disable plugins`。OpenCode 的 `--archived` 仍保存会话，暂不用于起名。Antigravity 暂不可用。
- 输入 ID、Agent、工作目录名、首条用户消息前 500 字和末条回复前 300 字，编排另附方案标题、节点 Agent 和标题。输出为 ID 到中文标题的 JSON 对象，全部匹配才写入。生成标题不得覆盖手动标题。

## 6. 工作区归类

- 工作区 = 名称 + 根目录列表 + git remote 列表。
- 会话的 `cwd` 落在某个根目录内（前缀匹配，取最长匹配），就归入该工作区。否则用 `cwd` 所在仓库的 `origin` 地址匹配工作区的 git remote 列表。仍未匹配，则归入“未归类”。
- 首次启动时，按已有会话的 `cwd` 列出常用目录，用户勾选后即生成工作区；之后可以随时增删根目录和重命名。
- 一个工作区可以包含多个根目录，例如前后端分属两个仓库的情况。

## 7. 在终端继续

支持内置终端和系统终端。从侧边栏会话右键菜单中选择。两种方式都从会话的 `cwd` 启动，按登记表的 `terminal_resume` 续聊。

内置终端在阅读区使用 SwiftTerm。它通过 `$SHELL` 启动交互式登录 Shell，未设置时使用 `/bin/zsh`。Agent 退出后终端结束。工作目录使用会话的 `cwd`，继承应用环境并设置 `TERM=xterm-256color`、`COLORTERM=truecolor`，缺少 `LANG` 时使用 `en_US.UTF-8`。每个会话复用同一个内置终端。

系统终端优先在 Ghostty 中新开标签页，未安装 Ghostty 时使用 Terminal.app：

| Agent | 命令（M1 实测：前三家在 Ghostty 新标签页中都能打开原会话；Antigravity 待实测） |
|---|---|
| Claude Code | `claude --resume <id>` |
| Codex | `codex resume <id>` |
| OpenCode | `opencode --session <id>` |
| Antigravity | `agy --conversation <id>` |

Ghostty 用 `new surface configuration` 指定工作目录，在默认 shell 中通过 `initial input` 输入续聊命令和回车。SwiftTerm 将启用鼠标报告的 TUI 滚轮事件转给应用，Shift+滚轮滚动本地历史。没有安装 Ghostty 时改用 Terminal.app。

脚本由 micod 启动 `/usr/bin/osascript` 子进程执行，不占用主线程：第一次使用时 macOS 会弹出“允许 micod 控制 Ghostty”的自动化授权，等待期间界面照常可用。用户拒绝后脚本返回 -1743，界面提示到「系统设置 › 隐私与安全性 › 自动化」中开启。
