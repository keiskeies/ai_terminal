import 'dart:io' show Platform;

import 'ui_text.dart';
import '../core/l10n_holder.dart';
import 'security/command_intent.dart';

/// 命令安全等级
enum SafetyLevel {
  safe, // 安全（只读命令）
  info, // 仅提示（低风险修改）
  warn, // 需二次确认（高风险修改）
  blocked, // 直接拦截（不可逆操作）
}

/// 路径安全检查结果
class PathSafetyResult {
  final SafetyLevel level;
  final String? reason;

  const PathSafetyResult(this.level, this.reason);

  bool get isAllowed => level == SafetyLevel.safe || level == SafetyLevel.info;
}

/// 安全规则：正则模式 + 人类可读的风险说明（中英双语）
class _SafetyRule {
  final RegExp pattern;
  final String reason;
  final String reasonEn;
  const _SafetyRule(this.pattern, this.reason, this.reasonEn);

  /// 按当前 UI 语言取文案
  String textFor(bool isZh) => isZh ? reason : reasonEn;
}

class SafetyGuard {
  /// 静态缓存，避免对同一条命令重复正则匹配
  static final Map<String, SafetyLevel> _cache = {};

  /// 缓存命中的风险规则（含 null，表示已查过但未命中），避免重复匹配。
  /// 缓存规则对象而非已选语言的文案：用户运行时切换 UI 语言后，
  /// 读缓存时仍按当前语言取字段，不会停留在旧语言。
  static final Map<String, _SafetyRule?> _reasonCache = {};

  // 直接拦截的命令模式（不可逆操作）
  static final List<_SafetyRule> _blockRules = [
    _SafetyRule(
        RegExp(r'^rm\s+(-[a-z]*r[a-z]*f*|-[a-z]*f[a-z]*r*)\s+/\s*$'),
        '递归删除根目录，将清空整个文件系统，完全不可恢复',
        'Recursively deletes the filesystem root; destroys all data and cannot be undone'),
    _SafetyRule(
        RegExp(r'^rm\s+(-[a-z]*r[a-z]*f*|-[a-z]*f[a-z]*r*)\s+\/\*?\s*$'),
        '递归删除根目录下所有内容，将清空整个文件系统，完全不可恢复',
        'Recursively deletes everything under the root directory; destroys the entire filesystem and cannot be undone'),
    _SafetyRule(RegExp(r'^dd\s+if=.*of=/dev/'), '直接写入块设备，将覆盖目标磁盘所有数据，不可恢复',
        'Writes directly to a block device; overwrites all data on the target disk and cannot be undone'),
    _SafetyRule(
        RegExp(r'^:\(\)\{\s*:\|\:&\s*\};:', caseSensitive: false),
        'Fork 炸弹，将瞬间耗尽系统进程资源导致系统崩溃',
        'Fork bomb; instantly exhausts process resources and crashes the system'),
    _SafetyRule(
        RegExp(r'chmod\s+-R\s+777\s+/'),
        '递归修改根目录权限为 777，将破坏所有文件权限，系统将无法正常运行',
        'Recursively sets 777 permissions on the root directory; breaks all file permissions and the system will stop working correctly'),
    _SafetyRule(RegExp(r'^init\s+0\s*$'), '立即关机，所有未保存数据将丢失',
        'Shuts the system down immediately; all unsaved data will be lost'),
    _SafetyRule(RegExp(r'^shutdown\s+-h\s+now'), '立即关机，所有未保存数据将丢失',
        'Shuts the system down immediately; all unsaved data will be lost'),
    _SafetyRule(
        RegExp(r'^rm\s+(-[a-z]*r[a-z]*f*|-[a-z]*f[a-z]*r*)\s+/etc/'),
        '删除 /etc 下的系统配置文件，相关服务可能无法运行，且不可恢复',
        'Recursively deletes system configuration under /etc; dependent services may fail to run and the change cannot be undone'),
    _SafetyRule(
        RegExp(r'^rm\s+(-[a-z]*r[a-z]*f*|-[a-z]*f[a-z]*r*)\s+/boot/'),
        '删除 /boot 启动目录，系统将无法启动',
        'Recursively deletes /boot; the system will no longer boot'),
    _SafetyRule(
        RegExp(r'^rm\s+(-[a-z]*r[a-z]*f*|-[a-z]*f[a-z]*r*)\s+~'),
        '递归删除用户主目录，所有用户数据将丢失',
        'Recursively deletes the user home directory; all user data will be lost'),
    _SafetyRule(RegExp(r'^mkfs\.'), '格式化磁盘，目标分区所有数据将被擦除，不可恢复',
        'Formats a filesystem; all data on the target partition will be erased and cannot be recovered'),
    _SafetyRule(RegExp(r'^>\s*/etc/'), '清空系统配置文件，相关服务将无法运行',
        'Truncates a system configuration file; dependent services will stop working'),
    // 新增：常见高危操作
    _SafetyRule(RegExp(r'^crontab\s+-r\b'), '清空当前用户的所有定时任务，所有 cron 作业将丢失且不可恢复',
        'Removes all cron jobs for the current user; every scheduled task is lost and cannot be recovered'),
    _SafetyRule(
        RegExp(r'^systemctl\s+mask\s+'),
        '屏蔽系统服务，被 mask 的服务将无法启动，需手动 unmask 恢复',
        'Masks a system service; it cannot be started until manually unmasked'),
    _SafetyRule(
        RegExp(r'iptables\s+.*-P\s+(INPUT|OUTPUT|FORWARD)\s+DROP'),
        '设置防火墙默认策略为 DROP，将立即断开所有网络连接，可能导致远程无法访问',
        'Sets the firewall default policy to DROP; severs all network connections immediately and may lock you out of remote access'),
    _SafetyRule(
        RegExp(r'echo\s+c\s*>\s*/proc/sysrq-trigger'),
        '触发 SysRq 崩溃，将导致系统立即崩溃重启',
        'Triggers a SysRq crash; the system will immediately crash and reboot'),
    _SafetyRule(RegExp(r'^pkill\s+-9\b'), '强制杀死所有匹配进程，可能导致数据损坏或服务异常',
        'Force-kills all matching processes; may cause data corruption or service outages'),
    _SafetyRule(RegExp(r'^killall\s+-9\b'), '强制杀死所有同名进程，可能导致数据损坏或服务异常',
        'Force-kills all processes with the given name; may cause data corruption or service outages'),
    _SafetyRule(
        RegExp(r'^kill\s+-9\s+-1\b'),
        '杀死所有用户进程（kill -9 -1），将终止除 init 外的所有进程',
        'Kills all user processes (kill -9 -1); terminates every process except init'),
    _SafetyRule(RegExp(r'^>\s*/dev/sda'), '清空磁盘设备数据，将破坏磁盘分区表和所有数据',
        'Truncates a disk device; destroys the partition table and all data on the disk'),
    _SafetyRule(RegExp(r'^swapoff\s+-a\b'), '关闭所有交换分区，内存不足时系统将直接 OOM 杀进程',
        'Disables all swap; under memory pressure the kernel will OOM-kill processes directly'),
    // Windows 磁盘级破坏操作，对应 POSIX 的 mkfs / dd 直接拦截
    _SafetyRule(
        RegExp(
            r'^\s*(&\s*)?(format-volume|clear-disk|initialize-disk|remove-partition)\b',
            caseSensitive: false),
        '格式化/初始化/清除磁盘或分区，目标磁盘数据将被擦除，不可恢复',
        'Formats/initializes/clears a disk or partition; all data on it is erased and cannot be recovered'),
    // `--no-preserve-root` 只有一个用途：让 rm 不再拒绝删除 `/`。
    // 它出现即代表"要删根"，与路径写在前面还是后面无关。
    // 注意 glibc 的 rm 会主动拒绝裸的 `rm -rf /`，真正能删根的恰恰是带上
    // 这个 flag 的形态 —— 只按 `/\s*$` 锚定行尾的规则匹配不到它。
    _SafetyRule(RegExp(r'\brm\b.*--no-preserve-root\b'), '删除根目录（--no-preserve-root 会绕过 rm 的根目录保护），将清空整个文件系统，完全不可恢复',
        'Deletes the filesystem root (--no-preserve-root bypasses rm\'s root protection); destroys all data and cannot be undone'),
  ];

