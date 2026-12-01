import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/services/ssh_connection_pool.dart';
import 'package:ai_terminal/services/ssh_service.dart';

/// 不连真实服务器的假服务：继承真实 SSHService 以复用它的
/// outputController / dispose 语义，只把建连与 isConnected 换掉。
class _FakeSSHService extends SSHService {
  _FakeSSHService(super.config);

  bool alive = true;

  /// 模拟空闲保活探测判定链路已断（isConnected 转 false，但连接仍在池里）。
  void markDead() => alive = false;

  @override
  bool get isConnected => alive;

  @override
  Future<void> connect({
    String? password,
    String? privateKeyContent,
    String? passphrase,
    HostConfig? jumpHostConfig,
    String? jumpPassword,
    String? jumpPrivateKeyContent,
    int? columns,
    int? rows,
  }) async {}
}

HostConfig _config(String id) => HostConfig.create(
      id: id,
      name: 'test-$id',
      host: '127.0.0.1',
      port: 22,
      username: 'tester',
      authType: 'password',
    );

void main() {
  late List<_FakeSSHService> created;

  setUp(() {
    created = [];
    SSHConnectionPool.serviceFactoryForTesting = (config) {
      final svc = _FakeSSHService(config);
      created.add(svc);
      return svc;
    };
  });

  tearDown(() async {
    await SSHConnectionPool.dispose();
    SSHConnectionPool.serviceFactoryForTesting = null;
  });

  test('release 归零后移出池，并关闭 outputController', () async {
    final a = await SSHConnectionPool.acquire('tab-a', _config('host-a'));
    final b = await SSHConnectionPool.acquire('tab-a', _config('host-a'));
    expect(identical(a, b), isTrue);
    expect(SSHConnectionPool.stats['totalConnections'], 1);

    SSHConnectionPool.release('tab-a');
    expect(SSHConnectionPool.stats['totalConnections'], 1,
        reason: '还有 1 个持有者时不销毁');
    expect(a.outputController.isClosed, isFalse);

    SSHConnectionPool.release('tab-a');
    expect(SSHConnectionPool.stats['totalConnections'], 0);
    expect(a.outputController.isClosed, isTrue,
        reason: '归零必须 dispose，不能只 disconnect');
  });

  test('forceDisconnect 释放连接对象，dispose 幂等', () async {
    final svc = await SSHConnectionPool.acquire('tab-b', _config('host-b'));

    await SSHConnectionPool.forceDisconnect('tab-b');
    expect(SSHConnectionPool.stats['totalConnections'], 0);
    expect(svc.outputController.isClosed, isTrue);

    // 重复 dispose 不应抛 StateError（向已关闭流 add）
    expect(() => svc.dispose(), returnsNormally);
    await SSHConnectionPool.forceDisconnect('tab-b');
  });

  test('pool.dispose 关闭所有 service', () async {
    final a = await SSHConnectionPool.acquire('tab-c1', _config('host-c1'));
    final b = await SSHConnectionPool.acquire('tab-c2', _config('host-c2'));
    expect(SSHConnectionPool.stats['totalConnections'], 2);

    await SSHConnectionPool.dispose();
    expect(SSHConnectionPool.stats['totalConnections'], 0);
    expect(a.outputController.isClosed, isTrue);
    expect(b.outputController.isClosed, isTrue);
  });

  test('归零回收只处理引用计数归零的条目，绝不回收被持有的连接', () async {
    // 兜底路径：release() 本应把归零条目当场移出池，这里覆盖"漏 release"。
    final orphan =
        await SSHConnectionPool.acquire('tab-orphan', _config('host-orphan'));
    final held =
        await SSHConnectionPool.acquire('tab-held', _config('host-held'));
    expect(SSHConnectionPool.stats['totalConnections'], 2);

    SSHConnectionPool.release('tab-orphan');
    expect(SSHConnectionPool.stats['totalConnections'], 1,
        reason: 'release 归零时已当场移除');
    expect(orphan.outputController.isClosed, isTrue);

    // 再兜底一次：仍被持有的条目不得被动到
    SSHConnectionPool.cleanupForTesting();
    expect(SSHConnectionPool.stats['totalConnections'], 1);
    expect(held.outputController.isClosed, isFalse,
        reason: 'refCount=1 是打开着这个 tab 的创建者，不是孤儿');
  });

  test('连接不论闲置多久都归持有它的 tab 管，定时器无权回收', () async {
    // 用户场景：打开 192.168.1.5 的 tab 后读文档 / 让 Agent 跑长命令。
    // 期间没有新的 acquire —— refCount 恒为 1。此前按"闲置超过阈值"判定
    // 回收，会把这条活连接 dispose 掉：outputController 关闭、_session 清空，
    // 之后所有按键静默丢弃，而 _intentionalDisconnect 让 onDisconnected 不触发，
    // 于是 tab 一直显示已连接、不出 lost 角标、不排自动重连 —— 正是用户报的
    // "服务器其实断了但软件完全不知道，命令全都执行不了，只能手动重连"。
    final svc = await SSHConnectionPool.acquire('tab-open', _config('host-x'));

    SSHConnectionPool.cleanupForTesting();

    expect(svc.outputController.isClosed, isFalse,
        reason: 'refCount=1 是打开着这个 tab 的创建者，不是孤儿');
    expect(SSHConnectionPool.stats['totalConnections'], 1);
    // 用户随后敲键仍然写得到远端（writeToTerminal 在 _session 被清后静默丢弃）
    expect(() => svc.writeToTerminal('ls\n'), returnsNormally);
  });

  test('池不会把已判死的 service 交给新的借用者', () async {
    final svc = await SSHConnectionPool.acquire('tab-dying', _config('host-d'));
    expect(await SSHConnectionPool.acquire('tab-dying', _config('host-d')),
        same(svc),
        reason: '还活着时复用同一条连接');

    (svc as _FakeSSHService).markDead();

    final replacement =
        await SSHConnectionPool.acquire('tab-dying', _config('host-d'));
    expect(svc.outputController.isClosed, isTrue,
        reason: '死连接必须被 dispose，不能只换引用');
    expect(replacement, isNot(same(svc)),
        reason: '已判死的 service 不能继续往外发');
  });
}
