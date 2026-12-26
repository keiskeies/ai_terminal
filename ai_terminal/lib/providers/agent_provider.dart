import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/agent_model.dart';
import '../models/agent_event.dart';
import '../models/agent_memory.dart';
import '../models/agent_goal.dart';
import '../models/agent_permission_mode.dart';
import '../models/ai_model_config.dart';
import '../models/conversation.dart';
import '../services/agent_engine.dart';
import '../services/termination_guard.dart';
import '../services/agent_host_registry.dart';
import '../services/agent_stream_reducer.dart';
import '../services/ai_service.dart';
import '../services/compaction_facts.dart';
import '../services/ai_model_selection_service.dart';
import '../services/command_executor.dart';
import '../services/conversation_service.dart';
import '../services/conversation_title_service.dart';
import '../services/history_policy.dart';
import '../services/local_access.dart';
import '../core/credentials_store.dart';
import '../core/ui_text.dart';
import '../services/daos.dart';
import '../utils/goal_continuation.dart';
import '../utils/token_estimator.dart';
import '../core/l10n_holder.dart';
import '../models/agent_state.dart';
import '../models/chat_item.dart';
import '../models/host_memory_candidate.dart';
import '../services/host_memory_extractor.dart';
export '../models/agent_state.dart';
export '../models/chat_item.dart';

/// 流式更新节流间隔（毫秒）
/// 流式更新节流间隔（毫秒）。120ms 约 8fps，肉眼仍连贯，但把
/// 「整页重建 + Markdown 重解析」的次数从 12.5 次/秒降到 8 次/秒。
const int _agentStreamThrottleMs = 120;

/// 自动压缩阈值（轮数兜底）：超过 20 轮（40 条 user+assistant）触发。
///
/// token 触发线不再是写死数值，改按模型上下文窗口的比例算
/// （HistoryPolicy.compactionTokenRatio），见 [_maybeAutoCompact]。轮数阈值
/// 保留作兜底：小窗口模型按比例早早就该压，大窗口模型则不该等轮数攒够。
const int _compactThresholdRounds = 20;

/// 压缩后保留的最近原文轮数
const int _compactKeepRounds = 6;

/// 压缩发起方：迟滞与净收益门控只约束自动触发，手动压缩必须真的执行。
enum CompactTrigger {
  /// 任务结束后的自动触发
  auto,

  /// 用户在终端菜单里点的「压缩记忆」
  manual,
}

/// 自动压缩被跳过的原因（都不是失败，不得写 error 态）
enum CompactSkipReason {

  /// 估值后腾不出窗口 [HistoryPolicy.compactionMinBenefitRatio] 的空间
  noBenefit,

  /// 距上次压缩后的占用增长不足一个迟滞带，压了也是白烧一次模型
  cooldown,
}

/// 一次压缩的结论：要么跳过并给出原因，要么落库并给出度量。
///
/// 字段就是 D5 那条日志的字段，不做第二次组装——度量与判据同源才不会出现
/// 「日志说省了 3 万、门控按另一套数算」这种自相矛盾。
class CompactOutcome {
  final bool applied;
  final CompactSkipReason? skipReason;

  /// 压缩前占用：优先 provider usage（含 system prompt + 工具描述），
  /// 无 usage 时为本地估算并置 [estimated]
  final int beforeTokens;

  /// 压缩后占用的本地估算，按压缩真正落地后的 AI 历史算
  final int estimatedAfterTokens;

  /// beforeTokens − estimatedAfterTokens，跳过时是「本来能省多少」
  final int freedTokens;

  /// 占用读数里是否含估算成分（provider 未回 usage，或整个值都是估算）
  final bool estimated;

  /// 摘要两个区的字符数，用于判断是哪一区把收益吃掉的
  final int pinnedChars;
  final int progressChars;

  /// 吸收的消息条数；跳过时为候选条数（门控看的就是这批）
  final int absorbedMessages;

  /// 模型是否参与：false 表示本轮全是观测/状态噪声，走确定性合并
  final bool usedModel;

  const CompactOutcome({
    required this.applied,
    this.skipReason,
    this.beforeTokens = 0,
    this.estimatedAfterTokens = 0,
    this.freedTokens = 0,
    this.estimated = false,
    this.pinnedChars = 0,
    this.progressChars = 0,
    this.absorbedMessages = 0,
    this.usedModel = false,
  });
}

/// W3: 编译开关 — 灰度切到 Node Agent Core (默认 false)。
/// 用法: flutter run --dart-define=kUseNodeAgent=true
/// 当前 Phase 1: 仅做 guard 日志，实际走 Dart engine（Phase 2 完整接入 AgentBridge）。
const bool kUseNodeAgent = bool.fromEnvironment("kUseNodeAgent", defaultValue: false);

/// Agent Provider — 每个 hostId 独立 Agent 状态和记忆（持久化）
class AgentNotifier extends StateNotifier<AgentState> {
  AgentEngine? _engine;
  CommandExecutor? _executor;
  AIModelConfig? _modelConfig;

  /// R5: UI 状态层的终态收口入口（每 Notifier 一个实例，非 static）。
  /// provider 不持有 engine generation，故 generation 闭包返回常量；
  /// 仅用 terminateUi 收口 AgentState.status 的终态赋值。
  final TerminationGuard _uiTerminationGuard = TerminationGuard(
    hostId: null,
    generation: () => 0,
  );

  /// 多 host 状态注册表：管理每个 host 的状态、引擎、执行器、记忆等
  final AgentHostRegistry _registry = AgentHostRegistry();

  /// 流式内容 reducer：管理每个 host 的流式累积和节流
  final AgentStreamReducer _reducer = AgentStreamReducer();

  /// 每个 host 上次持久化的 assistant 内容长度，用于控制流式过程定期刷盘频率
  final Map<String, int> _lastPersistedLen = {};

  /// 每个 host 上次持久化时间：流式定期刷盘额外加 1.5s 时间门槛，
  /// 快速流（每秒数千字符）不再每 2000 字符就整会话序列化一次
  final Map<String, DateTime> _lastPersistedAt = {};

  /// 每个会话待写入的最新 assistant 快照。
  /// 流式/事件密集时只保留最后一份，避免把每个中间态都序列化落盘。
  final Map<
      String,
      ({
        String hostId,
        String content,
        List<AgentEvent>? events,
      })> _pendingPersist = {};

  /// 正在写盘的会话（同一会话串行，防止后写覆盖前写）
  final Set<String> _persistingConversations = {};

  /// 每个会话当前 drain 循环的 Future。steer 需要在追加补充消息前
  /// 等待所有待写 assistant 快照落盘，否则旧快照会写到新追加的占位消息上。
  final Map<String, Future<void>> _persistDrainFutures = {};

  /// 正在启动任务的 tab：防止同一 tab 在异步落盘窗口内重复发任务
  final Set<String> _startingScopes = {};

  /// 正在被某个 tab 启动任务的会话：两个 tab 共享同一会话查看时，必须串行使用
  final Map<String, String> _startingConversations = {};

  /// 每个 scope 当前压缩操作的令牌。旧压缩失败/完成时不能清掉新压缩的锁。
  final Map<String, Object> _compactTokens = {};

  /// 每个会话上次压缩**之后**的上下文占用读数，迟滞带的基准线。
  ///
  /// 按会话而不是按 scope 记：两个 tab 共享同一会话时迟滞是会话的属性。
  /// 只在成功落库后写，失败/跳过的压缩不该把基线推后。
  final Map<String, int> _postCompactOccupancy = {};

  /// 每个会话连续**增量**压缩的次数（D8）。计数跨 diff(重建不重置，因为重建后
  /// 仍以 append 收场)，用于在增量超过固定周期时触发一次全量重建。
  ///
  /// 生命周期与 [_postCompactOccupancy] 完全一致：会话清空/删除即移除，防止 id
  /// 复用把上一会话的计数带进新会话。
  final Map<String, int> _compactIncrementCount = {};

  /// startTask 异步启动窗口的代际令牌，防止旧落盘结果改写新任务。
  final Map<String, Object> _startTaskTokens = {};

  /// 启动窗口内用户已点过停止的 tab。
  /// 此时 state 已显示"运行中"、但 engine.startTask 还没真正执行，
  /// engine.cancelTask() 会因 _currentTask==null 变成 no-op；必须记住意图，
  /// 让 startTask 在每个 await 之后放弃启动。
  final Set<String> _cancelRequestedScopes = {};

  /// 当前引擎所属的 scopeId（终端 tab id，用于回调路由）
  String? _engineScopeId;

  /// 由 UI（terminal_page）注入：弹出掩码输入框向用户索取一个秘密（如 sudo 密码）。
  /// 返回 null 表示取消。
  ///
  /// 明文只经由引擎写进安全存储，不经过 Notifier、state、对话历史与审计日志
  /// （AGENTS.md R7）—— 所以这里只透传回调，Notifier 自己也不留副本。
  Future<String?> Function(String title, String message)? secretRequestHandler;

  /// 由 UI（terminal_page）注入：命令卡在确认类交互提示（yes/no、[Y/n] 等）时
  /// 弹出自由文本输入框。返回答案（空串 = 直接回车），null 表示取消。
  ///
  /// 与秘密不同：答案不是凭据，不进安全存储；但同样不经过 Notifier/state/
  /// 对话历史 —— 只透传给引擎，由引擎写进终端 stdin 与事件时间线。
  /// 密码类提示不走此通道（AGENTS.md R7）。
  Future<String?> Function(String prompt)? interactiveInputRequestHandler;

  /// 当前任务的本机目录权限弹窗。由 TerminalPage 注入，不修改全局白名单。
  Future<bool> Function(
    String path,
    String reason,
    LocalAccessMode mode,
  )? localDirRequestHandler;

  final ConversationService _convService = ConversationService();
  final ConversationTitleService _titleService = ConversationTitleService();

  /// 日志订阅取消函数
  void Function()? _logUnsubscribe;

  AgentNotifier() : super(AgentState()) {
    _loadStoredGoals();
    // 订阅 AgentLogger，将日志写入产生日志时的 hostId 会话（避免多 host 串台）
    _logUnsubscribe = agentLogger
        .subscribe((level, tag, message, timestamp, hostId, conversationId) {
      // 任务日志优先按任务开始时的会话路由：同 host 多 tab 并行时
      // hostId 相同，只有 conversationId 能区分各自该写哪个会话。
      final effectiveHostId =
          hostId ?? _registry.getHostId(_registry.activeScopeId ?? '');
      if (conversationId == null && effectiveHostId == null) return;
      _convService
          .appendAgentLog(
        effectiveHostId ?? 'local',
        level: level,
        tag: tag,
        message: message,
        conversationId: conversationId,
      )
          .catchError((e) {
        debugPrint('[AgentNotifier] 日志写入失败: $e');
      });
    });
  }

  /// 获取当前 tab（scope）的记忆实例（不存在则创建）
  AgentMemory _getMemory(String scopeId) {
    var memory = _registry.getMemory(scopeId);
    if (memory == null) {
      memory = AgentMemory();
      _registry.setMemory(scopeId, memory);
    }
    return memory;
  }

  /// 从安全存储加载 sudo 密码并注入到指定 engine
  /// R3: 传入 engine 实例避免 tab 切换后写到错误的 engine
  void _loadSudoPasswordForHost(
      String scopeId, String hostId, AgentEngine engine) {
    Future.microtask(() async {
      try {
        final sudoPassword = await CredentialsStore.get(
          hostId: hostId,
          type: 'sudoPassword',
        );
        if (mounted && identical(_registry.getEngine(scopeId), engine)) {
          engine.setSudoPassword(sudoPassword);
        }
      } catch (e) {
        debugPrint('[AgentNotifier] 加载 sudo 密码失败 (hostId=$hostId): $e');
      }
    });
  }

  /// 切换到指定 tab。
  ///
  /// 状态按 **tabId（scope）** 隔离，而不是 hostId。这样同一服务器打开两个
  /// tab 时，第二个 tab 不会加载第一个 tab 正在执行的 Agent，也不会被共享
  /// 引擎的 isRunning 拦住。
  ///
  /// 保留原有安全边界：切换到**另一台服务器**时取消当前任务，避免用户在
  /// 没看的机器上继续自动执行；同一服务器的另一个 tab 则允许并行运行。
  void switchTab(String tabId, {String? hostId}) {
    final scopeId = tabId.isNotEmpty ? tabId : (hostId ?? 'local');
    final targetHost = hostId ?? 'local';
    final oldScopeId = _registry.activeScopeId;

    // R3: 离开当前 tab 时，只有切换到不同服务器才取消任务。
    // 同 host 多 tab 是本次要支持的核心场景：旧 tab 的 Agent 继续跑，
    // 它的回调仍绑定在旧 scope 上，写 registry 缓存而不是新 tab 的 state。
    if (oldScopeId != null && oldScopeId != scopeId) {
      final oldHost =
          _registry.getHostId(oldScopeId) ?? state.hostId ?? targetHost;
      if (oldHost != targetHost) {
        // 离开一台服务器时，取消该服务器上**所有** tab 的任务，而不是只取消
        // 当前 tab。同 host 多 tab 允许并行，但用户已经切到另一台机器后，
        // 继续在旧机器上自动执行会变成“背着他动手”（AGENTS.md R3）。
        final scopesToCancel = _registry.scopesForHost(oldHost).toSet()
          ..add(oldScopeId);
        for (final scope in scopesToCancel) {
          final oldEngine = _registry.getEngine(scope) ??
              (scope == oldScopeId ? _engine : null);
          if (_isEngineBusy(oldEngine)) {
            final engine = oldEngine!;
            // R2: 先 flush 流式内容到 content，再清空回调
            // 否则清空回调后 cancelTask 中的 onCompleted 是 null，不会触发 _flushStreamingToContent，
            // _reducer.reset 会直接丢弃 streamingContent，导致切走 tab 时正在流式输出的内容丢失
            _flushStreamingToContent(scope);
            // R2: 先清空回调再 cancel，避免 cancelTask 触发的 onTaskUpdated/onEvent 写到新 tab state
            _clearEngineCallbacks(engine);
            engine.cancelTask();
            // 回调已清空，cancelTask 不会再通知 UI；这里主动把该 tab 状态收尾
            _applyCancelledState(scope, engine);
          }
          final compactConvId = _stateForScope(scope)?.conversationId;
          if (compactConvId != null) {
            _invalidateCompactForConversation(compactConvId);
          } else {
            _compactTokens.remove(scope);
          }
          _reducer.cancelTimer(scope);
          _reducer.reset(scope);
        }
      }
    }

    // 保存当前 tab 状态
    _registry.saveActiveState(state);

    _registry.setScopeHost(scopeId, targetHost);
    _registry.setActive(scopeId);
    _engineScopeId = scopeId;
    // 同步日志路由的 hostId，避免多 host 串台
    agentLogger.currentHostId = targetHost;

    // 加载目标 tab 状态：先从内存缓存读，再从持久化恢复
    if (_registry.hasState(scopeId)) {
      state = _registry.getState(scopeId)!;
      _engine = _registry.getEngine(scopeId);
      _executor = _registry.getScopeExecutor(scopeId);
      _modelConfig = _registry.getModelConfig(scopeId) ?? _modelConfig;
      // R2: 切走时清空了旧 engine 的回调，切回来必须重新绑定
      // 否则 engine 收到事件后无法通知 UI，导致任务运行但 UI 不更新
      if (_engine != null) {
        _setupEngineCallbacks(scopeId, _engine!);
      } else if (_modelConfig != null) {
        _reinitEngineForScope(scopeId);
      }
    } else {
      // 新 tab 一律开新会话：同一个服务器开多个 tab 时，Agent 区域必须像
      // 独立 iframe 一样互不影响。只在“同 host 已有任务在跑”时开新会话
      // 会让另一个 tab 意外继承正在进行的对话/消息。
      _restoreFromPersistence(scopeId, targetHost, startFresh: true);
      _engine = null;
      _executor = null;
      // 恢复该 host 的模型配置，或保留当前全局配置
      _modelConfig =
          _registry.getModelConfigForHost(targetHost) ?? _modelConfig;
      _reinitEngineForScope(scopeId);
    }

    // R3: 编排模式状态同步 — 确保 engine 的编排开关与 state.isOrchestratorMode 一致
    // 防止 engine 被重新初始化后编排标志丢失，但 state 仍为 true 的不一致情况
    _syncEngineFlags();
  }

  /// 同 host 是否已有 Agent 在另一 tab 中执行。
  /// 活跃 tab 的状态已由 [switchTab] 在调用前保存进 registry，因此这里能
  /// 同时覆盖活跃与非活跃 tab。
  bool _hasRunningAgentForHost(String hostId) {
    for (final scopeId in _registry.scopesForHost(hostId)) {
      if (_isScopeBusy(scopeId)) return true;
    }
    return false;
  }

  /// 暂停中的任务也算“占着会话”：恢复后会继续写同一个会话，不能让
  /// 另一个 tab 在这期间拿同一会话跑新任务。
  bool _isEngineBusy(AgentEngine? engine) =>
      engine != null && (engine.isRunning || engine.isPaused);

