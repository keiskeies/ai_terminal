import 'dart:io';

import '../core/safety_guard.dart';
import '../models/verification_report.dart';
import '../utils/config_validators.dart';
import 'agent_logger.dart' show agentLogger;
import 'command_executor.dart';

/// 变更后验证服务 — 把“完成”变成可证明的检查项
///
/// 每项检查都返回 expected/actual/evidence；
/// 环境不支持（缺 systemctl/curl/pgrep 等）时返回 unsupported，绝不判 pass。
class VerificationService {
  Future<VerificationReport> run({
    required List<VerificationCheck> checks,
    required CommandExecutor? executor,
    required bool isLocal,
    required String hostId,
    String? taskId,
  }) async {
    final startedAt = DateTime.now();
    final items = <VerificationItemResult>[];
    for (final check in checks) {
      items.add(await _runCheck(
        check,
        executor: executor,
        isLocal: isLocal,
      ));
    }
    return VerificationReport(
      hostId: hostId,
      taskId: taskId,
      startedAt: startedAt,
      finishedAt: DateTime.now(),
      items: items,
    );
  }

  Future<VerificationItemResult> _runCheck(
    VerificationCheck check, {
    required CommandExecutor? executor,
    required bool isLocal,
  }) async {
    try {
      switch (check.type) {
        case VerificationCheckType.service:
          return await _checkService(check, executor, isLocal);
        case VerificationCheckType.port:
          return await _checkPort(check, executor, isLocal);
        case VerificationCheckType.http:
          return await _checkHttp(check, executor, isLocal);
        case VerificationCheckType.config:
          return await _checkConfig(check, executor, isLocal);
        case VerificationCheckType.log:
          return await _checkLog(check, executor, isLocal);
        case VerificationCheckType.process:
          return await _checkProcess(check, executor, isLocal);
        case VerificationCheckType.disk:
          return await _checkDisk(check, executor, isLocal);
        case VerificationCheckType.command:
          return await _checkCommand(check, executor);
      }
    } catch (e) {
      return _result(
        check,
        expected: check.expected ?? '',
        actual: '检查执行异常：$e',
        status: VerificationItemStatus.unsupported,
        evidence: '',
        reason: '检查执行异常：$e',
      );
    }
  }

  Future<VerificationItemResult> _checkService(
      VerificationCheck check, CommandExecutor? executor, bool isLocal) async {
    final name = check.target.trim();
    final expected = check.expected?.trim().isNotEmpty == true
        ? check.expected!.trim()
        : 'active';
    if (name.isEmpty) return _missingTarget(check, '服务名');
    if (isLocal && Platform.isWindows) {
      final out = await _runPowerShell(
          "(Get-Service -Name '${name.replaceAll("'", "''")}' "
          '-ErrorAction SilentlyContinue).Status');
      if (out == null) return _unsupported(check, expected, 'Get-Service 不可用');
      final actual = out.trim().toLowerCase();
      final pass = expected.toLowerCase() == 'active'
          ? actual == 'running'
          : actual == expected.toLowerCase();
      return _result(
        check,
        expected: expected,
        actual: actual.isEmpty ? '(服务不存在)' : actual,
        status: pass
            ? VerificationItemStatus.passed
            : VerificationItemStatus.failed,
        evidence: out.trim(),
      );
    }
    final exec = _executorOrNull(executor, isLocal);
    if (exec == null) return _unsupported(check, expected, '执行器未连接');
    final res = await exec.executeAndWait('systemctl is-active $name',
        timeout: const Duration(seconds: 10));
    if (!res.success && res.exitCode == 127) {
      return _unsupported(check, expected, 'systemctl 不可用');
    }
    final active = res.stdout.trim().split('\n').first.trim();
    var actual = active;
    var pass = active == expected;
    if (expected == 'active' || expected == 'inactive') {
      // is-active 在 inactive 时返回非 0，stdout 仍然给出状态
      pass = active == expected;
    }
    if (active.isEmpty) {
      actual = '(无输出)';
      pass = false;
    }
    var evidence = 'systemctl is-active $name → $active';
    if (check.expected == 'enabled' || check.expected == 'disabled') {
      final en = await exec.executeAndWait('systemctl is-enabled $name',
          timeout: const Duration(seconds: 10));
      actual = en.stdout.trim().isEmpty ? actual : en.stdout.trim();
      pass = actual == expected;
      evidence =
          'systemctl is-enabled $name → ${en.stdout.trim()}';
    }
    return _result(
      check,
      expected: expected,
      actual: actual,
      status:
          pass ? VerificationItemStatus.passed : VerificationItemStatus.failed,
      evidence: evidence,
    );
  }

