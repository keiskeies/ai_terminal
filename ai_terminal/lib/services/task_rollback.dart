import 'dart:io';

import '../models/change_record.dart';
import 'change_record_service.dart';
import 'command_executor.dart';

/// 用户在两次操作之间是否手工改过这个目标
enum UserEditState {
  /// 目标仍是本任务改完后的样子
  untouched,

  /// 目标在那之后被改过（我们不再知道当前内容是什么）
  modified,

  /// 探测不了（远端文件、目标已消失、拿不到指纹）
  unknown,
}

/// 单条记录的落账结果（记录级，供页面写回台账）
///
/// 与 [TaskRollbackReport] 的计数是"汇总 vs 明细"关系：计数给 snackbar 分账，
/// outcomes 给每条记录落下真实状态（`failed` 带 error，`notProcessed` 让用户
/// 知道还能重试）。两者必须由同一次循环产生，不能各算一份。
class RollbackOutcome {
  final String recordId;
  final ChangeRollbackStatus status;
  final String? error;

  const RollbackOutcome({
    required this.recordId,
    required this.status,
    this.error,
  });

  @override
  String toString() =>
      'RollbackOutcome($recordId, ${status.name}${error == null ? '' : ', error=$error'})';
}

/// 一次任务级回滚的结果（§7.2）
///
/// 语义要点：**报告不是"成功/失败"二元，而是分账** —— 回滚了几步、跳过了
/// 几步（以及为什么跳过）、还剩几步没做。把"跳过 3 步"笼统写成"失败"会让用户
/// 以为什么都没做；写成"成功"则是撒谎。
class TaskRollbackReport {
  /// 真正回滚成功的步数
  final int reverted;

  /// 因为确定不可逆而跳过的步数（无备份的覆盖、服务重启等）
  final int skippedIrreversible;

  /// 因为用户手工改过而跳过的步数（绝不覆盖人的操作）
  final int skippedUserModified;

  /// 之前已经回滚过、本次不再重复的步数
  final int skippedAlreadyRolledBack;

  /// 状态无法核验、但仍执行了回滚的步数
  ///
  /// 单独列出来是因为它们**可能**覆盖了用户之间的手工改动 —— 远端文件在
  /// 没有连接或没有指纹通道时只能按"记录仍是最后写入者"处理。不把它讲清楚，
  /// 报告就等于在替一个不确定的前提背书。
  final int unverified;

  /// 失败后未处理的剩余步数（部分失败即停）
  final int remaining;

  final List<String> failures;

  /// 记录级结果明细（不含"此前已回滚"的记录 —— 它们已是 success）
  final List<RollbackOutcome> outcomes;

  const TaskRollbackReport({
    this.reverted = 0,
    this.skippedIrreversible = 0,
    this.skippedUserModified = 0,
    this.skippedAlreadyRolledBack = 0,
    this.unverified = 0,
    this.remaining = 0,
    this.failures = const [],
    this.outcomes = const [],
  });

  bool get didAnything => reverted > 0;

  /// 是否所有步骤都有着落（回滚了或明确跳过），且没有失败
  bool get complete => failures.isEmpty && remaining == 0;

  @override
  String toString() =>
      'TaskRollbackReport(reverted=$reverted, irreversible=$skippedIrreversible, '
      'userModified=$skippedUserModified, already=$skippedAlreadyRolledBack, '
      'unverified=$unverified, remaining=$remaining, failures=$failures)';
}

/// 执行一条变更记录的回滚（可注入，便于测试）
typedef RollbackRunner = Future<CommandResult?> Function(
    ChangeRecord record, CommandExecutor? executor);

/// 探测目标当前状态（可注入）
typedef EditStateProbe = Future<UserEditState> Function(ChangeRecord record);

