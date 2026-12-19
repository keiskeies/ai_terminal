import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import '../core/command_profile.dart';
import '../core/safety_guard.dart';
import '../core/secret_redactor.dart';
import '../models/change_record.dart';
import 'agent_logger.dart';
import 'command_executor.dart';
import 'daos.dart';
import 'task_rollback.dart' show RollbackOutcome;
import '../utils/audit_logger.dart' show AuditLogger;
import '../utils/tool_args_parser.dart';

/// 变更台账服务 — 记录每次修改性命令，支持查询和回滚
class ChangeRecordService {
  static const _uuid = Uuid();

  /// 输出摘要：脱敏前只取原始输出的尾部窗口。
  ///
  /// 依据（design §2.5 / §4.1）：超大输出（MB 级）不能整段进正则 —— 先截尾部
  /// 2 KB 再做脱敏，既保留最有诊断价值的尾部错误，又把脱敏开销封在常数级。
  static const int outputExcerptInputLimit = 2048;

  /// 落库输出摘要的最大长度（含截断省略号）。
  static const int outputExcerptMaxChars = 400;

  /// `targets` 最大项数与单项最大长度（design §2.5）
  static const int maxTargets = 10;
  static const int maxTargetChars = 200;

  /// `rollbackError` 最大长度（含截断省略号，design §2.5）
  static const int maxRollbackErrorChars = 300;

  static final RegExp _sudoPrefixRegex =
      RegExp(r'^sudo\s+(?:-u\s+\S+\s+)?(?:-[A-Za-z]+\s+)*');
  static final RegExp _sudoAnywhereRegex = RegExp(r'^sudo\s+');
  static final RegExp _installRegex =
      RegExp(r'^(apt|apt-get|yum|dnf|apk|pacman|snap|brew)\s+(install|add|-S)');
  static final RegExp _uninstallRegex = RegExp(
      r'^(apt|apt-get|yum|dnf|apk|pacman)\s+(remove|purge|erase|-R|autoremove)');
  static final RegExp _systemctlStartRegex = RegExp(r'^systemctl\s+start');
  static final RegExp _systemctlStopRegex = RegExp(r'^systemctl\s+stop');
  static final RegExp _systemctlRestartRegex = RegExp(r'^systemctl\s+restart');
  static final RegExp _serviceStartRegex = RegExp(r'^service\s+\w+\s+start');
  static final RegExp _serviceStopRegex = RegExp(r'^service\s+\w+\s+stop');
  static final RegExp _serviceRestartRegex =
      RegExp(r'^service\s+\w+\s+restart');
  static final RegExp _permissionRegex = RegExp(r'chmod|chown');
  static final RegExp _fileOpRegex =
      RegExp(r'^(cp|mv|rm|mkdir|tee|sed|echo.*>)');
  static final RegExp _redirectRegex = RegExp(r'(>>|>)\s*(/etc/|~/)');
  static final RegExp _installWithPkgRegex = RegExp(
      r'^(apt|apt-get|yum|dnf|apk|pacman|snap|brew)\s+(install|add|-S)\s+(\S+)');
  static final RegExp _systemctlStartWithUnitRegex =
      RegExp(r'^systemctl\s+start\s+(\S+)');
  static final RegExp _serviceStartWithUnitRegex =
      RegExp(r'^service\s+(\w+)\s+start');
  static final RegExp _systemctlStopWithUnitRegex =
      RegExp(r'^systemctl\s+stop\s+(\S+)');
  static final RegExp _serviceStopWithUnitRegex =
      RegExp(r'^service\s+(\w+)\s+stop');

  /// 去除 sudo 前缀，便于统一匹配；保留原始命令用于生成回滚命令
  static String _stripSudo(String command) {
    return command.trim().replaceFirst(_sudoPrefixRegex, '');
  }

  static bool _hasSudo(String command) =>
      _sudoAnywhereRegex.hasMatch(command.trim());

