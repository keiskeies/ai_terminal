import 'dart:io';

import '../models/host_profile.dart';
import 'agent_logger.dart' show agentLogger;
import 'command_executor.dart';
import 'daos.dart';

/// 主机画像服务 — 采集 / 持久化 / 基线 diff
///
/// 设计约束：
/// - 采集只在工具调用链内串行执行，绝不在任务运行中后台并发打同一个 PTY/SSH；
/// - 逐项容错：命令不存在/超时只让该字段为空，不抛异常；
/// - 只采集服务/端口/计划任务/证书路径/包名版本，不采集环境变量值与密钥。
class HostProfileService {
  HostProfileService({this.ttl = const Duration(hours: 24)});

  final Duration ttl;

  Future<HostProfile?> cached(String hostId) => HostProfilesDao.get(hostId);

  /// 取缓存；过期或强制时重新采集
  Future<HostProfile?> getOrCollect({
    required String hostId,
    required CommandExecutor? executor,
    required bool isLocal,
    bool force = false,
  }) async {
    final cachedProfile = await HostProfilesDao.get(hostId);
    if (!force && cachedProfile != null && !cachedProfile.isStale(ttl: ttl)) {
      return cachedProfile;
    }
    return collect(hostId: hostId, executor: executor, isLocal: isLocal);
  }

  /// 采集并持久化画像；已存在的画像会滚动为上一版基线
  Future<HostProfile?> collect({
    required String hostId,
    required CommandExecutor? executor,
    required bool isLocal,
  }) async {
    final win = isLocal && Platform.isWindows;
    try {
      final os = win
          ? await _run(executor,
              r'(Get-CimInstance Win32_OperatingSystem).Caption')
          : await _run(executor,
              r'. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || uname -s');
      final kernel = win
          ? await _run(executor,
              r'[System.Environment]::OSVersion.VersionString')
          : await _run(executor, 'uname -r');
      final initSystem = win
          ? 'windows'
          : await _run(executor, 'ps -p 1 -o comm= 2>/dev/null');
      final String packageManager;
      if (win) {
        final winget = await _run(executor,
            r'if (Get-Command winget -ErrorAction SilentlyContinue) { "winget" }');
        packageManager = (winget ?? '').trim();
      } else {
        packageManager = (await _run(executor,
                r'for c in apt-get dnf yum apk pacman zypper; do command -v $c >/dev/null 2>&1 && echo $c && break; done')) ??
            '';
      }
      final shell = win
          ? await _run(executor, r'$env:ComSpec')
          : await _run(executor, r'echo $SHELL');
      final hostname = win
          ? await _run(executor, r'$env:COMPUTERNAME')
          : await _run(executor, 'hostname');
      final timezone = win
          ? await _run(executor, '(Get-TimeZone).Id')
          : await _run(
              executor,
              'timedatectl show -p Timezone --value 2>/dev/null '
                  '|| cat /etc/timezone 2>/dev/null || date +%Z');

      final services =
          win ? await _windowsServices(executor) : await _posixServices(executor);
      final ports =
          win ? await _windowsPorts(executor) : await _posixPorts(executor);
      final cron = win
          ? await _lines(
              await _run(executor,
                  'Get-ScheduledTask | Select-Object -First 30 -ExpandProperty TaskName'),
              30,
            )
          : await _lines(
              await _run(executor,
                  "crontab -l 2>/dev/null | grep -v '^#' | head -30"),
              30,
            );
      final timers = win
          ? const <String>[]
          : await _lines(
              await _run(executor,
                  "systemctl list-timers --no-pager --no-legend 2>/dev/null | awk '{print \$NF}' | head -30"),
              30,
            );
      final certificates = win ? const <HostCertEntry>[] : await _certs(executor);
      final packages = win ? const <HostPackageEntry>[] : await _packages(executor);

      final base = HostProfile(
        hostId: hostId,
        collectedAt: DateTime.now(),
        os: os?.trim() ?? '',
        kernel: kernel?.trim() ?? '',
        initSystem: initSystem?.trim() ?? '',
        packageManager: packageManager.trim(),
        shell: shell?.trim() ?? '',
        hostname: hostname?.trim() ?? '',
        timezone: timezone?.trim() ?? '',
        services: services,
        ports: ports,
        cronEntries: cron,
        timers: timers,
        certificates: certificates,
        packages: packages,
      );
      final profile = base.withBaselineHash(HostProfile.computeBaselineHash(
        services: base.services,
        ports: base.ports,
        cronEntries: base.cronEntries,
        timers: base.timers,
        certificates: base.certificates,
        packages: base.packages,
      ));
      await HostProfilesDao.upsert(profile);
      agentLogger.info('HostProfile',
          '画像采集完成: $hostId (服务 ${profile.services.length}, 端口 ${profile.ports.length})');
      return profile;
    } catch (e) {
      agentLogger.warn('HostProfile', '画像采集失败(降级): $hostId, $e');
      return await HostProfilesDao.get(hostId);
    }
  }

