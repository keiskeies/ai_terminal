// 任务级回滚（优化方案 §7 / 验收 D-1~D-4）。
//
// 测试全部走注入的 runner + probe：真回滚要连远端，但**顺序、跳过、止损**
// 这三件事是纯逻辑，必须能在没有网络的情况下逐条钉死。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/change_record.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/task_rollback.dart';
import 'package:ai_terminal/services/change_record_service.dart';
import 'package:ai_terminal/services/daos.dart';

ChangeRecord _rec(
  String id, {
  String command = 'echo x > /tmp/f',
  String? rollback = 'rm -f /tmp/f',
  String? localFrom,
  String? localTo,
  bool rolledBack = false,
  DateTime? ts,
  String hostId = 'h1',
  String? conversationId,
}) =>
    ChangeRecord(
      id: id,
      hostId: hostId,
      command: command,
      type: ChangeType.fileOperation,
      rollbackCommand: rollback,
      localRestoreFrom: localFrom,
      localRestoreTo: localTo,
      timestamp: ts ?? DateTime.now(),
      success: true,
      rolledBack: rolledBack,
      conversationId: conversationId,
    );

CommandResult _ok() => CommandResult(
    stdout: '', stderr: '', exitCode: 0, duration: Duration.zero);
CommandResult _fail(String stderr) => CommandResult(
    stdout: '', stderr: stderr, exitCode: 1, duration: Duration.zero);

