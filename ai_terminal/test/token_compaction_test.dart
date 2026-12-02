import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/models/agent_memory.dart';
import 'package:ai_terminal/models/ai_endpoint.dart';
import 'package:ai_terminal/models/ai_model_config.dart';
import 'package:ai_terminal/models/chat_session.dart';
import 'package:ai_terminal/models/conversation.dart';
import 'package:ai_terminal/models/token_usage.dart';
import 'package:ai_terminal/providers/agent_provider.dart';
import 'package:ai_terminal/services/agent_engine.dart';
import 'package:ai_terminal/services/ai_service.dart';
import 'package:ai_terminal/services/compaction_facts.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/history_policy.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/utils/tool_call_accumulator.dart';

/// O7 token 化压缩测试：token 阈值、滚动摘要、pinned 事实、旧数据兼容。
///
/// provider 路径用最小成功 Database 承接 upsert；落库失败时回滚缓存并
/// surface 错误的行为由 agent_persistence_regression_test 覆盖。

/// 按脚本应答的 AI provider：String → 分两块流式返回；Exception → 抛出。
/// 记录每次收到的 prompt，供断言滚动合并输入。
class _ScriptedAIProvider implements AIProvider {
  _ScriptedAIProvider(this.responses);

  final List<Object> responses;
  final List<String> prompts = [];
  int calls = 0;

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
    prompts.add(prompt);
    final r =
        responses[calls < responses.length ? calls : responses.length - 1];
    calls++;
    if (r is Exception) throw r;
    if (r is Stream<String>) return r;
    final text = r as String;
    final mid = text.length ~/ 2;
    return Stream.fromIterable([text.substring(0, mid), text.substring(mid)]);
  }
}

AIModelConfig _makeConfig({int contextWindow = 0}) => AIModelConfig.create(
      id: 'test',
      provider: 'openai',
      name: 'Test Model',
      apiKey: 'test-key',
      baseUrl: 'https://test.example.com/v1',
      modelName: 'test-model',
      maxTokens: 4096,
      contextWindow: contextWindow,
    );

AgentEngine _makeEngine(AIProvider ai, {int contextWindow = 0}) => AgentEngine(
      aiProvider: ai,
      modelConfig: _makeConfig(contextWindow: contextWindow),
      memory: AgentMemory(),
      hostId: 'h-comp',
    );

/// 用真实消息走一遍抽取器：短 user 消息自然进只读区，两种角色都进模型输入。
CompactionFacts _facts(List<({String role, String content})> msgs) =>
    CompactionFacts.extract([
      for (final m in msgs) ConvMessage.create(role: m.role, content: m.content),
    ]);

Conversation _makeConv(int messageCount,
    {String id = 'c-comp', String content = '你好'}) {
  final conv = Conversation.create(id: id, hostId: 'h-comp', title: 't');
  for (int i = 0; i < messageCount; i++) {
    conv.addMessage(ConvMessage.create(
      role: i.isEven ? 'user' : 'assistant',
      content: '$content $i',
    ));
  }
  return conv;
}

class _TestNotifier extends AgentNotifier {
  void setStateForTest(AgentState s) {
    state = s;
  }
}

/// 与 provider 的落点规则一致：压缩说明挂在最后一个 assistant 消息上。
ConvMessage? _lastAssistantMessage(Conversation conv) {
  for (final m in conv.messages.reversed) {
    if (m.role == 'assistant') return m;
  }
  return null;
}

