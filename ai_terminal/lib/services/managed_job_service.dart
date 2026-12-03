import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../models/managed_job.dart';
import '../utils/audit_logger.dart';
import 'agent_logger.dart' show agentLogger;
import 'command_executor.dart';
import 'daos.dart';

/// 托管作业启动/查询失败（带可展示给模型与用户的原因）
class ManagedJobException implements Exception {
  ManagedJobException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 托管后台作业服务（WP5）
///
/// 目标：备份/构建/迁移/rsync 等长任务能启动、轮询、看日志、取消，
/// 退出码可观测；用托管作业替代 `nohup ... &` 这种没有退出码的黑盒。
///
/// 平台实现（不需要 grep ps，不依赖当前 PTY 的 shell 类型）：
/// - POSIX：写 `run.sh`（子 shell 包裹用户命令 → 退出码落 `job.exit`），
///   用 `setsid`（缺失时 `nohup`）脱离会话，后台 pid 即进程组号；
/// - Windows：用 PowerShell `-EncodedCommand` 启动一个隐藏的 PowerShell
///   wrapper，`Start-Process -PassThru` 拿 pid，wrapper 负责写退出码。
///
/// 设计约束：
/// - 作业独立于 Agent 任务生命周期运行（任务结束/断线不杀作业）；
/// - 所有轮询/日志走 `runOnce`，不污染交互终端；
/// - 日志只回尾部并截断，避免撑爆模型上下文；
/// - 作业命令仍由调用方（工具层）过 SafetyGuard。
class ManagedJobService {
  ManagedJobService({
    this.ttl = const Duration(days: 7),
    this.maxPerHost = 3,
    this.logTailChars = 8000,
  });

  /// 作业记录与远端文件的保留时长
  final Duration ttl;

  /// 每主机同时运行（starting/running）的作业上限
  final int maxPerHost;

  /// 单次日志输出字符上限
  final int logTailChars;

  /// job_logs 单次行数上限
  static const int maxTailLines = 400;

  /// 本地守护超时（仅 app 进程存活期间有效）
  final Map<String, Timer> _timeoutTimers = {};

  // ═══════════════════════════════════════════════════════
  // 启动
  // ═══════════════════════════════════════════════════════

  Future<ManagedJob> start({
    required String hostId,
    String? taskId,
    required String command,
    String description = '',
    required CommandExecutor executor,
    required bool isLocal,
    int? timeoutSeconds,
  }) async {
    final trimmed = command.trim();
    if (trimmed.isEmpty) {
      throw ManagedJobException('job_start 需要非空 command');
    }
    if (!executor.isConnected) {
      throw ManagedJobException('当前主机未连接，无法启动作业');
    }
    final active = await ManagedJobsDao.countActive(hostId);
    if (active >= maxPerHost) {
      throw ManagedJobException(
          '该主机已有 $active 个运行中的托管作业（上限 $maxPerHost）；'
          '请先用 job_status 查看、job_cancel 取消，或等待其结束。');
    }

    final now = DateTime.now();
    final id = 'job_${now.millisecondsSinceEpoch}_'
        '${Random().nextInt(1 << 16).toRadixString(16)}';
    final platform = await _detectPlatform(executor, isLocal);
    var job = ManagedJob(
      id: id,
      hostId: hostId,
      taskId: taskId,
      command: trimmed,
      description: description.trim(),
      status: ManagedJobStatus.starting,
      startedAt: now,
      expiresAt: now.add(ttl),
      platform: platform,
    );
    await ManagedJobsDao.upsert(job);

    try {
      final started = job.isWindows
          ? await _startWindows(job, executor)
          : await _startPosix(job, executor);
      await ManagedJobsDao.upsert(started);
      if (timeoutSeconds != null && timeoutSeconds > 0) {
        _timeoutTimers[id] = Timer(Duration(seconds: timeoutSeconds), () {
          _timeoutTimers.remove(id);
          final cached = ManagedJobsDao.getCachedById(id);
          if (cached != null && cached.isActive) {
            agentLogger.warn('ManagedJob',
                '作业 $id 超过本地守护超时 ${timeoutSeconds}s，自动取消');
            unawaited(cancel(cached, executor: executor).catchError((Object e) {
              agentLogger.warn('ManagedJob', '超时自动取消失败: $e');
              return cached;
            }));
          }
        });
      }
      agentLogger.info('ManagedJob',
          '已启动作业 $id (host=$hostId, pid=${started.pid}, platform=$platform)');
      return started;
    } catch (e) {
      await ManagedJobsDao.updateStatus(id, ManagedJobStatus.failed,
          finishedAt: DateTime.now());
      rethrow;
    }
  }

