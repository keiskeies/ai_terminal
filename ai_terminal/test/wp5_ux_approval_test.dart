// WP5 交互与可访问性：批准态仍可停止/暂停（360×640 窄视口无 overflow）、
// 批准条按钮命中区 ≥ 40、设置搜索清除 ✕ 键盘可达、主机不存在返回不偷偷建本地终端。
//
// 之前 WP5 的改动只有 bottom_stack_budget_test 的 780 宽预算断言，本文件补上
// 360×640 窄视口、命中区、键盘、返回键四条验收。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/models/agent_model.dart';
import 'package:ai_terminal/models/agent_state.dart';
import 'package:ai_terminal/pages/terminal_page.dart';
import 'package:ai_terminal/providers/agent_provider.dart';
import 'package:ai_terminal/providers/terminal_provider.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/widgets/operation_sheet.dart';
import 'package:ai_terminal/widgets/settings_search_field.dart';

class _NoConnectTerminalNotifier extends TerminalNotifier {
  _NoConnectTerminalNotifier(super.ref);

  int registerLocalCalls = 0;
  int connectLocalCalls = 0;

  @override
  TerminalTab? registerLocalTab() {
    registerLocalCalls++;
    return super.registerLocalTab();
  }

  @override
  Future<TerminalTab?> connectLocalTab(
    TerminalTab tab, {
    bool? hadConnectedBefore,
    int? columns,
    int? rows,
  }) async {
    connectLocalCalls++;
    tab.status = TabStatus.connected;
    state = state.copyWith(tabs: [...state.tabs]);
    return tab;
  }
}

class _SpyAgentNotifier extends AgentNotifier {
  int cancelCalls = 0;
  int pauseCalls = 0;

  void seed(AgentState s) => state = s;

  @override
  void cancel() {
    cancelCalls++;
    state = state.copyWith(
      status: AgentStatus.cancelled,
      clearPendingConfirm: true,
    );
  }

  @override
  void pause() {
    pauseCalls++;
    state = state.copyWith(status: AgentStatus.paused);
  }
}

AgentState _waitingConfirmState() {
  final now = DateTime.now();
  return AgentState(
    status: AgentStatus.waitingConfirm,
    pendingConfirmCommand: 'rm -rf /var/log/old/*.log',
    currentTask: AgentTask(
      id: 'task-wp5',
      goal: '清理磁盘并升级 nginx 配置',
      currentStep: '清理旧日志',
      phase: '执行变更',
      status: AgentStatus.waitingConfirm,
      createdAt: now.subtract(const Duration(seconds: 20)),
      elapsedSeconds: 20,
      successCount: 1,
    ),
  );
}