/// 任务级回滚（§7）
///
/// 用户的心智单位是"我刚才让 AI 干的那件事"，而台账是**记录级**的：
/// 一次任务可能改了 3 个文件 + 重启 1 个服务，逐条点回滚既不现实，
/// 顺序点错还会互相踩。这里把"一次任务"当成回滚单位。
///
/// 四条语义（每条都对应一次真实的误操作）：
/// 1. **逆序**：依赖通常单向（先传文件再重启服务），先撤最后一步
/// 2. **前置校验**：回滚前确认目标仍是本任务改完的状态；用户手工改过的
///    跳过并报告 —— 绝不为了"回滚干净"抹掉人的操作
/// 3. **不可逆步骤跳过并报告**：不假装成功
/// 4. **部分失败即停**：报告"已回滚 N 步，剩余 M 步未回滚"，而不是硬滚下去
class TaskRollback {
  /// 任务标识（会话 id / 任务 id），仅用于展示与日志
  final String taskId;

  /// 本任务的全部变更，**按执行顺序**
  final List<ChangeRecord> changes;

  /// 按 hostId 取执行器；返回 null 表示该主机当前不可用
  final Future<CommandExecutor?> Function(String hostId)? executorResolver;

  final EditStateProbe? stateProbe;
  final RollbackRunner? rollback;

  /// mtime 与记录时间的容差。
  ///
  /// 我们的写入发生在记录创建前后 1~2 秒内；超过这个窗口的 mtime 说明
  /// 之后还有别人动过这个文件。5 秒足够覆盖慢磁盘与时钟抖动，又不至于
  /// 把"紧接着补了一笔"的编辑漏掉。
  static const Duration editTolerance = Duration(seconds: 5);

  TaskRollback({
    required this.taskId,
    required this.changes,
    this.executorResolver,
    this.stateProbe,
    this.rollback,
  });

  Future<TaskRollbackReport> execute() async {
    final ordered = changes.reversed.toList(); // 逆序：先撤最后一步

    var reverted = 0;
    var skippedIrreversible = 0;
    var skippedUserModified = 0;
    var skippedAlreadyRolledBack = 0;
    var unverified = 0;
    var remaining = 0;
    var stopped = false;
    final failures = <String>[];
    final outcomes = <RollbackOutcome>[];

    for (final record in ordered) {
      if (stopped) {
        // 因前序失败 / 异常未再处理：逐条记 notProcessed，用户可单独重试
        remaining++;
        outcomes.add(RollbackOutcome(
          recordId: record.id,
          status: ChangeRollbackStatus.notProcessed,
        ));
        continue;
      }

      if (!record.isRollbackable) {
        // 无回滚命令、也无本机还原对：认了，不编一个"已回滚"
        skippedIrreversible++;
        outcomes.add(RollbackOutcome(
          recordId: record.id,
          status: ChangeRollbackStatus.skippedIrreversible,
        ));
        continue;
      }
      if (record.rolledBack ||
          record.effectiveRollbackStatus == ChangeRollbackStatus.success) {
        // 之前已回滚成功：不再重复，也不产生 outcome（记录本就是 success）
        skippedAlreadyRolledBack++;
        continue;
      }

      // 循环内每个异步步骤都要有失败落点（AGENTS.md R1）：探测 / 取执行器 /
      // 执行回滚抛出异常时，兜底成 failed outcome + 停止，而不是让 execute()
      // 整体抛出、把已完成步骤的结果全部丢掉。
      UserEditState state;
      try {
        state = await (stateProbe ?? defaultProbe)(record);
      } catch (e) {
        final reason = '状态探测异常：$e';
        failures.add(_describe(record, reason));
        outcomes.add(RollbackOutcome(
          recordId: record.id,
          status: ChangeRollbackStatus.failed,
          error: reason,
        ));
        stopped = true;
        continue;
      }
      if (state == UserEditState.modified) {
        skippedUserModified++;
        outcomes.add(RollbackOutcome(
          recordId: record.id,
          status: ChangeRollbackStatus.skippedUserModified,
        ));
        continue;
      }
      final isUnverified = state == UserEditState.unknown;

      CommandResult? result;
      String? failureReason;
      try {
        CommandExecutor? executor;
        if (!record.isLocalFileRestore) {
          executor = await executorResolver?.call(record.hostId);
        }
        result =
            await (rollback ?? ChangeRecordService.executeRollback)(record, executor);
      } catch (e) {
        failureReason = '回滚执行异常：$e';
      }

      if (failureReason == null) {
        if (result == null) {
          failureReason = '无法执行：主机不可用或该记录没有可用的回滚方式';
        } else if (!result.success) {
          failureReason = result.stderr.trim().isNotEmpty
              ? result.stderr.trim()
              : '退出码 ${result.exitCode}';
        }
      }

      if (failureReason != null) {
        failures.add(_describe(record, failureReason));
        outcomes.add(RollbackOutcome(
          recordId: record.id,
          status: ChangeRollbackStatus.failed,
          error: failureReason,
        ));
        stopped = true;
        continue;
      }

      if (isUnverified) unverified++;
      reverted++;
      outcomes.add(RollbackOutcome(
        recordId: record.id,
        status: ChangeRollbackStatus.success,
      ));
    }

    return TaskRollbackReport(
      reverted: reverted,
      skippedIrreversible: skippedIrreversible,
      skippedUserModified: skippedUserModified,
      skippedAlreadyRolledBack: skippedAlreadyRolledBack,
      unverified: unverified,
      remaining: remaining,
      failures: List.unmodifiable(failures),
      outcomes: List.unmodifiable(outcomes),
    );
  }