  // ═══════════════════════════════════════════════════════
  // 状态 / 日志 / 取消
  // ═══════════════════════════════════════════════════════

  /// 轮询并落库；已结束的作业原样返回
  Future<ManagedJob> refresh(
    ManagedJob job, {
    required CommandExecutor executor,
  }) async {
    if (!job.isActive) return job;
    final pid = job.pid;
    if (pid == null) {
      await ManagedJobsDao.updateStatus(job.id, ManagedJobStatus.lost,
          finishedAt: DateTime.now());
      return ManagedJobsDao.getCachedById(job.id) ?? job;
    }
    _JobState state;
    try {
      state = job.isWindows
          ? await _pollWindows(job, executor)
          : await _pollPosix(job, executor);
    } catch (e) {
      agentLogger.warn('ManagedJob', '作业 ${job.id} 状态轮询失败: $e');
      return job;
    }
    switch (state.kind) {
      case _JobStateKind.running:
        if (job.status == ManagedJobStatus.starting) {
          await ManagedJobsDao.upsert(job.copyWith(status: ManagedJobStatus.running));
          return ManagedJobsDao.getCachedById(job.id) ?? job;
        }
        return job;
      case _JobStateKind.exited:
        final code = state.exitCode ?? -1;
        final finished = code == 0
            ? ManagedJobStatus.exited
            : ManagedJobStatus.failed;
        _timeoutTimers.remove(job.id)?.cancel();
        await ManagedJobsDao.updateStatus(job.id, finished,
            exitCode: code, finishedAt: DateTime.now());
        final latest = ManagedJobsDao.getCachedById(job.id) ?? job;
        await _auditFinished(latest);
        return latest;
      case _JobStateKind.lost:
        _timeoutTimers.remove(job.id)?.cancel();
        await ManagedJobsDao.updateStatus(job.id, ManagedJobStatus.lost,
            finishedAt: DateTime.now());
        return ManagedJobsDao.getCachedById(job.id) ?? job;
    }
  }

  /// 尾部日志（已按字符上限截断）
  Future<String> logs(
    ManagedJob job, {
    required CommandExecutor executor,
    int tail = 100,
  }) async {
    final lines = tail.clamp(1, maxTailLines);
    final logPath = job.logPath;
    if (logPath == null || logPath.isEmpty) return '';
    try {
      final raw = job.isWindows
          ? await _logsWindows(job, executor, lines)
          : await executor.runOnce(
              'tail -n $lines ${_posixQuote(logPath)} 2>/dev/null',
              timeout: const Duration(seconds: 15),
            );
      return _limitChars(raw, logTailChars);
    } catch (e) {
      agentLogger.warn('ManagedJob', '读取作业 ${job.id} 日志失败: $e');
      return '';
    }
  }

  /// 取消作业（先 TERM，宽限 1s 后仍在则 KILL）
  Future<ManagedJob> cancel(
    ManagedJob job, {
    required CommandExecutor executor,
    bool force = false,
  }) async {
    if (!job.isActive) return job;
    _timeoutTimers.remove(job.id)?.cancel();
    final pid = job.pid;
    if (pid == null) {
      await ManagedJobsDao.updateStatus(job.id, ManagedJobStatus.cancelled,
          finishedAt: DateTime.now());
      return ManagedJobsDao.getCachedById(job.id) ?? job;
    }
    try {
      if (job.isWindows) {
        await _cancelWindows(job, executor, pid);
      } else {
        await _cancelPosix(job, executor, pid, force: force);
      }
    } catch (e) {
      agentLogger.warn('ManagedJob', '取消作业 ${job.id} 失败: $e');
      throw ManagedJobException('取消作业 ${job.id} 失败：$e');
    }
    await ManagedJobsDao.updateStatus(job.id, ManagedJobStatus.cancelled,
        finishedAt: DateTime.now());
    return ManagedJobsDao.getCachedById(job.id) ?? job;
  }

