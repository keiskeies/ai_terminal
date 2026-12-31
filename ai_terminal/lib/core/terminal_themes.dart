import 'package:flutter/painting.dart';
import 'package:xterm/xterm.dart' as xterm;

/// 终端配色预设（P2「主题自定义」的配色部分）。
///
/// 只做预设不做自由取色：终端配色真正难的是 16 色 ANSI + 前景/背景/光标/选区
/// 之间的对比度平衡，让用户逐个调的结果通常是不能看。预设来自业界通用方案，
/// 暗色与亮色分别设计。
///
/// 亮色变体可以缺省（`light == null`）——那些本来就是暗色方案的配色
/// （One Dark / Dracula / Gruvbox）没有可靠的亮色版本，缺省即回落到内置亮色，
/// 比硬造一套低对比度的假亮色好。
class TerminalPalette {
  const TerminalPalette({
    required this.id,
    required this.labelZh,
    required this.labelEn,
    required this.dark,
    this.light,
  });

  final String id;
  final String labelZh;
  final String labelEn;

  final xterm.TerminalTheme dark;

  /// 亮色变体；为 null 表示此配色只有暗色版本
  final xterm.TerminalTheme? light;

  String label({required bool isZh}) => isZh ? labelZh : labelEn;
}

/// 内置默认配色（v4 工业仪表色系），同时是未知/未设置 id 的回落值。
const String kDefaultTerminalPalette = 'default';

/// v4「工业仪表」默认终端配色（深色）：底 = inset #020404；前景/ANSI 取自
/// docs/design/ui-redesign-v4.html 的 --term-* 与语义色，并保证每个 ANSI 色在底上
/// 对比 ≥ 5.2（foreground 17.29 / brightBlack 5.25 / cyan 7.16 / red 6.81 / green 11.35）。
const _appDark = xterm.TerminalTheme(
  cursor: Color(0xFF93D61F), // accentHi：提示符/光标强调（仅装饰）
  selection: Color(0x4D93D61F), // accentHi 30%
  foreground: Color(0xFFE6EDEA),
  background: Color(0xFF020404), // inset
  black: Color(0xFF1E2422),
  red: Color(0xFFFF5C61), // error
  green: Color(0xFF8FD41A), // --term-green
  yellow: Color(0xFFF0A93A), // warn
  blue: Color(0xFF6FB8FF), // --term-blue / runHi
  magenta: Color(0xFFD98AD9),
  cyan: Color(0xFF3A9BFF), // --term-cyan / run
  white: Color(0xFFE6EDEA),
  brightBlack: Color(0xFF75847F), // --term-dim
  brightRed: Color(0xFFFF8589),
  brightGreen: Color(0xFF93D61F), // accentHi
  brightYellow: Color(0xFFFFC46B),
  brightBlue: Color(0xFF9CCBFF),
  brightMagenta: Color(0xFFE9A8E9),
  brightCyan: Color(0xFF6FB8FF),
  brightWhite: Color(0xFFFFFFFF),
  // 搜索命中：run 蓝 20% / 34% 叠在 inset 上（文字对比 10.2+）。
  searchHitBackground: Color(0xFF0D2236),
  searchHitBackgroundCurrent: Color(0xFF153759),
  searchHitForeground: Color(0xFFF2F6F4),
);

/// v4 默认终端配色（浅色）：底 = 代码块底 #E8ECEA；ANSI 色对底对比均 ≥ 4.5
/// （green 4.96 / yellow 5.35 / blue·cyan 5.16 / red 5.48 / brightMagenta 穿过 4.5）。
const _appLight = xterm.TerminalTheme(
  cursor: Color(0xFF2F7D0A), // accentHi light
  selection: Color(0x332F7D0A),
  foreground: Color(0xFF18201E), // --term-fg
  background: Color(0xFFE8ECEA), // cTerminalBgLight
  black: Color(0xFF1E2422),
  red: Color(0xFFB3261E), // error light
  green: Color(0xFF2A7308), // ok light
  yellow: Color(0xFF8A5206), // --term-yellow
  blue: Color(0xFF0B5FC0), // --term-cyan / run light
  magenta: Color(0xFF8A2F8A),
  cyan: Color(0xFF0B5FC0),
  white: Color(0xFF4A5552),
  brightBlack: Color(0xFF5C6A66), // --term-dim（4.75）
  brightRed: Color(0xFFC23028),
  brightGreen: Color(0xFF2A7308),
  brightYellow: Color(0xFF9A5B06),
  brightBlue: Color(0xFF1F5FA8), // --term-blue
  brightMagenta: Color(0xFF7F2F7F),
  brightCyan: Color(0xFF0E6E8A),
  brightWhite: Color(0xFF0E1312),
  // 搜索命中：run 蓝 12% / 20% 叠在底上（文字对比 11.1）。
  searchHitBackground: Color(0xFFCDDBE5),
  searchHitBackgroundCurrent: Color(0xFFBCD0E2),
  searchHitForeground: Color(0xFF0E1312),
);

