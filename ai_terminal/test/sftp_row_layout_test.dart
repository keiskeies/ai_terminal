// SFTP 文件行的宽度/截断契约（WP6）。
//
// SftpPanel 内部自建 SftpController，没有注入点，所以把行渲染抽成
// SftpFileRow（lib/widgets/sftp_file_row.dart）在此直接 pump：
//  - 320 宽面板（紧凑列宽 84）：时间显示 `12-22 14:35` 且不被省略号截断，
//    大小（含最宽的 `1023.9 MB`）完整显示；hover / 长按能看到完整时间 tooltip。
//  - 宽面板（≥380）：显示完整 `2026-12-22 14:35` 且不截断。
//  - 手机行高下限 40。
//
// flutter test 默认把度量换成 Ahem（进给宽度 = 字号），所以必须在 fake async
// 时钟之外把真实字体塞进引擎，否则「宽度够不够」量的是假字宽
// （见 test/connection_banner_render_test.dart 的同款做法）。
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/core/theme_colors.dart';
import 'package:ai_terminal/services/sftp_service.dart';
import 'package:ai_terminal/widgets/sftp_file_row.dart';

/// 面板宽 → 布局可用宽（SftpPanel.build 的 Container 左侧 1px 边框吃掉 1px，
/// 即 LayoutBuilder 拿到的 constraints.maxWidth）。
const double _panelBorder = 1;

/// ListView 左右 padding 各 6（见 SftpPanel._buildBody），行宽 = 可用宽 − 12。
const double _listPaddingX = 12;

double _contentWidthForPanel(double panelWidth) => panelWidth - _panelBorder;
double _rowWidthForPanel(double panelWidth) =>
    _contentWidthForPanel(panelWidth) - _listPaddingX;

Future<void> _loadFonts() async {
  Future<void> load(String path, String family) async {
    final bytes = Uint8List.fromList(await File(path).readAsBytes());
    await ui.loadFontFromList(bytes, fontFamily: family);
  }

  await load('assets/fonts/JetBrainsMono-Regular.ttf', 'JetBrainsMono');
  await load('assets/fonts/MiSans/MiSans-VF.ttf', 'MiSans');
}

/// 1023.9 MB：displaySize 能产出的最宽串（9 字符 `1023.9 MB`）。
const int _size1023_9MB = 1073636966; // 1023.9 * 1024 * 1024

SftpEntry _file(DateTime modified, {int size = _size1023_9MB}) => SftpEntry(
      name: 'nginx-access.log',
      path: '/var/log/nginx-access.log',
      isDirectory: false,
      size: size,
      modifiedTime: modified,
    );

double _paintWidth(String text, {required String family, double fontSize = 11}) {
  final tp = TextPainter(
    text: TextSpan(
      text: text,
      style: TextStyle(fontSize: fontSize, fontFamily: family),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  final w = tp.width;
  tp.dispose();
  return w;
}

/// 把 SftpFileRow 放进与真实面板同构的宽度链里：
/// SizedBox(面板宽) − 面板边框 1px − ListView padding 12 = 行宽。
Future<void> _pumpRow(
  WidgetTester tester,
  SftpEntry entry, {
  required double panelWidth,
  bool mobile = false,
}) async {
  final contentWidth = _contentWidthForPanel(panelWidth);
  final rowWidth = _rowWidthForPanel(panelWidth);
  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.darkTheme,
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: Padding(
          padding: const EdgeInsets.only(left: _panelBorder),
          child: SizedBox(
            width: contentWidth,
            child: Builder(builder: (context) {
              return Padding(
                padding: const EdgeInsets.symmetric(
                    horizontal: _listPaddingX / 2),
                child: SizedBox(
                  width: rowWidth,
                  child: Builder(builder: (context) {
                    return SftpFileRow(
                      entry: entry,
                      tc: ThemeColors.of(context),
                      // 与 SftpPanel._buildBody 的 LayoutBuilder 同口径：
                      // 用约束宽（而非行宽）和阈值比较
                      fullTime: sftpUseFullTimeForWidth(contentWidth),
                      mobile: mobile,
                    );
                  }),
                ),
              );
            }),
          ),
        ),
      ),
    ),
  ));
}

RenderParagraph _paragraphOf(WidgetTester tester, String text) {
  final finder = find.text(text);
  expect(finder, findsOneWidget, reason: '未找到文本 "$text"');
  return tester.renderObject<RenderParagraph>(finder);
}