  Future<List<ManagedJob>> list({
    String? hostId,
    bool activeOnly = false,
    int limit = 50,
  }) {
    return ManagedJobsDao.getAll(
        hostId: hostId, activeOnly: activeOnly, limit: limit);
  }

  /// 刷新某主机的所有活动作业（job_list 用），逐台串行避免打爆连接
  Future<List<ManagedJob>> refreshActive(
    List<ManagedJob> jobs, {
    required CommandExecutor executor,
  }) async {
    final out = <ManagedJob>[];
    for (final job in jobs) {
      out.add(await refresh(job, executor: executor));
    }
    return out;
  }

  /// 过期作业清理：DB 永远清；远端文件在下次 start 时按 mtime 顺带清理。
  ///
  /// 引擎在任务启动时异步调用；DB 未初始化（如单测环境）时降级为跳过，
  /// 绝不能让清理失败打断任务启动。
  Future<int> cleanupExpired() async {
    try {
      final expired = await ManagedJobsDao.getExpired(DateTime.now());
      if (expired.isEmpty) return 0;
      await ManagedJobsDao.deleteExpired(DateTime.now());
      for (final job in expired) {
        _timeoutTimers.remove(job.id)?.cancel();
      }
      return expired.length;
    } catch (e) {
      agentLogger.warn('ManagedJob', '清理过期作业失败(忽略): $e');
      return 0;
    }
  }

  /// 取消所有本地守护定时器（测试/退出用）
  void disposeTimers() {
    for (final t in _timeoutTimers.values) {
      t.cancel();
    }
    _timeoutTimers.clear();
  }

  // ═══════════════════════════════════════════════════════
  // POSIX
  // ═══════════════════════════════════════════════════════

  Future<ManagedJob> _startPosix(
      ManagedJob job, CommandExecutor executor) async {
    final home = (await executor.runOnce(r'printf %s "$HOME"',
            timeout: const Duration(seconds: 8)))
        .trim();
    if (home.isEmpty) {
      throw ManagedJobException('无法解析远端 HOME 目录，作业未启动');
    }
    final dir = '$home/.ai_terminal/jobs/${job.id}';
    final script = '$dir/run.sh';
    final log = '$dir/job.log';
    final exitPath = '$dir/job.exit';

    await _ensureRemoteDir(executor, dir);
    await _cleanupRemotePosix(executor, '$home/.ai_terminal/jobs');

    // 子 shell 包裹：用户命令里的 exit 只退出子 shell，不会跳过退出码落盘
    final scriptBody = '#!/bin/sh\n'
        'cd "\$HOME" 2>/dev/null || true\n'
        '(\n'
        '${job.command}\n'
        ')\n'
        'echo \$? > ${_posixQuote(exitPath)}\n';
    final written = await executor.writeFileViaPty(
      path: script,
      content: Uint8List.fromList(utf8.encode(scriptBody)),
      timeout: const Duration(seconds: 30),
    );
    if (!written.success) {
      throw ManagedJobException(
          '写入作业脚本失败: ${written.stderr.isEmpty ? written.failureReason ?? '未知错误' : written.stderr}');
    }
    final launch = await executor.executeAndWait(
      'chmod 700 ${_posixQuote(script)} 2>/dev/null; '
      'if command -v setsid >/dev/null 2>&1; then '
      'setsid sh ${_posixQuote(script)} > ${_posixQuote(log)} 2>&1 < /dev/null & '
      'else nohup sh ${_posixQuote(script)} > ${_posixQuote(log)} 2>&1 < /dev/null & fi; '
      'echo JOBNPID:\$!',
      timeout: const Duration(seconds: 25),
    );
    final pid = _parsePid(launch.stdout, 'JOBNPID:');
    if (pid == null) {
      throw ManagedJobException(
          '启动作业失败（未拿到 pid）：${_oneLine(launch.stdout)} ${_oneLine(launch.stderr)}');
    }
    // 极短命命令可能在 echo pid 前就已退出；立即查一次，能拿到退出码就收口
    final started = job.copyWith(
      pid: pid,
      logPath: log,
      exitPath: exitPath,
      status: ManagedJobStatus.running,
    );
    final immediate = await _pollPosix(started, executor);
    if (immediate.kind == _JobStateKind.exited) {
      final code = immediate.exitCode ?? -1;
      return started.copyWith(
        status: code == 0 ? ManagedJobStatus.exited : ManagedJobStatus.failed,
        exitCode: code,
        finishedAt: DateTime.now(),
      );
    }
    return started;
  }