  static String _describe(ChangeRecord record, String reason) =>
      '${record.command.length > 60 ? '${record.command.substring(0, 60)}…' : record.command}: $reason';

  /// 按"一次任务"分组，并把每组翻成**执行顺序**。
  ///
  /// [recordsNewestFirst] 必须按时间倒序（台账查询的默认顺序）。
  /// 分组依据是 `conversationId`：一次任务就是一轮会话。**没有会话 id 的记录
  /// 各自成组** —— 把它们合并成一个人造的"任务"会让用户以为可以一键撤掉
  /// 一堆互不相关的操作。
  static Map<String, List<ChangeRecord>> groupByTask(
      List<ChangeRecord> recordsNewestFirst) {
    final grouped = <String, List<ChangeRecord>>{};
    for (final r in recordsNewestFirst) {
      final convId = r.conversationId;
      final key = (convId != null && convId.isNotEmpty) ? 'c:$convId' : 'r:${r.id}';
      grouped.putIfAbsent(key, () => <ChangeRecord>[]).add(r);
    }
    return {
      for (final entry in grouped.entries)
        entry.key: entry.value.reversed.toList(growable: false),
    };
  }

  /// 默认状态探测：只对本机文件有效，远端一律 [UserEditState.unknown]。
  ///
  /// 为什么不对远端"猜"：判断"文件是否被改过"要么查 mtime、要么查哈希，
  /// 两者都得先知道路径 —— 而从一条回滚命令里反解路径本身就是不可靠的
  /// （`mv a b`、`cp x y`、`sed -i` 各有各的形状）。猜错路径的后果是
  /// "探测了错误的对象却报告说没被改过"，比不探测更危险。
  static Future<UserEditState> defaultProbe(ChangeRecord record) async {
    if (!record.isLocalFileRestore) return UserEditState.unknown;
    final path = record.localRestoreTo;
    if (path == null || path.isEmpty) return UserEditState.unknown;
    try {
      final type = FileSystemEntity.typeSync(path);
      if (type == FileSystemEntityType.notFound) return UserEditState.unknown;
      final stat = type == FileSystemEntityType.directory
          ? Directory(path).statSync()
          : File(path).statSync();
      final delta = stat.modified.difference(record.timestamp).inSeconds.abs();
      return delta <= editTolerance.inSeconds
          ? UserEditState.untouched
          : UserEditState.modified;
    } catch (_) {
      return UserEditState.unknown;
    }
  }
}
