import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../core/safety_guard.dart';
import '../models/task_checkpoint.dart';
import '../models/task_rollback_report.dart';
import '../utils/audit_logger.dart' show AuditLogger;
import 'agent_logger.dart' show agentLogger;
import 'command_executor.dart';
import 'daos.dart';
import 'ssh_service.dart';

/// 任务级 checkpoint 服务 — 变更前采集内容级快照，任务结束可一键逆序回滚
///
/// 设计边界：
/// - 只负责“采集/回滚/清理”，不做审批；回滚必须由用户显式确认后调用；
/// - 远端备份放 `~/.ai_terminal/checkpoints/<taskId>/`（0700），不进入业务目录；
/// - 采集失败不阻断主任务：记录“不可恢复/未备份”，在回滚报告里如实呈现；
/// - 所有跨 await 的调用方仍需自己做代际检查（R1）。
class CheckpointService {
  CheckpointService({
    Future<Directory> Function()? supportDirProvider,
    this.maxFileBytes = 50 * 1024 * 1024,
    this.maxTaskBytes = 200 * 1024 * 1024,
    this.retentionDays = 7,
  }) : _supportDirProvider =
            supportDirProvider ?? getApplicationSupportDirectory;

  static const _uuid = Uuid();

  /// 本地 checkpoint 根目录（应用数据目录下的 checkpoints/）
  final Future<Directory> Function() _supportDirProvider;

  /// 单文件备份上限；超过则降级为“仅记录、不可恢复”
  final int maxFileBytes;

  /// 单任务备份总量上限；超过后后续文件不再备份
  final int maxTaskBytes;

  /// 保留天数（过期任务启动时清理）
  final int retentionDays;

  /// 远端 checkpoint 根目录（POSIX）
  static String remoteRoot(String taskId) =>
      '\$HOME/.ai_terminal/checkpoints/$taskId';

  /// 判断执行器是否本地会话
  static bool isLocalExecutor(CommandExecutor? executor) =>
      executor == null || executor is! SSHService;

  // ═══════════════════════════════════════════════════════
  // 生命周期
  // ═══════════════════════════════════════════════════════

  /// 创建（或复用）任务级 checkpoint
  Future<TaskCheckpoint> begin({
    required String taskId,
    required String hostId,
  }) async {
    final existing = await TaskCheckpointsDao.getByTaskId(taskId, hostId: hostId);
    if (existing != null) return existing;
    final cp = TaskCheckpoint(
      id: _uuid.v4(),
      taskId: taskId,
      hostId: hostId,
      status: CheckpointStatus.open,
      createdAt: DateTime.now(),
    );
    await TaskCheckpointsDao.upsert(cp);
    agentLogger.info('Checkpoint', '创建任务 checkpoint: ${cp.id} (task=$taskId)');
    return cp;
  }

  /// 任务结束收口：open → committed，设置过期时间
  Future<void> finalize(String taskId, {String? hostId}) async {
    final cp = await TaskCheckpointsDao.getByTaskId(taskId, hostId: hostId) ??
        (hostId == null ? await TaskCheckpointsDao.getByTaskId(taskId) : null);
    if (cp == null || cp.status != CheckpointStatus.open) return;
    final now = DateTime.now();
    await TaskCheckpointsDao.updateStatus(
      cp.id,
      CheckpointStatus.committed,
      finalizedAt: now,
      expiresAt: now.add(Duration(days: retentionDays)),
    );
  }

  /// 按任务 id 取 checkpoint（含条目数），供操作单显示“可回滚”入口
  Future<({TaskCheckpoint checkpoint, int entryCount})?> findForTask(
      String taskId) async {
    final cp = await TaskCheckpointsDao.getByTaskId(taskId);
    if (cp == null) return null;
    final count = await TaskCheckpointsDao.countEntries(cp.id);
    return (checkpoint: cp, entryCount: count);
  }

