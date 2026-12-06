// 纯 Dart 工具类，无 Flutter 依赖

import '../core/command_profile.dart';
import '../core/safety_guard.dart';
import 'shell_quote.dart';

/// 修改目标类型
enum ModifyTargetType {
  /// 配置文件（如 nginx.conf）
  configFile,

  /// 系统服务（如 nginx/mysql）
  service,

  /// 包安装（如 apt install）
  package,

  /// 用户/权限（如 useradd/chmod）
  permission,

  /// 普通文件写入（如 echo > file）
  fileWrite,

  /// 无法识别的修改
  unknown,
}

/// 修改目标信息
class ModifyTarget {
  final ModifyTargetType type;

  /// 目标名称（文件路径 / 服务名 / 包名）
  final String name;

  /// 原始命令
  final String command;

  /// 这条命令是否让某个**源**路径消失（`mv`）。
  ///
  /// 为什么单独一个字段：`mv /var/www/a.conf /etc/` 的改动有两处 ——
  /// 目标多了一个文件、源路径少了一个文件。只备份目标不足以还原，
  /// 所以可逆性最多只能算 partial，不能因为"目标能备份"就宣称 full。
  final bool movesSource;

  const ModifyTarget({
    required this.type,
    required this.name,
    required this.command,
    this.movesSource = false,
  });

  @override
  String toString() =>
      'ModifyTarget(type=$type, name=$name, movesSource=$movesSource)';
}

/// 快照结果 — 修改前的状态记录
class PreSnapshot {
  final ModifyTarget target;

  /// 快照命令（用于执行并收集输出）
  final String snapshotCommand;

  /// 快照输出（修改前状态）
  final String? snapshotOutput;

  /// 回滚建议命令（失败时供 AI 参考）
  final String? rollbackSuggestion;

  /// 全量备份文件路径（优化方案 C-1）。
  ///
  /// 快照只读取上下文（`ls` / `head`），**不是备份** —— 靠它无法逐字节还原。
  /// 这里记录真正 `cp -a` 出来的备份路径：有值就代表"这条命令可完整回滚"，
  /// 为空则说明目标太大、不是普通文件或备份失败，必须按不可逆处理。
  final String? backupPath;

  const PreSnapshot({
    required this.target,
    required this.snapshotCommand,
    this.snapshotOutput,
    this.rollbackSuggestion,
    this.backupPath,
  });
}

/// 失败回滚顾问 — 在修改类命令执行前做快照，失败时生成回滚建议
///
/// 设计原则：
/// - 不改 CommandExecutor 接口（底层稳定）
/// - 完全在 agent_engine 层用"预跑只读命令"实现快照
/// - 失败时把快照信息注入观测，AI 自然会看到并建议回滚
/// - 不自动执行回滚（R5：危险动作需人工确认）
class RollbackAdvisor {
  /// 分析命令，识别是否为修改类操作及其目标
  /// 返回 null 表示非修改类命令，不需要快照
  ///
  /// **判据已替换**（优化方案 §4.4）：原实现用一个 `startsWith` 白名单
  /// （方法名 `_isQueryCommand`，现已删除）判断"是否为纯查询"，只要命令以 `curl` / `find` /
  /// `cat` / `ls` 开头就假定它不变更任何东西。实测漏掉了最危险的几类：
  ///
  ///   - `curl http://x/y.sh | sh`   → 任意外部代码，无快照
  ///   - `find / -name "*.log" -delete` → 批量删除，无快照
  ///   - `grep -rl foo /etc | xargs rm` → 批量删配置，无快照
  ///   - `cat /etc/passwd > /etc/passwd.bak` → 覆盖写入，无快照
  ///   - `ls /tmp && rm -rf /tmp/build` → 删除，无快照
  ///
  /// 现改为读 [CommandAnalyzer] 的结构化结论：有任一变更特征就要兜底，
  /// 识别不出目标的也返回 [ModifyTargetType.unknown] 而不是 null —— 让上层
  /// 知道"这里需要兜底但拿不到快照"，而不是把它当成只读静默放过。
  static ModifyTarget? analyze(String command) {
    final cmd = command.trim();
    if (cmd.isEmpty) return null;

    final profile = CommandAnalyzer.analyze(cmd);
    if (!profile.needsSnapshot) return null;

    final cmdLower = cmd.toLowerCase();

    // 1. 配置文件修改：sed -i / cp / mv / rm / tee / cat > / echo > / write
    final configFileMatch = _detectConfigFileModify(cmd, cmdLower);
    if (configFileMatch != null) return configFileMatch;

    // 2. 服务管理：systemctl restart/stop/start/disable
    final serviceMatch = _detectServiceModify(cmdLower);
    if (serviceMatch != null) return serviceMatch;

    // 3. 包安装：apt install / yum install / pip install / npm install
    final packageMatch = _detectPackageModify(cmdLower);
    if (packageMatch != null) return packageMatch;

    // 4. 用户/权限：useradd / chmod / chown
    final permMatch = _detectPermissionModify(cmdLower, cmd);
    if (permMatch != null) return permMatch;

    // 5. 兜底：确认有变更特征，但现有分类正则识别不出目标
    //    （`curl | sh`、`find -delete`、未知二进制写入等）。
    //    返回 unknown 而非 null：上层据此区分"确定只读"与"要改但不知道改什么"。
    //    buildSnapshotCommand(unknown) 返回 null，即承认拿不到快照 ——
    //    可逆性分级（优化方案 §6）会把它标为 unknown/none。
    return ModifyTarget(
      type: ModifyTargetType.unknown,
      name: profile.targetPaths.isNotEmpty ? profile.targetPaths.first : '',
      command: cmd,
    );
  }

