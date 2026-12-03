import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../models/change_plan.dart';
import '../utils/config_validators.dart';
import '../utils/rollback_advisor.dart';
import '../utils/unified_diff.dart';
import 'agent_logger.dart' show agentLogger;
import 'change_record_service.dart';
import 'command_executor.dart';
import 'daos.dart';

/// 变更计划服务 — 执行前生成“改什么 / 影响谁 / 怎么退 / 怎么验”
///
/// 边界：
/// - 只生成与预检，不执行变更；
/// - diff 只对能拿到确定新内容的文件工具生成；shell 命令不伪造 diff；
/// - dry-run 不可用时明确标注，不假装通过；
/// - 影响面在主机画像缺失时降级为路径推断并标记 impactVerified=false。
class ChangePlanService {
  ChangePlanService({this.maxDiffBytes = 256 * 1024});

  static const _uuid = Uuid();

  /// 读取旧内容 / 生成 diff 的最大字节数
  final int maxDiffBytes;

  // ═══════════════════════════════════════════════════════
  // shell 命令
  // ═══════════════════════════════════════════════════════

  Future<ChangePlan> buildForCommand({
    required String taskId,
    required String hostId,
    required String command,
    required ChangePlanRisk risk,
    required CommandExecutor? executor,
    required bool isLocal,
    List<String> affectedHosts = const [],
  }) async {
    final target = RollbackAdvisor.analyze(command);
    final targetType = switch (target?.type) {
      ModifyTargetType.configFile || ModifyTargetType.fileWrite =>
        ChangePlanTargetType.file,
      ModifyTargetType.service => ChangePlanTargetType.service,
      ModifyTargetType.package => ChangePlanTargetType.package,
      ModifyTargetType.permission => ChangePlanTargetType.permission,
      _ => ChangePlanTargetType.command,
    };
    final targetName = target?.name ?? _commandSummary(command);

    final affectedFiles = <String>[];
    final affectedServices = <String>[];
    if (targetType == ChangePlanTargetType.file) {
      affectedFiles.add(targetName);
      affectedServices.addAll(_inferServicesFromPath(targetName));
    } else if (targetType == ChangePlanTargetType.service) {
      affectedServices.add(targetName);
    }
    final impactVerified = _applyProfileImpact(
        hostId, targetType, targetName, affectedServices);

    final rollbackCommand = ChangeRecordService.buildRollbackCommand(
      command,
      ChangeRecordService.inferType(command),
    );
    final rollbackPlan = rollbackCommand != null
        ? '执行前采集任务级快照；如失败可执行：$rollbackCommand'
        : '执行前采集任务级快照（文件/服务状态）；该命令没有可推断的自动回滚命令，'
            '回滚报告会标记为需人工处理。';

    final dryRun = targetType == ChangePlanTargetType.file
        ? await _dryRunForConfigFile(
            path: targetName,
            executor: executor,
            isLocal: isLocal,
          )
        : targetType == ChangePlanTargetType.package
            ? await _dryRunForPackage(
                command: command,
                executor: executor,
                isLocal: isLocal,
              )
            : ChangeDryRun.unavailable('该类型变更没有通用 dry-run 校验器');

    final plan = ChangePlan(
      id: _uuid.v4(),
      taskId: taskId,
      hostId: hostId,
      targetType: targetType,
      target: targetName,
      command: command,
      riskLevel: risk,
      affectedFiles: affectedFiles,
      affectedServices: affectedServices,
      affectedHosts: affectedHosts.isEmpty ? [hostId] : affectedHosts,
      impactVerified: impactVerified,
      rollbackPlan: rollbackPlan,
      verifyPlan: _verifyPlanFor(targetType, targetName),
      dryRun: dryRun,
      createdAt: DateTime.now(),
    );
    await ChangePlansDao.upsert(plan);
    return plan;
  }

  // ═══════════════════════════════════════════════════════
  // 文件工具
  // ═══════════════════════════════════════════════════════