const _oneDark = xterm.TerminalTheme(
  cursor: Color(0xFFABB2BF),
  selection: Color(0x4D528BFF),
  foreground: Color(0xFFABB2BF),
  background: Color(0xFF282C34),
  black: Color(0xFF3F4451),
  red: Color(0xFFE06C75),
  green: Color(0xFF98C379),
  yellow: Color(0xFFE5C07B),
  blue: Color(0xFF61AFEF),
  magenta: Color(0xFFC678DD),
  cyan: Color(0xFF56B6C2),
  white: Color(0xFFABB2BF),
  brightBlack: Color(0xFF5C6370),
  brightRed: Color(0xFFFF8C94),
  brightGreen: Color(0xFFB5E08C),
  brightYellow: Color(0xFFF0D599),
  brightBlue: Color(0xFF8CC7FF),
  brightMagenta: Color(0xFFDE9CF0),
  brightCyan: Color(0xFF7ED4DE),
  brightWhite: Color(0xFFFFFFFF),
  searchHitBackground: Color(0xFF3A4049),
  searchHitBackgroundCurrent: Color(0xFF464E59),
  searchHitForeground: Color(0xFFEEF1F5),
);

const _dracula = xterm.TerminalTheme(
  cursor: Color(0xFFF8F8F2),
  selection: Color(0x4D62728D),
  foreground: Color(0xFFF8F8F2),
  background: Color(0xFF282A36),
  black: Color(0xFF21222C),
  red: Color(0xFFFF555F),
  green: Color(0xFF50FA7B),
  yellow: Color(0xFFF1FA8C),
  blue: Color(0xFFBD93F9),
  magenta: Color(0xFFFF79C6),
  cyan: Color(0xFF8BE9FD),
  white: Color(0xFFF8F8F2),
  brightBlack: Color(0xFF6272A4),
  brightRed: Color(0xFFFF6E6E),
  brightGreen: Color(0xFF69FF94),
  brightYellow: Color(0xFFFFF1A3),
  brightBlue: Color(0xFFD6ACFF),
  brightMagenta: Color(0xFFFFA8D6),
  brightCyan: Color(0xFFA4FFFF),
  brightWhite: Color(0xFFFFFFFF),
  searchHitBackground: Color(0xFF44475A),
  searchHitBackgroundCurrent: Color(0xFF4F5368),
  searchHitForeground: Color(0xFFF8F8F2),
);

const _solarizedDark = xterm.TerminalTheme(
  cursor: Color(0xFF93A1A1),
  selection: Color(0x4D586E78),
  foreground: Color(0xFF93A1A1),
  background: Color(0xFF002B36),
  black: Color(0xFF073642),
  red: Color(0xFFDC322F),
  green: Color(0xFF859900),
  yellow: Color(0xFFB58900),
  blue: Color(0xFF268BD2),
  magenta: Color(0xFFD33682),
  cyan: Color(0xFF2AA198),
  white: Color(0xFFEEE8D5),
  brightBlack: Color(0xFF586E75),
  brightRed: Color(0xFFCB4B16),
  brightGreen: Color(0xFF586E75),
  brightYellow: Color(0xFF657B83),
  brightBlue: Color(0xFF839496),
  brightMagenta: Color(0xFF6C71C4),
  brightCyan: Color(0xFF93A1A1),
  brightWhite: Color(0xFFFDF6E3),
  searchHitBackground: Color(0xFF074654),
  searchHitBackgroundCurrent: Color(0xFF0A5566),
  searchHitForeground: Color(0xFFEEE8D5),
);

