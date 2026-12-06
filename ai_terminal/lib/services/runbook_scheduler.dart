import 'dart:async';
import 'dart:io';

import 'package:uuid/uuid.dart';

import '../core/safety_guard.dart';
import '../core/permission_policy.dart';
import '../models/agent_permission_mode.dart';
import '../models/runbook.dart';
import '../models/runbook_schedule.dart';
import 'agent_logger.dart' show agentLogger;
import 'command_executor.dart';
import 'command_runner.dart' show CommandPreflight;
import 'change_window_service.dart';
import 'daos.dart';
import 'notification_service.dart';

const _uuid = Uuid();

/// Agent 启动结果
enum AgentStartOutcome { started, busy, noExecutor, notConfigured, failed }

typedef ScheduleExecutorResolver = CommandExecutor? Function(String hostId);
typedef ScheduleAgentStarter = Future<AgentStartOutcome> Function(
    Runbook runbook, RunbookSchedule schedule, String content);
typedef ScheduleNotifier = Future<bool> Function(
    RunbookSchedule schedule, RunbookRunRecord run);

/// 定时 Runbook 调度器（WP7）
///
/// 只在 app 运行期间调度（桌面端优先）；不做系统级守护进程。
/// 错过执行由 catchUp 决定补跑一次或跳过并留痕；每次执行的开始/结束、
/// 结果与证据都落 runbook_runs，失败不静默。
///
/// 测试可以通过注入 [now] 假时钟、resolver、agentStarter、notifier 完全离线驱动。
class RunbookScheduler {
  RunbookScheduler({
    DateTime Function()? now,
    this.executorResolver,
    this.agentStarter,
    this.runbookLookup,
    this.notifier,
    this.tickInterval = const Duration(seconds: 30),
    this.missedGrace = const Duration(minutes: 2),
    this.commandTimeout = const Duration(minutes: 10),
  }) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final ScheduleExecutorResolver? executorResolver;
  final ScheduleAgentStarter? agentStarter;
  final RunbookLookup? runbookLookup;
  final ScheduleNotifier? notifier;
  final Duration tickInterval;

  /// 超过该宽限仍算“错过执行”（用于 catchUp/跳过判定）
  final Duration missedGrace;
  final Duration commandTimeout;

  Timer? _timer;
  bool _ticking = false;
  final Set<String> _runningScheduleIds = {};

  bool get isRunning => _timer != null;

  void start() {
    if (_timer != null) return;
    _timer = Timer.periodic(tickInterval, (_) {
      unawaited(tick());
    });
    // 上次进程异常退出可能留下“执行中”记录：先收口，再启动调度
    unawaited(_recoverStaleRuns());
    // 启动立即补一轮：app 重启后 nextRun 已过期也能按策略处理
    unawaited(tick());
  }

