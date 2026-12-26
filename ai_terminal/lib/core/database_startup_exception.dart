/// 数据库启动失败分类（供启动失败页展示可读诊断）。
enum DatabaseStartupFailureKind {
  /// 主密钥不可用（平台安全存储失败/未加载）。
  masterKeyUnavailable,
  /// 数据库已存在但当前密钥无法通过只读验钥。
  keyInvalid,
  /// 密钥正确但 schema 迁移失败；原库与 WAL 必须保持原样。
  migrationFailed,
  /// 文件系统/IO 错误。
  io,
  /// 其他。
  unknown,
}

/// 数据库启动失败：携带可读诊断，供 [DatabaseStartupFailureApp] 展示。
class DatabaseStartupException implements Exception {
  const DatabaseStartupException(
    this.kind,
    this.message, {
    this.cause,
  });

  final DatabaseStartupFailureKind kind;
  final String message;
  final Object? cause;

  @override
  String toString() => '数据库启动失败 [${kind.name}]: $message'
      '${cause == null ? '' : '（原因: $cause）'}';
}

/// 平台主密钥不可用（fail closed，不得回退公开常量）。
class MasterKeyUnavailableException implements Exception {
  const MasterKeyUnavailableException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => 'MasterKeyUnavailableException: $message'
      '${cause == null ? '' : ' ($cause)'}';
}