const _solarizedLight = xterm.TerminalTheme(
  cursor: Color(0xFF586E75),
  selection: Color(0x3393A1A1),
  foreground: Color(0xFF657B83),
  background: Color(0xFFFDF6E3),
  black: Color(0xFF073642),
  red: Color(0xFFDC322F),
  green: Color(0xFF859900),
  yellow: Color(0xFFB58900),
  blue: Color(0xFF268BD2),
  magenta: Color(0xFFD33682),
  cyan: Color(0xFF2AA198),
  white: Color(0xFFEEE8D5),
  brightBlack: Color(0xFF93A1A1),
  brightRed: Color(0xFFCB4B16),
  brightGreen: Color(0xFF586E75),
  brightYellow: Color(0xFF657B83),
  brightBlue: Color(0xFF839496),
  brightMagenta: Color(0xFF6C71C4),
  brightCyan: Color(0xFF93A1A1),
  brightWhite: Color(0xFFFDF6E3),
  searchHitBackground: Color(0xFFEEE0B7),
  searchHitBackgroundCurrent: Color(0xFFE5D6A9),
  searchHitForeground: Color(0xFF073642),
);

const _gruvbox = xterm.TerminalTheme(
  cursor: Color(0xFFEBDBB2),
  selection: Color(0x4D665C43),
  foreground: Color(0xFFEBDBB2),
  background: Color(0xFF282828),
  black: Color(0xFF3C3836),
  red: Color(0xFFFB4934),
  green: Color(0xFFB8BB26),
  yellow: Color(0xFFFABD2F),
  blue: Color(0xFF83A598),
  magenta: Color(0xFFD3869B),
  cyan: Color(0xFF8EC07C),
  white: Color(0xFFEBDBB2),
  brightBlack: Color(0xFF928374),
  brightRed: Color(0xFFF07178),
  brightGreen: Color(0xFFCABB24),
  brightYellow: Color(0xFFFCE195),
  brightBlue: Color(0xFF8ECAE0),
  brightMagenta: Color(0xFFE8A9BF),
  brightCyan: Color(0xFFA9D6A0),
  brightWhite: Color(0xFFFBF4C5),
  searchHitBackground: Color(0xFF3C3836),
  searchHitBackgroundCurrent: Color(0xFF504945),
  searchHitForeground: Color(0xFFFDF9E4),
);

const _catppuccinMocha = xterm.TerminalTheme(
  cursor: Color(0xFFD9E0EE),
  selection: Color(0x4D585B70),
  foreground: Color(0xFFCDD6F4),
  background: Color(0xFF1E1E2E),
  black: Color(0xFF45475A),
  red: Color(0xFFF38BA8),
  green: Color(0xFFA6E3A1),
  yellow: Color(0xFFF9E2AF),
  blue: Color(0xFF89B4FA),
  magenta: Color(0xFFF5C2E7),
  cyan: Color(0xFF94E2D5),
  white: Color(0xFFBAC2DE),
  brightBlack: Color(0xFF585B70),
  brightRed: Color(0xFFF5B4C4),
  brightGreen: Color(0xFFC3EFC0),
  brightYellow: Color(0xFFFBECCB),
  brightBlue: Color(0xFFB0CCFD),
  brightMagenta: Color(0xFFFADDF3),
  brightCyan: Color(0xFFBAEEE4),
  brightWhite: Color(0xFFF5E9F0),
  searchHitBackground: Color(0xFF313244),
  searchHitBackgroundCurrent: Color(0xFF45475A),
  searchHitForeground: Color(0xFFCDD6F4),
);

const _tokyoNight = xterm.TerminalTheme(
  cursor: Color(0xFFC0CAF5),
  selection: Color(0x4D28345A),
  foreground: Color(0xFFC0CAF5),
  background: Color(0xFF1A1B26),
  black: Color(0xFF15161E),
  red: Color(0xFFF7768E),
  green: Color(0xFF9ECE6A),
  yellow: Color(0xFFE0AF68),
  blue: Color(0xFF7AA2F7),
  magenta: Color(0xFFBB9AF7),
  cyan: Color(0xFF7DCFFF),
  white: Color(0xFFA9B1D6),
  brightBlack: Color(0xFF414868),
  brightRed: Color(0xFFF98FA1),
  brightGreen: Color(0xFFB5D98A),
  brightYellow: Color(0xFFE8C583),
  brightBlue: Color(0xFF96B7FA),
  brightMagenta: Color(0xFFCEB3F9),
  brightCyan: Color(0xFF9CD9FF),
  brightWhite: Color(0xFFC0CAF5),
  searchHitBackground: Color(0xFF283457),
  searchHitBackgroundCurrent: Color(0xFF2F3D66),
  searchHitForeground: Color(0xFFC0CAF5),
);