  // 需二次确认的命令模式（高风险修改操作）
  static final List<_SafetyRule> _warnRules = [
    // PowerShell/CMD 写操作：本表其余规则全是 POSIX 模式，Windows 本机终端
    // 跑的是 PowerShell 5.1，Set-Content 这类 cmdlet 若不在此登记就会被判成
    // safe，导致「只读档」在 Windows 上形同虚设（实测 Set-Content 直接写盘成功）。
    // 统一按 warn 处理：只读档拒绝、询问档确认、自动/全自动照常执行。
    _SafetyRule(
        RegExp(
            r'^(&\s*)?(set-content|add-content|out-file|new-item|remove-item|rename-item|move-item|copy-item|clear-content|set-itemproperty|new-itemproperty|remove-itemproperty|set-acl|icacls|takeown|robocopy|xcopy|attrib)\b',
            caseSensitive: false),
        '执行文件/目录写入、修改或删除操作，可能改变或丢失数据，请确认目标路径',
        'Writes, modifies, or deletes files/directories; data may be changed or lost — confirm the target path'),
    // PowerShell 重定向写文件：POSIX 的 `> file` 在本表里一直是 safe（只有
    // `> /etc/` 这类系统路径被拦），为不改动既有跨平台语义，这里不笼统拦
    // `>`，只拦显式写系统路径的盘符/绝对路径形式。
    _SafetyRule(
        RegExp(r'>>?\s*[A-Za-z]:[\\/][^\s|;]*', caseSensitive: false),
        '通过重定向写入磁盘文件，将覆盖或追加目标文件内容，请确认目标路径',
        'Redirects output into a disk file; overwrites or appends to the target — confirm the target path'),
    // CMD 系写操作（Windows 本机也可能被建议使用）
    _SafetyRule(
        RegExp(r'^(del|erase|rd|rmdir|move|copy|ren|rename|mkdir)\s+',
            caseSensitive: false),
        '执行文件/目录创建、移动、重命名或删除操作，可能改变或丢失数据，请确认目标路径',
        'Creates, moves, renames, or deletes files/directories; data may be changed or lost — confirm the target path'),
    // POSIX 通用写操作：只按“是否命中系统路径”判定会让普通 cp/mv/chmod
    // 落成 safe，只读档在 Linux/macOS 上对最常见的数据修改形同虚设。
    _SafetyRule(
        RegExp(r'^(sudo\s+)?(cp|mv)\s+'),
        '复制/移动文件或目录，可能覆盖目标路径的现有内容，请确认源和目标',
        'Copies/moves files or directories; may overwrite the destination — confirm source and target'),
    _SafetyRule(
        // -i 不一定紧跟 sed：`sed -E -i`、`sed -n -i`、`sed -e ... -i`、
        // `sudo -E sed -i` 都是原地改写。按“参数里出现 -i/--in-place”匹配。
        // 不锚定行首：`sudo -u root sed -i`、`LC_ALL=C sed -i`、`env X=1 sed -i`、
        // `bash -c 'sed -i ...'` 里 sed 都不是第一个 token，锚定会被绕过。
        RegExp(r'\bsed\b.*(\s-[a-zA-Z]*i[a-zA-Z]*\b|\s--in-place\b)'),
        '原地编辑文件（sed -i），会直接改写目标文件内容',
        'Edits a file in place (sed -i); rewrites the target file content directly'),
    _SafetyRule(
        RegExp(r'^(sudo\s+)?tee\s+'),
        '通过 tee 写入文件，会覆盖或追加目标文件内容，请确认目标路径',
        'Writes to a file via tee; overwrites or appends to the target — confirm the target path'),
    _SafetyRule(RegExp(r'^(sudo\s+)?chmod\s+'), '修改文件权限，可能影响服务的访问控制',
        'Changes file permissions; may affect service access control'),
    _SafetyRule(
        RegExp(r'^(sudo\s+)?chown\s+|^(sudo\s+)?chgrp\s+'),
        '修改文件所有者/所属组，可能影响服务的访问控制',
        'Changes file ownership/group; may affect service access control'),
    _SafetyRule(RegExp(r'^(sudo\s+)?touch\s+'), '创建文件或更新文件时间戳，可能改变目标路径状态',
        'Creates files or updates timestamps; may change the target path state'),
    _SafetyRule(RegExp(r'^(sudo\s+)?ln\s+'), '创建链接，可能覆盖已有路径或指向错误目标',
        'Creates links; may overwrite an existing path or point at the wrong target'),
    _SafetyRule(
        RegExp(r'^(sudo\s+)?dd\s+.*\bof=\S+'),
        '通过 dd 写入文件，会覆盖目标文件内容且不可恢复',
        'Writes to a file via dd; overwrites the target and cannot be undone'),
    // 文件/目录删除：任何形式的删除都不可恢复，必须让用户确认
    // （rm -rf / 等系统级删除已被 _blockRules 直接拦截，此处覆盖其余删除）
    _SafetyRule(RegExp(r'^(sudo\s+)?rm\s+'), '删除文件或目录，操作不可恢复，请确认目标路径',
        'Deletes files or directories; the change cannot be undone — confirm the target path'),
    _SafetyRule(
        RegExp(r'^(sudo\s+)?(unlink|shred)\s+'),
        '删除/粉碎文件，操作不可恢复，请确认目标路径',
        'Deletes/shreds files; the change cannot be undone — confirm the target path'),
    _SafetyRule(RegExp(r'\bfind\b.*\s-delete\b'), '批量删除匹配的文件，操作不可恢复，请确认匹配范围',
        'Bulk-deletes all matched files; the change cannot be undone — confirm the match scope'),
    _SafetyRule(
        RegExp(r'^(sudo\s+)?truncate\s+.*-s\s*0\b'),
        '清空文件内容，原数据不可恢复，请确认目标文件',
        'Truncates a file to zero bytes; the original content cannot be recovered — confirm the target file'),
    _SafetyRule(
        RegExp(r'^(sudo\s+)?truncate\s+'),
        '调整文件大小，可能截断或丢失原文件内容，请确认目标文件',
        'Resizes a file; may truncate or lose existing content — confirm the target file'),
    // 系统级操作
    _SafetyRule(
        RegExp(r'^sudo\s+(reboot|shutdown|halt|poweroff|init\s+)'),
        '关机/重启服务器，所有运行中的进程将终止，未保存数据丢失',
        'Shuts down or reboots the server; all running processes terminate and unsaved data is lost'),
    _SafetyRule(
        RegExp(r'^systemctl\s+(stop|disable)\s+ssh'),
        '停止/禁用 SSH 服务，将断开所有远程连接，可能导致无法再次远程登录',
        'Stops/disables the SSH service; drops all remote sessions and may lock you out of remote login'),
    _SafetyRule(
        RegExp(r'^(iptables|firewall-cmd|ufw).*(-F|--flush|--delete-chain)'),
        '清空防火墙规则，将影响网络安全策略',
        'Flushes firewall rules; changes the host network security policy'),
    _SafetyRule(RegExp(r'^fdisk\s+/'), '分区操作，错误的分区表修改可能导致磁盘数据丢失',
        'Partitioning operation; a wrong partition-table change can lose disk data'),
    _SafetyRule(
        RegExp(r'^mkfs\.(ext4|xfs|btrfs)\s+/dev/'),
        '格式化分区为文件系统，目标分区所有数据将被擦除',
        'Creates a filesystem on a partition; all data on the target partition will be erased'),
    _SafetyRule(RegExp(r'^dd\s+if=.*of=/dev/'), '直接写入块设备，将覆盖目标磁盘数据',
        'Writes directly to a block device; overwrites data on the target disk'),
    _SafetyRule(RegExp(r'^rm\s+-rf\s+/'), '递归删除系统目录，可能影响系统运行，不可恢复',
        'Recursively deletes a system directory; may break the running system and cannot be undone'),
    // 安装/升级/替换软件包
    _SafetyRule(
        RegExp(
            r'^sudo\s+(apt|apt-get)\s+(install|upgrade|dist-upgrade|remove|purge)\s+'),
        '安装/升级/卸载软件包，可能改变系统依赖关系，影响其他服务',
        'Installs/upgrades/removes packages; may change system dependencies and affect other services'),
    _SafetyRule(
        RegExp(r'^sudo\s+yum\s+(install|update|remove|erase)\s+'),
        '安装/更新/卸载软件包，可能改变系统依赖关系',
        'Installs/updates/removes packages; may change system dependencies'),
    _SafetyRule(
        RegExp(r'^sudo\s+dnf\s+(install|upgrade|remove)\s+'),
        '安装/升级/卸载软件包，可能改变系统依赖关系',
        'Installs/upgrades/removes packages; may change system dependencies'),
    _SafetyRule(RegExp(r'^sudo\s+apk\s+add\s+'), '安装软件包，可能改变系统配置',
        'Installs packages; may change system configuration'),
    _SafetyRule(RegExp(r'^sudo\s+pacman\s+-S\s+'), '安装软件包，可能改变系统依赖关系',
        'Installs packages; may change system dependencies'),
    _SafetyRule(RegExp(r'^sudo\s+snap\s+install\s+'), '安装 Snap 软件包',
        'Installs a Snap package'),
    // 修改环境配置
    _SafetyRule(
        RegExp(
            r'(>>|>)\s*(/etc/profile|/etc/environment|/etc/bashrc|~/\.bashrc|~/\.zshrc|~/\.bash_profile|~/\.profile)\s*$'),
        '修改 Shell 环境配置文件，可能影响所有用户的登录环境',
        'Modifies a shell environment config file; may affect the login environment of all users'),
    _SafetyRule(
        RegExp(
            r'^sudo\s+(tee|sed|echo.*>)\s+.*(/etc/profile|/etc/environment|/etc/bashrc)\s*$'),
        '修改系统级环境配置文件，可能影响所有用户',
        'Modifies a system-wide environment config file; may affect all users'),
    // alternatives/update-alternatives
    _SafetyRule(
        RegExp(r'^sudo\s+update-alternatives\s+--set\s+'),
        '修改系统默认程序指向，影响相关命令的默认版本',
        'Changes the system default program alternative; switches the default version of related commands'),
    _SafetyRule(RegExp(r'^sudo\s+alternatives\s+--set\s+'), '修改系统默认程序指向',
        'Changes the system default program alternative'),
    // 卸载操作
    _SafetyRule(
        RegExp(r'^sudo\s+(apt|apt-get)\s+(remove|purge|autoremove)\s+'),
        '卸载软件包，依赖该包的其他服务可能无法运行；purge 会同时删除配置文件',
        'Removes packages; services depending on them may fail to run — purge also deletes their config files'),
    _SafetyRule(RegExp(r'^sudo\s+yum\s+remove\s+'), '卸载软件包，依赖该包的其他服务可能无法运行',
        'Removes packages; services depending on them may fail to run'),
    _SafetyRule(RegExp(r'^sudo\s+dnf\s+remove\s+'), '卸载软件包，依赖该包的其他服务可能无法运行',
        'Removes packages; services depending on them may fail to run'),
    _SafetyRule(RegExp(r'^sudo\s+pacman\s+-R\s+'), '卸载软件包，依赖该包的其他服务可能无法运行',
        'Removes packages; services depending on them may fail to run'),
    // 源码编译安装
    _SafetyRule(RegExp(r'^sudo\s+make\s+install'), '源码编译安装到系统目录，可能覆盖系统已有的同名程序',
        'Installs a source build into system directories; may overwrite existing programs with the same names'),
    // 覆盖写入系统文件
    _SafetyRule(RegExp(r'^sudo\s+cp\s+.*\s+/etc/'), '复制文件到系统配置目录，可能覆盖现有配置',
        'Copies a file into the system config directory; may overwrite the existing configuration'),
    _SafetyRule(RegExp(r'^sudo\s+mv\s+.*\s+/etc/'), '移动文件到系统配置目录，可能覆盖现有配置',
        'Moves a file into the system config directory; may overwrite the existing configuration'),
  ];

