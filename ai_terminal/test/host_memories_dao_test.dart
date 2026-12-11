import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/models/host_memory.dart';
import 'package:ai_terminal/services/daos.dart';

/// HostMemoriesDao 的集成测试（真实 sqlite，内存库）。
///
/// 只测 DAO 自身的 SQL 语义（版本化、软删恢复、保留上限、级联）。
/// 建表用生产的 `createSchemaForTesting`：它在传入的库上执行 _onCreate，
/// 不触碰加密与平台路径（原本担心的"要拉起整个应用初始化"并不成立），
/// 而手抄副本会在 schema 加列时静默落后，让 DAO 写一个不存在的列。
Future<void> _createTables(Database db) => DbInit.createSchemaForTesting(db);

HostMemory _mem({
  required String id,
  String content = '生产 web',
  String memKey = 'role',
  HostMemoryScope scope = HostMemoryScope.host,
  String scopeId = 'h1',
  String? hostId = 'h1',
  DateTime? validTo,
}) {
  final now = DateTime(2026, 12, 9, 10);
  return HostMemory(
    id: id,
    scope: scope,
    scopeId: scopeId,
    hostId: hostId,
    kind: HostMemoryKind.role,
    memKey: memKey,
    content: content,
    source: HostMemorySource.agent,
    validFrom: now,
    validTo: validTo,
    createdAt: now,
    updatedAt: now,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await _createTables(db);
    HostMemoriesDao.databaseOverride = db;
    await HostMemoriesDao.loadCache();
  });

  tearDown(() async {
    HostMemoriesDao.databaseOverride = null;
    await db.close();
  });

  test('同 key 不同内容形成版本：旧版被 superseded', () async {
    await HostMemoriesDao.upsertVersioned(_mem(id: 'v1', content: '用 git pull'));
    await HostMemoriesDao.upsertVersioned(
        _mem(id: 'v2', content: '改用 rsync'));

    final active = HostMemoriesDao.findActiveByKey(
        scope: HostMemoryScope.host, scopeId: 'h1', memKey: 'role');
    expect(active, isNotNull);
    expect(active!.id, 'v2');

    final old = HostMemoriesDao.getCachedById('v1');
    expect(old!.supersededBy, 'v2');
    expect(old.isValidAt(DateTime(2026, 12, 10)), isFalse);
  });

  test('同 key 同内容为 NOOP：不产生新版本', () async {
    await HostMemoriesDao.upsertVersioned(_mem(id: 'v1', content: '用 git pull'));
    final result =
        await HostMemoriesDao.upsertVersioned(_mem(id: 'v2', content: '用 git pull'));
    // NOOP 返回既有记录
    expect(result.id, 'v1');
    final active = HostMemoriesDao.findActiveByKey(
        scope: HostMemoryScope.host, scopeId: 'h1', memKey: 'role');
    expect(active!.id, 'v1');
  });

  test('软删后可恢复', () async {
    await HostMemoriesDao.upsertVersioned(_mem(id: 'm1'));
    await HostMemoriesDao.softForget('m1', now: DateTime(2026, 12, 9, 11));
    expect(
        HostMemoriesDao.getCachedById('m1')!.isValidAt(DateTime(2026, 12, 10)),
        isFalse);
    await HostMemoriesDao.restore('m1');
    expect(
        HostMemoriesDao.getCachedById('m1')!.isValidAt(DateTime(2026, 12, 10)),
        isTrue);
  });

  test('淡忘再恢复不吞掉原 TTL（M1）', () async {
    // 原本 12-20 过期的事实，12-9 淡忘、12-10 恢复后必须仍在 12-20 过期。
    // 旧实现恢复时直接清空 validTo，等于把这条变成永不过期。
    final original = DateTime(2026, 12, 20);
    await HostMemoriesDao.upsertVersioned(_mem(id: 'ttl', validTo: original));
    await HostMemoriesDao.softForget('ttl', now: DateTime(2026, 12, 9, 11));
    expect(HostMemoriesDao.getCachedById('ttl')!.forgottenAt, original);

    await HostMemoriesDao.restore('ttl');
    final back = HostMemoriesDao.getCachedById('ttl')!;
    expect(back.validTo, original);
    expect(back.forgottenAt, isNull);
    expect(back.isValidAt(DateTime(2026, 12, 19)), isTrue);
    expect(back.isExpiredAt(DateTime(2026, 12, 21)), isTrue,
        reason: '恢复不是续期：原 TTL 必须继续生效');

    // DB 侧同样还原（缓存对了库没对，重启后行为就变了）
    await HostMemoriesDao.loadCache();
    expect(HostMemoriesDao.getCachedById('ttl')!.validTo, original);
  });

  test('物理删除新版会解除旧版的悬空 supersede', () async {
    await HostMemoriesDao.upsertVersioned(_mem(id: 'v1', content: 'a'));
    await HostMemoriesDao.upsertVersioned(_mem(id: 'v2', content: 'b'));
    await HostMemoriesDao.delete('v2');
    final old = HostMemoriesDao.getCachedById('v1');
    expect(old, isNotNull);
    expect(old!.supersededBy, isNull);
  });

  test('candidatesForHost 合并 host + group + global 且排除过期', () async {
    await HostMemoriesDao.upsertVersioned(_mem(id: 'h', scope: HostMemoryScope.host, scopeId: 'h1', memKey: 'k1'));
    await HostMemoriesDao.upsertVersioned(_mem(
        id: 'g', scope: HostMemoryScope.group, scopeId: 'web', memKey: 'k2'));
    await HostMemoriesDao.upsertVersioned(_mem(
        id: 'gl',
        scope: HostMemoryScope.global,
        scopeId: HostMemoriesDao.globalScopeId,
        memKey: 'k3'));
    await HostMemoriesDao.upsertVersioned(_mem(
        id: 'exp',
        memKey: 'k4',
        validTo: DateTime(2026, 12, 1)));

    final list = HostMemoriesDao.candidatesForHost(hostId: 'h1', group: 'web');
    final ids = list.map((m) => m.id).toSet();
    expect(ids, containsAll(['h', 'g', 'gl']));
    expect(ids, isNot(contains('exp')));
  });

  test('deleteByHost 清空该主机全部记忆', () async {
    await HostMemoriesDao.upsertVersioned(_mem(id: 'a', hostId: 'h1'));
    await HostMemoriesDao.upsertVersioned(_mem(id: 'b', memKey: 'k2', hostId: 'h1'));
    await HostMemoriesDao.deleteByHost('h1');
    expect(HostMemoriesDao.getCachedById('a'), isNull);
    expect(HostMemoriesDao.getCachedById('b'), isNull);
  });

  test('deleteByHost 不删组/全局共享记忆，只清溯源 hostId', () async {
    // hostId 是溯源字段（"这条组记忆当初在哪台机器上写的"），不是所有权。
    // 删主机时若连它一起删，同组其它主机的注入段落会无故缺内容。
    await HostMemoriesDao.upsertVersioned(
        _mem(id: 'own', hostId: 'h1'));
    await HostMemoriesDao.upsertVersioned(_mem(
        id: 'shared', memKey: 'shared_key', scope: HostMemoryScope.group,
        scopeId: 'web', hostId: 'h1'));
    await HostMemoriesDao.upsertVersioned(_mem(
        id: 'glob', memKey: 'glob_key', scope: HostMemoryScope.global,
        scopeId: HostMemoriesDao.globalScopeId, hostId: 'h1'));

    await HostMemoriesDao.deleteByHost('h1');

    expect(HostMemoriesDao.getCachedById('own'), isNull);
    expect(HostMemoriesDao.getCachedById('shared')!.hostId, isNull);
    expect(HostMemoriesDao.getCachedById('glob')!.hostId, isNull);
    expect(
        HostMemoriesDao.candidatesForHost(hostId: 'h2', group: 'web')
            .map((m) => m.id),
        containsAll(['shared', 'glob']));

    // 落库侧同样成立：重新读缓存后共享条目仍在
    await HostMemoriesDao.loadCache();
    expect(HostMemoriesDao.getCachedById('shared'), isNotNull);
    expect((await db.query('host_memories', where: "scope = 'host'")), isEmpty);
  });

  test('bumpHits 累加命中计数', () async {
    await HostMemoriesDao.upsertVersioned(_mem(id: 'm1'));
    await HostMemoriesDao.bumpHits(['m1'], now: DateTime(2026, 12, 9, 12));
    await HostMemoriesDao.bumpHits(['m1'], now: DateTime(2026, 12, 9, 13));
    expect(HostMemoriesDao.getCachedById('m1')!.hitCount, 2);
  });

  // 保留上限兜底：文件顶部注释把它列为本文件的测试范围，之前却没有对应用例。
  // 这条路径决定"老记忆会不会把新记忆挤掉"，只靠读代码判断不了——淘汰集合是
  // `supersededBy != null || isExpiredAt(now)`，写成"整表按最旧截断"的错实现
  // 同样能让条数变少，只有正反两个方向都断言才拦得住。
  test('超过保留上限只淘汰历史/过期条目，有效条目不被挤掉', () async {
    final cap = HostMemoriesDao.retainPerScopeForTest;

    // 正向：cap+1 条有效且未过期 → 一条都不能少
    for (var i = 0; i <= cap; i++) {
      await HostMemoriesDao.upsertVersioned(_mem(id: 'live-$i', memKey: 'k$i'));
    }
    expect(
        HostMemoriesDao.cached.where((m) => m.scopeId == 'h1').length, cap + 1,
        reason: '有效且未过期的版本是用户既有事实，超限也不能自动删除');

    // 反向：同样超限，但全部已过期 → 必须收敛到上限内，且库里同步删除
    for (var i = 0; i <= cap; i++) {
      await HostMemoriesDao.upsertVersioned(_mem(
          id: 'dead-$i',
          memKey: 'k$i',
          scopeId: 'h2',
          validTo: DateTime(2020, 1, 1)));
    }
    final left =
        HostMemoriesDao.cached.where((m) => m.scopeId == 'h2').toList();
    expect(left.length, lessThanOrEqualTo(cap),
        reason: '过期条目堆积时必须收敛到上限内');
    expect(left.every((m) => m.isExpiredAt(DateTime(2026, 12, 10))), isTrue,
        reason: '剩下的必须全是过期条目，不能顺手删掉有效的');
    expect(HostMemoriesDao.getCachedById('live-0'), isNotNull,
        reason: '兜底不得越界动别的 scopeId');

    // 缓存收敛后库必须同步，否则重启一次又长回来
    final rows = await db.query('host_memories', where: 'scopeId = ?',
        whereArgs: ['h2']);
    expect(rows.length, left.length);
  });
}
