import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/constants.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/services/mcp_manager.dart';
import 'package:ai_terminal/widgets/nav_drawer.dart';

/// WP5a 键盘焦点可见。
///
/// 钉死三件事：
/// 1. 主题层：五个按钮主题在深/浅两套里 focused 都有非透明 overlay 与
///    `kFocusRingWidth` 宽的焦点环；非 focused 的状态色与改前一致（hovered/pressed
///    不变），鼠标/触摸路径视觉不回归。
/// 2. 行为层：Tab 能把焦点移到按钮上，且进入 traditional 焦点高亮模式。
/// 3. 抽屉层：`_Tap` 进入焦点树，Tab 能走到分区标签并亮出 2px 焦点环，
///    Enter 能激活（切到审计、不关抽屉）。
void main() {
  /// 取一个按钮主题 style 的 side/overlay 解析结果。
  void expectFocusRing(ThemeData theme, String name) {
    ButtonStyle? style;
    switch (name) {
      case 'elevated':
        style = theme.elevatedButtonTheme.style;
      case 'filled':
        style = theme.filledButtonTheme.style;
      case 'outlined':
        style = theme.outlinedButtonTheme.style;
      case 'text':
        style = theme.textButtonTheme.style;
      case 'icon':
        style = theme.iconButtonTheme.style;
    }
    expect(style, isNotNull, reason: '$name 主题缺少 style');
    final side = style!.side!.resolve({WidgetState.focused});
    expect(side, isNotNull, reason: '$name focused 缺 side');
    expect(side!.width, kFocusRingWidth, reason: '$name 焦点环宽度应为 kFocusRingWidth');
    expect(side.color.a, greaterThan(0), reason: '$name 焦点环颜色不能透明');
  }

  group('主题层：五个按钮主题的 focused 分支', () {
    test('深色主题 focused 有焦点环与焦点 overlay', () {
      final t = AppTheme.darkTheme;
      expectFocusRing(t, 'elevated');
      expectFocusRing(t, 'filled');
      expectFocusRing(t, 'outlined');
      expectFocusRing(t, 'text');
      expectFocusRing(t, 'icon');

      // 焦点底：与选中底同档 14%。
      for (final s in [
        t.elevatedButtonTheme.style!,
        t.filledButtonTheme.style!,
        t.outlinedButtonTheme.style!,
        t.textButtonTheme.style!,
        t.iconButtonTheme.style!,
      ]) {
        final overlay = s.overlayColor!.resolve({WidgetState.focused});
        expect(overlay, isNotNull);
        expect(overlay, isNot(Colors.transparent));
        expect(overlay, cFocusOverlay);
      }

      // 深色焦点环：品牌实心底（cBg）和中性底（cBrand）各取对比色。
      expect(t.elevatedButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          cBg);
      expect(t.filledButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          cBrand);
      expect(t.outlinedButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          cBrand);
      expect(t.textButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          cBrand);
      expect(t.iconButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          cBrand);
    });

    test('浅色主题 focused 有焦点环与焦点 overlay', () {
      final t = AppTheme.lightTheme;
      expectFocusRing(t, 'elevated');
      expectFocusRing(t, 'filled');
      expectFocusRing(t, 'outlined');
      expectFocusRing(t, 'text');
      expectFocusRing(t, 'icon');

      for (final s in [
        t.elevatedButtonTheme.style!,
        t.filledButtonTheme.style!,
        t.outlinedButtonTheme.style!,
        t.textButtonTheme.style!,
        t.iconButtonTheme.style!,
      ]) {
        final overlay = s.overlayColor!.resolve({WidgetState.focused});
        expect(overlay, isNotNull);
        expect(overlay, isNot(Colors.transparent));
        expect(overlay, cFocusOverlayLight);
      }

      expect(t.elevatedButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          Colors.white);
      expect(t.filledButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          cBrandLight);
      expect(t.outlinedButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          cBrandLight);
      expect(t.textButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          cBrandLight);
      expect(t.iconButtonTheme.style!.side!.resolve({WidgetState.focused})!.color,
          cBrandLight);
    });

    test('非 focused 状态色保持改前逻辑（鼠标/触摸不回归）', () {
      // 深色
      final d = AppTheme.darkTheme;
      // IconButton 的 overlay：非 focused 依旧透明（hover/pressed 靠 backgroundColor）。
      final iconOverlay = d.iconButtonTheme.style!.overlayColor!;
      expect(iconOverlay.resolve({WidgetState.hovered}), Colors.transparent);
      expect(iconOverlay.resolve({WidgetState.pressed}), Colors.transparent);
      expect(iconOverlay.resolve({}), Colors.transparent);
      // IconButton side 非 focused 无描边。
      expect(d.iconButtonTheme.style!.side!.resolve({WidgetState.hovered}), isNull);
      expect(d.iconButtonTheme.style!.side!.resolve({}), isNull);

      // FilledButton 非 focused：hovered → cBorderHover，其余 cBorder（原位）。
      final filledSide = d.filledButtonTheme.style!.side!;
      expect(filledSide.resolve({WidgetState.hovered})!.color, cBorderHover);
      expect(filledSide.resolve({})!.color, cBorder);
      expect(
          d.filledButtonTheme.style!.overlayColor!.resolve({WidgetState.hovered}),
          Colors.transparent);

      // ElevatedButton：非 focused 无描边；overlay 透明。
      expect(d.elevatedButtonTheme.style!.side!.resolve({}), isNull);
      expect(d.elevatedButtonTheme.style!.side!.resolve({WidgetState.hovered}), isNull);
      expect(
          d.elevatedButtonTheme.style!.overlayColor!.resolve({WidgetState.hovered}),
          Colors.transparent);

      // OutlinedButton：非 focused 仍 1px cBorder；hovered/pressed 复刻 styleFrom 默认。
      final outlinedSide = d.outlinedButtonTheme.style!.side!;
      expect(outlinedSide.resolve({})!.color, cBorder);
      expect(outlinedSide.resolve({})!.width, 1);
      expect(outlinedSide.resolve({WidgetState.hovered})!.color, cBorder);
      final outlinedOverlay = d.outlinedButtonTheme.style!.overlayColor!;
      expect(outlinedOverlay.resolve({WidgetState.pressed}),
          cTextSub.withValues(alpha: 0.1));
      expect(outlinedOverlay.resolve({WidgetState.hovered}),
          cTextSub.withValues(alpha: 0.08));
      expect(outlinedOverlay.resolve({}), Colors.transparent);

      // TextButton：非 focused 无描边；overlay 复刻 styleFrom 默认。
      final textSide = d.textButtonTheme.style!.side!;
      expect(textSide.resolve({}), isNull);
      expect(d.textButtonTheme.style!.overlayColor!.resolve({WidgetState.pressed}),
          cTextSub.withValues(alpha: 0.1));
      expect(d.textButtonTheme.style!.overlayColor!.resolve({WidgetState.hovered}),
          cTextSub.withValues(alpha: 0.08));

      // 浅色
      final l = AppTheme.lightTheme;
      expect(
          l.iconButtonTheme.style!.overlayColor!.resolve({WidgetState.hovered}),
          Colors.transparent);
      expect(l.iconButtonTheme.style!.side!.resolve({}), isNull);
      expect(l.filledButtonTheme.style!.side!.resolve({WidgetState.hovered})!.color,
          cBorderLightHover);
      expect(l.filledButtonTheme.style!.side!.resolve({})!.color,
          cBorderLightTheme);
      expect(l.outlinedButtonTheme.style!.side!.resolve({})!.color,
          cBorderLightTheme);
      expect(l.outlinedButtonTheme.style!.overlayColor!.resolve({WidgetState.pressed}),
          cTextSubLight.withValues(alpha: 0.1));
      expect(l.textButtonTheme.style!.side!.resolve({}), isNull);
      expect(l.textButtonTheme.style!.overlayColor!.resolve({WidgetState.hovered}),
          cTextSubLight.withValues(alpha: 0.08));
    });
  });

  group('行为层：Tab 走到按钮并进入 traditional 模式', () {
    testWidgets('Tab 让焦点在控件间移动，按钮获得焦点时亮出 2px 侧边', (tester) async {
      final tfNode = FocusNode();
      final textBtnNode = FocusNode();
      final iconBtnNode = FocusNode();
      addTearDown(tfNode.dispose);
      addTearDown(textBtnNode.dispose);
      addTearDown(iconBtnNode.dispose);

      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme,
        home: Scaffold(
          body: Column(
            children: [
              TextField(focusNode: tfNode),
              TextButton(
                focusNode: textBtnNode,
                onPressed: () {},
                child: const Text('确定'),
              ),
              IconButton(
                focusNode: iconBtnNode,
                onPressed: () {},
                icon: const Icon(Icons.add),
              ),
            ],
          ),
        ),
      ));
      await tester.pump();

      // 按 Tab 进入 traditional 高亮模式，并让焦点移动。
      final before = FocusManager.instance.primaryFocus;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(FocusManager.instance.highlightMode,
          FocusHighlightMode.traditional,
          reason: '键盘事件应把高亮模式切到 traditional');

      // 多按几次 Tab，焦点一直在变，且至少一次落到 TextButton / IconButton 上。
      final seen = <FocusNode?>{};
      var sawTextBtn = false;
      var sawIconBtn = false;
      for (var i = 0; i < 8; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        final f = FocusManager.instance.primaryFocus;
        seen.add(f);
        if (f == textBtnNode) sawTextBtn = true;
        if (f == iconBtnNode) sawIconBtn = true;
      }
      expect(seen.length, greaterThan(1), reason: 'Tab 应驱动焦点移动');
      expect(FocusManager.instance.primaryFocus, isNot(before));
      expect(sawTextBtn, isTrue, reason: 'Tab 必须能走到 TextButton');
      expect(sawIconBtn, isTrue, reason: 'Tab 必须能走到 IconButton');

      // 焦点停在 TextButton 上时，按钮的 Material 形状带 2px 品牌色焦点环。
      textBtnNode.requestFocus();
      await tester.pump();
      final textMaterial = tester
          .widgetList<Material>(find.descendant(
              of: find.byType(TextButton), matching: find.byType(Material)))
          .firstWhere((m) => m.shape is RoundedRectangleBorder);
      final textSide =
          (textMaterial.shape as RoundedRectangleBorder).side;
      expect(textSide.width, kFocusRingWidth);
      expect(textSide.color, cBrand);

      // 焦点停在 IconButton 上时同样有 2px 焦点环。
      iconBtnNode.requestFocus();
      await tester.pump();
      final iconSide = tester
          .widgetList<Material>(find.descendant(
              of: find.byType(IconButton), matching: find.byType(Material)))
          .map((m) => m.shape)
          .whereType<RoundedRectangleBorder>()
          .first
          .side;
      expect(iconSide.width, kFocusRingWidth);
      expect(iconSide.color, cBrand);

      // 失焦后环消失（非 focused 状态无描边）。
      tfNode.requestFocus();
      await tester.pump();
      final textMaterialAfter = tester
          .widgetList<Material>(find.descendant(
              of: find.byType(TextButton), matching: find.byType(Material)))
          .firstWhere((m) => m.shape is RoundedRectangleBorder);
      expect((textMaterialAfter.shape as RoundedRectangleBorder).side,
          BorderSide.none);
    });
  });

  group('抽屉层：_Tap 进入焦点树，焦点环可见且 Enter 可激活', () {
    setUp(() {
      McpManager.instance.loadConfigsForTesting([]);
      if (!L10n.isReady) L10n.setup(AppLocalizationsZh());
    });

    tearDown(() {
      McpManager.instance.loadConfigsForTesting([]);
    });

    Finder focusRingFinder() => find.byWidgetPredicate((w) =>
        w is DecoratedBox &&
        w.position == DecorationPosition.foreground &&
        w.decoration is BoxDecoration &&
        (w.decoration as BoxDecoration).border != null);

    Future<void> pumpDrawer(WidgetTester tester) async {
      tester.view.physicalSize = const Size(900, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: NavDrawer(
              section: NavDrawer.sectionSnippets,
              onOpenHost: (_) {},
              onRunSnippet: (_) {},
              onRunRunbook: (_) {},
            ),
          ),
        ),
      ));
      await tester.pump();
    }

    testWidgets('Tab 遍历抽屉时焦点环出现，停在「审计」上按 Enter 切分区且不关抽屉',
        (tester) async {
      await pumpDrawer(tester);

      // 先发一次 Tab：把高亮模式从默认切到 traditional。
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(FocusManager.instance.highlightMode,
          FocusHighlightMode.traditional);

      final focusedNodes = <FocusNode?>{};
      var sawRing = false;
      var activatedAudit = false;
      final auditTabRing = find.ancestor(
        of: find.text('审计'),
        matching: focusRingFinder(),
      );
      for (var i = 0; i < 30 && !activatedAudit; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        focusedNodes.add(FocusManager.instance.primaryFocus);
        if (focusRingFinder().evaluate().isNotEmpty) sawRing = true;
        // 「审计」标签的祖先里有带边框的前景 DecoratedBox → 焦点就在这个标签上。
        if (auditTabRing.evaluate().isNotEmpty) {
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          activatedAudit = true;
        }
      }

      expect(sawRing, isTrue, reason: '键盘导航时 _Tap 必须画出 2px 焦点环');
      expect(focusedNodes.length, greaterThan(2), reason: '焦点应在多个节点间移动');
      expect(activatedAudit, isTrue, reason: 'Tab 必须能走到「审计」分区标签');
      // Enter 激活后：标题变为「审计日志」，抽屉仍在（未关闭）。
      expect(find.text('审计日志'), findsOneWidget);
      expect(find.byType(NavDrawer), findsOneWidget);

      // 激活后焦点回到关闭按钮，那里同样有焦点环。
      await tester.pump();
      expect(focusRingFinder().evaluate().isNotEmpty, isTrue);
    });
  });
}