  // 仅高亮提示的只读或低风险模式；修改系统/文件系统的命令必须走 warn
  static final List<RegExp> _infoPatterns = [
    RegExp(r'curl\s+http'),
    RegExp(r'wget\s+http'),
    RegExp(r'^update-alternatives\s+--(list|display)\s+'),
  ];

  /// 返回可审计的保守命令意图；解析失败不会回退为 safe。
  static CommandIntent intent(String command) =>
      CommandIntentParser.parse(command);

  /// 检查命令安全等级（带缓存）
  static SafetyLevel check(String command) {
    if (_cache.containsKey(command)) {
      return _cache[command]!;
    }

    final result = _checkInternal(command);
    _cache[command] = result;
    if (_cache.length > 500) {
      _cache.remove(_cache.keys.first);
    }
    return result;
  }

  /// 内部检查逻辑：对完整命令的所有子命令分别检查，取最高危险等级
  static SafetyLevel _checkInternal(String command) {
    // 先对完整命令做一次检查（处理 fork 炸弹等本身含 | ; 字符的单条命令，
    // 这类命令会被 splitSubCommands 拆分导致无法匹配整体模式）
    final fullLevel = _checkSingle(command);
    if (fullLevel == SafetyLevel.blocked) return fullLevel;

    final subCommands = splitSubCommands(command);
    var maxLevel = SafetyLevel.safe;

    for (final sub in subCommands) {
      final cleaned = _removeComments(sub).trim();
      if (cleaned.isEmpty) continue;

      final level = _checkSingle(cleaned);
      if (_compareLevel(level, maxLevel) > 0) {
        maxLevel = level;
      }
      // 如果已经是 blocked，直接返回
      if (maxLevel == SafetyLevel.blocked) return maxLevel;
    }

    return maxLevel;
  }

  /// 检查单条命令（不含链式操作符）
  ///
  /// 对命令本身及其所有"等价形态"（剥离包装层后的形态、`bash -c` 的内层命令）
  /// 分别判定，取最高等级。仅靠 `^rm` 这类锚定规则无法覆盖前缀变形。
  static SafetyLevel _checkSingle(String command) {
    var maxLevel = SafetyLevel.safe;
    for (final candidate in expandCommandCandidates(command)) {
      final level = _matchLevelOnCandidate(candidate);
      if (level == SafetyLevel.blocked) return SafetyLevel.blocked;
      if (_compareLevel(level, maxLevel) > 0) maxLevel = level;
    }
    // 规则全未命中时才跑意图兜底，而且**只看原始命令**。
    //
    // 不能拿"剥掉包装层后的形态"来放宽：`sudo cat /etc/passwd` 剥壳后是
    // `cat /etc/passwd`（可证明只读），但 sudo 带来的提权效果是真实的，
    // 剥壳后遗忘提权就等于把"以 root 读文件"当成普通读文件。
    // 解释器同理：`bash -c '...'` 的内联代码无法证明只读。
    if (maxLevel == SafetyLevel.safe) {
      return CommandIntentParser.parse(command).conservativeSafe
          ? SafetyLevel.safe
          : SafetyLevel.warn;
    }
    return maxLevel;
  }

  /// 对单个候选形态判定，并拆分其内部残留的分隔符
  /// （如内层命令 `echo hi; rm -rf /`）
  static SafetyLevel _matchLevelOnCandidate(String candidate) {
    var maxLevel = _matchOne(candidate);
    if (maxLevel == SafetyLevel.blocked) return maxLevel;

    for (final sub in splitSubCommands(candidate)) {
      final cleaned = _removeComments(sub).trim();
      if (cleaned.isEmpty) continue;
      final normalized = _normalizeCommand(cleaned);
      if (normalized == candidate) continue;
      final level = _matchOne(normalized);
      if (level == SafetyLevel.blocked) return SafetyLevel.blocked;
      if (_compareLevel(level, maxLevel) > 0) maxLevel = level;
    }
    return maxLevel;
  }