  /// WP3：scope 是否占着会话（运行中 / 暂停中 / 等待确认 / 仍在启动窗口）。
  /// 会重置会话或重建状态的入口统一走这里，不得再只判断 isRunning（漏 paused）。
  bool _isScopeBusy(String scopeId) {
    final engine = _registry.getEngine(scopeId) ??
        (_registry.activeScopeId == scopeId ? _engine : null);
    return _startingScopes.contains(scopeId) ||
        _isEngineBusy(engine) ||
        _isStateBusy(_stateForScope(scopeId));
  }

  bool _isStateBusy(AgentState? state) =>
      state != null &&
      (state.isRunning ||
          state.status == AgentStatus.waitingConfirm ||
          state.status == AgentStatus.paused);

  /// R2/R3: 统一清空引擎回调，供切 tab / 移除 tab / dispose 使用
  ///
  /// 必须覆盖 [_setupEngineCallbacks] 注册的全部回调。遗漏任何一项都会让
  /// 被废弃的引擎继续持有指向页面/scope 的闭包，轻则内存泄漏，重则在切 tab
  /// 后仍有回调写回旧 scope（R3 串台）。
  void _clearEngineCallbacks(AgentEngine engine) {
    engine.onMessage = null;
    engine.onThinking = null;
    engine.onReasoning = null;
    engine.onStreamDiscarded = null;
    engine.onEvent = null;
    engine.onCommandGenerated = null;
    engine.onCommandExecuted = null;
    engine.onError = null;
    engine.onTaskUpdated = null;
    engine.onCompleted = null;
    engine.onHostMemoryCandidates = null;
    // 三个交互透传回调：清空后废弃引擎不再持有页面处理器闭包
    engine.onSecretRequest = null;
    engine.onInteractiveInputRequest = null;
    engine.onLocalDirRequest = null;
  }

  /// 回调已清空后再 cancel 的兜底收尾：不依赖 engine 回调，直接把该 tab
  /// 的状态置为 cancelled 并结束流式光标，避免切回来看到“仍在运行”。
  bool _applyCancelledState(
    String scopeId,
    AgentEngine engine, {
    String? conversationId,
  }) {
    final current = _stateForScope(scopeId);
    if (current == null ||
        (conversationId != null && current.conversationId != conversationId)) {
      return false;
    }
    var updatedAssistant = false;
    _updateScopeState(scopeId, (s) {
      final items = [...s.chatItems];
      if (items.isNotEmpty && items.last.role == 'assistant') {
        final lastItem = items.last;
        final newContent = ConversationService.capAssistantContent(
            lastItem.content.isEmpty
                ? L10n.str.taskCancelled
                : lastItem.content);
        items[items.length - 1] = lastItem.copyWith(
          content: newContent,
          streamingContent: '',
          isStreaming: false,
        );
        updatedAssistant = true;
        if (lastItem.content != newContent) {
          _persistAssistantCompletion(scopeId, newContent,
              events: lastItem.events);
        }
      }
      return s.copyWith(
        status: _uiTerminationGuard.resolveUiStatus(AgentStatus.cancelled),
        currentTask: engine.currentTask,
        chatItems: items,
        clearPendingConfirm: true,
        clearPendingOptions: true,
        clearError: true,
      );
    });
    return updatedAssistant;
  }

  /// startTask 的落盘/系统信息窗口里取消：先确保本轮 assistant 占位有取消
  /// 正文，再等写链排空。scope 已被关闭时退化为按原 convId 定点写回，避免
  /// 磁盘留下空白 assistant。
  Future<void> _cancelStartupTurn(
    String scopeId,
    AgentEngine engine, {
    required String hostId,
    required String conversationId,
  }) async {
    final handled =
        _applyCancelledState(scopeId, engine, conversationId: conversationId);
    if (handled) {
      await _persistDrainFutures[conversationId];
      return;
    }
    try {
      await _convService.updateLastAssistantContent(
        hostId,
        L10n.str.taskCancelled,
        conversationId: conversationId,
      );
    } catch (e) {
      agentLogger.error('AgentNotifier',
          '取消占位保存失败 (hostId=$hostId, conv=$conversationId): $e');
      _updateScopeState(
          scopeId,
          (s) => s.conversationId == conversationId
              ? s.copyWith(error: '${L10n.str.messageSaveFailed}: $e')
              : s);
    }
  }

  /// 把编排 / 执行权限 / 联网搜索这些引擎级开关同步到当前 engine。
  ///
  /// 切会话、新建会话、创建 engine 后都要调用：`state` 是唯一真相，
  /// engine 只是它的执行侧镜像。
  void _syncEngineFlags() {
    if (_engine == null) return;
    if (state.isOrchestratorMode && !_engine!.isOrchestratorMode) {
      _engine!.enableOrchestrator(_registry);
    } else if (!state.isOrchestratorMode && _engine!.isOrchestratorMode) {
      _engine!.disableOrchestrator();
    }
    // 同步执行权限档位
    _engine!.setPermissionMode(state.permissionMode);
    // 同步联网搜索会话级开关
    _engine!.setWebSearchEnabled(state.isWebSearchEnabled);
  }

  /// 从持久化恢复会话到内存状态。
  ///
  /// [startFresh] 为 true 时不加载 host 的 active 会话，直接得到一个空白
  /// 会话（conversationId 为 null，首次发任务时才创建），用于同 host 已有
  /// Agent 正在执行的场景。
  void _restoreFromPersistence(
    String scopeId,
    String hostId, {
    required bool startFresh,
  }) {
    if (startFresh) {
      state = AgentState(
        hostId: hostId,
        maxSteps: state.maxSteps,
        aiTimeoutSeconds: state.aiTimeoutSeconds,
      );
      return;
    }

    final conv = _convService.getActiveSession(hostId);
    if (conv == null) {
      state = AgentState(
        hostId: hostId,
        maxSteps: state.maxSteps,
        aiTimeoutSeconds: state.aiTimeoutSeconds,
      );
      return;
    }
    debugPrint(
        '[AgentNotifier] _restoreFromPersistence: scope=$scopeId hostId=$hostId messages=${conv.messages.length}');
    for (final m in conv.messages) {
      debugPrint(
          '[AgentNotifier]   msg: role=${m.role} contentLength=${m.content.length} events=${m.events?.length}');
    }
    final items = _chatItemsFromConversation(conv);
    state = AgentState(
      hostId: hostId,
      conversationId: conv.id,
      chatItems: items,
      summary: conv.rollingSummary ?? conv.summary,
      maxSteps: state.maxSteps,
      aiTimeoutSeconds: state.aiTimeoutSeconds,
    );
  }

  /// 从持久化恢复引擎对话历史（切换会话 / 新建引擎时调用）
  /// 与压缩后同步共用 buildAiHistory：滚动摘要注入 + rolledUp 跳过 +
  /// 旧逐条 summary 回退（effectiveContent）
  void _restoreEngineHistory() {
    if (_engine == null) return;
    final convId = state.conversationId;
    _engine!.conversationId = convId;
    if (convId == null) {
      _engine!.clearHistory();
      return;
    }
    final conv = ConversationsDao.getCachedById(convId);
    if (conv == null) {
      _engine!.clearHistory();
      return;
    }
    _engine!.restoreHistory(conv.buildAiHistory());
  }

  /// 关闭 tab 时清除该 tab 自己的状态和记忆。
  ///
  /// [hostId] 仅为兼容旧调用保留；状态隔离键是 tabId。关闭同一服务器的
  /// 一个 tab 不能清掉另一个 tab 的 Agent 状态或执行器。
  void removeTab(String tabId, {String? hostId}) {
    final scopeId = tabId.isNotEmpty ? tabId : hostId;
    if (scopeId == null) return;
    // R2: 关 tab 时先把最后的 assistant 流式正文固化到 content 并落盘。
    // 必须在 removeScope（清理 conversationId）和 _reducer.reset（清空增量）
    // 之前做，否则这段正文会随 tab 一起丢失；也不能依赖 cancelTask 的
    // onCompleted，因为紧接着就会 _clearEngineCallbacks 把它清空。
    _flushStreamingToContent(scopeId);
    final engine = _registry.getEngine(scopeId);
    if (engine != null) {
      // L16 修复：先清空回调再 cancel，避免 cancelTask 触发的 onTaskUpdated 污染状态
      _clearEngineCallbacks(engine);
      engine.cancelTask();
      // R2: 清理工具资源（file_sync 的 watcher/timer/SFTP 等）
      engine.disposeTools();
    }
    _registry.removeScope(scopeId);
    _reducer.cancelTimer(scopeId);
    _reducer.reset(scopeId);
    _lastPersistedLen.remove(scopeId);
    _lastPersistedAt.remove(scopeId);
    _compactTokens.remove(scopeId);
    _startTaskTokens.remove(scopeId);
    _startingScopes.remove(scopeId);
    _startingConversations.removeWhere((_, owner) => owner == scopeId);
    // 如果移除的是当前活跃 tab，清空引用防止后续操作命中已 disposed 的引擎
    if (_engineScopeId == scopeId) {
      _engineScopeId = null;
      _engine = null;
      _executor = null;
    }
  }

  /// 为指定 tab（scope）重新初始化引擎（如果有模型配置）
  void _reinitEngineForScope(String scopeId) {
    final hostId = _registry.getHostId(scopeId) ?? state.hostId ?? 'local';
    if (_modelConfig == null) {
      _engine = null;
      return;
    }
    final memory = _getMemory(scopeId);
    final aiProvider = AIService.create(_modelConfig!);
    // P1-4: 加载 fallback 模型（如有配置）
    final fallback = _loadFallbackFor(_modelConfig!);
    if (kUseNodeAgent) {
      agentLogger.info('AgentNotifier', 'kUseNodeAgent ON: running Dart engine (Node Agent Core pending Phase 2)');
    }
    _engine = AgentEngine(
      aiProvider: aiProvider,
      modelConfig: _modelConfig!,
      memory: memory,
      maxSteps: state.maxSteps,
      aiResponseTimeout: Duration(seconds: state.aiTimeoutSeconds),
      hostId: hostId,
      fallbackProvider: fallback?.$1,
      fallbackConfig: fallback?.$2,
    );
    _engineScopeId = scopeId;
    _setupEngineCallbacks(scopeId, _engine!);
    _registry.setEngine(scopeId, _engine!);
    _registry.setModelConfig(scopeId, _modelConfig);
    // 从持久化恢复引擎对话历史和摘要
    _restoreEngineHistory();
    // 从安全存储加载 sudo 密码注入到 engine
    _loadSudoPasswordForHost(scopeId, hostId, _engine!);
  }

  /// 加载 fallback AIProvider 和 AIModelConfig
  /// 根据 modelConfig.fallbackModelId 在新端点/模型目录中查找并创建 provider
  /// 返回 null 表示无 fallback 或 fallback 模型不存在
  (AIProvider, AIModelConfig)? _loadFallbackFor(AIModelConfig config) {
    final fallbackId = config.fallbackModelId;
    if (fallbackId == null || fallbackId.isEmpty) return null;
    try {
      final fallbackConfig = AIModelSelectionService.buildConfig(
          AIEndpointsDao.cached, fallbackId);
      if (fallbackConfig == null) {
        debugPrint('[AgentNotifier] fallback 模型不存在: $fallbackId');
        return null;
      }
      final provider = AIService.create(fallbackConfig);
      return (provider, fallbackConfig);
    } catch (e) {
      debugPrint('[AgentNotifier] 加载 fallback 模型失败: $e');
      return null;
    }
  }

  /// 当前活跃 host 实际使用的模型配置（选择器显示用，避免切 tab 后显示全局值）
  AIModelConfig? get modelConfig => _modelConfig;

  @visibleForTesting
  AgentHostRegistry get registryForTesting => _registry;

  /// WP3：UI 终态经 resolveUiStatus 收口的决策次数（诊断/测试）。
  @visibleForTesting
  int get uiTerminalStatusDecisionsForTesting => _uiTerminationGuard.uiStatusCount;

  @visibleForTesting
  bool hasRunningAgentForHostForTesting(String hostId) =>
      _hasRunningAgentForHost(hostId);

  @visibleForTesting
  void beginStartupForTesting(String scopeId) => _startingScopes.add(scopeId);

  @visibleForTesting
  void endStartupForTesting(String scopeId) {
    _startingScopes.remove(scopeId);
    _cancelRequestedScopes.remove(scopeId);
  }

  @visibleForTesting
  bool isStartupCancelRequestedForTesting(String scopeId) =>
      _cancelRequestedScopes.contains(scopeId);

  /// tab-aware 状态更新：如果回调所属 tab 是当前活跃 tab，更新 state；
  /// 否则只更新注册表中的缓存，避免跨 tab 污染
  void _updateScopeState(
      String scopeId, AgentState Function(AgentState) updater) {
    if (_registry.isActive(scopeId)) {
      state = updater(state);
    } else {
      _registry.updateState(scopeId, updater);
    }
  }

  AgentState? _stateForScope(String scopeId) =>
      _registry.isActive(scopeId) ? state : _registry.getState(scopeId);

  /// 恢复/刷新 UI 时也收敛 assistant 正文，旧数据库中的超长消息不会在界面
  /// 上绕过总上限；events 与命令元数据保持原样。
  List<ChatItem> _chatItemsFromConversation(Conversation conv) {
    return conv.messages.where((m) => m.role != 'system').map((m) {
      final item = ChatItem.fromConvMessage(m);
      return m.isAssistant
          ? item.copyWith(
              content: ConversationService.capAssistantContent(m.content))
          : item;
    }).toList();
  }

  /// 初始化 Agent。
  ///
  /// 页面首次初始化时可能还没有活跃 tab；此时只保存模型配置，等
  /// [switchTab] 建立 scope 后再创建该 tab 自己的引擎。
  void init({
    required AIModelConfig modelConfig,
    required AIProvider aiProvider,
  }) {
    final scopeId = _registry.activeScopeId;
    // 模型/思考档位切换最终都会走 init（重建引擎）。运行中重建等于取消任务，
    // 这里做最后一道防线：UI 守卫漏掉时也绝不打断正在执行/暂停/等待确认的任务。
    if (scopeId != null && isRunningFor(scopeId)) {
      agentLogger.warn('AgentNotifier', 'Agent 任务进行中，拒绝重建引擎');
      return;
    }
    _modelConfig = modelConfig;
    if (scopeId == null) return;
    final hostId = _registry.getHostId(scopeId) ?? state.hostId ?? 'local';
    final memory = _getMemory(scopeId);

    // 若旧引擎存在（如切换 AI 模型时），先安全清理：flush 流式 → 清空回调 → cancelTask → disposeTools
    // 防止旧引擎的回调继续写当前 tab 的 state，造成双引擎并发污染
    if (_engine != null) {
      // R2: 先 flush 流式内容到 content，再清空回调
      // 否则清空回调后 cancelTask 中的 onCompleted 是 null，不会触发 _flushStreamingToContent，
      // 新引擎的 onThinking 会 reset reducer，导致切换模型时正在流式输出的内容丢失
      _flushStreamingToContent(scopeId);
      _clearEngineCallbacks(_engine!);
      _engine!.cancelTask();
      _engine!.disposeTools();
    }

    if (kUseNodeAgent) {
      agentLogger.info('AgentNotifier', 'kUseNodeAgent ON: running Dart engine (Node Agent Core pending Phase 2)');
    }
    _engine = AgentEngine(
      aiProvider: aiProvider,
      modelConfig: modelConfig,
      memory: memory,
      maxSteps: state.maxSteps,
      aiResponseTimeout: Duration(seconds: state.aiTimeoutSeconds),
      hostId: hostId,
      fallbackProvider: _loadFallbackFor(modelConfig)?.$1,
      fallbackConfig: _loadFallbackFor(modelConfig)?.$2,
    );

    _engineScopeId = scopeId;
    _setupEngineCallbacks(scopeId, _engine!);

    // 保存到当前 tab
    _registry.setEngine(scopeId, _engine!);
    _registry.setModelConfig(scopeId, _modelConfig);

    // 恢复引擎对话历史（切换模型后 AI 仍能看到之前的对话上下文）
    _restoreEngineHistory();

    // 从安全存储加载 sudo 密码注入到 engine
    _loadSudoPasswordForHost(scopeId, hostId, _engine!);

    // 重建引擎后同步编排/只读/联网搜索开关，避免状态与引擎不一致
    _syncEngineFlags();
  }

