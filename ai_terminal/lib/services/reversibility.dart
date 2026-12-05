import '../core/command_profile.dart';
import '../core/ui_text.dart';
import '../utils/rollback_advisor.dart';
import '../utils/shell_quote.dart';
import 'tool_capabilities.dart';

/// 一条操作"能不能还原"的判定结论（优化方案 §6）。
///
/// 为什么单独拿出一层：`Reversibility` 是枚举，但用户看到的那句话背后有
/// 三套完全不同的依据 —— 工具自己声明（备份是它做的）、命令剖析推导
/// （看有没有批量删除/管道执行）、以及**判不出来**。把这三套塞进渲染层
/// 现算，等于让 UI 去猜；判不出来时它就会顺手渲染成"不可回滚"，
/// 而这正是 §6.1 明令禁止的"给假确定性"。
class ReversibilityVerdict {
  /// 是否适用于当前操作。
  ///
  /// 只读命令（`ls` / `cat`）没有"回滚"这回事，但它们同样是 `none`。
  /// 若不加这个标记，UI 会在一屏无害的查询命令上挂"不可回滚"的红色徽标 ——
  /// 喊狼来了的代价是真正不可逆时用户不再看徽标。
  final bool applicable;

  final Reversibility level;

  /// 判定依据（一句话，给用户看的技术理由）
  final String note;

  /// 判不出/不可逆时，建议用户先手工做一次快照的命令（可执行，可空）
  final String? manualHint;

  const ReversibilityVerdict({
    required this.level,
    required this.note,
    this.applicable = true,
    this.manualHint,
  });

  /// 不改变状态：不需要回滚，也不该显示徽标
  const ReversibilityVerdict.notApplicable()
      : applicable = false,
        level = Reversibility.none,
        note = '',
        manualHint = null;

  @override
  String toString() => 'ReversibilityVerdict(${level.name}, applicable=$applicable)';
}