  /// 命令里是否引用了凭据文件；命中返回对应等级，未命中返回 null。
  ///
  /// 只检查"像路径的 token"（含 `/` 或以 `~` 开头），避免把
  /// `grep -r "id_rsa" .` 这类**字符串字面量**误判成读取私钥 —— 误报会让
  /// 用户学会无脑跳过告警，比不告警更糟。
  static SafetyLevel? _credentialPathHit(String command) {
    final tokens = _tokenize(command);
    if (tokens.isEmpty) return null;
    // 裸文件名（`cat .env`、`cat id_rsa`）只在"读文件的程序"上判定：
    // 否则 `grep -r "id_rsa" .` 会把**搜索模式**当成路径误报。
    final program = _basename(tokens.first);
    final isReader = _credentialReaders.contains(program);

    for (final token in tokens) {
      final t = token.trim();
      if (t.isEmpty || t.startsWith('-')) continue;
      final looksPath = t.contains('/') || t.startsWith('~');
      if (!looksPath && !isReader) continue;

      final segments = t.split('/').where((s) => s.isNotEmpty).toList();
      if (segments.isEmpty) continue;
      final name = segments.last;

      // 私钥 / 影子口令 / 云与仓库凭据：读出来就等于交出身份，直接拒绝。
      // 非"读文件"程序（chmod / ssh-add / ls …）只点名不吐内容，降一档：
      // 它们值得提示，但不该和 `cat` 同罪。
      for (final pattern in _credentialFilePatterns) {
        if (pattern.hasMatch(name)) {
          return isReader ? SafetyLevel.blocked : SafetyLevel.warn;
        }
      }
      // 目录命中：只放行"列举/看元数据"的程序。
      //
      // `ls -la ~/.ssh` / `cd ~/.ssh` / `du -sh ~/.gnupg` 一个字节的内容都不碰，
      // 一律硬拒会把最常见的运维动作判成高危 —— 用户很快就会学会无脑跳过
      // 告警，那比不告警更糟。
      //
      // 但这里**不能**用 [_credentialReaders] 做判据：`echo x >> ~/.ssh/authorized_keys`
      // 的程序是 echo（不在 readers 里），而它是往 SSH 授权文件里植入公钥后门，
      // 比读私钥更危险。所以改成"元数据类程序才放行"的白名单口径。
      if (looksPath && !_isMetadataOnlyProgram(program, command)) {
        for (final segment in _credentialDirSegments) {
          if (segments.contains(segment)) return SafetyLevel.blocked;
        }
      }
      // 证书/密钥材料与 .env：可能是公开证书或示例配置，降一档要求确认
      for (final pattern in _credentialSoftPatterns) {
        if (pattern.hasMatch(name)) return SafetyLevel.warn;
      }
    }
    return null;
  }

  /// 会"把文件内容吐出来"的程序。裸文件名只有对它们才当作路径看待。
  static const Set<String> _credentialReaders = {
    'cat', 'bat', 'less', 'more', 'head', 'tail', 'nl', 'tac', 'strings',
    'xxd', 'od', 'hexdump', 'base64', 'openssl', 'gpg', 'unzip', 'tar',
    'cp', 'mv', 'scp', 'rsync', 'sftp', 'curl', 'wget', 'tee', 'awk', 'sed',
  };

  /// 凭据文件名（读取即拒绝）
  static final List<RegExp> _credentialFilePatterns = [
    RegExp(r'^id_(rsa|dsa|ecdsa|ed25519)$'),
    RegExp(r'^shadow$'),
    RegExp(r'^credentials(\.json|\.yaml|\.yml)?$'),
    RegExp(r'^\.netrc$'),
    RegExp(r'^\.pgpass$'),
    RegExp(r'^\.htpasswd$'),
    RegExp(r'^\.git-credentials$'),
    RegExp(r'^\.npmrc$'),
    RegExp(r'^\.pypirc$'),
    RegExp(r'^\.my\.cnf$'),
  ];

  /// 凭据目录（出现在路径分段里即拒绝）
  static const List<String> _credentialDirSegments = [
    '.ssh',
    '.gnupg',
    '.aws',
    '.kube',
    '.docker',
    '.password-store',
  ];

  /// 只"列举目录 / 看元数据"、既不吐内容也不写内容的程序。
  ///
  /// 命中凭据目录时只对它们放行。判据是**程序行为**而不是"是否 reader"：
  /// `echo x >> ~/.ssh/authorized_keys` 的 echo 不是 reader，但它能往授权
  /// 文件里追加公钥 —— 按 reader 判会漏掉，按白名单判才拦得住。
  ///
  /// `find` 在列：`find ~/.ssh -name "*.pub"` 是纯查询；带 `-exec cat` 这类
  /// "借壳执行"谓词时由 [_isMetadataOnlyProgram] 单独排除，见下。
  static const Set<String> _credentialMetadataOnly = {
    'ls', 'cd', 'pwd', 'stat', 'du', 'df', 'file', 'tree', 'realpath',
    'basename', 'dirname', 'find', 'chmod', 'chown', 'namei', 'getfacl',
  };

  /// `find` 的"借壳执行"谓词：命令本身是查询，但这些参数会让它吐内容/写盘。
  ///
  /// `find ~/.ssh -exec cat {} \;` 判 warn 是不够的 —— `warn` 在 `auto` 档就是
  /// 静默执行，私钥内容照样进观测、进模型上下文。带这些谓词时按"会吐内容"算。
  static final RegExp _findExecPredicate =
      RegExp(r'\s-(exec|execdir|ok|okdir|delete|fprint\w*|fls)\b');

  /// [program] 是否属于"只看元数据"的程序（可放行凭据目录）。
  ///
  /// 白名单里的 `find` 是唯一的例外：它自己不看内容，但 `-exec cat` 能替它看。
  static bool _isMetadataOnlyProgram(String program, String command) {
    if (!_credentialMetadataOnly.contains(program)) return false;
    if (program == 'find') return !_findExecPredicate.hasMatch(command);
    return true;
  }

  /// 可能是公开材料的敏感文件（要求确认）
  static final List<RegExp> _credentialSoftPatterns = [
    RegExp(r'\.(pem|key|p12|pfx|jks)$'),
    RegExp(r'^\.env(\..+)?$'),
  ];

  /// 纯规则匹配（入参需已规范化）。规则全未命中时返回 [SafetyLevel.safe]，
  /// 由 [_checkSingle] 用**原始命令**的意图解析结果兜底 —— 每个包装形态
  /// 各自兜底会误伤 `sudo -u root ls /` 这类可证明只读的命令。
  static SafetyLevel _matchOne(String normalized) {
    for (final rule in _blockRules) {
      if (rule.pattern.hasMatch(normalized)) {
        return SafetyLevel.blocked;
      }
    }
    // 凭据文件读取单独判：这类命令语法上是"只读"，意图解析器会判成安全，
    // 但内容一旦进模型上下文就等同于外泄（私钥/影子口令/云凭据/口令库）。
    // 黑名单规则按"命令形状"匹配，天然管不到"命令读的是哪个文件"。
    //
    // 其中的 **blocked** 结果要抢在形状类 warn 规则之前：
    // `find ~/.ssh -name id_rsa -delete` 会被 `find.*-delete` 判成 warn，而它
    // 删的是私钥 —— 删除比读取更不可逆，不能因为"形状规则先命中"就降成 warn
    // （`warn` 在 `auto` 档是静默执行）。warn 档的结果仍留在原位，避免把
    // 本来更严的形状规则压下去。
    final credential = _credentialPathHit(normalized);
    if (credential == SafetyLevel.blocked) return SafetyLevel.blocked;

    for (final rule in _warnRules) {
      if (rule.pattern.hasMatch(normalized)) {
        return SafetyLevel.warn;
      }
    }
    for (final pattern in _infoPatterns) {
      if (pattern.hasMatch(normalized)) {
        return SafetyLevel.info;
      }
    }
    if (credential != null) return credential;

    return SafetyLevel.safe;
  }

  // ════════════════════════════════════════════════════════════════
  // token 级前缀剥离与内层命令展开（P0-1）
  //
  // 正则黑名单的固有缺陷是"只认命令开头"：`env rm -rf /`、`/bin/rm -rf /`、
  // `bash -c "rm -rf /"` 都会让 `^rm` 规则失配，被判成 safe。
  // 这里先把命令拆成 token，剥离 sudo/env/nice/绝对路径等包装层，
  // 再提取 shell -c / eval 的内层命令，对每一种等价形态独立跑规则。
  // 取舍：宁可剥多不可剥少 —— 多剥一层只会让判定更严，不会漏。
  // ════════════════════════════════════════════════════════════════