  void _setupEngineCallbacks(String scopeId, AgentEngine engine) {
    _engineScopeId = scopeId;
    _mirrorGoal(scopeId);
    // 透传而不是捕获：页面可能在引擎创建之后才注册处理器（切 tab、重建 engine）
    engine.onSecretRequest =
        (title, message) async => secretRequestHandler?.call(title, message);
    // 透传交互输入桥：同 secretRequestHandler，页面可能晚于 engine 注册处理器
    engine.onInteractiveInputRequest =
        (prompt) async => interactiveInputRequestHandler?.call(prompt);
    // 透传本机目录授权：页面可能晚于 engine 注册处理器，不能在创建 engine 时捕获 null
    engine.onLocalDirRequest = (path, reason, mode) async {
      final handler = localDirRequestHandler;
      if (handler == null) return false;
      return handler(path, reason, mode);
    };
    engine.onThinking = (msg) {
      // 新一轮 AI 流式开始：先把上一轮的 streamingContent 累积到 content 并保存
      _flushStreamingToContent(scopeId);
      _reducer.reset(scopeId);
      _updateScopeState(scopeId, (s) {
        final items = [...s.chatItems];
        if (items.isNotEmpty && items.last.role == 'assistant') {
          items[items.length - 1] = items.last.copyWith(
            isStreaming: true,
            streamingContent: '',
          );
        }
        return s.copyWith(
          status: AgentStatus.thinking,
          chatItems: items,
          clearLiveReasoning: true,
        );
      });
    };

    // AI 流中途超时被丢弃重试：与 onThinking 相反，绝不能 flush —— 半截正文
    // （可能含写了一半的 heredoc）一旦并入 content 就永久留在回答里。直接丢弃。
    engine.onStreamDiscarded = () {
      _reducer.cancelTimer(scopeId);
      _reducer.reset(scopeId);
      _updateScopeState(scopeId, (s) {
        final items = [...s.chatItems];
        if (items.isNotEmpty && items.last.role == 'assistant') {
          items[items.length - 1] = items.last.copyWith(streamingContent: '');
        }
        return s.copyWith(chatItems: items);
      });
    };

    // 模型原生推理（reasoning_content）：只有网关返回该字段时才有值。
    // 空串表示"本步推理结束/清空"，避免上一轮的推理挂在界面上。
    engine.onReasoning = (text) {
      _updateScopeState(
        scopeId,
        (s) => text.isEmpty
            ? s.copyWith(clearLiveReasoning: true)
            : s.copyWith(liveReasoning: text),
      );
    };

    engine.onMessage = (msg) {
      _reducer.append(scopeId, msg);
      // 每 scope 独立节流 Timer，避免多 tab 互相阻塞
      _reducer.scheduleFlush(
        scopeId,
        const Duration(milliseconds: _agentStreamThrottleMs),
        (content) {
          _updateScopeState(scopeId, (s) {
            // 延迟复制：仅当确实要改尾项时才复制列表。条件不满足时复用
            // 原不可变列表（无原地修改，安全），省去每 tick 的 O(n) 拷贝。
            var items = s.chatItems;
            if (items.isNotEmpty && items.last.role == 'assistant') {
              final lastItem = items.last;
              // 保持原有设计：streamingContent 存放当前轮增量，content 存放已固化的内容
              // UI 渲染时优先显示 streamingContent（流式效果），content 作为兜底
              items = [...items];
              items[items.length - 1] = lastItem.copyWith(
                streamingContent: content,
                isStreaming: true,
              );
              // 周期性持久化：将 content + streamingContent 合并写入磁盘
              // 防止 app 异常退出时丢失全部流式内容（events 由 onCompleted 时统一回写）
              // 仅需长度判断时先用算术算，命中门槛（约 1/8 的 tick）才真正拼接，
              // 避免每 120ms 都复制一遍可能长达数十 KB 的整串。
              final lastLen = _lastPersistedLen[scopeId] ?? 0;
              final lastAt = _lastPersistedAt[scopeId];
              final now = DateTime.now();
              if (lastItem.content.length + content.length - lastLen > 2000 &&
                  (lastAt == null ||
                      now.difference(lastAt).inMilliseconds >= 1500)) {
                final fullContent = ConversationService.capAssistantContent(
                    lastItem.content + content);
                _lastPersistedLen[scopeId] = fullContent.length;
                _persistAssistantCompletion(scopeId, fullContent,
                    events: lastItem.events);
              }
            }
            return s.copyWith(chatItems: items);
          });
        },
      );
    };

    /// 结构化事件回调：追加事件（不清空 streamingContent，避免流式过程中闪烁）
    engine.onEvent = (event) {
      // R3: 必须从正确的 tab 状态读取数据，不能直接用 state（活跃 tab）
      // 否则非活跃 tab 的事件会被持久化到错误的会话
      AgentState? scopeState;
      _updateScopeState(scopeId, (s) {
        scopeState = s; // 捕获更新前的 tab 状态引用
        if (s.chatItems.isEmpty || s.chatItems.last.role != 'assistant') {
          return s;
        }
        final lastItem = s.chatItems.last;
        final events = [...lastItem.events, event];
        final items = [...s.chatItems];
        items[items.length - 1] = lastItem.copyWith(
          events: events,
          isStreaming: s.isRunning,
        );
        scopeState = s.copyWith(chatItems: items); // 捕获更新后的状态
        return scopeState!;
      });
      // 命令/结果/操作单报告即时持久化：使用 scopeState（正确 tab 的状态）而非 state（活跃 tab）
      // report 必须即时落盘：取消且无累积文本时不会触发 onCompleted，否则报告会丢
      if (event.type == AgentEventType.command ||
          event.type == AgentEventType.result ||
          event.type == AgentEventType.report ||
          event.type == AgentEventType.plan) {
        final items = scopeState?.chatItems ?? state.chatItems;
        if (items.isNotEmpty && items.last.role == 'assistant') {
          _persistAssistantCompletion(scopeId, items.last.content,
              events: items.last.events);
        }
      }
      // 目标模式：finish 事件是任务终局唯一可靠的信号（设计 §5-V1），
      // 放在状态更新之后，确保读到的 currentTask 就是刚结束的那个任务
      if (event.type == AgentEventType.finish) {
        _onGoalTaskFinished(scopeId, engine, event);
      }
    };

    engine.onCommandGenerated = (cmd) {
      _updateScopeState(
          scopeId, (s) => s.copyWith(status: AgentStatus.executing));
    };

    engine.onCommandExecuted = (result) {
      // 命令执行完，结果已通过 onEvent(AgentEvent.result) 发出
      // 此时结果已发给 AI，AI 开始思考下一步，状态改为 thinking
      _updateScopeState(
          scopeId, (s) => s.copyWith(status: AgentStatus.thinking));
    };

    engine.onError = (error) {
      // 出错时也保存当前内容
      _flushStreamingToContent(scopeId);
      _updateScopeState(scopeId, (s) {
        // AI 调用失败时 assistant 消息可能为空（无流式内容）
        // 用错误信息填充并持久化，确保引擎重建恢复时 AI 能看到上下文
        final items = [...s.chatItems];
        if (items.isNotEmpty &&
            items.last.role == 'assistant' &&
            items.last.content.isEmpty) {
          final errorMsg = '⚠️ $error';
          final lastItem = items.last;
          items[items.length - 1] = lastItem.copyWith(
            content: errorMsg,
            streamingContent: '',
            isStreaming: false,
          );
          // 空正文替换必须保留 events/command 等元数据，否则失败前的命令与
          // 结果证据会从 UI 和持久化历史中一起消失。
          _persistAssistantCompletion(scopeId, errorMsg,
              events: lastItem.events);
          return s.copyWith(chatItems: items, error: error);
        }
        return s.copyWith(error: error);
      });
    };

    engine.onTaskUpdated = (task) {
      // 任务进入终态时清除 error：让之前因 isRunning 拒绝等设置的 error 不残留
      final isTerminal = task.status == AgentStatus.completed ||
          task.status == AgentStatus.failed ||
          task.status == AgentStatus.cancelled;
      _updateScopeState(
          scopeId,
          (s) => s.copyWith(
                currentTask: task,
                status: isTerminal
                    ? _uiTerminationGuard.resolveUiStatus(task.status)
                    : task.status,
                pendingConfirmCommand: engine.pendingConfirmCommand,
                pendingChangePlan: engine.pendingChangePlan,
                clearPendingChangePlan: engine.pendingChangePlan == null,
                pendingOptions: engine.pendingOptions.isNotEmpty
                    ? engine.pendingOptions
                    : null,
                clearPendingOptions: engine.pendingOptions.isEmpty,
                clearError: isTerminal,
              ));
    };

    engine.onCompleted = (_) {
      // 任务完成：累积最后一轮内容并保存
      _flushStreamingToContent(scopeId);
      _updateScopeState(scopeId, (s) {
        final items = [...s.chatItems];
        if (items.isNotEmpty && items.last.role == 'assistant') {
          final lastItem = items.last;
          items[items.length - 1] = lastItem.copyWith(
            content: lastItem.content,
            streamingContent: '',
            isStreaming: false,
          );
          // 最后再保存一次（确保 finish 等事件也被持久化）
          _persistAssistantCompletion(scopeId, lastItem.content,
              events: lastItem.events);
        }
        return s.copyWith(chatItems: items);
      });
      // 首轮结束后用 AI 起个有信息量的标题（幂等：titleSource 非 auto 即跳过）。
      // R5 白名单门控：只在任务**正常完成**时命名。onCompleted 是所有终态的
      // 共同收口（取消、步数耗尽、失败都会 flush），而这两类首轮不该命名：
      // 一是白烧一次 LLM 调用，二是失败/取消首轮的正文可能是 '⚠️ 错误' 或空串
      // （onError 会把错误文本写进首条 assistant 消息），据其命名只会得到
      // 无意义标题。Guard 在 flush 之前已同步 writeStatus，
      // 故此处 engine.currentTask?.status 就是本次任务的终态。
      if (engine.currentTask?.status == AgentStatus.completed) {
        _maybeGenerateTitle(scopeId);
      }
    };

    // 主机记忆自动抽取：任务成功后，引擎从变更台账抽出候选批次。
    // 这里只把它塞进本 scope 的 state，由 UI 渲染可勾选卡片；**不**自动落库。
    // R3：批次自带 hostId/scopId 归属（在引擎侧已冻结），此处不回退 activeHost。
    engine.onHostMemoryCandidates = (batch) {
      if (batch.isEmpty) return;
      _updateScopeState(
        scopeId,
        (s) => s.copyWith(pendingMemoryCandidates: batch),
      );
    };
  }

  /// 用户在记忆候选卡片上确认后调用：把选中的候选落库。
  ///
  /// 返回写入条数与被校验拦下的原因（卡片据此提示用户）。批次归属
  /// （hostId/group/taskId/conversationId）在抽取时已冻结，这里原样
  /// 使用，不读 activeHost（R3）。[shareToGroup] 是卡片上的批次级显式
  /// 开关：默认 false → host 作用域；只有用户主动打开且主机在分组里，
  /// extractor 才写 group 作用域。
  Future<HostMemoryCommitResult> commitMemoryCandidates(
    String scopeId,
    HostMemoryCandidateBatch batch,
    List<HostMemoryCandidate> selected, {
    bool shareToGroup = false,
  }) async {
    final dropped = <String>[];
    final written = await HostMemoryExtractor.commit(
      selected: selected,
      hostId: batch.hostId,
      group: batch.group,
      taskId: batch.taskId,
      conversationId: batch.conversationId,
      shareToGroup: shareToGroup,
      onDropped: dropped.addAll,
    );
    _updateScopeState(scopeId, (s) => s.copyWith(
          clearPendingMemoryCandidates: true,
        ));
    return HostMemoryCommitResult(written: written, droppedReasons: dropped);
  }

  /// 用户忽略候选卡片。
  void dismissMemoryCandidates(String scopeId) {
    _updateScopeState(scopeId, (s) => s.copyWith(
          clearPendingMemoryCandidates: true,
        ));
  }

  /// 将当前流式内容累积到 content 中，并持久化保存
  void _flushStreamingToContent(String scopeId) {
    final streamingContent = _reducer.getContent(scopeId);
    if (streamingContent == null || streamingContent.isEmpty) return;

    _updateScopeState(scopeId, (s) {
      final items = [...s.chatItems];
      if (items.isEmpty || items.last.role != 'assistant') return s;
      final lastItem = items.last;
      final newContent = ConversationService.capAssistantContent(
          lastItem.content + streamingContent);
      // isStreaming 必须置 false：流式已结束，UI 停止显示"运行中"光标和停止按钮
      // 之前遗漏此字段导致 cancel() 后 UI 仍显示 streaming 状态
      items[items.length - 1] = lastItem.copyWith(
        content: newContent,
        streamingContent: '',
        isStreaming: false,
      );
      // 持久化保存（含 events），并更新已持久化长度
      _lastPersistedLen[scopeId] = newContent.length;
      _persistAssistantCompletion(scopeId, newContent, events: lastItem.events);
      return s.copyWith(chatItems: items);
    });

    _reducer.cancelTimer(scopeId);
    _reducer.reset(scopeId);
  }

  /// 持久化 assistant 完整响应（流式结束后回写）。
  ///
  /// 同一会话只保留最新快照：流式/事件密集时多个写请求会合并成一次落盘，
  /// 避免每个中间态都把整个会话 `jsonEncode` 一遍。写入仍按会话串行，
  /// 防止后写覆盖前写。
  ///
  /// 必须按任务所属会话 id 写入，而不是 host 的 active 会话：同一服务器
  /// 两个 tab 并行时，另一个 tab 新建会话会改变 active 会话。
  Future<void> _persistAssistantCompletion(
    String scopeId,
    String content, {
    List<AgentEvent>? events,
  }) async {
    final convId = _registry.isActive(scopeId)
        ? state.conversationId
        : _registry.getState(scopeId)?.conversationId;
    if (convId == null) {
      agentLogger.warn('Persist', '跳过 assistant 持久化：scope=$scopeId 尚无会话 id');
      return;
    }
    final hostId = _registry.getHostId(scopeId) ??
        _registry.getState(scopeId)?.hostId ??
        'local';
    final boundedContent = ConversationService.capAssistantContent(content);

    _lastPersistedAt[scopeId] = DateTime.now();
    _pendingPersist[convId] = (
      hostId: hostId,
      content: boundedContent,
      events: events,
    );
    // 已有写入在跑：更新完待写快照即可，当前 drain 循环会取到最新值。
    // 返回 drain 的 Future：await 本方法的调用方（如 steer）能等到
    // 包括本次快照在内的所有待写内容真正落盘。
    final active = _persistDrainFutures[convId];
    if (active != null) return active;

    final drain = _drainPendingPersist(scopeId, convId);
    _persistDrainFutures[convId] = drain;
    return drain;
  }

  /// 按会话串行落盘待写快照，直到队列排空。
  /// 错误在循环内捕获并暴露到 UI（R8），drain 本身不会向调用方抛异常。
  Future<void> _drainPendingPersist(String scopeId, String convId) async {
    _persistingConversations.add(convId);
    try {
      while (true) {
        final pending = _pendingPersist.remove(convId);
        if (pending == null) break;
        try {
          await _convService.updateLastAssistantContent(
            pending.hostId,
            pending.content,
            events: pending.events,
            conversationId: convId,
          );
        } catch (e) {
          // R8: 持久化失败不可静默吞掉，需暴露到 UI 让用户感知数据丢失风险
          agentLogger.error('Persist',
              '持久化 assistant 内容失败 (scope=$scopeId, conv=$convId): $e');
          _updateScopeState(
              scopeId,
              (s) => s.copyWith(
                    error: '会话保存失败，重启后此条消息可能丢失: $e',
                  ));
        }
      }
    } finally {
      _persistingConversations.remove(convId);
      _persistDrainFutures.remove(convId);
    }
  }

  /// 设置命令执行器（SSH 或本地 PTY，仅首次连接时收集系统信息）。
  ///
  /// [hostId] 是服务器 id；[tabId] 是该连接所属 tab 的 id。状态按 tab 隔离，
  /// 同一服务器的两个 tab 各自拥有自己的 executor，互不覆盖。
  ///
  /// 调用方必须显式传 `tab.id` 与 `tab.hostId`（AGENTS.md R3），不能拿
  /// 当前活跃 tab 顶替——后台重连时活跃 tab 可能是另一个连接。
  void setExecutor(
    CommandExecutor? executor, {
    required String hostId,
    String? tabId,
  }) {
    final scopeId = tabId ?? _registry.activeScopeId;
    if (scopeId != null) {
      _registry.setScopeExecutor(scopeId, executor);
      // 供多机编排按 host 解析 executor；活跃 tab 会优先命中
      _registry.setExecutor(hostId, executor);
    } else {
      // 还没有 tab（页面初始化阶段）时保留旧的 host 级注册
      _registry.setExecutor(hostId, executor);
    }

    final isActiveScope = scopeId != null && _registry.isActive(scopeId);
    final engine = scopeId == null ? null : _registry.getEngine(scopeId);
    if (isActiveScope) _executor = executor;

    if (executor != null && engine != null) {
      // enableOrchestratorMode 在引擎未建立时会写一条「请先初始化 Agent」到本
      // scope 的 error；横幅没有超时机制，重连后一直挂着就是假告警。executor +
      // engine 都到位即说明该前提已满足，按 scope 清掉（R3：读本 scope 的 state，
      // 不是活跃 tab 的）。
      if (scopeId != null &&
          _stateForScope(scopeId)?.error == L10n.str.agentNotInitialized) {
        _updateScopeState(scopeId, (s) => s.copyWith(clearError: true));
      }
      // 同步刷新 engine 的 executor 引用：解决 sudo reboot 后用户重连 SSH
      // 创建新 SSHService 实例，但 ReAct 循环仍持有旧引用导致连续失败的问题。
      engine.setExecutor(executor);
      // 新 executor/重连必须刷新系统信息，不能永久复用连接建立时的旧 future。
      // 同一 scope 的刷新串行化，确保慢的旧探测不会在新探测之后写回陈旧信息。
      final previous =
          scopeId == null ? null : _registry.getSysInfoFuture(scopeId);
      final refreshed = previous == null
          ? engine.collectSystemInfo(executor)
          : previous.catchError((Object _) {}).then((_) {
              // 旧探测结束后引擎可能已因切模型/重建被替换；只允许当前引擎
              // 接收这次刷新，不能把系统信息写回已废弃的 engine。
              if (scopeId == null ||
                  !identical(_registry.getEngine(scopeId), engine)) {
                return Future<void>.value();
              }
              return engine.collectSystemInfo(executor);
            });
      final future = refreshed.catchError((Object e) {
        agentLogger.warn(
            'AgentNotifier', '刷新系统信息失败 (hostId=$hostId, scope=$scopeId): $e');
      });
      if (scopeId != null) {
        _registry.setSysInfoFuture(scopeId, future);
      }
      // 连接建立后（重新）加载 sudo 密码，覆盖 host 配置变更后的场景。
      // 同样以注册表中的当前引擎为准，避免注入已废弃实例。
      if (scopeId != null && identical(_registry.getEngine(scopeId), engine)) {
        _loadSudoPasswordForHost(scopeId, hostId, engine);
      }
    }
  }