  Future<_JobState> _pollPosix(
      ManagedJob job, CommandExecutor executor) async {
    final pid = job.pid;
    final exitPath = job.exitPath;
    if (pid == null || exitPath == null) return const _JobState.lost();
    final raw = await executor.runOnce(
      'if [ -f ${_posixQuote(exitPath)} ]; then '
      'echo "EXIT:\$(cat ${_posixQuote(exitPath)} 2>/dev/null)"; '
      'elif kill -0 $pid 2>/dev/null; then echo RUNNING; '
      'else echo LOST; fi',
      timeout: const Duration(seconds: 10),
    );
    return _parseState(raw);
  }

  Future<void> _cancelPosix(ManagedJob job, CommandExecutor executor, int pid,
      {bool force = false}) async {
    if (force) {
      await executor.runOnce(
        'kill -KILL -$pid 2>/dev/null || kill -KILL $pid 2>/dev/null; true',
        timeout: const Duration(seconds: 10),
      );
      return;
    }
    await executor.runOnce(
      'kill -TERM -$pid 2>/dev/null || kill -TERM $pid 2>/dev/null; true',
      timeout: const Duration(seconds: 10),
    );
    // 宽限 1 秒；进程组仍在则升级为 KILL
    await Future<void>.delayed(const Duration(milliseconds: 900));
    final state = await _pollPosix(job, executor);
    if (state.kind == _JobStateKind.running) {
      await executor.runOnce(
        'kill -KILL -$pid 2>/dev/null || kill -KILL $pid 2>/dev/null; true',
        timeout: const Duration(seconds: 10),
      );
    }
  }

  Future<void> _cleanupRemotePosix(
      CommandExecutor executor, String baseDir) async {
    try {
      final days = max(1, ttl.inDays);
      await executor.runOnce(
        'find ${_posixQuote(baseDir)} -mindepth 1 -maxdepth 1 '
        "-type d -name 'job_*' -mtime +$days -exec rm -rf {} + 2>/dev/null; true",
        timeout: const Duration(seconds: 15),
      );
    } catch (_) {
      // 清理失败不影响本次启动
    }
  }

  // ═══════════════════════════════════════════════════════
  // Windows
  // ═══════════════════════════════════════════════════════

