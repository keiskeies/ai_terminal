// 手机竖屏底栏层叠预算（WP2）—— 设计稿的验收口径落在真实终端页上。
//
// 背景：`_buildBottomBar` 是批准条 / 重连横幅 / 运行条 / 执行清单 / 目标横幅 /
// 记忆候选 / 输入框 / 指标条纵向堆出来的栈。手机竖屏聊天视口实测只有 140–220px，
// 若八层都按桌面尺寸常驻，输入框上方会被挤成一条缝（见设计稿 F3）。
//
// 本文件钉三件事：
//  1. 纯函数 `resolveBottomStack` 的规则（R-A 高层至多 2 个、批准条最高优先、
//     桌面原样透传）—— 规则与像素无关，直接单测；
//  2. 360×780 手机视口 + 最坏态（运行中 + 目标 + 7 步计划 + 记忆候选）下
//     底栏总高 ≤ 0.45 × 780（设计稿验收），折叠清单/记忆/目标都真的收成了
//     单行形态；批准条出现时输入框 + 批准条 + 指标条 ≤ 视口 − 100；
//  3. 桌面 1280×800 所有层在场时仍走完整形态（dense 全关、清单自动展开）。
//
// 手机态靠 `TerminalPage(isMobileOverride: true)` 注入：`_isMobile` 在
// `flutter test`（macOS/Linux）上恒为 false，既有测试永远走不到手机分支（R4）。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/models/agent_goal.dart';
import 'package:ai_terminal/models/agent_model.dart';
import 'package:ai_terminal/models/host_memory.dart';
import 'package:ai_terminal/models/host_memory_candidate.dart';
import 'package:ai_terminal/models/plan_step.dart';
import 'package:ai_terminal/pages/terminal_page.dart';
import 'package:ai_terminal/providers/agent_provider.dart';
import 'package:ai_terminal/providers/terminal_provider.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/widgets/agent_goal_banner.dart';
import 'package:ai_terminal/widgets/ai_bottom_stack.dart';
import 'package:ai_terminal/widgets/ai_prompt_input.dart';
import 'package:ai_terminal/widgets/memory_candidate_card.dart';
import 'package:ai_terminal/widgets/operation_sheet.dart';
import 'package:ai_terminal/widgets/plan_panel.dart';

/// 不起真实 PTY：只把 tab 标成已连接，让 AI 面板渲染出会话区与底栏。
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

/// 播种用的 notifier：状态在页面跑完自己的会话加载之后才写（构造期写会被
/// `_restoreFromPersistence` 覆盖成空态，见 agent_message_rebuild_keyboard_test.dart）。
class _SeededAgentNotifier extends AgentNotifier {
  void seed(AgentState s) => state = s;
}

const Size _phone = Size(360, 780);
const Size _desktop = Size(1280, 800);

/// 7 步计划：前 2 步完成、第 3 步进行中 —— 折叠头部据此显示「2/7 · 第 3 步」。
List<PlanStep> _sevenStepPlan() => [
      for (var i = 0; i < 7; i++)
        PlanStep(
          title: '步骤 ${i + 1}',
          status: i < 2
              ? PlanStepStatus.completed
              : i == 2
                  ? PlanStepStatus.inProgress
                  : PlanStepStatus.pending,
        ),
    ];

/// 最坏态：任务运行中 + 有目标 + 7 步计划 + 记忆候选（设计稿 WP2 验收口径）。
///
/// [withMemory] 为 false 用于桌面运行态对照：真实链路里记忆候选只在任务
/// **成功结束**后由引擎产出（`onHostMemoryCandidates`），运行中与它互斥；
/// 两者同屏只存在于合成状态，而桌面右栏全高也只有 ~700px，合成态在 HEAD
/// 上就已经溢出 65px（实测），不是本次改动引入的。
AgentState _worstCase({
  bool waitingConfirm = false,
  bool withMemory = true,
}) {
  final plan = _sevenStepPlan();
  final now = DateTime.now();
  return AgentState(
    status: waitingConfirm
        ? AgentStatus.waitingConfirm
        : AgentStatus.executing,
    pendingConfirmCommand: waitingConfirm ? 'rm -rf /var/log/old/*.log' : null,
    currentTask: AgentTask(
      id: 'task-worst',
      goal: '清理磁盘并升级 nginx 配置',
      currentStep: '重载 nginx',
      phase: '执行变更',
      status: waitingConfirm
          ? AgentStatus.waitingConfirm
          : AgentStatus.executing,
      createdAt: now.subtract(const Duration(seconds: 42)),
      elapsedSeconds: 42,
      rounds: 1,
      aiCalls: 3,
      successCount: 2,
      failureCount: 0,
      tokenTotal: 12800,
      contextTokens: 12000,
      cacheHitPercent: 62,
    ),
    chatItems: [
      ChatItem(role: 'user', content: '清理磁盘并升级 nginx 配置'),
      ChatItem(
        role: 'assistant',
        content: '已开始执行。',
        events: [AgentEvent.plan(plan, id: 'plan-worst')],
      ),
    ],
    goal: AgentGoal(
      id: 'goal-worst',
      hostId: 'local',
      objective: '把 /var 使用率降到 80% 以下并保持 nginx 配置为最新',
      createdAt: now.subtract(const Duration(minutes: 3)),
      updatedAt: now,
    ),
    pendingMemoryCandidates: withMemory ? _memoryBatch : null,
  );
}

