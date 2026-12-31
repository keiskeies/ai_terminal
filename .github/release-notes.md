## AI Terminal {{TAG}}

**用自然语言操控服务器，AI 替你敲命令。**

AI Terminal 是一款将 AI 助手与 SSH / 本地终端深度集成的跨平台应用。无论你是刚买服务器的小白、不想记命令的开发者、还是需要批量管理服务器的运维人员——打开它，用中文告诉 AI 你要干什么，它帮你连服务器、跑命令、装软件、查问题。全程安全可控。

### 🆕 v1.5.11 界面换代：工业仪表

这一版给界面换了一套材质与状态语法——颜色只做信号（蓝 = 正在发生，绿 = 完成 / 在线，琥珀 = 等你决定，红 = 失败 / 拦截），卡片不靠阴影分层、控件收成方角、事件区铺 24px 坐标纸网格；字体改为离线打包的 Inter 与 Roboto Mono，终端仍可选 JetBrains Mono。业务能力与信息架构不变，并修掉深色主题 SFTP 编辑框发白、路径栏返回箭头退不出编辑。

- **状态语法**：`cBrand` 改为 run 蓝（焦点 / 主操作 / 运行中），新增 NVIDIA 绿 accent（完成 / 在线 / 品牌标记）；新增 `lib/widgets/instrument.dart` 仪表件库：7 态 `StatusBadge`（已执行 / 执行中 / 等待确认 / 已拦截 / 已回滚 / 已连接 / 未测试）、刻度进度条 `TickedProgressBar`、网格底 `GridBackground`、扫描线蒙层 `InstrumentScrim`、输入框与开关材质
- **材质层**：6 档表面阶梯（inset → canvas → s1–s4，亮度严格递增由 `theme_surface_ladder_test` 锁定），圆角 2–4px，卡片 `boxShadow: none` 只靠发丝线分层，只有浮层带 `shadowFloat`；深色三档灰字对全部表面 ≥4.5:1
- **字体离线打包**：Inter（400/500/600/700）+ Roboto Mono（读数 / 标识符 / 表头），中文回落 MiSans，终端保留 JetBrains Mono；两套字体按 SIL OFL 1.1 随包分发，OFL 全文随包打包并登记进应用许可清单
- **终端工作区**：42px 顶栏 + 下边线，标签等宽 11.5px、选中 s1 底 + 底部 2px run 指示条，运行中标签连接点换旋转环；右键菜单 s3 底 + 强描边 + 浮层投影；命令面板（Ctrl+K）分组标题等宽大写、选中行 s4 底 + 绿图标、扫描线蒙层
- **AI 面板**：桌面固定 436px 列（旧键 `aiPanelWidthV2` 忽略，新版拖动宽度记入 `aiPanelWidthV3`）；证据行左侧 2px 状态槽 + `$` 提示符，结论卡 s1 底 + kicker，执行计划勾选清单，用户消息左侧粗刻度条 + 等宽 `YOU`，事件区 24px 网格；发送键 30×30 方角 run 底、停止态 9×9 红方块；底坞四边 14、输入框内四边 10、起始单行
- **抽屉与一级页**：抽屉 s1 底 + 左边线无阴影，分区标签底部 2px 蓝条，列表行选中 s2 + 左侧 2px 蓝条；台账 / 审计 / 设置 / 主机 / 运维手册 / SFTP / 监控表头与读数改等宽，分节标题 19/700，主机卡 s1 无阴影 + 选中左蓝条
- **修复与测试**：深色主题此前套用浅色 `inputDecorationTheme` 导致 SFTP 编辑框发白，现按主题取 canvas 底与焦点 / 错误描边；SFTP 路径栏编辑态点返回箭头或提交空串都退出编辑回到面包屑；新增 4 个 UI 契约测试文件，全量 3353 通过 / 34 跳过，`flutter analyze` 0 error / 0 warning

#### 📁 继续包含

