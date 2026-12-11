# micod 开源参考与依赖 v0.1

> 2026-12-11 调研。Star 数和版本号只反映调研当天的状态，不代表成熟度结论。依赖还没有在本项目中编译和实测，M0 实测后更新 §4。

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

| 依赖 | 许可证 | 调研时版本 | 用途 |
|---|---|---|---|
| [modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk) | Apache-2.0（正在从 MIT 迁移，部分贡献仍是 MIT） | 1.0.0-rc.1（之前的稳定版为 0.12.1） | `micod mcp` 的 stdio 服务端 |
| [groue/GRDB.swift](https://github.com/groue/GRDB.swift) | MIT | v7.12.1 | SQLite、迁移、WAL、FTS5 |
| [apple/swift-argument-parser](https://github.com/apple/swift-argument-parser) | Apache-2.0 | 1.8.2 | `micod` 的子命令 |

不引入其他依赖。进程管理用 Foundation `Process` / `posix_spawn`，文件监听用 FSEvents，跨进程通知用 Darwin notify，通知用 `UNUserNotificationCenter`，界面用 SwiftUI + AppKit。调用树的布局按 §3 的规则自己实现，不引入图布局库。

## 3. 调用树布局

调用树是一棵树，不是一般的图（续接的多轮已经合并成一个节点），所以使用简单的分层树布局：
- 深度决定列；
- 同一父节点的子节点按开始时间从上到下排列；
- 父节点在垂直方向上居中于它的子节点。

新增节点只追加，不移动已有节点。没有必要引入 dagre 或 elk 之类的通用图布局库。

## 4. M0 实测记录

（M0 完成后填写：依赖的固定版本、在 Swift 6.4 / macOS 14 部署目标下的编译结果、四家无头输出的样本字段、父会话识别采用的办法、未解决的问题。）