  /// 文件工具没有 shell 命令原文，生成一条稳定的台账描述
  ///
  /// "哪些工具算变更"不再由这里枚举工具名 — 那会导致新增写类工具时
  /// 忘记登记、变更静默不进台账。判断改由 [AgentToolRegistry.isChangeRecordingTool]
  /// 从工具的 [AgentTool.kind] 派生（见 agent_tool.dart）。
  static String describeFileToolChange(String toolName, ToolArgs args) {
    final path = args.getString('path').trim();
    final remote = args.firstOf(const ['remote', 'remoteDir']).trim();
    final local = args.firstOf(const ['local', 'localDir']).trim();
    final targetHost = args.getString('hostId').trim();
    switch (toolName) {
      case 'file_write':
      case 'file_patch':
      case 'local_file_write':
      case 'local_file_patch':
        return path.isEmpty ? toolName : '$toolName $path';
      case 'sftp_upload':
        return 'sftp_upload $local -> $remote';
      case 'sftp_download':
        return 'sftp_download $remote -> $local';
      case 'upload_to':
        return 'upload_to ${targetHost.isEmpty ? '' : '$targetHost:'}$remote';
      case 'file_sync':
        return 'file_sync $local -> $remote';
      case 'local_file_delete':
        return 'local_file_delete $path';
      case 'local_file_move':
        return 'local_file_move $path -> ${args.getString('dst')}';
      default:
        return toolName;
    }
  }

  /// 根据 SafetyGuard 规则推断变更类型
  ///
  /// **两段式**（优化方案 §4.4）：
  /// 1. 既有正则优先 —— 它们的输出被单测与 UI 分类依赖，改口径会漂移
  /// 2. 正则没识别出来的，用 [CommandAnalyzer] 的结构化特征兜底
  ///
  /// 旧实现只有第 1 段，识别不出就直接归 `other`。于是下面这些真实变更
  /// 全部被当成"其他"—— 既不进台账、也不出现在风险说明里：
  ///   - `env rm -rf /`（`_stripSudo` 剥不掉 env）
  ///   - `curl … | sh`
  ///   - `find … -delete`
  ///   - `grep … | xargs rm`
  static ChangeType inferType(String command) {
    final c = _stripSudo(command);
    if (_installRegex.hasMatch(c)) return ChangeType.install;
    if (_uninstallRegex.hasMatch(c)) return ChangeType.uninstall;
    if (_systemctlStartRegex.hasMatch(c)) return ChangeType.startService;
    if (_systemctlStopRegex.hasMatch(c)) return ChangeType.stopService;
    if (_systemctlRestartRegex.hasMatch(c)) return ChangeType.restartService;
    if (_serviceStartRegex.hasMatch(c)) return ChangeType.startService;
    if (_serviceStopRegex.hasMatch(c)) return ChangeType.stopService;
    if (_serviceRestartRegex.hasMatch(c)) return ChangeType.restartService;
    if (_permissionRegex.hasMatch(c)) return ChangeType.permission;
    if (_fileOpRegex.hasMatch(c) || _redirectRegex.hasMatch(c)) {
      return ChangeType.fileOperation;
    }

    // 兜底：结构化特征。注意 `changesService` 落到 other —— 已知它在改服务，
    // 但不知道是 start 还是 stop，用 other 的"请确认影响范围"比猜一个准。
    final profile = CommandAnalyzer.analyze(command);
    if (profile.changesPackages) return ChangeType.install;
    if (profile.changesPermission) return ChangeType.permission;
    if (profile.writesFs || profile.bulkDeletes) return ChangeType.fileOperation;
    return ChangeType.other;
  }

