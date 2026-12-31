import 'package:flutter/material.dart';

// ============================================================================
// 设计语言 v4「工业仪表」颜色与形状真值（源：docs/design/ui-redesign-v4.html）
// 原则：只换材质层与状态语法，不动业务语义。
//   蓝（run）= 正在发生 / 主操作 / 焦点；绿（accent/ok）= 完成 / 在线 / 品牌标记；
//   琥珀（warn/gold）= 等待你决定；红（error）= 失败 / 拦截。
// 每一档颜色、线、圆角、阴影都附设计依据；新色入仓必须写明对哪些表面的对比度。
// ============================================================================

// ===== 主色（run 蓝：主操作 / 焦点 / 运行中）=====
const Color cBrand = Color(0xFF3A9BFF); // on s4 5.18 / on s1 8.6+（深色）
const Color cBrandHover = Color(0xFF6FB8FF);
const Color cBrandPressed = Color(0xFF2E7FD6); // 仅作填充底（s4 上 3.63，不用于文字）
const Color cBrandBg = Color(0x1C3A9BFF); // run 11% wash：焦点底 + 运行底

const Color cPrimary = cBrand;
const Color cPrimaryHover = cBrandHover;
const Color cPrimaryActive = cBrandPressed;
const Color cPrimaryBg = cBrandBg;

// 兼容旧名
const Color cPrimaryLight = cBrandHover;
const Color cPrimaryDark = cBrandPressed;
const Color cInfo = cPrimary;
const Color cKleinBlue = cPrimary;
const Color cKleinBlueLight = cPrimaryLight;
const Color cKleinBlueDark = cPrimaryDark;

// ===== 语义色（ok = NVIDIA 绿 accent；warn/gold = 琥珀；error = 红）=====
const Color cStatusOk = Color(0xFF76B900); // NVIDIA primary；on s4 6.17
const Color cStatusOkBg = Color(0x1C76B900); // ok 11% wash
const Color cStatusWarn = Color(0xFFF0A93A); // on s4 7.4+；等待决定 / 台账
const Color cStatusWarnBg = Color(0x1CF0A93A);
const Color cStatusError = Color(0xFFFF5C61); // on s4 4.93
const Color cStatusErrorBg = Color(0x1CFF5C61);

const Color cSuccess = cStatusOk;
const Color cSuccessBg = cStatusOkBg;
const Color cWarning = cStatusWarn;
const Color cWarningBg = cStatusWarnBg;
const Color cDanger = cStatusError;
const Color cDangerBg = cStatusErrorBg;

// accent（绿）阶梯：完成 / 在线 / 品牌标记；hi 只做提示符/强调（装饰/大号），lo 只做填充/图形。
// 与 cStatusOk 同值：语义"成功"就是 NVIDIA 绿，不再另起一套绿。
const Color cAccent = cStatusOk;
const Color cAccentHi = Color(0xFF93D61F);
const Color cAccentLo = Color(0xFF5C9200);
const Color cAccentBg = cStatusOkBg;

// 实心语义色/品牌色上的前景（onAccent）：
// 深色填充是亮色 → 近黑墨 #071000：对 run 6.75 / accent 8.04 / warn 9.64 / err 6.42；
// 浅色填充是深色 → 白：对 run 6.15 / ok 5.91 / warn 5.79 / err 6.54。
const Color cOnAccentDark = Color(0xFF071000);
const Color cOnAccentLight = Color(0xFFFFFFFF);

// 语义线（边框/状态槽）：40–55% 语义色；wash 统一 11%（浅色 8–9%）。
const Color cRunLine = Color(0x803A9BFF); // run 50%
const Color cOkLine = Color(0x8C76B900); // ok 55%
const Color cWarnLine = Color(0x66F0A93A); // warn 40%
const Color cErrorLine = Color(0x6BFF5C61); // err 42%

// 兼容旧名
const Color cLimeGreen = cSuccess;
const Color cLimeGreenLight = Color(0xFF8FE7B4);
const Color cLimeGreenDark = cStatusOk;
const Color cChineseRed = cDanger;
const Color cChineseRedLight = Color(0xFFFF9AA2);
const Color cChineseRedDark = cStatusError;
const Color cHermesOrange = cWarning;
const Color cHermesOrangeLight = Color(0xFFF2C276);
const Color cHermesOrangeDark = cStatusWarn;
// 紫色不再承担语义，只保留给标签分类（tagColors）。
const Color cViolet = Color(0xFF8B5CF6);
const Color cVioletLight = Color(0xFFA78BFA);
const Color cVioletDark = Color(0xFF7C3AED);

// 终端兼容
const Color cTerminalGreen = cSuccess;
const Color cAgentGreenLight = cLimeGreenLight;