  /// 连接自愈成功后通知对应 scope 的引擎：放宽连续失败预算，并登记一条
  /// "新会话状态已丢失"提示。由 TerminalNotifier 在重连收尾时调用。
  ///
  /// 按 tabId 定位引擎而不是用活跃引擎——后台 tab 重连时活跃 tab
  /// 可能是另一台机器（AGENTS.md R3）。
  void noteConnectionRestored(String tabId) {
    _registry.getEngine(tabId)?.noteConnectionRestored();
  }

  /// 指定 tab 是否正在执行 Agent 任务。
  /// 关闭后台 tab 时不能只看活跃 tab 的 state，否则会静默取消另一个 tab 的任务。
  bool isRunningFor(String tabId) {
    return _isScopeBusy(tabId);
  }

  /// 设置最大步骤数（对所有 host 的引擎立即生效，与超时设置语义一致）
  void setMaxSteps(int steps) {
    state = state.copyWith(maxSteps: steps);
    for (final engine in _registry.engines) {
      engine.maxSteps = steps;
    }
    for (final scopeId in _registry.scopeIds) {
      _registry.updateState(scopeId, (s) => s.copyWith(maxSteps: steps));
    }
    _engine?.maxSteps = steps;
    SettingsDao.set('agentMaxSteps', steps).catchError((e) {
      debugPrint('[AgentNotifier] 保存 maxSteps 失败: $e');
    });
  }

  /// 设置 AI 流式响应超时（秒），立即对所有 host 的引擎生效
  void setAiTimeoutSeconds(int seconds) {
    final clamped = seconds.clamp(
        kMinAiResponseTimeoutSeconds, kMaxAiResponseTimeoutSeconds);
    state = state.copyWith(aiTimeoutSeconds: clamped);
    final timeout = Duration(seconds: clamped);
    for (final engine in _registry.engines) {
      engine.aiResponseTimeout = timeout;
    }
    for (final scopeId in _registry.scopeIds) {
      _registry.updateState(
          scopeId, (s) => s.copyWith(aiTimeoutSeconds: clamped));
    }
    _engine?.aiResponseTimeout = timeout;
    SettingsDao.set('agentAiTimeoutSeconds', clamped).catchError((e) {
      debugPrint('[AgentNotifier] 保存 aiTimeoutSeconds 失败: $e');
    });
  }

  /// 加载设置
  void loadSettings() {
    try {
      final saved = SettingsDao.getCached('agentMaxSteps');
      if (saved != null) {
        final steps = (saved is int) ? saved : (saved as num).toInt();
        state = state.copyWith(maxSteps: steps);
        for (final engine in _registry.engines) {
          engine.maxSteps = steps;
        }
        _engine?.maxSteps = steps;
      }
      final savedTimeout = SettingsDao.getCached('agentAiTimeoutSeconds');
      if (savedTimeout != null) {
        final seconds = ((savedTimeout is int)
                ? savedTimeout
                : (savedTimeout as num).toInt())
            .clamp(kMinAiResponseTimeoutSeconds, kMaxAiResponseTimeoutSeconds);
        state = state.copyWith(aiTimeoutSeconds: seconds);
        final timeout = Duration(seconds: seconds);
        for (final engine in _registry.engines) {
          engine.aiResponseTimeout = timeout;
        }
        _engine?.aiResponseTimeout = timeout;
      }
    } catch (e) {
      debugPrint('[AgentNotifier] 加载设置失败: $e');
    }
  }

  /// 会话累计轮次：用户每次提问、目标每次续跑各 +1。
  ///
  /// 存 SettingsDao 的 KV（`agentRounds:<conversationId>`），不引新表也不改
  /// Conversation 结构。`set()` 先写内存缓存再落库，所以即使磁盘写失败，
  /// 本次运行内后续读数仍然正确；轮次只是展示信息，不该阻断任务启动。
  int _bumpConversationRound(String conversationId) {
    final key = 'agentRounds:$conversationId';
    final cached = SettingsDao.getCached(key);
    final int next;
    if (cached is int) {
      next = cached + 1;
    } else {
      // 升级前的老会话没有这个键：用已落盘的用户消息数回填。
      // 此刻当前这条提问已经 append，所以"用户消息数"就是本轮序号；
      // 不回填会让老会话的下一次提问突然从 1 开始。
      final conv = ConversationsDao.getCachedById(conversationId);
      final count = conv?.messages.where((m) => m.isUser).length ?? 0;
      next = count > 0 ? count : 1;
    }
    SettingsDao.set(key, next).catchError((Object e) {
      agentLogger.error('AgentNotifier', '轮次持久化失败($key): $e');
    });
    return next;
  }

  /// 开始任务
  /// [isGoalRound] 目标模式续跑轮（含 /goal 首轮）才置 true；
  /// 用户提问/普通指令保持 false，终局时不触发目标自动续跑。
  Future<void> startTask(String goal, {bool isGoalRound = false}) async {
    final scopeId = _registry.activeScopeId;
    if (scopeId == null) {
      state = state.copyWith(error: L10n.str.pleaseConfigAIModel);
      return;
    }

    // 防重复发送：小白用户可能快速点击多次发送按钮
    // 必须在持久化之前同步检查，否则会产生孤儿消息（用户消息重复但无 AI 回复）
    if (_isEngineBusy(_engine)) {
      state = state.copyWith(error: 'Agent 正在执行任务，请等待完成');
      return;
    }

    if (_engine == null) {
      if (_modelConfig != null) {
        _reinitEngineForScope(scopeId);
      }
      if (_engine == null) {
        state = state.copyWith(error: L10n.str.pleaseConfigAIModel);
        return;
      }
    }

    final engine = _engine!;
    // R3: executor 必须按 scopeId 解析（与 resume 一致），不能用活跃缓存
    // _executor —— 快速切 tab 时它可能仍指向上一个 tab 的连接。
    final executor = _registry.getScopeExecutor(scopeId) ?? _executor;
    // 检查终端连接：小白可能不知道 SSH 已断开，继续发任务会失败
    if (executor != null && !executor.isConnected) {
      state = state.copyWith(error: '终端未连接，请先连接终端');
      return;
    }

    // 输入校验：超长消息截断，防止小白粘贴 MB 级文本撑爆 AI 上下文
    if (goal.length > 10000) {
      goal = '${goal.substring(0, 10000)}\n\n${L10n.str.orchInputTruncated}';
    }

    final hostId = _registry.getHostId(scopeId) ?? state.hostId ?? 'local';
    _reducer.cancelTimer(scopeId);
    _reducer.reset(scopeId);
    // 确保日志路由到正确的 host（startTask 可能从非 UI 线程触发）
    agentLogger.currentHostId = hostId;

    // 防重复点击：engine.isRunning 要到下方才置位，这里先占住异步落盘窗口
    if (!_startingScopes.add(scopeId)) {
      state = state.copyWith(error: 'Agent 正在执行任务，请等待完成');
      return;
    }
    // 清掉上一次启动窗口遗留的取消请求，并为本次异步启动建立代际。
    _cancelRequestedScopes.remove(scopeId);
    final startToken = Object();
    _startTaskTokens[scopeId] = startToken;
    String? claimedConversation;
    try {
      // 会话冲突处理：同一服务器的另一个 tab 若正**执行**在同一会话上，
      // 必须为该 tab 新建会话，不能两个引擎同时写同一个会话。
      // 如果只是空闲 tab 也在看这个会话，可以继续使用；启动前先按磁盘
      // 最新内容刷新状态和引擎历史，避免拿着旧上下文接话。
      var convId = state.conversationId;
      final needsNewConversation =
          convId == null || _isConversationBusyInOtherScope(scopeId, convId);
      if (needsNewConversation) {
        try {
          final conv = _convService.createSession(hostId: hostId);
          convId = conv.id;
        } catch (e) {
          agentLogger.error('AgentNotifier', '创建会话失败: $e');
          _updateScopeState(
            scopeId,
            (s) => s.copyWith(error: '${L10n.str.messageSaveFailed}: $e'),
          );
          return;
        }
        engine.clearHistory();
        engine.conversationId = convId;
        _reducer.reset(scopeId);
        _lastPersistedLen[scopeId] = 0;
        // 新会话不复用旧会话的聊天记录；保留编排/只读/联网搜索等会话级开关
        final oldState =
            _registry.isActive(scopeId) ? state : _registry.getState(scopeId);
        _updateScopeState(
          scopeId,
          (s) => AgentState(
            hostId: hostId,
            conversationId: convId,
            maxSteps: (oldState ?? s).maxSteps,
            aiTimeoutSeconds: (oldState ?? s).aiTimeoutSeconds,
            isOrchestratorMode: s.isOrchestratorMode,
            permissionMode: s.permissionMode,
            isWebSearchEnabled: s.isWebSearchEnabled,
            goal: s.goal,
          ),
        );
        _syncEngineFlags();
      } else {
        engine.conversationId = convId;
        if (_isConversationUsedByOtherScope(scopeId, convId)) {
          _reloadScopeFromConversation(scopeId, convId);
          _syncEngineHistoryAfterCompact(scopeId, convId);
        }
      }

      // 同步占住会话：另一个 tab 在本次异步落盘窗口内不能抢同一个会话
      _startingConversations[convId] = scopeId;
      claimedConversation = convId;

      // 持久化用户消息 + assistant 占位（原子写入，消除两次 save 之间的崩溃窗口）。
      // appendMessagePair 在首个 await 前已同步追加内存对象；UI 必须同步拆分，
      // 否则用户在落盘窗口点停止时，磁盘有本轮消息而 UI 仍停在上一轮。
      final appendFuture = _convService.appendMessagePair(
        hostId,
        userContent: goal,
        assistantContent: '',
        conversationId: convId,
      );
      final userItem = ChatItem(role: 'user', content: goal);
      final assistantItem =
          ChatItem(role: 'assistant', content: '', isStreaming: true);
      _updateScopeState(
        scopeId,
        (s) => s.copyWith(
          status: AgentStatus.thinking,
          hostId: hostId,
          conversationId: convId,
          chatItems: [...s.chatItems, userItem, assistantItem],
          currentTask: null,
          clearError: true,
        ),
      );
      // 新 assistant 占位从 0 开始累积（与 startTask 一致）
      _lastPersistedLen[scopeId] = 0;

      try {
        await appendFuture;
      } catch (e) {
        // R8: 持久化失败必须告知用户，不能静默吞掉后继续启动引擎制造假象。
        // UI 也只移除本轮两个对象身份，避免误删 await 期间并发追加的消息；
        // 同时退出 thinking、清掉 reducer/启动代际，让用户修正后可立即重试。
        agentLogger.error('AgentNotifier', '持久化消息失败: $e');
        if (identical(_startTaskTokens[scopeId], startToken) &&
            identical(_registry.getEngine(scopeId), engine) &&
            (_registry.getHostId(scopeId) ?? 'local') == hostId &&
            _stateForScope(scopeId)?.conversationId == convId) {
          _reducer.cancelTimer(scopeId);
          _reducer.reset(scopeId);
          _lastPersistedLen[scopeId] = 0;
          _updateScopeState(scopeId, (s) {
            final items = s.chatItems
                .where((item) =>
                    !identical(item, userItem) &&
                    !identical(item, assistantItem))
                .toList();
            return s.copyWith(
              status: _uiTerminationGuard.resolveUiStatus(AgentStatus.failed),
              chatItems: items,
              error: '${L10n.str.messageSaveFailed}: $e',
              clearPendingConfirm: true,
              clearPendingOptions: true,
            );
          });
        }
        return;
      }

      // await 跨启动边界：旧任务不得继续消费取消意图或启动引擎。
      if (!identical(_startTaskTokens[scopeId], startToken)) {
        await _cancelStartupTurn(scopeId, engine,
            hostId: hostId, conversationId: convId);
        return;
      }

      // 用户在落盘窗口内点过停止：engine 还没有 _currentTask，
      // cancelTask 无法生效，这里按取消收尾并放弃启动。
      if (_cancelRequestedScopes.remove(scopeId)) {
        await _cancelStartupTurn(scopeId, engine,
            hostId: hostId, conversationId: convId);
        return;
      }

      // R1: await 期间用户可能切换 tab / 更换引擎。任务必须继续在发起它的
      // scope 上执行；但若已切到另一台服务器，switchTab 已经取消了这个引擎，
      // 不再启动一个后台任务。所有放弃启动的路径都要固化取消占位。
      if (_registry.getEngine(scopeId) != engine) {
        await _cancelStartupTurn(scopeId, engine,
            hostId: hostId, conversationId: convId);
        return;
      }
      final activeScope = _registry.activeScopeId;
      final activeHost =
          activeScope == null ? null : _registry.getHostId(activeScope);
      if (activeHost != null && activeHost != hostId) {
        await _cancelStartupTurn(scopeId, engine,
            hostId: hostId, conversationId: convId);
        return;
      }

      // 如果系统信息还没收集，先收集再开始任务，避免命令混在一起
      if (executor != null && !_registry.hasSysInfoFuture(scopeId)) {
        _registry.setSysInfoFuture(scopeId, engine.collectSystemInfo(executor));
      }
      final sysInfoFuture = _registry.getSysInfoFuture(scopeId);
      if (sysInfoFuture != null) {
        await sysInfoFuture;
      }

      // await 跨启动边界：代际、引擎、host 与 conv 必须全部保持原身份。
      if (!identical(_startTaskTokens[scopeId], startToken) ||
          !identical(_registry.getEngine(scopeId), engine) ||
          (_registry.getHostId(scopeId) ?? 'local') != hostId ||
          _stateForScope(scopeId)?.conversationId != convId ||
          engine.conversationId != convId) {
        await _cancelStartupTurn(scopeId, engine,
            hostId: hostId, conversationId: convId);
        return;
      }

      // 系统信息收集期间用户点了停止
      if (_cancelRequestedScopes.remove(scopeId)) {
        await _cancelStartupTurn(scopeId, engine,
            hostId: hostId, conversationId: convId);
        return;
      }

      // R1: 系统信息收集/切 tab 期间引擎可能已被替换或取消，不能再启动
      if (_registry.getEngine(scopeId) != engine) {
        await _cancelStartupTurn(scopeId, engine,
            hostId: hostId, conversationId: convId);
        return;
      }
      final activeScopeNow = _registry.activeScopeId;
      final activeHostNow =
          activeScopeNow == null ? null : _registry.getHostId(activeScopeNow);
      if (activeHostNow != null && activeHostNow != hostId) {
        // 已切到另一台服务器：switchTab 已取消旧 host 的所有引擎
        await _cancelStartupTurn(scopeId, engine,
            hostId: hostId, conversationId: convId);
        return;
      }

      // 会话累计轮次：用户提问与目标续跑都走 startTask，所以在这条唯一路径上 +1。
      // 放在所有"放弃启动"的早退之后——没真正跑起来的任务不该消耗一轮。
      final roundIndex = _bumpConversationRound(convId);
      // /goal 首轮经 _sendToAgent 普通发送进来，没带 isGoalRound 参数：
      // 按续跑提示词前缀兜底识别，否则首轮收尾后不会自动续跑。
      final goalRound = isGoalRound || goal.startsWith(kGoalContinuationPrefix);
      final startFuture = engine.startTask(goal, executor,
          roundIndex: roundIndex, isGoalRound: goalRound);
      final task = engine.currentTask;
      // engine.startTask 同步进入 thinking 状态，之后由 isRunning 接管防重
      _startingScopes.remove(scopeId);
      await startFuture;

      // 任务结束后只允许本任务仍持有原 host/conv/engine/task 身份时压缩。
      _maybeAutoCompact(
        scopeId,
        hostId: hostId,
        conversationId: convId,
        engine: engine,
        task: task,
      );
    } finally {
      if (identical(_startTaskTokens[scopeId], startToken)) {
        _startTaskTokens.remove(scopeId);
        _startingScopes.remove(scopeId);
        _cancelRequestedScopes.remove(scopeId);
      }
      if (claimedConversation != null &&
          _startingConversations[claimedConversation] == scopeId) {
        _startingConversations.remove(claimedConversation);
      }
    }
  }