  /// 生成回滚命令（基于命令类型）
  static String? buildRollbackCommand(String command, ChangeType type) {
    final c = _stripSudo(command);
    final prefix = _hasSudo(command) ? 'sudo ' : '';
    switch (type) {
      case ChangeType.install:
        // apt install nginx → apt remove nginx
        final match = _installWithPkgRegex.firstMatch(c);
        if (match != null) {
          final pm = match.group(1)!;
          final pkg = match.group(3)!;
          if (pm == 'apt' || pm == 'apt-get') return '${prefix}$pm remove $pkg';
          if (pm == 'yum' || pm == 'dnf') return '${prefix}$pm remove $pkg';
          if (pm == 'apk') return '${prefix}$pm del $pkg';
          if (pm == 'pacman') return '${prefix}$pm -R $pkg';
          if (pm == 'snap') return '${prefix}snap remove $pkg';
          if (pm == 'brew') return 'brew uninstall $pkg';
        }
        return null;
      case ChangeType.uninstall:
        // 卸载的逆操作无法准确推断（需重装），返回 null
        return null;
      case ChangeType.startService:
        // systemctl start nginx → systemctl stop nginx
        final match = _systemctlStartWithUnitRegex.firstMatch(c);
        if (match != null) return '${prefix}systemctl stop ${match.group(1)}';
        final m2 = _serviceStartWithUnitRegex.firstMatch(c);
        if (m2 != null) return '${prefix}service ${m2.group(1)} stop';
        return null;
      case ChangeType.stopService:
        final match = _systemctlStopWithUnitRegex.firstMatch(c);
        if (match != null) return '${prefix}systemctl start ${match.group(1)}';
        final m2 = _serviceStopWithUnitRegex.firstMatch(c);
        if (m2 != null) return '${prefix}service ${m2.group(1)} start';
        return null;
      case ChangeType.restartService:
        // 重启不可逆，返回 null
        return null;
      case ChangeType.fileOperation:
        // cp/mv/rm 的回滚需要快照，这里无法准确推断
        // 实际回滚依赖 RollbackAdvisor 的快照
        return null;
      case ChangeType.permission:
        // chmod/chown 回滚需要原始权限，无法推断
        return null;
      case ChangeType.modifyConfig:
        return null;
      case ChangeType.other:
        return null;
    }
  }

  /// 文件类工具的作用对象（展示用）：path / dst / remote / remoteDir 等
  ///
  /// 空值不加入；去重与长度上限交给 [sanitizeTargets] 统一收口。
  static List<String> targetsForFileTool(String toolName, ToolArgs args) {
    final raw = <String>[];
    void add(String key) {
      final v = args.getString(key).trim();
      if (v.isNotEmpty) raw.add(v);
    }

    switch (toolName) {
      case 'file_write':
      case 'file_patch':
      case 'local_file_write':
      case 'local_file_patch':
      case 'local_file_delete':
        add('path');
        break;
      case 'local_file_move':
        add('path');
        add('dst');
        break;
      case 'sftp_upload':
      case 'upload_to':
      case 'sftp_download':
      case 'file_sync':
        // 传输 / 同步类：本机侧与远端侧都是受影响对象
        add('local');
        add('localDir');
        add('remote');
        add('remoteDir');
        break;
      default:
        break;
    }
    return sanitizeTargets(raw) ?? const [];
  }

  /// 规范化目标列表：去空、去重、最多 [maxTargets] 项、每项 ≤ [maxTargetChars]
  ///
  /// 空结果返回 null（不落空数组）。顺序保持首次出现顺序，便于展示稳定。
  static List<String>? sanitizeTargets(List<String>? raw) {
    if (raw == null || raw.isEmpty) return null;
    final seen = <String>{};
    final out = <String>[];
    for (final item in raw) {
      var s = item.trim();
      if (s.isEmpty) continue;
      if (s.length > maxTargetChars) {
        s = _tailChars(s, maxTargetChars - 1);
        s = '…$s';
      }
      if (!seen.add(s)) continue;
      out.add(s);
      if (out.length >= maxTargets) break;
    }
    return out.isEmpty ? null : List.unmodifiable(out);
  }

