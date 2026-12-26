# 变更台账优化设计（可读化 · 回滚状态落账 · 证据链）

- 日期：2026-12-19
- 状态：**设计稿，未实施**
- 范围：`ai_terminal/` 变更台账：数据模型、DAO、写入链路、回滚链路、台账页面
- 关联文档：
  - [agent-operation-sheet-design.md](./agent-operation-sheet-design.md)（操作单与变更台账的关系）
  - [agent-ops-capability-optimization-plan.md](./agent-ops-capability-optimization-plan.md)（WP2 checkpoint、任务级回滚、台账按任务分组）
  - [agent-builtin-tools-timeline-design.md](./agent-builtin-tools-timeline-design.md)（本机文件还原对、回收区）
  - [agent-local-exec-design.md](./agent-local-exec-design.md)（本机变更与远程台账的隔离）

> 行号是当前快照；`agent_engine.dart`、`terminal_page.dart` 仍在增长，定位以符号名为准。

---

## 0. 结论先行

台账是用户回答 **"AI 刚才改了什么、会影响谁、能不能退、退没退成"** 的界面。现在它只回答了"命令原文是什么、当初成功没有"。用户看到一条 `sed -i 's/proxy_pass .../' /etc/nginx/nginx.conf`，仍要自己去读命令、猜影响、判断能不能退。

五项优化，按优先级：

| 优先级 | 工作包 | 一句话 | 性质 |
|---|---|---|---|
| **P0** | WP1 卡片详情（解释 / 影响范围 / 回滚方式） | 把已在 `RiskExplainer` / `ReversibilityAssessor` 里的分析接到台账卡片，不新造判定 | 展示层 |
| **P0** | WP2 回滚状态落账 | `rolledBack` 单 bool 扩成枚举 + 时间 + 错误；任务级回滚的跳过/失败/未处理回写到记录 | 数据模型 + 回滚链路 |
| **P1** | WP3 执行证据 | 落 `exitCode` / `durationMs` / 脱敏截断的输出摘要，详情里可见 | 数据模型 + 写入链路 |
| **P1** | WP4 结构化目标与来源 | `source` / `targets` / `diffAdditions` / `diffDeletions`，影响范围写到具体对象，文件类显示还原来源 | 数据模型 + 写入链路 |
| **P2** | WP5 筛选、搜索、分页 | 关键字搜索 + 类型/状态筛选 + "加载更多"，取消 200 条静默截断 | 交互层 |

两条贯穿原则：

1. **事实落库，推断现算。** 执行结果（退出码、耗时、输出摘要、回滚结果）是发生过的事实，写入时快照进库；命令解释、影响说明、可逆性判定是**从命令文本推断的**，渲染时现算 —— 规则改进后历史记录自动受益，且不与已落的 `rollbackCommand` 事实混淆。
2. **推断不是事实，判不出就说不确定。** 沿用 `ReversibilityAssessor` 的既有纪律（"宁可说'不确定'，也不给假确定性"、"不喊狼来了"）：只读记录不挂"不可回滚"徽标；未知程序不编造解释。

兼容性：全部变更 additive（新列可空、旧行可读），不改既有列语义。唯一行为变更：`rolledBack` 保留为 `rollbackStatus == success` 的兼容镜像。

---

## 1. 现状事实（二次确认）