  /// 为会修改文件的工具生成计划（含逐文件 unified diff）
  ///
  /// 返回 null 表示该工具不需要计划（例如目标不是普通文件）。
  Future<ChangePlan?> buildForFileTool({
    required String taskId,
    required String hostId,
    required String toolName,
    required Map<String, String> args,
    required CommandExecutor? executor,
    required bool isLocal,
    bool localFilePath = false,
  }) async {
    final path = (args['path'] ?? args['remote'] ?? '').trim();
    if (path.isEmpty) return null;
    final diffs = <FileChangeDiff>[];

    if (toolName == 'file_write' ||
        toolName == 'local_file_write' ||
        toolName == 'file_patch' ||
        toolName == 'local_file_patch') {
      final oldText = await _readText(
        path,
        executor: executor,
        isLocal: localFilePath || isLocal,
      );
      final newText = _candidateContent(toolName, args, oldText);
      if (newText != null) {
        final diff = UnifiedDiff.build(oldText ?? '', newText, path: path);
        diffs.add(FileChangeDiff(
          path: path,
          unified: diff.text,
          additions: diff.additions,
          deletions: diff.deletions,
          truncated: diff.truncated,
          created: oldText == null,
        ));
      }
    }

    final services = _inferServicesFromPath(path);
    final impactVerified = _applyProfileImpact(
        hostId, ChangePlanTargetType.file, path, services);
    final dryRun = diffs.isEmpty
        ? ChangeDryRun.unavailable('该工具没有可预览的新内容')
        : await _dryRunForCandidate(
            path: path,
            content: _candidateContent(toolName, args, '') ?? '',
            executor: executor,
            isLocal: localFilePath || isLocal,
          );

    final plan = ChangePlan(
      id: _uuid.v4(),
      taskId: taskId,
      hostId: hostId,
      targetType: ChangePlanTargetType.file,
      target: path,
      toolName: toolName,
      riskLevel: ChangePlanRisk.warn,
      affectedFiles: [path],
      affectedServices: services,
      affectedHosts: [hostId],
      impactVerified: impactVerified,
      diffs: diffs,
      rollbackPlan: '执行前采集任务级快照；回滚时从 checkpoint 还原原文件'
          '（原文件会另存为 .displaced.<时间戳>）。',
      verifyPlan: _verifyPlanFor(ChangePlanTargetType.file, path),
      dryRun: dryRun,
      createdAt: DateTime.now(),
    );
    await ChangePlansDao.upsert(plan);
    return plan;
  }

  /// 标记计划状态（批准 / 拒绝 / 执行 / 失败 / 预检阻止）
  Future<void> markStatus(String planId, ChangePlanStatus status) async {
    try {
      await ChangePlansDao.updateStatus(
        planId,
        status,
        approvedAt: status == ChangePlanStatus.approved ||
                status == ChangePlanStatus.executed
            ? DateTime.now()
            : null,
      );
    } catch (e) {
      agentLogger.warn('ChangePlan', '更新计划状态失败(忽略): $e');
    }
  }

  /// 清理旧计划，避免库无限增长
  Future<void> prune() async {
    try {
      await ChangePlansDao.prune();
    } catch (e) {
      agentLogger.warn('ChangePlan', '清理旧计划失败(忽略): $e');
    }
  }

  // ═══════════════════════════════════════════════════════
  // 内容读取与 diff
  // ═══════════════════════════════════════════════════════

  Future<String?> _readText(
    String path, {
    required CommandExecutor? executor,
    required bool isLocal,
  }) async {
    try {
      if (isLocal) {
        final file = File(path);
        if (!file.existsSync()) return null;
        final stat = file.statSync();
        if (stat.size > maxDiffBytes) return null;
        final bytes = await file.readAsBytes();
        return _decodeText(bytes);
      }
      if (executor == null || !executor.isConnected) return null;
      final quoted = _shq(path);
      final probe = await executor.executeAndWait(
        'if [ -f $quoted ]; then wc -c < $quoted; else echo MISSING; fi',
        timeout: const Duration(seconds: 10),
      );
      final size = int.tryParse(probe.stdout.trim());
      if (size == null || size > maxDiffBytes) return null;
      final cat = await executor.executeAndWait(
        'base64 -w0 < $quoted 2>/dev/null || base64 < $quoted',
        timeout: const Duration(seconds: 30),
      );
      if (!cat.success || cat.stdout.trim().isEmpty) return null;
      final raw = cat.stdout.replaceAll(RegExp(r'\s'), '');
      return _decodeText(base64Decode(raw));
    } catch (e) {
      agentLogger.debug('ChangePlan', '读取目标内容失败(忽略 diff): $path, $e');
      return null;
    }
  }