  Future<VerificationItemResult> _checkPort(
      VerificationCheck check, CommandExecutor? executor, bool isLocal) async {
    final port = int.tryParse(check.target.trim());
    final expected = '监听 $port';
    if (port == null || port <= 0 || port > 65535) {
      return _missingTarget(check, '端口号');
    }
    String command;
    if (isLocal && Platform.isWindows) {
      command = "(Get-NetTCPConnection -State Listen -LocalPort $port "
          '-ErrorAction SilentlyContinue | Measure-Object).Count';
    } else {
      command = "ss -lnt 2>/dev/null | grep -E '[:.]$port[[:space:]]' "
          "|| netstat -lnt 2>/dev/null | grep -E '[:.]$port[[:space:]]'";
    }
    final exec = _executorOrNull(executor, isLocal);
    final String output;
    if (exec != null) {
      final res = await exec.executeAndWait(command,
          timeout: const Duration(seconds: 15));
      output = res.stdout.trim();
    } else if (isLocal) {
      final res = await Process.run(
        Platform.isWindows ? 'powershell' : 'sh',
        Platform.isWindows
            ? ['-NoProfile', '-NonInteractive', '-Command', command]
            : ['-c', command],
        stdoutEncoding: systemEncoding,
        stderrEncoding: systemEncoding,
      );
      output = '${res.stdout}'.trim();
    } else {
      return _unsupported(check, expected, '执行器未连接');
    }
    final pass = isLocal && Platform.isWindows
        ? (int.tryParse(output) ?? 0) > 0
        : output.isNotEmpty;
    return _result(
      check,
      expected: expected,
      actual: pass ? '已监听' : '未监听',
      status: pass ? VerificationItemStatus.passed : VerificationItemStatus.failed,
      evidence: output.isEmpty ? '(无匹配监听项)' : _truncate(output, 500),
    );
  }