  /// 为修改目标生成快照命令（修改前执行，收集当前状态）
  /// 注意：快照命令必须是只读的，不能有副作用（不创建备份文件、不修改系统）
  /// 回滚建议由 AI 基于快照信息生成，如需备份应由 AI 显式执行
  static String? buildSnapshotCommand(ModifyTarget target) {
    switch (target.type) {
      case ModifyTargetType.configFile:
        // 目录与文件必须分开采集：对目录跑 `head -5` 什么都拿不到，
        // 而 `rm -rf /var/www/html` 这类目录删除恰恰最需要现场信息
        // （有哪些文件、多大）。（优化方案 §6.2 的快照质量要求）
        //
        // 路径一律先过 ShellQuote 再插值。旧实现写的是 `ls -la "$path"`
        // （Dart 侧内插），路径里的 `$` / `"` / 反引号会**在远端被展开**：
        // `/tmp/a$b.conf` 变成 `/tmp/a.conf`，快照悄悄查错文件却看不出来。
        final p = ShellQuote.quote(target.name);
        return 'echo "=== 修改前快照 ===" && '
            '{ if [ -d $p ]; then '
            'echo "--- 目录内容(前20项) ---"; ls -la $p 2>/dev/null | head -20; '
            'echo "--- 文件数(递归) ---"; find $p -type f 2>/dev/null | wc -l; '
            'echo "--- 总大小 ---"; du -sh $p 2>/dev/null; '
            'else '
            'ls -la $p 2>/dev/null; '
            'echo "--- 内容前5行 ---"; head -5 $p 2>/dev/null; '
            'echo "--- 行数/大小 ---"; wc -lc $p 2>/dev/null; '
            'fi; } 2>/dev/null || echo "无法读取（可能不存在）"';
      case ModifyTargetType.service:
        final unit = ShellQuote.quote(target.name);
        // update-alternatives 快照
        if (target.command.contains('update-alternatives')) {
          return 'update-alternatives --display $unit 2>/dev/null | head -10 || '
              'echo "alternatives 状态未知"';
        }
        return 'systemctl status $unit 2>/dev/null | head -10 || '
            'service $unit status 2>/dev/null | head -10 || '
            'echo "服务状态未知"';
      case ModifyTargetType.package:
        final pkg = ShellQuote.quote(target.name);
        return 'dpkg -l $pkg 2>/dev/null | tail -1 || '
            'rpm -q $pkg 2>/dev/null || '
            'echo "包 ${target.name} 当前未安装"';
      case ModifyTargetType.permission:
        // useradd / usermod 的目标是**用户名**，不是路径。旧实现对它跑
        // `ls -la "user"`（字面量 "user"），拿不到任何有用信息 ——
        // 等于给用户一个看起来像快照、实则无效的东西。
        if (target.command.contains('useradd') ||
            target.command.contains('usermod')) {
          final user = _extractUserName(target.command);
          if (user != null && user.isNotEmpty) {
            return 'id ${ShellQuote.quote(user)} 2>/dev/null || echo "用户 $user 不存在"';
          }
        }
        return 'ls -la ${ShellQuote.quote(target.name)} 2>/dev/null || echo "目标不存在"';
      case ModifyTargetType.fileWrite:
        final q = ShellQuote.quote(target.name);
        return 'ls -la $q 2>/dev/null && '
            'wc -l $q 2>/dev/null || echo "文件不存在"';
      case ModifyTargetType.unknown:
        return null;
    }
  }