  Future<void> _recoverStaleRuns() async {
    try {
      final count = await RunbookRunsDao.failStaleRunning(
          reason: 'App 上次退出时该次执行未完成（已标记失败）');
      if (count > 0) {
        agentLogger.warn('RunbookScheduler', '已将 $count 条遗留的 running 执行记录标记为失败');
      }
    } catch (e) {
      agentLogger.warn('RunbookScheduler', '清理遗留执行记录失败(忽略): $e');
    }
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// 单次调度检查（测试直接调用）
  ///
  /// [awaitExecutions] 为 true 时会等待本次触发的执行完成（测试用）。
  Future<void> tick({bool awaitExecutions = false}) async {
    if (_ticking) return;
    _ticking = true;
    try {
      final now = _now();
      final schedules =
          RunbookSchedulesDao.cached.where((s) => s.enabled).toList();
      for (final schedule in schedules) {
        if (_runningScheduleIds.contains(schedule.id)) continue;
        if (schedule.nextRunAt == null) {
          final next = computeNextRun(schedule, now);
          if (next != null) {
            await RunbookSchedulesDao.updateRunState(schedule.id,
                nextRunAt: next);
          }
          continue;
        }
        final due = schedule.nextRunAt!;
        if (now.isBefore(due)) continue;

        final missedBy = now.difference(due);
        final missed = missedBy > missedGrace;
        // 先推进 nextRun，避免长任务/重复 tick 造成同一时段重复触发
        final next = computeNextRun(schedule, now);
        if (next != null) {
          await RunbookSchedulesDao.updateRunState(schedule.id,
              nextRunAt: next);
        }

        if (missed && !schedule.catchUp) {
          await _recordSkipped(schedule, missedBy);
          continue;
        }

        _runningScheduleIds.add(schedule.id);
        final execution = _execute(
          schedule,
          manual: false,
          missedBy: missed ? missedBy : null,
        ).whenComplete(() {
          _runningScheduleIds.remove(schedule.id);
        });
        if (awaitExecutions) {
          await execution;
        } else {
          unawaited(execution);
        }
      }
    } catch (e) {
      agentLogger.warn('RunbookScheduler', '调度检查失败: $e');
    } finally {
      _ticking = false;
    }
  }

  /// 立即执行一次（UI“立即运行”）
  ///
  /// [approved] 为 true 表示用户已在弹窗中确认写操作命令。
  Future<RunbookRunRecord> runNow(
    RunbookSchedule schedule, {
    bool approved = false,
  }) {
    return _execute(schedule, manual: true, approved: approved);
  }

  Future<void> _recordSkipped(
      RunbookSchedule schedule, Duration missedBy) async {
    final now = _now();
    final record = RunbookRunRecord(
      id: _uuid.v4(),
      scheduleId: schedule.id,
      runbookId: schedule.runbookId,
      startedAt: now,
      finishedAt: now,
      success: false,
      status: RunbookRunStatus.skipped,
      resultSummary:
          '错过执行 ${_formatDuration(missedBy)}，按策略跳过（catchUp=false）',
    );
    await RunbookRunsDao.insert(record);
    await _notify(schedule, record);
    await RunbookRunsDao.prune();
  }

  Future<RunbookRunRecord> _execute(
    RunbookSchedule schedule, {
    required bool manual,
    bool approved = false,
    Duration? missedBy,
  }) async {
    final startedAt = _now();
    final record = RunbookRunRecord(
      id: _uuid.v4(),
      scheduleId: schedule.id,
      runbookId: schedule.runbookId,
      startedAt: startedAt,
      status: RunbookRunStatus.running,
    );
    await RunbookRunsDao.insert(record);

    ScheduledRunOutcome outcome;
    try {
      final lookup = runbookLookup ?? RunbooksDao.getCachedById;
      final runbook = lookup(schedule.runbookId);
      if (runbook == null) {
        outcome = const ScheduledRunOutcome(
          status: RunbookRunStatus.failed,
          error: 'Runbook 已被删除，调度未执行',
        );
      } else {
        outcome = await _executeRunbook(
          runbook,
          schedule,
          approved: approved,
          missedBy: missedBy,
          manual: manual,
        );
      }
    } catch (e) {
      outcome = ScheduledRunOutcome(
        status: RunbookRunStatus.failed,
        error: '执行异常: $e',
      );
    }

    final finishedAt = _now();
    record
      ..finishedAt = finishedAt
      ..status = outcome.status
      ..success = outcome.success
      ..resultSummary = outcome.summary
      ..error = outcome.error;
    await RunbookRunsDao.finish(
      record.id,
      status: outcome.status,
      success: outcome.success,
      summary: outcome.summary,
      error: outcome.error,
      finishedAt: finishedAt,
    );
    if (!manual) {
      await RunbookSchedulesDao.updateRunState(schedule.id,
          lastRunAt: startedAt);
    }
    try {
      await RunbooksDao.incrementRunCount(schedule.runbookId);
    } catch (_) {
      // 统计失败不影响调度结果
    }
    await RunbookRunsDao.prune();
    await _notify(schedule, record);
    return record;
  }

  Future<ScheduledRunOutcome> _executeRunbook(
    Runbook runbook,
    RunbookSchedule schedule, {
    required bool approved,
    required bool manual,
    Duration? missedBy,
  }) async {
    final missing = <String>[];
    for (final v in runbook.getAllVariables()) {
      if ((schedule.variables[v] ?? '').trim().isEmpty) missing.add(v);
    }
    if (missing.isNotEmpty) {
      return ScheduledRunOutcome(
        status: RunbookRunStatus.failed,
        error: '变量未配置: ${missing.map((v) => '{{$v}}').join('、')}',
      );
    }
    final content = runbook.resolveContent(schedule.variables);
    final prefix = missedBy == null ? '' : '补跑（错过 ${_formatDuration(missedBy)}）；';

    if (runbook.type == RunbookType.command) {
      final outcome = await _runCommand(schedule, content, approved: approved);
      if (prefix.isEmpty || outcome.summary == null) return outcome;
      return ScheduledRunOutcome(
        status: outcome.status,
        success: outcome.success,
        summary: '$prefix${outcome.summary}',
        error: outcome.error,
      );
    }
    final outcome = await _runAgent(runbook, schedule, content);
    if (prefix.isEmpty || outcome.summary == null) return outcome;
    return ScheduledRunOutcome(
      status: outcome.status,
      success: outcome.success,
      summary: '$prefix${outcome.summary}',
      error: outcome.error,
    );
  }

  Future<ScheduledRunOutcome> _runCommand(
    RunbookSchedule schedule,
    String command, {
    required bool approved,
  }) async {
    if (schedule.hostIds.isEmpty) {
      return const ScheduledRunOutcome(
        status: RunbookRunStatus.failed,
        error: '未配置目标主机',
      );
    }
    final level = SafetyGuard.check(command);

    // blocked 级命令一律拒绝，**不看 permissionMode**。
    //
    // 原来只有一句 `level != safe && mode != fullAuto && !approved`，
    // 于是 fullAuto 档下 `rm -rf /` 会直接派发 —— 而定时任务是无人值守的，
    // 没有人在旁边能拦住它。口径与 local_exec、多机入口保持一致：
    // 用户"事先选了全自动"不能成为放行删根命令的理由。
    if (level == SafetyLevel.blocked) {
      final reason =
          SafetyGuard.getReasonZh(command) ?? SafetyGuard.getTipZh(level);
      return ScheduledRunOutcome(
        status: RunbookRunStatus.failed,
        error: '高危命令被安全策略拒绝（blocked）: $reason',
        summary: '命令: ${_tail(command, 400)}',
      );
    }

    // 封网期：非 safe 级命令在窗口外拒绝。定时任务最需要这道检查 ——
    // 它恰恰会在凌晨按计划自己跑起来，人不在场。
    final (windowAllowed, windowReason) =
        ChangeWindowService.checkCommand(command);
    if (!windowAllowed) {
      return ScheduledRunOutcome(
        status: RunbookRunStatus.failed,
        error: '封网期拦截: ${windowReason ?? '当前不在安全时段内'}',
        summary: '命令: ${_tail(command, 400)}',
      );
    }

    if (level != SafetyLevel.safe &&
        schedule.permissionMode != AgentPermissionMode.fullAuto &&
        !approved) {
      return ScheduledRunOutcome(
        status: RunbookRunStatus.pendingApproval,
        error: '写操作命令等待人工审批（调度权限为 ${schedule.permissionMode.name}）',
        summary: '命令: ${_tail(command, 400)}',
      );
    }
    final resolver = executorResolver;
    if (resolver == null) {
      return const ScheduledRunOutcome(
        status: RunbookRunStatus.failed,
        error: '当前 App 未注册命令执行器',
      );
    }
    final lines = <String>[];
    var allOk = true;
    String? firstError;
    for (final hostId in schedule.hostIds) {
      final executor = resolver(hostId);
      if (executor == null || !executor.isConnected) {
        allOk = false;
        firstError ??= '主机 $hostId 未连接';
        lines.add('[$hostId] 未连接');
        continue;
      }
      try {
        final result = await _runOnHost(hostId, executor, command,
            permissionMode: schedule.permissionMode);
        if (!result.success) {
          allOk = false;
          firstError ??= '主机 $hostId 执行失败'
              '${result.exitCode == null ? '' : '（exit=${result.exitCode}）'}';
        }
        lines.add('[$hostId] ${result.success ? '成功' : '失败'}'
            '${result.exitCode == null ? '' : ' exit=${result.exitCode}'}\n'
            '${_tail(result.output, 1500)}');
      } catch (e) {
        allOk = false;
        firstError ??= '主机 $hostId 执行异常: $e';
        lines.add('[$hostId] 异常: $e');
      }
    }
    return ScheduledRunOutcome(
      status: allOk ? RunbookRunStatus.success : RunbookRunStatus.failed,
      success: allOk,
      summary: lines.join('\n'),
      error: firstError,
    );
  }

  Future<ScheduledCommandResult> _runOnHost(
    String hostId,
    CommandExecutor executor,
    String command, {
    required AgentPermissionMode permissionMode,
  }) async {
    // 语法与链式预检：定时任务原先完全没有这一层，于是「未闭合引号」会被
    // 包进 `(\n$command\n)` 里直接送进 shell —— 报一个跟真实原因无关的
    // 语法错，运维看到的是"计划任务失败了"而不是"这条命令少了个引号"。
    final level = SafetyGuard.check(command);
    final block = CommandPreflight.evaluate(
      command: command,
      safetyLevel: level,
      executor: executor,
      permissionMode: permissionMode,
      decision: decideCommand(level, permissionMode),
      emitInfo: (_) {},
    );
    if (block != null) {
      return ScheduledCommandResult(
        success: false,
        output: block.errorText ?? block.observation,
        exitCode: null,
      );
    }

    final windows = hostId == 'local'
        ? Platform.isWindows
        : HostProfilesDao.getCached(hostId)?.initSystem == 'windows';
    const marker = '__AI_RUNBOOK_EXIT__';
    final wrapped = windows
        ? '$command\n'
            'if errorlevel 1 (echo $marker:1) else (echo $marker:0)'
        : '(\n$command\n)\n'
            'echo $marker:\$?';
    final raw = await executor.runOnce(wrapped, timeout: commandTimeout);
    final lines = raw.split(RegExp(r'\r?\n'));
    int? exitCode;
    final kept = <String>[];
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.startsWith('$marker:')) {
        exitCode = int.tryParse(trimmed.substring(marker.length + 1).trim());
        continue;
      }
      kept.add(line);
    }
    final output = kept.join('\n').trim();
    if (exitCode == null) {
      return ScheduledCommandResult(
        success: false,
        output: '$output\n（未拿到退出码，连接可能中断）'.trim(),
        exitCode: null,
      );
    }
    return ScheduledCommandResult(
      success: exitCode == 0,
      output: output,
      exitCode: exitCode,
    );
  }

  Future<ScheduledRunOutcome> _runAgent(
    Runbook runbook,
    RunbookSchedule schedule,
    String content,
  ) async {
    if (schedule.hostIds.length > 1) {
      return const ScheduledRunOutcome(
        status: RunbookRunStatus.failed,
        error: 'Agent 类型 Runbook 只支持单台主机（调度配置了多台）',
      );
    }
    final starter = agentStarter;
    if (starter == null) {
      return const ScheduledRunOutcome(
        status: RunbookRunStatus.failed,
        error: '当前 App 未注册 Agent 执行器',
      );
    }
    final started = await starter(runbook, schedule, content);
    switch (started) {
      case AgentStartOutcome.started:
        return ScheduledRunOutcome(
          status: RunbookRunStatus.started,
          success: false,
          summary: '已启动 Agent 任务，执行结果与审批请见终端；'
              '任务完成后由 Agent 通知通道发送结果。',
        );
      case AgentStartOutcome.busy:
        return const ScheduledRunOutcome(
          status: RunbookRunStatus.failed,
          error: 'Agent 正在执行其他任务，本次调度未启动',
        );
      case AgentStartOutcome.noExecutor:
        return const ScheduledRunOutcome(
          status: RunbookRunStatus.failed,
          error: '目标主机未连接，无法启动 Agent 任务',
        );
      case AgentStartOutcome.notConfigured:
        return const ScheduledRunOutcome(
          status: RunbookRunStatus.failed,
          error: 'AI 模型未配置，无法启动 Agent 任务',
        );
      case AgentStartOutcome.failed:
        return const ScheduledRunOutcome(
          status: RunbookRunStatus.failed,
          error: '启动 Agent 任务失败',
        );
    }
  }

  /// 发送通知并回写“是否通知”。返回本次是否真正推送成功。
  Future<bool> _notify(
      RunbookSchedule schedule, RunbookRunRecord record) async {
    if (!schedule.notify) return false;
    var sent = false;
    try {
      final handler = notifier ?? _defaultNotify;
      sent = await handler(schedule, record);
    } catch (e) {
      agentLogger.warn('RunbookScheduler', '调度通知发送失败: $e');
    }
    record.notified = sent;
    if (sent) {
      try {
        await RunbookRunsDao.markNotified(record.id, notified: true);
      } catch (e) {
        agentLogger.warn('RunbookScheduler', '通知状态回写失败: $e');
      }
    }
    return sent;
  }

  Future<bool> _defaultNotify(
      RunbookSchedule schedule, RunbookRunRecord record) async {
    final name =
        (runbookLookup ?? RunbooksDao.getCachedById)(schedule.runbookId)?.name ??
            schedule.runbookId;
    return NotificationService.notifyRunbookResult(
      runbookName: name,
      statusLabel: record.statusLabel,
      failed: record.status == RunbookRunStatus.failed,
      summary: record.resultSummary ?? '',
      error: record.error,
    );
  }

  // ═══════════════════════════════════════════════════════
  // 下次执行计算 / cron
  // ═══════════════════════════════════════════════════════

  static DateTime? computeNextRun(RunbookSchedule schedule, DateTime after) {
    if (schedule.usesCron) {
      final cron = _CronExpression.tryParse(schedule.cron!);
      if (cron == null) return null;
      return cron.nextAfter(after);
    }
    final seconds = schedule.intervalSeconds ?? 0;
    if (seconds <= 0) return null;
    final intervalMs = seconds * 1000;
    final anchor = schedule.createdAt;
    final diffMs = after.difference(anchor).inMilliseconds;
    if (diffMs < 0) {
      return anchor.add(Duration(milliseconds: intervalMs));
    }
    final n = diffMs ~/ intervalMs + 1;
    return anchor.add(Duration(milliseconds: n * intervalMs));
  }

  /// 校验 cron 表达式，返回错误文案；null 表示合法
  static String? validateCron(String expression) {
    final cron = _CronExpression.tryParseDetailed(expression);
    return cron.error;
  }

  static String _formatDuration(Duration d) {
    if (d.inDays > 0) return '${d.inDays} 天 ${d.inHours % 24} 小时';
    if (d.inHours > 0) return '${d.inHours} 小时 ${d.inMinutes % 60} 分钟';
    if (d.inMinutes > 0) return '${d.inMinutes} 分钟';
    return '${d.inSeconds} 秒';
  }

  static String _tail(String text, int max) =>
      text.length <= max ? text : '…${text.substring(text.length - max)}';
}

