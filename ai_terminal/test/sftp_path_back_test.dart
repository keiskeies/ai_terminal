// SFTP 路径栏「返回箭头退出编辑」回归。
//
// 背景：点路径栏铅笔进入编辑后，返回箭头的 onPressed 只调了 goBack、没清
// _isPathEditing，输入框会卡在路径栏上，只有回车提交（onSubmitted）才能退出。
//
// 修复后的契约：
//  - 编辑态下返回箭头可点（tooltip「退出编辑」），点一下丢弃未提交文本、回到
//    面包屑，不触发目录回退；
//  - 编辑态提交空串等同放弃编辑，不会让输入框永久滞留。
//
// SftpPanel 在 initState 里自建 SftpController 并调用 _connect()，没有注入点，
// 所以这里 override hostsProvider 让 getHostById 返回 null —— 面板显示「主机
// 不存在」错误态，但路径栏照常渲染，足以覆盖纯 UI 状态机（编辑态 / 面包屑切换）。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/providers/app_providers.dart';
import 'package:ai_terminal/widgets/sftp_panel.dart';

/// 不读数据库、不连接的主机 notifier：面板走「主机不存在」错误分支，
/// 路径栏仍以桌面形态渲染（测试宿主 _isMobile 恒为 false）。
class _NoHostsNotifier extends HostsNotifier {
  @override
  Future<void> loadHosts() async {}

  @override
  HostConfig? getHostById(String id) => null;
}

Future<void> _pumpPanel(WidgetTester tester) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        hostsProvider.overrideWith((ref) => _NoHostsNotifier()),
      ],
      child: MaterialApp(
        theme: AppTheme.darkTheme,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(
          body: SizedBox(
            width: 320,
            height: 480,
            child: SftpPanel(hostId: 'h1', embedded: true),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() async {
    L10n.setup(AppLocalizationsZh());
  });

  testWidgets('编辑态点返回箭头退出编辑，回到面包屑', (tester) async {
    await _pumpPanel(tester);

    // 初始是面包屑：没有路径输入框，也没有「退出编辑」tooltip。
    expect(find.byType(TextField), findsNothing);
    expect(find.byTooltip('输入路径'), findsOneWidget);

    await tester.tap(find.byTooltip('输入路径'));
    await tester.pumpAndSettle();

    // 进入编辑：出现输入框，铅笔隐藏，返回箭头变成「退出编辑」且可点。
    expect(find.byType(TextField), findsOneWidget);
    expect(find.byTooltip('输入路径'), findsNothing);
    final back = find.byTooltip('退出编辑');
    expect(back, findsOneWidget);
    final btn = tester.widget<IconButton>(
      find.ancestor(of: find.byIcon(Icons.arrow_back), matching: find.byType(IconButton)),
    );
    expect(btn.onPressed, isNotNull, reason: '编辑态下返回箭头必须可点');

    // 改一下文本再点返回：应丢弃未提交内容并退出编辑。
    await tester.enterText(find.byType(TextField), '/somewhere/else');
    await tester.tap(back);
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsNothing, reason: '返回箭头应退出编辑态');
    expect(find.byTooltip('输入路径'), findsOneWidget);
    expect(find.byTooltip('退出编辑'), findsNothing);
  });

  testWidgets('编辑态提交空串也退出编辑，不滞留输入框', (tester) async {
    await _pumpPanel(tester);

    await tester.tap(find.byTooltip('输入路径'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);

    await tester.enterText(find.byType(TextField), '   ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsNothing, reason: '空串提交应等同放弃编辑');
    expect(find.byTooltip('输入路径'), findsOneWidget);
  });
}