Future<({_SpyAgentNotifier agent, _NoConnectTerminalNotifier terminal, double width})>
    _pumpTerminal(WidgetTester tester, {required Size size, String? hostId, AgentState? seed}) async {
  addTearDown(tester.view.reset);
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1.0
    ..padding = FakeViewPadding.zero
    ..viewPadding = FakeViewPadding.zero;
  final agent = _SpyAgentNotifier();
  _NoConnectTerminalNotifier? terminalHolder;
  // AgentNotifier() 不接受外部 ref；用 overrideWith 注入同一实例（与 bottom_stack 测试一致）。
  await tester.pumpWidget(ProviderScope(
    overrides: [
      terminalProvider.overrideWith(
          (ref) => terminalHolder = _NoConnectTerminalNotifier(ref)),
      agentProvider.overrideWith((ref) => agent),
    ],
    child: MaterialApp(
      theme: AppTheme.darkTheme,
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: TerminalPage(isMobileOverride: hostId == null, hostId: hostId),
      builder: (context, child) {
        final l10n = Localizations.of<AppLocalizations>(context, AppLocalizations);
        if (l10n != null) L10n.setup(l10n);
        return child!;
      },
    ),
  ));
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
  if (seed != null) {
    agent.seed(seed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }
  return (agent: agent, terminal: terminalHolder!, width: size.width);
}

void main() {
  setUp(() async {
    // 与 bottom_stack_budget_test 一致：测试环境 DbInit 未初始化，仅写内存缓存。
    await SettingsDao.set('aiPanelVisible', true);
    await SettingsDao.remove('aiPanelWidthV2');
    await SettingsDao.remove('aiPanelPosition');
  });

  group('WP5 批准态：360×640 窄视口仍可停止/暂停', () {
    testWidgets('批准条两键命中区 ≥ 40，运行条仍可见且无 overflow', (tester) async {
      await _pumpTerminal(tester, size: const Size(360, 640), seed: _waitingConfirmState());
      expect(tester.takeException(), isNull, reason: '360×640 批准态不得 overflow');

      // 批准条钉底：确认 / 取消 都在
      expect(find.text('确认执行'), findsOneWidget);
      expect(find.text('取消'), findsWidgets);
      for (final label in ['确认执行', '取消']) {
        final text = find.text(label).first;
        final hit = find.ancestor(of: text, matching: find.byType(GestureDetector)).first;
        final s = tester.getSize(hit);
        expect(s.height, greaterThanOrEqualTo(40), reason: '$label 命中区高度 $s < 40');
        expect(s.width, greaterThanOrEqualTo(40), reason: '$label 命中区宽度 $s < 40');
      }

      // 批准态下运行条仍在：暂停 / 停止唯一入口
      expect(find.byType(LiveOperationBar), findsOneWidget);
      expect(find.byTooltip('暂停'), findsOneWidget);
      expect(find.byTooltip('停止'), findsOneWidget);
      final icons = find.descendant(
        of: find.byType(LiveOperationBar),
        matching: find.byType(IconButton),
      );
      expect(icons, findsWidgets);
      for (final e in icons.evaluate()) {
        final size = tester.getSize(find.byWidget(e.widget));
        expect(size.height, greaterThanOrEqualTo(40), reason: '运行条按钮 $size 高度不足 40');
      }
    });

    testWidgets('批准态点停止 → cancel() 被调用并退出确认态', (tester) async {
      final ctx = await _pumpTerminal(tester, size: const Size(360, 640), seed: _waitingConfirmState());
      await tester.tap(find.byTooltip('停止'));
      await tester.pump();
      expect(ctx.agent.cancelCalls, 1, reason: '停止必须走 AgentNotifier.cancel()');
      expect(find.text('确认执行'), findsNothing, reason: '取消后批准条退出');
      expect(tester.takeException(), isNull);
    });

    testWidgets('批准态点暂停 → pause() 被调用，任务仍在运行条里', (tester) async {
      final ctx = await _pumpTerminal(tester, size: const Size(360, 640), seed: _waitingConfirmState());
      await tester.tap(find.byTooltip('暂停'));
      await tester.pump();
      expect(ctx.agent.pauseCalls, 1);
      expect(find.byType(LiveOperationBar), findsOneWidget);
    });
  });

  group('WP5 设置搜索清除 ✕ 键盘可达', () {
    testWidgets('✕ 是 IconButton（≥40），Tab+Enter 能清空查询', (tester) async {
      final controller = TextEditingController(text: '超时');
      final focusNode = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focusNode.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme,
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SettingsSearchField(
            controller: controller,
            focusNode: focusNode,
            onChanged: (_) {},
          ),
        ),
      ));
      await tester.pump();
      final btn = find.byType(IconButton);
      expect(btn, findsOneWidget, reason: '✕ 必须是 IconButton（可聚焦 + 语义按钮）');
      final s = tester.getSize(btn);
      expect(s.height, greaterThanOrEqualTo(40), reason: '清除 ✕ 高度 $s < 40');
      expect(s.width, greaterThanOrEqualTo(40), reason: '清除 ✕ 宽度 $s < 40');
      expect(find.byTooltip('清除搜索'), findsOneWidget);

      // 真实 Tab 遍历：从 TextField 起按 Tab 直到焦点落到清除按钮，再按 Enter。
      await tester.tap(find.byType(TextField));
      await tester.pump();
      var cleared = false;
      for (var i = 0; i < 12 && !cleared; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        if (controller.text.isEmpty) cleared = true;
      }
      // 再容忍一次 Space 激活（IconButton 同时接受 Enter/Space）。
      if (!cleared) {
        for (var i = 0; i < 12 && !cleared; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.space);
          await tester.pump();
          if (controller.text.isEmpty) cleared = true;
        }
      }
      expect(cleared, isTrue, reason: 'Tab 必须能走到清除按钮并用键盘激活');
      expect(find.byType(IconButton), findsNothing, reason: '清空后 ✕ 消失');
    });
  });

  group('WP5 主机不存在返回', () {
    testWidgets('点「返回」不创建本地终端，只清掉提示', (tester) async {
      final ctx = await _pumpTerminal(
        tester,
        size: const Size(360, 640),
        hostId: 'missing-host-wp5',
      );
      expect(find.text('主机不存在'), findsOneWidget);
      await tester.tap(find.text('返回'));
      // AnimatedSwitcher 淡出旧占位要 200ms，多推几帧再断言。
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(ctx.terminal.registerLocalCalls, 0, reason: '返回不得偷偷 registerLocalTab');
      expect(ctx.terminal.connectLocalCalls, 0, reason: '返回不得偷偷 connectLocalTab');
      expect(find.text('主机不存在'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}