  /// O5: 任务运行中用户补充指令（steering）。
  ///
  /// 运行中（含等待确认/ask）：按现有 user 消息持久化路径落库
  /// （appendMessagePair，与 startTask 同路径），成功后入队引擎，
  /// 下一轮 ReAct 循环边界注入；不打断正在执行的命令与确认/ask 等待。
  /// 非运行态：回退为普通发消息（startTask），其防重/拒绝逻辑照常生效。
  /// 已暂停：提示先恢复（resumeTask 会重置瞬态并清空队列，暂停期入队会丢）。
  Future<void> steer(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final scopeId = _registry.activeScopeId;
    if (scopeId == null) {
      state = state.copyWith(error: L10n.str.pleaseConfigAIModel);
      return;
    }
    final engine = _registry.getEngine(scopeId) ?? _engine;
    if (engine == null || !engine.isRunning) {
      if (engine != null && engine.isPaused) {
        _updateScopeState(
            scopeId, (s) => s.copyWith(error: '任务已暂停，恢复任务后再发送补充指令'));
        return;
      }
      // 非运行态（含启动窗口）：回退普通发消息，保持与现有发送行为一致
      return startTask(trimmed);
    }

    // 与引擎 addUserSteering 同一上限：保尾截断（R8），
    // 保证持久化内容与下一轮注入内容完全一致
    var normalized = trimmed;
    if (normalized.length > AgentEngine.maxSteeringChars) {
      normalized = normalized
          .substring(normalized.length - AgentEngine.maxSteeringChars);
    }
    final content = '用户补充: $normalized';

    // R3: 用任务所属 scope 解析 owning host / 会话，不拿活跃 host 顶替
    final hostId = _registry.getHostId(scopeId) ?? engine.hostId ?? 'local';
    final convId = (_registry.isActive(scopeId)
            ? state.conversationId
            : _registry.getState(scopeId)?.conversationId) ??
        engine.conversationId;
    if (convId == null) {
      _updateScopeState(scopeId,
          (s) => s.copyWith(error: '${L10n.str.messageSaveFailed}: 无会话 id'));
      return;
    }
    final taskId = engine.currentTask?.id;
    final taskGeneration = engine.taskGeneration;
    bool isCurrentSteeringContext() {
      final currentEngine = _registry.getEngine(scopeId) ??
          (scopeId == _registry.activeScopeId ? _engine : null);
      final currentConvId = _registry.isActive(scopeId)
          ? state.conversationId
          : _registry.getState(scopeId)?.conversationId;
      return mounted &&
          identical(currentEngine, engine) &&
          engine.taskGeneration == taskGeneration &&
          identical(engine.currentTask?.id, taskId) &&
          engine.isRunning &&
          currentConvId == convId;
    }

    void rollbackSteeringPlaceholders(ChatItem user) {
      _updateScopeState(scopeId, (s) {
        final items = [...s.chatItems];
        if (items.length < 2 ||
            !identical(items[items.length - 2], user) ||
            items.last.role != 'assistant') {
          return s;
        }
        final currentPlaceholder = items.removeLast();
        items.removeLast();
        if (items.isNotEmpty && items.last.role == 'assistant') {
          final old = items.last;
          items[items.length - 1] = old.copyWith(
            content: old.content +
                currentPlaceholder.content +
                currentPlaceholder.streamingContent,
            events: [...old.events, ...currentPlaceholder.events],
            isStreaming: isCurrentSteeringContext(),
          );
        }
        return s.copyWith(chatItems: items);
      });
    }

    // 1) 固化当前流式内容与事件并等待落盘：追加补充消息前，
    //    旧 assistant 消息必须在磁盘上完整，否则尾部内容/事件会丢。
    _flushStreamingToContent(scopeId);
    final itemsBefore = _registry.isActive(scopeId)
        ? state.chatItems
        : (_registry.getState(scopeId)?.chatItems ?? const <ChatItem>[]);
    if (itemsBefore.isNotEmpty && itemsBefore.last.role == 'assistant') {
      // await 会等到 drain 排空（含期间其他回调排入的最新快照），
      // 确保不会有旧 assistant 快照写到即将追加的占位消息上
      await _persistAssistantCompletion(scopeId, itemsBefore.last.content,
          events: itemsBefore.last.events);
    }
    if (!isCurrentSteeringContext()) return;

    // 2) 原子追加 user 补充 + 新 assistant 占位（与 startTask 同路径）。
    //    appendMessagePair 的同步部分在首个 await 前完成内存追加，紧接着
    //    同步拆分 UI：落盘窗口内的流式/事件回调会落到新占位上，内存与磁盘一致。
    //    运行中的 assistant 消息以「最后一条必须是 assistant」为不变量
    //    （updateLastAssistantContent 依赖它），所以补充消息必须配新占位。
    final appendFuture = _convService.appendMessagePair(
      hostId,
      userContent: content,
      assistantContent: '',
      conversationId: convId,
    );
    final steeringUser = ChatItem(role: 'user', content: content);
    final steeringPlaceholder =
        ChatItem(role: 'assistant', content: '', isStreaming: true);
    _updateScopeState(scopeId, (s) {
      final items = [...s.chatItems];
      if (items.isNotEmpty && items.last.role == 'assistant') {
        items[items.length - 1] =
            items.last.copyWith(streamingContent: '', isStreaming: false);
      }
      items.add(steeringUser);
      items.add(steeringPlaceholder);
      return s.copyWith(chatItems: items, clearError: true);
    });
    // 新 assistant 占位从 0 开始累积（与 startTask 一致）
    _lastPersistedLen[scopeId] = 0;

    try {
      await appendFuture;
    } catch (e) {
      // R8: 持久化失败必须 surface；回滚 UI 拆分且不入队引擎，
      // 避免「内存已注入、磁盘没有」的假象
      agentLogger.error(
          'AgentNotifier', '补充指令持久化失败 (hostId=$hostId, conv=$convId): $e');
      rollbackSteeringPlaceholders(steeringUser);
      if (isCurrentSteeringContext()) {
        _updateScopeState(scopeId,
            (s) => s.copyWith(error: '${L10n.str.messageSaveFailed}: $e'));
      }
      return;
    }
    if (!isCurrentSteeringContext()) {
      // 消息已落盘，回滚 UI 反而会造成磁盘与界面不一致；只结束占位并禁止注入新任务。
      _updateScopeState(scopeId, (s) {
        final items = [...s.chatItems];
        if (items.length < 2 ||
            !identical(items[items.length - 2], steeringUser) ||
            items.last.role != 'assistant') {
          return s;
        }
        final currentPlaceholder = items.last;
        items[items.length - 1] = currentPlaceholder.copyWith(
          content:
              currentPlaceholder.content + currentPlaceholder.streamingContent,
          streamingContent: '',
          isStreaming: false,
        );
        return s.copyWith(chatItems: items);
      });
      return;
    }

    // 3) 落盘成功后才入队引擎，下一轮循环边界注入
    engine.addUserSteering(normalized);
  }

  /// 指定会话是否正被其他 tab 使用（无论是否在运行）。
  bool _isConversationUsedByOtherScope(String scopeId, String conversationId) {
    final activeScope = _registry.activeScopeId;
    for (final otherScope in _registry.scopeIds) {
      if (otherScope == scopeId) continue;
      final otherConv = otherScope == activeScope
          ? state.conversationId
          : _registry.getState(otherScope)?.conversationId;
      if (otherConv == conversationId) return true;
    }
    return false;
  }

  /// 指定会话是否正被其他 tab **执行中**（含启动中的异步窗口）。
  bool _isConversationBusyInOtherScope(String scopeId, String conversationId) {
    final starter = _startingConversations[conversationId];
    if (starter != null && starter != scopeId) return true;
    final activeScope = _registry.activeScopeId;
    for (final otherScope in _registry.scopeIds) {
      if (otherScope == scopeId) continue;
      final otherConv = otherScope == activeScope
          ? state.conversationId
          : _registry.getState(otherScope)?.conversationId;
      if (otherConv != conversationId) continue;
      final otherEngine = _registry.getEngine(otherScope);
      if (_isEngineBusy(otherEngine)) return true;
      final otherState =
          otherScope == activeScope ? state : _registry.getState(otherScope);
      if (_isStateBusy(otherState)) return true;
    }
    return false;
  }

  /// 从磁盘刷新指定 tab 的会话内容与引擎历史。
  /// 两个空闲 tab 共享同一会话时，另一个 tab 可能刚写过新消息。
  void _reloadScopeFromConversation(String scopeId, String conversationId) {
    final conv = ConversationsDao.getCachedById(conversationId);
    if (conv == null) return;
    final items = _chatItemsFromConversation(conv);
    final effectiveSummary = conv.rollingSummary ?? conv.summary;
    final hasSummary = effectiveSummary != null && effectiveSummary.isNotEmpty;
    _updateScopeState(
        scopeId,
        (s) => s.copyWith(
              chatItems: items,
              summary: hasSummary ? effectiveSummary : null,
              clearSummary: !hasSummary,
            ));
  }

  /// 解析「当前活跃 scope 的引擎」：registry 优先，_engine 只作兜底缓存。
  /// 切 tab / 重建模型后 _engine 可能滞后，所有针对活跃 tab 的操作
  /// （cancel/pause/resume）统一走这里，避免 R3 串台。
  ({String? scopeId, AgentEngine? engine}) _activeEngine() {
    final scopeId = _registry.activeScopeId ?? _engineScopeId;
    final engine =
        scopeId == null ? _engine : (_registry.getEngine(scopeId) ?? _engine);
    return (scopeId: scopeId, engine: engine);
  }

  /// 取消任务
  void cancel() {
    final active = _activeEngine();
    final scopeId = active.scopeId;
    final engine = active.engine;

    if (scopeId != null) {
      // 任务已显示"运行中"、但 engine.startTask 尚未执行的窗口：
      // 此时 cancelTask 是 no-op，必须记下取消意图让 startTask 放弃启动
      if (_startingScopes.contains(scopeId)) {
        _cancelRequestedScopes.add(scopeId);
      }
      // 取消前先保存当前流式内容到 content（_flushStreamingToContent 会同时 isStreaming: false）
      _flushStreamingToContent(scopeId);
      // 兜底：所有终态路径都必须强制 isStreaming: false，避免 UI 卡在"运行中"
      // 覆盖两种场景：
      //   1. thinking 阶段取消（streamingContent 为空，_flushStreamingToContent 提前 return）
      //      → 填充"任务已取消"提示，避免空 assistant 消息
      //   2. streamingContent 非空但被 _flushStreamingToContent 合并后，仍需兜底确保 isStreaming: false
      _updateScopeState(scopeId, (s) {
        final items = [...s.chatItems];
        if (items.isNotEmpty && items.last.role == 'assistant') {
          final lastItem = items.last;
          final newContent = lastItem.content.isEmpty
              ? L10n.str.taskCancelled
              : lastItem.content;
          items[items.length - 1] = lastItem.copyWith(
            content: newContent,
            streamingContent: '',
            isStreaming: false,
          );
          // 仅当 content 有变化时持久化（避免无谓 IO）
          if (lastItem.content != newContent) {
            _persistAssistantCompletion(scopeId, newContent,
                events: lastItem.events);
          }
        }
        // 不依赖引擎回调：即使 engine 还没有 _currentTask，UI 也必须马上退出运行态
        return s.copyWith(
          status: _uiTerminationGuard.resolveUiStatus(AgentStatus.cancelled),
          currentTask: engine?.currentTask,
          chatItems: items,
          clearPendingConfirm: true,
          clearPendingOptions: true,
          clearError: true,
        );
      });
    }
    engine?.cancelTask();
  }

  /// P2-7: 暂停任务
  void pause() {
    final engine = _activeEngine().engine;
    if (engine == null || !engine.isRunning) return;
    engine.pauseTask();
  }

  /// P2-7: 恢复任务
  Future<void> resume() async {
    final active = _activeEngine();
    final engine = active.engine;
    final scopeId = active.scopeId;
    if (engine == null || scopeId == null || engine.currentTask == null) {
      return;
    }
    final executor = _registry.getScopeExecutor(scopeId) ?? _executor;
    final hostId = _registry.getHostId(scopeId) ?? state.hostId ?? 'local';
    final convId =
        _stateForScope(scopeId)?.conversationId ?? engine.conversationId;
    final pausedTask = engine.currentTask;
    final resumeFuture = engine.resumeTask(executor);
    final resumedTask = engine.currentTask;
    await resumeFuture;
    // 任务结束后检查是否需要自动压缩。必须仍持有发起恢复时的 host/conv/
    // engine/task 身份；resume 未真正启动（如连接断开）也不能压缩。
    if (convId != null &&
        resumedTask != null &&
        !identical(resumedTask, pausedTask) &&
        _isTaskContextCurrent(
          scopeId,
          hostId: hostId,
          conversationId: convId,
          engine: engine,
          task: resumedTask,
        )) {
      _maybeAutoCompact(
        scopeId,
        hostId: hostId,
        conversationId: convId,
        engine: engine,
        task: resumedTask,
      );
    }
  }

  /// 确认执行危险命令（自动模式）
  void confirmCommand() {
    // R3: 与 cancel/pause/resume 一致，活跃 tab 的用户交互统一走 _activeEngine，
    // 不能直读可能滞后的 _engine + _engineScopeId（removeTab 后后者为空串会串台）。
    final active = _activeEngine();
    final engine = active.engine;
    final scopeId = active.scopeId;
    if (engine == null || scopeId == null || !engine.hasPendingConfirm) return;
    engine.confirmDangerousCommand();
    _updateScopeState(
        scopeId,
        (s) => s.copyWith(
              status: AgentStatus.executing,
              clearPendingConfirm: true,
            ));
  }

  /// 拒绝执行危险命令（自动模式）
  void rejectCommand() {
    final active = _activeEngine();
    final engine = active.engine;
    final scopeId = active.scopeId;
    if (engine == null || scopeId == null || !engine.hasPendingConfirm) return;
    engine.rejectDangerousCommand();
    _updateScopeState(
        scopeId,
        (s) => s.copyWith(
              status: AgentStatus.thinking,
              clearPendingConfirm: true,
            ));
  }

  /// 用户选择选项
  void selectChoice(String choice) {
    final active = _activeEngine();
    final engine = active.engine;
    final scopeId = active.scopeId;
    if (engine == null || scopeId == null || !engine.hasPendingChoice) return;
    engine.selectChoice(choice);
    _updateScopeState(
        scopeId,
        (s) => s.copyWith(
              status: AgentStatus.thinking,
              clearPendingOptions: true,
            ));
  }

  /// 立即使该会话所有进行中的压缩失效，并清掉对应 UI 锁。
  /// 内容 mutation epoch 仍负责阻止旧压缩写盘；这里负责 provider 令牌与横幅。
  void _invalidateCompactForConversation(String conversationId) {
    for (final scopeId in _compactTokens.keys.toList()) {
      if (_stateForScope(scopeId)?.conversationId != conversationId) continue;
      _compactTokens.remove(scopeId);
      _updateScopeState(scopeId, (s) => s.copyWith(isCompacting: false));
    }
  }

  /// 清空消息（同时清除引擎对话历史 + 持久化）
  Future<void> clearMessages() async {
    final scopeId = _registry.activeScopeId;
    final active = _activeEngine();
    if (_isEngineBusy(active.engine) ||
        _isStateBusy(state) ||
        (scopeId != null && _startingScopes.contains(scopeId))) {
      state = state.copyWith(error: 'Agent 正在执行任务，请先停止后再清空会话');
      return;
    }
    final convId = state.conversationId;
    if (convId != null) {
      _invalidateCompactForConversation(convId);
      // 清空后占用回到接近 0，旧基线读数比它大得多：不清的话迟滞判定
      // 「增长 = before - last」恒为负，这个会话再也压不动了。
      _postCompactOccupancy.remove(convId);
      _compactIncrementCount.remove(convId);
    }
    active.engine?.clearHistory();
    state = state.copyWith(chatItems: [], clearSummary: true);
    if (convId != null) {
      try {
        await _convService.clearMessages(convId);
      } catch (e) {
        agentLogger.error('AgentNotifier', '清空持久化消息失败: $e');
        if (mounted && scopeId != null && _registry.activeScopeId == scopeId) {
          _updateScopeState(
              scopeId,
              (s) => s.conversationId == convId
                  ? s.copyWith(error: '${L10n.str.clearMessagesFailed}: $e')
                  : s);
        }
      }
    }
  }

  /// 清空当前 tab 的记忆
  void clearMemory() {
    final scopeId = _registry.activeScopeId;
    if (scopeId != null) {
      _getMemory(scopeId).clear();
    }
    state = state.copyWith(clearError: true);
  }

  // ═══════════════════════════════════════════
  // 多机编排模式
  // ═══════════════════════════════════════════

