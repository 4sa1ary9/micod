# AGENTS.md — micod 开发约定

## 1. 项目目标与执行权限

micod 是 macOS 原生的多 Agent 协作工具，面向本机单用户：以工作区为单位归集各 Agent 的会话，并为 Agent 调 Agent 提供工具、记录和展示。技术栈固定为 Swift 6、macOS 14+、AppKit + SwiftUI、SwiftPM。不引入 Electron、WebView 或常驻后台服务器。

**功能优先，简单实现，直接开发。不要把本地桌面工具做成企业级平台。**

- 用户明确要求开始实现某个阶段或功能，即视为授权该范围的开发，不必再问是否开始。
- 常规实现细节自行决定。只有产品行为、功能范围或重大技术选型发生变化时，才向用户确认。
- 调度权在模型，不在应用：不要在 micod 里加入按方案自动执行节点的调度引擎、自动重试、自动改派或人工审批流程。
- 只读访问各 Agent 的原生会话存储，不直接写入。唯一的例外是用户在界面上确认的“删除会话”：调用该 Agent 自己的删除命令；没有删除命令的（Claude Code），把会话文件移到废纸篓。修改用户的 Agent 配置（注册 MCP、安装钩子）必须由用户在界面上确认后执行，并且只新增 micod 自己的条目。
- 不改与当前任务无关的文件，不覆盖用户已有的修改。推送、发布和其他破坏性操作须经用户明确授权。

## 2. 文档权威与阅读范围

- 优先级：用户最新的明确要求 > `Docs/PLAN.md`（产品范围、需求、里程碑和验收） > 各专项文档（各自领域的规则） > 本文件（实现方法和开发节奏）。
- `Docs/DELEGATION_SPEC.md`：MCP 工具、命令行、任务生命周期、方案流程、嵌套限制、数据表。
- `Docs/AGENT_INTEGRATION.md`：登记表、无头命令、输出解析、MCP 注册、会话索引、工作区归类。
- `Docs/UI_UX_SPEC.md`：菜单栏、主窗口、链路视图、方案审核、设置。
- `Docs/OPEN_SOURCE_REFERENCES.md`：参考项目、依赖、许可证、M0 实测记录。
- 新接手项目或开始新阶段时，先读 PLAN 和相关的专项文档。普通修改只读相关内容。
- 文档标注“M0 实测”的参数，以实测结果为准。实测结果与文档不一致时，同步修改文档。

## 3. 实现原则：不过度工程化

- 选择满足需求的最直接实现。能用普通的 struct、enum、函数和原生 API 解决的，就不要再加抽象层、工厂、插件框架、依赖注入容器或自制状态机框架。
- 保留规划中的 MicodCore / MicodCLI / MicodApp 分层，以及确实需要的扩展点（`agents.json` 登记表、输出解析器、会话索引器）。不要为每个类机械地套 protocol / manager / service / repository。
- 不为虚构的未来场景（多用户、云同步、跨平台、团队协作）预先搭建基础设施。
- 认真处理正常、失败、取消这几条实际路径。不要层层重复校验，不要堆 fallback 和 retry，不要静默吞掉错误。
- 不新建与任务无关的 TODO、检查清单、风险报告或临时规划文档。

## 4. 数据与进程

- 所有进程共用 `~/Library/Application Support/micod/micod.db`（GRDB，开启 WAL 并设置 busy timeout），表结构以 `DELEGATION_SPEC.md §9` 为准，迁移使用 `DatabaseMigrator`。
- 每个子任务由独立的 `micod run-task` 进程执行。不要引入守护进程、XPC 服务或本地 HTTP 服务。跨进程的变更通知只用 Darwin notify。
- 不自行引入哈希指纹、加密、签名校验、审计日志之类的“安全”机制。密钥由各 Agent 自己管理，micod 不读取也不存储。
- 原始日志只写到 `logs/<task-id>.log`，不写进数据库，也不打印到界面之外。

## 5. 优先成熟实现

- 依赖只用 `OPEN_SOURCE_REFERENCES.md §2` 列出的四个，其余使用 Apple 原生 API。确需新增依赖时，先说明原因。
- 可以参考或复用许可证允许的代码（Codeg 为 Apache-2.0，Orca、TriBody、agent-notch 为 MIT），并保留版权声明。GPL 项目（open-vibe-island 等）只借鉴思路，不复制代码。
- Markdown 渲染和代码高亮优先复用 Caby 的现有实现。

## 6. 验证政策：最少必要验证

- 纯文档、文案或资源修改，不编译也不测试。普通代码修改，用现有构建命令做一次编译检查。
- 本机只有 Command Line Tools：默认的 27.2 SDK 加载不了 SwiftUI 宏，构建和测试都指定 26.5 SDK；测试还要关掉沙盒并显式加载 Testing 宏插件。编译 `swift build --package-path App --sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`；测试 `swift test --package-path App --disable-sandbox --sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk -Xswiftc -load-plugin-library -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib`；打包 `Scripts/bundle.sh`（产出 `build/micod.app`）。
- 只为核心规则补测试：各家输出解析器、会话索引器（使用 fixture）、任务状态流转、续接链、嵌套与同类限制、偏离标记、方案审核的返回。不为 getter、样式或简单模型写测试。
- 测试 Runner 时，用输出预录 JSON 流的假 Agent 可执行文件，不调用真实 Agent，也不消耗额度。真实 Agent 只在里程碑验收时手动运行。
- 不写冒烟测试、临时验证脚本或覆盖率工程。不篡改测试，不放宽断言，不声称未执行的测试已通过。
- Antigravity 当前没有额度，与它相关的执行功能只做到编译通过和假 Agent 测试，并在交付时列为“待实测”。

## 7. 工作方式与交付

1. 理解本次目标，读相关文档和代码，选择最直接的方案。小任务直接改，大任务先给一个简短计划。
2. 先打通真实的用户操作路径，再处理影响正常使用的问题。
3. 做第 6 节允许的必要检查。
4. 每次完成更新并通过必要检查后，自动创建本地 Git 提交，提交说明用中文。提交前检查暂存区，只纳入本次更新的文件。用户明确要求暂不提交时照办。
   - 当前分工：Claude 会话负责拆分任务、通过 `codex-worker` 派给 Codex、审查 diff、运行检查并提交；Codex 只改工作区里的文件、跑测试，不提交也不推送。
5. 简短交付：完成了什么、关键改动文件、实际做过的检查、本地提交哈希、仍然存在的限制（包括待实测项）。

**判断标准：用户用起来是否更方便，功能是否按计划工作，代码是否足够简单。**