  /// 备份文件大小上限：配置文件通常几 KB，超过这个量级就不再全量备份
  /// （改走 manifest + 明确告知不可回滚，见优化方案 §6.3）。
  static const int maxBackupBytes = 256 * 1024;

  /// 生成**全量备份命令**（优化方案 C-1）。
  ///
  /// 与 [buildSnapshotCommand] 的根本区别：快照只读、不产生任何文件；
  /// 这条命令**会写文件**（`cp -a`）。因此必须由调用方单独执行、单独
  /// 处理失败 —— 备份失败绝不能静默当成"已备份"，那会让用户在事故时
  /// 以为有兜底。
  ///
  /// 输出约定（供 [parseBackupPath] 解析）：
  /// - `BACKUP_PATH=<路径>`      成功
  /// - `BACKUP_SKIP=too_large:N` 文件存在但超过上限
  /// - `BACKUP_SKIP=not_a_file`  路径不存在或不是普通文件
  /// - `BACKUP_FAIL`             复制失败
  ///
  /// 只对"单个普通文件"备份。目录、服务、包、未知目标一律返回 null ——
  /// 对目录做 `cp -a` 可能拖走几个 GB，收益远小于风险。
  ///
  /// **§6.3 里的"小目录 tar 打包"暂不实现，理由是我们给不出诚实的标签**：
  /// 目录是小还是大只能在**执行后**用 `find | wc -l`、`du` 探出来，而确认卡
  /// 必须在**执行前**显示"能不能回滚"。若先承诺 `full` 再在运行时发现目录
  /// 太大而降级，用户已经按"可回滚"批准了 —— 这正是本文档到处在防的
  /// 假确定性。所以目录删除走 [Reversibility.none]（见 `reversibility.dart`
  /// 规则 2），并把"先手动快照"的可执行命令交给用户。
  /// 要做这件事，前提是确认卡能接受"未知 → 执行后再定级"的两段式展示。
  static String? buildBackupCommand(ModifyTarget target) {
    switch (target.type) {
      case ModifyTargetType.configFile:
      case ModifyTargetType.fileWrite:
        final path = target.name;
        if (path.isEmpty || path == 'crontab') return null;
        // f 的赋值必须**引用后**再交给 shell。旧实现写成 `f="$path"`（Dart 内插），
        // 路径里的 `$` 会在远端被展开：`/tmp/a$b.conf` → `f=/tmp/a.conf`，
        // 于是 `[ -f "$f" ]` 判定"文件不存在"，备份被静默跳过（实测输出
        // `BACKUP_SKIP=not_a_file`）。用单引号包死，值才真的是那个值。
        return 'f=${ShellQuote.singleQuote(path)}; '
            'if [ -f "\$f" ]; then '
            's=\$(stat -c%s "\$f" 2>/dev/null || stat -f%z "\$f" 2>/dev/null || echo 0); '
            'if [ "\${s:-0}" -le $maxBackupBytes ]; then '
            'b="\$f.bak.\$(date +%s)"; '
            'if cp -a "\$f" "\$b" 2>/dev/null; then echo "BACKUP_PATH=\$b"; '
            'else echo "BACKUP_FAIL"; fi; '
            'else echo "BACKUP_SKIP=too_large:\${s}"; fi; '
            'else echo "BACKUP_SKIP=not_a_file"; fi';
      case ModifyTargetType.service:
      case ModifyTargetType.package:
      case ModifyTargetType.permission:
      case ModifyTargetType.unknown:
        // 服务状态、软件包、用户/权限无法用文件备份还原
        return null;
    }
  }

