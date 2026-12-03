import 'dart:convert';

/// 主机上的服务状态
class HostServiceEntry {
  final String name;
  final bool active;
  final bool enabled;

  const HostServiceEntry({
    required this.name,
    this.active = false,
    this.enabled = false,
  });

  Map<String, dynamic> toJson() =>
      {'name': name, 'active': active, 'enabled': enabled};

  factory HostServiceEntry.fromJson(Map<String, dynamic> json) =>
      HostServiceEntry(
        name: json['name'] as String? ?? '',
        active: json['active'] == true,
        enabled: json['enabled'] == true,
      );
}

/// 证书摘要（只存路径、主题与到期时间，不读私钥）
class HostCertEntry {
  final String path;
  final String subject;
  final DateTime? expiresAt;

  const HostCertEntry({
    required this.path,
    this.subject = '',
    this.expiresAt,
  });

  int? get daysLeft {
    final exp = expiresAt;
    if (exp == null) return null;
    return exp.difference(DateTime.now()).inDays;
  }

  Map<String, dynamic> toJson() => {
        'path': path,
        'subject': subject,
        'expiresAt': expiresAt?.toIso8601String(),
      };

  factory HostCertEntry.fromJson(Map<String, dynamic> json) => HostCertEntry(
        path: json['path'] as String? ?? '',
        subject: json['subject'] as String? ?? '',
        expiresAt: DateTime.tryParse(json['expiresAt'] as String? ?? ''),
      );
}

/// 已安装包摘要（限条数）
class HostPackageEntry {
  final String name;
  final String version;

  const HostPackageEntry({required this.name, required this.version});

  Map<String, dynamic> toJson() => {'name': name, 'version': version};

  factory HostPackageEntry.fromJson(Map<String, dynamic> json) =>
      HostPackageEntry(
        name: json['name'] as String? ?? '',
        version: json['version'] as String? ?? '',
      );
}

/// 持久化主机画像
///
/// 只存结构化摘要与关键行，不存全量 systemctl 输出、环境变量值或密钥。
class HostProfile {
  final String hostId;
  final DateTime collectedAt;
  final String os;
  final String kernel;
  final String initSystem;
  final String packageManager;
  final String shell;
  final String hostname;
  final String timezone;
  final List<HostServiceEntry> services;
  final List<int> ports;
  final List<String> cronEntries;
  final List<String> timers;
  final List<HostCertEntry> certificates;
  final List<HostPackageEntry> packages;
  final String baselineHash;

  const HostProfile({
    required this.hostId,
    required this.collectedAt,
    this.os = '',
    this.kernel = '',
    this.initSystem = '',
    this.packageManager = '',
    this.shell = '',
    this.hostname = '',
    this.timezone = '',
    this.services = const [],
    this.ports = const [],
    this.cronEntries = const [],
    this.timers = const [],
    this.certificates = const [],
    this.packages = const [],
    this.baselineHash = '',
  });

  bool isStale({Duration ttl = const Duration(hours: 24)}) =>
      DateTime.now().difference(collectedAt) > ttl;

