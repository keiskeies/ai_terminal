// WP4：AI 面板空态可行动化（AiEmptyState + 终端页接线）。
//
// 设计稿 F5：原空态只有 40px 头像 + 标题 + 一行说明，用户不知道第一句话
// 可以说什么。新空态给出三个示例任务 chip，点击只把文案填进输入框、不发送。
//
// 本文件钉两件：
//  1. 组件层：三个 chip 文案完整渲染；点击回调回传对应文案；320 宽三 chip
//     折行不溢出；80 高（上下分屏最坏情况）退化为可滚动、不 RenderFlex 溢出；
//  2. 页面层：真实终端页手机 360×780 空会话里出现三枚 chip；点第一枚后
//     输入框 TextField 的文本等于该示例，且 chatItems 仍为空（没有替用户发送）。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/pages/terminal_page.dart';
import 'package:ai_terminal/providers/agent_provider.dart';
import 'package:ai_terminal/providers/terminal_provider.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/widgets/ai_empty_state.dart';
import 'package:ai_terminal/widgets/ai_prompt_input.dart';

const List<String> _examples = [
  '查看磁盘占用前十的目录',
  '查看内存占用最高的进程',
  '检查 nginx 配置是否有语法错误',
];

Future<void> _pumpEmptyState(
  WidgetTester tester, {
  required Size size,
  required ValueChanged<String> onTap,
}) async {
  addTearDown(tester.view.reset);
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1.0
    ..padding = FakeViewPadding.zero
    ..viewPadding = FakeViewPadding.zero;
  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.darkTheme,
    locale: const Locale('zh'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: SizedBox(
        width: size.width,
        height: size.height,
        child: AiEmptyState(examples: _examples, onExampleTap: onTap),
      ),
    ),
    builder: (context, child) {
      final l10n =
          Localizations.of<AppLocalizations>(context, AppLocalizations);
      if (l10n != null) L10n.setup(l10n);
      return child!;
    },
  ));
  await tester.pump();
}

/// 不起真实 PTY：只把 tab 标成已连接，让 AI 面板渲染出空态与底栏。
class _NoConnectTerminalNotifier extends TerminalNotifier {
  _NoConnectTerminalNotifier(super.ref);

  @override
  Future<TerminalTab?> connectLocalTab(
    TerminalTab tab, {
    bool? hadConnectedBefore,
    int? columns,
    int? rows,
  }) async {
    tab.status = TabStatus.connected;
    state = state.copyWith(tabs: [...state.tabs]);
    return tab;
  }
}

class _SeededAgentNotifier extends AgentNotifier {
  void seed(AgentState s) => state = s;
}

void main() {
  group('AiEmptyState 组件', () {
    testWidgets('三个示例 chip 全部渲染，点击回传对应文案', (tester) async {
      final tapped = <String>[];
      await _pumpEmptyState(tester, size: const Size(320, 600),
          onTap: tapped.add);
      expect(tester.takeException(), isNull);

      expect(find.text('试试这些'), findsOneWidget);
      for (final e in _examples) {
        expect(find.widgetWithText(ActionChip, e), findsOneWidget);
      }

      await tester.tap(find.widgetWithText(ActionChip, _examples[1]));
      await tester.pump();
      expect(tapped, [_examples[1]]);
    });

    testWidgets('320 宽：三枚 chip 折行且不溢出', (tester) async {
      await _pumpEmptyState(tester, size: const Size(320, 600),
          onTap: (_) {});
      expect(tester.takeException(), isNull);

      // 320 装不下三条单行 chip，必然折行：纵向跨度超过任意单个 chip 的高度
      final rects = [
        for (final e in _examples) tester.getRect(find.widgetWithText(ActionChip, e)),
      ];
      final distinctTops = rects.map((r) => r.top).toSet();
      expect(distinctTops.length, greaterThan(1), reason: '窄宽度下应折行而不是截断');
      for (final r in rects) {
        expect(r.left, greaterThanOrEqualTo(0));
        expect(r.right, lessThanOrEqualTo(320));
      }
    });

    testWidgets('80 高（上下分屏最坏情况）可滚动而不 RenderFlex 溢出', (tester) async {
      await _pumpEmptyState(tester, size: const Size(320, 80), onTap: (_) {});
      expect(tester.takeException(), isNull);

      final scrollable = find.byType(SingleChildScrollView);
      expect(scrollable, findsOneWidget,
          reason: '高度不够时退化为可滚动，而不是把内容裁掉');
      // 向下拖能滚到示例区（chip 初始在视口之外）
      await tester.drag(scrollable, const Offset(0, -400));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('终端页空态接线', () {
    setUp(() async {
      await SettingsDao.set('aiPanelVisible', true);
      await SettingsDao.remove('aiPanelWidthV2');
      await SettingsDao.remove('aiPanelPosition');
    });

    testWidgets('手机空会话：点击示例只填入输入框，不发送', (tester) async {
      addTearDown(tester.view.reset);
      tester.view
        ..physicalSize = const Size(360, 780)
        ..devicePixelRatio = 1.0
        ..padding = FakeViewPadding.zero
        ..viewPadding = FakeViewPadding.zero;
      final agentNotifier = _SeededAgentNotifier();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          terminalProvider.overrideWith((ref) => _NoConnectTerminalNotifier(ref)),
          agentProvider.overrideWith((ref) => agentNotifier),
        ],
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const TerminalPage(isMobileOverride: true),
          builder: (context, child) {
            final l10n =
                Localizations.of<AppLocalizations>(context, AppLocalizations);
            if (l10n != null) L10n.setup(l10n);
            return child!;
          },
        ),
      ));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect(tester.takeException(), isNull);

      expect(find.byType(AiEmptyState), findsOneWidget,
          reason: '空会话应渲染新的可行动空态');
      expect(find.text('试试这些'), findsOneWidget);
      final chips = find.byType(ActionChip);
      expect(chips, findsNWidgets(3));

      final before = agentNotifier.state.chatItems.length;
      await tester.tap(chips.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // 输入框拿到示例文案（TextField 里可见）
      final field = tester.widget<TextField>(find.descendant(
          of: find.byType(AIPromptInput), matching: find.byType(TextField)));
      expect(field.controller!.text, _examples.first);
      // 没有替用户发送：会话项数量不变
      expect(agentNotifier.state.chatItems.length, before);
      expect(agentNotifier.state.chatItems, isEmpty);

      // 「已放入 Agent 输入框」提示 1s 后自动消失，推过时长并确认无残留定时器
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 300));
    });
  });
}