  static String? _decodeText(List<int> bytes) {
    if (bytes.contains(0)) return null; // 二进制不生成文本 diff
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return null;
    }
  }

  static String? _candidateContent(
      String toolName, Map<String, String> args, String? oldText) {
    if (toolName == 'file_write' || toolName == 'local_file_write') {
      final b64 = args['content_b64'] ?? '';
      if (b64.isNotEmpty) {
        try {
          return utf8.decode(base64Decode(b64));
        } catch (_) {
          return null;
        }
      }
      final content = args['content'] ?? '';
      final mode = args['mode'] ?? 'write';
      if (mode == 'append') {
        return '${oldText ?? ''}$content';
      }
      return content;
    }
    if (toolName == 'file_patch' || toolName == 'local_file_patch') {
      final oldFragment = args['old'] ?? _decodeB64(args['old_b64'] ?? '');
      final newFragment = args['new'] ?? _decodeB64(args['new_b64'] ?? '');
      if (oldFragment.isEmpty) return null;
      final base = oldText ?? '';
      final idx = base.indexOf(oldFragment);
      if (idx < 0) return null;
      return base.replaceRange(idx, idx + oldFragment.length, newFragment);
    }
    return null;
  }

  static String _decodeB64(String raw) {
    if (raw.isEmpty) return '';
    try {
      return utf8.decode(base64Decode(raw));
    } catch (_) {
      return '';
    }
  }

  // ═══════════════════════════════════════════════════════
  // dry-run
  // ═══════════════════════════════════════════════════════

  /// 对既有配置文件执行只读语法校验
  Future<ChangeDryRun> _dryRunForConfigFile({
    required String path,
    required CommandExecutor? executor,
    required bool isLocal,
  }) async {
    final validator = configValidatorFor(path);
    if (validator == null) {
      return ChangeDryRun.unavailable('没有适用于该文件的配置校验器');
    }
    return _runValidator(
      validator: validator,
      fileForValidation: path,
      executor: executor,
      isLocal: isLocal,
    );
  }

  /// 对尚未落盘的候选内容：先写临时文件再校验
  Future<ChangeDryRun> _dryRunForCandidate({
    required String path,
    required String content,
    required CommandExecutor? executor,
    required bool isLocal,
  }) async {
    final validator = configValidatorFor(path);
    if (validator == null) {
      return ChangeDryRun.unavailable('没有适用于该文件的配置校验器');
    }
    if (content.length > 64 * 1024) {
      return ChangeDryRun.unavailable('候选内容超过 64KB，跳过临时文件预检');
    }
    if (isLocal) {
      try {
        final dir = Directory.systemTemp.createTempSync('ai_term_plan_');
        final tmp = File(p.join(dir.path, p.basename(path)))
          ..writeAsStringSync(content, flush: true);
        final result = await _runValidator(
          validator: validator,
          fileForValidation: tmp.path,
          executor: executor,
          isLocal: true,
        );
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
        return result;
      } catch (e) {
        return ChangeDryRun.unavailable('本机临时文件预检失败：$e');
      }
    }
    if (executor == null || !executor.isConnected) {
      return ChangeDryRun.unavailable('SSH 未连接，无法执行远端预检');
    }
    final remoteTmp = '/tmp/.ai_terminal_plan.${DateTime.now().millisecondsSinceEpoch}';
    final b64 = base64Encode(utf8.encode(content));
    final quoted = _shq(remoteTmp);
    try {
      final write = await executor.executeAndWait(
        'printf %s ${_shq(b64)} | base64 -d > $quoted',
        timeout: const Duration(seconds: 30),
      );
      if (!write.success) {
        return ChangeDryRun.unavailable('写入远端临时文件失败');
      }
      final result = await _runValidator(
        validator: validator,
        fileForValidation: remoteTmp,
        executor: executor,
        isLocal: false,
      );
      await executor.executeAndWait('rm -f $quoted',
          timeout: const Duration(seconds: 10));
      return result;
    } catch (e) {
      return ChangeDryRun.unavailable('远端临时文件预检失败：$e');
    }
  }

  Future<ChangeDryRun> _runValidator({
    required ConfigValidator validator,
    required String fileForValidation,
    required CommandExecutor? executor,
    required bool isLocal,
  }) async {
    final command = validator.build(fileForValidation);
    final quotedPath = _shq(fileForValidation);
    if (!isLocal && (executor == null || !executor.isConnected)) {
      return ChangeDryRun.unavailable('SSH 未连接，无法执行预检');
    }
    try {
      final bool exists;
      if (isLocal) {
        exists = File(fileForValidation).existsSync() ||
            Directory(fileForValidation).existsSync();
      } else {
        exists = (await executor!.executeAndWait('test -e $quotedPath')).success;
      }
      if (!exists) {
        return ChangeDryRun.unavailable('目标文件不存在，跳过预检');
      }
      final _DryRunRaw result;
      if (isLocal) {
        final raw = await Process.run(
          validator.binary,
          validator.argsFor(fileForValidation),
          stdoutEncoding: systemEncoding,
          stderrEncoding: systemEncoding,
        );
        result = _DryRunRaw(
            raw.exitCode, '${raw.stdout}\n${raw.stderr}'.trim());
      } else {
        final raw = await executor!.executeAndWait(command,
            timeout: const Duration(seconds: 60));
        result = _DryRunRaw(raw.exitCode, raw.stdout);
      }
      return ChangeDryRun(
        available: true,
        success: result.exitCode == 0,
        command: command,
        output: _truncate(result.output, 4000),
      );
    } on ProcessException catch (e) {
      // 校验器根本没安装：这是“不可用”，不是“预检失败”。
      // 混为一谈会让没有 nginx 的开发机永远无法修改 nginx 配置。
      return ChangeDryRun.unavailable('校验器不可用：${e.message}');
    } catch (e) {
      return ChangeDryRun.unavailable('预检执行异常：$e');
    }
  }

  Future<ChangeDryRun> _dryRunForPackage({
    required String command,
    required CommandExecutor? executor,
    required bool isLocal,
  }) async {
    final dry = packageDryRunCommand(command);
    if (dry == null) {
      return ChangeDryRun.unavailable('无法把该包管理命令转换为模拟执行');
    }
    if (executor == null || !executor.isConnected) {
      return ChangeDryRun.unavailable('执行器未连接，无法模拟安装');
    }
    try {
      final result =
          await executor.executeAndWait(dry, timeout: const Duration(seconds: 90));
      return ChangeDryRun(
        available: true,
        success: result.success,
        command: dry,
        output: _truncate(result.stdout, 4000),
      );
    } catch (e) {
      return ChangeDryRun.unavailable('模拟安装执行失败：$e');
    }
  }

  static List<String> _verifyPlanFor(
      ChangePlanTargetType type, String target) {
    switch (type) {
      case ChangePlanTargetType.file:
        return [
          '校验配置文件语法（有校验器时已预演）',
          '重载/重启受影响服务，确认没有启动失败',
          '检查服务状态与监听端口',
        ];
      case ChangePlanTargetType.service:
        return [
          'systemctl is-active $target',
          'journalctl -u $target -n 20 --no-pager',
        ];
      case ChangePlanTargetType.package:
        return [
          '确认包版本与依赖关系',
          '检查依赖该包的服务状态',
        ];
      case ChangePlanTargetType.permission:
        return [
          '确认目标文件/目录权限符合预期',
          '确认相关服务仍可访问目标资源',
        ];
      case ChangePlanTargetType.command:
        return ['重新执行只读检查命令，确认目标状态符合预期'];
    }
  }

  /// 路径 → 可能受影响的服务（无画像时的保守推断）
  static List<String> _inferServicesFromPath(String path) {
    final lower = path.toLowerCase();
    final services = <String>{};
    if (lower.contains('nginx')) services.add('nginx');
    if (lower.contains('apache')) services.add('apache2');
    if (lower.contains('httpd')) services.add('httpd');
    if (lower.contains('sshd_config') || lower.contains('ssh/')) {
      services.add('sshd');
    }
    if (lower.contains('php')) {
      services.add('php-fpm');
    }
    if (lower.contains('mysql') || lower.contains('mariadb')) {
      services.add('mysql');
    }
    if (lower.contains('postgres')) {
      services.add('postgresql');
    }
    return services.toList();
  }

  /// 用主机画像收敛影响面：
  /// - 有画像：文件类只保留画像中确实存在的服务，服务类要求画像里存在该服务；
  /// - 无画像：保留路径推断并返回 false，UI 标注“影响面未验证”。
  static bool _applyProfileImpact(
    String hostId,
    ChangePlanTargetType type,
    String targetName,
    List<String> affectedServices,
  ) {
    final profile = HostProfilesDao.getCached(hostId);
    if (profile == null) return false;
    final known = profile.services.map((s) => s.name).toSet();
    switch (type) {
      case ChangePlanTargetType.file:
        affectedServices.removeWhere((s) => !known.contains(s));
        return true;
      case ChangePlanTargetType.service:
        return known.contains(targetName);
      case ChangePlanTargetType.package:
      case ChangePlanTargetType.permission:
      case ChangePlanTargetType.command:
        return false;
    }
  }

  static String _commandSummary(String command) {
    final oneLine = command.replaceAll(RegExp(r'\s+'), ' ').trim();
    return oneLine.length <= 120 ? oneLine : '${oneLine.substring(0, 120)}…';
  }

  static String _truncate(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}\n… 已截断';

  static String _shq(String s) => "'${s.replaceAll("'", "'\"'\"'")}'";
}

class _DryRunRaw {
  final int exitCode;
  final String output;
  const _DryRunRaw(this.exitCode, this.output);
}
