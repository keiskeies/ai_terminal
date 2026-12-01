// Agent 有内容时，键盘弹收会把会话子树白白重建多少遍。
//
// 用户报的是「内容多的时候尤其卡」，所以这条比 terminal_page_keyboard_rebuild_test
// 更贴近体感：那条钉的是「页面 element 不重建」，这里钉的是它的后果 —— 页面一旦
// 重建，整棵子树（Markdown 段、命令卡、结果卡）会跟着重建一遍。
//
// 判据用重建「次数」不用耗时：次数是确定量，同一份代码在任何机器上跑都一致；
// 墙钟耗时受宿主负载漂移，钉不住。
//
// 三个必须分开的口径（混了就等于没测）：
//  1) 首次构建：该 element 此前从没构建过。视口变高 → ListView 渲染新滚入视野的条目，
//     这是必须做的活，不计入浪费。
//  2) 重复构建：同一 element 之前已经建过，这一帧又建了一遍。
//  3) 其中「由页面重建推出来的」：祖先链上 TerminalPage 这个 element 本帧也被重建。
//     这才是本用例钉的对象，也是本次 aspect 化改动能负责的部分。
//
// 为什么不直接断言「重复构建 = 0」：键盘动画期间框架自己也要重建 —— 一次键盘弹收后
// 仍有约 1.2 万次重复构建，归因（见 _fmt 输出）落在 Tooltip / OverlayPortal /
// SelectableRegion / Scrollable / InputDecorator 这类框架组件上，因为它们内部还在用
// 无切面的 MediaQuery.of（media_query.dart 里 grep 得到）。这部分不在本改动范围内，
// 拿它当断言对象会让用例永远红着，反而掩盖真正能修的那一段。断言只钉第 3 类。
//
// 「之前建过没建过」用 element 实例身份自己判，不用 debugOnRebuildDirtyWidget 的第二
// 个参数。那个参数是 _debugBuiltOnce，而它只在 debugPrintRebuildDirtyWidgets 打开时
// 才会被置真（framework.dart:5521-5532）—— 不开这个开关时它恒为 false，拿它当判据会
// 把所有重复构建都误判成首建，断言在未修复的代码上也照样通过（本用例踩过这个坑）。
//
// 为什么不是「数消息卡片重建」：卡片外壳是 RepaintBoundary（RenderObjectWidget），
// 子节点走 Element.updateRenderObject，不经过 Element.rebuild，debugOnRebuildDirtyWidget
// 根本收不到 —— 那种断言在结构上不可能失败，等于没断言。
import 'package:flutter/material.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/main.dart';
import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/models/chat_item.dart';
import 'package:ai_terminal/pages/terminal_page.dart';
import 'package:ai_terminal/providers/agent_provider.dart';
import 'package:ai_terminal/providers/terminal_provider.dart';
import 'package:ai_terminal/services/daos.dart';

class _NoConnectTerminalNotifier extends TerminalNotifier {
  _NoConnectTerminalNotifier(super.ref);

  @override
  Future<TerminalTab?> connectLocalTab(
    TerminalTab tab, {
    bool? hadConnectedBefore,
    int? columns,
    int? rows,
  }) async {
    // Agent 面板在「首连中/失败」时显示占位视图、不渲染会话，所以 tab 必须处于
    // 已连接状态才看得到消息列表；同时不真起 PTY —— 页面对 localService 的调用
    // 全是 `?.`，留 null 是安全的。改完 status 要发布一次，否则 UI 停在旧快照。
    tab.status = TabStatus.connected;
    state = state.copyWith(tabs: [...state.tabs]);
    return tab;
  }
}

/// 播种用的 notifier：状态在页面挂载并跑完自己的会话加载之后再写。
/// 构造期写不行 —— AgentNotifier 会按当前 host 从库里恢复会话（见
/// `_chatItemsFromConversation`），那一步是异步的，会把构造期塞进去的 chatItems
/// 直接覆盖成空，于是面板显示空态、用例的 0 次变成假绿。
class _SeededAgentNotifier extends AgentNotifier {
  void seed(List<ChatItem> items) => state = state.copyWith(chatItems: items);
}