/// 标准 5 段 cron（分 时 日 月 周）
///
/// 支持 `*`、`*/n`、`a`、`a-b`、`a-b/n`、逗号列表；
/// 周日允许 0 或 7；日与周同时受限时按 cron 惯例取 OR。
class _CronExpression {
  _CronExpression._({
    required this.minutes,
    required this.hours,
    required this.days,
    required this.months,
    required this.weekdays,
    required this.domWildcard,
    required this.dowWildcard,
    this.error,
  });

  final Set<int> minutes;
  final Set<int> hours;
  final Set<int> days;
  final Set<int> months;
  final Set<int> weekdays;
  final bool domWildcard;
  final bool dowWildcard;
  final String? error;

  static _CronExpression? tryParse(String expression) {
    final parsed = tryParseDetailed(expression);
    return parsed.error == null ? parsed : null;
  }

  static _CronExpression tryParseDetailed(String expression) {
    final fields = expression.trim().split(RegExp(r'\s+'));
    if (fields.length != 5) {
      return _error('cron 需要 5 段：分 时 日 月 周');
    }
    final minute = _parseField(fields[0], 0, 59, '分');
    if (minute.error != null) return _error(minute.error!);
    final hour = _parseField(fields[1], 0, 23, '时');
    if (hour.error != null) return _error(hour.error!);
    final day = _parseField(fields[2], 1, 31, '日');
    if (day.error != null) return _error(day.error!);
    final month = _parseField(fields[3], 1, 12, '月');
    if (month.error != null) return _error(month.error!);
    final dow = _parseField(fields[4], 0, 7, '周');
    if (dow.error != null) return _error(dow.error!);
    final weekdays = dow.values.map((v) => v == 7 ? 0 : v).toSet();
    return _CronExpression._(
      minutes: minute.values,
      hours: hour.values,
      days: day.values,
      months: month.values,
      weekdays: weekdays,
      domWildcard: day.wildcard,
      dowWildcard: dow.wildcard,
    );
  }

