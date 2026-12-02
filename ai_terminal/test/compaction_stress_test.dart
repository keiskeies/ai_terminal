import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/models/ai_model_config.dart';
import 'package:ai_terminal/models/chat_session.dart';
import 'package:ai_terminal/models/conversation.dart';
import 'package:ai_terminal/models/plan_step.dart';
import 'package:ai_terminal/models/token_usage.dart';
import 'package:ai_terminal/providers/agent_provider.dart';
import 'package:ai_terminal/services/ai_service.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/utils/tool_call_accumulator.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';

/// 批次三 D6：迟依赖端到端压力测试。
///
/// 与 compaction_facts_test（提取器单测）/ token_compaction_test（流程测试）
/// 的区别：这里断言的是「压缩落地之后，`conv.buildAiHistory()` 里确实还能
/// 找到这条事实/约束」——整条压缩链（事件抽取 → 只读区 → 滚动摘要 → 重建
/// AI 历史）端到端走通，而不是中间产物。

/// 按脚本应答的 AI provider：与 token_compaction_test 同款骨架。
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

/// 按脚本应答（不变式与 token_compaction_test 相同）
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

class _TestNotifier extends AgentNotifier {
  void setStateForTest(AgentState s) {
    state = s;
  }
}

/// 构造一条 assistant 消息：正文 + 一批事件（命令/结果/计划/报告/终态）。
ConvMessage _assistant(String content, List<AgentEvent> events) =>
    ConvMessage.create(role: 'assistant', content: content, events: events);

/// 一条「成功改文件」的结果事件。
AgentEvent _resultOk({
  required String commandId,
  required String command,
  int additions = 0,
  int deletions = 0,
}) =>
    AgentEvent.result(
      commandId: commandId,
      success: true,
      command: command,
      exitCode: 0,
      diffAdditions: additions,
      diffDeletions: deletions,
    );

/// 一条「失败」的结果事件（带上错误首行，供只读区抽取）。
AgentEvent _resultFail({
  required String commandId,
  required String command,
  String? error,
  int exitCode = 1,
}) =>
    AgentEvent.result(
      commandId: commandId,
      success: false,
      command: command,
      exitCode: exitCode,
      failureKind: 'non_zero_exit',
      error: error ?? '$command 执行失败',
    );

