# UI 设计语言 v4「工业仪表」落地规格

> 设计源：`docs/design/ui-redesign-v4.html`（NVIDIA DESIGN.md × Elements 状态语法）。
> 本文只定义**怎么把 v4 落进 Flutter**：token 映射、组件契约、文件所有权、评审与测试口径。
> 方向一句话：**只换材质层与状态语法，不动业务语义与信息架构**——颜色是信号不是墙纸；
> 蓝=正在发生，绿=完成/在线，琥珀=等你决定，红=失败/拦截；卡片没阴影，控件是方角。

---

## 1. 结论先行

| # | 决策 | 理由（设计依据） |
|---|------|------------------|
| D1 | `constants.dart` 原地换血，保留全部旧常量名 | 全仓 ~2000 处 `tc.*`/`c*` 引用零编译风险；语义名不变，值换成 v4 |
| D2 | `cBrand` 系列 = **run 蓝**（主操作/焦点/运行），新增 `accent` 系列 = NVIDIA 绿（完成/在线/品牌标记） | v4 状态语法：只有"正在走"的东西是蓝；绿是结果不是交互 |
| D3 | 6 档表面阶梯映射到 v4 的 inset/canvas/s1/s2/s3/s4 | 旧阶梯 5 档不够承载"选中行/浮层/控件底"三层，v4 用 6 档 |
| D4 | 圆角 2/2/3/4；卡片 `boxShadow: none`；仅浮层用 `shadowFloat` | v4 "仪器面板"：方角 + 线框分层，不用投影伪装层级 |
| D5 | 字体**离线打包**：Inter（UI 拉丁）+ Roboto Mono（等宽/标识符/读数），中文回落 MiSans；终端保留 JetBrainsMono 可选项 | 商用软件不能运行时联网拉 Google Fonts；OFL 可商用；MiSans 已授权 |
| D6 | 保留 `JetBrainsMono` family 注册（两处渲染测试直接加载该字体文件），lib 内统一改走 `kMonoFontFamily` | 避免为改名破坏已校准的字体度量测试；终端可继续选 JetBrainsMono |
| D7 | 新增 `lib/widgets/instrument.dart` 仪表件库，各界面只调用不重写 | 状态徽标/刻度进度条/状态栏是全局语法，必须单点维护 |
| D8 | 新增文案只走 14 语 ARB + `ui_text_index.dart`，不引入英文硬编码 | CLAUDE.md i18n 三层规则；禁止运行 `i18n_arb_merge.py` |

### 对比度校正（相对设计稿的唯一偏离，均为满足 WCAG AA）

设计稿是视觉稿，部分灰字/浅色语义色在 Flutter 契约要求的全部表面上不足 4.5:1，
落地时按"同色相压暗/提亮到刚好过线"修正，值见 §2.2 标 ★ 项：