  Future<ManagedJob> _startWindows(
      ManagedJob job, CommandExecutor executor) async {
    final homeRaw = await executor.runOnce(
      _psEncoded(r'Write-Output $env:USERPROFILE'),
      timeout: const Duration(seconds: 10),
    );
    final home = homeRaw.trim().split(RegExp(r'\r?\n')).last.trim();
    if (home.isEmpty) {
      throw ManagedJobException('无法解析 Windows USERPROFILE，作业未启动');
    }
    final dir = '$home\\.ai_terminal\\jobs\\${job.id}';
    final log = '$dir\\job.out';
    final err = '$dir\\job.err';
    final exitPath = '$dir\\job.exit';

    final cmdB64 = base64Encode(utf8.encode(job.command));
    final exitQ = _psQuote(exitPath);
    final errQ = _psQuote(err);
    final logQ = _psQuote(log);
    final dirQ = _psQuote(dir);
    final startScript = '''
\$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $dirQ | Out-Null
\$cmdText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$cmdB64'))
\$wrapper = "Set-Location ([Environment]::GetFolderPath('UserProfile'))`r`n" +
  "`\$global:LASTEXITCODE = 0`r`n" +
  "`\$code = 0`r`n" +
  "try {`r`n" +
  \$cmdText + "`r`n" +
  "if (-not `\$?) { `\$code = 1 }`r`n" +
  "if (`\$LASTEXITCODE -ne 0) { `\$code = `\$LASTEXITCODE }`r`n" +
  "} catch { `\$_ | Out-String | Add-Content -LiteralPath $errQ; `\$code = 1 }`r`n" +
  "Set-Content -LiteralPath $exitQ -Value `\$code -Encoding ASCII"
\$w64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(\$wrapper))
\$p = Start-Process -FilePath 'powershell.exe' `
  -ArgumentList '-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand',\$w64 `
  -WindowStyle Hidden -PassThru -RedirectStandardOutput $logQ -RedirectStandardError $errQ
Write-Output ("JOBPID:" + \$p.Id)
''';
    final launch = await executor.executeAndWait(_psEncoded(startScript),
        timeout: const Duration(seconds: 40));
    final pid = _parsePid(launch.stdout, 'JOBPID:');
    if (pid == null) {
      throw ManagedJobException(
          '启动作业失败（未拿到 pid）：${_oneLine(launch.stdout)} ${_oneLine(launch.stderr)}');
    }
    final started = job.copyWith(
      pid: pid,
      logPath: log,
      exitPath: exitPath,
      status: ManagedJobStatus.running,
    );
    // 清掉 7 天前的旧作业目录（best effort）
    try {
      final days = max(1, ttl.inDays);
      final baseQ = _psQuote('$home\\.ai_terminal\\jobs');
      await executor.runOnce(
        _psEncoded('Get-ChildItem -LiteralPath $baseQ -Directory '
            "-ErrorAction SilentlyContinue | "
            "Where-Object { \$_.Name -like 'job_*' -and \$_.LastWriteTime -lt (Get-Date).AddDays(-$days) } | "
            'Remove-Item -Recurse -Force -ErrorAction SilentlyContinue'),
        timeout: const Duration(seconds: 20),
      );
    } catch (_) {}
    return started;
  }

  Future<_JobState> _pollWindows(
      ManagedJob job, CommandExecutor executor) async {
    final pid = job.pid;
    final exitPath = job.exitPath;
    if (pid == null || exitPath == null) return const _JobState.lost();
    final script = '''
if (Test-Path -LiteralPath ${_psQuote(exitPath)}) {
  \$c = (Get-Content -LiteralPath ${_psQuote(exitPath)} -Raw).Trim()
  Write-Output ("EXIT:" + \$c)
  return
}
if (Get-Process -Id $pid -ErrorAction SilentlyContinue) { Write-Output 'RUNNING' }
else { Write-Output 'LOST' }
''';
    final raw = await executor.runOnce(_psEncoded(script),
        timeout: const Duration(seconds: 15));
    return _parseState(raw);
  }

  Future<String> _logsWindows(
      ManagedJob job, CommandExecutor executor, int lines) async {
    final logPath = job.logPath!;
    final errPath = '$logPath.err';
    final script = '''
\$all = @()
if (Test-Path -LiteralPath ${_psQuote(logPath)}) {
  \$all += @(Get-Content -LiteralPath ${_psQuote(logPath)} -Tail $lines -ErrorAction SilentlyContinue)
}
if (Test-Path -LiteralPath ${_psQuote(errPath)}) {
  \$all += @(Get-Content -LiteralPath ${_psQuote(errPath)} -Tail $lines -ErrorAction SilentlyContinue)
}
(\$all | Select-Object -Last $lines) -join "`n"
''';
    return executor.runOnce(_psEncoded(script),
        timeout: const Duration(seconds: 20));
  }

  Future<void> _cancelWindows(
      ManagedJob job, CommandExecutor executor, int pid) async {
    final script = '''
\$out = & taskkill /PID $pid /T /F 2>&1
Write-Output (\$out | Out-String)
''';
    await executor.runOnce(_psEncoded(script),
        timeout: const Duration(seconds: 15));
  }

  // ═══════════════════════════════════════════════════════
  // 平台/命令辅助
  // ═══════════════════════════════════════════════════════