/// 终态 + 记忆候选：真实链路里记忆候选的唯一出现时机（任务成功后）。
AgentState _completedWithMemory() {
  final plan = _sevenStepPlan();
  final now = DateTime.now();
  return AgentState(
    status: AgentStatus.completed,
    currentTask: AgentTask(
      id: 'task-done',
      goal: '清理磁盘并升级 nginx 配置',
      status: AgentStatus.completed,
      createdAt: now.subtract(const Duration(minutes: 2)),
      elapsedSeconds: 96,
      rounds: 1,
      aiCalls: 4,
      successCount: 3,
      failureCount: 0,
      tokenTotal: 12800,
      contextTokens: 12000,
      cacheHitPercent: 62,
    ),
    chatItems: [
      ChatItem(role: 'user', content: '清理磁盘并升级 nginx 配置'),
      ChatItem(
        role: 'assistant',
        content: '已完成。',
        events: [AgentEvent.plan(plan, id: 'plan-done')],
      ),
    ],
    pendingMemoryCandidates: _memoryBatch,
  );
}

const HostMemoryCandidateBatch _memoryBatch = HostMemoryCandidateBatch(
  hostId: 'local',
  taskId: 'task-worst',
  candidates: [
    HostMemoryCandidate(
      kind: HostMemoryKind.deployment,
      memKey: 'nginx.conf',
      content: 'nginx 配置位于 /etc/nginx/nginx.conf，重载用 systemctl reload nginx',
      importance: 3,
    ),
    HostMemoryCandidate(
      kind: HostMemoryKind.role,
      memKey: 'web',
      content: '这台主机是生产 web 节点',
      importance: 2,
    ),
  ],
);

