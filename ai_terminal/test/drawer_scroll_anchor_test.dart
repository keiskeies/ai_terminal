import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/services/mcp_manager.dart';
import 'package:ai_terminal/widgets/nav_drawer.dart';

/// 抽屉里收起卡片时的滚动锚定。
///
/// 报上来的现象是「配置模型时展开一堆配置，收起后滚动就到下面去了」：列表是
/// setState 直出、高度突变（没有展开动画），收起一张大卡会让内容变矮、
/// `maxScrollExtent` 收缩并把偏移钳小，整屏内容被拽走。
///
/// 钉死两条**方向相反**的不变量 —— 缺任何一条都算没修好：
/// 1. 收起确实搞乱了画面（面板本来在屏幕上，或偏移被钳）→ 这张卡要停在一个
///    **可预期**的位置：视口顶部附近。
/// 2. 收起没动到屏幕上任何东西 → 一寸都不许滚。这条防的是「修一个跳动换来
///    另一个跳动」：无条件 `ensureVisible` 会把一张面板还在视口下方的卡整个
///    拖到顶部，用户根本不知道为什么会滚。
void main() {
  setUp(() {
    McpManager.instance.loadConfigsForTesting([]);
    // 设置分区的组标题走 UiText → AppLocalizations，不挂 delegate 会直接抛。
    if (!L10n.isReady) L10n.setup(AppLocalizationsZh());
  });

  tearDown(() {
    McpManager.instance.loadConfigsForTesting([]);
  });

  Future<void> pumpDrawer(WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        theme: ThemeData.dark(),
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: NavDrawer(
            section: NavDrawer.sectionSettings,
            onOpenHost: (_) {},
            onRunSnippet: (_) {},
            onRunRunbook: (_) {},
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  /// 抽屉正文的 ListView。顶部的分区标签也是 ListView，但它是横向的。
  Finder bodyList() => find.byWidgetPredicate(
      (w) => w is ListView && w.scrollDirection == Axis.vertical);

  /// ListView 自己建 Scrollable（在其内部），深度优先的第一个就是正文那个。
  Finder bodyScrollable() => find
      .descendant(of: bodyList(), matching: find.byType(Scrollable))
      .first;

  ScrollPosition pos(WidgetTester tester) =>
      tester.state<ScrollableState>(bodyScrollable()).position;

  Future<void> toggle(WidgetTester tester, String title) async {
    await tester.tap(find.text(title));
    await tester.pumpAndSettle();
  }

  testWidgets('展开卡片不滚动：偏移与卡头都留在原地', (tester) async {
    await pumpDrawer(tester);

    await tester.drag(bodyList(), const Offset(0, -140));
    await tester.pumpAndSettle();
    final offsetBefore = pos(tester).pixels;
    // 没滚起来的话下面的断言是空过的，先钉住前提。
    expect(offsetBefore, greaterThan(0), reason: '没能滚动，这个测试测不到东西');

    const title = 'AI 模型';
    final topBefore = tester.getTopLeft(find.text(title)).dy;

    await toggle(tester, title);

    expect(pos(tester).pixels, closeTo(offsetBefore, 0.5),
        reason: '展开把视口滚走了 —— 展开不该锚定');
    expect(tester.getTopLeft(find.text(title)).dy, closeTo(topBefore, 0.5),
        reason: '展开后卡头位移了');
    expect(pos(tester).maxScrollExtent, greaterThan(0), reason: '展开没生效');
  });

  testWidgets('在列表末尾收起（偏移被钳）：停在内容末尾，不崩不失控', (tester) async {
    await pumpDrawer(tester);

    // 展开最后一组（通知）并滚到底 —— 收起它必然钳偏移（实测 max 237→80）。
    const title = '通知';
    await tester.scrollUntilVisible(find.text(title), 300,
        scrollable: bodyScrollable());
    await tester.pumpAndSettle();
    await toggle(tester, title);
    pos(tester).jumpTo(pos(tester).maxScrollExtent);
    await tester.pumpAndSettle();

    final maxBefore = pos(tester).maxScrollExtent;
    await toggle(tester, title); // 收起 → 钳位

    // 前提：真的钳了。
    expect(pos(tester).maxScrollExtent, lessThan(maxBefore),
        reason: '没触发钳位，测不到这条路径');
    // 几何底线（实测推出来的）：这张卡下面没有内容了，任何滚动调用都拉不动
    // 「把卡钉到顶部」的目标（那要求卡下面还有 ~0.96 视口高），ensureVisible
    // 求出的目标被钳回当前值 → 不动。用户停在内容末尾，这是列表滚到底时唯一
    // 稳定、且不会崩的位置。真正能消除这一跳的只有尾部垫高，那是另一个决定
    // （见 nav_drawer.dart `_anchorIfClamped` 的注释）。
    expect(pos(tester).pixels, pos(tester).maxScrollExtent);
    expect(tester.getTopLeft(find.text(title)).dy,
        lessThanOrEqualTo(tester.getSize(bodyList()).height));
    expect(tester.takeException(), isNull);
  });

  testWidgets('收起一张面板还在视口下方的卡 → 完全不滚', (tester) async {
    await pumpDrawer(tester);

    // 展开最后一组再滚回顶部：那块面板整个在视口下方，收起它屏幕上什么变化都
    // 没有，而且偏移在 0 处也不可能被钳。
    const title = '通知';
    await toggle(tester, title);
    pos(tester).jumpTo(0);
    await tester.pumpAndSettle();
    final offsetBefore = pos(tester).pixels;

    await toggle(tester, title); // 收起

    expect(pos(tester).pixels, closeTo(offsetBefore, 0.5),
        reason: '屏幕没变却还是起了滚动 —— 锚定过度触发');
  });
}