  /// 构建脱敏后的输出摘要（尾部，≤ [outputExcerptMaxChars] 字符）
  ///
  /// 步骤（design §4.1）：
  /// 1. 优先 `stderr`（失败诊断通常在这里），为空才取 `stdout`；
  /// 2. 先截原始输出尾部 [outputExcerptInputLimit] 字符，避免对超大输出跑正则；
  /// 3. 过 [SecretRedactor.redactOutput]（与审计日志同口径，敏感命令整段省略）；
  /// 4. 再截尾部 [outputExcerptMaxChars] 字符；发生截断前置 `…`（计入上限）。
  static String? buildOutputExcerpt(
      String command, String? stdout, String? stderr) {
    final preferred =
        (stderr != null && stderr.trim().isNotEmpty) ? stderr : stdout;
    if (preferred == null || preferred.trim().isEmpty) return null;

    final boundedInput = _tailChars(preferred, outputExcerptInputLimit);
    final redacted = SecretRedactor.redactOutput(command, boundedInput).trim();
    if (redacted.isEmpty) return null;

    if (redacted.length <= outputExcerptMaxChars) return redacted;
    return '…${_tailChars(redacted, outputExcerptMaxChars - 1)}';
  }

  /// 取字符串尾部 [maxChars] 个 UTF-16 单元；不从代理对中间切开
  static String _tailChars(String s, int maxChars) {
    if (maxChars <= 0) return '';
    if (s.length <= maxChars) return s;
    var start = s.length - maxChars;
    final unit = s.codeUnitAt(start);
    // 低位代理（0xDC00–0xDFFF）不能作为子串开头，后移一位丢掉半个字符
    if (unit >= 0xDC00 && unit <= 0xDFFF) start++;
    return s.substring(start);
  }

  /// 记录一条变更。
  ///
  /// 新增参数全部可选（旧调用点不传行为不变）：[source] 标明来源，[targets]
  /// 是作用对象，[exitCode]/[durationMs]/[stdout]/[stderr] 是执行证据，
  /// [diffAdditions]/[diffDeletions] 是文件补丁行级统计。
  /// 输出摘要在本方法内统一走 [buildOutputExcerpt] 脱敏截断，调用点不得自行
  /// 拼装摘要（防止漏脱敏）；targets 经 [sanitizeTargets] 统一限量去重。
  static Future<ChangeRecord> record({
    required String hostId,
    required String command,
    required bool success,
    String? username,
    String? conversationId,
    ChangeType? forceType,
    String? localRestoreFrom,
    String? localRestoreTo,
    String? taskId,
    String? checkpointId,
    String? planId,
    String? source,
    List<String>? targets,
    int? exitCode,
    int? durationMs,
    String? stdout,
    String? stderr,
    int? diffAdditions,
    int? diffDeletions,
  }) async {
    final type = forceType ?? inferType(command);
    final rollbackCmd =
        forceType != null ? null : buildRollbackCommand(command, type);
    final hasLocalRestore =
        localRestoreFrom != null && localRestoreFrom.isNotEmpty;
    final trimmedSource = source?.trim();
    final record = ChangeRecord(
      id: _uuid.v4(),
      hostId: hostId,
      command: command,
      type: type,
      rollbackCommand: rollbackCmd,
      rollbackDescription:
          hasLocalRestore ? '本机文件还原' : (rollbackCmd != null ? '可自动回滚' : null),
      localRestoreFrom: localRestoreFrom,
      localRestoreTo: localRestoreTo,
      source: (trimmedSource == null || trimmedSource.isEmpty)
          ? null
          : trimmedSource,
      targets: sanitizeTargets(targets),
      exitCode: exitCode,
      durationMs: durationMs,
      // 失败时优先 stderr 诊断，成功时取 stdout 主输出（stderr 常是无关告警）
      outputExcerpt: buildOutputExcerpt(command, stdout, success ? null : stderr),
      diffAdditions: diffAdditions,
      diffDeletions: diffDeletions,
      timestamp: DateTime.now(),
      success: success,
      username: username ?? _cachedHostUsername(hostId),
      conversationId: conversationId,
      taskId: taskId,
      checkpointId: checkpointId,
      planId: planId,
    );
    await ChangeRecordsDao.upsert(record);
    return record;
  }

