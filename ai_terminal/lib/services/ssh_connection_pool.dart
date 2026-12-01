import 'package:flutter/foundation.dart';
import '../models/host_config.dart';
import 'ssh_service.dart';

class _PoolEntry {
  final SSHService service;
  int refCount = 1;

  _PoolEntry({
    required this.service,
  });
}

class SSHConnectionPool {
  static final Map<String, _PoolEntry> _pool = {};

  /// 仅供测试注入假的 SSHService 工厂，避免单测依赖真实 SSH 连接。
  /// 生产路径恒为 null → 正常构造 SSHService。
  @visibleForTesting
  static SSHService Function(HostConfig config)? serviceFactoryForTesting;

  /// 正在进行的 acquire（去重，避免并发创建多个连接）
  static final Map<String, Future<SSHService>> _pendingAcquires = {};

  /// 每个连接键最近用过的 pty 尺寸。重连会新建 SSHService，实测列数只存在旧实例上；
  /// 不缓存的话后台自动重连的登录横幅只能退回默认 80 列，和终端宽度对不齐。
  ///
  /// 键是 tabId，而 tabId 每次开标签都是新 id —— 关掉的标签永远不会再 acquire，
  /// 这条记录就成了永久死数据。上限按同时打开的标签数量取，超出按最久未用淘汰。
  static final Map<String, ({int columns, int rows})> _lastSizes = {};
  static const int _lastSizesCap = 32;

  /// 获取或创建连接
  static Future<SSHService> acquire(
    String hostId,
    HostConfig config, {
    String? password,
    String? privateKeyContent,
    String? passphrase,
    HostConfig? jumpHostConfig,
    String? jumpPassword,
    String? jumpPrivateKeyContent,
    int? columns,
    int? rows,
  }) async {
    // 检查是否存在且仍然连接
    if (_pool.containsKey(hostId)) {
      final entry = _pool[hostId]!;
      if (entry.service.isConnected) {
        entry.refCount++;
        return entry.service;
      }
      // 空闲保活探测判定断开后 isConnected 即为 false，重开这个 tab 时
      // 在这里换新连接，不会把已死的 service 交出去。
      _rememberSize(hostId, entry.service);
      entry.service.dispose();
      _pool.remove(hostId);
    }
    columns ??= _lastSizes[hostId]?.columns;
    rows ??= _lastSizes[hostId]?.rows;

    // A7: 并发去重 — 同一 hostId 的并发 acquire 复用同一个 Future
    if (_pendingAcquires.containsKey(hostId)) {
      final svc = await _pendingAcquires[hostId]!;
      if (_pool.containsKey(hostId)) {
        _pool[hostId]!.refCount++;
      }
      return svc;
    }

    final future = _doAcquire(
      hostId,
      config,
      password: password,
      privateKeyContent: privateKeyContent,
      passphrase: passphrase,
      jumpHostConfig: jumpHostConfig,
      jumpPassword: jumpPassword,
      jumpPrivateKeyContent: jumpPrivateKeyContent,
      columns: columns,
      rows: rows,
    );
    _pendingAcquires[hostId] = future;
    try {
      return await future;
    } finally {
      _pendingAcquires.remove(hostId);
    }
  }

  static Future<SSHService> _doAcquire(
    String hostId,
    HostConfig config, {
    String? password,
    String? privateKeyContent,
    String? passphrase,
    HostConfig? jumpHostConfig,
    String? jumpPassword,
    String? jumpPrivateKeyContent,
    int? columns,
    int? rows,
  }) async {
    final service =
        serviceFactoryForTesting?.call(config) ?? SSHService(config);
    try {
      // 总超时必须大于单次建连超时（跳板机要串两段），否则用户把
      // 「连接超时」调到 60 s 也会被这里 30 s 先掐断。
      await service
          .connect(
            password: password,
            privateKeyContent: privateKeyContent,
            passphrase: passphrase,
            jumpHostConfig: jumpHostConfig,
            jumpPassword: jumpPassword,
            jumpPrivateKeyContent: jumpPrivateKeyContent,
            columns: columns,
            rows: rows,
          )
          .timeout(overallConnectTimeoutFor(
            config,
            jumpHostConfig: jumpHostConfig,
          ));
    } catch (e) {
      // N4: 异常时清理 service，避免连接泄漏
      service.dispose();
      rethrow;
    }

    _pool[hostId] = _PoolEntry(service: service);
    return service;
  }

