import 'runbook.dart';

/// 工作流草案状态。与 [HostDraftStatus] 同构，独立枚举避免两套语义耦合。
enum RunbookDraftStatus {
  pending,
  accepted,
  rejected,
  expired;

  static RunbookDraftStatus parse(String? raw) {
    final v = (raw ?? '').trim().toLowerCase();
    for (final s in RunbookDraftStatus.values) {
      if (s.name == v) return s;
    }
    return RunbookDraftStatus.pending;
  }
}

/// 由 AI 起草的一条运维工作流模板。
///
/// **安全边界**：模型只能起草，不能直接写 [runbooks]；用户在工作流草案面板
/// 确认后才落库。这与连接草案同一套"AI 起草、用户拍板"的设计。
class RunbookDraft {
  final String id;
  final String name;
  final String icon;
  final String? description;
  final RunbookType type;
  final RunbookCategory category;
  final String content;

  /// AI 为什么建议把它沉淀成工作流（让用户判断是否值得复用）
  final String rationale;

  final String? sourceTaskId;
  final String? sourceConversationId;
  final RunbookDraftStatus status;
  final DateTime createdAt;
  final DateTime? decidedAt;

  const RunbookDraft({
    required this.id,
    required this.name,
    this.icon = '📋',
    this.description,
    required this.type,
    required this.category,
    required this.content,
    this.rationale = '',
    this.sourceTaskId,
    this.sourceConversationId,
    this.status = RunbookDraftStatus.pending,
    required this.createdAt,
    this.decidedAt,
  });

  /// 转为可落库的 [Runbook]（用户确认后调用）。
  Runbook toRunbook({required String id}) => Runbook.create(
        id: id,
        name: name,
        icon: icon,
        type: type,
        category: category,
        content: content,
        description: description,
        isBuiltin: false,
      );

  RunbookDraft copyWith({
    RunbookDraftStatus? status,
    DateTime? decidedAt,
  }) =>
      RunbookDraft(
        id: id,
        name: name,
        icon: icon,
        description: description,
        type: type,
        category: category,
        content: content,
        rationale: rationale,
        sourceTaskId: sourceTaskId,
        sourceConversationId: sourceConversationId,
        status: status ?? this.status,
        createdAt: createdAt,
        decidedAt: decidedAt ?? this.decidedAt,
      );
}