| 编号 | 核实结论 | 代码证据 | 对方案的含义 |
|---|---|---|---|
| **F1** | **台账卡片只有类型徽标、命令原文、成功/失败、主机名、回滚按钮。** `rollbackDescription` 在写入时赋值（"可自动回滚" / "本机文件还原"），但页面从未渲染它。 | [change_records_page.dart:606-761](../ai_terminal/lib/pages/change_records_page.dart#L606-L761)（卡片）、[change_record_service.dart:199-200](../ai_terminal/lib/services/change_record_service.dart#L199-L200)（写入后无人读） | WP1 先补"看懂这条记录"的展示 |
| **F2** | **解释 / 影响 / 可逆性判定已经存在，但没有接进台账。** `RiskExplainer.explain` 按命令类型给出影响说明、原因、回滚命令与可逆性；`explainTool` 按工具给出影响与还原提示，并用能力矩阵判可逆性。 | [risk_explainer.dart:63-76](../ai_terminal/lib/utils/risk_explainer.dart#L63-L76)、[:89-111](../ai_terminal/lib/utils/risk_explainer.dart#L89-L111)、[:113-143](../ai_terminal/lib/utils/risk_explainer.dart#L113-L143)；[reversibility.dart:59-176](../ai_terminal/lib/services/reversibility.dart#L59-L176) | WP1 直接复用，禁止在页面复制一份文案 |
| **F3** | **"可回滚"是窄二值。** `isRollbackable` 只问"有没有远程回滚命令或本机还原对"；`buildRollbackCommand` 只覆盖 install / start / stop / 少数文件命令，uninstall / restart / 文件操作 / 权限 / other 全部返回 `null`。 | [change_record.dart:42-46](../ai_terminal/lib/models/change_record.dart#L42-L46)；[change_record_service.dart:123-172](../ai_terminal/lib/services/change_record_service.dart#L123-L172) | 不能拿 `isRollbackable == false` 当"不可逆"展示；回滚方式要分四档（可自动 / 可还原 / 不可 / 判不出），来源是 `ReversibilityAssessor` |
| **F4** | **回滚结果只有一个 `rolledBack` bool，且失败/跳过不留痕。** 单条回滚失败、任务回滚的跳过项（不可逆 / 手工改过）与失败后未处理项只在 snackbar 里出现，关掉就丢；`TaskRollbackReport` 只有计数与字符串，没有记录级结果。 | [change_record.dart:70](../ai_terminal/lib/models/change_record.dart#L70)；[change_record_service.dart:300-302](../ai_terminal/lib/services/change_record_service.dart#L300-L302)；[task_rollback.dart:24-69](../ai_terminal/lib/services/task_rollback.dart#L24-L69)；[change_records_page.dart:357-399](../ai_terminal/lib/pages/change_records_page.dart#L357-L399) | WP2：回滚结果落账，任务回滚按记录回写 |
| **F5** | **台账没有执行证据。** `ChangeRecord` 没有退出码、耗时、输出摘要；`CommandResult` 有这些字段；`audit_logs` 存了脱敏输出但没有与台账记录关联的列（无法按记录反查）。 | [change_record.dart:15-99](../ai_terminal/lib/models/change_record.dart#L15-L99)；[command_executor.dart:145-171](../ai_terminal/lib/services/command_executor.dart#L145-L171)；[audit_logger.dart:63-84](../ai_terminal/lib/utils/audit_logger.dart#L63-L84)；[db_init.dart:891-900](../ai_terminal/lib/core/db_init.dart#L891-L900) | WP3：证据直接落在 `ChangeRecord`，不靠关联查询 |
| **F6** | **没有结构化的"作用对象 / 来源 / diff"。** 文件类变更的 `command` 是拼出来的展示串（`describeFileToolChange`），无法反推工具名与参数；`CommandProfile.targetPaths` 已有路径特征但未落库；`file_patch` 的 `+N -M` 只进了内存里的 `OperationChange`，没进台账。 | [change_record_service.dart:58-84](../ai_terminal/lib/services/change_record_service.dart#L58-L84)；[command_profile.dart:33](../ai_terminal/lib/core/command_profile.dart#L33)；[agent_tool.dart:51-52](../ai_terminal/lib/services/agent_tool.dart#L51-L52)；[agent_engine.dart:4820-4821](../ai_terminal/lib/services/agent_engine.dart#L4820-L4821) | WP4：落 `source` / `targets` / diff 统计；旧记录 `source=null` 时降级展示，不做启发式猜测 |
| **F7** | **筛选弱、静默截断。** 只有"全部 / 仅可撤销 / 仅当前主机"三个选项；`limit` 硬编码 100/200，超过的部分静默消失，没有搜索。 | [change_records_page.dart:27-48](../ai_terminal/lib/pages/change_records_page.dart#L27-L48)；[change_record_service.dart:225-233](../ai_terminal/lib/services/change_record_service.dart#L225-L233)；[daos.dart:1040-1045](../ai_terminal/lib/services/daos.dart#L1040-L1045) | WP5：搜索 + 筛选 + 加载更多；注意缓存本身是全量加载（启动时 `loadCache`） |
| **F8** | **四个写入点。** shell 命令（引擎）、文件工具（`_recordToolFileChange`）、多机批量（`MultiHostExecutor._recordBatchChanges`）、工作流（`runbook_run`）。新字段四处都要透传；批量与工作流目前只传 `conversationId` / `taskId` 中的一个。 | [agent_engine.dart:4187-4222](../ai_terminal/lib/services/agent_engine.dart#L4187-L4222)、[:4780-4829](../ai_terminal/lib/services/agent_engine.dart#L4780-L4829)；[multi_host_executor.dart:392-419](../ai_terminal/lib/services/multi_host_executor.dart#L392-L419)；[workflow_tools.dart:687-699](../ai_terminal/lib/services/workflow_tools.dart#L687-L699) | 写入点清单进验收；不扩大本次对分组逻辑的改动 |
| **F9** | **文案双轨（ARB + `UiText.t`）。** 页面既有 `l10n.*`（14 语 ARB 生成）也有 `UiText.t(zh, en)`；`UiText.t` 会查 14 语索引，未收录时回落 zh/en。 | [ui_text.dart:45-60](../ai_terminal/lib/core/ui_text.dart#L45-L60)；[app_zh.arb:95-127](../ai_terminal/lib/l10n/app_zh.arb#L95-L127) | 新文案统一走 `UiText.t(zh, en)`，不新增 14 套 ARB key |
| **F10** | **迁移机制是 additive 分段升级。** 当前 `schemaVersion = 17`；`_onUpgrade` 按 `oldVersion < N && newVersion >= N` 分段，用 `_ensureColumn` 幂等加列；`createSchemaForTesting` 复用建表路径，`database_migration_test.dart` 覆盖迁移。 | [db_init.dart:28](../ai_terminal/lib/core/db_init.dart#L28)、[:1240-1356](../ai_terminal/lib/core/db_init.dart#L1240-L1356)、[:1367](../ai_terminal/lib/core/db_init.dart#L1367)、[:1236-1237](../ai_terminal/lib/core/db_init.dart#L1236-L1237) | WP2/WP3/WP4 合用一个 v18 迁移 |

---

## 2. 设计原则与边界

1. **不扩回滚覆盖面。** `buildRollbackCommand` 的判定逻辑本次不动（扩正则推断回滚命令是 [agent-ops-capability-optimization-plan.md](./agent-ops-capability-optimization-plan.md) WP2 的方向）。台账只把"现在能退到什么程度、为什么"讲清楚。
2. **可逆性四档 + 不适用。** 展示口径与 `ReversibilityAssessor` 一致：
   - `full`：可完整还原（执行前做了单文件备份 / 本机还原对）
   - `partial`：可回到等价状态（服务启停、包卸载重装）
   - `none`：不可还原（批量删除、外部代码执行、无备份覆盖）
   - `unknown`：判不出来 —— 文案写"无法确认是否能还原"，**不写"不可回滚"**
   - `applicable == false`（只读）：不显示回滚方式徽标
3. **推断标注来源。** 命令解释 / 影响说明是从命令文本推断的，详情区标注"按命令推断"；`unknown` 与 `other` 类型明确写"请以实际结果为准"。
4. **事实与推断分离。** 推断不落库（渲染时现算）；事实落库（`exitCode`、`durationMs`、`outputExcerpt`、`rollbackStatus`、`rollbackAt`、`rollbackError`）。已落的 `rollbackCommand` / `localRestoreFrom,To` / `type` 作为事实继续保留。
5. **安全与上限（AGENTS.md R7 / R8）。**
   - 输出摘要落库前必须过 `SecretRedactor.redactOutput(command, output)`（与审计日志同口径），再截断到常量上限（默认 400 字符，保留**尾部**；先截输入尾部 2 KB 再脱敏，避免对超大输出做正则）。
   - `targets` 最多 10 项、每项 200 字符；`rollbackError` 最多 300 字符并脱敏。
   - 写库失败不阻断已成功的用户动作（回滚、命令执行），但必须 `agentLogger.warn` 带上下文（hostId、recordId、operation），不静默。
6. **单一事实源。** 解释 / 影响 / 可逆性文案只来自 `RiskExplainer` / `ReversibilityAssessor`；台账页面只做渲染，不复制文案表。
7. **不改执行链路时序。** 新增的只是 `record()` 的可选参数与回滚结束后的状态写回；`agent_engine.dart:4191` 的代际守卫（R1）保持原样。

---

## 3. 数据模型变更

### 3.1 `ChangeRecord` 新字段

文件：[change_record.dart](../ai_terminal/lib/models/change_record.dart)

| 字段 | 类型 | 默认 / 可空 | 含义 |
|---|---|---|---|
| `source` | `String?` | null = 旧记录 | 来源：`'shell'` / `'runbook'` / `'batch'` / 文件工具名（如 `'file_patch'`、`'local_file_delete'`） |
| `targets` | `List<String>?` | null | 作用对象（路径 / 服务 / 包名），落库为 JSON 数组 |
| `exitCode` | `int?` | null | 命令退出码（仅 shell / 工作流 / 批量；工具为 null） |
| `durationMs` | `int?` | null | 执行耗时毫秒 |
| `outputExcerpt` | `String?` | null | 脱敏后的输出摘要（尾部，≤400 字符） |
| `diffAdditions` | `int?` | null | 文件补丁新增行数（`file_patch` / `local_file_patch`） |
| `diffDeletions` | `int?` | null | 文件补丁删除行数 |
| `rollbackStatus` | `ChangeRollbackStatus?` | null = 未尝试 | 回滚结果枚举，见 3.2 |
| `rollbackAt` | `DateTime?` | null | 回滚判定/执行时间（success / failed / skipped* / notProcessed 都写） |
| `rollbackError` | `String?` | null | 失败原因（脱敏截断）；仅 failed 使用 |

保留字段与兼容：

- `rolledBack`（bool）保留，语义收窄为 **`rollbackStatus == success` 的兼容镜像**。所有写路径同时更新两者；读路径优先 `effectiveRollbackStatus`。
- `rollbackDescription` 保留（旧行仍可读），新记录继续写入，但 UI 改为渲染结构化字段后不再依赖它。
- `rollbackHint` getter 保留（确认框 / snackbar 仍用）。

新增便捷 getter：

```dart
ChangeRollbackStatus get effectiveRollbackStatus =>
    rollbackStatus ??
    (rolledBack ? ChangeRollbackStatus.success : ChangeRollbackStatus.none);

bool get hasRollbackOutcome => effectiveRollbackStatus != ChangeRollbackStatus.none;
bool get isPermanentlyUnrollbackable => ... // 不新增二值判定，仅供 UI 用 verdict
```

> 注意：不要新增 `canRollback` 之类的二值 getter 替代 `ReversibilityVerdict`；可逆性口径只在 `reversibility.dart`。

### 3.2 回滚状态枚举

```dart
enum ChangeRollbackStatus {
  none,                 // 未尝试回滚（默认）
  success,              // 已撤销 / 已还原
  failed,               // 尝试了但失败（看 rollbackError）
  skippedUserModified,  // 任务回滚时跳过：之后被人手工改过，不覆盖人的操作
  skippedIrreversible,  // 任务回滚时跳过：该记录没有回滚手段
  notProcessed,         // 任务回滚因前序失败即停，这一步未处理
}
```

### 3.3 SQLite 表结构（v18 迁移）

文件：[db_init.dart](../ai_terminal/lib/core/db_init.dart)

1. `_schemaVersion` 17 → **18**（[:28](../ai_terminal/lib/core/db_init.dart#L28)）。
2. 新建库 DDL（[:837-855](../ai_terminal/lib/core/db_init.dart#L837-L855)）在 `planId` 后追加：

```sql
        source TEXT,
        targets TEXT,
        exitCode INTEGER,
        durationMs INTEGER,
        outputExcerpt TEXT,
        diffAdditions INTEGER,
        diffDeletions INTEGER,
        rollbackStatus TEXT,
        rollbackAt INTEGER,
        rollbackError TEXT
```

3. `_onUpgrade` 末尾追加（沿用 v14/v17 的写法）：

```dart
    // v18: 变更台账可读化（来源/目标/证据/回滚状态）。全部 additive，旧行留 null。
    if (oldVersion < 18 && newVersion >= 18) {
      if (await _tableExists(db, 'change_records')) {
        await _ensureColumn(db, 'change_records', 'source', 'TEXT');
        await _ensureColumn(db, 'change_records', 'targets', 'TEXT');
        await _ensureColumn(db, 'change_records', 'exitCode', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'durationMs', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'outputExcerpt', 'TEXT');
        await _ensureColumn(db, 'change_records', 'diffAdditions', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'diffDeletions', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'rollbackStatus', 'TEXT');
        await _ensureColumn(db, 'change_records', 'rollbackAt', 'INTEGER');
        await _ensureColumn(db, 'change_records', 'rollbackError', 'TEXT');
        // 回填：旧行 rolledBack=1 → success，保证读取层单一判据
        await db.rawUpdate(
          "UPDATE change_records SET rollbackStatus = 'success' "
          "WHERE rolledBack = 1 AND rollbackStatus IS NULL",
        );
      }
    }
```

4. DAO（[daos.dart:1015-1120](../ai_terminal/lib/services/daos.dart#L1015-L1120)）：
   - `_toRow` 增加上述列；`targets` 用 `jsonEncode`，`rollbackStatus` 用 `.name`，`rollbackAt` 用 `millisecondsSinceEpoch`。
   - `_fromRow` 解析时对旧值容错：`rollbackStatus` 无法 `byName` 时回落 `null`（`ChangeRollbackStatus.values.asNameMap()[raw]`）；`targets` JSON 解析失败返回 null；`rolledBack` 读取为 `(rollbackStatus == success) || (r['rolledBack'] as int? == 1)`。
   - 无需新索引：筛选/搜索在内存缓存上做（见 WP5）。

---

## 4. 服务层与链路变更

### 4.1 `ChangeRecordService.record()` 扩展

文件：[change_record_service.dart:174-213](../ai_terminal/lib/services/change_record_service.dart#L174-L213)

新增**全部可选**参数，旧调用点不传也能编译、行为不变：

```dart
static Future<ChangeRecord> record({
  required String hostId,
  required String command,
  required bool success,
  String? username,
  String? conversationId,
  ChangeType? forceType,
  String? localRestoreFrom,
  String? localRestoreTo,
  String? taskId,
  String? checkpointId,
  String? planId,
  // 新增（WP2/WP3/WP4）
  String? source,            // 'shell' / 'runbook' / 'batch' / 工具名
  List<String>? targets,
  int? exitCode,
  int? durationMs,
  String? stdout,            // 原始输出；record() 内部统一脱敏截断
  String? stderr,
  int? diffAdditions,
  int? diffDeletions,
})
```

内部统一收口（与 `AuditLogger.log` 同思路，防止调用点漏脱敏）：

- `buildOutputExcerpt(String command, String? stdout, String? stderr)`（公开静态，便于单测）：
  1. 取失败时优先 `stderr`，否则 `stdout`，都空返回 null；
  2. 先截尾部 2048 字符（避免对超大输出跑正则）；
  3. `SecretRedactor.redactOutput(command, text)`；
  4. 再截尾部 400 字符；发生截断时前置 `…`。
- `sanitizeTargets(List<String>? raw)`：去空、去重、最多 10 项、每项截断 200 字符；空列表存 null。
- 落库时 `rollbackStatus` 默认为 `null`（等价 `none`），`rolledBack = false`。

### 4.2 回滚结果写账（WP2）

新增 API：

```dart
/// 记录一条变更的回滚结果（单条回滚与任务回滚共用）
static Future<void> applyRollbackOutcome(
  String recordId,
  ChangeRollbackStatus status, {
  String? error,
}) async
```

行为：

- 从 `ChangeRecordsDao.getCachedById` 取记录；不存在时返回（并 `agentLogger.warn`）。
- 设置 `rollbackStatus = status`、`rollbackAt = DateTime.now()`、`rollbackError = error`（脱敏 + 截 300 字符，仅 `failed` 写入，其余置 null）、`rolledBack = (status == success)`。
- `ChangeRecordsDao.upsert(record)`；写库异常向上抛，由调用方决定 warn 后继续。

`markRolledBack(id)` 保留为 `applyRollbackOutcome(id, ChangeRollbackStatus.success)` 的薄包装。

`executeRollback()`（[:258-304](../ai_terminal/lib/services/change_record_service.dart#L258-L304)）在各结果分支落账：

| 分支 | 状态 | error |
|---|---|---|
| 本机文件还原成功 / 远端回滚 `result.success` | `success` | — |
| 本机文件还原失败（副本缺失 / IO 异常） | `failed` | 现有 message |
| 回滚命令被安全系统拦截（blocked） | `failed` | "回滚命令被安全系统拦截: …" |
| 远端回滚 `result.success == false` | `failed` | `stderr` 非空取 `stderr`，否则 "退出码 N" |
| `rollbackCommand == null` / executor 未连接（返回 null） | 不改状态（未真正尝试；UI 层在调用前已拦截并提示） | — |

> 写账失败不能把已经成功的回滚报成失败：`applyRollbackOutcome` 在 `executeRollback` 内用 `try/catch` 包住，失败只 `agentLogger.warn`（带 recordId、status、err）。与现有 `_auditRestore` 降级策略一致。

### 4.3 `TaskRollback` 报告结构化（WP2）

文件：[task_rollback.dart](../ai_terminal/lib/services/task_rollback.dart)

新增记录级结果：

```dart
class RollbackOutcome {
  final String recordId;
  final ChangeRollbackStatus status;
  final String? error;
  const RollbackOutcome({required this.recordId, required this.status, this.error});
}
```

`TaskRollbackReport` 增加 `final List<RollbackOutcome> outcomes;`（保留现有计数与 `failures` 文案列表，测试与 snackbar 不破坏）。

`TaskRollback.execute()` 语义映射：

| 情形 | 计数 | outcome（写回记录） |
|---|---|---|
| `!record.isRollbackable` | `skippedIrreversible++` | `skippedIrreversible`，error = null |
| `record.rolledBack`（此前已成功） | `skippedAlreadyRolledBack++` | **不产生 outcome**（记录已是 success，不重复写） |
| `state == modified` | `skippedUserModified++` | `skippedUserModified` |
| 回滚成功 | `reverted++` | `success`（`executeRollback` 内部已写成功；重复写幂等，可跳过或合并） |
| `result == null` / `result.success == false` | `failures.add(...)`，`stopped = true` | `failed`，error = 现有失败描述 |
| 因前序失败未再处理 | `remaining` 计数 | 对每个未处理记录产生 `notProcessed` |
| `state == unknown` 但回滚成功 | `unverified++` | `success`（`unknown` 只进报告，不改变记录状态） |

健壮性：循环内对 `stateProbe` / `rollback` / `executorResolver` 抛出的异常兜底为 `failed` outcome + `stopped = true`（R1：每个异步步骤都要有失败落点），而不是让 `execute()` 整体抛出、丢失已完成步骤的结果。

写回：页面 `_executeTaskRollback` 在拿到 report 后调用

```dart
await ChangeRecordService.applyOutcomes(report.outcomes);
```

`applyOutcomes` 逐条 `try/catch` + `agentLogger.warn`，单条写失败不影响其他记录；随后 `_loadRecords()` + `setState`（注意 `mounted` 检查）。

单条回滚路径 `_executeRollback`（页面）不需要改：`executeRollback` 已落账，成功后 `_loadRecords()` 即可看到新状态。

### 4.4 解释层：`RiskExplainer.explainRecord`

文件：[risk_explainer.dart](../ai_terminal/lib/utils/risk_explainer.dart)

```dart
/// 台账记录的影响说明。与 explain / explainTool 共用文案与判定表。
static RiskExplanation explainRecord(
  ChangeRecord record, {
  ToolCapabilities? caps,
})
```

分支规则：

1. `record.source` 是文件工具名（非 `'shell'` / `'runbook'` / `'batch'`）→ 走 `explainTool(record.source!, caps: caps, command: null)`；`caps` 由页面从 `AgentToolRegistry.get(source)?.capabilities` 取（注册表无此工具 / 旧记录 `source == null` 时传 null，verdict 为 null，不显示可逆性等级）。
2. 其余（`'shell'` / `'runbook'` / `'batch'` / `source == null`）→ 走 `explain(record.command)`；`source == null` 且 `record.type == fileOperation` 的旧记录可能其实是工具描述串，页面按"旧记录"降级：只显示影响说明与已落库的回滚命令/还原对，不显示"按命令推断"的增强解释。
3. 返回的 `RiskExplanation` 字段继续沿用：`impact`、`reason`、`rollbackCommand`、`canRollback`、`restoreHint`、`reversibility`。

**渲染时的合并口径**（页面只做拼装，不做判定）：

- 影响范围 = `hostName` + `targets`（若有）+ `explanation.impact`；`reason` 非空时作为次级说明。
- 回滚方式优先级：
  1. 记录已落回滚事实：`isLocalFileRestore` → "还原本机文件：<localRestoreFrom> → <localRestoreTo>"；`rollbackCommand != null` → "可直接撤销：`<rollbackCommand>`"；
  2. 否则 `reversibility != null && applicable` → 按 level 渲染（full / partial / none / unknown）+ `note` + `manualHint`（如有，"建议先手工快照：…"）；
  3. 否则回落到 `explanation.restoreHint`（工具还原提示）或"无自动回滚方式"；
  4. 只读（`!applicable` 且无回滚手段）→ 不显示回滚方式栏。
- 可逆性徽标配色：`full` → `tc.ok`；`partial` → `tc.warn`；`none` → `tc.error`；`unknown` → `tc.textSub`。

---

## 5. 写入链路透传清单（WP3 / WP4）

四个写入点都需要补新参数，逐一核对（R9：契约变更枚举全部调用方）：

| 调用点 | source | targets | 证据 | 备注 |
|---|---|---|---|---|
| [agent_engine.dart:4193](../ai_terminal/lib/services/agent_engine.dart#L4193) shell 命令 | `'shell'` | `CommandAnalyzer.analyze(command).targetPaths` | `exitCode: result.exitCode`、`durationMs: result.duration?.inMilliseconds`、`stdout: result.stdout`、`stderr: result.stderr` | 不传 `result.output`（可能是已截断展示串）；代际守卫保持原样 |
| [agent_engine.dart:4797](../ai_terminal/lib/services/agent_engine.dart#L4797) 文件工具 | `toolName` | 见下 `targetsForFileTool` | `diffAdditions: result.diffAdditions`、`diffDeletions: result.diffDeletions`（仅 patch 类有值） | `username` 可顺带从主机配置补（可选，P1） |
| [multi_host_executor.dart:408](../ai_terminal/lib/services/multi_host_executor.dart#L408) 批量 | `'batch'` | 同 shell | 每台 `exitCode: r.exitCode`、`durationMs: r.duration.inMilliseconds`、`stdout: r.stdout`、`stderr: r.stderr` | 每台记录各自结果；不重复记同一 hostId 的既有逻辑不变 |
| [workflow_tools.dart:689](../ai_terminal/lib/services/workflow_tools.dart#L689) 工作流 | `'runbook'` | 同 shell | `exitCode: result.exitCode`、`durationMs: result.duration.inMilliseconds`、`stdout: result.stdout`、`stderr: result.stderr` | 保持只对 `level != safe` 记台账 |

文件工具目标提取：在 `ChangeRecordService` 增加

```dart
/// 文件类工具的作用对象（展示用）：path / dst / remote / remoteDir
static List<String> targetsForFileTool(String toolName, ToolArgs args)
```

- `file_write` / `file_patch` / `local_file_write` / `local_file_patch` / `local_file_delete`：`path`
- `local_file_move`：`path`、`dst`
- `sftp_upload` / `sftp_download` / `upload_to` / `file_sync`：remote 侧（`remote` / `remoteDir`）与本机侧路径
- 空值不加入，去重后最多 10 项

---

## 6. UI 设计（WP1 / WP2 / WP5）

文件：[change_records_page.dart](../ai_terminal/lib/pages/change_records_page.dart)

### 6.1 卡片头部：状态徽标扩展

现有头部（类型 + 已撤销 + 时间 + 成功/失败）在 `已撤销` 位置扩展为按 `effectiveRollbackStatus` 渲染：

| 状态 | 徽标文案 | 颜色 | 说明 |
|---|---|---|---|
| `none` | 不显示（保持现状：有"撤销"按钮即意味着未撤销） | — | 现有行为 |
| `success` | 已撤销 | `tc.textSub` | 沿用现有 `changeRecordRolledBack` |
| `failed` | 回滚失败 | `tc.error` | 详情/提示里显示 `rollbackError`；仍允许重试撤销按钮 |
| `skippedUserModified` | 已跳过·被手工修改 | `tc.warn` | 任务回滚结果 |
| `skippedIrreversible` | 已跳过·不可逆 | `tc.warn` | 任务回滚结果 |
| `notProcessed` | 未处理 | `tc.textSub` | 任务回滚因前序失败终止 |

"撤销"按钮显示条件：`record.isRollbackable && status != success && status != ...`？——**保持现有语义**：可回滚且未成功撤销且执行成功即显示（`failed` 允许重试）；`skippedUserModified` 可手动点撤销（用户明确选择覆盖）；`skippedIrreversible` / `notProcessed` 原本就无回滚手段或可重试，按 `isRollbackable` 规则自然处理。

`failed` 的记录在卡片底部补一行：`上次回滚失败：<rollbackError>`（`fMicro`，`tc.error`，2 行截断）。

### 6.2 卡片详情（默认折叠）

在命令框与底栏之间加一行可点击的"展开详情"（`Icons.expand_more` / `expand_less`，`fMicro`, `tc.textSub`）；展开状态保存在页面 `Set<String> _expandedIds`（不持久化）。展开面板三段：

```
┌─ 这条命令做什么 ──────────────────────────────┐
│ 安装或升级软件包，可能改变系统依赖，影响已有服务      │
│ 按命令推断 · 原因：…（reason，若有）               │
├─ 影响范围 ────────────────────────────────────┤
│ 主机：web1（hostName）                          │
│ 对象：/etc/nginx/nginx.conf、nginx（targets）   │
│ 可逆性：可完整还原（绿）/ 部分还原（黄）/ 不可还原（红）/ 无法判定（灰）│
│ note 文案；manualHint 若有则"建议先手工快照：…"      │
├─ 回滚方式 ────────────────────────────────────┤
│ 可直接撤销：sudo systemctl stop nginx           │
│   或：还原本机文件：<from> → <to>                │
│   或：不可自动撤销 — <verdict note>               │
│   或：无法确认是否能还原 — <verdict note>          │
│ 回滚记录：已于 12/19 10:03 撤销成功 / 失败：…      │
├─ 执行证据（有则显示）────────────────────────────┤
│ 退出码 1 · 耗时 1.2s                             │
│ 输出摘要（等宽、可选中的 SelectableText，最多 6 行）  │
│ +12 -3（文件补丁行级统计，有则显示）                │
└──────────────────────────────────────────────┘
```

规则：

- 旧记录（`source == null`、无 evidence、无 targets）：只显示"这条命令做什么"与已落库的回滚方式，证据段整段隐藏；不显示"旧记录无来源信息"之类的噪音。
- `other` / `unknown` 类型：解释文案后追加"（按命令推断，请以实际结果为准）"。
- 只读不适用只读记录不在台账中出现（台账只记修改性操作与文件写入），不额外处理。
- 输出摘要默认折叠在详情内，且已脱敏，无需二次脱敏。

### 6.3 回滚确认框增强

`_confirmRollback`（[:129-204](../ai_terminal/lib/pages/change_records_page.dart#L129-L204)）在现有内容下追加两行（`fSmall`，`tc.textSub`）：

- 影响说明：`explanation.impact`（复用 `explainRecord`）
- 若 `rollbackStatus == failed && rollbackError != null`：显示 `上次失败原因：<rollbackError>`（提示重试前先确认环境）

### 6.4 筛选 / 搜索 / 分页（WP5）

- AppBar 增加搜索按钮，展开 `TextField`（匹配 `command`、`targets`、`hostName`、`type` 文案，大小写不敏感）；清空即退出。
- 筛选菜单从 3 项扩展为：全部记录 / 仅可撤销 / 仅当前主机（保持）/ **仅回滚失败** / **按类型**（子菜单或二级选择，至少覆盖 安装 / 服务 / 文件 / 权限 / 其他）。所有筛选维护在 `_RecordFilter` 值对象里，`_loadRecords()` 统一应用。
- 分页：`_pageSize = 100`，页面维护 `_visibleCount`；列表底部在 `records.length > visible` 时显示"加载更多"按钮与"已显示 X / 共 Y"（`fMicro`, `tc.textMuted`）；搜索/筛选变化时重置 `_visibleCount = _pageSize`。
- 数据来源：`ChangeRecordsDao.cachedAll`（启动时全量加载，`loadCache`），在内存过滤排序；`ChangeRecordService.getAllHistory(limit:)` 的硬上限取消（或保留 API 默认值，页面改调新方法）：

```dart
static List<ChangeRecord> search({
  String? hostId,
  ChangeType? type,
  bool onlyRollbackable = false,
  bool onlyRollbackFailed = false,
  String keyword = '',
})
```

- 任务级入口逻辑（`_taskGroupOf`）保持现有原则：步数来自未筛选的 `getTaskSteps`，按钮只在筛选后可见的最新一条上出现；**不要**让新筛选条件破坏这两点。

### 6.5 i18n 与主题

- 新增文案统一 `UiText.t(zh, en)`，放入现有 `kUiTextPairToKey` / `kUiTextIndex` 机制（如已收录短语自动获 14 语，未收录回落 zh/en，不阻塞）。不新增 ARB key。
- 颜色全部走 `ThemeColors.of(context)` 的设计 token（`ok / warn / error / brand / gold / textSub / textMuted / bg / card`）+ 现有字号常量（`fMicro / fSmall / fBody / fMono`），不引入新色值。

---

## 7. 工作包拆分与验收

### WP1（P0）台账卡片：命令解释 / 影响范围 / 回滚方式

**改动文件**

- [risk_explainer.dart](../ai_terminal/lib/utils/risk_explainer.dart)：新增 `explainRecord`（4.4），不改 `explain` / `explainTool` 语义。
- [change_records_page.dart](../ai_terminal/lib/pages/change_records_page.dart)：卡片详情折叠区（6.2）、确认框增强（6.3）。

**验收**

1. `sudo systemctl restart nginx` 记录展开后：影响说明为"重启服务，网站/接口可能短暂中断"；可逆性显示"部分还原"（黄）+ note；回滚方式显示"不可自动撤销"并说明原因 —— 与确认卡/命令块口径一致（同一 `RiskExplainer` 来源）。
2. `file_patch` 记录（`source='file_patch'`）展开后：影响说明来自 `_toolImpacts`，回滚方式为"生成的备份可在改动记录放回原路径"；本机 `local_file_delete` 显示回收区还原提示。
3. 旧记录（`source=null`）不崩溃、不显示证据段、仍显示命令解释与已落库的回滚命令。
4. 只读操作不会出现在台账（写入门槛未改），所以不会出现"只读却挂回滚徽标"。
5. 列表默认折叠，展开/收起状态在滚动重建后不串记录（`_expandedIds` 按 `record.id`）。

### WP2（P0）回滚状态落账

**改动文件**

- [change_record.dart](../ai_terminal/lib/models/change_record.dart)：`ChangeRollbackStatus`、新字段、getter。
- [db_init.dart](../ai_terminal/lib/core/db_init.dart)：v18 迁移（3.3）。
- [daos.dart](../ai_terminal/lib/services/daos.dart)：`_toRow` / `_fromRow`。
- [change_record_service.dart](../ai_terminal/lib/services/change_record_service.dart)：`record()` 新参数、`applyRollbackOutcome`、`applyOutcomes`、`executeRollback` 分支落账（4.1 / 4.2）。
- [task_rollback.dart](../ai_terminal/lib/services/task_rollback.dart)：`RollbackOutcome`、`TaskRollbackReport.outcomes`、异常兜底（4.3）。
- [change_records_page.dart](../ai_terminal/lib/pages/change_records_page.dart)：状态徽标、失败原因行、任务回滚写回（6.1）。

**验收**

1. 断开主机后点单条"撤销"：失败提示出现；重新进入台账页，该记录徽标为"回滚失败"，详情可看到 `rollbackError`；"撤销"按钮仍在可重试。
2. 一次任务含 3 步（1 可撤销 + 1 不可逆 + 1 手工改过的文件），执行"回滚本任务"后：可撤销步骤显示"已撤销"；不可逆步骤显示"已跳过·不可逆"；手工改过步骤显示"已跳过·被手工修改"；snackbar 分账文案不变（与记录状态一致）。
3. 任务回滚第 2 步失败即停：第 2 步 `failed` + error，第 3 步 `notProcessed`，重启 App 后状态仍在。
4. 旧库（v17，含 `rolledBack=1` 的行）升级后：旧记录读为 `success`，`rolledBack` 仍为 true，迁移重复执行不报错。
5. `applyRollbackOutcome` 写库抛异常时：已成功的回滚仍向用户报成功，日志里有 warn 上下文（不静默丢）。

### WP3（P1）执行证据

**改动文件**

- [change_record.dart](../ai_terminal/lib/models/change_record.dart)、[db_init.dart](../ai_terminal/lib/core/db_init.dart)、[daos.dart](../ai_terminal/lib/services/daos.dart)：新字段与 v18（与 WP2 共用迁移）。
- [change_record_service.dart](../ai_terminal/lib/services/change_record_service.dart)：`buildOutputExcerpt` 与 `record()` 落库（4.1）。
- 四个写入点透传 `exitCode / durationMs / stdout / stderr`（第 5 节）。
- [change_records_page.dart](../ai_terminal/lib/pages/change_records_page.dart)：详情"执行证据"段。

**验收**

1. shell 失败命令的记录带 `exitCode != 0` 与耗时；详情里能看到脱敏后的输出摘要尾部（含 `…` 表示截断）。
2. 输出中含 `password=xxx` / PEM 块时，落库的 `outputExcerpt` 已被 `SecretRedactor` 替换（写一条单测断言 + 查库验证）。
3. 超大输出（如 MB 级）不导致卡顿：摘要长度 ≤ 400 字符。
4. `exec_batch` 每台主机各自记录对应自己的 exitCode / 输出，不串台。

### WP4（P1）结构化目标 / 来源 / diff

**改动文件**

- [change_record_service.dart](../ai_terminal/lib/services/change_record_service.dart)：`targetsForFileTool`、`sanitizeTargets`。
- 四个写入点透传 `source` / `targets` / `diffAdditions` / `diffDeletions`（第 5 节）。
- [change_records_page.dart](../ai_terminal/lib/pages/change_records_page.dart)：影响范围"对象"行、文件补丁 `+N -M`、还原来源路径。

**验收**

1. `file_patch` 台账记录：`source='file_patch'`、`targets=[path]`、`diffAdditions/diffDeletions` 有值；卡片详情显示 `+N -M`。
2. shell `chmod 600 /etc/foo.conf`：`targets` 含 `/etc/foo.conf`，详情"影响范围"显示该路径。
3. `local_file_delete`：详情回滚方式显示还原来源（回收区路径）与目标路径；`isLocalFileRestore` 行为不变（执行仍走 Dart I/O，不走 executor）。
4. 旧记录（这些列全 null）详情正常降级，不显示空行。

### WP5（P2）筛选 / 搜索 / 分页

**改动文件**

- [change_record_service.dart](../ai_terminal/lib/services/change_record_service.dart)：`search(...)`（6.4）。
- [change_records_page.dart](../ai_terminal/lib/pages/change_records_page.dart)：搜索框、筛选菜单扩展、加载更多、计数提示。

**验收**

1. 超过 200 条记录时：列表不再静默截断，底部显示"已显示 100 / 共 N"+"加载更多"，翻页后无重复/遗漏。
2. 关键字搜 `nginx` 命中 command 与 targets 里的 nginx；筛选"仅回滚失败"只显示 `failed` 状态记录。
3. 筛选生效时，任务级"回滚本任务 N 步"的步数仍按全量步骤显示（不因筛选变小），按钮仍只出现一次。

---

## 8. 测试计划

| 测试文件 | 新增 / 修改内容 |
|---|---|
| `test/change_record_service_test.dart` | `record()` 新字段落库（配合内存库 `ChangeRecordsDao.databaseOverride`）；`buildOutputExcerpt` 截断 + 脱敏；`applyRollbackOutcome` 对 `rolledBack` 镜像与 error 截断；`executeRollback` 失败分支写 `failed`；`targetsForFileTool` / `sanitizeTargets` |
| `test/task_rollback_test.dart` | 每种跳过/失败/未处理对应 outcome 的 `recordId` 与状态；异常兜底为 `failed`；`already rolledBack` 不产生 outcome |
| `test/risk_explainer_test.dart` | `explainRecord`：shell / 文件工具（有 caps / 无 caps）/ 旧记录三分支；不改变 `explain` / `explainTool` 既有断言 |
| `test/database_migration_test.dart` | v17→v18：新列存在、旧 `rolledBack=1` 行回填 `success`、重复执行幂等 |
| `test/daos_roundtrip_test.dart`（新建或在既有 DAO 测试中加） | `targets` JSON / `rollbackStatus` 枚举 / `rollbackAt` 往返；未知枚举值容错为 null |
| `test/change_records_page_test.dart`（新建 widget 测试，若现有 widget 测试栈已就绪） | 折叠/展开不串行；状态徽标 6 种渲染；搜索与"加载更多"计数 |

端到端手工检查（真机/桌面）：

1. 跑一个包含 shell 命令 + 文件写入的 Agent 任务 → 台账出现两条记录，来源、目标、证据、解释、回滚方式均正确。
2. 断网/断连点撤销 → 失败落账；重连后重试撤销 → 状态变 success。
3. 任务级回滚含不可逆步骤 → 步骤状态分账与 snackbar 一致；重启 App 状态保留。
4. 旧数据库启动升级 → 历史台账可读、无崩溃、`rolledBack` 行显示"已撤销"。

---

## 9. 风险与开放问题

1. **输出摘要的敏感信息。** 脱敏依赖 `SecretRedactor.redactOutput` 的规则覆盖；无法识别的业务敏感值仍可能落库。建议摘要上限保守（400 字符、仅尾部、仅失败时优先 stderr），并在安全审查时复核 redactor 规则；如要求更强，可只对失败命令保留摘要。
2. **`source` 缺失的旧记录。** 旧文件类记录 `command` 是展示串，`explain(record.command)` 会把"file_write /path"分析成未知程序 → "不确定"，显示上会退化为"旧记录不显示增强解释"。设计已按降级处理，不猜来源。
3. **缓存与数据量。** `ChangeRecordsDao.loadCache()` 启动全量加载、内存排序；搜索/分页都在内存做。台账保留期/清理策略为存量问题；**已在第二轮解决**：删除全量内存缓存，改为 SQL 分页 + 主机聚合 + 90 天保留期裁剪（先导出后删除），详见 §11。
4. **`AgentToolRegistry` 的 caps 获取。** 页面若每次构造完整注册表会带入 `FileSyncService` 等实例；实现时优先考虑一个懒加载单例或静态 `capabilitiesFor(toolName)` 查询口（需保证与注册表同源，不可手抄第二份能力矩阵）。拿不到时 `caps=null`，只隐藏可逆性等级，不影响其他内容。
5. **操作单（OperationSheet）与台账的状态一致性。** `OperationSheet` 的 `rolledBackChangeIds` 是内存态；本设计落账后，操作单是否复用 `rollbackStatus` 刷新属后续一致性工作，不在本次范围。
6. **批量/工作流记录的 `taskId`。** 批量只传 `conversationId`、工作流只传 `taskId`，任务分组口径仍以 `conversationId` 为准（现状）；本次不一致动。
7. **分组依据。** 页面任务头用 `record.taskId`，任务级回滚入口按 `conversationId` 聚合（现状）；WP5 不要改动这两处逻辑，只在外层加过滤。

---

## 10. 实施顺序建议

1. **WP2 数据底座先行**（v18 迁移 + 模型 + DAO + `record()` 参数 + `applyRollbackOutcome` + `TaskRollback.outcomes` + 页面状态徽标）——先把"退没退成"说清楚，并为 WP3/WP4 的列一次迁完。
2. **WP1 展示层**（`explainRecord` + 折叠详情 + 确认框）——纯读取，风险最低，用户感知最强。
3. **WP3 + WP4 写入链路透传**（四个调用点 + 证据/目标/diff 展示）。
4. **WP5 筛选搜索分页**。
5. 全量 `flutter analyze` + 相关 `flutter test` + 真机手工检查清单。

---

## 11. 第二轮落地（实现现状，覆盖前文相应条目）

第一轮落地后，针对「区分服务器 / 10 万条数据怎么展示」与代码评审意见补齐；前文 §1 / §5 / §6.4 / §9 中「全量内存缓存、内存过滤、无保留期、分页只是加可见条数」的描述以本节为准。

1. **SQL 分页与主机聚合（取代内存过滤）**
   - `ChangeRecordsDao` 不再有内存缓存：`queryPage` 在 SQL 层过滤/排序/`LIMIT OFFSET` 并返回 `{records, total}`；`hostSummaries` 用 `GROUP BY hostId` 聚合每台主机的总数、最近变更、回滚失败数、可撤销数。
   - 默认进入**全主机总览**（每台主机一张聚合卡片：名称/地址/最近变更/失败与可撤销徽标/条数），点卡片进入单主机明细；明细头部「全部主机」返回总览。`hostId` 路由参数变化时 `didUpdateWidget` 重置为该主机默认筛选、**作废在飞查询（`_loadSeq++`）并立即清空 `_records`/`_hostSummaries`/`_total` 等旧视图数据**后重查，切换首帧不闪显上一台主机的记录。
   - 单主机明细按 `_pageSize = 100` 逐页取，页脚「加载更多」每次 +100 重新查询；列表用 `ListView.builder` 懒构建；任务入口判定预计算 `_taskHeadsByConv`（替代每卡片 `_records.where` 的 O(n²)）。
   - 搜索 250ms 防抖；`keywordHostIds`、`getByConversationIds` 与批量删除的 `IN (...)` 全部按 500 分块，避开 SQLite 旧版 999 绑定参数上限。

2. **保留期裁剪（`ChangeRecordsDao.pruneExpired`）**
   - 保留期 90 天（与 `AuditLogsDao` 一致），从旧到新；`maxTrimPerRun = 2000` 自 WP2 起是**批大小**：`while` 循环逐批「先导出再删」直到没有超期行（旧实现「一轮最多 2000、累计追不上」已修）。`localRestoreFrom` 非空的本机还原记录**同样参与裁剪**（旧实现永久排除，超期后仍显示可还原入口）。
   - **先导出再删**：按月写 `change-export/change-YYYY-MM.ndjson`；导出失败本轮不删；删除按 ≤500 id 分块。
   - **导出幂等**：追加前读取目标文件已有 id 并跳过 —— 写盘成功但删除失败后重跑不重复追加同一行。旧文件末尾缺换行时先补 `\n` 再追加（避免两条 JSON 粘成坏行）；损坏/粘连行里的 `"id"` 也会尽力提取用于去重。
   - **导出脱敏**：导出目录是明文文件，`command` / `rollbackCommand` / `rollbackDescription` 过 `SecretRedactor.redact`，`outputExcerpt` 过 `SecretRedactor.redactOutput`（敏感命令整段省略，只留长度+指纹），`targets` JSON 数组逐项过 `SecretRedactor.redact`。
   - 启动裁剪每进程只执行一次（`DbInit.reloadCaches` 重入守卫）；`lastExportPath` / `exportNoticePending` 只在**本轮实际写入了新行**时置位（全部已在旧文件里时跳过且不提示）。
   - 导出目录没有自动清理：归档用途，由用户自行归档/删除（提示条给出目录路径）；如要求自动清理另立条目。

3. **i18n**
   - 新增文案统一 `UiText.t(zh, en)`；缺失的对经 `tools/i18n_arb_extract.py → i18n_mt.py → i18n_arb_merge.py → flutter gen-l10n` 补齐。三个管线脚本已从 `.gitignore` 豁免纳入版本管理（`i18n_arb_worklist.json` / `i18n_translations.json` 等生成数据仍本地忽略）。
   - `i18n_mt.py`：
     - MT 源默认改用权威英文（`--source en`，可切 `zh`）：短 UI 词按中文单词直译会严重跑偏（确定→Sicher/주문하다），按英文源与既有译文口径一致；键仍为 `zh|en`。
     - 批次改为 clients5 多 `q=` 参数直连（每个输入独立参数、返回等长 JSON 数组，不再依赖分隔符，避免 SEP 丢失导致整批串位）；逐条校验分段/占位符（`PHX{i}X`）、符号（`normalize_symbols` 补回/删除 emoji）与 `plausible`（非纯标点、长度不异常暴涨），异常对半拆到单条请求；单条失败保留源文/旧值不写坏模板。
     - `--probe <langs|all> [--repair] [--report path] [--threshold] [--workers] [--source en|zh]` 逐语言全量审计：每个 `(zh|en, lang)` 单元格与新译文比对，标记 empty / placeholder / symbol / drift，可 `--repair` 直接回写并输出 JSON 报告；`--repair-report` 按报告只重译被标记单元格；`--threshold`/`--workers` 可调。placeholder 按 `interp_names()`（`$name` / `${expr}` 末标识符）比对，且接受 zh 或 en 任一侧模板形状（同一模板两侧三元字面量/`${}` 写法可不同，如 `$prefix` vs `${prefix}`）；drift 只是与一次新鲜 MT 的相似度启发式，短 UI 词的同义/歧义词（Port→Häfen、合义译法差异）会大量报候选，**报告是人工复核候选清单而不是准确率真值**。
     - `--force-keys` 按精确键重译（逗号列表或 `@file`），`--force-ranges` 对**排序后的键**取半开区间（不依赖 JSON 插入顺序）；失败不预先 `pop` 旧译文、保留原值并以非 0 退出码返回。
   - `i18n_arb_merge.py`：写盘统一 `newline="\n"`（LF）；键序以 `git show HEAD:` 的已提交 ARB 为基线，既有键原位保留、新键排序追加，提交 diff 只含新增键/改值而非整文件重排；写盘前校验：占位符不一致回落英文、打印 ERROR 并以非 0 退出码提示修复，emoji 符号不一致回落英文并告警。
   - **验收口径**：硬门槛是结构完整性——所有单元格非空、占位符按 `interp_names()` 与 zh/en 模板形状一致、emoji/符号集合与模板一致；merge 写盘前强制校验（占位符不一致回落英文并打印 ERROR + 非 0 退出，符号不一致回落英文并 WARN）。语义对齐以 `--probe all` 报告复核：最终中文源复跑 0 empty / 0 placeholder / 0 symbol，剩余 drift 候选每语种 94–162 条（多为短词同义/歧义译法，fresh MT 自身也会给出别扭译法）；英文源复跑同样 0 empty / 0 placeholder / 0 symbol。未翻译残留（如 `Reading $path ...`）已单独修掉。
   - 带 Dart `$` 插值的文案：不把 `$` 原样写入 ARB（会让 `gen_l10n` 失败）。已重写的插值调用点由重写计划转为 `{name}` ICU 占位符并写入 ARB（`L10n.str.ut_xxx(...)`，占位符类型 `Object`）；未重写的仍走 `UiText.t` 运行时按 zh/en 字面量回退，属预期。

4. **真机集成测试**
   - `integration_test/change_records_real_test.dart`：真实 Windows 引擎窗口（1267×684）验证「展开详情」命中区（71×32）/展开收起不跳位、筛选菜单 5 项齐全。
   - 命令：`flutter test integration_test/change_records_real_test.dart -d windows`（不进 `flutter test` 默认集）。