  /// 池侧整体建连超时：必须覆盖每一段的建连超时（跳板机串两段），
  /// 否则用户把「连接超时」调大反而会被池里的固定值先掐断。
  /// 跳板机段的超时按 [jumpHostConfig] 自己算，不按主机配置猜：
  /// 调用方合成的跳板机 HostConfig 不带 timeout，两段并不相等。
  static Duration overallConnectTimeoutFor(
    HostConfig config, {
    HostConfig? jumpHostConfig,
  }) {
    final legs = SSHService.connectTimeoutFor(config) +
        (jumpHostConfig == null
            ? Duration.zero
            : SSHService.connectTimeoutFor(jumpHostConfig));
    return legs + const Duration(seconds: 15);
  }

  /// 释放连接
  /// 调用方无需 await — 引用计数已同步递减、连接已同步移出池，
  /// dispose 内部对 disconnect 是 fire-and-forget（关 session/socket 是异步的）。
  static void release(String hostId) {
    if (!_pool.containsKey(hostId)) return;

    final entry = _pool[hostId]!;
    entry.refCount--;

    if (entry.refCount <= 0) {
      _pool.remove(hostId);
      // 标签关掉就是这个连接键的终点：尺寸缓存一并丢。刻意不在
      // forceDisconnect / acquire 换连接时清 —— 那两条是重连路径，下一次
      // connect 还要靠这条记录对齐登录横幅的列数。
      _lastSizes.remove(hostId);
      // R2: dispose 同时断开 SSH 会话并关闭 outputController，且必须做——
      // 只 disconnect 会漏掉一个 StreamController。
      try {
        entry.service.dispose();
      } catch (e) {
        // dispose 失败通常是重复关闭，仅记录，不影响引用计数已递减的事实
        debugPrint('[SSHConnectionPool] dispose 失败 (hostId=$hostId): $e');
      }
    }
  }

  /// 获取连接（不增加引用计数）
  static SSHService? get(String hostId) {
    return _pool[hostId]?.service;
  }

  /// 检查连接是否存在且已连接
  static bool isConnected(String hostId) {
    return _pool[hostId]?.service.isConnected ?? false;
  }

  /// 强制断开连接
  static Future<void> forceDisconnect(String hostId) async {
    final entry = _pool.remove(hostId);
    if (entry != null) {
      _rememberSize(hostId, entry.service);
      // dispose = disconnect + 关闭 outputController；重连会新建 service，
      // 旧 service 的流对象必须一并释放，否则每次重连泄漏一个 StreamController。
      entry.service.dispose();
    }
  }

  /// 回收引用计数已归零的条目（兜底，正常情况下 release() 已当场移除）。
  ///
  /// 刻意不做"闲置多久就回收"：一个 tab 从建连到关闭只 acquire 一次，
  /// refCount 恒为 1、lastActive 停在建连那一刻。按闲置判定就会把打开着、
  /// 但用户正在读文档 / Agent 正在跑长命令的 tab 的连接 dispose 掉。而
  /// dispose → disconnect 会置 _intentionalDisconnect，onDisconnected 不触发
  /// → tab 仍显示已连接、不出 lost 角标、不排自动重连，之后所有按键在
  /// writeToTerminal 里静默丢弃。用户看到的正是"服务器其实断了但软件完全
  /// 不知道，命令全都执行不了，只能手动重连"。
  ///
  /// 连接的生命周期归持有它的 tab（release / forceDisconnect）。死连接由
  /// SSHService 的空闲保活探测负责发现并上报，不由定时器回收。
  static void _reclaimZeroRefEntries() {
    final toRemove = <String>[];
    _pool.forEach((hostId, entry) {
      if (entry.refCount <= 0) {
        _rememberSize(hostId, entry.service);
        entry.service.dispose();
        toRemove.add(hostId);
      }
    });
    for (final hostId in toRemove) {
      _pool.remove(hostId);
    }
  }

  /// 仅供测试触发一次归零回收。
  @visibleForTesting
  static void cleanupForTesting() => _reclaimZeroRefEntries();

  /// 获取统计信息
  static Map<String, dynamic> get stats {
    return {
      'totalConnections': _pool.length,
      'connections': _pool.map((key, value) => MapEntry(key, {
            'refCount': value.refCount,
            'isConnected': value.service.isConnected,
            'osInfo': value.service.osInfo,
          })),
    };
  }

  /// 清理所有连接
  static Future<void> dispose() async {
    for (final entry in _pool.values) {
      entry.service.dispose();
    }
    _pool.clear();
    _lastSizes.clear();
  }

  static void _rememberSize(String key, SSHService service) {
    // 移到末尾，让淘汰顺序等于「最久没有被重新记住」。
    _lastSizes.remove(key);
    while (_lastSizes.length >= _lastSizesCap) {
      _lastSizes.remove(_lastSizes.keys.first);
    }
    _lastSizes[key] = (columns: service.ptyColumns, rows: service.ptyRows);
  }
}