  /// 启用多机编排模式
  /// 启用后，AI 可使用 exec_on/exec_batch/check_connectivity 工具跨主机调度
  void enableOrchestratorMode() {
    if (_engine == null) {
      state = state.copyWith(error: L10n.str.agentNotInitialized);
      return;
    }
    _engine!.enableOrchestrator(_registry);
    state = state.copyWith(isOrchestratorMode: true, clearError: true);
  }

  /// 禁用多机编排模式
  void disableOrchestratorMode() {
    _engine?.disableOrchestrator();
    state = state.copyWith(isOrchestratorMode: false);
  }

  /// 切换编排模式
  void toggleOrchestratorMode() {
    if (state.isOrchestratorMode) {
      disableOrchestratorMode();
    } else {
      enableOrchestratorMode();
    }
  }

  /// 设置当前标签页的执行权限档位。
  void setPermissionMode(AgentPermissionMode mode) {
    _engine?.setPermissionMode(mode);
    state = state.copyWith(permissionMode: mode);
  }

  /// 按 host 设置执行权限档位。
  ///
  /// 不能用 [setPermissionMode]：它读 `state`（活跃 host）也写 `state`，
  /// 调用方若跨 await 持有意图（如 `/plan` 结束时还原），期间用户切了 tab
  /// 就会把**另一个 host** 的模式改掉（AGENTS.md R3 的那类串台）。
  void setPermissionModeForHost(String hostId, AgentPermissionMode mode) {
    final scopes = _registry.scopesForHost(hostId).toList();
    // 活跃 tab 的 state 可能还没写回 registry，先确保它被包含
    final activeScope = _registry.activeScopeId;
    if (activeScope != null &&
        state.hostId == hostId &&
        !scopes.contains(activeScope)) {
      scopes.add(activeScope);
    }
    for (final scopeId in scopes) {
      _registry.getEngine(scopeId)?.setPermissionMode(mode);
      _updateScopeState(scopeId, (s) => s.copyWith(permissionMode: mode));
    }
  }

  /// 该 host 当前的执行权限档位。跨 await 的调用方必须按 host 读，不能读 `state`。
  AgentPermissionMode permissionModeFor(String hostId) {
    if (state.hostId == hostId) return state.permissionMode;
    for (final scopeId in _registry.scopesForHost(hostId)) {
      final s = _registry.getState(scopeId);
      if (s != null) return s.permissionMode;
    }
    return AgentPermissionMode.ask;
  }

  /// 开启/关闭联网搜索（会话级，覆盖全局开关）
  ///
  /// 运行中切换不影响当前任务（system prompt 已构建），
  /// 下次 startTask 时工具注册状态会按新值同步。
  void toggleWebSearch() {
    final newValue = !state.isWebSearchEnabled;
    _engine?.setWebSearchEnabled(newValue);
    state = state.copyWith(isWebSearchEnabled: newValue);
  }

  // ═══════════════════════════════════════════
  // 会话管理（侧边栏调用）
  // ═══════════════════════════════════════════

  /// 新建会话（结束当前会话，创建空白会话）
  Future<void> newSession() async {
    final scopeId = _registry.activeScopeId;
    if (scopeId == null) return;
    // WP3：统一 busy 口径（运行 / 暂停 / 等待确认 / 启动窗口），在任何状态修改前拒绝。
    // 运行中/正在启动任务时新建会话会让任务失去落盘目标，直接拒绝比静默串台安全。
    if (_isScopeBusy(scopeId)) {
      state = state.copyWith(error: 'Agent 正在执行任务，请先停止后再新建会话');
      return;
    }
    final hostId = _registry.getHostId(scopeId) ?? state.hostId ?? 'local';
    _engine?.clearHistory();
    final conv = _convService.createSession(hostId: hostId);
    _engine?.conversationId = conv.id;
    _reducer.cancelTimer(scopeId);
    _reducer.reset(scopeId);
    _lastPersistedLen[scopeId] = 0;
    state = AgentState(
      hostId: hostId,
      conversationId: conv.id,
      maxSteps: state.maxSteps,
      aiTimeoutSeconds: state.aiTimeoutSeconds,
      isOrchestratorMode: state.isOrchestratorMode,
      // 新会话回到默认“询问”，避免上一轮的“全自动”被静默继承
      permissionMode: AgentPermissionMode.ask,
      isWebSearchEnabled: state.isWebSearchEnabled,
      goal: _goals[hostId],
    );
    // 引擎可能还停在上一轮的“全自动”，必须立刻同步成新会话的默认档位
    _syncEngineFlags();
  }

  /// 读取某个 tab（scope）自己的 AgentState，供常驻的 per-tab 工作区渲染。
  ///
  /// 活跃 scope 直接用当前 state（最新）；非活跃 scope 读 registry 缓存。
  /// 切换 tab 时 [switchTab] 会把旧活跃状态写回 registry，因此切回来仍是全量。
  AgentState stateForScope(String scopeId, {String? hostId}) {
    if (_registry.isActive(scopeId)) return state;
    return _registry.getState(scopeId) ?? AgentState(hostId: hostId);
  }

  /// 切换到指定会话（侧边栏点击）
  Future<void> switchSession(String conversationId) async {
    final scopeId = _registry.activeScopeId;
    if (scopeId == null) return;
    final hostId = _registry.getHostId(scopeId) ?? state.hostId ?? 'local';
    // WP3：本 tab 运行 / 暂停 / 等待确认 / 启动窗口内都不能切会话；
    // 守卫先于任何状态修改与落库。
    if (_isScopeBusy(scopeId)) {
      state = state.copyWith(error: 'Agent 正在执行任务，请先停止后再切换会话');
      return;
    }
    // 同一会话正被另一个 tab 执行时不能切过去：本 tab 一旦发任务就会
    // 和对方同时写一个会话，内存历史和磁盘必然互相覆盖。
    if (_isConversationBusyInOtherScope(scopeId, conversationId)) {
      state = state.copyWith(error: '该会话正在另一个标签中执行，请先切回那个标签');
      return;
    }
    // 先落库 active 选择：失败时保持原会话不动（不取消任务、不清 UI），
    // 不能把持久化写入当成"必然成功"继续切。
    final previousConversationId =
        _stateForScope(scopeId)?.conversationId ?? _engine?.conversationId;
    // 旧会话可能刚被删除：回滚 setActive 前必须确认它仍存在，否则会把
    // DB active 指回一个墓碑会话。
    final previousConversationExists = previousConversationId != null &&
        ConversationsDao.getCachedById(previousConversationId) != null;
    try {
      await _convService.setActive(hostId, conversationId);
    } catch (e) {
      agentLogger.error('AgentNotifier', '切换会话失败 ($conversationId): $e');
      if (mounted && _registry.isActive(scopeId)) {
        _updateScopeState(scopeId,
            (s) => s.copyWith(error: '${L10n.str.messageSaveFailed}: $e'));
      }
      return;
    }
    // 等待落库期间用户可能切走 tab；后面的写入都假定本 tab 仍是活跃 scope。
    // 此时 DB 的 active 已被改成新会话，但本 tab 已不显示它——回滚落库，
    // 否则“数据库 active ≠ 界面会话”，下次恢复会载入用户没选的会话。
    if (!mounted || !_registry.isActive(scopeId)) {
      if (previousConversationId != null &&
          previousConversationExists &&
          previousConversationId != conversationId &&
          _convService.getActiveSession(hostId)?.id == conversationId) {
        try {
          await _convService.setActive(hostId, previousConversationId);
        } catch (e) {
          agentLogger.error(
              'AgentNotifier', '切换被抢先后回滚 active 失败 (hostId=$hostId): $e');
        }
      }
      return;
    }
    // 先保存当前流式内容到旧会话（cancelTask 后引擎退出，不再有 onCompleted 触发保存）
    _flushStreamingToContent(scopeId);
    // L7 修复：取消当前任务 + 重置 reducer，避免旧任务的事件/流式内容串台到新会话
    _engine?.cancelTask();
    _reducer.cancelTimer(scopeId);
    _reducer.reset(scopeId);
    _restoreFromPersistence(scopeId, hostId, startFresh: false);
    // 从持久化恢复引擎对话历史（不含已摘要的消息，那些已压缩为 summary）
    _restoreEngineHistory();
    // 新会话默认“询问”，引擎不能沿用上一个会话的档位
    _syncEngineFlags();
  }

  /// 重命名会话
  Future<void> renameSession(String conversationId, String title) async {
    await _convService.rename(conversationId, title);
  }

  /// 删除会话
  Future<void> deleteSession(String conversationId) async {
    final activeScope = _registry.activeScopeId;
    final scopes = <String>{
      ..._registry.scopeIds,
      if (activeScope != null) activeScope,
    };
    final usingScopes = scopes.where((scopeId) {
      final stateConvId = _stateForScope(scopeId)?.conversationId;
      final engine = _registry.getEngine(scopeId) ??
          (scopeId == activeScope ? _engine : null);
      // state 是 UI 真相，engine.conversationId 是任务写入真相；任一匹配都不能删。
      return stateConvId == conversationId ||
          engine?.conversationId == conversationId;
    }).toList();

    String? rejection;
    if (_startingConversations.containsKey(conversationId) ||
        _persistingConversations.contains(conversationId) ||
        _persistDrainFutures.containsKey(conversationId)) {
      rejection = '该会话正在启动或保存消息，请等待完成后再删除';
    } else {
      for (final scopeId in usingScopes) {
        if (isRunningFor(scopeId)) {
          rejection = '该会话正在执行任务，请先停止并保存后再删除';
          break;
        }
        if (scopeId != activeScope) {
          rejection = '该会话正在其他标签中查看，请先切换那个标签后再删除';
          break;
        }
      }
    }
    if (rejection != null) {
      agentLogger.warn('AgentNotifier', '拒绝删除会话 $conversationId: $rejection');
      if (activeScope != null) {
        _updateScopeState(activeScope, (s) => s.copyWith(error: rejection));
      }
      return;
    }

    try {
      await _convService.delete(conversationId);
    } catch (e) {
      agentLogger.error('AgentNotifier', '删除会话失败 ($conversationId): $e');
      if (mounted && activeScope != null) {
        _updateScopeState(
            activeScope,
            (s) => s.conversationId == conversationId
                ? s.copyWith(error: '${L10n.str.messageSaveFailed}: $e')
                : s);
      }
      return;
    }
    // 迟滞基线跟着会话一起销毁：会话已不存在，留着这条读数没有对应的上下文，
    // 万一 id 复用还会把新会话的压缩压进别人的迟滞带。D8 计数同理。
    _postCompactOccupancy.remove(conversationId);
    _compactIncrementCount.remove(conversationId);
    // 如果删除的是当前会话，切到最近的会话或新建
    if (mounted &&
        activeScope != null &&
        _registry.activeScopeId == activeScope &&
        state.conversationId == conversationId) {
      final scopeId = _registry.activeScopeId;
      if (scopeId != null) {
        final hostId = _registry.getHostId(scopeId) ?? state.hostId ?? 'local';
        final sessions = _convService.listSessions(hostId);
        if (sessions.isEmpty) {
          await newSession();
        } else {
          await switchSession(sessions.first.id);
        }
      }
    }
  }

  /// 获取当前 tab 所属服务器的所有会话列表（侧边栏用）
  List<Conversation> listSessions() {
    final scopeId = _registry.activeScopeId;
    if (scopeId == null) return [];
    final hostId = _registry.getHostId(scopeId) ?? state.hostId;
    if (hostId == null) return [];
    return _convService.listSessions(hostId);
  }

  // ═══════════════════════════════════════════
  // 记忆压缩
  // ═══════════════════════════════════════════

  /// 判断是否需要自动压缩（任务结束后调用）
  /// [taskHostId] 发起任务的 host，避免切换 host 后压缩错误的会话
  // ==================== 目标模式（设计 §3.2）====================

  /// hostId → 目标。`AgentState.goal` 是它的 UI 镜像；所有变更都经 [_setGoal]
  /// 同时写存储与刷状态，避免两份真相各自漂移。
  final Map<String, AgentGoal> _goals = {};

  /// 同一 host 的目标写盘串行化，避免同步 UI 连续变更时旧快照晚落盘覆盖新状态。
  /// static：应用退出时 [DbInit.close] 可在拿不到 notifier 实例的情况下等待落盘。
  static final Map<String, Future<void>> _goalPersistChains = {};

