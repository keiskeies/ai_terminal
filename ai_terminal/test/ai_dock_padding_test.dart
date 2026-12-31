// 底坞四边留白统一（v4 走查回归）。
//
// 用户截图指出「上下左右的边距还是不一致」：当时实测（2× 截图 ÷ 2）是
// 上 10 / 下 10 / 右 14 / 左 16 —— 纵向沿用方案页 `.dock` 的 10，横向 14，
// 而分隔线居中在 5px 热区里又在面板左侧留出 2dp 死边（线到面板边 2dp），
// 左内边距 14 看成 16；输入框里 26 高的权限/模型 chip 又比 30 高的发送键
// 上下各内缩 2，底边离内壁 12 vs 发送键 10。
//
// 本文件在真实终端页（1280×800 桌面右列布局）上钉住：
//  1. 分隔线贴面板侧：线右缘 → 输入框左缘 = 输入框右缘 → 窗口右缘 = 14；
//  2. 坞顶到工具栏、工具栏到输入框、输入框到窗口底 = 14（与左右同档）；
//  3. 输入框内四边 10：文字区上/左、控件行下/右都是 10；
//  4. 权限 chip / 模型 chip / 发送键同高 30，底边齐平（不再一高一矮）。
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
import 'package:ai_terminal/widgets/ai_prompt_input.dart';
import 'package:ai_terminal/widgets/permission_mode_selector.dart';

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

class _SeededAgentNotifier extends AgentNotifier {}

/// 底栏容器：包住 `AIPromptInput`、带顶边线的 BoxDecoration（`_buildBottomBar`）。
Finder _bottomBarFinder() {
  return find.ancestor(
    of: find.byType(AIPromptInput),
    matching: find.byWidgetPredicate((w) {
      if (w is! Container) return false;
      final deco = w.decoration;
      if (deco is! BoxDecoration) return false;
      final border = deco.border;
      if (border is! Border) return false;
      return border.top.style != BorderStyle.none && border.top.width > 0;
    }),
  );
}

/// 固定高 30、带描边的容器（胶囊 / chip / 发送键这类控件）。
Finder _borderedBoxOfHeight(Finder of, double height) {
  return find.ancestor(
    of: of,
    matching: find.byWidgetPredicate((w) {
      if (w is! Container) return false;
      if (w.constraints?.maxHeight != height) return false;
      final deco = w.decoration;
      return deco is BoxDecoration && deco.border != null;
    }),
  );
}