  static _CronExpression _error(String message) => _CronExpression._(
        minutes: const {},
        hours: const {},
        days: const {},
        months: const {},
        weekdays: const {},
        domWildcard: true,
        dowWildcard: true,
        error: message,
      );

  static _FieldParse _parseField(
      String field, int minValue, int maxValue, String label) {
    final trimmed = field.trim();
    if (trimmed.isEmpty) return _FieldParse.error('$label 段为空');
    final wildcard = trimmed == '*';
    final values = <int>{};
    for (final part in trimmed.split(',')) {
      final p = part.trim();
      if (p.isEmpty) return _FieldParse.error('$label 段存在空项');
      var step = 1;
      var range = p;
      final slash = p.indexOf('/');
      if (slash >= 0) {
        range = p.substring(0, slash);
        step = int.tryParse(p.substring(slash + 1)) ?? -1;
        if (step <= 0) return _FieldParse.error('$label 段步长无效: $p');
      }
      int start;
      int end;
      if (range == '*') {
        start = minValue;
        end = maxValue;
      } else if (range.contains('-')) {
        final pieces = range.split('-');
        if (pieces.length != 2) {
          return _FieldParse.error('$label 段区间无效: $p');
        }
        start = int.tryParse(pieces[0]) ?? -1;
        end = int.tryParse(pieces[1]) ?? -1;
      } else {
        start = int.tryParse(range) ?? -1;
        end = slash >= 0 ? maxValue : start;
      }
      if (start < minValue || end > maxValue || start > end) {
        return _FieldParse.error('$label 段超出范围 $minValue-$maxValue: $p');
      }
      for (var v = start; v <= end; v += step) {
        values.add(v);
      }
    }
    if (values.isEmpty) return _FieldParse.error('$label 段没有有效值');
    return _FieldParse(values: values, wildcard: wildcard);
  }