  /// 从备份命令的输出里取出备份路径。失败/跳过时返回 null。
  ///
  /// **必须按"整行"取，不能用 `\S+`**（曾用 `BACKUP_PATH=(\S+)`，是一个真 bug）：
  /// 备份路径是 `"$目标路径.bak.$(date +%s)"`，目标含空格时备份路径也含空格，
  /// `\S+` 会在第一个空格处截断，返回一个**不存在的路径**。
  /// 后果不是报错而是更糟的静默失败 —— 上层把截断后的路径记进 `PreSnapshot.backupPath`，
  /// 于是"已生成完整备份"变成一句谎话，回滚命令 `cp -a "/var/www/my" ...` 注定失败。
  /// 实测（`test/rollback_backup_test.dart`「路径含空格」用例）：
  /// `cp: bad 'my site/my': No such file or directory`。
  ///
  /// 用 `[^\r\n]*` 取到行尾，并要求末尾落在非空白字符上：既保留路径内部空格，
  /// 又能吃掉终端输出常见的 `\r` 与行尾换行。
  static String? parseBackupPath(String? output) {
    if (output == null || output.isEmpty) return null;
    final m = RegExp(r'BACKUP_PATH=([^\r\n]*[^\r\n\s])').firstMatch(output);
    final path = m?.group(1);
    if (path == null || path.isEmpty) return null;
    return path;
  }

