import 'host_config.dart';

/// 连接草案状态。
///
/// 与 [ChangePlanStatus] 刻意区分命名（draft 而非 plan）：草案被接受后
/// 只是"预填了主机编辑表单"，真正落库仍由用户在编辑页完成，不存在
/// "执行/已执行"语义。
enum HostDraftStatus {
  /// 等待用户在卡片上处理
  pending,

  /// 用户接受了草案（已打开编辑页或已保存主机）
  accepted,

  /// 用户丢弃
  rejected,

  /// 草案生成后长时间未处理，自动失效（避免草案表无限增长）
  expired;

  static HostDraftStatus parse(String? raw) {
    final v = (raw ?? '').trim().toLowerCase();
    for (final s in HostDraftStatus.values) {
      if (s.name == v) return s;
    }
    return HostDraftStatus.pending;
  }
}

/// 由 AI 起草的一条主机连接配置。
///
/// **安全边界**：本模型刻意不包含 password / privateKey 等任何凭据字段。
/// AI 只能引用"应该用某种认证方式"，具体凭据由用户在主机编辑页输入，
/// 从而保证模型在任何路径下都接触不到凭据。
class HostDraft {
  final String id;

  final String name;
  final String host;
  final int port;
  final String username;

  /// 'password' | 'privateKey'，与 [HostConfig.authType] 对齐
  final String authType;

  final String? groupName;
  final String? tagColor;

  final String? jumpHost;
  final int jumpPort;
  final String? jumpUsername;
  final String? jumpAuthType;

  /// AI 从记忆/画像推断的角色提示（如"生产 web（与 web1 同组）"）
  final String? roleHint;

  /// 附加说明（用户可见）
  final String? notes;

  /// AI 为什么建议这样填 —— 必填，让用户能判断草案是否可信
  final String rationale;

  final String? sourceTaskId;
  final String? sourceConversationId;

  final HostDraftStatus status;
  final DateTime createdAt;
  final DateTime? decidedAt;

  const HostDraft({
    required this.id,
    required this.name,
    required this.host,
    this.port = 22,
    required this.username,
    this.authType = 'password',
    this.groupName,
    this.tagColor,
    this.jumpHost,
    this.jumpPort = 22,
    this.jumpUsername,
    this.jumpAuthType,
    this.roleHint,
    this.notes,
    this.rationale = '',
    this.sourceTaskId,
    this.sourceConversationId,
    this.status = HostDraftStatus.pending,
    required this.createdAt,
    this.decidedAt,
  });

  /// 转为可预填编辑页的 [HostConfig]。
  ///
  /// 仅用于"打开主机编辑页时预填非敏感字段"，不直接落库；id 留空由编辑页
  /// 决定（新建时生成新 id），不在这里生成以免两处 id 不一致。
  HostConfig toPrefillConfig({required String id}) => HostConfig.create(
        id: id,
        name: name,
        host: host,
        port: port,
        username: username,
        authType: authType,
        group: (groupName == null || groupName!.trim().isEmpty)
            ? '默认'
            : groupName!.trim(),
        tagColor: tagColor,
        jumpHost: jumpHost,
        jumpPort: jumpPort,
        jumpUsername: jumpUsername,
        jumpAuthType: jumpAuthType,
      );

  HostDraft copyWith({
    HostDraftStatus? status,
    DateTime? decidedAt,
    String? groupName,
    String? roleHint,
    String? notes,
  }) {
    return HostDraft(
      id: id,
      name: name,
      host: host,
      port: port,
      username: username,
      authType: authType,
      groupName: groupName ?? this.groupName,
      tagColor: tagColor,
      jumpHost: jumpHost,
      jumpPort: jumpPort,
      jumpUsername: jumpUsername,
      jumpAuthType: jumpAuthType,
      roleHint: roleHint ?? this.roleHint,
      notes: notes ?? this.notes,
      rationale: rationale,
      sourceTaskId: sourceTaskId,
      sourceConversationId: sourceConversationId,
      status: status ?? this.status,
      createdAt: createdAt,
      decidedAt: decidedAt ?? this.decidedAt,
    );
  }
}