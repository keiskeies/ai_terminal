import 'safety_guard.dart';

/// 命令的结构化语义。
///
/// 为什么需要这一层：安全等级、是否需要快照、变更类型、可逆性判定这四件事
/// 都在做同一件事 —— 从命令字符串推断"它想干什么"。历史上它们各自写正则，
/// 于是同一类漏洞重复出现了三次：
///
///   1. `SafetyGuard` 用 `^` 锚定规则 → `sudo rm`、`bash -c "rm -rf /"` 绕过
///   2. `RollbackAdvisor._isQueryCommand` 用 `startsWith` 白名单 →
///      `curl … | sh`、`find … -delete` 被判"纯查询"跳过快照
///   3. `command_heuristics.isQueryCommand` 同一形态
///
/// 本层把"命令想干什么"只解析一次，四个消费方读同一份结论。
///
/// **判定方向**：从"是否为只读命令"（白名单否定）改成"是否具备变更特征"
/// （特征肯定）。白名单要穷举所有只读程序，漏一个就默认放行；特征肯定是
/// 发现任何变更迹象就要求兜底，漏掉的代价只是多重一次快照。方向错了，
/// 补多少条正则都不够。
class CommandProfile {
  /// 原始命令
  final String raw;

  /// 按 `&&` / `||` / `;` / `|` 切出的子命令（保留原始形态）
  final List<String> segments;

  /// 全部候选程序的 basename 集合（含逐层剥壳后的内层命令）
  ///
  /// 例如 `sudo -u root time -p rm -rf /` 会同时含 `sudo`、`time`、`rm`。
  final Set<String> programs;

  /// 被写入 / 删除 / 修改的路径（尽力提取，可能为空）
  final List<String> targetPaths;

  // ── 变更特征：任一为真即说明"这条命令会改变状态" ─────────────
  /// 写文件系统：rm / mv / cp / tee / dd / sed -i / 重定向 / mkdir …
  final bool writesFs;

  /// 改变服务或进程状态：systemctl start/stop/restart、kill、reboot …
  final bool changesService;

  /// 安装 / 卸载 / 升级软件包
  final bool changesPackages;

  /// 改变用户、属主、权限
  final bool changesPermission;

  /// 把内容交给 shell 执行：`curl … | sh`、`bash -c`、`eval`
  final bool pipesToShell;

  /// 批量删除：`find … -delete`、`… | xargs rm`、`rm -r`
  final bool bulkDeletes;

  // ── 结构特征 ────────────────────────────────────────────
  final bool hasPipe;
  final bool hasRedirect;

  /// 含命令替换或子 shell：`$(…)`、`` `…` ``、`<(…)`
  final bool hasSubstitution;

  // ── 派生结论 ────────────────────────────────────────────
  /// 安全等级。直接取 [SafetyGuard.check] 的结论，不在这里另立一套规则。
  final SafetyLevel level;

  const CommandProfile({
    required this.raw,
    required this.segments,
    required this.programs,
    required this.targetPaths,
    required this.writesFs,
    required this.changesService,
    required this.changesPackages,
    required this.changesPermission,
    required this.pipesToShell,
    required this.bulkDeletes,
    required this.hasPipe,
    required this.hasRedirect,
    required this.hasSubstitution,
    required this.level,
  });

  /// 是否存在任一变更特征
  bool get isMutating =>
      writesFs ||
      changesService ||
      changesPackages ||
      changesPermission ||
      pipesToShell ||
      bulkDeletes;

  /// **是否需要执行前快照。**
  ///
  /// 这是取代 `RollbackAdvisor._isQueryCommand` 的判据。规则：
  /// - 任一变更特征成立 → 需要
  /// - 含命令替换 / 子 shell → 需要（真实执行内容不可见）
  /// - 所有候选程序都在已知只读白名单里 → 不需要
  /// - 其余（**未知程序**）→ 需要
  ///
  /// 最后一条是关键：未知命令默认需要兜底，而不是默认放行。
  bool get needsSnapshot {
    if (isMutating || hasSubstitution) return true;
    return !isKnownReadOnly;
  }

  /// 全部候选程序都是已知只读程序
  bool get isKnownReadOnly =>
      programs.isNotEmpty && programs.every(CommandAnalyzer.isReadOnlyProgram);

  /// 供日志 / 调试的可读摘要
  @override
  String toString() =>
      'CommandProfile(programs=$programs, mutating=$isMutating, '
      'snapshot=$needsSnapshot, level=$level)';
}

