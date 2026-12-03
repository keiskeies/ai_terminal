import 'package:ai_terminal/models/host_profile.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/host_profile_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _profilesTable = '''
  CREATE TABLE host_profiles (
    hostId TEXT PRIMARY KEY,
    collectedAt INTEGER NOT NULL,
    os TEXT,
    kernel TEXT,
    initSystem TEXT,
    packageManager TEXT,
    shell TEXT,
    hostname TEXT,
    timezone TEXT,
    summaryJson TEXT NOT NULL DEFAULT '{}',
    baselineHash TEXT,
    previousJson TEXT,
    previousCollectedAt INTEGER
  )
''';

HostProfile _profile({
  required DateTime at,
  List<HostServiceEntry> services = const [],
  List<int> ports = const [],
  List<String> cron = const [],
  List<String> timers = const [],
  List<HostCertEntry> certs = const [],
  List<HostPackageEntry> packages = const [],
}) {
  final base = HostProfile(
    hostId: 'h1',
    collectedAt: at,
    os: 'Ubuntu 22.04',
    kernel: '5.15',
    initSystem: 'systemd',
    packageManager: 'apt-get',
    hostname: 'web1',
    services: services,
    ports: ports,
    cronEntries: cron,
    timers: timers,
    certificates: certs,
    packages: packages,
  );
  return base.withBaselineHash(HostProfile.computeBaselineHash(
    services: services,
    ports: ports,
    cronEntries: cron,
    timers: timers,
    certificates: certs,
    packages: packages,
  ));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('基线 hash 与列表顺序无关', () {
    final a = HostProfile.computeBaselineHash(
      services: const [
        HostServiceEntry(name: 'nginx', active: true, enabled: true),
        HostServiceEntry(name: 'sshd', active: true, enabled: true),
      ],
      ports: const [80, 22],
      cronEntries: const ['a', 'b'],
      timers: const ['t1'],
      certificates: const [],
      packages: const [HostPackageEntry(name: 'nginx', version: '1.24')],
    );
    final b = HostProfile.computeBaselineHash(
      services: const [
        HostServiceEntry(name: 'sshd', active: true, enabled: true),
        HostServiceEntry(name: 'nginx', active: true, enabled: true),
      ],
      ports: const [22, 80],
      cronEntries: const ['b', 'a'],
      timers: const ['t1'],
      certificates: const [],
      packages: const [HostPackageEntry(name: 'nginx', version: '1.24')],
    );
    expect(a, b);
  });

  test('基线 diff 能发现新增/消失/状态变化', () {
    final prev = _profile(
      at: DateTime.utc(2026, 12, 1),
      services: const [
        HostServiceEntry(name: 'nginx', active: true, enabled: true),
        HostServiceEntry(name: 'sshd', active: true, enabled: true),
        HostServiceEntry(name: 'cron', active: true),
      ],
      ports: const [22, 80, 443],
      cron: const ['0 * * * * backup'],
      timers: const ['certbot.timer'],
      certs: [
        HostCertEntry(
            path: '/etc/ssl/a.pem', expiresAt: DateTime.utc(2027, 1, 1)),
      ],
      packages: const [HostPackageEntry(name: 'nginx', version: '1.24.0')],
    );
    final curr = _profile(
      at: DateTime.utc(2026, 12, 4),
      services: const [
        HostServiceEntry(name: 'nginx', active: false, enabled: true),
        HostServiceEntry(name: 'sshd', active: true, enabled: true),
        HostServiceEntry(name: 'redis', active: true),
      ],
      ports: const [22, 80, 8080],
      cron: const ['0 * * * * backup', '*/5 * * * * health'],
      timers: const ['certbot.timer', 'backup.timer'],
      certs: [
        HostCertEntry(
            path: '/etc/ssl/a.pem', expiresAt: DateTime.utc(2027, 2, 1)),
        HostCertEntry(
            path: '/etc/ssl/b.pem', expiresAt: DateTime.utc(2027, 3, 1)),
      ],
      packages: const [HostPackageEntry(name: 'nginx', version: '1.24.1')],
    );

    final diff = HostProfileService.buildDiff(prev, curr);
    expect(diff.addedServices, contains('redis'));
    expect(diff.removedServices, contains('cron'));
    expect(diff.changedServices, contains('nginx'));
    expect(diff.addedPorts, contains(8080));
    expect(diff.removedPorts, contains(443));
    expect(diff.addedCron, contains('*/5 * * * * health'));
    expect(diff.addedTimers, contains('backup.timer'));
    expect(diff.changedCertificates.join(), contains('到期时间变化'));
    expect(diff.changedCertificates.join(), contains('新增'));
    expect(diff.changedPackages.join(), contains('1.24.0 → 1.24.1'));
    expect(diff.isEmpty, isFalse);
    expect(diff.toLines(), isNotEmpty);
  });

  test('画像摘要不超过 1500 字符且包含关键信息', () {
    final profile = _profile(
      at: DateTime.now(),
      services: List.generate(
          60, (i) => HostServiceEntry(name: 'svc$i', active: i.isEven)),
      ports: List.generate(100, (i) => 1000 + i),
      cron: List.generate(10, (i) => '* * * * * job$i'),
      timers: List.generate(10, (i) => 'timer$i.timer'),
    );
    final summary = profile.buildPromptSummary();
    expect(summary.length, lessThanOrEqualTo(1500));
    expect(summary, contains('运行服务'));
    expect(summary, contains('监听端口'));
    expect(summary, contains('Cron'));
  });

  test('持久化后重启（重载缓存）仍可读，并保留上一版基线', () async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    addTearDown(db.close);
    await db.execute(_profilesTable);
    HostProfilesDao.databaseOverride = db;
    addTearDown(() => HostProfilesDao.databaseOverride = null);

    final p1 = _profile(
      at: DateTime.utc(2026, 12, 1),
      services: const [
        HostServiceEntry(name: 'nginx', active: true)
      ],
      ports: const [80],
    );
    await HostProfilesDao.upsert(p1);

    final p2 = _profile(
      at: DateTime.utc(2026, 12, 4),
      services: const [
        HostServiceEntry(name: 'nginx', active: true),
        HostServiceEntry(name: 'redis', active: true),
      ],
      ports: const [80, 6379],
    );
    await HostProfilesDao.upsert(p2);

    await HostProfilesDao.loadCache();
    expect(HostProfilesDao.getCached('h1')!.ports, contains(6379));
    final all = await HostProfilesDao.getAll();
    expect(all, hasLength(1));

    final previous = await HostProfilesDao.getPrevious('h1');
    expect(previous, isNotNull);
    expect(previous!.ports, const [80]);
    expect(previous.services.map((e) => e.name), isNot(contains('redis')));
  });

  test('TTL：新鲜缓存直接复用，过期后重新采集并滚动基线', () async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    addTearDown(db.close);
    await db.execute(_profilesTable);
    HostProfilesDao.databaseOverride = db;
    addTearDown(() => HostProfilesDao.databaseOverride = null);

    final now = DateTime.now();
    final fresh = _profile(at: now, ports: const [80]);
    await HostProfilesDao.upsert(fresh);

    final service = HostProfileService(ttl: const Duration(hours: 1));
    final reused = await service.getOrCollect(
        hostId: 'h1', executor: null, isLocal: false);
    expect(reused, isNotNull);
    expect(reused!.ports, const [80]);
    expect(reused.collectedAt.millisecondsSinceEpoch,
        fresh.collectedAt.millisecondsSinceEpoch);

    // 超过 TTL：即使采集器不可用也要重新采集并更新 collectedAt
    final stale = _profile(
        at: now.subtract(const Duration(hours: 2)), ports: const [80]);
    await HostProfilesDao.upsert(stale);
    final refreshed = await service.getOrCollect(
        hostId: 'h1', executor: null, isLocal: false);
    expect(refreshed, isNotNull);
    expect(refreshed!.collectedAt.isAfter(stale.collectedAt), isTrue);
    final stored = await HostProfilesDao.get('h1');
    expect(stored!.collectedAt.millisecondsSinceEpoch,
        refreshed.collectedAt.millisecondsSinceEpoch);
    // 重新采集会把旧画像滚到 previous，基线不丢
    final previous = await HostProfilesDao.getPrevious('h1');
    expect(previous, isNotNull);
    expect(previous!.ports, contains(80));

    // force=true 即使缓存新鲜也重新采集
    final forced = await service.getOrCollect(
        hostId: 'h1', executor: null, isLocal: false, force: true);
    expect(forced, isNotNull);
    expect(forced!.collectedAt.isAfter(refreshed.collectedAt), isTrue);
  });
}