  /// 根据快照输出和失败命令，生成回滚建议
  ///
  /// [backupPath] 有值时优先给出真正可执行的还原命令 —— 这比"请从 git 恢复"
  /// 强得多，因为用户当场就能把文件逐字节还原。
  static String? buildRollbackSuggestion(ModifyTarget target, String? snapshotOutput,
      {String? backupPath}) {
    final canRestoreFromBackup = backupPath != null &&
        backupPath.isNotEmpty &&
        (target.type == ModifyTargetType.configFile ||
            target.type == ModifyTargetType.fileWrite);
    if (canRestoreFromBackup) {
      // 命令单独占一行，原因有两个：
      // 1. 用户可以直接选中复制，不用从中文句子里挑；
      // 2. 不必再借某个标点当"命令边界"，边界歧义会直接害死含空格/引号的路径
      //    （旧实现用 `执行 '<cmd>' 即可` 包裹，路径里出现单引号就截断）。
      // 两个路径都过 [ShellQuote.quote]：安全字符保持原样（可读），
      // 含空格/引号/$ 的一律单引号包裹，保证原样交给 shell。
      return '回滚建议: 已生成完整备份，按原内容逐字节还原请执行以下命令：\n'
          'cp -a ${ShellQuote.quote(backupPath)} ${ShellQuote.quote(target.name)}\n'
          '（备份文件确认无误后可自行删除）';
    }
    switch (target.type) {
      case ModifyTargetType.configFile:
        // crontab 特殊处理
        if (target.name == 'crontab') {
          return '回滚建议: crontab 已被修改。如需恢复，参考快照中的原 crontab 内容，'
              '用 crontab < backup_file 恢复';
        }
        return '回滚建议: ${target.name} 修改前快照见上方输出。'
            '若需恢复，请从版本控制(git)、包管理器重装或同环境节点拷贝原文件';
      case ModifyTargetType.service:
        // update-alternatives 特殊回滚
        if (target.command.contains('update-alternatives --set')) {
          return '回滚建议: sudo update-alternatives --auto ${target.name} '
              '(恢复自动模式，或用 --set 指向原版本)';
        }
        // systemctl enable/disable 特殊回滚
        if (target.command.contains('systemctl enable ')) {
          return '回滚建议: sudo systemctl disable ${target.name} (撤销 enable)';
        }
        if (target.command.contains('systemctl disable ')) {
          return '回滚建议: sudo systemctl enable ${target.name} (撤销 disable)';
        }
        return '回滚建议: 参考快照中的修改前状态，'
            'sudo systemctl start ${target.name} (如原为运行) 或 stop (如原为停止)';
      case ModifyTargetType.package:
        return '回滚建议: sudo apt remove ${target.name} 或 sudo yum remove ${target.name}  '
            '(回滚安装操作)';
      case ModifyTargetType.permission:
        // 解析原权限并生成具体回滚命令
        final cmd = target.command;
        final chmodMatch = RegExp(r'chmod\s+(\S+)\s+(.+)').firstMatch(cmd);
        if (chmodMatch != null) {
          return '回滚建议: 参考快照中的原权限，用以下命令恢复: '
              'chmod <原权限> ${chmodMatch.group(2)} (原权限见 ls -la 输出)';
        }
        final chownMatch = RegExp(r'chown\s+(\S+)\s+(.+)').firstMatch(cmd);
        if (chownMatch != null) {
          return '回滚建议: 参考快照中的原属主，用以下命令恢复: '
              'chown <原属主:原组> ${chownMatch.group(2)} (原属主见 ls -la 输出)';
        }
        if (cmd.contains('useradd')) {
          final userMatch =
              RegExp(r'useradd\s+(?:.*?\s+)?(\S+)\s*$').firstMatch(cmd);
          final user = userMatch?.group(1) ?? '新用户';
          return '回滚建议: sudo userdel -r $user (删除刚创建的用户及家目录)';
        }
        return '回滚建议: 参考快照中的原权限(ls -la 输出)，用 chmod/chown 恢复';
      case ModifyTargetType.fileWrite:
        // mv 命令可以生成具体的回滚命令
        final mvMatch =
            RegExp(r'^mv\s+(\S+)\s+(\S+)').firstMatch(target.command);
        if (mvMatch != null) {
          final src = mvMatch.group(1)!;
          final dst = mvMatch.group(2)!;
          // 目标可能是目录（`mv a.conf /etc/`）：移动后的真实路径由
          // `_resolveCopyTarget` 解成 target.name，否则这条建议会变成
          // `mv /etc/ a.conf` —— 把目录搬到文件上。
          final moved = dst.endsWith('/') ? target.name : dst;
          return '回滚建议: mv ${ShellQuote.quote(moved)} ${ShellQuote.quote(src)} (将文件移回原位置)';
        }
        // ln -s 可以生成具体的回滚命令（兼容 -sf / -snf 等 flag 变体）
        final lnMatch =
            RegExp(r'^ln\s+-\w*s\w*\s+\S+\s+(\S+)').firstMatch(target.command);
        if (lnMatch != null) {
          final linkPath = lnMatch.group(1)!;
          return '回滚建议: rm $linkPath (删除刚创建的符号链接)';
        }
        return '回滚建议: 参考快照中的原文件信息，从备份或版本控制恢复 ${target.name}';
      case ModifyTargetType.unknown:
        return null;
    }
  }

  // ═══════════════════════════════════════════════════════
  // 私有：识别各种修改类命令
  // ═══════════════════════════════════════════════════════