  bool _dayMatches(DateTime t) {
    final domOk = days.contains(t.day);
    final dowOk = weekdays.contains(t.weekday % 7);
    if (!domWildcard && !dowWildcard) return domOk || dowOk;
    return domOk && dowOk;
  }

  DateTime? nextAfter(DateTime after) {
    // 从下一分钟开始，并清掉秒/毫秒
    var t = DateTime(after.year, after.month, after.day, after.hour, after.minute)
        .add(const Duration(minutes: 1));
    final limit = t.add(const Duration(days: 366 * 8));
    while (t.isBefore(limit)) {
      if (!months.contains(t.month)) {
        t = t.month == 12
            ? DateTime(t.year + 1, 1, 1)
            : DateTime(t.year, t.month + 1, 1);
        continue;
      }
      if (!_dayMatches(t)) {
        t = DateTime(t.year, t.month, t.day).add(const Duration(days: 1));
        continue;
      }
      if (!hours.contains(t.hour)) {
        t = DateTime(t.year, t.month, t.day, t.hour)
            .add(const Duration(hours: 1));
        continue;
      }
      if (!minutes.contains(t.minute)) {
        t = t.add(const Duration(minutes: 1));
        continue;
      }
      return t;
    }
    return null;
  }
}

class _FieldParse {
  _FieldParse({required this.values, required this.wildcard}) : error = null;
  _FieldParse.error(this.error)
      : values = const {},
        wildcard = false;

  final Set<int> values;
  final bool wildcard;
  final String? error;
}

/// 供 UI 显示的 cron 人类可读摘要（简单场景）
String describeCron(String expression) {
  final fields = expression.trim().split(RegExp(r'\s+'));
  if (fields.length != 5) return expression;
  final [minute, hour, day, month, weekday] = fields;
  if (minute == '*' && hour == '*') return '每分钟';
  if (minute.startsWith('*/') && hour == '*') {
    return '每 ${minute.substring(2)} 分钟';
  }
  if (hour == '*' && minute != '*') return '每小时的第 $minute 分';
  if (int.tryParse(minute) != null &&
      int.tryParse(hour) != null &&
      day == '*' &&
      month == '*' &&
      weekday == '*') {
    return '每天 ${hour.padLeft(2, '0')}:${minute.padLeft(2, '0')}';
  }
  return expression;
}