  /// 清理过期 checkpoint（DB 行 + 本地/远端备份目录）
  ///
  /// 失败只记日志，不影响主任务。
  Future<void> cleanupExpired() async {
    try {
      final now = DateTime.now();
      final expired = await TaskCheckpointsDao.getExpired(now);
      if (expired.isEmpty) return;
      // 先删备份内容再删库行：内容删除失败时保留库行，下次还能重试
      final root = await _localRoot();
      for (final cp in expired) {
        try {
          final dir = Directory(p.join(root.path, cp.taskId));
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } catch (e) {
          agentLogger.warn('Checkpoint', '删除过期备份目录失败 ${cp.taskId}: $e');
          continue;
        }
        await TaskCheckpointsDao.delete(cp.id);
      }
    } catch (e) {
      agentLogger.warn('Checkpoint', '清理过期 checkpoint 失败: $e');
    }
  }

  // ═══════════════════════════════════════════════════════
  // 采集
  // ═══════════════════════════════════════════════════════

  /// 变更前采集文件内容级快照
  ///
  /// [path] 远端为 POSIX 绝对路径，本机为本地路径。
  /// 返回 null 表示采集被跳过（参数非法等），调用方继续执行主变更。
  Future<CheckpointEntry?> captureFile({
    required String taskId,
    required String hostId,
    required String path,
    required CommandExecutor? executor,
    required bool isLocal,
    String? note,
  }) async {
    if (path.trim().isEmpty) return null;
    final cp = await begin(taskId: taskId, hostId: hostId);
    if (cp.sizeBytes >= maxTaskBytes) {
      return _recordUnbackedFile(
        cp: cp,
        path: path,
        note: '任务备份总量已达上限（${_mb(maxTaskBytes)}），该文件未备份',
      );
    }
    return isLocal
        ? _captureLocalFile(cp, path, note: note)
        : _captureRemoteFile(cp, path, executor, note: note);
  }

  /// 变更前采集服务状态
  Future<CheckpointEntry?> captureService({
    required String taskId,
    required String hostId,
    required String unit,
    required CommandExecutor? executor,
    required bool isLocal,
    bool useSudo = false,
    String? note,
  }) async {
    final service = unit.trim();
    if (service.isEmpty || service == 'user') return null;
    final cp = await begin(taskId: taskId, hostId: hostId);
    final before = <String, dynamic>{};
    String? rollbackCommand;

    try {
      if (isLocal && Platform.isWindows) {
        final status = await _runLocalPowerShell(
          "Get-Service -Name '${service.replaceAll("'", "''")}' "
          '-ErrorAction SilentlyContinue | '
          'Select-Object -ExpandProperty Status',
        );
        final startType = await _runLocalPowerShell(
          "Get-Service -Name '${service.replaceAll("'", "''")}' "
          '-ErrorAction SilentlyContinue | '
          "Select-Object -ExpandProperty StartType",
        );
        before['active'] = status?.trim();
        before['enabled'] = startType?.trim();
        rollbackCommand = _windowsServiceRollback(service, status, startType);
      } else if (executor != null && executor.isConnected) {
        final active = await _run(executor, 'systemctl is-active $service',
            timeout: const Duration(seconds: 10));
        final enabled = await _run(executor, 'systemctl is-enabled $service',
            timeout: const Duration(seconds: 10));
        final activeText = active.stdout.trim();
        final enabledText = enabled.stdout.trim();
        before['active'] = activeText;
        before['enabled'] = enabledText;
        rollbackCommand =
            _posixServiceRollback(service, activeText, enabledText,
                useSudo: useSudo);
      } else {
        before['note'] = '执行器未连接，服务状态未采集';
      }
    } catch (e) {
      before['error'] = '$e';
    }
    if (note != null) before['note'] = note;

    final entry = CheckpointEntry(
      id: _uuid.v4(),
      checkpointId: cp.id,
      kind: CheckpointEntryKind.service,
      target: service,
      before: before,
      rollbackCommand: rollbackCommand,
      sequence: await TaskCheckpointsDao.nextSequence(cp.id),
      createdAt: DateTime.now(),
    );
    await TaskCheckpointsDao.insertEntry(entry);
    return entry;
  }