void main() {
  testWidgets('桌面 1280×800：底坞四边留白同为 14，输入框内四边同为 10', (tester) async {
    await SettingsDao.set('aiPanelVisible', true);
    await SettingsDao.set('terminalFontSize', 14.0);
    await SettingsDao.remove('aiPanelPosition');
    await SettingsDao.remove('aiPanelWidthV3');
    addTearDown(tester.view.reset);
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1.0
      ..padding = FakeViewPadding.zero
      ..viewPadding = FakeViewPadding.zero;

    await tester.pumpWidget(ProviderScope(
      overrides: [
        terminalProvider.overrideWith((ref) => _NoConnectTerminalNotifier(ref)),
        agentProvider.overrideWith((ref) => _SeededAgentNotifier()),
      ],
      child: MaterialApp(
        theme: AppTheme.darkTheme,
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const TerminalPage(),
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

    final inputRect = tester.getRect(find.byType(AIPromptInput));
    final barRect = tester.getRect(_bottomBarFinder());
    final viewW = tester.view.physicalSize.width / tester.view.devicePixelRatio;

    // —— 1. 分隔线（竖线）贴在面板一侧 ——
    final divider = find.byWidgetPredicate(
        (w) => w is MouseRegion && w.cursor == SystemMouseCursors.resizeColumn);
    expect(divider, findsOneWidget, reason: '右列布局应有且仅有一条竖向分隔条');
    final handleRect = tester.getRect(divider);
    final lineRect = tester.getRect(find.descendant(
      of: divider,
      matching: find.byWidgetPredicate(
          (w) => w is Container && w.color != null && w.constraints?.maxWidth == 1),
    ));
    expect(lineRect.right, closeTo(handleRect.right, 0.01),
        reason: '可见线贴热区右侧（面板侧），热区里不再留 2dp 死边');
    expect(barRect.left, closeTo(lineRect.right, 0.01),
        reason: '底坞顶边线从分隔线起笔，面板左缘紧贴分隔线');

    // —— 2. 坞外四边 ——
    expect(inputRect.left - lineRect.right, closeTo(14, 0.01),
        reason: '左：分隔线 → 输入框');
    expect(viewW - inputRect.right, closeTo(14, 0.01), reason: '右：输入框 → 窗口右缘');
    expect(inputRect.left - lineRect.right, closeTo(viewW - inputRect.right, 0.01),
        reason: '左右必须同档');

    // 工具栏（Agent 胶囊）顶边、输入框底边到坞外沿
    final capsule = tester.getRect(
        _borderedBoxOfHeight(find.text('Agent'), 30).first);
    expect(capsule.left, closeTo(inputRect.left, 0.01), reason: '胶囊与输入框左缘对齐');
    expect(capsule.top - barRect.top, closeTo(1 + 14, 0.01),
        reason: '上：坞顶 1px 边线 + 14 内边距到工具栏');
    expect(inputRect.top - capsule.bottom, closeTo(14, 0.01),
        reason: '工具栏 → 输入框同档 14（与左右同值）');
    expect(barRect.bottom - inputRect.bottom, closeTo(14, 0.01),
        reason: '下：输入框 → 窗口底 14');
    expect(inputRect.left - barRect.left, closeTo(14, 0.01));
    expect(barRect.right - inputRect.right, closeTo(14, 0.01));

    // —— 3. 输入框内四边 10 ——
    final editable = tester.getRect(find.descendant(
      of: find.byType(AIPromptInput),
      matching: find.byType(EditableText),
    ));
    expect(editable.left - inputRect.left, closeTo(1 + 10, 0.01),
        reason: '文字区左：1px 边 + 10 内边距');
    expect(editable.top - inputRect.top, closeTo(1 + 10, 0.01),
        reason: '文字区上：1px 边 + 10 内边距');

    final permRect = tester.getRect(find.byType(PermissionModeSelector));
    final sendRect = tester.getRect(find
        .ancestor(
            of: find.byIcon(Icons.arrow_upward_rounded),
            matching: find.byType(AnimatedContainer))
        .first);
    final modelRect = tester.getRect(
        _borderedBoxOfHeight(find.text('配置模型'), 30).first);

    expect(editable.bottom, lessThanOrEqualTo(permRect.top));
    expect(permRect.top - editable.bottom, closeTo(10, 0.01),
        reason: '文字区 → 控件行：10');
    expect(permRect.left - inputRect.left, closeTo(1 + 10, 0.01),
        reason: '控件行左：1px 边 + 10');
    expect(inputRect.right - sendRect.right, closeTo(1 + 10, 0.01),
        reason: '发送键右：10 + 1px 边');
    expect(inputRect.bottom - sendRect.bottom, closeTo(1 + 10, 0.01),
        reason: '发送键下：10 + 1px 边');

    // —— 4. 控件行齐平：同高 30、上下沿一致 ——
    expect(permRect.height, closeTo(30, 0.01));
    expect(sendRect.height, closeTo(30, 0.01));
    expect(modelRect.height, closeTo(30, 0.01), reason: '模型 chip 不再比发送键矮 4');
    expect(permRect.top, closeTo(sendRect.top, 0.01), reason: '权限 chip 与发送键顶边齐');
    expect(permRect.bottom, closeTo(sendRect.bottom, 0.01), reason: '底边齐（不再悬空 2dp）');
    expect(modelRect.top, closeTo(sendRect.top, 0.01));
    expect(modelRect.bottom, closeTo(sendRect.bottom, 0.01));
    expect(sendRect.left - modelRect.right, closeTo(6, 0.01),
        reason: '模型 chip → 发送键 6');

    // 工具栏图标按钮与胶囊同高、顶边齐
    final firstIconBtn = find.ancestor(
      of: find.byIcon(Icons.terminal_outlined),
      matching: find.byType(AnimatedContainer),
    );
    expect(firstIconBtn, findsOneWidget);
    final iconRect = tester.getRect(firstIconBtn);
    expect(iconRect.height, closeTo(30, 0.01));
    expect(iconRect.top, closeTo(capsule.top, 0.01));
    expect(iconRect.left - capsule.right, closeTo(4, 0.01),
        reason: '胶囊与首个图标按钮之间 4');
  });

  testWidgets('手机 392×850：无工具栏时坞顶到输入框也是 14（不再叠成 28）', (tester) async {
    await SettingsDao.set('aiPanelVisible', true);
    await SettingsDao.remove('aiPanelPosition');
    await SettingsDao.remove('aiPanelWidthV3');
    addTearDown(tester.view.reset);
    tester.view
      ..physicalSize = const Size(392, 850)
      ..devicePixelRatio = 1.0
      ..padding = FakeViewPadding.zero
      ..viewPadding = FakeViewPadding.zero;

    await tester.pumpWidget(ProviderScope(
      overrides: [
        terminalProvider.overrideWith((ref) => _NoConnectTerminalNotifier(ref)),
        agentProvider.overrideWith((ref) => _SeededAgentNotifier()),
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

    final inputRect = tester.getRect(find.byType(AIPromptInput));
    final barRect = tester.getRect(_bottomBarFinder());
    final viewW = tester.view.physicalSize.width / tester.view.devicePixelRatio;
    expect(viewW, closeTo(392, 0.01));
    final barCount = _bottomBarFinder().evaluate().length;
    expect(barCount, 1, reason: '底栏容器（顶边线那条）应当唯一');

    // 手机非编排态不渲染顶部工具栏：坞顶 padding 14 本身就是到输入框的距离。
    // 之前无条件再叠一段 SizedBox(14)，真机实测上 28 / 左右下 14。
    expect(inputRect.top - barRect.top, closeTo(1 + 14, 0.01),
        reason: '上：坞顶 1px 边线 + 14，不再叠成 15 + 14');
    expect(inputRect.left - barRect.left, closeTo(14, 0.01), reason: '左 14');
    expect(barRect.right - inputRect.right, closeTo(14, 0.01), reason: '右 14');
    expect(barRect.bottom - inputRect.bottom, closeTo(14, 0.01), reason: '下 14');
    expect(inputRect.left - barRect.left,
        closeTo(barRect.right - inputRect.right, 0.01),
        reason: '左右必须同档');

    // 手机输入框底部控件行：权限 30×30、工具菜单 + 模型 chip 同高，发送键 30×30 齐底。
    final permRect = tester.getRect(find.byType(PermissionModeSelector));
    final sendRect = tester.getRect(find
        .ancestor(
            of: find.byIcon(Icons.arrow_upward_rounded),
            matching: find.byType(AnimatedContainer))
        .first);
    expect(permRect.width, closeTo(30, 0.01), reason: '手机权限 chip 压成 30×30 方键');
    expect(permRect.height, closeTo(30, 0.01));
    expect(sendRect.height, closeTo(30, 0.01));
    expect(permRect.bottom, closeTo(sendRect.bottom, 0.01));
    expect(inputRect.bottom - sendRect.bottom, closeTo(1 + 10, 0.01));
  });
}