// ===== 颜色系统 (深色 · 工业仪表) =====
// 6 档表面阶梯（相对亮度 L，严格递增；theme_surface_ladder_test 锁定）：
//   inset #020404 .00109 < canvas #070A09 .00282 < s1 #0C100F .00483
//   < s2 #121716 .00799 < s3 #171D1C .01145 < s4 #212927 .02056
// 差值 .0017 / .0020 / .0032 / .0035 / .0091：每档至少 ≈ 4 个 8-bit 台阶（低亮度区可分辨），
// 最高两档拉到 .009 专为"选中行 / 控件底"。
const Color cBg = Color(0xFF070A09); // canvas 窗口底 + 输入框底
const Color cCard = Color(0xFF0C100F); // s1 卡片
const Color cCardData = Color(0xFF121716); // s2 悬停 / 数据卡
const Color cCardElevated = Color(0xFF171D1C); // s3 浮层 / 轨道
const Color cSurface = Color(0xFF212927); // s4 选中 / 控件底
const Color cTerminalBg = Color(0xFF020404); // inset 终端纯底 / 内联代码
// 终端输出沿用 inset（原 #0D1010 夹在 s1 与 s2 之间，与 6 档阶梯冲突）。
const Color cTerminalOutput = cTerminalBg;

// 线：hair 7% / line 12% / hover 22% / strong 34% 白；网格 3% / 6.5%（24px 坐标纸）。
const Color cBorder = Color(0x1FFFFFFF); // line 12%
const Color cBorderHover = Color(0x38FFFFFF); // hover 22%
const Color cBorderStrong = Color(0x57FFFFFF); // strong 34%：浮层/弹窗轮廓
const Color cHairline = Color(0x12FFFFFF); // hair 7%
const Color cGrid = Color(0x08FFFFFF); // grid 3%
const Color cGridStrong = Color(0x11FFFFFF); // gridStrong 6.5%
const Color cLedOff = Color(0xFF2A3532); // 熄灭 LED（方点）
const Color cTick = Color(0x38FFFFFF); // 刻度 22% 白（进度条竖刻度）

// 文字（WCAG AA：t3/t4 对最亮 s4 仍 ≥ 4.5，对 s1–s3 更高）
const Color cTextMain = Color(0xFFF2F6F4); // s4 上 13.65
const Color cTextBody = Color(0xFFB4C1BD); // s4 上 8.01
const Color cTextSub = Color(0xFF98A6A2); // s4 上 5.89（设计稿 #85938F 仅 4.65，提亮）
const Color cTextMuted = Color(0xFF84928E); // s4 上 4.59 / inset 6.35（设计稿 #73817D 不达标）

// ===== 品牌/语义色（深色 · 工业仪表）=====
const Color cGold = cStatusWarn;
const Color cGoldBg = cStatusWarnBg;

// Agent 色 = 成功绿
const Color cAgentGreen = cSuccess;

// 遮罩（弹层蒙层）：rgba(4,7,7,.66)
const Color cScrim = Color(0xA8040707);

// ===== 颜色系统 (浅色 · 工业仪表) =====
// 浅色亮度顺序：inset .782 < s4 .813 < Tbg(代码块) .831 < canvas .865 < s2 .915 < s1 .962 < s3 1.0。
// 注意：浅色 s1=#FAFBFA 比 s3(纯白) 略沉一档，浮层(s3)才立得起来。
const Color cBgLight = Color(0xFFEDF0EE); // canvas
const Color cCardLight = Color(0xFFFAFBFA); // s1
const Color cCardElevatedLight = Color(0xFFFFFFFF); // s3
const Color cSurfaceLight = Color(0xFFE5EAE8); // s4
const Color cCardDataLight = Color(0xFFF3F6F4); // s2
// 浅色代码块底比 s1 沉、比 inset 亮，代码块无需边框即可显形。
const Color cTerminalBgLight = Color(0xFFE8ECEA);
const Color cTerminalOutputLight = Color(0xFFE1E6E4); // inset

// 浅色线：hair 9% / line 15% / hover 25% / strong 38% 黑；网格 5% / 10%。
const Color cBorderLightTheme = Color(0x26000000);
const Color cBorderLightHover = Color(0x40000000);
const Color cBorderStrongLight = Color(0x61000000);
const Color cHairlineLight = Color(0x17000000);
const Color cGridLight = Color(0x0D000000);
const Color cGridStrongLight = Color(0x1A000000);
const Color cLedOffLight = Color(0xFFB5BFBC);
const Color cTickLight = Color(0x4D000000); // 30% 黑

// 浅色文字：全部对 inset/s4/canvas/s1/s2/s3 实测 ≥ 4.5（t1 14.85–18.74，t2 8.29+，
// t3 5.22+，t4 4.84+）。t4 设计稿 #5C6A66 在 inset 上 4.49，压暗到 #58655F。
const Color cTextMainLight = Color(0xFF0E1312);
const Color cTextBodyLight = Color(0xFF36423F);
const Color cTextSubLight = Color(0xFF52605C);
const Color cTextMutedLight = Color(0xFF58655F);