/// 可逆性判定器。纯函数，无副作用，可直接单测。
///
/// **判定来源优先级（§6.2，禁止猜测）**
/// 1. 工具显式声明：[ToolCapabilities.reversibility] —— 备份是工具自己做的，
///    它说自己 `full` 才算 `full`
/// 2. 命令剖析推导：[CommandProfile] 的特征位 → 见 [forCommand] 的规则表
/// 3. 兜底 `unknown`：宁可说"不确定"，也不给假确定性
///
/// **明确不做的推断**：不从"命令长得像 rm"推断"一定没有备份"。判断有没有
/// 备份必须看实际产物（`PreSnapshot.backupPath` 是否非空）。这里判的是
/// **执行前的计划**，所以文案写"会尝试备份"，而不是"已备份"。
abstract class ReversibilityAssessor {
  /// 判定一条 shell 命令
  static ReversibilityVerdict forCommand(String command) {
    final profile = CommandAnalyzer.analyze(command);

    // ── 规则 0：看起来不改变任何状态 ──────────────────────────
    // 含命令替换时不算只读：`echo "$(rm -rf /x)"` 什么都没变但什么都做了。
    if (!profile.isMutating && !profile.hasSubstitution) {
      // 「没看到变更特征」不等于「不会改状态」：程序本身不认识时，我们只是
      // 没看懂它在干什么。`./deploy.sh --apply`、`myapp --migrate` 都属这一类，
      // 直接当只读放行等于让用户对一个可能重装全场的脚本毫无提示地点下去。
      // 这与 `needsSnapshot` 的"未知程序默认兜底"是同一条原则，只是用在可逆性上。
      if (!profile.isKnownReadOnly) {
        return const ReversibilityVerdict(
          level: Reversibility.unknown,
          note: '无法确认这条命令会改什么（程序不在已知只读清单里），按不确定处理',
        );
      }
      return const ReversibilityVerdict.notApplicable();
    }

    // ── 规则 1：把内容交给 shell 执行 ────────────────────────
    // `curl … | sh` 执行的是外部代码，改了什么只有运行完才知道，
    // "不知道改了什么"在回滚语境下等价于"确定还原不了"。
    if (profile.pipesToShell) {
      return const ReversibilityVerdict(
        level: Reversibility.none,
        note: '把内容交给 shell 执行：外部代码会改什么无法预知，执行后也没有可还原的记录',
      );
    }

    // ── 规则 2：批量删除（C-2）───────────────────────────────
    // 逐个文件做备份在体量上不可行（`rm -rf /var/www` 可能是几十万文件），
    // 所以这里必须直说"不可回滚"，而不是让快照那点 `ls` 输出冒充备份。
    if (profile.bulkDeletes) {
      return ReversibilityVerdict(
        level: Reversibility.none,
        note: '批量删除：对目录/多文件删除不做全量备份，删除后无法还原',
        manualHint: _manualSnapshotHint(profile.targetPaths.isEmpty ? null : profile.targetPaths.first),
      );
    }

    // ── 规则 3：软件包 ──────────────────────────────────────
    if (profile.changesPackages) {
      return const ReversibilityVerdict(
        level: Reversibility.partial,
        note: '可重新安装/卸载回到等价状态，但版本与依赖不一定与原来一致',
      );
    }

    // ── 规则 4：服务状态 ────────────────────────────────────
    if (profile.changesService) {
      return const ReversibilityVerdict(
        level: Reversibility.partial,
        note: '可以再启停回到原状态，但期间的连接、内存数据与请求不会回来',
      );
    }

    // ── 规则 5：权限 / 属主 ─────────────────────────────────
    if (profile.changesPermission) {
      return const ReversibilityVerdict(
        level: Reversibility.partial,
        note: '原权限/属主可从快照读回并用 chmod/chown 恢复，需要人工执行',
      );
    }

    // ── 规则 6：写文件系统 ──────────────────────────────────
    final target = RollbackAdvisor.analyze(command);
    // 目标还是个目录（`mv /var/www/a.conf /etc/` 解析出 `/etc/`）：单文件备份
    // 注定是 `[ -f /etc/ ]` 为假，却会渲染成"可完整回滚"。宁可说不知道。
    if (target != null && target.name.endsWith('/')) {
      return const ReversibilityVerdict(
        level: Reversibility.unknown,
        note: '目标是一个目录而不是具体文件：无法确认哪几个文件被改动，也做不了单文件备份',
      );
    }
    // 移动操作改的是两处（源消失 + 目标出现），而备份只能覆盖目标一侧。
    // 想真正还原得同时备份源与目标 —— 那是多目标备份，本轮没做，
    // 所以这里只能老实说"判不了"，不能因为目标备份成功就宣称可完整回滚。
    if (target != null && target.movesSource) {
      return const ReversibilityVerdict(
        level: Reversibility.unknown,
        note: '移动操作会同时改动源与目标两处，备份只能覆盖目标一侧，无法承诺完整还原',
      );
    }
    if (target != null && RollbackAdvisor.buildBackupCommand(target) != null) {
      // 目标是"单个普通文件"时才可能全量备份。这条命令执行前**会尝试**备份，
      // 目录或超过 256 KB 会自动降级（BACKUP_SKIP），届时结果里会如实告知。
      // 所以说"可完整回滚"是有前提的，前提必须写在 note 里，不能只写结论。
      return const ReversibilityVerdict(
        level: Reversibility.full,
        note: '执行前会尝试对被改文件做全量备份（副本可逐字节还原；'
            '目录或超过上限时自动降级，并在结果中说明）',
        manualHint: null,
      );
    }
    if (target != null && target.type != ModifyTargetType.unknown) {
      // 目标认得，但没法自动备份（如 crontab、服务配置）：只能照快照手工恢复
      return const ReversibilityVerdict(
        level: Reversibility.partial,
        note: '目标可识别但没有自动备份，只能参照快照内容手工恢复',
      );
    }

    // ── 规则 7：有变更特征但拿不到目标 ───────────────────────
    return ReversibilityVerdict(
      level: Reversibility.unknown,
      note: '能看到会改动状态，但无法确定改了哪个目标，也就无法判断能否还原',
      manualHint: _manualSnapshotHint(profile.targetPaths.isEmpty ? null : profile.targetPaths.first),
    );
  }

