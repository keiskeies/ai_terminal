/// 配置校验器注册表（只读）
///
/// 变更计划（WP1 dry-run）与验证门（WP4 config 检查）共用同一份映射，
/// 避免两边对“什么文件用什么命令校验”产生分歧。
class ConfigValidator {
  final String binary;
  final List<String> args;

  const ConfigValidator(this.binary, this.args);

  /// 拼出可直接执行的 shell 命令
  String build(String file) {
    final parts = args.map(shellQuote).join(' ');
    return '${shellQuote(binary)} $parts ${shellQuote(file)}';
  }

  /// 本机 Process.run 使用的参数列表
  List<String> argsFor(String file) => [...args, file];
}

/// 按文件路径识别可用的配置校验器；无匹配返回 null
ConfigValidator? configValidatorFor(String path) {
  final lower = path.toLowerCase();
  if (lower.contains('nginx') && lower.endsWith('.conf')) {
    return const ConfigValidator('nginx', ['-t', '-c']);
  }
  if (lower.contains('apache') || lower.contains('httpd')) {
    return const ConfigValidator('apachectl', ['-t', '-f']);
  }
  if (lower.endsWith('sshd_config')) {
    return const ConfigValidator('sshd', ['-t', '-f']);
  }
  if (lower.contains('sudoers')) {
    return const ConfigValidator('visudo', ['-c', '-f']);
  }
  if (lower.endsWith('.service')) {
    return const ConfigValidator('systemd-analyze', ['verify']);
  }
  if (lower.endsWith('.sh')) {
    return const ConfigValidator('bash', ['-n']);
  }
  if (lower.endsWith('.json')) {
    return const ConfigValidator('python3', ['-m', 'json.tool']);
  }
  return null;
}

/// 包管理器只读预演命令；无法识别返回 null
///
/// - apt: `apt-get -s install ...`（模拟，不安装）
/// - dnf/yum: `dnf --assumeno install ...`（回答 no，不安装）
/// - apk: `apk add --simulate ...`
String? packageDryRunCommand(String command) {
  final cmd = command.trim();
  final sudo = cmd.startsWith('sudo ') ? 'sudo ' : '';
  final body = sudo.isEmpty ? cmd : cmd.substring(5).trim();
  if (RegExp(r'^apt(-get)?\s+install\b').hasMatch(body)) {
    return '$sudo${body.replaceFirst(RegExp(r'^apt(-get)?'), r'apt-get -s')}';
  }
  if (RegExp(r'^(dnf|yum)\s+install\b').hasMatch(body)) {
    return '$sudo${body.replaceFirst(RegExp(r'^(dnf|yum)'), r'dnf --assumeno')}';
  }
  if (RegExp(r'^apk\s+add\b').hasMatch(body)) {
    return '${sudo}apk add --simulate ${body.substring(7).trim()}';
  }
  return null;
}

String shellQuote(String s) => "'${s.replaceAll("'", "'\"'\"'")}'";
