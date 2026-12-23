// 手机触控目标与顶栏键盘可达（WP5b/WP5c）—— 落在真实终端页上的验收。
//
// 背景：`_isMobile` 在 `flutter test`（macOS/Linux 上跑）恒为 false，既有测试
// 永远走不到手机分支（设计稿风险 R4）。`TerminalPage(isMobileOverride: true)`
// 把这条分支注入进来，本文件钉四件事：
//  1. 手机 360×780：顶栏动作按钮（AI 开关与 ⋯ 菜单）命中区 ≥ 40×40
//     （`kTopActMobileExtent`，设计稿 WP5b），顶栏仍是 42dp 不溢出；
//  2. 桌面 1280×800：同一组按钮仍是 32×32（`kTopActDesktopExtent`，设计稿
//     .top-act），桌面密度不回归；
//  3. 顶栏动作按钮带读屏语义：`Semantics(button: true, selected: 开关态)`，
//     置灰按钮为 enabled=false、selected=false；
//  4. 键盘可达：`Focus.of(...).requestFocus()` 落点即动作按钮、焦点态画出
//     `kFocusRingWidth` 宽的 `cBrand` 前景环；Enter 经 ActivateIntent 激活
//     一次（开关翻转一次），指针点击仍走 GestureDetector 翻转一次。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/constants.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/pages/terminal_page.dart';
import 'package:ai_terminal/providers/agent_provider.dart';
import 'package:ai_terminal/providers/terminal_provider.dart';
import 'package:ai_terminal/services/daos.dart';

/// 不起真实 PTY：只把 tab 标成已连接，让顶栏按正常连接态渲染。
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

/// 播种用的 notifier：与 bottom_stack_budget_test 同口径，避免构造期写状态被
/// 页面自己的会话加载覆盖。本文件不播种，保留是为了与既有 harness 同形。
class _SeededAgentNotifier extends AgentNotifier {
  void seed(AgentState s) => state = s;
}

const Size _phone = Size(360, 780);
const Size _desktop = Size(1280, 800);

Future<_SeededAgentNotifier> _pumpTerminalPage(
  WidgetTester tester, {
  required Size size,
  required bool mobile,
}) async {
  addTearDown(tester.view.reset);
  tester.view
    ..physicalSize = size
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
      home: TerminalPage(isMobileOverride: mobile),
      builder: (context, child) {
        final l10n =
            Localizations.of<AppLocalizations>(context, AppLocalizations);
        if (l10n != null) L10n.setup(l10n);
        return child!;
      },
    ),
  ));
  // 建连链路里有 endOfFrame 超时与 resize 合并窗口，fake async 下带时长地推。
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
  return agentNotifier;
}

/// AI 面板开关按钮的 Tooltip：面板默认落到“展开”态（setUp 写了
/// `aiPanelVisible=true`），所以初始文案是「收起 AI 面板」。
const String _collapseTip = '收起 AI 面板';
const String _expandTip = '展开 AI 面板';
const String _menuTip = '菜单';
const String _sftpDisabledTip = 'SFTP 仅远程会话可用';

Finder _tip(String message) => find.byTooltip(message);

/// 顶栏动作按钮：按图标 + Tooltip 文案定位。
///
/// 不能只用 `find.byTooltip('收起 AI 面板')`：桌面展开 AI 面板后，面板头部的
/// 关闭按钮用着同一句文案，那个是 24×24 的 `_clickable`，不是顶栏动作。
/// 按图标（顶栏动作独有的 auto_awesome / folder_outlined）限定到顶栏那一枚。
Finder _topActTip(IconData icon, String message) => find.ancestor(
      of: find.byIcon(icon),
      matching: find.byWidgetPredicate(
          (w) => w is Tooltip && w.message == message),
    );

/// 顶栏动作按钮上的读屏语义节点（`Semantics(button: true, ...)`）。
Semantics _actionSemantics(WidgetTester tester, IconData icon) {
  final finder = find.ancestor(
    of: find.byIcon(icon),
    matching: find.byWidgetPredicate((w) =>
        w is Semantics && w.properties.button == true),
  );
  expect(finder, findsOneWidget, reason: '顶栏动作按钮应带 button 语义');
  return tester.widget<Semantics>(finder.first);
}