/// 真实形状的会话：每条 assistant 带思考/命令/结果三张卡片。
/// 只塞文本不塞事件的话卡片根本不出现，等于没内容。
List<ChatItem> _makeItems(int rounds) {
  final out = <ChatItem>[];
  for (var i = 0; i < rounds; i++) {
    out.add(ChatItem(
      role: 'user',
      content: '第 $i 轮：帮我看下服务状态并清理临时文件，顺便确认磁盘占用情况',
    ));
    out.add(ChatItem(
      role: 'assistant',
      content: '第 $i 轮结论：服务运行正常，已清理临时目录，磁盘剩余充足。',
      events: [
        AgentEvent()
          ..id = 't$i'
          ..type = AgentEventType.thought
          ..text = '需要先确认服务状态，再决定清理范围，避免误删正在使用的文件',
        AgentEvent()
          ..id = 'c$i'
          ..type = AgentEventType.command
          ..command =
              'systemctl status nginx && du -sh /tmp/* | sort -h | tail -n 20'
          ..description = '查看服务状态并列出最占空间的临时文件'
          ..toolName = 'exec_command',
        AgentEvent()
          ..id = 'r$i'
          ..type = AgentEventType.result
          ..commandId = 'c$i'
          ..success = true
          ..exitCode = 0
          ..durationMs = 128
          ..output = List.generate(
                  2,
                  (k) =>
                      '  输出行 $k: active (running) since Mon 2026-11-30 09:0$i:11 CST')
              .join('\n'),
      ],
    ));
  }
  return out;
}

const Size _phoneSize = Size(1080, 2340);
const double _phoneDpr = 2.75;
const double _imeInsetDp = 300.0;
const int _framesPerAnimation = 18;

/// 消息卡片：`_buildAgentChatList` 的 itemBuilder 给每条消息套一层
/// RepaintBoundary(key: ValueKey('agent_<role>_<idx>'))，这是卡片唯一能稳定定位的
/// 句柄 —— 气泡本体是页面里的私有方法 `_buildMessageBubble`，没有独立 widget 类型。
/// 注意它只能用来断言「内容渲染出来了」，不能用来数重建（见文件头）。
Finder _cardFinder() => find.byWidgetPredicate((w) {
      final k = w.key;
      return k is ValueKey<String> && k.value.startsWith('agent_');
    });

/// 一段窗口内的重建统计。
class _Counts {
  _Counts(this.repeats, this.viaPage, this.fresh, this.viaPageInCards, this.sources);

  /// 重复构建总次数（同一 element 被建第二次及以后）
  final int repeats;

  /// 其中祖先链上 TerminalPage 本帧也被重建的次数 —— 本用例钉的对象
  final int viaPage;

  /// 首次构建次数（含挂载）
  final int fresh;

  /// viaPage 里落在会话卡片子树内的次数
  final int viaPageInCards;

  /// 重复构建按「最近的被重建上游 ComponentElement」归类的直方图，只用于报错时指路
  final Map<String, int> sources;
}