  /// 从已加载的主机缓存补 username（可选字段，取不到就留 null）
  static String? _cachedHostUsername(String hostId) {
    try {
      final name = HostsDao.getCachedById(hostId)?.username.trim();
      return (name == null || name.isEmpty) ? null : name;
    } catch (_) {
      return null;
    }
  }

  /// 回滚结果落账（单条回滚与任务级回滚共用唯一写入口）
  ///
  /// 同时维护 `rolledBack` 兼容镜像（仅 success 为 true）。写库异常向上抛，
  /// 由调用方决定 warn 后继续 —— 已成功的回滚不能因为台账写失败被报成失败。
  static Future<void> applyRollbackOutcome(
    String recordId,
    ChangeRollbackStatus status, {
    String? error,
  }) async {
    if (status == ChangeRollbackStatus.none) return;
    final record = await ChangeRecordsDao.getById(recordId);
    if (record == null) {
      agentLogger.warn('ChangeRecord',
          '回滚结果写账跳过(记录不存在): recordId=$recordId, status=${status.name}');
      return;
    }

    final prevStatus = record.rollbackStatus;
    final prevAt = record.rollbackAt;
    final prevError = record.rollbackError;
    final prevRolledBack = record.rolledBack;

    record.rollbackStatus = status;
    record.rollbackAt = DateTime.now();
    record.rollbackError = status == ChangeRollbackStatus.failed
        ? _sanitizeRollbackError(record, error)
        : null;
    record.rolledBack = status == ChangeRollbackStatus.success;
    try {
      await ChangeRecordsDao.upsert(record);
    } catch (e) {
      // 写库失败回滚内存态：否则缓存显示已撤销、重启后却变回未回滚
      record.rollbackStatus = prevStatus;
      record.rollbackAt = prevAt;
      record.rollbackError = prevError;
      record.rolledBack = prevRolledBack;
      rethrow;
    }
  }

  /// 批量落账（任务级回滚报告写回）：逐条隔离失败，单条写失败不影响其余记录
  static Future<void> applyOutcomes(List<RollbackOutcome> outcomes) async {
    for (final outcome in outcomes) {
      if (outcome.status == ChangeRollbackStatus.none) continue;
      try {
        if (outcome.status == ChangeRollbackStatus.success) {
          final existing = await ChangeRecordsDao.getById(outcome.recordId);
          if (existing != null &&
              existing.rolledBack &&
              existing.effectiveRollbackStatus == ChangeRollbackStatus.success) {
            // executeRollback 内已落过 success，跳过重复写；
            // 若那次写账失败（记录仍未 success），这里会自然重试。
            continue;
          }
        }
        await applyRollbackOutcome(outcome.recordId, outcome.status,
            error: outcome.error);
      } catch (e) {
        agentLogger.warn('ChangeRecord',
            '任务回滚结果写账失败(忽略): recordId=${outcome.recordId}, '
            'status=${outcome.status.name}, err=$e');
      }
    }
  }

  /// 对错误原因脱敏并截断（仅 failed 使用）
  static String? _sanitizeRollbackError(ChangeRecord record, String? error) {
    if (error == null) return null;
    final trimmed = error.trim();
    if (trimmed.isEmpty) return null;
    final redacted = SecretRedactor.redactOutput(
      record.rollbackCommand ?? record.command,
      trimmed,
    );
    if (redacted.length <= maxRollbackErrorChars) return redacted;
    return '…${_tailChars(redacted, maxRollbackErrorChars - 1)}';
  }