  static ModifyTarget? _detectConfigFileModify(String cmd, String cmdLower) {
    // 引号感知分词：`sed -i 's/a/b/' '/var/www/my site.conf'` 里路径含空格。
    // 用 `\S+` 正则只会抓到 `site.conf'`（还带上引号），备份目标就错了；
    // 而目标错了的备份比没有备份更危险 —— 它会让"已备份"变成一句谎话。
    final tokens = SafetyGuard.tokenize(cmd);

    // 重定向目标优先：`> file` 是**最高置信度**的写入目标 —— 语法本身就说明了
    // 内容去哪。旧实现用 `(?:cat|echo|tee)\s+>?\s*(\S+)` 抓，对
    // `cat /etc/passwd > /etc/x` 抓到的是 `/etc/passwd`（源文件！），
    // 于是备份了一个只读的源文件、真正被覆盖的 `/etc/x` 反而没人管。
    final redirect = _redirectTarget(tokens);
    if (redirect != null) {
      return ModifyTarget(type: ModifyTargetType.fileWrite, name: redirect, command: cmd);
    }

    // sed -i
    final sedIdx = tokens.indexWhere((t) => SafetyGuard.programName(t) == 'sed');
    if (sedIdx >= 0) {
      final path = _sedInPlaceTarget(tokens, sedIdx);
      if (path != null) {
        return ModifyTarget(type: ModifyTargetType.configFile, name: path, command: cmd);
      }
    }
    // cp / mv / rm 涉及配置目录
    if (cmdLower.startsWith('cp ') || cmdLower.startsWith('mv ') || cmdLower.startsWith('rm ')) {
      final configPaths = ['/etc/', '/usr/local/etc/', '/opt/', '/var/www/', 'nginx.conf', '.conf'];
      final isCopyOrMove = cmdLower.startsWith('cp ') || cmdLower.startsWith('mv ');
      for (final pathPrefix in configPaths) {
        if (cmd.contains(pathPrefix)) {
          // cp/mv 的最后一个参数可能是**目录**（`mv /etc/a.conf /etc/`），
          // 直接拿 tokens.last 会得到 `/etc/`，备份目标就变成了一个目录 ——
          // 运行时 `[ -f /etc/ ]` 为假，于是"已备份"是一句谎话。
          final resolved = isCopyOrMove ? _resolveCopyTarget(tokens, 0) : null;
          final name = resolved ?? (tokens.length >= 2 ? tokens.last : null);
          if (name == null) break;
          return ModifyTarget(
            type: ModifyTargetType.configFile,
            name: name,
            command: cmd,
            movesSource: cmdLower.startsWith('mv '),
          );
        }
      }
    }
    // mv 命令（任何位置）— 记录源和目标用于回滚
    // 跳过明显的备份操作（目标以 .bak/.old/.backup/.orig 结尾），这类操作风险低
    final mvIdx = tokens.indexWhere((t) => SafetyGuard.programName(t) == 'mv');
    if (mvIdx >= 0 && tokens.length >= mvIdx + 3) {
      final dst = _resolveCopyTarget(tokens, mvIdx) ?? tokens[mvIdx + 2];
      final isBackup = RegExp(r'\.(bak|old|backup|orig)$', caseSensitive: false).hasMatch(dst);
      if (!isBackup) {
        return ModifyTarget(
          type: ModifyTargetType.fileWrite,
          name: dst,
          command: cmd,
          movesSource: true,
        );
      }
    }
    // ln -s 创建符号链接（兼容 -sf / -snf 等 flag 变体）
    final lnMatch = RegExp(r'^ln\s+-\w*s\w*\s+(\S+)\s+(\S+)').firstMatch(cmd);
    if (lnMatch != null) {
      return ModifyTarget(
          type: ModifyTargetType.fileWrite,
          name: lnMatch.group(2)!,
          command: cmd);
    }
    // tee <file>：路径是它的参数（`... | tee -a /etc/a`）
    //
    // 删掉旧的那条 `(?:cat|echo|tee)\s+>?\s*(\S+)`：它把 `echo x > /f` 的
    // "x" 当成目标、把 `cat /etc/passwd > /etc/x` 的**源文件**当成目标，
    // 认错了还照样返回一个非空结果 —— 比不认更糟。重定向已由
    // `_redirectTarget` 用语法级判据处理，这里只补 tee 这一个例外。
    final teeIdx = tokens.indexWhere((t) => SafetyGuard.programName(t) == 'tee');
    if (teeIdx >= 0) {
      for (var i = teeIdx + 1; i < tokens.length; i++) {
        final t = tokens[i];
        if (t.startsWith('-')) continue;
        if (t.startsWith('>')) break; // 重定向已处理过
        return ModifyTarget(type: ModifyTargetType.fileWrite, name: t, command: cmd);
      }
    }
    // crontab 操作（替换/编辑）
    if (cmdLower.startsWith('crontab ') && !cmdLower.contains('-l')) {
      return ModifyTarget(
          type: ModifyTargetType.configFile, name: 'crontab', command: cmd);
    }
    return null;
  }