  Future<VerificationItemResult> _checkHttp(
      VerificationCheck check, CommandExecutor? executor, bool isLocal) async {
    final url = check.target.trim();
    final expected =
        check.expected?.trim().isNotEmpty == true ? check.expected!.trim() : '200';
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return _missingTarget(check, 'http(s) URL');
    }
    final command =
        'curl -sS -o /dev/null -w \'%{http_code} %{time_total}\' '
        '--max-time 10 ${shellQuote(url)}';
    String output;
    int exitCode;
    final exec = _executorOrNull(executor, isLocal);
    if (exec != null) {
      final res = await exec.executeAndWait(command,
          timeout: const Duration(seconds: 20));
      output = res.stdout.trim();
      exitCode = res.exitCode;
    } else if (isLocal) {
      try {
        final res = await Process.run(
          'curl',
          ['-sS', '-o', '/dev/null', '-w', '%{http_code} %{time_total}',
            '--max-time', '10', url],
          stdoutEncoding: systemEncoding,
          stderrEncoding: systemEncoding,
        );
        output = '${res.stdout}'.trim();
        exitCode = res.exitCode;
      } on ProcessException {
        return _unsupported(check, expected, 'curl 不可用');
      }
    } else {
      return _unsupported(check, expected, '执行器未连接');
    }
    final parts = output.split(RegExp(r'\s+'));
    final statusCode = parts.isNotEmpty ? parts.first : '';
    final allowed = expected.split(',').map((e) => e.trim()).toSet();
    var pass = allowed.contains(statusCode);
    var keywordEvidence = '';
    if (pass && check.keyword != null && check.keyword!.trim().isNotEmpty) {
      final kw = check.keyword!.trim();
      final grepCmd =
          'curl -fsS --max-time 10 ${shellQuote(url)} | grep -q -F ${shellQuote(kw)}';
      final ok = exec != null
          ? (await exec.executeAndWait(grepCmd,
                  timeout: const Duration(seconds: 20)))
              .success
          : (await Process.run('sh', ['-c', grepCmd])).exitCode == 0;
      pass = ok;
      keywordEvidence = ok ? '包含关键字 "$kw"' : '未包含关键字 "$kw"';
    }
    return _result(
      check,
      expected: 'HTTP $expected${check.keyword == null ? '' : ' 且包含 ${check.keyword}'}',
      actual: 'HTTP $statusCode（${parts.length > 1 ? parts[1] : '-'}s）',
      status: pass
          ? VerificationItemStatus.passed
          : VerificationItemStatus.failed,
      evidence: _truncate(
          '$command\n$output\n$keywordEvidence\nexit $exitCode', 800),
    );
  }

  Future<VerificationItemResult> _checkConfig(
      VerificationCheck check, CommandExecutor? executor, bool isLocal) async {
    final path = check.target.trim();
    final validator = configValidatorFor(path);
    if (validator == null) {
      return _unsupported(check, '配置语法有效', '该文件没有可用的配置校验器');
    }
    final command = validator.build(path);
    final exec = _executorOrNull(executor, isLocal);
    if (exec != null) {
      final res = await exec.executeAndWait(command,
          timeout: const Duration(seconds: 60));
      if (!res.success && res.exitCode == 127) {
        return _unsupported(check, '配置语法有效', '${validator.binary} 不可用');
      }
      return _result(
        check,
        expected: '配置语法有效',
        actual: res.success ? '通过' : '失败',
        status: res.success
            ? VerificationItemStatus.passed
            : VerificationItemStatus.failed,
        evidence: _truncate('$command\n${res.stdout}', 800),
      );
    }
    try {
      final res = await Process.run(
        validator.binary,
        validator.argsFor(path),
        stdoutEncoding: systemEncoding,
        stderrEncoding: systemEncoding,
      );
      return _result(
        check,
        expected: '配置语法有效',
        actual: res.exitCode == 0 ? '通过' : '失败',
        status: res.exitCode == 0
            ? VerificationItemStatus.passed
            : VerificationItemStatus.failed,
        evidence: _truncate('$command\n${res.stdout}\n${res.stderr}', 800),
      );
    } on ProcessException {
      return _unsupported(check, '配置语法有效', '${validator.binary} 不可用');
    }
  }

  Future<VerificationItemResult> _checkLog(
      VerificationCheck check, CommandExecutor? executor, bool isLocal) async {
    final target = check.target.trim();
    if (target.isEmpty) return _missingTarget(check, '服务名或日志路径');
    final command = target.contains('/')
        ? 'tail -n 50 ${shellQuote(target)} 2>/dev/null'
        : 'journalctl -u $target -n 50 --no-pager -p err 2>/dev/null';
    final exec = _executorOrNull(executor, isLocal);
    String output;
    int exitCode;
    if (exec != null) {
      final res = await exec.executeAndWait(command,
          timeout: const Duration(seconds: 30));
      output = res.stdout.trim();
      exitCode = res.exitCode;
    } else if (isLocal) {
      final res = await Process.run(
        Platform.isWindows ? 'powershell' : 'sh',
        Platform.isWindows
            ? ['-NoProfile', '-NonInteractive', '-Command', command]
            : ['-c', command],
        stdoutEncoding: systemEncoding,
        stderrEncoding: systemEncoding,
      );
      output = '${res.stdout}'.trim();
      exitCode = res.exitCode;
    } else {
      return _unsupported(check, '日志无错误', '执行器未连接');
    }
    if (exitCode == 127) {
      return _unsupported(check, '日志无错误', 'journalctl/tail 不可用');
    }
    if (output.isEmpty ||
        output.contains('No entries') ||
        output.contains('no entries')) {
      return _result(
        check,
        expected: '日志无错误',
        actual: '无错误记录',
        status: VerificationItemStatus.passed,
        evidence: _truncate('$command\n$output', 800),
      );
    }
    final keywords = (check.keyword?.trim().isNotEmpty == true
            ? check.keyword!
            : 'error,failed,exception,panic,crit')
        .split(',')
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toList();
    final lower = output.toLowerCase();
    final hits =
        keywords.where((k) => lower.contains(k)).toList(growable: false);
    return _result(
      check,
      expected: '日志无错误（关键字: ${keywords.join('/')}）',
      actual: hits.isEmpty ? '未发现错误关键字' : '发现 ${hits.join(', ')}',
      status: hits.isEmpty
          ? VerificationItemStatus.passed
          : VerificationItemStatus.failed,
      evidence: _truncate(output, 800),
    );
  }

  Future<VerificationItemResult> _checkProcess(
      VerificationCheck check, CommandExecutor? executor, bool isLocal) async {
    final name = check.target.trim();
    final minCount = check.minCount ?? 1;
    if (name.isEmpty) return _missingTarget(check, '进程名');
    final command = isLocal && Platform.isWindows
        ? "(Get-Process -Name '${name.replaceAll("'", "''")}' "
            '-ErrorAction SilentlyContinue | Measure-Object).Count'
        : 'pgrep -cf ${shellQuote(name)} 2>/dev/null || '
            'ps -ef | grep -v grep | grep -c -F ${shellQuote(name)}';
    String output;
    final exec = _executorOrNull(executor, isLocal);
    if (exec != null) {
      output = (await exec.executeAndWait(command,
              timeout: const Duration(seconds: 15)))
          .stdout
          .trim();
    } else if (isLocal) {
      final res = await Process.run(
        Platform.isWindows ? 'powershell' : 'sh',
        Platform.isWindows
            ? ['-NoProfile', '-NonInteractive', '-Command', command]
            : ['-c', command],
        stdoutEncoding: systemEncoding,
        stderrEncoding: systemEncoding,
      );
      output = '${res.stdout}'.trim();
    } else {
      return _unsupported(check, '进程数 ≥ $minCount', '执行器未连接');
    }
    final count = int.tryParse(output.split('\n').last.trim()) ?? 0;
    return _result(
      check,
      expected: '进程数 ≥ $minCount',
      actual: '进程数 $count',
      status: count >= minCount
          ? VerificationItemStatus.passed
          : VerificationItemStatus.failed,
      evidence: _truncate('$command\n$output', 500),
    );
  }

  Future<VerificationItemResult> _checkDisk(
      VerificationCheck check, CommandExecutor? executor, bool isLocal) async {
    final path = check.target.trim().isEmpty ? '/' : check.target.trim();
    final threshold = check.threshold ?? 90;
    final command = isLocal && Platform.isWindows
        ? '(Get-PSDrive -PSProvider FileSystem | '
            'Select-Object Name,@{n="Used";e={[math]::Round((\$_.Used/(\$_.Used+\$_.Free))*100,1)}} '
            '| Format-Table -HideTableHeaders | Out-String)'
        : "df -P ${shellQuote(path)} | tail -1 | awk '{print \$5}'";
    String output;
    final exec = _executorOrNull(executor, isLocal);
    if (exec != null) {
      output = (await exec.executeAndWait(command,
              timeout: const Duration(seconds: 15)))
          .stdout
          .trim();
    } else if (isLocal) {
      final res = await Process.run(
        Platform.isWindows ? 'powershell' : 'sh',
        Platform.isWindows
            ? ['-NoProfile', '-NonInteractive', '-Command', command]
            : ['-c', command],
        stdoutEncoding: systemEncoding,
        stderrEncoding: systemEncoding,
      );
      output = '${res.stdout}'.trim();
    } else {
      return _unsupported(check, '磁盘使用率 ≤ $threshold%', '执行器未连接');
    }
    final pctMatch = RegExp(r'(\d+(?:[.,]\d+)?)\s*%').firstMatch(output);
    final pct = pctMatch == null
        ? double.tryParse(output.replaceAll('%', '').split('\n').last.trim())
        : double.tryParse(pctMatch.group(1)!.replaceAll(',', '.'));
    if (pct == null) {
      return _unsupported(check, '磁盘使用率 ≤ $threshold%', '无法解析 df 输出');
    }
    return _result(
      check,
      expected: '磁盘使用率 ≤ $threshold%',
      actual: '使用率 ${pct.toStringAsFixed(1)}%',
      status: pct <= threshold
          ? VerificationItemStatus.passed
          : VerificationItemStatus.failed,
      evidence: _truncate('$command\n$output', 500),
    );
  }

  Future<VerificationItemResult> _checkCommand(
      VerificationCheck check, CommandExecutor? executor) async {
    final command = check.target.trim();
    if (command.isEmpty) return _missingTarget(check, '只读检查命令');
    if (SafetyGuard.check(command) != SafetyLevel.safe) {
      return _unsupported(check, '命令成功', 'verify 只允许只读命令');
    }
    if (executor == null || !executor.isConnected) {
      return _unsupported(check, '命令成功', '执行器未连接');
    }
    final res =
        await executor.executeAndWait(command, timeout: const Duration(seconds: 60));
    return _result(
      check,
      expected: '命令成功（退出码 0）',
      actual: '退出码 ${res.exitCode}',
      status: res.success
          ? VerificationItemStatus.passed
          : VerificationItemStatus.failed,
      evidence: _truncate(res.stdout, 800),
    );
  }

  // ═══════════════════════════════════════════════════════
  // 辅助
  // ═══════════════════════════════════════════════════════

  /// 本机会话若给了执行器就用执行器（保证与真实执行同一环境），
  /// 没给则返回 null 由调用方走 dart:io Process。
  CommandExecutor? _executorOrNull(CommandExecutor? executor, bool isLocal) {
    if (executor != null && executor.isConnected) return executor;
    return null;
  }

  Future<String?> _runPowerShell(String command) async {
    try {
      final res = await Process.run(
        'powershell',
        ['-NoProfile', '-NonInteractive', '-Command', command],
        stdoutEncoding: systemEncoding,
        stderrEncoding: systemEncoding,
      );
      if (res.exitCode != 0) return null;
      return '${res.stdout}';
    } on ProcessException {
      agentLogger.debug('Verify', 'PowerShell 不可用');
      return null;
    }
  }

  VerificationItemResult _result(
    VerificationCheck check, {
    required String expected,
    required String actual,
    required VerificationItemStatus status,
    String evidence = '',
    String? reason,
  }) {
    return VerificationItemResult(
      type: check.type,
      target: check.target,
      expected: expected,
      actual: actual,
      status: status,
      evidence: evidence,
      unsupportedReason: reason,
    );
  }

  VerificationItemResult _unsupported(
      VerificationCheck check, String expected, String reason) {
    return _result(
      check,
      expected: expected,
      actual: '不支持/无法验证',
      status: VerificationItemStatus.unsupported,
      reason: reason,
    );
  }

  VerificationItemResult _missingTarget(VerificationCheck check, String what) {
    return _result(
      check,
      expected: what,
      actual: '参数缺失',
      status: VerificationItemStatus.unsupported,
      reason: '缺少 $what 参数',
    );
  }

  static String _truncate(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}\n… 已截断';
}