  /// executeRollback 内的安全落账：写账失败只告警，不把成功回滚报成失败
  static Future<void> _landRollbackOutcome(
    ChangeRecord record,
    ChangeRollbackStatus status, {
    String? error,
  }) async {
    try {
      await applyRollbackOutcome(record.id, status, error: error);
    } catch (e) {
      agentLogger.warn('ChangeRecord',
          '回滚结果写账失败(忽略): recordId=${record.id}, status=${status.name}, err=$e');
    }
  }

  /// 标记某条记录已回滚（兼容入口：等价于落 success 结果）
  static Future<void> markRolledBack(String recordId) =>
      applyRollbackOutcome(recordId, ChangeRollbackStatus.success);

  /// 查询某主机的变更历史（按时间倒序，SQL 查询）
  static Future<List<ChangeRecord>> getHistory(String hostId,
      {int limit = 100}) {
    return ChangeRecordsDao.getByHost(hostId, limit: limit);
  }

  /// 查询所有主机的变更历史（按时间倒序，SQL 查询）
  static Future<List<ChangeRecord>> getAllHistory({int limit = 200}) async {
    final page = await ChangeRecordsDao.queryPage(limit: limit);
    return page.records;
  }

  /// 把关键字里"库里没有的匹配维度"（主机显示名、类型文案）换算成集合。
  ///
  /// 命令 / targets / hostId / type.name 由 DAO 在 SQL 里匹配；hostName 与
  /// 本地化类型文案不在表里，只能先在 Dart 侧算成 hostId / ChangeType 集合。
  static ({Set<String> hostIds, Set<ChangeType> types}) _keywordTargets(
    String keyword, {
    Map<String, String> hostNames = const {},
    String? Function(ChangeType)? typeLabelOf,
  }) {
    final kw = keyword.trim().toLowerCase();
    if (kw.isEmpty) return (hostIds: const {}, types: const {});
    final hostIds = hostNames.entries
        .where((e) => e.value.toLowerCase().contains(kw))
        .map((e) => e.key)
        .toSet();
    final types = ChangeType.values.where((t) {
      if (t.name.toLowerCase().contains(kw)) return true;
      final label = typeLabelOf?.call(t);
      return label != null && label.toLowerCase().contains(kw);
    }).toSet();
    return (hostIds: hostIds, types: types);
  }

  /// 台账分页查询（SQL 过滤/排序/LIMIT；大表下不再全量读进内存）
  ///
  /// 关键字大小写不敏感（SQLite LIKE 对 ASCII 不敏感），匹配 command、
  /// targets、hostId、调用方提供的 hostName 与类型文案（含类型枚举名）。
  /// [limit] / [offset] 控制分页，返回的 `total` 是满足条件的总条数。
  static Future<ChangeRecordPage> query({
    String? hostId,
    ChangeType? type,
    bool onlyRollbackable = false,
    bool onlyRollbackFailed = false,
    String keyword = '',
    Map<String, String> hostNames = const {},
    String? Function(ChangeType)? typeLabelOf,
    int limit = 100,
    int offset = 0,
  }) {
    final kw =
        _keywordTargets(keyword, hostNames: hostNames, typeLabelOf: typeLabelOf);
    return ChangeRecordsDao.queryPage(
      hostId: hostId,
      type: type,
      onlyRollbackable: onlyRollbackable,
      onlyRollbackFailed: onlyRollbackFailed,
      keyword: keyword,
      keywordHostIds: kw.hostIds,
      keywordTypes: kw.types,
      limit: limit,
      offset: offset,
    );
  }