  /// 变更前采集包版本
  Future<CheckpointEntry?> capturePackage({
    required String taskId,
    required String hostId,
    required String packageName,
    required CommandExecutor? executor,
    required bool isLocal,
  }) async {
    final pkg = packageName.trim();
    if (pkg.isEmpty) return null;
    final cp = await begin(taskId: taskId, hostId: hostId);
    final before = <String, dynamic>{};
    try {
      if (executor != null && executor.isConnected) {
        final dpkg = await _run(
          executor,
          'dpkg-query -W -f=\'\${Version}\' $pkg 2>/dev/null',
          timeout: const Duration(seconds: 10),
        );
        if (dpkg.success && dpkg.stdout.trim().isNotEmpty) {
          before['version'] = dpkg.stdout.trim();
          before['manager'] = 'dpkg';
        } else {
          final rpm = await _run(
            executor,
            'rpm -q --qf \'%{VERSION}-%{RELEASE}\' $pkg 2>/dev/null',
            timeout: const Duration(seconds: 10),
          );
          if (rpm.success && rpm.stdout.trim().isNotEmpty) {
            before['version'] = rpm.stdout.trim();
            before['manager'] = 'rpm';
          } else {
            before['installed'] = false;
          }
        }
      } else {
        before['note'] = '执行器未连接，包版本未采集';
      }
    } catch (e) {
      before['error'] = '$e';
    }

    final entry = CheckpointEntry(
      id: _uuid.v4(),
      checkpointId: cp.id,
      kind: CheckpointEntryKind.package,
      target: pkg,
      before: before,
      rollbackCommand: null,
      sequence: await TaskCheckpointsDao.nextSequence(cp.id),
      createdAt: DateTime.now(),
    );
    await TaskCheckpointsDao.insertEntry(entry);
    return entry;
  }

  /// 记录一条“命令级”变更（无内容备份，只保留命令与可推断的回滚命令）
  Future<CheckpointEntry?> captureCommand({
    required String taskId,
    required String hostId,
    required String command,
    required bool success,
    int? exitCode,
    String? rollbackCommand,
  }) async {
    if (command.trim().isEmpty) return null;
    final cp = await begin(taskId: taskId, hostId: hostId);
    final entry = CheckpointEntry(
      id: _uuid.v4(),
      checkpointId: cp.id,
      kind: CheckpointEntryKind.command,
      target: command.length > 300 ? '${command.substring(0, 300)}…' : command,
      before: {
        'command': command,
        'success': success,
        if (exitCode != null) 'exitCode': exitCode,
      },
      rollbackCommand: rollbackCommand,
      sequence: await TaskCheckpointsDao.nextSequence(cp.id),
      createdAt: DateTime.now(),
    );
    await TaskCheckpointsDao.insertEntry(entry);
    return entry;
  }

  Future<CheckpointEntry> _recordUnbackedFile({
    required TaskCheckpoint cp,
    required String path,
    required String note,
  }) async {
    final entry = CheckpointEntry(
      id: _uuid.v4(),
      checkpointId: cp.id,
      kind: CheckpointEntryKind.file,
      target: path,
      before: {'exists': true, 'note': note},
      sequence: await TaskCheckpointsDao.nextSequence(cp.id),
      createdAt: DateTime.now(),
    );
    await TaskCheckpointsDao.insertEntry(entry);
    return entry;
  }