const Color cTerminalGreenLight = Color(0xFF2A7308);
const Color cAgentGreenLightMode = Color(0xFF2A7308);

// 浅色 run 蓝：对全部浅色表面 ≥ 4.88；filled button 白字 6.15。
const Color cBrandLight = Color(0xFF0B5FC0);
const Color cBrandLightHover = Color(0xFF0A52A6);
const Color cBrandLightPressed = Color(0xFF084A99);
const Color cBrandLightBg = Color(0x140B5FC0); // run 8% wash

// 浅色语义色：设计稿 ok #2F7D0A / warn #9A5B06 在 inset 上 4.10 / 4.30 不达标，
// 压暗到 #2A7308（inset 4.68）与 #945705（inset 4.59）；error #B3261E 5.18。
const Color cGoldLight = Color(0xFF945705);
const Color cGoldBgLight = Color(0x17945705);
const Color cStatusOkLight = Color(0xFF2A7308);
const Color cStatusOkBgLight = Color(0x172A7308); // 9% wash
const Color cStatusWarnLight = Color(0xFF945705);
const Color cStatusWarnBgLight = Color(0x17945705);
const Color cStatusErrorLight = Color(0xFFB3261E);
const Color cStatusErrorBgLight = Color(0x14B3261E); // 8% wash
const Color cAccentHiLight = Color(0xFF2F7D0A);
const Color cAccentLoLight = Color(0xFF1B5C04);
const Color cRunLineLight = Color(0x800B5FC0);
const Color cOkLineLight = Color(0x8C2A7308);
const Color cWarnLineLight = Color(0x66945705);
const Color cErrorLineLight = Color(0x6BB3261E);
// 遮罩 rgba(226,230,228,.66)
const Color cScrimLight = Color(0xA8E2E6E4);

// ===== 圆角系统（NVIDIA DESIGN.md 方角："仪器面板"靠线框分层，不靠圆角）=====
// 控件（徽标/按钮/输入/菜单项）2；卡片 3；浮层 4；rFull 只留给真正的圆（状态点/头像/开关滑块）。
const double rXSmall = 2.0;
const double rSmall = 2.0;
const double rMedium = 3.0;
const double rLarge = 4.0;
const double rXLarge = 4.0;
const double rFloat = 4.0;
const double rFull = 999.0;
const double rCard = rMedium;
const double rButton = rSmall;
const double rInput = rSmall;
const double rBubble = rMedium;

// ===== 间距系统 =====
const double pXSmall = 4.0;
const double pSmall = 8.0;

/// 卡片级模块之间（结果卡 / 执行清单 / 正文 / 过程折叠）。
/// 12 在 13px 正文的回答里会读成"两块东西断开了"，10 才是一段话的呼吸。
const double pModule = 10.0;
const double pCompact = 12.0;
const double pStandard = 16.0;
const double pLarge = 20.0;
const double pXLarge = 24.0;

const double hAppBar = 48.0;

// ===== 阴影系统 =====
// 卡片无阴影：层级靠 6 档表面阶梯 + 1px 线。只有浮层（菜单/弹窗/命令面板/图表 tooltip）允许浮影。
const List<BoxShadow> shadowSm = <BoxShadow>[];
const List<BoxShadow> shadowMd = <BoxShadow>[];

/// 浮影（深色）：0 28 72 rgba(0,0,0,.72) + 0 0 0 1px rgba(0,0,0,.7)（第二道用 spread 1 画出 1px 轮廓环）。
const List<BoxShadow> shadowFloatDark = <BoxShadow>[
  BoxShadow(
    color: Color(0xB8000000), // 72%
    blurRadius: 72,
    offset: Offset(0, 28),
  ),
  BoxShadow(
    color: Color(0xB3000000), // 70%
    blurRadius: 0,
    spreadRadius: 1,
  ),
];

/// 浮影（浅色）：0 20 48 rgba(12,22,20,.18) + 0 2 6 rgba(12,22,20,.08)。
const List<BoxShadow> shadowFloatLight = <BoxShadow>[
  BoxShadow(
    color: Color(0x2E0C1614), // 18%
    blurRadius: 48,
    offset: Offset(0, 20),
  ),
  BoxShadow(
    color: Color(0x140C1614), // 8%
    blurRadius: 6,
    offset: Offset(0, 2),
  ),
];

/// 旧名保留：阴影常量不能感知主题，默认指向深色浮影；浅色请改用 `ThemeColors.shadowFloat`。
const List<BoxShadow> shadowLg = shadowFloatDark;
const List<BoxShadow> shadowXl = shadowFloatDark;