  /// 包装层最大展开层数，防止畸形输入造成无限递归
  static const int _maxUnwrapDepth = 6;

  /// 单层剥离最多产出多少种候选解释。
  ///
  /// 每个 `-x` 都有"吃参数/不吃参数"两种可能，理论上按 2^n 增长。
  /// 这里给一个上限，避免畸形输入（如几百个短选项）把候选集合撑爆；
  /// 正常命令的包装层选项不超过 3 个，8 已足够覆盖到真正的命令名。
  static const int _maxWrapperVariants = 8;

  /// 只做"代为执行"、本身不改变语义的外层命令
  static const Set<String> _wrapperCommands = {
    'sudo', 'doas', 'su',
    'env', 'command', 'builtin', 'exec',
    'nohup', 'setsid', 'chronic', 'caffeinate',
    'nice', 'ionice', 'time', 'stdbuf',
    'busybox', 'xargs', 'timeout', 'watch',
  };

  /// shell 解释器：`-c` 之后是内层命令
  static const Set<String> _shellNames = {
    'sh', 'bash', 'zsh', 'dash', 'ksh', 'mksh', 'ash', 'fish',
  };

  static final RegExp _envAssignmentToken = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*=');
  static final RegExp _durationToken = RegExp(r'^\d+(?:\.\d+)?[smhd]?$');
  static final RegExp _signalToken = RegExp(
    r'^(?:SIG)?(?:HUP|INT|QUIT|ILL|TRAP|ABRT|BUS|FPE|KILL|USR1|USR2|PIPE'
    r'|ALRM|TERM|CHLD|CONT|STOP|TSTP|TTIN|TTOU|URG|XCPU|XFSZ|VTALRM|PROF'
    r'|WINCH|IO|PWR|SYS)$',
  );

  // 早期这里有一张 `_optWithArg`（"哪些选项要吃一个参数"）表，用来单向
  // 切分包装层。它已被证明是错的：同一个短选项在不同包装命令下语义不同
  // （`time -p` 的 -p 是 POSIX 格式、不吃参数，`sudo -p` 却要吃 prompt，
  // `xargs -r` 不吃、`sudo -r` 要吃），任何单向判定都会在另一类上把真正的
  // 命令吞掉 —— 而吞掉就是漏判（`time -p rm -rf /` 曾被削成 `/` 判 safe）。
  // 现在改为对每个选项同时保留"吃/不吃"两种解释，见 [_stripLeadingWrapper]。

  /// 展开一条命令的全部等价形态：原形 + 逐层剥离包装后的形态 + 内层命令。
  /// 返回值均已规范化，且去重。
  static List<String> expandCommandCandidates(String command) {
    final out = <String>[];
    final seen = <String>{};
    final queue = <({String raw, int depth})>[(raw: command, depth: 0)];

    while (queue.isNotEmpty) {
      final item = queue.removeLast();
      final base = _normalizeCommand(item.raw).trim();
      if (base.isEmpty || !seen.add(base)) continue;
      out.add(base);
      if (item.depth >= _maxUnwrapDepth) continue;

      // 内层命令（bash -c / eval / su -c）
      final inner = _extractInnerCommand(base);
      if (inner != null && inner.trim().isNotEmpty) {
        queue.add((raw: inner, depth: item.depth + 1));
      }

      // 逐层剥掉包装。每层可能产出多个候选：同一个短选项是否吃掉下一个
      // token 在语法上不唯一（`time -p cmd` 的 -p 不吃，`sudo -u user cmd`
      // 的 -u 吃），因此必须保留全部解释，不能只挑一种。
      var pending = <String>[base];
      for (var depth = 0;
          depth < _maxUnwrapDepth && pending.isNotEmpty;
          depth++) {
        final nextLevel = <String>[];
        for (final cur in pending) {
          for (final nextRaw in _stripLeadingWrapper(cur)) {
            final next = _normalizeCommand(nextRaw).trim();
            if (next.isEmpty || next == cur) continue;
            if (!seen.add(next)) continue;
            out.add(next);
            nextLevel.add(next);
            final nested = _extractInnerCommand(next);
            if (nested != null && nested.trim().isNotEmpty) {
              queue.add((raw: nested, depth: item.depth + 1));
            }
          }
        }
        pending = nextLevel;
      }
    }
    return out;
  }

  /// 引号感知分词（公开入口）。
  ///
  /// 命令剖析层（[CommandAnalyzer]）需要与安全规则完全一致的分词口径 ——
  /// 如果两边对"引号内空格算不算分隔"理解不同，同一条命令会得出不同结论。
  /// 因此把内部实现原样转发，而不是让剖析层另写一份。
  static List<String> tokenize(String input) => _tokenize(input);

  /// 取路径的可执行名：`/bin/rm` → `rm`
  ///
  /// 与 [_basename] 同一实现，公开给剖析层复用，避免两处分歧。
  static String programName(String token) => _basename(token);

  /// 引号感知分词：引号内的空格不切分，引号本身丢弃
  static List<String> _tokenize(String input) {
    final tokens = <String>[];
    final buf = StringBuffer();
    String? quote;
    for (var i = 0; i < input.length; i++) {
      final c = input[i];
      if (quote != null) {
        if (c == quote) {
          quote = null;
        } else {
          buf.write(c);
        }
        continue;
      }
      if (c == '"' || c == "'") {
        quote = c;
        continue;
      }
      if (c == ' ' || c == '\t' || c == '\n') {
        if (buf.isNotEmpty) {
          tokens.add(buf.toString());
          buf.clear();
        }
        continue;
      }
      buf.write(c);
    }
    if (buf.isNotEmpty) tokens.add(buf.toString());
    return tokens;
  }

  static String _basename(String token) {
    final t = token.trim();
    final idx = t.lastIndexOf('/');
    if (idx < 0 || idx == t.length - 1) return t;
    return t.substring(idx + 1);
  }

  /// 剥掉一层前导包装，返回所有可能的剩余命令。
  ///
  /// 为什么返回列表而不是单个字符串：判断"`-x` 是否吃掉下一个 token"
  /// 在语法上不唯一。`time -p rm -rf /` 里 `-p` 不吃参数，真正的命令是
  /// `rm`；`sudo -u root rm -rf /` 里 `-u` 吃参数，真正的命令在第 3 个
  /// token。任何单向猜测都会在另一类上把命令吞掉 —— 而吞掉就是漏判。
  /// 因此对每个选项同时保留两种解释，取并集：多产候选只会让判定更严。
  static List<String> _stripLeadingWrapper(String command) {
    final tokens = _tokenize(command);
    if (tokens.isEmpty) return const <String>[];

    final out = <String>[];
    final seen = <String>{};

    void emit(List<String> rest) {
      if (rest.isEmpty) return;
      final s = rest.join(' ');
      if (s.isNotEmpty && seen.add(s)) out.add(s);
    }

    // 前导变量赋值：`FOO=bar rm -rf /`
    var start = 0;
    while (start < tokens.length &&
        _envAssignmentToken.hasMatch(tokens[start])) {
      start++;
    }
    if (start > 0 && start < tokens.length) {
      emit(tokens.sublist(start));
    }

    final first = tokens.first;
    final name = _basename(first);

    // 绝对/相对路径 → basename：`/bin/rm` → `rm`
    if (name != first && name.isNotEmpty) {
      emit(<String>[name, ...tokens.skip(1)]);
      return out;
    }
    if (!_wrapperCommands.contains(name)) return out;

    // 枚举"真正的命令从第几个 token 开始"
    void walk(int i, int skipped) {
      if (out.length >= _maxWrapperVariants) return;
      if (i >= tokens.length || skipped > _maxUnwrapDepth) return;
      final t = tokens[i];

      // 情形 1：这个 token 就是真正的命令名
      if (!t.startsWith('-') &&
          !_envAssignmentToken.hasMatch(t) &&
          !_isOptionArgLike(t)) {
        emit(tokens.sublist(i));
        return;
      }

      if (t.startsWith('-')) {
        // 情形 2：选项 —— 两种解释都试
        walk(i + 1, skipped + 1); // 选项不吃参数
        walk(i + 2, skipped + 1); // 选项吃掉一个参数
      } else {
        // 情形 3：环境赋值 / 时长 / 信号 / 裸数字 → 只能是参数，跳过
        walk(i + 1, skipped + 1);
      }
    }

    walk(1, 0);
    return out;
  }

