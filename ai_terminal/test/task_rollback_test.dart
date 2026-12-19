// 任务级回滚（优化方案 §7 / 验收 D-1~D-4）。
//
// 测试全部走注入的 runner + probe：真回滚要连远端，但**顺序、跳过、止损**
// 这三件事是纯逻辑，必须能在没有网络的情况下逐条钉死。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_terminal/core/db_init.dart';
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
  // 任务步骤查询改走 SQL（getByConversationIds）；本文件仅该组需要真实内存库
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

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
    late Database db;

    setUp(() async {
      // 台账查询已去全量内存缓存（getTaskSteps → getByConversationIds）：
      // 必须注入建好生产 schema 的真实内存库，否则读不到任何步骤。
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
          options: OpenDatabaseOptions(singleInstance: false));
      await DbInit.createSchemaForTesting(db);
      ChangeRecordsDao.databaseOverride = db;

      Future<void> seed(
          String id, String conv, String host, int minute) async {
        await ChangeRecordsDao.upsert(_rec(id,
            hostId: host,
            conversationId: conv,
            ts: DateTime(2026, 12, 5, 10, minute),
            command: 'echo $id > /tmp/$id'));
      }

      await seed('t1', 'conv_review_A', 'web1', 0);
      await seed('t2', 'conv_review_A', 'db1', 1);
      await seed('t3', 'conv_review_A', 'web1', 2);
      await seed('x1', 'conv_review_B', 'web1', 3);
    });

    tearDown(() async {
      ChangeRecordsDao.databaseOverride = null;
      await db.close();
    });

    test('同一任务跨主机全部取回，且按执行顺序', () async {
      final steps = await ChangeRecordService.getTaskSteps('conv_review_A');

      expect(steps.map((r) => r.id).toList(), ['t1', 't2', 't3']);
      expect(steps.map((r) => r.hostId).toSet(), {'web1', 'db1'},
          reason: '不能只看某一台主机');
    });

    test('不会把别的任务算进来', () async {
      final steps = await ChangeRecordService.getTaskSteps('conv_review_A');
      expect(steps.map((r) => r.id), isNot(contains('x1')));
    });

    test('空会话 id 返回空（各条记录各自成组，不合并成假任务）', () async {
      expect(await ChangeRecordService.getTaskSteps(''), isEmpty);
      expect(await ChangeRecordService.getTaskSteps('   '), isEmpty,
          reason: '纯空白会话 id 同样视为无任务，不能查出空白分组');
    });
  });

  // ─────────────────────────────────────────────────────────────
  // 记录级明细 RollbackOutcome：给台账逐条落账的唯一依据
  // ─────────────────────────────────────────────────────────────
  group('RollbackOutcome 明细', () {
    test('不可逆跳过：outcome 为 skippedIrreversible 且无 error', () async {
      final rb = TaskRollback(
        taskId: 'o1',
        changes: [_rec('svc', command: 'systemctl restart nginx', rollback: null)],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, __) async => _ok(),
      );

      final report = await rb.execute();

      expect(report.outcomes, hasLength(1));
      final o = report.outcomes.single;
      expect(o.recordId, 'svc');
      expect(o.status, ChangeRollbackStatus.skippedIrreversible);
      expect(o.error, isNull, reason: '跳过不是失败，不能写成带错误的 failed');
      expect(o.toString(), contains('skippedIrreversible'));
    });

    test('被用户改过：outcome 为 skippedUserModified 且无 error，不重复执行', () async {
      var calls = 0;
      final rb = TaskRollback(
        taskId: 'o2',
        changes: [_rec('m')],
        stateProbe: (_) async => UserEditState.modified,
        rollback: (_, __) async {
          calls++;
          return _ok();
        },
      );

      final report = await rb.execute();

      expect(calls, 0, reason: '用户手工改过的目标绝不能回滚覆盖');
      final o = report.outcomes.single;
      expect(o.recordId, 'm');
      expect(o.status, ChangeRollbackStatus.skippedUserModified);
      expect(o.error, isNull);
      expect(report.skippedUserModified, 1);
    });

    test('成功：outcome 为 success 且无 error，按逆序逐条给出', () async {
      final rb = TaskRollback(
        taskId: 'o3',
        changes: [_rec('ok-a'), _rec('ok-b')],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, __) async => _ok(),
      );

      final report = await rb.execute();

      expect(report.outcomes.map((o) => o.recordId), ['ok-b', 'ok-a']);
      for (final o in report.outcomes) {
        expect(o.status, ChangeRollbackStatus.success);
        expect(o.error, isNull);
      }
      expect(report.reverted, 2);
    });

    test('状态未知但执行成功：outcome 仍为 success，并计入 unverified', () async {
      final rb = TaskRollback(
        taskId: 'o4',
        changes: [_rec('u')],
        stateProbe: (_) async => UserEditState.unknown,
        rollback: (_, __) async => _ok(),
      );

      final report = await rb.execute();

      expect(report.unverified, 1);
      expect(report.reverted, 1);
      expect(report.outcomes.single.status, ChangeRollbackStatus.success);
      expect(report.outcomes.single.error, isNull);
    });

    test('回滚命令失败：outcome 为 failed，error 为 stderr（去首尾空白）', () async {
      final rb = TaskRollback(
        taskId: 'o5',
        changes: [_rec('bad')],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, __) async => _fail('  permission denied  '),
      );

      final report = await rb.execute();

      final o = report.outcomes.single;
      expect(o.recordId, 'bad');
      expect(o.status, ChangeRollbackStatus.failed);
      expect(o.error, 'permission denied');
      expect(report.failures.single, contains('permission denied'));
    });

    test('回滚命令失败且 stderr 空白：error 回落为退出码描述', () async {
      final rb = TaskRollback(
        taskId: 'o6',
        changes: [_rec('bad-exit')],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, __) async => _fail('   '),
      );

      final report = await rb.execute();

      final o = report.outcomes.single;
      expect(o.recordId, 'bad-exit');
      expect(o.status, ChangeRollbackStatus.failed);
      expect(o.error, '退出码 1');
      expect(report.failures.single, contains('退出码 1'));
    });

    test('runner 返回 null：outcome 为 failed 且描述无法执行', () async {
      final rb = TaskRollback(
        taskId: 'o7',
        changes: [_rec('no-result')],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, __) async => null,
      );

      final report = await rb.execute();

      final o = report.outcomes.single;
      expect(o.recordId, 'no-result');
      expect(o.status, ChangeRollbackStatus.failed);
      expect(o.error, contains('无法执行'));
      expect(o.error, contains('主机不可用'));
      expect(report.failures.single, contains('无法执行'));
    });

    test('失败后剩余步骤全部记 notProcessed，数量等于 report.remaining', () async {
      final rb = TaskRollback(
        taskId: 'o8',
        changes: [_rec('a'), _rec('b'), _rec('c'), _rec('d')],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (r, _) async => r.id == 'c' ? _fail('boom') : _ok(),
      );

      final report = await rb.execute();

      // 逆序：d(成功) → c(失败) → b、a 未处理
      expect(report.outcomes.map((o) => o.recordId).toList(),
          ['d', 'c', 'b', 'a']);
      expect(
        report.outcomes.map((o) => o.status).toList(),
        [
          ChangeRollbackStatus.success,
          ChangeRollbackStatus.failed,
          ChangeRollbackStatus.notProcessed,
          ChangeRollbackStatus.notProcessed,
        ],
      );
      final notProcessed = report.outcomes
          .where((o) => o.status == ChangeRollbackStatus.notProcessed)
          .toList();
      expect(notProcessed, hasLength(report.remaining));
      expect(report.remaining, 2);
      for (final o in notProcessed) {
        expect(o.error, isNull, reason: '未处理不是失败，不该带失败原因');
      }
      // 失败原因直接挂在对应记录的 outcome 上（台账页按此写回）
      expect(report.outcomes.singleWhere((o) => o.recordId == 'c').error,
          'boom');
    });

    test('此前已回滚成功的记录不产生 outcome，也不重复执行', () async {
      var calls = 0;
      final rb = TaskRollback(
        taskId: 'o9',
        changes: [_rec('done', rolledBack: true), _rec('todo')],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, __) async {
          calls++;
          return _ok();
        },
      );

      final report = await rb.execute();

      expect(calls, 1);
      expect(report.skippedAlreadyRolledBack, 1);
      expect(report.outcomes.map((o) => o.recordId), ['todo']);
      expect(report.outcomes.single.status, ChangeRollbackStatus.success);
    });
  });

  // ─────────────────────────────────────────────────────────────
  // 异常兜底：单步抛异常只影响该步，不能把整个 execute() 抛掉而丢掉
  // 已完成步骤的结果（否则台账里一条结果也落不下）
  // ─────────────────────────────────────────────────────────────
  group('执行中异常兜底', () {
    test('stateProbe 抛异常：该条记 failed（带异常信息）+ 停止，后续记 notProcessed',
        () async {
      var rollbackCalls = 0;
      final rb = TaskRollback(
        taskId: 'e1',
        changes: [_rec('a'), _rec('b'), _rec('c')],
        stateProbe: (r) async {
          if (r.id == 'b') throw StateError('probe exploded');
          return UserEditState.untouched;
        },
        rollback: (_, __) async {
          rollbackCalls++;
          return _ok();
        },
      );

      // execute() 必须自己吞掉并转成 failed outcome；直接 await 若抛出则测试失败
      final report = await rb.execute();

      expect(report.outcomes.map((o) => o.recordId).toList(), ['c', 'b', 'a']);
      expect(report.outcomes[0].status, ChangeRollbackStatus.success);
      final failed = report.outcomes[1];
      expect(failed.status, ChangeRollbackStatus.failed);
      expect(failed.error, contains('状态探测异常'));
      expect(failed.error, contains('probe exploded'));
      expect(report.outcomes[2].status, ChangeRollbackStatus.notProcessed);
      expect(report.reverted, 1, reason: '已完成的那一步结果不能丢');
      expect(report.remaining, 1);
      expect(report.complete, isFalse);
      expect(report.failures.single, contains('probe exploded'));
      expect(rollbackCalls, 1, reason: '异常步骤与后续步骤都不应再执行回滚');
    });

    test('stateProbe 在第一步就抛异常：首条 failed，其余全部 notProcessed', () async {
      final rb = TaskRollback(
        taskId: 'e1b',
        changes: [_rec('a'), _rec('b'), _rec('c')],
        stateProbe: (r) async {
          if (r.id == 'c') throw StateError('first step probe down');
          return UserEditState.untouched;
        },
        rollback: (_, __) async => _ok(),
      );

      final report = await rb.execute();

      expect(report.outcomes.map((o) => o.status).toList(), [
        ChangeRollbackStatus.failed,
        ChangeRollbackStatus.notProcessed,
        ChangeRollbackStatus.notProcessed,
      ]);
      expect(report.reverted, 0);
      expect(report.remaining, 2);
      expect(report.failures, hasLength(1));
      expect(report.failures.single, contains('first step probe down'));
    });

    test('回滚 runner 抛异常：该条记 failed（带异常信息）+ 停止，不整体抛出',
        () async {
      var resolverCalls = 0;
      final rb = TaskRollback(
        taskId: 'e2',
        changes: [_rec('a'), _rec('b'), _rec('c')],
        executorResolver: (_) async {
          resolverCalls++;
          return null;
        },
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (r, _) async {
          if (r.id == 'b') throw Exception('runner boom');
          return _ok();
        },
      );

      final report = await rb.execute();

      expect(report.outcomes.map((o) => o.recordId).toList(), ['c', 'b', 'a']);
      expect(report.outcomes[0].status, ChangeRollbackStatus.success);
      final failed = report.outcomes[1];
      expect(failed.status, ChangeRollbackStatus.failed);
      expect(failed.error, contains('回滚执行异常'));
      expect(failed.error, contains('runner boom'));
      expect(report.outcomes[2].status, ChangeRollbackStatus.notProcessed);
      expect(report.reverted, 1);
      expect(report.remaining, 1);
      expect(report.complete, isFalse);
      expect(report.failures.single, contains('runner boom'));
      expect(resolverCalls, 2, reason: 'c 与 b 各取一次执行器；a 未处理不再取');
    });

    test('executorResolver 抛异常：该条记 failed（带异常信息）+ 停止，不整体抛出',
        () async {
      var rollbackCalls = 0;
      final rb = TaskRollback(
        taskId: 'e3',
        changes: [_rec('a'), _rec('b')],
        executorResolver: (host) async =>
            throw StateError('resolver down: $host'),
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (_, __) async {
          rollbackCalls++;
          return _ok();
        },
      );

      final report = await rb.execute();

      // 逆序：先 b
      expect(report.outcomes.map((o) => o.recordId).toList(), ['b', 'a']);
      final failed = report.outcomes[0];
      expect(failed.status, ChangeRollbackStatus.failed);
      expect(failed.error, contains('回滚执行异常'));
      expect(failed.error, contains('resolver down'));
      expect(failed.error, contains('h1'));
      expect(report.outcomes[1].status, ChangeRollbackStatus.notProcessed);
      expect(report.reverted, 0);
      expect(report.remaining, 1);
      expect(report.complete, isFalse);
      expect(rollbackCalls, 0, reason: '取不到执行器不应再调用回滚 runner');
    });

    test('本机还原记录不经过 executorResolver（resolver 抛错也不影响本机还原）',
        () async {
      var resolverCalls = 0;
      final rb = TaskRollback(
        taskId: 'e4',
        changes: [
          _rec('local-ok',
              rollback: null, localFrom: '/backup/a', localTo: '/etc/a'),
        ],
        executorResolver: (_) async {
          resolverCalls++;
          throw StateError('resolver should not be called');
        },
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (r, executor) async {
          expect(executor, isNull);
          return _ok();
        },
      );

      final report = await rb.execute();

      expect(resolverCalls, 0,
          reason: '本机还原走 Dart 文件 I/O，绝不取远程执行器');
      expect(report.reverted, 1);
      expect(report.outcomes.single.status, ChangeRollbackStatus.success);
    });
  });

  // ─────────────────────────────────────────────────────────────
  // 汇总（report 计数字段）与明细（outcomes）必须由同一次循环产出
  // ─────────────────────────────────────────────────────────────
  group('outcome 与报告计数一致', () {
    int count(List<RollbackOutcome> os, ChangeRollbackStatus s) =>
        os.where((o) => o.status == s).length;

    test('全部有着落：各状态的数量与报告字段一一对应', () async {
      final rb = TaskRollback(
        taskId: 'c1',
        changes: [
          _rec('done', rolledBack: true),
          _rec('mod'),
          _rec('irr', command: 'systemctl restart nginx', rollback: null),
          _rec('ok-1'),
          _rec('ok-2'),
        ],
        stateProbe: (r) async =>
            r.id == 'mod' ? UserEditState.modified : UserEditState.untouched,
        rollback: (_, __) async => _ok(),
      );

      final report = await rb.execute();

      expect(report.reverted, 2);
      expect(report.skippedIrreversible, 1);
      expect(report.skippedUserModified, 1);
      expect(report.skippedAlreadyRolledBack, 1);
      expect(report.remaining, 0);
      expect(report.failures, isEmpty);
      expect(report.complete, isTrue);

      expect(count(report.outcomes, ChangeRollbackStatus.success),
          report.reverted);
      expect(count(report.outcomes, ChangeRollbackStatus.skippedIrreversible),
          report.skippedIrreversible);
      expect(count(report.outcomes, ChangeRollbackStatus.skippedUserModified),
          report.skippedUserModified);
      expect(count(report.outcomes, ChangeRollbackStatus.notProcessed),
          report.remaining);
      expect(count(report.outcomes, ChangeRollbackStatus.failed),
          report.failures.length);
      // 已回滚的记录本就是 success，不产生 outcome（否则会重复落账）：
      // 明细总数 = 记录数 - skippedAlreadyRolledBack，没有多出来的条目
      expect(report.outcomes,
          hasLength(rb.changes.length - report.skippedAlreadyRolledBack));
      expect(report.outcomes.map((o) => o.recordId).toSet(),
          {'mod', 'irr', 'ok-1', 'ok-2'});
    });

    test('部分失败：outcome 总数仍等于记录数，failed 与 failures 对齐', () async {
      final rb = TaskRollback(
        taskId: 'c2',
        changes: [_rec('a'), _rec('b'), _rec('c'), _rec('d')],
        stateProbe: (_) async => UserEditState.untouched,
        rollback: (r, _) async => r.id == 'c' ? _fail('disk full') : _ok(),
      );

      final report = await rb.execute();

      expect(report.reverted, 1);
      expect(report.remaining, 2);
      expect(report.failures, hasLength(1));
      expect(report.complete, isFalse);

      expect(count(report.outcomes, ChangeRollbackStatus.success),
          report.reverted);
      expect(count(report.outcomes, ChangeRollbackStatus.failed),
          report.failures.length);
      expect(count(report.outcomes, ChangeRollbackStatus.notProcessed),
          report.remaining);
      expect(count(report.outcomes, ChangeRollbackStatus.skippedIrreversible),
          report.skippedIrreversible);
      expect(count(report.outcomes, ChangeRollbackStatus.skippedUserModified),
          report.skippedUserModified);
      expect(report.outcomes, hasLength(rb.changes.length));
      expect(report.outcomes.map((o) => o.recordId).toSet(),
          rb.changes.map((r) => r.id).toSet());
    });

    test('异常兜底场景同样满足一致性（每条记录都有且只有一个 outcome）', () async {
      final rb = TaskRollback(
        taskId: 'c3',
        changes: [_rec('a'), _rec('b'), _rec('c')],
        stateProbe: (r) async {
          if (r.id == 'b') throw StateError('probe down');
          return UserEditState.untouched;
        },
        rollback: (_, __) async => _ok(),
      );

      final report = await rb.execute();

      expect(count(report.outcomes, ChangeRollbackStatus.success),
          report.reverted);
      expect(count(report.outcomes, ChangeRollbackStatus.failed),
          report.failures.length);
      expect(count(report.outcomes, ChangeRollbackStatus.notProcessed),
          report.remaining);
      expect(report.outcomes, hasLength(rb.changes.length));
      expect(report.reverted + report.remaining + report.failures.length, 3);
    });
  });
}