  /// 等待所有目标写盘链结束（仅用于退出关库前的兜底）。
  static Future<void> waitForPendingGoalWrites({
    Duration budget = const Duration(seconds: 2),
  }) async {
    // 写链可能继续派生新链（一次变更触发一次），有界循环避免关库被拖死。
    // 整体预算：单条 SettingsDao.set 挂死时不能让退出流程无限等待。
    final deadline = DateTime.now().add(budget);
    for (var i = 0; i < 20 && _goalPersistChains.isNotEmpty; i++) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        agentLogger.warn(
            'AgentNotifier', '目标写盘等待超时，仍有 ${_goalPersistChains.length} 条未落盘');
        return;
      }
      final pending = _goalPersistChains.values.toList();
      try {
        await Future.wait(pending.map((f) => f.catchError((Object _) {})))
            .timeout(remaining);
      } on TimeoutException {
        agentLogger.warn(
            'AgentNotifier', '目标写盘等待超时，仍有 ${_goalPersistChains.length} 条未落盘');
        return;
      }
    }
  }

  /// 已为哪个终局任务发起过续跑。取消与异常可能连着发出两个 finish 事件，
  /// 不去重就会在一次结束后起两个任务。
  String? _continuedFromTaskId;

  static const String _goalKeyPrefix = 'agentGoal:';

  static String _goalKey(String hostId) => '$_goalKeyPrefix$hostId';

  /// 启动时把所有 host 的目标读回内存。
  /// 只读 SettingsDao 的内存缓存（同步），不在 build 期间改 provider state。
  void _loadStoredGoals() {
    try {
      for (final entry in SettingsDao.cachedMap.entries) {
        if (!entry.key.startsWith(_goalKeyPrefix)) continue;
        final hostId = entry.key.substring(_goalKeyPrefix.length);
        final goal = AgentGoal.fromJson(entry.value);
        if (goal != null) _goals[hostId] = goal;
      }
    } catch (e) {
      // R8: 不能静默吞掉——目标读不回来就等于功能消失
      debugPrint('[AgentNotifier] 加载目标失败: $e');
    }
  }

  /// 引擎为某 tab 重建时把 host 目标镜像回该 tab 的状态（应用重启后的恢复路径）
  void _mirrorGoal(String scopeId) {
    final hostId = _registry.getHostId(scopeId) ?? state.hostId;
    if (hostId == null) return;
    final goal = _goals[hostId];
    _updateScopeState(scopeId, (s) {
      if (goal == null) return s.goal == null ? s : s.copyWith(clearGoal: true);
      return s.copyWith(goal: goal);
    });
  }

  /// 目标属于 host，但 UI 状态按 tab 存。更新该 host 下所有 tab 的状态，
  /// 避免一个 tab 改了目标、另一个 tab 的横幅还停在旧值。
  void _updateStatesForHost(
      String hostId, AgentState Function(AgentState) updater) {
    final activeScope = _registry.activeScopeId;
    if (state.hostId == hostId) {
      state = updater(state);
    }
    for (final scopeId in _registry.scopesForHost(hostId)) {
      if (scopeId == activeScope) continue;
      _registry.updateState(scopeId, updater);
    }
  }

  /// 只读取，不改状态——供命令回显与测试用
  AgentGoal? goalFor(String hostId) => _goals[hostId];

  Future<void> _setGoal(String hostId, AgentGoal? goal) async {
    if (goal == null) {
      _goals.remove(hostId);
    } else {
      _goals[hostId] = goal;
    }
    _updateStatesForHost(
        hostId,
        (s) => goal == null
            ? s.copyWith(clearGoal: true)
            : s.copyWith(goal: goal));

    // 空串代表"没有目标"：读侧 AgentGoal.fromJson 会把它当无效数据丢弃。
    // 同步调用方无法 await，因此按 host 安全排队；异步错误在队列内捕获并
    // 显式 surface 到 UI/日志，而不是用同步 try/catch 漏掉 Future 失败。
    final snapshot = goal?.toJson() ?? '';
    final previous = _goalPersistChains[hostId] ?? Future<void>.value();
    final completer = Completer<void>();
    _goalPersistChains[hostId] = completer.future;
    completer.future.catchError((Object _) {});
    previous.catchError((Object _) {}).then((_) async {
      try {
        await SettingsDao.set(_goalKey(hostId), snapshot);
        completer.complete();
      } catch (e) {
        agentLogger.error('AgentNotifier', '目标存盘失败 (hostId=$hostId): $e');
        if (mounted && identical(_goals[hostId], goal)) {
          _updateStatesForHost(
              hostId, (s) => s.copyWith(error: '目标保存失败，重启后可能丢失: $e'));
        }
        completer.complete();
      } finally {
        if (identical(_goalPersistChains[hostId], completer.future)) {
          _goalPersistChains.remove(hostId);
        }
      }
    });
    return completer.future;
  }

  /// 创建并激活目标。已有活跃目标时返回 null，由调用方提示，不静默覆盖。
  AgentGoal? createGoal(String hostId, String objective, {int? maxRounds}) {
    final text = objective.trim();
    if (text.isEmpty) return null;
    if (_goals[hostId]?.isActive == true) return null;
    final now = DateTime.now();
    final goal = AgentGoal(
      id: 'goal-${now.microsecondsSinceEpoch}-$hostId',
      hostId: hostId,
      objective: text,
      maxRounds: _clampMaxRounds(maxRounds),
      createdAt: now,
      updatedAt: now,
    );
    _continuedFromTaskId = null;
    unawaited(_setGoal(hostId, goal));
    return goal;
  }

  bool pauseGoal(String hostId) {
    final goal = _goals[hostId];
    if (goal == null || !goal.isActive) return false;
    unawaited(_setGoal(
      hostId,
      goal.copyWith(
        status: AgentGoalStatus.paused,
        note: '手动暂停',
        updatedAt: DateTime.now(),
      ),
    ));
    return true;
  }

  /// 恢复。预算已用尽时拒绝——否则下一轮判定立刻以"预算耗尽"结束，
  /// 用户看到的是"点了恢复什么都没发生"。
  bool resumeGoal(String hostId) {
    final goal = _goals[hostId];
    if (goal == null || goal.status == AgentGoalStatus.active) return false;
    if (goal.budgetExhausted) {
      _updateStatesForHost(
          hostId,
          (s) => s.copyWith(
              error:
                  '目标轮次已用尽（${goal.roundsUsed}/${goal.maxRounds}），请用 /goal edit 调整目标或先结束'));
      return false;
    }
    final activeScope = _registry.activeScopeId;
    final isForegroundHost = activeScope != null &&
        _registry.getHostId(activeScope) == hostId &&
        _engine != null &&
        _engineScopeId == activeScope;
    final connectionAlive = _executor?.isConnected ?? false;
    if (!isForegroundHost || !connectionAlive) {
      // 与其翻成 active 然后什么都不发生，不如当场说清楚恢复不了的原因
      _updateStatesForHost(
          hostId,
          (s) => s.copyWith(
              error: isForegroundHost
                  ? '终端未连接，恢复后没有可执行的地方，请先重连'
                  : '该目标属于别的会话，先切回它的会话再恢复'));
      return false;
    }
    final resumed = goal.copyWith(
      status: AgentGoalStatus.active,
      clearNote: true,
      // 恢复后重新计无进展窗口，否则恢复即触发"连续两轮无进展"
      noProgressRounds: 0,
      updatedAt: DateTime.now(),
    );
    unawaited(_setGoal(hostId, resumed));
    if (!shouldKickGoalRound(
      goalActive: true,
      isForegroundHost: isForegroundHost,
      engineRunning: _isEngineBusy(_engine),
      connectionAlive: connectionAlive,
    )) {
      // 已经有任务在跑：它终局时会自己接上续跑，这里不抢
      return true;
    }
    final prompt = buildGoalContinuationPrompt(resumed);
    final resumeScope = activeScope;
    scheduleMicrotask(() {
      if (_goals[hostId]?.isActive != true) return;
      if (_registry.activeScopeId != resumeScope) return;
      if (_isEngineBusy(_engine)) return;
      startTask(prompt, isGoalRound: true);
    });
    return true;
  }

  /// 改目标文本。**保留 roundsUsed 与 maxRounds**：编辑不能用来刷预算。
  bool editGoal(String hostId, String objective) {
    final goal = _goals[hostId];
    final text = objective.trim();
    if (goal == null || text.isEmpty) return false;
    unawaited(_setGoal(
      hostId,
      goal.copyWith(objective: text, updatedAt: DateTime.now()),
    ));
    return true;
  }

  bool finishGoal(String hostId, {String? note}) {
    final goal = _goals[hostId];
    if (goal == null) return false;
    unawaited(_setGoal(
      hostId,
      goal.copyWith(
        status: AgentGoalStatus.finished,
        note: note ?? '手动结束',
        updatedAt: DateTime.now(),
      ),
    ));
    return true;
  }

  void clearGoal(String hostId) {
    unawaited(_setGoal(hostId, null));
  }

  static int _clampMaxRounds(int? raw) {
    final v = raw ?? AgentGoal.defaultMaxRounds;
    if (v < 1) return 1;
    return v > AgentGoal.maxAllowedRounds ? AgentGoal.maxAllowedRounds : v;
  }

  /// 任务终局时的目标处理。
  ///
  /// 挂在 `AgentEvent.finish` 而不是 `onCompleted`（设计 §5-V1）：后者漏掉所有异常
  /// 失败路径与空输出路径，用它会出现"任务失败了但目标再也不动"。
  void _onGoalTaskFinished(
      String scopeId, AgentEngine engine, AgentEvent event) {
    final hostId = _registry.getHostId(scopeId) ?? engine.hostId ?? 'local';
    final goal = _goals[hostId];
    // 只处理目标轮：用户提问/普通指令的收尾不参与续跑判定，
    // 否则纯问答零命令收尾会被算成"无进展"，答完又自动续跑旧目标。
    if (!shouldHandleGoalFinish(
        goal: goal, taskIsGoalRound: engine.currentTaskIsGoalRound)) {
      return;
    }
    if (goal == null || !goal.isActive) return; // 类型提升：下方按非空使用

    // 任务对象必须按 tab 取对来源：活跃 tab 的 currentTask 写在 `state` 里
    // （startTask / onTaskUpdated 都是直接 `state =`），注册表里那份不随这些写更新。
    // 早先一律读 `_registry.getState(hostId)`，取到的 currentTask 是 null，
    // 于是 commandsRun 恒为 0，目标两轮就误判"无进展"——真机复拍暴露的就是这个。
    final activeScope = _registry.activeScopeId;
    final liveTask = scopeId == activeScope
        ? state.currentTask
        : _registry.getState(scopeId)?.currentTask;
    final taskId = liveTask?.id;
    if (taskId != null && taskId == _continuedFromTaskId) return;

    // 只在发起目标的那台机器的前台 tab 上续跑。后台 tab 上自动执行命令，
    // 等于在用户没看的机器上动手（AGENTS.md R3 的那类事故）；同一 host 的
    // 另一个 tab 也不接管，避免两个 tab 抢同一个目标。
    final isForegroundHost = activeScope == scopeId &&
        _engineScopeId == scopeId &&
        _engine == engine;

    final decision = decideGoalContinuation(
      goal: goal,
      finishState: event.finishState,
      // 本轮干了多少活：stepIndex 每个任务各自从 1 计，跨轮比大小会误判
      commandsRun:
          (liveTask?.successCount ?? 0) + (liveTask?.failureCount ?? 0),
      hadConfirmTimeout: engine.hadConfirmTimeout,
      connectionAlive:
          _registry.getScopeExecutor(scopeId)?.isConnected ?? false,
      isForegroundHost: isForegroundHost,
      finishSummary: event.text,
    );

    unawaited(_setGoal(hostId, decision.goal));
    if (decision.action != GoalAction.continueRound) {
      agentLogger.info('Goal', '目标停止自动续跑：${decision.reason}');
      return;
    }

    if (!shouldScheduleGoalRound(
      goal: decision.goal,
      finishingTaskId: taskId,
      alreadyContinuedTaskId: _continuedFromTaskId,
      engineRunning: _isEngineBusy(engine),
    )) {
      return;
    }
    if (taskId != null) _continuedFromTaskId = taskId;
    final prompt = buildGoalContinuationPrompt(decision.goal);
    // 延后发起（设计 §5-V2 / D5）：finish 事件在 _finishTask 的资源清理之前发出，
    // 同步起新任务会让那段清理作用在新任务上——刚建的 streamSub 立刻被 cancel。
    scheduleMicrotask(() {
      // 排队期间用户可能按了暂停、切了 tab，也可能自己发了消息：都得重查
      if (_goals[hostId]?.isActive != true) return;
      if (_registry.activeScopeId != scopeId) return;
      if (_engine != engine || _isEngineBusy(engine)) return;
      startTask(prompt, isGoalRound: true);
    });
  }

  /// 跨 await 后的任务身份校验：host、会话、引擎和 task 必须都是原对象。
  bool _isTaskContextCurrent(
    String scopeId, {
    required String hostId,
    required String conversationId,
    required AgentEngine engine,
    required AgentTask? task,
  }) {
    if (!mounted || task == null) return false;
    final current = _stateForScope(scopeId);
    return identical(_registry.getEngine(scopeId), engine) &&
        (_registry.getHostId(scopeId) ?? 'local') == hostId &&
        current != null &&
        current.conversationId == conversationId &&
        current.hostId == hostId &&
        engine.conversationId == conversationId &&
        // task 状态更新会 copyWith 出新对象，稳定身份是任务 id 而非对象引用。
        engine.currentTask?.id == task.id &&
        engine.currentTask?.operationId == task.operationId;
  }

  void _maybeAutoCompact(
    String scopeId, {
    required String hostId,
    required String conversationId,
    required AgentEngine engine,
    required AgentTask? task,
  }) {
    // 旧任务结束不得读取 scope 当前的 convId 去压缩新会话。
    if (!_isTaskContextCurrent(
      scopeId,
      hostId: hostId,
      conversationId: conversationId,
      engine: engine,
      task: task,
    )) {
      return;
    }

    final conv = ConversationsDao.getCachedById(conversationId);
    if (conv == null) return;

    // 分子用引擎上报的真实占用（含 system prompt + 工具描述），分母用该模型的
    // 窗口：与主流做法一致，占用到窗口 80% 才压。写死 token 数对大窗口模型
    // 会过早压缩（16000/256K ≈ 6%，窗口还很空就转到有损摘要）。
    //
    // 轮数兜底只在拿不到 usage 读数时参战：窗口比例已经是按模型算的正确判据，
    // 再叠一条与窗口无关的轮数线，会在 200K 窗口上第 20 轮就把还空着的上下文
    // 转成有损摘要。反过来，provider 不回 usage 时估算系统性偏低（量不到 system
    // prompt 与工具描述），需要轮数兜住「纯轮数会话一直不涨」的极端情形。
    final needsCompact = conv.needsCompaction(
      tokenThreshold: engine.compactionTokenBudget,
      tokenOverride: engine.contextTokenOccupancy,
      roundThreshold:
          engine.hasReportedContextTokens ? null : _compactThresholdRounds,
    );
    final isCompacting = _registry.isActive(scopeId)
        ? state.isCompacting
        : (_registry.getState(scopeId)?.isCompacting ?? false);
    if (needsCompact && !isCompacting) {
      // 门控跳过的压缩不是失败，不写 error；结果由 compact() 自己打度量日志。
      compact(scopeId).catchError((e) {
        debugPrint('[AgentNotifier] 自动压缩失败: $e');
        return null;
      });
    }
  }

  /// 首轮任务结束后为会话生成 AI 标题。
  ///
  /// 调用点已用 `status == completed` 白名单门控（R5）：取消/步数耗尽/失败
  /// 首轮不进这里，避免白烧一次 LLM 与据错误文本命名。
  /// fire-and-forget，失败静默保留占位标题，不影响任务结果。
  /// 捕获本 scope 的 conversationId 与模型配置（R3），不用 activeHost 顶替。
  void _maybeGenerateTitle(String scopeId) {
    final config = _registry.getModelConfig(scopeId) ?? _modelConfig;
    if (config == null) return;
    final convId = _registry.isActive(scopeId)
        ? state.conversationId
        : _registry.getState(scopeId)?.conversationId;
    if (convId == null) return;
    _titleService.generateAndApply(convId, config).catchError((Object e) {
      agentLogger.warn('AgentNotifier', 'AI 生成会话标题失败: $e');
      return false;
    });
  }

  /// 滚动压缩对话（O7）：调用 AI 把早期消息整体并入会话级 rollingSummary，
  /// 被吸收的消息标记 rolledUp（原文留档展示，AI 历史不再携带）。
  /// 保留最近 N 轮原文不压缩，确保 AI 有足够近期上下文。
  /// 压缩期间加锁（isCompacting），UI 显示"会话压缩中"横幅。
  ///
  /// [trigger] 决定是否受净收益门控与迟滞带约束：[CompactTrigger.auto] 压之前先
  /// 估一遍「这次能腾出窗口多少」，不值得就不烧那次模型调用；
  /// [CompactTrigger.manual] 是用户明确要求，必须真的执行。
  ///
  /// 返回值语义：null = 前置条件不满足（无会话/消息不足/全部已吸收），未做评估；
  /// 否则给出跳过原因或压缩度量。跳过不是失败，绝不写 error 态（R5）。
  Future<CompactOutcome?> compact([
    String? scopeId,
    CompactTrigger trigger = CompactTrigger.auto,
  ]) async {
    final effectiveScope = scopeId ?? _registry.activeScopeId;
    if (effectiveScope == null) return null;
    final isActiveScope = _registry.isActive(effectiveScope);
    final scopeState =
        isActiveScope ? state : _registry.getState(effectiveScope);
    if (scopeState == null) return null;
    final convId = scopeState.conversationId;
    if (convId == null) return null;
    final engine =
        _registry.getEngine(effectiveScope) ?? (isActiveScope ? _engine : null);
    if (engine == null) return null;
    if (scopeState.isCompacting) return null; // 防止并发压缩

    final conv = ConversationsDao.getCachedById(convId);
    if (conv == null) return null;

    // 待压缩 = 非系统消息中排除最近 N 轮、且尚未被滚动摘要吸收的。
    // 旧逐条 summary 的消息也参与（输入用 effectiveContent），并入后统一标记。
    final allMsgs = conv.messages.where((m) => m.role != 'system').toList();
    const keepCount = _compactKeepRounds * 2;
    if (allMsgs.length <= keepCount) return null; // 太少不压缩

    final toCompact = <ConvMessage>[];
    for (int i = 0; i < allMsgs.length - keepCount; i++) {
      final m = allMsgs[i];
      if (!m.rolledUp) toCompact.add(m);
    }
    if (toCompact.isEmpty) return null;

    // P0 事实由代码从 typed events 确定性抽取，模型只归并 P1 进展。
    // 门控（估计吸收成本）与压缩（真正执行）共用同一份 facts：对同一批 toCompact
    // 抽同一批事实，门控估的就是这次真正要吸收的那批消息。D8 重建只替换模型输入
    // 窗口（需要全量原文），门控仍按 toCompact 抽的只读区估——重建与增量的摘要
    // 长度上界一致，算术不用分叉。
    final CompactionFacts sharedFacts = CompactionFacts.extract(toCompact);
    // D4/D5 门控先用 sharedFacts 估算；D8 的窗口替换在门控之后（见下方 needRebuild）。

    // ── 净收益门控 + 迟滞带（仅自动触发）──
    final window = engine.contextWindowTokens;
    final hasUsage = engine.hasReportedContextTokens;
    final occupancy = engine.contextTokenOccupancy;
    final convTokensBefore =
        TokenEstimator.estimateHistory(conv.buildAiHistory());
    // 压缩只动会话，system prompt 与工具描述一分不少，这部分固定开销必须在压缩前后
    // 同额计入：否则拿「本地估算的会话 token」跟「含开销的 usage 读数」比大小，
    // 会把收益算高一个整数量级。同额计入后 freed 只剩会话本身的差值，两个口径都成立。
    final fixedOverhead = occupancy > convTokensBefore
        ? occupancy - convTokensBefore
        : 0;
    final before = convTokensBefore + fixedOverhead;
    // D8 重建的摘要上界与增量相同（重建时 progress 由模型从空重写，[rebuild] 用
    // _plannedSummaryUpperBound 的特判分支），所以门控保持同一套算术，不额外分支。
    final afterConvTokens = TokenEstimator.estimateHistory(
        conv.buildAiHistoryWith(
            rollingOverride: _plannedSummaryUpperBound(conv, sharedFacts),
            absorbed: toCompact));
    final estimatedAfter = afterConvTokens + fixedOverhead;
    final freed = before - estimatedAfter;

    if (trigger == CompactTrigger.auto) {
      final minBenefit =
          (window * HistoryPolicy.compactionMinBenefitRatio).round();
      // freed<=0 也要挡：摘要自身有 4000 字符硬上限，短会话压完的摘要可能比它
      // 吸收的原文还长。只判「< minBenefit」时 freed 为负同样命中，但一旦某次
      // 侥幸通过就会陷入「每轮都压、每轮都在缩小上下文」的死循环。
      if (freed <= 0 || freed < minBenefit) {
        agentLogger.info(
            'Compact',
            '压缩度量 scope=$effectiveScope conv=$convId 跳过=no-benefit'
            ' before=$before estAfter=$estimatedAfter freed=$freed'
            ' 下限=$minBenefit 窗口=$window 候选=${toCompact.length}');
        return CompactOutcome(
          applied: false,
          skipReason: CompactSkipReason.noBenefit,
          beforeTokens: before,
          estimatedAfterTokens: estimatedAfter,
          freedTokens: freed,
          estimated: !hasUsage,
          absorbedMessages: toCompact.length,
        );
      }
      final last = _postCompactOccupancy[convId];
      final cooldown = (window * HistoryPolicy.compactionCooldownRatio).round();
      if (last != null && before - last < cooldown) {
        agentLogger.info(
            'Compact',
            '压缩度量 scope=$effectiveScope conv=$convId 跳过=cooldown'
            ' before=$before 上次压缩后=$last 增长=${before - last} 迟滞带=$cooldown');
        return CompactOutcome(
          applied: false,
          skipReason: CompactSkipReason.cooldown,
          beforeTokens: before,
          estimatedAfterTokens: estimatedAfter,
          freedTokens: freed,
          estimated: !hasUsage,
          absorbedMessages: toCompact.length,
        );
      }
    }

    // D8：增量压满固定周期或进展区已接近上限才做全量重建。重建从头生成一份进展，
    // 并用 conv.messages 的全量原文窗口替换「本轮新增」输入（早前已 rolledUp 的
    // 消息也重新进模型，不再依赖上一版进展的递归重写）。
    final incremental = _compactIncrementCount[convId] ?? 0;
    final progressSaturated =
        (splitSummary(conv.rollingSummary).progress.length) >=
            (AgentEngine.maxProgressChars * _compactRebuildProgressRatio)
                .round();
    final needRebuild = incremental >= _compactIncrementRebuildThreshold ||
        progressSaturated;
    CompactionFacts facts = CompactionFacts.extract(toCompact);
    if (needRebuild) {
      // 全量窗口取会话原文（含早前已吸收的消息），仍走 P1/只读分级；
      // 窗口为空（理论不可能）时退回增量，不硬造一次重建。
      final windowMessages = _rebuildWindowFor(conv);
      if (windowMessages.isNotEmpty) {
        facts = facts.withRebuildWindow(windowMessages);
      }
    }

    final compactToken = Object();
    _compactTokens[effectiveScope] = compactToken;
    final taskAtStart = engine.currentTask;
    final taskIdAtStart = taskAtStart?.id;
    final engineConversationIdAtStart = engine.conversationId;
    final startingAtStart = _startingScopes.contains(effectiveScope);
    // clearMessages/摘要落库会原地清空或改写消息但保留同一 conv 对象，
    // 仅靠对象身份无法发现；epoch 是唯一能识别"内容已被换掉"的证据。
    final mutationEpochAtStart = conv.mutationEpoch;

    AgentEngine? currentEngine() =>
        _registry.getEngine(effectiveScope) ??
        (_registry.isActive(effectiveScope) ? _engine : null);

    bool isContextCurrent() {
      final currentState = _stateForScope(effectiveScope);
      final currentTask = engine.currentTask;
      return identical(_compactTokens[effectiveScope], compactToken) &&
          currentState?.conversationId == convId &&
          identical(currentEngine(), engine) &&
          // 老测试/兼容路径允许 engine 尚未绑定会话；绑定后必须仍指向本会话。
          (engineConversationIdAtStart == null ||
              engineConversationIdAtStart == convId) &&
          engine.conversationId == engineConversationIdAtStart &&
          identical(currentTask, taskAtStart) &&
          currentTask?.id == taskIdAtStart &&
          identical(ConversationsDao.getCachedById(convId), conv) &&
          conv.mutationEpoch == mutationEpochAtStart &&
          _startingScopes.contains(effectiveScope) == startingAtStart;
    }

    void releaseCompactLock() {
      if (!identical(_compactTokens[effectiveScope], compactToken)) return;
      _compactTokens.remove(effectiveScope);
      if (_stateForScope(effectiveScope)?.isCompacting ?? false) {
        _updateScopeState(
            effectiveScope, (s) => s.copyWith(isCompacting: false));
      }
    }

    // 加锁 + UI 提示。锁由 token 保护，旧压缩结束时不会清掉新压缩的锁。
    _updateScopeState(effectiveScope, (s) => s.copyWith(isCompacting: true));

    try {
      // 摘要与 rolledUp 标记的写入仍由 isContextCurrent 复核。
      final summary = await engine.summarizeRolling(
        previousSummary: conv.rollingSummary,
        facts: facts,
      );

      // R1: 每个 await 后都复核 scope、engine、任务代际和缓存对象身份。
      // 任一项变化都不能把旧摘要写进新会话或新 engine 的历史。
      if (!isContextCurrent()) {
        agentLogger.warn('AgentNotifier', '压缩期间会话或任务已变更，放弃本次摘要');
        return null;
      }
      if (summary == null || summary.isEmpty) {
        agentLogger.warn('AgentNotifier', '对话压缩未产生摘要（AI 返回空或失败）');
        return null;
      }

      // 整体写入滚动摘要 + 标记被吸收消息。先保存精确快照，upsert 失败时
      // 回滚共享对象，避免 UI/缓存显示一份数据库从未接收过的摘要。
      final previousRollingSummary = conv.rollingSummary;
      final previousRolledUp = toCompact.map((m) => m.rolledUp).toList();
      conv.rollingSummary = summary;
      for (final m in toCompact) {
        m.rolledUp = true;
      }
      // 压缩不改 updatedAt（不把会话顶到历史列表前排）。
      try {
        await ConversationsDao.upsert(conv);
      } catch (_) {
        // 回滚只关心“这份会话快照是否仍是我改动的那份”。不能绑定 scope 的
        // compactToken：同 host 另一个会话的新压缩会替换 token，旧会话失败
        // 时若不回滚，缓存里会留下数据库从未接收的摘要与 rolledUp 标记。
        // 不能用 updatedAt 身份比较：并发 append 会改它，导致该回滚被跳过。
        if (identical(ConversationsDao.getCachedById(convId), conv) &&
            conv.rollingSummary == summary) {
          conv.rollingSummary = previousRollingSummary;
          for (var i = 0; i < toCompact.length; i++) {
            toCompact[i].rolledUp = previousRolledUp[i];
          }
        }
        rethrow;
      }

      // upsert 也可能与切换/删除/新任务交错，落库后仍须再次确认上下文。
      if (!isContextCurrent()) {
        agentLogger.warn('AgentNotifier', '压缩落库期间会话或任务已变更，放弃同步');
        return null;
      }

      // 同步引擎内存历史：滚动摘要 + 未吸收消息，使后续 AI 调用使用压缩后的内容
      _syncEngineHistoryAfterCompact(effectiveScope, convId);

      // 度量按落地的真实摘要重算（门控用的是保守上界，两者不同要如实记录）：
      // 迟滞基线必须是这个真实读数，否则下一次压缩拿虚高的基线一比就误判成
      // 「又涨回来了」，迟滞带形同虚设。
      final actualAfterConvTokens =
          TokenEstimator.estimateHistory(conv.buildAiHistory());
      final actualAfter = actualAfterConvTokens + fixedOverhead;
      final sections = splitSummary(summary);
      _postCompactOccupancy[convId] = actualAfter;
      // D8：累计增量压缩次数。只有 model 模式的增量轮才推进重建周期（进展区确实
      // 被模型改写了一次）；deterministic 轮不碰进展区，既不推进也不清零。重建后
      // 不重置进程计数——重建只是给进展区一次重新收敛的机会，之后的轮次仍按增量
      // 走，超过阈值再重建。
      final didRebuild = facts.needsRebuild;
      final modelMode = facts.modelInput.isNotEmpty;
      if (didRebuild) {
        _compactIncrementCount.remove(convId);
      } else if (modelMode) {
        _compactIncrementCount[convId] = incremental + 1;
      }
      agentLogger.info(
          'Compact',
          '压缩度量 scope=$effectiveScope conv=$convId 已落库'
          ' before=$before estAfter=$estimatedAfter after=$actualAfter'
          ' freed=${before - actualAfter} 候选=${toCompact.length}'
          ' 只读区=${sections.pinned.length} 进展区=${sections.progress.length}'
          ' 模式=${facts.modelInput.isEmpty ? "deterministic" : "model"}'
          ' 重建=${didRebuild ? "yes" : "no"}'
          ' 发起=${trigger.name} 有 usage=$hasUsage');

      // D9：压缩可见性——把「这次压了什么、留下什么」落到会话里，而不是只进日志。
      // 追加到最后一个 assistant 消息的 events（复用 AgentEvent.info，不改协议），
      // 经 _persistAssistantCompletion 流入既有持久化通道。
      await _appendCompactNotice(effectiveScope, convId, conv, sections, facts,
          toCompact.length);

      // 更新 UI 状态（摘要横幅让用户感知压缩结果）
      final restored = ConversationsDao.getCachedById(convId);
      if (restored != null) {
        _updateScopeState(
            effectiveScope,
            (s) => s.copyWith(
                  chatItems: _chatItemsFromConversation(restored),
                  isCompacting: false,
                  summary: restored.rollingSummary,
                ));
      }
      return CompactOutcome(
        applied: true,
        beforeTokens: before,
        estimatedAfterTokens: actualAfter,
        freedTokens: before - actualAfter,
        estimated: !hasUsage,
        pinnedChars: sections.pinned.length,
        progressChars: sections.progress.length,
        absorbedMessages: toCompact.length,
        usedModel: facts.modelInput.isNotEmpty,
      );
    } catch (e) {
      agentLogger.error('AgentNotifier', '对话压缩失败: $e');
      if (isContextCurrent()) {
        _updateScopeState(
            effectiveScope,
            (s) => s.copyWith(
                isCompacting: false, error: '${L10n.str.compactFailed}: $e'));
      }
      return null;
    } finally {
      releaseCompactLock();
    }
  }

  /// D9：把本次压缩的可见说明追加到最后一个 assistant 消息。
  ///
  /// 复用 [AgentEvent.info]，不改协议；按事件内容（info + 同文本）去重，同一会话
  /// 两次压缩不会叠一堆相同说明。只读区/进展区的类别统计来自已经落库的摘要
  /// 分区 [sections]（与 D5 日志同源），数字不在 UI 文案里另算一遍。
  ///
  /// 纯可见性增强：失败只记日志，不向用户抛错，也不阻断压缩主流程（R8 唯一
  /// 允许的静默 catch 是幂等重试——这里是「可见性丢了，摘要和 rolledUp 已经
  /// 落库，不重试也安全」）。
  Future<void> _appendCompactNotice(
    String scopeId,
    String convId,
    Conversation conv,
    SummarySections sections,
    CompactionFacts facts,
    int absorbedCount,
  ) async {
    final pinnedLineCount =
        sections.pinned.split(RegExp(r'\r?\n')).where((l) => l.trim().isNotEmpty).length;
    // 进展区字符数，取整成 kB 展示（中文 1 字 = 1 字符）
    final progressKb = (sections.progress.length / 1000).toStringAsFixed(1);
    // 重建模式由 D8 决定，作为文案参数传入（gen-l10n 不支持 bool 占位符）。
    // 用 UiText 提供当前语言的模式词（中/英为主，其余语言回退英文）。
    final notice = L10n.str.compactNotice(
      absorbedCount,
      pinnedLineCount,
      progressKb,
      facts.needsRebuild
          ? UiText.t('全量重建', 'Full rebuild')
          : UiText.t('增量', 'Incremental'),
    );

    // 找最后一个 assistant 消息作为落点：事件挂在它身上，用户看到的就是
    // 「这条 AI 消息下面有一段压缩说明」
    final convIdSafe =
        _registry.isActive(scopeId) ? state.conversationId : _registry.getState(scopeId)?.conversationId;
    if (convIdSafe != convId) {
      agentLogger.warn('Persist', '压缩说明跳过：scope 会话已切换到 $convIdSafe，不回写 $convId');
      return;
    }
    final messages = conv.messages;
    ConvMessage? target;
    for (final m in messages.reversed) {
      if (m.role == 'assistant') {
        target = m;
        break;
      }
    }
    if (target == null) {
      agentLogger.warn('Persist', '压缩说明跳过：会话无 assistant 消息可挂载');
      return;
    }
    // 持久化通道（updateLastAssistantContent）只写会话最后一条消息，且要求它是
    // assistant：目标恰好是最后一条才落得进库。末尾是 user 消息（用户刚输入、
    // AI 未回复）时直接跳过挂载——硬挂只写进内存缓存，重启即丢，还制造
    // 「UI 显示数据库从未接收的说明」的分裂（正是下方回滚要防的场景）。
    if (!identical(target, messages.last)) {
      agentLogger.warn('Persist', '压缩说明跳过：会话末尾不是 assistant 消息，无法经既有通道落库');
      return;
    }
    final noticeEvent = AgentEvent.info(notice);
    final events = target.events ?? [];
    if (events.any((e) => e.type == AgentEventType.info && e.text == notice)) {
      return;
    }
    final merged = [...events, noticeEvent];
    final finalTarget = target;
    // 用 copyWith 就地更新缓存对象（不重建消息列表，避免整表替换）
    final updatedMsg = ConvMessage.create(
      role: finalTarget.role,
      content: finalTarget.content,
      events: merged,
      command: finalTarget.command,
      commandSuccess: finalTarget.commandSuccess,
      rolledUp: finalTarget.rolledUp,
    );
    final idx = messages.indexOf(finalTarget);
    messages[idx] = updatedMsg;
    try {
      await _persistAssistantCompletion(
        scopeId,
        updatedMsg.content,
        events: merged,
      );
    } catch (e) {
      agentLogger.warn('Persist', '压缩说明落库失败（不影响压缩结果）: $e');
      // 回滚缓存中的事件挂载，避免 UI 显示数据库从未接收的说明
      messages[idx] = finalTarget;
    }
  }

  /// 净收益门控用的摘要长度上界：代码只读区 + 提示词要求的进展长度。
  ///
  /// 只读区取 `min(预算, 旧摘要 + 本轮新抽取)`：mergePinned 只会截到预算，再往上估
  /// 就是把一个到不了的长度算进成本。进展区取 [AgentEngine.progressSoftTargetChars]，
  /// 与提示词里要求模型写的长度是同一个数——门控和提示词必须按同一个长度算账，否则
  /// 出现「门控估 800、模型写 3000」时，压缩后占用不降反升，基线倒退，下一轮又白烧
  /// 一次。门控因此仍偏保守（模型通常写得更短），但不会保守到失真。
  ///
  /// D8 重建与增量的摘要长度上界相同（都按「模型重写一整份进展」算），门控不在
  /// 重建/增量之间分叉——门控只估「这轮吸收能否净省」，重建与否是执行层面的选择。
  String _plannedSummaryUpperBound(Conversation conv, CompactionFacts facts) {
    final previous = splitSummary(conv.rollingSummary);
    final pinnedCeiling =
        (previous.pinned.length + facts.renderPinned().length)
            .clamp(0, AgentEngine.maxPinnedChars);
    final progressChars = facts.modelInput.isEmpty
        ? previous.progress.length
        : AgentEngine.progressSoftTargetChars;
    if (pinnedCeiling == 0 && progressChars == 0) return '';
    // 结构开销（标题行 + 空行）按实际渲染的两个标题算，够覆盖 join 的误差
    return List.filled(pinnedCeiling + progressChars + 20, '事').join();
  }

  /// D8 重建时的替换输入窗口：非 system 消息全量（含早前已 rolledUp 的原文），
  /// 让模型给你一整份进展。返回空表示没有可用窗口（理论不可能，退回增量）。
  List<ConvMessage> _rebuildWindowFor(Conversation conv) =>
      conv.messages.where((m) => m.role != 'system').toList(growable: false);

  /// D8：每累计多少次增量压缩做一次全量重建（进展区重新收敛）。
  static const int _compactIncrementRebuildThreshold = 5;

  /// D8：进展区占满 [AgentEngine.maxProgressChars] 的这个比例时提前重建，
  /// 避免 append 的「最老行淘汰」在高水位反复触发、老进展整版被挤掉。
  static const double _compactRebuildProgressRatio = 0.8;

  /// 压缩后同步引擎内存历史：与恢复会话共用 buildAiHistory 口径
  void _syncEngineHistoryAfterCompact(String scopeId, String convId) {
    final engine = _registry.getEngine(scopeId);
    if (engine == null) return;
    final conv = ConversationsDao.getCachedById(convId);
    if (conv == null) return;
    engine.restoreHistory(conv.buildAiHistory());
  }

  @override
  void dispose() {
    // R2: 与 removeTab/switchTab 一致，dispose 时也先固化各 scope 的流式正文，
    // 再做清回调/cancel。顺序不能反：clear 回调后 cancelTask 的 onCompleted 为空，
    // 后面的 _reducer.dispose 会直接丢弃未固化的 streamingContent。
    for (final scopeId in _registry.scopeIds.toList()) {
      _flushStreamingToContent(scopeId);
    }
    // R2: 先清空所有回调，再 cancelTask，防止 cancelTask 触发的 onTaskUpdated 写已 disposed 的 state
    for (final engine in _registry.engines) {
      _clearEngineCallbacks(engine);
      engine.cancelTask();
      // R2: 清理工具资源（如文件同步的 watcher 和 timer）
      engine.disposeTools();
    }
    _startingScopes.clear();
    _startingConversations.clear();
    _cancelRequestedScopes.clear();
    _startTaskTokens.clear();
    _compactTokens.clear();
    _registry.dispose();
    _reducer.dispose();
    _logUnsubscribe?.call();
    super.dispose();
  }
}

/// Provider
final agentProvider = StateNotifierProvider<AgentNotifier, AgentState>((ref) {
  return AgentNotifier();
});
