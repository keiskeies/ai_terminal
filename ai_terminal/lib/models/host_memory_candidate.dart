import 'host_memory.dart';

/// 一条由任务自动抽取、等待用户确认的记忆候选。
///
/// 自动抽取**产出的不是记忆，而是候选**：写入发生与否由用户在卡片上勾选。
/// 这是本设计防"记忆污染"的核心——模型对本次任务的理解可能错，若直接落库，
/// 一条误判会跨会话长期注入，用户还得自己去面板里找出来删。
class HostMemoryCandidate {
  final HostMemoryKind kind;
  final String memKey;
  final String content;
  final int importance;

  /// 建议的有效期（天）；null 表示按 kind 默认
  final int? expiresInDays;

  const HostMemoryCandidate({
    required this.kind,
    required this.memKey,
    required this.content,
    required this.importance,
    this.expiresInDays,
  });

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'key': memKey,
        'content': content,
        'importance': importance,
        if (expiresInDays != null) 'expiresInDays': expiresInDays,
      };

  factory HostMemoryCandidate.fromJson(Map<String, dynamic> json) {
    return HostMemoryCandidate(
      kind: HostMemoryKind.parse(json['kind'] as String?),
      memKey: (json['key'] ?? json['memKey'] ?? '').toString(),
      content: (json['content'] ?? '').toString(),
      importance: (json['importance'] as num?)?.toInt() ??
          HostMemoryKind.parse(json['kind'] as String?).defaultImportance,
      expiresInDays: (json['expiresInDays'] as num?)?.toInt(),
    );
  }
}

/// 一次自动抽取产出的候选批次，附带落库所需的归属信息。
///
/// UI 把它渲染成一张可勾选卡片；用户确认后把选中的候选与归属信息一起交给
/// `HostMemoryExtractor.commit`。归属信息在这里冻结（hostId/group/taskId），
/// 避免用户切到别的 tab 后落库到错误的主机（R3）。
class HostMemoryCandidateBatch {
  final String hostId;
  final String? group;
  final String? taskId;
  final String? conversationId;
  final List<HostMemoryCandidate> candidates;

  const HostMemoryCandidateBatch({
    required this.hostId,
    required this.candidates,
    this.group,
    this.taskId,
    this.conversationId,
  });

  bool get isEmpty => candidates.isEmpty;
}

/// 一次批量写入的结果：实际写入条数 + 被校验拦下的条目原因。
///
/// 用户可编辑候选正文，编辑后的内容可能不再满足写入校验（空、超长、含
/// 私钥块）。被拦条目必须**可见**地反馈给用户，否则会安静地少写几条
/// （AGENTS.md R8：失败不能吞）。
class HostMemoryCommitResult {
  final int written;

  /// 未写入条目的原因（`memKey: 原因`），已写入的条目不在其中。
  final List<String> droppedReasons;

  const HostMemoryCommitResult({
    required this.written,
    this.droppedReasons = const [],
  });
}