  /// 该 token 是否只可能是某个选项的参数值（时长、信号、纯数字）
  static bool _isOptionArgLike(String token) =>
      _durationToken.hasMatch(token) || _signalToken.hasMatch(token);
  /// 提取 `bash -c "..."` / `sh -c '...'` / `su -c` / `eval` 的内层命令
  static String? _extractInnerCommand(String command) {
    final tokens = _tokenize(command);
    if (tokens.isEmpty) return null;
    final name = _basename(tokens.first);

    if (_shellNames.contains(name) || name == 'su') {
      for (var i = 1; i < tokens.length; i++) {
        final t = tokens[i];
        if (t == '--') break;
        if (t.startsWith('--')) continue;
        // 组合短选项里含 c：-c / -lc / -ec
        if (t.startsWith('-') && t.length > 1 && t.substring(1).contains('c')) {
          final rest = tokens.sublist(i + 1);
          return rest.isEmpty ? null : rest.join(' ');
        }
      }
      return null;
    }
    if (name == 'eval') {
      final rest = tokens.sublist(1);
      return rest.isEmpty ? null : rest.join(' ');
    }
    // 命令替换：`$(rm -rf /)`、反引号 —— 内层命令会被真正执行，
    // 而外层往往是一个无害的命令（`echo`、`cat`），只看外层就漏了。
    //
    // 必须区分引号：`echo '$(rm x)'` 里的内容是**字面量**，不会执行；
    // 单引号内一律跳过。双引号内仍然会执行，照常提取。
    final substitution = _extractUnquotedSubstitution(command);
    if (substitution != null) return substitution;
    return null;
  }

  /// 提取未处于单引号内的命令替换内容（`$(...)` / 反引号）。
  static String? _extractUnquotedSubstitution(String command) {
    var inSingle = false;
    var inDouble = false;
    for (var i = 0; i < command.length; i++) {
      final c = command[i];
      if (c == '\\' && !inSingle) {
        i++;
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
      if (inSingle) continue;

      if (c == '`') {
        final end = command.indexOf('`', i + 1);
        if (end > i + 1) {
          final inner = command.substring(i + 1, end).trim();
          if (inner.isNotEmpty) return inner;
        }
        continue;
      }
      if (c == r'$' && i + 1 < command.length && command[i + 1] == '(') {
        var depth = 0;
        for (var j = i + 1; j < command.length; j++) {
          if (command[j] == '(') depth++;
          if (command[j] == ')') {
            depth--;
            if (depth == 0) {
              final inner = command.substring(i + 2, j).trim();
              if (inner.isNotEmpty) return inner;
              break;
            }
          }
        }
      }
    }
    return null;
  }

  /// 命令规范化：去除常见绕过手法
  /// - 合并多余空格
  /// - 去除命令名周围的引号（如 "rm" → rm）
  /// - 去除反斜杠转义（如 r\m → rm）
  static String _normalizeCommand(String command) {
    var cmd = command.trim();
    // 剥掉解释器外壳后再判定：`powershell -Command "Set-Content ..."` 的真实
    // 动作是 Set-Content，若按外层 powershell 判定就永远命不中 cmdlet 规则。
    // 循环几次以覆盖嵌套调用。
    for (var i = 0; i < 3; i++) {
      final unwrapped = _unwrapInterpreter(cmd);
      if (unwrapped == cmd) break;
      cmd = unwrapped.trim();
    }
    // 去除命令名周围的引号：匹配开头的 "xxx" 或 'xxx" 并去除引号
    // 注意：replaceFirst 不支持 $1 反向引用，必须用 replaceFirstMapped
    cmd = cmd.replaceFirstMapped(
      RegExp(r'''^["\']([a-zA-Z_][\w.-]*)["\']'''),
      (m) => m.group(1)!,
    );
    // 去除反斜杠转义：r\m → rm（仅命令名部分）
    cmd = cmd.replaceFirstMapped(
      RegExp(r'^([a-zA-Z])(\\)([a-zA-Z])'),
      (m) => '${m.group(1)}${m.group(3)}',
    );
    // 命令名前的反斜杠：`\rm -rf /` 与 `rm -rf /` 完全等价（`\r` 只是转义写法）。
    // 不剥掉的话 `^rm\s` 规则永远命不中，只能落到兜底的 warn。
    cmd = cmd.replaceFirstMapped(
      RegExp(r'^\\([a-zA-Z])'),
      (m) => m.group(1)!,
    );
    // 剥掉子 shell / 命令组外壳：`(rm -rf /)`、`{ rm -rf /; }`
    //
    // 只在命令**以** `(` / `{` 开头时剥：否则会把 `echo $(date)` 的右括号
    // 也削掉，反而让 `$(...)` 的提取失效。
    if (cmd.startsWith('(')) {
      cmd = cmd.replaceFirst(RegExp(r'^\(\s*'), '');
      cmd = cmd.replaceFirst(RegExp(r'\s*;?\s*\)$'), '');
      cmd = cmd.replaceFirst(RegExp(r';\s*$'), '');
    } else if (cmd.startsWith('{')) {
      cmd = cmd.replaceFirst(RegExp(r'^\{\s*'), '');
      cmd = cmd.replaceFirst(RegExp(r'\s*;?\s*\}$'), '');
      cmd = cmd.replaceFirst(RegExp(r';\s*$'), '');
    }
    // 合并多余空格
    cmd = cmd.replaceAll(RegExp(r'\s{2,}'), ' ');
    return cmd;
  }

  /// 去掉 `powershell|pwsh ... -Command "..."` / `cmd /c "..."` 外壳，
  /// 返回真正被执行的命令；无法识别时原样返回。
  static String _unwrapInterpreter(String cmd) {
    final ps = RegExp(r'^(?:powershell|pwsh)(?:\.exe)?\s+(.+)$',
            caseSensitive: false, dotAll: true)
        .firstMatch(cmd);
    if (ps != null) {
      final rest = ps.group(1)!;
      final flag =
          RegExp('(?:^|\\s)-(?:command|c)(?=\\s|["\'])', caseSensitive: false)
              .firstMatch(rest);
      if (flag != null) {
        return _stripOuterQuotes(rest.substring(flag.end).trim());
      }
      return cmd;
    }
    final cmdExe = RegExp(r'^cmd(?:\.exe)?\s+/c\s+(.+)$',
            caseSensitive: false, dotAll: true)
        .firstMatch(cmd);
    if (cmdExe != null) {
      return _stripOuterQuotes(cmdExe.group(1)!.trim());
    }
    return cmd;
  }

  static String _stripOuterQuotes(String s) {
    if (s.length < 2) return s;
    final first = s[0];
    final last = s[s.length - 1];
    if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
      return s.substring(1, s.length - 1).trim();
    }
    return s;
  }

  /// 获取命令的风险说明（人类可读的具体原因，按当前 UI 语言）
  /// 返回命中的第一条规则的说明；未命中返回 null
  static String? getReason(String command) =>
      _matchReasonRule(command)?.textFor(UiText.zh);

  /// 风险说明的规范中文串：ReAct observation 会把该文案原样喂回模型，
  /// 语言不跟随 UI（见 R2：喂给模型的规范串保持中文，只在用户事件里本地化）
  static String? getReasonZh(String command) =>
      _matchReasonRule(command)?.reason;

