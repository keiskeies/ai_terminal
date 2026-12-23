// HostListPage 的第一个页面级 widget 测试（WP4）。
//
// 盯两件事：
// 1. 右下角主按钮是「添加主机」（Icons.add），不再是打开文字提示的
//    Icons.smart_toy；点击后真的路由到 /host/edit。
// 2. 「AI 怎么用」的引导没有丢：无主机空态里有一行文字入口可以打开
//    原提示弹窗；有主机时不出现该入口，也不会自动弹窗。
//
// 路由用真实的 GoRouter（路由表极简：/hosts + /host/edit 桩页），
// 而不是只断言 onPressed 非空——这样能覆盖 context.push 的实际目标。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/pages/host_list_page.dart';
import 'package:ai_terminal/providers/app_providers.dart';

class _FakeHostsNotifier extends HostsNotifier {
  _FakeHostsNotifier(List<HostConfig> hosts) {
    state = AsyncValue.data(hosts);
  }
}

void main() {
  /// 最小脚手架：ProviderScope 覆盖 hostsProvider + MaterialApp.router 上
  /// 真实的 GoRouter（/hosts 为本页，/host/edit 为桩页）。
  Future<void> pumpPage(
    WidgetTester tester, {
    List<HostConfig> hosts = const [],
    Size size = const Size(1280, 2000),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    L10n.setup(AppLocalizationsZh());

    final router = GoRouter(
      initialLocation: '/hosts',
      routes: [
        GoRoute(
          path: '/hosts',
          builder: (context, state) => const HostListPage(),
        ),
        GoRoute(
          path: '/host/edit',
          builder: (context, state) => const Scaffold(
            key: Key('host-edit-stub'),
            body: Text('HostEditPage stub'),
          ),
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(ProviderScope(
      overrides: [
        hostsProvider.overrideWith((ref) => _FakeHostsNotifier(hosts)),
      ],
      child: MaterialApp.router(
        theme: AppTheme.darkTheme,
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        routerConfig: router,
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('FAB 是添加主机（Icons.add），不再是 Icons.smart_toy', (tester) async {
    await pumpPage(tester);

    final fab = find.byType(FloatingActionButton);
    expect(fab, findsOneWidget);
    expect(
      find.descendant(of: fab, matching: find.byIcon(Icons.add)),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.smart_toy), findsNothing);
    expect(tester.widget<FloatingActionButton>(fab).tooltip, '添加主机');
  });

  testWidgets('点 FAB 路由到 /host/edit', (tester) async {
    await pumpPage(tester);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // go_router 的 push 是命令式入栈，currentConfiguration.uri 不随之变化，
    // 所以断言页面本身：/host/edit 的桩页出现在栈顶（可命中），主机列表页
    // 被压在栈下（仍在树里但不再可交互）。
    expect(find.byKey(const Key('host-edit-stub')).hitTestable(), findsOneWidget);
    expect(find.byType(HostListPage).hitTestable(), findsNothing);
  });

  testWidgets('无主机空态：有 AI 提示文字入口，点击打开原提示弹窗，且不自动弹窗',
      (tester) async {
    await pumpPage(tester);

    // 不会一进来就弹提示
    expect(find.text('知道了'), findsNothing);

    // 空态的原有主 CTA 仍在
    expect(find.text('添加服务器'), findsOneWidget);

    // 空态里的低权重文字入口（复用 hostListAITipTitle 的 14 语译文）
    final tipEntry = find.widgetWithText(TextButton, 'AI 助手使用提示');
    expect(tipEntry, findsOneWidget);

    await tester.tap(tipEntry);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 原提示弹窗的标题图标、正文与确认按钮
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.byIcon(Icons.lightbulb), findsOneWidget);
    expect(find.text('知道了'), findsOneWidget);
    expect(find.textContaining('顶栏的 ✨'), findsOneWidget);

    await tester.tap(find.text('知道了'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('有主机时：不显示 AI 提示空态入口，FAB 仍是添加主机', (tester) async {
    final hosts = [
      HostConfig.create(
        id: 'web-01',
        name: 'web-01 生产网关',
        host: '10.0.0.11',
        username: 'deploy',
        authType: 'password',
      ),
    ];
    await pumpPage(tester, hosts: hosts);

    expect(find.text('web-01 生产网关'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'AI 助手使用提示'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(FloatingActionButton),
        matching: find.byIcon(Icons.add),
      ),
      findsOneWidget,
    );
  });

  testWidgets('高度不足（上下分屏）时空态可滚动不溢出', (tester) async {
    // 400×240 复刻上下分屏：空态内容（Logo 80 + 两行字 + 主按钮 + 提示入口）
    // 放不下时外层 SingleChildScrollView 滚动，不抛 RenderFlex overflow。
    // 取 400 宽而不是更窄：360 宽下本页 AppBar（wordmark + 4 个动作）本身
    // 就有 38px 横向溢出，是 WP4 之前就存在的问题，不在本次改动范围。
    await pumpPage(tester, size: const Size(400, 240));

    expect(tester.takeException(), isNull);
    // 入口在可滚动区域内仍可达
    final tipEntry = find.widgetWithText(TextButton, 'AI 助手使用提示');
    await tester.scrollUntilVisible(
      tipEntry,
      100,
      scrollable: find.byType(Scrollable).first,
    );
    expect(tipEntry.hitTestable(), findsOneWidget);
  });
}