void main() {
  group('D-1 逆序回滚全部步骤', () {
    test('三步按执行顺序的逆序回滚', () async {
      final order = <String>[];
      final rb = TaskRollback(
        taskId: 't1',
        changes: [_rec('a'), _rec('b'), _rec('c')],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (r, _) async {
          order.add(r.id);
          return _ok();
        },
      );

      final report = await rb.execute();

      expect(order, ['c', 'b', 'a'], reason: '必须逆序：先撤最后一步');
      expect(report.reverted, 3);
      expect(report.complete, isTrue);
      expect(report.failures, isEmpty);
    });
  });

  group('D-2 用户手工改过的步骤跳过', () {
    test('被改过的那一步跳过并报告，其余照常回滚', () async {
      final ran = <String>[];
      final rb = TaskRollback(
        taskId: 't2',
        changes: [_rec('a'), _rec('b'), _rec('c')],
        stateProbe: (r) async =>
            r.id == 'b' ? UserEditState.modified : UserEditState.untouched,
        rollback: (r, _) async {
          ran.add(r.id);
          return _ok();
        },
      );

      final report = await rb.execute();

      expect(ran, ['c', 'a'], reason: 'b 被人改过，绝不能覆盖');
      expect(report.reverted, 2);
      expect(report.skippedUserModified, 1);
      expect(report.complete, isTrue, reason: '跳过是有意行为，不算失败');
    });

    test('远端拿不到指纹时如实记为 unverified，不假装验过', () async {
      final rb = TaskRollback(
        taskId: 't3',
        changes: [_rec('a')],
        stateProbe: (_) async => UserEditState.unknown,
        rollback: (_, __) async => _ok(),
      );

      final report = await rb.execute();

      expect(report.reverted, 1);
      expect(report.unverified, 1);
    });
  });

  group('D-3 不可逆步骤跳过并报告', () {
    test('没有回滚方式的记录计入 skippedIrreversible，不报全部成功', () async {
      final rb = TaskRollback(
        taskId: 't4',
        changes: [
          _rec('a'),
          _rec('svc', command: 'systemctl restart nginx', rollback: null),
        ],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, __) async => _ok(),
      );

      final report = await rb.execute();

      expect(report.reverted, 1);
      expect(report.skippedIrreversible, 1);
      // 关键：报告不能因为"没失败"就说全部回滚了
      expect(report.complete, isTrue);
      expect(report.didAnything, isTrue);
      expect(report.toString(), contains('irreversible=1'));
    });

    test('已回滚过的记录不重复执行', () async {
      var calls = 0;
      final rb = TaskRollback(
        taskId: 't5',
        changes: [_rec('a', rolledBack: true)],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, __) async {
          calls++;
          return _ok();
        },
      );

      final report = await rb.execute();

      expect(calls, 0);
      expect(report.skippedAlreadyRolledBack, 1);
    });
  });

  group('D-4 中途失败即停并报告剩余', () {
    test('第二步失败后不再继续，剩余步数如实给出', () async {
      final ran = <String>[];
      final rb = TaskRollback(
        taskId: 't6',
        changes: [_rec('a'), _rec('b'), _rec('c'), _rec('d')],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (r, _) async {
          ran.add(r.id);
          // 逆序第一个是 d（成功），第二个是 c（失败）
          return r.id == 'c' ? _fail('permission denied') : _ok();
        },
      );

      final report = await rb.execute();

      expect(ran, ['d', 'c'], reason: '失败后必须停，不能硬滚下去');
      expect(report.reverted, 1);
      expect(report.failures.single, contains('permission denied'));
      expect(report.remaining, 2, reason: 'a、b 两步未被处理');
      expect(report.complete, isFalse);
    });

    test('执行器不可用时按失败处理并停止', () async {
      final rb = TaskRollback(
        taskId: 't7',
        changes: [_rec('a'), _rec('b')],
        executorResolver: (_) async => null,
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, executor) async => executor == null ? null : _ok(),
      );

      final report = await rb.execute();

      expect(report.reverted, 0);
      expect(report.failures, hasLength(1));
      expect(report.remaining, 1);
    });
  });

  group('分组：一次任务 = 一轮会话', () {
    ChangeRecord c(String id, String? convId, DateTime ts) => ChangeRecord(
          id: id,
          hostId: 'h1',
          command: 'cmd-$id',
          type: ChangeType.fileOperation,
          timestamp: ts,
          success: true,
          conversationId: convId,
        );

    test('同一会话的多条按执行顺序聚在一起', () {
      // 台账是时间倒序：c 最新
      final now = DateTime(2026, 1, 1, 10);
      final grouped = TaskRollback.groupByTask([
        c('c', 'conv1', now.add(const Duration(minutes: 3))),
        c('b', 'conv1', now.add(const Duration(minutes: 2))),
        c('a', 'conv1', now.add(const Duration(minutes: 1))),
      ]);

      expect(grouped.keys, ['c:conv1']);
      expect(grouped['c:conv1']!.map((r) => r.id), ['a', 'b', 'c'],
          reason: '组内必须是执行顺序（旧→新），回滚时才逆序');
    });

    test('没有会话 id 的记录各自成组，不合并成假任务', () {
      final grouped = TaskRollback.groupByTask([
        c('x', null, DateTime(2026, 1, 1, 10, 2)),
        c('y', null, DateTime(2026, 1, 1, 10, 1)),
      ]);

      expect(grouped.length, 2);
      expect(grouped['r:x']!.single.id, 'x');
      expect(grouped['r:y']!.single.id, 'y');
    });
  });

  group('默认状态探测：只对本机文件下结论', () {
    test('刚写完的本机文件判为未被改动', () async {
      final dir = await Directory.systemTemp.createTemp('aiterm_rb_');
      final f = File('${dir.path}/a.conf');
      await f.writeAsString('v1');

      final state = await TaskRollback.defaultProbe(_rec(
        'local',
        rollback: null,
        localFrom: '${dir.path}/bak.conf',
        localTo: f.path,
        ts: DateTime.now(),
      ));
      expect(state, UserEditState.untouched);

      await dir.delete(recursive: true);
    });

    test('之后被改过的本机文件判为 modified（跳过，不覆盖用户操作）', () async {
      final dir = await Directory.systemTemp.createTemp('aiterm_rb_');
      final f = File('${dir.path}/a.conf');
      await f.writeAsString('v1');

      final state = await TaskRollback.defaultProbe(_rec(
        'local',
        rollback: null,
        localFrom: '${dir.path}/bak.conf',
        localTo: f.path,
        // 记录时间是 5 分钟前，而文件是刚刚写的 → 中间有人动过
        ts: DateTime.now().subtract(const Duration(minutes: 5)),
      ));
      expect(state, UserEditState.modified);

      await dir.delete(recursive: true);
    });

    test('远端记录一律 unknown：不去猜路径', () async {
      final state = await TaskRollback.defaultProbe(_rec('remote'));
      expect(state, UserEditState.unknown);
    });
  });
  // 回归（本轮 review 发现）：台账页曾用**筛选后的列表**给任务分组。
  // 打开"只看可回滚"或"只看某主机"时，按钮上的步数会偏小；按主机筛过之后
  // "回滚本任务"甚至只回滚了那一台 —— 用户以为整个任务都撤干净了。
  group('任务步骤必须来自未筛选的全量（跨主机、跨筛选）', () {
    setUp(() async {
      // 写入缓存时 DB 可能未初始化：upsert 先更新 _cache 再落库，
      // 这里只要缓存那一半（落库失败无妨）。
      Future<void> seed(String id, String conv, String host, int minute) async {
        try {
          await ChangeRecordsDao.upsert(_rec(id,
              hostId: host,
              conversationId: conv,
              ts: DateTime(2026, 12, 5, 10, minute),
              command: 'echo $id > /tmp/$id'));
        } catch (_) {}
      }

      await seed('t1', 'conv_review_A', 'web1', 0);
      await seed('t2', 'conv_review_A', 'db1', 1);
      await seed('t3', 'conv_review_A', 'web1', 2);
      await seed('x1', 'conv_review_B', 'web1', 3);
    });

    test('同一任务跨主机全部取回，且按执行顺序', () {
      final steps = ChangeRecordService.getTaskSteps('conv_review_A');

      expect(steps.map((r) => r.id).toList(), ['t1', 't2', 't3']);
      expect(steps.map((r) => r.hostId).toSet(), {'web1', 'db1'},
          reason: '不能只看某一台主机');
    });

    test('不会把别的任务算进来', () {
      final steps = ChangeRecordService.getTaskSteps('conv_review_A');
      expect(steps.map((r) => r.id), isNot(contains('x1')));
    });

    test('空会话 id 返回空（各条记录各自成组，不合并成假任务）', () {
      expect(ChangeRecordService.getTaskSteps(''), isEmpty);
    });
  });
}