  /// 全主机总览：按主机聚合（与 [query] 同一套筛选口径），按最近变更倒序
  static Future<List<HostChangeSummary>> hostSummaries({
    ChangeType? type,
    bool onlyRollbackable = false,
    bool onlyRollbackFailed = false,
    String keyword = '',
    Map<String, String> hostNames = const {},
    String? Function(ChangeType)? typeLabelOf,
  }) {
    final kw =
        _keywordTargets(keyword, hostNames: hostNames, typeLabelOf: typeLabelOf);
    return ChangeRecordsDao.hostSummaries(
      type: type,
      onlyRollbackable: onlyRollbackable,
      onlyRollbackFailed: onlyRollbackFailed,
      keyword: keyword,
      keywordHostIds: kw.hostIds,
      keywordTypes: kw.types,
    );
  }

  /// 取"一次任务"的全部变更，按**执行顺序**（旧→新）返回。
  ///
  /// 必须绕过界面的筛选条件：台账页可能正开着"只看可回滚"或"只看某主机"，
  /// 用那张过滤后的列表分组会出两种错 —— 按钮上的步数偏小；按主机筛过之后
  /// "回滚本任务"只回滚了那一台，用户却以为整个任务都撤干净了。
  static Future<List<ChangeRecord>> getTaskSteps(String conversationId) async {
    if (conversationId.isEmpty) return const [];
    final map = await ChangeRecordsDao.getByConversationIds([conversationId]);
    return map[conversationId] ?? const [];
  }

  /// 批量取多个任务的全部步骤（台账页预取任务头 / 任务级回滚用）：
  /// conversationId → 执行顺序（旧→新）记录列表。
  static Future<Map<String, List<ChangeRecord>>> getTaskStepsBatch(
      Iterable<String> conversationIds) {
    return ChangeRecordsDao.getByConversationIds(conversationIds);
  }

  /// 执行回滚
  ///
  /// 回滚命令本身也是修改性命令，需要：
  /// 1. 通过安全检查（不可逆操作仍拒绝）
  /// 2. 记入审计日志（保证审计链完整）
  /// 3. 不再走封网期/只读模式检查（用户已显式确认回滚，回滚是修复手段）
  ///
  /// 返回回滚命令的执行结果；返回 null 表示参数错误或连接断开
  /// [executor] 只在执行远程回滚命令时需要；本机文件还原不经过 executor，可传 null
  static Future<CommandResult?> executeRollback(
    ChangeRecord record,
    CommandExecutor? executor, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    // 本机文件还原走 Dart I/O，绝不能丢给 executor：
    // 在 SSH 会话里执行 `mv` 会打到远端机器，而文件其实在本机。
    if (record.isLocalFileRestore) {
      return _restoreLocalFile(record);
    }
    if (record.rollbackCommand == null) {
      return null;
    }
    if (executor == null || !executor.isConnected) {
      // 未真正尝试：不改状态（UI 在调用前已拦截并提示）
      return null;
    }
    // 安全检查：回滚命令本身不能是 blocked 级（如 rm -rf /）
    final rollbackSafety = SafetyGuard.check(record.rollbackCommand!);
    if (rollbackSafety == SafetyLevel.blocked) {
      final message = '回滚命令被安全系统拦截: ${record.rollbackCommand}';
      await _landRollbackOutcome(record, ChangeRollbackStatus.failed,
          error: message);
      return CommandResult(
        stdout: '',
        stderr: message,
        exitCode: -1,
        duration: Duration.zero,
      );
    }
    CommandResult result;
    try {
      result = await executor.executeAndWait(record.rollbackCommand!,
          timeout: timeout);
    } catch (e) {
      // 执行器异常（例如等待期间连接断开）：这是一次失败的尝试，先落账再
      // 向上抛原始错误；写账自身失败已在 [_landRollbackOutcome] 内消化。
      await _landRollbackOutcome(record, ChangeRollbackStatus.failed,
          error: e.toString());
      rethrow;
    }
    // 审计日志：记录回滚命令的执行（无论成败）
    try {
      await AuditLogger.log(
        hostId: record.hostId,
        command: record.rollbackCommand!,
        safetyLevel: rollbackSafety.name,
        output: result.success
            ? (result.stdout.isNotEmpty
                ? result.stdout.substring(0, result.stdout.length.clamp(0, 500))
                : null)
            : result.stderr,
        executed: true,
      );
    } catch (_) {}
    if (result.success) {
      await _landRollbackOutcome(record, ChangeRollbackStatus.success);
    } else {
      final reason = result.stderr.trim().isNotEmpty
          ? result.stderr
          : '退出码 ${result.exitCode}';
      await _landRollbackOutcome(record, ChangeRollbackStatus.failed,
          error: reason);
    }
    return result;
  }