  /// 当前画像 vs 上一版基线
  Future<HostDiff?> diff(String hostId) async {
    final current = await HostProfilesDao.get(hostId);
    if (current == null) return null;
    final previous = await HostProfilesDao.getPrevious(hostId);
    if (previous == null) {
      return HostDiff(
        fromCollectedAt: null,
        toCollectedAt: current.collectedAt,
      );
    }
    return buildDiff(previous, current);
  }

  /// 纯函数 diff（单测直接覆盖）
  static HostDiff buildDiff(HostProfile previous, HostProfile current) {
    final prevServices = {for (final s in previous.services) s.name: s};
    final currServices = {for (final s in current.services) s.name: s};
    final addedServices = currServices.keys
        .where((k) => !prevServices.containsKey(k))
        .toList(growable: false);
    final removedServices = prevServices.keys
        .where((k) => !currServices.containsKey(k))
        .toList(growable: false);
    final changedServices = currServices.keys
        .where((k) =>
            prevServices.containsKey(k) &&
            (prevServices[k]!.active != currServices[k]!.active ||
                prevServices[k]!.enabled != currServices[k]!.enabled))
        .toList(growable: false);

    final prevPorts = previous.ports.toSet();
    final currPorts = current.ports.toSet();
    final addedPorts =
        currPorts.difference(prevPorts).toList(growable: false);
    final removedPorts =
        prevPorts.difference(currPorts).toList(growable: false);

    final prevCron = previous.cronEntries.toSet();
    final currCron = current.cronEntries.toSet();
    final addedCron = currCron.difference(prevCron).toList(growable: false);
    final removedCron = prevCron.difference(currCron).toList(growable: false);

    final prevTimers = previous.timers.toSet();
    final currTimers = current.timers.toSet();
    final addedTimers =
        currTimers.difference(prevTimers).toList(growable: false);
    final removedTimers =
        prevTimers.difference(currTimers).toList(growable: false);

    final prevCerts = {for (final c in previous.certificates) c.path: c};
    final changedCertificates = <String>[];
    for (final cert in current.certificates) {
      final old = prevCerts[cert.path];
      if (old == null) {
        changedCertificates.add('${cert.path}（新增）');
      } else if (old.expiresAt != cert.expiresAt) {
        changedCertificates.add('${cert.path}（到期时间变化）');
      }
    }
    for (final old in previous.certificates) {
      if (!current.certificates.any((c) => c.path == old.path)) {
        changedCertificates.add('${old.path}（移除）');
      }
    }

    final prevPkgs = {for (final p in previous.packages) p.name: p.version};
    final changedPackages = <String>[];
    for (final pkg in current.packages) {
      final oldVersion = prevPkgs[pkg.name];
      if (oldVersion != null && oldVersion != pkg.version) {
        changedPackages.add('${pkg.name} $oldVersion → ${pkg.version}');
      }
    }

    return HostDiff(
      fromCollectedAt: previous.collectedAt,
      toCollectedAt: current.collectedAt,
      addedServices: addedServices,
      removedServices: removedServices,
      changedServices: changedServices,
      addedPorts: addedPorts,
      removedPorts: removedPorts,
      addedCron: addedCron,
      removedCron: removedCron,
      addedTimers: addedTimers,
      removedTimers: removedTimers,
      changedCertificates: changedCertificates,
      changedPackages: changedPackages,
    );
  }

  // ═══════════════════════════════════════════════════════
  // 采集辅助
  // ═══════════════════════════════════════════════════════

  Future<List<HostServiceEntry>> _posixServices(
      CommandExecutor? executor) async {
    final runningRaw = await _run(
        executor,
        "systemctl list-units --type=service --state=running --no-pager --no-legend 2>/dev/null "
        "| awk '{print \$1}' | head -50");
    final enabledRaw = await _run(
        executor,
        "systemctl list-unit-files --type=service --state=enabled --no-pager --no-legend 2>/dev/null "
        "| awk '{print \$1}' | sed 's/\.service\$//' | head -50");
    if ((runningRaw ?? '').trim().isEmpty && (enabledRaw ?? '').trim().isEmpty) {
      return const [];
    }
    final running = _lines(runningRaw, 50)
        .map((e) => e.replaceAll(RegExp(r'\.service$'), ''))
        .toSet();
    final enabled = _lines(enabledRaw, 50).toSet();
    final names = {...running, ...enabled}.toList()..sort();
    return names
        .take(60)
        .map((n) => HostServiceEntry(
              name: n,
              active: running.contains(n),
              enabled: enabled.contains(n),
            ))
        .toList(growable: false);
  }

