# 生产级质量整改开发计划（v1.5.11）

- 日期：2026-12-26
- 基线：`main` @ `7a8b9e7`（v1.5.10）。本计划中的行号均指该基线。
- 状态：**已完成**（2026-12-26 收尾：WP1–WP7 全部落盘，全量验证通过，未做 git commit）。
- 范围：`ai_terminal/lib`、Windows/macOS/Linux runner、`docs/`、CI 配置；不改功能需求，只修复已核验的质量缺陷。
- 设计输入：旧树 `tree-4b98decbd893b6c8`「软件设计与使用全面审查」6 条报告；`docs/security-hardening-design.md` §7.3/7.4 为本计划密钥与迁移策略的权威来源。
- 实施纪律：先写本计划 → 建 Timeline 任务 → 多个子任务 agent 并行 → 每任务只做 code review + 界面查看（可写/跑本任务单测）→ **全部任务完成后**由主代理做一次全量验证 → 收尾。**本轮不做 git commit。**

---

## 0. 现状架构速览（作为所有设计的共同前提）

| 领域 | 事实 | 对整改的约束 |
|---|---|---|
| 状态作用域 | `AgentHostRegistry` 以 `scopeId`（终端标签 id）为键；同一主机可在多个标签打开 | 所有跨 `await` 的状态修改必须核对 owning scope（R3），不得用 `activeScopeId` 代偿 |
| Agent 终态 | 终态 `completed/failed/cancelled` 只能经 `services/termination_guard.dart` 写入；`tools/check_terminal_writes.py` 基线 0 作 CI 拦门 | 不得新开终态写入口；改 `_finishTask` 时要遵守 guard 内部顺序 |
| 本地存储 | SQLite3MultipleCiphers 全库加密（sqflite_sqlcipher）；`core/db_init.dart` 管 schema/迁移；`services/daos.dart` 每个 DAO 带进程内缓存供同步读 | 迁移/清除/裁剪都必须让缓存与库一致；持久化失败必须可见（R8） |
| 启动顺序 | `main.dart:78-97`：`CredentialsStore.loadMasterKey` → `DbInit.init` → `reloadCaches` → 七个服务初始化；`:108` MCP 后台 `unawaited(init())`；`:110 runApp`；`:111` 才注册 SSH 主机密钥确认 handler | 主密钥/库失败必须 fail-closed 到 `DatabaseStartupFailureApp`；非关键初始化失败不得白屏；handler 必须先于任何引擎/连接 |
| 加密库首次启动 | 桌面端：中文注释仍称「自动尝试旧密钥 → 归档 → 新空库」；移动端 `_initMobile`（`:112`）已有影子库/幂等状态机（`core/security/database_migration.dart`、`database_key_manager.dart`、`database_key_rotation.dart`） | 桌面端向后对齐移动端的 fail-closed + 影子库原子替换，不再自动毁库 |
| 主密钥 | Windows DPAPI 文件 `%APPDATA%/ai_terminal/masterkey.bin`；macOS 现由 IOPlatformUUID 派生（与 Keychain 目标冲突）；Linux machine-id+固定盐；Dart `credentials_store.dart` 还有公开硬编码兜底 key | 按 `security-hardening-design.md` §7.3：不得把公开常量/机器指纹单独当秘密；只有显式一次性迁移可用旧密钥，成功后立刻 rekey |
| 数据表（24 张 + sqlite 内部） | hosts, ai_models, ai_endpoints, chat_sessions, snippets, conversations, change_records, runbooks, settings, audit_logs, command_history, credentials_fallback, migration_meta, host_memories, host_drafts, runbook_drafts, change_plans, task_checkpoints, checkpoint_entries, host_profiles, managed_jobs, runbook_schedules, runbook_runs, knowledge_rules（建表位置 `daos.dart:737-1250`） | 「清除本机数据」必须覆盖全部表；新增表必须被自动发现，不再靠手写第二份清单 |
| 凭据命名空间 | `CredentialsStore` key=`cred:$hostId:$type`。类型：host 的 password/privateKey/sudoPassword；jump（`host_edit_page.dart:160-163`）；`apiKey`（hostId=endpoint id）；MCP 由 `mcp_store.dart` 动态 type；web_search（`web_search_config.dart:446,474,483`） | 删主机/清数据必须按命名空间前缀清理，不能只删 3 个类型 |
| i18n 三层 | ① 14 个 ARB（模板 `app_zh.arb`）→ `AppLocalizations`；② `core/l10n_holder.dart`→`L10n.str`；③ `core/ui_text.dart`→`UiText.t(zh,en)` 用 sha1(pair)[:10] 查 `ui_text_index.dart`（1165 条） | 不得运行 `tools/i18n_arb_merge.py`（会删 200+ key，已知事故）；新增字符串增量写 14 个 ARB + index，然后 `flutter gen-l10n` |
| 生成物 | `lib/l10n/app_localizations*.dart` 被 gitignore；`flutter test --no-pub` 在干净 checkout 因未生成而红；CI 跑无效的 build_runner | WP7 修 CI/文档；本地验证前先 `flutter gen-l10n` |
| 巨型文件 | terminal_page 9303 行、agent_engine 7058、agent_tool 5152、agent_provider 3200、daos 4009、db_init 1520、settings_inline_panel 2501 | 本计划**不做拆分重构**；只做最小、可回滚的定点修改 |

### 0.1 数据表与 DAO 对照（清除/级联/裁剪的依据）

| 表 | 建表行 | DAO / 现有 clearAll |
|---|---|---|
| hosts | 737 | HostsDao:39（clearAll:91） |
| ai_models | 760 | AIModelsDao:144（191） |
| ai_endpoints | 779 | AIEndpointsDao:239（283） |
| chat_sessions | 792 | ChatSessionsDao:330（372） |
| snippets | 803 | SnippetsDao:436（482） |
| conversations | 815 | ConversationsDao:513（clearAll:810，写链见 :592-805） |
| change_records | 837 | ChangeRecordsDao:1017（clearAll:1996? 见实现） |
| runbooks | 883 | RunbooksDao:1569 |
| settings | 901 | SettingsDao:1927（clearAll:2468 附近） |
| audit_logs | 909 | AuditLogsDao:2005 |
| command_history | 928 | CommandHistoryDao:2355 |
| credentials_fallback | 944 | CredentialsFallbackDao:2479 |
| migration_meta | 953 | 迁移状态；**清除数据时保留** |
| host_memories | 988 | HostMemoriesDao:3302 |
| host_drafts | 1026 | HostDraftsDao:3722 |
| runbook_drafts | 1055 | RunbookDraftsDao:3876 |
| change_plans | 1081 | ChangePlansDao:2616 |
| task_checkpoints | 1104 | TaskCheckpointsDao:2747 |
| checkpoint_entries | 1120 | TaskCheckpointsDao |
| host_profiles | 1137 | HostProfilesDao:2508 |
| managed_jobs | 1156 | ManagedJobsDao:3017 |
| runbook_schedules | 1181 | RunbookSchedulesDao:1672 |
| runbook_runs | 1203 | RunbookRunsDao:1809 |
| knowledge_rules | 1224 | KnowledgeRulesDao:3204 |

（表的完整性与最终清单以 `sqlite_master` 实测为准；上表是基线核对结果，不是实现清单。）

---

## 1. 设计原则与共用规则