  /// 判定一个工具调用
  ///
  /// [command] 可选：`local_exec` / `exec_on` / `exec_batch` 这类工具的命令是
  /// 参数传进来的，工具自身只能声明"编排/执行"这一层，真正改东西的是那条命令。
  /// 两个结论取**更严重**的那个 —— 否则 `exec_on` 里跑 `rm -rf /` 会被工具的
  /// `unknown` 掩盖掉命令的 `none`。
  static ReversibilityVerdict forTool(ToolCapabilities caps, {String? command}) {
    // 无副作用工具没有"回滚"这回事：不确认、不记账、也不会留下可撤的东西
    // （`local_file_read`、`fetch_url` 都属这类）。必须在这里返回 notApplicable，
    // 否则它们的能力矩阵里那句 `reversibility: none` 会被渲染成"不可回滚"红标 ——
    // 每次读文件都喊一次狼来了，真遇到不可逆时用户已经不看徽标了。
    if (!caps.requiresConfirm &&
        !caps.recordsChange &&
        caps.reversibility == Reversibility.none) {
      return const ReversibilityVerdict.notApplicable();
    }
    final declared = _forDeclared(caps.reversibility);
    if (command == null || command.trim().isEmpty) return declared;

    final byCommand = forCommand(command);
    if (!byCommand.applicable) return declared;
    // 严重度：none > unknown > partial > full
    if (_rank(byCommand.level) > _rank(declared.level)) {
      return ReversibilityVerdict(
        level: byCommand.level,
        note: UiText.t(
          '工具本身声明的可逆性是「${declared.level.name}」，但它要执行的命令是「${byCommand.level.name}」：${byCommand.note}',
          'The tool declares "${declared.level.name}" but the command it runs is "${byCommand.level.name}": ${byCommand.note}',
        ),
        manualHint: byCommand.manualHint,
      );
    }
    return declared;
  }

  static ReversibilityVerdict _forDeclared(Reversibility level) {
    switch (level) {
      case Reversibility.full:
        return ReversibilityVerdict(
          level: level,
          note: UiText.t('该工具在改动前会生成备份，可从改动记录还原',
              'This tool backs up before changing; restore from the change log'),
        );
      case Reversibility.partial:
        return ReversibilityVerdict(
          level: level,
          note: UiText.t('可恢复到等价状态，但不保证与原来一模一样',
              'Can return to an equivalent state, not necessarily byte-identical'),
        );
      case Reversibility.none:
        return ReversibilityVerdict(
          level: level,
          note: UiText.t('该工具不生成备份，改动执行后无法撤销',
              'This tool keeps no backup; the change cannot be undone'),
        );
      case Reversibility.unknown:
        return ReversibilityVerdict(
          level: level,
          note: UiText.t('没能判定这次改动的可逆性，按不确定处理',
              'Reversibility could not be determined; treated as uncertain'),
        );
    }
  }

  /// 严重度排序：数值越大越"回不去"
  static int _rank(Reversibility r) {
    switch (r) {
      case Reversibility.full:
        return 0;
      case Reversibility.partial:
        return 1;
      case Reversibility.unknown:
        return 2;
      case Reversibility.none:
        return 3;
    }
  }

  static String? _manualSnapshotHint(String? path) {
    if (path == null || path.isEmpty) return null;
    final p = ShellQuote.quote(path);
    return 'cp -a $p ${ShellQuote.quote('$path.bak')}';
  }
}