const _nord = xterm.TerminalTheme(
  cursor: Color(0xFFD8DEE9),
  selection: Color(0x4D434C5E),
  foreground: Color(0xFFD8DEE9),
  background: Color(0xFF2E3440),
  black: Color(0xFF3B4252),
  red: Color(0xFFBF616A),
  green: Color(0xFFA3BE8C),
  yellow: Color(0xFFEBCB8B),
  blue: Color(0xFF81A1C1),
  magenta: Color(0xFFB48EAD),
  cyan: Color(0xFF88C0D0),
  white: Color(0xFFE5E9F0),
  brightBlack: Color(0xFF4C566A),
  brightRed: Color(0xFFD08789),
  brightGreen: Color(0xFFB7CBA6),
  brightYellow: Color(0xFFF0D9A6),
  brightBlue: Color(0xFF9CB7D3),
  brightMagenta: Color(0xFFC9ACCB),
  brightCyan: Color(0xFFA3D4E0),
  brightWhite: Color(0xFFECEFF4),
  searchHitBackground: Color(0xFF3B4252),
  searchHitBackgroundCurrent: Color(0xFF434C5E),
  searchHitForeground: Color(0xFFECEFF4),
);

/// 可选配色（按设置页展示顺序）。
const List<TerminalPalette> kTerminalPalettes = [
  TerminalPalette(
    id: kDefaultTerminalPalette,
    labelZh: '默认（仪表）',
    labelEn: 'Default (Instrument)',
    dark: _appDark,
    light: _appLight,
  ),
  TerminalPalette(
    id: 'one-dark',
    labelZh: 'One Dark',
    labelEn: 'One Dark',
    dark: _oneDark,
  ),
  TerminalPalette(
    id: 'dracula',
    labelZh: 'Dracula',
    labelEn: 'Dracula',
    dark: _dracula,
  ),
  TerminalPalette(
    id: 'solarized',
    labelZh: 'Solarized',
    labelEn: 'Solarized',
    dark: _solarizedDark,
    light: _solarizedLight,
  ),
  TerminalPalette(
    id: 'gruvbox',
    labelZh: 'Gruvbox',
    labelEn: 'Gruvbox',
    dark: _gruvbox,
  ),
  TerminalPalette(
    id: 'catppuccin-mocha',
    labelZh: 'Catppuccin Mocha',
    labelEn: 'Catppuccin Mocha',
    dark: _catppuccinMocha,
  ),
  TerminalPalette(
    id: 'tokyo-night',
    labelZh: 'Tokyo Night',
    labelEn: 'Tokyo Night',
    dark: _tokyoNight,
  ),
  TerminalPalette(
    id: 'nord',
    labelZh: 'Nord',
    labelEn: 'Nord',
    dark: _nord,
  ),
];

/// 按 id 取配色；未设置或未知 id 回落到默认，绝不抛异常
/// （设置项可能被旧版本写成任意值，配色拿不到不能把终端搞崩）。
TerminalPalette terminalPaletteById(String? id) {
  for (final p in kTerminalPalettes) {
    if (p.id == id) return p;
  }
  return kTerminalPalettes.first;
}

/// 解析实际生效的主题：亮色模式下若该配色没有亮色变体，回落到内置亮色。
xterm.TerminalTheme resolveTerminalTheme({
  required String? paletteId,
  required bool isLight,
}) {
  final palette = terminalPaletteById(paletteId);
  if (!isLight) return palette.dark;
  return palette.light ?? kTerminalPalettes.first.light!;
}

/// 配色卡片上的色板预览：8 个基础 ANSI 色。纯函数便于单测。
List<Color> paletteSwatches(TerminalPalette palette, {required bool isLight}) {
  final theme = isLight ? (palette.light ?? _appLight) : palette.dark;
  return [
    theme.black,
    theme.red,
    theme.green,
    theme.yellow,
    theme.blue,
    theme.magenta,
    theme.cyan,
    theme.white,
  ];
}