| token | 设计稿值 | 落地值 | 说明 |
|---|---|---|---|
| 深色 t3 | `#85938F` | `#98A6A2` | 设计稿值在 s4 上仅 4.65，且与 t2 只差 0.7 阶；提亮到 s4 5.89，三档灰阶差 ≥ 1.6 |
| 深色 t4 | `#73817D` | `#84928E` | 设计稿值在 s2–s4 上 4.45/4.20/3.66 不达标；`#84928E` 在 s4 上 4.59（最暗的 inset 6.35） |
| 浅色 t4 | `#5C6A66` | `#58655F` | 设计稿值在 `--inset`(#E1E6E4) 上 4.49，差 0.01；压暗 4 点后全表面 ≥ 4.84 |
| 浅色 ok/accent | `#2F7D0A` | `#2A7308` | 设计稿值在 s4 上 4.25、inset 4.10；`#2A7308` 在 inset 上 4.68，白字对比 5.91 |
| 浅色 warn/gold | `#9A5B06` | `#945705` | 设计稿值在 inset 上 4.30；`#945705` 在 inset 上 4.59，白字对比 5.79 |
| 浅色 brand/run | `#3F7405`(稿中 accent 浅色) | `#0B5FC0` | 浅色下交互主色沿用设计稿 `--run` 蓝；绿只做状态/品牌标记 |

> 复算脚本口径同 `test/theme_surface_ladder_test.dart`（WCAG 2.x 相对亮度）。
> 任何新色入仓库前必须在注释里写明：对哪些表面、对比度多少。

---

## 2. Token 表（Dart 真值）

### 2.1 表面与线（深色 → 浅色）

| 角色 | 深色 | 浅色 | Dart 常量 |
|---|---|---|---|
| inset 终端纯底/内联代码 | `#020404` | `#E1E6E4` | `cTerminalBg`（`cTerminalOutput` 沿用为同值别名 ★） |
| canvas 窗口底 | `#070A09` | `#EDF0EE` | `cBg` |
| s1 卡片 | `#0C100F` | `#FAFBFA` | `cCard` |
| s2 悬停/数据卡 | `#121716` | `#F3F6F4` | `cCardData` |
| s3 浮层 | `#171D1C` | `#FFFFFF` | `cCardElevated` |
| s4 选中/控件底 | `#212927` | `#E5EAE8` | `cSurface` |
| 终端代码块底（浅色） | — | `#E8ECEA` | `cTerminalBgLight` ★（比 s1 沉、比 inset 亮，代码块显形） |
| 线 hair / line / hover / strong | 7% / 12% / 22% / 34% 白 | 9% / 15% / 25% / 38% 黑 | `cHairline` `cBorder` `cBorderHover` 新增 `cBorderStrong` |
| 网格 grid / gridStrong | 3% / 6.5% 白 | 5% / 10% 黑 | 新增 `cGrid` `cGridStrong` |
| LED 熄灭 / 刻度 | `#2A3532` / 22% 白 | `#B5BFBC` / 30% 黑 | 新增 `cLedOff` `cTick` |

亮度阶梯（相对亮度 L，用于测试契约）：
- 深色：inset .00109 < canvas .00282 < s1 .00483 < s2 .00799 < s3 .01145 < s4 .02056；
  差值 Δ(canvas−inset) .0017 / Δ(s1−canvas) .0020 / Δ(s2−s1) .0032 / Δ(s3−s2) .0035 / Δ(s4−s3) .0091。
  设计依据：每一档至少 ~0.0017 L（≈ 4 个 sRGB 8-bit 台阶），在低亮度区肉眼可分辨；最高两档拉到 .009 专为"选中行"。
- 浅色：inset .782 < s4 .813 < Tbg .831 < canvas .865 < s2 .915 < s1 .962 < s3 1.0。

### 2.2 文字与语义

| token | 深色 | 浅色 | 说明 |
|---|---|---|---|
| t1 主文字 | `#F2F6F4` | `#0E1312` | s4 上 13.65 / 15.41 |
| t2 正文 | `#B4C1BD` | `#36423F` | s4 上 8.01 / 8.60 |
| t3 次文字 ★ | `#98A6A2` | `#52605C` | s4 上 5.89 / 5.42 |
| t4 最弱灰 ★ | `#84928E` | `#58655F` | s4 上 4.59 / 5.02；inset 上 6.35 / 4.84 |
| brand/run | `#3A9BFF` | `#0B5FC0` | 焦点环/主操作/运行/链接；s4 上 5.18 / 5.06 |
| brandHover | `#6FB8FF` | `#0A52A6` | |
| brandPressed | `#2E7FD6` | `#084A99` | 仅作填充底（s4 上 3.63，不用于文字） |
| brandBg | `rgba(58,155,255,.11)` = `0x1C3A9BFF` | `rgba(11,95,192,.08)` = `0x140B5FC0` | 焦点底 + 运行底 |
| accent（绿） | `#76B900` | `#2A7308` | 完成/在线/品牌标记；s4 上 6.17 / 4.86 |
| accentHi | `#93D61F` | `#2F7D0A` | 终端提示符/强调；仅装饰/大号 |
| accentLo | `#5C9200` | `#1B5C04` | 仅填充/图形 |
| ok | 同 accent（`#76B900`） | `#2A7308` ★ | 语义"成功"= NVIDIA 绿 |
| warn/gold | `#F0A93A` | `#945705` ★ | 等待决定/确认/台账 |
| error | `#FF5C61` | `#B3261E` | s4 上 4.93 / 5.37 |
| onAccent（实心填充上的字） | `#071000` | `#FFFFFF` | 深色：对 run 6.75 / accent 8.04 / warn 9.64 / err 6.42；浅色：对 run 6.15 / ok 5.91 / warn 5.79 / err 6.54 |
| 语义线/洗色 | runLine 50% / okLine 55% / warnLine 40% / errLine 42%；wash 均为 11%（浅色 8–9%） | | 在 `ThemeColors` 暴露 `runLine/okLine/warnLine/errLine/*Bg` |

`ThemeColors` 新增 getter（不删旧名）：
`run`(=brand) `runHi`(=brandHover) `runPressed`(=brandPressed) `runBg`(=brandBg) `runLine`
`accent`(=ok) `accentHi` `accentLo` `accentBg` `okLine` `warnLine` `errorLine`
`borderStrong` `grid` `scrim` `inputFill`(=canvas? 见 §3.4：v4 `.fieldm` 用 canvas 底).

### 2.3 形状 / 阴影 / 动效 / 字体

- 圆角：`rXSmall=2 rSmall=2 rMedium=3 rLarge=4 rXLarge=4 rFloat=4 rCard=3 rButton=2 rInput=2 rBubble=3`；
  `rFull=999` 只留给真正的圆（状态点、头像、FAB 以外不再用于徽标/胶囊）。
- 阴影：`shadowSm/shadowMd = const []`（卡片无阴影）；`shadowLg/shadowXl = shadowFloat`
  （深 `0 28 72 rgba(0,0,0,.72)` + `0 0 0 1px rgba(0,0,0,.7)`；浅 `0 20 48 rgba(12,22,20,.18)` + `0 2 6 rgba(12,22,20,.08)`）。
  `shadowFloatDark` / `shadowFloatLight` 显式导出；`CardX` 默认 `boxShadow: null`。
- 动效：`animFast 110ms` 悬停/按压/开关/焦点；`animNormal 180ms` 面板展开/抽屉/菜单；`animSlow 300ms`
  只给"正在发生"（进度扫光 1.6s、状态点脉冲 1.4s、spinner 0.9s）；静止界面一律无动画。
- 字体：`kFontFamily='Inter'`，`kFontFallback=['MiSans']`；`kMonoFontFamily='RobotoMono'`，`kMonoFontFallback=['MiSans']`；
  `kDisplayFontFamily='Inter'`（品牌字标可用 Space Grotesk，未打包前不启用，避免额外依赖）。
  pubspec 注册 Inter(400/500/600/700)、RobotoMono(400/500/700)，同时**保留** MiSans、JetBrainsMono 注册。
  所有等宽文本改用 `fontFamily: kMonoFontFamily, fontFamilyFallback: kMonoFontFallback`（中文/符号落 MiSans）；
  数字读数一律 `FontFeature.tabularFigures()`（提供 `kTabularFigures` 常量）。
- 字号档沿用现有常量（`fHero…fMini`），不整体改尺寸（布局测试已校准）：标题类字重提到 `w700` 并加负字距
  `kTrackingTitle=-0.015`、`kTrackingDisplay=-0.025`；小标签 mono 10–11.5 + `kTrackingCaption=0.08`（大写）。

---

## 3. 组件契约（`lib/widgets/instrument.dart`）

> 所有组件只读 `ThemeColors`（不接收硬编码色），数值常量全部具名并写设计依据注释。

### 3.1 `InstrumentState` + `StatusBadge`
- 7 态：`done`(已执行/完成, ok) `running`(执行中, run) `waiting`(等待确认, warn) `blocked`(已拦截, err)
  `rolledBack`(已回滚, warn) `connected`(已连接, ok) `untested`(未测试, idle=t3)。
- `StatusBadge(state:, label?, dense)`：高 22（dense 20），圆角 2，左边框语义色 40–55%，底色 wash 11%，
  文字 11/w600 用语义色（非 onAccent），图标 12px stroke≈2；running 带 0.9s 旋转环，其余静态。
  `label` 缺省时走 `InstrumentState.defaultLabel`（`L10n.str` 现有键：`agentUiExecuting` `agentUiWaitingConfirm`
  `agentUiBlocked` `auditLogExecuted` `terminalConnected` + 新增 `ut_` 键 `已回滚/未测试`）。
- 语义：`Semantics(label: ...)`，颜色不是唯一信号（始终 图标+文字）。

### 3.2 `TickedProgressBar`
- 高 4px、圆角 0；轨道 `s3`；刻度：每 24px 一道 1px canvas 竖线（`cTick` 55% 透明）——刻度间距 24px 与
  页面 24px 网格同源。填充：运行中 `run` + 62% 宽扫光（1.6s linear，`runHi` 渐变）；完成态 100% `accent`
  且扫光停止（`RepaintBoundary` + 只在 running 时 `AnimationController`，`TickerMode` 暂停）。
- 接口：`TickedProgressBar(value: double?, state: InstrumentProgressState, height: 4)`；
  `value==null && running` = 不确定进度（扫光条）。

### 3.3 `InstrumentStatusBar`（窗口底 24px 读数条）
- 高 24，底 `inset`，上边线 1px `line`，内容 mono 10/字距 .03/tabular，t4；分隔竖线 `hairline`；
  项 `StatusBarItem(label:, value:, icon:, tone: normal|run|ok)`；`tone==run` 底色 `runBg` + 字 `run`；
  `ok` 用 5px 方点（led-off/ok）。左右 padding 4，项内 padding 0 11。窄屏（<600）溢出裁剪不换行。
- 页面挂载点：`terminal_page.dart` 根 Column 最底部（移动端放在快捷按键行之上/之下按现状键盘逻辑处理，
  仅桌面 + 平板显示；手机空间不足可 `SizedBox.shrink()`，由 `LayoutBuilder` 宽度 ≥ 720 判定）。
  内容：连接状态（dot + `SSH 已连接`/`本地 shell` + 主机地址或无）+ shell·编码（可省）+ 终端尺寸 `cols × rows`
  + Agent 进度（`Agent n / m 步`，run 态）+ 模型名 + tokens（`120.2k tok`）。

### 3.4 其它共享材质（在 `instrument.dart` 或 `theme.dart` 落地）
- `InstrumentScrim`：`repeating-linear-gradient(0deg, transparent 0 3px, rgba(0,0,0,.14) 3px 4px)` + `--scrim`
  叠层（用 `CustomPainter` 画 1px 横纹 + 底色）；`soft` 变体用于抽屉侧蒙层。深浅主题用 `tc.scrim`。
- `GridBackground`：`CustomPainter` 24px 细网格（`cGrid`），页面底 `GridBackground(child: ...)`；
  窗口底可在 `terminal_page` 主体加 48px 更淡网格（`cGrid` 50%）；只给大面积底，不给卡片内。
- `InstrumentField`：输入框材质 = canvas 底、1px line、圆角 2、高 32（桌面）/40（移动）；聚焦边框 `run` + 1px
  外环（`0 0 0 1px runLine`）；错误边框 `error`。`InputDecorationTheme` 同步该口径（`fillColor: tc` 走主题常量）。
- `InstrumentSwitch`：32×18 方角 2，轨道 s3，滑块 12×12 圆角 1 t4；on：轨 `accent`、滑块 `onAccent`（深色深墨/浅色白）。
  通过 `switchTheme` 一次性覆盖 Material `Switch`，组件内不再手改。
- `InstrumentSegmented`：外框 canvas 底 1px line 圆角 2 padding 2；项高 22 圆角 1 mono 11；选中 s4 + t1。

---

## 4. 工作包与文件所有权（并行 agent 不交叉）

| WP | 范围 | 文件 |
|----|------|------|
| WP0 基础层（先落地） | token/主题/字体/仪表件/测试契约 | `lib/core/constants.dart` `theme.dart` `theme_colors.dart` `terminal_themes.dart` `lib/widgets/glass_card.dart` `lib/widgets/instrument.dart` `pubspec.yaml` `lib/main.dart` `test/theme_surface_ladder_test.dart` `test/terminal_themes_test.dart` `lib/core/ui_text_index.dart` + 14 个 ARB |
| WP1 终端工作区 | 顶栏/标签/窗口状态栏/右键菜单/终端外观 | `lib/pages/terminal_page.dart` `lib/widgets/tab_item_widget.dart` `lib/widgets/terminal_context_menu.dart` `lib/widgets/terminal_view.dart` `lib/widgets/terminal_appearance_panel.dart` `lib/widgets/command_history_panel.dart` `lib/widgets/reconnecting_banner.dart` `lib/widgets/interrupted_turn_banner.dart` |
| WP2 AI 面板与结论卡 | 证据行/结论卡/进度/输入框/空态 | `lib/widgets/operation_sheet.dart` `ai_prompt_input.dart` `agent_command_block.dart` `agent_event_cards.dart` `agent_process_timeline.dart` `plan_panel.dart` `agent_ask_card.dart` `agent_goal_banner.dart` `agent_thinking_blocks.dart` `message_bubble.dart` `ai_empty_state.dart` `ai_bottom_stack.dart` `ai_fox_avatar.dart` `model_picker_panel.dart` `permission_mode_selector.dart` `collapsible_message_text.dart` `memory_candidate_card.dart` `empty_state.dart` |
| WP3 浮层与抽屉 | 命令面板/抽屉/各类弹窗/表单 | `lib/widgets/command_palette.dart` `nav_drawer.dart` `agent_log_dialog.dart` `session_history_dialog.dart` `output_viewer_sheet.dart` `ssh_*.dart` `port_forward_dialog.dart` `local_dir_auth_dialog.dart` `drawer_editors.dart` `endpoint_editor_form.dart` `inline_form.dart` `rule_editor_form.dart` `mcp_server_editor_form.dart` `keybinding_editor.dart` `color_picker_row.dart` `settings_row_card.dart` `settings_search_field.dart` `settings_extras.dart` `logo_widget.dart` `provider_logo.dart` |
| WP4 页面：台账/审计/设置 | 一级页 | `lib/pages/change_records_page.dart` `audit_log_page.dart` `settings_page.dart` `settings_inline_panel.dart` `agent_settings_page.dart` `ai_models_page.dart` `mcp_settings_page.dart` `knowledge_rules_page.dart` `snippets_page.dart` `managed_jobs_page.dart` `notification_settings_page.dart` `host_memory_page.dart` `host_profiles_page.dart` |
| WP5 主机/手册/SFTP/监控 | 剩余页与面板 | `lib/pages/host_list_page.dart` `host_edit_page.dart` `runbooks_page.dart` `runbook_schedules_page.dart` `sftp_page.dart` `chat_page.dart` `database_startup_failure_page.dart` `lib/widgets/host_card.dart` `host_drafts_panel.dart` `host_drafts_badge_button.dart` `host_memory_panel.dart` `host_result_matrix.dart` `smart_table.dart` `runbook_drafts_panel.dart` `runbook_icon.dart` `sftp_panel.dart` `sftp_file_row.dart` `server_monitor_panel.dart` `monitor_detail_view.dart` `lib/utils/confirm_dialog.dart` `lib/core/app_toast.dart` |

**并行 agent 硬规则**
1. 只改自己 WP 拥有的文件；不改 `lib/core/*`、`instrument.dart`、`glass_card.dart`、测试、`*.arb`、生成文件。
   需要新 token/共享件 → 在报告里写明"请求 WP0 追加 X"，不要自己造。
2. 先读 `docs/design/ui-redesign-v4.html` 对应界面（§屏幕 01–09）与本文 §2–§3，再改。
3. 禁止新增硬编码色值/圆角/时长；一切走 `constants.dart` / `ThemeColors` / `instrument.dart`。
   必须出现的数值（尺寸/间距/字体）须写成具名常量并附一行设计依据注释。
4. 文案：已有 `l10n.*` / `UiText.t` / 既有 `ut_` 键优先；不得新增英文或中文硬编码；不得运行 `i18n_arb_merge.py`。
5. 高频/长列表保持现有局部订阅与 `const` 结构，不引入整页重建；动画 widget 必须 `TickerMode` 兼容
   （`AnimationController` 随 `SingleTickerProviderStateMixin` 释放）。
6. 移动端触控目标（≥40dp）与现有测试口径不得回退（顶栏 42、桌面顶栏按钮 32×32、移动 40）。
7. 完成后：`flutter analyze --no-pub` 只对改动文件零 error；自查 diff（贴出要点），不跑测试。

---

## 5. 各 WP 的 v4 要点（验收口径）

- **WP1**：顶栏 42 高 canvas 底 + 下边线 line；标签 mono 11.5，选中态 s1 底 + 左右 line + 底部 2px run 指示条
  （`AnimatedContainer`，110ms）；运行中标签的连接点用 run 旋转环，已连接绿点 ok，失败红点 error；`+` 34 宽。
  窗口底 24px `InstrumentStatusBar`（§3.3）；页面底叠 24/48 网格。右键菜单 s3 底 r4 line-strong `shadowFloat`。
  终端提示符/光标用 accentHi（默认配色已在 WP0 换）。
- **WP2**：证据行（命令块）：左侧 2px 状态槽（运行 run / 等待 warn / 完成透明）+ 运行/等待行左侧 wash 渐变；
  命令前 `$` 提示符（mono t4 55%）；头部高 30 mono 11.5；状态用 `StatusBadge` 或同语法内联图标；
  结论卡：s1 底 1px line r3 无阴影 + 顶部 kicker（mono 10 大写 0.09em accent）+ 标题 15/700；
  KPI 三格 `s1` 内 `canvas` 底 hairline 分隔；等待确认条：warn 边框 36% + warn wash；进度条用 `TickedProgressBar`；
  输入框：s1 底 1px line r3 无阴影、聚焦 run 边 + 1px runLine 环；发送键 30×30 r2 run 底 onAccent，停止态 s2 + 9×9 error 方块；
  用户消息改为左侧粗刻度条 + 等宽 `YOU` 标签 + 正文（不再整块品牌色气泡）；AI 事件区 24px 网格底；
  AgentMetricsBar 保留行高不变量（`bottom_stack_budget_test`）。
- **WP3**：弹层统一 `InstrumentScrim` 蒙层（66% + 扫描线）；modal s1 r4 line-strong `shadowFloat`，按钮区上 hairline；
  diff 预览 del=errWash+err / add=accentWash+accent、行号 t4 宽 22 mono 11.5/1.7；
  命令面板 s3 r4 顶距 60、输入 46 高、分组标题 mono 10 大写 0.09em t4、选中项 s4 + 图标 accent、光标 2px run；
  抽屉 s1 底 左边线 line-strong 无阴影（顶 42）；列表行选中 `s2` + 左内嵌 2px run；设置字段用 `InstrumentField` 口径；
  开关走 `switchTheme`；所有 `rFull` 徽标签名改 `rXSmall`；卡片阴影去掉。
- **WP4**：一级页底色 canvas + 网格；表头 mono 10 大写 0.09em t4 + s2 底 + 下边线 line；行 12.5、hover s1、时间 mono 11 t3 tabular；
  状态徽标用 `StatusBadge` / 圆点+文字；分节标题 19/700/(-0.03em)；搜索框 34 高 r2 canvas 底。
- **WP5**：主机列表卡：s1 r3 line 无阴影，选中行 s2 + 左 2px run；添加占位虚线框；
  运维手册：分类图标 + 参数数/调度徽标方角；SFTP 行保持既有列宽契约（`sftp_row_layout_test`），
  文件大小/时间 mono 11 tabular t3；监控面板：读数 mono tabular，图表配色按语义（CPU run、内存 accent、流量 t3）；
  数据库启动失败页用 token 化（去掉硬编码 `#9A4B2` 等）；确认弹窗用统一蒙层与按钮顺序。

---

## 6. 评审与验证流程（用户口径：先 review + 看界面，最后才全量测试）

1. **每步完成**：`git diff --stat` + 读 diff；检查清单：token 违规（硬编码 hex/魔法数）、i18n 违规、状态语义错位
   （蓝只给运行/主操作、绿只给完成/在线、琥珀只给等待决定、红只给失败/拦截）、阴影/圆角越级、动画泄漏。
2. **界面查看**：`tool/ui_preview_harness` 临时 widget 截图（真实字体，不提交）覆盖 9 个 v4 界面等价场景；
   浅色/深色各一轮；对照 `docs/design/ui-redesign-v4.html` 检查层级与可读性。
3. **最终全量测试（精简组合）**：
   - 先 `flutter gen-l10n` → `flutter analyze --no-pub`（0 error，info ≤ 基线）→ `python3 tools/check_terminal_writes.py`。
   - `flutter test --no-pub --concurrency=4` 一次跑完（Flutter 测试文件间天然并行；跳过 env-gated 的
     `docker_e2e_test.dart` / `local_llm_e2e_test.dart`：无凭据必 skip）。
   - 并发分组：把纯 Dart 契约测试（i18n/ui_text/tool_contract/react_parse/knowledge_rules/theme/focus/sftp/operation_sheet）
     与 widget 渲染测试分两批顺序执行，避免同一台机器上 4 路渲染测试互相抢时导致计时类测试抖动。
   - 精简：不重复跑单文件；渲染类逐像素测试只保留现有契约；不新增"为测试而测试"的用例。

---

## 7. 风险与回滚

- 主题常量全部是 `const` 值替换：`git revert` 单文件即可回退材质层。
- 6 档表面重排会让部分旧页面出现"层级贴近"的观感差异 → 由各 WP 在各自区域内用 `tc.surface/tc.cardElevated`
  重新分配 hover/selected 层级；WP0 不改业务布局。
- 字体替换影响文本宽度（Inter 比 MiSans 拉丁更宽、Roboto Mono≈JetBrains Mono 0.6em）：会触发截断的地方
  在 UI 查看时逐一修正；已校准的 SFTP 列宽（0.6em）不受影响。