  /// 计算基线指纹：只覆盖会影响运维判断的字段
  static String computeBaselineHash({
    required List<HostServiceEntry> services,
    required List<int> ports,
    required List<String> cronEntries,
    required List<String> timers,
    required List<HostCertEntry> certificates,
    required List<HostPackageEntry> packages,
  }) {
    final canonical = jsonEncode({
      'services': services
          .map((s) => '${s.name}:${s.active}:${s.enabled}')
          .toList()
        ..sort(),
      'ports': ports.toList()..sort(),
      'cron': cronEntries.toList()..sort(),
      'timers': timers.toList()..sort(),
      'certs': certificates
          .map((c) => '${c.path}:${c.expiresAt?.toIso8601String() ?? ''}')
          .toList()
        ..sort(),
      'packages': packages.map((p) => '${p.name}@${p.version}').toList()
        ..sort(),
    });
    // 简单稳定哈希即可（FNV-1a 64 位），不引入额外依赖
    var hash = 0xcbf29ce484222325;
    for (final code in canonical.codeUnits) {
      hash ^= code;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash.toRadixString(16);
  }

  HostProfile withBaselineHash(String hash) => HostProfile(
        hostId: hostId,
        collectedAt: collectedAt,
        os: os,
        kernel: kernel,
        initSystem: initSystem,
        packageManager: packageManager,
        shell: shell,
        hostname: hostname,
        timezone: timezone,
        services: services,
        ports: ports,
        cronEntries: cronEntries,
        timers: timers,
        certificates: certificates,
        packages: packages,
        baselineHash: hash,
      );

  Map<String, dynamic> toJson() => {
        'hostId': hostId,
        'collectedAt': collectedAt.toIso8601String(),
        'os': os,
        'kernel': kernel,
        'initSystem': initSystem,
        'packageManager': packageManager,
        'shell': shell,
        'hostname': hostname,
        'timezone': timezone,
        'services': services.map((e) => e.toJson()).toList(growable: false),
        'ports': ports,
        'cronEntries': cronEntries,
        'timers': timers,
        'certificates':
            certificates.map((e) => e.toJson()).toList(growable: false),
        'packages': packages.map((e) => e.toJson()).toList(growable: false),
        'baselineHash': baselineHash,
      };

  factory HostProfile.fromJson(Map<String, dynamic> json) {
    return HostProfile(
      hostId: json['hostId'] as String? ?? '',
      collectedAt:
          DateTime.tryParse(json['collectedAt'] as String? ?? '') ??
              DateTime.now(),
      os: json['os'] as String? ?? '',
      kernel: json['kernel'] as String? ?? '',
      initSystem: json['initSystem'] as String? ?? '',
      packageManager: json['packageManager'] as String? ?? '',
      shell: json['shell'] as String? ?? '',
      hostname: json['hostname'] as String? ?? '',
      timezone: json['timezone'] as String? ?? '',
      services: _list(json['services'], HostServiceEntry.fromJson),
      ports: (json['ports'] as List?)
              ?.whereType<num>()
              .map((e) => e.toInt())
              .toList(growable: false) ??
          const [],
      cronEntries: _strings(json['cronEntries']),
      timers: _strings(json['timers']),
      certificates: _list(json['certificates'], HostCertEntry.fromJson),
      packages: _list(json['packages'], HostPackageEntry.fromJson),
      baselineHash: json['baselineHash'] as String? ?? '',
    );
  }

  /// 提示词摘要（≤1500 字符），不含完整列表
  String buildPromptSummary() {
    final buf = StringBuffer();
    buf.writeln('【主机画像】采集于 ${_relative(collectedAt)}');
    final osLine = [
      if (os.isNotEmpty) 'OS: $os',
      if (kernel.isNotEmpty) '内核: $kernel',
      if (initSystem.isNotEmpty) 'init: $initSystem',
      if (packageManager.isNotEmpty) '包管理器: $packageManager',
      if (hostname.isNotEmpty) '主机名: $hostname',
      if (timezone.isNotEmpty) '时区: $timezone',
    ].join(' | ');
    if (osLine.isNotEmpty) buf.writeln(osLine);
    final running = services.where((s) => s.active).map((s) => s.name).toList();
    if (running.isNotEmpty) {
      buf.writeln('运行服务(${running.length}): '
          '${running.take(10).join(', ')}${running.length > 10 ? ' …' : ''}');
    }
    if (ports.isNotEmpty) {
      final sorted = ports.toList()..sort();
      buf.writeln('监听端口(${sorted.length}): '
          '${sorted.take(20).join(', ')}${sorted.length > 20 ? ' …' : ''}');
    }
    if (cronEntries.isNotEmpty) {
      buf.writeln('Cron(${cronEntries.length}): '
          '${cronEntries.take(3).join(' ; ')}${cronEntries.length > 3 ? ' …' : ''}');
    }
    if (timers.isNotEmpty) {
      buf.writeln('Systemd timers(${timers.length}): '
          '${timers.take(4).join(', ')}${timers.length > 4 ? ' …' : ''}');
    }
    final certs = certificates.where((c) => c.daysLeft != null).toList();
    if (certs.isNotEmpty) {
      final soon = certs.where((c) => c.daysLeft! <= 30).toList();
      if (soon.isNotEmpty) {
        buf.writeln('即将到期证书: '
            '${soon.map((c) => '${c.path}(${c.daysLeft}天)').take(3).join(', ')}');
      }
    }
    var text = buf.toString().trim();
    if (text.length > 1500) {
      text = '${text.substring(0, 1500)}\n… 画像已截断，可用 host_profile 查看完整内容';
    }
    return text;
  }

  static String _relative(DateTime time) {
    final diff = DateTime.now().difference(time);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
    if (diff.inDays < 1) return '${diff.inHours} 小时前';
    return '${diff.inDays} 天前';
  }

  static List<T> _list<T>(
      Object? raw, T Function(Map<String, dynamic>) fromJson) {
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  static List<String> _strings(Object? raw) {
    if (raw is! List) return const [];
    return raw.whereType<String>().toList(growable: false);
  }
}

/// 画像基线差异
class HostDiff {
  final DateTime? fromCollectedAt;
  final DateTime toCollectedAt;
  final List<String> addedServices;
  final List<String> removedServices;
  final List<String> changedServices;
  final List<int> addedPorts;
  final List<int> removedPorts;
  final List<String> addedCron;
  final List<String> removedCron;
  final List<String> addedTimers;
  final List<String> removedTimers;
  final List<String> changedCertificates;
  final List<String> changedPackages;

  const HostDiff({
    required this.fromCollectedAt,
    required this.toCollectedAt,
    this.addedServices = const [],
    this.removedServices = const [],
    this.changedServices = const [],
    this.addedPorts = const [],
    this.removedPorts = const [],
    this.addedCron = const [],
    this.removedCron = const [],
    this.addedTimers = const [],
    this.removedTimers = const [],
    this.changedCertificates = const [],
    this.changedPackages = const [],
  });

  bool get isEmpty =>
      addedServices.isEmpty &&
      removedServices.isEmpty &&
      changedServices.isEmpty &&
      addedPorts.isEmpty &&
      removedPorts.isEmpty &&
      addedCron.isEmpty &&
      removedCron.isEmpty &&
      addedTimers.isEmpty &&
      removedTimers.isEmpty &&
      changedCertificates.isEmpty &&
      changedPackages.isEmpty;

  List<String> toLines() {
    final lines = <String>[];
    if (addedServices.isNotEmpty) lines.add('新增服务: ${addedServices.join(', ')}');
    if (removedServices.isNotEmpty) {
      lines.add('消失服务: ${removedServices.join(', ')}');
    }
    if (changedServices.isNotEmpty) {
      lines.add('状态变化服务: ${changedServices.join(', ')}');
    }
    if (addedPorts.isNotEmpty) {
      lines.add('新增监听端口: ${(addedPorts.toList()..sort()).join(', ')}');
    }
    if (removedPorts.isNotEmpty) {
      lines.add('消失监听端口: ${(removedPorts.toList()..sort()).join(', ')}');
    }
    if (addedCron.isNotEmpty) lines.add('新增 Cron: ${addedCron.join(' ; ')}');
    if (removedCron.isNotEmpty) lines.add('移除 Cron: ${removedCron.join(' ; ')}');
    if (addedTimers.isNotEmpty) lines.add('新增 Timer: ${addedTimers.join(', ')}');
    if (removedTimers.isNotEmpty) {
      lines.add('移除 Timer: ${removedTimers.join(', ')}');
    }
    if (changedCertificates.isNotEmpty) {
      lines.add('证书变化: ${changedCertificates.join(', ')}');
    }
    if (changedPackages.isNotEmpty) {
      lines.add('包版本变化: ${changedPackages.join(', ')}');
    }
    return lines;
  }

  Map<String, dynamic> toJson() => {
        'fromCollectedAt': fromCollectedAt?.toIso8601String(),
        'toCollectedAt': toCollectedAt.toIso8601String(),
        'addedServices': addedServices,
        'removedServices': removedServices,
        'changedServices': changedServices,
        'addedPorts': addedPorts,
        'removedPorts': removedPorts,
        'addedCron': addedCron,
        'removedCron': removedCron,
        'addedTimers': addedTimers,
        'removedTimers': removedTimers,
        'changedCertificates': changedCertificates,
        'changedPackages': changedPackages,
      };
}