- v1.5.10 的「界面好读、底栏有预算、焦点看得见」：AI 回答正文 13px 并收口 Markdown 层级，深色三档灰字对全部表面 ≥4.5:1；`resolveBottomStack` 给手机底栏定层叠预算（常驻 ≤2 层、收单行、其余收进可展开清单），空会话 3 个可点示例，指标条窄屏先显轮/步与上下文环、其余进「更多指标」；主题焦点环、抽屉与顶栏语义、40dp 触控下限；整页设置加搜索，运行手册 emoji 换 Material 图标，SFTP 行按面板宽切换完整时间
- v1.5.9 的「台账读得懂、回滚有账，14 种语言对齐」：变更台账每条记录给出命令解释、影响范围、回滚方式与结果（成功/失败/跳过/未处理，含时间与错误）；执行证据与结构化目标写入快照；按主机总览 + SQL 筛选排序分页；90 天先脱敏导出 NDJSON 再裁剪；14 语言对齐，手机端权限按钮、底部弹层、AI 面板位置与抽屉宽度修复
- v1.5.8 的「记得住服务器的 AI」：主机记忆（三级作用域 + TTL + 预算注入）、连接与工作流草案（审阅确认才落库、凭据不经模型）、注入边界防伪造、可逆性证据化与失败任务逐项回滚、送模型全链路脱敏、空闲渲染不再烧帧
- v1.5.7 的「先预演、可回滚、有证据」：写操作前出计划卡（真实 diff + dry-run、校验不过回灌修配置），一次任务一个整体快照逆序回滚并逐项给证据，七类验证门（未验证不放行）；主机画像、托管长任务、多机灰度发布、定时巡检 Runbook、长会话压缩重做（80% 触发 / 90% 兜底、关键事实确定性抽取）、手机固定竖屏
- v1.5.6 的安卓本地终端与 SSH 静默失效治理：内置 Termux userland 让安卓不 SSH、不 root 即可本机执行命令，手机终端按拇指够得着的位置重做，登录横幅按屏宽整块重建，建连那一段的输出先缓存再重放，空闲连接 20s 主动探活，连接池改按引用计数回收，resize 合并让真机单帧构建 1838µs → 1072µs，终端选中即复制
- v1.5.5 的命令执行加固：未闭合与交互式命令下发前拦截并附补全建议、退出码不可靠的命令回灌改写建议、marker 随机 nonce 防伪造、Ctrl+C 补换行时序，外加主机密钥 TOFU 与 known_hosts 导入导出、命令意图 unknown 与任务级本地授权、移动端 SQLCipher 加密、fetch_url SSRF 防护、批准按钮钉底栏、SSH 标签冷启动恢复、审计三态（拦截/放行/未执行）
- v1.5.3 的断连治理：半开断连秒级发现、任务跑一半也能自动重连续跑、连接超时配置真正生效、会话标题自动命名、命令卡执行中态与实时耗时、各平台包名统一
- v1.5.2 的引擎架构治理：单文件引擎拆成各自带单测的分层（`ReActParser` / `EventStore` / `HistoryPolicy` / `PromptBuilder` / `TerminationGuard` / `CommandRunner` / `ToolOrchestrator`），全部终态写入收口到一个守卫并固化「终态硬禁令基线归零」，安全门禁学会 Windows（只读档拦下 `Set-Content` / `Out-File` / `Remove-Item`，分级前剥离 `powershell -Command` 包装），约 200 处硬编码色改为主题感知令牌让浅色主题全线达标
- v1.5.1 的观测链路重建：失败命令把真实输出、退出码与失败分类交回模型，清洗不再吃掉 `[INFO]` 与 JSON，退出码不再跨命令串值，半截响应与纯分析正文一律不执行，无事件的老会话改结构化渲染，联网搜索设置改成行内抽屉，内置命令知识库整体下线
- v1.5.0 及更早：操作单 188 成员全走 ARB 键、14 语言全覆盖；纯提问不再被逼执行命令、代码示例不再逐行执行、`Continue? y` 回显不再回灌成命令、marker 防伪造、命令意图分级、SQLCipher 移动端加密、host key TOFU、可逆性判定与任务级回滚、能力矩阵与观测分级截断、只读管道放开、分屏按屏路由 AI、会话压缩与滚动摘要、运行中插话、交互提示桥接、计划跟踪与完成门控；484 处文案接入双语层、AI 面板拖窄不溢出、手绘狐狸头像、石墨青主题、操作单 SAFETY 加固、局部重建与终端输出批处理