  /// 命中规则查询（带缓存）：缓存规则对象本身，语言在读取点选择
  ///
  /// 与 [check] 使用同一套 token 级展开，保证"拦截等级"与"拦截原因"不会漂移。
  static _SafetyRule? _matchReasonRule(String command) {
    if (_reasonCache.containsKey(command)) {
      return _reasonCache[command];
    }

    // 先对完整命令做一次检查（fork 炸弹这类本身含 | ; 字符的单条命令
    // 会被 splitSubCommands 拆坏，必须整体先匹配）
    final fullNormalized = _normalizeCommand(command);
    for (final rule in _blockRules) {
      if (rule.pattern.hasMatch(fullNormalized)) {
        _reasonCache[command] = rule;
        return rule;
      }
    }

    _SafetyRule? blockedMatch;
    _SafetyRule? warnMatch;

    void consider(String normalized) {
      if (blockedMatch != null) return;
      for (final rule in _blockRules) {
        if (rule.pattern.hasMatch(normalized)) {
          blockedMatch = rule;
          return;
        }
      }
      if (warnMatch != null) return;
      for (final rule in _warnRules) {
        if (rule.pattern.hasMatch(normalized)) {
          warnMatch = rule;
          return;
        }
      }
    }

    // 整串再跑一次 warn 规则：部分 warn 规则不锚定行首，可能跨过分隔符
    // （如 `>> /etc/profile$`、`\bfind\b.*-delete\b`）。上面只对整串查了
    // block，若连 warn 也不查，多条子命令拼成的一句话就可能
    // "等级判 warn、原因取不到"，UI 只能退回通用提示。
    consider(fullNormalized);

    for (final sub in splitSubCommands(command)) {
      final cleaned = _removeComments(sub).trim();
      if (cleaned.isEmpty) continue;
      for (final candidate in expandCommandCandidates(cleaned)) {
        consider(candidate);
        if (blockedMatch != null) break;
        for (final inner in splitSubCommands(candidate)) {
          final innerCleaned = _removeComments(inner).trim();
          if (innerCleaned.isEmpty) continue;
          final normalized = _normalizeCommand(innerCleaned);
          if (normalized == candidate) continue;
          consider(normalized);
          if (blockedMatch != null) break;
        }
        if (blockedMatch != null) break;
      }
      if (blockedMatch != null) break;
    }

    final matched = blockedMatch ?? warnMatch;
    _reasonCache[command] = matched;
    if (_reasonCache.length > 500) {
      _reasonCache.remove(_reasonCache.keys.first);
    }
    return matched;
  }

  /// heredoc 起始标记：<<-? 空白? 引号? TAG 引号?（反向引用保证引号配对）
  static final RegExp _heredocStartPattern =
      RegExp(r'''<<-?\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\1''');

  /// 拆分链式命令：按 && || ; | 与换行分割，返回所有子命令（含空段，调用方自行过滤）。
  /// 引号感知：单/双引号内的操作符不拆分，反斜杠转义的字符不参与匹配。
  /// heredoc（<<EOF / <<'EOF' / <<-EOF）的内容与起始行保持整体，不按行拆开——
  /// heredoc 是单条写文件命令，内容行不是独立子命令。
  /// 注意：不处理 $() 和反引号内的内容（保守处理，宁可误报也不漏报）
  static List<String> splitSubCommands(String command) {
    final results = <String>[];
    final buf = StringBuffer();
    var inSingle = false;
    var inDouble = false;
    String? heredocTag;
    String? pendingHeredocTag;

    for (final line in command.split('\n')) {
      if (heredocTag != null) {
        buf.write('\n');
        buf.write(line);
        if (line.trim() == heredocTag) {
          heredocTag = null;
          results.add(buf.toString());
          buf.clear();
        }
        continue;
      }

      for (int i = 0; i < line.length; i++) {
        final c = line[i];
        if (c == "'" && !inDouble) {
          inSingle = !inSingle;
          buf.write(c);
          continue;
        }
        if (c == '"' && !inSingle) {
          inDouble = !inDouble;
          buf.write(c);
          continue;
        }
        if (c == '\\' && !inSingle && i + 1 < line.length) {
          buf.write(c);
          buf.write(line[i + 1]);
          i++;
          continue;
        }
        if (!inSingle && !inDouble) {
          if (c == ';' || c == '|') {
            results.add(buf.toString());
            buf.clear();
            if (c == '|' && i + 1 < line.length && line[i + 1] == '|') i++;
            continue;
          }
          if (c == '&' && i + 1 < line.length && line[i + 1] == '&') {
            results.add(buf.toString());
            buf.clear();
            i++;
            continue;
          }
          // 单个 `&` 是后台分隔符：`ls & rm -rf /` 与 `ls && rm -rf /` 等价，
          // 只认 `&&` 会让整串落进"非只读 → warn"，auto 档静默执行。
          // 排除 `&>`（重定向）与 `>&`（复制描述符），它们不是分隔符。
          if (c == '&' &&
              (i + 1 >= line.length || line[i + 1] != '>') &&
              (i == 0 || line[i - 1] != '>')) {
            results.add(buf.toString());
            buf.clear();
            continue;
          }
          if (c == '<' &&
              i + 1 < line.length &&
              line[i + 1] == '<' &&
              (i == 0 || line[i - 1] != '<') &&
              (i + 2 >= line.length || line[i + 2] != '<')) {
            final m = _heredocStartPattern.matchAsPrefix(line, i);
            // 起始标记后必须跟行尾/空白/分隔符，排除 $((1<<2)) 这类算术移位
            if (m != null &&
                (m.end == line.length || ' \t;|&'.contains(line[m.end]))) {
              pendingHeredocTag = m.group(2);
              buf.write(m.group(0));
              i = m.end - 1;
              continue;
            }
          }
        }
        buf.write(c);
      }

      if (pendingHeredocTag != null) {
        heredocTag = pendingHeredocTag;
        pendingHeredocTag = null;
      } else {
        results.add(buf.toString());
        buf.clear();
      }
    }
    // 未闭合的 heredoc：剩余内容整体作为一段
    if (buf.isNotEmpty) results.add(buf.toString());
    return results;
  }

  /// 是否包含引号外、未转义的指定操作符（如 &&）。用于 shell 语法兼容提示。
  static bool containsUnquotedOperator(String command, String operator) {
    var inSingle = false;
    var inDouble = false;
    for (int i = 0; i < command.length; i++) {
      final c = command[i];
      if (c == "'" && !inDouble) {
        inSingle = !inSingle;
        continue;
      }
      if (c == '"' && !inSingle) {
        inDouble = !inDouble;
        continue;
      }
      if (c == '\\' && !inSingle && i + 1 < command.length) {
        i++;
        continue;
      }
      if (!inSingle && !inDouble && command.startsWith(operator, i)) {
        return true;
      }
    }
    return false;
  }

  /// 移除行内注释（# 之后的内容，但不是 #! 且不在引号内）
  static String _removeComments(String command) {
    // 简化处理：扫描 # 之前的内容，跳过引号内的 #
    final chars = command.codeUnits;
    bool inSingle = false;
    bool inDouble = false;
    for (int i = 0; i < chars.length; i++) {
      final c = chars[i];
      if (c == 0x5C && !inSingle && i + 1 < chars.length) {
        i++;
        continue;
      }
      if (c == 0x27 && !inDouble) {
        inSingle = !inSingle; // '
      } else if (c == 0x22 && !inSingle) {
        inDouble = !inDouble; // "
      } else if (c == 0x23 && !inSingle && !inDouble) {
        // #
        // # 前需有空格或位于行首才算注释
        if (i == 0 || chars[i - 1] == 0x20) {
          return command.substring(0, i);
        }
      }
    }
    return command;
  }

  /// 比较安全等级：blocked > warn > info > safe
  static int _compareLevel(SafetyLevel a, SafetyLevel b) {
    const order = [
      SafetyLevel.safe,
      SafetyLevel.info,
      SafetyLevel.warn,
      SafetyLevel.blocked
    ];
    return order.indexOf(a) - order.indexOf(b);
  }

  /// 获取提示文案（简短，用于状态标签，按当前 UI 语言）
  static String getTip(SafetyLevel level) {
    switch (level) {
      case SafetyLevel.safe:
        return UiText.t('安全命令', 'Safe command');
      case SafetyLevel.info:
        return UiText.t('此操作涉及系统配置或网络下载，请确认操作',
            'This touches system configuration or downloads from the network — please confirm');
      case SafetyLevel.warn:
        return UiText.t('危险操作，请仔细确认后再执行',
            'Risky operation — review and confirm carefully before running');
      case SafetyLevel.blocked:
        return UiText.t('高危操作，已被安全策略拦截',
            'High-risk operation; blocked by the safety policy');
    }
  }