// 兼容旧名
const List<BoxShadow> shadowSmallDark = shadowSm;
const List<BoxShadow> shadowMediumDark = shadowMd;
const List<BoxShadow> shadowLargeDark = shadowFloatDark;
const List<BoxShadow> shadowXLDark = shadowFloatDark;
const List<BoxShadow> shadowSmallLight = shadowSm;
const List<BoxShadow> shadowMediumLight = shadowMd;
const List<BoxShadow> shadowLargeLight = shadowFloatLight;
const List<BoxShadow> shadowXLLight = shadowFloatLight;

// ===== 字体 =====
// UI 拉丁走 Inter（离线打包，OFL），中文/符号回落 MiSans；数字读数用等宽 Roboto Mono
// （digit advance = 0.6em，与已校准的 SFTP 列宽口径一致）。JetBrainsMono 仍注册供终端选用。
const String kFontFamily = 'Inter';
const List<String> kFontFallback = <String>['MiSans'];
const String kDisplayFontFamily = 'Inter';
const String kMonoFontFamily = 'RobotoMono';
const List<String> kMonoFontFallback = <String>['MiSans'];

const double fHero = 28.0;
const double fDisplay = 24.0;
const double fTitle = 16.0;
const double fBody = 13.0;
const double fSmall = 12.0;
const double fMono = 13.0;
const double fMicro = 11.0;
// Agent 正文（Markdown 回答主体）专用字号。与 fBody 同档：正文必须压得住
// 同一条回答里的 h2（fSubtitle 14）与行内代码（fMono 13），不能再比代码小。
// 过程证据/徽标仍走 fMicro/fMini 的 11/10 密度档，不要往这里退。
const double fAgentBody = fBody;

/// 最小文字：徽标、调色板标签。低于 10 在 Windows 上会糊。
const double fMini = 10.0;

/// 二级标题（Markdown h2 等），介于 fBody 与 fTitle 之间。
const double fSubtitle = 14.0;

// ===== 字距与数字 =====
// 单位是 em 的比值，**不是** letterSpacing 的像素值：Flutter 的 `TextStyle.letterSpacing`
// 以逻辑像素计，CSS 的 `letter-spacing: -.015em` 必须写成 `fontSize * kTrackingTitle`。
// 直接把常量当像素喂给 10px 小字会得到 0.08px（CSS 是 0.8px），宽字距标签几乎无法与正文区分；
// 喂给 16px 的 AGENTS 字标则多占 3px，400 宽分屏下 AppBar 直接溢出。
// 所有使用点一律 `fontSize * kTrackingXxx`（见 docs/ui-instrument-v4-design.md §2.3）。
/// 标题字距收紧（Inter 在 16px 以上默认偏松）：display 24 → -0.025em，title 16 → -0.015em。
const double kTrackingTitle = -0.015;
const double kTrackingDisplay = -0.025;

/// 小号大写下标签（mono 10–11.5）字距放开：0.08em，保证密集读数不粘连。
const double kTrackingCaption = 0.08;

/// 数字读数一律等宽数字，避免进度/耗时/行号跳动。
const List<FontFeature> kTabularFigures = <FontFeature>[
  FontFeature.tabularFigures(),
];

// ===== 动画 =====
// fast 110ms：悬停/按压/开关/焦点；normal 180ms：面板展开/抽屉/菜单；
// slow 300ms 只给"正在发生"（进度扫光/状态点脉冲/spinner），静止界面一律无动画。
const Duration animFast = Duration(milliseconds: 110);
const Duration animNormal = Duration(milliseconds: 180);
const Duration animSlow = Duration(milliseconds: 300);

// ===== 焦点可见（WP5a）=====
/// 键盘焦点指示的描边宽度。全站基础描边是 1px，焦点指示比基础描边加粗一档：
/// Material 3 默认焦点环 3px，落在 32px 图标按钮上会吃掉过多内边距；2px 是
/// 「1px 基础 + 1px 强调」的最小可见增量，在 32px 控件上仍能清晰分辨。
const double kFocusRingWidth = 2.0;

/// 焦点态覆盖底色（深色）：run 蓝 14%（0x24 = 36/255 ≈ 14.1%）。焦点底不高于选中态，
/// 只做「当前可操作」的轻提示。注意 cBrandBg 是 11%，不要改它。
const Color cFocusOverlay = Color(0x243A9BFF);

/// 焦点态覆盖底色（浅色）：浅色 run 蓝（0x0B5FC0）14%，与深色焦点底同档；
/// cBrandLightBg 只有 8%，不要改它。
const Color cFocusOverlayLight = Color(0x240B5FC0);

// ===== 标签颜色选项 =====
// 紫色仅在这里作为分类色存在，不再承担语义。
const List<Color> tagColors = [
  cStatusError,
  cStatusWarn,
  cGold,
  cStatusOk,
  cBrand,
  cViolet,
];
