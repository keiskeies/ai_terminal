# Agent 运维能力优化计划（变更安全 / 环境画像 / 长任务 / 批量发布）

- 日期：2026-12-04
- 状态：**方案，未实施**（事实二次确认 + 工作包 + 分期 + 验收）
- 范围：`ai_terminal/` 内置 AI Agent（ReAct 引擎、工具集、提示词、执行层、UI）
- 关联文档：
  - [agent-capability-optimization-plan.md](./agent-capability-optimization-plan.md)（O1–O8，三期已交付）
  - [agent-permission-mode-design.md](./agent-permission-mode-design.md)（只读/询问/自动/全自动）
  - [agent-goal-mode-metrics-bar-design.md](./agent-goal-mode-metrics-bar-design.md)（目标模式/指标）
  - [agent-compaction-phase2-design.md](./agent-compaction-phase2-design.md)（压缩二期）
  - [mcp-client-design.md](./mcp-client-design.md)

> 行号是当前快照；`agent_engine.dart`、`terminal_page.dart` 仍在增长，定位以符号名为准。

---

## 0. 结论先行

1. **本 Agent 的核心上下文是 host/runtime。** 代码理解只需要“本地项目部署”所需的构建元数据，`project_analyze` 已覆盖大半；本计划把上下文重心放在主机、服务、端口、变更历史与运行状态。
2. 运维场景的刚需是：**变更前可预演、变更后可验证、失败后可回滚、长任务可观测、多机发布可控**。
3. 现有底座已经很强：SSH/PTY 真执行、SafetyGuard + 四档权限、审计/台账、8 个多机编排工具、MCP、token 化压缩、目标模式、Runbook。缺的不是“更多工具”，而是**把提示词约定升级为引擎可执行、可验证的结构化能力**。
4. 推荐只做三条 P0：**变更计划与影响面、任务级 checkpoint、变更后验证门**；再做三条 P1：**主机画像/基线、托管后台作业、多机发布编排**；定时 Runbook 视产品节奏后置。

---

## 1. 二次确认：现状事实

这一节是对上一轮结论的逐条复核。结论不是“从零开始”，而是“已有零件，但没有串成闭环”。

