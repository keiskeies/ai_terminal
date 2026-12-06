// MCP 用户授权通道 —— 设置页接线测试（P2）。
//
// 只盯三件事：
//   1. 开关确实渲染出来了，且默认关闭（默认授权等于没做授权）；
//   2. 已授权的服务器打开时开关为开；
//   3. 用户在界面上打开开关并保存后，返回的 config 带上了该字段
//      （接线漏传是本类 UI 改动最常见的错法）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/pages/mcp_settings_page.dart';
import 'package:ai_terminal/services/mcp_models.dart';

const String _trustLabel = '信任该服务器的工具注解';
const String _saveLabel = '保存';

/// 打开编辑对话框，并在关闭时把返回值交给 [onResult]。
Future<void> _pumpEditor(
  WidgetTester tester,
  McpServerConfig initial,
  void Function(McpServerConfig?) onResult,
) async {
  // 对话框内容较长，视口放大让所有控件一次建出来，避免懒加载导致误报"没渲染"
  tester.view.physicalSize = const Size(1400, 3200);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.darkTheme,
    locale: const Locale('zh'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Builder(
      builder: (ctx) => Scaffold(
        body: ElevatedButton(
          onPressed: () => showDialog<McpServerConfig>(
            context: ctx,
            builder: (_) => McpServerEditorDialog(initial: initial),
          ).then(onResult),
          child: const Text('open-editor'),
        ),
      ),
    ),
  ));

  await tester.tap(find.text('open-editor'));
  await tester.pumpAndSettle();
}

/// 定位「信任该服务器」那一行的 Switch。
///
/// 对话框里有多个 Switch（启用服务器 / 自动连接 / 资源 / 提示词…），
/// 按类型取第一个会随布局顺序变化而失效，必须按标签定位到同一 Row。
Finder _trustSwitch() {
  final row = find
      .ancestor(of: find.text(_trustLabel), matching: find.byType(Row))
      .first;
  return find.descendant(of: row, matching: find.byType(Switch));
}

McpServerConfig _server({required bool trusted}) => McpServerConfig(
      id: 'srv',
      name: 'Srv',
      transport: McpTransportKind.streamableHttp,
      url: 'https://example.com/mcp',
      trustAnnotations: trusted,
    );

void main() {
  testWidgets('默认未授权：开关渲染出来且为关闭', (tester) async {
    await _pumpEditor(tester, _server(trusted: false), (_) {});

    expect(find.text(_trustLabel), findsOneWidget);
    expect(tester.widget<Switch>(_trustSwitch()).value, isFalse);
  });

  testWidgets('已授权：开关为开', (tester) async {
    await _pumpEditor(tester, _server(trusted: true), (_) {});
    expect(tester.widget<Switch>(_trustSwitch()).value, isTrue);
  });

  testWidgets('界面上打开并保存 → 返回值带 trustAnnotations=true', (tester) async {
    McpServerConfig? result;
    await _pumpEditor(tester, _server(trusted: false), (r) => result = r);

    await tester.tap(_trustSwitch());
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(_trustSwitch()).value, isTrue);

    final save = find.text(_saveLabel);
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();

    expect(result, isNotNull, reason: '对话框应带着 config 关闭');
    expect(result!.trustAnnotations, isTrue);
  });

  testWidgets('界面上关掉并保存 → 返回值带 trustAnnotations=false', (tester) async {
    McpServerConfig? result;
    await _pumpEditor(tester, _server(trusted: true), (r) => result = r);

    await tester.tap(_trustSwitch());
    await tester.pumpAndSettle();

    final save = find.text(_saveLabel);
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    expect(result!.trustAnnotations, isFalse);
  });

  testWidgets('说明文案写明"注解由服务器声明、本地无法验证"', (tester) async {
    await _pumpEditor(tester, _server(trusted: false), (_) {});
    // 这是本方案唯一的诚实性保障：不能让用户以为开启后是"已验证"
    expect(
      find.textContaining('本地无法验证'),
      findsOneWidget,
      reason: '说明文案必须点明注解不可本地验证，否则用户会误读为安全背书',
    );
  });
}