  Future<CheckpointEntry?> _captureLocalFile(
    TaskCheckpoint cp,
    String path, {
    String? note,
  }) async {
    final file = File(path);
    final dir = Directory(path);
    final exists = file.existsSync();
    final isDir = dir.existsSync();
    if (!exists && !isDir) {
      // 文件当前不存在：回滚即删除任务期间新建的目标
      final entry = CheckpointEntry(
        id: _uuid.v4(),
        checkpointId: cp.id,
        kind: CheckpointEntryKind.file,
        target: path,
        before: {'exists': false, if (note != null) 'note': note},
        rollbackCommand: 'rm -f -- ${_shq(path)}',
        sequence: await TaskCheckpointsDao.nextSequence(cp.id),
        createdAt: DateTime.now(),
      );
      await TaskCheckpointsDao.insertEntry(entry);
      return entry;
    }
    if (isDir) {
      return _recordUnbackedFile(
        cp: cp,
        path: path,
        note: '目标为目录，未自动备份（需人工恢复）',
      );
    }

    final stat = file.statSync();
    if (stat.size > maxFileBytes) {
      return _recordUnbackedFile(
        cp: cp,
        path: path,
        note: '文件 ${_mb(stat.size)} 超过单文件上限 ${_mb(maxFileBytes)}，未备份',
      );
    }
    if (cp.sizeBytes + stat.size > maxTaskBytes) {
      return _recordUnbackedFile(
        cp: cp,
        path: path,
        note: '任务备份总量将超过上限 ${_mb(maxTaskBytes)}，该文件未备份',
      );
    }

    try {
      final bytes = await file.readAsBytes();
      final digest = crypto.sha256.convert(bytes).toString();
      final root = await _localRoot();
      final taskDir = Directory(p.join(root.path, cp.taskId));
      if (!taskDir.existsSync()) taskDir.createSync(recursive: true);
      final backup = File(p.join(taskDir.path, '$digest.bak'));
      if (!backup.existsSync()) {
        await backup.writeAsBytes(bytes, flush: true);
      }
      await TaskCheckpointsDao.addSize(cp.id, bytes.length);
      final entry = CheckpointEntry(
        id: _uuid.v4(),
        checkpointId: cp.id,
        kind: CheckpointEntryKind.file,
        target: path,
        backupPath: backup.path,
        before: {
          'exists': true,
          'size': bytes.length,
          'mode': stat.mode,
          'sha256': digest,
          if (note != null) 'note': note,
        },
        sequence: await TaskCheckpointsDao.nextSequence(cp.id),
        createdAt: DateTime.now(),
        sizeBytes: bytes.length,
      );
      await TaskCheckpointsDao.insertEntry(entry);
      return entry;
    } catch (e) {
      agentLogger.warn('Checkpoint', '本机文件快照失败 $path: $e');
      return _recordUnbackedFile(
        cp: cp,
        path: path,
        note: '本机快照失败：$e',
      );
    }
  }