/// 顶栏动作按钮的焦点态前景环（与抽屉 `_Tap` 同一套：2px cBrand 前景边）。
Finder _focusRingOf(Finder action) {
  return find.descendant(
    of: action,
    matching: find.byWidgetPredicate((w) =>
        w is DecoratedBox &&
        w.position == DecorationPosition.foreground &&
        w.decoration is BoxDecoration &&
        (w.decoration as BoxDecoration).border is Border &&
        ((w.decoration as BoxDecoration).border as Border)
            .top
            .style !=
            BorderStyle.none),
  );
}

void main() {
  setUp(() async {
    // 测试环境 DbInit 未初始化，SettingsDao.set 只写内存缓存 —— 够用。
    await SettingsDao.set('aiPanelVisible', true);
    await SettingsDao.remove('aiPanelWidthV2');
    await SettingsDao.remove('aiPanelPosition');
  });

  group('手机 360×780：顶栏触控目标 40×40', () {
    testWidgets('AI 开关与 ⋯ 菜单命中区 ≥ 40×40，顶栏 42dp 不溢出', (tester) async {
      await _pumpTerminalPage(tester, size: _phone, mobile: true);
      expect(tester.takeException(), isNull);

      // 紧凑顶栏只留 AI + ⋯；两者都在。
      final ai = _topActTip(Icons.auto_awesome, _collapseTip);
      final menu = _tip(_menuTip);
      expect(ai, findsOneWidget);
      expect(menu, findsOneWidget);

      final aiSize = tester.getSize(ai);
      expect(aiSize.width, greaterThanOrEqualTo(40),
          reason: 'WP5b：手机顶栏动作 ≥ 40dp，实测 $aiSize');
      expect(aiSize.height, greaterThanOrEqualTo(40),
          reason: 'WP5b：手机顶栏动作 ≥ 40dp，实测 $aiSize');
      expect(aiSize, const Size(kTopActMobileExtent, kTopActMobileExtent));

      final menuSize = tester.getSize(menu);
      expect(menuSize.width, greaterThanOrEqualTo(40),
          reason: 'WP5b：⋯ 菜单 ≥ 40dp，实测 $menuSize');
      expect(menuSize.height, greaterThanOrEqualTo(40),
          reason: 'WP5b：⋯ 菜单 ≥ 40dp，实测 $menuSize');
      expect(menuSize, const Size(kTopActMobileExtent, kTopActMobileExtent));

      // 顶栏维持 42dp：40 高按钮上下各余 1px；没有覆盖/溢出。
      expect(tester.takeException(), isNull);
    });

    testWidgets('AI 开关的读屏语义：button + selected 跟随开启态', (tester) async {
      await _pumpTerminalPage(tester, size: _phone, mobile: true);
      expect(tester.takeException(), isNull);

      // 面板默认展开（active = true）→ selected: true。
      final on = _actionSemantics(tester, Icons.auto_awesome);
      expect(on.properties.button, isTrue);
      expect(on.properties.selected, isTrue,
          reason: '面板开启时 selected 应为 true');
      expect(on.properties.enabled, isTrue);

      // 指针点击：走 GestureDetector，翻转一次到收起态。
      await tester.tap(_topActTip(Icons.auto_awesome, _collapseTip));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(find.byTooltip(_expandTip), findsOneWidget,
          reason: '点一下应收起面板（只翻转一次）');

      // 收起后 selected: false，图标也换成描边态。
      final off = _actionSemantics(tester, Icons.auto_awesome_outlined);
      expect(off.properties.button, isTrue);
      expect(off.properties.selected, isFalse,
          reason: '面板收起时 selected 应为 false');
    });
  });

  group('桌面 1280×800：顶栏按钮仍 32×32（不回归）', () {
    testWidgets('AI 开关、⋯ 菜单与置灰动作保持桌面尺寸', (tester) async {
      await _pumpTerminalPage(tester, size: _desktop, mobile: false);
      expect(tester.takeException(), isNull);

      final ai = _topActTip(Icons.auto_awesome, _collapseTip);
      final menu = _tip(_menuTip);
      expect(ai, findsOneWidget);
      expect(menu, findsOneWidget);

      expect(tester.getSize(ai), const Size(32, 32),
          reason: '设计稿 .top-act 桌面为 32×32');
      expect(tester.getSize(ai),
          const Size(kTopActDesktopExtent, kTopActDesktopExtent));
      expect(tester.getSize(menu), const Size(32, 32),
          reason: '⋯ 菜单桌面为 32×32（与改前一致）');
      expect(tester.getSize(menu),
          const Size(kTopActDesktopExtent, kTopActDesktopExtent));

      // 桌面顶栏还有 SFTP / 监控 / 外观 / 命令面板：32 高控件在 42 高顶栏里
      // 叠 5px 上下留白，未溢出。
      expect(find.byTooltip(_sftpDisabledTip), findsOneWidget);
      expect(tester.getSize(find.byTooltip(_sftpDisabledTip)),
          const Size(kTopActDesktopExtent, kTopActDesktopExtent),
          reason: '置灰的 SFTP 按钮同一尺寸（onTap==null 不改变外形）');
      expect(tester.takeException(), isNull);
    });

    testWidgets('置灰动作的读屏语义：enabled=false、selected=false', (tester) async {
      await _pumpTerminalPage(tester, size: _desktop, mobile: false);
      expect(tester.takeException(), isNull);

      // 本地终端上 SFTP 按钮置灰（canShow == false → onTap == null）。
      final sftp = _actionSemantics(tester, Icons.folder_outlined);
      expect(sftp.properties.button, isTrue);
      expect(sftp.properties.selected, isFalse);
      expect(sftp.properties.enabled, isFalse,
          reason: '置灰动作不可聚焦、不可激活，读屏应读到 disabled');
    });
  });

  group('键盘焦点与激活（WP5a/WP5c）', () {
    testWidgets('焦点落在顶栏动作上画出 2px 品牌青环，Enter 激活一次', (tester) async {
      await _pumpTerminalPage(tester, size: _desktop, mobile: false);
      expect(tester.takeException(), isNull);

      final ai = _topActTip(Icons.auto_awesome, _collapseTip);
      // flutter_test 的 defaultTargetPlatform 是 android（FLUTTER_TEST 环境
      // 强制），无鼠标时 FocusManager 默认处于 touch 高亮模式，FAD 不会回调
      // onShowFocusHighlight；先发一次 Tab 键把高亮模式切到 traditional
      // （与 focus_visibility_test 的抽屉用例同一做法）。
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(FocusManager.instance.highlightMode,
          FocusHighlightMode.traditional,
          reason: '键盘事件应把焦点高亮模式切到 traditional');

      // 未聚焦时没有前景焦点环。
      expect(_focusRingOf(ai), findsNothing);

      // 从图标上下文向上找到按钮的 FocusNode（FAD 的 Focus 在图标之上）。
      final node = Focus.of(tester.element(find.byIcon(Icons.auto_awesome)));
      node.requestFocus();
      await tester.pump();
      // onShowFocusHighlight 回调里改状态，再推一帧让环落地。
      await tester.pump();

      expect(FocusManager.instance.primaryFocus, node,
          reason: '焦点应落在顶栏动作按钮上');
      final ring = _focusRingOf(ai);
      expect(ring, findsOneWidget, reason: '键盘/焦点态必须画出前景焦点环');
      final deco = tester.widget<DecoratedBox>(ring.first).decoration
          as BoxDecoration;
      final border = deco.border as Border;
      expect(border.top.width, kFocusRingWidth);
      expect(border.top.color, cBrand, reason: '深色主题焦点环用品牌青 cBrand');

      // Enter 经 ActivateIntent 激活：面板翻转一次到收起态（双触发会翻回）。
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(find.byTooltip(_expandTip), findsOneWidget,
          reason: 'Enter 激活一次：开关从开启翻到收起');
      expect(find.byTooltip(_collapseTip), findsNothing);
    });
  });
}