/// 命令剖析器。无状态、纯函数，可直接单测。
abstract class CommandAnalyzer {
  /// 分析一条命令。内部对每条子命令及其全部"剥壳形态"分别识别，
  /// 特征按 `or` 合并（任一形态有变更迹象即整体认定有）。
  static CommandProfile analyze(String command) {
    final raw = command.trim();
    if (raw.isEmpty) {
      return const CommandProfile(
        raw: '',
        segments: [],
        programs: {},
        targetPaths: [],
        writesFs: false,
        changesService: false,
        changesPackages: false,
        changesPermission: false,
        pipesToShell: false,
        bulkDeletes: false,
        hasPipe: false,
        hasRedirect: false,
        hasSubstitution: false,
        level: SafetyLevel.safe,
      );
    }

    final segments = SafetyGuard.splitSubCommands(raw)
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();

    final programs = <String>{};
    final targets = <String>[];
    var writesFs = false;
    var changesService = false;
    var changesPackages = false;
    var changesPermission = false;
    var bulkDeletes = false;

    for (final segment in segments) {
      // 逐层剥壳：`sudo -u root env FOO=1 rm -rf /` 的内层才是真正的命令。
      // 每个候选都参与识别，不漏任何一种解释。
      for (final candidate in SafetyGuard.expandCommandCandidates(segment)) {
        final tokens = SafetyGuard.tokenize(candidate);
        if (tokens.isEmpty) continue;

        final program = SafetyGuard.programName(tokens[0]);
        if (program.isEmpty) continue;
        programs.add(program);

        if (_writesFs(program, tokens)) writesFs = true;
        if (_changesService(program, tokens)) changesService = true;
        if (_changesPackages(program, tokens)) changesPackages = true;
        if (_changesPermission(program, tokens)) changesPermission = true;
        if (_bulkDeletes(program, tokens)) bulkDeletes = true;

        targets.addAll(_extractTargets(program, tokens));
      }
    }

    final pipesToShell = _pipesToShell(segments);
    final hasSubstitution = _hasSubstitution(raw);
    final hasRedirect = _hasRedirect(raw);
    // `segments.length > 1` 也可能来自 `;` / `&&` 切分，不能当作"有管道"。
    // 只认引号外的 `|`。
    final hasPipe = _hasUnquoted(raw, '|');

    // 重定向本身就是写文件：`echo x > /etc/y` 的程序是 echo（只读），
    // 但 `>` 让它变成了写入。单看程序名会漏掉这一类。
    if (hasRedirect) writesFs = true;

    return CommandProfile(
      raw: raw,
      segments: segments,
      programs: programs,
      // 去重且保持出现顺序，便于快照时按顺序处理
      targetPaths: targets.toSet().toList(growable: false),
      writesFs: writesFs,
      changesService: changesService,
      changesPackages: changesPackages,
      changesPermission: changesPermission,
      pipesToShell: pipesToShell,
      bulkDeletes: bulkDeletes,
      hasPipe: hasPipe,
      hasRedirect: hasRedirect,
      hasSubstitution: hasSubstitution,
      level: SafetyGuard.check(raw),
    );
  }

  /// 是否属于"确定只读"的程序。
  ///
  /// 只用于区分 [CommandProfile.needsSnapshot] 的最后一条分支：在白名单里
  /// 就不必快照，不在就当作未知、需要快照。**这不承担任何安全判定** ——
  /// 安全等级一律由 [SafetyGuard.check] 决定，白名单漏项只会让快照变多，
  /// 不会让危险命令被放行。
  static bool isReadOnlyProgram(String program) =>
      _readOnlyPrograms.contains(program);

  // ═══════════════════════════════════════════════════════════
  // 变更特征识别
  // ═══════════════════════════════════════════════════════════

  static bool _writesFs(String program, List<String> tokens) {
    switch (program) {
      case 'rm':
      case 'rmdir':
      case 'mv':
      case 'cp':
      case 'truncate':
      case 'tee':
      case 'touch':
      case 'mkdir':
      case 'ln':
      case 'shred':
      case 'install':
      case 'rsync':
      case 'scp':
      case 'unzip':
      case 'tar':
        return true;
      case 'dd':
        // 只有带 of= 才写；`dd if=x of=/dev/null` 仍算写（保守）
        return true;
      case 'sed':
        // 不带 -i / --in-place 的 sed 只读（输出到 stdout）
        return tokens.any((t) =>
            t == '-i' ||
            t.startsWith('--in-place') ||
            // 合并短选项：-ni、-Ei 等
            (t.startsWith('-') &&
                !t.startsWith('--') &&
                t.length > 1 &&
                t.substring(1).contains('i')));
      default:
        return false;
    }
  }