### 🌟 适合谁用？

- **小白 / 非技术人员**：不会命令行？没关系。"帮我装个 Docker"、"检查服务器漏洞"——一句话搞定
- **开发者**：不用每次都百度同样的命令，AI 记得比你清楚
- **运维 / DevOps**：告别重复 SSH，Agent 自动执行安装、配置、巡检；多机编排批量操作
- **产品经理 / 一人公司**：技术合伙人的活，你一个人也能干

### 🚀 核心特性

- 🤖 **Agent 智能执行**：AI 自动生成命令并循环执行（ReAct 框架），直到任务完成
- 📊 **服务器监控**：CPU/内存/磁盘/网络实时监控面板，多主机并行
- 📝 **变更台账**：完整审计日志，操作可追溯，变更可回滚
- 📋 **运维工作流**：内置 Runbook 模板，一键执行常见运维任务
- 🔔 **通知中心**：任务完成、异常告警、安全提醒，即时推送
- 🎯 **多机编排**：单 Agent 调度多台主机，命令按 host 路由执行，状态实时回显
- 🛡️ **三重安全防护**：行为边界提示词 → SafetyGuard 命令分级 → 危险操作需 CONFIRM 确认
- 🔐 **零明文凭据**：密码/私钥存储在系统 Keychain / Keystore，永不明文落盘
- 🛠️ **AI 工具调用**：SFTP 跨机上传、文件同步、经验记忆等非 shell 工具
- 🖥️ **5 平台原生**：macOS / Linux / Windows / Android / iOS 全平台支持
- 🌍 **14 种语言**：中文/英文/日语/韩语/法语/德语/西班牙语/俄语/葡萄牙语等
- 📡 **SSH 远程 + 本地终端**：连接池复用，多标签共享连接，切换零延迟
- 🌊 **流式输出**：AI 响应实时渲染，终端命令即时回显
- 🌐 **22 个 AI 供应商**：DeepSeek / Qwen / Claude / Gemini / Ollama 等，支持远程配置更新
- 💾 **会话持久化**：对话历史与结构化事件本地存储，切换会话不丢失上下文

### 🛡️ 安全设计

- **密码存储**：系统级安全存储（macOS Keychain / Android Keystore），本地数据库只存元数据
- **命令安全**：SafetyGuard 四级拦截——blocked 直接拦截、warn 需 CONFIRM 确认、info 低风险提示、safe 直接执行
- **Agent 边界**：用户说"检查/查看"时只执行只读命令；禁止擅自安装/修改配置；发现问题先报告不自修
- **变更审计**：所有 Agent 操作自动记录，支持审计追溯和回滚建议

### 📦 下载

| 平台 | 文件 |
|------|------|
| macOS | `AI_Terminal_{{TAG}}_macOS.zip` |
| iOS | `AI_Terminal_{{TAG}}_iOS.ipa` |
| Android | `AI_Terminal_{{TAG}}_Android.apk` |
| Windows | `AI_Terminal_{{TAG}}_Windows.zip` |
| Linux x64 | `AI_Terminal_{{TAG}}_Linux_x64.tar.gz` |

### 🍎 macOS 安装须知

由于本应用未经过 Apple 公证(非 App Store 分发),首次打开 macOS 会提示「无法验证开发者」。请按以下任一方式处理:

**方式一:命令行(推荐,一行搞定)**
```bash
xattr -cr "/Applications/AI Terminal.app"
```

**方式二:右键打开**
1. 解压 zip 后,将 `AI Terminal.app` 拖入 `/Applications`
2. 在 Finder 中**右键**点击应用图标,选择「打开」
3. 弹出对话框会多出「打开」按钮,点击即可
4. 之后可正常打开,不会再提示