1. **失败必须可见且可恢复**：持久化/迁移/清除失败必须抛出或进入页面可见错误态；只 `debugPrint` 不算处理。失败后不得把「看起来成功」的空库当正常状态。
2. **默认不毁数据**：任何迁移/恢复/清除都必须先保存可回滚副本，校验通过后再原子替换；不得先删旧库再建新库；不得自动删除归档。
3. **常数必须有推导**：本计划不新增「拍脑袋」阈值。保留旧行为时写明旧值出处；新增阈值必须从协议/平台规范/现有界面约束推导，在代码注释与交付里写明。不得为了演示引入魔数。
4. **契约变更核全调用方（R9）**：任何公开方法签名/语义/错误类型变化，必须 grep 全部调用点并在交付中给出逐项结论；解析/流式/格式链路要有端到端用例（R9）。
5. **不改他人文件**：每个文件只属于一个 owner（§3）。确实需要时由主代理重新指派，不能两个 agent 同时写同一文件。
6. **验证分级**：各子任务只做静态审查 + 界面查看 + 本任务单测（`flutter test --no-pub test/<本任务文件>`）；**不得运行全量 `flutter test`/`flutter analyze`**。全量只在集成阶段跑一次。
7. **界面查看**：优先用可复现的 widget test / golden / 截图；必须覆盖移动端窄视口与 14 locale 中至少一个非 zh/en 的对照。使用 CUA 前必须先读 `computer-use` skill。
8. **语言**：注释与 UI 新文案中文；14 个 ARB 同步（只增量，不重跑 merge 脚本）。
9. **验证命令**：flutter 不在 PATH，使用 `D:\tools\flutter_sdk\flutter\bin\flutter.bat`（3.47.8）；工作目录 `D:\item\ai_terminal\ai_terminal`。仓库根 `python tools/check_terminal_writes.py`。
10. **不 commit、不动工作区遗留的 `www/` 改动、不删除 `.tmp_*` 以外的东西**（.tmp_ 由主代理在收尾时统一清理）。

---

## 2. 工作包总览