void main() {
  setUpAll(() async {
    await _loadFonts();
  });

  group('真实字体度量与列宽推导', () {
    test('JetBrainsMono 11px 进给宽度 = 6.6px/字符（不是 Ahem 的 11px）', () {
      // 4 × 6.6 = 26.4；Ahem 下会是 44
      expect(_paintWidth('0000', family: 'JetBrainsMono'),
          closeTo(26.4, 0.2));
    });

    test('列宽常量覆盖真实字符串宽度，旧列宽 76/58 不够', () {
      final full = _paintWidth('2026-12-22 14:35', family: 'JetBrainsMono');
      final compact = _paintWidth('12-22 14:35', family: 'JetBrainsMono');
      final crossYear = _paintWidth('2025-12-31', family: 'JetBrainsMono');
      final size = _paintWidth('1023.9 MB', family: 'JetBrainsMono');

      expect(full, lessThan(kSftpTimeColWidthFull));
      expect(compact, lessThan(kSftpTimeColWidthCompact));
      expect(crossYear, lessThan(kSftpTimeColWidthCompact));
      expect(size, lessThan(kSftpSizeColWidth));

      // 旧值都放不下：完整串 ~105.6px > 76；紧凑串 ~72.6px + 余量；大小 9 字符 ~59.4px > 58
      expect(full, greaterThan(76));
      expect(size, greaterThan(58));
      // 完整串放不进紧凑列宽 → 窄面板必须换紧凑串
      expect(full, greaterThan(kSftpTimeColWidthCompact));
    });

    test('阈值切分：320/240 紧凑，380 起完整', () {
      expect(sftpUseFullTimeForWidth(320), isFalse);
      expect(sftpUseFullTimeForWidth(240), isFalse);
      expect(sftpUseFullTimeForWidth(379), isFalse);
      expect(sftpUseFullTimeForWidth(380), isTrue);
      expect(sftpUseFullTimeForWidth(600), isTrue);
    });

    test('320 宽面板：名称列仍 ≥ 9 个汉字（~99px）', () {
      // 非名称固定占用 = 行内左右 padding 12 + 图标 15 + 图标后 6 + 大小前 4
      //   + 大小列 64 + 时间前 6 + 紧凑时间列 84 = 191
      // 名称列 = 320 − 1(面板边框) − 12(列表 padding) − 191 = 116px
      const fixed = 12 + 15 + 6 + 4 + kSftpSizeColWidth + 6 +
          kSftpTimeColWidthCompact;
      const nameWidth = 320 - 1 - 12 - fixed;
      expect(nameWidth, greaterThanOrEqualTo(110));
      final nineHan = _paintWidth('中中中中中中中中中',
          family: 'MiSans');
      expect(nineHan, lessThanOrEqualTo(nameWidth));
    });
  });

  group('320 宽面板（默认嵌入宽度）→ 紧凑时间列 84', () {
    testWidgets('时间 `12-22 14:35` 完整出现、不截断；大小完整；tooltip 给完整串',
        (tester) async {
      final entry = _file(DateTime(DateTime.now().year, 12, 22, 14, 35));
      await _pumpRow(tester, entry, panelWidth: 320);

      final compact = entry.displayModifiedTimeCompact;
      expect(compact, matches(RegExp(r'^\d{2}-\d{2} \d{2}:\d{2}$')));
      expect(find.text(compact), findsOneWidget);
      expect(find.textContaining('…'), findsNothing);

      // 大小：最宽合法串完整显示
      expect(entry.displaySize, '1023.9 MB');
      expect(find.text('1023.9 MB'), findsOneWidget);

      // 文本节点确为单行省略号形态；「没截断」的判据是它被分配到的列宽
      // ≥ 真实字体自然宽度（→ 文本盒不溢出列 → ellipsis 不触发），
      // 且外层 SizedBox 宽 == 常量列宽。
      final timePara = _paragraphOf(tester, compact);
      expect(timePara.overflow, TextOverflow.ellipsis);
      expect(timePara.textSize.width,
          lessThanOrEqualTo(tester.getSize(find.text(compact)).width));
      expect(tester.getSize(find.text(compact)).width,
          kSftpTimeColWidthCompact);
      final sizePara = _paragraphOf(tester, '1023.9 MB');
      expect(sizePara.textSize.width,
          lessThanOrEqualTo(tester.getSize(find.text('1023.9 MB')).width));
      expect(tester.getSize(find.text('1023.9 MB')).width, kSftpSizeColWidth);
      expect(tester.takeException(), isNull);

      // Tooltip：时间 tooltip 是完整 `YYYY-MM-DD HH:MM`，大小也有完整文本 tooltip
      final tooltipMessages = tester
          .widgetList<Tooltip>(find.byType(Tooltip))
          .map((t) => t.message)
          .toList();
      expect(tooltipMessages, contains(entry.displayModifiedTime));
      expect(tooltipMessages, contains('1023.9 MB'));
      expect(entry.displayModifiedTime, contains('12-22 14:35'));
    });

    testWidgets('跨年文件显示 `YYYY-MM-DD`，tooltip 仍是完整串', (tester) async {
      final entry = _file(DateTime(DateTime.now().year - 1, 12, 31, 23, 59));
      await _pumpRow(tester, entry, panelWidth: 320);

      final compact = entry.displayModifiedTimeCompact;
      expect(compact, matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
      expect(find.text(compact), findsOneWidget);
      final para = _paragraphOf(tester, compact);
      expect(para.textSize.width,
          lessThanOrEqualTo(tester.getSize(find.text(compact)).width));

      final tooltipMessages = tester
          .widgetList<Tooltip>(find.byType(Tooltip))
          .map((t) => t.message)
          .toList();
      expect(tooltipMessages, contains(entry.displayModifiedTime));
    });

    testWidgets('空修改时间与目录行显示 --，tooltip 也是 --', (tester) async {
      // 目录：大小与时间都显示 --（非目录 size=0 是 `0 B`）
      final entry = SftpEntry(
        name: 'no-time',
        path: '/tmp/no-time',
        isDirectory: true,
      );
      await _pumpRow(tester, entry, panelWidth: 320);
      expect(find.text('--'), findsNWidgets(2));
      final tooltipMessages = tester
          .widgetList<Tooltip>(find.byType(Tooltip))
          .map((t) => t.message)
          .toList();
      expect(tooltipMessages.where((m) => m == '--').length, 2);

      // 文件：时间 --，大小 `0 B`
      await _pumpRow(
        tester,
        SftpEntry(
          name: 'no-time-file',
          path: '/tmp/no-time-file',
          isDirectory: false,
          size: 0,
        ),
        panelWidth: 320,
      );
      expect(find.text('--'), findsOneWidget);
      expect(find.text('0 B'), findsOneWidget);
    });
  });

  group('宽面板（≥380）→ 完整时间列 112', () {
    testWidgets('显示完整 `2026-12-22 14:35` 且不截断', (tester) async {
      final entry = _file(DateTime(2026, 12, 22, 14, 35));
      await _pumpRow(tester, entry, panelWidth: 400);

      expect(find.text('2026-12-22 14:35'), findsOneWidget);
      final para = _paragraphOf(tester, '2026-12-22 14:35');
      expect(para.overflow, TextOverflow.ellipsis);
      // 文本节点分到的宽 == 完整列宽 112 ≥ 真实自然宽度 ~105.6 → 不截断
      expect(tester.getSize(find.text('2026-12-22 14:35')).width,
          kSftpTimeColWidthFull);
      expect(para.textSize.width,
          lessThanOrEqualTo(tester.getSize(find.text('2026-12-22 14:35')).width));
      expect(tester.takeException(), isNull);
    });

    testWidgets('阈值按面板内容宽（含 1px 边框内侧）判定：379 紧凑、380 完整', (tester) async {
      final entry = _file(DateTime(2026, 12, 22, 14, 35));

      // 面板宽 380 → 内容宽 379 → 紧凑
      await _pumpRow(tester, entry, panelWidth: 380);
      expect(find.text(entry.displayModifiedTime), findsNothing);
      expect(find.text(entry.displayModifiedTimeCompact), findsOneWidget);

      // 面板宽 381 → 内容宽 380 → 完整
      await _pumpRow(tester, entry, panelWidth: 381);
      expect(find.text(entry.displayModifiedTime), findsOneWidget);
    });
  });

  group('手机尺寸', () {
    testWidgets('行高下限：桌面 30，手机 40', (tester) async {
      final entry = _file(DateTime(2026, 12, 22, 14, 35));

      await _pumpRow(tester, entry, panelWidth: 360, mobile: false);
      final desktopH = tester.getSize(find.byType(InkWell).first).height;
      expect(desktopH, greaterThanOrEqualTo(kSftpRowMinHeightDesktop));
      expect(desktopH, lessThan(kSftpRowMinHeightMobile));

      await _pumpRow(tester, entry, panelWidth: 360, mobile: true);
      final mobileH = tester.getSize(find.byType(InkWell).first).height;
      expect(mobileH, greaterThanOrEqualTo(kSftpRowMinHeightMobile));
    });
  });
}