### 📖 文档

- [官网](https://ai-terminal.keiskei.top)
- [README（多语言）](https://github.com/keiskeies/ai_terminal#readme)
- [常见问题](https://github.com/keiskeies/ai_terminal/blob/main/QUESTION.md)

---

## AI Terminal {{TAG}}

**Control your servers with natural language. AI runs the commands for you.**

AI Terminal is a cross-platform app that deeply integrates an AI assistant with SSH and local terminals. Whether you're a beginner who just rented a VPS, a developer tired of googling commands, or a DevOps engineer managing dozens of servers — open it, tell the AI what you want in plain English (or Chinese), and it handles the rest. Safe, transparent, and under your control.

### 🆕 What's New in v1.5.11 · Industrial-Instrument Redesign

This release gives the interface a new material layer and status grammar: colour is a signal only (blue = happening now, green = done / online, amber = waiting on you, red = failed / blocked), cards are separated by hairlines instead of shadows, controls are square-cornered, and the event area sits on a 24px grid. Type moves to bundled Inter and Roboto Mono while the terminal keeps JetBrains Mono as an option. Capabilities and layout are unchanged; two bugs are fixed — white SFTP editor fields under the dark theme, and the SFTP path-bar back arrow not leaving edit mode.

- **Status grammar** — `cBrand` becomes run blue (focus / primary action / running) and a new NVIDIA-green accent covers done / online / brand marks; a new `lib/widgets/instrument.dart` kit: 7-state `StatusBadge` (executed / running / waiting for confirmation / blocked / rolled back / connected / untested), `TickedProgressBar`, `GridBackground`, `InstrumentScrim`, plus field and switch materials
- **Material layer** — six surface steps (inset → canvas → s1–s4, strictly ascending, locked by `theme_surface_ladder_test`), 2–4px radii, `boxShadow: none` on cards with hairlines doing the layering and only floating layers carrying `shadowFloat`; all three dark secondary grays clear 4.5:1 on every surface
- **Fonts bundled offline** — Inter (400/500/600/700) + Roboto Mono (readouts / identifiers / table headers), MiSans as CJK fallback, JetBrains Mono still selectable in the terminal; both families ship under SIL OFL 1.1 with the licence text bundled and registered in the app's licence list
- **Terminal workspace** — 42px top bar with a bottom line, mono 11.5px tabs with an s1 fill and a 2px run underline when active, the running tab's connection dot becomes a spinner; the context menu is s3 with a strong outline and the floating shadow; the command palette (Ctrl+K) gets mono uppercase group titles, s4 selected rows with an accent icon and a scanline scrim
- **AI panel** — fixed 436px column on desktop (old `aiPanelWidthV2` key ignored; widths dragged here are stored under `aiPanelWidthV3`); evidence rows carry a 2px status slot and `$` prompt, the conclusion card is s1 with a kicker, the plan is a checklist, user messages become a left tick bar plus a mono `YOU` label, the event area gets the 24px grid; a 30×30 square run-blue send button with a 9×9 red stop square; dock gutters 14 on all sides, input 10 inside, starting single-line
- **Drawers and pages** — drawers move to an s1 fill with a left line and no shadow, section tabs get a 2px blue bottom bar, selected rows sit on s2 with a 2px blue bar on the left; ledger / audit / settings / hosts / runbooks / SFTP / monitor headers and readouts switch to mono, section titles to 19/700, host cards to s1 without shadows and a blue left bar when selected
- **Fixes and tests** — the dark theme had been using the light `inputDecorationTheme`, turning SFTP editor fields white; it now takes the canvas fill and focus / error outlines per theme. In the SFTP path bar the back arrow and an empty submit both leave edit mode back to the breadcrumb. Four new UI contract test files, 3,353 passing / 34 skipped in total, `flutter analyze` 0 errors / 0 warnings

#### 📁 Still included

- The v1.5.10 "readable UI, a bottom-stack budget, visible focus" release: AI answer prose at 13px under one Markdown hierarchy, the three dark secondary grays clearing 4.5:1 on every surface; `resolveBottomStack` gives the phone bottom stack a layering budget (at most two persistent layers, one line each, the rest in a collapsible list), three clickable example tasks in the empty state, and a metrics bar that shows rounds/steps and the context ring first on narrow panels with the rest behind "More metrics"; theme-button focus rings, drawer and top-bar semantics, 40dp touch floors; searchable full settings page, runbook emoji mapped to Material icons, SFTP row time switching to full form by panel width
- The v1.5.9 "a ledger you can read, rollbacks on the record" release: every change record explains the command, its scope, its rollback method and outcome (success / failed / skipped / pending with timestamp and error); execution evidence and structured targets snapshotted at write time; per-host overview plus SQL filtering, sorting and paging; records older than 90 days exported redacted to NDJSON before pruning; 14-language UI realigned and phone fixes for the permission pill, bottom sheets, AI panel position and drawer width
- The v1.5.8 "the agent remembers the server" release: host memory (three scopes + TTL + budgeted injection), connection and workflow drafts (review before write, credentials never through the model), forgery-proof memory injection, demonstrated reversibility with per-item rollback evidence, redaction on every path to the model, and no idle rendering burn
- The v1.5.7 "rehearse before, roll back after, finish with evidence" release: a plan card with real diff and dry-run before any write, one snapshot per task rolled back in reverse with per-item evidence, a seven-kind verification gate (no proof, no green); host profiles, managed long jobs, batched multi-host rollouts with a canary, scheduled runbook inspection, long-session compaction redone (80% trigger / 90% fuse, deterministic fact extraction), and phones locked to portrait
- The v1.5.6 Android local terminal and silent-failure program: a bundled Termux userland so Android executes commands with no SSH and no root, the phone terminal rebuilt around thumb reach, the login banner redrawn as one block at the real column count, pre-connect output buffered and replayed, idle connections probed every 20s, reference-counted pool reaping, resize coalescing taking per-frame build time from 1838µs to 1072µs, and copy-on-select
- The v1.5.5 command-execution hardening: unclosed and interactive commands rejected before dispatch with a repair suggestion, unreliable-exit-code commands answered with rewrite suggestions, a per-execution nonce on completion markers, the Ctrl+C newline timing, plus host key TOFU with known_hosts import/export, the unknown safety verdict with task-scoped local authorization, SQLCipher on mobile, SSRF protection in fetch_url, approval buttons pinned to the bottom bar, SSH tabs surviving a cold start, and the intercepted/allowed/not-executed audit tri-state
- The v1.5.3 disconnect program: half-open disconnects surfaced in seconds, reconnect-and-continue mid-task, connection settings that actually apply, AI session naming, running-state command cards with live elapsed time, and one bundle id per platform
- The v1.5.2 engine governance program: the single-file agent split into unit-tested layers (`ReActParser`, `EventStore`, `HistoryPolicy`, `PromptBuilder`, `TerminationGuard`, `CommandRunner`, `ToolOrchestrator`), every terminal-state write funneled through one guard with the task-revival race pinned at a zero baseline, safety grading that finally understands Windows (read-only mode blocks `Set-Content` / `Out-File` / `Remove-Item`, and `powershell -Command "…"` unwraps before grading), and roughly 200 hard-coded colors replaced by theme-aware tokens so light theme meets contrast
- The v1.5.1 observation rebuild: failed commands report their real output, exit code and failure category to the model, sanitizing stops eating `[INFO]` and JSON, exit codes stop bleeding across commands, half-streamed responses and analysis prose never execute, event-less sessions render structurally, web search settings became an inline drawer, and the bundled command knowledge base was retired
- v1.5.0 and earlier: the operation sheet localization (188 members through ARB keys in 14 languages), pure questions no longer forced into command execution, fenced samples no longer typed line by line, `Continue? y` echoes no longer commands, forged-proof completion markers, intent grading, SQLCipher on mobile, host key TOFU, reversibility verdicts with task-level rollback, capability matrix, session compaction with rolling summaries, mid-task interjection, bridged interactive prompts, plan tracking with a finish gate, observation-grade truncation, read-only pipelines, per-pane AI routing; 484 strings behind the bilingual layer, the graphite theme, SAFETY-hardened operation sheets, and the runtime performance program

### 🌟 Who is this for?

- **Beginners**: Never used a terminal? No problem. "Install Docker" or "check for vulnerabilities" — one sentence solves it
- **Developers**: Stop googling the same commands. AI remembers them for you
- **DevOps / SysAdmins**: Skip repetitive SSH sessions. Agent handles installs, configs, and health checks; orchestrate across multiple hosts
- **PMs / Solo founders**: Run server operations without a dedicated engineer

### 🚀 Core Features

- 🤖 **Agent Auto-Execution**: AI generates and executes commands in a ReAct loop until task completion
- 📊 **Server Monitoring**: Real-time CPU/memory/disk/network dashboard, multi-host parallel
- 📝 **Change Records**: Full audit logs, traceable operations, rollback-ready
- 📋 **Ops Runbooks**: Built-in Runbook templates, one-click common ops tasks
- 🔔 **Notification Center**: Task completion, anomaly alerts, security reminders — pushed instantly
- 🎯 **Multi-Host Orchestration**: Single Agent dispatches commands across multiple hosts, routed by hostId, with live status feedback
- 🛡️ **Triple Security**: Behavior boundary prompts → SafetyGuard command classification → Dangerous ops require CONFIRM
- 🔐 **Zero Plaintext Credentials**: Passwords/keys in system Keychain / Keystore, never on disk
- 🛠️ **AI Tool Calling**: SFTP cross-host upload, file sync, experience memory and other non-shell tools
- 🖥️ **5 Native Platforms**: macOS / Linux / Windows / Android / iOS
- 🌍 **14 Languages**: Chinese / English / Japanese / Korean / French / German / Spanish / Russian / Portuguese & more
- 📡 **SSH Remote + Local Terminal**: Connection pooling, shared connections, zero-delay switching
- 🌊 **Streaming Output**: Real-time AI responses and terminal output
- 🌐 **22 AI Providers**: DeepSeek / Qwen / Claude / Gemini / Ollama & more
- 💾 **Session Persistence**: Conversation history and structured events stored locally, no context loss when switching sessions

### 🛡️ Security

- **Credential Storage**: System-level secure storage (Keychain / Keystore), metadata only in local DB
- **Command Safety**: SafetyGuard 4-level interception — blocked / warn (CONFIRM required) / info / safe
- **Agent Boundaries**: Read-only for "check/inspect" requests; no unauthorized installs/modifications; report first, never self-fix
- **Change Auditing**: All Agent operations automatically logged, with audit trail and rollback suggestions

### 📥 Downloads

| Platform | File |
|----------|------|
| macOS | `AI_Terminal_{{TAG}}_macOS.zip` |
| iOS | `AI_Terminal_{{TAG}}_iOS.ipa` |
| Android | `AI_Terminal_{{TAG}}_Android.apk` |
| Windows | `AI_Terminal_{{TAG}}_Windows.zip` |
| Linux x64 | `AI_Terminal_{{TAG}}_Linux_x64.tar.gz` |

### 🍎 macOS Install Notice

This app is **not notarized** (distributed outside the App Store). On first launch macOS will show "cannot verify the developer". Use one of the following methods:

**Option 1: Command line (recommended, one-liner)**
```bash
xattr -cr "/Applications/AI Terminal.app"
```

**Option 2: Right-click open**
1. Unzip and drag `AI Terminal.app` into `/Applications`
2. In Finder, **right-click** the app icon → "Open"
3. The dialog will show an extra "Open" button — click it
4. Subsequent launches will not show the warning

### 📖 Docs

- [Website](https://ai-terminal.keiskei.top)
- [README (multi-language)](https://github.com/keiskeies/ai_terminal#readme)
- [FAQ](https://github.com/keiskeies/ai_terminal/blob/main/QUESTION.md)
