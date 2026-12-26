import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/models/agent_memory.dart';
import 'package:ai_terminal/models/agent_model.dart';
import 'package:ai_terminal/models/agent_state.dart';
import 'package:ai_terminal/models/ai_model_config.dart';
import 'package:ai_terminal/models/chat_item.dart';
import 'package:ai_terminal/models/chat_session.dart';
import 'package:ai_terminal/models/token_usage.dart';
import 'package:ai_terminal/providers/agent_provider.dart';
import 'package:ai_terminal/services/agent_engine.dart';
import 'package:ai_terminal/services/ai_service.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/utils/tool_call_accumulator.dart';

/// WP3：Agent 状态机一致性验收测试。
///
/// 覆盖计划验收项：
/// (a) engine running/paused/启动窗口时 newSession/switchSession 被拒且状态未变；
/// (b) 连续流超时计数与成功后归零；
/// (c) noCommand 边界的计数语义；
/// (d) TerminationGuard 已终结后再调 _finishTask 不重复通知/记忆副作用；
/// (e) UI 终态走 resolveUiStatus 收口。
void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    if (!L10n.isReady) {
      L10n.setup(AppLocalizationsZh());
    }
  });

  group('WP3(a) 会话变更入口统一 busy 守卫', () {
    for (final status in const [
      AgentStatus.thinking,
      AgentStatus.executing,
      AgentStatus.paused,
    ]) {
      test('engine ${status.name} 时 newSession 被拒且状态不变', () async {
        final f = _makeProviderFixture('tab-new-${status.name}',
            engineStatus: status);
        final before = f.notifier.state;

        await f.notifier.newSession();

        expect(f.notifier.state.error, contains('请先停止'));
        expect(f.notifier.state.conversationId, before.conversationId);
        expect(f.notifier.state.status, before.status);
        expect(identical(f.notifier.state.chatItems, before.chatItems), isTrue);
      });

      test('engine ${status.name} 时 switchSession 被拒且状态不变', () async {
        final f = _makeProviderFixture('tab-switch-${status.name}',
            engineStatus: status);
        final before = f.notifier.state;

        await f.notifier.switchSession('conv-target');

        expect(f.notifier.state.error, contains('请先停止'));
        expect(f.notifier.state.conversationId, before.conversationId);
        expect(f.notifier.state.status, before.status);
        expect(identical(f.notifier.state.chatItems, before.chatItems), isTrue);
      });
    }

    test('启动窗口内 newSession 被拒且状态不变', () async {
      final f = _makeProviderFixture('tab-start-new');
      f.notifier.beginStartupForTesting('tab-start-new');
      final before = f.notifier.state;

      await f.notifier.newSession();

      expect(f.notifier.state.error, contains('请先停止'));
      expect(f.notifier.state.conversationId, before.conversationId);
      expect(identical(f.notifier.state.chatItems, before.chatItems), isTrue);
    });

    test('启动窗口内 switchSession 被拒且状态不变', () async {
      final f = _makeProviderFixture('tab-start-switch');
      f.notifier.beginStartupForTesting('tab-start-switch');
      final before = f.notifier.state;

      await f.notifier.switchSession('conv-target');

      expect(f.notifier.state.error, contains('请先停止'));
      expect(f.notifier.state.conversationId, before.conversationId);
      expect(identical(f.notifier.state.chatItems, before.chatItems), isTrue);
    });
  });

  group('WP3(b) AI 流超时连续计数', () {
    test('一次超时后成功：计数归零且任务完成', () async {
      final provider =
          _ScriptedAIProvider([null, _execResponse, _finishResponse]);
      final engine = _makeEngine(provider);
      final events = <AgentEvent>[];
      engine.onEvent = events.add;

      await engine
          .startTask('测试超时后重试成功', _NoopExecutor())
          .timeout(const Duration(seconds: 30));

      expect(provider.calls, greaterThan(1));
      expect(engine.currentTask?.status, AgentStatus.completed);
      expect(engine.aiStreamTimeoutRetriesForTesting, 0);
      expect(events.where((e) => e.type == AgentEventType.finish).length, 1);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('连续超时达到上限才失败：共 3 次调用后 failed', () async {
      final provider = _ScriptedAIProvider([null, null, null]);
      final engine = _makeEngine(provider);

      await engine
          .startTask('测试连续超时', _NoopExecutor())
          .timeout(const Duration(seconds: 30));

      // 第 1 次超时 → 计数 1 → 重试；第 2 次超时 → 计数 2 → 重试；
      // 第 3 次超时 → 2 < 2 为 false → 不再重试，任务 failed。
      expect(provider.calls, 3);
      expect(engine.currentTask?.status, AgentStatus.failed);
      expect(engine.aiStreamTimeoutRetriesForTesting,
          AgentEngine.maxAiStreamTimeoutRetriesForTesting);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('中间一次成功会归零：之后仍可再连续重试两次', () async {
      // 第 1 次超时（计数 1）→ 第 2 次成功且执行了命令 → 计数归零；
      // 第 3/4 次再连续超时（计数 1、2）→ 第 5 次成功 finish。
      // 若成功后没有归零，第 4 次超时时 2 < 2 不成立，任务会提前 failed。
      final provider = _ScriptedAIProvider([
        null,
        _execResponse,
        null,
        null,
        _finishResponse,
      ]);
      final engine = _makeEngine(provider);

      await engine
          .startTask('测试成功重置超时计数', _NoopExecutor())
          .timeout(const Duration(seconds: 40));

      expect(provider.calls, 5);
      expect(engine.currentTask?.status, AgentStatus.completed);
      expect(engine.aiStreamTimeoutRetriesForTesting, 0);
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('WP3(c) noCommand 重试阈值边界', () {
    test('边界与 _maxNoCommandRetries 一致：0..max-1 未耗尽，=max 即耗尽', () {
      expect(AgentEngine.maxNoCommandRetriesForTesting, 2);
      expect(AgentEngine.noCommandRetryExhaustedForTesting(0), isFalse);
      expect(AgentEngine.noCommandRetryExhaustedForTesting(1), isFalse);
      expect(AgentEngine.noCommandRetryExhaustedForTesting(2), isTrue);
      expect(AgentEngine.noCommandRetryExhaustedForTesting(3), isTrue);
    });

    test('AI 连续不返回动作：恰好到达到限阈值那次即 failed（不再多放行一次）',
        () async {
      final provider = _ScriptedAIProvider(List.filled(8, _noActionResponse));
      final engine = _makeEngine(provider);

      await engine
          .startTask('测试无命令重试', _NoopExecutor())
          .timeout(const Duration(seconds: 20));

      // 第 1 次无动作：计数 1 < 2 → 发继续提示；第 2 次无动作：计数 2 == 2
      // → 直接 failed。旧 `<=` 实现会多调用一次（calls == 3）。
      expect(provider.calls, 2);
      expect(engine.currentTask?.status, AgentStatus.failed);
    });
  });

  group('WP3(d) 终态守卫后不重复副作用', () {
    test('同一代际已终结后再调 _finishTask：不再发 finish / onCompleted', () async {
      final provider = _ScriptedAIProvider([_execResponse, _finishResponse]);
      final engine = _makeEngine(provider);
      final events = <AgentEvent>[];
      var completedCalls = 0;
      engine.onEvent = events.add;
      engine.onCompleted = (_) => completedCalls++;

      await engine
          .startTask('测试终态幂等', _NoopExecutor())
          .timeout(const Duration(seconds: 20));

      final finishBefore =
          events.where((e) => e.type == AgentEventType.finish).length;
      expect(finishBefore, 1);
      expect(completedCalls, greaterThan(0));
      expect(engine.completionSideEffectCountForTesting, 1);
      final completedCallsBefore = completedCalls;

      // 同一代际里把状态改成非终态（绕过 _finishTask 开头的状态早退），
      // 直接再调一次，必须由 TerminationGuard 的已终结判定挡住全部副作用。
      engine.setTaskStatusForTesting(AgentStatus.thinking);
      engine.finishTaskForTesting(success: true, summary: '重复调用');
      await Future<void>.delayed(Duration.zero);

      expect(events.where((e) => e.type == AgentEventType.finish).length,
          finishBefore);
      expect(completedCalls, completedCallsBefore);
      expect(engine.completionSideEffectCountForTesting, 1);
      expect(engine.currentTask?.status, AgentStatus.thinking,
          reason: 'guard 拒绝后不得再覆盖任务状态');
    });

    test('已是 completed 时再调 _finishTask：不产生任何副作用', () async {
      final provider = _ScriptedAIProvider([_execResponse, _finishResponse]);
      final engine = _makeEngine(provider);
      var completedCalls = 0;
      engine.onCompleted = (_) => completedCalls++;

      await engine
          .startTask('测试终态后再调', _NoopExecutor())
          .timeout(const Duration(seconds: 20));
      final before = completedCalls;

      engine.finishTaskForTesting(success: true, summary: '再次调用');
      await Future<void>.delayed(Duration.zero);

      expect(completedCalls, before);
      expect(engine.completionSideEffectCountForTesting, 1);
      expect(engine.currentTask?.status, AgentStatus.completed);
    });
  });

  group('WP3(e) UI 终态经 resolveUiStatus 收口', () {
    test('终态 task 更新记一次 resolveUiStatus，非终态不记', () async {
      final f = _makeProviderFixture('tab-ui-status');
      final engine = f.engine;
      final before = f.notifier.uiTerminalStatusDecisionsForTesting;

      engine.setTaskStatusForTesting(AgentStatus.thinking);
      engine.onTaskUpdated!(engine.currentTask!);
      expect(f.notifier.state.status, AgentStatus.thinking);
      expect(f.notifier.uiTerminalStatusDecisionsForTesting, before);

      engine.setTaskStatusForTesting(AgentStatus.failed);
      engine.onTaskUpdated!(engine.currentTask!);
      expect(f.notifier.state.status, AgentStatus.failed);
      expect(f.notifier.uiTerminalStatusDecisionsForTesting, before + 1);

      engine.setTaskStatusForTesting(AgentStatus.completed);
      engine.onTaskUpdated!(engine.currentTask!);
      expect(f.notifier.state.status, AgentStatus.completed);
      expect(f.notifier.uiTerminalStatusDecisionsForTesting, before + 2);
    });
  });
}

class _TestNotifier extends AgentNotifier {
  void setStateForTest(AgentState s) {
    state = s;
  }
}

class _ProviderFixture {
  _ProviderFixture(this.notifier, this.engine);
  final _TestNotifier notifier;
  final AgentEngine engine;
}

/// 构造已绑定 engine 回调的 notifier，并把 UI 状态重置成与引擎无关的 idle。
/// 这样 busy 判定只可能来自 engine / _startingScopes，排除 UI 状态干扰。
_ProviderFixture _makeProviderFixture(String scopeId,
    {AgentStatus engineStatus = AgentStatus.idle}) {
  final hostId = 'host-$scopeId';
  final notifier = _TestNotifier();
  notifier.switchTab(scopeId, hostId: hostId);
  final engine = AgentEngine(
    aiProvider: _NoCallAIProvider(),
    modelConfig: _makeConfig(),
    memory: AgentMemory(),
    hostId: hostId,
  );
  if (engineStatus != AgentStatus.idle) {
    engine.setTaskStatusForTesting(engineStatus);
  }
  notifier.registryForTesting.setEngine(scopeId, engine);
  // 第二次 switchTab 走 hasState 分支：_engine 指向我们注入的 engine，
  // 并调用 _setupEngineCallbacks 把 onTaskUpdated 绑定到 notifier。
  notifier.switchTab(scopeId, hostId: hostId);
  notifier.setStateForTest(AgentState(
    hostId: hostId,
    conversationId: 'conv-original',
    chatItems: [ChatItem(role: 'user', content: '原有内容')],
    status: AgentStatus.idle,
  ));
  return _ProviderFixture(notifier, engine);
}

AIModelConfig _makeConfig() => AIModelConfig.create(
      id: 'test',
      provider: 'openai',
      name: 'Test Model',
      apiKey: 'test-key',
      baseUrl: 'https://test.example.com/v1',
      modelName: 'test-model',
      maxTokens: 4096,
      contextWindow: 0,
    );

AgentEngine _makeEngine(_ScriptedAIProvider provider) => AgentEngine(
      aiProvider: provider,
      modelConfig: _makeConfig(),
      memory: AgentMemory(),
      maxSteps: 20,
      aiResponseTimeout: const Duration(milliseconds: 300),
    );

const _finishResponse =
    '思考: 结论: 完成\n现状: 已确认\n变更: 无\n建议: 无\n动作: finish\n';
const _execResponse = '思考: 执行确认\n动作: execute\n命令: echo hi\n';
const _noActionResponse = '思考: 我还在分析。\n';

/// 脚本化 AI provider：null 表示发出半截响应后永久挂起（等 watchdog 超时），
/// String 表示一次性完整响应。
class _ScriptedAIProvider implements AIProvider {
  _ScriptedAIProvider(this.script);

  final List<String?> script;
  int calls = 0;
  final List<StreamController<String>> _stuck = [];

  @override
  Future<Stream<String>> chatStream({
    required List<ChatMessage> history,
    required String prompt,
    required AIModelConfig config,
    String? systemPrompt,
    CancelToken? cancelToken,
    Duration? responseTimeout,
    List<Map<String, dynamic>>? tools,
    void Function(TokenUsage usage)? onUsage,
    void Function(String delta)? onReasoning,
    void Function(List<ToolCall> calls)? onToolCalls,
  }) async {
    final index = calls++;
    if (index >= script.length) {
      throw StateError('脚本外 AI 调用: calls=$calls');
    }
    final response = script[index];
    if (response == null) {
      // 用 controller 而非 async*：引擎 cancel() 时可立即取消。
      final controller = StreamController<String>();
      _stuck.add(controller);
      controller.add('思考: 写一半\n动作: execute\n命令: cat > /tmp/x.conf <<EOF\nkey=value\n');
      return controller.stream;
    }
    return Stream.value(response);
  }

  void dumpStuck() {
    for (final c in _stuck) {
      if (!c.isClosed) c.close();
    }
  }
}

class _NoCallAIProvider implements AIProvider {
  @override
  Future<Stream<String>> chatStream({
    required List<ChatMessage> history,
    required String prompt,
    required AIModelConfig config,
    String? systemPrompt,
    CancelToken? cancelToken,
    Duration? responseTimeout,
    List<Map<String, dynamic>>? tools,
    void Function(TokenUsage usage)? onUsage,
    void Function(String delta)? onReasoning,
    void Function(List<ToolCall> calls)? onToolCalls,
  }) async {
    throw StateError('测试不应触发 AI 调用');
  }
}

class _NoopExecutor implements CommandExecutor {
  @override
  bool get isConnected => true;

  @override
  Stream<String> get output => const Stream.empty();

  @override
  void execute(String command) {}

  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async =>
      CommandResult(
          stdout: '', stderr: '', exitCode: 0, duration: Duration.zero);

  @override
  Future<String> runOnce(String command,
          {Duration timeout = const Duration(seconds: 5)}) async =>
      '';

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async =>
      CommandResult(
          stdout: '', stderr: '', exitCode: 0, duration: Duration.zero);

  @override
  void writeToTerminal(String data) {}
}
