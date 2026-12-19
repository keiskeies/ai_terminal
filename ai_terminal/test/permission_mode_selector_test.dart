import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/constants.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations_de.dart';
import 'package:ai_terminal/l10n/app_localizations_en.dart';
import 'package:ai_terminal/models/agent_permission_mode.dart';
import 'package:ai_terminal/widgets/ai_prompt_input.dart';
import 'package:ai_terminal/widgets/permission_mode_selector.dart';

void main() {
  setUpAll(() => L10n.setup(AppLocalizationsEn()));

  testWidgets('360px 窄屏底部工具行不溢出，权限胶囊仍可见', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: AIPromptInput(
            enabled: true,
            hintText: '输入目标',
            onSend: (_) {},
            accentColor: cBrand,
            permissionMode: AgentPermissionMode.ask,
            onPermissionModeChanged: (_) {},
            // 模拟最宽情况下的模型胶囊
            footer: const SizedBox(width: 170, height: 24),
          ),
        ),
      ),
    ));

    expect(find.byType(PermissionModeSelector), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('360px 窄屏权限按钮是 30×30 正圆，不再左右被挤扁', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: AIPromptInput(
            enabled: true,
            hintText: '输入目标',
            onSend: (_) {},
            accentColor: cBrand,
            permissionMode: AgentPermissionMode.ask,
            onPermissionModeChanged: (_) {},
          ),
        ),
      ),
    ));

    final button = find
        .descendant(
          of: find.byType(PermissionModeSelector),
          matching: find.byType(InkWell),
        )
        .first;
    final size = tester.getSize(button);
    expect(size.width, 30.0);
    expect(size.height, 30.0);
    expect(find.byIcon(Icons.shield_outlined), findsOneWidget);
  });

  testWidgets('菜单列出四档，选择全自动会回调', (tester) async {
    AgentPermissionMode? picked;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: AIPromptInput(
            enabled: true,
            hintText: '输入目标',
            onSend: (_) {},
            accentColor: cBrand,
            permissionMode: AgentPermissionMode.ask,
            onPermissionModeChanged: (mode) => picked = mode,
          ),
        ),
      ),
    ));

    await tester.tap(find.byType(PermissionModeSelector));
    await tester.pumpAndSettle();

    expect(find.text('Read-only'), findsOneWidget);
    expect(find.text('Ask'), findsWidgets);
    expect(find.text('Auto'), findsOneWidget);
    expect(find.text('Full auto'), findsOneWidget);

    await tester.tap(find.text('Full auto'));
    await tester.pumpAndSettle();
    expect(picked, AgentPermissionMode.fullAuto);
  });

  testWidgets('德语（最长文案）360px 打开菜单不溢出', (tester) async {
    // 自动档描述从"高危命令仍会询问"扩写成"覆盖/批量/高危/不可还原"四类后，
    // 德语是最长的一档。菜单项靠 Expanded 换行，这个用例守住"换行而不撑破"。
    L10n.setup(AppLocalizationsDe());
    addTearDown(() => L10n.setup(AppLocalizationsEn()));

    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: AIPromptInput(
            enabled: true,
            hintText: 'Ziel eingeben',
            onSend: (_) {},
            accentColor: cBrand,
            permissionMode: AgentPermissionMode.ask,
            onPermissionModeChanged: (_) {},
          ),
        ),
      ),
    ));

    await tester.tap(find.byType(PermissionModeSelector));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    // 只断言"文案出现了"是不够的（把文字换成别的也会挂）。真正要守的是
    // 菜单没有撑出 360×800 的视口：取描述文本的实际矩形来量。
    final desc = find.textContaining('Stapelaktionen');
    expect(desc, findsOneWidget);
    final rect = tester.getRect(desc);
    expect(rect.width, lessThanOrEqualTo(360));
    expect(rect.bottom, lessThanOrEqualTo(800));
  });
}