/// 成功写库的最小 Database：本组只验证压缩逻辑，落库失败回滚由
/// agent_persistence_regression_test 覆盖。
class _OkDatabase implements Database {
  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) async =>
      1;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    if (!L10n.isReady) {
      L10n.setup(AppLocalizationsZh());
    }
  });

  group('Conversation token 口径', () {
    test('同字符数中英文 token 估算差 3 倍以上（字符阈值的病灶）', () {
      final cjk = Conversation.create(id: 'a', hostId: 'h', title: 't')
        ..addMessage(ConvMessage.create(role: 'user', content: '中' * 4000));
      final ascii = Conversation.create(id: 'b', hostId: 'h', title: 't')
        ..addMessage(ConvMessage.create(role: 'user', content: 'a' * 4000));
      expect(cjk.totalTokens, greaterThan(ascii.totalTokens * 3));
    });

    test('rolledUp 消息不计入 token，滚动摘要只计一次', () {
      final conv = _makeConv(4, content: 'x' * 400);
      final before = conv.totalTokens;
      conv.messages[0].rolledUp = true;
      conv.messages[1].rolledUp = true;
      conv.rollingSummary = '摘要' * 10;
      final after = conv.totalTokens;
      expect(after, lessThan(before));
      // 剩余 2 条原文 + 1 条摘要消息（各 +4 结构开销）
      expect(after, greaterThan(200));
    });

    test('needsCompaction：中文内容按 token 提前触发，英文同字符数不触发', () {
      final cjk = _makeConv(2, content: '中' * 150);
      final ascii = _makeConv(2, content: 'a' * 150);
      expect(cjk.needsCompaction(tokenThreshold: 200), isTrue);
      expect(ascii.needsCompaction(tokenThreshold: 200), isFalse);
    });

    test('needsCompaction：轮次兜底仅在显式传入时生效，rolledUp 与旧摘要不计轮次',
        () {
      final conv = _makeConv(40);
      expect(conv.needsCompaction(tokenThreshold: 1 << 30, roundThreshold: 20),
          isTrue);
      // 不传 roundThreshold：轮数再多也不因轮次触发（窗口比例才是主判据）
      expect(conv.needsCompaction(tokenThreshold: 1 << 30), isFalse);
      for (final m in conv.messages) {
        m.rolledUp = true;
      }
      expect(conv.needsCompaction(tokenThreshold: 1 << 30, roundThreshold: 20),
          isFalse);
      final legacy = _makeConv(40);
      for (final m in legacy.messages) {
        m.summary = '旧摘要';
      }
      expect(
          legacy.needsCompaction(tokenThreshold: 1 << 30, roundThreshold: 20),
          isFalse);
    });
  });

  group('buildAiHistory 重建口径', () {
    test('滚动摘要注入首条，rolledUp 跳过，system 跳过', () {
      final conv = _makeConv(4);
      conv.messages
          .insert(0, ConvMessage.create(role: 'system', content: '系统提示'));
      conv.rollingSummary = '【关键事实】\n- Ubuntu 22.04';
      conv.messages[1].rolledUp = true;
      conv.messages[2].rolledUp = true;
      final history = conv.buildAiHistory();
      expect(history.length, 3);
      expect(history.first.role, 'user');
      expect(history.first.content, contains('【早期对话摘要】'));
      expect(history.first.content, contains('Ubuntu 22.04'));
      expect(history[1].content, '你好 2');
      expect(history[2].content, '你好 3');
    });

    test('旧逐条 summary 兼容：未 rolledUp 的消息用 effectiveContent', () {
      final conv = _makeConv(2);
      conv.messages[0].summary = '早期压缩摘要';
      final history = conv.buildAiHistory();
      expect(history[0].content, '早期压缩摘要');
      expect(history[1].content, '你好 1');
    });

    test('无摘要时与旧行为一致：全部非 system 原文', () {
      final conv = _makeConv(3);
      final history = conv.buildAiHistory();
      expect(history.length, 3);
      expect(history.every((m) => m.content.startsWith('你好')), isTrue);
    });

    test('rolledUp 默认 false，create 可显式指定', () {
      expect(ConvMessage.create(role: 'user', content: 'x').rolledUp, isFalse);
      expect(
          ConvMessage.create(role: 'user', content: 'x', rolledUp: true)
              .rolledUp,
          isTrue);
    });
  });

  group('AgentEngine.summarizeRolling', () {
    test('空输入不调 AI 直接返回 null', () async {
      final ai = _ScriptedAIProvider(['x']);
      final engine = _makeEngine(ai);
      expect(await engine.summarizeRolling(facts: const CompactionFacts()),
          isNull);
      expect(ai.calls, 0);
      engine.cancelTask();
    });

    test('prompt 带上轮只读区与进展区，模型输出并入两段', () async {
      final ai = _ScriptedAIProvider(
          ['【新增事实】\n- Ubuntu 22.04\n【对话进展】\n- 已安装 nginx']);
      final engine = _makeEngine(ai);
      final result = await engine.summarizeRolling(
        previousSummary: '【关键事实】\n- 主机名 web1\n【对话进展】\n- 已登录 web1',
        facts: _facts([
          (role: 'user', content: '装 nginx'),
          (role: 'assistant', content: '完成'),
        ]),
      );
      // 旧只读区事实 + 模型提议的新事实 + 模型进展，三者都在
      expect(result, contains('主机名 web1'));
      expect(result, contains('Ubuntu 22.04'));
      expect(result, contains('已安装 nginx'));
      expect(result, startsWith(CompactionFacts.pinnedHeader));
      final prompt = ai.prompts.single;
      expect(prompt, contains('主机名 web1'));
      expect(prompt, contains('已登录 web1'));
      expect(prompt, contains('装 nginx'));
      expect(prompt, contains('不要复述'));
      engine.cancelTask();
    });

    test('首次压缩无已有进展时标注（无，首次压缩）', () async {
      final ai = _ScriptedAIProvider(['【对话进展】\n- 干活']);
      final engine = _makeEngine(ai);
      await engine.summarizeRolling(
          facts: _facts([(role: 'user', content: 'x')]));
      expect(ai.prompts.single, contains('首次压缩'));
      engine.cancelTask();
    });

    test('去掉 markdown 代码块包裹', () async {
      final ai = _ScriptedAIProvider(['```\n【对话进展】\nx\n```']);
      final engine = _makeEngine(ai);
      // 直接给模型输入，不带只读区：本例只看围栏剥离
      final result = await engine.summarizeRolling(
          facts: const CompactionFacts(
              modelInput: [CompactionInput(role: 'user', content: 'x')]));
      expect(result, '【对话进展】\nx');
      engine.cancelTask();
    });

    test('模型完全不配合时，代码抽取的事实仍在摘要里', () async {
      // 模型不按格式输出：整段被当作进展，只读区靠代码独立成立
      final ai = _ScriptedAIProvider(['好的，我把刚才的内容总结一下。']);
      final engine = _makeEngine(ai);
      final result = await engine.summarizeRolling(
          facts: _facts([(role: 'user', content: '只用 nginx，不要重启机器')]));
      expect(result, startsWith(CompactionFacts.pinnedHeader));
      expect(result, contains('只用 nginx，不要重启机器'));
      engine.cancelTask();
    });

    test('全是观测/状态消息时不烧 AI，只确定性并入事实与旧进展', () async {
      final ai = _ScriptedAIProvider(['不该被调用']);
      final engine = _makeEngine(ai);
      final result = await engine.summarizeRolling(
        previousSummary: '【对话进展】\n- 已在排查 nginx',
        facts: CompactionFacts.extract([
          ConvMessage.create(
            role: 'user',
            content: '观测: 命令执行失败\n输出:\nJob failed',
            events: [
              AgentEvent.result(
                commandId: 'c1',
                success: false,
                command: 'systemctl restart nginx',
                exitCode: 1,
              ),
            ],
          ),
        ]),
      );
      expect(ai.calls, 0);
      expect(result, contains('systemctl restart nginx'));
      expect(result, contains('已在排查 nginx'));
      engine.cancelTask();
    });

    test('进展区超发按预算截断，只读事实不受影响且总量有硬上限', () async {
      final ai = _ScriptedAIProvider(['【对话进展】\n${'长' * 5000}']);
      final engine = _makeEngine(ai);
      final result = await engine.summarizeRolling(
          facts: _facts([(role: 'user', content: '不要重启机器')]));
      expect(result!.length, lessThanOrEqualTo(4000));
      expect(result, startsWith(CompactionFacts.pinnedHeader));
      expect(result, contains('不要重启机器'));
      engine.cancelTask();
    });

    test('流式摘要达到预算后停止消费，不再拉取后续块', () async {
      var thirdChunkProduced = false;
      var streamCancelled = false;
      Stream<String> oversizedStream() async* {
        try {
          yield '【对话进展】\n';
          yield '长' * 2000;
          thirdChunkProduced = true;
          yield '不应读取的后续内容';
        } finally {
          streamCancelled = true;
        }
      }

      final engine = _makeEngine(_ScriptedAIProvider([oversizedStream()]));
      final result = await engine.summarizeRolling(
          facts: const CompactionFacts(
              modelInput: [CompactionInput(role: 'user', content: 'x')]));
      expect(result, isNotNull);
      // 进展区预算比整块 yield 小，收满预算即停 → 长度必然远小于 2000
      expect(result!.length, lessThan(2000),
          reason: '进展区达到预算就必须停，不能收完整块');
      expect(result, startsWith('【对话进展】'));
      expect(thirdChunkProduced, isFalse, reason: '摘要达到上限后必须停止拉取网络流');
      expect(streamCancelled, isTrue, reason: '离开 await-for 时应取消上游订阅');
      engine.cancelTask();
    });

    test('AI 返回空 → null；AI 抛错 → null（调用方保持原状）', () async {
      final empty = _makeEngine(_ScriptedAIProvider(['   ']));
      expect(
          await empty.summarizeRolling(
              facts: _facts([(role: 'user', content: 'x')])),
          isNull);
      empty.cancelTask();
      final broken = _makeEngine(_ScriptedAIProvider([Exception('网络错误')]));
      expect(
          await broken.summarizeRolling(
              facts: _facts([(role: 'user', content: 'x')])),
          isNull);
      broken.cancelTask();
    });

    test('D8 增量：模型的新进展追加在旧进展后面', () async {
      final ai = _ScriptedAIProvider(['【对话进展】\n- 已签发证书']);
      final engine = _makeEngine(ai);
      final result = await engine.summarizeRolling(
        previousSummary: '【对话进展】\n- 已装 nginx',
        facts: _facts([(role: 'user', content: '签发证书')]),
      );
      // 旧进展（已装 nginx）与模型新进展（已签发证书）都在，旧的不被重写掉
      expect(result, contains('已装 nginx'));
      expect(result, contains('已签发证书'));
      expect(result!.indexOf('已装 nginx'), lessThan(result.indexOf('已签发证书')));
      engine.cancelTask();
    });

    test('D8 增量：模型重复已有进展时按行去重，不翻倍', () async {
      final ai = _ScriptedAIProvider(['【对话进展】\n- 已在排查 nginx\n- 装好了']);
      final engine = _makeEngine(ai);
      final result = await engine.summarizeRolling(
        previousSummary: '【对话进展】\n- 已在排查 nginx',
        facts: _facts([(role: 'user', content: '装好 nginx 了吗')]),
      );
      final progressPart = splitSummary(result).progress;
      final lines = progressPart.split('\n');
      expect(lines.where((l) => l.contains('已在排查 nginx')), hasLength(1));
      expect(lines, contains('装好了'));
      engine.cancelTask();
    });

    test('D8 重建：不带上一版进展（避免递归重写），模型进展即唯一进展', () async {
      final ai = _ScriptedAIProvider(
          ['【对话进展】\n- 全程重写的最终进展列表']);
      final engine = _makeEngine(ai);
      final result = await engine.summarizeRolling(
        previousSummary:
            '【对话进展】\n- 早期旧进展甲\n- 早期旧进展乙\n- 早期旧进展丙',
        facts: CompactionFacts(
          rebuildWindow: [
            ConvMessage.create(role: 'user', content: '旧消息一'),
            ConvMessage.create(role: 'assistant', content: '旧消息二'),
          ],
        ),
      );
      // 旧进展三行一笔勾销，只留模型重写的进展——重建就是要重新收敛一次
      expect(result, isNot(contains('早期旧进展甲')));
      expect(result, isNot(contains('早期旧进展乙')));
      expect(result, contains('全程重写的最终进展列表'));
      // 重建的模型输入应来自全量窗口（含早期消息），而不是本轮新增
      expect(ai.prompts.single, contains('旧消息一'));
      expect(ai.prompts.single, contains('旧消息二'));
      engine.cancelTask();
    });
  });

  group('压缩阈值按窗口比例', () {
    test('compactionTokenBudget = 上下文窗口 × 0.8', () {
      final engine = _makeEngine(_ScriptedAIProvider(['x']), contextWindow: 100000);
      expect(engine.compactionTokenBudget, 80000);
      engine.cancelTask();
    });

    test('未配置窗口时按默认窗口算，不再是写死的 16000', () {
      final engine = _makeEngine(_ScriptedAIProvider(['x']));
      expect(
          engine.compactionTokenBudget,
          (kDefaultContextWindow * HistoryPolicy.compactionTokenRatio).round());
      engine.cancelTask();
    });

    test('tokenOverride 用引擎上报占用，本地估算低读数不再误判不触发', () {
      final conv = _makeConv(2, content: '中' * 150);
      final threshold =
          (kDefaultContextWindow * HistoryPolicy.compactionTokenRatio).round();
      expect(conv.needsCompaction(tokenThreshold: threshold), isFalse);
      expect(
          conv.needsCompaction(
              tokenThreshold: threshold, tokenOverride: threshold),
          isTrue);
    });

    test('contextTokenOccupancy 无 usage 时回退到历史估算', () {
      final engine = _makeEngine(_ScriptedAIProvider(['x']));
      engine.restoreHistory([
        ChatMessage.create(role: 'user', content: '中' * 3000),
      ]);
      expect(engine.contextTokenOccupancy, greaterThan(0));
      engine.cancelTask();
    });
  });

  group('AgentNotifier.compact 滚动压缩', () {
    late _TestNotifier notifier;
    late _ScriptedAIProvider ai;
    late Conversation conv;

    setUp(() {
      ConversationsDao.databaseOverride = _OkDatabase();
      ai = _ScriptedAIProvider(['【关键事实】\n- Ubuntu 22.04\n【对话进展】\n- 已装 nginx']);
      notifier = _TestNotifier();
      notifier.switchTab('t-comp', hostId: 'h-comp');
      notifier.init(modelConfig: _makeConfig(), aiProvider: ai);
      conv = _makeConv(20);
      ConversationsDao.cacheOnly(conv);
      notifier
          .setStateForTest(notifier.state.copyWith(conversationId: conv.id));
    });

    tearDown(() {
      ConversationsDao.databaseOverride = null;
      notifier.dispose();
    });

    test('成功压缩：滚动摘要写入 + 早期消息标记 rolledUp + 最近 6 轮保留', () async {
      await notifier.compact('t-comp', CompactTrigger.manual);
      expect(conv.rollingSummary, contains('Ubuntu 22.04'));
      // 20 条 - 保留 12 条 = 前 8 条被吸收
      for (int i = 0; i < 8; i++) {
        expect(conv.messages[i].rolledUp, isTrue, reason: '消息 $i 应被吸收');
      }
      for (int i = 8; i < 20; i++) {
        expect(conv.messages[i].rolledUp, isFalse, reason: '消息 $i 应保留原文');
      }
      expect(notifier.state.isCompacting, isFalse);
      expect(notifier.state.error, isNull);
    });

    // 以下三条验证的是压缩机制本身，与「这次值不值得压」无关，因此显式用
    // manual：自动路径在这么小的会话上会被净收益门控直接跳过（正是期望行为，
    // 由下面的门控用例单独覆盖）。
    test('二次压缩把已有摘要传给 AI 滚动合并', () async {
      conv.rollingSummary = '【关键事实】\n- 主机名 web1';
      await notifier.compact('t-comp', CompactTrigger.manual);
      expect(ai.prompts.last, contains('主机名 web1'));
      expect(conv.rollingSummary, contains('Ubuntu 22.04'));
    });

    test('AI 返回空：不标记、不写摘要、无错误残留', () async {
      final emptyAi = _ScriptedAIProvider(['']);
      notifier.init(modelConfig: _makeConfig(), aiProvider: emptyAi);
      await notifier.compact('t-comp', CompactTrigger.manual);
      expect(conv.rollingSummary, isNull);
      expect(conv.messages.every((m) => !m.rolledUp), isTrue);
      expect(notifier.state.isCompacting, isFalse);
      expect(notifier.state.error, isNull);
    });

    test('消息数不足保留窗口：不触发 AI', () async {
      final small = _makeConv(12);
      ConversationsDao.cacheOnly(small);
      notifier
          .setStateForTest(notifier.state.copyWith(conversationId: small.id));
      await notifier.compact('t-comp');
      expect(ai.calls, 0);
      expect(small.rollingSummary, isNull);
    });

    test('isCompacting 并发锁：压缩进行中再次调用直接返回', () async {
      notifier.setStateForTest(notifier.state.copyWith(isCompacting: true));
      await notifier.compact('t-comp');
      expect(ai.calls, 0);
    });

    test('旧逐条 summary 消息并入滚动摘要（输入用 effectiveContent）', () async {
      conv.messages[0].summary = '旧机制摘要内容';
      await notifier.compact('t-comp', CompactTrigger.manual);
      expect(ai.prompts.last, contains('旧机制摘要内容'));
      expect(conv.messages[0].rolledUp, isTrue);
    });
  });

  group('净收益门控与迟滞带', () {
    late _TestNotifier notifier;
    late _ScriptedAIProvider ai;

    setUp(() {
      ConversationsDao.databaseOverride = _OkDatabase();
      ai = _ScriptedAIProvider(['【关键事实】\n- Ubuntu 22.04\n【对话进展】\n- 已装 nginx']);
      notifier = _TestNotifier();
      notifier.switchTab('t-gate', hostId: 'h-gate');
      notifier.init(modelConfig: _makeConfig(), aiProvider: ai);
    });

    tearDown(() {
      ConversationsDao.databaseOverride = null;
      notifier.dispose();
    });

    void useConv(Conversation conv) {
      ConversationsDao.cacheOnly(conv);
      notifier.setStateForTest(notifier.state.copyWith(conversationId: conv.id));
    }

    test('小会话自动压缩：跳过而非失败，锁与 error 干净', () async {
      useConv(_makeConv(20, id: 'c-gate-benefit'));
      final outcome = await notifier.compact('t-gate');
      expect(outcome, isNotNull);
      expect(outcome!.applied, isFalse);
      expect(outcome.skipReason, CompactSkipReason.noBenefit);
      // 候选 8 条 × '你好 N' 的原文本来就比摘要上界短，收益必为负
      expect(outcome.freedTokens, lessThanOrEqualTo(0));
      expect(outcome.absorbedMessages, 8);
      expect(ai.calls, 0, reason: '门控必须在调用模型之前生效');
      expect(notifier.state.isCompacting, isFalse);
      expect(notifier.state.error, isNull, reason: '跳过不是失败（R5）');
    });

    test('腾不出下限但用户主动要求：manual 照样执行', () async {
      useConv(_makeConv(20, id: 'c-gate-manual'));
      expect((await notifier.compact('t-gate'))!.applied, isFalse);
      final outcome =
          await notifier.compact('t-gate', CompactTrigger.manual);
      expect(outcome!.applied, isTrue);
      expect(ai.calls, 1);
      expect(notifier.state.error, isNull);
    });

    test('占用达窗口规模：自动压缩执行并给出度量', () async {
      // 40 条 × 3000 汉字 ≈ 10 万 token，默认 262144 窗口。候选 28 条约 8.4 万
      // token，摘要上界才 1 千出头 → 收益远超 10% 下限，门控必须放行。
      useConv(_makeConv(40, id: 'c-gate-big', content: '中' * 3000));
      final outcome = await notifier.compact('t-gate');
      expect(outcome!.applied, isTrue);
      expect(outcome.freedTokens,
          greaterThanOrEqualTo((262144 * 0.10).round()));
      expect(outcome.estimated, isTrue, reason: '无 usage 读数时按估算口径标注');
      expect(outcome.progressChars, greaterThan(0));
      expect(notifier.state.error, isNull);
    });

    test('迟滞带：上次压缩后增长不足一个带时跳过，超过带才再压', () async {
      // 40 条 × 3600 汉字。首轮压掉 28 条 → 基线 ≈ 12 条保留原文 ≈ 4.3 万。
      final conv = _makeConv(40, id: 'c-gate-cooldown', content: '中' * 3600);
      useConv(conv);
      final first = await notifier.compact('t-gate');
      expect(first!.applied, isTrue);
      final callsAfterFirst = ai.calls;
      final baseline = first.estimatedAfterTokens;

      // 只加 8 条短消息：占用几乎没涨（远低于迟滞带 5.2 万），但候选窗口这次
      // 轮到那批 3600 字的旧原文（≈ 2.9 万 token）——净收益仍然达标。于是
      // 「收益够但刚压完」这一格被迟滞带独占，白烧的那次模型调用被省下。
      for (var i = 0; i < 8; i++) {
        conv.addMessage(ConvMessage.create(role: 'user', content: '继续 $i'));
      }
      final second = await notifier.compact('t-gate');
      expect(second!.applied, isFalse);
      expect(second.skipReason, CompactSkipReason.cooldown);
      expect(second.freedTokens,
          greaterThanOrEqualTo((262144 * 0.10).round()),
          reason: '收益本身达标，挡住它的必须是迟滞带而不是净收益');
      expect(second.beforeTokens - baseline,
          lessThan((262144 * 0.20).round()));
      expect(ai.calls, callsAfterFirst);
      expect(notifier.state.isCompacting, isFalse);
      expect(notifier.state.error, isNull);

      // 涨过一条带之后放行：迟滞是「再等等」，不是「一个会话只压一次」
      for (var i = 0; i < 16; i++) {
        conv.addMessage(
            ConvMessage.create(role: 'user', content: '中' * 3600));
      }
      expect((await notifier.compact('t-gate'))!.applied, isTrue);
      expect(ai.calls, greaterThan(callsAfterFirst));
    });

    test('迟滞带幅度必须高于净收益下限，否则门控永远命中不了', () {
      expect(HistoryPolicy.compactionCooldownRatio,
          greaterThan(HistoryPolicy.compactionMinBenefitRatio));
    });

    test('清空消息后清除迟滞基线：下次压缩不被永久负增长挡住', () async {
      final conv = _makeConv(40, id: 'c-gate-clear', content: '中' * 3000);
      useConv(conv);
      expect((await notifier.compact('t-gate'))!.applied, isTrue);
      await notifier.clearMessages();
      // 清空把占用打回 0，旧基线读数比它大得多；不清基线的话「增长 = before -
      // last」恒为负，这个会话此后每轮都被迟滞带挡住。
      for (var i = 0; i < 40; i++) {
        conv.addMessage(ConvMessage.create(
            role: i.isEven ? 'user' : 'assistant', content: '中' * 3000));
      }
      final again = await notifier.compact('t-gate');
      expect(again!.applied, isTrue);
    });

    test('D8 增量压满周期后触发一次全量重建', () async {
      // 每轮加 16 条长消息：单轮收益（≈5.7 万 token）越过净收益下限与迟滞带，
      // 5 轮增量都真正执行；第 6 轮计数到阈值，必须转成重建。
      final conv = _makeConv(40, id: 'c-d8-cycle', content: '中' * 3000);
      useConv(conv);
      for (var round = 0; round < 5; round++) {
        for (var i = 0; i < 16; i++) {
          conv.addMessage(ConvMessage.create(role: 'user', content: '中' * 3600));
        }
        final outcome = await notifier.compact('t-gate');
        expect(outcome?.applied ?? false, isTrue,
            reason: '第 ${round + 1} 轮增量压缩必须执行');
      }
      // 前 5 轮都是增量：提示词带上一版进展
      for (final p in ai.prompts.take(5)) {
        expect(p, contains('=== 已有对话进展 ==='));
        expect(p, isNot(contains('=== 完整对话 ===')));
      }
      // 第 6 轮：计数 = 5 → 重建。不带上一版进展；最早已 rolledUp 的原文
      // 重新进模型窗口（第 0 条 '你好 0' 首轮就已被吸收）
      for (var i = 0; i < 16; i++) {
        conv.addMessage(ConvMessage.create(role: 'user', content: '中' * 3600));
      }
      final rebuilt = await notifier.compact('t-gate');
      expect(rebuilt!.applied, isTrue);
      final lastPrompt = ai.prompts.last;
      expect(lastPrompt, contains('=== 完整对话 ==='));
      expect(lastPrompt, isNot(contains('=== 已有对话进展 ===')));
      // 重建窗口包含最早已被压缩的原文（第 0 条 40 条长消息之首），而不是只喂本轮
      // 新增——被 _clipMiddle 精简的长消息保留了「已精简中段」标记
      expect(lastPrompt, contains('已精简中段'),
          reason: '重建必须把早期已 rolledUp 的原文也送回模型（事实 F 的重建前提）');
    });

    test('D9 压缩说明 info 事件挂到最后一个 assistant 消息', () async {
      final conv =
          _makeConv(20, id: 'c-d9-notice', content: '正在排查 nginx');
      useConv(conv);
      final out = await notifier.compact('t-gate', CompactTrigger.manual);
      expect(out!.applied, isTrue);
      // _makeConv(20) 的末尾消息（index 19）就是 assistant，且是会话最后一条：
      // 说明经既有持久化通道（updateLastAssistantContent 只写最后一条）能落库。
      final lastAssistant = _lastAssistantMessage(conv)!;
      expect(lastAssistant.events, isNotEmpty);
      final notices = lastAssistant.events!
          .where((e) =>
              e.type == AgentEventType.info && (e.text ?? '').contains('压缩'))
          .toList();
      expect(notices, hasLength(1), reason: '一次压缩只追加一条说明');
      expect(notices.single.text, contains('原文仍在会话记录中'));
      expect(notices.single.text, contains('（增量）'),
          reason: '首轮未触发重建，模式标注应为增量');
    });

    test('D9 会话末尾不是 assistant 时跳过挂载，不制造内存/DB 分裂', () async {
      final conv =
          _makeConv(20, id: 'c-d9-skip', content: '正在排查 nginx');
      useConv(conv);
      final first = await notifier.compact('t-gate', CompactTrigger.manual);
      expect(first!.applied, isTrue);
      final beforeTexts =
          _lastAssistantMessage(conv)!.events!.map((e) => e.text).toList();

      // 末尾追加 10 条 user：最后一条 assistant（承载说明的落点）不再是会话最后
      // 一条消息，updateLastAssistantContent 写不进去 → 挂载必须跳过。
      for (var i = 0; i < 10; i++) {
        conv.addMessage(ConvMessage.create(role: 'user', content: '中' * 3600));
      }
      final second = await notifier.compact('t-gate', CompactTrigger.manual);
      expect(second!.applied, isTrue, reason: '压缩本身仍执行，只是说明被跳过');
      final afterTexts =
          _lastAssistantMessage(conv)!.events!.map((e) => e.text).toList();
      expect(afterTexts, beforeTexts,
          reason: '说明没落库就不该留在内存，UI 不能显示一份数据库从未接收的说明');
    });
  });
}
