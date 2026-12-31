# UI / UX 优化设计开发文档（可读性 · 密度 · 触达 · 一致性）

- 日期：2026-12-22
- 状态：**设计稿，未实施**
- 范围：`ai_terminal/lib/` 的界面层（主题 token、`pages/`、`widgets/`、导航与设置入口、`l10n/` 三层 i18n）；不改数据模型、不改引擎、不改公开路由表
- 关联文档：
  - [agent-panel-bottom-stack-alignment-design.md](./agent-panel-bottom-stack-alignment-design.md)（底部栈顺序 清单 → 目标 → 输入 → 指标）
  - [change-ledger-optimization-design.md](./change-ledger-optimization-design.md)（变更台账的筛选/分页/回滚状态口径）
  - [agent-operation-sheet-design.md](./agent-operation-sheet-design.md)（操作单与事件卡的层级约定）
  - [three-god-files-deep-dive.md](./three-god-files-deep-dive.md)（`terminal_page.dart` 热点文件治理，本文不移动任何业务逻辑）
  - [ui-color-style-proposal-v3.html](./ui-color-style-proposal-v3.html)（配色方案原始稿）

> 行号是 2026-12-22 的快照（`terminal_page.dart` 9,097 行、`agent_engine.dart` 7,058 行仍在增长），定位以**符号名**为准。文中「对比度」均为 WCAG 2.x 相对亮度公式计算结果，可用附录 D 的脚本复算。

---

## 0. 结论先行

整体判断：**底子是好的**——颜色全部走 `core/constants.dart` 的 token，深/浅两套表面阶梯与对比度有测试守护（[theme_surface_ladder_test.dart](../ai_terminal/test/theme_surface_ladder_test.dart)），动效克制（`AiFoxAvatar` 进场眨 3 次即停、`AgentMetricsBar` 右下角注释写明不接受高度跳动、`RepaintBoundary` 逐项隔离），AI 回答里的表格走了自带的 `SmartMarkdownTable`（按内容量列宽 + 横向滚动，唯一读了 `MediaQuery.textScalerOf` 的地方）。真正的问题集中在**一组被刻意压小的字号**、**一个被横向滚动藏起来的指标条**、**手机竖屏底栏的层叠预算**，以及**几处「入口多而出口少」的页面**。

八个工作包，按优先级：

| 优先级 | 工作包 | 一句话 | 性质 |
|---|---|---|---|
| **P0** | WP1 正文可读性（AI 回答 10px → 13px） | `fAgentBody = 10.0` 是全局最小字号档，AI 正文比它引用的命令（`fMono 13`）还小 3 档；顺带修深色 `textMuted/textSub` 在 `cSurface` 上 < 4.5:1 | token 变更，波及 3 处 |
| **P0** | WP2 底部栈层叠预算（手机优先） | 竖屏聊天视口实测仅 140–220px，底栏 8 层「常驻项」没有总量约束；给每层定规则：常驻 / 可折叠 / 互斥 | 布局规则 + 局部改造 |
| **P1** | WP3 指标条窄面板不可见 | `AgentMetricsBar` 选横向滚动来保高度恒定，于是 320 默认宽度下「缓存命中 / 占用环」被裁到可视区外且没有滚动提示 | 局部改造，保持高度恒定 |
| **P1** | WP4 空态可行动化 | `_buildAiEmptyState` 只有一句话，没有可点的示例；主机列表 FAB 是一个「提示弹窗」而不是「添加主机」，且文案描述的右下角 AI 按钮已不存在 | 交互层 |
| **P1** | WP5 触控目标与键盘焦点 | `_clickable`/`GestureDetector` 99 处 vs `InkWell` 32 处，`overlayColor` 6 处透明 → 键盘 Tab 看不到焦点；32/30/26px 按钮低于 44pt 触控建议 | 分期迁移，不做全量替换 |
| **P2** | WP6 SFTP 行信息截断 | 修改时间列固定 76px 放 16 字符等宽串，必然截断；文件行 30px 高、头按钮 26×26 | 局部改造 |
| **P2** | WP7 抽屉分区标签与设置搜索 | `_tab` 同时用底色+边框+文字色+字重四重强调；设置搜索索引 `kSettingsSearchIndex` 手写软约束，整页 `/settings/*` 没有搜索 | 局部改造 + 数据驱动 |
| **P3** | WP8 视觉一致性与清理 | 工作流 emoji 图标 → Material 图标（保留旧值映射）；`TabBarWidget` 无人引用；`color_picker_row` 硬编码 `cBg`；`settings_inline_panel.dart` 的 `heavy` 注释与调用点相反 | 清理 |

两条贯穿原则：

1. **先改 token / 规则，再改组件。** 字号、对比度、触控尺寸是「一处定义、处处生效」的东西；单页打补丁会把同一问题留在别处。
2. **不破坏既有测试契约。** 本文每个工作包都列出它触碰到的测试断言，并给出「保持契约」的写法（例如 `change_records_page_test.dart` 用 `find.byType(Card)` 定位记录卡、`drawer_layers_test.dart` 要求五个分区标签文字仍在同一条顶栏上且 360 宽不溢出）。

---

## 1. 现状事实（二次确认）

> 以下每条都对应读过代码的位置；符号名可 grep。

### F1. 字号阶梯：`fAgentBody = 10.0` 是最小一档，比 `fMicro = 11.0` 还小