| 编号 | 核实结论 | 代码证据 | 对方案的含义 |
|---|---|---|---|
| **F1** | **会写文件的 write 工具不走确认门。** 执行确认只对 `ToolKind.destructive` 和 `local_exec` 生效；`file_write` / `file_patch` / `local_file_write` / `local_file_patch` / `local_file_move` / `sftp_upload` / `broadcast_upload` / `upload_to` / `file_sync` 等修改/分发类工具都是 `write`，在“询问”档下直接落盘。纯下载类（`sftp_download` / `collect_file`）虽也是 `write`，但只写本地副本，风险等级不同。 | [agent_tool.dart:95-110](../ai_terminal/lib/services/agent_tool.dart#L95-L110) 定义 `ToolKind`；[agent_engine.dart:4306-4328](../ai_terminal/lib/services/agent_engine.dart#L4306-L4328) 的 `requiresFullConfirmation` 只影响展示截断，真正确认分支只判 `destructive`。 | 出现“跑 `sed -i` 会确认、走 `file_patch` 不会”的不一致。WP1 要把修改/分发类写工具纳入变更审批，下载类默认豁免。 |
| **F2** | **文件工具已有备份与失败自回滚，但没有 diff 预览。** `file_write` 覆盖前备份到 `.bak.{timestamp}`，写入失败自动回滚；`file_patch` 有原子性保护。UI 只显示 `+N/-N` 计数。 | [agent_tool.dart:2631-2664](../ai_terminal/lib/services/agent_tool.dart#L2631-L2664)、[:2801-2860](../ai_terminal/lib/services/agent_tool.dart#L2801-L2860)；[agent_event_cards.dart:445-448](../ai_terminal/lib/widgets/agent_event_cards.dart#L445-L448)。 | 备份是“事后保险”，不是“事前可审”。WP1 要在落盘前给逐文件 diff。 |
| **F3** | **修改类 shell 命令有只读预快照，但不是可恢复快照。** `RollbackAdvisor` 只采集 `ls -la`、`head -5`、`wc`、`systemctl status` 等元数据，明确不创建备份文件；快照只在命令失败时注入观测，成功时不落成恢复点。 | [agent_engine.dart:3652-3683](../ai_terminal/lib/services/agent_engine.dart#L3652-L3683)、[:3764-3779](../ai_terminal/lib/services/agent_engine.dart#L3764-L3779)；[rollback_advisor.dart:101-136](../ai_terminal/lib/utils/rollback_advisor.dart#L101-L136)。 | 失败后 AI 只能“建议”从 git/同环境恢复；WP2 要补内容级、任务级、可执行的回滚。 |
| **F4** | **变更台账的自动回滚覆盖面很窄。** 只有 install / start / stop 能推断回滚命令；uninstall / restart / 文件操作 / chmod / chown / 配置修改都返回 `null`。本机文件有“还原对”，远程文件没有同等机制。 | [change_record_service.dart:103-153](../ai_terminal/lib/services/change_record_service.dart#L103-L153)、[:219-265](../ai_terminal/lib/services/change_record_service.dart#L219-L265)。 | WP2 需要统一 checkpoint 条目，而不是继续扩 `buildRollbackCommand` 的正则。 |
| **F5** | **多机批量执行已经做了安全分流。** `executeBatch` 对只读命令并行、修改性命令串行，并支持 `stopOnFailure`。 | [multi_host_executor.dart:211-258](../ai_terminal/lib/services/multi_host_executor.dart#L211-L258)。 | 这是正确底座；WP6 直接复用执行器，只加“批次/健康门/漂移”。 |
| **F6** | **没有任务级 checkpoint / rewind。** 全仓检索 `checkpoint` 没有命中；只有 `PreSnapshot` 这一层命令级元数据快照。 | [agent_engine.dart:3652-3683](../ai_terminal/lib/services/agent_engine.dart#L3652-L3683)；`grep -i checkpoint` 零命中。 | WP2 是新增能力，可复用现有备份/台账/还原对。 |
| **F7** | **没有持久主机画像 / 服务清单 / 基线。** `AgentMemory` 是纯内存、每连接一份、最多 50 条；任务开始临时采集 OS/CPU/内存/磁盘，任务结束即散；`ServerMonitorService` 是瞬时指标，不是环境模型。 | [agent_memory.dart:1](../ai_terminal/lib/models/agent_memory.dart#L1)、[:87-90](../ai_terminal/lib/models/agent_memory.dart#L87-L90)、[:132-156](../ai_terminal/lib/models/agent_memory.dart#L132-L156)；[agent_engine.dart:5520-5533](../ai_terminal/lib/services/agent_engine.dart#L5520-L5533)、[:5905-5926](../ai_terminal/lib/services/agent_engine.dart#L5905-L5926)。 | WP3 做“持久环境模型”，不是“代码库索引”。 |
| **F8** | **有确定性验证检测器 + 提示词约定，但覆盖面小、只出徽标。** 检测器只识别 `systemctl is-active/is-enabled`、`ss/netstat -l`、`nginx -t`、`curl` 少数命令；prompt 要求无法验证时 status 写“未独立验证”；但都没有结构化检查项，也不参与 finish 强校验。 | [verification_detector.dart:9-94](../ai_terminal/lib/utils/verification_detector.dart#L9-L94)；[agent_engine.dart:3822-3832](../ai_terminal/lib/services/agent_engine.dart#L3822-L3832)；[prompts.dart:306](../ai_terminal/lib/core/prompts.dart#L306)。 | WP4 把它升级成结构化 `verify` 工具 + 完成门，而不是新造一套。 |
| **F9** | **后台命令被明确拒绝。** `nohup ... &` 的 `$?` 只表示“已启动”，不可观测，执行器直接拒绝；提示词要求改用前台 + timeout。 | [command_executor.dart:25-26](../ai_terminal/lib/services/command_executor.dart#L25-L26)；[agent_engine.dart:4895-4917](../ai_terminal/lib/services/agent_engine.dart#L4895-L4917)；[multi_host_executor.dart:195](../ai_terminal/lib/services/multi_host_executor.dart#L195)。 | 安全决策正确，但备份/构建/迁移/rsync 也被堵死。WP5 用“托管作业”而不是放开 `&`。 |
| **F10** | **没有 Agent 任务的定时/触发。** Runbook 有 agent/command 两类、变量、`runCount`/`lastRunAt`，但没有 schedule/trigger 字段；全仓没有面向 Agent 任务的调度器。 | [runbook.dart:3-10](../ai_terminal/lib/models/runbook.dart#L3-L10)、[:68-72](../ai_terminal/lib/models/runbook.dart#L68-L72)；[runbook_provider.dart:57](../ai_terminal/lib/providers/runbook_provider.dart#L57)。 | WP7 才需要新增调度；P2。 |
| **F11** | **`/plan` 是临时只读档，不是 change dry-run。** 它让任务在只读档跑并自动还原；具体变更的影响面、预演、回滚计划由新的计划卡承担。 | [ai_prompt_input.dart](../ai_terminal/lib/widgets/ai_prompt_input.dart) 的 `SlashCommand('/plan', ...)`；[agent-permission-mode-design.md](./agent-permission-mode-design.md)。 | WP1 的 dry-run 是“针对性预演”，与 `/plan` 互补。 |
| **F12** | **项目分析只读元数据。** `project_analyze` 读 package.json/pubspec/pom/Cargo/go.mod/README/Dockerfile/CI 文件名，明确不读源码；`local_file_search` 是字面量内容搜索。 | [project_tools.dart:64-77](../ai_terminal/lib/services/project_tools.dart#L64-L77)；[local_file_tools.dart:451-477](../ai_terminal/lib/services/local_file_tools.dart#L451-L477)。 | 对“本地项目部署”够用；上下文重心放在主机/runtime。 |
| **F13** | **已有底座直接复用。** 四档权限、封网期、审计、变更台账、多机编排、MCP（tools/resources/prompts + OAuth）、token 化压缩、目标模式、Runbook 都在。 | 见关联文档与 `agent_tool.dart` 注册表。 | 本计划在现有底座上补闭环。 |
| **F14** | **Agent 读不到自己的变更历史/审计。** `ChangeRecordService.getHistory` 只被 UI 调用，没有注册成 AgentTool；工具名单里没有 audit/change/history 类工具。 | [change_record_service.dart:199-208](../ai_terminal/lib/services/change_record_service.dart#L199-L208)；[agent_tool.dart](../ai_terminal/lib/services/agent_tool.dart) 的工具 `name` 清单。 | WP3 增加 `change_history` 只读工具，让 Agent 能回答“最近改了什么”。 |
| **F15** | **Runbook 是 skill 雏形，但只是模板。** 支持 agent/command、变量替换、执行次数/最近执行时间，没有触发器、调度、执行结果沉淀。 | [runbook.dart:3-10](../ai_terminal/lib/models/runbook.dart#L3-L10)、[:68-72](../ai_terminal/lib/models/runbook.dart#L68-L72)。 | WP7 把 Runbook 接到调度/通知，不是做插件市场。 |

### 1.1 二次确认后的修正

- **需求重心转向 host/runtime。** 计划聚焦主机、服务、变更与验证。
- **“任务级回滚”不是从零开始。** 已有 PreSnapshot、`.bak` 备份、本地还原对、台账回滚命令；缺的是“内容级快照 + 任务分组 + 逆序执行 + 可验证报告”。WP2 是整合，不是重写。
- **“多机发布”不是从零开始。** `exec_batch` 已有只读并行/修改串行的安全分流；WP6 只加批次、健康门、失败中止、漂移检查。
- **“环境画像”不是从零开始。** 已有 `osInfo`、系统信息临时采集、ServerMonitor、CertMonitor；缺的是持久化、服务清单、基线 diff、Agent 可查询。
- **“验证”不是从零开始。** 已有 `VerificationDetector` 和提示词“变更后验证”；缺的是结构化 `verify` 工具和 finish 门控。

---

## 2. 需求排序

| 优先级 | 能力 | 为什么是刚需 | 现状 | 补齐后的效果 |
|---|---|---|---|---|
| **P0** | 变更计划 + 影响面 + dry-run | 用户敢不敢让它动生产，取决于“改之前能不能看懂要改什么、会影响谁、失败了怎么退” | 有风险说明、`/plan` 只读、warn 确认；缺计划卡、diff、影响面、配置预检 | 用户能看懂风险与影响面，复杂变更敢交给它 |
| **P0** | 任务级 checkpoint / 回滚 | 运维的第一性要求是“可逆” | 有单文件 `.bak`、本地还原对、窄覆盖的台账回滚；缺内容级、任务级、逆序回滚 | 失败后一键回到任务前，恢复时间短、可验证 |
| **P0** | 变更后验证门 | “完成”必须可证明，不能靠模型自述 | 有 `VerificationDetector` 少量徽标 + 提示词要求；缺结构化验证与 finish 强校验 | 完成有证据，减少假成功与带病上线 |
| **P1** | 主机画像 + 基线 + 变更时间线 | 命令对不对，取决于环境：发行版、init、服务、端口、最近变更 | 有临时 osInfo/监控/证书；缺持久画像、服务清单、基线 diff、Agent 查询入口 | 诊断更快，能发现环境漂移 |
| **P1** | 托管后台作业 | 备份、构建、迁移、rsync 天然是长任务 | 明确拒绝 `nohup &`，只能前台 + timeout | 长任务可启动、可轮询、可取消，不阻塞 ReAct |
| **P1** | 多机发布编排 | 多机是差异化；批量执行不等于发布 | 有 `exec_batch`（只读并行/修改串行/stopOnFailure）；缺批次、健康门、依赖顺序、漂移 | 多机变更可控灰度、失败止损 |
| **P2** | 定时 Runbook / 触发 | 运维价值在“持续”，不是“每次打开 app 问一句” | Runbook 模板 + 指标；无调度/触发 | 巡检自动化，形成无人值守闭环 |
| **P2** | 只读并行诊断 / 子代理 | 提升排障吞吐 | 单任务串行；多机工具已有部分并行 | 提升排障吞吐（后置） |

---

## 3. 工作包

### WP1 变更计划、影响面与 dry-run

**目标**：任何会产生变更的写操作，在执行前都能看到“改什么、影响谁、怎么退、怎么验”，并经过一次明确的批准。

**适用范围**
- 触发条件（默认）：
  - 所有 `warn` 级 shell 命令；
  - 会修改/覆盖目标或分发文件的 `ToolKind.write` 工具（file_write / file_patch / local_file_write / local_file_patch / local_file_move / sftp_upload / broadcast_upload / upload_to / file_sync 等）；
  - `ToolKind.destructive` 继续走现有确认，并叠加计划卡。
- 触发范围按风险阈值收敛：只读命令、只读工具、`info` 级小操作直接执行（可设置改为计划审批）；纯下载类默认直接执行；`blocked` 级命令保持**硬拦截**，计划卡不能放行。

**方案**
1. 新增 `ChangePlan` 模型与 `ChangePlanService`：
   - 字段：`taskId`、`hostId`、`targetType`（file/service/package/permission/command）、`target`、`command` 或 `toolName+args`、`riskLevel`、`affectedFiles`、`affectedServices`、`affectedHosts`、`diff`、`rollbackPlan`、`verifyPlan`、`dryRun`、`status`。
2. 计划生成：
   - 文件类：在落盘前读取原文与新内容，生成统一 diff（`LineDiff` 扩展为 unified diff）；`file_write` 的新内容已在参数里，`file_patch` 的 old/new 可精确 diff。
   - shell 类：复用 `RollbackAdvisor.analyze` 识别目标；对已知目标文件先复制到临时目录再 `diff -u`；无法识别目标时不伪造 diff，明确写“无 diff，仅命令级审查”。
   - 影响面：优先读 `HostProfile`（WP3）得到“文件 → 服务/端口”映射；没有画像时降级为“路径/服务名推断”，并在卡上标注“影响面未完整验证”。
   - 风险：`SafetyGuard` 等级 + 是否重启/删除/覆盖 + 是否多机 + 是否生产分组（HostConfig.group）。
   - 回滚：优先用 `CheckpointService`（WP2）生成可执行回滚；无法自动回滚时写“人工回滚 + 依据”。
   - 验证：从 `VerificationService`（WP4）模板生成建议检查项。
3. dry-run：
   - 配置校验器注册表（只读、按平台/存在性探测）：
     - `nginx -t`、`apachectl configtest`、`sshd -t`、`visudo -c`、`systemd-analyze verify`、`docker compose config`、`kubectl --dry-run=server`、`bash -n`、`python -m py_compile`。
     - 包管理器预演：`apt-get -s install ...`、`dnf --assumeno ...`（不实际安装）。
   - 校验失败：阻止执行，把 stderr 回灌模型，要求先修配置。
   - 校验不可用：降级为“无 dry-run”，在计划卡上明示，不假装通过。
4. 审批：
   - 新增 `ChangePlanCard`：目标、风险、影响面、diff、回滚、验证、dry-run 结果；按钮“执行 / 取消”。
   - **与现有 warn/destructive 确认合并为一次审批**：同一个面板同时展示安全风险与变更计划，不先后弹两次；`_confirmCompleter` 仍是唯一收口。
   - 复用现有 `_confirmCompleter` 与 10 分钟超时；等待期间切到只读档要重新校验。
   - 全自动档：允许自动批准，但**必须展示计划并记审计**，不静默跳过；设置项可关闭自动批准（恢复逐次确认）。
5. 与现有路径的关系：
   - 计划卡是“变更审批层”，`SafetyGuard` 与四档权限仍是第一道门。
   - 与 `/plan` 互补：`/plan` 是“只读跑一遍”，WP1 是“针对具体变更的预演”。

**文件**
- 新增：`lib/models/change_plan.dart`、`lib/services/change_plan_service.dart`、`lib/widgets/change_plan_card.dart`。
- 修改：`agent_engine.dart`（执行前生成计划 + 审批门）、`agent_tool.dart`（写工具统一标记/参数）、`change_record_service.dart`（关联 planId/checkpointId）、`agent_event.dart`（新事件）、`prompts.dart`（计划卡与 dry-run 说明）、`terminal_page.dart` / `operation_sheet.dart`（渲染）、`l10n/app_*.arb`。

**验收**
- 单测：计划生成、diff、影响面降级、校验失败阻止、全自动审计、10 分钟超时。
- Widget：计划卡四态（待批准/已批准/已拒绝/已过期）。
- E2E：真实模型修改 nginx 配置，先出计划卡，批准后执行，diff 与执行结果一致。

**风险**
- 计划卡过多会打断简单操作 → 用风险阈值 + 工具 kind 触发；`info` 默认不触发。
- diff 对大文件/二进制无意义 → 超过 1MB 或二进制只显示“内容变化 + hash”，不渲染 diff。
- 影响面不准 → 明确标注“完整/推断/未知”，不把推断写成事实。

---

### WP2 任务级 checkpoint 与回滚

**目标**：一次任务内的所有变更形成可回滚的整体；失败/取消时能一键回到任务开始前，而不是逐条找备份。

**现状与差距**
- 有：`file_write`/`file_patch` 的 `.bak`、本地文件还原对、台账里少数命令的回滚命令、`PreSnapshot` 元数据快照。
- 缺：内容级快照、任务分组、逆序执行、服务/包状态恢复、回滚报告、保留策略。

**方案**
1. `CheckpointService`：
   - `begin(taskId, hostId)`：创建任务级 checkpoint。
   - `capture(target, kind)`：在每次变更前采集。
   - `finalize(taskId, status)`：任务结束落状态。
   - `rollback(taskId)`：逆序回滚，生成报告。
2. 采集内容：
   - 文件：远端复制到 `~/.ai_terminal/checkpoints/<taskId>/<sha256>`（权限 0700），记录原路径、mode、owner、sha256；本地复制到 app cache。大文件上限：单文件 50MB / 单任务 200MB，超限记录“不可恢复”并提示。需要 root 读写的文件走与命令相同的 sudo 路径，备份目录属主随执行用户。
   - 配置：完整内容复制（不再只 `head -5`）。
   - 服务：`systemctl is-active/is-enabled`、关键进程/端口；Windows 用 `Get-Service`。
   - 包：安装前版本（`dpkg-query -W` / `rpm -q`），回滚需用户确认。
   - 命令：命令原文、安全等级、exit code、已有的 rollbackCommand。
3. 回滚执行：
   - 逆序；文件先 `cp -p` 回原位，目标已存在则先另存 `.displaced.{ts}`；服务恢复到原 active/enabled；包按记录处理（确认后）。
   - 回滚本身走 `SafetyGuard` + 审计；`blocked` 不回滚，转人工。
   - 回滚后生成 `TaskRollbackReport`：每项成功/失败/跳过 + 证据；失败项不谎报。
4. 与现有能力的关系：
   - 保留 `ChangeRecordService`；给记录加 `taskId` / `checkpointId`，台账页按任务分组。
   - 复用 `file_write` 的 `.bak` 机制作为最后一道保险，但 checkpoint 是主路径。
5. 保留与清理：
   - 默认保留 7 天；任务启动时清理过期；磁盘不足时降级为“仅记录、不可恢复”，并在计划卡上明示。
   - 远程 checkpoint 目录不参与业务；清理失败不影响主流程。

**文件**
- 新增：`lib/models/task_checkpoint.dart`、`lib/services/checkpoint_service.dart`、`lib/models/task_rollback_report.dart`。
- 修改：`agent_engine.dart`（变更前 capture、失败/取消时提示回滚）、`agent_tool.dart`（写工具接入 capture）、`change_record_service.dart`（关联 taskId/checkpointId）、`daos.dart` + `db_init.dart`（新表）、`operation_sheet.dart` / `change_records_page.dart`（任务分组 + 回滚按钮）、`l10n`。

**验收**
- 单测：文件/服务/包采集；超限降级；逆序回滚；部分失败；取消/断线。
- 集成：一次任务改 3 个文件 + 重启 1 个服务，回滚后文件内容、服务状态恢复。
- 边界：目标文件在任务期间被外部修改 → 回滚前另存 `.displaced`，不静默覆盖。
- Windows 本地：文件/服务回滚路径可用（服务用 PowerShell）。

**风险**
- 远程磁盘占用 → 上限 + 清理 + 计划卡提示。
- 大文件复制慢 → 异步/分块；超限直接降级。
- 服务状态恢复有副作用 → 回滚前确认；只读模式不允许回滚写操作。

---

### WP3 主机画像、基线与变更时间线

**目标**：让 Agent 知道“这台机器是什么、跑什么、最近改了什么”，而不是每次从零探测。

**现状与差距**
- 有：SSH `osInfo`、任务开始临时采集 OS/CPU/内存/磁盘、ServerMonitor 瞬时指标、CertMonitor、HostConfig 的 group/tag。
- 缺：持久化、服务清单、端口清单、cron/定时任务、基线、diff、Agent 查询工具。

**方案**
1. `HostProfile` 模型与 `HostProfileService`：
   - 采集：OS/kernel/init/包管理器/shell/hostname/timezone；运行中服务 + enabled；监听端口；cron + systemd timers（Windows 计划任务）；证书；顶层已安装包（可选，限条数）。
   - 存储：`host_profiles` 表，`hostId` 唯一；TTL 24h；连接后后台刷新；设置页可手动刷新。
   - 大小：只存结构化摘要 + 原始关键行，不存全量 `systemctl list-units` 输出。
2. 基线 diff：
   - `host_diff` 工具：当前画像 vs 上次基线，返回新增/移除/变化的服务、端口、cron、证书、包版本。
   - 变更前后也可用 WP2 的 pre-state 做 diff（服务 active、端口、配置 hash）。
3. Agent 工具：
   - `host_profile`（读）：按需取完整画像，支持 `sections` 过滤。
   - `host_diff`（读）：基线与当前差异。
   - `change_history`（读）：最近 N 条变更/回滚/失败，来自 `change_records` + `audit_logs`；这是 F14 的修复。
4. 提示词注入：
   - 任务开始时只注入摘要（OS、init、包管理器、Top 服务、监听端口、最近一次变更），上限 1500 字符；完整内容按需调工具。
   - 画像只注入摘要，完整内容按需取，避免撑爆上下文。

**文件**
- 新增：`lib/models/host_profile.dart`、`lib/services/host_profile_service.dart`。
- 修改：`agent_tool.dart`（注册 3 个只读工具）、`agent_engine.dart`（摘要注入）、`daos.dart` + `db_init.dart`（新表）、`server_monitor_service.dart`（复用采集逻辑）、`settings` 页面（刷新/查看）、`l10n`。

**验收**
- Linux（systemd）与 Windows（PowerShell）采集；macOS 尽力。
- 画像持久化、TTL、手动刷新；重启 app 后仍在。
- `host_diff` 能发现“新增监听端口/服务停止/证书变化”。
- `change_history` 能回答“最近 24h 改了什么”。
- 提示词增量 ≤1500 字符；无画像时降级不报错。

**风险**
- 采集命令在老旧系统不存在 → 逐项容错，缺项标“未知”，不阻断。
- 画像含敏感信息 → 不采集环境变量值、密钥、完整命令行；只存服务/端口/路径。
- 采集耗时 → 后台执行，任务开始时用缓存；提供“刷新”按钮。

---

### WP4 变更后验证与完成门

**目标**：任务结束前，变更必须有可验证的证据；“未验证”只能作为诚实的结论，不能伪装成“已完成”。

**现状与差距**
- 有：`VerificationDetector`（少量命令徽标）、提示词第 9 条“变更后验证”、finish 幻觉门控。
- 缺：结构化 `verify` 工具、覆盖服务/端口/HTTP/配置/日志/进程的检查、finish 强门控、前后状态 diff。

**方案**
1. `VerificationService` + `verify` 工具（只读）：
   - 检查类型：
     - `service`：active/enabled；
     - `port`：监听（ss/netstat）；
     - `http`：状态码/响应时间/关键字（`curl -fsS`）；
     - `config`：nginx -t / sshd -t / visudo -c / systemd-analyze verify / compose config；
     - `log`：`journalctl -u <svc> -n 50 -p err` 或指定文件尾部，检查错误关键字；
     - `process`：进程存在/数量；
     - `disk`：使用率阈值。
   - 返回结构化 `VerificationReport`：每项 expected/actual/pass/fail/evidence。
2. finish 门控：
   - 条件：本次任务发生过修改类命令或写工具（change ledger 非空，或有写工具执行记录），且最后一次变更后没有成功 `verify`。
   - 行为：注入 system 提示“先验证”；模型必须调用 `verify` 或在 finish 的“现状”里明确“未独立验证”；最多 2 次提醒后放行，但操作单标记“未验证”。
   - 与现有 `_finishWithoutExecCount` / 计划门控同一套“有限重试 + 放行”模式，避免死循环。
3. 前后状态 diff：
   - 用 WP2 的 checkpoint pre-state 与 verify post-state 对比：服务 active、端口、配置 hash、进程数；在操作单显示“已变化/未变化”。
4. UI：
   - 操作单徽标改为读结构化报告，不再只靠正则；失败项红色可见。
   - `verify` 命令卡显示检查项列表与证据。

**文件**
- 新增：`lib/services/verification_service.dart`（或扩展现有 `verification_detector.dart`）、`lib/models/verification_report.dart`。
- 修改：`agent_tool.dart`（注册 verify）、`agent_engine.dart`（finish 门控、徽标）、`operation_sheet.dart`（报告渲染）、`prompts.dart`（验证规则）、`l10n`。

**验收**
- 单测：每类检查的 pass/fail/未知；门控 2 次提醒后放行；无变更任务不触发。
- E2E：改 nginx 配置 → `nginx -t` 失败 → 阻止 finish；修复后 → `systemctl is-active` + 端口 + HTTP 通过 → 完成。
- 诚实性：无法验证时 finish 标记“未验证”，不显示绿色。

**风险**
- 健康检查本身误判 → 检查项必须带 expected/actual，未知不判 pass。
- 额外命令增加步骤 → 只在有变更时触发；只读任务不强制。
- 远程环境缺 curl/systemctl → 按能力降级，明确“不支持”。

---

### WP5 托管后台作业

**目标**：让备份、构建、迁移、rsync 等长任务可以启动、轮询、看日志、取消，并且退出码可观测；用托管作业替代裸 `&`。

**现状与差距**
- 有：前台执行 + timeout、exit code marker、断线重连、命令预检。
- 缺：作业注册表、日志文件、状态轮询、取消、退出码收集。

**方案**
1. `ManagedJobService` + 工具：
   - `job_start(command, description, timeout?)` → `jobId`；
   - `job_status(jobId)` → running/exited/failed、exitCode、duration、pid；
   - `job_logs(jobId, tail?)` → 尾部 N 行（上限 8000 字符）；
   - `job_cancel(jobId)` → 终止进程组（需确认）；
   - `job_list(hostId?)` → 当前/历史作业。
2. POSIX 包装：
   - `setsid sh -c '<command>; echo $? > <exitfile>' > <log> 2>&1 & echo $!`；
   - 状态：`kill -0 <pid>` + exitfile；取消：`kill -TERM -<pid>`（进程组）。
3. Windows 包装：
   - `Start-Process powershell -PassThru` + wrapper 写 exit code；状态 `Get-Process` / exit file；取消 `Stop-Process -Id`。
   - 具体参数在实现时按 PowerShell 5.1 验证，不假设 `&&`。
4. DB `managed_jobs`：id、hostId、taskId、command、pid、logPath、exitPath、status、exitCode、startedAt、finishedAt。
5. 安全：
   - `job_start` 本质是“执行任意命令”，建议定为 `ToolKind.destructive`（或新增 `execute` 类型），确保即使 WP1 关闭也会走确认；命令内容仍走 SafetyGuard，不允许模型用 `job_start` 绕过确认。
   - 作业日志/退出文件放受控目录；清理按 TTL（默认 7 天）。
   - 每主机并发上限（默认 3），超出拒绝并提示。
6. 与 ReAct 的关系：
   - 启动后立即返回，不阻塞；模型在后续轮次调用 `job_status`/`job_logs`。
   - 日志只取尾部，避免撑爆上下文。

**文件**
- 新增：`lib/models/managed_job.dart`、`lib/services/managed_job_service.dart`、`lib/widgets/managed_jobs_panel.dart`（可选）。
- 修改：`agent_tool.dart`（注册 5 个工具）、`agent_engine.dart`（作业生命周期/取消）、`command_executor.dart`（包装执行）、`daos.dart` + `db_init.dart`、`prompts.dart`、`l10n`。

**验收**
- Linux：`sleep 30; echo done` 启动 → running → exited 0；`exit 7` → exitCode 7；取消 → killed。
- Windows：等价脚本通过。
- 断线/重连：作业仍在远端运行，重连后 `job_status` 能读；日志可 tail。
- 日志截断：超大日志只回尾部；不撑爆上下文。
- 并发上限/超时/清理。

**风险**
- 远端进程组管理差异（setsid 不存在）→ 降级为单 pid + 提示。
- 作业泄漏 → TTL + 每主机上限 + 任务结束时提示。
- 安全边界 → 作业命令与普通命令同一安全门；`job_start` 不绕过 plan/confirm。

---

### WP6 多机发布编排

**目标**：把 `exec_batch` 从“一起跑”升级为“可控发布”：批次、灰度、健康门、失败中止/回滚、漂移检查。

**现状与差距**
- 有：`exec_batch`（只读并行、修改串行、`stopOnFailure`）、`HostRole`（任务级部署矩阵）、`check_connectivity`、`diff_files`、`collect_file`。
- 缺：持久拓扑/依赖、批次策略、逐批健康门、失败自动回滚、发布前后漂移。

**方案（v1 范围收敛）**
1. `RolloutPlan`：
   - `hostIds`、`batches`（按 group/role/显式列表）、`canaryCount`（默认 1）、`maxParallel`（默认 1）、`stopOnFailure`、`rollbackOnFailure`、`healthCheck`（复用 WP4 的 verify spec）。
   - 依赖顺序用显式 batches 或 HostConfig.group 排序。
2. 执行：
   - 每批：先跑 `host_diff`/画像一致性检查（可选），再执行命令/工具，再跑健康门。
   - 健康门失败：停止后续批次；若 `rollbackOnFailure`，对已执行批次执行 WP2 的任务级回滚（按主机）。
   - 只读批次可并行；修改批次默认串行/小批量，保持现有安全语义。
3. 工具：
   - `rollout_plan`（只读，生成计划与矩阵）与 `rollout_execute`（编排，需确认）；或扩展现有 `exec_batch` 的 `mode`/`healthCheck` 参数。**建议新增工具**，避免改坏现有契约。
4. UI：
   - 复用/扩展现有编排矩阵：每台主机显示 pending/running/success/failed/skipped、输出、验证结果、回滚状态；支持暂停/中止。

**文件**
- 修改：`multi_host_executor.dart`（批次/健康门/回滚钩子）、`agent_tool.dart`（新工具）、`agent_engine.dart`（编排提示与确认）、`orchestrator_state.dart`（批次/健康门状态）、`operation_sheet.dart` / 编排 UI、`prompts.dart`、`l10n`。
- 依赖：WP3（画像/漂移）、WP4（健康门）、WP2（回滚）。

**验收**
- 3 台主机、canary=1、健康门失败 → 停止后续批次，canary 回滚。
- 全部健康 → 完成，矩阵逐机证据齐全。
- 漂移：发布前发现目标机配置与基线不一致 → 警告并要求确认。
- 单测：批次计算、stopOnFailure、回滚顺序、取消/断线。

**风险**
- 发布语义复杂，容易过度设计 → v1 聚焦“批次 + 健康门 + 失败停止/回滚”，控制复杂度。
- 多机回滚时间长 → 只回滚已执行批次；报告逐机状态。
- 权限：`rollout_execute` 走确认；全自动也保留审计与 checkpoint。

---

### WP7 定时 Runbook 与触发

**目标**：让巡检、备份、证书检查、容量检查可以按计划自动跑，并把结果通知到人；把 Agent 从“聊天工具”推进到“运维平台”。

**现状与差距**
- 有：Runbook（agent/command、变量、执行次数/最近执行）、通知 webhook（出站）、目标模式（持续续跑）。
- 缺：调度器、触发器、执行结果沉淀、失败重试/告警。

**方案**
1. `RunbookSchedule` 模型：`runbookId`、`hostIds`、`cron`/`interval`、`permissionMode`、`enabled`、`notify`、`lastRun`、`nextRun`。
2. 调度器：
   - 桌面端优先（Windows/macOS/Linux）；移动端按平台后台能力后续评估。
   - app 运行或托盘/后台服务运行时触发；错过执行按策略“补跑一次/跳过”。
   - 触发后：command 类型直接执行命令；agent 类型启动一次 Agent 任务（带 runbook 内容与变量）。
3. 权限：
   - 读类巡检默认自动执行；写类动作默认需要审批（除非该 schedule 显式设为 fullAuto，并在创建时强警告）。
   - 每次执行生成 run 记录：开始/结束、结果、证据、是否通知。
4. 通知：
   - 复用现有 `NotificationService` 出站 webhook；失败/成功按配置发送。
5. 与目标模式的区别：
   - `/goal` 是“一个目标持续续跑”；schedule 是“按时间反复执行一个 Runbook”。两者可组合（定时启动一个 goal），但不互相替代。

**文件**
- 新增：`lib/models/runbook_schedule.dart`、`lib/services/runbook_scheduler.dart`、`lib/pages/runbook_schedules_page.dart`（或 Runbook 页内嵌）。
- 修改：`runbook_provider.dart`、`db_init.dart` + `daos.dart`（新表）、`main.dart`（启动调度）、`runbook` 页面、`notification_service.dart`（结果通知）、`l10n`。

**验收**
- 假时钟单测：到点触发、错过补跑/跳过、重复触发去重、禁用后不跑。
- 读类巡检自动执行；写类默认等待审批。
- 结果落库 + 通知；失败不静默。
- 重启 app 后 schedule 仍在，nextRun 正确。

**风险**
- 桌面后台/托盘生命周期 → 先做“app 运行期间”的调度，再评估托盘常驻。
- 移动端后台被杀 → 先覆盖桌面端，UI 明确提示能力范围。
- 写类自动执行风险 → 默认 ask；fullAuto 需显式警告 + 审计。

---

## 4. 分期与依赖

### 4.1 分期

| 期 | 工作包 | 内容 | 规模 |
|---|---|---|---|
| **P0** | WP2 → WP1 → WP4 | 任务级 checkpoint → 变更计划/影响面/dry-run → 验证门 | L + L + M |
| **P1** | WP3 → WP5 → WP6 | 主机画像/基线/变更历史 → 托管后台作业 → 多机发布编排 | M + M + L |
| **P2** | WP7 | 定时 Runbook / 触发 | M + 平台验证 |

### 4.2 依赖关系

- WP1 依赖 WP2 提供“可执行回滚计划”；可在 WP2 接口确定后并行开发。
- WP4 依赖 WP2 的 pre-state 做前后对比；可先读已有 `PreSnapshot` 降级。
- WP6 依赖 WP3（漂移/画像）、WP4（健康门）、WP2（回滚）。
- WP7 依赖 Runbook 现有模型；不依赖 WP1–WP6，但写类调度应复用 WP1/WP4。
- 不建议把 WP1 和 WP6 同时塞进一期：两者都改 `agent_engine.dart` 与 UI，冲突面大。

### 4.3 并行与合并顺序（若用 worktree）

1. WP2（checkpoint 服务 + 数据模型 + 引擎钩子）
2. WP1（计划卡 + diff + dry-run + 审批）——基于 WP2 接口
3. WP4（verify 工具 + finish 门）——基于 WP2 pre-state
4. 合并顺序：WP2 → WP1 → WP4；每步 `flutter analyze` + 全量测试。
5. P1：WP3 先合，WP5/WP6 可并行（不同文件为主），最后 WP6 接 WP3/WP4/WP2。

---

## 5. 文件归属与冲突矩阵

| 文件 | WP1 | WP2 | WP3 | WP4 | WP5 | WP6 | WP7 |
|---|---|---|---|---|---|---|---|
| `lib/models/change_plan.dart` | 新增主 | | | | | | |
| `lib/models/task_checkpoint.dart` | | 新增主 | | | | | |
| `lib/models/host_profile.dart` | | | 新增主 | | | | |
| `lib/models/managed_job.dart` | | | | | 新增主 | | |
| `lib/models/runbook_schedule.dart` | | | | | | | 新增主 |
| `lib/services/change_plan_service.dart` | 新增主 | | | | | | |
| `lib/services/checkpoint_service.dart` | 接口 | 新增主 | | 读 | | 读 | |
| `lib/services/host_profile_service.dart` | 读 | | 新增主 | 读 | | 读 | 读 |
| `lib/services/verification_service.dart` | 读 | | | 新增主 | | 读 | 读 |
| `lib/services/managed_job_service.dart` | | | | | 新增主 | | |
| `lib/services/rollout_service.dart` | | | | | | 新增主 | |
| `lib/services/runbook_scheduler.dart` | | | | | | | 新增主 |
| `lib/services/agent_engine.dart` | ✏️ 计划门 | ✏️ capture | ✏️ 注入 | ✏️ finish 门 | ✏️ 作业 | ✏️ 编排 | |
| `lib/services/agent_tool.dart` | ✏️ 写工具 | ✏️ capture | ✏️ 新工具 | ✏️ verify | ✏️ 新工具 | ✏️ 新工具 | |
| `lib/services/multi_host_executor.dart` | | | | | | ✏️ 主 | |
| `lib/services/change_record_service.dart` | ✏️ planId | ✏️ taskId | | | | | |
| `lib/core/prompts.dart` | ✏️ 规则 | | ✏️ 摘要 | ✏️ 验证 | ✏️ 作业 | ✏️ 编排 | |
| `lib/models/agent_event.dart` | ✏️ 事件 | ✏️ 事件 | | ✏️ 报告 | ✏️ 作业 | ✏️ 批次 | |
| `lib/core/db_init.dart` + `daos.dart` | | ✏️ 表 | ✏️ 表 | | ✏️ 表 | | ✏️ 表 |
| `lib/pages/terminal_page.dart` | ✏️ 卡片 | ✏️ 回滚 | ✏️ 画像 | ✏️ 徽标 | ✏️ 作业面板 | ✏️ 矩阵 | ✏️ 调度页 |
| `lib/l10n/app_*.arb` | ✏️ | ✏️ | ✏️ | ✏️ | ✏️ | ✏️ | ✏️ |

**冲突热点**：`agent_engine.dart`、`agent_tool.dart`、`terminal_page.dart`、`db_init.dart`。建议每个 WP 独立 worktree，合并顺序固定；`agent_tool.dart` 注册表按 WP 追加，避免行内冲突。

---

## 6. 数据模型与 schema

当前 schema 版本：`_schemaVersion = 13`（[db_init.dart:28](../ai_terminal/lib/core/db_init.dart#L28)）。新表按 v14 迁移，全部为 additive，不删旧表。

> 现有库的表名是 snake_case、列名是 camelCase（见 `change_records` / `audit_logs`），新表沿用同一风格，避免实现时二次改名。

```sql
-- 变更计划
CREATE TABLE change_plans (
  id TEXT PRIMARY KEY,
  taskId TEXT NOT NULL,
  hostId TEXT NOT NULL,
  targetType TEXT NOT NULL,
  target TEXT NOT NULL,
  command TEXT,
  toolName TEXT,
  riskLevel TEXT NOT NULL,
  planJson TEXT NOT NULL,       -- 影响面/diff/回滚/验证/dry-run
  status TEXT NOT NULL,         -- pending/approved/rejected/expired/executed
  createdAt INTEGER NOT NULL,
  approvedAt INTEGER,
  expiresAt INTEGER
);
CREATE INDEX idx_change_plans_task ON change_plans(taskId);
CREATE INDEX idx_change_plans_host ON change_plans(hostId, createdAt);

-- 任务级 checkpoint
CREATE TABLE task_checkpoints (
  id TEXT PRIMARY KEY,
  taskId TEXT NOT NULL,
  hostId TEXT NOT NULL,
  status TEXT NOT NULL,         -- open/committed/rolled_back/partial
  sizeBytes INTEGER NOT NULL DEFAULT 0,
  createdAt INTEGER NOT NULL,
  finalizedAt INTEGER,
  expiresAt INTEGER
);
CREATE TABLE checkpoint_entries (
  id TEXT PRIMARY KEY,
  checkpointId TEXT NOT NULL,
  kind TEXT NOT NULL,           -- file/service/package/command
  target TEXT NOT NULL,
  backupPath TEXT,
  beforeJson TEXT,              -- mode/owner/sha256/active/enabled/version
  rollbackCommand TEXT,
  sequence INTEGER NOT NULL,
  createdAt INTEGER NOT NULL
);
CREATE INDEX idx_checkpoint_entries_cp ON checkpoint_entries(checkpointId, sequence);

-- 主机画像
CREATE TABLE host_profiles (
  hostId TEXT PRIMARY KEY,
  collectedAt INTEGER NOT NULL,
  os TEXT,
  kernel TEXT,
  initSystem TEXT,
  packageManager TEXT,
  shell TEXT,
  hostname TEXT,
  timezone TEXT,
  summaryJson TEXT,             -- 服务/端口/cron/证书/包摘要
  baselineHash TEXT
);

-- 托管作业
CREATE TABLE managed_jobs (
  id TEXT PRIMARY KEY,
  hostId TEXT NOT NULL,
  taskId TEXT,
  command TEXT NOT NULL,
  description TEXT,
  pid INTEGER,
  logPath TEXT,
  exitPath TEXT,
  status TEXT NOT NULL,         -- starting/running/exited/failed/cancelled
  exitCode INTEGER,
  startedAt INTEGER NOT NULL,
  finishedAt INTEGER,
  expiresAt INTEGER
);
CREATE INDEX idx_managed_jobs_host ON managed_jobs(hostId, startedAt);

-- 定时 Runbook
CREATE TABLE runbook_schedules (
  id TEXT PRIMARY KEY,
  runbookId TEXT NOT NULL,
  hostIds TEXT NOT NULL,        -- JSON array
  cron TEXT,
  intervalSeconds INTEGER,
  permissionMode TEXT NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 1,
  notify INTEGER NOT NULL DEFAULT 1,
  lastRunAt INTEGER,
  nextRunAt INTEGER,
  createdAt INTEGER NOT NULL
);
```

**迁移注意**
- 全部 `CREATE TABLE IF NOT EXISTS` + 索引；不修改既有列。
- `change_records` 增加 `taskId`、`checkpointId`、`planId`（可空）用于关联；现有行保持 NULL。
- 迁移失败不阻塞启动：记录日志，相关功能降级（例如“无 checkpoint 时只保留台账”）。
- 加密数据库（SQLCipher）路径不变；移动端迁移测试沿用现有 `database_migration`。

---

## 7. 权限与安全

| 能力 | ToolKind / 入口 | 默认门控 | 说明 |
|---|---|---|---|
| 变更计划 | 引擎内部 | 展示 + 审批 | `warn`/write 工具触发；全自动可自动批准但必须展示并审计 |
| checkpoint 回滚 | 用户按钮 | 确认 | 回滚本身是写操作；`SafetyGuard.blocked` 不允许自动回滚 |
| `host_profile` / `host_diff` / `change_history` | read | 免确认 | 只读；不采集密钥/环境变量值 |
| `verify` | read | 免确认 | 只读检查；未知不判 pass |
| `job_start` | destructive / execute | 确认 + 走 WP1 计划 | 不允许绕过安全门；每主机并发上限 |
| `job_cancel` | destructive | 确认 | 终止进程组；确认后执行 |
| `rollout_execute` | orchestration | 确认 | 全自动保留审计与 checkpoint |
| `runbook_schedules` | write（配置）/任务 | 创建时确认；执行按档位 | 写类默认 ask；fullAuto 需显式警告 |

**硬约束**
- `SafetyGuard` 的判定保持不变；计划/checkpoint 是“审批与恢复层”。
- 全自动档仍受封网期、路径安全、敏感文件限制。
- checkpoint 备份目录权限 0700；不进入 git、不同步云端；保留期后清理。
- 回滚/验证失败必须进入 `failed` 或明确“未验证”，不得标记 `completed`（R5）。
- 所有跨 `await` 的 checkpoint/plan/作业操作必须做代际检查（R1/R3）；回调清理顺序沿用 AGENTS.md R2。

---

## 8. 验收与测试矩阵

### 8.1 通用门禁

- `flutter analyze`：与基线对比，0 新增 error；改动文件 0 新增 issue。
- `flutter test`：全量通过；新增用例按 WP 归档。
- 真机：Windows Release + Linux SSH 演示机 + 真实模型；关键路径至少各跑一遍。
- 每个 WP 独立提交，提交信息中文 conventional commit；不 push。

### 8.2 分 WP 测试

| WP | 单测 | 引擎/契约 | E2E |
|---|---|---|---|
| WP1 | 计划生成、diff、影响面降级、校验失败、超时 | 写工具触发计划门；全自动审计；只读不触发 | 改 nginx 配置：计划卡 → 批准 → 执行 → diff 一致 |
| WP2 | 采集/超限/逆序回滚/部分失败 | 取消/断线/终态一致性；R1 代际 | 3 文件 + 1 服务修改 → 回滚恢复 |
| WP3 | 画像解析、diff、TTL、敏感字段过滤 | 提示词 ≤1500 字符；工具只读 | 重启 app 后画像仍在；`change_history` 可答 |
| WP4 | 每类检查 pass/fail/unknown；门控重试 | finish 门 2 次放行；无变更不触发 | nginx 检查失败阻止 finish；修复后通过 |
| WP5 | 作业状态/退出码/日志截断/并发上限 | 取消/重连/任务结束清理 | Linux/Windows 长任务启动、轮询、取消 |
| WP6 | 批次、canary、stopOnFailure、回滚顺序 | 矩阵事件/确认/审计 | 3 机 canary 失败 → 停止 + 回滚 |
| WP7 | 假时钟、错过补跑、去重、禁用 | 写类审批；结果落库/通知 | 定时只读巡检跑通并通知 |

### 8.3 E2E 场景脚本（建议固化为测试）

1. **配置变更闭环**：读取 nginx.conf → 生成 diff → `nginx -t` 通过 → 批准 → 写入 → `systemctl reload` → `is-active` + 端口 + HTTP 200 → 完成。
2. **失败回滚**：改配置 → 重启失败 → 自动/手动回滚 → 原配置恢复 → 服务恢复 → 报告。
3. **长任务**：`job_start` 备份脚本 → `job_status` 轮询 → `job_logs` 看进度 → 完成 exit 0。
4. **多机发布**：3 台，canary 1 台失败 → 停止，canary 回滚，其余 skipped。
5. **定时巡检**：schedule 到点 → 只读巡检 → 结果通知。

---

## 9. 风险与回滚

| 风险 | 影响 | 缓解 | 回滚 |
|---|---|---|---|
| 远程 checkpoint/日志占满磁盘 | 目标机磁盘告警 | 单文件/单任务上限 + TTL + 启动清理 + 磁盘余量检查 | 删除 checkpoint 目录；关闭 checkpoint 设置 |
| 计划卡打断简单操作 | 体验变慢 | 只对 warn/write 触发；info 默认不触发；可设置关闭 | 功能开关 `agent.changePlan.enabled=false` |
| 验证误判 | 假绿/假红 | expected/actual/evidence；unknown 不判 pass | 关闭 finish 门，保留徽标 |
| 回滚本身失败 | 状态更差 | 逆序 + 每步报告 + 失败即停；回滚前 `.displaced` | 保留备份；人工按报告处理 |
| Windows 差异 | 作业/服务/画像不可用 | PowerShell 5.1 适配 + 平台能力探测 + 真机测试；缺项降级为“未知” | 按平台关闭对应采集/作业能力，保留核心变更闭环 |
| 定时调度平台限制 | 移动端受限 | 先覆盖桌面端；UI 明示 | 关闭调度，保留手动 Runbook |
| schema 迁移失败 | 启动异常 | additive 迁移 + 备份 + 失败降级 | 回滚 app 版本；数据库备份恢复 |
| 引擎复杂度上升 | 状态机 bug | 按现有架构抽纯函数/服务；R1/R3/R5 测试 | 每 WP 独立 commit，可单独 revert |

**默认开关建议**
- `agent.changePlan.enabled`：开（warn/write）。
- `agent.checkpoint.enabled`：开。
- `agent.verifyGate.enabled`：开。
- `agent.managedJobs.enabled`：开。
- `agent.rollout.enabled`：关（实验，显式开启）。
- `agent.scheduler.enabled`：关（实验，显式开启）。

---

## 10. 成功指标与决策项

### 10.1 成功指标

- 变更类任务中，**有计划 + 有 checkpoint + 有验证**的比例。
- 失败任务中，**回滚成功率**与回滚耗时。
- finish 时“未验证”标注率下降，且没有把未验证写成已验证（抽检）。
- 长任务（>60s）**不再因前台超时失败**的比例。
- 多机发布中，**失败批次止损率**（未扩散到后续批次）。
- 用户对变更卡片的批准/取消比例（判断计划质量与打扰度）。

### 10.2 需要确认的决策项

1. P0 是否按 **WP2 → WP1 → WP4** 的顺序做，还是先做 WP1 的计划卡（用户可见）再补 checkpoint。
2. checkpoint 保留期与容量上限（默认 7 天 / 200MB 每任务）是否合适。
3. 计划卡默认触发范围：只 warn/write，还是连 `info` 也触发。
4. WP5 作业是否允许在“全自动”档下无确认启动（建议仍走计划，但可自动批准）。
5. WP7 是否先覆盖桌面端，移动端按平台能力后续评估。
6. P1 是否把 WP6 多机发布纳入本季度，还是先做 WP3 + WP5。

---

## 11. 一句话总结

**聚焦“看懂环境、敢动生产、动完能证明也能退回”。** 先把变更计划、任务级 checkpoint、验证门做成引擎能力，再用托管作业和多机发布把运维闭环补全。