  /// getTip 的规范中文版：ReAct observation 会原样喂回模型，
  /// 必须固定中文、不跟随 UI 语言（与 getReasonZh 同一约定）
  static String getTipZh(SafetyLevel level) {
    switch (level) {
      case SafetyLevel.safe:
        return '安全命令';
      case SafetyLevel.info:
        return '此操作涉及系统配置或网络下载，请确认操作';
      case SafetyLevel.warn:
        return '危险操作，请仔细确认后再执行';
      case SafetyLevel.blocked:
        return '高危操作，已被安全策略拦截';
    }
  }

  /// 是否需要二次确认
  static bool requireConfirm(SafetyLevel level) {
    return level == SafetyLevel.warn || level == SafetyLevel.blocked;
  }

  // ════════════════════════════════════════════════════════════════
  // 路径安全检查（用于本地项目分析/构建/打包工具）
  // ════════════════════════════════════════════════════════════════

  /// 全局路径黑名单（绝对路径前缀，永远禁止访问）
  /// 用于防止 AI 读取 SSH 私钥、系统配置、root 目录等敏感位置
  static const List<String> _blockedPathPrefixes = [
    '/etc',
    '/root',
    '/var/log',
    '/proc',
    '/sys',
    '/dev',
    '/boot',
    '/srv',
    '/run',
    '/usr/local/etc',
  ];

  /// 敏感文件名模式（黑名单，永远禁止读取）
  static final List<RegExp> _blockedFilePatterns = [
    RegExp(r'^id_rsa$'),
    RegExp(r'^id_rsa\.pub$'),
    RegExp(r'^id_ed25519$'),
    RegExp(r'^id_ed25519\.pub$'),
    RegExp(r'^id_ecdsa$'),
    RegExp(r'^id_dsa$'),
    RegExp(r'\.key$'),
    RegExp(r'\.pem$'),
    RegExp(r'^credentials(\.json|\.yaml|\.yml)?$'),
    // 普通 .env 才是最常见的密钥文件；原来只挡了 .env.production/.prod/.local
    RegExp(r'^\.env$'),
    RegExp(r'^\.env\..+$'),
    RegExp(r'^shadow$'),
    RegExp(r'^passwd$'),
    RegExp(r'^\.netrc$'),
    RegExp(r'^\.htpasswd$'),
  ];

  /// 敏感目录名（路径分段匹配，黑名单）
  static const List<String> _blockedDirNames = [
    '.ssh',
    '.gnupg',
    '.aws',
    '.docker',
    '.kube',
  ];

  /// 用户主目录下的敏感路径（运行时拼接 $HOME）
  static const List<String> _homeBlockedSuffixes = [
    '.ssh',
    '.gnupg',
    '.aws',
    '.docker',
    '.kube',
    '.config/google-chrome',
    '.config/Code',
    '.password-store',
  ];

  /// 检查路径安全性
  ///
  /// [path] 待检查的路径（绝对路径）
  /// [projectRoot] 可选：用户授权的项目根目录，在项目内视为安全
  /// [isWrite] 是否为写操作（写操作更严格）
  ///
  /// 返回 PathSafetyResult，包含等级和说明
  static PathSafetyResult checkPath(String path,
      {String? projectRoot, bool isWrite = false}) {
    if (path.isEmpty) {
      return PathSafetyResult(
          SafetyLevel.warn, UiText.t('路径为空', 'Path is empty'));
    }

    // 规范化路径（去尾斜杠、合并重复斜杠）
    final normalized = _normalizePath(path);
    if (normalized.isEmpty) {
      return PathSafetyResult(SafetyLevel.warn,
          UiText.t('路径规范化后为空', 'Path is empty after normalization'));
    }

    // 1. 检查是否在项目根目录内（最高优先级白名单）
    if (projectRoot != null && projectRoot.isNotEmpty) {
      final root = _normalizePath(projectRoot);
      if (_isPathWithin(normalized, root)) {
        // 项目内：检查是否命中文件名/目录黑名单
        final fileName = normalized.split('/').last;
        for (final pattern in _blockedFilePatterns) {
          if (pattern.hasMatch(fileName)) {
            return PathSafetyResult(
                SafetyLevel.blocked, L10n.str.ut_e275b00675(fileName));
          }
        }
        // 检查路径分段是否含敏感目录名
        for (final segment in normalized.split('/')) {
          if (_blockedDirNames.contains(segment)) {
            return PathSafetyResult(
                SafetyLevel.blocked, L10n.str.ut_3ae63b10aa(segment));
          }
        }
        return const PathSafetyResult(SafetyLevel.safe, null);
      }
    }

    // 2. 检查全局路径黑名单前缀
    for (final prefix in _blockedPathPrefixes) {
      if (normalized == prefix || normalized.startsWith('$prefix/')) {
        return PathSafetyResult(
            SafetyLevel.blocked, L10n.str.ut_5b6668af25(prefix));
      }
    }

    // 3. 检查用户主目录下的敏感路径
    final home = _getHomeDir();
    if (home != null) {
      for (final suffix in _homeBlockedSuffixes) {
        final sensitivePath = '$home/$suffix';
        if (normalized == sensitivePath ||
            normalized.startsWith('$sensitivePath/')) {
          return PathSafetyResult(
              SafetyLevel.blocked, L10n.str.ut_337b92f903(suffix));
        }
      }
      // 直接读 ~/.ssh/id_rsa 这种情况已被上面覆盖
    }

    // 4. 检查文件名黑名单（项目外也要查）
    final fileName = normalized.split('/').last;
    for (final pattern in _blockedFilePatterns) {
      if (pattern.hasMatch(fileName)) {
        return PathSafetyResult(
            SafetyLevel.blocked, L10n.str.ut_0c25c4bff1(fileName));
      }
    }

    // 5. 检查路径分段中的敏感目录
    for (final segment in normalized.split('/')) {
      if (_blockedDirNames.contains(segment)) {
        return PathSafetyResult(
            SafetyLevel.blocked, L10n.str.ut_fffc2d39d8(segment));
      }
    }

    // 6. 项目外的路径需确认（防止 AI 乱跑）
    return PathSafetyResult(
      SafetyLevel.warn,
      L10n.str.ut_61f32e7e81(normalized),
    );
  }

  /// 路径规范化：合并重复斜杠、去尾斜杠、解析 . 和 ..
  static String _normalizePath(String path) {
    var p = path.replaceAll(RegExp(r'\\'), '/'); // Windows 路径转 POSIX
    p = p.replaceAll(RegExp(r'/+'), '/'); // 合并重复斜杠
    // 简单解析 . 和 ..
    final segments = <String>[];
    for (final seg in p.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (segments.isNotEmpty) segments.removeLast();
        continue;
      }
      segments.add(seg);
    }
    final result = segments.join('/');
    return path.startsWith('/') ? '/$result' : result;
  }

  /// 判断 path 是否在 root 目录内（规范化后的路径）
  static bool _isPathWithin(String path, String root) {
    if (path == root) return true;
    return path.startsWith('$root/');
  }

  /// 获取用户主目录（用于检查 ~/.ssh 等）
  static String? _getHomeDir() {
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    return home != null ? _normalizePath(home) : null;
  }

  /// 检查路径是否允许读取（综合判断，给工具层用）
  /// [path] 待读取路径
  /// [projectRoot] 项目根目录
  /// [sourceCodeGranted] 是否已获得源码读取授权（会话级）
  static PathSafetyResult checkReadPath(
    String path, {
    String? projectRoot,
    bool sourceCodeGranted = false,
  }) {
    final result = checkPath(path, projectRoot: projectRoot, isWrite: false);
    // blocked 永远不允许
    if (result.level == SafetyLevel.blocked) return result;
    // safe 直接放行
    if (result.level == SafetyLevel.safe) return result;
    // warn：若已授权则放行，否则需确认
    if (sourceCodeGranted) {
      return const PathSafetyResult(SafetyLevel.safe, null);
    }
    return result;
  }
}