  /// 从 `cp` / `mv` 的参数里解出"最终被创建/覆盖的那个路径"。
  ///
  /// 只处理最常见形态：`prog [-flags] src dst`。当 `dst` 以 `/` 结尾时它是目录，
  /// 真正被改动的是 `dst + basename(src)` —— 这正是 `mv /var/www/a.conf /etc/`
  /// 的真实目标。解不出来就返回 null，让调用方承认"不知道"，而不是编一个。
  ///
  /// 不处理 `cp -t dir src` 这类"目录在前"的写法：那需要完整的选项表，
  /// 而这里宁可返回 null（上层按 unknown 处理），也不猜错。
  static String? _resolveCopyTarget(List<String> tokens, int progIdx) {
    final args = <String>[];
    for (var i = progIdx + 1; i < tokens.length; i++) {
      final t = tokens[i];
      if (t.startsWith('-')) continue;
      args.add(t);
    }
    if (args.length < 2) return null;
    final src = args[args.length - 2];
    final dst = args.last;
    if (dst == '/dev/null') return null;
    if (dst.endsWith('/')) return '$dst${SafetyGuard.programName(src)}';
    return dst;
  }

  /// 从 `sed -i ...` 里取出被就地修改的文件。
  ///
  /// 小语法分析而不是正则：`-i` 可以写成 `-i.bak` / `-ni` / `-Ei`（合并短选项），
  /// 脚本可以用 `-e` 引入，路径可能是最后一个参数也可能被引号包住。
  /// 这些形态用一条正则表达只会逼着调用方去凑字符 —— 正是本轮要根除的缺陷类型。
  static String? _sedInPlaceTarget(List<String> tokens, int sedIdx) {
    var j = sedIdx + 1;
    var inPlace = false;
    var scriptProvidedByFlag = false;

    while (j < tokens.length && tokens[j].startsWith('-')) {
      final t = tokens[j];
      if (RegExp(r'^-[A-Za-z]*i').hasMatch(t)) inPlace = true;
      if (t == '-e' || t == '--expression' || t == '-f' || t == '--file') {
        if (j + 1 < tokens.length) {
          scriptProvidedByFlag = true;
          j += 2;
          continue;
        }
      }
      j++;
    }
    if (!scriptProvidedByFlag) {
      // 第一个非选项 token 是 sed 脚本本身，跳过它
      if (j >= tokens.length) return null;
      j++;
    }
    if (!inPlace || j >= tokens.length) return null;
    return tokens[j];
  }

  /// 取重定向的写入目标：`> file` / `>> file` / `>file` / `2> file`。
  ///
  /// 返回 null 表示没有重定向到文件（`2>&1`、`>/dev/null` 这类不算）。
  static String? _redirectTarget(List<String> tokens) {
    for (var i = 0; i < tokens.length; i++) {
      final t = tokens[i];
      // 跳过引号内的 `>`（tokenize 已剥引号，含 > 的参数不会出现在这里作为
      // 独立 token，但仍要防 `>file` 与 `2>file` 两种写法）
      final m = RegExp(r'^[0-9&]*>>?\|?(.*)$').firstMatch(t);
      if (m == null) continue;
      var path = m.group(1) ?? '';
      if (path.isEmpty) {
        if (i + 1 >= tokens.length) continue;
        path = tokens[i + 1];
      }
      // 文件描述符复制（`2>&1`）与丢弃（`/dev/null`）都不是文件写入目标
      if (path.startsWith('&')) continue;
      if (path == '/dev/null' || path == '/dev/stdout' || path == '/dev/stderr') {
        continue;
      }
      return path;
    }
    return null;
  }