  static bool _changesService(String program, List<String> tokens) {
    const verbs = {
      'start',
      'stop',
      'restart',
      'reload',
      'try-restart',
      'force-reload',
      'enable',
      'disable',
      'mask',
      'unmask',
      'isolate',
      'kill',
      'daemon-reload',
    };
    switch (program) {
      case 'systemctl':
        // `systemctl <verb> <unit>` —— 动词在 tokens[1]
        // `systemctl status nginx` 只读，不能算变更
        return tokens.length >= 2 && verbs.contains(tokens[1]);
      case 'service':
        // `service <unit> <verb>` —— 动词在 tokens[2]，顺序与 systemctl 相反
        return tokens.length >= 3 && verbs.contains(tokens[2]);
      case 'kill':
      case 'pkill':
      case 'killall':
      case 'shutdown':
      case 'reboot':
      case 'halt':
      case 'poweroff':
      case 'init':
      case 'telinit':
        return true;
      default:
        return false;
    }
  }

  static bool _changesPackages(String program, List<String> tokens) {
    const verbs = {
      'install',
      'reinstall',
      'remove',
      'purge',
      'uninstall',
      'erase',
      'autoremove',
      'upgrade',
      'update',
      'dist-upgrade',
      'full-upgrade',
      'add',
      'del',
      'delete',
    };
    switch (program) {
      case 'apt':
      case 'apt-get':
      case 'yum':
      case 'dnf':
      case 'apk':
      case 'pacman':
      case 'snap':
      case 'brew':
      case 'pip':
      case 'pip3':
      case 'npm':
      case 'yarn':
      case 'gem':
        if (tokens.length < 2) return false;
        // 跳过 `-y` / `-g` 这类选项，取第一个动词
        final verb = tokens
            .skip(1)
            .map((t) => t.toLowerCase())
            .firstWhere((t) => !t.startsWith('-'), orElse: () => '');
        if (verbs.contains(verb)) return true;
        // pacman 用 -S / -R / -U 这类组合短选项
        return tokens.any((t) =>
            t.startsWith('-') &&
            !t.startsWith('--') &&
            (t.contains('S') || t.contains('R') || t.contains('U')));
      default:
        return false;
    }
  }

  static bool _changesPermission(String program, List<String> tokens) {
    const names = {
      'chmod',
      'chown',
      'chgrp',
      'setfacl',
      'chattr',
      'useradd',
      'usermod',
      'userdel',
      'groupadd',
      'groupmod',
      'groupdel',
      'passwd',
    };
    return names.contains(program);
  }

  static bool _bulkDeletes(String program, List<String> tokens) {
    switch (program) {
      case 'find':
        // `find … -delete` 与 `find … -exec rm` 是批量删除
        return tokens.any((t) => t == '-delete') ||
            (tokens.contains('-exec') &&
                tokens.any((t) => SafetyGuard.programName(t) == 'rm'));
      case 'xargs':
        // `… | xargs rm` / `xargs -0 rm -f`
        return tokens
            .skip(1)
            .any((t) => SafetyGuard.programName(t) == 'rm');
      case 'rm':
        // `rm -r` / `rm -rf` 视为批量；`rm a.txt` 只是普通写
        return tokens.any((t) =>
            t.startsWith('-') &&
            !t.startsWith('--') &&
            t.length > 1 &&
            (t.substring(1).contains('r') || t.substring(1).contains('R')));
      default:
        return false;
    }
  }

  /// 管道右端是否为 shell 解释器：`curl … | sh`、`cat x | bash`
  static bool _pipesToShell(List<String> segments) {
    for (var i = 1; i < segments.length; i++) {
      final tokens = SafetyGuard.tokenize(segments[i]);
      if (tokens.isEmpty) continue;
      final program = SafetyGuard.programName(tokens[0]);
      if (_shellPrograms.contains(program)) return true;
    }
    return false;
  }

  static bool _hasSubstitution(String raw) =>
      raw.contains(r'$(') ||
      raw.contains('`') ||
      raw.contains('<(') ||
      raw.contains('>(');