  Future<CheckpointEntry?> _captureRemoteFile(
    TaskCheckpoint cp,
    String path,
    CommandExecutor? executor, {
    String? note,
  }) async {
    if (executor == null || !executor.isConnected) {
      return _recordUnbackedFile(
        cp: cp,
        path: path,
        note: 'SSH 未连接，文件未备份',
      );
    }
    final quoted = _shq(path);
    try {
      final stat = await _run(
        executor,
        'if [ -e $quoted ]; then stat -c \'%s|%a|%U|%G\' -- $quoted; '
        'elif [ -d $quoted ]; then echo DIR; else echo MISSING; fi',
        timeout: const Duration(seconds: 10),
      );
      final meta = stat.stdout.trim();
      if (meta == 'MISSING') {
        final entry = CheckpointEntry(
          id: _uuid.v4(),
          checkpointId: cp.id,
          kind: CheckpointEntryKind.file,
          target: path,
          before: {'exists': false, if (note != null) 'note': note},
          rollbackCommand: 'rm -f -- $quoted',
          sequence: await TaskCheckpointsDao.nextSequence(cp.id),
          createdAt: DateTime.now(),
        );
        await TaskCheckpointsDao.insertEntry(entry);
        return entry;
      }
      if (meta == 'DIR') {
        return await _recordUnbackedFile(
          cp: cp,
          path: path,
          note: '目标是目录，未自动备份（需人工恢复）',
        );
      }
      if (!stat.success || meta.isEmpty) {
        return await _recordUnbackedFile(
          cp: cp,
          path: path,
          note: '无法读取文件元数据（权限或 stat 不可用），未备份',
        );
      }

      final parts = meta.split('|');
      final size = int.tryParse(parts.first.trim()) ?? 0;
      final mode = parts.length > 1 ? parts[1].trim() : '';
      final owner = parts.length > 2 ? parts[2].trim() : '';
      final group = parts.length > 3 ? parts[3].trim() : '';
      if (size > maxFileBytes) {
        return await _recordUnbackedFile(
          cp: cp,
          path: path,
          note: '文件 ${_mb(size)} 超过单文件上限 ${_mb(maxFileBytes)}，未备份',
        );
      }
      if (cp.sizeBytes + size > maxTaskBytes) {
        return await _recordUnbackedFile(
          cp: cp,
          path: path,
          note: '任务备份总量将超过上限 ${_mb(maxTaskBytes)}，该文件未备份',
        );
      }

      final shaRes = await _run(
        executor,
        'sha256sum -- $quoted 2>/dev/null | cut -d\' \' -f1',
        timeout: const Duration(seconds: 30),
      );
      final sha = shaRes.stdout.trim();
      final dir = remoteRoot(cp.taskId);
      final backupName = sha.isNotEmpty ? sha : 'backup.${DateTime.now().millisecondsSinceEpoch}';
      final backup = '$dir/$backupName';
      final copy = await _run(
        executor,
        'mkdir -p $dir && chmod 700 $dir && cp -p -- $quoted $backup',
        timeout: const Duration(seconds: 120),
      );
      if (!copy.success) {
        return await _recordUnbackedFile(
          cp: cp,
          path: path,
          note: '远端备份失败：${copy.stdout.trim().isEmpty ? copy.exitCode : copy.stdout.trim()}',
        );
      }
      await TaskCheckpointsDao.addSize(cp.id, size);
      final entry = CheckpointEntry(
        id: _uuid.v4(),
        checkpointId: cp.id,
        kind: CheckpointEntryKind.file,
        target: path,
        backupPath: backup,
        before: {
          'exists': true,
          'size': size,
          'mode': mode,
          'owner': owner,
          'group': group,
          'sha256': sha,
          if (note != null) 'note': note,
        },
        sequence: await TaskCheckpointsDao.nextSequence(cp.id),
        createdAt: DateTime.now(),
        sizeBytes: size,
      );
      await TaskCheckpointsDao.insertEntry(entry);
      return entry;
    } catch (e) {
      agentLogger.warn('Checkpoint', '远端文件快照失败 $path: $e');
      return _recordUnbackedFile(
        cp: cp,
        path: path,
        note: '远端快照异常：$e',
      );
    }
  }

  // ═══════════════════════════════════════════════════════
  // 回滚
  // ═══════════════════════════════════════════════════════