  Future<List<int>> _posixPorts(CommandExecutor? executor) async {
    final raw = await _run(
        executor,
        "ss -lnt 2>/dev/null | awk 'NR>1 {print \$4}' | sed 's/.*://' "
        "| sort -n | uniq | head -100");
    var text = (raw ?? '').trim();
    if (text.isEmpty) {
      final fallback = await _run(
          executor,
          "netstat -lnt 2>/dev/null | grep LISTEN | awk '{print \$4}' "
          "| sed 's/.*://' | sort -n | uniq | head -100");
      text = (fallback ?? '').trim();
    }
    final ports = <int>{};
    for (final line in text.split('\n')) {
      final port = int.tryParse(line.trim());
      if (port != null && port > 0 && port <= 65535) ports.add(port);
    }
    final sorted = ports.toList()..sort();
    return sorted;
  }

  Future<List<HostServiceEntry>> _windowsServices(
      CommandExecutor? executor) async {
    final runningRaw = await _run(
        executor,
        "Get-Service | Where-Object {\$_.Status -eq 'Running'} "
        '| Select-Object -First 60 -ExpandProperty Name');
    final allRaw = await _run(executor,
        'Get-Service | Select-Object -First 60 -ExpandProperty Name');
    final running = _lines(runningRaw, 60).map((e) => e.trim()).toSet();
    final all = _lines(allRaw, 60).map((e) => e.trim()).toSet();
    return all
        .map((n) => HostServiceEntry(name: n, active: running.contains(n)))
        .toList(growable: false);
  }

  Future<List<int>> _windowsPorts(CommandExecutor? executor) async {
    final raw = await _run(
        executor,
        'Get-NetTCPConnection -State Listen '
        '| Select-Object -ExpandProperty LocalPort | Sort-Object -Unique');
    final ports = <int>{};
    for (final line in _lines(raw, 200)) {
      final port = int.tryParse(line.trim());
      if (port != null && port > 0 && port <= 65535) ports.add(port);
    }
    final sorted = ports.toList()..sort();
    return sorted;
  }

  Future<List<HostCertEntry>> _certs(CommandExecutor? executor) async {
    final raw = await _run(
        executor,
        'for f in /etc/letsencrypt/live/*/cert.pem /etc/nginx/ssl/*.pem /etc/ssl/certs/*.pem; do '
        '[ -f "\$f" ] || continue; '
        'end=\$(openssl x509 -in "\$f" -noout -enddate 2>/dev/null | cut -d= -f2); '
        '[ -z "\$end" ] && continue; '
        'ts=\$(date -d "\$end" +%s 2>/dev/null); '
        '[ -z "\$ts" ] && continue; echo "\$f|\$ts"; done | head -10',
        timeout: const Duration(seconds: 30));
    final result = <HostCertEntry>[];
    for (final line in _lines(raw, 10)) {
      final parts = line.split('|');
      if (parts.length != 2) continue;
      final epoch = int.tryParse(parts[1].trim());
      if (epoch == null) continue;
      result.add(HostCertEntry(
        path: parts[0].trim(),
        expiresAt: DateTime.fromMillisecondsSinceEpoch(epoch * 1000),
      ));
    }
    return result;
  }

  Future<List<HostPackageEntry>> _packages(CommandExecutor? executor) async {
    var raw = await _run(
        executor,
        r"dpkg-query -W -f='${Package} ${Version}\n' 2>/dev/null | head -100",
        timeout: const Duration(seconds: 30));
    if ((raw ?? '').trim().isEmpty) {
      raw = await _run(
          executor,
          r"rpm -qa --qf '%{NAME} %{VERSION}\n' 2>/dev/null | head -100",
          timeout: const Duration(seconds: 30));
    }
    final packages = <HostPackageEntry>[];
    for (final line in _lines(raw, 100)) {
      final idx = line.indexOf(' ');
      if (idx <= 0) continue;
      packages.add(HostPackageEntry(
        name: line.substring(0, idx).trim(),
        version: line.substring(idx + 1).trim(),
      ));
    }
    return packages;
  }

  Future<String?> _run(CommandExecutor? executor, String command,
      {Duration timeout = const Duration(seconds: 20)}) async {
    if (executor == null || !executor.isConnected) return null;
    try {
      final res = await executor.executeAndWait(command, timeout: timeout);
      return res.stdout;
    } catch (e) {
      return null;
    }
  }

  static List<String> _lines(String? text, int limit) {
    if (text == null || text.trim().isEmpty) return const [];
    return text
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .take(limit)
        .toList(growable: false);
  }
}