  static ModifyTarget? _detectServiceModify(String cmdLower) {
    final serviceMatch =
        RegExp(r'systemctl\s+(restart|stop|start|disable|enable)\s+(\S+)')
            .firstMatch(cmdLower);
    if (serviceMatch != null) {
      return ModifyTarget(
        type: ModifyTargetType.service,
        name: serviceMatch.group(2)!,
        command: cmdLower,
      );
    }
    final oldServiceMatch =
        RegExp(r'service\s+(\S+)\s+(restart|stop|start)').firstMatch(cmdLower);
    if (oldServiceMatch != null) {
      return ModifyTarget(
        type: ModifyTargetType.service,
        name: oldServiceMatch.group(1)!,
        command: cmdLower,
      );
    }
    // update-alternatives --set
    final altMatch =
        RegExp(r'update-alternatives\s+--set\s+(\S+)').firstMatch(cmdLower);
    if (altMatch != null) {
      return ModifyTarget(
        type: ModifyTargetType.service,
        name: altMatch.group(1)!,
        command: cmdLower,
      );
    }
    return null;
  }

  static ModifyTarget? _detectPackageModify(String cmdLower) {
    final patterns = [
      RegExp(r'apt(?:-get)?\s+install\s+(\S+)'),
      RegExp(r'yum\s+install\s+(\S+)'),
      RegExp(r'dnf\s+install\s+(\S+)'),
      RegExp(r'apk\s+add\s+(\S+)'),
      RegExp(r'pip\s+install\s+(\S+)'),
      RegExp(r'pip3\s+install\s+(\S+)'),
      RegExp(r'npm\s+install\s+(?:-g\s+)?(\S+)'),
      RegExp(r'npm\s+i\s+(?:-g\s+)?(\S+)'),
    ];
    for (final p in patterns) {
      final m = p.firstMatch(cmdLower);
      if (m != null) {
        return ModifyTarget(
            type: ModifyTargetType.package,
            name: m.group(1)!,
            command: cmdLower);
      }
    }
    return null;
  }

  static ModifyTarget? _detectPermissionModify(String cmdLower, String cmd) {
    final chmodMatch = RegExp(r'chmod\s+\S+\s+(\S+)').firstMatch(cmdLower);
    if (chmodMatch != null) {
      return ModifyTarget(
          type: ModifyTargetType.permission,
          name: chmodMatch.group(1)!,
          command: cmdLower);
    }
    final chownMatch = RegExp(r'chown\s+\S+\s+(\S+)').firstMatch(cmdLower);
    if (chownMatch != null) {
      return ModifyTarget(
          type: ModifyTargetType.permission,
          name: chownMatch.group(1)!,
          command: cmdLower);
    }
    if (cmdLower.startsWith('useradd') ||
        cmdLower.startsWith('usermod') ||
        cmdLower.startsWith('userdel')) {
      // 用户名大小写敏感，必须从原始命令取，不能用小写化后的版本
      final user = _extractUserName(cmd) ?? '';
      return ModifyTarget(
        type: ModifyTargetType.permission,
        name: user,
        command: cmdLower,
      );
    }
    return null;
  }

  /// 从 useradd / usermod / userdel 命令里取出用户名。
  ///
  /// 要点：跳过带参数的选项（`-s /bin/bash`、`-d /home/x`），否则会把
  /// `/bin/bash` 当成用户名。这一步只影响快照目标，判断错了不会造成危险，
  /// 但会给出一条查不到东西的快照命令。
  static String? _extractUserName(String command) {
    final m = RegExp(r'\b(?:useradd|usermod|userdel)\b(.*)$').firstMatch(command);
    if (m == null) return null;
    final tokens = m
        .group(1)!
        .trim()
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList();
    const optsWithArg = {
      '-s', '-d', '-g', '-G', '-u', '-e', '-c', '-k', '-p', '-P', '-R', '-Z',
    };
    for (var i = 0; i < tokens.length; i++) {
      final t = tokens[i];
      if (t.startsWith('-')) {
        if (optsWithArg.contains(t)) i++; // 该选项吃掉下一个 token
        continue;
      }
      return t;
    }
    return null;
  }
}