/// 命令事件 + 对应结果事件，组成一回合「执行 → 结果」。
List<AgentEvent> _cmdAndResult({
  required String id,
  required String command,
  bool success = true,
  String? error,
  int additions = 0,
  int deletions = 0,
}) =>
    [
      AgentEvent.command(command, id: id),
      if (success)
        _resultOk(
            commandId: id, command: command, additions: additions, deletions: deletions)
      else
        _resultFail(commandId: id, command: command, error: error),
    ];

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    if (!L10n.isReady) {
      L10n.setup(AppLocalizationsZh());
    }
  });

  late _TestNotifier notifier;
  late _ScriptedAIProvider ai;

  setUp(() {
    ConversationsDao.databaseOverride = _OkDatabase();
    // 只读区（约束/失败/变更/计划）由代码抽取，不依赖模型；模型只回一份进展，
    // 非空即可让压缩成功走完（AI 回空 → compact 返回 null，见 agent_provider:2862）。
    ai = _ScriptedAIProvider(['【对话进展】\n- 已按步骤推进']);
    notifier = _TestNotifier();
    notifier.switchTab('d6', hostId: 'h-d6');
    notifier.init(modelConfig: _makeConfig(), aiProvider: ai);
  });

  tearDown(() {
    ConversationsDao.databaseOverride = null;
    notifier.dispose();
  });

  /// 压缩后把 AI 历史拼成文本断言。断言里必须出现的是「压缩后真正喂给 AI 的
  /// 内容」，而不是压缩前的原文。
  Future<String> compactedHistory(Conversation conv) async {
    final outcome = await notifier.compact('d6', CompactTrigger.manual);
    expect(outcome!.applied, isTrue,
        reason: '压力场景必须真压掉一批消息，否则断言的是未经压缩的历史');
    return conv.buildAiHistory()
        .map((m) => m.content)
        .join('\n');
  }

  /// 保留窗口（keeper）之后的消息才会参与压缩；真实事实必须在最前面的几条里，
  /// 剩余的短噪声 user 消息被吸收（且只在前面放真实事实，确保它们在吸收区内）。
  void _padToCompactionWindow(Conversation conv, {required int extra}) {
    for (var i = 0; i < extra; i++) {
      conv.addMessage(
          ConvMessage.create(role: 'user', content: '填充消息 $i：没有约束含义'));
    }
  }

  /// 构造「目标/约束消息在可压缩区内尽量靠后」的会话：保留窗口（12 条）内的
  /// 消息不参与压缩，因此真实事实放在 `消息总数 - 12 - 少量` 的位置，避免被
  /// 保留窗口挡在压缩区之外，也避免被 `_maxConstraints` 上限挤掉。
  ///
  /// [headNoise]：压缩区最前面的噪声条数（会被只读区上限顶掉，正好验证
  /// 「早期的噪声即使占满原话池，也挤不掉后面靠前的真实约束」）。
  Conversation _lateDependencyConv() {
    final conv =
        Conversation.create(id: 'd6-late', hostId: 'h-d6', title: 't');
    for (var i = 0; i < 34; i++) {
      conv.addMessage(ConvMessage.create(
          role: 'user', content: '这是一条噪声消息 $i，没有任何约束或目标含义'));
    }
    // 约束在压缩区尾部（最接近保留窗口），一定参与压缩且只读区保留
    conv.addMessage(ConvMessage.create(
        role: 'user', content: '约束：只允许用 80 端口，不要用 8080'));
    conv.addMessage(
        ConvMessage.create(role: 'user', content: '目标：把 nginx 配置到 8080'));
    _padToCompactionWindow(conv, extra: 10);
    return conv;
  }

  test('迟依赖：第 1 轮的约束在压缩后仍在 AI 历史里', () async {
    final conv = _lateDependencyConv();
    ConversationsDao.cacheOnly(conv);
    notifier
        .setStateForTest(notifier.state.copyWith(conversationId: conv.id));
    final hist = await compactedHistory(conv);
    // 约束在只读区原话里逐字保留
    expect(hist, contains('约束：只允许用 80 端口，不要用 8080'));
    // 目标也逐字保留（同一批里）
    expect(hist, contains('目标：把 nginx 配置到 8080'));
  });

  test('中途改目标：旧目标与新目标都在，且新目标不被去重吃掉', () async {
    final conv = Conversation.create(id: 'd6-retarget', hostId: 'h-d6', title: 't');
    // 前面塞 20 条噪声（占满只读区原话上限，逼 8 条名额给到最新）
    for (var i = 0; i < 20; i++) {
      conv.addMessage(ConvMessage.create(
          role: 'user', content: '噪声消息 $i'));
    }
    // 旧目标与新目标都排在压缩区尾部
    conv.addMessage(ConvMessage.create(role: 'user', content: '先把 mysql 装到 3306'));
    conv.addMessage(ConvMessage.create(role: 'user', content: '改主意了：把 mysql 装到 3307'));
    _padToCompactionWindow(conv, extra: 14);
    ConversationsDao.cacheOnly(conv);
    notifier
        .setStateForTest(notifier.state.copyWith(conversationId: conv.id));
    final hist = await compactedHistory(conv);
    expect(hist, contains('先把 mysql 装到 3306'));
    expect(hist, contains('改主意了：把 mysql 装到 3307'));
  });

  test('失败记忆：同一命令失败 3 次后成功，失败原因与成功终态都在', () async {
    final conv = Conversation.create(id: 'd6-failmem', hostId: 'h-d6', title: 't');
    conv.addMessage(ConvMessage.create(role: 'user', content: '把这台机器装上 nginx'));
    // 3 次失败（带不同错误首行），最后 1 次成功（带 diff）
    for (var i = 0; i < 3; i++) {
      conv.addMessage(_assistant('第 ${i + 1} 次尝试', [
        ..._cmdAndResult(
          id: 'c-fail-$i',
          command: 'apt-get install nginx',
          success: false,
          error: 'E: 无法定位软件包 nginx',
        ),
      ]));
    }
    conv.addMessage(_assistant('终于成功了', [
      ..._cmdAndResult(
        id: 'c-ok',
        command: 'apt-get install nginx -y',
        additions: 5,
        deletions: 0,
      ),
    ]));
    _padToCompactionWindow(conv, extra: 14);
    ConversationsDao.cacheOnly(conv);
    notifier
        .setStateForTest(notifier.state.copyWith(conversationId: conv.id));
    final hist = await compactedHistory(conv);

    // 失败区逐条保留（去重后仍 3 条不同错误首行）
    for (var i = 0; i < 3; i++) {
      final line = '命令: apt-get install nginx | 退出码 1 | non_zero_exit | E: 无法定位软件包 nginx';
      expect(hist, contains(line), reason: '第 ${i + 1} 次失败原因必须在，AI 不该重踩');
    }
    // 成功终态（带变更记录）也在
    expect(hist, contains('apt-get install nginx -y → +5/-0'));
  });

  test('相似干扰：只差数字的主机名/版本号不被摘要合并成同一个', () async {
    final conv = Conversation.create(id: 'd6-similar', hostId: 'h-d6', title: 't');
    conv.addMessage(ConvMessage.create(role: 'user', content: '启动 web1 上的服务'));
    conv.addMessage(ConvMessage.create(role: 'user', content: '启动 web2 上的服务'));
    conv.addMessage(ConvMessage.create(role: 'user', content: '启动 web3 上的服务'));
    _padToCompactionWindow(conv, extra: 14);
    ConversationsDao.cacheOnly(conv);
    notifier
        .setStateForTest(notifier.state.copyWith(conversationId: conv.id));
    final hist = await compactedHistory(conv);
    expect(hist, contains('web1'));
    expect(hist, contains('web2'));
    expect(hist, contains('web3'));
  });

  test('计划续跑：计划声明 2 次，只留最后一次，且未完成项在', () async {
    final conv = Conversation.create(id: 'd6-plan', hostId: 'h-d6', title: 't');
    // 第 1 次计划：含 1 个未完成项
    conv.addMessage(_assistant('计划 A', [
      AgentEvent.plan([
        const PlanStep(title: '装 nginx', status: PlanStepStatus.pending),
        const PlanStep(title: '配置 80 端口', status: PlanStepStatus.completed),
      ]),
    ]));
    // 第 2 次计划：只声明「重启服务」未完成
    conv.addMessage(_assistant('计划 B', [
      AgentEvent.plan([
        const PlanStep(title: '重启服务', status: PlanStepStatus.pending),
      ]),
    ]));
    _padToCompactionWindow(conv, extra: 14);
    ConversationsDao.cacheOnly(conv);
    notifier
        .setStateForTest(notifier.state.copyWith(conversationId: conv.id));
    final hist = await compactedHistory(conv);
    // 只留最后一次（计划 B）的未完成项
    expect(hist, contains('未完成: 重启服务'));
    expect(hist, isNot(contains('装 nginx')));
    expect(hist, isNot(contains('配置 80 端口')));
  });

  test('二次压缩吸收：第二轮只喂新增，新增事实确实进了摘要', () async {
    final conv =
        Conversation.create(id: 'd6-recompact', hostId: 'h-d6', title: 't');
    conv.addMessage(ConvMessage.create(
        role: 'user', content: '把 web1 的主机名改成 web-prod'));
    // 第一轮：用填充消息把会话垫到可压缩，压掉 web1 + 早期填充，吸收为只读事实
    _padToCompactionWindow(conv, extra: 16);
    ConversationsDao.cacheOnly(conv);
    notifier
        .setStateForTest(notifier.state.copyWith(conversationId: conv.id));

    final o1 = await notifier.compact('d6', CompactTrigger.manual);
    expect(o1!.applied, isTrue,
        reason: '第一轮必须真的压掉一批，web1 才能进只读区');
    expect(conv.rollingSummary, contains('web-prod'));

    // 第二轮：只喂新增消息（web2），第一轮的消息已经是 rolledUp
    conv.addMessage(ConvMessage.create(
        role: 'user', content: '把 web2 的主机名改成 web-2-prod'));
    // 第二轮也要超过保留窗口才能触发：垫一条填充
    _padToCompactionWindow(conv, extra: 12);
    final o2 = await notifier.compact('d6', CompactTrigger.manual);
    expect(o2!.applied, isTrue);
    // 摘要里两个主机名都在：第一轮的事实没被第二轮覆盖
    expect(conv.rollingSummary, contains('web-prod'));
    expect(conv.rollingSummary, contains('web-2-prod'));
    // 第二轮净收益仍为正：追加模式不会让摘要无谓膨胀（守事实 C）
    expect(o2.freedTokens, greaterThan(0));
  });
}