| WP | 主题 | owner（子代理名） | 核心文件（写域） | 依赖 |
|---|---|---|---|---|
| WP1 | 数据库启动/迁移安全 + 平台主密钥 | db-security | db_init.dart, credentials_store.dart, database_key_rotation.dart?, database_migration.dart?, database_startup_failure_page.dart, windows/macos/linux runner | 无 |
| WP2 | 数据生命周期与持久化（清除本机数据、删主机级联、审计导出脱敏、台账裁剪、会话缓存窗口） | data-lifecycle | daos.dart, settings_inline_panel.dart, app_providers.dart, host_list_page.dart, conversation_service.dart, mcp_store.dart(如需重置) | 无（依赖 WP1 新增的 CredentialsStore API，见 §4.2 契约） |
| WP3 | Agent 状态机一致性 | agent-state | agent_provider.dart, agent_engine.dart, termination_guard.dart, agent_state.dart | 无 |
| WP4 | 启动健壮性 + MCP 传输安全 + SSH host-key handler 顺序 | startup-mcp | main.dart, mcp_connection.dart, mcp_oauth.dart, mcp_settings_page.dart, ssh_host_key_verifier.dart, mcp_manager.dart, builtin_runbooks.dart 等启动链 | 无（与 WP1 有明文契约，见下） |
| WP5 | 交互与可访问性（批准态运行控制、触控命中区、返回键） | ux-approval | terminal_page.dart, ai_bottom_stack.dart, settings_search_field.dart, ai_prompt_input.dart（如需） | 无 |
| WP6 | i18n 动态插值（机制 + 调用点） | i18n-dynamic | ui_text.dart, ui_text_index.dart, lib/l10n/*.arb, 以及所有含插值 `UiText.t` 的文件 | 阶段 A：无；阶段 B（共享文件）：deps WP2/WP3/WP5/WP4 |
| WP7 | 文档/CI/测试卫生 | docs-hygiene | AGENTS.md, CLAUDE.md, .github/workflows/*.yml, docs/security-hardening-design.md（状态段）, .gitignore | 阶段 B 部分依赖 WP1 完成后再改状态 |

**跨 WP 契约（必须双方都遵守）**

- **K1（缓存加载只一次）**：WP1 从 `DbInit.init()` 内移除对 `_loadAllCaches()` 的调用（DB 就绪不再顺带加载），WP4 在 main.dart 确定性顺序里保留**一次**显式 `DbInit.reloadCaches()`。两边不得同时保留或同时删除。
- **K2（凭据命名空间清理 API）**：WP1 在 `CredentialsStore` 提供 `Future<int> deleteAllCredentialEntries()`（清空整个 `cred:` 命名空间，覆盖 secure storage + SQLite fallback，返回删除条目数）与 `Future<int> deleteCredentialsForHost(String hostId)`（按 `cred:$hostId:` 前缀清）。WP2 的「清除本机数据」/「删除主机」调用这两个 API；WP2 **不得**改 `credentials_store.dart`。若 WP1 认为签名需调整，必须立即用 send_message 通知主代理。
- **K3（i18n 分两阶段）**：WP6 阶段 A 先落地机制与不冲突文件；`agent_engine.dart`（WP3）、`settings_inline_panel.dart`（WP2）、`terminal_page.dart`+`settings_search_field.dart`（WP5）、`mcp_settings_page.dart`（WP4）里的插值调用由 WP6 在对应 owner 完成后再改（Timeline 依赖）。阶段 A 不碰这些文件。
- **K4（agent_engine 单一 owner）**：i18n 对 agent_engine 的 10 处调用由 WP6 在 WP3 完成后做；WP3 不在自己的改动里顺手改 i18n。

**并行批次**

| 批次 | 同时启动 | 说明 |
|---|---|---|
| B1 | WP1、WP2、WP3、WP4、WP5、WP6-A、WP7-A | 7 个可写工作互不重叠 |
| B2 | WP6-B（独占共享文件剩余调用点）、WP7-B（状态段） | 待 WP2/3/4/5 与 WP1 完成 |
| B3 | 主代理集成审查 → 全量验证 | 只由主代理执行 |

---

## 3. 文件所有权表（Write scopes）

| 文件（相对 ai_terminal/ 或仓库根） | owner |
|---|---|
| lib/core/db_init.dart | WP1 |
| lib/core/credentials_store.dart | WP1 |
| lib/core/security/database_* | WP1 |
| lib/pages/database_startup_failure_page.dart | WP1 |
| windows/runner/**, macos/Runner/**, linux/runner/**（仅密钥相关）, linux/CMakeLists.txt | WP1 |
| lib/services/daos.dart | WP2 |
| lib/widgets/settings_inline_panel.dart | WP2（i18n 阶段 B 转 WP6） |
| lib/providers/app_providers.dart | WP2 |
| lib/pages/host_list_page.dart | WP2 |
| lib/services/conversation_service.dart | WP2 |
| lib/services/mcp_store.dart | WP2（若需）；WP4 不改它 |
| lib/providers/agent_provider.dart, lib/services/agent_engine.dart, lib/services/termination_guard.dart, lib/models/agent_state.dart（或 core/models 实际路径） | WP3（agent_engine i18n 阶段 B 转 WP6） |
| lib/main.dart | WP4 |
| lib/services/mcp_connection.dart, lib/services/mcp_oauth.dart, lib/pages/mcp_settings_page.dart | WP4（i18n 阶段 B 转 WP6） |
| lib/core/security/ssh_host_key_verifier.dart, lib/services/mcp_manager.dart, lib/core/builtin_runbooks.dart 等启动链文件 | WP4 |
| lib/pages/terminal_page.dart, lib/widgets/ai_bottom_stack.dart, lib/widgets/settings_search_field.dart | WP5（i18n 阶段 B 转 WP6） |
| lib/core/ui_text.dart, lib/core/ui_text_index.dart, lib/l10n/*.arb, tools/i18n_*（新增工具由 WP6 决定） | WP6 |
| 30 个含插值调用文件中非上表列出的（change_records_page.dart、agent_tool.dart、managed_jobs_page.dart、memory_candidate_card.dart、ssh_host_key_manager_dialog.dart、terminal_text_actions.dart、host_memory_panel.dart、endpoint_editor_form.dart、tool_orchestrator.dart、sftp_panel.dart、settings_extras.dart、operation_sheet.dart、runbook_schedules_page.dart、runbook_drafts_panel.dart、port_forward_dialog.dart、knowledge_rules_page.dart、settings_catalog.dart、audit_log_page.dart、agent_command_block.dart、mcp_tool_adapter.dart、reversibility.dart、host_profiles_page.dart、keybinding_editor.dart、local_dir_auth_dialog.dart、command_runner.dart、host_result_matrix.dart） | WP6 |
| AGENTS.md, CLAUDE.md, .github/workflows/*.yml, .gitignore, docs/security-hardening-design.md | WP7 |
| docs/quality-hardening-plan.md | 主代理 |
| test/* 新增测试 | 各 WP 新建专用文件（不得改别的 WP 的测试文件）；跨 WP 测试归主代理 |

---

## 4. 工作包详细设计

### WP1 —— 数据库启动/迁移安全与平台主密钥（owner：db-security）

**目标**：任何「打不开/迁移失败」都不得导致静默空库或丢数据；主密钥不得回退到公开常量；平台实现与 `docs/security-hardening-design.md` §7.3/7.4 对齐。

**证据（基线行号）**
- `core/db_init.dart:91-103`：一个 `try` 同时包 `_openEncryptedDb`（:405-417 的 onConfigure `PRAGMA key`、onCreate、onUpgrade）与后续健康检查；onUpgrade 异常被当成密钥错误 → `_tryRecoverWithLegacyKeys` → `_archiveUnopenableDb`（:100）→ :102 新建空库。
- `_archiveUnopenableDb` :552-578：rename 后只保留一个 `.unopenable-*`（:560-571），归档失败还 `dbFile.delete()`（:572-577），失败仅 debugPrint，无 UI。
- `_tryRecoverWithLegacyKeys` :432-532：读全表后**先删 dbFile**（:488-491）再按当前 key 重建（onCreate 灌数据 :495-516）；中途失败即毁库。
- 旧密钥候选 :434-445 含 `_sha256Base64('com.keiskei.aiterminal.debug.masterkey.v1')` 与 legacy base64。
- `credentials_store.dart:36-39` 硬编码 `_legacyKey = Key.fromUtf8('A1TerminalSecureKey2024XYZ!@#$%^')`；`loadMasterKey()` :76-126 macOS ioreg → channel → :112-126 静默降级到 `_legacyKey`；`getDatabasePassword()` :165-171 返回 `_legacyKey.base64`；`_decrypt` :203 仍兼容旧固定 IV `'A1TerminalIV2024'`（旧数据兼容，保留）。
- Linux：`linux/runner/my_application.cc:114-140` machine-id + 固定盐 `A1Terminal::2024::LinuxMasterKey`，两者都没有时用常量 `"ai-terminal-fallback-key-do-not-use-in-production"`；`linux/CMakeLists.txt` 未链 libsecret。
- macOS：`macos/Runner/AppDelegate.swift:18-36` channel；`:57-63` SHA256(`com.keiskei.aiterminal.masterkey.v2:<IOPlatformUUID>`)；`:70-113` ioreg→sysctl→不稳定 `mac-fallback-<localizedName>-<user>`。
- Windows：`windows/runner/security_util.cpp:62-79` `GenerateRandomKey` 失败回退 QPC+`srand/rand`；`:83-118` DPAPI protect 失败仍返回未持久化 key；`windows/runner/flutter_window.cpp:168-175` channel。
- 移动端参照实现：`_initMobile` :112-119 + `core/security/database_migration.dart` / `database_key_manager.dart` / `database_key_rotation.dart`（pending/rekeyed 状态，`:237 rekeyAttempted`，`:318-322` rekey 生效但 active 提交未完成）。
- 权威目标：`docs/security-hardening-design.md:590-640` §7.3/7.4。

**设计决策**
1. **拆分「验钥」与「打开+迁移」**。先只做密钥认证：`PRAGMA key` 后执行最小只读查询（`SELECT count(*) FROM sqlite_master`）；认证失败才进入「旧密钥一次性迁移」分支。认证成功但 `onUpgrade`/迁移失败 → **fail closed**：保留原库与 WAL/SHM 原样，抛 `DatabaseStartupException(kind: migrationFailed)` 给 `DatabaseStartupFailureApp`（已有页面 :8-9，main.dart :84 已接）。绝不归档、绝不新建空库。给失败页增加可读的诊断（区分 keyInvalid / migrationFailed / io），不改 Provider/Router。
2. **旧密钥仅一次性迁移且不毁库**：迁移必须写「影子库」（同目录独立临时文件，新密钥加密，事务内重建 schema+数据），校验（`PRAGMA integrity_check` + 关键表行数比对，参考 `database_migration.dart` 现有做法）通过后先关闭并 flush 原库/WAL/SHM，再用平台原子替换（rename 旧库为带时间戳的归档名，新库 rename 就位；失败回滚）。原库不在校验通过前被删除或覆盖。任何中间失败保留现场并报错。**迁移成功后不得再接受旧候选**：用 `migration_meta` 记录一次性的 key 版本/来源（沿用现有 schema 约定，不新增随意 key 名，命名与 `database_key_rotation.dart` 一致）。首次新建库绝不用旧候选。
3. **不再自动删归档**：删除 :560-571 的只保留一个归档逻辑；`.unopenable-*` 由用户自行清理，启动流程只读不删。debugPrint-only 的失败全部升级为可展示错误。
4. **旧密钥候选去留**：`db_init.dart:434-445` 的 debug 常量与公开 legacy 必须删除，不得作为「自动候选」。若产品需要支持从 v1.5.10 及更早版本升级的存量用户：仅允许「用户显式触发的恢复入口」使用旧候选（例如失败页上的「尝试用旧版密钥恢复」按钮），成功后立刻 rekey，且该入口不得再次出现为新库路径；若时间不允许，可先删除旧候选并让失败页显示具体错误（fail-closed 优先）。**无论哪种选择，都不得静默尝试。** macOS 的 IOPlatformUUID 派生同理：只能作为显式的一次性旧钥（v2 时代），新库用 Keychain。
5. **Dart 层 fail closed**：`loadMasterKey()` 在平台 channel/Keychain/DPAPI 失败时抛出可读异常；删除 `_legacyKey` 的自动回退；`getDatabasePassword()` 不再返回 legacy。保留 `_decrypt` 的旧固定 IV 兼容（仅旧数据、仅读取；新写入仍随机 IV，不得改）。对 `loadMasterKey` 的调用方（`main.dart:79` 及测试）grep 并适配。
6. **平台实现**（本机为 Windows，macOS/Linux 不可本地编译，交付须注明「仅静态 review + Dart 测试替身」）：
   - Windows：保留 DPAPI 文件路径；`GenerateRandomKey` 失败必须报错，删除 QPC/srand 回退；`CryptProtectData` 失败必须返回错误（不得继续用内存 key）；`CryptUnprotectData` 失败向上报。行为用现有 channel 契约（`getMasterKey` 结果类型）保持，除非同时改 Dart 与全部调用方。
   - macOS：改为 Keychain 通用密码项（service 固定、account 固定、`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` 类设备绑定可访问性，具体常量与现有 Swift 写法一致），首次随机生成 32 字节密钥存 Keychain；**不退回 IOPlatformUUID/固定 key**；旧 IOPlatformUUID 派生仅作为一次性显式迁移旧钥。Keychain 读写错误上抛。
   - Linux：优先 libsecret Secret Service；`linux/CMakeLists.txt` 链接 `libsecret-1`；pkg-config 缺失时构建必须失败而不是静默变弱。无 Secret Service 时按设计文档要求：用户设主密码 + Argon2id（或文档批准的审计 KDF）+ 随机盐；用户取消 → 拒绝初始化加密库（抛错到失败页）。删除 machine-id 与固定 fallback 常量。若 Argon2id 引入依赖成本高，可在计划/交付里明确「本轮只做 libsecret，缺失时 fail closed 并给可读错误」，不得保留 machine-id 作为秘密。
   - 依赖变更（pubspec / CMake / swift）须写清并说明本地无法验证的 CI 风险。
7. **明文 `.bak` 与自动回填**（WP1 负责删除自动回填；WP4 只保留 main 的单次 reload）：`db_init.dart:105-109` 与 :290-402 的 `_recoverFromBakIfNeeded` 自动回填必须在本次移除或改为**显式用户确认**入口（失败页/设置里），默认不自动灌入空库。`.bak` 明文文件保留（不删除），但不得静默恢复；`db_init.dart:678-683` 的明文→加密迁移须改为先备份不覆盖已有 `.bak`（若已有 `.bak`，用时间戳后缀，不删旧备份），并通过影子库+校验后再替换（复用决策 2 的方法）。若改动过大，最低要求：停止自动回填，并在迁移前检测到已有 `.bak` 时中止并报错，不得覆盖/删除它。
8. **保留**：移动端 `_initMobile` 状态机不动其语义；`DbInit.reloadCaches` 的现有单次调用顺序保留但按 K1 从 `init()` 移除 `_loadAllCaches()`；`_ledgerPruned` 语义由 WP2 修改。

**实施步骤**
1. 读 `database_migration.dart` / `database_key_rotation.dart` 的现有状态机与失败语义，提取可复用部分（不要复制一份新状态机）。
2. 重写 `_initDesktop`：验钥 → 旧钥一次性迁移（影库）→ 打开/迁移失败 fail-closed。移除 `_archiveUnopenableDb` 自动调用与 `.unopenable-*` 删除逻辑。
3. 移除自动 legacy 候选与自动 `.bak` 回填；给出显式恢复入口（若做）或清晰的失败页诊断。
4. 完成 Dart 主密钥 fail-closed + `CredentialsStore` 两个新 API（K2）并 grep 调用方。
5. 改三个平台的密钥实现；写清不可本地验证部分。
6. 新增/更新单测：用临时目录 + 测试替身覆盖：正确 key 打开；错误 key 不归档不重建且报可读错；迁移 onUpgrade 抛错时原库内容不变；旧钥影库迁移成功后旧库归档保留、再次启动不再用旧候选；`.bak` 存在时不会自动灌入。不要做需要真实桌面密文的测试。
7. 交付：改动文件+行号；新常量/阈值推导；`CredentialsStore` 新 API 签名与调用方；对 `loadMasterKey`/`getDatabasePassword`/`deleteAll` 的 grep 结论；review 清单；无法本地验证项。

**验收**
- 模拟 `onUpgrade` 异常：原库字节不变、无新空库、启动进入失败页并含可读原因；再次启动结果一致（不毁第二次）。
- 模拟错误密码：不自动归档、不新建空库、不删任何 `.unopenable-*`。
- 旧密钥迁移成功路径：原库仍以归档形式存在；新库可正常打开；`migration_meta` 有一次性标记；第二次启动不尝试旧密钥。
- 代码中 grep 不到 `A1TerminalSecureKey2024`、`A1Terminal::2024::LinuxMasterKey`、`ai-terminal-fallback-key-do-not-use-in-production`、`mac-fallback-`、`srand` 回退；`debug.masterkey.v1` 不得在新库路径出现。
- `flutter test --no-pub test/<WP1 新测试>` 通过；`python tools/check_terminal_writes.py` 仍为 0（若本任务未触及终态写）。不得运行全量测试。

**风险与回滚**：原生平台改动无法本机编译，需在 CI 三平台验证；风险最高为 macOS Keychain 与 Linux libsecret 依赖。回滚 = revert 本 WP 提交（保持原库未被破坏是硬约束，所以即使回滚也不丢数据）。

---

### WP2 —— 数据生命周期与持久化（owner：data-lifecycle）

**目标**：清除本机数据 / 删除主机真正清干净且失败可见；审计导出不再泄密；台账裁剪不再永久跳过；会话启动不再全表进内存。

**证据**
- `widgets/settings_inline_panel.dart:866-884` `_performClear` 只清 HostsDao、AIEndpointsDao.cached 的 apiKey、AIModelsDao、AIEndpointsDao、ChatSessionsDao（旧表）、SnippetsDao、SettingsDao；无 try/失败反馈。确认弹窗 `_ClearDataConfirm` :1991，输入 `DELETE` :2013，文案 :2027。
- 漏清：conversations、audit_logs、change_records、command_history、host_memories、task_checkpoints、checkpoint_entries、change_plans、managed_jobs、runbooks、runbook_schedules、runbook_runs、host_drafts、runbook_drafts、host_profiles、knowledge_rules、credentials_fallback；`HostsDao.clearAll`（:91-94）不删 `cred:<hostId>:...`；`CredentialsStore.deleteAll(hostId)`（:317-321）只删 password/privateKey/sudoPassword；`ChatSessionsDao.clearAll` 清的是 chat_sessions 不是 conversations；migration_meta 必须保留（迁移状态）。
- `ConversationsDao`：写链 `_upsertChains` :592、`_hostWriteChains` :598、`_deleteChains` :646、`_deletedConversations` :645、`waitForPendingWrites` :625-641、`loadCache` :527-542、`clearAll` :810、`cacheOnly` :656；清除前必须让写队列落盘并重置这些内存结构（含 `_activeIntents`）。
- 审计：`daos.dart:2253-2303 trimByRetention`，:2289 `appendExport` 未过 `SecretRedactor`；`purgeLegacySecrets` :2047-2064 只扫 `ORDER BY timestamp DESC LIMIT 1000` 且已标记即 return；append 无 id 去重。
- 台账：`daos.dart:1296-1306` 仅裁 `localRestoreFrom IS NULL OR = ''`，:1305 `limit maxTrimPerRun`；`maxTrimPerRun` :1031 = 2000；`db_init.dart:1490-1496` 先置 `_ledgerPruned=true` 再 prune，失败后同进程不再试。distinct 查询 :1275-1279；相关 :1069/:1286-1305/:1483/:1539。
- 会话：`daos.dart:513-542 loadCache` 全表 query；`_fromRow` :835-843；`conversation_service.dart:60-73 createSession` 遍历 cached。
- 删主机：`app_providers.dart:49-60 deleteHost` 只删 hosts + host_memories；`host_list_page.dart:581-598` 先 `CredentialsStore.deleteAll(host.id)` 再 deleteHost；其余 host 关联表孤儿。
- 启动缓存加载两遍：`db_init.dart:66` 的 `_loadAllCaches()` + `main.dart:88 reloadCaches()`（K1 由 WP1 移除前者）。

**设计决策**
1. **「清除本机数据」清单不能手写第二份**：用一张显式常量表（表名 → 清理函数/清空 SQL）列出全部 23 张用户数据表（排除 migration_meta），并用单测断言 `sqlite_master` 的表集合与清单一致（忽略 sqlite_ 前缀、android_metadata 等）。新增表若未登记，测试红。顺序：先停掉/等待写入队列（ConversationsDao.waitForPendingWrites 等）→ 逐表清（事务内，失败抛错）→ 清 `CredentialsStore.deleteAllCredentialEntries()`（K2）→ 重新 `loadCache()` 所有 DAO（或直接重置所有内存缓存为空，二者选一并验证）。不得删除 `migration_meta`。
2. **失败可见可重试**：`_performClear` 包 try/catch，失败时在面板显示错误（SnackBar/内联文本，中文），不显示已清除成功的提示；成功后提示实际清除的数据表数量或结果。确认弹窗文案更新为「将清除全部本机数据（主机、会话、审计、凭据、工作流等），此操作不可撤销」。
3. **删除主机级联**：定义 hostId 关联表清单（hosts、host_memories、host_drafts、host_profiles、task_checkpoints、checkpoint_entries、change_plans、managed_jobs、runbook_schedules、runbook_runs?（按 host 字段实际存在）、knowledge_rules 的 host 范围、变更台账等），以实际 schema 列为准（读建表语句 grep hostId/host_id 列）。`AppProviders.deleteHost` 与 `host_list_page.dart` 的删除入口统一走一个 `HostDeletionService`（新文件，owner WP2），执行「取消/等待会话写入 → 删除各表 → 清 `CredentialsStore.deleteCredentialsForHost(hostId)`（K2）→ 清相关 DAO 缓存」。必须覆盖全部凭据 type（password、privateKey、sudoPassword、jump 的、apiKey 以 endpoint id 为 hostId 的另行处理）。失败回滚或明确报告部分失败，不得静默成功。
4. **审计导出脱敏**：`trimByRetention` 写导出的每条记录在序列化前过 `SecretRedactor`（与 /export 同一条函数，避免两套规则）；`purgeLegacySecrets` 改为不依赖「已标记」和 1000 上限的分页扫描（按主键游标扫全表；批大小沿用现有常量或以 1000 作批并注释来源）；导出追加要有幂等（若现有导出格式已含 id 则按它去重；新增字段要确认 `audit_log_page.dart` 读取方兼容）。
5. **台账裁剪**：`pruneExpired` 的 WHERE 要把 `localRestoreFrom` 非空行也纳入（先读 `ChangeRecordsDao` 字段注释确定到期语义）；`maxTrimPerRun` 的 2000 要么按批循环直到无可裁，要么移除一次上限；不能因一次失败就 `_ledgerPruned=true` 永不重试——失败时不置位或置回 false（`db_init.dart:1490-1496` 归 WP1，WP2 只改 `pruneExpired` 并通知主代理协调）。语义要与 `change_records_page` 查询一致。
6. **会话缓存窗口**：`ConversationsDao.loadCache` 不能全表。改为加载最近活跃 N 个会话的元数据（不含整段 JSON 消息），其余按需加载（保留现有按 id 查询路径）。N 的推导须先读 `conversation_service.createSession` 的查重/排序与 UI 列表使用点后再定；若来不及完成分页契约，最低要求是把全表读取改为 LIMIT 并写清推导，且 grep 所有同步读 `_cache` 的调用方保证缺失时走 DB 查询或明确返回空。
7. **`maxTrimPerRun` 等常量**：保留旧值并补注释说明来源；新增阈值必须从现有协议/UI 推导。
8. 新增测试：清除清单与 schema 一致性（内存 sqflite）；清除后写队列无残留（`waitForPendingWrites`）；删主机后相关表无 host 行且凭据清空（用 fake secure storage）；审计导出含敏感字段时已脱敏；`localRestoreFrom` 非空行可被裁；`loadCache` 只取窗口。

**验收**：清除后查 23 张表全部为 0 行（migration_meta 除外）；无 `cred:` 残留；删主机无孤儿；审计导出中密码/token 被替换；台账裁剪覆盖 localRestoreFrom；缓存窗口生效。

**写入范围**：`lib/services/daos.dart`、`lib/widgets/settings_inline_panel.dart`、`lib/providers/app_providers.dart`、`lib/pages/host_list_page.dart`、`lib/services/conversation_service.dart`、新增 `lib/services/host_deletion_service.dart`、对应新测试。**不得**改 `credentials_store.dart`（用 K2 API）。

**风险**：daos.dart 4000 行，改动需小步；`cached` 的调用方多（grep）。回滚：revert 本 WP（已清数据不可恢复，属操作本身性质）。

---

### WP3 —— Agent 状态机一致性（owner：agent-state）

**证据**
- `providers/agent_provider.dart:2119-2147 newSession()` 守卫 :2123 只查 `_engine?.isRunning == true || _startingScopes.contains(scopeId)`，漏 `isPaused`；正确口径 `_isEngineBusy` :384-385；`agent_engine.dart:874-880` isRunning/isPaused。
- `switchSession` :2159-2165 也只查 `_startingScopes.contains(scopeId)`。入口：terminal_page.dart:7249-7252、8385-8389，/new :6796，session_history_dialog.dart:68。agent_provider :2295-2297 调用。
- `_aiStreamTimeoutRetries` `agent_engine.dart:318` 声明，:2897-2905 整任务累计、成功不复位（仅 :1171 `_resetTransientState` :1125 清零）；:2901 日志写重试第 N/2 次；超限 TimeoutException；:2914 代际检查保留。
- `_noCommandRetryCount` 阈值语义相反：`agent_engine.dart:5412` 用 `<= _maxNoCommandRetries`（:341=2），而 :4917/:4978/:5027 用 `>=`。
- `_finishTask` 丢弃 `TerminationGuard.terminate` 返回值 :5578-5620，随后 :5623-5633 无条件完成通知/记忆；`agent_provider.dart:958-977` 直接 `status: task.status` 绕过 `resolveUiStatus`。
- 「主机不存在」返回键实际 `_connectLocalTerminal()`：`terminal_page.dart:3904-3908`、:3917，`_connectLocalTerminal` :1193-1213，入口 :1109-1116（UI 侧归 WP5；WP3 只处理 provider/engine）。

**设计决策**
1. **分歧点唯一**：`newSession()`、`switchSession()`、`removeTab`/`switchTab` 等所有会 reset provider 状态的入口统一走一个 `_guardSessionMutation()`（复用 `_isEngineBusy` 并覆盖 `_startingScopes`）。忙时返回明确用户反馈（返回 false/抛业务异常，由调用方显示 SnackBar「当前任务运行中，请先停止」），不得部分修改状态后再发现忙。口径（isRunning||isPaused||starting）为唯一真源，grep 所有直接判断 `isRunning == true` 的位置统一。
2. **超时重试语义**：`_aiStreamTimeoutRetries` 只在连续超时时计数：任一步正常完成后归 0（在成功路径统一复位；找最靠近单次 AI 响应成功的点）；上限保留旧值 2，注释写明推导「每次超时退避 1s，最多连续 2 次；连续成功即复位防止长任务累计误杀」。日志用连续计数。代际检查保留。
3. **`_noCommandRetryCount`**：统一为允许的最大无命令重试次数语义；读代码确定边界，把 `<=` 改为与其他点一致的逻辑，并写测试覆盖计数从 0 到 max 的所有分支（含刚好等于 max）。不改 `_maxNoCommandRetries=2` 的值，注释说明来源。
4. **终态守卫**：`_finishTask` 必须检查 `TerminationGuard.terminate` 的返回值，只有实际完成转换才触发完成通知/记忆写入；已终结/被拒路径不得重复副作用。`agent_provider` 的 UI 状态写必须经 `resolveUiStatus`，grep 所有 `status:` 直接写点核对。保持 `check_terminal_writes.py` 0。
5. 不要顺手改 i18n（`agent_engine.dart` 的 10 处插值调用留给 WP6 阶段 B）。

**验收**：单测覆盖：(a) engine running/paused 时 `newSession`/`switchSession` 被拒且状态未变；(b) 连续两次超时后第三次超时触发失败，但中间一次成功后计数归零；(c) noCommand 计数在边界值的行为一致；(d) TerminationGuard 已终结后再调 `_finishTask` 不重复通知/记忆；(e) UI status 经 resolveUiStatus。`check_terminal_writes.py` 0。

**写入范围**：`lib/providers/agent_provider.dart`、`lib/services/agent_engine.dart`、`lib/services/termination_guard.dart`、`lib/models/agent_state.dart`、相关新测试。

**风险**：agent_engine 7000 行核心状态机，等待点要检查代际（R1）与取消路径（R2），改动尽量局部。回滚：revert。

---
### WP4 —— 启动健壮性、MCP 传输安全、SSH host-key handler 顺序（owner：startup-mcp）

**证据**
- `main.dart:78-86` catch 只包 `loadMasterKey`+`DbInit.init`；:88-97 七个 await 在 catch 外（`reloadCaches`、`BuiltinRunbooks.initBuiltin`、`CredentialsStore.init`、`ProviderConfigService.init`、`AIEndpointsMigration.migrateIfNeeded`、`ChangeWindowService.load`、`NotificationService.load`），任一抛错 → 未捕获 → 白屏。
- `DbInit.reloadCaches` :1482-1519 无 catch；`core/builtin_runbooks.dart:333-360` 无 catch；`main.dart:108 unawaited(McpManager.instance.init())` 早于 :110 runApp 与 :111-117 `SshHostKeyPromptService.setHandler`；`ssh_host_key_verifier.dart:81-92` 无 handler 抛异常（该文件在 `core/security/ssh_host_key_verifier.dart`）；`mcp_manager.dart:81-85` 自动 connect。
- MCP 允许非回环明文 http：`mcp_connection.dart:245-254 _parseHttpUri` 只校 http|https+host；:177-211 headers 直传；`mcp_settings_page.dart:1425-1433` 保存只校 http(s)；可参照 `ai_endpoint_security.dart:50-70` `_isLoopback` :65-70。OAuth：`mcp_oauth.dart:62-95`，回调 server 绑 loopbackIPv4 :35、redirectUri http://127.0.0.1:<端口>/callback :36。

**设计决策**
1. **启动分层**：(a) 关键引导（主密钥、DB）失败 → `DatabaseStartupFailureApp`（白名单：keyInvalid/migrationFailed/io，来自 WP1 的异常）；(b) 非关键服务初始化逐个 try/catch，失败记 `agentLogger.error` 并收集到 `startupWarnings`，继续启动，警告在首屏非阻塞呈现（SnackBar/横幅）；(c) `runApp` 之前必须先 `SshHostKeyPromptService.setHandler(...)`，且 `McpManager.init()` 移到 `runApp` 之后（或在 handler 注册之后）。若 `appNavigatorKey.currentContext` 为 null，handler 应等待首帧或返回明确错误，不抛未捕获异常。
2. **不得静默吞掉关键失败**：`DbInit.reloadCaches` 可抛，但必须在 main 的 (b) 捕获并提示「本地数据加载失败，部分数据可能未显示」；不能 catch 后照常把空数据当正常。
3. **MCP 明文 http**：仅允许 loopback（127.0.0.1、::1、localhost）使用 http；非回环必须 https。校验须同时在保存配置（mcp_settings_page）与建立连接（_parseHttpUri）两处使用同一 helper，并 grep 所有构造 URI 的入口（含 OAuth）。错误文案中文并按需本地化（新字符串走 14 ARB，WP6 阶段 B 处理；也可复用已有文案）。OAuth 回调 loopback http 是正常例外。
4. 不改 headers 透传本身与 MCP 协议，只做传输校验。
5. 新增单测：非回环 http 被拒、loopback http 通过、https 通过；启动阶段失败时应用仍能启动（抽纯函数 `runStartupStages` 便于测）；handler 注册顺序（可把 main 的启动抽成 `Future<void> bootstrap(...)` 并测顺序）。

**验收**：main 关键 catch 外所有 await 都有失败路径；handler 先于 runApp / 任何 MCP 连接；MCP 非回环 http 保存与连接均被拒。不得运行全量测试。

**写入范围**：`lib/main.dart`、`lib/services/mcp_connection.dart`、`lib/services/mcp_oauth.dart`、`lib/pages/mcp_settings_page.dart`（仅传输校验）、`lib/core/security/ssh_host_key_verifier.dart`、`lib/services/mcp_manager.dart`、`lib/core/builtin_runbooks.dart`、启动链其它文件及新测试。若需改 `db_init.reloadCaches` 内部须与 WP1 协调（WP1 owns db_init）。

---

### WP5 —— 交互与可访问性（owner：ux-approval）

**证据**
- **批准态隐藏运行条（带暂停/停止）**：`ai_bottom_stack.dart:90-171` `resolveBottomStack` 在 compact&&approvalPending 时返回 `approvalBar:true, liveOperation:false, plan:false, goal:false, goalDense:false, memory:false, metrics:hasTask`；非 compact 时 approvalBar=approvalPending、liveOperation 仍 true。`terminal_page.dart:7065-7068` `liveOperationActive` 含 waitingConfirm；:7350 `isRunning: agentState.isRunning`；`agent_state.dart:77-78 isRunning` 不含 waitingConfirm；`ai_prompt_input.dart:779` 与 :6325-6331 发送键走 steer；`rejectCommand()` `agent_provider.dart:1954-1966` → `engine.rejectDangerousCommand` :1721-1726 → :3886-3907 shouldContinue=true 继续；`operation_sheet.dart:1844-1848` stop 只在聊天报告卡，`terminal_page.dart:5731` 未传 onStop；手机 `_isMobile` :681-682、`compactStack` :7063。
  → 设计：批准待确认时必须仍可暂停/停止。`resolveBottomStack` 的 compact+approvalPending 分支不得把运行控制层完全让位：至少保留暂停/停止动作入口（可把 liveOperation 保留为运行条控制按钮，或批准条自带 stop/pause）。必须满足手机高度预算：批准条 + 输入 + 指标 ≤ 视口 − 100（读 `ai_bottom_stack.dart` 顶部计算注释与现有约束，不能破坏）。`isRunning` 投影应包含 waitingConfirm 以便按钮可用（改 `agent_state.dart` 或 `liveOperationActive` 口径，并 grep 调用方）。`rejectCommand` 的 shouldContinue 行为不得改（驳回后 AI 继续对话），只加控制能力。
- **手机竖屏批准条按钮高 28px**：`terminal_page.dart:6959-7009`（:6970、:6995 height:28）；`_clickable` :377-461 不扩命中区；README.md:66 要求 40dp → 改为 ≥40dp（用 `kMinInteractiveDimension`/Material 常量，不新增魔数；若用 40 引用 README 要求）。
- **设置搜索清除 ✕ 不可键盘到达且 32px**：`settings_search_field.dart:17 _kSearchIconSlot=32`，用于 :115/:132，文案 :118/:121，空结果 :171/:176 → 用 IconButton（语义 label、可焦点、tooltip）或 Semantics+Focus；尺寸 ≥40；保留现有布局。
- **「主机不存在」返回键实际 `_connectLocalTerminal()`**：`terminal_page.dart:3904-3908`、:3917，`_connectLocalTerminal` :1193-1213，入口 :1109-1116 → 返回键应 `Navigator.maybePop` 返回上一页/主机列表，不得隐式新建本地终端。
- 顺带核对「去批准」「批准」等按钮是否也需扩命中区。

**设计决策**：以批准 → 批准条出现 → 用户仍可停止/暂停为主场景，写 widget test 在 360×640 窄视口断言按钮存在、命中区 ≥40、无 overflow（FlutterError 捕获）。界面查看用 widget test + golden/screenshot（用 CUA 前必读 computer-use skill）。不改 `agent_engine`/`agent_provider` 语义（若需 isRunning 投影变更只改模型 getter，并 grep 全部调用方 R9）。

**验收**：批准态可见停止并可取消任务（widget test 驱动）；窄屏无 overflow；按钮命中区 ≥40；搜索清除键盘可达（Tab+Enter）；主机不存在页面按返回不创建本地终端。

**写入范围**：`lib/pages/terminal_page.dart`、`lib/widgets/ai_bottom_stack.dart`、`lib/widgets/settings_search_field.dart`、`lib/models/agent_state.dart`（若需）、`lib/widgets/ai_prompt_input.dart`、新测试。

---
### WP6 —— i18n 动态插值（owner：i18n-dynamic）

**证据**
- `core/ui_text.dart:45-60` `UiText.t(zh, en)` 以完整 pair 串查 `core/ui_text_index.dart`，未命中回退 zh/en（`:59`）；`:62-76` `count` 用 `'$n $v'` 拼接（非英语词序会错）；`:78-79` `hostGroup`；`:21-43` `_locale`。
- `core/ui_text_index.dart`：1165 条 `ut_*`，其中 zh 模板含 `{placeholder}` 197 条；pair→key 表 1166 条中仅 4 条含占位符。**参数化 ARB key 已经可用**：`ut_00cd1c4300`（zh 正在检索知识库: {query}）、`ut_e230a6d105`（正在搜索）；ARB 写法 `"ut_x": "…{query}…"` + `"@ut_x": {"placeholders": {"query": {"type": "Object"}}}`（zh/en 两个 ARB 带 `@` 元数据，其余 12 locale 只写值）；生成出 `String ut_x(Object query)`。
- 扫描（root `.tmp_uitext_scan.cjs`，只读）共 **90** 个 `UiText.t` 调用的实参含运行时插值，分布在 30 个文件：change_records_page 23；agent_engine 10；settings_inline_panel 7；agent_tool 6；managed_jobs_page 4；memory_candidate_card 4；ssh_host_key_manager_dialog 3；terminal_text_actions 3；host_memory_panel 2；endpoint_editor_form 2；tool_orchestrator 2；sftp_panel 2；settings_extras 2；operation_sheet 2；runbook_schedules_page 2；runbook_drafts_panel 1；port_forward_dialog 1；knowledge_rules_page 1；mcp_settings_page 1；settings_catalog 1；settings_search_field 1；terminal_page 1；audit_log_page 1；agent_command_block 1；mcp_tool_adapter 1；reversibility 1；host_profiles_page 1；keybinding_editor 1；local_dir_auth_dialog 1；command_runner 1；host_result_matrix 1。
- `tools/i18n_arb_extract.py` 已有；**禁止运行 `tools/i18n_arb_merge.py`**（会删 200+ key）。`$n $v` 形式的 `UiText.count` 也有词序问题。

**设计决策**
1. **新增参数化入口，不改 `UiText.t` 既有语义**：在 `ui_text.dart` 增加 `UiText.form(String zhTemplate, String enTemplate, Map<String, Object?> args)`：key 仍为 `ut_` + sha1(zh + `\x1f` + en)[:10]；模板使用 ARB 的 `{name}` 占位语法；模板值同时写入 14 个 ARB（19 个变量/对象占位符类型与现有 4 条一致：`Object`）与 index。为了使 `L10n.str.ut_<key>(...)` 的静态 getter 能按 key 动态调用，新增生成物（由新脚本从 ARB/清单生成，不由 `i18n_arb_merge.py` 生成）：`lib/core/ui_text_formats_index.dart`，`switch (key)` 分派到 `L10n.str.ut_xxx(args['name'])`（参数顺序固定为模板中的出现顺序，由生成脚本保证）；`UiText.form` 查 key 并调用它；未命中 key 时返回按 args 替换 `{name}` 的 zh 模板并 `assert`/`debugPrint` 一次，不静默丢占位。生成脚本：`tools/i18n_gen_ui_text_formats.py`（新增，可重跑、幂等、只增量不删除）。
2. **迁移 90 个调用点**：把 `UiText.t('… $x …', '… $x …')` 改成 `UiText.form('… {x} …', '… {x} …', {'x': x})`，保持 zh/en 语义与变量一致。粗暴 sed 不可取：逐文件人工确认自插值（列表映射、`${cond ? a : b}`）改成 ARB placeholder；一个文件内多个占位符顺序要与 getter 参数顺序一致（由生成脚本登记）。**注意 `$` 转义与多行字符串拼接**（`audit_log_page.dart:221` 是跨行字面量）。
3. **14 locale**：12 个非 zh/en locale 的 `ut_*` 当前是英文（与现行为一致）；`UiText.form` 走 `L10n.str` 即得到该 locale ARB 的 `ut_` 模板，占位仍会被替换；若某个 locale 有真实译文则自动生效。不需要本任务翻译全部 12 语言，但必须把 14 个 ARB 的 key 集补齐并生成通过。禁止只写 zh/en。若 locale 的 ARB 未包含该 key，`L10n.str.ut_x` 的行为（生成类会回退到模板 locale）现成可用，但按 key 集一致性测试要求仍须 14 个都写。
4. **`UiText.count`**：新增 `UiText.countForm(int n, String zhTemplate, String enTemplate)` 或沿用 form 的模板（unit 用 `{n}`）；对 135 个含 `$` 的调用中属于 count 的同样迁移。若 agent 判定 count 可保留 `'$n $v'`，至少保证所有 `t` 插值走 form，count 单独列出残余项。
5. **顺序（K3）**：阶段 A 只改 `ui_text.dart`、`ui_text_index.dart`、14 ARB、新增脚本/索引、以及 26 个不属于其它 WP 的文件（change_records_page、agent_tool、managed_jobs_page、memory_candidate_card、ssh_host_key_manager_dialog、terminal_text_actions、host_memory_panel、endpoint_editor_form、tool_orchestrator、sftp_panel、settings_extras、operation_sheet、runbook_schedules_page、runbook_drafts_panel、port_forward_dialog、knowledge_rules_page、settings_catalog、audit_log_page、agent_command_block、mcp_tool_adapter、reversibility、host_profiles_page、keybinding_editor、local_dir_auth_dialog、command_runner、host_result_matrix）。阶段 B（等 WP2/3/4/5 完成）处理共享文件中的调用：change_records 之外的 `agent_engine.dart`(10)、`settings_inline_panel.dart`(7)、`mcp_settings_page.dart`(1)、`settings_search_field.dart`(1)、`terminal_page.dart`(1)。阶段 B 只改这些文件里的 `UiText.t` 插值调用，不做别的改动。
6. **禁止**运行 `tools/i18n_arb_merge.py`；不得重排/删除现有 ARB key 或 index 条目。改完 ARB 后需 `flutter gen-l10n`（生成物 gitignore，但本地要生成才能 analyze/test）。
7. 新增单测：`UiText.form` 在 zh/en 下得到正确替换；占位值出现在 ARB 模板中并被替换；14 ARB key 集与 index 一致；生成索引可通过脚本重建且 `--check` 模式无 diff。

**验收**：`grep` 统计 90 处中剩余 `UiText.t` 含插值的数量 = 0（或列出经论证属伪命中）；14 ARB 生成成功；只运行本任务单测。

**写入范围**：`lib/core/ui_text.dart`、`lib/core/ui_text_index.dart`、`lib/l10n/*.arb`、`tools/i18n_gen_ui_text_formats.py`（新）、`lib/core/ui_text_formats_index.dart`（新）、min 25 个地址文件 + 阶段 B 5 个文件、新测试。

---

### WP7 —— 文档、CI 与测试卫生（owner：docs-hygiene）

**证据**
- `AGENTS.md` 的 Setup 仍要求 `dart run build_runner build`、写 Hive adapters、Local storage Hive + generated adapters —— 实际为 SQLite（`CLAUDE.md` 已更正，`AGENTS.md` 未改）；`main.dart:154-164` 注释仍提 Hive。
- `docs/security-hardening-design.md:3` 仍标「设计提案，尚未实现」；§7.3/7.4 为 WP1 权威目标。
- `.github/workflows/quality.yml` 跑 `dart run build_runner build`（no-op ~20s，CLAUDE.md 已注）且 `flutter test` 未在干净 checkout 先 `flutter gen-l10n`；`.gitignore:56` 忽略 `lib/l10n/app_localizations*.dart`；`host_list_fab_test.dart:127` 依赖生成物。
- 「Node Agent Core 未接入」注释（`agent_provider.dart:115-118`，kUseNodeAgent=false）等漂移项；71 处空 catch（lib 统计，仅记录不要求全改）。
- 不实声明：`README.md:66` 的 40dp 是 WP5 依据，勿改。

**设计决策**
1. 更正 `AGENTS.md`：删除 build_runner/Hive 必需项与 Local storage 描述，改为 SQLite3MultipleCiphers + 手工 JSON DAO；保留 R1–R9 原文与 GitNexus 段落不动。命令表改为实际可用（`flutter gen-l10n`、`flutter analyze --no-pub`、`flutter test --no-pub`、`python tools/check_terminal_writes.py`）。
2. CI quality.yml：去掉 build_runner 步骤，加 `flutter gen-l10n`（或确认 `flutter test` 自动 gen-l10n 的行为后说明），保留 analyze/test/terminal-writes。只在文件顶部加一行注释说明。
3. `docs/security-hardening-design.md` 顶部状态：WP1 完成后改「实施中/部分落实（见 quality-hardening-plan WP1）」并注明日期；**不重写该文档内容**。该任务依赖 WP1 完成（阶段 B）；若 WP1 未完成只保留原状并在交付里写「待 WP1」。
4. 清理明确的文档漂移（main.dart 注释 Hive -> SQLite），但 main.dart 是 WP4 的写域 → 由 WP4 顺手改（写进 WP4 验收）或主代理集成时改；docs-hygiene 不动 main.dart。
5. 「空 catch」不做全量整改；在计划/交付中列出数量作为后续项（Out of scope）。
6. 不改 README:66 的 40dp 要求。

**写入范围**：`AGENTS.md`、`.github/workflows/*.yml`、`docs/security-hardening-design.md`（仅顶部状态段）、`.gitignore`（如需说明）、新文档。不写 lib/。

---

## 5. 并行排期与依赖

| 批次 | 任务 | 依赖 | 备注 |
|---|---|---|---|
| B1（立即） | WP1, WP2, WP3, WP4, WP5, WP6-A, WP7-A | 无 | 文件写域不重叠；全部可同时启动 |
| B2 | WP6-B | WP2/3/4/5 完成 | 只改 5 个共享文件中的插值调用 |
| B2 | WP7-B（security-hardening-design 状态） | WP1 完成 | 只改顶部状态 |
| B3 | 主代理集成：逐 WP diff review → 接口对接 → 全量验证 | 全部完成 | 不委派 |

每个子代理收到任务时，主代理同时下发 Timeline 任务 id 与写入范围；完成后由主代理复核 diff 再标完成。

---

## 6. 验证计划（分级，全部任务完成后只做一次全量）

### 6.1 每任务完成后（子代理自做，禁止全量）
1. `git diff --stat` + 逐 hunk 自审（R1–R9 对照检查清单）。
2. 契约变更：grep 所有调用方并给出结论（R9）。
3. 本任务单测：`flutter test --no-pub test/<本任务测试文件>`（必要时先 `flutter gen-l10n`，但生成物不得提交）。
4. 界面查看：相关 widget test/golden/截图；WP5 必须；其他 WP 若涉及 UI 文案/布局也要。
5. `python tools/check_terminal_writes.py` 若本任务触及终态写。
6. 交付报告（见 §8）。

### 6.2 全部完成后（仅主代理一次）
1. `git status --porcelain` 确认改动范围与 owner 表一致，无越界文件。
2. 依次：`flutter gen-l10n` → `flutter analyze --no-pub`（基线：0 error / 0 warning / 119 info，新增不应增加 error/warning；info 允许变化但需说明）→ `flutter test --no-pub`（基线 3285 pass / 34 skip）→ 根 `python tools/check_terminal_writes.py`（0）。
3. 精选组合测试（不全量重复）：WP1 临时库路径、WP2 清除清单、WP3 状态机、WP6 i18n 生成一致性——这些是本任务单测的并集，由主代理抽查跑一次；不重复跑所有已有测试（已有 273 个测试文件由全量 `flutter test` 覆盖）。
4. `git diff` 最终复核：无 debug 残留、无临时脚本（`.tmp_uitext_scan.cjs` 等已删）、无 `www/` 改动（工作区遗留，本就不属于本任务）。
5. 收尾：`timeline_pull`、任务状态、交付总结。

### 6.3 已知基线（用于比较）
- analyze：0 error / 0 warning / 119 info（flutter 3.47.8）。
- test：3285 pass / 34 skip（需先 gen-l10n）。
- terminal writes guard：0。

---

## 7. 风险登记

| 风险 | 缓解 |
|---|---|
| 原生平台代码无法在本机（Windows）编译验证 | 只做静态 review；Dart 侧用测试替身；交付标明未验证；CI 三平台为最终验证 |
| `daos.dart`/`agent_engine.dart` 巨型文件改坏 | 小步修改；只改目标函数；单测；逐 hunk review |
| `flutter gen-l10n` 失败或 key 集不一致 | 先改 index/ARB 再生成；单测断言 key 集；不使用 merge 脚本 |
| 清除数据不可逆 | 先等写队列落盘；单测 mock DB；真实用户数据仅在用户明确操作时清除 |
| 旧加密库升级路径 | fail-closed；影子库+校验；保留归档；不自动删 |
| 修复引入新 lint | analyze 只需不增 error/warning；info 变化说明即可 |

---

## 8. 交付格式（每个子代理返回给主代理）

1. 改动文件及行号（相对路径）。
2. 每个新常量/阈值的推导依据（写在代码注释里并复述）。
3. 契约变更与调用方核对结果（grep 输出摘要）。
4. 本任务测试/界面查看结果与证据（测试名、截图路径、widget test 断言）。
5. 自我 code review 结论（R1–R9 逐项）。
6. 残余风险与需主代理集成的事项。

---

## 9. Out of scope（本轮不做，记录为后续）

- 巨型文件拆分架构重构；Hive → SQLite 已完成的迁移不再动。
- 全量 71 处空 catch 清理（仅记录）。
- 12 个非 zh/en locale 的专业翻译校对（机制先到位；缺失译文沿用英文）。
- 新功能；性能压测；打包/发布流水线改造。
- `www/` 目录的遗留改动（不属于本任务，不碰）。

---

## 10. 变更记录

| 日期 | 变更 |
|---|---|
| 2026-12-26 | 初始版本：WP1–WP7，B1/B2 并行批次，K1–K4 跨 WP 契约，验证计划 |
| 2026-12-26 | 收尾：WP1–WP7 全部完成；全量 `flutter test --no-pub` 3340 pass / 34 skip，`flutter analyze --no-pub` 0 error / 0 warning / 128 info，`i18n_gen_ui_text_formats.py --check` OK，`check_terminal_writes.py` 0；本轮未 commit |

## 附：Timeline 任务 ID 对照（主代理写入树 `tree-86281939793563e7` 后补充）

- WP1 → `wp1-db-security`；WP2 → `wp2-data-lifecycle`；WP3 → `wp3-agent-state`；WP4 → `wp4-startup-mcp`；WP5 → `wp5-ux-approval`；WP6 → `wp6-i18n-dynamic`；WP7 → `wp7-docs-hygiene`。