  /// 回滚某任务的全部变更（逆序执行）
  ///
  /// [hostId] 非空时只回滚该主机的 checkpoint（多机发布按主机回滚）；
  /// [executor] 为 null 时只处理本机文件；
  /// 回滚本身是写操作，调用方必须先取得用户确认。
  Future<TaskRollbackReport> rollback(
    String taskId, {
    required CommandExecutor? executor,
    required bool isLocal,
    String? hostId,
    void Function(String message)? onProgress,
  }) async {
    final startedAt = DateTime.now();
    final reportItems = <RollbackItemResult>[];
    final cp = await TaskCheckpointsDao.getByTaskId(taskId, hostId: hostId);
    if (cp == null) {
      return TaskRollbackReport(
        checkpointId: '',
        taskId: taskId,
        hostId: 'local',
        startedAt: startedAt,
        finishedAt: DateTime.now(),
        items: const [],
      );
    }
    final entries = await TaskCheckpointsDao.getEntries(cp.id);
    var stop = false;
    for (final entry in entries.reversed) {
      if (stop) {
        reportItems.add(RollbackItemResult(
          target: entry.target,
          kind: entry.kind,
          success: false,
          skipped: true,
          message: '前序回滚失败，已停止后续步骤',
        ));
        continue;
      }
      onProgress?.call('正在回滚 ${entry.target} ...');
      final item = await _rollbackEntry(
        entry,
        executor: executor,
        isLocal: isLocal,
        hostId: cp.hostId,
      );
      reportItems.add(item);
      if (!item.success && !item.skipped) stop = true;
    }

    final report = TaskRollbackReport(
      checkpointId: cp.id,
      taskId: taskId,
      hostId: cp.hostId,
      startedAt: startedAt,
      finishedAt: DateTime.now(),
      items: reportItems,
    );
    final status = report.failureCount == 0 && report.skippedCount == 0
        ? CheckpointStatus.rolledBack
        : CheckpointStatus.partial;
    await TaskCheckpointsDao.updateStatus(cp.id, status,
        finalizedAt: DateTime.now());
    agentLogger.info('Checkpoint',
        '任务回滚结束: ${report.successCount} 成功 / ${report.failureCount} 失败 / ${report.skippedCount} 跳过');
    return report;
  }

  Future<RollbackItemResult> _rollbackEntry(
    CheckpointEntry entry, {
    required CommandExecutor? executor,
    required bool isLocal,
    required String hostId,
  }) async {
    switch (entry.kind) {
      case CheckpointEntryKind.file:
        return _rollbackFile(entry,
            executor: executor, isLocal: isLocal, hostId: hostId);
      case CheckpointEntryKind.service:
      case CheckpointEntryKind.command:
        return _rollbackCommand(entry, executor, hostId);
      case CheckpointEntryKind.package:
        final version = entry.before['version'];
        return RollbackItemResult(
          target: entry.target,
          kind: entry.kind,
          success: false,
          skipped: true,
          message: version == null
              ? '包回滚需人工确认（安装前版本未知）'
              : '包回滚需人工确认（安装前版本 $version）',
        );
    }
  }

  Future<RollbackItemResult> _rollbackFile(
    CheckpointEntry entry, {
    required CommandExecutor? executor,
    required bool isLocal,
    required String hostId,
  }) async {
    final exists = entry.before['exists'] == true;
    if (!exists) {
      // 任务期间新建的文件：回滚即删除
      try {
        if (isLocal) {
          final f = File(entry.target);
          final d = Directory(entry.target);
          if (f.existsSync()) {
            await f.delete();
            return RollbackItemResult(
              target: entry.target,
              kind: entry.kind,
              success: true,
              message: '已删除任务期间新建的文件',
            );
          }
          if (d.existsSync()) {
            return RollbackItemResult(
              target: entry.target,
              kind: entry.kind,
              success: false,
              skipped: true,
              message: '目标是任务期间新建的目录，未自动删除（需人工确认）',
            );
          }
          return RollbackItemResult(
            target: entry.target,
            kind: entry.kind,
            success: true,
            message: '目标已不存在，无需删除',
          );
        }
        if (executor == null || !executor.isConnected) {
          return _skipped(entry, 'SSH 未连接，无法删除新建文件');
        }
        final res = await _run(executor, 'rm -f -- ${_shq(entry.target)}',
            timeout: const Duration(seconds: 30));
        return RollbackItemResult(
          target: entry.target,
          kind: entry.kind,
          success: res.success,
          message: res.success ? '已删除任务期间新建的文件' : '删除新建文件失败',
          evidence: _evidence(res),
        );
      } catch (e) {
        return _failed(entry, '删除新建文件失败：$e');
      }
    }

    if (entry.backupPath == null || entry.backupPath!.isEmpty) {
      return RollbackItemResult(
        target: entry.target,
        kind: entry.kind,
        success: false,
        skipped: true,
        message: _unbackedReason(entry),
      );
    }

    if (isLocal) {
      return _restoreLocalFile(entry, hostId);
    }
    if (executor == null || !executor.isConnected) {
      return _skipped(entry, 'SSH 未连接，无法还原远端文件');
    }
    final displaced =
        '${entry.target}.displaced.${DateTime.now().millisecondsSinceEpoch}';
    final cmd = 'if [ -e ${_shq(entry.target)} ]; then mv -- ${_shq(entry.target)} ${_shq(displaced)}; fi; '
        'cp -p -- ${_shq(entry.backupPath!)} ${_shq(entry.target)}';
    final res = await _run(executor, cmd, timeout: const Duration(seconds: 120));
    await _auditRollback(hostId, cmd,
        ok: res.success, output: res.stdout);
    return RollbackItemResult(
      target: entry.target,
      kind: entry.kind,
      success: res.success,
      message: res.success
          ? '已从 checkpoint 还原（原文件已另存 .displaced）'
          : '还原失败',
      evidence: _evidence(res),
    );
  }