  static bool _hasRedirect(String raw) => _hasUnquoted(raw, '>');

  /// 引号外是否出现某个字符。引号内的内容不参与结构判定 ——
  /// `grep 'a|b' file` 不是管道。
  static bool _hasUnquoted(String raw, String target) {
    var inSingle = false;
    var inDouble = false;
    for (var i = 0; i < raw.length; i++) {
      final c = raw[i];
      if (c == r'\' && !inSingle && i + 1 < raw.length) {
        i++; // 转义字符连同下一个字符一起跳过
        continue;
      }
      if (c == "'" && !inDouble) {
        inSingle = !inSingle;
        continue;
      }
      if (c == '"' && !inSingle) {
        inDouble = !inDouble;
        continue;
      }
      if (!inSingle && !inDouble && c == target) return true;
    }
    return false;
  }

  static List<String> _extractTargets(String program, List<String> tokens) {
    final out = <String>[];
    for (final t in tokens.skip(1)) {
      if (t.isEmpty || t.startsWith('-')) continue;
      if (_looksLikePath(t)) out.add(t);
    }
    return out;
  }

  static bool _looksLikePath(String token) =>
      token.contains('/') || token.startsWith('~') || token.startsWith('.');

  // ═══════════════════════════════════════════════════════════
  // 只读程序白名单（仅用于 needsSnapshot 的"已知只读"分支）
  // ═══════════════════════════════════════════════════════════

  static const Set<String> _shellPrograms = {
    'sh',
    'bash',
    'zsh',
    'dash',
    'ksh',
    'mksh',
    'ash',
    'fish',
    'eval',
    'source',
  };

  /// 包装器本身不是"要执行的命令"，出现时不计入只读判定也不计入变更
  static const Set<String> _wrapperPrograms = {
    'sudo',
    'doas',
    'su',
    'env',
    'command',
    'builtin',
    'exec',
    'nohup',
    'setsid',
    'nice',
    'ionice',
    'time',
    'stdbuf',
    'timeout',
    'watch',
    'xargs',
    'busybox',
    'chronic',
    'caffeinate',
  };

  /// 确定的只读程序。漏项只会让 needsSnapshot 变 true（多重一次快照），
  /// 不会让任何危险命令被放行 —— 安全等级始终来自 [SafetyGuard.check]。
  ///
  /// 用 `final` 而非 `const`：下面用 cascade 并入包装器集合，const 集合
  /// 不允许 `addAll`。
  static final Set<String> _readOnlyPrograms = {
    // 文件查看
    'ls', 'cat', 'head', 'tail', 'less', 'more', 'wc', 'stat', 'file',
    'du', 'df', 'tree', 'readlink', 'realpath', 'basename', 'dirname',
    'md5sum', 'sha1sum', 'sha256sum', 'cksum', 'cmp', 'diff', 'comm',
    // 文本处理（不写回）
    'grep', 'egrep', 'fgrep', 'awk', 'cut', 'tr', 'sort', 'uniq', 'fold',
    'nl', 'od', 'xxd', 'hexdump', 'strings', 'jq', 'yq',
    // 搜索（-delete / -exec 已在变更判定中单独识别）
    'find', 'locate', 'which', 'whereis', 'type',
    // 系统信息
    'ps', 'top', 'htop', 'free', 'uptime', 'uname', 'whoami', 'id',
    'hostname', 'date', 'cal', 'lscpu', 'lsblk', 'lsof', 'ss', 'netstat',
    'ip', 'ifconfig', 'route', 'arp', 'ping', 'traceroute', 'dig', 'nslookup',
    'mount', 'vmstat', 'iostat', 'mpstat', 'sar', 'dmesg', 'last', 'who', 'w',
    // 服务/容器状态查询（变更动词已在变更判定中单独识别）
    'systemctl', 'service', 'journalctl', 'docker', 'kubectl', 'podman',
    'systemd-analyze', 'update-alternatives',
    // 网络获取（`| sh` 已在变更判定中单独识别）
    'curl', 'wget',
    // 其它
    'echo', 'printf', 'true', 'false', 'test', '[', 'expr', 'seq',
    'sleep', 'clear', 'tty', 'printenv', 'env', 'alias', 'history',
    'vim', 'vi', 'nano', 'git', 'crontab',
  }..addAll(_wrapperPrograms);
}