  /// 把本机文件从备份 / 回收区放回原位
  ///
  /// 语义差别是有意保留的：
  /// - 文件用 copy —— 副本留在原地，同一条记录可以反复还原
  /// - 目录用 rename —— 整体放回，避免复制大目录时把回收区留成半空状态
  /// 目标已存在时先把它另存为 `.displaced.{时间戳}` 再还原：还原动作本身也不能
  /// 悄悄覆盖用户在两次操作之间改出来的内容。
  static Future<CommandResult> _restoreLocalFile(ChangeRecord record) async {
    final from = record.localRestoreFrom!;
    final to = record.localRestoreTo!;
    const stage = '本机文件还原';

    try {
      final srcIsDir = Directory(from).existsSync();
      final srcIsFile = !srcIsDir && File(from).existsSync();
      if (!srcIsDir && !srcIsFile) {
        final msg = '$stage失败：副本已不存在（$from），无法还原';
        await _landRollbackOutcome(record, ChangeRollbackStatus.failed,
            error: msg);
        await _auditRestore(record, msg, ok: false);
        return _restoreFailure(msg);
      }

      final parent = p.dirname(to);
      if (parent.isNotEmpty && !Directory(parent).existsSync()) {
        Directory(parent).createSync(recursive: true);
      }

      String? displaced;
      final targetExists =
          srcIsDir ? Directory(to).existsSync() : File(to).existsSync();
      if (targetExists) {
        displaced = '$to.displaced.${DateTime.now().millisecondsSinceEpoch}';
        if (srcIsDir) {
          Directory(to).renameSync(displaced);
        } else {
          File(to).renameSync(displaced);
        }
      }

      if (srcIsDir) {
        Directory(from).renameSync(to);
      } else {
        File(from).copySync(to);
      }

      final message = displaced == null
          ? '$stage完成：$from → $to'
          : '$stage完成：$from → $to（还原前的现有文件已另存为 $displaced）';
      await _landRollbackOutcome(record, ChangeRollbackStatus.success);
      await _auditRestore(record, message, ok: true);
      return CommandResult(
        stdout: message,
        stderr: '',
        exitCode: 0,
        duration: Duration.zero,
      );
    } catch (e) {
      final msg = '$stage失败：$e';
      await _landRollbackOutcome(record, ChangeRollbackStatus.failed,
          error: msg);
      await _auditRestore(record, msg, ok: false);
      return _restoreFailure(msg);
    }
  }

  static CommandResult _restoreFailure(String message) => CommandResult(
        stdout: '',
        stderr: message,
        exitCode: -1,
        duration: Duration.zero,
        failureKind: CommandFailureKind.unknown,
        failureReason: message,
      );

  /// 还原动作必须留痕：它改的是本机文件，远程审计里看不到
  static Future<void> _auditRestore(ChangeRecord record, String message,
      {required bool ok}) async {
    try {
      await AuditLogger.log(
        hostId: record.hostId,
        command: 'RESTORE LOCAL ${record.command}',
        safetyLevel: ok ? 'info' : 'warn',
        output: message,
        executed: true,
      );
    } catch (_) {
      // 审计写失败不该阻断已经成功的还原
    }
  }
}