void main() {
  testWidgets('键盘弹收不由页面重建推出 Agent 会话子树（30 轮，含命令/结果卡片）',
      (tester) async {
    addTearDown(tester.view.reset);
    tester.view
      ..physicalSize = _phoneSize
      ..devicePixelRatio = _phoneDpr
      ..padding = const FakeViewPadding(bottom: 24.0 * _phoneDpr)
      ..viewPadding = const FakeViewPadding(
          top: 32.0 * _phoneDpr, bottom: 24.0 * _phoneDpr);

    // 面板可见性：代码默认收起（_defaultAiPanelVisible=false），真机上是用户在设置里
    // 存过 aiPanelVisible=true 才展开的。这里预置同一状态，否则会话列表根本不挂载。
    // 测试环境 DbInit 未初始化，SettingsDao.set 会降级为只写内存缓存 —— 正好够用。
    await SettingsDao.set('aiPanelVisible', true);

    final agentNotifier = _SeededAgentNotifier();
    await tester.pumpWidget(ProviderScope(
      overrides: [
        terminalProvider
            .overrideWith((ref) => _NoConnectTerminalNotifier(ref)),
        agentProvider.overrideWith((ref) => agentNotifier),
      ],
      child: const AISTerminalApp(),
    ));
    // 建连链路里有一步 `await endOfFrame.timeout(300ms)`（取视图实测尺寸），
    // fake async 下必须带时长地推才走得完。
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 400));
    }

    // 会话加载跑完之后才播种，见 _SeededAgentNotifier 的注释
    agentNotifier.seed(_makeItems(30));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // 前置条件：内容真的渲染出来了，否则下面的 0 次毫无意义。
    expect(_cardFinder().evaluate().length, greaterThan(0),
        reason: '会话内容没渲染出来（面板没展开？），这条用例的 0 次不能算证据');

    // 先让常驻动画（头像眨眼、输入框光标）把自己稳定到稳态，避免首帧构建混进窗口。
    await tester.pump(const Duration(milliseconds: 400));

    var repeats = 0;
    var viaPage = 0;
    var viaPageInCards = 0;
    var fresh = 0;
    final rebuilt = <Element>{};
    final sources = <String, int>{};
    // element 身份 → 是否已经建过。跨窗口保留、绝不清空：这是 element 自身的历史属性，
    // 每个窗口清一次的话，「上一帧刚建过、这一帧又建」就只在第一个窗口里判得出来。
    final everBuilt = <Element>{};

    bool _inCard(Element e, List<Element> chain) {
      // 「卡片子树内」= 祖先链上（不含自身）存在带 agent_ key 的卡片根。
      // 这一层与键盘高度彻底无关：气泡内容是 Markdown/命令/结果，IME 多高都长一样。
      for (var i = 1; i < chain.length; i++) {
        final k = chain[i].widget.key;
        if (k is ValueKey<String> && k.value.startsWith('agent_')) return true;
      }
      return false;
    }

    void note(Element element, bool unusedBuiltOnce) {
      // 第二参数刻意不用：见文件头，未开 debugPrintRebuildDirtyWidgets 时恒为 false。
      // add 返回 true = 此前不在集合里 = 这次是首次构建
      if (everBuilt.add(element)) {
        fresh++;
        return;
      }
      repeats++;
      rebuilt.add(element);
    }

    /// 跑一段帧：每帧把 IME 高度设成 [heights] 里对应的 dp 值。
    Future<_Counts> window(List<double> heights) async {
      repeats = 0;
      viaPage = 0;
      viaPageInCards = 0;
      fresh = 0;
      rebuilt.clear();
      sources.clear();
      debugOnRebuildDirtyWidget = note;
      try {
        for (final h in heights) {
          tester.view.viewInsets = FakeViewPadding(bottom: h * _phoneDpr);
          await tester.pump();
        }
      } finally {
        debugOnRebuildDirtyWidget = null;
      }
      // 归因。两条规则都是必需的，缺一条就会报错方向：
      //  · 跳过 RenderObjectElement —— 它们走 updateRenderObject 不触发钩子，永远不在
      //    rebuilt 里；一旦「父亲不在重建集合就停」，链条会在第一个 RenderObjectWidget
      //    （Row/Column/MouseRegion/SliverList…）处断掉，报出来的全是无辜的中间层。
      //  · 「最近的上游」与「链上是否出现过页面」分开算。找最靠上的被重建祖先没用：
      //    _MediaQueryFromView 每帧必重建且是全体祖先，一切都会归到它头上。
      for (final e in rebuilt) {
        final chain = e.debugGetDiagnosticChain();
        String? nearest;
        var pushedByPage = false;
        for (var i = 1; i < chain.length; i++) {
          final el = chain[i];
          if (el is RenderObjectElement) continue;
          if (!rebuilt.contains(el)) continue;
          nearest ??= el.widget.runtimeType.toString();
          if (el.widget is TerminalPage) pushedByPage = true;
        }
        if (pushedByPage) {
          viaPage++;
          if (_inCard(e, chain)) viaPageInCards++;
        }
        final key = nearest ?? '<direct-dependent>';
        sources[key] = (sources[key] ?? 0) + 1;
      }
      return _Counts(repeats, viaPage, fresh, viaPageInCards, Map.of(sources));
    }

    // 对照窗口：完全不动 viewInsets（保持 0），同样推 36 帧。
    // 这一窗口里的重建是常态噪声 —— 光标闪烁、头像眨眼这类自带 ticker 的东西，
    // 与键盘无关。扣掉它才能把「键盘做出来的」和「本来就在跑的」分开。
    final ambient = await window(List.filled(_framesPerAnimation * 2, 0.0));

    // 被测窗口：一次完整的键盘弹收（升 18 帧 + 降 17 帧），与对照窗口同帧数。
    final up = List.generate(
        _framesPerAnimation, (i) => _imeInsetDp * (i + 1) / _framesPerAnimation);
    final down = List.generate(
        _framesPerAnimation - 1,
        (i) => _imeInsetDp * (_framesPerAnimation - 2 - i) / _framesPerAnimation);
    final kbd = await window([...up, ...down]);

    // 牙齿：窗口里确实在渲染新东西（视口高度真的变了、卡片列表真的在挂载条目）。
    // 注意不能用 kbd.repeats 当牙齿：修复生效后它仍不为 0（框架自身那份，见文件头），
    // 而 fresh 修不修都该 >0，拿它当牙齿不会把结论和断言绑成一圈。
    expect(kbd.fresh, greaterThan(0),
        reason: '键盘窗口里连一次首次构建都没有 = viewInsets 没派发到位，0 不能算证据');
    expect(_cardFinder().evaluate().length, greaterThan(0),
        reason: '动画结束后内容不在了，说明中途被空态顶掉');

    // 结论：键盘这 36 帧里，不该有任何 element 是因为「页面重建」而被连带重推的。
    expect(kbd.viaPage - ambient.viaPage, 0,
        reason: '一次键盘弹收（${_framesPerAnimation * 2} 帧，IME 高 ${_imeInsetDp.toInt()}dp）'
            '里 ${kbd.viaPage} 个 element 的重复构建是由 TerminalPage 自身重建推出来的'
            '（静止对照 ${ambient.viaPage}），其中 ${kbd.viaPageInCards} 个落在会话卡片子树内。'
            '页面重建 = 整棵子树重推一遍，会话越长可见卡片越多、倍数跟着涨，'
            '这正是「内容多时键盘更卡」的直接来源。成因见 media_query_rebuild_scope_test：'
            '页面里残留的无切面 MediaQuery.of 让它每帧随 IME 高度重建。'
            '本次键盘窗口总重复构建 ${kbd.repeats}（对照 ${ambient.repeats}，'
            '首建 ${kbd.fresh} 不计入），其中不由页面推出来的那部分归因于框架自身的'
            '无切面 MediaQuery 消费者：${_fmt(kbd.sources)}');
    // 收尾：头像眨眼是自续的 Future.delayed 循环，dispose 只会让下一跳空转，
    // 撤销不了已经排队的那一条，fake clock 下留下一条 pending timer 就会报
    // "A Timer is still pending"。先摘掉页面，再把时钟推过 blinkInterval 排干。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });
}

String _fmt(Map<String, int> sources) {
  final sorted = sources.entries.toList()
    ..sort((a, b) => b.value - a.value);
  return sorted.take(8).map((e) => '${e.key}=${e.value}').join(', ');
}