  Future<String> _detectPlatform(
      CommandExecutor executor, bool isLocal) async {
    if (isLocal) return Platform.isWindows ? 'windows' : 'posix';
    try {
      final uname = (await executor.runOnce('uname -s 2>/dev/null',
              timeout: const Duration(seconds: 6)))
          .trim();
      if (uname.isNotEmpty) return 'posix';
      final win = (await executor.runOnce(
              _psEncoded(r'Write-Output $env:OS'),
              timeout: const Duration(seconds: 10)))
          .trim();
      if (win.toLowerCase().contains('windows')) return 'windows';
    } catch (_) {
      // 探测失败按 POSIX 处理：这是绝大多数远端环境
    }
    return 'posix';
  }

  Future<void> _ensureRemoteDir(
      CommandExecutor executor, String dir) async {
    final r = await executor.executeAndWait(
        'mkdir -p ${_posixQuote(dir)}',
        timeout: const Duration(seconds: 15));
    if (!r.success) {
      throw ManagedJobException(
          '创建作业目录失败：${r.stderr.isEmpty ? r.failureReason ?? '未知错误' : r.stderr}');
    }
  }

  Future<void> _auditFinished(ManagedJob job) async {
    // 作业结束补一条审计：命令原文 + 退出码，便于事后追溯（失败不影响主流程）
    try {
      final out = job.exitCode == null ? '' : ' (exit=${job.exitCode})';
      await AuditLogger.log(
        hostId: job.hostId,
        command: job.command,
        safetyLevel: 'warn',
        output: '${job.statusLabel}$out',
        executed: true,
      );
    } catch (e) {
      agentLogger.warn('ManagedJob', '作业结束审计失败(忽略): $e');
    }
  }

  static int? _parsePid(String output, String prefix) {
    for (final line in output.split(RegExp(r'\r?\n'))) {
      final idx = line.indexOf(prefix);
      if (idx >= 0) {
        final tail = line.substring(idx + prefix.length).trim();
        final match = RegExp(r'^\d+').firstMatch(tail);
        if (match != null) return int.tryParse(match.group(0)!);
      }
    }
    return null;
  }

  static _JobState _parseState(String raw) {
    final text = raw.trim();
    for (final line in text.split(RegExp(r'\r?\n'))) {
      final t = line.trim();
      if (t.startsWith('EXIT:')) {
        final code = int.tryParse(t.substring(5).trim());
        return _JobState.exited(code ?? -1);
      }
      if (t == 'RUNNING') return const _JobState.running();
      if (t == 'LOST') return const _JobState.lost();
    }
    // 空输出（连接抖动/命令不存在）不误判为结束
    return const _JobState.running();
  }

  static String _posixQuote(String value) =>
      "'${value.replaceAll("'", "'\\''")}'";

  static String _psQuote(String value) =>
      "'${value.replaceAll("'", "''")}'";

  /// PowerShell `-EncodedCommand` 需要 UTF-16LE 的 Base64。
  /// 用它代替层层引号拼接：路径带空格、命令带引号都不会被宿主 shell 改写。
  static String _psEncoded(String script) {
    final units = script.codeUnits;
    final bytes = Uint8List(units.length * 2);
    for (var i = 0; i < units.length; i++) {
      bytes[i * 2] = units[i] & 0xFF;
      bytes[i * 2 + 1] = (units[i] >> 8) & 0xFF;
    }
    return 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass '
        '-EncodedCommand ${base64Encode(bytes)}';
  }

  static String _limitChars(String text, int limit) {
    if (text.length <= limit) return text;
    return '…（已截断，仅保留尾部 ${limit ~/ 2} 字符）\n'
        '${text.substring(text.length - limit ~/ 2)}';
  }

  static String _oneLine(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim();
}

enum _JobStateKind { running, exited, lost }

class _JobState {
  const _JobState.running()
      : kind = _JobStateKind.running,
        exitCode = null;
  const _JobState.lost()
      : kind = _JobStateKind.lost,
        exitCode = null;
  const _JobState.exited(int this.exitCode) : kind = _JobStateKind.exited;

  final _JobStateKind kind;
  final int? exitCode;
}