Future<_SeededAgentNotifier> _pumpTerminalPage(
  WidgetTester tester, {
  required Size size,
  required bool mobile,
  AgentState? seed,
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
  if (seed != null) {
    agentNotifier.seed(seed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }
  return agentNotifier;
}

/// 底栏容器：AI 面板里包住 `AIPromptInput` 的那条带顶边线的 Container。
/// `AIPromptInput` 自身也是 Container，所以从它往上找 decoration 为
/// 带顶部 border 的 BoxDecoration 的那一层（只有 `_buildBottomBar` 这一处）。
Finder _bottomBarFinder() {
  final input = find.byType(AIPromptInput);
  final bar = find.ancestor(
    of: input,
    matching: find.byWidgetPredicate((w) {
      if (w is! Container) return false;
      final deco = w.decoration;
      if (deco is! BoxDecoration) return false;
      final border = deco.border;
      if (border is! Border) return false;
      return border.top.style != BorderStyle.none && border.top.width > 0;
    }),
  );
  expect(bar, findsOneWidget, reason: '底栏容器（顶边线那条）应当唯一');
  return bar;
}

Rect _bottomBarRect(WidgetTester tester) {
  final input = find.byType(AIPromptInput);
  final rect = tester.getRect(_bottomBarFinder());
  expect(rect.top, lessThanOrEqualTo(tester.getRect(input).top));
  expect(rect.bottom, greaterThanOrEqualTo(tester.getRect(input).bottom));
  return rect;
}

void main() {
  setUp(() async {
    // 测试环境 DbInit 未初始化，SettingsDao.set 只写内存缓存 —— 够用。
    await SettingsDao.set('aiPanelVisible', true);
    await SettingsDao.remove('aiPanelWidthV2');
    await SettingsDao.remove('aiPanelPosition');
  });

  group('resolveBottomStack（纯规则）', () {
    BottomStackLayers resolve({
      bool compact = true,
      bool approvalPending = false,
      bool reconnecting = false,
      bool liveOperation = false,
      bool planPinned = false,
      bool goal = false,
      bool memoryCandidates = false,
      bool hasTask = false,
    }) =>
        resolveBottomStack(
          compact: compact,
          approvalPending: approvalPending,
          reconnecting: reconnecting,
          liveOperation: liveOperation,
          planPinned: planPinned,
          goal: goal,
          memoryCandidates: memoryCandidates,
          hasTask: hasTask,
        );

    test('桌面：原样透传，不做任何压缩/淘汰', () {
      final r = resolve(
        compact: false,
        approvalPending: true,
        reconnecting: true,
        liveOperation: true,
        planPinned: true,
        goal: true,
        memoryCandidates: true,
        hasTask: true,
      );
      expect(r.approvalBar, isTrue);
      expect(r.reconnecting, isTrue);
      expect(r.liveOperation, isTrue);
      expect(r.plan, isTrue);
      expect(r.goal, isTrue);
      expect(r.goalDense, isFalse, reason: '桌面目标横幅保持两行');
      expect(r.memory, isTrue);
      expect(r.metrics, isTrue);
    });

    test('手机最坏态：两个高层名额给运行条 + 折叠清单，目标压单行，记忆保留', () {
      final r = resolve(
        liveOperation: true,
        planPinned: true,
        goal: true,
        memoryCandidates: true,
        hasTask: true,
      );
      expect(r.approvalBar, isFalse);
      expect(r.liveOperation, isTrue);
      expect(r.plan, isTrue);
      expect(r.goal, isTrue);
      expect(r.goalDense, isTrue, reason: '有贴底清单时目标压成单行');
      expect(r.memory, isTrue);
      expect(r.metrics, isTrue);
    });

    test('R-A：高层超过 2 个时按优先级淘汰（重连横幅 > 运行条 > 折叠清单）', () {
      final r = resolve(
        reconnecting: true,
        liveOperation: true,
        planPinned: true,
        goal: true,
        memoryCandidates: true,
        hasTask: true,
      );
      expect(r.reconnecting, isTrue);
      expect(r.liveOperation, isTrue);
      expect(r.plan, isFalse, reason: '第三个高层（折叠清单）本次让位');
      expect(r.goalDense, isFalse, reason: '清单不在场时目标恢复两行');
      // 重连横幅在场时压掉指标条（角色表：互斥）
      expect(r.metrics, isFalse);
      // 记忆 chip 是 32px 单行，不占名额
      expect(r.memory, isTrue);
    });

    test('批准条最高优先：其余常驻层让位，但运行条保留（WP5 批准态可暂停/停止），指标条保留', () {
      final r = resolve(
        approvalPending: true,
        reconnecting: true,
        liveOperation: true,
        planPinned: true,
        goal: true,
        memoryCandidates: true,
        hasTask: true,
      );
      expect(r.approvalBar, isTrue);
      expect(r.reconnecting, isFalse);
      // WP5：批准态下任务仍在跑（waitingConfirm），必须留着唯一能暂停/停止的
      // 运行条；批准条本身不占高层名额，高层数仍 ≤ 2。
      expect(r.liveOperation, isTrue);
      expect(r.plan, isFalse);
      expect(r.goal, isFalse);
      expect(r.memory, isFalse);
      expect(r.metrics, isTrue);
    });

    test('WP5：批准态但没有当前任务（手动播放）时运行条不出现', () {
      final r = resolve(
        approvalPending: true,
        liveOperation: false,
        hasTask: false,
      );
      expect(r.approvalBar, isTrue);
      expect(r.liveOperation, isFalse);
      expect(r.metrics, isFalse);
    });

    test('没有任务时不显示指标条；无内存候选/目标时对应层不出现', () {
      final r = resolve();
      expect(r.metrics, isFalse);
      expect(r.goal, isFalse);
      expect(r.memory, isFalse);
      expect(r.plan, isFalse);
    });
  });

  group('手机 360×780 底栏预算', () {
    testWidgets('最坏态底栏总高 ≤ 0.45×视口，且各层确实收成紧凑形态', (tester) async {
      await _pumpTerminalPage(tester, size: _phone, mobile: true,
          seed: _worstCase());
      expect(tester.takeException(), isNull);

      // 前置条件：最坏态的层都真的渲染出来了，否则下面的预算没有意义
      expect(find.byType(LiveOperationBar), findsOneWidget);
      expect(find.byType(PlanPanel), findsOneWidget);
      expect(find.byType(AgentGoalBanner), findsOneWidget);
      expect(find.byType(MemoryCandidateCard), findsOneWidget);
      expect(find.byType(AgentMetricsBar), findsOneWidget);

      // 运行条：紧凑态元信息压成一行（阶段 + 计时，不再 Wrap 折成两行），
      // 三个按钮仍是 40px 触控目标
      final live = tester.widget<LiveOperationBar>(find.byType(LiveOperationBar));
      expect(live.dense, isTrue);
      final liveMetaTexts = find.descendant(
        of: find.byType(LiveOperationBar),
        matching: find.byType(Text),
      );
      // 目标标题 1 行 + 元信息 2 段（阶段、计时）
      expect(liveMetaTexts, findsNWidgets(3));
      expect(find.textContaining('执行变更'), findsOneWidget);
      expect(find.textContaining(' 成功'), findsNothing,
          reason: '成功/失败步数由紧邻的指标条「N 步」承担，不重复');
      expect(tester.getSize(find.byType(LiveOperationBar)).height,
          lessThanOrEqualTo(62),
          reason: '紧凑态：按钮 40 + 上下内边距 6×2 + 边框 2 + 下边距 8 = 62 以内');
      final btnSize = tester.getSize(find.descendant(
          of: find.byType(LiveOperationBar),
          matching: find.byType(IconButton)).first);
      expect(btnSize.width, greaterThanOrEqualTo(40), reason: 'WP5：触控目标不小于 40');
      expect(btnSize.height, greaterThanOrEqualTo(40));
      // 紧凑态不重复报计划进度（折叠清单头部已有 2/7 胶囊，R-C）
      expect(find.textContaining('计划 2/7'), findsNothing);

      // R-B：计划默认折叠为一行头部，头部仍带当前步
      final plan = tester.widget<PlanPanel>(find.byType(PlanPanel));
      expect(plan.initiallyCollapsed, isTrue);
      expect(find.text('2/7'), findsOneWidget);
      expect(find.textContaining('第 3 步 · 步骤 3'), findsOneWidget);
      expect(find.text('步骤 1'), findsNothing);
      expect(tester.getSize(find.byType(PlanPanel)).height,
          lessThanOrEqualTo(48), reason: '折叠清单只占一行');

      // 记忆候选：手机是 32px 单行 chip，完整卡片内容收起
      final memory = tester.widget<MemoryCandidateCard>(
          find.byType(MemoryCandidateCard));
      expect(memory.dense, isTrue);
      expect(find.textContaining('建议记住：'), findsOneWidget);
      expect(tester.getSize(find.byType(MemoryCandidateCard)).height,
          lessThanOrEqualTo(32 + 8), reason: 'chip 32px + 下边距 8');

      // 目标横幅：与清单同时在场 → 单行紧凑
      final goal = tester.widget<AgentGoalBanner>(find.byType(AgentGoalBanner));
      expect(goal.dense, isTrue);

      // 输入框：手机一行起步
      final input = tester.widget<AIPromptInput>(find.byType(AIPromptInput));
      expect(input.dense, isTrue);
      final field = tester.widget<TextField>(find.descendant(
          of: find.byType(AIPromptInput), matching: find.byType(TextField)));
      expect(field.minLines, 1);

      // 预算：底栏总高 ≤ 0.45 × 视口高（设计稿验收）
      final bar = _bottomBarRect(tester);
      final budget = _phone.height * 0.45;
      expect(bar.height, lessThanOrEqualTo(budget),
          reason: '底栏实测 ${bar.height.toStringAsFixed(1)}px，预算 ${budget.toStringAsFixed(1)}px');
      // 底栏贴底：下沿就是视口下沿之前的最后一层（手机上有快捷按键行，故用 >= 视口高 - 120 粗判它确实在底部）
      expect(bar.bottom, greaterThan(_phone.height - 130));
    });

    testWidgets('批准条出现时：批准条 + 输入框 + 指标条 ≤ 视口 − 100', (tester) async {
      await _pumpTerminalPage(tester, size: _phone, mobile: true,
          seed: _worstCase(waitingConfirm: true));
      expect(tester.takeException(), isNull);

      expect(find.textContaining('rm -rf /var/log/old/*.log'), findsWidgets,
          reason: '批准条要钉在底栏且永远可见');
      expect(find.byType(AgentMetricsBar), findsOneWidget);
      // WP5：批准态下仍要能暂停/停止 → 运行条保留（唯一高层名额）；
      // 其余高层仍然让位
      expect(find.byType(LiveOperationBar), findsOneWidget);
      expect(find.byType(PlanPanel), findsNothing);
      expect(find.byType(MemoryCandidateCard), findsNothing);
      expect(find.byType(AgentGoalBanner), findsNothing);

      final bar = _bottomBarRect(tester);
      // 验收口径：批准条 + 输入框 + 指标条 ≤ 视口 − 100（聊天视口至少留 100px）。
      // 底栏里此时只剩这三段 + 内边距，整条底栏就是它们的上界。
      expect(bar.height, lessThanOrEqualTo(_phone.height - 100),
          reason: '底栏实测 ${bar.height.toStringAsFixed(1)}px，批准态上限 ${_phone.height - 100}px');
      // 三步都在底栏内且互不重叠（从上到下：批准条 → 输入框 → 指标条）
      final inputRect = tester.getRect(find.byType(AIPromptInput));
      final metricsRect = tester.getRect(find.byType(AgentMetricsBar));
      expect(metricsRect.top, greaterThanOrEqualTo(inputRect.bottom - 0.01));
      expect(bar.top, lessThanOrEqualTo(inputRect.top));
    });
  });

  group('桌面 1280×800 不劣化', () {
    // 桌面验收原话是「所有层在场时与改前像素级一致」。记忆候选只在任务成功后
    // 出现（与运行条/贴底清单互斥），所以「所有层在场」拆成两个真实态来钉：
    // 运行态（运行条 + 展开清单 + 目标），终态（记忆候选完整卡）。
    testWidgets('运行态：运行条元信息仍折行、清单自动展开、目标两行、输入两行', (tester) async {
      await _pumpTerminalPage(tester, size: _desktop, mobile: false,
          seed: _worstCase(withMemory: false));
      expect(tester.takeException(), isNull);

      expect(find.byType(LiveOperationBar), findsOneWidget);
      expect(find.byType(PlanPanel), findsOneWidget);
      expect(find.byType(AgentGoalBanner), findsOneWidget);
      expect(find.byType(MemoryCandidateCard), findsNothing);
      expect(find.byType(AgentMetricsBar), findsOneWidget);

      // 运行条完整形态：dense 关闭，元信息含计划进度（与紧凑态对照）
      expect(
          tester.widget<LiveOperationBar>(find.byType(LiveOperationBar)).dense,
          isFalse);
      expect(find.textContaining('计划 2/7'), findsOneWidget);
      // HEAD 基线实测（1280×800 同种子）：运行条 79px（含下边距 8）
      expect(tester.getSize(find.byType(LiveOperationBar)).height,
          closeTo(79, 1), reason: '与改前基线一致（WP2 桌面不劣化）');

      expect(tester.widget<PlanPanel>(find.byType(PlanPanel)).initiallyCollapsed,
          isFalse);
      // 7 步 ≤ 8：桌面保持自动展开
      expect(find.text('步骤 1'), findsOneWidget);
      // HEAD 基线实测：展开的 7 步清单 215px
      expect(tester.getSize(find.byType(PlanPanel)).height, closeTo(215, 1));

      expect(tester.widget<AgentGoalBanner>(find.byType(AgentGoalBanner)).dense,
          isFalse);
      // HEAD 基线实测：两行目标横幅 61px
      expect(tester.getSize(find.byType(AgentGoalBanner)).height,
          closeTo(61, 1));

      final input = tester.widget<AIPromptInput>(find.byType(AIPromptInput));
      expect(input.dense, isFalse);
      final field = tester.widget<TextField>(find.descendant(
          of: find.byType(AIPromptInput), matching: find.byType(TextField)));
      expect(field.minLines, 2);
    });

    testWidgets('终态：记忆候选走完整卡片（不是 chip）', (tester) async {
      await _pumpTerminalPage(tester, size: _desktop, mobile: false,
          seed: _completedWithMemory());
      expect(tester.takeException(), isNull);

      expect(find.byType(MemoryCandidateCard), findsOneWidget);
      expect(find.byType(LiveOperationBar), findsNothing);
      // 终态后贴底清单消失，会话流里那份历史清单恢复显示（不属于底栏）
      expect(
          find.descendant(
              of: _bottomBarFinder(), matching: find.byType(PlanPanel)),
          findsNothing);

      expect(
          tester.widget<MemoryCandidateCard>(find.byType(MemoryCandidateCard))
              .dense,
          isFalse);
      // 完整卡片而不是 chip：不出现「建议记住：」前缀，候选正文逐条展示
      expect(find.textContaining('建议记住：'), findsNothing);
      expect(find.textContaining('nginx 配置位于'), findsOneWidget);
      expect(find.textContaining('这台主机是生产 web 节点'), findsOneWidget);
      // HEAD 基线实测：两张候选的完整卡片 289px
      expect(tester.getSize(find.byType(MemoryCandidateCard)).height,
          closeTo(289, 1));
    });
  });
}