  Future<RollbackItemResult> _restoreLocalFile(
      CheckpointEntry entry, String hostId) async {
    final from = entry.backupPath!;
    final to = entry.target;
    try {
      final src = File(from);
      if (!src.existsSync()) {
        return _failed(entry, '本机备份已不存在：$from');
      }
      final parent = p.dirname(to);
      if (parent.isNotEmpty) {
        Directory(parent).createSync(recursive: true);
      }
      String? displaced;
      if (File(to).existsSync() || Directory(to).existsSync()) {
        displaced = '$to.displaced.${DateTime.now().millisecondsSinceEpoch}';
        if (Directory(to).existsSync()) {
          Directory(to).renameSync(displaced);
        } else {
          File(to).renameSync(displaced);
        }
      }
      await src.copy(to);
      await _auditRollback(hostId, 'RESTORE LOCAL $to',
          ok: true, output: null);
      return RollbackItemResult(
        target: to,
        kind: entry.kind,
        success: true,
        message: displaced == null
            ? '已从 checkpoint 还原本机文件'
            : '已还原本机文件（原文件已另存 $displaced）',
      );
    } catch (e) {
      await _auditRollback(hostId, 'RESTORE LOCAL $to',
          ok: false, output: '$e');
      return _failed(entry, '还原本机文件失败：$e');
    }
  }

  Future<RollbackItemResult> _rollbackCommand(
      CheckpointEntry entry, CommandExecutor? executor, String hostId) async {
    final command = entry.rollbackCommand?.trim();
    if (command == null || command.isEmpty) {
      return RollbackItemResult(
        target: entry.target,
        kind: entry.kind,
        success: false,
        skipped: true,
        message: '该变更没有可推断的回滚命令，需人工处理',
      );
    }
    if (SafetyGuard.check(command) == SafetyLevel.blocked) {
      return RollbackItemResult(
        target: entry.target,
        kind: entry.kind,
        success: false,
        skipped: true,
        message: '回滚命令被安全策略拦截：$command',
      );
    }
    if (executor == null || !executor.isConnected) {
      return _skipped(entry, 'SSH 未连接，无法执行回滚命令');
    }
    final res = await _run(executor, command,
        timeout: const Duration(seconds: 120));
    await _auditRollback(hostId, command,
        ok: res.success, output: res.stdout);
    return RollbackItemResult(
      target: entry.target,
      kind: entry.kind,
      success: res.success,
      message: res.success ? '回滚命令执行成功：$command' : '回滚命令执行失败：$command',
      evidence: _evidence(res),
    );
  }

  RollbackItemResult _skipped(CheckpointEntry entry, String message) =>
      RollbackItemResult(
        target: entry.target,
        kind: entry.kind,
        success: false,
        skipped: true,
        message: message,
      );