[constants.dart:220-235](../ai_terminal/lib/core/constants.dart#L220-L235)：

```dart
const double fTitle = 16.0;
const double fBody = 13.0;
const double fSmall = 12.0;
const double fMono = 13.0;
const double fMicro = 11.0;
// Agent 正文（Markdown 回答主体）专用字号：比过程证据再小一档，
// 避免大段正文反过来压过命令/结果这些真正要读的内容。
const double fAgentBody = 10.0;
/// 最小文字：徽标、调色板标签。低于 10 在 Windows 上会糊。
const double fMini = 10.0;
```

消费点只有两处（外加一个构造函数默认值）：

| 位置 | 用途 |
|---|---|
| [terminal_page.dart:5725](../ai_terminal/lib/pages/terminal_page.dart#L5725) `_buildMarkdownText` → `MarkdownStyleSheet.p` | 正文 `fontSize: fAgentBody, fontWeight: FontWeight.w500` |
| [terminal_page.dart:5747](../ai_terminal/lib/pages/terminal_page.dart#L5747) `listBullet` | 列表符号 `fontSize: fAgentBody` |
| [smart_table.dart:134](../ai_terminal/lib/widgets/smart_table.dart#L134) `SmartMarkdownTable({this.fontSize = fAgentBody})` | 回答内表格单元格 |

注意 `_buildStreamingMarkdown`（L5791）内部对非代码段**再次调用 `_buildMarkdownText`**，所以改一处即流式与历史两条路径同时生效；`_CachedMarkdownText`（L9029）缓存的是 widget，TTL 随重建，无跨主题残留问题。

同一份回答里，正文 10px、引用命令的 `code` 是 `fMono 13px`（L5738-5743）、`h2` 是 `fSubtitle 14px`、`h3` 是 `fBody 13px`——**段落比它自己的小标题大，比代码小**，层级是倒置的。中文 10px 在 MiSans 下每字约 10px 宽，一屏 320 面板一行仅 ~28 字，长回答的扫读成本很高。

全库 `fontSize: fMicro` 出现 447 次、`fMini` 6 次、`fAgentBody` 2 次——小字号体系本身是有意的密度选择（过程证据、徽标、时间戳），问题只在**正文**被放进了这个体系。

### F2. 深色主题：`textMuted` / `textSub` 在 `cSurface`、`cCardData` 上低于 4.5:1

当前值全部来自 `constants.dart`，对比度复算结果（附录 C）：

| 前景 \ 背景 | cBg | cCard | cCardElevated | cSurface | cCardData |
|---|---|---|---|---|---|
| cTextMain | 17.61 | 16.32 | 14.75 | 12.63 | 13.23 |
| cTextBody | 10.39 | 9.63 | 8.70 | 7.45 | 7.81 |
| **cTextSub** | 5.76 | 5.34 | 4.83 | **4.13** | **4.33** |
| **cTextMuted** | 4.97 | 4.60 | 4.16 | **3.56** | **3.73** |
| cBrand | 9.63 | 8.93 | 8.07 | 6.91 | 7.24 |
| cGold | 9.80 | 9.08 | 8.21 | 7.03 | 7.36 |
| cStatusOk / Warn / Error | 10.72 / 8.87 / 7.42 | 9.93 / 8.22 / 6.87 | 8.98 / 7.43 / 6.21 | 7.69 / 6.36 / 5.32 | 8.05 / 6.66 / 5.57 |

现有测试的暗色契约是**宽松的**（[theme_surface_ladder_test.dart:55-70](../ai_terminal/test/theme_surface_ladder_test.dart#L55-L70)）：`cTextMuted` 在 `cCard`/`cCardElevated` 上只要 ≥ 4.0，`cTextSub` 在 `cCardElevated` 上 ≥ 4.5；没有对 `cSurface` 的断言。而 `cSurface` 正是**抽屉分区标签未选中态、卡片 hover 态、`AgentGoalBanner`（L14+ 底色 `tc.surface`）、SFTP 头部按钮、`TextButton` hover** 的底色——也就是说 `cTextMuted`/`cTextSub` 的小字（11px）在这些底上全部低于 WCAG AA 的 4.5:1。浅色主题则已由测试全量锁死 ≥ 4.5:1（[theme_surface_ladder_test.dart:100-125](../ai_terminal/test/theme_surface_ladder_test.dart#L100-L125)），本次不动浅色。

> 浅色主题**没有一张实机截图**（`docs/screenshots/` 12 张全为 dark-en），数值有测试保证，视觉走查列为 WP1 的验收项之一。

### F3. 底部栈：层多，且每层各自「常驻」的理由都成立

[terminal_page.dart:6845](../ai_terminal/lib/pages/terminal_page.dart#L6845) `_buildBottomBar` 的 `Column` 子项顺序：

| 序 | 层 | 出现条件 | 高度量级 |
|---|---|---|---|
| 1 | `_buildPinnedConfirmBar`（L6752） | 有等待确认命令 | ~40–60 |
| 2 | `ReconnectingBanner`（L6904） | 重连中 | ~28 |
| 3 | `MemoryCandidateCard`（L6914） | 有记忆候选 | ~60+ |
| 4 | `LiveOperationBar`（L6941） | 任务运行/暂停/等确认 | ~44–90（窄时折行） |
| 5 | `PlanPanel(maxHeight: 168)`（L6956） | `_planPinnedActive` 且计划非空 | 最高 168 |
| 6 | `AgentGoalBanner`（L6968） | 目标存在 | ~36–48 |
| 7 | 工具栏 Row（L6992，桌面 only）+ 模式胶囊 | 桌面 / 手机编排态 | 30 / 30 |
| 8 | `AIPromptInput`（L7144） | 恒在 | minLines 1 → ~60–110（v4 间距统一后改单行起步） |
| 9 | `AgentMetricsBar`（L7197） | `currentTask != null` | ~28 |

代码注释已经记录过一次真实事故（L6889-6894）：

```dart
// 卡片里的 Run/Cancel 是风险面板的最后一个子节点，而竖屏手机聊天视口
// 只有 140-220px（真机实测 [0,1043][1080,1923] 的面板里视口仅到 y=1299），
// 按钮排在折线以下就点不到——高危命令在手机上只能被拒绝或等 10 分钟超时
```

也就是说：在手机上「1+4+5+6+8+9」任意三项同时在场，聊天视口就归零。目前是靠「单项各自钉底」补丁（确认条、贴底清单）解决的，**没有一条「同时在场的常驻层总量」规则**。各层都写了对的理由（确认条：永远可见；清单：我现在在哪；目标：暂停/编辑入口；指标：数字不随任务消失），但它们是分别设计的。

### F4. `AgentMetricsBar` 用横向滚动保高度，代价是内容被裁

[operation_sheet.dart:1346-1356](../ai_terminal/lib/widgets/operation_sheet.dart#L1346-L1356)：

```dart
// 贴窗口底边的细条：单行横向滚动，不做带边框的卡片、也不折行。
// Wrap 在窄面板会把最后两项甩到第二行，指标条高度随之跳动；改成 Row +
// 横向滚动后高度恒定，超出部分可横向拖看，窄面板也不会 RenderFlex overflow。
return Padding(
  padding: const EdgeInsets.only(top: 6),
  child: SingleChildScrollView(
    scrollDirection: Axis.horizontal,
```

面板默认宽 320（`_kAiPanelDefaultWidth = 320` L254），最小可拖到 240（L2379 `.clamp(240.0, panelExtent * _maxPanelRatio)`）。`buildMetricItems`（L1203–1295）正常有 7 项：状态 + 轮/步 + tok/s + token 总量 + 缓存命中 + 上下文占用环（`ConstrainedBox maxWidth: 92`）+ 终态用时。在 320 宽下后 2–3 项在可视区外，且**没有滚动条也没有暗示**——用户不知道右边还有东西。测试 [operation_sheet_widget_test.dart:1093](../ai_terminal/test/operation_sheet_widget_test.dart#L1093) 的标题是「底边条在窄面板下**折行**不溢出」，断言只看 `takeException() == null` + 三项文本存在（在 220px 宽时 `find.textContaining` 能命中树里的节点，即使它们在屏幕外）——测试文案与实现已经不一致，但断言仍绿。

### F5. 空态与「入口」质量

- **AI 空态**（[terminal_page.dart:4190](../ai_terminal/lib/pages/terminal_page.dart#L4190) `_buildAiEmptyState`）：40px 狐狸头像 + 标题「让 Agent 在这台主机上干活」+ 一行 fMicro 说明。没有 `/` 命令提示，没有示例任务，没有「当前在哪台主机」的确认。注释说明它用 `LayoutBuilder` + `SingleChildScrollView` 防止 80px 上下分屏溢出——加内容时要沿用这个约束。
- **主机列表 FAB**（[host_list_page.dart:201-207](../ai_terminal/lib/pages/host_list_page.dart#L201-L207)）：`FloatingActionButton(onPressed: () => _showTipDialog(context), child: Icon(Icons.smart_toy))`——屏幕上最显眼的动作按钮打开的是一个四步文字提示框；而真正的「添加主机」在 AppBar 右上角 `Icons.add`。提示文案 `hostListAITipStep2`（`lib/l10n/app_zh.arb:265`）写着「连接成功后，右下角会出现 AI 按钮」，但**当前终端页没有右下角 AI 按钮**（`Icons.smart_toy` 全库只剩这一个 FAB 引用），AI 面板开关在顶栏 `_buildTopBarActions`（L2797）/ 手机 ⋯ 菜单里。这是一段过期文案 + 一个误导性的主按钮。
- **入口重复**：变更台账可经 ⋯ 菜单（`page:/change-records`）、命令面板 `page(UiText.t('变更记录','Change records'), '/change-records', ...)`（L7868）、抽屉「审计」分区展开项、路由 `/change-records` 进入；设置可经 ⋯ 菜单、抽屉「设置」分区、`/settings/<id>` 独立页进入。抽屉与独立页共用组件（`settings_page.dart` 文档注释），一致性有 [settings_drawer_parity_test.dart](../ai_terminal/test/settings_drawer_parity_test.dart) 守——**重复本身不算缺陷**，缺陷是：设置搜索只在抽屉里有（`settings_page.dart` 无搜索框，grep `search` 零命中），而独立页 `/settings/*` 是桌面端 `Ctrl+,`/命令面板进入的路径。

### F6. 触达与焦点

- [terminal_page.dart:189-197](../ai_terminal/lib/pages/terminal_page.dart#L189-L197) `_clickable`：`MouseRegion(cursor: click) + GestureDetector(behavior: opaque)`。`GestureDetector` 不参与焦点遍历、无 ripple、无 `Semantics(button: true)`。全库 `pages/ + widgets/` 中 `GestureDetector(` 99 处、`InkWell(` 32 处；`Semantics(` 仅 1 处（`server_monitor_panel.dart:415`）。
- [theme.dart:108,132,172,370,395,435](../ai_terminal/lib/core/theme.dart#L108) `overlayColor: WidgetStateProperty.all(Colors.transparent)` 共 6 处（elevated/filled/iconButton 深+浅），且自定义按钮（`_buildTopAct` L3290、`_buildToolbarIconButton` L7209、`_headerActButton` sftp_panel L926、`_IconBox30` nav_drawer L1750+）都只处理 hover/active，**没有任何 `WidgetState.focused` / 焦点环**。键盘用户按 Tab 时看不到焦点在哪。
- 尺寸：顶栏控件 `width: 32, height: 32`（`_buildTopAct` L3306-3307，注释「控件统一 32px 见方」）；工具栏按钮 30×30（L7221-7222）；抽屉 `_IconBox30` 30×30；SFTP 头按钮 26×26（L928-930 注释「设计稿 .sftp-act：26×26」）；设置行 header `minHeight: 44`（`settings_row_card.dart:118`，唯一达标的一类）。桌面鼠标没问题；`_isMobile`（L418 `Platform.isAndroid || Platform.isIOS`）下这些 26–32px 目标放在手机触屏上偏小（Material 建议 48dp，iOS HIG 44pt；业内下限 36–40）。
- `MediaQuery.textScalerOf` 仅 `smart_table.dart:155` 读取；`main.dart:281-290` 的 `builder` 只更新 `L10n.setup`，**没有系统字号缩放上限**——系统调到 200% 时，所有 `fMicro 11` 的固定高度行（`height: 26/30/32/34/38/42`）会直接溢出。

### F7. SFTP 行：时间列必截断

[sftp_panel.dart:1184-1268](../ai_terminal/lib/widgets/sftp_panel.dart#L1184) `_buildFileItem`：`Row` 内 名称 `Expanded(fMicro ellipsis)`、大小 `SizedBox(width: 58)`、时间 `SizedBox(width: 76)` 等宽 `fMicro`。时间串来自 [sftp_service.dart:58-64](../ai_terminal/lib/services/sftp_service.dart#L58-L64)：

```dart
String get displayModifiedTime {
  if (modifiedTime == null) return '--';
  final d = modifiedTime!;
  return '${d.year}-${d.month...}-${d.day...} ${d.hour...}:${d.minute...}';
}
```

固定 16 字符 `YYYY-MM-DD HH:MM`，JetBrainsMono 11px 下 16 字节约 106px > 76px，**每条文件的时间都被省略号截成 `2026-12-2…`**。`displayModifiedTime` 全库只有这一处消费（grep 确认），所以可以放心改语义。工具栏高 34（L791），5 个 `_headerActButton` + 排序按钮挤在一行。

### F8. 抽屉分区标签：四重强调；设置搜索是手写软约束

- [nav_drawer.dart:625-649](../ai_terminal/lib/widgets/nav_drawer.dart#L625-L649) `_tab`：选中态同时用 `color: tc.brandBg`、`border: tc.brand`、`color: tc.brand`、`fontWeight: w500`（未选中 `tc.surface` + `tc.border` + `tc.textSub` + `w400`），且是 `GestureDetector` 不是 `InkWell`，`Container(height: 32)`。同一段代码的上一代注释（`_buildTopAct` L3311-3314）自己写过「亮底 + 亮边 + 亮图标三重强调，廉价且抢标签区」。
- [nav_drawer.dart:132](../ai_terminal/lib/widgets/nav_drawer.dart#L132) `kSettingsSearchIndex`：`Map<String, List<String>>` 手写每组关键词，注释自认「软约束，不会被编译器发现」。匹配在 `_settingsGroupMatches`（L1213-1222）：`haystack = title + titleEn + id + keywords` 小写 `contains`。`kSettingsEntries` 在 [settings_catalog.dart:185-221](../ai_terminal/lib/core/settings_catalog.dart#L185-L221) 只有 id/title/titleEn/route 四字段。
- 抽屉宽度规则（`drawer_width_test.dart`）：<640 全宽；桌面 `min(720, 62% 窗宽)`（L527-528）。`drawer_layers_test.dart:61-75` 断言 `NavDrawer.shortTitles[s]` 文本各自恰好出现一次、点「审计」后标题变「审计日志」且「设置」标签仍在——**改样式不能删文字标签、不能换成纯图标**。

### F9. 工作流图标是 emoji

[runbooks_page.dart:20-56](../ai_terminal/lib/pages/runbooks_page.dart#L20-L56) `_kEmojiIcons`（15 个）+ `_kCategoryEmoji`（6 类）；列表行 L320 `Text(rb.icon.isEmpty ? '📋' : rb.icon, fontSize: 20)`；选择器 L990-1005 网格 36×36；分类下拉 L1115 把 emoji 拼进文案；抽屉 [nav_drawer.dart:935](../ai_terminal/lib/widgets/nav_drawer.dart#L935) `${rb.icon} ${rb.name}`。12 个内置工作流（`core/builtin_runbooks.dart`）与测试（`runbook_scheduler_test.dart:105`、`host_tools_integration_test.dart:163`）里存的是 emoji 字符串。不同平台 emoji 字体不同（Apple Color Emoji vs Segoe UI Emoji vs Noto），在深色 MiSans 界面里是唯一的「彩色异质」元素，也是唯一不能跟着 `fontFamily`/`tc` 着色的一类图标。

### F10. 其余可清理事实

- [widgets/tab_bar_widget.dart](../ai_terminal/lib/widgets/tab_bar_widget.dart) `TabBarWidget`（用 `hTabBar = 36`）**全库无引用**（grep `tab_bar_widget` 与 `TabBarWidget` 仅自身）。
- [color_picker_row.dart:59](../ai_terminal/lib/widgets/color_picker_row.dart#L59) 选中勾用字面量 `cBg`（只此一处页面级硬编码深色，另 3 个文件是启动失败页/狐狸头像/终端命中色，均合理）。
- [settings_inline_panel.dart:62-64](../ai_terminal/lib/widgets/settings_inline_panel.dart#L62-L64) 注释：「整页设置传 true；320 宽的抽屉传 false，否则要滚三屏才到底」——实际两处调用都是 `heavy: true`（[nav_drawer.dart:1168](../ai_terminal/lib/widgets/nav_drawer.dart#L1168)、[settings_page.dart:71](../ai_terminal/lib/pages/settings_page.dart#L71)）。注释过期。
- `AgentGoalBanner`（`agent_goal_banner.dart:14+`）底色 `tc.surface`，标题 fMicro 11 `textBody`（7.45:1 没问题），但若未来把说明改成 `textMuted` 就落入 F2 的坑。
- 变更台账 `_buildRecordCard`（[change_records_page.dart:2178](../ai_terminal/lib/pages/change_records_page.dart#L2178)）：每条记录是 `Card` + `padding pCompact` + 头部行（图标 14 + 类型徽标 + 回滚状态徽标 + 等宽时间 + 成败徽标）。一屏约 6–7 条；总览/明细两层，明细列表 `padding: pStandard`，内容 `maxWidth 960`（L856）。密度可接受，但「只有卡片一种密度」在 100 条/页（`_pageSize = 100`）的浏览任务里偏高。

---

## 2. 设计原则与边界

1. **不改信息架构。** 路由、抽屉五分区、设置八组顺序（`settings_search_test.dart:122` 断言组序「终端 → AI → Agent → 安全 → MCP → 联网 → 规范 → 通知」）都不动。入口收敛只在「同一个入口里摆什么」的层面做（如 F5 的 FAB）。
2. **Token 先行。** 能通过改 `constants.dart` / `theme_colors.dart` / `theme.dart` 解决的，不写进组件。对比度变更必须同时更新 `theme_surface_ladder_test.dart` 的断言（把暗色契约从「≥4.0 on card/elevated」提升到「≥4.5 on 全部排列」，与浅色契约对齐）。
3. **高度恒定是底栏的硬约束。** `AgentMetricsBar` 的历史注释（F4）和测试标题（「折行不溢出」）都表明：宁可横向滚动也不能让底栏高度随内容跳动。WP3 的解法必须**保持高度恒定**且 **320 宽下关键项无需滚动即可见**，不是简单地改回 `Wrap`。
4. **i18n 三层各走各的。**
   - Widget 内字符串 → `AppLocalizations`（14 个 ARB：`app_{zh,en,ar,de,es,fr,hi,it,ja,ko,pt,ru,th,vi}.arb`，模板 `app_zh.arb`），`flutter gen-l10n` 生成。
   - 非 Widget（服务/模型/工具）→ `L10n.str.ut_xxxxxxxxxx(...)`（`core/l10n_holder.dart`），key 来自 `ui_text_index.dart`。
   - 页面/组件里的 `UiText.t(zh, en)` → 必须在 `lib/core/ui_text_index.dart` 的 `kUiTextIndex` 与 `kUiTextPairToKey` **同时**加 `(zh, en)` → key 与 14 语言译文。
   - **绝对不运行 `tools/i18n_arb_merge.py`**（CLAUDE.md 硬规则：它先删全部 `ut_*` 再按自己的扫描重建，会删掉只经 `L10n.str.ut_*` 可达的 ~234 个 key）。新 key 手工增量加入。
   - Key 规则：`ut_` + `sha1(zh + "\x1f" + en)[:10]`。本文提议的全部新 key 已按此算好并列在附录 B（已确认库内不存在）。
   - 测试 [ui_text_index_test.dart](../ai_terminal/test/ui_text_index_test.dart) 要求 `kUiTextIndex.length == kUiTextPairToKey.length` 且每条 14 语非空——漏一个语言会直接红。
5. **AGENTS.md R1–R9 的适用面。** 本文全部是展示层改动，不碰 `TerminationGuard`、不碰 `scopeId` 归属、不碰 `ToolArgs`；但 WP2/WP4 在 `terminal_page.dart` 内新增的 `setState` 与状态必须按 tab 维度存（`_tabAiInputText[tabId]` 已有先例，L220），不得读写「当前活跃 tab」替代传入的 `tab`（R3）。`tools/check_terminal_writes.py` 不受影响，但仍作为回归门执行。
6. **测试契约不动。** 逐条列在 §5。若某条契约确实要改（如 WP7 标签样式），先写「旧断言为何过时、新断言测什么」。

---

## 3. 工作包详细设计

每个工作包：**问题 → 目标 → 方案（文件/符号/改动）→ 验收 → 测试 → 风险**。

---

### WP1（P0）正文可读性 + 深色次级文字对比度

**问题**：F1、F2。

**目标**
1. AI 回答正文在默认 320 宽面板上恢复到可长时间阅读的字号，并恢复字重层级：正文 `w400`，加粗/标题 `w600+`。
2. 深色主题下 `textSub`、`textMuted` 对**全部**表面（含 `cSurface`、`cCardData`）≥ 4.5:1。
3. 浅色主题实机截图各一张（终端页 + 抽屉），确认数值之外无观感回归。

**方案**

1.1 `constants.dart`：`fAgentBody` 10.0 → **13.0**（对齐 `fBody`，与 `fMono 13` 同级）。

```dart
// Agent 正文（Markdown 回答主体）专用字号。与 fBody 同档：正文必须压得住
// 同一条回答里的标题（h2/fSubtitle 14）与代码（fMono 13），不能再比代码小。
// 过程证据/徽标仍走 fMicro/fMini 的 11/10 密度档。
const double fAgentBody = 13.0;
```

- `listBullet` 自动跟随（引用同一常量）。
- `SmartMarkdownTable` 默认参数自动跟随（13px 单元格：自然宽度测量 `TextPainter` 已按 `fontSize` 算，无需改算法；`natural` 测量在 [smart_table.dart:166-190](../ai_terminal/lib/widgets/smart_table.dart#L166-L190) 已读 `textScaler`）。
- 检查所有 `fAgentBody` 之外的硬编码 10px 正文：grep 确认只有上述 3 处消费，无遗漏。

1.2 `terminal_page.dart:5723-5726`：正文 `fontWeight: FontWeight.w500` → **`FontWeight.w400`**。

理由：13px 中文 `w500` 在小屏上笔画发糊，且 `w500` 正文与 `w600` 的加粗/`h3` 拉不开字重差；`MarkdownBody` 的 `strong` 默认在 `p` 的 `w400` 上粗体化（`MarkdownStyleSheet` 未覆盖 `strong`；实施时用一次 `**加粗**` 实测确认，若 flutter_markdown 的默认 `strong` 是 `w700` 直接继承即可）。顺带核对 `blockquote` 的 `fontStyle: italic, w500`（L5756-5760）：中文斜体是伪斜体，保持 w500 没问题，不在此次范围。

1.3 行高：保持 `height: 1.5`（中文 13px 行高 19.5px 合适）。`_buildStreamingMarkdown` 不动。

1.4 深色 token 调整（`constants.dart`）：

| token | 现色 | 新色 | cCard | cCardElevated | cSurface | cCardData | cBg |
|---|---|---|---|---|---|---|---|
| `cTextMuted` | `0xFF7A827C` | `0xFF8E9690` | 5.99 | 5.42 | **4.64** | 4.86 | 6.47 |
| `cTextSub` | `0xFF858D88` | `0xFF9AA29C` | 6.95 | 6.28 | **5.38** | 5.64 | 7.50 |

（新值经 Python 复算；`0xFF8C948E` 对 `cSurface` 为 4.52 也可用，余量仅 0.02，取 `0xFF8E9690`。）

- 需要检查的副作用：`textMuted` 与 `textSub` 亮度抬高后与 `cTextBody 0xFFB8BEBA` 的阶梯仍清晰（`cTextBody on cSurface` 7.45 vs `textSub` 5.38 vs `textMuted` 4.64，三档差 ≥ 0.7）。终端 ANSI 色不读这两个 token，无影响。
- `theme_surface_ladder_test.dart` 暗色契约收紧：把「最弱一档灰字在卡片和面板上仍够 4:1」改写为对 `{cBg, cCard, cCardElevated, cSurface, cCardData}` × `{cTextBody, cTextSub, cTextMuted}` 全部 ≥ 4.5（与浅色组同构）；保留阶梯亮度差断言。

1.5 浅色走查：Run 浅色主题（`ThemeMode.light` 或外观浮层切换）截 `docs/screenshots/terminal-light-zh.png`、`drawer-light-zh.png`。不改任何浅色 token。

**验收**
- 默认 320 宽面板：一条 5 段落的 AI 回答，段落文字 13px、行高 1.5、字重常规；段落 < h2（14）视觉层级成立；段落中 `inline code` 13px 不再「比正文大」。
- 回答内表格 13px，窄面板下仍横向滚动不溢出（[smart_table.dart:264-290](../ai_terminal/lib/widgets/smart_table.dart#L264-L290) 的 `math.min(maxWidth, contentWidth)` 逻辑不变）。
- `flutter test --no-pub test/theme_surface_ladder_test.dart` 绿（新契约）。
- 盲测：两个 320 宽截图（旧 10px / 新 13px），「哪个更适合读 30 秒」应无争议。

**测试**
- 修改 `theme_surface_ladder_test.dart`（见 1.4）。
- 新增 `test/agent_answer_typography_test.dart`：pump `MarkdownBody` 经 `_buildMarkdownText` 的等价样式（或直接断言 `fAgentBody == fBody` 与 `fAgentBody >= fSmall` 作为 token 不变量 + 一个 widget 测试断言段落 `TextStyle.fontSize == 13`、`fontWeight == w400`）。若 `_buildMarkdownText` 是私有方法，测试走 `AgentEventContent`/`OperationSheet` 渲染一条 `role:'assistant'` 事件后 `tester.widget<RichText>` 读 `DefaultTextStyle`/`TextSpan.style` 取样式（该测试文件已存在 [operation_sheet_widget_test.dart:205](../ai_terminal/test/operation_sheet_widget_test.dart#L205) 同类断言入口）。
- 现有 `operation_sheet_widget_test.dart` 的 360px 溢出用例（L550、L584、L648）应保持绿：13px 比 10px 宽 30%，长英文/URL 段落需要验证不溢出——这是本 WP 最可能踩到的回归，先跑这一组。

**风险**
- 13px 正文让长回答在 320 宽面板里变长 ~30%，滚动距离增加；这是可读性的合理代价，由 WP2 的底栏瘦身与 `AgentMetricsBar` 精简抵消。
- 13px 下 `SmartMarkdownTable` 自然列宽变大 → 更多回答表格进入横向滚动。可接受（现有设计即「内容超宽横向滚」），但需在验收里看一眼 4 列表格的手感。

---

### WP2（P0）底部栈层叠预算（手机优先）

**问题**：F3。

**目标**：给 `_buildBottomBar` 的每一层定**常驻 / 可合并 / 互斥 / 可折叠**四种角色之一，保证在竖屏手机（聊天视口 140–220px 的实机基线）下，**同时在场**的底栏总高度 ≤ 视口高度的 45%；桌面不劣化。

**方案**

先落一张「底栏各层角色表」（写进 `_buildBottomBar` 顶部注释，作为后续新增层的检查清单）：

| 层 | 角色 | 手机行为（新） | 桌面行为 |
|---|---|---|---|
| 待确认批准条 | **常驻（最高优先）** | 不变：钉底，永远可见 | 不变 |
| ReconnectingBanner | 互斥（连接态横幅） | 显示时可临时压掉指标条（见下） | 不变 |
| MemoryCandidateCard | **可折叠为一行 chip** | 折叠为单行 `建议记住：xxx  ✓/✗`（高度 ~28） | 不变（完整卡） |
| LiveOperationBar | 常驻 | 不变；但**运行中**时隐藏 `AgentMetricsBar` 的状态前缀（已由 `running` 参数保证：`if (!running)` [operation_sheet.dart:1357](../ai_terminal/lib/widgets/operation_sheet.dart#L1357)） | 不变 |
| PlanPanel 贴底 | **可折叠** | 与 `LiveOperationBar` 共存时默认折叠为头部一行（`执行清单 · 3/7 · 当前步`，~32）；点开才展开到 maxHeight 168 | 不变（贴底 168） |
| AgentGoalBanner | 常驻（单行；编辑展开） | 不变（已 maxLines 1 ellipsis）；**仅当同时有贴底清单且手机**时压成 28px 单行（去副标题） | 不变 |
| 模式胶囊（手机编排态） | 常驻 | 不变 | — |
| AIPromptInput | 常驻 | `minLines` 1、maxLines 5 → 1 行起，随输入长高 | 同左（桌面由 2 改 1：取消预留空行，四边内边距同档 10） |
| AgentMetricsBar | 常驻（单行） | 见 WP3：**手机上只显示「轮/步 + 省略号→展开」**，其余项点击展开成一页浮层 | 见 WP3 |

三条新规则：

- **R-A 常驻层去重**：同一时刻在手机底栏出现的高度 > 32 的非输入层至多 2 个（批准条不计，它出现时其余层可让位）。实现为一个小函数 `_shouldSuppressFor(viewState)` 或在构建处 `if` 条件里显式写清优先级：批准条 > 重连横幅 > 运行条 > 折叠清单 > 目标 > 记忆 chip。
- **R-B 折叠态一行化**：`PlanPanel` 增加 `collapsedByDefault` 参数（`plan_panel.dart` 现有 `maxHeight` 与 `_collapsedLimit = 12` 已有折叠头部，复用同一头部并新增 `initiallyCollapsed`），点击头部展开；展开态仍是 `maxHeight` 内滚。这样才能真正减高，而不是只在头部上做文章。
- **R-C 运行中不双报状态**：`LiveOperationBar` 在运行中以阶段名 + 墙钟为主，`AgentMetricsBar` 的 `running: true` 分支已经只显示数字（见 `operation_sheet.dart:1297` `AgentMetricsBar.running` 注释）——保持。

实现文件与位置：

- `terminal_page.dart:_buildBottomBar`（L6845）：重排 `if` 条件，抽出 `final compactStack = _isMobile;` 与上面角色表的直接映射。不新增状态字段。
- `plan_panel.dart`：`PlanPanel({..., this.initiallyCollapsed = false})`；`_collapsed` 初值取它；头部点击（已存在）切换。`operation_sheet_widget_test.dart:425/458/487` 的用例覆盖「长计划折叠」「贴底限高」「不限高」——新参数默认 false，旧用例不受影响；新增一条 `initiallyCollapsed: true` 用例。
- `widgets/memory_candidate_card.dart`（或该卡片现有文件位置）：新增 `dense` 布尔（参照 `SettingsRowCard.dense` 先例），手机传 true 时渲染单行 chip 形态。**不改** `MemoryCandidateCard` 的数据/回调语义。
- ~~`ai_prompt_input.dart:647-648`：`minLines: isCompact ? 1 : 2`~~（后改为统一 `minLines: 1`、删除 `dense` 参数）：桌面预留的空第二行把占位文字与控件行之间撑出 ~27dp 空白，与上/左 10~12dp 内边距不齐；四边内边距统一 10 后由 `ai_prompt_input_layout_test.dart` / `bottom_stack_budget_test.dart` 钉住单行起步。

**验收**
- 构造「手机竖屏 360×780 + 任务运行中 + 有目标 + 7 步计划 + 记忆候选」的最坏态：
  - 底栏总高 ≤ 0.45 × 780 ≈ 350（不含输入框自身的随内容增长）；
  - 批准条出现时，聊天视口仍可见 ≥ 100px（即批准条 + 输入 + 指标条 ≤ 视口 − 100）。
- 桌面（1280×800）所有层在场时与改前像素级一致（用 golden 或按层 `getSize` 断言相等）。
- `operation_sheet_widget_test.dart` 全绿（贴底清单默认仍展示头部、`maxHeight` 仍生效）。

**测试**
- 新增 `test/bottom_stack_budget_test.dart`：在 360×780 视口 pump 最坏态（可复用现有 `_wrap` 模式），用 `tester.getRect` 量 `AgentMetricsBar` / `AIPromptInput` / `PlanPanel` 的相对位置与总高；断言预算。同文件断言「计划折叠态只占一行」。
- 回归：[plan_panel_pulse_test.dart](../ai_terminal/test/plan_panel_pulse_test.dart)、`operation_sheet_widget_test.dart`、`ai_prompt_input_layout_test.dart`、`ai_panel_head_overflow_test.dart`。

**风险**
- 手机 `initialCollapsed: true` 会让「我现在在哪」从默认可见变为点击可见。缓解：折叠头部必须带当前步（`清单收起时标题带当前步` 已有测试，L1309），信息不丢。
- 改动集中在 `terminal_page.dart` 一处 `build` 方法；不触碰任何任务生命周期（R1/SG 不受影响）。

---

### WP3（P1）`AgentMetricsBar` 窄面板：优先级可见，而不是横向藏着

**问题**：F4。

**目标**：面板宽度 ≥ 280 时，**「轮/步」与「状态/用时（终态）」或「tok 总量 + 上下文占用环」在首屏可见**；其余项通过显式入口展开；**任何宽度下高度恒定**；不回归 220px 溢出测试。

**方案**

把 `buildMetricItems`（[operation_sheet.dart:1203-1295](../ai_terminal/lib/widgets/operation_sheet.dart#L1203-L1295)）产出拆成两组：

- **primary（首屏必见）**：状态（终态）/ 轮 + 步 / 上下文占用环。理由：轮步是进度，占用环回答「上下文快满了吗」——即使要滚动看，环必须在。
- **secondary（可展开）**：tok/s、token 总量 `≈`、缓存命中 %.

`AgentMetricsBar` 改为：

```
[状态] [用时]  [16 轮 418 步] [⭕28%]   [⋯ 3 项]
```

- 尾部「⋯ 3 项」是一个 `_clickable` 小按钮（`fMicro textSub` + `Icons.expand_more size 12`），宽度由 `LayoutBuilder` 判断：`constraints.maxWidth` 足够放下全部项时**不渲染**该按钮（桌面宽面板 = 现状一字不差）。
- 点击弹出 `showMenu` / `showDialog`（项目里设置已禁弹窗模式，但浮层菜单在顶栏 ⋯ 与筛选菜单里是既有模式，用 `showMenu` 贴合 `popupMenuTheme`），一行一项列出 secondary 指标（复用同一个 `MetricItem` 渲染函数）。
- 首屏组仍用 `Row(mainAxisSize: min)`；若首屏组本身超出（如 220–260px 极窄），降级为**保留 scroll**（现状回退路径）：`SingleChildScrollView(horizontal)` 包主组。这样宽度 220 用例的 `find.textContaining('16 轮')` 等断言仍命中。
- **高度恒定**：整条始终是单行 `Padding(top: 6) + SizedBox(height: 20)` 级别的固定高度；展开走浮层，不在条内增高。

需要新增的 UiText key：`更多指标` / `More metrics` → `ut_8478da0f87`（附录 B）。若显示数量，用 `L10n.str.ut_...` 模式或 `UiText.count`？现有 `UiText.count(n, zhUnit, enUnit)` 只接受单位词，可加 `('项','items')` 对（需在 index 里加 key，附录 C 不含，按规则补算）。

**验收**
- 320 宽、`running: false`、有 `contextWindow`：单屏可见 状态+用时+轮步+占用环+「⋯ N 项」按钮；点击浮层列出 tok/s、token 总量、缓存命中。
- 400 宽：全量一行，无「⋯」按钮，与改前一致。
- 220 宽：无溢出异常；`16 轮`/`418 步`/`缓存命中 99%` 仍能在树中找到（滚出可视区但存在）——保持 `operation_sheet_widget_test.dart:1093` 的断言。
- 高度：`tester.getSize(find.byType(AgentMetricsBar)).height` 在 220 / 320 / 400 宽下相等（这是本 WP 的核心不变量测试）。

**测试**
- 修改 `operation_sheet_widget_test.dart` 的「底边条在窄面板下同样折行不溢出」测试标题与断言：改为断言高度恒定 + 320 宽主组可见 + 干层含「缓存命中」；保留 220 宽三项存在断言。
- 新增 `test/agent_metrics_narrow_test.dart`（或并入上文件）：320 / 400 两档布局断言。
- 回归 `agent_metrics_test.dart`（若有 `buildMetricItems` 的纯函数单测，保持其签名/返回结构；只在 `AgentMetricsBar` 内做分组，不改 `buildMetricItems` 的返回类型，分组依据用 `MetricItem` 上新增的 `priority` 字段或按 `id` 判定）。

**风险**
- `buildMetricItems` 的调用点只有一处（[operation_sheet.dart:1383](../ai_terminal/lib/widgets/operation_sheet.dart#L1383) `AgentMetricsBar` 内部，grep 确认；`LiveOperationBar` 不调用它——指标已搬到下一条，见测试 L1090 的「运行条不显示 tok」）。因此 `buildMetricItems` 的返回结构可安全改为携带分组信息（如在 `MetricItem` 上加 `priority`，或拆成 `buildPrimaryMetricItems` / `buildSecondaryMetricItems` 两个纯函数，签名由实现时看 `MetricItem` 类型决定）。实施前仍按 AGENTS.md 规则跑 gitnexus impact。

---

### WP4（P1）空态可行动化 + 主机列表主按钮归位

**问题**：F5。

**目标**
1. AI 空态从「一句话」变成「一句话 + 3 个可点击的示例任务」；点一下把示例**填入输入框**（不自动发送），沿用右键「帮我看看」的 `_putIntoAgentInput` 语义（L6393-6401）——只填不发。
2. 主机列表页：FAB 改为「添加主机」（`context.push('/host/edit')`），删除或降级提示弹窗；若保留提示，把过期文案改对（「顶栏 ✨ 按钮」取代「右下角 AI 按钮」）。
3. 不改任何路由与 l10n 既有 key 的语义（`hostListAITip*` 6 个 key 若要删，先确认无其他引用：grep 只在 `host_list_page.dart` 与 ARB 中）。

**方案**

4.1 `_buildAiEmptyState`（`terminal_page.dart:4190`）：

```
[🤖 40]  让 Agent 在这台主机上干活
         描述需求，步骤自动执行；危险命令会先征求同意
         ── 试试这些 ──
         [ 查看磁盘占用前十的目录 ]   [ 查看内存占用最高的进程 ]   [ 检查 nginx 配置是否有语法错误 ]
```

- 示例 chip：`ActionChip` 或项目自有的 `_clickable` + `Container(surface, rSmall, border, padding 8/6, fSmall textBody)`（推荐后者以贴合现有密度；但 `ActionChip` 自带键盘可达性，见 WP5——**推荐用 `ActionChip` 经 `chipTheme` 着色**，theme.dart 已有 `chipTheme`）。容量：面板 320 宽下 3 个 chip 折行成 3 行，占用 ~100px；继续套用现有 `LayoutBuilder` + `SingleChildScrollView` 包裹（已有，L4232-4243），80px 高度时变为可滚动，不溢出。
- 点击行为：`onTap: () => _putIntoAgentInput(tab, text)`。注意 `_buildAiEmptyState()` 当前无参数，需改成 `_buildAiEmptyState(tp.TerminalTab? tab)` 并从 `_buildAgentChatList`（L4253）传入——按 R3，必须用传入的 `tab` 而不是 `_currentTabId`（`_putIntoAgentInput` 内部已有 `tab?.id ?? _currentTabId` 兜底，但调用方应传实际 tab）。
- `_putIntoAgentInput` 会 `setState` 更新 `_tabAiInputText[tabId]`，触发 `AIPromptInput.didUpdateWidget`（`ai_prompt_input.dart:556-573`）把 `initialText` 同步进 `_controller` —— 这条链路已被右键「帮我看看」验证，不需新机制。**注意**：填了 `_tabAiInputText` 后输入框会聚焦吗？右键路径不清焦；建议填完后让输入框获得焦点（`AIPromptInput` 已有 `focusNode`，可经 `initialText` 变更后由 `didUpdateWidget` 在 `initialText` 非空且自身未聚焦时 `requestFocus`？——不要自动改焦点行为，右键路径是既有行为；本 WP 只做「填入」，如需聚焦另开评估）。
- 示例文案（英文为对应译文，14 语言译文由既有流程补；中文/英文 pair 见附录 B）：

| key | zh | en |
|---|---|---|
| `ut_c76f7446d2` | 试试这些 | Try one of these |
| `ut_012cb165c4` | 查看磁盘占用前十的目录 | Show top 10 directories by disk usage |
| `ut_054e462ec8` | 查看内存占用最高的进程 | Show the top memory-consuming processes |
| `ut_caa53a6b3a` | 检查 nginx 配置是否有语法错误 | Check the nginx config for syntax errors |

4.2 `host_list_page.dart`：

- FAB（L201-207）改为：

```dart
floatingActionButton: FloatingActionButton(
  onPressed: () => context.push('/host/edit'),
  backgroundColor: tc.brand,
  tooltip: UiText.t('添加主机', 'Add host'),   // 附录 B: ut_c1aba1bd81
  child: Icon(Icons.add, color: tc.onAccent),
),
```

  与 AppBar 的 `Icons.add` 重复？——是「主按钮 + 标题栏动作」的常见重复，可接受；或把 AppBar 的 `add` 移除只留 FAB（推荐：桌面端 AppBar 动作更显眼，手机端 FAB 更顺手，**保留两者**，FAB 带 tooltip）。
- 提示内容不丢：把 `_showTipDialog` 的文案并入**空状态**（无主机时 `_buildEmptyState` L251 已经以「添加第一台主机」为主 CTA）——空态下方加一行 fMicro 提示「AI 支持在连接主机后使用」用现有 `l10n.hostListAITipIntro`；同时把 `hostListAITipStep1-3` 文案改为与现状一致（顶栏 ✨ / ⋯ 菜单），或若保留 dialog，在主机列表首次进入时以可关闭 banner 形式呈现。**推荐最小改动**：删 FAB 的智能体含义 → 改「添加主机」；保留 `_showTipDialog` 但仅从空态的一个文字链接「AI 能做什么？」触发（文案修正为顶栏 AI 面板开关）。
- 过期文案修正点（`lib/l10n/app_zh.arb:262-267` 及 13 个同 key ARB）：`hostListAITipStep2`「连接成功后，右下角会出现 AI 按钮」→「连接成功后，点顶栏的 ✨ 打开 AI 面板」。英文同样。

**验收**
- AI 空态：宽度 320：3 chip 折行不溢出；高度 80（上下分屏）时可滚动不溢出；点击 chip 后输入框文本变为该 chip 文案且未发送（`find.text` 在 TextField 里可见）。
- 主机列表：FAB 图标为 `Icons.add`，点击进入 `/host/edit`；原 `Icons.smart_toy` 在 host_list_page 不再出现；`hostListAITipStep2` 不再出现「右下角」。
- 回归：`HostListPage` 目前**没有任何 widget 测试**（`grep -rl HostListPage test` 为空），新增的 `host_list_fab_test.dart` 是它的第一个页面级测试，pump 需自带 `MaterialApp` + `Localizations`（`AppLocalizations` 14 语 delegate）+ `ProviderScope` 覆盖 `hostsProvider` 的最小脚手架（可参照 `change_records_page_test.dart` 的 `pumpPage` 写法）；`ai_prompt_input_layout_test.dart` 不受影响（initialText 机制未改）。

**测试**
- 新增 `test/ai_empty_state_test.dart`：pump 终端页（复用现有 `terminal_page` 测试脚手架——参考 `test/ai_panel_head_overflow_test.dart` 或 `ai_prompt_input_layout_test.dart` 的最小 pump 方式）在无连接 tab 或连上但无消息态，断言 3 个 chip 文案存在；点第一个后断言 `AIPromptInput` 的 TextField controller 文本等于示例。若终端页 pump 过重，可抽出一个小的 `AiEmptyState` 公共 widget 并在组件级测试（低成本重构，可接受）。
- 新增 `test/host_list_fab_test.dart`：pump `HostListPage`（覆盖 `hostsProvider`，参考 `change_records_page_test.dart` 的 `_FakeHostsNotifier`），断言 FAB 图标为 `Icons.add`、点击后路由推入 `/host/edit`（用 `NavigatorObserver` mock 或 GoRouter mock）。

**风险**
- 空态示例会随模型能力/主机类型变化不适用（例如 Windows 主机上 `nginx` 不一定存在）。取「通用 shell 只读查询」且改为可配置留待后续（记入开放问题 Q3）。
- 「不自动发送」是安全选择：与右键一致，避免误触发执行。需求里若用户期望「点了就跑」，再做一次确认步骤（不在本 WP）。

---

### WP5（P1）触控目标与键盘焦点（分期）

**问题**：F6。

**目标**：a) 键盘/读屏用户能看到焦点在哪、能用 Tab 走到主要动作；b) 手机（`_isMobile`）下高频可点目标 ≥ 40px（尽量 44）；桌面不放大（避免密度回归）。

**方案（三期，按风险从低到高）**

- **WP5a 焦点可见（低风险，全局 token）**：
  - 在 `theme.dart` 自定义按钮/`iconButtonTheme` 增加 `focused` 态视觉：`overlayColor` 不再一律透明，改为 `WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.focused) ? cBrand.withValues(alpha: 0.14) : Colors.transparent)`；或保留透明并在 `side` / `backgroundColor` 加 `focused` 分支。**先改 `IconButtonThemeData`、`TextButtonThemeData`、`ElevatedButtonThemeData`**（Material 组件自带焦点处理，`overlayColor` 透明正是把焦点视觉关掉了）。
  - `_clickable`（`terminal_page.dart:189`）与抽屉 `_Tap`（`nav_drawer.dart:1818`）：当前是 `GestureDetector`，不参与焦点树。短期：给常用封装加 `FocusableActionDetector`/`InkWell` 二选一。**推荐做法**：把 `_clickable` 内部实现从 `GestureDetector` 换成 `InkWell(customBorder: null, borderRadius: ..., onTap: onTap, hoverColor: Colors.transparent, splashColor: Colors.transparent, highlightColor: Colors.transparent, focusColor: tc.brandBg)`，外层仍包 `MouseRegion(cursor)`（`InkWell` 自己设 cursor 也可）。`InkWell` 自带 `Semantics(button)` 与焦点视觉（`focusColor`）。**关键**：`InkWell` 需要 `Material` 祖先——在 `Scaffold` 内一定有（`MaterialApp` 提供），但抽屉是 `showGeneralDialog` 的 `Material`？`showGeneralDialog` 不自动给 `Material`，抽屉内已有自己的 `Material` / `Container` 建立（需实施时核对 `_DrawerSheet` 的 build 是否返回 `Material`；若无，外包 `Material(type: MaterialType.transparency)`）。**这是本 WP 唯一有「InkWell 需要 Material 祖先」风险的改动点**。
  - 先把焦点可见测试写出来：pump 一个带 `FocusNode` 的按钮，`Focus.of`/`tester.sendKeyEvent(LogicalKeyboardKey.tab)` 后断言 `FocusManager.instance.primaryFocus` 变化，再断言渲染有焦点色（读 `InkWell.focusColor` 或 `Material` overlay 的 `InkResponse` 状态 —— widget 测试可断言 `find.byType(InkWell)` 的 `focusColor != null`；视觉色不强制）。
- **WP5b 手机触控尺寸（中风险，按 `_isMobile` 分档）**：
  - 顶栏 `_buildTopAct` 32 → **手机上 40×40**（顶栏 42 高放 40 目标尚可；否则需重算 `_kTopBarHeight` 注释与 `terminal_page_keyboard_rebuild_test.dart:77` 提到的 42dp 约束）。`_kTopBarHeight = 42`（L400）若提到 46，需同步该测试的视口假设（测试注释说「顶栏本身就要 42dp」——它 pump 的视口尺寸是测的底限，扩高可能触发该测试的溢出断言，需先读 [terminal_page_keyboard_rebuild_test.dart](../ai_terminal/test/terminal_page_keyboard_rebuild_test.dart) 再决定）。**保守方案**：不改栏高，把按钮视觉尺寸手机 36、命中区扩到 42 用 `Container` 的 `constraints: BoxConstraints(minWidth: 40, minHeight: 40)` 并去掉 `SizedBox(width:32,height:32)` 硬编码（`_buildTopAct` 的 AnimatedContainer 尺寸参数）。手机顶栏右侧动作只剩 AI + ⋯（compact 模式，L2797），40px × 2 + 间距 8 = 88px，空间足够。
  - 工具栏 30×30（`_buildToolbarIconButton` L7209）：手机不渲染工具栏（`if (!_isMobile)` L6992），无需动。桌面 30 保持。
  - SFTP 头按钮 26 → 手机 36 / 桌面 30；SFTP 文件行高 30 → 手机 40（与 WP6 一起做）。
  - 抽屉 `_IconBox30` 30 → 手机 40（容器已叫 30，改名 `_IconBox` 内部用 `minWidth: _isMobile ? 40 : 30`；改名注意 grep 引用）。
  - 设置行 toggle 行高 min 44 已达标。
- **WP5c 语义与读屏（低风险，增量）**：
  - `_buildTopAct` 已有 `Tooltip`（Tooltip 会给 semantics label），可加 `Semantics(button: true, selected: active, child: ...)`——全库目前仅 1 处 `Semantics`。
  - 聊天列表消息气泡、`AgentMetricsBar` 的数字：不需要全量语义标注，只给「只有图标没有文字」的按钮补 `Semantics(label:)`（大部分已有 Tooltip）。

**验收**
- 键盘：Tab 能在顶栏动作 → 标签 → 输入框之间移动，焦点态可见（对比度 ≥ 3:1 的焦点指示）。
- 手机 360 宽：顶栏按钮命中区 ≥ 40×40（`tester.getSize(find.byKey(...))`），`drawer_layers_test.dart` 360 宽五分区无溢出仍绿。
- 桌面视觉回归：顶栏高度、按钮尺寸与改前一致（`_isMobile == false` 分支不变）。

**测试**
- 新增 `test/focus_visibility_test.dart`（5a）、`test/mobile_touch_targets_test.dart`（5b，注意 Flutter test 里 `Platform.isAndroid` 默认 false —— `_isMobile` 在测试机上恒 false，**这是既有测试的盲区**：现有所有 `_isMobile` 分支在 `flutter test` 里都走不到。要测手机态需把 `_isMobile` 注入化（`TerminalPage(isMobileOverride: bool?)` 或 `debugDefaultTargetPlatformOverride` 不够，因为实现读 `Platform` 而非 `defaultTargetPlatform`）。**建议同时把 `_isMobile` 改为读可覆盖的 `Platform.isAndroid || Platform.isIOS` 的注入点**：`bool get _isMobile => widget.isMobileOverride ?? (Platform.isAndroid || Platform.isIOS);` —— 这本身是 WP5b 的前置小重构，需用 gitnexus impact 查 `_isMobile` 上游（`terminal_page.dart` 内部约 40+ 处使用，都是本类 getter，风险低）。
- 回归：`drawer_layers_test.dart`、`drawer_width_test.dart`、`terminal_page_keyboard_rebuild_test.dart`、`ai_panel_head_overflow_test.dart`（窄宽 120 不溢出——顶栏按钮变大不影响面板内）。

**风险**
- `overlayColor` 改非透明会影响所有 Material 按钮的 hover/pressed 视觉吗？`resolveWith` 只对 `focused` 返回色，其余仍 transparent，其他状态色不变。
- `InkWell` 需要 Material 祖先；`_clickable` 在 `terminal_page.dart` 中 14 处调用点是否全在 `Scaffold`/`Material` 下（大概率是），但抽屉与 SFTP 悬浮层要逐个核。
- 分期可停：WP5a 与 WP5c 可独立合并，WP5b 若时间紧可只做顶栏与抽屉。

---

### WP6（P2）SFTP 行信息完整可见

**问题**：F7。

**目标**：默认 320 宽面板下每条文件行的**时间不被截断**（显示到分钟，或相对时间 + 完整时间 tooltip），大小不被截断，名称至少保留 ~10 个中文字符或 ~14 个 ASCII；行高在手机上 ≥ 40。

**方案**

- `SftpEntry.displayModifiedTime`（`sftp_service.dart:58-64`）保持返回完整 `YYYY-MM-DD HH:MM` 作为**语义值 + tooltip 文本**。新增 `displayModifiedTimeCompact`（或直接改调用处）返回短格式：同一年显示 `MM-DD HH:MM`（11 字符，11 chars × 6.6 ≈ 73px 仍紧），更好是 `HH:mm` + 今天/昨天/`M/D`：
  - 今天 → `HH:mm`（5 字符）
  - 昨天 → `昨天 HH:mm` / `Yesterday HH:mm`（`UiText.t('昨天 {time}','Yesterday {time}')` 模式不支持占位符？`UiText.t` 是精确 pair 匹配，不支持插值——所以用两段拼接：`UiText.t('昨天','Yesterday') + ' HH:mm'`，或 `L10n.str` 的 `ut_` 占位符形式。看 `ui_text_index.dart` 已有 `ut_00fefb12c8: '退出码 {exitCode}'` 这类带 `{x}` 的 key，由 `L10n.str` getter 提供——此路径需要 gen-l10n 生成 getter，新 key 走 ARB `ut_xxx` + index 即可。为简化，本文建议**不做相对时间**，最小改动即可修截断：
  - 直接改成 `MM-DD HH:MM`（11 字符）并把时间列宽从 76 → `max(76, 实测 11 字符宽)`=**80**，或保留 16 字符格式把列宽改为 **112**（与 header 对齐），代价是名称列少 36px。**推荐**：不改格式，改列宽 + 允许列宽响应式：
    - 用 `LayoutBuilder` 在面板宽度 ≥ 380 时显示完整 16 字符（列宽 112），< 380 时显示 `MM-DD HH:MM`（列宽 84），tooltip 始终给完整串（`Tooltip(message: timeStr)`）。`displayModifiedTimeCompact` 新 getter。
- 列表**没有独立的列头行**（`名称 / 大小 / 修改时间` 三个文字只出现在排序弹出菜单里，`sftp_panel.dart:837/856/875`），所以改列宽只需同步「大小 + 时间」两个 `SizedBox` 宽度常量（建议提为文件级 `_kSizeColWidth`、`_kTimeColWidth`）。
- 行高：`_buildFileItem` minHeight 30 → `_isMobile ? 40 : 30`（SftpPanel 没有 `_isMobile`；可用 `Platform.isAndroid || Platform.isIOS` 定义本地 `_isMobile` 或读取 WP5b 注入点无关；`sftp_panel.dart` 已有 `_dropSupported` 静态平台判断先例）。
- 头按钮：`_headerActButton` 26 → 桌面 28 / 手机 36；工具栏高 34 → 桌面 36 / 手机 44（`_buildToolbar` L791）。手机 SFTP 独立页 `sftp_page.dart`（19 行，AppBar 'SFTP' + SftpPanel）也有同样问题，一并生效。
- 大小列 58 → 64（`12.3 MB` 6 位等宽 11px ≈ 40px + padding；当前 58 够用，但 `1023.9 KB` 8 字符 ≈ 53 + 内边距紧。复核后改 64 或长单位用 `TextPainter` 自适应；最小改动 58→64）。

**验收**
- 320 宽：`2026-12-22 14:35` 在 < 380 宽面板显示为 `12-22 14:35` 完整可见（无 `…`）；hover 或长按 tooltip 显示完整；`1023.9 KB` 完整可见。
- 手机 360 宽：文件行高 ≥ 40；头按钮命中区 ≥ 36。
- 桌面 1280：视觉与改前一致（若选 ≥380 显示完整串，桌面不变）。

**测试**
- 新增 `test/sftp_row_layout_test.dart`：构造 `SftpEntry` 列表 pump `SftpPanel`（需要 `SftpController` 注入假数据——看 `SftpPanel` 是否有测试先例；`test/sftp_file_read_tool_test.dart`、`sftp_resume_test.dart` 测的是服务层，UI 测试可能需 mock controller。若 controller 不可注入，则把行渲染抽成 `SftpFileRow` 公共 widget 后单测，成本低）。断言：320 宽下 `find.text('12-22 14:35')` 完整出现；`Text` 的 `overflow` 不产生省略（`tester.renderObject<RenderParagraph>` 的 `didExceedMaxLines` 为 false 或文本完整）。
- 纯函数测试 `SftpEntry.displayModifiedTimeCompact` 跨年/今天/无值（`--`）。

**风险**
- `displayModifiedTime` 被 `displayModifiedTimeCompact` 替代后是否还有别的调用点（grep 仅 `sftp_panel.dart:1188`）；改列宽需同步表头（若有）。

---

### WP7（P2）抽屉分区标签 & 设置搜索数据驱动 & 整页设置加搜索

**问题**：F8。

**目标**：a) 分区标签选中态只保留一到两种强调手段；b) 设置搜索关键词随 `SettingsEntry` 走，不再靠手写 map 软约束；c) `/settings/<id>` 整页也有搜索（与抽屉同一套逻辑）。

**方案**

7.1 分区标签（`nav_drawer.dart:625-649` `_tab`）：

- 选中态：**仅** `color: tc.brandBg` 底 + `color: tc.brand` 文字（去 border、去字重变化）；未选中：透明底 + `tc.textSub` 文字，hover 时 `tc.surface`。或者采用下划线式（顶栏 `TabItemWidget` 现有风格）——但 `drawer_layers_test.dart` 断的是文字，两种都兼容。
- 高度 32 保留（或手机 36）；`GestureDetector` → 复用抽屉内已有 `_Tap`/`_Hover`？`_tab` 在 `_DrawerSheetState` 内部，可直接包 `InkWell` 或用 `_Tap` + `_Hover`（`_Hover` 提供 hover 底色）。保持 `find.text(NavDrawer.shortTitleOf(section))` 命中一次。
- 去 border 后选中态对比：`brand` on `brandBg`（brand 10% alpha 叠在抽屉底色上）= 近似 `cBrand` on `cCard` 8.93 → 远高于 4.5。

7.2 设置搜索数据驱动：

- `SettingsEntry`（`settings_catalog.dart:22`）加 `final List<String> keywords;`（默认 `const []`），并为 8 组填写关键词（即现 `kSettingsSearchIndex` 的内容迁移过来，中文+英文同义词）。**保留 `kSettingsSearchIndex` getter 兼容**（可由 `kSettingsEntries` 派生：`static Map<String, List<String>> get kSettingsSearchIndex => {for (final e in kSettingsEntries) e.id: e.keywords};`），使 `_settingsGroupMatches` 与任何引用 `NavDrawer.kSettingsSearchIndex` 的测试（grep 确认是否测试引用：`settings_search_test.dart` 只测行为）无感。
- `_settingsGroupMatches`（L1213）逻辑不变。
- 现 `kSettingsSearchIndex` 的注释「新增设置项时记得往这里补词…软约束」改为「在 `SettingsEntry.keywords` 填写；`settings_catalog_test.dart` 新增断言：每个 entry 的 keywords 非空」。做一次 `settings_catalog_test.dart` 检查（该文件存在，见 ls）——加一条断言。
- 顺手：`_settings`（L1110）的搜索实现抽成纯函数 `List<SettingsEntry> filterSettingsEntries(List<SettingsEntry> all, String query)` 放在 `settings_catalog.dart` 或 `nav_drawer.dart` 顶层，抽屉与整页共用。

7.3 `/settings/<id>` 整页加搜索（`settings_page.dart`）：

- AppBar 或列表顶部加与抽屉同款 `TextField`（hint `UiText.t('搜索设置项','Search settings')` —— 抽屉用的是 `_searchField(tc, ...)`，查看它是否用同一 pair；直接复用 `UiText.t` 同文案即得同 key）。
- 匹配时只显示命中组；「管理」「关于」在没有 query 时显示、有 query 时隐藏（与抽屉行为一致，`settings_search_test.dart:116` 断言抽屉如此）。
- 该页 8 组「常驻可见、无折叠箭头」（`settings_page_layout_test.dart:35`）的契约：搜索空态下 8 组照旧常驻；只有输入 query 才过滤。不引入折叠。
- 整页内容 `maxWidth 720`（L92）不变。

**验收**
- 抽屉：选中标签只有底色 + 文字色两种强调；360 宽五分区无溢出；点击「审计」仍切标题且不关抽屉。
- 搜索：`kSettingsSearchIndex` 由 catalog 派生；`settings_catalog_test.dart` 断言 8 组都有 keywords；整页搜索「超时」只剩 Agent 组。
- 抽屉与整页过滤逻辑同一函数。

**测试**
- 新增 `test/settings_page_search_test.dart`（镜像 `settings_search_test.dart` 4–5 条核心断言：输入「超时」只剩 Agent 组、搜组名命中、无命中空态、清空恢复 8 组、360 宽不溢出）。
- `settings_catalog_test.dart` 新增 keywords 非空断言。
- 回归：`drawer_layers_test.dart`、`settings_search_test.dart`、`settings_page_layout_test.dart`、`settings_drawer_parity_test.dart`。

**风险**
- `SettingsEntry` 加字段是 `const` 构造——保持 `keywords = const []` 默认，旧构造调用不破。
- 整页加搜索框后 `settings_page_layout_test.dart` 的 pump 高度 6000 足够，但若它断言 `find.byType(TextField)` 数量会变——实施前读该文件确认无此类断言。

---

### WP8（P3）视觉一致性与清理

**问题**：F9、F10。

**方案**

8.1 工作流图标 emoji → Material 图标（保留兼容）：

- `Runbook.icon` 存储值不变（仍是 String），新增映射函数 `IconData? materialIconForRunbookIcon(String raw)`：
  - 若 `raw` 是已知 emoji（15 个 `_kEmojiIcons` + 12 个内置的 🚨🧠🐢🗄️🕵️ 等）→ 映射到 Material 图标（🩺 `Icons.monitor_heart_outlined`、🛡️ `Icons.shield_outlined`、💾 `Icons.save_outlined`、🌐 `Icons.language`、⚙️ `Icons.settings_outlined`、🔐 `Icons.lock_outline`、🚀 `Icons.rocket_launch_outlined`、📦 `Icons.inventory_2_outlined`、🔧 `Icons.build_outlined`、📋 `Icons.assignment_outlined`、🔥 `Icons.local_fire_department_outlined`、⚠️ `Icons.warning_amber_outlined`、✅ `Icons.check_circle_outline`、🔍 `Icons.search`、📈 `Icons.trending_up`、🚨 `Icons.emergency_outlined`、🧠 `Icons.psychology_outlined`、🐢 `Icons.slow_motion_video`、🗄️ `Icons.storage_outlined`、🕵️ `Icons.policy_outlined`）。
  - 若 `raw` 已是 `material:` 前缀形式（新格式，如 `material:monitor_heart`）→ 解析；未知 → 回退 `Icons.assignment_outlined`。
- 渲染点统一走一个 `RunbookIcon(icon: rb.icon, size: ..., color: tc.textSub)` 小 widget（`runbooks_page.dart:320`、选择器网格 L996、分类下拉 L1115、抽屉 L935 `title: '${rb.icon} ${rb.name}'` 改为 `Row(icon, name)` 或保留文字但用映射后的名字？抽屉 `_RowCard` 的 `title` 是 String——需给 `_RowCard` 增加可选 `leading` widget，或把 emoji 从 title 中剥掉）。
- 内置工作流（`builtin_runbooks.dart` 的 12 个 `icon:`）可改为新格式 `material:xxx`，或保持 emoji 由映射层转换。**推荐后者**（零迁移，映射表单一事实源）；新建/编辑工作流时的选择器（L990-1005）从 emoji 网格换成 Material 图标网格（15 个图标，36×36 保持），保存时写入 `material:xxx`。已存 emoji 的老数据照常显示（经映射）。
- 分类下拉（L1115）`'${_kCategoryEmoji[cat]} ${label}'` → `Row(Icon(mapped), Text(label))` 或 `_DropdownMenuItem` 自定义 child。
- 需新增的 `DropdownButton` 行为不变。

8.2 删除 `widgets/tab_bar_widget.dart`（无引用；`hTabBar` 常量是否还被别处用？grep 仅 `tab_bar_widget.dart` 与 `constants.dart` → 一并删 `hTabBar` 或保留注释标注 deprecated。推荐一并删，若 `constants.dart` 有测试引用再留）。

8.3 `color_picker_row.dart:59` 勾选色 `cBg` → `ThemeColors.of(context).isLight ? Colors.white : cBg`（或 `tc.onAccent`——`onAccent` 是「accent 底上的前景」：深色下 `cBg`，浅色下白，正合适）。

8.4 `settings_inline_panel.dart:62-64` 注释改对（两处调用都传 `heavy: true`），或若确认抽屉不该渲染 `LocalFileAccessSection`（注释说 320 宽抽屉会「滚三屏」），在 WP7 之后评估抽屉是否传 false。**本 WP 只改注释**，行为不改（行为变更需单独设计：抽屉里本地文件授权展开后很长是事实，但 `drawer_layers_test.dart:144` 断言 360 宽设置八组展开不溢出——说明当前能滚）。

**验收**
- 工作流列表/抽屉/选择器/下拉里不再出现 emoji 字形；图标随 `tc.textSub`/`tc.brand` 着色；旧台账数据中 12 个内置 + 15 个可选择 emoji 全部有映射（测试枚举）。
- 删除死代码后 `flutter analyze` 无 unused。
- `color_picker_row` 浅色下勾可见（白底浅色勾？——`tc.onAccent` 浅色为白色，浅色主题下色块上白勾对比取决于色块色，本来就该跟随色块亮度；最小改动用 `tc.onAccent`）。

**测试**
- 新增 `test/runbook_icon_mapping_test.dart`：枚举 `_kEmojiIcons` + 内置 runbook icon + 未知串 + `material:` 前缀，断言映射非空/回退。
- 回归 `runbook_e2e_test.dart`（检查它是否以文本 `find.text('🔍 ...')` 找 runbook——grep 结果显示 `runbook_scheduler_test.dart:105` 用 `icon: '🔍'` 构造数据，未必断言渲染文本；实施前 grep `find.text('🔍` 与 `find.textContaining('📋`）。

**风险**
- 抽屉 `_RowCard(title: '${rb.icon} ${rb.name}')` 改为 widget 会触及 `_RowCard` 签名；`_RowCard` 在抽屉多处使用（snippets/runbooks 等），加可选 `leading` 参数零破坏。
- 用户已自定义的 emoji 若不在映射表内会统一落到 `assignment_outlined`，是信息损失但可接受（仍保留 `rb.icon` 原值显示在编辑页？——否则用户看到的选择与存储不一致。开放问题 Q4）。

---

## 4. 工作包拆分与实施顺序

依赖与建议批次：

```
批次 1（互不依赖，可并行）
  WP1 正文可读性 + 对比度 token
  WP4 空态 + 主机列表 FAB（需先加附录 B 的 UiText key）
  WP7 抽屉标签 + 设置搜索（需先补 SettingsEntry.keywords）

批次 2（依赖批次 1 的 token/样式基线）
  WP3 指标条（依赖 operation_sheet.dart 的 buildMetricItems 上游影响分析）
  WP6 SFTP 行
  WP8 清理

批次 3（依赖 WP2 对底栏的规则定稿、WP5a 焦点封装）
  WP2 底部栈预算（先写规则表与测试，再改）
  WP5 触控与焦点（5a/5c 可提前，5b 需 _isMobile 注入点）

批次 4（验证）
  全量 flutter analyze + flutter test + tools/check_terminal_writes.py
  浅色截图走查（WP1.5）
```

工作量粗估（单人，不含 14 语言翻译送审）：

| WP | 主要改动文件数 | 预估 |
|---|---|---|
| WP1 | 3（constants, terminal_page, smart_table? 实际 2 + 测试） | 0.5 天 |
| WP2 | 4（terminal_page, plan_panel, memory 卡, ai_prompt_input） | 1–1.5 天 |
| WP3 | 2（operation_sheet, terminal_page? 不） | 0.5–1 天 |
| WP4 | 4（terminal_page, host_list_page, ARB×14 文案修正, ui_text_index） | 0.5 天 + 翻译 |
| WP5 | 4–6 | 2 天（可拆 5a 0.5 天先落） |
| WP6 | 2（sftp_service, sftp_panel） | 0.5 天 |
| WP7 | 4（nav_drawer, settings_catalog, settings_page, 测试） | 0.5–1 天 |
| WP8 | 5–6 | 1 天 |

**每个 WP 开工前**（AGENTS.md 规则）：
1. 用 gitnexus `impact({target: "<要改的符号>", direction: "upstream"})` 报上游与风险；HIGH/CRITICAL 必须先告知用户。
2. 提交前 `detect_changes({scope: "all"})` 不得有 `partial/truncated` 未视。

---

## 5. 测试计划

### 5.1 会被本文触碰的既有契约（必须理解后再改）

| 测试文件 | 契约 | 涉及 WP | 处理 |
|---|---|---|---|
| `theme_surface_ladder_test.dart` | 暗色阶梯亮度差；暗色 muted ≥4.0、sub/elevated ≥4.5；浅色全表面 ≥4.5 | WP1 | **有意收紧暗色契约**（见 WP1.4），浅色断言不动 |
| `operation_sheet_widget_test.dart:1093` | 「底边条在窄面板下**折行**不溢出」+ 220 宽三项文本存在 | WP3 | 标题与断言更新为「高度恒定 + 主组可见 + 220 宽不溢出」；220 宽存在断言保留 |
| `operation_sheet_widget_test.dart:425/458/487` | 计划折叠 / 贴底限高 / 不限高 | WP2 | 默认参数不变 → 旧断言不改，新增 `initiallyCollapsed` 用例 |
| `operation_sheet_widget_test.dart:550/584/648` | 360 宽操作单 / 危险命令 / 结果卡不溢出 | WP1 | 字号 13px 后必须复跑，可能需调宽度阈值容差 |
| `change_records_page_test.dart` | 用 `find.byType(Card)` 祖先定位记录卡（`cardOf`）；6 条行为 | WP 未直接改；若未来加「紧凑视图」需保留卡片模式为默认 | 不动（本文未收紧凑视图，列开放问题 Q1） |
| `drawer_layers_test.dart:61-75,122` | 五分区 `shortTitles` 各自恰出现一次；360 宽不溢出 | WP7 | 标签文字与 5 个数量不变；只改视觉样式 |
| `settings_page_layout_test.dart:35` | 八组常驻、无折叠箭头、无「打开完整页面」 | WP7 | 搜索空态下仍常驻 |
| `settings_search_test.dart` | 抽屉搜索 18 条 | WP7 | 逻辑抽公共函数后行为不变 |
| `settings_drawer_parity_test.dart` | 抽屉与整页同一设置列表 | WP7 | 不动 |
| `ai_prompt_input_layout_test.dart` | 默认 2 行、max 5、slash 建议、Tab/Enter/Esc | WP2 | 新增 `dense` 参数默认 false → 不改；新增手机 dense 用例 |
| `ai_panel_head_overflow_test.dart` | 120/窄宽不溢出、工具栏滚动 | WP2/WP5 | 复跑 |
| `ai_panel_layout_persistence_test.dart` | 面板位置/宽度持久化 | WP3（宽度 240 clamp 不动） | 不动 |
| `terminal_page_keyboard_rebuild_test.dart:77` | 顶栏 42dp 视口假设 | WP5b | 若改 `_kTopBarHeight` 需改；保守方案不改栏高 |
| `ui_text_index_test.dart` | index 双表等长；每条 14 语非空 | WP1/4/3 新增 key | 新 key 必须 14 语齐全 |
| `app_toast_test.dart` | toast 顶部 ≥ `kToolbarHeight` | 无关 | 不动 |
| `runbook_*_test.dart` | 构造数据用 emoji `icon: '🔍'` | WP8 | 映射层兼容 → 不改数据 |

### 5.2 新增测试清单

- `test/agent_answer_typography_test.dart`（WP1）
- `test/bottom_stack_budget_test.dart`（WP2）
- `test/plan_panel_initially_collapsed_test.dart` 或并入 `operation_sheet_widget_test.dart`（WP2）
- `test/agent_metrics_narrow_test.dart`（WP3）
- `test/ai_empty_state_test.dart`（WP4）
- `test/host_list_fab_test.dart`（WP4）
- `test/focus_visibility_test.dart`（WP5a）
- `test/mobile_touch_targets_test.dart`（WP5b，前置 `_isMobile` 注入）
- `test/sftp_row_layout_test.dart`（WP6）
- `test/settings_page_search_test.dart`（WP7）
- `test/runbook_icon_mapping_test.dart`（WP8）
- `test/settings_catalog_test.dart` 追加 keywords 非空断言（WP7）

### 5.3 执行命令（全部从 `ai_terminal/` 运行，除非注明）

```bash
flutter analyze
flutter test --no-pub
flutter test --no-pub test/theme_surface_ladder_test.dart test/operation_sheet_widget_test.dart test/drawer_layers_test.dart test/settings_search_test.dart test/settings_page_layout_test.dart
flutter test --no-pub test/ai_panel_head_overflow_test.dart test/ai_prompt_input_layout_test.dart test/ui_text_index_test.dart
```

仓库根的终态写入闸：

```bash
python3 tools/check_terminal_writes.py
```

i18n 新 key 落地的检查顺序（WP4/WP3 涉及）：

1. 在 `lib/core/ui_text_index.dart` 的 `kUiTextIndex` 加 14 语条（key 附录 B），在 `kUiTextPairToKey` 加 `'zh\x1fen': 'ut_...'`。
2. 在 14 个 `lib/l10n/app_*.arb` 里加 `"ut_xxxxxxxxxx": "译文"`（对应 locale 语言；模板 `app_zh.arb` 同步）。
3. `flutter gen-l10n`（`flutter test` 也会触发）。
4. `flutter test --no-pub test/ui_text_index_test.dart` 确认 14 语非空、双表等长。
5. **绝不运行** `tools/i18n_arb_merge.py`。

（注：`UiText.t(zh, en)` 查 `kUiTextPairToKey` 拿 key 再查 `kUiTextIndex[key][locale]`，所以两处表都要有；`L10n.str.ut_xxx(...)` 则只需 ARB + index 的 key 与本地化生成文件，由 `gen-l10n` 生成 getter。）

---

## 6. 风险与开放问题

**风险**

- R1 **字号 13px 的布局回归**：所有 `fMicro`/`fAgentBody` 混合的长文本容器（操作单证据、`SmartMarkdownTable`、`AgentCommandBlock` 输出）可能新增溢出或横向滚动。缓解：WP1 先跑 `operation_sheet_widget_test.dart` 全部 360px 用例，再加一个 3 列长表格用例。
- R2 **暗色 token 提升的连带**：`cTextMuted` 变亮后与 `cTextBody` 的层次感减弱；`cTextSub` 变亮后用于「非强调」的场景（如未选中的抽屉标签）显得更抢眼。缓解：阶梯差已算（附录 C），抽屉标签 WP7 同时把未选中色降回 `textSub` 之外……实际上 WP7 选中/未选中用 brand/textSub，变亮的 textSub 反而提升可读性，可接受；若观感过亮退回 `0xFF8C948E`（4.52 on surface）并把测试阈值改为 ≥4.5。
- R3 **`InkWell` 需要 Material 祖先**：`_clickable` 与 `_Tap` 的调用点可能在某些 `UnconstrainedBox`/overlay 下无 `Material`。缓解：WP5a 先只改 `theme.dart` 的 Material 组件主题，`_clickable` 迁移逐个文件做、每改一个跑该模块测试。
- R4 **`_isMobile` 在 `flutter test` 中恒 false**：所有手机分支（compact 顶栏、底栏工具栏隐藏、WP2/WP5b/WP6 手机尺寸）当前无法被 widget 测试覆盖；不注入就「改完靠肉眼」。缓解：把 `_isMobile` 注入化列为 WP2 前置小重构（`TerminalPage(isMobileOverride:)` 或 `debugIsMobileOverride` 静态可测钩子），用 gitnexus impact 评估。
- R5 **抽屉/整页双载体**：WP7 给整页加搜索后两处行为需保持一致；`settings_drawer_parity_test.dart` 只测设置条目一致，不测搜索一致。缓解：新增测试覆盖两处同一 query 的过滤结果。
- R6 **i18n 14 语言**：新增 4 个 UiText key + 2 个 `hostListAITipStep2` 修正文案，需人工补 14 语。译文未定前可先落 zh/en，其余 12 语用英文占位会被 `ui_text_index_test.dart` 的「每条 14 语非空」卡住——**必须一次补全**（或临时用英文填充并在译文表里记 TODO，但测试要求非空即可通过）。
- R7 **删除 ARB key**：若 WP4 决定删除 `hostListAITip*` 系列，需从 14 ARB 同时删并确认无 `L10n.str` 引用；建议只改文案不删 key（I3 最小改动）。

**开放问题（待产品/用户确认）**

- Q1 变更台账是否需要「紧凑表格视图」？（F10 末尾；`change_records_page_test.dart` 依赖 `Card` 类型，新增视图应作为切换选项而非常驻替换。）
- Q2 手机上 `AIPromptInput` 默认 1 行是否接受（WP2）？还是维持 2 行、把节省寄托在清单折叠上？
- Q3 空态示例任务是否要按主机 OS / 已装工具动态生成？（默认给 3 条通用只读查询。）
- Q4 工作流自定义 emoji 迁移后，编辑页是否展示用户原始 emoji（保留语义）还是统一 Material 图标（统一观感）？
- Q5 浅色主题是否纳入本轮的实机走查范围（本文只安排两张截图，不改任何浅色 token）？

---

## 附录 A：对照评审结论（上一轮 UI/UX 评审 → 本文章节）

| 上一轮结论 | 本文落点 |
|---|---|
| AI 正文 10px 过小、层级倒置 | WP1 |
| 深色次级文字在 surface 上对比不足 | WP1.4（含复算表） |
| 底栏层叠无总量规则 | WP2 |
| 指标条横向滚动藏内容 | WP3 |
| 空态不可行动、主机列表 FAB 误导 | WP4 |
| 触控目标偏小、无键盘焦点 | WP5 |
| SFTP 时间列截断 | WP6 |
| 抽屉标签四重强调、设置搜索软约束、整页无搜索 | WP7 |
| emoji 图标、死代码、注释过期 | WP8 |
| 浅色主题「疑似对比度偏低」 | **已证伪**：浅色全表面 ≥4.5:1 有测试锁（[theme_surface_ladder_test.dart:100-125]），仅缺实机截图（WP1.5） |

## 附录 B：新增 / 修改的字面量汇总

- ui_text_index（14 语）新增：

| key | zh | en | 用途 |
|---|---|---|---|
| `ut_c76f7446d2` | 试试这些 | Try one of these | WP4 空态小节标题 |
| `ut_012cb165c4` | 查看磁盘占用前十的目录 | Show top 10 directories by disk usage | WP4 chip 1 |
| `ut_054e462ec8` | 查看内存占用最高的进程 | Show the top memory-consuming processes | WP4 chip 2 |
| `ut_caa53a6b3a` | 检查 nginx 配置是否有语法错误 | Check the nginx config for syntax errors | WP4 chip 3 |
| `ut_8478da0f87` | 更多指标 | More metrics | WP3 指标条尾部按钮 |
| `ut_c1aba1bd81` | 添加主机 | Add host | WP4 FAB tooltip |
| `ut_6df584859c` | AI 助手提示 | AI assistant tips | WP4 空态提示入口（可选） |

- ARB 文案修正（14 语同改）：`hostListAITipStep2`（`右下角会出现 AI 按钮` → `点顶栏的 ✨ 打开 AI 面板`）。

## 附录 C：对比度复算脚本

```python
def lin(v):
    v /= 255
    return v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4
def lum(h):
    return 0.2126*lin((h>>16)&255) + 0.7152*lin((h>>8)&255) + 0.0722*lin(h&255)
def cr(a, b):
    hi, lo = max(lum(a), lum(b)), min(lum(a), lum(b))
    return (hi + 0.05) / (lo + 0.05)

dark = {'cBg':0x090C0C,'cCard':0x131616,'cCardElevated':0x1C2020,'cSurface':0x292C2C,'cCardData':0x202A28}
inks = {'cTextMain':0xF1F3F1,'cTextBody':0xB8BEBA,'cTextSub':0x858D88,'cTextMuted':0x7A827C,
        'cBrand':0x45C8C3,'cGold':0xE0AF63,'cStatusOk':0x6FD39A,'cStatusWarn':0xF09A5C,'cStatusError':0xF07C86}
for s, v in dark.items():
    print(s, {k: round(cr(x, v), 2) for k, x in inks.items()})
# 候选：muted 0xFF8E9690、sub 0xFF9AA29C —— 对 cSurface 4.64 / 5.38
```

## 附录 D：核实过的计数（2026-12-22 快照）

| 项 | 数值 | 口径 |
|---|---|---|
| `GestureDetector(` / `InkWell(` | 99 / 32 | `lib/pages` + `lib/widgets` |
| `Semantics(` | 1 | `lib/`（`server_monitor_panel.dart:415`） |
| `fontSize: fMicro` / `fMini` / `fAgentBody` / `fSmall` / `fBody` | 447 / 6 / 2 / 300 / 147 | `lib/` |
| `textScaler` 引用 | 2 | 均 `smart_table.dart` |
| 字面量 `Color(0x` | 14 | `lib/pages` + `lib/widgets`（启动失败页 / 狐狸头像 / 终端命中色 / 色板 1 处） |
| `terminal_page.dart` 行数 | 9,097 | — |
| `agent_engine.dart` 行数 | 7,058 | — |
| 测试文件数 | 259 | `ai_terminal/test/*.dart` |
| ARB 文件数 | 14 | `lib/l10n/*.arb` |
| 亮色截图 | 0 | `docs/screenshots/` 12 张全 dark-en |
| `kUiTextIndex` 条数 | 1,159 | `lib/core/ui_text_index.dart`（与 `kUiTextPairToKey` 等长，见 `ui_text_index_test.dart`） |

## 附录 E：计算本文新增 UiText key 的方法

```python
import hashlib
key = "ut_" + hashlib.sha1((zh + "\x1f" + en).encode()).hexdigest()[:10]
```

（与 CLAUDE.md 规则一致；`\x1f` 为 ASCII Unit Separator。）