  RollbackItemResult _failed(CheckpointEntry entry, String message) =>
      RollbackItemResult(
        target: entry.target,
        kind: entry.kind,
        success: false,
        message: message,
      );

  String _unbackedReason(CheckpointEntry entry) {
    final note = entry.before['note'];
    if (note is String && note.trim().isNotEmpty) return note;
    return '未备份（超出上限或不可读），需人工恢复';
  }

  // ═══════════════════════════════════════════════════════
  // 辅助
  // ═══════════════════════════════════════════════════════

  Future<Directory> _localRoot() async {
    final support = await _supportDirProvider();
    return Directory(p.join(support.path, 'checkpoints'));
  }

  Future<CommandResult> _run(CommandExecutor executor, String command,
      {Duration timeout = const Duration(seconds: 60)}) {
    return executor.executeAndWait(command, timeout: timeout);
  }

  Future<String?> _runLocalPowerShell(String command) async {
    try {
      final result = await Process.run(
        'powershell',
        ['-NoProfile', '-NonInteractive', '-Command', command],
      );
      if (result.exitCode != 0) return null;
      final out = result.stdout?.toString().trim() ?? '';
      return out.isEmpty ? null : out;
    } catch (_) {
      return null;
    }
  }

  String? _windowsServiceRollback(
      String service, String? status, String? startType) {
    final isStopped = (status ?? '').toLowerCase().contains('stopped');
    final start = isStopped ? 'Stop-Service' : 'Start-Service';
    final quoted = service.replaceAll("'", "''");
    final buf = StringBuffer("$start -Name '$quoted' -ErrorAction SilentlyContinue");
    if (startType != null && startType.trim().isNotEmpty) {
      final type = startType.trim().toLowerCase();
      final target = type.contains('automatic')
          ? 'Automatic'
          : type.contains('manual')
              ? 'Manual'
              : type.contains('disabled')
                  ? 'Disabled'
                  : null;
      if (target != null) {
        buf.write("; Set-Service -Name '$quoted' -StartupType $target");
      }
    }
    return buf.toString();
  }

  String? _posixServiceRollback(
      String unit, String activeText, String enabledText,
      {required bool useSudo}) {
    final prefix = useSudo ? 'sudo ' : '';
    final commands = <String>[];
    if (activeText == 'active') {
      commands.add('${prefix}systemctl start $unit');
    } else if (activeText == 'inactive' ||
        activeText == 'failed' ||
        activeText == 'unknown') {
      commands.add('${prefix}systemctl stop $unit');
    }
    if (enabledText == 'enabled') {
      commands.add('${prefix}systemctl enable $unit');
    } else if (enabledText == 'disabled') {
      commands.add('${prefix}systemctl disable $unit');
    }
    if (commands.isEmpty) return null;
    return commands.join(' ; ');
  }

  Future<void> _auditRollback(String hostId, String command,
      {required bool ok, String? output}) async {
    final preview = output?.substring(0, output.length.clamp(0, 500));
    try {
      await AuditLogger.log(
        hostId: hostId,
        command: 'ROLLBACK $command',
        safetyLevel: 'warn',
        output: preview ?? (ok ? null : '(回滚命令执行失败)'),
        executed: true,
      );
    } catch (_) {
      // 审计失败不能阻断已经执行的回滚
    }
  }

  static String _evidence(CommandResult res) {
    final text = res.stdout.trim().isNotEmpty ? res.stdout.trim() : res.stderr.trim();
    if (text.isEmpty) return 'exit ${res.exitCode}';
    return text.length <= 500 ? text : text.substring(0, 500);
  }

  static String _shq(String s) => "'${s.replaceAll("'", "'\"'\"'")}'";

  static String _mb(int bytes) {
    if (bytes >= 1024 * 1024) {
      final mb = bytes / (1024 * 1024);
      return '${mb.toStringAsFixed(mb >= 10 ? 0 : 1)}MB';
    }
    return '${(bytes / 1024).toStringAsFixed(0)}KB';
  }
}
